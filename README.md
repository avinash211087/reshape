# Reshape

Convert, compress and resize images and PDFs from Finder's right-click menu on macOS. No window to open, no website to upload to: right-click a file, pick an option, and the new file appears next to the original.

## What it does

**Images** (JPEG, PNG, HEIC, AVIF, WebP, TIFF, GIF, BMP)
- Convert Image ▸ JPEG / PNG / HEIC / AVIF / WebP / TIFF
- Compress Image
- Resize Image ▸ 50% / 25% / Max 2000 px
- Make PDF (Combine into PDF when several are selected)

**PDFs**
- Compress PDF (text stays selectable)
- PDF to Images ▸ JPEG / PNG
- Merge PDFs

In iCloud Drive folders (for example a Desktop or Documents synced to iCloud), macOS hides these menu items. Right-click ▸ **Reshape…** instead, which opens the same menu.

New files sit next to the original (`photo.jpg`, `photo (compressed).jpg`) and never overwrite anything. A menu bar icon accepts dropped files and holds the settings: convert quality, compression strength, open at login, hide icon.

## Install

Needs macOS 14 or later and Xcode (for `swiftc` and `codesign`).

```bash
git clone https://github.com/avinash211087/reshape.git
cd reshape
./build.sh
```

`build.sh` compiles the app and its Finder extension and runs the self-test. It then signs both with your Apple Development certificate (or an ad-hoc signature if you have none), installs to `/Applications`, and turns on the Finder menu. If the menu doesn't appear, turn Reshape on under Finder in System Settings ▸ General ▸ Login Items & Extensions (or use "Turn On Finder Menu…" in the menu bar icon), then restart Finder.

WebP output uses `cwebp`: `brew install webp`. Everything else uses only what's built into macOS (ImageIO, PDFKit).

## How it works

- `Sources/Extension`: sandboxed Finder Sync extension. It only builds the menu and hands your choice to the app through a `reshape://` link carrying a secret made fresh for each build, so web pages can't trigger conversions.
- `Sources/App`: background menu bar app that does the conversions.
- `Sources/Shared`: the action list and menu, used by both.

Run the checks yourself:

```bash
build/Reshape.app/Contents/MacOS/Reshape --selftest
```
