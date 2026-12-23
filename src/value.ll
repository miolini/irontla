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

; Target-independent 64-bit LLVM IR (triple & datalayout provided by runtime/sys_<target>.ll)

; === BEGIN IRON_TLA_ABI_TYPES ===
%Arena     = type { ptr, i64, i64 }                                                     ; 24B
%Buf       = type { ptr, i64, i64 }                                                     ; 24B
%FpSet     = type { ptr, i64, i64, i1 }                                                 ; 32B
%Str       = type { ptr, i64 }                                                          ; 16B
%Token     = type { i32, i32, i64, ptr, i32, i32, i32, i32 }                            ; 40B
%AstNode   = type { i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, i64 }                  ; 64B
%KVEntry   = type { ptr, ptr }                                                          ; 16B
%Val       = type { i32, i32, i64, i64, i64, ptr }                                      ; 40B
%LazyFuncObj = type { ptr, ptr, ptr, i64, ptr, i32, i32 }                                ; 48B: { ast, env, dom_vals, ndoms, mat_cache, is_inf, line }
%LazySetObj  = type { i32, i32, ptr, ptr, ptr, ptr, i64 }                                ; 48B: { subkind, flags, p0, p1, p2, p3, count }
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
declare ptr  @sys_mmap_shared(i64)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i32  @rt_strcmp(ptr, i64, ptr, i64)
declare i64  @hash_mix64(i64)
declare i64  @hash_bytes(ptr, i64)
declare i64  @hash_combine(i64, i64)
@g_str_hash_cache   = internal global [4096 x i64] zeroinitializer, align 64
@g_model_hash_cache = internal global [4096 x i64] zeroinitializer, align 64

define internal i64 @sym_hash_cached(i32 %sym, i64 %tag_seed, ptr %cache) alwaysinline {
entry:
  %u = icmp ult i32 %sym, 4096
  br i1 %u, label %hit_chk, label %compute
hit_chk:
  %idx = zext i32 %sym to i64
  %slot = getelementptr inbounds [4096 x i64], ptr %cache, i64 0, i64 %idx
  %cv = load i64, ptr %slot, align 8
  %ok = icmp ne i64 %cv, 0
  br i1 %ok, label %ret_c, label %compute_store
ret_c:
  ret i64 %cv
compute_store:
  %lp1 = alloca i64, align 8
  %p1 = call ptr @intern_get_str(i32 %sym, ptr %lp1)
  %l1 = load i64, ptr %lp1, align 8
  %hb1 = call i64 @hash_bytes(ptr %p1, i64 %l1)
  %h1 = call i64 @hash_combine(i64 %tag_seed, i64 %hb1)
  store i64 %h1, ptr %slot, align 8
  ret i64 %h1
compute:
  %lp2 = alloca i64, align 8
  %p2 = call ptr @intern_get_str(i32 %sym, ptr %lp2)
  %l2 = load i64, ptr %lp2, align 8
  %hb2 = call i64 @hash_bytes(ptr %p2, i64 %l2)
  %h2 = call i64 @hash_combine(i64 %tag_seed, i64 %hb2)
  ret i64 %h2
}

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
@.str_lazy_val = private unnamed_addr constant [7 x i8] c"<lazy>\00", align 1
@.str_comma   = private unnamed_addr constant [3 x i8] c", \00", align 1
@.str_lseq    = private unnamed_addr constant [3 x i8] c"<<\00", align 1
@.str_rseq    = private unnamed_addr constant [3 x i8] c">>\00", align 1
@.str_emptysq = private unnamed_addr constant [5 x i8] c"<<>>\00", align 1
@.str_mapsto  = private unnamed_addr constant [6 x i8] c" |-> \00", align 1
@.str_colongt = private unnamed_addr constant [5 x i8] c" :> \00", align 1
@.str_atat    = private unnamed_addr constant [5 x i8] c" @@ \00", align 1
@.str_and_pfx = private unnamed_addr constant [4 x i8] c"/\\ \00", align 1
@.str_eq_sep  = private unnamed_addr constant [4 x i8] c" = \00", align 1

; Static writable globals for zero-allocation booleans, small integers (-16..127),
; and canonical string/model scalars (sym_id < 1024).
; (Writable so @val_hash can lazily cache their 64-bit fingerprints on first use.)
@G_VAL_FALSE  = internal global %Val { i32 0, i32 0, i64 0, i64 0, i64 0, ptr null }, align 8
@G_VAL_TRUE   = internal global %Val { i32 0, i32 0, i64 0, i64 1, i64 0, ptr null }, align 8
@G_EMPTY_SET  = internal global %Val { i32 4, i32 0, i64 0, i64 0, i64 0, ptr null }, align 8
@G_EMPTY_SEQ  = internal global %Val { i32 5, i32 0, i64 0, i64 0, i64 0, ptr null }, align 8
@G_EMPTY_FUNC = internal global %Val { i32 7, i32 0, i64 0, i64 0, i64 0, ptr null }, align 8
@G_SMALL_INTS = internal global [144 x %Val] zeroinitializer, align 8
@G_STR_VALS   = internal global [1024 x %Val] zeroinitializer, align 8
@G_MODEL_VALS = internal global [1024 x %Val] zeroinitializer, align 8
; Lock-free MAP_SHARED hash-consing pool for immutable canonical VAL_RECORDs:
;   [0..7]            : atomic i64 bump offset (init 1048640)
;   [64..1048639]     : ptr[131072] direct-mapped hash table
;   [1048640..128MB)  : immutable %Val + %KVEntry[] pool
@G_REC_POOL   = internal global ptr null, align 8
@g_val_cmp_err = internal global i32 0, align 4

define i32 @val_take_cmp_err() {
entry:
  %v = load i32, ptr @g_val_cmp_err, align 4
  store i32 0, ptr @g_val_cmp_err, align 4
  ret i32 %v
}

define void @val_clear_cmp_err() {
entry:
  store i32 0, ptr @g_val_cmp_err, align 4
  ret void
}

define internal i32 @val_rank_of(ptr %v) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_ls = icmp eq i32 %tag, 10
  br i1 %is_ls, label %ret_inf, label %chk_iv_t
chk_iv_t:
  %is_iv = icmp eq i32 %tag, 8
  br i1 %is_iv, label %chk_inf, label %norm
chk_inf:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %inf_b = and i32 %fl, 8
  %is_inf = icmp ne i32 %inf_b, 0
  br i1 %is_inf, label %ret_inf, label %norm
ret_inf:
  ret i32 6
norm:
  %r = call i32 @val_tag_rank(i32 %tag)
  ret i32 %r
}

; =============================================================================
; Internal Helper: Canonical Equivalence-Class Rank for %Val.tag
;   VAL_BOOL(0)->0, VAL_INT(1)->1, VAL_STR(2)->2, VAL_MODEL(3)->3,
;   VAL_SET(4)|VAL_INTERVAL(8)->4,
;   VAL_SEQ(5)|VAL_RECORD(6)|VAL_FUNC(7)|VAL_LAZY_FUNC(9)->5,
;   VAL_LAZY_SET(10)->6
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
    i32 9, label %r5
    i32 10, label %r6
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
r6:
  ret i32 6
other:
  ret i32 %tag
}

define internal i1 @val_elem_has_lazy_or_inf(ptr %v) alwaysinline {
entry:
  %isn = icmp eq ptr %v, null
  br i1 %isn, label %ret_f, label %chk
chk:
  %t = load i32, ptr %v, align 4
  %is_9 = icmp eq i32 %t, 9
  %is_10 = icmp eq i32 %t, 10
  %is_lazy_t = or i1 %is_9, %is_10
  br i1 %is_lazy_t, label %ret_t, label %chk_fl
chk_fl:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %b = and i32 %fl, 24
  %has = icmp ne i32 %b, 0
  ret i1 %has
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

define internal i32 @val_scan_arr_lazy(ptr %arr, i64 %len) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %ret_0, label %body
body:
  %slot = getelementptr inbounds ptr, ptr %arr, i64 %i
  %el = load ptr, ptr %slot, align 8
  %h = call i1 @val_elem_has_lazy_or_inf(ptr %el)
  br i1 %h, label %ret_16, label %next
next:
  %ni = add i64 %i, 1
  br label %loop
ret_16:
  ret i32 16
ret_0:
  ret i32 0
}

define internal i32 @val_scan_kv_lazy(ptr %entries, i64 %len) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %ret_0, label %body
body:
  %pk = getelementptr inbounds %KVEntry, ptr %entries, i64 %i, i32 0
  %pv = getelementptr inbounds %KVEntry, ptr %entries, i64 %i, i32 1
  %k = load ptr, ptr %pk, align 8
  %v = load ptr, ptr %pv, align 8
  %hk = call i1 @val_elem_has_lazy_or_inf(ptr %k)
  %hv = call i1 @val_elem_has_lazy_or_inf(ptr %v)
  %h = or i1 %hk, %hv
  br i1 %h, label %ret_16, label %next
next:
  %ni = add i64 %i, 1
  br label %loop
ret_16:
  ret i32 16
ret_0:
  ret i32 0
}

define ptr @val_make_lazy_func(ptr %arena, ptr %ast, ptr %env, ptr %dom_vals, i64 %ndoms, i32 %is_inf, i32 %line) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %obj = call ptr @arena_alloc(ptr %arena, i64 48)
  %o0 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 0
  %o1 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 1
  %o2 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 2
  %o3 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 3
  %o4 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 4
  %o5 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 5
  %o6 = getelementptr inbounds %LazyFuncObj, ptr %obj, i32 0, i32 6
  store ptr %ast, ptr %o0, align 8
  store ptr %env, ptr %o1, align 8
  store ptr %dom_vals, ptr %o2, align 8
  store i64 %ndoms, ptr %o3, align 8
  store ptr null, ptr %o4, align 8
  store i32 %is_inf, ptr %o5, align 4
  store i32 %line, ptr %o6, align 4
  %p_t = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %p_f = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %p_d = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %inf_bit = icmp ne i32 %is_inf, 0
  %fl = select i1 %inf_bit, i32 24, i32 16
  store i32 9, ptr %p_t, align 4
  store i32 %fl, ptr %p_f, align 4
  store ptr %obj, ptr %p_d, align 8
  ret ptr %v
}

define ptr @val_make_lazy_set(ptr %arena, i32 %subkind, ptr %p0, ptr %p1, ptr %p2, ptr %p3, i64 %count) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %obj = call ptr @arena_alloc(ptr %arena, i64 48)
  %o0 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 0
  %o1 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 1
  %o2 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 2
  %o3 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 3
  %o4 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 4
  %o5 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 5
  %o6 = getelementptr inbounds %LazySetObj, ptr %obj, i32 0, i32 6
  store i32 %subkind, ptr %o0, align 4
  store i32 0, ptr %o1, align 4
  store ptr %p0, ptr %o2, align 8
  store ptr %p1, ptr %o3, align 8
  store ptr %p2, ptr %o4, align 8
  store ptr %p3, ptr %o5, align 8
  store i64 %count, ptr %o6, align 8
  %p_t = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %p_f = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %p_d = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store i32 10, ptr %p_t, align 4
  store i32 24, ptr %p_f, align 4
  store ptr %obj, ptr %p_d, align 8
  ret ptr %v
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
  %nz = icmp ne i64 %b, 0
  %res = select i1 %nz, ptr @G_VAL_TRUE, ptr @G_VAL_FALSE
  ret ptr %res
}

