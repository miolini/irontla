; =============================================================================
; IronTLA Canonical TLA+ Value Subsystem (src/value.ll)
; =============================================================================
; Pure no_std LLVM IR implementation of TLA+ dynamic values (%Val):
; - Constructors: Bool, Int64, Str, ModelVal, Interval, Set, Seq, Record, Func
; - Canonical total ordering (@val_cmp) and structural equality (@val_eq)
;   with full TLA+ cross-representation equivalence:
;     * VAL_SET <-> VAL_INTERVAL
;     * VAL_SEQ <-> VAL_RECORD <-> VAL_FUNC
; - Canonical 64-bit fingerprinting (@val_hash / @val_fp, @state_fp)
; - Set operations: card, contains/@val_in, to_array, union, intersect, diff,
;   subseteq, powerset (SUBSET), big_union (UNION)
; - Sequence / Record / Function indexing, domain, EXCEPT, @@ merge, concat,
;   Append, SubSeq
; - TLC-formatted pretty-printing (@val_print_fd, @val_print, @state_print)
; =============================================================================

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

; === BEGIN IRON_TLA_ABI_TYPES ===
%Arena     = type { ptr, i64, i64 }                                                     ; 24B
%Buf       = type { ptr, i64, i64 }                                                     ; 24B
%FpSet     = type { ptr, i64, i64, i1 }                                                 ; 32B
%Str       = type { ptr, i64 }                                                          ; 16B
%Token     = type { i32, i32, i64, ptr, i32, i32, i32, i32 }                            ; 40B
%AstNode   = type { i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, i64 }                  ; 64B
%KVEntry   = type { ptr, ptr }                                                          ; 16B
%Val       = type { i32, i32, i64, i64, i64, ptr }                                      ; 40B
%State     = type { ptr, i32, i32, i64, i64 }                                           ; 32B
%StateList = type { ptr, i64, i64 }                                                     ; 24B
%Env       = type { ptr, ptr, ptr, ptr, ptr, i32, i32 }                                 ; 48B
%Module    = type { i32, i32, ptr, i32, i32, ptr, ptr, ptr, ptr, i64, ptr, i64, ptr, i64 } ; 96B
%Config    = type { i32, i32, i32, i32, ptr, i64, ptr, i64, ptr, i64, ptr, i64, i64, i32, i32 } ; 96B
; === END IRON_TLA_ABI_TYPES ===

; -----------------------------------------------------------------------------
; External Runtime Declarations (from research/llvm_nostd.md)
; -----------------------------------------------------------------------------
declare ptr  @arena_alloc(ptr, i64)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i32  @rt_strcmp(ptr, i64, ptr, i64)
declare i64  @hash_mix64(i64)
declare i64  @hash_bytes(ptr, i64)
declare i64  @hash_combine(i64, i64)
declare ptr  @intern_get_str(i32, ptr)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_char(i32, i8)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)

; -----------------------------------------------------------------------------
; String Constants for Pretty-Printing
; -----------------------------------------------------------------------------
@.str_true    = private unnamed_addr constant [5 x i8] c"TRUE\00", align 1
@.str_false   = private unnamed_addr constant [6 x i8] c"FALSE\00", align 1
@.str_null    = private unnamed_addr constant [5 x i8] c"NULL\00", align 1
@.str_empty_s = private unnamed_addr constant [3 x i8] c"{}\00", align 1
@.str_dotdot  = private unnamed_addr constant [3 x i8] c"..\00", align 1
@.str_comma   = private unnamed_addr constant [3 x i8] c", \00", align 1
@.str_lseq    = private unnamed_addr constant [3 x i8] c"<<\00", align 1
@.str_rseq    = private unnamed_addr constant [3 x i8] c">>\00", align 1
@.str_emptysq = private unnamed_addr constant [5 x i8] c"<<>>\00", align 1
@.str_mapsto  = private unnamed_addr constant [6 x i8] c" |-> \00", align 1
@.str_colongt = private unnamed_addr constant [5 x i8] c" :> \00", align 1
@.str_atat    = private unnamed_addr constant [5 x i8] c" @@ \00", align 1
@.str_and_pfx = private unnamed_addr constant [4 x i8] c"/\\ \00", align 1
@.str_eq_sep  = private unnamed_addr constant [4 x i8] c" = \00", align 1

; =============================================================================
; Internal Helper: Canonical Equivalence-Class Rank for %Val.tag
;   VAL_BOOL(0)->0, VAL_INT(1)->1, VAL_STR(2)->2, VAL_MODEL(3)->3,
;   VAL_SET(4)|VAL_INTERVAL(8)->4,
;   VAL_SEQ(5)|VAL_RECORD(6)|VAL_FUNC(7)->5
; =============================================================================
define internal i32 @val_tag_rank(i32 %tag) {
entry:
  switch i32 %tag, label %other [
    i32 0, label %r0
    i32 1, label %r1
    i32 2, label %r2
    i32 3, label %r3
    i32 4, label %r4
    i32 8, label %r4
    i32 5, label %r5
    i32 6, label %r5
    i32 7, label %r5
  ]
r0:
  ret i32 0
r1:
  ret i32 1
r2:
  ret i32 2
r3:
  ret i32 3
r4:
  ret i32 4
r5:
  ret i32 5
other:
  ret i32 %tag
}

; =============================================================================
; Internal Helpers: In-place Heapsort for %Val*[] and %KVEntry[]
; =============================================================================

; Sift-down for ptr[] (%Val*) array
define internal void @sift_down_vals(ptr %arr, i64 %start, i64 %end) {
entry:
  br label %loop

loop:
  %root = phi i64 [ %start, %entry ], [ %swap_idx, %do_swap ]
  %lchild_tmp = shl i64 %root, 1
  %lchild = add i64 %lchild_tmp, 1
  %has_left = icmp sle i64 %lchild, %end
  br i1 %has_left, label %check_left, label %done

check_left:
  %p_root = getelementptr inbounds ptr, ptr %arr, i64 %root
  %v_root = load ptr, ptr %p_root, align 8
  %p_left = getelementptr inbounds ptr, ptr %arr, i64 %lchild
  %v_left = load ptr, ptr %p_left, align 8
  %cmp_rl = call i32 @val_cmp(ptr %v_root, ptr %v_left)
  %left_gt = icmp slt i32 %cmp_rl, 0
  %best1 = select i1 %left_gt, i64 %lchild, i64 %root
  %v_best1 = select i1 %left_gt, ptr %v_left, ptr %v_root

  %rchild = add i64 %lchild, 1
  %has_right = icmp sle i64 %rchild, %end
  br i1 %has_right, label %check_right, label %after_right

check_right:
  %p_right = getelementptr inbounds ptr, ptr %arr, i64 %rchild
  %v_right = load ptr, ptr %p_right, align 8
  %cmp_br = call i32 @val_cmp(ptr %v_best1, ptr %v_right)
  %right_gt = icmp slt i32 %cmp_br, 0
  %best2 = select i1 %right_gt, i64 %rchild, i64 %best1
  br label %after_right

after_right:
  %swap_idx = phi i64 [ %best1, %check_left ], [ %best2, %check_right ]
  %need_swap = icmp ne i64 %swap_idx, %root
  br i1 %need_swap, label %do_swap, label %done

do_swap:
  %p_swap = getelementptr inbounds ptr, ptr %arr, i64 %swap_idx
  %v_swap = load ptr, ptr %p_swap, align 8
  store ptr %v_swap, ptr %p_root, align 8
  store ptr %v_root, ptr %p_swap, align 8
  br label %loop

done:
  ret void
}

define internal void @sort_vals(ptr %arr, i64 %n) {
entry:
  %small = icmp sle i64 %n, 1
  br i1 %small, label %done, label %heapify_init

heapify_init:
  %n_m2 = sub i64 %n, 2
  %init_start = ashr i64 %n_m2, 1
  %end0 = sub i64 %n, 1
  br label %heapify_loop

heapify_loop:
  %s = phi i64 [ %init_start, %heapify_init ], [ %s_next, %heapify_body ]
  %s_ok = icmp sge i64 %s, 0
  br i1 %s_ok, label %heapify_body, label %extract_init

heapify_body:
  call void @sift_down_vals(ptr %arr, i64 %s, i64 %end0)
  %s_next = sub i64 %s, 1
  br label %heapify_loop

extract_init:
  br label %extract_loop

extract_loop:
  %e = phi i64 [ %end0, %extract_init ], [ %e_next, %extract_body ]
  %e_ok = icmp sgt i64 %e, 0
  br i1 %e_ok, label %extract_body, label %done

extract_body:
  %v0 = load ptr, ptr %arr, align 8
  %pe = getelementptr inbounds ptr, ptr %arr, i64 %e
  %ve = load ptr, ptr %pe, align 8
  store ptr %ve, ptr %arr, align 8
  store ptr %v0, ptr %pe, align 8
  %e_next = sub i64 %e, 1
  call void @sift_down_vals(ptr %arr, i64 0, i64 %e_next)
  br label %extract_loop

done:
  ret void
}

; Sift-down for %KVEntry[] array (sorted by key via @val_cmp)
define internal void @sift_down_kv(ptr %arr, i64 %start, i64 %end) {
entry:
  br label %loop

loop:
  %root = phi i64 [ %start, %entry ], [ %swap_idx, %do_swap ]
  %lchild_tmp = shl i64 %root, 1
  %lchild = add i64 %lchild_tmp, 1
  %has_left = icmp sle i64 %lchild, %end
  br i1 %has_left, label %check_left, label %done

check_left:
  %p_root_k = getelementptr inbounds %KVEntry, ptr %arr, i64 %root, i32 0
  %k_root = load ptr, ptr %p_root_k, align 8
  %p_left_k = getelementptr inbounds %KVEntry, ptr %arr, i64 %lchild, i32 0
  %k_left = load ptr, ptr %p_left_k, align 8
  %cmp_rl = call i32 @val_cmp(ptr %k_root, ptr %k_left)
  %left_gt = icmp slt i32 %cmp_rl, 0
  %best1 = select i1 %left_gt, i64 %lchild, i64 %root
  %k_best1 = select i1 %left_gt, ptr %k_left, ptr %k_root

  %rchild = add i64 %lchild, 1
  %has_right = icmp sle i64 %rchild, %end
  br i1 %has_right, label %check_right, label %after_right

check_right:
  %p_right_k = getelementptr inbounds %KVEntry, ptr %arr, i64 %rchild, i32 0
  %k_right = load ptr, ptr %p_right_k, align 8
  %cmp_br = call i32 @val_cmp(ptr %k_best1, ptr %k_right)
  %right_gt = icmp slt i32 %cmp_br, 0
  %best2 = select i1 %right_gt, i64 %rchild, i64 %best1
  br label %after_right

after_right:
  %swap_idx = phi i64 [ %best1, %check_left ], [ %best2, %check_right ]
  %need_swap = icmp ne i64 %swap_idx, %root
  br i1 %need_swap, label %do_swap, label %done

do_swap:
  %p_root_v = getelementptr inbounds %KVEntry, ptr %arr, i64 %root, i32 1
  %v_root = load ptr, ptr %p_root_v, align 8
  %p_swap_k = getelementptr inbounds %KVEntry, ptr %arr, i64 %swap_idx, i32 0
  %p_swap_v = getelementptr inbounds %KVEntry, ptr %arr, i64 %swap_idx, i32 1
  %k_swap = load ptr, ptr %p_swap_k, align 8
  %v_swap = load ptr, ptr %p_swap_v, align 8
  store ptr %k_swap, ptr %p_root_k, align 8
  store ptr %v_swap, ptr %p_root_v, align 8
  store ptr %k_root, ptr %p_swap_k, align 8
  store ptr %v_root, ptr %p_swap_v, align 8
  br label %loop

done:
  ret void
}

