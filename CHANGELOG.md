# Changelog

Halcyon (formerly Light Touch for iOS / QIOS), newest first. Each update is named for its commit. "Added", "Fixed" and "Removed" say
what changed for someone using the app; the patch numbers are the emulator changes in `ios/patches/qemu-ios`.

## Halcyon 10.6.1

### Three Purplish logs, read end to end, and what came back from them

Their iPhone OS 2.2.1 log, their iOS 6.1.3 boot, and an iOS 6 session with a game installed and running.
Everything found is written up in `ios/notes/purplish-ios2-findings.md`; what changed in code is below.

**The installer now writes `iTunesMetadata.plist`.** On iPhone OS 2.2.1 there is no `installd` at all --
`itunesstored` is the installer -- and it opens exactly that file, per container, and gets "No such file or
directory", three times out of three. We have never written it. On iOS 6 every built-in `/Applications/<App>.app`
is probed for one as well, 58 opens in a single boot. Which keys are read is not known, so the file carries the
small set a real one always has, taken from the bundle rather than invented; identifiers we would have had to make
up are left out. It is a file that did not exist before, so the worst case is the one we already have.

**The charger now says something when it changes without a cable edge (patch 0073).** Their log settles how the
battery reaches the screen: thirteen processes on the iPhone 4 hold `IOGeneralInterest` on
`AppleD1815PMUPowerSource`, SpringBoard among them, and the same shape appears on 2.2.1 with its own PMU. The
lock screen's charge art is drawn because something **told** SpringBoard. We already raise the PMU's charger0
vector on a cable edge -- but `ipad1_battery_update` set the LTC4099's charge bits and the gauge's and raised
nothing, so a change with no cable behind it (the port's grant going away, the battery filling) left the power
source publishing whatever it last read. That is the shape of "the charger fix shows nothing on 4.3.5": the state
was set and never announced. Unverified on a device; what is verified is that it applies clean, that the
transition is computed once instead of three times, and that a fresh machine raises nothing.

**The agent looks around once a session and says what it found.** Four small reads -- `/etc/hosts`, GeoServices'
`networkDefaults.plist`, the trust store locations, the Downloads manifest -- logged and nothing else. This is
here instead of a networking layer. Purplish gets Weather, Stocks and Maps working on a dead-endpoint iOS by
seeding 151 root certificates and standing a server in front of the old hosts, and before any of that is worth
writing here it is worth knowing whether this guest keeps those hosts in a plist we already know how to write.
The answer arrives in the next report rather than from a guess.

### Two corrections, both to things said earlier in the day

**The PVRTC finding was not new, and ROADMAP.md was the thing that was wrong.** Their log line
`[gles-pvrtc] ES3 host context has GL_IMG_texture_compression_pvrtc: PVRTC stays compressed` was reported here as
overturning what we believed. It is quoted *in our own `gles-host.c`*, beside the comment that says Purplish
"keeps PVRTC compressed and renders Wipeout 2 correctly", and patch 0059 already acts on it by refusing the
emulated ES 1.1 context by version **number** rather than by the "ES-CM" phrase ANGLE writes in some builds and
not others. What had gone stale was ROADMAP.md, which still said they decode on the CPU. Fixed there. The same
check also retired a planned patch: we already print `[gles-angle] context api=%u renderer=%s version=%s`, the
very line their log was being read for.

**The graphics-memory cap does not need a code change, and lowering it was deliberate.** 320 MiB was reported
here as something to raise because Purplish runs at 4096. Reading patch 0034's own reasoning: it was lowered
*from* 512 because this process also holds the guest's RAM and the JIT's code cache, update 84 measured 2.07 GB,
and the frame rate collapsed to zero. The knob is already in Settings -> Graphics memory, and it already offers
**768**, which is above the ~568 MiB Kitten Cat needs with smaller textures on. That is a test to run tonight,
not a patch to write.

### Fixed: the audio tap did a modulo per sample on the path that feeds the speaker

10.6.1's mixer tap copied samples into its ring one at a time, two modulo operations each, inside the lock the
audio path holds -- roughly 88,000 iterations a second, added to the one path we are instrumenting *because of a
sound problem*. Now two block copies. Byte-for-byte the same ring, head included, checked against the old
implementation over 20,000 random runs covering every wrap case.

### The iPhone 2G has a 3D device now, and it came from Purplish's credits file rather than its code

View › 3D has shown a photo for the original iPhone since the feature shipped, because no model was bundled for
`m68ap`. Purplish has one, and the reason it can be used is in its `3d/iphone2g/credits.txt`: the model is
Sketcher's ["IPhone 1"](https://skfb.ly/pnDSq) under **CC BY 4.0**, which asks for attribution and nothing else.
That is not GPL-3, so the thing that blocks their source code does not block this. Their iPhone 4 model has no
credits file and no stated licence, so it is not here.

Their conventions are not ours: Z-up with the screen facing -Y, 23.70 mm to the unit, the body centred on the
origin, nodes named `display` / `home_button` / `lock_button` / `volume_up` / `volume_down`. The five models
already in `Models/` are Y-up with the screen facing +Z, in metres, with the **display** centred on the origin,
every transform baked into the geometry, and nodes named `Display` / `HomeButton` / `SleepWakeButton` /
`VolumeUpButton` / `VolumeDownButton`. So the model was turned, scaled, flattened, re-centred and renamed to match
what `Model3D.swift` looks up.

Two things were checked against the shipped models rather than assumed, because a wrong guess here renders
upside-down rather than failing:

- **The display's UVs.** `N72.usdz` puts uv (0,0) at the quad's bottom-left corner and (1,1) at its top-right.
  After the turn, Purplish's quad lands on exactly that mapping, so the UVs are untouched. The screen is the right
  way up for the same reason the iPod touch's is.
- **Transforms baked, not wrapped.** A root rotation would have been one line, and it would have broken touches:
  the loader reads `displayBounds` in the display mesh's **own** space, so with the model turned only at the root,
  the quad's local height would still be along z, `extents.y` would be zero, and every touch would divide by it.
  Baking into the points makes local equal world, which is what the other five do.

Sizes come out right: 60.8 x 115.8 x 11.9 mm against Apple's 61 x 115 x 11.6, a 49.9 x 74.8 mm display at exactly
320:480. Credited in `Models/M68-CREDITS.txt`, which ships inside the app because CC BY asks for the attribution
to travel with the work.

**Unverified, and it has to be said:** there is no GPU here and no RealityKit, so this model has never been
rendered. Everything above is geometry read out of the file and compared against the models that work. If it is
wrong it will look wrong, not crash -- and if RealityKit refuses it outright, the loader already falls back to
With Device with the message it has always had. The Mac app reads the same `art.model`, so it gets the 3D iPhone
2G too; that was not asked for and is a side effect of there being one wiring for both.

The materials are Purplish's Blender ones, not named the way `tune()` expects (`Black_glass`, `glyph`,
`frameDark`), so none of the per-model finish tuning applies to it. It will not look quite like the others.

### Audio: patch 0058 has been measuring a branch this guest never takes

Two music sessions with audible output and 378 ms buffered, and the only `[amc]` lines in either report are the
two one-shots. The transfer line patch 0058 was written for **has never appeared in any report ever taken**.

It counts inside `amc_xfer_run`, and `amc_xfer_run` only runs when the driver collects frames with engine 0 jobs.
iPhone OS 2 doesn't. The path it uses is `amc_decode_publish`, writing each frame straight into its slot in guest
memory, and nothing there was counted at all. We read the silence of a dead branch as nothing happening.

**Patch 0070** moves the counting to the live path, and asks something worth asking now that the sound is audible
and wrong: a frame goes into a slot of `d->capacity` bytes with the sample count beside it, and when a frame is
shorter than its slot **the rest of that slot still holds the previous frame**. A driver that plays the slot
rather than the count hears old audio spliced onto new, every frame — which is what crunchy sounds like. The line
now gives both sizes, so the next music run settles it, alongside patch 0066's WAV of the same samples.

### And a fifth: two statements of the same fact, contradicting each other, three feet apart

```
[gles] 1080 frames; ... (1026 to the drawable, 0 offscreen)
[gles] offscreen fb 1 after 2 draws -> mean rgba 121,117,101,255
[gles] offscreen fb 2 after 2 draws -> mean rgba 73,75,77,255
```

Zero offscreen draws, and three offscreen framebuffers reporting theirs, in the same stretch of log.
`draws_drawable` and `draws_offscreen` were fields of `GLESHost`, and `gh` is whichever context is current — so
the 60-frame line reported the **presenting context's** draws under a heading that reads as the frame's. One
context and they're the same thing; Office Jerk has four. **Patch 0071** makes them process-wide, which is what
the heading always claimed.

### A third diagnostic found stating something untrue

```
175.0s  run  29.6%  halt   2.4%  io  65.9% (bql  0.2% cpu  0.7%)
        long 16008 (halted 16008 stopped 0 other 0)
```

Two thirds of the iPod touch 2G's wall clock lands in **io**, which reads as the emulator grinding through device
work. It isn't. It used **0.7% of a core** during that time, and **every one of those 16008 long waits found
`cpu->halted` set on waking**. The guest was asleep in WFI. A halt figure of 2.4% sitting beside a long-wait
breakdown of 100% halted — two numbers that cannot both be right, in the same line, unread.

```
568.3s  run  83.5%  halt   0.0%  io  25.6% (bql  0.2% cpu 189392.3%)
```

The second is arithmetic. `thread_cpu_ns()` returned 0 when `CLOCK_THREAD_CPUTIME_ID` refused, 0 became the mark,
and every interval after it added the thread's **entire lifetime** instead of the slice just waited. Compounded,
that is twelve days of CPU inside nine minutes of wall clock — on the same build that printed a sane 0.7% on the
other device.

**Patch 0069** attributes the wait by `cpu->halted` at the moment it ends, returns -1 from `thread_cpu_ns()` when
the clock refuses and skips the interval unless both ends are real, and moves the long-wait breakdown out of the
`io` branch — left where it was, `halted` would have become dead the moment the fix above started catching halts,
and a breakdown that always reads zero is worse than none.

That makes three in a week: drawable readings that called every frame black, a speed figure wrong by thirty times,
and now two thirds of a run filed under the wrong heading. Same shape each time — a number that cannot be true
sitting next to one that can, and nobody reading them together. **The iPod touch is not I/O-bound. It is idle.**

### Two ideas borrowed from Purplish

[Purplish](https://github.com/olliemunday/Purplish) by Ollie Munday runs iPhone OS 1 through iOS 8 on a modern
iPhone, with Siri, live Weather and Maps, Camera and Touch ID, and 64-bit guests on the 5s. It is a cousin of this
project rather than a stranger — its GLES bridge still calls `ltm_pvrtc_decode`, so it descends from the same
LightTouchMac code this port patches — and it solves two of our live problems more cleanly.

**Written fresh, not copied: Purplish is GPL-3 and this tree is GPL-2.** The ideas are credited; the code is ours.

**1. Ask the driver instead of reading its version string.** Everything here infers whether the host will draw
compressed PVRTC — from the GL version string, the renderer string, which context is asking. Patches 0049, 0059
and 0064 are each that inference being wrong in a different way, and **0049's test never matched at all for three
updates while appearing to work**. Purplish just uploads one and reads `glGetError`: `GL_INVALID_ENUM` on a
texture's first level means the format itself is refused, so stop offering it. One wasted upload, once, and no
guessing.

It does **not** replace patch 0065's 2 bpp rule, and they aren't alternatives: the 2 bpp failure raises no error
at all — ANGLE accepts those uploads and draws them black. Error detection can't see that; the format rule can't
see a driver that refuses everything. Different holes.

**2. Ask the phone how much memory is left.** `GLES_MAX_GPU_BYTES` is a constant, and a constant can't know
whether 320 MiB is cautious or reckless on the phone in hand. Kitten Cat dies on it while the process sits at
1636 MB with thermal nominal, and from inside there's no way to tell whether that's the phone's limit or ours
being timid. `os_proc_available_memory()` is iOS answering directly. The refusal now reports it and says which of
the two it is — **if the next report shows hundreds of MiB still free at the moment of refusal, the cap is the
bug and raising it is the fix.**

### The chaining problem does not exist, and the speed line has been lying for weeks

Patch 0057 was added to find out why `nothing to chain from` sat at 93%, on the assumption that block chaining was
broken. **It isn't.** That number is the jump cache missing, and the misses are the loop returns:

```
568 s, six games, 7 December
  lookups 5,226,640,384  (9.2 M/s)    jc-miss 319,950,033 = 6.1%
    empty slot (cold)       96,541,223   30% of misses
    another pc in the slot 223,459,567   70% of misses
  loop dispatches 177,969,396          misses/dispatches 1.80
```

A block leaves by a patched direct jump or through the jump cache, and **neither returns to the main loop**. A
miss does, and it arrives with nothing to chain from because an indirect jump has no patchable slot. So the 93%
was never a fault — it is what a miss looks like from the loop's side.

Which makes the real headline worse: **`0.62 Minsn/s` is wrong by about thirty times as a measure of speed.** It
counts blocks dispatched from the loop, and the loop sees 313k a second while the jump cache serves 9.2 million.
The contradiction was in the log the whole time — an emulated iPhone 4 cannot hold Infinity Blade at 34.7 fps
while retiring six hundred thousand instructions a second. A footnote three lines down already said the figure was
"a different thing" and it was not enough; an entire evening went into chasing a problem the numbers do not show.
**Patch 0068** makes the line say what share the loop saw, the rate blocks really move at, and the miss rate.

**Patch 0067** then acts on what the numbers do show. Seven misses in ten are a slot holding a *different* pc, not
a cold one — contention, which is what a bigger cache fixes, and each one costs a trip round the loop. 16K → 32K
entries. `TB_JMP_CACHE_BITS / 2` stays at 7, so the page-clear granularity and `tb_jmp_cache_clear_page` are
untouched and only the page groups go 128 → 256. Every index of a saturated synthetic working set was hashed at
14, 15 and 16 bits: in range at all three, with entries sharing a slot falling 98.5% → 89.0% → 67.6%. One bank per
vCPU and these guests are single core, so it costs **6 MiB** against a process that sits at 1636 MB.

This is the same lesson as the drawable readings: a diagnostic that can be read wrongly will be, and the cost gets
paid in whole evenings.

### The sound itself, in the report, at both ends of the chain

iPhone OS 2 music decodes cleanly -- one failure in five minutes, one dry spell in three hundred seconds -- and
still sounds crunchy. That is the signature of quantisation or a format mismatch, not of dropouts, so the fault is
in what the samples **are**, not when they arrive. And nothing between the decoder and the speaker says a word: the
PCM crosses guest memory, the guest's own audio driver, the emulated codec and QEMU's mixer, any of which can
mangle it silently.

A report taken while a guest is running now carries two WAVs, and only when there has been sound, so an ordinary
report is the size it always was:

- `audio-out-of-the-decoder.wav` -- what the AAC decoder produced (patch 0066)
- `audio-out-of-the-mixer.wav` -- what the emulator finally handed the host

If the first is clean and the second is not, the fault is downstream of the decoder. If the first is already wrong,
it is the decoder's setup. Either way it can be **listened to** rather than argued about, which is a first for
anything in this project.

The ring and the WAV header were both mirrored in Python and checked before shipping: oldest-first, most recent
window kept, a smaller caller buffer gets the newest, nothing uninitialised ever read, header parses as 16-bit PCM
at the right rate and channel count with the samples intact.

### The app-list entry, key by key instead of counted

10.5's launch probe established that an installed app's binary is **never executed**, so the app list or whatever
reads it is where the fault is, and the signature is not. But all the log said was a count -- *"iOS's own has 21
keys, ours kept 16"* -- and a count cannot say **which**.

It now reports the actual difference against an entry iOS wrote itself: keys iOS writes that we do not, keys whose
value is a different type from iOS's, and keys we add that iOS does not. The four we fill in after shaping -- Path,
Container, ApplicationType, EnvironmentVariables -- are named as such rather than reported missing.

**Only the 4 bpp PVRTC pair may stay compressed.** With "Keep textures compressed" on, the 7 December session
sorts itself perfectly by one variable:

| app | 2 bpp | 4 bpp | drawable mean rgb | what it drew |
|---|---|---|---|---|
| Office Jerk | 0 | 354 | 107,107,108 … | correct |
| Shadowgun | 0 | 74 | 37,32,24 … | correct |
| NFL Pro 2013 | 17 | 7 | 5,7,10 | very dark |
| Infinity Blade | 80 | 35 | 0,0,0 | black |

The more 2 bpp a game uses, the less of it appears. The two that use none are correct; the one that is 70% 2 bpp is
entirely black. No GL error is raised anywhere in the run, and our own byte counts are right for both widths -- a
64x64 logs as 1024 bytes at 2 bpp and 2048 at 4 bpp, exactly as the formats specify. So whatever is wrong is past
`glCompressedTexImage2D`, and the only lever on this side is which formats get handed over.

**Patch 0065**: `0x8C00` and `0x8C02` may stay compressed; `0x8C01` and `0x8C03` are decoded however the setting is
left. The format joins the level-0 decision so a 2 bpp chain decodes from level 0 down rather than splitting.

The saving survives nearly whole, because the catalogue is mostly 4 bpp. **Kitten Cat Simulator -- the app this was
wanted for, 357 textures, 1136 MiB decoded against a 320 MiB cap and still 568 MiB at 16 bits a pixel -- is 4 bpp
for every single one**, so it keeps the full benefit. Office Jerk and Shadowgun keep theirs untouched. Infinity
Blade and NFL Pro 2013 give theirs up for their 2 bpp artwork and get a picture instead.

Patch 0064's warning did not fire in that session and Office Jerk rendered correctly, so either its ES 1.1 contexts
are a separate group or they never draw the shared textures. Left alone rather than chased, since nothing is wrong.

## Halcyon 10.6

**One toggle was driving two completely different things, and the safe one went down with the risky one.**

```swift
let smaller = UserDefaults.standard.bool(forKey: "pvrtcNative")
setenv("IT_GLES_PVRTC_NATIVE", smaller ? "1" : "0", 1)   // hand it over compressed: 1/8 the memory, trusts the driver
setenv("IT_GLES_PVRTC_16BIT",  smaller ? "1" : "0", 1)   // unpack as always, keep it at 16bpp: 1/2, trusts nothing
```

The second one cannot go wrong. It unpacks the artwork exactly as before and stores the result at two bytes a pixel
instead of four -- half the memory on every renderer, nothing the driver has to accept, and the only cost is mild
banding. It was welded to the first one, which is the one that drew every game black in 10.4.1, so for three
updates there was no way to have the saving without the gamble.

**They are now two settings.** "Smaller textures" is the safe half and is **on by default**; "Keep textures
compressed" is the experimental half and stays off. This matters immediately, because Kitten Cat Simulator does
this:

```
[gles] GL memory is full and nothing could be let go: 5 context(s) from 3 process(es)
[gles] GL objects hold 316 MiB; 4194304 bytes more would pass the 320 MiB cap: GL_OUT_OF_MEMORY
```

460 textures at 1024x1024, all PVRTC. 4194304 bytes is exactly one of them unpacked. At 16 bits a pixel that whole
316 MiB is about 158 MiB and the cap is never reached.

### Patch 0064: textures belong to the share group, not to the context that uploaded them

Reviewing the compressed path before trusting it turned up a real hazard in it. `gles_pvrtc_native` asks the
context in front of it, but `state->pvrtc` **is** `group->pvrtc` -- textures live in the share group and every
context in it can draw them. So an app with both kinds of context uploads on its ES 3.0 one, where the answer is
yes, and draws on its ES 1.1 one, where compressed PVRTC is black with no GL error.

Office Jerk is exactly that shape -- one `api=2` and two `api=1`, one group -- so turning the setting on would have
drawn it black again, in the build that had just fixed it. A group that has ever held an ES 1.1 context now keeps
nothing compressed. Pure ES 2.0 games are unaffected. The one case that cannot be rescued -- an ES 1.1 context
joining a group that already holds compressed textures -- now says so in the log rather than drawing black quietly.

### Crunchy audio: the refill mark now follows the device

iPhone OS 2 music decodes cleanly (one failure in a three-minute run) and still sounds broken, because the iPod
touch 2G hands its audio over in lumps: roughly 300 ms buffered, then nothing, running dry once or twice every
fifteen seconds with playback stretched to 86% to cover the gap. Refilling to the same fixed 200 ms each time walks
straight into the next gap.

Every dry spell now raises the refill mark by half, to a 600 ms ceiling, and every clean fifteen seconds lowers it
back a tenth towards where it started. A device that keeps up never moves off the old value, because nothing runs
dry on it. The log also now says **how fast the emulator is actually making sound against real time**, which is the
number that separates "this device cannot make sound fast enough" from "it arrives in lumps" -- those look
identical today and the fix for each is different.

### A landscape game keeps the turn you gave it

NFL Pro 2013 renders now, lying on its side. That is not a bug in the emulation: the real device does the same --
iOS composites a rotated app into an upright framebuffer and you turn the phone. Nothing on the host can detect it
either, because the frame says portrait and it **is** portrait, and the agent's `orientation` knows SpringBoard's
ABI on 3.1.3 alone.

So rather than guess: the turn you choose by hand is now remembered **per app** and put back when that app returns
to the front. Turning by hand already worked; it just never lasted.

### Fixed: the touch diagnostic spent its whole budget on the first app

10.5's touch line had one cap of 24 for the entire process. Office Jerk used all 24 in its opening minute and
Kitten Cat Simulator, the app the line was written for, produced none. The budget is now per picture shape, 12
each, with a hard stop of 120 across the run.

## Halcyon 10.5

**iPhone OS 2 music: found it. The AAC parameter block was never a different shape.**

Patch 0058 asked where the audio stopped and got exactly one line -- `the driver is feeding compressed audio to the
decoder` -- and then no transfer line at all, because nothing was ever decoded. Patch 0050's dump said why in full:

```
AMC: DMA decode failed -- the AAC parameter block is not a shape this decoder knows:
program 1 wanted form 7, got 3095; rate index -1; block 170c 007c 120c 0400 120c 207c
```

3095 is `0x0c17`, and the refusal was an **equality test against 7**.

That word is a mask of which fields follow, not a name. Every form read off a real device is 2^n - 1, with the
fields at +2, +4, +6 in order, and **the rate is field 2 at +6 in all of them**:

| form | bits set | where the rate is |
|---|---|---|
| `0x07` | 0,1,2 | index at +6 |
| `0x1f` | 0,1,2,3,4 | Hz across +4/+6, +8/+10 zero |
| `0x7f` | 0..6 | encoder: channels +4, rate +8 |

iPhone OS 2.2.1's `0x0c17` is bits 0, 1, 2 and 4 with 10 and 11 also set. **Form 7's three low bits are there, and
its +6 holds 4 -- index 4 is 44100 Hz, the rate of the file that was playing, in the exact place form 7 keeps it.**
The block was form 7 all along with more bits set, and an equality test threw it away. Since every sound the system
plays goes through AMC, that is the silence with the playhead advancing, for both MP3 and M4A.

**Patch 0063** keys on the three low bits and still refuses a rate index that does not validate, so an unknown form
gets the same loud refusal with its block printed instead of a wrong rate. `0x1f` and `0x7f` are matched exactly and
first, because their low bits are set too -- `0x7f` is the encoder's block, whose +4 is a 32-bit channel count, so
reading its +6 as an index would call every Voice Memos recording 96 kHz. Mirrored against every form in the file:
nothing that decodes today changes.

### serial.log has been in every report ever sent, and had never been read

It was carrying answers to questions this project has spent updates on. In the guest kernel's own words:

```
AMFI: Invalid signature but permitting execution
CODESIGNING: vm_fault_enter(0x1000): page 0xe01e61e0 obj 0xc51d7af0 off 0x0 *** INVALID PAGE ***
it_agent[57] Builtin profile: container (seatbelt)
it_agent[57] Container: /private/var/mobile/Applications/5B920495-7093-46BD-B6B9-1CAFF4D00C8
```

Three things fall out of that:

- **`amfi_allow_any_signature=1` does work on iPhone OS 2.** AMFI permits an invalid signature and says so. That
  retires a standing assumption.
- **The page check is a separate thing that fires after AMFI has already let the process start**, and it appears
  exactly twice in a session with exactly two Control 3 runs -- the deliberately-unsigned helper, which exists to
  prove the page check is real. It did. Nothing in `lighttouch.log` can tell those two mechanisms apart.
- The kernel **names the container of every process it starts**, which is how to tell an app that was executed and
  failed from an app SpringBoard never executed at all. That distinction is the whole of the "installed apps do not
  open" question and there has never been a way to answer it.

The report now carries a **What the guest's kernel said** section, deduplicated by shape with counts, so this is
never again sitting in a side file nobody opens.

### The AppSync route does not exist on iPhone OS 2

```
installd's job: com.apple.mobile.installd: no such file; com.apple.installd: no such file.
Nothing in LaunchDaemons has "install" in its name
installd: couldn't read /usr/libexec/installd to check why it refused
```

**There is no launchd job for installd on 2.2.1, and no binary at that path.** Every update that worked on inserting
`libappsync.dylib` into installd's job environment was working on something that is not there on this version.
Something does answer the install request -- it runs all the way through `VerifyingApplication` before
`ApplicationVerificationFailed` -- but it is not a daemon by that name, and the next attempt has to find out what it
actually is rather than assume.

Meanwhile, nothing else about the hand-installed apps is wrong. Both were armv6, both asked for a version this
device is, both were re-signed with SHA-1 over their real code, both arrived byte-for-byte, both got an entry shaped
like one iOS wrote itself, and all three install notifications went out. **Patch-free addition:** after a hand
install on iPhone OS 2 the app is now asked to open, and the report says which of three things the kernel then saw
-- the app's own container (it ran), an INVALID PAGE (the page check killed it), or neither (SpringBoard never
executed it, and the app list is the place to look).

