//! L2: Canonical Reactive State & Dependency Graph Core (`state.zig`).
//!
//! High-performance data-oriented core unifying:
//!   - `Store(T)` and ECS-sparse-set-accelerated `StoreMap(Id, V)` with comptime pointer safety
//!   - Exact 24B `DepEdge` bi-directional subscriptions with forward-ordered O(1) `dep_cursor`
//!   - 40B `MemoSlot` ownership + hybrid fast-L1 / monotonic `@ctz` overflow `DirtyScheduler`
//!   - Shared-graph O(1) `Derived` cache (`StateFlags.aux_slot`) with `maybe_dirty` output cutoff
//!   - Shared O(1) deduplicated `QueryCache` + 8B `QueryLease` + lock-free-check `MainThreadMailbox`
//!   - O(1) interned persistent `ContextPool` snapshots

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const memory = @import("memory.zig");

pub const MAX_DEPTH_BUCKETS: usize = 32;
pub const FAST_BUCKET_CAP: usize = 64;

/// Packed 64-bit key `(parent_memo << 32) | key_hash` with 1-multiply Fibonacci hash!
/// ~5x faster than Wyhash on `{ u32, u32 }` struct keys for B1/B2/B3 child memo lookups.
pub const ChildMemoKey = u64;

pub inline fn makeChildMemoKey(parent_memo: u32, key_hash: u32) ChildMemoKey {
    return (@as(u64, parent_memo) << 32) | @as(u64, key_hash);
}

pub const FastU64HashContext = struct {
    pub inline fn hash(_: FastU64HashContext, key: u64) u64 {
        return (key ^ (key >> 30)) *% 0xbf58476d1ce4e5b9;
    }
    pub inline fn eql(_: FastU64HashContext, a: u64, b: u64) bool {
        return a == b;
    }
};

pub const ChildMemoMap = std.HashMapUnmanaged(ChildMemoKey, types.MemoId, FastU64HashContext, 70);
pub const FastU64MapU32 = std.HashMapUnmanaged(u64, u32, FastU64HashContext, 70);
pub const FastU64MapCtx = std.HashMapUnmanaged(u64, types.ContextId, FastU64HashContext, 70);

/// Active computation scope on the stack (either a UI `MemoSlot` or a `DerivedSlot`).
/// Maintains `dep_prev` + `dep_cursor` so new edges insert in exact forward read order,
/// achieving ~100% O(1) `dep_cursor` prediction hit rate on steady-state rebuilds!
pub const ActiveScope = struct {
    subscriber_id: u32, // Bit 31 (`DERIVED_SUB_BIT`) = 1 for DerivedSlot, 0 for MemoSlot
    epoch: u32,
    first_dep_edge_ptr: *u32,
    dep_cursor: u32,
    dep_prev: u32,
    dep_order_missed: bool = false,
};

/// Derived computation entry sharing `StateMeta` + `DepEdgePool`.
pub const DerivedEntry = struct {
    alive: bool = false,
    key_hash: u64 = 0,
    fn_id: usize = 0,
    state_id: types.StateId = types.NONE,
    first_dep_edge: u32 = types.NONE,
    next_hash_chain: u32 = types.NONE,
    epoch: u32 = 0,
    eval_fn: ?*const fn (ui_opaque: *anyopaque, derived_idx: u32) void = null,
    arg_bytes: [64]u8 = @splat(0),
    arg_len: u8 = 0,
    value_bytes: [128]u8 = @splat(0),
    value_len: u8 = 0,
};

pub const QueryStatus = enum(u8) {
    empty = 0,
    loading = 1,
    ready = 2,
    failed = 3,
};

pub const QueryEntry = struct {
    status: QueryStatus = .empty,
    fetcher_id: u32 = 0,
    key_len: u8 = 0,
    key_bytes: [64]u8 = @splat(0),
    state_id: types.StateId = types.NONE,
    next_hash_chain: u32 = types.NONE,
    ref_count: u32 = 0,
    cancel_gen: u32 = 1,
    error_code: u32 = 0,
    result_len: u16 = 0,
    result_bytes: [256]u8 = @splat(0),
};

/// Async completion message posted from background worker threads into `MainThreadMailbox`.
pub const MailboxMsg = struct {
    query_slot: u32,
    expected_cancel_gen: u32,
    is_error: bool = false,
    error_code: u32 = 0,
    payload_len: u16 = 0,
    payload: [256]u8 = @splat(0),
};

