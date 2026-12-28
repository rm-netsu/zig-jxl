//! Lossless modular frame encoder.
//!
//! Pipeline (mirrors libjxl enc_frame + enc_modular for the lossless
//! modular path): headers -> channel planes -> global transforms
//! (palette/RCT/squeeze, the cjxl default heuristics) -> stream images
//! (global + AC groups + DC groups, with per-group local transforms) ->
//! trained tree -> tokens -> histograms -> sections -> TOC.

const std = @import("std");
const bit_io = @import("bits").bit_io;
const bits = @import("bits").bits;
const sys = @import("bits").sys;

const ans_common = @import("entropy").ans_common;
const enc_ans = @import("entropy").enc_ans;

const size_mod = @import("headers").size;
const color_mod = @import("headers").color;
const metadata_mod = @import("headers").metadata;
const frame_mod = @import("headers").frame;
const toc_mod = @import("headers").toc;
const container_mod = @import("headers").container;
const enc_icc = @import("headers").enc_icc;

const modular_common = @import("modular").common;
const options = @import("modular").options;
const image_mod = @import("modular").image;
const context_predict = @import("modular").context_predict;
const ma = @import("modular").ma;
const ma_encode = @import("modular").ma_encode;
const stream = @import("modular").stream;
const transforms = @import("modular").transforms;
const enc_transforms = @import("modular").enc_transforms;
const enc_patches = @import("patches").enc_patches;
const patches_mod = @import("patches").dictionary;
const fields_ext = @import("headers").fields_ext;
const lossy_mod = @import("../vardct/lossy.zig");

const memtrace = @import("memtrace.zig");

const pixel_mod = @import("pixel.zig");

const Allocator = std.mem.Allocator;
const BitWriter = bit_io.BitWriter;
const PixelBuffer = pixel_mod.PixelBuffer;
const FloatPixelBuffer = pixel_mod.FloatPixelBuffer;
const Image = image_mod.Image;
const Channel = image_mod.Channel;
const Token = ma_encode.Token;
const ImageMetadata = metadata_mod.ImageMetadata;
const FrameHeader = frame_mod.FrameHeader;
const float_convert = @import("bits").float_convert;

pub const EncodeError = error{
    UnsupportedBitDepth,
    UnsupportedDimensions,
    UnrepresentableFloat,
    FloatExponentOutOfRange,
    FloatLosesPrecision,
    InvalidEpfIters,
    InvalidNoiseParams,
} || Allocator.Error || anyerror;

/// The encoder input surface: integer samples (PNM-style, optional alpha),
/// float samples (PFM-style fp32/fp16, no alpha), or raw modular planes.
pub const InputImage = union(enum) {
    int: *const PixelBuffer,
    float: *const FloatPixelBuffer,
    /// Raw modular-domain planes (the patch reference image): signed
    /// integer samples (patch content is a difference image — negative
    /// wherever the fragment is darker than its background), no
    /// resampling, exactly one plane per channel (color first, then the
    /// extra channels, e.g. a zero alpha).
    planes: *const ModularPlanes,
};

/// Companion payload of `InputImage.planes`.
pub const ModularPlanes = struct {
    /// `n_color + n_ec` planes of `xsize * ysize` samples; may be
    /// negative.
    planes: []const []const i32,
    xsize: usize,
    ysize: usize,
    gray: bool,
    /// Number of extra channels (trailing planes); alpha, zero-filled by
    /// the patch path (the reference frame carries the codestream's
    /// channel count, like libjxl RoundtripPatchFrame's placeholder
    /// channels).
    num_extra: usize,
    bitdepth: u8,
};

pub const EncodeOptions = struct {
    /// 0: 128, 1: 256 (default), 2: 512, 3: 1024.
    group_size_shift: u32 = 1,
    /// cparams.responsive: enable the Squeeze transform (cjxl `-R 1`).
    responsive: bool = false,
    /// cparams.qprogressive_mode (cjxl `-p` for lossless input): a
    /// 2-pass progressive codestream — the responsive squeeze residuals
    /// are split across passes (pass 0 carries the shift-1 channels, the
    /// last pass the full-resolution channels). Forces `responsive`.
    progressive: bool = false,
    /// cparams.palette_colors: 0 disables palettes; negative selects image
    /// order instead of luma order (cjxl `--modular_palette_colors`).
    palette_colors: i32 = 1 << 10,
    /// cparams.channel_colors_pre_transform_percent (global pass).
    channel_colors_global_percent: f32 = 95.0,
    /// cparams.channel_colors_percent (per-group pass).
    channel_colors_group_percent: f32 = 80.0,
    /// cparams.colorspace: -1 auto (per-group RCT search), 0 none,
    /// 1..41 a fixed RCT type (cjxl `-C`).
    colorspace: i32 = -1,
    /// Raw ICC profile to embed (sets ColorEncoding.want_icc; the profile
    /// travels compressed in the codestream headers like libjxl's
    /// WriteICC). Borrowed; must outlive the `encode` call.
    icc: []const u8 = &.{},
    /// Override the codestream's ColorEncoding (the non-ICC fields:
    /// white point, primaries, transfer function, rendering intent —
    /// built by png.zig from a source PNG's sRGB/cICP/cHRM/gAMA chunks).
    /// Ignored when `icc` is set. Plain data, safe to keep in options.
    color_encoding: ?color_mod.ColorEncoding = null,
    /// cparams.resampling (cjxl `--resampling`): 1 (none), 2, 4 or 8. The
    /// input is box-downsampled (libjxl DownsampleColorChannels) and the
    /// frame header declares the matching upsampling; the decoder
    /// reconstructs with the NLEE filter.
    resampling: u32 = 1,
    /// cparams.ec_resampling; 0 follows `resampling` (the cjxl default).
    ec_resampling: u32 = 0,
    /// Encode float input as fp16 instead of fp32 (the values must be
    /// exactly representable in binary16).
    float16: bool = false,
    /// Encoder effort, cjxl `-e` (1..10; 7 is the default). Maps to
    /// libjxl SpeedTier = 10 - effort: 7 = kSquirrel (the default
    /// heuristics), 8 = kKitten, 9 = kTortoise, 10 = kGlacier — the slower
    /// tiers add cost-based palette reverts, wider property sets, more
    /// RCT candidates and the weighted-predictor mode search; 1..6 are the
    /// faster tiers (falcon/thunder/lightning use fixed trees, cheetah
    /// and faster skip the local transform search).
    effort: u32 = 7,
    /// Override the MA-tree training sampling fraction (0..1; null = the
    /// effort tier's libjxl `nb_repeats`: e5 0.25, e6 0.35, e7 0.5,
    /// e8 0.55, e9/e10 0.65, e4 0.15). 1.0 trains on every pixel (the
    /// historical behavior of this port — best ratio, slowest); lower
    /// values trade ratio for encode time and tree-training RAM. The
    /// per-channel floor 1024/(w*h) always applies.
    nb_repeats_override: ?f32 = null,
    /// cparams.patches (cjxl `--patches=0|1`, PatchOverride):
    /// `.default` enables the search at effort >= 7 (libjxl
    /// FindTextLikePatches: speed_tier <= kSquirrel unless forced),
    /// `.on` forces it at effort >= 5 (the modular call requires
    /// tier < kCheetah), `.off` disables it. Integer input only, at
    /// resampling 1 (libjxl enc_modular: bits_per_sample <= 16 and the
    /// search runs on the full-resolution color planes).
    patches: enc_patches.PatchOverride = .default,
    /// cparams.centerfirst (cjxl `--group_order=1`): write the TOC with
    /// the center-first section permutation so decoders can start at the
    /// image center.
    group_order: bool = false,
    /// Transfer the ownership of the integer input buffer's pixel data
    /// to the encoder: `encode` frees it (and empties the slice, so a
    /// later `deinit` is safe) as soon as the encoder owns its planar
    /// channels — the training/tokenization memory peak no longer carries
    /// ~2 bytes/sample of stale input. The default (false) keeps the
    /// buffer untouched for the caller.
    free_input_pixels: bool = false,
    /// cjxl `-d`: the Butteraugli distance of the lossy VarDCT path
    /// (`encodeLossy`); 0 (the default) keeps the lossless modular path.
    distance: f32 = 0,
    /// cjxl `--epf` for the lossy path (0..3; default 0 = off, libjxl's
    /// decoder-side loop filter is only *declared* by the encoder).
    epf_iters: u32 = 0,
    /// cjxl `--photon_noise_iso` for the lossy path: film-grain noise
    /// synthesis (0 = off).
    photon_noise_iso: f32 = 0,
    /// cjxl `--progressive_dc 1` for the lossy path: a kDCFrame carrying
    /// the quantized DC precedes the main frame. `progressive` (-p)
    /// implies it.
    progressive_dc: bool = false,
    /// cjxl `--progressive_ac` / `--qprogressive_ac` for the lossy path:
    /// multi-pass AC. `progressive` (-p) implies `.progressive` (the
    /// `progressive_passes_dc_vlf_lf_full_ac` mode).
    progressive_ac: lossy_mod.ProgressiveAc = .off,
    /// libjxl `ModularOptions::max_properties` (0 = off, the libjxl
    /// default at every reachable effort): the number of previous
    /// channels whose reference properties join the tree-training
    /// property list. Capped by the channel count at use, exactly like
    /// enc_modular.cc's `min(max_properties, num_extra_channels +
    /// (IsGray ? 0 : 2))`. The effort-11 attempts set 4; tree training
    /// and tokenization both already support reference properties.
    max_properties: u32 = 0,
    /// libjxl `ModularOptions::TreeMode::kNoWP`: train without the
    /// weighted predictor — the WP property and the Weighted leaf
    /// candidate are removed from the tree search and the weighted
    /// predictor-mode search is skipped (libjxl gates it on
    /// `PredictorHasWeighted(options.predictor)`; the NoWP mode removes
    /// Weighted from the candidate set, so the search can never apply).
    /// The stream WP headers stay at mode 0, like libjxl's.
    wp_tree_mode_no_wp: bool = false,
    /// libjxl `ModularOptions::predictor` for tree training: the
    /// candidate leaf-predictor set (`.zero` a single zero-leaf tree,
    /// `.best` {Weighted, Gradient}, `.weighted`/`.select`/`.gradient`
    /// single-set trees, `.variable` the full 14-predictor set).
    /// null keeps this port's Variable default. The tree token stream
    /// only ever writes decoder-side predictors, so any set is
    /// codestream-valid.
    predictor_override: ?options.Predictor = null,
    /// Full-fidelity `nb_repeats` override (libjxl `options.nb_repeats`):
    /// scales BOTH the tree-gather sampling fraction and the
    /// property-quantization sample fraction — unlike
    /// `nb_repeats_override`, which rescales the gather phase only.
    /// Used by the effort-11 attempts (0 makes training sample nothing,
    /// producing the single-leaf tree of libjxl's `LearnTree` no-sample
    /// path); null keeps the effort tier's value.
    nb_repeats_full: ?f32 = null,
};

/// libjxl SpeedTier (enum value = 10 - cjxl effort).
pub const SpeedTier = enum(u8) {
    glacier = 0,
    tortoise = 1,
    kitten = 2,
    squirrel = 3,
    wombat = 4,
    hare = 5,
    cheetah = 6,
    falcon = 7,
    thunder = 8,
    lightning = 9,
};

/// Everything the modular heuristics vary with the speed tier (libjxl
/// enc_modular.cc Init/PrepareStreamParams/ComputeTree + enc_ans.cc
/// HistogramParams::ForModular, the lossless modular subset).
const TierParams = struct {
    /// `nb_rcts_to_try` (the local RCT search; 0 at cheetah and faster,
    /// where the global YCoCg applies instead). Counts the no-op baseline.
    nb_rcts: usize,
    /// Number of entries of the libjxl non-responsive `prop_order` used
    /// for tree training (before the few-streams group-property drop).
    n_props: usize,
    /// ModularOptions::max_property_values.
    max_property_values: usize,
    /// ModularOptions::splitting_heuristics_node_threshold
    /// (libjxl: 75 + 14 * tier + 10 * decoding_speed_tier).
    node_threshold: f32,
    /// Real EstimateCost for the palette color-count heuristic
    /// (tier <= kSquirrel, i.e. efforts 7-10).
    real_palette_cost: bool,
    /// Cost-based palette reverts (`maybe_do_transform`,
    /// tier < kSquirrel, i.e. efforts 8-10).
    palette_reverts: bool,
    /// Local (per-group) palette pass (tier < kCheetah, i.e. efforts 5+).
    local_palettes: bool,
    /// Number of weighted-predictor modes searched per stream
    /// (tortoise/glacier 5, kitten 2, otherwise 1 = mode 0).
    wp_modes: usize,
    /// `ModularOptions::nb_repeats`: the fraction of pixels fed to MA
    /// tree training (libjxl GatherTreeData samples with xorshift128+
    /// `use_sample`; the per-tier multipliers of the 0.5 default: hare x0.5,
    /// wombat x0.7, squirrel x1.0, kitten x1.1, tortoise/glacier x1.3,
    /// default x0.3; the learned-tree threshold scales with the achieved
    /// fraction via `required_cost = fraction*0.9 + 0.1` in LearnTree).
    nb_repeats: f32,
    /// Fixed tree instead of a learned one (thunder = gradient-over-
    /// gradient-property, falcon = weighted-over-WP-property, lightning =
    /// a single gradient leaf; null at cheetah and slower).
    fixed_tree: ?enum { gradient_leaf, gradient_fixed, wp_fixed } = null,
    /// Drop the group-id property when there are few streams
    /// (tier > kTortoise, i.e. efforts 1-8).
    drop_group_prop_few_streams: bool,
    /// HistogramParams (HistogramParams::ForModular, lossless modular).
    histo: enc_ans.HistogramParams,
};

