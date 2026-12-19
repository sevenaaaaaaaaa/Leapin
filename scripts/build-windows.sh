#!/bin/bash
# 交叉编译并打包 Leapin Windows 版（amd64，可选 arm64）。
#
#   ./scripts/build-windows.sh            # 默认构建 amd64 -> dist/Leapin-<ver>-Windows-x64.zip
#   ./scripts/build-windows.sh arm64      # 构建 arm64 -> dist/Leapin-<ver>-Windows-arm64.zip
#   ./scripts/build-windows.sh all        # 同时构建 amd64 与 arm64
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

ARCH_ARG="${1:-amd64}"

command -v go >/dev/null 2>&1 || { echo "错误: 未找到 go（需要 Go 1.23+）" >&2; exit 1; }

if [[ -n "${LEAPIN_VERSION:-}" ]]; then
    VERSION="${LEAPIN_VERSION}"
elif [[ -x /usr/libexec/PlistBuddy && -f scripts/Info.plist ]]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' scripts/Info.plist)"
else
    VERSION="$(sed -n '/CFBundleShortVersionString/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' scripts/Info.plist | head -1)"
fi
VERSION="${VERSION:-1.0.0}"

mkdir -p dist

build_arch() {
    local goarch="$1"
    local label="$2"
    local stage="dist/Leapin-Windows-${label}"

    echo "==> Building Leapin ${VERSION} for windows/${goarch}"
    rm -rf "${stage}"
    mkdir -p "${stage}"

    local ldflags_gui="-s -w -H=windowsgui -X leapin.dev/windows/internal/core.Version=${VERSION}"
    local ldflags_cli="-s -w -X leapin.dev/windows/internal/core.Version=${VERSION}"

    (
        cd "${ROOT}/Windows"
        CGO_ENABLED=0 GOOS=windows GOARCH="${goarch}" \
            go build -trimpath -ldflags "${ldflags_gui}" -o "${ROOT}/${stage}/Leapin.exe" ./cmd/leapin-win
        CGO_ENABLED=0 GOOS=windows GOARCH="${goarch}" \
            go build -trimpath -ldflags "${ldflags_cli}" -o "${ROOT}/${stage}/leapin-cli.exe" ./cmd/leapin
    )

    cat > "${stage}/README-Windows.txt" <<TXT
Leapin ${VERSION} (Windows ${label})
One leap. No detour.

快速开始：
  1. 双击运行 Leapin.exe：启动本地代理引擎、系统托盘图标并打开桌面主窗口。
  2. 点击右上角「开启系统代理」即可通过 127.0.0.1:7890 接管 Windows 系统代理。
  3. 命令行工具：在终端运行 leapin-cli.exe --help（支持 run / rules / adblock / dns / import / export / proxy / device）。
  4. 数据与配置目录：%APPDATA%\Leapin（可通过环境变量 LEAPIN_PROFILE_ROOT 覆盖）。
  5. 退出 Leapin 时会自动关闭由 Leapin 开启的系统代理，不会残留断网设置。
TXT

    local out_zip="${ROOT}/dist/Leapin-${VERSION}-Windows-${label}.zip"
    rm -f "${out_zip}"
    if command -v zip >/dev/null 2>&1; then
        (cd "${ROOT}/dist" && zip -qr "${out_zip}" "Leapin-Windows-${label}")
    else
        python3 -c "import shutil; shutil.make_archive('${out_zip%.zip}', 'zip', '${ROOT}/dist', 'Leapin-Windows-${label}')"
    fi

    # Build standalone Windows Setup.exe installer embedding Leapin.exe + leapin-cli.exe
    local payload_zip="${ROOT}/Windows/cmd/leapin-setup/payload.zip"
    local out_setup="${ROOT}/dist/Leapin-${VERSION}-Windows-${label}-Setup.exe"
    rm -f "${payload_zip}" "${out_setup}"
    if command -v zip >/dev/null 2>&1; then
        (cd "${ROOT}/${stage}" && zip -q "${payload_zip}" Leapin.exe leapin-cli.exe README-Windows.txt)
    else
        python3 -c "import zipfile, os; z=zipfile.ZipFile('${payload_zip}','w',zipfile.ZIP_DEFLATED); [z.write(os.path.join('${ROOT}/${stage}',f),f) for f in ('Leapin.exe','leapin-cli.exe','README-Windows.txt')]; z.close()"
    fi
    (
        cd "${ROOT}/Windows"
        CGO_ENABLED=0 GOOS=windows GOARCH="${goarch}" \
            go build -tags embed_payload -trimpath -ldflags "${ldflags_gui}" -o "${out_setup}" ./cmd/leapin-setup
    )
    rm -f "${payload_zip}"

    ls -lh "${out_setup}" "${out_zip}"
}

case "${ARCH_ARG}" in
    amd64|x64)
        build_arch amd64 x64
        ;;
    arm64)
        build_arch arm64 arm64
        ;;
    all)
        build_arch amd64 x64
        build_arch arm64 arm64
        ;;
    *)
        echo "用法: $0 [amd64|arm64|all]" >&2
        exit 2
        ;;
esac
