#!/bin/sh
# Verified single-command installer for handz (`hz`).
# POSIX /bin/sh, fail-closed SHA-256 verification against SHA256SUMS.txt, atomic install.
set -eu

REPO="${HANDZ_REPO:-N0xMare/handz}"
VERSION="${HANDZ_VERSION:-}"
FLAVOR="${HANDZ_FLAVOR:-static}"
INSTALL_DIR="${HANDZ_INSTALL_DIR:-}"
BASE_URL="${HANDZ_BASE_URL:-}"
GITHUB_URL="${HANDZ_GITHUB_URL:-https://github.com}"

usage() {
  cat <<'EOF'
Usage: install.sh [OPTIONS]

Download, verify (SHA256SUMS.txt), and atomically install `hz` (handz).

Options:
  --version TAG   Install a specific release tag (e.g. v0.0.4 or 0.0.4)
  --static        Linux: install static binary (default)
  --gnu           Linux: install dynamic glibc binary (for --engine-plugin dlopen)
  --dir PATH      Install directory (default: ~/.local/bin)
  -h, --help      Show this help message

Environment variables:
  HANDZ_VERSION      Same as --version
  HANDZ_FLAVOR       static (default) or gnu (Linux only)
  HANDZ_INSTALL_DIR  Same as --dir
  HANDZ_REPO         GitHub owner/repo (default: N0xMare/handz)
  HANDZ_BASE_URL     Direct base URL serving <tarball> and SHA256SUMS.txt
  HANDZ_OS           Override detected OS (macos/darwin or linux)
  HANDZ_ARCH         Override detected architecture (arm64/aarch64 or x86_64)

Examples:
  curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh
  curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh -s -- --gnu
  curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh -s -- --version v0.0.4 --dir /usr/local/bin
EOF
}

die() { printf 'install.sh: error: %s\n' "$1" >&2; exit 1; }
die_usage() { printf 'install.sh: error: %s\nRun with --help for usage.\n' "$1" >&2; exit 2; }

strip_slashes() {
  p="$1"
  while [ "${p}" != "/" ] && [ "${p%/}" != "${p}" ]; do p="${p%/}"; done
  printf '%s' "${p}"
}

validate_version() {
  case "$1" in
    ""|"latest"|"."|".."|-*|*[!A-Za-z0-9._+-]*|*..*) return 1 ;;
  esac
}

extract_expected_sha256() {
  rc=0
  found_hash="$(LC_ALL=C awk -v t="$2" '
    { sub(/\r$/, ""); if ($0 == "" || $0 ~ /^#/) next; if (NF < 2) next }
    { f = $2; sub(/^\*/, "", f); sub(/^\.\//, "", f) }
    f == t { h = tolower($1); n++ }
    END { if (n == 0) exit 3; if (n > 1) exit 4; print h }
  ' "$1")" || rc=$?
  case "${rc}" in
    0) ;;
    3) die "checksum for $2 not found in SHA256SUMS.txt" ;;
    4) die "multiple checksum entries for $2 in SHA256SUMS.txt" ;;
    *) die "failed to parse SHA256SUMS.txt" ;;
  esac
  case "${found_hash}" in
    *[!0123456789abcdef]*) die "malformed SHA-256 checksum for $2 in SHA256SUMS.txt" ;;
  esac
  [ "${#found_hash}" -eq 64 ] || die "malformed SHA-256 checksum for $2 in SHA256SUMS.txt"
  printf '%s\n' "${found_hash}"
}

compute_sha256() {
  if [ "${SHA_TOOL}" = "sha256sum" ]; then
    out="$(sha256sum -- "$1")" || die "sha256sum failed on $1"
  else
    out="$(shasum -a 256 -- "$1")" || die "shasum failed on $1"
  fi
  printf '%s\n' "${out}" | LC_ALL=C awk '{print tolower($1)}'
}