fn tierParams(effort: u32) TierParams {
    const tier: u8 = @intCast(10 - effort);
    const t: SpeedTier = @enumFromInt(tier);
    return switch (t) {
        .glacier, .tortoise => .{
            .nb_rcts = 19,
            .n_props = 16,
            .max_property_values = 256,
            .node_threshold = @floatFromInt(75 + 14 * @as(i32, tier)),
            .real_palette_cost = true,
            .palette_reverts = true,
            .local_palettes = true,
            .wp_modes = 5,
            .nb_repeats = 0.5 * 1.3,
            .fixed_tree = null,
            .drop_group_prop_few_streams = false,
            .histo = .{
                .clustering = .kBest,
                .uint_method = .kBest,
                .lz77_method = .kOptimal,
                .ans_histogram_strategy = .kPrecise,
            },
        },
        .kitten => .{
            .nb_rcts = 9,
            .n_props = 10,
            .max_property_values = 128,
            .node_threshold = 103,
            .real_palette_cost = true,
            .palette_reverts = true,
            .local_palettes = true,
            .wp_modes = 2,
            .nb_repeats = 0.5 * 1.1,
            .fixed_tree = null,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kBest,
                .uint_method = .kBest,
                .lz77_method = .kLZ77,
                .ans_histogram_strategy = .kPrecise,
            },
        },
        .squirrel => .{
            .nb_rcts = 7,
            .n_props = 7,
            // Deliberate deviation from libjxl's kSquirrel (96): the
            // tortoise/glacier property-value budget measures 0.24-0.33%
            // smaller output on the benchmark corpus for +2-5% encode
            // CPU (the split search evaluates more thresholds per
            // property; the fill volume itself is unchanged) —
            // docs/lossless-benchmarks.md, the effort-7 tier round.
            .max_property_values = 256,
            .node_threshold = 117,
            .real_palette_cost = true,
            .palette_reverts = false,
            .local_palettes = true,
            .wp_modes = 1,
            .nb_repeats = 0.5,
            .fixed_tree = null,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                // Deliberate deviation from libjxl's kSquirrel (kFast):
                // the kBest per-histogram hybrid-uint config search is
                // near-free (the choose-uint stage is <1% of the encode)
                // and measures 0.1-0.2% smaller output across the corpus.
                .uint_method = .kBest,
                .lz77_method = .kRLE,
                .ans_histogram_strategy = .kApproximate,
            },
        },
        // hare (e5) and wombat (e6): learned trees with narrower property
        // sets; the local RCT search still runs (4 / 5 candidates).
        .wombat => .{
            .nb_rcts = 5,
            .n_props = 5,
            .max_property_values = 64,
            .node_threshold = 131,
            .real_palette_cost = false,
            .palette_reverts = false,
            .local_palettes = true,
            .wp_modes = 1,
            .nb_repeats = 0.5 * 0.7,
            .fixed_tree = null,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                .uint_method = .kFast,
                .lz77_method = .kRLE,
                .ans_histogram_strategy = .kApproximate,
            },
        },
        .hare => .{
            .nb_rcts = 4,
            .n_props = 4,
            .max_property_values = 48,
            .node_threshold = 145,
            .real_palette_cost = false,
            .palette_reverts = false,
            .local_palettes = true,
            .wp_modes = 1,
            .nb_repeats = 0.5 * 0.5,
            .fixed_tree = null,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                .uint_method = .kFast,
                .lz77_method = .kRLE,
                .ans_histogram_strategy = .kApproximate,
            },
        },
        // cheetah (e4): learned tree over the default 8-property set; no
        // local transform search (the global YCoCg applies instead), no
        // local palettes, no LZ77 in the entropy streams.
        .cheetah => .{
            .nb_rcts = 0,
            .n_props = 8,
            .max_property_values = 32,
            .node_threshold = 159,
            .real_palette_cost = false,
            .palette_reverts = false,
            .local_palettes = false,
            .wp_modes = 1,
            .nb_repeats = 0.5 * 0.3,
            .fixed_tree = null,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                .uint_method = .kNone,
                .lz77_method = .kNone,
                .ans_histogram_strategy = .kApproximate,
            },
        },
        // falcon (e3): the fixed kWPFixedDC tree (weighted predictor over
        // the WP property); thunder (e2): the fixed kGradientFixedDC tree;
        // lightning (e1): a single gradient leaf.
        .falcon => .{
            .nb_rcts = 0,
            .n_props = 0,
            .max_property_values = 0,
            .node_threshold = 173,
            .real_palette_cost = false,
            .palette_reverts = false,
            .local_palettes = false,
            .wp_modes = 1,
            .nb_repeats = 0,
            .fixed_tree = .wp_fixed,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                .uint_method = .kNone,
                .lz77_method = .kNone,
                .ans_histogram_strategy = .kApproximate,
            },
        },
        .thunder => .{
            .nb_rcts = 0,
            .n_props = 0,
            .max_property_values = 0,
            .node_threshold = 187,
            .real_palette_cost = false,
            .palette_reverts = false,
            .local_palettes = false,
            .wp_modes = 1,
            .nb_repeats = 0,
            .fixed_tree = .gradient_fixed,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                .uint_method = .kNone,
                .lz77_method = .kNone,
                .ans_histogram_strategy = .kApproximate,
            },
        },
        .lightning => .{
            .nb_rcts = 0,
            .n_props = 0,
            .max_property_values = 0,
            .node_threshold = 201,
            .real_palette_cost = false,
            .palette_reverts = false,
            .local_palettes = false,
            .wp_modes = 1,
            .nb_repeats = 0,
            .fixed_tree = .gradient_leaf,
            .drop_group_prop_few_streams = true,
            .histo = .{
                .clustering = .kFast,
                .uint_method = .kNone,
                .lz77_method = .kNone,
                .ans_histogram_strategy = .kFast,
            },
        },
    };
}

const ANSToken = enc_ans.Token;

// ---------------------------------------------------------------------------
// Fixed trees (libjxl enc_encoding.cc MakeFixedTree, the kWPFixedDC /
// kGradientFixedDC trees of the fast speed tiers)
// ---------------------------------------------------------------------------

/// Cutoffs shared by the kWPFixedDC and kGradientFixedDC fixed trees.
const fixed_tree_cutoffs = [_]i32{
    -500, -392, -255, -191, -127, -95, -63, -47, -31, -23, -15,
    -11,  -7,   -4,   -3,   -1,   0,   1,   3,   5,   7,   11,
    15,   23,   31,   47,   63,   95,   127, 191, 255, 392, 500,
};

fn ceilLog2Nonzero(v: usize) usize {
    std.debug.assert(v != 0);
    const l = std.math.log2_int(usize, v);
    return l + @as(usize, @intFromBool(@popCount(v) != 1));
}

/// Port of `MakeFixedTree` (libjxl enc_encoding.cc): a balanced binary tree
/// over `cutoffs` on `property` with `pred` leaves. The height is reduced for
/// small images (min_gap) and the cutoffs scaled by the bit depth above 11
/// bits (shift up to 4), exactly as libjxl builds the fixed DC trees.
fn makeFixedTree(
    allocator: Allocator,
    property: i32,
    cutoffs: []const i32,
    pred: options.Predictor,
    num_pixels: usize,
    bitdepth: u32,
) !ma.Tree {
    const log_px = ceilLog2Nonzero(num_pixels);
    var min_gap: usize = 0;
    if (log_px < 14) min_gap = 8 * (14 - log_px);
    const shift: u5 = if (bitdepth > 11) @intCast(@min(4, bitdepth - 11)) else 0;
    const mul: i64 = @as(i64, 1) << shift;

    var tree = ma.Tree.empty;
    errdefer tree.deinit(allocator);
    const NodeInfo = struct { begin: usize, end: usize, pos: usize };
    var queue: std.ArrayList(NodeInfo) = .empty;
    defer queue.deinit(allocator);

    try tree.append(allocator, ma.PropertyDecisionNode.leaf(pred, 0, 1));
    try queue.append(allocator, .{ .begin = 0, .end = cutoffs.len, .pos = 0 });

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const info = queue.items[head];
        if (info.begin + min_gap >= info.end) continue;
        const split = (info.begin + info.end) / 2;
        const cutoff: i32 = @intCast(cutoffs[split] * mul);
        tree.items[info.pos] = ma.PropertyDecisionNode.split(property, cutoff, @intCast(tree.items.len), null);
        // lchild takes the values above the cutoff, rchild the rest —
        // matching the child order of libjxl's Split (rchild = lchild + 1).
        try queue.append(allocator, .{ .begin = split + 1, .end = info.end, .pos = tree.items.len });
        try tree.append(allocator, ma.PropertyDecisionNode.leaf(pred, 0, 1));
        try queue.append(allocator, .{ .begin = info.begin, .end = split, .pos = tree.items.len });
        try tree.append(allocator, ma.PropertyDecisionNode.leaf(pred, 0, 1));
    }
    return tree;
}

// The MA-encoder Token and the entropy-library Token are the same
// 8-byte {context, value} struct; assert the layouts so the in-place view
// below can never drift.
comptime {
    std.debug.assert(@sizeOf(Token) == @sizeOf(ANSToken));
    std.debug.assert(@alignOf(Token) == @alignOf(ANSToken));
    std.debug.assert(@offsetOf(Token, "context") == @offsetOf(ANSToken, "context"));
    std.debug.assert(@offsetOf(Token, "value") == @offsetOf(ANSToken, "value"));
}

/// Views a per-stream `Token` list as the entropy-library token type
/// without copying — the token stream for a large image is the single
/// biggest live allocation of the encode (one 8-byte token per residual;
/// a 100MP RGB photo carries ~300M of them), and the previous/// token-by-token conversion held a full duplicate in RAM while also
/// memcpying it (both pure waste: the bitstream is identical).
fn ansTokenView(list: *std.ArrayList(Token)) *std.ArrayList(ANSToken) {
    return @alignCast(@ptrCast(list));
}

/// One non-global modular stream: the stream image (channel rect copies)
/// plus its local transforms, its weighted-predictor header (the WP-mode
/// search result at slower efforts) and the TOC section it is written to.
const StreamData = struct {
    image: Image,
    stream_id: usize,
    /// TOC section index this stream's bytes go to.
    section_index: usize,
    /// Transform list serialized into this stream's GroupHeader.
    transform_list: std.ArrayList(transforms.Transform) = .empty,
    /// Weighted-predictor header serialized into this stream's
    /// GroupHeader and used to tokenize it.
    wp_header: context_predict.weighted.Header = context_predict.weighted.Header.defaults,
    allocator: Allocator,

    fn init(allocator: Allocator, image: Image, stream_id: usize, section_index: usize) StreamData {
        return .{ .image = image, .stream_id = stream_id, .section_index = section_index, .allocator = allocator };
    }

    fn deinit(self: *StreamData) void {
        self.image.deinit();
        for (self.transform_list.items) |*t| t.deinit();
        self.transform_list.deinit(self.allocator);
    }
};

