#!/bin/bash
# ================================================
# Build qpdf + dependencies statically, on macOS or Linux.
#   macOS: arm64, x86_64, or universal (both, merged with lipo)
#   Linux: this machine's architecture (aarch64 or x86_64)
# zlib, libjpeg-turbo and OpenSSL are built from source and linked statically.
# Versions default to "auto" (latest stable via GitHub API).
# What differs between the systems lives in platform/darwin.sh and
# platform/linux.sh; this script calls only their plat_* functions.
# ================================================

SCRIPT_DIR="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$SCRIPT_DIR" || ! -f "$SCRIPT_DIR/platform/platform.sh" ]]; then
  echo "❌ platform/platform.sh not found beside this script"
  exit 1
fi
source "$SCRIPT_DIR/platform/platform.sh"

ZLIB_VERSION="auto"
JPEG_VERSION="auto"
OPENSSL_VERSION="auto"
QPDF_VERSION="auto"
NASM_VERSION="auto"
ARCH="$(plat_default_arch)"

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
  --help                       Show this help message

Examples:
  $0
  $0 --arch=arm64
  $0 --qpdf-version=12.4.4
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
    *)
      echo "Unknown option: $1"
      show_help
      ;;
  esac
  shift
done

plat_validate_arch "$ARCH" || exit 1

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
if [[ $SLICE_COUNT -eq 0 ]]; then
  echo "❌ Internal error: no architectures to build for --arch=$ARCH"
  exit 1
fi

PREFIX="$(pwd)/qpdf-static-$ARCH"
BUILD_JOBS="$(plat_cpu_count)"
if ! [[ "$BUILD_JOBS" =~ ^[0-9]+$ ]] || [[ "$BUILD_JOBS" -lt 1 ]]; then
  BUILD_JOBS=2
fi

mkdir -p sources "$PREFIX"
cd sources
if [[ $? -ne 0 ]]; then echo "❌ Cannot enter $(pwd)/sources"; exit 1; fi
SOURCES_DIR="$(pwd)"

# CMake detection
CMAKE="$(plat_find_cmake)"
if [[ -z "$CMAKE" ]]; then
  echo "❌ CMake not found. Please install CMake first."
  exit 1
fi

echo "Using CMake: $CMAKE"

