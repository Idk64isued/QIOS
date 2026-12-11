# What Purplish's iPhone OS 2.2.1 log says, and the three fixes it points at

Source: one Purplish 0.3.2 log, 10 December 2026, two boots of `ios2.2.1:n82ap` (iOS 2.2.1 5H11,
iPhone 3G) with three IPA install attempts. Read in full. A third of it was unreadable at first
glance: Purplish has not implemented the syslog MIG routine (`id 418`), so every line **launchd**
tried to log was dumped as raw hex. Decoding those 1,406 blobs gives launchd's full commentary --
service lookups, job starts, check-ins.

Their emulator is high-level (no XNU), so it answers IOKit queries directly. What transfers is
**what iOS userland asks for**, never what the silicon has to do to satisfy it.

## 1. Installing an app on iPhone OS 2: itunesstored, not installd

There is no `installd` process anywhere in the 33-process boot. The installer on this version is
**itunesstored**, woken on demand by a `com.apple.iTunesStore.daemon` lookup. Each of the three
attempts ran the same three steps and died on the third:

```
[app  117.65] IPA handed to iOS: Air Hockey-(AirHockeyPro)-1.1-(iOS_2.2)-96bada...ipa
[launchd-syslog] Mach service lookup: com.apple.iTunesStore.daemon
[proc] 131 /sbin/launchd: posix_spawn(SETEXEC) .../Support/itunesstored
[vfs] 131 open /var/mobile/Media/Downloads/manifest            = -1 No such file or directory
[launchd-syslog] Mach service lookup: com.apple.springboard.migserver
[vfs] 131 open /private/var/mobile/Applications/<UUID>/iTunesMetadata.plist = -1 No such file...
[proc] pid 131 (...itunesstored) exited with 0
```

A new container UUID per attempt, and every open fails. Their own helper (`/usr/local/bin/appinstalld`,
started by a syslogd hijack -- their 2.2.1 rootfs is jailbroken, `/usr/libexec/cydia/startup` is
there) opens exactly one file in the whole log, `/etc/sysinfo.conf`, and does nothing else.

**Fix to try:** `GuestInstaller` writes the container, `Documents`, `Library`, `tmp` and `Foo.app`,
and writes **neither** file itunesstored opens. Write `<container>/iTunesMetadata.plist` and the
`/var/mobile/Media/Downloads/manifest` entry. This is a Swift change, not an emulator patch.
Matches 10.5's measurement exactly: the binary was never executed, so the gate is the app list,
not the signature. Open question for the iOS 6 log: does `installd` exist by then? If so this
route is 2.x-only and there are two paths, not one.

## 2. The charger: every version asks the PMU