/// Encoder state for one frame.
const FrameEncoder = struct {
    allocator: Allocator,
    input: InputImage,
    opts: EncodeOptions,
    metadata: ImageMetadata,
    frame: FrameHeader,
    fd: stream.FrameDim,
    /// Channel planes in modular order: color first, then extra channels.
    full_image: Image = undefined,
    /// Global-stream transform list (applied to `full_image`).
    global_transforms: std.ArrayList(transforms.Transform) = .empty,
    /// Non-global streams (AC groups, DC groups) with their local transforms.
    group_streams: std.ArrayList(StreamData) = .empty,
    tokens: std.ArrayList(std.ArrayList(Token)) = .empty,
    /// Per-stream max channel widths (LZ77 distance multipliers).
    image_widths: std.ArrayList(usize) = .empty,
    num_streams: usize = 0,
    tree: ma.Tree = .empty,
    tree_tokens: std.ArrayList(Token) = .empty,
    /// Weighted-predictor header of the global stream (the WP-mode search
    /// result when the global stream gets the local pass — single-group
    /// frames — otherwise the default mode 0).
    global_wp_header: context_predict.weighted.Header = context_predict.weighted.Header.defaults,
    modular_options: options.ModularOptions = .{},
    /// Speed-tier parameters for `opts.effort` (computed once in init).
    tier: TierParams = undefined,
    /// Lossy VarDCT companions: force xyb_encoded metadata (the patch
    /// reference frame of a lossy codestream) and custom DequantDC values
    /// (the frame's DC quants, written instead of the all_default bit).
    force_xyb_metadata: bool = false,
    custom_dequant_dc: ?[3]f32 = null,

    fn init(allocator: Allocator, input: InputImage, opts: EncodeOptions) FrameEncoder {
        var fe = FrameEncoder{
            .allocator = allocator,
            .input = input,
            .opts = opts,
            .metadata = ImageMetadata.init(allocator),
            .frame = FrameHeader.init(allocator),
            .fd = undefined,
        };
        fe.tier = tierParams(opts.effort);
        fe.full_image = Image.create(allocator);
        return fe;
    }

    /// True for float-sample input.
    fn isFloat(self: *const FrameEncoder) bool {
        return self.input == .float;
    }

    /// The float format of float input: (bits, exp_bits).
    fn floatBits(self: *const FrameEncoder) struct { bits: u6, exp: u6 } {
        if (self.opts.float16) return .{ .bits = 16, .exp = 5 };
        return .{ .bits = 32, .exp = 8 };
    }

    /// Input dimensions.
    fn inXsize(self: *const FrameEncoder) usize {
        return switch (self.input) {
            .int => |pb| pb.xsize,
            .float => |fb| fb.xsize,
            .planes => |mp| mp.xsize,
        };
    }

    fn inYsize(self: *const FrameEncoder) usize {
        return switch (self.input) {
            .int => |pb| pb.ysize,
            .float => |fb| fb.ysize,
            .planes => |mp| mp.ysize,
        };
    }

    fn inGray(self: *const FrameEncoder) bool {
        return switch (self.input) {
            .int => |pb| pb.layout == .gray,
            .float => |fb| fb.layout == .gray,
            .planes => |mp| mp.gray,
        };
    }

    fn deinit(self: *FrameEncoder) void {
        self.metadata.deinit();
        self.frame.deinit();
        self.full_image.deinit();
        for (self.global_transforms.items) |*t| t.deinit();
        self.global_transforms.deinit(self.allocator);
        for (self.group_streams.items) |*gs| gs.deinit();
        self.group_streams.deinit(self.allocator);
        for (self.tokens.items) |*list| {
            list.deinit(self.allocator);
        }
        self.tokens.deinit(self.allocator);
        self.image_widths.deinit(self.allocator);
        self.tree.deinit(self.allocator);
        self.tree_tokens.deinit(self.allocator);
    }

    fn buildMetadata(self: *FrameEncoder) !void {
        const m = &self.metadata;
        m.xyb_encoded = self.force_xyb_metadata;
        switch (self.input) {
            .int => |pb| {
                m.bit_depth.bits_per_sample = pb.bitdepth;
                m.modular_16_bit_buffer_sufficient = pb.bitdepth <= 16;
            },
            .planes => |mp| {
                m.bit_depth.bits_per_sample = mp.bitdepth;
                m.modular_16_bit_buffer_sufficient = mp.bitdepth <= 16;
            },
            .float => {
                const fb = self.floatBits();
                m.bit_depth.floating_point_sample = true;
                m.bit_depth.bits_per_sample = fb.bits;
                m.bit_depth.exponent_bits_per_sample = fb.exp;
                // fp16 patterns fit a 16-bit buffer; fp32 patterns need 32.
                m.modular_16_bit_buffer_sufficient = fb.bits <= 16;
            },
        }
        if (self.opts.icc.len > 0) {
            // libjxl SetICCRaw: only the flag and the color space are
            // serialized in the bundle; the profile bytes go to the
            // codestream-level ICC stream.
            m.color_encoding = color_mod.ColorEncoding.wantIcc(self.inGray());
            try m.icc.appendSlice(self.allocator, self.opts.icc);
        } else if (self.opts.color_encoding) |*ce| {
            // Lossless color-metadata fidelity (PNG sRGB/cICP/cHRM/gAMA
            // declarations): carry the fields verbatim.
            m.color_encoding = ce.*;
        } else {
            m.color_encoding = if (self.inGray())
                color_mod.ColorEncoding.graySrgb()
            else
                color_mod.ColorEncoding.srgb();
        }
        if (self.input == .int and self.input.int.has_alpha) {
            const pb = self.input.int;
            var eci = metadata_mod.ExtraChannelInfo{};
            eci.all_default = false;
            eci.type = .alpha;
            eci.bit_depth.bits_per_sample = pb.bitdepth;
            try m.extra_channel_info.append(self.allocator, eci);
        }
        if (self.input == .planes and self.input.planes.num_extra > 0) {
            const mp = self.input.planes;
            var eci = metadata_mod.ExtraChannelInfo{};
            eci.all_default = false;
            eci.type = .alpha;
            eci.bit_depth.bits_per_sample = mp.bitdepth;
            for (0..mp.num_extra) |_| {
                try m.extra_channel_info.append(self.allocator, eci);
            }
        }
    }

    fn buildFrameHeader(self: *FrameEncoder) !void {
        const fh = &self.frame;
        fh.encoding = .modular;
        fh.color_transform = .none;
        fh.group_size_shift = self.opts.group_size_shift;
        fh.is_last = true;
        fh.loop_filter = .{ .gab = false, .epf_iters = 0 };
        fh.passes = .{};
        if (self.opts.progressive) {
            // cjxl -p (lossless): qprogressive_mode — the
            // `progressive_passes_dc_quant_ac_full_ac` mode, a 2-pass
            // layout with (downsample, last_pass) = (2, 0)
            // (libjxl enc_progressive_split.h InitPasses).
            fh.passes.num_passes = 2;
            fh.passes.num_downsample = 1;
            fh.passes.shift = .{ 1, 0, 0, 0 };
            fh.passes.downsample = .{ 2, 1, 1, 1 };
            fh.passes.last_pass = .{ 0, 0, 0, 0 };
        }
        const n_extra = self.metadata.extra_channel_info.items.len;
        try fh.extra_channel_blending_info.resize(self.allocator, n_extra);
        try fh.extra_channel_upsampling.resize(self.allocator, n_extra);
        @memset(fh.extra_channel_blending_info.items, .{});
        // cjxl default: ec_resampling follows resampling.
        const ec_resampling = if (self.opts.ec_resampling != 0) self.opts.ec_resampling else self.opts.resampling;
        @memset(fh.extra_channel_upsampling.items, ec_resampling);
        fh.upsampling = self.opts.resampling;
    }

    /// Channel values are raw samples; channels are full-frame planes.
    /// With `resampling` (or a distinct ec_resampling) the input planes are
    /// first converted to floats and box-downsampled exactly like libjxl's
    /// DownsampleColorChannels (DoDownsampleImage: f32 sum / count), then
    /// quantized back to integer samples with `v * maxval + 0.5` (for
    /// integer input) or converted to the custom-float bit pattern (for
    /// float input, enc_modular float_to_int).
    fn buildChannels(self: *FrameEncoder) !void {
        const n_color: usize = if (self.inGray()) 1 else 3;
        const has_alpha = (self.input == .int and self.input.int.has_alpha) or
            (self.input == .planes and self.input.planes.num_extra > 0);
        const n_total = n_color + @intFromBool(has_alpha);
        // (Cleanup on error is handled by FrameEncoder.deinit, which always
        // frees whatever channels were appended so far.)

        const resampling = self.opts.resampling;
        const ec_resampling = if (self.opts.ec_resampling != 0) self.opts.ec_resampling else resampling;

        // Full-resolution sample getters.
        const GetSample = struct {
            fe: *FrameEncoder,
            /// Value in the nominal [0, 1] domain for integer input, raw
            /// float for float input.
            fn atFloat(gs: @This(), x: usize, y: usize, c: usize) f32 {
                switch (gs.fe.input) {
                    .int => |pb| {
                        const factor: f32 = @floatCast(1.0 / @as(f64, @floatFromInt((@as(u64, 1) << @intCast(pb.bitdepth)) - 1)));
                        return @as(f32, @floatFromInt(pb.at(x, y, c))) * factor;
                    },
                    .planes => |mp| {
                        const factor: f32 = @floatCast(1.0 / @as(f64, @floatFromInt((@as(u64, 1) << @intCast(mp.bitdepth)) - 1)));
                        return @as(f32, @floatFromInt(mp.planes[c][y * mp.xsize + x])) * factor;
                    },
                    .float => |fb| return fb.at(x, y, c),
                }
            }
            fn atInt(gs: @This(), x: usize, y: usize, c: usize) modular_common.pixel_type {
                return switch (gs.fe.input) {
                    .int => |pb| pb.at(x, y, c),
                    .planes => |mp| mp.planes[c][y * mp.xsize + x],
                    // atInt is only called for non-float input.
                    .float => unreachable,
                };
            }
        };
        const getter = GetSample{ .fe = self };

        const in_w = self.inXsize();
        const in_h = self.inYsize();

        var c: usize = 0;
        while (c < n_total) : (c += 1) {
            const factor: u32 = if (c < n_color) resampling else ec_resampling;
            const ch_w = std.math.divCeil(usize, in_w, factor) catch 1;
            const ch_h = std.math.divCeil(usize, in_h, factor) catch 1;
            const ch = try Channel.create(self.allocator, ch_w, ch_h, 0, 0);
            try self.full_image.channels.append(self.allocator, ch);
            const dst = self.full_image.channels.items[c];

            const sample_bits: u6 = switch (self.input) {
                .int => |pb| @intCast(pb.bitdepth),
                .planes => |mp| @intCast(mp.bitdepth),
                .float => self.floatBits().bits,
            };
            const exp_bits: u6 = switch (self.input) {
                .int => 0,
                .planes => 0,
                .float => self.floatBits().exp,
            };
            const is_fp = self.isFloat();
            const maxval_f64: f64 = @floatFromInt((@as(u64, 1) << @intCast(sample_bits)) - 1);

            for (0..ch_h) |y| {
                const dst_row = dst.row(y);
                if (factor == 1 and !is_fp) {
                    // Fast path (the common lossless PNG case): straight
                    // deinterleave with hoisted row slices — the generic
                    // path re-derived bounds-checked accessors per pixel.
                    switch (self.input) {
                        .int => |pb| {
                            const nch = pb.numChannels();
                            const src_row = pb.data[(y * in_w) * nch ..][0 .. ch_w * nch];
                            for (0..ch_w) |x| {
                                dst_row[x] = src_row[x * nch + c];
                            }
                        },
                        .planes => |mp| {
                            const src_row = mp.planes[c][y * in_w ..][0..ch_w];
                            for (0..ch_w) |x| {
                                dst_row[x] = src_row[x];
                            }
                        },
                        .float => unreachable,
                    }
                    continue;
                }
                for (0..ch_w) |x| {
                    if (factor == 1) {
                        // No downsampling: integer input keeps its exact
                        // samples; float input converts to the bit pattern.
                        dst_row[x] = if (is_fp)
                            try float_convert.floatToInt(getter.atFloat(x, y, c), sample_bits, exp_bits)
                        else
                            getter.atInt(x, y, c);
                        continue;
                    }
                    // Box average over the factor x factor input block
                    // (f32 accumulation like DoDownsampleImage).
                    var sum: f32 = 0;
                    var cnt: u32 = 0;
                    var iy: usize = 0;
                    while (iy < factor) : (iy += 1) {
                        const yy = y * factor + iy;
                        if (yy >= in_h) break;
                        var ix: usize = 0;
                        while (ix < factor) : (ix += 1) {
                            const xx = x * factor + ix;
                            if (xx >= in_w) break;
                            sum = sum + getter.atFloat(xx, yy, c);
                            cnt += 1;
                        }
                    }
                    const avg = sum / @as(f32, @floatFromInt(cnt));
                    dst.row(y)[x] = if (is_fp)
                        try float_convert.floatToInt(avg, sample_bits, exp_bits)
                    else
                        float_convert.floatToIntQuantize(avg, maxval_f64, sample_bits);
                }
            }
        }
    }

    // -----------------------------------------------------------------------
    // Global transforms (libjxl ComputeEncodingData, lossless squirrel path)
    // -----------------------------------------------------------------------

    /// First non-meta channel bigger than the group size.
    fn firstBigChannel(self: *const FrameEncoder) usize {
        var c: usize = self.full_image.nb_meta_channels;
        while (c < self.full_image.channels.items.len) : (c += 1) {
            const fc = &self.full_image.channels.items[c];
            if (fc.w > self.fd.group_dim or fc.h > self.fd.group_dim) break;
        }
        return c;
    }

    /// The bit depth the transform heuristics operate on (libjxl
    /// `gi.bitdepth`: the float width for float input).
    fn transformBitDepth(self: *const FrameEncoder) u32 {
        return switch (self.input) {
            .int => |pb| pb.bitdepth,
            .planes => |mp| mp.bitdepth,
            .float => self.floatBits().bits,
        };
    }

    /// RCT headroom guard. Integer input follows the level-5 semantics the
    /// port always used (`bitdepth + 1 < 16`); float input follows libjxl's
    /// level-10 cap (`max_bitdepth + 1 < 32`): fp16 allows transforms,
    /// fp32 (bit patterns spanning the full range) does not.
    fn rctAllowed(self: *const FrameEncoder) bool {
        if (self.isFloat()) {
            return self.transformBitDepth() + 1 < 32;
        }
        return self.transformBitDepth() + 1 < 16;
    }

    fn squeezeAllowed(self: *const FrameEncoder) bool {
        if (self.isFloat()) {
            return self.transformBitDepth() + 2 < 32;
        }
        return self.transformBitDepth() + 2 < 16;
    }

    fn applyGlobalTransforms(self: *FrameEncoder) !void {
        const ctx = enc_transforms.TransformContext{ .bit_depth = self.transformBitDepth() };
        // Global palettes (skipped for responsive lossless, as libjxl does:
        // `!(responsive && lossless)`). Lightning (effort 1) only runs the
        // pre-transform pass for >8-bit images (libjxl
        // `speed_tier <= kThunder || bits_per_sample > 8`).
        const tier = self.tier;
        const pretransform_ok = (self.opts.effort >= 2) or self.transformBitDepth() > 8;
        if (!self.opts.responsive and
            (self.opts.palette_colors != 0 or self.opts.channel_colors_global_percent > 0) and
            pretransform_ok)
        {
            try enc_transforms.tryPalettes(
                self.allocator,
                &self.full_image,
                .{
                    .palette_colors = self.opts.palette_colors,
                    .channel_colors_percent = self.opts.channel_colors_global_percent,
                    .reverts = tier.palette_reverts,
                    .real_cost = tier.real_palette_cost,
                },
                ctx,
                &self.global_transforms,
            );
        }

        // Global RCT (only when there are three color channels and spare
        // bit headroom). libjxl: a fixed colorspace always gets its RCT;
        // the auto colorspace (YCoCg) applies when the local RCT search
        // does not run — responsive frames (the search is disabled there)
        // and the faster tiers (cheetah and up, `speed_tier > kHare`).
        const n_nonmeta = self.full_image.channels.items.len - self.full_image.nb_meta_channels;
        if (n_nonmeta >= 3 and self.rctAllowed()) {
            const ycocg = self.opts.responsive or self.opts.effort <= 4;
            if (self.opts.colorspace < 0 and ycocg) {
                // libjxl: with Squeeze, RCT selection is bugged; YCoCg works.
                var t = transforms.Transform.init(self.allocator);
                defer t.deinit();
                t.id = .rct;
                t.begin_c = @intCast(self.full_image.nb_meta_channels);
                t.rct_type = 6;
                _ = try enc_transforms.doTransform(self.allocator, &self.full_image, &t, ctx, &self.global_transforms);
            } else if (self.opts.colorspace > 0) {
                var t = transforms.Transform.init(self.allocator);
                defer t.deinit();
                t.id = .rct;
                t.begin_c = @intCast(self.full_image.nb_meta_channels);
                t.rct_type = @intCast(self.opts.colorspace);
                _ = try enc_transforms.doTransform(self.allocator, &self.full_image, &t, ctx, &self.global_transforms);
            }
        }

        // Global squeeze (responsive).
        if (self.opts.responsive and self.full_image.channels.items.len > 0 and self.squeezeAllowed()) {
            // Check the default squeeze script against the shift cap.
            var scratch = transforms.Transform.init(self.allocator);
            defer scratch.deinit();
            try transforms.defaultSqueezeParametersInto(&self.full_image, &scratch.squeezes);
            var t = transforms.Transform.init(self.allocator);
            defer t.deinit();
            t.id = .squeeze;
            if (scratch.squeezes.items.len > 0) {
                var truncated = try enc_transforms.truncateDefaultSqueeze(
                    self.allocator,
                    scratch.squeezes.items,
                    self.opts.group_size_shift,
                );
                defer truncated.deinit(self.allocator);
                if (truncated.items.len != scratch.squeezes.items.len) {
                    try t.squeezes.appendSlice(self.allocator, truncated.items);
                }
            }
            _ = try enc_transforms.doTransform(self.allocator, &self.full_image, &t, ctx, &self.global_transforms);
        }
    }

    /// The per-stream local transform pass (libjxl PrepareStreamParams):
    /// local palettes at the group percentage, the local RCT search and the
    /// weighted-predictor mode search; returns this stream's WP header.
    fn applyLocalTransforms(self: *FrameEncoder, image: *Image, transform_list: *std.ArrayList(transforms.Transform)) !context_predict.weighted.Header {
        const ctx = enc_transforms.TransformContext{ .bit_depth = self.transformBitDepth() };
        const tier = self.tier;
        if (!self.opts.responsive and
            (self.opts.palette_colors != 0 or self.opts.channel_colors_group_percent > 0) and
            tier.local_palettes)
        {
            try enc_transforms.tryPalettes(
                self.allocator,
                image,
                .{
                    .palette_colors = self.opts.palette_colors,
                    .channel_colors_percent = self.opts.channel_colors_group_percent,
                    .reverts = tier.palette_reverts,
                    .real_cost = tier.real_palette_cost,
                },
                ctx,
                transform_list,
            );
        }
        // Lossless, no fixed colorspace, not responsive: search RCTs.
        // The RCT headroom guard mirrors libjxl's "force no group RCTs if
        // we don't have a spare bit" (max_bitdepth + 1 > level cap forces
        // colorspace = 0): fp32 patterns get no local RCT search, fp16 does.
        if (!self.opts.responsive and self.opts.colorspace < 0 and self.rctAllowed()) {
            try enc_transforms.tryLocalRct(self.allocator, image, tier.nb_rcts, transform_list);
        }
        // Weighted-predictor mode search (libjxl: kTortoise/kGlacier try 5
        // modes, kKitten 2, the rest keeps mode 0). Gated exactly like
        // libjxl's `PredictorHasWeighted(options.predictor) && tree mode
        // != kNoWP` — the NoWP mode removes Weighted from the candidate
        // set, so there is nothing for a searched mode to change.
        if (tier.wp_modes > 1 and predictorHasWeighted(self.predictorSet()) and !self.opts.wp_tree_mode_no_wp) {
            return try enc_transforms.searchWpMode(self.allocator, image, tier.wp_modes);
        }
        return context_predict.weighted.Header.defaults;
    }

    // -----------------------------------------------------------------------
    // Stream splitting (libjxl AddModularGroupImage / PrepareStreamParams)
    // -----------------------------------------------------------------------

    /// Channel-rect copies for one group stream, mirroring the decoder's
    /// selection: channels from the first big one on whose min-shift is in
    /// [min_shift, max_shift], rect shifted and clamped per channel.
    fn buildGroupImage(
        self: *FrameEncoder,
        rect: stream.Rect,
        min_shift: i32,
        max_shift: i32,
    ) !?Image {
        const beginc = self.firstBigChannel();
        var gi = Image.create(self.allocator);
        errdefer gi.deinit();
        for (beginc..self.full_image.channels.items.len) |ci| {
            const fc = &self.full_image.channels.items[ci];
            const shift = @min(fc.hshift, fc.vshift);
            if (shift > max_shift) continue;
            if (shift < min_shift) continue;
            const hshift: usize = if (fc.hshift > 0) @intCast(fc.hshift) else 0;
            const vshift: usize = if (fc.vshift > 0) @intCast(fc.vshift) else 0;
            const r = (stream.Rect{
                .x0 = rect.x0 >> @intCast(hshift),
                .y0 = rect.y0 >> @intCast(vshift),
                .xsize = rect.xsize >> @intCast(hshift),
                .ysize = rect.ysize >> @intCast(vshift),
            }).intersect(fc.w, fc.h);
            if (r.xsize == 0 or r.ysize == 0) continue;
            var gc = try Channel.create(self.allocator, r.xsize, r.ysize, fc.hshift, fc.vshift);
            for (0..r.ysize) |y| {
                @memcpy(gc.row(y), fc.row(r.y0 + y)[r.x0 .. r.x0 + r.xsize]);
            }
            try gi.channels.append(self.allocator, gc);
        }
        if (gi.channels.items.len == 0) {
            gi.deinit();
            return null;
        }
        return gi;
    }

    /// Releases the pixel data of the channels fully covered by group
    /// streams (multi-group, non-responsive frames): the global stream
    /// tokenizes only the channels before the first big one, and every
    /// group stream works on its own rect copy, so the full-image planes
    /// are dead weight from buildStreams on. Geometry (w/h/shifts) is kept
    /// for the later size decisions — libjxl similarly drops group-covered
    /// data from the global image. Responsive/progressive frames keep the
    /// planes (their squeeze ladder re-uses channel geometry).
    fn freeGroupCoveredChannels(self: *FrameEncoder) void {
        const beginc = self.firstBigChannel();
        var c = beginc;
        while (c < self.full_image.channels.items.len) : (c += 1) {
            const ch = &self.full_image.channels.items[c];
            if (ch.w > self.fd.group_dim or ch.h > self.fd.group_dim) {
                ch.plane.deinit();
            }
        }
    }

    /// Drops the plane data of every channel of `image` (geometry kept):
    /// once the stream's tokens exist, the bitstream needs nothing more
    /// from the pixels. Called per stream right after its tokenization
    /// on non-responsive frames, capping the pixel+token coexistence at
    /// one stream's planes instead of the sum over all streams.
    fn freeStreamPlanes(image: *Image) void {
        for (image.channels.items) |*ch| {
            ch.plane.deinit();
        }
    }

    fn buildStreams(self: *FrameEncoder) !void {
        const fd = &self.fd;
        const group_dim = fd.group_dim;
        const num_passes: usize = if (self.opts.progressive) 2 else 1;
        self.num_streams = stream.ModularStreamId.num(fd, num_passes);

        try self.tokens.resize(self.allocator, self.num_streams);
        for (self.tokens.items) |*list| list.* = .empty;

        const all_in_global = self.fd.xsize <= group_dim and self.fd.ysize <= group_dim;
        if (all_in_global) {
            // Single group: everything decodes in the global stream, which
            // then also gets the local transform pass (libjxl pushes a
            // Global stream param when there is exactly one group).
            // Multi-pass frames still emit the per-pass AC group sections
            // (empty) in the TOC.
            self.global_wp_header = try self.applyLocalTransforms(&self.full_image, &self.global_transforms);
            return;
        }

        // AC groups: one section per (pass, group), each carrying the
        // channels whose min-shift falls inside the pass bracket
        // (libjxl enc_modular.cc per-pass AddModularGroupImage).
        //
        // The per-group work (a rect copy out of the read-only full image
        // plus the group's own local-transform search) is independent of
        // every other group, so multi-group frames run it on lanes
        // (min(4, cpus) workers over an atomic job index) and append the
        // results in the original order — the produced StreamData set is
        // identical to the sequential form, so the codestream is unchanged
        // and only wall time differs. `--timing` keeps the sequential form
        // so the per-stage profile stays additive.
        const total_group_jobs = num_passes * fd.num_groups + fd.num_dc_groups;
        if (!timingOn() and total_group_jobs >= 4) {
            const Job = struct {
                const Desc = struct {
                    min_shift: i32,
                    max_shift: i32,
                    rect: stream.Rect,
                    stream_id: usize,
                    sec_index: usize,
                };
                enc: *FrameEncoder,
                descs: []Desc,
                results: []?StreamData,
                next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
                failed: ?anyerror = null,
                fn run(job: *@This()) void {
                    while (true) {
                        const i = job.next.fetchAdd(1, .monotonic);
                        if (i >= job.descs.len) return;
                        const d = job.descs[i];
                        const gi = job.enc.buildGroupImage(d.rect, d.min_shift, d.max_shift) catch |err| {
                            if (job.failed == null) job.failed = err;
                            continue;
                        };
                        if (gi == null) {
                            job.results[i] = null;
                            continue;
                        }
                        var sd = StreamData.init(job.enc.allocator, gi.?, d.stream_id, d.sec_index);
                        sd.wp_header = job.enc.applyLocalTransforms(&sd.image, &sd.transform_list) catch |err| {
                            if (job.failed == null) job.failed = err;
                            sd.deinit();
                            continue;
                        };
                        job.results[i] = sd;
                    }
                }
            };
            const descs = self.allocator.alloc(Job.Desc, total_group_jobs) catch |err| return err;
            defer self.allocator.free(descs);
            const results = self.allocator.alloc(?StreamData, total_group_jobs) catch |err| {
                self.allocator.free(descs);
                return err;
            };
            defer self.allocator.free(results);
            @memset(results, null);
            {
                var ji: usize = 0;
                for (0..num_passes) |pass| {
                    var min_shift: i32 = 0;
                    var max_shift: i32 = 0;
                    self.frame.passes.getDownsamplingBracket(pass, &min_shift, &max_shift);
                    for (0..fd.num_groups) |g| {
                        descs[ji] = .{
                            .min_shift = min_shift,
                            .max_shift = max_shift,
                            .rect = fd.modularGroupRect(g),
                            .stream_id = stream.ModularStreamId.modularAC(g, pass).id(fd),
                            .sec_index = toc_mod.acGroupIndex(pass, g, fd.num_groups, fd.num_dc_groups),
                        };
                        ji += 1;
                    }
                }
                for (0..fd.num_dc_groups) |g| {
                    descs[ji] = .{
                        .min_shift = 3,
                        .max_shift = 1000,
                        .rect = fd.modularDcGroupRect(g),
                        .stream_id = stream.ModularStreamId.modularDC(g).id(fd),
                        .sec_index = 1 + g,
                    };
                    ji += 1;
                }
            }
            var job = Job{ .enc = self, .descs = descs, .results = results };
            const n_lanes = @min(@min(4, total_group_jobs), std.Thread.getCpuCount() catch 1);
            if (n_lanes > 1) {
                var threads: [3]std.Thread = undefined;
                var spawned: usize = 0;
                for (1..n_lanes) |_| {
                    threads[spawned] = std.Thread.spawn(.{}, Job.run, .{&job}) catch continue;
                    spawned += 1;
                }
                Job.run(&job);
                for (threads[0..spawned]) |t| t.join();
            } else {
                Job.run(&job);
            }
            if (job.failed) |err| return err;
            for (results) |maybe_sd| {
                if (maybe_sd) |sd| try self.group_streams.append(self.allocator, sd);
            }
            return;
        }
        for (0..num_passes) |pass| {
            var min_shift: i32 = 0;
            var max_shift: i32 = 0;
            self.frame.passes.getDownsamplingBracket(pass, &min_shift, &max_shift);
            for (0..fd.num_groups) |g| {
                const stream_id = stream.ModularStreamId.modularAC(g, pass).id(fd);
                const sec_index = toc_mod.acGroupIndex(pass, g, fd.num_groups, fd.num_dc_groups);
                const rect = fd.modularGroupRect(g);
                const maybe_gi = try self.buildGroupImage(rect, min_shift, max_shift);
                const gi = maybe_gi orelse continue;
                var sd = StreamData.init(self.allocator, gi, stream_id, sec_index);
                errdefer sd.deinit();
                sd.wp_header = try self.applyLocalTransforms(&sd.image, &sd.transform_list);
                try self.group_streams.append(self.allocator, sd);
            }
        }
        // DC groups: shift bracket [3, infinity). Empty for images that
        // fit in one DC group (2048px) — the shift>=3 channels are then all
        // smaller than a group and decoded in the global stream.
        for (0..fd.num_dc_groups) |g| {
            const stream_id = stream.ModularStreamId.modularDC(g).id(fd);
            const sec_index = 1 + g;
            const rect = fd.modularDcGroupRect(g);
            const maybe_gi = try self.buildGroupImage(rect, 3, 1000);
            const gi = maybe_gi orelse continue;
            var sd = StreamData.init(self.allocator, gi, stream_id, sec_index);
            errdefer sd.deinit();
            sd.wp_header = try self.applyLocalTransforms(&sd.image, &sd.transform_list);
            try self.group_streams.append(self.allocator, sd);
        }
    }

    /// Tree-training predictor set. libjxl's ladder (enc_modular.cc) uses
    /// Zero for squeeze residuals, Variable only at glacier (effort 10)
    /// and Best {Gradient, Weighted} at efforts 4-9; this port trains
    /// every frame — responsive included — with the full Variable set
    /// (all 14 decoder-side predictors as leaf candidates), which measures
    /// smaller everywhere it was tried: −2.0% to −7.1% vs Best on flat/mixed
    /// art at effort 7 and −0.2% to −0.6% vs Zero on squeezed frames. The
    /// extra candidates cost a few tree bits and training time, never
    /// correctness (the tree token stream codes spec predictor enums, so
    /// the candidate set is purely an encoder-side search decision).
    /// `predictor_override` (the effort-11 attempt knob) replaces the set.
    fn predictorSet(self: *const FrameEncoder) options.Predictor {
        return self.opts.predictor_override orelse .variable;
    }

    fn trainAndTokenize(self: *FrameEncoder) !void {
        const tier = self.tier;
        self.modular_options.max_chan_size = self.fd.group_dim;
        self.modular_options.predictor = self.predictorSet();
        self.modular_options.wp_tree_mode = if (self.opts.wp_tree_mode_no_wp) .no_wp else .default;
        // Tier sampling (libjxl `nb_repeats` ladder): GatherTreeData
        // samples this fraction of pixels; CollectPixelSamples (property
        // quantization) uses the same field x0.1 inside trainTree. The
        // EncodeOptions override scales only the gather phase, so
        // `--nb-repeats 1` reproduces the pre-sampling full-training
        // behavior bit-exactly. `nb_repeats_full` (the effort-11 attempt
        // knob) is libjxl's options.nb_repeats verbatim: it rescales both
        // fractions, with 0 producing the single-leaf no-sample tree.
        self.modular_options.nb_repeats = self.opts.nb_repeats_full orelse tier.nb_repeats;
        self.modular_options.nb_repeats_gather = self.opts.nb_repeats_override orelse self.opts.nb_repeats_full;
        if (sys.instrumentation) {
            stream.timing = timing;
            enc_ans.timing = timing;
        }
        {
            const t = stageStart();
            defer stageEnd("tokenize:tree_tokens", t);
            // Tree: fixed trees for the fast tiers (libjxl ComputeTree's
            // `speed_tier >= kFalcon` branch), the learned tree otherwise.
            if (tier.fixed_tree) |kind| {
            // Total pixels over the tree-relevant streams (libjxl counts the
            // channels up to the first one bigger than the group size).
            const bitdepth = self.transformBitDepth();
            var total_pixels: usize = self.treeTotalPixels(&self.full_image);
            for (self.group_streams.items) |*gs| {
                total_pixels += self.treeTotalPixels(&gs.image);
            }
            switch (kind) {
                .gradient_leaf => {
                    try self.tree.append(self.allocator, ma.PropertyDecisionNode.leaf(.gradient, 0, 1));
                },
                .gradient_fixed => {
                    self.tree = try makeFixedTree(self.allocator, @intCast(context_predict.kGradientProp), &fixed_tree_cutoffs, .gradient, total_pixels, bitdepth);
                },
                .wp_fixed => {
                    self.tree = try makeFixedTree(self.allocator, @intCast(context_predict.kWPProp), &fixed_tree_cutoffs, .weighted, total_pixels, bitdepth);
                },
            }
        } else {
            // libjxl non-responsive `prop_order` sliced per speed tier, with
            // the group-id property dropped for few-stream frames at tiers
            // above kTortoise.
            const prop_order = [_]u32{ 0, 1, 15, 9, 10, 11, 12, 13, 14, 2, 3, 4, 5, 6, 7, 8 };
            const n = tier.n_props;
            // + 4 * max_properties reference properties can follow the
            // prop_order slice (see below), so the buffer carries the
            // worst case.
            var props_buf: [prop_order.len + 4 * 4]u32 = undefined;
            @memcpy(props_buf[0..n], prop_order[0..n]);
            var n_props = n;
            if (self.num_streams < 30 and tier.drop_group_prop_few_streams) {
                // Drop property 1 (group id).
                std.mem.copyForwards(u32, props_buf[1 .. n - 1], props_buf[2..n]);
                n_props = n - 1;
            }
            // Previous-channel reference properties (libjxl enc_modular.cc:
            // `max_properties` capped by the channel count —
            // `min(max_properties, num_extra_channels + (IsGray ? 0 : 2))`).
            // Tiers above kTortoise take each previous channel's gradient
            // (property kNumNonrefProperties + i*4 + 3); kTortoise/kGlacier
            // take all four properties of every previous channel. Tree
            // training and tokenization both already handle reference
            // properties (the decoder-side property list does too); the
            // knob was simply unreachable from the encoder before the
            // effort-11 attempts.
            const n_extra = self.metadata.extra_channel_info.items.len;
            const ref_cap: u32 = @intCast(n_extra + @as(usize, if (self.inGray()) 0 else 2));
            const max_ref = @min(self.opts.max_properties, ref_cap);
            if (max_ref > 0) {
                if (self.opts.effort >= 9) {
                    for (0..4 * @as(usize, max_ref)) |i| {
                        props_buf[n_props] = @intCast(context_predict.kNumNonrefProperties + i);
                        n_props += 1;
                    }
                } else {
                    for (0..max_ref) |i| {
                        props_buf[n_props] = @intCast(context_predict.kNumNonrefProperties + i * 4 + 3);
                        n_props += 1;
                    }
                }
            }
            self.modular_options.max_properties = max_ref;
            self.modular_options.splitting_heuristics_properties = props_buf[0..n_props];
            self.modular_options.max_property_values = tier.max_property_values;
            self.modular_options.splitting_heuristics_node_threshold = tier.node_threshold;

            var train_streams: std.ArrayList(stream.TrainStream) = .empty;
            defer train_streams.deinit(self.allocator);
            try train_streams.append(self.allocator, .{
                .image = &self.full_image,
                .group_id = 0,
                .wp_header = &self.global_wp_header,
            });
            for (self.group_streams.items) |*gs| {
                try train_streams.append(self.allocator, .{
                    .image = &gs.image,
                    .group_id = gs.stream_id,
                    .wp_header = &gs.wp_header,
                });
            }

            self.tree = try stream.trainTree(self.allocator, train_streams.items, &self.modular_options);
        }
        }
        var decoded_tree = ma.Tree.empty;
        {
            const t = stageStart();
            defer stageEnd("tokenize:tokenize_tree", t);
            try stream.tokenizeTree(self.allocator, self.tree.items, &self.tree_tokens, &decoded_tree);
        }
        self.tree.deinit(self.allocator);
        self.tree = decoded_tree;

        // Tokenize every stream with the decoder-side tree and the stream's
        // own weighted-predictor header (the WP-mode search result).
        //
        // The streams tokenize independently — each writes its own token
        // list, and the tree / images / WP headers are read-only — so the
        // group streams run on lanes (min(4, cpus) workers over an atomic
        // job index) with an unchanged per-stream token sequence: the
        // output stays bit-identical by construction. `--timing` keeps the
        // sequential form so the profile stays additive. Each stream's
        // planes are dropped right after its tokenization (non-responsive
        // frames) so the pixels of the later streams never coexist with
        // the tokens of the earlier ones.
        {
            const t = stageStart();
            defer stageEnd("tokenize:streams", t);
            try stream.encodeStreamTokens(self.allocator, &self.full_image, 0, self.fd.group_dim, self.tree.items, &self.global_wp_header, &self.tokens.items[0]);
            if (!self.opts.responsive) freeStreamPlanes(&self.full_image);
            peakRssReport("tokenize:global_stream");
            if (timingOn() or self.group_streams.items.len < 2) {
                for (self.group_streams.items) |*gs| {
                    try stream.encodeStreamTokens(self.allocator, &gs.image, gs.stream_id, self.fd.group_dim, self.tree.items, &gs.wp_header, &self.tokens.items[gs.stream_id]);
                    if (!self.opts.responsive) freeStreamPlanes(&gs.image);
                }
            } else {
                const n_lanes = @min(@min(4, self.group_streams.items.len), std.Thread.getCpuCount() catch 1);
                if (n_lanes <= 1) {
                    for (self.group_streams.items) |*gs| {
                        try stream.encodeStreamTokens(self.allocator, &gs.image, gs.stream_id, self.fd.group_dim, self.tree.items, &gs.wp_header, &self.tokens.items[gs.stream_id]);
                        if (!self.opts.responsive) freeStreamPlanes(&gs.image);
                    }
                } else {
                    const TokenizeJob = struct {
                        enc: *FrameEncoder,
                        next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
                        failed: ?anyerror = null,
                        fn run(job: *@This()) void {
                            while (true) {
                                const i = job.next.fetchAdd(1, .monotonic);
                                if (i >= job.enc.group_streams.items.len) return;
                                const gs = &job.enc.group_streams.items[i];
                                stream.encodeStreamTokens(job.enc.allocator, &gs.image, gs.stream_id, job.enc.fd.group_dim, job.enc.tree.items, &gs.wp_header, &job.enc.tokens.items[gs.stream_id]) catch |err| {
                                    // Record the first failure; jobs keep draining
                                    // so the join is clean.
                                    if (job.failed == null) job.failed = err;
                                    return;
                                };
                                if (!job.enc.opts.responsive) freeStreamPlanes(&gs.image);
                            }
                        }
                    };
                    var job = TokenizeJob{ .enc = self };
                    var threads: [3]std.Thread = undefined;
                    var spawned: usize = 0;
                    for (1..n_lanes) |_| {
                        threads[spawned] = std.Thread.spawn(.{}, TokenizeJob.run, .{&job}) catch {
                            // Spawn failure: fall back to running this lane's
                            // share inline after the loop.
                            continue;
                        };
                        spawned += 1;
                    }
                    TokenizeJob.run(&job);
                    for (threads[0..spawned]) |th| th.join();
                    if (job.failed) |err| return err;
                }
            }
            peakRssReport("tokenize:group_stream");
            if (timingOn()) {
                var total_tokens: usize = 0;
                var total_capacity: usize = 0;
                for (self.tokens.items) |*tl| {
                    total_tokens += tl.items.len;
                    total_capacity += tl.capacity;
                }
                std.debug.print("[trace] stream tokens: {d} total (capacity {d})\n", .{ total_tokens, total_capacity });
            }
        }

        // Per-stream distance multipliers for the LZ77 RLE encoder: the
        // decoder activates the special-distance table with the maximum
        // decodable channel width of each stream (libjxl fills
        // `HistogramParams::image_widths` the same way), so the encoder
        // must use the same values or the RLE distance symbols resolve to
        // the wrong distances on the decoder side.
        self.image_widths = .empty;
        try self.image_widths.resize(self.allocator, self.num_streams);
        @memset(self.image_widths.items, 0);
        self.image_widths.items[0] = stream.maxStreamChannelWidth(&self.full_image, self.fd.group_dim);
        for (self.group_streams.items) |*gs| {
            self.image_widths.items[gs.stream_id] = stream.maxStreamChannelWidth(&gs.image, self.fd.group_dim);
        }
    }

    /// Pixels of the channels that a stream's tree covers (libjxl
    /// ComputeTree: every channel up to the first one bigger than the group
    /// size; the fixed trees only need the total for the small-image height
    /// reduction).
    fn treeTotalPixels(self: *const FrameEncoder, image: *const Image) usize {
        var total: usize = 0;
        for (image.channels.items, 0..) |*ch, c| {
            if (c >= image.nb_meta_channels and (ch.w > self.fd.group_dim or ch.h > self.fd.group_dim)) break;
            total += ch.w * ch.h;
        }
        return @max(total, 1);
    }
};