define internal void @sort_kv(ptr %arr, i64 %n) {
entry:
  %small = icmp sle i64 %n, 1
  br i1 %small, label %done, label %heapify_init

heapify_init:
  %n_m2 = sub i64 %n, 2
  %init_start = ashr i64 %n_m2, 1
  %end0 = sub i64 %n, 1
  br label %heapify_loop

heapify_loop:
  %s = phi i64 [ %init_start, %heapify_init ], [ %s_next, %heapify_body ]
  %s_ok = icmp sge i64 %s, 0
  br i1 %s_ok, label %heapify_body, label %extract_init

heapify_body:
  call void @sift_down_kv(ptr %arr, i64 %s, i64 %end0)
  %s_next = sub i64 %s, 1
  br label %heapify_loop

extract_init:
  br label %extract_loop

extract_loop:
  %e = phi i64 [ %end0, %extract_init ], [ %e_next, %extract_body ]
  %e_ok = icmp sgt i64 %e, 0
  br i1 %e_ok, label %extract_body, label %done

extract_body:
  %p0_k = getelementptr inbounds %KVEntry, ptr %arr, i64 0, i32 0
  %p0_v = getelementptr inbounds %KVEntry, ptr %arr, i64 0, i32 1
  %k0 = load ptr, ptr %p0_k, align 8
  %v0 = load ptr, ptr %p0_v, align 8
  %pe_k = getelementptr inbounds %KVEntry, ptr %arr, i64 %e, i32 0
  %pe_v = getelementptr inbounds %KVEntry, ptr %arr, i64 %e, i32 1
  %ke = load ptr, ptr %pe_k, align 8
  %ve = load ptr, ptr %pe_v, align 8
  store ptr %ke, ptr %p0_k, align 8
  store ptr %ve, ptr %p0_v, align 8
  store ptr %k0, ptr %pe_k, align 8
  store ptr %v0, ptr %pe_v, align 8
  %e_next = sub i64 %e, 1
  call void @sift_down_kv(ptr %arr, i64 0, i64 %e_next)
  br label %extract_loop

done:
  ret void
}

; =============================================================================
; 1. Constructors
; =============================================================================

define ptr @val_make_bool(ptr %arena, i64 %b) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %nz = icmp ne i64 %b, 0
  %bv = zext i1 %nz to i64
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 0, ptr %p_tag, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %bv, ptr %p_a, align 8
  ret ptr %v
}

define ptr @val_make_int(ptr %arena, i64 %n) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 1, ptr %p_tag, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %n, ptr %p_a, align 8
  ret ptr %v
}

define ptr @val_make_str(ptr %arena, i32 %sym_id) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 2, ptr %p_tag, align 4
  %s64 = zext i32 %sym_id to i64
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %s64, ptr %p_a, align 8
  ret ptr %v
}

define ptr @val_make_model(ptr %arena, i32 %sym_id) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 3, ptr %p_tag, align 4
  %s64 = zext i32 %sym_id to i64
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %s64, ptr %p_a, align 8
  ret ptr %v
}

define ptr @val_make_interval(ptr %arena, i64 %lo, i64 %hi) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 8, ptr %p_tag, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %lo, ptr %p_a, align 8
  %p_b = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  store i64 %hi, ptr %p_b, align 8
  ret ptr %v
}

define ptr @val_make_set(ptr %arena, ptr %elems, i64 %len) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %done, label %copy_and_sort

copy_and_sort:
  %bytes = shl i64 %len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  call ptr @rt_memcpy(ptr %buf, ptr %elems, i64 %bytes)
  call void @sort_vals(ptr %buf, i64 %len)
  br label %dedup_loop

dedup_loop:
  %i = phi i64 [ 1, %copy_and_sort ], [ %i_next, %dedup_step ]
  %w = phi i64 [ 1, %copy_and_sort ], [ %w_next, %dedup_step ]
  %more = icmp slt i64 %i, %len
  br i1 %more, label %dedup_body, label %store_set

dedup_body:
  %prev_idx = sub i64 %w, 1
  %p_prev = getelementptr inbounds ptr, ptr %buf, i64 %prev_idx
  %v_prev = load ptr, ptr %p_prev, align 8
  %p_cur = getelementptr inbounds ptr, ptr %buf, i64 %i
  %v_cur = load ptr, ptr %p_cur, align 8
  %cmp = call i32 @val_cmp(ptr %v_prev, ptr %v_cur)
  %is_new = icmp ne i32 %cmp, 0
  br i1 %is_new, label %write_new, label %dedup_step

write_new:
  %p_w = getelementptr inbounds ptr, ptr %buf, i64 %w
  store ptr %v_cur, ptr %p_w, align 8
  %w_inc = add i64 %w, 1
  br label %dedup_step

dedup_step:
  %w_next = phi i64 [ %w, %dedup_body ], [ %w_inc, %write_new ]
  %i_next = add i64 %i, 1
  br label %dedup_loop

store_set:
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %w, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  br label %done

done:
  ret ptr %v
}

define ptr @val_make_seq(ptr %arena, ptr %elems, i64 %len) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 5, ptr %p_tag, align 4
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %done, label %do_copy

do_copy:
  %bytes = shl i64 %len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  call ptr @rt_memcpy(ptr %buf, ptr %elems, i64 %bytes)
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %len, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  br label %done

done:
  ret ptr %v
}

define internal ptr @val_make_kv_common(ptr %arena, i32 %tag, ptr %entries, i64 %len) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 %tag, ptr %p_tag, align 4
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %done, label %do_copy

do_copy:
  %bytes = shl i64 %len, 4
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  call ptr @rt_memcpy(ptr %buf, ptr %entries, i64 %bytes)
  call void @sort_kv(ptr %buf, i64 %len)
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %len, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  br label %done

done:
  ret ptr %v
}

define ptr @val_make_record(ptr %arena, ptr %entries, i64 %len) {
entry:
  %v = call ptr @val_make_kv_common(ptr %arena, i32 6, ptr %entries, i64 %len)
  ret ptr %v
}

define ptr @val_make_func(ptr %arena, ptr %entries, i64 %len) {
entry:
  %v = call ptr @val_make_kv_common(ptr %arena, i32 7, ptr %entries, i64 %len)
  ret ptr %v
}

; =============================================================================
; 2. Canonical Total Ordering (@val_cmp) and Structural Equality (@val_eq)
; =============================================================================

