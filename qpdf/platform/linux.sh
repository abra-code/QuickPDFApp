#!/bin/bash
# platform/linux.sh - the Linux side of build-qpdf-static.sh (sourced by
# platform/platform.sh). Linux builds one slice, for the machine it runs on
# (aarch64 or x86_64): no cross-compiling, no universal binaries.
#
# zlib, libjpeg-turbo and OpenSSL are linked statically, as on macOS. Taken from
# the system: glibc and the GNU C++ runtime (libstdc++, libgcc_s), which every
# Linux desktop installs. The glibc floor is Debian 13 (glibc 2.41), the same as
# Command Workshop and Python-Embedding on Linux: build on Debian 13, and check
# on every build that no symbol needs a newer glibc than GLIBC_FLOOR.

GLIBC_FLOOR="${GLIBC_FLOOR-2.41}"

# The shared libraries the binary may need. Anything else (a system libz.so,
# libjpeg.so, libssl.so or libcrypto.so above all) means a dependency was not
# linked statically.
LINUX_ALLOWED_NEEDED="libc.so.6 libm.so.6 libstdc++.so.6 libgcc_s.so.1 libpthread.so.0 libdl.so.2 librt.so.1 ld-linux-aarch64.so.1 ld-linux-x86-64.so.2"

_machine_arch() {
    /usr/bin/uname -m
}

plat_default_arch() {
    _machine_arch
}

plat_arch_help() {
    echo "this machine's architecture, $(_machine_arch) (the only one supported on Linux)"
}

plat_validate_arch() { # <arch>
    local _machine
    _machine="$(_machine_arch)"
    case "$1" in
        aarch64|x86_64) ;;
        *)
            echo "❌ Error: --arch must be aarch64 or x86_64 on Linux (got \"$1\")"
            return 1
            ;;
    esac
    if [[ "$1" != "$_machine" ]]; then
        echo "❌ Error: this $_machine machine cannot build for $1; Linux builds are native only"
        return 1
    fi
    return 0
}

plat_target_archs() { # <arch> -> the slices to build
    echo "$1"
}

plat_cpu_count() {
    /usr/bin/nproc
}

plat_find_cmake() {
    local _candidate
    for _candidate in /usr/bin/cmake /usr/local/bin/cmake; do
        if [[ -x "$_candidate" ]]; then
            echo "$_candidate"
            return 0
        fi
    done
    return 1
}

plat_file_size() { # <file>
    /usr/bin/stat -c %s "$1" 2>/dev/null
}

# Appended to "no replay installed" messages: how to get one. replay_bootstrap.sh
# installs replay on macOS only.
plat_replay_install_hint() {
    echo "; build one with build-linux.sh in a clone of https://github.com/abra-code/replay"
}

# Extra arguments a replay step that checks the binary is handed: the floor it
# checks against.
plat_floor_task_args() {
    echo "--glibc-floor=$GLIBC_FLOOR"
}

# The compiler files a toolchain upgrade changes, one per line, for replay to
# declare as inputs of every compiling step: what /usr/bin/cc and /usr/bin/c++
# resolve to (Debian's alternatives point them at the versioned gcc and g++).
plat_toolchain_inputs() {
    local _tool
    local _real
    for _tool in /usr/bin/cc /usr/bin/c++; do
        _real="$(/usr/bin/readlink -f "$_tool" 2>/dev/null)"
        if [[ -n "$_real" && -f "$_real" ]]; then
            echo "$_real"
        fi
    done
}

plat_glibc_floor_option() { # <value>
    if ! [[ "$1" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        echo "❌ Error: --glibc-floor must be a version such as 2.41, not \"$1\""
        return 1
    fi
    GLIBC_FLOOR="$1"
    return 0
}

# Sets HOST_ARCH. Nothing to announce: a Linux build is always native. Also
# validates GLIBC_FLOOR, which may come from the environment rather than from
# --glibc-floor, before the long build rather than at the smoke tests.
plat_prepare_host() {
    HOST_ARCH="$(_machine_arch)"
    plat_glibc_floor_option "$GLIBC_FLOOR" || exit 1
}

# --- compiler flags per slice -------------------------------------------------

plat_c_arch_flags() { # <slice> -> extra CFLAGS for configure-based builds (zlib)
    echo ""
}

# Sets PLAT_CMAKE_ARGS. Position-independent code: the static libraries are
# linked into qpdf, which Debian's gcc builds as a position-independent
# executable by default.
plat_cmake_arch_args() { # <slices>
    PLAT_CMAKE_ARGS=("-DCMAKE_POSITION_INDEPENDENT_CODE=ON")
}

plat_openssl_target() { # <slice>
    case "$1" in
        aarch64) echo "linux-aarch64" ;;
        x86_64)  echo "linux-x86_64" ;;
        *) return 1 ;;
    esac
}

