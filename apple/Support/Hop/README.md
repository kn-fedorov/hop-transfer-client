# Hop artwork

Light and Dark include a transparent vector mark, a 1024 px macOS preview and a multi-resolution ICNS. The document and eye use #F47A2A. The folded corner uses #FFF4E1. Light uses the original Cream gradient. Dark uses a white silhouette. The static fallback is Light. Without a compiled asset catalog, Hop switches the running Dock icon to match the app appearance.

AppIcon.icon contains separate document, fold, profile and eye layers for Icon Composer, with appearance-specific fills. Glass-preview.png is a simulation on a violet backdrop. The native clear treatment depends on macOS and the wallpaper.

From code/ run `swift scripts/make-icon.swift` to regenerate the artwork. The build script attempts compilation with Xcode 26 or newer. Before release, inspect the layered icon in Icon Composer and check default, dark, clear and tinted appearances on macOS. Native compilation has not been verified here.

The leaping kangaroo is drawn as a single filled path. Hop-Glass.svg has a translucent document with a transparent fold and a transparent eye. The Composer package supplies a separate orange eye over that cutout, so the eye layer can be hidden for a monochrome treatment. The violet background is only for preview.
