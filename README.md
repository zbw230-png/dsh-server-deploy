# 在 Ubuntu 上长期运行 DSH（只用 SSH 访问）

把 DeepSeek Harness 装成一台服务器上的常驻 agent：进程只监听 `127.0.0.1`，你在本机用一条 SSH 隧道进浏览器使用。会话、文件、git 都在服务器上，关掉笔记本也不影响它继续跑定时任务。

| 文件 | 作用 |
|---|---|
| `install.sh` | 一键安装：Node 24 → 新建 `agent` 用户 → 装 dsh → 建工作区/密钥文件 → 装 systemd 单元 → 启动 |
| `dsh-agent@.service` | systemd 模板单元，`%i` = 项目名，一个项目一个实例 |
| `dsh-agent-run` | 启动包装（从环境文件读端口，只绑 127.0.0.1） |
| `check.sh` | 安装后自检：服务、监听地址、HTTP、真实跑一条 headless 任务、取 token |

## 前置条件

- Ubuntu 22.04 / 24.04（Debian 12 也行），有 root / sudo，systemd 在跑
- 本机能 `ssh` 到服务器（建议密钥登录，别用密码）
- 一个 DeepSeek API Key（也可以用 DeepSeek 账号登录，见文末）

## 一、拷到服务器并安装

在**本机**执行（把用户名/地址换成你的）：

```bash
scp -r dsh-server-deploy user@your-server:/tmp/
ssh user@your-server 'sudo DEEPSEEK_API_KEY=sk-你的key bash /tmp/dsh-server-deploy/install.sh main 3080'
```

脚本会做这些事，并打印结果：

- 没有 Node ≥ 24.9 就用 NodeSource 装 Node 24
- 建 `/srv/dsh/main`（agent 的工作区，也是它的权限根）
- 写 `/etc/dsh/main.env`（`0600`，含 `DEEPSEEK_API_KEY` 和 `DSH_PORT`）
- 装并启用 `dsh-agent@main.service`，开机自启、崩溃自动重启

> Key 写在 `sudo VAR=...` 前面会进 shell history。更干净的做法：先在服务器上 `nano /etc/dsh/main.env` 填好再跑 `sudo bash install.sh main 3080`（脚本检测到文件已存在就沿用，不会覆盖）。

关键约束：端口只能绑具体 IP，脚本固定 `127.0.0.1`；**不要**改成 `0.0.0.0`。

## 二、自检

```bash
ssh user@your-server 'sudo bash /tmp/dsh-server-deploy/check.sh main'
```

预期依次看到：服务运行中 → 只监听 `127.0.0.1:3080` → HTTP 200 → headless 任务返回「正常」→ 打印当前带 token 的访问地址。

## 三、从本机访问

**取 token**（每次重启都会变，服务日志里有）：

```bash
ssh user@your-server "sudo journalctl -u dsh-agent@main --no-pager | grep -Eo 'http://127\.0\.0\.1:[0-9]+/\?token=[A-Za-z0-9._~-]+' | tail -1"
```

**建隧道**（放在一个常驻终端里）：

```bash
ssh -N -L 3080:127.0.0.1:3080 user@your-server
```

然后本机浏览器打开上面那条 `http://127.0.0.1:3080/?token=…`。想省事就写进 `~/.ssh/config`：

