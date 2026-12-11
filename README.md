# QuickLookVideo

A macOS Quick Look preview extension powered by `libmpv` (via [MPVKit](https://github.com/mpvkit/MPVKit))
for previewing video formats macOS doesn't handle natively — such as `.mkv`,
`.webm`, `.avi`, `.flv`, `.wmv`, `.ts`, `.ogv`, and more — directly in Finder.

Built entirely with SwiftPM and command-line tools, no Xcode project required.

## Build

```
./build.sh
```

Env vars: `ARCH` (`arm64` or `x86_64`, default `arm64`), `VERSION` (default `dev`).

Produces `dist/QuickLookVideo.app` and `dist/QuickLookVideo-<arch>.zip`.

## Install

1. Drag `QuickLookVideo.app` to `/Applications`.
2. Open it once (double-click). macOS registers the Quick Look extension automatically.

If you downloaded a release zip instead of building locally, clear the
quarantine flag first (the app is ad-hoc signed, not notarized):

```
xattr -dr com.apple.quarantine QuickLookVideo.app
```

Press Space on an `.mkv` (or `.webm`, `.avi`, etc.) file in Finder to preview it,
or test from the terminal:

```
qlmanage -p /path/to/video.mkv
```

### Troubleshooting

If the preview doesn't appear after opening the app once, force a rescan:

```
pluginkit -a /Applications/QuickLookVideo.app/Contents/PlugIns/VideoQL.appex
pluginkit -e use -i dev.abdus.quicklookvideo.VideoQL
killall quicklookd
pluginkit -m -v -p com.apple.quicklook.preview | grep -i video
```

## Uninstall

```
pluginkit -r /Applications/QuickLookVideo.app/Contents/PlugIns/VideoQL.appex
rm -rf /Applications/QuickLookVideo.app
```

## How it works

- `Package.swift` — SwiftPM manifest pulling prebuilt static `MPVKit`
  (`libmpv`, `FFmpeg`, `MoltenVK`, `libplacebo`, `libass`, `dav1d`, etc.) so the
  `.appex` ships as a single self-contained binary with no external dylibs.
- `Sources/Extension/MPVPlayer.swift` — thread-safe `libmpv` wrapper configured
  with `vo=gpu-next`, `gpu-context=moltenvk`, and `hwdec=videotoolbox`.
- `Sources/Extension/MetalLayer.swift` — `CAMetalLayer` subclass with MoltenVK
  drawable-size and main-thread EDR workarounds.
- `Sources/Extension/PreviewViewController.swift` — storyboard-free
  `NSViewController` (`QLPreviewingController`) with click-to-pause,
  auto-hiding HUD controls (play/pause, scrubber, timestamps, mute), and
  aspect-ratio-matched preview sizing.
- `Sources/Extension/ExtensionMain.swift` / `Sources/App/AppMain.swift` —
  minimal entry points for the `.appex` and its container app.
- `Info-Extension.plist` / `Info-App.plist` / `Extension.entitlements` —
  view-based Quick Look preview registration, imported video UTIs, and required
  App Sandbox entitlement.