define i32 @val_cmp(ptr %a, ptr %b) {
entry:
  %same_ptr = icmp eq ptr %a, %b
  br i1 %same_ptr, label %ret_eq, label %check_null

check_null:
  %a_null = icmp eq ptr %a, null
  br i1 %a_null, label %ret_lt, label %check_b_null
check_b_null:
  %b_null = icmp eq ptr %b, null
  br i1 %b_null, label %ret_gt, label %load_tags

load_tags:
  %p_ta = getelementptr inbounds %Val, ptr %a, i32 0, i32 0
  %ta = load i32, ptr %p_ta, align 4
  %p_tb = getelementptr inbounds %Val, ptr %b, i32 0, i32 0
  %tb = load i32, ptr %p_tb, align 4
  %ra = call i32 @val_tag_rank(i32 %ta)
  %rb = call i32 @val_tag_rank(i32 %tb)
  %rank_eq = icmp eq i32 %ra, %rb
  br i1 %rank_eq, label %same_rank, label %diff_rank

diff_rank:
  %ra_lt = icmp slt i32 %ra, %rb
  %res_r = select i1 %ra_lt, i32 -1, i32 1
  ret i32 %res_r

same_rank:
  switch i32 %ra, label %ret_eq [
    i32 0, label %cmp_int
    i32 1, label %cmp_int
    i32 2, label %cmp_str
    i32 3, label %cmp_str
    i32 4, label %cmp_set_like
    i32 5, label %cmp_func_like
  ]

cmp_int:
  %p_ia = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  %p_ib = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %ib = load i64, ptr %p_ib, align 8
  %ieq = icmp eq i64 %ia, %ib
  br i1 %ieq, label %ret_eq, label %int_ne
int_ne:
  %ilt = icmp slt i64 %ia, %ib
  %ires = select i1 %ilt, i32 -1, i32 1
  ret i32 %ires

cmp_str:
  %p_sa = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %sa64 = load i64, ptr %p_sa, align 8
  %p_sb = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %sb64 = load i64, ptr %p_sb, align 8
  %sym_eq = icmp eq i64 %sa64, %sb64
  br i1 %sym_eq, label %ret_eq, label %str_content
str_content:
  %la_slot = alloca i64, align 8
  %lb_slot = alloca i64, align 8
  %sa32 = trunc i64 %sa64 to i32
  %sb32 = trunc i64 %sb64 to i32
  %pa = call ptr @intern_get_str(i32 %sa32, ptr %la_slot)
  %pb = call ptr @intern_get_str(i32 %sb32, ptr %lb_slot)
  %la = load i64, ptr %la_slot, align 8
  %lb = load i64, ptr %lb_slot, align 8
  %scmp = call i32 @rt_strcmp(ptr %pa, i64 %la, ptr %pb, i64 %lb)
  %s_zero = icmp eq i32 %scmp, 0
  br i1 %s_zero, label %ret_eq, label %str_ne
str_ne:
  %s_neg = icmp slt i32 %scmp, 0
  %s_res = select i1 %s_neg, i32 -1, i32 1
  ret i32 %s_res

; Compare any pair of {VAL_SET (4), VAL_INTERVAL (8)}
cmp_set_like:
  %ca = call i64 @val_set_card(ptr %a)
  %cb = call i64 @val_set_card(ptr %b)
  %ceq = icmp eq i64 %ca, %cb
  br i1 %ceq, label %set_same_card, label %set_diff_card
set_diff_card:
  %clt = icmp slt i64 %ca, %cb
  %cres = select i1 %clt, i32 -1, i32 1
  ret i32 %cres

set_same_card:
  %both_intv_a = icmp eq i32 %ta, 8
  %both_intv_b = icmp eq i32 %tb, 8
  %both_intv = and i1 %both_intv_a, %both_intv_b
  br i1 %both_intv, label %cmp_intv_pair, label %set_elem_init

cmp_intv_pair:
  ; Same cardinality! If card == 0, equal; else compare lo!
  %c_zero = icmp eq i64 %ca, 0
  br i1 %c_zero, label %ret_eq, label %cmp_intv_lo
cmp_intv_lo:
  %p_loa = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %loa = load i64, ptr %p_loa, align 8
  %p_lob = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %lob = load i64, ptr %p_lob, align 8
  %lo_eq = icmp eq i64 %loa, %lob
  br i1 %lo_eq, label %ret_eq, label %lo_ne
lo_ne:
  %lo_lt = icmp slt i64 %loa, %lob
  %lo_res = select i1 %lo_lt, i32 -1, i32 1
  ret i32 %lo_res

set_elem_init:
  %tmp_va = alloca %Val, align 8
  %tmp_vb = alloca %Val, align 8
  %p_tmp_ta = getelementptr inbounds %Val, ptr %tmp_va, i32 0, i32 0
  store i32 1, ptr %p_tmp_ta, align 4
  %p_tmp_tb = getelementptr inbounds %Val, ptr %tmp_vb, i32 0, i32 0
  store i32 1, ptr %p_tmp_tb, align 4
  %p_tmp_aa = getelementptr inbounds %Val, ptr %tmp_va, i32 0, i32 3
  %p_tmp_ab = getelementptr inbounds %Val, ptr %tmp_vb, i32 0, i32 3
  %p_da = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %da = load ptr, ptr %p_da, align 8
  %p_db = getelementptr inbounds %Val, ptr %b, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %p_alo = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %alo = load i64, ptr %p_alo, align 8
  %p_blo = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %blo = load i64, ptr %p_blo, align 8
  br label %set_loop

set_loop:
  %si = phi i64 [ 0, %set_elem_init ], [ %si_next, %set_next ]
  %smore = icmp slt i64 %si, %ca
  br i1 %smore, label %set_get_a, label %ret_eq

set_get_a:
  br i1 %both_intv_a, label %set_a_intv, label %set_a_arr
set_a_intv:
  %av_int = add i64 %alo, %si
  store i64 %av_int, ptr %p_tmp_aa, align 8
  br label %set_get_b
set_a_arr:
  %pa_el = getelementptr inbounds ptr, ptr %da, i64 %si
  %ea_arr = load ptr, ptr %pa_el, align 8
  br label %set_get_b

set_get_b:
  %ea = phi ptr [ %tmp_va, %set_a_intv ], [ %ea_arr, %set_a_arr ]
  br i1 %both_intv_b, label %set_b_intv, label %set_b_arr
set_b_intv:
  %bv_int = add i64 %blo, %si
  store i64 %bv_int, ptr %p_tmp_ab, align 8
  br label %set_cmp_el
set_b_arr:
  %pb_el = getelementptr inbounds ptr, ptr %db, i64 %si
  %eb_arr = load ptr, ptr %pb_el, align 8
  br label %set_cmp_el

set_cmp_el:
  %eb = phi ptr [ %tmp_vb, %set_b_intv ], [ %eb_arr, %set_b_arr ]
  %ecmp = call i32 @val_cmp(ptr %ea, ptr %eb)
  %e_eq = icmp eq i32 %ecmp, 0
  br i1 %e_eq, label %set_next, label %set_diff_el
set_diff_el:
  ret i32 %ecmp
set_next:
  %si_next = add i64 %si, 1
  br label %set_loop

; Compare any pair of {VAL_SEQ (5), VAL_RECORD (6), VAL_FUNC (7)}
cmp_func_like:
  %p_fa = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %fa_len = load i64, ptr %p_fa, align 8
  %p_fb = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %fb_len = load i64, ptr %p_fb, align 8
  %flen_eq = icmp eq i64 %fa_len, %fb_len
  br i1 %flen_eq, label %func_loop_init, label %func_diff_len
func_diff_len:
  %flt = icmp slt i64 %fa_len, %fb_len
  %fres = select i1 %flt, i32 -1, i32 1
  ret i32 %fres

func_loop_init:
  %f_tmp_ka = alloca %Val, align 8
  %f_tmp_kb = alloca %Val, align 8
  %p_fka_t = getelementptr inbounds %Val, ptr %f_tmp_ka, i32 0, i32 0
  store i32 1, ptr %p_fka_t, align 4
  %p_fkb_t = getelementptr inbounds %Val, ptr %f_tmp_kb, i32 0, i32 0
  store i32 1, ptr %p_fkb_t, align 4
  %p_fka_a = getelementptr inbounds %Val, ptr %f_tmp_ka, i32 0, i32 3
  %p_fkb_a = getelementptr inbounds %Val, ptr %f_tmp_kb, i32 0, i32 3
  %p_fda = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %fda = load ptr, ptr %p_fda, align 8
  %p_fdb = getelementptr inbounds %Val, ptr %b, i32 0, i32 5
  %fdb = load ptr, ptr %p_fdb, align 8
  %a_is_seq = icmp eq i32 %ta, 5
  %b_is_seq = icmp eq i32 %tb, 5
  br label %func_loop

func_loop:
  %fi = phi i64 [ 0, %func_loop_init ], [ %fi_next, %func_next ]
  %fmore = icmp slt i64 %fi, %fa_len
  br i1 %fmore, label %func_get_a, label %ret_eq

func_get_a:
  br i1 %a_is_seq, label %fa_seq, label %fa_kv
fa_seq:
  %f_idx1 = add i64 %fi, 1
  store i64 %f_idx1, ptr %p_fka_a, align 8
  %p_fas = getelementptr inbounds ptr, ptr %fda, i64 %fi
  %va_seq = load ptr, ptr %p_fas, align 8
  br label %func_get_b
fa_kv:
  %p_fak = getelementptr inbounds %KVEntry, ptr %fda, i64 %fi, i32 0
  %p_fav = getelementptr inbounds %KVEntry, ptr %fda, i64 %fi, i32 1
  %ka_kv = load ptr, ptr %p_fak, align 8
  %va_kv = load ptr, ptr %p_fav, align 8
  br label %func_get_b

func_get_b:
  %ka = phi ptr [ %f_tmp_ka, %fa_seq ], [ %ka_kv, %fa_kv ]
  %va = phi ptr [ %va_seq, %fa_seq ], [ %va_kv, %fa_kv ]
  br i1 %b_is_seq, label %fb_seq, label %fb_kv
fb_seq:
  %fb_idx1 = add i64 %fi, 1
  store i64 %fb_idx1, ptr %p_fkb_a, align 8
  %p_fbs = getelementptr inbounds ptr, ptr %fdb, i64 %fi
  %vb_seq = load ptr, ptr %p_fbs, align 8
  br label %func_cmp_kv
fb_kv:
  %p_fbk = getelementptr inbounds %KVEntry, ptr %fdb, i64 %fi, i32 0
  %p_fbv = getelementptr inbounds %KVEntry, ptr %fdb, i64 %fi, i32 1
  %kb_kv = load ptr, ptr %p_fbk, align 8
  %vb_kv = load ptr, ptr %p_fbv, align 8
  br label %func_cmp_kv

func_cmp_kv:
  %kb = phi ptr [ %f_tmp_kb, %fb_seq ], [ %kb_kv, %fb_kv ]
  %vb = phi ptr [ %vb_seq, %fb_seq ], [ %vb_kv, %fb_kv ]
  %kcmp = call i32 @val_cmp(ptr %ka, ptr %kb)
  %k_eq = icmp eq i32 %kcmp, 0
  br i1 %k_eq, label %func_cmp_v, label %func_ret_k
func_ret_k:
  ret i32 %kcmp
func_cmp_v:
  %vcmp = call i32 @val_cmp(ptr %va, ptr %vb)
  %v_eq = icmp eq i32 %vcmp, 0
  br i1 %v_eq, label %func_next, label %func_ret_v
func_ret_v:
  ret i32 %vcmp
func_next:
  %fi_next = add i64 %fi, 1
  br label %func_loop

ret_eq:
  ret i32 0
ret_lt:
  ret i32 -1
ret_gt:
  ret i32 1
}

define i32 @val_eq(ptr %a, ptr %b) {
entry:
  %c = call i32 @val_cmp(ptr %a, ptr %b)
  %eq = icmp eq i32 %c, 0
  %res = zext i1 %eq to i32
  ret i32 %res
}

; =============================================================================
; 3. Canonical 64-bit Fingerprinting (@val_hash, @val_fp, @state_fp)
; =============================================================================

