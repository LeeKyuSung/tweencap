# Tweencap

Tweencap is a macOS app that shows 30 fps console games at 60 fps. It takes the picture from a capture card,
makes an in-between frame for every pair of real frames with Apple's VideoToolbox low-latency frame interpolation
(`VTLowLatencyFrameInterpolation`), and shows the result in a window. It can also send the 60 fps picture to OBS
through Syphon, so you can stream or record it.

[한국어 설명은 아래에 있습니다.](#한국어)

- Only the picture gets smoother. The game still runs and responds at 30 fps.
- Each in-between frame needs the next real frame, so the picture appears later than without Tweencap
  (on the test iMac, about 100 to 140 ms from the capture card's timestamp to the screen). It is not meant for fast
  competitive games.
- Built for 30 fps games sent over a 60 Hz signal (for example many PS5 games). Repeated frames are detected and
  dropped before interpolation.

## Requirements

- A Mac with Apple silicon and macOS 26 or later
- A UVC capture card (macOS sees it as a camera) set to 60 Hz
- On the console: HDR off (the app takes 8-bit SDR input) and HDCP off (otherwise the capture card gets no picture)

## Use

1. Connect the capture card and open Tweencap. The first capture card found starts automatically.
   macOS asks for camera access (capture cards are cameras to macOS) and microphone access (to play the card's audio).
2. Press `H` for settings: capture device, audio device, maximum interpolation size, and the options below.
3. To use it in OBS, add a **Syphon Client** source and choose the server **Tweencap**. The Syphon picture is always
   1920x1080 at 60 fps, independent of the window size, so the window can stay small or hidden.

| Key | Action |
|---|---|
| `Space` | Interpolation on/off |
| `D` | Detail composite on/off (when interpolating below source resolution, static areas such as text and the HUD use the full-resolution frames) |
| `M` | Repair in-between frames on/off (replaces broken frames at scene cuts and repairs smeared subtitles; uses more CPU and adds some delay) |
| `S` | Syphon output to OBS on/off |
| `F` | Full screen |
| `H` | Settings |
| `I` | Stats overlay |
| `P` | fps counter |
| `O` or `⌘O` | Open a video file instead of a capture card (for testing) |

### Interpolation size

Tweencap picks the interpolation size when it starts: the largest size (up to 1080p) that this Mac can interpolate
within 25 ms per frame. Some Macs accept a size they can only run far too slowly (an M1 Pro on macOS 27 accepts 1080p
but needs about 93 ms per frame), so each candidate size is timed. When interpolating below the source resolution,
the in-between frames are upscaled and the detail composite keeps static areas sharp. Real frames are always shown at
source resolution.

### Command-line options

For testing and measuring, run the binary inside the app bundle:

```bash
build/Tweencap.app/Contents/MacOS/Tweencap --file video.mp4 --start 300 --length 60
```

| Option | Meaning |
|---|---|
| `--file PATH --start SEC --length SEC` | Play a video file at real-time speed instead of a capture card (loops) |
| `--fg off` | Start with interpolation off |
| `--midfix on\|off` | Start with in-between frame repair on or off |
| `--max-height N` | Upper limit for the interpolation height (1080, 900, 720, 540) |
| `--interp-budget-ms N` | Time budget per interpolation when choosing the size (default 25; 0 = largest size that works) |
| `--fullscreen` | Start in full screen |
| `--syphon off` | Start with the Syphon output off |
| `--window WxH`, `--minimize` | Set the window size, or minimize the window |
| `--log FILE.jsonl --autoquit SEC` | Write measurements every 0.5 s and quit after SEC seconds |
| `--snapshot PREFIX --snapshot-at SEC` | Save the first real and in-between frame after SEC seconds as PNG |

## Tested with

| | |
|---|---|
| Capture card | AVerMedia Live Gamer MINI (GC311), 1080p 60 Hz |
| iMac, Apple M4, macOS 27.2.1 | Interpolates at 1080p (about 20 ms per frame) |
| MacBook Pro, Apple M1 Pro, macOS 27 | Interpolates at 720p (about 6 to 9 ms per frame) |

Other Macs and capture cards may work but have not been tried.

## Build from source

Needs Xcode 26 (Swift 6.2) and the Metal Toolchain, which Syphon's shaders need (one-time download):

```bash
xcodebuild -downloadComponent MetalToolchain
scripts/build-app.sh            # builds Syphon from a pinned revision, then build/Tweencap.app
open build/Tweencap.app
```

`build-app.sh` signs with a Developer ID Application certificate if one is in your keychain, otherwise with an
Apple Development certificate, otherwise ad-hoc (ad-hoc builds lose camera permission on every rebuild).
For distribution, `scripts/notarize.sh` notarizes the app and makes a DMG (needs a Developer ID certificate and a
`notarytool` keychain profile).

Layout:

| Path | Contents |
|---|---|
| `Sources/Tweencap` | The app: capture and file sources, pipeline, Metal renderer, Syphon output, UI |
| `Sources/FGCore` | Interpolator wrapper, duplicate frame detection, in-between frame repair, video file reading and writing |
| `Sources/FGObjC` | Catches Objective-C exceptions thrown inside VideoToolbox so the app keeps running |
| `scripts` | Build, Syphon build, notarization |

## Support

Tweencap is provided as is, without warranty and without a promise of support. Bug reports are welcome as GitHub
issues; please include your Mac model, macOS version and capture card.

Pull requests are not accepted for now. Please open an issue instead (see [CONTRIBUTING.md](CONTRIBUTING.md)).

If Tweencap is useful to you, you can support it on [Ko-fi](https://ko-fi.com/tweencap).

## License

Copyright © 2026 Kyusung Lee. Tweencap is licensed under the GNU General Public License v3.0 (see [LICENSE](LICENSE)).
It includes the Syphon framework under a BSD license (see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

PlayStation and PS5 are trademarks of Sony Interactive Entertainment. Tweencap is not affiliated with Sony or Apple.

---

## 한국어

Tweencap은 30fps로 도는 콘솔 게임을 맥에서 60fps로 보여 주는 앱입니다. 캡처보드로 받은 화면에서 진짜 프레임
두 장 사이마다 애플 VideoToolbox 저지연 프레임 보간(`VTLowLatencyFrameInterpolation`)으로 사이 프레임을 만들어
창에 보여 줍니다. 60fps 화면을 Syphon으로 OBS에 보내 방송·녹화에도 쓸 수 있습니다.

- 화면만 부드러워집니다. 게임은 그대로 30fps로 돌고 조작 반응도 30fps입니다.
- 사이 프레임을 만들려면 다음 프레임을 기다려야 해서 화면이 늦게 보입니다(시험한 아이맥에서 캡처보드 시각부터 화면까지 약 100에서 140ms).
  빠른 대전 게임에는 맞지 않습니다.
- 60Hz 신호로 나오는 30fps 게임(PS5의 많은 게임)에 맞췄습니다. 같은 그림이 두 번 오는 프레임은 보간 전에 걸러 냅니다.

### 필요한 것

- 애플 실리콘 맥, macOS 26 이상
- UVC 캡처보드(맥이 카메라로 인식), 60Hz 설정
- 콘솔에서 HDR 끄기(8비트 SDR 입력만 받음), HDCP 끄기(켜져 있으면 캡처보드에 화면이 안 들어옴)

### 쓰는 법

1. 캡처보드를 연결하고 Tweencap을 엽니다. 처음 찾은 캡처보드로 바로 시작합니다.
   카메라 권한(맥은 캡처보드를 카메라로 봄)과 마이크 권한(캡처보드 소리 재생)을 묻습니다.
2. `H`를 누르면 설정이 열립니다: 캡처 장치, 소리 장치, 보간 해상도 상한, 아래 기능들.
3. OBS에서는 **Syphon 클라이언트** 소스를 추가하고 서버 **Tweencap**을 고릅니다. Syphon 화면은 창 크기와 상관없이
   늘 1920x1080 60fps라서 창은 작게 두거나 가려도 됩니다.

키: `스페이스` 보간 · `D` 선명 합성 · `M` 사이 프레임 고침(장면 전환·자막 번짐, CPU를 더 쓰고 지연이 조금 늘어남) ·
`S` OBS 내보내기 · `F` 전체 화면 · `H` 설정 · `I` 정보 · `P` fps · `O`(`⌘O`) 영상 파일 열기(시험용)

보간 크기는 시작할 때 고릅니다. 이 맥이 한 장을 25ms 안에 보간할 수 있는 가장 큰 크기(1080p까지)입니다.
되는 크기라도 너무 느린 맥이 있어서(macOS 27의 M1 Pro는 1080p를 받지만 한 장에 약 93ms) 크기마다 시간을 재 봅니다.
명령줄 옵션은 위 영어 표와 같습니다.

### 시험한 장비

캡처보드 AVerMedia Live Gamer MINI(GC311) 1080p 60Hz · 아이맥 M4 macOS 27.2.1(1080p, 한 장 약 20ms) ·
맥북 프로 M1 Pro macOS 27(720p, 한 장 약 6에서 9ms). 다른 맥과 캡처보드는 시험하지 않았습니다.

### 소스에서 빌드

Xcode 26과 Metal Toolchain이 필요합니다(`xcodebuild -downloadComponent MetalToolchain`, 한 번만).
`scripts/build-app.sh`로 `build/Tweencap.app`을 만듭니다.

### 지원과 라이선스

있는 그대로 제공하며 보증이나 지원 약속은 없습니다. 버그는 GitHub 이슈로 알려 주세요(맥 모델, macOS 판, 캡처보드).
코드 기여(풀 리퀘스트)는 당분간 받지 않습니다. 고칠 점은 이슈로 알려 주세요.
후원은 [Ko-fi](https://ko-fi.com/tweencap)에서 받습니다.
라이선스는 GNU GPL v3.0이고, Syphon 프레임워크(BSD 라이선스)가 들어 있습니다.
