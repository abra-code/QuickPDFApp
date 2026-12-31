#!/bin/bash
# ================================================
# Build qpdf + dependencies statically, on macOS or Linux.
#   macOS: arm64, x86_64, or universal (both, merged with lipo)
#   Linux: this machine's architecture (aarch64 or x86_64)
# zlib, libjpeg-turbo and OpenSSL are built from source and linked statically.
# Versions default to "auto" (latest stable via GitHub API).
# What differs between the systems lives in platform/darwin.sh and
# platform/linux.sh; this script calls only their plat_* functions.
#
# Two engines run the same build phases:
#   - replay (https://github.com/abra-code/replay): the phases become steps of
#     a generated playlist; replay runs independent steps concurrently (the
#     arm64 and x86_64 slices of each dependency, the four downloads) and, with
#     its cache, skips every step whose declared inputs and outputs are
#     unchanged since the last run. The default when an installed replay (2.2
#     or newer) is found.
#   - sequential: the phases one after another in this process. The default
#     when replay is not installed, or with --no-replay.
# Every playlist step re-invokes this script with an internal --task=<phase>,
# so both engines call the very same functions.
#
# qpdf is patched: patches/*.patch carry fixes QuickPDF needs that no qpdf
# release has yet, applied in name order to the extracted source. A patch that
# does not apply exactly, or whose change the qpdf version already contains,
# stops the build (see _qpdf_patch_failed).
# ================================================

SCRIPT_DIR="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$SCRIPT_DIR" || ! -f "$SCRIPT_DIR/platform/platform.sh" ]]; then
  echo "❌ platform/platform.sh not found beside this script"
  exit 1
fi
SCRIPT_PATH="$SCRIPT_DIR/$(/usr/bin/basename -- "${BASH_SOURCE[0]}")"
source "$SCRIPT_DIR/platform/platform.sh"

ZLIB_VERSION="auto"
JPEG_VERSION="auto"
OPENSSL_VERSION="auto"
QPDF_VERSION="auto"
NASM_VERSION="auto"
ARCH="$(plat_default_arch)"
QPDF_PATCHES=1              # --no-patches: build stock qpdf
PATCHES_DIR="$SCRIPT_DIR/patches"

# Engine: auto (replay when installed, else sequential), replay, sequential.
ENGINE="auto"
REPLAY_MIN_VERSION="2.2"   # the release that introduced the execution cache
REPLAY_DRY_RUN=0
REPLAY_SERIAL=0
REPLAY_VERBOSE=0
REPLAY_CACHE_REFRESH=0
REPLAY_CACHE=1              # --replay-no-cache: replay schedules, but skips nothing
REPLAY_MAX_TASKS=""         # --replay-jobs=N
REPLAY_BOOTSTRAP_METHOD=""  # --replay-bootstrap: how replay_bootstrap.sh obtains replay (implies --use-replay)

# Internal, set only on the command line of a playlist step.
TASK=""
TASK_SLICE=""
WORK_DIR=""
NASM_BIN=""

show_help() {
  cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --arch=ARCH                  Architecture: $(plat_arch_help)
  --zlib-version=VERSION       zlib version (default: auto-detect latest stable)
  --jpeg-version=VERSION       libjpeg-turbo version (default: auto-detect latest stable)
  --openssl-version=VERSION    OpenSSL version (default: auto-detect latest stable)
  --qpdf-version=VERSION       qpdf version (default: auto-detect latest stable)
  --nasm-version=VERSION       NASM version for x86_64 SIMD (default: auto-detect latest stable)
  --glibc-floor=VERSION        Linux only: newest glibc the binary may need (default: 2.41, Debian 13)
  --no-patches                 Build stock qpdf, without the fixes in patches/ (QuickPDF needs them:
                               without them scanned pages are not recompressed)
  --help                       Show this help message

Build engine (default: replay when replay $REPLAY_MIN_VERSION or newer is installed, else sequential):
  --use-replay                 Build through replay. macOS: if it is not installed, install it
                               into ./tools without administrator rights (replay_bootstrap.sh).
                               Linux: replay must be installed (build-linux.sh in a clone of
                               https://github.com/abra-code/replay) or named by REPLAY_BIN.
  --no-replay                  Build sequentially even when replay is installed
  --replay-dry-run             Print which steps would run (cache HIT/MISS) without building.
                               Each step is judged on the files there now, so a step after a
                               MISS (qpdf after an OpenSSL bump) can show HIT and still rebuild.
  --replay-serial              Run the steps one at a time, in order (readable logs)
  --replay-verbose             Show each step and its cache decision as it is scheduled
  --replay-no-cache            Use replay for scheduling only, without skipping unchanged steps
  --replay-cache-refresh       Re-run every step and rebuild the cache (after editing the playlist structure)
  --replay-jobs=N              Cap concurrently running steps (default: unbound)
  --replay-bootstrap=METHOD    How to obtain replay when it is not installed (implies --use-replay):
                               auto (default), pkg, source, path (path refuses to install)

Examples:
  $0
  $0 --qpdf-version=12.4.4
  $0 --replay-dry-run          # what would rebuild?
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --help)             show_help ;;
    --arch=*)           ARCH="${1#*=}" ;;
    --zlib-version=*)   ZLIB_VERSION="${1#*=}" ;;
    --jpeg-version=*)   JPEG_VERSION="${1#*=}" ;;
    --openssl-version=*) OPENSSL_VERSION="${1#*=}" ;;
    --qpdf-version=*)   QPDF_VERSION="${1#*=}" ;;
    --nasm-version=*)   NASM_VERSION="${1#*=}" ;;
    --glibc-floor=*)    plat_glibc_floor_option "${1#*=}" || exit 1 ;;
    --no-patches)       QPDF_PATCHES=0 ;;
    --use-replay)       ENGINE="replay" ;;
    --no-replay)        ENGINE="sequential" ;;
    --replay-dry-run)   REPLAY_DRY_RUN=1 ;;
    --replay-serial)    REPLAY_SERIAL=1 ;;
    --replay-verbose)   REPLAY_VERBOSE=1 ;;
    --replay-cache-refresh) REPLAY_CACHE_REFRESH=1 ;;
    --replay-no-cache)  REPLAY_CACHE=0 ;;
    --replay-jobs=*)    REPLAY_MAX_TASKS="${1#*=}" ;;
    --replay-bootstrap=*) REPLAY_BOOTSTRAP_METHOD="${1#*=}" ;;
    # Internal: one playlist step. Not advertised in --help.
    --task=*)           TASK="${1#*=}" ;;
    --slice=*)          TASK_SLICE="${1#*=}" ;;
    --work-dir=*)       WORK_DIR="${1#*=}" ;;
    --nasm-bin=*)       NASM_BIN="${1#*=}" ;;
    *)
      echo "Unknown option: $1"
      show_help
      ;;
  esac
  shift
done

fail() {
  echo "❌ $*"
  exit 1
}

plat_validate_arch "$ARCH" || exit 1

# A version goes into download URLs, folder names and, under replay, every
# step's command line; anything but a plain version is a mistake (a quoting
# slip once passed several options as one --qpdf-version value).
for _opt in "zlib:$ZLIB_VERSION" "jpeg:$JPEG_VERSION" "openssl:$OPENSSL_VERSION" \
            "qpdf:$QPDF_VERSION" "nasm:$NASM_VERSION"; do
  _value="${_opt#*:}"
  if [[ "$_value" != "auto" ]] && ! [[ "$_value" =~ ^[0-9][0-9A-Za-z.-]*$ ]]; then
    fail "--${_opt%%:*}-version must be auto or a version such as 1.2.3 (got \"$_value\")"
  fi
done
unset _opt _value

if [[ -n "$REPLAY_MAX_TASKS" ]] && ! [[ "$REPLAY_MAX_TASKS" =~ ^[0-9]+$ ]]; then
  fail "--replay-jobs must be a number (got \"$REPLAY_MAX_TASKS\")"
fi
# Asking how to obtain replay is asking for replay.
if [[ -n "$REPLAY_BOOTSTRAP_METHOD" ]]; then
  [[ "$ENGINE" == "sequential" ]] && fail "--no-replay cannot be combined with --replay-bootstrap"
  ENGINE="replay"
else
  REPLAY_BOOTSTRAP_METHOD="auto"
fi
case "$REPLAY_BOOTSTRAP_METHOD" in
  auto|pkg|source|path) ;;
  *) fail "--replay-bootstrap must be auto, pkg, source or path (got \"$REPLAY_BOOTSTRAP_METHOD\")" ;;
esac

# The architectures built and linked into the one binary: two for a macOS
# universal build, one everywhere else. Every dependency is built once per
# slice; with more than one, the per-slice libraries are merged afterwards.
SLICES="$(plat_target_archs "$ARCH")"
SLICE_COUNT=0
CMAKE_ARCHS=""
NEEDS_NASM=0
for _slice in $SLICES; do
  SLICE_COUNT=$((SLICE_COUNT + 1))
  CMAKE_ARCHS="${CMAKE_ARCHS:+$CMAKE_ARCHS;}$_slice"
  # libjpeg-turbo's x86_64 SIMD kernels are NASM sources.
  [[ "$_slice" == "x86_64" ]] && NEEDS_NASM=1
done
unset _slice
[[ $SLICE_COUNT -gt 0 ]] || fail "Internal error: no architectures to build for --arch=$ARCH"

# Everything lives under the folder the build was started from (a playlist step
# is handed it as --work-dir, since replay may start it anywhere).
if [[ -z "$WORK_DIR" ]]; then
  WORK_DIR="$(pwd)"
