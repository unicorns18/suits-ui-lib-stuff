//! L0: Pure POD ISA contracts, handle types, comptime ABI layout assertions,
//! and comptime reactive pointer-safety enforcement.
//! Zero imports above L0; zero file-scope mutable globals.

const std = @import("std");

pub const NONE: u32 = 0xFFFF_FFFF;
pub const DERIVED_SUB_BIT: u32 = 0x8000_0000;
pub const SUB_INDEX_MASK: u32 = 0x7FFF_FFFF;

pub const StateId = u32;
pub const MemoId = u32;
pub const EdgeId = u32;
pub const CallbackId = u16;
pub const ContextId = u16;
pub const StringId = u32;

/// Generational 32-bit node handle (`u24` slot index + `u8` generation).
pub const NodeHandle = packed struct(u32) {
    index: u24 = 0xFF_FFFF,
    gen: u8 = 0,

    pub const invalid: NodeHandle = .{ .index = 0xFF_FFFF, .gen = 0 };

    pub inline fn isValid(self: NodeHandle) bool {
        return self.index != 0xFF_FFFF;
    }
};

// ============================================================================
// Reactive Graph POD Structures (Exact C-ABI Layouts)
// ============================================================================

pub const StateKind = enum(u2) {
    store = 0,
    store_map_item = 1,
    derived = 2,
    query = 3,
};

pub const StateFlags = packed struct(u32) {
    kind: StateKind = .store,
    dirty_derived: bool = false,
    maybe_dirty_derived: bool = false,
    computing: bool = false, // Cycle detection trap for Derived evaluation
    alive: bool = false,
    mutated_in_pass: u2 = 0, // Re-entrant loop detector
    aux_slot: u20 = 0, // Direct O(1) DerivedIdx / QueryIdx (up to 1,048,575 entries, 0 extra RAM!)
    _reserved: u4 = 0,
};

/// 16 bytes (4 per 64-byte cache line).
pub const StateMeta = extern struct {
    version: u32,
    first_sub_edge: u32,
    generation: u32,
    flags: StateFlags,
};

/// 24 bytes: Intrusive bi-directional dependency edge in DepEdgePool.
/// Linked simultaneously in StateMeta's forward subscriber list (`next_state`/`prev_state`)
/// and MemoSlot/DerivedSlot's reverse cleanup list (`next_memo`).
pub const DepEdge = extern struct {
    state_id: u32,
    /// Low 31 bits = MemoId or DerivedId; bit 31 (`DERIVED_SUB_BIT`) = 1 if DerivedSlot.
    subscriber_id: u32,
    next_state: u32,
    prev_state: u32,
    next_memo: u32,
    last_epoch: u32,
};

pub const MemoFlags = packed struct(u16) {
    dirty_self: bool = false,
    maybe_dirty: bool = false, // Downstream of a potentially changed DerivedSlot
    dirty_child: bool = false,
    in_dirty_queue: bool = false,
    mounted: bool = false,
    has_aux: bool = false, // True only when owning Locals, ChangeCells, or QueryLeases
    keep_live: bool = false,
    executed_pass1: bool = false, // Detects infinite re-entrant builder mutation loops
    _reserved: u8 = 0,
};

/// 40 bytes exact (`@alignOf == 4`), identical layout across 64-bit native & wasm32.
/// Zero raw pointers.
pub const MemoSlot = extern struct {
    // Tree ownership & sibling reconciliation (16 B)
    parent_memo: u32,
    first_child_memo: u32,
    next_sibling_memo: u32,
    key_hash: u32,

    // Dependency tracking & epoch lifecycle (12 B)
    first_dep_edge: u32,
    epoch: u32,
    generation: u16,
    flags: MemoFlags,

    // Retained output & independent push re-execution (12 B)
    anchor_node: NodeHandle,
    arg_handle: u32, // Handle into ArgSlab (stores { byte_len: u16, context_id: u16 } + args)
    depth: u16,
    callback_id: u16,
};

/// 8 bytes: Per-MemoSlot lease on a deduplicated QueryCache entry.
pub const QueryLease = extern struct {
    query_slot: u32,
    next_lease: u32,
};

/// 8 bytes: Generation-validated DirtyQueue entry (safe against parent unmount during drain).
pub const DirtyQueueEntry = extern struct {
    memo_id: u32,
    expected_gen: u16,
    depth: u16,
};

// ============================================================================
// Retained Primitive & Rendering POD Structures (Data, Not Callbacks)
// ============================================================================

pub const WidgetKind = enum(u8) {
    root = 0,
    memo_anchor = 1,
    panel = 2,
    label = 3,
    button = 4,
    slider = 5,
    image = 6,
};

pub const LayoutAxis = enum(u8) {
    vertical = 0,
    horizontal = 1,
    z_stack = 2,
};

pub const NodeFlags = packed struct(u8) {
    mounted: bool = false,
    layout_boundary: bool = false,
    clips_children: bool = false,
    interactive: bool = false,
    _pad: u4 = 0,
};