const Rect = stream.Rect;


/// Validates shared encode options.
fn checkOpts(opts: EncodeOptions) EncodeError!void {
    if (opts.effort < 1 or opts.effort > 10) return error.InvalidEffort;
    if (opts.resampling != 1 and opts.resampling != 2 and opts.resampling != 4 and opts.resampling != 8) {
        return error.InvalidResampling;
    }
    const ec = if (opts.ec_resampling != 0) opts.ec_resampling else opts.resampling;
    if (ec != 1 and ec != 2 and ec != 4 and ec != 8) return error.InvalidResampling;
    if (ec < opts.resampling) return error.InvalidResampling; // spec rule
    if (opts.progressive and opts.resampling != 1) {
        // cjxl keeps -p orthogonal to --resampling in the lossless path;
        // the pass brackets assume un-resampled channel geometry.
        return error.InvalidResampling;
    }
}

/// Encodes a full JXL codestream (raw, no container) for `pixels`.
/// Sample accessor for `lossy_mod.buildXybPlanes`.
fn pixelAt(pb: *const PixelBuffer, x: usize, y: usize, c: usize) u16 {
    return pb.at(x, y, c);
}

/// Lossy VarDCT encode (cjxl `-d D`, the XYB patch subset of
/// vardct/lossy.zig): sRGB integer input -> XYB opsin -> patch search +
/// reference frame + subtraction -> gaborish -> DCT-8 with the Libshroom
/// weights as a RAW quant table, constant quant field. RGB input only (no
/// alpha); patches default on at effort >= 7 like libjxl's
/// `LossyFrameHeuristics` gate.
pub fn encodeLossy(allocator: Allocator, pixels: *const PixelBuffer, opts: EncodeOptions, writer: *BitWriter) EncodeError!void {
    try checkOpts(opts);
    if (opts.distance <= 0) return error.InvalidDistance;
    if (opts.epf_iters > 3) return error.InvalidEpfIters;
    if (opts.photon_noise_iso < 0) return error.InvalidNoiseParams;
    if (pixels.layout != .rgb) return error.UnsupportedLossyInput;
    if (pixels.has_alpha) return error.UnsupportedLossyInput;
    if (pixels.bitdepth == 0 or pixels.bitdepth > 16) return error.UnsupportedBitDepth;
    if (pixels.xsize == 0 or pixels.ysize == 0) return error.UnsupportedDimensions;

    const xsize = pixels.xsize;
    const ysize = pixels.ysize;
    const resampling: usize = @intCast(opts.resampling);

    // 1. XYB opsin planes (zero-padded to whole blocks); with
    // `--resampling` the input is box-downsampled in linear space
    // first (the frame is coded at DivCeil(size, factor)).
    var xyb = if (resampling == 1)
        try lossy_mod.buildXybPlanes(allocator, xsize, ysize, pixels.bitdepth, pixels, pixelAt)
    else
        try lossy_mod.buildXybPlanesDownsampled(allocator, xsize, ysize, pixels.bitdepth, pixels, pixelAt, resampling);
    defer for (&xyb) |pl| allocator.free(pl);
    const coded_w = std.math.divCeil(usize, xsize, resampling) catch 1;
    const coded_h = std.math.divCeil(usize, ysize, resampling) catch 1;

    // 2. Patch phase (libjxl enc_heuristics.cc LossyFrameHeuristics:
    // ApplyOverride(patches, speed_tier <= kSquirrel)).
    const patches_enabled = switch (opts.patches) {
        .off => false,
        .on => true,
        .default => opts.effort >= 7,
    };
    var phase = PatchPhase.init(allocator);
    defer phase.deinit();
    var packed_patches: ?enc_patches.PackedPatchesXyb = null;
    defer if (packed_patches) |*pp| pp.deinit(allocator);

    if (patches_enabled) {
        var info = try enc_patches.findTextLikePatchesXyb(
            allocator,
            &xyb,
            coded_w,
            coded_h,
            opts.patches,
        );
        if (info.items.len != 0) {
            // Ownership moves to packPatchesXyb (it frees on all paths).
            packed_patches = try enc_patches.packPatchesXyb(allocator, &info, 0, opts.distance);
        } else {
            info.deinit(allocator);
        }
    }

    if (packed_patches != null and packed_patches.?.positions.items.len > 0) {
        const pp = &packed_patches.?;
        // Reference store slot 3: the reconstructed reference floats in
        // color order (exactly what a decoder computes from the frame we
        // are about to write).
        {
            const n_pix = pp.ref_xsize * pp.ref_ysize;
            const plane_list = try allocator.alloc([]f32, 3);
            var made: usize = 0;
            errdefer {
                for (plane_list[0..made]) |q| allocator.free(q);
                allocator.free(plane_list);
            }
            for (0..3) |c| {
                const q = try allocator.alloc(f32, n_pix);
                made += 1;
                @memcpy(q, pp.ref_floats[c]);
                plane_list[c] = q;
            }
            phase.refs[patches_mod.kPatchFrameReferenceId] = .{
                .planes = plane_list,
                .xsize = pp.ref_xsize,
                .ysize = pp.ref_ysize,
                .before_color_transform = true,
            };
        }
        // Dictionary + subtraction on the raw XYB planes.
        try phase.pd.setPositions(pp.positions.items, pp.ref_positions.items, pp.blendings.items, 1);
        phase.pd.refs = &phase.refs;
        try lossy_mod.subtractPatchesXyb(allocator, &phase.pd, xyb, coded_w);
        phase.found = true;

        // Reference frame bytes.
        {
            var rw = BitWriter.init(allocator);
            errdefer rw.deinit();
            try writePatchReferenceFrameXyb(allocator, pp, pixels.bitdepth, &rw);
            rw.zeroPadToByte();
            phase.ref_frame = try rw.takeBytes();
            rw.deinit();
        }
    }

    // 3. Frame data (gaborish + DCT + quantization).
    var data = try lossy_mod.buildFrameData(allocator, &xyb, coded_w, coded_h, opts.distance);
    defer data.deinit();

    // 3b. The progressive-DC frame (cjxl --progressive_dc 1 / -p): a
    // kDCFrame of level 1 carrying the quantized DC values as a modular
    // XYB frame at 1/8 resolution, its DequantDC holding the DC dequant
    // steps — exactly the values a decoder re-derives from it
    // (dc_frames[0] of passes_state.cc).
    var dc_frame_bytes: ?[]u8 = null;
    defer if (dc_frame_bytes) |b| allocator.free(b);
    const wants_progressive_dc = opts.progressive_dc or opts.progressive;
    if (wants_progressive_dc) {
        var dw = BitWriter.init(allocator);
        errdefer dw.deinit();
        try writeDcFrameXyb(allocator, &data, pixels.bitdepth, &dw);
        dw.zeroPadToByte();
        dc_frame_bytes = try dw.takeBytes();
        dw.deinit();
    }

    // 4. Codestream: headers, reference frames, DC frame, main frame.
    try lossy_mod.encodeLossyFrame(
        allocator,
        &data,
        xsize,
        ysize,
        pixels.bitdepth,
        phase.ref_frame,
        dc_frame_bytes,
        if (phase.found) &phase.pd else null,
        .{
            .distance = opts.distance,
            .patches = opts.patches,
            .effort = opts.effort,
            .coeff_orders = opts.effort >= 3,
            .epf_iters = opts.epf_iters,
            .photon_noise_iso = opts.photon_noise_iso,
            .resampling = opts.resampling,
            .progressive_dc = wants_progressive_dc,
            .progressive_ac = if (opts.progressive and opts.progressive_ac == .off)
                .progressive
            else
                opts.progressive_ac,
        },
        writer,
    );
}

