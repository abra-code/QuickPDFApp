#!/bin/bash
# QuickPDF.files.double.click.sh - Open double-clicked file in default viewer
# (the engine's open tool, on macOS and Linux)

selected_path="$OMC_ACTIONUI_TABLE_10_COLUMN_2_VALUE"

if [ -n "$selected_path" ] && [ -e "$selected_path" ]; then
    "$OMC_OMC_SUPPORT_PATH/open" "$selected_path"
fi