define ptr @val_make_int(ptr %arena, i64 %n) {
entry:
  %ge_lo = icmp sge i64 %n, -16
  %le_hi = icmp sle i64 %n, 127
  %in_small = and i1 %ge_lo, %le_hi
  br i1 %in_small, label %small_hit, label %alloc_heap

small_hit:
  %idx = add i64 %n, 16
  %slot = getelementptr inbounds [144 x %Val], ptr @G_SMALL_INTS, i64 0, i64 %idx
  %p_stag = getelementptr inbounds %Val, ptr %slot, i32 0, i32 0
  %stag = load i32, ptr %p_stag, align 4
  %inited = icmp eq i32 %stag, 1
  br i1 %inited, label %ret_small, label %init_small

init_small:
  store i32 1, ptr %p_stag, align 4
  %p_sa = getelementptr inbounds %Val, ptr %slot, i32 0, i32 3
  store i64 %n, ptr %p_sa, align 8
  br label %ret_small

ret_small:
  ret ptr %slot

alloc_heap:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_heap
init_heap:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 1, ptr %p_tag, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %n, ptr %p_a, align 8
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_str(ptr %arena, i32 %sym_id) {
entry:
  %ge0 = icmp sge i32 %sym_id, 0
  %lt = icmp slt i32 %sym_id, 1024
  %in_pool = and i1 %ge0, %lt
  br i1 %in_pool, label %pool_hit, label %alloc_heap

pool_hit:
  %idx = zext i32 %sym_id to i64
  %slot = getelementptr inbounds [1024 x %Val], ptr @G_STR_VALS, i64 0, i64 %idx
  %p_stag = getelementptr inbounds %Val, ptr %slot, i32 0, i32 0
  %stag = load i32, ptr %p_stag, align 4
  %inited = icmp eq i32 %stag, 2
  br i1 %inited, label %ret_pool, label %init_pool

init_pool:
  store i32 2, ptr %p_stag, align 4
  %p_sa = getelementptr inbounds %Val, ptr %slot, i32 0, i32 3
  store i64 %idx, ptr %p_sa, align 8
  br label %ret_pool

ret_pool:
  ret ptr %slot

alloc_heap:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_heap
init_heap:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 2, ptr %p_tag, align 4
  %s64 = zext i32 %sym_id to i64
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %s64, ptr %p_a, align 8
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_model(ptr %arena, i32 %sym_id) {
entry:
  %ge0 = icmp sge i32 %sym_id, 0
  %lt = icmp slt i32 %sym_id, 1024
  %in_pool = and i1 %ge0, %lt
  br i1 %in_pool, label %pool_hit, label %alloc_heap

pool_hit:
  %idx = zext i32 %sym_id to i64
  %slot = getelementptr inbounds [1024 x %Val], ptr @G_MODEL_VALS, i64 0, i64 %idx
  %p_stag = getelementptr inbounds %Val, ptr %slot, i32 0, i32 0
  %stag = load i32, ptr %p_stag, align 4
  %inited = icmp eq i32 %stag, 3
  br i1 %inited, label %ret_pool, label %init_pool

init_pool:
  store i32 3, ptr %p_stag, align 4
  %p_sa = getelementptr inbounds %Val, ptr %slot, i32 0, i32 3
  store i64 %idx, ptr %p_sa, align 8
  br label %ret_pool

ret_pool:
  ret ptr %slot

alloc_heap:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_heap
init_heap:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 3, ptr %p_tag, align 4
  %s64 = zext i32 %sym_id to i64
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %s64, ptr %p_a, align 8
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_interval(ptr %arena, i64 %lo, i64 %hi) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %ok
ok:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 8, ptr %p_tag, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %lo, ptr %p_a, align 8
  %p_b = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  store i64 %hi, ptr %p_b, align 8
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_infinite_interval(ptr %arena, i64 %lo, i64 %hi) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %ok
ok:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 8, ptr %p_tag, align 4
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  store i32 8, ptr %p_fl, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %lo, ptr %p_a, align 8
  %p_b = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  store i64 %hi, ptr %p_b, align 8
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_set(ptr %arena, ptr %elems, i64 %len) {
entry:
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %ret_empty, label %alloc_v
ret_empty:
  ret ptr @G_EMPTY_SET
alloc_v:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_v
init_v:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  br label %copy_and_sort

copy_and_sort:
  %bytes = shl i64 %len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %buf_null = icmp eq ptr %buf, null
  br i1 %buf_null, label %oom, label %sort_it
sort_it:
  call ptr @rt_memcpy(ptr %buf, ptr %elems, i64 %bytes)
  call void @sort_vals(ptr %buf, i64 %len)
  br label %dedup_loop

dedup_loop:
  %i = phi i64 [ 1, %sort_it ], [ %i_next, %dedup_step ]
  %w = phi i64 [ 1, %sort_it ], [ %w_next, %dedup_step ]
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
  %set_lfl = call i32 @val_scan_arr_lazy(ptr %buf, i64 %w)
  %p_sfl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  store i32 %set_lfl, ptr %p_sfl, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %w, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  %cmp_err = load i32, ptr @g_val_cmp_err, align 4
  %has_cerr = icmp ne i32 %cmp_err, 0
  br i1 %has_cerr, label %oom, label %done

done:
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_set_unnorm(ptr %arena, ptr %elems, i64 %len) {
entry:
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %ret_empty, label %alloc_v
ret_empty:
  ret ptr @G_EMPTY_SET
alloc_v:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_v
init_v:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  %bytes = shl i64 %len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %buf_null = icmp eq ptr %buf, null
  br i1 %buf_null, label %oom, label %store_unnorm
store_unnorm:
  call ptr @rt_memcpy(ptr %buf, ptr %elems, i64 %bytes)
  %set_lfl = call i32 @val_scan_arr_lazy(ptr %buf, i64 %len)
  %set_fl = or i32 %set_lfl, 32
  %p_sfl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  store i32 %set_fl, ptr %p_sfl, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %len, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  ret ptr %v
oom:
  ret ptr null
}

define ptr @val_make_seq(ptr %arena, ptr %elems, i64 %len) {
entry:
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %ret_empty, label %alloc_v
ret_empty:
  ret ptr @G_EMPTY_SEQ
alloc_v:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_v
init_v:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 5, ptr %p_tag, align 4
  br label %do_copy

do_copy:
  %bytes = shl i64 %len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %buf_null = icmp eq ptr %buf, null
  br i1 %buf_null, label %oom, label %copy_it
copy_it:
  call ptr @rt_memcpy(ptr %buf, ptr %elems, i64 %bytes)
  %seq_lfl = call i32 @val_scan_arr_lazy(ptr %buf, i64 %len)
  %p_qfl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  store i32 %seq_lfl, ptr %p_qfl, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %len, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  %cmp_err = load i32, ptr @g_val_cmp_err, align 4
  %has_cerr = icmp ne i32 %cmp_err, 0
  br i1 %has_cerr, label %oom, label %done

done:
  ret ptr %v
oom:
  ret ptr null
}

define internal ptr @val_make_kv_common(ptr %arena, i32 %tag, ptr %entries, i64 %len) {
entry:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %v_null = icmp eq ptr %v, null
  br i1 %v_null, label %oom, label %init_v
init_v:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 %tag, ptr %p_tag, align 4
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %done, label %do_copy

do_copy:
  %bytes = shl i64 %len, 4
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %buf_null = icmp eq ptr %buf, null
  br i1 %buf_null, label %oom, label %copy_it
copy_it:
  call ptr @rt_memcpy(ptr %buf, ptr %entries, i64 %bytes)
  call void @sort_kv(ptr %buf, i64 %len)
  %kv_lfl = call i32 @val_scan_kv_lazy(ptr %buf, i64 %len)
  %p_kvfl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  store i32 %kv_lfl, ptr %p_kvfl, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %len, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  %cmp_err = load i32, ptr @g_val_cmp_err, align 4
  %has_cerr = icmp ne i32 %cmp_err, 0
  br i1 %has_cerr, label %oom, label %done

done:
  ret ptr %v
oom:
  ret ptr null
}

; Ensure the MAP_SHARED record hash-consing pool AND all static scalar pools
; (@G_SMALL_INTS, @G_STR_VALS, @G_MODEL_VALS) are fully initialized before fork().
define ptr @rec_pool_ensure() {
entry:
  %pool0 = load ptr, ptr @G_REC_POOL, align 8
  %need_init = icmp eq ptr %pool0, null
  br i1 %need_init, label %preinit_ints, label %ret_ok

preinit_ints:
  %ii = phi i64 [ -16, %entry ], [ %ii_n, %preinit_ints ]
  %iv = call ptr @val_make_int(ptr null, i64 %ii)
  %ih = call i64 @val_hash(ptr %iv)
  %ii_n = add i64 %ii, 1
  %ii_more = icmp sle i64 %ii_n, 127
  br i1 %ii_more, label %preinit_ints, label %preinit_syms

preinit_syms:
  %si = phi i32 [ 0, %preinit_ints ], [ %si_n, %preinit_syms ]
  %sv = call ptr @val_make_str(ptr null, i32 %si)
  %sh = call i64 @val_hash(ptr %sv)
  %mv = call ptr @val_make_model(ptr null, i32 %si)
  %mh = call i64 @val_hash(ptr %mv)
  %si_n = add i32 %si, 1
  %si_more = icmp slt i32 %si_n, 1024
  br i1 %si_more, label %preinit_syms, label %do_init

do_init:
  %new_pool = call ptr @sys_mmap_shared(i64 134217728)
  %is_null = icmp eq ptr %new_pool, null
  br i1 %is_null, label %ret_null, label %store_it

store_it:
  store i64 1048640, ptr %new_pool, align 8
  store ptr %new_pool, ptr @G_REC_POOL, align 8
  ret ptr %new_pool

ret_ok:
  ret ptr %pool0

ret_null:
  ret ptr null
}

define ptr @val_make_record(ptr %arena, ptr %entries, i64 %len) {
entry:
  %ge1 = icmp sge i64 %len, 1
  %le8 = icmp sle i64 %len, 8
  %try_hc = and i1 %ge1, %le8
  br i1 %try_hc, label %hc_check_init, label %fallback

hc_check_init:
  %sbuf = alloca [8 x %KVEntry], align 8
  br label %hc_check_loop

hc_check_loop:
  %ci = phi i64 [ 0, %hc_check_init ], [ %ci_n, %hc_store_canon ]
  %has_m = phi i32 [ 0, %hc_check_init ], [ %has_m_n, %hc_store_canon ]
  %cmore = icmp slt i64 %ci, %len
  br i1 %cmore, label %hc_check_body, label %hc_sort

hc_check_body:
  %p_ek = getelementptr inbounds %KVEntry, ptr %entries, i64 %ci, i32 0
  %p_ev = getelementptr inbounds %KVEntry, ptr %entries, i64 %ci, i32 1
  %ek = load ptr, ptr %p_ek, align 8
  %ev = load ptr, ptr %p_ev, align 8
  %ek_n = icmp eq ptr %ek, null
  %ev_n = icmp eq ptr %ev, null
  %any_n = or i1 %ek_n, %ev_n
  br i1 %any_n, label %fallback, label %hc_check_key

hc_check_key:
  %p_kt = getelementptr inbounds %Val, ptr %ek, i32 0, i32 0
  %kt = load i32, ptr %p_kt, align 4
  %k_is_str = icmp eq i32 %kt, 2
  br i1 %k_is_str, label %hc_check_ksym, label %fallback

hc_check_ksym:
  %p_ka = getelementptr inbounds %Val, ptr %ek, i32 0, i32 3
  %ka = load i64, ptr %p_ka, align 8
  %ka_ok = icmp ult i64 %ka, 1024
  br i1 %ka_ok, label %hc_canon_key, label %fallback

hc_canon_key:
  %ka32 = trunc i64 %ka to i32
  %ck = call ptr @val_make_str(ptr %arena, i32 %ka32)
  %p_vt = getelementptr inbounds %Val, ptr %ev, i32 0, i32 0
  %vt = load i32, ptr %p_vt, align 4
  %p_va = getelementptr inbounds %Val, ptr %ev, i32 0, i32 3
  %va = load i64, ptr %p_va, align 8
  switch i32 %vt, label %fallback [
    i32 0, label %hc_v_bool
    i32 1, label %hc_v_int
    i32 2, label %hc_v_str
    i32 3, label %hc_v_model
    i32 6, label %hc_v_rec
  ]

hc_v_bool:
  %cv_b = call ptr @val_make_bool(ptr %arena, i64 %va)
  br label %hc_store_canon

hc_v_int:
  %i_ge = icmp sge i64 %va, -16
  %i_le = icmp sle i64 %va, 127
  %i_ok = and i1 %i_ge, %i_le
  br i1 %i_ok, label %hc_v_int_ok, label %fallback
hc_v_int_ok:
  %cv_i = call ptr @val_make_int(ptr %arena, i64 %va)
  br label %hc_store_canon

hc_v_str:
  %sv_ok = icmp ult i64 %va, 1024
  br i1 %sv_ok, label %hc_v_str_ok, label %fallback
hc_v_str_ok:
  %sv32 = trunc i64 %va to i32
  %cv_s = call ptr @val_make_str(ptr %arena, i32 %sv32)
  br label %hc_store_canon

hc_v_model:
  %mv_ok = icmp ult i64 %va, 1024
  br i1 %mv_ok, label %hc_v_model_ok, label %fallback
hc_v_model_ok:
  %mv32 = trunc i64 %va to i32
  %cv_m = call ptr @val_make_model(ptr %arena, i32 %mv32)
  br label %hc_store_canon

hc_v_rec:
  %rp_chk = load ptr, ptr @G_REC_POOL, align 8
  %rp_nn = icmp ne ptr %rp_chk, null
  br i1 %rp_nn, label %hc_v_rec_rng, label %fallback
hc_v_rec_rng:
  %ev_i = ptrtoint ptr %ev to i64
  %rp_bi = ptrtoint ptr %rp_chk to i64
  %rp_ei = add i64 %rp_bi, 134217728
  %ev_ge = icmp uge i64 %ev_i, %rp_bi
  %ev_lt = icmp ult i64 %ev_i, %rp_ei
  %ev_in = and i1 %ev_ge, %ev_lt
  br i1 %ev_in, label %hc_v_rec_ok, label %fallback
hc_v_rec_ok:
  %p_rfl = getelementptr inbounds %Val, ptr %ev, i32 0, i32 1
  %rfl = load i32, ptr %p_rfl, align 4
  %rm_bit = and i32 %rfl, 4
  br label %hc_store_canon

hc_store_canon:
  %cv = phi ptr [ %cv_b, %hc_v_bool ], [ %cv_i, %hc_v_int_ok ], [ %cv_s, %hc_v_str_ok ], [ %cv_m, %hc_v_model_ok ], [ %ev, %hc_v_rec_ok ]
  %m_bit = phi i32 [ 0, %hc_v_bool ], [ 0, %hc_v_int_ok ], [ 0, %hc_v_str_ok ], [ 4, %hc_v_model_ok ], [ %rm_bit, %hc_v_rec_ok ]
  %has_m_n = or i32 %has_m, %m_bit
  %p_sk = getelementptr inbounds [8 x %KVEntry], ptr %sbuf, i64 0, i64 %ci, i32 0
  %p_sv = getelementptr inbounds [8 x %KVEntry], ptr %sbuf, i64 0, i64 %ci, i32 1
  store ptr %ck, ptr %p_sk, align 8
  store ptr %cv, ptr %p_sv, align 8
  %ci_n = add i64 %ci, 1
  br label %hc_check_loop

hc_sort:
  call void @sort_kv(ptr %sbuf, i64 %len)
  br label %hc_hash_loop

hc_hash_loop:
  %hi = phi i64 [ 0, %hc_sort ], [ %hi_n, %hc_hash_body ]
  %hsum = phi i64 [ 0, %hc_sort ], [ %hsum2, %hc_hash_body ]
  %hmore = icmp slt i64 %hi, %len
  br i1 %hmore, label %hc_hash_body, label %hc_hash_fin

hc_hash_body:
  %p_hk = getelementptr inbounds [8 x %KVEntry], ptr %sbuf, i64 0, i64 %hi, i32 0
  %p_hv = getelementptr inbounds [8 x %KVEntry], ptr %sbuf, i64 0, i64 %hi, i32 1
  %hk_p = load ptr, ptr %p_hk, align 8
  %hv_p = load ptr, ptr %p_hv, align 8
  %hk = call i64 @val_hash(ptr %hk_p)
  %hv = call i64 @val_hash(ptr %hv_p)
  %pair = call i64 @hash_combine(i64 %hk, i64 %hv)
  %ph = call i64 @hash_mix64(i64 %pair)
  %hsum2 = add i64 %hsum, %ph
  %hi_n = add i64 %hi, 1
  br label %hc_hash_loop

hc_hash_fin:
  %hf1 = call i64 @hash_combine(i64 %len, i64 %hsum)
  %rec_h = call i64 @hash_combine(i64 6000011, i64 %hf1)
  ; Ensure shared hash-consing pool is initialized
  %pool = call ptr @rec_pool_ensure()
  %p_null = icmp eq ptr %pool, null
  br i1 %p_null, label %fallback, label %hc_probe

hc_probe:
  %tbl = getelementptr inbounds i8, ptr %pool, i64 64
  %slot_idx = and i64 %rec_h, 131071
  %p_slot = getelementptr inbounds ptr, ptr %tbl, i64 %slot_idx
  %cand = load atomic ptr, ptr %p_slot acquire, align 8
  %has_cand = icmp ne ptr %cand, null
  br i1 %has_cand, label %hc_verify, label %hc_insert

hc_verify:
  %p_ch = getelementptr inbounds %Val, ptr %cand, i32 0, i32 2
  %ch = load i64, ptr %p_ch, align 8
  %h_eq = icmp eq i64 %ch, %rec_h
  %p_cl = getelementptr inbounds %Val, ptr %cand, i32 0, i32 3
  %cl = load i64, ptr %p_cl, align 8
  %l_eq = icmp eq i64 %cl, %len
  %hl_eq = and i1 %h_eq, %l_eq
  br i1 %hl_eq, label %hc_cmp_init, label %hc_insert

hc_cmp_init:
  %p_cd = getelementptr inbounds %Val, ptr %cand, i32 0, i32 5
  %cd = load ptr, ptr %p_cd, align 8
  br label %hc_cmp_loop

hc_cmp_loop:
  %vi = phi i64 [ 0, %hc_cmp_init ], [ %vi_n, %hc_cmp_next ]
  %vmore = icmp slt i64 %vi, %len
  br i1 %vmore, label %hc_cmp_body, label %hc_hit

hc_cmp_body:
  %p_ck1 = getelementptr inbounds %KVEntry, ptr %cd, i64 %vi, i32 0
  %p_cv1 = getelementptr inbounds %KVEntry, ptr %cd, i64 %vi, i32 1
  %ck1 = load ptr, ptr %p_ck1, align 8
  %cv1 = load ptr, ptr %p_cv1, align 8
  %p_ck2 = getelementptr inbounds [8 x %KVEntry], ptr %sbuf, i64 0, i64 %vi, i32 0
  %p_cv2 = getelementptr inbounds [8 x %KVEntry], ptr %sbuf, i64 0, i64 %vi, i32 1
  %ck2 = load ptr, ptr %p_ck2, align 8
  %cv2 = load ptr, ptr %p_cv2, align 8
  %keq = icmp eq ptr %ck1, %ck2
  %veq = icmp eq ptr %cv1, %cv2
  %kveq = and i1 %keq, %veq
  br i1 %kveq, label %hc_cmp_next, label %hc_insert

hc_cmp_next:
  %vi_n = add i64 %vi, 1
  br label %hc_cmp_loop

hc_hit:
  ret ptr %cand

hc_insert:
  %kv_bytes = shl i64 %len, 4
  %tot_sz = add i64 %kv_bytes, 40
  %off = atomicrmw add ptr %pool, i64 %tot_sz acq_rel, align 8
  %end_off = add i64 %off, %tot_sz
  %fits = icmp sle i64 %end_off, 134217728
  br i1 %fits, label %hc_alloc_ok, label %fallback

hc_alloc_ok:
  %new_rec = getelementptr inbounds i8, ptr %pool, i64 %off
  %new_kv = getelementptr inbounds i8, ptr %new_rec, i64 40
  call ptr @rt_memcpy(ptr %new_kv, ptr %sbuf, i64 %kv_bytes)
  %p_nt = getelementptr inbounds %Val, ptr %new_rec, i32 0, i32 0
  store i32 6, ptr %p_nt, align 4
  %nfl = or i32 3, %has_m
  %p_nfl = getelementptr inbounds %Val, ptr %new_rec, i32 0, i32 1
  store i32 %nfl, ptr %p_nfl, align 4
  %p_nh = getelementptr inbounds %Val, ptr %new_rec, i32 0, i32 2
  store i64 %rec_h, ptr %p_nh, align 8
  %p_nl = getelementptr inbounds %Val, ptr %new_rec, i32 0, i32 3
  store i64 %len, ptr %p_nl, align 8
  %p_nb = getelementptr inbounds %Val, ptr %new_rec, i32 0, i32 4
  store i64 %hsum, ptr %p_nb, align 8
  %p_nd = getelementptr inbounds %Val, ptr %new_rec, i32 0, i32 5
  store ptr %new_kv, ptr %p_nd, align 8
  store atomic ptr %new_rec, ptr %p_slot release, align 8
  ret ptr %new_rec

fallback:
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
  %ra = call i32 @val_rank_of(ptr %a)
  %rb = call i32 @val_rank_of(ptr %b)
  %rank_eq = icmp eq i32 %ra, %rb
  br i1 %rank_eq, label %same_rank, label %diff_rank

diff_rank:
  %ra_m = icmp eq i32 %ra, 3
  %rb_m = icmp eq i32 %rb, 3
  %any_m = or i1 %ra_m, %rb_m
  br i1 %any_m, label %diff_rank_ret, label %diff_rank_err

diff_rank_err:
  store i32 1, ptr @g_val_cmp_err, align 4
  br label %diff_rank_ret

diff_rank_ret:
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
    i32 6, label %cmp_inf_set
  ]

cmp_inf_set:
  %inf_same_t = icmp eq i32 %ta, %tb
  br i1 %inf_same_t, label %cmp_inf_chk_ls, label %cmp_inf_diff

cmp_inf_diff:
  store i32 1, ptr @g_val_cmp_err, align 4
  ret i32 -1

cmp_inf_chk_ls:
  %inf_is_ls = icmp eq i32 %ta, 10
  br i1 %inf_is_ls, label %cmp_lazy_set, label %cmp_inf_iv

cmp_lazy_set:
  %p_oa = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %p_ob = getelementptr inbounds %Val, ptr %b, i32 0, i32 5
  %oa = load ptr, ptr %p_oa, align 8
  %ob = load ptr, ptr %p_ob, align 8
  %ska = load i32, ptr %oa, align 4
  %skb = load i32, ptr %ob, align 4
  %sk_eq = icmp eq i32 %ska, %skb
  br i1 %sk_eq, label %cls_sw, label %cmp_inf_diff

cls_sw:
  switch i32 %ska, label %cmp_inf_diff [
    i32 2,  label %cls_cross
    i32 3,  label %cls_recset
    i32 4,  label %cls_pair
    i32 5,  label %cls_single
    i32 10, label %cls_single
  ]

cls_single:
  %cs_pa = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 2
  %cs_pb = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 2
  %cs_a = load ptr, ptr %cs_pa, align 8
  %cs_b = load ptr, ptr %cs_pb, align 8
  %cs_r = call i32 @val_cmp(ptr %cs_a, ptr %cs_b)
  ret i32 %cs_r

cls_pair:
  %cp_p0a = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 2
  %cp_p0b = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 2
  %cp_a0 = load ptr, ptr %cp_p0a, align 8
  %cp_b0 = load ptr, ptr %cp_p0b, align 8
  %cp_r0 = call i32 @val_cmp(ptr %cp_a0, ptr %cp_b0)
  %cp_eq0 = icmp eq i32 %cp_r0, 0
  %cp_ce0 = load i32, ptr @g_val_cmp_err, align 4
  %cp_ok0 = icmp eq i32 %cp_ce0, 0
  %cp_go1 = and i1 %cp_eq0, %cp_ok0
  br i1 %cp_go1, label %cls_pair1, label %cls_ret_r0

cls_ret_r0:
  ret i32 %cp_r0

cls_pair1:
  %cp_p1a = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 3
  %cp_p1b = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 3
  %cp_a1 = load ptr, ptr %cp_p1a, align 8
  %cp_b1 = load ptr, ptr %cp_p1b, align 8
  %cp_r1 = call i32 @val_cmp(ptr %cp_a1, ptr %cp_b1)
  ret i32 %cp_r1

cls_cross:
  %cc_ca_p = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 6
  %cc_cb_p = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 6
  %cc_ca = load i64, ptr %cc_ca_p, align 8
  %cc_cb = load i64, ptr %cc_cb_p, align 8
  %cc_ceq = icmp eq i64 %cc_ca, %cc_cb
  br i1 %cc_ceq, label %cls_cross_loop_init, label %cls_cross_cne

cls_cross_cne:
  %cc_clt = icmp slt i64 %cc_ca, %cc_cb
  %cc_cr = select i1 %cc_clt, i32 -1, i32 1
  ret i32 %cc_cr

cls_cross_loop_init:
  %cc_pa_p = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 2
  %cc_pb_p = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 2
  %cc_pa = load ptr, ptr %cc_pa_p, align 8
  %cc_pb = load ptr, ptr %cc_pb_p, align 8
  br label %cls_cross_loop

cls_cross_loop:
  %cci = phi i64 [ 0, %cls_cross_loop_init ], [ %ccni, %cls_cross_next ]
  %ccdone = icmp sge i64 %cci, %cc_ca
  br i1 %ccdone, label %ret_eq, label %cls_cross_body

cls_cross_body:
  %ccsa = getelementptr inbounds ptr, ptr %cc_pa, i64 %cci
  %ccsb = getelementptr inbounds ptr, ptr %cc_pb, i64 %cci
  %cca = load ptr, ptr %ccsa, align 8
  %ccb = load ptr, ptr %ccsb, align 8
  %ccr = call i32 @val_cmp(ptr %cca, ptr %ccb)
  %cceq = icmp eq i32 %ccr, 0
  %ccce = load i32, ptr @g_val_cmp_err, align 4
  %ccok = icmp eq i32 %ccce, 0
  %ccgo = and i1 %cceq, %ccok
  br i1 %ccgo, label %cls_cross_next, label %cls_cross_ret

cls_cross_ret:
  ret i32 %ccr

cls_cross_next:
  %ccni = add i64 %cci, 1
  br label %cls_cross_loop

cls_recset:
  %cr_ca_p = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 6
  %cr_cb_p = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 6
  %cr_ca = load i64, ptr %cr_ca_p, align 8
  %cr_cb = load i64, ptr %cr_cb_p, align 8
  %cr_ceq = icmp eq i64 %cr_ca, %cr_cb
  br i1 %cr_ceq, label %cls_recset_init, label %cls_recset_cne

cls_recset_cne:
  %cr_clt = icmp slt i64 %cr_ca, %cr_cb
  %cr_cr = select i1 %cr_clt, i32 -1, i32 1
  ret i32 %cr_cr

cls_recset_init:
  %cr_ksa_p = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 2
  %cr_ksb_p = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 2
  %cr_psa_p = getelementptr inbounds %LazySetObj, ptr %oa, i32 0, i32 3
  %cr_psb_p = getelementptr inbounds %LazySetObj, ptr %ob, i32 0, i32 3
  %cr_ksa = load ptr, ptr %cr_ksa_p, align 8
  %cr_ksb = load ptr, ptr %cr_ksb_p, align 8
  %cr_psa = load ptr, ptr %cr_psa_p, align 8
  %cr_psb = load ptr, ptr %cr_psb_p, align 8
  br label %cls_recset_loop

cls_recset_loop:
  %cri = phi i64 [ 0, %cls_recset_init ], [ %crni, %cls_recset_next ]
  %crdone = icmp sge i64 %cri, %cr_ca
  br i1 %crdone, label %ret_eq, label %cls_recset_body

cls_recset_body:
  %crka_p = getelementptr inbounds i32, ptr %cr_ksa, i64 %cri
  %crkb_p = getelementptr inbounds i32, ptr %cr_ksb, i64 %cri
  %crka = load i32, ptr %crka_p, align 4
  %crkb = load i32, ptr %crkb_p, align 4
  %crk_eq = icmp eq i32 %crka, %crkb
  br i1 %crk_eq, label %cls_recset_val, label %cls_recset_kne

cls_recset_kne:
  %crk_lt = icmp slt i32 %crka, %crkb
  %crk_r = select i1 %crk_lt, i32 -1, i32 1
  ret i32 %crk_r

cls_recset_val:
  %crpa_p = getelementptr inbounds ptr, ptr %cr_psa, i64 %cri
  %crpb_p = getelementptr inbounds ptr, ptr %cr_psb, i64 %cri
  %crpa = load ptr, ptr %crpa_p, align 8
  %crpb = load ptr, ptr %crpb_p, align 8
  %crr = call i32 @val_cmp(ptr %crpa, ptr %crpb)
  %creq = icmp eq i32 %crr, 0
  %crce = load i32, ptr @g_val_cmp_err, align 4
  %crok = icmp eq i32 %crce, 0
  %crgo = and i1 %creq, %crok
  br i1 %crgo, label %cls_recset_next, label %cls_recset_ret

cls_recset_ret:
  ret i32 %crr

cls_recset_next:
  %crni = add i64 %cri, 1
  br label %cls_recset_loop

cmp_inf_iv:
  %p_iloa = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %iloa = load i64, ptr %p_iloa, align 8
  %p_ilob = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %ilob = load i64, ptr %p_ilob, align 8
  %ilo_eq = icmp eq i64 %iloa, %ilob
  br i1 %ilo_eq, label %cmp_inf_hi, label %cmp_inf_lo_ne
cmp_inf_lo_ne:
  %ilo_lt = icmp slt i64 %iloa, %ilob
  %ilo_res = select i1 %ilo_lt, i32 -1, i32 1
  ret i32 %ilo_res
cmp_inf_hi:
  %p_ihia = getelementptr inbounds %Val, ptr %a, i32 0, i32 4
  %ihia = load i64, ptr %p_ihia, align 8
  %p_ihib = getelementptr inbounds %Val, ptr %b, i32 0, i32 4
  %ihib = load i64, ptr %p_ihib, align 8
  %ihi_eq = icmp eq i64 %ihia, %ihib
  br i1 %ihi_eq, label %ret_eq, label %cmp_inf_hi_ne
cmp_inf_hi_ne:
  %ihi_lt = icmp slt i64 %ihia, %ihib
  %ihi_res = select i1 %ihi_lt, i32 -1, i32 1
  ret i32 %ihi_res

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

; Compare any pair of {VAL_SEQ (5), VAL_RECORD (6), VAL_FUNC (7), VAL_LAZY_FUNC (9)}
cmp_func_like:
  %a_is_lf = icmp eq i32 %ta, 9
  %b_is_lf = icmp eq i32 %tb, 9
  %ab_lf = or i1 %a_is_lf, %b_is_lf
  br i1 %ab_lf, label %lf_cmp_err, label %cmp_func_like_ok
lf_cmp_err:
  store i32 1, ptr @g_val_cmp_err, align 4
  ret i32 -1
cmp_func_like_ok:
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
  br label %func_kloop

func_kloop:
  %fki = phi i64 [ 0, %func_loop_init ], [ %fki_next, %func_knext ]
  %fkmore = icmp slt i64 %fki, %fa_len
  br i1 %fkmore, label %func_k_get_a, label %func_vloop_init

func_k_get_a:
  br i1 %a_is_seq, label %fka_seq, label %fka_kv
fka_seq:
  %fk_idx1 = add i64 %fki, 1
  store i64 %fk_idx1, ptr %p_fka_a, align 8
  br label %func_k_get_b
fka_kv:
  %p_fka_p = getelementptr inbounds %KVEntry, ptr %fda, i64 %fki, i32 0
  %ka_kv = load ptr, ptr %p_fka_p, align 8
  br label %func_k_get_b

func_k_get_b:
  %ka = phi ptr [ %f_tmp_ka, %fka_seq ], [ %ka_kv, %fka_kv ]
  br i1 %b_is_seq, label %fkb_seq, label %fkb_kv
fkb_seq:
  %fkb_idx1 = add i64 %fki, 1
  store i64 %fkb_idx1, ptr %p_fkb_a, align 8
  br label %func_cmp_k
fkb_kv:
  %p_fkb_p = getelementptr inbounds %KVEntry, ptr %fdb, i64 %fki, i32 0
  %kb_kv = load ptr, ptr %p_fkb_p, align 8
  br label %func_cmp_k

func_cmp_k:
  %kb = phi ptr [ %f_tmp_kb, %fkb_seq ], [ %kb_kv, %fkb_kv ]
  %kcmp = call i32 @val_cmp(ptr %ka, ptr %kb)
  %k_eq = icmp eq i32 %kcmp, 0
  %k_ce = load i32, ptr @g_val_cmp_err, align 4
  %k_ok = icmp eq i32 %k_ce, 0
  %k_cont = and i1 %k_eq, %k_ok
  br i1 %k_cont, label %func_knext, label %func_ret_k
func_ret_k:
  ret i32 %kcmp
func_knext:
  %fki_next = add i64 %fki, 1
  br label %func_kloop

func_vloop_init:
  br label %func_vloop

func_vloop:
  %fvi = phi i64 [ 0, %func_vloop_init ], [ %fvi_next, %func_vnext ]
  %fvmore = icmp slt i64 %fvi, %fa_len
  br i1 %fvmore, label %func_v_get_a, label %ret_eq

func_v_get_a:
  br i1 %a_is_seq, label %fva_seq, label %fva_kv
fva_seq:
  %p_fvas = getelementptr inbounds ptr, ptr %fda, i64 %fvi
  %va_seq = load ptr, ptr %p_fvas, align 8
  br label %func_v_get_b
fva_kv:
  %p_fvav = getelementptr inbounds %KVEntry, ptr %fda, i64 %fvi, i32 1
  %va_kv = load ptr, ptr %p_fvav, align 8
  br label %func_v_get_b

func_v_get_b:
  %va = phi ptr [ %va_seq, %fva_seq ], [ %va_kv, %fva_kv ]
  br i1 %b_is_seq, label %fvb_seq, label %fvb_kv
fvb_seq:
  %p_fvbs = getelementptr inbounds ptr, ptr %fdb, i64 %fvi
  %vb_seq = load ptr, ptr %p_fvbs, align 8
  br label %func_cmp_v
fvb_kv:
  %p_fvbv = getelementptr inbounds %KVEntry, ptr %fdb, i64 %fvi, i32 1
  %vb_kv = load ptr, ptr %p_fvbv, align 8
  br label %func_cmp_v

func_cmp_v:
  %vb = phi ptr [ %vb_seq, %fvb_seq ], [ %vb_kv, %fvb_kv ]
  %vcmp = call i32 @val_cmp(ptr %va, ptr %vb)
  %v_eq = icmp eq i32 %vcmp, 0
  %v_ce = load i32, ptr @g_val_cmp_err, align 4
  %v_ok = icmp eq i32 %v_ce, 0
  %v_cont = and i1 %v_eq, %v_ok
  br i1 %v_cont, label %func_vnext, label %func_ret_v
func_ret_v:
  ret i32 %vcmp
func_vnext:
  %fvi_next = add i64 %fvi, 1
  br label %func_vloop

ret_eq:
  ret i32 0
ret_lt:
  ret i32 -1
ret_gt:
  ret i32 1
}

define i32 @val_eq(ptr %a, ptr %b) {
entry:
  %same = icmp eq ptr %a, %b
  br i1 %same, label %ret_true, label %check_null

check_null:
  %an = icmp eq ptr %a, null
  %bn = icmp eq ptr %b, null
  %any_n = or i1 %an, %bn
  br i1 %any_n, label %ret_false, label %check_comp

check_comp:
  %p_ta = getelementptr inbounds %Val, ptr %a, i32 0, i32 0
  %ta = load i32, ptr %p_ta, align 4
  %p_tb = getelementptr inbounds %Val, ptr %b, i32 0, i32 0
  %tb = load i32, ptr %p_tb, align 4
  %same_t = icmp eq i32 %ta, %tb
  br i1 %same_t, label %chk_diff_len, label %do_cmp

chk_diff_len:
  %is_fset = icmp eq i32 %ta, 4
  %is_f1 = icmp sge i32 %ta, 5
  %is_f2 = icmp sle i32 %ta, 7
  %is_flike = and i1 %is_f1, %is_f2
  %has_len = or i1 %is_fset, %is_flike
  br i1 %has_len, label %cmp_len_fast, label %do_cmp

cmp_len_fast:
  %p_ela = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %ela = load i64, ptr %p_ela, align 8
  %p_elb = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %elb = load i64, ptr %p_elb, align 8
  %len_ne = icmp ne i64 %ela, %elb
  br i1 %len_ne, label %ret_false, label %do_cmp

do_cmp:
  %c = call i32 @val_cmp(ptr %a, ptr %b)
  %eq = icmp eq i32 %c, 0
  %res = zext i1 %eq to i32
  ret i32 %res

ret_true:
  ret i32 1
ret_false:
  ret i32 0
}

; =============================================================================
; 3. Canonical 64-bit Fingerprinting (@val_hash, @val_fp, @state_fp)
;    Commutative order-independent hashing for sets and functions!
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
  %hs0 = call i64 @sym_hash_cached(i32 %sa32, i64 3000017, ptr @g_str_hash_cache)
  br label %store_hash

h_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma64 = load i64, ptr %p_ma, align 8
  %ma32 = trunc i64 %ma64 to i32
  %hm0 = call i64 @sym_hash_cached(i32 %ma32, i64 4000037, ptr @g_model_hash_cache)
  br label %store_hash

; Both VAL_SET and VAL_INTERVAL hash commutatively:
; hash_combine(hash_combine(hash_combine(5000011, card), sum(mix64(eh))), xor(mix64(eh)))
h_set:
  %p_slen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %set_n = load i64, ptr %p_slen, align 8
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %set_data = load ptr, ptr %p_sdata, align 8
  br label %h_set_loop

h_set_loop:
  %hsi = phi i64 [ 0, %h_set ], [ %hsi_next, %h_set_body ]
  %hset_sum = phi i64 [ 0, %h_set ], [ %hset_sum2, %h_set_body ]
  %hset_m   = phi i32 [ 0, %h_set ], [ %hset_m2, %h_set_body ]
  %hsmore = icmp slt i64 %hsi, %set_n
  br i1 %hsmore, label %h_set_body, label %h_set_fin

h_set_body:
  %p_sel = getelementptr inbounds ptr, ptr %set_data, i64 %hsi
  %sel = load ptr, ptr %p_sel, align 8
  %eh = call i64 @val_hash(ptr %sel)
  %p_selfl = getelementptr inbounds %Val, ptr %sel, i32 0, i32 1
  %selfl = load i32, ptr %p_selfl, align 4
  %sel_m = and i32 %selfl, 4
  %hset_m2 = or i32 %hset_m, %sel_m
  %emh = call i64 @hash_mix64(i64 %eh)
  %hset_sum2 = add i64 %hset_sum, %emh
  %hsi_next = add i64 %hsi, 1
  br label %h_set_loop

h_set_fin:
  %p_sb = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  store i64 %hset_sum, ptr %p_sb, align 8
  %hs_f1 = call i64 @hash_combine(i64 %set_n, i64 %hset_sum)
  %hs_f2 = call i64 @hash_combine(i64 5000011, i64 %hs_f1)
  br label %store_hash

h_interval:
  %icard = call i64 @val_set_card(ptr %v)
  %p_ilo = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ilo = load i64, ptr %p_ilo, align 8
  %i_inf = icmp slt i64 %icard, 0
  br i1 %i_inf, label %h_intv_inf, label %h_intv_loop

h_intv_inf:
  %p_ihi = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  %ihi = load i64, ptr %p_ihi, align 8
  %hi_inf0 = call i64 @hash_combine(i64 %ilo, i64 %ihi)
  %hi_inf = call i64 @hash_combine(i64 5000039, i64 %hi_inf0)
  br label %store_hash

h_intv_loop:
  %hii = phi i64 [ 0, %h_interval ], [ %hii_next, %h_intv_body ]
  %hint_sum = phi i64 [ 0, %h_interval ], [ %hint_sum2, %h_intv_body ]
  %himore = icmp slt i64 %hii, %icard
  br i1 %himore, label %h_intv_body, label %h_intv_fin

h_intv_body:
  %ival = add i64 %ilo, %hii
  %ival_m = call i64 @hash_mix64(i64 %ival)
  %ival_h = call i64 @hash_combine(i64 2000003, i64 %ival_m)
  %imh = call i64 @hash_mix64(i64 %ival_h)
  %hint_sum2 = add i64 %hint_sum, %imh
  %hii_next = add i64 %hii, 1
  br label %h_intv_loop

h_intv_fin:
  %hi_f1 = call i64 @hash_combine(i64 %icard, i64 %hint_sum)
  %hi_f2 = call i64 @hash_combine(i64 5000011, i64 %hi_f1)
  br label %store_hash

; VAL_SEQ, VAL_RECORD, VAL_FUNC all hash commutatively over (k, v) pairs:
; ph = hash_mix64(hash_combine(hk, hv))
; sum stored in %Val.b; hash = hash_combine(6000011, hash_combine(len, sum))
h_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  br label %h_seq_loop

h_seq_loop:
  %hqi = phi i64 [ 0, %h_seq ], [ %hqi_next, %h_seq_body ]
  %hseq_sum = phi i64 [ 0, %h_seq ], [ %hseq_sum2, %h_seq_body ]
  %hseq_m   = phi i32 [ 0, %h_seq ], [ %hseq_m2, %h_seq_body ]
  %hqmore = icmp slt i64 %hqi, %qlen
  br i1 %hqmore, label %h_seq_body, label %h_seq_fin

h_seq_body:
  %k_idx1 = add i64 %hqi, 1
  %k_m = call i64 @hash_mix64(i64 %k_idx1)
  %k_h = call i64 @hash_combine(i64 2000003, i64 %k_m)
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %hqi
  %qel = load ptr, ptr %p_qel, align 8
  %qv_h = call i64 @val_hash(ptr %qel)
  %p_qelfl = getelementptr inbounds %Val, ptr %qel, i32 0, i32 1
  %qelfl = load i32, ptr %p_qelfl, align 4
  %qel_m = and i32 %qelfl, 4
  %hseq_m2 = or i32 %hseq_m, %qel_m
  %qpair = call i64 @hash_combine(i64 %k_h, i64 %qv_h)
  %qph = call i64 @hash_mix64(i64 %qpair)
  %hseq_sum2 = add i64 %hseq_sum, %qph
  %hqi_next = add i64 %hqi, 1
  br label %h_seq_loop

h_seq_fin:
  %p_qb = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  store i64 %hseq_sum, ptr %p_qb, align 8
  %hq_f1 = call i64 @hash_combine(i64 %qlen, i64 %hseq_sum)
  %hq_f2 = call i64 @hash_combine(i64 6000011, i64 %hq_f1)
  br label %store_hash

h_kv:
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %p_kdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %kdata = load ptr, ptr %p_kdata, align 8
  br label %h_kv_loop

h_kv_loop:
  %hki = phi i64 [ 0, %h_kv ], [ %hki_next, %h_kv_body ]
  %hkv_sum = phi i64 [ 0, %h_kv ], [ %hkv_sum2, %h_kv_body ]
  %hkv_m   = phi i32 [ 0, %h_kv ], [ %hkv_m2, %h_kv_body ]
  %hkmore = icmp slt i64 %hki, %klen
  br i1 %hkmore, label %h_kv_body, label %h_kv_fin

h_kv_body:
  %p_ek = getelementptr inbounds %KVEntry, ptr %kdata, i64 %hki, i32 0
  %p_ev = getelementptr inbounds %KVEntry, ptr %kdata, i64 %hki, i32 1
  %ek = load ptr, ptr %p_ek, align 8
  %ev = load ptr, ptr %p_ev, align 8
  %ek_h = call i64 @val_hash(ptr %ek)
  %ev_h = call i64 @val_hash(ptr %ev)
  %p_ekfl = getelementptr inbounds %Val, ptr %ek, i32 0, i32 1
  %ekfl = load i32, ptr %p_ekfl, align 4
  %p_evfl = getelementptr inbounds %Val, ptr %ev, i32 0, i32 1
  %evfl = load i32, ptr %p_evfl, align 4
  %kv_fl = or i32 %ekfl, %evfl
  %kv_mb = and i32 %kv_fl, 4
  %hkv_m2 = or i32 %hkv_m, %kv_mb
  %kpair = call i64 @hash_combine(i64 %ek_h, i64 %ev_h)
  %kph = call i64 @hash_mix64(i64 %kpair)
  %hkv_sum2 = add i64 %hkv_sum, %kph
  %hki_next = add i64 %hki, 1
  br label %h_kv_loop

h_kv_fin:
  %p_kb = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  store i64 %hkv_sum, ptr %p_kb, align 8
  %hk_f1 = call i64 @hash_combine(i64 %klen, i64 %hkv_sum)
  %hk_f2 = call i64 @hash_combine(i64 6000011, i64 %hk_f1)
  br label %store_hash

h_default:
  br label %store_hash

store_hash:
  %final_h = phi i64 [ %hb0, %h_bool ], [ %hi0, %h_int ], [ %hs0, %h_str ],
                     [ %hm0, %h_model ], [ %hs_f2, %h_set_fin ],
                     [ %hi_f2, %h_intv_fin ], [ %hi_inf, %h_intv_inf ], [ %hq_f2, %h_seq_fin ],
                     [ %hk_f2, %h_kv_fin ], [ 0, %h_default ]
  %has_m = phi i32 [ 0, %h_bool ], [ 0, %h_int ], [ 0, %h_str ],
                   [ 4, %h_model ], [ %hset_m, %h_set_fin ],
                   [ 0, %h_intv_fin ], [ 0, %h_intv_inf ], [ %hseq_m, %h_seq_fin ],
                   [ %hkv_m, %h_kv_fin ], [ 0, %h_default ]
  %p_hf = getelementptr inbounds %Val, ptr %v, i32 0, i32 2
  store i64 %final_h, ptr %p_hf, align 8
  %fl_base = or i32 %flags, 3
  %new_flags = or i32 %fl_base, %has_m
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
  call ptr @rec_pool_ensure()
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
  %is_ls = icmp eq i32 %tag, 10
  br i1 %is_ls, label %ret_inf, label %check_intv2

check_intv2:
  %is_intv = icmp eq i32 %tag, 8
  br i1 %is_intv, label %ret_intv, label %not_set

ret_intv:
  %p_ivfl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %ivfl = load i32, ptr %p_ivfl, align 4
  %iv_inf_bit = and i32 %ivfl, 8
  %iv_is_inf = icmp ne i32 %iv_inf_bit, 0
  br i1 %iv_is_inf, label %ret_inf, label %ret_intv_rng

ret_intv_rng:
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
  %ov1 = icmp slt i64 %diff, 0
  %ov2 = icmp eq i64 %diff, 9223372036854775807
  %is_ov = or i1 %ov1, %ov2
  br i1 %is_ov, label %ret_inf, label %calc_ok
calc_ok:
  %card = add i64 %diff, 1
  ret i64 %card
ret_inf:
  ret i64 -2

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
  br i1 %is_set, label %set_dispatch, label %ret_false

set_dispatch:
  %p_len = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %s_empty = icmp sle i64 %len, 0
  br i1 %s_empty, label %ret_false, label %set_check_fast

set_check_fast:
  %p_data = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %p_ket = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 0
  %ket = load i32, ptr %p_ket, align 4
  %p_kea = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %kea = load i64, ptr %p_kea, align 8
  %k_ge1 = icmp sge i32 %ket, 1
  %k_le3 = icmp sle i32 %ket, 3
  %k_scalar = and i1 %k_ge1, %k_le3
  br i1 %k_scalar, label %check_small_scan, label %bsearch_init

check_small_scan:
  %small_n = icmp sle i64 %len, 16
  br i1 %small_n, label %scan_loop, label %check_int_bs

; Fast direct i64 linear scan for small (<=16) sets of VAL_INT/VAL_STR/VAL_MODEL
scan_loop:
  %si = phi i64 [ 0, %check_small_scan ], [ %si_n, %scan_next ]
  %smore = icmp slt i64 %si, %len
  br i1 %smore, label %scan_body, label %ret_false

scan_body:
  %p_sel = getelementptr inbounds ptr, ptr %data, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  %p_st = getelementptr inbounds %Val, ptr %sel, i32 0, i32 0
  %st = load i32, ptr %p_st, align 4
  %st_ok = icmp eq i32 %st, %ket
  br i1 %st_ok, label %scan_cmp_a, label %scan_chk_incomp

scan_chk_incomp:
  %st_m = icmp eq i32 %st, 3
  %ket_m = icmp eq i32 %ket, 3
  %any_sm = or i1 %st_m, %ket_m
  br i1 %any_sm, label %scan_next, label %scan_incomp_err

scan_incomp_err:
  store i32 1, ptr @g_val_cmp_err, align 4
  ret i32 0

scan_cmp_a:
  %p_sa = getelementptr inbounds %Val, ptr %sel, i32 0, i32 3
  %sa = load i64, ptr %p_sa, align 8
  %sa_ok = icmp eq i64 %sa, %kea
  br i1 %sa_ok, label %ret_true, label %scan_next

scan_next:
  %si_n = add i64 %si, 1
  br label %scan_loop

; Fast direct i64 binary search for larger homogeneous VAL_INT sets
check_int_bs:
  %k_is_int = icmp eq i32 %ket, 1
  br i1 %k_is_int, label %check_int_bounds, label %bsearch_init

check_int_bounds:
  %el0 = load ptr, ptr %data, align 8
  %p_t0 = getelementptr inbounds %Val, ptr %el0, i32 0, i32 0
  %t0 = load i32, ptr %p_t0, align 4
  %last_i = sub i64 %len, 1
  %p_ell = getelementptr inbounds ptr, ptr %data, i64 %last_i
  %ell = load ptr, ptr %p_ell, align 8
  %p_tl = getelementptr inbounds %Val, ptr %ell, i32 0, i32 0
  %tl = load i32, ptr %p_tl, align 4
  %i0_ok = icmp eq i32 %t0, 1
  %il_ok = icmp eq i32 %tl, 1
  %all_int = and i1 %i0_ok, %il_ok
  br i1 %all_int, label %int_bs_loop, label %bsearch_init

int_bs_loop:
  %ilo = phi i64 [ 0, %check_int_bounds ], [ %ilo_n, %int_bs_step ]
  %ihi = phi i64 [ %last_i, %check_int_bounds ], [ %ihi_n, %int_bs_step ]
  %iok = icmp sle i64 %ilo, %ihi
  br i1 %iok, label %int_bs_body, label %ret_false

int_bs_body:
  %isum = add i64 %ilo, %ihi
  %imid = ashr i64 %isum, 1
  %p_im = getelementptr inbounds ptr, ptr %data, i64 %imid
  %im = load ptr, ptr %p_im, align 8
  %p_ima = getelementptr inbounds %Val, ptr %im, i32 0, i32 3
  %ima = load i64, ptr %p_ima, align 8
  %ieq = icmp eq i64 %ima, %kea
  br i1 %ieq, label %ret_true, label %int_bs_step

int_bs_step:
  %ilt = icmp slt i64 %ima, %kea
  %imid_p1 = add i64 %imid, 1
  %imid_m1 = sub i64 %imid, 1
  %ilo_n = select i1 %ilt, i64 %imid_p1, i64 %ilo
  %ihi_n = select i1 %ilt, i64 %ihi, i64 %imid_m1
  br label %int_bs_loop

bsearch_init:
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
  %is_null = icmp eq ptr %set_v, null
  br i1 %is_null, label %not_set, label %check_tag

check_tag:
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
  %is_ls = icmp eq i32 %tag, 10
  br i1 %is_ls, label %ret_ls_inf, label %check_intv2

ret_ls_inf:
  store i64 -2, ptr %out_len, align 8
  ret ptr null

check_intv2:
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
  store i64 -1, ptr %out_len, align 8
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
  %la_inf = icmp slt i64 %la, 0
  %lb_inf = icmp slt i64 %lb, 0
  %any_inf = or i1 %la_inf, %lb_inf
  br i1 %any_inf, label %ret_inf_null, label %chk_tot

ret_inf_null:
  ret ptr null

chk_tot:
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
  %u_ce = load i32, ptr @g_val_cmp_err, align 4
  %u_has_ce = icmp ne i32 %u_ce, 0
  br i1 %u_has_ce, label %ret_inf_null, label %u_ret_ok

u_ret_ok:
  ret ptr %res
}

; Internal helper: build 64-bit bitmask for small (<=64) homogeneous VAL_SET
; of VAL_INT (1) or VAL_MODEL (3) elements with 0 <= a < 64.
define internal i1 @val_set_try_bitmask(ptr %s, i32 %want_tag, ptr %out_mask) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %s, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %check_len, label %fail

check_len:
  %p_len = getelementptr inbounds %Val, ptr %s, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %ge1 = icmp sge i64 %len, 1
  %le64 = icmp sle i64 %len, 64
  %len_ok = and i1 %ge1, %le64
  br i1 %len_ok, label %loop_init, label %fail

loop_init:
  %p_data = getelementptr inbounds %Val, ptr %s, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_n, %body_ok ]
  %mask = phi i64 [ 0, %loop_init ], [ %mask_n, %body_ok ]
  %more = icmp slt i64 %i, %len
  br i1 %more, label %body, label %ok

body:
  %p_el = getelementptr inbounds ptr, ptr %data, i64 %i
  %el = load ptr, ptr %p_el, align 8
  %p_et = getelementptr inbounds %Val, ptr %el, i32 0, i32 0
  %et = load i32, ptr %p_et, align 4
  %t_ok = icmp eq i32 %et, %want_tag
  br i1 %t_ok, label %check_val, label %fail

check_val:
  %p_ea = getelementptr inbounds %Val, ptr %el, i32 0, i32 3
  %ea = load i64, ptr %p_ea, align 8
  %a_ok = icmp ult i64 %ea, 64
  br i1 %a_ok, label %body_ok, label %fail

body_ok:
  %bit = shl i64 1, %ea
  %mask_n = or i64 %mask, %bit
  %i_n = add i64 %i, 1
  br label %loop

ok:
  store i64 %mask, ptr %out_mask, align 8
  ret i1 true

fail:
  ret i1 false
}