/// Encodes the quantized DC grid of a lossy frame as the level-1
/// `kDCFrame` of a progressive-DC codestream (enc_cache.cc
/// InitializePassesEncoder's DC-frame branch, the modular shape): a
/// modular XYB frame at `xsize_blocks x ysize_blocks` whose [Y, X, B-Y]
/// planes carry the DC quantization integers, with the DC dequant steps
/// as its custom DequantDC — so every decoder reconstructs exactly
/// `{X = qx*stepX, Y = qy*stepY, B = qb*stepB}` from it. The frame is
/// never last, carries no reference/blending/animation fields (kDCFrame
/// header shape) and no loop filter (libjxl's DC-frame cparams force
/// gaborish/epf off).
fn writeDcFrameXyb(
    allocator: Allocator,
    data: *const lossy_mod.LossyFrameData,
    bitdepth: u8,
    writer: *BitWriter,
) anyerror!void {
    const fd = &data.fd;
    const w = fd.xsize_blocks;
    const h = fd.ysize_blocks;

    // Modular XYB planes [Y, X, B-Y] ("XYB is encoded as YX(B-Y)",
    // enc_modular.cc / ModularImageToDecodedRect: X from ch1, Y from ch0,
    // B from (ch2 + ch0)).
    const planes = try allocator.alloc([]i32, 3);
    defer allocator.free(planes);
    // (The FrameEncoder copies these into its channels; always free here.)
    var made: usize = 0;
    errdefer for (planes[0..made]) |p| allocator.free(p);
    defer for (planes[0..made]) |p| allocator.free(p);
    for (0..3) |c| {
        planes[c] = try allocator.alloc(i32, w * h);
        made += 1;
    }
    @memcpy(planes[0], data.dc[1][0 .. w * h]); // Y quant ints
    @memcpy(planes[1], data.dc[0][0 .. w * h]); // X quant ints
    for (0..w * h) |i| {
        planes[2][i] = data.dc[2][i] - data.dc[1][i]; // B - Y
    }

    // The DC dequant steps, round-tripped through the F16 grid the DC
    // frame's DequantDC serializes (F16(step*128)/128), so the values a
    // decoder reconstructs match this encoder's grid definition exactly
    // (libjxl DequantMatricesSetCustomDC's round trip).
    var dc_quant: [3]f32 = undefined;
    for (0..3) |c| {
        var v = data.quantizer.dcStep(c);
        var w16 = bit_io.BitWriter.init(allocator);
        defer w16.deinit();
        try fields_ext.writeF16(v * 128.0, &w16);
        var br = bit_io.BitReader.init(w16.getSpan());
        v = (try fields_ext.readF16(&br)) * (1.0 / 128.0);
        if (v < 1.0 / 65536.0) return error.InvalidDCQuant;
        dc_quant[c] = v;
    }

    var ropts = EncodeOptions{};
    ropts.responsive = false;
    ropts.progressive = false;
    ropts.resampling = 1;
    ropts.ec_resampling = 1;
    ropts.patches = .off;
    ropts.group_size_shift = 0; // cjxl's DC frames use the smallest groups

    const planes_const = try allocator.alloc([]const i32, 3);
    defer allocator.free(planes_const);
    for (0..3) |c| planes_const[c] = planes[c];
    const mp = ModularPlanes{
        .planes = planes_const,
        .xsize = w,
        .ysize = h,
        .gray = false,
        .num_extra = 0,
        .bitdepth = bitdepth,
    };
    var rfe = FrameEncoder.init(allocator, .{ .planes = &mp }, ropts);
    defer rfe.deinit();
    rfe.force_xyb_metadata = true;
    rfe.custom_dequant_dc = dc_quant;
    try prepareFrame(&rfe, null, null);

    rfe.frame.flags = 0;
    rfe.frame.frame_type = .dc_frame;
    rfe.frame.dc_level = 1;
    rfe.frame.is_last = false; // (not serialized for kDCFrame)
    rfe.frame.save_before_color_transform = true; // (forced, not serialized)
    rfe.frame.custom_size_or_origin = false;
    rfe.frame.upsampling = 1;
    rfe.frame.passes = .{};
    rfe.frame.loop_filter = .{ .gab = false, .epf_iters = 0 };

    try writeFrame(&rfe, writer, null);
}

