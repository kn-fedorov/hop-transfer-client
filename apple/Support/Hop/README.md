# Hop artwork

The icon is called Midnight: a leaping kangaroo in #F0F8FF on a tile that goes from #142D69 at the top to #03113D at the bottom. The kangaroo is one path, and its eye is a hole that shows the tile. The icon is the same in light and dark appearance.

- `../AppIcon.icns` is the icon of the app, in every size
- `../AppIcon-1024.png` is the same at 1024 px
- `Hop.svg` is the kangaroo on a transparent background, and `Hop-Glass.svg` the same in white
- `AppIcon.icon` is the layered source for Icon Composer, with the kangaroo as its one layer
- `Glass-preview.png` imitates the clear treatment on a violet backdrop. The real one depends on macOS and the wallpaper
- `Preview.png` shows the icon next to that imitation

From the repository run `swift scripts/make-icon.swift` to regenerate all of them, except `AppIcon.icon/icon.json`, which is kept by hand. The app uses the flat ICNS file. `HOP_LAYERED_ICON=1 scripts/build-macos.sh` compiles the layered icon instead, with Xcode 26 or newer. Check its default, dark, clear and tinted appearances before making it the default.
