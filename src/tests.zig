const std = @import("std");
const types = @import("types.zig");
const memory = @import("memory.zig");
const state = @import("state.zig");
const engine = @import("engine.zig");

const ClipId = u32;

const Clip = struct {
    name: []const u8,
    opacity: f32,
    is_locked: bool,
};

const ThemeCtx = struct {
    accent_rgba8: u32,
};

const TestApp = struct {
    pub const is_ui_store_container = true;

    clips: state.StoreMap(ClipId, Clip),
    show_inspector: state.Store(bool),
    inspector_zoom: state.Store(f32),
    click_counter: state.Store(u32),
    active_tab: state.Store(u32),

    // Telemetry counters for exact test assertions
    row_executions: u32 = 0,
    last_seen_accent: u32 = 0,
    mount_fires: u32 = 0,
    tab_change_fires: u32 = 0,
    header_seen_count: u32 = 0,
    increment_btn_handle: types.NodeHandle = types.NodeHandle.invalid,
    row42_btn_handle: types.NodeHandle = types.NodeHandle.invalid,
};

const RowArgs = struct {
    app: *TestApp,
    id: ClipId,
};

fn renderClipRow(ui: *engine.UI, args: RowArgs) void {
    args.app.row_executions += 1;
    if (ui.onMount()) {
        args.app.mount_fires += 1;
    }
    if (ui.getContext(ThemeCtx)) |theme| {
        args.app.last_seen_accent = theme.accent_rgba8;
    }

    const clip = args.app.clips.get(ui, args.id) orelse return;
    _ = ui.beginPanel(.{ .axis = .horizontal, .gap = 8, .height = 28 });
    defer ui.endPanel();

    _ = ui.label(.{ .text = clip.name });
    _ = ui.slider(.{ .value = clip.opacity, .min_value = 0.0, .max_value = 1.0 });
    const btn = ui.button(.{ .text = if (clip.is_locked) "Locked" else "Lock", .bg_rgba8 = 0x335577FF });
    if (args.id == 42) {
        args.app.row42_btn_handle = btn.node;
    }
}

fn renderHeader(ui: *engine.UI, args: struct { app: *TestApp }) void {
    const c = args.app.click_counter.get(ui);
    args.app.header_seen_count = c;
    _ = ui.label(.{ .text = "Header" });
}

fn renderBodyControls(ui: *engine.UI, args: struct { app: *TestApp }) void {
    const tab = args.app.active_tab.get(ui);
    if (ui.onChange(tab)) {
        args.app.tab_change_fires += 1;
    }

    // Dynamic dependency test: only reads `inspector_zoom` when `show_inspector == true`
    if (args.app.show_inspector.get(ui)) {
        const z = args.app.inspector_zoom.get(ui);
        _ = ui.slider(.{ .value = z, .min_value = 0.5, .max_value = 4.0 });
    }

    const btn = ui.button(.{ .text = "Increment" });
    args.app.increment_btn_handle = btn.node;
    if (btn.clicked) {
        // Re-entrant mutation DURING Pass 1 UI construction!
        _ = args.app.click_counter.set(args.app.click_counter.peek() + 1);
    }
}

fn renderRootApp(ui: *engine.UI, app: *TestApp) void {
    ui.pushContext(ThemeCtx, .{ .accent_rgba8 = 0x00D8FFFF });
    defer ui.popContext(ThemeCtx);

    ui.memo(@as(u32, 900_001), renderHeader, .{ .app = app });
    ui.memo(@as(u32, 900_002), renderBodyControls, .{ .app = app });

    for (app.clips.keys(ui)) |cid| {
        ui.memo(cid, renderClipRow, RowArgs{ .app = app, .id = cid });
    }
}