/// 8 bytes compact retained primitive header (8 nodes per 64-byte cache line; 0 padding bytes).
pub const CompactNode = extern struct {
    depth: u16,
    flags: NodeFlags,
    kind: WidgetKind,
    payload_id: u32,
};

pub const VisualStateMask = packed struct(u8) {
    hovered: bool = false,
    active: bool = false,
    focused: bool = false,
    disabled: bool = false,
    _pad: u4 = 0,
};

pub const VisualFlags = packed struct(u8) {
    is_layer: bool = false,
    has_clip: bool = false,
    has_anim: bool = false,
    hidden: bool = false,
    adaptive_theme: bool = false,
    has_border_or_radius: bool = false, // 0 => skips cold `node_border` load on 95% of widgets!
    _pad: u2 = 0,
};

/// 16 bytes per node in VisualTable.
pub const VisualSlot = extern struct {
    style_id: u16,
    state_mask: VisualStateMask,
    flags: VisualFlags,
    bg_override: u32,
    fg_override: u32,
    gpu_slot: u32,
};

pub const PrimKind = enum(u4) {
    rect = 0,
    text_glyph = 1,
    image = 2,
    curve = 3,
    layer_quad = 4,
};

/// 32 bytes GPU SSBO primitive (2 primitives per 64-byte cache line).
pub const GpuPrimitive = extern struct {
    rect: [4]f32,
    color_rgba8: u32,
    aux0: u32,
    aux1: u32,
    meta: u32,
};

/// 64 bytes closed-form GPU spring/keyframe animation slot (1 per cache line).
pub const GpuAnimSlot = extern struct {
    from_val: [4]f32,
    to_val: [4]f32,
    init_vel: [4]f32,
    t_start: f32,
    param_a: f32,
    param_b: f32,
    kind_prop: u32,
};

/// Unified immediate-mode widget configuration POD (by-value, C-ABI mirrorable).
pub const BoxArgs = struct {
    id: u64 = 0, // Optional explicit local key; 0 = deterministic auto-sequence
    width: f32 = 0, // 0 = auto-content
    height: f32 = 0,
    padding: f32 = 0,
    gap: f32 = 0,
    axis: LayoutAxis = .vertical,
    corner_radius: f32 = 0,
    border_width: f32 = 0,
    bg_rgba8: u32 = 0,
    fg_rgba8: u32 = 0xFFFF_FFFF,
    border_rgba8: u32 = 0,
    text: []const u8 = "",
    value: f32 = 0,
    min_value: f32 = 0,
    max_value: f32 = 1,
    image_id: u32 = 0,
    layout_boundary: bool = false,
};

pub const WidgetResponse = extern struct {
    node: NodeHandle = NodeHandle.invalid,
    clicked: bool = false,
    hovered: bool = false,
    active: bool = false,
    changed: bool = false,
    value: f32 = 0,
};

pub const FrameMode = enum(u8) {
    mode0_sleep = 0, // 0 state changes, 0 interactions, 0 animations -> OS sleep (0 us)
    mode1_fast_visual = 1, // Hover/active/scroll/GPU-spring only -> skips UI builders & layout
    mode2_reactive_ui = 2, // Dirty MemoSlots executed -> incremental layout -> @ctz GPU pack
};

pub const FrameStats = extern struct {
    mode: FrameMode = .mode0_sleep,
    passes_executed: u8 = 0,
    memos_executed: u32 = 0,
    memos_skipped_clean: u32 = 0,
    layout_nodes_solved: u32 = 0,
    primitives_packed: u32 = 0,
    packed_dense_path: bool = false,
};

// ============================================================================
// Comptime ABI Size & Alignment Assertions
// ============================================================================
comptime {
    std.debug.assert(@sizeOf(NodeHandle) == 4);
    std.debug.assert(@sizeOf(StateMeta) == 16 and @alignOf(StateMeta) == 4);
    std.debug.assert(@sizeOf(DepEdge) == 24 and @alignOf(DepEdge) == 4);
    std.debug.assert(@sizeOf(MemoSlot) == 40 and @alignOf(MemoSlot) == 4);
    std.debug.assert(@sizeOf(QueryLease) == 8 and @alignOf(QueryLease) == 4);
    std.debug.assert(@sizeOf(DirtyQueueEntry) == 8 and @alignOf(DirtyQueueEntry) == 4);
    std.debug.assert(@sizeOf(CompactNode) == 8 and @alignOf(CompactNode) == 4);
    std.debug.assert(@sizeOf(VisualSlot) == 16 and @alignOf(VisualSlot) == 4);
    std.debug.assert(@sizeOf(GpuPrimitive) == 32 and @alignOf(GpuPrimitive) == 4);
    std.debug.assert(@sizeOf(GpuAnimSlot) == 64 and @alignOf(GpuAnimSlot) == 4);
}

// ============================================================================
// Comptime Reactive Value & Memo Capture Safety (Section 3.3)
// ============================================================================

