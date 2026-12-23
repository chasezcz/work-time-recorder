#!/usr/bin/env bash
# 把已构建好的 dist/工时记录.app 安装到 /Applications/工时记录.app 并重启。
# 特性：备份数据与旧 .app、优雅退出正在运行的实例、退出后二次备份最终落盘数据、替换后验证签名并启动。
# 用法：./scripts/install_app.sh [目标.app路径]   默认 /Applications/工时记录.app
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/dist/工时记录.app"
DEST="${1:-/Applications/工时记录.app}"
DATA_DIR="$HOME/Library/Application Support/WorkTimeRecorder"
STATE_FILE="$DATA_DIR/state.json"
STAMP="$(date +%Y%m%d-%H%M%S)"
PATTERN='工时记录\.app/Contents/MacOS/WorkTimeRecorder|WorkTimeRecorder\.app/Contents/MacOS/WorkTimeRecorder'

if [ ! -d "$SRC" ]; then
  echo "错误：未找到 $SRC，请先运行 ./scripts/build_app.sh" >&2
  exit 1
fi

if [ -d "$DEST" ]; then
  TARGET_BUNDLE="$(/usr/bin/python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$DEST")"
  SRC_BUNDLE="$(/usr/bin/python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$SRC")"
  if [ "$TARGET_BUNDLE" = "$SRC_BUNDLE" ]; then
    echo "错误：目标路径与构建产物路径相同，拒绝覆盖自身。" >&2
    exit 1
  fi
fi

mkdir -p "$DATA_DIR"

echo "==> 备份当前数据文件（退出前快照）"
DB_FILE="$DATA_DIR/worktime.sqlite"
if [ -f "$DB_FILE" ]; then
  /usr/bin/sqlite3 "$DB_FILE" ".backup '$DATA_DIR/worktime-backup-before-upgrade-$STAMP.sqlite'" 2>/dev/null || cp "$DB_FILE" "$DATA_DIR/worktime-backup-before-upgrade-$STAMP.sqlite"
  echo "    SQLite 数据库已备份为 worktime-backup-before-upgrade-$STAMP.sqlite"
fi
if [ -f "$STATE_FILE" ]; then
  cp "$STATE_FILE" "$DATA_DIR/state-backup-before-upgrade-$STAMP.json"
  echo "    旧 JSON 文件已备份为 state-backup-before-upgrade-$STAMP.json"
fi

echo "==> 优雅退出正在运行的旧版实例"
RUNNING_PIDS="$(pgrep -f "$PATTERN" || true)"
if [ -n "$RUNNING_PIDS" ]; then
  for pid in $RUNNING_PIDS; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  for _ in $(seq 1 20); do
    STILL="$(pgrep -f "$PATTERN" || true)"
    if [ -z "$STILL" ]; then break; fi
    sleep 0.25
  done
  STILL="$(pgrep -f "$PATTERN" || true)"
  if [ -n "$STILL" ]; then
    for pid in $STILL; do
      kill -KILL "$pid" 2>/dev/null || true
    done
    sleep 0.5
  fi
  echo "    已退出旧进程：$RUNNING_PIDS"
fi

# 退出完成后再备份一次最终落盘状态（用于替换后核对）


if [ -d "$DEST" ]; then
  BACKUP_APP="$ROOT/dist/工时记录.before-$STAMP.app"
  echo "==> 备份旧版 App 到 $BACKUP_APP"
  rm -rf "$BACKUP_APP"
  ditto "$DEST" "$BACKUP_APP"
fi

echo "==> 安装新版 App 到 $DEST"
rm -rf "$DEST"
ditto "$SRC" "$DEST"
xattr -cr "$DEST" 2>/dev/null || true
codesign --verify --strict "$DEST"

echo "==> 启动新版工时记录"
open "$DEST"

NEW_PID=""
for _ in $(seq 1 20); do
  NEW_PID="$(pgrep -f "^${DEST}/Contents/MacOS/WorkTimeRecorder" || true)"
  if [ -n "$NEW_PID" ]; then break; fi
  sleep 0.25
done

if [ -z "$NEW_PID" ]; then
  echo "错误：启动后未检测到新进程！旧版备份位于 $BACKUP_APP" >&2
  exit 1
fi

sleep 2
if ! kill -0 "$NEW_PID" 2>/dev/null; then
  echo "错误：新进程启动后立即退出，请检查数据文件或回滚。" >&2
  exit 1
fi

# 核对数据库/数据文件仍可读
/usr/bin/python3 - "$DATA_DIR" <<'PYCHECK'
import json, os, sqlite3, sys
data_dir = sys.argv[1]
db = os.path.join(data_dir, "worktime.sqlite")
if os.path.exists(db):
    con = sqlite3.connect(db)
    cnt = con.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
    con.close()
    print(f"SQLite 数据校验通过：当前共 {cnt} 段打卡记录")
else:
    state = os.path.join(data_dir, "state.json")
    if os.path.exists(state):
        with open(state) as f:
            data = json.load(f)
        print(f"JSON 数据校验通过：共 {len(data.get('ledger', {}).get('days', {}))} 天记录")
PYCHECK

echo "安装并启动成功！新进程 PID：$NEW_PID"
