//! Adversarial End-to-End Real-Engine Stress Benchmark Suite (Section 16).
//! Measures actual Engine + ReactiveCore + Store/StoreMap + ui.memo + ui.derived +
//! CompactNode + VisualTable + GpuPrimitive packing in -OReleaseFast with:
//!   - PURE CPU cycles (`lfence; rdtsc` / `rdtscp` with ZERO QPC overhead inside the window!)
//!   - Nanoseconds (`QueryPerformanceCounter`) p50 / p95 / p99
//!   - Exact per-frame heap allocations & bytes allocated (`CountingAllocator`)

const std = @import("std");
const suit = @import("suit");
const types = suit.types;
const memory = suit.memory;
const state = suit.state;
const engine = suit.engine;

extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;

inline fn rdtscStart() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("lfence\n\trdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        :
        : .{ .memory = true });
    return (@as(u64, hi) << 32) | lo;
}

inline fn rdtscEnd() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtscp\n\tlfence"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        :
        : .{ .rcx = true, .memory = true });
    return (@as(u64, hi) << 32) | lo;
}

var qpc_freq: i64 = 1;
inline fn nowNs() u64 {
    var c: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    return @intCast(@divTrunc(@as(i128, c) * 1_000_000_000, @as(i128, qpc_freq)));
}

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: usize = 0,
    bytes_allocated: usize = 0,
    peak_live_bytes: usize = 0,
    live_bytes: usize = 0,

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    pub fn resetFrameCounters(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.bytes_allocated = 0;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr);
        if (res != null) {
            self.alloc_count += 1;
            self.bytes_allocated += len;
            self.live_bytes += len;
            if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        }
        return res;
    }

    fn resizeFn(ctx: *anyopaque, memory_buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory_buf, alignment, new_len, ret_addr);
        if (ok) {
            if (new_len > memory_buf.len) {
                const diff = new_len - memory_buf.len;
                self.bytes_allocated += diff;
                self.live_bytes += diff;
                if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
            } else {
                self.live_bytes -= (memory_buf.len - new_len);
            }
        }
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory_buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory_buf, alignment, new_len, ret_addr);
        if (res != null) {
            self.alloc_count += 1;
            if (new_len > memory_buf.len) {
                const diff = new_len - memory_buf.len;
                self.bytes_allocated += diff;
                self.live_bytes += diff;
                if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
            } else {
                self.live_bytes -= (memory_buf.len - new_len);
            }
        }
        return res;
    }

    fn freeFn(ctx: *anyopaque, memory_buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live_bytes -|= memory_buf.len;
        self.child.rawFree(memory_buf, alignment, ret_addr);
    }
};

const BenchStats = struct {
    p50_ns: u64,
    p95_ns: u64,
    p99_ns: u64,
    p50_cyc: u64,
};

fn summarize(ns: []u64, cyc: []u64) BenchStats {
    std.mem.sort(u64, ns, {}, std.sort.asc(u64));
    std.mem.sort(u64, cyc, {}, std.sort.asc(u64));
    const n = ns.len;
    return .{
        .p50_ns = ns[n / 2],
        .p95_ns = ns[(n * 95) / 100],
        .p99_ns = ns[(n * 99) / 100],
        .p50_cyc = cyc[n / 2],
    };
}

fn printRow(name: []const u8, s: BenchStats, allocs: usize, alloc_bytes: usize, extra_memos: u32) void {
    std.debug.print(
        "  {s:<44} | p50: {d:>8} ns ({d:>9} cyc) | p95: {d:>8} ns | p99: {d:>8} ns | allocs: {d:>4} ({d:>7} B) | memos: {d}\n",
        .{ name, s.p50_ns, s.p50_cyc, s.p95_ns, s.p99_ns, allocs, alloc_bytes, extra_memos },
    );
}

const ClipId = u32;
const Clip = struct {
    name: []const u8,
    opacity: f32,
    tint_rgba8: u32,
    is_locked: bool,
};

const ThemeCtx = struct {
    accent: u32,
    scale: f32,
};

const DawApp = struct {
    pub const is_ui_store_container = true;

    clips: state.StoreMap(ClipId, Clip),
    global_zoom: state.Store(f32),
    list_version: state.Store(u32),
    visible_limit: state.Store(usize),
    order: []ClipId,
    read_global_zoom: bool = false,
    sample_btn: types.NodeHandle = types.NodeHandle.invalid,
};

const RowArgs = struct {
    app: *DawApp,
    id: ClipId,
};