download_file() {
  if [ "${HTTP_CLIENT}" = "curl" ]; then
    curl -fsSL --connect-timeout 15 --max-time 120 --retry 2 -o "$2" "$1" || die "failed to download $1"
  else
    wget -q --timeout=30 --tries=3 -O "$2" "$1" || die "failed to download $1"
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --version)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die_usage "--version requires a non-empty value"
      VERSION="$2"; shift 2 ;;
    --version=*)
      VERSION="${1#*=}"
      [ -n "${VERSION}" ] || die_usage "--version requires a non-empty value"
      shift ;;
    --static) FLAVOR="static"; shift ;;
    --gnu) FLAVOR="gnu"; shift ;;
    --dir)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die_usage "--dir requires a non-empty path"
      INSTALL_DIR="$2"; shift 2 ;;
    --dir=*)
      INSTALL_DIR="${1#*=}"
      [ -n "${INSTALL_DIR}" ] || die_usage "--dir requires a non-empty path"
      shift ;;
    --)
      shift
      [ "$#" -eq 0 ] || die_usage "unexpected positional argument: $1" ;;
    -*) die_usage "unknown option: $1" ;;
    *) die_usage "unexpected positional argument: $1" ;;
  esac
done

case "${FLAVOR}" in
  static|gnu) ;;
  *) die_usage "invalid flavor '${FLAVOR}' (expected 'static' or 'gnu')" ;;
esac

case "${REPO}" in
  ""|/*|*/|*/*/*|*[!A-Za-z0-9._/-]*|*..*) die_usage "invalid HANDZ_REPO '${REPO}' (expected owner/repo)" ;;
  */*) ;;
  *) die_usage "invalid HANDZ_REPO '${REPO}' (expected owner/repo)" ;;
esac

if [ -z "${INSTALL_DIR}" ]; then
  [ -n "${HOME:-}" ] || die_usage "HOME is unset; specify an install directory with --dir PATH"
  INSTALL_DIR="${HOME}/.local/bin"
fi
INSTALL_DIR="$(strip_slashes "${INSTALL_DIR}")"
[ -n "${INSTALL_DIR}" ] || die_usage "install directory must not be empty"

host_os="$(uname -s)"
host_arch="$(uname -m)"
raw_os="${HANDZ_OS:-${host_os}}"
raw_arch="${HANDZ_ARCH:-${host_arch}}"

normalize_os() {
  case "$1" in
    Darwin|darwin|macos|macOS) printf 'macos' ;;
    Linux|linux) printf 'linux' ;;
    *) return 1 ;;
  esac
}
normalize_arch() {
  case "$1:$2" in
    macos:arm64|macos:aarch64) printf 'arm64' ;;
    macos:x86_64|macos:amd64) printf 'x86_64' ;;
    linux:x86_64|linux:amd64) printf 'x86_64' ;;
    linux:aarch64|linux:arm64) printf 'aarch64' ;;
    *) return 1 ;;
  esac
}

os="$(normalize_os "${raw_os}")" || die "unsupported OS '${raw_os}' (supported: macOS, Linux)"
arch="$(normalize_arch "${os}" "${raw_arch}")" || die "unsupported architecture '${raw_arch}' for ${os}"

is_native=0
if cur_os="$(normalize_os "${host_os}" 2>/dev/null)" && cur_arch="$(normalize_arch "${cur_os}" "${host_arch}" 2>/dev/null)"; then
  [ "${os}" = "${cur_os}" ] && [ "${arch}" = "${cur_arch}" ] && is_native=1
fi

if [ "${os}" = "macos" ]; then
  if [ "${FLAVOR}" = "gnu" ]; then
    printf 'install.sh: note: --gnu is Linux-only; using standard macOS build\n' >&2
  fi
  suffix="macos-${arch}"
else
  suffix="linux-${arch}-${FLAVOR}"
fi

if command -v curl >/dev/null 2>&1; then
  HTTP_CLIENT="curl"
elif command -v wget >/dev/null 2>&1; then
  HTTP_CLIENT="wget"
else
  die "curl or wget is required to download handz"
fi

if command -v sha256sum >/dev/null 2>&1; then
  SHA_TOOL="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA_TOOL="shasum"
else
  die "sha256sum or shasum is required for SHA-256 verification"
fi

GITHUB_URL="$(strip_slashes "${GITHUB_URL}")"
if [ -n "${VERSION}" ]; then
  case "${VERSION}" in
    [0-9]*) VERSION="v${VERSION}" ;;
  esac
  validate_version "${VERSION}" || die_usage "invalid version '${VERSION}'"
