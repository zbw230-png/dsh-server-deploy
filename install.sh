#!/usr/bin/env bash
# 在 Ubuntu/Debian 上把 DeepSeek Harness 装成常驻 Web 服务：
#   * 只监听 127.0.0.1，外部只能通过 SSH 隧道访问
#   * 每个项目一个 systemd 实例（dsh-agent@<项目>），端口从 /etc/dsh/<项目>.env 读取
# 用法：
#   sudo bash install.sh                 # 项目 main，端口 3080
#   sudo bash install.sh game 3081       # 第二个项目
#   DEEPSEEK_API_KEY=sk-... sudo -E bash install.sh main 3080
set -euo pipefail

PROJECT="${1:-main}"
PORT="${2:-3080}"
AGENT_USER="agent"
BASE_DIR="/srv/dsh"
WORKSPACE="${BASE_DIR}/${PROJECT}"
ENV_FILE="/etc/dsh/${PROJECT}.env"
SERVICE="dsh-agent@${PROJECT}"
RUNNER="/usr/local/bin/dsh-agent-run"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log()  { printf '\033[36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 前置检查 ----------
[[ ${EUID} -eq 0 ]] || die "请用 root 运行：sudo bash $0"
command -v systemctl >/dev/null 2>&1 || die "这台机器没有 systemd，无法按本脚本安装"
[[ "$PROJECT" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "项目名只能用小写字母、数字和 -（例如 main、game-server）"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1024 && PORT <= 65535 )) || die "端口必须是 1024-65535 的整数"
if [[ -f /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" || "${ID:-}" == "debian" ]] || warn "当前是 ${ID:-未知}，脚本按 Ubuntu/Debian 写，继续但请留意报错"
fi

# ---------- 1. Node.js 24 ----------
node_major() { node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0; }
if ! command -v node >/dev/null 2>&1 || (( $(node_major) < 24 )); then
  log "安装 Node.js 24（NodeSource）"
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg
  curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
  apt-get install -y -qq nodejs
fi
NODE_MAJOR="$(node_major)"
(( NODE_MAJOR >= 24 )) || die "Node 版本不足：$(node -v)（DSH 需要 >= 24.9）"
log "Node $(node -v)  OK"

# ---------- 2. 专用用户 ----------
if ! id "$AGENT_USER" >/dev/null 2>&1; then
  log "创建用户 $AGENT_USER"
  useradd -m -s /bin/bash "$AGENT_USER"
fi

# ---------- 3. DSH ----------
if ! command -v dsh >/dev/null 2>&1; then
  log "安装 @deepseek-ai/dsh（全局）"
  npm install -g @deepseek-ai/dsh@latest >/dev/null
fi
DSH_BIN="$(command -v dsh)"
log "dsh ${DSH_BIN} → $("$DSH_BIN" --version)"

# ---------- 4. 工作区与配置目录 ----------
install -d -o "$AGENT_USER" -g "$AGENT_USER" -m 755 "$WORKSPACE"
install -d -m 750 /etc/dsh

# ---------- 5. 密钥 / 端口 ----------
if [[ ! -f "$ENV_FILE" ]]; then
  if [[ -n "${DEEPSEEK_API_KEY:-}" ]]; then
    printf 'DEEPSEEK_API_KEY=%s\nDSH_PORT=%s\n' "$DEEPSEEK_API_KEY" "$PORT" | install -m 600 /dev/stdin "$ENV_FILE"
    log "已写入 $ENV_FILE"
  else
    printf 'DEEPSEEK_API_KEY=sk-在此填入你的key\nDSH_PORT=%s\n' "$PORT" | install -m 600 /dev/stdin "$ENV_FILE"
    warn "没有检测到 DEEPSEEK_API_KEY，已生成模板：$ENV_FILE"
    warn "填好后 systemctl restart $SERVICE；也可以先启动，在 Web UI 的 Providers 里填"
  fi
else
  log "沿用已有 $ENV_FILE"
  grep -q '^DSH_PORT=' "$ENV_FILE" || echo "DSH_PORT=$PORT" >> "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"
chown "$AGENT_USER:$AGENT_USER" "$ENV_FILE"

# ---------- 6. 运行包装 + systemd 单元 ----------
sed "s|@DSH_BIN@|$DSH_BIN|g" "$HERE/dsh-agent-run" | install -m 755 /dev/stdin "$RUNNER"
install -m 644 "$HERE/dsh-agent@.service" /etc/systemd/system/dsh-agent@.service
systemctl daemon-reload
systemctl enable --now "$SERVICE"

# ---------- 7. 结果 ----------
sleep 2
if ! systemctl is-active --quiet "$SERVICE"; then
  journalctl -u "$SERVICE" -n 40 --no-pager || true
  die "服务没起来，先看上面的日志"
fi

log "已启动 $SERVICE（127.0.0.1:$PORT）"
echo
echo "项目目录：$WORKSPACE"
echo "取启动 token（每次重启都变）："
echo "  journalctl -u $SERVICE --no-pager | grep -Eo 'http://127\\.0\\.0\\.1:[0-9]+/\\?token=[A-Za-z0-9._~-]+' | tail -1"
echo
echo "本机开隧道："
echo "  ssh -N -L $PORT:127.0.0.1:$PORT <用户名>@<服务器地址>"
echo
echo "然后浏览器打开上面那条带 token 的 URL。"