fn renderClipRow(ui: *engine.UI, args: RowArgs) void {
    const clip = args.app.clips.get(ui, args.id) orelse return;
    var zoom_boost: f32 = 1.0;
    if (args.app.read_global_zoom) {
        zoom_boost = args.app.global_zoom.get(ui);
    }
    const accent = if (ui.getContext(ThemeCtx)) |t| t.accent else 0xFFFFFFFF;

    _ = ui.beginPanel(.{ .axis = .horizontal, .gap = 6, .height = 24, .bg_rgba8 = clip.tint_rgba8 });
    defer ui.endPanel();

    _ = ui.label(.{ .text = clip.name, .fg_rgba8 = accent });
    _ = ui.slider(.{ .value = clip.opacity * zoom_boost, .min_value = 0.0, .max_value = 4.0 });
    const btn = ui.button(.{ .text = if (clip.is_locked) "L" else "U", .bg_rgba8 = 0x223344FF });
    if (args.id == 42) args.app.sample_btn = btn.node;
}

fn renderDawRoot(ui: *engine.UI, app: *DawApp) void {
    _ = app.list_version.get(ui);
    const lim = app.visible_limit.get(ui);
    if (lim == 0) return;

    ui.pushContext(ThemeCtx, .{ .accent = 0x00CCFFFF, .scale = 1.0 });
    defer ui.popContext(ThemeCtx);

    for (app.order[0..lim]) |cid| {
        ui.memo(cid, renderClipRow, .{ .app = app, .id = cid });
    }
}