### Added: a touch line, for the first time

Kitten Cat Simulator takes no taps on its start screen while Pocket God, which presents the same 960x640 against the
same 640x960 panel, takes them fine. There was **no touch logging anywhere**, so a tap that lands in the wrong place
and a tap the app ignores looked identical from outside. Each touch-down now says where it landed in the view, where
that is in the picture, the turn, the picture's shape and position, and the pair sent to the guest -- capped at 24 a
run, with a separate count of taps clamped to the picture's edge, and a line when a touch is dropped because both
guest slots are claimed (naming the case where one is held by a touch that already ended).

### Fixed: Office Jerk -- the second context did not need to rebuild the surface to steal it

10.4.9's patch 0060 worked exactly as designed. The log proves it: the destructive rebuild is gone, the second
context adopts 320x480 as asked, **and the colour attachment still goes.** The comment on the code it did not touch
said why all along:

```c
/* Already made at this size (one frame buffer per process, like EAGL's):
 * behind whichever texture is bound now. */
eglReleaseTexImage(angle_display, angle_surf_pbuffer, EGL_BACK_BUFFER);
return eglBindTexImage(angle_display, angle_surf_pbuffer, EGL_BACK_BUFFER);
```

`eglBindTexImage` binds one pbuffer to one texture, process-wide, and that `eglReleaseTexImage` is **not scoped to a
context**: it takes the pbuffer off whatever texture was holding it. "Behind whichever texture is bound now" is
right with one context and a theft with two. `host GL up: ... present by IOSurface` for Office Jerk's second
context is the theft in one line, and the first context is incomplete four lines later.

**Patch 0062** gives the surface an owner. A context asking for the size the owner already has gains nothing by
taking it and costs the owner everything, so it is refused and presents by readback -- correct, and slower only for
the apps that do this. A **different** size still rebuilds, whoever asks: that is the one case where the asking
context knows something the owner does not, and it is how each new app takes the surface over from the one before
it. Destroying the owning context hands the surface on.

### Confirmed working in the 20:37 report, nine apps in one session

**Angry Birds 1.0, Kitten Cat Simulator, SimCity Deluxe, Flick Kick Field Goal, Subway Surfers and Minecraft all
read real colour on the drawable** -- Angry Birds across twenty distinct readings of sky and grass, SimCity on blue
and green terrain. 10.4.9's patch 0060 fired three times and only where predicted: Office Jerk, Kitten Cat and Angry
Birds, the three apps whose drawable is not the panel's size. Kitten Cat and Angry Birds were fixed by it outright.

Patch 0061 also did its job: the drawable reading is real now, and the apps that read `0,0,0` are the ones that
genuinely are black.

## Halcyon 10.4.9

**Office Jerk: a second GL context was pulling the frame buffer out from under the first one**

Confirmed first: with "Smaller textures" off, **Shadowgun, Need for Speed Shift, Pocket God and Flick Kick Field
Goal all render correctly**, and Flick Kick's long-unexplained white box is gone -- so that was PVRTC too. **Infinity
Blade boots and holds a flat 34.7 fps.** Office Jerk was the one app in that report still broken, and its log says
why without any guessing needed.

There is one IOSurface per process. `gles_host_init` runs per *context*. It asked for the panel's size every time,
and since update 69 a different size means the surface is torn down and rebuilt -- so **the second context in a
process destroyed the surface the first context's colour texture was attached to.** That first context was then
holding a framebuffer with no colour attachment and its own depth and stencil renderbuffers still at the old size,
which is `GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT`, and it is permanent.

Seven apps in one report, and only one of them has two contexts:

| app | contexts | surface rebuilds | presenting | incomplete |
|---|---|---|---|---|
| Flick Kick Field Goal | 1 | -- | 640x960 | 0 |
| **Office Jerk** | **2** | 640x960->320x480, ->640x960 | 320x480 | **1** |
| Pocket God | 1 | 640x960->960x640 | 960x640 | 0 |
| NFS Shift | 0 | -- | 640x960 | 0 |
| Shadowgun | 1 | 640x960->960x640 | 960x640 | 0 |
| Infinity Blade | 1 | 960x640->640x960, ->960x640 | 960x640 | 0 |
| Subway Surfers | 0 | -- | 640x960 | 0 |

The one app with two contexts is the one app with a broken framebuffer. Office Jerk is a **320x480 app on a 640x960
panel**, which is why it is the one with a size to lose, and its own log carries the whole sequence:

```
[gles-angle] frame buffer 640x960 -> 320x480: rebuilding its IOSurface   <- the app's own drawable
[gles] present target -> base=0x09520000 320x480 (change #1 at frame 0)
[gles-angle] context api=1 ...                                           <- the second context
[gles-angle] frame buffer 320x480 -> 640x960: rebuilding its IOSurface   <- and there it goes
[gles] DRAWING INTO INCOMPLETE framebuffer 1 (host 1073741825, status 0x8cd6)
[gles]   an attachment call did reach the host: the attachment itself failed
[gles] REFUSED draw-error:0x506                                          <- every draw from then on
```

while CoreAnimation went on presenting 320x480 for the rest of the run -- 32 buffer changes in 32 frames -- into a
framebuffer that could not take a pixel.

**Patch 0060**: a context that finds a frame buffer already there **adopts** it instead of rebuilding it. Where that
size is wrong for the new context, the two paths that actually know the right one still correct it -- the guest's own
drawable-storage call, and the present adopting the size CoreAnimation hands it -- and both rebuild all three
attachments together, so the framebuffer stays complete. **Nothing changes for a process with one context**, which
is every other app in the table, because the first time through there is no surface to adopt.

**This is not 10.4.6 again.** That one remembered a *number* -- a process-wide static set when the guest declared its
drawable -- and broke every game, because a size remembered from one app outlived it and was forced on the next.
This asks the **live surface**, which is built and torn down by the one function that owns it, so when there is
nothing to adopt there is nothing to read.

### Fixed: the log has been calling every drawable black, including ones on the screen

```
[gles]   drawable mean rgb = 0,0,0
```

All seven apps above, every frame. Four of them were photographed *while that line was being written*, showing
Shadowgun's lighting, NFS's track, Pocket God's island and Flick Kick's stadium with NEW HIGHSCORE across it.

The line read `gh.readback`, guarded by nothing but that buffer being allocated -- which it always is, with
`g_malloc0`. When the present goes by IOSurface it never writes a byte into `gh.readback`, so **what the line
reported was the calloc**, on every frame of every app on every device since the surface present landed. "The
drawable is black" is the most consequential thing this log can say and it has been saying it unconditionally; it
is behind at least two wrong diagnoses in this series. **Patch 0061** reads the surface when there is one, in the
panel's BGRA order and indexed by its padded rows, and when there is neither surface nor readback it says so
instead of printing a number that means nothing.

## Halcyon 10.4.9 (also in this update)

**The games were broken by PVRTC after all, and patch 0049 has never once done its job**

0049 asks each GL context whether PVRTC may stay compressed, and refuses the emulated ES 1.1 one -- which
advertises the extension and then draws it black. It has never refused anything. The test reads:

```c
/* "OpenGL ES-CM 1.1 ..." is the ES 1.1 context; "OpenGL ES 3.0 ..." is the other one. */
angle_es1 = renderer && strstr(renderer, "ANGLE") && strstr(version, "ES-CM");
```

and every log this project has produced says:

```
[gles-pvrtc] OpenGL ES 1.1 (ANGLE 2.1.1 git hash: 3d5feae4378f) context has
             GL_IMG_texture_compression_pvrtc: PVRTC stays compressed
```

**`OpenGL ES 1.1`. No `-CM`.** That spelling is the spec's and ANGLE does not use it, so the phrase never matched,
the emulated context was never refused, and PVRTC reached the host compressed on exactly the context 0049 exists to
protect. **Patch 0059** reads the version number instead, and takes both spellings.

The symptom is the one 0049 was written for in the first place -- *"Wipeout, Wipeout 2 and Bejeweled drew their
whole artwork black while text and uncompressed textures were perfect, with no GL error to catch."* Angry Birds 1.0
is doing it now: birds, slingshot and grass right, sky and terrain white.

**And upstream is unambiguous about this, which is the part worth remembering.** It decodes PVRTC on the CPU,
always: *"desktop CGL has no PVRTC at all, nor does any GL this ever runs on outside iOS. So the choice is decode it
here or render those titles untextured."* Handing it over compressed is entirely ours. It is off by default, it was
switched on during testing, and it needed this check to be right before it was safe to switch on at all.

**Two things went wrong in finding it.** 10.4.8 reverted patch 0056 blaming it for this -- that revert stands on its
own evidence and is unaffected, but it was not the cause of the broken artwork. And 0049 was ruled out earlier on
the reasoning that it was already in a build that worked, which was true and irrelevant: Angry Birds was never
tested on that build. Both mistakes were made without reading upstream first, and upstream said so plainly.

## Halcyon 10.4.8

**Patch 0056 is withdrawn. It broke every game, including ones that had been working.**

It was not PVRTC. Patch 0049 was already in build 107, which was the build Minecraft ran at 57 fps on. The only
graphics change between that build and the broken one is **0056, from 10.4.6** -- the frame buffer sizing fix.

What it did wrong: it remembered the drawable size the guest declared in a **process-wide** static, and a drawable
size belongs to an **app**, not a process. One app setting 320x480 meant every context built after it -- in
SpringBoard, in the next game, anywhere -- started at 320x480 until that app's own CoreAnimation call corrected it.
With one shared surface between them, the result was thrash:

```
frame buffer 320x480, from the guest's drawable
frame buffer 960x640 -> 320x480: rebuilding its IOSurface
frame buffer 320x480 -> 640x960: rebuilding its IOSurface
```

The damage, from one session that ran seven apps:

| | before 0056 | after |
|---|---|---|
| Flick Kick Field Goal | drew, with a white box | **26 black frames, nothing drawn** |
| Office Jerk | presented to the wrong size | **no present targets at all** |
| Kitten Cat Simulator | black after the second context | still black, now thrashing three sizes |
| NFL Pro 2013 | black, drawing into an incomplete buffer | 27 black, 27 intervals with no draws |

The diagnosis behind 0056 still stands -- a second context did put the shared surface back to the panel's size, and
that is a real bug with Office Jerk and Kitten Cat as evidence. The repair was wrong, and wrong in a way that only
showed up once several apps had run in one session, which is not how it was tested. Reverted rather than patched:
the build goes back to what build 107 did, and the next attempt waits on the measurements in 0055 and 0057 rather
than on another guess.

**Kept from 10.4.6 and 10.4.7**: patch 0055 (the drawable-claim and palette lines) and the iPhone OS 2 installd
work, neither of which touches rendering.

## Halcyon 10.4.8 — also

**The charger: two bugs, one for each half of "works every leap year, and sometimes there are phantom cables"**

- **It almost never took effect, because the one replug that would have made the guest read it never happened on the
  first try.** The grant is read when the USB port enumerates, which is during boot -- long before the app considers
  the machine up. After that only a *change* of grant caused a replug, and the first grant after boot is not a
  change: `grantApplied` is nil, and `let applied = grantApplied, applied != wanted` is false when there is no
  `applied` yet. So the guest read whatever the grant was mid-boot and was never made to look again. The only thing
  that ever produced a change was switching the setting off and on by hand, which is exactly the workaround the
  comment above that code has described since it was written. It fires on the first grant now as well as on every
  change -- and only when a charger is actually wanted, because pulling the cable cuts the USB bridge and lockdown
  with it, and there is nothing to tell a guest that already believes there is no charger.
- **The phantom cables were `.unknown` being read as "unplugged".** `UIDevice.batteryState` answers `.unknown`
  whenever monitoring has just been switched on and at moments while the app is not frontmost, and the test was
  `state == .charging || state == .full` -- so an answer of "I don't know yet" meant the cable came out. The grant
  flipped, the port was replugged so the guest would read the change, and a second later the real state arrived and
  it all happened again in reverse. On a phone that had been plugged in the whole time. The last state this phone
  actually reported is kept now, and "unknown" leaves the guest alone.
- Both replugs are said out loud in the log, which nothing recorded before.

**Music on iPhone OS 2: the log is empty in exactly the case that matters**

MP3 and AAC are both silent, the playhead advances the whole time, and lock and keyboard clicks are audible. The
host app's own line reads `0 ms buffered` throughout -- the guest believes it is playing and nothing reaches the
speaker.

- **MP3 failing too kills the theory this was built on.** A fault in the AAC parameter block would take AAC and
  leave MP3 alone. Both failing points at something common to every program the AMC runs, and patch 0050's line
  may never fire at all.
- That run produced **no `[amc]` line of any kind**, because the only one there fires when the decoder gives up,
  and it did not. Three stages sit between "playing" and "silent" with nothing to tell them apart: compressed
  frames arriving, the decoder turning them into PCM, and engine 0 moving that PCM out.
- **Patch 0058** says it: one line the first time the driver feeds the decoder anything, then a running count of
  what engine 0 has moved -- to the local port the host reads, or back into guest memory for the driver to carry
  onward -- beside the PCM the decoder has produced. Nothing fed, the driver is not reaching us; fed with no PCM,
  the decoder; PCM but nothing moved, the transfer; moved and still silent, the AMC did its job and the loss is
  past it, in I2S or the host's tap. **The destination matters as much as the count**: if every transfer goes to
  one of the two routes while something waits on the other, that is the whole bug and nothing says so today.
- Said on the 1st transfer and then every power of two, so a track costs about a dozen lines however long it runs.
  Measurement only -- no behaviour changes.

**A line in our own accounting has been answering the wrong question**

Every app in every report runs **2.5 to 4.0 guest instructions per dispatched block**, against 5.9 in a translated
one, and returns to the dispatch loop with **nothing to chain from 93.3%** of the time. Wipeout 2 runs *more*
instructions a second than Minecraft PE -- 1.6 million against 0.8-1.2 -- and gets 2-7 frames where Minecraft gets
44. The dispatch loop is doing the work.

- The line that should explain it reads `the translator ended them with: NORETURN 81% JUMP 19%`, which looks like
  four blocks in five ending in something unchainable. **It is not.** `gen_goto_tb` sets `DISAS_NORETURN` on *both*
  of its paths -- the one that emits a patchable `goto_tb` slot and the one where `translator_use_goto_tb` refuses
  and it falls back to `gen_goto_ptr`. The healthy ending and the unhealthy one were counted as the same thing,
  three lines above a number saying something was badly wrong.
- **Patch 0057** counts the decision itself: how many branches got a chainable exit, and when they did not, whether
  it was `CF_NO_GOTO_TB` or a branch leaving the page its block started in -- which system emulation cannot chain
  across, because the mapping for the other page can change under it.
- Read with the line above it: "nothing to chain from" high *and* "left by goto_tb" high means the slots exist and
  something downstream is losing them; both low means the branches themselves cannot chain. Different problems,
  different fixes, and nothing in the log could tell them apart. Measurement only -- no behaviour changes.

**Corrected**
- 10.4.6 called patch 0056 a fix for "apps smaller than the panel". It is wider than that: **any app whose drawable
  is not the panel's size *or orientation*** -- which is every landscape game on a portrait panel. Kitten Cat
  Simulator turns out to be a second case, found in the logs after the patch was written: 640x960 to 960x640 on its
  first context, back to 640x960 on its second, and `NO DRAWS` with `drawable mean rgb = 0,0,0` for the rest of the
  session while it made nineteen thousand GL calls a window. Same mechanism as Office Jerk, opposite direction.

## Halcyon 10.4.7

**iPhone OS 2 reached installd for the first time**

10.4.4 opened the gate and the first run through it went further into iPhone OS 2 installation than anything has:

```
installd said: Status = CreatingStagingDirectory;  +5
               Status = StagingPackage;            +10
               Status = ExtractingPackage;         +15
               Status = InspectingPackage;         +20
               Status = PreflightingApplication;   +30
               Status = VerifyingApplication;      +40
               Error = ApplicationVerificationFailed
```

- Six stages. **lt-install loaded and ran on 2.2.1**, which confirms 10.4.2's classic-binding work on device. installd
  staged, extracted, inspected and preflighted the package, then refused at the last step -- the signature check,
  which is AppSync's job to satisfy.
- The controls in the same log say the rest: a signed, dynamically linked helper `runs (exit 0)`, the same helper
  unsigned is `refused by the page check`. That kernel takes an ad-hoc signature and kills an unsigned binary.
- The app itself is not the problem. `code for armv6; needs iOS 2.0`, signature rebuilt with SHA-1 over its own
  bytes, and `byte-for-byte what was sent (1606000 bytes)` on the device. Right vintage, right architecture, valid
  signature. It installs by hand, shows up, and will not open -- which leaves **registration**, the one thing the
  hand-written path cannot do and the thing installd would have done.

**So: get AppSync into installd on iPhone OS 2**
- The probe got halfway: `libappsync.dylib present (134624 bytes), installd's job could not be read`. The library is
  baked in. What we could not read was the launchd job that tells dyld to insert it.
- **The restriction fix was gated to iOS 4 and up.** It renames the empty `__RESTRICT` section that makes dyld drop
  every `DYLD_*` variable, it is proven on iOS 6, and `major >= 4` meant it never even looked on 2.2.1 -- the same
  oversight 10.4.4 fixed one gate earlier, written when nothing could get this far. It looks on iPhone OS 2 now.
  Looking costs nothing: a device without the marker is reported and left untouched.
- **And on iPhone OS 2 the edited installd is signed again before anything is written.** That kernel is older than
  `cs_enforcement_disable` and hashes every page as it is touched, so sixteen renamed bytes would have it killed at
  its first page, and a dead installd is worse than one that refuses. If the signature cannot be made, installd is
  left exactly as it was.
- The probe now says *why* the job could not be read -- missing, or there and unparsable -- and if neither path
  exists, what is actually in LaunchDaemons with "install" in its name. On that version installd may simply not be
  a launchd job, and that is a different answer needing a different fix.
- `launchctl stop` is checked rather than assumed, for the same reason.

## Halcyon 10.4.6

**Office Jerk, and every app smaller than the screen that makes two GL contexts**

The report had it in full:

```
[gles-angle] frame buffer 640x960 -> 320x480: rebuilding its IOSurface   (first context, right)
[gles]       present target -> base=0x09065000 320x480 (change #1 at frame 0)
[gles-angle] context api=1 ... OpenGL ES 1.1                             (second context)
[gles-angle] frame buffer 320x480 -> 640x960: rebuilding its IOSurface   (undoing it)
...
[mbxshim] present tally: ok=600 failed=0
[gles]   drawable mean rgb = 0,0,0
```

