#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Amy4 落地服务端交互式部署脚本 (Linux amd64 / arm64)
# 功能：
#   - 自动检测系统架构 (x86_64 -> amd64, aarch64 -> arm64)
#   - 支持从 GitHub Release（含私有仓 PAT Token，兼容 amy4-v<ver>-server-linux-<arch> 与 amy4-server-linux-<arch>）、
#     自定义直链或本地文件拉取预编译静态二进制
#   - 交互式按需勾选启用协议：ANet / WOSP HTTPRelay 落地 / AnyTLS v2 / Hysteria2
#   - 可选配置出站分流与 Cloudflare WARP（off 直连 / native 纯用户态内置 WARP / socks5 本机代理）
#     支持 split（推荐默认：仅 Google/AI/YouTube/Cloud 走 WARP）与 global（全局）策略及 QUIC 阻断
#   - 自动测速优选最快直连公共 DNS（8.8.8.8 / 1.1.1.1 / 9.9.9.9）作为 upstream_dns 与跨服务商 fallback_dns
#   - 自动开启并持久化 TCP BBR + fq 拥塞控制加速（兼容 systemd 与 Alpine OpenRC，受限环境自动跳过）
#   - 启动前自动调用 amy4-server check-config 校验配置，支持 systemd 与 OpenRC (Alpine)
#
# 用法：
#   一键远程安装 / 管理菜单（公开成品仓免 Token）：
#     curl -fsSL https://raw.githubusercontent.com/yqt5420/amy4-releases/main/install-amy4-server.sh | sudo bash
#   一键升级服务端二进制并平滑重启：
#     curl -fsSL https://raw.githubusercontent.com/yqt5420/amy4-releases/main/install-amy4-server.sh | sudo bash -s -- --update
#   快捷传参：
#     sudo bash install-amy4-server.sh --host example.com --warp native --warp-mode split --warp-block-quic
# ==============================================================================

INSTALL_BIN="/usr/local/bin/amy4-server"
CONFIG_DIR="/etc/amy4"
CONFIG_FILE="${CONFIG_DIR}/amy4-server.json"
WARP_CRED_FILE="${CONFIG_DIR}/warp.json"
SERVICE_FILE="/etc/systemd/system/amy4-server.service"
OPENRC_FILE="/etc/init.d/amy4-server"
OPENRC_INIT_DIR="${OPENRC_INIT_DIR:-/etc/init.d}"
BBR_MODULES_FILE="${BBR_MODULES_FILE:-/etc/modules-load.d/amy4-bbr.conf}"
BBR_SYSCTL_FILE="${BBR_SYSCTL_FILE:-/etc/sysctl.d/99-amy4-bbr.conf}"
PROC_SYS_NET="${PROC_SYS_NET:-/proc/sys/net}"
SYSCTL_MAIN_CONF="${SYSCTL_MAIN_CONF:-/etc/sysctl.conf}"
SYSCTL_D_DIR="${SYSCTL_D_DIR:-/etc/sysctl.d}"

DEFAULT_GITHUB_REPO="yqt5420/amy4-releases"
DEFAULT_CF_WARP_ENDPOINT="162.159.192.1:2408"
DEFAULT_CF_WARP_PUBKEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
DEFAULT_UPSTREAM_DNS="1.1.1.1:53"
DEFAULT_FALLBACK_DNS="8.8.8.8:53"
DNS_PROBE_CANDIDATES="${DNS_PROBE_CANDIDATES:-8.8.8.8 1.1.1.1 9.9.9.9}"

GITHUB_REPO="${AMY4_REPO:-}"
GITHUB_REPO_SET=0
[[ -n "${GITHUB_REPO}" ]] && GITHUB_REPO_SET=1
RELEASE_TAG="${AMY4_VERSION:-latest}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
DOWNLOAD_URL=""
LOCAL_BINARY=""
HOST=""
REMARK="Amy4"
CERT_PATH=""
KEY_PATH=""
NON_INTERACTIVE=0
UPDATE_ONLY=0
PROTO_LIST=""
SKIP_BBR=0
SKIP_DNS_PROBE=0
UPSTREAM_DNS=""
FALLBACK_DNS=""
UPSTREAM_DNS_SET=0
FALLBACK_DNS_SET=0

# Outbound / WARP options (default off for 100% backward compatibility)
WARP_TYPE="off"           # off | native | socks5
WARP_TYPE_SET=0
WARP_MODE="split"         # split | global
WARP_SOCKS_ADDR="127.0.0.1:10808"
WARP_SOCKS_USER=""
WARP_SOCKS_PASS=""
WARP_REG_PATH=""
WARP_BLOCK_QUIC=0
WARP_BLOCK_QUIC_SET=0

# Populated when WARP_TYPE == native
WARP_PRIV_KEY=""
WARP_PEER_PUBKEY="${DEFAULT_CF_WARP_PUBKEY}"
WARP_ENDPOINT="${DEFAULT_CF_WARP_ENDPOINT}"
WARP_IPV4="172.16.0.2/32"
WARP_IPV6=""
WARP_CLIENT_ID=""
WARP_RESERVED_JSON=""

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
RED='\033[0;31m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[Amy4]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[警告]${NC} $*"; }
log_err()   { echo -e "${RED}[错误]${NC} $*" >&2; }

usage() {
  cat <<'EOF'
用法: sudo bash install-amy4-server.sh [选项]

基础选项:
  --repo <owner/repo>      GitHub Release 仓库（默认公开仓 yqt5420/amy4-releases，免 Token）
  --version <tag|latest>   Release 版本号（默认 latest）
  --token <ghp_...>        私有仓库 GitHub PAT Token（公开仓留空即可，也可用环境变量 GITHUB_TOKEN）
  --update                 仅拉取最新 amy4-server 二进制、校验 SHA-256 并重启现有服务
  --download-url <url>     直接指定二进制文件下载 URL（含镜像站/自建站）
  --binary <local_path>    直接使用本机已上传的二进制文件路径
  --host <domain_or_ip>    服务器公网域名或 IP
  --remark <name>          导出节点备注前缀（默认 Amy4）
  --cert <path>            已有 TLS 证书 PEM 路径
  --key <path>             已有 TLS 私钥 PEM 路径
  --protocols <list>       非交互模式下启用的协议，逗号分隔：anet,wosp,anytls,hy2
  --upstream-dns <addr>    手动指定直连主上游 DNS（如 8.8.8.8:53，不传则安装前自动测速优选最快）
  --fallback-dns <addr>    手动指定直连备用 DNS（如 9.9.9.9:53，不传则自动选次快跨服务商 DNS）
  --skip-dns-probe         跳过公共 DNS 测速，直接使用默认或已指定的 DNS
  --skip-bbr               跳过自动开启并持久化 TCP BBR + fq 拥塞控制加速
  --non-interactive        静默使用默认参数，不弹出交互提示

Cloudflare WARP 与出站分流选项:
  --warp <off|native|socks5>
                           出站模式：off=默认直连，native=内置纯用户态 CF WARP（免 root/TUN），
                           socks5=转发至本机已有 SOCKS5/sing-box 代理（默认 off）
  --warp-mode <split|global>
                           分流策略：split=仅 Google/Antigravity/Gemini/NotebookLM/YouTube/Cloud 走 WARP，
                           其余直连（推荐默认，避免 api.github.com 403 与 Google sorry 验证码）；
                           global=全局走 WARP（存在风控风险）
  --warp-socks <addr>      socks5 模式上游地址（默认 127.0.0.1:10808）
  --warp-reg <path>        native 模式导入已有凭据文件（支持 /etc/amy4/warp.json 或 sing-box warp/reg.json）
  --warp-block-quic        阻断命中 WARP 规则域名的 QUIC (UDP 443) 流量，避免 UDP 降速/断流

  -h, --help               显示帮助
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) GITHUB_REPO="$2"; GITHUB_REPO_SET=1; shift 2 ;;
      --version) RELEASE_TAG="$2"; shift 2 ;;
      --token) GITHUB_TOKEN="$2"; shift 2 ;;
      --update) UPDATE_ONLY=1; shift ;;
      --download-url) DOWNLOAD_URL="$2"; shift 2 ;;
      --binary) LOCAL_BINARY="$2"; shift 2 ;;
      --host) HOST="$2"; shift 2 ;;
      --remark) REMARK="$2"; shift 2 ;;
      --cert) CERT_PATH="$2"; shift 2 ;;
      --key) KEY_PATH="$2"; shift 2 ;;
      --protocols) PROTO_LIST="$2"; shift 2 ;;
      --upstream-dns) UPSTREAM_DNS="$2"; UPSTREAM_DNS_SET=1; shift 2 ;;
      --fallback-dns) FALLBACK_DNS="$2"; FALLBACK_DNS_SET=1; shift 2 ;;
      --skip-dns-probe) SKIP_DNS_PROBE=1; shift ;;
      --skip-bbr) SKIP_BBR=1; shift ;;
      --warp) WARP_TYPE="$2"; WARP_TYPE_SET=1; shift 2 ;;
      --warp-mode) WARP_MODE="$2"; shift 2 ;;
      --warp-socks) WARP_SOCKS_ADDR="$2"; shift 2 ;;
      --warp-reg) WARP_REG_PATH="$2"; shift 2 ;;
      --warp-block-quic) WARP_BLOCK_QUIC=1; WARP_BLOCK_QUIC_SET=1; shift ;;
      --non-interactive) NON_INTERACTIVE=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) log_err "未知参数: $1"; usage; exit 1 ;;
    esac
  done

  case "${WARP_TYPE}" in
    off|native|socks5) ;;
    *) log_err "--warp 仅支持 off / native / socks5，收到: ${WARP_TYPE}"; exit 1 ;;
  esac
  case "${WARP_MODE}" in
    split|global) ;;
    *) log_err "--warp-mode 仅支持 split / global，收到: ${WARP_MODE}"; exit 1 ;;
  esac
}

require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    log_err "请使用 root 或 sudo 运行此脚本。"
    exit 1
  fi
}

detect_arch() {
  local raw
  raw="$(uname -m)"
  case "${raw}" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *)
      log_err "暂不支持的 CPU 架构: ${raw}（仅支持 Linux amd64 / arm64）"
      exit 1
      ;;
  esac
}

rand_secret() {
  local len="${1:-24}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 36 | tr -dc 'A-Za-z0-9' | head -c "${len}"
  else
    tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${len}"
  fi
}

prompt_val() {
  local prompt="$1"
  local default_val="$2"
  local out=""
  if [[ ${NON_INTERACTIVE} -eq 1 ]]; then
    echo "${default_val}"
    return
  fi
  if [[ -n "${default_val}" ]]; then
    read -r -p "${prompt} [默认: ${default_val}]: " out || true
    echo "${out:-${default_val}}"
  else
    read -r -p "${prompt}: " out || true
    echo "${out}"
  fi
}

