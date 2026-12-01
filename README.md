# DroidView

A native macOS app for the Android Emulator: device windows, AVD management and emulator controls.

![DroidView](docs/screenshot.png)

## Requirements

- macOS 15+
- Android SDK with Emulator and Platform-Tools
- An AVD, created for example in Android Studio

## Install

Download the latest `.dmg` from Releases, open it and drag DroidView to Applications.

The app is signed ad-hoc and is not notarized, so macOS shows a warning on first launch. Clear the quarantine flag:

```bash
/usr/bin/xattr -dr com.apple.quarantine /Applications/DroidView.app
```

## Build from source

Requires Xcode.

```bash
make install
```

## Shortcuts

| | |
| --- | --- |
| Home | ⇧⌘H |
| Back | ⌘B, right-click |
| App switcher | ⇧⌘A |
| Lock | ⌘L |
| Volume | ⌘↑ ⌘↓ |
| Rotate | ⌘← ⌘→ |
| Screenshot | ⌘S |
| Physical size / fit | ⌘1 / ⌘2 |
| Devices | ⇧⌘2 |

## License

MIT, see [LICENSE](LICENSE).

`proto/emulator_controller.proto` and the code generated from it are from AOSP, Apache 2.0.