- Office Jerk is a **320×480 app on a 640×960 iPhone 4**. There is one frame buffer surface per process, but the
  code that builds it runs once per **context** and sizes everything from the panel. So the first context correctly
  shrank the surface to the drawable the guest declared, and the second put it straight back.
- After that all 600 of its presents aimed at a 320×480 target inside a 640×960 surface. Every one reported fine.
  The screen was black while the game ran perfectly underneath -- 13 frames a second, textures loaded, sixteen
  triangle strips a frame.
- **This is a class, not one game.** Any app smaller than the panel that makes a second context goes the same way,
  which is why "games that used to work stopped" looked like it depended on the game.
- Patch 0027 fixed the mirror image of this a while back: a surface stuck at 320×480 that nothing could grow, *"the
  corner-of-the-screen frame and the black screen both"*. Growing it is right when the guest asks for a bigger
  drawable and wrong when it asks for a smaller one. **Patch 0056** remembers the size the guest actually declared
  and starts a later context from it -- surface, charge, depth buffer, readback and viewport together, since they
  all have to agree. Before the guest declares one, nothing changes: a full-size app is built exactly as before.

## Halcyon 10.4.5

Three reports on an iPhone 4, ten apps between them, and the headline is that **almost everything ran**: Minecraft PE,
SimCity Deluxe, Kick It, iFile, Amazon, Shazam, Safari, Mail, Kitten Cat Simulator and NFL Pro 2013 all launched,
with **not one GL refusal** in most of their sections.

**Minecraft PE runs, and 10.4.3 was wrong about why**
- `57.8 frames/s` at 100 s, `55.4` at 110 s, `55.3` at 120 s, memory flat at ~1290 MB. With graphics capture **off**
  and Finish hidden passes **off**.
- So the readback theory in 10.4.3 is dead. The toggle built to test it reported no, which is what a test is for.
- The build jumped 10.4 to 10.4.4 in one go, so everything in 10.4.2 and 10.4.3 arrived together. The strongest
  candidate is **patch 0049**, the per-context PVRTC decision from 10.4.2: the log shows `PVRTC stays compressed`
  three times, once per context, which is exactly what 0049 changed from a once-per-process guess. Not claimed as
  proven -- there is no A/B for it.

**Patch 0052 did not fire. Not once, in any of the three.**
- NFL Pro 2013 still has three framebuffers claimed as the screen's, and its offscreen passes still land there --
  which is the white box over the lower half of its field.
- The guess 0052 rested on was that the app attaches a colour renderbuffer and gives it storage afterwards, so
  storage arriving would disprove the claim. This app never gives that renderbuffer storage at all. The patch stays,
  because an app with that order would still hit it, but it is not NFL's bug.

**So the log gets to choose the next fix (patch 0055), rather than another guess**
- The design note behind all of this says two things: *"Exactly one of the guest's framebuffers is the drawable"* and
  *"telling them apart needs no guesswork"*. Three are claimed at once, so one of those is wrong, and which one
  decides the fix. The claim line now names the renderbuffer behind it and counts the claims standing. Three claims
  on one renderbuffer means only the newest should stand. Three claims on three renderbuffers means the whole test
  is wrong and the answer has to come from CoreAnimation, which is what gives the real drawable its storage.
- SimCity Deluxe's black squares got as far as `decoded 0x8b96 16x16 -> mean rgba 255,255,255,255 (FLAT WHITE --
  decode produced nothing)` -- a paletted ES 1.1 texture. But an engine keeping a small white texture to push
  solid-colour quads through one shader decodes to exactly that line with nothing wrong, and the report says itself
  that it cannot tell the two apart. The palette can: a real one has entries that differ, a failed read is the same
  four bytes all the way down. The line now says which.

**Fixed**
- `finishOffscreen` was missing from the report's settings line, so whether Finish hidden passes was on had to be
  worked out from a stray log line. Added.

## Halcyon 10.4.4

One change, and it is the other half of 10.4.2's iPhone OS 2 work. 10.4.2 made the install helpers loadable on 2.x
and then never used them there.

**The device's own installer now runs on iPhone OS 2**
- The gate read `major == 3 && minor >= 1`. The reason it stopped at 3.1 is written in the comment above it:
  lt-install carried `LC_DYLD_INFO_ONLY`, which arrived with iPhone OS 3.1, so "below 3.1 lt-install cannot load" --
  which is exactly what Control 2 said on 2.2.1 in its own words, `dyld: unknown required load command 0x80000022`.
- 10.4.2 made the helpers **classic-linked**, which every dyld from 1.x reads. That removed the floor and left the
  gate standing on a premise that no longer existed.
- The other half was already in place: the Mac app's catalog bakes AppSync into the iPod touch 2G **from 2.1.1**,
  which is that device's first release. So installd on a prepared iPod touch 2G can accept an app that is not App
  Store-signed, the same as on 3.1, 3.2, 4 and 5 where this route is confirmed working.
- **Why this is the likely answer to apps that install and then will not open.** On iPhone OS 2 the hand-written
  path is all there has ever been, and the one thing it cannot do is register an app with the part of the system
  that owns the list of apps. That is the same gap that left iOS 4 and 5 showing blank icons for apps written in by
  hand, and installd is what closed it there.
- Behind the same setting, now **Settings ▸ Advanced ▸ Device installer on older systems** (was "on iOS 3"); the
  stored preference is unchanged, so anyone who had it on still has it on. A device prepared without AppSync -- the
  original iPhone, the first iPod touch -- has installd refuse, and the hand-written path runs exactly as before, so
  the worst case is a slower install. Unconfirmed on device: it needs one run on 2.2.1.

Nothing else changed. No new emulator patches.

## Halcyon 10.4.3

One report with graphics capture on, four games in it, and it answered more than it was sent to answer. **Minecraft PE
did not crash.** It ran for ninety seconds at 35-45 frames a second, and the reason it ran is the most useful thing in
the log.

**Minecraft PE runs when a diagnostic accidentally synchronises for it**
- The run: `33.0 frames/s` at 110 s, `44.4` at 140 s, `44.8` at 170 s, memory flat at ~1327 MB throughout. Same build
  and same settings as the launch crash, except graphics capture was on.
- What capture does at the moment a hidden render target is unbound is read the whole thing back to report what it
  contains. Upstream's own comment on that code: *"Diagnostic readback stalls the GPU; never do it during normal
  play."* A readback **finishes the pass** as a side effect.
- ES orders a render-to-texture against a later sample of it within one drawing context only. Across contexts in a
  share group the producer has to flush first, and these guests do work that way -- this Minecraft session ran two
  contexts, one of which did every present. So the diagnostic has been supplying a synchronisation the bridge does
  not.
- **Patch 0053** supplies just the synchronisation at the same point, without the allocation, the million-pixel
  averaging loop or the log line: Settings ▸ Graphics ▸ **Finish hidden passes** (Off / Nudge / Wait). "Wait" is the
  faithful version of what capture was doing and the one to try first. This is a test, not the fix -- if it holds, the
  fix is narrower still, a flush when a shared object changes hands rather than on every unbind.

**NFL Pro 2013 drew nothing, and the capture named the bug outright**
```
DRAWING INTO INCOMPLETE framebuffer 1 (host 1073741824, status 0x8cd6) -- this draw produces nothing
  then: glBindFramebuffer(0) with fb 2 bound  [the drawable]
  then: glBindFramebuffer(0) with fb 1 bound  [the drawable]
  then: glBindFramebuffer(0) with fb 3 bound  [the drawable]
