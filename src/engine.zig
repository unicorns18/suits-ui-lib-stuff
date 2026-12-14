//! L6: Canonical Hybrid Immediate/Retained UI Engine, User-Facing `UI` Builder API,
//! 3-Mode Frame Loop, SoA Retained Primitives, Separate Layout/Paint Invalidation,
//! and Stable C ABI Surface (`include/suit.h`).

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const memory = @import("memory.zig");
const state = @import("state.zig");

pub const MemoTrampolineFn = *const fn (ui: *UI, raw_args: ?*const anyopaque) callconv(.c) void;

/// Typed payload tables (SoA / DOD — zero function pointers per widget!).
pub const PanelPayload = struct {
    width: f32 = 0,
    height: f32 = 0,
    padding: f32 = 0,
    gap: f32 = 0,
    axis: types.LayoutAxis = .vertical,
};

pub const LabelPayload = struct {
    text_ptr: usize = 0, // O(1) pointer+len fast-hit skips hashing on 99% of steady-state rebuilds!
    text_hash: u64 = 0,
    text_len: u32 = 0,
    measured_w: f32 = 0,
    measured_h: f32 = 0,
};

pub const ButtonPayload = struct {
    text_ptr: usize = 0,
    text_hash: u64 = 0,
    text_len: u32 = 0,
    width: f32 = 0,
    height: f32 = 0,
};

pub const SliderPayload = struct {
    value: f32 = 0,
    min_value: f32 = 0,
    max_value: f32 = 1,
    width: f32 = 0,
    height: f32 = 0,
};

/// 16 B: Doubly-linked child links -> strictly O(1) unmount in `destroyNode`!
pub const NodeTreeLinks = struct {
    parent_node: u32 = types.NONE,
    first_child: u32 = types.NONE,
    prev_sibling: u32 = types.NONE,
    next_sibling: u32 = types.NONE,
};

/// 12 B: Read-only steady-state memo ownership & reconciliation link!
/// Packs `kind (4b) | local_key (28b)` into 1 u32 -> 1 single 32-bit compare in `reconcileNode`,
/// ZERO writes on steady-state widget diffs, and O(dead_nodes) trailing unmount!
pub const NodeMemoLinks = struct {
    owner_memo: types.MemoId = types.NONE,
    next_in_memo: u32 = types.NONE,
    kind_and_key: u32 = 0,
};

/// 8 B: Cold pre-quantized Q12 radius/border style (NEVER loaded unless `VisualFlags.has_border_or_radius`!).
pub const NodeBorderPacked = struct {
    r_bw_q12: u32 = 0,
    border_rgba8: u32 = 0,
};

pub fn QueryResult(comptime T: type) type {
    return union(enum) {
        loading,
        ready: T,
        failed: u32,
    };
}

/// Active MemoSlot execution frame on the builder stack.
const MemoExecFrame = struct {
    memo_id: types.MemoId,
    scope: state.ActiveScope,
    prev_context_id: types.ContextId,
    prev_parent_node: u32,
    child_memo_cursor: u32,
    child_memo_prev: u32,
    node_cursor: u32,
    node_prev: u32,
    auto_seq: u32 = 0,
    local_seq: u32 = 0,
    visited_existing_children: u32 = 0, // Pigeonhole O(1) skip of sweepUnvisitedChildMemos even on full reorder!
    pre_existing_children: u32 = 0,
};