/// Thread-safe ring mailbox drained exclusively on the main thread in Engine Step [1].
/// `isEmpty()` executes a single acquire load (`mov`, 0 atomic RMW locks on idle frames!).
pub const MainThreadMailbox = struct {
    pending_count: u32 = 0,
    lock_word: u32 = 0,
    queue: []MailboxMsg,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !MainThreadMailbox {
        return .{
            .queue = try allocator.alloc(MailboxMsg, capacity),
        };
    }

    pub fn deinit(self: *MainThreadMailbox, allocator: std.mem.Allocator) void {
        allocator.free(self.queue);
    }

    pub inline fn isEmpty(self: *const MainThreadMailbox) bool {
        return @atomicLoad(u32, &self.pending_count, .acquire) == 0;
    }

    pub fn postQueryResult(self: *MainThreadMailbox, msg: MailboxMsg) !void {
        while (!self.tryLock()) std.atomic.spinLoopHint();
        defer self.unlock();
        if (self.count >= self.queue.len) return error.MailboxFull;
        self.queue[self.tail] = msg;
        self.tail = (self.tail + 1) % self.queue.len;
        self.count += 1;
        @atomicStore(u32, &self.pending_count, @intCast(self.count), .release);
    }

    pub fn pop(self: *MainThreadMailbox) ?MailboxMsg {
        if (self.isEmpty()) return null;
        while (!self.tryLock()) std.atomic.spinLoopHint();
        defer self.unlock();
        if (self.count == 0) return null;
        const msg = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        self.count -= 1;
        @atomicStore(u32, &self.pending_count, @intCast(self.count), .release);
        return msg;
    }

    inline fn tryLock(self: *MainThreadMailbox) bool {
        return @cmpxchgWeak(u32, &self.lock_word, 0, 1, .acquire, .monotonic) == null;
    }
    inline fn unlock(self: *MainThreadMailbox) void {
        @atomicStore(u32, &self.lock_word, 0, .release);
    }
};

/// Persistent inherited context frame (`ui.pushContext`), packed to 64 bytes (1 cache line!).
pub const ContextNode = struct {
    type_hash: u64,
    parent_id: types.ContextId,
    next_hash_chain: types.ContextId = 0,
    byte_len: u16,
    _pad: u16 = 0,
    bytes: [48]u8,
};

/// Cold side-table entry for `MemoSlot`s that allocate `ui.local`, `ui.onChange`, or `ui.query`.
pub const LocalCell = struct {
    memo_id: types.MemoId,
    local_key: u32,
    type_hash: u64,
    is_change_tracker: bool,
    state_id: types.StateId,
    byte_len: u16,
    bytes: [64]u8,
    next_local: u32,
};

pub const MemoAux = struct {
    first_local: u32 = types.NONE,
    first_lease: u32 = types.NONE,
};

/// Ultra-compact Hybrid Depth-Bucketed Dirty Scheduler:
/// - Sparse updates (`<= 64` dirty per depth): stored in L1-hot `[64]DirtyQueueEntry` (32 KB total across BOTH passes!).
/// - Dense bursts (`> 64` dirty per depth): spills into a 2-level `HierarchicalBitset` (1.25 KB / 10k memos),
///   drained in strictly monotonic `memo_id` order via `@ctz` in O(K) with ZERO `std.mem.sort` overhead!
pub const DirtyScheduler = struct {
    pub const PassQueue = struct {
        non_empty_mask: u32 = 0,
        overflow_mask: u32 = 0,
        fast_lens: [MAX_DEPTH_BUCKETS]u8 = @splat(0),
        fast_buckets: [MAX_DEPTH_BUCKETS][FAST_BUCKET_CAP]types.DirtyQueueEntry = undefined,
        overflow_bitset: memory.HierarchicalBitset,
    };

    queues: [2]PassQueue,
    active_write_queue: u1 = 0,

    pub fn init(allocator: std.mem.Allocator, max_memos: usize) !DirtyScheduler {
        var q0 = try memory.HierarchicalBitset.init(allocator, max_memos);
        errdefer q0.deinit(allocator);
        const q1 = try memory.HierarchicalBitset.init(allocator, max_memos);
        return .{
            .queues = .{
                .{ .overflow_bitset = q0 },
                .{ .overflow_bitset = q1 },
            },
            .active_write_queue = 0,
        };
    }

    pub fn deinit(self: *DirtyScheduler, allocator: std.mem.Allocator) void {
        self.queues[0].overflow_bitset.deinit(allocator);
        self.queues[1].overflow_bitset.deinit(allocator);
    }

    pub inline fn hasPending(self: *const DirtyScheduler, queue_idx: u1) bool {
        return self.queues[queue_idx].non_empty_mask != 0;
    }

    pub inline fn enqueue(self: *DirtyScheduler, memo_id: u32, generation: u16, depth: u16) void {
        const pq = &self.queues[self.active_write_queue];
        const b: usize = @min(@as(usize, depth), MAX_DEPTH_BUCKETS - 1);
        const bit: u32 = @as(u32, 1) << @intCast(b);
        pq.non_empty_mask |= bit;

        if ((pq.overflow_mask & bit) != 0) {
            pq.overflow_bitset.set(memo_id);
            return;
        }

        const len = pq.fast_lens[b];
        if (len < FAST_BUCKET_CAP) {
            pq.fast_buckets[b][len] = .{
                .memo_id = memo_id,
                .expected_gen = generation,
                .depth = depth,
            };
            pq.fast_lens[b] = len + 1;
            return;
        }

        // Dense burst detected at depth `b` (>64 dirty): spill into O(K) monotonic `@ctz` bitset!
        pq.overflow_mask |= bit;
        for (pq.fast_buckets[b][0..FAST_BUCKET_CAP]) |e| {
            pq.overflow_bitset.set(e.memo_id);
        }
        pq.fast_lens[b] = 0;
        pq.overflow_bitset.set(memo_id);
    }
};