else
  [ -z "${BASE_URL}" ] || die_usage "--version (or HANDZ_VERSION) is required when HANDZ_BASE_URL is set"
  latest_url="${GITHUB_URL}/${REPO}/releases/latest"
  if [ "${HTTP_CLIENT}" = "curl" ]; then
    effective_url="$(curl -fsSLI --connect-timeout 15 --max-time 30 -o /dev/null -w '%{url_effective}' "${latest_url}")" || \
      die "failed to resolve latest release from ${latest_url}"
  else
    wget_out="$(wget --spider --timeout=30 -S "${latest_url}" 2>&1)" || \
      die "failed to resolve latest release from ${latest_url}"
    effective_url="$(printf '%s\n' "${wget_out}" | LC_ALL=C awk '{sub(/\r$/,"")} tolower($1)=="location:"{u=$2} END{print u}')"
  fi
  effective_url="$(strip_slashes "${effective_url%%\?*}")"
  effective_url="${effective_url%%#*}"
  case "${effective_url}" in
    */releases/tag/*) VERSION="${effective_url##*/releases/tag/}" ;;
    *) die "could not determine latest release tag from ${latest_url} (got: ${effective_url})" ;;
  esac
  validate_version "${VERSION}" || die "resolved invalid release tag '${VERSION}' from ${latest_url}"
fi

if [ -n "${BASE_URL}" ]; then
  download_base="$(strip_slashes "${BASE_URL}")"
else
  download_base="${GITHUB_URL}/${REPO}/releases/download/${VERSION}"
fi

pkg="handz-${VERSION}-${suffix}"
tarball="${pkg}.tar.gz"

tmpdir=""
tmp_install=""
cleanup() {
  [ -n "${tmp_install}" ] && rm -f -- "${tmp_install}"
  [ -n "${tmpdir}" ] && rm -rf -- "${tmpdir}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

tmp_root="$(strip_slashes "${TMPDIR:-/tmp}")"
case "${tmp_root}" in
  -*) tmp_root="./${tmp_root}" ;;
esac
tmpdir="$(mktemp -d "${tmp_root}/handz-install.XXXXXX")"

tarball_path="${tmpdir}/${tarball}"
sums_path="${tmpdir}/SHA256SUMS.txt"

download_file "${download_base}/${tarball}" "${tarball_path}"
download_file "${download_base}/SHA256SUMS.txt" "${sums_path}"

expected_sha="$(extract_expected_sha256 "${sums_path}" "${tarball}")"
actual_sha="$(compute_sha256 "${tarball_path}")"
if [ "${expected_sha}" != "${actual_sha}" ]; then
  die "SHA-256 checksum mismatch for ${tarball} (expected ${expected_sha}, got ${actual_sha})"
fi

tar -xzf "${tarball_path}" -C "${tmpdir}" || die "failed to extract ${tarball}"

extracted_dir="${tmpdir}/${pkg}"
extracted_bin="${extracted_dir}/hz"
if [ ! -d "${extracted_dir}" ] || [ -L "${extracted_dir}" ]; then
  die "archive ${tarball} did not contain expected directory ${pkg}"
fi
if [ ! -f "${extracted_bin}" ] || [ -L "${extracted_bin}" ]; then
  die "archive ${tarball} did not contain expected regular file ${pkg}/hz"
fi

installed_bin="${INSTALL_DIR}/hz"
if [ -d "${installed_bin}" ]; then
  die "destination ${installed_bin} is an existing directory"
fi

mkdir -p -- "${INSTALL_DIR}"
case "${INSTALL_DIR}" in
  -*) tmp_install_tpl="./${INSTALL_DIR}/.hz.tmp.XXXXXX" ;;
  *) tmp_install_tpl="${INSTALL_DIR}/.hz.tmp.XXXXXX" ;;
esac
tmp_install="$(mktemp "${tmp_install_tpl}")"
cp -- "${extracted_bin}" "${tmp_install}"
chmod -- 755 "${tmp_install}"

ver_out=""
if [ "${is_native}" -eq 1 ]; then
  ver_out="$("${tmp_install}" --version 2>/dev/null)" || \
    die "downloaded binary failed to execute (--version); existing installation left untouched"
  [ -n "${ver_out}" ] || die "downloaded binary returned empty --version output; existing installation left untouched"
fi

mv -f -- "${tmp_install}" "${installed_bin}"
tmp_install=""

printf 'Installed %s (%s)\n' "${installed_bin}" "${ver_out:-${VERSION}}"
case ":${PATH:-}:" in
  *":${INSTALL_DIR}:"*) ;;
  *) printf 'Add to PATH: export PATH="%s:%s"\n' "${INSTALL_DIR}" "\$PATH" ;;
esac