glDrawElements(ES2)(mode=0x4, count=6) -> GL error 0x506
```
- All three of its framebuffers meant "the screen", so all three resolved to the screen's own framebuffer, their own
  attachments were skipped the way the screen's are, and the screen's private attachments do not suit another app's
  passes. Incomplete, and every draw `0x506` into nothing. `1073741824` is `0x40000000`, the private range kept for
  the screen's objects, which a guest should never reach.
- The bridge decides a framebuffer means the screen when a colour renderbuffer with no GL storage is attached to it,
  because that is what the screen's renderbuffer looks like -- its storage comes from outside GL. **ES is perfectly
  happy for an app to attach a renderbuffer first and size it afterwards**, and then that decision is made before the
  evidence against it exists. The `glRenderbufferStorage` that follows already knows what it means ("Storage through
  GL means this is NOT the drawable") but only for the next decision, never the one already made.
- And nothing could take it back. `gles_replay_pending` returns early while the name still means the screen, and the
  one caller that could have disproved it is gated on the opposite -- so the comment describing that self-correction
  described a path that cannot be reached. A framebuffer claimed in error stayed claimed for the life of the context.
- **Patch 0052** withdraws the claim when the app gives that renderbuffer storage, and replays the attachments made
  while it stood. Only that framebuffer, and a real screen renderbuffer can never match because it never passes
  through `glRenderbufferStorage` at all. The rotation case patch 0031 exists for is untouched.
- Minecraft, Kitten Cat Simulator, Wipeout 2 and SpringBoard each had **zero** framebuffers claimed this way in the
  same run, so this is one app's call order rather than a general regression -- but any app with that order hits it,
  which is one answer to games that used to work and stopped.

**Measured**
- **The memory ceiling, confirmed on the device.** 616 MB up to 1745, then flat for two minutes: 1743, 1743, 1743,
  1745, 1745, 1745, 1746, 1746, 1746, 1750. GL climbed 65 → 192 → 257 → 334 → 384 MiB as four apps' contexts piled
  up; 512 of guest RAM + 256 of code cache + 384 of GL ≈ 1150, and QEMU, ANGLE, Metal and the app make up the rest.
  10.4.2 argued this; this run measures it.
- **Graphics memory set to 512 stops eviction from ever running.** Not one "let go of" line in the log, and all seven
  GL contexts from closed apps were still alive at the end. At the 320 default the cap is reached and memory is
  handed back. A higher setting is not a free one.
- **Wipeout 2 is not degrading, it is flat-slow.** 222 seconds of it: 4.7, 10.0, 13.6, 1.9, 4.2, 4.0, 5.5, 4.3, 3.7,
  2.5, 1.4, 2.6, 5.0, 6.4, 6.1, 7.6, 6.9, 5.5, 3.1, 5.9, 6.7, 6.4, 6.3 frames a second. No trend, memory flat, and
  the CPU pinned at ~105% of one core. **Minecraft reached 44 fps in the same session at the same `thermal serious`**,
  so heat is not the ceiling here either -- which walks back part of what 10.4.2 said about the Wipeout slowdown.
  Wipeout 2 is CPU-bound, and whatever makes Wipeout 1 feel worse over time was not in this run.

**Fixed**
- **The log stops filling with one sentence.** 6182 of this report's 13157 lines were the hidden-target diagnostic,
  3788 of them character for character identical -- 47% of a 1.2 MB log saying nothing new, the same shape as the
  line that reached eight million copies in update 80. Patch 0054 says the reading when it changes, per framebuffer,
  and says how many unbinds the old one held for. Replayed over the real log: 6182 lines become 1194, nothing lost.
  The readback itself is unchanged; capture is a diagnostic mode and the measurement is the point.

## Halcyon 10.4.2

Five devices tested. Mostly measurement, and one small change that may turn out not to be small: Control 2 answered
the question this project has been circling since November, and the fix for it is four lines of layout. The other
half of this update is the log learning to answer two questions it kept provoking -- where the memory went, and why a
game that ran well a minute ago is crawling -- both of which cost a day of looking for a leak that was never there.

**The helpers are classic-linked now, and that is the iPhone OS 2 answer**
- Control 2, on 2.2.1: `dyld: unknown required load command 0x80000022`. That is `LC_DYLD_INFO_ONLY`, the compressed
  binding format that arrived with iPhone OS 3.1. **The signature was never the problem.** DP 6 onwards read a
  signed-static helper running beside an unsigned-dynamic one as "dynamic is refused", when it was three differences
  at once; 10.3 signed them, which left dyld as the only one, and dyld said so in its own words.
- `build.py` emits **classic binding** instead: a symbol table of undefined externals, an indirect symbol table, and
  a section typed `S_NON_LAZY_SYMBOL_POINTERS`. Every dyld these devices ship reads it, 1.x through 6, so there is no
  second format to keep -- and upstream had written this down already ("2.x/3.0 dyld needs classic relocations",
  FirmwareKit's `Activation.swift`). The 43 emulated tests pass and the build still reproduces byte for byte.
- So `lt-install` should load on 2.2.1 now, and with it the device's own installer -- the route that already works
  on iOS 3, 4 and 5. Control 3 stays in for one more run to confirm the signature is still needed (it answered
  `exit 137`, killed, which says it is).

**The device installer works on iOS 3**
- `installd installed Wattpad ... in 1 s` on the iPhone 3GS 3.1.3, and `installd installed ROBLOX_Mobile ... in 1 s`
  on the iPad 3.2. A whole iOS version off the hand-written path, in one second, with no restart.

**Cover art works on iPhone OS 2**
- `ArtworkDB now holds 1 cover(s)`, and the iPod touch 2G drew the album art for Stand By Me. First time this project
  has shown a cover on a first-generation library.

**Fixed**
- **The Home screen shows an install happening again.** installd does not put that icon up by itself -- the agent's
  `dlicon` does, and the Mac app raises its own on every install. This app had stopped raising it on iOS 4 and later,
  after a hand-written install left the blank placeholder standing for good (Doodle Jump on 4, Subway Surfers and
  Netflix on 5). That only happens when nothing tells SpringBoard the download finished, which is exactly what
  installd does tell it -- so the icon goes up wherever installd is doing the work, and the hand-written fallback
  takes it down itself. The add is awaited before the cancel can run, which is the ordering bug upstream warns about.
- **The decoder says what it refused.** Patch 0047 put a line number on iPhone OS 2's silence -- `ipod_touch_amc.c:477`
  -- and that line is the check on the shape of the AAC parameter block. The shapes it knows were read off later
  releases. Patch 0050 reports what 2.x actually wrote: the program, the form expected and found, the rate index and
  all twelve bytes. One more run says whether 2.x simply uses another form.

**There is no memory leak, and the log now says so before anyone has to ask**
- The footprint on the iPhone 4 run climbed 674 MB in a hundred seconds -- 685 to 1359 -- and Wipeout felt slower the
  longer it ran. Both looked like one thing. They are two, and neither is a leak.
- **The climb is two ceilings being reached.** The app is charged for a guest RAM page only once the guest touches
  it, so the figure grows through most of a boot and stops at the device's RAM: **512 MB** on an iPhone 4. The JIT's
  code cache fills to its own **256 MB** beside it (`jc-flush 16286` over 4.9 million blocks translated: full). 512 +
  256 + the 65 MiB of GL + QEMU, ANGLE, Metal and the app itself comes to about 1340. Measured: 1359. It adds up with
  nothing left over, and every part of it is bounded.
- The long run proves it from the other side: the iPod touch 2G session is **seven minutes** and wobbles between 810
  and 950 MB, ending about where it began. A leak does not go down. That one does, repeatedly.
- **The slowdown is heat.** The same run flips to thermal *serious* at the 40-second mark and stays there. Through it
  the CPU figure never lets up -- pinned near 108% of a core -- while the frame rate falls apart. That is the shape of
  a throttled clock, not of slower code: the percentage is of a slower core. Our own code slowing down would take the
  CPU figure with it.
- **Patch 0051** adds the two numbers a host cannot get from the system: what the GL bridge is holding, and the RAM of
  the device being emulated. The ten-second line now carries `(gl N MB)`, and one line early in each run names the
  ceiling the footprint is climbing toward, so growth toward a known number is never read as growth without end
  again. Each of the three builds of the bridge keeps its own counters, so the accessor forwards the way
  `gles_host_stats` does -- without that a boot on ANGLE, the default, would have reported that the GPU holds nothing.
- **A thermal change gets its own line**, at the moment it happens, with what the level does to the emulator said the
  first time it is reached. Finding this before meant comparing two lines ten seconds apart and knowing what to look
  for.

**Corrected**
- 10.4.2's first draft of these notes said the 1359 MB run was the app being killed, and tied it to Minecraft. Both
  were wrong, and the logs say so plainly. The app was not killed: that log carries on past 1359 MB and ends with the
  guest back at `in front: com.apple.springboard`, still writing accounting windows. The 20-second previous session
  ends with `background: saving the device` and a snapshot write -- a clean backgrounding. And none of the five
  reports is a Minecraft session at all; the app in front during the climb was **B612**. The `Despicable Me: Minion
  Rush` line in all five is a saved compatibility note, not something those runs did.
- **Graphics memory was never Minecraft's problem** stands: at the 512 MB cap the GL side held **65 MiB**. The crash
  itself is still open, and no log in this set caught it.

## Halcyon 10.4.1

Purplish rendered Wipeout 2 correctly with its textures still compressed, on the same ANGLE we use, and its log
said which context it asked. That is the answer to the question 10.4 could only narrow.

- **Native PVRTC is asked of each context now, not decided once for the whole app** (patch 0049). Two bugs, both
  visible against another implementation doing it right:
  - The answer was cached in a single static, so whichever context ran first decided for every context after it.
    That is wrong on its own, with or without any renderer check.
  - ANGLE was refused by name. But ANGLE makes two kinds of context here -- an ES 1.1 one for ES 1.1 guests,
    emulated over its own core, and an ES 3.0 one for ES 2.0 guests -- and Purplish's
    `[gles-pvrtc] ES3 host context has GL_IMG_texture_compression_pvrtc: PVRTC stays compressed` is the second of
    those, rendering correctly. 0036's own guess was that compressed formats do not survive ANGLE's ES 1.1 trip;
    that now looks right, and it is the only case still refused.

  So an ES 2.0 game with "Smaller textures" on gets its artwork at full depth and an eighth of the memory, instead
  of decoded and halved to 4 bits a channel. That is the colour problem on those titles gone, rather than reduced.
  ES 1.1 games still decode, and patch 0048's quantisation is what carries them.

  Worth saying plainly: this was not reasoning. Three mechanisms were ruled out in ANGLE's own source last night
  and the real one came from watching something else succeed.

## Halcyon 10.4

A graphics audit against upstream. The headline it produced was wrong and the check that disproved it is the useful
part, so both are written down.

**PVRTC on ANGLE: three explanations ruled out in ANGLE's own source**
- Upstream never hands PVRTC to the GPU at all. It bundles Imagination's decoder (`hw/arm/powervr/`) and uploads
  RGBA8888 on every host, because "desktop CGL has no PVRTC at all, nor does any GL this ever runs on outside iOS".
  Patches 0035-0037 invented the pass-through, so there is no upstream code to copy for it -- but there is also no
  upstream bug here. Ours is the extension.
- The likely mechanism -- Metal's rule that PVRTC uploads must pass `bytesPerRow == 0`, which a release build can
  swallow silently -- **is not it.** ANGLE already does exactly that, with the rule quoted in a comment. Two more
  candidates died the same way: the staging-buffer path that would corrupt a compressed upload cannot be reached on
  iOS, and ANGLE's real restriction (PVRTC must be square and power-of-two on Apple silicon) raises a proper
  `GL_INVALID_OPERATION` and was already satisfied by all 145 of the black uploads.
- What is left, and the measurement that would settle it, is in `ios/notes/angle-pvrtc.md`. The short version: the
  only honest detector is a readback -- upload one known block, draw it, read one pixel, compare against our own
  decoder. Upstream has both halves of that test already. That also replaces 0036's hard-coded renderer name, and
  the same unchecked risk on the iPhone's own GL.

**Fixed**
- **16-bit textures are quantised to the nearest colour, not the truncated one** (patch 0048). The audit called the
  truncation a hue-shift bug with a four-line fix; mirroring the arithmetic over all 256 input values showed its
  proposed fix would have nearly doubled the error and brightened everything, because the GPU expands a 5-bit field
  by replicating its bits. Truncation was unbiased, just wrong slightly too often. The nearest value takes the
  4-bit fields from a mean error of 5.31 to 4.22 and a worst case of 15 to 8; 5-bit 2.62 to 2.05, 6-bit 1.25 to
  1.01. The hue shift itself is RGB565 -- six bits of green against five of red and blue -- and no arithmetic
  removes it.

**Added**
- **Graphics memory is adjustable** (Settings, 256-768 MB, default unchanged at 320). Upstream allows 512, "the
  largest RAM rather than a device's texture budget", because a decoded PVRTC texture is eight times its size on the
  device; patch 0034 lowered ours to 320 to leave the process room. Past the cap a game is told it has run out, as
  these devices' own drivers did, so the cap is a correctness limit for the guest and not only a budget -- and the
  Minecraft PE launch crash happened with graphics memory already full. `IT_GLES_MAX_MB` existed but nothing could
  set it, so this was untestable without a CI build. Now it is one tap.

## Halcyon 10.3

We read the source we are porting -- all of it, area by area, against our own -- and it overturned more than it
confirmed. Several things this changelog said in its first draft were wrong, and so were some things older updates
said. They are corrected here rather than quietly dropped.

**Apps on iPhone OS 2: last week's headline was wrong**
- **"A dynamically linked program is refused and a static one is not" compared two different things.** The static
  helper (lt-mkdirs) carries an ad-hoc signature; the dynamic ones (lt-notify, lt-install) carried **none at all** --
  build.py only signed the one helper that needs entitlements. And the dynamic ones are laid out in the iOS 3.1
  binding format (LC_DYLD_INFO_ONLY), which upstream's own fit check says 2.x and 3.0 dyld cannot read. Three
  differences, read as one.
- **Every helper is signed now**, exactly as the static ones that run. Control 2 compares like with like, and says
  so in the log ("signed like lt-mkdirs"); if dyld itself objects to the format, its own words are quoted.
- **Control 3 could never have run.** It strips the helper's signature, and there was none to strip, so it was
  skipped without a word. With the helpers signed it runs, and the two lines together say whether 2.x wants a
  signature on a dynamic program -- and whether the binding format is the wall.
- **AppSync is on far more devices than this app believed.** The Mac app's catalog prepares the iPod touch 2G from
  2.1.1, and the iPhone 3G, 3GS and iPad from 3.x, with AppSync; only the original iPhone and the first iPod touch
  go without. Our README said "iOS 4-capable recipes" only, and that is why iOS 3 never tried installd.

**Added**
- **Device installer on iOS 3** (Settings, experimental, off by default). Apps on 3.1 and later go to installd first,
  the way iOS 4 and 5 already do, and are copied in by hand as before if it says no.
- **Cover art on iPhone OS 1 and 2.** Upstream has always done it -- an ArtworkDB and three raw-pixel thumbnails per
  cover -- and we had written down that it did not, from reading only its USB media sync. Ported as it is.
- **Wi-Fi is on by default**, read so the default actually reaches the emulator.

**Fixed**
- **Cool mode never reached the screen at boot.** It was passed as `-global ipodtouch.lcd.refresh-hz=30`, which
  QEMU splits at the first dot. It goes through the shared boot code's long form now, which also slows the touch
  panel's reports to match.
- **Closing the app shut the device down the one way the emulator's own source calls broken** on 3.1.3 (the
  power-off gesture, which can leave the volume needing repair). It asks iOS to halt through the agent first, as the
  Mac app does, and uses the gesture only when the agent is not answering.
- **The charger.** Three mistakes, all visible in upstream's version: "not charging" pulled the virtual cable out
  (taking the USB bridge with it, and parking the iPod touch 2G's whole USB stack); the charger grant was set
  *after* the cable, so the guest had already read the port by the time it arrived -- exactly "3.2 and 4.3.5 took it
  and showed nothing"; and "not charging" was sent as 0, which means *auto*, not off. The cable stays in now, the
  grant goes first and a change replugs once, and the battery's charging state (the 2G's only way to show it) is
  driven by the same answer.
- **The iPod's Connect-to-iTunes screen could come back.** Clearing the brick flag is half of it: lockdownd sets it
  again at boot until iTunesHasConnected is set too, which upstream's lockdown tool does on every legacy iPod. Both
  are written now.
- **iPhone OS 2 music restarted lockdownd on every song.** It decided from Checkpoint.xml, whose write always fails
  there, so the value never looked changed. It checks lockdownd's own store first.
- **Covers are redrawn into plain RGB** before they are encoded, as the Mac app does. One straight out of a file can
  be CMYK, grayscale or colour-profiled, which an old decoder may choke on -- a suspect for the song that crashes
  Music, untested.

**The charger, answered**
- **The iPod touch 2G cannot report one at all** -- `and it refused: charger. This device cannot report one.`
  That is the machine, not the app.
- **iPhone OS 3.2 and iOS 4.3.5 both took it** -- `told the device a charger is plugged in and it took it` --
  and still showed nothing. So the setting arrives and the OS does not believe it: older iOS asks the
  power-management chip, newer iOS believes the USB controller, and only one of those is being told.
- **And it follows this phone now.** "Follow this phone" is on by default: plug the real cable in and the device
  sees a charger, pull it out and it stops, the same way the battery indicator has always followed this phone's
  charge. The old switch stays underneath as a virtual cable.

**The engine, no longer a mystery and not what it looked like**
- **A translated block holds 4.6 to 5.3 instructions**, and ends on a branch: `NORETURN 80% JUMP 20%` on every
  device. That is a direct branch four times out of five and an indirect one the rest -- which is simply what
  ARM code looks like. There is nothing pathological in the translator, and the "three instructions a block"
  scare was the wrong number being read the wrong way.

- **The real question is why execution keeps coming back to the dispatch loop** (patch 0046). Blocks hold five
  instructions; the loop sees one every two or three. So roughly every other block execution leaves the chain,
  hundreds of thousands of times a second on a device doing nothing, and the engine's whole cost is paid per
  return. Four reasons, each calling for something completely different: the block was chained; the previous
  block's slot for that exit was already pointed at something else, so there was nowhere to record this one; the
  block spans two pages, which system emulation never allows a direct jump to; or there was nothing to chain
  from. They are counted now.

**Music on iPhone OS 2**
- **The decoder says it gave up and not where** (patch 0047). The reason string covered the DMA walk and 2.2.1
  came back with "no reason recorded", so it is failing past it. Everything after the walk has eleven ways out;
  rather than name eleven by hand, the line number is recorded. The source is right here.

**Caught in review, before this shipped**
- **Patch 0047 would have printed one line and swallowed the rest.** The once-per-change guard compared the
  reason, and the reason is now cleared at the start of every call -- so all eleven give-up sites past the DMA
  walk share the single string "no reason recorded". The first failure would have printed and every later move
  to a *different line* would have been silent, which is the one thing the patch exists to show. It compares the
  line as well now.
- **Patch 0046's own report overstated what it measures.** It said "both slots used" where the counter really
  means "the slot this exit needs was already pointed somewhere else" -- a block can be refused a chain with its
  other slot still free. Renamed in the log line and in the patch.
- **The signature stripper was checked against a real Mach-O** rather than read and trusted: the file length
  does not move, LC_CODE_SIGNATURE is gone, the command count and `sizeofcmds` come down by exactly that command,
  every other load command still parses and the code bytes are untouched.

## Halcyon 10.2

The first measurements came back, and two of them were wrong because of how they were taken. Both are fixed here,
and one finding stands on its own.

**What the first numbers actually said**
- Blocks end because **the translator decided** -- 99% of them, on every device measured, at three instructions a
  block against a budget of 510. The budget, the code buffer and the page edges account for nothing. So the
  short blocks are not the engine running out of room; they are the guest's own code, or something in the arm
  translator that stops far more often than it needs to.
- The jump-cache flush storm was not there this time: single digits a window rather than eight thousand a second.
  Worth knowing before anything is done about CF_PCREL.

**From the sixteen logs**
- **The iPod touch 2G's audio decoder is failing, and that is why iPhone OS 2 has no music** (patch 0045). The
  2.2.1 log carries `AMC: DMA decode failed` **283 times**, and AMC is the S5L8720's audio media codec -- the
  file's own header says it is on the path of every sound the system plays. The lock sound still works because
  that is raw PCM and never goes near it; anything that has to be decoded does. No other device in the set
  prints this once.

  The function has six ways to give up and printed one word for all of them. Each now says which, once, and
  again only when the reason changes.

- **The scaler refuses transfers on 3.2 and 4.3.5** -- `scaler: unsupported or invalid transfer 6 -> 1` -- up to
  39 times in a session. Noted rather than fixed: it has not been tied to a symptom yet, but it is the kind of
  line that turns out to be behind a black preview.

**Fixed**
- **"insn/blk" was not measuring what its name says, and sixteen devices nearly bought a wrong conclusion**
  (patch 0044). Instructions and blocks are both counted in the execution loop, just before a block is entered
  -- so a block reached by a chain, or by a goto_ptr that hit in the jump cache, is never counted at all. The
  figure is really *instructions executed per time execution fell out of the chain*. Every device from iPhone OS
  1.0 to iOS 7.1.2 reads 2.0 to 3.1, which says execution leaves the chain every two or three instructions. It
  does not say blocks are three instructions long, which is what it looks like it says and what I was about to
  report. The translator now counts what it actually produced, and the line says plainly which is which.

- **The interrupt names were wrong.** The table was indexed by bit number and filled in with the bit values, so a
  log reading `RESET x42691` was really arm's FIQ line and `EXITTB x270030` was the ordinary IRQ. An iPhone 4 on
  6.1.3 takes about 2,300 interrupts a second, two thirds IRQ and the rest FIQ -- not forty thousand resets.

- **"The translator ended it" is broken down by what ended it** (patch 0043): branches, dynamic jumps, exception
  returns, system-register writes, WFI and the rest, by name. One bucket holding 99% of the answer is not an
  answer, and three instructions a block is the biggest number in the engine's accounting.

- **The app probe gave up too early, again.** The kernel's refusal *was* in the console -- about twelve seconds
  after the app was started, because the main binary's first page is only checked when dyld finally jumps to it,
  and dyld on a 0.2 Minsn/s device takes a while to get there. The eight-second probe gave up first and read a
  console that had nothing in it yet. Twenty-five seconds now, and five to settle.

**The finding that stands**
- **It is not the file, and it is not where the file is.** The binary on the device is byte-for-byte what was
  sent. `lt-mkdirs` -- signed exactly the same way -- runs from inside the app's own folder, with the same
  sandbox profile, and exits 0. The signature matched before it was replaced and matches after. And the app is
  still refused at its first page.

  One difference is left: `lt-mkdirs` is static and entered straight from the kernel; an app is dynamically
  linked and reached through dyld. So there is a second control now -- `lt-notify`, this app's own dynamically
  linked helper, signed the same way, run from the same folder. On every iPhone OS 2 install it has answered
  with nothing at all, which is exactly what a program killed before its first instruction looks like. If it is
  refused too, this was never about apps.

**Also**
- **The charger says what it did.** "It never shows up" and "it was never asked for" have read identically in
  every log so far. Now the log says which, once, when it changes.

## Halcyon 10.1

**The engine, measured (patch 0042)**
- **Every figure now also says what happened in the last five seconds, not only since the device started.**
  The accounting's clock runs from the first dump and no counter is ever reset, so a boot, a first install and
  ten minutes of idling blur into one number -- and the longer a device runs, the more the beginning hides
  inside it. Two sessions cannot be compared that way, which is the only thing these numbers are for.

  Each dump carries a second line for its own window: the run and io split, instructions and blocks a second,
  instructions a block, interrupts a second, the lookups, misses and jump-cache flushes in those five seconds,
  and the mix of reasons blocks ended. The cumulative line is unchanged, so older logs still read the same way.

  This is what makes testing every version worth doing: boot cost stops contaminating the steady state, so a
  device's real behaviour can be read off one line regardless of what happened before it.

## Halcyon DP X

Ten, and from here the numbering follows Apple's: DP X, then 10.1, 10.2, and so on to 1.0. Those point releases
are the CPU arc -- the engine is the main work now -- with everything else carrying on beside it.


**The engine, measured (patch 0041)**
- **Why a block stops translating is counted.** 3.5 instructions a block is not what emulation costs; it is a
  block cut short four times in five, and nothing has ever said by what. Four buckets now: the translator ended
  it, the code buffer filled, the instruction budget ran out, or the budget had been cut short to stop at a page
  boundary -- with the mean budget beside them.

- **Which interrupt arrives is counted.** The line has said 3,447 a second for weeks and never which line raised
  them.

- **And the flags are named.** "same-pc miss: cflags bit 16" now reads `CF_NOIRQ`.

- **One experiment, behind a switch.** The accounting says the jump cache is thrown away 302,615 times against
  291,585 CF_PCREL invalidations. Those being that close is not chance: invalidating a single CF_PCREL block
  empties *every* CPU's whole jump cache, because a block that may live at any virtual address cannot be found by
  its own address. A device idling on its Home screen does that about eight thousand times a second -- which is
  why 5.7 million of its 16.9 million lookup misses found the cache simply empty.

  `IT_TCG_PCREL=0` builds arm guests without it. The translator has kept both paths all along, so the older one
  can still be asked for, and asking is the only way to find out what that cache is worth. Nothing changes
  without the variable.

  It is a switch you can reach: **Settings > Faster block lookup**, off by default, with the usual warning -- it
  touches the part that runs the device's own instructions, nobody has ever run these devices that way, and if
  something misbehaves or will not boot, turn it off. Reports say whether it was on.

  All 41 patches apply in order to the pinned tree, checked.

**Fixed**
- **The charger never showed up unless the switch was turned off and on again.** Three holes, all in the same
  few lines. The machine is told about the charger once when it starts -- before the guest has a USB stack to
  hear it -- and after that only when the setting's switch moves, which is why toggling it was the only thing
  that ever worked. A reset loses it as well, and this app restarts devices by itself now. And a no from a
  machine that has not booted yet was written down as "this device cannot do that", permanently, for every
  device opened afterwards in the same session, because the set that records it was never cleared.

  So: the set is cleared for each machine, a refusal is only believed once the guest is up, and the charger is
  simply said again twice a second. Each call sets one line and returns; saying it to a machine that already
  agrees costs nothing.

**Taken from upstream**
- **The signature is rebuilt the way the Mac app has always rebuilt one.** LightTouchMac's latest is almost all
  Linux and Windows frontends, which are no use here -- but `FirmwareKit`'s `Activation.signed` is, and it has
  been doing exactly this job on guest binaries for far longer than any of my attempts this week. Three things
  it does that mine did not, in the order they matter:

  1. **It sets `CS_ADHOC`.** A CodeDirectory whose flags do not say "ad-hoc" is one the kernel expects a CMS
     signature to vouch for, and when nothing can vouch for it the pages are refused. Mine wrote flags = 0 --
     a signature that claims to be endorsed and is not. That is the likeliest reason three signatures this app
     read as perfectly valid were refused at the first page anyway.
  2. **It rewrites in place and never changes the file's size.** Nothing is rebuilt, nothing moves, the signing
     allocation stays as it was, and entitlements and special-slot hashes are kept untouched. There is no layout
     left to get wrong, which was the other half of what I was risking.
  3. **It mends every CodeDirectory, not the first.** A modern signature carries two, SHA-1 and SHA-256, and the
     kernel picks; mending one and leaving the other is a signature that half matches.

  The CMS blob is dropped from the index, since it vouched for the hashes that were there and cannot vouch for
  these; its bytes stay put, which is what keeps the size the same. Checked against a real signed binary mended,
  a fat one mended, a healthy one left alone, the ad-hoc flag set, entitlements and identifier kept, and the
  length unchanged in every case.

**Changed**
- **The installed binary is read back off the device and compared with the one that was sent.**

  Air Hockey is the case that forces this. It arrived already signed with SHA-1 and its pages already matched --
  the best possible case, and the one where every theory so far says it should run. It was signed again here
  anyway, and the device's console still says:

      it_agent[47] Container: /private/var/mobile/Applications/7D67F8FD-...
      CODESIGNING: vm_fault_enter(0x1000): ... *** INVALID PAGE ***

  7D67F8FD is Air Hockey. Page 0 refused, as before. That kills the SHA-256 explanation, and it kills the
  decrypted-app explanation too: nothing was wrong with this signature by any measure available here.

  Which leaves the measurement. Every signature finding so far has been made against the copy in this phone's
  temporary folder, and the kernel checks the copy on the device. If those are not the same bytes, each of those
  findings has been about the wrong file -- which would explain a run of conclusions that each looked sound and
  each turned out to be wrong. So the binary is now fetched back after the install and compared, byte for byte,
  and the log says plainly whether what landed is what was sent.

- **And a control, because every reading so far has been of one thing with nothing to compare it to.**

  `lt-mkdirs` is a program this device is known to run: ad-hoc signed with SHA-1 by the same code that signs the
  apps now, living in /usr/local/bin, and every folder in an install is made by it minutes beforehand. The install
  now copies that exact file into the app's own folder and runs it from there. Two outcomes, pointing opposite
  ways: if it runs, a signed program is fine inside an app container and the objection is to the app's own binary;
  if it is refused, the same bytes that work elsewhere are refused *there*, the objection is to the place rather
  than the program, and no amount of re-signing an app could ever have helped.

  The second would explain the whole run at a stroke -- three signatures judged sound by three different
  measures, all three refused.

  This is the lesson from the iOS 4-6 fight, applied earlier. What eventually broke that one open was not another
  theory about iOS 6: it was noticing that 4 and 5 worked, with the same helper, the same options and the same
  staging path, which disproved six suspects at once. A working case is worth more than any amount of reasoning
  about the broken one, and until now this has had none.

**Fixed, from a read-through rather than a report**
- **The audio format is read, written down, and the unplayable refused.** Nothing transcodes: a file is copied to
  the device exactly as it stands, so whatever a modern phone hands over reaches a 2008 decoder untouched. The
  format was never even looked at. It is now -- codec, sample rate, channels -- and anything past 48 kHz or two
  channels is refused with a sentence saying so, because that cannot play on this hardware and sending it only
  means finding out from a Music app that falls over. This is a candidate for "We Major" crashing Music and
  nothing else did: the database said every song was 44.1 kHz stereo whatever it really was.

- **And the database now says the file's real sample rate.** It said 44100 for everything, which is a lie told to
  the one part of the device that has to decode it.

- **The control tidies up after itself.** `lt-mkdirs` makes a directory, and the agent cannot remove one, so the
  folder it is asked to make goes in /tmp rather than inside the app bundle, where it would have stayed for good.

- **The console is given a moment before it is read.** DP 9's probe looked the instant the spawn gave up and
  reported the console silent; the console did carry the refusal. Two seconds, and the question gets a real
  answer.

## Halcyon DP 9

**Fixed**
- **Music on iPhone OS 2 works.** Five songs, listed, playing, Cover Flow and all. `DBVersion` was the whole of
  it, and lockdown took the change in both places this time.

- **Apps on iPhone OS 2: the signature is replaced, always.** DP 8 said the kernel had no objection to
  DoodleJump. It was wrong, and so was the instrument that said it. The probe ran the app's binary, got no answer
  in eight seconds, and reported "still running, so the kernel allows it" -- a guess dressed up as a finding.
  The device's own console, in the same session, says what really happened:

      it_agent[57] Container: /private/var/mobile/Applications/65D2D370-...
      CODESIGNING: vm_fault_enter(0x1000): ... *** INVALID PAGE ***
      it_agent[69] Container: /private/var/mobile/Applications/E98CE1F7-...
      CODESIGNING: vm_fault_enter(0x1000): ... *** INVALID PAGE ***

  Those two containers are DoodleJump and Google. Both were refused at the page they start on, moments after
  being started, while the log said the kernel was happy.

  So it is a code-signing refusal, and the thing to explain is why a signature this app reads as valid is one
  the device will not take. The likeliest answer is the hash: a CodeDirectory built from SHA-256 verifies
  perfectly here and is unreadable to a kernel built in 2008, which hashes the page with SHA-1 and compares it
  against something that was never a SHA-1 hash. Nothing can match. The log now names the hash each binary is
  signed with, so that is answered rather than assumed.

  And on iPhone OS 2 every signature is now replaced on the way in, whatever it looked like, with an ad-hoc
  SHA-1 one. That question has been reasoned about wrongly twice; ours is one that kernel can definitely read,
  and the apps it replaces do not run as they are.

- **The probe no longer guesses.** It reads the kernel console for `INVALID PAGE` after running the binary, and
  when the console says nothing either way, so does it.

**Still to come**
- **Cover art on iPhone OS 1 and 2.** The Mac app writes an ArtworkDB and the thumbnails beside it; none of that
  is ported yet, so Music draws its placeholder note. Cover Flow works, it just has nothing to show.

## Halcyon DP 8

DP 7's two new log lines did their job: both questions it was meant to answer came back answered, and one of the
answers says a previous guess was wrong.

**Fixed**
- **The database version is set where the device will actually take it.** DP 7 tried to lower `DBVersion` in
  `/System/Library/Lockdown/Checkpoint.xml` and the device said `Put failed: error 5 (Input/output error)` --
  that file will not be overwritten in place on a stock 2.2.1, whatever the agent is allowed to do. But
  Checkpoint.xml only holds the defaults lockdownd starts from; `data_ark.plist` is its store of *changed* values
  and the one that overrides them. It is where a value set over USB lands, and it is the file the brick flag is
  already written to on every rescued device, so it is known to take a write and to be read at the next start.
  Both are written now, and the log says which of them took it.

**Changed**
- **An install reads back what the device has said about the app.** The kernel is not the problem: DP 7 reported
  `DoodleJump: signature matches the code`, and its binary was still running eight seconds after being started by
  hand. So "The application ... cannot be opened" is SpringBoard's own refusal, and that sentence is the only
  thing it ever puts on screen. It does report through ASL, which this app already reads -- that is where
  installd's refusal reason was eventually found -- so an install now reads today's store back for anything said
  about the app, without launching it. An earlier failed tap is still in there.

**Known, and now known for certain**
- **Apps that install and will not open on iPhone OS 2 are not a code-signing problem.** DP 6 fixed a real fault
  on the strength of one kernel message, and that fault is real; it is not this one. What SpringBoard objects to
  is still unknown, and the line above is there to find out.
- **No FairPlayID on these devices**, so the library is written unsigned -- lockdown has no iTunes values at all
  until iTunes has synced, which none of these have. The Mac app writes unsigned in the same situation, so this
  is parity rather than a gap, and `DBVersion` is the part that matters.

## Halcyon DP 7

**Fixed**
- **Music copies onto iPhone OS 2 and never appears.** Everything worked: the folders were made, 4.5 MB of song
  went across, the database was written, the log said the library lists two songs. Music showed nothing, and a
  restart changed nothing, because the device was never going to read that library.

  Two reasons, and the Mac app has known both for a long time -- this is parity work that was simply never carried
  over.

  First, `/System/Library/Lockdown/Checkpoint.xml` ships `DBVersion = 4` on iPhone OS 2. That tells MusicLibrary's
  ReadDulcimerDB to demand FairPlay's hash72 and an `iTunesDB.p7b` beside the library, neither of which anything
  but iTunes can make. Lowering it to 2 tells ReadDulcimerDB to read the plain binary iTunesDB this app writes,
  which is what 1.x does anyway. It is set now, once, and lockdownd restarted so it sees the new value.

  Second, the database was being written unsigned. The code to sign it (hash58, HMAC-SHA1 keyed from the device's
  FireWire ID) has been here all along and is tested against libgpod's own implementation -- it was never called,
  on a note in this file claiming the hardware predates the firmware that checks the signature. It does not. The
  iPod touch 2G on 2.2.1 checks it, and an unsigned library is not listed, with nothing anywhere to say why. The
  ID comes from lockdown's FairPlayID, which the Mac app asks lockdownd for over USB; there is no USB here, so it
  is read out of lockdownd's own store, where the brick flag already comes from.

  If a device has no FairPlayID the log now says so and names the keys lockdown does have, rather than leaving an
  empty Music app as the only symptom.

**Changed**
- **An install now says what it saw, not only what it did.** DoodleJump was installed under DP 6 on a stock
  iPhone OS 2, still would not open, and the log had not one word about its code signature -- so there was no way
  to tell whether DP 6 had looked and found it fine, or never looked at all. Saying nothing when nothing needs
  mending reads exactly like not having looked. Every Mach-O in the bundle now gets a line: no signature,
  signature matches, stale from page N, unreadable, still encrypted.

- **And the device is asked directly whether it will run the thing.** "The application ... cannot be opened" is
  all SpringBoard ever says, for every reason there is. So the install runs the app's own binary once: a kernel
  refusing a code signature kills it at its first instruction, which comes back as exit 137 -- the same answer
  that identified the unsigned helper in DP 4. Any other answer means the binary started and the problem is
  further in. SpringBoard starts it the same way when its icon is tapped, so this asks nothing new of the device.
  Between these two lines the next report says which half of the problem this is, instead of another guess.

**Note**
- **An app installed before DP 6 is still broken, and reinstalling it is the fix.** The re-signing happens as an
  app goes in, so anything already on a device went in under the old code and still carries the signature that
  the kernel refuses. Delete it and install it again.

## Halcyon DP 6

**Removed**
- **Zoom is off.** It went into DP 4 to be looked at, and it was not liked. The menu entries and the three-finger
  gesture are both gone and the picture always fits the screen. The code is still there behind one switch, so it
  can come back whole if there is ever a better answer for an iPad on a phone; the small-screen question is still
  open, and this is not it.

**Fixed**
- **An app that installs but will not open.** "The application ... cannot be opened", no crash report, nothing in
  the console naming it. The kernel log had it once, with no name attached:

      CODESIGNING: vm_fault_enter(0x1000): page 0xe019d3b4 obj 0xc141e3d4 off 0x0 *** INVALID PAGE ***

  0x1000 is where an armv6 app's first page lands. The kernel hashes every page the first time it is touched and
  compares it against the signature the app carries; a page that doesn't match is refused and the app dies before
  it starts. A decrypted App Store app is exactly that case -- the hashes cover the *encrypted* bytes, so the
  moment a crack writes the decrypted ones back, the signature describes a binary that no longer exists.

  DP 5 found half of this: iPhone OS 2 refuses to run a program with no signature. This is the other half --
  every one of these devices refuses to run a program whose signature is *wrong* -- and the two together say what
  to do. Not take the signature off, which would be fatal on iPhone OS 2; sign it again, over the code as it
  actually is. Halcyon now does that to every binary in the bundle on the way in, keeping the app's own
  identifier and its entitlements, and leaving a signature that still matches completely alone.

  Only on iPhone OS 2. Everything from 3 onwards takes the `cs_enforcement_disable=1` these devices boot with
  and runs a mismatched binary without complaint, so there a stale signature goes in the log and the binary is
  not touched: an app that already opens cannot be made worse by this.

  The signature it writes is byte-for-byte the one `build.py` makes for the guest helpers, which 43 tests stand
  behind; that is checked against it directly, along with a real signed binary mended, a fat binary mended,
  a healthy one left untouched to the byte, and the file's own headers left consistent.

  An app that cannot be helped now says so by name instead of failing silently: one that is still FairPlay-
  encrypted, and, on iPhone OS 2, one that has no signature at all.

- **A blank icon on the iPad.** The app already copies a bundle's icon to the classic names when it has none --
  that is what fixed the blank tile on iOS 4 -- but the names it wrote were the iPhone's, `Icon.png` and
  `Icon@2x.png`. The iPad has its own, `Icon-72.png`, and iPhone OS 3.2 (which only ever ran on an iPad) looks for
  that one for an iPad app. A modern bundle that keeps its icons in an asset catalog has none of the three, so the
  tile came up blank there for exactly the reason it did on iOS 4. It is written now too, on 3.2 and later.

  `ios/README.md` now writes down what the install actually does, step by numbered step, and which icon names are
  written on which versions and why -- so if one of these ever breaks a version that worked, there is something to
  compare against and one list to take a line out of, rather than a guess.

- **Adding music to iPhone OS 1 and 2 failed with "No such file or directory".** The song is copied to
  `iTunes_Control/Music/F00`, and the app asked the device to make `iTunes_Control`, `iTunes_Control/iTunes` and
  `iTunes_Control/Music/F00` -- but not `iTunes_Control/Music` in between. `lt-mkdirs` is one `mkdir` per path and
  nothing more: it does not make parents, and it cannot report a failure, because it ignores its errors so that
  setting the owner of a file that already exists isn't one. So the folder was never made, nothing said so, and
  the first part of the song landed on a path that didn't exist:

      putpart failed at 258047: error 2 (No such file or directory)

  The missing level is asked for now, and the folders are checked before three megabytes of song go after them,
  so the next one of these names itself instead of arriving as an errno.

- **"Connect to iTunes" came back after the restart that was supposed to fix it.** The flag was cleared and the
  device restarted a fraction of a second later. That restart is a hard reset -- the guest isn't asked to shut
  down -- so a file its kernel was still holding in memory simply went, and the device came back exactly as
  bricked as before, which looks identical to the fix doing nothing. The write is flushed to storage now and
  given a moment to land before anything restarts. If it still comes back, the second pass says so plainly and
  stops, rather than leaving a device that looks like it is restarting for ever.

## Halcyon DP 5

**Fixed**
- **iPhone OS 2 can install apps and add music on a stock device, with no jailbreak.** DP 4 got a jailbroken one
  working by using its own `mkdir`; this is the real fix, and it turned out to be a wrong belief written in our own
  build script. It said iPhone OS 2 and 3 run unsigned code because every prepared device boots with
  `cs_enforcement_disable=1`. That is true of 3 and everything after, and not of 2: its kernel is older than that
  boot argument and checks the signature of every executable page regardless. qemu-ios has always known this and
  signs its own agent for exactly that reason -- which is why the agent runs on that device while our helper was
  killed the instant it started.

  The helpers now carry an ad-hoc code signature, the same kind the agent has and made by the signing code already
  in the build script. A signed program is accepted wherever an unsigned one was, so nothing else changes. The two
  dynamically linked helpers came out byte-for-byte identical to the shipped ones, which is how we know only the
  signature moved; all 43 of the helper tests still pass, running the real code under an ARM emulator.

**Changed**
- **A device stuck on "Connect to iTunes" now fixes itself and says so.** The brick flag has been cleared since
  DP 2, but only the log said so, and the flag is read at boot -- so the screen stayed exactly as it was and the
  fix looked like it had not worked. A device showing that screen is doing nothing and cannot be used, so there is
  nothing to lose by restarting it: the app now clears the flag, says on screen what was wrong, and restarts the
  device itself. It is done at most once in a session, so a write that somehow did not stick cannot turn into a
  device that restarts for ever.

  This is instead of seeding the flag during preparation, which would spare a freshly prepared device even that
  one restart. It would do nothing for a device already made -- yours included -- and one automatic restart with
  an explanation is a small price for covering both.

## Halcyon DP 4

**Fixed**
- **iPhone OS 2 can install apps and add music again, and so can iOS 7.** Both were stopped by the same small
  program. The app carries `lt-mkdirs` into a device because a stock guest has no way to make a folder, and every
  install and every song needs folders made. On iPhone OS 2 it is killed the instant it runs (exit 137, which is
  SIGKILL); on iOS 7 it cannot even be written, because the volume it lives on is mounted read-only. There was no
  way round it in either case, so both devices simply failed.

  **iOS 7** is fixed outright, jailbreak or not: the helper is perfectly good there, it simply could not be
  written to a read-only volume, so it now goes to the writable one instead. Nothing about it depended on living
  in `/usr/local/bin`.

  **iPhone OS 2** is fixed on a jailbroken device, which has a real `mkdir` of its own to use instead. A stock
  one is not fixed and cannot be from the app's side: that kernel predates the boot settings that let an unsigned
  program run at all, which is why the helper is killed rather than refused. The agent itself only runs there
  because preparation bakes it into the firmware, and that is where lt-mkdirs would have to go too. Noted in the
  roadmap rather than bodged.

  In both cases the helper is tried first and the answer remembered, so devices where it works are untouched.

**Added**
- **Zoom.** Zoom in from the device's menu, up to three times, and move the magnified screen around with three
  fingers. For an iPad on a phone, where everything is otherwise too small to tap.

  It is not a pinch, deliberately. One finger and two belong to the emulated device -- a pinch has to reach Photos,
  Safari and Maps on *its* screen rather than zoom this app's view of it -- so the guest claims at most two touches
  and the third was free. The 3D view already had its own pinch zoom, which is untouched: nothing there is a direct
  touch surface. Taps still land where you touch at any magnification.

**Changed**
- **Two lines that repeated forever are now said only when they change.** The agent's list of what it can do is the
  longest line it writes, and it was written every few seconds for the life of the session; "Guest has /bin/mkdir"
  went the same way. Reports were carrying the same two sentences dozens of times.

## Halcyon DP 3

**Fixed**
- **iOS 7 and the other A4 devices were waiting on storage, and now they remember.** A quarter of iOS 7's time went
  on reading the emulated flash. Every one of those reads stops the whole emulated phone until it finishes, and the
  iPhone 4, the iPad and the iPod touch 4G were re-reading the same pages forever: the cache that makes this quick
  has been there since update 15, but it sits in a layer those three devices do not use. They now have their own.
  It should help iOS 4, 5, 6 and 7 on all of them, not just iOS 7, and the log prints its hit rate so we can see
  whether it is earning its keep. Emulator patch 0040.

## Halcyon DP 2

**Fixed**
- **iPhone OS 2 no longer stops at "Connect to iTunes".** That screen is the brick flag, which is not the same
  thing as activation -- the device that showed it was `Activated` the whole time and still bricked. Every iPod
  touch leaves the factory bricked, and the first iTunes handshake over USB is what clears it. The 1G's recipe
  writes the flag false by hand because that board has no USB; the 2G's does not, because the 2G has USB -- and on
  a phone there is no iTunes at the other end of it, so nothing ever cleared it. The app now clears it itself, the
  same false the 1G is given, with everything else lockdownd keeps in that file written back untouched.
  **Restart the device once after this runs** and it comes up to the Home screen.

**Still to come**
- **iOS 7 is sluggish, and the reason is storage, not graphics.** A quarter of its time goes on reading from the
  emulated flash, and the read cache that makes this quick does not cover the iPhone 4, the iPad or the iPod touch
  4G at all: their reads go straight to disk through a different route, so the same pages are read again forever.
  Every read stops the whole emulated phone until it finishes. The fix is to give that route the memory the others
  already have, and it would help iOS 4, 5, 6 and 7 on every one of those devices.
- **Music on iPhone OS 1**, by writing it into the device's storage while it is switched off. iPhone OS 2 needs
  none of that -- its agent answers and can take files directly, so music there works the ordinary way.

## Halcyon DP 1

The first developer preview. From here until 1.0, every push is a DP: fixes and additions gathered together, to be
hammered on rather than shipped one at a time.

**Added**
- **Files on the device can come off the device.** Hold a file and choose Export: it is copied off and handed to the
  share sheet, so it can be saved, sent, or just looked at. The device has always been able to hand files over — the
  agent has read them all along — there was simply no way to ask.
- **Your own files can go on.** The + button copies a file from this phone into the folder being shown.
- **A filter for the folder being shown.** This folder only: the device lists one folder at a time, and walking the
  whole filesystem to search it would take longer than anyone would wait.

**Fixed**
- **The file browser went dead until it was closed and opened again.** A folder is listed by running `ls` inside the
  device, and that came back empty both when the folder really was empty and when the guest was too busy or too
  freshly awake to answer in time. The two looked identical, so one slow answer left "Empty folder" on screen for
  good. It now asks again before believing a folder is empty, says plainly when the device isn't answering, and
  offers Try again instead of making you close the browser.
- **Delete in the file browser never worked.** It was a swipe action, and swipe actions only do anything inside a
  List — this is not one, so the button was never reachable no matter how you swiped. Delete and Export now both
  live in the menu you get by holding a file.

**Known, with the cause found and the fix still to come**
- **iOS 7 refuses to install apps.** Not the installer: every helper the app puts into a device goes to
  `/usr/local/bin`, and iOS 7 mounts that volume read-only, so each one fails with "Read-only file system". It takes
  simulated location down with it, for the same reason. The fix is to fall back to a writable folder; it touches
  several call sites, so it is coming on its own rather than rushed in beside this.
- **iPhone OS 2 stops at "Connect to iTunes".** That screen is `BrickState`, which is separate from activation.
  Every iPod touch ships bricked until iTunes clears it over USB. The 1G's recipe seeds the flag by hand because
  the 1G has no USB; the 2G's does not, and waits for an iTunes that never comes. Export
  `/var/root/Library/Lockdown/data_ark.plist` with the new Export and we will know for certain.
- **iPhone OS 1 draws every icon as a white box.** Every draw in a captured frame is untextured and solid white, so
  the icon textures are never bound. Parked deliberately: iPhone OS 1 is a curiosity rather than somewhere to live.

## Update 98 — The iPad Stands Up

App-side only. No emulator changes, so nothing about the games moves.

**Fixed**
- **The iPad reads upright now, in every view.** Its screen is mounted sideways in the real hardware: the panel
  scans out 1024x768 and iPhone OS lays its portrait Home screen out *inside* that, with the status bar along the
  panel's left edge. The 3D view had always turned the picture a quarter clockwise to put that right. No other view
  did, so the flat view, the bezel view and the immersive view all showed the iPad on its side. They now take the
  same turn, from the frames themselves, so all four views agree. The iPods and iPhones scan upright and are
  untouched.
- **Taps on the iPad land where you touch.** Touches are turned back by the same amount the picture is turned by,
  so correcting the picture corrected them in the same move.
- **Rotate left / right and Upright mean something on an iPad.** "Upright" used to be sideways, so turning the
  screen by hand could never reach a straight one. It can now.

**Added**
- **The first-frame line in a report says the screen's size and whether it was mounted sideways.** One line that
  answers "why is this device turned the way it is" without needing the whole log.

**Still to do on the iPad**
- The device still can't tell the app which way *it* thinks it is facing, so the screen doesn't follow a game that
  rotates. That is a separate thing, and it needs the device's own software: the part that asks only knows how to
  ask iPhone OS 3.1.3, and the iPad runs 3.2. It refuses to guess rather than risk hanging the device, which is the
  right call. Turning by hand works in the meantime.

## Update 97 — Build Fix, and Bones Shelved

App-side only. Stacks on 96, which did not build.

**Fixed**
- **The build.** One symbol was missing from the music database writer — my copy of it took the code either side of
  a single line and left that line behind, so `defaultVersion` wasn't there. Restored, and I re-checked the copy
  properly this time: every declaration upstream's writer has is now present.
- **The music path set up its helper too late.** It uses a small program in the device to make folders, and never
  put it there first. It would have built and then failed on the phone.

**Changed**
- **"Animated characters" (update 95) is shelved.** Tested on a device: with it on, Monopoly is *worse*, and no
  other game improves. It stays off by default, where it costs nothing — update 92's answer of "no such feature"
  is what makes Monopoly run, and that is untouched.

  The roadmap now records what was checked (the blending arithmetic is right), what wasn't, and the four things to
  look at next, in order. The missing piece is a capture of what the broken version actually draws — nobody has
  seen it yet.

## Update 96 — Music on the Oldest Devices

App-side only, no emulator rebuild. Stacks on 95.

**Added**
- **Music can be added to iPhone OS 1.x and 2.x.** Until now it was refused outright, and the message explained
  why: those versions have no way for anything but iTunes to add a song. They keep their library in a single
  binary file that iTunes wrote over the cable, and the device simply reads it.

  So the app writes that file itself now. The song goes where the Music app looks for it, and the library is
  rebuilt to include it.

  This is upstream's own database writer, carried over to the phone unchanged — the same code the Mac app uses,
  so both write the same format. What was left behind is its *reader*, which only exists to list what iTunes put
  there and needs a library this app doesn't carry. Instead the app keeps its own small record of what it has
  added, beside the library, and rebuilds from that. On an emulated device nothing else writes it, so the two
  come to the same thing.

**Untested.** It builds and the format code is exactly upstream's, but nothing has played a song on a 1.x device
yet. Photos and videos are the same job and aren't done; music came first because its format writer needed no
extra libraries.

## Update 95 — Bones

Stacks on 94. Emulator patch 0039, so the emulator libraries rebuild.

**Added**
- **Settings ▸ Animated characters (experimental, off by default).**

  Games of this era animate people and creatures by giving every point of a model a few "bones" and letting the
  graphics chip blend between them. Nothing this emulator runs on has that feature, so those calls were being
  ignored — models drew wrong, or the game gave up and closed. Both Monopolys want it; so do a lot of games with
  characters in them.

  The blending is now done in software instead, before each frame is drawn.

  **Read this before turning it on.** Classic Monopoly works right now *because* this is off: it asks whether the
  feature exists, hears no, and takes a simpler path — that's what took it from dying at 23 seconds to running for
  17 minutes. Switching this on moves it onto brand-new code. If Monopoly stops working, switch it back off.

  It's in Settings ▸ Advanced and in the classic settings list.

## Update 94 — Making the Sync Build

Update 93's sync broke the build. This fixes it. Push this before anything else.

Upstream added files that use Mac-only machinery, and the port's adapter didn't know about them:

- **`ServicesSandbox.swift`** is new, and it reaches for sandbox pieces the port removes on iOS. HostRuntime stopped
  building, and because everything depends on it, the app and the preparer went down with it. It's Mac-only code —
  the port talks to the device through its own in-device agent instead — so it's excluded on iOS now.
- **`Package1x.swift`** is new and reads RAR archives, which the iOS build doesn't include. RAR packages are now
  refused on the phone instead of failing the build.

Two other adjustments **turned out to be unnecessary**: upstream has since bounded that file streaming itself, in
the same shape, and better in one case. The adapter now recognises upstream's own version instead of trying to
apply a fix that's already there.

Also removed `ios/patches/0002-firmwarekit-ios.patch`, which nothing has referenced for some time — the real work
is `ios/scripts/patch-firmwarekit.py`.

**Two things the sync quietly took with it, restored here:**
- **`sync-upstream.sh` and `import.sh` deleted themselves.** The script removes everything that isn't on its keep
  list, and it isn't on its own keep list. Without this you couldn't sync again.
- **The front page lost its Halcyon name, logo and tagline**, and went back to an older version. Restored.

Delete `ios/patches/0002-firmwarekit-ios.patch` by hand after unzipping — a zip can add files but not remove them:

```
git rm ios/patches/0002-firmwarekit-ios.patch
```

## Update 92 — Never Hand Back Garbage

Stacks on 91. Emulator patch 0038, so the emulator libraries rebuild.

**Fixed**
- **Monopoly and NFL 2013 were being handed their own leftover memory as an answer.** When a game asks the
  graphics system a question the emulator doesn't recognise, it said no — and wrote nothing back. The game then
  read whatever happened to be sitting in that variable and acted on it. Monopoly asks "how many vertex units do
  you have?" right before starting a game, got a random number, and died. NFL 2013 does the same with a different
  question.

  Those two questions are now answered honestly, and **every** unrecognised question now gets zeros instead of
  silence. The refusal is still written to the log by name, so nothing is hidden — the game just gets a real
  answer instead of its own rubbish.

- **A home-screen restart no longer looks like the device rebooting.** Every install restarts the device's home
  screen, which takes the helper down with it. When it came back, one failed read was enough for the app to decide
  the whole device had restarted and throw away everything it had learned about this session — including the
  tracking that catches a game crashing. It now asks three times before concluding that, and says so plainly when
  it does.

**Still open:** Monopoly Here & Now's animated pieces need a 3D feature (OES matrix palette) that genuinely isn't
implemented yet. This update may get Monopoly past the crash; it won't make the pieces animate.

## Update 91 — Caught in the Act

App-side only, no emulator rebuild. Stacks on 90.

Update 89's report was meant to show Wipeout 2 crashing. It didn't contain Wipeout 2 at all. The log notes which
app is in front, but it only asked every thirty seconds, and a game that dies two seconds after you tap its icon
is gone long before the next question. The one report that mattered most was the one the log couldn't see.

**Fixed**
- **The log now checks which app is in front every three seconds** instead of every thirty. It's one small
  question and it only writes a line when the answer changes, so asking ten times as often costs almost nothing.
  The slower checks stay on their own schedule.
- **A game that quits on its own is now named as such.** If an app is replaced by the Home screen within half a
  minute of opening, nobody closed it — it ended. That's what a crash looks like from outside, and iOS 6 only
  writes a crash report sometimes, so this is often the only witness:

  `com.activision.wipeout2 went back to the Home screen after 3 s — it ended on its own`

## Update 90 — Written Down

Documentation only. No rebuild.

**Added**
- **ROADMAP.md now scopes "jailbreak a device that already exists."** It's wanted, and it's being held until after
  1.0 on purpose, so the reasons are written down rather than remembered: it patches the kernel's sandbox rather
  than just copying Cydia in, there are four recorded rounds of getting those patches right, and the risk is a
  device that won't boot rather than one that's merely missing apps.

  It also records the four things to confirm first, in order, and which one decides whether the whole feature is
  cheap or expensive. Next time this comes up — this year or next, me or someone else — it starts from there
  instead of from nothing.

## Update 89 — Half Measures

Stacks on 88. Emulator patch 0037, so the emulator libraries rebuild.

**Changed**
- **"Keep textures compressed" is now "Smaller textures", and it works on every graphics mode.**

  The compressed route saves the most but only works on the iPhone's own OpenGL ES, because the default mode draws
  it black. So the default mode now gets the other half of the idea: the artwork is unpacked as usual, then kept
  at **two bytes a pixel instead of four**. Half the texture memory, in a form every driver has handled for
  fifteen years, with nothing to trust and no way to produce a black screen.

  One switch, and it takes whichever route your graphics mode can actually do. Two times that works beats eight
  times that doesn't.

  Still experimental: the half-size route can show mild banding on smooth gradients.

## Update 88 — Black Is Not a Colour

Stacks on 87. Emulator patch 0036, so the emulator libraries rebuild.

**Fixed**
- **Keep Textures Compressed no longer ruins games on the default graphics mode.** Turned on, it drew Wipeout,
  Wipeout 2 and Bejeweled entirely black. The default mode (ANGLE) claims it can take this artwork, accepts every
  single piece without one complaint, and then draws it black — 145 textures uploaded, not one error reported.
  There is nothing to detect, so the mode is now named outright: it decodes as it always did, and the log says why.

  The setting still works on **the iPhone's own OpenGL ES** (Settings ▸ Graphics), which is the mode this artwork
  is native to. That is where to try it, and it is still experimental there.

- **The log now lists what the graphics mode actually offers** on every mode, not just one. Finding out what a
  host supports shouldn't need a special build.

This is what the toggle was for. Nothing broke for anyone who didn't turn it on, and the experiment cost one
build and no damage.

## Update 87 — Development Dream

App-side only, no emulator rebuild. Stacks on 86.

Every question that has to be asked costs a round trip, so this update makes the report answer the ones that kept
coming up.

**Added**
- **The report lists every setting**, not a hand-kept selection. The old list had already fallen behind — Graphics
  capture was missing from it, so a report couldn't say whether the thing slowing a session down was even switched
  on. Now the familiar ones come first and anything else the app has set follows automatically, so a setting added
  later can never go missing again.
- **The log says which app is in front.** The device has been able to answer this all along and nothing ever asked
  it, so every report left out the most useful fact in it: which game was on screen when the problem happened.
  It's now noted whenever it changes.
- **The lines that matter now include** why the machine stopped, a pause that looks like a freeze, the memory
  warning, whether textures are being kept compressed, and when memory was given back.

## Update 86 — Leave It Packed

Stacks on 85. Emulator patch 0035, so the emulator libraries rebuild.

**Added**
- **Settings ▸ Keep Textures Compressed (experimental, off by default).**

  Almost every game of this era stores its artwork in a compressed form called PVRTC. Until now each one was
  unpacked into plain pixels before use, because the Mac this emulator came from couldn't read it at all. Unpacking
  costs about **eight times the memory** — a single large texture goes from half a megabyte to four — plus the time
  to do it on every load.

  Your phone's graphics chip descends from the same family as the one in the device being emulated, so it reads
  this format natively. With this on, the artwork is handed over as-is: much less memory, less heat, faster loading.

  **It is experimental and it may break games.** It trusts your phone's graphics driver to draw the artwork exactly
  the way the unpacker does. Usually it does. Some games may show wrong colours or blocky edges. A few may look
  grainy in the distance, because fine detail levels can't be built from compressed artwork. Anything the driver
  refuses is unpacked as before, so it should never fail outright — but if a game looks wrong, turn it off and
  reopen the game.

  It's in Settings ▸ Advanced, and in the classic home's settings list.

## Update 85 — Room to Breathe

Stacks on 84. Emulator patch 0034, so the emulator libraries rebuild.

Update 84's memory line answered the question immediately. The app was using **2.07 GB**, and the frame rate dropped
to zero every time it sat there and recovered whenever it dipped. That is iOS taking memory back from an app that
has grown too big — not a graphics bug, but it feels exactly like a freeze, and it is behind the Wipeout 2 stalls,
the stutter, and probably some of the black screens too.

Three things were each given a big budget without anyone adding them up: the emulated device's RAM (512 MB), the
translator's code cache (512 MB) and the graphics memory cap (512 MB). iOS judges the total.

**Fixed**
- **Graphics memory now leaves room for everything else.** The cap drops from 512 MB to 320 MB. It was set against
  the emulated device alone, and because it was never reached, update 81's "give back the memory of apps that are
  gone" never actually ran — the phone ran out first. Now it can.
- **A pause says so.** When the app goes to the background and cannot save the device, it pauses it. That was
  silent, and a paused device is indistinguishable from a frozen one. It now says so in the log, and says when it
  starts again.
- **The log warns when memory gets dangerous**, once a session, with the setting that helps most.

**If it still stutters:** Settings ▸ Code cache ▸ **256 MB** is the next biggest saving, and it needs no update.

## Update 84 — Say Why

Stacks on 83. Emulator patch 0033, so the emulator libraries rebuild.

Wipeout 2 stopped dead while starting a race: the device froze, the app kept running, and nothing in the report
said why. Everything that announces itself had stayed quiet, so the cause could have been any of half a dozen
things that all look the same in a log. This update makes the two silent things speak.

**Added**
- **The device now says why it stopped.** Whenever the emulated machine stops, it names the reason in the log
  (`[runstate] the machine stopped: running -> ...`). A freeze that a person experiences as a crash should never
  again be a guess.
- **The log records how much memory the app is using**, next to the processor and frame-rate line. iOS kills an
  app that grows too large without telling the app, and until now a report could not tell that apart from any
  other sudden stop.

Neither changes how anything runs. They exist so the next report answers the question this one couldn't.

## Update 83 — Halcyon

App-side only, no emulator rebuild.

**Changed**
- **The app is called Halcyon now.** Same app, same project, its own name — *forward thinking, legacy reborn*. It is
  still built on samhenrigold's LightTouchMac, and both About screens say so. The repository, the bundle id and
  `LightTouch.ipa` keep their old names on purpose: renaming those would break every install that already exists.
- Screenshots and recordings now go to a Photos album called **Halcyon**. Anything already saved stays in the old
  **Light Touch** album.
- The guest's status bar carrier reads "Halcyon" on a fresh install. If you have set your own, it is untouched.

## Update 82 — Roadmap

Documentation only.

**Added**
- **ROADMAP.md**: what 1.0 means as a checklist, every open bug with what is already known about it, and what is
  deliberately being left for later rather than forgotten.
- The logo and tagline on the front page, and a plain note on how this was built: the emulator is not AI-written,
  the iOS port is.
- The front page no longer claims the port is untested. It had said so since the first commit.

## Update 81 — Spring Cleaning

Stacks on 80. App-side plus emulator patch 0032, so the emulator libraries rebuild. Fixes what update 80's test run
turned up.

**Fixed**
- **Games stop failing to load after a while.** Every install or uninstall restarts the home screen, and that closes
  every open app without letting it clean up. Their graphics memory was never given back: by the time Wipeout 2
  finished loading, five closed apps were holding nearly all of it, and from then on no game could even get a screen
  to draw on — which is the "system unusable" after Wipeout, and very likely Minecraft's crash too. Graphics memory
  of apps that are gone (or have sat unused in the background for 30 seconds) is now given back when it's needed.
- **Wipeout's black shapes.** The obstacles were drawn solid black because the way Apple's GLKit sets an object's
  colours and lighting (one call family the emulator didn't handle) was being dropped, leaving them all at zero.
  Those calls now go through. This should fix Wipeout 1 and 2, and other games built on GLKit.
- **Reports small enough to send.** Update 80's log was 458 MB: one line repeated eight million times while no game
  could get a screen. That line now prints once, and the log is split every 32 MB, keeping the start of the session
  and the latest two parts, so a report always stays sendable.

## Update 80 — Halfway to Heaven

Stacks on 79. App-side plus emulator patch 0031, so the emulator libraries rebuild. The 80th update: from a device
that wouldn't show a picture to iOS 3 through 6 installing apps and Where's My Water, Need for Speed, Crash Team
Racing and Super Monkey Ball drawing right.

**Fixed**
- **Shaking the phone shakes the device.** Only "which way is down" was ever passed on from this phone's motion
  sensors; a shake is all movement and no "down", so it never arrived. A firm jolt (past 1.4 g) is now a shake on the device
  (what iOS's shake-to-undo and games look for), at most one every 0.6 s, while Tilt is on.
- **Tilt is smoother, and its sensitivity is yours to set.** It was smoothed heavily and sent only once it had moved a
  whole degree, 30 times a second, so a rolling ball moved in steps that read as twitchy. Now it's lightly smoothed,
  sent 60 times a second from a quarter of a degree, and Settings ▸ Tilt sensitivity (shown while Tilt is on) scales
  it: 100% is this phone's exact tilt, 40–80% are gentler, measured from the way you held the phone when tilt came on.
- **Sound that isn't floaty.** With Smooth sound on, the playback speed was re-tuned ten times a second chasing the
  buffer, and a time-stretcher whose speed never sits still warbles. It now follows the pace the emulator actually
  makes sound at over the last three seconds, changes slowly, and moves in whole 2% steps.
- **A little more speed.** The built-in profiler stops the device's CPUs for a moment every time it samples, ten times
  a second. After the first two minutes of a session it samples twice a second instead.
- **Minecraft's black screen after it turns sideways (likely).** Minecraft starts upright, rotates to landscape and
  goes black with the game still running underneath. Its log says why: after the rotation it keeps drawing into
  framebuffer 1, whose picture belongs on the screen, but the emulator had stopped treating that framebuffer as the
  screen, so all twenty of its draws a frame went nowhere. A framebuffer drawing into the screen's own picture is
  now always treated as the screen, and deleting the framebuffer in use now behaves the way the real iPhone does. If
  it's still black, the log now lists the game's last 24 framebuffer steps in order, which says exactly what's left.

**Added**
- **Why an app quits the moment it opens.** FIFA 14 shows its launch image and is gone within a second, and the log
  had nothing to say: it never creates a graphics context, so it isn't a graphics bug, and iOS doesn't log a crashed
  app anywhere we were reading. iOS does write a crash report, though — the process, the exception, the crashed
  thread and, for an app that dies before it starts, dyld's own reason ("Symbol not found", "Library not loaded").
  The app now reads the device's newest crash report every 30 seconds and puts the lines that matter in the log the
  first time each one appears (or says once that there is none).
- **Whether a device can run an app, at install time.** The installer now logs which CPUs an app's code is for, the
  iOS it needs and any hardware it requires, and warns when it can't run here: code only for armv7s (iPhone 5) or
  newer, which iOS refuses without writing any crash report, or a minimum iOS newer than the device's.
- **"Install anyway?"** Installing an .ipa first checks whether the device can run it (its code's CPU, the iOS it
  needs) and asks before copying anything when it can't. The installer logs the same findings for every app.
- **A banner when an app crashes.** A crash on the device while you watch shows up under the screen in a line — which
  app, and why ("it needs something this iOS doesn't have", or the exception) — for twelve seconds.
- **Uninstall, without a jailbreak.** Apps on the Device ▸ ⋯ ▸ Delete now works on any device. Without a jailbreak
  there's no `rm`, so the app's Info.plist and executable go (which is what makes a folder an app; its other files
  stay), then iOS 5 and 6 rebuild their app list from disk the same way installs do since Update 75, and earlier
  versions have the entry taken out by hand. A jailbroken device removes the whole folder.

- **An iOS 6 app icon.** Same picture, with iOS 6's gloss: a bright band over the top half ending in a soft arc, and a
  faint bevel at the edges. Modern iOS draws icons flat, so the gloss is in the artwork itself.
- **Settings in the iOS 6 look.** The full Settings page can be drawn the way iOS 6 drew its own: pinstriped
  background, glossy blue bar, embossed section headers over white grouped cells, and iOS 6's ON/OFF switches.
  Settings ▸ View ▸ iOS 6 look, on by default; off brings back the glass cards.

- **Location on the iPhone 4 (iOS 5 and 6), simulated.** Only the 3GS has a GPS receiver the emulator answers for, so on
  every iOS 6 device Location Services found nothing. iOS 5 and later have another door, the one Xcode uses to set a
  location on a real iPhone: CoreLocation's simulation interface, which locationd honours from a process carrying the
  `com.apple.locationd.simulation` entitlement. New guest helper **lt-locate** (`ios/guest-helper/lt-locate.S`) is that
  process — `[CLSimulationManager appendSimulatedLocation:]`, `flush`, `startLocationSimulation`, each asked for with
  `respondsToSelector:` first — and `build.py` now signs helpers that need it the way `ldid -S` does (an ad-hoc
  CodeDirectory plus the entitlements; prepared devices run unsigned code, and the kernel still reads entitlements
  from the blob). Settings ▸ Location now shows on iOS 5/6 devices; with it on, this phone's position goes in when the
  device starts and whenever you've moved 25 m. If this iOS turns it down, the log says exactly what it lacked. Eight
  new emulator tests run lt-locate against a faked Objective-C runtime: the calls, their order, the coordinates as
  doubles on the stack where Apple's ABI puts them, and every way it can be missing something.

**Not yet**
- Anti-aliasing (`APPLE_framebuffer_multisample`): no game tested so far asks for it (no `UNHANDLED` line in any log),
  and resolving it needs a framebuffer blit the ES 1.1 host context doesn't have. It waits for a game that needs it.

## Update 79 — Water in the Box

Stacks on 78. Emulator patch 0030, so the emulator libraries rebuild.

**Fixed**
- **Where's My Water's water (and very likely its dirt).** Update 78's capture showed the draw that makes the water
  reading the wrong data: the positions and colours of a tiny four-corner square drawn just before it, stretched to
  460 points, with no texture coordinates — so it drew nothing, and the water layer stayed empty. The game keeps its
  water in a *vertex array object*, a saved bundle of "where this mesh's points, colours and texture coordinates
  are" that it switches to with one call. Our emulation of those bundles only saved the kind newer (OpenGL ES 2.0)
  apps use, and Where's My Water is an ES 1.1 game, so switching bundles did nothing and every such draw used
  whatever the previous draw had left behind. The bundles now save and restore the ES 1.1 arrays too, the way the
  real iPhone does. Any other ES 1.1 game that uses them is fixed the same way.

## Update 78 — Alpha Zero

Stacks on 77. Emulator patch 0029, so the emulator libraries rebuild.

**Changed**
- **Where's My Water: the missing layer is found; this capture says why it is empty.** The first capture (Update 76)
  read back every hidden layer the game draws, and one of them is the culprit: a 320x480 layer that comes back white
  with **no alpha anywhere**, in every capture. The game puts it on screen blended by that alpha, so it lands as
  nothing — drawn, and invisible. Of the three draws that go into it each frame, only one can put alpha in, and it
  doesn't: it is a texture multiplied by per-vertex colours, with no texture coordinates. Which of those is zero is
  a different fix each time, and the first capture couldn't see either. Graphics Capture now also logs the colours
  and texture coordinates each draw actually reads, the scale its geometry is drawn at, how the layers are combined,
  and the format of every texture the game loads. Same steps as before.

## Update 77 — Where's the Switch

Stacks on 76. App-side only; builds from cache.

**Fixed**
- **Graphics Capture can be found.** 76 put its switch on the home screen's settings and the iOS 6-style Settings
  page, but not on the full Settings screen most people open, and not on the classic home screen's own list. It is
  now in all of them: Settings ▸ Advanced ▸ Graphics capture (with an ⓘ saying what it does), and Graphics Capture
  under Settings on the classic home screen.

## Update 76 — Say Cheese

Stacks on 75. App-side plus emulator patch 0028, so the emulator libraries rebuild.

**Added**
- **Settings ▸ Graphics Capture.** Where's My Water draws its level at 60 fps with the dirt and water missing, and
  the log can only get so far: 420 of every 1440 draws go into offscreen render targets, every one of them complete,
  and nothing says whether the dirt was drawn into its target and lost when composited, or never drawn into it at
  all. The screen looks the same either way, and guessing between the two is how a fix gets wasted. With the switch
  on (it takes effect at the next boot), every ten seconds one frame's draws are traced and that frame is saved
  together with **every offscreen render target read back at the same instant**, colour and alpha separately. Each
  traced draw also logs where it went and everything that can make it vanish once its vertices are right: what
  units 0 and 1 sample and how they combine, the alpha test, the stencil test and the colour mask. The newest four
  captures are kept and go into the next report you share, as PNGs in `graphics-capture/`. It slows games down, so
  turn it off afterwards. Nothing changes with it off.

## Update 75 — Make It or Break It

Stacks on 74 (push this one; it carries 74 too). App-side only; builds from cache.

**Fixed**
- **iOS 6 installs apps again.** Update 55's build, run on 22 Nov 2026 on the same iOS 6 device every update
  since had failed on, installed eBay and brought back every app installed before it: "iOS rebuilt its app list
  with eBay in it", 17 seconds after the Home screen restarted. So iOS 6 *does* rebuild its app list. What stopped
  it was what came after 55: SpringBoard unloaded and loaded instead of simply stopped, a six-second wait where it
  takes nearer twenty, installd left running with the old list in memory, and an installd that refuses every app
  (-1) asked first. iOS 6 now does exactly what 55 did — copies the app in, deletes the app list, clears the icon
  caches, stops installd, stops SpringBoard, and waits 30 seconds for iOS to write the list itself — and only if no
  rebuild comes does it put the old list back with the app added by hand, as 55 did. installd is no longer asked
  on iOS 6. iOS 2–5 are untouched.

## Update 74 — Its Reason

Stacks on 73. App-side plus the guest helper; builds from cache.

73 proved two things on iOS 6: the app list is never rebuilt, and a full reboot doesn't bring the app up either.
So both of the paths we control are exhausted, and what's left is to stop working out installd's reasons from the
outside and read them.

**Added**
- **installd's own reason for refusing.** `MobileInstallationInstall`'s third argument is a callback, and it is
  how installd reports progress and, when it fails, *why* — the `ApplicationVerificationFailed` /
  `PackageExtractionFailed` dictionary iTunes and ideviceinstaller show. The return value is only a generic `-1`.
  We have passed `NULL` there since the first version of `lt-install`, so every refusal on iOS 6 arrived with its
  reason attached and was thrown away. `lt-install` now hands installd a callback that prints each status
  dictionary with `CFShow`, with stderr folded onto stdout so it comes back with everything else, and the log
  condenses it to `installd said: Error = …; …`. Tested under the emulator by playing installd: the callback is
  called with `r11` scrambled the way it is inside MobileInstallation, and must still reach `CFShow` with the
  status and return cleanly. Without `CFShow` it installs exactly as before.
- **The app list, once per boot.** After a reboot the app still wasn't on the Home screen, which leaves two very
  different explanations: iOS read the list at boot and threw our entry out, or the entry survives and SpringBoard
  looks somewhere else. `App list at boot:` lists every installed app the device's list holds, so one look says
  which.

## Update 73 — Let iOS Write It

Stacks on 72. App-side only plus the guest helper; builds from cache.

**Fixed**
- **lt-notify only ever posted the first of its three names.** It used `r9` as the loop counter, and on iOS `r9`
  is a *volatile* scratch register — Apple's ARM ABI departs from AAPCS here — so `notify_post` was entitled to
  destroy it, and did. The counter came back wrong after the first call and the loop ended. 72's log shows exactly
  one name going out where three were asked for, which means **the notification idea was never actually tested**:
  `com.apple.LaunchServices.applicationRegistered` never fired. The loop uses `r6` now, and the emulator's fake
  `notify_post` scribbles over `r9` the way a real one may, so this cannot pass in the test and fail on the device
  again — which is precisely what it did.

**Added**
- **The app list is handed back to iOS to write, the way it was before update 61.** Until 61 every install from
  iOS 4 up took the installation cache away and let MobileInstallation rebuild it from the app folders as the Home
  screen started — the jailbreak-era "delete the plist" fix. **It drew icons.** It was removed because of how it
  failed, not because it didn't work: the cache went, SpringBoard restarted, and nothing checked for thirty
  seconds. On a device where the rebuild never came, SpringBoard came up with no app list at all, fell over, was
  restarted by launchd and fell over again — a boot loop, with the old cache put back long after the Home screen
  was already looping.
  Nothing was wrong with the rebuild. What was wrong was the thirty seconds and having nothing to put back. Both
  are gone: by the time this runs the device already holds a complete, valid, hand-written app list with the app in
  it, so there is a known-good copy to restore; it is kept in memory, polled for twice a second instead of once
  every two, and restored after **six** seconds rather than thirty. Six seconds is less than one SpringBoard
  launch, so the worst case is a single restart rather than a loop, and the device ends up where it started —
  installed without an icon, rather than bricked.
  It runs once per app per boot, and only when SpringBoard has already read the hand-written list and declined to
  place the app, which on iOS 4 and 5 never happens because installd does the install there.

## Update 72 — Nobody Told Anybody

Stacks on 71. App-side only plus a new guest helper; builds from cache.

71 asked installd as mobile. It said no the same way:

```
installd: turned it down as root (-1); asking again as mobile, ...
installd: and turned it down as mobile too (-1)
```

So it isn't who's asking either. That's two hypotheses retired in one build, which is what they were for.

**Fixed**
- **Nothing was ever told the app existed.** I have been reading this line backwards for three updates:
  *"SpringBoard's icon layout does NOT mention Skype, so it read the app list and declined to place it."*
  It did not read the app list. **SpringBoard never reads that plist** — it asks `installd`, which keeps the
  list in memory. A cache this app rewrites behind installd's back is a cache installd has never read, so
  SpringBoard is answered out of a list that predates the install and quite correctly draws no icon. The files,
  the icons, the 57-key entry, the sequence bump: all correct, all invisible.
  installd ends a real install by posting a Darwin notification, and that is the *only* reason anything else
  re-reads. iOS 4 and 5 never needed it from us because there installd does the install itself and its own list
  is already right — which is exactly why this only ever showed up on 6. So the same notifications now go out by
  hand after the cache is written: `com.apple.mobile.application_installed`,
  `com.apple.LaunchServices.applicationRegistered` and `com.apple.mobile.installation_cache_changed`.

**Added**
- **`lt-notify`**, a fourth guest helper — an armv6 program that posts Darwin notifications through `notify_post`,
  built the same way `lt-install` is (dyld binds `dlopen` and `dlsym`, everything else is looked up) and checked
  the same way: five tests under the ARM emulator covering the names it posts and their order, a failing post, no
  names at all, and an iOS with no `notify_post`, which it reports rather than pretending.

## Update 71 — The Clue That Shook the World

Stacks on 70. Rebuilds the emulator (patch 0027 changes) and the guest helper.

The comparison that should have come first: **iOS 4 and 5 install fine, and only 6 refuses.**

```
iOS 4:  installd installed Fruit Ninja (com.Halfbrick.Fruit) ... in 2 s
iOS 5:  installd installed Twitter (com.atebits.Tweetie2) ... in 4 s
iOS 6:  installd: Twitter not installed, code -1
```

Same lt-install, same 8220-byte binary, same options dictionary, same staging path, same AppSync. Six updates of
suspects — argv, the marshalling, the path, AppSync, dyld's restriction marker — are all disproved at once by a
working case, because every one of them is identical on the two versions that work.

**Fixed**
- **The install now asks as mobile when root is refused.** The one thing that never varied is *who is asking*. The
  agent spawns lt-install as root; iTunes installs through installation_proxy as **mobile**, which is who owns the
  staged package and the container it goes into — and iOS 6 is the release that tightened installd. `lt-install`
  takes a uid as its second argument now and drops to it (setgid before setuid) before calling
  MobileInstallationInstall. Root is still tried first, so nothing that already works changes, and the log says
  which one installd accepted.
- **A framebuffer repair that made things worse now undoes itself** — and this is the dirt and the water in
  Where's My Water. 65 taught this host to put back attachments it had skipped for a framebuffer it took for the
  CA drawable. When that repair *doesn't* help, it used to leave the framebuffer withdrawn and broken anyway: a
  drawable renderbuffer has no storage of its own, which is exactly what makes it a drawable, so replaying its
  attachment gives `INCOMPLETE_ATTACHMENT` and **every draw into that framebuffer is thrown away**. The game
  renders its dirt and its fluids into offscreen targets and composites them, so they came out empty while the
  background art, drawn straight to the screen, looked perfect — `1200 offscreen draws` an interval and
  `drawable mean rgb = 0,0,0` in the log, which is a level you can play only if you know where the dirt is.
  Withdrawing the guess was itself a guess, and a one-way one — the very fault 65 was written to cure. It is
  reversible now: if the repair leaves the framebuffer incomplete, the guess goes back, and the log says so.

## Update 70 — Phone Home

Stacks on 69. App-side only; builds from cache.

69 asked the install one question and got a clear answer. `lt-install` wrote its path file, no `argv did not arrive`
line appeared, and installd still said `-1`. So argv was never the problem, and `-1` now means one thing only:
**installd was reached, and it refused.** Five updates of suspects are finally down to one fact.

**Added**
- **A call or a text, on a timer.** The modem could always ring on demand, which is a button. Now it can ring in
  thirty seconds, which is an alibi: set it going, put this phone down, and the 2007 one rings itself in your hand.
  Calls and texts both take a delay — now, 15s, 30s, 1m or 5m — and whichever is waiting shows a live countdown
  with a cancel, on whichever card you are looking at. It needed nothing new in the emulator: the baseband has had
  `incoming-call` and `incoming-sms` all along, so this is a timer in front of the buttons that were already there.
  The device still has to be on the network before it can ring, and it says so rather than pretending.

**Removed**
- **installd's job goes back the way the device shipped it.** Update 64 rewrote that job to point installd's stderr
  at a file so a refusal could say why. It never said anything — installd reports through ASL and not stderr, which
  three updates of empty log files established. What the edit *did* do was unload and reload a system daemon two
  seconds before asking it to install something (the guest's own syslog shows installd being SIGKILLed), and then
  leave it running from a job this app had rewritten. That was the last thing in the install path this app changed
  and did not control, and it is gone: the original is put back from the backup, the backup and the dead log file
  are deleted, and nothing rewrites that job again. Whether or not it was the reason installd said no, it had no
  business being there while we were trying to find out.

**Added**
- **installd's own words, out of ASL.** This is the one place its refusal reason has ever been, and the one place
  nobody has looked. `syslog` only exists on a jailbroken device, but the store itself is a plain file on every
  device — `/var/log/asl/<date>.asl`, plus the per-uid store that holds a root daemon's messages. The names are
  built from the date instead of listed, because listing needs a shell that stock iOS 6 hasn't got. A refusal now
  reports what ASL has for installd instead of reporting that an empty file was empty.

## Update 69 — Three Times The Width

Stacks on 68. Rebuilds the emulator (patch 0027) and the guest helper.

Two measurements, not two theories. Both came out of reading the paths end to end rather than trying the next idea.

**Fixed**
- **Every A4 device was rendering into a frame buffer a third of its panel's width.** The log has carried the whole
  thing all along, in two lines nothing reconciles: `[gles-angle] frame buffer on an IOSurface (320x480, 1280 bytes
  a row)` and `[gles] present target -> base=0x07b0f000 960x640`. 320x480 isn't a measurement of anything — it's
  the initialiser of the frame buffer's size, and the emulator corrected it from exactly one machine type, the iPod
  touch 2G. So the 3GS keeps 320x480 and is right by coincidence, and the iPhone 4, iPod touch 4G and iPad 1 —
  every board that runs iOS 6 — kept it and were wrong. **That the one setup you said works is iOS 3 on the 3GS is
  not a coincidence.**
  What that did to a frame, in order: the app asks its drawable how big it is, is told 320x480, and sizes its
  viewport to that — so it draws the whole scene into a quarter of the screen. Then the present crops to the same
  guess, `MIN(960, 320)` by `MIN(640, 480)`, and copies 320x480 of pixels into a 960x640 surface. Rendered
  correctly, presented into the corner. The log agrees frame by frame: `ok=1 failed=0`, nothing refused, nothing
  dropped — which is exactly why five rounds of looking for something that failed found nothing. **Nothing failed.**
  That is Need for Speed Shift's corner window; and a game that instead checks its framebuffer and finds 320x480
  attachments under its own 960x640 renderbuffer is the crash on open.
  The size now comes from three places that already knew it instead of from a default: the panel's size from the
  display's own console (every board has one, so no machine type is involved), the render target from the surface
  CoreAnimation is actually presenting into — the only place an iOS 6 app ever states it, and re-adopted when you
  rotate — and the IOSurface itself, which until now took a width and height and ignored them once it existed, so
  it could never grow.
- **`lt-install: -1` now means one thing.** It meant two: `MobileInstallationInstall` returns -1 for a refusal, and
  `lt-install` printed -1 for a missing argument as well. The app mapped -1 to "installd turned it down", so five
  updates were spent on installd, AppSync, dyld's restriction marker and the staging path for a failure that may
  never have reached installd at all — which would also explain the one-second refusal, the empty installd log, and
  why each of those three suspects came back innocent. A missing path is `-7` now, a null one `-8`, and the test
  suite asserts that neither can be mistaken for a refusal and that neither calls installd.

- **The boot-time repairs now survive a reboot, and say so when they can't run.** They used to get exactly one
  chance: the app waited up to five minutes for the guest's agent, ran the web-proxy fix and the GL front-end
  revert on the first answer, and then stopped watching for good. So a guest that rebooted — or a SpringBoard
  restart that took the agent with it — came back with preparation's dead web proxy and nothing left to put it
  right, and the internet went slow again with no way to tell why. And if the agent simply took longer than five
  minutes, the whole thing gave up **without a word**, which looks identical to an agent that is broken.
  The app keeps watching for the life of the session now, and says so if the five minutes pass. Both repairs read
  the guest's own files before changing anything, so a pass with nothing to do costs one read and stays quiet.
- **"A fresh agent said hello" is no longer mistaken for "a fresh boot."** That distinction didn't exist before,
  because the agent was only ever asked once. Now that it's asked repeatedly, clearing the once-per-boot markers on
  every reconnect would have made each install pay for a refusal twice over. The guest's `/tmp` settles it: a
  reboot empties it, so a marker's absence is a new boot and nothing else.

**Added**
- **The install no longer depends on argv arriving.** `lt-install` is the one guest helper dyld loads, and whether
  argv survives dyld's hand-off into a dynamically linked program with an `LC_UNIXTHREAD` entry is the single step
  in this path nobody had measured. Rather than measure it and come back, `lt-install` now takes the path from the
  command line when there is one and reads it from a file the app writes beside the .ipa when there isn't, printing
  `argv did not arrive: ...` when it falls back. The install works either way and the log says which way it went.
  `build.py --check` fails if the assembly and the app ever disagree about that file's name, since two places that
  must agree is how this class of bug starts.
- **Two silent black screens now say why.** Both returns in the panel present — a drawable that doesn't match the
  panel, and a board with no direct panel present — were reachable with nothing whatsoever in the log. They each
  explain themselves once now.

## Update 68 — Shaped Like Theirs

App-side only; builds from cache. Stacks on 67's staging change.

**Fixed**
- **The app-list entry is now shaped the way this iOS shapes its own.** Until now the app's entire `Info.plist` went
  into the entry: **47 keys against the 19 iOS writes**, carrying things no app list has any use for —
  `BuildMachineOSBuild`, `CFBundleSignature`, `CFBundleDocumentTypes`, `CFBundleDevelopmentRegion`.
  The app was always *listed* — reading the cache back found it every time — and the Home screen stayed empty even
  after `uicache` ran, which is the tool whose entire job is to make SpringBoard look again. An entry that is found
  and drawn by nothing is an entry SpringBoard is reading and rejecting.
  So the shape is no longer guessed. The install takes a template from an entry **iOS wrote itself on that device**
  — a User one if installd has ever placed an app, otherwise the richest System one — keeps the keys that template
  has, adds the handful SpringBoard needs to name and draw a third-party app (the `CFBundleIcons` family, which a
  System entry has no use for and a User one cannot do without), adds the four only an installer can know, and drops
  everything else. With no template at all nothing is dropped, because a guess at the shape is worse than the shape
  we already had.
  The log prints the template's full key list, so if this still isn't right the next attempt starts from the real
  thing rather than another inference.

**Added**
- **Whether SpringBoard actually placed the app.** `IconState.plist` is SpringBoard's own record of which icons sit
  on which page, and nothing else writes it. An app that reaches the installation cache and never reaches IconState
  is one SpringBoard read and declined to place — which is a completely different fault from one it never heard
  about, and the Home screen looks identical either way. The install now says which.

## Update 67 — The Wrong Doorstep

App-side only; builds from cache.

**Changed**
- **An .ipa now waits for installd in PublicStaging, where iOS's own installer expects packages**, instead of in a
  folder of ours under `/var/mobile/Media`. Same volume, same owner, and installd refused every single time.
  What made the path suspicious was 66's timing, not a theory: the refusal came **one second** after lt-install
  started, on a 21 MB package. Nothing unzips 21 MB in a second on an emulated A4 — installd was turning the file
  down *before looking inside it*, which is the shape of a path check, not a signature check. Every tool that has
  ever driven this API (ideviceinstaller, iTunes) stages into `PublicStaging` first.
- **And it asks twice.** installd is handed an absolute path here, but the API has always been driven through
  `installation_proxy`, which passes a path relative to `/var/mobile/Media` — `PublicStaging/foo.ipa`. A path check
  that only accepts the relative form would look exactly like what we have been seeing. A refusal costs about a
  second, so both spellings are tried and the log says which one installd took, rather than another round of
  picking one and hoping.
- The empty installd log is now explained rather than just reported: installd reports through ASL, not stderr, so a
  redirect that catches nothing rules out the redirect, not installd. That avenue is closed; the path is the live one.

**Known, from update 66's own evidence**
- The hand-written app-list entry carries **47 keys where iOS writes 19** — our whole `Info.plist` goes in, including
  `BuildMachineOSBuild` and `CFBundleSignature`, while `CodeInfoIdentifier`, `Entitlements` and
  `UIRequiredDeviceCapabilities` are absent. Left alone for now, because the app *is* listed and `uicache` now runs:
  if an icon appears and the app refuses to launch, those missing keys are the next suspect and this is the note
  that says so.

## Update 66 — Make It Say Why

App-side only: no emulator change, so this builds from cache.

**Added**
- **installd's own words, instead of its return code.** Three explanations for its refusal have now died on
  evidence — AppSync is baked in and named in its job (63), the dyld restriction marker that would drop that
  insertion isn't there (64), and the `.ipa` reaches the device intact. All that is left is `code -1`, which is
  `MobileInstallationInstall` saying no without saying why.
  installd isn't silent, though: it writes to its own stderr, and its launchd job sends that nowhere. That job is a
  plist the agent can read and write, so it is now pointed at a file before installd is asked for anything, and
  whatever it writes during a refusal is read back and put in the log beside the code. The job is backed up first,
  and if installd won't start with its log redirected the original is put straight back.
  This matters most on a device that is **not** jailbroken. There the hand-install fallback can place an app, list
  it, and still not get an icon drawn, because SpringBoard was never told — and `uicache`, which would tell it,
  comes from Cydia and so does not exist there. Making installd do the install is the only route on such a device,
  which makes knowing why it refuses the thing everything else waits on.
- **What iOS puts in an app's entry that ours doesn't.** The other half of "installs don't work": a hand-written
  entry gets the app listed (reading the cache back finds it) and still leaves the Home screen blank. Either
  SpringBoard isn't reading that file or it is reading it and rejecting what we wrote. The device already holds
  entries iOS wrote itself, so the install now compares the two and logs which keys are missing from ours. If a
  missing key is what SpringBoard is objecting to, that names it — and fixes the icon on a stock device without
  uicache at all.

## Update 65 — The Attachments It Threw Away

**Fixed**
- **The iOS 6 black screen: this host was throwing the games' framebuffer attachments away.** Update 64's forensics
  printed what was asked for beside what GL held, and on Minecraft it reads:

      asked: glFramebufferRenderbuffer(attach=0x8ce0 obj=1) on fb 1  [SKIPPED: this fb meant the drawable]
      asked: glFramebufferRenderbuffer(attach=0x8d00 obj=2) on fb 1  [SKIPPED: this fb meant the drawable]
      ... six of them, across two framebuffers ...
      GL holds: color0=NONE depth=NONE stencil=NONE

  Every attachment asked for, every one dropped, nothing attached to either framebuffer. Not the shim, not the
  dispatch table, not AppSync: the calls arrived here and this host discarded them.
  It discards them on purpose, when it decides a framebuffer "means the CA drawable" — a guess from a single
  signal, a colour renderbuffer that never passed through `glRenderbufferStorage`. The guess is often right. What
  made it fatal is that it was **unrecoverable**: the call was dropped and nothing remembered it had been made, so a
  framebuffer whose role was guessed wrong could never be put right again. Minecraft's colour renderbuffer doesn't
  look sized to this host, so every framebuffer it touched was emptied and every draw went nowhere — at full speed,
  with a perfectly healthy call stream, which is why this took so long to find.
  The skipped attachments are now kept per framebuffer and put back when the guess is withdrawn: when a framebuffer
  stops meaning the drawable, and from the incomplete-framebuffer check, where `MISSING_ATTACHMENT` on a framebuffer
  being drawn into is proof the guess was wrong — a real drawable presents frames rather than producing nothing.
  When the repair fires it says so, so a wrong guess is visible and fixed instead of silent and permanent.

**Changed**
- The `__RESTRICT` theory from update 64 is **also** ruled out: `installd: carries no dyld restriction marker`. The
  check did its job, changed nothing, and killed a third explanation cleanly. installd's refusal remains unexplained
  and now needs its actual error text rather than its return code.
- The log says when `uicache` isn't on the device (it comes with uikittools from Cydia), which is why a hand-installed
  app can be installed and listed and still not draw its icon until a restart. That is the remaining half of
  "installs don't work" on iOS 6.

## Update 64 — It Was Never AppSync

Update 63's two diagnostics both came back, and both overturned an assumption this project had been carrying.

**Fixed**
- **installd refuses apps because dyld is dropping AppSync, not because AppSync is missing.** 63 asked the device
  instead of assuming, and the answer was `libappsync.dylib present (134624 bytes), installd's job names it`. Both
  halves of the bake are correct; installd simply is not loading the library it is told to load.
  dyld drops every `DYLD_*` variable for a process it considers restricted, and an empty `__RESTRICT/__restrict`
  section in the executable is one of the things that makes it restricted — which is exactly what Apple put in
  installd. FirmwareKit already knows this and renames the marker, but preparation only calls that for iOS 8 and
  later, on the view that "older profiles are intact". On iOS 6 that does not hold.
  So the device's own installd is now checked, and if it carries the marker the same rename is applied in place
  through the agent: sixteen bytes, nothing moved, nothing resized, the original kept beside it as
  `installd.ltm-old`. installd is restarted and the install is tried through it once more before falling back to
  copying the app in by hand. No re-signing is needed because every prepared device boots with
  `cs_enforcement_disable=1`.
  If the marker turns out **not** to be there, nothing is changed and the log says so plainly — which rules the
  theory out rather than leaving it to be assumed for another four updates.
