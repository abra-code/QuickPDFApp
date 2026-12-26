#!/bin/bash
# platform/darwin.sh - the macOS side of build-qpdf-static.sh (sourced by
# platform/platform.sh). macOS builds one or two slices, arm64 and x86_64,
# with clang cross-compiling either way, and merges them with lipo into a
# universal binary. bash 3.2 syntax only: /bin/bash on macOS is 3.2.57.

# Oldest macOS the binary runs on; also exported for builds that read it from
# the environment (zlib's configure).
DEPLOYMENT_TARGET="11.0"
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"

# Rosetta state, set by plat_prepare_host.
ROSETTA_OK=0

plat_default_arch() {
    echo "universal"
}

plat_arch_help() {
    echo "universal, arm64, or x86_64 (default: universal)"
}

plat_validate_arch() { # <arch>
    case "$1" in
        universal|arm64|x86_64) return 0 ;;
    esac
    echo "❌ Error: --arch must be arm64, x86_64 or universal"
    return 1
}

plat_target_archs() { # <arch> -> the slices to build, space-separated
    if [[ "$1" == "universal" ]]; then
        echo "arm64 x86_64"
    else
        echo "$1"
    fi
}

plat_cpu_count() {
    /usr/sbin/sysctl -n hw.logicalcpu
}

plat_find_cmake() {
    local _candidate
    for _candidate in /Applications/CMake.app/Contents/bin/cmake /usr/local/bin/cmake /opt/homebrew/bin/cmake; do
        if [[ -x "$_candidate" ]]; then
            echo "$_candidate"
            return 0
        fi
    done
    return 1
}

plat_file_size() { # <file>
    /usr/bin/stat -f %z "$1" 2>/dev/null
}

plat_glibc_floor_option() { # <value> (accepted and ignored: no glibc on macOS)
    return 0
}

# Appended to "no replay installed" messages: how to get one.
plat_replay_install_hint() {
    echo "; --use-replay installs one into ./tools"
}

# Extra arguments a replay step that checks the binary is handed (none: no
# glibc floor on macOS, and an unused value would only change the steps' cache
# identity).
plat_floor_task_args() {
    return 0
}

# The compiler files a toolchain upgrade changes, one per line, for replay to
# declare as inputs of every compiling step: the real clang behind the
# /usr/bin/clang stub, which does not change when Xcode does.
plat_toolchain_inputs() {
    local _clang
    _clang="$(/usr/bin/xcrun --find clang 2>/dev/null)"
    if [[ -n "$_clang" && -f "$_clang" ]]; then
        echo "$_clang"
    fi
}

# --- Rosetta ----------------------------------------------------------------
# Building an x86_64 slice needs no Rosetta: clang cross-compiles, and the NASM
# assembler is built for the host. Rosetta only decides whether this host can
# EXECUTE an x86_64 binary, which is what the smoke tests need to exercise the
# x86_64 slice functionally rather than just inspect it.

_rosetta_available() {
    /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null
    return $?
}

_rosetta_instructions() {
    # $1 = indent, so the block lines up with whatever notice introduces it.
    local _i="${1:-        }"
    echo "${_i}Rosetta lets this Apple silicon host run x86_64 binaries. Install it with:"
    echo "${_i}    sudo softwareupdate --install-rosetta --agree-to-license"
    echo "${_i}The build itself does not need it; only the x86_64 functional tests do."
}

# Sets HOST_ARCH and ROSETTA_OK, and prints the "no Rosetta" notice before the
# build starts. Reads ARCH.
plat_prepare_host() {
    HOST_ARCH="$(/usr/bin/uname -m)"
    ROSETTA_OK=0
    if [[ "$HOST_ARCH" == "arm64" ]]; then
        _rosetta_available
        if [[ $? -eq 0 ]]; then
            ROSETTA_OK=1
        fi
    fi

    if [[ "$HOST_ARCH" == "arm64" && "$ARCH" != "arm64" && $ROSETTA_OK -eq 0 ]]; then
        echo "NOTE: Rosetta is not installed on this arm64 host."
        echo "      The x86_64 slice will still be built and linked, but it cannot be executed"
        echo "      here, so its functional smoke tests will be skipped."
        _rosetta_instructions "      "
        echo ""
    fi
}

# --- compiler flags per slice -------------------------------------------------

plat_c_arch_flags() { # <slice> -> extra CFLAGS for configure-based builds (zlib)
    echo "-arch $1 -mmacosx-version-min=$DEPLOYMENT_TARGET"
}

# Sets PLAT_CMAKE_ARGS to the CMake flags that select the architectures and the
# minimum OS. <slices> is one slice, or several separated by ";" (qpdf builds
# all slices in one CMake run).
plat_cmake_arch_args() { # <slices>
    PLAT_CMAKE_ARGS=(
        "-DCMAKE_OSX_ARCHITECTURES=$1"
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET"
    )
}

