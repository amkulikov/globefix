#!/bin/zsh
set -euo pipefail

REPO_URL="${GLOBEFIX_REPO:-https://github.com/amkulikov/globefix.git}"

if [[ "$(uname -m)" != "arm64" ]]; then
    echo "Error: globefix requires Apple Silicon (arm64)." >&2
    exit 1
fi

os_version=$(sw_vers -productVersion)
if [[ "${os_version%%.*}" -lt 13 ]]; then
    echo "Error: globefix requires macOS 13 or later." >&2
    exit 1
fi

ensure_clt() {
    if xcode-select -p >/dev/null 2>&1 && swift --version >/dev/null 2>&1; then
        return 0
    fi

    echo "Xcode Command Line Tools are not installed."
    echo "Opening Apple installer — click 'Install' in the dialog (press Ctrl+C to cancel)..."
    if ! xcode-select --install; then
        echo "Error: could not open the installer. Check xcode-select and install Swift 6 or later." >&2
        return 1
    fi

    echo "Waiting for Command Line Tools installation to finish..."
    local deadline=$((SECONDS + 1800))
    until xcode-select -p >/dev/null 2>&1 && swift --version >/dev/null 2>&1; do
        if (( SECONDS >= deadline )); then
            echo "Error: timed out after 30 minutes. Finish installing the tools and retry." >&2
            return 1
        fi
        sleep 3
    done
    echo "Command Line Tools ready."
}

ensure_clt

swift_version=$(swift --version)
version_pattern='Swift version ([0-9]+)\.'
if [[ ! "$swift_version" =~ $version_pattern ]] || (( match[1] < 6 )); then
    echo "Error: building globefix requires Swift 6.0 or later. Update Command Line Tools or select a newer toolchain." >&2
    echo "$swift_version" >&2
    exit 1
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

echo "Cloning $REPO_URL..."
git clone --depth 1 "$REPO_URL" "$tmp_dir/globefix"

echo "Building release binary..."
cd "$tmp_dir/globefix"
swift build -c release

echo "Installing LaunchAgent..."
.build/release/globefix install "$@"