/// Top-level Engine context (1 per OS Window / UI instance; zero file-scope mutable globals).
pub const Engine = struct {
    allocator: std.mem.Allocator,
    core: state.ReactiveCore,
    frame_arena: memory.FrameBumpArena,

    // Callback registry (`u16` index -> trampoline; pre-reserved + 1-slot L1 register cache!)
    callbacks: []MemoTrampolineFn,
    callback_count: u16 = 0,
    last_cb_addr: usize = 0,
    last_cb_id: types.CallbackId = 0,
    callback_lookup: std.AutoHashMapUnmanaged(usize, types.CallbackId) = .{},

    // Retained data-oriented SoA node & visual tables
    nodes: memory.FixedPool(types.CompactNode),
    node_gen_alive: []u8, // 1 B/node: Bit 7 = alive, bits 0..6 = gen (1..127)
    node_tree: []NodeTreeLinks, // 16 B/node: O(1) doubly-linked parent/sibling links
    node_memo: []NodeMemoLinks, // 12 B/node: read-only steady-state cursor links
    node_border: []NodeBorderPacked, // 8 B/node: cold pre-quantized Q12 radius/border
    memo_first_node: []u32,
    visuals: []types.VisualSlot,
    world_rects: [][4]f32,
    gpu_primitives: []types.GpuPrimitive,

    // Typed widget payload pools (right-sized; zero per-widget callbacks!)
    panels: memory.FixedPool(PanelPayload),
    labels: memory.FixedPool(LabelPayload),
    buttons: memory.FixedPool(ButtonPayload),
    sliders: memory.FixedPool(SliderPayload),

    // Independent subsystem invalidation bitsets (Section 9)
    dirty_layout: memory.HierarchicalBitset,
    dirty_paint: memory.HierarchicalBitset,

    // Simulated immediate-mode interaction trigger for frame step / testing
    clicked_node: types.NodeHandle = types.NodeHandle.invalid,
    slider_input_node: types.NodeHandle = types.NodeHandle.invalid,
    slider_input_val: f32 = 0,
    active_gpu_anims: u32 = 0,

    // Implicit Root MemoSlot (`memo_id == 0`)
    root_memo_id: types.MemoId = types.NONE,

    pub const Config = struct {
        max_states: usize = 16_384,
        max_memos: usize = 8_192,
        max_dep_edges: usize = 32_768,
        max_nodes: usize = 16_384,
        frame_scratch_bytes: usize = 256 * 1024,
    };

    pub fn init(allocator: std.mem.Allocator, cfg: Config) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);

        var core = try state.ReactiveCore.init(allocator, .{
            .max_states = cfg.max_states,
            .max_memos = cfg.max_memos,
            .max_dep_edges = cfg.max_dep_edges,
            .max_locals = @min(cfg.max_memos, 4_096),
        });
        errdefer core.deinit();

        const scratch_bytes = @max(cfg.frame_scratch_bytes, cfg.max_memos * @sizeOf(types.MemoId) + 4096);
        var frame_arena = try memory.FrameBumpArena.init(allocator, scratch_bytes);
        errdefer frame_arena.deinit(allocator);

        const callbacks = try allocator.alloc(MemoTrampolineFn, 1024);
        errdefer allocator.free(callbacks);

        var callback_lookup: std.AutoHashMapUnmanaged(usize, types.CallbackId) = .{};
        errdefer callback_lookup.deinit(allocator);
        try callback_lookup.ensureTotalCapacity(allocator, 64); // Zero alloc even on Cold Mount!

        var nodes = try memory.FixedPool(types.CompactNode).init(allocator, cfg.max_nodes);
        errdefer nodes.deinit(allocator);

        const node_gen_alive = try allocator.alloc(u8, cfg.max_nodes);
        errdefer allocator.free(node_gen_alive);
        @memset(node_gen_alive, 1);

        const node_tree = try allocator.alloc(NodeTreeLinks, cfg.max_nodes);
        errdefer allocator.free(node_tree);
        @memset(node_tree, .{});

        const node_memo = try allocator.alloc(NodeMemoLinks, cfg.max_nodes);
        errdefer allocator.free(node_memo);
        @memset(node_memo, .{});

        const node_border = try allocator.alloc(NodeBorderPacked, cfg.max_nodes);
        errdefer allocator.free(node_border);
        @memset(node_border, .{});

        const memo_first_node = try allocator.alloc(u32, cfg.max_memos);
        errdefer allocator.free(memo_first_node);
        @memset(memo_first_node, types.NONE);

        const visuals = try allocator.alloc(types.VisualSlot, cfg.max_nodes);
        errdefer allocator.free(visuals);
        @memset(visuals, .{
            .style_id = 0,
            .state_mask = .{},
            .flags = .{},
            .bg_override = 0,
            .fg_override = 0xFFFF_FFFF,
            .gpu_slot = 0,
        });

        const world_rects = try allocator.alloc([4]f32, cfg.max_nodes);
        errdefer allocator.free(world_rects);
        @memset(world_rects, .{ 0, 0, 0, 0 });

        const gpu_primitives = try allocator.alloc(types.GpuPrimitive, cfg.max_nodes);
        errdefer allocator.free(gpu_primitives);
        @memset(gpu_primitives, .{ .rect = .{ 0, 0, 0, 0 }, .color_rgba8 = 0, .aux0 = 0, .aux1 = 0, .meta = 0 });

        // Right-size payload pools (~50% of max_nodes each since every node is only 1 kind; +256 headroom)
        const payload_cap = @min(cfg.max_nodes, (cfg.max_nodes / 2) + 256);
        var panels = try memory.FixedPool(PanelPayload).init(allocator, payload_cap);
        errdefer panels.deinit(allocator);
        var labels = try memory.FixedPool(LabelPayload).init(allocator, payload_cap);
        errdefer labels.deinit(allocator);
        var buttons = try memory.FixedPool(ButtonPayload).init(allocator, payload_cap);
        errdefer buttons.deinit(allocator);
        var sliders = try memory.FixedPool(SliderPayload).init(allocator, payload_cap);
        errdefer sliders.deinit(allocator);

        var dirty_layout = try memory.HierarchicalBitset.init(allocator, cfg.max_nodes);
        errdefer dirty_layout.deinit(allocator);
        var dirty_paint = try memory.HierarchicalBitset.init(allocator, cfg.max_nodes);
        errdefer dirty_paint.deinit(allocator);

        self.* = .{
            .allocator = allocator,
            .core = core,
            .frame_arena = frame_arena,
            .callbacks = callbacks,
            .callback_lookup = callback_lookup,
            .nodes = nodes,
            .node_gen_alive = node_gen_alive,
            .node_tree = node_tree,
            .node_memo = node_memo,
            .node_border = node_border,
            .memo_first_node = memo_first_node,
            .visuals = visuals,
            .world_rects = world_rects,
            .gpu_primitives = gpu_primitives,
            .panels = panels,
            .labels = labels,
            .buttons = buttons,
            .sliders = sliders,
            .dirty_layout = dirty_layout,
            .dirty_paint = dirty_paint,
        };

        const root_node_idx = try self.nodes.acquire();
        self.nodes.items[root_node_idx] = .{
            .depth = 0,
            .flags = .{ .mounted = true, .layout_boundary = true },
            .kind = .root,
            .payload_id = types.NONE,
        };
        self.node_gen_alive[root_node_idx] = 0x80 | 1;
        self.node_memo[root_node_idx] = .{ .owner_memo = 0 };
        self.world_rects[root_node_idx] = .{ 0, 0, 3840, 2160 };

        const root_memo = try self.core.memos.acquire();
        self.core.memos.items[root_memo] = .{
            .parent_memo = types.NONE,
            .first_child_memo = types.NONE,
            .next_sibling_memo = types.NONE,
            .key_hash = 0,
            .first_dep_edge = types.NONE,
            .epoch = 0,
            .generation = 1,
            .flags = .{ .mounted = true, .dirty_self = true },
            .anchor_node = .{ .index = @intCast(root_node_idx), .gen = 1 },
            .arg_handle = types.NONE,
            .depth = 0,
            .callback_id = 0,
        };
        self.root_memo_id = root_memo;
        self.core.markMemoDirty(root_memo);

        return self;
    }

    pub fn deinit(self: *Engine) void {
        const alloc = self.allocator;
        self.callback_lookup.deinit(alloc);
        self.dirty_paint.deinit(alloc);
        self.dirty_layout.deinit(alloc);
        self.sliders.deinit(alloc);
        self.buttons.deinit(alloc);
        self.labels.deinit(alloc);
        self.panels.deinit(alloc);
        alloc.free(self.gpu_primitives);
        alloc.free(self.world_rects);
        alloc.free(self.visuals);
        alloc.free(self.memo_first_node);
        alloc.free(self.node_border);
        alloc.free(self.node_memo);
        alloc.free(self.node_tree);
        alloc.free(self.node_gen_alive);
        self.nodes.deinit(alloc);
        alloc.free(self.callbacks);
        self.frame_arena.deinit(alloc);
        self.core.deinit();
        alloc.destroy(self);
    }

    pub inline fn registerCallback(self: *Engine, fn_ptr: MemoTrampolineFn) !types.CallbackId {
        const key = @intFromPtr(fn_ptr);
        if (key == self.last_cb_addr) return self.last_cb_id;
        return self.registerCallbackSlow(fn_ptr, key);
    }

    fn registerCallbackSlow(self: *Engine, fn_ptr: MemoTrampolineFn, key: usize) !types.CallbackId {
        if (self.callback_lookup.get(key)) |existing| {
            self.last_cb_addr = key;
            self.last_cb_id = existing;
            return existing;
        }
        if (self.callback_count >= self.callbacks.len) return error.CallbackRegistryFull;
        const id = self.callback_count;
        self.callback_count += 1;
        self.callbacks[id] = fn_ptr;
        try self.callback_lookup.put(self.allocator, key, id);
        self.last_cb_addr = key;
        self.last_cb_id = id;
        return id;
    }

    pub inline fn setNodeHovered(self: *Engine, handle: types.NodeHandle, hovered: bool) void {
        if (!self.isValidNode(handle)) return;
        const idx = handle.index;
        if (self.visuals[idx].state_mask.hovered != hovered) {
            self.visuals[idx].state_mask.hovered = hovered;
            self.dirty_paint.set(idx);
        }
    }

    pub fn clickNode(self: *Engine, handle: types.NodeHandle) void {
        if (!self.isValidNode(handle)) return;
        self.clicked_node = handle;
        const owner = self.node_memo[handle.index].owner_memo;
        if (owner != types.NONE) {
            self.core.markMemoDirty(owner);
        }
    }

    pub inline fn isNodeAlive(self: *const Engine, idx: u32) bool {
        return (self.node_gen_alive[idx] & 0x80) != 0;
    }

    pub inline fn isValidNode(self: *const Engine, handle: types.NodeHandle) bool {
        if (!handle.isValid() or handle.index >= self.nodes.high_water) return false;
        const ga = self.node_gen_alive[handle.index];
        return ga == (@as(u8, 0x80) | (handle.gen & 0x7F));
    }

    // ========================================================================
    // 3-Mode Frame Execution Lifecycle (Zero Per-Frame Heap Allocations!)
    // ========================================================================

    pub inline fn stepFrame(self: *Engine, comptime rootFn: anytype, root_arg: anytype) types.FrameStats {
        if (self.core.mailbox.isEmpty() and
            !self.core.scheduler.hasPending(self.core.scheduler.active_write_queue) and
            !self.dirty_layout.isAnySet() and
            !self.dirty_paint.isAnySet() and
            self.active_gpu_anims == 0)
        {
            return .{ .mode = .mode0_sleep };
        }

        const Wrapper = struct {
            fn call(ui: *UI, opaque_arg: ?*const anyopaque) void {
                const ArgT = @TypeOf(root_arg);
                if (@sizeOf(ArgT) == 0) {
                    rootFn(ui);
                } else {
                    const typed_ptr: *const ArgT = @ptrCast(@alignCast(opaque_arg.?));
                    rootFn(ui, typed_ptr.*);
                }
            }
        };
        const arg_ptr: ?*const anyopaque = if (@sizeOf(@TypeOf(root_arg)) == 0) null else @ptrCast(&root_arg);
        return self.stepFrameErased(Wrapper.call, arg_ptr);
    }

    pub fn stepFrameErased(
        self: *Engine,
        root_trampoline: *const fn (*UI, ?*const anyopaque) void,
        root_arg_ptr: ?*const anyopaque,
    ) types.FrameStats {
        var stats = types.FrameStats{};

        // [1] Drain MainThreadMailbox (1 plain acquire load if empty -> 0 atomic locks!)
        _ = self.core.drainMailbox();

        // [2] Check 3-Mode gate:
        const has_dirty_memos = self.core.scheduler.hasPending(self.core.scheduler.active_write_queue);
        const has_dirty_layout = self.dirty_layout.isAnySet();
        const has_dirty_paint = self.dirty_paint.isAnySet();

        if (!has_dirty_memos and !has_dirty_layout and !has_dirty_paint and self.active_gpu_anims == 0) {
            stats.mode = .mode0_sleep;
            return stats;
        }

        if (!has_dirty_memos and !has_dirty_layout) {
            stats.mode = .mode1_fast_visual;
            self.packDirtyPrimitives(&stats);
            return stats;
        }

        // [3] MODE 2: Top-down Depth-Bucketed Dirty MemoSlot Execution (Max 2 Passes, 0 heap allocs!)
        self.frame_arena.reset();
        stats.mode = .mode2_reactive_ui;
        defer {
            self.clicked_node = types.NodeHandle.invalid;
            self.slider_input_node = types.NodeHandle.invalid;
        }

        const pass1_buf: [*]types.MemoId = @ptrCast(@alignCast(self.frame_arena.buf.ptr));
        const pass1_cap: usize = self.frame_arena.buf.len / @sizeOf(types.MemoId);
        var pass1_len: usize = 0;

        var ui = UI.init(self);
        ui.stats_ptr = &stats;

        var pass: u2 = 1;
        while (pass <= 2) : (pass += 1) {
            const read_q = self.core.scheduler.active_write_queue;
            if (!self.core.scheduler.hasPending(read_q)) break;

            // Lazy Pass-2 loop protection: ONLY mark `executed_pass1` when Pass 2 actually fires (<0.1% of frames)!
            if (pass == 2) {
                for (pass1_buf[0..pass1_len]) |mid| {
                    if (mid < self.core.memos.high_water) {
                        self.core.memos.items[mid].flags.executed_pass1 = true;
                    }
                }
            }

            self.core.scheduler.active_write_queue = ~read_q;
            self.core.current_build_pass = pass;
            stats.passes_executed += 1;

            self.drainDirtyQueuePass(&ui, read_q, pass, root_trampoline, root_arg_ptr, &stats, pass1_buf, pass1_cap, &pass1_len);
        }
        self.core.current_build_pass = 0;

        if (stats.passes_executed == 2) {
            for (pass1_buf[0..pass1_len]) |mid| {
                if (mid < self.core.memos.high_water) {
                    self.core.memos.items[mid].flags.executed_pass1 = false;
                }
            }
        }

        // [4] Incremental Layout Solve (ONLY if dirty_layout != 0)
        if (self.dirty_layout.isAnySet()) {
            self.solveDirtyLayout(&stats);
        }

        // [5] Hybrid @ctz Bitset / >80% Dense Primitive Packing (ONLY if dirty_paint != 0)
        if (self.dirty_paint.isAnySet()) {
            self.packDirtyPrimitives(&stats);
        }

        return stats;
    }

    fn drainDirtyQueuePass(
        self: *Engine,
        ui: *UI,
        q_idx: u1,
        pass: u2,
        root_trampoline: *const fn (*UI, ?*const anyopaque) void,
        root_arg_ptr: ?*const anyopaque,
        stats: *types.FrameStats,
        pass1_buf: [*]types.MemoId,
        pass1_cap: usize,
        pass1_len: *usize,
    ) void {
        const pq = &self.core.scheduler.queues[q_idx];
        while (pq.non_empty_mask != 0) {
            const d: usize = @ctz(pq.non_empty_mask);
            const bit: u32 = @as(u32, 1) << @intCast(d);
            pq.non_empty_mask &= ~bit;

            if ((pq.overflow_mask & bit) == 0) {
                const len = pq.fast_lens[d];
                pq.fast_lens[d] = 0;
                const entries = pq.fast_buckets[d][0..len];

                for (entries) |entry| {
                    if (entry.memo_id >= self.core.memos.high_water) continue;
                    const slot = &self.core.memos.items[entry.memo_id];
                    slot.flags.in_dirty_queue = false;
                    if (!slot.flags.mounted or slot.generation != entry.expected_gen) continue;
                    self.dispatchDirtyMemo(ui, entry.memo_id, pass, root_trampoline, root_arg_ptr, stats, pass1_buf, pass1_cap, pass1_len);
                }
            } else {
                pq.overflow_mask &= ~bit;
                if (pq.overflow_mask == 0) {
                    var it = pq.overflow_bitset.drain();
                    while (it.next()) |mid| {
                        if (mid >= self.core.memos.high_water) continue;
                        const slot = &self.core.memos.items[mid];
                        slot.flags.in_dirty_queue = false;
                        if (!slot.flags.mounted) continue;
                        self.dispatchDirtyMemo(ui, mid, pass, root_trampoline, root_arg_ptr, stats, pass1_buf, pass1_cap, pass1_len);
                    }
                } else {
                    var l0 = pq.overflow_bitset.l0_summary;
                    while (l0 != 0) {
                        const g = @ctz(l0);
                        l0 &= l0 - 1;
                        var l1 = pq.overflow_bitset.l1_groups[g];
                        while (l1 != 0) {
                            const w_off = @ctz(l1);
                            l1 &= l1 - 1;
                            const w_idx = (g << 6) + w_off;
                            var w = pq.overflow_bitset.l2_words[w_idx];
                            while (w != 0) {
                                const b_off = @ctz(w);
                                w &= w - 1;
                                const mid: u32 = @intCast((w_idx << 6) + b_off);
                                if (mid >= self.core.memos.high_water) continue;
                                const slot = &self.core.memos.items[mid];
                                const slot_b: usize = @min(@as(usize, slot.depth), state.MAX_DEPTH_BUCKETS - 1);
                                if (slot_b != d) continue;
                                pq.overflow_bitset.clearBit(mid);
                                slot.flags.in_dirty_queue = false;
                                if (!slot.flags.mounted) continue;
                                self.dispatchDirtyMemo(ui, mid, pass, root_trampoline, root_arg_ptr, stats, pass1_buf, pass1_cap, pass1_len);
                            }
                        }
                    }
                }
            }
        }
    }

    inline fn dispatchDirtyMemo(
        self: *Engine,
        ui: *UI,
        memo_id: types.MemoId,
        pass: u2,
        root_trampoline: *const fn (*UI, ?*const anyopaque) void,
        root_arg_ptr: ?*const anyopaque,
        stats: *types.FrameStats,
        pass1_buf: [*]types.MemoId,
        pass1_cap: usize,
        pass1_len: *usize,
    ) void {
        const slot = &self.core.memos.items[memo_id];
        if (!slot.flags.dirty_self and slot.flags.maybe_dirty) {
            self.reconcileMemoDerivedDeps(ui, memo_id);
            slot.flags.maybe_dirty = false;
        }
        if (!slot.flags.dirty_self) return;

        if (pass == 1) {
            if (pass1_len.* < pass1_cap) {
                pass1_buf[pass1_len.*] = memo_id;
                pass1_len.* += 1;
            }
        }

        if (memo_id == self.root_memo_id) {
            ui.beginMemoExecution(self.root_memo_id, 0, slot.anchor_node.index);
            root_trampoline(ui, root_arg_ptr);
            ui.endMemoExecution();
            stats.memos_executed += 1;
        } else {
            const arg_info = self.core.arg_slab.read(slot.arg_handle);
            const cb = self.callbacks[slot.callback_id];
            const raw_ptr: ?*const anyopaque = if (arg_info.bytes.len == 0) null else @ptrCast(arg_info.bytes.ptr);
            ui.beginMemoExecution(memo_id, arg_info.context_id, slot.anchor_node.index);
            cb(ui, raw_ptr);
            ui.endMemoExecution();
            stats.memos_executed += 1;
        }
    }

    pub fn reconcileMemoDerivedDeps(self: *Engine, ui: *UI, memo_id: types.MemoId) void {
        var edge_id = self.core.memos.items[memo_id].first_dep_edge;
        while (edge_id != types.NONE) {
            const sid = self.core.edges.items[edge_id].state_id;
            const flags = self.core.states.items[sid].flags;
            if (flags.kind == .derived) {
                self.reconcileDerivedIdx(ui, flags.aux_slot);
            }
            edge_id = self.core.edges.items[edge_id].next_memo;
        }
    }

    fn reconcileDerivedIdx(self: *Engine, ui: *UI, d_idx: u32) void {
        const d_entry = &self.core.derived_entries[d_idx];
        const d_meta = &self.core.states.items[d_entry.state_id];
        if (!d_meta.flags.dirty_derived and d_meta.flags.maybe_dirty_derived) {
            var e = d_entry.first_dep_edge;
            while (e != types.NONE) {
                const up_sid = self.core.edges.items[e].state_id;
                const up_flags = self.core.states.items[up_sid].flags;
                if (up_flags.kind == .derived) {
                    self.reconcileDerivedIdx(ui, up_flags.aux_slot);
                }
                e = self.core.edges.items[e].next_memo;
            }
            d_meta.flags.maybe_dirty_derived = false;
        }
        if (d_meta.flags.dirty_derived) {
            if (d_entry.eval_fn) |efn| {
                efn(@ptrCast(ui), d_idx);
            }
        }
    }

    /// Recursively unmounts a MemoSlot subtree in strictly O(subtree_size) time:
    /// - Internal widgets skip sibling tree unlinking since their owning `anchor_node` is unlinked as one unit!
    /// - Zero dead-node pollution of `dirty_paint` bitset (clears `gpu_primitives[gpu_slot]` directly!).
    pub fn unmountMemoSubtree(self: *Engine, memo_id: types.MemoId) void {
        const slot = &self.core.memos.items[memo_id];
        if (!slot.flags.mounted) return;

        // 1. Recursively unmount all child MemoSlots first
        var child = slot.first_child_memo;
        while (child != types.NONE) {
            const next_sib = self.core.memos.items[child].next_sibling_memo;
            _ = self.core.child_memo_map.remove(state.makeChildMemoKey(memo_id, self.core.memos.items[child].key_hash));
            self.unmountMemoSubtree(child);
            child = next_sib;
        }
        slot.first_child_memo = types.NONE;
        self.core.memo_child_count[memo_id] = 0;

        // 2. Unlink all reactive DepEdges in O(deps)
        if (slot.first_dep_edge != types.NONE) {
            self.core.unlinkAllDeps(&slot.first_dep_edge);
        }

        // 3. Free captured ArgSlab bytes
        if (slot.arg_handle != types.NONE) {
            self.core.arg_slab.free(slot.arg_handle);
            slot.arg_handle = types.NONE;
        }

        // 4. Free Locals & QueryLeases if present
        if (slot.flags.has_aux) {
            if (self.core.memo_aux_map.fetchRemove(memo_id)) |kv| {
                var loc = kv.value.first_local;
                while (loc != types.NONE) {
                    const cell = &self.core.locals.items[loc];
                    const next_loc = cell.next_local;
                    if (cell.state_id != types.NONE) {
                        self.core.freeState(cell.state_id);
                    }
                    self.core.locals.release(loc);
                    loc = next_loc;
                }
                var lease_idx = kv.value.first_lease;
                while (lease_idx != types.NONE) {
                    const lease = self.core.leases.items[lease_idx];
                    if (lease.query_slot < self.core.query_count) {
                        const q = &self.core.queries[lease.query_slot];
                        if (q.ref_count > 0) {
                            q.ref_count -= 1;
                            if (q.ref_count == 0) {
                                q.cancel_gen +%= 1;
                            }
                        }
                    }
                    self.core.leases.release(lease_idx);
                    lease_idx = lease.next_lease;
                }
            }
        }

        // 5. Detached bulk teardown of all internal nodes owned by this MemoSlot (skips 4x redundant sibling unlinks!)
        self.freeMemoNodesDetached(self.memo_first_node[memo_id]);
        self.memo_first_node[memo_id] = types.NONE;

        // 6. Unlink this MemoSlot's anchor_node from parent layout tree in O(1)
        if (slot.anchor_node.isValid()) {
            self.destroyNodeUnlink(slot.anchor_node.index);
            slot.anchor_node = types.NodeHandle.invalid;
        }

        // 7. Bump generation and return MemoSlot to pool
        slot.flags = .{};
        slot.generation +%= 1;
        self.core.memos.release(memo_id);
    }

    inline fn freeMemoNodesDetached(self: *Engine, start_node: u32) void {
        var cur = start_node;
        while (cur != types.NONE) {
            const next = self.node_memo[cur].next_in_memo;
            const ga = self.node_gen_alive[cur];
            if ((ga & 0x80) != 0) {
                const node = self.nodes.items[cur];
                if (node.payload_id != types.NONE) {
                    switch (node.kind) {
                        .panel => self.panels.release(node.payload_id),
                        .label => self.labels.release(node.payload_id),
                        .button => self.buttons.release(node.payload_id),
                        .slider => self.sliders.release(node.payload_id),
                        else => {},
                    }
                }
                const next_gen: u8 = ((ga & 0x7F) +% 1) & 0x7F;
                self.node_gen_alive[cur] = if (next_gen == 0) 1 else next_gen;
                self.visuals[cur].flags.hidden = true;
                self.gpu_primitives[self.visuals[cur].gpu_slot].color_rgba8 = 0;
                self.nodes.release(cur);
            }
            cur = next;
        }
    }

    /// Strictly O(1) doubly-linked node destruction (0 linear sibling scans!).
    fn destroyNodeUnlink(self: *Engine, idx: u32) void {
        const ga = self.node_gen_alive[idx];
        if ((ga & 0x80) == 0) return;

        const t = self.node_tree[idx];
        const parent = t.parent_node;
        if (parent != types.NONE and self.isNodeAlive(parent)) {
            if (t.prev_sibling != types.NONE) {
                self.node_tree[t.prev_sibling].next_sibling = t.next_sibling;
            } else if (self.node_tree[parent].first_child == idx) {
                self.node_tree[parent].first_child = t.next_sibling;
            }
            if (t.next_sibling != types.NONE) {
                self.node_tree[t.next_sibling].prev_sibling = t.prev_sibling;
            }
            self.dirty_layout.set(parent);
        }

        const node = self.nodes.items[idx];
        if (node.payload_id != types.NONE) {
            switch (node.kind) {
                .panel => self.panels.release(node.payload_id),
                .label => self.labels.release(node.payload_id),
                .button => self.buttons.release(node.payload_id),
                .slider => self.sliders.release(node.payload_id),
                else => {},
            }
        }

        const next_gen: u8 = ((ga & 0x7F) +% 1) & 0x7F;
        self.node_gen_alive[idx] = if (next_gen == 0) 1 else next_gen;
        self.visuals[idx].flags.hidden = true;
        self.gpu_primitives[self.visuals[idx].gpu_slot].color_rgba8 = 0;
        self.nodes.release(idx);
    }

    fn solveDirtyLayout(self: *Engine, stats: *types.FrameStats) void {
        var it = self.dirty_layout.drain();
        while (it.next()) |idx| {
            if (idx >= self.nodes.high_water or !self.isNodeAlive(idx)) continue;
            const node = self.nodes.items[idx];
            var w: f32 = self.world_rects[idx][2];
            var h: f32 = self.world_rects[idx][3];
            switch (node.kind) {
                .panel => {
                    const p = self.panels.items[node.payload_id];
                    w = if (p.width > 0) p.width else 200;
                    h = if (p.height > 0) p.height else 40;
                },
                .label => {
                    const l = self.labels.items[node.payload_id];
                    w = l.measured_w;
                    h = l.measured_h;
                },
                .button => {
                    const b = self.buttons.items[node.payload_id];
                    w = if (b.width > 0) b.width else 96;
                    h = if (b.height > 0) b.height else 32;
                },
                .slider => {
                    const s = self.sliders.items[node.payload_id];
                    w = if (s.width > 0) s.width else 140;
                    h = if (s.height > 0) s.height else 24;
                },
                else => {},
            }
            const old = self.world_rects[idx];
            if (old[2] != w or old[3] != h) {
                self.world_rects[idx] = .{ old[0], old[1], w, h };
                self.dirty_paint.set(idx);
            }
            stats.layout_nodes_solved += 1;
        }
    }

    /// Suite 4 benchmark-proven packer:
    /// - Monotonic `@ctz` bitset iteration up to 80% dirty (0 float ops, skips cold `node_border` on 95% of nodes!).
    /// - Dense sequential sweep above 80% dirty.
    fn packDirtyPrimitives(self: *Engine, stats: *types.FrameStats) void {
        const active_nodes = @max(@as(usize, 1), self.nodes.activeCount());
        const est_dirty = self.dirty_paint.set_estimate;

        if (active_nodes >= 256 and est_dirty * 5 > active_nodes * 4) {
            self.dirty_paint.clearAll();
            stats.packed_dense_path = true;
            const limit = self.nodes.high_water;
            for (0..limit) |i| {
                self.packSinglePrimitive(@intCast(i));
            }
            stats.primitives_packed += limit;
            return;
        }

        stats.packed_dense_path = false;
        var it = self.dirty_paint.drain();
        while (it.next()) |idx| {
            if (idx >= self.nodes.high_water) continue;
            self.packSinglePrimitive(idx);
            stats.primitives_packed += 1;
        }
    }

    inline fn packSinglePrimitive(self: *Engine, idx: u32) void {
        const v = &self.visuals[idx];
        if (!self.isNodeAlive(idx) or v.flags.hidden) {
            self.gpu_primitives[v.gpu_slot] = .{ .rect = .{ 0, 0, 0, 0 }, .color_rgba8 = 0, .aux0 = 0, .aux1 = 0, .meta = 0 };
            return;
        }
        const hover_tint: u32 = if (v.state_mask.hovered) 0x00141400 else 0;
        if (!v.flags.has_border_or_radius) {
            // Fast 95% path: NEVER touches cold `node_border` cache line!
            self.gpu_primitives[v.gpu_slot] = .{
                .rect = self.world_rects[idx],
                .color_rgba8 = v.bg_override +% hover_tint,
                .aux0 = v.fg_override,
                .aux1 = 0,
                .meta = @intFromEnum(types.PrimKind.rect),
            };
        } else {
            const b = self.node_border[idx];
            self.gpu_primitives[v.gpu_slot] = .{
                .rect = self.world_rects[idx],
                .color_rgba8 = v.bg_override +% hover_tint,
                .aux0 = if ((b.r_bw_q12 & 0xFFFF) != 0) b.border_rgba8 else v.fg_override,
                .aux1 = b.r_bw_q12,
                .meta = @intFromEnum(types.PrimKind.rect),
            };
        }
    }
};

