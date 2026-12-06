# my-snell

Debian / Ubuntu 专用的 **Snell v6** 一键安装与管理脚本。

本项目只保留 Snell v6：不再支持 v4 / v5，也不再提供 CentOS / RHEL / Alpine / Docker 方案，仓库仅保留一个脚本与必要文档。

## 功能

- 一键安装 Snell v6，自动匹配 `amd64` / `aarch64` / `i386` 架构
- systemd 托管，独立 `snell` 用户运行，限制权限
- 安装 / 卸载 / 查看配置 / 修改端口、PSK、DNS、加密模式
- 多用户多端口，每个用户独立 systemd 服务
- 自动放行 UFW / iptables / nftables 端口
- 导出 Surge 配置、Throne（sing-box）JSON、Clash（Mihomo）YAML、`snell://` 链接
- 提供 `my-snell` 管理命令，支持脚本自更新

## 支持环境

| 项目 | 要求 |
|------|------|
| 系统 | Debian 11+、Ubuntu 20.04+（Debian 系） |
| 架构 | `x86_64` / `aarch64` / `i386`（Snell v6 不支持 armv7） |
| 权限 | root |
| 依赖 | systemd、curl（缺依赖时脚本会用 apt 自动安装） |

## 安装

推荐先下载再运行（保留交互菜单，并支持脚本自更新）：

```bash
curl -fsSL -o my-snell.sh \
  https://raw.githubusercontent.com/flyto23/my-snell/main/my-snell.sh
sudo bash my-snell.sh   # 已经是 root 时直接: bash my-snell.sh
```

也可以一条命令下载到临时目录后运行：

```bash
curl -fsSL -o /tmp/my-snell.sh \
  https://raw.githubusercontent.com/flyto23/my-snell/main/my-snell.sh && sudo bash /tmp/my-snell.sh
```

> 不要用 `sudo bash <(curl ...)` 或 `curl ... | bash`：前者会因 sudo 关闭 `/dev/fd` 报 `No such file or directory`，后者会让脚本占用 stdin 导致安装过程无法交互输入。

安装完成后，终端输入 `my-snell` 可随时进入管理菜单。

## 管理菜单

| 选项 | 功能 |
|------|------|
| 1 | 安装 Snell |
| 2 | 卸载 Snell |
| 3 | 查看配置与导出客户端文件 |
| 4 | 修改端口 / PSK / DNS / 加密模式 / IPv6 监听 |
| 5 | 多用户管理 |
| 6 | 重启服务 |
| 7 | 服务状态 |
| 8 | 更新脚本 |
| 0 | 退出 |

多用户菜单支持查看所有用户、添加、删除、修改配置和查看单个用户的详细配置。

## Snell v6 注意事项

- 客户端必须使用 **version = 6**，v4 / v5 客户端无法连接。
- 客户端与服务端的 `mode` 必须完全一致：`default` / `unshaped` / `unsafe-raw`。
- `unsafe-raw` 为明文传输，仅在完全可信的链路中使用。
- PSK 长度必须为 **12 ~ 255 字节**，脚本会自动生成 24 位随机 PSK。
- `default` 模式提供流量混淆 + AES 加密，推荐日常使用。
- DNS 解析偏好可选 `default`、`prefer-ipv4`、`prefer-ipv6`、`ipv4-only`、`ipv6-only`。
- 只有服务实际监听 IPv6 且服务器 IPv6 出口可用（能访问 IPv6 回显服务）时才导出 IPv6 节点；客户端所在网络也需支持 IPv6 才能使用该节点。
- 如果 `ip -6 addr` 有公网地址但 `curl -6 https://api6.ipify.org` 无输出，说明 IPv6 路由/网关不可用，此时即使导出 IPv6 节点也无法连接。

## 文件位置

| 路径 | 说明 |
|------|------|
| `/usr/local/bin/snell-server` | Snell v6 二进制 |
| `/usr/local/bin/my-snell` | 管理命令 |
| `/etc/snell/users/snell-main.conf` | 主用户配置 |
| `/etc/snell/users/snell-<端口>.conf` | 多用户配置 |
| `/etc/snell/clients/` | 导出的客户端配置文件 |
| `/etc/systemd/system/snell.service` | 主服务 |
| `/etc/systemd/system/snell-<端口>.service` | 多用户服务 |

## 卸载

在管理菜单选择「2. 卸载 Snell」即可，脚本会停止并删除相关服务、配置、二进制和 `my-snell` 命令。

## 许可证

[GPL-3.0](LICENSE)

---

本项目基于 [jinqians/snell](https://github.com/jinqians/snell) 精简改造，感谢原作者。
