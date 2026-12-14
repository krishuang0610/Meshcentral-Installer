# MeshCentral Installer

在全新的 Ubuntu 或 Debian 服务器上安装 MeshCentral 远程管理服务。脚本会配置 Node.js 24、MongoDB 8.0、systemd 和 Let's Encrypt，创建管理员与默认设备组，并用公司名称设置页面标题和客户端品牌。

**已有安装请勿重复执行安装命令。** 查看初始密码用 `--credentials`，评估候选版本用 `--check`。脚本不提供原地升级、数据库迁移或断点续装。

## 首次安装

先确认服务器满足以下条件。

| 项目 | 要求 |
| --- | --- |
| 系统 | Ubuntu 22.04、24.04 或 Debian 12，使用 systemd |
| 处理器 | amd64 / x86_64，系统可见 AVX 指令集 |
| 环境 | 有 root 或 sudo 权限，未安装 Node.js、MongoDB 或 MeshCentral |
| 域名 | 公网域名已解析到本机，若配置了 AAAA 记录，IPv6 也应能访问 |
| 端口 | 本机 TCP 80、443、27017 空闲。公网放行 TCP 80 和 443，27017 仅供本机使用 |

在服务器终端下载并查看 [安装脚本](install.sh)。如果系统没有 `curl`，先通过 APT 安装。

```bash
curl -fSL https://raw.githubusercontent.com/krishuang0610/Meshcentral-Installer/main/install.sh -o install.sh
less install.sh
```

按 `q` 退出查看后运行以下命令。

```bash
sudo bash install.sh
```

1. 输入公网域名，例如 `support.example.com`，不要包含协议、端口或路径。
2. 输入证书和管理员共用的邮箱、公司名称及管理员用户名。用户名以小写字母开头，最多 32 位，可包含小写字母、数字、点、下划线和短横线。
3. 选择 npm 发布通道。回车使用 `stable`，输入 `latest` 选择最新版。也可在启动时指定 `sudo bash install.sh stable` 或 `sudo bash install.sh latest`。
4. 查看依赖审计结果。发现高危或严重风险时，回车停止。仅在评估并接受风险后输入大写 `INSTALL` 继续。此时系统可能已安装基础工具、软件源和 Node.js。
5. 管理员验证通过后，交互式终端会显示后台地址、用户名和初始密码。等待受信任的 HTTPS 证书、设备组及最终检查通过，看到“安装完成”后再登录。

首次登录后请更换管理员密码。脚本默认关闭公开注册和插件，启用 WebRTC，并为远程桌面、终端和文件访问配置通知及用户确认。

## 查看初始登录信息

在下载脚本的目录运行以下命令。等待证书期间也可以另开一个 SSH 窗口查看。

```bash
sudo bash install.sh --credentials
```

此命令读取本机保存的**初始密码**，不会重置密码。修改密码后，文件里的旧密码不会自动更新。输出重定向或通过管道传递时，脚本会隐藏密码。

完整凭据保存在 `/root/meshcentral-install/credentials.txt`，其中还包含 MongoDB 管理账户和应用账户的密码。请勿将文件内容、终端截图或带密码的配置发到公开渠道。

## 只检查版本和依赖

在装有 Node.js 和 npm 的机器上，可分别检查两个通道。检查使用临时目录，不修改现有服务或项目依赖。

```bash
bash install.sh --check stable
bash install.sh --check latest
```

脚本实时查询 npm 标签，核对所选版本声明的 Node.js 要求和附加依赖，生成候选锁文件并执行 `npm audit`。标签指向的版本会变化，`stable` 也可能包含已弃用或存在安全公告的依赖。正式安装使用本次安装生成的锁文件执行 `npm ci`。

| 检查结果 | 含义 |
| --- | --- |
| 退出码 0 | 检查完成，未发现高危或严重项，仍可能有其他警告 |
| 退出码 2 并显示风险提示 | 候选依赖存在高危或严重项 |
| 检查中断 | 查看报错阶段。缺少 Node.js 或 npm 时，脚本会尝试用 Python 3 查询标签，无法完成完整审计 |

`--check` 评估的是候选安装方案。要核对**已安装版本**及其依赖，请在服务器上运行以下命令。

```bash
cd /opt/meshcentral
sudo -u meshcentral npm ls meshcentral glob
sudo -u meshcentral npm audit --omit=dev
```

出现 `npm warn deprecated glob` 表示某个依赖已弃用，单凭这行警告无法判断安装是否失败。查看后续输出和审计报告，避免直接执行 `npm audit fix --force` 导致依赖不兼容。

## 排查安装问题

**一直显示“等待证书”**

脚本最多等待约 5 分钟。先检查域名解析、公网 TCP 80 和 443、云安全组及端口转发，再查看服务日志。

```bash
sudo systemctl status meshcentral mongod --no-pager
sudo journalctl -u meshcentral -n 100 --no-pager
sudo journalctl -u mongod -n 50 --no-pager
```

**提示已有文件或服务**

脚本检测到已有安装或上次安装留下的状态时会停止，避免覆盖配置。保留已有数据和凭据，先根据失败阶段排查。若在等待证书时超时，即使服务随后取得证书，默认设备组也可能尚未创建，请登录后台核对。

## 文件位置

| 路径 | 用途 |
| --- | --- |
| `/opt/meshcentral/meshcentral-data/config.json` | 服务配置，包含数据库连接凭据 |
| `/opt/meshcentral/meshcentral-files/` | MeshCentral 文件目录 |
| `/opt/meshcentral/package-lock.json` | 安装时锁定的依赖版本 |
| `/root/meshcentral-install/audit.json` | 安装时保存的候选依赖审计报告 |
| `/etc/systemd/system/meshcentral.service` | systemd 服务配置 |

本项目基于 [techahold/Meshcentral-Installer](https://github.com/techahold/Meshcentral-Installer)，采用 [MIT 许可证](LICENSE)。远程管理软件由 [MeshCentral](https://github.com/Ylianst/MeshCentral) 项目提供。