prompt_yn() {
  local prompt="$1"
  local default_yn="$2" # y or n
  local ans=""
  if [[ ${NON_INTERACTIVE} -eq 1 ]]; then
    [[ "${default_yn}" == "y" ]]
    return
  fi
  local hint="[Y/n]"
  [[ "${default_yn}" == "n" ]] && hint="[y/N]"
  read -r -p "${prompt} ${hint}: " ans || true
  ans="${ans:-${default_yn}}"
  [[ "${ans}" =~ ^[Yy]$ ]]
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

has_systemd() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

has_openrc() {
  command -v rc-service >/dev/null 2>&1 || command -v rc-update >/dev/null 2>&1
}

download_github_release() {
  local arch="$1"
  local legacy_name="amy4-server-linux-${arch}"
  local tmp_sum=""
  local tmp_bin=""
  local tmp_curl_cfg=""

  cleanup_download_tmp() {
    [[ -n "${tmp_sum}" ]] && rm -f "${tmp_sum}"
    [[ -n "${tmp_bin}" ]] && rm -f "${tmp_bin}"
    [[ -n "${tmp_curl_cfg}" ]] && rm -f "${tmp_curl_cfg}"
  }

  if ! command -v curl >/dev/null 2>&1; then
    log_err "缺少 curl，请先安装 curl。"
    exit 1
  fi

  local repo="${GITHUB_REPO:-${DEFAULT_GITHUB_REPO}}"
  local api_url
  if [[ "${RELEASE_TAG}" == "latest" ]]; then
    api_url="https://api.github.com/repos/${repo}/releases/latest"
  else
    api_url="https://api.github.com/repos/${repo}/releases/tags/${RELEASE_TAG}"
  fi

  log_info "正在查询 GitHub Release: ${repo} (${RELEASE_TAG})，架构: ${arch} ..."
  local auth_args=()
  if [[ -n "${GITHUB_TOKEN}" ]]; then
    # Pass Bearer token via a 0600 temp curl config file instead of CLI argv so it is never
    # exposed in /proc/<pid>/cmdline or `ps`.
    tmp_curl_cfg="$(mktemp)"
    chmod 0600 "${tmp_curl_cfg}"
    printf 'header = "Authorization: Bearer %s"\n' "${GITHUB_TOKEN}" > "${tmp_curl_cfg}"
    auth_args=(-K "${tmp_curl_cfg}")
  fi

  local release_json
  if ! release_json="$(curl -fsSL -H "Accept: application/vnd.github+json" -H "User-Agent: amy4-installer" "${auth_args[@]}" "${api_url}")"; then
    cleanup_download_tmp
    log_err "获取 Release 信息失败（仓库: ${repo}，版本: ${RELEASE_TAG}）！若是私有仓库，请确认已传入有效的 GitHub PAT Token。"
    exit 1
  fi

  # Compatible with BOTH build-server-linux.ps1 (`amy4-v<ver>-server-linux-<arch>`)
  # and legacy unversioned (`amy4-server-linux-<arch>`).
  local asset_name=""
  local asset_api_url=""
  local asset_browser_url=""
  local sum_api_url=""
  local sum_browser_url=""
  if command -v python3 >/dev/null 2>&1; then
    local parsed
    parsed="$(printf '%s' "${release_json}" | python3 - "${arch}" <<'PY'
import json, re, sys
arch = sys.argv[1]
d = json.load(sys.stdin)
assets = d.get("assets", [])
tag = str(d.get("tag_name") or "").strip()
ver_exact = f"amy4-{tag}-server-linux-{arch}" if tag else ""
legacy = f"amy4-server-linux-{arch}"
ver_re = re.compile(rf"^amy4-v[^/]+-server-linux-{re.escape(arch)}$")

chosen = None
for pred in (
    lambda a: ver_exact and a.get("name") == ver_exact,
    lambda a: bool(ver_re.match(str(a.get("name") or ""))),
    lambda a: a.get("name") == legacy,
):
    chosen = next((a for a in assets if pred(a)), None)
    if chosen:
        break

sum_asset = next((a for a in assets if a.get("name") == "SHA256SUMS.txt"), None)
print(chosen.get("name", "") if chosen else "")
print(chosen.get("url", "") if chosen else "")
print(chosen.get("browser_download_url", "") if chosen else "")
print(sum_asset.get("url", "") if sum_asset else "")
print(sum_asset.get("browser_download_url", "") if sum_asset else "")
PY
)"
    asset_name="$(printf '%s\n' "${parsed}" | sed -n '1p')"
    asset_api_url="$(printf '%s\n' "${parsed}" | sed -n '2p')"
    asset_browser_url="$(printf '%s\n' "${parsed}" | sed -n '3p')"
    sum_api_url="$(printf '%s\n' "${parsed}" | sed -n '4p')"
    sum_browser_url="$(printf '%s\n' "${parsed}" | sed -n '5p')"
  else
    # Pure shell fallback (works on minimal Alpine without python3)
    asset_name="$(printf '%s' "${release_json}" | grep -oE "\"name\"[[:space:]]*:[[:space:]]*\"amy4(-v[^\"]+)?-server-linux-${arch}\"" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
    if [[ -n "${asset_name}" ]]; then
      asset_api_url="$(printf '%s' "${release_json}" | grep -B 6 "\"name\"[[:space:]]*:[[:space:]]*\"${asset_name}\"" | grep -m1 '"url"' | sed -E 's/.*"url"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' || true)"
      asset_browser_url="$(printf '%s' "${release_json}" | grep -A 25 "\"name\"[[:space:]]*:[[:space:]]*\"${asset_name}\"" | grep -m1 '"browser_download_url"' | sed -E 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' || true)"
    fi
    sum_api_url="$(printf '%s' "${release_json}" | grep -B 6 '"name"[[:space:]]*:[[:space:]]*"SHA256SUMS.txt"' | grep -m1 '"url"' | sed -E 's/.*"url"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' || true)"
    sum_browser_url="$(printf '%s' "${release_json}" | grep -A 25 '"name"[[:space:]]*:[[:space:]]*"SHA256SUMS.txt"' | grep -m1 '"browser_download_url"' | sed -E 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' || true)"
  fi

  local asset_dl_url="${asset_api_url}"
  local asset_dl_headers=(-H "Accept: application/octet-stream")
  local sum_dl_url="${sum_api_url}"
  local sum_dl_headers=(-H "Accept: application/octet-stream")
  if [[ -z "${GITHUB_TOKEN}" && -n "${asset_browser_url}" ]]; then
    asset_dl_url="${asset_browser_url}"
    asset_dl_headers=()
  fi
  if [[ -z "${GITHUB_TOKEN}" && -n "${sum_browser_url}" ]]; then
    sum_dl_url="${sum_browser_url}"
    sum_dl_headers=()
  fi

  if [[ -z "${asset_name}" || -z "${asset_dl_url}" ]]; then
    cleanup_download_tmp
    log_err "在 Release (${RELEASE_TAG}) 中未找到适配资产: amy4-v*-server-linux-${arch} 或 ${legacy_name}"
    exit 1
  fi

  tmp_bin="$(mktemp)"
  chmod 0600 "${tmp_bin}"
  log_info "正在下载 ${asset_name} ..."
  if ! curl -fL --progress-bar "${asset_dl_headers[@]}" "${auth_args[@]}" "${asset_dl_url}" -o "${tmp_bin}"; then
    cleanup_download_tmp
    log_err "下载 ${asset_name} 失败！"
    exit 1
  fi

  if [[ -n "${sum_dl_url}" ]] && command -v sha256sum >/dev/null 2>&1; then
    tmp_sum="$(mktemp)"
    chmod 0600 "${tmp_sum}"
    if ! curl -fsSL "${sum_dl_headers[@]}" "${auth_args[@]}" "${sum_dl_url}" -o "${tmp_sum}"; then
      cleanup_download_tmp
      log_err "下载 SHA256SUMS.txt 失败，已拒绝跳过完整性校验！"
      exit 1
    fi
    local expected_sha actual_sha
    expected_sha="$(awk -v target="${asset_name}" '{
      file = $2;
      sub(/^\*/, "", file);
      sub(/^\.\//, "", file);
      if (file == target) { print $1; exit }
    }' "${tmp_sum}")"
    actual_sha="$(sha256sum "${tmp_bin}" | awk '{print $1}')"
    if [[ -z "${expected_sha}" ]]; then
      cleanup_download_tmp
      log_err "SHA256SUMS.txt 中未找到 ${asset_name} 的校验记录，已中止安装！"
      exit 1
    fi
    if [[ "${expected_sha,,}" != "${actual_sha,,}" ]]; then
      cleanup_download_tmp
      log_err "SHA256 校验失败！期望 ${expected_sha}，实际 ${actual_sha}"
      exit 1
    fi
    log_info "SHA256 校验通过 (${actual_sha:0:12}...)"
  fi

  install -m 0755 "${tmp_bin}" "${INSTALL_BIN}"
  cleanup_download_tmp
  log_info "已安装二进制至 ${INSTALL_BIN}"
}

install_binary() {
  local arch="$1"
  local asset_hint="amy4-v<ver>-server-linux-${arch}"

  if [[ -n "${LOCAL_BINARY}" ]]; then
    if [[ ! -f "${LOCAL_BINARY}" ]]; then
      log_err "本地二进制文件不存在: ${LOCAL_BINARY}"
      exit 1
    fi
    install -m 0755 "${LOCAL_BINARY}" "${INSTALL_BIN}"
    log_info "已从本地文件安装: ${INSTALL_BIN}"
    return
  fi

  if [[ -n "${DOWNLOAD_URL}" ]]; then
    local tmp_bin
    tmp_bin="$(mktemp)"
    chmod 0600 "${tmp_bin}"
    log_info "正在从自定义链接下载: ${DOWNLOAD_URL}"
    if ! curl -fL --progress-bar "${DOWNLOAD_URL}" -o "${tmp_bin}"; then
      rm -f "${tmp_bin}"
      log_err "从自定义链接下载失败！"
      exit 1
    fi
    install -m 0755 "${tmp_bin}" "${INSTALL_BIN}"
    rm -f "${tmp_bin}"
    log_info "已安装二进制至 ${INSTALL_BIN}"
    return
  fi

  if [[ -n "${GITHUB_REPO}" ]]; then
    download_github_release "${arch}"
    return
  fi

  if [[ ${NON_INTERACTIVE} -eq 1 || ${UPDATE_ONLY} -eq 1 ]]; then
    GITHUB_REPO="${DEFAULT_GITHUB_REPO}"
    download_github_release "${arch}"
    return
  fi

  echo ""
  echo -e "${CYAN}=== 选择 amy4-server (${asset_hint}) 二进制获取方式 ===${NC}"
  echo "  1) 从官方公开成品仓 GitHub Release 拉取（默认 ${DEFAULT_GITHUB_REPO}，免 Token）"
  echo "  2) 从自定义直链 URL 下载"
  echo "  3) 使用本机已上传二进制文件"
  local src_choice
  read -r -p "请选择 [1-3，默认 1]: " src_choice || true
  src_choice="${src_choice:-1}"

  case "${src_choice}" in
    1)
      GITHUB_REPO="$(prompt_val "GitHub 仓库 (格式 owner/repo)" "${DEFAULT_GITHUB_REPO}")"
      if [[ -z "${GITHUB_REPO}" ]]; then
        GITHUB_REPO="${DEFAULT_GITHUB_REPO}"
      fi
      RELEASE_TAG="$(prompt_val "Release 版本号" "latest")"
      if [[ -z "${GITHUB_TOKEN}" && "${GITHUB_REPO}" != "${DEFAULT_GITHUB_REPO}" ]]; then
        read -r -s -p "GitHub PAT Token (公开仓留空直接回车，输入不回显): " GITHUB_TOKEN || true
        echo ""
      fi
      download_github_release "${arch}"
      ;;
    2)
      DOWNLOAD_URL="$(prompt_val "请输入 ${asset_hint} 下载直链 URL" "")"
      if [[ -z "${DOWNLOAD_URL}" ]]; then
        log_err "下载 URL 不能为空。"
        exit 1
      fi
      install_binary "${arch}"
      ;;
    3)
      LOCAL_BINARY="$(prompt_val "请输入本机二进制路径" "./amy4-server-linux-${arch}")"
      install_binary "${arch}"
      ;;
    *)
      log_err "无效选择: ${src_choice}"
      exit 1
      ;;
  esac
}

install_external_cert_and_hook() {
  local src_cert="$1"
  local src_key="$2"
  local dst_cert="${CONFIG_DIR}/cert.pem"
  local dst_key="${CONFIG_DIR}/key.pem"
  local hook_script="${CONFIG_DIR}/reload-cert.sh"
  local src_cert_real src_key_real dst_cert_real dst_key_real

  src_cert_real="$(readlink -f "${src_cert}" 2>/dev/null || printf '%s' "${src_cert}")"
  src_key_real="$(readlink -f "${src_key}" 2>/dev/null || printf '%s' "${src_key}")"
  dst_cert_real="$(readlink -f "${dst_cert}" 2>/dev/null || printf '%s' "${dst_cert}")"
  dst_key_real="$(readlink -f "${dst_key}" 2>/dev/null || printf '%s' "${dst_key}")"

  local svc_group="nobody"
  getent group nogroup >/dev/null 2>&1 && svc_group="nogroup"

  if [[ "${src_cert_real}" != "${dst_cert_real}" ]]; then
    cp -fL "${src_cert}" "${dst_cert}"
  fi
  if [[ "${src_key_real}" != "${dst_key_real}" ]]; then
    cp -fL "${src_key}" "${dst_key}"
  fi
  chmod 0644 "${dst_cert}"
  chmod 0640 "${dst_key}"
  chown "root:${svc_group}" "${dst_cert}" "${dst_key}" 2>/dev/null || true

  CERT_PATH="${dst_cert}"
  KEY_PATH="${dst_key}"

  # 若源证书来自外部目录（如 /etc/letsencrypt/live/... 或 acme.sh），自动生成续签同步与重启脚本
  if [[ "${src_cert}" != "${dst_cert}" || "${src_key}" != "${dst_key}" ]]; then
    cat > "${hook_script}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
SRC_CERT="$(printf '%s' "${src_cert}" | sed 's/"/\\"/g')"
SRC_KEY="$(printf '%s' "${src_key}" | sed 's/"/\\"/g')"
DST_CERT="${dst_cert}"
DST_KEY="${dst_key}"
SVC_GROUP="${svc_group}"

if [[ ! -f "\${SRC_CERT}" || ! -f "\${SRC_KEY}" ]]; then
  echo "[Amy4] 续签源证书不存在: \${SRC_CERT} / \${SRC_KEY}" >&2
  exit 1
fi
cp -fL "\${SRC_CERT}" "\${DST_CERT}"
cp -fL "\${SRC_KEY}" "\${DST_KEY}"
chmod 0644 "\${DST_CERT}"
chmod 0640 "\${DST_KEY}"
chown "root:\${SVC_GROUP}" "\${DST_CERT}" "\${DST_KEY}" 2>/dev/null || true

if [[ -x "${INSTALL_BIN}" && -f "${CONFIG_FILE}" ]]; then
  "${INSTALL_BIN}" check-config "${CONFIG_FILE}" >/dev/null
fi
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  systemctl restart amy4-server.service
elif [[ -x "${OPENRC_FILE}" ]]; then
  rc-service amy4-server restart
fi
EOF
    chmod 0755 "${hook_script}"
    chown root:root "${hook_script}" 2>/dev/null || true
    log_info "已将外部证书同步至 ${CONFIG_DIR}/cert.pem 与 key.pem（赋权 root:${svc_group} 供低权限进程读取）"
    log_info "已生成证书续签同步脚本: ${hook_script}（acme.sh 可配置 --reloadcmd \"${hook_script}\"）"

    if [[ -d "/etc/letsencrypt" ]]; then
      mkdir -p "/etc/letsencrypt/renewal-hooks/deploy"
      ln -sf "${hook_script}" "/etc/letsencrypt/renewal-hooks/deploy/amy4-server-reload.sh"
      log_info "检测到 /etc/letsencrypt，已自动挂载 Certbot 续签钩子: /etc/letsencrypt/renewal-hooks/deploy/amy4-server-reload.sh"
    fi
  fi
}