Node is `ApplePCF50635PMUPowerSource` (the 3G's NXP PMU; we model the PCF50633, same family).
Discovery and subscription, in order:

- `add_notification(IOServiceFirstMatch, {IOProviderClass: IOPMPowerSource})` -> 1
- `get_matching_services({IOProviderClass: IOPMPowerSource, IOPropertyMatch: {built-in: true}})` -> 1,
  so the node must carry **`built-in = true`** or that lookup comes back empty
- `add_interest_notification(<node>, IOGeneralInterest)` by **configd, CommCenter, SpringBoard, iapd**
- on change: `battery status change -> 5 interest client(s)`

`[host] battery: level 0.40 state 2` -> `host battery 40%, external power, charging`; state 1 is
not charging. SpringBoard being a subscriber is the whole mechanism: the lock-screen charge art
redraws because it was **told**, not because it polled.

Asked for and absent, with no ill effect -- do not implement these:
`IOPMrootDomain -> IOBatteryInfo`, `<node> -> LegacyBatteryInfo`, `<node> -> AppleRawBatteryVoltage`,
`{UPSDevice: true}` -> 0, `{IOPMUBootErrorClear}` -> 0.

**Fix to look at:** whether a charger-state change in `ipod_touch_pcf50633_pmu.c` actually raises the
PMU's interrupt. If it only updates registers, the kext never republishes, nobody gets the
`IOGeneralInterest` notification, and nothing redraws -- which is our symptom. This also kills the
old working rule that "older iOS asks the PMU, newer iOS believes the USB controller": 2.2.1 and
6.x, five years apart, both subscribe to a PMU power source. The variable is whether our PMU
notifies, not which version it is.

## 3. The iOS 2 digitizer interface (for the dropped-touch work)

`add_notification(IOServiceFirstMatch, {IOPropertyMatch: {HIDServiceSupport: true}})` -> 2:
`CMHIDTouchscreen` and `CMHIDButtons`. SpringBoard then sets, on the touchscreen:
`InputDetectionMode = 0`, `QuickSwipePixelThreshold = 9`, `EllipseTipGain = 0`,
`DisplayBrightnessFactor`, the four `ALSIntPeriodOrientation*` keys, `LogLevel = 6`, and
**`UILocked` true when it locks and false when it unlocks**. Held for when the touch traces come back.

## Other things worth keeping

- **FairPlay has no provider.** `fairplayd` runs and checks in, then
  `get_matching_services({IOProviderClass: com_apple_driver_FairPlayIOKit})` -> 0, twice. An
  encrypted App Store binary has nothing to decrypt it there, so moving our store-bought apps to
  Purplish would not work. Do not spend time packaging IPAs for that.
- **The AMC registry shape iOS 2 expects:** `AppleAMCDriver` with `AppleAMCInputStream` and
  `AppleAMCOutputStream`, both class `IOAudio2TransformerStream`; mediaserverd asks
  `{IOProviderClass: IOAudio2Transformer}` seven times and takes `IOServiceFirstPublish` on
  `IOAudio2Device` -> 3. Codec node is `AppleWM8991Audio`, with mediaserverd claiming
  `exclusive access owner`. Context for the crunchy-audio work.
- SpringBoard polls `IOPMrootDomain -> "Supported Features"` about **150 times** during boot and gets
  "not found" every time, harmlessly. Same for `IOPMrootDomain externalMethod(selector 0)` returning
  unsupported. Do not chase either.
- Also failing harmlessly, all the way to a Home screen: `com.apple.bsd.dirhelper` (22x),
  `PurpleFBServer`, `com.apple.eventpump`, `/dev/klog`, `/etc/asl.conf`, `/usr/lib/asl`, and
  IPConfiguration / EAPOLController / PPPController / wifi.aeropuerto (each fails a lookup, then
  registers).
- SpringBoard checks `/Library/MobileDevice/ProvisioningProfiles` and `/AppleInternal/Applications`
  at startup.
- No dyld shared cache on 2.2.1 (`dyld_shared_cache_armv6` is not in the IPSW); dyld loads each
  dylib itself.
- Nothing graphics-side transfers: `AppleMBXDevice` -> 0, `GL off (software CA)`, and
  `CA_ENABLE_MBX2D=0` injected into the launchd job environment. Their iOS 2 has no GPU at all.
- Their own banner: `profile ios2.2.1 is in bring-up and untested; iOS 6.1.3 is the supported target.`
- Their profiles include **3.1.3 on n88ap** -- the same board we run 3.1.3 on.

---

# The iOS 6.1.3 log (iPhone 4 / n90ap), 10 December 2026

Same source, second capture: a clean boot of `ios6.1.3:n90ap` built from Apple's own
`iPhone3,1_6.1.3_10B329_Restore.ipsw` (902 MB download, 34,084 files, 1,583 MB rootfs, 178 s), then
Setup, Camera, Maps and Weather. No games. On this version Purplish implements the syslog routine,
so the guest's own daemon output is in the log as plain text.

## 1. Weather, Stocks and Maps work, and not one bit of it needs a jailbreak

```
[weather] stand-in server (Weather, Stocks, Maps) on 127.0.0.1:64184
[net] dns 127 gspa21.ls.apple.com              type 1 -> weather stand-in 198.18.0.80
[net] dns 127 iphone-wu.apple.com              type 1 -> weather stand-in 198.18.0.80
[net] dns 127 apple-mobile.query.yahooapis.com type 1 -> weather stand-in 198.18.0.80
[net] dns 127 mesu.apple.com                   type 1 -> NXDOMAIN (update host blocked)
[seed] TrustStore: 151 root certificates added
```

Three pieces, all host-side:

1. **Seed the guest's TrustStore** with current root certificates (151 of them). A 2013 trust store
   cannot validate anything issued today, so every HTTPS call fails before this.
2. **Intercept DNS** for the dead endpoints and point them at one local stand-in server, which
   answers Weather, Stocks and Maps.
3. **Blackhole `mesu.apple.com`** so iOS stops trying to update itself.

Maps goes through the same server as a tile proxy:
`[maps] GET /tile?&style=7&size=0&scale=2&v=125&z=18&x=49265&y=96144 -> 200 14758 bytes (tiles 200, failed 0)`
plus `/config/prod-resources-hidpi-20`. 200 tiles, none failed.

Their jailbreak (`/usr/libexec/cydia/startup`, the syslogd hijack that starts
`/usr/local/bin/appinstalld`, also `/usr/local/bin/thermtgraphrelay`) is present on the iOS 6 rootfs
too, but it is for **their app installer**, not for any of this. Nothing above touches the guest
filesystem.

## 2. The GL banner -- what we went looking for

```
[gles-angle] context api=0 renderer=Apple A18 Pro GPU version=OpenGL ES-CM 1.1 Metal - 105
[gles-angle] context api=2 renderer=Apple A18 Pro GPU version=OpenGL ES 3.0 Metal - 105
[gles] host GL up: OpenGL ES-CM 1.1 Metal - 105 / Apple A18 Pro GPU, present by IOSurface
```

**Their ES1 context says `OpenGL ES-CM 1.1`. Ours says `OpenGL ES 1.1`.** That is the exact phrase
patch 0049 tested for and 0059 had to abandon ("ANGLE does not use it"). ANGLE *does* write it --
just not for whatever context we end up with. Ours also reports `renderer=ANGLE 2.1.1 git hash:
3d5feae4378f` where theirs reports `renderer=Apple A18 Pro GPU` with a Metal backend.

So either we are on a different ANGLE build, or our "ES 1.1" context is not actually ANGLE's ES1
emulation at all. That is worth settling before any more PVRTC work, because 0049's whole premise is
that the emulated ES1 context behaves differently from the ES3 one.

## 3. Our GL memory cap is 12x smaller than theirs

```
[gles] GL objects hold 64 MiB (cap 4096 MiB)
```

Ours is **320 MiB**. Kitten Cat needs ~1136 MiB decoded at 32bpp, ~568 MiB at 16bpp, ~142 MiB
compressed, and OOMs even with smaller-textures on. Another emulator on the same class of phone runs
with a 4096 MiB cap. Patch 0072 already reports `os_proc_available_memory()` and says "ours, not the
phone's" above 512 MiB; this is independent confirmation. **Raising the cap is the Kitten Cat fix to
try**, before any more texture-format work.

## 4. The GLES front end's dispatch table, same code as ours

```
[gles] OpenGLES front end (contrib/gles-public): 508 gl exports, 220 to hand thunks, 288 forwarded
       (name table version 0xf31a2b68), host protocol 1; ES 1.1 + 2.0 (GLEngine.bundle); IOSurface
[gles] dispatch layout from the @encode's count, named by the exports:
       914 slots, 311 named, 603 unknown to the name table (version 0xf31a2b68), host protocol 1
```

914 dispatch slots in iOS 6.1.3's GLEngine, **603 of them unknown to the name table**. Same
`contrib/gles-public`, same 508 exports we carry. Any game that reaches one of the 603 goes nowhere.
Worth checking our own numbers against this when a game log next comes in.

## 5. installd exists on iOS 6, so there are two install paths

```
[proc] 150 /sbin/launchd: posix_spawn(SETEXEC) /usr/libexec/installd --idleExit
[launchd log] Check-in of service: com.apple.mobile.installd
```

Confirmed: the `itunesstored` + `iTunesMetadata.plist` route is **2.x-only**. By iOS 6 there is a
real `installd` with a `com.apple.mobile.installd` service. Whatever we write for iPhone OS 2 does
not generalise upward.

## 6. The charger, third data point

`AppleD1815PMUPowerSource` (the iPhone 4's PMU), with **13 processes** taking
`add_interest_notification(..., IOGeneralInterest)` on it -- against 4 on iOS 2's
`ApplePCF50635PMUPowerSource`. Three versions, three PMUs, one mechanism. The old rule that newer
iOS believes the USB controller is dead; what differs is only how many listeners there are.

## 7. Camera and location

Camera is the **host phone's camera** piped in: `[camera] start back 2592x1936: host camera`
(the iPhone 4's real still size) and `start back 1280x720` for video, 127 frames in one session,
`[camera] jpeg NxN: ok, N bytes` through an `AppleJPEGDriver` service. The guest's own CoreMedia
stack drives it -- it sets `FlashMode`, `FaceDetectionEnabled`, `RedEyeReductionParams`,
`MinimumFrameRate`, `FastSwitchMode`, `ClientMaxBufferCountHint` as stream properties.

Location: `locationd` runs and takes PMU interest like everything else, but with the network down in
this capture it got `PBRequester failed ... https://gs-loc.apple.com/clls/w` (NSURLError -1009).
`gs-loc.apple.com` is the Wi-Fi-positioning endpoint -- another candidate for the stand-in server.

Synthesised HID services on this board: `CMHIDTouchscreen`, `CMHIDButtons`, `CMHIDAccelerometer`,
`CMHIDGyro`, `CMHIDCompass`. Audio codec is `AppleCS42L61Audio`. Also present: `AppleVXD375` (video
decode), `AppleH1CamIn`, `AppleJPEGDriver`, `AppleM2ScalerCSCDriver`.

## 8. Two failures of theirs worth knowing

- **`timed` crashes on every boot**: `Assertion failure in -[TimeZoneManager setSourceTimeZone:]`
  -> `NSInternalInconsistencyException: Invalid parameter not satisfying: [self isValidSource:...]`
  -> `libc++abi: terminate`. Their time daemon dies.
- **No baseband**: `get_matching_service {AppleBaseband} -> 0` 157 times, and
  `SpringBoard: No AppleBaseband service detected. Cellular data disabled.` We model a fake modem;
  they do not model one at all.

---

# Third log: iOS 6.1.3 with a game running (10 December 2026, 11:03)

Same board, 30,960 lines. This one has Camera, Maps, Weather, Photos, Music **and** a third-party
game -- `DespicableMe` 1.0.0k, launched from `/var/mobile/Applications/28FF033B-.../DespicableMe.app`,
so an install had already succeeded on iOS 6 in an earlier session.

## 1. PVRTC: they keep it compressed on the ES3 context, and the game renders

```
[gles-pvrtc] ES3 host context has GL_IMG_texture_compression_pvrtc: PVRTC stays compressed
```

and from the game's own build log:

```
.../src/video/GLES20/GLES20Driver.cpp:379: info:     PVRTC_COMPRESSION
```

**Correction, written after checking our own source rather than only the logs: we already knew
this.** `hw/arm/gles-host.c` carries that exact log line as a quoted example, beside the comment
"Purplish (olliemunday), which drives the same contrib/gles-public front end through the same ANGLE
on Metal, keeps PVRTC compressed and renders Wipeout 2 correctly", and patch 0059 already acts on
it by refusing the emulated ES 1.1 context by version **number** rather than by the "ES-CM" phrase.
What was out of date was ROADMAP.md, which still said they decode on the CPU; that has been fixed.

What the 10 December logs add is only confirmation at a larger scale -- a PVRTC-heavy game
(DespicableMe, whose own build log prints `PVRTC_COMPRESSION`) rendering on their ES3 context. The
useful conclusion stands and was already the code's: our black 2bpp artwork and black Infinity Blade
are more likely our ES1 context or our own byte-size arithmetic than an ANGLE limitation.

Note the version strings again, because they bear on which context is which:
`api=0 -> OpenGL ES-CM 1.1 Metal - 105`, `api=2 -> OpenGL ES 3.0 Metal - 105`.

Texture formats logged during the game were `0x1908` (RGBA, 186), `0x1906` (ALPHA, 23), `0x80e1`
(BGRA, 2), `0x190a` (LUMINANCE_ALPHA, 1) -- no PVRTC codes, so compressed uploads evidently do not go
through the same logging path. The guest is told `GPU supports 128 uniforms, 16 attributes and
8 samplers`.

## 2. The Maps stand-in does more than tiles

```
[maps] GET  /config/prod-resources-hidpi-20 -> 200 2071 bytes
[maps] GET  /tile?&style=7&size=0&scale=2&v=125&z=18&x=49263&y=96147 -> 200 12176 bytes
[maps] GET  /tile?&style=0&size=0&scale=2&v=107&z=16&x=12315&y=24035 -> 200 14128 bytes
[maps] POST /revgeo.arpc 105 bytes -> 291 bytes
[maps] POST /fwdgeo.arpc 188 bytes -> 12 bytes
```

Two tile styles (7 and 0), a resource manifest, plus **reverse and forward geocoding** over Apple's
`.arpc` protobuf endpoints. 200 tiles in a session, none failed. So the stand-in is not a tile
mirror -- it implements a slice of the GeoServices protocol.

## 3. What it would take on our side, by effort

Ordered cheapest first. None of it needs a jailbreak; theirs is only for `appinstalld`.

1. **Seed the guest TrustStore** (`[seed] TrustStore: 151 root certificates added`). Writing current
   root certificates into the guest image before boot. We already write into guest images
   (GuestInstaller, FirmwareKit), so this is a Swift change with no emulator patch. **Nothing else
   network-facing can work without it** -- a 2013 trust store cannot validate a certificate issued
   today, so every HTTPS call fails first.
2. **Location on the 3GS.** We already model a GPS receiver (`ios_baseband_gps.c`,
   `docs/baseband/gps.md`). Feeding it from the host's CoreLocation is a bridge into a device we
   already have. Wi-Fi positioning (`gs-loc.apple.com`) is a separate stand-in and not needed if the
   GPS path works.
3. **DNS redirect.** Needed to point the dead hosts somewhere. Depends on how our guest networking
   resolves; a slirp-style user-mode stack has a DNS forwarder that can be given rules.
4. **A Weather stand-in.** `iphone-wu.apple.com` and `apple-mobile.query.yahooapis.com` are both
   dead, so certificates alone will not do it -- something has to answer in the shape iOS 6 expects.
   Protocol work, but a small surface. Purplish's code is GPL-3, so ours would have to be written
   fresh from the wire format.
5. **A Maps stand-in.** Tiles are easy; `revgeo.arpc` and `fwdgeo.arpc` are protobuf endpoints that
   have to be reverse-engineered. Much larger than Weather.
6. **Camera.** This is the one where being a machine emulator costs us. They synthesize an IOKit
   service and pipe the host camera in. We would have to model `AppleH1CamIn` (and the JPEG and
   scaler units) well enough that the guest's real kext binds and streams. A device model, not a
   shim.

---

# installd on iOS 6.1.3: the whole install chain, from the third log

An app really was installed during that capture (`DespicableMe`, from
`/var/mobile/Applications/28FF033B-4099-4292-AA49-76F8BC55267D/`), about 26 seconds before it
launched. The chain, in order:

```
[ipa-server] listening on http://127.0.0.1:64861
[ipa-server] GET  /m/1.0.0%20with%20data.ipa          <- the manifest
appinstalld[159] ADDRESPONSE - ADDING TO MEMORY ONLY: http://127.0.0.1:64861/m/1.0.0 with data.ipa
[vfs] 159 open /private/var/mobile/Media/Downloads/manifest.plist
[launchd log] Mach service lookup: com.apple.itunesstored.xpc
[vfs] 170 open /var/mobile/Media/Downloads/2035699179791185450/iTunesMetadata.plist
[vfs] 170 open /var/mobile/Media/Downloads/2035699179791185450/thumbnail
[vfs] 163 open .../SpringBoard.app/SBDownloadProgressTrack@2x~iphone.png
[vfs] 163 open .../SpringBoard.app/SBDownloadProgressFill@2x~iphone.png
[ipa-server] GET  /c/1.0.0%20with%20data.ipa
[ipa-server] HEAD /i/1.0.0%20with%20data.ipa
[ipa-server] GET  /i/1.0.0%20with%20data.ipa          <- the payload
[launchd log] Mach service lookup: com.apple.mobile.installd            (x many)
lsd[166] LaunchServices:(called by PID 150) Identifiers file does not exist.
lsd[166] LaunchServices:(called by PID 150) Creating new identifiers file.
[vfs] 166 open /private/var/db/lsd/com.apple.lsdidentifiers.plist
[vfs] 166 open /var/mobile/Library/Caches/com.apple.LaunchServices-045.csstore
[vfs] 163 open /var/mobile/Library/SpringBoard/applicationstate.plist
```

PID 150 is `installd`, 159 is their `appinstalld`, 163 SpringBoard, 166 `lsd`, 170 `itunesstored`.

**This is an OTA / enterprise-style install served from localhost**, not a hand-built container.
Three endpoints: `/m/` the manifest, `/c/` fetched once (artwork), `/i/` the payload, with a HEAD
before the GET. Everything after the manifest is stock iOS: **itunesstored** stages the download in
`/var/mobile/Media/Downloads/<item-id>/` with an `iTunesMetadata.plist` and a `thumbnail`,
**SpringBoard** draws the download progress ring on a placeholder icon, **installd** performs the
install, **lsd** writes `com.apple.lsdidentifiers.plist` and the `LaunchServices-045.csstore`, and
SpringBoard updates `applicationstate.plist`.

installd's own file activity is thin -- it opens `SystemVersion.bundle` 156 times, then
`<app>.app/Contents/PkgInfo` and `<app>.app/Base.lproj`, a bundle sanity check. The work is in the
Mach service, not in open() calls.

**The implication for us is large.** On 6.1.3 we may not need to build containers by hand at all:
serve an OTA manifest plus the IPA over HTTP that the guest can reach, and iOS installs it itself,
with the progress ring and the LaunchServices registration done by the real daemons. That needs the
same host HTTP server the Weather/Maps stand-in would need, so the two jobs share a foundation.

**And `iTunesMetadata.plist` matters on both versions, not just 2.x.** Every built-in
`/Applications/<App>.app` is probed for one (58 opens in a boot), and the staged download carries
one. What differs is only who acts on it: on 2.2.1 there is no installd, so itunesstored does the
install itself; on 6.1.3 itunesstored stages and installd installs.

Also: `fairplayd` runs as `fairplayd.N90` (board-suffixed) and `fairplayd.versioned`, and
`AppleMobileFileIntegrity` is opened 1,530 times across the session -- code signing is exercised
constantly and passes.

---

# Final sweep across all three logs

A last pass over everything: the full path inventory of both iOS 6 captures (1,018 and 836 unique
guest paths), every distinct guest syslog message, and every non-`[vfs]` tag. What follows is what
had not already been written down.

## Things that change what we would build

**`/var/mobile/Library/Caches/GeoServices/networkDefaults.plist`.** GeoServices keeps a network
configuration plist, alongside `ResourceManifest.pbd` and `ActiveTileGroup.pbd`. If the endpoint
hosts live in that file, Maps can be pointed somewhere else by **writing a plist as root** -- which
our agent already does -- with no DNS interception and no `/etc/hosts` edit. Unverified, and worth
checking before any redirect work: it would be the difference between a config change and a network
layer. Neither `GeoServices` nor `/etc/hosts` appears anywhere in our tree today.

**Games do network at launch.** DespicableMe spends its first seconds on reachability checks against
`lv.appads.com` and `lv1.appads.com` (the Burstly ad SDK) -- 47 log lines before it settles. Worth
holding next to our own black-screen games: an ad SDK waiting out a dead network at startup looks
exactly like a hang, and our guests have had a dead proxy in front of them until `fixWebProxy` runs.

**`/AppleInternal/Lockdown/.hactivateoff`.** Checked at boot; its presence turns activation off. We
reach the same end by writing the activation state through the agent (`GuestAgent.swift`), so this is
a simpler lever we are not using rather than a missing capability. Noted in case the current route
ever stops working.

**`[gfx] direct present: N frames, composed N` / `composed: N frames (why: layers N)`.** They skip
compositing entirely when the guest has one layer and go straight to presenting it. Ours always
presents the one framebuffer we model, so this is not a fix for us -- but it is the same question our
drawable/offscreen counting has been circling, stated as a two-way decision with a reason code.

## Their defects, for calibration

These are theirs, not ours, and are useful mostly as a reminder of what high-level emulation costs:

- `[ipc] send id N pid N: bad OOL 0x… size N -> INVALID_MEMORY` -- **404 times**. Out-of-line Mach
  memory passing fails repeatedly.
- `[bsd] __mac_syscall("Sandbox", …) -> ok` -- 107 times. The sandbox is stubbed to always succeed.
  We run the real one.
- `timed` dies on every boot: assertion in `-[TimeZoneManager setSourceTimeZone:]`, uncaught
  `NSInternalInconsistencyException`, SIGABRT with a register dump.
- `locationd` 27x `Launch Services: Unable to find app identifier com.apple.locationd` /
  `Registering unknown app identifier … failed` -- their LaunchServices database is incomplete.
- Camera: `*** ERROR: FigCreateIOSurfaceFromJPEG returned -N`, and `assetsd` cannot generate
  thumbnails or previews for the `.MOV` files the camera produced (`AVFoundationErrorDomain -11800`).
  So camera video is only half working over there.
- A list of sysctls iOS 6 asks for and they do not implement: `kern.monotonicclock`, `kern.waketime`,
  `kern.setthread_cpupercent`, `kern.ipc.io_policy.throttled`, `net.inet.ip.scopedroute`,
  `net.statistics`, `vfs.generic.noremotehang`, `debug.jetsam_diagnostic_mode`. Real XNU gives us all
  of these for free.
- They do model jetsam: `[jetsam] background: killing suspended pid N (/Applications/Weather.app…)`.

## Smaller notes

- Audio on the iPhone 4 board is `AppleCS42L61Audio`; mediaserverd claims `exclusive access owner`
  and matches `IOAudio2Transformer`, the same shape as iOS 2's AMC. `audio_device_arbitrator` runs
  and exits. `get_property(AppleCS42L61Audio, "output channel layout") -> not found` 11 times,
  harmlessly.
- Managed Preferences is a live path on iOS 6: `/Library/Managed Preferences/mobile/*.plist` and
  `/var/Managed Preferences/mobile/*.plist` are read for springboard, locationd, CoreMotion, carrier,
  operator, MobileWiFi and more. A supported way to set guest defaults without touching an app's own
  preferences.
- `/var/keybags/systembag.kb`, `/var/db/FIPS/fips_data`, and `cc_fips_test -P` at boot
  (`FIPS USER Space POST Success!`).
- `backboardd: Received a GSEvent that is not designated as being routed to frontmost (type N),
  forwarding to the System App` -- 34 times. The iOS 6 HID event routing path, for whenever the
  touch work comes back.
