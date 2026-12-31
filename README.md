# Tweencap

Website: <https://tweencap.leekyusung.kr/>

Tweencap is a macOS app that shows 30 fps console games at 60 fps. It takes the picture from a capture card, makes an
in-between frame for every pair of real frames, and shows the result in a window. It can also send the 60 fps picture
to OBS, so you can stream or record it.

**A new version is being prepared. There is no download right now.** To hear when it is out, choose
**Watch → Custom → Releases** at the top of this page.

[한국어 설명은 아래에 있습니다.](#한국어)

- Only the picture gets smoother. The game still runs and responds at 30 fps.
- Each in-between frame needs the next real frame, so the picture appears later than without Tweencap (about 100 to
  140 ms from the capture card to the screen on an M4 iMac). It is not meant for fast competitive games.

## What you will need

- A Mac with Apple silicon and macOS 26 or later
- A capture card that the Mac sees as a camera (UVC), set to 60 Hz
- On the console: HDR off and HDCP off

## Support

Questions are welcome as GitHub issues. If Tweencap is useful to you, you can support it on
[GitHub Sponsors](https://github.com/sponsors/LeeKyuSung) or [Ko-fi](https://ko-fi.com/tweencap).

Copyright © 2026 Kyusung Lee. PlayStation and PS5 are trademarks of Sony Interactive Entertainment. Other product names
are trademarks of their owners. Tweencap is not affiliated with Sony, Apple or the OBS Project.

---

## 한국어

사이트: <https://tweencap.leekyusung.kr/ko/>

Tweencap은 30fps로 도는 콘솔 게임을 맥에서 60fps로 보여 주는 앱입니다. 캡처보드로 받은 화면에서 진짜 프레임 두 장
사이마다 새 프레임을 만들어 창에 보여 줍니다. 60fps 화면을 OBS로 보내 방송·녹화에도 쓸 수 있습니다.

**새 판을 준비하고 있습니다. 지금은 내려받을 수 없습니다.** 나왔을 때 알림을 받으려면 이 페이지 위쪽에서
**Watch → Custom → Releases**를 고르세요.

- 화면만 부드러워집니다. 게임은 그대로 30fps로 돌고 조작 반응도 30fps입니다.
- 사이 프레임을 만들려면 다음 프레임을 기다려야 해서 화면이 늦게 보입니다(M4 아이맥에서 캡처보드부터 화면까지 약
  100에서 140ms). 빠른 대전 게임에는 맞지 않습니다.

### 필요한 것

- 애플 실리콘 맥, macOS 26 이상
- 맥이 카메라로 알아보는 캡처보드(UVC), 60Hz 설정
- 콘솔에서 HDR 끄기, HDCP 끄기

### 캡처보드가 없다면

「광고」 이 글은 쿠팡 파트너스 활동의 일환으로, 이에 따른 일정액의 수수료를 제공받습니다.

- [AVerMedia StreamLine MINI+ (GC311G2)](https://link.coupang.com/a/jUWe9ANu1s): 시험에 쓴 GC311과 같은 회사의 새 모델입니다. USB 3.0으로 연결하고 1080p 60Hz로 받습니다. Tweencap으로 직접 시험하지는 않았습니다.
- 다른 제품을 고를 때는 'USB 3.0'과 '1080p 60Hz 캡처'가 적힌 것을 고르세요. 상자에 적힌 4K는 대개 TV로 넘겨 주는 화질이고, 맥으로 들어오는 화질이 아닙니다.

### 문의

궁금한 점은 GitHub 이슈로 남겨 주세요.