plat_openssl_target() { # <slice>
    case "$1" in
        arm64)  echo "darwin64-arm64-cc" ;;
        x86_64) echo "darwin64-x86_64-cc" ;;
        *) return 1 ;;
    esac
}

# Sets PLAT_OPENSSL_ARGS to the extra Configure arguments for this system.
plat_openssl_args() {
    PLAT_OPENSSL_ARGS=("-mmacosx-version-min=$DEPLOYMENT_TARGET")
}

# Combines one static library per slice into one universal library.
plat_merge_static_lib() { # <output> <input>...
    local _out="$1"
    shift
    /usr/bin/lipo -create "$@" -output "$_out"
    return $?
}

# --- smoke tests ----------------------------------------------------------------
# These run inside the build script's smoke-test section and call its _check
# and _pdf_suite helpers; they read ARCH, HOST_ARCH and ROSETTA_OK.

_binary_has_arch() { # <binary> <arch>
    local _archs
    _archs="$(/usr/bin/lipo -archs "$1" 2>/dev/null)"
    case " $_archs " in
        *" $2 "*) return 0 ;;
    esac
    return 1
}

_binary_has_no_dependency_dylibs() { # <binary>
    local _deps
    # Skip the first line: it is the binary's own path, which is not a
    # dependency and may contain any of the names below. A universal binary
    # prints a header line per slice; those name the binary too, and are
    # skipped by the "(architecture" filter.
    _deps="$(/usr/bin/otool -L "$1" 2>/dev/null | /usr/bin/tail -n +2 | /usr/bin/grep -v '(architecture ')"
    if [[ -z "$_deps" ]]; then
        return 1
    fi
    case "$_deps" in
        *libz.*dylib*|*libjpeg*dylib*|*libssl*dylib*|*libcrypto*dylib*) return 1 ;;
    esac
    return 0
}

# Static inspection: always possible, whatever this host can execute.
plat_inspect_binary() { # <binary>
    local _slice
    for _slice in $SLICES; do
        _check "Binary contains $_slice" _binary_has_arch "$1" "$_slice"
    done
    _check "No dependency dylibs (zlib, libjpeg, OpenSSL)" _binary_has_no_dependency_dylibs "$1"
}

# Runs the functional suite once per slice this host can execute.
plat_run_smoke_suites() {
    # Native slice: a universal binary always has one; a single-arch binary
    # only if it was built for this host, or can be emulated.
    local _prefix=()
    local _can_run=1
    if [[ "$ARCH" == "universal" || "$ARCH" == "$HOST_ARCH" ]]; then
        _prefix=()
    elif [[ "$ARCH" == "x86_64" && $ROSETTA_OK -eq 1 ]]; then
        _prefix=(/usr/bin/arch -x86_64)
        echo "  NOTE: this is an x86_64 build on an $HOST_ARCH host; testing it under Rosetta."
    else
        _can_run=0
    fi

    if [[ $_can_run -eq 1 ]]; then
        _pdf_suite "" native ${_prefix[@]+"${_prefix[@]}"}
    else
        echo "  NOTE: this $HOST_ARCH host cannot execute an $ARCH binary, so the functional"
        echo "        tests were skipped. The binary was built, linked and inspected above."
        if [[ "$ARCH" == "x86_64" && "$HOST_ARCH" == "arm64" ]]; then
            _rosetta_instructions
        else
            echo "        Run the build's smoke tests on an $ARCH host to verify it."
        fi
    fi

    # Second slice of a universal binary: needs emulation, since only one of the
    # two slices is ever native to this host.
    if [[ "$ARCH" == "universal" && "$HOST_ARCH" == "arm64" ]]; then
        if [[ $ROSETTA_OK -eq 1 ]]; then
            echo "  --- x86_64 slice, under Rosetta ---"
            _pdf_suite " [x86_64]" x86_64 /usr/bin/arch -x86_64
        else
            echo "  NOTE: the x86_64 slice is present and fully linked, but was not executed:"
            echo "        Rosetta is not installed, so only the arm64 slice was tested here."
            _rosetta_instructions
        fi
    elif [[ "$ARCH" == "universal" && "$HOST_ARCH" == "x86_64" ]]; then
        echo "  NOTE: the arm64 slice is present and fully linked, but an Intel host cannot"
        echo "        execute it; only the x86_64 slice was tested here."
    fi
}

# --- final report -----------------------------------------------------------------

plat_print_linkage() { # <binary>
    echo "Linked libraries:"
    /usr/bin/otool -L "$1" 2>/dev/null || echo "otool not available"
}

# Repeated here on purpose: the same notice is printed before the build, but
# thousands of compiler lines scroll past in between.
plat_final_notes() {
    if [[ "$HOST_ARCH" == "arm64" && "$ARCH" != "arm64" && $ROSETTA_OK -eq 0 ]]; then
        echo ""
        echo "NOTE: the x86_64 slice was built and linked but never executed, because"
        echo "      Rosetta is not installed on this arm64 host."
        _rosetta_instructions "      "
        echo "      After installing it, re-run this script to test the x86_64 slice."
    fi
}