fn benchCoreWorkloads(raw_alloc: std.mem.Allocator) !void {
    var counter = CountingAllocator{ .child = raw_alloc };
    const alloc = counter.allocator();

    const N: usize = 10_000;
    const eng = try engine.Engine.init(alloc, .{
        .max_states = N + 2_048,
        .max_memos = N + 512,
        .max_dep_edges = N * 3 + 4_096,
        .max_nodes = N * 5 + 4_096,
        .frame_scratch_bytes = 512 * 1024,
    });
    defer eng.deinit();

    const order = try alloc.alloc(ClipId, N);
    defer alloc.free(order);
    for (0..N) |i| order[i] = @intCast(i);

    var app = DawApp{
        .clips = try state.StoreMap(ClipId, Clip).init(&eng.core, N + 64),
        .global_zoom = try state.Store(f32).init(&eng.core, 1.0),
        .list_version = try state.Store(u32).init(&eng.core, 1),
        .visible_limit = try state.Store(usize).init(&eng.core, N),
        .order = order,
    };
    defer {
        app.clips.deinit();
        app.global_zoom.deinit();
        app.list_version.deinit();
        app.visible_limit.deinit();
    }

    for (0..N) |i| {
        _ = try app.clips.set(@intCast(i), .{
            .name = "AudioTrackClip_00",
            .opacity = 0.5,
            .tint_rgba8 = 0x1E222AFF,
            .is_locked = false,
        });
    }

    std.debug.print("\n  [Peak Engine + 10k Clips RAM] = {d} KB\n\n", .{counter.peak_live_bytes / 1024});

    // --- B1. Cold Mount 10,000 MemoSlots (50,000 retained nodes) ---
    {
        counter.resetFrameCounters();
        const t0 = nowNs();
        const c0 = rdtscStart();
        const st = eng.stepFrame(renderDawRoot, &app);
        const c1 = rdtscEnd();
        const t1 = nowNs();
        const s = BenchStats{ .p50_ns = t1 - t0, .p95_ns = t1 - t0, .p99_ns = t1 - t0, .p50_cyc = c1 - c0 };
        printRow("B1. Cold Mount 10k Memos (50k Nodes)", s, counter.alloc_count, counter.bytes_allocated, st.memos_executed);
    }

    const ITERS_FAST = 200;
    const ITERS_HEAVY = 15;
    var ns_fast: [ITERS_FAST]u64 = undefined;
    var cyc_fast: [ITERS_FAST]u64 = undefined;
    var ns_heavy: [ITERS_HEAVY]u64 = undefined;
    var cyc_heavy: [ITERS_HEAVY]u64 = undefined;

    // --- A1. True Idle (Mode 0) ---
    {
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_FAST) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_fast[it] = nowNs() - t0;
            cyc_fast[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A1. True Idle Mode-0 (10k Memos/50k Nodes)", summarize(&ns_fast, &cyc_fast), counter.alloc_count / ITERS_FAST, counter.bytes_allocated / ITERS_FAST, last_m);
    }

    // --- A2. Mode 1 Fast Hover (1 button hovered) ---
    {
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_FAST) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            eng.setNodeHovered(app.sample_btn, (it & 1) == 0);
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_fast[it] = nowNs() - t0;
            cyc_fast[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A2. Mode-1 Hover 1 Btn (50k Nodes)", summarize(&ns_fast, &cyc_fast), counter.alloc_count / ITERS_FAST, counter.bytes_allocated / ITERS_FAST, last_m);
    }

    // --- A3a. Sparse Edit Warm-L1 (Repeated Edit 1/10k Row, e.g. Dragging 1 Slider!) ---
    {
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_FAST) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            app.clips.mut(42).?.opacity = @as(f32, @floatFromInt((it % 99) + 1)) * 0.01;
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_fast[it] = nowNs() - t0;
            cyc_fast[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A3a. Sparse Edit 1/10k Row (Warm Slider)", summarize(&ns_fast, &cyc_fast), counter.alloc_count / ITERS_FAST, counter.bytes_allocated / ITERS_FAST, last_m);
    }

    // --- A3b. Sparse Edit Cold-Stride (Random 1/10k Row) ---
    {
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_FAST) |it| {
            const id: ClipId = @intCast((it * 97) % N);
            const t0 = nowNs();
            const c0 = rdtscStart();
            app.clips.mut(id).?.opacity = @as(f32, @floatFromInt((it % 99) + 1)) * 0.01;
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_fast[it] = nowNs() - t0;
            cyc_fast[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A3b. Sparse Edit 1/10k Row (Cold Stride)", summarize(&ns_fast, &cyc_fast), counter.alloc_count / ITERS_FAST, counter.bytes_allocated / ITERS_FAST, last_m);
    }

    // --- A6a. 1% Dirty (100 of 10,000 rows) ---
    {
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_FAST) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            for (0..100) |k| {
                const id: ClipId = @intCast((k * 100 + it) % N);
                app.clips.mut(id).?.opacity = @as(f32, @floatFromInt(((it + k) % 99) + 1)) * 0.01;
            }
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_fast[it] = nowNs() - t0;
            cyc_fast[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A6a. 1% Dirty (100/10k Rows End-to-End)", summarize(&ns_fast, &cyc_fast), counter.alloc_count / ITERS_FAST, counter.bytes_allocated / ITERS_FAST, last_m);
    }

    // --- A6b. 30% Dirty (3,000 of 10,000 rows) ---
    {
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_HEAVY) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            for (0..3_000) |k| {
                const id: ClipId = @intCast((k * 3 + it) % N);
                app.clips.mut(id).?.opacity = @as(f32, @floatFromInt(((it + k) % 99) + 1)) * 0.01;
            }
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_heavy[it] = nowNs() - t0;
            cyc_heavy[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A6b. 30% Dirty (3k/10k Rows End-to-End)", summarize(&ns_heavy, &cyc_heavy), counter.alloc_count / ITERS_HEAVY, counter.bytes_allocated / ITERS_HEAVY, last_m);
    }

    // --- B4. Parent Re-Run Fast-Skipping 10,000 Clean Child Memos (Same Order) ---
    {
        counter.resetFrameCounters();
        var last_sk: u32 = 0;
        for (0..ITERS_HEAVY) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = app.list_version.set(@intCast(it + 10));
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_heavy[it] = nowNs() - t0;
            cyc_heavy[it] = c1 - c0;
            last_sk = st.memos_skipped_clean;
        }
        printRow("B4. Parent Re-Run Skip 10k Clean Memos", summarize(&ns_heavy, &cyc_heavy), counter.alloc_count / ITERS_HEAVY, counter.bytes_allocated / ITERS_HEAVY, last_sk);
    }

    // --- B3. Reorder 10,000 Keyed Child Memos (Reverse Order Every Frame!) ---
    {
        counter.resetFrameCounters();
        var last_sk: u32 = 0;
        for (0..ITERS_HEAVY) |it| {
            std.mem.reverse(ClipId, app.order);
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = app.list_version.set(@intCast(it + 100));
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_heavy[it] = nowNs() - t0;
            cyc_heavy[it] = c1 - c0;
            last_sk = st.memos_skipped_clean;
        }
        printRow("B3. Keyed Reorder 10k Clean Memos", summarize(&ns_heavy, &cyc_heavy), counter.alloc_count / ITERS_HEAVY, counter.bytes_allocated / ITERS_HEAVY, last_sk);
    }

    // --- A5. Global Broadcast Storm: 1 Store -> 10,000 Subscribed MemoSlots ---
    {
        app.read_global_zoom = true;
        for (0..N) |i| _ = app.clips.mut(@intCast(i));
        _ = eng.stepFrame(renderDawRoot, &app);

        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS_HEAVY) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = app.global_zoom.set(1.0 + @as(f32, @floatFromInt(it + 1)) * 0.05);
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_heavy[it] = nowNs() - t0;
            cyc_heavy[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A5. 1 Store -> 10k Subscribed Memos Storm", summarize(&ns_heavy, &cyc_heavy), counter.alloc_count / ITERS_HEAVY, counter.bytes_allocated / ITERS_HEAVY, last_m);
        app.read_global_zoom = false;
    }

    // --- B2c. Tail Partial Unmount (Unmount last 5,000 of 10,000 Memos -> O(1) Doubly-Linked Test!) ---
    {
        var ns_tail: [3]u64 = undefined;
        var cyc_tail: [3]u64 = undefined;
        for (0..3) |it| {
            counter.resetFrameCounters();
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = app.visible_limit.set(N / 2);
            _ = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_tail[it] = nowNs() - t0;
            cyc_tail[it] = c1 - c0;

            _ = app.visible_limit.set(N);
            _ = eng.stepFrame(renderDawRoot, &app);
        }
        printRow("B2c. Tail Unmount 5k/10k Memos (25k Nodes)", summarize(&ns_tail, &cyc_tail), counter.alloc_count, 0, 1);
    }

    // --- B2a / B2b. Mass Unmount & Remount 10,000 MemoSlots (50,000 Nodes) ---
    {
        var ns_unm: [3]u64 = undefined;
        var cyc_unm: [3]u64 = undefined;
        var ns_rem: [3]u64 = undefined;
        var cyc_rem: [3]u64 = undefined;
        var unm_allocs: usize = 0;
        var rem_allocs: usize = 0;
        var rem_bytes: usize = 0;

        for (0..3) |it| {
            counter.resetFrameCounters();
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = app.visible_limit.set(0);
            _ = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_unm[it] = nowNs() - t0;
            cyc_unm[it] = c1 - c0;
            unm_allocs = counter.alloc_count;

            counter.resetFrameCounters();
            const t2 = nowNs();
            const c2 = rdtscStart();
            _ = app.visible_limit.set(N);
            _ = eng.stepFrame(renderDawRoot, &app);
            const c3 = rdtscEnd();
            ns_rem[it] = nowNs() - t2;
            cyc_rem[it] = c3 - c2;
            rem_allocs = counter.alloc_count;
            rem_bytes = counter.bytes_allocated;
        }
        printRow("B2a. Mass Unmount 10k Memos (50k Nodes!)", summarize(&ns_unm, &cyc_unm), unm_allocs, 0, 1);
        printRow("B2b. Mass Remount 10k Memos (50k Nodes!)", summarize(&ns_rem, &cyc_rem), rem_allocs, rem_bytes, N + 1);
    }
}