test "3-Mode Frame Loop + O(1) Sparse StoreMap Update + Layout/Paint Separation" {
    const alloc = std.testing.allocator;
    const eng = try engine.Engine.init(alloc, .{});
    defer eng.deinit();

    var app = TestApp{
        .clips = try state.StoreMap(ClipId, Clip).init(&eng.core, 128),
        .show_inspector = try state.Store(bool).init(&eng.core, true),
        .inspector_zoom = try state.Store(f32).init(&eng.core, 1.0),
        .click_counter = try state.Store(u32).init(&eng.core, 0),
        .active_tab = try state.Store(u32).init(&eng.core, 1),
    };
    defer {
        app.clips.deinit();
        app.show_inspector.deinit();
        app.inspector_zoom.deinit();
        app.click_counter.deinit();
        app.active_tab.deinit();
    }

    for (0..100) |i| {
        _ = try app.clips.set(@intCast(i), .{
            .name = "Clip",
            .opacity = 0.5,
            .is_locked = false,
        });
    }

    // 1. Initial Mount Frame -> Mode 2 (Root + Header + Body + 100 Rows = 103 memos)
    const f1 = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(types.FrameMode.mode2_reactive_ui, f1.mode);
    try std.testing.expectEqual(@as(u32, 103), f1.memos_executed);
    try std.testing.expectEqual(@as(u32, 100), app.mount_fires);
    try std.testing.expectEqual(@as(u32, 0), app.tab_change_fires); // onChange does NOT fire on mount!

    // 2. Idle Frame -> Mode 0 (0 memos, 0 layout, 0 paint -> OS Sleep!)
    const f2 = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(types.FrameMode.mode0_sleep, f2.mode);
    try std.testing.expectEqual(@as(u32, 0), f2.memos_executed);
    try std.testing.expectEqual(@as(u32, 0), f2.layout_nodes_solved);
    try std.testing.expectEqual(@as(u32, 0), f2.primitives_packed);

    // 3. Hover Button on Row 42 -> Mode 1 (0 memos, 0 layout, 1 primitive packed!)
    eng.setNodeHovered(app.row42_btn_handle, true);
    const f3 = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(types.FrameMode.mode1_fast_visual, f3.mode);
    try std.testing.expectEqual(@as(u32, 0), f3.memos_executed);
    try std.testing.expectEqual(@as(u32, 0), f3.layout_nodes_solved);
    try std.testing.expectEqual(@as(u32, 1), f3.primitives_packed);

    // 4. Sparse Entity Update on Clip #42 ONLY -> Mode 2, 1 Memo Executed, Context Preserved, 0 Layout!
    app.row_executions = 0;
    app.last_seen_accent = 0;
    app.clips.mut(42).?.opacity = 0.9;
    const f4 = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(types.FrameMode.mode2_reactive_ui, f4.mode);
    try std.testing.expectEqual(@as(u32, 1), f4.memos_executed); // Strictly row 42 — NOT root, NOT 99 siblings!
    try std.testing.expectEqual(@as(u32, 1), app.row_executions);
    try std.testing.expectEqual(@as(u32, 100), app.mount_fires); // onMount did NOT re-fire!
    try std.testing.expectEqual(@as(u32, 0x00D8FFFF), app.last_seen_accent); // Context survived independent push!
    try std.testing.expectEqual(@as(u32, 0), f4.layout_nodes_solved); // Slider value change only dirties paint!
    try std.testing.expectEqual(@as(u32, 1), f4.primitives_packed);
}

test "Dynamic DepEdge Epoch Cleanup, Subtree Unmount Generation Safety, and Pass-2 Stabilization" {
    const alloc = std.testing.allocator;
    const eng = try engine.Engine.init(alloc, .{});
    defer eng.deinit();

    var app = TestApp{
        .clips = try state.StoreMap(ClipId, Clip).init(&eng.core, 16),
        .show_inspector = try state.Store(bool).init(&eng.core, true),
        .inspector_zoom = try state.Store(f32).init(&eng.core, 1.0),
        .click_counter = try state.Store(u32).init(&eng.core, 10),
        .active_tab = try state.Store(u32).init(&eng.core, 1),
    };
    defer {
        app.clips.deinit();
        app.show_inspector.deinit();
        app.inspector_zoom.deinit();
        app.click_counter.deinit();
        app.active_tab.deinit();
    }

    _ = try app.clips.set(1, .{ .name = "A", .opacity = 0.5, .is_locked = false });
    _ = try app.clips.set(2, .{ .name = "B", .opacity = 0.5, .is_locked = false });
    _ = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(@as(u32, 10), app.header_seen_count);

    // 1. Dynamic Branch Unlink Test: turn off `show_inspector`, verify `inspector_zoom` loses all subscribers!
    _ = app.show_inspector.set(false);
    _ = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(types.NONE, eng.core.states.items[app.inspector_zoom.state_id].first_sub_edge);

    // Mutating `inspector_zoom` now causes ZERO work (Mode 0 Sleep)!
    _ = app.inspector_zoom.set(2.5);
    const f_clean = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(types.FrameMode.mode0_sleep, f_clean.mode);

    // 2. Simultaneous Parent Structural Removal + Child Mutation (Generational DirtyQueue Safety!):
    // First dirty child #2, THEN remove child #2 (dirtying root at depth 0 while child #2 is queued at depth 1).
    app.clips.mut(2).?.opacity = 0.1;
    _ = app.clips.remove(2);
    app.row_executions = 0;
    const f_unmount = eng.stepFrame(renderRootApp, &app);
    // Root rebuilt at depth 0, saw clip #1 (clean -> skipped!) and unmounted clip #2 before depth 1 drained!
    try std.testing.expectEqual(@as(u32, 1), f_unmount.memos_executed); // Only root ran!
    try std.testing.expectEqual(@as(u32, 3), f_unmount.memos_skipped_clean); // Header + Body + Clip #1 all fast-skipped!
    try std.testing.expectEqual(@as(u32, 0), app.row_executions); // Unmounted Clip #2 did NOT execute!

    // 3. Re-entrant Pass-2 Stabilization Test (Button click in Body updates Header in SAME frame!):
    eng.clickNode(app.increment_btn_handle);
    const f_click = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(@as(u8, 2), f_click.passes_executed);
    try std.testing.expectEqual(@as(u32, 11), app.header_seen_count); // Zero-frame-lag consistency!

    // 4. onChange test:
    _ = app.active_tab.set(2);
    _ = eng.stepFrame(renderRootApp, &app);
    try std.testing.expectEqual(@as(u32, 1), app.tab_change_fires);
}

