#!/usr/bin/env bash
# 装完后的自检：服务状态、监听地址、HTTP 可达、真实跑一条 headless 任务。
# 用法：sudo bash check.sh [项目名]
set -euo pipefail

PROJECT="${1:-main}"
SERVICE="dsh-agent@${PROJECT}"
ENV_FILE="/etc/dsh/${PROJECT}.env"
WORKSPACE="/srv/dsh/${PROJECT}"

pass() { printf '\033[32m[OK]\033[0m %s\n' "$*"; }
fail() { printf '\033[31m[FAIL]\033[0m %s\n' "$*"; exit 1; }

[[ ${EUID} -eq 0 ]] || fail "用 root 跑：sudo bash check.sh ${PROJECT}"
[[ -f "$ENV_FILE" ]] || fail "找不到 $ENV_FILE（项目没装？）"

PORT="$(grep -E '^DSH_PORT=' "$ENV_FILE" | cut -d= -f2 | tr -d ' ')"
PORT="${PORT:-3080}"

# 1. 服务
systemctl is-active --quiet "$SERVICE" || fail "$SERVICE 未运行：journalctl -u $SERVICE -n 50"
pass "$SERVICE 运行中（PID $(systemctl show -p MainPID --value "$SERVICE")）"

# 2. 只监听 loopback
LISTEN="$(ss -ltn "( sport = :$PORT )" 2>/dev/null || true)"
if printf '%s' "$LISTEN" | grep -q '127.0.0.1'; then
  pass "只监听 127.0.0.1:$PORT"
elif printf '%s' "$LISTEN" | grep -qE '0\.0\.0\.0|\*:'; then
  fail "端口 $PORT 监听在公网地址上，检查启动参数是否为 --host 127.0.0.1"
else
  fail "端口 $PORT 没有在监听：journalctl -u $SERVICE -n 50"
fi

# 3. HTTP
CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${PORT}/" || true)"
case "$CODE" in
  200|302|303) pass "HTTP 响应 $CODE" ;;
  *) fail "HTTP 响应 $CODE（预期 200/302/303）" ;;
esac

# 4. 真实任务（systemd-run 复用服务的环境文件与工作目录）
DSH_BIN="$(command -v dsh || true)"
DSH_BIN="${DSH_BIN:-/usr/local/bin/dsh}"
if [[ -x "$DSH_BIN" ]]; then
  OUT="$(systemd-run --quiet --pipe --wait --collect --uid=agent \
      --property=WorkingDirectory="$WORKSPACE" \
      --property=EnvironmentFile="$ENV_FILE" \
      --property=Environment=HOME=/home/agent \
      "$DSH_BIN" headless --approval-policy never "只回复两个字：正常" 2>/dev/null | tr -d '\r' | tail -3 || true)"
  if printf '%s' "$OUT" | grep -q '正常'; then
    pass "headless 任务跑通：$(printf '%s' "$OUT" | tail -1)"
  else
    printf '%s\n' "$OUT" >&2
    fail "headless 任务失败：多半是 DEEPSEEK_API_KEY 没填或服务器出不了外网"
  fi
else
  fail "找不到 dsh 可执行文件（$DSH_BIN）"
fi

# 5. token
TOKEN_URL="$(journalctl -u "$SERVICE" --no-pager 2>/dev/null | grep -Eo "http://127\\.0\\.0\\.1:[0-9]+/\\?token=[A-Za-z0-9._~-]+" | tail -1 || true)"
if [[ -n "$TOKEN_URL" ]]; then
  pass "当前访问地址：$TOKEN_URL"
else
  printf '\033[33m[!]\033[0m 日志里没找到 token，重启一次再看：sudo systemctl restart %s\n' "$SERVICE"
fi
