//! jxl-patches: reference patches of JPEG XL (spec §6.10.3) — bit-exact
//! ports of libjxl `patches.h/cc` (PatchDictionary, PatchDictionaryId,
//! PatchInfo/PatchPosition/PatchReferenceSize deserialization) and
//! `enc_patches.h/cc` (the encoder-side patch search: repeated-fragment
//! detection with the kMaxNumReferencePatches budget, reference frame
//! bookkeeping and position serialization).
//!
//! Depends on `jxl-bits`, `jxl-entropy`, `jxl-modular` (image/channel
//! types, FrameDim) and `jxl-headers` (metadata/frame headers) — no
//! knowledge of the codec-, vardct- or jpeg-layers. The blend math at
//! patch occurrences lives with the frame pipeline in the main package
//! (`codec/animation.zig`), like libjxl keeps decoding patches inside the
//! frame decoder.

pub const dictionary = @import("dictionary.zig");
pub const enc_patches = @import("enc_patches.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("dictionary.zig");
    _ = @import("enc_patches.zig");
}

const std = @import("std");