define ptr @val_set_intersect(ptr %arena, ptr %a, ptr %b) {
entry:
  ; Fast i64 bitmask path for small homogeneous VAL_INT / VAL_MODEL sets (a < 64)
  %p_ta = getelementptr inbounds %Val, ptr %a, i32 0, i32 0
  %ta = load i32, ptr %p_ta, align 4
  %p_tb = getelementptr inbounds %Val, ptr %b, i32 0, i32 0
  %tb = load i32, ptr %p_tb, align 4
  %ta_is4 = icmp eq i32 %ta, 4
  %tb_is4 = icmp eq i32 %tb, 4
  %both_set = and i1 %ta_is4, %tb_is4
  br i1 %both_set, label %try_bm_len, label %generic

try_bm_len:
  %p_la0 = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %la0 = load i64, ptr %p_la0, align 8
  %p_lb0 = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %lb0 = load i64, ptr %p_lb0, align 8
  %a_ge1 = icmp sge i64 %la0, 1
  %a_le64 = icmp sle i64 %la0, 64
  %a_ok0 = and i1 %a_ge1, %a_le64
  %b_ge1 = icmp sge i64 %lb0, 1
  %b_le64 = icmp sle i64 %lb0, 64
  %b_ok0 = and i1 %b_ge1, %b_le64
  %ab_ok = and i1 %a_ok0, %b_ok0
  br i1 %ab_ok, label %try_bm_tag, label %generic

try_bm_tag:
  %p_da0 = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %da0 = load ptr, ptr %p_da0, align 8
  %el0 = load ptr, ptr %da0, align 8
  %p_e0t = getelementptr inbounds %Val, ptr %el0, i32 0, i32 0
  %e0t = load i32, ptr %p_e0t, align 4
  %e0_is1 = icmp eq i32 %e0t, 1
  %e0_is3 = icmp eq i32 %e0t, 3
  %t_bm = or i1 %e0_is1, %e0_is3
  br i1 %t_bm, label %try_bm_build, label %generic

try_bm_build:
  %ma_p = alloca i64, align 8
  %mb_p = alloca i64, align 8
  %ok_ma = call i1 @val_set_try_bitmask(ptr %a, i32 %e0t, ptr %ma_p)
  br i1 %ok_ma, label %try_bm_b, label %generic

try_bm_b:
  %ok_mb = call i1 @val_set_try_bitmask(ptr %b, i32 %e0t, ptr %mb_p)
  br i1 %ok_mb, label %bm_exec, label %generic

bm_exec:
  %ma = load i64, ptr %ma_p, align 8
  %mb = load i64, ptr %mb_p, align 8
  %im = and i64 %ma, %mb
  %im_zero = icmp eq i64 %im, 0
  br i1 %im_zero, label %ret_empty, label %bm_filter_alloc

bm_filter_alloc:
  %bm_bytes = shl i64 %la0, 3
  %bm_out = call ptr @arena_alloc(ptr %arena, i64 %bm_bytes)
  br label %bm_loop

bm_loop:
  %bi = phi i64 [ 0, %bm_filter_alloc ], [ %bi_n, %bm_step ]
  %bk = phi i64 [ 0, %bm_filter_alloc ], [ %bk_n, %bm_step ]
  %bmore = icmp slt i64 %bi, %la0
  br i1 %bmore, label %bm_body, label %bm_finish

bm_body:
  %p_ba = getelementptr inbounds ptr, ptr %da0, i64 %bi
  %vba = load ptr, ptr %p_ba, align 8
  %p_vba_a = getelementptr inbounds %Val, ptr %vba, i32 0, i32 3
  %vba_a = load i64, ptr %p_vba_a, align 8
  %sh = lshr i64 %im, %vba_a
  %hb = and i64 %sh, 1
  %keep_bm = icmp ne i64 %hb, 0
  br i1 %keep_bm, label %bm_keep, label %bm_step

bm_keep:
  %p_bmk = getelementptr inbounds ptr, ptr %bm_out, i64 %bk
  store ptr %vba, ptr %p_bmk, align 8
  %bk_inc = add i64 %bk, 1
  br label %bm_step

bm_step:
  %bk_n = phi i64 [ %bk, %bm_body ], [ %bk_inc, %bm_keep ]
  %bi_n = add i64 %bi, 1
  br label %bm_loop

bm_finish:
  %bm_res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_bm_t = getelementptr inbounds %Val, ptr %bm_res, i32 0, i32 0
  store i32 4, ptr %p_bm_t, align 4
  %p_bm_l = getelementptr inbounds %Val, ptr %bm_res, i32 0, i32 3
  store i64 %bk, ptr %p_bm_l, align 8
  %p_bm_d = getelementptr inbounds %Val, ptr %bm_res, i32 0, i32 5
  store ptr %bm_out, ptr %p_bm_d, align 8
  ret ptr %bm_res

generic:
  %at_g = load i32, ptr %a, align 4
  %bt_g = load i32, ptr %b, align 4
  %a_is_s = icmp eq i32 %at_g, 4
  %a_is_iv = icmp eq i32 %at_g, 8
  %a_set = or i1 %a_is_s, %a_is_iv
  %b_is_s = icmp eq i32 %bt_g, 4
  %b_is_iv = icmp eq i32 %bt_g, 8
  %b_set = or i1 %b_is_s, %b_is_iv
  %g_both_set = and i1 %a_set, %b_set
  br i1 %g_both_set, label %generic_prep, label %ret_inf_cap

generic_prep:
  %la_p = alloca i64, align 8
  %aa0 = call ptr @val_set_to_array(ptr %arena, ptr %a, ptr %la_p)
  %la0_v = load i64, ptr %la_p, align 8
  %la0_inf = icmp slt i64 %la0_v, 0
  br i1 %la0_inf, label %try_swap_b, label %generic_go

try_swap_b:
  %bb_s = call ptr @val_set_to_array(ptr %arena, ptr %b, ptr %la_p)
  %lb_s = load i64, ptr %la_p, align 8
  %lb_inf = icmp slt i64 %lb_s, 0
  br i1 %lb_inf, label %ret_inf_cap, label %generic_go_swapped

ret_inf_cap:
  ret ptr null

generic_go_swapped:
  br label %generic_go

generic_go:
  %aa = phi ptr [ %aa0, %generic_prep ], [ %bb_s, %generic_go_swapped ]
  %la = phi i64 [ %la0_v, %generic_prep ], [ %lb_s, %generic_go_swapped ]
  %other = phi ptr [ %b, %generic_prep ], [ %a, %generic_go_swapped ]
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
  %in_b = call i32 @val_set_contains(ptr %other, ptr %va)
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
  %la_inf = icmp slt i64 %la, 0
  br i1 %la_inf, label %ret_inf_diff, label %chk_empty

ret_inf_diff:
  ret ptr null

chk_empty:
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
  %ca_inf = icmp slt i64 %ca, 0
  br i1 %ca_inf, label %ret_inf, label %chk_cb_inf

ret_inf:
  ret i32 -1

chk_cb_inf:
  %cb_inf = icmp slt i64 %cb, 0
  br i1 %cb_inf, label %check_empty, label %chk_too_big

chk_too_big:
  %too_big = icmp sgt i64 %ca, %cb
  br i1 %too_big, label %ret_false, label %check_empty

check_empty:
  %is_empty = icmp sle i64 %ca, 0
  br i1 %is_empty, label %ret_true, label %check_tag_a

check_tag_a:
  %p_ta = getelementptr inbounds %Val, ptr %a, i32 0, i32 0
  %ta = load i32, ptr %p_ta, align 4
  %p_tb = getelementptr inbounds %Val, ptr %b, i32 0, i32 0
  %tb = load i32, ptr %p_tb, align 4
  %ta_is4 = icmp eq i32 %ta, 4
  %tb_is4 = icmp eq i32 %tb, 4
  %both_set = and i1 %ta_is4, %tb_is4
  %ca_le64 = icmp sle i64 %ca, 64
  %cb_ge0 = icmp sge i64 %cb, 0
  %cb_le64 = icmp sle i64 %cb, 64
  %cb_small = and i1 %cb_ge0, %cb_le64
  %small_both = and i1 %ca_le64, %cb_small
  %try_bm = and i1 %both_set, %small_both
  br i1 %try_bm, label %bm_check_t0, label %generic_sub

bm_check_t0:
  %p_da_bm = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %da_bm = load ptr, ptr %p_da_bm, align 8
  %el0_bm = load ptr, ptr %da_bm, align 8
  %p_e0t_bm = getelementptr inbounds %Val, ptr %el0_bm, i32 0, i32 0
  %e0t_bm = load i32, ptr %p_e0t_bm, align 4
  %e0b_is1 = icmp eq i32 %e0t_bm, 1
  %e0b_is3 = icmp eq i32 %e0t_bm, 3
  %t_bm = or i1 %e0b_is1, %e0b_is3
  br i1 %t_bm, label %bm_build_a, label %generic_sub

bm_build_a:
  %ma_p = alloca i64, align 8
  %mb_p = alloca i64, align 8
  %ok_ma = call i1 @val_set_try_bitmask(ptr %a, i32 %e0t_bm, ptr %ma_p)
  br i1 %ok_ma, label %bm_build_b, label %generic_sub

bm_build_b:
  %ok_mb = call i1 @val_set_try_bitmask(ptr %b, i32 %e0t_bm, ptr %mb_p)
  br i1 %ok_mb, label %bm_sub_cmp, label %generic_sub

bm_sub_cmp:
  %ma = load i64, ptr %ma_p, align 8
  %mb = load i64, ptr %mb_p, align 8
  %not_mb = xor i64 %mb, -1
  %diff_m = and i64 %ma, %not_mb
  %is_sub = icmp eq i64 %diff_m, 0
  %sub_res = zext i1 %is_sub to i32
  ret i32 %sub_res

generic_sub:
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
  %i = phi i64 [ 0, %generic_sub ], [ %i_n, %next ]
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
  %n_inf = icmp slt i64 %n, 0
  %too_big = icmp sgt i64 %n, 24
  %bad_n = or i1 %n_inf, %too_big
  br i1 %bad_n, label %ret_null, label %build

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
  %n_inf = icmp slt i64 %n, 0
  br i1 %n_inf, label %ret_inf_u, label %init_u

ret_inf_u:
  ret ptr null

init_u:
  %acc0 = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  br label %loop

loop:
  %i = phi i64 [ 0, %init_u ], [ %i_n, %step ]
  %acc = phi ptr [ %acc0, %init_u ], [ %acc_n, %step ]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %done

body:
  %p_sub = getelementptr inbounds ptr, ptr %outer, i64 %i
  %sub = load ptr, ptr %p_sub, align 8
  %acc_n = call ptr @val_set_union(ptr %arena, ptr %acc, ptr %sub)
  %acc_null = icmp eq ptr %acc_n, null
  br i1 %acc_null, label %ret_inf_u, label %step

step:
  %i_n = add i64 %i, 1
  br label %loop

done:
  ret ptr %acc
}

