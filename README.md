# sshptop

用 **natapp 内网穿透** 把一台内网 Linux 机器（下称"目标机"）的 SSH 暴露到公网，
让 Windows 侧一条命令登录：`ssh nj`。

- 目标机侧一键安装：`install.sh`（装客户端、校验端口映射；开机自启默认不装，要常驻再加 `--autostart`）
- Windows 侧一键部署 + 配 ssh 别名 + 验证登录：`install.ps1`
- 登录/传文件快捷方式：`nj.cmd`、`nj-put.cmd`、`nj-get.cmd`

> 仓库里所有示例参数（IP / 用户名 / token / 隧道域名）都是**占位符**。
> 自己部署时把真实值填进命令，或写在本地 `local-notes.md`（已在 `.gitignore` 里，不会入库）。

## 为什么需要这个

natapp 是"由内向外"的映射：**客户端必须跑在你要 SSH 进去的那台机器上**，
发起端不装客户端，只认 `域名:端口`。所以流程是：

```
Windows（任意网络）                natapp 中转                       目标机（内网）
ssh nj  ────────────────────>  your-domain.natapp.cc:48484  ────>  natapp 客户端 → 127.0.0.1:22
```

三个必须踩对的点：

1. **必须用 TCP 隧道**。Web 隧道只转发 HTTP(S)，SSH 走不了。
2. **隧道的「本地端口」必须是 22**（natapp 新建 TCP 隧道默认是 80）。只能在
   <https://natapp.cn/tunnel/lists> 里改，改完必须重启客户端。`install.sh` 会硬校验这一点。
3. 免费隧道的公网地址会变；需要在控制台换成 VIP TCP（地址固定）。

## 快速开始

Windows 侧（把示例值换成你的）：

```powershell
cd <仓库目录>

# 1) 一键部署到目标机（目标机需已开 sshd 且你能免密 ssh 过去）
.\install.cmd -Target 192.168.1.50 -SshUser user -Token <TCP隧道token> `
              -IdentityFile C:\Users\you\.ssh\id_ed25519_board

# 2) 登录
ssh nj

# 3) 隧道地址变了，只改本机
.\install.cmd -Addr your-domain.natapp.cc:48484 -User user -NoConnect

# 4) 卸载（停隧道 + 去自启）
.\install.cmd -Target 192.168.1.50 -SshUser user -IdentityFile C:\Users\you\.ssh\id_ed25519_board -Uninstall
```

目标机侧单独跑（不需要 Windows）：

```bash
bash install.sh --token <TCP隧道token>    # 安装 / 换隧道
bash install.sh --status                  # 看地址、是否 online、local 对不对
bash install.sh --restart                 # 改完控制台配置后重启
bash install.sh --uninstall               # 停隧道 + 去自启
bash install.sh --token <token> --json    # 给其它脚本解析
```

## 换了一台目标机怎么办

Windows 侧只有一件事：把 `Host nj` 指到新机器的隧道地址 / 用户 / 私钥。

```powershell
# 情况 A：新机器已经装好，隧道地址已知
.\install.cmd -Addr <隧道域名:端口> -User <新用户> -IdentityFile C:\Users\you\.ssh\<新私钥> -ResetHostKey

# 情况 B：新机器能从本机直接 ssh 到 —— 一条命令连部署带本机配置
.\install.cmd -Target <新IP> -SshUser <新用户> -Token <新隧道token> -IdentityFile <新私钥> -ResetHostKey

