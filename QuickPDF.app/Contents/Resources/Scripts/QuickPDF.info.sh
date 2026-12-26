#!/bin/bash
# QuickPDF.info.sh - Show detailed PDF info in an output window

source "${OMC_APP_BUNDLE_PATH}/Contents/Resources/Scripts/lib.QuickPDF.sh"

selected_path="$OMC_ACTIONUI_TABLE_10_COLUMN_2_VALUE"

if [ -z "$selected_path" ]; then
    echo "No file selected"
    exit 0
fi

if [ ! -e "$selected_path" ]; then
    echo "File does not exist: $selected_path"
    exit 0
fi

size_bytes="$(file_size "$selected_path")"
if [ "$QUICKPDF_SYSTEM" = "macos" ]; then
    created="$(/usr/bin/stat -f "%SB" "$selected_path" 2>/dev/null)"
    modified="$(/usr/bin/stat -f "%Sm" "$selected_path" 2>/dev/null)"
else
    # GNU stat prints nanoseconds and the zone ("2026-12-26 06:38:01.123456789
    # -0500"); keep the date and time. A file system that records no creation
    # time gives "-".
    created="$(/usr/bin/stat -c %w "$selected_path" 2>/dev/null)"
    modified="$(/usr/bin/stat -c %y "$selected_path" 2>/dev/null)"
    created="${created%%.*}"
    modified="${modified%%.*}"
    if [ "$created" = "-" ]; then
        created="not recorded"
    fi
fi

echo "File: $selected_path"
echo ""
echo "Size: $(format_size "$size_bytes") ($size_bytes bytes)"
echo "Created: $created"
echo "Modified: $modified"
echo ""

pages="$("$QPDF" --show-npages "$selected_path" 2>&1)"
echo "Pages: $pages"
echo ""

echo "--- Encryption ---"
"$QPDF" --show-encryption "$selected_path" 2>&1
echo ""

echo "--- Structure check ---"
"$QPDF" --check "$selected_path" 2>&1