; =============================================================================
; 5. Sequence / Record / Function Operations & EXCEPT Helpers
; =============================================================================

; Fast typed key index lookup in sorted %KVEntry[0..len-1]:
; - Direct i64 binary search for homogeneous VAL_INT domains
; - Tight i64 sym_id scan for small (<=16) VAL_MODEL / VAL_STR domains
; - Generic @val_cmp binary search fallback
define internal i64 @kv_find_index(ptr %data, i64 %len, ptr %key_v) {
entry:
  %empty = icmp sle i64 %len, 0
  br i1 %empty, label %not_found, label %check_type

check_type:
  %p_kt = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 0
  %kt = load i32, ptr %p_kt, align 4
  %p_ka = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 3
  %ka = load i64, ptr %p_ka, align 8
  %is_int = icmp eq i32 %kt, 1
  br i1 %is_int, label %check_int_dom, label %check_sym_dom

check_int_dom:
  %p_k0 = getelementptr inbounds %KVEntry, ptr %data, i64 0, i32 0
  %k0 = load ptr, ptr %p_k0, align 8
  %p_t0 = getelementptr inbounds %Val, ptr %k0, i32 0, i32 0
  %t0 = load i32, ptr %p_t0, align 4
  %last_idx = sub i64 %len, 1
  %p_kl = getelementptr inbounds %KVEntry, ptr %data, i64 %last_idx, i32 0
  %kl = load ptr, ptr %p_kl, align 8
  %p_tl = getelementptr inbounds %Val, ptr %kl, i32 0, i32 0
  %tl = load i32, ptr %p_tl, align 4
  %all_int0 = icmp eq i32 %t0, 1
  %all_intl = icmp eq i32 %tl, 1
  %all_int = and i1 %all_int0, %all_intl
  br i1 %all_int, label %int_bs_loop, label %generic_bs_init

int_bs_loop:
  %ilo = phi i64 [ 0, %check_int_dom ], [ %ilo_n, %int_bs_step ]
  %ihi = phi i64 [ %last_idx, %check_int_dom ], [ %ihi_n, %int_bs_step ]
  %iok = icmp sle i64 %ilo, %ihi
  br i1 %iok, label %int_bs_body, label %not_found

int_bs_body:
  %isum = add i64 %ilo, %ihi
  %imid = ashr i64 %isum, 1
  %p_imk = getelementptr inbounds %KVEntry, ptr %data, i64 %imid, i32 0
  %imk = load ptr, ptr %p_imk, align 8
  %p_ima = getelementptr inbounds %Val, ptr %imk, i32 0, i32 3
  %ima = load i64, ptr %p_ima, align 8
  %ieq = icmp eq i64 %ima, %ka
  br i1 %ieq, label %ret_imid, label %int_bs_step

ret_imid:
  ret i64 %imid

int_bs_step:
  %ilt = icmp slt i64 %ima, %ka
  %imid_p1 = add i64 %imid, 1
  %imid_m1 = sub i64 %imid, 1
  %ilo_n = select i1 %ilt, i64 %imid_p1, i64 %ilo
  %ihi_n = select i1 %ilt, i64 %ihi, i64 %imid_m1
  br label %int_bs_loop

check_sym_dom:
  %is_str = icmp eq i32 %kt, 2
  %is_mod = icmp eq i32 %kt, 3
  %is_sym = or i1 %is_str, %is_mod
  %small_n = icmp sle i64 %len, 16
  %use_scan = and i1 %is_sym, %small_n
  br i1 %use_scan, label %sym_scan_loop, label %generic_bs_init

sym_scan_loop:
  %si = phi i64 [ 0, %check_sym_dom ], [ %si_n, %sym_scan_next ]
  %smore = icmp slt i64 %si, %len
  br i1 %smore, label %sym_scan_body, label %not_found

sym_scan_body:
  %p_smk = getelementptr inbounds %KVEntry, ptr %data, i64 %si, i32 0
  %smk = load ptr, ptr %p_smk, align 8
  %p_smt = getelementptr inbounds %Val, ptr %smk, i32 0, i32 0
  %smt = load i32, ptr %p_smt, align 4
  %t_ok = icmp eq i32 %smt, %kt
  br i1 %t_ok, label %sym_cmp_a, label %sym_scan_next

sym_cmp_a:
  %p_sma = getelementptr inbounds %Val, ptr %smk, i32 0, i32 3
  %sma = load i64, ptr %p_sma, align 8
  %a_ok = icmp eq i64 %sma, %ka
  br i1 %a_ok, label %ret_si, label %sym_scan_next

ret_si:
  ret i64 %si

sym_scan_next:
  %si_n = add i64 %si, 1
  br label %sym_scan_loop

generic_bs_init:
  %hi0 = sub i64 %len, 1
  br label %bsearch_loop

bsearch_loop:
  %lo_i = phi i64 [ 0, %generic_bs_init ], [ %lo_next, %bsearch_step ]
  %hi_i = phi i64 [ %hi0, %generic_bs_init ], [ %hi_next, %bsearch_step ]
  %ok = icmp sle i64 %lo_i, %hi_i
  br i1 %ok, label %bsearch_body, label %not_found

bsearch_body:
  %sum = add i64 %lo_i, %hi_i
  %mid = ashr i64 %sum, 1
  %p_mk = getelementptr inbounds %KVEntry, ptr %data, i64 %mid, i32 0
  %mk = load ptr, ptr %p_mk, align 8
  %cmp = call i32 @val_cmp(ptr %mk, ptr %key_v)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %ret_mid, label %bsearch_step

ret_mid:
  ret i64 %mid

bsearch_step:
  %lt = icmp slt i32 %cmp, 0
  %mid_p1 = add i64 %mid, 1
  %mid_m1 = sub i64 %mid, 1
  %lo_next = select i1 %lt, i64 %mid_p1, i64 %lo_i
  %hi_next = select i1 %lt, i64 %hi_i, i64 %mid_m1
  br label %bsearch_loop

not_found:
  ret i64 -1
}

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
  br i1 %is_kv, label %kv_lookup, label %ret_null