plat_openssl_args() {
    PLAT_OPENSSL_ARGS=()
}

# Never called: Linux builds a single slice.
plat_merge_static_lib() { # <output> <input>...
    echo "❌ Internal error: nothing to merge on Linux (one architecture per build)"
    return 1
}

# --- smoke tests ----------------------------------------------------------------
# These run inside the build script's smoke-test section and call its _check
# and _pdf_suite helpers; they read ARCH.

_elf_machine_matches() { # <binary> <arch>
    local _header
    _header="$(/usr/bin/readelf -h "$1" 2>/dev/null)"
    case "$2" in
        aarch64) case "$_header" in *"Machine:"*AArch64*) return 0 ;; esac ;;
        x86_64)  case "$_header" in *"Machine:"*X86-64*) return 0 ;; esac ;;
    esac
    return 1
}

_elf_needed() { # <binary> -> one NEEDED library per line
    /usr/bin/readelf -d "$1" 2>/dev/null | /usr/bin/sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'
}

_elf_needs_only_allowed() { # <binary>
    local _needed
    _needed="$(_elf_needed "$1")"
    if [[ -z "$_needed" ]]; then
        echo "    no NEEDED entries read"
        return 1
    fi
    local _lib
    local _bad=""
    for _lib in $_needed; do
        case " $LINUX_ALLOWED_NEEDED " in
            *" $_lib "*) ;;
            *) _bad="$_bad $_lib" ;;
        esac
    done
    if [[ -n "$_bad" ]]; then
        echo "    not allowed:$_bad"
        return 1
    fi
    return 0
}

_elf_has_no_rpath() { # <binary>
    local _dynamic
    _dynamic="$(/usr/bin/readelf -d "$1" 2>/dev/null)"
    if [[ -z "$_dynamic" ]]; then
        echo "    no dynamic section read"
        return 1
    fi
    case "$_dynamic" in
        *"(RPATH)"*|*"(RUNPATH)"*) return 1 ;;
    esac
    return 0
}

_elf_highest_symbol_version() { # <binary> <prefix such as GLIBC or GLIBCXX>
    /usr/bin/objdump -T "$1" 2>/dev/null \
        | /usr/bin/grep -o "$2_[0-9][0-9.]*" \
        | /usr/bin/sed "s/^$2_//" \
        | /usr/bin/sort -uV \
        | /usr/bin/tail -1
}

_elf_within_glibc_floor() { # <binary>
    local _highest
    _highest="$(_elf_highest_symbol_version "$1" GLIBC)"
    if [[ -z "$_highest" ]]; then
        echo "    no GLIBC symbol versions read"
        return 1
    fi
    local _top
    _top="$(printf '%s\n%s\n' "$GLIBC_FLOOR" "$_highest" | /usr/bin/sort -V | /usr/bin/tail -1)"
    if [[ "$_top" != "$GLIBC_FLOOR" ]]; then
        echo "    needs glibc $_highest, floor is $GLIBC_FLOOR"
        return 1
    fi
    return 0
}

# Static inspection of the ELF file.
plat_inspect_binary() { # <binary>
    _check "ELF machine is $ARCH" _elf_machine_matches "$1" "$ARCH"
    _check "Only glibc and the C++ runtime are shared (zlib, libjpeg, OpenSSL static)" _elf_needs_only_allowed "$1"
    _check "No RPATH or RUNPATH" _elf_has_no_rpath "$1"
    _check "Needs glibc $GLIBC_FLOOR or older" _elf_within_glibc_floor "$1"
}

# One slice, native to this machine.
plat_run_smoke_suites() {
    _pdf_suite "" native
}

# --- final report -----------------------------------------------------------------

plat_print_linkage() { # <binary>
    echo "Shared libraries (NEEDED):"
    local _lib
    for _lib in $(_elf_needed "$1"); do
        echo "    $_lib"
    done
    echo "Highest glibc symbol version  : $(_elf_highest_symbol_version "$1" GLIBC) (floor $GLIBC_FLOOR)"
    echo "Highest libstdc++ symbol version: $(_elf_highest_symbol_version "$1" GLIBCXX)"
}

plat_final_notes() {
    return 0
}
