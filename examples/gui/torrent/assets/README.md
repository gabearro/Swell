# Swell app icon

[AppIcon.png](AppIcon.png) is the original 1254 × 1254 RGBA artwork. Two
brushed silver ribbons form a wave on a graphite tile. The tile, highlights,
shadows and transparent margins are part of the image.

The Xcode project and standalone app use [AppIcon.icns](AppIcon.icns).
From the repository root on macOS, run `bash scripts/build_icon.sh` to
compile the ten 1× and 2× representations for 16, 32, 128, 256 and 512
points. The script scales directly from the master and leaves it intact.