kv_lookup:
  %p_len = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %idx = call i64 @kv_find_index(ptr %data, i64 %len, ptr %key_v)
  %found_ok = icmp sge i64 %idx, 0
  br i1 %found_ok, label %found, label %ret_null

found:
  %p_mv = getelementptr inbounds %KVEntry, ptr %data, i64 %idx, i32 1
  %mv = load ptr, ptr %p_mv, align 8
  ret ptr %mv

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
  %idx0 = sub i64 %ki, 1
  %p_old_el = getelementptr inbounds ptr, ptr %qdata, i64 %idx0
  %old_el = load ptr, ptr %p_old_el, align 8
  %new_seq = call ptr @val_make_seq(ptr %arena, ptr %qdata, i64 %qlen)
  %p_nd = getelementptr inbounds %Val, ptr %new_seq, i32 0, i32 5
  %nd = load ptr, ptr %p_nd, align 8
  %p_slot = getelementptr inbounds ptr, ptr %nd, i64 %idx0
  store ptr %new_val, ptr %p_slot, align 8
  ; O(1) incremental hash update if func_v was already hashed
  %p_qfl = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 1
  %qfl = load i32, ptr %p_qfl, align 4
  %q_hashed = and i32 %qfl, 1
  %do_qinc = icmp ne i32 %q_hashed, 0
  br i1 %do_qinc, label %ex_seq_inc_hash, label %ex_seq_done

ex_seq_inc_hash:
  %qk_m = call i64 @hash_mix64(i64 %ki)
  %qk_h = call i64 @hash_combine(i64 2000003, i64 %qk_m)
  %qold_vh = call i64 @val_hash(ptr %old_el)
  %qnew_vh = call i64 @val_hash(ptr %new_val)
  %qold_p = call i64 @hash_combine(i64 %qk_h, i64 %qold_vh)
  %qold_ph = call i64 @hash_mix64(i64 %qold_p)
  %qnew_p = call i64 @hash_combine(i64 %qk_h, i64 %qnew_vh)
  %qnew_ph = call i64 @hash_mix64(i64 %qnew_p)
  %p_qold_sum = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 4
  %qold_sum = load i64, ptr %p_qold_sum, align 8
  %qsum_sub = sub i64 %qold_sum, %qold_ph
  %qnew_sum = add i64 %qsum_sub, %qnew_ph
  %qh1 = call i64 @hash_combine(i64 %qlen, i64 %qnew_sum)
  %qh2 = call i64 @hash_combine(i64 6000011, i64 %qh1)
  %p_nqb = getelementptr inbounds %Val, ptr %new_seq, i32 0, i32 4
  store i64 %qnew_sum, ptr %p_nqb, align 8
  %p_nqh = getelementptr inbounds %Val, ptr %new_seq, i32 0, i32 2
  store i64 %qh2, ptr %p_nqh, align 8
  %p_nvfl = getelementptr inbounds %Val, ptr %new_val, i32 0, i32 1
  %nvfl = load i32, ptr %p_nvfl, align 4
  %qfl_or = or i32 %qfl, %nvfl
  %qfl_m = and i32 %qfl_or, 4
  %qfl_out = or i32 3, %qfl_m
  %p_nqfl = getelementptr inbounds %Val, ptr %new_seq, i32 0, i32 1
  store i32 %qfl_out, ptr %p_nqfl, align 4
  br label %ex_seq_done

ex_seq_done:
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
  %mid = call i64 @kv_find_index(ptr %data, i64 %len, ptr %key_v)
  %found_ok = icmp sge i64 %mid, 0
  br i1 %found_ok, label %kv_clone, label %ret_orig

kv_clone:
  %p_old_v = getelementptr inbounds %KVEntry, ptr %data, i64 %mid, i32 1
  %old_v = load ptr, ptr %p_old_v, align 8
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %res_null = icmp eq ptr %res, null
  br i1 %res_null, label %kv_oom, label %kv_clone_buf
kv_oom:
  ret ptr null
kv_clone_buf:
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 %tag, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %len, ptr %p_rl, align 8
  %bytes = shl i64 %len, 4
  %nbuf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %nbuf_null = icmp eq ptr %nbuf, null
  br i1 %nbuf_null, label %kv_oom, label %kv_clone_fill
kv_clone_fill:
  call ptr @rt_memcpy(ptr %nbuf, ptr %data, i64 %bytes)
  %p_upd_v = getelementptr inbounds %KVEntry, ptr %nbuf, i64 %mid, i32 1
  store ptr %new_val, ptr %p_upd_v, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %nbuf, ptr %p_rd, align 8
  ; O(1) incremental hash update if func_v was already hashed
  %p_ffl = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 1
  %ffl = load i32, ptr %p_ffl, align 4
  %f_hashed = and i32 %ffl, 1
  %do_finc = icmp ne i32 %f_hashed, 0
  br i1 %do_finc, label %kv_inc_hash, label %kv_done

kv_inc_hash:
  %p_mk_hit = getelementptr inbounds %KVEntry, ptr %data, i64 %mid, i32 0
  %mk_hit = load ptr, ptr %p_mk_hit, align 8
  %fkh = call i64 @val_hash(ptr %mk_hit)
  %fold_vh = call i64 @val_hash(ptr %old_v)
  %fnew_vh = call i64 @val_hash(ptr %new_val)
  %fold_p = call i64 @hash_combine(i64 %fkh, i64 %fold_vh)
  %fold_ph = call i64 @hash_mix64(i64 %fold_p)
  %fnew_p = call i64 @hash_combine(i64 %fkh, i64 %fnew_vh)
  %fnew_ph = call i64 @hash_mix64(i64 %fnew_p)
  %p_fold_sum = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 4
  %fold_sum = load i64, ptr %p_fold_sum, align 8
  %fsum_sub = sub i64 %fold_sum, %fold_ph
  %fnew_sum = add i64 %fsum_sub, %fnew_ph
  %fh1 = call i64 @hash_combine(i64 %len, i64 %fnew_sum)
  %fh2 = call i64 @hash_combine(i64 6000011, i64 %fh1)
  %p_nfb = getelementptr inbounds %Val, ptr %res, i32 0, i32 4
  store i64 %fnew_sum, ptr %p_nfb, align 8
  %p_nfh = getelementptr inbounds %Val, ptr %res, i32 0, i32 2
  store i64 %fh2, ptr %p_nfh, align 8
  %p_fnvfl = getelementptr inbounds %Val, ptr %new_val, i32 0, i32 1
  %fnvfl = load i32, ptr %p_fnvfl, align 4
  %ffl_or = or i32 %ffl, %fnvfl
  %ffl_m = and i32 %ffl_or, 4
  %ffl_out = or i32 3, %ffl_m
  %p_nffl = getelementptr inbounds %Val, ptr %res, i32 0, i32 1
  store i32 %ffl_out, ptr %p_nffl, align 4
  br label %kv_done

kv_done:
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
  %res_n = icmp eq ptr %res, null
  br i1 %res_n, label %concat_oom, label %concat_init
concat_init:
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 5, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %tot, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %buf, ptr %p_rd, align 8
  ret ptr %res
concat_oom:
  ret ptr null
}

; Append(seq, elem)
define ptr @val_seq_append(ptr %arena, ptr %seq, ptr %elem) {
entry:
  %p_len = getelementptr inbounds %Val, ptr %seq, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %nlen = add i64 %len, 1
  %bytes = shl i64 %nlen, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %buf_n = icmp eq ptr %buf, null
  br i1 %buf_n, label %app_oom, label %chk_old

chk_old:
  %has_old = icmp sgt i64 %len, 0
  br i1 %has_old, label %cp_old, label %put_new

cp_old:
  %p_data = getelementptr inbounds %Val, ptr %seq, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %data_nn = icmp ne ptr %data, null
  br i1 %data_nn, label %do_cp_old, label %put_new

do_cp_old:
  %ob = shl i64 %len, 3
  call ptr @rt_memcpy(ptr %buf, ptr %data, i64 %ob)
  br label %put_new

put_new:
  %p_last = getelementptr inbounds ptr, ptr %buf, i64 %len
  store ptr %elem, ptr %p_last, align 8
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %res_n = icmp eq ptr %res, null
  br i1 %res_n, label %app_oom, label %app_init

app_init:
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 5, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %nlen, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %buf, ptr %p_rd, align 8
  ret ptr %res

app_oom:
  ret ptr null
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
    i32 9, label %p_lazy
    i32 10, label %p_lazy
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

p_lazy:
  call void @io_write_cstr(i32 %fd, ptr @.str_lazy_val)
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
  %p_sused = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %s_saved = load i64, ptr %p_sused, align 8
  %sbytes = shl i64 %slen, 3
  %sbuf = call ptr @arena_alloc(ptr %arena, i64 %sbytes)
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %sdata = load ptr, ptr %p_sdata, align 8
  br label %ps_loop

ps_loop:
  %si = phi i64 [ 0, %ps_alloc ], [ %si_n, %ps_body ]
  %schg = phi i1 [ false, %ps_alloc ], [ %schg_n, %ps_body ]
  %smore = icmp slt i64 %si, %slen
  br i1 %smore, label %ps_body, label %ps_done

ps_body:
  %p_sel = getelementptr inbounds ptr, ptr %sdata, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  %pel = call ptr @val_permute(ptr %arena, ptr %sel, ptr %perm_func)
  %el_diff = icmp ne ptr %pel, %sel
  %schg_n = or i1 %schg, %el_diff
  %p_sdst = getelementptr inbounds ptr, ptr %sbuf, i64 %si
  store ptr %pel, ptr %p_sdst, align 8
  %si_n = add i64 %si, 1
  br label %ps_loop

ps_done:
  br i1 %schg, label %ps_make, label %ps_unchanged

ps_unchanged:
  store i64 %s_saved, ptr %p_sused, align 8
  ret ptr %v

ps_make:
  %snew = call ptr @val_make_set(ptr %arena, ptr %sbuf, i64 %slen)
  ret ptr %snew

perm_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %qe = icmp sle i64 %qlen, 0
  br i1 %qe, label %ret_orig, label %pq_alloc

pq_alloc:
  %p_qused = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %q_saved = load i64, ptr %p_qused, align 8
  %qbytes = shl i64 %qlen, 3
  %qbuf = call ptr @arena_alloc(ptr %arena, i64 %qbytes)
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  br label %pq_loop

pq_loop:
  %qi = phi i64 [ 0, %pq_alloc ], [ %qi_n, %pq_body ]
  %qchg = phi i1 [ false, %pq_alloc ], [ %qchg_n, %pq_body ]
  %qmore = icmp slt i64 %qi, %qlen
  br i1 %qmore, label %pq_body, label %pq_done

pq_body:
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %qi
  %qel = load ptr, ptr %p_qel, align 8
  %pqel = call ptr @val_permute(ptr %arena, ptr %qel, ptr %perm_func)
  %qel_diff = icmp ne ptr %pqel, %qel
  %qchg_n = or i1 %qchg, %qel_diff
  %p_qdst = getelementptr inbounds ptr, ptr %qbuf, i64 %qi
  store ptr %pqel, ptr %p_qdst, align 8
  %qi_n = add i64 %qi, 1
  br label %pq_loop

pq_done:
  br i1 %qchg, label %pq_make, label %pq_unchanged

pq_unchanged:
  store i64 %q_saved, ptr %p_qused, align 8
  ret ptr %v

pq_make:
  %qnew = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_qt = getelementptr inbounds %Val, ptr %qnew, i32 0, i32 0
  store i32 5, ptr %p_qt, align 4
  %p_ql = getelementptr inbounds %Val, ptr %qnew, i32 0, i32 3
  store i64 %qlen, ptr %p_ql, align 8
  %p_qd = getelementptr inbounds %Val, ptr %qnew, i32 0, i32 5
  store ptr %qbuf, ptr %p_qd, align 8
  ret ptr %qnew

perm_rec:
  %p_rlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %re = icmp sle i64 %rlen, 0
  br i1 %re, label %ret_orig, label %pr_alloc

pr_alloc:
  %p_rused = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %r_saved = load i64, ptr %p_rused, align 8
  %rbytes = shl i64 %rlen, 4
  %rbuf = call ptr @arena_alloc(ptr %arena, i64 %rbytes)
  %p_rdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  br label %pr_loop

pr_loop:
  %ri = phi i64 [ 0, %pr_alloc ], [ %ri_n, %pr_body ]
  %rchg = phi i1 [ false, %pr_alloc ], [ %rchg_n, %pr_body ]
  %rmore = icmp slt i64 %ri, %rlen
  br i1 %rmore, label %pr_body, label %pr_done

pr_body:
  %p_rk = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 0
  %p_rv = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rk = load ptr, ptr %p_rk, align 8
  %rv = load ptr, ptr %p_rv, align 8
  %prv = call ptr @val_permute(ptr %arena, ptr %rv, ptr %perm_func)
  %rv_diff = icmp ne ptr %prv, %rv
  %rchg_n = or i1 %rchg, %rv_diff
  %p_drk = getelementptr inbounds %KVEntry, ptr %rbuf, i64 %ri, i32 0
  %p_drv = getelementptr inbounds %KVEntry, ptr %rbuf, i64 %ri, i32 1
  store ptr %rk, ptr %p_drk, align 8
  store ptr %prv, ptr %p_drv, align 8
  %ri_n = add i64 %ri, 1
  br label %pr_loop

pr_done:
  br i1 %rchg, label %pr_make, label %pr_unchanged

pr_unchanged:
  store i64 %r_saved, ptr %p_rused, align 8
  ret ptr %v

pr_make:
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
  %p_fused = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %f_saved = load i64, ptr %p_fused, align 8
  %fbytes = shl i64 %flen, 4
  %fbuf = call ptr @arena_alloc(ptr %arena, i64 %fbytes)
  %p_fdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  br label %pf_loop

pf_loop:
  %fi = phi i64 [ 0, %pf_alloc ], [ %fi_n, %pf_body ]
  %fkchg = phi i1 [ false, %pf_alloc ], [ %fkchg_n, %pf_body ]
  %fvchg = phi i1 [ false, %pf_alloc ], [ %fvchg_n, %pf_body ]
  %fmore = icmp slt i64 %fi, %flen
  br i1 %fmore, label %pf_body, label %pf_done

pf_body:
  %p_fk = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %p_fk, align 8
  %fv = load ptr, ptr %p_fv, align 8
  %pfk = call ptr @val_permute(ptr %arena, ptr %fk, ptr %perm_func)
  %pfv = call ptr @val_permute(ptr %arena, ptr %fv, ptr %perm_func)
  %fk_diff = icmp ne ptr %pfk, %fk
  %fv_diff = icmp ne ptr %pfv, %fv
  %fkchg_n = or i1 %fkchg, %fk_diff
  %fvchg_n = or i1 %fvchg, %fv_diff
  %p_dfk = getelementptr inbounds %KVEntry, ptr %fbuf, i64 %fi, i32 0
  %p_dfv = getelementptr inbounds %KVEntry, ptr %fbuf, i64 %fi, i32 1
  store ptr %pfk, ptr %p_dfk, align 8
  store ptr %pfv, ptr %p_dfv, align 8
  %fi_n = add i64 %fi, 1
  br label %pf_loop

pf_done:
  %fany = or i1 %fkchg, %fvchg
  br i1 %fany, label %pf_check_sort, label %pf_unchanged

pf_unchanged:
  store i64 %f_saved, ptr %p_fused, align 8
  ret ptr %v

pf_check_sort:
  br i1 %fkchg, label %pf_sort, label %pf_nosort

pf_sort:
  call void @sort_kv(ptr %fbuf, i64 %flen)
  br label %pf_nosort

pf_nosort:
  %fnew = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_ft = getelementptr inbounds %Val, ptr %fnew, i32 0, i32 0
  store i32 7, ptr %p_ft, align 4
  %p_fl = getelementptr inbounds %Val, ptr %fnew, i32 0, i32 3
  store i64 %flen, ptr %p_fl, align 8
  %p_fd = getelementptr inbounds %Val, ptr %fnew, i32 0, i32 5
  store ptr %fbuf, ptr %p_fd, align 8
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

; =============================================================================
; 8. Arena Deep-Copy Helpers (@val_deep_copy, @state_deep_copy)
; =============================================================================
; Copies a %Val (or %State) from a transient scratch arena into a persistent
; target arena (%arena), reusing static bool/small-int globals and preserving
; cached 64-bit hashes and canonical sort orders without re-sorting.

define ptr @val_deep_copy(ptr %arena, ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_null, label %dispatch

ret_null:
  ret ptr null

dispatch:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %copy_scalar [
    i32 0, label %copy_bool
    i32 1, label %copy_int
    i32 2, label %copy_str
    i32 3, label %copy_model
    i32 4, label %copy_arr
    i32 5, label %copy_arr
    i32 6, label %copy_rec
    i32 7, label %copy_kv
    i32 9, label %ret_orig_dc
    i32 10, label %ret_orig_dc
  ]

ret_orig_dc:
  ret ptr %v

copy_bool:
  %p_ba = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ba = load i64, ptr %p_ba, align 8
  %bres = call ptr @val_make_bool(ptr %arena, i64 %ba)
  ret ptr %bres

copy_int:
  %p_ia = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  %ge_lo = icmp sge i64 %ia, -16
  %le_hi = icmp sle i64 %ia, 127
  %in_small = and i1 %ge_lo, %le_hi
  br i1 %in_small, label %copy_small_int, label %copy_scalar

copy_small_int:
  %sres = call ptr @val_make_int(ptr %arena, i64 %ia)
  ret ptr %sres

copy_str:
  %p_sa = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %sa = load i64, ptr %p_sa, align 8
  %s_in = icmp ult i64 %sa, 1024
  br i1 %s_in, label %copy_str_pool, label %copy_scalar
copy_str_pool:
  %sa32 = trunc i64 %sa to i32
  %sp = call ptr @val_make_str(ptr %arena, i32 %sa32)
  ret ptr %sp

copy_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma = load i64, ptr %p_ma, align 8
  %m_in = icmp ult i64 %ma, 1024
  br i1 %m_in, label %copy_model_pool, label %copy_scalar
copy_model_pool:
  %ma32 = trunc i64 %ma to i32
  %mp = call ptr @val_make_model(ptr %arena, i32 %ma32)
  ret ptr %mp

copy_rec:
  ; Share hash-consed immutable records living in @G_REC_POOL with 0 copy
  %rpool = load ptr, ptr @G_REC_POOL, align 8
  %has_rp = icmp ne ptr %rpool, null
  br i1 %has_rp, label %check_rp, label %copy_kv
check_rp:
  %va_r = ptrtoint ptr %v to i64
  %rp_b = ptrtoint ptr %rpool to i64
  %rp_e = add i64 %rp_b, 134217728
  %r_ge = icmp uge i64 %va_r, %rp_b
  %r_lt = icmp ult i64 %va_r, %rp_e
  %in_rp = and i1 %r_ge, %r_lt
  br i1 %in_rp, label %ret_shared_rec, label %copy_kv
ret_shared_rec:
  ret ptr %v

; VAL_STR (2), VAL_MODEL (3), VAL_INTERVAL (8), and large VAL_INT (1)
copy_scalar:
  %dst_s = call ptr @arena_alloc(ptr %arena, i64 40)
  %ds_n = icmp eq ptr %dst_s, null
  br i1 %ds_n, label %dc_oom, label %cs_ok
cs_ok:
  call ptr @rt_memcpy(ptr %dst_s, ptr %v, i64 40)
  ret ptr %dst_s

; VAL_SET (4) and VAL_SEQ (5)
copy_arr:
  %p_alen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %alen = load i64, ptr %p_alen, align 8
  %a_empty = icmp sle i64 %alen, 0
  br i1 %a_empty, label %arr_empty, label %arr_alloc_hdr

arr_empty:
  %is_set_e = icmp eq i32 %tag, 4
  %emp_s = select i1 %is_set_e, ptr @G_EMPTY_SET, ptr @G_EMPTY_SEQ
  ret ptr %emp_s

arr_alloc_hdr:
  %dst_a = call ptr @arena_alloc(ptr %arena, i64 40)
  %da_n = icmp eq ptr %dst_a, null
  br i1 %da_n, label %dc_oom, label %ca_ok
ca_ok:
  call ptr @rt_memcpy(ptr %dst_a, ptr %v, i64 40)
  br label %arr_alloc

arr_alloc:
  %abytes = shl i64 %alen, 3
  %abuf = call ptr @arena_alloc(ptr %arena, i64 %abytes)
  %ab_n = icmp eq ptr %abuf, null
  br i1 %ab_n, label %dc_oom, label %arr_prep
arr_prep:
  %p_adata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %adata = load ptr, ptr %p_adata, align 8
  br label %arr_loop

arr_loop:
  %ai = phi i64 [ 0, %arr_prep ], [ %ai_n, %arr_store ]
  %amore = icmp slt i64 %ai, %alen
  br i1 %amore, label %arr_body, label %arr_done

arr_body:
  %p_ael = getelementptr inbounds ptr, ptr %adata, i64 %ai
  %ael = load ptr, ptr %p_ael, align 8
  %cel = call ptr @val_deep_copy(ptr %arena, ptr %ael)
  %ael_nn = icmp ne ptr %ael, null
  %cel_n = icmp eq ptr %cel, null
  %cel_oom = and i1 %ael_nn, %cel_n
  br i1 %cel_oom, label %dc_oom, label %arr_store
arr_store:
  %p_adst = getelementptr inbounds ptr, ptr %abuf, i64 %ai
  store ptr %cel, ptr %p_adst, align 8
  %ai_n = add i64 %ai, 1
  br label %arr_loop

arr_done:
  %p_ad_out = getelementptr inbounds %Val, ptr %dst_a, i32 0, i32 5
  store ptr %abuf, ptr %p_ad_out, align 8
  ret ptr %dst_a

; VAL_RECORD (6) and VAL_FUNC (7)
copy_kv:
  %dst_k = call ptr @arena_alloc(ptr %arena, i64 40)
  %dk_n = icmp eq ptr %dst_k, null
  br i1 %dk_n, label %dc_oom, label %ck_ok
ck_ok:
  call ptr @rt_memcpy(ptr %dst_k, ptr %v, i64 40)
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %k_empty = icmp sle i64 %klen, 0
  br i1 %k_empty, label %kv_empty, label %kv_alloc

kv_empty:
  %p_kd_z = getelementptr inbounds %Val, ptr %dst_k, i32 0, i32 5
  store ptr null, ptr %p_kd_z, align 8
  ret ptr %dst_k

kv_alloc:
  %kbytes = shl i64 %klen, 4
  %kbuf = call ptr @arena_alloc(ptr %arena, i64 %kbytes)
  %kb_n = icmp eq ptr %kbuf, null
  br i1 %kb_n, label %dc_oom, label %kv_prep
kv_prep:
  %p_kdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %kdata = load ptr, ptr %p_kdata, align 8
  br label %kv_loop

kv_loop:
  %ki = phi i64 [ 0, %kv_prep ], [ %ki_n, %kv_store ]
  %kmore = icmp slt i64 %ki, %klen
  br i1 %kmore, label %kv_body, label %kv_done

kv_body:
  %p_kk = getelementptr inbounds %KVEntry, ptr %kdata, i64 %ki, i32 0
  %p_kv = getelementptr inbounds %KVEntry, ptr %kdata, i64 %ki, i32 1
  %kk = load ptr, ptr %p_kk, align 8
  %kv = load ptr, ptr %p_kv, align 8
  %ckk = call ptr @val_deep_copy(ptr %arena, ptr %kk)
  %ckv = call ptr @val_deep_copy(ptr %arena, ptr %kv)
  %kk_nn = icmp ne ptr %kk, null
  %ckk_n = icmp eq ptr %ckk, null
  %kk_oom = and i1 %kk_nn, %ckk_n
  %kv_nn = icmp ne ptr %kv, null
  %ckv_n = icmp eq ptr %ckv, null
  %kv_oom = and i1 %kv_nn, %ckv_n
  %k_any_oom = or i1 %kk_oom, %kv_oom
  br i1 %k_any_oom, label %dc_oom, label %kv_store
kv_store:
  %p_dkk = getelementptr inbounds %KVEntry, ptr %kbuf, i64 %ki, i32 0
  %p_dkv = getelementptr inbounds %KVEntry, ptr %kbuf, i64 %ki, i32 1
  store ptr %ckk, ptr %p_dkk, align 8
  store ptr %ckv, ptr %p_dkv, align 8
  %ki_n = add i64 %ki, 1
  br label %kv_loop

kv_done:
  %p_kd_out = getelementptr inbounds %Val, ptr %dst_k, i32 0, i32 5
  store ptr %kbuf, ptr %p_kd_out, align 8
  ret ptr %dst_k

dc_oom:
  ret ptr null
}

define ptr @state_deep_copy(ptr %arena, ptr %st) {
entry:
  %is_null = icmp eq ptr %st, null
  br i1 %is_null, label %ret_null, label %alloc_st

ret_null:
  ret ptr null

alloc_st:
  %dst = call ptr @arena_alloc(ptr %arena, i64 32)
  %dst_n = icmp eq ptr %dst, null
  br i1 %dst_n, label %ret_null, label %st_ok
st_ok:
  call ptr @rt_memcpy(ptr %dst, ptr %st, i64 32)
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %has_vars = icmp sgt i64 %nv, 0
  br i1 %has_vars, label %alloc_vals, label %no_vars

no_vars:
  %p_dv_z = getelementptr inbounds %State, ptr %dst, i32 0, i32 0
  store ptr null, ptr %p_dv_z, align 8
  ret ptr %dst

alloc_vals:
  %bytes = shl i64 %nv, 3
  %vbuf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %vb_n = icmp eq ptr %vbuf, null
  br i1 %vb_n, label %ret_null, label %vals_prep
vals_prep:
  %p_svals = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %svals = load ptr, ptr %p_svals, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %vals_prep ], [ %i_n, %st_store ]
  %more = icmp slt i64 %i, %nv
  br i1 %more, label %body, label %done

body:
  %p_sv = getelementptr inbounds ptr, ptr %svals, i64 %i
  %sv = load ptr, ptr %p_sv, align 8
  %cv = call ptr @val_deep_copy(ptr %arena, ptr %sv)
  %sv_nn = icmp ne ptr %sv, null
  %cv_n = icmp eq ptr %cv, null
  %sv_oom = and i1 %sv_nn, %cv_n
  br i1 %sv_oom, label %ret_null, label %st_store
st_store:
  %p_dv = getelementptr inbounds ptr, ptr %vbuf, i64 %i
  store ptr %cv, ptr %p_dv, align 8
  %i_n = add i64 %i, 1
  br label %loop

done:
  %p_dv_out = getelementptr inbounds %State, ptr %dst, i32 0, i32 0
  store ptr %vbuf, ptr %p_dv_out, align 8
  ret ptr %dst
}

