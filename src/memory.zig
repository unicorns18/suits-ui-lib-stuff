//! L1: Preallocated zero-frame-heap memory primitives.
//! - `HierarchicalBitset`: 2-level u64 bitset (O(1) idle check, @ctz monotonic address scan).
//! - `FrameBumpArena`: O(1)-reset per-frame scratch arena (0 syscalls/allocs per frame).
//! - `FixedPool(T)`: Preallocated O(1) index free-list slab for DepEdges, MemoSlots, etc.
//! - `ArgSlab`: Power-of-2 segregated free-list slab with comptime-specialized inline word compares.

const std = @import("std");
const types = @import("types.zig");

/// 2-level hierarchical bitset supporting up to 262,144 slots per instance
/// (64 L0 bits * 64 L1 words/bit * 64 bits/word = 262,144 bits = 32 KB L2).
/// `isAnySet()` is a single register check (`l0_summary != 0`, <1 ns).
pub const HierarchicalBitset = struct {
    l0_summary: u64 = 0,
    l1_groups: [64]u64 = @splat(0),
    l2_words: []u64,
    capacity: usize,
    set_estimate: usize = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !HierarchicalBitset {
        const capped = @min(capacity, 64 * 64 * 64);
        const num_words = (capped + 63) / 64;
        const words = try allocator.alloc(u64, @max(num_words, 1));
        @memset(words, 0);
        return .{
            .l2_words = words,
            .capacity = capped,
        };
    }

    pub fn deinit(self: *HierarchicalBitset, allocator: std.mem.Allocator) void {
        allocator.free(self.l2_words);
    }

    pub inline fn isAnySet(self: *const HierarchicalBitset) bool {
        return self.l0_summary != 0;
    }

    pub inline fn set(self: *HierarchicalBitset, idx: u32) void {
        std.debug.assert(idx < self.capacity);
        const w_idx: usize = idx >> 6;
        const mask: u64 = @as(u64, 1) << @intCast(idx & 63);
        const prev = self.l2_words[w_idx];
        if ((prev & mask) == 0) {
            self.l2_words[w_idx] = prev | mask;
            const g_idx: usize = w_idx >> 6;
            self.l1_groups[g_idx] |= (@as(u64, 1) << @intCast(w_idx & 63));
            self.l0_summary |= (@as(u64, 1) << @intCast(g_idx));
            self.set_estimate += 1;
        }
    }

    pub inline fn clearBit(self: *HierarchicalBitset, idx: u32) void {
        if (idx >= self.capacity) return;
        const w_idx: usize = idx >> 6;
        const mask: u64 = @as(u64, 1) << @intCast(idx & 63);
        const next = self.l2_words[w_idx] & ~mask;
        self.l2_words[w_idx] = next;
        if (next == 0) {
            const g_idx: usize = w_idx >> 6;
            const g_next = self.l1_groups[g_idx] & ~(@as(u64, 1) << @intCast(w_idx & 63));
            self.l1_groups[g_idx] = g_next;
            if (g_next == 0) {
                self.l0_summary &= ~(@as(u64, 1) << @intCast(g_idx));
            }
        }
    }

    pub inline fn isSet(self: *const HierarchicalBitset, idx: u32) bool {
        if (idx >= self.capacity) return false;
        return (self.l2_words[idx >> 6] & (@as(u64, 1) << @intCast(idx & 63))) != 0;
    }

    pub fn clearAll(self: *HierarchicalBitset) void {
        var l0 = self.l0_summary;
        while (l0 != 0) {
            const g = @ctz(l0);
            l0 &= l0 - 1;
            var l1 = self.l1_groups[g];
            self.l1_groups[g] = 0;
            while (l1 != 0) {
                const w_off = @ctz(l1);
                l1 &= l1 - 1;
                self.l2_words[(g << 6) + w_off] = 0;
            }
        }
        self.l0_summary = 0;
        self.set_estimate = 0;
    }

    /// Stateful `@ctz` iterator that yields dirty indices in strictly increasing memory order
    /// while clearing visited bits in-place in O(set_bits).
    pub const DrainIterator = struct {
        bs: *HierarchicalBitset,
        cur_g: usize = 0,
        cur_l1: u64 = 0,
        cur_w_idx: usize = 0,
        cur_l2: u64 = 0,

        pub inline fn next(it: *DrainIterator) ?u32 {
            if (it.cur_l2 != 0) {
                const bit = @ctz(it.cur_l2);
                it.cur_l2 &= it.cur_l2 - 1;
                return @intCast((it.cur_w_idx << 6) + bit);
            }
            return it.nextSlow();
        }

        fn nextSlow(it: *DrainIterator) ?u32 {
            while (true) {
                if (it.cur_l1 != 0) {
                    const w_off = @ctz(it.cur_l1);
                    it.cur_l1 &= it.cur_l1 - 1;
                    it.cur_w_idx = (it.cur_g << 6) + w_off;
                    const w = it.bs.l2_words[it.cur_w_idx];
                    it.bs.l2_words[it.cur_w_idx] = 0;
                    if (w != 0) {
                        const bit = @ctz(w);
                        it.cur_l2 = w & (w - 1);
                        return @intCast((it.cur_w_idx << 6) + bit);
                    }
                    continue;
                }
                if (it.bs.l0_summary != 0) {
                    const g = @ctz(it.bs.l0_summary);
                    it.bs.l0_summary &= it.bs.l0_summary - 1;
                    it.cur_g = g;
                    it.cur_l1 = it.bs.l1_groups[g];
                    it.bs.l1_groups[g] = 0;
                    continue;
                }
                it.bs.set_estimate = 0;
                return null;
            }
        }
    };

    pub inline fn drain(self: *HierarchicalBitset) DrainIterator {
        return .{ .bs = self };
    }
};

