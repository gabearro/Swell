# Swell

<img align="right" src="examples/gui/torrent/assets/AppIcon.png" alt="Swell app icon" width="88" height="88">

Swell is a native BitTorrent client for macOS. Choose individual files, watch
videos as they download, and keep seeding with the window closed.

**[Download Swell for Mac](https://github.com/gabearro/Swell/releases/latest/download/Swell-macOS-arm64.zip)** ·
Apple silicon · macOS 14 or later · [Release notes](https://github.com/gabearro/Swell/releases/latest)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/overview-dark.png">
  <img src="docs/screenshots/overview-light.png" alt="Swell showing an Ubuntu download, live transfer rates, and eight torrents in the sidebar.">
</picture>

## Highlights

- Press **⌘K** to find a torrent, command, or setting.
- Pause transfers or set temporary speed limits from the [menu bar](docs/README.md#use-the-menu-bar).
- Open the [availability map](docs/transfers.md#read-the-piece-map) to see how many peers have each piece.
- [Move downloads between drives](docs/library.md#change-download-folders). Swell checks the copy before removing the original.

## Get started

1. Unzip the download and move **Swell.app** to **Applications**.
2. In Swell, press **⌘N** to open a `.torrent` file or paste a magnet link.
3. Choose your files and destination, then click **Add Torrent** or **Add Magnet**.

macOS may block the first launch because Apple hasn’t notarized Swell.
[Verify the download](docs/README.md#install-the-mac-app).

Automatic updates include preview builds. [Learn how to stay on numbered releases](docs/README.md#keeping-swell-up-to-date).

---

[User guide](docs/README.md) · [Build from source](docs/development.md) ·
[Issues](https://github.com/gabearro/Swell/issues) · [MIT license](LICENSE)
