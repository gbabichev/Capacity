<div align="center">

<picture>
  <source srcset="docs/icon-dark.png" media="(prefers-color-scheme: dark)">
  <source srcset="docs/icon-light.png" media="(prefers-color-scheme: light)">
  <img src="docs/icon-light.png" alt="App Icon" width="100">
</picture>
<br/><br/>

<h2>See where your disk space is going — fast & native</h2>
<br>
<p><b>Capacity is a native macOS app</b> that scans any folder (or your whole disk) and shows which top-level items consume the most space. Click to drill down, track totals, and spot unaccounted system usage like snapshots.</p>

</div>

<p align="center">
    <a href="docs/App1.png"><img src="docs/App1.png" width="30%"></a>
    <a href="docs/App2.png"><img src="docs/App2.png" width="30%"></a>
</p>

## Features
- Scan entire disk, volume, Home, or specific folder, or drag a folder onto the window.
- Double-click a folder (or press Return or →) to open it; “Back” or ← to return.
- Select several items at once; Space previews them and ⌘⌫ moves them to the Trash.
- Sort by size, name or date, and filter by name.
- Native navigation bar shows the current path and opens the current folder in Finder.
- Scan once, then browse: subfolders and Back use the earlier results instead of rescanning.
- Largest Files view lists the biggest files anywhere under the current folder.
- Shows progress while scanning, with a percentage for whole disks and for folders scanned before.
- Hard links and unmodified APFS clones are counted once in folder totals.
- Warns before deleting folders that macOS or apps depend on.
- Right-click an item to show it in Finder, copy its path, move it to the Trash, or delete it.
- Menu bar commands for Open Folder (⌘O), Back (⌘[) and Rescan (⌘R).
- Offers to rescan (⌘R) once a meaningful share of a folder (1%, at least 100 MB) has changed since its scan.
- Shows when each file or folder was last modified; for folders, the latest change to anything inside.
- Shows per-item totals plus overall disk used/total with unaccounted system/snapshot space.
- Hidden folders/packages included (e.g., Photos Library).

## Tutorial Summary

### 1. Grant Access (optional but recommended)
- For full accuracy on protected paths, grant Full Disk Access in System Settings > Privacy & Security > Full Disk Access, then relaunch.

### 2. Choose Where to Scan
- Use the navigation bar’s Scan menu for Scan Entire Disk, Scan Home Folder, or Choose Folder….
- Use the ⋯ menu to sort, open the current directory in Finder or rescan it (⌘R), and Back to return to the previous level.

### 3. Explore Results
- Click any folder row to drill down; sizes are sorted largest first.
- Totals section shows listed items, disk used/total, and unaccounted space (often Time Machine snapshots/purgeable).
- Click “Unaccounted…” to see tmutil commands for listing or deleting local snapshots.

## 🖥️ Install & Minimum Requirements

- macOS 14.0 or later
- Apple Silicon & Intel (not tested on Intel)
- ~10 MB free disk space

### ⚙️ Installation

Download from Releases. It's signed & notarized.

### ⚙️ Build it yourself!

Clone the repo and build with Xcode:

```bash
git clone https://github.com/gbabichev/Capacity.git
```

## 📝 Changelog

### 1.1.0
- Improved UI. Easier to use.
- Improved disk space reporting.
- Added caching so if you navigate around you don't have to constantly re-scan.
- Added 'Open in Finder' and 'Copy path to clipboard'.

### 1.0.0
- Initial release: scan any folder/disk, drill down, back navigation, refresh, totals with unaccounted system space helper.

## 📄 License

MIT — free for personal and commercial use.
