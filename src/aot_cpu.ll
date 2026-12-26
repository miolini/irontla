; =============================================================================
; IronTLA Native CPU AOT Compiler (src/aot_cpu.ll) - 100% Pure no_std LLVM IR
; =============================================================================
; Exports:
;   i32 @aot_cpu_emit_ll(ptr %perm_arena, ptr %mod, ptr %cfg,
;                        ptr %init_list, ptr %next_node,
;                        ptr %sym_perms, i64 %num_perms, ptr %out_path)
;
; Analyzes a parsed TLA+ %Module + %Config + evaluated initial states, infers
; a flat bit-packed state layout (%AotType), and emits a standalone pure no_std
; LLVM IR module exporting:
;   @AOT_STATE_BYTES, @AOT_CHECK_DEADLOCK, @aot_emit_init, @aot_expand_state,
;   @aot_hash_state, @aot_check_invariants, @aot_inv_name
; ready to link with build/aot_runtime.bc via llvm-link + opt -O3 + llc -O3.
; =============================================================================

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
; AOT Compiler Internal Types
; -----------------------------------------------------------------------------
; %AotField (16B): { i32 sym_id, i32 byte_off, ptr ty }
%AotField = type { i32, i32, ptr }

; %AotType (64B):
;  0: i32 kind        (1=INT, 2=BOOL, 3=MODEL, 4=BITSET, 5=RECORD, 6=FUNC, 7=SEQ, 8=DYN_FUNC)
;  1: i32 elem_bytes  (1, 2, or 8 for scalar/bitset; 0 for compound)
;  2: i64 size_bytes  (total packed byte size)
;  3: i64 lo          (min int value / domain lo)
;  4: i64 hi          (max int value / domain hi / seq max_len)
;  5: ptr sub         (FUNC/SEQ/DYN_FUNC value %AotType*; RECORD %AotField*[])
;  6: ptr keys        (FUNC/BITSET model domain: i32[] global model IDs, null if int range)
;  7: i64 count       (FUNC/BITSET domain size; RECORD num fields)
%AotType = type { i32, i32, i64, i64, i64, ptr, ptr, i64 }

; %CgVal (40B): result of compiling a TLA+ expression
;  0: i32 kind        (0=FAIL, 1=CONST(%Val*), 2=I64(reg), 3=PTR(reg), 4=INTERVAL(lo_reg, hi_reg))
;  1: i32 pad
;  2: i64 reg0        (SSA reg id for I64/PTR, or lo_reg for INTERVAL)
;  3: i64 reg1        (hi_reg for INTERVAL)
;  4: ptr ty_or_val   (%AotType* for I64/PTR, or %Val* for CONST)
%CgVal = type { i32, i32, i64, i64, ptr }

; %CgBind (40B): lexical binding in compile-time scope chain
;  0: i32 sym_id      (bound name, or -1 for EXCEPT '@')
;  1: i32 is_op       (1 if local LET operator -> val_or_node is %AstNode*)
;  2: ptr parent      (enclosing %CgBind*)
;  3: %CgVal val      (inline? no, ptr to %CgVal or %AstNode*)
;  4: ptr extra       (unused / reserved)
%CgBind = type { i32, i32, ptr, ptr, ptr }

; %CgCont (24B): continuation stack frame for A /\ B action compilation
;  0: ptr node        (%AstNode* remaining conjunct)
;  1: ptr scope       (%CgBind* lexical scope for node)
;  2: ptr mod         (%Module* module context)
%CgCont = type { ptr, ptr, ptr }

; %AotCg (main compiler state, allocated on stack / arena)
;  0: %Buf out            (emitted LLVM IR text buffer)
;  1: ptr arena           (%Arena* compiler scratch/perm arena)
;  2: ptr mod             (%Module*)
;  3: ptr cfg             (%Config*)
;  4: i64 next_reg        (next SSA register number)
;  5: i64 next_lbl        (next basic block label number)
;  6: i32 failed          (1 if unsupported construct encountered)
;  7: i32 num_vars        (mod->num_vars)
;  8: ptr var_types       (%AotType*[num_vars])
;  9: ptr var_offs        (i64[num_vars] byte offset in packed state)
; 10: i64 state_bytes     (padded to multiple of 8)
; 11: ptr model_syms      (i32[256] interned sym_id -> global model ID 0..num_models-1)
; 12: i32 num_models      (count of registered model values)
; 13: i32 use_nxt_reads   (1 when inside (Expr)' primed expression -> read from %nxt)
; 14: i64 cur_reg         (SSA reg id of current state ptr, usually 0 = %cur)
; 15: i64 nxt_reg         (SSA reg id of next state ptr)
; 16: ptr cont_stack      (%CgCont[64] continuation stack)
; 17: i32 cont_top        (current depth of cont_stack)
; 18: i32 rec_depth       (recursion guard for operator inlining)
; 19: i32 mlir_mode       (0 = CPU LLVM IR, 1 = GPU MLIR)
; 20: i32 scratch_words   (size of %scratch memref<Nxi32, 6>)
; 21: i64 scratch_cursor  (next free 8-byte-aligned byte offset in %scratch)
; 22: i64 gpu_hash_mask   (visited_words - 1)
; 23: i64 gpu_max_frontier
; 24: i64 gpu_local_gen_off (byte offset of per-thread local_gen i64 in %scratch)
%AotCg = type {
  %Buf, ptr, ptr, ptr,
  i64, i64, i32, i32,
  ptr, ptr, i64,
  ptr, i32, i32,
  i64, i64,
  ptr, i32, i32,
  i32, i32, i64, i64, i64, i64
}

; External runtime & IronTLA functions
@g_aot_rt_len  = external constant i64
@g_aot_rt_data = external constant [0 x i8]
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare ptr  @arena_alloc(ptr, i64)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare ptr  @rt_memset(ptr, i8, i64)
declare i64  @rt_strlen(ptr)
declare i1   @rt_cstreq(ptr, ptr)
declare ptr  @intern_get_str(i32, ptr)
declare i32  @intern_str(ptr, i64)
declare ptr  @module_find_op(ptr, i32)
declare i32  @module_find_var(ptr, i32)
declare i32  @module_find_const(ptr, i32)
declare ptr  @eval_expr(ptr, ptr, ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare i64  @val_set_card(ptr)
declare i32  @val_cmp(ptr, ptr)
declare void @val_clear_cmp_err()
declare i32  @val_take_cmp_err()
declare ptr  @val_set_union(ptr, ptr, ptr)
declare ptr  @val_set_intersect(ptr, ptr, ptr)
declare ptr  @val_set_diff(ptr, ptr, ptr)
declare i32  @val_set_subseteq(ptr, ptr)
declare ptr  @val_make_int(ptr, i64)
declare ptr  @val_make_bool(ptr, i64)
declare ptr  @val_make_model(ptr, i32)
declare ptr  @val_make_str(ptr, i32)
declare ptr  @val_make_set(ptr, ptr, i64)
declare ptr  @val_make_interval(ptr, i64, i64)
declare ptr  @val_func_apply(ptr, ptr)

; =============================================================================
; IR Text Buffer Helpers
; =============================================================================
define internal void @ac_put(ptr %cg, ptr %s, i64 %len) {
entry:
  %out = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 0
  call i32 @buf_push_bytes(ptr %out, ptr %s, i64 %len)
  ret void
}

define internal void @ac_cstr(ptr %cg, ptr %s) {
entry:
  %len = call i64 @rt_strlen(ptr %s)
  call void @ac_put(ptr %cg, ptr %s, i64 %len)
  ret void
}

define internal void @ac_ch(ptr %cg, i8 %c) {
entry:
  %b = alloca i8, align 1
  store i8 %c, ptr %b, align 1
  call void @ac_put(ptr %cg, ptr %b, i64 1)
  ret void
}

define internal void @ac_nl(ptr %cg) {
entry:
  call void @ac_ch(ptr %cg, i8 10)
  ret void
}

define internal void @ac_i64(ptr %cg, i64 %val) {
entry:
  %buf = alloca [32 x i8], align 1
  %is_neg = icmp slt i64 %val, 0
  br i1 %is_neg, label %neg, label %pos

neg:
  call void @ac_ch(ptr %cg, i8 45)
  %abs = sub i64 0, %val
  br label %conv

pos:
  br label %conv

conv:
  %u0 = phi i64 [ %abs, %neg ], [ %val, %pos ]
  %is_z = icmp eq i64 %u0, 0
  br i1 %is_z, label %zero, label %loop

zero:
  call void @ac_ch(ptr %cg, i8 48)
  ret void

loop:
  %u = phi i64 [ %u0, %conv ], [ %uq, %loop ]
  %idx = phi i64 [ 31, %conv ], [ %idx1, %loop ]
  %ur = urem i64 %u, 10
  %uq = udiv i64 %u, 10
  %d8 = trunc i64 %ur to i8
  %ch = add i8 %d8, 48
  %p = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %idx
  store i8 %ch, ptr %p, align 1
  %idx1 = sub i64 %idx, 1
  %done = icmp eq i64 %uq, 0
  br i1 %done, label %emit, label %loop

emit:
  %start = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %idx
  %cnt = sub i64 32, %idx
  call void @ac_put(ptr %cg, ptr %start, i64 %cnt)
  ret void
}

define internal i64 @ac_new_reg(ptr %cg) {
entry:
  %p = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 4
  %r = load i64, ptr %p, align 8
  %r1 = add i64 %r, 1
  store i64 %r1, ptr %p, align 8
  ret i64 %r
}

define internal i64 @ac_new_lbl(ptr %cg) {
entry:
  %p = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 5
  %l = load i64, ptr %p, align 8
  %l1 = add i64 %l, 1
  store i64 %l1, ptr %p, align 8
  ret i64 %l
}

; Emit "%r<id>" (or "%cur" if id == -1, "%nxt" if id == -2, "%ctx" if id == -3)
@.s_pct_r   = private unnamed_addr constant [3 x i8] c"%r\00"
@.s_pct_cur = private unnamed_addr constant [5 x i8] c"%cur\00"
@.s_pct_nxt = private unnamed_addr constant [5 x i8] c"%nxt\00"
@.s_pct_ctx = private unnamed_addr constant [5 x i8] c"%ctx\00"
@.s_lbl_p   = private unnamed_addr constant [2 x i8] c"L\00"
@.s_pct_L   = private unnamed_addr constant [3 x i8] c"%L\00"
@.s_hat_L   = private unnamed_addr constant [3 x i8] c"^L\00"

define internal i1 @ac_is_mlir(ptr %cg) {
entry:
  %pm = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 19
  %m = load i32, ptr %pm, align 4
  %r = icmp ne i32 %m, 0
  ret i1 %r
}

define internal void @ac_reg(ptr %cg, i64 %r) {
entry:
  %is_cur = icmp eq i64 %r, -1
  br i1 %is_cur, label %e_cur, label %c1
e_cur:
  call void @ac_cstr(ptr %cg, ptr @.s_pct_cur)
  ret void
c1:
  %is_nxt = icmp eq i64 %r, -2
  br i1 %is_nxt, label %e_nxt, label %c2
e_nxt:
  call void @ac_cstr(ptr %cg, ptr @.s_pct_nxt)
  ret void
c2:
  %is_ctx = icmp eq i64 %r, -3
  br i1 %is_ctx, label %e_ctx, label %e_num
e_ctx:
  call void @ac_cstr(ptr %cg, ptr @.s_pct_ctx)
  ret void
e_num:
  call void @ac_cstr(ptr %cg, ptr @.s_pct_r)
  call void @ac_i64(ptr %cg, i64 %r)
  ret void
}

define internal void @ac_lbl_def(ptr %cg, i64 %l) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  %pfx = select i1 %ism, ptr @.s_hat_L, ptr @.s_lbl_p
  call void @ac_cstr(ptr %cg, ptr %pfx)
  call void @ac_i64(ptr %cg, i64 %l)
  call void @ac_ch(ptr %cg, i8 58)
  call void @ac_nl(ptr %cg)
  ret void
}

define internal void @ac_lbl_ref(ptr %cg, i64 %l) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  %pfx = select i1 %ism, ptr @.s_hat_L, ptr @.s_pct_L
  call void @ac_cstr(ptr %cg, ptr %pfx)
  call void @ac_i64(ptr %cg, i64 %l)
  ret void
}

; Emit two hex digits for byte %b (for LLVM IR c"\XX" byte string literals)
@.s_hex = private unnamed_addr constant [17 x i8] c"0123456789ABCDEF\00"

define internal void @ac_hex_byte(ptr %cg, i8 %b) {
entry:
  %u = zext i8 %b to i64
  %hi = lshr i64 %u, 4
  %lo = and i64 %u, 15
  %hp = getelementptr inbounds [17 x i8], ptr @.s_hex, i64 0, i64 %hi
  %lp = getelementptr inbounds [17 x i8], ptr @.s_hex, i64 0, i64 %lo
  %hc = load i8, ptr %hp, align 1
  %lc = load i8, ptr %lp, align 1
  call void @ac_ch(ptr %cg, i8 92)
  call void @ac_ch(ptr %cg, i8 %hc)
  call void @ac_ch(ptr %cg, i8 %lc)
  ret void
}

@.s_dbg_fail = private unnamed_addr constant [16 x i8] c"[AOT fail at: \00\00"
@.s_dbg_f2   = private unnamed_addr constant [3 x i8]  c"]\0A\00"

@g_dbg_line = internal global i64 0, align 8
@g_dbg_kind = internal global i64 0, align 8

define internal void @ac_dbg(i64 %code, i64 %arg) {
entry:
  ret void
}

define internal void @ac_fail(ptr %cg) {
entry:
  %p = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 6
  %prev = load i32, ptr %p, align 4
  %first = icmp eq i32 %prev, 0
  br i1 %first, label %log, label %set
log:
  call void @ac_dbg(i64 99, i64 0)
  br label %set
set:
  store i32 1, ptr %p, align 4
  ret void
}

define internal i1 @ac_failed(ptr %cg) {
entry:
  %p = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 6
  %v = load i32, ptr %p, align 4
  %r = icmp ne i32 %v, 0
  ret i1 %r
}

; =============================================================================
; Model Value Registry: maps interned sym_id <-> compact global ID (0..255)
; =============================================================================
define internal i32 @ac_intern_model(ptr %cg, i32 %sym_id) {
entry:
  %p_arr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 11
  %arr = load ptr, ptr %p_arr, align 8
  %p_cnt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 12
  %cnt = load i32, ptr %p_cnt, align 4
  br label %loop

loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %done = icmp sge i32 %i, %cnt
  br i1 %done, label %add, label %chk

chk:
  %i64 = sext i32 %i to i64
  %ep = getelementptr inbounds i32, ptr %arr, i64 %i64
  %es = load i32, ptr %ep, align 4
  %eq = icmp eq i32 %es, %sym_id
  br i1 %eq, label %found, label %next

found:
  ret i32 %i

next:
  %i1 = add i32 %i, 1
  br label %loop

add:
  %full = icmp sge i32 %cnt, 255
  br i1 %full, label %fail_m, label %store_m

fail_m:
  call void @ac_fail(ptr %cg)
  ret i32 0

store_m:
  %c64 = sext i32 %cnt to i64
  %np = getelementptr inbounds i32, ptr %arr, i64 %c64
  store i32 %sym_id, ptr %np, align 4
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %p_cnt, align 4
  ret i32 %cnt
}

; =============================================================================
; Packed %AotType Constructors & Schema Inference (from Init + TypeOK)
; =============================================================================
define internal ptr @ac_new_type(ptr %cg, i32 %kind) {
entry:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %ty = call ptr @arena_alloc(ptr %ar, i64 64)
  %p_k = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 0
  store i32 %kind, ptr %p_k, align 4
  ret ptr %ty
}

define internal ptr @ac_make_int_type(ptr %cg, i64 %lo, i64 %hi) {
entry:
  %ty = call ptr @ac_new_type(ptr %cg, i32 1)
  %fits8_lo = icmp sge i64 %lo, -128
  %fits8_hi = icmp sle i64 %hi, 127
  %fits8 = and i1 %fits8_lo, %fits8_hi
  %eb = select i1 %fits8, i32 1, i32 8
  %sb = select i1 %fits8, i64 1, i64 8
  %p1 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 1
  store i32 %eb, ptr %p1, align 4
  %p2 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 2
  store i64 %sb, ptr %p2, align 8
  %p3 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  store i64 %lo, ptr %p3, align 8
  %p4 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 4
  store i64 %hi, ptr %p4, align 8
  ret ptr %ty
}

define internal ptr @ac_make_bool_type(ptr %cg) {
entry:
  %ty = call ptr @ac_new_type(ptr %cg, i32 2)
  %p1 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 1
  store i32 1, ptr %p1, align 4
  %p2 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 2
  store i64 1, ptr %p2, align 8
  %p4 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 4
  store i64 1, ptr %p4, align 8
  ret ptr %ty
}

define internal ptr @ac_make_model_type(ptr %cg) {
entry:
  %ty = call ptr @ac_new_type(ptr %cg, i32 3)
  %p1 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 1
  store i32 1, ptr %p1, align 4
  %p2 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 2
  store i64 1, ptr %p2, align 8
  ret ptr %ty
}

; Build a domain descriptor into %ty (used for both TY_BITSET and TY_FUNC):
; %set_val is an evaluated finite %Val* (VAL_SET or VAL_INTERVAL) of ints or model values.
; Returns 1 on success, 0 on unsupported domain.
define internal i32 @ac_fill_domain(ptr %cg, ptr %ty, ptr %set_val) {
entry:
  %is_null = icmp eq ptr %set_val, null
  br i1 %is_null, label %fail, label %chk_tag

chk_tag:
  %p_tag = getelementptr inbounds %Val, ptr %set_val, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  %is_iv = icmp eq i32 %tag, 8
  br i1 %is_iv, label %do_iv, label %chk_set

do_iv:
  %p_lo = getelementptr inbounds %Val, ptr %set_val, i32 0, i32 3
  %p_hi = getelementptr inbounds %Val, ptr %set_val, i32 0, i32 4
  %lo = load i64, ptr %p_lo, align 8
  %hi = load i64, ptr %p_hi, align 8
  %empty = icmp sgt i64 %lo, %hi
  %diff = sub i64 %hi, %lo
  %cnt_raw = add i64 %diff, 1
  %cnt = select i1 %empty, i64 0, i64 %cnt_raw
  %too_big = icmp sgt i64 %cnt, 64
  br i1 %too_big, label %fail, label %store_int_dom

store_int_dom:
  %d_lo = phi i64 [ %lo, %do_iv ], [ %s_min, %all_ints ]
  %d_hi = phi i64 [ %hi, %do_iv ], [ %s_max, %all_ints ]
  %d_cnt = phi i64 [ %cnt, %do_iv ], [ %span, %all_ints ]
  %t3 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  store i64 %d_lo, ptr %t3, align 8
  %t4 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 4
  store i64 %d_hi, ptr %t4, align 8
  %t6 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  store ptr null, ptr %t6, align 8
  %t7 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  store i64 %d_cnt, ptr %t7, align 8
  ret i32 1

chk_set:
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %do_set, label %fail

do_set:
  %p_len = getelementptr inbounds %Val, ptr %set_val, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %len0 = icmp sle i64 %len, 0
  br i1 %len0, label %empty_set, label %chk_set_max

empty_set:
  %e3 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  store i64 0, ptr %e3, align 8
  %e4 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 4
  store i64 -1, ptr %e4, align 8
  %e7 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  store i64 0, ptr %e7, align 8
  ret i32 1

chk_set_max:
  %too_big_s = icmp sgt i64 %len, 64
  br i1 %too_big_s, label %fail, label %inspect_elems

inspect_elems:
  %p_dat = getelementptr inbounds %Val, ptr %set_val, i32 0, i32 5
  %dat = load ptr, ptr %p_dat, align 8
  %e0 = load ptr, ptr %dat, align 8
  %e0_tp = getelementptr inbounds %Val, ptr %e0, i32 0, i32 0
  %e0_t = load i32, ptr %e0_tp, align 4
  %is_int0 = icmp eq i32 %e0_t, 1
  br i1 %is_int0, label %scan_ints, label %chk_mod0

scan_ints:
  %v0_p = getelementptr inbounds %Val, ptr %e0, i32 0, i32 3
  %v0 = load i64, ptr %v0_p, align 8
  br label %int_loop

int_loop:
  %ii = phi i64 [ 1, %scan_ints ], [ %ii1, %int_next ]
  %s_min = phi i64 [ %v0, %scan_ints ], [ %mn1, %int_next ]
  %s_max = phi i64 [ %v0, %scan_ints ], [ %mx1, %int_next ]
  %idone = icmp sge i64 %ii, %len
  br i1 %idone, label %all_ints, label %int_body

int_body:
  %iep = getelementptr inbounds ptr, ptr %dat, i64 %ii
  %ie = load ptr, ptr %iep, align 8
  %ietp = getelementptr inbounds %Val, ptr %ie, i32 0, i32 0
  %iet = load i32, ptr %ietp, align 4
  %is_i = icmp eq i32 %iet, 1
  br i1 %is_i, label %int_next, label %fail

int_next:
  %ivp = getelementptr inbounds %Val, ptr %ie, i32 0, i32 3
  %iv = load i64, ptr %ivp, align 8
  %lt = icmp slt i64 %iv, %s_min
  %mn1 = select i1 %lt, i64 %iv, i64 %s_min
  %gt = icmp sgt i64 %iv, %s_max
  %mx1 = select i1 %gt, i64 %iv, i64 %s_max
  %ii1 = add i64 %ii, 1
  br label %int_loop

all_ints:
  %sp0 = sub i64 %s_max, %s_min
  %span = add i64 %sp0, 1
  %sp_ok = icmp sle i64 %span, 64
  br i1 %sp_ok, label %store_int_dom, label %fail

chk_mod0:
  ; Model values (tag=3) or strings (tag=2)
  %is_m0 = icmp eq i32 %e0_t, 3
  %is_s0 = icmp eq i32 %e0_t, 2
  %is_ms0 = or i1 %is_m0, %is_s0
  br i1 %is_ms0, label %alloc_keys, label %fail

alloc_keys:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %kbytes = shl i64 %len, 2
  %karr = call ptr @arena_alloc(ptr %ar, i64 %kbytes)
  br label %mod_loop

mod_loop:
  %mi = phi i64 [ 0, %alloc_keys ], [ %mi1, %mod_next ]
  %mdone = icmp sge i64 %mi, %len
  br i1 %mdone, label %mod_done, label %mod_body

mod_body:
  %mep = getelementptr inbounds ptr, ptr %dat, i64 %mi
  %me = load ptr, ptr %mep, align 8
  %metp = getelementptr inbounds %Val, ptr %me, i32 0, i32 0
  %met = load i32, ptr %metp, align 4
  %ok_m = icmp eq i32 %met, %e0_t
  br i1 %ok_m, label %mod_next, label %fail

mod_next:
  %msp = getelementptr inbounds %Val, ptr %me, i32 0, i32 3
  %ms64 = load i64, ptr %msp, align 8
  %ms32 = trunc i64 %ms64 to i32
  %mid = call i32 @ac_intern_model(ptr %cg, i32 %ms32)
  %kp = getelementptr inbounds i32, ptr %karr, i64 %mi
  store i32 %mid, ptr %kp, align 4
  %mi1 = add i64 %mi, 1
  br label %mod_loop

mod_done:
  %m6 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  store ptr %karr, ptr %m6, align 8
  %m7 = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  store i64 %len, ptr %m7, align 8
  ret i32 1

fail:
  ret i32 0
}

; Evaluate a constant AST expression using IronTLA's @eval_expr (with cur_state=null)
define internal ptr @ac_eval_const_ast(ptr %cg, ptr %node) {
entry:
  %env = alloca %Env, align 8
  call ptr @rt_memset(ptr %env, i8 0, i64 48)
  %p_mod = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %e0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 0
  store ptr %mod, ptr %e0, align 8
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %v = call ptr @eval_expr(ptr %ar, ptr %env, ptr %node)
  ret ptr %v
}

; Convert a TLA+ TypeOK type-set AST expression (e.g. Tails, SUBSET Addresses,
; [Instances -> CheckTailType], [a: T1, b: T2], Seq(Tails), {CT_IDLE, ...})
; into a packed %AotType*. Returns null if not a recognized static type expr.
define internal ptr @ac_type_from_ast(ptr %cg, ptr %node, i32 %depth) {
entry:
  %is_null = icmp eq ptr %node, null
  %too_deep = icmp sgt i32 %depth, 24
  %bad = or i1 %is_null, %too_deep
  br i1 %bad, label %ret_null, label %dispatch

ret_null:
  ret ptr null

dispatch:
  %p_k = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %p_k, align 4
  %p_op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %p_op, align 4

  ; AST_IDENT (4): check if BOOLEAN, or 0-arg operator (e.g. CheckTailType, Tails, Addresses)
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_ident, label %chk_unary

do_ident:
  %p_mod = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %opdef = call ptr @module_find_op(ptr %mod, i32 %op)
  %has_op = icmp ne ptr %opdef, null
  br i1 %has_op, label %chk_op_arity, label %eval_as_set

chk_op_arity:
  %p_oc = getelementptr inbounds %AstNode, ptr %opdef, i32 0, i32 9
  %oc = load i64, ptr %p_oc, align 8
  %is_0arg = icmp eq i64 %oc, 0
  br i1 %is_0arg, label %follow_op, label %eval_as_set

follow_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %opdef, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %d1 = add i32 %depth, 1
  %t_op = call ptr @ac_type_from_ast(ptr %cg, ptr %ob, i32 %d1)
  %ok_op = icmp ne ptr %t_op, null
  br i1 %ok_op, label %ret_t_op, label %eval_as_set

ret_t_op:
  ret ptr %t_op

chk_unary:
  ; AST_UNARY (10) with UOP_SUBSET (3) -> TY_BITSET
  %is_un = icmp eq i32 %k, 10
  %is_sub = icmp eq i32 %op, 3
  %is_pow = and i1 %is_un, %is_sub
  br i1 %is_pow, label %do_subset, label %chk_fset

do_subset:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %uval = call ptr @ac_eval_const_ast(ptr %cg, ptr %c0)
  %ty_bs = call ptr @ac_new_type(ptr %cg, i32 4)
  %ok_dom = call i32 @ac_fill_domain(ptr %cg, ptr %ty_bs, ptr %uval)
  %dok = icmp ne i32 %ok_dom, 0
  br i1 %dok, label %finish_bs, label %ret_null

finish_bs:
  %p_cnt = getelementptr inbounds %AotType, ptr %ty_bs, i32 0, i32 7
  %cnt = load i64, ptr %p_cnt, align 8
  %le8 = icmp sle i64 %cnt, 8
  %le16 = icmp sle i64 %cnt, 16
  %eb16 = select i1 %le16, i32 2, i32 8
  %eb = select i1 %le8, i32 1, i32 %eb16
  %sb = zext i32 %eb to i64
  %p_eb = getelementptr inbounds %AotType, ptr %ty_bs, i32 0, i32 1
  store i32 %eb, ptr %p_eb, align 4
  %p_sb = getelementptr inbounds %AotType, ptr %ty_bs, i32 0, i32 2
  store i64 %sb, ptr %p_sb, align 8
  ret ptr %ty_bs

chk_fset:
  ; AST_FUNC_SET (35): [D -> R] -> TY_FUNC (6)
  %is_fs = icmp eq i32 %k, 35
  br i1 %is_fs, label %do_fset, label %chk_rset

do_fset:
  %fs_c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fs_c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %fs_dom_n = load ptr, ptr %fs_c0p, align 8
  %fs_cod_n = load ptr, ptr %fs_c1p, align 8
  %dom_v = call ptr @ac_eval_const_ast(ptr %cg, ptr %fs_dom_n)
  %d2 = add i32 %depth, 1
  %cod_ty = call ptr @ac_type_from_ast(ptr %cg, ptr %fs_cod_n, i32 %d2)
  %cok = icmp ne ptr %cod_ty, null
  br i1 %cok, label %build_func, label %ret_null

build_func:
  %ty_fn = call ptr @ac_new_type(ptr %cg, i32 6)
  %fok = call i32 @ac_fill_domain(ptr %cg, ptr %ty_fn, ptr %dom_v)
  %fdok = icmp ne i32 %fok, 0
  br i1 %fdok, label %finish_fn, label %ret_null

finish_fn:
  %p_fc = getelementptr inbounds %AotType, ptr %ty_fn, i32 0, i32 7
  %fc = load i64, ptr %p_fc, align 8
  %p_csb = getelementptr inbounds %AotType, ptr %cod_ty, i32 0, i32 2
  %csb = load i64, ptr %p_csb, align 8
  %fsb = mul i64 %fc, %csb
  %p_fsb = getelementptr inbounds %AotType, ptr %ty_fn, i32 0, i32 2
  store i64 %fsb, ptr %p_fsb, align 8
  %p_fsub = getelementptr inbounds %AotType, ptr %ty_fn, i32 0, i32 5
  store ptr %cod_ty, ptr %p_fsub, align 8
  ret ptr %ty_fn

chk_rset:
  ; AST_RECORD_SET (31): [f1: T1, f2: T2, ...] -> TY_RECORD (5)
  %is_rs = icmp eq i32 %k, 31
  br i1 %is_rs, label %do_rset, label %chk_seq_call

do_rset:
  %p_rit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_rcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rit = load ptr, ptr %p_rit, align 8
  %rcn = load i64, ptr %p_rcn, align 8
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %fbytes = mul i64 %rcn, 16
  %farr = call ptr @arena_alloc(ptr %ar, i64 %fbytes)
  br label %rs_loop

rs_loop:
  %ri = phi i64 [ 0, %do_rset ], [ %ri1, %rs_store ]
  %roff = phi i64 [ 0, %do_rset ], [ %roff1, %rs_store ]
  %rdone = icmp sge i64 %ri, %rcn
  br i1 %rdone, label %rs_done, label %rs_body

rs_body:
  %fp_n = getelementptr inbounds ptr, ptr %rit, i64 %ri
  %fn = load ptr, ptr %fp_n, align 8
  %fsym_p = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 1
  %fsym = load i32, ptr %fsym_p, align 4
  %fval_p = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 5
  %fval_n = load ptr, ptr %fval_p, align 8
  %d3 = add i32 %depth, 1
  %fty = call ptr @ac_type_from_ast(ptr %cg, ptr %fval_n, i32 %d3)
  %ftok = icmp ne ptr %fty, null
  br i1 %ftok, label %rs_store, label %ret_null

rs_store:
  %dst_f = getelementptr inbounds %AotField, ptr %farr, i64 %ri
  %df0 = getelementptr inbounds %AotField, ptr %dst_f, i32 0, i32 0
  store i32 %fsym, ptr %df0, align 4
  %df1 = getelementptr inbounds %AotField, ptr %dst_f, i32 0, i32 1
  %roff32 = trunc i64 %roff to i32
  store i32 %roff32, ptr %df1, align 4
  %df2 = getelementptr inbounds %AotField, ptr %dst_f, i32 0, i32 2
  store ptr %fty, ptr %df2, align 8
  %p_ftsb = getelementptr inbounds %AotType, ptr %fty, i32 0, i32 2
  %ftsb = load i64, ptr %p_ftsb, align 8
  %roff1 = add i64 %roff, %ftsb
  %ri1 = add i64 %ri, 1
  br label %rs_loop

rs_done:
  %ty_rec = call ptr @ac_new_type(ptr %cg, i32 5)
  %pr2 = getelementptr inbounds %AotType, ptr %ty_rec, i32 0, i32 2
  store i64 %roff, ptr %pr2, align 8
  %pr5 = getelementptr inbounds %AotType, ptr %ty_rec, i32 0, i32 5
  store ptr %farr, ptr %pr5, align 8
  %pr7 = getelementptr inbounds %AotType, ptr %ty_rec, i32 0, i32 7
  store i64 %rcn, ptr %pr7, align 8
  ret ptr %ty_rec

chk_seq_call:
  ; AST_CALL (40) Seq(T) -> TY_SEQ (7) with default max_len=16 (refined by Len(v) <= C)
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %do_chk_seq, label %eval_as_set

do_chk_seq:
  %slen_p = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %op, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  %is_3 = icmp eq i64 %slen, 3
  br i1 %is_3, label %chk_seq_name, label %eval_as_set

chk_seq_name:
  %sc0 = load i8, ptr %sptr, align 1
  %sp1 = getelementptr inbounds i8, ptr %sptr, i64 1
  %sc1 = load i8, ptr %sp1, align 1
  %sp2 = getelementptr inbounds i8, ptr %sptr, i64 2
  %sc2 = load i8, ptr %sp2, align 1
  %m0 = icmp eq i8 %sc0, 83
  %m1 = icmp eq i8 %sc1, 101
  %m2 = icmp eq i8 %sc2, 113
  %m01 = and i1 %m0, %m1
  %is_seq = and i1 %m01, %m2
  br i1 %is_seq, label %build_seq, label %eval_as_set

build_seq:
  %p_sit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %sit = load ptr, ptr %p_sit, align 8
  %arg0 = load ptr, ptr %sit, align 8
  %d4 = add i32 %depth, 1
  %ety = call ptr @ac_type_from_ast(ptr %cg, ptr %arg0, i32 %d4)
  %eok = icmp ne ptr %ety, null
  br i1 %eok, label %finish_seq, label %ret_null

finish_seq:
  %ty_sq = call ptr @ac_new_type(ptr %cg, i32 7)
  %p_esb = getelementptr inbounds %AotType, ptr %ety, i32 0, i32 2
  %esb = load i64, ptr %p_esb, align 8
  ; Default max_len = 16 (refined later by Len(v) <= C in TypeOK)
  %sq_data = mul i64 16, %esb
  %sq_sb = add i64 1, %sq_data
  %ps2 = getelementptr inbounds %AotType, ptr %ty_sq, i32 0, i32 2
  store i64 %sq_sb, ptr %ps2, align 8
  %ps4 = getelementptr inbounds %AotType, ptr %ty_sq, i32 0, i32 4
  store i64 16, ptr %ps4, align 8
  %ps5 = getelementptr inbounds %AotType, ptr %ty_sq, i32 0, i32 5
  store ptr %ety, ptr %ps5, align 8
  ret ptr %ty_sq

eval_as_set:
  ; Constant finite set expression: {CT_IDLE, ...}, BOOLEAN, 0..N, Addresses \union {-1}
  %sv = call ptr @ac_eval_const_ast(ptr %cg, ptr %node)
  %sv_ok = icmp ne ptr %sv, null
  br i1 %sv_ok, label %from_val_set, label %ret_null

from_val_set:
  %sv_tp = getelementptr inbounds %Val, ptr %sv, i32 0, i32 0
  %sv_t = load i32, ptr %sv_tp, align 4
  %is_iv2 = icmp eq i32 %sv_t, 8
  br i1 %is_iv2, label %iv_to_int, label %chk_vset2

iv_to_int:
  %iv_lo_p = getelementptr inbounds %Val, ptr %sv, i32 0, i32 3
  %iv_hi_p = getelementptr inbounds %Val, ptr %sv, i32 0, i32 4
  %iv_lo = load i64, ptr %iv_lo_p, align 8
  %iv_hi = load i64, ptr %iv_hi_p, align 8
  %ti = call ptr @ac_make_int_type(ptr %cg, i64 %iv_lo, i64 %iv_hi)
  ret ptr %ti

chk_vset2:
  %is_vs2 = icmp eq i32 %sv_t, 4
  br i1 %is_vs2, label %inspect_vset2, label %ret_null

inspect_vset2:
  %vl_p = getelementptr inbounds %Val, ptr %sv, i32 0, i32 3
  %vl = load i64, ptr %vl_p, align 8
  %vl_ok = icmp sgt i64 %vl, 0
  br i1 %vl_ok, label %chk_elem0, label %ret_null

chk_elem0:
  %vd_p = getelementptr inbounds %Val, ptr %sv, i32 0, i32 5
  %vd = load ptr, ptr %vd_p, align 8
  %ve0 = load ptr, ptr %vd, align 8
  %ve0_tp = getelementptr inbounds %Val, ptr %ve0, i32 0, i32 0
  %ve0_t = load i32, ptr %ve0_tp, align 4
  %is_b = icmp eq i32 %ve0_t, 0
  br i1 %is_b, label %ret_bool, label %chk_i

ret_bool:
  %tb = call ptr @ac_make_bool_type(ptr %cg)
  ret ptr %tb

chk_i:
  %is_i2 = icmp eq i32 %ve0_t, 1
  br i1 %is_i2, label %scan_i2, label %chk_m2

scan_i2:
  %v0_i2p = getelementptr inbounds %Val, ptr %ve0, i32 0, i32 3
  %v0_i2 = load i64, ptr %v0_i2p, align 8
  br label %si2_loop

si2_loop:
  %si = phi i64 [ 1, %scan_i2 ], [ %si1, %si2_next ]
  %smn = phi i64 [ %v0_i2, %scan_i2 ], [ %smn1, %si2_next ]
  %smx = phi i64 [ %v0_i2, %scan_i2 ], [ %smx1, %si2_next ]
  %sdone = icmp sge i64 %si, %vl
  br i1 %sdone, label %si2_done, label %si2_next

si2_next:
  %sep = getelementptr inbounds ptr, ptr %vd, i64 %si
  %se = load ptr, ptr %sep, align 8
  %svp = getelementptr inbounds %Val, ptr %se, i32 0, i32 3
  %sv_i = load i64, ptr %svp, align 8
  %slt = icmp slt i64 %sv_i, %smn
  %smn1 = select i1 %slt, i64 %sv_i, i64 %smn
  %sgt = icmp sgt i64 %sv_i, %smx
  %smx1 = select i1 %sgt, i64 %sv_i, i64 %smx
  %si1 = add i64 %si, 1
  br label %si2_loop

si2_done:
  %ti2 = call ptr @ac_make_int_type(ptr %cg, i64 %smn, i64 %smx)
  ret ptr %ti2

chk_m2:
  %is_m2 = icmp eq i32 %ve0_t, 3
  %is_s2 = icmp eq i32 %ve0_t, 2
  %is_ms2 = or i1 %is_m2, %is_s2
  br i1 %is_ms2, label %reg_models, label %ret_null

reg_models:
  br label %rm_loop

rm_loop:
  %rmi = phi i64 [ 0, %reg_models ], [ %rmi1, %rm_body ]
  %rmdone = icmp sge i64 %rmi, %vl
  br i1 %rmdone, label %rm_done, label %rm_body

rm_body:
  %rmep = getelementptr inbounds ptr, ptr %vd, i64 %rmi
  %rme = load ptr, ptr %rmep, align 8
  %rmsp = getelementptr inbounds %Val, ptr %rme, i32 0, i32 3
  %rms64 = load i64, ptr %rmsp, align 8
  %rms32 = trunc i64 %rms64 to i32
  call i32 @ac_intern_model(ptr %cg, i32 %rms32)
  %rmi1 = add i64 %rmi, 1
  br label %rm_loop

rm_done:
  %tm = call ptr @ac_make_model_type(ptr %cg)
  ret ptr %tm
}

; =============================================================================
; TypeOK Scanner, Init Fallback Schema Inference, and Initial State Packer
; =============================================================================
define internal void @ac_scan_typeok_node(ptr %cg, ptr %node, i32 %depth) {
entry:
  %is_null = icmp eq ptr %node, null
  %too_deep = icmp sgt i32 %depth, 24
  %bad = or i1 %is_null, %too_deep
  br i1 %bad, label %ret_end, label %dispatch

ret_end:
  ret void

dispatch:
  %p_k = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %p_k, align 4
  %p_op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %p_op, align 4

  ; AST_AND_LIST (12)
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %do_and_list, label %chk_bin

do_and_list:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %it = load ptr, ptr %p_it, align 8
  %cn = load i64, ptr %p_cn, align 8
  %d1 = add i32 %depth, 1
  br label %al_loop

al_loop:
  %ai = phi i64 [ 0, %do_and_list ], [ %ai1, %al_body ]
  %adone = icmp sge i64 %ai, %cn
  br i1 %adone, label %ret_end, label %al_body

al_body:
  %ap = getelementptr inbounds ptr, ptr %it, i64 %ai
  %an = load ptr, ptr %ap, align 8
  call void @ac_scan_typeok_node(ptr %cg, ptr %an, i32 %d1)
  %ai1 = add i64 %ai, 1
  br label %al_loop

chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_ident

do_bin:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c0 = load ptr, ptr %p_c0, align 8
  %c1 = load ptr, ptr %p_c1, align 8
  ; BOP_AND (1)
  %is_and = icmp eq i32 %op, 1
  br i1 %is_and, label %do_band, label %chk_in

do_band:
  %d2 = add i32 %depth, 1
  call void @ac_scan_typeok_node(ptr %cg, ptr %c0, i32 %d2)
  call void @ac_scan_typeok_node(ptr %cg, ptr %c1, i32 %d2)
  ret void

chk_in:
  ; BOP_IN (18): var \in TypeExpr
  %is_in = icmp eq i32 %op, 18
  br i1 %is_in, label %do_in, label %chk_le

do_in:
  %c0_kp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 0
  %c0_k = load i32, ptr %c0_kp, align 4
  %c0_is_id = icmp eq i32 %c0_k, 4
  br i1 %c0_is_id, label %chk_var_in, label %ret_end

chk_var_in:
  %c0_sp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %c0_s = load i32, ptr %c0_sp, align 4
  %p_mod = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %vidx = call i32 @module_find_var(ptr %mod, i32 %c0_s)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %infer_var_ty, label %ret_end

infer_var_ty:
  %p_vt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  %vt = load ptr, ptr %p_vt, align 8
  %v64 = sext i32 %vidx to i64
  %vslot = getelementptr inbounds ptr, ptr %vt, i64 %v64
  %existing = load ptr, ptr %vslot, align 8
  %has_ex = icmp ne ptr %existing, null
  br i1 %has_ex, label %ret_end, label %do_infer_v

do_infer_v:
  %ty = call ptr @ac_type_from_ast(ptr %cg, ptr %c1, i32 0)
  %tok = icmp ne ptr %ty, null
  br i1 %tok, label %store_vty, label %ret_end

store_vty:
  store ptr %ty, ptr %vslot, align 8
  ret void

chk_le:
  ; BOP_LE (8): Len(var) <= ConstExpr -> refine TY_SEQ max_len
  %is_le = icmp eq i32 %op, 8
  br i1 %is_le, label %do_le, label %ret_end

do_le:
  %l0_kp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 0
  %l0_k = load i32, ptr %l0_kp, align 4
  %l0_call = icmp eq i32 %l0_k, 40
  br i1 %l0_call, label %chk_len_call, label %ret_end

chk_len_call:
  %l0_sp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %l0_s = load i32, ptr %l0_sp, align 4
  %llen_p = alloca i64, align 8
  %lstr = call ptr @intern_get_str(i32 %l0_s, ptr %llen_p)
  %llen = load i64, ptr %llen_p, align 8
  %is3 = icmp eq i64 %llen, 3
  br i1 %is3, label %chk_len_nm, label %ret_end

chk_len_nm:
  %lc0 = load i8, ptr %lstr, align 1
  %lp1 = getelementptr inbounds i8, ptr %lstr, i64 1
  %lc1 = load i8, ptr %lp1, align 1
  %lp2 = getelementptr inbounds i8, ptr %lstr, i64 2
  %lc2 = load i8, ptr %lp2, align 1
  %lm0 = icmp eq i8 %lc0, 76
  %lm1 = icmp eq i8 %lc1, 101
  %lm2 = icmp eq i8 %lc2, 110
  %lm01 = and i1 %lm0, %lm1
  %is_len = and i1 %lm01, %lm2
  br i1 %is_len, label %refine_seq_len, label %ret_end

refine_seq_len:
  %p_lit = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 8
  %lit = load ptr, ptr %p_lit, align 8
  %larg = load ptr, ptr %lit, align 8
  %lak_p = getelementptr inbounds %AstNode, ptr %larg, i32 0, i32 0
  %lak = load i32, ptr %lak_p, align 4
  %la_id = icmp eq i32 %lak, 4
  br i1 %la_id, label %refine_seq_v, label %ret_end

refine_seq_v:
  %las_p = getelementptr inbounds %AstNode, ptr %larg, i32 0, i32 1
  %las = load i32, ptr %las_p, align 4
  %pm2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %m2 = load ptr, ptr %pm2, align 8
  %svi = call i32 @module_find_var(ptr %m2, i32 %las)
  %sv_ok = icmp sge i32 %svi, 0
  br i1 %sv_ok, label %refine_seq_c, label %ret_end

refine_seq_c:
  %bound_v = call ptr @ac_eval_const_ast(ptr %cg, ptr %c1)
  %bv_ok = icmp ne ptr %bound_v, null
  br i1 %bv_ok, label %refine_seq_apply, label %ret_end

refine_seq_apply:
  %bv_tp = getelementptr inbounds %Val, ptr %bound_v, i32 0, i32 0
  %bv_t = load i32, ptr %bv_tp, align 4
  %bv_int = icmp eq i32 %bv_t, 1
  br i1 %bv_int, label %refine_seq_do, label %ret_end

refine_seq_do:
  %bv_vp = getelementptr inbounds %Val, ptr %bound_v, i32 0, i32 3
  %maxl = load i64, ptr %bv_vp, align 8
  %p_vt2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  %vt2 = load ptr, ptr %p_vt2, align 8
  %sv64 = sext i32 %svi to i64
  %svslot = getelementptr inbounds ptr, ptr %vt2, i64 %sv64
  %sty = load ptr, ptr %svslot, align 8
  %sty_ok = icmp ne ptr %sty, null
  br i1 %sty_ok, label %chk_sty_seq, label %ret_end

chk_sty_seq:
  %stk_p = getelementptr inbounds %AotType, ptr %sty, i32 0, i32 0
  %stk = load i32, ptr %stk_p, align 4
  %is_sqt = icmp eq i32 %stk, 7
  br i1 %is_sqt, label %update_sq, label %ret_end

update_sq:
  %sub_p = getelementptr inbounds %AotType, ptr %sty, i32 0, i32 5
  %sub = load ptr, ptr %sub_p, align 8
  %esb_p = getelementptr inbounds %AotType, ptr %sub, i32 0, i32 2
  %esb = load i64, ptr %esb_p, align 8
  %dbytes = mul i64 %maxl, %esb
  %tbytes = add i64 1, %dbytes
  %p_hi = getelementptr inbounds %AotType, ptr %sty, i32 0, i32 4
  store i64 %maxl, ptr %p_hi, align 8
  %p_sb = getelementptr inbounds %AotType, ptr %sty, i32 0, i32 2
  store i64 %tbytes, ptr %p_sb, align 8
  ret void

chk_ident:
  ; AST_IDENT (4): follow 0-arg operator (e.g. LD_TypeOK, StorageTypeOK)
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %follow_id, label %ret_end

follow_id:
  %pm3 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %m3 = load ptr, ptr %pm3, align 8
  %od = call ptr @module_find_op(ptr %m3, i32 %op)
  %has_od = icmp ne ptr %od, null
  br i1 %has_od, label %chk_od0, label %ret_end

chk_od0:
  %odc_p = getelementptr inbounds %AstNode, ptr %od, i32 0, i32 9
  %odc = load i64, ptr %odc_p, align 8
  %is0 = icmp eq i64 %odc, 0
  br i1 %is0, label %rec_od, label %ret_end

rec_od:
  %odb_p = getelementptr inbounds %AstNode, ptr %od, i32 0, i32 5
  %odb = load ptr, ptr %odb_p, align 8
  %d3 = add i32 %depth, 1
  call void @ac_scan_typeok_node(ptr %cg, ptr %odb, i32 %d3)
  ret void
}

; Fallback: infer %AotType from an initial %Val* (when not in TypeOK)
define internal ptr @ac_type_from_val(ptr %cg, ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_null, label %chk

ret_null:
  ret ptr null

chk:
  %tp = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %t = load i32, ptr %tp, align 4
  switch i32 %t, label %ret_null [
    i32 0, label %t_bool
    i32 1, label %t_int
    i32 2, label %t_mod
    i32 3, label %t_mod
    i32 6, label %t_rec
  ]

t_bool:
  %tb = call ptr @ac_make_bool_type(ptr %cg)
  ret ptr %tb

t_int:
  ; Without TypeOK bounds, use full 8-byte i64
  %ti = call ptr @ac_make_int_type(ptr %cg, i64 -1000000, i64 1000000)
  ret ptr %ti

t_mod:
  %sp = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %s64 = load i64, ptr %sp, align 8
  %s32 = trunc i64 %s64 to i32
  call i32 @ac_intern_model(ptr %cg, i32 %s32)
  %tm = call ptr @ac_make_model_type(ptr %cg)
  ret ptr %tm

t_rec:
  %lp = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %len = load i64, ptr %lp, align 8
  %dp = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %dat = load ptr, ptr %dp, align 8
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %fb = mul i64 %len, 16
  %farr = call ptr @arena_alloc(ptr %ar, i64 %fb)
  br label %rl

rl:
  %ri = phi i64 [ 0, %t_rec ], [ %ri1, %rstore ]
  %roff = phi i64 [ 0, %t_rec ], [ %roff1, %rstore ]
  %rd = icmp sge i64 %ri, %len
  br i1 %rd, label %rdone, label %rbody

rbody:
  %kv = getelementptr inbounds %KVEntry, ptr %dat, i64 %ri
  %kp = getelementptr inbounds %KVEntry, ptr %kv, i32 0, i32 0
  %vp = getelementptr inbounds %KVEntry, ptr %kv, i32 0, i32 1
  %kv_k = load ptr, ptr %kp, align 8
  %kv_v = load ptr, ptr %vp, align 8
  %ks_p = getelementptr inbounds %Val, ptr %kv_k, i32 0, i32 3
  %ks64 = load i64, ptr %ks_p, align 8
  %ks32 = trunc i64 %ks64 to i32
  %fty = call ptr @ac_type_from_val(ptr %cg, ptr %kv_v)
  %fok = icmp ne ptr %fty, null
  br i1 %fok, label %rstore, label %ret_null

rstore:
  %df = getelementptr inbounds %AotField, ptr %farr, i64 %ri
  %df0 = getelementptr inbounds %AotField, ptr %df, i32 0, i32 0
  store i32 %ks32, ptr %df0, align 4
  %df1 = getelementptr inbounds %AotField, ptr %df, i32 0, i32 1
  %ro32 = trunc i64 %roff to i32
  store i32 %ro32, ptr %df1, align 4
  %df2 = getelementptr inbounds %AotField, ptr %df, i32 0, i32 2
  store ptr %fty, ptr %df2, align 8
  %fsb_p = getelementptr inbounds %AotType, ptr %fty, i32 0, i32 2
  %fsb = load i64, ptr %fsb_p, align 8
  %roff1 = add i64 %roff, %fsb
  %ri1 = add i64 %ri, 1
  br label %rl

rdone:
  %tr = call ptr @ac_new_type(ptr %cg, i32 5)
  %pr2 = getelementptr inbounds %AotType, ptr %tr, i32 0, i32 2
  store i64 %roff, ptr %pr2, align 8
  %pr5 = getelementptr inbounds %AotType, ptr %tr, i32 0, i32 5
  store ptr %farr, ptr %pr5, align 8
  %pr7 = getelementptr inbounds %AotType, ptr %tr, i32 0, i32 7
  store i64 %len, ptr %pr7, align 8
  ret ptr %tr
}

; Lookup domain index (0..count-1) of a %Val* key in a TY_BITSET or TY_FUNC %AotType*
; Returns -1 if not found.
define internal i64 @ac_domain_idx_of_val(ptr %cg, ptr %ty, ptr %kv) {
entry:
  %p_keys = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %keys = load ptr, ptr %p_keys, align 8
  %p_cnt = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %cnt = load i64, ptr %p_cnt, align 8
  %is_int = icmp eq ptr %keys, null
  br i1 %is_int, label %int_dom, label %mod_dom

int_dom:
  %p_lo = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %vp = getelementptr inbounds %Val, ptr %kv, i32 0, i32 3
  %v = load i64, ptr %vp, align 8
  %idx = sub i64 %v, %lo
  %ok0 = icmp sge i64 %idx, 0
  %ok1 = icmp slt i64 %idx, %cnt
  %ok = and i1 %ok0, %ok1
  %res = select i1 %ok, i64 %idx, i64 -1
  ret i64 %res

mod_dom:
  %sp = getelementptr inbounds %Val, ptr %kv, i32 0, i32 3
  %s64 = load i64, ptr %sp, align 8
  %s32 = trunc i64 %s64 to i32
  %mid = call i32 @ac_intern_model(ptr %cg, i32 %s32)
  br label %mloop

mloop:
  %i = phi i64 [ 0, %mod_dom ], [ %i1, %mnext ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %mfail, label %mchk

mchk:
  %kp = getelementptr inbounds i32, ptr %keys, i64 %i
  %km = load i32, ptr %kp, align 4
  %eq = icmp eq i32 %km, %mid
  br i1 %eq, label %mhit, label %mnext

mhit:
  ret i64 %i

mnext:
  %i1 = add i64 %i, 1
  br label %mloop

mfail:
  ret i64 -1
}

; Pack a %Val* into raw bytes at %dst according to %AotType* %ty.
; Returns 1 on success, 0 on mismatch.
define internal i32 @ac_pack_val(ptr %cg, ptr %ty, ptr %v, ptr %dst) {
entry:
  %p_k = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 0
  %k = load i32, ptr %p_k, align 4
  %p_eb = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 1
  %eb = load i32, ptr %p_eb, align 4
  switch i32 %k, label %fail [
    i32 1, label %p_int
    i32 2, label %p_bool
    i32 3, label %p_mod
    i32 4, label %p_bs
    i32 5, label %p_rec
    i32 6, label %p_fn
    i32 7, label %p_seq
  ]

fail:
  ret i32 0

p_int:
  %iv_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %iv = load i64, ptr %iv_p, align 8
  %is1 = icmp eq i32 %eb, 1
  br i1 %is1, label %pi1, label %pi8
pi1:
  %iv8 = trunc i64 %iv to i8
  store i8 %iv8, ptr %dst, align 1
  ret i32 1
pi8:
  store i64 %iv, ptr %dst, align 1
  ret i32 1

p_bool:
  %bv_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %bv = load i64, ptr %bv_p, align 8
  %bv8 = trunc i64 %bv to i8
  store i8 %bv8, ptr %dst, align 1
  ret i32 1

p_mod:
  %mv_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %mv64 = load i64, ptr %mv_p, align 8
  %mv32 = trunc i64 %mv64 to i32
  %mid = call i32 @ac_intern_model(ptr %cg, i32 %mv32)
  %mid8 = trunc i32 %mid to i8
  store i8 %mid8, ptr %dst, align 1
  ret i32 1

p_bs:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %slen_p = alloca i64, align 8
  %sarr = call ptr @val_set_to_array(ptr %ar, ptr %v, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  br label %bs_loop

bs_loop:
  %bi = phi i64 [ 0, %p_bs ], [ %bi1, %bs_next ]
  %mask = phi i64 [ 0, %p_bs ], [ %mask1, %bs_next ]
  %bdone = icmp sge i64 %bi, %slen
  br i1 %bdone, label %bs_store, label %bs_body

bs_body:
  %bep = getelementptr inbounds ptr, ptr %sarr, i64 %bi
  %be = load ptr, ptr %bep, align 8
  %bidx = call i64 @ac_domain_idx_of_val(ptr %cg, ptr %ty, ptr %be)
  %bok = icmp sge i64 %bidx, 0
  br i1 %bok, label %bs_next, label %fail

bs_next:
  %bit = shl i64 1, %bidx
  %mask1 = or i64 %mask, %bit
  %bi1 = add i64 %bi, 1
  br label %bs_loop

bs_store:
  %bs1 = icmp eq i32 %eb, 1
  br i1 %bs1, label %st_bs1, label %chk_bs2
st_bs1:
  %m8 = trunc i64 %mask to i8
  store i8 %m8, ptr %dst, align 1
  ret i32 1
chk_bs2:
  %bs2 = icmp eq i32 %eb, 2
  br i1 %bs2, label %st_bs2, label %st_bs8
st_bs2:
  %m16 = trunc i64 %mask to i16
  store i16 %m16, ptr %dst, align 1
  ret i32 1
st_bs8:
  store i64 %mask, ptr %dst, align 1
  ret i32 1

p_rec:
  %p_farr = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %farr = load ptr, ptr %p_farr, align 8
  %p_fcnt = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %fcnt = load i64, ptr %p_fcnt, align 8
  %p_ar2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar2 = load ptr, ptr %p_ar2, align 8
  br label %rec_loop

rec_loop:
  %ri = phi i64 [ 0, %p_rec ], [ %ri1, %rec_next ]
  %rdone = icmp sge i64 %ri, %fcnt
  br i1 %rdone, label %ret_ok, label %rec_body

rec_body:
  %fld = getelementptr inbounds %AotField, ptr %farr, i64 %ri
  %fsym_p = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 0
  %foff_p = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 1
  %fty_p  = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 2
  %fsym = load i32, ptr %fsym_p, align 4
  %foff32 = load i32, ptr %foff_p, align 4
  %foff = zext i32 %foff32 to i64
  %fty = load ptr, ptr %fty_p, align 8
  %kstr = call ptr @val_make_str(ptr %ar2, i32 %fsym)
  %fval = call ptr @val_func_apply(ptr %v, ptr %kstr)
  %fv_ok = icmp ne ptr %fval, null
  br i1 %fv_ok, label %rec_pack, label %fail

rec_pack:
  %fdst = getelementptr inbounds i8, ptr %dst, i64 %foff
  %prc = call i32 @ac_pack_val(ptr %cg, ptr %fty, ptr %fval, ptr %fdst)
  %pok = icmp ne i32 %prc, 0
  br i1 %pok, label %rec_next, label %fail

rec_next:
  %ri1 = add i64 %ri, 1
  br label %rec_loop

p_fn:
  %p_sub = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %sub = load ptr, ptr %p_sub, align 8
  %p_ssb = getelementptr inbounds %AotType, ptr %sub, i32 0, i32 2
  %ssb = load i64, ptr %p_ssb, align 8
  %p_keys = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %keys = load ptr, ptr %p_keys, align 8
  %p_dcnt = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %dcnt = load i64, ptr %p_dcnt, align 8
  %p_lo = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %p_ar3 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar3 = load ptr, ptr %p_ar3, align 8
  %p_msyms = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 11
  %msyms = load ptr, ptr %p_msyms, align 8
  br label %fn_loop

fn_loop:
  %fi = phi i64 [ 0, %p_fn ], [ %fi1, %fn_next ]
  %fdone = icmp sge i64 %fi, %dcnt
  br i1 %fdone, label %ret_ok, label %fn_body

fn_body:
  %is_idom = icmp eq ptr %keys, null
  br i1 %is_idom, label %fn_k_int, label %fn_k_mod

fn_k_int:
  %ki = add i64 %lo, %fi
  %kv_i = call ptr @val_make_int(ptr %ar3, i64 %ki)
  br label %fn_apply

fn_k_mod:
  %kmp = getelementptr inbounds i32, ptr %keys, i64 %fi
  %kmid = load i32, ptr %kmp, align 4
  %km64 = sext i32 %kmid to i64
  %ksp = getelementptr inbounds i32, ptr %msyms, i64 %km64
  %ksym = load i32, ptr %ksp, align 4
  %kv_m = call ptr @val_make_model(ptr %ar3, i32 %ksym)
  br label %fn_apply

fn_apply:
  %kv_a = phi ptr [ %kv_i, %fn_k_int ], [ %kv_m, %fn_k_mod ]
  %fv_a = call ptr @val_func_apply(ptr %v, ptr %kv_a)
  %fva_ok = icmp ne ptr %fv_a, null
  br i1 %fva_ok, label %fn_pack, label %fail

fn_pack:
  %foff_f = mul i64 %fi, %ssb
  %fdst_f = getelementptr inbounds i8, ptr %dst, i64 %foff_f
  %fprc = call i32 @ac_pack_val(ptr %cg, ptr %sub, ptr %fv_a, ptr %fdst_f)
  %fpok = icmp ne i32 %fprc, 0
  br i1 %fpok, label %fn_next, label %fail

fn_next:
  %fi1 = add i64 %fi, 1
  br label %fn_loop

p_seq:
  %p_qsub = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %qsub = load ptr, ptr %p_qsub, align 8
  %p_qesb = getelementptr inbounds %AotType, ptr %qsub, i32 0, i32 2
  %qesb = load i64, ptr %p_qesb, align 8
  %p_qmax = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 4
  %qmax = load i64, ptr %p_qmax, align 8
  %p_qlen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %qlen = load i64, ptr %p_qlen, align 8
  %qok = icmp sle i64 %qlen, %qmax
  br i1 %qok, label %q_store_len, label %fail

q_store_len:
  %qlen8 = trunc i64 %qlen to i8
  store i8 %qlen8, ptr %dst, align 1
  %p_qdat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %qdat = load ptr, ptr %p_qdat, align 8
  br label %q_loop

q_loop:
  %qi = phi i64 [ 0, %q_store_len ], [ %qi1, %q_next ]
  %qdone = icmp sge i64 %qi, %qlen
  br i1 %qdone, label %ret_ok, label %q_body

q_body:
  %qep = getelementptr inbounds ptr, ptr %qdat, i64 %qi
  %qe = load ptr, ptr %qep, align 8
  %qoff0 = mul i64 %qi, %qesb
  %qoff = add i64 1, %qoff0
  %qdst = getelementptr inbounds i8, ptr %dst, i64 %qoff
  %qprc = call i32 @ac_pack_val(ptr %cg, ptr %qsub, ptr %qe, ptr %qdst)
  %qpok = icmp ne i32 %qprc, 0
  br i1 %qpok, label %q_next, label %fail

q_next:
  %qi1 = add i64 %qi, 1
  br label %q_loop

ret_ok:
  ret i32 1
}

; =============================================================================
; Part 3: Low-Level LLVM IR Emission Primitives & Scope/Value Helpers
; =============================================================================
@.s_sp2       = private unnamed_addr constant [3 x i8]  c"  \00"
@.s_eq_sp     = private unnamed_addr constant [4 x i8]  c" = \00"
@.s_gep_i8    = private unnamed_addr constant [32 x i8] c"getelementptr inbounds i8, ptr \00"
@.s_c_i64     = private unnamed_addr constant [7 x i8]  c", i64 \00"
@.s_ld_i8     = private unnamed_addr constant [14 x i8] c"load i8, ptr \00"
@.s_ld_i16    = private unnamed_addr constant [15 x i8] c"load i16, ptr \00"
@.s_ld_i64    = private unnamed_addr constant [15 x i8] c"load i64, ptr \00"
@.s_al1       = private unnamed_addr constant [11 x i8] c", align 1\0A\00"
@.s_al8       = private unnamed_addr constant [11 x i8] c", align 8\0A\00"
@.s_sext8     = private unnamed_addr constant [9 x i8]  c"sext i8 \00"
@.s_zext8     = private unnamed_addr constant [9 x i8]  c"zext i8 \00"
@.s_zext16    = private unnamed_addr constant [10 x i8] c"zext i16 \00"
@.s_zext1     = private unnamed_addr constant [9 x i8]  c"zext i1 \00"
@.s_to_i64    = private unnamed_addr constant [9 x i8]  c" to i64\0A\00"
@.s_tr_i8     = private unnamed_addr constant [11 x i8] c"trunc i64 \00"
@.s_to_i8     = private unnamed_addr constant [8 x i8]  c" to i8\0A\00"
@.s_to_i16    = private unnamed_addr constant [9 x i8]  c" to i16\0A\00"
@.s_st_i8     = private unnamed_addr constant [12 x i8] c"  store i8 \00"
@.s_st_i16    = private unnamed_addr constant [13 x i8] c"  store i16 \00"
@.s_st_i64    = private unnamed_addr constant [13 x i8] c"  store i64 \00"
@.s_c_ptr     = private unnamed_addr constant [7 x i8]  c", ptr \00"
@.s_memcpy1   = private unnamed_addr constant [40 x i8] c"  call void @llvm.memcpy.p0.p0.i64(ptr \00"
@.s_memcpy2   = private unnamed_addr constant [13 x i8] c", i1 false)\0A\00"
@.s_i64_sp    = private unnamed_addr constant [6 x i8]  c" i64 \00"
@.s_comma_sp  = private unnamed_addr constant [3 x i8]  c", \00"
@.s_add_0     = private unnamed_addr constant [12 x i8] c"add i64 0, \00"
@.s_icmp      = private unnamed_addr constant [6 x i8]  c"icmp \00"
@.s_br_lbl    = private unnamed_addr constant [12 x i8] c"  br label \00"
@.s_icmp_ne0  = private unnamed_addr constant [13 x i8] c"icmp ne i64 \00"
@.s_c0_nl     = private unnamed_addr constant [5 x i8]  c", 0\0A\00"
@.s_br_i1     = private unnamed_addr constant [9 x i8]  c"  br i1 \00"
@.s_c_lbl     = private unnamed_addr constant [9 x i8]  c", label \00"
@.s_alloca_b1 = private unnamed_addr constant [9 x i8]  c"alloca [\00"
@.s_alloca_b2 = private unnamed_addr constant [17 x i8] c" x i8], align 8\0A\00"
@.s_alloca_i64= private unnamed_addr constant [21 x i8] c"alloca i64, align 8\0A\00"
@.s_select_1  = private unnamed_addr constant [11 x i8] c"select i1 \00"
@.s_c_i64_sp  = private unnamed_addr constant [7 x i8]  c", i64 \00"
@.s_op_add    = private unnamed_addr constant [4 x i8]  c"add\00"
@.s_op_sub    = private unnamed_addr constant [4 x i8]  c"sub\00"
@.s_op_mul    = private unnamed_addr constant [4 x i8]  c"mul\00"
@.s_op_sdiv   = private unnamed_addr constant [5 x i8]  c"sdiv\00"
@.s_op_srem   = private unnamed_addr constant [5 x i8]  c"srem\00"
@.s_op_and    = private unnamed_addr constant [4 x i8]  c"and\00"
@.s_op_or     = private unnamed_addr constant [3 x i8]  c"or\00"
@.s_op_xor    = private unnamed_addr constant [4 x i8]  c"xor\00"
@.s_op_shl    = private unnamed_addr constant [4 x i8]  c"shl\00"
@.s_op_lshr   = private unnamed_addr constant [5 x i8]  c"lshr\00"
@.s_pr_eq     = private unnamed_addr constant [3 x i8]  c"eq\00"
@.s_pr_ne     = private unnamed_addr constant [3 x i8]  c"ne\00"
@.s_pr_slt    = private unnamed_addr constant [4 x i8]  c"slt\00"
@.s_pr_sle    = private unnamed_addr constant [4 x i8]  c"sle\00"
@.s_pr_sgt    = private unnamed_addr constant [4 x i8]  c"sgt\00"
@.s_pr_sge    = private unnamed_addr constant [4 x i8]  c"sge\00"
@.s_ctpop     = private unnamed_addr constant [30 x i8] c"call i64 @llvm.ctpop.i64(i64 \00"
@.s_cttz      = private unnamed_addr constant [29 x i8] c"call i64 @llvm.cttz.i64(i64 \00"
@.s_ctlz      = private unnamed_addr constant [29 x i8] c"call i64 @llvm.ctlz.i64(i64 \00"
@.s_c_i1_t    = private unnamed_addr constant [12 x i8] c", i1 true)\0A\00"
@.s_rp_nl     = private unnamed_addr constant [3 x i8]  c")\0A\00"
; MLIR emission constants
@.m_c_i64 = private unnamed_addr constant [16 x i8] c"arith.constant \00"
@.m_colon_i64 = private unnamed_addr constant [8 x i8]  c" : i64\0A\00"
@.m_colon_i32 = private unnamed_addr constant [8 x i8]  c" : i32\0A\00"
@.m_colon_idx = private unnamed_addr constant [10 x i8] c" : index\0A\00"
@.m_addi = private unnamed_addr constant [12 x i8] c"arith.addi \00"
@.m_subi = private unnamed_addr constant [12 x i8] c"arith.subi \00"
@.m_muli = private unnamed_addr constant [12 x i8] c"arith.muli \00"
@.m_divsi = private unnamed_addr constant [13 x i8] c"arith.divsi \00"
@.m_remsi = private unnamed_addr constant [13 x i8] c"arith.remsi \00"
@.m_andi = private unnamed_addr constant [12 x i8] c"arith.andi \00"
@.m_ori = private unnamed_addr constant [11 x i8] c"arith.ori \00"
@.m_xori = private unnamed_addr constant [12 x i8] c"arith.xori \00"
@.m_shli = private unnamed_addr constant [12 x i8] c"arith.shli \00"
@.m_shrui = private unnamed_addr constant [13 x i8] c"arith.shrui \00"
@.m_shrsi = private unnamed_addr constant [13 x i8] c"arith.shrsi \00"
@.m_cmpi = private unnamed_addr constant [12 x i8] c"arith.cmpi \00"
@.m_extui1 = private unnamed_addr constant [13 x i8] c"arith.extui \00"
@.m_i1_i64 = private unnamed_addr constant [14 x i8] c" : i1 to i64\0A\00"
@.m_i32_i64 = private unnamed_addr constant [15 x i8] c" : i32 to i64\0A\00"
@.m_trunci = private unnamed_addr constant [14 x i8] c"arith.trunci \00"
@.m_i64_i32 = private unnamed_addr constant [15 x i8] c" : i64 to i32\0A\00"
@.m_idxcast = private unnamed_addr constant [18 x i8] c"arith.index_cast \00"
@.m_i64_idx = private unnamed_addr constant [17 x i8] c" : i64 to index\0A\00"
@.m_idx_i64 = private unnamed_addr constant [17 x i8] c" : index to i64\0A\00"
@.m_select = private unnamed_addr constant [14 x i8] c"arith.select \00"
@.m_cf_br     = private unnamed_addr constant [9 x i8]  c"  cf.br \00"
@.m_cf_cbr = private unnamed_addr constant [14 x i8] c"  cf.cond_br \00"
@.m_ld_scr1 = private unnamed_addr constant [22 x i8] c"memref.load %scratch[\00"
@.m_ld_scr2 = private unnamed_addr constant [25 x i8] c"] : memref<1024xi32, 6>\0A\00"
@.m_st_scr1 = private unnamed_addr constant [16 x i8] c"  memref.store \00"
@.m_st_scr2 = private unnamed_addr constant [12 x i8] c", %scratch[\00"
@.m_for1 = private unnamed_addr constant [11 x i8] c"  scf.for \00"
@.m_for2      = private unnamed_addr constant [4 x i8]  c" = \00"
@.m_for3      = private unnamed_addr constant [5 x i8]  c" to \00"
@.m_for4      = private unnamed_addr constant [7 x i8]  c" step \00"
@.m_for5      = private unnamed_addr constant [4 x i8]  c" {\0A\00"
@.m_for_end   = private unnamed_addr constant [5 x i8]  c"  }\0A\00"
@.m_op_ashr   = private unnamed_addr constant [5 x i8]  c"ashr\00"
@.m_emit_call = private unnamed_addr constant [37 x i8] c"  func.call @aot_emit_gpu(%scratch, \00"
@.m_emit_tail = private unnamed_addr constant [112 x i8] c", %front_out, %visited, %ctrl) : (memref<1024xi32, 6>, i64, memref<?xi32>, memref<?xi32>, memref<?xi32>) -> ()\0A\00"

define internal ptr @ac_mlir_binop_name(ptr %op_cstr) {
entry:
  %e0 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_add)
  br i1 %e0, label %r_add, label %c1
r_add: ret ptr @.m_addi
c1:
  %e1 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_sub)
  br i1 %e1, label %r_sub, label %c2
r_sub: ret ptr @.m_subi
c2:
  %e2 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_mul)
  br i1 %e2, label %r_mul, label %c3
r_mul: ret ptr @.m_muli
c3:
  %e3 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_sdiv)
  br i1 %e3, label %r_div, label %c4
r_div: ret ptr @.m_divsi
c4:
  %e4 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_srem)
  br i1 %e4, label %r_rem, label %c5
r_rem: ret ptr @.m_remsi
c5:
  %e5 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_and)
  br i1 %e5, label %r_and, label %c6
r_and: ret ptr @.m_andi
c6:
  %e6 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_or)
  br i1 %e6, label %r_or, label %c7
r_or: ret ptr @.m_ori
c7:
  %e7 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_xor)
  br i1 %e7, label %r_xor, label %c8
r_xor: ret ptr @.m_xori
c8:
  %e8 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_shl)
  br i1 %e8, label %r_shl, label %c9
r_shl: ret ptr @.m_shli
c9:
  %e9 = call i1 @rt_cstreq(ptr %op_cstr, ptr @.s_op_lshr)
  br i1 %e9, label %r_lshr, label %r_ashr
r_lshr: ret ptr @.m_shrui
r_ashr: ret ptr @.m_shrsi
}

define internal i64 @ac_mlir_const_i32(ptr %cg, i64 %imm) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_c_i64)
  call void @ac_i64(ptr %cg, i64 %imm)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i32)
  ret i64 %r
}

define internal i64 @ac_mlir_const_idx(ptr %cg, i64 %imm) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_c_i64)
  call void @ac_i64(ptr %cg, i64 %imm)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_idx)
  ret i64 %r
}

define internal i64 @ac_mlir_binop_i32(ptr %cg, ptr %mop, i64 %a, i64 %b) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr %mop)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %b)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i32)
  ret i64 %r
}

define internal i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %v) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_idxcast)
  call void @ac_reg(ptr %cg, i64 %v)
  call void @ac_cstr(ptr %cg, ptr @.m_i64_idx)
  ret i64 %r
}

define internal i64 @ac_mlir_idx_to_i64(ptr %cg, i64 %v) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_idxcast)
  call void @ac_reg(ptr %cg, i64 %v)
  call void @ac_cstr(ptr %cg, ptr @.m_idx_i64)
  ret i64 %r
}

define internal i64 @ac_mlir_load_word(ptr %cg, i64 %widx) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_ld_scr1)
  call void @ac_reg(ptr %cg, i64 %widx)
  call void @ac_cstr(ptr %cg, ptr @.m_ld_scr2)
  ret i64 %r
}

define internal void @ac_mlir_store_word(ptr %cg, i64 %widx, i64 %val32) {
entry:
  call void @ac_cstr(ptr %cg, ptr @.m_st_scr1)
  call void @ac_reg(ptr %cg, i64 %val32)
  call void @ac_cstr(ptr %cg, ptr @.m_st_scr2)
  call void @ac_reg(ptr %cg, i64 %widx)
  call void @ac_cstr(ptr %cg, ptr @.m_ld_scr2)
  ret void
}

define internal i64 @ac_mlir_trunc_i32(ptr %cg, i64 %v64) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_trunci)
  call void @ac_reg(ptr %cg, i64 %v64)
  call void @ac_cstr(ptr %cg, ptr @.m_i64_i32)
  ret i64 %r
}

define internal i64 @ac_mlir_extui_i64(ptr %cg, i64 %v32) {
entry:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_extui1)
  call void @ac_reg(ptr %cg, i64 %v32)
  call void @ac_cstr(ptr %cg, ptr @.m_i32_i64)
  ret i64 %r
}

define internal i64 @ac_mlir_load_u8(ptr %cg, i64 %off_reg) {
entry:
  %w64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %off_reg, i64 2)
  %widx = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %w64)
  %w32 = call i64 @ac_mlir_load_word(ptr %cg, i64 %widx)
  %rem = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %off_reg, i64 3)
  %sh64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %rem, i64 3)
  %sh32 = call i64 @ac_mlir_trunc_i32(ptr %cg, i64 %sh64)
  %s32 = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_shrui, i64 %w32, i64 %sh32)
  %c255 = call i64 @ac_mlir_const_i32(ptr %cg, i64 255)
  %b32 = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_andi, i64 %s32, i64 %c255)
  %b64 = call i64 @ac_mlir_extui_i64(ptr %cg, i64 %b32)
  ret i64 %b64
}

define internal void @ac_mlir_store_u8(ptr %cg, i64 %off_reg, i64 %val_reg) {
entry:
  %w64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %off_reg, i64 2)
  %widx = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %w64)
  %w32 = call i64 @ac_mlir_load_word(ptr %cg, i64 %widx)
  %rem = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %off_reg, i64 3)
  %sh64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %rem, i64 3)
  %sh32 = call i64 @ac_mlir_trunc_i32(ptr %cg, i64 %sh64)
  %c255 = call i64 @ac_mlir_const_i32(ptr %cg, i64 255)
  %m1 = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_shli, i64 %c255, i64 %sh32)
  %cm1 = call i64 @ac_mlir_const_i32(ptr %cg, i64 -1)
  %mask = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_xori, i64 %m1, i64 %cm1)
  %cl = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_andi, i64 %w32, i64 %mask)
  %v32 = call i64 @ac_mlir_trunc_i32(ptr %cg, i64 %val_reg)
  %vb = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_andi, i64 %v32, i64 %c255)
  %vs = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_shli, i64 %vb, i64 %sh32)
  %nw = call i64 @ac_mlir_binop_i32(ptr %cg, ptr @.m_ori, i64 %cl, i64 %vs)
  call void @ac_mlir_store_word(ptr %cg, i64 %widx, i64 %nw)
  ret void
}

define internal i64 @ac_emit_select_eq_imm(ptr %cg, i64 %lhs, i64 %cmp_imm, i64 %true_imm, i64 %false_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rc = call i64 @ac_emit_const_i64(ptr %cg, i64 %cmp_imm)
  %rt = call i64 @ac_emit_const_i64(ptr %cg, i64 %true_imm)
  %cmp = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %cmp)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_cmpi)
  call void @ac_cstr(ptr %cg, ptr @.s_pr_eq)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %lhs)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %rc)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  %rs = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rs)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_select)
  call void @ac_reg(ptr %cg, i64 %cmp)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %rt)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %false_reg)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  ret i64 %rs
llvm:
  %rcmp = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rcmp)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_icmp)
  call void @ac_cstr(ptr %cg, ptr @.s_pr_eq)
  call void @ac_cstr(ptr %cg, ptr @.s_i64_sp)
  call void @ac_reg(ptr %cg, i64 %lhs)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_i64(ptr %cg, i64 %cmp_imm)
  call void @ac_nl(ptr %cg)
  %rsel = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rsel)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_select_1)
  call void @ac_reg(ptr %cg, i64 %rcmp)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64_sp)
  call void @ac_i64(ptr %cg, i64 %true_imm)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64_sp)
  call void @ac_reg(ptr %cg, i64 %false_reg)
  call void @ac_nl(ptr %cg)
  ret i64 %rsel
}

define internal i64 @ac_emit_select_ne0(ptr %cg, i64 %cond_i64, i64 %true_reg, i64 %false_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rz = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %cmp = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %cmp)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_cmpi)
  call void @ac_cstr(ptr %cg, ptr @.s_pr_ne)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %cond_i64)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %rz)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  %rs = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rs)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_select)
  call void @ac_reg(ptr %cg, i64 %cmp)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %true_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %false_reg)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  ret i64 %rs
llvm:
  %rcmp = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rcmp)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_icmp)
  call void @ac_cstr(ptr %cg, ptr @.s_pr_ne)
  call void @ac_cstr(ptr %cg, ptr @.s_i64_sp)
  call void @ac_reg(ptr %cg, i64 %cond_i64)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_i64(ptr %cg, i64 0)
  call void @ac_nl(ptr %cg)
  %rsel = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rsel)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_select_1)
  call void @ac_reg(ptr %cg, i64 %rcmp)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64_sp)
  call void @ac_reg(ptr %cg, i64 %true_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64_sp)
  call void @ac_reg(ptr %cg, i64 %false_reg)
  call void @ac_nl(ptr %cg)
  ret i64 %rsel
}

@.s_call_rt_err = private unnamed_addr constant [38 x i8] c"  call void @aot_runtime_err(i32 75)\0A\00"
@.s_smul_ov1    = private unnamed_addr constant [52 x i8] c" = call {i64, i1} @llvm.smul.with.overflow.i64(i64 \00"
@.s_ev_1        = private unnamed_addr constant [27 x i8] c" = extractvalue {i64, i1} \00"
@.s_ev_0        = private unnamed_addr constant [5 x i8]  c", 0\0A\00"
@.s_ev_1suf     = private unnamed_addr constant [5 x i8]  c", 1\0A\00"
@.s_zx1         = private unnamed_addr constant [12 x i8] c" = zext i1 \00"
@.s_zx_to       = private unnamed_addr constant [9 x i8]  c" to i64\0A\00"
@.s_rpnl        = private unnamed_addr constant [3 x i8]  c")\0A\00"

define internal void @ac_emit_trap_if_ne0(ptr %cg, i64 %cond_i64) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %done, label %llvm
llvm:
  %l_bad = call i64 @ac_new_lbl(ptr %cg)
  %l_ok = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %cond_i64, i64 %l_bad, i64 %l_ok)
  call void @ac_lbl_def(ptr %cg, i64 %l_bad)
  call void @ac_cstr(ptr %cg, ptr @.s_call_rt_err)
  call void @ac_emit_br(ptr %cg, i64 %l_ok)
  call void @ac_lbl_def(ptr %cg, i64 %l_ok)
  br label %done
done:
  ret void
}

define internal void @ac_emit_chk_i32(ptr %cg, i64 %val_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %done, label %llvm
llvm:
  %r_lo = call i64 @ac_emit_const_i64(ptr %cg, i64 -2147483648)
  %r_hi = call i64 @ac_emit_const_i64(ptr %cg, i64 2147483647)
  %c_lo = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_slt, i64 %val_reg, i64 %r_lo)
  %c_hi = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sgt, i64 %val_reg, i64 %r_hi)
  %c_ov = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %c_lo, i64 %c_hi)
  call void @ac_emit_trap_if_ne0(ptr %cg, i64 %c_ov)
  br label %done
done:
  ret void
}

define internal i64 @ac_emit_smul_chk(ptr %cg, i64 %lhs_reg, i64 %rhs_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rm = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_mul, i64 %lhs_reg, i64 %rhs_reg)
  ret i64 %rm
llvm:
  %r_pair = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_pair)
  call void @ac_cstr(ptr %cg, ptr @.s_smul_ov1)
  call void @ac_reg(ptr %cg, i64 %lhs_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_reg(ptr %cg, i64 %rhs_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_rpnl)
  %r_prd = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_prd)
  call void @ac_cstr(ptr %cg, ptr @.s_ev_1)
  call void @ac_reg(ptr %cg, i64 %r_pair)
  call void @ac_cstr(ptr %cg, ptr @.s_ev_0)
  %r_ov1 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_ov1)
  call void @ac_cstr(ptr %cg, ptr @.s_ev_1)
  call void @ac_reg(ptr %cg, i64 %r_pair)
  call void @ac_cstr(ptr %cg, ptr @.s_ev_1suf)
  %r_ov64 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_ov64)
  call void @ac_cstr(ptr %cg, ptr @.s_zx1)
  call void @ac_reg(ptr %cg, i64 %r_ov1)
  call void @ac_cstr(ptr %cg, ptr @.s_zx_to)
  call void @ac_emit_trap_if_ne0(ptr %cg, i64 %r_ov64)
  call void @ac_emit_chk_i32(ptr %cg, i64 %r_prd)
  ret i64 %r_prd
}

define internal void @ac_emit_store_u8_imm(ptr %cg, i64 %ptr_reg, i64 %bv64) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %vc = call i64 @ac_emit_const_i64(ptr %cg, i64 %bv64)
  call void @ac_mlir_store_u8(ptr %cg, i64 %ptr_reg, i64 %vc)
  ret void
llvm:
  call void @ac_cstr(ptr %cg, ptr @.s_st_i8)
  call void @ac_i64(ptr %cg, i64 %bv64)
  call void @ac_cstr(ptr %cg, ptr @.s_c_ptr)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  ret void
}

define internal i64 @ac_emit_const_i64(ptr %cg, i64 %imm) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rm = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rm)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_c_i64)
  call void @ac_i64(ptr %cg, i64 %imm)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  ret i64 %rm
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_add_0)
  call void @ac_i64(ptr %cg, i64 %imm)
  call void @ac_nl(ptr %cg)
  ret i64 %r
}

define internal i64 @ac_emit_gep_off(ptr %cg, i64 %base_reg, i64 %off) {
entry:
  %is0 = icmp eq i64 %off, 0
  br i1 %is0, label %same, label %emit
same:
  ret i64 %base_reg
emit:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rm = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %base_reg, i64 %off)
  ret i64 %rm
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_gep_i8)
  call void @ac_reg(ptr %cg, i64 %base_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_i64(ptr %cg, i64 %off)
  call void @ac_nl(ptr %cg)
  ret i64 %r
}

define internal i64 @ac_emit_gep_dyn(ptr %cg, i64 %base_reg, i64 %off_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rm = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %base_reg, i64 %off_reg)
  ret i64 %rm
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_gep_i8)
  call void @ac_reg(ptr %cg, i64 %base_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_reg(ptr %cg, i64 %off_reg)
  call void @ac_nl(ptr %cg)
  ret i64 %r
}

define internal i64 @ac_emit_load_scalar(ptr %cg, ptr %ty, i64 %ptr_reg) {
entry:
  %pk = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  %peb = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 1
  %eb = load i32, ptr %peb, align 4
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %m_chk, label %l_chk

m_chk:
  %mis1 = icmp eq i32 %eb, 1
  br i1 %mis1, label %m_ld1, label %m_chk2
m_ld1:
  %mb0 = call i64 @ac_mlir_load_u8(ptr %cg, i64 %ptr_reg)
  %msign = icmp eq i32 %k, 1
  br i1 %msign, label %m_sext, label %m_ret1
m_sext:
  %ms1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %mb0, i64 56)
  %ms2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.m_op_ashr, i64 %ms1, i64 56)
  ret i64 %ms2
m_ret1:
  ret i64 %mb0
m_chk2:
  %mis2 = icmp eq i32 %eb, 2
  br i1 %mis2, label %m_ld2, label %m_ld8
m_ld2:
  %ml0 = call i64 @ac_mlir_load_u8(ptr %cg, i64 %ptr_reg)
  %mp1 = call i64 @ac_emit_gep_off(ptr %cg, i64 %ptr_reg, i64 1)
  %ml1 = call i64 @ac_mlir_load_u8(ptr %cg, i64 %mp1)
  %ml1s = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %ml1, i64 8)
  %ml16 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %ml0, i64 %ml1s)
  ret i64 %ml16
m_ld8:
  %m8_acc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %m8_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %m8_acc, i64 %m8_z)
  %m8_c0 = call i64 @ac_mlir_const_idx(ptr %cg, i64 0)
  %m8_c8 = call i64 @ac_mlir_const_idx(ptr %cg, i64 8)
  %m8_c1 = call i64 @ac_mlir_const_idx(ptr %cg, i64 1)
  %m8_iv = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.m_for1)
  call void @ac_reg(ptr %cg, i64 %m8_iv)
  call void @ac_cstr(ptr %cg, ptr @.m_for2)
  call void @ac_reg(ptr %cg, i64 %m8_c0)
  call void @ac_cstr(ptr %cg, ptr @.m_for3)
  call void @ac_reg(ptr %cg, i64 %m8_c8)
  call void @ac_cstr(ptr %cg, ptr @.m_for4)
  call void @ac_reg(ptr %cg, i64 %m8_c1)
  call void @ac_cstr(ptr %cg, ptr @.m_for5)
  %m8_i64 = call i64 @ac_mlir_idx_to_i64(ptr %cg, i64 %m8_iv)
  %m8_bp = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %ptr_reg, i64 %m8_i64)
  %m8_bv = call i64 @ac_mlir_load_u8(ptr %cg, i64 %m8_bp)
  %m8_sh = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %m8_i64, i64 3)
  %m8_bs = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_shl, i64 %m8_bv, i64 %m8_sh)
  %m8_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %m8_acc)
  %m8_nxt = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %m8_cur, i64 %m8_bs)
  call void @ac_emit_store_i64(ptr %cg, i64 %m8_acc, i64 %m8_nxt)
  call void @ac_cstr(ptr %cg, ptr @.m_for_end)
  %m8_res = call i64 @ac_emit_load_i64(ptr %cg, i64 %m8_acc)
  ret i64 %m8_res

l_chk:
  %is1 = icmp eq i32 %eb, 1
  br i1 %is1, label %ld1, label %chk2

ld1:
  %r1 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r1)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ld_i8)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  %r2 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r2)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  %is_signed = icmp eq i32 %k, 1
  %ext_s = select i1 %is_signed, ptr @.s_sext8, ptr @.s_zext8
  call void @ac_cstr(ptr %cg, ptr %ext_s)
  call void @ac_reg(ptr %cg, i64 %r1)
  call void @ac_cstr(ptr %cg, ptr @.s_to_i64)
  ret i64 %r2

chk2:
  %is2 = icmp eq i32 %eb, 2
  br i1 %is2, label %ld2, label %ld8

ld2:
  %r3 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r3)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ld_i16)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  %r4 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r4)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_zext16)
  call void @ac_reg(ptr %cg, i64 %r3)
  call void @ac_cstr(ptr %cg, ptr @.s_to_i64)
  ret i64 %r4

ld8:
  %r5 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r5)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ld_i64)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  ret i64 %r5
}

define internal void @ac_emit_store_scalar(ptr %cg, ptr %ty, i64 %ptr_reg, i64 %val_reg) {
entry:
  %peb = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 1
  %eb = load i32, ptr %peb, align 4
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %m_chk, label %l_chk

m_chk:
  %mis1 = icmp eq i32 %eb, 1
  br i1 %mis1, label %m_st1, label %m_chk2
m_st1:
  call void @ac_mlir_store_u8(ptr %cg, i64 %ptr_reg, i64 %val_reg)
  ret void
m_chk2:
  %mis2 = icmp eq i32 %eb, 2
  br i1 %mis2, label %m_st2, label %m_st8
m_st2:
  call void @ac_mlir_store_u8(ptr %cg, i64 %ptr_reg, i64 %val_reg)
  %ms_p1 = call i64 @ac_emit_gep_off(ptr %cg, i64 %ptr_reg, i64 1)
  %ms_hi = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %val_reg, i64 8)
  call void @ac_mlir_store_u8(ptr %cg, i64 %ms_p1, i64 %ms_hi)
  ret void
m_st8:
  %ms_c0 = call i64 @ac_mlir_const_idx(ptr %cg, i64 0)
  %ms_c8 = call i64 @ac_mlir_const_idx(ptr %cg, i64 8)
  %ms_c1 = call i64 @ac_mlir_const_idx(ptr %cg, i64 1)
  %ms_iv = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.m_for1)
  call void @ac_reg(ptr %cg, i64 %ms_iv)
  call void @ac_cstr(ptr %cg, ptr @.m_for2)
  call void @ac_reg(ptr %cg, i64 %ms_c0)
  call void @ac_cstr(ptr %cg, ptr @.m_for3)
  call void @ac_reg(ptr %cg, i64 %ms_c8)
  call void @ac_cstr(ptr %cg, ptr @.m_for4)
  call void @ac_reg(ptr %cg, i64 %ms_c1)
  call void @ac_cstr(ptr %cg, ptr @.m_for5)
  %ms_i64 = call i64 @ac_mlir_idx_to_i64(ptr %cg, i64 %ms_iv)
  %ms_bp = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %ptr_reg, i64 %ms_i64)
  %ms_sh = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %ms_i64, i64 3)
  %ms_bv = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_lshr, i64 %val_reg, i64 %ms_sh)
  call void @ac_mlir_store_u8(ptr %cg, i64 %ms_bp, i64 %ms_bv)
  call void @ac_cstr(ptr %cg, ptr @.m_for_end)
  ret void

l_chk:
  %is1 = icmp eq i32 %eb, 1
  br i1 %is1, label %st1, label %chk2

st1:
  %t1 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %t1)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_tr_i8)
  call void @ac_reg(ptr %cg, i64 %val_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_to_i8)
  call void @ac_cstr(ptr %cg, ptr @.s_st_i8)
  call void @ac_reg(ptr %cg, i64 %t1)
  call void @ac_cstr(ptr %cg, ptr @.s_c_ptr)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  ret void

chk2:
  %is2 = icmp eq i32 %eb, 2
  br i1 %is2, label %st2, label %st8

st2:
  %t2 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %t2)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_tr_i8)
  call void @ac_reg(ptr %cg, i64 %val_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_to_i16)
  call void @ac_cstr(ptr %cg, ptr @.s_st_i16)
  call void @ac_reg(ptr %cg, i64 %t2)
  call void @ac_cstr(ptr %cg, ptr @.s_c_ptr)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  ret void

st8:
  call void @ac_cstr(ptr %cg, ptr @.s_st_i64)
  call void @ac_reg(ptr %cg, i64 %val_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_ptr)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al1)
  ret void
}

define internal void @ac_emit_memcpy(ptr %cg, i64 %dst_reg, i64 %src_reg, i64 %nbytes) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  ; Fast 32-bit word copy when copying a full packed state (guaranteed 8-byte aligned!)
  %p_sb_mc = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 10
  %sb_mc = load i64, ptr %p_sb_mc, align 8
  %is_full_st = icmp eq i64 %nbytes, %sb_mc
  br i1 %is_full_st, label %mlir_words, label %mlir_bytes
mlir_words:
  %nw_mc = lshr i64 %nbytes, 2
  %sw_b = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %src_reg, i64 2)
  %dw_b = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %dst_reg, i64 2)
  %wc0 = call i64 @ac_mlir_const_idx(ptr %cg, i64 0)
  %wcn = call i64 @ac_mlir_const_idx(ptr %cg, i64 %nw_mc)
  %wc1 = call i64 @ac_mlir_const_idx(ptr %cg, i64 1)
  %wiv = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.m_for1)
  call void @ac_reg(ptr %cg, i64 %wiv)
  call void @ac_cstr(ptr %cg, ptr @.m_for2)
  call void @ac_reg(ptr %cg, i64 %wc0)
  call void @ac_cstr(ptr %cg, ptr @.m_for3)
  call void @ac_reg(ptr %cg, i64 %wcn)
  call void @ac_cstr(ptr %cg, ptr @.m_for4)
  call void @ac_reg(ptr %cg, i64 %wc1)
  call void @ac_cstr(ptr %cg, ptr @.m_for5)
  %wi64 = call i64 @ac_mlir_idx_to_i64(ptr %cg, i64 %wiv)
  %sw64 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %sw_b, i64 %wi64)
  %dw64 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %dw_b, i64 %wi64)
  %swi = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %sw64)
  %dwi = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %dw64)
  %wv = call i64 @ac_mlir_load_word(ptr %cg, i64 %swi)
  call void @ac_mlir_store_word(ptr %cg, i64 %dwi, i64 %wv)
  call void @ac_cstr(ptr %cg, ptr @.m_for_end)
  ret void
mlir_bytes:
  %c0 = call i64 @ac_mlir_const_idx(ptr %cg, i64 0)
  %cn = call i64 @ac_mlir_const_idx(ptr %cg, i64 %nbytes)
  %c1 = call i64 @ac_mlir_const_idx(ptr %cg, i64 1)
  %iv = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.m_for1)
  call void @ac_reg(ptr %cg, i64 %iv)
  call void @ac_cstr(ptr %cg, ptr @.m_for2)
  call void @ac_reg(ptr %cg, i64 %c0)
  call void @ac_cstr(ptr %cg, ptr @.m_for3)
  call void @ac_reg(ptr %cg, i64 %cn)
  call void @ac_cstr(ptr %cg, ptr @.m_for4)
  call void @ac_reg(ptr %cg, i64 %c1)
  call void @ac_cstr(ptr %cg, ptr @.m_for5)
  %i64 = call i64 @ac_mlir_idx_to_i64(ptr %cg, i64 %iv)
  %sp = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %src_reg, i64 %i64)
  %dp = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %dst_reg, i64 %i64)
  %bv = call i64 @ac_mlir_load_u8(ptr %cg, i64 %sp)
  call void @ac_mlir_store_u8(ptr %cg, i64 %dp, i64 %bv)
  call void @ac_cstr(ptr %cg, ptr @.m_for_end)
  ret void
llvm:
  call void @ac_cstr(ptr %cg, ptr @.s_memcpy1)
  call void @ac_reg(ptr %cg, i64 %dst_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_ptr)
  call void @ac_reg(ptr %cg, i64 %src_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_i64(ptr %cg, i64 %nbytes)
  call void @ac_cstr(ptr %cg, ptr @.s_memcpy2)
  ret void
}

define internal i64 @ac_emit_binop(ptr %cg, ptr %op_cstr, i64 %a, i64 %b) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %mop = call ptr @ac_mlir_binop_name(ptr %op_cstr)
  %rm = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %rm)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr %mop)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %b)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  ret i64 %rm
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr %op_cstr)
  call void @ac_cstr(ptr %cg, ptr @.s_i64_sp)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %b)
  call void @ac_nl(ptr %cg)
  ret i64 %r
}

define internal i64 @ac_emit_binop_imm(ptr %cg, ptr %op_cstr, i64 %a, i64 %imm) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %ci = call i64 @ac_emit_const_i64(ptr %cg, i64 %imm)
  %rm = call i64 @ac_emit_binop(ptr %cg, ptr %op_cstr, i64 %a, i64 %ci)
  ret i64 %rm
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr %op_cstr)
  call void @ac_cstr(ptr %cg, ptr @.s_i64_sp)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_i64(ptr %cg, i64 %imm)
  call void @ac_nl(ptr %cg)
  ret i64 %r
}

define internal i64 @ac_emit_icmp(ptr %cg, ptr %pred_cstr, i64 %a, i64 %b) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %mc = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %mc)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_cmpi)
  call void @ac_cstr(ptr %cg, ptr %pred_cstr)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %b)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  %mr = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %mr)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_extui1)
  call void @ac_reg(ptr %cg, i64 %mc)
  call void @ac_cstr(ptr %cg, ptr @.m_i1_i64)
  ret i64 %mr
llvm:
  %c = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %c)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_icmp)
  call void @ac_cstr(ptr %cg, ptr %pred_cstr)
  call void @ac_cstr(ptr %cg, ptr @.s_i64_sp)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %b)
  call void @ac_nl(ptr %cg)
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_zext1)
  call void @ac_reg(ptr %cg, i64 %c)
  call void @ac_cstr(ptr %cg, ptr @.s_to_i64)
  ret i64 %r
}

define internal void @ac_emit_br(ptr %cg, i64 %lbl) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  call void @ac_cstr(ptr %cg, ptr @.m_cf_br)
  call void @ac_lbl_ref(ptr %cg, i64 %lbl)
  call void @ac_nl(ptr %cg)
  ret void
llvm:
  call void @ac_cstr(ptr %cg, ptr @.s_br_lbl)
  call void @ac_lbl_ref(ptr %cg, i64 %lbl)
  call void @ac_nl(ptr %cg)
  ret void
}

define internal void @ac_emit_cbr(ptr %cg, i64 %cond_i64, i64 %tl, i64 %fl) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %mz = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %mc = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %mc)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_cmpi)
  call void @ac_cstr(ptr %cg, ptr @.s_pr_ne)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %cond_i64)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %mz)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  call void @ac_cstr(ptr %cg, ptr @.m_cf_cbr)
  call void @ac_reg(ptr %cg, i64 %mc)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_lbl_ref(ptr %cg, i64 %tl)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_lbl_ref(ptr %cg, i64 %fl)
  call void @ac_nl(ptr %cg)
  ret void
llvm:
  %c = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %c)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_icmp_ne0)
  call void @ac_reg(ptr %cg, i64 %cond_i64)
  call void @ac_cstr(ptr %cg, ptr @.s_c0_nl)
  call void @ac_cstr(ptr %cg, ptr @.s_br_i1)
  call void @ac_reg(ptr %cg, i64 %c)
  call void @ac_cstr(ptr %cg, ptr @.s_c_lbl)
  call void @ac_lbl_ref(ptr %cg, i64 %tl)
  call void @ac_cstr(ptr %cg, ptr @.s_c_lbl)
  call void @ac_lbl_ref(ptr %cg, i64 %fl)
  call void @ac_nl(ptr %cg)
  ret void
}

define internal i64 @ac_emit_alloca_bytes(ptr %cg, i64 %nbytes) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %nb1 = add i64 %nbytes, 7
  %nb8 = and i64 %nb1, -8
  %pc = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %cur = load i64, ptr %pc, align 8
  %nxt = add i64 %cur, %nb8
  %ovf = icmp sgt i64 %nxt, 4088
  br i1 %ovf, label %m_ovf, label %m_ok
m_ovf:
  call void @ac_fail(ptr %cg)
  %rz = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  ret i64 %rz
m_ok:
  store i64 %nxt, ptr %pc, align 8
  %ro = call i64 @ac_emit_const_i64(ptr %cg, i64 %cur)
  ret i64 %ro
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_alloca_b1)
  call void @ac_i64(ptr %cg, i64 %nbytes)
  call void @ac_cstr(ptr %cg, ptr @.s_alloca_b2)
  ret i64 %r
}

define internal i64 @ac_emit_alloca_i64(ptr %cg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %rm = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 8)
  ret i64 %rm
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_alloca_i64)
  ret i64 %r
}

define internal void @ac_emit_store_i64(ptr %cg, i64 %ptr_reg, i64 %val_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %w0_64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %ptr_reg, i64 2)
  %w1_64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %w0_64, i64 1)
  %w0_idx = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %w0_64)
  %w1_idx = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %w1_64)
  %lo32 = call i64 @ac_mlir_trunc_i32(ptr %cg, i64 %val_reg)
  %hi64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %val_reg, i64 32)
  %hi32 = call i64 @ac_mlir_trunc_i32(ptr %cg, i64 %hi64)
  call void @ac_mlir_store_word(ptr %cg, i64 %w0_idx, i64 %lo32)
  call void @ac_mlir_store_word(ptr %cg, i64 %w1_idx, i64 %hi32)
  ret void
llvm:
  call void @ac_cstr(ptr %cg, ptr @.s_st_i64)
  call void @ac_reg(ptr %cg, i64 %val_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_c_ptr)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al8)
  ret void
}

define internal i64 @ac_emit_load_i64(ptr %cg, i64 %ptr_reg) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %w0_64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %ptr_reg, i64 2)
  %w1_64 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %w0_64, i64 1)
  %w0_idx = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %w0_64)
  %w1_idx = call i64 @ac_mlir_i64_to_idx(ptr %cg, i64 %w1_64)
  %lo32 = call i64 @ac_mlir_load_word(ptr %cg, i64 %w0_idx)
  %hi32 = call i64 @ac_mlir_load_word(ptr %cg, i64 %w1_idx)
  %lo64 = call i64 @ac_mlir_extui_i64(ptr %cg, i64 %lo32)
  %hi64 = call i64 @ac_mlir_extui_i64(ptr %cg, i64 %hi32)
  %his = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %hi64, i64 32)
  %res = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %lo64, i64 %his)
  ret i64 %res
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ld_i64)
  call void @ac_reg(ptr %cg, i64 %ptr_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_al8)
  ret i64 %r
}

; Lookup %CgBind* by sym_id in lexical scope chain
define internal ptr @ac_scope_find(ptr %scope, i32 %sym_id) {
entry:
  br label %loop
loop:
  %cur = phi ptr [ %scope, %entry ], [ %par, %next ]
  %is_n = icmp eq ptr %cur, null
  br i1 %is_n, label %not_found, label %chk
chk:
  %sp = getelementptr inbounds %CgBind, ptr %cur, i32 0, i32 0
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym_id
  br i1 %eq, label %found, label %next
found:
  ret ptr %cur
next:
  %pp = getelementptr inbounds %CgBind, ptr %cur, i32 0, i32 2
  %par = load ptr, ptr %pp, align 8
  br label %loop
not_found:
  ret ptr null
}

; Lookup %AotField* by sym_id in TY_RECORD %AotType*
define internal ptr @ac_rec_find_field(ptr %rec_ty, i32 %fsym) {
entry:
  %pf = getelementptr inbounds %AotType, ptr %rec_ty, i32 0, i32 5
  %farr = load ptr, ptr %pf, align 8
  %pc = getelementptr inbounds %AotType, ptr %rec_ty, i32 0, i32 7
  %cnt = load i64, ptr %pc, align 8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %nf, label %chk
chk:
  %f = getelementptr inbounds %AotField, ptr %farr, i64 %i
  %sp = getelementptr inbounds %AotField, ptr %f, i32 0, i32 0
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %fsym
  br i1 %eq, label %hit, label %next
hit:
  ret ptr %f
next:
  %i1 = add i64 %i, 1
  br label %loop
nf:
  ret ptr null
}

; Materialize a %CgVal* (CG_CONST or CG_I64) as an LLVM i64 SSA register.
; If %cgval is CG_CONST of a set/interval and %hint_ty is TY_BITSET, packs it as a bitmask!
define internal i64 @ac_val_to_i64(ptr %cg, ptr %cgv, ptr %hint_ty) {
entry:
  %pk = getelementptr inbounds %CgVal, ptr %cgv, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  %is_reg = icmp eq i32 %k, 2
  br i1 %is_reg, label %ret_reg, label %chk_const

ret_reg:
  %pr0 = getelementptr inbounds %CgVal, ptr %cgv, i32 0, i32 2
  %r0 = load i64, ptr %pr0, align 8
  ret i64 %r0

chk_const:
  %is_c = icmp eq i32 %k, 1
  br i1 %is_c, label %from_const, label %fail_v

fail_v:
  %fvk64 = sext i32 %k to i64
  %dl_v = load i64, ptr @g_dbg_line, align 8
  %dk_v = load i64, ptr @g_dbg_kind, align 8
  call void @ac_dbg(i64 1945, i64 %dl_v)
  call void @ac_dbg(i64 1946, i64 %dk_v)
  call void @ac_fail(ptr %cg)
  %rz = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  ret i64 %rz

from_const:
  %pv = getelementptr inbounds %CgVal, ptr %cgv, i32 0, i32 4
  %v = load ptr, ptr %pv, align 8
  %vtp = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %vt = load i32, ptr %vtp, align 4
  ; VAL_BOOL (0) or VAL_INT (1)
  %is_ib = icmp sle i32 %vt, 1
  br i1 %is_ib, label %c_ib, label %chk_cm

c_ib:
  %ap = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %av = load i64, ptr %ap, align 8
  %ri = call i64 @ac_emit_const_i64(ptr %cg, i64 %av)
  ret i64 %ri

chk_cm:
  ; VAL_STR (2) or VAL_MODEL (3)
  %is_sm = icmp sle i32 %vt, 3
  br i1 %is_sm, label %c_mod, label %chk_cset

c_mod:
  %mp = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ms64 = load i64, ptr %mp, align 8
  %ms32 = trunc i64 %ms64 to i32
  %mid = call i32 @ac_intern_model(ptr %cg, i32 %ms32)
  %m64 = sext i32 %mid to i64
  %rm = call i64 @ac_emit_const_i64(ptr %cg, i64 %m64)
  ret i64 %rm

chk_cset:
  ; VAL_SET (4) or VAL_INTERVAL (8) -> pack as bitmask using %hint_ty (or 0-based int bitmask)
  %is_vs4 = icmp eq i32 %vt, 4
  %is_vi8 = icmp eq i32 %vt, 8
  %is_any_set = or i1 %is_vs4, %is_vi8
  br i1 %is_any_set, label %chk_cset_ht, label %fail_v

chk_cset_ht:
  %has_ht = icmp ne ptr %hint_ty, null
  br i1 %has_ht, label %pack_set_ht, label %pack_set_int

pack_set_ht:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %sl_p = alloca i64, align 8
  %sarr = call ptr @val_set_to_array(ptr %ar, ptr %v, ptr %sl_p)
  %sl = load i64, ptr %sl_p, align 8
  %sl_bad = icmp slt i64 %sl, 0
  br i1 %sl_bad, label %fail_v, label %psh_loop

psh_loop:
  %i = phi i64 [ 0, %pack_set_ht ], [ %i1, %psh_next ]
  %m = phi i64 [ 0, %pack_set_ht ], [ %m1, %psh_next ]
  %done = icmp sge i64 %i, %sl
  br i1 %done, label %psh_done, label %psh_body

psh_body:
  %ep = getelementptr inbounds ptr, ptr %sarr, i64 %i
  %e = load ptr, ptr %ep, align 8
  %bidx = call i64 @ac_domain_idx_of_val(ptr %cg, ptr %hint_ty, ptr %e)
  %bok = icmp sge i64 %bidx, 0
  br i1 %bok, label %psh_next, label %fail_v

psh_next:
  %bit = shl i64 1, %bidx
  %m1 = or i64 %m, %bit
  %i1 = add i64 %i, 1
  br label %psh_loop

psh_done:
  %rm2 = call i64 @ac_emit_const_i64(ptr %cg, i64 %m)
  ret i64 %rm2

pack_set_int:
  ; No hint_ty: assume 0-based integer/model bitmask (must be homogeneous scalar tag <= 3, bits 0..63)
  %p_ar2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar2 = load ptr, ptr %p_ar2, align 8
  %sl2_p = alloca i64, align 8
  %sarr2 = call ptr @val_set_to_array(ptr %ar2, ptr %v, ptr %sl2_p)
  %sl2 = load i64, ptr %sl2_p, align 8
  %sl2_bad = icmp slt i64 %sl2, 0
  br i1 %sl2_bad, label %fail_v, label %psi_loop

psi_loop:
  %j = phi i64 [ 0, %pack_set_int ], [ %j1, %psi_next ]
  %mj = phi i64 [ 0, %pack_set_int ], [ %mj1, %psi_next ]
  %first_tag = phi i32 [ -1, %pack_set_int ], [ %nft, %psi_next ]
  %jdone = icmp sge i64 %j, %sl2
  br i1 %jdone, label %psi_done, label %psi_body

psi_body:
  %jep = getelementptr inbounds ptr, ptr %sarr2, i64 %j
  %je = load ptr, ptr %jep, align 8
  %jetp = getelementptr inbounds %Val, ptr %je, i32 0, i32 0
  %jet = load i32, ptr %jetp, align 4
  %jis_i = icmp eq i32 %jet, 1
  %jis_s = icmp eq i32 %jet, 2
  %jis_m = icmp eq i32 %jet, 3
  %jis_sm = or i1 %jis_s, %jis_m
  %jis_ok = or i1 %jis_i, %jis_sm
  br i1 %jis_ok, label %psi_chk_homog, label %fail_v

psi_chk_homog:
  %is_j0 = icmp eq i64 %j, 0
  %tag_eq = icmp eq i32 %jet, %first_tag
  %hom_ok = or i1 %is_j0, %tag_eq
  br i1 %hom_ok, label %psi_tag_disp, label %fail_v

psi_tag_disp:
  %nft = select i1 %is_j0, i32 %jet, i32 %first_tag
  br i1 %jis_i, label %psi_int, label %psi_mod

psi_int:
  %jvp = getelementptr inbounds %Val, ptr %je, i32 0, i32 3
  %jv = load i64, ptr %jvp, align 8
  br label %psi_chk_bit

psi_mod:
  %jmp = getelementptr inbounds %Val, ptr %je, i32 0, i32 3
  %jms64 = load i64, ptr %jmp, align 8
  %jms32 = trunc i64 %jms64 to i32
  %jmid = call i32 @ac_intern_model(ptr %cg, i32 %jms32)
  %jm64 = sext i32 %jmid to i64
  br label %psi_chk_bit

psi_chk_bit:
  %jbit_idx = phi i64 [ %jv, %psi_int ], [ %jm64, %psi_mod ]
  %jb_lo = icmp sge i64 %jbit_idx, 0
  %jb_hi = icmp slt i64 %jbit_idx, 64
  %jb_ok = and i1 %jb_lo, %jb_hi
  br i1 %jb_ok, label %psi_next, label %fail_v

psi_next:
  %jbit = shl i64 1, %jbit_idx
  %mj1 = or i64 %mj, %jbit
  %j1 = add i64 %j, 1
  br label %psi_loop

psi_done:
  %rm3 = call i64 @ac_emit_const_i64(ptr %cg, i64 %mj)
  ret i64 %rm3
}

; Convert a key %CgVal* into a 0..count-1 slot index SSA i64 reg for TY_FUNC or TY_BITSET %ty
define internal i64 @ac_emit_slot_idx(ptr %cg, ptr %ty, ptr %key_cgv) {
entry:
  %pk = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %keys = load ptr, ptr %pk, align 8
  %pc = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %cnt = load i64, ptr %pc, align 8
  %kv_k_p = getelementptr inbounds %CgVal, ptr %key_cgv, i32 0, i32 0
  %kv_k = load i32, ptr %kv_k_p, align 4

  ; Fast path: compile-time constant key!
  %is_const = icmp eq i32 %kv_k, 1
  br i1 %is_const, label %const_key, label %dyn_key

const_key:
  %kv_vp = getelementptr inbounds %CgVal, ptr %key_cgv, i32 0, i32 4
  %kv_v = load ptr, ptr %kv_vp, align 8
  %cidx = call i64 @ac_domain_idx_of_val(ptr %cg, ptr %ty, ptr %kv_v)
  %rc = call i64 @ac_emit_const_i64(ptr %cg, i64 %cidx)
  ret i64 %rc

dyn_key:
  %kreg = call i64 @ac_val_to_i64(ptr %cg, ptr %key_cgv, ptr null)
  %is_int_dom = icmp eq ptr %keys, null
  br i1 %is_int_dom, label %dyn_int, label %dyn_mod

dyn_int:
  %plo = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  %lo = load i64, ptr %plo, align 8
  %lo0 = icmp eq i64 %lo, 0
  br i1 %lo0, label %ret_kreg, label %sub_lo
ret_kreg:
  ret i64 %kreg
sub_lo:
  %rsub = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %kreg, i64 %lo)
  ret i64 %rsub

dyn_mod:
  ; Emit select chain over keys[0..cnt-1] (typically 1..4 elements, LLVM optimizes to 1 sub/cmov!)
  %r_acc0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  br label %dm_loop

dm_loop:
  %di = phi i64 [ 0, %dyn_mod ], [ %di1, %dm_body ]
  %r_acc = phi i64 [ %r_acc0, %dyn_mod ], [ %r_sel, %dm_body ]
  %ddone = icmp sge i64 %di, %cnt
  br i1 %ddone, label %dm_done, label %dm_body

dm_body:
  %kmp = getelementptr inbounds i32, ptr %keys, i64 %di
  %km32 = load i32, ptr %kmp, align 4
  %km64 = sext i32 %km32 to i64
  %r_sel = call i64 @ac_emit_select_eq_imm(ptr %cg, i64 %kreg, i64 %km64, i64 %di, i64 %r_acc)
  %di1 = add i64 %di, 1
  br label %dm_loop

dm_done:
  ret i64 %r_acc
}

; Store ANY %CgVal* into %dst_ptr_reg of type %dst_ty
define internal void @ac_emit_store_val(ptr %cg, ptr %dst_ty, i64 %dst_ptr_reg, ptr %src_cgv) {
entry:
  %dtk_p = getelementptr inbounds %AotType, ptr %dst_ty, i32 0, i32 0
  %dtk = load i32, ptr %dtk_p, align 4
  ; Scalar or bitset (1..4)
  %is_sc = icmp sle i32 %dtk, 4
  br i1 %is_sc, label %st_scalar, label %st_compound

st_scalar:
  %vreg = call i64 @ac_val_to_i64(ptr %cg, ptr %src_cgv, ptr %dst_ty)
  call void @ac_emit_store_scalar(ptr %cg, ptr %dst_ty, i64 %dst_ptr_reg, i64 %vreg)
  ret void

st_compound:
  %sk_p = getelementptr inbounds %CgVal, ptr %src_cgv, i32 0, i32 0
  %sk = load i32, ptr %sk_p, align 4
  %is_ptr = icmp eq i32 %sk, 3
  br i1 %is_ptr, label %cp_ptr, label %chk_const_cp

cp_ptr:
  %sr_p = getelementptr inbounds %CgVal, ptr %src_cgv, i32 0, i32 2
  %sr = load i64, ptr %sr_p, align 8
  %sty_p = getelementptr inbounds %CgVal, ptr %src_cgv, i32 0, i32 4
  %sty = load ptr, ptr %sty_p, align 8
  ; If dst_ty and src_ty are both TY_RECORD (5) with different layouts (e.g. synthesized LET record -> packed record), copy field-by-field!
  %is_drec = icmp eq i32 %dtk, 5
  %has_sty = icmp ne ptr %sty, null
  %diff_ty = icmp ne ptr %sty, %dst_ty
  %c_dr0 = and i1 %is_drec, %has_sty
  %c_dr1 = and i1 %c_dr0, %diff_ty
  br i1 %c_dr1, label %cp_rec_chk, label %cp_raw_mem

cp_rec_chk:
  %stk = load i32, ptr %sty, align 4
  %is_srec = icmp eq i32 %stk, 5
  br i1 %is_srec, label %cp_rec_fields, label %cp_raw_mem

cp_rec_fields:
  %df_arr_p = getelementptr inbounds %AotType, ptr %dst_ty, i32 0, i32 5
  %df_arr = load ptr, ptr %df_arr_p, align 8
  %df_cnt_p = getelementptr inbounds %AotType, ptr %dst_ty, i32 0, i32 7
  %df_cnt = load i64, ptr %df_cnt_p, align 8
  %ftmp = alloca %CgVal, align 8
  br label %crf_loop

crf_loop:
  %cri = phi i64 [ 0, %cp_rec_fields ], [ %cri1, %crf_next ]
  %crd = icmp sge i64 %cri, %df_cnt
  br i1 %crd, label %ret_end, label %crf_body

crf_body:
  %dfld = getelementptr inbounds %AotField, ptr %df_arr, i64 %cri
  %dfsym = load i32, ptr %dfld, align 4
  %dfo_p = getelementptr inbounds %AotField, ptr %dfld, i32 0, i32 1
  %dfo32 = load i32, ptr %dfo_p, align 4
  %dfo = zext i32 %dfo32 to i64
  %dft_p = getelementptr inbounds %AotField, ptr %dfld, i32 0, i32 2
  %dft = load ptr, ptr %dft_p, align 8
  %sfld = call ptr @ac_rec_find_field(ptr %sty, i32 %dfsym)
  %sfok = icmp ne ptr %sfld, null
  br i1 %sfok, label %crf_copy, label %fail_st

crf_copy:
  %sfo_p = getelementptr inbounds %AotField, ptr %sfld, i32 0, i32 1
  %sfo32 = load i32, ptr %sfo_p, align 4
  %sfo = zext i32 %sfo32 to i64
  %sft_p = getelementptr inbounds %AotField, ptr %sfld, i32 0, i32 2
  %sft = load ptr, ptr %sft_p, align 8
  %sp_r = call i64 @ac_emit_gep_off(ptr %cg, i64 %sr, i64 %sfo)
  %dp_r = call i64 @ac_emit_gep_off(ptr %cg, i64 %dst_ptr_reg, i64 %dfo)
  %sftk = load i32, ptr %sft, align 4
  %sft_sc = icmp sle i32 %sftk, 4
  br i1 %sft_sc, label %crf_sc, label %crf_pt

crf_sc:
  %sfv = call i64 @ac_emit_load_scalar(ptr %cg, ptr %sft, i64 %sp_r)
  store i32 2, ptr %ftmp, align 4
  %ft2 = getelementptr inbounds %CgVal, ptr %ftmp, i32 0, i32 2
  store i64 %sfv, ptr %ft2, align 8
  %ft4 = getelementptr inbounds %CgVal, ptr %ftmp, i32 0, i32 4
  store ptr %sft, ptr %ft4, align 8
  call void @ac_emit_store_val(ptr %cg, ptr %dft, i64 %dp_r, ptr %ftmp)
  br label %crf_next

crf_pt:
  store i32 3, ptr %ftmp, align 4
  %fp2 = getelementptr inbounds %CgVal, ptr %ftmp, i32 0, i32 2
  store i64 %sp_r, ptr %fp2, align 8
  %fp4 = getelementptr inbounds %CgVal, ptr %ftmp, i32 0, i32 4
  store ptr %sft, ptr %fp4, align 8
  call void @ac_emit_store_val(ptr %cg, ptr %dft, i64 %dp_r, ptr %ftmp)
  br label %crf_next

crf_next:
  %cri1 = add i64 %cri, 1
  br label %crf_loop

cp_raw_mem:
  %sb_p = getelementptr inbounds %AotType, ptr %dst_ty, i32 0, i32 2
  %sb = load i64, ptr %sb_p, align 8
  call void @ac_emit_memcpy(ptr %cg, i64 %dst_ptr_reg, i64 %sr, i64 %sb)
  ret void

chk_const_cp:
  %is_c = icmp eq i32 %sk, 1
  br i1 %is_c, label %cp_const, label %fail_st

cp_const:
  ; Pack constant %Val* into raw bytes and store byte-by-byte (LLVM optimizes to 1-2 i64 stores!)
  %sv_p = getelementptr inbounds %CgVal, ptr %src_cgv, i32 0, i32 4
  %sv = load ptr, ptr %sv_p, align 8
  %sb2_p = getelementptr inbounds %AotType, ptr %dst_ty, i32 0, i32 2
  %sb2 = load i64, ptr %sb2_p, align 8
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %tmp = call ptr @arena_alloc(ptr %ar, i64 %sb2)
  call ptr @rt_memset(ptr %tmp, i8 0, i64 %sb2)
  %prc = call i32 @ac_pack_val(ptr %cg, ptr %dst_ty, ptr %sv, ptr %tmp)
  %pok = icmp ne i32 %prc, 0
  br i1 %pok, label %emit_bytes_loop, label %fail_st

emit_bytes_loop:
  br label %ebl

ebl:
  %bi = phi i64 [ 0, %emit_bytes_loop ], [ %bi1, %ebl_body ]
  %bdone = icmp sge i64 %bi, %sb2
  br i1 %bdone, label %ret_end, label %ebl_body

ebl_body:
  %bp = getelementptr inbounds i8, ptr %tmp, i64 %bi
  %bv = load i8, ptr %bp, align 1
  %bv64 = zext i8 %bv to i64
  %dp = call i64 @ac_emit_gep_off(ptr %cg, i64 %dst_ptr_reg, i64 %bi)
  call void @ac_emit_store_u8_imm(ptr %cg, i64 %dp, i64 %bv64)
  %bi1 = add i64 %bi, 1
  br label %ebl

fail_st:
  call void @ac_dbg(i64 2212, i64 0)
  call void @ac_fail(ptr %cg)
  br label %ret_end

ret_end:
  ret void
}

; =============================================================================
; Part 4A: Set Iteration Driver, Bitmask Coercion, and Intrinsic Helpers
; =============================================================================

; Emit llvm.ctpop.i64 / cttz.i64 / ctlz.i64 (portable 64-bit SWAR in MLIR mode)
define internal i64 @ac_emit_ctpop(ptr %cg, i64 %a) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %s1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %a, i64 1)
  %m1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %s1, i64 6148914691236517205)
  %x1 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %a, i64 %m1)
  %a2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %x1, i64 3689348814741910323)
  %s2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %x1, i64 2)
  %b2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %s2, i64 3689348814741910323)
  %x2 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %a2, i64 %b2)
  %s4 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %x2, i64 4)
  %p4 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %x2, i64 %s4)
  %x3 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %p4, i64 1085102592571150095)
  %pm = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %x3, i64 72340172838076673)
  %pr = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %pm, i64 56)
  ret i64 %pr
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ctpop)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  ret i64 %r
}

define internal i64 @ac_emit_cttz(ptr %cg, i64 %a) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %z0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %neg = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %z0, i64 %a)
  %lb = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %a, i64 %neg)
  %lm = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %lb, i64 1)
  %tz = call i64 @ac_emit_ctpop(ptr %cg, i64 %lm)
  ret i64 %tz
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_cttz)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i1_t)
  ret i64 %r
}

define internal i64 @ac_emit_ctlz(ptr %cg, i64 %a) {
entry:
  %ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism, label %mlir, label %llvm
mlir:
  %a1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %a, i64 1)
  %o1 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %a, i64 %a1)
  %a2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %o1, i64 2)
  %o2 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %o1, i64 %a2)
  %a4 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %o2, i64 4)
  %o4 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %o2, i64 %a4)
  %a8 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %o4, i64 8)
  %o8 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %o4, i64 %a8)
  %a16 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %o8, i64 16)
  %o16 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %o8, i64 %a16)
  %a32 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %o16, i64 32)
  %o32 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %o16, i64 %a32)
  %pc = call i64 @ac_emit_ctpop(ptr %cg, i64 %o32)
  %c64 = call i64 @ac_emit_const_i64(ptr %cg, i64 64)
  %lz = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %c64, i64 %pc)
  ret i64 %lz
llvm:
  %r = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ctlz)
  call void @ac_reg(ptr %cg, i64 %a)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i1_t)
  ret i64 %r
}

; Convert a %CgVal* representing a set (CG_CONST, CG_I64 TY_BITSET, or CG_INTERVAL)
; into a 64-bit bitmask SSA i64 reg (0-based integer or hint_ty universe).
define internal i64 @ac_to_bitmask(ptr %cg, ptr %cgv, ptr %hint_ty) {
entry:
  %pk = getelementptr inbounds %CgVal, ptr %cgv, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  %is_iv = icmp eq i32 %k, 4
  br i1 %is_iv, label %from_iv, label %from_other

from_other:
  %r = call i64 @ac_val_to_i64(ptr %cg, ptr %cgv, ptr %hint_ty)
  ret i64 %r

from_iv:
  ; CG_INTERVAL(lo_reg, hi_reg): mask = (lo > hi) ? 0 : (((1 << (hi - lo + 1)) - 1) << (lo - base_lo))
  %plo = getelementptr inbounds %CgVal, ptr %cgv, i32 0, i32 2
  %phi = getelementptr inbounds %CgVal, ptr %cgv, i32 0, i32 3
  %r_lo = load i64, ptr %plo, align 8
  %r_hi = load i64, ptr %phi, align 8
  %r_res = call i64 @ac_emit_alloca_i64(ptr %cg)
  %r_zero = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %r_res, i64 %r_zero)
  %r_ok = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sle, i64 %r_lo, i64 %r_hi)
  %l_t = call i64 @ac_new_lbl(ptr %cg)
  %l_e = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %r_ok, i64 %l_t, i64 %l_e)
  call void @ac_lbl_def(ptr %cg, i64 %l_t)
  %r_diff = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %r_hi, i64 %r_lo)
  %r_cnt = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %r_diff, i64 1)
  %r_one = call i64 @ac_emit_const_i64(ptr %cg, i64 1)
  %r_sh = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_shl, i64 %r_one, i64 %r_cnt)
  %r_m0 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %r_sh, i64 1)
  %r_m1 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_shl, i64 %r_m0, i64 %r_lo)
  call void @ac_emit_store_i64(ptr %cg, i64 %r_res, i64 %r_m1)
  call void @ac_emit_br(ptr %cg, i64 %l_e)
  call void @ac_lbl_def(ptr %cg, i64 %l_e)
  %r_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %r_res)
  ret i64 %r_out
}

; Generic finite-set iterator:
; Calls %cb(ptr %cg, ptr %elem_cgv, ptr %cb_ctx) for each element of %set_cgv!
; - If %set_cgv is CG_CONST: unrolls at compile time (passing CG_CONST elem -> enables drive-tree specialization!)
; - If %set_cgv is CG_INTERVAL(lo, hi): emits LLVM for-loop `x = lo..hi` (passing CG_I64 elem)
; - If %set_cgv is CG_I64 (TY_BITSET): emits LLVM bit-scan loop (`cttz` + `m &= m - 1`) (passing CG_I64 elem)
define internal void @ac_iter_set(ptr %cg, ptr %set_cgv, ptr %cb, ptr %cb_ctx) {
entry:
  %pk = getelementptr inbounds %CgVal, ptr %set_cgv, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  %is_c = icmp eq i32 %k, 1
  br i1 %is_c, label %iter_const, label %chk_iv

iter_const:
  %pv = getelementptr inbounds %CgVal, ptr %set_cgv, i32 0, i32 4
  %v = load ptr, ptr %pv, align 8
  %v_tag = load i32, ptr %v, align 4
  %v_is_iv = icmp eq i32 %v_tag, 8
  br i1 %v_is_iv, label %ic_iv_chk, label %ic_mat

ic_iv_chk:
  %v_flp = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %v_fl = load i32, ptr %v_flp, align 4
  %v_inf = and i32 %v_fl, 8
  %v_is_inf = icmp ne i32 %v_inf, 0
  br i1 %v_is_inf, label %fail_it, label %ic_iv_sz

ic_iv_sz:
  %v_lop = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %v_hip = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  %v_lo = load i64, ptr %v_lop, align 8
  %v_hi = load i64, ptr %v_hip, align 8
  %v_nonemp = icmp sle i64 %v_lo, %v_hi
  %v_diff = sub i64 %v_hi, %v_lo
  %v_big = icmp sge i64 %v_diff, 16
  %v_use_loop = and i1 %v_nonemp, %v_big
  br i1 %v_use_loop, label %ic_iv_emit, label %ic_mat

ic_iv_emit:
  %r_c_lo = call i64 @ac_emit_const_i64(ptr %cg, i64 %v_lo)
  %r_c_hi = call i64 @ac_emit_const_i64(ptr %cg, i64 %v_hi)
  br label %iter_iv_run

ic_mat:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %len_p = alloca i64, align 8
  %arr = call ptr @val_set_to_array(ptr %ar, ptr %v, ptr %len_p)
  %len = load i64, ptr %len_p, align 8
  %bad_lo = icmp slt i64 %len, 0
  %bad_hi = icmp sgt i64 %len, 256
  %bad_len = or i1 %bad_lo, %bad_hi
  br i1 %bad_len, label %fail_it, label %ic_init

ic_init:
  %ecgv = alloca %CgVal, align 8
  br label %ic_loop

ic_loop:
  %i = phi i64 [ 0, %ic_init ], [ %i1, %ic_next ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %ret_end, label %ic_body

ic_body:
  %ep = getelementptr inbounds ptr, ptr %arr, i64 %i
  %ev = load ptr, ptr %ep, align 8
  %e0 = getelementptr inbounds %CgVal, ptr %ecgv, i32 0, i32 0
  store i32 1, ptr %e0, align 4
  %e4 = getelementptr inbounds %CgVal, ptr %ecgv, i32 0, i32 4
  store ptr %ev, ptr %e4, align 8
  %p_sc_i0 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_i0 = load i64, ptr %p_sc_i0, align 8
  call void %cb(ptr %cg, ptr %ecgv, ptr %cb_ctx)
  store i64 %sc_i0, ptr %p_sc_i0, align 8
  %f = call i1 @ac_failed(ptr %cg)
  br i1 %f, label %ret_end, label %ic_next

ic_next:
  %i1 = add i64 %i, 1
  br label %ic_loop

chk_iv:
  %is_iv = icmp eq i32 %k, 4
  br i1 %is_iv, label %iter_iv, label %chk_bs

iter_iv:
  %r_lo_p = getelementptr inbounds %CgVal, ptr %set_cgv, i32 0, i32 2
  %r_hi_p = getelementptr inbounds %CgVal, ptr %set_cgv, i32 0, i32 3
  %r_lo_d = load i64, ptr %r_lo_p, align 8
  %r_hi_d = load i64, ptr %r_hi_p, align 8
  br label %iter_iv_run

iter_iv_run:
  %r_lo = phi i64 [ %r_lo_d, %iter_iv ], [ %r_c_lo, %ic_iv_emit ]
  %r_hi = phi i64 [ %r_hi_d, %iter_iv ], [ %r_c_hi, %ic_iv_emit ]
  %r_var = call i64 @ac_emit_alloca_i64(ptr %cg)
  call void @ac_emit_store_i64(ptr %cg, i64 %r_var, i64 %r_lo)
  %l_hdr = call i64 @ac_new_lbl(ptr %cg)
  %l_bdy = call i64 @ac_new_lbl(ptr %cg)
  %l_end = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_br(ptr %cg, i64 %l_hdr)
  call void @ac_lbl_def(ptr %cg, i64 %l_hdr)
  %r_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %r_var)
  %r_cmp = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sle, i64 %r_cur, i64 %r_hi)
  call void @ac_emit_cbr(ptr %cg, i64 %r_cmp, i64 %l_bdy, i64 %l_end)
  call void @ac_lbl_def(ptr %cg, i64 %l_bdy)
  %iv_cgv = alloca %CgVal, align 8
  %iv0 = getelementptr inbounds %CgVal, ptr %iv_cgv, i32 0, i32 0
  store i32 2, ptr %iv0, align 4
  %iv2 = getelementptr inbounds %CgVal, ptr %iv_cgv, i32 0, i32 2
  store i64 %r_cur, ptr %iv2, align 8
  %iv4 = getelementptr inbounds %CgVal, ptr %iv_cgv, i32 0, i32 4
  store ptr null, ptr %iv4, align 8
  %p_sc_i1 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_i1 = load i64, ptr %p_sc_i1, align 8
  call void %cb(ptr %cg, ptr %iv_cgv, ptr %cb_ctx)
  store i64 %sc_i1, ptr %p_sc_i1, align 8
  %r_nxt = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %r_cur, i64 1)
  call void @ac_emit_store_i64(ptr %cg, i64 %r_var, i64 %r_nxt)
  call void @ac_emit_br(ptr %cg, i64 %l_hdr)
  call void @ac_lbl_def(ptr %cg, i64 %l_end)
  ret void

chk_bs:
  %is_bs = icmp eq i32 %k, 2
  br i1 %is_bs, label %iter_bs, label %fail_it

iter_bs:
  %r_mask_p = getelementptr inbounds %CgVal, ptr %set_cgv, i32 0, i32 2
  %r_mask0 = load i64, ptr %r_mask_p, align 8
  %ty_p = getelementptr inbounds %CgVal, ptr %set_cgv, i32 0, i32 4
  %ty = load ptr, ptr %ty_p, align 8
  %bs_has_ty = icmp ne ptr %ty, null
  br i1 %bs_has_ty, label %bs_chk_kind, label %fail_it

bs_chk_kind:
  %bs_tk0 = load i32, ptr %ty, align 4
  %bs_is_ty4 = icmp eq i32 %bs_tk0, 4
  br i1 %bs_is_ty4, label %bs_chk_unroll, label %fail_it

bs_chk_unroll:
  %bs_tk = load i32, ptr %ty, align 4
  %bs_is4 = icmp eq i32 %bs_tk, 4
  %bs_kp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %bs_ks = load ptr, ptr %bs_kp, align 8
  %bs_is_int = icmp eq ptr %bs_ks, null
  %bs_cp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %bs_cnt = load i64, ptr %bs_cp, align 8
  %bs_small = icmp sle i64 %bs_cnt, 8
  %bs_u0 = and i1 %bs_is4, %bs_is_int
  %bs_unroll = and i1 %bs_u0, %bs_small
  br i1 %bs_unroll, label %bs_do_unroll, label %bs_loop_init

bs_do_unroll:
  %bs_lo_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  %bs_lo = load i64, ptr %bs_lo_p, align 8
  %p_uar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %uar = load ptr, ptr %p_uar, align 8
  %u_cgv = alloca %CgVal, align 8
  br label %bu_loop

bu_loop:
  %bui = phi i64 [ 0, %bs_do_unroll ], [ %bui1, %bu_next ]
  %bud = icmp sge i64 %bui, %bs_cnt
  br i1 %bud, label %ret_end, label %bu_body

bu_body:
  %r_sh_u = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %r_mask0, i64 %bui)
  %r_bt_u = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %r_sh_u, i64 1)
  %l_bu_t = call i64 @ac_new_lbl(ptr %cg)
  %l_bu_f = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %r_bt_u, i64 %l_bu_t, i64 %l_bu_f)
  call void @ac_lbl_def(ptr %cg, i64 %l_bu_t)
  %u_val = add i64 %bs_lo, %bui
  %u_vptr = call ptr @val_make_int(ptr %uar, i64 %u_val)
  store i32 1, ptr %u_cgv, align 4
  %u4 = getelementptr inbounds %CgVal, ptr %u_cgv, i32 0, i32 4
  store ptr %u_vptr, ptr %u4, align 8
  %p_sc_i2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_i2 = load i64, ptr %p_sc_i2, align 8
  call void %cb(ptr %cg, ptr %u_cgv, ptr %cb_ctx)
  store i64 %sc_i2, ptr %p_sc_i2, align 8
  call void @ac_emit_br(ptr %cg, i64 %l_bu_f)
  call void @ac_lbl_def(ptr %cg, i64 %l_bu_f)
  %u_fail = call i1 @ac_failed(ptr %cg)
  br i1 %u_fail, label %ret_end, label %bu_next

bu_next:
  %bui1 = add i64 %bui, 1
  br label %bu_loop

bs_loop_init:
  %r_mptr = call i64 @ac_emit_alloca_i64(ptr %cg)
  call void @ac_emit_store_i64(ptr %cg, i64 %r_mptr, i64 %r_mask0)
  %bl_hdr = call i64 @ac_new_lbl(ptr %cg)
  %bl_bdy = call i64 @ac_new_lbl(ptr %cg)
  %bl_end = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_br(ptr %cg, i64 %bl_hdr)
  call void @ac_lbl_def(ptr %cg, i64 %bl_hdr)
  %r_m = call i64 @ac_emit_load_i64(ptr %cg, i64 %r_mptr)
  call void @ac_emit_cbr(ptr %cg, i64 %r_m, i64 %bl_bdy, i64 %bl_end)
  call void @ac_lbl_def(ptr %cg, i64 %bl_bdy)
  %r_bit = call i64 @ac_emit_cttz(ptr %cg, i64 %r_m)
  %r_mm1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %r_m, i64 1)
  %r_m1 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %r_m, i64 %r_mm1)
  call void @ac_emit_store_i64(ptr %cg, i64 %r_mptr, i64 %r_m1)

  ; Map bit index -> element value (int lo + bit, or model keys[bit])
  %has_ty = icmp ne ptr %ty, null
  br i1 %has_ty, label %bs_map_ty, label %bs_map_raw

bs_map_ty:
  %bkp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %bkeys = load ptr, ptr %bkp, align 8
  %is_bi = icmp eq ptr %bkeys, null
  br i1 %is_bi, label %bs_map_int, label %bs_map_mod

bs_map_int:
  %blop = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 3
  %blo = load i64, ptr %blop, align 8
  %blo0 = icmp eq i64 %blo, 0
  br i1 %blo0, label %bs_map_raw, label %bs_add_lo

bs_add_lo:
  %r_el_i = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %r_bit, i64 %blo)
  br label %bs_call_cb

bs_map_mod:
  ; Map bit index 0..cnt-1 -> global model ID keys[bit] via select chain
  %bcnt_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %bcnt = load i64, ptr %bcnt_p, align 8
  %r_ma0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  br label %bm_loop

bm_loop:
  %bmi = phi i64 [ 0, %bs_map_mod ], [ %bmi1, %bm_body ]
  %r_ma = phi i64 [ %r_ma0, %bs_map_mod ], [ %r_msel, %bm_body ]
  %bmd = icmp sge i64 %bmi, %bcnt
  br i1 %bmd, label %bs_call_cb, label %bm_body

bm_body:
  %bkmp = getelementptr inbounds i32, ptr %bkeys, i64 %bmi
  %bkm32 = load i32, ptr %bkmp, align 4
  %bkm64 = sext i32 %bkm32 to i64
  %r_msel = call i64 @ac_emit_select_eq_imm(ptr %cg, i64 %r_bit, i64 %bmi, i64 %bkm64, i64 %r_ma)
  %bmi1 = add i64 %bmi, 1
  br label %bm_loop

bs_map_raw:
  br label %bs_call_cb

bs_call_cb:
  %r_elem = phi i64 [ %r_bit, %bs_map_raw ], [ %r_el_i, %bs_add_lo ], [ %r_ma, %bm_loop ]
  %bs_cgv = alloca %CgVal, align 8
  %bs0 = getelementptr inbounds %CgVal, ptr %bs_cgv, i32 0, i32 0
  store i32 2, ptr %bs0, align 4
  %bs2 = getelementptr inbounds %CgVal, ptr %bs_cgv, i32 0, i32 2
  store i64 %r_elem, ptr %bs2, align 8
  %bs4 = getelementptr inbounds %CgVal, ptr %bs_cgv, i32 0, i32 4
  store ptr null, ptr %bs4, align 8
  %p_sc_i3 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_i3 = load i64, ptr %p_sc_i3, align 8
  call void %cb(ptr %cg, ptr %bs_cgv, ptr %cb_ctx)
  store i64 %sc_i3, ptr %p_sc_i3, align 8
  call void @ac_emit_br(ptr %cg, i64 %bl_hdr)
  call void @ac_lbl_def(ptr %cg, i64 %bl_end)
  ret void

fail_it:
  call void @ac_dbg(i64 2481, i64 0)
  call void @ac_fail(ptr %cg)
  br label %ret_end

ret_end:
  ret void
}

; =============================================================================
; Part 4B-1: Quantifier/Set/Func Iterator Callback, Builtins, User Ops, EXCEPT
; =============================================================================

; %IterCtx (56B):
;  0: ptr scope       (%CgBind* enclosing scope)
;  1: ptr body_node   (%AstNode* predicate / map expr / func body)
;  2: i32 bsym        (bound variable sym_id)
;  3: i32 mode        (1=FORALL, 2=EXISTS, 3=CHOOSE, 4=FILTER, 5=MAP, 6=UNION_MAP, 7=QUANTIFY, 8=FUNC_DEF, 9=DYN_FUNC_DEF)
;  4: i64 acc_ptr     (alloca ptr reg for result)
;  5: i64 extra_reg   (CHOOSE found_ptr, or DYN_FUNC lo_reg)
;  6: ptr extra_ty    (hint_ty / sub_ty / bitset_ty)
%IterCtx = type { ptr, ptr, i32, i32, i64, i64, ptr }

; Forward declaration (defined in Part 4B-2)
; define internal void @ac_compile_expr(ptr %cg, ptr %scope, ptr %node, ptr %hint_ty, ptr %out_cgv)

define internal void @ac_iter_expr_cb(ptr %cg, ptr %elem_cgv, ptr %ictx) {
entry:
  %p_sc  = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 0
  %p_bd  = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 1
  %p_bs  = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 2
  %p_md  = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 3
  %p_acc = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 4
  %p_ext = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 5
  %p_ety = getelementptr inbounds %IterCtx, ptr %ictx, i32 0, i32 6

  %par_sc = load ptr, ptr %p_sc, align 8
  %body   = load ptr, ptr %p_bd, align 8
  %bsym   = load i32, ptr %p_bs, align 4
  %mode   = load i32, ptr %p_md, align 4
  %acc_p  = load i64, ptr %p_acc, align 8
  %ext_r  = load i64, ptr %p_ext, align 8
  %ety    = load ptr, ptr %p_ety, align 8

  ; Bind bsym -> elem_cgv in new lexical frame
  %bind = alloca %CgBind, align 8
  %b0 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 0
  store i32 %bsym, ptr %b0, align 4
  %b1 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 1
  store i32 0, ptr %b1, align 4
  %b2 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 2
  store ptr %par_sc, ptr %b2, align 8
  %b3 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 3
  store ptr %elem_cgv, ptr %b3, align 8

  %res = alloca %CgVal, align 8

  switch i32 %mode, label %ret_end [
    i32 1, label %m_forall
    i32 2, label %m_exists
    i32 3, label %m_choose
    i32 4, label %m_filter
    i32 5, label %m_map
    i32 6, label %m_union_map
    i32 7, label %m_quantify
    i32 8, label %m_func_def
    i32 9, label %m_dyn_func_def
  ]

m_forall:
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr null, ptr %res)
  %fa_v = call i64 @ac_val_to_i64(ptr %cg, ptr %res, ptr null)
  %fa_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %acc_p)
  %fa_and = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %fa_cur, i64 %fa_v)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %fa_and)
  ret void

m_exists:
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr null, ptr %res)
  %ex_v = call i64 @ac_val_to_i64(ptr %cg, ptr %res, ptr null)
  %ex_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %acc_p)
  %ex_or = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %ex_cur, i64 %ex_v)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %ex_or)
  ret void

m_choose:
  ; Only evaluate predicate if not yet found
  %ch_fnd = call i64 @ac_emit_load_i64(ptr %cg, i64 %ext_r)
  %ch_lskip = call i64 @ac_new_lbl(ptr %cg)
  %ch_ltry  = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %ch_fnd, i64 %ch_lskip, i64 %ch_ltry)
  call void @ac_lbl_def(ptr %cg, i64 %ch_ltry)
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr null, ptr %res)
  %ch_ok = call i64 @ac_val_to_i64(ptr %cg, ptr %res, ptr null)
  %ch_lhit = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %ch_ok, i64 %ch_lhit, i64 %ch_lskip)
  call void @ac_lbl_def(ptr %cg, i64 %ch_lhit)
  %ch_one = call i64 @ac_emit_const_i64(ptr %cg, i64 1)
  call void @ac_emit_store_i64(ptr %cg, i64 %ext_r, i64 %ch_one)
  %ch_ev = call i64 @ac_val_to_i64(ptr %cg, ptr %elem_cgv, ptr null)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %ch_ev)
  call void @ac_emit_br(ptr %cg, i64 %ch_lskip)
  call void @ac_lbl_def(ptr %cg, i64 %ch_lskip)
  ret void

m_filter:
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr null, ptr %res)
  %fl_ok = call i64 @ac_val_to_i64(ptr %cg, ptr %res, ptr null)
  %fl_has_ty = icmp ne ptr %ety, null
  br i1 %fl_has_ty, label %fl_chk_bs, label %fl_idx_raw
fl_chk_bs:
  %fl_tk = load i32, ptr %ety, align 4
  %fl_is_bs = icmp eq i32 %fl_tk, 4
  br i1 %fl_is_bs, label %fl_idx_ty, label %fl_idx_raw
fl_idx_ty:
  %fl_i1 = call i64 @ac_emit_slot_idx(ptr %cg, ptr %ety, ptr %elem_cgv)
  br label %fl_setbit
fl_idx_raw:
  %fl_i2 = call i64 @ac_val_to_i64(ptr %cg, ptr %elem_cgv, ptr null)
  br label %fl_setbit
fl_setbit:
  %fl_idx = phi i64 [ %fl_i1, %fl_idx_ty ], [ %fl_i2, %fl_idx_raw ]
  %fl_bit = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_shl, i64 %fl_ok, i64 %fl_idx)
  %fl_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %acc_p)
  %fl_or = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %fl_cur, i64 %fl_bit)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %fl_or)
  ret void

m_map:
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr null, ptr %res)
  %mp_ev = call i64 @ac_val_to_i64(ptr %cg, ptr %res, ptr null)
  %mp_one = call i64 @ac_emit_const_i64(ptr %cg, i64 1)
  %mp_bit = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_shl, i64 %mp_one, i64 %mp_ev)
  %mp_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %acc_p)
  %mp_or = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %mp_cur, i64 %mp_bit)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %mp_or)
  ret void

m_union_map:
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr %ety, ptr %res)
  %um_m = call i64 @ac_to_bitmask(ptr %cg, ptr %res, ptr %ety)
  %um_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %acc_p)
  %um_or = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %um_cur, i64 %um_m)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %um_or)
  ret void

m_quantify:
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr null, ptr %res)
  %qt_v = call i64 @ac_val_to_i64(ptr %cg, ptr %res, ptr null)
  %qt_cur = call i64 @ac_emit_load_i64(ptr %cg, i64 %acc_p)
  %qt_add = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %qt_cur, i64 %qt_v)
  call void @ac_emit_store_i64(ptr %cg, i64 %acc_p, i64 %qt_add)
  ret void

m_func_def:
  ; ety = TY_FUNC, acc_p = base ptr of func buffer
  %fd_sub_p = getelementptr inbounds %AotType, ptr %ety, i32 0, i32 5
  %fd_sub = load ptr, ptr %fd_sub_p, align 8
  %fd_ssb_p = getelementptr inbounds %AotType, ptr %fd_sub, i32 0, i32 2
  %fd_ssb = load i64, ptr %fd_ssb_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr %fd_sub, ptr %res)
  %fd_idx = call i64 @ac_emit_slot_idx(ptr %cg, ptr %ety, ptr %elem_cgv)
  %fd_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %fd_idx, i64 %fd_ssb)
  %fd_dst = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %acc_p, i64 %fd_off)
  call void @ac_emit_store_val(ptr %cg, ptr %fd_sub, i64 %fd_dst, ptr %res)
  ret void

m_dyn_func_def:
  ; ety = TY_DYN_FUNC (sub = elem type), acc_p = base ptr (lo at +0, hi at +8, data at +16), ext_r = lo_reg
  %df_sub_p = getelementptr inbounds %AotType, ptr %ety, i32 0, i32 5
  %df_sub = load ptr, ptr %df_sub_p, align 8
  %df_ssb_p = getelementptr inbounds %AotType, ptr %df_sub, i32 0, i32 2
  %df_ssb = load i64, ptr %df_ssb_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %bind, ptr %body, ptr %df_sub, ptr %res)
  %df_ev = call i64 @ac_val_to_i64(ptr %cg, ptr %elem_cgv, ptr null)
  %df_idx = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %df_ev, i64 %ext_r)
  %df_off0 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %df_idx, i64 %df_ssb)
  %df_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %df_off0, i64 16)
  %df_dst = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %acc_p, i64 %df_off)
  call void @ac_emit_store_val(ptr %cg, ptr %df_sub, i64 %df_dst, ptr %res)
  ret void

ret_end:
  ret void
}

; String name matching helper for builtins
@.bn_quantify    = private unnamed_addr constant [9 x i8]  c"Quantify\00"
@.bn_cardinality = private unnamed_addr constant [12 x i8] c"Cardinality\00"
@.bn_min         = private unnamed_addr constant [4 x i8]  c"Min\00"
@.bn_max         = private unnamed_addr constant [4 x i8]  c"Max\00"
@.bn_len         = private unnamed_addr constant [4 x i8]  c"Len\00"
@.bn_last        = private unnamed_addr constant [5 x i8]  c"Last\00"
@.bn_head        = private unnamed_addr constant [5 x i8]  c"Head\00"
@.bn_append      = private unnamed_addr constant [7 x i8]  c"Append\00"
@.bn_seq         = private unnamed_addr constant [4 x i8]  c"Seq\00"

define internal i1 @ac_sym_eq_cstr(i32 %sym_id, ptr %cstr) {
entry:
  %slen_p = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %sym_id, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  %clen = call i64 @rt_strlen(ptr %cstr)
  %eq_l = icmp eq i64 %slen, %clen
  br i1 %eq_l, label %cmp_b, label %ret_f
cmp_b:
  br label %loop
loop:
  %i = phi i64 [ 0, %cmp_b ], [ %i1, %next ]
  %done = icmp sge i64 %i, %slen
  br i1 %done, label %ret_t, label %chk
chk:
  %p1 = getelementptr inbounds i8, ptr %sptr, i64 %i
  %p2 = getelementptr inbounds i8, ptr %cstr, i64 %i
  %c1 = load i8, ptr %p1, align 1
  %c2 = load i8, ptr %p2, align 1
  %eq = icmp eq i8 %c1, %c2
  br i1 %eq, label %next, label %ret_f
next:
  %i1 = add i64 %i, 1
  br label %loop
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

; Compile AST_CALL (40): builtins (Quantify, Cardinality, Min, Max, Len, Last, Head, Append)
; and user-defined / local LET operators with compile-time specialization!
define internal void @ac_compile_call(ptr %cg, ptr %scope, ptr %node, ptr %hint_ty, ptr %out_cgv) {
entry:
  %p_op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op_sym = load i32, ptr %p_op, align 4
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %args = load ptr, ptr %p_it, align 8
  %nargs = load i64, ptr %p_cn, align 8

  ; 1. Quantify(S, LAMBDA x : P(x))
  %is_q = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_quantify)
  br i1 %is_q, label %do_quantify, label %chk_card

do_quantify:
  %qa0 = load ptr, ptr %args, align 8
  %qa1_p = getelementptr inbounds ptr, ptr %args, i64 1
  %qa1 = load ptr, ptr %qa1_p, align 8
  %qset = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %qa0, ptr null, ptr %qset)
  ; qa1 is LAMBDA (AST_OP_DEF with items = i32[1] param sym, child0 = body)
  %ql_it_p = getelementptr inbounds %AstNode, ptr %qa1, i32 0, i32 8
  %ql_it = load ptr, ptr %ql_it_p, align 8
  %ql_sym = load i32, ptr %ql_it, align 4
  %ql_bd_p = getelementptr inbounds %AstNode, ptr %qa1, i32 0, i32 5
  %ql_bd = load ptr, ptr %ql_bd_p, align 8
  ; Try compile-time constant fold if qset is CG_CONST (e.g. ChildRank(d, child)!)
  %qsk = load i32, ptr %qset, align 4
  %qs_is_c = icmp eq i32 %qsk, 1
  br i1 %qs_is_c, label %q_try_const, label %q_dyn

q_try_const:
  %qsv_p = getelementptr inbounds %CgVal, ptr %qset, i32 0, i32 4
  %qsv = load ptr, ptr %qsv_p, align 8
  %p_qar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %qar = load ptr, ptr %p_qar, align 8
  %qcl_p = alloca i64, align 8
  %qc_arr = call ptr @val_set_to_array(ptr %qar, ptr %qsv, ptr %qcl_p)
  %qcl = load i64, ptr %qcl_p, align 8
  %qc_env_sz = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 0
  %qc_len_p = getelementptr inbounds %Buf, ptr %qc_env_sz, i32 0, i32 1
  %qc_saved_len = load i64, ptr %qc_len_p, align 8
  %qc_ev = alloca %CgVal, align 8
  %qc_bind = alloca %CgBind, align 8
  %qc_res = alloca %CgVal, align 8
  br label %qc_loop

qc_loop:
  %qci = phi i64 [ 0, %q_try_const ], [ %qci1, %qc_next ]
  %qcc = phi i64 [ 0, %q_try_const ], [ %qcc1, %qc_next ]
  %qcd = icmp sge i64 %qci, %qcl
  br i1 %qcd, label %qc_fold_ok, label %qc_body

qc_body:
  %qcep = getelementptr inbounds ptr, ptr %qc_arr, i64 %qci
  %qce = load ptr, ptr %qcep, align 8
  store i32 1, ptr %qc_ev, align 4
  %qce4 = getelementptr inbounds %CgVal, ptr %qc_ev, i32 0, i32 4
  store ptr %qce, ptr %qce4, align 8
  store i32 %ql_sym, ptr %qc_bind, align 4
  %qcb1 = getelementptr inbounds %CgBind, ptr %qc_bind, i32 0, i32 1
  store i32 0, ptr %qcb1, align 4
  %qcb2 = getelementptr inbounds %CgBind, ptr %qc_bind, i32 0, i32 2
  store ptr %scope, ptr %qcb2, align 8
  %qcb3 = getelementptr inbounds %CgBind, ptr %qc_bind, i32 0, i32 3
  store ptr %qc_ev, ptr %qcb3, align 8
  call void @ac_compile_expr(ptr %cg, ptr %qc_bind, ptr %ql_bd, ptr null, ptr %qc_res)
  %qcrk = load i32, ptr %qc_res, align 4
  %qcr_c = icmp eq i32 %qcrk, 1
  br i1 %qcr_c, label %qc_next, label %qc_abort

qc_next:
  %qcrv_p = getelementptr inbounds %CgVal, ptr %qc_res, i32 0, i32 4
  %qcrv = load ptr, ptr %qcrv_p, align 8
  %qcra_p = getelementptr inbounds %Val, ptr %qcrv, i32 0, i32 3
  %qcra = load i64, ptr %qcra_p, align 8
  %qc_inc = icmp ne i64 %qcra, 0
  %qc_add = zext i1 %qc_inc to i64
  %qcc1 = add i64 %qcc, %qc_add
  %qci1 = add i64 %qci, 1
  br label %qc_loop

qc_fold_ok:
  store i64 %qc_saved_len, ptr %qc_len_p, align 8
  %qcv_out = call ptr @val_make_int(ptr %qar, i64 %qcc)
  store i32 1, ptr %out_cgv, align 4
  %qco4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %qcv_out, ptr %qco4, align 8
  ret void

qc_abort:
  store i64 %qc_saved_len, ptr %qc_len_p, align 8
  br label %q_dyn

q_dyn:
  %qacc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %qzero = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %qacc, i64 %qzero)
  %qictx = alloca %IterCtx, align 8
  %qc0 = getelementptr inbounds %IterCtx, ptr %qictx, i32 0, i32 0
  store ptr %scope, ptr %qc0, align 8
  %qc1 = getelementptr inbounds %IterCtx, ptr %qictx, i32 0, i32 1
  store ptr %ql_bd, ptr %qc1, align 8
  %qc2 = getelementptr inbounds %IterCtx, ptr %qictx, i32 0, i32 2
  store i32 %ql_sym, ptr %qc2, align 4
  %qc3 = getelementptr inbounds %IterCtx, ptr %qictx, i32 0, i32 3
  store i32 7, ptr %qc3, align 4
  %qc4 = getelementptr inbounds %IterCtx, ptr %qictx, i32 0, i32 4
  store i64 %qacc, ptr %qc4, align 8
  call void @ac_iter_set(ptr %cg, ptr %qset, ptr @ac_iter_expr_cb, ptr %qictx)
  %qres = call i64 @ac_emit_load_i64(ptr %cg, i64 %qacc)
  %qo0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 2, ptr %qo0, align 4
  %qo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %qres, ptr %qo2, align 8
  %qo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr null, ptr %qo4, align 8
  ret void

chk_card:
  %is_cd = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_cardinality)
  br i1 %is_cd, label %do_card, label %chk_min

do_card:
  %cd_n1 = icmp eq i64 %nargs, 1
  br i1 %cd_n1, label %cd_run, label %cd_fail
cd_run:
  %ca0 = load ptr, ptr %args, align 8
  %cset = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ca0, ptr null, ptr %cset)
  %cd_f = call i1 @ac_failed(ptr %cg)
  br i1 %cd_f, label %cd_fail, label %cd_ok
cd_ok:
  %ck_p = getelementptr inbounds %CgVal, ptr %cset, i32 0, i32 0
  %ck = load i32, ptr %ck_p, align 4
  %ck_c = icmp eq i32 %ck, 1
  br i1 %ck_c, label %card_const, label %card_dyn

card_const:
  %cv_p = getelementptr inbounds %CgVal, ptr %cset, i32 0, i32 4
  %cv = load ptr, ptr %cv_p, align 8
  %cc = call i64 @val_set_card(ptr %cv)
  %cc_bad = icmp slt i64 %cc, 0
  br i1 %cc_bad, label %cd_fail, label %card_const_ok
card_const_ok:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %ccv = call ptr @val_make_int(ptr %ar, i64 %cc)
  %co0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 1, ptr %co0, align 4
  %co4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %ccv, ptr %co4, align 8
  ret void

card_dyn:
  %cm = call i64 @ac_to_bitmask(ptr %cg, ptr %cset, ptr null)
  %cd_f2 = call i1 @ac_failed(ptr %cg)
  br i1 %cd_f2, label %cd_fail, label %card_dyn_ok
card_dyn_ok:
  %cp = call i64 @ac_emit_ctpop(ptr %cg, i64 %cm)
  %cd0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 2, ptr %cd0, align 4
  %cd2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %cp, ptr %cd2, align 8
  %cd4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr null, ptr %cd4, align 8
  ret void
cd_fail:
  call void @ac_fail(ptr %cg)
  ret void

chk_min:
  %is_mn = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_min)
  br i1 %is_mn, label %do_min_chk, label %chk_max

do_min_chk:
  %mn_n1 = icmp eq i64 %nargs, 1
  br i1 %mn_n1, label %do_min_mod, label %user_op
do_min_mod:
  %mn_mp = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mn_mod = load ptr, ptr %mn_mp, align 8
  %mn_ud = call ptr @module_find_op(ptr %mn_mod, i32 %op_sym)
  %mn_is_u = icmp ne ptr %mn_ud, null
  br i1 %mn_is_u, label %user_op, label %do_min
do_min:
  %mna0 = load ptr, ptr %args, align 8
  %mnset = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %mna0, ptr null, ptr %mnset)
  %mn_f1 = call i1 @ac_failed(ptr %cg)
  br i1 %mn_f1, label %cd_fail, label %do_min_ok
do_min_ok:
  %mnm = call i64 @ac_to_bitmask(ptr %cg, ptr %mnset, ptr null)
  %mn_f2 = call i1 @ac_failed(ptr %cg)
  br i1 %mn_f2, label %cd_fail, label %do_min_emit
do_min_emit:
  %mnr = call i64 @ac_emit_cttz(ptr %cg, i64 %mnm)
  %mno0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 2, ptr %mno0, align 4
  %mno2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %mnr, ptr %mno2, align 8
  %mno4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr null, ptr %mno4, align 8
  ret void

chk_max:
  %is_mx = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_max)
  br i1 %is_mx, label %do_max_chk, label %chk_len

do_max_chk:
  %mx_n1 = icmp eq i64 %nargs, 1
  br i1 %mx_n1, label %do_max_mod, label %user_op
do_max_mod:
  %mx_mp = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mx_mod = load ptr, ptr %mx_mp, align 8
  %mx_ud = call ptr @module_find_op(ptr %mx_mod, i32 %op_sym)
  %mx_is_u = icmp ne ptr %mx_ud, null
  br i1 %mx_is_u, label %user_op, label %do_max
do_max:
  %mxa0 = load ptr, ptr %args, align 8
  %mxset = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %mxa0, ptr null, ptr %mxset)
  %mx_f1 = call i1 @ac_failed(ptr %cg)
  br i1 %mx_f1, label %cd_fail, label %do_max_ok
do_max_ok:
  %mxm = call i64 @ac_to_bitmask(ptr %cg, ptr %mxset, ptr null)
  %mx_f2 = call i1 @ac_failed(ptr %cg)
  br i1 %mx_f2, label %cd_fail, label %do_max_emit
do_max_emit:
  %mxlz = call i64 @ac_emit_ctlz(ptr %cg, i64 %mxm)
  %mx63 = call i64 @ac_emit_const_i64(ptr %cg, i64 63)
  %mxr = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %mx63, i64 %mxlz)
  %mxo0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 2, ptr %mxo0, align 4
  %mxo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %mxr, ptr %mxo2, align 8
  %mxo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr null, ptr %mxo4, align 8
  ret void

chk_len:
  %is_ln = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_len)
  br i1 %is_ln, label %do_len, label %chk_last

do_len:
  %ln_n1 = icmp eq i64 %nargs, 1
  br i1 %ln_n1, label %do_len_go, label %cd_fail
do_len_go:
  %la0 = load ptr, ptr %args, align 8
  %lseq = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %la0, ptr null, ptr %lseq)
  %ln_f = call i1 @ac_failed(ptr %cg)
  br i1 %ln_f, label %cd_fail, label %do_len_chk
do_len_chk:
  %lk_v = load i32, ptr %lseq, align 4
  %lk_ptr = icmp eq i32 %lk_v, 3
  br i1 %lk_ptr, label %do_len_ty, label %cd_fail
do_len_ty:
  %lty_p = getelementptr inbounds %CgVal, ptr %lseq, i32 0, i32 4
  %lty = load ptr, ptr %lty_p, align 8
  %lty_nn = icmp ne ptr %lty, null
  br i1 %lty_nn, label %do_len_seq, label %cd_fail
do_len_seq:
  %ltk = load i32, ptr %lty, align 4
  %lt_is_seq = icmp eq i32 %ltk, 7
  br i1 %lt_is_seq, label %do_len_emit, label %cd_fail
do_len_emit:
  %lptr_p = getelementptr inbounds %CgVal, ptr %lseq, i32 0, i32 2
  %lptr = load i64, ptr %lptr_p, align 8
  ; Sequence length is u8 at byte 0 -> load via bool type (unsigned 1 byte)
  %u8ty = call ptr @ac_make_bool_type(ptr %cg)
  %lr = call i64 @ac_emit_load_scalar(ptr %cg, ptr %u8ty, i64 %lptr)
  %lo0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 2, ptr %lo0, align 4
  %lo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %lr, ptr %lo2, align 8
  %lo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr null, ptr %lo4, align 8
  ret void

chk_last:
  %is_ls = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_last)
  br i1 %is_ls, label %do_last, label %chk_append

do_last:
  %ls_n1 = icmp eq i64 %nargs, 1
  br i1 %ls_n1, label %do_last_go, label %cd_fail
do_last_go:
  %lsa0 = load ptr, ptr %args, align 8
  %lsseq = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %lsa0, ptr null, ptr %lsseq)
  %ls_f = call i1 @ac_failed(ptr %cg)
  br i1 %ls_f, label %cd_fail, label %do_last_chk
do_last_chk:
  %lsk_v = load i32, ptr %lsseq, align 4
  %lsk_ptr = icmp eq i32 %lsk_v, 3
  br i1 %lsk_ptr, label %do_last_ty, label %cd_fail
do_last_ty:
  %ls_ty_p = getelementptr inbounds %CgVal, ptr %lsseq, i32 0, i32 4
  %ls_ty = load ptr, ptr %ls_ty_p, align 8
  %ls_ty_nn = icmp ne ptr %ls_ty, null
  br i1 %ls_ty_nn, label %do_last_seq, label %cd_fail
do_last_seq:
  %ls_tk = load i32, ptr %ls_ty, align 4
  %ls_is_seq = icmp eq i32 %ls_tk, 7
  br i1 %ls_is_seq, label %do_last_sub, label %cd_fail
do_last_sub:
  %ls_sub_p = getelementptr inbounds %AotType, ptr %ls_ty, i32 0, i32 5
  %ls_sub = load ptr, ptr %ls_sub_p, align 8
  %ls_sub_nn = icmp ne ptr %ls_sub, null
  br i1 %ls_sub_nn, label %do_last_emit, label %cd_fail
do_last_emit:
  %ls_pr_p = getelementptr inbounds %CgVal, ptr %lsseq, i32 0, i32 2
  %ls_pr = load i64, ptr %ls_pr_p, align 8
  %ls_esb_p = getelementptr inbounds %AotType, ptr %ls_sub, i32 0, i32 2
  %ls_esb = load i64, ptr %ls_esb_p, align 8
  %u8ty_ls = call ptr @ac_make_bool_type(ptr %cg)
  %ls_len = call i64 @ac_emit_load_scalar(ptr %cg, ptr %u8ty_ls, i64 %ls_pr)
  %ls_idx = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %ls_len, i64 1)
  %ls_off0 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %ls_idx, i64 %ls_esb)
  %ls_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %ls_off0, i64 1)
  %ls_ep = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %ls_pr, i64 %ls_off)
  %ls_val = call i64 @ac_emit_load_scalar(ptr %cg, ptr %ls_sub, i64 %ls_ep)
  %lso0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 2, ptr %lso0, align 4
  %lso2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %ls_val, ptr %lso2, align 8
  %lso4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %ls_sub, ptr %lso4, align 8
  ret void

chk_append:
  %is_ap = call i1 @ac_sym_eq_cstr(i32 %op_sym, ptr @.bn_append)
  br i1 %is_ap, label %do_append, label %user_op

do_append:
  %ap_n2 = icmp eq i64 %nargs, 2
  br i1 %ap_n2, label %do_append_go, label %cd_fail
do_append_go:
  %apa0 = load ptr, ptr %args, align 8
  %apa1_p = getelementptr inbounds ptr, ptr %args, i64 1
  %apa1 = load ptr, ptr %apa1_p, align 8
  %apseq = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %apa0, ptr %hint_ty, ptr %apseq)
  %ap_f = call i1 @ac_failed(ptr %cg)
  br i1 %ap_f, label %cd_fail, label %do_append_chk
do_append_chk:
  %apk_v = load i32, ptr %apseq, align 4
  %apk_ptr = icmp eq i32 %apk_v, 3
  br i1 %apk_ptr, label %do_append_ty, label %cd_fail
do_append_ty:
  %ap_ty_p = getelementptr inbounds %CgVal, ptr %apseq, i32 0, i32 4
  %ap_ty = load ptr, ptr %ap_ty_p, align 8
  %ap_ty_nn = icmp ne ptr %ap_ty, null
  br i1 %ap_ty_nn, label %do_append_seq, label %cd_fail
do_append_seq:
  %ap_tk = load i32, ptr %ap_ty, align 4
  %ap_is_seq = icmp eq i32 %ap_tk, 7
  br i1 %ap_is_seq, label %do_append_sub, label %cd_fail
do_append_sub:
  %ap_sub_p = getelementptr inbounds %AotType, ptr %ap_ty, i32 0, i32 5
  %ap_sub = load ptr, ptr %ap_sub_p, align 8
  %ap_sub_nn = icmp ne ptr %ap_sub, null
  br i1 %ap_sub_nn, label %do_append_emit, label %cd_fail
do_append_emit:
  %ap_pr_p = getelementptr inbounds %CgVal, ptr %apseq, i32 0, i32 2
  %ap_pr = load i64, ptr %ap_pr_p, align 8
  %ap_sb_p = getelementptr inbounds %AotType, ptr %ap_ty, i32 0, i32 2
  %ap_sb = load i64, ptr %ap_sb_p, align 8
  %ap_esb_p = getelementptr inbounds %AotType, ptr %ap_sub, i32 0, i32 2
  %ap_esb = load i64, ptr %ap_esb_p, align 8
  %ap_buf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %ap_sb)
  call void @ac_emit_memcpy(ptr %cg, i64 %ap_buf, i64 %ap_pr, i64 %ap_sb)
  %u8ty2 = call ptr @ac_make_bool_type(ptr %cg)
  %old_l = call i64 @ac_emit_load_scalar(ptr %cg, ptr %u8ty2, i64 %ap_buf)
  %ap_el = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %apa1, ptr %ap_sub, ptr %ap_el)
  %ap_f2 = call i1 @ac_failed(ptr %cg)
  br i1 %ap_f2, label %cd_fail, label %do_append_store
do_append_store:
  %ap_off0 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %old_l, i64 %ap_esb)
  %ap_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %ap_off0, i64 1)
  %ap_dst = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %ap_buf, i64 %ap_off)
  call void @ac_emit_store_val(ptr %cg, ptr %ap_sub, i64 %ap_dst, ptr %ap_el)
  %new_l = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %old_l, i64 1)
  call void @ac_emit_store_scalar(ptr %cg, ptr %u8ty2, i64 %ap_buf, i64 %new_l)
  %ao0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 3, ptr %ao0, align 4
  %ao2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %ap_buf, ptr %ao2, align 8
  %ao4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %ap_ty, ptr %ao4, align 8
  ret void

user_op:
  ; Guard recursion depth
  %p_rd = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 18
  %rd = load i32, ptr %p_rd, align 4
  %too_deep = icmp sgt i32 %rd, 48
  br i1 %too_deep, label %fail_call, label %find_op

find_op:
  ; First check local LET op in scope, then module_find_op
  %sb = call ptr @ac_scope_find(ptr %scope, i32 %op_sym)
  %has_sb = icmp ne ptr %sb, null
  br i1 %has_sb, label %chk_sb_op, label %find_mod_op

chk_sb_op:
  %sb_io_p = getelementptr inbounds %CgBind, ptr %sb, i32 0, i32 1
  %sb_io = load i32, ptr %sb_io_p, align 4
  %is_lop = icmp ne i32 %sb_io, 0
  br i1 %is_lop, label %use_lop, label %find_mod_op

use_lop:
  %sb_np = getelementptr inbounds %CgBind, ptr %sb, i32 0, i32 3
  %lop_n = load ptr, ptr %sb_np, align 8
  br label %bind_args

find_mod_op:
  %p_mod = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %mop_n = call ptr @module_find_op(ptr %mod, i32 %op_sym)
  %has_mop = icmp ne ptr %mop_n, null
  br i1 %has_mop, label %bind_args, label %fail_call

bind_args:
  %opdef = phi ptr [ %lop_n, %use_lop ], [ %mop_n, %find_mod_op ]
  %op_par_p = getelementptr inbounds %AstNode, ptr %opdef, i32 0, i32 8
  %op_pars = load ptr, ptr %op_par_p, align 8
  %op_body_p = getelementptr inbounds %AstNode, ptr %opdef, i32 0, i32 5
  %op_body = load ptr, ptr %op_body_p, align 8
  %p_ar2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar2 = load ptr, ptr %p_ar2, align 8
  ; Evaluate all actual args in caller's scope FIRST (no shadowing bugs!)
  %ab = mul i64 %nargs, 32
  %avals = call ptr @arena_alloc(ptr %ar2, i64 %ab)
  br label %eval_args_loop

eval_args_loop:
  %ai = phi i64 [ 0, %bind_args ], [ %ai1, %eval_args_next ]
  %adone = icmp sge i64 %ai, %nargs
  br i1 %adone, label %push_binds, label %eval_args_next

eval_args_next:
  %anp = getelementptr inbounds ptr, ptr %args, i64 %ai
  %an = load ptr, ptr %anp, align 8
  %avp = getelementptr inbounds %CgVal, ptr %avals, i64 %ai
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %an, ptr null, ptr %avp)
  %ai1 = add i64 %ai, 1
  br label %eval_args_loop

push_binds:
  ; Build new scope chain over caller's scope (or null for module ops, keep scope for LET ops)
  %base_sc = phi ptr [ %scope, %eval_args_loop ]
  br label %pb_loop

pb_loop:
  %bi = phi i64 [ 0, %push_binds ], [ %bi1, %pb_body ]
  %cur_sc = phi ptr [ %base_sc, %push_binds ], [ %nb, %pb_body ]
  %bdone = icmp sge i64 %bi, %nargs
  br i1 %bdone, label %eval_body, label %pb_body

pb_body:
  %psp = getelementptr inbounds i32, ptr %op_pars, i64 %bi
  %psym = load i32, ptr %psp, align 4
  %avp2 = getelementptr inbounds %CgVal, ptr %avals, i64 %bi
  %nb = call ptr @arena_alloc(ptr %ar2, i64 40)
  %nb0 = getelementptr inbounds %CgBind, ptr %nb, i32 0, i32 0
  store i32 %psym, ptr %nb0, align 4
  %nb1 = getelementptr inbounds %CgBind, ptr %nb, i32 0, i32 1
  store i32 0, ptr %nb1, align 4
  %nb2 = getelementptr inbounds %CgBind, ptr %nb, i32 0, i32 2
  store ptr %cur_sc, ptr %nb2, align 8
  %nb3 = getelementptr inbounds %CgBind, ptr %nb, i32 0, i32 3
  store ptr %avp2, ptr %nb3, align 8
  %bi1 = add i64 %bi, 1
  br label %pb_loop

eval_body:
  %rd1 = add i32 %rd, 1
  store i32 %rd1, ptr %p_rd, align 4
  call void @ac_compile_expr(ptr %cg, ptr %cur_sc, ptr %op_body, ptr %hint_ty, ptr %out_cgv)
  store i32 %rd, ptr %p_rd, align 4
  ret void

fail_call:
  %fc_sym64 = sext i32 %op_sym to i64
  call void @ac_dbg(i64 3012, i64 %fc_sym64)
  call void @ac_fail(ptr %cg)
  ret void
}

; =============================================================================
; Part 4B-2: AST_EXCEPT Compiler and Main Expression Compiler (@ac_compile_expr)
; =============================================================================
define internal void @ac_compile_except(ptr %cg, ptr %scope, ptr %node, ptr %hint_ty, ptr %out_cgv) {
entry:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %base_n = load ptr, ptr %p_c0, align 8
  %base_v = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %base_n, ptr %hint_ty, ptr %base_v)

  ; Determine compound %AotType* for base (prefer base_v.ty if CG_PTR, else hint_ty)
  %bk_p = getelementptr inbounds %CgVal, ptr %base_v, i32 0, i32 0
  %bk = load i32, ptr %bk_p, align 4
  %is_bptr = icmp eq i32 %bk, 3
  %bty_p = getelementptr inbounds %CgVal, ptr %base_v, i32 0, i32 4
  %bty_raw = load ptr, ptr %bty_p, align 8
  %ty = select i1 %is_bptr, ptr %bty_raw, ptr %hint_ty
  %has_ty = icmp ne ptr %ty, null
  br i1 %has_ty, label %alloc_copy, label %fail_exc

fail_exc:
  call void @ac_dbg(i64 3037, i64 0)
  call void @ac_fail(ptr %cg)
  ret void

alloc_copy:
  %sb_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 2
  %sb = load i64, ptr %sb_p, align 8
  %buf_reg = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %sb)
  call void @ac_emit_store_val(ptr %cg, ptr %ty, i64 %buf_reg, ptr %base_v)

  ; Apply each AST_EXCEPT_SPEC
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %specs = load ptr, ptr %p_it, align 8
  %nspecs = load i64, ptr %p_cn, align 8
  br label %sp_loop

sp_loop:
  %si = phi i64 [ 0, %alloc_copy ], [ %si1, %sp_next ]
  %sdone = icmp sge i64 %si, %nspecs
  br i1 %sdone, label %sp_done, label %sp_body

sp_body:
  %spp = getelementptr inbounds ptr, ptr %specs, i64 %si
  %spec = load ptr, ptr %spp, align 8
  %p_rhs = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 5
  %rhs_n = load ptr, ptr %p_rhs, align 8
  %p_pit = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 8
  %p_pcn = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 9
  %path = load ptr, ptr %p_pit, align 8
  %plen = load i64, ptr %p_pcn, align 8
  br label %path_loop

path_loop:
  %pi = phi i64 [ 0, %sp_body ], [ %pi1, %path_step ]
  %cur_ptr = phi i64 [ %buf_reg, %sp_body ], [ %nxt_ptr, %path_step ]
  %cur_ty = phi ptr [ %ty, %sp_body ], [ %nxt_ty, %path_step ]
  %pdone = icmp sge i64 %pi, %plen
  br i1 %pdone, label %apply_rhs, label %path_body

path_body:
  %knp = getelementptr inbounds ptr, ptr %path, i64 %pi
  %kn = load ptr, ptr %knp, align 8
  %ctk_p = getelementptr inbounds %AotType, ptr %cur_ty, i32 0, i32 0
  %ctk = load i32, ptr %ctk_p, align 4
  %is_rec = icmp eq i32 %ctk, 5
  br i1 %is_rec, label %step_rec, label %step_func

step_rec:
  ; kn is AST_STR with op_or_sym = field sym_id
  %fs_p = getelementptr inbounds %AstNode, ptr %kn, i32 0, i32 1
  %fsym = load i32, ptr %fs_p, align 4
  %fld = call ptr @ac_rec_find_field(ptr %cur_ty, i32 %fsym)
  %fok = icmp ne ptr %fld, null
  br i1 %fok, label %step_rec_ok, label %fail_exc

step_rec_ok:
  %fo_p = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 1
  %fo32 = load i32, ptr %fo_p, align 4
  %fo = zext i32 %fo32 to i64
  %ft_p = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 2
  %ft = load ptr, ptr %ft_p, align 8
  %rp = call i64 @ac_emit_gep_off(ptr %cg, i64 %cur_ptr, i64 %fo)
  br label %path_step

step_func:
  %is_fn_ex = icmp eq i32 %ctk, 6
  br i1 %is_fn_ex, label %step_func_ok, label %fail_exc

step_func_ok:
  %sub_p = getelementptr inbounds %AotType, ptr %cur_ty, i32 0, i32 5
  %sub = load ptr, ptr %sub_p, align 8
  %sub_nn = icmp ne ptr %sub, null
  br i1 %sub_nn, label %step_func_go, label %fail_exc

step_func_go:
  %kval = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %kn, ptr null, ptr %kval)
  %ssb_p = getelementptr inbounds %AotType, ptr %sub, i32 0, i32 2
  %ssb = load i64, ptr %ssb_p, align 8
  %sidx = call i64 @ac_emit_slot_idx(ptr %cg, ptr %cur_ty, ptr %kval)
  %soff = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %sidx, i64 %ssb)
  %fp = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %cur_ptr, i64 %soff)
  br label %path_step

path_step:
  %nxt_ptr = phi i64 [ %rp, %step_rec_ok ], [ %fp, %step_func_go ]
  %nxt_ty = phi ptr [ %ft, %step_rec_ok ], [ %sub, %step_func_go ]
  %pi1 = add i64 %pi, 1
  br label %path_loop

apply_rhs:
  ; Bind '@' (sym_id = -1) to current slot value
  %at_val = alloca %CgVal, align 8
  %atk_p = getelementptr inbounds %AotType, ptr %cur_ty, i32 0, i32 0
  %atk = load i32, ptr %atk_p, align 4
  %at_is_sc = icmp sle i32 %atk, 4
  br i1 %at_is_sc, label %at_sc, label %at_pt

at_sc:
  %at_r = call i64 @ac_emit_load_scalar(ptr %cg, ptr %cur_ty, i64 %cur_ptr)
  %a0 = getelementptr inbounds %CgVal, ptr %at_val, i32 0, i32 0
  store i32 2, ptr %a0, align 4
  %a2 = getelementptr inbounds %CgVal, ptr %at_val, i32 0, i32 2
  store i64 %at_r, ptr %a2, align 8
  %a4 = getelementptr inbounds %CgVal, ptr %at_val, i32 0, i32 4
  store ptr %cur_ty, ptr %a4, align 8
  br label %do_rhs

at_pt:
  %ap0 = getelementptr inbounds %CgVal, ptr %at_val, i32 0, i32 0
  store i32 3, ptr %ap0, align 4
  %ap2 = getelementptr inbounds %CgVal, ptr %at_val, i32 0, i32 2
  store i64 %cur_ptr, ptr %ap2, align 8
  %ap4 = getelementptr inbounds %CgVal, ptr %at_val, i32 0, i32 4
  store ptr %cur_ty, ptr %ap4, align 8
  br label %do_rhs

do_rhs:
  %at_bind = alloca %CgBind, align 8
  %ab0 = getelementptr inbounds %CgBind, ptr %at_bind, i32 0, i32 0
  store i32 -1, ptr %ab0, align 4
  %ab1 = getelementptr inbounds %CgBind, ptr %at_bind, i32 0, i32 1
  store i32 0, ptr %ab1, align 4
  %ab2 = getelementptr inbounds %CgBind, ptr %at_bind, i32 0, i32 2
  store ptr %scope, ptr %ab2, align 8
  %ab3 = getelementptr inbounds %CgBind, ptr %at_bind, i32 0, i32 3
  store ptr %at_val, ptr %ab3, align 8
  %rhs_v = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %at_bind, ptr %rhs_n, ptr %cur_ty, ptr %rhs_v)
  call void @ac_emit_store_val(ptr %cg, ptr %cur_ty, i64 %cur_ptr, ptr %rhs_v)
  br label %sp_next

sp_next:
  %si1 = add i64 %si, 1
  br label %sp_loop

sp_done:
  %o0 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 0
  store i32 3, ptr %o0, align 4
  %o2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %buf_reg, ptr %o2, align 8
  %o4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %ty, ptr %o4, align 8
  ret void
}

; =============================================================================
; Main Expression Compiler: @ac_compile_expr
; =============================================================================
define internal void @ac_compile_expr(ptr %cg, ptr %scope, ptr %node, ptr %hint_ty, ptr %out_cgv) {
entry:
  call ptr @rt_memset(ptr %out_cgv, i8 0, i64 32)
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %log_null_e, label %chk_f0
log_null_e:
  call void @ac_dbg(i64 101, i64 0)
  ret void
chk_f0:
  %f0 = call i1 @ac_failed(ptr %cg)
  br i1 %f0, label %ret_end, label %dispatch

ret_end:
  ret void

fail_e:
  %fk_e = load i32, ptr %node, align 4
  %fk_e64 = sext i32 %fk_e to i64
  call void @ac_dbg(i64 100, i64 %fk_e64)
  call void @ac_fail(ptr %cg)
  ret void

dispatch:
  %pk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  %pln_d = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %ln_d = load i32, ptr %pln_d, align 4
  %ln_d64 = sext i32 %ln_d to i64
  %k_d64 = sext i32 %k to i64
  store i64 %ln_d64, ptr @g_dbg_line, align 8
  store i64 %k_d64, ptr @g_dbg_kind, align 8
  %pop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %pop, align 4
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8

  switch i32 %k, label %fail_e [
    i32 1,  label %e_int
    i32 2,  label %e_bool
    i32 3,  label %e_str
    i32 4,  label %e_ident
    i32 5,  label %e_prime
    i32 6,  label %e_at
    i32 7,  label %e_model
    i32 10, label %e_unary
    i32 11, label %e_binary
    i32 12, label %e_and_list
    i32 13, label %e_or_list
    i32 14, label %e_if
    i32 15, label %e_case
    i32 17, label %e_let
    i32 20, label %e_quant
    i32 21, label %e_choose
    i32 23, label %e_set_enum
    i32 24, label %e_set_filter
    i32 25, label %e_set_map
    i32 26, label %e_tuple
    i32 30, label %e_record
    i32 33, label %e_field_acc
    i32 34, label %e_func_def
    i32 36, label %e_func_app
    i32 37, label %e_except
    i32 40, label %e_call
  ]

; --- Literals ---
e_int:
  %iv_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %iv_p, align 8
  %iv_lo = icmp slt i64 %iv, -2147483648
  %iv_hi = icmp sgt i64 %iv, 2147483647
  %iv_ovf = or i1 %iv_lo, %iv_hi
  br i1 %iv_ovf, label %fail_e, label %e_int_ok

e_int_ok:
  %vi = call ptr @val_make_int(ptr %ar, i64 %iv)
  store i32 1, ptr %out_cgv, align 4
  %oi4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vi, ptr %oi4, align 8
  ret void

e_bool:
  %bv_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %bv_p, align 8
  %vb = call ptr @val_make_bool(ptr %ar, i64 %bv)
  store i32 1, ptr %out_cgv, align 4
  %ob4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vb, ptr %ob4, align 8
  ret void

e_str:
  %vs = call ptr @val_make_str(ptr %ar, i32 %op)
  store i32 1, ptr %out_cgv, align 4
  %os4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vs, ptr %os4, align 8
  ret void

e_model:
  call i32 @ac_intern_model(ptr %cg, i32 %op)
  %vm = call ptr @val_make_model(ptr %ar, i32 %op)
  store i32 1, ptr %out_cgv, align 4
  %om4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vm, ptr %om4, align 8
  ret void

e_at:
  %atb = call ptr @ac_scope_find(ptr %scope, i32 -1)
  %has_at = icmp ne ptr %atb, null
  br i1 %has_at, label %at_hit, label %fail_e
at_hit:
  %at_vp = getelementptr inbounds %CgBind, ptr %atb, i32 0, i32 3
  %at_v = load ptr, ptr %at_vp, align 8
  call ptr @rt_memcpy(ptr %out_cgv, ptr %at_v, i64 32)
  ret void

e_prime:
  %pr_c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pr_c0 = load ptr, ptr %pr_c0_p, align 8
  %p_un = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 13
  %old_un = load i32, ptr %p_un, align 4
  store i32 1, ptr %p_un, align 4
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %pr_c0, ptr %hint_ty, ptr %out_cgv)
  store i32 %old_un, ptr %p_un, align 4
  ret void

; --- Identifiers ---
e_ident:
  ; 1. Lexical scope
  %sb = call ptr @ac_scope_find(ptr %scope, i32 %op)
  %in_sc = icmp ne ptr %sb, null
  br i1 %in_sc, label %id_scope, label %id_chk_var

id_scope:
  %sb_io_p = getelementptr inbounds %CgBind, ptr %sb, i32 0, i32 1
  %sb_io = load i32, ptr %sb_io_p, align 4
  %sb_vp = getelementptr inbounds %CgBind, ptr %sb, i32 0, i32 3
  %sb_v = load ptr, ptr %sb_vp, align 8
  %is_so = icmp ne i32 %sb_io, 0
  br i1 %is_so, label %id_local_op, label %id_local_val

id_local_val:
  call ptr @rt_memcpy(ptr %out_cgv, ptr %sb_v, i64 32)
  ret void

id_local_op:
  %lo_b_p = getelementptr inbounds %AstNode, ptr %sb_v, i32 0, i32 5
  %lo_b = load ptr, ptr %lo_b_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %lo_b, ptr %hint_ty, ptr %out_cgv)
  ret void

id_chk_var:
  %p_mod = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %vidx = call i32 @module_find_var(ptr %mod, i32 %op)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %id_var, label %id_chk_const

id_var:
  %v64 = sext i32 %vidx to i64
  %p_vt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  %vt = load ptr, ptr %p_vt, align 8
  %vtp = getelementptr inbounds ptr, ptr %vt, i64 %v64
  %vty = load ptr, ptr %vtp, align 8
  %p_vo = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 9
  %vo = load ptr, ptr %p_vo, align 8
  %vop = getelementptr inbounds i64, ptr %vo, i64 %v64
  %voff = load i64, ptr %vop, align 8
  %p_un2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 13
  %un2 = load i32, ptr %p_un2, align 4
  %p_cr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 14
  %p_nr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 15
  %cr = load i64, ptr %p_cr, align 8
  %nr = load i64, ptr %p_nr, align 8
  %use_n = icmp ne i32 %un2, 0
  %base_r = select i1 %use_n, i64 %nr, i64 %cr
  %vptr = call i64 @ac_emit_gep_off(ptr %cg, i64 %base_r, i64 %voff)
  %vtk_p = getelementptr inbounds %AotType, ptr %vty, i32 0, i32 0
  %vtk = load i32, ptr %vtk_p, align 4
  %vis_sc = icmp sle i32 %vtk, 4
  br i1 %vis_sc, label %id_var_sc, label %id_var_ptr

id_var_sc:
  %vr = call i64 @ac_emit_load_scalar(ptr %cg, ptr %vty, i64 %vptr)
  store i32 2, ptr %out_cgv, align 4
  %ov2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %vr, ptr %ov2, align 8
  %ov4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vty, ptr %ov4, align 8
  ret void

id_var_ptr:
  store i32 3, ptr %out_cgv, align 4
  %op2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %vptr, ptr %op2, align 8
  %op4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vty, ptr %op4, align 8
  ret void

id_chk_const:
  %cidx = call i32 @module_find_const(ptr %mod, i32 %op)
  %is_c = icmp sge i32 %cidx, 0
  br i1 %is_c, label %id_const, label %id_chk_op

id_const:
  %p_cv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 6
  %cv_arr = load ptr, ptr %p_cv, align 8
  %c64 = sext i32 %cidx to i64
  %cvp = getelementptr inbounds ptr, ptr %cv_arr, i64 %c64
  %cval = load ptr, ptr %cvp, align 8
  store i32 1, ptr %out_cgv, align 4
  %oc4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %cval, ptr %oc4, align 8
  ret void

id_chk_op:
  %opdef = call ptr @module_find_op(ptr %mod, i32 %op)
  %has_op = icmp ne ptr %opdef, null
  br i1 %has_op, label %id_op, label %id_eval_fallback

id_op:
  %p_rd = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 18
  %rd = load i32, ptr %p_rd, align 4
  %td = icmp sgt i32 %rd, 48
  br i1 %td, label %fail_e, label %id_op_go
id_op_go:
  %rd1 = add i32 %rd, 1
  store i32 %rd1, ptr %p_rd, align 4
  %ob_p = getelementptr inbounds %AstNode, ptr %opdef, i32 0, i32 5
  %ob = load ptr, ptr %ob_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr null, ptr %ob, ptr %hint_ty, ptr %out_cgv)
  store i32 %rd, ptr %p_rd, align 4
  ret void

id_eval_fallback:
  ; E.g. BOOLEAN or constant identifier
  %fv = call ptr @ac_eval_const_ast(ptr %cg, ptr %node)
  %fok = icmp ne ptr %fv, null
  br i1 %fok, label %id_fb_ok, label %fail_e
id_fb_ok:
  store i32 1, ptr %out_cgv, align 4
  %of4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fv, ptr %of4, align 8
  ret void

; --- Unary ---
e_unary:
  %u_c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %u_c0 = load ptr, ptr %u_c0_p, align 8
  ; Handle -2147483648 literal directly before e_int rejects 2147483648
  %u_is_neg2 = icmp eq i32 %op, 2
  br i1 %u_is_neg2, label %u_chk_min32, label %u_chk_un

u_chk_min32:
  %u_c0_nn = icmp ne ptr %u_c0, null
  br i1 %u_c0_nn, label %u_chk_min32_k, label %u_chk_un

u_chk_min32_k:
  %u_c0_k = load i32, ptr %u_c0, align 4
  %u_c0_int = icmp eq i32 %u_c0_k, 1
  br i1 %u_c0_int, label %u_chk_min32_v, label %u_chk_un

u_chk_min32_v:
  %u_c0_ivp = getelementptr inbounds %AstNode, ptr %u_c0, i32 0, i32 4
  %u_c0_iv = load i64, ptr %u_c0_ivp, align 8
  %u_is_m32 = icmp eq i64 %u_c0_iv, 2147483648
  br i1 %u_is_m32, label %u_ret_m32, label %u_chk_un

u_ret_m32:
  %vi_m32 = call ptr @val_make_int(ptr %ar, i64 -2147483648)
  store i32 1, ptr %out_cgv, align 4
  %om32_4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vi_m32, ptr %om32_4, align 8
  ret void

u_chk_un:
  ; UOP_UNION (4) over AST_SET_MAP (25): UNION { e(x) : x \in S }
  %is_un = icmp eq i32 %op, 4
  br i1 %is_un, label %u_union, label %u_eval_arg

u_union:
  %uc_kp = getelementptr inbounds %AstNode, ptr %u_c0, i32 0, i32 0
  %uc_k = load i32, ptr %uc_kp, align 4
  %is_sm = icmp eq i32 %uc_k, 25
  br i1 %is_sm, label %u_union_map, label %fail_e

u_union_map:
  %um_cntp = getelementptr inbounds %AstNode, ptr %u_c0, i32 0, i32 9
  %um_cnt = load i64, ptr %um_cntp, align 8
  %um_cnt1 = icmp eq i64 %um_cnt, 1
  br i1 %um_cnt1, label %u_union_map2, label %fail_e

u_union_map2:
  %um_bd_p = getelementptr inbounds %AstNode, ptr %u_c0, i32 0, i32 5
  %um_bd = load ptr, ptr %um_bd_p, align 8
  %um_it_p = getelementptr inbounds %AstNode, ptr %u_c0, i32 0, i32 8
  %um_it = load ptr, ptr %um_it_p, align 8
  %um_itnn = icmp ne ptr %um_it, null
  br i1 %um_itnn, label %u_union_map3, label %fail_e

u_union_map3:
  %um_bnd = load ptr, ptr %um_it, align 8
  %um_bnn = icmp ne ptr %um_bnd, null
  br i1 %um_bnn, label %u_union_map4, label %fail_e

u_union_map4:
  %um_bfp = getelementptr inbounds %AstNode, ptr %um_bnd, i32 0, i32 3
  %um_bf = load i32, ptr %um_bfp, align 4
  %um_tb = and i32 %um_bf, 8
  %um_vcp = getelementptr inbounds %AstNode, ptr %um_bnd, i32 0, i32 9
  %um_vc = load i64, ptr %um_vcp, align 8
  %um_dom_p = getelementptr inbounds %AstNode, ptr %um_bnd, i32 0, i32 5
  %um_dom = load ptr, ptr %um_dom_p, align 8
  %um_ok1 = icmp eq i32 %um_tb, 0
  %um_ok2 = icmp sle i64 %um_vc, 1
  %um_ok3 = icmp ne ptr %um_dom, null
  %um_ok12 = and i1 %um_ok1, %um_ok2
  %um_ok = and i1 %um_ok12, %um_ok3
  br i1 %um_ok, label %u_union_map5, label %fail_e

u_union_map5:
  %um_sym_p = getelementptr inbounds %AstNode, ptr %um_bnd, i32 0, i32 1
  %um_sym = load i32, ptr %um_sym_p, align 4
  %um_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %um_dom, ptr null, ptr %um_set)
  %um_acc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %um_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %um_acc, i64 %um_z)
  %um_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %um_ctx, align 8
  %uc1 = getelementptr inbounds %IterCtx, ptr %um_ctx, i32 0, i32 1
  store ptr %um_bd, ptr %uc1, align 8
  %uc2 = getelementptr inbounds %IterCtx, ptr %um_ctx, i32 0, i32 2
  store i32 %um_sym, ptr %uc2, align 4
  %uc3 = getelementptr inbounds %IterCtx, ptr %um_ctx, i32 0, i32 3
  store i32 6, ptr %uc3, align 4
  %uc4 = getelementptr inbounds %IterCtx, ptr %um_ctx, i32 0, i32 4
  store i64 %um_acc, ptr %uc4, align 8
  %uc6 = getelementptr inbounds %IterCtx, ptr %um_ctx, i32 0, i32 6
  store ptr %hint_ty, ptr %uc6, align 8
  call void @ac_iter_set(ptr %cg, ptr %um_set, ptr @ac_iter_expr_cb, ptr %um_ctx)
  %um_r = call i64 @ac_emit_load_i64(ptr %cg, i64 %um_acc)
  store i32 2, ptr %out_cgv, align 4
  %uo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %um_r, ptr %uo2, align 8
  %uo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %uo4, align 8
  ret void

u_eval_arg:
  %is_u1 = icmp eq i32 %op, 1
  %is_u2 = icmp eq i32 %op, 2
  %is_u5 = icmp eq i32 %op, 5
  %is_u12 = or i1 %is_u1, %is_u2
  %is_uok = or i1 %is_u12, %is_u5
  br i1 %is_uok, label %u_eval_arg_ok, label %fail_e

u_eval_arg_ok:
  %ua = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %u_c0, ptr null, ptr %ua)
  %uak = load i32, ptr %ua, align 4
  ; UOP_NOT (1)
  %is_not = icmp eq i32 %op, 1
  br i1 %is_not, label %u_not, label %u_chk_neg

u_not:
  %un_c = icmp eq i32 %uak, 1
  br i1 %un_c, label %u_not_c, label %u_not_d
u_not_c:
  %un_vp = getelementptr inbounds %CgVal, ptr %ua, i32 0, i32 4
  %un_v = load ptr, ptr %un_vp, align 8
  %un_ap = getelementptr inbounds %Val, ptr %un_v, i32 0, i32 3
  %un_a = load i64, ptr %un_ap, align 8
  %un_inv = xor i64 %un_a, 1
  %un_nv = call ptr @val_make_bool(ptr %ar, i64 %un_inv)
  store i32 1, ptr %out_cgv, align 4
  %uno4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %un_nv, ptr %uno4, align 8
  ret void
u_not_d:
  %un_r = call i64 @ac_val_to_i64(ptr %cg, ptr %ua, ptr null)
  %un_x = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_xor, i64 %un_r, i64 1)
  store i32 2, ptr %out_cgv, align 4
  %und2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %un_x, ptr %und2, align 8
  ret void

u_chk_neg:
  %is_neg = icmp eq i32 %op, 2
  br i1 %is_neg, label %u_neg, label %u_chk_dom

u_neg:
  %ug_c = icmp eq i32 %uak, 1
  br i1 %ug_c, label %u_neg_c, label %u_neg_d
u_neg_c:
  %ug_vp = getelementptr inbounds %CgVal, ptr %ua, i32 0, i32 4
  %ug_v = load ptr, ptr %ug_vp, align 8
  %ug_vt = load i32, ptr %ug_v, align 4
  %ug_isi = icmp eq i32 %ug_vt, 1
  br i1 %ug_isi, label %u_neg_c_go, label %fail_e
u_neg_c_go:
  %ug_ap = getelementptr inbounds %Val, ptr %ug_v, i32 0, i32 3
  %ug_a = load i64, ptr %ug_ap, align 8
  %ug_n = sub i64 0, %ug_a
  %ug_lo = icmp slt i64 %ug_n, -2147483648
  %ug_hi = icmp sgt i64 %ug_n, 2147483647
  %ug_ov = or i1 %ug_lo, %ug_hi
  br i1 %ug_ov, label %fail_e, label %u_neg_c_ok
u_neg_c_ok:
  %ug_nv = call ptr @val_make_int(ptr %ar, i64 %ug_n)
  store i32 1, ptr %out_cgv, align 4
  %ugo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %ug_nv, ptr %ugo4, align 8
  ret void
u_neg_d:
  %ug_r = call i64 @ac_val_to_i64(ptr %cg, ptr %ua, ptr null)
  %ug_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %ug_s = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %ug_z, i64 %ug_r)
  call void @ac_emit_chk_i32(ptr %cg, i64 %ug_s)
  store i32 2, ptr %out_cgv, align 4
  %ugd2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %ug_s, ptr %ugd2, align 8
  ret void

u_chk_dom:
  %is_dom = icmp eq i32 %op, 5
  br i1 %is_dom, label %u_dom, label %fail_e

u_dom:
  ; UOP_DOMAIN (5): TY_DYN_FUNC (8) -> CG_INTERVAL(lo, hi); TY_FUNC -> CG_INTERVAL/const; CG_CONST -> val_func_domain
  %ud_ptr = icmp eq i32 %uak, 3
  br i1 %ud_ptr, label %u_dom_ptr, label %u_dom_const

u_dom_ptr:
  %ud_r_p = getelementptr inbounds %CgVal, ptr %ua, i32 0, i32 2
  %ud_r = load i64, ptr %ud_r_p, align 8
  %ud_ty_p = getelementptr inbounds %CgVal, ptr %ua, i32 0, i32 4
  %ud_ty = load ptr, ptr %ud_ty_p, align 8
  %ud_tk = load i32, ptr %ud_ty, align 4
  %is_df = icmp eq i32 %ud_tk, 8
  br i1 %is_df, label %u_dom_dynfunc, label %u_dom_stfunc

u_dom_dynfunc:
  %df_lo = call i64 @ac_emit_load_i64(ptr %cg, i64 %ud_r)
  %df_hip = call i64 @ac_emit_gep_off(ptr %cg, i64 %ud_r, i64 8)
  %df_hi = call i64 @ac_emit_load_i64(ptr %cg, i64 %df_hip)
  store i32 4, ptr %out_cgv, align 4
  %df2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %df_lo, ptr %df2, align 8
  %df3 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 3
  store i64 %df_hi, ptr %df3, align 8
  ret void

u_dom_stfunc:
  %sf_lo_p = getelementptr inbounds %AotType, ptr %ud_ty, i32 0, i32 3
  %sf_hi_p = getelementptr inbounds %AotType, ptr %ud_ty, i32 0, i32 4
  %sf_lo = load i64, ptr %sf_lo_p, align 8
  %sf_hi = load i64, ptr %sf_hi_p, align 8
  %sf_iv = call ptr @val_make_interval(ptr %ar, i64 %sf_lo, i64 %sf_hi)
  store i32 1, ptr %out_cgv, align 4
  %sf4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %sf_iv, ptr %sf4, align 8
  ret void

u_dom_const:
  %udc_v = call ptr @ac_eval_const_ast(ptr %cg, ptr %node)
  %udc_ok = icmp ne ptr %udc_v, null
  br i1 %udc_ok, label %u_dom_const_ok, label %fail_e

u_dom_const_ok:
  store i32 1, ptr %out_cgv, align 4
  %udc4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %udc_v, ptr %udc4, align 8
  ret void

; --- Binary ---
e_binary:
  %b_c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %b_c1_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %b_c0 = load ptr, ptr %b_c0_p, align 8
  %b_c1 = load ptr, ptr %b_c1_p, align 8

  ; Short-circuit boolean operators: BOP_AND(1), BOP_OR(2), BOP_IMPLIES(3)
  %is_sc_bool = icmp sle i32 %op, 3
  br i1 %is_sc_bool, label %b_sc_bool, label %b_chk_typeok_in

b_sc_bool:
  %bl = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %b_c0, ptr null, ptr %bl)
  %blk = load i32, ptr %bl, align 4
  %bl_const = icmp eq i32 %blk, 1
  br i1 %bl_const, label %b_sc_const, label %b_sc_dyn

b_sc_const:
  %bl_vp = getelementptr inbounds %CgVal, ptr %bl, i32 0, i32 4
  %bl_v = load ptr, ptr %bl_vp, align 8
  %bl_ap = getelementptr inbounds %Val, ptr %bl_v, i32 0, i32 3
  %bl_a = load i64, ptr %bl_ap, align 8
  %bl_t = icmp ne i64 %bl_a, 0
  ; AND: if false -> false; if true -> rhs
  ; OR:  if true  -> true;  if false -> rhs
  ; IMP: if false -> true;  if true -> rhs
  %is_and_c = icmp eq i32 %op, 1
  %is_or_c  = icmp eq i32 %op, 2
  %sc_short_and = and i1 %is_and_c, %bl_t
  %sc_short_or  = and i1 %is_or_c, %bl_t
  br i1 %is_and_c, label %bsc_and, label %bsc_or_imp
bsc_and:
  br i1 %bl_t, label %bsc_eval_rhs, label %bsc_ret_false
bsc_or_imp:
  br i1 %is_or_c, label %bsc_or, label %bsc_imp
bsc_or:
  br i1 %bl_t, label %bsc_ret_true, label %bsc_eval_rhs
bsc_imp:
  br i1 %bl_t, label %bsc_eval_rhs, label %bsc_ret_true

bsc_ret_false:
  %vbf = call ptr @val_make_bool(ptr %ar, i64 0)
  store i32 1, ptr %out_cgv, align 4
  %bf4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vbf, ptr %bf4, align 8
  ret void

bsc_ret_true:
  %vbt = call ptr @val_make_bool(ptr %ar, i64 1)
  store i32 1, ptr %out_cgv, align 4
  %bt4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vbt, ptr %bt4, align 8
  ret void

bsc_eval_rhs:
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %b_c1, ptr null, ptr %out_cgv)
  ret void

b_sc_dyn:
  %bl_r = call i64 @ac_val_to_i64(ptr %cg, ptr %bl, ptr null)
  %b_res = call i64 @ac_emit_alloca_i64(ptr %cg)
  %l_rhs = call i64 @ac_new_lbl(ptr %cg)
  %l_mrg = call i64 @ac_new_lbl(ptr %cg)
  %is_and_d = icmp eq i32 %op, 1
  %def_v = select i1 %is_and_d, i64 0, i64 1
  %r_def = call i64 @ac_emit_const_i64(ptr %cg, i64 %def_v)
  call void @ac_emit_store_i64(ptr %cg, i64 %b_res, i64 %r_def)
  %is_or_d = icmp eq i32 %op, 2
  %tl = select i1 %is_or_d, i64 %l_mrg, i64 %l_rhs
  %fl = select i1 %is_or_d, i64 %l_rhs, i64 %l_mrg
  call void @ac_emit_cbr(ptr %cg, i64 %bl_r, i64 %tl, i64 %fl)
  call void @ac_lbl_def(ptr %cg, i64 %l_rhs)
  %br = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %b_c1, ptr null, ptr %br)
  %br_r = call i64 @ac_val_to_i64(ptr %cg, ptr %br, ptr null)
  call void @ac_emit_store_i64(ptr %cg, i64 %b_res, i64 %br_r)
  call void @ac_emit_br(ptr %cg, i64 %l_mrg)
  call void @ac_lbl_def(ptr %cg, i64 %l_mrg)
  %b_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %b_res)
  store i32 2, ptr %out_cgv, align 4
  %bo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %b_out, ptr %bo2, align 8
  ret void

b_chk_typeok_in:
  ; Check for TypeOK membership: x \in [D -> R] / SUBSET S / [f: T] / Seq(T)
  %is_in_op = icmp eq i32 %op, 18
  br i1 %is_in_op, label %chk_tset_rhs, label %b_eval_both

chk_tset_rhs:
  ; If RHS is a static type set (AST_FUNC_SET / AST_RECORD_SET / UOP_SUBSET / Seq(...) / 0-arg op returning one)
  ; and LHS is a packed state variable whose schema was derived from TypeOK, and RHS has no trap exprs -> TRUE!
  %c0_k = load i32, ptr %b_c0, align 4
  %c0_id = icmp eq i32 %c0_k, 4
  br i1 %c0_id, label %chk_tset_v, label %b_eval_both
chk_tset_v:
  %c0_sp = getelementptr inbounds %AstNode, ptr %b_c0, i32 0, i32 1
  %c0_s = load i32, ptr %c0_sp, align 4
  %p_tsm = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %tsm = load ptr, ptr %p_tsm, align 8
  %ts_vi = call i32 @module_find_var(ptr %tsm, i32 %c0_s)
  %ts_isv = icmp sge i32 %ts_vi, 0
  br i1 %ts_isv, label %chk_tset_r, label %b_eval_both
chk_tset_r:
  %c1_k = load i32, ptr %b_c1, align 4
  %c1_op_p = getelementptr inbounds %AstNode, ptr %b_c1, i32 0, i32 1
  %c1_op = load i32, ptr %c1_op_p, align 4
  %is_fs_r = icmp eq i32 %c1_k, 35
  %is_rs_r = icmp eq i32 %c1_k, 31
  %is_un_r = icmp eq i32 %c1_k, 10
  %is_su_r = icmp eq i32 %c1_op, 3
  %is_pw_r = and i1 %is_un_r, %is_su_r
  %is_cl_r = icmp eq i32 %c1_k, 40
  %is_sq_nm = call i1 @ac_sym_eq_cstr(i32 %c1_op, ptr @.bn_seq)
  %is_sq_r = and i1 %is_cl_r, %is_sq_nm
  %t1 = or i1 %is_fs_r, %is_rs_r
  %t2 = or i1 %is_pw_r, %is_sq_r
  %is_typeok_in = or i1 %t1, %t2
  br i1 %is_typeok_in, label %chk_tset_trap, label %b_eval_both
chk_tset_trap:
  %ts_trap = call i1 @ac_ast_has_trap(ptr %b_c1, i32 0)
  br i1 %ts_trap, label %b_eval_both, label %bsc_ret_true

b_eval_both:
  %lhs = alloca %CgVal, align 8
  %rhs = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %b_c0, ptr null, ptr %lhs)
  %lhs_ty_p = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %lhs_ty = load ptr, ptr %lhs_ty_p, align 8
  %lhs_k = load i32, ptr %lhs, align 4
  %pass_ht = icmp eq i32 %lhs_k, 2
  %rhs_ht = select i1 %pass_ht, ptr %lhs_ty, ptr null
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %b_c1, ptr %rhs_ht, ptr %rhs)
  %rhs_k = load i32, ptr %rhs, align 4
  %l_bad = icmp eq i32 %lhs_k, 0
  %r_bad = icmp eq i32 %rhs_k, 0
  %lr_bad = or i1 %l_bad, %r_bad
  br i1 %lr_bad, label %b_eval_fail, label %b_eval_ok

b_eval_fail:
  call void @ac_fail(ptr %cg)
  store i32 0, ptr %out_cgv, align 4
  ret void

b_eval_ok:
  ; Constant fold if BOTH lhs and rhs are CG_CONST (for arithmetic & comparisons & dotdot)
  %l_is_c = icmp eq i32 %lhs_k, 1
  %r_is_c = icmp eq i32 %rhs_k, 1
  %both_c = and i1 %l_is_c, %r_is_c
  br i1 %both_c, label %b_fold_const, label %b_dyn_ops

b_fold_const:
  %lv_p = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %rv_p = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %lv = load ptr, ptr %lv_p, align 8
  %rv = load ptr, ptr %rv_p, align 8
  %lt = load i32, ptr %lv, align 4
  %rt = load i32, ptr %rv, align 4
  ; EQ(5) / NEQ(6) on any two constants via @val_cmp
  %is_eq_c = icmp eq i32 %op, 5
  %is_ne_c = icmp eq i32 %op, 6
  %is_eqne_c = or i1 %is_eq_c, %is_ne_c
  br i1 %is_eqne_c, label %bf_eqne, label %bf_chk_int

bf_eqne:
  call void @val_clear_cmp_err()
  %cmp = call i32 @val_cmp(ptr %lv, ptr %rv)
  %cmp_err = call i32 @val_take_cmp_err()
  %cmp_bad = icmp ne i32 %cmp_err, 0
  br i1 %cmp_bad, label %bf_fail, label %bf_eqne_ok

bf_eqne_ok:
  %eq0 = icmp eq i32 %cmp, 0
  %res_b = select i1 %is_eq_c, i1 %eq0, i1 false
  %ne0 = icmp ne i32 %cmp, 0
  %res_b2 = select i1 %is_eq_c, i1 %eq0, i1 %ne0
  %rb64 = zext i1 %res_b2 to i64
  %vb2 = call ptr @val_make_bool(ptr %ar, i64 %rb64)
  store i32 1, ptr %out_cgv, align 4
  %ob2_4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %vb2, ptr %ob2_4, align 8
  ret void

bf_chk_int:
  %li = icmp eq i32 %lt, 1
  %ri = icmp eq i32 %rt, 1
  %bi = and i1 %li, %ri
  br i1 %bi, label %bf_int, label %b_dyn_ops

bf_int:
  %la_p = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %ra_p = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %la = load i64, ptr %la_p, align 8
  %ra = load i64, ptr %ra_p, align 8
  switch i32 %op, label %b_dyn_ops [
    i32 7,  label %bf_lt
    i32 8,  label %bf_le
    i32 9,  label %bf_gt
    i32 10, label %bf_ge
    i32 11, label %bf_add
    i32 12, label %bf_sub
    i32 13, label %bf_mul
    i32 14, label %bf_div
    i32 15, label %bf_mod
    i32 17, label %bf_dd
  ]
bf_lt:
  %flt = icmp slt i64 %la, %ra
  br label %bf_ret_b
bf_le:
  %fle = icmp sle i64 %la, %ra
  br label %bf_ret_b
bf_gt:
  %fgt = icmp sgt i64 %la, %ra
  br label %bf_ret_b
bf_ge:
  %fge = icmp sge i64 %la, %ra
  br label %bf_ret_b
bf_ret_b:
  %fb = phi i1 [ %flt, %bf_lt ], [ %fle, %bf_le ], [ %fgt, %bf_gt ], [ %fge, %bf_ge ]
  %fb64 = zext i1 %fb to i64
  %fbv = call ptr @val_make_bool(ptr %ar, i64 %fb64)
  store i32 1, ptr %out_cgv, align 4
  %fb4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fbv, ptr %fb4, align 8
  ret void
bf_add:
  %fadd = add i64 %la, %ra
  br label %bf_ret_i
bf_sub:
  %fsub = sub i64 %la, %ra
  br label %bf_ret_i
bf_mul:
  %fmul_p = call {i64, i1} @llvm.smul.with.overflow.i64(i64 %la, i64 %ra)
  %fmul = extractvalue {i64, i1} %fmul_p, 0
  %fmul_ov = extractvalue {i64, i1} %fmul_p, 1
  br i1 %fmul_ov, label %bf_fail, label %bf_ret_i
bf_div:
  %fd_z = icmp eq i64 %ra, 0
  br i1 %fd_z, label %bf_fail, label %bf_div_ok
bf_div_ok:
  %fd_min = icmp eq i64 %la, -9223372036854775808
  %fd_m1 = icmp eq i64 %ra, -1
  %fd_ov = and i1 %fd_min, %fd_m1
  br i1 %fd_ov, label %bf_fail, label %bf_div_go
bf_div_go:
  %fd_q = sdiv i64 %la, %ra
  %fd_r = srem i64 %la, %ra
  %fd_rnz = icmp ne i64 %fd_r, 0
  %fd_rn = icmp slt i64 %fd_r, 0
  %fd_bn = icmp slt i64 %ra, 0
  %fd_df = xor i1 %fd_rn, %fd_bn
  %fd_aj = and i1 %fd_rnz, %fd_df
  %fd_aj64 = zext i1 %fd_aj to i64
  %fdiv = sub i64 %fd_q, %fd_aj64
  br label %bf_ret_i
bf_mod:
  %fm_le0 = icmp sle i64 %ra, 0
  br i1 %fm_le0, label %bf_fail, label %bf_mod_go
bf_mod_go:
  %fm_r = srem i64 %la, %ra
  %fm_neg = icmp slt i64 %fm_r, 0
  %fm_add = add i64 %fm_r, %ra
  %fmod = select i1 %fm_neg, i64 %fm_add, i64 %fm_r
  br label %bf_ret_i
bf_fail:
  call void @ac_fail(ptr %cg)
  ret void
bf_ret_i:
  %fi = phi i64 [ %fadd, %bf_add ], [ %fsub, %bf_sub ], [ %fmul, %bf_mul ], [ %fdiv, %bf_div_go ], [ %fmod, %bf_mod_go ]
  %fi_lo = icmp slt i64 %fi, -2147483648
  %fi_hi = icmp sgt i64 %fi, 2147483647
  %fi_ov = or i1 %fi_lo, %fi_hi
  br i1 %fi_ov, label %bf_fail, label %bf_ret_i_ok
bf_ret_i_ok:
  %fiv = call ptr @val_make_int(ptr %ar, i64 %fi)
  store i32 1, ptr %out_cgv, align 4
  %fi4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fiv, ptr %fi4, align 8
  ret void
bf_dd:
  %fdd = call ptr @val_make_interval(ptr %ar, i64 %la, i64 %ra)
  store i32 1, ptr %out_cgv, align 4
  %fdd4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fdd, ptr %fdd4, align 8
  ret void

b_dyn_ops:
  ; Special ops: DOTDOT(17), IN(18), NOTIN(19), SUBSETEQ(20), CUP(21), CAP(22), SETMINUS(23)
  %is_dd = icmp eq i32 %op, 17
  br i1 %is_dd, label %bd_dd, label %bd_chk_in

bd_dd:
  %dl = call i64 @ac_val_to_i64(ptr %cg, ptr %lhs, ptr null)
  %dr = call i64 @ac_val_to_i64(ptr %cg, ptr %rhs, ptr null)
  store i32 4, ptr %out_cgv, align 4
  %dd2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %dl, ptr %dd2, align 8
  %dd3 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 3
  store i64 %dr, ptr %dd3, align 8
  ret void

bd_chk_in:
  %is_in = icmp eq i32 %op, 18
  %is_ni = icmp eq i32 %op, 19
  %is_inni = or i1 %is_in, %is_ni
  br i1 %is_inni, label %bd_in, label %bd_chk_setops

bd_in:
  ; RHS may be CG_INTERVAL (4), CG_I64 TY_BITSET (2), or CG_CONST set/interval (1)
  %rhs_iv = icmp eq i32 %rhs_k, 4
  br i1 %rhs_iv, label %bd_in_iv, label %bd_in_mask

bd_in_iv:
  %in_x = call i64 @ac_val_to_i64(ptr %cg, ptr %lhs, ptr null)
  %in_lo_p = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 2
  %in_hi_p = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 3
  %in_lo = load i64, ptr %in_lo_p, align 8
  %in_hi = load i64, ptr %in_hi_p, align 8
  %c_lo = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sge, i64 %in_x, i64 %in_lo)
  %c_hi = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sle, i64 %in_x, i64 %in_hi)
  %in_r0 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %c_lo, i64 %c_hi)
  br label %bd_in_finish

bd_in_mask:
  %rhs_ty_p = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %rhs_ty_raw = load ptr, ptr %rhs_ty_p, align 8
  %rhs_is_bs = icmp eq i32 %rhs_k, 2
  %has_rty = and i1 %rhs_is_bs, true
  br i1 %rhs_is_bs, label %bd_in_bs, label %bd_in_cset

bd_in_bs:
  %bs_m = call i64 @ac_val_to_i64(ptr %cg, ptr %rhs, ptr null)
  %has_bty = icmp ne ptr %rhs_ty_raw, null
  br i1 %has_bty, label %bd_in_bs_chk, label %bd_in_bs_raw
bd_in_bs_chk:
  %bs_tk = load i32, ptr %rhs_ty_raw, align 4
  %bs_is_bs = icmp eq i32 %bs_tk, 4
  br i1 %bs_is_bs, label %bd_in_bs_ty, label %bd_in_bs_raw
bd_in_bs_ty:
  %b_idx1 = call i64 @ac_emit_slot_idx(ptr %cg, ptr %rhs_ty_raw, ptr %lhs)
  br label %bd_in_bs_sh
bd_in_bs_raw:
  %b_idx2 = call i64 @ac_val_to_i64(ptr %cg, ptr %lhs, ptr null)
  br label %bd_in_bs_sh
bd_in_bs_sh:
  %b_idx = phi i64 [ %b_idx1, %bd_in_bs_ty ], [ %b_idx2, %bd_in_bs_raw ]
  %b_sh = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_lshr, i64 %bs_m, i64 %b_idx)
  %in_r1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %b_sh, i64 1)
  br label %bd_in_finish

bd_in_cset:
  ; RHS is CG_CONST set/interval: compare lhs against elements (or interval bounds)
  %rhs_is_c1 = icmp eq i32 %rhs_k, 1
  %cs_v = load ptr, ptr %rhs_ty_p, align 8
  %cs_nn = icmp ne ptr %cs_v, null
  %cs_ok = and i1 %rhs_is_c1, %cs_nn
  br i1 %cs_ok, label %bd_in_cset_ok, label %bd_in_fail

bd_in_fail:
  call void @ac_fail(ptr %cg)
  store i32 0, ptr %out_cgv, align 4
  ret void

bd_in_cset_ok:
  %cs_t = load i32, ptr %cs_v, align 4
  %cs_is_iv = icmp eq i32 %cs_t, 8
  br i1 %cs_is_iv, label %bd_in_civ, label %bd_in_carr

bd_in_civ:
  %civ_flp = getelementptr inbounds %Val, ptr %cs_v, i32 0, i32 1
  %civ_fl = load i32, ptr %civ_flp, align 4
  %civ_inf_b = and i32 %civ_fl, 8
  %civ_is_inf = icmp ne i32 %civ_inf_b, 0
  br i1 %civ_is_inf, label %bd_in_civ_chk_int, label %bd_in_civ_go

bd_in_civ_chk_int:
  %civ_lc = icmp eq i32 %lhs_k, 1
  br i1 %civ_lc, label %bd_in_civ_lct, label %bd_in_civ_reg

bd_in_civ_lct:
  %civ_lvp = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %civ_lv = load ptr, ptr %civ_lvp, align 8
  %civ_lt = load i32, ptr %civ_lv, align 4
  %civ_li = icmp eq i32 %civ_lt, 1
  br i1 %civ_li, label %bd_in_civ_go, label %bd_in_fail

bd_in_civ_reg:
  %civ_lr = icmp eq i32 %lhs_k, 2
  br i1 %civ_lr, label %bd_in_civ_rty, label %bd_in_fail

bd_in_civ_rty:
  %civ_ht_n = icmp eq ptr %lhs_ty, null
  br i1 %civ_ht_n, label %bd_in_civ_go, label %bd_in_civ_rtyk

bd_in_civ_rtyk:
  %civ_tyk = load i32, ptr %lhs_ty, align 4
  %civ_tyi = icmp eq i32 %civ_tyk, 1
  br i1 %civ_tyi, label %bd_in_civ_go, label %bd_in_fail

bd_in_civ_go:
  %civ_lo_p = getelementptr inbounds %Val, ptr %cs_v, i32 0, i32 3
  %civ_hi_p = getelementptr inbounds %Val, ptr %cs_v, i32 0, i32 4
  %civ_lo = load i64, ptr %civ_lo_p, align 8
  %civ_hi = load i64, ptr %civ_hi_p, align 8
  %civ_x = call i64 @ac_val_to_i64(ptr %cg, ptr %lhs, ptr null)
  %r_clo = call i64 @ac_emit_const_i64(ptr %cg, i64 %civ_lo)
  %r_chi = call i64 @ac_emit_const_i64(ptr %cg, i64 %civ_hi)
  %cc_lo = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sge, i64 %civ_x, i64 %r_clo)
  %cc_hi = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sle, i64 %civ_x, i64 %r_chi)
  %in_r2 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %cc_lo, i64 %cc_hi)
  br label %bd_in_finish

bd_in_carr:
  %ca_lp = alloca i64, align 8
  %ca_arr = call ptr @val_set_to_array(ptr %ar, ptr %cs_v, ptr %ca_lp)
  %ca_len = load i64, ptr %ca_lp, align 8
  %ca_bad_len = icmp slt i64 %ca_len, 0
  br i1 %ca_bad_len, label %bd_in_fail, label %bd_in_carr_ok

bd_in_carr_ok:
  %ca_x = call i64 @ac_val_to_i64(ptr %cg, ptr %lhs, ptr null)
  %ca_acc0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  br label %ca_loop

ca_loop:
  %cai = phi i64 [ 0, %bd_in_carr_ok ], [ %cai1, %ca_body_ok ]
  %ca_acc = phi i64 [ %ca_acc0, %bd_in_carr_ok ], [ %ca_or, %ca_body_ok ]
  %cad = icmp sge i64 %cai, %ca_len
  br i1 %cad, label %bd_in_finish, label %ca_body

ca_body:
  %caep = getelementptr inbounds ptr, ptr %ca_arr, i64 %cai
  %cae = load ptr, ptr %caep, align 8
  %cae_t = load i32, ptr %cae, align 4
  %cae_sc = icmp sle i32 %cae_t, 3
  br i1 %cae_sc, label %ca_body_cmp, label %bd_in_fail

ca_body_cmp:
  %ca_lisc = icmp eq i32 %lhs_k, 1
  br i1 %ca_lisc, label %ca_chk_const, label %ca_chk_ty

ca_chk_const:
  %ca_lvp = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %ca_lv = load ptr, ptr %ca_lvp, align 8
  call void @val_clear_cmp_err()
  call i32 @val_cmp(ptr %ca_lv, ptr %cae)
  %ca_cerr = call i32 @val_take_cmp_err()
  %ca_cbad = icmp ne i32 %ca_cerr, 0
  br i1 %ca_cbad, label %bd_in_fail, label %ca_body_ok

ca_chk_ty:
  %ca_hty = icmp ne ptr %lhs_ty, null
  br i1 %ca_hty, label %ca_chk_tyk, label %bd_in_fail

ca_chk_tyk:
  %ca_tyk = load i32, ptr %lhs_ty, align 4
  %ca_tk1 = icmp eq i32 %ca_tyk, 1
  %ca_et1 = icmp eq i32 %cae_t, 1
  %ca_m1 = and i1 %ca_tk1, %ca_et1
  %ca_tk2 = icmp eq i32 %ca_tyk, 2
  %ca_et0 = icmp eq i32 %cae_t, 0
  %ca_m2 = and i1 %ca_tk2, %ca_et0
  %ca_tk3 = icmp eq i32 %ca_tyk, 3
  %ca_et2 = icmp eq i32 %cae_t, 2
  %ca_et3 = icmp eq i32 %cae_t, 3
  %ca_et23 = or i1 %ca_et2, %ca_et3
  %ca_m3 = and i1 %ca_tk3, %ca_et23
  %ca_m12 = or i1 %ca_m1, %ca_m2
  %ca_mok = or i1 %ca_m12, %ca_m3
  br i1 %ca_mok, label %ca_body_ok, label %bd_in_fail

ca_body_ok:
  %ca_tmp = alloca %CgVal, align 8
  store i32 1, ptr %ca_tmp, align 4
  %cat4 = getelementptr inbounds %CgVal, ptr %ca_tmp, i32 0, i32 4
  store ptr %cae, ptr %cat4, align 8
  %ca_er = call i64 @ac_val_to_i64(ptr %cg, ptr %ca_tmp, ptr null)
  %ca_eq = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %ca_x, i64 %ca_er)
  %ca_or = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %ca_acc, i64 %ca_eq)
  %cai1 = add i64 %cai, 1
  br label %ca_loop

bd_in_finish:
  %in_raw = phi i64 [ %in_r0, %bd_in_iv ], [ %in_r1, %bd_in_bs_sh ], [ %in_r2, %bd_in_civ_go ], [ %ca_acc, %ca_loop ]
  br i1 %is_ni, label %bd_in_neg, label %bd_in_store
bd_in_neg:
  %in_neg = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_xor, i64 %in_raw, i64 1)
  br label %bd_in_store
bd_in_store:
  %in_fin = phi i64 [ %in_raw, %bd_in_finish ], [ %in_neg, %bd_in_neg ]
  store i32 2, ptr %out_cgv, align 4
  %in_o2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %in_fin, ptr %in_o2, align 8
  ret void

bd_chk_setops:
  %is_setop = icmp sge i32 %op, 20
  br i1 %is_setop, label %bd_setop, label %bd_arith_cmp

bd_setop:
  ; Reject infinite VAL_INTERVAL on either side; evaluate constant set ops via @val_set_*
  br i1 %l_is_c, label %bd_so_chk_linf, label %bd_so_chk_rinf
bd_so_chk_linf:
  %so_lvp = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %so_lv = load ptr, ptr %so_lvp, align 8
  %so_lt = load i32, ptr %so_lv, align 4
  %so_lflp = getelementptr inbounds %Val, ptr %so_lv, i32 0, i32 1
  %so_lfl = load i32, ptr %so_lflp, align 4
  %so_l8 = icmp eq i32 %so_lt, 8
  %so_li = and i32 %so_lfl, 8
  %so_li_nz = icmp ne i32 %so_li, 0
  %so_linf = and i1 %so_l8, %so_li_nz
  br i1 %so_linf, label %fail_e, label %bd_so_chk_rinf
bd_so_chk_rinf:
  br i1 %r_is_c, label %bd_so_chk_rinf2, label %bd_so_dyn
bd_so_chk_rinf2:
  %so_rvp = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %so_rv = load ptr, ptr %so_rvp, align 8
  %so_rt = load i32, ptr %so_rv, align 4
  %so_rflp = getelementptr inbounds %Val, ptr %so_rv, i32 0, i32 1
  %so_rfl = load i32, ptr %so_rflp, align 4
  %so_r8 = icmp eq i32 %so_rt, 8
  %so_ri = and i32 %so_rfl, 8
  %so_ri_nz = icmp ne i32 %so_ri, 0
  %so_rinf = and i1 %so_r8, %so_ri_nz
  br i1 %so_rinf, label %fail_e, label %bd_so_chk_bothc
bd_so_chk_bothc:
  br i1 %both_c, label %bd_so_const, label %bd_so_dyn
bd_so_const:
  %so_clvp = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %so_crvp = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %so_clv = load ptr, ptr %so_clvp, align 8
  %so_crv = load ptr, ptr %so_crvp, align 8
  call void @val_clear_cmp_err()
  switch i32 %op, label %fail_e [
    i32 20, label %so_c_sub
    i32 21, label %so_c_cup
    i32 22, label %so_c_cap
    i32 23, label %so_c_diff
  ]
so_c_sub:
  %so_sub_r = call i32 @val_set_subseteq(ptr %so_clv, ptr %so_crv)
  %so_sub_err = call i32 @val_take_cmp_err()
  %so_sub_bad = icmp ne i32 %so_sub_err, 0
  %so_sub_neg = icmp slt i32 %so_sub_r, 0
  %so_sub_fail = or i1 %so_sub_bad, %so_sub_neg
  br i1 %so_sub_fail, label %fail_e, label %so_c_sub_ok
so_c_sub_ok:
  %so_sub_b = icmp ne i32 %so_sub_r, 0
  %so_sub64 = zext i1 %so_sub_b to i64
  %so_subv = call ptr @val_make_bool(ptr %ar, i64 %so_sub64)
  store i32 1, ptr %out_cgv, align 4
  %so_sub4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %so_subv, ptr %so_sub4, align 8
  ret void
so_c_cup:
  %so_v_cup = call ptr @val_set_union(ptr %ar, ptr %so_clv, ptr %so_crv)
  br label %so_c_set_ret
so_c_cap:
  %so_v_cap = call ptr @val_set_intersect(ptr %ar, ptr %so_clv, ptr %so_crv)
  br label %so_c_set_ret
so_c_diff:
  %so_v_diff = call ptr @val_set_diff(ptr %ar, ptr %so_clv, ptr %so_crv)
  br label %so_c_set_ret
so_c_set_ret:
  %so_cv = phi ptr [ %so_v_cup, %so_c_cup ], [ %so_v_cap, %so_c_cap ], [ %so_v_diff, %so_c_diff ]
  %so_cerr = call i32 @val_take_cmp_err()
  %so_ce_b = icmp ne i32 %so_cerr, 0
  %so_cn_b = icmp eq ptr %so_cv, null
  %so_cbad = or i1 %so_ce_b, %so_cn_b
  br i1 %so_cbad, label %fail_e, label %so_c_set_ok
so_c_set_ok:
  store i32 1, ptr %out_cgv, align 4
  %so_cs4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %so_cv, ptr %so_cs4, align 8
  ret void
bd_so_dyn:
  %s_ht = select i1 %pass_ht, ptr %lhs_ty, ptr %hint_ty
  %sm_l = call i64 @ac_to_bitmask(ptr %cg, ptr %lhs, ptr %s_ht)
  %sm_r = call i64 @ac_to_bitmask(ptr %cg, ptr %rhs, ptr %s_ht)
  switch i32 %op, label %fail_e [
    i32 20, label %so_subeq
    i32 21, label %so_cup
    i32 22, label %so_cap
    i32 23, label %so_diff
  ]
so_cup:
  %sc_r = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %sm_l, i64 %sm_r)
  br label %so_ret
so_cap:
  %sa_r = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %sm_l, i64 %sm_r)
  br label %so_ret
so_diff:
  %sd_n = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_xor, i64 %sm_r, i64 -1)
  %sd_r = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %sm_l, i64 %sd_n)
  br label %so_ret
so_subeq:
  %ss_n = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_xor, i64 %sm_r, i64 -1)
  %ss_a = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %sm_l, i64 %ss_n)
  %ss_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %ss_r = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %ss_a, i64 %ss_z)
  store i32 2, ptr %out_cgv, align 4
  %ss2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %ss_r, ptr %ss2, align 8
  ret void
so_ret:
  %so_v = phi i64 [ %sc_r, %so_cup ], [ %sa_r, %so_cap ], [ %sd_r, %so_diff ]
  store i32 2, ptr %out_cgv, align 4
  %so2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %so_v, ptr %so2, align 8
  %so4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %s_ht, ptr %so4, align 8
  ret void

bd_arith_cmp:
  %ac_is_eq = icmp eq i32 %op, 5
  %ac_is_ne = icmp eq i32 %op, 6
  %ac_is_eqne = or i1 %ac_is_eq, %ac_is_ne
  br i1 %ac_is_eqne, label %bd_chk_eq_compat, label %bd_arith_go
bd_chk_eq_compat:
  br i1 %l_is_c, label %bd_chk_linf, label %bd_chk_rinf
bd_chk_linf:
  %eq_lvp = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %eq_lv = load ptr, ptr %eq_lvp, align 8
  %eq_lt = load i32, ptr %eq_lv, align 4
  %eq_lflp = getelementptr inbounds %Val, ptr %eq_lv, i32 0, i32 1
  %eq_lfl = load i32, ptr %eq_lflp, align 4
  %eq_li8 = icmp eq i32 %eq_lt, 8
  %eq_lif = and i32 %eq_lfl, 8
  %eq_lif_nz = icmp ne i32 %eq_lif, 0
  %eq_linf = and i1 %eq_li8, %eq_lif_nz
  br i1 %eq_linf, label %fail_e, label %bd_chk_rinf
bd_chk_rinf:
  br i1 %r_is_c, label %bd_chk_rinf2, label %bd_chk_set_mix
bd_chk_rinf2:
  %eq_rvp = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %eq_rv = load ptr, ptr %eq_rvp, align 8
  %eq_rt = load i32, ptr %eq_rv, align 4
  %eq_rflp = getelementptr inbounds %Val, ptr %eq_rv, i32 0, i32 1
  %eq_rfl = load i32, ptr %eq_rflp, align 4
  %eq_ri8 = icmp eq i32 %eq_rt, 8
  %eq_rif = and i32 %eq_rfl, 8
  %eq_rif_nz = icmp ne i32 %eq_rif, 0
  %eq_rinf = and i1 %eq_ri8, %eq_rif_nz
  br i1 %eq_rinf, label %fail_e, label %bd_chk_set_mix
bd_chk_set_mix:
  %eq_lset_iv = icmp eq i32 %lhs_k, 4
  %eq_lset_bs = icmp ne ptr %lhs_ty, null
  %eq_l_r = icmp eq i32 %lhs_k, 2
  %eq_l_chk = and i1 %eq_l_r, %eq_lset_bs
  br i1 %eq_l_chk, label %bd_eq_lty, label %bd_eq_lc
bd_eq_lty:
  %eq_ltyk = load i32, ptr %lhs_ty, align 4
  %eq_lbs = icmp eq i32 %eq_ltyk, 4
  br label %bd_eq_lset_d
bd_eq_lc:
  br i1 %l_is_c, label %bd_eq_lc2, label %bd_eq_lset_d
bd_eq_lc2:
  %eq_clvp = getelementptr inbounds %CgVal, ptr %lhs, i32 0, i32 4
  %eq_clv = load ptr, ptr %eq_clvp, align 8
  %eq_clt = load i32, ptr %eq_clv, align 4
  %eq_cl4 = icmp eq i32 %eq_clt, 4
  %eq_cl8 = icmp eq i32 %eq_clt, 8
  %eq_cl48 = or i1 %eq_cl4, %eq_cl8
  br label %bd_eq_lset_d
bd_eq_lset_d:
  %eq_l_is_set = phi i1 [ %eq_lbs, %bd_eq_lty ], [ %eq_cl48, %bd_eq_lc2 ], [ %eq_lset_iv, %bd_eq_lc ]
  %eq_rset_iv = icmp eq i32 %rhs_k, 4
  %eq_r_r = icmp eq i32 %rhs_k, 2
  %eq_r_ty_p = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %eq_r_ty = load ptr, ptr %eq_r_ty_p, align 8
  %eq_rset_bs = icmp ne ptr %eq_r_ty, null
  %eq_r_chk = and i1 %eq_r_r, %eq_rset_bs
  br i1 %eq_r_chk, label %bd_eq_rty, label %bd_eq_rc
bd_eq_rty:
  %eq_rtyk = load i32, ptr %eq_r_ty, align 4
  %eq_rbs = icmp eq i32 %eq_rtyk, 4
  br label %bd_eq_rset_d
bd_eq_rc:
  br i1 %r_is_c, label %bd_eq_rc2, label %bd_eq_rset_d
bd_eq_rc2:
  %eq_crvp = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %eq_crv = load ptr, ptr %eq_crvp, align 8
  %eq_crt = load i32, ptr %eq_crv, align 4
  %eq_cr4 = icmp eq i32 %eq_crt, 4
  %eq_cr8 = icmp eq i32 %eq_crt, 8
  %eq_cr48 = or i1 %eq_cr4, %eq_cr8
  br label %bd_eq_rset_d
bd_eq_rset_d:
  %eq_r_is_set = phi i1 [ %eq_rbs, %bd_eq_rty ], [ %eq_cr48, %bd_eq_rc2 ], [ %eq_rset_iv, %bd_eq_rc ]
  %eq_set_mismatch = xor i1 %eq_l_is_set, %eq_r_is_set
  br i1 %eq_set_mismatch, label %fail_e, label %bd_arith_go
bd_arith_go:
  %al = call i64 @ac_val_to_i64(ptr %cg, ptr %lhs, ptr %rhs_ht)
  %ar_v = call i64 @ac_val_to_i64(ptr %cg, ptr %rhs, ptr %rhs_ht)
  switch i32 %op, label %fail_e [
    i32 4,  label %ac_eq
    i32 5,  label %ac_eq
    i32 6,  label %ac_ne
    i32 7,  label %ac_lt
    i32 8,  label %ac_le
    i32 9,  label %ac_gt
    i32 10, label %ac_ge
    i32 11, label %ac_add
    i32 12, label %ac_sub
    i32 13, label %ac_mul
    i32 14, label %ac_div
    i32 15, label %ac_mod
  ]
ac_eq:
  %r_eq = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_ne:
  %r_ne = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_ne, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_lt:
  %r_lt = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_slt, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_le:
  %r_le = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sle, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_gt:
  %r_gt = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sgt, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_ge:
  %r_ge = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sge, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_add:
  %r_add = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %al, i64 %ar_v)
  call void @ac_emit_chk_i32(ptr %cg, i64 %r_add)
  br label %ac_ret
ac_sub:
  %r_sub = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %al, i64 %ar_v)
  call void @ac_emit_chk_i32(ptr %cg, i64 %r_sub)
  br label %ac_ret
ac_mul:
  %r_mul = call i64 @ac_emit_smul_chk(ptr %cg, i64 %al, i64 %ar_v)
  br label %ac_ret
ac_div:
  %rk_div = load i32, ptr %rhs, align 4
  %rc_div = icmp eq i32 %rk_div, 1
  br i1 %rc_div, label %ac_div_chk, label %ac_div_emit
ac_div_chk:
  %rvp_div = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %rv_div = load ptr, ptr %rvp_div, align 8
  %rap_div = getelementptr inbounds %Val, ptr %rv_div, i32 0, i32 3
  %ra_div = load i64, ptr %rap_div, align 8
  %rz_div = icmp eq i64 %ra_div, 0
  br i1 %rz_div, label %ac_div_fail, label %ac_div_emit
ac_div_fail:
  call void @ac_fail(ptr %cg)
  ret void
ac_div_emit:
  %dz_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %dz_chk = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %ar_v, i64 %dz_0)
  %dmin_c = call i64 @ac_emit_const_i64(ptr %cg, i64 -2147483648)
  %dm1_c = call i64 @ac_emit_const_i64(ptr %cg, i64 -1)
  %d_is_min = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %al, i64 %dmin_c)
  %d_is_m1 = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %ar_v, i64 %dm1_c)
  %d_ov_m = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %d_is_min, i64 %d_is_m1)
  %d_bad = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %dz_chk, i64 %d_ov_m)
  call void @ac_emit_trap_if_ne0(ptr %cg, i64 %d_bad)
  %dq_raw = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sdiv, i64 %al, i64 %ar_v)
  %dr_raw = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_srem, i64 %al, i64 %ar_v)
  %dr_nz = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_ne, i64 %dr_raw, i64 %dz_0)
  %dr_neg = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_slt, i64 %dr_raw, i64 %dz_0)
  %db_neg = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_slt, i64 %ar_v, i64 %dz_0)
  %d_diff = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %dr_neg, i64 %db_neg)
  %d_adj = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_and, i64 %dr_nz, i64 %d_diff)
  %r_div = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %dq_raw, i64 %d_adj)
  call void @ac_emit_chk_i32(ptr %cg, i64 %r_div)
  br label %ac_ret
ac_mod:
  %rk_mod = load i32, ptr %rhs, align 4
  %rc_mod = icmp eq i32 %rk_mod, 1
  br i1 %rc_mod, label %ac_mod_chk, label %ac_mod_emit
ac_mod_chk:
  %rvp_mod = getelementptr inbounds %CgVal, ptr %rhs, i32 0, i32 4
  %rv_mod = load ptr, ptr %rvp_mod, align 8
  %rap_mod = getelementptr inbounds %Val, ptr %rv_mod, i32 0, i32 3
  %ra_mod = load i64, ptr %rap_mod, align 8
  %rle0_mod = icmp sle i64 %ra_mod, 0
  br i1 %rle0_mod, label %ac_div_fail, label %ac_mod_emit
ac_mod_emit:
  %mz_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %m_bad = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_sle, i64 %ar_v, i64 %mz_0)
  call void @ac_emit_trap_if_ne0(ptr %cg, i64 %m_bad)
  %mr_raw = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_srem, i64 %al, i64 %ar_v)
  %mr_neg = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_slt, i64 %mr_raw, i64 %mz_0)
  %mr_plus = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %mr_raw, i64 %ar_v)
  %r_mod = call i64 @ac_emit_select_ne0(ptr %cg, i64 %mr_neg, i64 %mr_plus, i64 %mr_raw)
  br label %ac_ret
ac_ret:
  %r_fin = phi i64 [ %r_eq, %ac_eq ], [ %r_ne, %ac_ne ], [ %r_lt, %ac_lt ], [ %r_le, %ac_le ],
                   [ %r_gt, %ac_gt ], [ %r_ge, %ac_ge ], [ %r_add, %ac_add ], [ %r_sub, %ac_sub ],
                   [ %r_mul, %ac_mul ], [ %r_div, %ac_div_emit ], [ %r_mod, %ac_mod_emit ]
  store i32 2, ptr %out_cgv, align 4
  %ac2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %r_fin, ptr %ac2, align 8
  ret void

; --- AND_LIST (12) / OR_LIST (13) ---
e_and_list:
  br label %ao_list
e_or_list:
  br label %ao_list
ao_list:
  %is_al = icmp eq i32 %k, 12
  %ao_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ao_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ao_it = load ptr, ptr %ao_it_p, align 8
  %ao_cn = load i64, ptr %ao_cn_p, align 8
  %ao_res = call i64 @ac_emit_alloca_i64(ptr %cg)
  %ao_init_v = select i1 %is_al, i64 0, i64 1
  %ao_init_r = call i64 @ac_emit_const_i64(ptr %cg, i64 %ao_init_v)
  call void @ac_emit_store_i64(ptr %cg, i64 %ao_res, i64 %ao_init_r)
  %ao_lend = call i64 @ac_new_lbl(ptr %cg)
  %ao_tmp = alloca %CgVal, align 8
  br label %ao_loop

ao_loop:
  %aoi = phi i64 [ 0, %ao_list ], [ %aoi1, %ao_next ]
  %aod = icmp sge i64 %aoi, %ao_cn
  br i1 %aod, label %ao_all_passed, label %ao_body

ao_body:
  %aop = getelementptr inbounds ptr, ptr %ao_it, i64 %aoi
  %aon = load ptr, ptr %aop, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %aon, ptr null, ptr %ao_tmp)
  %aok = load i32, ptr %ao_tmp, align 4
  %ao_is_c = icmp eq i32 %aok, 1
  br i1 %ao_is_c, label %ao_const, label %ao_dyn

ao_const:
  %aoc_vp = getelementptr inbounds %CgVal, ptr %ao_tmp, i32 0, i32 4
  %aoc_v = load ptr, ptr %aoc_vp, align 8
  %aoc_ap = getelementptr inbounds %Val, ptr %aoc_v, i32 0, i32 3
  %aoc_a = load i64, ptr %aoc_ap, align 8
  %aoc_t = icmp ne i64 %aoc_a, 0
  ; AND: false -> short-circuit to ao_lend! true -> continue without branching!
  ; OR:  true  -> short-circuit to ao_lend! false -> continue without branching!
  %short_hit = xor i1 %is_al, %aoc_t
  br i1 %short_hit, label %ao_const_short, label %ao_next

ao_const_short:
  call void @ac_emit_br(ptr %cg, i64 %ao_lend)
  br label %ao_finish

ao_dyn:
  %ao_r = call i64 @ac_val_to_i64(ptr %cg, ptr %ao_tmp, ptr null)
  %ao_lnxt = call i64 @ac_new_lbl(ptr %cg)
  %ao_tl = select i1 %is_al, i64 %ao_lnxt, i64 %ao_lend
  %ao_fl = select i1 %is_al, i64 %ao_lend, i64 %ao_lnxt
  call void @ac_emit_cbr(ptr %cg, i64 %ao_r, i64 %ao_tl, i64 %ao_fl)
  call void @ac_lbl_def(ptr %cg, i64 %ao_lnxt)
  br label %ao_next

ao_next:
  %aoi1 = add i64 %aoi, 1
  br label %ao_loop

ao_all_passed:
  %ao_pass_v = select i1 %is_al, i64 1, i64 0
  %ao_pass_r = call i64 @ac_emit_const_i64(ptr %cg, i64 %ao_pass_v)
  call void @ac_emit_store_i64(ptr %cg, i64 %ao_res, i64 %ao_pass_r)
  call void @ac_emit_br(ptr %cg, i64 %ao_lend)
  br label %ao_finish

ao_finish:
  call void @ac_lbl_def(ptr %cg, i64 %ao_lend)
  %ao_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %ao_res)
  store i32 2, ptr %out_cgv, align 4
  %aoo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %ao_out, ptr %aoo2, align 8
  ret void

; --- IF / THEN / ELSE (14) ---
e_if:
  %if_c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %if_c1_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %if_c2_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %if_c0 = load ptr, ptr %if_c0_p, align 8
  %if_c1 = load ptr, ptr %if_c1_p, align 8
  %if_c2 = load ptr, ptr %if_c2_p, align 8
  %if_cond = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_c0, ptr null, ptr %if_cond)
  %if_ck = load i32, ptr %if_cond, align 4
  %if_is_c = icmp eq i32 %if_ck, 1
  br i1 %if_is_c, label %if_const, label %if_dyn

if_const:
  %ifc_vp = getelementptr inbounds %CgVal, ptr %if_cond, i32 0, i32 4
  %ifc_v = load ptr, ptr %ifc_vp, align 8
  %ifc_ap = getelementptr inbounds %Val, ptr %ifc_v, i32 0, i32 3
  %ifc_a = load i64, ptr %ifc_ap, align 8
  %ifc_t = icmp ne i64 %ifc_a, 0
  %if_br = select i1 %ifc_t, ptr %if_c1, ptr %if_c2
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_br, ptr %hint_ty, ptr %out_cgv)
  ret void

if_dyn:
  %if_cr = call i64 @ac_val_to_i64(ptr %cg, ptr %if_cond, ptr null)
  %l_th = call i64 @ac_new_lbl(ptr %cg)
  %l_el = call i64 @ac_new_lbl(ptr %cg)
  %l_mg = call i64 @ac_new_lbl(ptr %cg)
  ; Allocate result slot (compound if hint_ty is compound, else i64)
  %has_ht_if = icmp ne ptr %hint_ty, null
  br i1 %has_ht_if, label %if_chk_cmpd, label %if_scalar

if_chk_cmpd:
  %ht_k = load i32, ptr %hint_ty, align 4
  %ht_cmpd = icmp sgt i32 %ht_k, 4
  br i1 %ht_cmpd, label %if_cmpd, label %if_scalar

if_cmpd:
  %ht_sb_p = getelementptr inbounds %AotType, ptr %hint_ty, i32 0, i32 2
  %ht_sb = load i64, ptr %ht_sb_p, align 8
  %if_buf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %ht_sb)
  call void @ac_emit_cbr(ptr %cg, i64 %if_cr, i64 %l_th, i64 %l_el)
  call void @ac_lbl_def(ptr %cg, i64 %l_th)
  %th_vc = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_c1, ptr %hint_ty, ptr %th_vc)
  call void @ac_emit_store_val(ptr %cg, ptr %hint_ty, i64 %if_buf, ptr %th_vc)
  call void @ac_emit_br(ptr %cg, i64 %l_mg)
  call void @ac_lbl_def(ptr %cg, i64 %l_el)
  %el_vc = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_c2, ptr %hint_ty, ptr %el_vc)
  call void @ac_emit_store_val(ptr %cg, ptr %hint_ty, i64 %if_buf, ptr %el_vc)
  call void @ac_emit_br(ptr %cg, i64 %l_mg)
  call void @ac_lbl_def(ptr %cg, i64 %l_mg)
  store i32 3, ptr %out_cgv, align 4
  %ifc2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %if_buf, ptr %ifc2, align 8
  %ifc4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %ifc4, align 8
  ret void

if_scalar:
  %if_sl = call i64 @ac_emit_alloca_i64(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %if_cr, i64 %l_th, i64 %l_el)
  call void @ac_lbl_def(ptr %cg, i64 %l_th)
  %th_vs = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_c1, ptr %hint_ty, ptr %th_vs)
  %th_r = call i64 @ac_val_to_i64(ptr %cg, ptr %th_vs, ptr %hint_ty)
  call void @ac_emit_store_i64(ptr %cg, i64 %if_sl, i64 %th_r)
  call void @ac_emit_br(ptr %cg, i64 %l_mg)
  call void @ac_lbl_def(ptr %cg, i64 %l_el)
  %el_vs = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_c2, ptr %hint_ty, ptr %el_vs)
  %el_r = call i64 @ac_val_to_i64(ptr %cg, ptr %el_vs, ptr %hint_ty)
  call void @ac_emit_store_i64(ptr %cg, i64 %if_sl, i64 %el_r)
  call void @ac_emit_br(ptr %cg, i64 %l_mg)
  call void @ac_lbl_def(ptr %cg, i64 %l_mg)
  %if_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %if_sl)
  store i32 2, ptr %out_cgv, align 4
  %ifs2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %if_out, ptr %ifs2, align 8
  %ifs4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %ifs4, align 8
  ret void

; --- CASE (15) ---
e_case:
  %cs_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cs_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cs_ot_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %cs_it = load ptr, ptr %cs_it_p, align 8
  %cs_cn = load i64, ptr %cs_cn_p, align 8
  %cs_ot = load ptr, ptr %cs_ot_p, align 8
  ; Allocate result slot (compound if hint_ty is compound, else i64)
  %cs_has_ht = icmp ne ptr %hint_ty, null
  br i1 %cs_has_ht, label %cs_chk_c, label %cs_sc_init
cs_chk_c:
  %cs_htk = load i32, ptr %hint_ty, align 4
  %cs_is_cmpd = icmp sgt i32 %cs_htk, 4
  br i1 %cs_is_cmpd, label %cs_cm_init, label %cs_sc_init
cs_cm_init:
  %cs_sb_p = getelementptr inbounds %AotType, ptr %hint_ty, i32 0, i32 2
  %cs_sb = load i64, ptr %cs_sb_p, align 8
  %cs_buf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %cs_sb)
  br label %cs_start
cs_sc_init:
  %cs_sl = call i64 @ac_emit_alloca_i64(ptr %cg)
  br label %cs_start
cs_start:
  %cs_cmpd = phi i1 [ true, %cs_cm_init ], [ false, %cs_sc_init ]
  %cs_dst = phi i64 [ %cs_buf, %cs_cm_init ], [ %cs_sl, %cs_sc_init ]
  %cs_lend = call i64 @ac_new_lbl(ptr %cg)
  %cs_gv = alloca %CgVal, align 8
  %cs_av = alloca %CgVal, align 8
  br label %cs_loop

cs_loop:
  %csi = phi i64 [ 0, %cs_start ], [ %csi1, %cs_next ]
  %csd = icmp sge i64 %csi, %cs_cn
  br i1 %csd, label %cs_other, label %cs_arm

cs_arm:
  %armp = getelementptr inbounds ptr, ptr %cs_it, i64 %csi
  %arm = load ptr, ptr %armp, align 8
  %ag_p = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 5
  %ae_p = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ag = load ptr, ptr %ag_p, align 8
  %ae = load ptr, ptr %ae_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ag, ptr null, ptr %cs_gv)
  %agr = call i64 @ac_val_to_i64(ptr %cg, ptr %cs_gv, ptr null)
  %l_hit = call i64 @ac_new_lbl(ptr %cg)
  %l_nxt = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %agr, i64 %l_hit, i64 %l_nxt)
  call void @ac_lbl_def(ptr %cg, i64 %l_hit)
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ae, ptr %hint_ty, ptr %cs_av)
  br i1 %cs_cmpd, label %cs_st_c, label %cs_st_s
cs_st_c:
  call void @ac_emit_store_val(ptr %cg, ptr %hint_ty, i64 %cs_dst, ptr %cs_av)
  br label %cs_arm_end
cs_st_s:
  %cs_sr = call i64 @ac_val_to_i64(ptr %cg, ptr %cs_av, ptr %hint_ty)
  call void @ac_emit_store_i64(ptr %cg, i64 %cs_dst, i64 %cs_sr)
  br label %cs_arm_end
cs_arm_end:
  call void @ac_emit_br(ptr %cg, i64 %cs_lend)
  call void @ac_lbl_def(ptr %cg, i64 %l_nxt)
  br label %cs_next
cs_next:
  %csi1 = add i64 %csi, 1
  br label %cs_loop

cs_other:
  %has_ot = icmp ne ptr %cs_ot, null
  br i1 %has_ot, label %cs_do_ot, label %cs_no_ot
cs_no_ot:
  %cs_ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %cs_ism, label %cs_mlir_fail, label %cs_trap_ot
cs_mlir_fail:
  call void @ac_fail(ptr %cg)
  br label %cs_br_end
cs_trap_ot:
  %cs_c1 = call i64 @ac_emit_const_i64(ptr %cg, i64 1)
  call void @ac_emit_trap_if_ne0(ptr %cg, i64 %cs_c1)
  br label %cs_br_end
cs_do_ot:
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %cs_ot, ptr %hint_ty, ptr %cs_av)
  br i1 %cs_cmpd, label %cs_ot_c, label %cs_ot_s
cs_ot_c:
  call void @ac_emit_store_val(ptr %cg, ptr %hint_ty, i64 %cs_dst, ptr %cs_av)
  br label %cs_br_end
cs_ot_s:
  %cs_or = call i64 @ac_val_to_i64(ptr %cg, ptr %cs_av, ptr %hint_ty)
  call void @ac_emit_store_i64(ptr %cg, i64 %cs_dst, i64 %cs_or)
  br label %cs_br_end
cs_br_end:
  call void @ac_emit_br(ptr %cg, i64 %cs_lend)
  call void @ac_lbl_def(ptr %cg, i64 %cs_lend)
  br i1 %cs_cmpd, label %cs_ret_c, label %cs_ret_s
cs_ret_c:
  store i32 3, ptr %out_cgv, align 4
  %crc2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %cs_dst, ptr %crc2, align 8
  %crc4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %crc4, align 8
  ret void
cs_ret_s:
  %cs_fin = call i64 @ac_emit_load_i64(ptr %cg, i64 %cs_dst)
  store i32 2, ptr %out_cgv, align 4
  %crs2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %cs_fin, ptr %crs2, align 8
  %crs4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %crs4, align 8
  ret void

; --- LET / IN (17) ---
e_let:
  %lt_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %lt_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lt_bd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lt_it = load ptr, ptr %lt_it_p, align 8
  %lt_cn = load i64, ptr %lt_cn_p, align 8
  %lt_bd = load ptr, ptr %lt_bd_p, align 8
  br label %lt_loop

lt_loop:
  %lti = phi i64 [ 0, %e_let ], [ %lti1, %lt_next ]
  %lt_sc = phi ptr [ %scope, %e_let ], [ %lnb, %lt_next ]
  %ltd = icmp sge i64 %lti, %lt_cn
  br i1 %ltd, label %lt_body, label %lt_def

lt_def:
  %ldp = getelementptr inbounds ptr, ptr %lt_it, i64 %lti
  %ldef = load ptr, ptr %ldp, align 8
  %lsym_p = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 1
  %lsym = load i32, ptr %lsym_p, align 4
  %lpc_p = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 9
  %lpc = load i64, ptr %lpc_p, align 8
  %lnb = call ptr @arena_alloc(ptr %ar, i64 40)
  store i32 %lsym, ptr %lnb, align 4
  %lnb2 = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 2
  store ptr %lt_sc, ptr %lnb2, align 8
  %is_l0 = icmp eq i64 %lpc, 0
  br i1 %is_l0, label %lt_val_def, label %lt_op_def

lt_val_def:
  %lval = call ptr @arena_alloc(ptr %ar, i64 40)
  %lrhs_p = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 5
  %lrhs = load ptr, ptr %lrhs_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %lt_sc, ptr %lrhs, ptr null, ptr %lval)
  %lnb1a = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 1
  store i32 0, ptr %lnb1a, align 4
  %lnb3a = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 3
  store ptr %lval, ptr %lnb3a, align 8
  br label %lt_next

lt_op_def:
  %lnb1b = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 1
  store i32 1, ptr %lnb1b, align 4
  %lnb3b = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 3
  store ptr %ldef, ptr %lnb3b, align 8
  br label %lt_next

lt_next:
  %lti1 = add i64 %lti, 1
  br label %lt_loop

lt_body:
  call void @ac_compile_expr(ptr %cg, ptr %lt_sc, ptr %lt_bd, ptr %hint_ty, ptr %out_cgv)
  ret void

; --- QUANT (20: \A / \E) ---
e_quant:
  %q_cnt_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %q_cnt = load i64, ptr %q_cnt_p, align 8
  %q_cnt1 = icmp eq i64 %q_cnt, 1
  br i1 %q_cnt1, label %e_quant2, label %fail_e
e_quant2:
  %q_bd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %q_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %q_bd = load ptr, ptr %q_bd_p, align 8
  %q_it = load ptr, ptr %q_it_p, align 8
  %q_itnn = icmp ne ptr %q_it, null
  br i1 %q_itnn, label %e_quant3, label %fail_e
e_quant3:
  %q_bnd = load ptr, ptr %q_it, align 8
  %q_bnn = icmp ne ptr %q_bnd, null
  br i1 %q_bnn, label %e_quant4, label %fail_e
e_quant4:
  %q_bfp = getelementptr inbounds %AstNode, ptr %q_bnd, i32 0, i32 3
  %q_bf = load i32, ptr %q_bfp, align 4
  %q_tb = and i32 %q_bf, 8
  %q_vcp = getelementptr inbounds %AstNode, ptr %q_bnd, i32 0, i32 9
  %q_vc = load i64, ptr %q_vcp, align 8
  %q_dom_p = getelementptr inbounds %AstNode, ptr %q_bnd, i32 0, i32 5
  %q_dom = load ptr, ptr %q_dom_p, align 8
  %q_ok1 = icmp eq i32 %q_tb, 0
  %q_ok2 = icmp sle i64 %q_vc, 1
  %q_ok3 = icmp ne ptr %q_dom, null
  %q_ok12 = and i1 %q_ok1, %q_ok2
  %q_ok = and i1 %q_ok12, %q_ok3
  br i1 %q_ok, label %e_quant5, label %fail_e
e_quant5:
  %q_sym_p = getelementptr inbounds %AstNode, ptr %q_bnd, i32 0, i32 1
  %q_sym = load i32, ptr %q_sym_p, align 4
  %q_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %q_dom, ptr null, ptr %q_set)
  %q_acc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %is_fa = icmp eq i32 %op, 1
  %q_iv = select i1 %is_fa, i64 1, i64 0
  %q_ir = call i64 @ac_emit_const_i64(ptr %cg, i64 %q_iv)
  call void @ac_emit_store_i64(ptr %cg, i64 %q_acc, i64 %q_ir)
  %q_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %q_ctx, align 8
  %qc1 = getelementptr inbounds %IterCtx, ptr %q_ctx, i32 0, i32 1
  store ptr %q_bd, ptr %qc1, align 8
  %qc2 = getelementptr inbounds %IterCtx, ptr %q_ctx, i32 0, i32 2
  store i32 %q_sym, ptr %qc2, align 4
  %qc3 = getelementptr inbounds %IterCtx, ptr %q_ctx, i32 0, i32 3
  %q_md = select i1 %is_fa, i32 1, i32 2
  store i32 %q_md, ptr %qc3, align 4
  %qc4 = getelementptr inbounds %IterCtx, ptr %q_ctx, i32 0, i32 4
  store i64 %q_acc, ptr %qc4, align 8
  call void @ac_iter_set(ptr %cg, ptr %q_set, ptr @ac_iter_expr_cb, ptr %q_ctx)
  %q_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %q_acc)
  store i32 2, ptr %out_cgv, align 4
  %qo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %q_out, ptr %qo2, align 8
  ret void

; --- CHOOSE (21) ---
e_choose:
  %ch_bnd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ch_prd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ch_bnd = load ptr, ptr %ch_bnd_p, align 8
  %ch_prd = load ptr, ptr %ch_prd_p, align 8
  %ch_sym_p = getelementptr inbounds %AstNode, ptr %ch_bnd, i32 0, i32 1
  %ch_sym = load i32, ptr %ch_sym_p, align 4
  %ch_dom_p = getelementptr inbounds %AstNode, ptr %ch_bnd, i32 0, i32 5
  %ch_dom = load ptr, ptr %ch_dom_p, align 8
  %ch_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ch_dom, ptr null, ptr %ch_set)
  ; Try compile-time constant fold if ch_set is CG_CONST (e.g. StripeOf(addr, d)!)
  %ch_sk = load i32, ptr %ch_set, align 4
  %ch_is_c = icmp eq i32 %ch_sk, 1
  br i1 %ch_is_c, label %ch_try_const, label %ch_dyn

ch_try_const:
  %ch_sv_p = getelementptr inbounds %CgVal, ptr %ch_set, i32 0, i32 4
  %ch_sv = load ptr, ptr %ch_sv_p, align 8
  %ch_cl_p = alloca i64, align 8
  %ch_arr = call ptr @val_set_to_array(ptr %ar, ptr %ch_sv, ptr %ch_cl_p)
  %ch_cl = load i64, ptr %ch_cl_p, align 8
  %ch_buf_p = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 0
  %ch_len_p = getelementptr inbounds %Buf, ptr %ch_buf_p, i32 0, i32 1
  %ch_saved_len = load i64, ptr %ch_len_p, align 8
  %ch_ev = alloca %CgVal, align 8
  %ch_bind = alloca %CgBind, align 8
  %ch_res = alloca %CgVal, align 8
  br label %chc_loop

chc_loop:
  %chci = phi i64 [ 0, %ch_try_const ], [ %chci1, %chc_next ]
  %chcd = icmp sge i64 %chci, %ch_cl
  br i1 %chcd, label %chc_abort, label %chc_body

chc_body:
  %chcep = getelementptr inbounds ptr, ptr %ch_arr, i64 %chci
  %chce = load ptr, ptr %chcep, align 8
  store i32 1, ptr %ch_ev, align 4
  %chce4 = getelementptr inbounds %CgVal, ptr %ch_ev, i32 0, i32 4
  store ptr %chce, ptr %chce4, align 8
  store i32 %ch_sym, ptr %ch_bind, align 4
  %chcb1 = getelementptr inbounds %CgBind, ptr %ch_bind, i32 0, i32 1
  store i32 0, ptr %chcb1, align 4
  %chcb2 = getelementptr inbounds %CgBind, ptr %ch_bind, i32 0, i32 2
  store ptr %scope, ptr %chcb2, align 8
  %chcb3 = getelementptr inbounds %CgBind, ptr %ch_bind, i32 0, i32 3
  store ptr %ch_ev, ptr %chcb3, align 8
  call void @ac_compile_expr(ptr %cg, ptr %ch_bind, ptr %ch_prd, ptr null, ptr %ch_res)
  %chcrk = load i32, ptr %ch_res, align 4
  %chcr_c = icmp eq i32 %chcrk, 1
  br i1 %chcr_c, label %chc_chk, label %chc_abort

chc_chk:
  %chcrv_p = getelementptr inbounds %CgVal, ptr %ch_res, i32 0, i32 4
  %chcrv = load ptr, ptr %chcrv_p, align 8
  %chcra_p = getelementptr inbounds %Val, ptr %chcrv, i32 0, i32 3
  %chcra = load i64, ptr %chcra_p, align 8
  %chc_hit = icmp ne i64 %chcra, 0
  br i1 %chc_hit, label %chc_found, label %chc_next

chc_found:
  store i64 %ch_saved_len, ptr %ch_len_p, align 8
  store i32 1, ptr %out_cgv, align 4
  %chfo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %chce, ptr %chfo4, align 8
  ret void

chc_next:
  %chci1 = add i64 %chci, 1
  br label %chc_loop

chc_abort:
  %ch_all_false = phi i1 [ true, %chc_loop ], [ false, %chc_body ]
  store i64 %ch_saved_len, ptr %ch_len_p, align 8
  %ch_ism = call i1 @ac_is_mlir(ptr %cg)
  %ch_mlir_fail = and i1 %ch_all_false, %ch_ism
  br i1 %ch_mlir_fail, label %fail_e, label %ch_dyn

ch_dyn:
  %ch_dyn_ism = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ch_dyn_ism, label %fail_e, label %ch_dyn_go

ch_dyn_go:
  %ch_acc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %ch_fnd = call i64 @ac_emit_alloca_i64(ptr %cg)
  %ch_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %ch_acc, i64 %ch_z)
  call void @ac_emit_store_i64(ptr %cg, i64 %ch_fnd, i64 %ch_z)
  %ch_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %ch_ctx, align 8
  %cc1 = getelementptr inbounds %IterCtx, ptr %ch_ctx, i32 0, i32 1
  store ptr %ch_prd, ptr %cc1, align 8
  %cc2 = getelementptr inbounds %IterCtx, ptr %ch_ctx, i32 0, i32 2
  store i32 %ch_sym, ptr %cc2, align 4
  %cc3 = getelementptr inbounds %IterCtx, ptr %ch_ctx, i32 0, i32 3
  store i32 3, ptr %cc3, align 4
  %cc4 = getelementptr inbounds %IterCtx, ptr %ch_ctx, i32 0, i32 4
  store i64 %ch_acc, ptr %cc4, align 8
  %cc5 = getelementptr inbounds %IterCtx, ptr %ch_ctx, i32 0, i32 5
  store i64 %ch_fnd, ptr %cc5, align 8
  call void @ac_iter_set(ptr %cg, ptr %ch_set, ptr @ac_iter_expr_cb, ptr %ch_ctx)
  %ch_fv = call i64 @ac_emit_load_i64(ptr %cg, i64 %ch_fnd)
  %ch_nf = call i64 @ac_emit_icmp(ptr %cg, ptr @.s_pr_eq, i64 %ch_fv, i64 %ch_z)
  call void @ac_emit_trap_if_ne0(ptr %cg, i64 %ch_nf)
  %ch_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %ch_acc)
  store i32 2, ptr %out_cgv, align 4
  %cho2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %ch_out, ptr %cho2, align 8
  ret void

; --- SET_ENUM (23) ---
e_set_enum:
  %se_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %se_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %se_it = load ptr, ptr %se_it_p, align 8
  %se_cn = load i64, ptr %se_cn_p, align 8
  %se_empty = icmp sle i64 %se_cn, 0
  br i1 %se_empty, label %se_ret_empty, label %se_build

se_ret_empty:
  %es = call ptr @val_make_set(ptr %ar, ptr null, i64 0)
  store i32 1, ptr %out_cgv, align 4
  %es4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %es, ptr %es4, align 8
  ret void

se_build:
  %se_cgv_sz = mul i64 %se_cn, 32
  %se_cgvs = call ptr @arena_alloc(ptr %ar, i64 %se_cgv_sz)
  br label %se_eval_loop

se_eval_loop:
  %seei = phi i64 [ 0, %se_build ], [ %seei1, %se_eval_next ]
  %se_all_c = phi i1 [ true, %se_build ], [ %se_all_c1, %se_eval_next ]
  %seed = icmp sge i64 %seei, %se_cn
  br i1 %seed, label %se_eval_done, label %se_eval_body

se_eval_body:
  %seep = getelementptr inbounds ptr, ptr %se_it, i64 %seei
  %seen = load ptr, ptr %seep, align 8
  %se_slot = getelementptr inbounds %CgVal, ptr %se_cgvs, i64 %seei
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %seen, ptr null, ptr %se_slot)
  %se_f = call i1 @ac_failed(ptr %cg)
  br i1 %se_f, label %fail_e, label %se_eval_next

se_eval_next:
  %se_k = load i32, ptr %se_slot, align 4
  %se_isc = icmp eq i32 %se_k, 1
  %se_all_c1 = and i1 %se_all_c, %se_isc
  %seei1 = add i64 %seei, 1
  br label %se_eval_loop

se_eval_done:
  br i1 %se_all_c, label %se_make_const, label %se_dyn_init

se_make_const:
  %se_val_sz = shl i64 %se_cn, 3
  %se_vals = call ptr @arena_alloc(ptr %ar, i64 %se_val_sz)
  br label %se_mc_loop

se_mc_loop:
  %mci = phi i64 [ 0, %se_make_const ], [ %mci1, %se_mc_body ]
  %mcd = icmp sge i64 %mci, %se_cn
  br i1 %mcd, label %se_mc_done, label %se_mc_body

se_mc_body:
  %mc_slot = getelementptr inbounds %CgVal, ptr %se_cgvs, i64 %mci
  %mc_vp = getelementptr inbounds %CgVal, ptr %mc_slot, i32 0, i32 4
  %mc_v = load ptr, ptr %mc_vp, align 8
  %mc_dst = getelementptr inbounds ptr, ptr %se_vals, i64 %mci
  store ptr %mc_v, ptr %mc_dst, align 8
  %mci1 = add i64 %mci, 1
  br label %se_mc_loop

se_mc_done:
  call void @val_clear_cmp_err()
  %se_cset = call ptr @val_make_set(ptr %ar, ptr %se_vals, i64 %se_cn)
  %se_cerr = call i32 @val_take_cmp_err()
  %se_cerr_b = icmp ne i32 %se_cerr, 0
  %se_cnull = icmp eq ptr %se_cset, null
  %se_cbad = or i1 %se_cerr_b, %se_cnull
  br i1 %se_cbad, label %fail_e, label %se_mc_ret

se_mc_ret:
  store i32 1, ptr %out_cgv, align 4
  %semc4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %se_cset, ptr %semc4, align 8
  ret void

se_dyn_init:
  %se_acc0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  %se_one = call i64 @ac_emit_const_i64(ptr %cg, i64 1)
  br label %se_loop

se_loop:
  %sei = phi i64 [ 0, %se_dyn_init ], [ %sei1, %se_step ]
  %se_acc = phi i64 [ %se_acc0, %se_dyn_init ], [ %se_or, %se_step ]
  %sed = icmp sge i64 %sei, %se_cn
  br i1 %sed, label %se_done, label %se_body

se_body:
  %se_tmp = getelementptr inbounds %CgVal, ptr %se_cgvs, i64 %sei
  %se_has_ht = icmp ne ptr %hint_ty, null
  br i1 %se_has_ht, label %se_chk_bs, label %se_chk_dyn_int

se_chk_dyn_int:
  %sed_k = load i32, ptr %se_tmp, align 4
  %sed_isptr = icmp eq i32 %sed_k, 3
  br i1 %sed_isptr, label %fail_e, label %se_chk_dyn_c

se_chk_dyn_c:
  %sed_isc = icmp eq i32 %sed_k, 1
  br i1 %sed_isc, label %se_chk_dyn_ctag, label %se_idx_raw

se_chk_dyn_ctag:
  %sed_vp = getelementptr inbounds %CgVal, ptr %se_tmp, i32 0, i32 4
  %sed_v = load ptr, ptr %sed_vp, align 8
  %sed_vt = load i32, ptr %sed_v, align 4
  %sed_isi = icmp eq i32 %sed_vt, 1
  br i1 %sed_isi, label %se_idx_raw, label %fail_e

se_chk_bs:
  %se_htk = load i32, ptr %hint_ty, align 4
  %se_is_bs = icmp eq i32 %se_htk, 4
  br i1 %se_is_bs, label %se_idx_ht, label %se_idx_raw
se_idx_ht:
  %se_i1 = call i64 @ac_emit_slot_idx(ptr %cg, ptr %hint_ty, ptr %se_tmp)
  br label %se_step
se_idx_raw:
  %se_i2 = call i64 @ac_val_to_i64(ptr %cg, ptr %se_tmp, ptr null)
  br label %se_step
se_step:
  %se_idx = phi i64 [ %se_i1, %se_idx_ht ], [ %se_i2, %se_idx_raw ]
  %se_bit = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_shl, i64 %se_one, i64 %se_idx)
  %se_or = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %se_acc, i64 %se_bit)
  %sei1 = add i64 %sei, 1
  br label %se_loop

se_done:
  store i32 2, ptr %out_cgv, align 4
  %seo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %se_acc, ptr %seo2, align 8
  %seo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %seo4, align 8
  ret void

; --- SET_FILTER (24): {x \in S : P} ---
e_set_filter:
  %sf_bnd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sf_prd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %sf_bnd = load ptr, ptr %sf_bnd_p, align 8
  %sf_prd = load ptr, ptr %sf_prd_p, align 8
  %sf_sym_p = getelementptr inbounds %AstNode, ptr %sf_bnd, i32 0, i32 1
  %sf_sym = load i32, ptr %sf_sym_p, align 4
  %sf_dom_p = getelementptr inbounds %AstNode, ptr %sf_bnd, i32 0, i32 5
  %sf_dom = load ptr, ptr %sf_dom_p, align 8
  %sf_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %sf_dom, ptr null, ptr %sf_set)
  %sf_acc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %sf_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %sf_acc, i64 %sf_z)
  %sf_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %sf_ctx, align 8
  %sfc1 = getelementptr inbounds %IterCtx, ptr %sf_ctx, i32 0, i32 1
  store ptr %sf_prd, ptr %sfc1, align 8
  %sfc2 = getelementptr inbounds %IterCtx, ptr %sf_ctx, i32 0, i32 2
  store i32 %sf_sym, ptr %sfc2, align 4
  %sfc3 = getelementptr inbounds %IterCtx, ptr %sf_ctx, i32 0, i32 3
  store i32 4, ptr %sfc3, align 4
  %sfc4 = getelementptr inbounds %IterCtx, ptr %sf_ctx, i32 0, i32 4
  store i64 %sf_acc, ptr %sfc4, align 8
  %sfc6 = getelementptr inbounds %IterCtx, ptr %sf_ctx, i32 0, i32 6
  store ptr %hint_ty, ptr %sfc6, align 8
  call void @ac_iter_set(ptr %cg, ptr %sf_set, ptr @ac_iter_expr_cb, ptr %sf_ctx)
  %sf_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %sf_acc)
  store i32 2, ptr %out_cgv, align 4
  %sfo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %sf_out, ptr %sfo2, align 8
  %sfo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %sfo4, align 8
  ret void

; --- SET_MAP (25): {e(x) : x \in S} ---
e_set_map:
  %sm_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %sm_cn = load i64, ptr %sm_cn_p, align 8
  %sm_cn1 = icmp eq i64 %sm_cn, 1
  br i1 %sm_cn1, label %e_set_map2, label %fail_e
e_set_map2:
  %sm_bd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sm_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %sm_bd = load ptr, ptr %sm_bd_p, align 8
  %sm_it = load ptr, ptr %sm_it_p, align 8
  %sm_itnn = icmp ne ptr %sm_it, null
  br i1 %sm_itnn, label %e_set_map3, label %fail_e
e_set_map3:
  %sm_bnd = load ptr, ptr %sm_it, align 8
  %sm_bnn = icmp ne ptr %sm_bnd, null
  br i1 %sm_bnn, label %e_set_map4, label %fail_e
e_set_map4:
  %sm_bfp = getelementptr inbounds %AstNode, ptr %sm_bnd, i32 0, i32 3
  %sm_bf = load i32, ptr %sm_bfp, align 4
  %sm_tb = and i32 %sm_bf, 8
  %sm_vcp = getelementptr inbounds %AstNode, ptr %sm_bnd, i32 0, i32 9
  %sm_vc = load i64, ptr %sm_vcp, align 8
  %sm_dom_p = getelementptr inbounds %AstNode, ptr %sm_bnd, i32 0, i32 5
  %sm_dom = load ptr, ptr %sm_dom_p, align 8
  %sm_ok1 = icmp eq i32 %sm_tb, 0
  %sm_ok2 = icmp sle i64 %sm_vc, 1
  %sm_ok3 = icmp ne ptr %sm_dom, null
  %sm_ok12 = and i1 %sm_ok1, %sm_ok2
  %sm_ok = and i1 %sm_ok12, %sm_ok3
  br i1 %sm_ok, label %e_set_map5, label %fail_e
e_set_map5:
  %sm_sym_p = getelementptr inbounds %AstNode, ptr %sm_bnd, i32 0, i32 1
  %sm_sym = load i32, ptr %sm_sym_p, align 4
  %sm_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %sm_dom, ptr null, ptr %sm_set)
  %sm_acc = call i64 @ac_emit_alloca_i64(ptr %cg)
  %sm_z = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_emit_store_i64(ptr %cg, i64 %sm_acc, i64 %sm_z)
  %sm_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %sm_ctx, align 8
  %smc1 = getelementptr inbounds %IterCtx, ptr %sm_ctx, i32 0, i32 1
  store ptr %sm_bd, ptr %smc1, align 8
  %smc2 = getelementptr inbounds %IterCtx, ptr %sm_ctx, i32 0, i32 2
  store i32 %sm_sym, ptr %smc2, align 4
  %smc3 = getelementptr inbounds %IterCtx, ptr %sm_ctx, i32 0, i32 3
  store i32 5, ptr %smc3, align 4
  %smc4 = getelementptr inbounds %IterCtx, ptr %sm_ctx, i32 0, i32 4
  store i64 %sm_acc, ptr %smc4, align 8
  call void @ac_iter_set(ptr %cg, ptr %sm_set, ptr @ac_iter_expr_cb, ptr %sm_ctx)
  %sm_out = call i64 @ac_emit_load_i64(ptr %cg, i64 %sm_acc)
  store i32 2, ptr %out_cgv, align 4
  %smo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %sm_out, ptr %smo2, align 8
  ret void

; --- TUPLE / SEQ (26) ---
e_tuple:
  %has_tht = icmp ne ptr %hint_ty, null
  br i1 %has_tht, label %tup_build, label %fail_e
tup_build:
  %tsb_p = getelementptr inbounds %AotType, ptr %hint_ty, i32 0, i32 2
  %tsb = load i64, ptr %tsb_p, align 8
  %tsub_p = getelementptr inbounds %AotType, ptr %hint_ty, i32 0, i32 5
  %tsub = load ptr, ptr %tsub_p, align 8
  %tesb_p = getelementptr inbounds %AotType, ptr %tsub, i32 0, i32 2
  %tesb = load i64, ptr %tesb_p, align 8
  %tbuf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %tsb)
  %tit_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %tcn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %tit = load ptr, ptr %tit_p, align 8
  %tcn = load i64, ptr %tcn_p, align 8
  %u8t = call ptr @ac_make_bool_type(ptr %cg)
  %tlen_r = call i64 @ac_emit_const_i64(ptr %cg, i64 %tcn)
  call void @ac_emit_store_scalar(ptr %cg, ptr %u8t, i64 %tbuf, i64 %tlen_r)
  %ttmp = alloca %CgVal, align 8
  br label %tup_loop
tup_loop:
  %ti = phi i64 [ 0, %tup_build ], [ %ti1, %tup_body ]
  %tup_d = icmp sge i64 %ti, %tcn
  br i1 %tup_d, label %tup_done, label %tup_body
tup_body:
  %tep = getelementptr inbounds ptr, ptr %tit, i64 %ti
  %ten = load ptr, ptr %tep, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ten, ptr %tsub, ptr %ttmp)
  %toff0 = mul i64 %ti, %tesb
  %toff = add i64 1, %toff0
  %tdst = call i64 @ac_emit_gep_off(ptr %cg, i64 %tbuf, i64 %toff)
  call void @ac_emit_store_val(ptr %cg, ptr %tsub, i64 %tdst, ptr %ttmp)
  %ti1 = add i64 %ti, 1
  br label %tup_loop
tup_done:
  store i32 3, ptr %out_cgv, align 4
  %to2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %tbuf, ptr %to2, align 8
  %to4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %to4, align 8
  ret void

; --- RECORD (30): [f1 |-> e1, ...] ---
e_record:
  %r_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %r_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %r_it = load ptr, ptr %r_it_p, align 8
  %r_cn = load i64, ptr %r_cn_p, align 8
  ; If hint_ty is TY_RECORD, use it; else synthesize an ad-hoc TY_RECORD (e.g. [state |-> ..., repair |-> ...] in ComputeGlobalStatus)
  %r_has_ht = icmp ne ptr %hint_ty, null
  br i1 %r_has_ht, label %rec_chk_ht, label %rec_synth
rec_chk_ht:
  %rhtk = load i32, ptr %hint_ty, align 4
  %rht_ok = icmp eq i32 %rhtk, 5
  br i1 %rht_ok, label %rec_use_ty, label %rec_synth

rec_synth:
  %rfb = mul i64 %r_cn, 16
  %rfarr = call ptr @arena_alloc(ptr %ar, i64 %rfb)
  %syn_i64 = call ptr @ac_make_int_type(ptr %cg, i64 -1000000, i64 1000000)
  br label %rsyn_loop
rsyn_loop:
  %rsi = phi i64 [ 0, %rec_synth ], [ %rsi1, %rsyn_body ]
  %rsd = icmp sge i64 %rsi, %r_cn
  br i1 %rsd, label %rsyn_done, label %rsyn_body
rsyn_body:
  %rfnp = getelementptr inbounds ptr, ptr %r_it, i64 %rsi
  %rfn = load ptr, ptr %rfnp, align 8
  %rfs_p = getelementptr inbounds %AstNode, ptr %rfn, i32 0, i32 1
  %rfs = load i32, ptr %rfs_p, align 4
  %rdf = getelementptr inbounds %AotField, ptr %rfarr, i64 %rsi
  store i32 %rfs, ptr %rdf, align 4
  %rdf1 = getelementptr inbounds %AotField, ptr %rdf, i32 0, i32 1
  %off8 = shl i64 %rsi, 3
  %off32 = trunc i64 %off8 to i32
  store i32 %off32, ptr %rdf1, align 4
  %rdf2 = getelementptr inbounds %AotField, ptr %rdf, i32 0, i32 2
  store ptr %syn_i64, ptr %rdf2, align 8
  %rsi1 = add i64 %rsi, 1
  br label %rsyn_loop
rsyn_done:
  %syn_rec = call ptr @ac_new_type(ptr %cg, i32 5)
  %sr_sb = shl i64 %r_cn, 3
  %sr2 = getelementptr inbounds %AotType, ptr %syn_rec, i32 0, i32 2
  store i64 %sr_sb, ptr %sr2, align 8
  %sr5 = getelementptr inbounds %AotType, ptr %syn_rec, i32 0, i32 5
  store ptr %rfarr, ptr %sr5, align 8
  %sr7 = getelementptr inbounds %AotType, ptr %syn_rec, i32 0, i32 7
  store i64 %r_cn, ptr %sr7, align 8
  br label %rec_use_ty

rec_use_ty:
  %rty = phi ptr [ %hint_ty, %rec_chk_ht ], [ %syn_rec, %rsyn_done ]
  %rsb_p = getelementptr inbounds %AotType, ptr %rty, i32 0, i32 2
  %rsb = load i64, ptr %rsb_p, align 8
  %rbuf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %rsb)
  %rtmp = alloca %CgVal, align 8
  br label %rec_loop
rec_loop:
  %rli = phi i64 [ 0, %rec_use_ty ], [ %rli1, %rec_next ]
  %rld = icmp sge i64 %rli, %r_cn
  br i1 %rld, label %rec_done, label %rec_body
rec_body:
  %rfp = getelementptr inbounds ptr, ptr %r_it, i64 %rli
  %rf = load ptr, ptr %rfp, align 8
  %rfsym_p = getelementptr inbounds %AstNode, ptr %rf, i32 0, i32 1
  %rfsym = load i32, ptr %rfsym_p, align 4
  %rfv_p = getelementptr inbounds %AstNode, ptr %rf, i32 0, i32 5
  %rfv = load ptr, ptr %rfv_p, align 8
  %afld = call ptr @ac_rec_find_field(ptr %rty, i32 %rfsym)
  %af_ok = icmp ne ptr %afld, null
  br i1 %af_ok, label %rec_store_f, label %fail_e
rec_store_f:
  %afo_p = getelementptr inbounds %AotField, ptr %afld, i32 0, i32 1
  %afo32 = load i32, ptr %afo_p, align 4
  %afo = zext i32 %afo32 to i64
  %aft_p = getelementptr inbounds %AotField, ptr %afld, i32 0, i32 2
  %aft = load ptr, ptr %aft_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %rfv, ptr %aft, ptr %rtmp)
  %rdst = call i64 @ac_emit_gep_off(ptr %cg, i64 %rbuf, i64 %afo)
  call void @ac_emit_store_val(ptr %cg, ptr %aft, i64 %rdst, ptr %rtmp)
  br label %rec_next
rec_next:
  %rli1 = add i64 %rli, 1
  br label %rec_loop
rec_done:
  store i32 3, ptr %out_cgv, align 4
  %ro2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %rbuf, ptr %ro2, align 8
  %ro4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %rty, ptr %ro4, align 8
  ret void

; --- FIELD_ACCESS (33): r.f ---
e_field_acc:
  %fa_c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fa_c0 = load ptr, ptr %fa_c0_p, align 8
  %fa_rec = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %fa_c0, ptr null, ptr %fa_rec)
  %fa_k = load i32, ptr %fa_rec, align 4
  %fa_is_c = icmp eq i32 %fa_k, 1
  br i1 %fa_is_c, label %fa_const, label %fa_ptr

fa_const:
  %fac_vp = getelementptr inbounds %CgVal, ptr %fa_rec, i32 0, i32 4
  %fac_v = load ptr, ptr %fac_vp, align 8
  %fks = call ptr @val_make_str(ptr %ar, i32 %op)
  %fres = call ptr @val_func_apply(ptr %fac_v, ptr %fks)
  %frok = icmp ne ptr %fres, null
  br i1 %frok, label %fa_c_ok, label %fail_e
fa_c_ok:
  store i32 1, ptr %out_cgv, align 4
  %fao4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fres, ptr %fao4, align 8
  ret void

fa_ptr:
  %fa_is_p = icmp eq i32 %fa_k, 3
  br i1 %fa_is_p, label %fa_ptr_go, label %fail_e
fa_ptr_go:
  %fap_r_p = getelementptr inbounds %CgVal, ptr %fa_rec, i32 0, i32 2
  %fap_r = load i64, ptr %fap_r_p, align 8
  %fap_ty_p = getelementptr inbounds %CgVal, ptr %fa_rec, i32 0, i32 4
  %fap_ty = load ptr, ptr %fap_ty_p, align 8
  %fap_ty_ok = icmp ne ptr %fap_ty, null
  br i1 %fap_ty_ok, label %fa_ptr_find, label %fail_e
fa_ptr_find:
  %fap_fld = call ptr @ac_rec_find_field(ptr %fap_ty, i32 %op)
  %fap_ok = icmp ne ptr %fap_fld, null
  br i1 %fap_ok, label %fa_ptr_ok, label %fail_e
fa_ptr_ok:
  %fap_off_p = getelementptr inbounds %AotField, ptr %fap_fld, i32 0, i32 1
  %fap_off32 = load i32, ptr %fap_off_p, align 4
  %fap_off = zext i32 %fap_off32 to i64
  %fap_ft_p = getelementptr inbounds %AotField, ptr %fap_fld, i32 0, i32 2
  %fap_ft = load ptr, ptr %fap_ft_p, align 8
  %fap_ep = call i64 @ac_emit_gep_off(ptr %cg, i64 %fap_r, i64 %fap_off)
  %fap_fk = load i32, ptr %fap_ft, align 4
  %fap_sc = icmp sle i32 %fap_fk, 4
  br i1 %fap_sc, label %fa_ld_sc, label %fa_ret_ptr
fa_ld_sc:
  %fap_val = call i64 @ac_emit_load_scalar(ptr %cg, ptr %fap_ft, i64 %fap_ep)
  store i32 2, ptr %out_cgv, align 4
  %fas2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %fap_val, ptr %fas2, align 8
  %fas4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fap_ft, ptr %fas4, align 8
  ret void
fa_ret_ptr:
  store i32 3, ptr %out_cgv, align 4
  %far2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %fap_ep, ptr %far2, align 8
  %far4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fap_ft, ptr %far4, align 8
  ret void

; --- FUNC_DEF (34): [x \in S |-> body] ---
e_func_def:
  %fd_bd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fd_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fd_bd = load ptr, ptr %fd_bd_p, align 8
  %fd_it = load ptr, ptr %fd_it_p, align 8
  %fd_bnd = load ptr, ptr %fd_it, align 8
  %fd_sym_p = getelementptr inbounds %AstNode, ptr %fd_bnd, i32 0, i32 1
  %fd_sym = load i32, ptr %fd_sym_p, align 4
  %fd_dom_p = getelementptr inbounds %AstNode, ptr %fd_bnd, i32 0, i32 5
  %fd_dom = load ptr, ptr %fd_dom_p, align 8
  %fd_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %fd_dom, ptr null, ptr %fd_set)
  %fd_sk = load i32, ptr %fd_set, align 4
  ; Case A: hint_ty is TY_FUNC (6) and domain is static
  %fd_has_ht = icmp ne ptr %hint_ty, null
  br i1 %fd_has_ht, label %fd_chk_static, label %fd_dyn

fd_chk_static:
  %fd_htk = load i32, ptr %hint_ty, align 4
  %fd_is_st = icmp eq i32 %fd_htk, 6
  br i1 %fd_is_st, label %fd_static, label %fd_dyn

fd_static:
  %fds_sb_p = getelementptr inbounds %AotType, ptr %hint_ty, i32 0, i32 2
  %fds_sb = load i64, ptr %fds_sb_p, align 8
  %fds_buf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %fds_sb)
  %fds_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %fds_ctx, align 8
  %fdc1 = getelementptr inbounds %IterCtx, ptr %fds_ctx, i32 0, i32 1
  store ptr %fd_bd, ptr %fdc1, align 8
  %fdc2 = getelementptr inbounds %IterCtx, ptr %fds_ctx, i32 0, i32 2
  store i32 %fd_sym, ptr %fdc2, align 4
  %fdc3 = getelementptr inbounds %IterCtx, ptr %fds_ctx, i32 0, i32 3
  store i32 8, ptr %fdc3, align 4
  %fdc4 = getelementptr inbounds %IterCtx, ptr %fds_ctx, i32 0, i32 4
  store i64 %fds_buf, ptr %fdc4, align 8
  %fdc6 = getelementptr inbounds %IterCtx, ptr %fds_ctx, i32 0, i32 6
  store ptr %hint_ty, ptr %fdc6, align 8
  call void @ac_iter_set(ptr %cg, ptr %fd_set, ptr @ac_iter_expr_cb, ptr %fds_ctx)
  store i32 3, ptr %out_cgv, align 4
  %fdo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %fds_buf, ptr %fdo2, align 8
  %fdo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %hint_ty, ptr %fdo4, align 8
  ret void

fd_dyn:
  ; First: if domain is CG_CONST and no hint_ty, try constant-folding the entire AST_FUNC_DEF (e.g. DriveK, DriveAddresses)!
  %fd_is_c = icmp eq i32 %fd_sk, 1
  br i1 %fd_is_c, label %fd_try_const, label %fd_chk_iv

fd_try_const:
  %fdc_v = call ptr @ac_eval_const_ast(ptr %cg, ptr %node)
  %fdc_ok = icmp ne ptr %fdc_v, null
  br i1 %fdc_ok, label %fd_const_ok, label %fd_chk_iv

fd_const_ok:
  store i32 1, ptr %out_cgv, align 4
  %fdco4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fdc_v, ptr %fdco4, align 8
  ret void

fd_chk_iv:
  ; Dynamic-interval function [a \in lo..hi |-> rec/scalar] (e.g. ComputeGlobalStatus)
  %fd_is_iv = icmp eq i32 %fd_sk, 4
  br i1 %fd_is_iv, label %fd_dyn_go, label %fail_e

fd_dyn_go:
  ; Probe body type using a dummy bind? Simpler: if body is AST_CASE/AST_LET returning record of 2 fields,
  ; synthesize a 16-byte record or i64 type! For ComputeGlobalStatus: [state |-> ..., repair |-> ...]
  ; We infer elem type by scanning fd_bd for AST_RECORD fields (or default 8-byte int)!
  %df_lo_p = getelementptr inbounds %CgVal, ptr %fd_set, i32 0, i32 2
  %df_hi_p = getelementptr inbounds %CgVal, ptr %fd_set, i32 0, i32 3
  %dfd_lo = load i64, ptr %df_lo_p, align 8
  %dfd_hi = load i64, ptr %df_hi_p, align 8
  %df_ety = call ptr @ac_infer_expr_rec_type(ptr %cg, ptr %fd_bd)
  %df_esb_p = getelementptr inbounds %AotType, ptr %df_ety, i32 0, i32 2
  %df_esb = load i64, ptr %df_esb_p, align 8
  %df_data_sz = mul i64 64, %df_esb
  %df_tot_sz = add i64 16, %df_data_sz
  %df_ty = call ptr @ac_new_type(ptr %cg, i32 8)
  %dft2 = getelementptr inbounds %AotType, ptr %df_ty, i32 0, i32 2
  store i64 %df_tot_sz, ptr %dft2, align 8
  %dft5 = getelementptr inbounds %AotType, ptr %df_ty, i32 0, i32 5
  store ptr %df_ety, ptr %dft5, align 8
  %df_buf = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %df_tot_sz)
  call void @ac_emit_store_i64(ptr %cg, i64 %df_buf, i64 %dfd_lo)
  %dfd_hip = call i64 @ac_emit_gep_off(ptr %cg, i64 %df_buf, i64 8)
  call void @ac_emit_store_i64(ptr %cg, i64 %dfd_hip, i64 %dfd_hi)
  %df_ctx = alloca %IterCtx, align 8
  store ptr %scope, ptr %df_ctx, align 8
  %dfc1 = getelementptr inbounds %IterCtx, ptr %df_ctx, i32 0, i32 1
  store ptr %fd_bd, ptr %dfc1, align 8
  %dfc2 = getelementptr inbounds %IterCtx, ptr %df_ctx, i32 0, i32 2
  store i32 %fd_sym, ptr %dfc2, align 4
  %dfc3 = getelementptr inbounds %IterCtx, ptr %df_ctx, i32 0, i32 3
  store i32 9, ptr %dfc3, align 4
  %dfc4 = getelementptr inbounds %IterCtx, ptr %df_ctx, i32 0, i32 4
  store i64 %df_buf, ptr %dfc4, align 8
  %dfc5 = getelementptr inbounds %IterCtx, ptr %df_ctx, i32 0, i32 5
  store i64 %dfd_lo, ptr %dfc5, align 8
  %dfc6 = getelementptr inbounds %IterCtx, ptr %df_ctx, i32 0, i32 6
  store ptr %df_ty, ptr %dfc6, align 8
  call void @ac_iter_set(ptr %cg, ptr %fd_set, ptr @ac_iter_expr_cb, ptr %df_ctx)
  store i32 3, ptr %out_cgv, align 4
  %dfo2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %df_buf, ptr %dfo2, align 8
  %dfo4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %df_ty, ptr %dfo4, align 8
  ret void

; --- FUNC_APP (36): f[k] ---
e_func_app:
  %ap_fn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ap_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ap_fn = load ptr, ptr %ap_fn_p, align 8
  %ap_it = load ptr, ptr %ap_it_p, align 8
  %ap_k = load ptr, ptr %ap_it, align 8
  %fn_v = alloca %CgVal, align 8
  %ky_v = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ap_fn, ptr null, ptr %fn_v)
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ap_k, ptr null, ptr %ky_v)
  %fnk = load i32, ptr %fn_v, align 4
  %kyk = load i32, ptr %ky_v, align 4
  %both_fc = icmp eq i32 %fnk, 1
  %k_is_c = icmp eq i32 %kyk, 1
  %fc_fold = and i1 %both_fc, %k_is_c
  br i1 %fc_fold, label %fapp_const, label %fapp_chk_ptr

fapp_const:
  %fcv_p = getelementptr inbounds %CgVal, ptr %fn_v, i32 0, i32 4
  %kcv_p = getelementptr inbounds %CgVal, ptr %ky_v, i32 0, i32 4
  %fcv = load ptr, ptr %fcv_p, align 8
  %kcv = load ptr, ptr %kcv_p, align 8
  %far = call ptr @val_func_apply(ptr %fcv, ptr %kcv)
  %far_ok = icmp ne ptr %far, null
  br i1 %far_ok, label %fapp_c_ok, label %fail_e
fapp_c_ok:
  store i32 1, ptr %out_cgv, align 4
  %fac4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %far, ptr %fac4, align 8
  ret void

fapp_chk_ptr:
  %fn_is_p = icmp eq i32 %fnk, 3
  br i1 %fn_is_p, label %fapp_ptr, label %fail_e

fapp_ptr:
  %fp_r_p = getelementptr inbounds %CgVal, ptr %fn_v, i32 0, i32 2
  %fp_r = load i64, ptr %fp_r_p, align 8
  %fp_ty_p = getelementptr inbounds %CgVal, ptr %fn_v, i32 0, i32 4
  %fp_ty = load ptr, ptr %fp_ty_p, align 8
  %fp_tk = load i32, ptr %fp_ty, align 4
  %fp_sub_p = getelementptr inbounds %AotType, ptr %fp_ty, i32 0, i32 5
  %fp_sub = load ptr, ptr %fp_sub_p, align 8
  %fp_ssb_p = getelementptr inbounds %AotType, ptr %fp_sub, i32 0, i32 2
  %fp_ssb = load i64, ptr %fp_ssb_p, align 8
  %is_seq_a = icmp eq i32 %fp_tk, 7
  br i1 %is_seq_a, label %fapp_seq, label %fapp_chk_df

fapp_seq:
  %sq_kr = call i64 @ac_val_to_i64(ptr %cg, ptr %ky_v, ptr null)
  %sq_idx = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %sq_kr, i64 1)
  %sq_off0 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %sq_idx, i64 %fp_ssb)
  %sq_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %sq_off0, i64 1)
  %sq_ep = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %fp_r, i64 %sq_off)
  br label %fapp_finish

fapp_chk_df:
  %is_df_a = icmp eq i32 %fp_tk, 8
  br i1 %is_df_a, label %fapp_df, label %fapp_fn

fapp_df:
  %df_lo_r = call i64 @ac_emit_load_i64(ptr %cg, i64 %fp_r)
  %df_kr = call i64 @ac_val_to_i64(ptr %cg, ptr %ky_v, ptr null)
  %df_idx = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %df_kr, i64 %df_lo_r)
  %df_off0 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %df_idx, i64 %fp_ssb)
  %df_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_add, i64 %df_off0, i64 16)
  %df_ep = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %fp_r, i64 %df_off)
  br label %fapp_finish

fapp_fn:
  %fn_idx = call i64 @ac_emit_slot_idx(ptr %cg, ptr %fp_ty, ptr %ky_v)
  %fn_off = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %fn_idx, i64 %fp_ssb)
  %fn_ep = call i64 @ac_emit_gep_dyn(ptr %cg, i64 %fp_r, i64 %fn_off)
  br label %fapp_finish

fapp_finish:
  %res_ep = phi i64 [ %sq_ep, %fapp_seq ], [ %df_ep, %fapp_df ], [ %fn_ep, %fapp_fn ]
  %sub_k = load i32, ptr %fp_sub, align 4
  %sub_sc = icmp sle i32 %sub_k, 4
  br i1 %sub_sc, label %fapp_ld, label %fapp_retp
fapp_ld:
  %fval_r = call i64 @ac_emit_load_scalar(ptr %cg, ptr %fp_sub, i64 %res_ep)
  store i32 2, ptr %out_cgv, align 4
  %fl2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %fval_r, ptr %fl2, align 8
  %fl4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fp_sub, ptr %fl4, align 8
  ret void
fapp_retp:
  store i32 3, ptr %out_cgv, align 4
  %fr2 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 2
  store i64 %res_ep, ptr %fr2, align 8
  %fr4 = getelementptr inbounds %CgVal, ptr %out_cgv, i32 0, i32 4
  store ptr %fp_sub, ptr %fr4, align 8
  ret void

; --- EXCEPT (37) ---
e_except:
  call void @ac_compile_except(ptr %cg, ptr %scope, ptr %node, ptr %hint_ty, ptr %out_cgv)
  ret void

; --- CALL (40) ---
e_call:
  call void @ac_compile_call(ptr %cg, ptr %scope, ptr %node, ptr %hint_ty, ptr %out_cgv)
  ret void
}

; Helper: scan an expression AST (e.g. LET ... IN CASE ... -> [f1 |-> ..., f2 |-> ...])
; to find an AST_RECORD node and synthesize its %AotType (or default i64 int type).
define internal ptr @ac_infer_expr_rec_type(ptr %cg, ptr %node) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %def_int, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_rec = icmp eq i32 %k, 30
  br i1 %is_rec, label %build_rec, label %chk_let
build_rec:
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %it = load ptr, ptr %it_p, align 8
  %cn = load i64, ptr %cn_p, align 8
  %fb = mul i64 %cn, 16
  %farr = call ptr @arena_alloc(ptr %ar, i64 %fb)
  %i64_ty = call ptr @ac_make_int_type(ptr %cg, i64 -1000000, i64 1000000)
  br label %bl
bl:
  %i = phi i64 [ 0, %build_rec ], [ %i1, %bl_b ]
  %d = icmp sge i64 %i, %cn
  br i1 %d, label %bdone, label %bl_b
bl_b:
  %fnp = getelementptr inbounds ptr, ptr %it, i64 %i
  %fn = load ptr, ptr %fnp, align 8
  %fs_p = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 1
  %fs = load i32, ptr %fs_p, align 4
  %df = getelementptr inbounds %AotField, ptr %farr, i64 %i
  store i32 %fs, ptr %df, align 4
  %df1 = getelementptr inbounds %AotField, ptr %df, i32 0, i32 1
  %off8 = shl i64 %i, 3
  %off32 = trunc i64 %off8 to i32
  store i32 %off32, ptr %df1, align 4
  %df2 = getelementptr inbounds %AotField, ptr %df, i32 0, i32 2
  store ptr %i64_ty, ptr %df2, align 8
  %i1 = add i64 %i, 1
  br label %bl
bdone:
  %rt = call ptr @ac_new_type(ptr %cg, i32 5)
  %sb = shl i64 %cn, 3
  %r2 = getelementptr inbounds %AotType, ptr %rt, i32 0, i32 2
  store i64 %sb, ptr %r2, align 8
  %r5 = getelementptr inbounds %AotType, ptr %rt, i32 0, i32 5
  store ptr %farr, ptr %r5, align 8
  %r7 = getelementptr inbounds %AotType, ptr %rt, i32 0, i32 7
  store i64 %cn, ptr %r7, align 8
  ret ptr %rt

chk_let:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %go_c0, label %chk_case
go_c0:
  %c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0_p, align 8
  %r_l = call ptr @ac_infer_expr_rec_type(ptr %cg, ptr %c0)
  ret ptr %r_l

chk_case:
  %is_cs = icmp eq i32 %k, 15
  br i1 %is_cs, label %go_arm0, label %chk_if
go_arm0:
  %cit_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cit = load ptr, ptr %cit_p, align 8
  %arm0 = load ptr, ptr %cit, align 8
  %ae_p = getelementptr inbounds %AstNode, ptr %arm0, i32 0, i32 6
  %ae = load ptr, ptr %ae_p, align 8
  %r_c = call ptr @ac_infer_expr_rec_type(ptr %cg, ptr %ae)
  ret ptr %r_c

chk_if:
  %is_if = icmp eq i32 %k, 14
  br i1 %is_if, label %go_then, label %def_int
go_then:
  %th_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %th = load ptr, ptr %th_p, align 8
  %r_i = call ptr @ac_infer_expr_rec_type(ptr %cg, ptr %th)
  ret ptr %r_i

def_int:
  %di = call ptr @ac_make_int_type(ptr %cg, i64 -1000000, i64 1000000)
  ret ptr %di
}

; =============================================================================
; Part 5: Action Compiler (@ac_compile_action) with Continuation Stack
; =============================================================================
@.s_emit_call = private unnamed_addr constant [41 x i8] c"  call void @aot_emit_fast(ptr %ctx, ptr\00"

; Returns 1 if %node (or any operator it calls) contains AST_PRIME or AST_UNCHANGED,
; 0 if it is a pure state/constant predicate (safe to compile as a boolean guard).
define internal i32 @ac_is_action_node(ptr %mod, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %td = icmp sgt i32 %depth, 24
  %bad = or i1 %is_n, %td
  br i1 %bad, label %ret0, label %chk

ret0:
  ret i32 0
ret1:
  ret i32 1

chk:
  %k = load i32, ptr %node, align 4
  %is_pr = icmp eq i32 %k, 5
  %is_un = icmp eq i32 %k, 18
  %direct = or i1 %is_pr, %is_un
  br i1 %direct, label %ret1, label %chk_id_call

chk_id_call:
  %is_id = icmp eq i32 %k, 4
  %is_cl = icmp eq i32 %k, 40
  %is_ic = or i1 %is_id, %is_cl
  br i1 %is_ic, label %follow_op, label %scan_children

follow_op:
  %op_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %op_p, align 4
  %od = call ptr @module_find_op(ptr %mod, i32 %op)
  %has_od = icmp ne ptr %od, null
  br i1 %has_od, label %chk_od_body, label %ret0

chk_od_body:
  %ob_p = getelementptr inbounds %AstNode, ptr %od, i32 0, i32 5
  %ob = load ptr, ptr %ob_p, align 8
  %d1 = add i32 %depth, 1
  %r_od = call i32 @ac_is_action_node(ptr %mod, ptr %ob, i32 %d1)
  ret i32 %r_od

scan_children:
  %d2 = add i32 %depth, 1
  %c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c1_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c0 = load ptr, ptr %c0_p, align 8
  %c1 = load ptr, ptr %c1_p, align 8
  %r0 = call i32 @ac_is_action_node(ptr %mod, ptr %c0, i32 %d2)
  %hit0 = icmp ne i32 %r0, 0
  br i1 %hit0, label %ret1, label %sc1
sc1:
  %r1 = call i32 @ac_is_action_node(ptr %mod, ptr %c1, i32 %d2)
  %hit1 = icmp ne i32 %r1, 0
  br i1 %hit1, label %ret1, label %sc2
sc2:
  %sc_is_14 = icmp eq i32 %k, 14
  %sc_is_15 = icmp eq i32 %k, 15
  %sc_has_c2 = or i1 %sc_is_14, %sc_is_15
  br i1 %sc_has_c2, label %sc2_go, label %sc_items
sc2_go:
  %c2_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2_p, align 8
  %r2 = call i32 @ac_is_action_node(ptr %mod, ptr %c2, i32 %d2)
  %hit2 = icmp ne i32 %r2, 0
  br i1 %hit2, label %ret1, label %sc_items
sc_items:
  ; Only scan items[] for AST_AND_LIST(12), AST_OR_LIST(13), AST_CASE(15)
  %is_12 = icmp eq i32 %k, 12
  %is_13 = icmp eq i32 %k, 13
  %is_15 = icmp eq i32 %k, 15
  %i1213 = or i1 %is_12, %is_13
  %has_it = or i1 %i1213, %is_15
  br i1 %has_it, label %it_loop_init, label %ret0

it_loop_init:
  %it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %it = load ptr, ptr %it_p, align 8
  %cn = load i64, ptr %cn_p, align 8
  br label %it_loop
it_loop:
  %ii = phi i64 [ 0, %it_loop_init ], [ %ii1, %it_next ]
  %id = icmp sge i64 %ii, %cn
  br i1 %id, label %ret0, label %it_body
it_body:
  %ip = getelementptr inbounds ptr, ptr %it, i64 %ii
  %in = load ptr, ptr %ip, align 8
  %ri = call i32 @ac_is_action_node(ptr %mod, ptr %in, i32 %d2)
  %hiti = icmp ne i32 %ri, 0
  br i1 %hiti, label %ret1, label %it_next
it_next:
  %ii1 = add i64 %ii, 1
  br label %it_loop
}

; Pop top continuation and execute it, or emit successor if continuation stack is empty!
define internal void @ac_run_cont(ptr %cg) {
entry:
  %p_top = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 17
  %top = load i32, ptr %p_top, align 4
  %empty = icmp sle i32 %top, 0
  br i1 %empty, label %emit_succ, label %pop_and_run

emit_succ:
  %p_nr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 15
  %nr = load i64, ptr %p_nr, align 8
  %ism_es = call i1 @ac_is_mlir(ptr %cg)
  br i1 %ism_es, label %es_mlir, label %es_llvm
es_mlir:
  call void @ac_cstr(ptr %cg, ptr @.m_emit_call)
  call void @ac_reg(ptr %cg, i64 %nr)
  call void @ac_cstr(ptr %cg, ptr @.m_emit_tail)
  ret void
es_llvm:
  call void @ac_cstr(ptr %cg, ptr @.s_emit_call)
  call void @ac_ch(ptr %cg, i8 32)
  call void @ac_reg(ptr %cg, i64 %nr)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  ret void

pop_and_run:
  %top1 = sub i32 %top, 1
  store i32 %top1, ptr %p_top, align 4
  %p_stk = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 16
  %stk = load ptr, ptr %p_stk, align 8
  %idx64 = sext i32 %top1 to i64
  %fr = getelementptr inbounds %CgCont, ptr %stk, i64 %idx64
  %fn_p = getelementptr inbounds %CgCont, ptr %fr, i32 0, i32 0
  %fs_p = getelementptr inbounds %CgCont, ptr %fr, i32 0, i32 1
  %cnode = load ptr, ptr %fn_p, align 8
  %cscope = load ptr, ptr %fs_p, align 8
  call void @ac_compile_action(ptr %cg, ptr %cscope, ptr %cnode)
  ; Restore popped frame (child action may have overwritten stk[top1]!)
  store ptr %cnode, ptr %fn_p, align 8
  store ptr %cscope, ptr %fs_p, align 8
  store i32 %top, ptr %p_top, align 4
  ret void
}

define internal void @ac_push_cont(ptr %cg, ptr %node, ptr %scope) {
entry:
  %p_top = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 17
  %top = load i32, ptr %p_top, align 4
  %full = icmp sge i32 %top, 63
  br i1 %full, label %fail_c, label %do_push
fail_c:
  call void @ac_fail(ptr %cg)
  ret void
do_push:
  %p_stk = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 16
  %stk = load ptr, ptr %p_stk, align 8
  %idx64 = sext i32 %top to i64
  %fr = getelementptr inbounds %CgCont, ptr %stk, i64 %idx64
  %fn_p = getelementptr inbounds %CgCont, ptr %fr, i32 0, i32 0
  %fs_p = getelementptr inbounds %CgCont, ptr %fr, i32 0, i32 1
  store ptr %node, ptr %fn_p, align 8
  store ptr %scope, ptr %fs_p, align 8
  %top1 = add i32 %top, 1
  store i32 %top1, ptr %p_top, align 4
  ret void
}

; Action iterator callback for `\E x \in S : Body` (mode=0) and `v' \in S` (mode=1)
; %ActIterCtx (40B): { ptr scope, ptr body_or_vty, i32 bsym_or_mode, i32 vidx, i64 saved_reg }
%ActIterCtx = type { ptr, ptr, i32, i32, i64 }

define internal void @ac_iter_act_cb(ptr %cg, ptr %elem_cgv, ptr %actx) {
entry:
  %p_sc  = getelementptr inbounds %ActIterCtx, ptr %actx, i32 0, i32 0
  %p_bd  = getelementptr inbounds %ActIterCtx, ptr %actx, i32 0, i32 1
  %p_bm  = getelementptr inbounds %ActIterCtx, ptr %actx, i32 0, i32 2
  %p_vi  = getelementptr inbounds %ActIterCtx, ptr %actx, i32 0, i32 3
  %p_sv  = getelementptr inbounds %ActIterCtx, ptr %actx, i32 0, i32 4
  %sc    = load ptr, ptr %p_sc, align 8
  %bd    = load ptr, ptr %p_bd, align 8
  %bm    = load i32, ptr %p_bm, align 4
  %vi    = load i32, ptr %p_vi, align 4
  %sv    = load i64, ptr %p_sv, align 8

  ; Restore %nxt from %saved before each iteration
  %p_nr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 15
  %nr = load i64, ptr %p_nr, align 8
  %p_sb = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 10
  %sb = load i64, ptr %p_sb, align 8
  call void @ac_emit_memcpy(ptr %cg, i64 %nr, i64 %sv, i64 %sb)

  %is_vin = icmp sge i32 %vi, 0
  br i1 %is_vin, label %do_vin, label %do_exists

do_vin:
  %p_sc_cb1 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_cb1 = load i64, ptr %p_sc_cb1, align 8
  %v64 = sext i32 %vi to i64
  %p_vt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  %vt = load ptr, ptr %p_vt, align 8
  %vtp = getelementptr inbounds ptr, ptr %vt, i64 %v64
  %vty = load ptr, ptr %vtp, align 8
  %p_vo = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 9
  %vo = load ptr, ptr %p_vo, align 8
  %vop = getelementptr inbounds i64, ptr %vo, i64 %v64
  %voff = load i64, ptr %vop, align 8
  %dst = call i64 @ac_emit_gep_off(ptr %cg, i64 %nr, i64 %voff)
  call void @ac_emit_store_val(ptr %cg, ptr %vty, i64 %dst, ptr %elem_cgv)
  call void @ac_run_cont(ptr %cg)
  store i64 %sc_cb1, ptr %p_sc_cb1, align 8
  ret void

do_exists:
  %p_sc_cb2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_cb2 = load i64, ptr %p_sc_cb2, align 8
  %bind = alloca %CgBind, align 8
  store i32 %bm, ptr %bind, align 4
  %b1 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 1
  store i32 0, ptr %b1, align 4
  %b2 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 2
  store ptr %sc, ptr %b2, align 8
  %b3 = getelementptr inbounds %CgBind, ptr %bind, i32 0, i32 3
  store ptr %elem_cgv, ptr %b3, align 8
  call void @ac_compile_action(ptr %cg, ptr %bind, ptr %bd)
  store i64 %sc_cb2, ptr %p_sc_cb2, align 8
  ret void
}

; Main Action Compiler: @ac_compile_action(ptr %cg, ptr %scope, ptr %node)
define internal void @ac_compile_action(ptr %cg, ptr %scope, ptr %node) {
entry:
  %is_n = icmp eq ptr %node, null
  %f0 = call i1 @ac_failed(ptr %cg)
  %bad = or i1 %is_n, %f0
  br i1 %bad, label %ret_end, label %dispatch

ret_end:
  ret void

fail_a:
  call void @ac_dbg(i64 5216, i64 0)
  call void @ac_fail(ptr %cg)
  ret void

dispatch:
  %k = load i32, ptr %node, align 4
  %op_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %op_p, align 4
  %p_mod = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  %p_sb = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 10
  %sb = load i64, ptr %p_sb, align 8
  %p_nr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 15
  %nr = load i64, ptr %p_nr, align 8

  ; 1. AST_UNCHANGED (18): no-op since %nxt starts as a copy of %cur
  %is_unch = icmp eq i32 %k, 18
  br i1 %is_unch, label %a_unchanged, label %chk_al

a_unchanged:
  %uc_c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc_c0 = load ptr, ptr %uc_c0p, align 8
  %uc_pure = call i1 @ac_is_pure_var_target(ptr %mod, ptr %uc_c0, i32 0)
  br i1 %uc_pure, label %a_unch_ok, label %fail_a
a_unch_ok:
  call void @ac_run_cont(ptr %cg)
  ret void

chk_al:
  ; 2. AST_AND_LIST (12): push items[count-1..1] onto cont_stack, compile items[0]
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %a_and_list, label %chk_ol

a_and_list:
  %al_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %al_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %al_it = load ptr, ptr %al_it_p, align 8
  %al_cn = load i64, ptr %al_cn_p, align 8
  %al_empty = icmp sle i64 %al_cn, 0
  br i1 %al_empty, label %a_unchanged, label %al_push_init

al_push_init:
  %p_top = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 17
  %saved_top = load i32, ptr %p_top, align 4
  %last_i = sub i64 %al_cn, 1
  br label %al_push_loop

al_push_loop:
  %ali = phi i64 [ %last_i, %al_push_init ], [ %ali1, %al_push_body ]
  %done_p = icmp sle i64 %ali, 0
  br i1 %done_p, label %al_run0, label %al_push_body

al_push_body:
  %alp = getelementptr inbounds ptr, ptr %al_it, i64 %ali
  %aln = load ptr, ptr %alp, align 8
  call void @ac_push_cont(ptr %cg, ptr %aln, ptr %scope)
  %ali1 = sub i64 %ali, 1
  br label %al_push_loop

al_run0:
  %al0 = load ptr, ptr %al_it, align 8
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %al0)
  store i32 %saved_top, ptr %p_top, align 4
  ret void

chk_ol:
  ; 3. AST_OR_LIST (13): save %nxt, compile each branch restoring %nxt
  %is_ol = icmp eq i32 %k, 13
  br i1 %is_ol, label %a_or_list, label %chk_bin

a_or_list:
  %ol_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ol_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ol_it = load ptr, ptr %ol_it_p, align 8
  %ol_cn = load i64, ptr %ol_cn_p, align 8
  %ol_sv = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %sb)
  call void @ac_emit_memcpy(ptr %cg, i64 %ol_sv, i64 %nr, i64 %sb)
  br label %ol_loop

ol_loop:
  %oli = phi i64 [ 0, %a_or_list ], [ %oli1, %ol_next ]
  %old = icmp sge i64 %oli, %ol_cn
  br i1 %old, label %ret_end, label %ol_body

ol_body:
  %need_rst = icmp sgt i64 %oli, 0
  br i1 %need_rst, label %ol_rst, label %ol_run
ol_rst:
  call void @ac_emit_memcpy(ptr %cg, i64 %nr, i64 %ol_sv, i64 %sb)
  br label %ol_run
ol_run:
  %olp = getelementptr inbounds ptr, ptr %ol_it, i64 %oli
  %oln = load ptr, ptr %olp, align 8
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %oln)
  br label %ol_next
ol_next:
  %oli1 = add i64 %oli, 1
  br label %ol_loop

chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %a_bin, label %chk_if

a_bin:
  %bc0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc1_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc0 = load ptr, ptr %bc0_p, align 8
  %bc1 = load ptr, ptr %bc1_p, align 8
  ; BOP_AND (1)
  %is_band = icmp eq i32 %op, 1
  br i1 %is_band, label %ab_and, label %ab_chk_or

ab_and:
  %p_top2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 17
  %st2 = load i32, ptr %p_top2, align 4
  call void @ac_push_cont(ptr %cg, ptr %bc1, ptr %scope)
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %bc0)
  store i32 %st2, ptr %p_top2, align 4
  ret void

ab_chk_or:
  ; BOP_OR (2)
  %is_bor = icmp eq i32 %op, 2
  br i1 %is_bor, label %ab_or, label %ab_chk_assign

ab_or:
  %p_sc_or = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_or_sv = load i64, ptr %p_sc_or, align 8
  %or_sv = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %sb)
  call void @ac_emit_memcpy(ptr %cg, i64 %or_sv, i64 %nr, i64 %sb)
  %sc_or_mid = load i64, ptr %p_sc_or, align 8
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %bc0)
  store i64 %sc_or_mid, ptr %p_sc_or, align 8
  call void @ac_emit_memcpy(ptr %cg, i64 %nr, i64 %or_sv, i64 %sb)
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %bc1)
  store i64 %sc_or_sv, ptr %p_sc_or, align 8
  ret void

ab_chk_assign:
  ; BOP_IMPLIES (3): bc0 => bc1
  %is_bimp = icmp eq i32 %op, 3
  br i1 %is_bimp, label %ab_imp, label %ab_chk_assign2

ab_imp:
  %imp_cond = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %bc0, ptr null, ptr %imp_cond)
  %imp_r = call i64 @ac_val_to_i64(ptr %cg, ptr %imp_cond, ptr null)
  %l_imp_t = call i64 @ac_new_lbl(ptr %cg)
  %l_imp_f = call i64 @ac_new_lbl(ptr %cg)
  %l_imp_e = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %imp_r, i64 %l_imp_t, i64 %l_imp_f)
  call void @ac_lbl_def(ptr %cg, i64 %l_imp_t)
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %bc1)
  call void @ac_emit_br(ptr %cg, i64 %l_imp_e)
  call void @ac_lbl_def(ptr %cg, i64 %l_imp_f)
  call void @ac_run_cont(ptr %cg)
  call void @ac_emit_br(ptr %cg, i64 %l_imp_e)
  call void @ac_lbl_def(ptr %cg, i64 %l_imp_e)
  ret void

ab_chk_assign2:
  ; v' = expr (BOP_EQ = 5) or v' \in S (BOP_IN = 18)
  %bc0_k = load i32, ptr %bc0, align 4
  %lhs_prime = icmp eq i32 %bc0_k, 5
  br i1 %lhs_prime, label %ab_prime_lhs, label %a_guard

ab_prime_lhs:
  %pr_v_p = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 5
  %pr_v = load ptr, ptr %pr_v_p, align 8
  %pr_vk = load i32, ptr %pr_v, align 4
  %pr_id = icmp eq i32 %pr_vk, 4
  br i1 %pr_id, label %ab_find_v, label %fail_a

ab_find_v:
  %pr_sym_p = getelementptr inbounds %AstNode, ptr %pr_v, i32 0, i32 1
  %pr_sym = load i32, ptr %pr_sym_p, align 4
  %vidx = call i32 @module_find_var(ptr %mod, i32 %pr_sym)
  %vok = icmp sge i32 %vidx, 0
  br i1 %vok, label %ab_do_prime, label %fail_a

ab_do_prime:
  %is_peq = icmp eq i32 %op, 5
  br i1 %is_peq, label %ab_assign_eq, label %ab_chk_pin

ab_assign_eq:
  %p_sc_aeq = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_aeq = load i64, ptr %p_sc_aeq, align 8
  %v64 = sext i32 %vidx to i64
  %p_vt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  %vt = load ptr, ptr %p_vt, align 8
  %vtp = getelementptr inbounds ptr, ptr %vt, i64 %v64
  %vty = load ptr, ptr %vtp, align 8
  %p_vo = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 9
  %vo = load ptr, ptr %p_vo, align 8
  %vop = getelementptr inbounds i64, ptr %vo, i64 %v64
  %voff = load i64, ptr %vop, align 8
  %rhs_v = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %bc1, ptr %vty, ptr %rhs_v)
  %vdst = call i64 @ac_emit_gep_off(ptr %cg, i64 %nr, i64 %voff)
  call void @ac_emit_store_val(ptr %cg, ptr %vty, i64 %vdst, ptr %rhs_v)
  store i64 %sc_aeq, ptr %p_sc_aeq, align 8
  call void @ac_run_cont(ptr %cg)
  ret void

ab_chk_pin:
  %is_pin = icmp eq i32 %op, 18
  br i1 %is_pin, label %ab_assign_in, label %a_guard

ab_assign_in:
  %p_sc_pin = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_pin = load i64, ptr %p_sc_pin, align 8
  %pin_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %bc1, ptr null, ptr %pin_set)
  %pin_sv = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %sb)
  call void @ac_emit_memcpy(ptr %cg, i64 %pin_sv, i64 %nr, i64 %sb)
  %pin_ctx = alloca %ActIterCtx, align 8
  store ptr %scope, ptr %pin_ctx, align 8
  %pc3 = getelementptr inbounds %ActIterCtx, ptr %pin_ctx, i32 0, i32 3
  store i32 %vidx, ptr %pc3, align 4
  %pc4 = getelementptr inbounds %ActIterCtx, ptr %pin_ctx, i32 0, i32 4
  store i64 %pin_sv, ptr %pc4, align 8
  call void @ac_iter_set(ptr %cg, ptr %pin_set, ptr @ac_iter_act_cb, ptr %pin_ctx)
  store i64 %sc_pin, ptr %p_sc_pin, align 8
  ret void

chk_if:
  ; 4. AST_IF (14): IF cond THEN A ELSE B
  %is_if = icmp eq i32 %k, 14
  br i1 %is_if, label %a_if, label %chk_let

a_if:
  %if_c0_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %if_c1_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %if_c2_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %if_c0 = load ptr, ptr %if_c0_p, align 8
  %if_c1 = load ptr, ptr %if_c1_p, align 8
  %if_c2 = load ptr, ptr %if_c2_p, align 8
  %if_cv = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %if_c0, ptr null, ptr %if_cv)
  %if_ck = load i32, ptr %if_cv, align 4
  %if_is_c = icmp eq i32 %if_ck, 1
  br i1 %if_is_c, label %a_if_const, label %a_if_dyn

a_if_const:
  %ifc_vp = getelementptr inbounds %CgVal, ptr %if_cv, i32 0, i32 4
  %ifc_v = load ptr, ptr %ifc_vp, align 8
  %ifc_ap = getelementptr inbounds %Val, ptr %ifc_v, i32 0, i32 3
  %ifc_a = load i64, ptr %ifc_ap, align 8
  %ifc_t = icmp ne i64 %ifc_a, 0
  %if_br = select i1 %ifc_t, ptr %if_c1, ptr %if_c2
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %if_br)
  ret void

a_if_dyn:
  %p_sc_if = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %if_cr = call i64 @ac_val_to_i64(ptr %cg, ptr %if_cv, ptr null)
  %sc_if_sv = load i64, ptr %p_sc_if, align 8
  %l_th = call i64 @ac_new_lbl(ptr %cg)
  %l_el = call i64 @ac_new_lbl(ptr %cg)
  %l_mg = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %if_cr, i64 %l_th, i64 %l_el)
  call void @ac_lbl_def(ptr %cg, i64 %l_th)
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %if_c1)
  call void @ac_emit_br(ptr %cg, i64 %l_mg)
  store i64 %sc_if_sv, ptr %p_sc_if, align 8
  call void @ac_lbl_def(ptr %cg, i64 %l_el)
  call void @ac_compile_action(ptr %cg, ptr %scope, ptr %if_c2)
  call void @ac_emit_br(ptr %cg, i64 %l_mg)
  store i64 %sc_if_sv, ptr %p_sc_if, align 8
  call void @ac_lbl_def(ptr %cg, i64 %l_mg)
  ret void

chk_let:
  ; 5. AST_LET (17)
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %a_let, label %chk_quant

a_let:
  %lt_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %lt_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lt_bd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lt_it = load ptr, ptr %lt_it_p, align 8
  %lt_cn = load i64, ptr %lt_cn_p, align 8
  %lt_bd = load ptr, ptr %lt_bd_p, align 8
  br label %alt_loop

alt_loop:
  %lti = phi i64 [ 0, %a_let ], [ %lti1, %alt_next ]
  %lt_sc = phi ptr [ %scope, %a_let ], [ %lnb, %alt_next ]
  %ltd = icmp sge i64 %lti, %lt_cn
  br i1 %ltd, label %alt_body, label %alt_def

alt_def:
  %ldp = getelementptr inbounds ptr, ptr %lt_it, i64 %lti
  %ldef = load ptr, ptr %ldp, align 8
  %lsym_p = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 1
  %lsym = load i32, ptr %lsym_p, align 4
  %lpc_p = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 9
  %lpc = load i64, ptr %lpc_p, align 8
  %lnb = call ptr @arena_alloc(ptr %ar, i64 40)
  store i32 %lsym, ptr %lnb, align 4
  %lnb2 = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 2
  store ptr %lt_sc, ptr %lnb2, align 8
  %is_l0 = icmp eq i64 %lpc, 0
  br i1 %is_l0, label %alt_val_def, label %alt_op_def

alt_val_def:
  %lval = call ptr @arena_alloc(ptr %ar, i64 40)
  %lrhs_p = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 5
  %lrhs = load ptr, ptr %lrhs_p, align 8
  call void @ac_compile_expr(ptr %cg, ptr %lt_sc, ptr %lrhs, ptr null, ptr %lval)
  %lnb1a = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 1
  store i32 0, ptr %lnb1a, align 4
  %lnb3a = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 3
  store ptr %lval, ptr %lnb3a, align 8
  br label %alt_next

alt_op_def:
  %lnb1b = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 1
  store i32 1, ptr %lnb1b, align 4
  %lnb3b = getelementptr inbounds %CgBind, ptr %lnb, i32 0, i32 3
  store ptr %ldef, ptr %lnb3b, align 8
  br label %alt_next

alt_next:
  %lti1 = add i64 %lti, 1
  br label %alt_loop

alt_body:
  call void @ac_compile_action(ptr %cg, ptr %lt_sc, ptr %lt_bd)
  ret void

chk_quant:
  ; 6. AST_QUANT (20) with QUANT_EXISTS (2): \E x \in S : Action
  %is_q = icmp eq i32 %k, 20
  %is_ex = icmp eq i32 %op, 2
  %is_qex = and i1 %is_q, %is_ex
  br i1 %is_qex, label %a_exists, label %chk_id_act

a_exists:
  %ex_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ex_cn = load i64, ptr %ex_cn_p, align 8
  %ex_cn1 = icmp eq i64 %ex_cn, 1
  br i1 %ex_cn1, label %a_exists2, label %fail_a
a_exists2:
  %p_sc_ex = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  %sc_ex = load i64, ptr %p_sc_ex, align 8
  %ex_bd_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ex_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ex_bd = load ptr, ptr %ex_bd_p, align 8
  %ex_it = load ptr, ptr %ex_it_p, align 8
  %ex_itnn = icmp ne ptr %ex_it, null
  br i1 %ex_itnn, label %a_exists3, label %fail_a
a_exists3:
  %ex_bnd = load ptr, ptr %ex_it, align 8
  %ex_bnn = icmp ne ptr %ex_bnd, null
  br i1 %ex_bnn, label %a_exists4, label %fail_a
a_exists4:
  %ex_bfp = getelementptr inbounds %AstNode, ptr %ex_bnd, i32 0, i32 3
  %ex_bf = load i32, ptr %ex_bfp, align 4
  %ex_tb = and i32 %ex_bf, 8
  %ex_vcp = getelementptr inbounds %AstNode, ptr %ex_bnd, i32 0, i32 9
  %ex_vc = load i64, ptr %ex_vcp, align 8
  %ex_dom_p = getelementptr inbounds %AstNode, ptr %ex_bnd, i32 0, i32 5
  %ex_dom = load ptr, ptr %ex_dom_p, align 8
  %ex_ok1 = icmp eq i32 %ex_tb, 0
  %ex_ok2 = icmp sle i64 %ex_vc, 1
  %ex_ok3 = icmp ne ptr %ex_dom, null
  %ex_ok12 = and i1 %ex_ok1, %ex_ok2
  %ex_ok = and i1 %ex_ok12, %ex_ok3
  br i1 %ex_ok, label %a_exists5, label %fail_a
a_exists5:
  %ex_sym_p = getelementptr inbounds %AstNode, ptr %ex_bnd, i32 0, i32 1
  %ex_sym = load i32, ptr %ex_sym_p, align 4
  %ex_set = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %ex_dom, ptr null, ptr %ex_set)
  %ex_sv = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %sb)
  call void @ac_emit_memcpy(ptr %cg, i64 %ex_sv, i64 %nr, i64 %sb)
  %ex_ctx = alloca %ActIterCtx, align 8
  store ptr %scope, ptr %ex_ctx, align 8
  %ec1 = getelementptr inbounds %ActIterCtx, ptr %ex_ctx, i32 0, i32 1
  store ptr %ex_bd, ptr %ec1, align 8
  %ec2 = getelementptr inbounds %ActIterCtx, ptr %ex_ctx, i32 0, i32 2
  store i32 %ex_sym, ptr %ec2, align 4
  %ec3 = getelementptr inbounds %ActIterCtx, ptr %ex_ctx, i32 0, i32 3
  store i32 -1, ptr %ec3, align 4
  %ec4 = getelementptr inbounds %ActIterCtx, ptr %ex_ctx, i32 0, i32 4
  store i64 %ex_sv, ptr %ec4, align 8
  call void @ac_iter_set(ptr %cg, ptr %ex_set, ptr @ac_iter_act_cb, ptr %ex_ctx)
  store i64 %sc_ex, ptr %p_sc_ex, align 8
  ret void

chk_id_act:
  ; 7. AST_IDENT (4) -> 0-arg action operator if it contains primes/UNCHANGED
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %a_ident, label %chk_call_act

a_ident:
  %id_is_a = call i32 @ac_is_action_node(ptr %mod, ptr %node, i32 0)
  %id_act = icmp ne i32 %id_is_a, 0
  br i1 %id_act, label %a_ident_inline, label %a_guard

a_ident_inline:
  %iod = call ptr @module_find_op(ptr %mod, i32 %op)
  %iok = icmp ne ptr %iod, null
  br i1 %iok, label %a_id_go, label %a_guard
a_id_go:
  %iob_p = getelementptr inbounds %AstNode, ptr %iod, i32 0, i32 5
  %iob = load ptr, ptr %iob_p, align 8
  call void @ac_compile_action(ptr %cg, ptr null, ptr %iob)
  ret void

chk_call_act:
  ; 8. AST_CALL (40) -> action operator call if it contains primes/UNCHANGED
  %is_cl = icmp eq i32 %k, 40
  br i1 %is_cl, label %a_call, label %a_guard

a_call:
  %cl_is_a = call i32 @ac_is_action_node(ptr %mod, ptr %node, i32 0)
  %cl_act = icmp ne i32 %cl_is_a, 0
  br i1 %cl_act, label %a_call_inline, label %a_guard

a_call_inline:
  %cod = call ptr @module_find_op(ptr %mod, i32 %op)
  %cok = icmp ne ptr %cod, null
  br i1 %cok, label %a_call_go, label %a_guard

a_call_go:
  %p_rd = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 18
  %rd = load i32, ptr %p_rd, align 4
  %td = icmp sgt i32 %rd, 48
  br i1 %td, label %fail_a, label %a_call_bind

a_call_bind:
  %ca_it_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ca_cn_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ca_args = load ptr, ptr %ca_it_p, align 8
  %ca_nargs = load i64, ptr %ca_cn_p, align 8
  %co_par_p = getelementptr inbounds %AstNode, ptr %cod, i32 0, i32 8
  %co_pars = load ptr, ptr %co_par_p, align 8
  %co_bd_p = getelementptr inbounds %AstNode, ptr %cod, i32 0, i32 5
  %co_bd = load ptr, ptr %co_bd_p, align 8
  %cab = mul i64 %ca_nargs, 32
  %cavals = call ptr @arena_alloc(ptr %ar, i64 %cab)
  br label %ac_ev_loop

ac_ev_loop:
  %aci = phi i64 [ 0, %a_call_bind ], [ %aci1, %ac_ev_body ]
  %acd = icmp sge i64 %aci, %ca_nargs
  br i1 %acd, label %ac_pb_init, label %ac_ev_body

ac_ev_body:
  %canp = getelementptr inbounds ptr, ptr %ca_args, i64 %aci
  %can = load ptr, ptr %canp, align 8
  %cavp = getelementptr inbounds %CgVal, ptr %cavals, i64 %aci
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %can, ptr null, ptr %cavp)
  %aci1 = add i64 %aci, 1
  br label %ac_ev_loop

ac_pb_init:
  br label %ac_pb_loop

ac_pb_loop:
  %abi = phi i64 [ 0, %ac_pb_init ], [ %abi1, %ac_pb_body ]
  %asc = phi ptr [ %scope, %ac_pb_init ], [ %anb, %ac_pb_body ]
  %abd = icmp sge i64 %abi, %ca_nargs
  br i1 %abd, label %ac_run_body, label %ac_pb_body

ac_pb_body:
  %apsp = getelementptr inbounds i32, ptr %co_pars, i64 %abi
  %apsym = load i32, ptr %apsp, align 4
  %cavp2 = getelementptr inbounds %CgVal, ptr %cavals, i64 %abi
  %anb = call ptr @arena_alloc(ptr %ar, i64 40)
  store i32 %apsym, ptr %anb, align 4
  %anb1 = getelementptr inbounds %CgBind, ptr %anb, i32 0, i32 1
  store i32 0, ptr %anb1, align 4
  %anb2 = getelementptr inbounds %CgBind, ptr %anb, i32 0, i32 2
  store ptr %asc, ptr %anb2, align 8
  %anb3 = getelementptr inbounds %CgBind, ptr %anb, i32 0, i32 3
  store ptr %cavp2, ptr %anb3, align 8
  %abi1 = add i64 %abi, 1
  br label %ac_pb_loop

ac_run_body:
  %rd1 = add i32 %rd, 1
  store i32 %rd1, ptr %p_rd, align 4
  call void @ac_compile_action(ptr %cg, ptr %asc, ptr %co_bd)
  store i32 %rd, ptr %p_rd, align 4
  ret void

; 9. Default: boolean guard expression!
a_guard:
  %ag_wr = call i64 @ac_ast_var_writes(ptr %mod, ptr %node, i32 0)
  %ag_has_wr = icmp ne i64 %ag_wr, 0
  br i1 %ag_has_wr, label %fail_a, label %a_guard_ok

a_guard_ok:
  %gv = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr %scope, ptr %node, ptr null, ptr %gv)
  %gk = load i32, ptr %gv, align 4
  %g_is_c = icmp eq i32 %gk, 1
  br i1 %g_is_c, label %ag_const, label %ag_dyn

ag_const:
  %gc_vp = getelementptr inbounds %CgVal, ptr %gv, i32 0, i32 4
  %gc_v = load ptr, ptr %gc_vp, align 8
  %gc_ap = getelementptr inbounds %Val, ptr %gc_v, i32 0, i32 3
  %gc_a = load i64, ptr %gc_ap, align 8
  %gc_t = icmp ne i64 %gc_a, 0
  br i1 %gc_t, label %ag_const_pass, label %ret_end
ag_const_pass:
  call void @ac_run_cont(ptr %cg)
  ret void

ag_dyn:
  %gr = call i64 @ac_val_to_i64(ptr %cg, ptr %gv, ptr null)
  %l_pass = call i64 @ac_new_lbl(ptr %cg)
  %l_skip = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %gr, i64 %l_pass, i64 %l_skip)
  call void @ac_lbl_def(ptr %cg, i64 %l_pass)
  call void @ac_run_cont(ptr %cg)
  call void @ac_emit_br(ptr %cg, i64 %l_skip)
  call void @ac_lbl_def(ptr %cg, i64 %l_skip)
  ret void
}

; =============================================================================
; Part 6: Hash + Symmetry Canonicalizer, Invariants, Init States, & Top-Level
; =============================================================================
@.s_decl_dm = private unnamed_addr constant [259 x i8] c"define internal void @aot_set_dirty_mask(ptr %ctx, i64 %m) alwaysinline {\0A  %p = getelementptr inbounds i8, ptr %ctx, i64 112\0A  store i64 %m, ptr %p, align 8\0A  ret void\0A}\0Adeclare void @aot_bfs_flush_front(ptr)\0Adeclare void @aot_bfs_report_inv(ptr, i32, ptr)\0A\00"
@.s_decl_pr1= private unnamed_addr constant [107 x i8] c"declare void @io_write_cstr(i32, ptr)\0Adeclare void @io_write_i64(i32, i64)\0Adeclare void @io_write_nl(i32)\0A\00"
@.s_decl_pr2= private unnamed_addr constant [110 x i8] c"declare void @aot_print_var_hdr(ptr)\0Adeclare void @aot_print_bool(i64)\0Adeclare void @aot_print_hex(ptr, i64)\0A\00"
@.s_mod_g1  = private unnamed_addr constant [12 x i8]  c"@AOT_MOD_N_\00"
@.s_mod_unk = private unnamed_addr constant [50 x i8]  c"@AOT_MOD_UNK = private constant [2 x i8] c\22?\5C00\22\0A\00"
@.s_mod_fn1 = private unnamed_addr constant [55 x i8]  c"define internal ptr @aot_model_name(i64 %id) {\0Aentry:\0A\00"
@.s_mod_sw1 = private unnamed_addr constant [32 x i8]  c"  switch i64 %id, label %unk [\0A\00"
@.s_mod_sw2 = private unnamed_addr constant [9 x i8]   c"    i64 \00"
@.s_mod_sw3 = private unnamed_addr constant [12 x i8]  c", label %mn\00"
@.s_mod_sw4 = private unnamed_addr constant [33 x i8]  c"  ]\0Aunk:\0A  ret ptr @AOT_MOD_UNK\0A\00"
@.s_mod_ret1= private unnamed_addr constant [3 x i8]   c"mn\00"
@.s_mod_ret2= private unnamed_addr constant [24 x i8]  c":\0A  ret ptr @AOT_MOD_N_\00"
@.s_var_g1  = private unnamed_addr constant [12 x i8]  c"@AOT_VAR_N_\00"
@.s_pst_fn1 = private unnamed_addr constant [49 x i8]  c"define void @aot_print_state(ptr %cur) {\0Aentry:\0A\00"
@.s_pst_vh  = private unnamed_addr constant [47 x i8]  c"  call void @aot_print_var_hdr(ptr @AOT_VAR_N_\00"
@.s_pst_i64 = private unnamed_addr constant [38 x i8]  c"  call void @io_write_i64(i32 1, i64 \00"
@.s_pst_bl  = private unnamed_addr constant [33 x i8]  c"  call void @aot_print_bool(i64 \00"
@.s_pst_mn1 = private unnamed_addr constant [33 x i8]  c" = call ptr @aot_model_name(i64 \00"
@.s_pst_cs  = private unnamed_addr constant [39 x i8]  c"  call void @io_write_cstr(i32 1, ptr \00"
@.s_pst_hx1 = private unnamed_addr constant [32 x i8]  c"  call void @aot_print_hex(ptr \00"
@.s_pst_nl  = private unnamed_addr constant [33 x i8]  c"  call void @io_write_nl(i32 1)\0A\00"
@.s_mod_hdr = private unnamed_addr constant [372 x i8] c"; IronTLA AOT-Compiled Native CPU Model Checker\0A\0Adeclare void @aot_bfs_emit(ptr, ptr)\0Adeclare void @aot_runtime_err(i32)\0Adeclare {i64, i1} @llvm.smul.with.overflow.i64(i64, i64)\0Adeclare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\0Adeclare i64 @llvm.ctpop.i64(i64)\0Adeclare i64 @llvm.cttz.i64(i64, i1)\0Adeclare i64 @llvm.ctlz.i64(i64, i1)\0A\0A@AOT_STATE_BYTES = constant i64 \00"
@.s_chk_dl  = private unnamed_addr constant [37 x i8]  c"\0A@AOT_CHECK_DEADLOCK = constant i32 \00"
@.s_has_sym = private unnamed_addr constant [35 x i8]  c"\0A@AOT_HAS_SYMMETRY = constant i32 \00"
@.s_dcap    = private unnamed_addr constant [32 x i8]  c"\0A@AOT_DENSE_CAP = constant i64 \00"
@.s_didx1   = private unnamed_addr constant [61 x i8]  c"define i64 @aot_dense_index(ptr %cur) alwaysinline {\0Aentry:\0A\00"
@.s_didx_m1 = private unnamed_addr constant [17 x i8]  c"  ret i64 -1\0A}\0A\0A\00"
@.s_didx_oob = private unnamed_addr constant [25 x i8] c"dense_oob:\0A  ret i64 -1\0A\00"
@.s_didx_cmp = private unnamed_addr constant [14 x i8] c"icmp uge i64 \00"
@.s_didx_br1 = private unnamed_addr constant [9 x i8]  c"  br i1 \00"
@.s_didx_br2 = private unnamed_addr constant [30 x i8] c", label %dense_oob, label %d_\00"
@.s_didx_lbl = private unnamed_addr constant [3 x i8]  c"d_\00"
@.s_colon_nl = private unnamed_addr constant [3 x i8]  c":\0A\00"
@.s_icnt    = private unnamed_addr constant [32 x i8]  c"@AOT_INIT_COUNT = constant i64 \00"
@.s_ists1   = private unnamed_addr constant [30 x i8]  c"@AOT_INIT_STATES = constant [\00"
@.s_ists_z  = private unnamed_addr constant [54 x i8]  c"@AOT_INIT_STATES = constant [0 x i8] zeroinitializer\0A\00"
@.s_eib1    = private unnamed_addr constant [95 x i8]  c"  %n = load i64, ptr @AOT_INIT_COUNT, align 8\0A  %sb = load i64, ptr @AOT_STATE_BYTES, align 8\0A\00"
@.s_eib2    = private unnamed_addr constant [118 x i8] c"  br label %l\0Al:\0A  %i = phi i64 [ 0, %entry ], [ %i1, %b ]\0A  %d = icmp sge i64 %i, %n\0A  br i1 %d, label %e, label %b\0A\00"
@.s_eib3    = private unnamed_addr constant [173 x i8] c"b:\0A  %o = mul i64 %i, %sb\0A  %p = getelementptr inbounds i8, ptr @AOT_INIT_STATES, i64 %o\0A  call void @aot_bfs_emit(ptr %ctx, ptr %p)\0A  %i1 = add i64 %i, 1\0A  br label %l\0Ae:\0A\00"
@.s_init_g1 = private unnamed_addr constant [17 x i8]  c"@AOT_INIT_STATE_\00"
@.s_init_g2 = private unnamed_addr constant [22 x i8]  c" = private constant [\00"
@.s_init_g3 = private unnamed_addr constant [10 x i8]  c" x i8] c\22\00"
@.s_init_g4 = private unnamed_addr constant [3 x i8]   c"\22\0A\00"
@.s_emit_in1= private unnamed_addr constant [48 x i8]  c"\0Adefine void @aot_emit_init(ptr %ctx) {\0Aentry:\0A\00"
@.s_emit_in2= private unnamed_addr constant [57 x i8]  c"  call void @aot_bfs_emit(ptr %ctx, ptr @AOT_INIT_STATE_\00"
@.s_ret_v   = private unnamed_addr constant [15 x i8]  c"  ret void\0A}\0A\0A\00"

@.s_hraw1   = private unnamed_addr constant [66 x i8]  c"define internal i64 @aot_hash_raw(ptr %st) alwaysinline {\0Aentry:\0A\00"
@.s_hraw_s0 = private unnamed_addr constant [41 x i8]  c"  %h0 = add i64 0, -7046029254386353131\0A\00"
@.s_h_ret   = private unnamed_addr constant [11 x i8]  c"  ret i64 \00"
@.s_rbrace  = private unnamed_addr constant [5 x i8]   c"\0A}\0A\0A\00"
@.s_hstate1 = private unnamed_addr constant [60 x i8]  c"define i64 @aot_hash_state(ptr %cur) alwaysinline {\0Aentry:\0A\00"
@.s_hcall1  = private unnamed_addr constant [28 x i8]  c"call i64 @aot_hash_raw(ptr \00"
@.s_ult_min = private unnamed_addr constant [14 x i8]  c"icmp ult i64 \00"

@.s_inv_g1  = private unnamed_addr constant [12 x i8]  c"@AOT_INV_N_\00"
@.s_inv_g2  = private unnamed_addr constant [6 x i8]   c"\5C00\22\0A\00"
@.s_inv_unk = private unnamed_addr constant [56 x i8]  c"@AOT_INV_UNK = private constant [8 x i8] c\22Unknown\5C00\22\0A\00"
@.s_inv_fn1 = private unnamed_addr constant [45 x i8]  c"define ptr @aot_inv_name(i32 %idx) {\0Aentry:\0A\00"
@.s_inv_sw1 = private unnamed_addr constant [33 x i8]  c"  switch i32 %idx, label %unk [\0A\00"
@.s_inv_sw2 = private unnamed_addr constant [9 x i8]   c"    i32 \00"
@.s_inv_sw3 = private unnamed_addr constant [12 x i8]  c", label %in\00"
@.s_inv_sw4 = private unnamed_addr constant [33 x i8]  c"  ]\0Aunk:\0A  ret ptr @AOT_INV_UNK\0A\00"
@.s_inv_ret1= private unnamed_addr constant [3 x i8]   c"in\00"
@.s_inv_ret2= private unnamed_addr constant [24 x i8]  c":\0A  ret ptr @AOT_INV_N_\00"
@.s_chk_inv1= private unnamed_addr constant [81 x i8]  c"define i32 @aot_check_invariants_mask(ptr %cur, i64 %dmask) inlinehint {\0Aentry:\0A\00"
@.s_chk_wrp = private unnamed_addr constant [130 x i8] c"define i32 @aot_check_invariants(ptr %cur) {\0Aentry:\0A  %r = call i32 @aot_check_invariants_mask(ptr %cur, i64 -1)\0A  ret i32 %r\0A}\0A\0A\00"
@.s_and_dm  = private unnamed_addr constant [20 x i8]  c" = and i64 %dmask, \00"
@.s_dm_call1= private unnamed_addr constant [47 x i8]  c"  call void @aot_set_dirty_mask(ptr %ctx, i64 \00"
@.s_ret_i32 = private unnamed_addr constant [11 x i8]  c"  ret i32 \00"

@.s_exp_fn1 = private unnamed_addr constant [71 x i8]  c"define void @aot_expand_state(ptr %cur, ptr %ctx) inlinehint {\0Aentry:\0A\00"
@.s_emit_slow = private unnamed_addr constant [132 x i8] c"define internal void @aot_emit_fast(ptr %ctx, ptr %nxt) alwaysinline {\0A  call void @aot_bfs_emit(ptr %ctx, ptr %nxt)\0A  ret void\0A}\0A\0A\00"
@.s_emit_dense = private unnamed_addr constant [2294 x i8] c"define internal void @aot_emit_fast(ptr %ctx, ptr %nxt) alwaysinline {\0Aentry:\0A  %p_fm = getelementptr inbounds i8, ptr %ctx, i64 76\0A  %fm = load i32, ptr %p_fm, align 4\0A  %is_d = icmp eq i32 %fm, 6\0A  br i1 %is_d, label %fast, label %slow\0Aslow:\0A  call void @aot_bfs_emit(ptr %ctx, ptr %nxt)\0A  ret void\0Afast:\0A  %p_hs = getelementptr inbounds i8, ptr %ctx, i64 72\0A  store i32 1, ptr %p_hs, align 4\0A  %p_gen = getelementptr inbounds i8, ptr %ctx, i64 48\0A  %g0 = load i64, ptr %p_gen, align 8\0A  %g1 = add i64 %g0, 1\0A  store i64 %g1, ptr %p_gen, align 8\0A  %didx = call i64 @aot_dense_index(ptr %nxt)\0A  %oob = icmp slt i64 %didx, 0\0A  br i1 %oob, label %is_new, label %probe\0Aprobe:\0A  %wi = lshr i64 %didx, 6\0A  %bi = and i64 %didx, 63\0A  %bm = shl i64 1, %bi\0A  %p_tbl = getelementptr inbounds i8, ptr %ctx, i64 8\0A  %tbl = load ptr, ptr %p_tbl, align 8\0A  %wp = getelementptr inbounds i64, ptr %tbl, i64 %wi\0A  %cur = load atomic i64, ptr %wp monotonic, align 8\0A  %hit = and i64 %cur, %bm\0A  %dup = icmp ne i64 %hit, 0\0A  br i1 %dup, label %done, label %try_set\0Atry_set:\0A  %old = atomicrmw or ptr %wp, i64 %bm monotonic, align 8\0A  %was = and i64 %old, %bm\0A  %won = icmp eq i64 %was, 0\0A  br i1 %won, label %is_new, label %done\0Ais_new:\0A  %p_dist = getelementptr inbounds i8, ptr %ctx, i64 56\0A  %d0 = load i64, ptr %p_dist, align 8\0A  %d1 = add i64 %d0, 1\0A  store i64 %d1, ptr %p_dist, align 8\0A  %p_dm = getelementptr inbounds i8, ptr %ctx, i64 112\0A  %dm = load i64, ptr %p_dm, align 8\0A  %irc = call i32 @aot_check_invariants_mask(ptr %nxt, i64 %dm)\0A  %iok = icmp eq i32 %irc, 0\0A  br i1 %iok, label %push, label %viol\0Aviol:\0A  call void @aot_bfs_report_inv(ptr %ctx, i32 %irc, ptr %nxt)\0A  ret void\0Apush:\0A  %sb = load i64, ptr @AOT_STATE_BYTES, align 8\0A  %p_cnt = getelementptr inbounds i8, ptr %ctx, i64 40\0A  %cnt = load i64, ptr %p_cnt, align 8\0A  %p_lb = getelementptr inbounds i8, ptr %ctx, i64 32\0A  %lb = load ptr, ptr %p_lb, align 8\0A  %off = mul i64 %cnt, %sb\0A  %dst = getelementptr inbounds i8, ptr %lb, i64 %off\0A  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %nxt, i64 %sb, i1 false)\0A  %cnt1 = add i64 %cnt, 1\0A  store i64 %cnt1, ptr %p_cnt, align 8\0A  %full = icmp sge i64 %cnt1, 256\0A  br i1 %full, label %flush, label %done\0Aflush:\0A  call void @aot_bfs_flush_front(ptr %ctx)\0A  ret void\0Adone:\0A  ret void\0A}\0A\0A\00"
@.s_exp_batch = private unnamed_addr constant [440 x i8] c"\0Adefine void @aot_expand_batch(ptr noalias %fr, i64 %s, i64 %e, ptr noalias %ctx) {\0Aentry:\0A  %sb = load i64, ptr @AOT_STATE_BYTES, align 8\0A  br label %l\0Al:\0A  %i = phi i64 [ %s, %entry ], [ %i1, %b ]\0A  %d = icmp sge i64 %i, %e\0A  br i1 %d, label %done, label %b\0Ab:\0A  %o = mul i64 %i, %sb\0A  %p = getelementptr inbounds i8, ptr %fr, i64 %o\0A  call void @aot_expand_state(ptr %p, ptr %ctx)\0A  %i1 = add i64 %i, 1\0A  br label %l\0Adone:\0A  ret void\0A}\0A\00"
@.s_exp_nxt1= private unnamed_addr constant [18 x i8]  c"  %nxt = alloca [\00"
@.s_exp_nxt2= private unnamed_addr constant [17 x i8]  c" x i8], align 8\0A\00"

; Static read-set bitmask of state variables (bits 0..63) referenced by an AST expression.
; Returns -1 if depth > 12 or module has > 64 variables (conservative: always check).
define internal i1 @ac_ast_has_trap(ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %k15 = icmp eq i32 %k, 15
  %k21 = icmp eq i32 %k, 21
  %k36 = icmp eq i32 %k, 36
  %k1521 = or i1 %k15, %k21
  %is_t = or i1 %k1521, %k36
  br i1 %is_t, label %ret_yes, label %rec
rec:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @ac_ast_has_trap(ptr %c0, i32 %d1)
  br i1 %r0, label %ret_yes, label %rec1
rec1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @ac_ast_has_trap(ptr %c1, i32 %d1)
  br i1 %r1, label %ret_yes, label %rec2
rec2:
  %k14 = icmp eq i32 %k, 14
  br i1 %k14, label %do_c2, label %rec_it
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @ac_ast_has_trap(ptr %c2, i32 %d1)
  br i1 %r2, label %ret_yes, label %rec_it
rec_it:
  switch i32 %k, label %ret_no [
    i32 12, label %it_go
    i32 13, label %it_go
    i32 17, label %it_go
    i32 20, label %it_go
    i32 23, label %it_go
    i32 26, label %it_go
    i32 30, label %it_go
    i32 31, label %it_go
    i32 34, label %it_go
    i32 37, label %it_go
    i32 38, label %it_go
    i32 40, label %it_go
  ]
it_go:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %it = load ptr, ptr %ip, align 8
  %cn = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %it, null
  %ok2 = icmp sgt i64 %cn, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %it_l, label %ret_no
it_l:
  %i = phi i64 [ 0, %it_go ], [ %ni, %it_n ]
  %sp = getelementptr inbounds ptr, ptr %it, i64 %i
  %ch = load ptr, ptr %sp, align 8
  %ri = call i1 @ac_ast_has_trap(ptr %ch, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_n
it_n:
  %ni = add i64 %i, 1
  %more = icmp slt i64 %ni, %cn
  br i1 %more, label %it_l, label %ret_no
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i1 @ac_is_pure_var_target(ptr %mod, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 16
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_tup
do_id:
  %opp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %opp, align 4
  %vi = call i32 @module_find_var(ptr %mod, i32 %sym)
  %ok = icmp sge i32 %vi, 0
  ret i1 %ok
chk_tup:
  %is_tup = icmp eq i32 %k, 26
  br i1 %is_tup, label %do_tup, label %ret_no
do_tup:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %it = load ptr, ptr %ip, align 8
  %cn = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %it, null
  %ok2 = icmp sgt i64 %cn, 0
  %okt = and i1 %ok1, %ok2
  br i1 %okt, label %t_l, label %ret_no
t_l:
  %i = phi i64 [ 0, %do_tup ], [ %ni, %t_n ]
  %sp = getelementptr inbounds ptr, ptr %it, i64 %i
  %ch = load ptr, ptr %sp, align 8
  %d1 = add i32 %depth, 1
  %ri = call i1 @ac_is_pure_var_target(ptr %mod, ptr %ch, i32 %d1)
  br i1 %ri, label %t_n, label %ret_no
t_n:
  %ni = add i64 %i, 1
  %more = icmp slt i64 %ni, %cn
  br i1 %more, label %t_l, label %ret_yes
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i64 @ac_ast_var_reads(ptr %mod, ptr %node, i32 %depth) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret0, label %chk_dep
chk_dep:
  %too_deep = icmp sgt i32 %depth, 12
  br i1 %too_deep, label %ret_all, label %chk_nv
chk_nv:
  %nvp = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %nv = load i32, ptr %nvp, align 4
  %too_many = icmp sgt i32 %nv, 64
  br i1 %too_many, label %ret_all, label %dispatch
dispatch:
  %d1 = add i32 %depth, 1
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %kp, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_call
do_id:
  %sp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %sp, align 4
  %vi = call i32 @module_find_var(ptr %mod, i32 %sym)
  %is_v = icmp sge i32 %vi, 0
  br i1 %is_v, label %ret_bit, label %try_op0
ret_bit:
  %vi64 = zext i32 %vi to i64
  %bit = shl i64 1, %vi64
  ret i64 %bit
try_op0:
  %od = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has_od = icmp ne ptr %od, null
  br i1 %has_od, label %walk_od, label %ret0
walk_od:
  %odb_p = getelementptr inbounds %AstNode, ptr %od, i32 0, i32 5
  %odb = load ptr, ptr %odb_p, align 8
  %rm_od = call i64 @ac_ast_var_reads(ptr %mod, ptr %odb, i32 %d1)
  ret i64 %rm_od
chk_call:
  %is_mref = icmp eq i32 %k, 41
  br i1 %is_mref, label %ret_all, label %chk_call2
chk_call2:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %do_call, label %walk_children
do_call:
  %csp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %csp, align 4
  %cod = call ptr @module_find_op(ptr %mod, i32 %csym)
  %has_cod = icmp ne ptr %cod, null
  br i1 %has_cod, label %walk_cod, label %walk_children
walk_cod:
  %codb_p = getelementptr inbounds %AstNode, ptr %cod, i32 0, i32 5
  %codb = load ptr, ptr %codb_p, align 8
  %m_cod = call i64 @ac_ast_var_reads(ptr %mod, ptr %codb, i32 %d1)
  br label %walk_children_with
walk_children:
  br label %walk_children_with
walk_children_with:
  %m0 = phi i64 [ %m_cod, %walk_cod ], [ 0, %walk_children ]
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %r0 = call i64 @ac_ast_var_reads(ptr %mod, ptr %c0, i32 %d1)
  %r1 = call i64 @ac_ast_var_reads(ptr %mod, ptr %c1, i32 %d1)
  %has_c2 = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %want_c2 = or i1 %has_c2, %is_cs
  br i1 %want_c2, label %rd_c2, label %rd_no_c2
rd_c2:
  %c2 = load ptr, ptr %c2p, align 8
  %r2_v = call i64 @ac_ast_var_reads(ptr %mod, ptr %c2, i32 %d1)
  br label %rd_mrg_c2
rd_no_c2:
  br label %rd_mrg_c2
rd_mrg_c2:
  %r2 = phi i64 [ %r2_v, %rd_c2 ], [ 0, %rd_no_c2 ]
  %m1 = or i64 %m0, %r0
  %m2 = or i64 %m1, %r1
  %m3 = or i64 %m2, %r2
  ; Walk items[] for all AST kinds whose items are %AstNode* pointers:
  ; 12=AND_LIST, 13=OR_LIST, 15=CASE, 17=LET, 20=QUANT, 23=SET_ENUM,
  ; 26=TUPLE, 30=RECORD, 31=RECORD_SET, 34=FUNC_DEF, 36=FUNC_APP,
  ; 37=EXCEPT, 38=EXCEPT_SPEC, 40=CALL
  switch i32 %k, label %ret_m3 [
    i32 12, label %it_init
    i32 13, label %it_init
    i32 15, label %it_init
    i32 17, label %it_init
    i32 20, label %it_init
    i32 23, label %it_init
    i32 26, label %it_init
    i32 30, label %it_init
    i32 31, label %it_init
    i32 34, label %it_init
    i32 36, label %it_init
    i32 37, label %it_init
    i32 38, label %it_init
    i32 40, label %it_init
  ]
it_init:
  %itp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %its = load ptr, ptr %itp, align 8
  %cntp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %cntp, align 8
  %has_its = icmp ne ptr %its, null
  br i1 %has_its, label %it_loop, label %ret_m3
it_loop:
  %ii = phi i64 [ 0, %it_init ], [ %ii1, %it_body ]
  %acc = phi i64 [ %m3, %it_init ], [ %acc1, %it_body ]
  %done = icmp sge i64 %ii, %cnt
  br i1 %done, label %ret_acc, label %it_body
it_body:
  %ep = getelementptr inbounds ptr, ptr %its, i64 %ii
  %en = load ptr, ptr %ep, align 8
  %re = call i64 @ac_ast_var_reads(ptr %mod, ptr %en, i32 %d1)
  %acc1 = or i64 %acc, %re
  %ii1 = add i64 %ii, 1
  br label %it_loop
ret_acc:
  ret i64 %acc
ret_m3:
  ret i64 %m3
ret0:
  ret i64 0
ret_all:
  ret i64 -1
}

; Static write-set bitmask of primed state variables (bits 0..63) modified by an action AST.
; Returns -1 conservatively if depth > 12, nv > 64, or primed non-ident expression is seen.
define internal i64 @ac_ast_var_writes(ptr %mod, ptr %node, i32 %depth) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret0, label %chk_dep
chk_dep:
  %too_deep = icmp sgt i32 %depth, 12
  br i1 %too_deep, label %ret_all, label %chk_nv
chk_nv:
  %nvp = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %nv = load i32, ptr %nvp, align 4
  %too_many = icmp sgt i32 %nv, 64
  br i1 %too_many, label %ret_all, label %dispatch
dispatch:
  %d1 = add i32 %depth, 1
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %kp, align 4
  ; AST_PRIME (5): check if child0 is AST_IDENT
  %is_pr = icmp eq i32 %k, 5
  br i1 %is_pr, label %do_pr, label %chk_id
do_pr:
  %pc0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0 = load ptr, ptr %pc0p, align 8
  %pc0_nn = icmp ne ptr %pc0, null
  br i1 %pc0_nn, label %do_pr_chk, label %ret_all
do_pr_chk:
  %pk = load i32, ptr %pc0, align 4
  %pk_id = icmp eq i32 %pk, 4
  br i1 %pk_id, label %do_pr_var, label %ret_all
do_pr_var:
  %psp = getelementptr inbounds %AstNode, ptr %pc0, i32 0, i32 1
  %psym = load i32, ptr %psp, align 4
  %pvi = call i32 @module_find_var(ptr %mod, i32 %psym)
  %pis_v = icmp sge i32 %pvi, 0
  br i1 %pis_v, label %ret_pbit, label %ret_all
ret_pbit:
  %pvi64 = zext i32 %pvi to i64
  %pbit = shl i64 1, %pvi64
  ret i64 %pbit
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id_op, label %chk_call
do_id_op:
  %isp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %isp, align 4
  %iod = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_iod = icmp ne ptr %iod, null
  br i1 %has_iod, label %walk_iod, label %ret0
walk_iod:
  %iodb_p = getelementptr inbounds %AstNode, ptr %iod, i32 0, i32 5
  %iodb = load ptr, ptr %iodb_p, align 8
  %w_iod = call i64 @ac_ast_var_writes(ptr %mod, ptr %iodb, i32 %d1)
  ret i64 %w_iod
chk_call:
  %is_mref_w = icmp eq i32 %k, 41
  br i1 %is_mref_w, label %ret_all, label %chk_call2
chk_call2:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %do_call, label %walk_children
do_call:
  %csp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %csp, align 4
  %cod = call ptr @module_find_op(ptr %mod, i32 %csym)
  %has_cod = icmp ne ptr %cod, null
  br i1 %has_cod, label %walk_cod, label %walk_children
walk_cod:
  %codb_p = getelementptr inbounds %AstNode, ptr %cod, i32 0, i32 5
  %codb = load ptr, ptr %codb_p, align 8
  %m_cod = call i64 @ac_ast_var_writes(ptr %mod, ptr %codb, i32 %d1)
  br label %walk_children_with
walk_children:
  br label %walk_children_with
walk_children_with:
  %m0 = phi i64 [ %m_cod, %walk_cod ], [ 0, %walk_children ]
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %r0 = call i64 @ac_ast_var_writes(ptr %mod, ptr %c0, i32 %d1)
  %r1 = call i64 @ac_ast_var_writes(ptr %mod, ptr %c1, i32 %d1)
  %has_c2 = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %want_c2 = or i1 %has_c2, %is_cs
  br i1 %want_c2, label %wr_c2, label %wr_no_c2
wr_c2:
  %c2 = load ptr, ptr %c2p, align 8
  %r2_v = call i64 @ac_ast_var_writes(ptr %mod, ptr %c2, i32 %d1)
  br label %wr_mrg_c2
wr_no_c2:
  br label %wr_mrg_c2
wr_mrg_c2:
  %r2 = phi i64 [ %r2_v, %wr_c2 ], [ 0, %wr_no_c2 ]
  %m1 = or i64 %m0, %r0
  %m2 = or i64 %m1, %r1
  %m3 = or i64 %m2, %r2
  ; Walk items[] for all AST kinds whose items are %AstNode* pointers
  switch i32 %k, label %ret_m3 [
    i32 12, label %it_init
    i32 13, label %it_init
    i32 15, label %it_init
    i32 17, label %it_init
    i32 20, label %it_init
    i32 23, label %it_init
    i32 26, label %it_init
    i32 30, label %it_init
    i32 31, label %it_init
    i32 34, label %it_init
    i32 36, label %it_init
    i32 37, label %it_init
    i32 38, label %it_init
    i32 40, label %it_init
  ]
it_init:
  %itp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %its = load ptr, ptr %itp, align 8
  %cntp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %cntp, align 8
  %has_its = icmp ne ptr %its, null
  br i1 %has_its, label %it_loop, label %ret_m3
it_loop:
  %ii = phi i64 [ 0, %it_init ], [ %ii1, %it_body ]
  %acc = phi i64 [ %m3, %it_init ], [ %acc1, %it_body ]
  %done = icmp sge i64 %ii, %cnt
  br i1 %done, label %ret_acc, label %it_body
it_body:
  %ep = getelementptr inbounds ptr, ptr %its, i64 %ii
  %en = load ptr, ptr %ep, align 8
  %re = call i64 @ac_ast_var_writes(ptr %mod, ptr %en, i32 %d1)
  %acc1 = or i64 %acc, %re
  %ii1 = add i64 %ii, 1
  br label %it_loop
ret_acc:
  ret i64 %acc
ret_m3:
  ret i64 %m3
ret0:
  ret i64 0
ret_all:
  ret i64 -1
}

; Static check: does %AotType contain any model value / model-indexed key?
; Symmetry-invariant variables (returns false) are skipped on every permutation!
define internal i1 @ac_type_has_model(ptr %ty) {
entry:
  %is_null = icmp eq ptr %ty, null
  br i1 %is_null, label %ret_f, label %chk
chk:
  %k = load i32, ptr %ty, align 4
  %is_m = icmp eq i32 %k, 3
  br i1 %is_m, label %ret_t, label %chk_bs
chk_bs:
  ; TY_BITSET (4): keys (field 6) != null means model domain
  %is_bs = icmp eq i32 %k, 4
  br i1 %is_bs, label %do_bs, label %chk_rec
do_bs:
  %kp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %kv = load ptr, ptr %kp, align 8
  %k_nn = icmp ne ptr %kv, null
  ret i1 %k_nn
chk_rec:
  ; TY_RECORD (5): sub (field 5) is %AotField[] of length count (field 7)
  %is_rec = icmp eq i32 %k, 5
  br i1 %is_rec, label %do_rec, label %chk_fn
do_rec:
  %fnp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %fn = load i64, ptr %fnp, align 8
  %fap = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %farr = load ptr, ptr %fap, align 8
  br label %rloop
rloop:
  %ri = phi i64 [ 0, %do_rec ], [ %ri1, %rnext ]
  %rd = icmp sge i64 %ri, %fn
  br i1 %rd, label %ret_f, label %rbody
rbody:
  %rfp = getelementptr inbounds %AotField, ptr %farr, i64 %ri, i32 2
  %rft = load ptr, ptr %rfp, align 8
  %rh = call i1 @ac_type_has_model(ptr %rft)
  br i1 %rh, label %ret_t, label %rnext
rnext:
  %ri1 = add i64 %ri, 1
  br label %rloop
chk_fn:
  ; TY_FUNC (6) / TY_DYN_FUNC (8): keys != null OR sub has model
  %is_fn = icmp eq i32 %k, 6
  %is_df = icmp eq i32 %k, 8
  %is_f = or i1 %is_fn, %is_df
  br i1 %is_f, label %do_fn, label %chk_sq
do_fn:
  %fkp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %fkv = load ptr, ptr %fkp, align 8
  %fk_nn = icmp ne ptr %fkv, null
  br i1 %fk_nn, label %ret_t, label %do_sub
chk_sq:
  %is_sq = icmp eq i32 %k, 7
  br i1 %is_sq, label %do_sub, label %ret_f
do_sub:
  %sp = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %st = load ptr, ptr %sp, align 8
  %sh = call i1 @ac_type_has_model(ptr %st)
  ret i1 %sh
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

; Recursively emit top-level Next disjuncts (AST_OR_LIST=13 or AST_BINOP=11 BOP_OR=2)
; with per-disjunct static write-set dirty_mask for incremental invariant checking!
define internal void @ac_emit_next_disj(ptr %cg, ptr %mod, ptr %node) {
entry:
  %nk = load i32, ptr %node, align 4
  %is_dl = icmp eq i32 %nk, 13
  br i1 %is_dl, label %do_dl, label %chk_or
do_dl:
  %itp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %its = load ptr, ptr %itp, align 8
  %cntp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %cntp, align 8
  br label %dl_loop
dl_loop:
  %di = phi i64 [ 0, %do_dl ], [ %di1, %dl_body ]
  %dd = icmp sge i64 %di, %cnt
  br i1 %dd, label %ret_end, label %dl_body
dl_body:
  %dp = getelementptr inbounds ptr, ptr %its, i64 %di
  %dn = load ptr, ptr %dp, align 8
  call void @ac_emit_next_disj(ptr %cg, ptr %mod, ptr %dn)
  %di1 = add i64 %di, 1
  br label %dl_loop
chk_or:
  %is_bin = icmp eq i32 %nk, 11
  br i1 %is_bin, label %chk_or_op, label %emit_leaf
chk_or_op:
  %opp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %opp, align 4
  %is_or = icmp eq i32 %op, 2
  br i1 %is_or, label %do_or, label %emit_leaf
do_or:
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  call void @ac_emit_next_disj(ptr %cg, ptr %mod, ptr %c0)
  call void @ac_emit_next_disj(ptr %cg, ptr %mod, ptr %c1)
  ret void
emit_leaf:
  %sb_p = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 10
  %sb_l = load i64, ptr %sb_p, align 8
  call void @ac_emit_memcpy(ptr %cg, i64 -2, i64 -1, i64 %sb_l)
  %wmask = call i64 @ac_ast_var_writes(ptr %mod, ptr %node, i32 0)
  call void @ac_emit_set_dmask(ptr %cg, i64 %wmask)
  call void @ac_compile_action(ptr %cg, ptr null, ptr %node)
  ret void
ret_end:
  ret void
}

; Emit @aot_set_dirty_mask(ptr %ctx, i64 <mask>)
define internal void @ac_emit_set_dmask(ptr %cg, i64 %mask) {
entry:
  call void @ac_cstr(ptr %cg, ptr @.s_dm_call1)
  call void @ac_i64(ptr %cg, i64 %mask)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  ret void
}

; Emit code to permute value of type %ty from %src_reg into %dst_reg using %perm_lut (i32[num_models] -> new model ID)
define internal void @ac_emit_permute_type(ptr %cg, ptr %ty, i64 %src_reg, i64 %dst_reg, ptr %perm_lut) {
entry:
  %k = load i32, ptr %ty, align 4
  %sb_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 2
  %sb = load i64, ptr %sb_p, align 8
  switch i32 %k, label %copy_raw [
    i32 3, label %p_model
    i32 4, label %p_bitset
    i32 5, label %p_rec
    i32 6, label %p_func
  ]

copy_raw:
  call void @ac_emit_memcpy(ptr %cg, i64 %dst_reg, i64 %src_reg, i64 %sb)
  ret void

p_model:
  ; Check if any model value changes in perm_lut; emit select chain for changed entries
  %p_nm = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 12
  %nm = load i32, ptr %p_nm, align 4
  %r_v0 = call i64 @ac_emit_load_scalar(ptr %cg, ptr %ty, i64 %src_reg)
  br label %pm_loop
pm_loop:
  %pmi = phi i32 [ 0, %p_model ], [ %pmi1, %pm_next ]
  %r_cur = phi i64 [ %r_v0, %p_model ], [ %r_nxt, %pm_next ]
  %pmd = icmp sge i32 %pmi, %nm
  br i1 %pmd, label %pm_done, label %pm_body
pm_body:
  %pm64 = sext i32 %pmi to i64
  %lp = getelementptr inbounds i32, ptr %perm_lut, i64 %pm64
  %nv = load i32, ptr %lp, align 4
  %chg = icmp ne i32 %nv, %pmi
  br i1 %chg, label %pm_sel, label %pm_same
pm_sel:
  %nv64 = sext i32 %nv to i64
  %rs = call i64 @ac_emit_select_eq_imm(ptr %cg, i64 %r_v0, i64 %pm64, i64 %nv64, i64 %r_cur)
  br label %pm_next
pm_same:
  br label %pm_next
pm_next:
  %r_nxt = phi i64 [ %rs, %pm_sel ], [ %r_cur, %pm_same ]
  %pmi1 = add i32 %pmi, 1
  br label %pm_loop
pm_done:
  call void @ac_emit_store_scalar(ptr %cg, ptr %ty, i64 %dst_reg, i64 %r_cur)
  ret void

p_bitset:
  %bk_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %bkeys = load ptr, ptr %bk_p, align 8
  %is_int_bs = icmp eq ptr %bkeys, null
  br i1 %is_int_bs, label %copy_raw, label %pb_remap

pb_remap:
  %bc_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %bcnt = load i64, ptr %bc_p, align 8
  %r_old = call i64 @ac_emit_load_scalar(ptr %cg, ptr %ty, i64 %src_reg)
  %r_new0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  br label %pb_loop
pb_loop:
  %bi = phi i64 [ 0, %pb_remap ], [ %bi1, %pb_next ]
  %r_new = phi i64 [ %r_new0, %pb_remap ], [ %r_new1, %pb_next ]
  %bd = icmp sge i64 %bi, %bcnt
  br i1 %bd, label %pb_done, label %pb_body
pb_body:
  %bkp = getelementptr inbounds i32, ptr %bkeys, i64 %bi
  %mid = load i32, ptr %bkp, align 4
  %m64 = sext i32 %mid to i64
  %lp2 = getelementptr inbounds i32, ptr %perm_lut, i64 %m64
  %nmid = load i32, ptr %lp2, align 4
  ; Find index j in bkeys where bkeys[j] == nmid
  br label %pb_find
pb_find:
  %bj = phi i64 [ 0, %pb_body ], [ %bj1, %pb_fnext ]
  %bfd = icmp sge i64 %bj, %bcnt
  br i1 %bfd, label %pb_fhit, label %pb_fchk
pb_fchk:
  %bjp = getelementptr inbounds i32, ptr %bkeys, i64 %bj
  %bjm = load i32, ptr %bjp, align 4
  %beq = icmp eq i32 %bjm, %nmid
  br i1 %beq, label %pb_fhit, label %pb_fnext
pb_fnext:
  %bj1 = add i64 %bj, 1
  br label %pb_find
pb_fhit:
  %dst_bit = phi i64 [ %bi, %pb_find ], [ %bj, %pb_fchk ]
  %r_sh = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %r_old, i64 %bi)
  %r_b = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_and, i64 %r_sh, i64 1)
  %r_sb = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_shl, i64 %r_b, i64 %dst_bit)
  %r_new1 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_or, i64 %r_new, i64 %r_sb)
  br label %pb_next
pb_next:
  %bi1 = add i64 %bi, 1
  br label %pb_loop
pb_done:
  call void @ac_emit_store_scalar(ptr %cg, ptr %ty, i64 %dst_reg, i64 %r_new)
  ret void

p_rec:
  %rf_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %rfarr = load ptr, ptr %rf_p, align 8
  %rc_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %rcnt = load i64, ptr %rc_p, align 8
  br label %pr_loop
pr_loop:
  %ri = phi i64 [ 0, %p_rec ], [ %ri1, %pr_body ]
  %rd = icmp sge i64 %ri, %rcnt
  br i1 %rd, label %ret_end, label %pr_body
pr_body:
  %fld = getelementptr inbounds %AotField, ptr %rfarr, i64 %ri
  %fo_p = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 1
  %fo32 = load i32, ptr %fo_p, align 4
  %fo = zext i32 %fo32 to i64
  %ft_p = getelementptr inbounds %AotField, ptr %fld, i32 0, i32 2
  %ft = load ptr, ptr %ft_p, align 8
  %fs = call i64 @ac_emit_gep_off(ptr %cg, i64 %src_reg, i64 %fo)
  %fd = call i64 @ac_emit_gep_off(ptr %cg, i64 %dst_reg, i64 %fo)
  call void @ac_emit_permute_type(ptr %cg, ptr %ft, i64 %fs, i64 %fd, ptr %perm_lut)
  %ri1 = add i64 %ri, 1
  br label %pr_loop

p_func:
  %fsub_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 5
  %fsub = load ptr, ptr %fsub_p, align 8
  %fssb_p = getelementptr inbounds %AotType, ptr %fsub, i32 0, i32 2
  %fssb = load i64, ptr %fssb_p, align 8
  %fk_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 6
  %fkeys = load ptr, ptr %fk_p, align 8
  %fc_p = getelementptr inbounds %AotType, ptr %ty, i32 0, i32 7
  %fcnt = load i64, ptr %fc_p, align 8
  br label %pf_loop
pf_loop:
  %fi = phi i64 [ 0, %p_func ], [ %fi1, %pf_step ]
  %f_done = icmp sge i64 %fi, %fcnt
  br i1 %f_done, label %ret_end, label %pf_body
pf_body:
  %f_int = icmp eq ptr %fkeys, null
  br i1 %f_int, label %pf_same_idx, label %pf_map_idx
pf_same_idx:
  br label %pf_step
pf_map_idx:
  %fkp = getelementptr inbounds i32, ptr %fkeys, i64 %fi
  %fmid = load i32, ptr %fkp, align 4
  %fm64 = sext i32 %fmid to i64
  %flp = getelementptr inbounds i32, ptr %perm_lut, i64 %fm64
  %fnmid = load i32, ptr %flp, align 4
  br label %pf_find
pf_find:
  %fj = phi i64 [ 0, %pf_map_idx ], [ %fj1, %pf_fnext ]
  %ffd = icmp sge i64 %fj, %fcnt
  br i1 %ffd, label %pf_step, label %pf_fchk
pf_fchk:
  %fjp = getelementptr inbounds i32, ptr %fkeys, i64 %fj
  %fjm = load i32, ptr %fjp, align 4
  %feq = icmp eq i32 %fjm, %fnmid
  br i1 %feq, label %pf_step, label %pf_fnext
pf_fnext:
  %fj1 = add i64 %fj, 1
  br label %pf_find
pf_step:
  %dst_i = phi i64 [ %fi, %pf_same_idx ], [ %fi, %pf_find ], [ %fj, %pf_fchk ]
  %so = mul i64 %fi, %fssb
  %do = mul i64 %dst_i, %fssb
  %fs2 = call i64 @ac_emit_gep_off(ptr %cg, i64 %src_reg, i64 %so)
  %fd2 = call i64 @ac_emit_gep_off(ptr %cg, i64 %dst_reg, i64 %do)
  call void @ac_emit_permute_type(ptr %cg, ptr %fsub, i64 %fs2, i64 %fd2, ptr %perm_lut)
  %fi1 = add i64 %fi, 1
  br label %pf_loop

ret_end:
  ret void
}

; Build a model-ID permutation LUT (i32[256]) from a VAL_FUNC %perm_val
define internal void @ac_build_perm_lut(ptr %cg, ptr %perm_val, ptr %out_lut) {
entry:
  %p_nm = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 12
  %nm = load i32, ptr %p_nm, align 4
  %p_ms = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 11
  %ms = load ptr, ptr %p_ms, align 8
  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  %ar = load ptr, ptr %p_ar, align 8
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %d = icmp sge i32 %i, %nm
  br i1 %d, label %done, label %body
body:
  %i64 = sext i32 %i to i64
  %sp = getelementptr inbounds i32, ptr %ms, i64 %i64
  %sym = load i32, ptr %sp, align 4
  %mv = call ptr @val_make_model(ptr %ar, i32 %sym)
  %mapped = call ptr @val_func_apply(ptr %perm_val, ptr %mv)
  %has_m = icmp ne ptr %mapped, null
  br i1 %has_m, label %use_m, label %keep_i
use_m:
  %msp = getelementptr inbounds %Val, ptr %mapped, i32 0, i32 3
  %ms64 = load i64, ptr %msp, align 8
  %ms32 = trunc i64 %ms64 to i32
  %nmid = call i32 @ac_intern_model(ptr %cg, i32 %ms32)
  br label %store_l
keep_i:
  br label %store_l
store_l:
  %val = phi i32 [ %nmid, %use_m ], [ %i, %keep_i ]
  %dp = getelementptr inbounds i32, ptr %out_lut, i64 %i64
  store i32 %val, ptr %dp, align 4
  br label %next
next:
  %i1 = add i32 %i, 1
  br label %loop
done:
  ret void
}

; =============================================================================
; Exported Entry Point: @aot_cpu_emit_ll
; =============================================================================
define i32 @aot_cpu_emit_ll(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %init_list, ptr %next_node, ptr %sym_perms, i64 %num_perms, ptr %out_path) {
entry:
  %cg = alloca %AotCg, align 8
  call ptr @rt_memset(ptr %cg, i8 0, i64 184)
  %out_buf = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 0
  call i32 @buf_init(ptr %out_buf, i64 65536)

  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  store ptr %perm_arena, ptr %p_ar, align 8
  %p_md = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  store ptr %mod, ptr %p_md, align 8
  %p_cf = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 3
  store ptr %cfg, ptr %p_cf, align 8
  %p_nr0 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 4
  store i64 1, ptr %p_nr0, align 8
  %p_nl0 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 5
  store i64 1, ptr %p_nl0, align 8

  %nv_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv = load i32, ptr %nv_p, align 4
  %nv64 = sext i32 %nv to i64
  %p_nv = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 7
  store i32 %nv, ptr %p_nv, align 4

  %vt_bytes = shl i64 %nv64, 3
  %vt = call ptr @arena_alloc(ptr %perm_arena, i64 %vt_bytes)
  call ptr @rt_memset(ptr %vt, i8 0, i64 %vt_bytes)
  %vo = call ptr @arena_alloc(ptr %perm_arena, i64 %vt_bytes)
  %msyms = call ptr @arena_alloc(ptr %perm_arena, i64 1024)
  %cstk = call ptr @arena_alloc(ptr %perm_arena, i64 1536)
  %p_vt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  store ptr %vt, ptr %p_vt, align 8
  %p_vo = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 9
  store ptr %vo, ptr %p_vo, align 8
  %p_ms = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 11
  store ptr %msyms, ptr %p_ms, align 8
  %p_cs = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 16
  store ptr %cstk, ptr %p_cs, align 8

  ; Check init_list has >= 1 initial state
  %il_len_p = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il_len = load i64, ptr %il_len_p, align 8
  %il_ok = icmp sgt i64 %il_len, 0
  br i1 %il_ok, label %scan_invs, label %fail_ret

scan_invs:
  ; 1. Scan all invariants (especially TypeOK) to infer exact packed %AotType per variable
  %invs_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %ninvs_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %invs = load ptr, ptr %invs_p, align 8
  %ninvs = load i64, ptr %ninvs_p, align 8
  br label %si_loop

si_loop:
  %sii = phi i64 [ 0, %scan_invs ], [ %sii1, %si_next ]
  %sid = icmp sge i64 %sii, %ninvs
  br i1 %sid, label %fill_fallback_types, label %si_body

si_body:
  %isp = getelementptr inbounds i32, ptr %invs, i64 %sii
  %isym = load i32, ptr %isp, align 4
  %iod = call ptr @module_find_op(ptr %mod, i32 %isym)
  %iok = icmp ne ptr %iod, null
  br i1 %iok, label %si_scan, label %si_next
si_scan:
  %iob_p = getelementptr inbounds %AstNode, ptr %iod, i32 0, i32 5
  %iob = load ptr, ptr %iob_p, align 8
  call void @ac_scan_typeok_node(ptr %cg, ptr %iob, i32 0)
  br label %si_next
si_next:
  %sii1 = add i64 %sii, 1
  br label %si_loop

fill_fallback_types:
  ; 2. Fallback from init_list[0] + compute byte offsets and padded state_bytes
  %il_it_p = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 0
  %il_it = load ptr, ptr %il_it_p, align 8
  %st0 = load ptr, ptr %il_it, align 8
  %st0_vp = getelementptr inbounds %State, ptr %st0, i32 0, i32 0
  %st0_vals = load ptr, ptr %st0_vp, align 8
  br label %fb_loop

fb_loop:
  %vi = phi i64 [ 0, %fill_fallback_types ], [ %vi1, %fb_store ]
  %cur_off = phi i64 [ 0, %fill_fallback_types ], [ %nxt_off, %fb_store ]
  %vd = icmp sge i64 %vi, %nv64
  br i1 %vd, label %schema_done, label %fb_body

fb_body:
  %vtp = getelementptr inbounds ptr, ptr %vt, i64 %vi
  %vty0 = load ptr, ptr %vtp, align 8
  %has_ty = icmp ne ptr %vty0, null
  br i1 %has_ty, label %fb_store, label %fb_infer

fb_infer:
  %ivp = getelementptr inbounds ptr, ptr %st0_vals, i64 %vi
  %iv0 = load ptr, ptr %ivp, align 8
  %vty1 = call ptr @ac_type_from_val(ptr %cg, ptr %iv0)
  %ok1 = icmp ne ptr %vty1, null
  br i1 %ok1, label %fb_set, label %fb_fail_log

fb_fail_log:
  call void @ac_dbg(i64 200, i64 %vi)
  br label %fail_ret

fb_set:
  store ptr %vty1, ptr %vtp, align 8
  br label %fb_store

fb_store:
  %vty = phi ptr [ %vty0, %fb_body ], [ %vty1, %fb_set ]
  %vop = getelementptr inbounds i64, ptr %vo, i64 %vi
  store i64 %cur_off, ptr %vop, align 8
  %vsb_p = getelementptr inbounds %AotType, ptr %vty, i32 0, i32 2
  %vsb = load i64, ptr %vsb_p, align 8
  %nxt_off = add i64 %cur_off, %vsb
  %vi1 = add i64 %vi, 1
  br label %fb_loop

schema_done:
  ; Pad state_bytes up to multiple of 8 (at least 8)
  %sb7 = add i64 %cur_off, 7
  %sb_pad = and i64 %sb7, -8
  %sb_z = icmp eq i64 %sb_pad, 0
  %state_bytes = select i1 %sb_z, i64 8, i64 %sb_pad
  %p_sb = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 10
  store i64 %state_bytes, ptr %p_sb, align 8

  ; 3. Emit module header, @AOT_STATE_BYTES, @AOT_CHECK_DEADLOCK
  call void @ac_cstr(ptr %cg, ptr @.s_decl_dm)
  call void @ac_cstr(ptr %cg, ptr @.s_decl_pr1)
  call void @ac_cstr(ptr %cg, ptr @.s_decl_pr2)
  call void @ac_cstr(ptr %cg, ptr @.s_mod_hdr)
  call void @ac_i64(ptr %cg, i64 %state_bytes)
  call void @ac_cstr(ptr %cg, ptr @.s_chk_dl)
  %cdl_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %cdl = load i32, ptr %cdl_p, align 4
  %cdl64 = sext i32 %cdl to i64
  call void @ac_i64(ptr %cg, i64 %cdl64)
  call void @ac_cstr(ptr %cg, ptr @.s_has_sym)
  %hs_b = icmp sgt i64 %num_perms, 1
  %hs_v = select i1 %hs_b, i64 1, i64 0
  call void @ac_i64(ptr %cg, i64 %hs_v)
  ; Compute @AOT_DENSE_CAP (product of flat scalar domains <= 2^28 when no SYMMETRY; 0 otherwise)
  %d_can0 = icmp sle i64 %num_perms, 1
  %d_can1 = icmp sgt i64 %nv64, 0
  %d_can  = and i1 %d_can0, %d_can1
  br i1 %d_can, label %dc_loop, label %dc_zero
dc_loop:
  %dci = phi i64 [ 0, %schema_done ], [ %dci1, %dc_step ]
  %dc_prod = phi i64 [ 1, %schema_done ], [ %dc_p1, %dc_step ]
  %dcd = icmp sge i64 %dci, %nv64
  br i1 %dcd, label %dc_done, label %dc_body
dc_body:
  %d_vtp = getelementptr inbounds ptr, ptr %vt, i64 %dci
  %d_vty = load ptr, ptr %d_vtp, align 8
  %d_kp  = getelementptr inbounds %AotType, ptr %d_vty, i32 0, i32 0
  %d_k   = load i32, ptr %d_kp, align 4
  %d_is1 = icmp eq i32 %d_k, 1
  %d_is2 = icmp eq i32 %d_k, 2
  %d_is3 = icmp eq i32 %d_k, 3
  %d_is12 = or i1 %d_is1, %d_is2
  %d_ok_k = or i1 %d_is12, %d_is3
  br i1 %d_ok_k, label %dc_span, label %dc_zero
dc_span:
  %d_lop = getelementptr inbounds %AotType, ptr %d_vty, i32 0, i32 3
  %d_hip = getelementptr inbounds %AotType, ptr %d_vty, i32 0, i32 4
  %d_lo0 = load i64, ptr %d_lop, align 8
  %d_hi0 = load i64, ptr %d_hip, align 8
  %d_nmp = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 12
  %d_nm32 = load i32, ptr %d_nmp, align 4
  %d_nm = sext i32 %d_nm32 to i64
  %d_s1 = sub i64 %d_hi0, %d_lo0
  %d_sp1 = add i64 %d_s1, 1
  %d_sp_b = select i1 %d_is2, i64 2, i64 %d_sp1
  %d_sp = select i1 %d_is3, i64 %d_nm, i64 %d_sp_b
  %d_ok_lo = icmp sge i64 %d_sp, 1
  %d_ok_hi = icmp sle i64 %d_sp, 268435456
  %d_ok_sp = and i1 %d_ok_lo, %d_ok_hi
  br i1 %d_ok_sp, label %dc_mul, label %dc_zero
dc_mul:
  %dc_p1 = mul i64 %dc_prod, %d_sp
  %dc_fit = icmp ule i64 %dc_p1, 268435456
  br i1 %dc_fit, label %dc_step, label %dc_zero
dc_step:
  %dci1 = add i64 %dci, 1
  br label %dc_loop
dc_zero:
  br label %dc_done
dc_done:
  %dense_cap = phi i64 [ %dc_prod, %dc_loop ], [ 0, %dc_zero ]
  call void @ac_cstr(ptr %cg, ptr @.s_dcap)
  call void @ac_i64(ptr %cg, i64 %dense_cap)
  call void @ac_nl(ptr %cg)
  call void @ac_nl(ptr %cg)

  ; 4. Emit packed initial states @AOT_INIT_COUNT + contiguous @AOT_INIT_STATES + compact @aot_emit_init
  call void @ac_cstr(ptr %cg, ptr @.s_icnt)
  call void @ac_i64(ptr %cg, i64 %il_len)
  call void @ac_nl(ptr %cg)
  %has_inits = icmp sgt i64 %il_len, 0
  br i1 %has_inits, label %init_hdr_nonempty, label %init_hdr_empty

init_hdr_empty:
  call void @ac_cstr(ptr %cg, ptr @.s_ists_z)
  br label %emit_init_fn

init_hdr_nonempty:
  %tot_init_bytes = mul i64 %il_len, %state_bytes
  call void @ac_cstr(ptr %cg, ptr @.s_ists1)
  call void @ac_i64(ptr %cg, i64 %tot_init_bytes)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g3)
  %raw_st = call ptr @arena_alloc(ptr %perm_arena, i64 %state_bytes)
  br label %is_loop

is_loop:
  %isi = phi i64 [ 0, %init_hdr_nonempty ], [ %isi1, %is_next ]
  %isd = icmp sge i64 %isi, %il_len
  br i1 %isd, label %is_close_lit, label %is_body

is_body:
  call ptr @rt_memset(ptr %raw_st, i8 0, i64 %state_bytes)
  %stp = getelementptr inbounds ptr, ptr %il_it, i64 %isi
  %st = load ptr, ptr %stp, align 8
  %st_vp = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %st_vals = load ptr, ptr %st_vp, align 8
  br label %pk_loop

pk_loop:
  %pki = phi i64 [ 0, %is_body ], [ %pki1, %pk_next ]
  %pkd = icmp sge i64 %pki, %nv64
  br i1 %pkd, label %emit_st_lit, label %pk_body

pk_body:
  %pk_vtp = getelementptr inbounds ptr, ptr %vt, i64 %pki
  %pk_vty = load ptr, ptr %pk_vtp, align 8
  %pk_vop = getelementptr inbounds i64, ptr %vo, i64 %pki
  %pk_off = load i64, ptr %pk_vop, align 8
  %pk_vp = getelementptr inbounds ptr, ptr %st_vals, i64 %pki
  %pk_v = load ptr, ptr %pk_vp, align 8
  %pk_dst = getelementptr inbounds i8, ptr %raw_st, i64 %pk_off
  %pk_rc = call i32 @ac_pack_val(ptr %cg, ptr %pk_vty, ptr %pk_v, ptr %pk_dst)
  %pk_ok = icmp ne i32 %pk_rc, 0
  br i1 %pk_ok, label %pk_next, label %pk_fail_log

pk_fail_log:
  call void @ac_dbg(i64 300, i64 %pki)
  br label %fail_ret

pk_next:
  %pki1 = add i64 %pki, 1
  br label %pk_loop

emit_st_lit:
  br label %hb_loop

hb_loop:
  %hbi = phi i64 [ 0, %emit_st_lit ], [ %hbi1, %hb_body ]
  %hbd = icmp sge i64 %hbi, %state_bytes
  br i1 %hbd, label %is_next, label %hb_body

hb_body:
  %hbp = getelementptr inbounds i8, ptr %raw_st, i64 %hbi
  %hbv = load i8, ptr %hbp, align 1
  call void @ac_hex_byte(ptr %cg, i8 %hbv)
  %hbi1 = add i64 %hbi, 1
  br label %hb_loop

is_next:
  %isi1 = add i64 %isi, 1
  br label %is_loop

is_close_lit:
  call void @ac_cstr(ptr %cg, ptr @.s_init_g4)
  br label %emit_init_fn

emit_init_fn:
  call void @ac_cstr(ptr %cg, ptr @.s_emit_in1)
  call void @ac_cstr(ptr %cg, ptr @.s_eib1)
  call void @ac_cstr(ptr %cg, ptr @.s_eib2)
  call void @ac_cstr(ptr %cg, ptr @.s_eib3)
  call void @ac_cstr(ptr %cg, ptr @.s_ret_v)
  br label %eif_done

eif_done:

  ; 5. Emit @aot_hash_raw(ptr %st) + @aot_hash_state(ptr %cur) (4-way ILP parallel mixer + symmetry!)
  call void @ac_cstr(ptr %cg, ptr @.s_hraw1)
  %nwords = lshr i64 %state_bytes, 3
  %r_h0_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -7046029254386353131)
  %r_h1_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -4658895280553007687)
  %r_h2_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -7723592293110705685)
  %r_h3_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -8796714831421723037)
  %st_reg = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %st_reg)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_gep_i8)
  call void @ac_cstr(ptr %cg, ptr @.s_pct_st)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_i64(ptr %cg, i64 0)
  call void @ac_nl(ptr %cg)
  br label %hw_loop

hw_loop:
  %hwi = phi i64 [ 0, %eif_done ], [ %hwi1, %hw_body ]
  %r_h0 = phi i64 [ %r_h0_0, %eif_done ], [ %r_h0_n, %hw_body ]
  %r_h1 = phi i64 [ %r_h1_0, %eif_done ], [ %r_h1_n, %hw_body ]
  %r_h2 = phi i64 [ %r_h2_0, %eif_done ], [ %r_h2_n, %hw_body ]
  %r_h3 = phi i64 [ %r_h3_0, %eif_done ], [ %r_h3_n, %hw_body ]
  %hwd = icmp sge i64 %hwi, %nwords
  br i1 %hwd, label %hw_done, label %hw_body

hw_body:
  %hwoff = shl i64 %hwi, 3
  %hwp = call i64 @ac_emit_gep_off(ptr %cg, i64 %st_reg, i64 %hwoff)
  %r_w = call i64 @ac_emit_load_i64(ptr %cg, i64 %hwp)
  %lane = and i64 %hwi, 3
  %is_l0 = icmp eq i64 %lane, 0
  %is_l1 = icmp eq i64 %lane, 1
  %is_l2 = icmp eq i64 %lane, 2
  %is_l3 = icmp eq i64 %lane, 3
  %cur_01 = select i1 %is_l1, i64 %r_h1, i64 %r_h0
  %cur_23 = select i1 %is_l3, i64 %r_h3, i64 %r_h2
  %is_hi2 = icmp sge i64 %lane, 2
  %r_cur_h = select i1 %is_hi2, i64 %cur_23, i64 %cur_01
  %r_hx = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_cur_h, i64 %r_w)
  %r_hm = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_hx, i64 -4658895280553007687)
  %r_sh = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %r_hm, i64 31)
  %r_hn = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_hm, i64 %r_sh)
  %r_h0_n = select i1 %is_l0, i64 %r_hn, i64 %r_h0
  %r_h1_n = select i1 %is_l1, i64 %r_hn, i64 %r_h1
  %r_h2_n = select i1 %is_l2, i64 %r_hn, i64 %r_h2
  %r_h3_n = select i1 %is_l3, i64 %r_hn, i64 %r_h3
  %hwi1 = add i64 %hwi, 1
  br label %hw_loop

hw_done:
  %r_f01_m = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_h1, i64 -7723592293110705685)
  %r_f01 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_h0, i64 %r_f01_m)
  %r_f23_m = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_h3, i64 -8796714831421723037)
  %r_f23 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_h2, i64 %r_f23_m)
  %r_f23_s = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_f23, i64 -7046029254386353131)
  %r_hf0 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_f01, i64 %r_f23_s)
  %r_hf1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_hf0, i64 -4658895280553007687)
  %r_hf2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %r_hf1, i64 31)
  %r_hf = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_hf1, i64 %r_hf2)
  call void @ac_cstr(ptr %cg, ptr @.s_h_ret)
  call void @ac_reg(ptr %cg, i64 %r_hf)
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)

  ; Emit @aot_hash_state(ptr %cur)
  call void @ac_cstr(ptr %cg, ptr @.s_hstate1)
  %r_min0 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_min0)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_hcall1)
  call void @ac_reg(ptr %cg, i64 -1)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)

  %has_sym = icmp sgt i64 %num_perms, 1
  br i1 %has_sym, label %emit_sym_perms, label %hs_ret_only

hs_ret_only:
  call void @ac_cstr(ptr %cg, ptr @.s_h_ret)
  call void @ac_reg(ptr %cg, i64 %r_min0)
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)
  br label %emit_dense_idx

emit_sym_perms:
  %r_ptmp = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %state_bytes)
  call void @ac_emit_memcpy(ptr %cg, i64 %r_ptmp, i64 -1, i64 %state_bytes)
  %plut = alloca [256 x i32], align 4
  br label %sp_ploop

sp_ploop:
  %pi = phi i64 [ 1, %emit_sym_perms ], [ %pi1, %pv_hash ]
  %r_min = phi i64 [ %r_min0, %emit_sym_perms ], [ %r_min1, %pv_hash ]
  %pd = icmp sge i64 %pi, %num_perms
  br i1 %pd, label %sp_pdone, label %sp_pbody

sp_pbody:
  %pp = getelementptr inbounds ptr, ptr %sym_perms, i64 %pi
  %pval = load ptr, ptr %pp, align 8
  call void @ac_build_perm_lut(ptr %cg, ptr %pval, ptr %plut)
  br label %pv_loop

pv_loop:
  %pvi = phi i64 [ 0, %sp_pbody ], [ %pvi1, %pv_next ]
  %pvd = icmp sge i64 %pvi, %nv64
  br i1 %pvd, label %pv_hash, label %pv_body

pv_body:
  %pvtp = getelementptr inbounds ptr, ptr %vt, i64 %pvi
  %pvty = load ptr, ptr %pvtp, align 8
  ; Symmetry-invariant split (Item #7): skip permuting variables with no model values!
  %pv_has_m = call i1 @ac_type_has_model(ptr %pvty)
  br i1 %pv_has_m, label %pv_do_perm, label %pv_next

pv_do_perm:
  %pvop = getelementptr inbounds i64, ptr %vo, i64 %pvi
  %pvoff = load i64, ptr %pvop, align 8
  %ps = call i64 @ac_emit_gep_off(ptr %cg, i64 -1, i64 %pvoff)
  %pd2 = call i64 @ac_emit_gep_off(ptr %cg, i64 %r_ptmp, i64 %pvoff)
  call void @ac_emit_permute_type(ptr %cg, ptr %pvty, i64 %ps, i64 %pd2, ptr %plut)
  br label %pv_next

pv_next:
  %pvi1 = add i64 %pvi, 1
  br label %pv_loop

pv_hash:
  %r_hp = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_hp)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_hcall1)
  call void @ac_reg(ptr %cg, i64 %r_ptmp)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  %r_lt = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_lt)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_ult_min)
  call void @ac_reg(ptr %cg, i64 %r_hp)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %r_min)
  call void @ac_nl(ptr %cg)
  %r_min1 = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_min1)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_select_1)
  call void @ac_reg(ptr %cg, i64 %r_lt)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64_sp)
  call void @ac_reg(ptr %cg, i64 %r_hp)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64_sp)
  call void @ac_reg(ptr %cg, i64 %r_min)
  call void @ac_nl(ptr %cg)
  %pi1 = add i64 %pi, 1
  br label %sp_ploop

sp_pdone:
  call void @ac_cstr(ptr %cg, ptr @.s_h_ret)
  call void @ac_reg(ptr %cg, i64 %r_min)
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)
  br label %emit_dense_idx

emit_dense_idx:
  ; 6. Emit @aot_dense_index(ptr %cur) -> i64 (bijective mixed-radix rank, or -1 if OOB / disabled)
  call void @ac_cstr(ptr %cg, ptr @.s_didx1)
  %di_en = icmp sgt i64 %dense_cap, 0
  br i1 %di_en, label %di_init, label %di_disabled
di_disabled:
  call void @ac_cstr(ptr %cg, ptr @.s_didx_m1)
  br label %di_end
di_init:
  %r_dacc0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  br label %di_loop
di_loop:
  %dii = phi i64 [ 0, %di_init ], [ %dii1, %di_step ]
  %r_dacc = phi i64 [ %r_dacc0, %di_init ], [ %r_dacc1, %di_step ]
  %did = icmp sge i64 %dii, %nv64
  br i1 %did, label %di_ret, label %di_body
di_body:
  %di_vtp = getelementptr inbounds ptr, ptr %vt, i64 %dii
  %di_vty = load ptr, ptr %di_vtp, align 8
  %di_vop = getelementptr inbounds i64, ptr %vo, i64 %dii
  %di_off = load i64, ptr %di_vop, align 8
  %di_kp  = getelementptr inbounds %AotType, ptr %di_vty, i32 0, i32 0
  %di_k   = load i32, ptr %di_kp, align 4
  %di_is2 = icmp eq i32 %di_k, 2
  %di_is3 = icmp eq i32 %di_k, 3
  %di_lop = getelementptr inbounds %AotType, ptr %di_vty, i32 0, i32 3
  %di_hip = getelementptr inbounds %AotType, ptr %di_vty, i32 0, i32 4
  %di_lo0 = load i64, ptr %di_lop, align 8
  %di_hi0 = load i64, ptr %di_hip, align 8
  %di_nmp = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 12
  %di_nm32 = load i32, ptr %di_nmp, align 4
  %di_nm = sext i32 %di_nm32 to i64
  %di_lo_a = select i1 %di_is2, i64 0, i64 %di_lo0
  %di_lo   = select i1 %di_is3, i64 0, i64 %di_lo_a
  %di_s1   = sub i64 %di_hi0, %di_lo0
  %di_sp1  = add i64 %di_s1, 1
  %di_sp_a = select i1 %di_is2, i64 2, i64 %di_sp1
  %di_sp   = select i1 %di_is3, i64 %di_nm, i64 %di_sp_a
  %r_dp = call i64 @ac_emit_gep_off(ptr %cg, i64 -1, i64 %di_off)
  %r_dv = call i64 @ac_emit_load_scalar(ptr %cg, ptr %di_vty, i64 %r_dp)
  %r_dd = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_sub, i64 %r_dv, i64 %di_lo)
  %r_oob = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_oob)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_didx_cmp)
  call void @ac_reg(ptr %cg, i64 %r_dd)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_i64(ptr %cg, i64 %di_sp)
  call void @ac_nl(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_didx_br1)
  call void @ac_reg(ptr %cg, i64 %r_oob)
  call void @ac_cstr(ptr %cg, ptr @.s_didx_br2)
  call void @ac_i64(ptr %cg, i64 %dii)
  call void @ac_nl(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_didx_lbl)
  call void @ac_i64(ptr %cg, i64 %dii)
  call void @ac_cstr(ptr %cg, ptr @.s_colon_nl)
  %r_dmul = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_dacc, i64 %di_sp)
  %r_dacc1 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_add, i64 %r_dmul, i64 %r_dd)
  br label %di_step
di_step:
  %dii1 = add i64 %dii, 1
  br label %di_loop
di_ret:
  call void @ac_cstr(ptr %cg, ptr @.s_h_ret)
  call void @ac_reg(ptr %cg, i64 %r_dacc)
  call void @ac_nl(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_didx_oob)
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)
  br label %di_end
di_end:
  br label %emit_invs

emit_invs:
  ; 6. Emit invariant name globals + @aot_inv_name + @aot_check_invariants
  call void @ac_cstr(ptr %cg, ptr @.s_inv_unk)
  %in_len_p = alloca i64, align 8
  br label %ig_loop
ig_loop:
  %igi = phi i64 [ 0, %emit_invs ], [ %igi1, %ig_body ]
  %igd = icmp sge i64 %igi, %ninvs
  br i1 %igd, label %emit_inv_name_fn, label %ig_body
ig_body:
  %igsp = getelementptr inbounds i32, ptr %invs, i64 %igi
  %igsym = load i32, ptr %igsp, align 4
  %igstr = call ptr @intern_get_str(i32 %igsym, ptr %in_len_p)
  %iglen = load i64, ptr %in_len_p, align 8
  %iglen1 = add i64 %iglen, 1
  %igi_1 = add i64 %igi, 1
  call void @ac_cstr(ptr %cg, ptr @.s_inv_g1)
  call void @ac_i64(ptr %cg, i64 %igi_1)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g2)
  call void @ac_i64(ptr %cg, i64 %iglen1)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g3)
  call void @ac_put(ptr %cg, ptr %igstr, i64 %iglen)
  call void @ac_cstr(ptr %cg, ptr @.s_inv_g2)
  %igi1 = add i64 %igi, 1
  br label %ig_loop

emit_inv_name_fn:
  call void @ac_cstr(ptr %cg, ptr @.s_inv_fn1)
  call void @ac_cstr(ptr %cg, ptr @.s_inv_sw1)
  br label %isw_loop
isw_loop:
  %iswi = phi i64 [ 1, %emit_inv_name_fn ], [ %iswi1, %isw_body ]
  %iswd = icmp sgt i64 %iswi, %ninvs
  br i1 %iswd, label %isw_cases, label %isw_body
isw_body:
  call void @ac_cstr(ptr %cg, ptr @.s_inv_sw2)
  call void @ac_i64(ptr %cg, i64 %iswi)
  call void @ac_cstr(ptr %cg, ptr @.s_inv_sw3)
  call void @ac_i64(ptr %cg, i64 %iswi)
  call void @ac_nl(ptr %cg)
  %iswi1 = add i64 %iswi, 1
  br label %isw_loop
isw_cases:
  call void @ac_cstr(ptr %cg, ptr @.s_inv_sw4)
  br label %irc_loop
irc_loop:
  %irci = phi i64 [ 1, %isw_cases ], [ %irci1, %irc_body ]
  %ircd = icmp sgt i64 %irci, %ninvs
  br i1 %ircd, label %irc_done, label %irc_body
irc_body:
  call void @ac_cstr(ptr %cg, ptr @.s_inv_ret1)
  call void @ac_i64(ptr %cg, i64 %irci)
  call void @ac_cstr(ptr %cg, ptr @.s_inv_ret2)
  call void @ac_i64(ptr %cg, i64 %irci)
  call void @ac_nl(ptr %cg)
  %irci1 = add i64 %irci, 1
  br label %irc_loop
irc_done:
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)

  ; 6b. Emit @aot_model_name + @aot_print_state(ptr %cur) for TLC-formatted violating/deadlocked state output
  call void @ac_cstr(ptr %cg, ptr @.s_mod_unk)
  %ps_nmp = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 12
  %ps_nm32 = load i32, ptr %ps_nmp, align 4
  %ps_nm = sext i32 %ps_nm32 to i64
  %ps_msp = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 11
  %ps_ms = load ptr, ptr %ps_msp, align 8
  br label %mg_loop
mg_loop:
  %mgi = phi i64 [ 0, %irc_done ], [ %mgi1, %mg_body ]
  %mgd = icmp sge i64 %mgi, %ps_nm
  br i1 %mgd, label %emit_mod_name_fn, label %mg_body
mg_body:
  %mgsp = getelementptr inbounds i32, ptr %ps_ms, i64 %mgi
  %mgsym = load i32, ptr %mgsp, align 4
  %mgstr = call ptr @intern_get_str(i32 %mgsym, ptr %in_len_p)
  %mglen = load i64, ptr %in_len_p, align 8
  %mglen1 = add i64 %mglen, 1
  call void @ac_cstr(ptr %cg, ptr @.s_mod_g1)
  call void @ac_i64(ptr %cg, i64 %mgi)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g2)
  call void @ac_i64(ptr %cg, i64 %mglen1)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g3)
  call void @ac_put(ptr %cg, ptr %mgstr, i64 %mglen)
  call void @ac_cstr(ptr %cg, ptr @.s_inv_g2)
  %mgi1 = add i64 %mgi, 1
  br label %mg_loop

emit_mod_name_fn:
  call void @ac_cstr(ptr %cg, ptr @.s_mod_fn1)
  call void @ac_cstr(ptr %cg, ptr @.s_mod_sw1)
  br label %msw_loop
msw_loop:
  %mswi = phi i64 [ 0, %emit_mod_name_fn ], [ %mswi1, %msw_body ]
  %mswd = icmp sge i64 %mswi, %ps_nm
  br i1 %mswd, label %msw_cases, label %msw_body
msw_body:
  call void @ac_cstr(ptr %cg, ptr @.s_mod_sw2)
  call void @ac_i64(ptr %cg, i64 %mswi)
  call void @ac_cstr(ptr %cg, ptr @.s_mod_sw3)
  call void @ac_i64(ptr %cg, i64 %mswi)
  call void @ac_nl(ptr %cg)
  %mswi1 = add i64 %mswi, 1
  br label %msw_loop
msw_cases:
  call void @ac_cstr(ptr %cg, ptr @.s_mod_sw4)
  br label %mrc_loop
mrc_loop:
  %mrci = phi i64 [ 0, %msw_cases ], [ %mrci1, %mrc_body ]
  %mrcd = icmp sge i64 %mrci, %ps_nm
  br i1 %mrcd, label %mrc_done, label %mrc_body
mrc_body:
  call void @ac_cstr(ptr %cg, ptr @.s_mod_ret1)
  call void @ac_i64(ptr %cg, i64 %mrci)
  call void @ac_cstr(ptr %cg, ptr @.s_mod_ret2)
  call void @ac_i64(ptr %cg, i64 %mrci)
  call void @ac_nl(ptr %cg)
  %mrci1 = add i64 %mrci, 1
  br label %mrc_loop
mrc_done:
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)

  ; Emit variable name globals @AOT_VAR_N_0..nv-1
  %mv_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %mv_arr = load ptr, ptr %mv_p, align 8
  br label %vg_loop
vg_loop:
  %vgi = phi i64 [ 0, %mrc_done ], [ %vgi1, %vg_body ]
  %vgd = icmp sge i64 %vgi, %nv64
  br i1 %vgd, label %emit_pst_fn, label %vg_body
vg_body:
  %vgsp = getelementptr inbounds i32, ptr %mv_arr, i64 %vgi
  %vgsym = load i32, ptr %vgsp, align 4
  %vgstr = call ptr @intern_get_str(i32 %vgsym, ptr %in_len_p)
  %vglen = load i64, ptr %in_len_p, align 8
  %vglen1 = add i64 %vglen, 1
  call void @ac_cstr(ptr %cg, ptr @.s_var_g1)
  call void @ac_i64(ptr %cg, i64 %vgi)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g2)
  call void @ac_i64(ptr %cg, i64 %vglen1)
  call void @ac_cstr(ptr %cg, ptr @.s_init_g3)
  call void @ac_put(ptr %cg, ptr %vgstr, i64 %vglen)
  call void @ac_cstr(ptr %cg, ptr @.s_inv_g2)
  %vgi1 = add i64 %vgi, 1
  br label %vg_loop

emit_pst_fn:
  %p_nr_ps = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 4
  store i64 1, ptr %p_nr_ps, align 8
  call void @ac_cstr(ptr %cg, ptr @.s_pst_fn1)
  %pst_base = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %pst_base)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.s_gep_i8)
  call void @ac_cstr(ptr %cg, ptr @.s_pct_cur)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_i64(ptr %cg, i64 0)
  call void @ac_nl(ptr %cg)
  br label %pst_loop
pst_loop:
  %psti = phi i64 [ 0, %emit_pst_fn ], [ %psti1, %pst_next ]
  %pstd = icmp sge i64 %psti, %nv64
  br i1 %pstd, label %pst_done, label %pst_body
pst_body:
  call void @ac_cstr(ptr %cg, ptr @.s_pst_vh)
  call void @ac_i64(ptr %cg, i64 %psti)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  %ps_vtp = getelementptr inbounds ptr, ptr %vt, i64 %psti
  %ps_vty = load ptr, ptr %ps_vtp, align 8
  %ps_vop = getelementptr inbounds i64, ptr %vo, i64 %psti
  %ps_voff = load i64, ptr %ps_vop, align 8
  %ps_kp = getelementptr inbounds %AotType, ptr %ps_vty, i32 0, i32 0
  %ps_k = load i32, ptr %ps_kp, align 4
  %ps_ptr = call i64 @ac_emit_gep_off(ptr %cg, i64 %pst_base, i64 %ps_voff)
  %ps_is_int = icmp eq i32 %ps_k, 1
  br i1 %ps_is_int, label %pst_int, label %pst_chk_bool
pst_int:
  %ps_vi = call i64 @ac_emit_load_scalar(ptr %cg, ptr %ps_vty, i64 %ps_ptr)
  call void @ac_cstr(ptr %cg, ptr @.s_pst_i64)
  call void @ac_reg(ptr %cg, i64 %ps_vi)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  br label %pst_next
pst_chk_bool:
  %ps_is_bool = icmp eq i32 %ps_k, 2
  br i1 %ps_is_bool, label %pst_bool, label %pst_chk_mod
pst_bool:
  %ps_vb = call i64 @ac_emit_load_scalar(ptr %cg, ptr %ps_vty, i64 %ps_ptr)
  call void @ac_cstr(ptr %cg, ptr @.s_pst_bl)
  call void @ac_reg(ptr %cg, i64 %ps_vb)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  br label %pst_next
pst_chk_mod:
  %ps_is_mod = icmp eq i32 %ps_k, 3
  br i1 %ps_is_mod, label %pst_mod, label %pst_hex
pst_mod:
  %ps_vm = call i64 @ac_emit_load_scalar(ptr %cg, ptr %ps_vty, i64 %ps_ptr)
  %ps_mnr = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %ps_mnr)
  call void @ac_cstr(ptr %cg, ptr @.s_pst_mn1)
  call void @ac_reg(ptr %cg, i64 %ps_vm)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  call void @ac_cstr(ptr %cg, ptr @.s_pst_cs)
  call void @ac_reg(ptr %cg, i64 %ps_mnr)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  br label %pst_next
pst_hex:
  %ps_sbp = getelementptr inbounds %AotType, ptr %ps_vty, i32 0, i32 2
  %ps_sb = load i64, ptr %ps_sbp, align 8
  call void @ac_cstr(ptr %cg, ptr @.s_pst_hx1)
  call void @ac_reg(ptr %cg, i64 %ps_ptr)
  call void @ac_cstr(ptr %cg, ptr @.s_c_i64)
  call void @ac_i64(ptr %cg, i64 %ps_sb)
  call void @ac_cstr(ptr %cg, ptr @.s_rp_nl)
  br label %pst_next
pst_next:
  call void @ac_cstr(ptr %cg, ptr @.s_pst_nl)
  %psti1 = add i64 %psti, 1
  br label %pst_loop
pst_done:
  call void @ac_cstr(ptr %cg, ptr @.s_ret_v)

  ; Emit @aot_check_invariants(ptr %cur)
  %p_cr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 14
  store i64 -1, ptr %p_cr, align 8
  %p_nr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 15
  store i64 -1, ptr %p_nr, align 8
  call void @ac_cstr(ptr %cg, ptr @.s_chk_inv1)
  %inv_cgv = alloca %CgVal, align 8
  br label %ci_loop

ci_loop:
  %cii = phi i64 [ 0, %pst_done ], [ %cii1, %ci_next ]
  %cid = icmp sge i64 %cii, %ninvs
  br i1 %cid, label %ci_done, label %ci_body

ci_body:
  %cisp = getelementptr inbounds i32, ptr %invs, i64 %cii
  %cisym = load i32, ptr %cisp, align 4
  %ciod = call ptr @module_find_op(ptr %mod, i32 %cisym)
  %ciok = icmp ne ptr %ciod, null
  br i1 %ciok, label %ci_eval, label %ci_next

ci_eval:
  call void @ac_dbg(i64 500, i64 %cii)
  %ciob_p = getelementptr inbounds %AstNode, ptr %ciod, i32 0, i32 5
  %ciob = load ptr, ptr %ciob_p, align 8
  %l_ok = call i64 @ac_new_lbl(ptr %cg)
  ; Static incremental invariant check: skip if (dmask & reads(inv)) == 0
  %rmask = call i64 @ac_ast_var_reads(ptr %mod, ptr %ciob, i32 0)
  %rm_nm1 = icmp ne i64 %rmask, -1
  %rm_nz = icmp ne i64 %rmask, 0
  %use_guard = and i1 %rm_nm1, %rm_nz
  br i1 %use_guard, label %ci_emit_guard, label %ci_do_eval
ci_emit_guard:
  %r_dm = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_dm)
  call void @ac_cstr(ptr %cg, ptr @.s_and_dm)
  call void @ac_i64(ptr %cg, i64 %rmask)
  call void @ac_nl(ptr %cg)
  %l_chk = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %r_dm, i64 %l_chk, i64 %l_ok)
  call void @ac_lbl_def(ptr %cg, i64 %l_chk)
  br label %ci_do_eval
ci_do_eval:
  call void @ac_compile_expr(ptr %cg, ptr null, ptr %ciob, ptr null, ptr %inv_cgv)
  %f_ci = call i1 @ac_failed(ptr %cg)
  br i1 %f_ci, label %fail_ret, label %ci_branch

ci_branch:
  %r_inv = call i64 @ac_val_to_i64(ptr %cg, ptr %inv_cgv, ptr null)
  %l_fail = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %r_inv, i64 %l_ok, i64 %l_fail)
  call void @ac_lbl_def(ptr %cg, i64 %l_fail)
  call void @ac_cstr(ptr %cg, ptr @.s_ret_i32)
  %cii_1 = add i64 %cii, 1
  call void @ac_i64(ptr %cg, i64 %cii_1)
  call void @ac_nl(ptr %cg)
  call void @ac_lbl_def(ptr %cg, i64 %l_ok)
  br label %ci_next

ci_next:
  %cii1 = add i64 %cii, 1
  br label %ci_loop

ci_done:
  call void @ac_cstr(ptr %cg, ptr @.s_ret_i32)
  call void @ac_i64(ptr %cg, i64 0)
  call void @ac_cstr(ptr %cg, ptr @.s_rbrace)
  call void @ac_cstr(ptr %cg, ptr @.s_chk_wrp)
  %ef_str = select i1 %di_en, ptr @.s_emit_dense, ptr @.s_emit_slow
  call void @ac_cstr(ptr %cg, ptr %ef_str)

  ; 7. Emit @aot_expand_state(ptr %cur, ptr %ctx)
  store i64 -1, ptr %p_cr, align 8
  store i64 -2, ptr %p_nr, align 8
  call void @ac_cstr(ptr %cg, ptr @.s_exp_fn1)
  call void @ac_cstr(ptr %cg, ptr @.s_exp_nxt1)
  call void @ac_i64(ptr %cg, i64 %state_bytes)
  call void @ac_cstr(ptr %cg, ptr @.s_exp_nxt2)
  call void @ac_emit_memcpy(ptr %cg, i64 -2, i64 -1, i64 %state_bytes)
  call void @ac_emit_next_disj(ptr %cg, ptr %mod, ptr %next_node)
  call void @ac_cstr(ptr %cg, ptr @.s_ret_v)
  call void @ac_cstr(ptr %cg, ptr @.s_exp_batch)

  %f_fin = call i1 @ac_failed(ptr %cg)
  br i1 %f_fin, label %fail_ret, label %write_file

write_file:
  ; O_WRONLY | O_CREAT | O_TRUNC: macOS=0x601 (1537), Linux=0x241 (577)
  ; Use 1537 on macOS? Wait: let's check what src/codegen.ll uses for sys_open!
  %fd = call i32 @sys_open(ptr %out_path, i32 1537, i32 420)
  %fd_ok = icmp sge i32 %fd, 0
  br i1 %fd_ok, label %do_write, label %fail_ret

do_write:
  %dp_p = getelementptr inbounds %Buf, ptr %out_buf, i32 0, i32 0
  %dl_p = getelementptr inbounds %Buf, ptr %out_buf, i32 0, i32 1
  %dp = load ptr, ptr %dp_p, align 8
  %dl = load i64, ptr %dl_p, align 8
  call i64 @sys_write(i32 %fd, ptr %dp, i64 %dl)
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %out_buf)
  ret i32 0

fail_ret:
  call void @buf_free(ptr %out_buf)
  ret i32 -1
}

@.s_pct_st = private unnamed_addr constant [4 x i8] c"%st\00"

; =============================================================================
; Part 7: AOT Mode Control, Content-Hash Binary Cache, Compile & Exec Driver
; =============================================================================
@g_aot_cpu_mode        = global i32 0, align 4 ; 0=auto-tiered, 1=force --aot-cpu, -1=--no-aot
@g_aot_compact         = global i32 0, align 4 ; 0=64-bit dynamic fp, 1=compact tag mode
@g_aot_compact_bits    = global i32 0, align 4 ; 0=default(32 if compact else 64), 16|24|32|64|128
@g_aot_no_dense        = global i32 0, align 4 ; 1=--no-dense-bitmap
@g_aot_fp_bits         = global i32 0, align 4 ; 0=auto, 20..36=fixed 2^N slots
@g_aot_shards          = global i32 0, align 4 ; 0=auto, 1..64=power-of-2 NUMA/CCD shards
@g_aot_cache_mb        = global i32 0, align 4 ; 0=auto(25% RAM), >0=MB hot cache for --disk-dedup
@g_aot_max_ram_mb      = global i64 0, align 8 ; 0=auto(75% host RAM), >0=explicit MB RAM budget
@g_aot_compress_fr     = global i32 0, align 4 ; 1=--compress-frontier
@g_aot_workers_exp     = global i32 0, align 4 ; 1=user explicitly passed -workers
@g_aot_spill_dir       = global ptr null, align 8 ; null=anon RAM, non-null=file-backed spill dir
@g_aot_disk_dedup      = global ptr null, align 8 ; non-null=100B+ partitioned external disk dedup dir
@g_aot_ckpt_dir        = global ptr null, align 8 ; non-null=AOT checkpoint dir
@g_aot_recover_dir     = global ptr null, align 8 ; non-null=AOT recover dir
@g_aot_gpu_last_sb     = global i64 0, align 8    ; last packed state_bytes emitted by @aot_gpu_emit_mlir

define i64 @aot_gpu_last_state_bytes() {
entry:
  %v = load i64, ptr @g_aot_gpu_last_sb, align 8
  ret i64 %v
}

define i32 @aot_cpu_has_explicit_mem_cfg() {
entry:
  %mr = load i64, ptr @g_aot_max_ram_mb, align 8
  %b0 = icmp sgt i64 %mr, 0
  %sp = load ptr, ptr @g_aot_spill_dir, align 8
  %b1 = icmp ne ptr %sp, null
  %dd = load ptr, ptr @g_aot_disk_dedup, align 8
  %b2 = icmp ne ptr %dd, null
  %ck = load ptr, ptr @g_aot_ckpt_dir, align 8
  %b3 = icmp ne ptr %ck, null
  %rc = load ptr, ptr @g_aot_recover_dir, align 8
  %b4 = icmp ne ptr %rc, null
  %cp = load i32, ptr @g_aot_compact, align 4
  %b5 = icmp ne i32 %cp, 0
  %cb = load i32, ptr @g_aot_compact_bits, align 4
  %b6 = icmp ne i32 %cb, 0
  %fb = load i32, ptr @g_aot_fp_bits, align 4
  %b7 = icmp ne i32 %fb, 0
  %sh = load i32, ptr @g_aot_shards, align 4
  %b8 = icmp ne i32 %sh, 0
  %cm = load i32, ptr @g_aot_cache_mb, align 4
  %b9 = icmp ne i32 %cm, 0
  %cf = load i32, ptr @g_aot_compress_fr, align 4
  %b10 = icmp ne i32 %cf, 0
  %o0 = or i1 %b0, %b1
  %o1 = or i1 %b2, %b3
  %o2 = or i1 %b4, %b5
  %o3 = or i1 %b6, %b7
  %o4 = or i1 %b8, %b9
  %o5 = or i1 %o0, %o1
  %o6 = or i1 %o2, %o3
  %o7 = or i1 %o4, %b10
  %o8 = or i1 %o5, %o6
  %o9 = or i1 %o8, %o7
  %r  = zext i1 %o9 to i32
  ret i32 %r
}
@g_gpu_device_idx      = global i32 -1, align 4   ; -1=auto, >=0=explicit Vulkan device index
@g_gpu_ooc_mode        = global i32 1, align 4    ; 1=auto out-of-core GPU -> AOT handoff on VRAM EC=152 (default ON)
@g_aot_gpu_expand      = global ptr null, align 8 ; MLIR path for hybrid GPU-Expand + SSD disk-dedup co-processor

declare void @io_flush_all()
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare i64  @sys_execve(ptr, ptr, ptr)
declare ptr  @sys_get_envp()
declare void @sys_exit(i32) noreturn
declare ptr  @sys_temp_dir(ptr, i64)
declare i64  @sys_time_us()
declare i32  @sys_unlink(ptr)
declare i32  @sys_rename(ptr, ptr)

define void @aot_cpu_set_mode(i32 %mode) {
entry:
  store i32 %mode, ptr @g_aot_cpu_mode, align 4
  ret void
}

define i32 @aot_cpu_get_mode() {
entry:
  %m = load i32, ptr @g_aot_cpu_mode, align 4
  ret i32 %m
}

define void @aot_cpu_set_compact(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_compact, align 4
  ret void
}

define void @aot_cpu_set_compact_bits(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_compact_bits, align 4
  %is_cmp = icmp slt i32 %v, 64
  %c = zext i1 %is_cmp to i32
  store i32 %c, ptr @g_aot_compact, align 4
  ret void
}

define void @aot_cpu_set_no_dense(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_no_dense, align 4
  ret void
}

define void @aot_cpu_set_fp_bits(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_fp_bits, align 4
  ret void
}

define void @aot_cpu_set_shards(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_shards, align 4
  ret void
}

define void @aot_cpu_set_cache_mb(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_cache_mb, align 4
  ret void
}

define void @aot_cpu_set_gpu_expand(ptr %p) {
entry:
  store ptr %p, ptr @g_aot_gpu_expand, align 8
  ret void
}
define void @aot_cpu_set_max_ram_mb(i64 %v) {
entry:
  store i64 %v, ptr @g_aot_max_ram_mb, align 8
  ret void
}

define void @aot_cpu_set_compress_fr(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_compress_fr, align 4
  ret void
}

define void @aot_cpu_set_workers_explicit(i32 %v) {
entry:
  store i32 %v, ptr @g_aot_workers_exp, align 4
  ret void
}

define void @aot_cpu_set_spill_dir(ptr %dir) {
entry:
  store ptr %dir, ptr @g_aot_spill_dir, align 8
  ret void
}

define void @aot_cpu_set_disk_dedup(ptr %dir) {
entry:
  store ptr %dir, ptr @g_aot_disk_dedup, align 8
  ret void
}

define void @aot_cpu_set_ckpt_dir(ptr %dir) {
entry:
  store ptr %dir, ptr @g_aot_ckpt_dir, align 8
  ret void
}

define void @aot_cpu_set_recover_dir(ptr %dir) {
entry:
  store ptr %dir, ptr @g_aot_recover_dir, align 8
  ret void
}

define void @gpu_set_device_idx(i32 %idx) {
entry:
  store i32 %idx, ptr @g_gpu_device_idx, align 4
  ret void
}

define i32 @gpu_get_device_idx() {
entry:
  %v = load i32, ptr @g_gpu_device_idx, align 4
  ret i32 %v
}

define void @gpu_set_ooc_mode(i32 %v) {
entry:
  store i32 %v, ptr @g_gpu_ooc_mode, align 4
  ret void
}

define i32 @gpu_get_ooc_mode() {
entry:
  %v = load i32, ptr @g_gpu_ooc_mode, align 4
  ret i32 %v
}

; Format 64-bit hash as 16 lowercase hex chars into %dst
@.s_lhex     = private unnamed_addr constant [17 x i8] c"0123456789abcdef\00"
@.s_ac_pfx   = private unnamed_addr constant [14 x i8] c"irontla_aot9_\00"
@.s_ac_stgp  = private unnamed_addr constant [16 x i8] c"irontla_aot9_s_\00"
@.s_ac_rtp   = private unnamed_addr constant [12 x i8] c"irontla_rt_\00"
@.s_ac_tmp   = private unnamed_addr constant [6 x i8]  c".tmp.\00"
@.s_fl_gexp  = private unnamed_addr constant [13 x i8] c"--gpu-expand\00"
@.s_ext_ll   = private unnamed_addr constant [4 x i8]  c".ll\00"
@.s_ext_o    = private unnamed_addr constant [3 x i8]  c".o\00"
@.s_ext_bin  = private unnamed_addr constant [5 x i8]  c".bin\00"
@g_ac_tmp_seq = internal global i64 0, align 8
@.s_bin_sh   = private unnamed_addr constant [8 x i8]  c"/bin/sh\00"
@.s_dash_c   = private unnamed_addr constant [3 x i8]  c"-c\00"
@.s_fl_w     = private unnamed_addr constant [9 x i8]  c"-workers\00"
@.s_fl_auto  = private unnamed_addr constant [5 x i8]  c"auto\00"
@.s_fl_dl    = private unnamed_addr constant [10 x i8] c"-deadlock\00"
@.s_fl_dep   = private unnamed_addr constant [7 x i8]  c"-depth\00"
@.s_fl_cmp   = private unnamed_addr constant [10 x i8] c"--compact\00"
@.s_fl_cbits = private unnamed_addr constant [15 x i8] c"--compact-bits\00"
@.s_fl_ndb   = private unnamed_addr constant [18 x i8] c"--no-dense-bitmap\00"
@.s_fl_fpb   = private unnamed_addr constant [10 x i8] c"--fp-bits\00"
@.s_fl_shd   = private unnamed_addr constant [9 x i8]  c"--shards\00"
@.s_fl_cmb   = private unnamed_addr constant [11 x i8] c"--cache-mb\00"
@.s_fl_mram  = private unnamed_addr constant [10 x i8] c"--max-ram\00"
@.s_fl_cfr   = private unnamed_addr constant [20 x i8] c"--compress-frontier\00"
@.s_fl_spl   = private unnamed_addr constant [8 x i8]  c"--spill\00"
@.s_fl_dd    = private unnamed_addr constant [13 x i8] c"--disk-dedup\00"
@.s_fl_ckp   = private unnamed_addr constant [17 x i8] c"--checkpoint-dir\00"
@.s_fl_rcv   = private unnamed_addr constant [14 x i8] c"--recover-dir\00"

; Fast separate-compilation AOT pipeline: embedded aot_runtime.o (O3) + piped spec opt -O2 | llc -O2
@.s_rt_ext = private unnamed_addr constant [3 x i8]  c".o\00"
@.s_rt_fb  = private unnamed_addr constant [20 x i8] c"build/aot_runtime.o\00"
@.s_cmd1 = private unnamed_addr constant [65 x i8]  c"PATH=/opt/homebrew/opt/llvm/bin:$PATH opt -passes='default<O2>' \00"
@.s_cmd2 = private unnamed_addr constant [102 x i8] c" | PATH=/opt/homebrew/opt/llvm/bin:$PATH llc -O2 -mcpu=native -filetype=obj -relocation-model=pic -o \00"
@.s_cmd9 = private unnamed_addr constant [9 x i8]   c" && { O=\00"
@.s_cmd10= private unnamed_addr constant [5 x i8]   c"; B=\00"
@.s_cmd10t= private unnamed_addr constant [5 x i8]  c"; T=\00"
@.s_cmd10b= private unnamed_addr constant [5 x i8]  c"; R=\00"
@.s_cmd11= private unnamed_addr constant [278 x i8] c"; if [ \22$(uname -s)\22 = \22Darwin\22 ]; then clang -nostdlib -lSystem -e _start \22$O\22 \22$R\22 -o \22$T\22; else ld.lld -e _start \22$O\22 \22$R\22 -o \22$T\22 || clang -nostdlib -static -e _start \22$O\22 \22$R\22 -o \22$T\22 || ld -e _start \22$O\22 \22$R\22 -o \22$T\22; fi && mv -f \22$T\22 \22$B\22; rm -f \22$O\22 \22$T\22; } 2>/dev/null\00"

define internal i64 @ac_next_nonce(ptr %salt_ptr) {
entry:
  %us = call i64 @sys_time_us()
  %seq = atomicrmw add ptr @g_ac_tmp_seq, i64 1 monotonic, align 8
  %pi = ptrtoint ptr %salt_ptr to i64
  %h0 = xor i64 %us, -3750763034362895579
  %h1 = mul i64 %h0, 1099511628211
  %h2 = xor i64 %h1, %seq
  %h3 = mul i64 %h2, 1099511628211
  %h4 = xor i64 %h3, %pi
  %h5 = mul i64 %h4, 1099511628211
  ret i64 %h5
}

define internal i64 @ac_fmt_tmp_path(ptr %dst, ptr %pfx, i64 %plen, i64 %h, ptr %ext, i64 %elen) {
entry:
  %tdir = alloca [256 x i8], align 1
  %td = call ptr @sys_temp_dir(ptr %tdir, i64 256)
  %tdlen = call i64 @rt_strlen(ptr %td)
  call ptr @rt_memcpy(ptr %dst, ptr %td, i64 %tdlen)
  %slp = getelementptr inbounds i8, ptr %dst, i64 %tdlen
  store i8 47, ptr %slp, align 1
  %o1 = add i64 %tdlen, 1
  %pp = getelementptr inbounds i8, ptr %dst, i64 %o1
  call ptr @rt_memcpy(ptr %pp, ptr %pfx, i64 %plen)
  %o2 = add i64 %o1, %plen
  %hp = getelementptr inbounds i8, ptr %dst, i64 %o2
  call void @ac_fmt_hex64(ptr %hp, i64 %h)
  %o3 = add i64 %o2, 16
  %ep = getelementptr inbounds i8, ptr %dst, i64 %o3
  call ptr @rt_memcpy(ptr %ep, ptr %ext, i64 %elen)
  %o4 = add i64 %o3, %elen
  %np = getelementptr inbounds i8, ptr %dst, i64 %o4
  store i8 0, ptr %np, align 1
  ret i64 %o4
}

define internal i64 @ac_ensure_aot_rt(ptr %out_path) {
entry:
  %rt_len = load i64, ptr @g_aot_rt_len, align 8
  %has_rt = icmp sgt i64 %rt_len, 0
  br i1 %has_rt, label %mk_path, label %use_fb
mk_path:
  %rt_h = call i64 @ac_fnv1a_bytes(ptr @g_aot_rt_data, i64 %rt_len)
  %out_len = call i64 @ac_fmt_tmp_path(ptr %out_path, ptr @.s_ac_rtp, i64 11, i64 %rt_h, ptr @.s_rt_ext, i64 2)
  %cfd = call i32 @sys_open(ptr %out_path, i32 0, i32 0)
  %hit = icmp sge i32 %cfd, 0
  br i1 %hit, label %cache_hit, label %write_rt
cache_hit:
  call i32 @sys_close(i32 %cfd)
  ret i64 %out_len
write_rt:
  %tbuf = alloca [512 x i8], align 1
  call ptr @rt_memcpy(ptr %tbuf, ptr %out_path, i64 %out_len)
  %tp = getelementptr inbounds i8, ptr %tbuf, i64 %out_len
  call ptr @rt_memcpy(ptr %tp, ptr @.s_ac_tmp, i64 5)
  %nonce = call i64 @ac_next_nonce(ptr %tbuf)
  %o4 = add i64 %out_len, 5
  %hp2 = getelementptr inbounds i8, ptr %tbuf, i64 %o4
  call void @ac_fmt_hex64(ptr %hp2, i64 %nonce)
  %o5 = add i64 %o4, 16
  %np2 = getelementptr inbounds i8, ptr %tbuf, i64 %o5
  store i8 0, ptr %np2, align 1
  %wfd = call i32 @sys_open(ptr %tbuf, i32 1537, i32 420)
  %wok = icmp sge i32 %wfd, 0
  br i1 %wok, label %wloop, label %use_fb
wloop:
  %off = phi i64 [ 0, %write_rt ], [ %off1, %wcont ]
  %rem = sub i64 %rt_len, %off
  %done = icmp sle i64 %rem, 0
  br i1 %done, label %wdone, label %wstep
wstep:
  %src = getelementptr inbounds i8, ptr @g_aot_rt_data, i64 %off
  %nw = call i64 @sys_write(i32 %wfd, ptr %src, i64 %rem)
  %good = icmp sgt i64 %nw, 0
  br i1 %good, label %wcont, label %wdone
wcont:
  %off1 = add i64 %off, %nw
  br label %wloop
wdone:
  call i32 @sys_close(i32 %wfd)
  %full = icmp eq i64 %off, %rt_len
  br i1 %full, label %do_ren, label %fail_unlk
do_ren:
  %rr = call i32 @sys_rename(ptr %tbuf, ptr %out_path)
  %rok = icmp eq i32 %rr, 0
  br i1 %rok, label %ret_ok, label %fail_unlk
fail_unlk:
  call i32 @sys_unlink(ptr %tbuf)
  %rfd = call i32 @sys_open(ptr %out_path, i32 0, i32 0)
  %rhit = icmp sge i32 %rfd, 0
  br i1 %rhit, label %race_hit, label %use_fb
race_hit:
  call i32 @sys_close(i32 %rfd)
  ret i64 %out_len
ret_ok:
  ret i64 %out_len
use_fb:
  call ptr @rt_memcpy(ptr %out_path, ptr @.s_rt_fb, i64 20)
  ret i64 19
}

define internal i64 @ac_fnv1a_bytes(ptr %data, i64 %len) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %body ]
  %h = phi i64 [ -3750763034362895579, %entry ], [ %h2, %body ]
  %d = icmp sge i64 %i, %len
  br i1 %d, label %done, label %body
body:
  %p = getelementptr inbounds i8, ptr %data, i64 %i
  %b = load i8, ptr %p, align 1
  %b64 = zext i8 %b to i64
  %h1 = xor i64 %h, %b64
  %h2 = mul i64 %h1, 1099511628211
  %i1 = add i64 %i, 1
  br label %loop
done:
  ret i64 %h
}

define internal void @ac_fmt_hex64(ptr %dst, i64 %v) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %body ]
  %d = icmp sge i64 %i, 16
  br i1 %d, label %done, label %body
body:
  %sh0 = sub i64 15, %i
  %sh = shl i64 %sh0, 2
  %nib0 = lshr i64 %v, %sh
  %nib = and i64 %nib0, 15
  %hp = getelementptr inbounds [17 x i8], ptr @.s_lhex, i64 0, i64 %nib
  %hc = load i8, ptr %hp, align 1
  %dp = getelementptr inbounds i8, ptr %dst, i64 %i
  store i8 %hc, ptr %dp, align 1
  %i1 = add i64 %i, 1
  br label %loop
done:
  ret void
}

define internal void @ac_fmt_i64_cstr(ptr %dst, i64 %val) {
entry:
  %tmp = alloca [32 x i8], align 1
  %is0 = icmp eq i64 %val, 0
  br i1 %is0, label %z, label %nz
z:
  store i8 48, ptr %dst, align 1
  %d1 = getelementptr inbounds i8, ptr %dst, i64 1
  store i8 0, ptr %d1, align 1
  ret void
nz:
  br label %loop
loop:
  %u = phi i64 [ %val, %nz ], [ %uq, %loop ]
  %idx = phi i64 [ 31, %nz ], [ %idx1, %loop ]
  %ur = urem i64 %u, 10
  %uq = udiv i64 %u, 10
  %d8 = trunc i64 %ur to i8
  %ch = add i8 %d8, 48
  %tp = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx
  store i8 %ch, ptr %tp, align 1
  %idx1 = sub i64 %idx, 1
  %done = icmp eq i64 %uq, 0
  br i1 %done, label %copy, label %loop
copy:
  %cnt = sub i64 32, %idx
  %src = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx
  call ptr @rt_memcpy(ptr %dst, ptr %src, i64 %cnt)
  %endp = getelementptr inbounds i8, ptr %dst, i64 %cnt
  store i8 0, ptr %endp, align 1
  ret void
}

; Emit IR, cache/compile native binary, and run it!
; Returns >= 0 (exact TLC exit code: 0, 11, 12) if AOT succeeded, or -1 to fall back to interpreter.
define i32 @aot_cpu_run(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %init_list, ptr %next_node, ptr %sym_perms, i64 %num_perms, i32 %num_workers, i32 %check_deadlock, i64 %max_depth) {
entry:
  %tmp_ll = alloca [512 x i8], align 1
  %stg_nonce = call i64 @ac_next_nonce(ptr %tmp_ll)
  %tmp_ll_len = call i64 @ac_fmt_tmp_path(ptr %tmp_ll, ptr @.s_ac_stgp, i64 15, i64 %stg_nonce, ptr @.s_ext_ll, i64 3)

  %erc = call i32 @aot_cpu_emit_ll(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %init_list, ptr %next_node, ptr %sym_perms, i64 %num_perms, ptr %tmp_ll)
  %eok = icmp eq i32 %erc, 0
  br i1 %eok, label %hash_ll, label %ret_fb

ret_fb:
  call i32 @sys_unlink(ptr %tmp_ll)
  ret i32 -1

hash_ll:
  ; Read staged .ll to compute 64-bit content hash for cache key
  %fd = call i32 @sys_open(ptr %tmp_ll, i32 0, i32 0)
  %fd_ok = icmp sge i32 %fd, 0
  br i1 %fd_ok, label %read_hash, label %ret_fb

read_hash:
  %rbuf = alloca [4096 x i8], align 8
  br label %rh_loop

rh_loop:
  %h = phi i64 [ -3750763034362895579, %read_hash ], [ %h_nxt, %rh_mix ]
  %nr = call i64 @sys_read(i32 %fd, ptr %rbuf, i64 4096)
  %got = icmp sgt i64 %nr, 0
  br i1 %got, label %rh_mix, label %rh_done

rh_mix:
  %hb = call i64 @ac_fnv1a_bytes(ptr %rbuf, i64 %nr)
  %h1 = xor i64 %h, %hb
  %h_nxt = mul i64 %h1, 1099511628211
  br label %rh_loop

rh_done:
  call i32 @sys_close(i32 %fd)
  %rt_len_k = load i64, ptr @g_aot_rt_len, align 8
  %has_rt_k = icmp sgt i64 %rt_len_k, 0
  br i1 %has_rt_k, label %rh_mix_rt, label %rh_mk_binp

rh_mix_rt:
  %rt_hk = call i64 @ac_fnv1a_bytes(ptr @g_aot_rt_data, i64 %rt_len_k)
  %h_rt1 = xor i64 %h, %rt_hk
  %h_rt2 = mul i64 %h_rt1, 1099511628211
  br label %rh_mk_binp

rh_mk_binp:
  %h_fin = phi i64 [ %h, %rh_done ], [ %h_rt2, %rh_mix_rt ]
  ; Build "<tdir>/irontla_aot9_<16hex>.bin"
  %binp = alloca [512 x i8], align 1
  %binp_len = call i64 @ac_fmt_tmp_path(ptr %binp, ptr @.s_ac_pfx, i64 13, i64 %h_fin, ptr @.s_ext_bin, i64 4)

  ; Check cache hit: can we open binp O_RDONLY?
  %cfd = call i32 @sys_open(ptr %binp, i32 0, i32 0)
  %hit = icmp sge i32 %cfd, 0
  br i1 %hit, label %cache_hit, label %do_compile

cache_hit:
  call i32 @sys_close(i32 %cfd)
  call i32 @sys_unlink(ptr %tmp_ll)
  br label %run_bin

do_compile:
  ; Extract embedded aot_runtime.o to <tdir>/irontla_rt_<hash>.o (cached across runs)
  %rt_path = alloca [512 x i8], align 1
  %rt_plen = call i64 @ac_ensure_aot_rt(ptr %rt_path)
  %objp = alloca [512 x i8], align 1
  %tmp_binp = alloca [512 x i8], align 1
  %cmp_nonce = call i64 @ac_next_nonce(ptr %objp)
  %objp_len = call i64 @ac_fmt_tmp_path(ptr %objp, ptr @.s_ac_pfx, i64 13, i64 %cmp_nonce, ptr @.s_ext_o, i64 2)
  call ptr @rt_memcpy(ptr %tmp_binp, ptr %binp, i64 %binp_len)
  %tb_tp = getelementptr inbounds i8, ptr %tmp_binp, i64 %binp_len
  call ptr @rt_memcpy(ptr %tb_tp, ptr @.s_ac_tmp, i64 5)
  %tb_o2 = add i64 %binp_len, 5
  %tb_hp = getelementptr inbounds i8, ptr %tmp_binp, i64 %tb_o2
  call void @ac_fmt_hex64(ptr %tb_hp, i64 %cmp_nonce)
  %tb_o3 = add i64 %tb_o2, 16
  %tb_np = getelementptr inbounds i8, ptr %tmp_binp, i64 %tb_o3
  store i8 0, ptr %tb_np, align 1
  ; Build shell compile command in %Buf
  %cbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %cbuf, i64 1024)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd1, i64 64)
  call i32 @buf_push_bytes(ptr %cbuf, ptr %tmp_ll, i64 %tmp_ll_len)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd2, i64 101)
  call i32 @buf_push_bytes(ptr %cbuf, ptr %objp, i64 %objp_len)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd9, i64 8)
  call i32 @buf_push_bytes(ptr %cbuf, ptr %objp, i64 %objp_len)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd10, i64 4)
  call i32 @buf_push_bytes(ptr %cbuf, ptr %binp, i64 %binp_len)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd10t, i64 4)
  call i32 @buf_push_bytes(ptr %cbuf, ptr %tmp_binp, i64 %tb_o3)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd10b, i64 4)
  call i32 @buf_push_bytes(ptr %cbuf, ptr %rt_path, i64 %rt_plen)
  call i32 @buf_push_bytes(ptr %cbuf, ptr @.s_cmd11, i64 278) ; includes NUL

  %cmd_p = load ptr, ptr %cbuf, align 8
  %envp = call ptr @sys_get_envp()
  %sh_argv = alloca [4 x ptr], align 8
  store ptr @.s_bin_sh, ptr %sh_argv, align 8
  %sa1 = getelementptr inbounds [4 x ptr], ptr %sh_argv, i64 0, i64 1
  store ptr @.s_dash_c, ptr %sa1, align 8
  %sa2 = getelementptr inbounds [4 x ptr], ptr %sh_argv, i64 0, i64 2
  store ptr %cmd_p, ptr %sa2, align 8
  %sa3 = getelementptr inbounds [4 x ptr], ptr %sh_argv, i64 0, i64 3
  store ptr null, ptr %sa3, align 8

  %cpid = call i32 @sys_fork()
  %c_fork_err = icmp slt i32 %cpid, 0
  br i1 %c_fork_err, label %c_fork_fail, label %c_fork_ok

c_fork_fail:
  call void @buf_free(ptr %cbuf)
  br label %ret_fb

c_fork_ok:
  %c_is_ch = icmp eq i32 %cpid, 0
  br i1 %c_is_ch, label %c_exec, label %c_wait

c_exec:
  call i64 @sys_execve(ptr @.s_bin_sh, ptr %sh_argv, ptr %envp)
  call void @sys_exit(i32 127)
  unreachable

c_wait:
  %cstat = alloca i32, align 4
  store i32 -1, ptr %cstat, align 4
  %cw_rc = call i32 @sys_wait4(i32 %cpid, ptr %cstat)
  call void @buf_free(ptr %cbuf)
  call i32 @sys_unlink(ptr %tmp_ll)
  %cs = load i32, ptr %cstat, align 4
  %cw_ok = icmp sge i32 %cw_rc, 0
  %cs_zero = icmp eq i32 %cs, 0
  %c_ok = and i1 %cw_ok, %cs_zero
  br i1 %c_ok, label %run_bin, label %ret_fb

run_bin:
  ; Build argv for native binary with auto-adaptive defaults (-workers auto unless explicitly set)
  %wbuf = alloca [32 x i8], align 1
  %dbuf = alloca [32 x i8], align 1
  %fbuf = alloca [32 x i8], align 1
  %cbuf_b = alloca [32 x i8], align 1
  %sbuf = alloca [32 x i8], align 1
  %mbuf = alloca [32 x i8], align 1
  %nw64 = sext i32 %num_workers to i64
  call void @ac_fmt_i64_cstr(ptr %wbuf, i64 %nw64)
  %w_exp = load i32, ptr @g_aot_workers_exp, align 4
  %use_auto_w = icmp eq i32 %w_exp, 0
  %w_arg_str = select i1 %use_auto_w, ptr @.s_fl_auto, ptr %wbuf

  %r_argv = alloca [32 x ptr], align 8
  store ptr %binp, ptr %r_argv, align 8
  %ra1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 1
  store ptr @.s_fl_w, ptr %ra1, align 8
  %ra2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 2
  store ptr %w_arg_str, ptr %ra2, align 8
  %idx_p = alloca i64, align 8
  store i64 3, ptr %idx_p, align 8

  %no_dl = icmp eq i32 %check_deadlock, 0
  br i1 %no_dl, label %add_dl, label %chk_dep_arg
add_dl:
  %i0 = load i64, ptr %idx_p, align 8
  %pdl = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %i0
  store ptr @.s_fl_dl, ptr %pdl, align 8
  %i1 = add i64 %i0, 1
  store i64 %i1, ptr %idx_p, align 8
  br label %chk_dep_arg

chk_dep_arg:
  %has_d = icmp sgt i64 %max_depth, 0
  br i1 %has_d, label %add_dep, label %chk_cmp_arg
add_dep:
  call void @ac_fmt_i64_cstr(ptr %dbuf, i64 %max_depth)
  %id0 = load i64, ptr %idx_p, align 8
  %pdp1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %id0
  store ptr @.s_fl_dep, ptr %pdp1, align 8
  %id1 = add i64 %id0, 1
  %pdp2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %id1
  store ptr %dbuf, ptr %pdp2, align 8
  %id2 = add i64 %id1, 1
  store i64 %id2, ptr %idx_p, align 8
  br label %chk_cmp_arg

chk_cmp_arg:
  %use_cmp = load i32, ptr @g_aot_compact, align 4
  %has_cmp = icmp ne i32 %use_cmp, 0
  br i1 %has_cmp, label %add_cmp, label %chk_cbits_arg
add_cmp:
  %ic0 = load i64, ptr %idx_p, align 8
  %pcmp = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ic0
  store ptr @.s_fl_cmp, ptr %pcmp, align 8
  %ic1 = add i64 %ic0, 1
  store i64 %ic1, ptr %idx_p, align 8
  br label %chk_cbits_arg

chk_cbits_arg:
  %use_ndb = load i32, ptr @g_aot_no_dense, align 4
  %has_ndb = icmp ne i32 %use_ndb, 0
  br i1 %has_ndb, label %add_ndb, label %chk_cbits_arg2
add_ndb:
  %ind0 = load i64, ptr %idx_p, align 8
  %pndb = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ind0
  store ptr @.s_fl_ndb, ptr %pndb, align 8
  %ind1 = add i64 %ind0, 1
  store i64 %ind1, ptr %idx_p, align 8
  br label %chk_cbits_arg2
chk_cbits_arg2:
  %use_cb = load i32, ptr @g_aot_compact_bits, align 4
  %has_cb = icmp sgt i32 %use_cb, 0
  br i1 %has_cb, label %add_cbits, label %chk_fpb_arg
add_cbits:
  %cb64 = sext i32 %use_cb to i64
  call void @ac_fmt_i64_cstr(ptr %cbuf_b, i64 %cb64)
  %icb0 = load i64, ptr %idx_p, align 8
  %pcb1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %icb0
  store ptr @.s_fl_cbits, ptr %pcb1, align 8
  %icb1 = add i64 %icb0, 1
  %pcb2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %icb1
  store ptr %cbuf_b, ptr %pcb2, align 8
  %icb2 = add i64 %icb1, 1
  store i64 %icb2, ptr %idx_p, align 8
  br label %chk_fpb_arg

chk_fpb_arg:
  %use_fpb = load i32, ptr @g_aot_fp_bits, align 4
  %has_fpb = icmp sgt i32 %use_fpb, 0
  br i1 %has_fpb, label %add_fpb, label %chk_shd_arg
add_fpb:
  %fpb64 = sext i32 %use_fpb to i64
  call void @ac_fmt_i64_cstr(ptr %fbuf, i64 %fpb64)
  %if0 = load i64, ptr %idx_p, align 8
  %pfp1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %if0
  store ptr @.s_fl_fpb, ptr %pfp1, align 8
  %if1 = add i64 %if0, 1
  %pfp2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %if1
  store ptr %fbuf, ptr %pfp2, align 8
  %if2 = add i64 %if1, 1
  store i64 %if2, ptr %idx_p, align 8
  br label %chk_shd_arg

chk_shd_arg:
  %use_shd = load i32, ptr @g_aot_shards, align 4
  %has_shd = icmp sgt i32 %use_shd, 0
  br i1 %has_shd, label %add_shd, label %chk_cmb_arg
add_shd:
  %shd64 = sext i32 %use_shd to i64
  call void @ac_fmt_i64_cstr(ptr %sbuf, i64 %shd64)
  %ish0 = load i64, ptr %idx_p, align 8
  %psh1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ish0
  store ptr @.s_fl_shd, ptr %psh1, align 8
  %ish1 = add i64 %ish0, 1
  %psh2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ish1
  store ptr %sbuf, ptr %psh2, align 8
  %ish2 = add i64 %ish1, 1
  store i64 %ish2, ptr %idx_p, align 8
  br label %chk_cmb_arg

chk_cmb_arg:
  %use_cmb = load i32, ptr @g_aot_cache_mb, align 4
  %has_cmb = icmp sgt i32 %use_cmb, 0
  br i1 %has_cmb, label %add_cmb, label %chk_mram_arg
add_cmb:
  %cmb64 = sext i32 %use_cmb to i64
  call void @ac_fmt_i64_cstr(ptr %mbuf, i64 %cmb64)
  %icm0 = load i64, ptr %idx_p, align 8
  %pcm1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %icm0
  store ptr @.s_fl_cmb, ptr %pcm1, align 8
  %icm1 = add i64 %icm0, 1
  %pcm2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %icm1
  store ptr %mbuf, ptr %pcm2, align 8
  %icm2 = add i64 %icm1, 1
  store i64 %icm2, ptr %idx_p, align 8
  br label %chk_mram_arg

chk_mram_arg:
  %use_mram = load i64, ptr @g_aot_max_ram_mb, align 8
  %has_mram = icmp sgt i64 %use_mram, 0
  br i1 %has_mram, label %add_mram, label %chk_cfr_arg
add_mram:
  %mrbuf = alloca [32 x i8], align 1
  call void @ac_fmt_i64_cstr(ptr %mrbuf, i64 %use_mram)
  %imr0 = load i64, ptr %idx_p, align 8
  %pmr1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %imr0
  store ptr @.s_fl_mram, ptr %pmr1, align 8
  %imr1 = add i64 %imr0, 1
  %pmr2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %imr1
  store ptr %mrbuf, ptr %pmr2, align 8
  %imr2 = add i64 %imr1, 1
  store i64 %imr2, ptr %idx_p, align 8
  br label %chk_cfr_arg

chk_cfr_arg:
  %use_cfr = load i32, ptr @g_aot_compress_fr, align 4
  %has_cfr = icmp ne i32 %use_cfr, 0
  br i1 %has_cfr, label %add_cfr, label %chk_spl_arg
add_cfr:
  %ifr0 = load i64, ptr %idx_p, align 8
  %pfr = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ifr0
  store ptr @.s_fl_cfr, ptr %pfr, align 8
  %ifr1 = add i64 %ifr0, 1
  store i64 %ifr1, ptr %idx_p, align 8
  br label %chk_spl_arg

chk_spl_arg:
  %use_spl = load ptr, ptr @g_aot_spill_dir, align 8
  %has_spl = icmp ne ptr %use_spl, null
  br i1 %has_spl, label %add_spl, label %chk_dd_arg
add_spl:
  %is0 = load i64, ptr %idx_p, align 8
  %psp1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %is0
  store ptr @.s_fl_spl, ptr %psp1, align 8
  %is1 = add i64 %is0, 1
  %psp2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %is1
  store ptr %use_spl, ptr %psp2, align 8
  %is2 = add i64 %is1, 1
  store i64 %is2, ptr %idx_p, align 8
  br label %chk_dd_arg

chk_dd_arg:
  %use_dd = load ptr, ptr @g_aot_disk_dedup, align 8
  %has_dd = icmp ne ptr %use_dd, null
  br i1 %has_dd, label %add_dd, label %chk_ckp_arg
add_dd:
  %idd0 = load i64, ptr %idx_p, align 8
  %pdd1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %idd0
  store ptr @.s_fl_dd, ptr %pdd1, align 8
  %idd1 = add i64 %idd0, 1
  %pdd2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %idd1
  store ptr %use_dd, ptr %pdd2, align 8
  %idd2 = add i64 %idd1, 1
  store i64 %idd2, ptr %idx_p, align 8
  br label %chk_ckp_arg

chk_ckp_arg:
  %use_ckp = load ptr, ptr @g_aot_ckpt_dir, align 8
  %has_ckp = icmp ne ptr %use_ckp, null
  br i1 %has_ckp, label %add_ckp, label %chk_rcv_arg
add_ckp:
  %ick0 = load i64, ptr %idx_p, align 8
  %pck1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ick0
  store ptr @.s_fl_ckp, ptr %pck1, align 8
  %ick1 = add i64 %ick0, 1
  %pck2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ick1
  store ptr %use_ckp, ptr %pck2, align 8
  %ick2 = add i64 %ick1, 1
  store i64 %ick2, ptr %idx_p, align 8
  br label %chk_rcv_arg

chk_rcv_arg:
  %use_rcv = load ptr, ptr @g_aot_recover_dir, align 8
  %has_rcv = icmp ne ptr %use_rcv, null
  br i1 %has_rcv, label %add_rcv, label %chk_gexp_arg
add_rcv:
  %irc0 = load i64, ptr %idx_p, align 8
  %prc1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %irc0
  store ptr @.s_fl_rcv, ptr %prc1, align 8
  %irc1 = add i64 %irc0, 1
  %prc2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %irc1
  store ptr %use_rcv, ptr %prc2, align 8
  %irc2 = add i64 %irc1, 1
  store i64 %irc2, ptr %idx_p, align 8
  br label %chk_gexp_arg

chk_gexp_arg:
  %use_gexp = load ptr, ptr @g_aot_gpu_expand, align 8
  %has_gexp = icmp ne ptr %use_gexp, null
  br i1 %has_gexp, label %add_gexp, label %term_argv
add_gexp:
  %ige0 = load i64, ptr %idx_p, align 8
  %pge1 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ige0
  store ptr @.s_fl_gexp, ptr %pge1, align 8
  %ige1 = add i64 %ige0, 1
  %pge2 = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %ige1
  store ptr %use_gexp, ptr %pge2, align 8
  %ige2 = add i64 %ige1, 1
  store i64 %ige2, ptr %idx_p, align 8
  br label %term_argv

term_argv:
  %iend = load i64, ptr %idx_p, align 8
  %pend = getelementptr inbounds [32 x ptr], ptr %r_argv, i64 0, i64 %iend
  store ptr null, ptr %pend, align 8

  call void @io_flush_all()
  %envp2 = call ptr @sys_get_envp()
  %rpid = call i32 @sys_fork()
  %r_fork_err = icmp slt i32 %rpid, 0
  br i1 %r_fork_err, label %r_err_ret, label %r_fork_ok

r_err_ret:
  ret i32 -1

r_fork_ok:
  %r_is_ch = icmp eq i32 %rpid, 0
  br i1 %r_is_ch, label %r_exec, label %r_wait

r_exec:
  call i64 @sys_execve(ptr %binp, ptr %r_argv, ptr %envp2)
  call void @sys_exit(i32 127)
  unreachable

r_wait:
  %rstat = alloca i32, align 4
  store i32 -1, ptr %rstat, align 4
  %rw_rc = call i32 @sys_wait4(i32 %rpid, ptr %rstat)
  %rw_err = icmp slt i32 %rw_rc, 0
  br i1 %rw_err, label %r_err_ret, label %r_wait_ok

r_wait_ok:
  %rs = load i32, ptr %rstat, align 4
  %sig = and i32 %rs, 127
  %is_sig = icmp ne i32 %sig, 0
  br i1 %is_sig, label %r_wait_sig, label %r_wait_exit
r_wait_sig:
  %sig_rc = add i32 %sig, 128
  ret i32 %sig_rc
r_wait_exit:
  %rc_raw = lshr i32 %rs, 8
  %rc = and i32 %rc_raw, 255
  ret i32 %rc
}

declare i64 @sys_read(i32, ptr, i64)

; =============================================================================
; Part 7: Packed-State GPU MLIR Emitter (@aot_gpu_emit_mlir)
; =============================================================================
; Emits a portable MLIR `gpu.module` using the exact same TypeOK/Init-guided
; packed state schema, constant folding, expression/action compiler, and
; SYMMETRY orbit canonicalization as @aot_cpu_emit_ll, targeting:
;   - Vulkan / SPIR-V / MoltenVK (Apple Silicon Metal, NVIDIA, AMD, Intel)
;   - NVIDIA CUDA NVPTX (sm_80)
;   - AMD ROCm ROCDL / AMDGPU (gfx90a)
; =============================================================================

@.mg_meta1 = private unnamed_addr constant [27 x i8] c"// IRONTLA_GPU_META nvars=\00"
@.mg_meta2 = private unnamed_addr constant [15 x i8] c" packed_words=\00"
@.mg_meta3 = private unnamed_addr constant [51 x i8] c" init_wg=1 dedup=hash single_step=1 visited_words=\00"
@.mg_meta4 = private unnamed_addr constant [15 x i8] c" max_frontier=\00"
@.mg_meta5 = private unnamed_addr constant [10 x i8] c" has_inv=\00"
@.mg_meta6 = private unnamed_addr constant [17 x i8] c" check_deadlock=\00"
@.mg_meta7 = private unnamed_addr constant [12 x i8] c" var_names=\00"
@.mg_meta8 = private unnamed_addr constant [12 x i8] c" inv_names=\00"

@.mg_mod_hdr = private unnamed_addr constant [292 x i8] c"module attributes {gpu.container_module, spirv.target_env = #spirv.target_env<#spirv.vce<v1.3, [Shader, Int64], [SPV_KHR_storage_buffer_storage_class]>, #spirv.resource_limits<max_compute_workgroup_invocations = 256, max_compute_workgroup_size = [256, 1, 1]>>} {\0A  gpu.module @tla_kernels {\0A\00"
@.mg_mod_end = private unnamed_addr constant [7 x i8] c"  }\0A}\0A\00"

@.mg_fn_hraw = private unnamed_addr constant [92 x i8] c"    func.func private @aot_hash_raw_gpu(%scratch: memref<1024xi32, 6>, %cur: i64) -> i64 {\0A\00"
@.mg_fn_hash = private unnamed_addr constant [88 x i8] c"    func.func private @aot_hash_gpu(%scratch: memref<1024xi32, 6>, %cur: i64) -> i64 {\0A\00"
@.mg_fn_invs = private unnamed_addr constant [94 x i8] c"    func.func private @aot_check_invs_gpu(%scratch: memref<1024xi32, 6>, %cur: i64) -> i64 {\0A\00"
@.mg_fn_next = private unnamed_addr constant [166 x i8] c"    func.func private @aot_next_gpu(%scratch: memref<1024xi32, 6>, %cur: i64, %nxt: i64, %front_out: memref<?xi32>, %visited: memref<?xi32>, %ctrl: memref<?xi32>) {\0A\00"
@.mg_ret_v = private unnamed_addr constant [14 x i8] c"      return\0A\00"
@.mg_ret_i64 = private unnamed_addr constant [14 x i8] c"      return \00"
@.mg_fn_end = private unnamed_addr constant [7 x i8] c"    }\0A\00"
@.mg_call_hr1 = private unnamed_addr constant [42 x i8] c" = func.call @aot_hash_raw_gpu(%scratch, \00"
@.mg_call_hr2 = private unnamed_addr constant [39 x i8] c") : (memref<1024xi32, 6>, i64) -> i64\0A\00"
@.mg_ult_cmp = private unnamed_addr constant [17 x i8] c"arith.cmpi ult, \00"

; @aot_emit_gpu template (invariants checked ONCE at pop in @bfs_step!; supports ctrl[15]=1 OOC GPU-expand mode!)
@.mg_emit_a = private unnamed_addr constant [3044 x i8] c"    func.func private @aot_emit_gpu(%scratch: memref<1024xi32, 6>, %nxt: i64, %front_out: memref<?xi32>, %visited: memref<?xi32>, %ctrl: memref<?xi32>) {\0A      %lg_idx = arith.constant 1023 : index\0A      %lg_0 = memref.load %scratch[%lg_idx] : memref<1024xi32, 6>\0A      %lg_c1 = arith.constant 1 : i32\0A      %lg_1 = arith.addi %lg_0, %lg_c1 : i32\0A      memref.store %lg_1, %scratch[%lg_idx] : memref<1024xi32, 6>\0A      %fp0 = func.call @aot_hash_gpu(%scratch, %nxt) : (memref<1024xi32, 6>, i64) -> i64\0A      %c0_64 = arith.constant 0 : i64\0A      %c1_64 = arith.constant 1 : i64\0A      %fp_z = arith.cmpi eq, %fp0, %c0_64 : i64\0A      %fp = arith.select %fp_z, %c1_64, %fp0 : i64\0A      %c0_32 = arith.constant 0 : i32\0A      %c1_32 = arith.constant 1 : i32\0A      %ci15 = arith.constant 15 : index\0A      %ooc_v = memref.load %ctrl[%ci15] : memref<?xi32>\0A      %is_ooc = arith.cmpi ne, %ooc_v, %c0_32 : i32\0A      scf.if %is_ooc {\0A        %fp_lo = arith.trunci %fp : i64 to i32\0A        %c32_64 = arith.constant 32 : i64\0A        %fp_hi64 = arith.shrui %fp, %c32_64 : i64\0A        %fp_hi = arith.trunci %fp_hi64 : i64 to i32\0A        %hcm64 = arith.constant 134217726 : i64\0A        %hslot64 = arith.andi %fp, %hcm64 : i64\0A        %hslot_i = arith.index_cast %hslot64 : i64 to index\0A        %c2_i = arith.constant 2 : index\0A        %c1_i = arith.constant 1 : index\0A        %c3_i = arith.constant 3 : index\0A        %s0 = arith.muli %hslot_i, %c2_i : index\0A        %s1 = arith.addi %s0, %c1_i : index\0A        %s2 = arith.addi %s0, %c2_i : index\0A        %s3 = arith.addi %s0, %c3_i : index\0A        %v0_lo = memref.load %visited[%s0] : memref<?xi32>\0A        %v0_hi = memref.load %visited[%s1] : memref<?xi32>\0A        %v1_lo = memref.load %visited[%s2] : memref<?xi32>\0A        %v1_hi = memref.load %visited[%s3] : memref<?xi32>\0A        %e0_lo = arith.cmpi eq, %v0_lo, %fp_lo : i32\0A        %e0_hi = arith.cmpi eq, %v0_hi, %fp_hi : i32\0A        %hit0 = arith.andi %e0_lo, %e0_hi : i1\0A        %e1_lo = arith.cmpi eq, %v1_lo, %fp_lo : i32\0A        %e1_hi = arith.cmpi eq, %v1_hi, %fp_hi : i32\0A        %hit1 = arith.andi %e1_lo, %e1_hi : i1\0A        %hc_hit = arith.ori %hit0, %hit1 : i1\0A        scf.if %hc_hit {\0A        } else {\0A          %c48_64 = arith.constant 48 : i64\0A          %rbit = arith.shrui %fp, %c48_64 : i64\0A          %r1 = arith.andi %rbit, %c1_64 : i64\0A          %use_w1 = arith.cmpi ne, %r1, %c0_64 : i64\0A          %w_lo = arith.select %use_w1, %s2, %s0 : index\0A          %w_hi = arith.select %use_w1, %s3, %s1 : index\0A          memref.store %fp_lo, %visited[%w_lo] : memref<?xi32>\0A          memref.store %fp_hi, %visited[%w_hi] : memref<?xi32>\0A          %ci1_o = arith.constant 1 : index\0A          %ci9_o = arith.constant 9 : index\0A          %ci16_o = arith.constant 16 : index\0A          %pos_o = memref.atomic_rmw addi %c1_32, %ctrl[%ci1_o] : (i32, memref<?xi32>) -> i32\0A          %maxo = memref.load %ctrl[%ci16_o] : memref<?xi32>\0A          %pok_o = arith.cmpi slt, %pos_o, %maxo : i32\0A          scf.if %pok_o {\0A            %pw_o = arith.constant \00"
@.mg_emit_ooc2 = private unnamed_addr constant [1353 x i8] c" : index\0A            %rw_o = arith.addi %pw_o, %c2_i : index\0A            %pos_oi = arith.index_cast %pos_o : i32 to index\0A            %fbase_o = arith.muli %pos_oi, %rw_o : index\0A            memref.store %fp_lo, %front_out[%fbase_o] : memref<?xi32>\0A            %fbase_o1 = arith.addi %fbase_o, %c1_i : index\0A            memref.store %fp_hi, %front_out[%fbase_o1] : memref<?xi32>\0A            %fbase_o2 = arith.addi %fbase_o, %c2_i : index\0A            %c2_64o = arith.constant 2 : i64\0A            %nwb64_o = arith.shrui %nxt, %c2_64o : i64\0A            %nwb_o = arith.index_cast %nwb64_o : i64 to index\0A            %c0_io = arith.constant 0 : index\0A            scf.for %wi_o = %c0_io to %pw_o step %c1_i {\0A              %si_o = arith.addi %nwb_o, %wi_o : index\0A              %di_o = arith.addi %fbase_o2, %wi_o : index\0A              %wv_o = memref.load %scratch[%si_o] : memref<1024xi32, 6>\0A              memref.store %wv_o, %front_out[%di_o] : memref<?xi32>\0A            }\0A          } else {\0A            memref.store %c1_32, %ctrl[%ci9_o] : memref<?xi32>\0A          }\0A        }\0A      } else {\0A      %c28_64 = arith.constant 28 : i64\0A      %tag64 = arith.shrui %fp, %c28_64 : i64\0A      %tag0 = arith.trunci %tag64 : i64 to i32\0A      %tz = arith.cmpi eq, %tag0, %c0_32 : i32\0A      %tag = arith.select %tz, %c1_32, %tag0 : i32\0A      %hmask64 = arith.constant \00"
@.mg_emit_b = private unnamed_addr constant [1870 x i8] c" : i64\0A      %hmask32 = arith.trunci %hmask64 : i64 to i32\0A      %slot64 = arith.andi %fp, %hmask64 : i64\0A      %slot0 = arith.trunci %slot64 : i64 to i32\0A      %c128_32 = arith.constant 128 : i32\0A      %c2_32 = arith.constant 2 : i32\0A      %pr_res:3 = scf.while (%st = %c0_32, %pr = %c0_32, %sl = %slot0) : (i32, i32, i32) -> (i32, i32, i32) {\0A        %s0 = arith.cmpi eq, %st, %c0_32 : i32\0A        %pl = arith.cmpi slt, %pr, %c128_32 : i32\0A        %go = arith.andi %s0, %pl : i1\0A        scf.condition(%go) %st, %pr, %sl : i32, i32, i32\0A      } do {\0A      ^bb0(%st_b: i32, %pr_b: i32, %sl_b: i32):\0A        %sl_i = arith.index_cast %sl_b : i32 to index\0A        %cur_t = memref.load %visited[%sl_i] : memref<?xi32>\0A        %is_dup = arith.cmpi eq, %cur_t, %tag : i32\0A        %nst = scf.if %is_dup -> (i32) {\0A          scf.yield %c1_32 : i32\0A        } else {\0A          %is_emp = arith.cmpi eq, %cur_t, %c0_32 : i32\0A          %nst2 = scf.if %is_emp -> (i32) {\0A            %old = memref.atomic_rmw minu %tag, %visited[%sl_i] : (i32, memref<?xi32>) -> i32\0A            %won = arith.cmpi eq, %old, %c0_32 : i32\0A            %eq2 = arith.cmpi eq, %old, %tag : i32\0A            %r_w = arith.select %won, %c2_32, %c0_32 : i32\0A            %r_f = arith.select %eq2, %c1_32, %r_w : i32\0A            scf.yield %r_f : i32\0A          } else {\0A            scf.yield %c0_32 : i32\0A          }\0A          scf.yield %nst2 : i32\0A        }\0A        %npr = arith.addi %pr_b, %c1_32 : i32\0A        %sl1 = arith.addi %sl_b, %c1_32 : i32\0A        %nsl = arith.andi %sl1, %hmask32 : i32\0A        scf.yield %nst, %npr, %nsl : i32, i32, i32\0A      }\0A      %ci9 = arith.constant 9 : index\0A      %is_ovf = arith.cmpi eq, %pr_res#0, %c0_32 : i32\0A      scf.if %is_ovf {\0A        memref.store %c1_32, %ctrl[%ci9] : memref<?xi32>\0A      }\0A      %is_new = arith.cmpi eq, %pr_res#0, %c2_32 : i32\0A      scf.if %is_new {\0A\00"
@.mg_emit_inv = private unnamed_addr constant [682 x i8] c"    func.func private @aot_mark_inv_gpu(%scratch: memref<1024xi32, 6>, %cur: i64, %ctrl: memref<?xi32>) {\0A      %vi = func.call @aot_check_invs_gpu(%scratch, %cur) : (memref<1024xi32, 6>, i64) -> i64\0A      %c0_64 = arith.constant 0 : i64\0A      %vfail = arith.cmpi ne, %vi, %c0_64 : i64\0A      scf.if %vfail {\0A        %c12_32 = arith.constant 12 : i32\0A        %ci7 = arith.constant 7 : index\0A        %ci14 = arith.constant 14 : index\0A        %vi32 = arith.trunci %vi : i64 to i32\0A        %o7 = memref.atomic_rmw maxs %c12_32, %ctrl[%ci7] : (i32, memref<?xi32>) -> i32\0A        %o14 = memref.atomic_rmw maxs %vi32, %ctrl[%ci14] : (i32, memref<?xi32>) -> i32\0A      }\0A      return\0A    }\0A\00"
@.mg_call_inv = private unnamed_addr constant [112 x i8] c"        func.call @aot_mark_inv_gpu(%scratch, %c0_64, %ctrl) : (memref<1024xi32, 6>, i64, memref<?xi32>) -> ()\0A\00"
@.mg_emit_c1 = private unnamed_addr constant [160 x i8] c"        %ci1 = arith.constant 1 : index\0A        %pos = memref.atomic_rmw addi %c1_32, %ctrl[%ci1] : (i32, memref<?xi32>) -> i32\0A        %maxf = arith.constant \00"
@.mg_emit_c2 = private unnamed_addr constant [110 x i8] c" : i32\0A        %pok = arith.cmpi slt, %pos, %maxf : i32\0A        scf.if %pok {\0A          %pw = arith.constant \00"
@.mg_emit_c3 = private unnamed_addr constant [757 x i8] c" : index\0A          %pos_i = arith.index_cast %pos : i32 to index\0A          %fbase = arith.muli %pos_i, %pw : index\0A          %c2_64 = arith.constant 2 : i64\0A          %nwb64 = arith.shrui %nxt, %c2_64 : i64\0A          %nwb = arith.index_cast %nwb64 : i64 to index\0A          %c0_i = arith.constant 0 : index\0A          %c1_i = arith.constant 1 : index\0A          scf.for %wi = %c0_i to %pw step %c1_i {\0A            %si = arith.addi %nwb, %wi : index\0A            %di = arith.addi %fbase, %wi : index\0A            %wv = memref.load %scratch[%si] : memref<1024xi32, 6>\0A            memref.store %wv, %front_out[%di] : memref<?xi32>\0A          }\0A        } else {\0A          memref.store %c1_32, %ctrl[%ci9] : memref<?xi32>\0A        }\0A      }\0A      }\0A      return\0A    }\0A\00"

; @init_kernel template
@.mg_init_hdr = private unnamed_addr constant [824 x i8] c"    func.func @init_kernel(\0A      %front_a: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 0)>},\0A      %front_b: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 1)>},\0A      %visited: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 2)>},\0A      %ctrl: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 3)>},\0A      %indirect: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 4)>}\0A    ) attributes {spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [1, 1, 1]>} {\0A      %scratch = memref.alloca() : memref<1024xi32, 6>\0A      %c0_64 = arith.constant 0 : i64\0A      %c0_32 = arith.constant 0 : i32\0A      %lg_idx = arith.constant 1023 : index\0A      memref.store %c0_32, %scratch[%lg_idx] : memref<1024xi32, 6>\0A\00"
@.mg_init_emit = private unnamed_addr constant [156 x i8] c"      func.call @aot_emit_gpu(%scratch, %c0_64, %front_a, %visited, %ctrl) : (memref<1024xi32, 6>, i64, memref<?xi32>, memref<?xi32>, memref<?xi32>) -> ()\0A\00"
@.mg_init_tail1 = private unnamed_addr constant [900 x i8] c"      %ci0 = arith.constant 0 : index\0A      %ci1 = arith.constant 1 : index\0A      %ci2 = arith.constant 2 : index\0A      %ci4 = arith.constant 4 : index\0A      %ci6 = arith.constant 6 : index\0A      %ci7 = arith.constant 7 : index\0A      %c1_32 = arith.constant 1 : i32\0A      %c63 = arith.constant 127 : i32\0A      %c64 = arith.constant 128 : i32\0A      %icnt = memref.load %ctrl[%ci1] : memref<?xi32>\0A      memref.store %icnt, %ctrl[%ci0] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci1] : memref<?xi32>\0A      memref.store %icnt, %ctrl[%ci2] : memref<?xi32>\0A      memref.store %icnt, %ctrl[%ci4] : memref<?xi32>\0A      memref.store %c1_32, %ctrl[%ci6] : memref<?xi32>\0A      %ierr = memref.load %ctrl[%ci7] : memref<?xi32>\0A      %inoerr = arith.cmpi eq, %ierr, %c0_32 : i32\0A      %ipos = arith.cmpi sgt, %icnt, %c0_32 : i32\0A      %igo0 = arith.andi %inoerr, %ipos : i1\0A      %md_lim = arith.constant \00"
@.mg_init_tail2 = private unnamed_addr constant [532 x i8] c" : i32\0A      %md_z = arith.cmpi eq, %md_lim, %c0_32 : i32\0A      %md_gt = arith.cmpi sgt, %md_lim, %c1_32 : i32\0A      %md_ok = arith.ori %md_z, %md_gt : i1\0A      %igo = arith.andi %igo0, %md_ok : i1\0A      %ip63 = arith.addi %icnt, %c63 : i32\0A      %iwgs = arith.divsi %ip63, %c64 : i32\0A      %igx = arith.select %igo, %iwgs, %c0_32 : i32\0A      memref.store %igx, %indirect[%ci0] : memref<?xi32>\0A      memref.store %c1_32, %indirect[%ci1] : memref<?xi32>\0A      memref.store %c1_32, %indirect[%ci2] : memref<?xi32>\0A      return\0A    }\0A\00"

; @bfs_step_ab template (reused for BOTH directions via descriptor-set ping-pong!)
@.mg_bfs_ab_h = private unnamed_addr constant [587 x i8] c"    func.func @bfs_step_ab(\0A      %front_in: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 0)>},\0A      %front_out: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 1)>},\0A      %visited: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 2)>},\0A      %ctrl: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 3)>},\0A      %indirect: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 4)>}\0A    ) attributes {spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [128, 1, 1]>} {\0A\00"
@.mg_bfs_ba_h = private unnamed_addr constant [587 x i8] c"    func.func @bfs_step_ba(\0A      %front_out: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 0)>},\0A      %front_in: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 1)>},\0A      %visited: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 2)>},\0A      %ctrl: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 3)>},\0A      %indirect: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 4)>}\0A    ) attributes {spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [128, 1, 1]>} {\0A\00"
@.mg_bfs_b1 = private unnamed_addr constant [509 x i8] c"      %bx = gpu.block_id x\0A      %tx = gpu.thread_id x\0A      %bd = gpu.block_dim x\0A      %gm = arith.muli %bx, %bd : index\0A      %gid = arith.addi %gm, %tx : index\0A      %c0_i = arith.constant 0 : index\0A      %c1_i = arith.constant 1 : index\0A      %flen32 = memref.load %ctrl[%c0_i] : memref<?xi32>\0A      %flen = arith.index_cast %flen32 : i32 to index\0A      %inb = arith.cmpi ult, %gid, %flen : index\0A      scf.if %inb {\0A        %scratch = memref.alloca() : memref<1024xi32, 6>\0A        %pw = arith.constant \00"
@.mg_bfs_b2 = private unnamed_addr constant [512 x i8] c" : index\0A        %fbase = arith.muli %gid, %pw : index\0A        scf.for %wi = %c0_i to %pw step %c1_i {\0A          %fi = arith.addi %fbase, %wi : index\0A          %wv = memref.load %front_in[%fi] : memref<?xi32>\0A          memref.store %wv, %scratch[%wi] : memref<1024xi32, 6>\0A        }\0A        %c0_32 = arith.constant 0 : i32\0A        %lg_idx = arith.constant 1023 : index\0A        memref.store %c0_32, %scratch[%lg_idx] : memref<1024xi32, 6>\0A        %c0_64 = arith.constant 0 : i64\0A        %csb_64 = arith.constant \00"
@.mg_bfs_b3 = private unnamed_addr constant [249 x i8] c" : i64\0A        func.call @aot_next_gpu(%scratch, %c0_64, %csb_64, %front_out, %visited, %ctrl) : (memref<1024xi32, 6>, i64, i64, memref<?xi32>, memref<?xi32>, memref<?xi32>) -> ()\0A        %lgen = memref.load %scratch[%lg_idx] : memref<1024xi32, 6>\0A\00"
@.mg_bfs_dl = private unnamed_addr constant [258 x i8] c"        %is_dl = arith.cmpi eq, %lgen, %c0_32 : i32\0A        scf.if %is_dl {\0A          %c11 = arith.constant 11 : i32\0A          %ci7 = arith.constant 7 : index\0A          %odl = memref.atomic_rmw maxs %c11, %ctrl[%ci7] : (i32, memref<?xi32>) -> i32\0A        }\0A\00"
@.mg_bfs_b4 = private unnamed_addr constant [479 x i8] c"        %gpos = arith.cmpi sgt, %lgen, %c0_32 : i32\0A        scf.if %gpos {\0A          %bx32 = arith.index_cast %bx : index to i32\0A          %c3 = arith.constant 3 : i32\0A          %c10 = arith.constant 10 : i32\0A          %bm = arith.andi %bx32, %c3 : i32\0A          %gs32 = arith.addi %bm, %c10 : i32\0A          %gsl = arith.index_cast %gs32 : i32 to index\0A          %go = memref.atomic_rmw addi %lgen, %ctrl[%gsl] : (i32, memref<?xi32>) -> i32\0A        }\0A      }\0A      return\0A    }\0A\00"

; @prepare_next_ab / @prepare_next_ba templates
@.mg_prep_ab_h = private unnamed_addr constant [586 x i8] c"    func.func @prepare_next_ab(\0A      %front_a: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 0)>},\0A      %front_b: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 1)>},\0A      %visited: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 2)>},\0A      %ctrl: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 3)>},\0A      %indirect: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 4)>}\0A    ) attributes {spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [1, 1, 1]>} {\0A\00"
@.mg_prep_ba_h = private unnamed_addr constant [586 x i8] c"    func.func @prepare_next_ba(\0A      %front_a: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 0)>},\0A      %front_b: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 1)>},\0A      %visited: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 2)>},\0A      %ctrl: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 3)>},\0A      %indirect: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 4)>}\0A    ) attributes {spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [1, 1, 1]>} {\0A\00"
@.mg_prep_b1 = private unnamed_addr constant [2525 x i8] c"      %ci0 = arith.constant 0 : index\0A      %ci1 = arith.constant 1 : index\0A      %ci2 = arith.constant 2 : index\0A      %ci3 = arith.constant 3 : index\0A      %ci4 = arith.constant 4 : index\0A      %ci5 = arith.constant 5 : index\0A      %ci6 = arith.constant 6 : index\0A      %ci7 = arith.constant 7 : index\0A      %ci10 = arith.constant 10 : index\0A      %ci11 = arith.constant 11 : index\0A      %ci12 = arith.constant 12 : index\0A      %ci13 = arith.constant 13 : index\0A      %c0_32 = arith.constant 0 : i32\0A      %c1_32 = arith.constant 1 : i32\0A      %c63 = arith.constant 127 : i32\0A      %c64 = arith.constant 128 : i32\0A      %lg0 = memref.load %ctrl[%ci10] : memref<?xi32>\0A      %lg1 = memref.load %ctrl[%ci11] : memref<?xi32>\0A      %lg2 = memref.load %ctrl[%ci12] : memref<?xi32>\0A      %lg3 = memref.load %ctrl[%ci13] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci10] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci11] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci12] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci13] : memref<?xi32>\0A      %lg01 = arith.addi %lg0, %lg1 : i32\0A      %lg23 = arith.addi %lg2, %lg3 : i32\0A      %lgen = arith.addi %lg01, %lg23 : i32\0A      %glo = memref.load %ctrl[%ci4] : memref<?xi32>\0A      %glo2 = arith.addi %glo, %lgen : i32\0A      memref.store %glo2, %ctrl[%ci4] : memref<?xi32>\0A      %gcar = arith.cmpi ult, %glo2, %glo : i32\0A      scf.if %gcar {\0A        %ghi = memref.load %ctrl[%ci5] : memref<?xi32>\0A        %ghi2 = arith.addi %ghi, %c1_32 : i32\0A        memref.store %ghi2, %ctrl[%ci5] : memref<?xi32>\0A      }\0A      %n = memref.load %ctrl[%ci1] : memref<?xi32>\0A      memref.store %n, %ctrl[%ci0] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci1] : memref<?xi32>\0A      %err = memref.load %ctrl[%ci7] : memref<?xi32>\0A      %noerr = arith.cmpi eq, %err, %c0_32 : i32\0A      %hasn = arith.cmpi sgt, %n, %c0_32 : i32\0A      %go = arith.andi %noerr, %hasn : i1\0A      scf.if %go {\0A        %dlo = memref.load %ctrl[%ci2] : memref<?xi32>\0A        %dlo2 = arith.addi %dlo, %n : i32\0A        memref.store %dlo2, %ctrl[%ci2] : memref<?xi32>\0A        %dcar = arith.cmpi ult, %dlo2, %dlo : i32\0A        scf.if %dcar {\0A          %dhi = memref.load %ctrl[%ci3] : memref<?xi32>\0A          %dhi2 = arith.addi %dhi, %c1_32 : i32\0A          memref.store %dhi2, %ctrl[%ci3] : memref<?xi32>\0A        }\0A        %dep = memref.load %ctrl[%ci6] : memref<?xi32>\0A        %dep2 = arith.addi %dep, %c1_32 : i32\0A        memref.store %dep2, %ctrl[%ci6] : memref<?xi32>\0A        %md_lim = arith.constant \00"
@.mg_prep_b2 = private unnamed_addr constant [583 x i8] c" : i32\0A        %md_z = arith.cmpi eq, %md_lim, %c0_32 : i32\0A        %md_ok = arith.cmpi slt, %dep2, %md_lim : i32\0A        %keep = arith.ori %md_z, %md_ok : i1\0A        %np63 = arith.addi %n, %c63 : i32\0A        %wgs0 = arith.divsi %np63, %c64 : i32\0A        %wgs = arith.select %keep, %wgs0, %c0_32 : i32\0A        memref.store %wgs, %indirect[%ci0] : memref<?xi32>\0A      } else {\0A        memref.store %c0_32, %indirect[%ci0] : memref<?xi32>\0A      }\0A      memref.store %c1_32, %indirect[%ci1] : memref<?xi32>\0A      memref.store %c1_32, %indirect[%ci2] : memref<?xi32>\0A      return\0A    }\0A\00"

define i32 @aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %init_list, ptr %next_node, ptr %sym_perms, i64 %num_perms, i32 %check_deadlock, i64 %max_depth, ptr %out_path) {
entry:
  %cg = alloca %AotCg, align 8
  call ptr @rt_memset(ptr %cg, i8 0, i64 184)
  %out_buf = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 0
  call i32 @buf_init(ptr %out_buf, i64 131072)

  %p_ar = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 1
  store ptr %perm_arena, ptr %p_ar, align 8
  %p_md = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 2
  store ptr %mod, ptr %p_md, align 8
  %p_cf = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 3
  store ptr %cfg, ptr %p_cf, align 8
  %p_nr0 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 4
  store i64 1, ptr %p_nr0, align 8
  %p_nl0 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 5
  store i64 1, ptr %p_nl0, align 8
  %p_mm = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 19
  store i32 1, ptr %p_mm, align 4
  %p_sw = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 20
  store i32 1024, ptr %p_sw, align 4

  %nv_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv = load i32, ptr %nv_p, align 4
  %nv64 = sext i32 %nv to i64
  %p_nv = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 7
  store i32 %nv, ptr %p_nv, align 4
  %nv_ok = icmp sgt i32 %nv, 0
  br i1 %nv_ok, label %alloc_arrs, label %fail_ret

alloc_arrs:
  %vt_bytes = shl i64 %nv64, 3
  %vt = call ptr @arena_alloc(ptr %perm_arena, i64 %vt_bytes)
  call ptr @rt_memset(ptr %vt, i8 0, i64 %vt_bytes)
  %vo = call ptr @arena_alloc(ptr %perm_arena, i64 %vt_bytes)
  %msyms = call ptr @arena_alloc(ptr %perm_arena, i64 1024)
  %cstk = call ptr @arena_alloc(ptr %perm_arena, i64 1536)
  %p_vt = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 8
  store ptr %vt, ptr %p_vt, align 8
  %p_vo = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 9
  store ptr %vo, ptr %p_vo, align 8
  %p_ms = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 11
  store ptr %msyms, ptr %p_ms, align 8
  %p_cs = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 16
  store ptr %cstk, ptr %p_cs, align 8

  %il_len_p = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il_len = load i64, ptr %il_len_p, align 8
  %il_ok = icmp sgt i64 %il_len, 0
  br i1 %il_ok, label %scan_invs, label %fail_ret

scan_invs:
  %invs_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %ninvs_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %invs = load ptr, ptr %invs_p, align 8
  %ninvs = load i64, ptr %ninvs_p, align 8
  br label %si_loop

si_loop:
  %sii = phi i64 [ 0, %scan_invs ], [ %sii1, %si_next ]
  %sid = icmp sge i64 %sii, %ninvs
  br i1 %sid, label %fill_fb, label %si_body

si_body:
  %isp = getelementptr inbounds i32, ptr %invs, i64 %sii
  %isym = load i32, ptr %isp, align 4
  %iod = call ptr @module_find_op(ptr %mod, i32 %isym)
  %iok = icmp ne ptr %iod, null
  br i1 %iok, label %si_scan, label %si_next
si_scan:
  %iob_p = getelementptr inbounds %AstNode, ptr %iod, i32 0, i32 5
  %iob = load ptr, ptr %iob_p, align 8
  call void @ac_scan_typeok_node(ptr %cg, ptr %iob, i32 0)
  br label %si_next
si_next:
  %sii1 = add i64 %sii, 1
  br label %si_loop

fill_fb:
  %il_it_p = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 0
  %il_it = load ptr, ptr %il_it_p, align 8
  %st0 = load ptr, ptr %il_it, align 8
  %st0_vp = getelementptr inbounds %State, ptr %st0, i32 0, i32 0
  %st0_vals = load ptr, ptr %st0_vp, align 8
  br label %fb_loop

fb_loop:
  %vi = phi i64 [ 0, %fill_fb ], [ %vi1, %fb_store ]
  %cur_off = phi i64 [ 0, %fill_fb ], [ %nxt_off, %fb_store ]
  %vd = icmp sge i64 %vi, %nv64
  br i1 %vd, label %schema_done, label %fb_body

fb_body:
  %vtp = getelementptr inbounds ptr, ptr %vt, i64 %vi
  %vty0 = load ptr, ptr %vtp, align 8
  %has_ty = icmp ne ptr %vty0, null
  br i1 %has_ty, label %fb_store, label %fb_infer

fb_infer:
  %ivp = getelementptr inbounds ptr, ptr %st0_vals, i64 %vi
  %iv0 = load ptr, ptr %ivp, align 8
  %vty1 = call ptr @ac_type_from_val(ptr %cg, ptr %iv0)
  %ok1 = icmp ne ptr %vty1, null
  br i1 %ok1, label %fb_set, label %fail_ret

fb_set:
  store ptr %vty1, ptr %vtp, align 8
  br label %fb_store

fb_store:
  %vty = phi ptr [ %vty0, %fb_body ], [ %vty1, %fb_set ]
  %vop = getelementptr inbounds i64, ptr %vo, i64 %vi
  store i64 %cur_off, ptr %vop, align 8
  %vsb_p = getelementptr inbounds %AotType, ptr %vty, i32 0, i32 2
  %vsb = load i64, ptr %vsb_p, align 8
  %nxt_off = add i64 %cur_off, %vsb
  %vi1 = add i64 %vi, 1
  br label %fb_loop

schema_done:
  %sb7 = add i64 %cur_off, 7
  %sb_pad = and i64 %sb7, -8
  %sb_z = icmp eq i64 %sb_pad, 0
  %state_bytes = select i1 %sb_z, i64 8, i64 %sb_pad
  %sb_big = icmp sgt i64 %state_bytes, 512
  br i1 %sb_big, label %fail_ret, label %setup_meta

setup_meta:
  store i64 %state_bytes, ptr @g_aot_gpu_last_sb, align 8
  %p_sb = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 10
  store i64 %state_bytes, ptr %p_sb, align 8
  %packed_words = lshr i64 %state_bytes, 2
  %nwords64 = lshr i64 %state_bytes, 3
  ; Size GPU hash table & frontier based on state_bytes (>= 64 B -> 2^28 = 1 GiB + 12M frontier; < 64 B -> 2^24 = 64 MB + 2M frontier)
  %is_lg = icmp sge i64 %state_bytes, 64
  %vis_words = select i1 %is_lg, i64 268435456, i64 16777216
  %hmask = sub i64 %vis_words, 1
  %max_front = select i1 %is_lg, i64 12000000, i64 2000000
  %has_inv_b = icmp sgt i64 %ninvs, 0
  %has_inv_i = select i1 %has_inv_b, i64 1, i64 0
  %cdl64 = sext i32 %check_deadlock to i64

  ; Emit IRONTLA_GPU_META header line
  call void @ac_cstr(ptr %cg, ptr @.mg_meta1)
  call void @ac_i64(ptr %cg, i64 %nv64)
  call void @ac_cstr(ptr %cg, ptr @.mg_meta2)
  call void @ac_i64(ptr %cg, i64 %packed_words)
  call void @ac_cstr(ptr %cg, ptr @.mg_meta3)
  call void @ac_i64(ptr %cg, i64 %vis_words)
  call void @ac_cstr(ptr %cg, ptr @.mg_meta4)
  call void @ac_i64(ptr %cg, i64 %max_front)
  call void @ac_cstr(ptr %cg, ptr @.mg_meta5)
  call void @ac_i64(ptr %cg, i64 %has_inv_i)
  call void @ac_cstr(ptr %cg, ptr @.mg_meta6)
  call void @ac_i64(ptr %cg, i64 %cdl64)
  call void @ac_cstr(ptr %cg, ptr @.mg_meta7)
  %vars_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %vars = load ptr, ptr %vars_p, align 8
  br label %vn_loop

vn_loop:
  %vni = phi i64 [ 0, %setup_meta ], [ %vni1, %vn_next ]
  %vnd = icmp sge i64 %vni, %nv64
  br i1 %vnd, label %vn_done, label %vn_body
vn_body:
  %vn_c = icmp sgt i64 %vni, 0
  br i1 %vn_c, label %vn_comma, label %vn_put
vn_comma:
  call void @ac_ch(ptr %cg, i8 44)
  br label %vn_put
vn_put:
  %vsp = getelementptr inbounds i32, ptr %vars, i64 %vni
  %vsym = load i32, ptr %vsp, align 4
  %vn_len_p = alloca i64, align 8
  %vn_str = call ptr @intern_get_str(i32 %vsym, ptr %vn_len_p)
  %vn_len = load i64, ptr %vn_len_p, align 8
  call void @ac_put(ptr %cg, ptr %vn_str, i64 %vn_len)
  br label %vn_next
vn_next:
  %vni1 = add i64 %vni, 1
  br label %vn_loop

vn_done:
  br i1 %has_inv_b, label %in_hdr, label %meta_nl
in_hdr:
  call void @ac_cstr(ptr %cg, ptr @.mg_meta8)
  br label %in_loop
in_loop:
  %ini = phi i64 [ 0, %in_hdr ], [ %ini1, %in_next ]
  %ind = icmp sge i64 %ini, %ninvs
  br i1 %ind, label %meta_nl, label %in_body
in_body:
  %in_c = icmp sgt i64 %ini, 0
  br i1 %in_c, label %in_comma, label %in_put
in_comma:
  call void @ac_ch(ptr %cg, i8 44)
  br label %in_put
in_put:
  %isp2 = getelementptr inbounds i32, ptr %invs, i64 %ini
  %isym2 = load i32, ptr %isp2, align 4
  %in_len_p = alloca i64, align 8
  %in_str = call ptr @intern_get_str(i32 %isym2, ptr %in_len_p)
  %in_len = load i64, ptr %in_len_p, align 8
  call void @ac_put(ptr %cg, ptr %in_str, i64 %in_len)
  br label %in_next
in_next:
  %ini1 = add i64 %ini, 1
  br label %in_loop

meta_nl:
  call void @ac_nl(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.mg_mod_hdr)

  ; Partition %scratch (384 words = 1536 B): [0..2*sb) cur/nxt, [2*sb..1024) next, [1024..1280) hash, [1280..1528) invs, word 383 = local_gen
  %p_sc = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 21
  store i64 3584, ptr %p_sc, align 8

  ; 1. Emit @aot_hash_raw_gpu(%scratch, %cur: i64) -> i64 (4-way ILP mixer, BIT-FOR-BIT identical to CPU @aot_hash_raw!)
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_hraw)
  %r_h0_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -7046029254386353131)
  %r_h1_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -4658895280553007687)
  %r_h2_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -7723592293110705685)
  %r_h3_0 = call i64 @ac_emit_const_i64(ptr %cg, i64 -8796714831421723037)
  br label %hw_loop

hw_loop:
  %hwi = phi i64 [ 0, %meta_nl ], [ %hwi1, %hw_body ]
  %r_h0 = phi i64 [ %r_h0_0, %meta_nl ], [ %r_h0_n, %hw_body ]
  %r_h1 = phi i64 [ %r_h1_0, %meta_nl ], [ %r_h1_n, %hw_body ]
  %r_h2 = phi i64 [ %r_h2_0, %meta_nl ], [ %r_h2_n, %hw_body ]
  %r_h3 = phi i64 [ %r_h3_0, %meta_nl ], [ %r_h3_n, %hw_body ]
  %hwd = icmp sge i64 %hwi, %nwords64
  br i1 %hwd, label %hw_done, label %hw_body
hw_body:
  %hwoff = shl i64 %hwi, 3
  %hwp = call i64 @ac_emit_gep_off(ptr %cg, i64 -1, i64 %hwoff)
  %r_w = call i64 @ac_emit_load_i64(ptr %cg, i64 %hwp)
  %lane = and i64 %hwi, 3
  %is_l0 = icmp eq i64 %lane, 0
  %is_l1 = icmp eq i64 %lane, 1
  %is_l2 = icmp eq i64 %lane, 2
  %is_l3 = icmp eq i64 %lane, 3
  %cur_01 = select i1 %is_l1, i64 %r_h1, i64 %r_h0
  %cur_23 = select i1 %is_l3, i64 %r_h3, i64 %r_h2
  %is_hi2 = icmp sge i64 %lane, 2
  %r_cur_h = select i1 %is_hi2, i64 %cur_23, i64 %cur_01
  %r_hx = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_cur_h, i64 %r_w)
  %r_hm = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_hx, i64 -4658895280553007687)
  %r_sh = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %r_hm, i64 31)
  %r_hn = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_hm, i64 %r_sh)
  %r_h0_n = select i1 %is_l0, i64 %r_hn, i64 %r_h0
  %r_h1_n = select i1 %is_l1, i64 %r_hn, i64 %r_h1
  %r_h2_n = select i1 %is_l2, i64 %r_hn, i64 %r_h2
  %r_h3_n = select i1 %is_l3, i64 %r_hn, i64 %r_h3
  %hwi1 = add i64 %hwi, 1
  br label %hw_loop
hw_done:
  %r_f01_m = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_h1, i64 -7723592293110705685)
  %r_f01 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_h0, i64 %r_f01_m)
  %r_f23_m = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_h3, i64 -8796714831421723037)
  %r_f23 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_h2, i64 %r_f23_m)
  %r_f23_s = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_f23, i64 -7046029254386353131)
  %r_hf0 = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_f01, i64 %r_f23_s)
  %r_hf1 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_mul, i64 %r_hf0, i64 -4658895280553007687)
  %r_hf2 = call i64 @ac_emit_binop_imm(ptr %cg, ptr @.s_op_lshr, i64 %r_hf1, i64 31)
  %r_hf = call i64 @ac_emit_binop(ptr %cg, ptr @.s_op_xor, i64 %r_hf1, i64 %r_hf2)
  call void @ac_cstr(ptr %cg, ptr @.mg_ret_i64)
  call void @ac_reg(ptr %cg, i64 %r_hf)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_end)

  ; 2. Emit @aot_hash_gpu(%scratch, %cur: i64) -> i64 (with SYMMETRY canonicalization!)
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_hash)
  %r_hb = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_hb)
  call void @ac_cstr(ptr %cg, ptr @.mg_call_hr1)
  call void @ac_reg(ptr %cg, i64 -1)
  call void @ac_cstr(ptr %cg, ptr @.mg_call_hr2)
  %has_sym = icmp sgt i64 %num_perms, 1
  br i1 %has_sym, label %sym_init, label %sym_ret

sym_init:
  %perm_tmp = call i64 @ac_emit_alloca_bytes(ptr %cg, i64 %state_bytes)
  call void @ac_emit_memcpy(ptr %cg, i64 %perm_tmp, i64 -1, i64 %state_bytes)
  %plut = call ptr @arena_alloc(ptr %perm_arena, i64 1024)
  br label %sym_loop

sym_loop:
  %pi = phi i64 [ 1, %sym_init ], [ %pi1, %sym_next ]
  %r_best = phi i64 [ %r_hb, %sym_init ], [ %r_min, %sym_next ]
  %pd = icmp sge i64 %pi, %num_perms
  br i1 %pd, label %sym_ret, label %sym_body

sym_body:
  %pp = getelementptr inbounds ptr, ptr %sym_perms, i64 %pi
  %pv = load ptr, ptr %pp, align 8
  call void @ac_build_perm_lut(ptr %cg, ptr %pv, ptr %plut)
  br label %sv_loop

sv_loop:
  %svi = phi i64 [ 0, %sym_body ], [ %svi1, %sv_body ]
  %svd = icmp sge i64 %svi, %nv64
  br i1 %svd, label %sv_done, label %sv_body
sv_body:
  %sv_tp = getelementptr inbounds ptr, ptr %vt, i64 %svi
  %sv_ty = load ptr, ptr %sv_tp, align 8
  %sv_op = getelementptr inbounds i64, ptr %vo, i64 %svi
  %sv_off = load i64, ptr %sv_op, align 8
  %sv_sp = call i64 @ac_emit_gep_off(ptr %cg, i64 -1, i64 %sv_off)
  %sv_dp = call i64 @ac_emit_gep_off(ptr %cg, i64 %perm_tmp, i64 %sv_off)
  call void @ac_emit_permute_type(ptr %cg, ptr %sv_ty, i64 %sv_sp, i64 %sv_dp, ptr %plut)
  %svi1 = add i64 %svi, 1
  br label %sv_loop

sv_done:
  %r_hp = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_hp)
  call void @ac_cstr(ptr %cg, ptr @.mg_call_hr1)
  call void @ac_reg(ptr %cg, i64 %perm_tmp)
  call void @ac_cstr(ptr %cg, ptr @.mg_call_hr2)
  %r_lt = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_lt)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.mg_ult_cmp)
  call void @ac_reg(ptr %cg, i64 %r_hp)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %r_best)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  %r_min = call i64 @ac_new_reg(ptr %cg)
  call void @ac_cstr(ptr %cg, ptr @.s_sp2)
  call void @ac_reg(ptr %cg, i64 %r_min)
  call void @ac_cstr(ptr %cg, ptr @.s_eq_sp)
  call void @ac_cstr(ptr %cg, ptr @.m_select)
  call void @ac_reg(ptr %cg, i64 %r_lt)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %r_hp)
  call void @ac_cstr(ptr %cg, ptr @.s_comma_sp)
  call void @ac_reg(ptr %cg, i64 %r_best)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  br label %sym_next

sym_next:
  %pi1 = add i64 %pi, 1
  br label %sym_loop

sym_ret:
  %r_hfin = phi i64 [ %r_hb, %hw_done ], [ %r_best, %sym_loop ]
  call void @ac_cstr(ptr %cg, ptr @.mg_ret_i64)
  call void @ac_reg(ptr %cg, i64 %r_hfin)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_end)

  ; 3. Emit @aot_check_invs_gpu(%scratch, %cur: i64) -> i64 (if ninvs > 0)
  br i1 %has_inv_b, label %emit_invs, label %emit_emit_fn

emit_invs:
  %p_cr = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 14
  store i64 -1, ptr %p_cr, align 8
  store i64 %state_bytes, ptr %p_sc, align 8
  %sc_inv_base = load i64, ptr %p_sc, align 8
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_invs)
  br label %iv_loop

iv_loop:
  %ivi = phi i64 [ 0, %emit_invs ], [ %ivi1, %iv_next ]
  %ivd = icmp sge i64 %ivi, %ninvs
  br i1 %ivd, label %iv_pass, label %iv_body

iv_body:
  %iv_sp = getelementptr inbounds i32, ptr %invs, i64 %ivi
  %iv_sym = load i32, ptr %iv_sp, align 4
  %iv_od = call ptr @module_find_op(ptr %mod, i32 %iv_sym)
  %iv_ok = icmp ne ptr %iv_od, null
  br i1 %iv_ok, label %iv_comp, label %iv_next

iv_comp:
  store i64 %sc_inv_base, ptr %p_sc, align 8
  %iv_bp = getelementptr inbounds %AstNode, ptr %iv_od, i32 0, i32 5
  %iv_bd = load ptr, ptr %iv_bp, align 8
  %iv_v = alloca %CgVal, align 8
  call void @ac_compile_expr(ptr %cg, ptr null, ptr %iv_bd, ptr null, ptr %iv_v)
  %iv_r = call i64 @ac_val_to_i64(ptr %cg, ptr %iv_v, ptr null)
  %l_ok = call i64 @ac_new_lbl(ptr %cg)
  %l_fl = call i64 @ac_new_lbl(ptr %cg)
  call void @ac_emit_cbr(ptr %cg, i64 %iv_r, i64 %l_ok, i64 %l_fl)
  call void @ac_lbl_def(ptr %cg, i64 %l_fl)
  %idx1 = add i64 %ivi, 1
  %r_fidx = call i64 @ac_emit_const_i64(ptr %cg, i64 %idx1)
  call void @ac_cstr(ptr %cg, ptr @.mg_ret_i64)
  call void @ac_reg(ptr %cg, i64 %r_fidx)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  call void @ac_lbl_def(ptr %cg, i64 %l_ok)
  br label %iv_next

iv_next:
  %ivi1 = add i64 %ivi, 1
  br label %iv_loop

iv_pass:
  %r_z0 = call i64 @ac_emit_const_i64(ptr %cg, i64 0)
  call void @ac_cstr(ptr %cg, ptr @.mg_ret_i64)
  call void @ac_reg(ptr %cg, i64 %r_z0)
  call void @ac_cstr(ptr %cg, ptr @.m_colon_i64)
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_end)
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_inv)
  br label %emit_emit_fn

emit_emit_fn:
  ; 4. Emit @aot_emit_gpu(%scratch, %nxt, %front_out, %visited, %ctrl) — invariants checked ONCE at pop!
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_a)
  call void @ac_i64(ptr %cg, i64 %packed_words)
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_ooc2)
  call void @ac_i64(ptr %cg, i64 %hmask)
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_b)
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_c1)
  call void @ac_i64(ptr %cg, i64 %max_front)
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_c2)
  call void @ac_i64(ptr %cg, i64 %packed_words)
  call void @ac_cstr(ptr %cg, ptr @.mg_emit_c3)

  ; 5. Emit @aot_next_gpu(%scratch, %cur, %nxt, %front_out, %visited, %ctrl)
  %sb2_n = shl i64 %state_bytes, 1
  store i64 %sb2_n, ptr %p_sc, align 8
  %p_cr2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 14
  %p_nr2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 15
  %p_ct2 = getelementptr inbounds %AotCg, ptr %cg, i32 0, i32 17
  store i64 -1, ptr %p_cr2, align 8
  store i64 -2, ptr %p_nr2, align 8
  store i32 0, ptr %p_ct2, align 4
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_next)
  call void @ac_emit_memcpy(ptr %cg, i64 -2, i64 -1, i64 %state_bytes)
  call void @ac_compile_action(ptr %cg, ptr null, ptr %next_node)
  call void @ac_cstr(ptr %cg, ptr @.mg_ret_v)
  call void @ac_cstr(ptr %cg, ptr @.mg_fn_end)

  ; Check if compilation failed at any point
  %is_fl = call i1 @ac_failed(ptr %cg)
  br i1 %is_fl, label %fail_ret, label %emit_init_k

emit_init_k:
  ; 6. Emit @init_kernel with packed initial states as i32 words
  call void @ac_cstr(ptr %cg, ptr @.mg_init_hdr)
  %raw_st = call ptr @arena_alloc(ptr %perm_arena, i64 %state_bytes)
  br label %is_loop

is_loop:
  %isi = phi i64 [ 0, %emit_init_k ], [ %isi1, %is_next ]
  %isd = icmp sge i64 %isi, %il_len
  br i1 %isd, label %init_tail, label %is_body

is_body:
  call ptr @rt_memset(ptr %raw_st, i8 0, i64 %state_bytes)
  %stp = getelementptr inbounds ptr, ptr %il_it, i64 %isi
  %st = load ptr, ptr %stp, align 8
  %st_vp = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %st_vals = load ptr, ptr %st_vp, align 8
  br label %pk_loop

pk_loop:
  %pki = phi i64 [ 0, %is_body ], [ %pki1, %pk_next ]
  %pkd = icmp sge i64 %pki, %nv64
  br i1 %pkd, label %st_words, label %pk_body
pk_body:
  %pk_vtp = getelementptr inbounds ptr, ptr %vt, i64 %pki
  %pk_vty = load ptr, ptr %pk_vtp, align 8
  %pk_vop = getelementptr inbounds i64, ptr %vo, i64 %pki
  %pk_off = load i64, ptr %pk_vop, align 8
  %pk_vp = getelementptr inbounds ptr, ptr %st_vals, i64 %pki
  %pk_v = load ptr, ptr %pk_vp, align 8
  %pk_dst = getelementptr inbounds i8, ptr %raw_st, i64 %pk_off
  %pk_rc = call i32 @ac_pack_val(ptr %cg, ptr %pk_vty, ptr %pk_v, ptr %pk_dst)
  %pk_ok = icmp ne i32 %pk_rc, 0
  br i1 %pk_ok, label %pk_next, label %fail_ret
pk_next:
  %pki1 = add i64 %pki, 1
  br label %pk_loop

st_words:
  br label %sw_loop
sw_loop:
  %swi = phi i64 [ 0, %st_words ], [ %swi1, %sw_body ]
  %swd = icmp sge i64 %swi, %packed_words
  br i1 %swd, label %is_emit, label %sw_body
sw_body:
  %wp = getelementptr inbounds i32, ptr %raw_st, i64 %swi
  %wv32 = load i32, ptr %wp, align 4
  %wv64 = sext i32 %wv32 to i64
  %rc_v = call i64 @ac_mlir_const_i32(ptr %cg, i64 %wv64)
  %rc_i = call i64 @ac_mlir_const_idx(ptr %cg, i64 %swi)
  call void @ac_mlir_store_word(ptr %cg, i64 %rc_i, i64 %rc_v)
  %swi1 = add i64 %swi, 1
  br label %sw_loop

is_emit:
  br i1 %has_inv_b, label %is_inv_y, label %is_inv_n
is_inv_y:
  call void @ac_cstr(ptr %cg, ptr @.mg_call_inv)
  br label %is_inv_n
is_inv_n:
  call void @ac_cstr(ptr %cg, ptr @.mg_init_emit)
  br label %is_next

is_next:
  %isi1 = add i64 %isi, 1
  br label %is_loop

init_tail:
  call void @ac_cstr(ptr %cg, ptr @.mg_init_tail1)
  call void @ac_i64(ptr %cg, i64 %max_depth)
  call void @ac_cstr(ptr %cg, ptr @.mg_init_tail2)

  ; 7. Emit @bfs_step_ab and @bfs_step_ba (check invariants ONCE per popped state!)
  call void @ac_cstr(ptr %cg, ptr @.mg_bfs_ab_h)
  call void @ac_cstr(ptr %cg, ptr @.mg_bfs_b1)
  call void @ac_i64(ptr %cg, i64 %packed_words)
  call void @ac_cstr(ptr %cg, ptr @.mg_bfs_b2)
  call void @ac_i64(ptr %cg, i64 %state_bytes)
  call void @ac_cstr(ptr %cg, ptr @.mg_bfs_b3)
  br i1 %has_inv_b, label %ab_inv, label %ab_inv_d
ab_inv:
  call void @ac_cstr(ptr %cg, ptr @.mg_call_inv)
  br label %ab_inv_d
ab_inv_d:
  %cdl_b = icmp ne i32 %check_deadlock, 0
  br i1 %cdl_b, label %ab_dl, label %ab_end
ab_dl:
  call void @ac_cstr(ptr %cg, ptr @.mg_bfs_dl)
  br label %ab_end
ab_end:
  call void @ac_cstr(ptr %cg, ptr @.mg_bfs_b4)

  ; 8. Emit @prepare_next_ab (single_step=1: runner ping-pongs descriptor sets ds_ab/ds_ba -> 2x smaller SPIR-V!)
  call void @ac_cstr(ptr %cg, ptr @.mg_prep_ab_h)
  call void @ac_cstr(ptr %cg, ptr @.mg_prep_b1)
  call void @ac_i64(ptr %cg, i64 %max_depth)
  call void @ac_cstr(ptr %cg, ptr @.mg_prep_b2)

  call void @ac_cstr(ptr %cg, ptr @.mg_mod_end)

  ; 9. Write emitted .mlir buffer to out_path
  %fd = call i32 @sys_open(ptr %out_path, i32 1537, i32 420)
  %fd_ok = icmp sge i32 %fd, 0
  br i1 %fd_ok, label %do_write, label %fail_ret

do_write:
  %bd_p = getelementptr inbounds %Buf, ptr %out_buf, i32 0, i32 0
  %bl_p = getelementptr inbounds %Buf, ptr %out_buf, i32 0, i32 1
  %bdata = load ptr, ptr %bd_p, align 8
  %blen = load i64, ptr %bl_p, align 8
  call i64 @sys_write(i32 %fd, ptr %bdata, i64 %blen)
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %out_buf)
  ret i32 0

fail_ret:
  call void @buf_free(ptr %out_buf)
  ret i32 -1
}