- The detection was checked against real 32-bit ARM Mach-O binaries (the guest helpers walk end to end) and against
  a synthetic installd carrying the marker: detected at the right offset, renamed by exactly sixteen bytes with the
  file's size unchanged, and re-read afterwards as already fixed so it is never done twice.

**Added**
- **Patch 0025: what the framebuffer was asked to hold, next to what it actually holds.** 63 established that every
  framebuffer call *does* reach the host on 6.1.3 — `glFramebufferTexture2D=yes`,
  `glFramebufferRenderbuffer=yes`, all of them — and that the framebuffer is still `MISSING_ATTACHMENT` when
  Minecraft draws into it. The guest is not losing the call to an unnamed dispatch slot, as updates 61 and 63 both
  supposed. The attachment is being asked for *here* and is attaching nothing, which makes it this host's bug.
  Several causes look identical from outside: an object name GL does not know, a renderbuffer with no storage, an
  attach aimed at a framebuffer that is not the bound one, and this host's own drawable aliasing, which
  deliberately skips the GL call when a framebuffer name means the CA drawable. So the last eight attachment
  changes are now kept unconditionally — with the framebuffer they were aimed at, and whether the aliasing skipped
  the call — and printed beside GL's own answer for colour, depth and stencil: the kind of object attached and its
  name, or `NONE`. One run separates every one of those cases.

