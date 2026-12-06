#!/usr/bin/env bash
# 通用镜像同步脚本（有外网的机器 / GitHub Actions runner 执行，Linux/macOS）
#
# 使用 regctl（regclient）在【有外网环境】把 Docker/OCI 镜像从上游仓库直接
# 同步到目标镜像仓库，全程不经 docker save/load、不在本地落盘镜像层
# （regctl image copy 仓库对仓库直传，保留多架构 manifest list）。
#
# 典型链路（公司内网仓库不可公网直传时）：
#   GitHub Actions（海外 runner）──直传──> 阿里云 ACR（中转）
#     ──> 公司有外网机从 ACR 拉回 ──> 私有仓库 registry.bsoft.com.cn
#     或目标机直接从阿里云 ACR pull
#
# 目标仓库按“仓库地址 + 命名空间 + 项目前缀”推导：
#   <registry>/<namespace>/<prefix>/<name>:<tag>
# 例：--registry registry.cn-hangzhou.aliyuncs.com --namespace myns --prefix bge-m3
#   ghcr.io/huggingface/text-embeddings-inference:cpu-1.8
#     -> registry.cn-hangzhou.aliyuncs.com/myns/bge-m3/text-embeddings-inference:cpu-1.8
#
# 兼容阿里云 ACR 个人版：--flat 即可（ACR 个人版 repo 只有两级 <ns>/<repo>，
# 多级路径会 push 失败；--flat 时目标为 <registry>/<namespace>/<name>:<tag>）
#
# 镜像清单在下方 TARGETS 内维护，每行格式：
#   候选源1|候选源2|...|目标
# （源按顺序回退尝试；目标取最后一段；目标 <name>:<tag> 取自首选源）
#
# 前置条件：
#   1. 执行环境可访问外网（拉取源）与目标仓库
#   2. 已配置目标仓库凭据（--user/--password 或 regctl 已有登录态）
#   3. 阿里云 ACR 个人版需预先在控制台创建 namespace 与 repo（不会自动建仓）
#
# 用法：
#   ./image-sync.sh                                   # 同步全部清单
#   ./image-sync.sh --only tei                        # 仅同步标记 tei 的行
#   ./image-sync.sh --registry xxx --namespace yyy    # 自定义目标仓库/命名空间
#   ./image-sync.sh --prefix bge-m3                   # 目标附加项目前缀
#   ./image-sync.sh --flat                            # 阿里云 ACR 个人版（两级路径）
#   ./image-sync.sh --user u --password p             # 传登录凭据（默认用已登录态）
#   ./image-sync.sh --skip-existing                   # 目标 tag 已存在时跳过
#   ./image-sync.sh --continue-on-error               # 单镜像失败继续
#   ./image-sync.sh --install-regctl                  # 自动下载 regctl 到 ./bin/
#
# regctl 获取：https://github.com/regclient/regclient/releases（本脚本按需自动下载）

set -euo pipefail

REGISTRY="registry.cn-hangzhou.aliyuncs.com"
NAMESPACE=""
PREFIX=""
FLAT=0
ONLY="all"
REG_USER=""
REG_PASSWORD=""
SKIP_EXISTING=0
CONTINUE_ON_ERROR=0
INSTALL_REGCTL=0
REGCTL_VERSION="v0.12.0"

# ---------------- 参数解析 ----------------
while [ $# -gt 0 ]; do
    case "$1" in
        --registry)           REGISTRY="$2"; shift 2 ;;
        --namespace)          NAMESPACE="$2"; shift 2 ;;
        --prefix)             PREFIX="$2"; shift 2 ;;
        --flat)               FLAT=1; shift ;;
        --only)               ONLY="$2"; shift 2 ;;
        --user)               REG_USER="$2"; shift 2 ;;
        --password)           REG_PASSWORD="$2"; shift 2 ;;
        --skip-existing)      SKIP_EXISTING=1; shift ;;
        --continue-on-error)  CONTINUE_ON_ERROR=1; shift ;;
        --install-regctl)     INSTALL_REGCTL=1; shift ;;
        --regctl-version)     REGCTL_VERSION="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "[失败] 未知参数: $1" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="$SCRIPT_DIR/bin"
