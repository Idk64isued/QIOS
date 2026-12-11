<div align="center">

<img src="ios/App/Assets.xcassets/Logo.imageset/Logo.png" width="120" alt="Halcyon">

# Halcyon

**Forward thinking, legacy reborn.**

*Formerly Light Touch for iOS (QIOS)*

</div>

# Roadmap to 1.0

Where this port stands, what 1.0 needs, and what is deliberately left for later. Written at update 83.

What changed in each update is in [CHANGELOG.md](CHANGELOG.md). Why each emulator patch exists is in
[ios/README.md](ios/README.md) — that file is the real technical record and worth reading before changing anything
under `ios/patches/qemu-ios`.

## What 1.0 means

Not "everything works." It means the port feels finished: the first ten minutes are clean, the things it claims to
do it does everywhere, and when something breaks you can tell why.

- [ ] **Installs are reliable on iOS 3 through 6.** Working as of update 75 (the 55-style rebuild: skip installd on
      iOS 6, unlink the install cache and icon caches, restart installd and SpringBoard, poll for the rebuild).
      Needs to stay working — it has regressed before.
- [ ] **Installing does not wedge the system.** Every install restarts SpringBoard, which force-closes every running
      app. Update 82 (patch 0032) gives back the GL memory those apps leave behind. Confirm before closing this.
- [ ] **Boot is tolerable and the first screen explains itself.**
- [x] **iPad does not come up sideways.** Update 98. Its panel is mounted landscape and the guest lays its portrait
      UI out inside that scan; only the 3D view turned the picture to match, so every other view showed it on its
      side. All four views now take the turn from the scan itself. Rotating by hand works; the device still can't
      report its *own* orientation on 3.2 (below).
- [ ] **The test set genuinely works**, not just "draws something": Where's My Water, Need for Speed, Super Monkey
      Ball, Crash Team Racing, Wipeout 1 and 2, Minecraft PE.
- [ ] **The iOS 6 look, tilt, simulated GPS and the icon are consistent** in every screen that offers them. A
      setting that exists in one place and not another reads as unfinished even when it works.
- [ ] **Reports are small enough to send and say what went wrong.** The log splits at 32 MB as of update 81.

## Open, with what is already known

**Wipeout 1 and 2 — black shapes.** Obstacles drew solid black. `glProgramUniform*EXT` (EXT_separate_shader_objects,
slots 892-910) were being dropped; GLKit's effects set their uniforms through them, so colour and lighting stayed at
zero. Patch 0032 forwards them. **Wipeout 1 confirmed working.** Wipeout 2 runs but is too slow to play; not yet
looked at, and worth separating from the heat below before anything is blamed on the renderer.

**Wipeout feeling slower the longer it runs — answered: heat, not a leak.** The iPhone 4 run flips to thermal
*serious* at 40 s and stays there; the CPU figure stays pinned near 108% of a core while the frame rate collapses,
which is a throttled clock and not slower code. The footprint climb that looked like the cause is the guest's 512 MB
of RAM being touched page by page plus a 256 MB code cache filling, both bounded, and the seven-minute iPod touch 2G
run goes down as often as up. Patch 0051 and the thermal lines put all of this in the log. Nothing open here beyond
reducing the heat itself.

**Minecraft PE — runs with graphics capture on, and that is the lead.** Ninety seconds at 35-45 fps with capture on;
crashes on launch with it off, same build and settings. What capture does at a hidden target's unbind is read it back,
and a readback finishes the pass -- so the diagnostic is supplying a synchronisation the bridge does not. ES only
orders a render-to-texture against a later sample within one context, and this session ran two. Patch 0053 adds
Settings ▸ Graphics ▸ Finish hidden passes to test exactly that without the readback's cost. **If "Wait" makes it
run, the fix is a flush when a shared object changes hands, not on every unbind.** If it does not, the theory is
wrong and the readback is doing something else. GL memory was already ruled out at 65 MiB of a 512 MB cap.

**NFL Pro 2013 — draws now, with a white box where its offscreen passes should be.** All three of its framebuffers
are still claimed as "the screen". Patch 0052 does not fire for it: that fix assumed the app sizes its colour
renderbuffer after attaching it, and this one never sizes it at all. Patch 0055 adds the one fact that decides
between the two possible fixes -- whether the three claims name one renderbuffer or three. One run with it answers
the question; until then do not write a third guess.

