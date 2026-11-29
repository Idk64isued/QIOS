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
zero. Patch 0032 forwards them. Unconfirmed on device.

**Minecraft PE — crash on launch.** Launched when GL memory was already full, so this may simply be the memory bug.
Retest after 0032 before looking further. Patch 0031 (a framebuffer whose colour is the drawable's renderbuffer stays
the drawable) was aimed at its earlier black-after-rotation bug.

**FIFA 14 — crashes before it creates a GL context.** Not a graphics bug. Update 80 added install-time diagnostics
(binary slices, MinimumOSVersion, UIRequiredDeviceCapabilities) that have not been read yet. Deferred: likely a
rabbit hole.

**iPhone OS 2 on a stock device cannot install apps or add music.** Making a folder needs `lt-mkdirs`, because a
stock image has no tool for it, and iPhone OS 2 kills it the moment it runs (exit 137, SIGKILL) -- that kernel
predates `cs_enforcement_disable` and `amfi_allow_any_signature`, so an unsigned program does not run there at all.
A jailbroken device is served from DP 4 by using its own `mkdir`; a stock one needs the helper baked into the
firmware at preparation, the way the agent already is (FirmwareKit's SideloadTools puts the agent in; lt-mkdirs
would go beside it). That also means re-preparing any device that wants it.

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

On authorship: the emulator itself is not AI-written — see the note in [README.md](README.md). The port under
`ios/`, including every patch in `ios/patches/qemu-ios`, was written with AI and tested by hand on a real device.

The emulator side is C and is the hard part. The app side is Swift (`ios/App/Sources`) and is where most of what a
user actually touches lives — it is the approachable end if you are learning.