/// Encodes the XYB patch reference image as its own codestream frame: a
/// `kReferenceOnly` modular frame saved into slot 3 before the color
/// transform, carrying the [Y, X, B-Y] planes quantized onto the dc_quant
/// grid and the matching custom DequantDC (libjxl `RoundtripPatchFrame` +
/// enc_modular's XYB modular path).
fn writePatchReferenceFrameXyb(
    allocator: Allocator,
    packed_patches: *const enc_patches.PackedPatchesXyb,
    bitdepth: u8,
    writer: *BitWriter,
) anyerror!void {
    const ref_planes = try allocator.alloc([]const i32, 3);
    defer allocator.free(ref_planes);
    for (0..3) |c| {
        ref_planes[c] = packed_patches.ref_planes.items[c];
    }

    var ropts = EncodeOptions{};
    ropts.responsive = false;
    ropts.progressive = false;
    ropts.resampling = 1;
    ropts.ec_resampling = 1;
    ropts.patches = .off;

    const mp = ModularPlanes{
        .planes = ref_planes,
        .xsize = packed_patches.ref_xsize,
        .ysize = packed_patches.ref_ysize,
        .gray = false,
        .num_extra = 0,
        .bitdepth = bitdepth,
    };
    var rfe = FrameEncoder.init(allocator, .{ .planes = &mp }, ropts);
    defer rfe.deinit();
    rfe.force_xyb_metadata = true;
    rfe.custom_dequant_dc = packed_patches.dc_quant;
    try prepareFrame(&rfe, null, null);

    rfe.frame.flags = 0;
    rfe.frame.frame_type = .reference_only;
    rfe.frame.is_last = false;
    rfe.frame.save_as_reference = @intCast(patches_mod.kPatchFrameReferenceId);
    rfe.frame.save_before_color_transform = true;
    rfe.frame.custom_size_or_origin = true;
    rfe.frame.frame_size_x = @intCast(packed_patches.ref_xsize);
    rfe.frame.frame_size_y = @intCast(packed_patches.ref_ysize);
    rfe.frame.frame_origin_x = 0;
    rfe.frame.frame_origin_y = 0;
    rfe.frame.upsampling = 1;
    rfe.frame.passes = .{};

    try writeFrame(&rfe, writer, null);
}

pub fn encode(allocator: Allocator, pixels: *PixelBuffer, opts: EncodeOptions, writer: *BitWriter) EncodeError!void {
    try checkOpts(opts);
    var fe = FrameEncoder.init(allocator, .{ .int = pixels }, opts);
    defer fe.deinit();

    if (pixels.bitdepth == 0 or pixels.bitdepth > 16) return error.UnsupportedBitDepth;
    if (pixels.xsize == 0 or pixels.ysize == 0) return error.UnsupportedDimensions;

    var phase = PatchPhase.init(allocator);
    defer phase.deinit();
    try prepareFrame(&fe, &phase, if (opts.free_input_pixels) pixels else null);

    // The interleaved input copy is dead once the encoder owns its planar
    // channels (nothing after prepareFrame reads pixel data — only the
    // geometry/metadata fields). With `free_input_pixels` the caller
    // transferred ownership, so free it here: the training/tokenization
    // peak does not carry ~2 bytes/sample of stale input, and the empty
    // slice keeps a later `deinit` a no-op.
    if (opts.free_input_pixels and pixels.data.len > 0) {
        allocator.free(pixels.data);
        pixels.data = &.{};
    }

    // --- Headers + [patch reference frame] + the main frame ---
    try writeCodestreamHeaders(&fe, writer);
    if (phase.ref_frame) |rf| appendFrameBytes(writer, rf);
    try writeFrame(&fe, writer, &phase);
}

/// Encodes a full JXL codestream (raw, no container) for float `pixels`
/// (fp32 by default, fp16 with `opts.float16`; every sample must be
/// exactly representable in the target format).
pub fn encodeFloat(allocator: Allocator, pixels: *const FloatPixelBuffer, opts: EncodeOptions, writer: *BitWriter) EncodeError!void {
    try checkOpts(opts);
    var fe = FrameEncoder.init(allocator, .{ .float = pixels }, opts);
    defer fe.deinit();

    if (pixels.xsize == 0 or pixels.ysize == 0) return error.UnsupportedDimensions;
    if (!opts.float16 and pixels.bits_per_sample != 32) return error.UnsupportedBitDepth;
    if (opts.float16 and pixels.bits_per_sample != 32 and pixels.bits_per_sample != 16) {
        return error.UnsupportedBitDepth;
    }

    var phase = PatchPhase.init(allocator);
    defer phase.deinit();
    try prepareFrame(&fe, &phase, null);

    // --- Headers + the single frame (float input: patch search runs for
    // fp16, libjxl's `bits_per_sample <= 16` gate; fp32 excluded like
    // libjxl) ---
    try writeCodestreamHeaders(&fe, writer);
    if (phase.ref_frame) |rf| appendFrameBytes(writer, rf);
    try writeFrame(&fe, writer, &phase);
}

/// Port of `PredictorHasWeighted` (context_predict.h): true for the
/// predictor sets that include Weighted — the only sets the
/// weighted-predictor mode search and the per-stream WP headers can apply
/// to.
fn predictorHasWeighted(p: options.Predictor) bool {
    return switch (p) {
        .weighted, .best, .variable => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Effort 11: the kTectonicPlate expert tier (enc_frame.cc's
// TectonicPlateSettingsLessPalette / MorePalette + the EncodeFrame driver)
// ---------------------------------------------------------------------------

/// One effort-11 attempt (libjxl `TectonicPlateSettings*`): the knobs a
/// kGlacier-frame encode varies. Every attempt runs at effort 10 with
/// `max_properties = 4` (libjxl hard-codes both); `nb_repeats` is libjxl's
/// `options.nb_repeats` verbatim (gather AND property-quantization
/// fractions); `chan_pre` / `chan_group` are cjxl's
/// `--modular_channel_colors_global_percent` / `_group_percent`.
const TectonicAttempt = struct {
    gshift: u32,
    palette_colors: i32,
    chan_pre: f32,
    chan_group: f32,
    nb_repeats: f32,
    no_wp: bool,
    predictor: options.Predictor,
    patches: enc_patches.PatchOverride,
};

/// The two palette-probe attempts (libjxl `EncodeFrame`, kTectonicPlate):
/// the non-paletted slow-config probe and the Zero-predictor paletted
/// probe; their sizes decide the LessPalette/MorePalette attempt matrix.
const tectonic_probes = [2]TectonicAttempt{
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.01, .no_wp = true, .predictor = .zero, .patches = .off },
};

/// The LessPalette matrix (24 attempts; probe A <= probe B): palette-light
/// images — group-size, palette and sampling sweeps with NoWP/default tree
/// modes, Zero/Best/Weighted predictor probes. Transcribed state-by-state
/// from the libjxl mutation chain (each attempt is the full option set of
/// that point in the chain, not just the deltas).
const tectonic_less_palette = [24]TectonicAttempt{
    .{ .gshift = 0, .palette_colors = 1024, .chan_pre = 95, .chan_group = 0, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 1, .palette_colors = 0, .chan_pre = 0, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 2, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = true, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = true, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 0, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 2, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.9, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.9, .no_wp = true, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.9, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 1, .palette_colors = 1024, .chan_pre = 95, .chan_group = 0, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 2, .palette_colors = 0, .chan_pre = 95, .chan_group = 0, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 2, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.95, .no_wp = true, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.95, .no_wp = true, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.5, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 0, .chan_group = 0, .nb_repeats = 0, .no_wp = false, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .best, .patches = .default },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.9, .no_wp = false, .predictor = .best, .patches = .off },
    .{ .gshift = 3, .palette_colors = 1024, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .weighted, .patches = .default },
    .{ .gshift = 2, .palette_colors = 0, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.95, .no_wp = false, .predictor = .weighted, .patches = .default },
};

/// The MorePalette matrix (20 attempts; probe A > probe B): the same
/// skeleton with `palette_colors = 70000` as the palette default and a
/// `Select`-predictor probe in the tail.
const tectonic_more_palette = [20]TectonicAttempt{
    .{ .gshift = 0, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 2, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 1.0, .no_wp = true, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.9, .no_wp = false, .predictor = .variable, .patches = .off },
    .{ .gshift = 0, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.95, .no_wp = false, .predictor = .variable, .patches = .default },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.95, .no_wp = true, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.5, .no_wp = true, .predictor = .variable, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0, .no_wp = false, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0, .no_wp = false, .predictor = .zero, .patches = .default },
    .{ .gshift = 3, .palette_colors = 0, .chan_pre = 0, .chan_group = 80, .nb_repeats = 0.01, .no_wp = true, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.01, .no_wp = false, .predictor = .zero, .patches = .off },
    .{ .gshift = 0, .palette_colors = 70000, .chan_pre = 0, .chan_group = 0, .nb_repeats = 1.0, .no_wp = true, .predictor = .zero, .patches = .off },
    .{ .gshift = 1, .palette_colors = 70000, .chan_pre = 95, .chan_group = 0, .nb_repeats = 1.0, .no_wp = true, .predictor = .zero, .patches = .off },
    .{ .gshift = 2, .palette_colors = 70000, .chan_pre = 95, .chan_group = 0, .nb_repeats = 1.0, .no_wp = true, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .zero, .patches = .off },
    .{ .gshift = 1, .palette_colors = 70000, .chan_pre = 95, .chan_group = 0, .nb_repeats = 0.5, .no_wp = true, .predictor = .zero, .patches = .off },
    .{ .gshift = 2, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.5, .no_wp = false, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 0.5, .no_wp = true, .predictor = .zero, .patches = .off },
    .{ .gshift = 3, .palette_colors = 70000, .chan_pre = 95, .chan_group = 80, .nb_repeats = 1.0, .no_wp = false, .predictor = .select, .patches = .default },
};

/// libjxl TectonicPlateSettings*: every attempt is a kGlacier frame with
/// `max_properties = 4`; the attempt knobs ride on the user's other
/// options (icc/color metadata, colorspace, resampling, responsive/
/// progressive stay as given). `--nb-repeats` is an attempt-owned knob at
/// effort 11 (libjxl's matrices overwrite `options.nb_repeats`).
fn tectonicOpts(base: EncodeOptions, a: TectonicAttempt) EncodeOptions {
    var o = base;
    o.effort = 10;
    o.max_properties = 4;
    o.group_size_shift = a.gshift;
    o.palette_colors = a.palette_colors;
    o.channel_colors_global_percent = a.chan_pre;
    o.channel_colors_group_percent = a.chan_group;
    o.nb_repeats_full = a.nb_repeats;
    o.nb_repeats_override = null;
    o.wp_tree_mode_no_wp = a.no_wp;
    o.predictor_override = a.predictor;
    o.patches = a.patches;
    o.free_input_pixels = false;
    return o;
}

const TectonicError = error{
    InvalidDistance,
} || EncodeError;

/// Port of the kTectonicPlate driver (cjxl `-e 11 --allow_expert_options`,
/// libjxl v0.12.0's "expert" tier): encode the frame with the two palette
/// probes, pick the LessPalette or MorePalette attempt matrix by their
/// sizes, encode every attempt and keep the smallest codestream overall.
///
/// This port runs the attempts sequentially, each with the regular
/// encoder's internal lanes — the peak RSS stays one attempt's (a
/// concurrent-parallel attempt pool, like libjxl's RunOnPool form, would
/// hold N encoders' peaks); on the many-core boxes where that costs wall
/// time, the total CPU work is the same.
///
/// Restrictions (documented in docs/cli.md): integer input only (no PNM
/// floats), lossless only (a `-d D` build clamps to effort 10 upstream,
/// mirroring libjxl's kTectonicPlate-to-kGlacier lossy fallback), no
/// animations.
pub fn encodeTectonic(
    allocator: Allocator,
    pixels: *PixelBuffer,
    opts: EncodeOptions,
    writer: *BitWriter,
) TectonicError!void {
    if (opts.distance > 0) return error.InvalidDistance;
    if (pixels.bitdepth == 0 or pixels.bitdepth > 16) return error.UnsupportedBitDepth;
    if (pixels.xsize == 0 or pixels.ysize == 0) return error.UnsupportedDimensions;

    var best_bytes: ?[]u8 = null;
    defer if (best_bytes) |b| allocator.free(b);
    var best_size: usize = std.math.maxInt(usize);
    var attempt_index: usize = 0;

    // One attempt: a complete codestream into a scratch writer; the
    // caller's `pixels` are never freed (attempts pass
    // free_input_pixels=false), so the same buffer feeds every attempt.
    var runAttempt = struct {
        allocator: Allocator,
        pixels: *PixelBuffer,
        base: EncodeOptions,
        best_bytes: *?[]u8,
        best_size: *usize,
        index: *usize,
        fn run(
            self: *@This(),
            a: TectonicAttempt,
            label: []const u8,
        ) TectonicError!void {
            var w = BitWriter.init(self.allocator);
            errdefer w.deinit();
            try encode(self.allocator, self.pixels, tectonicOpts(self.base, a), &w);
            w.zeroPadToByte();
            const bytes = try w.takeBytes();
            w.deinit();
            self.index.* += 1;
            if (timingOn()) {
                std.debug.print("[tectonic] attempt {d} ({s}): {d} bytes\n", .{ self.index.*, label, bytes.len });
            }
            if (bytes.len < self.best_size.*) {
                if (self.best_bytes.*) |old| self.allocator.free(old);
                self.best_bytes.* = bytes;
                self.best_size.* = bytes.len;
            } else {
                self.allocator.free(bytes);
            }
        }
    }{
        .allocator = allocator,
        .pixels = pixels,
        .base = opts,
        .best_bytes = &best_bytes,
        .best_size = &best_size,
        .index = &attempt_index,
    };

    // Phase 1: the two probes.
    try runAttempt.run(tectonic_probes[0], "probeA");
    const probe_a = best_size;
    try runAttempt.run(tectonic_probes[1], "probeB");
    const probe_b = best_size;

    // Phase 2: the attempt matrix. libjxl's rule: the LessPalette list
    // when the non-paletted probe is not larger (`<=`), MorePalette when
    // the paletted probe wins.
    const more_palette = probe_a > probe_b;
    const attempts: []const TectonicAttempt = if (more_palette)
        &tectonic_more_palette
    else
        &tectonic_less_palette;
    for (attempts) |a| {
        try runAttempt.run(a, if (more_palette) "more" else "less");
    }

    appendFrameBytes(writer, best_bytes.?);
}

