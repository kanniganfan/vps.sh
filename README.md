# vps.sh — 容器秒变 VPS

在任何 Linux 容器 / 服务器里一键开启 SSH，自动打通公网访问，把容器变成一台可以随时远程登录的「服务器」。

支持运行在：各种 PaaS 容器（HuggingFace Space / Replit / Railway / Fly.io / Render / 各种免费容器平台）、CodeSandbox、GitHub Codespaces、Docker 容器、WSL、任意 Linux 主机。

## 一键使用

```bash
# 最简单: 一键安装
curl -fsSL https://raw.githubusercontent.com/kanniganfan/vps.sh/main/vps.sh | bash

# 带密码
curl -fsSL https://raw.githubusercontent.com/kanniganfan/vps.sh/main/vps.sh | bash -s -- --password mypass

# 指定端口 / 指定隧道
curl -fsSL https://raw.githubusercontent.com/kanniganfan/vps.sh/main/vps.sh | bash -s -- --port 2222 --tunnel bore
```

执行完成后会输出连接信息：主机、端口、用户名、私钥路径，以及可直接粘贴的 `~/.ssh/config` 片段。把私钥下载到本地，之后 `ssh vps-<user>` 即可登录，整个容器就像你自己的 VPS 一样用。

## 特性

- **自动适配发行版**：Debian / Ubuntu / Alpine / CentOS / Fedora / Arch / openSUSE，自动选择 apt / apk / yum / dnf / pacman / zypper
- **root 与非 root 通用**：非 root 环境自动用当前用户 + 高位端口配置
- **自动暴露公网**（容器通常没有公网端口）：
  | 模式 | 说明 |
  |---|---|
  | `auto`（默认） | 自动选择可用的匿名隧道 |
  | `bore` | [bore.pub](https://github.com/ekzhang/bore) 匿名免费 TCP 隧道，无需注册 |
  | `localrun` | [localhost.run](https://localhost.run) 免费匿名 SSH 反向隧道 |
  | `cloudflare` | Cloudflare quick tunnel（需客户端 cloudflared） |
  | `direct` | 容器本身有公网端口时直连 |
  | `none` | 只开 SSH，不暴露网络 |
- **密钥自动生成**：生成专用密钥对，公钥自动写入 authorized_keys，私钥路径直接给出
- **重启自恢复**：写入 rc.local / cron @reboot，容器重启后自动恢复 sshd + 隧道
- **幂等**：重复运行不会破坏已有配置

## 参数

| 参数 | 说明 |
|---|---|
| `--password xxx` | 同时开启密码登录 |
| `--port 2222` | SSH 监听端口（默认 22） |
| `--tunnel bore\|localrun\|cloudflare\|direct\|none\|auto` | 指定网络暴露方式 |
| `--direct` | 直连模式（等价 `--tunnel direct`） |
| `--public-ip 1.2.3.4` | 手动指定公网 IP |
| `--restore` | 恢复模式：重启 sshd 和隧道（开机自启内部使用） |

## 原理

1. 探测环境（架构 / 发行版 / root 权限 / systemd）
2. 安装 openssh-server 并生成主机密钥与客户端密钥
3. 配置 sshd（密钥认证，可加密码），启动并持久化
4. 检测公网出口；容器无公网端口时通过匿名隧道（bore.pub / localhost.run）把 SSH 端口暴露到公网
5. 打印连接信息 + ssh config 片段

## 注意事项

- 免费匿名隧道（bore / localrun）重启后地址会变化，跑完输出里会给出隧道日志路径，重跑脚本即可拿到新地址
- 想要固定域名可自行配置 Cloudflare / ngrok token 类方案
- 仅用于你自己拥有或有权测试的容器环境

## 开发

```bash
bash -n vps.sh   # 语法检查
```