; =============================================================================
; 9. Zero-Allocation Symmetry Fingerprinting & Fast Single-Element Set Insert
; =============================================================================

; Zero-allocation in-place commutative symmetry hash via flat sym_id LUT.
; %lut is an i32[%lut_len] array where lut[sym_id] == target_sym_id (0 = identity).
define i64 @val_hash_permuted(ptr %v, ptr %lut, i32 %lut_len) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_zero, label %dispatch

ret_zero:
  ret i64 0

dispatch:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %use_cached [
    i32 2, label %hp_str
    i32 3, label %hp_model
    i32 4, label %hp_set
    i32 5, label %hp_seq
    i32 6, label %hp_rec
    i32 7, label %hp_func
  ]

use_cached:
  %hc = call i64 @val_hash(ptr %v)
  ret i64 %hc

hp_str:
  %p_sa = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %sa64 = load i64, ptr %p_sa, align 8
  %sa32 = trunc i64 %sa64 to i32
  %s_ge0 = icmp sge i32 %sa32, 0
  %s_lt = icmp slt i32 %sa32, %lut_len
  %s_in = and i1 %s_ge0, %s_lt
  br i1 %s_in, label %hp_str_lut, label %use_cached

hp_str_lut:
  %s_idx = zext i32 %sa32 to i64
  %p_sl = getelementptr inbounds i32, ptr %lut, i64 %s_idx
  %s_mapped = load i32, ptr %p_sl, align 4
  %s_is_id = icmp eq i32 %s_mapped, 0
  br i1 %s_is_id, label %use_cached, label %hp_str_hash

hp_str_hash:
  %slen_p = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %s_mapped, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  %shb = call i64 @hash_bytes(ptr %sptr, i64 %slen)
  %hs0 = call i64 @hash_combine(i64 3000017, i64 %shb)
  ret i64 %hs0

hp_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma64 = load i64, ptr %p_ma, align 8
  %ma32 = trunc i64 %ma64 to i32
  %m_ge0 = icmp sge i32 %ma32, 0
  %m_lt = icmp slt i32 %ma32, %lut_len
  %m_in = and i1 %m_ge0, %m_lt
  br i1 %m_in, label %hp_model_lut, label %use_cached

hp_model_lut:
  %m_idx = zext i32 %ma32 to i64
  %p_ml = getelementptr inbounds i32, ptr %lut, i64 %m_idx
  %m_mapped = load i32, ptr %p_ml, align 4
  %m_is_id = icmp eq i32 %m_mapped, 0
  br i1 %m_is_id, label %use_cached, label %hp_model_hash

hp_model_hash:
  %mlen_p = alloca i64, align 8
  %mptr = call ptr @intern_get_str(i32 %m_mapped, ptr %mlen_p)
  %mlen = load i64, ptr %mlen_p, align 8
  %mhb = call i64 @hash_bytes(ptr %mptr, i64 %mlen)
  %hm0 = call i64 @hash_combine(i64 4000037, i64 %mhb)
  ret i64 %hm0

hp_set:
  %p_slen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %set_n = load i64, ptr %p_slen, align 8
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %set_data = load ptr, ptr %p_sdata, align 8
  br label %hp_set_loop

hp_set_loop:
  %si = phi i64 [ 0, %hp_set ], [ %si_n, %hp_set_body ]
  %ssum = phi i64 [ 0, %hp_set ], [ %ssum2, %hp_set_body ]
  %smore = icmp slt i64 %si, %set_n
  br i1 %smore, label %hp_set_body, label %hp_set_fin

hp_set_body:
  %p_sel = getelementptr inbounds ptr, ptr %set_data, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  %eh = call i64 @val_hash_permuted(ptr %sel, ptr %lut, i32 %lut_len)
  %emh = call i64 @hash_mix64(i64 %eh)
  %ssum2 = add i64 %ssum, %emh
  %si_n = add i64 %si, 1
  br label %hp_set_loop

hp_set_fin:
  %sf1 = call i64 @hash_combine(i64 %set_n, i64 %ssum)
  %sf2 = call i64 @hash_combine(i64 5000011, i64 %sf1)
  ret i64 %sf2

hp_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  br label %hp_seq_loop

hp_seq_loop:
  %qi = phi i64 [ 0, %hp_seq ], [ %qi_n, %hp_seq_body ]
  %qsum = phi i64 [ 0, %hp_seq ], [ %qsum2, %hp_seq_body ]
  %qmore = icmp slt i64 %qi, %qlen
  br i1 %qmore, label %hp_seq_body, label %hp_seq_fin

hp_seq_body:
  %k_idx1 = add i64 %qi, 1
  %k_m = call i64 @hash_mix64(i64 %k_idx1)
  %k_h = call i64 @hash_combine(i64 2000003, i64 %k_m)
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %qi
  %qel = load ptr, ptr %p_qel, align 8
  %qv_h = call i64 @val_hash_permuted(ptr %qel, ptr %lut, i32 %lut_len)
  %qpair = call i64 @hash_combine(i64 %k_h, i64 %qv_h)
  %qph = call i64 @hash_mix64(i64 %qpair)
  %qsum2 = add i64 %qsum, %qph
  %qi_n = add i64 %qi, 1
  br label %hp_seq_loop

hp_seq_fin:
  %qf1 = call i64 @hash_combine(i64 %qlen, i64 %qsum)
  %qf2 = call i64 @hash_combine(i64 6000011, i64 %qf1)
  ret i64 %qf2

hp_rec:
  %p_rlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %p_rdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  br label %hp_rec_loop

hp_rec_loop:
  %ri = phi i64 [ 0, %hp_rec ], [ %ri_n, %hp_rec_body ]
  %rsum = phi i64 [ 0, %hp_rec ], [ %rsum2, %hp_rec_body ]
  %rmore = icmp slt i64 %ri, %rlen
  br i1 %rmore, label %hp_rec_body, label %hp_rec_fin

hp_rec_body:
  %p_rk = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 0
  %p_rv = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rk = load ptr, ptr %p_rk, align 8
  %rv = load ptr, ptr %p_rv, align 8
  ; Record field keys are never permuted
  %rk_h = call i64 @val_hash(ptr %rk)
  %rv_h = call i64 @val_hash_permuted(ptr %rv, ptr %lut, i32 %lut_len)
  %rpair = call i64 @hash_combine(i64 %rk_h, i64 %rv_h)
  %rph = call i64 @hash_mix64(i64 %rpair)
  %rsum2 = add i64 %rsum, %rph
  %ri_n = add i64 %ri, 1
  br label %hp_rec_loop

hp_rec_fin:
  %rf1 = call i64 @hash_combine(i64 %rlen, i64 %rsum)
  %rf2 = call i64 @hash_combine(i64 6000011, i64 %rf1)
  ret i64 %rf2

hp_func:
  %p_flen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %flen = load i64, ptr %p_flen, align 8
  %p_fdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  br label %hp_func_loop

hp_func_loop:
  %fi = phi i64 [ 0, %hp_func ], [ %fi_n, %hp_func_body ]
  %fsum = phi i64 [ 0, %hp_func ], [ %fsum2, %hp_func_body ]
  %fmore = icmp slt i64 %fi, %flen
  br i1 %fmore, label %hp_func_body, label %hp_func_fin

hp_func_body:
  %p_fk = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %p_fk, align 8
  %fv = load ptr, ptr %p_fv, align 8
  %fk_h = call i64 @val_hash_permuted(ptr %fk, ptr %lut, i32 %lut_len)
  %fv_h = call i64 @val_hash_permuted(ptr %fv, ptr %lut, i32 %lut_len)
  %fpair = call i64 @hash_combine(i64 %fk_h, i64 %fv_h)
  %fph = call i64 @hash_mix64(i64 %fpair)
  %fsum2 = add i64 %fsum, %fph
  %fi_n = add i64 %fi, 1
  br label %hp_func_loop

hp_func_fin:
  %ff1 = call i64 @hash_combine(i64 %flen, i64 %fsum)
  %ff2 = call i64 @hash_combine(i64 6000011, i64 %ff1)
  ret i64 %ff2
}

; Zero-allocation in-place symmetry state fingerprint via flat sym_id LUT.
define i64 @state_fp_permuted(ptr %st, ptr %lut, i32 %lut_len) {
entry:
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
  %vh = call i64 @val_hash_permuted(ptr %v, ptr %lut, i32 %lut_len)
  %acc2 = call i64 @hash_combine(i64 %acc, i64 %vh)
  %i_n = add i64 %i, 1
  br label %loop

done:
  ret i64 %acc
}