// ============================================================================
// Canonical Developer-Facing Immediate/Retained `UI` Context
// ============================================================================

pub const UI = struct {
    eng: *Engine,
    stats_ptr: ?*types.FrameStats = null,

    exec_stack: [32]MemoExecFrame = undefined,
    exec_depth: usize = 0,
    derived_scope: ?state.ActiveScope = null,

    active_context_id: types.ContextId = 0,
    context_stack: [32]types.ContextId = undefined,
    context_sp: usize = 0,

    current_parent_node: u32 = 0,
    parent_node_stack: [64]u32 = undefined,
    parent_node_sp: usize = 0,

    pub inline fn init(eng: *Engine) UI {
        return .{ .eng = eng };
    }

    pub inline fn trackStateRead(self: *UI, state_id: types.StateId) void {
        if (self.derived_scope) |*d_scope| {
            self.eng.core.trackRead(d_scope, state_id) catch {};
            return;
        }
        if (self.exec_depth > 0) {
            const frame = &self.exec_stack[self.exec_depth - 1];
            self.eng.core.trackRead(&frame.scope, state_id) catch {};
        }
    }

    inline fn beginMemoExecution(self: *UI, memo_id: types.MemoId, context_id: types.ContextId, anchor_node_idx: u32) void {
        const slot = &self.eng.core.memos.items[memo_id];
        slot.epoch +%= 1;
        if (slot.epoch == 0) slot.epoch = 1;
        slot.flags.dirty_self = false;
        slot.flags.maybe_dirty = false;

        const prev_ctx = self.active_context_id;
        const prev_parent = self.current_parent_node;
        self.active_context_id = context_id;
        self.current_parent_node = anchor_node_idx;

        self.exec_stack[self.exec_depth] = .{
            .memo_id = memo_id,
            .scope = .{
                .subscriber_id = memo_id,
                .epoch = slot.epoch,
                .first_dep_edge_ptr = &slot.first_dep_edge,
                .dep_cursor = slot.first_dep_edge,
                .dep_prev = types.NONE,
            },
            .prev_context_id = prev_ctx,
            .prev_parent_node = prev_parent,
            .child_memo_cursor = slot.first_child_memo,
            .child_memo_prev = types.NONE,
            .node_cursor = self.eng.memo_first_node[memo_id],
            .node_prev = types.NONE,
            .visited_existing_children = 0,
            .pre_existing_children = self.eng.core.memo_child_count[memo_id],
        };
        self.exec_depth += 1;
    }

    inline fn endMemoExecution(self: *UI) void {
        self.exec_depth -= 1;
        const frame = self.exec_stack[self.exec_depth];
        const memo_id = frame.memo_id;
        const slot = &self.eng.core.memos.items[memo_id];
        const cur_epoch = slot.epoch;

        // 1. Epoch-sweep unvisited reactive DepEdges (0 list walks on steady-state sequential rebuilds!)
        if (frame.scope.dep_cursor != types.NONE or frame.scope.dep_order_missed) {
            self.eng.core.sweepStaleDeps(&slot.first_dep_edge, cur_epoch);
        }

        // 2. Pigeonhole O(1) child memo sweep check!
        //    If every pre-existing child was visited (even in shuffled/reversed order!), ZERO children unmounted!
        if (frame.visited_existing_children < frame.pre_existing_children) {
            self.sweepUnvisitedChildMemos(memo_id, cur_epoch, frame.visited_existing_children == 0);
        }

        // 3. O(dead_nodes) trailing primitive node trim (0 live-node walks on steady-state rebuilds!)
        if (frame.node_cursor != types.NONE) {
            self.trimTrailingMemoNodes(memo_id, frame.node_prev, frame.node_cursor);
        }

        self.active_context_id = frame.prev_context_id;
        self.current_parent_node = frame.prev_parent_node;
    }

    fn sweepUnvisitedChildMemos(self: *UI, memo_id: types.MemoId, cur_epoch: u32, none_visited: bool) void {
        const slot = &self.eng.core.memos.items[memo_id];
        // Fast full-subtree clear path when all tracked map entries belong to this parent's dead children!
        if (none_visited and self.eng.core.child_memo_map.count() == self.eng.core.memo_child_count[memo_id]) {
            self.eng.core.child_memo_map.clearRetainingCapacity();
            var child = slot.first_child_memo;
            slot.first_child_memo = types.NONE;
            self.eng.core.memo_child_count[memo_id] = 0;
            while (child != types.NONE) {
                const next_sib = self.eng.core.memos.items[child].next_sibling_memo;
                self.eng.unmountMemoSubtree(child);
                child = next_sib;
            }
            return;
        }

        var prev_child: u32 = types.NONE;
        var child = slot.first_child_memo;
        while (child != types.NONE) {
            const next_sib = self.eng.core.memos.items[child].next_sibling_memo;
            if (self.eng.core.visited_parent_epoch[child] != cur_epoch) {
                if (prev_child == types.NONE) {
                    slot.first_child_memo = next_sib;
                } else {
                    self.eng.core.memos.items[prev_child].next_sibling_memo = next_sib;
                }
                _ = self.eng.core.child_memo_map.remove(state.makeChildMemoKey(memo_id, self.eng.core.memos.items[child].key_hash));
                self.eng.core.memo_child_count[memo_id] -= 1;
                self.eng.unmountMemoSubtree(child);
            } else {
                prev_child = child;
            }
            child = next_sib;
        }
    }

    fn trimTrailingMemoNodes(self: *UI, memo_id: types.MemoId, node_prev: u32, first_dead: u32) void {
        if (node_prev == types.NONE) {
            self.eng.memo_first_node[memo_id] = types.NONE;
        } else {
            self.eng.node_memo[node_prev].next_in_memo = types.NONE;
        }
        var cur = first_dead;
        while (cur != types.NONE) {
            const next = self.eng.node_memo[cur].next_in_memo;
            self.eng.destroyNodeUnlink(cur);
            cur = next;
        }
    }

    // ========================================================================
    // 1. Canonical Retained Execution Boundary (`ui.memo`) — Section 4
    // ========================================================================

    pub fn MemoArgsType(comptime FnT: type) type {
        const fn_info = @typeInfo(FnT);
        if (fn_info != .@"fn" or fn_info.@"fn".param_types.len != 2 or fn_info.@"fn".param_types[0] != *UI) {
            @compileError("ui.memo / ui.derived function must have signature `fn (ui: *UI, args: Args) ...`.");
        }
        return fn_info.@"fn".param_types[1] orelse @compileError("ui.memo / ui.derived args parameter must be a concrete struct/POD type (not `anytype`).");
    }

    pub inline fn memo(
        self: *UI,
        key: anytype,
        comptime renderFn: anytype,
        args: MemoArgsType(@TypeOf(renderFn)),
    ) void {
        const ArgsT = MemoArgsType(@TypeOf(renderFn));
        comptime {
            types.validateMemoArgs(ArgsT);
        }

        const Trampoline = struct {
            fn invoke(ui_ptr: *UI, raw_args: ?*const anyopaque) callconv(.c) void {
                if (@sizeOf(ArgsT) == 0) {
                    renderFn(ui_ptr, @as(ArgsT, undefined));
                } else {
                    const typed: *align(8) const ArgsT = @ptrCast(@alignCast(raw_args.?));
                    renderFn(ui_ptr, typed.*);
                }
            }
        };

        const key_u32 = hashKey32(key);
        std.debug.assert(self.exec_depth > 0);
        const parent_frame = &self.exec_stack[self.exec_depth - 1];
        const parent_id = parent_frame.memo_id;
        const parent_epoch = parent_frame.scope.epoch;

        // 1. O(1) forward sibling cursor fast-path (100% hit rate in steady-state order!)
        var child_id: types.MemoId = types.NONE;
        const cand = parent_frame.child_memo_cursor;
        if (cand != types.NONE and self.eng.core.memos.items[cand].key_hash == key_u32) {
            child_id = cand;
            parent_frame.child_memo_prev = cand;
            parent_frame.child_memo_cursor = self.eng.core.memos.items[cand].next_sibling_memo;
        } else if (self.eng.core.child_memo_map.get(state.makeChildMemoKey(parent_id, key_u32))) |found| {
            child_id = found;
            parent_frame.child_memo_prev = found;
            parent_frame.child_memo_cursor = self.eng.core.memos.items[found].next_sibling_memo;
        }

        var is_new_mount = false;
        if (child_id == types.NONE) {
            is_new_mount = true;
            child_id = self.mountChildMemo(parent_frame, parent_id, key_u32, &Trampoline.invoke) catch return;
        } else if (self.eng.core.visited_parent_epoch[child_id] != parent_epoch) {
            parent_frame.visited_existing_children += 1;
        }

        self.eng.core.visited_parent_epoch[child_id] = parent_epoch;
        const slot = &self.eng.core.memos.items[child_id];

        // 2. Comptime-specialized ArgSlab diff/write (inline word compares!)
        const arg_res = self.eng.core.arg_slab.writeOrUpdateComptime(ArgsT, slot.arg_handle, self.active_context_id, &args) catch return;
        slot.arg_handle = arg_res.handle;

        if (!is_new_mount and !arg_res.changed and !slot.flags.dirty_self) {
            if (!slot.flags.maybe_dirty) {
                if (self.stats_ptr) |st| st.memos_skipped_clean += 1;
                return;
            }
            self.eng.reconcileMemoDerivedDeps(self, child_id);
            slot.flags.maybe_dirty = false;
            if (!slot.flags.dirty_self) {
                if (self.stats_ptr) |st| st.memos_skipped_clean += 1;
                return;
            }
        }

        // 3. Direct call on inline parent build
        self.beginMemoExecution(child_id, self.active_context_id, slot.anchor_node.index);
        defer self.endMemoExecution();

        renderFn(self, args);
        if (self.stats_ptr) |st| st.memos_executed += 1;
    }

    /// Type-erased path used by C ABI `suit_memo`.
    pub fn memoErased(
        self: *UI,
        key_hash: u32,
        trampoline: MemoTrampolineFn,
        arg_bytes: []const u8,
    ) void {
        std.debug.assert(self.exec_depth > 0);
        const parent_frame = &self.exec_stack[self.exec_depth - 1];
        const parent_id = parent_frame.memo_id;
        const parent_epoch = parent_frame.scope.epoch;

        var child_id: types.MemoId = types.NONE;
        const cand = parent_frame.child_memo_cursor;
        if (cand != types.NONE and self.eng.core.memos.items[cand].key_hash == key_hash) {
            child_id = cand;
            parent_frame.child_memo_prev = cand;
            parent_frame.child_memo_cursor = self.eng.core.memos.items[cand].next_sibling_memo;
        } else if (self.eng.core.child_memo_map.get(state.makeChildMemoKey(parent_id, key_hash))) |found| {
            child_id = found;
            parent_frame.child_memo_prev = found;
            parent_frame.child_memo_cursor = self.eng.core.memos.items[found].next_sibling_memo;
        }

        var is_new_mount = false;
        if (child_id == types.NONE) {
            is_new_mount = true;
            child_id = self.mountChildMemo(parent_frame, parent_id, key_hash, trampoline) catch return;
        } else if (self.eng.core.visited_parent_epoch[child_id] != parent_epoch) {
            parent_frame.visited_existing_children += 1;
        }

        self.eng.core.visited_parent_epoch[child_id] = parent_epoch;
        const slot = &self.eng.core.memos.items[child_id];

        const arg_res = self.eng.core.arg_slab.writeOrUpdate(slot.arg_handle, self.active_context_id, arg_bytes) catch return;
        slot.arg_handle = arg_res.handle;

        if (!is_new_mount and !arg_res.changed and !slot.flags.dirty_self) {
            if (!slot.flags.maybe_dirty) {
                if (self.stats_ptr) |st| st.memos_skipped_clean += 1;
                return;
            }
            self.eng.reconcileMemoDerivedDeps(self, child_id);
            slot.flags.maybe_dirty = false;
            if (!slot.flags.dirty_self) {
                if (self.stats_ptr) |st| st.memos_skipped_clean += 1;
                return;
            }
        }

        self.beginMemoExecution(child_id, self.active_context_id, slot.anchor_node.index);
        defer self.endMemoExecution();

        trampoline(self, arg_res.ptr);
        if (self.stats_ptr) |st| st.memos_executed += 1;
    }

    fn mountChildMemo(
        self: *UI,
        parent_frame: *MemoExecFrame,
        parent_id: types.MemoId,
        key_hash: u32,
        trampoline: MemoTrampolineFn,
    ) !types.MemoId {
        const cb_id = try self.eng.registerCallback(trampoline);
        const child_id = try self.eng.core.memos.acquire();

        const anchor_idx = try self.eng.nodes.acquire();
        const prev_gen = self.eng.node_gen_alive[anchor_idx] & 0x7F;
        const anchor_gen: u8 = if (prev_gen == 0) 1 else prev_gen;
        const parent_node = self.current_parent_node;
        const node_depth = self.eng.nodes.items[parent_node].depth + 1;

        self.eng.nodes.items[anchor_idx] = .{
            .depth = node_depth,
            .flags = .{ .mounted = true },
            .kind = .memo_anchor,
            .payload_id = types.NONE,
        };
        self.eng.node_gen_alive[anchor_idx] = 0x80 | anchor_gen;
        self.eng.node_memo[anchor_idx] = .{ .owner_memo = parent_id };

        const old_first_child = self.eng.node_tree[parent_node].first_child;
        if (old_first_child != types.NONE) {
            self.eng.node_tree[old_first_child].prev_sibling = anchor_idx;
        }
        self.eng.node_tree[anchor_idx] = .{
            .parent_node = parent_node,
            .first_child = types.NONE,
            .prev_sibling = types.NONE,
            .next_sibling = old_first_child,
        };
        self.eng.node_tree[parent_node].first_child = anchor_idx;

        const parent_slot = &self.eng.core.memos.items[parent_id];
        const prev_slot_gen = self.eng.core.memos.items[child_id].generation;
        const next_gen: u16 = if (prev_slot_gen == 0) 1 else prev_slot_gen +% 1;

        const next_sib: u32 = if (parent_frame.child_memo_prev == types.NONE) blk: {
            const old_head = parent_slot.first_child_memo;
            parent_slot.first_child_memo = child_id;
            break :blk old_head;
        } else blk: {
            const old_next = self.eng.core.memos.items[parent_frame.child_memo_prev].next_sibling_memo;
            self.eng.core.memos.items[parent_frame.child_memo_prev].next_sibling_memo = child_id;
            break :blk old_next;
        };
        parent_frame.child_memo_prev = child_id;
        parent_frame.child_memo_cursor = next_sib;

        self.eng.core.memos.items[child_id] = .{
            .parent_memo = parent_id,
            .first_child_memo = types.NONE,
            .next_sibling_memo = next_sib,
            .key_hash = key_hash,
            .first_dep_edge = types.NONE,
            .epoch = 0,
            .generation = next_gen,
            .flags = .{ .mounted = true, .dirty_self = true },
            .anchor_node = .{ .index = @intCast(anchor_idx), .gen = anchor_gen },
            .arg_handle = types.NONE,
            .depth = parent_slot.depth + 1,
            .callback_id = cb_id,
        };
        self.eng.memo_first_node[child_id] = types.NONE;
        self.eng.core.memo_child_count[parent_id] += 1;
        self.eng.core.memo_child_count[child_id] = 0;

        try self.eng.core.child_memo_map.put(self.eng.allocator, state.makeChildMemoKey(parent_id, key_hash), child_id);

        return child_id;
    }

    // ========================================================================
    // 2. Derived Values, Async Queries, Context & Lifecycle (O(1) Indexed!)
    // ========================================================================

    pub fn derived(
        self: *UI,
        comptime computeFn: anytype,
        args: MemoArgsType(@TypeOf(computeFn)),
    ) @typeInfo(@TypeOf(computeFn)).@"fn".return_type.? {
        const OutT = @typeInfo(@TypeOf(computeFn)).@"fn".return_type.?;
        const ArgsT = MemoArgsType(@TypeOf(computeFn));
        comptime {
            types.validateReactiveState(OutT);
            types.validateMemoArgs(ArgsT);
            std.debug.assert(@sizeOf(OutT) <= 128);
            std.debug.assert(@sizeOf(ArgsT) <= 64);
        }

        const fn_id = @intFromPtr(&computeFn);
        const arg_bytes: []const u8 = if (@sizeOf(ArgsT) == 0) &.{} else std.mem.asBytes(&args);
        const key_hash = fastBytesHash(fn_id, arg_bytes);

        var found_idx: ?u32 = null;
        if (self.eng.core.derived_lookup.get(key_hash)) |head| {
            var cur = head;
            while (cur != types.NONE) {
                const e = &self.eng.core.derived_entries[cur];
                if (e.alive and e.fn_id == fn_id and e.arg_len == arg_bytes.len and
                    std.mem.eql(u8, e.arg_bytes[0..arg_bytes.len], arg_bytes))
                {
                    found_idx = cur;
                    break;
                }
                cur = e.next_hash_chain;
            }
        }

        const Eval = struct {
            fn run(ui_opaque: *anyopaque, derived_idx: u32) void {
                const ui_ptr: *UI = @ptrCast(@alignCast(ui_opaque));
                const de = &ui_ptr.eng.core.derived_entries[derived_idx];
                const dm = &ui_ptr.eng.core.states.items[de.state_id];
                if (dm.flags.computing) @panic("Cycle detected in ui.derived evaluation!");
                dm.flags.computing = true;
                defer dm.flags.computing = false;

                const first_eval = (de.epoch == 0);
                de.epoch +%= 1;
                if (de.epoch == 0) de.epoch = 1;

                const prev_scope = ui_ptr.derived_scope;
                ui_ptr.derived_scope = .{
                    .subscriber_id = types.DERIVED_SUB_BIT | derived_idx,
                    .epoch = de.epoch,
                    .first_dep_edge_ptr = &de.first_dep_edge,
                    .dep_cursor = de.first_dep_edge,
                    .dep_prev = types.NONE,
                };

                const saved_args: ArgsT = if (@sizeOf(ArgsT) == 0)
                    @as(ArgsT, undefined)
                else
                    @as(*align(1) const ArgsT, @ptrCast(&de.arg_bytes)).*;
                const new_out: OutT = computeFn(ui_ptr, saved_args);

                const finished_cursor = ui_ptr.derived_scope.?.dep_cursor;
                const finished_missed = ui_ptr.derived_scope.?.dep_order_missed;
                ui_ptr.derived_scope = prev_scope;
                if (finished_cursor != types.NONE or finished_missed) {
                    ui_ptr.eng.core.sweepStaleDeps(&de.first_dep_edge, de.epoch);
                }
                dm.flags.dirty_derived = false;
                dm.flags.maybe_dirty_derived = false;

                const cached_ptr: *align(1) OutT = @ptrCast(&de.value_bytes);
                if (first_eval) {
                    cached_ptr.* = new_out;
                } else if (!types.reactiveEql(OutT, cached_ptr.*, new_out)) {
                    cached_ptr.* = new_out;
                    ui_ptr.eng.core.notifyStateChanged(de.state_id);
                }
            }
        };

        const idx: u32 = found_idx orelse blk: {
            const new_idx = self.eng.core.derived_count;
            std.debug.assert(new_idx < self.eng.core.derived_entries.len);
            self.eng.core.derived_count += 1;
            const sid = self.eng.core.allocStateWithAux(.derived, @intCast(new_idx)) catch unreachable;
            const prev_head = self.eng.core.derived_lookup.get(key_hash) orelse types.NONE;
            var entry = state.DerivedEntry{
                .alive = true,
                .key_hash = key_hash,
                .fn_id = fn_id,
                .state_id = sid,
                .next_hash_chain = prev_head,
                .eval_fn = &Eval.run,
                .arg_len = @intCast(arg_bytes.len),
                .value_len = @intCast(@sizeOf(OutT)),
            };
            if (arg_bytes.len > 0) @memcpy(entry.arg_bytes[0..arg_bytes.len], arg_bytes);
            self.eng.core.derived_entries[new_idx] = entry;
            self.eng.core.derived_lookup.put(self.eng.allocator, key_hash, new_idx) catch unreachable;
            break :blk new_idx;
        };

        self.eng.reconcileDerivedIdx(self, idx);
        const d_entry = &self.eng.core.derived_entries[idx];

        self.trackStateRead(d_entry.state_id);
        const out_ptr: *align(1) const OutT = @ptrCast(&d_entry.value_bytes);
        return out_ptr.*;
    }

    pub fn query(
        self: *UI,
        comptime OutT: type,
        fetcher_id: u32,
        params: anytype,
    ) struct { slot: u32, cancel_gen: u32, result: QueryResult(OutT) } {
        const ParamsT = @TypeOf(params);
        comptime {
            types.validateReactiveState(OutT);
            types.validateReactiveState(ParamsT);
            std.debug.assert(@sizeOf(ParamsT) <= 64);
            std.debug.assert(@sizeOf(OutT) <= 256);
        }

        const key_bytes: []const u8 = if (@sizeOf(ParamsT) == 0) &.{} else std.mem.asBytes(&params);
        const q_hash = fastBytesHash(@as(u64, fetcher_id) *% 0x9E3779B97F4A7C15, key_bytes);

        var slot_opt: ?u32 = null;
        if (self.eng.core.query_lookup.get(q_hash)) |head| {
            var cur = head;
            while (cur != types.NONE) {
                const q = &self.eng.core.queries[cur];
                if (q.status != .empty and q.fetcher_id == fetcher_id and q.key_len == key_bytes.len and
                    std.mem.eql(u8, q.key_bytes[0..key_bytes.len], key_bytes))
                {
                    slot_opt = cur;
                    break;
                }
                cur = q.next_hash_chain;
            }
        }

        const q_slot: u32 = slot_opt orelse blk: {
            const idx = self.eng.core.query_count;
            std.debug.assert(idx < self.eng.core.queries.len);
            self.eng.core.query_count += 1;
            const sid = self.eng.core.allocStateWithAux(.query, @intCast(idx)) catch unreachable;
            const prev_head = self.eng.core.query_lookup.get(q_hash) orelse types.NONE;
            var entry = state.QueryEntry{
                .status = .loading,
                .fetcher_id = fetcher_id,
                .key_len = @intCast(key_bytes.len),
                .state_id = sid,
                .next_hash_chain = prev_head,
                .ref_count = 0,
                .cancel_gen = 1,
            };
            if (key_bytes.len > 0) @memcpy(entry.key_bytes[0..key_bytes.len], key_bytes);
            self.eng.core.queries[idx] = entry;
            self.eng.core.query_lookup.put(self.eng.allocator, q_hash, idx) catch unreachable;
            break :blk idx;
        };

        const q_entry = &self.eng.core.queries[q_slot];
        self.trackStateRead(q_entry.state_id);

        if (self.exec_depth > 0) {
            const memo_id = self.exec_stack[self.exec_depth - 1].memo_id;
            self.ensureQueryLease(memo_id, q_slot);
        }

        const res: QueryResult(OutT) = switch (q_entry.status) {
            .empty, .loading => .loading,
            .failed => .{ .failed = q_entry.error_code },
            .ready => blk: {
                const ptr: *align(1) const OutT = @ptrCast(&q_entry.result_bytes);
                break :blk .{ .ready = ptr.* };
            },
        };
        return .{ .slot = q_slot, .cancel_gen = q_entry.cancel_gen, .result = res };
    }

    fn ensureQueryLease(self: *UI, memo_id: types.MemoId, q_slot: u32) void {
        const slot = &self.eng.core.memos.items[memo_id];
        const gop = self.eng.core.memo_aux_map.getOrPut(self.eng.allocator, memo_id) catch return;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
            slot.flags.has_aux = true;
        }
        var cur = gop.value_ptr.first_lease;
        while (cur != types.NONE) {
            if (self.eng.core.leases.items[cur].query_slot == q_slot) return;
            cur = self.eng.core.leases.items[cur].next_lease;
        }
        const lease_id = self.eng.core.leases.acquire() catch return;
        self.eng.core.leases.items[lease_id] = .{
            .query_slot = q_slot,
            .next_lease = gop.value_ptr.first_lease,
        };
        gop.value_ptr.first_lease = lease_id;
        self.eng.core.queries[q_slot].ref_count += 1;
    }

    pub fn pushContext(self: *UI, comptime T: type, value: T) void {
        comptime {
            types.validateMemoArgs(T);
            std.debug.assert(@sizeOf(T) <= 48);
        }
        self.context_stack[self.context_sp] = self.active_context_id;
        self.context_sp += 1;
        const type_hash = comptime hashTypeName(T);
        const next_id = self.eng.core.internContext(self.active_context_id, type_hash, std.mem.asBytes(&value)) catch self.active_context_id;
        self.active_context_id = next_id;
    }

    pub inline fn popContext(self: *UI, comptime _: type) void {
        std.debug.assert(self.context_sp > 0);
        self.context_sp -= 1;
        self.active_context_id = self.context_stack[self.context_sp];
    }

    pub inline fn getContext(self: *const UI, comptime T: type) ?T {
        const type_hash = comptime hashTypeName(T);
        const bytes = self.eng.core.lookupContextBytes(self.active_context_id, type_hash) orelse return null;
        const ptr: *align(1) const T = @ptrCast(bytes.ptr);
        return ptr.*;
    }

    pub inline fn onMount(self: *const UI) bool {
        if (self.exec_depth == 0) return false;
        const memo_id = self.exec_stack[self.exec_depth - 1].memo_id;
        return self.eng.core.memos.items[memo_id].epoch == 1;
    }

    pub fn onChange(self: *UI, value: anytype) bool {
        const T = @TypeOf(value);
        comptime {
            types.validateReactiveState(T);
            std.debug.assert(@sizeOf(T) <= 64);
        }
        const cell_idx = self.acquireOrVerifyLocalCell(T, 0, true, value);
        const cell = &self.eng.core.locals.items[cell_idx.idx];
        if (cell_idx.created) return false;

        const prev_ptr: *align(1) T = @ptrCast(&cell.bytes);
        if (!types.reactiveEql(T, prev_ptr.*, value)) {
            prev_ptr.* = value;
            return true;
        }
        return false;
    }

    pub fn local(self: *UI, comptime T: type, initial: T) state.Local(T) {
        comptime std.debug.assert(@sizeOf(T) <= 64);
        const res = self.acquireOrVerifyLocalCell(T, 0, false, initial);
        return .{ .core = &self.eng.core, .cell_idx = res.idx };
    }

    pub fn localKeyed(self: *UI, explicit_key: u32, comptime T: type, initial: T) state.Local(T) {
        std.debug.assert(explicit_key != 0);
        comptime std.debug.assert(@sizeOf(T) <= 64);
        const res = self.acquireOrVerifyLocalCell(T, explicit_key, false, initial);
        return .{ .core = &self.eng.core, .cell_idx = res.idx };
    }

    fn acquireOrVerifyLocalCell(
        self: *UI,
        comptime T: type,
        explicit_key: u32,
        is_change_tracker: bool,
        initial: T,
    ) struct { idx: u32, created: bool } {
        std.debug.assert(self.exec_depth > 0);
        const frame = &self.exec_stack[self.exec_depth - 1];
        const memo_id = frame.memo_id;
        const slot = &self.eng.core.memos.items[memo_id];
        const type_hash = comptime hashTypeName(T);

        const local_key: u32 = if (explicit_key != 0)
            (0x8000_0000 | explicit_key)
        else blk: {
            const seq = frame.local_seq;
            frame.local_seq += 1;
            break :blk seq;
        };

        const gop = self.eng.core.memo_aux_map.getOrPut(self.eng.allocator, memo_id) catch unreachable;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
            slot.flags.has_aux = true;
        }

        var prev_cell: u32 = types.NONE;
        var cur = gop.value_ptr.first_local;
        while (cur != types.NONE) {
            const c = &self.eng.core.locals.items[cur];
            if (c.local_key == local_key) {
                if (c.type_hash != type_hash or c.is_change_tracker != is_change_tracker) {
                    @panic("ui.local sequence mismatch detected (conditional ui.local call)! Hoist ui.local to MemoSlot top or use ui.localKeyed().");
                }
                return .{ .idx = cur, .created = false };
            }
            prev_cell = cur;
            cur = c.next_local;
        }

        if (explicit_key == 0 and slot.epoch > 1 and (builtin.mode == .debug or builtin.mode == .safe)) {
            @panic("Conditional ui.local() allocation detected on MemoSlot rebuild! Use ui.localKeyed() for dynamic branches.");
        }

        const cell_id = self.eng.core.locals.acquire() catch unreachable;
        const sid: types.StateId = if (is_change_tracker) types.NONE else (self.eng.core.allocState(.store) catch unreachable);
        var cell = state.LocalCell{
            .memo_id = memo_id,
            .local_key = local_key,
            .type_hash = type_hash,
            .is_change_tracker = is_change_tracker,
            .state_id = sid,
            .byte_len = @intCast(@sizeOf(T)),
            .bytes = @splat(0),
            .next_local = types.NONE,
        };
        const dst_ptr: *align(1) T = @ptrCast(&cell.bytes);
        dst_ptr.* = initial;
        self.eng.core.locals.items[cell_id] = cell;

        if (prev_cell == types.NONE) {
            gop.value_ptr.first_local = cell_id;
        } else {
            self.eng.core.locals.items[prev_cell].next_local = cell_id;
        }
        return .{ .idx = cell_id, .created = true };
    }

    // ========================================================================
    // 3. Tagged Data-Oriented Standard Primitives (Read-Only Steady Diff!)
    // ========================================================================

    pub inline fn beginPanel(self: *UI, args: types.BoxArgs) types.NodeHandle {
        const res = self.reconcileNode(.panel, &args);
        const node = &self.eng.nodes.items[res.idx];
        if (res.created) {
            node.payload_id = self.eng.panels.acquire() catch unreachable;
            self.eng.panels.items[node.payload_id] = .{
                .width = args.width,
                .height = args.height,
                .padding = args.padding,
                .gap = args.gap,
                .axis = args.axis,
            };
            self.eng.dirty_layout.set(res.idx);
        } else {
            const p = &self.eng.panels.items[node.payload_id];
            if (p.width != args.width or p.height != args.height or p.padding != args.padding or p.gap != args.gap or p.axis != args.axis) {
                p.* = .{ .width = args.width, .height = args.height, .padding = args.padding, .gap = args.gap, .axis = args.axis };
                self.eng.dirty_layout.set(res.idx);
            }
        }
        self.applyVisualDiff(res.idx, &args, res.created);

        self.parent_node_stack[self.parent_node_sp] = self.current_parent_node;
        self.parent_node_sp += 1;
        self.current_parent_node = res.idx;
        return res.handle;
    }

    pub inline fn endPanel(self: *UI) void {
        std.debug.assert(self.parent_node_sp > 0);
        self.parent_node_sp -= 1;
        self.current_parent_node = self.parent_node_stack[self.parent_node_sp];
    }

    pub inline fn label(self: *UI, args: types.BoxArgs) types.WidgetResponse {
        const res = self.reconcileNode(.label, &args);
        const node = &self.eng.nodes.items[res.idx];
        const t_ptr = @intFromPtr(args.text.ptr);
        const t_len: u32 = @intCast(args.text.len);

        if (res.created) {
            const est_w: f32 = if (args.width > 0) args.width else @as(f32, @floatFromInt(t_len)) * 8.0;
            const est_h: f32 = if (args.height > 0) args.height else 20.0;
            node.payload_id = self.eng.labels.acquire() catch unreachable;
            self.eng.labels.items[node.payload_id] = .{
                .text_ptr = t_ptr,
                .text_hash = fastBytesHash(0, args.text),
                .text_len = t_len,
                .measured_w = est_w,
                .measured_h = est_h,
            };
            self.eng.dirty_layout.set(res.idx);
            self.eng.dirty_paint.set(res.idx);
        } else {
            const l = &self.eng.labels.items[node.payload_id];
            if (l.text_ptr != t_ptr or l.text_len != t_len) {
                const new_hash = fastBytesHash(0, args.text);
                if (l.text_hash != new_hash or l.text_len != t_len) {
                    const est_w: f32 = if (args.width > 0) args.width else @as(f32, @floatFromInt(t_len)) * 8.0;
                    const est_h: f32 = if (args.height > 0) args.height else 20.0;
                    if (l.measured_w != est_w or l.measured_h != est_h) {
                        self.eng.dirty_layout.set(res.idx);
                    }
                    l.* = .{ .text_ptr = t_ptr, .text_hash = new_hash, .text_len = t_len, .measured_w = est_w, .measured_h = est_h };
                    self.eng.dirty_paint.set(res.idx);
                } else {
                    l.text_ptr = t_ptr;
                }
            }
        }
        self.applyVisualDiff(res.idx, &args, res.created);
        return .{ .node = res.handle, .hovered = self.eng.visuals[res.idx].state_mask.hovered };
    }

    pub inline fn button(self: *UI, args: types.BoxArgs) types.WidgetResponse {
        const res = self.reconcileNode(.button, &args);
        const node = &self.eng.nodes.items[res.idx];
        const t_ptr = @intFromPtr(args.text.ptr);
        const t_len: u32 = @intCast(args.text.len);

        if (res.created) {
            node.flags.interactive = true;
            node.payload_id = self.eng.buttons.acquire() catch unreachable;
            self.eng.buttons.items[node.payload_id] = .{
                .text_ptr = t_ptr,
                .text_hash = fastBytesHash(0, args.text),
                .text_len = t_len,
                .width = args.width,
                .height = args.height,
            };
            self.eng.dirty_layout.set(res.idx);
            self.eng.dirty_paint.set(res.idx);
        } else {
            const b = &self.eng.buttons.items[node.payload_id];
            if (b.width != args.width or b.height != args.height) {
                b.width = args.width;
                b.height = args.height;
                self.eng.dirty_layout.set(res.idx);
                self.eng.dirty_paint.set(res.idx);
            }
            if (b.text_ptr != t_ptr or b.text_len != t_len) {
                const new_hash = fastBytesHash(0, args.text);
                if (b.text_hash != new_hash or b.text_len != t_len) {
                    b.text_hash = new_hash;
                    b.text_len = t_len;
                    self.eng.dirty_paint.set(res.idx);
                }
                b.text_ptr = t_ptr;
            }
        }
        self.applyVisualDiff(res.idx, &args, res.created);
        const clicked = (self.eng.clicked_node == res.handle);
        return .{
            .node = res.handle,
            .clicked = clicked,
            .hovered = self.eng.visuals[res.idx].state_mask.hovered,
            .active = self.eng.visuals[res.idx].state_mask.active,
        };
    }

    pub inline fn slider(self: *UI, args: types.BoxArgs) types.WidgetResponse {
        const res = self.reconcileNode(.slider, &args);
        const node = &self.eng.nodes.items[res.idx];

        var out_val = args.value;
        var changed = false;
        if (self.eng.slider_input_node == res.handle) {
            out_val = std.math.clamp(self.eng.slider_input_val, args.min_value, args.max_value);
            changed = (out_val != args.value);
        }

        if (res.created) {
            node.flags.interactive = true;
            node.payload_id = self.eng.sliders.acquire() catch unreachable;
            self.eng.sliders.items[node.payload_id] = .{
                .value = out_val,
                .min_value = args.min_value,
                .max_value = args.max_value,
                .width = args.width,
                .height = args.height,
            };
            self.eng.dirty_layout.set(res.idx);
            self.eng.dirty_paint.set(res.idx);
        } else {
            const s = &self.eng.sliders.items[node.payload_id];
            if (s.width != args.width or s.height != args.height) {
                s.width = args.width;
                s.height = args.height;
                self.eng.dirty_layout.set(res.idx);
                self.eng.dirty_paint.set(res.idx);
            }
            if (s.value != out_val or s.min_value != args.min_value or s.max_value != args.max_value) {
                s.value = out_val;
                s.min_value = args.min_value;
                s.max_value = args.max_value;
                self.eng.dirty_paint.set(res.idx);
            }
        }
        self.applyVisualDiff(res.idx, &args, res.created);
        return .{ .node = res.handle, .changed = changed, .value = out_val };
    }

    const ReconcileRes = struct { idx: u32, handle: types.NodeHandle, created: bool };

    /// Read-only O(1) sequential cursor reconciliation:
    /// - 1 single 32-bit `kind_and_key` compare (no `CompactNode` load, ZERO writes on hit!).
    inline fn reconcileNode(self: *UI, kind: types.WidgetKind, args: *const types.BoxArgs) ReconcileRes {
        std.debug.assert(self.exec_depth > 0);
        const frame = &self.exec_stack[self.exec_depth - 1];

        const seq = frame.auto_seq;
        frame.auto_seq += 1;
        const key28: u32 = if (args.id != 0) (hashKey32(args.id) & 0x0FFF_FFFF) else (0x0800_0000 | (seq & 0x07FF_FFFF));
        const kind_and_key: u32 = (@as(u32, @intFromEnum(kind)) << 28) | key28;

        const cand = frame.node_cursor;
        if (cand != types.NONE) {
            const nm = self.eng.node_memo[cand];
            if (nm.kind_and_key == kind_and_key) {
                frame.node_prev = cand;
                frame.node_cursor = nm.next_in_memo;
                return .{
                    .idx = cand,
                    .handle = .{ .index = @intCast(cand), .gen = self.eng.node_gen_alive[cand] & 0x7F },
                    .created = false,
                };
            }
        }

        return self.mountNodeSlow(frame, kind, args, kind_and_key);
    }

    fn mountNodeSlow(
        self: *UI,
        frame: *MemoExecFrame,
        kind: types.WidgetKind,
        args: *const types.BoxArgs,
        kind_and_key: u32,
    ) ReconcileRes {
        const memo_id = frame.memo_id;
        const idx = self.eng.nodes.acquire() catch unreachable;
        const prev_gen = self.eng.node_gen_alive[idx] & 0x7F;
        const gen: u8 = if (prev_gen == 0) 1 else prev_gen;
        const parent = self.current_parent_node;
        const depth = self.eng.nodes.items[parent].depth + 1;

        self.eng.nodes.items[idx] = .{
            .depth = depth,
            .flags = .{ .mounted = true, .layout_boundary = args.layout_boundary },
            .kind = kind,
            .payload_id = types.NONE,
        };
        self.eng.node_gen_alive[idx] = 0x80 | gen;

        const next_in_memo: u32 = if (frame.node_prev == types.NONE) blk: {
            const old_head = self.eng.memo_first_node[memo_id];
            self.eng.memo_first_node[memo_id] = idx;
            break :blk old_head;
        } else blk: {
            const old_next = self.eng.node_memo[frame.node_prev].next_in_memo;
            self.eng.node_memo[frame.node_prev].next_in_memo = idx;
            break :blk old_next;
        };
        frame.node_prev = idx;
        frame.node_cursor = next_in_memo;

        self.eng.node_memo[idx] = .{
            .owner_memo = memo_id,
            .next_in_memo = next_in_memo,
            .kind_and_key = kind_and_key,
        };

        const old_first = self.eng.node_tree[parent].first_child;
        if (old_first != types.NONE) {
            self.eng.node_tree[old_first].prev_sibling = idx;
        }
        self.eng.node_tree[idx] = .{
            .parent_node = parent,
            .first_child = types.NONE,
            .prev_sibling = types.NONE,
            .next_sibling = old_first,
        };
        self.eng.node_tree[parent].first_child = idx;

        self.eng.visuals[idx] = .{
            .style_id = 0,
            .state_mask = .{},
            .flags = .{},
            .bg_override = args.bg_rgba8,
            .fg_override = args.fg_rgba8,
            .gpu_slot = idx,
        };
        self.eng.dirty_layout.set(parent);

        return .{
            .idx = idx,
            .handle = .{ .index = @intCast(idx), .gen = gen },
            .created = true,
        };
    }

    /// Zero-cold-line visual diff: 95% of standard widgets without border/radius NEVER load `node_border[idx]`!
    inline fn applyVisualDiff(self: *UI, idx: u32, args: *const types.BoxArgs, created: bool) void {
        const v = &self.eng.visuals[idx];
        const has_br = (args.corner_radius != 0.0 or args.border_width != 0.0);

        if (!created and !has_br and !v.flags.has_border_or_radius) {
            if (v.bg_override == args.bg_rgba8 and v.fg_override == args.fg_rgba8) return;
            v.bg_override = args.bg_rgba8;
            v.fg_override = args.fg_rgba8;
            v.flags.hidden = false;
            self.eng.dirty_paint.set(idx);
            return;
        }

        if (!has_br) {
            v.bg_override = args.bg_rgba8;
            v.fg_override = args.fg_rgba8;
            v.flags.hidden = false;
            v.flags.has_border_or_radius = false;
            self.eng.dirty_paint.set(idx);
            return;
        }

        const rq: u32 = @min(@as(u32, 0xFFFF), @as(u32, @intFromFloat(@max(0.0, args.corner_radius) * 16.0)));
        const bwq: u32 = @min(@as(u32, 0xFFFF), @as(u32, @intFromFloat(@max(0.0, args.border_width) * 16.0)));
        const r_bw_q12: u32 = (rq << 16) | bwq;
        const b = &self.eng.node_border[idx];

        if (created or !v.flags.has_border_or_radius or v.bg_override != args.bg_rgba8 or
            v.fg_override != args.fg_rgba8 or b.r_bw_q12 != r_bw_q12 or b.border_rgba8 != args.border_rgba8)
        {
            v.bg_override = args.bg_rgba8;
            v.fg_override = args.fg_rgba8;
            v.flags.hidden = false;
            v.flags.has_border_or_radius = true;
            b.r_bw_q12 = r_bw_q12;
            b.border_rgba8 = args.border_rgba8;
            self.eng.dirty_paint.set(idx);
        }
    }
};

