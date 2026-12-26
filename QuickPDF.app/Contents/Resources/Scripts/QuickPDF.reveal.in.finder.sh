#!/bin/bash
# QuickPDF.reveal.in.finder.sh - Show the selected file in its folder: Finder on
# macOS, the file manager on Linux (the engine's open tool, -R)

selected_path="$OMC_ACTIONUI_TABLE_10_COLUMN_2_VALUE"

if [ -n "$selected_path" ] && [ -e "$selected_path" ]; then
    "$OMC_OMC_SUPPORT_PATH/open" -R "$selected_path"
else
    "$OMC_OMC_SUPPORT_PATH/alert" --level caution --title "QuickPDF" "File does not exist"
fi