```
Host dsh
    HostName your-server
    User user
    LocalForward 3080 127.0.0.1:3080
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

以后 `ssh -N dsh` 就通了；断线它会自己收尸，不会留下半死的转发。

> token 等于进程凭据：拿到 URL 的人就能操作你的 agent。它只在你本机的隧道里传输，不会经过公网，所以**别**把端口暴露到公网、别把 URL 贴到聊天群。

## 四、当作「长期项目」来用

- **项目就是一个目录**：`/srv/dsh/main`。在里面 `git init`，让 agent 直接改代码、跑测试、提交。workspace 之外它默认没有写权限。
- **会话不会丢**：会话记录在 `/home/agent/.dsh/sessions`，服务重启、隧道断开、你换电脑都还在；用新 token 打开后左侧会话列表里能接着聊。
- **多项目**：每个项目一个实例、一个端口，互不干扰：

  ```bash
  ssh user@your-server 'sudo bash /tmp/dsh-server-deploy/install.sh game 3081'
  # 本机：ssh -N -L 3081:127.0.0.1:3081 user@your-server
  ```

- **夜里让它干活**：Web 进程常驻时，直接让 agent 建 schedule 任务（rrule/cron，投递到新会话），比如「每天 8:00 跑一遍测试并把失败摘要写进 `reports/`」。它依赖这个进程活着，`systemd` 的 `Restart=always` 正好配套。
- **一次性脚本**：不用起 UI，SSH 直接跑：

  ```bash
  ssh user@your-server 'sudo -u agent bash -lc "cd /srv/dsh/main && set -a && . /etc/dsh/main.env && set +a && dsh headless --permission-mode workspace-write --approval-policy never \"检查依赖漏洞并写报告\""'
  ```

## 五、运维

| 需求 | 命令 |
|---|---|
| 看状态 | `systemctl status dsh-agent@main` |
| 看日志 | `journalctl -u dsh-agent@main -f` |
| 重启 | `systemctl restart dsh-agent@main` |
| 停止 / 禁用 | `systemctl disable --now dsh-agent@main` |
| 升级 DSH | `sudo npm i -g @deepseek-ai/dsh@latest && sudo systemctl restart dsh-agent@main` |
| 备份 | `sudo tar czf /var/backups/dsh-$(date +%F).tgz /srv/dsh /home/agent/.dsh /etc/dsh` |
| 磁盘 | 会话和日志都在 `~agent/.dsh`；旧会话可删，`journalctl --vacuum-time=14d` 清日志 |

备份包含会话正文与 API key（`/etc/dsh`），tar 包本身也要 `chmod 600`。

## 六、安全清单

1. **不要** `--host 0.0.0.0`、不要把 3080 开进安全组/防火墙公网规则；本方案只靠 SSH 隧道。
2. 用独立用户 `agent` 跑，不要 root。默认它没有 sudo；确需 sudo 时用最小 NOPASSWD 白名单，并清楚这等于把该权限交给模型。
3. 密钥只放 `/etc/dsh/*.env`（`0600`）或 Web UI 的 Providers，别提交进 git、别写进仓库的 `.env`。
4. systemd 单元已做基础加固（`NoNewPrivileges`、`PrivateTmp`、`ProtectSystem=full`）。想更严可以加 `ProtectHome=read-only` + `ReadWritePaths=/srv/dsh/<项目> /home/agent`，但要先确认会话还能写进 `~agent/.dsh`；要写 `/opt` 之类就加进 `ReadWritePaths=`，别整套关掉。
5. 删服务器前先 `systemctl disable --now`，再 `userdel -r agent` 并删 `/srv/dsh`、`/etc/dsh`。

## 七、排错

| 症状 | 处理 |
|---|---|
| `install.sh` 报 Node 版本不足 | 服务器上 `node -v` 低于 24.9；确认 NodeSource 装的是 24，`hash -r` 后再试 |
| 服务起不来 | `journalctl -u dsh-agent@main -n 60`，常见是端口被占、env 文件权限不对、`/srv/dsh/main` 属主不是 agent |
| 隧道通了但页面打不开 | 确认访问的是日志里最新那条 token URL（重启后旧 token 失效） |
| 页面能开、消息不回复 | `check.sh` 第 4 步会暴露：多半是 `DEEPSEEK_API_KEY` 没填或服务器出不了外网 |
| 403 | 只出现在反代场景（本方案没有反代），检查是否误加了 `--public-url`/`--trusted-host` |
| 想换端口 | 改 `/etc/dsh/main.env` 的 `DSH_PORT`，`systemctl restart dsh-agent@main`，隧道端口同步改 |
| 中文文件名乱码 | 服务器 `locale` 设成 `en_US.UTF-8` 或 `C.UTF-8`，`locale-gen` 后重启服务 |

## 八、用 DeepSeek 账号而不是 API Key

不用 key 也能跑：启动后打开 Web UI → 设置 → Providers，用 DeepSeek 账号登录，凭证保存在 `~agent/.dsh` 的账号存储里（不进 git）。这种方式下 `check.sh` 第 4 步的 headless 任务同样能通过。把 `/etc/dsh/main.env` 里的 `DEEPSEEK_API_KEY` 留成占位值即可，或删掉那一行。
