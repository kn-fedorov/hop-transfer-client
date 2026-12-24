# Hop artwork

Light and Dark include a transparent vector mark, a 1024 px macOS preview and a multi-resolution ICNS. The document and eye use #F47A2A. The folded corner uses #FFF4E1. Light uses the original Cream gradient. Dark uses a white silhouette. The static fallback is Light. Without a compiled asset catalog, Hop switches the running Dock icon to match the app appearance.

AppIcon.icon contains separate document, fold, profile and eye layers for Icon Composer, with appearance-specific fills. Glass-preview.png is a simulation on a violet backdrop. The native clear treatment depends on macOS and the wallpaper.

From code/ run `swift scripts/make-icon.swift` to regenerate the artwork. The app uses the flat ICNS files. `HOP_LAYERED_ICON=1 scripts/build-macos.sh` compiles the layered icon instead, with Xcode 26 or newer. It compiles, but the document covers the paw and its fold is missing, so fix that in Icon Composer and check the default, dark, clear and tinted appearances before making it the default.

The leaping kangaroo is drawn as a single filled path. Hop-Glass.svg has a translucent document with a transparent fold and a transparent eye. The Composer package supplies a separate orange eye over that cutout, so the eye layer can be hidden for a monochrome treatment. The violet background is only for preview.