define i64 @val_hash(ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_zero, label %check_cache

ret_zero:
  ret i64 0

check_cache:
  %p_flags = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %flags = load i32, ptr %p_flags, align 4
  %has_h = and i32 %flags, 1
  %is_cached = icmp ne i32 %has_h, 0
  br i1 %is_cached, label %ret_cached, label %compute

ret_cached:
  %p_hc = getelementptr inbounds %Val, ptr %v, i32 0, i32 2
  %hc = load i64, ptr %p_hc, align 8
  ret i64 %hc

compute:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %h_default [
    i32 0, label %h_bool
    i32 1, label %h_int
    i32 2, label %h_str
    i32 3, label %h_model
    i32 4, label %h_set
    i32 8, label %h_interval
    i32 5, label %h_seq
    i32 6, label %h_kv
    i32 7, label %h_kv
  ]

h_bool:
  %p_ba = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ba = load i64, ptr %p_ba, align 8
  %hb0 = call i64 @hash_combine(i64 1000003, i64 %ba)
  br label %store_hash

h_int:
  %p_ia = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  %hi_m = call i64 @hash_mix64(i64 %ia)
  %hi0 = call i64 @hash_combine(i64 2000003, i64 %hi_m)
  br label %store_hash

h_str:
  %p_sa = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %sa64 = load i64, ptr %p_sa, align 8
  %sa32 = trunc i64 %sa64 to i32
  %slen_p = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %sa32, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  %shb = call i64 @hash_bytes(ptr %sptr, i64 %slen)
  %hs0 = call i64 @hash_combine(i64 3000017, i64 %shb)
  br label %store_hash

h_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma64 = load i64, ptr %p_ma, align 8
  %ma32 = trunc i64 %ma64 to i32
  %mlen_p = alloca i64, align 8
  %mptr = call ptr @intern_get_str(i32 %ma32, ptr %mlen_p)
  %mlen = load i64, ptr %mlen_p, align 8
  %mhb = call i64 @hash_bytes(ptr %mptr, i64 %mlen)
  %hm0 = call i64 @hash_combine(i64 4000037, i64 %mhb)
  br label %store_hash

; Both VAL_SET and VAL_INTERVAL hash with seed 5000011 + card + each element hash
h_set:
  %p_slen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %set_n = load i64, ptr %p_slen, align 8
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %set_data = load ptr, ptr %p_sdata, align 8
  %hset_init = call i64 @hash_combine(i64 5000011, i64 %set_n)
  br label %h_set_loop

h_set_loop:
  %hsi = phi i64 [ 0, %h_set ], [ %hsi_next, %h_set_body ]
  %hset_acc = phi i64 [ %hset_init, %h_set ], [ %hset_acc2, %h_set_body ]
  %hsmore = icmp slt i64 %hsi, %set_n
  br i1 %hsmore, label %h_set_body, label %store_hash

h_set_body:
  %p_sel = getelementptr inbounds ptr, ptr %set_data, i64 %hsi
  %sel = load ptr, ptr %p_sel, align 8
  %eh = call i64 @val_hash(ptr %sel)
  %hset_acc2 = call i64 @hash_combine(i64 %hset_acc, i64 %eh)
  %hsi_next = add i64 %hsi, 1
  br label %h_set_loop

h_interval:
  %icard = call i64 @val_set_card(ptr %v)
  %p_ilo = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ilo = load i64, ptr %p_ilo, align 8
  %hint_init = call i64 @hash_combine(i64 5000011, i64 %icard)
  br label %h_intv_loop

h_intv_loop:
  %hii = phi i64 [ 0, %h_interval ], [ %hii_next, %h_intv_body ]
  %hint_acc = phi i64 [ %hint_init, %h_interval ], [ %hint_acc2, %h_intv_body ]
  %himore = icmp slt i64 %hii, %icard
  br i1 %himore, label %h_intv_body, label %store_hash

h_intv_body:
  %ival = add i64 %ilo, %hii
  %ival_m = call i64 @hash_mix64(i64 %ival)
  %ival_h = call i64 @hash_combine(i64 2000003, i64 %ival_m)
  %hint_acc2 = call i64 @hash_combine(i64 %hint_acc, i64 %ival_h)
  %hii_next = add i64 %hii, 1
  br label %h_intv_loop

; VAL_SEQ, VAL_RECORD, VAL_FUNC all hash with seed 6000011 + len + (hash(k_i), hash(v_i))
h_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  %hseq_init = call i64 @hash_combine(i64 6000011, i64 %qlen)
  br label %h_seq_loop

h_seq_loop:
  %hqi = phi i64 [ 0, %h_seq ], [ %hqi_next, %h_seq_body ]
  %hseq_acc = phi i64 [ %hseq_init, %h_seq ], [ %hseq_acc3, %h_seq_body ]
  %hqmore = icmp slt i64 %hqi, %qlen
  br i1 %hqmore, label %h_seq_body, label %store_hash

h_seq_body:
  %k_idx1 = add i64 %hqi, 1
  %k_m = call i64 @hash_mix64(i64 %k_idx1)
  %k_h = call i64 @hash_combine(i64 2000003, i64 %k_m)
  %hseq_acc2 = call i64 @hash_combine(i64 %hseq_acc, i64 %k_h)
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %hqi
  %qel = load ptr, ptr %p_qel, align 8
  %qv_h = call i64 @val_hash(ptr %qel)
  %hseq_acc3 = call i64 @hash_combine(i64 %hseq_acc2, i64 %qv_h)
  %hqi_next = add i64 %hqi, 1
  br label %h_seq_loop

h_kv:
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %p_kdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %kdata = load ptr, ptr %p_kdata, align 8
  %hkv_init = call i64 @hash_combine(i64 6000011, i64 %klen)
  br label %h_kv_loop

h_kv_loop:
  %hki = phi i64 [ 0, %h_kv ], [ %hki_next, %h_kv_body ]
  %hkv_acc = phi i64 [ %hkv_init, %h_kv ], [ %hkv_acc3, %h_kv_body ]
  %hkmore = icmp slt i64 %hki, %klen
  br i1 %hkmore, label %h_kv_body, label %store_hash

h_kv_body:
  %p_ek = getelementptr inbounds %KVEntry, ptr %kdata, i64 %hki, i32 0
  %p_ev = getelementptr inbounds %KVEntry, ptr %kdata, i64 %hki, i32 1
  %ek = load ptr, ptr %p_ek, align 8
  %ev = load ptr, ptr %p_ev, align 8
  %ek_h = call i64 @val_hash(ptr %ek)
  %hkv_acc2 = call i64 @hash_combine(i64 %hkv_acc, i64 %ek_h)
  %ev_h = call i64 @val_hash(ptr %ev)
  %hkv_acc3 = call i64 @hash_combine(i64 %hkv_acc2, i64 %ev_h)
  %hki_next = add i64 %hki, 1
  br label %h_kv_loop

h_default:
  br label %store_hash

store_hash:
  %final_h = phi i64 [ %hb0, %h_bool ], [ %hi0, %h_int ], [ %hs0, %h_str ],
                     [ %hm0, %h_model ], [ %hset_acc, %h_set_loop ],
                     [ %hint_acc, %h_intv_loop ], [ %hseq_acc, %h_seq_loop ],
                     [ %hkv_acc, %h_kv_loop ], [ 0, %h_default ]
  %p_hf = getelementptr inbounds %Val, ptr %v, i32 0, i32 2
  store i64 %final_h, ptr %p_hf, align 8
  %new_flags = or i32 %flags, 1
  store i32 %new_flags, ptr %p_flags, align 4
  ret i64 %final_h
}

define i64 @val_fp(ptr %v) {
entry:
  %h = call i64 @val_hash(ptr %v)
  ret i64 %h
}

define i64 @state_fp(ptr %state) {
entry:
  %p_vals = getelementptr inbounds %State, ptr %state, i32 0, i32 0
  %vals = load ptr, ptr %p_vals, align 8
  %p_nv = getelementptr inbounds %State, ptr %state, i32 0, i32 1
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %init_h = call i64 @hash_combine(i64 9000011, i64 %nv)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i_next, %body ]
  %acc = phi i64 [ %init_h, %entry ], [ %acc2, %body ]
  %more = icmp slt i64 %i, %nv
  br i1 %more, label %body, label %done

body:
  %p_v = getelementptr inbounds ptr, ptr %vals, i64 %i
  %v = load ptr, ptr %p_v, align 8
  %vh = call i64 @val_hash(ptr %v)
  %acc2 = call i64 @hash_combine(i64 %acc, i64 %vh)
  %i_next = add i64 %i, 1
  br label %loop

done:
  %p_fp = getelementptr inbounds %State, ptr %state, i32 0, i32 3
  store i64 %acc, ptr %p_fp, align 8
  ret i64 %acc
}

; =============================================================================
; 4. Set Operations
; =============================================================================

define i64 @val_set_card(ptr %v) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %ret_set, label %check_intv

ret_set:
  %p_len = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  ret i64 %len

check_intv:
  %is_intv = icmp eq i32 %tag, 8
  br i1 %is_intv, label %ret_intv, label %not_set

ret_intv:
  %p_lo = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %p_hi = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  %hi = load i64, ptr %p_hi, align 8
  %empty = icmp sgt i64 %lo, %hi
  br i1 %empty, label %ret_zero, label %calc
ret_zero:
  ret i64 0
calc:
  %diff = sub i64 %hi, %lo
  %card = add i64 %diff, 1
  ret i64 %card

not_set:
  ret i64 -1
}

define i32 @val_set_contains(ptr %set_v, ptr %elem_v) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_intv = icmp eq i32 %tag, 8
  br i1 %is_intv, label %check_intv, label %check_set

check_intv:
  %p_et = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 0
  %et = load i32, ptr %p_et, align 4
  %e_is_int = icmp eq i32 %et, 1
  br i1 %e_is_int, label %intv_range, label %ret_false
intv_range:
  %p_ev = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %ev = load i64, ptr %p_ev, align 8
  %p_lo = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %p_hi = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 4
  %hi = load i64, ptr %p_hi, align 8
  %ge_lo = icmp sge i64 %ev, %lo
  %le_hi = icmp sle i64 %ev, %hi
  %in_r = and i1 %ge_lo, %le_hi
  %r_i32 = zext i1 %in_r to i32
  ret i32 %r_i32

check_set:
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %bsearch_init, label %ret_false

bsearch_init:
  %p_len = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %hi0 = sub i64 %len, 1
  br label %bsearch_loop

bsearch_loop:
  %lo_i = phi i64 [ 0, %bsearch_init ], [ %lo_next, %bsearch_step ]
  %hi_i = phi i64 [ %hi0, %bsearch_init ], [ %hi_next, %bsearch_step ]
  %ok = icmp sle i64 %lo_i, %hi_i
  br i1 %ok, label %bsearch_body, label %ret_false

bsearch_body:
  %sum = add i64 %lo_i, %hi_i
  %mid = ashr i64 %sum, 1
  %p_mid = getelementptr inbounds ptr, ptr %data, i64 %mid
  %v_mid = load ptr, ptr %p_mid, align 8
  %cmp = call i32 @val_cmp(ptr %v_mid, ptr %elem_v)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %ret_true, label %bsearch_step

bsearch_step:
  %lt = icmp slt i32 %cmp, 0
  %mid_p1 = add i64 %mid, 1
  %mid_m1 = sub i64 %mid, 1
  %lo_next = select i1 %lt, i64 %mid_p1, i64 %lo_i
  %hi_next = select i1 %lt, i64 %hi_i, i64 %mid_m1
  br label %bsearch_loop

ret_true:
  ret i32 1
ret_false:
  ret i32 0
}

define i32 @val_in(ptr %elem_v, ptr %set_v) {
entry:
  %r = call i32 @val_set_contains(ptr %set_v, ptr %elem_v)
  ret i32 %r
}

define ptr @val_set_to_array(ptr %arena, ptr %set_v, ptr %out_len) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %from_set, label %check_intv

from_set:
  %p_len = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  store i64 %len, ptr %out_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  ret ptr %data

check_intv:
  %is_intv = icmp eq i32 %tag, 8
  br i1 %is_intv, label %from_intv, label %not_set

from_intv:
  %card = call i64 @val_set_card(ptr %set_v)
  store i64 %card, ptr %out_len, align 8
  %empty = icmp sle i64 %card, 0
  br i1 %empty, label %ret_null, label %mat_init

mat_init:
  %bytes = shl i64 %card, 3
  %arr = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %p_lo = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  br label %mat_loop

mat_loop:
  %i = phi i64 [ 0, %mat_init ], [ %i_next, %mat_body ]
  %more = icmp slt i64 %i, %card
  br i1 %more, label %mat_body, label %mat_done

mat_body:
  %n = add i64 %lo, %i
  %iv = call ptr @val_make_int(ptr %arena, i64 %n)
  %slot = getelementptr inbounds ptr, ptr %arr, i64 %i
  store ptr %iv, ptr %slot, align 8
  %i_next = add i64 %i, 1
  br label %mat_loop

mat_done:
  ret ptr %arr

not_set:
  store i64 0, ptr %out_len, align 8
  br label %ret_null
ret_null:
  ret ptr null
}