/// Fixed-capacity per-frame bump arena. Resetting at end of frame is `offset = 0` (0 syscalls).
pub const FrameBumpArena = struct {
    buf: []align(16) u8,
    offset: usize = 0,

    pub fn init(allocator: std.mem.Allocator, byte_capacity: usize) !FrameBumpArena {
        const buf = try allocator.alignedAlloc(u8, .@"16", byte_capacity);
        return .{ .buf = buf, .offset = 0 };
    }

    pub fn deinit(self: *FrameBumpArena, allocator: std.mem.Allocator) void {
        allocator.free(self.buf);
    }

    pub inline fn reset(self: *FrameBumpArena) void {
        self.offset = 0;
    }

    pub inline fn allocSlice(self: *FrameBumpArena, comptime T: type, count: usize) ![]T {
        const align_mask = @alignOf(T) - 1;
        const aligned_off = (self.offset + align_mask) & ~align_mask;
        const byte_len = count * @sizeOf(T);
        if (aligned_off + byte_len > self.buf.len) return error.OutOfFrameScratch;
        self.offset = aligned_off + byte_len;
        const ptr: [*]T = @ptrCast(@alignCast(self.buf.ptr + aligned_off));
        return ptr[0..count];
    }
};

/// Preallocated O(1) index pool using an explicit free-list + high-water bump cursor.
/// Zero heap allocations during normal frame operation.
pub fn FixedPool(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T,
        free_stack: []u32,
        free_top: usize = 0,
        high_water: u32 = 0,

        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            const items = try allocator.alloc(T, capacity);
            errdefer allocator.free(items);
            const free_stack = try allocator.alloc(u32, capacity);
            // Pre-fault OS virtual pages (1 byte/4KB) to eliminate first-frame Cold Mount page-fault spikes!
            const raw_items: [*]u8 = @ptrCast(items.ptr);
            const items_bytes = capacity * @sizeOf(T);
            var off: usize = 0;
            while (off < items_bytes) : (off += 4096) raw_items[off] = 0;
            return .{
                .items = items,
                .free_stack = free_stack,
            };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.items);
            allocator.free(self.free_stack);
        }

        pub inline fn acquire(self: *Self) !u32 {
            if (self.free_top > 0) {
                self.free_top -= 1;
                return self.free_stack[self.free_top];
            }
            if (self.high_water >= self.items.len) return error.PoolCapacityExceeded;
            const idx = self.high_water;
            self.high_water += 1;
            return idx;
        }

        pub inline fn release(self: *Self, idx: u32) void {
            std.debug.assert(idx < self.high_water);
            self.free_stack[self.free_top] = idx;
            self.free_top += 1;
        }

        pub inline fn activeCount(self: *const Self) usize {
            return @as(usize, self.high_water) - self.free_top;
        }
    };
}