## Update 63 — Which Side Is It On

**Added**
- **Patch 0024: the log now says whether the framebuffer attachment call ever reached the host.** Minecraft on 6.1.3
  draws correctly, at full speed, into a framebuffer with nothing attached to it — `MISSING_ATTACHMENT`, 1200 draws
  an interval, every one offscreen, a black screen with a perfectly healthy call stream behind it. Two updates have
  now been spent guessing which side of the bridge that gap is on.
  The guest-side diagnostic meant to answer it (patch 0022, from update 59) has **never once run**: it compiles into
  the GL front end, and this build installs that binary prebuilt from the Mac release rather than building it. So
  the one question that matters has never had evidence behind it, only inference — including mine, twice.
  This measures the same thing from the side this build does compile. Every GL call marks its wire id on the way
  into the host, and the incomplete-framebuffer report reads them back: it names the whole framebuffer family
  (`glGenFramebuffers`, `glBindFramebuffer`, `glFramebufferTexture2D`, `glFramebufferRenderbuffer`,
  `glRenderbufferStorage` and the rest) with yes or NO against each, and then says plainly whether an attachment
  call arrived and failed or never arrived at all.
  Those are different bugs. If it arrived, the fault is in this host's own framebuffer handling and is ours to fix
  directly. If it never arrived, its dispatch slot is one of the 605 the shim cannot name on iOS 6, and the fix is a
  per-firmware slot map — a much bigger job, and one worth knowing is necessary *before* starting it.

