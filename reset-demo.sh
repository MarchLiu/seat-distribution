#!/usr/bin/env bash
#
# reset-demo.sh — 一键重置演示环境
#
# 清理内容：
#   1. 残留压测进程（simulate_students.py）—— 它们会在服务重启瞬间立刻重抢座位，
#      导致正式演示 lock=0 空转（真实事故教训）。
#   2. 残留服务进程（本仓库 stage 目录下的 server.py）—— 会占住端口
#      (19001/19011/19012/19021) 或拿着旧 seat.db 继续服务。
#   3. 各 stage 目录下的 seat.db* 运行产物与 server.log。
#
# 用法：
#   ./reset-demo.sh            # 实际清理（杀进程 + 删 seat.db*/server.log）
#   ./reset-demo.sh --dry-run  # 只打印将执行的操作，不动手
#   ./reset-demo.sh --logs     # 同时清理根目录压测日志（my-lock-run.log 等 *.log）
#   ./reset-demo.sh -h         # 帮助
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

DRY_RUN=0
CLEAN_ROOT_LOGS=0

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --logs)    CLEAN_ROOT_LOGS=1 ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数: $arg（用 -h 看帮助）" >&2
      exit 2
      ;;
  esac
done

STAGE_DIRS=(stage1-buggy stage1b-lock-contention stage1c-watchdog teacher)
DEMO_PORTS=(19001 19011 19012 19021)

KILLED=0
REMOVED_FILES=0

echo "=============================================="
echo "  reset-demo.sh — 演示环境一键重置"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "  [DRY-RUN 模式：只打印，不执行]"
fi
echo "  仓库: $REPO_ROOT"
echo "=============================================="

# ----------------------------------------------------------
# 工具函数
# ----------------------------------------------------------

# 执行或仅打印一条命令
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "    [dry-run] $*"
  else
    "$@"
  fi
}

# 安全杀进程：SIGTERM → 等待 → 仍存活则 SIGKILL
# 用法: safe_kill <pid> <描述>
safe_kill() {
  local pid="$1" desc="$2"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "    [dry-run] kill -TERM $pid   # $desc"
    KILLED=$((KILLED + 1))
    return 0
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "    pid $pid 已不存在，跳过"
    return 0
  fi
  kill -TERM "$pid" 2>/dev/null || true
  # 最多等待 2 秒
  for _ in 1 2 3 4; do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.5
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "    pid $pid 未响应 SIGTERM，升级 SIGKILL"
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$pid" 2>/dev/null; then
    echo "    警告: pid $pid 仍然存活（权限不足？）"
  else
    echo "    已终止 pid $pid ($desc)"
    KILLED=$((KILLED + 1))
  fi
}

# ----------------------------------------------------------
# 进程匹配（严格）：用 ps 取 "pid 完整命令行"，只接受
#   - 第一个词（可执行文件）是 python/Python/uv 的进程，
#     不会匹配到恰好在命令行里提到这些字样的 bash/编辑器；
#   - 且满足仓库归属：命令行含仓库绝对路径，或进程 cwd 在仓库内。
# ----------------------------------------------------------
list_procs() {  # $1 = 脚本名正则；输出 "pid<TAB>cmd"
  pgrep -fl "$1" 2>/dev/null | while read -r pid cmd; do
    [ "$pid" = "$$" ] && continue
    [ "$pid" = "$PPID" ] && continue
    exe="${cmd%% *}"; base="${exe##*/}"
    case "$base" in python*|Python*|uv) ;; *) continue ;; esac
    echo "$cmd" | grep -Eq "$1" || continue
    cwd="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
    case "$cmd$cwd" in *"$REPO_ROOT"*) printf '%s\t%s\n' "$pid" "$cmd" ;; esac
  done
}

kill_matching() {  # $1 = 正则, $2 = 描述
  local found=0 pid cmd
  while IFS=$'\t' read -r pid cmd; do
    [ -z "$pid" ] && continue
    found=1
    echo "  发现: pid $pid — $cmd"
    safe_kill "$pid" "$2"
  done < <(list_procs "$1")
  [ "$found" -eq 0 ] && echo "  （无残留）"
  return 0
}