pub const AnimationError = error{
    EmptyAnimation,
    MismatchedFrames,
    UnsupportedBitDepth,
    UnsupportedDimensions,
} || EncodeError;

pub const AnimationEncodeOptions = struct {
    /// Per-frame durations in ticks. The animation header is written with
    /// tps = 1000/1, so ticks are milliseconds (cjxl uses 1000/1 for APNG
    /// input, 100/1 for GIF).
    durations: []const u32,
    /// Animation loops (metadata.animation.num_loops, 0 = infinite).
    num_loops: u32 = 0,
};

/// Encodes a sequence of same-sized frames as an animation: the codestream
/// headers once, then one full-canvas modular frame per input (all replace,
/// every non-last frame saved as reference slot 1, like cjxl's coalesced
/// animation output).
pub fn encodeAnimation(
    allocator: Allocator,
    frames: []const *const PixelBuffer,
    anim_opts: AnimationEncodeOptions,
    opts: EncodeOptions,
    writer: *BitWriter,
) AnimationError!void {
    if (frames.len == 0) return error.EmptyAnimation;
    if (anim_opts.durations.len != frames.len) return error.MismatchedFrames;
    const first = frames[0];
    if (first.bitdepth == 0 or first.bitdepth > 16) return error.UnsupportedBitDepth;
    if (first.xsize == 0 or first.ysize == 0) return error.UnsupportedDimensions;
    for (frames[1..]) |f| {
        if (f.xsize != first.xsize or f.ysize != first.ysize or
            f.layout != first.layout or f.has_alpha != first.has_alpha or
            f.bitdepth != first.bitdepth) return error.MismatchedFrames;
    }

    for (frames, 0..) |pixels, i| {
        var fe = FrameEncoder.init(allocator, .{ .int = pixels }, opts);
        defer fe.deinit();

        var phase = PatchPhase.init(allocator);
        defer phase.deinit();
        try prepareFrame(&fe, &phase, null);

        // Animation metadata (identical for every frame's metadata bundle).
        fe.metadata.have_animation = true;
        fe.metadata.animation.tps_numerator = 1000;
        fe.metadata.animation.tps_denominator = 1;
        fe.metadata.animation.num_loops = anim_opts.num_loops;
        fe.metadata.animation.have_timecodes = false;

        // Frame header overrides: duration, is_last, reference saving.
        fe.frame.animation_frame_duration = anim_opts.durations[i];
        fe.frame.is_last = i == frames.len - 1;
        fe.frame.save_as_reference = if (fe.frame.is_last) 0 else 1;
        fe.frame.save_before_color_transform = false;

        if (i == 0) {
            try writeCodestreamHeaders(&fe, writer);
        }
        if (phase.ref_frame) |rf| appendFrameBytes(writer, rf);
        try writeFrame(&fe, writer, &phase);
    }
}

/// Encoder-side patch artifacts for one frame (everything owned by the
/// phase; freed by `deinit`).
///
/// Pipeline position (libjxl ComputeEncodingData): the search runs on the
/// raw full-resolution color planes after `buildChannels` and before the
/// global transforms; `subtractFrom` then removes the patch content from
/// the frame channels, so the transform heuristics (palette/RCT/squeeze)
/// and the entropy coding see only the background residual.
pub const PatchPhase = struct {
    allocator: Allocator,
    /// The dictionary (positions + blendings) serialized into the DC
    /// global section; `refs` is attached for the encoder-side subtraction.
    pd: patches_mod.PatchDictionary,
    /// Reference-frame store; slot `kPatchFrameReferenceId` (3) holds the
    /// patch reference image as float [0,1] planes — exactly the planes a
    /// decoder of this codestream will store after decoding the reference
    /// frame (the modular path is lossless, so the roundtrip is exact by
    /// construction; libjxl decodes the frame back for the same effect).
    refs: patches_mod.RefStore = .{ null, null, null, null },
    /// Encoded reference-frame bytes (already byte-aligned), written just
    /// before the main frame — libjxl appends the special frames to the
    /// same frame's output (`AppendByteAligned`).
    ref_frame: ?[]u8 = null,
    /// Whether patches were found and applied.
    found: bool = false,

    pub fn init(allocator: Allocator) PatchPhase {
        return .{ .allocator = allocator, .pd = patches_mod.PatchDictionary.init(allocator) };
    }

    pub fn deinit(self: *PatchPhase) void {
        self.pd.deinit();
        patches_mod.freeRefStore(self.allocator, &self.refs);
        if (self.ref_frame) |rf| self.allocator.free(rf);
        self.ref_frame = null;
    }
};

/// Stage timing (set by the CLI `--timing` flag): per-stage milliseconds of
/// each frame, written to stderr. Development aid for the lossless path.
/// Every probe below folds away at comptime when the build-time switch is
/// off (bits.sys.instrumentation — see the master-switch doc there).
pub var timing: bool = false;

/// The runtime `--timing` switch ANDed with the build-time master switch:
/// comptime false in non-instrumented builds, so the guarded sites (the
/// lane-choice branches, the trace prints) fold away entirely.
inline fn timingOn() bool {
    if (!sys.instrumentation) return false;
    return timing;
}

fn monotonicNs() u64 {
    return sys.monotonicNs();
}

fn stageStart() ?u64 {
    if (!sys.instrumentation) return null;
    if (!timing) return null;
    return monotonicNs();
}

fn stageEnd(name: []const u8, t0: ?u64) void {
    if (!sys.instrumentation) return;
    if (t0 == null) return;
    const dt_ms = (monotonicNs() - t0.?) / std.time.ns_per_ms;
    std.debug.print("[timing] {s}: {d} ms\n", .{ name, dt_ms });
}

/// Prints only when the process high-water-mark RSS (bits.sys: VmHWM on
/// Linux, the working-set peak on Windows) grew, tagging the stage that
/// raised the peak — the --timing peak-RAM profile.
fn peakRssReport(stage: []const u8) void {
    if (!sys.instrumentation) return;
    if (!timing) return;
    const hwm = sys.peakRssBytes();
    if (hwm == 0) return;
    if (hwm > rss_hwm) {
        rss_hwm = hwm;
        std.debug.print("[timing] peak rss at {s}: {d} MiB\n", .{ stage, hwm / (1024 * 1024) });
    }
}

var rss_hwm: usize = 0;

fn stageEndRss(name: []const u8, t0: ?u64) void {
    if (!sys.instrumentation) return;
    stageEnd(name, t0);
    peakRssReport(name);
    memtrace.report(name);
}

/// Peak resident set of this process in KiB, or 0 when unavailable
/// (bits.sys: VmHWM on Linux, the working-set peak on Windows). Reported
/// under `--timing` so the resource profile needs no external
/// /usr/bin/time harness. Comptime 0 in non-instrumented builds.
pub fn peakRssKib() usize {
    if (!sys.instrumentation) return 0;
    return sys.peakRssBytes() / 1024;
}

/// Builds metadata, frame header, channels, transforms, streams and tokens
/// for one frame (the shared part of `encode`, `encodeFloat` and
/// `encodeAnimation`). `phase` receives the patch artifacts (the search
/// runs between `buildChannels` and `applyGlobalTransforms`); pass null
/// for frames that must not search (the patch reference frame itself).
fn prepareFrame(fe: *FrameEncoder, phase: ?*PatchPhase, free_input_pixels: ?*PixelBuffer) !void {
    // cjxl -p implies responsive: "Modular has to be squeezed to show
    // progressive HF passes" (libjxl enc_frame.cc).
    if (fe.opts.progressive) fe.opts.responsive = true;
    const t0 = stageStart();
    try fe.buildMetadata();
    fe.fd = stream.FrameDim.init(fe.inXsize(), fe.inYsize(), fe.opts.group_size_shift, fe.opts.resampling);
    try fe.buildFrameHeader();
    try fe.buildChannels();
    stageEndRss("channels", t0);
    // The interleaved input copy is dead once the encoder owns its planar
    // channels (nothing after buildChannels reads pixel data — only the
    // geometry/metadata fields). Freeing it *here*, before the patch
    // search and every later stage, keeps ~2 bytes/sample of stale input
    // out of the patch-search/training peak RAM (it used to linger until
    // the end of prepareFrame); the empty slice keeps the caller's later
    // `deinit` a no-op.
    if (free_input_pixels) |pb| {
        if (pb.data.len > 0) {
            fe.allocator.free(pb.data);
            pb.data = &.{};
        }
    }
    {
        const t = stageStart();
        if (phase) |ph| try tryPatches(fe, ph);
        stageEndRss("patches", t);
    }
    {
        const t = stageStart();
        try fe.applyGlobalTransforms();
        stageEndRss("global_transforms", t);
    }
    {
        const t = stageStart();
        try fe.buildStreams();
        if (!fe.opts.responsive) fe.freeGroupCoveredChannels();
        stageEndRss("local_transforms+streams", t);
    }
    {
        const t = stageStart();
        try fe.trainAndTokenize();
        stageEndRss("tree+tokenize", t);
    }
}

/// The encoder-side patch search for one frame (libjxl
/// FindBestPatchDictionary, the lossless non-XYB branch): find repeated
/// fragments, bin-pack them into a reference image, encode that image as
/// a `kReferenceOnly` frame saved into slot 3 before the color transform,
/// and subtract the patch content from the frame channels.
fn tryPatches(fe: *FrameEncoder, phase: *PatchPhase) !void {
    // libjxl enc_modular ComputeEncodingData gate: bits_per_sample <= 16
    // (any format — integer or float; binary16 patterns pass, fp32 does
    // not, exactly like libjxl), full-resolution planes (no resampling),
    // color transform none.
    const format: patches_mod.SampleFormat = switch (fe.input) {
        .int => |pb| .{ .bits = pb.bitdepth },
        .planes => |mp| .{ .bits = mp.bitdepth },
        .float => blk: {
            const fb = fe.floatBits();
            break :blk .{ .bits = fb.bits, .exp_bits = fb.exp, .floating = true };
        },
    };
    if (fe.opts.resampling != 1) return;
    if (fe.opts.ec_resampling != 0 and fe.opts.ec_resampling != 1) return;
    if (format.bits == 0 or format.bits > 16) return;
    const enabled = switch (fe.opts.patches) {
        .off => false,
        // The modular call requires speed_tier < kCheetah (effort > 4);
        // by default FindTextLikePatches then also requires
        // speed_tier <= kSquirrel (effort >= 7).
        .on => fe.opts.effort >= 5,
        .default => fe.opts.effort >= 7,
    };
    if (!enabled) return;
    if (fe.full_image.channels.items.len == 0) return;
    const n_color: usize = if (fe.inGray()) 1 else 3;
    const num_ec = fe.metadata.extra_channel_info.items.len;
    const xsize = fe.inXsize();
    const ysize = fe.inYsize();
    if (n_color == 0 or xsize == 0 or ysize == 0) return;

    // Raw color planes (built by buildChannels at resampling 1: exact
    // input samples — integers or float bit patterns — color channels
    // first).
    const planes = try fe.allocator.alloc([]const modular_common.pixel_type, n_color);
    defer fe.allocator.free(planes);
    for (0..n_color) |c| {
        planes[c] = fe.full_image.channels.items[c].plane.data;
    }

    var info = try enc_patches.findTextLikePatches(
        fe.allocator,
        planes,
        n_color,
        xsize,
        ysize,
        format,
        fe.opts.patches,
    );
    if (info.items.len == 0) {
        // Nothing detected (an empty shell with possible spare capacity).
        info.deinit(fe.allocator);
        return;
    }

    // Ownership note: from here on, `info` belongs to packPatches (it
    // frees the entries and the list, including on its error paths).
    var packed_patches = try enc_patches.packPatches(fe.allocator, &info, n_color, num_ec, format);
    defer packed_patches.deinit(fe.allocator);
    if (packed_patches.positions.items.len == 0) return;
    const n_total = n_color + num_ec;

    // Reference store slot 3: the packed reference image as float planes
    // (color content; extra channels zero, like the reference frame's own
    // alpha plane). Integer content scales by 1/maxval; float content
    // converts the bit patterns via int_to_float. This is what the
    // decoder will hold after decoding the reference frame we are about
    // to write.
    {
        if (phase.refs[patches_mod.kPatchFrameReferenceId]) |*old| {
            for (old.planes) |p| fe.allocator.free(p);
            fe.allocator.free(old.planes);
            phase.refs[patches_mod.kPatchFrameReferenceId] = null;
        }
        const n_pixels = packed_patches.ref_xsize * packed_patches.ref_ysize;
        const plane_list = try fe.allocator.alloc([]f32, n_total);
        var initialized: usize = 0;
        errdefer {
            for (plane_list[0..initialized]) |p| fe.allocator.free(p);
            fe.allocator.free(plane_list);
        }
        for (0..n_color) |c| {
            const p = try fe.allocator.alloc(f32, n_pixels);
            initialized += 1;
            for (0..n_pixels) |i| {
                p[i] = patches_mod.sampleToFloat(packed_patches.ref_planes.items[c][i], format);
            }
            plane_list[c] = p;
        }
        while (initialized < n_total) : (initialized += 1) {
            const p = try fe.allocator.alloc(f32, n_pixels);
            @memset(p, 0);
            plane_list[initialized] = p;
        }
        phase.refs[patches_mod.kPatchFrameReferenceId] = .{
            .planes = plane_list,
            .xsize = packed_patches.ref_xsize,
            .ysize = packed_patches.ref_ysize,
            .before_color_transform = true,
        };
    }

    // Dictionary with the packed positions (computes the y-interval tree).
    try phase.pd.setPositions(
        packed_patches.positions.items,
        packed_patches.ref_positions.items,
        packed_patches.blendings.items,
        num_ec + 1,
    );
    phase.pd.refs = &phase.refs;

    // Encode the reference frame (its bytes go right before the main
    // frame; see writeCodestream-order in encode).
    {
        var rw = BitWriter.init(fe.allocator);
        errdefer rw.deinit();
        try writePatchReferenceFrame(fe, &packed_patches, &rw);
        rw.zeroPadToByte();
        phase.ref_frame = try rw.takeBytes();
        rw.deinit();
    }

    // Subtract the patch content from the frame channels (integer domain
    // for integer samples, float arithmetic on the patterns for float
    // samples — exact in both; see PatchDictionary.subtractFrom).
    {
        const formats = try fe.allocator.alloc(patches_mod.SampleFormat, n_total);
        defer fe.allocator.free(formats);
        for (0..n_color) |c| formats[c] = format;
        for (0..num_ec) |i| {
            const ebd = fe.metadata.extra_channel_info.items[i].bit_depth;
            formats[n_color + i] = .{
                .bits = ebd.bits_per_sample,
                .exp_bits = ebd.exponent_bits_per_sample,
                .floating = ebd.floating_point_sample,
            };
        }
        try phase.pd.subtractFrom(&fe.full_image, n_color, formats);
    }

    phase.found = true;
}

