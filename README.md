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
  dropped before interpolation. Games that already run at 60 fps are shown as they are, without interpolation.

## Download

1. Download the DMG from the [latest release](https://github.com/LeeKyuSung/tweencap/releases/latest).
2. Open it and drag Tweencap to Applications.
3. On first launch macOS asks whether to open an app downloaded from the internet. This is normal; Tweencap is
   signed and notarized by Apple.
4. To update, download the new DMG and replace the app in Applications. To hear about new versions, choose
   **Watch → Custom → Releases** at the top of this page.

## Requirements

- A Mac with Apple silicon and macOS 26 or later
- A UVC capture card (macOS sees it as a camera) set to 60 Hz
- On the console: HDR off (the app takes 8-bit SDR input) and HDCP off (otherwise the capture card gets no picture)

## Use

1. Connect the capture card and open Tweencap. It starts the capture card automatically and remembers the device
   you use, so a webcam connected later is not picked by mistake. If several cameras are connected the first time,
   settings open so you can choose.
   macOS asks for camera access (capture cards are cameras to macOS) and microphone access (to play the card's audio).
   For a few seconds at start the window shows a status line while Tweencap times the interpolation sizes.
2. Press `H` (or `⌘,`) for settings: capture device, audio device, maximum interpolation size, and the options below.
   Errors and notices also appear there.
3. If the capture card is unplugged, Tweencap says so and starts again when the same card is plugged back in.
4. To use it in OBS, see [OBS](#obs) below.

| Key | Action |
|---|---|
| `Space` | Interpolation on/off |
| `D` | Detail composite on/off (when interpolating below source resolution, static areas such as text and the HUD use the full-resolution frames) |
| `M` | Repair in-between frames on/off (scene cuts, and on-screen text such as subtitles, prompts and maps; uses more CPU and GPU time and adds a few ms of delay; see [below](#repairing-in-between-frames)) |
| `S` | Syphon output to OBS on/off |
| `F` | Full screen |
| `H` | Settings |
| `I` | Stats overlay |
| `P` | fps counter |
| `O` or `⌘O` | Open a video file instead of a capture card (for testing) |

The View menu lists the same keys.

### OBS

1. Add a **Syphon Client** source and choose the server **Tweencap**. The Syphon picture is always 1920x1080 at
   60 fps, independent of the window size, so the window can stay small or hidden.
2. In OBS, set **Settings → Video → Common FPS Values** to **60**. Many OBS profiles use 30. Tweencap's stats still
   say "sending 60.0 fps" in that case, because they count what Tweencap sends, not what OBS records.

### Audio

Syphon carries only the picture. Tweencap plays the capture card's audio on the Mac right away, so the sound runs
ahead of the picture by the interpolation delay.

For streaming or recording, add the capture card's audio to OBS as an **Audio Input Capture** source and set its
**Sync Offset** (Advanced Audio Properties). Start with the delay shown in Tweencap's stats overlay (`I`) and adjust
by ear. If OBS also records the Mac's desktop audio, set Tweencap's audio to **Do not play** in settings so the sound
is not recorded twice.

### No picture?

- Turn HDCP off on the console. On a PS5: **Settings → System → HDMI → Enable HDCP**.
- Check the capture card in QuickTime Player: **File → New Movie Recording**, then choose the card in the menu next
  to the record button. If there is no picture there either, the problem is in the cable, the card or the console
  settings, not in Tweencap.
- Check camera access in **System Settings → Privacy & Security → Camera**, then reopen Tweencap.
- If the colors look washed out or grey, HDR is on. Turn HDR off on the console.

### Interpolation size

Tweencap picks the interpolation size when it starts: the largest size (up to 1080p) that this Mac can interpolate
within 25 ms per frame. Some Macs accept a size they can only run far too slowly (an M1 Pro on macOS 27 accepts 1080p
but needs about 93 ms per frame), so each candidate size is timed. When interpolating below the source resolution,
the in-between frames are upscaled and the detail composite keeps static areas sharp. Real frames are always shown at
source resolution.

### Repairing in-between frames

The interpolation estimates the motion of the whole picture, so on-screen text often comes out smeared, torn or doubled
in the in-between frames, and at a scene cut the two scenes melt together. With repair on (`M`):

- At a scene cut, the previous real frame is shown instead.
- Text that stays still on screen (subtitles, HUD, menus, phone screens) is kept sharp pixel by pixel, wherever it is.
  The picture around it stays at 60 fps.
- When a full-screen map pans, place names stay intact and the map moves at 60 fps.
- Prompts that move with objects are drawn whole at their in-between position.

Since 0.1.3 the repair works per pixel on the GPU across the whole picture. Earlier versions repaired only the subtitle
area at the bottom by copying blocks from the previous real frame, which made the area around subtitles visibly drop to
30 fps. Text is repaired only when interpolating at source resolution; below it, only scene cuts are repaired and the
detail composite (`D`) keeps static text sharp. The repair was tuned on 1080p footage of console games, so some cases
in other games may not be caught. On an M1 Pro MacBook with a 720p video file, it raised the app's CPU use from about
8% to about 20% and the delay by about 7 ms.

At 1080 rows, Apple's low-latency interpolation also spoils the top and bottom rows of the in-between frames: the
bottom rows come out dark and green, and when the picture moves up or down the rows at both edges come out torn and
dark. These rows are filled from the real frames, moved by the motion the interpolation drew further in, whether or not
repair is on (the stats line counts these frames as edge rows). On an M4 iMac at 1080p this takes about 3 ms of GPU
time per in-between frame. At heights that are a multiple of 16, such as 720, the interpolation leaves the edges intact
and nothing is filled.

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

Needs Xcode 26 or later (Swift 6.2) and the Metal Toolchain, which Syphon's shaders need:

```bash
xcodebuild -downloadComponent MetalToolchain
scripts/build-app.sh            # builds Syphon from a pinned revision, then build/Tweencap.app
open build/Tweencap.app
```

- The Metal Toolchain belongs to one Xcode version. Download it again after updating Xcode; if the Syphon build stops
  within seconds, this is the usual cause.
- The first build downloads the Syphon source from GitHub.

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

## Privacy

Tweencap does not collect or send any data. It has no network code. The picture goes only to its window and, when
the Syphon output is on, to apps on the same Mac.

## Support

Tweencap is provided as is, without warranty and without a promise of support. Bug reports are welcome as GitHub
issues; please include your Mac model, macOS version and capture card.

Pull requests are not accepted for now. Please open an issue instead (see [CONTRIBUTING.md](CONTRIBUTING.md)).

If Tweencap is useful to you, you can support it on [GitHub Sponsors](https://github.com/sponsors/LeeKyuSung) or
[Ko-fi](https://ko-fi.com/tweencap).

## License

Copyright © 2026 Kyusung Lee. Tweencap is licensed under the GNU General Public License v3.0 (see [LICENSE](LICENSE)).
It includes the Syphon framework under a BSD license (see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

PlayStation and PS5 are trademarks of Sony Interactive Entertainment. Other product names are trademarks of their
owners. Tweencap is not affiliated with Sony, Apple or the OBS Project.

---

## 한국어

Tweencap은 30fps로 도는 콘솔 게임을 맥에서 60fps로 보여 주는 앱입니다. 캡처보드로 받은 화면에서 진짜 프레임
두 장 사이마다 애플 VideoToolbox 저지연 프레임 보간(`VTLowLatencyFrameInterpolation`)으로 사이 프레임을 만들어
창에 보여 줍니다. 60fps 화면을 Syphon으로 OBS에 보내 방송·녹화에도 쓸 수 있습니다.

- 화면만 부드러워집니다. 게임은 그대로 30fps로 돌고 조작 반응도 30fps입니다.
- 사이 프레임을 만들려면 다음 프레임을 기다려야 해서 화면이 늦게 보입니다(시험한 아이맥에서 캡처보드 시각부터 화면까지 약 100에서 140ms).
  빠른 대전 게임에는 맞지 않습니다.
- 60Hz 신호로 나오는 30fps 게임(PS5의 많은 게임)에 맞췄습니다. 같은 그림이 두 번 오는 프레임은 보간 전에 걸러 냅니다.
  이미 60fps로 도는 게임은 보간하지 않고 그대로 보여 줍니다.

### 내려받기

1. [최신 릴리스](https://github.com/LeeKyuSung/tweencap/releases/latest)에서 DMG를 받습니다.
2. DMG를 열고 Tweencap을 응용 프로그램 폴더로 끌어 옮깁니다.
3. 처음 열 때 인터넷에서 받은 앱을 열지 묻는 창이 뜹니다. 정상입니다. 애플 서명과 공증을 거친 앱입니다.
4. 새 판은 새 DMG를 받아 응용 프로그램 폴더의 앱을 바꿔 넣습니다. 새 판 알림을 받으려면 이 페이지 위쪽에서
   **Watch → Custom → Releases**를 고릅니다.

### 필요한 것

- 애플 실리콘 맥, macOS 26 이상
- UVC 캡처보드(맥이 카메라로 인식), 60Hz 설정
- 콘솔에서 HDR 끄기(8비트 SDR 입력만 받음), HDCP 끄기(켜져 있으면 캡처보드에 화면이 안 들어옴)

### 쓰는 법

1. 캡처보드를 연결하고 Tweencap을 엽니다. 캡처보드로 바로 시작하고, 쓴 장치를 기억해서 나중에 웹캠을 꽂아도
   잘못 잡지 않습니다. 처음에 카메라가 여러 대 연결돼 있으면 설정이 열려 고를 수 있습니다.
   카메라 권한(맥은 캡처보드를 카메라로 봄)과 마이크 권한(캡처보드 소리 재생)을 묻습니다.
   시작할 때 보간 크기를 재는 몇 초 동안 창에 상태 글이 나옵니다.
2. `H`(또는 `⌘,`)를 누르면 설정이 열립니다: 캡처 장치, 소리 장치, 보간 해상도 상한, 아래 기능들. 오류와 안내도 여기에 나옵니다.
3. 캡처보드를 뽑으면 알려 주고, 같은 캡처보드를 다시 꽂으면 이어서 받습니다.
4. OBS에서 쓰는 법은 아래 OBS 절에 있습니다.

키: `스페이스` 보간 · `D` 선명 합성 · `M` 사이 프레임 고침(장면 전환·화면 글자, CPU와 GPU를 더 쓰고 지연이 몇 ms 늘어남) ·
`S` OBS 내보내기 · `F` 전체 화면 · `H` 설정 · `I` 정보 · `P` fps · `O`(`⌘O`) 영상 파일 열기(시험용). 보기 메뉴에도 같은 키가 있습니다.

### OBS

1. **Syphon 클라이언트** 소스를 추가하고 서버 **Tweencap**을 고릅니다. Syphon 화면은 창 크기와 상관없이
   늘 1920x1080 60fps라서 창은 작게 두거나 가려도 됩니다.
2. OBS **설정 → 비디오 → 일반 FPS 값**을 **60**으로 바꿉니다. 30으로 된 OBS가 많습니다. 이때도 Tweencap 정보 화면에는
   "60.0fps 보냄"으로 나옵니다. Tweencap이 보내는 수를 세기 때문이고, OBS가 녹화하는 수는 아닙니다.

### 소리

Syphon은 그림만 보냅니다. Tweencap은 캡처보드 소리를 맥에서 바로 재생하므로 소리가 화면보다 보간 지연만큼 앞섭니다.

방송·녹화에는 캡처보드 소리를 OBS에 **오디오 입력 캡쳐** 소스로 넣고 **싱크 오프셋**(고급 오디오 속성)을 맞춥니다.
시작값은 Tweencap 정보 화면(`I`)의 지연이고, 귀로 들으며 맞춥니다. OBS가 맥의 데스크톱 소리도 녹음한다면
Tweencap 설정의 소리에서 맨 위 항목(재생하지 않음)을 골라 소리가 두 번 들어가지 않게 합니다.

### 화면이 안 나올 때

- 콘솔에서 HDCP를 끕니다. PS5는 **설정 → 시스템 → HDMI → HDCP 활성화**입니다.
- QuickTime Player로 캡처보드를 확인합니다. **파일 → 새로운 동영상 녹화**에서 녹화 버튼 옆 메뉴로 캡처보드를 고릅니다.
  여기서도 화면이 안 나오면 Tweencap이 아니라 케이블, 캡처보드, 콘솔 설정 문제입니다.
- **시스템 설정 → 개인정보 보호 및 보안 → 카메라**에서 Tweencap이 켜져 있는지 보고 Tweencap을 다시 엽니다.
- 색이 허옇게 뜨거나 회색으로 보이면 HDR이 켜진 것입니다. 콘솔에서 HDR을 끕니다.

### 보간 크기

보간 크기는 시작할 때 고릅니다. 이 맥이 한 장을 25ms 안에 보간할 수 있는 가장 큰 크기(1080p까지)입니다.
되는 크기라도 너무 느린 맥이 있어서(macOS 27의 M1 Pro는 1080p를 받지만 한 장에 약 93ms) 크기마다 시간을 재 봅니다.
명령줄 옵션은 위 영어 표와 같습니다.

### 사이 프레임 고침

보간은 화면 전체의 움직임을 어림하기 때문에 사이 프레임에서 화면 글자가 번지거나 찢기거나 두 겹이 되기 쉽고,
장면이 바뀌는 곳에서는 두 장면이 녹아 섞입니다. 고침을 켜면(`M`):

- 장면이 바뀌는 곳에서는 앞 진짜 프레임을 대신 보여 줍니다.
- 화면에 멈춰 있는 글자(자막, HUD, 메뉴, 휴대폰 화면)는 어디에 있든 점 단위로 또렷하게 지킵니다. 둘레 화면은 60fps 그대로입니다.
- 전체 화면 지도를 움직일 때도 지명이 깨지지 않고 지도는 60fps로 움직입니다.
- 물체를 따라 움직이는 안내 글자는 사이 자리에 온전히 그립니다.

0.1.3부터 GPU에서 화면 전체를 점 단위로 고칩니다. 전에는 아래쪽 자막 자리만 앞 진짜 프레임의 네모 칸으로 바꿔서
자막 둘레가 30fps로 끊겨 보였습니다. 글자 고침은 원래 해상도로 보간할 때만 하고, 그보다 작게 보간할 때는 장면 전환만
고칩니다(멈춘 글자는 선명 합성 `D`가 맡음). 콘솔 게임 1080p 화면으로 맞췄기 때문에 다른 게임에서는 못 잡는 경우가
있을 수 있습니다. M1 Pro 맥북에서 720p 영상 파일로 쟀을 때 앱 CPU가 약 8%에서 약 20%로, 지연이 약 7ms 늘었습니다.

1080줄로 보간하면 애플의 저지연 보간이 사이 프레임의 맨 위·아래 줄도 망칩니다. 맨 아래 줄은 어둡고 초록빛이 되고,
화면이 위아래로 움직일 때는 양쪽 가장자리 줄이 찢기고 어두워집니다. 이 줄은 고침을 켰든 껐든 보간이 안쪽에 그린
움직임대로 진짜 프레임에서 옮겨 채웁니다(정보 표시에는 '가장자리 줄'로 셉니다). M4 아이맥에서 1080p로 보간할 때
사이 프레임 한 장에 GPU 시간이 약 3ms 듭니다. 720처럼 높이가 16의 배수이면 보간이 가장자리를 망치지 않아 채우지 않습니다.

### 시험한 장비

캡처보드 AVerMedia Live Gamer MINI(GC311) 1080p 60Hz · 아이맥 M4 macOS 27.2.1(1080p, 한 장 약 20ms) ·
맥북 프로 M1 Pro macOS 27(720p, 한 장 약 6에서 9ms). 다른 맥과 캡처보드는 시험하지 않았습니다.

### 소스에서 빌드

Xcode 26 이상과 Metal Toolchain이 필요합니다(`xcodebuild -downloadComponent MetalToolchain`).
`scripts/build-app.sh`로 `build/Tweencap.app`을 만듭니다.

- Metal Toolchain은 Xcode 판마다 따로입니다. Xcode를 올린 뒤에는 다시 받습니다. Syphon 빌드가 몇 초 만에 멈추면 대개 이 때문입니다.
- 첫 빌드 때 Syphon 소스를 GitHub에서 받습니다.
- 서명 방식, 공증, 폴더 구성은 위 영어 절에 있습니다.

### 개인정보

Tweencap은 어떤 데이터도 모으거나 보내지 않습니다. 네트워크 코드가 없습니다. 화면은 Tweencap 창과,
Syphon 출력을 켰을 때 같은 맥의 앱으로만 갑니다.

### 지원과 라이선스

있는 그대로 제공하며 보증이나 지원 약속은 없습니다. 버그는 GitHub 이슈로 알려 주세요(맥 모델, macOS 판, 캡처보드).
코드 기여(풀 리퀘스트)는 당분간 받지 않습니다. 고칠 점은 이슈로 알려 주세요([CONTRIBUTING.md](CONTRIBUTING.md)).
후원은 [GitHub Sponsors](https://github.com/sponsors/LeeKyuSung)와 [Ko-fi](https://ko-fi.com/tweencap)에서 받습니다.
라이선스는 GNU GPL v3.0이고, Syphon 프레임워크(BSD 라이선스)가 들어 있습니다.

PlayStation과 PS5는 Sony Interactive Entertainment의 상표입니다. 그 밖의 제품 이름은 각 소유자의 상표입니다.
Tweencap은 Sony, Apple, OBS 프로젝트와 관계가 없습니다.