define ptr @val_set_union(ptr %arena, ptr %a, ptr %b) {
entry:
  %la_p = alloca i64, align 8
  %lb_p = alloca i64, align 8
  %aa = call ptr @val_set_to_array(ptr %arena, ptr %a, ptr %la_p)
  %bb = call ptr @val_set_to_array(ptr %arena, ptr %b, ptr %lb_p)
  %la = load i64, ptr %la_p, align 8
  %lb = load i64, ptr %lb_p, align 8
  %tot = add i64 %la, %lb
  %is_empty = icmp sle i64 %tot, 0
  br i1 %is_empty, label %ret_empty, label %alloc_buf

ret_empty:
  %ev = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %ev

alloc_buf:
  %bytes = shl i64 %tot, 3
  %out = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %merge_loop

merge_loop:
  %ia = phi i64 [ 0, %alloc_buf ], [ %ia_n, %merge_step ]
  %ib = phi i64 [ 0, %alloc_buf ], [ %ib_n, %merge_step ]
  %k  = phi i64 [ 0, %alloc_buf ], [ %k_n, %merge_step ]
  %ha = icmp slt i64 %ia, %la
  %hb = icmp slt i64 %ib, %lb
  %both = and i1 %ha, %hb
  br i1 %both, label %cmp_both, label %tail_a

cmp_both:
  %pa = getelementptr inbounds ptr, ptr %aa, i64 %ia
  %va = load ptr, ptr %pa, align 8
  %pb = getelementptr inbounds ptr, ptr %bb, i64 %ib
  %vb = load ptr, ptr %pb, align 8
  %c = call i32 @val_cmp(ptr %va, ptr %vb)
  %pk = getelementptr inbounds ptr, ptr %out, i64 %k
  %c_lt = icmp slt i32 %c, 0
  br i1 %c_lt, label %take_a, label %check_gt

take_a:
  store ptr %va, ptr %pk, align 8
  %ia1 = add i64 %ia, 1
  br label %merge_step

check_gt:
  %c_gt = icmp sgt i32 %c, 0
  br i1 %c_gt, label %take_b, label %take_both

take_b:
  store ptr %vb, ptr %pk, align 8
  %ib1 = add i64 %ib, 1
  br label %merge_step

take_both:
  store ptr %va, ptr %pk, align 8
  %ia2 = add i64 %ia, 1
  %ib2 = add i64 %ib, 1
  br label %merge_step

merge_step:
  %ia_n = phi i64 [ %ia1, %take_a ], [ %ia, %take_b ], [ %ia2, %take_both ]
  %ib_n = phi i64 [ %ib, %take_a ], [ %ib1, %take_b ], [ %ib2, %take_both ]
  %k_n = add i64 %k, 1
  br label %merge_loop

tail_a:
  %tia = phi i64 [ %ia, %merge_loop ], [ %tia_n, %tail_a_body ]
  %tk1 = phi i64 [ %k, %merge_loop ], [ %tk1_n, %tail_a_body ]
  %more_a = icmp slt i64 %tia, %la
  br i1 %more_a, label %tail_a_body, label %tail_b

tail_a_body:
  %pta = getelementptr inbounds ptr, ptr %aa, i64 %tia
  %vta = load ptr, ptr %pta, align 8
  %ptk1 = getelementptr inbounds ptr, ptr %out, i64 %tk1
  store ptr %vta, ptr %ptk1, align 8
  %tia_n = add i64 %tia, 1
  %tk1_n = add i64 %tk1, 1
  br label %tail_a

tail_b:
  %tib = phi i64 [ %ib, %tail_a ], [ %tib_n, %tail_b_body ]
  %tk2 = phi i64 [ %tk1, %tail_a ], [ %tk2_n, %tail_b_body ]
  %more_b = icmp slt i64 %tib, %lb
  br i1 %more_b, label %tail_b_body, label %finish

tail_b_body:
  %ptb = getelementptr inbounds ptr, ptr %bb, i64 %tib
  %vtb = load ptr, ptr %ptb, align 8
  %ptk2 = getelementptr inbounds ptr, ptr %out, i64 %tk2
  store ptr %vtb, ptr %ptk2, align 8
  %tib_n = add i64 %tib, 1
  %tk2_n = add i64 %tk2, 1
  br label %tail_b

finish:
  ; Already strictly sorted & deduplicated!
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  %p_len = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %tk2, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %out, ptr %p_data, align 8
  ret ptr %res
}

define ptr @val_set_intersect(ptr %arena, ptr %a, ptr %b) {
entry:
  %la_p = alloca i64, align 8
  %aa = call ptr @val_set_to_array(ptr %arena, ptr %a, ptr %la_p)
  %la = load i64, ptr %la_p, align 8
  %is_empty = icmp sle i64 %la, 0
  br i1 %is_empty, label %ret_empty, label %alloc_buf

ret_empty:
  %ev = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %ev

alloc_buf:
  %bytes = shl i64 %la, 3
  %out = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %loop

loop:
  %i = phi i64 [ 0, %alloc_buf ], [ %i_n, %step ]
  %k = phi i64 [ 0, %alloc_buf ], [ %k_n, %step ]
  %more = icmp slt i64 %i, %la
  br i1 %more, label %body, label %finish

body:
  %pa = getelementptr inbounds ptr, ptr %aa, i64 %i
  %va = load ptr, ptr %pa, align 8
  %in_b = call i32 @val_set_contains(ptr %b, ptr %va)
  %yes = icmp ne i32 %in_b, 0
  br i1 %yes, label %keep, label %step

keep:
  %pk = getelementptr inbounds ptr, ptr %out, i64 %k
  store ptr %va, ptr %pk, align 8
  %k_inc = add i64 %k, 1
  br label %step

step:
  %k_n = phi i64 [ %k, %body ], [ %k_inc, %keep ]
  %i_n = add i64 %i, 1
  br label %loop

finish:
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  %p_len = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %k, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %out, ptr %p_data, align 8
  ret ptr %res
}

define ptr @val_set_diff(ptr %arena, ptr %a, ptr %b) {
entry:
  %la_p = alloca i64, align 8
  %aa = call ptr @val_set_to_array(ptr %arena, ptr %a, ptr %la_p)
  %la = load i64, ptr %la_p, align 8
  %is_empty = icmp sle i64 %la, 0
  br i1 %is_empty, label %ret_empty, label %alloc_buf

ret_empty:
  %ev = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %ev

alloc_buf:
  %bytes = shl i64 %la, 3
  %out = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %loop

loop:
  %i = phi i64 [ 0, %alloc_buf ], [ %i_n, %step ]
  %k = phi i64 [ 0, %alloc_buf ], [ %k_n, %step ]
  %more = icmp slt i64 %i, %la
  br i1 %more, label %body, label %finish

body:
  %pa = getelementptr inbounds ptr, ptr %aa, i64 %i
  %va = load ptr, ptr %pa, align 8
  %in_b = call i32 @val_set_contains(ptr %b, ptr %va)
  %no = icmp eq i32 %in_b, 0
  br i1 %no, label %keep, label %step

keep:
  %pk = getelementptr inbounds ptr, ptr %out, i64 %k
  store ptr %va, ptr %pk, align 8
  %k_inc = add i64 %k, 1
  br label %step

step:
  %k_n = phi i64 [ %k, %body ], [ %k_inc, %keep ]
  %i_n = add i64 %i, 1
  br label %loop

finish:
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  %p_len = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %k, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %out, ptr %p_data, align 8
  ret ptr %res
}

define i32 @val_set_subseteq(ptr %a, ptr %b) {
entry:
  %ca = call i64 @val_set_card(ptr %a)
  %cb = call i64 @val_set_card(ptr %b)
  %too_big = icmp sgt i64 %ca, %cb
  br i1 %too_big, label %ret_false, label %check_empty

check_empty:
  %is_empty = icmp sle i64 %ca, 0
  br i1 %is_empty, label %ret_true, label %check_tag_a

check_tag_a:
  %p_ta = getelementptr inbounds %Val, ptr %a, i32 0, i32 0
  %ta = load i32, ptr %p_ta, align 4
  %a_is_intv = icmp eq i32 %ta, 8
  %p_da = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %da = load ptr, ptr %p_da, align 8
  %p_lo = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %tmp = alloca %Val, align 8
  %p_tt = getelementptr inbounds %Val, ptr %tmp, i32 0, i32 0
  store i32 1, ptr %p_tt, align 4
  %p_ta_val = getelementptr inbounds %Val, ptr %tmp, i32 0, i32 3
  br label %loop

loop:
  %i = phi i64 [ 0, %check_tag_a ], [ %i_n, %next ]
  %more = icmp slt i64 %i, %ca
  br i1 %more, label %get_el, label %ret_true

get_el:
  br i1 %a_is_intv, label %el_intv, label %el_arr
el_intv:
  %nv = add i64 %lo, %i
  store i64 %nv, ptr %p_ta_val, align 8
  br label %test_el
el_arr:
  %pe = getelementptr inbounds ptr, ptr %da, i64 %i
  %ve = load ptr, ptr %pe, align 8
  br label %test_el

test_el:
  %cur = phi ptr [ %tmp, %el_intv ], [ %ve, %el_arr ]
  %in_b = call i32 @val_set_contains(ptr %b, ptr %cur)
  %ok = icmp ne i32 %in_b, 0
  br i1 %ok, label %next, label %ret_false

next:
  %i_n = add i64 %i, 1
  br label %loop

ret_true:
  ret i32 1
ret_false:
  ret i32 0
}

; SUBSET S (powerset)
define ptr @val_set_powerset(ptr %arena, ptr %s) {
entry:
  %len_p = alloca i64, align 8
  %arr = call ptr @val_set_to_array(ptr %arena, ptr %s, ptr %len_p)
  %n = load i64, ptr %len_p, align 8
  %too_big = icmp sgt i64 %n, 24
  br i1 %too_big, label %ret_null, label %build

ret_null:
  ret ptr null

build:
  %total = shl i64 1, %n
  %tot_bytes = shl i64 %total, 3
  %subsets = call ptr @arena_alloc(ptr %arena, i64 %tot_bytes)
  %tmp_bytes = shl i64 %n, 3
  %tmp_is_z = icmp sle i64 %n, 0
  %alloc_sz = select i1 %tmp_is_z, i64 8, i64 %tmp_bytes
  %tmp_buf = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  br label %mask_loop

mask_loop:
  %mask = phi i64 [ 0, %build ], [ %mask_n, %mask_store ]
  %mmore = icmp slt i64 %mask, %total
  br i1 %mmore, label %bit_init, label %finish

bit_init:
  br label %bit_loop

bit_loop:
  %bit = phi i64 [ 0, %bit_init ], [ %bit_n, %bit_step ]
  %cnt = phi i64 [ 0, %bit_init ], [ %cnt_n, %bit_step ]
  %bmore = icmp slt i64 %bit, %n
  br i1 %bmore, label %bit_body, label %mask_store

bit_body:
  %shifted = lshr i64 %mask, %bit
  %lsb = and i64 %shifted, 1
  %has_bit = icmp ne i64 %lsb, 0
  br i1 %has_bit, label %bit_add, label %bit_step

bit_add:
  %p_el = getelementptr inbounds ptr, ptr %arr, i64 %bit
  %el = load ptr, ptr %p_el, align 8
  %p_dst = getelementptr inbounds ptr, ptr %tmp_buf, i64 %cnt
  store ptr %el, ptr %p_dst, align 8
  %cnt_inc = add i64 %cnt, 1
  br label %bit_step

bit_step:
  %cnt_n = phi i64 [ %cnt, %bit_body ], [ %cnt_inc, %bit_add ]
  %bit_n = add i64 %bit, 1
  br label %bit_loop

mask_store:
  %sub = call ptr @val_make_set(ptr %arena, ptr %tmp_buf, i64 %cnt)
  %p_sub = getelementptr inbounds ptr, ptr %subsets, i64 %mask
  store ptr %sub, ptr %p_sub, align 8
  %mask_n = add i64 %mask, 1
  br label %mask_loop

finish:
  %res = call ptr @val_make_set(ptr %arena, ptr %subsets, i64 %total)
  ret ptr %res
}

; UNION S (big union of a set of sets)
define ptr @val_set_big_union(ptr %arena, ptr %s) {
entry:
  %len_p = alloca i64, align 8
  %outer = call ptr @val_set_to_array(ptr %arena, ptr %s, ptr %len_p)
  %n = load i64, ptr %len_p, align 8
  %acc0 = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %body ]
  %acc = phi ptr [ %acc0, %entry ], [ %acc_n, %body ]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %done

