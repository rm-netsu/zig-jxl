//! jxl-entropy: the ANS + prefix-coding stack (bit-exact port of the
//! libjxl entropy coder). Depends only on `jxl-bits` (bit I/O, field
//! coders, fast math) — no codec-level code.
//!
//!   ans_common.zig      - shared ANS parameters, alias tables, error sets
//!   dec_ans.zig         - ANS decoding
//!   dec_huffman.zig     - prefix-code decoding
//!   enc_ans.zig         - ANS encoding
//!   enc_huffman.zig     - prefix-code encoding
//!   enc_cluster.zig     - histogram clustering
//!   enc_context_map.zig - context map encoding
//!   enc_lz77.zig        - LZ77 params encoding
//!   rans.zig            - rANS primitives + hub re-export

const std = @import("std");

pub const ans_common = @import("ans_common.zig");
pub const dec_ans = @import("dec_ans.zig");
pub const dec_huffman = @import("dec_huffman.zig");
pub const enc_ans = @import("enc_ans.zig");
pub const enc_huffman = @import("enc_huffman.zig");
pub const enc_cluster = @import("enc_cluster.zig");
pub const enc_context_map = @import("enc_context_map.zig");
pub const enc_lz77 = @import("enc_lz77.zig");
pub const rans = @import("rans.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("ans_common.zig");
    _ = @import("dec_ans.zig");
    _ = @import("dec_huffman.zig");
    _ = @import("enc_ans.zig");
    _ = @import("enc_huffman.zig");
    _ = @import("enc_cluster.zig");
    _ = @import("enc_context_map.zig");
    _ = @import("enc_lz77.zig");
    _ = @import("rans.zig");
}
