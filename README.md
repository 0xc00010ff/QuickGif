<p align="center">
  <img src="QuickGif/Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="112" alt="QuickGif icon">
</p>
<h1 align="center">QuickGif</h1>
<p align="center">Click button, draw area, record GIF. Or an MP4 with sound, or just the audio as an MP3.</p>

<p align="center">
  <img src="docs/demo.gif" width="900" alt="Animated demo: clicking QuickGif in the Dock, dragging a box around a video player, recording it, trimming the clip in the review window, and saving the GIF">
</p>

## About

Sometimes I need to grab a GIF off a YouTube video or something similar. There's a decades-old app called LICEcap that does this, but I was tired of using it. Click button, draw area, record GIF.

## Quickstart for your agent

Paste this into Claude Code, or any agent with a shell:

> Install QuickGif on this Mac: clone https://github.com/0xc00010ff/QuickGif, build it with the xcodebuild command in the README's Manual quickstart, copy QuickGif.app to /Applications, and open it. Tell me when macOS asks for Screen Recording permission so I can grant it.

## Manual quickstart

Needs macOS 14 and Xcode 16 or later. Nothing to install: the MP3 encoder's source is in the repo and builds with the app.

```bash
git clone https://github.com/0xc00010ff/QuickGif.git && cd QuickGif
xcodebuild -project QuickGif.xcodeproj -scheme QuickGif -configuration Release -derivedDataPath build/DerivedData CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO -quiet
cp -R build/DerivedData/Build/Products/Release/QuickGif.app /Applications/
open /Applications/QuickGif.app
```

Grant **Screen Recording** when macOS asks, then open QuickGif again. The command above produces an ad-hoc signed app, with the hardened runtime off so it can load the bundled MP3 encoder. To build in Xcode instead, pick your own team under Signing & Capabilities.

## Using it

1. **Click the dock icon.** A small floating palette appears, ⌘⇧5 style. Get the page ready first: it stays on top while you scroll, cue the video, or resize windows.
2. **Select Area** dims the screen so you can draw a box; **Entire Screen** selects the whole display. Handles resize the box, dragging moves it, Delete clears it, Esc goes back to the palette. **Audio Only** skips the screen and records sound.
3. **Record**: click anywhere, press Return, or hit the Record button. Or pick a **1 / 3 / 5 / 10 s** delay and set the scene; Esc during the countdown goes back.
4. **Options** live in the panel under the box. Drag it aside if it's in the way.
   - **Format**: GIF or MP4, each with its own **FPS** and **Size** (1x or Retina). GIF defaults to 10 fps at 1x, MP4 to 30 fps at Retina.
   - **Sound** (MP4 and Audio Only): **Computer audio**, **Microphone**, or both. macOS asks for microphone access the first time you tick it.
   - **Timer** stops automatically at 3, 6, 30 or 60 s, or a custom number of seconds.
   - **Save to** and **Name**.
5. **While recording** the box is a thin red frame with Pause and Stop at its corner, and a small level meter when there's sound. Pausing adds Restart, which throws the take away and starts over. QuickGif never records its own windows or its own sound. An Audio Only recording shows just the bar, which you can drag.
6. **Stop** opens a review window, floating on top: drag the yellow handles to trim (←/→ nudge a frame), then **Save** (Return; closing the window also saves) or **Trash** (⌘⌫). An MP4 plays with its sound; an MP3 shows its waveform. Untick **Review before saving** to skip it. Saving shows a toast: click it to open the file, or Show in Finder, or × to dismiss.

<p align="center">
  <img src="docs/recording.png" width="600" alt="Recording: a red frame around the video with the pause and stop bar">
  &nbsp;&nbsp;
  <img src="docs/toast.png" width="290" alt="Saved toast with Show in Finder and a close button">
</p>

Esc cancels before recording starts. ⌘N starts a new selection, ⌘. stops a recording, and the dock menu has both. Quitting mid-recording saves first.

## How it works

| Piece | File(s) | Notes |
|---|---|---|
| Session flow | `App/SessionController.swift`, `App/CaptureSession.swift` | `idle → selecting → countdown → recording → saving → reviewing`; one take's recorders and pipeline live in `CaptureSession` |
| Region picker | `UI/SelectionOverlayWindow.swift`, `UI/SelectionView.swift`, `UI/SelectionHintView.swift` | One borderless window per display at screen-saver level; the hint offers Select Entire Screen |
| Options panels | `UI/OptionsPanel.swift`, `UI/AudioOptionsPanel.swift`, `UI/OptionsRows.swift` | SwiftUI, bound to `Preferences.shared` (UserDefaults) |
| Recording controls | `UI/RecordingControlsPanel.swift`, `UI/RecordingBorderWindow.swift` | Non-activating panel, so Pause/Stop never steal focus |
| Capture | `Capture/ScreenRecorder.swift`, `Capture/MicrophoneRecorder.swift` | ScreenCaptureKit for the screen and computer audio, region via `sourceRect`, QuickGif's own app excluded; AVCaptureSession for the microphone |
| Review and trim | `UI/Review*.swift`, `Encoding/GIFTrimmer.swift`, `Encoding/MovieExporter.swift` | Records to a temp file; one window for all three formats; Save re-encodes only what the trim requires |
| GIF encoding | `Encoding/GIFEncoder.swift` | Streaming GIF89a writer: frame differencing, transparent unchanged pixels, exact palettes for UI content, median cut otherwise |
| MP4 and MP3 | `App/MovieRecordingPipeline.swift`, `Encoding/MovieExporter.swift`, `Encoding/MP3FileWriter.swift` | Records H.264 plus one audio track per source, mixes them on save; MP4 is H.264 + AAC (HEVC above 4K), MP3 is 192 kbit/s via LAME |

Frames stream from ScreenCaptureKit straight into the encoder, so memory stays flat for long recordings. In a GIF, a frame is shown until the next one arrives and identical frames are coalesced, so an idle screen costs almost nothing.

## License

MIT. See [LICENSE](LICENSE).

MP3 files are encoded with [LAME](https://lame.sourceforge.io) 4.0, which is licensed under the GNU LGPL. Its source is vendored unchanged in `Vendor/LAME` with its licence, and it is built as a separate library (`QuickGif.app/Contents/Frameworks/LAME.framework`) that you can replace with your own build. The rest of QuickGif is MIT.

---

<p align="center"><i>Clarity in brevity is the ultimate sophistication</i></p>
