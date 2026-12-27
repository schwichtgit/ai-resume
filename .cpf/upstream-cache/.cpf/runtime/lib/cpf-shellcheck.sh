#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-shellcheck.sh -- run the shellcheck version pinned in the project's
# .tool-versions (asdf format: `shellcheck 0.11.0`).
#
# On first use, downloads the upstream release tarball for this OS/arch,
# verifies its sha256 against the table below, and caches the binary under
# ${CPF_TOOLS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cpf-dev-tools}. All
# arguments are passed through. `--print-path` prints the binary path
# instead of running it. Exits 1 when the project pins no shellcheck
# version (callers then fall back to an unpinned shellcheck, if any), or
# when the version is not X.Y.Z.
#
# The project root is CPF_PROJECT_ROOT, else $CLAUDE_PROJECT_DIR, else the
# git top level, else $PWD. Checksums (sha256 of each .tar.xz release
# asset) come from the table in sha256_for, then from the project's
# .cpf/shellcheck-checksums, one `<version> <os>.<arch> <sha256>` per
# line. A project pins a version cpf does not know by adding its
# checksums there; a version with no checksum is never installed.
set -euo pipefail

PROJECT_ROOT="${CPF_PROJECT_ROOT:-${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}}"
VERSION=""
if [[ -f "$PROJECT_ROOT/.tool-versions" ]]; then
    # The first version of the first line counts, as in asdf and mise.
    VERSION="$(awk '$1 == "shellcheck" { sub(/\r$/, ""); print $2; exit }' "$PROJECT_ROOT/.tool-versions")"
fi
if [[ -z "$VERSION" ]]; then
    echo "cpf-shellcheck: .tool-versions pins no shellcheck version" >&2
    exit 1
fi
# The version becomes part of a path and of a URL: digits and dots only, so
# a checkout can never point this at a file of its own.
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "cpf-shellcheck: .tool-versions: the shellcheck version is not of the form X.Y.Z" >&2
    exit 1
fi

sha256_for() {
    case "$1" in
        0.11.0/linux.x86_64) echo 8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 ;;
        0.11.0/linux.aarch64) echo 12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588 ;;
        0.11.0/darwin.x86_64) echo 3c89db4edcab7cf1c27bff178882e0f6f27f7afdf54e859fa041fca10febe4c6 ;;
        0.11.0/darwin.aarch64) echo 56affdd8de5527894dca6dc3d7e0a99a873b0f004d7aabc30ae407d3f48b0a79 ;;
        0.12.0/linux.x86_64) echo 28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754 ;;
        0.12.0/linux.aarch64) echo ce1d8583a588c1065afc6808ee2d80746d463228323281e625300b3c5df35491 ;;
        0.12.0/darwin.x86_64) echo 31b90f7479ff233e612e5a30b8120bd16194bc7453e9dfdbec40328ad791850a ;;
        0.12.0/darwin.aarch64) echo 4ea9ce683eb2a3350fb87940161b0c2c15e5d98dff3f410860401c9c9664c11a ;;
        *)
            local file="$PROJECT_ROOT/.cpf/shellcheck-checksums" sum=""
            if [[ -f "$file" ]]; then
                sum="$(awk -v k="$1" '$1 "/" $2 == k && length($3) == 64 && $3 ~ /^[0-9a-f]+$/ { print $3; exit }' "$file")"
            fi
            [[ -n "$sum" ]] || return 1
            echo "$sum"
            ;;
    esac
}

# A relative XDG_CACHE_HOME is invalid (and would name a checkout's files).
[[ "${XDG_CACHE_HOME:-}" == /* ]] || XDG_CACHE_HOME="$HOME/.cache"
CACHE_ROOT="${CPF_TOOLS_CACHE:-$XDG_CACHE_HOME/cpf-dev-tools}"
BIN_DIR="$CACHE_ROOT/shellcheck-v$VERSION"
BIN="$BIN_DIR/shellcheck"

file_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

install_shellcheck() {
    local os arch
    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=darwin ;;
        *)
            echo "shellcheck.sh: unsupported OS $(uname -s)" >&2
            exit 1
            ;;
    esac
    case "$(uname -m)" in
        x86_64 | amd64) arch=x86_64 ;;
        arm64 | aarch64) arch=aarch64 ;;
        *)
            echo "shellcheck.sh: unsupported arch $(uname -m)" >&2
            exit 1
            ;;
    esac

    local expected
    if ! expected="$(sha256_for "$VERSION/$os.$arch")"; then
        echo "shellcheck.sh: no checksum for $VERSION ($os.$arch);" \
            "add it to .cpf/shellcheck-checksums" >&2
        exit 1
    fi

    local asset="shellcheck-v${VERSION}.${os}.${arch}.tar.xz"
    local url="https://github.com/koalaman/shellcheck/releases/download/v${VERSION}/${asset}"
    local tmp
    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064  # expand $tmp now; it is local
    trap "rm -rf '$tmp'" EXIT

    echo "shellcheck.sh: installing $VERSION ($os.$arch)" >&2
    curl -fsSL --retry 3 -o "$tmp/$asset" "$url"
    local actual
    actual="$(file_sha256 "$tmp/$asset")"
    if [[ "$actual" != "$expected" ]]; then
        echo "shellcheck.sh: checksum mismatch for $asset" >&2
        echo "  expected $expected" >&2
        echo "  actual   $actual" >&2
        exit 1
    fi
    tar -xJf "$tmp/$asset" -C "$tmp"
    mkdir -p "$BIN_DIR"
    mv "$tmp/shellcheck-v${VERSION}/shellcheck" "$BIN.tmp.$$"
    chmod +x "$BIN.tmp.$$"
    mv "$BIN.tmp.$$" "$BIN"
    # Here, too: the exec below skips the trap.
    rm -rf "$tmp"
    trap - EXIT
}

[[ -x "$BIN" ]] || install_shellcheck

if [[ "${1:-}" == "--print-path" ]]; then
    echo "$BIN"
    exit 0
fi
exec "$BIN" "$@"