fn benchAdversarialTraps(raw_alloc: std.mem.Allocator) !void {
    var counter = CountingAllocator{ .child = raw_alloc };
    const alloc = counter.allocator();

    // --- B5. Multi-Dep (32 Stores read in order + 16 Dynamic Branch Toggles) ---
    {
        const eng = try engine.Engine.init(alloc, .{});
        defer eng.deinit();

        const MultiApp = struct {
            pub const is_ui_store_container = true;
            stores: [32]state.Store(u32),
            toggle: state.Store(bool),
            sum: u64 = 0,
        };
        var mapp: MultiApp = undefined;
        for (0..32) |i| mapp.stores[i] = try state.Store(u32).init(&eng.core, @intCast(i));
        mapp.toggle = try state.Store(bool).init(&eng.core, true);
        defer {
            for (0..32) |i| mapp.stores[i].deinit();
            mapp.toggle.deinit();
        }

        const MultiFn = struct {
            fn render(ui: *engine.UI, args: struct { a: *MultiApp }) void {
                var acc: u64 = 0;
                for (0..16) |i| acc += args.a.stores[i].get(ui);
                if (args.a.toggle.get(ui)) {
                    for (16..32) |i| acc += args.a.stores[i].get(ui);
                }
                args.a.sum +%= acc;
            }
            fn root(ui: *engine.UI, a: *MultiApp) void {
                ui.memo(@as(u32, 1), render, .{ .a = a });
            }
        };

        _ = eng.stepFrame(MultiFn.root, &mapp);

        const ITERS = 500;
        var ns_steady: [ITERS]u64 = undefined;
        var cyc_steady: [ITERS]u64 = undefined;
        counter.resetFrameCounters();
        for (0..ITERS) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = mapp.stores[0].set(@intCast(it + 100));
            _ = eng.stepFrame(MultiFn.root, &mapp);
            const c1 = rdtscEnd();
            ns_steady[it] = nowNs() - t0;
            cyc_steady[it] = c1 - c0;
        }
        printRow("B5a. 32-Dep Steady Rebuild (dep_cursor)", summarize(&ns_steady, &cyc_steady), counter.alloc_count / ITERS, counter.bytes_allocated / ITERS, 1);

        var ns_dyn: [ITERS]u64 = undefined;
        var cyc_dyn: [ITERS]u64 = undefined;
        counter.resetFrameCounters();
        for (0..ITERS) |it| {
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = mapp.toggle.set((it & 1) == 0);
            _ = eng.stepFrame(MultiFn.root, &mapp);
            const c1 = rdtscEnd();
            ns_dyn[it] = nowNs() - t0;
            cyc_dyn[it] = c1 - c0;
        }
        printRow("B5b. 32-Dep Dynamic 16-Edge Churn/Frame", summarize(&ns_dyn, &cyc_dyn), counter.alloc_count / ITERS, counter.bytes_allocated / ITERS, 1);
    }

    // --- B6. Immediate-Mode Bulk Flat Mount (1 Memo emitting 2,000 flat Labels) ---
    {
        const eng = try engine.Engine.init(alloc, .{ .max_nodes = 4_096 });
        defer eng.deinit();
        var tick = try state.Store(u32).init(&eng.core, 0);
        defer tick.deinit();

        const BulkApp = struct {
            pub const is_ui_store_container = true;
            tick: *state.Store(u32),
            show: bool = true,
        };
        var bapp = BulkApp{ .tick = &tick };

        const BulkFn = struct {
            fn root(ui: *engine.UI, a: *BulkApp) void {
                _ = a.tick.get(ui);
                if (!a.show) return;
                for (0..2_000) |_| {
                    _ = ui.label(.{ .text = "FlatImmediateWidget" });
                }
            }
        };

        counter.resetFrameCounters();
        const t0 = nowNs();
        const c0 = rdtscStart();
        _ = eng.stepFrame(BulkFn.root, &bapp);
        const mount_cyc = rdtscEnd() - c0;
        const mount_ns = nowNs() - t0;
        printRow("B6a. Flat Immediate Mount 2,000 Labels", .{ .p50_ns = mount_ns, .p95_ns = mount_ns, .p99_ns = mount_ns, .p50_cyc = mount_cyc }, counter.alloc_count, counter.bytes_allocated, 1);

        const ITERS = 50;
        var ns_upd: [ITERS]u64 = undefined;
        var cyc_upd: [ITERS]u64 = undefined;
        counter.resetFrameCounters();
        for (0..ITERS) |it| {
            const t1 = nowNs();
            const c1 = rdtscStart();
            _ = tick.set(@intCast(it + 1));
            _ = eng.stepFrame(BulkFn.root, &bapp);
            const c2 = rdtscEnd();
            ns_upd[it] = nowNs() - t1;
            cyc_upd[it] = c2 - c1;
        }
        printRow("B6b. Flat Immediate Steady Diff 2k Labels", summarize(&ns_upd, &cyc_upd), counter.alloc_count / ITERS, counter.bytes_allocated / ITERS, 1);
    }

    // --- D1. 256 Active Derived Nodes + No-Change Output Cutoff ---
    {
        const eng = try engine.Engine.init(alloc, .{ .max_states = 4_096, .max_memos = 1_024, .max_dep_edges = 4_096 });
        defer eng.deinit();

        const DerivedApp = struct {
            pub const is_ui_store_container = true;
            inputs: [256]state.Store(i32),
            sink: u64 = 0,
        };
        var dapp: DerivedApp = undefined;
        for (0..256) |i| dapp.inputs[i] = try state.Store(i32).init(&eng.core, @intCast(i * 2));
        defer for (0..256) |i| dapp.inputs[i].deinit();

        const DFn = struct {
            fn isEven(ui: *engine.UI, args: struct { a: *DerivedApp, idx: u32 }) bool {
                return @mod(args.a.inputs[args.idx].get(ui), 2) == 0;
            }
            fn consumer(ui: *engine.UI, args: struct { a: *DerivedApp, idx: u32 }) void {
                const p = ui.derived(isEven, .{ .a = args.a, .idx = args.idx });
                args.a.sink +%= @intFromBool(p);
            }
            fn root(ui: *engine.UI, a: *DerivedApp) void {
                for (0..256) |i| {
                    ui.memo(@as(u32, @intCast(i)), consumer, .{ .a = a, .idx = @intCast(i) });
                }
            }
        };

        _ = eng.stepFrame(DFn.root, &dapp);

        const ITERS = 200;
        var ns_cut: [ITERS]u64 = undefined;
        var cyc_cut: [ITERS]u64 = undefined;
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS) |it| {
            const target: usize = (it * 37) & 255;
            const t0 = nowNs();
            const c0 = rdtscStart();
            _ = dapp.inputs[target].set(@intCast((it + 2) * 2));
            const st = eng.stepFrame(DFn.root, &dapp);
            const c1 = rdtscEnd();
            ns_cut[it] = nowNs() - t0;
            cyc_cut[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("D1. Derived No-Change Cutoff (256 Active)", summarize(&ns_cut, &cyc_cut), counter.alloc_count / ITERS, counter.bytes_allocated / ITERS, last_m);
    }

    // --- A4. Extreme Scale: 50,000 StoreMap Rows / 250,000 Nodes, 1 Sparse Edit ---
    {
        const N50: usize = 50_000;
        const eng = try engine.Engine.init(alloc, .{
            .max_states = N50 + 1024,
            .max_memos = N50 + 256,
            .max_dep_edges = N50 * 2 + 2048,
            .max_nodes = N50 * 5 + 2048,
            .frame_scratch_bytes = 512 * 1024,
        });
        defer eng.deinit();

        const order = try alloc.alloc(ClipId, N50);
        defer alloc.free(order);
        for (0..N50) |i| order[i] = @intCast(i);

        var app = DawApp{
            .clips = try state.StoreMap(ClipId, Clip).init(&eng.core, N50 + 64),
            .global_zoom = try state.Store(f32).init(&eng.core, 1.0),
            .list_version = try state.Store(u32).init(&eng.core, 1),
            .visible_limit = try state.Store(usize).init(&eng.core, N50),
            .order = order,
        };
        defer {
            app.clips.deinit();
            app.global_zoom.deinit();
            app.list_version.deinit();
            app.visible_limit.deinit();
        }
        for (0..N50) |i| {
            _ = try app.clips.set(@intCast(i), .{ .name = "Clip", .opacity = 0.5, .tint_rgba8 = 0x112233FF, .is_locked = false });
        }
        _ = eng.stepFrame(renderDawRoot, &app);

        const ITERS = 200;
        var ns_50k: [ITERS]u64 = undefined;
        var cyc_50k: [ITERS]u64 = undefined;
        counter.resetFrameCounters();
        var last_m: u32 = 0;
        for (0..ITERS) |it| {
            const id: ClipId = @intCast((it * 197) % N50);
            const t0 = nowNs();
            const c0 = rdtscStart();
            app.clips.mut(id).?.opacity = @as(f32, @floatFromInt((it % 99) + 1)) * 0.01;
            const st = eng.stepFrame(renderDawRoot, &app);
            const c1 = rdtscEnd();
            ns_50k[it] = nowNs() - t0;
            cyc_50k[it] = c1 - c0;
            last_m = st.memos_executed;
        }
        printRow("A4. Sparse Edit 1/50k Row (250k Nodes!)", summarize(&ns_50k, &cyc_50k), counter.alloc_count / ITERS, counter.bytes_allocated / ITERS, last_m);
    }
}

pub fn main() !void {
    _ = QueryPerformanceFrequency(&qpc_freq);
    std.debug.print("\n========================================================================================================================================\n", .{});
    std.debug.print("  ADVERSARIAL END-TO-END REAL-ENGINE STRESS BENCHMARK (-OReleaseFast)\n", .{});
    std.debug.print("========================================================================================================================================\n", .{});
    try benchCoreWorkloads(std.heap.page_allocator);
    std.debug.print("----------------------------------------------------------------------------------------------------------------------------------------\n", .{});
    try benchAdversarialTraps(std.heap.page_allocator);
    std.debug.print("========================================================================================================================================\n", .{});
}