/// Ultra-fast short-string / key byte hash (~3 cycles for UI labels <= 24 B vs ~28 cycles for Wyhash).
inline fn fastBytesHash(seed: u64, bytes: []const u8) u64 {
    const len = bytes.len;
    var h: u64 = seed ^ (@as(u64, len) *% 0x9E3779B97F4A7C15);
    if (len == 0) return h;
    if (len <= 8) {
        var v: u64 = 0;
        if (len >= 4) {
            v = @as(u64, @as(*align(1) const u32, @ptrCast(bytes.ptr)).*) |
                (@as(u64, @as(*align(1) const u32, @ptrCast(bytes.ptr + len - 4)).*) << 32);
        } else {
            v = (@as(u64, bytes[0]) << 16) | (@as(u64, bytes[len >> 1]) << 8) | @as(u64, bytes[len - 1]);
        }
        return (h ^ v) *% 0xbf58476d1ce4e5b9;
    }
    if (len <= 24) {
        const a = @as(*align(1) const u64, @ptrCast(bytes.ptr)).*;
        const b = @as(*align(1) const u64, @ptrCast(bytes.ptr + (len >> 1) - 4)).*;
        const c = @as(*align(1) const u64, @ptrCast(bytes.ptr + len - 8)).*;
        h = (h ^ a) *% 0xbf58476d1ce4e5b9;
        h = (h ^ b) *% 0x94d049bb133111eb;
        return (h ^ c) *% 0xbf58476d1ce4e5b9;
    }
    return std.hash.Wyhash.hash(seed, bytes);
}

