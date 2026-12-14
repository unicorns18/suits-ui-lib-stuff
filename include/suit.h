/*
 * suit.h — Clean, Stable C ABI for the Hybrid Immediate/Retained UI Runtime
 *
 * Design Principles:
 *   - Opaque handles and pure C99/C11 POD structures (zero C++ templates/vtables).
 *   - Identical execution & reactive graph semantics to the native Zig API.
 *   - Standard widgets (`suit_panel_begin`, `suit_label`, `suit_button`, `suit_slider`)
 *     are pure retained data updates (zero per-widget callbacks).
 *   - Retained execution boundaries (`suit_memo`) use one canonical signature
 *     and share the exact same 40-byte MemoSlot & 24-byte DepEdge runtime.
 */

#ifndef SUIT_UI_H
#define SUIT_UI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* =========================================================================
 * Opaque Runtime Context & Strongly-Typed 32-Bit Handles
 * ========================================================================= */

typedef struct suit_engine suit_engine;
typedef struct suit_ui     suit_ui;

typedef uint32_t suit_state_id;
typedef uint32_t suit_store_id;
typedef uint32_t suit_node_handle;

#define SUIT_NONE UINT32_MAX

/* =========================================================================
 * POD Configuration & Frame Telemetry Structures
 * ========================================================================= */

typedef struct suit_config {
    uint32_t max_states;
    uint32_t max_memos;
    uint32_t max_dep_edges;
    uint32_t max_nodes;
    uint32_t frame_scratch_bytes;
} suit_config;

typedef enum suit_frame_mode {
    SUIT_MODE_0_SLEEP       = 0, /* 0 state changes, 0 anims -> OS sleep (0 us) */
    SUIT_MODE_1_FAST_VISUAL = 1, /* Hover/active/GPU spring -> skips UI & layout */
    SUIT_MODE_2_REACTIVE_UI = 2  /* Dirty MemoSlots -> incremental layout -> GPU pack */
} suit_frame_mode;

typedef struct suit_frame_stats {
    uint8_t  mode;
    uint8_t  passes_executed;
    uint32_t memos_executed;
    uint32_t memos_skipped_clean;
    uint32_t layout_nodes_solved;
    uint32_t primitives_packed;
    bool     packed_dense_path;
} suit_frame_stats;

typedef enum suit_axis {
    SUIT_AXIS_VERTICAL   = 0,
    SUIT_AXIS_HORIZONTAL = 1,
    SUIT_AXIS_Z_STACK    = 2
} suit_axis;

typedef struct suit_box_args {
    uint64_t    id;              /* 0 = deterministic auto-sequence */
    float       width;           /* 0 = auto-content */
    float       height;
    float       padding;
    float       gap;
    uint8_t     axis;            /* suit_axis */
    float       corner_radius;
    float       border_width;
    uint32_t    bg_rgba8;
    uint32_t    fg_rgba8;
    uint32_t    border_rgba8;
    const char* text_ptr;
    size_t      text_len;
    float       value;
    float       min_value;
    float       max_value;
    uint32_t    image_id;
    bool        layout_boundary;
} suit_box_args;

typedef struct suit_widget_response {
    suit_node_handle node;
    bool             clicked;
    bool             hovered;
    bool             active;
    bool             changed;
    float            value;
} suit_widget_response;

/* Canonical C retained-boundary builder signature */
typedef void (*suit_memo_fn)(suit_ui* ui, const void* args);

/* Root UI entry callback */
typedef void (*suit_root_fn)(suit_ui* ui, void* user_data);

/* =========================================================================
 * Lifecycle & 3-Mode Frame Execution
 * ========================================================================= */

suit_engine*     suit_engine_create(const suit_config* cfg);
void             suit_engine_destroy(suit_engine* eng);

suit_frame_stats suit_engine_step_frame(
    suit_engine* eng,
    suit_root_fn root_fn,
    void*        user_data
);

/* Fast Mode-1 visual interaction trigger (hover/focus without UI rebuild) */
void suit_engine_set_node_hovered(suit_engine* eng, suit_node_handle node, bool hovered);

/* =========================================================================
 * State API (Byte-Addressed POD Store Cells Backed by 16B StateMeta)
 * ========================================================================= */

suit_store_id suit_store_create(suit_engine* eng, const void* init_bytes, size_t value_size);

/* Reads value and registers exact DepEdge(state_id, active_memo_id) */
const void*   suit_store_get(suit_ui* ui, suit_store_id store);

/* Untracked read for event handlers outside UI construction */
const void*   suit_store_peek(const suit_engine* eng, suit_store_id store);

/* Compares bytes; increments version & schedules dirty MemoSlots only when changed */
bool          suit_store_set(suit_engine* eng, suit_store_id store, const void* new_bytes);

/* Conservative mutable access; deterministically invalidates subscribers */
void*         suit_store_mut(suit_engine* eng, suit_store_id store);

/* =========================================================================
 * Canonical Retained Boundary & Lifecycle Helpers
 * ========================================================================= */

void suit_memo(
    suit_ui*     ui,
    uint64_t     key,
    suit_memo_fn fn,
    const void*  args,
    size_t       args_size
);

/* Automatic callsite key helper macro for unkeyed static slots */
#define SUIT_CALLSITE_KEY() \
    (((uint64_t)__LINE__ * 0x9E3779B97F4A7C15ULL) ^ (uint64_t)(uintptr_t)__FILE__)

bool suit_on_mount(suit_ui* ui);

/* =========================================================================
 * Standard Retained-Data Primitives (Zero Function Pointers)
 * ========================================================================= */

suit_node_handle     suit_panel_begin(suit_ui* ui, const suit_box_args* args);
void                 suit_panel_end(suit_ui* ui);

suit_widget_response suit_label(suit_ui* ui, const suit_box_args* args);
suit_widget_response suit_button(suit_ui* ui, const suit_box_args* args);
suit_widget_response suit_slider(suit_ui* ui, const suit_box_args* args);

#ifdef __cplusplus
}
#endif

#endif /* SUIT_UI_H */