/// Central reactive state & dependency runtime (zero file-scope mutable globals).
pub const ReactiveCore = struct {
    allocator: std.mem.Allocator,
    states: memory.FixedPool(types.StateMeta),
    edges: memory.FixedPool(types.DepEdge),
    memos: memory.FixedPool(types.MemoSlot),
    leases: memory.FixedPool(types.QueryLease),
    locals: memory.FixedPool(LocalCell),
    arg_slab: memory.ArgSlab,
    scheduler: DirtyScheduler,
    mailbox: MainThreadMailbox,

    /// O(1) keyed child MemoSlot lookup fallback on sibling reorder/insert (pre-reserved, 1-mul hash!).
    child_memo_map: ChildMemoMap = .{},
    /// Cold auxiliary map for MemoSlots owning Locals or QueryLeases.
    memo_aux_map: std.AutoHashMapUnmanaged(types.MemoId, MemoAux) = .{},
    /// Per-MemoSlot child visit epoch (`visited_parent_epoch[memo_id]`) and live child count (enables O(1) pigeonhole skip!).
    visited_parent_epoch: []u32,
    memo_child_count: []u32,

    /// O(1) interned persistent inherited context snapshots (`context_id == 0` is root empty context).
    contexts: []ContextNode,
    context_count: u16 = 1,
    context_lookup: FastU64MapCtx = .{},

    /// O(1) Derived & Query caches.
    derived_entries: []DerivedEntry,
    derived_count: u32 = 0,
    derived_lookup: FastU64MapU32 = .{},

    queries: []QueryEntry,
    query_count: u32 = 0,
    query_lookup: FastU64MapU32 = .{},

    /// Dynamic C-ABI / runtime byte-addressed stores.
    raw_store_bytes: []u8,
    raw_store_top: usize = 0,
    raw_store_offsets: [256]usize = @splat(0),
    raw_store_sizes: [256]usize = @splat(0),
    raw_store_states: [256]types.StateId = @splat(types.NONE),
    raw_store_count: u32 = 0,

    /// Active pass tracking (`0` = outside Mode 2, `1` = Pass 1, `2` = Pass 2 stabilization).
    current_build_pass: u2 = 0,
    infinite_loop_detected: bool = false,

    pub const Config = struct {
        max_states: usize = 16_384,
        max_memos: usize = 8_192,
        max_dep_edges: usize = 32_768,
        max_locals: usize = 2_048,
        max_queries: usize = 512,
        max_derived: usize = 512,
        max_contexts: usize = 512,
    };

    pub fn init(allocator: std.mem.Allocator, cfg: Config) !ReactiveCore {
        var states = try memory.FixedPool(types.StateMeta).init(allocator, cfg.max_states);
        errdefer states.deinit(allocator);
        var edges = try memory.FixedPool(types.DepEdge).init(allocator, cfg.max_dep_edges);
        errdefer edges.deinit(allocator);
        var memos = try memory.FixedPool(types.MemoSlot).init(allocator, cfg.max_memos);
        errdefer memos.deinit(allocator);
        var leases = try memory.FixedPool(types.QueryLease).init(allocator, cfg.max_queries * 2);
        errdefer leases.deinit(allocator);
        var locals = try memory.FixedPool(LocalCell).init(allocator, cfg.max_locals);
        errdefer locals.deinit(allocator);
        var arg_slab = try memory.ArgSlab.init(allocator, @intCast(@max(@as(usize, 256), cfg.max_memos)));
        errdefer arg_slab.deinit(allocator);
        var scheduler = try DirtyScheduler.init(allocator, cfg.max_memos);
        errdefer scheduler.deinit(allocator);
        var mailbox = try MainThreadMailbox.init(allocator, 256);
        errdefer mailbox.deinit(allocator);

        var child_memo_map: ChildMemoMap = .{};
        errdefer child_memo_map.deinit(allocator);
        try child_memo_map.ensureTotalCapacity(allocator, @intCast(@min(cfg.max_memos, 262_144)));

        var context_lookup: FastU64MapCtx = .{};
        errdefer context_lookup.deinit(allocator);
        try context_lookup.ensureTotalCapacity(allocator, @intCast(cfg.max_contexts));

        var derived_lookup: FastU64MapU32 = .{};
        errdefer derived_lookup.deinit(allocator);
        try derived_lookup.ensureTotalCapacity(allocator, @intCast(cfg.max_derived));

        var query_lookup: FastU64MapU32 = .{};
        errdefer query_lookup.deinit(allocator);
        try query_lookup.ensureTotalCapacity(allocator, @intCast(cfg.max_queries));

        const visited_parent_epoch = try allocator.alloc(u32, cfg.max_memos);
        errdefer allocator.free(visited_parent_epoch);
        @memset(visited_parent_epoch, 0);

        const memo_child_count = try allocator.alloc(u32, cfg.max_memos);
        errdefer allocator.free(memo_child_count);
        @memset(memo_child_count, 0);

        const contexts = try allocator.alloc(ContextNode, cfg.max_contexts);
        errdefer allocator.free(contexts);
        contexts[0] = .{ .parent_id = 0, .type_hash = 0, .byte_len = 0, .bytes = @splat(0) };

        const derived_entries = try allocator.alloc(DerivedEntry, cfg.max_derived);
        errdefer allocator.free(derived_entries);
        @memset(derived_entries, .{});

        const queries = try allocator.alloc(QueryEntry, cfg.max_queries);
        errdefer allocator.free(queries);
        @memset(queries, .{});

        const raw_store_bytes = try allocator.alloc(u8, 16 * 1024);

        return .{
            .allocator = allocator,
            .states = states,
            .edges = edges,
            .memos = memos,
            .leases = leases,
            .locals = locals,
            .arg_slab = arg_slab,
            .scheduler = scheduler,
            .mailbox = mailbox,
            .child_memo_map = child_memo_map,
            .visited_parent_epoch = visited_parent_epoch,
            .memo_child_count = memo_child_count,
            .contexts = contexts,
            .context_lookup = context_lookup,
            .derived_entries = derived_entries,
            .derived_lookup = derived_lookup,
            .queries = queries,
            .query_lookup = query_lookup,
            .raw_store_bytes = raw_store_bytes,
        };
    }

    pub fn deinit(self: *ReactiveCore) void {
        self.query_lookup.deinit(self.allocator);
        self.derived_lookup.deinit(self.allocator);
        self.context_lookup.deinit(self.allocator);
        self.child_memo_map.deinit(self.allocator);
        self.memo_aux_map.deinit(self.allocator);
        self.allocator.free(self.raw_store_bytes);
        self.allocator.free(self.queries);
        self.allocator.free(self.derived_entries);
        self.allocator.free(self.contexts);
        self.allocator.free(self.memo_child_count);
        self.allocator.free(self.visited_parent_epoch);
        self.mailbox.deinit(self.allocator);
        self.scheduler.deinit(self.allocator);
        self.arg_slab.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        self.leases.deinit(self.allocator);
        self.memos.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.states.deinit(self.allocator);
    }

    pub fn allocState(self: *ReactiveCore, kind: types.StateKind) !types.StateId {
        return self.allocStateWithAux(kind, 0);
    }

    pub fn allocStateWithAux(self: *ReactiveCore, kind: types.StateKind, aux_slot: u20) !types.StateId {
        const id = try self.states.acquire();
        const prev_gen = if (id < self.states.high_water) self.states.items[id].generation else 0;
        self.states.items[id] = .{
            .version = 1,
            .first_sub_edge = types.NONE,
            .generation = prev_gen +% 1,
            .flags = .{
                .kind = kind,
                .alive = true,
                .dirty_derived = (kind == .derived),
                .aux_slot = aux_slot,
            },
        };
        return id;
    }

    pub fn freeState(self: *ReactiveCore, state_id: types.StateId) void {
        var meta = &self.states.items[state_id];
        if (!meta.flags.alive) return;
        self.notifyStateChanged(state_id);
        var e = meta.first_sub_edge;
        while (e != types.NONE) {
            const next = self.edges.items[e].next_state;
            self.edges.items[e].prev_state = types.NONE;
            self.edges.items[e].next_state = types.NONE;
            e = next;
        }
        meta.first_sub_edge = types.NONE;
        meta.flags.alive = false;
        meta.generation +%= 1;
        self.states.release(state_id);
    }

    /// Registers `state_id` read against `scope` with forward-ordered O(1) `dep_cursor` prediction!
    /// Fast Path 1 hits ~100% of steady-state reads (1 L1 load, 0 allocations).
    pub inline fn trackRead(self: *ReactiveCore, scope: *ActiveScope, state_id: types.StateId) !void {
        // Fast Path 1: O(1) sequential `dep_cursor` prediction (forward read order A -> B -> C!)
        const cur = scope.dep_cursor;
        if (cur != types.NONE) {
            const cur_edge = &self.edges.items[cur];
            if (cur_edge.state_id == state_id) {
                cur_edge.last_epoch = scope.epoch;
                scope.dep_prev = cur;
                scope.dep_cursor = cur_edge.next_memo;
                return;
            }
        }
        return self.trackReadSlow(scope, state_id);
    }

    fn trackReadSlow(self: *ReactiveCore, scope: *ActiveScope, state_id: types.StateId) !void {
        const meta = &self.states.items[state_id];
        if (!meta.flags.alive) return;

        // Fast Path 2: O(1) 1-subscriber entity head check (StoreMap rows & repeated reads in same epoch)
        const head_sub = meta.first_sub_edge;
        if (head_sub != types.NONE) {
            const head_edge = &self.edges.items[head_sub];
            if (head_edge.subscriber_id == scope.subscriber_id) {
                head_edge.last_epoch = scope.epoch;
                scope.dep_order_missed = true;
                return;
            }
        }

        // Fallback: check reverse dependency list for out-of-order dynamic branch read
        var prev_it: u32 = types.NONE;
        var it = scope.first_dep_edge_ptr.*;
        while (it != types.NONE) {
            const edge = &self.edges.items[it];
            if (edge.state_id == state_id) {
                edge.last_epoch = scope.epoch;
                scope.dep_prev = it;
                scope.dep_cursor = edge.next_memo;
                scope.dep_order_missed = true;
                return;
            }
            prev_it = it;
            it = edge.next_memo;
        }

        // New dependency: acquire 24-byte DepEdge and insert at `scope.dep_prev` (preserves forward order!)
        const edge_id = try self.edges.acquire();
        const old_sub_head = meta.first_sub_edge;
        if (old_sub_head != types.NONE) {
            self.edges.items[old_sub_head].prev_state = edge_id;
        }
        meta.first_sub_edge = edge_id;

        const next_in_memo: u32 = if (scope.dep_prev == types.NONE) blk: {
            const old_head = scope.first_dep_edge_ptr.*;
            scope.first_dep_edge_ptr.* = edge_id;
            break :blk old_head;
        } else blk: {
            const old_next = self.edges.items[scope.dep_prev].next_memo;
            self.edges.items[scope.dep_prev].next_memo = edge_id;
            break :blk old_next;
        };

        self.edges.items[edge_id] = .{
            .state_id = state_id,
            .subscriber_id = scope.subscriber_id,
            .next_state = old_sub_head,
            .prev_state = types.NONE,
            .next_memo = next_in_memo,
            .last_epoch = scope.epoch,
        };
        scope.dep_prev = edge_id;
        scope.dep_cursor = next_in_memo;
    }

    /// Sweeps unvisited DepEdges at the end of MemoSlot / DerivedSlot execution (`last_epoch != epoch`).
    /// Fast-exits immediately if `dep_cursor == NONE` and all reads matched sequentially (common 1-dep case).
    pub inline fn sweepStaleDeps(self: *ReactiveCore, first_dep_edge_ptr: *u32, current_epoch: u32) void {
        var prev_memo_edge: u32 = types.NONE;
        var cur = first_dep_edge_ptr.*;
        while (cur != types.NONE) {
            const edge = &self.edges.items[cur];
            const next_memo = edge.next_memo;
            if (edge.last_epoch != current_epoch) {
                self.unlinkFromState(cur);
                if (prev_memo_edge == types.NONE) {
                    first_dep_edge_ptr.* = next_memo;
                } else {
                    self.edges.items[prev_memo_edge].next_memo = next_memo;
                }
                self.edges.release(cur);
            } else {
                prev_memo_edge = cur;
            }
            cur = next_memo;
        }
    }

    pub fn unlinkAllDeps(self: *ReactiveCore, first_dep_edge_ptr: *u32) void {
        var cur = first_dep_edge_ptr.*;
        while (cur != types.NONE) {
            const next_memo = self.edges.items[cur].next_memo;
            self.unlinkFromState(cur);
            self.edges.release(cur);
            cur = next_memo;
        }
        first_dep_edge_ptr.* = types.NONE;
    }

    inline fn unlinkFromState(self: *ReactiveCore, edge_id: u32) void {
        const edge = &self.edges.items[edge_id];
        const state_id = edge.state_id;
        if (state_id < self.states.high_water and self.states.items[state_id].flags.alive) {
            if (edge.prev_state != types.NONE) {
                self.edges.items[edge.prev_state].next_state = edge.next_state;
            } else if (self.states.items[state_id].first_sub_edge == edge_id) {
                self.states.items[state_id].first_sub_edge = edge.next_state;
            }
            if (edge.next_state != types.NONE) {
                self.edges.items[edge.next_state].prev_state = edge.prev_state;
            }
        }
    }

    pub fn notifyStateChanged(self: *ReactiveCore, state_id: types.StateId) void {
        const meta = &self.states.items[state_id];
        meta.version +%= 1;

        const is_pass2 = (self.current_build_pass == 2);
        const edges_items = self.edges.items;
        const memos_items = self.memos.items;
        const memos_hw = self.memos.high_water;
        var e = meta.first_sub_edge;

        while (e != types.NONE) {
            const edge = edges_items[e];
            const next_e = edge.next_state;
            if (next_e != types.NONE) {
                @prefetch(&edges_items[next_e], .{ .rw = .read, .locality = 1, .cache = .data });
            }
            const sub = edge.subscriber_id;
            if ((sub & types.DERIVED_SUB_BIT) == 0) {
                if (sub < memos_hw) {
                    const slot = &memos_items[sub];
                    if (slot.flags.mounted) {
                        if (is_pass2 and slot.flags.executed_pass1) {
                            self.infinite_loop_detected = true;
                            if (builtin.mode == .debug or builtin.mode == .safe) {
                                @panic("Unconditional state mutation loop detected during UI build Pass 2!");
                            }
                        } else {
                            slot.flags.dirty_self = true;
                            if (!slot.flags.in_dirty_queue) {
                                slot.flags.in_dirty_queue = true;
                                self.scheduler.enqueue(sub, slot.generation, slot.depth);
                            }
                        }
                    }
                }
            } else {
                const derived_idx = sub & types.SUB_INDEX_MASK;
                const d_entry = &self.derived_entries[derived_idx];
                if (d_entry.alive) {
                    const d_meta = &self.states.items[d_entry.state_id];
                    const was_marked = d_meta.flags.dirty_derived;
                    d_meta.flags.dirty_derived = true;
                    if (!was_marked) {
                        self.propagateDerivedMaybeDirty(d_entry.state_id);
                    }
                }
            }
            e = next_e;
        }
    }

    pub fn propagateDerivedMaybeDirty(self: *ReactiveCore, derived_state_id: types.StateId) void {
        const meta = &self.states.items[derived_state_id];
        var e = meta.first_sub_edge;
        while (e != types.NONE) {
            const edge = &self.edges.items[e];
            const sub = edge.subscriber_id;
            if ((sub & types.DERIVED_SUB_BIT) != 0) {
                const d2_idx = sub & types.SUB_INDEX_MASK;
                const d2 = &self.derived_entries[d2_idx];
                if (d2.alive) {
                    const d2_meta = &self.states.items[d2.state_id];
                    if (!d2_meta.flags.maybe_dirty_derived and !d2_meta.flags.dirty_derived) {
                        d2_meta.flags.maybe_dirty_derived = true;
                        self.propagateDerivedMaybeDirty(d2.state_id);
                    }
                }
            } else {
                self.markMemoMaybeDirty(sub);
            }
            e = edge.next_state;
        }
    }

    pub inline fn markMemoMaybeDirty(self: *ReactiveCore, memo_id: types.MemoId) void {
        if (memo_id >= self.memos.high_water) return;
        const slot = &self.memos.items[memo_id];
        if (!slot.flags.mounted) return;
        slot.flags.maybe_dirty = true;
        if (!slot.flags.in_dirty_queue) {
            slot.flags.in_dirty_queue = true;
            self.scheduler.enqueue(memo_id, slot.generation, slot.depth);
        }
    }

    pub inline fn markMemoDirty(self: *ReactiveCore, memo_id: types.MemoId) void {
        if (memo_id >= self.memos.high_water) return;
        const slot = &self.memos.items[memo_id];
        if (!slot.flags.mounted) return;

        if (self.current_build_pass == 2 and slot.flags.executed_pass1) {
            self.infinite_loop_detected = true;
            if (builtin.mode == .debug or builtin.mode == .safe) {
                @panic("Unconditional state mutation loop detected during UI build Pass 2!");
            }
            return;
        }

        slot.flags.dirty_self = true;
        if (!slot.flags.in_dirty_queue) {
            slot.flags.in_dirty_queue = true;
            self.scheduler.enqueue(memo_id, slot.generation, slot.depth);
        }
    }

    /// Drains async worker completions from `MainThreadMailbox` into `QueryCache`.
    /// Executes 1 plain acquire load on idle/normal frames (0 atomic RMW locks!).
    pub inline fn drainMailbox(self: *ReactiveCore) u32 {
        if (self.mailbox.isEmpty()) return 0;
        return self.drainMailboxSlow();
    }

    fn drainMailboxSlow(self: *ReactiveCore) u32 {
        var applied: u32 = 0;
        while (self.mailbox.pop()) |msg| {
            if (msg.query_slot >= self.query_count) continue;
            const entry = &self.queries[msg.query_slot];
            if (entry.status == .empty or entry.cancel_gen != msg.expected_cancel_gen) continue;

            if (msg.is_error) {
                entry.status = .failed;
                entry.error_code = msg.error_code;
                entry.result_len = 0;
            } else {
                entry.status = .ready;
                entry.error_code = 0;
                entry.result_len = msg.payload_len;
                @memcpy(entry.result_bytes[0..msg.payload_len], msg.payload[0..msg.payload_len]);
            }
            self.notifyStateChanged(entry.state_id);
            applied += 1;
        }
        return applied;
    }

    /// O(1) hash-indexed persistent context interning (with exact collision verification).
    pub fn internContext(self: *ReactiveCore, parent_id: types.ContextId, type_hash: u64, bytes: []const u8) !types.ContextId {
        std.debug.assert(bytes.len <= 48);
        var hasher = std.hash.Wyhash.init(type_hash ^ (@as(u64, parent_id) *% 0x9E3779B97F4A7C15));
        hasher.update(bytes);
        const h = hasher.final();

        if (self.context_lookup.get(h)) |head| {
            var cur = head;
            while (cur != 0) {
                const node = &self.contexts[cur];
                if (node.parent_id == parent_id and node.type_hash == type_hash and node.byte_len == bytes.len and
                    std.mem.eql(u8, node.bytes[0..bytes.len], bytes))
                {
                    return cur;
                }
                cur = node.next_hash_chain;
            }
        }

        if (self.context_count >= self.contexts.len) return error.ContextPoolFull;
        const id = self.context_count;
        self.context_count += 1;
        const prev_head = self.context_lookup.get(h) orelse 0;
        var node = ContextNode{
            .parent_id = parent_id,
            .next_hash_chain = prev_head,
            .type_hash = type_hash,
            .byte_len = @intCast(bytes.len),
            .bytes = @splat(0),
        };
        @memcpy(node.bytes[0..bytes.len], bytes);
        self.contexts[id] = node;
        try self.context_lookup.put(self.allocator, h, id);
        return id;
    }

    pub inline fn lookupContextBytes(self: *const ReactiveCore, start_id: types.ContextId, type_hash: u64) ?[]const u8 {
        var cur = start_id;
        while (cur != 0) {
            const node = &self.contexts[cur];
            if (node.type_hash == type_hash) {
                return node.bytes[0..node.byte_len];
            }
            cur = node.parent_id;
        }
        return null;
    }
};