; Fast single-element set insert: S \cup {elem_v}
; For VAL_SET: binary search -> if present return set_v (0 allocs);
; if absent, O(n) memcpy prefix/suffix around insertion point (0 sorting, 0 singleton alloc).
; For VAL_INTERVAL: O(1) contains check -> fallback to @val_set_union.
define ptr @val_set_insert_one(ptr %arena, ptr %set_v, ptr %elem_v) {
entry:
  %p_tag = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %set_search_init, label %fallback_intv

fallback_intv:
  %in_intv = call i32 @val_set_contains(ptr %set_v, ptr %elem_v)
  %already = icmp ne i32 %in_intv, 0
  br i1 %already, label %ret_orig, label %do_union

do_union:
  %tmp_el = alloca ptr, align 8
  store ptr %elem_v, ptr %tmp_el, align 8
  %single = call ptr @val_make_set(ptr %arena, ptr %tmp_el, i64 1)
  %ures = call ptr @val_set_union(ptr %arena, ptr %set_v, ptr %single)
  ret ptr %ures

set_search_init:
  %p_len = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %s_nonempty = icmp sgt i64 %len, 0
  br i1 %s_nonempty, label %check_int_ins, label %bs_loop

check_int_ins:
  %p_et = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 0
  %et = load i32, ptr %p_et, align 4
  %e_is_int = icmp eq i32 %et, 1
  br i1 %e_is_int, label %check_int_dom, label %check_sym_hit

check_int_dom:
  %el0 = load ptr, ptr %data, align 8
  %p_t0 = getelementptr inbounds %Val, ptr %el0, i32 0, i32 0
  %t0 = load i32, ptr %p_t0, align 4
  %last_i = sub i64 %len, 1
  %p_ell = getelementptr inbounds ptr, ptr %data, i64 %last_i
  %ell = load ptr, ptr %p_ell, align 8
  %p_tl = getelementptr inbounds %Val, ptr %ell, i32 0, i32 0
  %tl = load i32, ptr %p_tl, align 4
  %i0_ok = icmp eq i32 %t0, 1
  %il_ok = icmp eq i32 %tl, 1
  %all_int = and i1 %i0_ok, %il_ok
  br i1 %all_int, label %int_lb_init, label %bs_loop

int_lb_init:
  %p_ea = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %ea = load i64, ptr %p_ea, align 8
  br label %int_lb_loop

int_lb_loop:
  %ilo = phi i64 [ 0, %int_lb_init ], [ %ilo_n, %int_lb_step ]
  %ihi = phi i64 [ %len, %int_lb_init ], [ %ihi_n, %int_lb_step ]
  %iok = icmp slt i64 %ilo, %ihi
  br i1 %iok, label %int_lb_body, label %insert_at_lo

int_lb_body:
  %isum = add i64 %ilo, %ihi
  %imid = ashr i64 %isum, 1
  %p_im = getelementptr inbounds ptr, ptr %data, i64 %imid
  %im = load ptr, ptr %p_im, align 8
  %p_ima = getelementptr inbounds %Val, ptr %im, i32 0, i32 3
  %ima = load i64, ptr %p_ima, align 8
  %ieq = icmp eq i64 %ima, %ea
  br i1 %ieq, label %ret_orig, label %int_lb_step

int_lb_step:
  %ilt = icmp slt i64 %ima, %ea
  %imid_p1 = add i64 %imid, 1
  %ilo_n = select i1 %ilt, i64 %imid_p1, i64 %ilo
  %ihi_n = select i1 %ilt, i64 %ihi, i64 %imid
  br label %int_lb_loop

; Fast presence check for small (<=16) VAL_STR / VAL_MODEL sets (0 @val_cmp on duplicate!)
check_sym_hit:
  %is_str = icmp eq i32 %et, 2
  %is_mod = icmp eq i32 %et, 3
  %is_sym = or i1 %is_str, %is_mod
  %small_n = icmp sle i64 %len, 16
  %do_scan = and i1 %is_sym, %small_n
  br i1 %do_scan, label %sym_pre_init, label %bs_loop

sym_pre_init:
  %p_sea = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %sea = load i64, ptr %p_sea, align 8
  br label %sym_pre_loop

sym_pre_loop:
  %si = phi i64 [ 0, %sym_pre_init ], [ %si_n, %sym_pre_next ]
  %smore = icmp slt i64 %si, %len
  br i1 %smore, label %sym_pre_body, label %bs_loop

sym_pre_body:
  %p_sel = getelementptr inbounds ptr, ptr %data, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  %p_st = getelementptr inbounds %Val, ptr %sel, i32 0, i32 0
  %st = load i32, ptr %p_st, align 4
  %st_ok = icmp eq i32 %st, %et
  br i1 %st_ok, label %sym_pre_a, label %sym_pre_next

sym_pre_a:
  %p_sa = getelementptr inbounds %Val, ptr %sel, i32 0, i32 3
  %sa = load i64, ptr %p_sa, align 8
  %sa_ok = icmp eq i64 %sa, %sea
  br i1 %sa_ok, label %ret_orig, label %sym_pre_next

sym_pre_next:
  %si_n = add i64 %si, 1
  br label %sym_pre_loop

; Lower-bound binary search in [lo, hi)
bs_loop:
  %lo_bs = phi i64 [ 0, %set_search_init ], [ 0, %check_int_dom ], [ 0, %check_sym_hit ], [ 0, %sym_pre_loop ], [ %lo_n, %bs_step ]
  %hi = phi i64 [ %len, %set_search_init ], [ %len, %check_int_dom ], [ %len, %check_sym_hit ], [ %len, %sym_pre_loop ], [ %hi_n, %bs_step ]
  %ok = icmp slt i64 %lo_bs, %hi
  br i1 %ok, label %bs_body, label %insert_at_lo

bs_body:
  %sum = add i64 %lo_bs, %hi
  %mid = ashr i64 %sum, 1
  %p_mid = getelementptr inbounds ptr, ptr %data, i64 %mid
  %v_mid = load ptr, ptr %p_mid, align 8
  %cmp = call i32 @val_cmp(ptr %v_mid, ptr %elem_v)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %ret_orig, label %bs_step

bs_step:
  %lt = icmp slt i32 %cmp, 0
  %mid_p1 = add i64 %mid, 1
  %lo_n = select i1 %lt, i64 %mid_p1, i64 %lo_bs
  %hi_n = select i1 %lt, i64 %hi, i64 %mid
  br label %bs_loop

insert_at_lo:
  %lo = phi i64 [ %ilo, %int_lb_loop ], [ %lo_bs, %bs_loop ]
  %ins_ce = load i32, ptr @g_val_cmp_err, align 4
  %ins_has_ce = icmp ne i32 %ins_ce, 0
  br i1 %ins_has_ce, label %ins_ret_null, label %ins_alloc

ins_ret_null:
  ret ptr null

ins_alloc:
  %new_len = add i64 %len, 1
  %bytes = shl i64 %new_len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %has_pre = icmp sgt i64 %lo, 0
  br i1 %has_pre, label %cp_pre, label %put_elem

cp_pre:
  %pre_bytes = shl i64 %lo, 3
  call ptr @rt_memcpy(ptr %buf, ptr %data, i64 %pre_bytes)
  br label %put_elem

put_elem:
  %p_ins = getelementptr inbounds ptr, ptr %buf, i64 %lo
  store ptr %elem_v, ptr %p_ins, align 8
  %rem = sub i64 %len, %lo
  %has_suf = icmp sgt i64 %rem, 0
  br i1 %has_suf, label %cp_suf, label %make_val

cp_suf:
  %suf_bytes = shl i64 %rem, 3
  %src_suf = getelementptr inbounds ptr, ptr %data, i64 %lo
  %lo_p1 = add i64 %lo, 1
  %dst_suf = getelementptr inbounds ptr, ptr %buf, i64 %lo_p1
  call ptr @rt_memcpy(ptr %dst_suf, ptr %src_suf, i64 %suf_bytes)
  br label %make_val

make_val:
  %res = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_rt = getelementptr inbounds %Val, ptr %res, i32 0, i32 0
  store i32 4, ptr %p_rt, align 4
  %p_rl = getelementptr inbounds %Val, ptr %res, i32 0, i32 3
  store i64 %new_len, ptr %p_rl, align 8
  %p_rd = getelementptr inbounds %Val, ptr %res, i32 0, i32 5
  store ptr %buf, ptr %p_rd, align 8
  ; O(1) incremental hash + HAS_MODEL propagation if set_v was already hashed
  %p_sfl = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 1
  %sfl = load i32, ptr %p_sfl, align 4
  %s_hashed = and i32 %sfl, 1
  %do_sinc = icmp ne i32 %s_hashed, 0
  br i1 %do_sinc, label %inc_set_hash, label %ret_res

inc_set_hash:
  %eh = call i64 @val_hash(ptr %elem_v)
  %emh = call i64 @hash_mix64(i64 %eh)
  %p_old_sum = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 4
  %old_sum = load i64, ptr %p_old_sum, align 8
  %new_sum = add i64 %old_sum, %emh
  %sh1 = call i64 @hash_combine(i64 %new_len, i64 %new_sum)
  %sh2 = call i64 @hash_combine(i64 5000011, i64 %sh1)
  %p_rb = getelementptr inbounds %Val, ptr %res, i32 0, i32 4
  store i64 %new_sum, ptr %p_rb, align 8
  %p_rh = getelementptr inbounds %Val, ptr %res, i32 0, i32 2
  store i64 %sh2, ptr %p_rh, align 8
  %p_efl = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 1
  %efl = load i32, ptr %p_efl, align 4
  %fl_or = or i32 %sfl, %efl
  %fl_m = and i32 %fl_or, 4
  %fl_out = or i32 3, %fl_m
  %p_rfl = getelementptr inbounds %Val, ptr %res, i32 0, i32 1
  store i32 %fl_out, ptr %p_rfl, align 4
  br label %ret_res

ret_res:
  ret ptr %res

ret_orig:
  ret ptr %set_v
}

; =============================================================================
; 10. v3 Fast-Path Helpers: Presorted Set, Direct Record Sym Lookup,
;     and Pointer-Sharing Scratch Copy
; =============================================================================

; Creates a VAL_SET directly from an already-sorted, deduplicated %Val*[] array.
; Copies the %len pointers into %arena with 0 sorting and 0 deduplication.
define ptr @val_make_set_presorted(ptr %arena, ptr %items, i64 %len) {
entry:
  %is_empty = icmp sle i64 %len, 0
  br i1 %is_empty, label %ret_empty, label %alloc_v
ret_empty:
  ret ptr @G_EMPTY_SET
alloc_v:
  %v = call ptr @arena_alloc(ptr %arena, i64 40)
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  store i32 4, ptr %p_tag, align 4
  br label %do_copy

do_copy:
  %bytes = shl i64 %len, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  call ptr @rt_memcpy(ptr %buf, ptr %items, i64 %bytes)
  %sp_lfl = call i32 @val_scan_arr_lazy(ptr %buf, i64 %len)
  %p_spfl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  store i32 %sp_lfl, ptr %p_spfl, align 4
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  store i64 %len, ptr %p_a, align 8
  %p_data = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  store ptr %buf, ptr %p_data, align 8
  br label %done

done:
  ret ptr %v
}

; Direct sym_id record field lookup: r.field with 0 VAL_STR alloc and 0 val_cmp.
; Falls back to @val_func_apply if %rec is not a VAL_RECORD (e.g. VAL_FUNC).
define ptr @val_record_get_sym(ptr %rec, i32 %sym_id) {
entry:
  %is_null = icmp eq ptr %rec, null
  br i1 %is_null, label %ret_null, label %check_tag

check_tag:
  %p_tag = getelementptr inbounds %Val, ptr %rec, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_rec = icmp eq i32 %tag, 6
  br i1 %is_rec, label %scan_init, label %fallback

scan_init:
  %p_len = getelementptr inbounds %Val, ptr %rec, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %rec, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  %sym64 = zext i32 %sym_id to i64
  br label %scan_loop

scan_loop:
  %i = phi i64 [ 0, %scan_init ], [ %i_n, %scan_next ]
  %more = icmp slt i64 %i, %len
  br i1 %more, label %scan_body, label %ret_null

scan_body:
  %p_ek = getelementptr inbounds %KVEntry, ptr %data, i64 %i, i32 0
  %ek = load ptr, ptr %p_ek, align 8
  %p_ksym = getelementptr inbounds %Val, ptr %ek, i32 0, i32 3
  %ksym = load i64, ptr %p_ksym, align 8
  %hit = icmp eq i64 %ksym, %sym64
  br i1 %hit, label %found, label %scan_next

found:
  %p_ev = getelementptr inbounds %KVEntry, ptr %data, i64 %i, i32 1
  %ev = load ptr, ptr %p_ev, align 8
  ret ptr %ev

scan_next:
  %i_n = add i64 %i, 1
  br label %scan_loop

fallback:
  %kstack = alloca %Val, align 8
  %p_kt = getelementptr inbounds %Val, ptr %kstack, i32 0, i32 0
  store i32 2, ptr %p_kt, align 4
  %p_kf = getelementptr inbounds %Val, ptr %kstack, i32 0, i32 1
  store i32 0, ptr %p_kf, align 4
  %p_ka = getelementptr inbounds %Val, ptr %kstack, i32 0, i32 3
  %fb_sym64 = zext i32 %sym_id to i64
  store i64 %fb_sym64, ptr %p_ka, align 8
  %fres = call ptr @val_func_apply(ptr %rec, ptr %kstack)
  ret ptr %fres

ret_null:
  ret ptr null
}

; Pointer-sharing deep copy out of [scratch_base, scratch_end).
; Any %Val* outside [scratch_base, scratch_end) is immutable and already lives
; in state_arena, perm_arena, or static globals -> returned directly (0 alloc, 0 copy).
define ptr @val_deep_copy_shared(ptr %dst_arena, ptr %scratch_base, ptr %scratch_end, ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_orig, label %check_range

check_range:
  %va = ptrtoint ptr %v to i64
  %ba = ptrtoint ptr %scratch_base to i64
  %ea = ptrtoint ptr %scratch_end to i64
  %ge_b = icmp uge i64 %va, %ba
  %lt_e = icmp ult i64 %va, %ea
  %in_scratch = and i1 %ge_b, %lt_e
  br i1 %in_scratch, label %dispatch, label %ret_orig

ret_orig:
  ret ptr %v

dispatch:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %copy_scalar [
    i32 0, label %copy_bool
    i32 1, label %copy_int
    i32 2, label %copy_str
    i32 3, label %copy_model
    i32 4, label %copy_arr
    i32 5, label %copy_arr
    i32 6, label %copy_kv
    i32 7, label %copy_kv
    i32 9, label %ret_orig
    i32 10, label %ret_orig
  ]

copy_str:
  %p_sa = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %sa = load i64, ptr %p_sa, align 8
  %s_in = icmp ult i64 %sa, 1024
  br i1 %s_in, label %copy_str_pool, label %copy_scalar
copy_str_pool:
  %sa32 = trunc i64 %sa to i32
  %sp = call ptr @val_make_str(ptr %dst_arena, i32 %sa32)
  ret ptr %sp

copy_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma = load i64, ptr %p_ma, align 8
  %m_in = icmp ult i64 %ma, 1024
  br i1 %m_in, label %copy_model_pool, label %copy_scalar
copy_model_pool:
  %ma32 = trunc i64 %ma to i32
  %mp = call ptr @val_make_model(ptr %dst_arena, i32 %ma32)
  ret ptr %mp

copy_bool:
  %p_ba = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %bval = load i64, ptr %p_ba, align 8
  %bres = call ptr @val_make_bool(ptr %dst_arena, i64 %bval)
  ret ptr %bres

copy_int:
  %p_ia = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  %ge_lo = icmp sge i64 %ia, -16
  %le_hi = icmp sle i64 %ia, 127
  %in_small = and i1 %ge_lo, %le_hi
  br i1 %in_small, label %copy_small_int, label %copy_scalar

copy_small_int:
  %sres = call ptr @val_make_int(ptr %dst_arena, i64 %ia)
  ret ptr %sres

copy_scalar:
  %dst_s = call ptr @arena_alloc(ptr %dst_arena, i64 40)
  %dst_s_null = icmp eq ptr %dst_s, null
  br i1 %dst_s_null, label %copy_oom, label %copy_scalar_ok
copy_scalar_ok:
  call ptr @rt_memcpy(ptr %dst_s, ptr %v, i64 40)
  ret ptr %dst_s

copy_arr:
  %p_alen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %alen = load i64, ptr %p_alen, align 8
  %a_empty = icmp sle i64 %alen, 0
  br i1 %a_empty, label %arr_empty_sh, label %copy_arr_alloc
arr_empty_sh:
  %is_set_sh = icmp eq i32 %tag, 4
  %emp_sh = select i1 %is_set_sh, ptr @G_EMPTY_SET, ptr @G_EMPTY_SEQ
  ret ptr %emp_sh
copy_arr_alloc:
  %dst_a = call ptr @arena_alloc(ptr %dst_arena, i64 40)
  %dst_a_null = icmp eq ptr %dst_a, null
  br i1 %dst_a_null, label %copy_oom, label %copy_arr_header
copy_arr_header:
  call ptr @rt_memcpy(ptr %dst_a, ptr %v, i64 40)
  br label %arr_alloc

arr_alloc:
  %abytes = shl i64 %alen, 3
  %abuf = call ptr @arena_alloc(ptr %dst_arena, i64 %abytes)
  %abuf_null = icmp eq ptr %abuf, null
  br i1 %abuf_null, label %copy_oom, label %arr_copy_data
arr_copy_data:
  %p_adata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %adata = load ptr, ptr %p_adata, align 8
  %adata_null = icmp eq ptr %adata, null
  br i1 %adata_null, label %copy_oom, label %arr_loop

arr_loop:
  %ai = phi i64 [ 0, %arr_copy_data ], [ %ai_n, %arr_store_element ]
  %amore = icmp slt i64 %ai, %alen
  br i1 %amore, label %arr_body, label %arr_done

arr_body:
  %p_ael = getelementptr inbounds ptr, ptr %adata, i64 %ai
  %ael = load ptr, ptr %p_ael, align 8
  %cel = call ptr @val_deep_copy_shared(ptr %dst_arena, ptr %scratch_base, ptr %scratch_end, ptr %ael)
  %cel_null = icmp eq ptr %cel, null
  br i1 %cel_null, label %copy_oom, label %arr_store_element
arr_store_element:
  %p_adst = getelementptr inbounds ptr, ptr %abuf, i64 %ai
  store ptr %cel, ptr %p_adst, align 8
  %ai_n = add i64 %ai, 1
  br label %arr_loop

arr_done:
  %p_ad_out = getelementptr inbounds %Val, ptr %dst_a, i32 0, i32 5
  store ptr %abuf, ptr %p_ad_out, align 8
  ret ptr %dst_a

copy_kv:
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %k_empty = icmp sle i64 %klen, 0
  br i1 %k_empty, label %kv_empty, label %kv_alloc_hdr

kv_empty:
  %is_fn_e = icmp eq i32 %tag, 7
  br i1 %is_fn_e, label %kv_empty_fn, label %kv_empty_alloc
kv_empty_fn:
  ret ptr @G_EMPTY_FUNC
kv_empty_alloc:
  %dst_ke = call ptr @arena_alloc(ptr %dst_arena, i64 40)
  %dst_ke_n = icmp eq ptr %dst_ke, null
  br i1 %dst_ke_n, label %copy_oom, label %kv_empty_ok
kv_empty_ok:
  call ptr @rt_memcpy(ptr %dst_ke, ptr %v, i64 40)
  %p_kd_z = getelementptr inbounds %Val, ptr %dst_ke, i32 0, i32 5
  store ptr null, ptr %p_kd_z, align 8
  ret ptr %dst_ke

kv_alloc_hdr:
  %dst_k = call ptr @arena_alloc(ptr %dst_arena, i64 40)
  %dst_k_null = icmp eq ptr %dst_k, null
  br i1 %dst_k_null, label %copy_oom, label %copy_kv_header
copy_kv_header:
  call ptr @rt_memcpy(ptr %dst_k, ptr %v, i64 40)
  br label %kv_alloc

kv_alloc:
  %kbytes = shl i64 %klen, 4
  %kbuf = call ptr @arena_alloc(ptr %dst_arena, i64 %kbytes)
  %kbuf_null = icmp eq ptr %kbuf, null
  br i1 %kbuf_null, label %copy_oom, label %kv_copy_data
kv_copy_data:
  %p_kdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %kdata = load ptr, ptr %p_kdata, align 8
  %kdata_null = icmp eq ptr %kdata, null
  br i1 %kdata_null, label %copy_oom, label %kv_loop

kv_loop:
  %ki = phi i64 [ 0, %kv_copy_data ], [ %ki_n, %kv_store_entry ]
  %kmore = icmp slt i64 %ki, %klen
  br i1 %kmore, label %kv_body, label %kv_done

kv_body:
  %p_kk = getelementptr inbounds %KVEntry, ptr %kdata, i64 %ki, i32 0
  %p_kv = getelementptr inbounds %KVEntry, ptr %kdata, i64 %ki, i32 1
  %kk = load ptr, ptr %p_kk, align 8
  %kv = load ptr, ptr %p_kv, align 8
  %ckk = call ptr @val_deep_copy_shared(ptr %dst_arena, ptr %scratch_base, ptr %scratch_end, ptr %kk)
  %ckv = call ptr @val_deep_copy_shared(ptr %dst_arena, ptr %scratch_base, ptr %scratch_end, ptr %kv)
  %ckk_null = icmp eq ptr %ckk, null
  %ckv_null = icmp eq ptr %ckv, null
  %ck_null = or i1 %ckk_null, %ckv_null
  br i1 %ck_null, label %copy_oom, label %kv_store_entry
kv_store_entry:
  %p_dkk = getelementptr inbounds %KVEntry, ptr %kbuf, i64 %ki, i32 0
  %p_dkv = getelementptr inbounds %KVEntry, ptr %kbuf, i64 %ki, i32 1
  store ptr %ckk, ptr %p_dkk, align 8
  store ptr %ckv, ptr %p_dkv, align 8
  %ki_n = add i64 %ki, 1
  br label %kv_loop

kv_done:
  %p_kd_out = getelementptr inbounds %Val, ptr %dst_k, i32 0, i32 5
  store ptr %kbuf, ptr %p_kd_out, align 8
  ret ptr %dst_k

copy_oom:
  ret ptr null
}