mkdir -p "$BIN_DIR"

# ---------------- 镜像清单 ----------------
# 格式：<标记>|候选源1|候选源2|...|目标
#   标记：用于 --only 过滤（tei / infinity 等）
#   候选源：按顺序尝试，前一个失败（不存在/网络失败）自动回退下一个
#   目标：固定写 <name>:<tag> 部分，运行时拼接 <registry>/<namespace>/<prefix>/
# 回退源示例：infinity 上游 docker.io 直连失败时回退华为云 ddn-k8s 同步仓
TARGETS="
tei|ghcr.io/huggingface/text-embeddings-inference:cpu-1.8|text-embeddings-inference:cpu-1.8
infinity|docker.io/michaelf34/infinity:latest|swr.cn-north-4.myhuaweicloud.com/ddn-k8s/docker.io/michaelf34/infinity:latest|infinity:latest
"

# ---------------- 参数校验 ----------------
if [ -z "$NAMESPACE" ]; then
    echo "[失败] 缺少 --namespace（目标仓库命名空间，如阿里云 ACR 个人版命名空间）" >&2
    exit 1
fi

# ---------------- regctl 就绪检查 ----------------
find_regctl() {
    if command -v regctl >/dev/null 2>&1; then
        echo "regctl"
        return 0
    fi
    if [ -x "$BIN_DIR/regctl" ]; then
        echo "$BIN_DIR/regctl"
        return 0
    fi
    return 1
}

install_regctl() {
    local arch binary url
    case "$(uname -m)" in
        x86_64|amd64)  arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *)
            echo "[失败] 无法识别执行机架构: $(uname -m)" >&2
            return 1
            ;;
    esac
    binary="regctl-linux-$arch"
    url="https://github.com/regclient/regclient/releases/download/$REGCTL_VERSION/$binary"
    echo "[信息] 下载 regctl $REGCTL_VERSION ($arch): $url"
    if command -v curl >/dev/null 2>&1; then
        curl -fSL --connect-timeout 10 --retry 2 -o "$BIN_DIR/regctl" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q --timeout=20 --tries=3 -O "$BIN_DIR/regctl" "$url"
    else
        echo "[失败] 未找到 curl 或 wget" >&2
        return 1
    fi
    chmod +x "$BIN_DIR/regctl"
    echo "[成功] regctl 就绪: $BIN_DIR/regctl"
}

REGCTL="$(find_regctl)" || true
if [ -z "$REGCTL" ] && [ "$INSTALL_REGCTL" -eq 1 ]; then
    install_regctl
    REGCTL="$BIN_DIR/regctl"
fi
if [ -z "$REGCTL" ]; then
    echo "[失败] 未找到 regctl：请先安装（https://github.com/regclient/regclient），" >&2
    echo "       或加 --install-regctl 由本脚本自动下载" >&2
    exit 1
fi
echo "[信息] 使用 regctl: $REGCTL ($("$REGCTL" version 2>/dev/null | head -n 1 || echo '版本未知'))"

# ---------------- 目标仓库登录 ----------------
login_target() {
    if [ -n "$REG_USER" ] && [ -n "$REG_PASSWORD" ]; then
        echo "[信息] 登录目标仓库: $REGISTRY（凭据来自参数）"
        "$REGCTL" registry set --user "$REG_USER" --pass "$REG_PASSWORD" "$REGISTRY"
    else
        # 未传凭据时依赖 regctl 已保存的登录态（regctl registry login）或
        # docker config（regctl 默认读取 ~/.docker/config.json 凭据）
        if ! "$REGCTL" registry ls 2>/dev/null | grep -Fxq "$REGISTRY" \
            && ! grep -q "\"$REGISTRY\"" "${HOME}/.docker/config.json" 2>/dev/null; then
            echo "[失败] 目标仓库 $REGISTRY 未登录：" >&2
            echo "       regctl registry login $REGISTRY 或传 --user/--password" >&2
            return 1
        fi
        echo "[信息] 使用已有登录态访问 $REGISTRY"
    fi
}
login_target

