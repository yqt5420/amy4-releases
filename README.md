# Amy4 官方成品安装包发布仓

本仓库仅用于分发 **Amy4** 全平台预编译安装包、校验清单（`SHA256SUMS.txt`）与 Linux 落地服务端一键部署脚本（不含源码，支持公开免 Token 拉取更新）。

- **最新版本**：`v0.2.1`
- **Releases 下载页**：https://github.com/yqt5420/amy4-releases/releases/latest

## 1. 全平台客户端下载（`v0.2.1`）

| 平台 | 文件名 | 直链 |
| --- | --- | --- |
| 纯血鸿蒙 7（API 26 / arm64-v8a，签名 Release） | `amy4-v0.2.1-harmony-signed.hap` | [下载 HAP](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-harmony-signed.hap) |
| Windows x64 安装版（推荐，默认非 C 盘，零 C 盘落盘，内置签名 `wintun.dll`） | `amy4-v0.2.1-windows-x64-setup.exe` | [下载安装版](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-windows-x64-setup.exe) |
| Windows x64 单文件绿色版（兜底便携版，内置签名 `wintun.dll`） | `amy4-v0.2.1-windows-x64.exe` | [下载单文件版](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-windows-x64.exe) |
| Android arm64-v8a（V3 签名 Release） | `amy4-v0.2.1-android-arm64.apk` | [下载 APK](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-android-arm64.apk) |
| Linux 客户端 x86_64（静态 musl + 内嵌 Web UI） | `amy4-v0.2.1-linux-amd64` | [下载 amd64](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-linux-amd64) |
| Linux 客户端 ARM64（静态 musl + 内嵌 Web UI） | `amy4-v0.2.1-linux-arm64` | [下载 arm64](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-linux-arm64) |
| Linux 服务端 x86_64（静态 musl，4 协议 + WARP） | `amy4-v0.2.1-server-linux-amd64` | [下载 server-amd64](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-server-linux-amd64) |
| Linux 服务端 ARM64（静态 musl，4 协议 + WARP） | `amy4-v0.2.1-server-linux-arm64` | [下载 server-arm64](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-server-linux-arm64) |
| SHA-256 校验清单 | `SHA256SUMS.txt` | [查看校验值](https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/SHA256SUMS.txt) |

## 2. Linux VPS 服务端一键部署 / 升级（免 Token）

```bash
# 交互式安装或进入管理菜单（默认自动从 yqt5420/amy4-releases 拉取最新服务端并校验 SHA-256）
curl -fsSL https://raw.githubusercontent.com/yqt5420/amy4-releases/main/install-amy4-server.sh | sudo bash

# 一键拉取最新服务端二进制、校验 SHA-256 并平滑重启服务
curl -fsSL https://raw.githubusercontent.com/yqt5420/amy4-releases/main/install-amy4-server.sh | sudo bash -s -- --update
```

## 3. Linux 客户端安装与一键自更新

```bash
# x86_64 (amd64)
curl -fL "https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-linux-amd64" -o /tmp/amy4
chmod +x /tmp/amy4 && sudo mv /tmp/amy4 /usr/local/bin/amy4

# ARM64 (aarch64)
curl -fL "https://github.com/yqt5420/amy4-releases/releases/download/v0.2.1/amy4-v0.2.1-linux-arm64" -o /tmp/amy4
chmod +x /tmp/amy4 && sudo mv /tmp/amy4 /usr/local/bin/amy4

# 后续版本检查与 SHA-256 校验一键自更新
amy4 update --check
sudo amy4 update
```

## 4. 应用内检查更新

- **纯血鸿蒙 7 / Windows / Android / Linux Web**：进入「设置 → 关于 Amy4 → 软件更新 → 检查更新」，自动从本仓库拉取最新版本、更新说明、匹配安装包直链与 SHA-256 摘要。