test "Derived Equality Cutoff, Deduplicated Async Query + Mailbox, and Local State" {
    const alloc = std.testing.allocator;
    const eng = try engine.Engine.init(alloc, .{});
    defer eng.deinit();

    const Domain = struct {
        pub const is_ui_store_container = true;
        raw_value: state.Store(i32),
        derived_computes: u32 = 0,
        consumer_runs: u32 = 0,
        last_parity: bool = false,
        query_ready_val: u32 = 0,
        local_val_seen: u32 = 0,
        local_handle_opt: ?state.Local(u32) = null,
    };

    var dom = Domain{
        .raw_value = try state.Store(i32).init(&eng.core, 4),
    };
    defer dom.raw_value.deinit();

    const ComputeParity = struct {
        fn isEven(ui: *engine.UI, args: struct { d: *Domain }) bool {
            args.d.derived_computes += 1;
            return @mod(args.d.raw_value.get(ui), 2) == 0;
        }
    };

    const Consumer = struct {
        fn render(ui: *engine.UI, args: struct { d: *Domain }) void {
            args.d.consumer_runs += 1;
            args.d.last_parity = ui.derived(ComputeParity.isEven, .{ .d = args.d });

            const loc = ui.local(u32, 100);
            args.d.local_handle_opt = loc;
            args.d.local_val_seen = loc.get(ui);

            // Two calls to identical query inside same/sibling tree deduplicate to 1 QueryEntry!
            const q1 = ui.query(u32, 77, @as(u32, 501));
            const q2 = ui.query(u32, 77, @as(u32, 501));
            std.debug.assert(q1.slot == q2.slot);
            switch (q1.result) {
                .ready => |v| args.d.query_ready_val = v,
                else => {},
            }
        }
    };

    const Root = struct {
        fn run(ui: *engine.UI, d: *Domain) void {
            ui.memo(@as(u32, 1), Consumer.render, .{ .d = d });
        }
    };

    _ = eng.stepFrame(Root.run, &dom);
    try std.testing.expectEqual(@as(u32, 1), dom.derived_computes);
    try std.testing.expectEqual(@as(u32, 1), dom.consumer_runs);
    try std.testing.expectEqual(true, dom.last_parity);
    try std.testing.expectEqual(@as(u32, 100), dom.local_val_seen);
    try std.testing.expectEqual(@as(u32, 1), eng.core.query_count);

    // Mutate raw_value from 4 -> 6 (still even -> derived output unchanged -> Consumer MUST NOT re-execute!).
    _ = dom.raw_value.set(6);
    const f_cutoff = eng.stepFrame(Root.run, &dom);
    try std.testing.expectEqual(@as(u32, 2), dom.derived_computes);
    try std.testing.expectEqual(@as(u32, 1), dom.consumer_runs); // Suppressed!
    try std.testing.expectEqual(@as(u32, 0), f_cutoff.memos_executed);
    try std.testing.expectEqual(true, dom.last_parity);

    // Mutate raw_value from 6 -> 7 (flips even->odd -> Consumer MUST re-execute once!).
    _ = dom.raw_value.set(7);
    const f_flip = eng.stepFrame(Root.run, &dom);
    try std.testing.expectEqual(@as(u32, 3), dom.derived_computes);
    try std.testing.expectEqual(@as(u32, 2), dom.consumer_runs);
    try std.testing.expectEqual(@as(u32, 1), f_flip.memos_executed);
    try std.testing.expectEqual(false, dom.last_parity);

    // Post async worker result through MainThreadMailbox -> wakes Consumer automatically!
    var msg = state.MailboxMsg{
        .query_slot = 0,
        .expected_cancel_gen = 1,
        .payload_len = @sizeOf(u32),
    };
    const answer: u32 = 9999;
    @memcpy(msg.payload[0..4], std.mem.asBytes(&answer));
    try eng.core.mailbox.postQueryResult(msg);

    const f_q = eng.stepFrame(Root.run, &dom);
    try std.testing.expectEqual(types.FrameMode.mode2_reactive_ui, f_q.mode);
    try std.testing.expectEqual(@as(u32, 9999), dom.query_ready_val);

    // Mutate component-local reactive state -> wakes Consumer without touching Root!
    _ = dom.local_handle_opt.?.set(250);
    const f_loc = eng.stepFrame(Root.run, &dom);
    try std.testing.expectEqual(@as(u32, 1), f_loc.memos_executed);
    try std.testing.expectEqual(@as(u32, 250), dom.local_val_seen);
}

