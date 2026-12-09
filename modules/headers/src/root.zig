//! jxl-headers: codestream headers of JPEG XL — bit-exact ports of libjxl
//! `headers/` (`size.h/cc`, `image_metadata.h/cc`, `frame_header.h/cc`,
//! `toc.h/cc`, `color_encoding_internal.h/cc`, `icc_codec.h/cc`) plus the
//! container format (`container.h/cc`) and the Lehmer/permutation codec
//! (`coeff_order.h/cc` DecodePermutation/EncodePermutation,
//! `lehmer_code.h`) shared with the TOC and VarDCT.
//!
//! Depends only on `jxl-bits` (bit I/O, field coders), `jxl-entropy` (ANS
//! histograms for the permutation codec) and the brotli package (for
//! brob/obrn box payloads in `container.zig`) — no codec-, vardct-,
//! modular- or jpeg-layer knowledge. The VarDCT coefficient-order tables
//! stay in the codec's vardct layer and import the permutation codec from
//! here.

pub const fields_ext = @import("fields_ext.zig");
pub const size = @import("size.zig");
pub const color = @import("color.zig");
pub const metadata = @import("metadata.zig");
pub const frame = @import("frame.zig");
pub const toc = @import("toc.zig");
pub const container = @import("container.zig");
pub const icc = @import("icc.zig");
pub const enc_icc = @import("enc_icc.zig");
pub const permutation = @import("permutation.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("fields_ext.zig");
    _ = @import("size.zig");
    _ = @import("color.zig");
    _ = @import("metadata.zig");
    _ = @import("frame.zig");
    _ = @import("toc.zig");
    _ = @import("container.zig");
    _ = @import("icc.zig");
    _ = @import("enc_icc.zig");
    _ = @import("permutation.zig");
}

const std = @import("std");
