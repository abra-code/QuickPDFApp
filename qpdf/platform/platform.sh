#!/bin/bash
# platform/platform.sh - the one place that asks which system this is.
#
# Sourced by build-qpdf-static.sh. It sets PLAT_NAME and sources the file that
# defines the plat_* functions for this system: platform/darwin.sh on macOS,
# platform/linux.sh on Linux. The build script calls only plat_* functions for
# what differs between the systems, never uname, so each system's behavior is in
# one file. Same layout as Python-Embedding's platform/ folder.
#
# The plat_* functions read the build's globals (ARCH, SLICES, DEPS_PREFIX, ...)
# and call its helpers (_check, _pdf_suite) where the build script defines them;
# each function's comment in the system file says which.

_plat_dir="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd)"
_plat_system="$(/usr/bin/uname -s)"
case "$_plat_system" in
    Darwin)
        PLAT_NAME="darwin"
        source "$_plat_dir/darwin.sh"
        ;;
    Linux)
        PLAT_NAME="linux"
        source "$_plat_dir/linux.sh"
        ;;
    *)
        printf 'FATAL: this build is not ported to %s (macOS and Linux only)\n' "$_plat_system" >&2
        exit 1
        ;;
esac
unset _plat_system _plat_dir