ssh nj      # 验证（脚本里也会自动验证一次）
```

三个容易忘的点：

1. **旧机器上把客户端停掉**：`bash install.sh --uninstall`。同一条 token 跑两个客户端会报 `already_registered`。
2. **新机器沿用同一个公网地址时**（比如固定地址隧道换了后端机器），主机密钥会变，ssh 会拒绝连接
   （`REMOTE HOST IDENTIFICATION HAS CHANGED`）。加 `-ResetHostKey` 即可，等价于手动
   `ssh-keygen -R "[host]:port" -f C:\Users\you\.ssh\known_hosts_nj`。
   `StrictHostKeyChecking accept-new` 只接受"没见过的主机"，不会覆盖"见过但变了"的主机。
3. **新机器要先能免密登录**：`sshd` 在跑、你的公钥在 `~/.ssh/authorized_keys`。
   Windows 没有 `ssh-copy-id`，用这个代替：
   ```powershell
   type $env:USERPROFILE\.ssh\id_ed25519_board.pub | ssh user@<新IP> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
   ```

`nj.cmd` / `nj-put.cmd` / `nj-get.cmd` 都读 `Host nj`，所以改完别名它们自动跟着走，不用再动。

### 装的时候自动注销旧客户端

natapp 的规则是 **一个 authtoken 同时只能给一台机器用**，两台同时跑会互相顶（官方 FAQ：出现 `Reconnecting...`
就检查是不是别处也开了客户端）。客户端本身没有"踢掉旧会话"的开关，所以脚本用两种方式自动接管：

| 场景 | 做法 |
|---|---|
| 同一台机器重装 | **默认自动**：`install.sh` 启动前会按 cmdline 里的 authtoken 精准杀掉本机同 token 的旧客户端；如果它是 systemd 服务拉起的，会尝试 `sudo -n systemctl stop` 并在没权限时提示你手动停 |
| 换到另一台机器 | 新机器能 ssh 到旧机器时：`bash install.sh --token <token> --stop-old user@旧机IP`；或从 Windows：<br>`.\install.cmd -StopOld user@旧机IP -StopOldKey <私钥> [-StopOldPort 22] -Token <token>`（可单独执行，只停不部署） |
| 旧机器已经失联 | 只能等它自己掉线或到那台机器上 `bash install.sh --uninstall` / `pkill -x natapp` |

另外**启动前会先做网络自检**（解析 + 访问 `auth.natapp.cn`）：不通就拒绝启动，避免像"新机器 DNS 坏了却把旧机器顶掉、结果两边都连不上"这种事。确需硬来加 `--force`。

## Windows 上怎么用

### 1. 终端

PowerShell / cmd / Windows Terminal 都行：

```powershell
ssh nj                          # 登录
ssh nj "uname -a; uptime"       # 跑一条命令就回来
ssh nj -L 8080:127.0.0.1:8080   # 把目标机的 8080 拉到本机，浏览器开 http://127.0.0.1:8080
ssh nj -D 1080                  # SOCKS 代理（工具走 127.0.0.1:1080）
```

双击 `nj.cmd` 也能登录，参数原样传给 ssh。

### 2. 传文件

```powershell
nj-put.cmd D:\work\test.py /home/user/       # 上传（不写远端路径就落到 ~/）
nj-get.cmd /home/user/out.log D:\work\       # 下载
nj-get.cmd /home/user/results                # 整个目录拉到当前目录
```

等价于 `scp -r 本地 nj:远端`。图形界面用 WinSCP：协议 `SFTP`、主机=你的隧道域名、
端口=隧道端口、用户=目标机用户、私钥=对应私钥文件。

### 3. VS Code Remote-SSH

1. 装扩展 `ms-vscode-remote.remote-ssh`
2. `Ctrl+Shift+P` → `Remote-SSH: Connect to Host…` → 选 `nj`
3. 打开目标机上的工程目录

首次连接会在目标机装 vscode-server（100MB 级），会吃隧道流量；
如果当时在同一局域网，先用内网 IP 连一次装好 server，之后走隧道只传增量。

### 4. Windows 侧的坑

- 用 Windows Terminal / PowerShell / cmd；Git Bash 也行（读同一份 `~/.ssh/config`），只是自带 ssh 版本不同。
- 老版 `OpenSSH_for_Windows_7.7` 在"非真 tty"的后台脚本里，远端命令跑完客户端可能不退出
  （`GetConsoleMode ... failed`）。真终端手敲没问题；脚本里调 ssh 请参考 `install.ps1`
  的做法：放进后台 job + `__DSH_OK__` 完成标记。
- `Connection refused` = 隧道没跑（目标机 `~/natapp/run-tunnel.sh`）；
  `Permission denied (publickey)` = 私钥不对或没带 `-i`。

## install.sh（目标机侧）做了什么

| 步骤 | 说明 |
| --- | --- |
| 1 | 检查 `<ssh-port>`（默认 22）在监听，没监听就报错并给出装 sshd 的命令 |
| 2 | 装 natapp 客户端到 `~/natapp`（已存在则跳过） |
| 3 | 生成 `~/natapp/run-tunnel.sh`（pidfile、等端口释放、日志滚动）和 `status.sh` |
| 4 | 后台拉起隧道，轮询状态行等 `status=online`（`tcp_port_in_use` / `already_registered` 自动重试，最多 4 次） |
| 5 | **硬校验 `local=127.0.0.1:<ssh端口>`**，不是就直接失败并告诉你去控制台改「本地端口」 |
| 6 | **默认不装开机自启**；加 `--autostart` 才写 `crontab @reboot`（不需要 sudo，幂等；不加则顺手清掉旧的那行） |
| 7 | 打印公网地址 + ssh 命令，存 `~/natapp/client-info.txt`、状态存 `~/natapp/install.env` |

可选参数：`--ssh-port N`、`--wait 秒`（等 online 时长，默认 60）、`--autostart`（写开机自启，默认不写）、
`--stop-old 用户@旧机IP`（先停掉旧机器上的同 token 客户端）、`--force`（跳过网络自检）、
`--harden`（关密码登录，需 sudo 免密）、`--json`、`--status`、`--restart`、`--uninstall`。

## install.ps1（Windows 侧）做了什么

- 把 `install.sh` base64 内联传给目标机执行（不用 scp，一条 ssh 命令搞定），读回它输出的 JSON；
- 把公网地址写进 `~/.ssh/config` 的 `Host <Alias>`（默认 `nj`），带 keepalive 与独立 known_hosts 文件；
- 通过隧道真登录一次做验证（`hostname` / `whoami`）；
- 参数：`-Target -SshUser -Token -IdentityFile -Alias -RemotePort -Harden -NoConnect -NoLogin -Uninstall -TimeoutSec`。
- `-NoLogin` 只验证不登录，`-NoConnect` 只配置不验证，`-Uninstall` 卸载。

## 文件

| 文件 | 用途 |
| --- | --- |
| `install.sh` | 目标机安装脚本（核心逻辑） |
| `install.ps1` / `install.cmd` | Windows 侧：远程部署 + 配本机别名 + 验证 |
| `nj.cmd` | 登录快捷方式（`ssh nj %*`，可带远端命令 / `-L` / `-D`） |
| `nj-put.cmd` / `nj-get.cmd` | 上传 / 下载快捷方式（scp 封装） |
| `ssh-nj.ps1` / `ssh-nj.cmd` | 只改隧道地址时用（`install.ps1 -Addr` 的简写） |
| `local-notes.md` | **本地私有**：真实 IP/用户名/token（已 gitignore） |

目标机侧生成的文件：`~/natapp/{natapp,run-tunnel.sh,status.sh,natapp.log,install.env,client-info.txt}`。

## 安全

把 SSH 端口挂到公网 = 全网可见，务必：

```bash
# 目标机上：只允许密钥登录
sudo sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sudo systemctl restart ssh
```

或在 natapp 控制台给隧道开「访问令牌 / IP 白名单」。

**不要把 authtoken 提交进仓库**：token 泄漏 = 别人可以接管你的隧道。

## 排障

| 现象 | 处理 |
| --- | --- |
| `Connection refused` | 客户端没跑：目标机 `~/natapp/run-tunnel.sh` |
| 连上但立刻断 / 没 SSH banner | `local=` 不是 `127.0.0.1:22`：`~/natapp/status.sh` 确认，改控制台后重启 |
| `already_registered` / `tcp_port_in_use` | 重复客户端或端口没释放：`pgrep -a -x natapp`，脚本已内置重试 |
| `token_invalid` | token 不对，确认是「协议 = TCP」那条隧道的 |
| 安装脚本说 sshd 没监听 | `sudo apt-get install -y openssh-server && sudo systemctl enable --now ssh` |
| 想换回另一条隧道 | 目标机 `bash install.sh --token <另一条token>`，再改本机 `.\ssh-nj.cmd <新地址>` |