body:
  %p_sub = getelementptr inbounds ptr, ptr %outer, i64 %i
  %sub = load ptr, ptr %p_sub, align 8
  %acc_n = call ptr @val_set_union(ptr %arena, ptr %acc, ptr %sub)
  %i_n = add i64 %i, 1
  br label %loop

done:
  ret ptr %acc
}

; =============================================================================
; 5. Sequence / Record / Function Operations & EXCEPT Helpers
; =============================================================================

define ptr @val_func_apply(ptr %func_v, ptr %key_v) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_seq = icmp eq i32 %tag, 5
  br i1 %is_seq, label %apply_seq, label %check_kv

apply_seq:
  %p_kt = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 0
  %kt = load i32, ptr %p_kt, align 4
  %k_int = icmp eq i32 %kt, 1
  br i1 %k_int, label %seq_bounds, label %ret_null
seq_bounds:
  %p_ki = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 3
  %ki = load i64, ptr %p_ki, align 8
  %p_qlen = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %ge1 = icmp sge i64 %ki, 1
  %le_n = icmp sle i64 %ki, %qlen
  %in_b = and i1 %ge1, %le_n
  br i1 %in_b, label %seq_load, label %ret_null
seq_load:
  %idx0 = sub i64 %ki, 1
  %p_qdata = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  %p_el = getelementptr inbounds ptr, ptr %qdata, i64 %idx0
  %el = load ptr, ptr %p_el, align 8
  ret ptr %el

check_kv:
  %is_rec = icmp eq i32 %tag, 6
  %is_fn  = icmp eq i32 %tag, 7
  %is_kv  = or i1 %is_rec, %is_fn
  br i1 %is_kv, label %bsearch_init, label %ret_null

bsearch_init:
  %p_len = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %hi0 = sub i64 %len, 1
  br label %bsearch_loop

bsearch_loop:
  %lo_i = phi i64 [ 0, %bsearch_init ], [ %lo_next, %bsearch_step ]
  %hi_i = phi i64 [ %hi0, %bsearch_init ], [ %hi_next, %bsearch_step ]
  %ok = icmp sle i64 %lo_i, %hi_i
  br i1 %ok, label %bsearch_body, label %ret_null

bsearch_body:
  %sum = add i64 %lo_i, %hi_i
  %mid = ashr i64 %sum, 1
  %p_mk = getelementptr inbounds %KVEntry, ptr %data, i64 %mid, i32 0
  %mk = load ptr, ptr %p_mk, align 8
  %cmp = call i32 @val_cmp(ptr %mk, ptr %key_v)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %found, label %bsearch_step

found:
  %p_mv = getelementptr inbounds %KVEntry, ptr %data, i64 %mid, i32 1
  %mv = load ptr, ptr %p_mv, align 8
  ret ptr %mv

bsearch_step:
  %lt = icmp slt i32 %cmp, 0
  %mid_p1 = add i64 %mid, 1
  %mid_m1 = sub i64 %mid, 1
  %lo_next = select i1 %lt, i64 %mid_p1, i64 %lo_i
  %hi_next = select i1 %lt, i64 %hi_i, i64 %mid_m1
  br label %bsearch_loop

ret_null:
  ret ptr null
}

define ptr @val_func_domain(ptr %arena, ptr %func_v) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_seq = icmp eq i32 %tag, 5
  br i1 %is_seq, label %dom_seq, label %check_kv

dom_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %intv = call ptr @val_make_interval(ptr %arena, i64 1, i64 %qlen)
  ret ptr %intv

check_kv:
  %is_rec = icmp eq i32 %tag, 6
  %is_fn  = icmp eq i32 %tag, 7
  %is_kv  = or i1 %is_rec, %is_fn
  br i1 %is_kv, label %dom_kv, label %ret_null

dom_kv:
  %p_len = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %ret_empty, label %copy_keys

ret_empty:
  %es = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %es

copy_keys:
  %bytes = shl i64 %len, 3
  %keys = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %p_data = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %copy_keys ], [ %i_n, %body ]
  %more = icmp slt i64 %i, %len
  br i1 %more, label %body, label %done

body:
  %p_k = getelementptr inbounds %KVEntry, ptr %data, i64 %i, i32 0
  %k = load ptr, ptr %p_k, align 8
  %p_dst = getelementptr inbounds ptr, ptr %keys, i64 %i
  store ptr %k, ptr %p_dst, align 8
  %i_n = add i64 %i, 1
  br label %loop

done:
  ; Keys are already strictly sorted & unique!
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 4, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %len, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %keys, ptr %p_rd, align 8
  ret ptr %res

ret_null:
  ret ptr null
}

; EXCEPT single-level update: [func_v EXCEPT ![key_v] = new_val]
; Per TLA+ semantics, if key_v is not in DOMAIN func_v, returns func_v unchanged.
define ptr @val_func_except(ptr %arena, ptr %func_v, ptr %key_v, ptr %new_val) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_seq = icmp eq i32 %tag, 5
  br i1 %is_seq, label %ex_seq, label %check_kv

ex_seq:
  %p_kt = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 0
  %kt = load i32, ptr %p_kt, align 4
  %k_int = icmp eq i32 %kt, 1
  br i1 %k_int, label %ex_seq_bounds, label %ret_orig
ex_seq_bounds:
  %p_ki = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 3
  %ki = load i64, ptr %p_ki, align 8
  %p_qlen = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %ge1 = icmp sge i64 %ki, 1
  %le_n = icmp sle i64 %ki, %qlen
  %in_b = and i1 %ge1, %le_n
  br i1 %in_b, label %ex_seq_copy, label %ret_orig
ex_seq_copy:
  %p_qdata = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  %new_seq = call ptr @val_make_seq(ptr %arena, ptr %qdata, i64 %qlen)
  %p_nd = getelementptr inbounds %Val, ptr %new_seq, i32 0, i32 5
  %nd = load ptr, ptr %p_nd, align 8
  %idx0 = sub i64 %ki, 1
  %p_slot = getelementptr inbounds ptr, ptr %nd, i64 %idx0
  store ptr %new_val, ptr %p_slot, align 8
  ret ptr %new_seq

check_kv:
  %is_rec = icmp eq i32 %tag, 6
  %is_fn  = icmp eq i32 %tag, 7
  %is_kv  = or i1 %is_rec, %is_fn
  br i1 %is_kv, label %ex_kv_search, label %ret_orig

ex_kv_search:
  %p_len = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %hi0 = sub i64 %len, 1
  br label %bs_loop

bs_loop:
  %lo_i = phi i64 [ 0, %ex_kv_search ], [ %lo_next, %bs_step ]
  %hi_i = phi i64 [ %hi0, %ex_kv_search ], [ %hi_next, %bs_step ]
  %ok = icmp sle i64 %lo_i, %hi_i
  br i1 %ok, label %bs_body, label %ret_orig

bs_body:
  %sum = add i64 %lo_i, %hi_i
  %mid = ashr i64 %sum, 1
  %p_mk = getelementptr inbounds %KVEntry, ptr %data, i64 %mid, i32 0
  %mk = load ptr, ptr %p_mk, align 8
  %cmp = call i32 @val_cmp(ptr %mk, ptr %key_v)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %kv_clone, label %bs_step

bs_step:
  %lt = icmp slt i32 %cmp, 0
  %mid_p1 = add i64 %mid, 1
  %mid_m1 = sub i64 %mid, 1
  %lo_next = select i1 %lt, i64 %mid_p1, i64 %lo_i
  %hi_next = select i1 %lt, i64 %hi_i, i64 %mid_m1
  br label %bs_loop

kv_clone:
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 %tag, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %len, ptr %p_rl, align 8
  %bytes = shl i64 %len, 4
  %nbuf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  call ptr @rt_memcpy(ptr %nbuf, ptr %data, i64 %bytes)
  %p_upd_v = getelementptr inbounds %KVEntry, ptr %nbuf, i64 %mid, i32 1
  store ptr %new_val, ptr %p_upd_v, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %nbuf, ptr %p_rd, align 8
  ret ptr %res

ret_orig:
  ret ptr %func_v
}

; TLC @@ operator: f @@ g (f takes precedence over g on overlapping domain)
define ptr @val_func_merge(ptr %arena, ptr %f, ptr %g) {
entry:
  %dom_f = call ptr @val_func_domain(ptr %arena, ptr %f)
  %dom_g = call ptr @val_func_domain(ptr %arena, ptr %g)
  %dom_u = call ptr @val_set_union(ptr %arena, ptr %dom_f, ptr %dom_g)
  %len_p = alloca i64, align 8
  %keys = call ptr @val_set_to_array(ptr %arena, ptr %dom_u, ptr %len_p)
  %n = load i64, ptr %len_p, align 8
  %is_empty = icmp sle i64 %n, 0
  br i1 %is_empty, label %ret_empty, label %build

ret_empty:
  %ef = call ptr @val_make_func(ptr %arena, ptr null, i64 0)
  ret ptr %ef

build:
  %bytes = shl i64 %n, 4
  %entries = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %loop

loop:
  %i = phi i64 [ 0, %build ], [ %i_n, %store_kv ]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %done

body:
  %p_k = getelementptr inbounds ptr, ptr %keys, i64 %i
  %k = load ptr, ptr %p_k, align 8
  %vf = call ptr @val_func_apply(ptr %f, ptr %k)
  %in_f = icmp ne ptr %vf, null
  br i1 %in_f, label %store_kv, label %from_g

from_g:
  %vg = call ptr @val_func_apply(ptr %g, ptr %k)
  br label %store_kv

store_kv:
  %v_sel = phi ptr [ %vf, %body ], [ %vg, %from_g ]
  %p_ek = getelementptr inbounds %KVEntry, ptr %entries, i64 %i, i32 0
  %p_ev = getelementptr inbounds %KVEntry, ptr %entries, i64 %i, i32 1
  store ptr %k, ptr %p_ek, align 8
  store ptr %v_sel, ptr %p_ev, align 8
  %i_n = add i64 %i, 1
  br label %loop

done:
  ; Keys from val_set_union are already sorted!
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 7, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %n, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %entries, ptr %p_rd, align 8
  ret ptr %res
}

; Sequence concatenation: a \o b
define ptr @val_seq_concat(ptr %arena, ptr %a, ptr %b) {
entry:
  %p_la = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %la = load i64, ptr %p_la, align 8
  %p_lb = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %lb = load i64, ptr %p_lb, align 8
  %tot = add i64 %la, %lb
  %is_empty = icmp sle i64 %tot, 0
  br i1 %is_empty, label %ret_empty, label %alloc_buf

ret_empty:
  %es = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %es

alloc_buf:
  %bytes = shl i64 %tot, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %has_a = icmp sgt i64 %la, 0
  br i1 %has_a, label %cp_a, label %check_b

cp_a:
  %p_da = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %da = load ptr, ptr %p_da, align 8
  %ba = shl i64 %la, 3
  call ptr @rt_memcpy(ptr %buf, ptr %da, i64 %ba)
  br label %check_b

check_b:
  %has_b = icmp sgt i64 %lb, 0
  br i1 %has_b, label %cp_b, label %finish

cp_b:
  %p_db = getelementptr inbounds %Val, ptr %b, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %bb = shl i64 %lb, 3
  %dst_b = getelementptr inbounds ptr, ptr %buf, i64 %la
  call ptr @rt_memcpy(ptr %dst_b, ptr %db, i64 %bb)
  br label %finish

finish:
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 5, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %tot, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %buf, ptr %p_rd, align 8
  ret ptr %res
}