/// Segregated power-of-2 argument slab for MemoSlot captured arguments + ContextId.
/// Handle format (`u32`):
/// - `NONE (0xFFFF_FFFF)` -> 0-byte args AND root context (`context_id == 0`), 0 bytes used!
/// - Otherwise: `bits[31..29] = size_class (0..4 => 16B, 32B, 64B, 128B, 256B)`, `bits[28..0] = slot_idx`.
/// Each slot holds an 8-byte aligned header `{ byte_len: u16, context_id: u16, _pad: u32 }`
/// followed by up to 248 bytes of 8-byte aligned argument payload.
pub const ArgSlab = struct {
    pub const NUM_CLASSES = 5;
    pub const CLASS_SIZES: [NUM_CLASSES]usize = .{ 16, 32, 64, 128, 256 };
    pub const HEADER_BYTES: usize = 8;

    pub const Header = extern struct {
        byte_len: u16,
        context_id: types.ContextId,
        _pad: u32 = 0,
    };

    pub const WriteResult = struct {
        handle: u32,
        changed: bool,
        ptr: ?*align(8) const anyopaque,
    };

    buffers: [NUM_CLASSES][]align(8) u8,
    free_lists: [NUM_CLASSES][]u32,
    free_tops: [NUM_CLASSES]usize = @splat(0),
    high_waters: [NUM_CLASSES]u32 = @splat(0),
    caps: [NUM_CLASSES]u32,

    pub fn init(allocator: std.mem.Allocator, max_memos: u32) !ArgSlab {
        var self: ArgSlab = undefined;
        self.free_tops = @splat(0);
        self.high_waters = @splat(0);
        // Right-sized class ratios: 95%+ of memo args are 8..24 bytes (classes 0 & 1).
        const divs: [NUM_CLASSES]u32 = .{ 1, 1, 8, 32, 64 };
        for (0..NUM_CLASSES) |c| {
            const cap = @max(@as(u32, 64), (max_memos + divs[c] - 1) / divs[c]);
            self.caps[c] = cap;
            self.buffers[c] = try allocator.alignedAlloc(u8, .@"8", @as(usize, cap) * CLASS_SIZES[c]);
            var off: usize = 0;
            while (off < self.buffers[c].len) : (off += 4096) self.buffers[c][off] = 0;
            self.free_lists[c] = try allocator.alloc(u32, cap);
        }
        return self;
    }

    pub fn deinit(self: *ArgSlab, allocator: std.mem.Allocator) void {
        for (0..NUM_CLASSES) |c| {
            allocator.free(self.buffers[c]);
            allocator.free(self.free_lists[c]);
        }
    }

    inline fn classForPayloadComptime(comptime payload_len: usize) u3 {
        const total = HEADER_BYTES + payload_len;
        inline for (CLASS_SIZES, 0..) |cs, i| {
            if (total <= cs) return @intCast(i);
        }
        @compileError("MemoSlot captured Args exceed 248 bytes!");
    }

    fn classForPayload(payload_len: usize) !u3 {
        const total = HEADER_BYTES + payload_len;
        inline for (CLASS_SIZES, 0..) |cs, i| {
            if (total <= cs) return @intCast(i);
        }
        return error.MemoArgsTooLarge;
    }

    /// Comptime-specialized fast path used by Zig `ui.memo`:
    /// Eliminates runtime class dispatch, compiles equality to 1-3 inline register compares,
    /// and returns the aligned payload pointer directly without a second `read()` lookup!
    pub inline fn writeOrUpdateComptime(
        self: *ArgSlab,
        comptime ArgsT: type,
        existing_handle: u32,
        context_id: types.ContextId,
        args: *const ArgsT,
    ) !WriteResult {
        const arg_len = @sizeOf(ArgsT);
        if (comptime arg_len == 0) {
            if (context_id == 0) {
                if (existing_handle != types.NONE) {
                    self.free(existing_handle);
                    return .{ .handle = types.NONE, .changed = true, .ptr = null };
                }
                return .{ .handle = types.NONE, .changed = false, .ptr = null };
            }
        }

        const c_u3: u3 = comptime classForPayloadComptime(arg_len);
        const c: usize = c_u3;
        const stride = comptime CLASS_SIZES[c];
        const expected_hdr: u32 = (@as(u32, context_id) << 16) | @as(u32, arg_len);

        if (existing_handle != types.NONE) {
            const old_class: u3 = @intCast(existing_handle >> 29);
            const old_slot: usize = existing_handle & 0x1FFF_FFFF;
            if (old_class == c_u3) {
                const base: [*]align(8) u8 = @alignCast(self.buffers[c].ptr + old_slot * stride);
                const hdr_u32: *u32 = @ptrCast(base);
                const payload_ptr: *align(8) ArgsT = @ptrCast(@alignCast(base + HEADER_BYTES));

                const hdr_match = (hdr_u32.* == expected_hdr);
                // Padding-safe field-wise register comparison (prevents spurious rebuilds from undefined struct padding!)
                const body_match = if (comptime arg_len == 0)
                    true
                else
                    types.reactiveEql(ArgsT, payload_ptr.*, args.*);

                if (hdr_match and body_match) {
                    return .{
                        .handle = existing_handle,
                        .changed = false,
                        .ptr = if (comptime arg_len == 0) null else @ptrCast(payload_ptr),
                    };
                }
                hdr_u32.* = expected_hdr;
                if (comptime arg_len > 0) {
                    payload_ptr.* = args.*;
                }
                return .{
                    .handle = existing_handle,
                    .changed = true,
                    .ptr = if (comptime arg_len == 0) null else @ptrCast(payload_ptr),
                };
            }
            self.free(existing_handle);
        }

        const slot = try self.allocSlot(c);
        const base: [*]align(8) u8 = @alignCast(self.buffers[c].ptr + @as(usize, slot) * stride);
        const hdr_u32: *u32 = @ptrCast(base);
        hdr_u32.* = expected_hdr;
        const payload_ptr: *align(8) ArgsT = @ptrCast(@alignCast(base + HEADER_BYTES));
        if (comptime arg_len > 0) {
            payload_ptr.* = args.*;
        }
        return .{
            .handle = (@as(u32, c_u3) << 29) | slot,
            .changed = true,
            .ptr = if (comptime arg_len == 0) null else @ptrCast(payload_ptr),
        };
    }

    inline fn inlineBytesEql(comptime N: usize, a: [*]const u8, b: [*]const u8) bool {
        if (comptime N == 4) {
            return @as(*align(1) const u32, @ptrCast(a)).* == @as(*align(1) const u32, @ptrCast(b)).*;
        } else if (comptime N == 8) {
            return @as(*align(1) const u64, @ptrCast(a)).* == @as(*align(1) const u64, @ptrCast(b)).*;
        } else if (comptime N == 12) {
            return (@as(*align(1) const u64, @ptrCast(a)).* == @as(*align(1) const u64, @ptrCast(b)).*) and
                (@as(*align(1) const u32, @ptrCast(a + 8)).* == @as(*align(1) const u32, @ptrCast(b + 8)).*);
        } else if (comptime N == 16) {
            const va: @Vector(2, u64) = @bitCast(a[0..16].*);
            const vb: @Vector(2, u64) = @bitCast(b[0..16].*);
            return @reduce(.And, va == vb);
        } else if (comptime N == 24) {
            const va: @Vector(2, u64) = @bitCast(a[0..16].*);
            const vb: @Vector(2, u64) = @bitCast(b[0..16].*);
            return @reduce(.And, va == vb) and
                (@as(*align(1) const u64, @ptrCast(a + 16)).* == @as(*align(1) const u64, @ptrCast(b + 16)).*);
        } else {
            return std.mem.eql(u8, a[0..N], b[0..N]);
        }
    }

    /// Runtime-sized path used by C ABI `suit_memo`.
    pub fn writeOrUpdate(
        self: *ArgSlab,
        existing_handle: u32,
        context_id: types.ContextId,
        arg_bytes: []const u8,
    ) !WriteResult {
        if (arg_bytes.len == 0 and context_id == 0) {
            if (existing_handle != types.NONE) {
                self.free(existing_handle);
                return .{ .handle = types.NONE, .changed = true, .ptr = null };
            }
            return .{ .handle = types.NONE, .changed = false, .ptr = null };
        }

        const needed_class = try classForPayload(arg_bytes.len);
        if (existing_handle != types.NONE) {
            const old_class: u3 = @intCast(existing_handle >> 29);
            const old_slot: usize = existing_handle & 0x1FFF_FFFF;
            if (old_class == needed_class) {
                const base: [*]align(8) u8 = @alignCast(self.buffers[old_class].ptr + old_slot * CLASS_SIZES[old_class]);
                const hdr: *Header = @ptrCast(base);
                const payload = (base + HEADER_BYTES)[0..arg_bytes.len];
                const ptr: ?*align(8) const anyopaque = if (arg_bytes.len == 0) null else @ptrCast(@alignCast(base + HEADER_BYTES));
                if (hdr.byte_len == arg_bytes.len and hdr.context_id == context_id and std.mem.eql(u8, payload, arg_bytes)) {
                    return .{ .handle = existing_handle, .changed = false, .ptr = ptr };
                }
                hdr.byte_len = @intCast(arg_bytes.len);
                hdr.context_id = context_id;
                @memcpy(payload, arg_bytes);
                return .{ .handle = existing_handle, .changed = true, .ptr = ptr };
            }
            self.free(existing_handle);
        }

        const c: usize = needed_class;
        const slot = try self.allocSlot(c);
        const base: [*]align(8) u8 = @alignCast(self.buffers[c].ptr + @as(usize, slot) * CLASS_SIZES[c]);
        const hdr: *Header = @ptrCast(base);
        hdr.* = .{ .byte_len = @intCast(arg_bytes.len), .context_id = context_id };
        if (arg_bytes.len > 0) {
            @memcpy((base + HEADER_BYTES)[0..arg_bytes.len], arg_bytes);
        }
        return .{
            .handle = (@as(u32, needed_class) << 29) | slot,
            .changed = true,
            .ptr = if (arg_bytes.len == 0) null else @ptrCast(@alignCast(base + HEADER_BYTES)),
        };
    }

    inline fn allocSlot(self: *ArgSlab, c: usize) !u32 {
        if (self.free_tops[c] > 0) {
            self.free_tops[c] -= 1;
            return self.free_lists[c][self.free_tops[c]];
        }
        if (self.high_waters[c] >= self.caps[c]) return error.ArgSlabCapacityExceeded;
        const s = self.high_waters[c];
        self.high_waters[c] += 1;
        return s;
    }

    pub inline fn read(self: *const ArgSlab, handle: u32) struct { context_id: types.ContextId, bytes: []align(8) const u8 } {
        if (handle == types.NONE) {
            const empty: []align(8) const u8 = &.{};
            return .{ .context_id = 0, .bytes = empty };
        }
        const c: usize = handle >> 29;
        const slot: usize = handle & 0x1FFF_FFFF;
        const base: [*]align(8) const u8 = @alignCast(self.buffers[c].ptr + slot * CLASS_SIZES[c]);
        const hdr: *const Header = @ptrCast(base);
        const payload: [*]align(8) const u8 = @alignCast(base + HEADER_BYTES);
        return .{ .context_id = hdr.context_id, .bytes = payload[0..hdr.byte_len] };
    }

    pub inline fn free(self: *ArgSlab, handle: u32) void {
        if (handle == types.NONE) return;
        const c: usize = handle >> 29;
        const slot: u32 = handle & 0x1FFF_FFFF;
        self.free_lists[c][self.free_tops[c]] = slot;
        self.free_tops[c] += 1;
    }
};