define ptr @state_deep_copy_shared(ptr %dst_arena, ptr %scratch_arena, ptr %st) {
entry:
  %is_null = icmp eq ptr %st, null
  br i1 %is_null, label %ret_null, label %alloc_st

ret_null:
  ret ptr null

alloc_st:
  %p_sb = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 0
  %sbase = load ptr, ptr %p_sb, align 8
  %p_sc = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 2
  %scap = load i64, ptr %p_sc, align 8
  %send = getelementptr inbounds i8, ptr %sbase, i64 %scap

  %dst = call ptr @arena_alloc(ptr %dst_arena, i64 32)
  %dst_null = icmp eq ptr %dst, null
  br i1 %dst_null, label %ret_null, label %copy_state_header
copy_state_header:
  call ptr @rt_memcpy(ptr %dst, ptr %st, i64 32)
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %has_vars = icmp sgt i64 %nv, 0
  br i1 %has_vars, label %alloc_vals, label %no_vars

no_vars:
  %p_dv_z = getelementptr inbounds %State, ptr %dst, i32 0, i32 0
  store ptr null, ptr %p_dv_z, align 8
  ret ptr %dst

alloc_vals:
  %bytes = shl i64 %nv, 3
  %vbuf = call ptr @arena_alloc(ptr %dst_arena, i64 %bytes)
  %vbuf_null = icmp eq ptr %vbuf, null
  br i1 %vbuf_null, label %ret_null, label %copy_state_values
copy_state_values:
  %p_svals = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %svals = load ptr, ptr %p_svals, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %copy_state_values ], [ %i_n, %store_state_value ]
  %more = icmp slt i64 %i, %nv
  br i1 %more, label %body, label %done

body:
  %p_sv = getelementptr inbounds ptr, ptr %svals, i64 %i
  %sv = load ptr, ptr %p_sv, align 8
  %cv = call ptr @val_deep_copy_shared(ptr %dst_arena, ptr %sbase, ptr %send, ptr %sv)
  %cv_null = icmp eq ptr %cv, null
  br i1 %cv_null, label %ret_null, label %store_state_value
store_state_value:
  %p_dv = getelementptr inbounds ptr, ptr %vbuf, i64 %i
  store ptr %cv, ptr %p_dv, align 8
  %i_n = add i64 %i, 1
  br label %loop

done:
  %p_dv_out = getelementptr inbounds %State, ptr %dst, i32 0, i32 0
  store ptr %vbuf, ptr %p_dv_out, align 8
  ret ptr %dst
}

; =============================================================================
; 11. Model-Only Zero-Alloc Symmetry Fingerprinting
;     (@val_hash_permuted_models, @state_fp_permuted_models)
; =============================================================================
; Uses %Val.flags bits:
;   bit 0 (1): VAL_FLAG_HASHED
;   bit 1 (2): VAL_FLAG_MODEL_KNOWN
;   bit 2 (4): VAL_FLAG_HAS_MODEL
; When (flags & 7) == 3 (HASHED | MODEL_KNOWN, HAS_MODEL == 0), immediately
; returns v->hash in O(1), skipping all model-free subtrees (ints, strings,
; bools, intervals, P1a messages, etc.).

define internal i64 @val_hash_perm_leaf(ptr %v, ptr %lut, i32 %lut_len) alwaysinline {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret0, label %chk
ret0:
  ret i64 0
chk:
  %pf = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %pf, align 4
  %fl3 = and i32 %fl, 7
  %nmc = icmp eq i32 %fl3, 3
  br i1 %nmc, label %ret_c, label %chk_tag
ret_c:
  %ph = getelementptr inbounds %Val, ptr %v, i32 0, i32 2
  %hc = load i64, ptr %ph, align 8
  ret i64 %hc
chk_tag:
  %pt = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tg = load i32, ptr %pt, align 4
  %is_m = icmp eq i32 %tg, 3
  br i1 %is_m, label %do_m, label %chk_prim
do_m:
  %pm = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %m64 = load i64, ptr %pm, align 8
  %m32 = trunc i64 %m64 to i32
  %in_b = icmp ult i32 %m32, %lut_len
  br i1 %in_b, label %m_lut, label %chk_hc
m_lut:
  %mi = zext i32 %m32 to i64
  %mp = getelementptr inbounds i32, ptr %lut, i64 %mi
  %mm = load i32, ptr %mp, align 4
  %is_id = icmp eq i32 %mm, 0
  br i1 %is_id, label %chk_hc, label %m_h
m_h:
  %mh = call i64 @sym_hash_cached(i32 %mm, i64 4000037, ptr @g_model_hash_cache)
  ret i64 %mh
chk_prim:
  %is_p = icmp ule i32 %tg, 2
  br i1 %is_p, label %chk_hc, label %rec
chk_hc:
  %f1 = and i32 %fl, 1
  %has_c = icmp ne i32 %f1, 0
  br i1 %has_c, label %ret_c, label %call_vh
call_vh:
  %vh = call i64 @val_hash(ptr %v)
  ret i64 %vh
rec:
  %rh = call i64 @val_hash_permuted_models(ptr %v, ptr %lut, i32 %lut_len)
  ret i64 %rh
}

define i64 @val_hash_permuted_models(ptr %v, ptr %lut, i32 %lut_len) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_zero, label %check_nomodel

ret_zero:
  ret i64 0

check_nomodel:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %fl3 = and i32 %fl, 7
  %no_model_cached = icmp eq i32 %fl3, 3
  br i1 %no_model_cached, label %ret_cached_fast, label %dispatch

ret_cached_fast:
  %p_hc = getelementptr inbounds %Val, ptr %v, i32 0, i32 2
  %hc = load i64, ptr %p_hc, align 8
  ret i64 %hc

dispatch:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %use_cached [
    i32 3, label %hm_model
    i32 4, label %hm_set
    i32 5, label %hm_seq
    i32 6, label %hm_rec
    i32 7, label %hm_func
  ]

use_cached:
  %h0 = call i64 @val_hash(ptr %v)
  ret i64 %h0

hm_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma64 = load i64, ptr %p_ma, align 8
  %ma32 = trunc i64 %ma64 to i32
  %m_ge0 = icmp sge i32 %ma32, 0
  %m_lt = icmp slt i32 %ma32, %lut_len
  %m_in = and i1 %m_ge0, %m_lt
  br i1 %m_in, label %hm_model_lut, label %use_cached

hm_model_lut:
  %m_idx = zext i32 %ma32 to i64
  %p_ml = getelementptr inbounds i32, ptr %lut, i64 %m_idx
  %m_mapped = load i32, ptr %p_ml, align 4
  %m_is_id = icmp eq i32 %m_mapped, 0
  br i1 %m_is_id, label %use_cached, label %hm_model_hash

hm_model_hash:
  %hm0 = call i64 @sym_hash_cached(i32 %m_mapped, i64 4000037, ptr @g_model_hash_cache)
  ret i64 %hm0

hm_set:
  %p_slen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %set_n = load i64, ptr %p_slen, align 8
  %p_sdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %set_data = load ptr, ptr %p_sdata, align 8
  br label %hm_set_loop

hm_set_loop:
  %si = phi i64 [ 0, %hm_set ], [ %si_n, %hm_set_body ]
  %ssum = phi i64 [ 0, %hm_set ], [ %ssum2, %hm_set_body ]
  %smore = icmp slt i64 %si, %set_n
  br i1 %smore, label %hm_set_body, label %hm_set_fin

hm_set_body:
  %p_sel = getelementptr inbounds ptr, ptr %set_data, i64 %si
  %sel = load ptr, ptr %p_sel, align 8
  %eh = call i64 @val_hash_perm_leaf(ptr %sel, ptr %lut, i32 %lut_len)
  %emh = call i64 @hash_mix64(i64 %eh)
  %ssum2 = add i64 %ssum, %emh
  %si_n = add i64 %si, 1
  br label %hm_set_loop

hm_set_fin:
  %sf1 = call i64 @hash_combine(i64 %set_n, i64 %ssum)
  %sf2 = call i64 @hash_combine(i64 5000011, i64 %sf1)
  ret i64 %sf2

hm_seq:
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %p_qdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdata = load ptr, ptr %p_qdata, align 8
  br label %hm_seq_loop

hm_seq_loop:
  %qi = phi i64 [ 0, %hm_seq ], [ %qi_n, %hm_seq_body ]
  %qsum = phi i64 [ 0, %hm_seq ], [ %qsum2, %hm_seq_body ]
  %qmore = icmp slt i64 %qi, %qlen
  br i1 %qmore, label %hm_seq_body, label %hm_seq_fin

hm_seq_body:
  %k_idx1 = add i64 %qi, 1
  %k_m = call i64 @hash_mix64(i64 %k_idx1)
  %k_h = call i64 @hash_combine(i64 2000003, i64 %k_m)
  %p_qel = getelementptr inbounds ptr, ptr %qdata, i64 %qi
  %qel = load ptr, ptr %p_qel, align 8
  %qv_h = call i64 @val_hash_perm_leaf(ptr %qel, ptr %lut, i32 %lut_len)
  %qpair = call i64 @hash_combine(i64 %k_h, i64 %qv_h)
  %qph = call i64 @hash_mix64(i64 %qpair)
  %qsum2 = add i64 %qsum, %qph
  %qi_n = add i64 %qi, 1
  br label %hm_seq_loop

hm_seq_fin:
  %qf1 = call i64 @hash_combine(i64 %qlen, i64 %qsum)
  %qf2 = call i64 @hash_combine(i64 6000011, i64 %qf1)
  ret i64 %qf2

hm_rec:
  %p_rlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %p_rdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  br label %hm_rec_loop

hm_rec_loop:
  %ri = phi i64 [ 0, %hm_rec ], [ %ri_n, %rk_done ]
  %rsum = phi i64 [ 0, %hm_rec ], [ %rsum2, %rk_done ]
  %rmore = icmp slt i64 %ri, %rlen
  br i1 %rmore, label %hm_rec_body, label %hm_rec_fin

hm_rec_body:
  %p_rk = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 0
  %p_rv = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rk = load ptr, ptr %p_rk, align 8
  %rv = load ptr, ptr %p_rv, align 8
  ; Record keys are always VAL_STR (cached in rk->hash after @val_hash)
  %rk_pf = getelementptr inbounds %Val, ptr %rk, i32 0, i32 1
  %rk_fl = load i32, ptr %rk_pf, align 4
  %rk_c = and i32 %rk_fl, 1
  %rk_isc = icmp ne i32 %rk_c, 0
  br i1 %rk_isc, label %rk_hit, label %rk_miss
rk_hit:
  %rk_ph = getelementptr inbounds %Val, ptr %rk, i32 0, i32 2
  %rk_h1 = load i64, ptr %rk_ph, align 8
  br label %rk_done
rk_miss:
  %rk_h2 = call i64 @val_hash(ptr %rk)
  br label %rk_done
rk_done:
  %rk_h = phi i64 [ %rk_h1, %rk_hit ], [ %rk_h2, %rk_miss ]
  %rv_h = call i64 @val_hash_perm_leaf(ptr %rv, ptr %lut, i32 %lut_len)
  %rpair = call i64 @hash_combine(i64 %rk_h, i64 %rv_h)
  %rph = call i64 @hash_mix64(i64 %rpair)
  %rsum2 = add i64 %rsum, %rph
  %ri_n = add i64 %ri, 1
  br label %hm_rec_loop

hm_rec_fin:
  %rf1 = call i64 @hash_combine(i64 %rlen, i64 %rsum)
  %rf2 = call i64 @hash_combine(i64 6000011, i64 %rf1)
  ret i64 %rf2

hm_func:
  %p_flen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %flen = load i64, ptr %p_flen, align 8
  %p_fdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  br label %hm_func_loop

hm_func_loop:
  %fi = phi i64 [ 0, %hm_func ], [ %fi_n, %hm_func_body ]
  %fsum = phi i64 [ 0, %hm_func ], [ %fsum2, %hm_func_body ]
  %fmore = icmp slt i64 %fi, %flen
  br i1 %fmore, label %hm_func_body, label %hm_func_fin

hm_func_body:
  %p_fk = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %p_fk, align 8
  %fv = load ptr, ptr %p_fv, align 8
  %fk_h = call i64 @val_hash_perm_leaf(ptr %fk, ptr %lut, i32 %lut_len)
  %fv_h = call i64 @val_hash_perm_leaf(ptr %fv, ptr %lut, i32 %lut_len)
  %fpair = call i64 @hash_combine(i64 %fk_h, i64 %fv_h)
  %fph = call i64 @hash_mix64(i64 %fpair)
  %fsum2 = add i64 %fsum, %fph
  %fi_n = add i64 %fi, 1
  br label %hm_func_loop

hm_func_fin:
  %ff1 = call i64 @hash_combine(i64 %flen, i64 %fsum)
  %ff2 = call i64 @hash_combine(i64 6000011, i64 %ff1)
  ret i64 %ff2
}

define i64 @state_fp_permuted_models(ptr %st, ptr %lut, i32 %lut_len) {
entry:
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
  %vh = call i64 @val_hash_perm_leaf(ptr %v, ptr %lut, i32 %lut_len)
  %acc2 = call i64 @hash_combine(i64 %acc, i64 %vh)
  %i_n = add i64 %i, 1
  br label %loop

done:
  ret i64 %acc
}

; =============================================================================
; 12. Factor-Group Symmetry Mask Helper (@val_sym_mask)
; =============================================================================
; Returns a 64-bit bitmask of which symmetry factor groups appear in %v.
; %sym_to_group is i32[%lut_len] where 0 = not in any group, g in 1..64 = bit (g-1).
; Immediately returns 0 if (v->flags & 7) == 3 (HASHED | MODEL_KNOWN, HAS_MODEL == 0).

define i64 @val_sym_mask(ptr %v, ptr %sym_to_group, i32 %lut_len) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_zero, label %check_nomodel

ret_zero:
  ret i64 0

check_nomodel:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %fl3 = and i32 %fl, 7
  %no_model = icmp eq i32 %fl3, 3
  br i1 %no_model, label %ret_zero, label %dispatch

dispatch:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %ret_zero [
    i32 3, label %sm_model
    i32 4, label %sm_arr
    i32 5, label %sm_arr
    i32 6, label %sm_rec
    i32 7, label %sm_func
  ]

sm_model:
  %p_ma = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ma64 = load i64, ptr %p_ma, align 8
  %ma32 = trunc i64 %ma64 to i32
  %ge0 = icmp sge i32 %ma32, 0
  %lt = icmp slt i32 %ma32, %lut_len
  %in_b = and i1 %ge0, %lt
  br i1 %in_b, label %sm_lut, label %ret_zero

sm_lut:
  %idx = zext i32 %ma32 to i64
  %p_g = getelementptr inbounds i32, ptr %sym_to_group, i64 %idx
  %g = load i32, ptr %p_g, align 4
  %g_ge1 = icmp sge i32 %g, 1
  %g_le64 = icmp sle i32 %g, 64
  %g_ok = and i1 %g_ge1, %g_le64
  br i1 %g_ok, label %sm_bit, label %ret_zero

sm_bit:
  %gm1 = sub i32 %g, 1
  %shift = zext i32 %gm1 to i64
  %bit = shl i64 1, %shift
  ret i64 %bit

sm_arr:
  %p_alen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %alen = load i64, ptr %p_alen, align 8
  %p_adata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %adata = load ptr, ptr %p_adata, align 8
  br label %sm_arr_loop

sm_arr_loop:
  %ai = phi i64 [ 0, %sm_arr ], [ %ai_n, %sm_arr_body ]
  %amask = phi i64 [ 0, %sm_arr ], [ %amask2, %sm_arr_body ]
  %amore = icmp slt i64 %ai, %alen
  br i1 %amore, label %sm_arr_body, label %sm_arr_done

sm_arr_body:
  %p_ael = getelementptr inbounds ptr, ptr %adata, i64 %ai
  %ael = load ptr, ptr %p_ael, align 8
  %em = call i64 @val_sym_mask(ptr %ael, ptr %sym_to_group, i32 %lut_len)
  %amask2 = or i64 %amask, %em
  %ai_n = add i64 %ai, 1
  br label %sm_arr_loop

sm_arr_done:
  ret i64 %amask

sm_rec:
  %p_rlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %p_rdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  br label %sm_rec_loop

sm_rec_loop:
  %ri = phi i64 [ 0, %sm_rec ], [ %ri_n, %sm_rec_body ]
  %rmask = phi i64 [ 0, %sm_rec ], [ %rmask2, %sm_rec_body ]
  %rmore = icmp slt i64 %ri, %rlen
  br i1 %rmore, label %sm_rec_body, label %sm_rec_done

sm_rec_body:
  %p_rv = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rv = load ptr, ptr %p_rv, align 8
  %rvm = call i64 @val_sym_mask(ptr %rv, ptr %sym_to_group, i32 %lut_len)
  %rmask2 = or i64 %rmask, %rvm
  %ri_n = add i64 %ri, 1
  br label %sm_rec_loop

sm_rec_done:
  ret i64 %rmask

sm_func:
  %p_flen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %flen = load i64, ptr %p_flen, align 8
  %p_fdata = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  br label %sm_func_loop

sm_func_loop:
  %fi = phi i64 [ 0, %sm_func ], [ %fi_n, %sm_func_body ]
  %fmask = phi i64 [ 0, %sm_func ], [ %fmask3, %sm_func_body ]
  %fmore = icmp slt i64 %fi, %flen
  br i1 %fmore, label %sm_func_body, label %sm_func_done

sm_func_body:
  %p_fk = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %p_fk, align 8
  %fv = load ptr, ptr %p_fv, align 8
  %fkm = call i64 @val_sym_mask(ptr %fk, ptr %sym_to_group, i32 %lut_len)
  %fvm = call i64 @val_sym_mask(ptr %fv, ptr %sym_to_group, i32 %lut_len)
  %fmask2 = or i64 %fmask, %fkm
  %fmask3 = or i64 %fmask2, %fvm
  %fi_n = add i64 %fi, 1
  br label %sm_func_loop

sm_func_done:
  ret i64 %fmask
}

define ptr @val_as_seq(ptr %arena, ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_null, label %chk_tag

chk_tag:
  %tag = load i32, ptr %v, align 4
  %is_seq = icmp eq i32 %tag, 5
  br i1 %is_seq, label %ret_self, label %chk_rec

ret_self:
  ret ptr %v

chk_rec:
  %is_rec = icmp eq i32 %tag, 6
  br i1 %is_rec, label %do_rec, label %chk_func

do_rec:
  %p_rl = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %rl = load i64, ptr %p_rl, align 8
  %rec_emp = icmp eq i64 %rl, 0
  br i1 %rec_emp, label %ret_empty, label %ret_null

chk_func:
  %is_func = icmp eq i32 %tag, 7
  br i1 %is_func, label %do_func, label %ret_null

do_func:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %flen = load i64, ptr %p_fl, align 8
  %f_emp = icmp eq i64 %flen, 0
  br i1 %f_emp, label %ret_empty, label %func_check_loop_init

ret_empty:
  %es = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %es

func_check_loop_init:
  %p_fd = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %fdata = load ptr, ptr %p_fd, align 8
  br label %func_check_loop

func_check_loop:
  %ci = phi i64 [ 0, %func_check_loop_init ], [ %cni, %func_check_next ]
  %cdone = icmp sge i64 %ci, %flen
  br i1 %cdone, label %func_alloc, label %func_check_body

func_check_body:
  %p_ck = getelementptr inbounds %KVEntry, ptr %fdata, i64 %ci, i32 0
  %ck = load ptr, ptr %p_ck, align 8
  %ckt = load i32, ptr %ck, align 4
  %ck_int = icmp eq i32 %ckt, 1
  br i1 %ck_int, label %func_check_val, label %ret_null

func_check_val:
  %p_cka = getelementptr inbounds %Val, ptr %ck, i32 0, i32 3
  %cka = load i64, ptr %p_cka, align 8
  %exp = add i64 %ci, 1
  %eq_idx = icmp eq i64 %cka, %exp
  br i1 %eq_idx, label %func_check_next, label %ret_null

func_check_next:
  %cni = add i64 %ci, 1
  br label %func_check_loop

func_alloc:
  %bytes = shl i64 %flen, 3
  %arr = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %copy_loop

copy_loop:
  %i = phi i64 [ 0, %func_alloc ], [ %ni, %copy_body ]
  %done = icmp sge i64 %i, %flen
  br i1 %done, label %copy_done, label %copy_body

copy_body:
  %p_fv = getelementptr inbounds %KVEntry, ptr %fdata, i64 %i, i32 1
  %fv = load ptr, ptr %p_fv, align 8
  %dst = getelementptr inbounds ptr, ptr %arr, i64 %i
  store ptr %fv, ptr %dst, align 8
  %ni = add i64 %i, 1
  br label %copy_loop

copy_done:
  %seq = call ptr @val_make_seq(ptr %arena, ptr %arr, i64 %flen)
  ret ptr %seq

ret_null:
  ret ptr null
}
