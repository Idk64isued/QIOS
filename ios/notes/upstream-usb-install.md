# What upstream knows about installing over USB

Read out of the vendored `LightTouchMac/`, `LightTouchDevice/` and `LightTouchServices/` on 2026-12-01, because
every attempt at apps on iPhone OS 2 so far has been our own code against the kernel, and the source of the thing
we are porting had never been read for this.

The short version: **upstream never writes an app bundle into the filesystem.** It uploads the .ipa over AFC and
tells the device's own installd to install it. So it never meets AMFI, never re-signs anything, and the whole
code-signing problem this project has been fighting -- ad-hoc signatures, SHA-1 versus SHA-256, static versus
dyld-linked, `vm_fault_enter`'s page hashes -- is not on its path at all. If we install the same way, that problem
does not get solved, it stops existing.

## Where we already are

`ios/App/Sources/USB/` is ~2,000 lines written 2026-11-29 and **not called by anything**: a usbmux client
(`USBMuxClient.swift`), TCP over USB (`TCPUSB.swift`), lockdown (`Lockdown.swift`), AFC with `makeDir`/`upload`
(`AFC.swift`) and an `InstallProxyClient` that sends a real `Install` and reads status to `Complete`
(`InstallProxy.swift`). The only caller of anything in that folder is `Emulator.swift`, which uses `USBSession`
purely to hand QEMU a bridge address.

`GuestInstaller.swift`'s header still says the Mac app's route "needs a paired, SSL session this app can't open
yet". That sentence predates the stack above and is the reason the hand-written installer exists. It is now the
only thing standing in the way, because `Lockdown.swift` says:

> SSL/pairing is skipped: on jailbroken iOS 3.x/4.x these services often accept unencrypted connections [...] If
> the server refuses, we report the `EnableServiceSSL` flag and fall back.

## What upstream cannot teach us

**Pairing and SSL are not in upstream's source.** It calls `lockdownd_client_new_with_handshake` and
libimobiledevice does all of it; there is no pairing, HostID, SystemBUID or certificate code anywhere in
`LightTouchMac`, `LightTouchDevice` or `LightTouchServices` (checked by grep, including the C in
`LightTouchServices/Lockdown/`). If we want it, it comes from the libimobiledevice protocol, not from here.

Two things make that smaller than it sounds, neither of which upstream can rely on and both of which we can:

- The "Trust This Computer?" prompt arrived in **iOS 7**. On iPhone OS 2 through iOS 6 -- every version we care
  about -- pairing is a protocol exchange with no user consent in it. There is nothing to tap.
- We own the guest's filesystem as root through the agent. If lockdownd is awkward about the handshake, the pair
  record can be written into its lockdown directory directly, the same way `FirstGenMusic.swift` already writes
  `data_ark.plist` to change `DBVersion`.

## What upstream does teach us, and it is a lot

### iPhone OS 2.x, installation_proxy

- **An empty `ClientOptions`, never absent.** 2.x's installation_proxy *silently drops* an Install request that has
  no `ClientOptions` key, and no status ever arrives -- libimobiledevice omits the key for NULL options, which is
  how upstream found it. `instproxy_lookup_archives` is the same ("2.x drops a request without ClientOptions").
  This is a day of debugging that we now do not have to spend.
- Upstream sends **empty** options for Install. Our `InstallProxy.swift` sends
  `PackageType: Developer, SkipUninstall: true`. `PackageType: Developer` is libimobiledevice's flag for installing
  an unpacked app *directory* rather than an .ipa; it is not what upstream sends and it should be reviewed before we
  rely on it. Non-empty satisfies the rule above either way.
- **2.x has no Upgrade command.** Installing over an installed app answers `ApplicationAlreadyInstalled`, and by
  then installd has already consumed the upload. Upstream re-stages the .ipa and installs again `replacing` the old
  app. 3.x and later upgrade through Install itself.
- **Keeping an app's data across a reinstall on 2.x** is a three-step dance: `Archive` with
  `ArchiveType: DocumentsOnly` (which removes the app), then `Install`, then `Restore` (which consumes the
  archive). If the Install fails the archive stays, and the data comes back with the next install of that app that
  succeeds. Upstream surfaces that to the user in those words rather than losing it.

### Errors arrive only in the callback

With a status callback installed, instproxy reports errors **only** through the callback, and if installd resets
mid-install nothing arrives at all. Upstream's fix is an **idle watchdog** it owns, not a library wait:
`idevice_wait_for_command_to_complete` is unbounded. On timeout it deliberately leaks the client and device handles
rather than free them under libimobiledevice's still-live updater thread, and frees the client *before* releasing
the callback context, because the reverse order deallocates the context under a thread that may fire one more
callback. Our stack is hand-written and synchronous, so we inherit the lesson rather than the code: **a read loop
needs its own idle deadline, and a silent installd must end the wait.**

### Staging over AFC

- Destination is `PublicStaging/<name>`, relative to `/var/mobile/Media`; that device-relative path is what Install
  wants as `PackagePath`.