# ===================== DOWNLOAD FUNCTION =====================
download() {
    local url=$1
    local output=$2
    echo "⬇️  Downloading: $output"

    local i
    local size
    for i in {1..3}; do
        /usr/bin/curl -L --fail --silent --show-error -o "$output" "$url"
        if [[ $? -eq 0 ]]; then
            size="$(plat_file_size "$output")"
            [[ "$size" =~ ^[0-9]+$ ]] || size=0
            echo "   ✓ Downloaded ($((size/1024)) KB)"
            return 0
        else
            echo "   ⚠️  Attempt $i failed. Retrying..."
            sleep 2
        fi
    done
    # A partial file would otherwise pass the "already downloaded" test of the
    # next run, or of a fallback URL, and fail only at extraction.
    /bin/rm -f "$output"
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

# ===================== RESOLVE VERSIONS =====================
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

# ===================== HOST CAPABILITY =====================
# Sets HOST_ARCH (and on macOS ROSETTA_OK), and announces what this host cannot
# test before the long build starts.
plat_prepare_host

echo "=== Building qpdf $QPDF_VERSION ($ARCH) statically ==="
echo "Using versions:"
echo "   zlib             : $ZLIB_VERSION"
echo "   libjpeg-turbo    : $JPEG_VERSION"
echo "   OpenSSL          : $OPENSSL_VERSION"
echo "   qpdf             : $QPDF_VERSION"
echo ""

# ===================== DOWNLOAD SOURCES =====================
echo "=== Downloading sources ==="

# zlib.net keeps every release under fossils/; GitHub carries the same tarball
# as a release asset, and is the only one of the two reachable from build
# machines whose network allows GitHub alone.
if [[ ! -f "zlib-${ZLIB_VERSION}.tar.gz" ]]; then
  download "https://zlib.net/fossils/zlib-${ZLIB_VERSION}.tar.gz" "zlib-${ZLIB_VERSION}.tar.gz"
  if [[ $? -ne 0 ]]; then
    echo "   Trying the GitHub release instead"
    download "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz" \
             "zlib-${ZLIB_VERSION}.tar.gz" || exit 1
  fi
fi
[[ ! -f "libjpeg-turbo-${JPEG_VERSION}.tar.gz" ]] && \
  { download "https://github.com/libjpeg-turbo/libjpeg-turbo/archive/refs/tags/${JPEG_VERSION}.tar.gz" \
             "libjpeg-turbo-${JPEG_VERSION}.tar.gz" || exit 1; }
[[ ! -f "openssl-${OPENSSL_VERSION}.tar.gz" ]] && \
  { download "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" \
             "openssl-${OPENSSL_VERSION}.tar.gz" || exit 1; }
[[ ! -f "qpdf-${QPDF_VERSION}.tar.gz" ]] && \
  { download "https://github.com/qpdf/qpdf/releases/download/v${QPDF_VERSION}/qpdf-${QPDF_VERSION}.tar.gz" \
             "qpdf-${QPDF_VERSION}.tar.gz" || exit 1; }

# ===================== NASM (for x86_64 libjpeg-turbo SIMD) =====================
# The assembler runs on the BUILD machine, so it has to be native to the host.
# The prebuilt macOS binaries on nasm.us are x86_64-only and therefore need
# Rosetta, which is absent on recent macOS releases on Apple silicon. Build nasm
# from source instead: nasm is a cross-assembler, so a host-native build emits
# x86_64 objects for the x86_64 slice without any emulation.
NASM_BIN=""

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
  mkdir -p "$_src_root"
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
    cd "$SOURCES_DIR"
    return 1
  fi
  /usr/bin/make -j$BUILD_JOBS nasm >> "$_log" 2>&1
  if [[ $? -ne 0 ]]; then
    echo "   WARNING: NASM build failed - see $_log"
    cd "$SOURCES_DIR"
    return 1
  fi
  cd "$SOURCES_DIR"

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

if [[ $NEEDS_NASM -eq 1 ]]; then
  _find_or_build_nasm
  if [[ -n "$NASM_BIN" ]]; then
    echo "   NASM: $NASM_BIN ($("$NASM_BIN" -v 2>/dev/null))"
  else
    echo "   WARNING: NASM unavailable - the x86_64 libjpeg-turbo slice will be built without SIMD"
  fi
fi

# ===================== EXTRACT =====================
echo "=== Extracting archives ==="

[[ ! -d "zlib-${ZLIB_VERSION}" ]] && \
  { /usr/bin/tar -xzf "zlib-${ZLIB_VERSION}.tar.gz" || { echo "❌ Failed to extract zlib"; exit 1; }; }
[[ ! -d "libjpeg-turbo-${JPEG_VERSION}" ]] && \
  { /usr/bin/tar -xzf "libjpeg-turbo-${JPEG_VERSION}.tar.gz" || { echo "❌ Failed to extract libjpeg-turbo"; exit 1; }; }
[[ ! -d "openssl-${OPENSSL_VERSION}" ]] && \
  { /usr/bin/tar -xzf "openssl-${OPENSSL_VERSION}.tar.gz" || { echo "❌ Failed to extract OpenSSL"; exit 1; }; }
[[ ! -d "qpdf-${QPDF_VERSION}" ]] && \
  { /usr/bin/tar -xzf "qpdf-${QPDF_VERSION}.tar.gz" || { echo "❌ Failed to extract qpdf"; exit 1; }; }

echo "=== Building dependencies ==="

DEPS_PREFIX="$PREFIX/deps"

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
echo "🔨 Building zlib ${ZLIB_VERSION}..."
cd "zlib-${ZLIB_VERSION}"
if [[ $? -ne 0 ]]; then echo "❌ zlib source folder missing"; exit 1; fi

_zlib_clean() {
  # Object files left behind by an aborted run carry the wrong architecture and
  # make would consider them up to date, so start every slice from scratch.
  if [[ -f Makefile ]]; then
    /usr/bin/make distclean > /dev/null 2>&1
  fi
}

for _slice in $SLICES; do
  _zlib_clean
  # -O3 explicitly: zlib's configure adds its default -O3 only when CFLAGS is
  # unset, so passing any CFLAGS would otherwise build it unoptimized.
  CFLAGS="-O3 -fPIC $(plat_c_arch_flags "$_slice")" \
    ./configure --static --prefix="$(_slice_prefix zlib "$_slice")"
  if [[ $? -ne 0 ]]; then echo "❌ zlib $_slice configure failed"; exit 1; fi
  /usr/bin/make -j$BUILD_JOBS && /usr/bin/make install
  if [[ $? -ne 0 ]]; then echo "❌ zlib $_slice build failed"; exit 1; fi
done
_merge_slices zlib libz.a || exit 1

cd ..

# ===================== LIBJPEG-TURBO =====================
echo "🔨 Building libjpeg-turbo ${JPEG_VERSION}..."
cd "libjpeg-turbo-${JPEG_VERSION}"
if [[ $? -ne 0 ]]; then echo "❌ libjpeg-turbo source folder missing"; exit 1; fi

_jpeg_build() {
  # $1 = build dir, $2 = slice, $3 = install prefix, remaining args = extra CMake flags
  local _dir="$1" _arch="$2" _prefix="$3"
  shift 3
  plat_cmake_arch_args "$_arch"
  # CMAKE_INSTALL_LIBDIR=lib: libjpeg-turbo would install into lib64 on 64-bit
  # Linux, and the qpdf step below names lib/libjpeg.a.
  "$CMAKE" -B "$_dir" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$_prefix" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    "${PLAT_CMAKE_ARGS[@]}" \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
    "$@"
  if [[ $? -ne 0 ]]; then
    echo "❌ libjpeg-turbo $_arch CMake configure failed"
    return 1
  fi
  "$CMAKE" --build "$_dir" -j$BUILD_JOBS
  if [[ $? -ne 0 ]]; then
    echo "❌ libjpeg-turbo $_arch build failed"
    return 1
  fi
  "$CMAKE" --install "$_dir"
  if [[ $? -ne 0 ]]; then
    echo "❌ libjpeg-turbo $_arch install failed"
    return 1
  fi
  return 0
}

for _slice in $SLICES; do
  # x86_64: the SIMD kernels are NASM sources, so they need a runnable
  # assembler. arm64/aarch64 SIMD uses Neon intrinsics, no assembler needed.
  # An array keeps a NASM path with spaces as one argument. WITH_SIMD is set
  # explicitly because a cached WITH_SIMD=0 from an earlier run without NASM
  # would otherwise stick in the build folder's CMakeCache.txt. One build folder
  # per slice: a CMake cache from another architecture must not be reused.
  JPEG_SIMD_FLAGS=()
  if [[ "$_slice" == "x86_64" && -n "$NASM_BIN" ]]; then
    JPEG_SIMD_FLAGS=("-DWITH_SIMD=1" "-DCMAKE_ASM_NASM_COMPILER=$NASM_BIN")
  elif [[ "$_slice" == "x86_64" ]]; then
    JPEG_SIMD_FLAGS=("-DWITH_SIMD=0")
  fi
  _jpeg_build "build-$_slice" "$_slice" "$(_slice_prefix jpeg "$_slice")" \
    ${JPEG_SIMD_FLAGS[@]+"${JPEG_SIMD_FLAGS[@]}"}
  if [[ $? -ne 0 ]]; then exit 1; fi
done
_merge_slices jpeg libjpeg.a || exit 1

cd ..

# ===================== OPENSSL =====================
echo "🔨 Building OpenSSL ${OPENSSL_VERSION}..."
cd "openssl-${OPENSSL_VERSION}"
if [[ $? -ne 0 ]]; then echo "❌ OpenSSL source folder missing"; exit 1; fi
OPENSSL_SRC="$(pwd)"

_openssl_build() {
  local _target="$1" _prefix="$2" _dir="$3"

  # Out-of-tree build, one directory per architecture. Building both slices in
  # the source tree meant make saw leftover objects of the other architecture as
  # up to date and ar's "qc" appended them, yielding a fat libapps.a/libcrypto.a
  # whose wrong-arch members then failed to link.
  mkdir -p "$OPENSSL_SRC/$_dir"
  cd "$OPENSSL_SRC/$_dir"
  if [[ $? -ne 0 ]]; then echo "❌ OpenSSL build directory unavailable: $OPENSSL_SRC/$_dir"; exit 1; fi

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
  # step below and the legacy-provider check name lib/libcrypto.a.
  plat_openssl_args
  /usr/bin/perl "$OPENSSL_SRC/Configure" "$_target" no-shared no-module no-tests no-apps no-docs \
    ${PLAT_OPENSSL_ARGS[@]+"${PLAT_OPENSSL_ARGS[@]}"} \
    --prefix="$_prefix" --openssldir="$_prefix" --libdir=lib
  if [[ $? -ne 0 ]]; then echo "❌ OpenSSL Configure failed ($_target)"; exit 1; fi

  /usr/bin/make -j$BUILD_JOBS
  if [[ $? -ne 0 ]]; then echo "❌ OpenSSL make failed ($_target)"; exit 1; fi

  /usr/bin/make install_sw
  if [[ $? -ne 0 ]]; then echo "❌ OpenSSL install failed ($_target)"; exit 1; fi

  # Fail loudly if the legacy provider did not get linked in - otherwise the
  # breakage only surfaces much later, as a runtime error on RC4 files.
  local _legacy_syms
  _legacy_syms="$(/usr/bin/nm "$_prefix/lib/libcrypto.a" 2>/dev/null | /usr/bin/grep -c "ossl_legacy_provider_init")"
  if [[ "$_legacy_syms" == "0" || -z "$_legacy_syms" ]]; then
    echo "❌ OpenSSL built without a built-in legacy provider ($_target) - qpdf could not read RC4/AES-128 PDFs"
    exit 1
  fi

  cd "$OPENSSL_SRC"
}

for _slice in $SLICES; do
  _target="$(plat_openssl_target "$_slice")"
  if [[ -z "$_target" ]]; then echo "❌ No OpenSSL target for $_slice"; exit 1; fi
  _openssl_build "$_target" "$(_slice_prefix openssl "$_slice")" "build-$_slice"
done
_merge_slices openssl libssl.a libcrypto.a || exit 1

cd ..

# ===================== QPDF =====================
echo "🔨 Building qpdf ${QPDF_VERSION}..."
cd "qpdf-${QPDF_VERSION}"
if [[ $? -ne 0 ]]; then echo "❌ qpdf source folder missing"; exit 1; fi

# Per-arch build dir: a CMake cache from a run with different architectures must
# not be reused, since stale objects of the wrong arch link but do not lipo.
QPDF_BUILD_DIR="build-$ARCH"
mkdir -p "$QPDF_BUILD_DIR"
cd "$QPDF_BUILD_DIR"
if [[ $? -ne 0 ]]; then echo "❌ qpdf build directory unavailable: $QPDF_BUILD_DIR"; exit 1; fi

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
NO_PKGCONFIG_DIR="$DEPS_PREFIX/no-pkgconfig"
mkdir -p "$NO_PKGCONFIG_DIR"
/bin/rm -f CMakeCache.txt
plat_cmake_arch_args "$CMAKE_ARCHS"
PKG_CONFIG_LIBDIR="$NO_PKGCONFIG_DIR" PKG_CONFIG_PATH="" \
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

if [[ $? -ne 0 ]]; then echo "❌ qpdf CMake failed"; exit 1; fi

echo "   Building qpdf (this may take several minutes)..."
/usr/bin/make -j$BUILD_JOBS
if [[ $? -ne 0 ]]; then echo "❌ qpdf make failed"; exit 1; fi

/usr/bin/make install
if [[ $? -ne 0 ]]; then echo "❌ qpdf install failed"; exit 1; fi

# ===================== SMOKE TESTS =====================
echo ""
echo "=== Running smoke tests ==="

QPDF_BIN="$PREFIX/bin/qpdf"
# An explicit template: a bare "mktemp -d" on macOS ignores TMPDIR and always
# uses the per-user /var/folders directory.
SMOKE_TMP="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/qpdf-smoke.XXXXXX")"
if [[ $? -ne 0 || -z "$SMOKE_TMP" || ! -d "$SMOKE_TMP" ]]; then
    echo "❌ Could not create a temporary directory for the smoke tests (mktemp -d failed; check TMPDIR)"
    exit 1
fi
trap '/bin/rm -rf "$SMOKE_TMP"' EXIT

_pass=0; _fail=0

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

# --- Static inspection of the binary (always possible) ---
plat_inspect_binary "$QPDF_BIN"

# --- Test fixture ---
# qpdf --empty writes a document with zero pages, and qpdf itself rejects such a
# file ("file does not contain any pages"), so the page-level tests need a real
# one-page PDF. The xref offsets below are exact, so --check on this fixture is
# warning-free: any complaint in the tests comes from the binary, not the input.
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

# --- Functional suite, runnable once per executable slice ---
# $1 labels the tests, $2 names a private output dir, the rest is an optional
# command prefix ("/usr/bin/arch -x86_64" to reach the x86_64 slice of a fat
# binary). An empty prefix expands to nothing and runs the native slice.
_pdf_suite() {
    local _label="$1" _tag="$2"; shift 2
    local _d="$SMOKE_TMP/$_tag"
    mkdir -p "$_d"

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
}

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

# ===================== FINAL REPORT =====================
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