setup_tls_cert() {
  local host="$1"
  SELF_SIGNED=0
  mkdir -p "${CONFIG_DIR}"
  chmod 0750 "${CONFIG_DIR}"

  if [[ -n "${CERT_PATH}" && -n "${KEY_PATH}" ]]; then
    if [[ ! -f "${CERT_PATH}" || ! -f "${KEY_PATH}" ]]; then
      log_err "指定的证书或私钥文件不存在: ${CERT_PATH} / ${KEY_PATH}"
      exit 1
    fi
    install_external_cert_and_hook "${CERT_PATH}" "${KEY_PATH}"
    return
  fi

  if [[ ${NON_INTERACTIVE} -eq 0 ]]; then
    local default_cert_choice="1"
    if [[ "${EX_HAS_EXISTING_CERT:-0}" == "1" ]]; then
      echo ""
      echo -e "${CYAN}=== TLS 证书配置 ===${NC}"
      echo "  1) 继续复用当前已生效的 ${CONFIG_DIR}/cert.pem 与 key.pem（推荐）"
      echo "  2) 重新生成 10 年期 ECDSA P-256 自签证书"
      echo "  3) 导入外部证书（如 Let's Encrypt / acme.sh，自动配置低权限读取与续签钩子）"
      local cert_choice
      read -r -p "请选择 [1-3，默认 1]: " cert_choice || true
      cert_choice="${cert_choice:-1}"
      if [[ "${cert_choice}" == "1" ]]; then
        CERT_PATH="${CONFIG_DIR}/cert.pem"
        KEY_PATH="${CONFIG_DIR}/key.pem"
        SELF_SIGNED="${EX_CERT_IS_SELF_SIGNED:-1}"
        log_info "继续复用现有证书: ${CERT_PATH}"
        return
      elif [[ "${cert_choice}" == "3" ]]; then
        local ext_cert ext_key
        ext_cert="$(prompt_val "证书 fullchain.pem 路径" "/etc/letsencrypt/live/${host}/fullchain.pem")"
        ext_key="$(prompt_val "私钥 privkey.pem 路径" "/etc/letsencrypt/live/${host}/privkey.pem")"
        if [[ ! -f "${ext_cert}" || ! -f "${ext_key}" ]]; then
          log_err "证书或私钥不存在，请先签发证书后重试。"
          exit 1
        fi
        install_external_cert_and_hook "${ext_cert}" "${ext_key}"
        return
      fi
      rm -f "${CONFIG_DIR}/cert.pem" "${CONFIG_DIR}/key.pem"
    else
      echo ""
      echo -e "${CYAN}=== TLS 证书配置 ===${NC}"
      echo "  1) 自动生成 10 年期 ECDSA P-256 自签证书（免域名即装即用，Hy2 自动导出 pinSHA256）"
      echo "  2) 使用已有证书（如 Let's Encrypt / acme.sh，自动配置低权限读取与续签钩子）"
      local cert_choice
      read -r -p "请选择 [1-2，默认 ${default_cert_choice}]: " cert_choice || true
      cert_choice="${cert_choice:-${default_cert_choice}}"
      if [[ "${cert_choice}" == "2" ]]; then
        local ext_cert ext_key
        ext_cert="$(prompt_val "证书 fullchain.pem 路径" "/etc/letsencrypt/live/${host}/fullchain.pem")"
        ext_key="$(prompt_val "私钥 privkey.pem 路径" "/etc/letsencrypt/live/${host}/privkey.pem")"
        if [[ ! -f "${ext_cert}" || ! -f "${ext_key}" ]]; then
          log_err "证书或私钥不存在，请先签发证书后重试。"
          exit 1
        fi
        install_external_cert_and_hook "${ext_cert}" "${ext_key}"
        return
      fi
    fi
  fi

  CERT_PATH="${CONFIG_DIR}/cert.pem"
  KEY_PATH="${CONFIG_DIR}/key.pem"
  SELF_SIGNED=1
  if [[ ! -f "${CERT_PATH}" || ! -f "${KEY_PATH}" ]]; then
    log_info "正在生成 ECDSA P-256 自签证书 (CN=${host})..."
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -nodes -subj "/CN=${host}" -days 3650 \
      -keyout "${KEY_PATH}" -out "${CERT_PATH}" 2>/dev/null
    chmod 0640 "${KEY_PATH}"
    chmod 0644 "${CERT_PATH}"
  else
    log_info "复用已有自签证书: ${CERT_PATH}"
  fi
}

# ==============================================================================
# Cloudflare WARP 凭据注册 / 导入与分流 JSON 生成
# ==============================================================================

warp_split_domains_json() {
  cat <<'EOF'
[
        "google.com",
        "googleapis.com",
        "googleusercontent.com",
        "gstatic.com",
        "googlevideo.com",
        "gmail.com",
        "g.co",
        "goo.gl",
        "google.com.hk",
        "google.co.jp",
        "recaptcha.net",
        "youtube.com",
        "youtu.be",
        "ytimg.com",
        "ggpht.com",
        "gemini.google.com",
        "aistudio.google.com",
        "generativelanguage.googleapis.com",
        "makersuite.google.com",
        "deepmind.com",
        "deepmind.google",
        "notebooklm.google.com",
        "notebooklm.google",
        "antigravity.google",
        "antigravity.dev",
        "cloud.google.com",
        "clients6.google.com",
        "play.google.com",
        "withgoogle.com",
        "labs.google",
        "ai.google.dev"
      ]
EOF
}

decode_reserved_from_client_id() {
  local cid="$1"
  if [[ -z "${cid}" ]]; then
    echo ""
    return
  fi
  if [[ -x "${INSTALL_BIN}" ]]; then
    "${INSTALL_BIN}" warp-keygen --client-id "${cid}" 2>/dev/null || true
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c "import base64,sys; b=base64.b64decode(sys.argv[1]); print(f'[{b[0]}, {b[1]}, {b[2]}]')" "${cid}" 2>/dev/null || true
  fi
}