/// Encodes the patch reference image as its own codestream frame: a
/// `kReferenceOnly` modular frame saved into slot `kPatchFrameReferenceId`
/// before the color transform, written byte-aligned just ahead of the main
/// frame (libjxl `RoundtripPatchFrame`: modular mode, no squeeze, no
/// progressive, no resampling, recursive patches off; the palette/RCT
/// heuristics carry over from the main cparams).
fn writePatchReferenceFrame(fe: *FrameEncoder, packed_patches: *const enc_patches.PackedPatches, writer: *BitWriter) anyerror!void {
    const allocator = fe.allocator;
    // The sample format of the codestream (integer bit depth, or the
    // float pattern width — the frame inherits the codestream-level bit
    // depth, so float difference patterns travel as float samples).
    const format: patches_mod.SampleFormat = switch (fe.input) {
        .int => |pb| .{ .bits = pb.bitdepth },
        .planes => |mp| .{ .bits = mp.bitdepth },
        .float => blk: {
            const fb = fe.floatBits();
            break :blk .{ .bits = fb.bits, .exp_bits = fb.exp, .floating = true };
        },
    };
    const n_color: usize = if (fe.inGray()) 1 else 3;
    // Float input carries no extra channels (no float alpha); integer
    // input may carry alpha, which the reference frame zero-fills.
    const has_alpha: bool = if (fe.input == .int) fe.input.int.has_alpha else false;
    const num_extra: usize = if (has_alpha) 1 else 0;
    const n_total = n_color + num_extra;

    // The reference image as raw modular planes: color planes carry the
    // patch content (a difference image — negative where the fragment is
    // darker than its background; integer samples or float bit patterns,
    // only the exact values, no clamps), extra channels (alpha)
    // zero-filled so the frame carries the codestream's channel count.
    const ref_planes = try allocator.alloc([]const i32, n_total);
    // Sentinel-init so the cleanup defer is valid at any allocation point.
    for (ref_planes) |*slot| slot.* = &.{};
    defer {
        for (ref_planes) |p| {
            if (p.len != 0) allocator.free(p[0..p.len]);
        }
        allocator.free(ref_planes);
    }
    for (0..n_color) |c| {
        ref_planes[c] = try allocator.dupe(i32, packed_patches.ref_planes.items[c]);
    }
    for (n_color..n_total) |c| {
        const p = try allocator.alloc(i32, packed_patches.ref_xsize * packed_patches.ref_ysize);
        @memset(p, 0);
        ref_planes[c] = p;
    }

    var ropts = fe.opts;
    ropts.responsive = false;
    ropts.progressive = false;
    ropts.resampling = 1;
    ropts.ec_resampling = 1;
    ropts.patches = .off;

    const mp = ModularPlanes{
        .planes = ref_planes,
        .xsize = packed_patches.ref_xsize,
        .ysize = packed_patches.ref_ysize,
        .gray = fe.inGray(),
        .num_extra = num_extra,
        .bitdepth = @intCast(format.bits),
    };
    var rfe = FrameEncoder.init(allocator, .{ .planes = &mp }, ropts);
    defer rfe.deinit();
    try prepareFrame(&rfe, null, null);

    // Frame-header overrides (libjxl FrameInfo of the patch frame):
    // reference-only, saved into slot 3 before the color transform,
    // never last, its own frame size.
    rfe.frame.flags = 0;
    rfe.frame.frame_type = .reference_only;
    rfe.frame.is_last = false;
    rfe.frame.save_as_reference = @intCast(patches_mod.kPatchFrameReferenceId);
    rfe.frame.save_before_color_transform = true;
    rfe.frame.custom_size_or_origin = true;
    rfe.frame.frame_size_x = @intCast(packed_patches.ref_xsize);
    rfe.frame.frame_size_y = @intCast(packed_patches.ref_ysize);
    rfe.frame.frame_origin_x = 0;
    rfe.frame.frame_origin_y = 0;
    rfe.frame.upsampling = 1;
    rfe.frame.passes = .{};
    for (rfe.frame.extra_channel_upsampling.items) |*ecup| ecup.* = 1;

    try writeFrame(&rfe, writer, null);
}

/// Appends byte-aligned frame bytes (the patch reference frame) to the
/// codestream (libjxl `writer.AppendByteAligned(special_frames)`).
fn appendFrameBytes(writer: *BitWriter, bytes: []const u8) void {
    writer.writeBytes(bytes);
}

/// Writes the codestream-level headers: signature, SizeHeader,
/// ImageMetadata, CustomTransformData, optional ICC, byte alignment.
fn writeCodestreamHeaders(fe: *FrameEncoder, writer: *BitWriter) !void {
    writer.write(8, 0xFF);
    writer.write(8, container_mod.raw_signature[1]);
    var sh: size_mod.SizeHeader = .{};
    try sh.set(@intCast(fe.inXsize()), @intCast(fe.inYsize()));
    try sh.write(writer);
    try fe.metadata.write(writer);
    const ctd = metadata_mod.CustomTransformData{};
    try ctd.write(writer);
    if (fe.metadata.color_encoding.want_icc) {
        try enc_icc.writeICC(fe.allocator, fe.metadata.icc.items, writer);
    }
    writer.zeroPadToByte();
}

/// Writes one prepared frame: FrameHeader, TOC and all sections. When
/// `phase` reports found patches, the frame header carries `kPatches` and
/// the DC global section starts with the patch dictionary (libjxl order:
/// patches, splines, noise, dequant DC, modular global info).
fn writeFrame(fe: *FrameEncoder, writer: *BitWriter, phase: ?*PatchPhase) !void {
    const t_frame = stageStart();    const allocator = fe.allocator;
    if (phase) |ph| if (ph.found) {
        fe.frame.flags |= frame_mod.Flags.kPatches;
    };
    try fe.frame.write(&fe.metadata, writer);

    // --- Sections ---
    const num_passes: usize = if (fe.opts.progressive) 2 else 1;
    // Single-section frames are exactly the num_groups == 1 && np == 1
    // shape (toc.numTocEntries); progressive single-group frames still
    // carry the 2 + ndc + np TOC entries with empty pass sections.
    const is_small = fe.fd.num_groups == 1 and num_passes == 1;
    const num_toc_entries = toc_mod.numTocEntries(fe.fd.num_groups, fe.fd.num_dc_groups, num_passes);
    var sections: std.ArrayList(BitWriter) = .empty;
    defer {
        for (sections.items) |*sw| sw.deinit();
        sections.deinit(allocator);
    }
    try sections.resize(allocator, num_toc_entries);
    for (sections.items) |*sw| sw.* = BitWriter.init(allocator);

    const main_section = &sections.items[0];

    // DC global head: the patch dictionary (libjxl
    // PatchDictionaryEncoder::Encode goes first, before the dequant
    // matrices DC bit).
    if (phase) |ph| if (ph.found) {
        try ph.pd.encode(main_section);
    };

    // DC global: dequant DC (all-default bit, or the custom F16 values of
    // an XYB patch reference frame) + global tree + histograms + global
    // stream.
    if (fe.custom_dequant_dc) |dcq| {
        main_section.write(1, 0); // DequantMatrices DC custom
        for (dcq) |q| {
            try fields_ext.writeF16(q * 128.0, main_section);
        }
    } else {
        main_section.write(1, 1); // DequantMatrices DC all_default
    }
    main_section.write(1, 1); // has_tree

    // Tree histograms + tree tokens (6 contexts). The histogram parameters
    // follow the speed tier (libjxl HistogramParams::ForModular).
    // `tree_tokens_view` is a LIVE view of the encoder's list: the histogram
    // pass may adopt LZ77 output into the stream in place, and the token
    // write below must then serialize the adopted list — a copy taken here
    // would keep pointing at the freed original (the latent double-free of
    // the LZ77-adoption path; the stream views below are live aliases for
    // the same reason).
    const histo_params = fe.tier.histo;
    const tree_tokens_view: []std.ArrayList(ANSToken) = ansTokenView(&fe.tree_tokens)[0..1];
    var tree_code = enc_ans.EntropyEncodingData.init(allocator);
    defer tree_code.deinit();
    {
        const t_tree = stageStart();
        defer stageEndRss("wf:histo_tree", t_tree);
        _ = try stream.buildHistograms(allocator, &histo_params, ma.kNumTreeContexts, tree_tokens_view, &tree_code, main_section);
    }
    {
        const t = stageStart();
        defer stageEnd("wf:tok_tree", t);
        _ = try stream.writeTokens(allocator, tree_tokens_view[0].items, &tree_code, 0, main_section);
    }
    // The tree tokens are dead now: every stream token list below is freed
    // right after its section is written, and this drops the tree's list
    // from the frame's peak the same way.
    fe.tree_tokens.clearAndFree(allocator);

    // Stream histograms over all streams' tokens — a LIVE view of the
    // encoder's lists (the FrameEncoder owns and frees them): the LZ77
    // adoption inside the histogram pass replaces whole streams in place,
    // and a copied view would dangle after the swap.
    const all_tokens: []std.ArrayList(ANSToken) = @as([*]std.ArrayList(ANSToken), @alignCast(@ptrCast(fe.tokens.items.ptr)))[0..fe.tokens.items.len];
    const t_histo = stageStart();
    {
        defer stageEndRss("wf:histo_streams", t_histo);
        var stream_code = enc_ans.EntropyEncodingData.init(allocator);
        defer stream_code.deinit();
        // The stream histograms carry the per-stream distance multipliers so the
        // RLE distance symbols match the decoder's special-distance table (the
        // tree token stream keeps a zero multiplier, like libjxl's
        // EncodeGlobalInfo).
        var stream_histo_params = histo_params;
        stream_histo_params.image_widths = fe.image_widths.items;
        _ = try stream.buildHistograms(allocator, &stream_histo_params, (fe.tree.items.len + 1) / 2, all_tokens, &stream_code, main_section);

        // Global stream: GroupHeader (with the frame transform list) + tokens.
        {
            var gh = stream.GroupHeader.init(allocator);
            defer gh.deinit();
            gh.use_global_tree = true;
            gh.wp_header = fe.global_wp_header;
            for (fe.global_transforms.items) |*t| {
                try gh.transforms.append(allocator, t.*);
            }
            try gh.write(main_section);
            const sid = stream.ModularStreamId.global().id(&fe.fd);
            {
                const t = stageStart();
                defer stageEnd("wf:tok_global", t);
                _ = try stream.writeTokens(allocator, all_tokens[sid].items, &stream_code, 0, main_section);
            }
        }
        fe.tokens.items[0].clearAndFree(allocator);

        if (!is_small) {
            // Group sections (DC groups at 1+g, AC groups after AC global);
            // empty streams write nothing, as libjxl's EncodeStream does.
            for (fe.group_streams.items) |*gs| {
                const sec = &sections.items[gs.section_index];
                var gh = stream.GroupHeader.init(allocator);
                defer gh.deinit();
                gh.use_global_tree = true;
                gh.wp_header = gs.wp_header;
                for (gs.transform_list.items) |*t| {
                    try gh.transforms.append(allocator, t.*);
                }
                try gh.write(sec);
                {
                    const t = stageStart();
                    defer stageEnd("wf:tok_groups", t);
                    _ = try stream.writeTokens(allocator, all_tokens[gs.stream_id].items, &stream_code, 0, sec);
                }
                // This group's tokens are in its section: release the list
                // right away — the streams after this one no longer coexist
                // with them (the peak of the section-writing phase drops
                // from all-streams' tokens to one stream's).
                fe.tokens.items[gs.stream_id].clearAndFree(allocator);
            }
        }
    }

    // Zero-pad every section (single-section images have nothing extra).
    for (sections.items) |*sw| {
        sw.zeroPadToByte();
    }

    // --- TOC + section bytes ---
    // `--group-order` (cjxl `--group_order=1`, libjxl `centerfirst`): the
    // center-first section permutation; sections are then emitted in
    // physical order (libjxl PermuteGroups moves the writers the same way).
    var permutation: ?[]u32 = null;
    defer if (permutation) |p| allocator.free(p);
    if (fe.opts.group_order) {
        permutation = try toc_mod.permuteGroups(
            allocator,
            fe.fd.xsize,
            fe.fd.ysize,
            fe.fd.group_dim,
            fe.fd.xsize_groups,
            fe.fd.num_groups,
            fe.fd.num_dc_groups,
            num_passes,
        );
    }
    if (permutation) |p| {
        // physical[permutation[i]] = logical[i]; sizes stay in the
        // physical (listed) order.
        var physical = try allocator.alloc(BitWriter, num_toc_entries);
        defer allocator.free(physical);
        for (0..num_toc_entries) |i| {
            physical[p[i]] = sections.items[i];
            sections.items[i] = BitWriter.init(allocator);
        }
        // (After takeBytes the physical writers end up empty, so the outer
        // `sections` defer — which now owns only fresh empty writers —
        // frees nothing twice.)
        const sizes = try allocator.alloc(u32, num_toc_entries);
        defer allocator.free(sizes);
        for (physical, 0..) |*sw, i| {
            sizes[i] = @intCast(sw.bitsWritten() / 8);
        }
        try toc_mod.writeTocWithPermutation(allocator, p, sizes, writer);
        {
            const t = stageStart();
            defer stageEnd("wf:copy", t);
            for (physical) |*sw| {
                const bytes = try sw.takeBytes();
                defer allocator.free(bytes);
                writer.writeBytes(bytes);
            }        }
    } else {
        const sizes = try allocator.alloc(u32, num_toc_entries);
        defer allocator.free(sizes);
        for (sections.items, 0..) |*sw, i| {
            sizes[i] = @intCast(sw.bitsWritten() / 8);
        }
        try toc_mod.writeToc(sizes, writer);
        {
            const t = stageStart();
            defer stageEnd("wf:copy", t);
            for (sections.items) |*sw| {
                const bytes = try sw.takeBytes();
                defer allocator.free(bytes);
                writer.writeBytes(bytes);
            }        }
    }
    writer.zeroPadToByte();
    stageEndRss("writeFrame", t_frame);
}