inline fn hashKey32(key: anytype) u32 {
    const T = @TypeOf(key);
    return switch (@typeInfo(T)) {
        .int, .comptime_int => blk: {
            const x: u32 = @truncate(@as(u64, @intCast(key)));
            break :blk (x ^ (x >> 16)) *% 0x45d9f3b;
        },
        .@"enum" => hashKey32(@intFromEnum(key)),
        .pointer => |ptr| blk: {
            if (ptr.size == .slice and ptr.child == u8) {
                break :blk @truncate(fastBytesHash(0, key));
            }
            @compileError("Unsupported pointer memo key; use integer ID, enum, or []const u8.");
        },
        else => @truncate(fastBytesHash(0, std.mem.asBytes(&key))),
    };
}

fn hashTypeName(comptime T: type) u64 {
    return std.hash.Wyhash.hash(0x517cc1b727220a95, @typeName(T));
}

// ============================================================================
// Stable C ABI Exports (`include/suit.h` Exact Match)
// ============================================================================

pub const CSuitConfig = extern struct {
    max_states: u32,
    max_memos: u32,
    max_dep_edges: u32,
    max_nodes: u32,
    frame_scratch_bytes: u32,
};

pub const CSuitBoxArgs = extern struct {
    id: u64 = 0,
    width: f32 = 0,
    height: f32 = 0,
    padding: f32 = 0,
    gap: f32 = 0,
    axis: u8 = 0,
    corner_radius: f32 = 0,
    border_width: f32 = 0,
    bg_rgba8: u32 = 0,
    fg_rgba8: u32 = 0xFFFF_FFFF,
    border_rgba8: u32 = 0,
    text_ptr: ?[*]const u8 = null,
    text_len: usize = 0,
    value: f32 = 0,
    min_value: f32 = 0,
    max_value: f32 = 1,
    image_id: u32 = 0,
    layout_boundary: bool = false,

    fn toZig(self: *const CSuitBoxArgs) types.BoxArgs {
        const txt: []const u8 = if (self.text_ptr) |p| p[0..self.text_len] else "";
        return .{
            .id = self.id,
            .width = self.width,
            .height = self.height,
            .padding = self.padding,
            .gap = self.gap,
            .axis = @enumFromInt(self.axis),
            .corner_radius = self.corner_radius,
            .border_width = self.border_width,
            .bg_rgba8 = self.bg_rgba8,
            .fg_rgba8 = self.fg_rgba8,
            .border_rgba8 = self.border_rgba8,
            .text = txt,
            .value = self.value,
            .min_value = self.min_value,
            .max_value = self.max_value,
            .image_id = self.image_id,
            .layout_boundary = self.layout_boundary,
        };
    }
};

