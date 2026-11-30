#!/usr/bin/env python3
"""speed_server_pg —— 与 speed_server.py API 完全一致，存储换成 PostgreSQL。

不超卖：单条原子 `UPDATE seat SET status=status-1 ... WHERE number=%s AND status>=1`
（行锁 + 重新评估条件），number 有 UNIQUE 约束，status 有 CHECK (status >= 0)。
连接参数（命令行优先，其次环境变量，最后默认）：
  --pg-host/PGHOST(localhost)  --pg-port/PGPORT(5432)  --pg-user/PGUSER(当前用户)
  --pg-password/PGPASSWORD     --pg-db/SEAT_PG_DB(seat_distribution_speed)
  --pool-size/SEAT_PG_POOL(32)
运行： python speed_server_pg.py --port 19015
"""

from __future__ import annotations

import argparse
import getpass
import os
import sys
from pathlib import Path

import psycopg
from psycopg import sql
from psycopg_pool import ConnectionPool

import speed_server as base
from speed_server import (StorageError, bump, generate_seed_numbers, make_logger,
                          note_connection_opened, utc_now_iso, SEED_STATUS)

_logger = make_logger("speed-server-pg",
                      Path(__file__).resolve().parent / "server-speed-pg.log")


class PgStore:
    def __init__(self, host, port, user, password, dbname, pool_size):
        self.dbname = dbname
        self.base = dict(host=host, port=port, user=user)
        if password:
            self.base["password"] = password
        self.pool_size = pool_size
        self.pool: ConnectionPool | None = None

    def init(self) -> None:
        # 1) 自动建库
        with psycopg.connect(dbname="postgres", autocommit=True, **self.base) as c:
            if not c.execute("SELECT 1 FROM pg_database WHERE datname=%s",
                             (self.dbname,)).fetchone():
                try:
                    c.execute(sql.SQL("CREATE DATABASE {}").format(
                        sql.Identifier(self.dbname)))
                    _logger.info("created database %s", self.dbname)
                except psycopg.errors.DuplicateDatabase:
                    pass
        # 2) 建表 + 播种（advisory lock 防并发初始化）
        with psycopg.connect(dbname=self.dbname, autocommit=False, **self.base) as c:
            c.execute("SELECT pg_advisory_xact_lock(727001)")
            c.execute(
                "CREATE TABLE IF NOT EXISTS seat ("
                "id BIGSERIAL PRIMARY KEY, "
                "number VARCHAR(8) NOT NULL UNIQUE, "
                "status INTEGER NOT NULL DEFAULT 1 CHECK (status >= 0), "
                "occupy_at TIMESTAMPTZ NULL)")
            if c.execute("SELECT COUNT(*) FROM seat").fetchone()[0] == 0:
                with c.cursor() as cur:
                    cur.executemany(
                        "INSERT INTO seat (number, status) VALUES (%s, %s)"
                        " ON CONFLICT (number) DO NOTHING",
                        [(n, SEED_STATUS) for n in generate_seed_numbers()])
            c.commit()
        self.pool = ConnectionPool(
            conninfo=psycopg.conninfo.make_conninfo(dbname=self.dbname, **self.base),
            min_size=min(4, self.pool_size), max_size=self.pool_size,
            kwargs={"autocommit": True}, timeout=10, open=True)
        self.pool.wait()
        _logger.info("PostgreSQL 就绪: %s@%s:%s/%s pool=%d", self.base["user"],
                     self.base["host"], self.base["port"], self.dbname, self.pool_size)

    def lock_seat(self, number: str):
        note_connection_opened()
        try:
            with self.pool.connection() as c:
                cur = c.execute(
                    "UPDATE seat SET status = status - 1, occupy_at = %s"
                    " WHERE number = %s AND status >= 1", (utc_now_iso(), number))
                if cur.rowcount == 1:
                    bump("lock_success")
                    return 200, {"number": number, "result": "success", "code": 0}
                row = c.execute("SELECT status FROM seat WHERE number = %s",
                                (number,)).fetchone()
            if row is None:
                return 404, {"number": number, "result": "not_found", "code": 404}
            return 409, {"number": number, "result": "conflict", "code": 409}
        except Exception as exc:  # noqa: BLE001
            _logger.error("pg error: %s | number=%s", exc, number)
            raise StorageError(str(exc)) from exc

    def list_seats(self):
        note_connection_opened()
        try:
            with self.pool.connection() as c:
                rows = c.execute("SELECT id, number, status FROM seat ORDER BY id").fetchall()
        except Exception as exc:  # noqa: BLE001
            raise StorageError(str(exc)) from exc
        return [{"id": r[0], "number": r[1], "status": int(r[2])} for r in rows]


def main() -> int:
    import uvicorn
    e = os.environ
    p = argparse.ArgumentParser(description="speed_server_pg (FastAPI + PostgreSQL)")
    p.add_argument("--port", type=int, default=19015)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--pg-host", default=e.get("PGHOST", "localhost"))
    p.add_argument("--pg-port", type=int, default=int(e.get("PGPORT", 5432)))
    p.add_argument("--pg-user", default=e.get("PGUSER") or getpass.getuser())
    p.add_argument("--pg-password", default=e.get("PGPASSWORD"))
    p.add_argument("--pg-db", default=e.get("SEAT_PG_DB", "seat_distribution_speed"))
    p.add_argument("--pool-size", type=int, default=int(e.get("SEAT_PG_POOL", 32)))
    a = p.parse_args()
    store = PgStore(a.pg_host, a.pg_port, a.pg_user, a.pg_password, a.pg_db, a.pool_size)
    app = base.build_app(store)
    _logger.info("speed_server_pg listening on http://%s:%d", a.host, a.port)
    uvicorn.run(app, host=a.host, port=a.port, access_log=False,
                log_level="warning", backlog=2048)
    return 0


if __name__ == "__main__":
    sys.exit(main())