normalize_warp_endpoint() {
  local raw="${1:-}"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  if [[ -z "${raw}" ]]; then
    printf '%s\n' "${DEFAULT_CF_WARP_ENDPOINT}"
    return 0
  fi

  local host="" port=""
  if [[ "${raw}" == \[* ]]; then
    if [[ "${raw}" != *\]* ]]; then
      printf '%s\n' "${DEFAULT_CF_WARP_ENDPOINT}"
      return 0
    fi
    host="${raw#\[}"
    host="${host%%\]*}"
    local rest="${raw#*\]}"
    host="${host#"${host%%[![:space:]]*}"}"
    host="${host%"${host##*[![:space:]]}"}"
    rest="${rest#"${rest%%[![:space:]]*}"}"
    rest="${rest%"${rest##*[![:space:]]}"}"
    if [[ -z "${host}" ]]; then
      printf '%s\n' "${DEFAULT_CF_WARP_ENDPOINT}"
    elif [[ -z "${rest}" || "${rest}" == ":" ]]; then
      printf '[%s]:2408\n' "${host}"
    elif [[ "${rest}" == :* ]]; then
      port="${rest#:}"
      port="${port#"${port%%[![:space:]]*}"}"
      port="${port%"${port##*[![:space:]]}"}"
      if [[ -z "${port}" ]] || { [[ "${port}" =~ ^[0-9]+$ ]] && [[ $((10#${port})) -eq 0 ]]; }; then
        printf '[%s]:2408\n' "${host}"
      else
        printf '[%s]:%s\n' "${host}" "${port}"
      fi
    else
      printf '[%s]:2408\n' "${host}"
    fi
    return 0
  fi

  # Unbracketed bare IPv6 literal (>= 2 colons): do not treat IPv6 colons as a port separator
  if [[ "${raw}" == *:*:* ]]; then
    printf '[%s]:2408\n' "${raw}"
    return 0
  fi

  if [[ "${raw}" == *:* ]]; then
    host="${raw%%:*}"
    port="${raw#*:}"
    host="${host#"${host%%[![:space:]]*}"}"
    host="${host%"${host##*[![:space:]]}"}"
    port="${port#"${port%%[![:space:]]*}"}"
    port="${port%"${port##*[![:space:]]}"}"
    if [[ -z "${host}" ]]; then
      printf '%s\n' "${DEFAULT_CF_WARP_ENDPOINT}"
    elif [[ -z "${port}" ]] || { [[ "${port}" =~ ^[0-9]+$ ]] && [[ $((10#${port})) -eq 0 ]]; }; then
      printf '%s:2408\n' "${host}"
    else
      printf '%s:%s\n' "${host}" "${port}"
    fi
    return 0
  fi

  printf '%s:2408\n' "${raw}"
}

extract_json_peer_pubkey_shell() {
  local path="$1"
  local pub=""
  pub="$(grep -oE '"peer_public_key"[[:space:]]*:[[:space:]]*"[^"]+"' "${path}" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
  if [[ -z "${pub}" ]]; then
    pub="$(grep -oE '"public_key"[[:space:]]*:[[:space:]]*"[^"]+"' "${path}" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
  fi
  printf '%s\n' "${pub}"
}

extract_json_endpoint_shell() {
  local path="$1"
  local ep=""
  ep="$(grep -oE '"endpoint"[[:space:]]*:[[:space:]]*"[^"]*"' "${path}" | head -n1 | sed -E 's/.*"([^"]*)"$/\1/' || true)"
  if [[ -z "${ep}" ]]; then
    local ep_obj
    ep_obj="$(tr '\r\n' '  ' < "${path}" | grep -oE '"endpoint"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -n1 || true)"
    if [[ -n "${ep_obj}" ]]; then
      ep="$(printf '%s\n' "${ep_obj}" | grep -oE '"v4"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | sed -E 's/.*"([^"]*)"$/\1/' || true)"
      if [[ -z "${ep}" ]]; then
        ep="$(printf '%s\n' "${ep_obj}" | grep -oE '"host"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | sed -E 's/.*"([^"]*)"$/\1/' || true)"
      fi
      if [[ -z "${ep}" ]]; then
        ep="$(printf '%s\n' "${ep_obj}" | grep -oE '"v6"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | sed -E 's/.*"([^"]*)"$/\1/' || true)"
      fi
    fi
  fi
  printf '%s\n' "${ep}"
}

extract_json_addr_shell() {
  local path="$1"
  local key="$2"
  local val=""
  local addr_obj
  addr_obj="$(tr '\r\n' '  ' < "${path}" | grep -oE '"addresses"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -n1 || true)"
  if [[ -n "${addr_obj}" ]]; then
    val="$(printf '%s\n' "${addr_obj}" | grep -oE "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
  fi
  if [[ -z "${val}" ]]; then
    val="$(grep -oE "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" "${path}" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
  fi
  printf '%s\n' "${val}"
}

load_warp_reg_file() {
  local path="$1"
  if [[ ! -f "${path}" ]]; then
    log_err "指定的 WARP 凭据文件不存在: ${path}"
    return 1
  fi

  if command -v python3 >/dev/null 2>&1; then
    local out
    out="$(python3 - "${path}" "${DEFAULT_CF_WARP_ENDPOINT}" "${DEFAULT_CF_WARP_PUBKEY}" <<'PY'
import json, sys
path, def_ep, def_pub = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r", encoding="utf-8") as f:
    d = json.load(f)

def normalize_endpoint(ep, default_ep):
    s = str(ep or "").strip()
    if not s:
        return default_ep
    if s.startswith("["):
        end = s.find("]")
        if end == -1:
            return default_ep
        host = s[1:end].strip()
        rest = s[end + 1:].strip()
        if not host:
            return default_ep
        if not rest or rest == ":":
            return f"[{host}]:2408"
        if rest.startswith(":"):
            port = rest[1:].strip()
            if not port or (port.isdigit() and int(port) == 0):
                return f"[{host}]:2408"
            return f"[{host}]:{port}"
        return f"[{host}]:2408"
    if s.count(":") >= 2:
        return f"[{s}]:2408"
    if ":" in s:
        host, port = s.rsplit(":", 1)
        host, port = host.strip(), port.strip()
        if not host:
            return default_ep
        if not port or (port.isdigit() and int(port) == 0):
            return f"{host}:2408"
        return f"{host}:{port}"
    return f"{s}:2408"

cfg = d.get("config") if isinstance(d.get("config"), dict) else {}
iface = cfg.get("interface") if isinstance(cfg.get("interface"), dict) else {}
addrs = iface.get("addresses") if isinstance(iface.get("addresses"), dict) else {}
peers = cfg.get("peers") if isinstance(cfg.get("peers"), list) else []
peer0 = peers[0] if peers and isinstance(peers[0], dict) else {}
ep0 = peer0.get("endpoint") if isinstance(peer0.get("endpoint"), dict) else {}

priv = d.get("private_key") or d.get("privateKey") or ""
pub = d.get("peer_public_key") or peer0.get("public_key") or def_pub
raw_ep = d.get("endpoint")
if isinstance(raw_ep, dict):
    raw_ep = raw_ep.get("v4") or raw_ep.get("host") or raw_ep.get("v6") or ""
ep = normalize_endpoint(raw_ep or ep0.get("v4") or ep0.get("host") or ep0.get("v6") or def_ep, def_ep)

local_addrs = d.get("local_addresses") or d.get("local_address") or []
v4 = d.get("ipv4") or addrs.get("v4") or ""
v6 = d.get("ipv6") or addrs.get("v6") or ""
if isinstance(local_addrs, list):
    for a in local_addrs:
        if ":" in str(a) and not v6:
            v6 = str(a)
        elif "." in str(a) and not v4:
            v4 = str(a)
if v4 and "/" not in v4:
    v4 = f"{v4}/32"
if v6 and "/" not in v6:
    v6 = f"{v6}/128"
if not v4:
    v4 = "172.16.0.2/32"

cid = d.get("client_id") or cfg.get("client_id") or ""
res = d.get("reserved")
res_json = json.dumps(res) if isinstance(res, list) and len(res) == 3 else ""

print(priv)
print(pub)
print(ep)
print(v4)
print(v6)
print(cid)
print(res_json)
PY
)"
    WARP_PRIV_KEY="$(printf '%s\n' "${out}" | sed -n '1p')"
    WARP_PEER_PUBKEY="$(printf '%s\n' "${out}" | sed -n '2p')"
    WARP_ENDPOINT="$(printf '%s\n' "${out}" | sed -n '3p')"
    WARP_IPV4="$(printf '%s\n' "${out}" | sed -n '4p')"
    WARP_IPV6="$(printf '%s\n' "${out}" | sed -n '5p')"
    WARP_CLIENT_ID="$(printf '%s\n' "${out}" | sed -n '6p')"
    WARP_RESERVED_JSON="$(printf '%s\n' "${out}" | sed -n '7p')"
  else
    # Pure shell parser for /etc/amy4/warp.json or flat/nested reg.json
    WARP_PRIV_KEY="$(grep -oE '"private_key"[[:space:]]*:[[:space:]]*"[^"]+"' "${path}" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
    WARP_PEER_PUBKEY="$(extract_json_peer_pubkey_shell "${path}")"
    WARP_ENDPOINT="$(extract_json_endpoint_shell "${path}")"
    WARP_IPV4="$(extract_json_addr_shell "${path}" "v4")"
    WARP_IPV6="$(extract_json_addr_shell "${path}" "v6")"
    WARP_CLIENT_ID="$(grep -oE '"client_id"[[:space:]]*:[[:space:]]*"[^"]+"' "${path}" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
    WARP_RESERVED_JSON="$(grep -oE '"reserved"[[:space:]]*:[[:space:]]*\[[0-9,[:space:]]+\]' "${path}" | head -n1 | sed -E 's/^"reserved"[[:space:]]*:[[:space:]]*//' || true)"
    [[ -z "${WARP_PEER_PUBKEY}" ]] && WARP_PEER_PUBKEY="${DEFAULT_CF_WARP_PUBKEY}"
    [[ -z "${WARP_IPV4}" ]] && WARP_IPV4="172.16.0.2/32"
    [[ "${WARP_IPV4}" != */* ]] && WARP_IPV4="${WARP_IPV4}/32"
    [[ -n "${WARP_IPV6}" && "${WARP_IPV6}" != */* ]] && WARP_IPV6="${WARP_IPV6}/128"
  fi
  WARP_ENDPOINT="$(normalize_warp_endpoint "${WARP_ENDPOINT}")"

  if [[ -z "${WARP_RESERVED_JSON}" && -n "${WARP_CLIENT_ID}" ]]; then
    WARP_RESERVED_JSON="$(decode_reserved_from_client_id "${WARP_CLIENT_ID}")"
  fi

  if [[ -z "${WARP_PRIV_KEY}" ]]; then
    log_err "从 ${path} 中未解析出 private_key。"
    return 1
  fi
  log_info "已导入 WARP 凭据 (endpoint=${WARP_ENDPOINT}, ipv4=${WARP_IPV4}, reserved=${WARP_RESERVED_JSON:-default})"
  return 0
}

save_warp_cred_file() {
  mkdir -p "${CONFIG_DIR}"
  local v6_json="null"
  [[ -n "${WARP_IPV6}" ]] && v6_json="\"$(json_escape "${WARP_IPV6}")\""
  local cid_json="null"
  [[ -n "${WARP_CLIENT_ID}" ]] && cid_json="\"$(json_escape "${WARP_CLIENT_ID}")\""
  local res_json="${WARP_RESERVED_JSON:-[0, 0, 0]}"

  umask 077
  cat > "${WARP_CRED_FILE}" <<EOF
{
  "private_key": "$(json_escape "${WARP_PRIV_KEY}")",
  "peer_public_key": "$(json_escape "${WARP_PEER_PUBKEY}")",
  "endpoint": "$(json_escape "${WARP_ENDPOINT}")",
  "v4": "$(json_escape "${WARP_IPV4}")",
  "v6": ${v6_json},
  "client_id": ${cid_json},
  "reserved": ${res_json}
}
EOF
  chmod 0600 "${WARP_CRED_FILE}"
  chown root:root "${WARP_CRED_FILE}" 2>/dev/null || true
  log_info "已将 CF WARP 凭据安全保存至 ${WARP_CRED_FILE} (权限 0600)"
}

register_warp_native() {
  if ! command -v curl >/dev/null 2>&1; then
    log_err "自动注册 CF WARP 需要 curl。"
    return 1
  fi
  if [[ ! -x "${INSTALL_BIN}" ]]; then
    log_err "未找到 ${INSTALL_BIN}，无法调用 warp-keygen 生成 X25519 密钥对。"
    return 1
  fi

  log_info "正在生成 X25519 密钥对并向 Cloudflare 注册免费 WARP 账号..."
  local key_out
  key_out="$("${INSTALL_BIN}" warp-keygen)"
  WARP_PRIV_KEY="$(printf '%s\n' "${key_out}" | sed -n 's/^private_key=//p' | head -n1)"
  local pub_key
  pub_key="$(printf '%s\n' "${key_out}" | sed -n 's/^public_key=//p' | head -n1)"
  if [[ -z "${WARP_PRIV_KEY}" || -z "${pub_key}" ]]; then
    log_err "warp-keygen 生成密钥失败。"
    return 1
  fi

  local tos
  tos="$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")"
  local req_body
  req_body="{\"key\":\"${pub_key}\",\"install_id\":\"\",\"fcm_token\":\"\",\"tos\":\"${tos}\",\"model\":\"Android\",\"serial_number\":\"\",\"locale\":\"en_US\"}"

  local resp
  if ! resp="$(curl -fsSL --max-time 15 \
    -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
    -H "Content-Type: application/json; charset=UTF-8" \
    -H "User-Agent: okhttp/3.12.1" \
    -H "CF-Client-Version: a-6.11-2223" \
    -d "${req_body}")"; then
    log_warn "Cloudflare WARP 注册接口请求失败（可能被机房 IP 限流），可改用导入已有 reg.json 或手动填入凭据。"
    return 1
  fi

  local tmp_reg="/tmp/amy4-warp-reg.$$.json"
  printf '%s\n' "${resp}" > "${tmp_reg}"
  chmod 0600 "${tmp_reg}"

  # Inject our generated private_key into parsed values
  local orig_priv="${WARP_PRIV_KEY}"
  if command -v python3 >/dev/null 2>&1; then
    local parsed
    parsed="$(python3 - "${tmp_reg}" "${DEFAULT_CF_WARP_ENDPOINT}" "${DEFAULT_CF_WARP_PUBKEY}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)

def normalize_endpoint(ep, default_ep):
    s = str(ep or "").strip()
    if not s:
        return default_ep
    if s.startswith("["):
        end = s.find("]")
        if end == -1:
            return default_ep
        host = s[1:end].strip()
        rest = s[end + 1:].strip()
        if not host:
            return default_ep
        if not rest or rest == ":":
            return f"[{host}]:2408"
        if rest.startswith(":"):
            port = rest[1:].strip()
            if not port or (port.isdigit() and int(port) == 0):
                return f"[{host}]:2408"
            return f"[{host}]:{port}"
        return f"[{host}]:2408"
    if s.count(":") >= 2:
        return f"[{s}]:2408"
    if ":" in s:
        host, port = s.rsplit(":", 1)
        host, port = host.strip(), port.strip()
        if not host:
            return default_ep
        if not port or (port.isdigit() and int(port) == 0):
            return f"{host}:2408"
        return f"{host}:{port}"
    return f"{s}:2408"

cfg = d.get("config") or {}
addrs = (cfg.get("interface") or {}).get("addresses") or {}
peers = cfg.get("peers") or []
p0 = peers[0] if peers and isinstance(peers[0], dict) else {}
ep0 = p0.get("endpoint") if isinstance(p0.get("endpoint"), dict) else {}
ep = normalize_endpoint(ep0.get("v4") or ep0.get("host") or ep0.get("v6") or sys.argv[2], sys.argv[2])
v4 = addrs.get("v4") or "172.16.0.2"
v6 = addrs.get("v6") or ""
if "/" not in v4:
    v4 += "/32"
if v6 and "/" not in v6:
    v6 += "/128"
print(p0.get("public_key") or sys.argv[3])
print(ep)
print(v4)
print(v6)
print(cfg.get("client_id") or "")
PY
)"
    WARP_PEER_PUBKEY="$(printf '%s\n' "${parsed}" | sed -n '1p')"
    WARP_ENDPOINT="$(printf '%s\n' "${parsed}" | sed -n '2p')"
    WARP_IPV4="$(printf '%s\n' "${parsed}" | sed -n '3p')"
    WARP_IPV6="$(printf '%s\n' "${parsed}" | sed -n '4p')"
    WARP_CLIENT_ID="$(printf '%s\n' "${parsed}" | sed -n '5p')"
  else
    WARP_PEER_PUBKEY="$(extract_json_peer_pubkey_shell "${tmp_reg}")"
    WARP_ENDPOINT="$(extract_json_endpoint_shell "${tmp_reg}")"
    WARP_IPV4="$(extract_json_addr_shell "${tmp_reg}" "v4")"
    WARP_IPV6="$(extract_json_addr_shell "${tmp_reg}" "v6")"
    WARP_CLIENT_ID="$(grep -oE '"client_id"[[:space:]]*:[[:space:]]*"[^"]+"' "${tmp_reg}" | head -n1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
    [[ -z "${WARP_PEER_PUBKEY}" ]] && WARP_PEER_PUBKEY="${DEFAULT_CF_WARP_PUBKEY}"
    [[ -z "${WARP_IPV4}" ]] && WARP_IPV4="172.16.0.2"
    [[ "${WARP_IPV4}" != */* ]] && WARP_IPV4="${WARP_IPV4}/32"
    [[ -n "${WARP_IPV6}" && "${WARP_IPV6}" != */* ]] && WARP_IPV6="${WARP_IPV6}/128"
  fi
  WARP_ENDPOINT="$(normalize_warp_endpoint "${WARP_ENDPOINT}")"
  rm -f "${tmp_reg}"

  WARP_PRIV_KEY="${orig_priv}"
  WARP_RESERVED_JSON="$(decode_reserved_from_client_id "${WARP_CLIENT_ID}")"
  [[ -z "${WARP_RESERVED_JSON}" ]] && WARP_RESERVED_JSON="[0, 0, 0]"
  save_warp_cred_file
  return 0
}

prompt_warp_manual() {
  WARP_PRIV_KEY="$(prompt_val "WARP WireGuard private_key (base64)" "${WARP_PRIV_KEY}")"
  if [[ -z "${WARP_PRIV_KEY}" ]]; then
    log_err "private_key 不能为空。"
    exit 1
  fi
  WARP_PEER_PUBKEY="$(prompt_val "WARP peer_public_key (base64)" "${WARP_PEER_PUBKEY:-${DEFAULT_CF_WARP_PUBKEY}}")"
  WARP_ENDPOINT="$(prompt_val "WARP Endpoint (ip:port)" "${WARP_ENDPOINT:-${DEFAULT_CF_WARP_ENDPOINT}}")"
  WARP_ENDPOINT="$(normalize_warp_endpoint "${WARP_ENDPOINT}")"
  WARP_IPV4="$(prompt_val "WARP 本地 IPv4 地址 (带掩码)" "${WARP_IPV4:-172.16.0.2/32}")"
  WARP_IPV6="$(prompt_val "WARP 本地 IPv6 地址 (可选，留空跳过)" "${WARP_IPV6}")"
  WARP_CLIENT_ID="$(prompt_val "CF WARP client_id (base64，留空则手动填 reserved)" "${WARP_CLIENT_ID}")"
  if [[ -n "${WARP_CLIENT_ID}" ]]; then
    WARP_RESERVED_JSON="$(decode_reserved_from_client_id "${WARP_CLIENT_ID}")"
  else
    local res_csv
    res_csv="$(prompt_val "3 字节 reserved (逗号分隔如 1,2,3，留空为 0,0,0)" "0,0,0")"
    WARP_RESERVED_JSON="[${res_csv}]"
  fi
  save_warp_cred_file
}

configure_warp_settings() {
  if [[ ${NON_INTERACTIVE} -eq 0 && ${WARP_TYPE_SET} -eq 0 ]]; then
    echo ""
    echo -e "${CYAN}=== 出站路由与 Cloudflare WARP 配置 (可选) ===${NC}"
    echo "  1) 关闭 (默认直连，保持最简配置)"
    echo "  2) 原生内置 CF WARP (纯用户态 WireGuard，免 root/TUN，适合低内存 VPS)"
    echo "  3) 转发到本机已有 SOCKS5 代理 (如 sing-box 127.0.0.1:10808)"
    local wc
    read -r -p "请选择 [1-3，默认 1]: " wc || true
    wc="${wc:-1}"
    case "${wc}" in
      1) WARP_TYPE="off" ;;
      2) WARP_TYPE="native" ;;
      3) WARP_TYPE="socks5" ;;
      *) log_err "无效选择: ${wc}"; exit 1 ;;
    esac
  fi

  if [[ "${WARP_TYPE}" == "off" ]]; then
    return 0
  fi

  if [[ "${WARP_TYPE}" == "native" ]]; then
    if [[ -n "${WARP_REG_PATH}" ]]; then
      load_warp_reg_file "${WARP_REG_PATH}" || exit 1
    elif [[ ${NON_INTERACTIVE} -eq 1 ]]; then
      if [[ -f "${WARP_CRED_FILE}" ]]; then
        load_warp_reg_file "${WARP_CRED_FILE}" || exit 1
      else
        register_warp_native || exit 1
      fi
    else
      echo ""
      echo -e "${CYAN}=== 选择 CF WARP 凭据来源 ===${NC}"
      echo "  1) 自动向 Cloudflare 注册免费 WARP 账号 (凭据以 0600 写入 ${WARP_CRED_FILE})"
      echo "  2) 导入已有凭据文件 (兼容 ${WARP_CRED_FILE} 与 sing-box warp/reg.json)"
      echo "  3) 手动填入 private_key / local_addresses / client_id"
      local def_cred="1"
      [[ -f "${WARP_CRED_FILE}" ]] && def_cred="2"
      local cc
      read -r -p "请选择 [1-3，默认 ${def_cred}]: " cc || true
      cc="${cc:-${def_cred}}"
      case "${cc}" in
        1)
          if ! register_warp_native; then
            if prompt_yn "改为手动填入 WARP 凭据？" "y"; then
              prompt_warp_manual
            else
              exit 1
            fi
          fi
          ;;
        2)
          local reg_in
          reg_in="$(prompt_val "已有 WARP 凭据文件路径" "${WARP_CRED_FILE}")"
          load_warp_reg_file "${reg_in}" || exit 1
          ;;
        3)
          prompt_warp_manual
          ;;
        *) log_err "无效选择: ${cc}"; exit 1 ;;
      esac
    fi
  elif [[ "${WARP_TYPE}" == "socks5" ]]; then
    WARP_SOCKS_ADDR="$(prompt_val "本机/上游 SOCKS5 代理地址" "${WARP_SOCKS_ADDR}")"
    if [[ ${NON_INTERACTIVE} -eq 0 ]]; then
      WARP_SOCKS_USER="$(prompt_val "SOCKS5 用户名 (无认证留空)" "")"
      if [[ -n "${WARP_SOCKS_USER}" ]]; then
        read -r -s -p "SOCKS5 密码 (输入不回显): " WARP_SOCKS_PASS || true
        echo ""
      fi
    fi
  fi

  if [[ ${NON_INTERACTIVE} -eq 0 ]]; then
    echo ""
    echo -e "${CYAN}=== 选择 WARP 分流策略 ===${NC}"
    echo "  1) split  — 按域名分流（推荐默认：仅 Google / Antigravity / Gemini / NotebookLM / YouTube / Google Cloud 走 WARP，其余直连）"
    echo "              提示：可避免全局 WARP 导致 api.github.com 403 及未登录 Google 搜索触发 sorry 验证码。"
    echo "  2) global — 全局走 WARP（风险提示：可能触发 api.github.com 403 或 Google sorry 验证码）"
    local mc
    read -r -p "请选择 [1-2，默认 1]: " mc || true
    mc="${mc:-1}"
    case "${mc}" in
      1) WARP_MODE="split" ;;
      2)
        WARP_MODE="global"
        log_warn "已选择 global 全局 WARP 模式：部分站点（如 api.github.com / Google 未登录搜索）可能触发风控验证。"
        ;;
      *) log_err "无效选择: ${mc}"; exit 1 ;;
    esac

    if [[ ${WARP_BLOCK_QUIC_SET} -eq 0 ]]; then
      if prompt_yn "是否阻断命中 WARP 规则域名的 QUIC (UDP 443)，强制浏览器走 TCP 更稳定？" "y"; then
        WARP_BLOCK_QUIC=1
      else
        WARP_BLOCK_QUIC=0
      fi
    fi
  else
    if [[ "${WARP_MODE}" == "global" ]]; then
      log_warn "非交互模式已启用 global 全局 WARP：注意 api.github.com 403 / Google sorry 风控风险。"
    fi
  fi
}

# Prints optional `,"outbounds": ..., "route": ...` JSON fragment (or empty when WARP_TYPE == off).
render_outbounds_and_route_fragment() {
  if [[ "${WARP_TYPE}" == "off" ]]; then
    return 0
  fi

  local warp_ob_json=""
  if [[ "${WARP_TYPE}" == "native" ]]; then
    WARP_ENDPOINT="$(normalize_warp_endpoint "${WARP_ENDPOINT}")"
    local addrs_json="[\"$(json_escape "${WARP_IPV4}")\"]"
    if [[ -n "${WARP_IPV6}" ]]; then
      addrs_json="[\"$(json_escape "${WARP_IPV4}")\", \"$(json_escape "${WARP_IPV6}")\"]"
    fi
    local res_line=""
    if [[ -n "${WARP_RESERVED_JSON}" ]]; then
      res_line="      \"reserved\": ${WARP_RESERVED_JSON},"
    elif [[ -n "${WARP_CLIENT_ID}" ]]; then
      res_line="      \"client_id\": \"$(json_escape "${WARP_CLIENT_ID}")\","
    else
      res_line="      \"reserved\": [0, 0, 0],"
    fi
    warp_ob_json=$(cat <<EOF
    {
      "tag": "warp",
      "type": "wireguard",
      "endpoint": "$(json_escape "${WARP_ENDPOINT}")",
      "local_addresses": ${addrs_json},
      "private_key": "$(json_escape "${WARP_PRIV_KEY}")",
      "peer_public_key": "$(json_escape "${WARP_PEER_PUBKEY}")",
${res_line}
      "mtu": 1280,
      "keepalive_sec": 25,
      "dns": "1.1.1.1:53",
      "domain_strategy": "ipv4_only"
    }
EOF
)
  else
    local auth_lines=""
    if [[ -n "${WARP_SOCKS_USER}" ]]; then
      auth_lines=$(cat <<EOF
      "username": "$(json_escape "${WARP_SOCKS_USER}")",
      "password": "$(json_escape "${WARP_SOCKS_PASS}")",
EOF
)
    fi
    warp_ob_json=$(cat <<EOF
    {
      "tag": "warp",
      "type": "socks5",
      "server": "$(json_escape "${WARP_SOCKS_ADDR}")",
${auth_lines}
      "udp_enabled": true
    }
EOF
)
  fi

  local domains_json
  domains_json="$(warp_split_domains_json)"
  local rules_json=""
  local final_ob="direct"
  local sniff_enabled="true"

  if [[ "${WARP_MODE}" == "split" ]]; then
    final_ob="direct"
    if [[ ${WARP_BLOCK_QUIC} -eq 1 ]]; then
      rules_json=$(cat <<EOF
    {
      "network": ["udp"],
      "port": [443],
      "domain_suffix": ${domains_json},
      "outbound": "block"
    },
    {
      "domain_suffix": ${domains_json},
      "outbound": "warp"
    }
EOF
)
    else
      rules_json=$(cat <<EOF
    {
      "domain_suffix": ${domains_json},
      "outbound": "warp"
    }
EOF
)
    fi
  else
    final_ob="warp"
    sniff_enabled="false"
    if [[ ${WARP_BLOCK_QUIC} -eq 1 ]]; then
      rules_json=$(cat <<EOF
    {
      "network": ["udp"],
      "port": [443],
      "outbound": "block"
    }
EOF
)
    else
      rules_json=""
    fi
  fi

  cat <<EOF
,
  "outbounds": [
    {
      "tag": "direct",
      "type": "direct",
      "domain_strategy": "as_is"
    },
    {
      "tag": "block",
      "type": "reject"
    },
${warp_ob_json}
  ],
  "route": {
    "sniff": {
      "enabled": ${sniff_enabled},
      "ports": [80, 443],
      "timeout_ms": 150,
      "override_destination": true
    },
    "rules": [
${rules_json}
    ],
    "final": "${final_ob}"
  }
EOF
}

validate_and_commit_config() {
  local tmp_cfg="$1"
  if [[ -x "${INSTALL_BIN}" ]]; then
    log_info "正在执行启动前配置校验 (${INSTALL_BIN} check-config)..."
    if ! "${INSTALL_BIN}" check-config "${tmp_cfg}"; then
      log_err "配置校验未通过！已保留原有配置不动，请检查上面的错误提示。"
      rm -f "${tmp_cfg}"
      return 1
    fi
  fi
  if [[ -f "${CONFIG_FILE}" ]]; then
    cp -f "${CONFIG_FILE}" "${CONFIG_FILE}.bak"
    chmod 0640 "${CONFIG_FILE}.bak"
  fi
  mv -f "${tmp_cfg}" "${CONFIG_FILE}"
  chmod 0640 "${CONFIG_FILE}"

  local svc_group="nobody"
  getent group nogroup >/dev/null 2>&1 && svc_group="nogroup"
  chown "root:${svc_group}" "${CONFIG_DIR}" "${CONFIG_FILE}" 2>/dev/null || true
  [[ -f "${CONFIG_DIR}/cert.pem" ]] && chown "root:${svc_group}" "${CONFIG_DIR}/cert.pem" 2>/dev/null || true
  [[ -f "${CONFIG_DIR}/key.pem" ]] && chown "root:${svc_group}" "${CONFIG_DIR}/key.pem" 2>/dev/null || true
  [[ -f "${WARP_CRED_FILE}" ]] && chown root:root "${WARP_CRED_FILE}" 2>/dev/null && chmod 0600 "${WARP_CRED_FILE}" || true
  return 0
}

read_proc_sysctl_val() {
  local path="$1"
  [[ -r "${path}" ]] || return 1
  tr -d ' \t\r\n' < "${path}" 2>/dev/null || true
}

apply_live_sysctl() {
  local key="$1"
  local val="$2"
  local proc_path="$3"
  if [[ "${PROC_SYS_NET}" == "/proc/sys/net" ]] && command -v sysctl >/dev/null 2>&1; then
    sysctl -w "${key}=${val}" >/dev/null 2>&1
    return $?
  fi
  [[ -w "${proc_path}" ]] || return 1
  printf '%s\n' "${val}" > "${proc_path}" 2>/dev/null
}

is_bbr_persisted_in_sysctl_files() {
  local f
  for f in "${SYSCTL_MAIN_CONF}" "${SYSCTL_D_DIR}"/*.conf; do
    [[ -r "${f}" ]] || continue
    if grep -qE '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*bbr([[:space:]]*(#.*)?)$' "${f}" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

ensure_bbr_boot_services() {
  if has_systemd; then
    # systemd-modules-load.service and systemd-sysctl.service automatically load
    # /etc/modules-load.d/*.conf and /etc/sysctl.d/*.conf at boot.
    return 0
  elif has_openrc && command -v rc-update >/dev/null 2>&1; then
    if [[ -f "${BBR_MODULES_FILE}" && -e "${OPENRC_INIT_DIR}/modules" ]]; then
      rc-update add modules boot >/dev/null 2>&1 || true
    fi
    if [[ -e "${OPENRC_INIT_DIR}/sysctl" ]]; then
      rc-update add sysctl boot >/dev/null 2>&1 || true
    fi
  fi
  return 0
}

configure_tcp_bbr() {
  if [[ ${SKIP_BBR:-0} -eq 1 ]]; then
    log_info "已指定 --skip-bbr，跳过 TCP BBR + fq 拥塞控制加速配置。"
    return 0
  fi

  local cc_file="${PROC_SYS_NET}/ipv4/tcp_congestion_control"
  local avail_file="${PROC_SYS_NET}/ipv4/tcp_available_congestion_control"
  local qdisc_file="${PROC_SYS_NET}/core/default_qdisc"
  local ssai_file="${PROC_SYS_NET}/ipv4/tcp_slow_start_after_idle"

  if [[ ! -r "${cc_file}" ]]; then
    log_warn "未检测到 ${cc_file}（可能为受限容器环境），已跳过 TCP BBR + fq 加速配置。"
    return 0
  fi

  local cur_cc cur_qdisc cur_ssai avail_cc
  cur_cc="$(read_proc_sysctl_val "${cc_file}" || true)"
  cur_qdisc="$(read_proc_sysctl_val "${qdisc_file}" || true)"
  cur_ssai="$(read_proc_sysctl_val "${ssai_file}" || true)"
  avail_cc="$(cat "${avail_file}" 2>/dev/null || true)"

  local has_qdisc=0 has_ssai=0
  [[ -r "${qdisc_file}" ]] && has_qdisc=1
  [[ -r "${ssai_file}" ]] && has_ssai=1

  local mod_bbr_ok=0 mod_fq_ok=0
  if command -v modprobe >/dev/null 2>&1; then
    if modprobe tcp_bbr >/dev/null 2>&1; then
      mod_bbr_ok=1
    fi
    if modprobe sch_fq >/dev/null 2>&1; then
      mod_fq_ok=1
    fi
    avail_cc="$(cat "${avail_file}" 2>/dev/null || true)"
  fi

  if [[ "${cur_cc}" != "bbr" && " ${avail_cc} " != *" bbr "* ]]; then
    log_warn "当前内核不支持 TCP BBR（未检测到 tcp_bbr 模块，可用算法: ${avail_cc:-unknown}），已跳过加速配置。"
    return 0
  fi

  local qdisc_ready=0 ssai_ready=0
  [[ ${has_qdisc} -eq 0 || "${cur_qdisc}" == "fq" ]] && qdisc_ready=1
  [[ ${has_ssai} -eq 0 || "${cur_ssai}" == "0" ]] && ssai_ready=1

  local already_persisted=0
  if is_bbr_persisted_in_sysctl_files; then
    already_persisted=1
  fi

  # Idempotent: preserve existing setup when all target sysctls are already active and persisted.
  if [[ "${cur_cc}" == "bbr" && ${qdisc_ready} -eq 1 && ${ssai_ready} -eq 1 && ${already_persisted} -eq 1 ]]; then
    if [[ -f "${BBR_SYSCTL_FILE}" ]]; then
      ensure_bbr_boot_services
      log_info "TCP BBR + fq 加速已生效并持久化 (cc=${cur_cc}, qdisc=${cur_qdisc:-n/a}, slow_start_after_idle=${cur_ssai:-n/a})。"
    else
      log_info "检测到系统已开启并持久化 TCP BBR + fq 加速 (cc=${cur_cc}, qdisc=${cur_qdisc:-n/a}, slow_start_after_idle=${cur_ssai:-n/a})，保留现有系统配置。"
    fi
    return 0
  fi

  # Probe live sysctl writability BEFORE writing persistent drop-in files so read-only
  # containers never leave orphaned /etc/sysctl.d/ files behind.
  local any_live_change=0
  if [[ ${has_qdisc} -eq 1 && "${cur_qdisc}" != "fq" ]]; then
    if apply_live_sysctl "net.core.default_qdisc" "fq" "${qdisc_file}"; then
      any_live_change=1
    fi
  fi
  if [[ "${cur_cc}" != "bbr" ]]; then
    if ! apply_live_sysctl "net.ipv4.tcp_congestion_control" "bbr" "${cc_file}"; then
      log_warn "无法写入 TCP BBR 内核参数（可能为只读 /proc/sys 或受限容器），已跳过加速配置。"
      return 0
    fi
    any_live_change=1
  fi
  if [[ ${has_ssai} -eq 1 && "${cur_ssai}" != "0" ]]; then
    if apply_live_sysctl "net.ipv4.tcp_slow_start_after_idle" "0" "${ssai_file}"; then
      any_live_change=1
    fi
  fi

  local after_cc after_qdisc after_ssai
  after_cc="$(read_proc_sysctl_val "${cc_file}" || true)"
  after_qdisc="$(read_proc_sysctl_val "${qdisc_file}" || true)"
  after_ssai="$(read_proc_sysctl_val "${ssai_file}" || true)"

  if [[ "${after_cc}" != "bbr" ]]; then
    log_warn "TCP BBR 启用未生效（当前算法: ${after_cc:-unknown}，可能受容器限制），已跳过持久化。"
    return 0
  fi

  # If BBR was already active and persisted elsewhere, and none of the missing supplementary
  # parameters could be applied (e.g. read-only /proc/sys), avoid writing redundant drop-ins.
  if [[ "${cur_cc}" == "bbr" && ${already_persisted} -eq 1 && ${any_live_change} -eq 0 ]]; then
    log_warn "系统已启用 TCP BBR，但补齐 fq / slow_start_after_idle 写入受限，已保留现有系统配置。"
    return 0
  fi

  if [[ ${mod_bbr_ok} -eq 1 || ( ${mod_fq_ok} -eq 1 && "${after_qdisc}" == "fq" ) ]]; then
    local mod_dir
    mod_dir="$(dirname "${BBR_MODULES_FILE}")"
    if mkdir -p "${mod_dir}" 2>/dev/null; then
      if {
        echo "# Managed by amy4-server installer: TCP BBR + fq acceleration"
        if [[ ${mod_bbr_ok} -eq 1 ]]; then
          echo "tcp_bbr"
        fi
        if [[ ${mod_fq_ok} -eq 1 && "${after_qdisc}" == "fq" ]]; then
          echo "sch_fq"
        fi
      } > "${BBR_MODULES_FILE}" 2>/dev/null; then
        chmod 0644 "${BBR_MODULES_FILE}" 2>/dev/null || true
      else
        log_warn "写入 ${BBR_MODULES_FILE} 失败，重启后模块加载请手动核查。"
      fi
    fi
  fi

  local sysctl_dir
  sysctl_dir="$(dirname "${BBR_SYSCTL_FILE}")"
  if mkdir -p "${sysctl_dir}" 2>/dev/null; then
    if {
      echo "# Managed by amy4-server installer: TCP BBR + fq acceleration"
      if [[ "${after_qdisc}" == "fq" ]]; then
        echo "net.core.default_qdisc = fq"
      fi
      echo "net.ipv4.tcp_congestion_control = bbr"
      if [[ "${after_ssai}" == "0" ]]; then
        echo "net.ipv4.tcp_slow_start_after_idle = 0"
      fi
    } > "${BBR_SYSCTL_FILE}" 2>/dev/null; then
      chmod 0644 "${BBR_SYSCTL_FILE}" 2>/dev/null || true
    else
      log_warn "写入 ${BBR_SYSCTL_FILE} 失败，BBR 仅当前运行态生效。"
      return 0
    fi
  else
    log_warn "无法创建 ${sysctl_dir}，BBR 仅当前运行态生效。"
    return 0
  fi

  if [[ "${PROC_SYS_NET}" == "/proc/sys/net" ]] && command -v sysctl >/dev/null 2>&1; then
    sysctl -p "${BBR_SYSCTL_FILE}" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
  fi
  ensure_bbr_boot_services

  if [[ ${has_qdisc} -eq 1 && "${after_qdisc}" != "fq" ]]; then
    log_warn "sch_fq 队列调度器不可用，保留默认 qdisc=${after_qdisc:-unknown}，已开启并持久化 TCP BBR (${BBR_SYSCTL_FILE})。"
  else
    log_info "TCP BBR + fq 拥塞控制加速已开启并持久化 (cc=${after_cc}, qdisc=${after_qdisc:-n/a}, slow_start_after_idle=${after_ssai:-n/a}, 文件: ${BBR_SYSCTL_FILE})。"
  fi
  return 0
}

normalize_dns_addr() {
  local raw="$1"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  [[ -z "${raw}" ]] && return 0
  if [[ "${raw}" == \[*\]* ]]; then
    if [[ "${raw}" == *]:* ]]; then
      printf '%s\n' "${raw}"
    else
      printf '%s:53\n' "${raw}"
    fi
  elif [[ "${raw}" == *:*:* ]]; then
    printf '[%s]:53\n' "${raw}"
  elif [[ "${raw}" == *:* ]]; then
    printf '%s\n' "${raw}"
  else
    printf '%s:53\n' "${raw}"
  fi
}

dns_host_of() {
  local addr="$1"
  if [[ "${addr}" == \[*\]* ]]; then
    local inner="${addr#\[}"
    printf '%s\n' "${inner%%\]*}"
  elif [[ "${addr}" == *:*:* ]]; then
    printf '%s\n' "${addr}"
  else
    printf '%s\n' "${addr%%:*}"
  fi
}

dns_provider_of() {
  local ip
  ip="$(dns_host_of "$1")"
  case "${ip}" in
    8.8.8.8|8.8.4.4|2001:4860:4860::8888|2001:4860:4860::8844) echo "google" ;;
    1.1.1.1|1.0.0.1|2606:4700:4700::1111|2606:4700:4700::1001) echo "cloudflare" ;;
    9.9.9.9|149.112.112.112|2620:fe::fe|2620:fe::9) echo "quad9" ;;
    *) echo "${ip}" ;;
  esac
}

# Probes public DNS candidates concurrently and prints `<min_rtt_ms> <ip>` lines sorted ascending.
# Prefers real UDP/53 DNS queries via python3 (or dig), falling back to ping for minimal Alpine/BusyBox.
probe_public_dns_rtts() {
  local candidates="${1:-${DNS_PROBE_CANDIDATES}}"
  local c_arr=()
  read -r -a c_arr <<< "${candidates}"
  [[ ${#c_arr[@]} -eq 0 ]] && return 0

  if command -v python3 >/dev/null 2>&1; then
    python3 - "${c_arr[@]}" 2>/dev/null <<'PY' || true
import select, socket, struct, sys, time

ips = [a.strip() for a in sys.argv[1:] if a.strip()]
if not ips:
    sys.exit(0)

qname = b"\x07example\x03com\x00"

def probe_round(target_ips, round_idx, timeout_sec):
    socks = {}
    pending = {}
    results = {}
    for idx, ip in enumerate(target_ips):
        try:
            fam = socket.AF_INET6 if ":" in ip else socket.AF_INET
            s = socket.socket(fam, socket.SOCK_DGRAM)
            s.setblocking(False)
            txid = (0x4100 + round_idx * 37 + idx * 13) & 0xFFFF
            pkt = struct.pack("!HHHHHH", txid, 0x0100, 1, 0, 0, 0) + qname + struct.pack("!HH", 1, 1)
            t0 = time.monotonic()
            s.sendto(pkt, (ip, 53))
            socks[s] = (ip, txid, t0)
            pending[ip] = s
        except OSError:
            pass

    deadline = time.monotonic() + timeout_sec
    try:
        while pending:
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            rlist, _, _ = select.select(list(pending.values()), [], [], rem)
            if not rlist:
                break
            now = time.monotonic()
            for s in rlist:
                ip, txid, t0 = socks[s]
                try:
                    data, addr = s.recvfrom(512)
                except OSError:
                    continue
                if len(data) < 12:
                    continue
                if addr[0] != ip:
                    continue
                rid = struct.unpack("!H", data[:2])[0]
                is_resp = (data[2] & 0x80) != 0
                rcode = data[3] & 0x0F
                if rid == txid and is_resp and rcode == 0:
                    results[ip] = (now - t0) * 1000.0
                    pending.pop(ip, None)
    finally:
        for s in socks:
            try:
                s.close()
            except OSError:
                pass
    return results

best = {}
r1 = probe_round(ips, 1, 0.9)
for ip, ms in r1.items():
    best[ip] = ms

# Run a second quick round only for responsive resolvers to eliminate ARP/first-packet jitter
if r1:
    r2 = probe_round([ip for ip in ips if ip in r1], 2, 0.8)
    for ip, ms in r2.items():
        if ip not in best or ms < best[ip]:
            best[ip] = ms

order = {ip: i for i, ip in enumerate(ips)}
for ip, ms in sorted(best.items(), key=lambda kv: (kv[1], order.get(kv[0], 999))):
    print(f"{ms:.1f} {ip}")
PY
    return 0
  fi

  local tmp_dir
  tmp_dir="$(mktemp -d)" || return 0
  local pids=()
  local idx=0
  local ip

  if command -v dig >/dev/null 2>&1; then
    for ip in "${c_arr[@]}"; do
      idx=$((idx + 1))
      (
        local out ms
        out="$(dig +time=1 +tries=1 +noall +comments +stats "@${ip}" example.com A 2>/dev/null || true)"
        if printf '%s\n' "${out}" | grep -q 'status: NOERROR'; then
          ms="$(printf '%s\n' "${out}" | sed -nE 's/.*Query time:[[:space:]]*([0-9]+)[[:space:]]*msec.*/\1/p' | head -n1)"
          if [[ -n "${ms}" ]]; then
            printf '%s.0 %s\n' "${ms}" "${ip}" > "${tmp_dir}/${idx}.res"
          fi
        fi
      ) &
      pids+=("$!")
    done
  elif command -v ping >/dev/null 2>&1; then
    for ip in "${c_arr[@]}"; do
      idx=$((idx + 1))
      (
        local out ms
        out="$(ping -c 2 -W 1 "${ip}" 2>/dev/null || true)"
        ms="$(printf '%s\n' "${out}" | sed -nE 's/.*time=([0-9]+(\.[0-9]+)?)[[:space:]]*ms.*/\1/p' | awk 'BEGIN{m=-1} {if(m<0 || $1+0 < m) m=$1+0} END{if(m>=0) printf "%.1f\n", m}')"
        if [[ -n "${ms}" ]]; then
          printf '%s %s\n' "${ms}" "${ip}" > "${tmp_dir}/${idx}.res"
        fi
      ) &
      pids+=("$!")
    done
  fi

  local p
  for p in "${pids[@]}"; do
    wait "${p}" 2>/dev/null || true
  done

  local f
  for f in "${tmp_dir}"/*.res; do
    [[ -f "${f}" ]] && cat "${f}"
  done | LC_ALL=C sort -k1,1n || true

  rm -rf "${tmp_dir}" 2>/dev/null || true
  return 0
}

pick_distinct_fallback_dns() {
  local primary_addr="$1"
  local primary_prov
  primary_prov="$(dns_provider_of "${primary_addr}")"
  local cand
  for cand in ${DNS_PROBE_CANDIDATES} 8.8.8.8 1.1.1.1 9.9.9.9; do
    if [[ "$(dns_provider_of "${cand}")" != "${primary_prov}" ]]; then
      normalize_dns_addr "${cand}"
      return 0
    fi
  done
  printf '%s\n' "${DEFAULT_FALLBACK_DNS}"
}

select_dns_from_probe_output() {
  local raw_lines="$1"
  PROBED_UPSTREAM_DNS=""
  PROBED_FALLBACK_DNS=""
  PROBED_DNS_SUMMARY=""

  local sorted_lines
  sorted_lines="$(printf '%s\n' "${raw_lines}" | awk 'NF >= 2 && $1 ~ /^[0-9]+(\.[0-9]+)?$/ { print $1, $2 }' | LC_ALL=C sort -k1,1n)"
  [[ -z "${sorted_lines}" ]] && return 1

  local primary_ip="" primary_prov="" fallback_ip="" summary=""
  local rtt ip prov
  while read -r rtt ip; do
    [[ -z "${ip}" ]] && continue
    [[ -n "${summary}" ]] && summary+=", "
    summary+="${ip}=${rtt}ms"
    prov="$(dns_provider_of "${ip}")"
    if [[ -z "${primary_ip}" ]]; then
      primary_ip="${ip}"
      primary_prov="${prov}"
    elif [[ -z "${fallback_ip}" && "${prov}" != "${primary_prov}" ]]; then
      fallback_ip="${ip}"
    fi
  done <<< "${sorted_lines}"

  [[ -z "${primary_ip}" ]] && return 1
  PROBED_UPSTREAM_DNS="$(normalize_dns_addr "${primary_ip}")"
  if [[ -n "${fallback_ip}" ]]; then
    PROBED_FALLBACK_DNS="$(normalize_dns_addr "${fallback_ip}")"
  else
    PROBED_FALLBACK_DNS="$(pick_distinct_fallback_dns "${PROBED_UPSTREAM_DNS}")"
  fi
  PROBED_DNS_SUMMARY="${summary}"
  return 0
}

configure_dns_settings() {
  if [[ ${UPSTREAM_DNS_SET} -eq 1 ]]; then
    UPSTREAM_DNS="$(normalize_dns_addr "${UPSTREAM_DNS}")"
  fi
  if [[ ${FALLBACK_DNS_SET} -eq 1 ]]; then
    FALLBACK_DNS="$(normalize_dns_addr "${FALLBACK_DNS}")"
  fi

  if [[ ${UPSTREAM_DNS_SET} -eq 1 && ${FALLBACK_DNS_SET} -eq 1 ]]; then
    log_info "使用指定直连 DNS: upstream_dns=${UPSTREAM_DNS}, fallback_dns=${FALLBACK_DNS}"
    return 0
  fi

  if [[ ${EX_HAS_CFG:-0} -eq 1 && ${NON_INTERACTIVE:-0} -eq 0 && ${UPSTREAM_DNS_SET} -eq 0 && ${FALLBACK_DNS_SET} -eq 0 && -n "${EX_UPSTREAM_DNS:-}" ]]; then
    local ex_fb="${EX_FALLBACK_DNS:-$(pick_distinct_fallback_dns "${EX_UPSTREAM_DNS}")}"
    if prompt_yn "保留现有直连 DNS 配置 (主: ${EX_UPSTREAM_DNS} / 备: ${ex_fb})？（选 N 重新测速优选）" "y"; then
      UPSTREAM_DNS="$(normalize_dns_addr "${EX_UPSTREAM_DNS}")"
      FALLBACK_DNS="$(normalize_dns_addr "${ex_fb}")"
      return 0
    fi
  fi

  if [[ ${SKIP_DNS_PROBE:-0} -eq 1 ]]; then
    [[ -z "${UPSTREAM_DNS}" ]] && UPSTREAM_DNS="$(normalize_dns_addr "${EX_UPSTREAM_DNS:-${DEFAULT_UPSTREAM_DNS}}")"
    [[ -z "${FALLBACK_DNS}" ]] && FALLBACK_DNS="$(normalize_dns_addr "${EX_FALLBACK_DNS:-$(pick_distinct_fallback_dns "${UPSTREAM_DNS}")}")"
    if [[ "$(dns_host_of "${FALLBACK_DNS}")" == "$(dns_host_of "${UPSTREAM_DNS}")" ]]; then
      FALLBACK_DNS="$(pick_distinct_fallback_dns "${UPSTREAM_DNS}")"
    fi
    log_info "已跳过 DNS 测速，使用直连 DNS: upstream_dns=${UPSTREAM_DNS}, fallback_dns=${FALLBACK_DNS}"
    return 0
  fi

  log_info "正在探测最快直连公共 DNS (${DNS_PROBE_CANDIDATES})..."
  local probe_out=""
  probe_out="$(probe_public_dns_rtts "${DNS_PROBE_CANDIDATES}" || true)"
  if select_dns_from_probe_output "${probe_out}"; then
    if [[ ${UPSTREAM_DNS_SET} -eq 0 ]]; then
      UPSTREAM_DNS="${PROBED_UPSTREAM_DNS}"
    fi
    if [[ ${FALLBACK_DNS_SET} -eq 0 ]]; then
      if [[ "$(dns_provider_of "${PROBED_UPSTREAM_DNS}")" != "$(dns_provider_of "${UPSTREAM_DNS}")" ]]; then
        FALLBACK_DNS="${PROBED_UPSTREAM_DNS}"
      elif [[ "$(dns_provider_of "${PROBED_FALLBACK_DNS}")" != "$(dns_provider_of "${UPSTREAM_DNS}")" ]]; then
        FALLBACK_DNS="${PROBED_FALLBACK_DNS}"
      else
        FALLBACK_DNS="$(pick_distinct_fallback_dns "${UPSTREAM_DNS}")"
      fi
    fi
    log_info "公共 DNS 测速结果: ${PROBED_DNS_SUMMARY} -> 已优选 upstream_dns=${UPSTREAM_DNS}, fallback_dns=${FALLBACK_DNS}"
  else
    [[ -z "${UPSTREAM_DNS}" ]] && UPSTREAM_DNS="${EX_UPSTREAM_DNS:-${DEFAULT_UPSTREAM_DNS}}"
    [[ -z "${FALLBACK_DNS}" ]] && FALLBACK_DNS="${EX_FALLBACK_DNS:-$(pick_distinct_fallback_dns "${UPSTREAM_DNS}")}"
    UPSTREAM_DNS="$(normalize_dns_addr "${UPSTREAM_DNS}")"
    FALLBACK_DNS="$(normalize_dns_addr "${FALLBACK_DNS}")"
    if [[ "$(dns_host_of "${FALLBACK_DNS}")" == "$(dns_host_of "${UPSTREAM_DNS}")" ]]; then
      FALLBACK_DNS="$(pick_distinct_fallback_dns "${UPSTREAM_DNS}")"
    fi
    log_warn "公共 DNS 自动测速未收到应答，回退默认配置: upstream_dns=${UPSTREAM_DNS}, fallback_dns=${FALLBACK_DNS}"
  fi
  return 0
}

install_and_restart_service() {
  local svc_group="nobody"
  getent group nogroup >/dev/null 2>&1 && svc_group="nogroup"

  if has_systemd; then
    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=Amy4 Multi-Protocol Landing Server (ANet / WOSP / AnyTLS v2 / Hysteria2)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
Group=${svc_group}
ExecStart=${INSTALL_BIN} run ${CONFIG_FILE}
Restart=on-failure
RestartSec=3s
LimitNOFILE=65536
MemoryMax=512M
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadOnlyPaths=${CONFIG_DIR}
MemoryDenyWriteExecute=true
Environment=RUST_LOG=info

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now amy4-server.service
    systemctl restart amy4-server.service
    sleep 1
    systemctl --no-pager -l status amy4-server.service || true
  elif has_openrc; then
    if [[ -x "${OPENRC_FILE}" ]]; then
      rc-service amy4-server restart || true
      rc-service amy4-server status || true
    else
      log_warn "检测到 Alpine/OpenRC 环境，未找到 ${OPENRC_FILE}。"
      log_info "可执行以下命令手动运行或配置 OpenRC 服务："
      echo "  ${INSTALL_BIN} run ${CONFIG_FILE}"
    fi
  else
    log_warn "系统未检测到 systemd 或 OpenRC，请手动运行: ${INSTALL_BIN} run ${CONFIG_FILE}"
  fi
}

restart_existing_service() {
  if has_systemd; then
    systemctl restart amy4-server.service
    systemctl --no-pager -l status amy4-server.service || true
  elif has_openrc && [[ -x "${OPENRC_FILE}" ]]; then
    rc-service amy4-server restart
    rc-service amy4-server status || true
  else
    log_warn "未检测到已托管的 systemd/OpenRC 服务，请手动重启: ${INSTALL_BIN} run ${CONFIG_FILE}"
  fi
}

update_warp_in_existing_config() {
  if [[ ! -f "${CONFIG_FILE}" ]]; then
    log_err "未找到现有配置文件: ${CONFIG_FILE}"
    exit 1
  fi
  WARP_TYPE_SET=0
  WARP_BLOCK_QUIC_SET=0
  configure_warp_settings

  local frag
  frag="$(render_outbounds_and_route_fragment)"
  local tmp_cfg="${CONFIG_FILE}.tmp.$$"

  if command -v python3 >/dev/null 2>&1; then
    python3 - "${CONFIG_FILE}" "${tmp_cfg}" "${frag}" <<'PY'
import json, sys
src, dst, frag = sys.argv[1], sys.argv[2], sys.argv[3].strip()
with open(src, "r", encoding="utf-8") as f:
    cfg = json.load(f)
cfg.pop("outbounds", None)
cfg.pop("route", None)
if frag:
    patch = json.loads("{" + frag.lstrip(",") + "}")
    cfg["outbounds"] = patch["outbounds"]
    cfg["route"] = patch["route"]
with open(dst, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY
  else
    log_err "就地切换现有配置的 WARP 字段需要 python3（未检测到 python3 时请选择菜单「1) 重新配置协议 / 端口 / 密钥」完整重写配置）。"
    exit 1
  fi

  validate_and_commit_config "${tmp_cfg}" || exit 1
  restart_existing_service
  log_info "Cloudflare WARP 出站与分流策略已更新 (type=${WARP_TYPE}, mode=${WARP_MODE}, block_quic=${WARP_BLOCK_QUIC})。"
}

load_existing_protocol_defaults() {
  EX_HAS_CFG=0
  EX_HAS_EXISTING_CERT=0
  EX_CERT_IS_SELF_SIGNED=1
  EX_HOST=""
  EX_REMARK="${REMARK}"
  EX_UPSTREAM_DNS=""
  EX_FALLBACK_DNS=""
  EX_ANET_ON="y"; EX_ANET_PORT="8443"; EX_ANET_KEY=""; EX_ANET_SNI="dm.toutiao.com"; EX_ANET_MUX="y"
  EX_WOSP_ON="y"; EX_WOSP_PORT="809"; EX_WOSP_KEY=""; EX_WOSP_HTTPS="n"; EX_WOSP_HDR="n"
  EX_ANYTLS_ON="y"; EX_ANYTLS_PORT="443"; EX_ANYTLS_PW=""; EX_ANYTLS_FB=""
  EX_HY2_ON="y"; EX_HY2_PORT="443"; EX_HY2_PW=""; EX_HY2_OBFS_ON="y"; EX_HY2_OBFS_PW=""; EX_HY2_PORTS=""; EX_HY2_UP="0"; EX_HY2_DOWN="0"
  EX_ROUTING_FRAGMENT=""

  if [[ ! -f "${CONFIG_FILE}" ]] || ! command -v python3 >/dev/null 2>&1; then
    return 0
  fi

  local eval_lines=""
  eval_lines="$(python3 - "${CONFIG_FILE}" 2>/dev/null <<'PY' || true
import json, shlex, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    cfg = json.load(f)

def q(k, v):
    print(f"{k}={shlex.quote(str(v))}")

def port_of(listen, fallback):
    s = str(listen or "").strip()
    if ":" in s:
        p = s.rsplit(":", 1)[-1].strip()
        if p:
            return p
    return fallback

q("EX_HAS_CFG", "1")
q("EX_HOST", cfg.get("public_host") or "")
q("EX_REMARK", cfg.get("remark") or "Amy4")
q("EX_UPSTREAM_DNS", cfg.get("upstream_dns") or "")
q("EX_FALLBACK_DNS", cfg.get("fallback_dns") or "")

anet = cfg.get("anet")
q("EX_ANET_ON", "y" if isinstance(anet, dict) else "n")
if isinstance(anet, dict):
    q("EX_ANET_PORT", port_of(anet.get("listen"), "8443"))
    keys = anet.get("server_keys") or []
    q("EX_ANET_KEY", keys[0] if keys else "")
    q("EX_ANET_SNI", anet.get("sni") or "dm.toutiao.com")
    q("EX_ANET_MUX", "y" if anet.get("allow_wosp_mux", True) else "n")

wosp = cfg.get("wosp")
q("EX_WOSP_ON", "y" if isinstance(wosp, dict) else "n")
if isinstance(wosp, dict):
    q("EX_WOSP_PORT", port_of(wosp.get("listen"), "809"))
    keys = wosp.get("server_keys") or []
    q("EX_WOSP_KEY", keys[0] if keys else "")
    q("EX_WOSP_HTTPS", "y" if wosp.get("enable_https", False) else "n")
    q("EX_WOSP_HDR", "y" if wosp.get("payload_http_header", False) else "n")

anytls = cfg.get("anytls")
q("EX_ANYTLS_ON", "y" if isinstance(anytls, dict) else "n")
if isinstance(anytls, dict):
    q("EX_ANYTLS_PORT", port_of(anytls.get("listen"), "443"))
    q("EX_ANYTLS_PW", anytls.get("password") or "")
    q("EX_ANYTLS_FB", anytls.get("fallback_addr") or "")
    if anytls.get("insecure") is False:
        q("EX_CERT_IS_SELF_SIGNED", "0")

hy2 = cfg.get("hysteria2")
q("EX_HY2_ON", "y" if isinstance(hy2, dict) else "n")
if isinstance(hy2, dict):
    q("EX_HY2_PORT", port_of(hy2.get("listen"), "443"))
    q("EX_HY2_PW", hy2.get("password") or "")
    obfs = str(hy2.get("obfs") or "").strip()
    q("EX_HY2_OBFS_ON", "y" if obfs == "salamander" else "n")
    q("EX_HY2_OBFS_PW", hy2.get("obfs_password") or "")
    q("EX_HY2_PORTS", hy2.get("ports") or "")
    q("EX_HY2_UP", hy2.get("up_mbps", 0))
    q("EX_HY2_DOWN", hy2.get("down_mbps", 0))
    if hy2.get("insecure") is False:
        q("EX_CERT_IS_SELF_SIGNED", "0")

if "outbounds" in cfg and "route" in cfg:
    frag = ",\n  \"outbounds\": " + json.dumps(cfg["outbounds"], indent=2, ensure_ascii=False).replace("\n", "\n  ")
    frag += ",\n  \"route\": " + json.dumps(cfg["route"], indent=2, ensure_ascii=False).replace("\n", "\n  ")
    q("EX_ROUTING_FRAGMENT", frag)
PY
)"
  if [[ -n "${eval_lines}" ]]; then
    eval "${eval_lines}"
  fi
  if [[ -f "${CONFIG_DIR}/cert.pem" && -f "${CONFIG_DIR}/key.pem" ]]; then
    EX_HAS_EXISTING_CERT=1
  fi
  if [[ -f "${CONFIG_DIR}/reload-cert.sh" ]]; then
    EX_CERT_IS_SELF_SIGNED=0
  fi
}

configure_protocols() {
  load_existing_protocol_defaults
  local default_ip
  if [[ -n "${EX_HOST}" ]]; then
    default_ip="${EX_HOST}"
  else
    default_ip="$(curl -4fsSL --max-time 4 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || echo "127.0.0.1")"
  fi
  HOST="${HOST:-$(prompt_val "服务器公网域名或 IP" "${default_ip}")}"
  REMARK="$(prompt_val "客户端节点备注前缀" "${EX_REMARK}")"

  setup_tls_cert "${HOST}"

  local enable_anet=0 enable_wosp=0 enable_anytls=0 enable_hy2=0
  if [[ -n "${PROTO_LIST}" ]]; then
    [[ ",${PROTO_LIST}," == *",anet,"* ]] && enable_anet=1
    [[ ",${PROTO_LIST}," == *",wosp,"* ]] && enable_wosp=1
    [[ ",${PROTO_LIST}," == *",anytls,"* ]] && enable_anytls=1
    [[ ",${PROTO_LIST}," == *",hy2,"* || ",${PROTO_LIST}," == *",hysteria2,"* ]] && enable_hy2=1
  elif [[ ${NON_INTERACTIVE} -eq 1 ]]; then
    enable_anet=1; enable_wosp=1; enable_anytls=1; enable_hy2=1
  else
    echo ""
    if [[ ${EX_HAS_CFG} -eq 1 ]]; then
      echo -e "${CYAN}=== 选择要启用的落地协议（直接回车即保留当前配置）===${NC}"
    else
      echo -e "${CYAN}=== 选择要启用的落地协议 ===${NC}"
    fi
    prompt_yn "1) 启用 ANet 落地 (TLS 1.2/1.3 + HTTP 伪装 + 可选同口复用 WOSP)" "${EX_ANET_ON}" && enable_anet=1
    prompt_yn "2) 启用 WOSP HTTPRelay 纯落地 (无需前跳认证服务器，支持前跳转发或静态头直连)" "${EX_WOSP_ON}" && enable_wosp=1
    prompt_yn "3) 启用 AnyTLS v2 落地 (动态填充 + 反探测网站回落)" "${EX_ANYTLS_ON}" && enable_anytls=1
    prompt_yn "4) 启用 Hysteria2 落地 (QUIC + Salamander 混淆 + 抗丢包)" "${EX_HY2_ON}" && enable_hy2=1
  fi

  if [[ $((enable_anet + enable_wosp + enable_anytls + enable_hy2)) -eq 0 ]]; then
    log_err "至少需要启用一个协议！"
    exit 1
  fi

  local shared_key
  shared_key="${EX_ANET_KEY:-${EX_WOSP_KEY:-$(rand_secret 24)}}"
  local fw_rules=()
  local hy2_mport_tip=""

  local anet_json="null"
  if [[ ${enable_anet} -eq 1 ]]; then
    echo ""
    log_info "--- 配置 ANet 落地 ---"
    local anet_port anet_key anet_sni anet_mux="true"
    anet_port="$(prompt_val "ANet TCP 监听端口" "${EX_ANET_PORT}")"
    anet_key="$(prompt_val "ANet ServerKey (回车保留或用随机强密钥)" "${EX_ANET_KEY:-${shared_key}}")"
    shared_key="${anet_key}"
    anet_sni="$(prompt_val "ANet 伪装 Host/SNI (导出至 amy4://)" "${EX_ANET_SNI}")"
    if ! prompt_yn "允许在 ANet 端口自动复用 WOSP HTTPRelay 落地流量？" "${EX_ANET_MUX}"; then
      anet_mux="false"
    fi
    fw_rules+=("TCP ${anet_port} (ANet)")
    anet_json=$(cat <<EOF
{
    "listen": "0.0.0.0:${anet_port}",
    "server_keys": ["$(json_escape "${anet_key}")"],
    "sni": "$(json_escape "${anet_sni}")",
    "http_request": "[M] [URL] [V]\\\\r\\\\nHost: [H]\\\\r\\\\n\\\\r\\\\n",
    "accept_http_disguise": true,
    "allow_wosp_mux": ${anet_mux},
    "block_private_targets": true,
    "fallback_addr": null
  }
EOF
)
  fi

  local wosp_json="null"
  if [[ ${enable_wosp} -eq 1 ]]; then
    echo ""
    log_info "--- 配置 WOSP HTTPRelay 纯落地 ---"
    local wosp_port wosp_key wosp_https="false" wosp_hdr="false"
    wosp_port="$(prompt_val "WOSP 监听端口 (常见前跳落地口 809)" "${EX_WOSP_PORT}")"
    wosp_key="$(prompt_val "WOSP ServerKey (默认保留或与 ANet 共用)" "${EX_WOSP_KEY:-${shared_key}}")"
    if prompt_yn "WOSP 落地是否启用 HTTPS(TLS)？(普通前跳选 N)" "${EX_WOSP_HTTPS}"; then
      wosp_https="true"
    fi
    if prompt_yn "直连导出链接是否使用 Header(Amy-Payload) 模式？(默认 Body 模式更高速，选 N)" "${EX_WOSP_HDR}"; then
      wosp_hdr="true"
    fi
    fw_rules+=("TCP ${wosp_port} (WOSP 落地)")
    wosp_json=$(cat <<EOF
{
    "listen": "0.0.0.0:${wosp_port}",
    "server_keys": ["$(json_escape "${wosp_key}")"],
    "enable_https": ${wosp_https},
    "static_http_verify_lines": "POST /api/relay HTTP/1.1\\\\r\\\\nHost: dm.toutiao.com\\\\r\\\\n",
    "payload_http_header": ${wosp_hdr},
    "session_idle_timeout_sec": 120,
    "heartbeat_interval_sec": 20,
    "max_sessions": 4096,
    "block_private_targets": true,
    "fallback_addr": null
  }
EOF
)
  fi

  local anytls_json="null"
  if [[ ${enable_anytls} -eq 1 ]]; then
    echo ""
    log_info "--- 配置 AnyTLS v2 落地 ---"
    local anytls_port anytls_pw anytls_fb anytls_insecure="false"
    anytls_port="$(prompt_val "AnyTLS TCP 监听端口" "${EX_ANYTLS_PORT}")"
    anytls_pw="$(prompt_val "AnyTLS 密码 (回车保留或用随机强密码)" "${EX_ANYTLS_PW:-$(rand_secret 24)}")"
    anytls_fb="$(prompt_val "反探测回落上游地址 (如 127.0.0.1:8080，留空用内置伪装页)" "${EX_ANYTLS_FB}")"
    [[ ${SELF_SIGNED} -eq 1 ]] && anytls_insecure="true"
    local fb_field="null"
    [[ -n "${anytls_fb}" ]] && fb_field="\"$(json_escape "${anytls_fb}")\""
    fw_rules+=("TCP ${anytls_port} (AnyTLS v2)")
    anytls_json=$(cat <<EOF
{
    "listen": "0.0.0.0:${anytls_port}",
    "password": "$(json_escape "${anytls_pw}")",
    "sni": "$(json_escape "${HOST}")",
    "fallback_addr": ${fb_field},
    "padding_scheme": "",
    "insecure": ${anytls_insecure},
    "block_private_targets": true
  }
EOF
)
  fi

  local hy2_json="null"
  if [[ ${enable_hy2} -eq 1 ]]; then
    echo ""
    log_info "--- 配置 Hysteria2 QUIC 落地 ---"
    local hy2_port hy2_pw hy2_obfs="" hy2_obfs_pw="" hy2_ports="" hy2_up="0" hy2_down="${EX_HY2_DOWN}" hy2_insecure="false"
    hy2_port="$(prompt_val "Hysteria2 UDP 监听端口" "${EX_HY2_PORT}")"
    hy2_pw="$(prompt_val "Hysteria2 认证密码 (回车保留或用随机强密码)" "${EX_HY2_PW:-$(rand_secret 24)}")"
    if prompt_yn "启用 Salamander UDP 混淆（强烈推荐，抗运营商 UDP 特征限速）？" "${EX_HY2_OBFS_ON}"; then
      hy2_obfs="salamander"
      hy2_obfs_pw="$(prompt_val "Salamander 混淆密码 (回车保留或随机)" "${EX_HY2_OBFS_PW:-$(rand_secret 20)}")"
    fi
    hy2_ports="$(prompt_val "端口跳跃范围 mport (可选，如 20000-30000，留空不启用)" "${EX_HY2_PORTS}")"
    hy2_up="$(prompt_val "服务端 Brutal 限速上限 Mbps (0=自动 BBR，推荐防运营商限速)" "${EX_HY2_UP}")"
    [[ ${SELF_SIGNED} -eq 1 ]] && hy2_insecure="true"
    fw_rules+=("UDP ${hy2_port} (Hysteria2)")
    if [[ -n "${hy2_ports}" ]]; then
      fw_rules+=("UDP ${hy2_ports} (Hysteria2 端口跳跃)")
      local first_range="${hy2_ports%%,*}"
      local ipt_range="${first_range//-/:}"
      hy2_mport_tip="iptables -t nat -A PREROUTING -p udp --dport ${ipt_range} -j REDIRECT --to-ports ${hy2_port}"
    fi
    hy2_json=$(cat <<EOF
{
    "listen": "0.0.0.0:${hy2_port}",
    "password": "$(json_escape "${hy2_pw}")",
    "sni": "$(json_escape "${HOST}")",
    "obfs": "$(json_escape "${hy2_obfs}")",
    "obfs_password": "$(json_escape "${hy2_obfs_pw}")",
    "up_mbps": ${hy2_up},
    "down_mbps": ${hy2_down},
    "udp_enabled": true,
    "insecure": ${hy2_insecure},
    "pin_sha256": "",
    "ports": "$(json_escape "${hy2_ports}")",
    "block_private_targets": true
  }
EOF
)
  fi

  local routing_fragment=""
  if [[ ${EX_HAS_CFG} -eq 1 && ${NON_INTERACTIVE} -eq 0 && ${WARP_TYPE_SET} -eq 0 && -n "${EX_ROUTING_FRAGMENT}" ]]; then
    if prompt_yn "保留现有 Cloudflare WARP 出站与分流配置不变？" "y"; then
      routing_fragment="${EX_ROUTING_FRAGMENT}"
    else
      configure_warp_settings
      routing_fragment="$(render_outbounds_and_route_fragment)"
    fi
  else
    configure_warp_settings
    routing_fragment="$(render_outbounds_and_route_fragment)"
  fi

  configure_dns_settings

  local tmp_cfg="${CONFIG_FILE}.tmp.$$"
  cat > "${tmp_cfg}" <<EOF
{
  "public_host": "$(json_escape "${HOST}")",
  "remark": "$(json_escape "${REMARK}")",
  "cert_path": "$(json_escape "${CERT_PATH}")",
  "key_path": "$(json_escape "${KEY_PATH}")",
  "upstream_dns": "$(json_escape "${UPSTREAM_DNS}")",
  "fallback_dns": "$(json_escape "${FALLBACK_DNS}")",
  "anet": ${anet_json},
  "wosp": ${wosp_json},
  "anytls": ${anytls_json},
  "hysteria2": ${hy2_json}${routing_fragment}
}
EOF

  validate_and_commit_config "${tmp_cfg}" || exit 1
  configure_tcp_bbr
  install_and_restart_service

  echo ""
  log_info "请确认 VPS 防火墙 / 安全组已放行以下端口："
  for r in "${fw_rules[@]}"; do
    echo "  - ${r}"
  done
  if [[ -n "${hy2_mport_tip}" ]]; then
    echo ""
    log_info "Hysteria2 端口跳跃参考 iptables 命令："
    echo "  ${hy2_mport_tip}"
  fi
  echo ""
  "${INSTALL_BIN}" export-links "${CONFIG_FILE}"
}

uninstall_all() {
  if has_systemd; then
    systemctl disable --now amy4-server.service 2>/dev/null || true
    rm -f "${SERVICE_FILE}"
    systemctl daemon-reload
  elif has_openrc && [[ -x "${OPENRC_FILE}" ]]; then
    rc-service amy4-server stop 2>/dev/null || true
    rc-update del amy4-server default 2>/dev/null || true
  fi
  rm -f "${INSTALL_BIN}"
  if prompt_yn "是否一并删除配置与证书目录 ${CONFIG_DIR}？" "n"; then
    rm -rf "${CONFIG_DIR}"
  fi
  log_info "amy4-server 已卸载完成。"
}

main() {
  parse_args "$@"
  require_root
  if [[ ${NON_INTERACTIVE} -eq 0 && ${UPDATE_ONLY} -eq 0 && ! -t 0 && -r /dev/tty ]]; then
    exec < /dev/tty
  fi
  local arch
  arch="$(detect_arch)"

  if [[ ${UPDATE_ONLY} -eq 1 ]]; then
    if [[ -x "${INSTALL_BIN}" ]]; then
      log_info "当前版本: $("${INSTALL_BIN}" --version 2>/dev/null || echo 'unknown')"
    fi
    install_binary "${arch}"
    log_info "更新后版本: $("${INSTALL_BIN}" --version 2>/dev/null || echo 'unknown')"
    if [[ -f "${CONFIG_FILE}" ]]; then
      "${INSTALL_BIN}" check-config "${CONFIG_FILE}"
      restart_existing_service
    fi
    return
  fi

  if [[ ${NON_INTERACTIVE} -eq 0 && ${WARP_TYPE_SET} -eq 0 && ${GITHUB_REPO_SET} -eq 0 && ${UPSTREAM_DNS_SET} -eq 0 && ${FALLBACK_DNS_SET} -eq 0 && -x "${INSTALL_BIN}" && -f "${CONFIG_FILE}" && -z "${DOWNLOAD_URL}${LOCAL_BINARY}${PROTO_LIST}" ]]; then
    echo -e "${CYAN}=== Amy4 落地服务端管理菜单 (架构: linux/${arch}) ===${NC}"
    echo "  1) 重新配置协议 / 端口 / 密钥"
    echo "  2) 配置 / 切换 Cloudflare WARP 出站与分流"
    echo "  3) 更新 amy4-server 二进制 (默认从 ${DEFAULT_GITHUB_REPO} 拉取最新并重启)"
    echo "  4) 查看当前客户端分享链接 (amy4:// / anytls:// / hysteria2://)"
    echo "  5) 重启服务并查看状态"
    echo "  6) 查看最近 50 条运行日志"
    echo "  7) 卸载 amy4-server"
    echo "  0) 退出"
    local menu_choice
    read -r -p "请选择 [0-7]: " menu_choice || true
    case "${menu_choice}" in
      1) configure_protocols ;;
      2) update_warp_in_existing_config ;;
      3)
        log_info "当前版本: $("${INSTALL_BIN}" --version 2>/dev/null || echo 'unknown')"
        install_binary "${arch}"
        log_info "更新后版本: $("${INSTALL_BIN}" --version 2>/dev/null || echo 'unknown')"
        "${INSTALL_BIN}" check-config "${CONFIG_FILE}"
        restart_existing_service
        ;;
      4) "${INSTALL_BIN}" export-links "${CONFIG_FILE}" ;;
      5) restart_existing_service ;;
      6)
        if has_systemd; then
          journalctl -u amy4-server.service -n 50 --no-pager
        else
          log_warn "当前非 systemd 环境，请查看 OpenRC 或自定义日志文件。"
        fi
        ;;
      7) uninstall_all ;;
      0|"") exit 0 ;;
      *) log_err "无效选项: ${menu_choice}"; exit 1 ;;
    esac
    return
  fi

  install_binary "${arch}"
  configure_protocols
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
