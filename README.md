# Tweencap

Website: <https://tweencap.leekyusung.kr> · [한국어](README.ko.md)

Play 30 fps console games at 60 fps on your Mac. Tweencap takes the picture from a capture card, draws a new frame
between every two real ones, and shows the result in a window. It can also send the 60 fps picture to OBS for
streaming and recording.

![At 30 fps every real frame is shown twice. At 60 fps Tweencap draws the frames in between.](images/60fps-en.png)

<sub>A drawing to show the difference, not a recording of the app.</sub>

- The picture gets smoother. The game itself still runs and responds at 30 fps.
- The picture arrives a little later, because every new frame has to wait for the next real one: about 0.13 seconds from
  the capture card to the screen on an M4 iMac. That is fine for story and open-world games, and not for fast
  competitive ones.

## Download

**[Download the latest version](https://github.com/LeeKyuSung/tweencap/releases/latest)**, open the DMG and drag
Tweencap to Applications. The app is signed and notarized by Apple.

You need:

- a Mac with Apple silicon and macOS 26 or later
- a capture card that the Mac sees as a camera (UVC), with 1080p 60 Hz input
- HDCP and HDR turned off on the console

## Free and paid

| | |
|---|---|
| 60 fps picture, sending to OBS, every other setting | Free, no time limit |
| **Glitch Repair** | Free for 7 days, then $9.99 once (plus tax in some countries, such as the US). No subscription |

### What Glitch Repair does

New frames are drawn by estimating how the picture moves. Subtitles and other text on the screen often come out smeared
or doubled, and when the scene changes the two scenes melt into each other. Glitch Repair fixes these frames:

![With Glitch Repair off, a subtitle is smeared and two scenes are mixed together. With it on, the subtitle is sharp and only the new scene is shown.](images/glitch-repair-en.png)

<sub>Drawn examples. How it looks depends on the game.</sub>

- text that stays still on the screen (subtitles, menus, maps, phone screens) stays sharp
- a scene change is shown as a clean cut

It was tuned on 1080p console games. It does not catch every case in every game.

### Check your Mac before you buy

**Text is repaired only on Macs fast enough to work at the full 1080p.** On slower Macs, Tweencap makes the new frames
at a smaller size, and there Glitch Repair fixes scene changes only.

| Tested | Text | Scene changes |
|---|---|---|
| iMac, M4 | repaired | repaired |
| MacBook Pro, M1 Pro | not repaired | repaired |

Other Macs have not been tested. The settings window tells you which it is on yours as soon as the game picture is
there, and the 7-day trial starts only when you press **Try for 7 Days**. Nothing is charged automatically.

### Your key

- After the purchase you get an email. Click **Access purchase** in it to see your key. If some time has passed, you
  first enter a code sent to your email. Then enter the key under **Settings → Glitch Repair → Enter Key…**
- One key works on two Macs. To move it, choose **Remove from This Mac…** in settings, or remove the old Mac on your
  purchase page.
- The key keeps working without an internet connection once it has been entered.

## Getting started

1. **PS5 or PS4: turn HDCP and HDR off.** Do this while the console is connected straight to a TV. On a PS5, HDCP is
   under **Settings → System → HDMI → Enable HDCP**.
2. **Connect the capture card** to the console and the Mac, and open Tweencap.
3. **Allow the camera** when macOS asks (to macOS, a capture card is a camera), and the microphone for the game's sound.

The game appears by itself. Tweencap remembers the capture card, so a webcam is not picked by mistake later.

No capture card yet? Choose **Try with a Video File…** to see what the app does.

### Keys on the keyboard

| Key | |
|---|---|
| `F` | Full screen |
| `P` | Show or hide the fps counter (off at first; its corner is set in settings) |
| `Space` | 60 fps on or off, to compare |
| `M` | Glitch Repair on or off |
| `S` | Sending to OBS on or off |
| `H` | Settings |

The View menu lists them all.

## OBS

1. Add a **Syphon Client** source and choose **Tweencap**. The picture is always 1920x1080 at 60 fps, whatever the size
   of the window, and the fps counter is not in it.
2. Set **Settings → Video → FPS** in OBS to **60**. Many profiles are set to 30.
3. For the sound, add the capture card as an **Audio Input Capture** source. The sound is ahead of the picture, so set
   its **Sync Offset** in Advanced Audio Properties. The **OBS** button in Tweencap shows the number to start with;
   adjust it by ear.

If OBS also records the Mac's own sound, set **Game sound** in Tweencap to **Do not play**, or it is recorded twice.

## If there is no picture

- Is HDCP off on the console? With HDCP on, no capture card gets a picture.
- Does QuickTime Player show the card (**File → New Movie Recording**, then the menu next to the record button)? If not,
  the cause is the cable, the card or the console, not Tweencap.
- Is Tweencap switched on in **System Settings → Privacy & Security → Camera**?
- Are the colors pale or grey? Then HDR is still on.

Tested with the AVerMedia Live Gamer MINI (GC311). Other cards that work as a camera on the Mac should work too, but have
not been tried.

## Privacy

The game's picture and sound never leave your Mac. Tweencap goes online for two things only:

- **New versions:** it asks GitHub once a day which version is the latest. You can switch this off in settings.
- **Your key, if you bought one:** the key and the model of your Mac go to Polar, the store, when you enter the key. The
  key is checked again at most once a day.

There are no statistics and no ads. Polar handles the payment. I can see your order, name, email and billing address there,
but not your full card number.

## Questions and problems

Write to contact@leekyusung.kr or [open an issue](https://github.com/LeeKyuSung/tweencap/issues). Your Mac model, macOS
version and capture card help a lot.

## License

Copyright © 2026 Kyusung Lee. All rights reserved. The terms are in [LICENSE](LICENSE). Tweencap includes the Syphon
framework ([notices](THIRD_PARTY_NOTICES.md)).

PlayStation, PS4 and PS5 are trademarks of Sony Interactive Entertainment. Other product names are trademarks of their
owners. Tweencap is not affiliated with Sony, Apple or the OBS Project.