pub const CSuitRootFn = *const fn (ui: *UI, user_data: ?*anyopaque) callconv(.c) void;

pub export fn suit_engine_create(cfg_opt: ?*const CSuitConfig) callconv(.c) ?*Engine {
    const cfg: Engine.Config = if (cfg_opt) |c| .{
        .max_states = if (c.max_states > 0) c.max_states else 16_384,
        .max_memos = if (c.max_memos > 0) c.max_memos else 8_192,
        .max_dep_edges = if (c.max_dep_edges > 0) c.max_dep_edges else 32_768,
        .max_nodes = if (c.max_nodes > 0) c.max_nodes else 16_384,
        .frame_scratch_bytes = if (c.frame_scratch_bytes > 0) c.frame_scratch_bytes else 256 * 1024,
    } else .{};
    return Engine.init(std.heap.page_allocator, cfg) catch null;
}

pub export fn suit_engine_destroy(eng: ?*Engine) callconv(.c) void {
    if (eng) |e| e.deinit();
}

pub export fn suit_engine_step_frame(
    eng: *Engine,
    root_fn: CSuitRootFn,
    user_data: ?*anyopaque,
) callconv(.c) types.FrameStats {
    const Ctx = struct {
        fn_ptr: CSuitRootFn,
        ud: ?*anyopaque,
    };
    const pack = Ctx{ .fn_ptr = root_fn, .ud = user_data };
    const Bridge = struct {
        fn run(ui: *UI, raw: ?*const anyopaque) void {
            const p: *const Ctx = @ptrCast(@alignCast(raw.?));
            p.fn_ptr(ui, p.ud);
        }
    };
    return eng.stepFrameErased(Bridge.run, &pack);
}