test "C ABI Export Surface End-to-End Verification" {
    const c_eng = engine.suit_engine_create(null).?;
    defer engine.suit_engine_destroy(c_eng);

    var init_val: i32 = 7;
    const store_id = engine.suit_store_create(c_eng, &init_val, @sizeOf(i32));
    try std.testing.expect(store_id != types.NONE);

    const CState = struct {
        store: u32,
        memo_calls: u32 = 0,
        seen_val: i32 = 0,
    };
    var c_state = CState{ .store = store_id };

    const CMemo = struct {
        fn render(ui: *engine.UI, raw_args: ?*const anyopaque) callconv(.c) void {
            const ptr_to_ptr: *const *CState = @ptrCast(@alignCast(raw_args.?));
            const st = ptr_to_ptr.*;
            st.memo_calls += 1;
            const val_ptr: *const i32 = @ptrCast(@alignCast(engine.suit_store_get(ui, st.store).?));
            st.seen_val = val_ptr.*;
            var box = engine.CSuitBoxArgs{ .text_ptr = "Hello C ABI", .text_len = 11 };
            _ = engine.suit_label(ui, &box);
        }
    };

    const CRoot = struct {
        fn root(ui: *engine.UI, ud: ?*anyopaque) callconv(.c) void {
            const st: *CState = @ptrCast(@alignCast(ud.?));
            engine.suit_memo(ui, 42, &CMemo.render, @ptrCast(&st), @sizeOf(*CState));
        }
    };

    const s1 = engine.suit_engine_step_frame(c_eng, &CRoot.root, &c_state);
    try std.testing.expectEqual(types.FrameMode.mode2_reactive_ui, s1.mode);
    try std.testing.expectEqual(@as(u32, 1), c_state.memo_calls);
    try std.testing.expectEqual(@as(i32, 7), c_state.seen_val);

    // Idle frame -> Mode 0
    const s2 = engine.suit_engine_step_frame(c_eng, &CRoot.root, &c_state);
    try std.testing.expectEqual(types.FrameMode.mode0_sleep, s2.mode);

    // Same-value set -> returns false, stays Mode 0!
    try std.testing.expectEqual(false, engine.suit_store_set(c_eng, store_id, &init_val));
    const s3 = engine.suit_engine_step_frame(c_eng, &CRoot.root, &c_state);
    try std.testing.expectEqual(types.FrameMode.mode0_sleep, s3.mode);

    // Changed value set -> wakes ONLY memo #42!
    var next_val: i32 = 99;
    try std.testing.expectEqual(true, engine.suit_store_set(c_eng, store_id, &next_val));
    const s4 = engine.suit_engine_step_frame(c_eng, &CRoot.root, &c_state);
    try std.testing.expectEqual(types.FrameMode.mode2_reactive_ui, s4.mode);
    try std.testing.expectEqual(@as(u32, 1), s4.memos_executed);
    try std.testing.expectEqual(@as(i32, 99), c_state.seen_val);
}

