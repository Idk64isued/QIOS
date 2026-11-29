# Light Touch on iOS (StikDebug JIT, LiveContainer, GitHub Actions)

Port of LightTouchMac to iOS. Boots iPod touch 2G (n72ap-7E18, iPhone OS 3.1.3) in ~5–10 seconds with JIT.

## Quick start
1. Download `LightTouch.ipa` from Actions → iOS build
2. Sideload via SideStore/LiveContainer
3. Copy your prepared device to `LightTouch/Devices/` and boot ROMs to `LightTouch/Device/`
4. Enable JIT with StikDebug (universal.js for TXM devices) before launching
5. Tap the device to boot

## Build
GitHub Actions: `.github/workflows/ios.yml` — uses Xcode 26+ on macOS 26 runner.

## License
GPL-2.0 — see LICENSE-GPL-2.0.txt