/// Returns true iff `T` is safe to store inside reactive `Store(T)`, `StoreMap(Id, T)`,
/// `Local(T)`, `Derived(T)`, or `Query` keys.
/// Rejects raw mutable pointers (`*T`, `[]T`, `[*]T`, `[*c]T`, `*anyopaque`) at any depth.
/// Permits immutable asset pointers/slices (`[]const u8`, `*const Font`) iff the target
/// type itself contains no mutable pointers.
pub fn isReactiveSafe(comptime T: type) bool {
    return isReactiveSafeDepth(T, 0);
}

fn isReactiveSafeDepth(comptime T: type, comptime depth: usize) bool {
    if (depth > 32) return false;
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void, .vector => true,
        .@"opaque", .@"fn", .frame, .@"anyframe" => false,
        .pointer => |ptr| {
            if (ptr.size == .c) return false;
            if (!ptr.attrs.@"const") return false;
            if (ptr.attrs.@"volatile") return false;
            if (@typeInfo(ptr.child) == .@"opaque") return false;
            return isReactiveSafeDepth(ptr.child, depth + 1);
        },
        .array => |arr| isReactiveSafeDepth(arr.child, depth + 1),
        .optional => |opt| isReactiveSafeDepth(opt.child, depth + 1),
        .@"struct" => |st| {
            for (st.field_types) |FT| {
                if (!isReactiveSafeDepth(FT, depth + 1)) return false;
            }
            return true;
        },
        .@"union" => |un| {
            for (un.field_types) |FT| {
                if (!isReactiveSafeDepth(FT, depth + 1)) return false;
            }
            return true;
        },
        else => false,
    };
}

pub fn validateReactiveState(comptime T: type) void {
    if (!comptime isReactiveSafe(T)) {
        @compileError("Reactive state type '" ++ @typeName(T) ++ "' contains mutable or opaque pointers; store strongly-typed entity IDs instead.");
    }
}

/// Validates `Args` passed to `ui.memo(key, fn, args)`.
/// Allows reactive-safe PODs/IDs/const-slices AND pointers to explicit store containers
/// (`pub const is_ui_store_container = true;`), while rejecting untracked mutable pointers
/// to domain structs (e.g. `*Clip`).
pub fn isMemoArgsSafe(comptime T: type) bool {
    return isMemoArgsSafeDepth(T, 0);
}

fn isMemoArgsSafeDepth(comptime T: type, comptime depth: usize) bool {
    if (depth > 16) return false;
    if (isReactiveSafe(T)) return true;
    return switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.size != .one) return false;
            const Child = ptr.child;
            if (@typeInfo(Child) == .@"struct" and @hasDecl(Child, "is_ui_store_container")) {
                return @field(Child, "is_ui_store_container") == true;
            }
            return false;
        },
        .@"struct" => |st| {
            for (st.field_types) |FT| {
                if (!isMemoArgsSafeDepth(FT, depth + 1)) return false;
            }
            return true;
        },
        .optional => |opt| isMemoArgsSafeDepth(opt.child, depth + 1),
        else => false,
    };
}

pub fn validateMemoArgs(comptime Args: type) void {
    if (!comptime isMemoArgsSafe(Args)) {
        @compileError("ui.memo Args '" ++ @typeName(Args) ++ "' contains raw mutable pointers to untracked data. Pass entity IDs + a container marked `pub const is_ui_store_container = true;`.");
    }
}

/// Fast value equality for `Store.set` / `StoreMap.put` / `Derived` cutoff.
/// Checks pointer+length equality first on slices (`[]const u8`) before comparing bytes.
pub fn reactiveEql(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => a == b,
        .vector => @reduce(.And, a == b),
        .void => true,
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (a.len != b.len) return false;
                if (a.ptr == b.ptr) return true;
                if (ptr.child == u8) return std.mem.eql(u8, a, b);
                for (a, b) |ai, bi| {
                    if (!reactiveEql(ptr.child, ai, bi)) return false;
                }
                return true;
            },
            .one, .many => a == b,
            .c => unreachable,
        },
        .optional => {
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            return reactiveEql(@typeInfo(T).optional.child, a.?, b.?);
        },
        .array => |arr| {
            if (arr.child == u8) return std.mem.eql(u8, &a, &b);
            for (a, b) |ai, bi| {
                if (!reactiveEql(arr.child, ai, bi)) return false;
            }
            return true;
        },
        .@"struct" => |st| {
            inline for (st.field_names, st.field_types) |fname, FT| {
                if (!reactiveEql(FT, @field(a, fname), @field(b, fname))) return false;
            }
            return true;
        },
        .@"union" => |un| {
            if (un.tag_type) |_| {
                const tag_a = std.meta.activeTag(a);
                const tag_b = std.meta.activeTag(b);
                if (tag_a != tag_b) return false;
                inline for (un.field_names, un.field_types) |fname, FT| {
                    if (std.mem.eql(u8, @tagName(tag_a), fname)) {
                        return reactiveEql(FT, @field(a, fname), @field(b, fname));
                    }
                }
                return true;
            }
            return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
        },
        else => std.meta.eql(a, b),
    };
}
