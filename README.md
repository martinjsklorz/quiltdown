# Quiltdown 1.0

A free macOS menu bar app that turns a series of region screenshots into one structured Markdown note, fully on-device.

1. Snap regions with the built-in **⌃⇧⌘4** (copy to clipboard). The first snap starts a session. Snaps don't need the same size or position, and you can scroll up or jump back: each snap is matched above or below recent snaps and put in reading order.
2. Everything runs in the background while you keep snapping: each snap is read (OCR) as soon as it arrives, matched above or below recent snaps, and cleaned of interface clutter with Apple Intelligence. The notch shows the snap count, the stitched count, a spinner while text is being read, and warnings.
3. Press a hotkey to finish. Only the last snap is usually left to process, so the note is ready almost immediately:

| Hotkey (default) | Action |
| --- | --- |
| ⌃⌥⌘N | Create note (Apple Notes or a Markdown folder) |
| ⌃⌥⌘C | Copy Markdown |
| ⌃⌥⌘I | Copy image (all pages stitched into one PNG, e.g. to paste into an AI chat) |
| ⌃⌥⌘Z | Remove last snap |
| ⌃⌥⌘⌫ | Discard session |

All hotkeys can be rebound in Settings › Hotkeys.

## Requirements

Apple Silicon, macOS 26+, Xcode 26+, [XcodeGen](https://github.com/yonaskolb/XcodeGen). Apple Intelligence is optional: without it, Quiltdown outputs the serializer's Markdown.

## Build

```sh
xcodegen generate
xcodebuild -project Quiltdown.xcodeproj -scheme Quiltdown -configuration Release -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Release/Quiltdown.app
```

## Notes

- No Screen Recording permission. Apple Notes needs Automation access (asked once). macOS may ask once about clipboard access.
- No network calls, no telemetry, no bundled models, no third-party dependencies (the notch panel is custom, not DynamicNotchKit).

## License

MIT, see [LICENSE](LICENSE).