pub export fn suit_engine_set_node_hovered(eng: *Engine, node_raw: u32, hovered: bool) callconv(.c) void {
    eng.setNodeHovered(@bitCast(node_raw), hovered);
}

pub export fn suit_store_create(eng: *Engine, init_bytes: ?*const anyopaque, value_size: usize) callconv(.c) u32 {
    if (eng.core.raw_store_count >= 256 or eng.core.raw_store_top + value_size > eng.core.raw_store_bytes.len) {
        return types.NONE;
    }
    const sid = eng.core.allocState(.store) catch return types.NONE;
    const idx = eng.core.raw_store_count;
    eng.core.raw_store_count += 1;
    const off = (eng.core.raw_store_top + 7) & ~@as(usize, 7);
    eng.core.raw_store_offsets[idx] = off;
    eng.core.raw_store_sizes[idx] = value_size;
    eng.core.raw_store_states[idx] = sid;
    eng.core.raw_store_top = off + value_size;
    if (init_bytes) |src| {
        const s: [*]const u8 = @ptrCast(src);
        @memcpy(eng.core.raw_store_bytes[off .. off + value_size], s[0..value_size]);
    }
    return idx;
}

pub export fn suit_store_get(ui: *UI, store_idx: u32) callconv(.c) ?*const anyopaque {
    if (store_idx >= ui.eng.core.raw_store_count) return null;
    ui.trackStateRead(ui.eng.core.raw_store_states[store_idx]);
    const off = ui.eng.core.raw_store_offsets[store_idx];
    return @ptrCast(ui.eng.core.raw_store_bytes.ptr + off);
}

