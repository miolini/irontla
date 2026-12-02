; =============================================================================
; IronTLA Canonical LLVM IR ABI & Shared Type Definitions (src/abi.ll)
; =============================================================================
; Every src/*.ll module MUST copy the target header and the
; IRON_TLA_ABI_TYPES block below verbatim so all GEP offsets match 100%.
; See docs/architecture.md for full field-by-field byte offset tables and
; enum constant values.
; =============================================================================

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

; === BEGIN IRON_TLA_ABI_TYPES ===
; Runtime structs (from research/llvm_nostd.md)
%Arena     = type { ptr, i64, i64 }                                                     ; 24B: { base, used, cap }
%Buf       = type { ptr, i64, i64 }                                                     ; 24B: { data, len, cap }
%FpSet     = type { ptr, i64, i64, i1 }                                                 ; 32B: { table, cap, count, has_zero }

; Core IronTLA structs (zero implicit padding, 8-byte aligned)
%Str       = type { ptr, i64 }                                                          ; 16B: { data, len }
%Token     = type { i32, i32, i64, ptr, i32, i32, i32, i32 }                            ; 40B: { kind, sym_id, int_val, text_ptr, text_len, line, col, flags }
%AstNode   = type { i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, i64 }                  ; 64B: { kind, op_or_sym, line, flags, int_val, child0, child1, child2, items, count }
%KVEntry   = type { ptr, ptr }                                                          ; 16B: { key, val }
%Val       = type { i32, i32, i64, i64, i64, ptr }                                      ; 40B: { tag, flags, hash, a, b, data }
%State     = type { ptr, i32, i32, i64, i64 }                                           ; 32B: { vals, num_vars, depth, fp, parent_idx }
%StateList = type { ptr, i64, i64 }                                                     ; 24B: { items, len, cap }
%Env       = type { ptr, ptr, ptr, ptr, ptr, i32, i32 }                                 ; 48B: { module, cur_state, next_state, parent, val, sym_id, flags }
%Module    = type { i32, i32, ptr, i32, i32, ptr, ptr, ptr, ptr, i64, ptr, i64, ptr, i64 } ; 96B
%Config    = type { i32, i32, i32, i32, ptr, i64, ptr, i64, ptr, i64, ptr, i64, i64, i32, i32 } ; 96B
; === END IRON_TLA_ABI_TYPES ===

; -----------------------------------------------------------------------------
; Runtime declarations used by ABI helpers
; -----------------------------------------------------------------------------
declare ptr @arena_alloc(ptr, i64)
declare ptr @rt_memcpy(ptr, ptr, i64)

; -----------------------------------------------------------------------------
; Exported struct size constants (computed by LLVM from target datalayout)
; -----------------------------------------------------------------------------
@SIZEOF_ARENA     = constant i64 ptrtoint (ptr getelementptr (%Arena,     ptr null, i32 1) to i64)
@SIZEOF_BUF       = constant i64 ptrtoint (ptr getelementptr (%Buf,       ptr null, i32 1) to i64)
@SIZEOF_FPSET     = constant i64 ptrtoint (ptr getelementptr (%FpSet,     ptr null, i32 1) to i64)
@SIZEOF_STR       = constant i64 ptrtoint (ptr getelementptr (%Str,       ptr null, i32 1) to i64)
@SIZEOF_TOKEN     = constant i64 ptrtoint (ptr getelementptr (%Token,     ptr null, i32 1) to i64)
@SIZEOF_ASTNODE   = constant i64 ptrtoint (ptr getelementptr (%AstNode,   ptr null, i32 1) to i64)
@SIZEOF_KVENTRY   = constant i64 ptrtoint (ptr getelementptr (%KVEntry,   ptr null, i32 1) to i64)
@SIZEOF_VAL       = constant i64 ptrtoint (ptr getelementptr (%Val,       ptr null, i32 1) to i64)
@SIZEOF_STATE     = constant i64 ptrtoint (ptr getelementptr (%State,     ptr null, i32 1) to i64)
@SIZEOF_STATELIST = constant i64 ptrtoint (ptr getelementptr (%StateList, ptr null, i32 1) to i64)
@SIZEOF_ENV       = constant i64 ptrtoint (ptr getelementptr (%Env,       ptr null, i32 1) to i64)
@SIZEOF_MODULE    = constant i64 ptrtoint (ptr getelementptr (%Module,    ptr null, i32 1) to i64)
@SIZEOF_CONFIG    = constant i64 ptrtoint (ptr getelementptr (%Config,    ptr null, i32 1) to i64)

; -----------------------------------------------------------------------------
; @ast_new(ptr %arena, i32 %kind, i32 %op_or_sym, i32 %line) -> ptr (%AstNode*)
; Allocates a zero-initialized %AstNode in %arena and initializes header fields.
; -----------------------------------------------------------------------------
define ptr @ast_new(ptr %arena, i32 %kind, i32 %op_or_sym, i32 %line) {
entry:
  %node = call ptr @arena_alloc(ptr %arena, i64 64)
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %oom, label %init

oom:
  ret ptr null

init:
  %p_kind = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  store i32 %kind, ptr %p_kind, align 4
  %p_op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  store i32 %op_or_sym, ptr %p_op, align 4
  %p_line = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  store i32 %line, ptr %p_line, align 4
  ret ptr %node
}

; -----------------------------------------------------------------------------
; @state_new(ptr %arena, i32 %num_vars) -> ptr (%State*)
; Allocates a %State with `num_vars` null value slots and parent_idx = -1.
; -----------------------------------------------------------------------------
define ptr @state_new(ptr %arena, i32 %num_vars) {
entry:
  %st = call ptr @arena_alloc(ptr %arena, i64 32)
  %st_null = icmp eq ptr %st, null
  br i1 %st_null, label %oom, label %alloc_vals

oom:
  ret ptr null

alloc_vals:
  %nv64 = sext i32 %num_vars to i64
  %has_vars = icmp sgt i64 %nv64, 0
  br i1 %has_vars, label %do_alloc, label %no_vars

do_alloc:
  %bytes = shl i64 %nv64, 3
  %arr = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %arr_null = icmp eq ptr %arr, null
  br i1 %arr_null, label %oom, label %fill

no_vars:
  br label %fill

fill:
  %vals_ptr = phi ptr [ %arr, %do_alloc ], [ null, %no_vars ]
  %p_vals = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  store ptr %vals_ptr, ptr %p_vals, align 8
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  store i32 %num_vars, ptr %p_nv, align 4
  %p_depth = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  store i32 0, ptr %p_depth, align 4
  %p_fp = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  store i64 0, ptr %p_fp, align 8
  %p_parent = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  store i64 -1, ptr %p_parent, align 8
  ret ptr %st
}

; -----------------------------------------------------------------------------
; @state_clone(ptr %arena, ptr %src) -> ptr (%State*)
; Allocates a new %State and copies the variable-pointer array from %src.
; -----------------------------------------------------------------------------
define ptr @state_clone(ptr %arena, ptr %src) {
entry:
  %p_nv = getelementptr inbounds %State, ptr %src, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %dst = call ptr @state_new(ptr %arena, i32 %nv)
  %dst_null = icmp eq ptr %dst, null
  br i1 %dst_null, label %oom, label %copy

oom:
  ret ptr null

copy:
  %nv64 = sext i32 %nv to i64
  %has_vars = icmp sgt i64 %nv64, 0
  br i1 %has_vars, label %do_copy, label %copy_meta

do_copy:
  %bytes = shl i64 %nv64, 3
  %p_src_vals = getelementptr inbounds %State, ptr %src, i32 0, i32 0
  %src_vals = load ptr, ptr %p_src_vals, align 8
  %p_dst_vals = getelementptr inbounds %State, ptr %dst, i32 0, i32 0
  %dst_vals = load ptr, ptr %p_dst_vals, align 8
  call ptr @rt_memcpy(ptr %dst_vals, ptr %src_vals, i64 %bytes)
  br label %copy_meta

copy_meta:
  %p_src_depth = getelementptr inbounds %State, ptr %src, i32 0, i32 2
  %depth = load i32, ptr %p_src_depth, align 4
  %p_dst_depth = getelementptr inbounds %State, ptr %dst, i32 0, i32 2
  store i32 %depth, ptr %p_dst_depth, align 4

  %p_src_parent = getelementptr inbounds %State, ptr %src, i32 0, i32 4
  %parent = load i64, ptr %p_src_parent, align 8
  %p_dst_parent = getelementptr inbounds %State, ptr %dst, i32 0, i32 4
  store i64 %parent, ptr %p_dst_parent, align 8
  ret ptr %dst
}

; -----------------------------------------------------------------------------
; @state_list_push(ptr %arena, ptr %list, ptr %state) -> void
; Appends %state (%State*) to %list (%StateList*), growing in %arena when full.
; -----------------------------------------------------------------------------
define void @state_list_push(ptr %arena, ptr %list, ptr %state) {
entry:
  %p_items = getelementptr inbounds %StateList, ptr %list, i32 0, i32 0
  %p_len   = getelementptr inbounds %StateList, ptr %list, i32 0, i32 1
  %p_cap   = getelementptr inbounds %StateList, ptr %list, i32 0, i32 2
  %len = load i64, ptr %p_len, align 8
  %cap = load i64, ptr %p_cap, align 8
  %need_grow = icmp sge i64 %len, %cap
  br i1 %need_grow, label %grow, label %store_item

grow:
  %is_zero = icmp sle i64 %cap, 0
  %doubled = shl i64 %cap, 1
  %new_cap = select i1 %is_zero, i64 8, i64 %doubled
  %new_bytes = shl i64 %new_cap, 3
  %new_items = call ptr @arena_alloc(ptr %arena, i64 %new_bytes)
  %oom = icmp eq ptr %new_items, null
  br i1 %oom, label %done, label %maybe_copy

maybe_copy:
  %has_old = icmp sgt i64 %len, 0
  br i1 %has_old, label %do_copy, label %update_list

do_copy:
  %old_items = load ptr, ptr %p_items, align 8
  %old_bytes = shl i64 %len, 3
  call ptr @rt_memcpy(ptr %new_items, ptr %old_items, i64 %old_bytes)
  br label %update_list

update_list:
  store ptr %new_items, ptr %p_items, align 8
  store i64 %new_cap, ptr %p_cap, align 8
  br label %store_item

store_item:
  %items = load ptr, ptr %p_items, align 8
  %slot = getelementptr inbounds ptr, ptr %items, i64 %len
  store ptr %state, ptr %slot, align 8
  %next_len = add i64 %len, 1
  store i64 %next_len, ptr %p_len, align 8
  br label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; @abi_verify_sizes() -> i32
; Returns 0 if every shared struct matches its documented byte size.
; -----------------------------------------------------------------------------
define i32 @abi_verify_sizes() {
entry:
  %s_arena = load i64, ptr @SIZEOF_ARENA, align 8
  %c1 = icmp ne i64 %s_arena, 24
  br i1 %c1, label %fail1, label %t2
fail1:
  ret i32 1

t2:
  %s_buf = load i64, ptr @SIZEOF_BUF, align 8
  %c2 = icmp ne i64 %s_buf, 24
  br i1 %c2, label %fail2, label %t3
fail2:
  ret i32 2

t3:
  %s_fpset = load i64, ptr @SIZEOF_FPSET, align 8
  %c3 = icmp ne i64 %s_fpset, 32
  br i1 %c3, label %fail3, label %t4
fail3:
  ret i32 3

t4:
  %s_str = load i64, ptr @SIZEOF_STR, align 8
  %c4 = icmp ne i64 %s_str, 16
  br i1 %c4, label %fail4, label %t5
fail4:
  ret i32 4

t5:
  %s_tok = load i64, ptr @SIZEOF_TOKEN, align 8
  %c5 = icmp ne i64 %s_tok, 40
  br i1 %c5, label %fail5, label %t6
fail5:
  ret i32 5

t6:
  %s_ast = load i64, ptr @SIZEOF_ASTNODE, align 8
  %c6 = icmp ne i64 %s_ast, 64
  br i1 %c6, label %fail6, label %t7
fail6:
  ret i32 6

t7:
  %s_kv = load i64, ptr @SIZEOF_KVENTRY, align 8
  %c7 = icmp ne i64 %s_kv, 16
  br i1 %c7, label %fail7, label %t8
fail7:
  ret i32 7

t8:
  %s_val = load i64, ptr @SIZEOF_VAL, align 8
  %c8 = icmp ne i64 %s_val, 40
  br i1 %c8, label %fail8, label %t9
fail8:
  ret i32 8

t9:
  %s_st = load i64, ptr @SIZEOF_STATE, align 8
  %c9 = icmp ne i64 %s_st, 32
  br i1 %c9, label %fail9, label %t10
fail9:
  ret i32 9

t10:
  %s_sl = load i64, ptr @SIZEOF_STATELIST, align 8
  %c10 = icmp ne i64 %s_sl, 24
  br i1 %c10, label %fail10, label %t11
fail10:
  ret i32 10

t11:
  %s_env = load i64, ptr @SIZEOF_ENV, align 8
  %c11 = icmp ne i64 %s_env, 48
  br i1 %c11, label %fail11, label %t12
fail11:
  ret i32 11

t12:
  %s_mod = load i64, ptr @SIZEOF_MODULE, align 8
  %c12 = icmp ne i64 %s_mod, 96
  br i1 %c12, label %fail12, label %t13
fail12:
  ret i32 12

t13:
  %s_cfg = load i64, ptr @SIZEOF_CONFIG, align 8
  %c13 = icmp ne i64 %s_cfg, 96
  br i1 %c13, label %fail13, label %ok
fail13:
  ret i32 13

ok:
  ret i32 0
}
