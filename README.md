# unhvec

A small native macOS app that converts HEVC (H.265) videos to H.264 so they play everywhere. It's a SwiftUI front end for `ffmpeg`, using Apple's VideoToolbox hardware encoder on supported Macs.

## Features

- Batch convert `.mov`, `.mp4` and `.m4v` files (or whole folders)
- Skips files that are already H.264
- Quality presets, fixed bitrate or CRF, optional downscaling, audio options
- Output next to the source, in a subfolder, or a custom folder; optional replace
- Keeps original file dates, progress in the menu bar, notifications when done

## Requirements

- macOS 14 or later
- [ffmpeg](https://ffmpeg.org) installed (`brew install ffmpeg`)
- Xcode command line tools (to build): `xcode-select --install`

## Build

```bash
./build.sh
open build/unhvec.app
```

This produces a universal (arm64 + x86_64) ad-hoc signed app in `build/`. On first launch, you may need to right-click the app and choose Open.

## License

[MIT](LICENSE)
