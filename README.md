# QuickPDF
![QuickPDF Icon](Icon/QuickPDF-macOS-256x256@1x.png)

A native macOS and Linux utility for everyday PDF tasks — optimize, split, merge, extract, rotate, encrypt, decrypt, repair, strip metadata, and flatten — driven by the [qpdf](https://github.com/qpdf/qpdf) engine with a Quartz-based image reducer for scanned documents on macOS. QuickPDF processes one file or a whole batch of files and folders in a single pass.

**Requires macOS 14.6 (Sonoma) or later, or Linux (Debian 13, Ubuntu 26.04, Fedora 45) with Command Workshop 6.** See [Linux](#linux) for what differs there.

---

## Overview

QuickPDF presents a single window: pick an operation, adjust its options, add PDFs (or drop folders), and run. A built-in Quick Look preview lets you inspect any file in the list before processing.

Most operations are 1-in / 1-out transforms applied to every file in the list, writing results into a destination folder you choose (or, for a single file, a Save As path). Merge combines the list into one PDF; Split writes each input's parts into its own subfolder.

---

## Requirements

| Requirement | Notes |
|---|---|
| macOS 14.6+ | Sonoma minimum |
| Linux | Debian 13, Ubuntu 26.04 or Fedora 45, with the Command Workshop 6 runtime installed |
| No external dependencies | The qpdf and pdfutil engines are bundled in `Contents/Helpers/`; nothing to install |

---

## Operations

| Operation | What it does |
|---|---|
| **Optimize** | Reduce file size. Recompresses and downsamples images (via pdfutil's `reduce` verb), lossless stream compression, object-stream generation, and removal of unreferenced resources. Linearization for fast web view is offered here too, off by default: it is object ordering for progressive display rather than a size technique, and it will grow a well-optimized file. |
| **Split** | Split a PDF into parts of N pages each; parts land in a subfolder named after the source file. |
| **Extract Pages** | Extract or reorder a page range using qpdf's page-range syntax. |
| **Merge** | Combine every PDF in the list into one file, in the list's order, with an optional page range applied to each input. New files are added at the end of the list; the Up and Down buttons under it move the selected file. |
| **Set Password** | Encrypt with user and/or owner passwords, choosing 40-, 128-, or 256-bit encryption and per-permission flags (print, modify, extract, annotate). |
| **Decrypt** | Remove the password, or clear only the restrictions while keeping the file readable. |
| **Rotate Pages** | Rotate a page range by a chosen angle. |
| **Repair** | Rebuild the file structure; optionally coalesce content streams. |
| **Remove Metadata** | Strip XMP metadata, the document Info dictionary, structure tags, and/or page labels. |
| **Flatten** | Flatten annotations and form fields, optionally regenerating appearances first and flattening page rotation. |

---

## Optimizing scanned PDFs

qpdf performs excellent lossless structural optimization, but it cannot downsample images and silently skips images in ICC or JPEG (DCTDecode) colorspaces — exactly the images that dominate scanned documents. As a result, plain qpdf optimization often leaves a scanned PDF unchanged.

The qpdf that QuickPDF builds carries two fixes, kept in [`qpdf/patches/`](qpdf/patches/) until a qpdf release includes them. It recompresses images in ICC color spaces, which most scanners use. It also leaves alone images whose transparent pixels are marked by exact color values (color key masking), since recompression would damage them. It still cannot downsample images, and it does not recompress images that are already JPEG.

QuickPDF fills that gap with a bundled helper, **pdfutil**, whose `reduce` verb recompresses and downsamples images through the macOS Quartz image filter (the same engine behind Preview's "Reduce File Size"), regardless of colorspace. When "Recompress images" is enabled, Optimize runs a two-stage pipeline: `pdfutil reduce` handles the images, then qpdf does the structural pass.

- **JPEG quality** (default 85) controls image re-encoding.
- **Downsample images over N DPI** (default 150) is the primary size lever for scans; it is a ceiling, so images already below the threshold are left untouched and nothing is upscaled.

pdfutil's `reduce` redraws pages through a PDF context, so text and vector content stay selectable and sharp, but annotations, links, outlines, and form fields are not carried over. For that reason, leaving "Recompress images" off keeps the fully structure-preserving qpdf-only path. pdfutil is a general-purpose PDF tool developed separately; its source lives at [github.com/abra-code/pdfutil](https://github.com/abra-code/pdfutil).

---

## Bundled Helpers

| Helper | Location | Purpose |
|---|---|---|
| [qpdf](https://github.com/qpdf/qpdf) | `Contents/Helpers/qpdf` | Structural PDF engine for all operations (self-contained universal binary) |
| [pdfutil](https://github.com/abra-code/pdfutil) | `Contents/Helpers/pdfutil` | Quartz-based image recompression and downsampling for Optimize (its `reduce` verb) |

The bundled binaries are not committed to the repository (`Contents/Helpers/` is gitignored). `update_quickpdf.sh` builds both helpers universal, deploys them into the bundle, and re-signs the app:

```bash
./update_quickpdf.sh                 # rebuild pdfutil, reuse the embedded qpdf, ad-hoc sign
./update_quickpdf.sh --with-qpdf     # also rebuild the static qpdf from source
```

pdfutil is built from a sibling `../pdfutil` checkout (the script offers to clone it if missing) with its own `build.sh` (plain `swiftc`, system frameworks only). qpdf is built statically — no dylib dependencies — by the vendored wrapper in [`qpdf/`](qpdf/), which downloads and compiles zlib, libjpeg-turbo, OpenSSL, and qpdf itself. It applies the fixes in [`qpdf/patches/`](qpdf/patches/) to the qpdf source and stops if one no longer applies exactly, which tells you that a newer qpdf has changed that code or already includes the fix. The qpdf build is opt-in via `--with-qpdf` (slow) but auto-enabled on a fresh checkout when no qpdf is embedded yet. See `./update_quickpdf.sh --help` for all options.

---

## Linux

The same applet runs on Linux, with these differences:

- **No pdfutil.** pdfutil is built on Apple's PDFKit and Quartz, so the Linux bundle has only qpdf. With "Recompress images" on, Optimize gives the images to qpdf's own image optimizer (`--optimize-images` at the chosen JPEG quality), which, with the ICC fix above, recompresses most scanned pages. It keeps the document's structure, so Optimize never asks about lost outlines or form fields there.
- **No downsampling.** qpdf cannot downsample images, so the Linux window leaves out the "Downsample images over N DPI" row.
- **Preview** opens the file in the desktop's default PDF viewer instead of a Quick Look window, and **Show in folder** opens the file manager.

To build it on a Linux machine:

```bash
./update_quickpdf.sh                 # builds the static qpdf for this machine (no pdfutil, no signing)
```

Then build the applet with AppletBuilder on that machine, which adds the Linux executable (`Contents/Linux`). The qpdf build needs a C and C++ compiler, cmake, make, patch, perl and curl; it links zlib, libjpeg-turbo and OpenSSL statically and checks that the binary needs glibc 2.41 (Debian 13) or older.

The test suite (`Tests/`) runs on macOS: it uses pdfutil and generates its fixtures with Quartz. The Linux branches of the library are covered there by forcing them (`50-library.test.sh`, "on Linux the image stage is qpdf's alone").

---

## Tests

There are two suites, split by what they test rather than by how they run.

```bash
appletbuilder test QuickPDF.app                   # the applet
./test.sh                                         # the two embedded engines
QUICKPDF_APP=/Applications/QuickPDF.app ./test.sh # engines in an installed bundle
```

**The applet - `appletbuilder test QuickPDF.app`.** Runs `Tests/*.test.sh` under
OMC's omctest harness, which dispatches the real handlers against a mock window
and records what they did to it. This is where the window, the file list, the
Save button's routing, the runners and the argument builder are tested. Every
section starts from the control defaults declared in `QuickPDF.json`, so what
the code sees is what a user's window holds - a suite written against a blanked
window would describe an Optimize run nobody performs.

**The engines - `./test.sh`.** Runs `Tests/cases/*.sh`: what neither tool's own
suite structurally can ask, because only here do both engines ship in one
bundle. No case file may source `lib.QuickPDF.sh`, and the runner fails if one
does; anything that needs to know what the *app* would do belongs in the omctest
suite.

Both helpers are **required** - they are the subject of `./test.sh`, so a missing
binary is a hard error rather than a skip. Run `./update_quickpdf.sh --with-qpdf`
first on a fresh checkout, since `Contents/Helpers/` is gitignored. Fixtures are
generated on first run by `Tests/make-fixtures.swift` (needs `swift`) and are
gitignored; only the generator is committed. Both suites share them.

| Case | What it covers |
|---|---|
| `helpers.sh` | Both binaries universal, statically self-contained, signed. Includes a regression guard for the RC4 / `/R 2-4` capability that depends on OpenSSL's legacy provider being built into qpdf. |
| `encryption-interop.sh` | Each engine reads what the other writes, across 40-bit (`/R 2`), 128-bit (`/R 3`), and 256-bit (`/R 6`), plus pdfutil's `/R 4` AES-128 in the other direction. Also the permission reporting where the two tools genuinely disagree. |
| `encryption-limits.sh` | The qpdf behaviors the app's guards exist for: the 32-character key-derivation cliff at 40- and 128-bit, the silent 127-byte password limit at 256-bit, and qpdf's refusal to write RC4 without being told to. |
| `structure.sh` | `qpdf --check` as an independent structural opinion on the output of every pdfutil verb, plus page-count and content agreement. |
| `redraw-damage.sh` | What each engine destroys: `pdfutil reduce` discards the outline and annotations, the qpdf structural pass keeps them. This is the claim the app's redraw warning rests on, so without it that warning is unfalsifiable. |
| `two-engine-rationale.sh` | Why the bundle ships two engines at all: qpdf alone barely shrinks a JPEG scan, `pdfutil reduce` shrinks it by more than half, and the structural pass is the lossless one for text. |

Two known divergences are asserted rather than tolerated, so that a change in
either is noticed instead of silently absorbed:

- **PDFKit over-reports print permissions.** For a file whose `/P` denies
  high-resolution printing, qpdf reports it denied while pdfutil reports
  `high-quality-printing` as allowed. pdfutil faithfully reports PDFKit's
  `accessPermissions`, which conflates the two print bits.
- **PDFKit's linearizer writes an imperfect hint table.** `qpdf --check` on
  `pdfutil linearize` output exits 3 with shared-object hint warnings; the file is
  valid and genuinely linearized, and qpdf's own linearizer is clean.

## Architecture

QuickPDF is a [Command Workshop](https://github.com/abra-code/OMC) 6 applet (formerly OMC). The Command Engine handles the app lifecycle, the operation window, file/folder dialogs, drag-and-drop, and Quick Look. The UI is defined declaratively in `QuickPDF.json` (and `QuickPDFQuickLook.json` for the preview window) in ActionUI format. All business logic runs as shell scripts in `Contents/Resources/Scripts/`, with shared functions and control-ID constants in `lib.QuickPDF.sh`.

Command routing is declared in `Contents/Resources/Command.json`: adding files, selection changes, running a single file (`QuickPDF.run.single.sh`), running a batch to a folder (`QuickPDF.run.batch.sh`), and merging (`QuickPDF.run.merge.sh`). `build_qpdf_args` in `lib.QuickPDF.sh` translates the current UI state into qpdf arguments for the selected operation.

---

## Building and Signing

The app bundle runs as-is once the helper binaries are in place. After changing scripts, UI JSON, or helpers, re-sign the bundle so the signature stays valid:

```bash
./codesign_applet.sh QuickPDF.app -                 # ad-hoc (local use)
./codesign_applet.sh QuickPDF.app "Developer ID Application: ..."   # for distribution
```

Developer ID signing enables the hardened runtime and a timestamp; for distribution the app should then be notarized with `xcrun notarytool`.

---

## License

QuickPDF is licensed under the Apache License 2.0 — see [LICENSE](LICENSE).

The bundled qpdf engine is copyright Jay Berkenbilt and Manfred Holger and is distributed under the Apache License 2.0 (with an Artistic License 2.0 option for older versions); see `Contents/Helpers/LICENSE.txt` and `Contents/Helpers/NOTICE.md`. The libraries statically linked into qpdf — zlib, libjpeg-turbo, and OpenSSL — ship their license texts beside it as `Contents/Helpers/zlib.LICENSE`, `libjpeg-turbo.LICENSE`, and `openssl.LICENSE`.

The bundled [pdfutil](https://github.com/abra-code/pdfutil) helper is distributed under the Apache License 2.0; its license text is included at `Contents/Helpers/pdfutil.LICENSE`.