## Update 62 — Put That Back

**Fixed**
- **Update 61's GL front end is taken back out, and that is what was black-screening iOS 6.** 61 installed the front
  end from LightTouchMac v1.0-2026.11.16 into 6.x devices, on the theory that its decoder reads iOS 6's longer
  dispatch stubs. The device says otherwise: it named **311 of 914 slots where the old one named 309**. Two. The
  decoder that reads a MOVW-built offset followed by a register-offset load is in qemu-ios `db230fe8e8`'s source and
  is *not* in the binary that release ships, so swapping the file bought nothing.
  It was worse than nothing. OpenGLES lives in the dyld shared cache and preparation makes dyld prefer the copy on
  disk — but not for every process. One boot's log shows three processes running the old front end (name table
  `0xad3b3412`, 309 named) and three running the new one (`0xf31a2b68`, 311 named), against a host that speaks the
  first and warns that "the shim was built from another table": two sets of slot numbers resolved as though they
  were the same, which is a black screen waiting to happen, and on the non-jailbroken iOS 6 device it happened.
  Any device 61 changed has preparation's own front end put back automatically on its next boot, and the backup and
  the opt-out marker are cleared with it. Nothing is installed in its place.
  The genuine fix for iOS 6's dispatch table is the emulator move, because the decoder that matters is in the host.
- **The Legacy Store's dark mode is readable.** Two places set their text to black outside the pattern the rest of
  the conversion matched — the chart rows' app names among them — so on a dark page the thing you were trying to
  read was the one thing still black. Both are fixed, and the dimmer greys were raised: every text colour in dark
  now clears 4.5:1 against what it sits on, most of them comfortably.
- **An app's icon is taken from its biggest file, not its first.** The copy to `Icon.png` walked the names in
  `CFBundleIcons` in order and took the first that existed, and that list runs smallest first — so Minecraft PE's
  29-point icon became the Home screen icon and got scaled up to 57, which looks exactly like the bug it is. The
  largest declared file wins now, and on a Retina device the `@2x` name prefers the `@2x` files.

**Added**
- **`uicache` is run after a hand install where the device has it.** On iOS 6 an entry written into the installation
  cache by hand gets the app listed — reading the cache back finds it, and 61's log said so — and still leaves the
  Home screen with no icon, because SpringBoard builds its icon list from its own record rather than from that file.
  `uicache` is the jailbreak tool that rebuilds exactly that record. It only exists on a jailbroken device, so it is
  used where it is there and skipped quietly where it isn't. This is why an install could say it worked and the app
  never appear.
- **When installd turns an app down, the log now says whether AppSync is actually on the device** — whether
  `libappsync.dylib` is on the system volume and whether installd's job names it in `DYLD_INSERT_LIBRARIES`. Every
  refusal so far has been blamed on AppSync without anyone checking, and both halves are files the agent can read.
  If they are both right, AppSync is innocent and the next update can stop chasing it.

## Update 61 — Cydia Oh My Cydia