# ---------------- --only 过滤 ----------------
case "$ONLY" in
    all) ;;
    *)   TARGETS=$(printf '%s\n' "$TARGETS" | grep -E "^[a-z0-9_-]+\|" | grep -E "^${ONLY}\|") ;;
esac
if [ -z "$TARGETS" ]; then
    echo "[失败] --only=$ONLY 未匹配到任何清单行" >&2
    exit 1
fi

# ---------------- 同步 ----------------
FAILED_LIST="$SCRIPT_DIR/.sync-failed.tmp"
: > "$FAILED_LIST"
SYNCED=0

# 目标 tag 已存在检查（regctl manifest head）
target_exists() {
    "$REGCTL" manifest head "$1" >/dev/null 2>&1
}

# 目标地址推导：<registry>/<namespace>/<prefix>/<name>:<tag>
build_target() {
    local name_tag="$1"
    if [ "$FLAT" -eq 1 ]; then
        echo "$REGISTRY/$NAMESPACE/$name_tag"
    else
        echo "$REGISTRY/$NAMESPACE/$PREFIX/$name_tag"
    fi
}

sync_one() {
    local dst="$1"; shift
    echo "[信息] 同步: $* -> $dst"
    if [ "$SKIP_EXISTING" -eq 1 ] && target_exists "$dst"; then
        echo "[跳过] 目标已存在: $dst"
        return 2
    fi
    # copy 时多候选源依次尝试，由外层循环控制回退
    if "$REGCTL" image copy "$@" "$dst"; then
        return 0
    fi
    return 1
}

for line in $TARGETS; do
    tag="$(printf '%s\n' "$line" | awk -F'|' '{print $1}')"
    name_tag="$(printf '%s\n' "$line" | awk -F'|' '{print $NF}')"
    # 候选源 = 除第 1 段（标记）与最后一段（目标）外的全部源
    sources=$(printf '%s\n' "$line" \
        | awk -F'|' '{for(i=2;i<NF;i++) printf "%s%s", $i, (i<NF-1?"|":"")}')
    dst="$(build_target "$name_tag")"
    done_ok=0
    src_tried=""
    IFS='|' read -r -a src_arr <<< "$sources"
    for src in "${src_arr[@]}"; do
        [ -z "$src" ] && continue
        src_tried="$src_tried $src"
        rc=0
        sync_one "$dst" "$src" || rc=$?
        if [ "$rc" -eq 0 ]; then
            done_ok=1
            break
        elif [ "$rc" -eq 2 ]; then
            done_ok=1
            break
        fi
    done
    if [ "$done_ok" -eq 1 ]; then
        SYNCED=$((SYNCED + 1))
        echo "[成功] 就绪: $dst"
    else
        echo "[失败] 全部源均失败:$src_tried -> $dst" >&2
        echo "$dst" "$src_tried" >> "$FAILED_LIST"
        if [ "$CONTINUE_ON_ERROR" -eq 0 ]; then
            rm -f "$FAILED_LIST"
            exit 1
        fi
    fi
done

# ---------------- 结果校验与统计 ----------------
if [ -s "$FAILED_LIST" ]; then
    echo "[失败] 以下镜像同步失败:" >&2
    sed 's/^/  - /' "$FAILED_LIST" >&2
    rm -f "$FAILED_LIST"
    exit 1
fi
rm -f "$FAILED_LIST"

echo ""
if [ "$FLAT" -eq 1 ]; then
    echo "[成功] 同步完成: $SYNCED 个镜像 -> $REGISTRY/$NAMESPACE/（--flat 两级路径）"
else
    echo "[成功] 同步完成: $SYNCED 个镜像 -> $REGISTRY/$NAMESPACE/$PREFIX/"
fi
echo "[提示] 目标机离线安装时先 docker login $REGISTRY 后 pull，"
echo "       或由有外网机从 $REGISTRY 拉回私有仓库（regctl image copy）。"