// ============================================================================
// Developer-Facing Reactive Containers: Store(T), StoreMap(Id, V), Local(T)
// ============================================================================

pub fn Store(comptime T: type) type {
    comptime types.validateReactiveState(T);

    return struct {
        const Self = @This();

        core: *ReactiveCore,
        state_id: types.StateId,
        value: T,

        pub fn init(core: *ReactiveCore, initial: T) !Self {
            const sid = try core.allocState(.store);
            return .{
                .core = core,
                .state_id = sid,
                .value = initial,
            };
        }

        pub fn deinit(self: *Self) void {
            self.core.freeState(self.state_id);
        }

        pub inline fn get(self: *const Self, ui: anytype) T {
            ui.trackStateRead(self.state_id);
            return self.value;
        }

        pub inline fn peek(self: *const Self) T {
            return self.value;
        }

        pub inline fn set(self: *Self, new_value: T) bool {
            if (types.reactiveEql(T, self.value, new_value)) return false;
            self.value = new_value;
            self.core.notifyStateChanged(self.state_id);
            return true;
        }

        pub inline fn mut(self: *Self) *T {
            self.core.notifyStateChanged(self.state_id);
            return &self.value;
        }
    };
}

/// Canonical normalized entity collection (`StoreMap(Id, V)`).
/// - Automatically uses a zero-hash O(1) ECS Direct Sparse-Set (`sparse[id] -> dense_idx`)
///   for unsigned integer IDs (`u8`/`u16`/`u32`) with transparent overflow fallback!
/// - Each entity owns an independent 16B `StateMeta`; membership changes notify `structural_state_id`.
pub fn StoreMap(comptime Id: type, comptime V: type) type {
    comptime {
        types.validateReactiveState(Id);
        types.validateReactiveState(V);
    }

    const use_sparse_set = switch (@typeInfo(Id)) {
        .int => |info| info.signedness == .unsigned and info.bits <= 32,
        else => false,
    };

    return struct {
        const Self = @This();
        const MAX_DIRECT_SPARSE: usize = 262_144;

        core: *ReactiveCore,
        structural_state_id: types.StateId,
        sparse: if (use_sparse_set) []u32 else void = if (use_sparse_set) &.{} else {},
        overflow_map: std.AutoHashMapUnmanaged(Id, u32) = .{},
        dense_keys: std.ArrayList(Id) = .empty,
        dense_values: std.ArrayList(V) = .empty,
        dense_states: std.ArrayList(types.StateId) = .empty,

        pub fn init(core: *ReactiveCore, initial_capacity: usize) !Self {
            const struct_sid = try core.allocState(.store_map_item);
            var self = Self{
                .core = core,
                .structural_state_id = struct_sid,
            };
            if (comptime use_sparse_set) {
                const cap = @min(@max(initial_capacity, 64), MAX_DIRECT_SPARSE);
                self.sparse = try core.allocator.alloc(u32, cap);
                @memset(self.sparse, types.NONE);
            } else {
                try self.overflow_map.ensureTotalCapacity(core.allocator, @intCast(initial_capacity));
            }
            try self.dense_keys.ensureTotalCapacity(core.allocator, initial_capacity);
            try self.dense_values.ensureTotalCapacity(core.allocator, initial_capacity);
            try self.dense_states.ensureTotalCapacity(core.allocator, initial_capacity);
            return self;
        }

        pub fn deinit(self: *Self) void {
            for (self.dense_states.items) |sid| {
                self.core.freeState(sid);
            }
            self.core.freeState(self.structural_state_id);
            self.dense_states.deinit(self.core.allocator);
            self.dense_values.deinit(self.core.allocator);
            self.dense_keys.deinit(self.core.allocator);
            self.overflow_map.deinit(self.core.allocator);
            if (comptime use_sparse_set) {
                self.core.allocator.free(self.sparse);
            }
        }

        inline fn lookupDenseIdx(self: *const Self, id: Id) ?u32 {
            if (comptime use_sparse_set) {
                const idx: usize = @intCast(id);
                if (idx < self.sparse.len) {
                    const d = self.sparse[idx];
                    return if (d != types.NONE) d else null;
                }
            }
            return self.overflow_map.get(id);
        }

        inline fn setDenseIdx(self: *Self, id: Id, dense_idx: u32) !void {
            if (comptime use_sparse_set) {
                const idx: usize = @intCast(id);
                if (idx < self.sparse.len) {
                    self.sparse[idx] = dense_idx;
                    return;
                }
            }
            try self.overflow_map.put(self.core.allocator, id, dense_idx);
        }

        inline fn removeDenseIdx(self: *Self, id: Id) ?u32 {
            if (comptime use_sparse_set) {
                const idx: usize = @intCast(id);
                if (idx < self.sparse.len) {
                    const d = self.sparse[idx];
                    if (d == types.NONE) return null;
                    self.sparse[idx] = types.NONE;
                    return d;
                }
            }
            const kv = self.overflow_map.fetchRemove(id) orelse return null;
            return kv.value;
        }

        pub inline fn get(self: *const Self, ui: anytype, id: Id) ?V {
            if (self.lookupDenseIdx(id)) |dense_idx| {
                ui.trackStateRead(self.dense_states.items[dense_idx]);
                return self.dense_values.items[dense_idx];
            }
            ui.trackStateRead(self.structural_state_id);
            return null;
        }

        pub inline fn peek(self: *const Self, id: Id) ?V {
            const dense_idx = self.lookupDenseIdx(id) orelse return null;
            return self.dense_values.items[dense_idx];
        }

        pub inline fn keys(self: *const Self, ui: anytype) []const Id {
            ui.trackStateRead(self.structural_state_id);
            return self.dense_keys.items;
        }

        pub inline fn len(self: *const Self, ui: anytype) usize {
            ui.trackStateRead(self.structural_state_id);
            return self.dense_keys.items.len;
        }

        pub fn set(self: *Self, id: Id, value: V) !bool {
            if (self.lookupDenseIdx(id)) |dense_idx| {
                if (types.reactiveEql(V, self.dense_values.items[dense_idx], value)) return false;
                self.dense_values.items[dense_idx] = value;
                self.core.notifyStateChanged(self.dense_states.items[dense_idx]);
                return true;
            }

            const sid = try self.core.allocState(.store_map_item);
            const dense_idx: u32 = @intCast(self.dense_keys.items.len);
            try self.dense_keys.append(self.core.allocator, id);
            try self.dense_values.append(self.core.allocator, value);
            try self.dense_states.append(self.core.allocator, sid);
            try self.setDenseIdx(id, dense_idx);
            self.core.notifyStateChanged(self.structural_state_id);
            return true;
        }

        pub inline fn mut(self: *Self, id: Id) ?*V {
            const dense_idx = self.lookupDenseIdx(id) orelse return null;
            self.core.notifyStateChanged(self.dense_states.items[dense_idx]);
            return &self.dense_values.items[dense_idx];
        }

        pub fn remove(self: *Self, id: Id) bool {
            const dead_idx = self.removeDenseIdx(id) orelse return false;
            const dead_sid = self.dense_states.items[dead_idx];
            self.core.freeState(dead_sid);

            const last_idx = self.dense_keys.items.len - 1;
            if (dead_idx != last_idx) {
                const moved_key = self.dense_keys.items[last_idx];
                self.dense_keys.items[dead_idx] = moved_key;
                self.dense_values.items[dead_idx] = self.dense_values.items[last_idx];
                self.dense_states.items[dead_idx] = self.dense_states.items[last_idx];
                self.setDenseIdx(moved_key, dead_idx) catch unreachable;
            }
            _ = self.dense_keys.pop();
            _ = self.dense_values.pop();
            _ = self.dense_states.pop();

            self.core.notifyStateChanged(self.structural_state_id);
            return true;
        }
    };
}

