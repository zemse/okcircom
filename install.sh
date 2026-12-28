#!/bin/sh
# Installs okcircom from its GitHub releases, or updates it: run it again to get the latest release.
#   curl -fsSL https://raw.githubusercontent.com/zemse/okcircom/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/zemse/okcircom/main/install.sh | sh -s -- --version 0.1.0
# OKCIRCOM_INSTALL_DIR: where the binary goes (default ~/.local/bin).
# OKCIRCOM_RELEASES_URL: where releases are downloaded from (default this repository's).
set -eu

releases=${OKCIRCOM_RELEASES_URL:-https://github.com/zemse/okcircom/releases}

fail() {
    echo "install.sh: $*" >&2
    exit 1
}

usage() {
    echo "usage: install.sh [--version X.Y.Z] [--force]"
    echo "  --version X.Y.Z  install this release instead of the latest"
    echo "  --force          install even when that version is already there"
}

target() {
    os=$(uname -s)
    arch=$(uname -m)
    # A shell under Rosetta reports x86_64 on Apple silicon.
    if [ "$os" = Darwin ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" = 1 ]; then arch=arm64; fi
    case $arch in
        arm64 | aarch64) arch=aarch64 ;;
        x86_64 | amd64) arch=x86_64 ;;
        *) fail "no release for $arch, build from source: https://github.com/zemse/okcircom" ;;
    esac
    case $os in
        Darwin) echo "$arch-macos" ;;
        Linux) echo "$arch-linux" ;;
        *) fail "no release for $os, build from source: https://github.com/zemse/okcircom" ;;
    esac
}

# The version in the URL that releases/latest redirects to, which needs no API call.
latest() {
    url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$releases/latest") || fail "cannot reach $releases/latest"
    case $url in
        */tag/v*) echo "${url##*/tag/v}" ;;
        *) fail "no release found at $releases" ;;
    esac
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | cut -d ' ' -f 1
    else
        fail "needs sha256sum or shasum"
    fi
}

# In a function, so a download of this script that is cut short runs nothing.
main() {
    version=
    force=false
    while [ $# -gt 0 ]; do
        case $1 in
            --version)
                [ $# -ge 2 ] || fail "--version needs a value"
                version=${2#v}
                shift
                ;;
            --force) force=true ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                usage >&2
                fail "unknown argument $1"
                ;;
        esac
        shift
    done

    command -v curl >/dev/null 2>&1 || fail "needs curl"
    if [ -n "${OKCIRCOM_INSTALL_DIR:-}" ]; then
        dir=$OKCIRCOM_INSTALL_DIR
    else
        [ -n "${HOME:-}" ] || fail "HOME is not set, set OKCIRCOM_INSTALL_DIR"
        dir=$HOME/.local/bin
    fi
    name=okcircom-$(target)
    if [ "$(uname -s)" = Darwin ] && [ "$(sw_vers -productVersion | cut -d . -f 1)" -lt 15 ]; then fail "needs macOS 15 or later"; fi
    [ -n "$version" ] || version=$(latest)

    current=
    if [ -x "$dir/okcircom" ]; then
        current=$("$dir/okcircom" --version 2>/dev/null | sed -n 's/.*(okcircom \(.*\)).*/\1/p') || current=
    fi
    if [ "$current" = "$version" ] && [ "$force" = false ]; then
        echo "okcircom $version is already installed at $dir/okcircom"
        exit 0
    fi

    mkdir -p "$dir"
    # Beside the destination, so the last step is a rename and a running okcircom keeps its file.
    tmp=$(mktemp -d "$dir/.okcircom-install.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM

    echo "downloading okcircom $version ($name)"
    curl -fsSL -o "$tmp/$name.tar.gz" "$releases/download/v$version/$name.tar.gz" || fail "cannot download $name.tar.gz of v$version"
    curl -fsSL -o "$tmp/SHA256SUMS" "$releases/download/v$version/SHA256SUMS" || fail "cannot download SHA256SUMS of v$version"
    expected=$(awk -v file="$name.tar.gz" '$2 == file { print $1 }' "$tmp/SHA256SUMS")
    [ -n "$expected" ] || fail "SHA256SUMS does not list $name.tar.gz"
    actual=$(sha256 "$tmp/$name.tar.gz")
    [ "$actual" = "$expected" ] || fail "$name.tar.gz has SHA-256 $actual, expected $expected"

    tar -xzf "$tmp/$name.tar.gz" -C "$tmp"
    "$tmp/$name/okcircom" --version >/dev/null || fail "the downloaded okcircom does not run on this machine"
    mv -f "$tmp/$name/okcircom" "$dir/okcircom"

    if [ -n "$current" ]; then
        echo "updated $dir/okcircom from $current to $version"
    else
        echo "installed okcircom $version to $dir/okcircom"
    fi
    found=$(command -v okcircom || true)
    if [ -z "$found" ]; then
        echo "$dir is not on your PATH, add it with: export PATH=\"$dir:\$PATH\""
    elif [ "$found" != "$dir/okcircom" ]; then
        echo "note: okcircom on your PATH is $found, not this one"
    fi
}

main "$@"