**Fixed**
- **The internet works properly.** Every prepared device is baked with a proxy auto-config that sends its web traffic
  to `PROXY 10.0.2.100:3128; DIRECT` — on the Mac that is a real helper process running beside the emulator, and this
  app, which runs the emulator as a library inside itself, has never had one. Nothing answered that address, so
  CFNetwork tried it first on *every single connection*, waited out the connect timeout, and only then fell back to
  going direct, with nothing remembered between attempts. That is the whole of "it says it's connected but everything
  times out": Cydia taking minutes to list a repository and then timing out on an install, the store spinning, a web
  page taking a minute. The traffic was never broken — it was queued behind a dead proxy. Light Touch now rewrites
  that PAC to go straight out, on every boot, on devices old and new. The original is kept, and Tweaks ▸ Put Back the
  Web Proxy restores it for anyone running a proxy of their own. (This does not give the device modern encryption: a
  site needing TLS 1.2 and a recent root still won't load. Cydia's repositories are plain HTTP and are fine.)
- **iOS 6 installs apps again, and stops boot-looping afterwards.** From iOS 4 up the installer took the app list
  away and let MobileInstallation rebuild it from the app folders as the Home screen restarted — the jailbreak-era
  "delete the plist" trick. The order was fatal: the list went, SpringBoard was restarted, and only *then* did the
  install wait half a minute to see whether a rebuild had happened. On iOS 6 it doesn't ("No rebuilt app list after
  30 seconds" in the log), so SpringBoard came up with no app list at all, fell over, was restarted by launchd, and
  fell over again. Putting the old list back thirty seconds later was far too late. The entry is now written before
  the restart and the list is never taken away, so there is no window in which the device has none. The icons were
  never the list's doing anyway — copying the app's icon to `Icon.png` and `Icon@2x.png`, the names every one of
  these iOS versions actually looks for, is what fixed those, and that runs either way.
- **Copying anything is several times faster** — songs, photos, an app bundle. The guest's agent sleeps a quarter of
  a second whenever it looks for work and finds none. Sending one 252 KiB chunk, waiting for its reply and only then
  sending the next meant its queue was empty every time it looked, so each chunk cost its own transfer *plus* most of
  that sleep: about a megabyte a second, whatever the link underneath could do. A few chunks are now kept queued
  ahead, so it never sleeps in the middle of a file. The log no longer carries a line per chunk either.
- An install that installd turns down no longer copies the whole `.ipa` in first on every later app that session —
  that upload was half the time a big install took, spent on a refusal that cannot change within a boot. The log also
  prints what installd actually said now, instead of guessing "no AppSync" at every kind of failure.
- **This phone's volume buttons are this phone's again.** Sending them to the device was novel and then just in the
  way: you couldn't turn the sound down while a device was open, and the device threw its own volume overlay up over
  whatever was running. It is now Settings ▸ Volume buttons, off by default.

**Changed**
- **The graphics front end inside iOS 6 devices is replaced with the one from LightTouchMac v1.0-2026.11.16**, and
  patch 0023 teaches this emulator to speak to it. The older one can't read iOS 6's longer dispatch stubs: of 6.1.3's
  914 entry points it named 309 and left 605 unknown, so calls as basic as the framebuffer and viewport ones went
  nowhere. That is why games drew into the wrong place or not at all — Need for Speed Shift in a small box in the
  corner, Shrek Kart and Monkey Ball sideways over garbage, FIFA and Goat Z falling over on launch, Minecraft black.
  The new one reads them all. It goes in automatically on 6.x and later; 1.x–5.x devices are untouched. The old file
  is kept, and Tweaks ▸ Put Back the Old GL restores it (and opts that device out) if anything draws worse.
- **Settings is readable.** Every switch used to carry a full paragraph under it — twenty-odd of them, so the page was
  a wall of grey text you had to read through to find the line you came for. Each row now shows its name and a few
  words; the full explanation is behind the ⓘ beside it. The ones most people never touch — the boot log, the debug
  port, the USB bridge, the translation cache — start collapsed under Advanced.
- **The Legacy Store has a dark mode**, on its own switch (the moon in its top bar), independent of this phone's
  appearance. Same bar glosses, borders and pinstripes, different material; the light side is unchanged to the hex
  digit.
- **The Setup Assistant is full screen under the iOS 6 interface.** It was always drawn as iOS 6's, but it arrived as
  a modern sheet — a rounded card stopping short of the top with the Home screen behind it — which was the one thing
  giving it away. The glass interface still gets a sheet.
- Settings ▸ Location now says what it can and can't do: only the iPhone 3GS has a GPS receiver the modem answers, so
  on every other board there is nothing for iOS to ask and Location Services finds nothing however it is set.
- **Updates are called by their names where the work happens.** The build reads this file's newest heading and puts
  it at the top of the run's summary in Actions, so a run says "Update 61 — Cydia Oh My Cydia" rather than only a
  number, and stamps it into the app so the first line of every log carries it too (`build 1.0-abc1234 (63), Update
  61 — Cydia Oh My Cydia`). A run started by hand, which has no commit to be named after, says so and names the
  branch. Name an update in its commit message and the Actions list reads as the changelog does.

## Update 60 — (not yet named)

**Changed**
- iOS 4 and up install apps the way the Mac app and iTunes do: through the device's own installer, installd. Every
  earlier fix wrote the app in by hand — its folders, its files, its entry in the app list (or the list rebuilt from
  disk) — and on iOS 4 and 5 the icon stayed blank through all of them, with the icon files present, readable and
  uncached and the app list written by iOS itself. Upstream's own documentation says it never does any of that: "User
  applications are installed after boot by native MobileInstallation", with AppSync baked into installd at
  preparation so unsigned apps are accepted — which every iOS 4-capable device here already has (its recipe's
  `appsync: true`); nothing had ever asked installd to do anything. Now the .ipa is copied in and a new guest helper,
  `lt-install`, calls `MobileInstallationInstall`, the call jailbreak-era `ipainstaller` made. installd unpacks,
  places and registers the app and tells SpringBoard, which draws the icon as it does any other app's — no respring.
  If installd won't take an app, the log says why (`lt-install: N`) and the install falls back to the old path, so
  nothing that installed before stops installing. iPhone OS 1 to 3 keep the old path, which always worked there.
  - `lt-install` is the first guest helper that dyld loads (it needs CoreFoundation and MobileInstallation). It is
    laid out by hand like the others, and its test plays dyld under the ARM emulator: binds its symbols from the
    opcodes the way dyld does, fakes the three libraries, and checks the call, its arguments and the result line.

**Merged**
- LightTouchMac as of today (upstream 668b1fe1, from 2f170060 of Nov 5): 247 files, mostly the Mac app and the iPhone
  5 (iOS 10.3.4, which this app doesn't offer: preparing one needs the Mac). On the phone it brings
  the iPhone 5's device art and FirmwareKit's newer preparation code; nothing in this app's own behaviour changes.
  Checked before shipping: no public API the app uses was removed or changed (two gained a defaulted parameter), the
  HostRuntime patch and the FirmwareKit iOS patch still apply, and every check passes on the merged tree.
- **The iOS emulator keeps its own pin** (`ios/qemu-ios.json`, still 1ad1c781). Upstream moved the Mac's emulator to
  db230fe8e8, and 9 of the 22 iOS emulator patches no longer apply there; following it would have broken the build.
  Moving it — which would also bring upstream's faster TCG engine work — is its own job: rebase those 9, then move
  the pin and the Mac files release together.
- The Prepare device workflow (the Mac preparer on a GitHub runner) builds its guest tools from the iOS emulator's pin
  too. Upstream's newer emulator speaks a different GL name table (0xf31a2b68 against this emulator's 0xad3b3412), so a
  device prepared with it would have carried a graphics library this app's emulator doesn't match. Not run since the
  merge: if `scripts/vendor` refuses the older pin, that workflow fails at its Vendor step and says so.
- The build's caches are now keyed on the nine dependencies the iOS build actually uses, not the Mac app's whole list,
  so a merge that only adds a Mac package (this one added TelemetryDeck) doesn't rebuild ANGLE and the emulator. The
  change of key itself costs one full rebuild, this once.

## Update 59 — (not yet named)

**Fixed**
- The blank white icon on iOS 4, with the guesswork finally cut out of it. Update 58's diagnostics ruled out every
  cause the last four updates aimed at: the bundle declares `Icon.png`, both `Icon.png` and `Icon@2x.png` are in
  the guest at full size, and the device has no SpringBoard icon cache that could have gone stale — and a
  period-correct build of the app drew the blank tile anyway. An icon that is present, readable and uncached and
  still doesn't draw is not an icon problem: it is an app iOS never properly registered, which is exactly what
  iOS 5 and 6 turned out to be doing. The hand-written app-list entry is enough to get a name onto the Home screen
  and not enough to get an icon drawn. So iOS 4 now registers the way 5 and 6 do: the app list is taken away and
  MobileInstallation rebuilds it from the apps on disk, in the shape iOS wants. If the rebuild doesn't come, the
  old list goes back with the entry written by hand, as before, so a device is never left without its apps.

**Added**
- Names the GL entry points the dispatch table loses on iOS 6 and 7, where OpenGLES gives the bridge no names to
  read and it has to recognise each call by decoding its code — 309 of 914 against all 905 on iOS 5, and every one
  it misses is a call it refuses. Each failure is now counted by reason and named, and the calls that build a
  render target are checked by name, since one of those missing is enough on its own to explain Minecraft's black
  screen (patch 0022).

## Update 58 — Family Fun

**Added**
- What's New: the changelog is in the app now, on the main menu, and it opens by itself once after an update, so
  a new build says what it changed instead of landing silently.

**Fixed**
- The blank white icon on iOS 4 and 5, and for a reason the last four updates all missed: it was never the icon
  cache. The apps that came through with real icons are old ones that ship `Icon.png`; the ones that stayed blank
  are modern builds whose icon is declared under `CFBundleIcons` (iOS 5 and up), named for an asset catalog, or
  kept only inside `Assets.car` — which no iOS this old can read at all. SpringBoard went looking for `Icon.png`,
  found nothing, and drew the blank tile. Every app now gets an icon under that classic name: the one the bundle
  declares if it is there as a file, else the largest icon-looking image left loose in the bundle, else the
  artwork the App Store wrapped the .ipa in. A bundle that already has `Icon.png` keeps its own.
- Importing a batch of photos or songs no longer sits on one item looking stuck. Each item was copying the
  importer tool into the device all over again and deleting it afterwards — an upload and two round trips per
  item, on top of the item itself. The tool goes over once per boot now, and the copy shows its percentage, so a
  slow item reads as busy rather than frozen.
- Location says something useful when it can't start. Inside LiveContainer, iOS grants location to LiveContainer
  itself, so a missing permission there came back as a flat "not allowed" that read like a refusal in this app's
  own settings. The log now names the app the permission actually belongs to, and tells a refusal apart from a
  LiveContainer build that has no location at all.

**Known, not fixed here**
- Minecraft draws nothing on iOS 6, and the log is now specific about why: it draws into a framebuffer with no
  attachment (`0x8CD7`), so every draw is thrown away and the screen stays black. The likely cause is the gap
  already on the list — on iOS 6 the GL bridge can name only 309 of 914 entry points, against all 905 on iOS 5,
  so the call that attaches the render target is probably one of the 605 it cannot name and drops. Naming
  iOS 6's table is its own piece of work, and it is next.

## Update 57 — (not yet named)

**Fixed**
- Two fingers now reach the emulated device, so pinch to zoom, rotate and two-finger scroll work. The app has
  always tracked a second finger and sent it; the emulator dropped everything but the first, and every gesture
  arrived in the guest as a one-finger drag (patch 0021).

**Added**
- The install log now says what icon the app's Info.plist declares, which of those files actually reached the
  guest, and which of SpringBoard's icon caches were really there to clear. The blank icon on iOS 4 and 5 has
  survived three fixes aimed at the cache; these three lines say whether the cache was ever the problem.

## Update 56 — (not yet named)

**Added**
- The log's first lines now name the build that wrote it (`build 1.0-<commit> (<run number>)`), stamped in by CI.
  Update 55's graphics fix was investigated as if it had never shipped, on the strength of a log that turned out to
  predate the install; a log can no longer be mistaken for one from a different build.

**Fixed**
- iOS 5: the white icon came back on the next install, after update 55's icon-cache fix had worked once. Two causes,
  both fixed here. SpringBoard keeps the same icon cache in memory that it keeps in those files, so deleting the
  files while it was running bought nothing — it wrote its copy straight back. The caches are now deleted with
  SpringBoard held down (`launchctl unload`, delete, `load`), so the Home screen that comes back has nothing cached
  and draws every icon from the app bundles. If it can't hold SpringBoard down it says so and clears them anyway,
  the way it used to.
- Reinstalling an app made a second copy of it instead of replacing it: the install looked for the app's existing
  container under a key (`Container`) that the lists iOS 5 and 6 write themselves don't always carry, so it minted
  a new container and left two bundles with the same bundle ID on disk. It now takes the container from the entry's
  `Path` as well, and a reinstall lands where the app already lives, documents and settings included.
  - A device that already has a duplicate from before this fix keeps it: the app list points at one of the two
    bundles and the other is invisible junk. Recreating that device is the clean way out.

## Update 55 — (not yet named)

**Fixed**
- iOS 4 and 5: installed apps still showed a blank white icon after update 54 (iOS 6, whose apps had never been
  drawn, came through with real icons — the tell). SpringBoard keeps the icons it has drawn in cache files, and on
  a Retina device (the iPhone 4) those are the @2x files; the install deleted only the non-Retina names, so an
  icon once drawn blank stayed blank through every reinstall. All the names go now. Reinstall an app (any app —
  the Home screen redraws every icon) to get the real icons back.
- A white box with a stuck badge from installs made before update 52 (the old "Waiting…" placeholder, tagged by
  bundle ID) is now taken down when that app is installed again.
- An icon drawn as a solid black box, and apps whose graphics came out black or wrong on iOS 5 and 6: those draw
  through four graphics calls (vertex array objects) the emulator refused — the log said "the guest will render
  wrong", and it did. The emulator carries them now (patch 0020).

## Update 54 — (not yet named)

**Fixed**
- iOS 5 and 6: an installed app came up with a blank white icon (iOS 5) or never reached the Home screen at all
  (iOS 6), even though it was on the device and in the Apps list. These versions don't accept an app-list entry
  this app writes, however exactly it is shaped — update 53's sequence numbers, placeholders and cache clearing
  made no difference. Now, on 5 and 6, the install deletes the app list instead and lets iOS rebuild it from the
  apps on disk as the Home screen restarts, so iOS writes every entry itself. The install then waits and checks
  the rebuilt list names the app (the log says how it went); if no list reappears within half a minute, the old
  one is put back with the entry added the old way, so the device is never left without its apps. Apps already
  installed on an iOS 5 or 6 device are picked up by the same rebuild on the next install.
- iPhone OS 2 to iOS 4 installs are unchanged.

## Update 53

**Tried** (kept, but didn't cure it — see update 54)
- iOS 6: apps never showed on the Home screen. This update bumped the app list's change counter the way iOS's
  installer does; iOS 6 still didn't show them.
- iOS 5: installed apps showed a blank white icon. This update skipped the "Waiting…" placeholder on iOS 4 and
  later and cleared the Home screen's icon caches before restarting it, as uicache does; the icons stayed blank.

**Fixed**
- Sound out of step with the screen: the player used to slow itself down (86–92% speed in the logs) whenever the
  emulator fell behind, so the sound drifted behind the picture. It now stays in sync, with a moment of silence when
  the emulator can't keep up. **Smooth sound** (Settings) brings the old behavior back.

## Update 52

**Faster**
- Device setup runs on JIT all the way through. Only the first emulator a launch started could use JIT (the
  debugger blesses fast code once, then leaves), so the keybag and first-start boots of a setup, and the device
  you started after it, ran on the interpreter: iOS 5 on the iPhone 4 spent most of an hour in "Starting iOS". Now
  the app has the debugger bless one buffer when it opens, and every boot of that launch uses it (patch 0019).
- No more 15-minute stall at "Booting the restore ramdisk": that boot was waiting on a debugger iOS had paused in
  the background.

**Fixed**
- iOS 4: an installed app's icon came up blank. The "Waiting…" placeholder is now taken down before the Home
  screen restarts, instead of after it.
- Cool down automatically made iOS 4 laggy: a phone running an emulator reports "serious" heat within seconds, so
  it ran at 30 frames a second the whole time. It now waits for "critical" and cools until the phone is back to fair.

## Revolutionary (update 51)

**Added**
- iOS 4 opens text fields with the on-screen keyboard again (see Fixed). A keyboard connected to the phone still
  becomes the device's own USB keyboard from its first key, and is unplugged when it disconnects.
- **Cool down automatically** (Settings, on by default): when the phone gets hot, the device's screen drops to 30
  frames a second until it cools, then goes back to 60, without a restart (patch 0018).
- iOS 5 is ready to try on the iPhone 4, iPhone 3GS, iPod touch 3G and 4G and the iPad (all marked experimental).

**Fixed**
- iOS 4: no on-screen keyboard. The device booted with a USB keyboard plugged in, and iOS 4 hides its own keyboard
  while one is connected. Saved states from before this update are skipped once (they include that keyboard).
- iOS 4: a flash of solid green as an app opened. An empty video buffer was shown before anything was in it
  (patch 0018).
- Screen recording crashed the app on Retina devices (iPhone 4): frames queued up faster than the encoder took them
  until iOS ran out of memory, and a failed encoder brought the app down. Now at most two frames wait, and a failure
  says so instead of crashing.
- A saved state from before a device had its NOR is thrown away instead of restoring a blank one.
- Preparation boots (the keybag and seal boots) show their console in Console › Device while they run, and the
  log keeps their last lines, so a setup that stalls on "Booting the restore ramdisk" can be diagnosed.

**Faster and cooler**
- The A4 devices' screen no longer allocates a whole frame (2.4 MB on Retina) every time it refreshes (patch 0018).

## Keybag fix 2 (update 50)

**Fixed**
- iPhone 3GS microphone: recording read silence, because the port the device records through answered every read
  with zeros. It now carries this phone's microphone (patch 0017).
- A device's save from before it had its NOR could put a blank NOR back (the iPhone 4 boot loop after Keybag fix).

## Keybag fix (update 49)

**Fixed**
- **iOS 4 boots on the iPhone 4.** The device's NOR, which holds the encryption keys iOS 4's data protection made
  when the device was prepared, was never given to the emulator; iOS 4 couldn't load its keybag ("FATAL KEYBAG
  ERROR") and rebooted forever. Every device with a NOR now gets its own writable copy, as the Mac app does.

**Removed**
- The Springboard home screen. The iOS 6 list is the default; a phone that was set to Springboard switches to it.

## Colors Everywhere fix (update 48)

**Fixed**
- A build error in the Springboard banner.

## Colors Everywhere (update 47)

**Added**
- Home screen choice (Settings › Home Screen): the original list drawn as iOS 6's grouped tables (pinstripes, ON/OFF
  switches, glossy bars), or the original glass look. The iOS 6 look comes in light and dark.
- Add Device as a Setup Assistant: slide to set up, choose a device, choose its software, name it, watch it being
  set up, "Welcome to your iPod touch". iOS 6 style or glass style, to match the home screen.
- Version badges in the version lists, with a red BETA n or gold GM tag on developer seeds.
- The Legacy Store's **Downloads** tab: what is downloading, waiting and done; downloads keep going after the store
  closes; apps can be downloaded with no device running and installed later; Install Again without downloading.
- Console: the device's serial console (with Settings › Boot › Kernel console) and Light Touch's log, live.
- GPS: the iPhone 3GS's location follows this phone (Settings › Location).
- Console button on the glass home screen; a forced-on microphone switch (in the … menu) for testing.

**Faster**
- App installs: the whole app goes over as one archive and unpacks in the device (`lt-unpack`). Angry Birds: about
  3 minutes before, 17 seconds after.
- The NAND read cache (patch 0015): the iPhone 4's boot was spending most of its time waiting on storage.
- ANGLE renders into an IOSurface (patch 0016): no `glReadPixels` per frame.

## Tilt and sleep, Prep fix, Hotfix

**Fixed**
- Tilt direction (roll), smoother tilt and compass; the sleep overlay no longer shows before a device has booted.
- On-device firmware preparation built again (a Swift compiler crash in the FirmwareKit patch).
- Sharp pixels in Seamless view, the 3D model's sleep animation being cut off.

## Everything Changes. Again.

**Added**
- 3D devices (View › 3D), the startup chime, Cool mode, sharp pixels.
- Tilt on every board (patch 0012).

**Faster and cooler**
- Jump-cache generations (patch 0013), memory handed back after preparation boots (patch 0014), a Metal presenter.

## Peeled off

**Added**
- Orientation: the picture inside the device's screen follows the front app (or how the device is held), touches
  turned to match; ANGLE packaged as a framework (patch 0011).

## Faster Than oranges

**Added**
- Graphics renderers: ANGLE (Metal, the default), iPhone GL, Classic (patches 0009, 0010); the microphone
  (patch 0007).

## Update 35, Update 34

**Fixed**
- Freezes under heavy storage writes (the VIC watch, patch 0008); preparation boots in-process (`OneShotRunner`).
- Music and photo import, the install path.

## Hello Again (update 33)

**Added**
- The app's icon and logo. Music import, photos and videos into the device, screen recording, tweaks (Apple's hidden
  switches), the install placeholder icon, the microphone.
- Newer devices prepared on the phone (iPhone 3GS, iPod touch 3G and 4G, iPhone 4, iPad).
- Settings: Wi-Fi, hardware keyboard keys, debug port.

## Update 32 and earlier (updates 13–32)

- **32**: installing apps without a jailbreak (`lt-mkdirs`, the guest agent), closing the app safely, graphics on an
  iOS host, texture fixes (patch 0005).
- **30–31**: the build checks (`precheck.py`, `check-all.sh`) that catch mistakes before CI does.
- **29**: original-iPhone firmware advice, shutting a device down, sound.
- **27–28**: what the device is told and reports (battery, charger, vibration, motion).
- **24–26**: carrier, calls and messages; the USB bridge; fixes for blank screens and phones that wedge after boot.
- **17–22**: the USB stack (AFC, lockdown, install proxy), the startup tone, diagnostics, boot fixes.
- **13–15**: Add Device (ready-made iPod touch, firmware from the catalog, your own IPSW), the app icon, preparation.