pub export fn suit_store_peek(eng: *const Engine, store_idx: u32) callconv(.c) ?*const anyopaque {
    if (store_idx >= eng.core.raw_store_count) return null;
    const off = eng.core.raw_store_offsets[store_idx];
    return @ptrCast(eng.core.raw_store_bytes.ptr + off);
}

pub export fn suit_store_set(eng: *Engine, store_idx: u32, new_bytes: *const anyopaque) callconv(.c) bool {
    if (store_idx >= eng.core.raw_store_count) return false;
    const off = eng.core.raw_store_offsets[store_idx];
    const sz = eng.core.raw_store_sizes[store_idx];
    const cur = eng.core.raw_store_bytes[off .. off + sz];
    const incoming: [*]const u8 = @ptrCast(new_bytes);
    if (std.mem.eql(u8, cur, incoming[0..sz])) return false;
    @memcpy(cur, incoming[0..sz]);
    eng.core.notifyStateChanged(eng.core.raw_store_states[store_idx]);
    return true;
}

pub export fn suit_store_mut(eng: *Engine, store_idx: u32) callconv(.c) ?*anyopaque {
    if (store_idx >= eng.core.raw_store_count) return null;
    eng.core.notifyStateChanged(eng.core.raw_store_states[store_idx]);
    const off = eng.core.raw_store_offsets[store_idx];
    return @ptrCast(eng.core.raw_store_bytes.ptr + off);
}

pub export fn suit_memo(
    ui: *UI,
    key: u64,
    fn_ptr: MemoTrampolineFn,
    args: ?*const anyopaque,
    args_size: usize,
) callconv(.c) void {
    const bytes: []const u8 = if (args != null and args_size > 0)
        @as([*]const u8, @ptrCast(args.?))[0..args_size]
    else
        &.{};
    ui.memoErased(hashKey32(key), fn_ptr, bytes);
}

pub export fn suit_on_mount(ui: *const UI) callconv(.c) bool {
    return ui.onMount();
}

pub export fn suit_panel_begin(ui: *UI, args: *const CSuitBoxArgs) callconv(.c) u32 {
    return @bitCast(ui.beginPanel(args.toZig()));
}

pub export fn suit_panel_end(ui: *UI) callconv(.c) void {
    ui.endPanel();
}

pub export fn suit_label(ui: *UI, args: *const CSuitBoxArgs) callconv(.c) types.WidgetResponse {
    return ui.label(args.toZig());
}

pub export fn suit_button(ui: *UI, args: *const CSuitBoxArgs) callconv(.c) types.WidgetResponse {
    return ui.button(args.toZig());
}

pub export fn suit_slider(ui: *UI, args: *const CSuitBoxArgs) callconv(.c) types.WidgetResponse {
    return ui.slider(args.toZig());
}