- Every parent directory is created with `afc_make_directory` before the file is opened -- failures ignored.
- 64 KiB chunks, and a short write is normal: the inner loop re-writes from the returned count.
- Uploads that must not be seen half-written go to `<remote>.upload-<session>-<uuid>` and are **renamed into place**
  on success; an interrupted upload removes the partial file. Worth copying for media, where a truncated library
  file is worse than no file.

### A real warning about old lockdownd

From `lockdown-tz.c`: `lockdownd_set_value` called in-process against **iOS 3.1.3's lockdownd corrupts the heap** --
the app died ~20 seconds later in unrelated Swift runtime code, reproducibly, three runs out of three -- while the
identical sequence in a child process runs clean. Upstream's answer is to run it as a separate short-lived process
so the blast radius ends at exit.

We cannot spawn a helper process inside our app, and our lockdown client is our own code rather than
libimobiledevice, so the bug may not be ours. But the cause is almost certainly something malformed coming *back*
from 3.1.3's lockdownd, which means **our own reply parser must bounds-check every length rather than trust it.**
That applies to `Lockdown.swift` and `TCPUSB.swift` today, before any of this is wired up.

### Not our bug: the iTunes-screen bootloop on iPod OS 2

Also from `lockdown-tz.c`, and it explains something already seen on this project:

> on iOS 2.x lockdownd enables [BrickState] at first boot, and activation clears it only on devices that report
> themselves as an iPhone. Until a paired host sets the time or `iTunesHasConnected`, SpringBoard stays on Connect
> to iTunes.

So an iPod touch on iPhone OS 2 sits on the iTunes screen because **activation alone never clears its brick flag**
-- only a host setting the clock (`TimeIntervalSince1970` through lockdown, which is what iTunes did on every
connect) or `iTunesHasConnected` does. `GuestAgent.swift` already knows about a brick flag in lockdownd's store;
this is the mechanism and the reason it is iPod-specific.

### Icons

Upstream reads and writes the Home screen through `com.apple.springboardservices`
(`sbservices_get_icon_state(client, &raw, "2")`, the "2" being the format version), not by editing
`IconState.plist`. Pages are arrays, an icon is a dict with a `displayIdentifier`, folders never appear on 3.1.3,
and the dock is page 0. Our blank-icon problem on iOS 4/5/6 comes from hand-registering an app installd never
really registered; going through installd *and* sbservices removes both halves of that.

### Cover art: upstream does solve it

Correction (a later, fuller read): `Packages/LightTouchCore/Sources/LightTouchCore/Features/FirstGenLibrary.swift` and
`PhotoDatabase.swift` write an ArtworkDB and three raw-pixel .ithmb thumbnails per cover on 1.x and 2.x. The first
pass looked only at `LightTouchServices/Engine/MediaSync.swift`. Ported in 10.3 as `FirstGenArtwork.swift`.

## If this gets built

Order that keeps each step falsifiable:

1. Harden the reply parsing in `Lockdown.swift` and `TCPUSB.swift`. Needed on every path, and the 3.1.3 warning
   above says why.
2. Drive the existing stack unencrypted against a jailbroken 3.x or 4.x device and prove usbmux, AFC and installd
   actually reach the guest. No crypto yet. If this fails, pairing was never the blocker.
3. Pairing + SSL on the lockdown socket, with the pair-record-by-agent trick as the fallback.
4. Install on iPhone OS 2 with empty-or-minimal `ClientOptions`, the re-stage-and-replace path for
   `ApplicationAlreadyInstalled`, and our own idle watchdog.

Keep the hand-written installer. It works on iPhone OS 3 through 6 and is the fallback when there is no USB bridge;
the USB route goes behind its own toggle with a disclaimer, the way every experiment here does.

## Correction: the conclusion first drawn here was wrong

This note first said Control 2 proved a dyld-linked binary is refused on iPhone OS 2, so stripping the signature
was "the gate". The fuller audit found that lt-notify and lt-install were never signed (build.py signed only
lt-locate) and use the 3.1 binding format, LC_DYLD_INFO_ONLY, which upstream says 2.x/3.0 dyld cannot read
(`FirmwareKit/SystemEdits/Activation.swift`, earlyARMProblem; `SystemEdits.swift`, the legacy-linked helpers). So
that comparison mixed three differences, and Control 3 could never run (nothing to strip).

What stands:
- AppSync is baked in on n72 (iPod touch 2G) from 2.1.1 and on n18/n88/k48 from 3.x (`LightTouchMac/Resources/
  firmware-catalog.json`); on 2.x through `appsync-launch` wrapping `mobile_installation_proxy`. Only m68/n45 lack it.
- On 3.1+, lt-install's format is one dyld reads, so installd is reachable now (Settings, Device installer on iOS 3).
- On 2.x, lt-install needs the classic layout: `__nl_symbol_ptr`, an indirect symbol table, real undefined symbols,
  no LC_DYLD_INFO_ONLY -- and to be launched under `appsync-launch`. That is the next build.py job if Control 2 shows
  dyld refusing the format.
- installd does not make a launch-time page-check failure go away; it installs, it does not re-sign. Keep `resign`.
- Pairing over USB needs SSLv3 on 1.x and TLS 1.0 without ECDHE below 10 (upstream's
  `build-support/patches/libimobiledevice-sslv3-ios1.patch`); iOS's own TLS will not do SSLv3.