; Append(seq, elem)
define ptr @val_seq_append(ptr %arena, ptr %seq, ptr %elem) {
entry:
  %p_len = getelementptr inbounds %Val, ptr %seq, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %nlen = add i64 %len, 1
  %bytes = shl i64 %nlen, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %has_old = icmp sgt i64 %len, 0
  br i1 %has_old, label %cp_old, label %put_new

cp_old:
  %p_data = getelementptr inbounds %Val, ptr %seq, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %ob = shl i64 %len, 3
  call ptr @rt_memcpy(ptr %buf, ptr %data, i64 %ob)
  br label %put_new

put_new:
  %p_last = getelementptr inbounds ptr, ptr %buf, i64 %len
  store ptr %elem, ptr %p_last, align 8
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 5, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %nlen, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %buf, ptr %p_rd, align 8
  ret ptr %res
}

; SubSeq(seq, m, n) (1-based inclusive)
define ptr @val_seq_subseq(ptr %arena, ptr %seq, i64 %m, i64 %n) {
entry:
  %empty_rng = icmp sgt i64 %m, %n
  br i1 %empty_rng, label %ret_empty, label %check_bounds

check_bounds:
  %p_len = getelementptr inbounds %Val, ptr %seq, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %m_lo = icmp slt i64 %m, 1
  %m_c = select i1 %m_lo, i64 1, i64 %m
  %n_hi = icmp sgt i64 %n, %len
  %n_c = select i1 %n_hi, i64 %len, i64 %n
  %empty2 = icmp sgt i64 %m_c, %n_c
  br i1 %empty2, label %ret_empty, label %slice

slice:
  %p_data = getelementptr inbounds %Val, ptr %seq, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %start0 = sub i64 %m_c, 1
  %diff = sub i64 %n_c, %m_c
  %cnt = add i64 %diff, 1
  %src_p = getelementptr inbounds ptr, ptr %data, i64 %start0
  %res = call ptr @val_make_seq(ptr %arena, ptr %src_p, i64 %cnt)
  ret ptr %res

ret_empty:
  %es = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %es
}

; =============================================================================
; 6. TLC-Formatted Pretty-Printing (@val_print_fd, @val_print, @state_print)
; =============================================================================

define void @val_print_fd(i32 %fd, ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %p_null, label %dispatch

p_null:
  call void @io_write_cstr(i32 %fd, ptr @.str_null)
  ret void

dispatch:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %done [
    i32 0, label %p_bool
    i32 1, label %p_int
    i32 2, label %p_str
    i32 3, label %p_model
    i32 4, label %p_set
    i32 5, label %p_seq
    i32 6, label %p_rec
    i32 7, label %p_func
    i32 8, label %p_intv
  ]

p_bool:
  %p_ba = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ba = load i64, ptr %p_ba, align 8
  %is_t = icmp ne i64 %ba, 0
  %bstr = select i1 %is_t, ptr @.str_true, ptr @.str_false
  call void @io_write_cstr(i32 %fd, ptr %bstr)
  ret void

p_int:
  %p_ia = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  call void @io_write_i64(i32 %fd, i64 %ia)
  ret void

p_str:
  %p_sa = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %sa64 = load i64, ptr %p_sa, align 8
  %sa32 = trunc i64 %sa64 to i32
  %slen_p = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %sa32, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  call void @io_write_char(i32 %fd, i8 34)
  call void @io_write_str(i32 %fd, ptr %sptr, i64 %slen)
  call void @io_write_char(i32 %fd, i8 34)
  ret void

p_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma64 = load i64, ptr %p_ma, align 8
  %ma32 = trunc i64 %ma64 to i32
  %mlen_p = alloca i64, align 8
  %mptr = call ptr @intern_get_str(i32 %ma32, ptr %mlen_p)
  %mlen = load i64, ptr %mlen_p, align 8
  call void @io_write_str(i32 %fd, ptr %mptr, i64 %mlen)
  ret void

p_set:
  %p_slen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %slen_v = load i64, ptr %p_slen, align 8
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %sdata = load ptr, ptr %p_sdata, align 8
  call void @io_write_char(i32 %fd, i8 123)
  br label %set_loop

set_loop:
  %si = phi i64 [ 0, %p_set ], [ %si_n, %set_body ]
  %smore = icmp slt i64 %si, %slen_v
  br i1 %smore, label %set_sep, label %set_end

set_sep:
  %s_gt0 = icmp sgt i64 %si, 0
  br i1 %s_gt0, label %set_comma, label %set_body
set_comma:
  call void @io_write_cstr(i32 %fd, ptr @.str_comma)
  br label %set_body

set_body:
  %p_sel = getelementptr inbounds ptr, ptr %sdata, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  call void @val_print_fd(i32 %fd, ptr %sel)
  %si_n = add i64 %si, 1
  br label %set_loop

set_end:
  call void @io_write_char(i32 %fd, i8 125)
  ret void

p_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  call void @io_write_cstr(i32 %fd, ptr @.str_lseq)
  br label %seq_loop

seq_loop:
  %qi = phi i64 [ 0, %p_seq ], [ %qi_n, %seq_body ]
  %qmore = icmp slt i64 %qi, %qlen
  br i1 %qmore, label %seq_sep, label %seq_end

seq_sep:
  %q_gt0 = icmp sgt i64 %qi, 0
  br i1 %q_gt0, label %seq_comma, label %seq_body
seq_comma:
  call void @io_write_cstr(i32 %fd, ptr @.str_comma)
  br label %seq_body

seq_body:
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %qi
  %qel = load ptr, ptr %p_qel, align 8
  call void @val_print_fd(i32 %fd, ptr %qel)
  %qi_n = add i64 %qi, 1
  br label %seq_loop

seq_end:
  call void @io_write_cstr(i32 %fd, ptr @.str_rseq)
  ret void

p_rec:
  %p_rlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %p_rdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  %rlen_p = alloca i64, align 8
  call void @io_write_char(i32 %fd, i8 91)
  br label %rec_loop

rec_loop:
  %ri = phi i64 [ 0, %p_rec ], [ %ri_n, %rec_body ]
  %rmore = icmp slt i64 %ri, %rlen
  br i1 %rmore, label %rec_sep, label %rec_end

rec_sep:
  %r_gt0 = icmp sgt i64 %ri, 0
  br i1 %r_gt0, label %rec_comma, label %rec_body
rec_comma:
  call void @io_write_cstr(i32 %fd, ptr @.str_comma)
  br label %rec_body

rec_body:
  %p_rk = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 0
  %p_rv = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rk = load ptr, ptr %p_rk, align 8
  %rv = load ptr, ptr %p_rv, align 8
  ; Record keys are VAL_STR, printed without quotes in TLC
  %p_rksym = getelementptr inbounds %Val, ptr %rk, i32 0, i32 3
  %rksym64 = load i64, ptr %p_rksym, align 8
  %rksym32 = trunc i64 %rksym64 to i32
  %rkptr = call ptr @intern_get_str(i32 %rksym32, ptr %rlen_p)
  %rklen = load i64, ptr %rlen_p, align 8
  call void @io_write_str(i32 %fd, ptr %rkptr, i64 %rklen)
  call void @io_write_cstr(i32 %fd, ptr @.str_mapsto)
  call void @val_print_fd(i32 %fd, ptr %rv)
  %ri_n = add i64 %ri, 1
  br label %rec_loop

rec_end:
  call void @io_write_char(i32 %fd, i8 93)
  ret void

p_func:
  %p_flen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %flen = load i64, ptr %p_flen, align 8
  %f_empty = icmp sle i64 %flen, 0
  br i1 %f_empty, label %p_func_empty, label %p_func_ne

p_func_empty:
  call void @io_write_cstr(i32 %fd, ptr @.str_emptysq)
  ret void

p_func_ne:
  %p_fdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  call void @io_write_char(i32 %fd, i8 40)
  br label %fn_loop

fn_loop:
  %fi = phi i64 [ 0, %p_func_ne ], [ %fi_n, %fn_body ]
  %fmore = icmp slt i64 %fi, %flen
  br i1 %fmore, label %fn_sep, label %fn_end

fn_sep:
  %f_gt0 = icmp sgt i64 %fi, 0
  br i1 %f_gt0, label %fn_atat, label %fn_body
fn_atat:
  call void @io_write_cstr(i32 %fd, ptr @.str_atat)
  br label %fn_body

fn_body:
  %p_fk = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %p_fk, align 8
  %fv = load ptr, ptr %p_fv, align 8
  call void @val_print_fd(i32 %fd, ptr %fk)
  call void @io_write_cstr(i32 %fd, ptr @.str_colongt)
  call void @val_print_fd(i32 %fd, ptr %fv)
  %fi_n = add i64 %fi, 1
  br label %fn_loop

fn_end:
  call void @io_write_char(i32 %fd, i8 41)
  ret void

p_intv:
  %p_ilo = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ilo = load i64, ptr %p_ilo, align 8
  %p_ihi = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  %ihi = load i64, ptr %p_ihi, align 8
  %ie = icmp sgt i64 %ilo, %ihi
  br i1 %ie, label %p_intv_empty, label %p_intv_ne
p_intv_empty:
  call void @io_write_cstr(i32 %fd, ptr @.str_empty_s)
  ret void
p_intv_ne:
  call void @io_write_i64(i32 %fd, i64 %ilo)
  call void @io_write_cstr(i32 %fd, ptr @.str_dotdot)
  call void @io_write_i64(i32 %fd, i64 %ihi)
  ret void

done:
  ret void
}

define void @val_print(ptr %v) {
entry:
  call void @val_print_fd(i32 1, ptr %v)
  ret void
}

define void @state_print(ptr %mod, ptr %state) {
entry:
  %p_nv = getelementptr inbounds %State, ptr %state, i32 0, i32 1
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %p_vals = getelementptr inbounds %State, ptr %state, i32 0, i32 0
  %vals = load ptr, ptr %p_vals, align 8
  %p_vsyms = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %vsyms = load ptr, ptr %p_vsyms, align 8
  %multi = icmp sgt i64 %nv, 1
  %nlen_p = alloca i64, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %body ]
  %more = icmp slt i64 %i, %nv
  br i1 %more, label %prefix, label %done

prefix:
  br i1 %multi, label %write_and, label %body
write_and:
  call void @io_write_cstr(i32 1, ptr @.str_and_pfx)
  br label %body

body:
  %p_sym = getelementptr inbounds i32, ptr %vsyms, i64 %i
  %sym = load i32, ptr %p_sym, align 4
  %nptr = call ptr @intern_get_str(i32 %sym, ptr %nlen_p)
  %nlen = load i64, ptr %nlen_p, align 8
  call void @io_write_str(i32 1, ptr %nptr, i64 %nlen)
  call void @io_write_cstr(i32 1, ptr @.str_eq_sep)
  %p_val = getelementptr inbounds ptr, ptr %vals, i64 %i
  %val = load ptr, ptr %p_val, align 8
  call void @val_print_fd(i32 1, ptr %val)
  call void @io_write_nl(i32 1)
  %i_n = add i64 %i, 1
  br label %loop