echo
echo "【第 1 步】查找并终止残留压测进程 simulate_students.py ..."
kill_matching 'simulate_students\.py' "压测进程"

echo
echo "【第 2 步】查找并终止本仓库的 server.py 服务进程 ..."
kill_matching 'server(_fixed[a-z_]*)?\.py' "演示服务"

# ----------------------------------------------------------
# 第 3 步：补充检查演示端口占用情况（信息输出）
# ----------------------------------------------------------
echo
echo "【第 3 步】检查演示端口占用（19001/19011/19012/19021）..."
PORT_BUSY=0
for port in "${DEMO_PORTS[@]}"; do
  listeners="$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | tail -n +2 || true)"
  if [ -n "$listeners" ]; then
    PORT_BUSY=1
    echo "  端口 $port 仍被占用:"
    echo "$listeners" | while IFS= read -r l; do echo "    $l"; done
    # 对占用演示端口、但命令行没匹配上的 python 进程给出提示（不自动杀）
    echo "    → 若确认是本项目残留，可手动 kill；谨慎起见不自动处理未匹配进程"
  else
    echo "  端口 $port 空闲 ✓"
  fi
done

# ----------------------------------------------------------
# 第 4 步：清理各 stage 目录的 seat.db* 与 server.log
# ----------------------------------------------------------
echo
echo "【第 4 步】清理 stage 目录运行产物（seat.db* / server.log）..."
for d in "${STAGE_DIRS[@]}"; do
  if [ ! -d "$d" ]; then
    echo "  目录 $d 不存在，跳过"
    continue
  fi
  echo "  处理 $d/ ..."
  found=0
  for f in "$d"/seat.db "$d"/seat.db-wal "$d"/seat.db-shm "$d"/seat.db-journal "$d"/server.log; do
    if [ -e "$f" ]; then
      found=1
      echo "    删除 $f"
      run rm -f "$f"
      REMOVED_FILES=$((REMOVED_FILES + 1))
    fi
  done
  if [ "$found" -eq 0 ]; then
    echo "    （已经是干净的）"
  fi
done

# ----------------------------------------------------------
# 第 5 步：可选清理根目录压测日志（--logs 才执行）
# ----------------------------------------------------------
echo
echo "【第 5 步】根目录压测日志..."
if [ "$CLEAN_ROOT_LOGS" -eq 1 ]; then
  echo "  --logs 已指定，清理根目录 *.log ..."
  found=0
  for f in "$REPO_ROOT"/*.log; do
    if [ -e "$f" ]; then
      found=1
      echo "    删除 $f"
      run rm -f "$f"
      REMOVED_FILES=$((REMOVED_FILES + 1))
    fi
  done
  if [ "$found" -eq 0 ]; then
    echo "    （没有可删的日志）"
  fi
else
  echo "  默认保留根目录 *.log（学生分析素材）；如需清理请加 --logs"
fi

# ----------------------------------------------------------
# 摘要
# ----------------------------------------------------------
echo
echo "=============================================="
echo "  重置完成摘要"
echo "=============================================="
echo "  终止进程数:   $KILLED"
echo "  删除文件数:   $REMOVED_FILES"
echo
echo "  端口最终状态:"
FINAL_BUSY=0
for port in "${DEMO_PORTS[@]}"; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "    $port: 仍被占用 ✗"
    FINAL_BUSY=1
  else
    echo "    $port: 空闲 ✓"
  fi
done
echo
if [ "$DRY_RUN" -eq 1 ]; then
  echo "  [DRY-RUN] 以上均为预演，未做任何实际修改。"
  echo "  去掉 --dry-run 重新执行即可真正清理。"
elif [ "$FINAL_BUSY" -eq 0 ]; then
  echo "  ✅ 环境已重置，现在可以重新启动演示服务。"
  echo "     例如: cd stage1c-watchdog && uv run server.py --port 19012"
else
  echo "  ⚠️  仍有端口被占用，请按上面的提示检查后重试。"
fi