**SimCity Deluxe — black squares over the menu.** No GL errors anywhere in its section. A paletted ES 1.1 texture
(`GL_PALETTE8_RGBA8_OES`, 16x16) decodes to flat white, which is either a failed palette read or a perfectly normal
white-dot texture; patch 0055's palette line separates them.

**Kitten Cat Simulator — needs a longer look.** Ten seconds in the 10.4.3 run, no framebuffer wrongly claimed, two
intervals of "NO DRAWS" and a black drawable. Too short to conclude anything.

**Wipeout 2 — CPU-bound, not degrading.** Flat 2-7 fps over 222 seconds with the CPU pinned at ~105% of one core, and
Minecraft hit 44 fps in the same session at the same thermal state. So this is not heat and not a leak. Whatever makes
Wipeout 1 feel worse the longer it runs is a separate question and has not been measured.

**Apps on iPhone OS 2 install but do not open — now one step from the answer.** The 2.2.1 run went through the
device's own installer for the first time: six staging stages and then `Error = ApplicationVerificationFailed`. So
lt-install loads (10.4.2's classic binding, confirmed on device), installd runs, and only AppSync is missing from
it. The app itself is ruled out: armv6, needs iOS 2.0, re-signed with SHA-1, byte-for-byte on the device.

**There is no installd to put AppSync into on iPhone OS 2.** `com.apple.mobile.installd.plist` and
`com.apple.installd.plist` are both absent, nothing in LaunchDaemons has "install" in its name, and
`/usr/libexec/installd` cannot be read either. Several updates were spent inserting `libappsync.dylib` into a job
that does not exist on this version. Something answers the install request and runs through `VerifyingApplication`
before refusing -- finding out what that actually is, on the device, is the next step, and it must not be guessed
from memory again.

Separately: nothing is wrong with the apps themselves. armv6, asking for a version this device is, re-signed with
SHA-1 over their real code, byte-for-byte on the device, entries shaped like iOS's own, all notifications sent. And
`amfi_allow_any_signature=1` is confirmed working from serial.log -- "AMFI: Invalid signature but permitting
execution". 10.5 asks the device to open the app after installing it and reports whether the kernel ever saw the
binary; that one line decides whether the remaining work is signing or the app list.

**Games that used to work and reportedly stopped — fixed and confirmed.** Two separate causes, both found, and the
20:37 report confirms **Angry Birds 1.0, Kitten Cat Simulator, SimCity Deluxe, Flick Kick, Subway Surfers and
Minecraft** all drawing real colour. Office Jerk needed a third fix (patch 0062): the second context did not have to
rebuild the shared surface to take it, because `eglBindTexImage` binds one pbuffer to one texture process-wide and
the release before it is not scoped to a context. The surface now has an owner.

The big one was **PVRTC**, fixed in this update by patch 0059: the check that was supposed to keep compressed PVRTC
away from the emulated ES 1.1 context looked for the spelling `OpenGL ES-CM 1.1`, and ANGLE reports `OpenGL ES 1.1`.
It never matched, so it never refused anything. With "Smaller textures" off, the 6 December report plus photographs
confirm **Shadowgun, Need for Speed Shift, Pocket God and Flick Kick Field Goal** all rendering correctly.

The second was **Office Jerk** alone, and patch 0060 fixes it. One IOSurface per process, `gles_host_init` per
context: the second context asked for the panel's size, the surface was rebuilt at that size, and the first
context's colour attachment went with it -- `GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT` (0x8cd6), permanently, while
CoreAnimation kept presenting 320x480. Of the seven apps in that report, Office Jerk is the only one with two
contexts and the only one with a broken framebuffer. A new context now adopts the frame buffer that is already
there; a process with one context is unchanged, which is every other app.

0056's mistake is not repeated: that one remembered a number that outlived the app that set it. 0060 asks the live
surface, so when there is nothing to adopt there is nothing to read.

**To test:** Office Jerk, then **Kitten Cat Simulator** (960x640, expected to be the same bug and so also fixed),
and **Angry Birds 1.0**, which has not been tried since 0059.

**Flick Kick Field Goal (sif.KIKFG2011) — fixed.** The white box over the lower half was PVRTC, like the rest. The
6 December photograph shows the full stadium, crowd, field and NEW HIGHSCORE. Its log section had always been clean
-- no refusals, no incomplete framebuffers, 640x960 throughout -- which is exactly what a texture decoded wrong on
the host looks like from the guest's side, and is why it sat unexplained for so long.

**FIFA 14 — crashes before it creates a GL context.** Not a graphics bug. Update 80 added install-time diagnostics
(binary slices, MinimumOSVersion, UIRequiredDeviceCapabilities) that have not been read yet. Deferred: likely a
rabbit hole.

**Goat Simulator Z — free play mode does not start.** Needs a log.

**iPad — the device can't report which way it is facing.** The sideways picture is fixed (update 98); this is the
rest. `GuestAgent.orientation()` asks the guest agent, whose `orientation` op resolves SpringBoard's
`SBGetUIOrientation` and then checks the first eight bytes of that function against a hardcoded signature for
3.1.3 (iPod touch 2G, build 7E18). The iPad runs 3.2, the bytes differ, and it returns `-ENOSYS` rather than guess
another firmware's MIG wire ABI — the right call, since that call is an unbounded `mach_msg` and a wrong guess can
hang or kill SpringBoard. So the screen doesn't follow a game that rotates itself.

To fix it properly we need 3.2's `SBGetUIOrientation` prologue bytes *and* confirmation that its message id
(`0x1e8496`) and reply layout match, which means reading the iPad's own `SpringBoardServices`. Note also that the
agent binary comes from the Mac release's guest tools (`contrib/it-agent/build.sh`), not from this repo, so an
agent-side fix needs that established first; a host-side or app-side route may be cheaper. Worth doing: make the
refusal report the bytes it found instead of a bare "not supported", so one log from the device is enough to add
the signature with evidence rather than guesswork.

**Screenshots are saved as the panel scanned them**, with no turn applied, on every device. On a phone that matches
what the real hardware did (a landscape game's screenshot really was a 320x480 portrait image with sideways
content), so this is left alone deliberately; on an iPad it means a sideways file. Upstream folds its own
`guestTurn` into capture (`PanelCapture.quarterTurns`). Low stakes, and changing it risks regressing the phones.

**Monopoly (both) — OES_matrix_palette.** Classic asks `GL_MAX_VERTEX_UNITS_OES` and dies ~23 s into starting a
game; Here & Now calls `glCurrentPaletteMatrixOES`, `glMatrixIndexPointerOES` and `glWeightPointerOES`, all
unimplemented, and falls over partway through a game. Update 92 answers the query honestly, which may get past the
crash, but the extension itself is not implemented: the animated pieces need vertex skinning done host-side
(weighted matrices applied to positions and normals before the draw).

**Music on iPhone OS 2 — working. Now a quality problem rather than a silence problem.** The AAC parameter block
was form 7 with extra bits set (`0x0c17`) and the check was an equality test against 7, so nothing was ever
decoded. Patch 0063 fixed it and the 7 December log shows real buffering for the first time — 378, 294, 305,
317 ms, where every previous run said 0 — with one decode failure in a three-minute run.

What is left is delivery. The iPod touch 2G hands audio over in lumps and runs dry once or twice every fifteen
seconds, with the pace control stretching playback to 86% to cover it. 10.6 makes the refill mark follow the
device and puts the producer's measured rate in the log, which is what separates "this device cannot make sound
fast enough" from "it arrives in lumps". Those need different fixes and today they look identical.

**Installed apps on iPhone OS 2 — answered: it is not the signature.** 10.5's launch probe asked the device to
open a freshly installed app and watched the kernel: *no sign of the binary being executed, so SpringBoard did not
get that far — the app list or LaunchServices is the place to look, not the signature.* The code-signing work was
aimed at the wrong thing. Separately, there is no installd launchd job on 2.2.1 at all, so the AppSync insertion
route does not exist on that version.

**Speed — the chaining question is closed, and it was a measurement error.** `nothing to chain from 93%` was
never a fault: a block leaves by a patched direct jump or through the jump cache, neither returns to the main
loop, and a cache miss is the thing that does — arriving with nothing to chain from because an indirect jump has
no patchable slot. The misses and the loop returns are the same quantity (320M against 178M in 568 s).

Worse, `Minsn/s` counts only loop dispatches and so understates execution by roughly thirty times. An emulated
iPhone 4 cannot hold Infinity Blade at 34.7 fps at 0.62 Minsn/s; the jump cache was serving 9.2 M lookups a second
in the same window. 10.6.1 makes the line say so (patch 0068).

What the numbers do show is contention: 70% of misses are a slot holding a different pc rather than a cold one, so
patch 0067 takes the jump cache from 16K to 32K entries for 6 MiB. The next session's `jc-miss` percentage says
whether it was worth it. If it drops and nothing feels faster, the remaining cost is elsewhere and the honest next
step is counting instructions actually retired rather than inferring from the loop.

**PVRTC — the native passthrough is ours, and upstream does not do it.** Upstream decodes PVRTC on the CPU in
every case, because no GL outside iOS has it. Our toggle hands it to the host compressed instead, and the
per-context refusal that makes that safe was checking for a version string ANGLE never writes, so the emulated ES
1.1 context kept PVRTC compressed and drew whole artworks white. Patch 0059. Before touching this again: the
setting is off by default and should stay that way until a run with 0059 proves the refusal fires.

## Experimental, and why

**Keep Textures Compressed** (update 86, off by default). PVRTC artwork handed to the host GL as it is rather than
decoded to RGBA at 8x the memory. It trades this decoder's exact output for the host driver's, so it can change how
a game looks; every refusal falls back to decoding, and the setting turns it off per device. Worth testing broadly
before it could ever be a default.

## Jailbreaking a device that already exists

Wanted, and deliberately left until 1.0 is out, because it is bigger than it looks. Scoped on 2026-11-23 so the
next attempt does not start from zero.

**It is not "copy Cydia in."** `--jailbreak` patches the kernel's sandbox — Seatbelt and `sb_evaluate` — and those
patches are baked into the device's base during preparation. `Packages/FirmwareKit/Sources/FirmwareSchema/`
`PreparationChanges.swift` records four rounds of getting them right, each board- and version-specific:

- serial 6 (`87176ebc`, iOS 5/6/7): the kernel's Seatbelt was stock, so sandboxed apps died when Substrate's
  library loaded
- serial 7 (`c4ad1d50`, iOS 4): the sandbox patch missed `sb_evaluate` on 4.x, same symptom
- serial 18 (`3eb0c3c3`): the patch left `sb_evaluate`'s action byte empty, so the kernel killed a sandboxed
  daemon that switches profile on exec — BTServer restarted all session on boards that keep it

**Why "later" is hard.** A device is `base/` (prepared, read-only: `kboot.bin`, `nor.bin`) plus `overlay/` (its
NAND and a writable NOR copy — where every installed app lives). Jailbreaking after the fact means a patched
kernel married to a filesystem built without one, plus Cydia and Substrate placed into a system that is already
running. Each of those can leave a device that will not boot, which costs more than the apps it was meant to save.

**The shape a working attempt would probably take**, in order of what to confirm first:

1. Can the sandbox patches be applied to an existing `base/kboot.bin` on their own, outside a full preparation? The
   kernel is a separate file from the NAND, so if yes, the overlay never has to be touched and most of the risk
   goes away. Confirm this before anything else — it decides whether the feature is cheap or expensive.
2. Cydia and Substrate are files. The guest agent already installs apps into a running device (`put`, `lt-unpack`,
   `chown`, the icon-cache rebuild in `GuestInstaller.swift`), so placing them at runtime is the part that is
   already solved.
3. AMFI is not an obstacle here: the serial log shows `AMFI: Invalid signature but permitting execution`, so
   unsigned binaries already run. None of a real jailbreak's exploit work applies.
4. Take a backup first, and make the option reversible (keep the stock `kboot.bin` beside the patched one) so a
   failed attempt is a setting away from undone rather than a lost device.

## Tried and not working: OES_matrix_palette (update 95)

Implemented in patch 0039 and tested on a device: with it on, **Monopoly is worse than with it off**, and no other
game improves. It stays off by default, where it costs nothing — update 92's answer of "no palette here" is what
makes classic Monopoly run, and that is untouched.

Do not assume the idea is wrong; the blend arithmetic was checked against hand-computed values (identity,
translation, rotation, two bones to a midpoint, partial weights, normals ignoring translation) and is right. What
has not been checked is everything around it. The next attempt should look at, in order:

1. **What the game actually draws.** A capture with the toggle on is the missing evidence. No screenshot or log of
   the broken output exists yet, which is why this is shelved rather than fixed.
2. **The identity modelview.** `gles_skin` zeroes the modelview because the bones already contain it
   (`glLoadPaletteFromModelViewMatrixOES` captures it). If a game loads bones some other way -- straight into the
   palette without going through the modelview -- that assumption is wrong and everything lands in the wrong place.
3. **Normals after blending.** They are not renormalised, so lit surfaces will be wrong wherever bones scale. Real
   hardware had the same issue and apps enabled `GL_NORMALIZE`; check whether these do.
4. **Index and weight component order**, and whether weights arrive normalised.

## Deliberately not in 1.0

Each of these is a new subsystem, not a fix, and would end the release on a cliffhanger:

- Real camera support
- Real (non-simulated) GPS
- A Cydia repo hub
- Jailbreaking a device that already exists — wanted, and scoped above; held until after 1.0 on purpose
- Anti-aliasing
- JIT-less speed work
- Fake serial numbers for iServices — declined, not deferred

## For whoever picks this up

The build is GitHub Actions, not a local toolchain: push and it builds. `ios/qemu-ios.json` pins the QEMU commit the
patches apply to; the patches in `ios/patches/qemu-ios` are applied with `git apply` in CI, in numeric order, and all
of them must apply cleanly.

Two rules that were learned the hard way and are worth keeping:

1. **Verify before shipping.** Every patch compiles against all four GL host builds (ANGLE, EAGL, the EAGL source
   variant, ES3) before it goes out. A wasted build costs an hour of someone's day.
2. **A dropped call must never be silent.** `[gles] UNHANDLED <name>` exists because Super Monkey Ball rendered as
   noise for days over one entry point that was being discarded without a word. An app that renders wrong looks
   exactly like an app that renders right until something says which call went nowhere.
3. **A diagnostic that can be wrong will cost more than it saves.** `drawable mean rgb = 0,0,0` read a buffer the
   present had stopped writing to, so for three updates it reported every drawable as black -- including apps that
   were on the screen while it said so -- and it was in the evidence behind two wrong diagnoses. Patch 0061 fixed
   the reading and made the no-reading case say so out loud. When a line in the log cannot be true, find out why
   before trusting the ones next to it.
4. **Check upstream before fixing anything you do not understand.** Patch 0049 and patch 0056 were both written
   without reading what the code they changed was for, and both were wrong in a way the surrounding comments would
   have prevented. Upstream decodes PVRTC on the CPU on purpose, and says so.

On authorship: the emulator itself is not AI-written — see the note in [README.md](README.md). The port under
`ios/`, including every patch in `ios/patches/qemu-ios`, was written with AI and tested by hand on a real device.

The emulator side is C and is the hard part. The app side is Swift (`ios/App/Sources`) and is where most of what a
user actually touches lives — it is the approachable end if you are learning.

## Other people's emulators, watched and not used

No work planned on any of these. They are here so that if one becomes something we could build on, or answers a
question we are stuck on, we know where it got to.

- **olliemunday/Purplish** -- the only other old-iPhone emulator running on an iPhone. A *high-level* emulator, not
  a machine one: dynarmic (the Azahar fork) for the CPU, a large userspace reimplementation, and qemu-ios only for
  the GL bridge. Released around 30 November with iPhone 4 (n90ap) on iOS 6, and **confirmed on 6 December running
  iOS 6 on the iPhone 5 (n42ap, A6), reported as snappy**.
  The speed is not like-for-like with ours -- a high-level emulator skips the hardware we model, so part of it is
  work it never does -- but it is the first live evidence on the question we parked: a dynamic recompiler, on a
  *harder* CPU than the A4 we are slow on, running well. If we ever weigh dynarmic against QEMU's TCG, start here.
  **Worth knowing for our own open question:** its own log (6 December, 0.2.0, n41ap) shows it running on **ANGLE**
  -- `[gles-angle] context api=2 renderer=Apple A18 Pro GPU version=OpenGL ES 3.0 Metal - 105` -- through the same
  qemu-ios guest shim we use (`contrib/gles-public`, 508 gl exports). It was reported here as "still decoding PVRTC
  on the CPU with the PowerVR Native SDK ... the one other project on ANGLE did not crack native PVRTC either",
  and **that is out of date and was already out of date when gles-host.c was fixed**: their log says
  `[gles-pvrtc] ES3 host context has GL_IMG_texture_compression_pvrtc: PVRTC stays compressed`, and 10 December's
  logs show a PVRTC-heavy game (DespicableMe, whose own build log prints `PVRTC_COMPRESSION`) rendering on it. So
  native PVRTC passthrough works for somebody else on ANGLE's **ES 3.0** context. Patch 0059 already acts on this
  -- it refuses the emulated ES 1.1 context by version number rather than by the "ES-CM" phrase ANGLE writes in
  some builds and not others -- and the reasoning is in gles-host.c beside the check. This paragraph had gone on
  saying the opposite, which is the kind of stale note that gets a day spent re-deriving something the code
  already knows. Context for `ios/notes/angle-pvrtc.md`.
  Its presentation is `present by IOSurface`, with `CoreAnimation composites through the host`: each CA layer is a
  host IOSurface (640x1136 for the screen, smaller ones per layer) rather than one emulated framebuffer. That is
  an HLE-only route -- we model the display controller, so we get one framebuffer -- and not portable to us
  without becoming a high-level emulator.
  **Its charger works, and the log says what iOS actually watches.** `[host] battery: level 0.60 state 2` ->
  `[iokit] host battery 60%, external power, charging`, and the services iOS 6 subscribes to are
  `add_interest_notification(AppleD1972PMUPowerSource, IOGeneralInterest)` and
  `add_notification(IOServiceFirstMatch, IOProviderClass=IOPMPowerSource)`. So on the iPhone 5, **iOS 6 watches a
  PMU power source**, the same shape as the `AppleD1759PMUPowerSource` seen on the older boards -- which
  complicates this project's working rule that "older iOS asks the PMU, newer iOS believes the USB controller".
  It may be that every version watches the PMU, and what differs is whether a board's PMU model raises the
  interest notification. Note the limit of the evidence: Purplish models no PMU at all, it answers the IOKit query
  directly, so this says what iOS asks for, not what the hardware has to do. If 10.3's charger fix still shows
  nothing on 4.3.5, this is the thread: make the change raise a PMU interest notification, not only set a grant.
  **And the first concrete cost of the dynarmic route, from its own log.** Angry Birds Free on iOS 6 takes the
  whole app down about 100 ms after launch, before it ever makes a GL context:
  `assertion failed: false / Message: Should raise coproc exception here / libc++abi: terminating`. That is
  dynarmic meeting an ARM coprocessor instruction its recompiler does not implement, and aborting the host process
  rather than faulting into the guest. The same game runs here, because QEMU's TCG implements the coprocessor
  space -- which is the completeness this project's architecture is paying for, demonstrated rather than argued.
  Weigh that against the speed when the dynarmic question comes back up: a recompiler is only as good as its
  instruction coverage, and the failure mode is the app dying, not the device misbehaving.
  Also worth copying cheaply: it sizes its JIT cache from the host's RAM (`JIT cache 384 MB (Automatic; RAM
  7.5 GB)`), where our translation cache is a fixed default with a manual picker.
  **The one thing actually taken from it is not code.** Its 3D iPhone 2G is Sketcher's Sketchfab model under
  CC BY 4.0, which only asks for credit, so unlike their source it can live here: converted to this tree's model
  conventions and shipped as `Models/M68.usdz` in 10.6.1 (`Models/M68-CREDITS.txt`). Their iPhone 4 model has no
  credits file and no stated licence -- 15 of their 17 models have none -- so it stays where it is.
  A6 matters to us directly: our catalog already lists n42 (iPhone 5, 10.3.4) and FirmwareKit already carries A6
  pieces (`A6GuestAssets.swift`, `A6RestoreStream.swift`), so the board is not starting from nothing.
- **kazin1898/iPhonEmu** -- a qemu-ios fork adding the iPhone 4S (n94ap, A5/S5L8940X) in about 90 commits and 5,250
  lines of new device code; boots iOS 6.1.3 to the Home screen. The closest thing to a board we could adopt
  directly, because it is the same emulator we use.
- **daniel5151/clicky** -- click-wheel iPods. A different machine entirely and needs no JIT.