done:
  ret void
}

; =============================================================================
; 7. Symmetry Reduction Helpers (@val_permute, @state_permute_fp, @val_perm_compose)
; =============================================================================

; Recursively applies bijection %perm_func (VAL_FUNC) to %v.
; Scalars in DOMAIN %perm_func map to %perm_func[%v]; composite values
; (VAL_SET, VAL_SEQ, VAL_RECORD, VAL_FUNC) are recursively permuted and
; re-canonicalized.
define ptr @val_permute(ptr %arena, ptr %v, ptr %perm_func) {
entry:
  %v_null = icmp eq ptr %v, null
  %p_null = icmp eq ptr %perm_func, null
  %skip = or i1 %v_null, %p_null
  br i1 %skip, label %ret_orig, label %check_empty_perm

check_empty_perm:
  %p_plen = getelementptr inbounds %Val, ptr %perm_func, i32 0, i32 3
  %plen = load i64, ptr %p_plen, align 8
  %p_empty = icmp sle i64 %plen, 0
  br i1 %p_empty, label %ret_orig, label %check_direct

check_direct:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_scalar = icmp sle i32 %tag, 3
  br i1 %is_scalar, label %try_map, label %dispatch_comp

try_map:
  %mapped = call ptr @val_func_apply(ptr %perm_func, ptr %v)
  %found = icmp ne ptr %mapped, null
  %sres = select i1 %found, ptr %mapped, ptr %v
  ret ptr %sres

dispatch_comp:
  switch i32 %tag, label %ret_orig [
    i32 4, label %perm_set
    i32 5, label %perm_seq
    i32 6, label %perm_rec
    i32 7, label %perm_func_val
  ]

perm_set:
  %p_slen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %slen = load i64, ptr %p_slen, align 8
  %se = icmp sle i64 %slen, 0
  br i1 %se, label %ret_orig, label %ps_alloc

ps_alloc:
  %sbytes = shl i64 %slen, 3
  %sbuf = call ptr @arena_alloc(ptr %arena, i64 %sbytes)
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %sdata = load ptr, ptr %p_sdata, align 8
  br label %ps_loop

ps_loop:
  %si = phi i64 [ 0, %ps_alloc ], [ %si_n, %ps_body ]
  %smore = icmp slt i64 %si, %slen
  br i1 %smore, label %ps_body, label %ps_done

ps_body:
  %p_sel = getelementptr inbounds ptr, ptr %sdata, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  %pel = call ptr @val_permute(ptr %arena, ptr %sel, ptr %perm_func)
  %p_sdst = getelementptr inbounds ptr, ptr %sbuf, i64 %si
  store ptr %pel, ptr %p_sdst, align 8
  %si_n = add i64 %si, 1
  br label %ps_loop

ps_done:
  %snew = call ptr @val_make_set(ptr %arena, ptr %sbuf, i64 %slen)
  ret ptr %snew

perm_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %qe = icmp sle i64 %qlen, 0
  br i1 %qe, label %ret_orig, label %pq_alloc

pq_alloc:
  %qbytes = shl i64 %qlen, 3
  %qbuf = call ptr @arena_alloc(ptr %arena, i64 %qbytes)
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  br label %pq_loop

pq_loop:
  %qi = phi i64 [ 0, %pq_alloc ], [ %qi_n, %pq_body ]
  %qmore = icmp slt i64 %qi, %qlen
  br i1 %qmore, label %pq_body, label %pq_done

pq_body:
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %qi
  %qel = load ptr, ptr %p_qel, align 8
  %pqel = call ptr @val_permute(ptr %arena, ptr %qel, ptr %perm_func)
  %p_qdst = getelementptr inbounds ptr, ptr %qbuf, i64 %qi
  store ptr %pqel, ptr %p_qdst, align 8
  %qi_n = add i64 %qi, 1
  br label %pq_loop

pq_done:
  %qnew = call ptr @val_make_seq(ptr %arena, ptr %qbuf, i64 %qlen)
  ret ptr %qnew

perm_rec:
  %p_rlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %re = icmp sle i64 %rlen, 0
  br i1 %re, label %ret_orig, label %pr_alloc

pr_alloc:
  %rbytes = shl i64 %rlen, 4
  %rbuf = call ptr @arena_alloc(ptr %arena, i64 %rbytes)
  %p_rdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  br label %pr_loop

pr_loop:
  %ri = phi i64 [ 0, %pr_alloc ], [ %ri_n, %pr_body ]
  %rmore = icmp slt i64 %ri, %rlen
  br i1 %rmore, label %pr_body, label %pr_done

pr_body:
  %p_rk = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 0
  %p_rv = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rk = load ptr, ptr %p_rk, align 8
  %rv = load ptr, ptr %p_rv, align 8
  %prv = call ptr @val_permute(ptr %arena, ptr %rv, ptr %perm_func)
  %p_drk = getelementptr inbounds %KVEntry, ptr %rbuf, i64 %ri, i32 0
  %p_drv = getelementptr inbounds %KVEntry, ptr %rbuf, i64 %ri, i32 1
  store ptr %rk, ptr %p_drk, align 8
  store ptr %prv, ptr %p_drv, align 8
  %ri_n = add i64 %ri, 1
  br label %pr_loop

pr_done:
  ; Record field keys are unchanged and already sorted!
  %rnew = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %rnew, i32 0, i32 0
  store i32 6, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %rnew, i32 0, i32 3
  store i64 %rlen, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %rnew, i32 0, i32 5
  store ptr %rbuf, ptr %p_rd, align 8
  ret ptr %rnew

perm_func_val:
  %p_flen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %flen = load i64, ptr %p_flen, align 8
  %fe = icmp sle i64 %flen, 0
  br i1 %fe, label %ret_orig, label %pf_alloc

pf_alloc:
  %fbytes = shl i64 %flen, 4
  %fbuf = call ptr @arena_alloc(ptr %arena, i64 %fbytes)
  %p_fdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  br label %pf_loop

pf_loop:
  %fi = phi i64 [ 0, %pf_alloc ], [ %fi_n, %pf_body ]
  %fmore = icmp slt i64 %fi, %flen
  br i1 %fmore, label %pf_body, label %pf_done

pf_body:
  %p_fk = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %p_fk, align 8
  %fv = load ptr, ptr %p_fv, align 8
  %pfk = call ptr @val_permute(ptr %arena, ptr %fk, ptr %perm_func)
  %pfv = call ptr @val_permute(ptr %arena, ptr %fv, ptr %perm_func)
  %p_dfk = getelementptr inbounds %KVEntry, ptr %fbuf, i64 %fi, i32 0
  %p_dfv = getelementptr inbounds %KVEntry, ptr %fbuf, i64 %fi, i32 1
  store ptr %pfk, ptr %p_dfk, align 8
  store ptr %pfv, ptr %p_dfv, align 8
  %fi_n = add i64 %fi, 1
  br label %pf_loop

pf_done:
  %fnew = call ptr @val_make_func(ptr %arena, ptr %fbuf, i64 %flen)
  ret ptr %fnew

ret_orig:
  ret ptr %v
}

; Computes the canonical 64-bit fingerprint of %st permuted by %perm_func,
; saving and restoring %scratch_arena->used so zero arena memory is leaked.
define i64 @state_permute_fp(ptr %scratch_arena, ptr %st, ptr %perm_func) {
entry:
  %p_used = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_used = load i64, ptr %p_used, align 8

  %p_vals = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %vals = load ptr, ptr %p_vals, align 8
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %init_h = call i64 @hash_combine(i64 9000011, i64 %nv)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %body ]
  %acc = phi i64 [ %init_h, %entry ], [ %acc2, %body ]
  %more = icmp slt i64 %i, %nv
  br i1 %more, label %body, label %done

body:
  %p_v = getelementptr inbounds ptr, ptr %vals, i64 %i
  %v = load ptr, ptr %p_v, align 8
  %pv = call ptr @val_permute(ptr %scratch_arena, ptr %v, ptr %perm_func)
  %vh = call i64 @val_hash(ptr %pv)
  %acc2 = call i64 @hash_combine(i64 %acc, i64 %vh)
  %i_n = add i64 %i, 1
  br label %loop

done:
  store i64 %saved_used, ptr %p_used, align 8
  ret i64 %acc
}

; Composes two VAL_FUNC permutations (p1 o p2)(x) = p1(p2(x)) over
; DOMAIN p1 \cup DOMAIN p2, treating elements outside a domain as identity
; and stripping fixed points (k |-> k) so every group element has a unique
; canonical support representation and fingerprint.
define ptr @val_perm_compose(ptr %arena, ptr %p1, ptr %p2) {
entry:
  %d1 = call ptr @val_func_domain(ptr %arena, ptr %p1)
  %d2 = call ptr @val_func_domain(ptr %arena, ptr %p2)
  %du = call ptr @val_set_union(ptr %arena, ptr %d1, ptr %d2)
  %len_p = alloca i64, align 8
  %keys = call ptr @val_set_to_array(ptr %arena, ptr %du, ptr %len_p)
  %n = load i64, ptr %len_p, align 8
  %is_empty = icmp sle i64 %n, 0
  br i1 %is_empty, label %ret_empty, label %alloc_buf

ret_empty:
  %ef = call ptr @val_make_func(ptr %arena, ptr null, i64 0)
  ret ptr %ef

alloc_buf:
  %bytes = shl i64 %n, 4
  %entries = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %loop

loop:
  %i = phi i64 [ 0, %alloc_buf ], [ %i_n, %step ]
  %w = phi i64 [ 0, %alloc_buf ], [ %w_n, %step ]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %finish

body:
  %p_k = getelementptr inbounds ptr, ptr %keys, i64 %i
  %k = load ptr, ptr %p_k, align 8
  %m1 = call ptr @val_func_apply(ptr %p2, ptr %k)
  %has_m1 = icmp ne ptr %m1, null
  %mid = select i1 %has_m1, ptr %m1, ptr %k
  %m2 = call ptr @val_func_apply(ptr %p1, ptr %mid)
  %has_m2 = icmp ne ptr %m2, null
  %out = select i1 %has_m2, ptr %m2, ptr %mid
  ; Strip fixed points (out == k) for unique canonical permutation support
  %is_fix = call i32 @val_eq(ptr %k, ptr %out)
  %keep = icmp eq i32 %is_fix, 0
  br i1 %keep, label %write_kv, label %step

write_kv:
  %p_ek = getelementptr inbounds %KVEntry, ptr %entries, i64 %w, i32 0
  %p_ev = getelementptr inbounds %KVEntry, ptr %entries, i64 %w, i32 1
  store ptr %k, ptr %p_ek, align 8
  store ptr %out, ptr %p_ev, align 8
  %w_inc = add i64 %w, 1
  br label %step

step:
  %w_n = phi i64 [ %w, %body ], [ %w_inc, %write_kv ]
  %i_n = add i64 %i, 1
  br label %loop

finish:
  ; Keys from val_set_union are already strictly sorted!
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 7, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %w, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %entries, ptr %p_rd, align 8
  ret ptr %res
}
