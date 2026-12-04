#!/bin/sh
set -eu

REPO="${SIMPLEX_REPO:-mikeyobrien/simplex-agent}"
VERSION="${SIMPLEX_VERSION:-latest}"
INSTALL_DIR="${SIMPLEX_INSTALL_DIR:-$HOME/.local/bin}"
BIN_NAME="simplex-agent"

say() {
    printf '%s\n' "$*"
}

err() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

need_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        err "required command not found: $1"
    fi
}

detect_os() {
    case "$(uname -s)" in
        Darwin) printf 'darwin' ;;
        Linux) printf 'linux' ;;
        *) err "unsupported OS: $(uname -s) (supported: macOS, Linux)" ;;
    esac
}

detect_arch() {
    os="$1"
    arch="$(uname -m)"
    if [ "$os" = "darwin" ] && [ "$arch" = "x86_64" ]; then
        if [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || printf '0')" = "1" ]; then
            arch="arm64"
        fi
    fi
    case "$arch" in
        arm64|aarch64) printf 'arm64' ;;
        x86_64|amd64) printf 'amd64' ;;
        *) err "unsupported architecture: $arch (supported: arm64, amd64)" ;;
    esac
}

download() {
    url="$1"
    dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url" -o "$dest"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$dest" "$url"
    else
        err "either curl or wget is required"
    fi
}

sha256_file() {
    file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        err "either sha256sum or shasum is required to verify checksums"
    fi
}

main() {
    need_cmd tar
    os="$(detect_os)"
    arch="$(detect_arch "$os")"
    asset="${BIN_NAME}-${os}-${arch}.tar.gz"

    if [ -n "${SIMPLEX_DOWNLOAD_BASE_URL:-}" ]; then
        base_url="${SIMPLEX_DOWNLOAD_BASE_URL%/}"
    elif [ "$VERSION" = "latest" ]; then
        base_url="https://github.com/${REPO}/releases/latest/download"
    else
        case "$VERSION" in
            v*) tag="$VERSION" ;;
            *) tag="v${VERSION}" ;;
        esac
        base_url="https://github.com/${REPO}/releases/download/${tag}"
    fi

    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

    archive_path="${tmp_dir}/${asset}"
    sums_path="${tmp_dir}/SHA256SUMS.txt"

    say "Downloading ${asset} (${VERSION})..."
    download "${base_url}/${asset}" "$archive_path"
    download "${base_url}/SHA256SUMS.txt" "$sums_path"

    expected="$(awk -v name="$asset" '$2 == name || $2 == "*" name { print $1; exit }' "$sums_path")"
    if [ -z "$expected" ]; then
        err "checksum entry for ${asset} not found in SHA256SUMS.txt"
    fi
    actual="$(sha256_file "$archive_path")"
    if [ "$expected" != "$actual" ]; then
        err "checksum mismatch for ${asset} (expected ${expected}, got ${actual})"
    fi

    tar -xzf "$archive_path" -C "$tmp_dir"
    if [ ! -f "${tmp_dir}/${BIN_NAME}" ]; then
        err "archive did not contain ${BIN_NAME}"
    fi

    mkdir -p "$INSTALL_DIR"
    target="${INSTALL_DIR}/${BIN_NAME}"
    staged="${INSTALL_DIR}/.${BIN_NAME}.tmp.$$"
    cp "${tmp_dir}/${BIN_NAME}" "$staged"
    chmod 755 "$staged"
    mv -f "$staged" "$target"

    say "Installed ${BIN_NAME} to ${target}"

    case ":${PATH}:" in
        *":${INSTALL_DIR}:"*) ;;
        *)
            say ""
            say "Add ${INSTALL_DIR} to your PATH:"
            say "  export PATH=\"${INSTALL_DIR}:\$PATH\""
            ;;
    esac
}

main "$@"
