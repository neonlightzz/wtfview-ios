# WTFView for iOS

Live video and OSD from DJI FPV Goggles V2 (rooted with fpv.wtf / wtfos) on an iPhone, through a
Lightning (or USB-C) camera adapter. This is the iOS port of [WTFView](https://github.com/jersoncarin/WTFView).

iOS apps can't talk raw USB, but iOS does support **USB Ethernet (CDC-ECM)**. So the goggles add an
ECM network interface next to their stock USB functions, and the app reads a TCP stream from them:

```
air unit ─► goggles: dji_gls_wm150 ──(libwtfview_tap.so, LD_PRELOAD)──► wtfview_srv :8554
                     msp-osd UDP 7655/7656 ─────────────────────────────┘     │
                                                             USB ECM (192.168.243.1)
                                                                              ▼
                                         iPhone: WTFView app (VideoToolbox + OSD)
```

* `libwtfview_tap.so` asks DJI's own live-view thread for the H.264 stream (the same stream the
  Android app reads over USB bulk) and hands it to `wtfview_srv` instead of the USB endpoint.
* `wtfview_srv` sends `WTFV` packets (`'WTFV' | u16 port | u16 len | payload`): video on ports
  7660/7661 (frame end / more), msp-osd OSD 7656, air unit telemetry 7655, goggles battery 7650.
* `usb_f_ecm.ko` is the upstream Linux 4.9 ECM gadget function, built for the goggles' kernel.

Measured on the goggles: 1280×720 H.264 High, 60 fps, ~21 Mbit/s, first frame within 0.1 s of connecting.

## 1. Goggles (once, over ADB from a PC)

```sh
cd goggles
sh install.sh            # copies files to /opt/wtfview and enables the video tap
adb reboot               # once, so dji_gls loads the tap
```

Then, each time before using the iPhone (still on the PC):

```sh
adb shell sh /opt/wtfview/wtfnet.sh start
```

`sh install.sh --boot` makes it start at every boot instead. `sh install.sh --remove` undoes
everything (reboot afterwards). Stock USB (DJI Assistant, Android WTFView, ADB, storage) keeps
working while the iPhone link is on; a goggles reboot always returns to the stock USB setup.

## 2. Build the app (no Mac needed)

Push this folder to a GitHub repository. The workflow in `.github/workflows/ios.yml` builds on a
macOS runner. Download **WTFView-unsigned-ipa** from the workflow run's artifacts.

## 3. Sideload

Install `WTFView-unsigned.ipa` with Sideloadly or AltStore and your Apple ID. A free account signs
it for 7 days; re-sideload after that. Enable *Developer Mode* on the iPhone if iOS asks.

## 4. Fly

1. Goggles USB-C → camera adapter → iPhone (the adapter's Lightning passthrough can power it).
2. Check the link (only when started with `sh /opt/wtfview/wtfnet.sh start debug`): open http://192.168.243.1:8080 in Safari. You should see "goggles link OK".
   The goggles' network shows up in Settings as an Ethernet entry.
3. Open WTFView and allow *Local Network* access when asked.

Settings (gear icon): goggles address, OSD on/off, HD OSD font, AU/goggles HUD, stretch, and the
**Last Known Flight** GPS position (taken from the OSD) with Apple/Google Maps links.

## Layout

* `ios/`: the app (Swift, UIKit, VideoToolbox), XcodeGen `project.yml`. LZ4 is from Yann Collet (BSD-2).
* `goggles/tap`, `goggles/srv`: hook and server (build with the Android NDK, armv7a API 21).
* `goggles/kmod`: ECM module build (`build.sh`, WSL/Linux, arm-linux-gnueabihf).
* `goggles/tools/wtfv_client.py`: PC test client (`python wtfv_client.py HOST 8554 10 out.h264`).