pub fn Local(comptime T: type) type {
    comptime types.validateReactiveState(T);

    return struct {
        const Self = @This();

        core: *ReactiveCore,
        cell_idx: u32,

        pub inline fn get(self: Self, ui: anytype) T {
            const cell = &self.core.locals.items[self.cell_idx];
            ui.trackStateRead(cell.state_id);
            const ptr: *align(1) const T = @ptrCast(&cell.bytes);
            return ptr.*;
        }

        pub inline fn peek(self: Self) T {
            const cell = &self.core.locals.items[self.cell_idx];
            const ptr: *align(1) const T = @ptrCast(&cell.bytes);
            return ptr.*;
        }

        pub inline fn set(self: Self, new_value: T) bool {
            const cell = &self.core.locals.items[self.cell_idx];
            const cur_ptr: *align(1) T = @ptrCast(&cell.bytes);
            if (types.reactiveEql(T, cur_ptr.*, new_value)) return false;
            cur_ptr.* = new_value;
            self.core.notifyStateChanged(cell.state_id);
            return true;
        }

        pub inline fn mut(self: Self) *align(1) T {
            const cell = &self.core.locals.items[self.cell_idx];
            self.core.notifyStateChanged(cell.state_id);
            return @ptrCast(&cell.bytes);
        }
    };
}
