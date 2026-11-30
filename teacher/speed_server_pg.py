#!/usr/bin/env python3
"""speed_server_pg —— 与 speed_server.py API 完全一致，存储换成 PostgreSQL。

不超卖：单条原子 `UPDATE seat SET status=status-1 ... WHERE number=%s AND status>=1`
（行锁 + 重新评估条件），number 有 UNIQUE 约束，status 有 CHECK (status >= 0)。
连接参数（命令行优先，其次环境变量，最后默认）：
  --pg-host/PGHOST(localhost)  --pg-port/PGPORT(5432)  --pg-user/PGUSER(当前用户)
  --pg-password/PGPASSWORD     --pg-db/SEAT_PG_DB(seat_distribution_speed)
  --pool-size/SEAT_PG_POOL(32)
  --workers/SEAT_PG_WORKERS(1)  uvicorn 进程数；每个 worker 自建独立连接池
运行： python speed_server_pg.py --port 19015 --workers 4 --pool-size 16
注意： pool_size × workers 不得超过 PG max_connections（默认 100，另留余量）。
依赖： pip install "psycopg[binary,pool]" fastapi uvicorn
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
                          note_connection_opened, utc_now_iso, SEED_STATUS,
                          SEATS_HELP, check_seats, env_seats, warn_if_seat_mismatch)

_logger = make_logger("speed-server-pg",
                      Path(__file__).resolve().parent / "server-speed-pg.log")


class PgStore:
    def __init__(self, host, port, user, password, dbname, pool_size, seats=None):
        self.seats = seats
        self.dbname = dbname
        self.base = dict(host=host, port=port, user=user)
        if password:
            self.base["password"] = password
        self.pool_size = pool_size
        self.pool: ConnectionPool | None = None

    def init_schema(self) -> None:
        """建库/建表/播种，幂等（advisory lock），可在父进程与各 worker 重复调用。"""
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
            seats = check_seats(self.seats if self.seats is not None else env_seats())
            existing = c.execute("SELECT COUNT(*) FROM seat").fetchone()[0]
            if existing != 0:
                warn_if_seat_mismatch(existing, seats, _logger)
            else:
                _logger.info("播种 %d 个座位", seats)
                with c.cursor() as cur:
                    cur.executemany(
                        "INSERT INTO seat (number, status) VALUES (%s, %s)"
                        " ON CONFLICT (number) DO NOTHING",
                        [(n, SEED_STATUS) for n in generate_seed_numbers(seats)])
            c.commit()

    def init(self) -> None:
        self.init_schema()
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


def _config_from_env():
    e = os.environ
    return (e.get("PGHOST", "localhost"), int(e.get("PGPORT", 5432)),
            e.get("PGUSER") or getpass.getuser(), e.get("PGPASSWORD"),
            e.get("SEAT_PG_DB", "seat_distribution_speed"),
            int(e.get("SEAT_PG_POOL", 32)))


def create_app():
    """uvicorn factory：每个 worker 进程各自调用，池在 startup 事件里于本进程创建。"""
    return base.build_app(PgStore(*_config_from_env()))


def main() -> int:
    import uvicorn
    e = os.environ
    p = argparse.ArgumentParser(description="speed_server_pg (FastAPI + PostgreSQL)")
    p.add_argument("--port", type=int, default=19015)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--seats", default=env_seats(), type=int, help=SEATS_HELP)
    p.add_argument("--workers", type=int, default=int(e.get("SEAT_PG_WORKERS", 1)),
                   help="uvicorn 进程数（默认 1）；每个 worker 一个独立连接池")
    p.add_argument("--pg-host", default=e.get("PGHOST", "localhost"))
    p.add_argument("--pg-port", type=int, default=int(e.get("PGPORT", 5432)))
    p.add_argument("--pg-user", default=e.get("PGUSER") or getpass.getuser())
    p.add_argument("--pg-password", default=e.get("PGPASSWORD"))
    p.add_argument("--pg-db", default=e.get("SEAT_PG_DB", "seat_distribution_speed"))
    p.add_argument("--pool-size", type=int, default=int(e.get("SEAT_PG_POOL", 32)),
                   help="每个 worker 的连接池上限；pool_size*workers 不得超过 PG max_connections")
    a = p.parse_args()
    if a.workers < 1 or a.pool_size < 1:
        p.error("--workers/--pool-size 必须 >= 1")
    try:
        check_seats(a.seats)
    except ValueError as exc:
        p.error(str(exc))
    # 配置经环境变量传给 worker 子进程（spawn 后重新 import 本模块）
    os.environ.update(PGHOST=a.pg_host, PGPORT=str(a.pg_port), PGUSER=a.pg_user,
                      SEAT_PG_DB=a.pg_db, SEAT_PG_POOL=str(a.pool_size), SEAT_SEATS=str(a.seats))
    if a.pg_password:
        os.environ["PGPASSWORD"] = a.pg_password
    # 父进程只做一次建库建表播种，不创建池（池由各 worker 自建）
    PgStore(a.pg_host, a.pg_port, a.pg_user, a.pg_password, a.pg_db,
            a.pool_size).init_schema()
    _logger.info("连接池总上限 = pool_size(%d) × workers(%d) = %d，须 < PG max_connections",
                 a.pool_size, a.workers, a.pool_size * a.workers)
    _logger.info("speed_server_pg listening on http://%s:%d workers=%d",
                 a.host, a.port, a.workers)
    uvicorn.run("speed_server_pg:create_app", factory=True, host=a.host, port=a.port,
                workers=a.workers, app_dir=str(Path(__file__).resolve().parent),
                access_log=False, log_level="warning", backlog=2048)
    return 0


if __name__ == "__main__":
    sys.exit(main())
