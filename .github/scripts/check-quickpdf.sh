#!/bin/bash
# Checks QuickPDF itself, installed by install-applet.sh: its qpdf runs here, encrypts a PDF, and decrypts
# it only with its password.
#
# Usage: check-quickpdf.sh

qpdf="$HOME/Applications/QuickPDF.app/Contents/Helpers/qpdf"
work="$(/usr/bin/mktemp -d)" || exit 1
"$qpdf" --empty --encrypt --user-password=check-pw --owner-password=check-pw --bits=256 -- "$work/locked.pdf" || exit 1
"$qpdf" --password=check-pw --decrypt "$work/locked.pdf" "$work/opened.pdf" || exit 1
"$qpdf" --password=wrong --decrypt "$work/locked.pdf" "$work/wrong.pdf" > /dev/null 2>&1
status=$?
if [ "$status" -eq 0 ]; then
    echo "::error::QuickPDF's qpdf opened an encrypted PDF with a wrong password"
    exit 1
fi
echo "QuickPDF checked"