test "Adversarial Invariants: Leading-Edge Dep Skip, Padded Args Safety, and >64 Overflow Burst" {
    const alloc = std.testing.allocator;
    const eng = try engine.Engine.init(alloc, .{ .max_states = 512, .max_memos = 256, .max_dep_edges = 1024, .max_nodes = 1024 });
    defer eng.deinit();

    const EdgeApp = struct {
        pub const is_ui_store_container = true;
        read_a: state.Store(bool),
        store_a: state.Store(u32),
        store_b: state.Store(u32),
        store_c: state.Store(u32),
        rows: state.StoreMap(u32, u32),
        tick: state.Store(u32),
        padded_runs: u32 = 0,
        row_runs: u32 = 0,
    };

    var app = EdgeApp{
        .read_a = try state.Store(bool).init(&eng.core, true),
        .store_a = try state.Store(u32).init(&eng.core, 1),
        .store_b = try state.Store(u32).init(&eng.core, 2),
        .store_c = try state.Store(u32).init(&eng.core, 3),
        .rows = try state.StoreMap(u32, u32).init(&eng.core, 128),
        .tick = try state.Store(u32).init(&eng.core, 0),
    };
    defer {
        app.read_a.deinit();
        app.store_a.deinit();
        app.store_b.deinit();
        app.store_c.deinit();
        app.rows.deinit();
        app.tick.deinit();
    }
    for (0..100) |i| _ = try app.rows.set(@intCast(i), @intCast(i));

    // Struct with deliberate alignment padding bytes between `flag: bool` and `app: *EdgeApp`
    const PaddedArgs = struct {
        flag: bool,
        app: *EdgeApp,
        id: u32,
    };

    const Fns = struct {
        fn leadingDepMemo(ui: *engine.UI, args: PaddedArgs) void {
            args.app.padded_runs += 1;
            if (args.app.read_a.get(ui)) {
                _ = args.app.store_a.get(ui);
            }
            _ = args.app.store_b.get(ui);
            _ = args.app.store_c.get(ui);
        }
        fn rowMemo(ui: *engine.UI, args: struct { app: *EdgeApp, id: u32 }) void {
            args.app.row_runs += 1;
            _ = args.app.rows.get(ui, args.id);
        }
        fn root(ui: *engine.UI, a: *EdgeApp) void {
            _ = a.tick.get(ui);
            // Force different stack bytes in padding of `PaddedArgs` across calls!
            var pa: PaddedArgs = undefined;
            @memset(std.mem.asBytes(&pa), @truncate(a.tick.peek() +% 0xAA));
            pa.flag = true;
            pa.app = a;
            pa.id = 7;
            ui.memo(@as(u32, 9999), leadingDepMemo, pa);

            for (0..100) |i| {
                ui.memo(@as(u32, @intCast(i)), rowMemo, .{ .app = a, .id = @intCast(i) });
            }
        }
    };

    _ = eng.stepFrame(Fns.root, &app);
    try std.testing.expectEqual(@as(u32, 1), app.padded_runs);

    // 1. Padded Args Safety: Re-run root with completely different garbage bytes in PaddedArgs padding!
    _ = app.tick.set(1);
    _ = eng.stepFrame(Fns.root, &app);
    try std.testing.expectEqual(@as(u32, 1), app.padded_runs); // MUST NOT spuriously re-run!

    // 2. Leading-Edge Dep Skip: Stop reading `store_a` while still reading `store_b` and `store_c` to end!
    _ = app.read_a.set(false);
    _ = eng.stepFrame(Fns.root, &app);
    try std.testing.expectEqual(types.NONE, eng.core.states.items[app.store_a.state_id].first_sub_edge);
    _ = app.store_a.set(999);
    const f_idle = eng.stepFrame(Fns.root, &app);
    try std.testing.expectEqual(types.FrameMode.mode0_sleep, f_idle.mode);

    // 3. Dense >64 Overflow Burst: Mutate all 100 rows simultaneously -> spills into HierarchicalBitset!
    app.row_runs = 0;
    for (0..100) |i| _ = try app.rows.set(@intCast(i), @intCast(i + 500));
    const f_burst = eng.stepFrame(Fns.root, &app);
    try std.testing.expectEqual(@as(u32, 100), app.row_runs);
    try std.testing.expectEqual(@as(u32, 100), f_burst.memos_executed);
}
