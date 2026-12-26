# Swell app icon

[AppIcon.png](AppIcon.png) is the original 1254 × 1254 RGBA artwork. Two
brushed silver ribbons form a wave on a graphite tile. The tile, highlights,
shadows and transparent margins are part of the image.

The Xcode project and standalone app use [AppIcon.icns](AppIcon.icns).
Run `bash scripts/build_icon.sh` from the repository root on macOS to
regenerate it. The [renderer](../../../../scripts/render_icon.swift) aligns
the graphite tile to the 824 × 824 area of a 1024 × 1024 canvas. It leaves
the original PNG intact. If the artwork changes, measure the tile bounds
in the new PNG before rebuilding.

The icon family contains 1× and 2× images at 128, 256 and 512 points and
2× images at 16 and 32 points. On macOS 27 the legacy 16 and 32 point
1× images triggered an extra silver background. Icon Services scales
the high-resolution versions for those sizes.

After building the app, run `bash tests/gui/check_bundle.sh out/Swell.app`.
The [icon test](../../../../tests/gui/check_app_icon.swift) checks the
unpacked images and asks macOS to draw the app icon at each resolution
it supplies. This catches an extra frame that only appears in Finder
or the Dock.
