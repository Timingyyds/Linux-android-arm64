#!/bin/bash
set -euo pipefail

# ==============================================================
#  Android 内核驱动 (lsdriver.ko) 多版本批量编译脚本 —— DDK 版
#  设计用于在 Ylarod/ddk 的 Docker 镜像内运行（/opt/ddk 布局），
#  也兼容本地已配置好的 /opt/ddk 环境。
#
#  与原始版本的差异（仅为可移植性与 CI 适配，构建参数未改动）：
#    1. DRIVER_SRC 不再写死为作者本机路径，默认取脚本同级的 lsdriver/
#    2. STRIP 可通过环境变量传入，非交互终端下不再阻塞等待 read
#    3. 目标列表由 TARGET_CLANG 表驱动，可用 TARGETS 或命令行参数筛选
# ==============================================================

# -------------------------- 核心配置 --------------------------
BUILD_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# DDK 镜像内的固定布局：/opt/ddk/clang/<clang-ver>/bin 与 /opt/ddk/kdir/<target>
CLANG_ROOT="${CLANG_ROOT:-/opt/ddk/clang}"
KERNELS_ROOT="${KERNELS_ROOT:-/opt/ddk/kdir}"

# 驱动源码目录：默认使用仓库内的 lsdriver/，可用环境变量覆盖
DRIVER_SRC="${DRIVER_SRC:-$BUILD_ROOT/lsdriver}"

# 剥离后无法加载的内核，强制保留符号
NO_STRIP_VERSIONS=("android16-6.12" "android15-6.6")

# 目标内核 -> 工具链版本（与 ghcr.io/ylarod/ddk:<target> 镜像内 CLANG_PATH 一致）
declare -A TARGET_CLANG=(
    ["android17-6.18"]="clang-r596125"
    ["android16-6.12"]="clang-r536225"
    ["android15-6.6"]="clang-r510928"
    ["android14-6.1"]="clang-r487747c"
    ["android14-5.15"]="clang-r487747c"
    ["android13-5.15"]="clang-r450784e"
    ["android13-5.10"]="clang-r450784e"
    ["android12-5.10"]="clang-r416183b"
)

# 默认构建顺序：新版本在前，方便先看到最新内核的结果
TARGET_ORDER=(
    "android17-6.18"
    "android16-6.12"
    "android15-6.6"
    "android14-6.1"
    "android14-5.15"
    "android13-5.15"
    "android13-5.10"
    "android12-5.10"
)

# -------------------------- 颜色定义 --------------------------
GREEN='\e[32m'
RED='\e[31m'
YELLOW='\e[33m'
BLUE='\e[34m'
NC='\e[0m'

# -------------------------- 全局变量 --------------------------
declare -a BUILD_RESULTS=()
STRIP_CHOICE="n"

