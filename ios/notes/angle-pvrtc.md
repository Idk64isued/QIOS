# Native PVRTC on ANGLE: solved (10.4.1)

**Answer: ANGLE's ES 3.0 context takes PVRTC; its emulated ES 1.1 context does not.** Found by watching Purplish
-- same front end, same ANGLE on Metal -- render Wipeout 2 correctly with `[gles-pvrtc] ES3 host context has
GL_IMG_texture_compression_pvrtc: PVRTC stays compressed`. Our own check was also cached in one static for the
whole process, so the first context to ask answered for all of them. Both fixed in patch 0049. The rest of this
note is the investigation that got there, kept because the ruled-out list is still worth not repeating.

# What had been ruled out

Patch 0035 hands PVRTC to the host GL still compressed, which is 8x less texture memory and no decode. 0036 refuses
it on ANGLE, the default renderer, because Wipeout, Wipeout 2 and Bejeweled drew their whole artwork black while
text and uncompressed textures were perfect -- across 145 uploads, every one square and power of two, with not one
GL error raised. "Option 3" is making ANGLE take them. This note records what has been checked against ANGLE's own
source, so none of it is checked twice.

ANGLE's Metal backend was read at github.com/google/angle (tip, 2026-12-06), the same repository
`ios/scripts/build-angle-ios.sh` fetches. Paths below are in that tree.

## Ruled out: the `bytesPerRow` rule

Metal's `replaceRegion` requires `bytesPerRow == 0` for PVRTC, and a non-zero stride is an error Metal can swallow
in release builds -- which would fit the symptom exactly: no GL error, texture never filled, samples black.

**ANGLE already does this.** `src/libANGLE/renderer/metal/TextureMtl.mm`, in `UploadTextureContents`:

    if (mtlFormat.isPVRTC())
    {
        // Replace Region Validation: rowBytes must be 0
        bytesPerRow = 0;
    }

and the same in `InitializeCompressedTextureContents` (`mtl_utils.mm`). So this is not it.

## Ruled out: the staging-buffer path, which would corrupt a compressed upload

`UploadTextureContentsWithStagingBuffer` opens with `ASSERT(!textureAngleFormat.isBlock)` and never mentions PVRTC,
so a compressed texture taking that path would be silently wrong in a release build. It cannot be taken:
`PreferStagedTextureUploads` (`mtl_utils.mm:421-425`) returns false for any compressed or block format, and on iOS
textures are `MTLStorageModeShared`, so `isCPUAccessible()` is true (`mtl_resources.mm:585-594`) and the direct
`replaceRegion` path is used.

## Ruled out: non-square or non-power-of-two artwork

ANGLE does restrict PVRTC, and rejects it properly rather than silently: `validationES.cpp:1196-1209` and
`:8315-8322`, "PVRTC1 requires dimensions to be powers of two by design. Supported platforms (Apple silicon) accept
only square PVRTC1 textures" -- a `GL_INVALID_OPERATION`. Worth knowing, but 0036's 145 black uploads were all
square and power of two, so they passed this.

## Not ruled out

- **The block layout.** ANGLE's buffer path says "PVRTC1 blocks are stored in a reflected Morton order and need to
  be linearized for buffer uploads in Metal" and passes `MTLBlitOptionRowLinearPVRTC` (`TextureMtl.mm:2374-2435`).
  The `replaceRegion` path this takes does no such linearisation, and what layout `replaceRegion` expects for PVRTC
  is not documented. If it wants the twiddled order and gets row-linear `.pvr` data, the result is wrong -- though
  scrambled artwork, not uniform black, so this does not obviously fit either.
- **ANGLE's ES 1.1 emulation.** 0036's own guess. Our guests on these boards are mostly ES 1.1, which ANGLE
  emulates over its core; a compressed texture may not survive that path even when the upload itself is fine.
- Whether anything differs at the commit we actually pin (read tip, not the pin).

## The next step, and it is a measurement, not a patch

0036 had to name the renderer because the failure has no symptom. It does have one, with a readback: upload one
known PVRTC block to a scratch texture, draw it to an FBO, `glReadPixels` one pixel, compare against what
`ltm_pvrtc_decode` gives for the same bytes. Upstream has both halves of this already --
`tests/slice/ipod-pvrtc.c` (golden hashes) and `tests/slice/ipod-pvrtc-upload.c` ("the actual CGL path"). Run it
once per context at the first PVRTC upload and native PVRTC becomes self-detecting on every renderer, which also
removes 0036's hard-coded "ANGLE" string and the same unchecked risk on the iPhone's own GL.

That test is also what would tell us whether the block layout above is the answer: upload the same blocks
row-linear and twiddled and see which one reads back correctly.

## While it is unsolved

`IT_GLES_PVRTC_NATIVE` and `IT_GLES_PVRTC_16BIT` are both driven by one setting ("Smaller textures"), so on ANGLE
the native half is refused and only the lossy half applies: 2x saving, at 4 bits a channel. Patch 0048 makes that
quantisation the nearest value rather than the truncated one, which is as good as 16-bit gets. The hue shift that
remains is RGB565 itself -- six bits of green against five of red and blue -- and only full depth or dithering
removes it.