fi
case "$WORK_DIR" in
  /*) ;;
  *) fail "--work-dir must be an absolute path (got \"$WORK_DIR\")" ;;
esac
PREFIX="$WORK_DIR/qpdf-static-$ARCH"
DEPS_PREFIX="$PREFIX/deps"
SOURCES_DIR="$WORK_DIR/sources"

BUILD_JOBS="$(plat_cpu_count)"
if ! [[ "$BUILD_JOBS" =~ ^[0-9]+$ ]] || [[ "$BUILD_JOBS" -lt 1 ]]; then
  BUILD_JOBS=2
fi

# ===================== DOWNLOAD FUNCTION =====================
download() {
    local url=$1
    local output=$2
    echo "⬇️  Downloading: $(/usr/bin/basename -- "$output")"

    # Into a .part file, renamed when complete: a fetch killed part-way (replay
    # stopping a step, Ctrl-C) must not leave a file that passes the "already
    # downloaded" test of the next run and fails only at extraction.
    local _part="$output.part"
    local i
    local size
    local _status
    for i in {1..3}; do
        /usr/bin/curl -L --fail --silent --show-error -o "$_part" "$url"
        _status=$?
        if [[ $_status -eq 0 ]]; then
            /bin/mv -f "$_part" "$output"
            _status=$?
        fi
        if [[ $_status -eq 0 ]]; then
            size="$(plat_file_size "$output")"
            [[ "$size" =~ ^[0-9]+$ ]] || size=0
            echo "   ✓ Downloaded ($((size/1024)) KB)"
            return 0
        else
            echo "   ⚠️  Attempt $i failed. Retrying..."
            sleep 2
        fi
    done
    /bin/rm -f "$_part"
    echo "❌ Failed to download $url"
    return 1
}

# ===================== VERSION DETECTION =====================
# Two-strategy approach (same pattern as Python-Embedding):
#   1. Follow the /releases/latest redirect and parse the tag from the URL.
#   2. Fall back to the GitHub releases/tags JSON API.

_releases_latest_redirect() {
    # Returns the redirect URL from /releases/latest (empty on failure).
    /usr/bin/curl -s --head -w '%{redirect_url}' \
        "https://github.com/$1/releases/latest" 2>/dev/null || echo ""
}

_releases_latest_api_tag() {
    # Returns raw tag_name from the GitHub releases/latest JSON API (empty on failure).
    local json
    json=$(/usr/bin/curl -s --fail --max-time 10 \
        "https://api.github.com/repos/$1/releases/latest" 2>/dev/null || echo "")
    if [[ "$json" =~ \"tag_name\":\ *\"([^\"]+)\" ]]; then
        echo "${BASH_REMATCH[1]}"
    fi
}

_tags_api_latest() {
    # Returns the first tag_name matching <pattern> from /tags API (for repos without Releases).
    local repo="$1" pattern="$2"
    local json
    json=$(/usr/bin/curl -s --fail --max-time 10 \
        "https://api.github.com/repos/$repo/tags?per_page=20" 2>/dev/null || echo "")
    local tag
    local line
    while IFS= read -r line; do
        if [[ "$line" =~ \"name\":\ *\"($pattern)\" ]]; then
            echo "${BASH_REMATCH[1]}"
            return
        fi
    done <<< "$json"
}

detect_latest_zlib() {
    echo "Detecting latest zlib version..."
    local url; url=$(_releases_latest_redirect "madler/zlib")
    if [[ "$url" =~ /tag/v([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        ZLIB_VERSION="${BASH_REMATCH[1]}"; echo "  Detected: $ZLIB_VERSION"; return
    fi
    local tag; tag=$(_releases_latest_api_tag "madler/zlib")
    if [[ "$tag" =~ ^v([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        ZLIB_VERSION="${BASH_REMATCH[1]}"; echo "  Detected via API: $ZLIB_VERSION"; return
    fi
    ZLIB_VERSION="1.4"
    echo "  Detection failed — falling back to $ZLIB_VERSION"
}

detect_latest_jpeg() {
    echo "Detecting latest libjpeg-turbo version..."
    # libjpeg-turbo uses four-part versions (e.g. 3.1.4.1) — match X.Y.Z or X.Y.Z.W.
    local url; url=$(_releases_latest_redirect "libjpeg-turbo/libjpeg-turbo")
    if [[ "$url" =~ /tag/([0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        JPEG_VERSION="${BASH_REMATCH[1]}"; echo "  Detected: $JPEG_VERSION"; return
    fi
    local tag; tag=$(_releases_latest_api_tag "libjpeg-turbo/libjpeg-turbo")
    if [[ "$tag" =~ ^([0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        JPEG_VERSION="${BASH_REMATCH[1]}"; echo "  Detected via API: $JPEG_VERSION"; return
    fi
    JPEG_VERSION="3.2.2"
    echo "  Detection failed — falling back to $JPEG_VERSION"
}

detect_latest_openssl() {
    echo "Detecting latest OpenSSL version..."
    local url; url=$(_releases_latest_redirect "openssl/openssl")
    if [[ "$url" =~ /tag/openssl-([^/]+)$ ]]; then
        OPENSSL_VERSION="${BASH_REMATCH[1]}"; echo "  Detected: $OPENSSL_VERSION"; return
    fi
    local tag; tag=$(_releases_latest_api_tag "openssl/openssl")
    if [[ "$tag" =~ ^openssl-([^/]+)$ ]]; then
        OPENSSL_VERSION="${BASH_REMATCH[1]}"; echo "  Detected via API: $OPENSSL_VERSION"; return
    fi
    OPENSSL_VERSION="4.1.1"
    echo "  Detection failed — falling back to $OPENSSL_VERSION"
}

detect_latest_qpdf() {
    echo "Detecting latest qpdf version..."
    local url; url=$(_releases_latest_redirect "qpdf/qpdf")
    if [[ "$url" =~ /tag/v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
        QPDF_VERSION="${BASH_REMATCH[1]}"; echo "  Detected: $QPDF_VERSION"; return
    fi
    local tag; tag=$(_releases_latest_api_tag "qpdf/qpdf")
    if [[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
        QPDF_VERSION="${BASH_REMATCH[1]}"; echo "  Detected via API: $QPDF_VERSION"; return
    fi
    QPDF_VERSION="12.4.4"
    echo "  Detection failed — falling back to $QPDF_VERSION"
}

detect_latest_nasm() {
    echo "Detecting latest NASM version..."
    # NASM may not publish GitHub Releases, only tags — try redirect, then API, then tags.
    local url; url=$(_releases_latest_redirect "netwide-assembler/nasm")
    if [[ "$url" =~ /tag/nasm-([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        NASM_VERSION="${BASH_REMATCH[1]}"; echo "  Detected: $NASM_VERSION"; return
    fi
    local tag; tag=$(_releases_latest_api_tag "netwide-assembler/nasm")
    if [[ "$tag" =~ ^nasm-([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        NASM_VERSION="${BASH_REMATCH[1]}"; echo "  Detected via API: $NASM_VERSION"; return
    fi
    # Last resort: tags list. The numeric-only pattern already rejects rc/pre/alpha/beta tags.
    tag=$(_tags_api_latest "netwide-assembler/nasm" "nasm-[0-9]+[.][0-9]+([.][0-9]+)?")
    if [[ "$tag" =~ ^nasm-([0-9]+\.[0-9]+([.][0-9]+)?)$ ]]; then
        NASM_VERSION="${BASH_REMATCH[1]}"; echo "  Detected via tags: $NASM_VERSION"; return
    fi
    NASM_VERSION="3.02"
    echo "  Detection failed — falling back to $NASM_VERSION"
}

# Resolves every "auto" version once, up front. Under replay the playlist then
# carries concrete versions in each step's command line, which keeps the steps
# consistent and makes a version bump change the identity of every step that
# depends on it.
resolve_versions() {
  echo "=== Resolving component versions ==="
  [[ "$ZLIB_VERSION"    == "auto" ]] && detect_latest_zlib
  [[ "$JPEG_VERSION"    == "auto" ]] && detect_latest_jpeg
  [[ "$OPENSSL_VERSION" == "auto" ]] && detect_latest_openssl
  [[ "$QPDF_VERSION"    == "auto" ]] && detect_latest_qpdf
  if [[ "$NASM_VERSION" == "auto" ]]; then
    if [[ $NEEDS_NASM -eq 1 ]]; then
      detect_latest_nasm
    else
      NASM_VERSION="3.02"
    fi
  fi
  echo ""
}

print_versions() {
  echo "=== Building qpdf $QPDF_VERSION ($ARCH) statically ==="
  echo "Using versions:"
  echo "   zlib             : $ZLIB_VERSION"
  echo "   libjpeg-turbo    : $JPEG_VERSION"
  echo "   OpenSSL          : $OPENSSL_VERSION"
  echo "   qpdf             : $QPDF_VERSION"
  echo ""
}

# ===================== PATHS =====================
zlib_tarball()    { echo "$SOURCES_DIR/zlib-${ZLIB_VERSION}.tar.gz"; }
jpeg_tarball()    { echo "$SOURCES_DIR/libjpeg-turbo-${JPEG_VERSION}.tar.gz"; }
openssl_tarball() { echo "$SOURCES_DIR/openssl-${OPENSSL_VERSION}.tar.gz"; }
qpdf_tarball()    { echo "$SOURCES_DIR/qpdf-${QPDF_VERSION}.tar.gz"; }
zlib_src()        { echo "$SOURCES_DIR/zlib-${ZLIB_VERSION}"; }
jpeg_src()        { echo "$SOURCES_DIR/libjpeg-turbo-${JPEG_VERSION}"; }
openssl_src()     { echo "$SOURCES_DIR/openssl-${OPENSSL_VERSION}"; }
qpdf_src()        { echo "$SOURCES_DIR/qpdf-${QPDF_VERSION}"; }

# Where one slice of a dependency is installed. With a single slice that is the
# final location; with several, each goes to its own folder and _merge_slices
# combines them into the final one.
_slice_prefix() { # <dependency> <slice>
  if [[ $SLICE_COUNT -gt 1 ]]; then
    echo "$DEPS_PREFIX/$1-$2"
  else
    echo "$DEPS_PREFIX/$1"
  fi
}

_ensure_dir() { # <folder>
  /bin/mkdir -p "$1"
  [[ -d "$1" ]] || fail "Cannot create $1"
}

_find_cmake() {
  CMAKE="$(plat_find_cmake)"
  [[ -n "$CMAKE" ]] || fail "CMake not found. Please install CMake first."
}

# ===================== DOWNLOAD SOURCES =====================

fetch_zlib() {
  local _tarball
  _tarball="$(zlib_tarball)"
  [[ -f "$_tarball" ]] && return 0
  _ensure_dir "$SOURCES_DIR"
  # zlib.net keeps every release under fossils/; GitHub carries the same tarball
  # as a release asset, and is the only one of the two reachable from build
  # machines whose network allows GitHub alone.
  download "https://zlib.net/fossils/zlib-${ZLIB_VERSION}.tar.gz" "$_tarball"
  if [[ $? -ne 0 ]]; then
    echo "   Trying the GitHub release instead"
    download "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz" \
             "$_tarball" || exit 1
  fi
}

fetch_jpeg() {
  local _tarball
  _tarball="$(jpeg_tarball)"
  [[ -f "$_tarball" ]] && return 0
  _ensure_dir "$SOURCES_DIR"
  download "https://github.com/libjpeg-turbo/libjpeg-turbo/archive/refs/tags/${JPEG_VERSION}.tar.gz" \
           "$_tarball" || exit 1
}

fetch_openssl() {
  local _tarball
  _tarball="$(openssl_tarball)"
  [[ -f "$_tarball" ]] && return 0
  _ensure_dir "$SOURCES_DIR"
  download "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" \
           "$_tarball" || exit 1
}

fetch_qpdf() {
  local _tarball
  _tarball="$(qpdf_tarball)"
  [[ -f "$_tarball" ]] && return 0
  _ensure_dir "$SOURCES_DIR"
  download "https://github.com/qpdf/qpdf/releases/download/v${QPDF_VERSION}/qpdf-${QPDF_VERSION}.tar.gz" \
           "$_tarball" || exit 1
}

# ===================== NASM (for x86_64 libjpeg-turbo SIMD) =====================
# The assembler runs on the BUILD machine, so it has to be native to the host.
# The prebuilt macOS binaries on nasm.us are x86_64-only and therefore need
# Rosetta, which is absent on recent macOS releases on Apple silicon. Build nasm
# from source instead: nasm is a cross-assembler, so a host-native build emits
# x86_64 objects for the x86_64 slice without any emulation. Under replay this
# runs before the playlist, and the x86_64 libjpeg-turbo step is handed the
# result as --nasm-bin.

_nasm_runs() {
  # True only if this candidate assembler actually executes on this host.
  local _candidate="$1"
  if [[ -z "$_candidate" || ! -x "$_candidate" ]]; then
    return 1
  fi
  "$_candidate" -v >/dev/null 2>&1
  return $?
}

_build_nasm_from_source() {
  local _src_root="$SOURCES_DIR/nasm-src"
  local _src_dir="$_src_root/nasm-${NASM_VERSION}"
  local _tarball="nasm-${NASM_VERSION}.tar.xz"

  if [[ ! -f "$SOURCES_DIR/$_tarball" ]]; then
    download "https://www.nasm.us/pub/nasm/releasebuilds/${NASM_VERSION}/${_tarball}" \
             "$SOURCES_DIR/$_tarball"
    if [[ $? -ne 0 ]]; then
      echo "   WARNING: could not download NASM source ($_tarball)"
      return 1
    fi
  fi

  /bin/rm -rf "$_src_root"
  /bin/mkdir -p "$_src_root"
  /usr/bin/tar -xf "$SOURCES_DIR/$_tarball" -C "$_src_root"
  if [[ $? -ne 0 ]]; then
    echo "   WARNING: could not extract $_tarball"
    return 1
  fi

  local _log="$_src_root/build.log"
  echo "   Building NASM ${NASM_VERSION} from source for $HOST_ARCH..."
  cd "$_src_dir"
  if [[ $? -ne 0 ]]; then
    echo "   WARNING: $_tarball did not extract to $_src_dir"
    return 1
  fi
  ./configure --prefix="$_src_dir/_unused" > "$_log" 2>&1
  if [[ $? -ne 0 ]]; then
    echo "   WARNING: NASM configure failed - see $_log"
    cd "$WORK_DIR"
    return 1
  fi
  /usr/bin/make -j$BUILD_JOBS nasm >> "$_log" 2>&1
  if [[ $? -ne 0 ]]; then
    echo "   WARNING: NASM build failed - see $_log"
    cd "$WORK_DIR"
    return 1
  fi
  cd "$WORK_DIR"

  _nasm_runs "$_src_dir/nasm"
  if [[ $? -ne 0 ]]; then
    echo "   WARNING: freshly built NASM does not run - see $_log"
    return 1
  fi
  NASM_BIN="$_src_dir/nasm"
  return 0
}

_find_or_build_nasm() {
  # An already-built source copy from a previous run wins: no network, no rebuild.
  local _prebuilt="$SOURCES_DIR/nasm-src/nasm-${NASM_VERSION}/nasm"
  _nasm_runs "$_prebuilt"
  if [[ $? -eq 0 ]]; then
    NASM_BIN="$_prebuilt"
    echo "   Using previously built NASM: $NASM_BIN"
    return 0
  fi

  local _candidate
  local _path_nasm
  _path_nasm="$(command -v nasm 2>/dev/null)"
  for _candidate in "$_path_nasm" /opt/homebrew/bin/nasm /usr/local/bin/nasm /usr/bin/nasm; do
    _nasm_runs "$_candidate"
    if [[ $? -eq 0 ]]; then
      NASM_BIN="$_candidate"
      echo "   Using installed NASM: $NASM_BIN"
      return 0
    fi
  done

  _build_nasm_from_source
  return $?
}

prepare_nasm() {
  [[ $NEEDS_NASM -eq 1 ]] || return 0
  _ensure_dir "$SOURCES_DIR"
  _find_or_build_nasm
  if [[ -n "$NASM_BIN" ]]; then
    echo "   NASM: $NASM_BIN ($("$NASM_BIN" -v 2>/dev/null))"
  else
    echo "   WARNING: NASM unavailable - the x86_64 libjpeg-turbo slice will be built without SIMD"
  fi
}

# ===================== EXTRACT =====================
# Extracts <tarball> into the sources folder unless <marker>, a file the
# extraction creates, is already there.
_unpack() { # <tarball> <marker> <label>
  [[ -f "$2" ]] && return 0
  /usr/bin/tar -xzf "$1" -C "$SOURCES_DIR"
  if [[ $? -ne 0 || ! -f "$2" ]]; then
    fail "Failed to extract $3"
  fi
}

unpack_zlib()    { _unpack "$(zlib_tarball)"    "$(zlib_src)/configure"         zlib; }
unpack_jpeg()    { _unpack "$(jpeg_tarball)"    "$(jpeg_src)/CMakeLists.txt"    libjpeg-turbo; }
unpack_openssl() { _unpack "$(openssl_tarball)" "$(openssl_src)/Configure"      OpenSSL; }

# ===================== QPDF PATCHES =====================
# The patches applied to the qpdf source, one path per line, in name order;
# none with --no-patches.
qpdf_patches() {
  [[ $QPDF_PATCHES -eq 1 ]] || return 0
  local _patch
  for _patch in "$PATCHES_DIR"/*.patch; do
    [[ -f "$_patch" ]] && echo "$_patch"
  done
  return 0
}

# Written into the qpdf source after the patches applied, naming each patch and
# its checksum. A tree whose stamp differs from what this run would write (a
# patch added, removed or edited, --no-patches given or dropped, or a tree from
# before patching) is extracted again. Also a declared output of the unpack
# step and an input of the build step, so under replay a patch change rebuilds
# qpdf even though CMakeLists.txt, the other output, stays the same.
qpdf_patch_stamp() { echo "$(qpdf_src)/quickpdf-patches.stamp"; }

_qpdf_patch_record() { # -> the stamp text this run expects
  if [[ $QPDF_PATCHES -eq 0 ]]; then
    echo "stock qpdf (--no-patches)"
    return 0
  fi
  local _patches="$(qpdf_patches)"
  if [[ -z "$_patches" ]]; then
    echo "stock qpdf (no patches)"
    return 0
  fi
  local _patch
  local _sum
  while IFS= read -r _patch; do
    _sum="$(/usr/bin/cksum < "$_patch")"
    if [[ $? -ne 0 || -z "$_sum" ]]; then
      echo "cannot read $_patch" >&2
      return 1
    fi
    echo "$(/usr/bin/basename -- "$_patch") $_sum"
  done <<< "$_patches"
  return 0
}

# Stops the build: a qpdf without the fixes QuickPDF relies on must not be
# produced by accident, and a patch applied where the code has changed could
# compile and still do the wrong thing.
_qpdf_patch_failed() { # <patch> <what happened> <what to do>
  echo ""
  echo "################################################################"
  echo "❌ QPDF PATCH FAILED: $(/usr/bin/basename -- "$1")"
  echo "################################################################"
  echo "$2"
  echo ""
  echo "$3"
  echo ""
  echo "To build stock qpdf knowingly, without the fixes, pass --no-patches."
  echo "################################################################"
  exit 1
}

# Applies every patch to the freshly extracted source <src>, in name order.
# Exact context only (-F 0): a hunk may have moved (an offset), but the lines
# around it must be unchanged. -f answers no questions and never guesses that a
# patch is reversed. Each patch is first tried in reverse: if that applies, this
# qpdf already has the change. Applying it forward anyway can still succeed and
# insert the code a second time, since an insertion's surrounding lines often
# match again right after the inserted block.
_apply_qpdf_patches() { # <src>
  local _src="$1"
  local _patches="$(qpdf_patches)"
  if [[ -z "$_patches" ]]; then
    if [[ $QPDF_PATCHES -eq 0 ]]; then
      echo "   ⚠️  --no-patches: building stock qpdf, without the fixes in $PATCHES_DIR"
    else
      echo "   ⚠️  No patches in $PATCHES_DIR: building stock qpdf"
    fi
    return 0
  fi
  if [[ ! -x /usr/bin/patch ]]; then
    fail "/usr/bin/patch not found; it applies the qpdf fixes in $PATCHES_DIR (Debian/Ubuntu: apt install patch; Fedora: dnf install patch)"
  fi
  local _patch
  local _out
  local _status
  while IFS= read -r _patch; do
    /usr/bin/patch -d "$_src" -p1 -F 0 -f --no-backup-if-mismatch -R --dry-run -s \
                   -i "$_patch" < /dev/null > /dev/null 2>&1
    if [[ $? -eq 0 ]]; then
      _qpdf_patch_failed "$_patch" \
        "qpdf $QPDF_VERSION already contains this change." \
        "Delete $_patch and build again."
    fi
    # PATCH_VERBOSE makes Apple's patch report offsets, which GNU patch always does.
    _out="$(PATCH_VERBOSE=1 /usr/bin/patch -d "$_src" -p1 -F 0 -f --no-backup-if-mismatch -i "$_patch" < /dev/null 2>&1)"
    _status=$?
    if [[ $_status -ne 0 ]]; then
      # Without the echo of the patch's header that verbose mode prints first.
      printf '%s\n' "$_out" | /usr/bin/sed -e '/^|/d' -e '/^Hmm\.\.\./d' -e '/^The text leading up to this was:$/d' \
                                           -e '/^-*$/d' -e 's/^/   /'
      _qpdf_patch_failed "$_patch" \
        "It does not apply exactly to qpdf $QPDF_VERSION: the code it changes is different in this version. The partly patched source stays in $_src for inspection, with the rejected parts in *.rej files; the next build extracts it again." \
        "Make the same fix in the new qpdf code and regenerate the patch, or build the qpdf version the patch was made for (its header names it) with --qpdf-version."
    fi
    echo "   Applied $(/usr/bin/basename -- "$_patch")"
    # A hunk found at another line than the patch says is fine (exact context),
    # but worth seeing: it is the first sign of qpdf changing around the fix.
    printf '%s\n' "$_out" | /usr/bin/grep -i 'offset' | /usr/bin/sed 's/^/      /'
  done <<< "$_patches"
}

# Extracts qpdf and applies the patches, unless the tree there was patched
# exactly as this run would patch it.
unpack_qpdf() {
  local _src="$(qpdf_src)"
  local _stamp="$(qpdf_patch_stamp)"
  local _record
  _record="$(_qpdf_patch_record)"
  [[ $? -eq 0 ]] || fail "Cannot read the qpdf patches in $PATCHES_DIR"
  if [[ -f "$_src/CMakeLists.txt" && -f "$_stamp" ]]; then
    local _have="$(/bin/cat "$_stamp")"
    [[ "$_have" == "$_record" ]] && return 0
  fi
  if [[ -e "$_src" ]]; then
    echo "   The qpdf source in $_src is not patched as this build asks; extracting it again"
    /bin/rm -rf "$_src"
    [[ -e "$_src" ]] && fail "Cannot remove $_src"
  fi
  _unpack "$(qpdf_tarball)" "$_src/CMakeLists.txt" qpdf
  _apply_qpdf_patches "$_src"
  printf '%s\n' "$_record" > "$_stamp" || fail "Cannot write $_stamp"
}

# Merges each named static library of every slice into $DEPS_PREFIX/<dep>/lib,
# and takes the headers from the first slice (they do not differ by slice).
_merge_slices() { # <dependency> <library file>...
  local _dep="$1"
  shift
  [[ $SLICE_COUNT -gt 1 ]] || return 0
  /bin/mkdir -p "$DEPS_PREFIX/$_dep/lib"
  if [[ $? -ne 0 ]]; then echo "❌ Cannot create $DEPS_PREFIX/$_dep/lib"; return 1; fi
  local _lib
  local _slice
  local _inputs
  local _first=""
  for _lib in "$@"; do
    _inputs=()
    for _slice in $SLICES; do
      _inputs+=("$DEPS_PREFIX/$_dep-$_slice/lib/$_lib")
      [[ -z "$_first" ]] && _first="$_slice"
    done
    plat_merge_static_lib "$DEPS_PREFIX/$_dep/lib/$_lib" "${_inputs[@]}"
    if [[ $? -ne 0 ]]; then echo "❌ Merging $_lib failed"; return 1; fi
  done
  /bin/rm -rf "$DEPS_PREFIX/$_dep/include"
  /bin/cp -R "$DEPS_PREFIX/$_dep-$_first/include" "$DEPS_PREFIX/$_dep/"
  if [[ $? -ne 0 ]]; then echo "❌ Copying the $_dep headers failed"; return 1; fi
  return 0
}

# ===================== ZLIB =====================
# All slices in one phase: zlib builds in its source tree, so two slices cannot
# build at the same time, and the whole of it takes seconds.
build_zlib() {
  echo "🔨 Building zlib ${ZLIB_VERSION}..."
  cd "$(zlib_src)" || fail "zlib source folder missing"

  local _slice
  for _slice in $SLICES; do
    # Object files left behind by an aborted run carry the wrong architecture and
    # make would consider them up to date, so start every slice from scratch.
    if [[ -f Makefile ]]; then
      /usr/bin/make distclean > /dev/null 2>&1
    fi
    # -O3 explicitly: zlib's configure adds its default -O3 only when CFLAGS is
    # unset, so passing any CFLAGS would otherwise build it unoptimized.
    CFLAGS="-O3 -fPIC $(plat_c_arch_flags "$_slice")" \
      ./configure --static --prefix="$(_slice_prefix zlib "$_slice")"
    if [[ $? -ne 0 ]]; then fail "zlib $_slice configure failed"; fi
    /usr/bin/make -j$BUILD_JOBS && /usr/bin/make install
    if [[ $? -ne 0 ]]; then fail "zlib $_slice build failed"; fi
  done
  _merge_slices zlib libz.a || exit 1
  cd "$WORK_DIR"
}

# ===================== LIBJPEG-TURBO =====================
build_jpeg_slice() { # <slice>
  local _slice="$1"
  echo "🔨 Building libjpeg-turbo ${JPEG_VERSION} ($_slice)..."
  cd "$(jpeg_src)" || fail "libjpeg-turbo source folder missing"
  _find_cmake

  # x86_64: the SIMD kernels are NASM sources, so they need a runnable
  # assembler. arm64/aarch64 SIMD uses Neon intrinsics, no assembler needed.
  # An array keeps a NASM path with spaces as one argument. WITH_SIMD is set
  # explicitly because a cached WITH_SIMD=0 from an earlier run without NASM
  # would otherwise stick in the build folder's CMakeCache.txt. One build folder
  # per slice: a CMake cache from another architecture must not be reused.
  local _simd=()
  if [[ "$_slice" == "x86_64" && -n "$NASM_BIN" ]]; then
    _simd=("-DWITH_SIMD=1" "-DCMAKE_ASM_NASM_COMPILER=$NASM_BIN")
  elif [[ "$_slice" == "x86_64" ]]; then
    _simd=("-DWITH_SIMD=0")
  fi

  local _dir="build-$_slice"
  plat_cmake_arch_args "$_slice"
  # CMAKE_INSTALL_LIBDIR=lib: libjpeg-turbo would install into lib64 on 64-bit
  # Linux, and the qpdf step names lib/libjpeg.a.
  "$CMAKE" -B "$_dir" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$(_slice_prefix jpeg "$_slice")" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    "${PLAT_CMAKE_ARGS[@]}" \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
    ${_simd[@]+"${_simd[@]}"}
  if [[ $? -ne 0 ]]; then fail "libjpeg-turbo $_slice CMake configure failed"; fi
  "$CMAKE" --build "$_dir" -j$BUILD_JOBS
  if [[ $? -ne 0 ]]; then fail "libjpeg-turbo $_slice build failed"; fi
  "$CMAKE" --install "$_dir"
  if [[ $? -ne 0 ]]; then fail "libjpeg-turbo $_slice install failed"; fi
  cd "$WORK_DIR"
}

merge_jpeg() {
  _merge_slices jpeg libjpeg.a || exit 1
}

# ===================== OPENSSL =====================
build_openssl_slice() { # <slice>
  local _slice="$1"
  local _target
  _target="$(plat_openssl_target "$_slice")"
  [[ -n "$_target" ]] || fail "No OpenSSL target for $_slice"
  local _prefix
  _prefix="$(_slice_prefix openssl "$_slice")"
  local _src
  _src="$(openssl_src)"
  echo "🔨 Building OpenSSL ${OPENSSL_VERSION} ($_slice)..."

  # Out-of-tree build, one directory per architecture. Building both slices in
  # the source tree meant make saw leftover objects of the other architecture as
  # up to date and ar's "qc" appended them, yielding a fat libapps.a/libcrypto.a
  # whose wrong-arch members then failed to link. It also lets replay build the
  # two slices at the same time.
  local _dir="$_src/build-$_slice"
  /bin/mkdir -p "$_dir"
  cd "$_dir" || fail "OpenSSL build directory unavailable: $_dir"

  # no-apps drops the openssl command line tool: qpdf links only libcrypto, and
  # the tool is a large part of the build.
  #
  # no-module is required, not cosmetic. OpenSSL 3+ keeps RC4 (and the other
  # deprecated algorithms) in the "legacy" provider, and qpdf needs RC4 to derive
  # the key for /R 2-4 encrypted files - i.e. every PDF written with RC4-40/128 or
  # AES-128, which is what most producers (including macOS PDFKit) still emit.
  # providers/build.info only compiles the legacy provider *into* libcrypto when
  # the `module` option is disabled; `no-shared` alone does not do that, so the
  # provider is emitted as lib/ossl-modules/legacy.dylib (legacy.so on Linux)
  # instead. A statically linked qpdf then has no way to load it and dies with
  # "unable to load openssl legacy provider" on any such file. no-module makes
  # legacy built-in, which also registers it in ossl_predefined_providers so
  # OSSL_PROVIDER_load(ctx,"legacy") resolves without a module file on disk.
  #
  # --libdir=lib: OpenSSL installs into lib64 on x86_64 Linux, and the qpdf
  # step and the legacy-provider check name lib/libcrypto.a.
  plat_openssl_args
  /usr/bin/perl "$_src/Configure" "$_target" no-shared no-module no-tests no-apps no-docs \
    ${PLAT_OPENSSL_ARGS[@]+"${PLAT_OPENSSL_ARGS[@]}"} \
    --prefix="$_prefix" --openssldir="$_prefix" --libdir=lib
  if [[ $? -ne 0 ]]; then fail "OpenSSL Configure failed ($_target)"; fi

  /usr/bin/make -j$BUILD_JOBS
  if [[ $? -ne 0 ]]; then fail "OpenSSL make failed ($_target)"; fi

  /usr/bin/make install_sw
  if [[ $? -ne 0 ]]; then fail "OpenSSL install failed ($_target)"; fi

  # Fail loudly if the legacy provider did not get linked in - otherwise the
  # breakage only surfaces much later, as a runtime error on RC4 files.
  local _legacy_syms
  _legacy_syms="$(/usr/bin/nm "$_prefix/lib/libcrypto.a" 2>/dev/null | /usr/bin/grep -c "ossl_legacy_provider_init")"
  if [[ "$_legacy_syms" == "0" || -z "$_legacy_syms" ]]; then
    fail "OpenSSL built without a built-in legacy provider ($_target) - qpdf could not read RC4/AES-128 PDFs"
  fi

  cd "$WORK_DIR"
}

merge_openssl() {
  _merge_slices openssl libssl.a libcrypto.a || exit 1
}

# ===================== QPDF =====================
build_qpdf() {
  echo "🔨 Building qpdf ${QPDF_VERSION}..."
  cd "$(qpdf_src)" || fail "qpdf source folder missing"
  _find_cmake

  # Per-arch build dir: a CMake cache from a run with different architectures must
  # not be reused, since stale objects of the wrong arch link but do not lipo.
  local _build_dir="build-$ARCH"
  /bin/mkdir -p "$_build_dir"
  cd "$_build_dir" || fail "qpdf build directory unavailable: $_build_dir"

  echo "   Running CMake configuration..."
  # qpdf asks pkg-config for zlib, libjpeg, openssl and gnutls BEFORE it looks at
  # the *_H_PATH / *_LIB_PATH cache variables below. With Homebrew's pkg-config
  # installed (or a Linux system's own .pc files) that silently picks the system's
  # shared libraries (and turns gnutls on as the default crypto); on macOS the
  # universal link then fails for the other arch. An empty PKG_CONFIG_LIBDIR,
  # plus PKG_CONFIG_USE_CMAKE_PREFIX_PATH=OFF (CMake would otherwise add
  # <prefix>/lib/pkgconfig for each CMAKE_PREFIX_PATH entry), makes every
  # pkg_check_modules() miss, so the explicit paths win. qpdf ignores
  # OPENSSL_ROOT_DIR; it reads OPENSSL_H_PATH and OPENSSL_LIB_PATH. Implicit crypto
  # is off so an installed gnutls is never used. FindPkgConfig caches a
  # successful lookup and never repeats it, so a cache left by an earlier run
  # that did see the system's libraries would keep them; start clean.
  local _no_pkgconfig="$DEPS_PREFIX/no-pkgconfig"
  /bin/mkdir -p "$_no_pkgconfig"
  /bin/rm -f CMakeCache.txt
  plat_cmake_arch_args "$CMAKE_ARCHS"
  PKG_CONFIG_LIBDIR="$_no_pkgconfig" PKG_CONFIG_PATH="" \
  "$CMAKE" -S .. -B . \
    -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    "${PLAT_CMAKE_ARGS[@]}" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_PREFIX_PATH="$DEPS_PREFIX/zlib;$DEPS_PREFIX/jpeg;$DEPS_PREFIX/openssl" \
    -DPKG_CONFIG_USE_CMAKE_PREFIX_PATH=OFF \
    -DZLIB_H_PATH="$DEPS_PREFIX/zlib/include" \
    -DZLIB_LIB_PATH="$DEPS_PREFIX/zlib/lib/libz.a" \
    -DLIBJPEG_H_PATH="$DEPS_PREFIX/jpeg/include" \
    -DLIBJPEG_LIB_PATH="$DEPS_PREFIX/jpeg/lib/libjpeg.a" \
    -DOPENSSL_H_PATH="$DEPS_PREFIX/openssl/include" \
    -DOPENSSL_LIB_PATH="$DEPS_PREFIX/openssl/lib/libcrypto.a" \
    -DUSE_IMPLICIT_CRYPTO=OFF \
    -DREQUIRE_CRYPTO_OPENSSL=ON \
    -DDEFAULT_CRYPTO=openssl \
    -DCMAKE_FIND_LIBRARY_SUFFIXES=".a" \
    ..
  if [[ $? -ne 0 ]]; then fail "qpdf CMake failed"; fi

  echo "   Building qpdf (this may take several minutes)..."
  /usr/bin/make -j$BUILD_JOBS
  if [[ $? -ne 0 ]]; then fail "qpdf make failed"; fi

  /usr/bin/make install
  if [[ $? -ne 0 ]]; then fail "qpdf install failed"; fi
  cd "$WORK_DIR"
}

# ===================== SMOKE TESTS =====================
run_smoke_tests() {
echo ""
echo "=== Running smoke tests ==="

QPDF_BIN="$PREFIX/bin/qpdf"
[[ -x "$QPDF_BIN" ]] || fail "No qpdf binary at $QPDF_BIN"
# An explicit template: a bare "mktemp -d" on macOS ignores TMPDIR and always
# uses the per-user /var/folders directory.
SMOKE_TMP="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/qpdf-smoke.XXXXXX")"
if [[ $? -ne 0 || -z "$SMOKE_TMP" || ! -d "$SMOKE_TMP" ]]; then
    echo "❌ Could not create a temporary directory for the smoke tests (mktemp -d failed; check TMPDIR)"
    exit 1
fi
trap '/bin/rm -rf "$SMOKE_TMP"' EXIT

_pass=0; _fail=0

# --- Static inspection of the binary (always possible) ---
plat_inspect_binary "$QPDF_BIN"

# --- Test fixture ---
# qpdf --empty writes a document with zero pages, and qpdf itself rejects such a
# file ("file does not contain any pages"), so the page-level tests need a real
# one-page PDF. The xref offsets below are exact, so --check on this fixture is
# warning-free: any complaint in the tests comes from the binary, not the input.
# Each xref entry ends with a space: entries are 20 bytes by the PDF spec, and
# editors that trim trailing whitespace break that.
SMOKE_PDF="$SMOKE_TMP/onepage.pdf"
/bin/cat > "$SMOKE_PDF" <<'SMOKE_PDF_EOF'
%PDF-1.4
1 0 obj
<< /Type /Catalog /Pages 2 0 R >>
endobj
2 0 obj
<< /Type /Pages /Kids [3 0 R] /Count 1 >>
endobj
3 0 obj
<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << >> /Contents 4 0 R >>
endobj
4 0 obj
<< /Length 35 >>
stream
0 0 1 RG 4 w 100 100 m 500 700 l S
endstream
endobj
xref
0 5
0000000000 65535 f 
0000000009 00000 n 
0000000058 00000 n 
0000000115 00000 n 
0000000219 00000 n 
trailer
<< /Size 5 /Root 1 0 R >>
startxref
303
%%EOF
SMOKE_PDF_EOF
if [[ $? -ne 0 || ! -s "$SMOKE_PDF" ]]; then
    echo "ERROR: could not write the smoke-test fixture $SMOKE_PDF"
    exit 1
fi
SMOKE_PATCH_PDF="$SMOKE_TMP/patch-images.pdf"
_write_patch_fixture "$SMOKE_PATCH_PDF"
if [[ $? -ne 0 || ! -s "$SMOKE_PATCH_PDF" ]]; then
    echo "ERROR: could not write the smoke-test fixture $SMOKE_PATCH_PDF"
    exit 1
fi

# Runs _pdf_suite once for every slice this host can execute (macOS: under
# Rosetta for an x86_64 slice on Apple silicon).
plat_run_smoke_suites

# --- Summary ---
echo ""
if [[ $_fail -eq 0 ]]; then
    echo "✅ All $_pass smoke tests passed"
else
    echo "❌ $_fail of $((_pass + _fail)) smoke tests FAILED — see above"
    exit 1
fi
}

# Runs a check; on failure prints the first lines of what it said, so a failed
# platform check (a disallowed library, a too-new glibc symbol) names itself.
_check() {
    local desc="$1"; shift
    local _out
    _out="$("$@" 2>&1)"
    local _status=$?
    if [[ $_status -eq 0 ]]; then
        echo "  ✅ $desc"
        ((_pass++))
    else
        echo "  ❌ $desc"
        if [[ -n "$_out" ]]; then
            printf '%s\n' "$_out" | /usr/bin/head -5 | /usr/bin/sed 's/^/      /'
        fi
        ((_fail++))
    fi
}

# --- Functional suite, runnable once per executable slice ---
# $1 labels the tests, $2 names a private output dir, the rest is an optional
# command prefix ("/usr/bin/arch -x86_64" to reach the x86_64 slice of a fat
# binary). An empty prefix expands to nothing and runs the native slice.
_pdf_suite() {
    local _label="$1" _tag="$2"; shift 2
    local _d="$SMOKE_TMP/$_tag"
    /bin/mkdir -p "$_d"

    _check "qpdf --version runs$_label" "$@" "$QPDF_BIN" --version

    local _ver
    _ver=$("$@" "$QPDF_BIN" --version 2>/dev/null | /usr/bin/grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | /usr/bin/head -1)
    if [[ "$_ver" == "$QPDF_VERSION" ]]; then
        echo "  ✅ Version matches build ($_ver)$_label"
        ((_pass++))
    else
        echo "  ❌ Version mismatch$_label: binary reports $_ver, expected $QPDF_VERSION"
        ((_fail++))
    fi

    _check "Fixture PDF is valid$_label"  "$@" "$QPDF_BIN" --check "$SMOKE_PDF"

    # --- Core PDF operations ---
    _check "Create empty PDF$_label"      "$@" "$QPDF_BIN" --empty "$_d/empty.pdf"
    _check "Linearize PDF$_label"         "$@" "$QPDF_BIN" --linearize "$SMOKE_PDF" "$_d/linearized.pdf"
    _check "Check linearized$_label"      "$@" "$QPDF_BIN" --check "$_d/linearized.pdf"

    # Exercises the statically linked zlib on both the read and the write side.
    _check "Recompress streams$_label"    "$@" "$QPDF_BIN" --stream-data=compress "$SMOKE_PDF" "$_d/compressed.pdf"
    _check "Check recompressed$_label"    "$@" "$QPDF_BIN" --check "$_d/compressed.pdf"

    # --- Encryption / decryption (exercises the statically linked OpenSSL) ---
    _check "Encrypt AES-256$_label"       "$@" "$QPDF_BIN" --encrypt userpass ownerpass 256 -- \
                                          "$SMOKE_PDF" "$_d/encrypted.pdf"
    _check "Decrypt with password$_label"  "$@" "$QPDF_BIN" --decrypt --password=userpass \
                                          "$_d/encrypted.pdf" "$_d/decrypted.pdf"
    _check "Check decrypted PDF$_label"   "$@" "$QPDF_BIN" --check "$_d/decrypted.pdf"

    # AES-256 (/R 6) only exercises SHA-2 and AES, both in the default provider, so
    # it passes even when the legacy provider is missing. /R 4 is the case that needs
    # RC4 for key derivation, so these two are the real regression test for it.
    # --allow-weak-crypto is needed because qpdf refuses to *write* RC4 by default.
    _check "Encrypt AES-128 (/R 4, needs legacy provider)$_label" \
                                          "$@" "$QPDF_BIN" --allow-weak-crypto \
                                          --encrypt userpass ownerpass 128 -- \
                                          "$SMOKE_PDF" "$_d/enc128.pdf"
    _check "Read back /R 4 file (RC4 key derivation)$_label" \
                                          "$@" "$QPDF_BIN" --show-encryption --password=userpass \
                                          "$_d/enc128.pdf"

    # Verify that decrypted output is functionally equivalent (same page count)
    local _orig_pages
    local _dec_pages
    _orig_pages=$("$@" "$QPDF_BIN" --show-npages "$SMOKE_PDF" 2>/dev/null)
    _dec_pages=$("$@" "$QPDF_BIN" --show-npages "$_d/decrypted.pdf" 2>/dev/null)
    if [[ -n "$_orig_pages" && "$_orig_pages" == "$_dec_pages" ]]; then
        echo "  ✅ Page count preserved after encrypt/decrypt ($_orig_pages page(s))$_label"
        ((_pass++))
    else
        echo "  ❌ Page count mismatch$_label: original=$_orig_pages decrypted=$_dec_pages"
        ((_fail++))
    fi

    # --- The fixes in patches/ are in this binary ---
    # Stock qpdf 12.4.4 says "can't optimize images with this colorspace" for
    # /Im1 and recompresses /Im2. Run even when patches/ is empty, so a fix
    # dropped by mistake fails here, while one dropped because qpdf took it
    # passes.
    if [[ $QPDF_PATCHES -eq 1 ]]; then
        _check "Patch fixture PDF is valid$_label" "$@" "$QPDF_BIN" --check "$SMOKE_PATCH_PDF"
        local _oi
        _oi="$("$@" "$QPDF_BIN" --verbose --optimize-images --oi-min-width=0 --oi-min-height=0 \
               --oi-min-area=0 "$SMOKE_PATCH_PDF" "$_d/optimized.pdf" 2>&1)"
        local _oi_status=$?
        _expect_output "ICCBased image recompressed (0002-iccbased-images.patch)$_label" \
                       "$_oi_status" "$_oi" "/Im1 on page 1: optimizing image reduces size"
        _expect_output "Color key masked image left alone (0001-color-key-mask.patch)$_label" \
                       "$_oi_status" "$_oi" "/Im2 on page 1: not optimizing because image uses color key masking"
    else
        echo "  ⚠️  Patch checks skipped: --no-patches$_label"
    fi
}

# Passes when the command exited 0 and its output contains <text>.
_expect_output() { # <description> <status> <output> <text>
    if [[ "$2" == "0" && "$3" == *"$4"* ]]; then
        echo "  ✅ $1"
        ((_pass++))
    else
        echo "  ❌ $1 (exit $2; expected \"$4\")"
        if [[ -n "$3" ]]; then
            printf '%s\n' "$3" | /usr/bin/head -5 | /usr/bin/sed 's/^/      /'
        fi
        ((_fail++))
    fi
}

# A one-page PDF with two 32x32 images, one for each patch: /Im1 is in an
# ICCBased RGB color space (stock qpdf skips it, the ICCBased patch recompresses
# it), /Im2 uses color key masking (stock qpdf recompresses it, which breaks the
# mask; the color key patch skips it). The samples are ASCIIHex-encoded, twice
# their raw size, so a JPEG of them is always smaller and qpdf keeps it. The ICC
# profile is a placeholder: qpdf reads only its /N. Written one object at a
# time, recording each one's byte offset for the cross-reference table, so
# --check finds nothing to complain about.
_write_patch_fixture() { # <file>
  local _file="$1"
  local _hex="$(printf '%6144s' '' | /usr/bin/tr ' ' '8')>"
  local _content="q 100 0 0 100 30 50 cm /Im1 Do Q q 100 0 0 100 170 50 cm /Im2 Do Q"
  local _icc="placeholder"
  local _image="/Type /XObject /Subtype /Image /Width 32 /Height 32 /BitsPerComponent 8 /Filter /ASCIIHexDecode /Length ${#_hex}"
  local _objects=(
    "<< /Type /Catalog /Pages 2 0 R >>"
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Resources << /XObject << /Im1 5 0 R /Im2 6 0 R >> >> /Contents 4 0 R >>"
    "<< /Length ${#_content} >>
stream
$_content
endstream"
    "<< $_image /ColorSpace [/ICCBased 7 0 R] >>
stream
$_hex
endstream"
    "<< $_image /ColorSpace /DeviceRGB /Mask [0 0 0 0 0 0] >>
stream
$_hex
endstream"
    "<< /N 3 /Length ${#_icc} >>
stream
$_icc
endstream"
  )
  local _count=$(( ${#_objects[@]} + 1 ))
  printf '%%PDF-1.4\n' > "$_file" || return 1
  local _offsets=()
  local _i
  local _size
  for (( _i = 0; _i < ${#_objects[@]}; _i++ )); do
    _size="$(plat_file_size "$_file")"
    [[ "$_size" =~ ^[0-9]+$ ]] || return 1
    _offsets+=("$_size")
    printf '%d 0 obj\n%s\nendobj\n' $(( _i + 1 )) "${_objects[_i]}" >> "$_file" || return 1
  done
  local _xref="$(plat_file_size "$_file")"
  [[ "$_xref" =~ ^[0-9]+$ ]] || return 1
  {
    printf 'xref\n0 %d\n0000000000 65535 f \n' "$_count"
    for _size in "${_offsets[@]}"; do
      printf '%010d 00000 n \n' "$_size"
    done
    printf 'trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n' "$_count" "$_xref"
  } >> "$_file" || return 1
  return 0
}

# ===================== FINAL REPORT =====================
final_report() {
  local _qpdf_size
  _qpdf_size="$(plat_file_size "$PREFIX/bin/qpdf")"
  echo ""
  echo "========================================"
  echo "✅ Build completed successfully!"
  echo "Binary location : $PREFIX/bin/qpdf"
  echo "Architecture    : $ARCH"
  echo "Size            : ${_qpdf_size:-unknown} bytes"
  echo ""
  plat_print_linkage "$PREFIX/bin/qpdf"
  plat_final_notes
  echo "========================================"
}

# ===================== SEQUENTIAL ENGINE =====================
build_sequential() {
  resolve_versions
  # Sets HOST_ARCH (and on macOS ROSETTA_OK), and announces what this host
  # cannot test before the long build starts.
  plat_prepare_host
  print_versions

  echo "=== Downloading sources ==="
  fetch_zlib
  fetch_jpeg
  fetch_openssl
  fetch_qpdf
  prepare_nasm

  echo "=== Extracting archives ==="
  unpack_zlib
  unpack_jpeg
  unpack_openssl
  unpack_qpdf

  echo "=== Building dependencies ==="
  build_zlib
  local _slice
  for _slice in $SLICES; do
    build_jpeg_slice "$_slice"
  done
  merge_jpeg
  for _slice in $SLICES; do
    build_openssl_slice "$_slice"
  done
  merge_openssl

  build_qpdf
  run_smoke_tests
  final_report
}

# ===================== REPLAY ENGINE =====================
# The same phases, expressed as a playlist instead of a call sequence. replay
# reads the file, derives an execution graph from the files each step declares
# it consumes and produces, runs independent steps concurrently, and with
# --cache skips any step whose declared world is unchanged since the last run.

_require_version() { # <name> <value>
  if [[ -z "$2" || "$2" == "auto" ]]; then
    fail "task $TASK requires a resolved $1"
  fi
}

_require_slice() {
  case " $SLICES " in
    *" $TASK_SLICE "*) ;;
    *) fail "task $TASK requires --slice= one of: $SLICES (got \"$TASK_SLICE\")" ;;
  esac
}

# One playlist step: one phase, with the versions it was handed.
run_task() {
  case "$TASK" in
    fetch_zlib|unpack_zlib|build_zlib) _require_version --zlib-version "$ZLIB_VERSION" ;;
    fetch_jpeg|unpack_jpeg|build_jpeg) _require_version --jpeg-version "$JPEG_VERSION" ;;
    fetch_openssl|unpack_openssl|build_openssl) _require_version --openssl-version "$OPENSSL_VERSION" ;;
    fetch_qpdf|unpack_qpdf|build_qpdf|verify) _require_version --qpdf-version "$QPDF_VERSION" ;;
  esac
  case "$TASK" in
    build_jpeg|build_openssl) _require_slice ;;
  esac

  case "$TASK" in
    fetch_zlib)     fetch_zlib ;;
    fetch_jpeg)     fetch_jpeg ;;
    fetch_openssl)  fetch_openssl ;;
    fetch_qpdf)     fetch_qpdf ;;
    unpack_zlib)    unpack_zlib ;;
    unpack_jpeg)    unpack_jpeg ;;
    unpack_openssl) unpack_openssl ;;
    unpack_qpdf)    unpack_qpdf ;;
    build_zlib)     build_zlib ;;
    build_jpeg)     build_jpeg_slice "$TASK_SLICE" ;;
    merge_jpeg)     merge_jpeg ;;
    build_openssl)  build_openssl_slice "$TASK_SLICE" ;;
    merge_openssl)  merge_openssl ;;
    build_qpdf)     build_qpdf ;;
    verify)         plat_prepare_host; run_smoke_tests; final_report ;;
    *) fail "unknown --task: $TASK" ;;
  esac
}

json_escape() {
  printf '%s' "$1" | /usr/bin/sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

json_string_array() {
  local _out=""
  local _first=1
  local _item
  for _item in "$@"; do
    if [[ $_first -eq 1 ]]; then _first=0; else _out="${_out}, "; fi
    _out="${_out}\"$(json_escape "$_item")\""
  done
  printf '[%s]' "$_out"
}

# The command line a step is invoked with, carrying only the values its phase
# reads. replay identifies a step by its expanded command line, so a version a
# phase never looks at would still become part of its identity: handing
# --openssl-version to the zlib build would make an OpenSSL bump rebuild zlib.
# Steps that must re-run after such a bump are pulled in by their declared
# inputs instead (build_qpdf reads the libraries the OpenSSL steps produce).
TASK_ARGS=()
set_task_arguments() { # <task> [<slice>]
  local _task="$1"
  TASK_ARGS=("--task=$_task" "--work-dir=$WORK_DIR" "--arch=$ARCH")
  [[ -n "$2" ]] && TASK_ARGS+=("--slice=$2")
  case "$_task" in
    fetch_zlib|unpack_zlib|build_zlib)          TASK_ARGS+=("--zlib-version=$ZLIB_VERSION") ;;
    fetch_jpeg|unpack_jpeg|build_jpeg)          TASK_ARGS+=("--jpeg-version=$JPEG_VERSION") ;;
    fetch_openssl|unpack_openssl|build_openssl) TASK_ARGS+=("--openssl-version=$OPENSSL_VERSION") ;;
    fetch_qpdf|unpack_qpdf|build_qpdf|verify)   TASK_ARGS+=("--qpdf-version=$QPDF_VERSION") ;;
  esac
  # The unpack step patches, and verify checks that the fixes are in the binary.
  if [[ $QPDF_PATCHES -eq 0 ]]; then
    case "$_task" in
      unpack_qpdf|verify) TASK_ARGS+=("--no-patches") ;;
    esac
  fi
  if [[ "$_task" == "build_jpeg" && "$2" == "x86_64" && -n "$NASM_BIN" ]]; then
    TASK_ARGS+=("--nasm-bin=$NASM_BIN")
  fi
  if [[ "$_task" == "verify" ]]; then
    local _floor_args
    _floor_args="$(plat_floor_task_args)"
    [[ -n "$_floor_args" ]] && TASK_ARGS+=("$_floor_args")
  fi
}

PLAYLIST_STEPS=()
TOOLCHAIN_INPUTS=()

# add_step <task> <slice or ""> [--inputs P...] [--outputs P...]
add_step() {
  local _task="$1"
  local _slice="$2"
  shift 2
  local _inputs=()
  local _outputs=()
  local _bucket="in"
  local _arg
  for _arg in "$@"; do
    case "$_arg" in
      --inputs)  _bucket="in";  continue ;;
      --outputs) _bucket="out"; continue ;;
    esac
    if [[ "$_bucket" == "in" ]]; then _inputs+=("$_arg"); else _outputs+=("$_arg"); fi
  done

  # Every step re-enters this script, and replay identifies a step by its
  # command line rather than by the bytes of the tool it names. Editing a phase
  # would otherwise leave its stale product cached, so the script and the
  # platform layer it sources are inputs of every step.
  _inputs+=("$SCRIPT_PATH" "$SCRIPT_DIR/platform/platform.sh" "$SCRIPT_DIR/platform/darwin.sh" "$SCRIPT_DIR/platform/linux.sh")

  set_task_arguments "$_task" "$_slice"
  local _step="  {
    \"action\": \"execute\",
    \"tool\": \"$(json_escape "$SCRIPT_PATH")\",
    \"arguments\": $(json_string_array "${TASK_ARGS[@]}"),
    \"inputs\": $(json_string_array "${_inputs[@]}")"
  if [[ ${#_outputs[@]} -gt 0 ]]; then
    _step="${_step},
    \"outputs\": $(json_string_array "${_outputs[@]}")"
  fi
  _step="${_step}
  }"
  PLAYLIST_STEPS+=("$_step")
}

generate_playlist() { # <playlist file>
  local _playlist="$1"
  PLAYLIST_STEPS=()

  # The compiler files a toolchain upgrade changes: declaring them makes an
  # upgrade rebuild everything compiled with the previous one.
  TOOLCHAIN_INPUTS=()
  local _tool
  while IFS= read -r _tool; do
    [[ -n "$_tool" ]] && TOOLCHAIN_INPUTS+=("$_tool")
  done <<< "$(plat_toolchain_inputs)"
  local _tc=(${TOOLCHAIN_INPUTS[@]+"${TOOLCHAIN_INPUTS[@]}"})

  local _slice
  local _sp

  # zlib: all slices in one step (it builds in its source tree).
  add_step fetch_zlib  "" --outputs "$(zlib_tarball)"
  add_step unpack_zlib "" --inputs "$(zlib_tarball)" --outputs "$(zlib_src)/configure"
  add_step build_zlib  "" --inputs "$(zlib_src)/configure" ${_tc[@]+"${_tc[@]}"} \
                          --outputs "$DEPS_PREFIX/zlib/lib/libz.a" "$DEPS_PREFIX/zlib/include"

  # libjpeg-turbo and OpenSSL: one step per slice, so the slices build at the
  # same time, then a merge step when there is more than one. Each build
  # declares its include folder beside its library, so restoring the declared
  # outputs never yields a library without its headers.
  add_step fetch_jpeg  "" --outputs "$(jpeg_tarball)"
  add_step unpack_jpeg "" --inputs "$(jpeg_tarball)" --outputs "$(jpeg_src)/CMakeLists.txt"
  local _jpeg_libs=()
  for _slice in $SLICES; do
    _sp="$(_slice_prefix jpeg "$_slice")"
    local _nasm_input=()
    if [[ "$_slice" == "x86_64" && -n "$NASM_BIN" ]]; then
      _nasm_input=("$NASM_BIN")
    fi
    add_step build_jpeg "$_slice" \
      --inputs "$(jpeg_src)/CMakeLists.txt" ${_tc[@]+"${_tc[@]}"} ${_nasm_input[@]+"${_nasm_input[@]}"} \
      --outputs "$_sp/lib/libjpeg.a" "$_sp/include"
    _jpeg_libs+=("$_sp/lib/libjpeg.a" "$_sp/include")
  done
  if [[ $SLICE_COUNT -gt 1 ]]; then
    add_step merge_jpeg "" --inputs "${_jpeg_libs[@]}" \
      --outputs "$DEPS_PREFIX/jpeg/lib/libjpeg.a" "$DEPS_PREFIX/jpeg/include"
  fi

  add_step fetch_openssl  "" --outputs "$(openssl_tarball)"
  add_step unpack_openssl "" --inputs "$(openssl_tarball)" --outputs "$(openssl_src)/Configure"
  local _ssl_libs=()
  for _slice in $SLICES; do
    _sp="$(_slice_prefix openssl "$_slice")"
    add_step build_openssl "$_slice" \
      --inputs "$(openssl_src)/Configure" ${_tc[@]+"${_tc[@]}"} \
      --outputs "$_sp/lib/libssl.a" "$_sp/lib/libcrypto.a" "$_sp/include"
    _ssl_libs+=("$_sp/lib/libssl.a" "$_sp/lib/libcrypto.a" "$_sp/include")
  done
  if [[ $SLICE_COUNT -gt 1 ]]; then
    add_step merge_openssl "" --inputs "${_ssl_libs[@]}" \
      --outputs "$DEPS_PREFIX/openssl/lib/libssl.a" "$DEPS_PREFIX/openssl/lib/libcrypto.a" "$DEPS_PREFIX/openssl/include"
  fi

  add_step fetch_qpdf  "" --outputs "$(qpdf_tarball)"
  # Each patch is an input of the unpack step, which writes the patch stamp; the
  # stamp is an input of the build, so a patch change rebuilds qpdf.
  local _patch_inputs=()
  local _patch
  while IFS= read -r _patch; do
    [[ -n "$_patch" ]] && _patch_inputs+=("$_patch")
  done <<< "$(qpdf_patches)"
  add_step unpack_qpdf "" --inputs "$(qpdf_tarball)" ${_patch_inputs[@]+"${_patch_inputs[@]}"} \
                          --outputs "$(qpdf_src)/CMakeLists.txt" "$(qpdf_patch_stamp)"
  add_step build_qpdf  "" \
    --inputs "$(qpdf_src)/CMakeLists.txt" "$(qpdf_patch_stamp)" ${_tc[@]+"${_tc[@]}"} \
             "$DEPS_PREFIX/zlib/lib/libz.a" "$DEPS_PREFIX/zlib/include" \
             "$DEPS_PREFIX/jpeg/lib/libjpeg.a" "$DEPS_PREFIX/jpeg/include" \
             "$DEPS_PREFIX/openssl/lib/libcrypto.a" "$DEPS_PREFIX/openssl/include" \
    --outputs "$PREFIX/bin/qpdf"

  # No declared outputs: never cached, so the smoke tests run on every build.
  add_step verify "" --inputs "$PREFIX/bin/qpdf"

  /bin/mkdir -p "$(/usr/bin/dirname "$_playlist")" || fail "cannot create the playlist folder"
  {
    echo "["
    local _i
    local _last=$(( ${#PLAYLIST_STEPS[@]} - 1 ))
    for (( _i = 0; _i <= _last; _i++ )); do
      printf '%s' "${PLAYLIST_STEPS[_i]}"
      if [[ $_i -lt $_last ]]; then echo ","; else echo; fi
    done
    echo "]"
  } > "$_playlist" || fail "cannot write the playlist: $_playlist"
  echo "  Playlist written: $_playlist (${#PLAYLIST_STEPS[@]} steps)"
}

# replay expands ${VAR} in every path it is handed and treats an unresolvable
# one as an error, so a literal "${" in a build path would break the playlist.
_check_paths_for_variable_syntax() {
  local _p
  for _p in "$WORK_DIR" "$SCRIPT_PATH" "$NASM_BIN"; do
    case "$_p" in
      *'${'*) fail "path contains \${...}, which replay would try to expand: $_p" ;;
    esac
  done
}

# Finds replay. <method> is replay_bootstrap.sh's: "path" accepts only an
# installed replay (REPLAY_BIN, PATH, or one bootstrapped into ./tools before);
# auto, pkg and source install one into ./tools when there is none. <log> is
# where the bootstrap's messages go: a file when replay is only being looked
# for, empty (this script's stderr) when it was asked for and its installation
# should be seen. Not /dev/stderr: reopening it fails when stderr is a socket or
# under a sandbox, which would read as "no replay".
# Sets REPLAY_BIN; returns 1 when there is no usable replay.
_find_replay() { # <method> <log>
  local _bootstrap="$SCRIPT_DIR/replay_bootstrap.sh"
  [[ -f "$_bootstrap" ]] || return 1
  local _found
  if [[ -n "$2" ]]; then
    _found="$(/bin/bash "$_bootstrap" --min-version="$REPLAY_MIN_VERSION" \
              --tools-dir="$WORK_DIR/tools" --method="$1" 2>"$2")"
  else
    _found="$(/bin/bash "$_bootstrap" --min-version="$REPLAY_MIN_VERSION" \
              --tools-dir="$WORK_DIR/tools" --method="$1")"
  fi
  local _status=$?
  if [[ $_status -ne 0 || -z "$_found" || ! -x "$_found" ]]; then
    return 1
  fi
  REPLAY_BIN="$_found"
  return 0
}

build_with_replay() {
  resolve_versions
  plat_prepare_host
  print_versions
  # NASM is found or built here, before the playlist, so the x86_64
  # libjpeg-turbo step can be handed a concrete assembler and declare it.
  prepare_nasm
  _check_paths_for_variable_syntax

  local _playlist="$PREFIX/build-playlist.json"
  local _cache_dir="$WORK_DIR/.replay-cache"

  echo "=== Generating playlist ==="
  generate_playlist "$_playlist"

  # Stop at the first failure: a build is a dependency chain, and letting later
  # steps run against a half-built tree only buries the real error.
  local _args=(--stop-on-error)
  if [[ $REPLAY_CACHE -eq 1 ]]; then
    _args+=(--cache --cache-dir "$_cache_dir")
    [[ $REPLAY_CACHE_REFRESH -eq 1 ]] && _args+=(--cache-refresh)
  fi
  [[ $REPLAY_SERIAL -eq 1 ]] && _args+=(--serial)
  [[ $REPLAY_VERBOSE -eq 1 ]] && _args+=(--verbose)
  [[ $REPLAY_DRY_RUN -eq 1 ]] && _args+=(--dry-run)
  [[ -n "$REPLAY_MAX_TASKS" ]] && _args+=(--max-tasks "$REPLAY_MAX_TASKS")

  echo ""
  echo "=== Executing playlist ==="
  echo "  $REPLAY_BIN ${_args[*]} $_playlist"
  echo ""
  "$REPLAY_BIN" "${_args[@]}" "$_playlist"
  local _status=$?
  if [[ $_status -ne 0 ]]; then
    echo ""
    fail "Playlist execution failed (replay exit $_status)"
  fi
  if [[ $REPLAY_DRY_RUN -eq 1 ]]; then
    echo ""
    echo "Dry run only - nothing was built."
  fi
}

# ===================== MAIN =====================
if [[ -n "$TASK" ]]; then
  run_task
  exit $?
fi

# REPLAY_BIN is not cleared before the lookup: a REPLAY_BIN exported by the
# caller names the replay to use, and replay_bootstrap.sh reads it from the
# environment (clearing an exported variable would hand it an empty value).
case "$ENGINE" in
  replay)
    _find_replay "$REPLAY_BOOTSTRAP_METHOD" ""
    if [[ $? -ne 0 ]]; then
      /bin/rmdir "$WORK_DIR/tools" 2>/dev/null
      fail "--use-replay: no replay $REPLAY_MIN_VERSION or newer could be found or installed (--replay-bootstrap=$REPLAY_BOOTSTRAP_METHOD)"
    fi
    ;;
  auto)
    # Only an installed replay; installing one is what --use-replay is for.
    _find_replay path "$WORK_DIR/.replay-bootstrap.log"
    _status=$?
    # The bootstrap creates the tools folder even when it only looks; leave
    # none behind when nothing was ever installed there (rmdir keeps a
    # non-empty one).
    /bin/rmdir "$WORK_DIR/tools" 2>/dev/null
    if [[ $_status -ne 0 ]]; then
      # A REPLAY_BIN set by the caller is an explicit request: report why it
      # cannot be used instead of quietly building without replay.
      if [[ -n "$REPLAY_BIN" ]]; then
        /bin/cat "$WORK_DIR/.replay-bootstrap.log" 2>/dev/null
        fail "REPLAY_BIN=$REPLAY_BIN is not a usable replay $REPLAY_MIN_VERSION or newer (unset it to build without replay)"
      fi
      REPLAY_BIN=""
    fi
    ;;
  sequential) REPLAY_BIN="" ;;
  *) fail "Internal error: unknown engine $ENGINE" ;;
esac

if [[ -z "$REPLAY_BIN" ]] && [[ $REPLAY_DRY_RUN -eq 1 || $REPLAY_CACHE_REFRESH -eq 1 || $REPLAY_SERIAL -eq 1 || $REPLAY_VERBOSE -eq 1 || $REPLAY_CACHE -eq 0 || -n "$REPLAY_MAX_TASKS" ]]; then
  if [[ "$ENGINE" == "sequential" ]]; then
    fail "--no-replay cannot be combined with the --replay-* options"
  fi
  fail "the --replay-* options need replay, which is not installed$(plat_replay_install_hint)"
fi

_ensure_dir "$PREFIX"
_ensure_dir "$SOURCES_DIR"

if [[ -n "$REPLAY_BIN" ]]; then
  echo "Build engine: replay ($REPLAY_BIN)"
  build_with_replay
else
  if [[ "$ENGINE" == "auto" ]]; then
    echo "Build engine: sequential (no replay $REPLAY_MIN_VERSION or newer installed$(plat_replay_install_hint))"
  else
    echo "Build engine: sequential"
  fi
  build_sequential
fi