# 未显式指定时为空，表示构建 TARGET_ORDER 全部条目
TARGETS="${TARGETS:-}"
if [[ $# -gt 0 ]]; then
    TARGETS="$*"
fi

# -------------------------- 日志函数 --------------------------
log_info()  { echo -e "${GREEN}$*${NC}"; }
log_warn()  { echo -e "${YELLOW}$*${NC}"; }
log_error() { echo -e "${RED}$*${NC}"; }
log_title() { echo -e "${BLUE}====================================================${NC}"; }

# -------------------------- 目标筛选 --------------------------
should_build() {
    local target="$1"
    local item

    [[ -z "$TARGETS" ]] && return 0

    for item in $TARGETS; do
        [[ "$target" == "$item" ]] && return 0
    done

    return 1
}

# -------------------------- 清理编译缓存（不会删脚本和 .ko） --------------------------
clean_driver_build() {
    if [[ ! -d "$DRIVER_SRC" ]]; then
        log_error "driver source directory not found: $DRIVER_SRC"
        return 1
    fi

    find "$DRIVER_SRC" -type f \( \
        -name '*.o' -o \
        -name '*.o.d' -o \
        -name '*.mod' -o \
        -name '*.mod.c' -o \
        -name '*.order' -o \
        -name '*.symvers' -o \
        -name '*.cmd' -o \
        -name '*.usyms' \
    \) -delete

    find "$DRIVER_SRC" -type d -name '.tmp_versions' -prune -exec rm -rf -- {} +
}

cleanup_driver_build_on_exit() {
    local status=$?

    trap - EXIT
    clean_driver_build || true
    exit "$status"
}

# -------------------------- 剥离选项 --------------------------
resolve_strip_choice() {
    if [[ -n "${STRIP:-}" ]]; then
        STRIP_CHOICE="$STRIP"
    elif [[ -t 0 ]]; then
        local input=""
        log_warn "是否剥离符号？(y=剥离/减小体积，n=保留/调试用)"
        read -rp "请输入 (y/n，默认 n): " input || input=""
        STRIP_CHOICE="$input"
    else
        log_warn "非交互环境且未设置 STRIP，默认保留符号"
        STRIP_CHOICE="n"
    fi

    [[ "$STRIP_CHOICE" =~ ^[Yy]$ ]] && STRIP_CHOICE="y" || STRIP_CHOICE="n"
}

# -------------------------- 处理编译产物 --------------------------
handle_output() {
    local version="$1"
    local source_ko="$DRIVER_SRC/lsdriver.ko"
    local target_ko="$DRIVER_SRC/${version}lsdriver.ko"
    if [[ ! -f "$source_ko" ]]; then
        log_error "❌ $version 编译失败（未生成 .ko 文件）"
        BUILD_RESULTS+=("$version: ❌ 编译失败")
        return 1
    fi

    local force_no_strip=false
    local v
    for v in "${NO_STRIP_VERSIONS[@]}"; do
        [[ "$version" == "$v" ]] && force_no_strip=true && break
    done

    if [[ "$force_no_strip" == "true" ]]; then
        log_warn "⚠️ $version 强制保留符号（剥离后无法加载）"
        cp "$source_ko" "$target_ko"
    elif [[ "$STRIP_CHOICE" == "y" ]]; then
        if command -v llvm-strip &>/dev/null; then
            log_info "🔧 剥离 $version 符号..."
            llvm-strip --strip-debug -o "$target_ko" "$source_ko"
        else
            log_warn "⚠️ 未找到 llvm-strip，直接复制"
            cp "$source_ko" "$target_ko"
        fi
    else
        cp "$source_ko" "$target_ko"
    fi

    BUILD_RESULTS+=("$version: ✅ 编译成功")
    log_info "✅ 生成产物：$target_ko"
}

# -------------------------- 核心编译函数 --------------------------
build_kernel() {
    local version="$1"
    local clang_path="$2"
    local cross_compile="$3"

    local kernel_dir="$KERNELS_ROOT/$version"
    log_title
    log_warn "开始编译：$version"

    if [[ ! -d "$kernel_dir" ]]; then
        log_error "❌ 内核目录不存在：$kernel_dir"
        BUILD_RESULTS+=("$version: ❌ 目录不存在")
        return 1
    fi

    if [[ ! -x "$clang_path/clang" ]]; then
        log_error "❌ 工具链不存在：$clang_path/clang"
        BUILD_RESULTS+=("$version: ❌ 工具链缺失")
        return 1
    fi

    clean_driver_build

    # 临时禁用 BTF（BTF 生成需要 pahole，外部模块构建中直接关掉）
    if [[ -f "$kernel_dir/.config" ]]; then
        sed -i 's/CONFIG_DEBUG_INFO_BTF=y/CONFIG_DEBUG_INFO_BTF=n/g' "$kernel_dir/.config"
    fi

    log_info "🚀 执行编译命令..."
    export PATH="$clang_path:$PATH"
    make -C "$kernel_dir" \
        M="$DRIVER_SRC" \
        ARCH=arm64 \
        CROSS_COMPILE="$cross_compile" \
        LLVM=1 \
        LLVM_IAS=1 \
        PATH="$PATH" \
        CONFIG_DEBUG_INFO_BTF=n \
        modules -j"$(nproc)"

    local output_status=0
    handle_output "$version" || output_status=$?
    ls -l "$DRIVER_SRC/lsdriver.ko" 2>/dev/null || true
    clean_driver_build
    return "$output_status"
}

# -------------------------- 主函数 --------------------------
main() {
    trap cleanup_driver_build_on_exit EXIT

    log_info "驱动源码：$DRIVER_SRC"
    log_info "工具链根目录：$CLANG_ROOT"
    log_info "内核根目录：$KERNELS_ROOT"
    log_info "构建目标：${TARGETS:-全部}"

    resolve_strip_choice
    readonly STRIP_CHOICE
    log_info "符号处理：$([[ "$STRIP_CHOICE" == "y" ]] && echo 剥离 || echo 保留)"

    local version
    for version in "${TARGET_ORDER[@]}"; do
        should_build "$version" || continue

        local clang_ver="${TARGET_CLANG[$version]:-}"
        if [[ -z "$clang_ver" ]]; then
            log_error "❌ 未维护目标：$version"
            BUILD_RESULTS+=("$version: ❌ 未维护目标")
            continue
        fi

        build_kernel "$version" "$CLANG_ROOT/$clang_ver/bin" "aarch64-linux-gnu-" || true
    done

    log_title
    echo -e "\n${BLUE}📊 编译结果汇总:${NC}"
    echo "----------------------------------------------------"
    local result
    for result in "${BUILD_RESULTS[@]:-}"; do
        echo -e "  $result"
    done
    echo "----------------------------------------------------"

    echo -e "\n${BLUE}📦 生成的产物列表:${NC}"
    ls -lh "$DRIVER_SRC"/*lsdriver.ko 2>/dev/null || log_error "❌ 未找到任何 .ko 产物"

    log_title
    local failed=0
    for result in "${BUILD_RESULTS[@]:-}"; do
        [[ "$result" == *"✅"* ]] || failed=1
    done

    if [[ $failed -ne 0 ]]; then
        log_error "存在编译失败的目标"
        return 1
    fi

    log_info "🎉 批量编译脚本执行完成！"
    return 0
}

main "$@"
