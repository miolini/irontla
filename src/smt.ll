; =============================================================================
; IronTLA Native CDCL(T) SMT Solver & Apalache BMC Engine (src/smt.ll)
; =============================================================================
; 100% pure target-independent no_std LLVM IR (0 libc/CRT symbols, 0 external
; solver binaries required).
;
; Exports:
;   i32 @smt_run_bmc(ptr %mod, ptr %cfg, i64 %max_len, ptr %emit_smt_path, i32 %use_gpu)
;
; Implements:
;   1. Full 2-Watched-Literal CDCL SAT Solver (BCP, 1-UIP conflict-driven
;      clause learning, non-chronological backjumping, VSIDS activity heuristic)
;   2. Finite-Domain Theory Encoder (one-hot Int/Bool/Enum/Seq/Func domains,
;      Exactly-One, AllDifferent/Permutation detection, exact finite-domain
;      arithmetic +, -, *, \div, %, comparisons =, #, <, <=, >, >=, EXCEPT,
;      finite \A/\E unrolling, UNCHANGED, user-defined operator inlining)
;   3. Bounded Model Checking (BMC) for k = 0 .. max_len with authentic
;      Apalache/TLC counterexample trace decoding & optional SMT-LIB2 export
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
; Internal CDCL SAT Solver & SMT BMC Context Types
; -----------------------------------------------------------------------------
; %Cdcl:
;   0: arena       (ptr)
;   1: nvars       (i32)  1-indexed; var 1 is reserved constant TRUE (lit 2 = TRUE, lit 3 = FALSE)
;   2: cap_vars    (i32)
;   3: vals        (ptr -> i8[])   0=unassigned, 1=TRUE, -1=FALSE
;   4: levels      (ptr -> i32[])
;   5: reasons     (ptr -> i32[])  clause offset in cl_data, or -1 for decision
;   6: activity    (ptr -> i64[])
;   7: seen        (ptr -> i8[])
;   8: trail       (ptr -> i32[])
;   9: trail_len   (i32)
;  10: qhead       (i32)
;  11: trail_lim   (ptr -> i32[])
;  12: dl          (i32)
;  13: cl_data     (ptr -> i32[])  [len, lit0, lit1, ...]
;  14: cl_len      (i32)
;  15: cl_cap      (i32)
;  16: w_head      (ptr -> i32[])  head watch-node index per lit, -1=empty
;  17: w_cl        (ptr -> i32[])  clause offset
;  18: w_next      (ptr -> i32[])  next watch-node index
;  19: w_len       (i32)
;  20: w_cap       (i32)
;  21: unsat       (i32)
;  22: conflicts   (i64)
;  23: act_inc     (i64)
;  24: learnt_buf  (ptr -> i32[])
;  25: nclauses    (i32)
%Cdcl = type {
  ptr, i32, i32, ptr, ptr, ptr, ptr, ptr, ptr, i32, i32, ptr, i32,
  ptr, i32, i32, ptr, ptr, ptr, i32, i32, i32, i64, i64, ptr, i32
}

; %SmtVarInfo: per TLA+ state variable schema (64B)
;   0: sym_id      (i32)
;   1: kind        (i32)  0=scalar, 1=seq (1-based), 2=func (keyed)
;   2: arr_len     (i32)  1 for scalar, L for seq/func
;   3: dom_len     (i32)  number of distinct domain values per slot
;   4: is_perm     (i32)  1 if AllDifferent across slots (Permutation)
;   5: is_bool     (i32)  1 if BOOLEAN
;   6: dom_vals    (ptr -> %Val*[])
;   7: keys        (ptr -> %Val*[])  for kind=2 (func keys)
;   8: init_filter (ptr -> %AstNode*) optional filter pred from {p \in Base : P(p)}
;   9: filter_sym  (i32)  bound var sym in init_filter
;  10: pad         (i32)
%SmtVarInfo = type { i32, i32, i32, i32, i32, i32, ptr, ptr, ptr, i32, i32 }

; %SmtTerm: symbolic or concrete value (32B)
;   0: is_const    (i32)  1=concrete %Val*, 0=symbolic one-hot
;   1: oh_base     (i32)  first CDCL var id (1-based) for one-hot encoding
;   2: dom_len     (i32)  number of domain values
;   3: var_idx     (i32)  >=0 if referencing a whole seq/func state variable
;   4: const_val   (ptr)  %Val* when is_const=1
;   5: dom_vals    (ptr)  %Val*[] when is_const=0
%SmtTerm = type { i32, i32, i32, i32, ptr, ptr }

; %SmtCtx: BMC encoding context
;   0: arena       (ptr)
;   1: cdcl        (ptr -> %Cdcl*)
;   2: mod         (ptr -> %Module*)
;   3: cfg         (ptr -> %Config*)
;   4: eval_env    (ptr -> %Env*)
;   5: nvars       (i32)
;   6: vars        (ptr -> %SmtVarInfo[])
;   7: step_oh     (ptr -> i32[])  step_oh[step * total_slots + slot_off] = oh_base
;   8: var_slot_off(ptr -> i32[])  starting slot offset per var
;   9: total_slots (i32)
;  10: cur_step    (i32)
;  11: max_step    (i32)
;  12: loc_syms    (ptr -> i32[])  bound local variable sym_ids (up to 64)
;  13: loc_vals    (ptr -> %Val*[]) bound local concrete values
;  14: loc_terms   (ptr -> ptr[])  bound local %SmtTerm* (null if concrete)
;  15: loc_cnt     (i32)
;  16: err_flag    (i32)
;  17: smt2_buf    (ptr -> %Buf*)  non-null if emitting SMT-LIB2
%SmtCtx = type {
  ptr, ptr, ptr, ptr, ptr, i32, ptr, ptr, ptr, i32, i32, i32,
  ptr, ptr, ptr, i32, i32, ptr
}

; -----------------------------------------------------------------------------
; External Runtime, Parser, Value, Eval Declarations
; -----------------------------------------------------------------------------
declare ptr  @arena_alloc(ptr, i64)
declare i32  @gpu_vk_available()
declare i32  @gpu_runner_main(i32, ptr)
declare i32  @arena_init(ptr, i64)
declare void @arena_destroy(ptr)
declare i32  @buf_init(ptr, i64)
declare void @buf_free(ptr)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare i32  @buf_push_i64(ptr, i64)
declare ptr  @rt_memset(ptr, i8, i64)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i64  @rt_strlen(ptr)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare i64  @sys_time_ms()
declare i64  @sys_time_us()
declare ptr  @sys_temp_dir(ptr, i64)
declare i32  @sys_unlink(ptr)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare i64  @sys_execve(ptr, ptr, ptr)
declare ptr  @sys_get_envp()
declare void @sys_exit(i32) noreturn
declare ptr  @io_read_file(ptr, ptr, ptr)

declare ptr  @intern_get_str(i32, ptr)
declare i32  @module_find_var(ptr, i32)
declare ptr  @module_find_op(ptr, i32)
declare i32  @module_find_const(ptr, i32)

declare ptr  @val_make_int(ptr, i64)
declare ptr  @val_make_bool(ptr, i64)
declare ptr  @val_make_str(ptr, i32)
declare ptr  @val_make_seq(ptr, ptr, i64)
declare ptr  @val_make_func(ptr, ptr, i64)
declare i32  @val_cmp(ptr, ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare void @val_print(ptr)

declare ptr  @eval_expr(ptr, ptr, ptr)
declare i32  @eval_resolve_spec(ptr, i32, ptr, ptr)
declare ptr  @eval_lookup_cfg_ovr(i32)

; Thin internal wrappers over runtime I/O & buffer helpers
define internal void @io_print_cstr(ptr %s) {
  call void @io_write_cstr(i32 1, ptr %s)
  ret void
}
define internal void @io_println_cstr(ptr %s) {
  call void @io_write_cstr(i32 1, ptr %s)
  call void @io_write_nl(i32 1)
  ret void
}
define internal void @io_print_str(ptr %s, i64 %n) {
  call void @io_write_str(i32 1, ptr %s, i64 %n)
  ret void
}
define internal void @io_print_i64(i64 %v) {
  call void @io_write_i64(i32 1, i64 %v)
  ret void
}
define internal void @buf_push_str(ptr %b, ptr %s, i64 %n) {
  call i32 @buf_push_bytes(ptr %b, ptr %s, i64 %n)
  ret void
}
define internal void @buf_push_cstr(ptr %b, ptr %s) {
  %l = call i64 @rt_strlen(ptr %s)
  call i32 @buf_push_bytes(ptr %b, ptr %s, i64 %l)
  ret void
}
define internal void @buf_push_dec(ptr %b, i64 %v) {
entry:
  %tmp = alloca [24 x i8], align 1
  %is0 = icmp eq i64 %v, 0
  br i1 %is0, label %p0, label %loop
p0:
  store i8 48, ptr %tmp, align 1
  call i32 @buf_push_bytes(ptr %b, ptr %tmp, i64 1)
  ret void
loop:
  %cur = phi i64 [ %v, %entry ], [ %q, %step ]
  %idx = phi i64 [ 23, %entry ], [ %nidx, %step ]
  %done = icmp eq i64 %cur, 0
  br i1 %done, label %emit, label %step
step:
  %r = urem i64 %cur, 10
  %q = udiv i64 %cur, 10
  %r8 = trunc i64 %r to i8
  %ch = add i8 %r8, 48
  %p = getelementptr inbounds [24 x i8], ptr %tmp, i64 0, i64 %idx
  store i8 %ch, ptr %p, align 1
  %nidx = sub i64 %idx, 1
  br label %loop
emit:
  %st = add i64 %idx, 1
  %len = sub i64 24, %st
  %sp = getelementptr inbounds [24 x i8], ptr %tmp, i64 0, i64 %st
  call i32 @buf_push_bytes(ptr %b, ptr %sp, i64 %len)
  ret void
}
define internal ptr @intern_get(i32 %id) {
  %lp = alloca i64, align 8
  %s = call ptr @intern_get_str(i32 %id, ptr %lp)
  ret ptr %s
}
define internal i64 @io_write_file(ptr %path, ptr %data, i64 %len) {
  %fd = call i32 @sys_open(ptr %path, i32 1537, i32 420)
  %ok = icmp sge i32 %fd, 0
  br i1 %ok, label %wr, label %fail
wr:
  %n = call i64 @sys_write(i32 %fd, ptr %data, i64 %len)
  call i32 @sys_close(i32 %fd)
  ret i64 %n
fail:
  ret i64 -1
}

; -----------------------------------------------------------------------------
; String Constants
; -----------------------------------------------------------------------------
@.smt_banner     = private unnamed_addr constant [50 x i8] c"IronTLA Apalache SMT Engine (pure no_std CDCL(T))\00"
@.smt_sat_hdr    = private unnamed_addr constant [20 x i8] c"Error: Invariant \00\00\00"
@.smt_inv_prefix = private unnamed_addr constant [18 x i8] c"Error: Invariant \00"
@.smt_inv_suffix = private unnamed_addr constant [14 x i8] c" is violated.\00"
@.smt_trace_hdr  = private unnamed_addr constant [49 x i8] c"Error: The behavior up to this point is:\0A\00\00\00\00\00\00\00\00"
@.smt_st_hdr     = private unnamed_addr constant [7 x i8]  c"State \00"
@.smt_st_init    = private unnamed_addr constant [22 x i8] c": <Initial predicate>\00"
@.smt_st_next    = private unnamed_addr constant [11 x i8] c": <Action>\00"
@.smt_var_pre    = private unnamed_addr constant [4 x i8]  c"/\\ \00"
@.smt_var_eq     = private unnamed_addr constant [4 x i8]  c" = \00"
@.smt_unsat_msg  = private unnamed_addr constant [61 x i8] c"Model checking completed (SMT BMC). No error has been found.\00"
@.smt_stats_1    = private unnamed_addr constant [12 x i8] c"SMT stats: \00"
@.smt_stats_v    = private unnamed_addr constant [8 x i8]  c" vars, \00"
@.smt_stats_c    = private unnamed_addr constant [11 x i8] c" clauses, \00"
@.smt_stats_cf   = private unnamed_addr constant [13 x i8] c" conflicts, \00"
@.smt_stats_ms   = private unnamed_addr constant [4 x i8]  c" ms\00"
@.smt_len_msg    = private unnamed_addr constant [19 x i8] c"Checked up to len=\00"
@.smt_nl         = private unnamed_addr constant [2 x i8]  c"\0A\00"
@.smt_err_nospec = private unnamed_addr constant [46 x i8] c"Error: SMT mode could not resolve Init/Next.\0A\00"
@.smt_err_dom    = private unnamed_addr constant [58 x i8] c"Error: SMT mode could not infer finite domains for spec.\0A\00"
@.smt_emitted    = private unnamed_addr constant [22 x i8] c"Wrote SMT-LIB2 file: \00"
@.smt2_hdr_clean = private unnamed_addr constant [54 x i8] c"; Generated by IronTLA SMT Engine\0A(set-logic QF_LIA)\0A\00"
@.smt2_decl1     = private unnamed_addr constant [16 x i8] c"(declare-const \00"
@.smt2_decl2     = private unnamed_addr constant [7 x i8]  c" Int)\0A\00"
@.smt2_tail      = private unnamed_addr constant [25 x i8] c"(check-sat)\0A(get-model)\0A\00"
@.smt2_us        = private unnamed_addr constant [2 x i8]  c"_\00"
@.smt_gpu_runner = private unnamed_addr constant [27 x i8] c"./build/irontla-gpu-runner\00"
@.smt_gpu_flag   = private unnamed_addr constant [6 x i8]  c"--smt\00"
@.smt_gpu_mlir   = private unnamed_addr constant [19 x i8] c"gpu/smt_solve.mlir\00"
@.smt_hex        = private unnamed_addr constant [17 x i8] c"0123456789abcdef\00"
@.smt_cnf_pfx    = private unnamed_addr constant [17 x i8] c"irontla_smt_cnf_\00"
@.smt_out_pfx    = private unnamed_addr constant [17 x i8] c"irontla_smt_out_\00"
@.smt_bin_ext    = private unnamed_addr constant [5 x i8]  c".bin\00"
@g_smt_tmp_seq   = internal global i64 0, align 8

; =============================================================================
; PART 1: Pure no_std 2-Watched-Literal CDCL SAT Solver
; =============================================================================

define internal void @cdcl_init(ptr %s, ptr %arena, i32 %max_vars, i32 %max_cl_ints) {
entry:
  call ptr @rt_memset(ptr %s, i8 0, i64 200)
  store ptr %arena, ptr %s, align 8
  %p_cv = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 2
  store i32 %max_vars, ptr %p_cv, align 4
  %mv64 = sext i32 %max_vars to i64
  %mv1 = add i64 %mv64, 2
  %mv4 = shl i64 %mv1, 2
  %mv8 = shl i64 %mv1, 3
  %nlits = shl i64 %mv1, 1
  %nlits4 = shl i64 %nlits, 2
  %mc64 = sext i32 %max_cl_ints to i64
  %mc4 = shl i64 %mc64, 2
  %wcap64 = shl i64 %mc64, 1
  %wcap4 = shl i64 %wcap64, 2

  %vals = call ptr @arena_alloc(ptr %arena, i64 %mv1)
  call ptr @rt_memset(ptr %vals, i8 0, i64 %mv1)
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  store ptr %vals, ptr %p_vals, align 8

  %lvls = call ptr @arena_alloc(ptr %arena, i64 %mv4)
  call ptr @rt_memset(ptr %lvls, i8 0, i64 %mv4)
  %p_lvls = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 4
  store ptr %lvls, ptr %p_lvls, align 8

  %rsns = call ptr @arena_alloc(ptr %arena, i64 %mv4)
  call ptr @rt_memset(ptr %rsns, i8 -1, i64 %mv4)
  %p_rsns = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 5
  store ptr %rsns, ptr %p_rsns, align 8

  %acts = call ptr @arena_alloc(ptr %arena, i64 %mv8)
  call ptr @rt_memset(ptr %acts, i8 0, i64 %mv8)
  %p_acts = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 6
  store ptr %acts, ptr %p_acts, align 8

  %seen = call ptr @arena_alloc(ptr %arena, i64 %mv1)
  call ptr @rt_memset(ptr %seen, i8 0, i64 %mv1)
  %p_seen = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 7
  store ptr %seen, ptr %p_seen, align 8

  %trail = call ptr @arena_alloc(ptr %arena, i64 %mv4)
  %p_trail = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 8
  store ptr %trail, ptr %p_trail, align 8

  %tlim = call ptr @arena_alloc(ptr %arena, i64 %mv4)
  %p_tlim = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 11
  store ptr %tlim, ptr %p_tlim, align 8

  %cl = call ptr @arena_alloc(ptr %arena, i64 %mc4)
  %p_cl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 13
  store ptr %cl, ptr %p_cl, align 8
  %p_ccap = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 15
  store i32 %max_cl_ints, ptr %p_ccap, align 4

  %wh = call ptr @arena_alloc(ptr %arena, i64 %nlits4)
  call ptr @rt_memset(ptr %wh, i8 -1, i64 %nlits4)
  %p_wh = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 16
  store ptr %wh, ptr %p_wh, align 8

  %wcl = call ptr @arena_alloc(ptr %arena, i64 %wcap4)
  %p_wcl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 17
  store ptr %wcl, ptr %p_wcl, align 8

  %wnxt = call ptr @arena_alloc(ptr %arena, i64 %wcap4)
  %p_wnxt = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 18
  store ptr %wnxt, ptr %p_wnxt, align 8

  %wcap32 = trunc i64 %wcap64 to i32
  %p_wcap = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 20
  store i32 %wcap32, ptr %p_wcap, align 4

  %p_ainc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 23
  store i64 1024, ptr %p_ainc, align 8

  %lbuf = call ptr @arena_alloc(ptr %arena, i64 %mv4)
  %p_lbuf = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 24
  store ptr %lbuf, ptr %p_lbuf, align 8

  ; Reserve var 1 = constant TRUE (lit 2 = TRUE, lit 3 = FALSE)
  %v1 = call i32 @cdcl_new_var(ptr %s)
  %ok1 = call i32 @cdcl_enqueue(ptr %s, i32 2, i32 -1)
  ret void
}

define internal i32 @cdcl_new_var(ptr %s) {
entry:
  %p_nv = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %p_cv = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 2
  %cv = load i32, ptr %p_cv, align 4
  %nnv = add i32 %nv, 1
  %ok = icmp sle i32 %nnv, %cv
  br i1 %ok, label %st, label %ovf
st:
  store i32 %nnv, ptr %p_nv, align 4
  ret i32 %nnv
ovf:
  %p_u = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 21
  store i32 1, ptr %p_u, align 4
  ret i32 1
}

; Returns 1 if lit is TRUE, -1 if FALSE, 0 if unassigned
define internal i32 @cdcl_lit_val(ptr %s, i32 %lit) {
entry:
  %v = lshr i32 %lit, 1
  %sign = and i32 %lit, 1
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  %vals = load ptr, ptr %p_vals, align 8
  %v64 = zext i32 %v to i64
  %vp = getelementptr inbounds i8, ptr %vals, i64 %v64
  %raw = load i8, ptr %vp, align 1
  %r32 = sext i8 %raw to i32
  %is_neg = icmp ne i32 %sign, 0
  %neg = sub i32 0, %r32
  %res = select i1 %is_neg, i32 %neg, i32 %r32
  ret i32 %res
}

define internal i32 @cdcl_enqueue(ptr %s, i32 %lit, i32 %reason) {
entry:
  %cur = call i32 @cdcl_lit_val(ptr %s, i32 %lit)
  %is_t = icmp eq i32 %cur, 1
  br i1 %is_t, label %ret_1, label %chk_f
chk_f:
  %is_f = icmp eq i32 %cur, -1
  br i1 %is_f, label %ret_0, label %assign
assign:
  %v = lshr i32 %lit, 1
  %sign = and i32 %lit, 1
  %v64 = zext i32 %v to i64
  %is_neg = icmp ne i32 %sign, 0
  %bval = select i1 %is_neg, i8 -1, i8 1
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  %vals = load ptr, ptr %p_vals, align 8
  %vp = getelementptr inbounds i8, ptr %vals, i64 %v64
  store i8 %bval, ptr %vp, align 1

  %p_dl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 12
  %dl = load i32, ptr %p_dl, align 4
  %p_lvls = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 4
  %lvls = load ptr, ptr %p_lvls, align 8
  %lp = getelementptr inbounds i32, ptr %lvls, i64 %v64
  store i32 %dl, ptr %lp, align 4

  %p_rsns = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 5
  %rsns = load ptr, ptr %p_rsns, align 8
  %rp = getelementptr inbounds i32, ptr %rsns, i64 %v64
  store i32 %reason, ptr %rp, align 4

  %p_tr = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 8
  %tr = load ptr, ptr %p_tr, align 8
  %p_tl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 9
  %tl = load i32, ptr %p_tl, align 4
  %tl64 = sext i32 %tl to i64
  %tp = getelementptr inbounds i32, ptr %tr, i64 %tl64
  store i32 %lit, ptr %tp, align 4
  %ntl = add i32 %tl, 1
  store i32 %ntl, ptr %p_tl, align 4
  ret i32 1
ret_1:
  ret i32 1
ret_0:
  ret i32 0
}

define internal void @cdcl_watch_add(ptr %s, i32 %lit, i32 %cl_off) {
entry:
  %p_wl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 19
  %wl = load i32, ptr %p_wl, align 4
  %p_wc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 20
  %wc = load i32, ptr %p_wc, align 4
  %ok = icmp slt i32 %wl, %wc
  br i1 %ok, label %do_add, label %done
do_add:
  %p_wh = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 16
  %wh = load ptr, ptr %p_wh, align 8
  %p_wcl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 17
  %wcl = load ptr, ptr %p_wcl, align 8
  %p_wnxt = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 18
  %wnxt = load ptr, ptr %p_wnxt, align 8
  %l64 = zext i32 %lit to i64
  %hp = getelementptr inbounds i32, ptr %wh, i64 %l64
  %old_h = load i32, ptr %hp, align 4
  %wl64 = sext i32 %wl to i64
  %cp = getelementptr inbounds i32, ptr %wcl, i64 %wl64
  store i32 %cl_off, ptr %cp, align 4
  %np = getelementptr inbounds i32, ptr %wnxt, i64 %wl64
  store i32 %old_h, ptr %np, align 4
  store i32 %wl, ptr %hp, align 4
  %nwl = add i32 %wl, 1
  store i32 %nwl, ptr %p_wl, align 4
  ret void
done:
  ret void
}

define internal i32 @cdcl_add_clause(ptr %s, ptr %lits, i32 %len) {
entry:
  %p_u = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 21
  %u = load i32, ptr %p_u, align 4
  %is_u = icmp ne i32 %u, 0
  br i1 %is_u, label %ret_0, label %chk_empty
chk_empty:
  %emp = icmp sle i32 %len, 0
  br i1 %emp, label %set_unsat, label %chk_unit
chk_unit:
  %is_1 = icmp eq i32 %len, 1
  br i1 %is_1, label %do_unit, label %chk_cap
do_unit:
  %l0 = load i32, ptr %lits, align 4
  %ok = call i32 @cdcl_enqueue(ptr %s, i32 %l0, i32 -1)
  %ok_b = icmp ne i32 %ok, 0
  br i1 %ok_b, label %ret_1, label %set_unsat
chk_cap:
  %p_cll = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 14
  %cll = load i32, ptr %p_cll, align 4
  %p_clc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 15
  %clc = load i32, ptr %p_clc, align 4
  %need = add i32 %len, 1
  %end = add i32 %cll, %need
  %fits = icmp sle i32 %end, %clc
  br i1 %fits, label %store_cl, label %set_unsat
store_cl:
  %p_cld = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 13
  %cld = load ptr, ptr %p_cld, align 8
  %off64 = sext i32 %cll to i64
  %lenp = getelementptr inbounds i32, ptr %cld, i64 %off64
  store i32 %len, ptr %lenp, align 4
  br label %cp_loop
cp_loop:
  %i = phi i32 [ 0, %store_cl ], [ %ni, %cp_step ]
  %done = icmp sge i32 %i, %len
  br i1 %done, label %attach, label %cp_step
cp_step:
  %i64 = sext i32 %i to i64
  %sp = getelementptr inbounds i32, ptr %lits, i64 %i64
  %lv = load i32, ptr %sp, align 4
  %di = add i64 %off64, 1
  %di2 = add i64 %di, %i64
  %dp = getelementptr inbounds i32, ptr %cld, i64 %di2
  store i32 %lv, ptr %dp, align 4
  %ni = add i32 %i, 1
  br label %cp_loop
attach:
  store i32 %end, ptr %p_cll, align 4
  %p_nc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 25
  %nc = load i32, ptr %p_nc, align 4
  %nnc = add i32 %nc, 1
  store i32 %nnc, ptr %p_nc, align 4
  %w0 = load i32, ptr %lits, align 4
  %p_w1 = getelementptr inbounds i32, ptr %lits, i64 1
  %w1 = load i32, ptr %p_w1, align 4
  %nw0 = xor i32 %w0, 1
  %nw1 = xor i32 %w1, 1
  call void @cdcl_watch_add(ptr %s, i32 %nw0, i32 %cll)
  call void @cdcl_watch_add(ptr %s, i32 %nw1, i32 %cll)
  ret i32 1
set_unsat:
  store i32 1, ptr %p_u, align 4
  ret i32 0
ret_0:
  ret i32 0
ret_1:
  ret i32 1
}

; Unit propagation (2-watched-literals). Returns -1 if ok, else conflicting clause offset.
define internal i32 @cdcl_propagate(ptr %s) {
entry:
  %p_qh = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 10
  %p_tl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 9
  %p_tr = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 8
  %tr = load ptr, ptr %p_tr, align 8
  %p_wh = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 16
  %wh = load ptr, ptr %p_wh, align 8
  %p_wcl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 17
  %wcl = load ptr, ptr %p_wcl, align 8
  %p_wnxt = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 18
  %wnxt = load ptr, ptr %p_wnxt, align 8
  %p_cld = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 13
  %cld = load ptr, ptr %p_cld, align 8
  br label %outer

outer:
  %qh = load i32, ptr %p_qh, align 4
  %tl = load i32, ptr %p_tl, align 4
  %more = icmp slt i32 %qh, %tl
  br i1 %more, label %pop, label %ret_ok

pop:
  %qh64 = sext i32 %qh to i64
  %tp = getelementptr inbounds i32, ptr %tr, i64 %qh64
  %p = load i32, ptr %tp, align 4
  %nqh = add i32 %qh, 1
  store i32 %nqh, ptr %p_qh, align 4
  %false_lit = xor i32 %p, 1
  %p64 = zext i32 %p to i64
  %hp = getelementptr inbounds i32, ptr %wh, i64 %p64
  %first = load i32, ptr %hp, align 4
  br label %wloop

wloop:
  %prev_ptr = phi ptr [ %hp, %pop ], [ %next_prev, %w_keep ], [ %prev_ptr, %w_moved ]
  %cur = phi i32 [ %first, %pop ], [ %nxt, %w_keep ], [ %nxt, %w_moved ]
  %wdone = icmp slt i32 %cur, 0
  br i1 %wdone, label %outer, label %wbody

wbody:
  %cur64 = sext i32 %cur to i64
  %wcl_p = getelementptr inbounds i32, ptr %wcl, i64 %cur64
  %cl_off = load i32, ptr %wcl_p, align 4
  %wnxt_p = getelementptr inbounds i32, ptr %wnxt, i64 %cur64
  %nxt = load i32, ptr %wnxt_p, align 4
  %co64 = sext i32 %cl_off to i64
  %c_len_p = getelementptr inbounds i32, ptr %cld, i64 %co64
  %c_len = load i32, ptr %c_len_p, align 4
  %c_l0_p = getelementptr inbounds i32, ptr %c_len_p, i64 1
  %c_l1_p = getelementptr inbounds i32, ptr %c_len_p, i64 2
  %c_l0 = load i32, ptr %c_l0_p, align 4
  %c_l1 = load i32, ptr %c_l1_p, align 4
  ; Ensure false_lit is in slot 1 (swap 0 and 1 if l0 == false_lit)
  %l0_is_f = icmp eq i32 %c_l0, %false_lit
  br i1 %l0_is_f, label %swap01, label %chk_other

swap01:
  store i32 %c_l1, ptr %c_l0_p, align 4
  store i32 %c_l0, ptr %c_l1_p, align 4
  br label %chk_other

chk_other:
  %other = phi i32 [ %c_l1, %swap01 ], [ %c_l0, %wbody ]
  %ov = call i32 @cdcl_lit_val(ptr %s, i32 %other)
  %other_t = icmp eq i32 %ov, 1
  br i1 %other_t, label %w_keep, label %scan_init

scan_init:
  br label %scan_loop

scan_loop:
  %k = phi i32 [ 2, %scan_init ], [ %nk, %scan_next ]
  %sdone = icmp sge i32 %k, %c_len
  br i1 %sdone, label %unit_or_confl, label %scan_body

scan_body:
  %k64 = sext i32 %k to i64
  %k1 = add i64 %k64, 1
  %ck_p = getelementptr inbounds i32, ptr %c_len_p, i64 %k1
  %ck = load i32, ptr %ck_p, align 4
  %kv = call i32 @cdcl_lit_val(ptr %s, i32 %ck)
  %not_f = icmp ne i32 %kv, -1
  br i1 %not_f, label %move_watch, label %scan_next

scan_next:
  %nk = add i32 %k, 1
  br label %scan_loop

move_watch:
  ; Swap slot 1 with slot k and re-attach watch node to ~ck
  %old1 = load i32, ptr %c_l1_p, align 4
  store i32 %ck, ptr %c_l1_p, align 4
  store i32 %old1, ptr %ck_p, align 4
  ; Unlink cur from p's watch list
  store i32 %nxt, ptr %prev_ptr, align 4
  ; Link cur into (~ck)'s watch list
  %nck = xor i32 %ck, 1
  %nck64 = zext i32 %nck to i64
  %nck_hp = getelementptr inbounds i32, ptr %wh, i64 %nck64
  %nck_old = load i32, ptr %nck_hp, align 4
  store i32 %nck_old, ptr %wnxt_p, align 4
  store i32 %cur, ptr %nck_hp, align 4
  br label %w_moved

w_moved:
  br label %wloop

unit_or_confl:
  %is_confl = icmp eq i32 %ov, -1
  br i1 %is_confl, label %ret_confl, label %do_enq

do_enq:
  %eok = call i32 @cdcl_enqueue(ptr %s, i32 %other, i32 %cl_off)
  br label %w_keep

w_keep:
  %next_prev = getelementptr inbounds i32, ptr %wnxt, i64 %cur64
  br label %wloop

ret_confl:
  ret i32 %cl_off

ret_ok:
  ret i32 -1
}

define internal void @cdcl_backtrack(ptr %s, i32 %target_dl) {
entry:
  %p_dl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 12
  %dl = load i32, ptr %p_dl, align 4
  %need = icmp sgt i32 %dl, %target_dl
  br i1 %need, label %do_bt, label %done
do_bt:
  %p_tlim = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 11
  %tlim = load ptr, ptr %p_tlim, align 8
  %td64 = sext i32 %target_dl to i64
  %lim_p = getelementptr inbounds i32, ptr %tlim, i64 %td64
  %lim = load i32, ptr %lim_p, align 4
  %p_tl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 9
  %tl = load i32, ptr %p_tl, align 4
  %p_tr = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 8
  %tr = load ptr, ptr %p_tr, align 8
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  %vals = load ptr, ptr %p_vals, align 8
  %p_rsns = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 5
  %rsns = load ptr, ptr %p_rsns, align 8
  br label %bt_loop
bt_loop:
  %i = phi i32 [ %tl, %do_bt ], [ %ni, %bt_body ]
  %more = icmp sgt i32 %i, %lim
  br i1 %more, label %bt_body, label %bt_fin
bt_body:
  %ni = sub i32 %i, 1
  %ni64 = sext i32 %ni to i64
  %tp = getelementptr inbounds i32, ptr %tr, i64 %ni64
  %lit = load i32, ptr %tp, align 4
  %v = lshr i32 %lit, 1
  %v64 = zext i32 %v to i64
  %vp = getelementptr inbounds i8, ptr %vals, i64 %v64
  store i8 0, ptr %vp, align 1
  %rp = getelementptr inbounds i32, ptr %rsns, i64 %v64
  store i32 -1, ptr %rp, align 4
  br label %bt_loop
bt_fin:
  store i32 %lim, ptr %p_tl, align 4
  %p_qh = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 10
  store i32 %lim, ptr %p_qh, align 4
  store i32 %target_dl, ptr %p_dl, align 4
  ret void
done:
  ret void
}

define internal void @cdcl_bump_var(ptr %s, i32 %v) {
entry:
  %p_acts = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 6
  %acts = load ptr, ptr %p_acts, align 8
  %p_inc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 23
  %inc = load i64, ptr %p_inc, align 8
  %v64 = zext i32 %v to i64
  %ap = getelementptr inbounds i64, ptr %acts, i64 %v64
  %old = load i64, ptr %ap, align 8
  %nv = add i64 %old, %inc
  store i64 %nv, ptr %ap, align 8
  %big = icmp sgt i64 %nv, 1000000000000
  br i1 %big, label %rescale, label %done
rescale:
  %p_nv = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 1
  %nvars = load i32, ptr %p_nv, align 4
  br label %rloop
rloop:
  %i = phi i32 [ 1, %rescale ], [ %ni, %rbody ]
  %rdone = icmp sgt i32 %i, %nvars
  br i1 %rdone, label %rfin, label %rbody
rbody:
  %i64 = zext i32 %i to i64
  %rp = getelementptr inbounds i64, ptr %acts, i64 %i64
  %rv = load i64, ptr %rp, align 8
  %shr = lshr i64 %rv, 10
  store i64 %shr, ptr %rp, align 8
  %ni = add i32 %i, 1
  br label %rloop
rfin:
  %ninc = lshr i64 %inc, 10
  %ninc_ok = icmp sgt i64 %ninc, 0
  %ninc2 = select i1 %ninc_ok, i64 %ninc, i64 1
  store i64 %ninc2, ptr %p_inc, align 8
  ret void
done:
  ret void
}

; 1-UIP Conflict Analysis. Writes learned clause into s->learnt_buf[0..out_len-1],
; sets *out_bt_dl, and returns out_len.
define internal i32 @cdcl_analyze(ptr %s, i32 %confl_off, ptr %out_bt_dl) {
entry:
  %p_dl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 12
  %dl = load i32, ptr %p_dl, align 4
  %p_lvls = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 4
  %lvls = load ptr, ptr %p_lvls, align 8
  %p_rsns = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 5
  %rsns = load ptr, ptr %p_rsns, align 8
  %p_seen = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 7
  %seen = load ptr, ptr %p_seen, align 8
  %p_tr = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 8
  %tr = load ptr, ptr %p_tr, align 8
  %p_tl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 9
  %tl = load i32, ptr %p_tl, align 4
  %p_cld = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 13
  %cld = load ptr, ptr %p_cld, align 8
  %p_lb = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 24
  %lb = load ptr, ptr %p_lb, align 8

  %idx0 = sub i32 %tl, 1
  br label %res_loop

res_loop:
  %c_off = phi i32 [ %confl_off, %entry ], [ %next_rsn, %res_next ]
  %p_lit = phi i32 [ -1, %entry ], [ %next_p, %res_next ]
  %pathC = phi i32 [ 0, %entry ], [ %pathC_dec, %res_next ]
  %llen  = phi i32 [ 1, %entry ], [ %llen_after, %res_next ]
  %tidx  = phi i32 [ %idx0, %entry ], [ %tidx_after, %res_next ]

  %co64 = sext i32 %c_off to i64
  %cl_p = getelementptr inbounds i32, ptr %cld, i64 %co64
  %cl_n = load i32, ptr %cl_p, align 4
  %is_first = icmp slt i32 %p_lit, 0
  %start_j = select i1 %is_first, i32 0, i32 1
  br label %cl_loop

cl_loop:
  %j = phi i32 [ %start_j, %res_loop ], [ %nj, %cl_next ]
  %pc_cur = phi i32 [ %pathC, %res_loop ], [ %pc_next, %cl_next ]
  %ll_cur = phi i32 [ %llen, %res_loop ], [ %ll_next, %cl_next ]
  %jdone = icmp sge i32 %j, %cl_n
  br i1 %jdone, label %find_uip, label %cl_body

cl_body:
  %j64 = sext i32 %j to i64
  %j1 = add i64 %j64, 1
  %qp = getelementptr inbounds i32, ptr %cl_p, i64 %j1
  %q = load i32, ptr %qp, align 4
  %qv = lshr i32 %q, 1
  %qv64 = zext i32 %qv to i64
  %sp = getelementptr inbounds i8, ptr %seen, i64 %qv64
  %sv = load i8, ptr %sp, align 1
  %unseen = icmp eq i8 %sv, 0
  %lp = getelementptr inbounds i32, ptr %lvls, i64 %qv64
  %ql = load i32, ptr %lp, align 4
  %gt0 = icmp sgt i32 %ql, 0
  %take = and i1 %unseen, %gt0
  br i1 %take, label %mark_q, label %cl_next

mark_q:
  store i8 1, ptr %sp, align 1
  call void @cdcl_bump_var(ptr %s, i32 %qv)
  %at_dl = icmp sge i32 %ql, %dl
  br i1 %at_dl, label %inc_pc, label %add_learnt

inc_pc:
  %pc_inc = add i32 %pc_cur, 1
  br label %cl_next

add_learnt:
  %ll64 = sext i32 %ll_cur to i64
  %lbp = getelementptr inbounds i32, ptr %lb, i64 %ll64
  store i32 %q, ptr %lbp, align 4
  %ll_inc = add i32 %ll_cur, 1
  br label %cl_next

cl_next:
  %pc_next = phi i32 [ %pc_cur, %cl_body ], [ %pc_inc, %inc_pc ], [ %pc_cur, %add_learnt ]
  %ll_next = phi i32 [ %ll_cur, %cl_body ], [ %ll_cur, %inc_pc ], [ %ll_inc, %add_learnt ]
  %nj = add i32 %j, 1
  br label %cl_loop

find_uip:
  br label %uip_scan

uip_scan:
  %ti = phi i32 [ %tidx, %find_uip ], [ %nti, %uip_skip ]
  %ti64 = sext i32 %ti to i64
  %trp = getelementptr inbounds i32, ptr %tr, i64 %ti64
  %cand = load i32, ptr %trp, align 4
  %cv = lshr i32 %cand, 1
  %cv64 = zext i32 %cv to i64
  %csp = getelementptr inbounds i8, ptr %seen, i64 %cv64
  %csv = load i8, ptr %csp, align 1
  %is_seen = icmp ne i8 %csv, 0
  br i1 %is_seen, label %uip_hit, label %uip_skip

uip_skip:
  %nti = sub i32 %ti, 1
  br label %uip_scan

uip_hit:
  store i8 0, ptr %csp, align 1
  %tidx_after = sub i32 %ti, 1
  %pathC_dec = sub i32 %pc_cur, 1
  %done_uip = icmp sle i32 %pathC_dec, 0
  br i1 %done_uip, label %finish_uip, label %res_next

res_next:
  %llen_after = add i32 %ll_cur, 0
  %next_p = add i32 %cand, 0
  %rsnp = getelementptr inbounds i32, ptr %rsns, i64 %cv64
  %next_rsn = load i32, ptr %rsnp, align 4
  br label %res_loop

finish_uip:
  %uip_lit = xor i32 %cand, 1
  store i32 %uip_lit, ptr %lb, align 4
  ; Clear seen flags on learned literals & find highest lower-level literal for slot 1
  %has_more = icmp sgt i32 %ll_cur, 1
  br i1 %has_more, label %find_bt_init, label %bt_zero

bt_zero:
  store i32 0, ptr %out_bt_dl, align 4
  ret i32 %ll_cur

find_bt_init:
  br label %fbt_loop

fbt_loop:
  %fi = phi i32 [ 1, %find_bt_init ], [ %fni, %fbt_next ]
  %max_i = phi i32 [ 1, %find_bt_init ], [ %nmax_i, %fbt_next ]
  %max_l = phi i32 [ -1, %find_bt_init ], [ %nmax_l, %fbt_next ]
  %fdone = icmp sge i32 %fi, %ll_cur
  br i1 %fdone, label %fbt_fin, label %fbt_body

fbt_body:
  %fi64 = sext i32 %fi to i64
  %flp = getelementptr inbounds i32, ptr %lb, i64 %fi64
  %flit = load i32, ptr %flp, align 4
  %fv = lshr i32 %flit, 1
  %fv64 = zext i32 %fv to i64
  %fsp = getelementptr inbounds i8, ptr %seen, i64 %fv64
  store i8 0, ptr %fsp, align 1
  %flvlp = getelementptr inbounds i32, ptr %lvls, i64 %fv64
  %flvl = load i32, ptr %flvlp, align 4
  %better = icmp sgt i32 %flvl, %max_l
  %nmax_i = select i1 %better, i32 %fi, i32 %max_i
  %nmax_l = select i1 %better, i32 %flvl, i32 %max_l
  br label %fbt_next

fbt_next:
  %fni = add i32 %fi, 1
  br label %fbt_loop

fbt_fin:
  ; Swap lb[1] and lb[max_i]
  %lb1_p = getelementptr inbounds i32, ptr %lb, i64 1
  %mi64 = sext i32 %max_i to i64
  %lbm_p = getelementptr inbounds i32, ptr %lb, i64 %mi64
  %v1 = load i32, ptr %lb1_p, align 4
  %vm = load i32, ptr %lbm_p, align 4
  store i32 %vm, ptr %lb1_p, align 4
  store i32 %v1, ptr %lbm_p, align 4
  store i32 %max_l, ptr %out_bt_dl, align 4
  ret i32 %ll_cur
}

; Pick highest-activity unassigned variable (returns 0 if all assigned -> SAT)
define internal i32 @cdcl_pick_branch_var(ptr %s) {
entry:
  %p_nv = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  %vals = load ptr, ptr %p_vals, align 8
  %p_acts = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 6
  %acts = load ptr, ptr %p_acts, align 8
  br label %loop

loop:
  %i = phi i32 [ 1, %entry ], [ %ni, %next ]
  %best_v = phi i32 [ 0, %entry ], [ %nbv, %next ]
  %best_a = phi i64 [ -1, %entry ], [ %nba, %next ]
  %done = icmp sgt i32 %i, %nv
  br i1 %done, label %ret_best, label %body

body:
  %i64 = zext i32 %i to i64
  %vp = getelementptr inbounds i8, ptr %vals, i64 %i64
  %vv = load i8, ptr %vp, align 1
  %unass = icmp eq i8 %vv, 0
  br i1 %unass, label %chk_act, label %next

chk_act:
  %ap = getelementptr inbounds i64, ptr %acts, i64 %i64
  %av = load i64, ptr %ap, align 8
  %gt = icmp sgt i64 %av, %best_a
  %cbv = select i1 %gt, i32 %i, i32 %best_v
  %cba = select i1 %gt, i64 %av, i64 %best_a
  br label %next

next:
  %nbv = phi i32 [ %best_v, %body ], [ %cbv, %chk_act ]
  %nba = phi i64 [ %best_a, %body ], [ %cba, %chk_act ]
  %ni = add i32 %i, 1
  br label %loop

ret_best:
  ret i32 %best_v
}

; Main CDCL solve loop: returns 1=SAT, 0=UNSAT
define internal i32 @cdcl_solve(ptr %s) {
entry:
  %p_u = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 21
  %u = load i32, ptr %p_u, align 4
  %is_u = icmp ne i32 %u, 0
  br i1 %is_u, label %ret_unsat, label %loop

loop:
  %confl = call i32 @cdcl_propagate(ptr %s)
  %has_c = icmp sge i32 %confl, 0
  br i1 %has_c, label %on_confl, label %decide

on_confl:
  %p_cf = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 22
  %cf = load i64, ptr %p_cf, align 8
  %ncf = add i64 %cf, 1
  store i64 %ncf, ptr %p_cf, align 8
  %p_dl = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 12
  %dl = load i32, ptr %p_dl, align 4
  %at0 = icmp eq i32 %dl, 0
  br i1 %at0, label %ret_unsat, label %do_analyze

do_analyze:
  %bt_dl_p = alloca i32, align 4
  %llen = call i32 @cdcl_analyze(ptr %s, i32 %confl, ptr %bt_dl_p)
  %bt_dl = load i32, ptr %bt_dl_p, align 4
  call void @cdcl_backtrack(ptr %s, i32 %bt_dl)
  ; Decay VSIDS (multiply act_inc by 1.05 ~ +5%)
  %p_inc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 23
  %inc = load i64, ptr %p_inc, align 8
  %inc_d = lshr i64 %inc, 4
  %inc_d1 = add i64 %inc_d, 1
  %ninc = add i64 %inc, %inc_d1
  store i64 %ninc, ptr %p_inc, align 8

  %p_lb = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 24
  %lb = load ptr, ptr %p_lb, align 8
  %uip = load i32, ptr %lb, align 4
  %is_u1 = icmp eq i32 %llen, 1
  br i1 %is_u1, label %enq_unit, label %add_learnt

enq_unit:
  %ok_u = call i32 @cdcl_enqueue(ptr %s, i32 %uip, i32 -1)
  br label %loop

add_learnt:
  %p_cll = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 14
  %cl_off = load i32, ptr %p_cll, align 4
  %ok_a = call i32 @cdcl_add_clause(ptr %s, ptr %lb, i32 %llen)
  %ok_ab = icmp ne i32 %ok_a, 0
  br i1 %ok_ab, label %enq_learnt, label %ret_unsat

enq_learnt:
  %ok_e = call i32 @cdcl_enqueue(ptr %s, i32 %uip, i32 %cl_off)
  br label %loop

decide:
  %bv = call i32 @cdcl_pick_branch_var(ptr %s)
  %all_set = icmp eq i32 %bv, 0
  br i1 %all_set, label %ret_sat, label %push_dec

push_dec:
  %p_dl2 = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 12
  %dl2 = load i32, ptr %p_dl2, align 4
  %p_tl2 = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 9
  %tl2 = load i32, ptr %p_tl2, align 4
  %p_tlim = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 11
  %tlim = load ptr, ptr %p_tlim, align 8
  %dl64 = sext i32 %dl2 to i64
  %tlp = getelementptr inbounds i32, ptr %tlim, i64 %dl64
  store i32 %tl2, ptr %tlp, align 4
  %ndl = add i32 %dl2, 1
  store i32 %ndl, ptr %p_dl2, align 4
  ; Branch positive first (lit = 2*bv)
  %dlit = shl i32 %bv, 1
  %ok_d = call i32 @cdcl_enqueue(ptr %s, i32 %dlit, i32 -1)
  br label %loop

ret_sat:
  ret i32 1
ret_unsat:
  ret i32 0
}

define internal i32 @cdcl_model_val(ptr %s, i32 %v) {
entry:
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  %vals = load ptr, ptr %p_vals, align 8
  %v64 = zext i32 %v to i64
  %vp = getelementptr inbounds i8, ptr %vals, i64 %v64
  %raw = load i8, ptr %vp, align 1
  %is_t = icmp eq i8 %raw, 1
  %r = zext i1 %is_t to i32
  ret i32 %r
}

; --- Tseitin CNF Helpers ---
define internal void @cdcl_add_unit(ptr %s, i32 %a) {
entry:
  %arr = alloca [1 x i32], align 4
  store i32 %a, ptr %arr, align 4
  %r = call i32 @cdcl_add_clause(ptr %s, ptr %arr, i32 1)
  ret void
}

define internal void @cdcl_add_bin(ptr %s, i32 %a, i32 %b) {
entry:
  %arr = alloca [2 x i32], align 4
  store i32 %a, ptr %arr, align 4
  %p1 = getelementptr inbounds [2 x i32], ptr %arr, i64 0, i64 1
  store i32 %b, ptr %p1, align 4
  %r = call i32 @cdcl_add_clause(ptr %s, ptr %arr, i32 2)
  ret void
}

define internal void @cdcl_add_tri(ptr %s, i32 %a, i32 %b, i32 %c) {
entry:
  %arr = alloca [3 x i32], align 4
  store i32 %a, ptr %arr, align 4
  %p1 = getelementptr inbounds [3 x i32], ptr %arr, i64 0, i64 1
  store i32 %b, ptr %p1, align 4
  %p2 = getelementptr inbounds [3 x i32], ptr %arr, i64 0, i64 2
  store i32 %c, ptr %p2, align 4
  %r = call i32 @cdcl_add_clause(ptr %s, ptr %arr, i32 3)
  ret void
}

; z <=> (a /\ b)
define internal i32 @cdcl_mk_and(ptr %s, i32 %a, i32 %b) {
entry:
  %a_f = icmp eq i32 %a, 3
  %b_f = icmp eq i32 %b, 3
  %any_f = or i1 %a_f, %b_f
  br i1 %any_f, label %ret_f, label %chk_t
chk_t:
  %a_t = icmp eq i32 %a, 2
  br i1 %a_t, label %ret_b, label %chk_bt
chk_bt:
  %b_t = icmp eq i32 %b, 2
  br i1 %b_t, label %ret_a, label %chk_eq
chk_eq:
  %same = icmp eq i32 %a, %b
  br i1 %same, label %ret_a, label %mk
mk:
  %v = call i32 @cdcl_new_var(ptr %s)
  %z = shl i32 %v, 1
  %nz = xor i32 %z, 1
  %na = xor i32 %a, 1
  %nb = xor i32 %b, 1
  call void @cdcl_add_bin(ptr %s, i32 %nz, i32 %a)
  call void @cdcl_add_bin(ptr %s, i32 %nz, i32 %b)
  call void @cdcl_add_tri(ptr %s, i32 %z, i32 %na, i32 %nb)
  ret i32 %z
ret_f:
  ret i32 3
ret_a:
  ret i32 %a
ret_b:
  ret i32 %b
}

; z <=> (a \/ b)
define internal i32 @cdcl_mk_or(ptr %s, i32 %a, i32 %b) {
entry:
  %a_t = icmp eq i32 %a, 2
  %b_t = icmp eq i32 %b, 2
  %any_t = or i1 %a_t, %b_t
  br i1 %any_t, label %ret_t, label %chk_f
chk_f:
  %a_f = icmp eq i32 %a, 3
  br i1 %a_f, label %ret_b, label %chk_bf
chk_bf:
  %b_f = icmp eq i32 %b, 3
  br i1 %b_f, label %ret_a, label %chk_eq
chk_eq:
  %same = icmp eq i32 %a, %b
  br i1 %same, label %ret_a, label %mk
mk:
  %v = call i32 @cdcl_new_var(ptr %s)
  %z = shl i32 %v, 1
  %nz = xor i32 %z, 1
  %na = xor i32 %a, 1
  %nb = xor i32 %b, 1
  call void @cdcl_add_bin(ptr %s, i32 %z, i32 %na)
  call void @cdcl_add_bin(ptr %s, i32 %z, i32 %nb)
  call void @cdcl_add_tri(ptr %s, i32 %nz, i32 %a, i32 %b)
  ret i32 %z
ret_t:
  ret i32 2
ret_a:
  ret i32 %a
ret_b:
  ret i32 %b
}

; z <=> (a <=> b)
define internal i32 @cdcl_mk_iff(ptr %s, i32 %a, i32 %b) {
entry:
  %same = icmp eq i32 %a, %b
  br i1 %same, label %ret_t, label %mk
mk:
  %na = xor i32 %a, 1
  %nb = xor i32 %b, 1
  %ab = call i32 @cdcl_mk_and(ptr %s, i32 %a, i32 %b)
  %nanb = call i32 @cdcl_mk_and(ptr %s, i32 %na, i32 %nb)
  %res = call i32 @cdcl_mk_or(ptr %s, i32 %ab, i32 %nanb)
  ret i32 %res
ret_t:
  ret i32 2
}

; Assert Exactly-One over variables [base_var .. base_var + k - 1]
define internal void @cdcl_assert_exactly_one(ptr %s, i32 %base_var, i32 %k) {
entry:
  %emp = icmp sle i32 %k, 0
  br i1 %emp, label %done, label %alo
alo:
  %k64 = sext i32 %k to i64
  %bytes = shl i64 %k64, 2
  %p_a = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 0
  %arena = load ptr, ptr %p_a, align 8
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  br label %alo_loop
alo_loop:
  %i = phi i32 [ 0, %alo ], [ %ni, %alo_step ]
  %adone = icmp sge i32 %i, %k
  br i1 %adone, label %alo_emit, label %alo_step
alo_step:
  %v = add i32 %base_var, %i
  %lit = shl i32 %v, 1
  %i64 = sext i32 %i to i64
  %dp = getelementptr inbounds i32, ptr %buf, i64 %i64
  store i32 %lit, ptr %dp, align 4
  %ni = add i32 %i, 1
  br label %alo_loop
alo_emit:
  %ok = call i32 @cdcl_add_clause(ptr %s, ptr %buf, i32 %k)
  ; Pairwise AMO: (~v_i \/ ~v_j) for 0 <= i < j < k
  br label %amo_i
amo_i:
  %ai = phi i32 [ 0, %alo_emit ], [ %nai, %amo_i_next ]
  %aidone = icmp sge i32 %ai, %k
  br i1 %aidone, label %done, label %amo_j_init
amo_j_init:
  %aj0 = add i32 %ai, 1
  %vi = add i32 %base_var, %ai
  %li0 = shl i32 %vi, 1
  %nli = or i32 %li0, 1
  br label %amo_j
amo_j:
  %aj = phi i32 [ %aj0, %amo_j_init ], [ %naj, %amo_j_body ]
  %ajdone = icmp sge i32 %aj, %k
  br i1 %ajdone, label %amo_i_next, label %amo_j_body
amo_j_body:
  %vj = add i32 %base_var, %aj
  %lj0 = shl i32 %vj, 1
  %nlj = or i32 %lj0, 1
  call void @cdcl_add_bin(ptr %s, i32 %nli, i32 %nlj)
  %naj = add i32 %aj, 1
  br label %amo_j
amo_i_next:
  %nai = add i32 %ai, 1
  br label %amo_i
done:
  ret void
}

; Assert AllDifferent across L slots (stride = K) for value index d in [0..K-1]
; Each value d appears at least once and at most once across slots 0..L-1 (when L == K)
define internal void @cdcl_assert_alldiff(ptr %s, i32 %first_oh, i32 %L, i32 %K) {
entry:
  %p_a = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 0
  %arena = load ptr, ptr %p_a, align 8
  %L64 = sext i32 %L to i64
  %L4 = shl i64 %L64, 2
  %buf = call ptr @arena_alloc(ptr %arena, i64 %L4)
  %is_bij = icmp eq i32 %L, %K
  br label %d_loop
d_loop:
  %d = phi i32 [ 0, %entry ], [ %nd, %d_next ]
  %ddone = icmp sge i32 %d, %K
  br i1 %ddone, label %done, label %d_body
d_body:
  br i1 %is_bij, label %col_alo_init, label %col_amo_i
col_alo_init:
  br label %col_alo
col_alo:
  %si = phi i32 [ 0, %col_alo_init ], [ %nsi, %col_alo_step ]
  %sd = icmp sge i32 %si, %L
  br i1 %sd, label %col_alo_emit, label %col_alo_step
col_alo_step:
  %mul = mul i32 %si, %K
  %v0 = add i32 %first_oh, %mul
  %v = add i32 %v0, %d
  %lit = shl i32 %v, 1
  %si64 = sext i32 %si to i64
  %bp = getelementptr inbounds i32, ptr %buf, i64 %si64
  store i32 %lit, ptr %bp, align 4
  %nsi = add i32 %si, 1
  br label %col_alo
col_alo_emit:
  %ok = call i32 @cdcl_add_clause(ptr %s, ptr %buf, i32 %L)
  br label %col_amo_i
col_amo_i:
  %i = phi i32 [ 0, %d_body ], [ 0, %col_alo_emit ], [ %ni, %col_amo_i_next ]
  %idone = icmp sge i32 %i, %L
  br i1 %idone, label %d_next, label %col_amo_j_init
col_amo_j_init:
  %j0 = add i32 %i, 1
  %mi = mul i32 %i, %K
  %vi0 = add i32 %first_oh, %mi
  %vi = add i32 %vi0, %d
  %li0 = shl i32 %vi, 1
  %nli = or i32 %li0, 1
  br label %col_amo_j
col_amo_j:
  %j = phi i32 [ %j0, %col_amo_j_init ], [ %nj, %col_amo_j_body ]
  %jdone = icmp sge i32 %j, %L
  br i1 %jdone, label %col_amo_i_next, label %col_amo_j_body
col_amo_j_body:
  %mj = mul i32 %j, %K
  %vj0 = add i32 %first_oh, %mj
  %vj = add i32 %vj0, %d
  %lj0 = shl i32 %vj, 1
  %nlj = or i32 %lj0, 1
  call void @cdcl_add_bin(ptr %s, i32 %nli, i32 %nlj)
  %nj = add i32 %j, 1
  br label %col_amo_j
col_amo_i_next:
  %ni = add i32 %i, 1
  br label %col_amo_i
d_next:
  %nd = add i32 %d, 1
  br label %d_loop
done:
  ret void
}

; =============================================================================
; PART 2: Finite-Domain SMT Theory Encoder & TLA+ / Apalache BMC
; =============================================================================

; Find index of %Val* in %Val*[] array, or -1 if absent
define internal i32 @smt_find_val(ptr %arr, i32 %len, ptr %v) {
entry:
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i32 %i, %len
  br i1 %done, label %not_found, label %body
body:
  %i64 = sext i32 %i to i64
  %ep = getelementptr inbounds ptr, ptr %arr, i64 %i64
  %el = load ptr, ptr %ep, align 8
  %cmp = call i32 @val_cmp(ptr %el, ptr %v)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %found, label %next
found:
  ret i32 %i
next:
  %ni = add i32 %i, 1
  br label %loop
not_found:
  ret i32 -1
}

; Append unique %Val* to domain array (capacity cap)
define internal i32 @smt_dom_add(ptr %arr, i32 %len, i32 %cap, ptr %v) {
entry:
  %idx = call i32 @smt_find_val(ptr %arr, i32 %len, ptr %v)
  %has = icmp sge i32 %idx, 0
  br i1 %has, label %ret_old, label %chk_cap
chk_cap:
  %ok = icmp slt i32 %len, %cap
  br i1 %ok, label %add, label %ret_old
add:
  %l64 = sext i32 %len to i64
  %dp = getelementptr inbounds ptr, ptr %arr, i64 %l64
  store ptr %v, ptr %dp, align 8
  %nl = add i32 %len, 1
  ret i32 %nl
ret_old:
  ret i32 %len
}

; Walk an Init conjunct to infer domain of variable v_idx
; Handles: v = expr, v \in S, v \in {p \in Base : Filter(p)}, v \in [D -> C]
define internal void @smt_infer_init_conj(ptr %ctx, ptr %node) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %done, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %done [
    i32 12, label %do_list
    i32 11, label %do_bin
    i32 4,  label %do_ident_op
  ]

do_ident_op:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %p_mod = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %rec_op, label %done
rec_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  call void @smt_infer_init_conj(ptr %ctx, ptr %ob)
  ret void

do_list:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  br label %lloop
lloop:
  %i = phi i64 [ 0, %do_list ], [ %ni, %lstep ]
  %ld = icmp sge i64 %i, %cnt
  br i1 %ld, label %done, label %lstep
lstep:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %i
  %sub = load ptr, ptr %sp, align 8
  call void @smt_infer_init_conj(ptr %ctx, ptr %sub)
  %ni = add i64 %i, 1
  br label %lloop

do_bin:
  %p_op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_op, align 4
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %is_and = icmp eq i32 %bop, 1
  br i1 %is_and, label %bin_and, label %chk_eq_in
bin_and:
  call void @smt_infer_init_conj(ptr %ctx, ptr %c0)
  call void @smt_infer_init_conj(ptr %ctx, ptr %c1)
  ret void
chk_eq_in:
  %is_eq = icmp eq i32 %bop, 5
  %is_in = icmp eq i32 %bop, 18
  %ok_op = or i1 %is_eq, %is_in
  br i1 %ok_op, label %chk_lhs, label %done
chk_lhs:
  %c0_k = load i32, ptr %c0, align 4
  %c0_id = icmp eq i32 %c0_k, 4
  br i1 %c0_id, label %find_v, label %done
find_v:
  %p_vs = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %vs = load i32, ptr %p_vs, align 4
  %p_mod2 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %mod2 = load ptr, ptr %p_mod2, align 8
  %vidx = call i32 @module_find_var(ptr %mod2, i32 %vs)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %infer_rhs, label %done

infer_rhs:
  %p_vars = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vars = load ptr, ptr %p_vars, align 8
  %vi64 = sext i32 %vidx to i64
  %vinfo = getelementptr inbounds %SmtVarInfo, ptr %vars, i64 %vi64
  %p_ar = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %arena = load ptr, ptr %p_ar, align 8
  %p_ev = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  %ev = load ptr, ptr %p_ev, align 8
  br i1 %is_eq, label %rhs_eq, label %rhs_in

rhs_eq:
  ; v = expr -> evaluate expr; if scalar int/bool/str add to dom, if func/seq set schema
  %val = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %c1)
  %vn = icmp eq ptr %val, null
  br i1 %vn, label %done, label %rhs_eq_ok
rhs_eq_ok:
  %vtag = load i32, ptr %val, align 4
  %is_fn6 = icmp eq i32 %vtag, 6
  %is_fn7 = icmp eq i32 %vtag, 7
  %is_fn = or i1 %is_fn6, %is_fn7
  br i1 %is_fn, label %rhs_eq_fn, label %rhs_eq_sc
rhs_eq_fn:
  %p_fl = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %flen = load i64, ptr %p_fl, align 8
  %p_fd = getelementptr inbounds %Val, ptr %val, i32 0, i32 5
  %fdat = load ptr, ptr %p_fd, align 8
  %fl32 = trunc i64 %flen to i32
  %p_vk = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 1
  store i32 2, ptr %p_vk, align 4
  %p_valen = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 2
  store i32 %fl32, ptr %p_valen, align 4
  %kb = shl i64 %flen, 3
  %karr = call ptr @arena_alloc(ptr %arena, i64 %kb)
  %p_vkeys = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 7
  store ptr %karr, ptr %p_vkeys, align 8
  %p_vdv = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %darr = load ptr, ptr %p_vdv, align 8
  %p_vdl = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  br label %eqfn_loop
eqfn_loop:
  %fi = phi i64 [ 0, %rhs_eq_fn ], [ %nfi, %eqfn_step ]
  %fdone = icmp sge i64 %fi, %flen
  br i1 %fdone, label %done, label %eqfn_step
eqfn_step:
  %kvp = getelementptr inbounds %KVEntry, ptr %fdat, i64 %fi
  %fk = load ptr, ptr %kvp, align 8
  %fvp = getelementptr inbounds %KVEntry, ptr %kvp, i32 0, i32 1
  %fv = load ptr, ptr %fvp, align 8
  %kp = getelementptr inbounds ptr, ptr %karr, i64 %fi
  store ptr %fk, ptr %kp, align 8
  %dl0 = load i32, ptr %p_vdl, align 4
  %dl1 = call i32 @smt_dom_add(ptr %darr, i32 %dl0, i32 256, ptr %fv)
  store i32 %dl1, ptr %p_vdl, align 4
  %nfi = add i64 %fi, 1
  br label %eqfn_loop

rhs_eq_sc:
  %p_vdv_s = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %darr_s = load ptr, ptr %p_vdv_s, align 8
  %p_vdl_s = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  %dl_s0 = load i32, ptr %p_vdl_s, align 4
  %dl_s1 = call i32 @smt_dom_add(ptr %darr_s, i32 %dl_s0, i32 256, ptr %val)
  store i32 %dl_s1, ptr %p_vdl_s, align 4
  ret void

rhs_in:
  ; Check if c1 is AST_SET_FILTER (24): { p \in Base : Filter(p) }
  %c1_k = load i32, ptr %c1, align 4
  %is_sf = icmp eq i32 %c1_k, 24
  br i1 %is_sf, label %in_filter, label %in_chk_fset

in_filter:
  %p_sfb = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 5
  %sfb = load ptr, ptr %p_sfb, align 8
  %p_sfp = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 6
  %sfp = load ptr, ptr %p_sfp, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %p_vif = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 8
  store ptr %sfp, ptr %p_vif, align 8
  %p_vifs = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 9
  store i32 %fsym, ptr %p_vifs, align 4
  %p_base = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 5
  %base_ast = load ptr, ptr %p_base, align 8
  br label %in_eval_set

in_chk_fset:
  ; Check if c1 is AST_FUNC_SET (35): [D -> C]
  %is_fs = icmp eq i32 %c1_k, 35
  br i1 %is_fs, label %in_func_set, label %in_eval_set

in_func_set:
  %p_fsd = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 5
  %fsd = load ptr, ptr %p_fsd, align 8
  %p_fsc = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 6
  %fsc = load ptr, ptr %p_fsc, align 8
  %dv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %fsd)
  %cv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %fsc)
  %d_nn = icmp ne ptr %dv, null
  %c_nn = icmp ne ptr %cv, null
  %ok_fs = and i1 %d_nn, %c_nn
  br i1 %ok_fs, label %fs_fill, label %done
fs_fill:
  %dlp = alloca i64, align 8
  %d_arr = call ptr @val_set_to_array(ptr %arena, ptr %dv, ptr %dlp)
  %d_len = load i64, ptr %dlp, align 8
  %clp = alloca i64, align 8
  %c_arr = call ptr @val_set_to_array(ptr %arena, ptr %cv, ptr %clp)
  %c_len = load i64, ptr %clp, align 8
  %d32 = trunc i64 %d_len to i32
  %p_vk2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 1
  store i32 2, ptr %p_vk2, align 4
  %p_val2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 2
  store i32 %d32, ptr %p_val2, align 4
  %p_vks2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 7
  store ptr %d_arr, ptr %p_vks2, align 8
  %p_vdv2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %dst_d = load ptr, ptr %p_vdv2, align 8
  %p_vdl2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  br label %fs_cloop
fs_cloop:
  %ci = phi i64 [ 0, %fs_fill ], [ %nci, %fs_cstep ]
  %cd = icmp sge i64 %ci, %c_len
  br i1 %cd, label %done, label %fs_cstep
fs_cstep:
  %cp = getelementptr inbounds ptr, ptr %c_arr, i64 %ci
  %cel = load ptr, ptr %cp, align 8
  %dl_c0 = load i32, ptr %p_vdl2, align 4
  %dl_c1 = call i32 @smt_dom_add(ptr %dst_d, i32 %dl_c0, i32 256, ptr %cel)
  store i32 %dl_c1, ptr %p_vdl2, align 4
  %nci = add i64 %ci, 1
  br label %fs_cloop

in_eval_set:
  %set_ast = phi ptr [ %base_ast, %in_filter ], [ %c1, %in_chk_fset ]
  %sv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %set_ast)
  %sv_n = icmp eq ptr %sv, null
  br i1 %sv_n, label %done, label %in_mat
in_mat:
  %slp = alloca i64, align 8
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %sv, ptr %slp)
  %slen = load i64, ptr %slp, align 8
  %s_emp = icmp sle i64 %slen, 0
  br i1 %s_emp, label %done, label %in_chk_seq
in_chk_seq:
  ; Check if elements of set are fixed-length VAL_SEQ (tag=5) (e.g. Einstein Permutation(S)!)
  %el0 = load ptr, ptr %sarr, align 8
  %t0 = load i32, ptr %el0, align 4
  %is_seq = icmp eq i32 %t0, 5
  br i1 %is_seq, label %in_seq_set, label %in_scalar_set

in_seq_set:
  %p_l0 = getelementptr inbounds %Val, ptr %el0, i32 0, i32 3
  %seq_len = load i64, ptr %p_l0, align 8
  %sl32 = trunc i64 %seq_len to i32
  %p_vk3 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 1
  store i32 1, ptr %p_vk3, align 4
  %p_val3 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 2
  store i32 %sl32, ptr %p_val3, align 4
  %p_vdv3 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %darr3 = load ptr, ptr %p_vdv3, align 8
  %p_vdl3 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  ; Collect element alphabet from el0 (and check if slen == L! -> permutation!)
  %p_ed0 = getelementptr inbounds %Val, ptr %el0, i32 0, i32 5
  %ed0 = load ptr, ptr %p_ed0, align 8
  br label %seq_alpha_loop
seq_alpha_loop:
  %ai = phi i64 [ 0, %in_seq_set ], [ %nai, %seq_alpha_step ]
  %ad = icmp sge i64 %ai, %seq_len
  br i1 %ad, label %seq_chk_perm, label %seq_alpha_step
seq_alpha_step:
  %aep = getelementptr inbounds ptr, ptr %ed0, i64 %ai
  %ael = load ptr, ptr %aep, align 8
  %dl3_0 = load i32, ptr %p_vdl3, align 4
  %dl3_1 = call i32 @smt_dom_add(ptr %darr3, i32 %dl3_0, i32 256, ptr %ael)
  store i32 %dl3_1, ptr %p_vdl3, align 4
  %nai = add i64 %ai, 1
  br label %seq_alpha_loop

seq_chk_perm:
  ; Check if distinct element count == seq_len and slen == seq_len! (e.g. 5! = 120)
  %n_alpha = load i32, ptr %p_vdl3, align 4
  %eq_len = icmp eq i32 %n_alpha, %sl32
  br i1 %eq_len, label %compute_fact, label %done
compute_fact:
  br label %fact_loop
fact_loop:
  %fi2 = phi i64 [ 1, %compute_fact ], [ %nfi2, %fact_step ]
  %facc = phi i64 [ 1, %compute_fact ], [ %nfacc, %fact_step ]
  %fd2 = icmp sgt i64 %fi2, %seq_len
  br i1 %fd2, label %fact_chk, label %fact_step
fact_step:
  %nfacc = mul i64 %facc, %fi2
  %nfi2 = add i64 %fi2, 1
  br label %fact_loop
fact_chk:
  %is_perm = icmp eq i64 %facc, %slen
  %p_vp = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 4
  %ip32 = zext i1 %is_perm to i32
  store i32 %ip32, ptr %p_vp, align 4
  ret void

in_scalar_set:
  %p_vdv4 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %darr4 = load ptr, ptr %p_vdv4, align 8
  %p_vdl4 = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  br label %sc_loop
sc_loop:
  %si = phi i64 [ 0, %in_scalar_set ], [ %nsi, %sc_step ]
  %sd = icmp sge i64 %si, %slen
  br i1 %sd, label %done, label %sc_step
sc_step:
  %sep = getelementptr inbounds ptr, ptr %sarr, i64 %si
  %sel = load ptr, ptr %sep, align 8
  %dl4_0 = load i32, ptr %p_vdl4, align 4
  %dl4_1 = call i32 @smt_dom_add(ptr %darr4, i32 %dl4_0, i32 256, ptr %sel)
  store i32 %dl4_1, ptr %p_vdl4, align 4
  %nsi = add i64 %si, 1
  br label %sc_loop

done:
  ret void
}

; Walk Next/Inv AST to expand scalar integer domains from literals/assignments (e.g. DieHard big=5, small=3)
define internal void @smt_collect_next_vals(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 20
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %done, label %sw
sw:
  %nd = add i32 %depth, 1
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %walk_ch [
    i32 4,  label %chk_op
    i32 11, label %chk_bin
  ]
chk_op:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has = icmp ne ptr %op, null
  br i1 %has, label %rec_op, label %done
rec_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  call void @smt_collect_next_vals(ptr %ctx, ptr %ob, i32 %nd)
  ret void
chk_bin:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  %bc_nn1 = icmp ne ptr %bc0, null
  %bc_nn2 = icmp ne ptr %bc1, null
  %bc_nn = and i1 %bc_nn1, %bc_nn2
  br i1 %bc_nn, label %chk_bop_kind, label %walk_ch

chk_bop_kind:
  %is_in18 = icmp eq i32 %bop, 18
  br i1 %is_in18, label %chk_in_lhs, label %chk_cmp_op

chk_in_lhs:
  %k0_in = load i32, ptr %bc0, align 4
  %is_v0_in = icmp eq i32 %k0_in, 4
  %is_p0_in = icmp eq i32 %k0_in, 5
  %ok_k0_in = or i1 %is_v0_in, %is_p0_in
  br i1 %ok_k0_in, label %in_lookup_v, label %walk_ch

in_lookup_v:
  %p_is_in = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 1
  %sym_in = load i32, ptr %p_is_in, align 4
  %p_m_in = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %m_in = load ptr, ptr %p_m_in, align 8
  %vi_in = call i32 @module_find_var(ptr %m_in, i32 %sym_in)
  %okv_in = icmp sge i32 %vi_in, 0
  br i1 %okv_in, label %in_eval_set, label %walk_ch

in_eval_set:
  %p_ar_in = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %ar_in = load ptr, ptr %p_ar_in, align 8
  %p_ev_in = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  %ev_in = load ptr, ptr %p_ev_in, align 8
  %sv_in = call ptr @eval_expr(ptr %ar_in, ptr %ev_in, ptr %bc1)
  %svn_in = icmp eq ptr %sv_in, null
  br i1 %svn_in, label %walk_ch, label %in_to_arr

in_to_arr:
  %p_vs_in = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vs_in = load ptr, ptr %p_vs_in, align 8
  %vi64_in = sext i32 %vi_in to i64
  %vinfo_in = getelementptr inbounds %SmtVarInfo, ptr %vs_in, i64 %vi64_in
  %p_vk_in = getelementptr inbounds %SmtVarInfo, ptr %vinfo_in, i32 0, i32 1
  %vk_in = load i32, ptr %p_vk_in, align 4
  %is_sc_in = icmp eq i32 %vk_in, 0
  br i1 %is_sc_in, label %in_arr_go, label %walk_ch

in_arr_go:
  %sl_in_p = alloca i64, align 8
  store i64 0, ptr %sl_in_p, align 8
  %sarr_in = call ptr @val_set_to_array(ptr %ar_in, ptr %sv_in, ptr %sl_in_p)
  %slen_in = load i64, ptr %sl_in_p, align 8
  %sarr_ok1 = icmp ne ptr %sarr_in, null
  %sarr_ok2 = icmp sgt i64 %slen_in, 0
  %sarr_ok3 = icmp sle i64 %slen_in, 256
  %sarr_ok12 = and i1 %sarr_ok1, %sarr_ok2
  %sarr_ok = and i1 %sarr_ok12, %sarr_ok3
  br i1 %sarr_ok, label %in_add_loop, label %walk_ch

in_add_loop:
  %in_i = phi i64 [ 0, %in_arr_go ], [ %in_ni, %in_add_step ]
  %in_d = icmp sge i64 %in_i, %slen_in
  br i1 %in_d, label %walk_ch, label %in_add_step

in_add_step:
  %in_ep = getelementptr inbounds ptr, ptr %sarr_in, i64 %in_i
  %in_el = load ptr, ptr %in_ep, align 8
  %p_dv_in = getelementptr inbounds %SmtVarInfo, ptr %vinfo_in, i32 0, i32 6
  %darr_in = load ptr, ptr %p_dv_in, align 8
  %p_dl_in = getelementptr inbounds %SmtVarInfo, ptr %vinfo_in, i32 0, i32 3
  %dl0_in = load i32, ptr %p_dl_in, align 4
  %dl1_in = call i32 @smt_dom_add(ptr %darr_in, i32 %dl0_in, i32 256, ptr %in_el)
  store i32 %dl1_in, ptr %p_dl_in, align 4
  %in_ni = add i64 %in_i, 1
  br label %in_add_loop

chk_cmp_op:
  %is_cmp_c = icmp sge i32 %bop, 5
  %is_cmp_c2 = icmp sle i32 %bop, 10
  %is_cmp = and i1 %is_cmp_c, %is_cmp_c2
  br i1 %is_cmp, label %chk_lr, label %walk_ch

chk_lr:
  %k0 = load i32, ptr %bc0, align 4
  %k1 = load i32, ptr %bc1, align 4
  %k0_vp = icmp eq i32 %k0, 4
  %k0_pr = icmp eq i32 %k0, 5
  %k0_isv = or i1 %k0_vp, %k0_pr
  %k1_vp = icmp eq i32 %k1, 4
  %k1_pr = icmp eq i32 %k1, 5
  %k1_isv = or i1 %k1_vp, %k1_pr
  %k1_lit = icmp eq i32 %k1, 1
  %k1_str = icmp eq i32 %k1, 3
  %k1_bool = icmp eq i32 %k1, 2
  %k1_l0 = or i1 %k1_lit, %k1_str
  %k1_isl = or i1 %k1_l0, %k1_bool
  %k0_lit = icmp eq i32 %k0, 1
  %k0_str = icmp eq i32 %k0, 3
  %k0_bool = icmp eq i32 %k0, 2
  %k0_l0 = or i1 %k0_lit, %k0_str
  %k0_isl = or i1 %k0_l0, %k0_bool
  %lr_ok = and i1 %k0_isv, %k1_isl
  %rl_ok = and i1 %k1_isv, %k0_isl
  br i1 %lr_ok, label %pick_lr, label %chk_rl

chk_rl:
  br i1 %rl_ok, label %pick_rl, label %walk_ch

pick_lr:
  br label %prime_rhs

pick_rl:
  br label %prime_rhs

prime_rhs:
  %var_n = phi ptr [ %bc0, %pick_lr ], [ %bc1, %pick_rl ]
  %lit_n = phi ptr [ %bc1, %pick_lr ], [ %bc0, %pick_rl ]
  %lit_is_int = phi i1 [ %k1_lit, %pick_lr ], [ %k0_lit, %pick_rl ]
  %p_ps = getelementptr inbounds %AstNode, ptr %var_n, i32 0, i32 1
  %psym = load i32, ptr %p_ps, align 4
  %p_m2 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %m2 = load ptr, ptr %p_m2, align 8
  %vi = call i32 @module_find_var(ptr %m2, i32 %psym)
  %okv = icmp sge i32 %vi, 0
  br i1 %okv, label %add_lit_dom, label %walk_ch
add_lit_dom:
  %p_ar = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %ar = load ptr, ptr %p_ar, align 8
  %p_ev = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  %ev = load ptr, ptr %p_ev, align 8
  %lv = call ptr @eval_expr(ptr %ar, ptr %ev, ptr %lit_n)
  %lvn = icmp eq ptr %lv, null
  br i1 %lvn, label %walk_ch, label %do_add_lit
do_add_lit:
  %p_vs = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vs = load ptr, ptr %p_vs, align 8
  %vi64 = sext i32 %vi to i64
  %vinfo = getelementptr inbounds %SmtVarInfo, ptr %vs, i64 %vi64
  %p_vk = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 1
  %vk = load i32, ptr %p_vk, align 4
  %is_sc = icmp eq i32 %vk, 0
  br i1 %is_sc, label %add_sc_lit, label %walk_ch
add_sc_lit:
  %p_dv = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %darr = load ptr, ptr %p_dv, align 8
  %p_dl = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  %dl0 = load i32, ptr %p_dl, align 4
  ; If int in -64..64, fill range 0..val (or val..0) plus neighbors val-1, val+1
  br i1 %lit_is_int, label %fill_range, label %add_one
fill_range:
  %p_iv = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %iv = load i64, ptr %p_iv, align 8
  %iv_ge_n64 = icmp sge i64 %iv, -64
  %iv_le_64 = icmp sle i64 %iv, 64
  %in_rng = and i1 %iv_ge_n64, %iv_le_64
  br i1 %in_rng, label %fr_prep, label %add_one
fr_prep:
  %iv_is_neg = icmp slt i64 %iv, 0
  %lo_r0 = select i1 %iv_is_neg, i64 %iv, i64 0
  %hi_r0 = select i1 %iv_is_neg, i64 0, i64 %iv
  %iv_m1 = sub i64 %iv, 1
  %iv_p1 = add i64 %iv, 1
  %lo_r = select i1 %iv_is_neg, i64 %iv_m1, i64 %lo_r0
  %hi_r = select i1 %iv_is_neg, i64 %hi_r0, i64 %iv_p1
  br label %fr_loop
fr_loop:
  %fi = phi i64 [ %lo_r, %fr_prep ], [ %nfi, %fr_step ]
  %fd = icmp sgt i64 %fi, %hi_r
  br i1 %fd, label %walk_ch, label %fr_step
fr_step:
  %fiv = call ptr @val_make_int(ptr %ar, i64 %fi)
  %fdl0 = load i32, ptr %p_dl, align 4
  %fdl1 = call i32 @smt_dom_add(ptr %darr, i32 %fdl0, i32 256, ptr %fiv)
  store i32 %fdl1, ptr %p_dl, align 4
  %nfi = add i64 %fi, 1
  br label %fr_loop
add_one:
  %dl1 = call i32 @smt_dom_add(ptr %darr, i32 %dl0, i32 256, ptr %lv)
  store i32 %dl1, ptr %p_dl, align 4
  br label %walk_ch

walk_ch:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  call void @smt_collect_next_vals(ptr %ctx, ptr %c0, i32 %nd)
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  call void @smt_collect_next_vals(ptr %ctx, ptr %c1, i32 %nd)
  %is_if_s = icmp eq i32 %k, 14
  %is_case_s = icmp eq i32 %k, 15
  %has_c2_s = or i1 %is_if_s, %is_case_s
  br i1 %has_c2_s, label %walk_c2, label %walk_it
walk_c2:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  call void @smt_collect_next_vals(ptr %ctx, ptr %c2, i32 %nd)
  br label %walk_it
walk_it:
  %is_b = icmp eq i32 %k, 22
  %is_o = icmp eq i32 %k, 42
  %skip = or i1 %is_b, %is_o
  br i1 %skip, label %done, label %it_init
it_init:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_it = icmp ne ptr %it, null
  br i1 %has_it, label %it_loop, label %done
it_loop:
  %ii = phi i64 [ 0, %it_init ], [ %nii, %it_step ]
  %id = icmp sge i64 %ii, %cnt
  br i1 %id, label %done, label %it_step
it_step:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %ii
  %sub = load ptr, ptr %sp, align 8
  call void @smt_collect_next_vals(ptr %ctx, ptr %sub, i32 %nd)
  %nii = add i64 %ii, 1
  br label %it_loop
done:
  ret void
}

; Lookup local bound sym in SmtCtx (returns index or -1)
define internal i32 @smt_loc_find(ptr %ctx, i32 %sym) {
entry:
  %p_lc = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 15
  %lc = load i32, ptr %p_lc, align 4
  %p_ls = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 12
  %ls = load ptr, ptr %p_ls, align 8
  %i0 = sub i32 %lc, 1
  br label %loop
loop:
  %i = phi i32 [ %i0, %entry ], [ %ni, %next ]
  %done = icmp slt i32 %i, 0
  br i1 %done, label %miss, label %body
body:
  %i64 = sext i32 %i to i64
  %sp = getelementptr inbounds i32, ptr %ls, i64 %i64
  %sv = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %sv, %sym
  br i1 %eq, label %hit, label %next
hit:
  ret i32 %i
next:
  %ni = sub i32 %i, 1
  br label %loop
miss:
  ret i32 -1
}

define internal void @smt_loc_push(ptr %ctx, i32 %sym, ptr %cval, ptr %term) {
entry:
  %p_lc = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 15
  %lc = load i32, ptr %p_lc, align 4
  %ok = icmp slt i32 %lc, 64
  br i1 %ok, label %do_push, label %done
do_push:
  %lc64 = sext i32 %lc to i64
  %p_ls = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 12
  %ls = load ptr, ptr %p_ls, align 8
  %sp = getelementptr inbounds i32, ptr %ls, i64 %lc64
  store i32 %sym, ptr %sp, align 4
  %p_lv = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 13
  %lv = load ptr, ptr %p_lv, align 8
  %vp = getelementptr inbounds ptr, ptr %lv, i64 %lc64
  store ptr %cval, ptr %vp, align 8
  %p_lt = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 14
  %lt = load ptr, ptr %p_lt, align 8
  %tp = getelementptr inbounds ptr, ptr %lt, i64 %lc64
  store ptr %term, ptr %tp, align 8
  %nlc = add i32 %lc, 1
  store i32 %nlc, ptr %p_lc, align 4
  ret void
done:
  ret void
}

define internal void @smt_loc_pop(ptr %ctx) {
entry:
  %p_lc = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 15
  %lc = load i32, ptr %p_lc, align 4
  %ok = icmp sgt i32 %lc, 0
  br i1 %ok, label %dec, label %done
dec:
  %nlc = sub i32 %lc, 1
  store i32 %nlc, ptr %p_lc, align 4
  ret void
done:
  ret void
}

; Get oh_base for (step, var_idx, slot_idx)
define internal i32 @smt_get_oh(ptr %ctx, i32 %step, i32 %vidx, i32 %slot) {
entry:
  %p_vso = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 8
  %vso = load ptr, ptr %p_vso, align 8
  %vi64 = sext i32 %vidx to i64
  %off_p = getelementptr inbounds i32, ptr %vso, i64 %vi64
  %off = load i32, ptr %off_p, align 4
  %p_ts = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 9
  %ts = load i32, ptr %p_ts, align 4
  %st_off = mul i32 %step, %ts
  %idx0 = add i32 %st_off, %off
  %idx = add i32 %idx0, %slot
  %idx64 = sext i32 %idx to i64
  %p_soh = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 7
  %soh = load ptr, ptr %p_soh, align 8
  %ohp = getelementptr inbounds i32, ptr %soh, i64 %idx64
  %oh = load i32, ptr %ohp, align 4
  ret i32 %oh
}

; Encode a TLA+ expression into a %SmtTerm (concrete %Val* or symbolic one-hot)
; Returns 1 on success, 0 on error.
define internal i32 @smt_enc_term(ptr %ctx, ptr %node, i32 %step, ptr %out) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %init_out
init_out:
  call ptr @rt_memset(ptr %out, i8 0, i64 32)
  %p_vi0 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 3
  store i32 -1, ptr %p_vi0, align 4
  %p_ar = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %arena = load ptr, ptr %p_ar, align 8
  %p_ev = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  %ev = load ptr, ptr %p_ev, align 8
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %try_eval [
    i32 1,  label %do_const_eval
    i32 2,  label %do_const_eval
    i32 3,  label %do_const_eval
    i32 4,  label %do_ident
    i32 5,  label %do_prime
    i32 11, label %do_bin_arith
    i32 14, label %do_ite
    i32 36, label %do_func_app
    i32 40, label %do_op_call
  ]

do_const_eval:
  %cv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %node)
  %cvn = icmp eq ptr %cv, null
  br i1 %cvn, label %fail, label %ret_const

do_ident:
  %p_is = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_is, align 4
  ; 1. Check local bound variables first
  %lidx = call i32 @smt_loc_find(ptr %ctx, i32 %isym)
  %has_loc = icmp sge i32 %lidx, 0
  br i1 %has_loc, label %id_loc, label %id_chk_var
id_loc:
  %li64 = sext i32 %lidx to i64
  %p_lt = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 14
  %lt = load ptr, ptr %p_lt, align 8
  %ltp = getelementptr inbounds ptr, ptr %lt, i64 %li64
  %lterm = load ptr, ptr %ltp, align 8
  %has_lt = icmp ne ptr %lterm, null
  br i1 %has_lt, label %id_copy_lt, label %id_loc_val
id_copy_lt:
  call ptr @rt_memcpy(ptr %out, ptr %lterm, i64 32)
  ret i32 1
id_loc_val:
  %p_lv = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 13
  %lv = load ptr, ptr %p_lv, align 8
  %lvp = getelementptr inbounds ptr, ptr %lv, i64 %li64
  %lval = load ptr, ptr %lvp, align 8
  br label %ret_const

id_chk_var:
  %p_mod = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %vidx = call i32 @module_find_var(ptr %mod, i32 %isym)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %id_var, label %id_chk_op

id_var:
  %vstep = add i32 %step, 0
  br label %emit_var_term

do_prime:
  %p_pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0 = load ptr, ptr %p_pc0, align 8
  %pstep = add i32 %step, 1
  %pr_res = call i32 @smt_enc_term(ptr %ctx, ptr %pc0, i32 %pstep, ptr %out)
  ret i32 %pr_res

emit_var_term:
  %tv_idx = add i32 %vidx, 0
  %tv_st  = add i32 %vstep, 0
  %p_vars = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vars = load ptr, ptr %p_vars, align 8
  %tvi64 = sext i32 %tv_idx to i64
  %vinfo = getelementptr inbounds %SmtVarInfo, ptr %vars, i64 %tvi64
  %p_vk = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 1
  %vk = load i32, ptr %p_vk, align 4
  %p_dl = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  %dl = load i32, ptr %p_dl, align 4
  %p_dv = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %dv = load ptr, ptr %p_dv, align 8
  %oh = call i32 @smt_get_oh(ptr %ctx, i32 %tv_st, i32 %tv_idx, i32 0)
  %p_ic = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 0
  store i32 0, ptr %p_ic, align 4
  %p_oh = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 1
  store i32 %oh, ptr %p_oh, align 4
  %p_odl = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 2
  store i32 %dl, ptr %p_odl, align 4
  %p_ovi = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 3
  %is_arr = icmp ne i32 %vk, 0
  %vi_store = select i1 %is_arr, i32 %tv_idx, i32 -1
  store i32 %vi_store, ptr %p_ovi, align 4
  %p_odv = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 5
  store ptr %dv, ptr %p_odv, align 8
  ret i32 1

id_chk_op:
  %op = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %id_op_body, label %try_eval
id_op_body:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %r_op = call i32 @smt_enc_term(ptr %ctx, ptr %ob, i32 %step, ptr %out)
  ret i32 %r_op

; f[idx] indexing on sequence or function state variable (AST_FUNC_APP = 36, items[0] = arg0)
do_func_app:
  %p_fa0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fa0 = load ptr, ptr %p_fa0, align 8
  %p_faits = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %faits = load ptr, ptr %p_faits, align 8
  %fa_nn = icmp ne ptr %faits, null
  br i1 %fa_nn, label %fa_ld1, label %fail
fa_ld1:
  %fa1 = load ptr, ptr %faits, align 8
  %ft = alloca %SmtTerm, align 8
  %ok_f = call i32 @smt_enc_term(ptr %ctx, ptr %fa0, i32 %step, ptr %ft)
  %ok_fb = icmp ne i32 %ok_f, 0
  br i1 %ok_fb, label %fa_idx, label %fail
fa_idx:
  %it = alloca %SmtTerm, align 8
  %ok_i = call i32 @smt_enc_term(ptr %ctx, ptr %fa1, i32 %step, ptr %it)
  %ok_ib = icmp ne i32 %ok_i, 0
  br i1 %ok_ib, label %fa_resolve, label %fail
fa_resolve:
  %p_fvi = getelementptr inbounds %SmtTerm, ptr %ft, i32 0, i32 3
  %fvi = load i32, ptr %p_fvi, align 4
  %is_sv = icmp sge i32 %fvi, 0
  %p_iic = getelementptr inbounds %SmtTerm, ptr %it, i32 0, i32 0
  %iic = load i32, ptr %p_iic, align 4
  %is_ic = icmp ne i32 %iic, 0
  %fast = and i1 %is_sv, %is_ic
  br i1 %fast, label %fa_const_idx, label %fail
fa_const_idx:
  %p_icv = getelementptr inbounds %SmtTerm, ptr %it, i32 0, i32 4
  %icv = load ptr, ptr %p_icv, align 8
  %p_vars2 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vars2 = load ptr, ptr %p_vars2, align 8
  %fvi64 = sext i32 %fvi to i64
  %vinfo2 = getelementptr inbounds %SmtVarInfo, ptr %vars2, i64 %fvi64
  %p_vk2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo2, i32 0, i32 1
  %vk2 = load i32, ptr %p_vk2, align 4
  %p_al2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo2, i32 0, i32 2
  %al2 = load i32, ptr %p_al2, align 4
  %p_dl2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo2, i32 0, i32 3
  %dl2 = load i32, ptr %p_dl2, align 4
  %p_dv2 = getelementptr inbounds %SmtVarInfo, ptr %vinfo2, i32 0, i32 6
  %dv2 = load ptr, ptr %p_dv2, align 8
  %is_sq = icmp eq i32 %vk2, 1
  br i1 %is_sq, label %fa_seq_slot, label %fa_fn_slot
fa_seq_slot:
  %p_iv = getelementptr inbounds %Val, ptr %icv, i32 0, i32 3
  %iv64 = load i64, ptr %p_iv, align 8
  %s0 = sub i64 %iv64, 1
  %s32 = trunc i64 %s0 to i32
  br label %fa_emit_slot
fa_fn_slot:
  %p_ks = getelementptr inbounds %SmtVarInfo, ptr %vinfo2, i32 0, i32 7
  %ks = load ptr, ptr %p_ks, align 8
  %fk_idx = call i32 @smt_find_val(ptr %ks, i32 %al2, ptr %icv)
  br label %fa_emit_slot
fa_emit_slot:
  %slot = phi i32 [ %s32, %fa_seq_slot ], [ %fk_idx, %fa_fn_slot ]
  %s_ge0 = icmp sge i32 %slot, 0
  %s_lt = icmp slt i32 %slot, %al2
  %slot_ok = and i1 %s_ge0, %s_lt
  br i1 %slot_ok, label %fa_ok, label %fail
fa_ok:
  %p_ft_oh = getelementptr inbounds %SmtTerm, ptr %ft, i32 0, i32 1
  %base_oh = load i32, ptr %p_ft_oh, align 4
  %s_off = mul i32 %slot, %dl2
  %slot_oh = add i32 %base_oh, %s_off
  %p_oic = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 0
  store i32 0, ptr %p_oic, align 4
  %p_ooh = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 1
  store i32 %slot_oh, ptr %p_ooh, align 4
  %p_odl2 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 2
  store i32 %dl2, ptr %p_odl2, align 4
  %p_odv2 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 5
  store ptr %dv2, ptr %p_odv2, align 8
  ret i32 1

; Arithmetic +, -, *, \div, % on constants or symbolic one-hot ints
do_bin_arith:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  %t0 = alloca %SmtTerm, align 8
  %t1 = alloca %SmtTerm, align 8
  %ok0 = call i32 @smt_enc_term(ptr %ctx, ptr %bc0, i32 %step, ptr %t0)
  %ok1 = call i32 @smt_enc_term(ptr %ctx, ptr %bc1, i32 %step, ptr %t1)
  %b0 = icmp ne i32 %ok0, 0
  %b1 = icmp ne i32 %ok1, 0
  %ok01 = and i1 %b0, %b1
  br i1 %ok01, label %ba_chk_const, label %fail
ba_chk_const:
  %ic0 = load i32, ptr %t0, align 4
  %ic1 = load i32, ptr %t1, align 4
  %c0_b = icmp ne i32 %ic0, 0
  %c1_b = icmp ne i32 %ic1, 0
  %both_c = and i1 %c0_b, %c1_b
  br i1 %both_c, label %ba_const_fold, label %ba_sym
ba_const_fold:
  %p_v0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 4
  %v0 = load ptr, ptr %p_v0, align 8
  %p_v1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 4
  %v1 = load ptr, ptr %p_v1, align 8
  %p_i0 = getelementptr inbounds %Val, ptr %v0, i32 0, i32 3
  %i0 = load i64, ptr %p_i0, align 8
  %p_i1 = getelementptr inbounds %Val, ptr %v1, i32 0, i32 3
  %i1 = load i64, ptr %p_i1, align 8
  %res_i = call i64 @smt_arith_i64(i32 %bop, i64 %i0, i64 %i1)
  %rv_i = call ptr @val_make_int(ptr %arena, i64 %res_i)
  br label %ret_const

ba_sym:
  ; Build result domain & one-hot encoding over all pairs (d0, d1)
  %p_cdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl = load ptr, ptr %p_cdcl, align 8
  %p_dl_t0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 2
  %dl_t0 = load i32, ptr %p_dl_t0, align 4
  %n0 = select i1 %c0_b, i32 1, i32 %dl_t0
  %p_dl_t1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 2
  %dl_t1 = load i32, ptr %p_dl_t1, align 4
  %n1 = select i1 %c1_b, i32 1, i32 %dl_t1
  %p_dv_t0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 5
  %dv_t0_r = load ptr, ptr %p_dv_t0, align 8
  %p_dv_t1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 5
  %dv_t1_r = load ptr, ptr %p_dv_t1, align 8
  %p_cv_t0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 4
  %cv_t0 = load ptr, ptr %p_cv_t0, align 8
  %p_cv_t1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 4
  %cv_t1 = load ptr, ptr %p_cv_t1, align 8
  %dv_t0 = select i1 %c0_b, ptr %p_cv_t0, ptr %dv_t0_r
  %dv_t1 = select i1 %c1_b, ptr %p_cv_t1, ptr %dv_t1_r
  %p_oh_t0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 1
  %oh_t0 = load i32, ptr %p_oh_t0, align 4
  %p_oh_t1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 1
  %oh_t1 = load i32, ptr %p_oh_t1, align 4

  %rdom = call ptr @arena_alloc(ptr %arena, i64 2048) ; up to 256 vals
  %rlen_p = alloca i32, align 4
  store i32 0, ptr %rlen_p, align 4
  ; Pass 1: collect all distinct result values
  br label %ba_p1_i
ba_p1_i:
  %pi = phi i32 [ 0, %ba_sym ], [ %npi, %ba_p1_in ]
  %pid = icmp sge i32 %pi, %n0
  br i1 %pid, label %ba_p2_init, label %ba_p1_j
ba_p1_j:
  %pj = phi i32 [ 0, %ba_p1_i ], [ %npj, %ba_p1_jn ]
  %pjd = icmp sge i32 %pj, %n1
  br i1 %pjd, label %ba_p1_in, label %ba_p1_body
ba_p1_body:
  %pi64 = sext i32 %pi to i64
  %pj64 = sext i32 %pj to i64
  %p_e0 = getelementptr inbounds ptr, ptr %dv_t0, i64 %pi64
  %e0_l = load ptr, ptr %p_e0, align 8
  %e0_s = select i1 %c0_b, ptr %cv_t0, ptr %e0_l
  %p_e1 = getelementptr inbounds ptr, ptr %dv_t1, i64 %pj64
  %e1_l = load ptr, ptr %p_e1, align 8
  %e1_s = select i1 %c1_b, ptr %cv_t1, ptr %e1_l
  %p_a0 = getelementptr inbounds %Val, ptr %e0_s, i32 0, i32 3
  %a0 = load i64, ptr %p_a0, align 8
  %p_a1 = getelementptr inbounds %Val, ptr %e1_s, i32 0, i32 3
  %a1 = load i64, ptr %p_a1, align 8
  %rv = call i64 @smt_arith_i64(i32 %bop, i64 %a0, i64 %a1)
  %rvv = call ptr @val_make_int(ptr %arena, i64 %rv)
  %rl0 = load i32, ptr %rlen_p, align 4
  %rl1 = call i32 @smt_dom_add(ptr %rdom, i32 %rl0, i32 256, ptr %rvv)
  store i32 %rl1, ptr %rlen_p, align 4
  br label %ba_p1_jn
ba_p1_jn:
  %npj = add i32 %pj, 1
  br label %ba_p1_j
ba_p1_in:
  %npi = add i32 %pi, 1
  br label %ba_p1_i

ba_p2_init:
  %rlen = load i32, ptr %rlen_p, align 4
  %r_emp = icmp sle i32 %rlen, 0
  br i1 %r_emp, label %fail, label %ba_alloc_vars
ba_alloc_vars:
  %roh0 = call i32 @cdcl_new_var(ptr %cdcl)
  br label %ba_av_loop
ba_av_loop:
  %ak = phi i32 [ 1, %ba_alloc_vars ], [ %nak, %ba_av_step ]
  %akd = icmp sge i32 %ak, %rlen
  br i1 %akd, label %ba_eo, label %ba_av_step
ba_av_step:
  %av = call i32 @cdcl_new_var(ptr %cdcl)
  %nak = add i32 %ak, 1
  br label %ba_av_loop
ba_eo:
  call void @cdcl_assert_exactly_one(ptr %cdcl, i32 %roh0, i32 %rlen)
  ; Pass 2: for each (pi, pj), (lit0 /\ lit1) => oh(r_idx)
  br label %ba_p2_i
ba_p2_i:
  %qi = phi i32 [ 0, %ba_eo ], [ %nqi, %ba_p2_in ]
  %qid = icmp sge i32 %qi, %n0
  br i1 %qid, label %ba_done, label %ba_p2_j
ba_p2_j:
  %qj = phi i32 [ 0, %ba_p2_i ], [ %nqj, %ba_p2_jn ]
  %qjd = icmp sge i32 %qj, %n1
  br i1 %qjd, label %ba_p2_in, label %ba_p2_body
ba_p2_body:
  %qi64 = sext i32 %qi to i64
  %qj64 = sext i32 %qj to i64
  %p_q0 = getelementptr inbounds ptr, ptr %dv_t0, i64 %qi64
  %q0_l = load ptr, ptr %p_q0, align 8
  %q0_s = select i1 %c0_b, ptr %cv_t0, ptr %q0_l
  %p_q1 = getelementptr inbounds ptr, ptr %dv_t1, i64 %qj64
  %q1_l = load ptr, ptr %p_q1, align 8
  %q1_s = select i1 %c1_b, ptr %cv_t1, ptr %q1_l
  %p_qa0 = getelementptr inbounds %Val, ptr %q0_s, i32 0, i32 3
  %qa0 = load i64, ptr %p_qa0, align 8
  %p_qa1 = getelementptr inbounds %Val, ptr %q1_s, i32 0, i32 3
  %qa1 = load i64, ptr %p_qa1, align 8
  %qrv = call i64 @smt_arith_i64(i32 %bop, i64 %qa0, i64 %qa1)
  %qrvv = call ptr @val_make_int(ptr %arena, i64 %qrv)
  %ridx = call i32 @smt_find_val(ptr %rdom, i32 %rlen, ptr %qrvv)
  %rv_var = add i32 %roh0, %ridx
  %rv_lit = shl i32 %rv_var, 1
  %v0_var = add i32 %oh_t0, %qi
  %l0_s = shl i32 %v0_var, 1
  %nl0 = or i32 %l0_s, 1
  %v1_var = add i32 %oh_t1, %qj
  %l1_s = shl i32 %v1_var, 1
  %nl1 = or i32 %l1_s, 1
  br i1 %c0_b, label %ba_c0_imp, label %ba_chk_c1_imp
ba_c0_imp:
  call void @cdcl_add_bin(ptr %cdcl, i32 %nl1, i32 %rv_lit)
  br label %ba_p2_jn
ba_chk_c1_imp:
  br i1 %c1_b, label %ba_c1_imp, label %ba_both_imp
ba_c1_imp:
  call void @cdcl_add_bin(ptr %cdcl, i32 %nl0, i32 %rv_lit)
  br label %ba_p2_jn
ba_both_imp:
  call void @cdcl_add_tri(ptr %cdcl, i32 %nl0, i32 %nl1, i32 %rv_lit)
  br label %ba_p2_jn
ba_p2_jn:
  %nqj = add i32 %qj, 1
  br label %ba_p2_j
ba_p2_in:
  %nqi = add i32 %qi, 1
  br label %ba_p2_i

ba_done:
  %p_oic3 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 0
  store i32 0, ptr %p_oic3, align 4
  %p_ooh3 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 1
  store i32 %roh0, ptr %p_ooh3, align 4
  %p_odl3 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 2
  store i32 %rlen, ptr %p_odl3, align 4
  %p_odv3 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 5
  store ptr %rdom, ptr %p_odv3, align 8
  ret i32 1

; IF cond THEN e1 ELSE e2
do_ite:
  %p_ic_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ic_a = load ptr, ptr %p_ic_a, align 8
  %p_it_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it_a = load ptr, ptr %p_it_a, align 8
  %p_ie_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie_a = load ptr, ptr %p_ie_a, align 8
  %clit = call i32 @smt_enc_bool(ptr %ctx, ptr %ic_a, i32 %step)
  %c_t = icmp eq i32 %clit, 2
  br i1 %c_t, label %ite_take_t, label %ite_chk_f
ite_take_t:
  %rt = call i32 @smt_enc_term(ptr %ctx, ptr %it_a, i32 %step, ptr %out)
  ret i32 %rt
ite_chk_f:
  %c_f = icmp eq i32 %clit, 3
  br i1 %c_f, label %ite_take_e, label %ite_sym
ite_take_e:
  %re = call i32 @smt_enc_term(ptr %ctx, ptr %ie_a, i32 %step, ptr %out)
  ret i32 %re
ite_sym:
  %tt = alloca %SmtTerm, align 8
  %te = alloca %SmtTerm, align 8
  %okt = call i32 @smt_enc_term(ptr %ctx, ptr %it_a, i32 %step, ptr %tt)
  %oke = call i32 @smt_enc_term(ptr %ctx, ptr %ie_a, i32 %step, ptr %te)
  %bt = icmp ne i32 %okt, 0
  %be = icmp ne i32 %oke, 0
  %okte = and i1 %bt, %be
  br i1 %okte, label %ite_build, label %fail
ite_build:
  %p_cdcl2 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl2 = load ptr, ptr %p_cdcl2, align 8
  %idom = call ptr @arena_alloc(ptr %arena, i64 2048)
  %ilen_p = alloca i32, align 4
  store i32 0, ptr %ilen_p, align 4
  call void @smt_merge_term_dom(ptr %tt, ptr %idom, ptr %ilen_p)
  call void @smt_merge_term_dom(ptr %te, ptr %idom, ptr %ilen_p)
  %ilen = load i32, ptr %ilen_p, align 4
  %ioh0 = call i32 @cdcl_new_var(ptr %cdcl2)
  br label %ite_av
ite_av:
  %ik = phi i32 [ 1, %ite_build ], [ %nik, %ite_av_s ]
  %ikd = icmp sge i32 %ik, %ilen
  br i1 %ikd, label %ite_constrain, label %ite_av_s
ite_av_s:
  %iv2 = call i32 @cdcl_new_var(ptr %cdcl2)
  %nik = add i32 %ik, 1
  br label %ite_av
ite_constrain:
  call void @cdcl_assert_exactly_one(ptr %cdcl2, i32 %ioh0, i32 %ilen)
  %nclit = xor i32 %clit, 1
  %p_oic4 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 0
  store i32 0, ptr %p_oic4, align 4
  %p_ooh4 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 1
  store i32 %ioh0, ptr %p_ooh4, align 4
  %p_odl4 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 2
  store i32 %ilen, ptr %p_odl4, align 4
  %p_odv4 = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 5
  store ptr %idom, ptr %p_odv4, align 8
  %eq_t = call i32 @smt_enc_term_cmp(ptr %ctx, i32 5, ptr %out, ptr %tt)
  %eq_e = call i32 @smt_enc_term_cmp(ptr %ctx, i32 5, ptr %out, ptr %te)
  call void @cdcl_add_bin(ptr %cdcl2, i32 %nclit, i32 %eq_t)
  call void @cdcl_add_bin(ptr %cdcl2, i32 %clit, i32 %eq_e)
  ret i32 1

; Parameterized user operator call: Op(a0, a1, ...) (AST_CALL = 40)
do_op_call:
  %p_oc_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %oc_sym = load i32, ptr %p_oc_s, align 4
  %p_oc_m = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %oc_mod = load ptr, ptr %p_oc_m, align 8
  %oc_op = call ptr @module_find_op(ptr %oc_mod, i32 %oc_sym)
  %oc_has = icmp ne ptr %oc_op, null
  br i1 %oc_has, label %oc_bind, label %try_eval
oc_bind:
  %p_oc_ps = getelementptr inbounds %AstNode, ptr %oc_op, i32 0, i32 8
  %oc_ps = load ptr, ptr %p_oc_ps, align 8
  %p_oc_pc = getelementptr inbounds %AstNode, ptr %oc_op, i32 0, i32 9
  %oc_pc = load i64, ptr %p_oc_pc, align 8
  %p_oc_as = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oc_as = load ptr, ptr %p_oc_as, align 8
  %p_oc_ac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %oc_ac = load i64, ptr %p_oc_ac, align 8
  %oc_eq = icmp eq i64 %oc_pc, %oc_ac
  br i1 %oc_eq, label %oc_eval_args, label %try_eval
oc_eval_args:
  %oc_tbytes = mul i64 %oc_pc, 32
  %oc_tarr = call ptr @arena_alloc(ptr %arena, i64 %oc_tbytes)
  br label %oc_aloop
oc_aloop:
  %oci = phi i64 [ 0, %oc_eval_args ], [ %noci, %oc_astep_ok ]
  %ocd = icmp sge i64 %oci, %oc_pc
  br i1 %ocd, label %oc_push_loop, label %oc_astep
oc_astep:
  %oc_ap = getelementptr inbounds ptr, ptr %oc_as, i64 %oci
  %oc_an = load ptr, ptr %oc_ap, align 8
  %oc_tp = getelementptr inbounds %SmtTerm, ptr %oc_tarr, i64 %oci
  %oc_ok = call i32 @smt_enc_term(ptr %ctx, ptr %oc_an, i32 %step, ptr %oc_tp)
  %oc_okb = icmp ne i32 %oc_ok, 0
  br i1 %oc_okb, label %oc_astep_ok, label %fail
oc_astep_ok:
  %noci = add i64 %oci, 1
  br label %oc_aloop
oc_push_loop:
  %ocpi = phi i64 [ 0, %oc_aloop ], [ %nocpi, %oc_pstep ]
  %ocpd = icmp sge i64 %ocpi, %oc_pc
  br i1 %ocpd, label %oc_eval_body, label %oc_pstep
oc_pstep:
  %oc_pp = getelementptr inbounds i32, ptr %oc_ps, i64 %ocpi
  %oc_psym = load i32, ptr %oc_pp, align 4
  %oc_tp2 = getelementptr inbounds %SmtTerm, ptr %oc_tarr, i64 %ocpi
  call void @smt_loc_push(ptr %ctx, i32 %oc_psym, ptr null, ptr %oc_tp2)
  %nocpi = add i64 %ocpi, 1
  br label %oc_push_loop
oc_eval_body:
  %p_oc_b = getelementptr inbounds %AstNode, ptr %oc_op, i32 0, i32 5
  %oc_body = load ptr, ptr %p_oc_b, align 8
  %oc_res = call i32 @smt_enc_term(ptr %ctx, ptr %oc_body, i32 %step, ptr %out)
  br label %oc_pop_loop
oc_pop_loop:
  %ocqi = phi i64 [ 0, %oc_eval_body ], [ %nocqi, %oc_qstep ]
  %ocqd = icmp sge i64 %ocqi, %oc_pc
  br i1 %ocqd, label %oc_ret, label %oc_qstep
oc_qstep:
  call void @smt_loc_pop(ptr %ctx)
  %nocqi = add i64 %ocqi, 1
  br label %oc_pop_loop
oc_ret:
  ret i32 %oc_res

try_eval:
  %evv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %node)
  %evn = icmp eq ptr %evv, null
  br i1 %evn, label %fail, label %ret_const

ret_const:
  %cval = phi ptr [ %cv, %do_const_eval ], [ %lval, %id_loc_val ], [ %rv_i, %ba_const_fold ], [ %evv, %try_eval ]
  %p_ric = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 0
  store i32 1, ptr %p_ric, align 4
  %p_rcv = getelementptr inbounds %SmtTerm, ptr %out, i32 0, i32 4
  store ptr %cval, ptr %p_rcv, align 8
  ret i32 1

fail:
  ret i32 0
}

define internal void @smt_merge_term_dom(ptr %t, ptr %dom, ptr %len_p) {
entry:
  %ic = load i32, ptr %t, align 4
  %is_c = icmp ne i32 %ic, 0
  br i1 %is_c, label %add_c, label %add_d
add_c:
  %p_cv = getelementptr inbounds %SmtTerm, ptr %t, i32 0, i32 4
  %cv = load ptr, ptr %p_cv, align 8
  %l0 = load i32, ptr %len_p, align 4
  %l1 = call i32 @smt_dom_add(ptr %dom, i32 %l0, i32 256, ptr %cv)
  store i32 %l1, ptr %len_p, align 4
  ret void
add_d:
  %p_dl = getelementptr inbounds %SmtTerm, ptr %t, i32 0, i32 2
  %dl = load i32, ptr %p_dl, align 4
  %p_dv = getelementptr inbounds %SmtTerm, ptr %t, i32 0, i32 5
  %dv = load ptr, ptr %p_dv, align 8
  br label %loop
loop:
  %i = phi i32 [ 0, %add_d ], [ %ni, %step ]
  %done = icmp sge i32 %i, %dl
  br i1 %done, label %ret, label %step
step:
  %i64 = sext i32 %i to i64
  %ep = getelementptr inbounds ptr, ptr %dv, i64 %i64
  %el = load ptr, ptr %ep, align 8
  %dl0 = load i32, ptr %len_p, align 4
  %dl1 = call i32 @smt_dom_add(ptr %dom, i32 %dl0, i32 256, ptr %el)
  store i32 %dl1, ptr %len_p, align 4
  %ni = add i32 %i, 1
  br label %loop
ret:
  ret void
}

define internal i64 @smt_arith_i64(i32 %bop, i64 %a, i64 %b) {
entry:
  switch i32 %bop, label %ret_0 [
    i32 11, label %do_add
    i32 12, label %do_sub
    i32 13, label %do_mul
    i32 14, label %do_div
    i32 15, label %do_mod
  ]
do_add:
  %r1 = add i64 %a, %b
  ret i64 %r1
do_sub:
  %r2 = sub i64 %a, %b
  ret i64 %r2
do_mul:
  %r3 = mul i64 %a, %b
  ret i64 %r3
do_div:
  %bz1 = icmp eq i64 %b, 0
  br i1 %bz1, label %ret_0, label %div_ok
div_ok:
  %q4 = sdiv i64 %a, %b
  %rm4 = srem i64 %a, %b
  %rn4 = icmp ne i64 %rm4, 0
  %rl4 = icmp slt i64 %rm4, 0
  %bl4 = icmp slt i64 %b, 0
  %df4 = xor i1 %rl4, %bl4
  %aj4 = and i1 %rn4, %df4
  %aj64 = zext i1 %aj4 to i64
  %r4 = sub i64 %q4, %aj64
  ret i64 %r4
do_mod:
  %bz2 = icmp sle i64 %b, 0
  br i1 %bz2, label %ret_0, label %mod_ok
mod_ok:
  %r5_raw = srem i64 %a, %b
  %r5_neg = icmp slt i64 %r5_raw, 0
  %r5_add = add i64 %r5_raw, %b
  %r5 = select i1 %r5_neg, i64 %r5_add, i64 %r5_raw
  ret i64 %r5
ret_0:
  ret i64 0
}

; Evaluate comparison (bop 5..10: =, #, <, <=, >, >=) on two concrete %Val*s -> 1 or 0
define internal i32 @smt_cmp_vals(i32 %bop, ptr %v0, ptr %v1) {
entry:
  %c = call i32 @val_cmp(ptr %v0, ptr %v1)
  switch i32 %bop, label %ret_0 [
    i32 5,  label %c_eq
    i32 6,  label %c_ne
    i32 7,  label %c_lt
    i32 8,  label %c_le
    i32 9,  label %c_gt
    i32 10, label %c_ge
  ]
c_eq: %b1 = icmp eq i32 %c, 0
  %r1 = zext i1 %b1 to i32
  ret i32 %r1
c_ne: %b2 = icmp ne i32 %c, 0
  %r2 = zext i1 %b2 to i32
  ret i32 %r2
c_lt: %b3 = icmp slt i32 %c, 0
  %r3 = zext i1 %b3 to i32
  ret i32 %r3
c_le: %b4 = icmp sle i32 %c, 0
  %r4 = zext i1 %b4 to i32
  ret i32 %r4
c_gt: %b5 = icmp sgt i32 %c, 0
  %r5 = zext i1 %b5 to i32
  ret i32 %r5
c_ge: %b6 = icmp sge i32 %c, 0
  %r6 = zext i1 %b6 to i32
  ret i32 %r6
ret_0:
  ret i32 0
}

; Encode comparison between two %SmtTerms -> CDCL literal
define internal i32 @smt_enc_term_cmp(ptr %ctx, i32 %bop, ptr %t0, ptr %t1) {
entry:
  %p_cdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl = load ptr, ptr %p_cdcl, align 8
  %ic0 = load i32, ptr %t0, align 4
  %ic1 = load i32, ptr %t1, align 4
  %c0 = icmp ne i32 %ic0, 0
  %c1 = icmp ne i32 %ic1, 0
  %both_c = and i1 %c0, %c1
  br i1 %both_c, label %cmp_const, label %chk_sym_const

cmp_const:
  %p_v0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 4
  %v0 = load ptr, ptr %p_v0, align 8
  %p_v1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 4
  %v1 = load ptr, ptr %p_v1, align 8
  %cr = call i32 @smt_cmp_vals(i32 %bop, ptr %v0, ptr %v1)
  %is_t = icmp ne i32 %cr, 0
  %lit_c = select i1 %is_t, i32 2, i32 3
  ret i32 %lit_c

chk_sym_const:
  ; Fast path for symbolic = constant (0 extra clauses!)
  %is_eq = icmp eq i32 %bop, 5
  %is_ne = icmp eq i32 %bop, 6
  %eq_or_ne = or i1 %is_eq, %is_ne
  %one_c = xor i1 %c0, %c1
  %fast_eq = and i1 %eq_or_ne, %one_c
  br i1 %fast_eq, label %do_fast_eq, label %general_cmp

do_fast_eq:
  %st = select i1 %c0, ptr %t1, ptr %t0
  %ct = select i1 %c0, ptr %t0, ptr %t1
  %p_scv = getelementptr inbounds %SmtTerm, ptr %ct, i32 0, i32 4
  %scv = load ptr, ptr %p_scv, align 8
  %p_sdv = getelementptr inbounds %SmtTerm, ptr %st, i32 0, i32 5
  %sdv = load ptr, ptr %p_sdv, align 8
  %p_sdl = getelementptr inbounds %SmtTerm, ptr %st, i32 0, i32 2
  %sdl = load i32, ptr %p_sdl, align 4
  %p_soh = getelementptr inbounds %SmtTerm, ptr %st, i32 0, i32 1
  %soh = load i32, ptr %p_soh, align 4
  %idx = call i32 @smt_find_val(ptr %sdv, i32 %sdl, ptr %scv)
  %found = icmp sge i32 %idx, 0
  br i1 %found, label %feq_hit, label %feq_miss
feq_hit:
  %v_id = add i32 %soh, %idx
  %pos = shl i32 %v_id, 1
  %neg = or i32 %pos, 1
  %res_feq = select i1 %is_eq, i32 %pos, i32 %neg
  ret i32 %res_feq
feq_miss:
  %res_miss = select i1 %is_eq, i32 3, i32 2
  ret i32 %res_miss

general_cmp:
  %p_dl0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 2
  %dl0 = load i32, ptr %p_dl0, align 4
  %p_dl1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 2
  %dl1 = load i32, ptr %p_dl1, align 4
  %n0 = select i1 %c0, i32 1, i32 %dl0
  %n1 = select i1 %c1, i32 1, i32 %dl1
  %p_dv0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 5
  %dv0_r = load ptr, ptr %p_dv0, align 8
  %p_dv1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 5
  %dv1_r = load ptr, ptr %p_dv1, align 8
  %p_cv0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 4
  %cv0 = load ptr, ptr %p_cv0, align 8
  %p_cv1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 4
  %cv1 = load ptr, ptr %p_cv1, align 8
  %dv0 = select i1 %c0, ptr %p_cv0, ptr %dv0_r
  %dv1 = select i1 %c1, ptr %p_cv1, ptr %dv1_r
  %p_oh0 = getelementptr inbounds %SmtTerm, ptr %t0, i32 0, i32 1
  %oh0 = load i32, ptr %p_oh0, align 4
  %p_oh1 = getelementptr inbounds %SmtTerm, ptr %t1, i32 0, i32 1
  %oh1 = load i32, ptr %p_oh1, align 4

  br label %gc_i
gc_i:
  %gi = phi i32 [ 0, %general_cmp ], [ %ngi, %gc_in ]
  %acc = phi i32 [ 3, %general_cmp ], [ %acc_i, %gc_in ]
  %gid = icmp sge i32 %gi, %n0
  br i1 %gid, label %gc_ret, label %gc_j
gc_j:
  %gj = phi i32 [ 0, %gc_i ], [ %ngj, %gc_jn ]
  %acc_j = phi i32 [ %acc, %gc_i ], [ %nacc, %gc_jn ]
  %gjd = icmp sge i32 %gj, %n1
  br i1 %gjd, label %gc_in, label %gc_body
gc_body:
  %gi64 = sext i32 %gi to i64
  %gj64 = sext i32 %gj to i64
  %p_e0 = getelementptr inbounds ptr, ptr %dv0, i64 %gi64
  %e0_l = load ptr, ptr %p_e0, align 8
  %e0 = select i1 %c0, ptr %cv0, ptr %e0_l
  %p_e1 = getelementptr inbounds ptr, ptr %dv1, i64 %gj64
  %e1_l = load ptr, ptr %p_e1, align 8
  %e1 = select i1 %c1, ptr %cv1, ptr %e1_l
  %cr2 = call i32 @smt_cmp_vals(i32 %bop, ptr %e0, ptr %e1)
  %ok2 = icmp ne i32 %cr2, 0
  br i1 %ok2, label %gc_add, label %gc_jn
gc_add:
  %v0_i = add i32 %oh0, %gi
  %l0_i = shl i32 %v0_i, 1
  %lit0 = select i1 %c0, i32 2, i32 %l0_i
  %v1_j = add i32 %oh1, %gj
  %l1_j = shl i32 %v1_j, 1
  %lit1 = select i1 %c1, i32 2, i32 %l1_j
  %pair = call i32 @cdcl_mk_and(ptr %cdcl, i32 %lit0, i32 %lit1)
  %or_r = call i32 @cdcl_mk_or(ptr %cdcl, i32 %acc_j, i32 %pair)
  br label %gc_jn
gc_jn:
  %nacc = phi i32 [ %acc_j, %gc_body ], [ %or_r, %gc_add ]
  %ngj = add i32 %gj, 1
  br label %gc_j
gc_in:
  %acc_i = add i32 %acc_j, 0
  %ngi = add i32 %gi, 1
  br label %gc_i
gc_ret:
  ret i32 %acc
}

; Encode UNCHANGED expr (single var, tuple <<v1, ...>>, or 0-arg op like vars) -> CDCL lit
define internal i32 @smt_enc_unchanged(ptr %ctx, ptr %node, i32 %step) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %ret_t, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret_t [
    i32 4,  label %do_id
    i32 26, label %do_tup
  ]
do_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %vidx = call i32 @module_find_var(ptr %mod, i32 %sym)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %eq_var, label %chk_op
chk_op:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has = icmp ne ptr %op, null
  br i1 %has, label %rec_op, label %ret_t
rec_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i32 @smt_enc_unchanged(ptr %ctx, ptr %ob, i32 %step)
  ret i32 %ro
eq_var:
  %p_cdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl = load ptr, ptr %p_cdcl, align 8
  %p_vars = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vars = load ptr, ptr %p_vars, align 8
  %vi64 = sext i32 %vidx to i64
  %vinfo = getelementptr inbounds %SmtVarInfo, ptr %vars, i64 %vi64
  %p_al = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 2
  %al = load i32, ptr %p_al, align 4
  %p_dl = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  %dl = load i32, ptr %p_dl, align 4
  %nstep = add i32 %step, 1
  br label %sloop
sloop:
  %si = phi i32 [ 0, %eq_var ], [ %nsi, %snext ]
  %acc = phi i32 [ 2, %eq_var ], [ %acc_s, %snext ]
  %sd = icmp sge i32 %si, %al
  br i1 %sd, label %ret_acc, label %sbody
sbody:
  %oh0 = call i32 @smt_get_oh(ptr %ctx, i32 %step, i32 %vidx, i32 %si)
  %oh1 = call i32 @smt_get_oh(ptr %ctx, i32 %nstep, i32 %vidx, i32 %si)
  br label %dloop
dloop:
  %di = phi i32 [ 0, %sbody ], [ %ndi, %dstep ]
  %dacc = phi i32 [ %acc, %sbody ], [ %ndacc, %dstep ]
  %dd = icmp sge i32 %di, %dl
  br i1 %dd, label %snext, label %dstep
dstep:
  %v0 = add i32 %oh0, %di
  %v1 = add i32 %oh1, %di
  %l0 = shl i32 %v0, 1
  %l1 = shl i32 %v1, 1
  %iff = call i32 @cdcl_mk_iff(ptr %cdcl, i32 %l0, i32 %l1)
  %ndacc = call i32 @cdcl_mk_and(ptr %cdcl, i32 %dacc, i32 %iff)
  %ndi = add i32 %di, 1
  br label %dloop
snext:
  %acc_s = add i32 %dacc, 0
  %nsi = add i32 %si, 1
  br label %sloop
ret_acc:
  ret i32 %acc

do_tup:
  %p_cdcl2 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl2 = load ptr, ptr %p_cdcl2, align 8
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  br label %tloop
tloop:
  %ti = phi i64 [ 0, %do_tup ], [ %nti, %tstep ]
  %tacc = phi i32 [ 2, %do_tup ], [ %ntacc, %tstep ]
  %td = icmp sge i64 %ti, %cnt
  br i1 %td, label %ret_tacc, label %tstep
tstep:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %ti
  %sub = load ptr, ptr %sp, align 8
  %rl = call i32 @smt_enc_unchanged(ptr %ctx, ptr %sub, i32 %step)
  %ntacc = call i32 @cdcl_mk_and(ptr %cdcl2, i32 %tacc, i32 %rl)
  %nti = add i64 %ti, 1
  br label %tloop
ret_tacc:
  ret i32 %tacc
ret_t:
  ret i32 2
}

; Main TLA+ Boolean Formula / Action -> CDCL Literal Encoder
define internal i32 @smt_enc_bool(ptr %ctx, ptr %node, i32 %step) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %ret_t, label %sw
sw:
  %p_cdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl = load ptr, ptr %p_cdcl, align 8
  %p_ar = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %arena = load ptr, ptr %p_ar, align 8
  %p_ev = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  %ev = load ptr, ptr %p_ev, align 8
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret_t [
    i32 2,  label %do_bool_lit
    i32 4,  label %do_ident_op
    i32 10, label %do_unary
    i32 11, label %do_binary
    i32 12, label %do_and_list
    i32 13, label %do_or_list
    i32 14, label %do_ite_b
    i32 18, label %do_unch_node
    i32 20, label %do_quant
    i32 40, label %do_call
  ]

do_unch_node:
  %p_unc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %unc0 = load ptr, ptr %p_unc0, align 8
  %runc = call i32 @smt_enc_unchanged(ptr %ctx, ptr %unc0, i32 %step)
  ret i32 %runc

do_bool_lit:
  %p_bv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %p_bv, align 8
  %bt = icmp ne i64 %bv, 0
  %bl = select i1 %bt, i32 2, i32 3
  ret i32 %bl

do_ident_op:
  %p_is = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_is, align 4
  %p_mod = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %id_rec, label %id_var_bool
id_rec:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i32 @smt_enc_bool(ptr %ctx, ptr %ob, i32 %step)
  ret i32 %ro
id_var_bool:
  ; Bare boolean state variable: compare == TRUE
  %vt = alloca %SmtTerm, align 8
  %okv = call i32 @smt_enc_term(ptr %ctx, ptr %node, i32 %step, ptr %vt)
  %okvb = icmp ne i32 %okv, 0
  br i1 %okvb, label %id_vb_cmp, label %ret_t
id_vb_cmp:
  %ct = alloca %SmtTerm, align 8
  call ptr @rt_memset(ptr %ct, i8 0, i64 32)
  store i32 1, ptr %ct, align 4
  %tv = call ptr @val_make_bool(ptr %arena, i64 1)
  %p_ctv = getelementptr inbounds %SmtTerm, ptr %ct, i32 0, i32 4
  store ptr %tv, ptr %p_ctv, align 8
  %rc = call i32 @smt_enc_term_cmp(ptr %ctx, i32 5, ptr %vt, ptr %ct)
  ret i32 %rc

do_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %p_uc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %is_not = icmp eq i32 %uop, 1
  br i1 %is_not, label %u_not, label %u_chk_unch
u_not:
  %ul = call i32 @smt_enc_bool(ptr %ctx, ptr %uc0, i32 %step)
  %nul = xor i32 %ul, 1
  ret i32 %nul
u_chk_unch:
  %is_unch = icmp eq i32 %uop, 7
  br i1 %is_unch, label %u_unch, label %ret_t
u_unch:
  %ru = call i32 @smt_enc_unchanged(ptr %ctx, ptr %uc0, i32 %step)
  ret i32 %ru

do_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  switch i32 %bop, label %b_cmp [
    i32 1,  label %b_and
    i32 2,  label %b_or
    i32 3,  label %b_imp
    i32 4,  label %b_iff
    i32 18, label %b_in
  ]
b_and:
  %ba0 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc0, i32 %step)
  %ba1 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc1, i32 %step)
  %bar = call i32 @cdcl_mk_and(ptr %cdcl, i32 %ba0, i32 %ba1)
  ret i32 %bar
b_or:
  %bo0 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc0, i32 %step)
  %bo1 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc1, i32 %step)
  %bor = call i32 @cdcl_mk_or(ptr %cdcl, i32 %bo0, i32 %bo1)
  ret i32 %bor
b_imp:
  %bi0 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc0, i32 %step)
  %bi1 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc1, i32 %step)
  %nbi0 = xor i32 %bi0, 1
  %bir = call i32 @cdcl_mk_or(ptr %cdcl, i32 %nbi0, i32 %bi1)
  ret i32 %bir
b_iff:
  %bf0 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc0, i32 %step)
  %bf1 = call i32 @smt_enc_bool(ptr %ctx, ptr %bc1, i32 %step)
  %bfr = call i32 @cdcl_mk_iff(ptr %cdcl, i32 %bf0, i32 %bf1)
  ret i32 %bfr

b_in:
  ; Handle v \in {p \in Base : Filter(p)} (already encoded domain; encode Filter(v)!)
  %c1_k = load i32, ptr %bc1, align 4
  %is_sf = icmp eq i32 %c1_k, 24
  br i1 %is_sf, label %b_in_sf, label %b_in_set
b_in_sf:
  %p_sfb = getelementptr inbounds %AstNode, ptr %bc1, i32 0, i32 5
  %sfb = load ptr, ptr %p_sfb, align 8
  %p_sfp = getelementptr inbounds %AstNode, ptr %bc1, i32 0, i32 6
  %sfp = load ptr, ptr %p_sfp, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %lhs_t = alloca %SmtTerm, align 8
  %ok_lt = call i32 @smt_enc_term(ptr %ctx, ptr %bc0, i32 %step, ptr %lhs_t)
  %ok_ltb = icmp ne i32 %ok_lt, 0
  br i1 %ok_ltb, label %b_in_sf_go, label %ret_t
b_in_sf_go:
  call void @smt_loc_push(ptr %ctx, i32 %fsym, ptr null, ptr %lhs_t)
  %sf_lit = call i32 @smt_enc_bool(ptr %ctx, ptr %sfp, i32 %step)
  call void @smt_loc_pop(ptr %ctx)
  ret i32 %sf_lit

b_in_set:
  ; If bc1 is a whole-var set/func-set already enforced by domain, return TRUE; else OR over set elements
  %is_fset = icmp eq i32 %c1_k, 35
  br i1 %is_fset, label %ret_t, label %b_in_mat
b_in_mat:
  %lhs_m = alloca %SmtTerm, align 8
  %ok_lm = call i32 @smt_enc_term(ptr %ctx, ptr %bc0, i32 %step, ptr %lhs_m)
  %ok_lmb = icmp ne i32 %ok_lm, 0
  br i1 %ok_lmb, label %b_in_chk_arr, label %ret_t
b_in_chk_arr:
  %p_lmvi = getelementptr inbounds %SmtTerm, ptr %lhs_m, i32 0, i32 3
  %lmvi = load i32, ptr %p_lmvi, align 4
  %is_whole_arr = icmp sge i32 %lmvi, 0
  br i1 %is_whole_arr, label %ret_t, label %b_in_eval
b_in_eval:
  %sv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %bc1)
  %svn = icmp eq ptr %sv, null
  br i1 %svn, label %ret_t, label %b_in_loop_init
b_in_loop_init:
  %slp = alloca i64, align 8
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %sv, ptr %slp)
  %slen = load i64, ptr %slp, align 8
  %ct_in = alloca %SmtTerm, align 8
  call ptr @rt_memset(ptr %ct_in, i8 0, i64 32)
  store i32 1, ptr %ct_in, align 4
  %p_ctv_in = getelementptr inbounds %SmtTerm, ptr %ct_in, i32 0, i32 4
  br label %b_in_loop
b_in_loop:
  %ii = phi i64 [ 0, %b_in_loop_init ], [ %nii, %b_in_step ]
  %iacc = phi i32 [ 3, %b_in_loop_init ], [ %niacc, %b_in_step ]
  %id = icmp sge i64 %ii, %slen
  br i1 %id, label %b_in_ret, label %b_in_step
b_in_step:
  %ep = getelementptr inbounds ptr, ptr %sarr, i64 %ii
  %el = load ptr, ptr %ep, align 8
  store ptr %el, ptr %p_ctv_in, align 8
  %eq_l = call i32 @smt_enc_term_cmp(ptr %ctx, i32 5, ptr %lhs_m, ptr %ct_in)
  %niacc = call i32 @cdcl_mk_or(ptr %cdcl, i32 %iacc, i32 %eq_l)
  %nii = add i64 %ii, 1
  br label %b_in_loop
b_in_ret:
  ret i32 %iacc

b_cmp:
  ; Check for whole-function EXCEPT assignment: f' = [f EXCEPT ![k] = v]
  %is_eq_c = icmp eq i32 %bop, 5
  br i1 %is_eq_c, label %chk_except, label %b_cmp_terms
chk_except:
  %k1_c = load i32, ptr %bc1, align 4
  %is_exc = icmp eq i32 %k1_c, 37
  br i1 %is_exc, label %do_except_assign, label %chk_fdef_assign

chk_fdef_assign:
  %is_fdef = icmp eq i32 %k1_c, 34
  br i1 %is_fdef, label %do_fdef_assign, label %b_cmp_terms

do_fdef_assign:
  ; v = [x \in D |-> expr] (whole-function constant assignment)
  %k0_fd = load i32, ptr %bc0, align 4
  %is_id_fd = icmp eq i32 %k0_fd, 4
  %is_pr_fd = icmp eq i32 %k0_fd, 5
  %ok_lhs_fd = or i1 %is_id_fd, %is_pr_fd
  br i1 %ok_lhs_fd, label %fd_get_var, label %b_cmp_terms
fd_get_var:
  %fd_step = select i1 %is_pr_fd, i32 1, i32 0
  %fd_t = add i32 %step, %fd_step
  %p_fd_c0 = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 5
  %fd_c0 = load ptr, ptr %p_fd_c0, align 8
  %fd_id_n = select i1 %is_pr_fd, ptr %fd_c0, ptr %bc0
  %p_fd_s = getelementptr inbounds %AstNode, ptr %fd_id_n, i32 0, i32 1
  %fd_sym = load i32, ptr %p_fd_s, align 4
  %p_fd_m = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %fd_mod = load ptr, ptr %p_fd_m, align 8
  %fd_vi = call i32 @module_find_var(ptr %fd_mod, i32 %fd_sym)
  %fd_vok = icmp sge i32 %fd_vi, 0
  br i1 %fd_vok, label %fd_eval, label %b_cmp_terms
fd_eval:
  %fd_val = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %bc1)
  %fd_vn = icmp eq ptr %fd_val, null
  br i1 %fd_vn, label %b_cmp_terms, label %fd_enc
fd_enc:
  %p_fd_fl = getelementptr inbounds %Val, ptr %fd_val, i32 0, i32 3
  %fd_flen = load i64, ptr %p_fd_fl, align 8
  %p_fd_fdat = getelementptr inbounds %Val, ptr %fd_val, i32 0, i32 5
  %fd_fdat = load ptr, ptr %p_fd_fdat, align 8
  %p_fd_vs = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %fd_vs = load ptr, ptr %p_fd_vs, align 8
  %fd_vi64 = sext i32 %fd_vi to i64
  %fd_vinfo = getelementptr inbounds %SmtVarInfo, ptr %fd_vs, i64 %fd_vi64
  %p_fd_al = getelementptr inbounds %SmtVarInfo, ptr %fd_vinfo, i32 0, i32 2
  %fd_al = load i32, ptr %p_fd_al, align 4
  %p_fd_dl = getelementptr inbounds %SmtVarInfo, ptr %fd_vinfo, i32 0, i32 3
  %fd_dl = load i32, ptr %p_fd_dl, align 4
  %p_fd_dv = getelementptr inbounds %SmtVarInfo, ptr %fd_vinfo, i32 0, i32 6
  %fd_dv = load ptr, ptr %p_fd_dv, align 8
  %p_fd_ks = getelementptr inbounds %SmtVarInfo, ptr %fd_vinfo, i32 0, i32 7
  %fd_ks = load ptr, ptr %p_fd_ks, align 8
  br label %fd_loop
fd_loop:
  %fdi = phi i64 [ 0, %fd_enc ], [ %nfdi, %fd_next ]
  %fd_acc = phi i32 [ 2, %fd_enc ], [ %nfd_acc, %fd_next ]
  %fdd = icmp sge i64 %fdi, %fd_flen
  br i1 %fdd, label %fd_ret, label %fd_body
fd_body:
  %fdkv = getelementptr inbounds %KVEntry, ptr %fd_fdat, i64 %fdi
  %fdk = load ptr, ptr %fdkv, align 8
  %fdvp = getelementptr inbounds %KVEntry, ptr %fdkv, i32 0, i32 1
  %fdv = load ptr, ptr %fdvp, align 8
  %fd_slot = call i32 @smt_find_val(ptr %fd_ks, i32 %fd_al, ptr %fdk)
  %fd_didx = call i32 @smt_find_val(ptr %fd_dv, i32 %fd_dl, ptr %fdv)
  %fd_s_ok = icmp sge i32 %fd_slot, 0
  %fd_d_ok = icmp sge i32 %fd_didx, 0
  %fd_both = and i1 %fd_s_ok, %fd_d_ok
  br i1 %fd_both, label %fd_bind, label %fd_next
fd_bind:
  %fd_oh = call i32 @smt_get_oh(ptr %ctx, i32 %fd_t, i32 %fd_vi, i32 %fd_slot)
  %fd_vvar = add i32 %fd_oh, %fd_didx
  %fd_lit = shl i32 %fd_vvar, 1
  %fd_comb = call i32 @cdcl_mk_and(ptr %cdcl, i32 %fd_acc, i32 %fd_lit)
  br label %fd_next
fd_next:
  %nfd_acc = phi i32 [ %fd_acc, %fd_body ], [ %fd_comb, %fd_bind ]
  %nfdi = add i64 %fdi, 1
  br label %fd_loop
fd_ret:
  ret i32 %fd_acc

do_except_assign:
  ; f' = [f EXCEPT ![idx_ast] = val_ast] (single-level key update)
  %p_lhs_c0 = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 5
  %lhs_c0 = load ptr, ptr %p_lhs_c0, align 8
  %lhs_nn = icmp ne ptr %lhs_c0, null
  br i1 %lhs_nn, label %exc_sym_ld, label %ret_t
exc_sym_ld:
  %p_lhs_ps = getelementptr inbounds %AstNode, ptr %lhs_c0, i32 0, i32 1
  %lhs_ps = load i32, ptr %p_lhs_ps, align 4
  %p_m3 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %m3 = load ptr, ptr %p_m3, align 8
  %fvi = call i32 @module_find_var(ptr %m3, i32 %lhs_ps)
  %ok_fv = icmp sge i32 %fvi, 0
  br i1 %ok_fv, label %exc_go, label %ret_t
exc_go:
  %p_eits = getelementptr inbounds %AstNode, ptr %bc1, i32 0, i32 8
  %eits = load ptr, ptr %p_eits, align 8
  %e0 = load ptr, ptr %eits, align 8 ; AST_EXCEPT_ITEM
  %p_ek_arr = getelementptr inbounds %AstNode, ptr %e0, i32 0, i32 8
  %ek_arr = load ptr, ptr %p_ek_arr, align 8
  %ek_ast = load ptr, ptr %ek_arr, align 8
  %p_ev_ast = getelementptr inbounds %AstNode, ptr %e0, i32 0, i32 5
  %ev_ast = load ptr, ptr %p_ev_ast, align 8
  %kt = alloca %SmtTerm, align 8
  %vt_e = alloca %SmtTerm, align 8
  %okk = call i32 @smt_enc_term(ptr %ctx, ptr %ek_ast, i32 %step, ptr %kt)
  %okve = call i32 @smt_enc_term(ptr %ctx, ptr %ev_ast, i32 %step, ptr %vt_e)
  %bkk = icmp ne i32 %okk, 0
  %bve = icmp ne i32 %okve, 0
  %ok_ke = and i1 %bkk, %bve
  br i1 %ok_ke, label %exc_slots, label %ret_t
exc_slots:
  %p_kcv = getelementptr inbounds %SmtTerm, ptr %kt, i32 0, i32 4
  %kcv = load ptr, ptr %p_kcv, align 8
  %p_vars3 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vars3 = load ptr, ptr %p_vars3, align 8
  %fvi64_e = sext i32 %fvi to i64
  %vi3 = getelementptr inbounds %SmtVarInfo, ptr %vars3, i64 %fvi64_e
  %p_al3 = getelementptr inbounds %SmtVarInfo, ptr %vi3, i32 0, i32 2
  %al3 = load i32, ptr %p_al3, align 4
  %p_dl3 = getelementptr inbounds %SmtVarInfo, ptr %vi3, i32 0, i32 3
  %dl3 = load i32, ptr %p_dl3, align 4
  %p_dv3 = getelementptr inbounds %SmtVarInfo, ptr %vi3, i32 0, i32 6
  %dv3 = load ptr, ptr %p_dv3, align 8
  %p_ks3 = getelementptr inbounds %SmtVarInfo, ptr %vi3, i32 0, i32 7
  %ks3 = load ptr, ptr %p_ks3, align 8
  %tgt_slot = call i32 @smt_find_val(ptr %ks3, i32 %al3, ptr %kcv)
  %nstep_e = add i32 %step, 1
  br label %exc_sloop
exc_sloop:
  %esi = phi i32 [ 0, %exc_slots ], [ %nesi, %exc_snext ]
  %eacc = phi i32 [ 2, %exc_slots ], [ %neacc, %exc_snext ]
  %esd = icmp sge i32 %esi, %al3
  br i1 %esd, label %exc_ret, label %exc_sbody
exc_sbody:
  %oh_next = call i32 @smt_get_oh(ptr %ctx, i32 %nstep_e, i32 %fvi, i32 %esi)
  %is_tgt = icmp eq i32 %esi, %tgt_slot
  br i1 %is_tgt, label %exc_set_new, label %exc_keep_old
exc_set_new:
  %nt_s = alloca %SmtTerm, align 8
  call ptr @rt_memset(ptr %nt_s, i8 0, i64 32)
  %p_ntoh = getelementptr inbounds %SmtTerm, ptr %nt_s, i32 0, i32 1
  store i32 %oh_next, ptr %p_ntoh, align 4
  %p_ntdl = getelementptr inbounds %SmtTerm, ptr %nt_s, i32 0, i32 2
  store i32 %dl3, ptr %p_ntdl, align 4
  %p_ntdv = getelementptr inbounds %SmtTerm, ptr %nt_s, i32 0, i32 5
  store ptr %dv3, ptr %p_ntdv, align 8
  %eq_n = call i32 @smt_enc_term_cmp(ptr %ctx, i32 5, ptr %nt_s, ptr %vt_e)
  %eacc_n = call i32 @cdcl_mk_and(ptr %cdcl, i32 %eacc, i32 %eq_n)
  br label %exc_snext
exc_keep_old:
  %oh_cur = call i32 @smt_get_oh(ptr %ctx, i32 %step, i32 %fvi, i32 %esi)
  br label %exc_kloop
exc_kloop:
  %eki = phi i32 [ 0, %exc_keep_old ], [ %neki, %exc_kstep ]
  %kacc = phi i32 [ %eacc, %exc_keep_old ], [ %nkacc, %exc_kstep ]
  %ekd = icmp sge i32 %eki, %dl3
  br i1 %ekd, label %exc_snext, label %exc_kstep
exc_kstep:
  %kv0 = add i32 %oh_cur, %eki
  %kv1 = add i32 %oh_next, %eki
  %kl0 = shl i32 %kv0, 1
  %kl1 = shl i32 %kv1, 1
  %kiff = call i32 @cdcl_mk_iff(ptr %cdcl, i32 %kl0, i32 %kl1)
  %nkacc = call i32 @cdcl_mk_and(ptr %cdcl, i32 %kacc, i32 %kiff)
  %neki = add i32 %eki, 1
  br label %exc_kloop
exc_snext:
  %neacc = phi i32 [ %eacc_n, %exc_set_new ], [ %kacc, %exc_kloop ]
  %nesi = add i32 %esi, 1
  br label %exc_sloop
exc_ret:
  ret i32 %eacc

b_cmp_terms:
  %ct0 = alloca %SmtTerm, align 8
  %ct1 = alloca %SmtTerm, align 8
  %ok_c0 = call i32 @smt_enc_term(ptr %ctx, ptr %bc0, i32 %step, ptr %ct0)
  %ok_c1 = call i32 @smt_enc_term(ptr %ctx, ptr %bc1, i32 %step, ptr %ct1)
  %bc0_b = icmp ne i32 %ok_c0, 0
  %bc1_b = icmp ne i32 %ok_c1, 0
  %ok_c01 = and i1 %bc0_b, %bc1_b
  br i1 %ok_c01, label %b_do_cmp, label %ret_t
b_do_cmp:
  %rcmp = call i32 @smt_enc_term_cmp(ptr %ctx, i32 %bop, ptr %ct0, ptr %ct1)
  ret i32 %rcmp

do_and_list:
  %p_ai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ai = load ptr, ptr %p_ai, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ac = load i64, ptr %p_ac, align 8
  br label %al_loop
al_loop:
  %ali = phi i64 [ 0, %do_and_list ], [ %nali, %al_step ]
  %al_acc = phi i32 [ 2, %do_and_list ], [ %nal_acc, %al_step ]
  %ald = icmp sge i64 %ali, %ac
  br i1 %ald, label %al_ret, label %al_step
al_step:
  %asp = getelementptr inbounds ptr, ptr %ai, i64 %ali
  %asub = load ptr, ptr %asp, align 8
  %al_l = call i32 @smt_enc_bool(ptr %ctx, ptr %asub, i32 %step)
  %nal_acc = call i32 @cdcl_mk_and(ptr %cdcl, i32 %al_acc, i32 %al_l)
  %nali = add i64 %ali, 1
  br label %al_loop
al_ret:
  ret i32 %al_acc

do_or_list:
  %p_oi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oi = load ptr, ptr %p_oi, align 8
  %p_oc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %oc = load i64, ptr %p_oc, align 8
  br label %ol_loop
ol_loop:
  %oli = phi i64 [ 0, %do_or_list ], [ %noli, %ol_step ]
  %ol_acc = phi i32 [ 3, %do_or_list ], [ %nol_acc, %ol_step ]
  %old = icmp sge i64 %oli, %oc
  br i1 %old, label %ol_ret, label %ol_step
ol_step:
  %osp = getelementptr inbounds ptr, ptr %oi, i64 %oli
  %osub = load ptr, ptr %osp, align 8
  %ol_l = call i32 @smt_enc_bool(ptr %ctx, ptr %osub, i32 %step)
  %nol_acc = call i32 @cdcl_mk_or(ptr %cdcl, i32 %ol_acc, i32 %ol_l)
  %noli = add i64 %oli, 1
  br label %ol_loop
ol_ret:
  ret i32 %ol_acc

do_ite_b:
  %p_ib0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ib0 = load ptr, ptr %p_ib0, align 8
  %p_ib1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ib1 = load ptr, ptr %p_ib1, align 8
  %p_ib2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ib2 = load ptr, ptr %p_ib2, align 8
  %lc = call i32 @smt_enc_bool(ptr %ctx, ptr %ib0, i32 %step)
  %lt_b = call i32 @smt_enc_bool(ptr %ctx, ptr %ib1, i32 %step)
  %le_b = call i32 @smt_enc_bool(ptr %ctx, ptr %ib2, i32 %step)
  %nlc = xor i32 %lc, 1
  %b_t = call i32 @cdcl_mk_and(ptr %cdcl, i32 %lc, i32 %lt_b)
  %b_e = call i32 @cdcl_mk_and(ptr %cdcl, i32 %nlc, i32 %le_b)
  %b_r = call i32 @cdcl_mk_or(ptr %cdcl, i32 %b_t, i32 %b_e)
  ret i32 %b_r

; Quantifiers \A (op=1) and \E (op=2) over finite domains
do_quant:
  %p_qop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qop = load i32, ptr %p_qop, align 4
  %is_fa = icmp eq i32 %qop, 1
  %p_qb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbody = load ptr, ptr %p_qb, align 8
  %p_qit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qit = load ptr, ptr %p_qit, align 8
  %p_qcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qcnt = load i64, ptr %p_qcnt, align 8
  %qr = call i32 @smt_enc_quant_rec(ptr %ctx, i1 %is_fa, ptr %qit, i64 0, i64 %qcnt, i64 0, ptr %qbody, i32 %step)
  ret i32 %qr

; Parameterized user operator call: Foo(e1, ..., ek)
do_call:
  %p_cs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_cs, align 4
  %p_m4 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  %m4 = load ptr, ptr %p_m4, align 8
  %cop = call ptr @module_find_op(ptr %m4, i32 %csym)
  %has_cop = icmp ne ptr %cop, null
  br i1 %has_cop, label %call_bind, label %ret_t
call_bind:
  %p_cargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cargs = load ptr, ptr %p_cargs, align 8
  %p_cac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cac = load i64, ptr %p_cac, align 8
  %p_cpar = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 8
  %cpar = load ptr, ptr %p_cpar, align 8
  %p_cb = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cbody = load ptr, ptr %p_cb, align 8
  %p_lc0 = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 15
  %saved_lc = load i32, ptr %p_lc0, align 4
  br label %cb_loop
cb_loop:
  %cbi = phi i64 [ 0, %call_bind ], [ %ncbi, %cb_step ]
  %cbd = icmp sge i64 %cbi, %cac
  br i1 %cbd, label %cb_eval, label %cb_step
cb_step:
  %ap = getelementptr inbounds ptr, ptr %cargs, i64 %cbi
  %arg_n = load ptr, ptr %ap, align 8
  %pp = getelementptr inbounds i32, ptr %cpar, i64 %cbi
  %psym_c = load i32, ptr %pp, align 4
  %at_buf = call ptr @arena_alloc(ptr %arena, i64 32)
  %ok_a = call i32 @smt_enc_term(ptr %ctx, ptr %arg_n, i32 %step, ptr %at_buf)
  %is_ac = load i32, ptr %at_buf, align 4
  %ac_b = icmp ne i32 %is_ac, 0
  %p_acv = getelementptr inbounds %SmtTerm, ptr %at_buf, i32 0, i32 4
  %acv = load ptr, ptr %p_acv, align 8
  %push_v = select i1 %ac_b, ptr %acv, ptr null
  %push_t = select i1 %ac_b, ptr null, ptr %at_buf
  call void @smt_loc_push(ptr %ctx, i32 %psym_c, ptr %push_v, ptr %push_t)
  %ncbi = add i64 %cbi, 1
  br label %cb_loop
cb_eval:
  %cr_b = call i32 @smt_enc_bool(ptr %ctx, ptr %cbody, i32 %step)
  store i32 %saved_lc, ptr %p_lc0, align 4
  ret i32 %cr_b

ret_t:
  ret i32 2
}

; Recursive quantifier unroller over bounds[b_idx..b_cnt-1], var v_idx
define internal i32 @smt_enc_quant_rec(ptr %ctx, i1 %is_fa, ptr %bounds, i64 %b_idx, i64 %b_cnt, i64 %v_idx, ptr %body, i32 %step) {
entry:
  %done = icmp sge i64 %b_idx, %b_cnt
  br i1 %done, label %leaf, label %get_b
leaf:
  %rl = call i32 @smt_enc_bool(ptr %ctx, ptr %body, i32 %step)
  ret i32 %rl
get_b:
  %p_cdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl = load ptr, ptr %p_cdcl, align 8
  %p_ar = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %arena = load ptr, ptr %p_ar, align 8
  %p_ev = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  %ev = load ptr, ptr %p_ev, align 8
  %bsl = getelementptr inbounds ptr, ptr %bounds, i64 %b_idx
  %bn = load ptr, ptr %bsl, align 8
  %p_dom = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 5
  %dom_ast = load ptr, ptr %p_dom, align 8
  %dv = call ptr @eval_expr(ptr %arena, ptr %ev, ptr %dom_ast)
  %dvn = icmp eq ptr %dv, null
  br i1 %dvn, label %ret_neut, label %mat
mat:
  %dlp = alloca i64, align 8
  %darr = call ptr @val_set_to_array(ptr %arena, ptr %dv, ptr %dlp)
  %dlen = load i64, ptr %dlp, align 8
  %p_vc = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 9
  %vc_raw = load i64, ptr %p_vc, align 8
  %has_vc = icmp sgt i64 %vc_raw, 0
  %vc = select i1 %has_vc, i64 %vc_raw, i64 1
  %p_vs = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 8
  %vsyms = load ptr, ptr %p_vs, align 8
  %p_s0 = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 1
  %s0 = load i32, ptr %p_s0, align 4
  %vsyms_nn = icmp ne ptr %vsyms, null
  %use_arr = and i1 %vsyms_nn, %has_vc
  br i1 %use_arr, label %ld_sym, label %use_s0
ld_sym:
  %sp = getelementptr inbounds i32, ptr %vsyms, i64 %v_idx
  %sv_a = load i32, ptr %sp, align 4
  br label %have_s
use_s0:
  br label %have_s
have_s:
  %csym = phi i32 [ %sv_a, %ld_sym ], [ %s0, %use_s0 ]
  %nv = add i64 %v_idx, 1
  %more_v = icmp slt i64 %nv, %vc
  %nb1 = add i64 %b_idx, 1
  %next_b = select i1 %more_v, i64 %b_idx, i64 %nb1
  %next_v = select i1 %more_v, i64 %nv, i64 0
  %init_acc = select i1 %is_fa, i32 2, i32 3
  br label %loop
loop:
  %i = phi i64 [ 0, %have_s ], [ %ni, %comb_done ]
  %acc = phi i32 [ %init_acc, %have_s ], [ %nacc, %comb_done ]
  %ld = icmp sge i64 %i, %dlen
  br i1 %ld, label %ret_acc, label %step_l
step_l:
  %ep = getelementptr inbounds ptr, ptr %darr, i64 %i
  %el = load ptr, ptr %ep, align 8
  call void @smt_loc_push(ptr %ctx, i32 %csym, ptr %el, ptr null)
  %sub_l = call i32 @smt_enc_quant_rec(ptr %ctx, i1 %is_fa, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, ptr %body, i32 %step)
  call void @smt_loc_pop(ptr %ctx)
  br i1 %is_fa, label %comb_and, label %comb_or
comb_and:
  %ca = call i32 @cdcl_mk_and(ptr %cdcl, i32 %acc, i32 %sub_l)
  br label %comb_done
comb_or:
  %co = call i32 @cdcl_mk_or(ptr %cdcl, i32 %acc, i32 %sub_l)
  br label %comb_done
comb_done:
  %nacc = phi i32 [ %ca, %comb_and ], [ %co, %comb_or ]
  %ni = add i64 %i, 1
  br label %loop
ret_acc:
  ret i32 %acc
ret_neut:
  %rn = select i1 %is_fa, i32 2, i32 3
  ret i32 %rn
}

; Decode & print TLC/Apalache counterexample trace for steps 0..k
define internal void @smt_print_trace(ptr %ctx, i32 %k, ptr %inv_name_str) {
entry:
  call void @io_print_cstr(ptr @.smt_inv_prefix)
  call void @io_print_cstr(ptr %inv_name_str)
  call void @io_println_cstr(ptr @.smt_inv_suffix)
  call void @io_print_cstr(ptr @.smt_trace_hdr)

  %p_ar = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 0
  %arena = load ptr, ptr %p_ar, align 8
  %p_cdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  %cdcl = load ptr, ptr %p_cdcl, align 8
  %p_nv = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 5
  %nvars = load i32, ptr %p_nv, align 4
  %p_vars = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  %vars = load ptr, ptr %p_vars, align 8
  %fbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %fbuf, i64 256)

  br label %st_loop
st_loop:
  %t = phi i32 [ 0, %entry ], [ %nt, %st_next ]
  %tdone = icmp sgt i32 %t, %k
  br i1 %tdone, label %done, label %st_body
st_body:
  call void @io_print_cstr(ptr @.smt_st_hdr)
  %t1 = add i32 %t, 1
  %t1_64 = sext i32 %t1 to i64
  call void @io_print_i64(i64 %t1_64)
  %is0 = icmp eq i32 %t, 0
  br i1 %is0, label %pr_init_h, label %pr_next_h
pr_init_h:
  call void @io_println_cstr(ptr @.smt_st_init)
  br label %v_loop
pr_next_h:
  call void @io_println_cstr(ptr @.smt_st_next)
  br label %v_loop

v_loop:
  %vi = phi i32 [ 0, %pr_init_h ], [ 0, %pr_next_h ], [ %nvi, %v_next ]
  %vdone = icmp sge i32 %vi, %nvars
  br i1 %vdone, label %st_next, label %v_body
v_body:
  %vi64 = sext i32 %vi to i64
  %vinfo = getelementptr inbounds %SmtVarInfo, ptr %vars, i64 %vi64
  %vsym = load i32, ptr %vinfo, align 4
  %vstr = call ptr @intern_get(i32 %vsym)
  call void @io_print_cstr(ptr @.smt_var_pre)
  call void @io_print_cstr(ptr %vstr)
  call void @io_print_cstr(ptr @.smt_var_eq)

  %p_vk = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 1
  %vk = load i32, ptr %p_vk, align 4
  %p_al = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 2
  %al = load i32, ptr %p_al, align 4
  %p_dl = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 3
  %dl = load i32, ptr %p_dl, align 4
  %p_dv = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 6
  %dv = load ptr, ptr %p_dv, align 8

  %is_sc = icmp eq i32 %vk, 0
  br i1 %is_sc, label %dec_scalar, label %dec_arr

dec_scalar:
  %oh_s = call i32 @smt_get_oh(ptr %ctx, i32 %t, i32 %vi, i32 0)
  %sv = call ptr @smt_decode_slot(ptr %cdcl, i32 %oh_s, ptr %dv, i32 %dl)
  br label %print_val

dec_arr:
  %al64 = sext i32 %al to i64
  %is_sq = icmp eq i32 %vk, 1
  br i1 %is_sq, label %dec_seq, label %dec_fn

dec_seq:
  %sb = shl i64 %al64, 3
  %sarr = call ptr @arena_alloc(ptr %arena, i64 %sb)
  br label %dsq_loop
dsq_loop:
  %si = phi i32 [ 0, %dec_seq ], [ %nsi, %dsq_step ]
  %sd = icmp sge i32 %si, %al
  br i1 %sd, label %dsq_fin, label %dsq_step
dsq_step:
  %oh_q = call i32 @smt_get_oh(ptr %ctx, i32 %t, i32 %vi, i32 %si)
  %qv = call ptr @smt_decode_slot(ptr %cdcl, i32 %oh_q, ptr %dv, i32 %dl)
  %si64 = sext i32 %si to i64
  %qp = getelementptr inbounds ptr, ptr %sarr, i64 %si64
  store ptr %qv, ptr %qp, align 8
  %nsi = add i32 %si, 1
  br label %dsq_loop
dsq_fin:
  %seqv = call ptr @val_make_seq(ptr %arena, ptr %sarr, i64 %al64)
  br label %print_val

dec_fn:
  %fb = shl i64 %al64, 4
  %kvs = call ptr @arena_alloc(ptr %arena, i64 %fb)
  %p_ks = getelementptr inbounds %SmtVarInfo, ptr %vinfo, i32 0, i32 7
  %ks = load ptr, ptr %p_ks, align 8
  br label %dfn_loop
dfn_loop:
  %fi = phi i32 [ 0, %dec_fn ], [ %nfi, %dfn_step ]
  %fd = icmp sge i32 %fi, %al
  br i1 %fd, label %dfn_fin, label %dfn_step
dfn_step:
  %oh_f = call i32 @smt_get_oh(ptr %ctx, i32 %t, i32 %vi, i32 %fi)
  %fv = call ptr @smt_decode_slot(ptr %cdcl, i32 %oh_f, ptr %dv, i32 %dl)
  %fi64 = sext i32 %fi to i64
  %kp = getelementptr inbounds ptr, ptr %ks, i64 %fi64
  %fk = load ptr, ptr %kp, align 8
  %kvp = getelementptr inbounds %KVEntry, ptr %kvs, i64 %fi64
  store ptr %fk, ptr %kvp, align 8
  %kv_vp = getelementptr inbounds %KVEntry, ptr %kvp, i32 0, i32 1
  store ptr %fv, ptr %kv_vp, align 8
  %nfi = add i32 %fi, 1
  br label %dfn_loop
dfn_fin:
  %fnv = call ptr @val_make_func(ptr %arena, ptr %kvs, i64 %al64)
  br label %print_val

print_val:
  %val_out = phi ptr [ %sv, %dec_scalar ], [ %seqv, %dsq_fin ], [ %fnv, %dfn_fin ]
  call void @val_print(ptr %val_out)
  call void @io_print_cstr(ptr @.smt_nl)
  br label %v_next

v_next:
  %nvi = add i32 %vi, 1
  br label %v_loop

st_next:
  call void @io_print_cstr(ptr @.smt_nl)
  %nt = add i32 %t, 1
  br label %st_loop

done:
  call void @buf_free(ptr %fbuf)
  ret void
}

define internal ptr @smt_decode_slot(ptr %cdcl, i32 %oh, ptr %dv, i32 %dl) {
entry:
  br label %loop
loop:
  %d = phi i32 [ 0, %entry ], [ %nd, %next ]
  %done = icmp sge i32 %d, %dl
  br i1 %done, label %fallback, label %body
body:
  %vid = add i32 %oh, %d
  %mv = call i32 @cdcl_model_val(ptr %cdcl, i32 %vid)
  %is1 = icmp ne i32 %mv, 0
  br i1 %is1, label %hit, label %next
hit:
  %d64 = sext i32 %d to i64
  %ep = getelementptr inbounds ptr, ptr %dv, i64 %d64
  %el = load ptr, ptr %ep, align 8
  ret ptr %el
next:
  %nd = add i32 %d, 1
  br label %loop
fallback:
  %el0 = load ptr, ptr %dv, align 8
  ret ptr %el0
}

; =============================================================================
; PART 2.5: Portable MLIR/Vulkan GPU Parallel SMT Portfolio (@smt_gpu_try_solve)
; =============================================================================
; Returns:
;   1  = GPU found & CPU-verified a complete SAT witness (loaded into cdcl->vals)
;  -1  = Level-0 unit propagation proved UNSAT
;   0  = No GPU witness in parallel budget -> fall through to CPU 1-UIP CDCL
define internal void @smt_fmt_tmp_path(ptr %buf, ptr %pfx, i64 %plen) {
entry:
  %tdir = alloca [256 x i8], align 1
  %td = call ptr @sys_temp_dir(ptr %tdir, i64 256)
  %tdlen = call i64 @rt_strlen(ptr %td)
  call ptr @rt_memcpy(ptr %buf, ptr %td, i64 %tdlen)
  %slp = getelementptr inbounds i8, ptr %buf, i64 %tdlen
  store i8 47, ptr %slp, align 1
  %o1 = add i64 %tdlen, 1
  %pp = getelementptr inbounds i8, ptr %buf, i64 %o1
  call ptr @rt_memcpy(ptr %pp, ptr %pfx, i64 %plen)
  %o2 = add i64 %o1, %plen
  %us = call i64 @sys_time_us()
  %seq = atomicrmw add ptr @g_smt_tmp_seq, i64 1 monotonic, align 8
  %pi = ptrtoint ptr %buf to i64
  %h0 = xor i64 %us, -3750763034362895579
  %h1 = mul i64 %h0, 1099511628211
  %h2 = xor i64 %h1, %seq
  %h3 = mul i64 %h2, 1099511628211
  %h4 = xor i64 %h3, %pi
  %h = mul i64 %h4, 1099511628211
  br label %hloop
hloop:
  %i = phi i64 [ 0, %entry ], [ %ni, %hloop ]
  %sub = sub i64 15, %i
  %sh = shl i64 %sub, 2
  %nib0 = lshr i64 %h, %sh
  %nib = and i64 %nib0, 15
  %hp = getelementptr inbounds [17 x i8], ptr @.smt_hex, i64 0, i64 %nib
  %hc = load i8, ptr %hp, align 1
  %off = add i64 %o2, %i
  %dp = getelementptr inbounds i8, ptr %buf, i64 %off
  store i8 %hc, ptr %dp, align 1
  %ni = add i64 %i, 1
  %more = icmp slt i64 %ni, 16
  br i1 %more, label %hloop, label %hdone
hdone:
  %o3 = add i64 %o2, 16
  %ep = getelementptr inbounds i8, ptr %buf, i64 %o3
  call ptr @rt_memcpy(ptr %ep, ptr @.smt_bin_ext, i64 5)
  ret void
}

define internal i32 @smt_gpu_try_solve(ptr %s, ptr %arena) {
entry:
  %cnf_path = alloca [512 x i8], align 1
  %out_path = alloca [512 x i8], align 1
  call void @smt_fmt_tmp_path(ptr %cnf_path, ptr @.smt_cnf_pfx, i64 16)
  call void @smt_fmt_tmp_path(ptr %out_path, ptr @.smt_out_pfx, i64 16)
  %p_u = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 21
  %u0 = load i32, ptr %p_u, align 4
  %is_bad = icmp ne i32 %u0, 0
  br i1 %is_bad, label %ret_unsat, label %do_prop0

do_prop0:
  %cf0 = call i32 @cdcl_propagate(ptr %s)
  %has_cf = icmp sge i32 %cf0, 0
  br i1 %has_cf, label %ret_unsat, label %prep_cnf

prep_cnf:
  %p_nv = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %p_nc = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 16
  %nc = load i32, ptr %p_nc, align 4
  %p_cu = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 14
  %cu = load i32, ptr %p_cu, align 4
  %p_cd = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 13
  %cd = load ptr, ptr %p_cd, align 8
  %p_vals = getelementptr inbounds %Cdcl, ptr %s, i32 0, i32 3
  %vals = load ptr, ptr %p_vals, align 8

  ; cnf_len = 3 + cu; total_ints = cnf_len + (nv + 1)
  %cnf_len = add i32 %cu, 3
  %nv1 = add i32 %nv, 1
  %tot_ints = add i32 %cnf_len, %nv1
  %tot_64 = sext i32 %tot_ints to i64
  %tot_bytes = shl i64 %tot_64, 2
  %buf = call ptr @arena_alloc(ptr %arena, i64 %tot_bytes)

  store i32 %nv, ptr %buf, align 4
  %b1 = getelementptr inbounds i32, ptr %buf, i64 1
  store i32 %nc, ptr %b1, align 4
  %b2 = getelementptr inbounds i32, ptr %buf, i64 2
  store i32 %cnf_len, ptr %b2, align 4
  %b3 = getelementptr inbounds i32, ptr %buf, i64 3
  %cu64 = sext i32 %cu to i64
  %cu_bytes = shl i64 %cu64, 2
  call ptr @rt_memcpy(ptr %b3, ptr %cd, i64 %cu_bytes)

  ; Copy fixed[0..nv] (i8 -> i32: -1=unassigned, 0=false, 1=true)
  %clen64 = sext i32 %cnf_len to i64
  %fix_dst = getelementptr inbounds i32, ptr %buf, i64 %clen64
  br label %fix_loop
fix_loop:
  %fi = phi i32 [ 0, %prep_cnf ], [ %nfi, %fix_step ]
  %fd = icmp sgt i32 %fi, %nv
  br i1 %fd, label %write_cnf, label %fix_step
fix_step:
  %fi64 = sext i32 %fi to i64
  %vp = getelementptr inbounds i8, ptr %vals, i64 %fi64
  %v8 = load i8, ptr %vp, align 1
  ; cdcl->vals: 1=TRUE, -1=FALSE, 0=UNASSIGNED -> GPU fixed[]: 1=TRUE, 0=FALSE, -1=UNASSIGNED
  %is_t8 = icmp eq i8 %v8, 1
  %is_f8 = icmp eq i8 %v8, -1
  %v32_f = select i1 %is_f8, i32 0, i32 -1
  %v32 = select i1 %is_t8, i32 1, i32 %v32_f
  %fp = getelementptr inbounds i32, ptr %fix_dst, i64 %fi64
  store i32 %v32, ptr %fp, align 4
  %nfi = add i32 %fi, 1
  br label %fix_loop

write_cnf:
  %wr = call i64 @io_write_file(ptr %cnf_path, ptr %buf, i64 %tot_bytes)
  %wr_ok = icmp sge i64 %wr, 0
  br i1 %wr_ok, label %launch_gpu, label %ret_handoff

launch_gpu:
  %argv = alloca [6 x ptr], align 8
  %a0 = getelementptr inbounds [6 x ptr], ptr %argv, i64 0, i64 0
  %a1 = getelementptr inbounds [6 x ptr], ptr %argv, i64 0, i64 1
  %a2 = getelementptr inbounds [6 x ptr], ptr %argv, i64 0, i64 2
  %a3 = getelementptr inbounds [6 x ptr], ptr %argv, i64 0, i64 3
  %a4 = getelementptr inbounds [6 x ptr], ptr %argv, i64 0, i64 4
  %a5 = getelementptr inbounds [6 x ptr], ptr %argv, i64 0, i64 5
  store ptr @.smt_gpu_runner, ptr %a0, align 8
  store ptr @.smt_gpu_flag,   ptr %a1, align 8
  store ptr @.smt_gpu_mlir,   ptr %a2, align 8
  store ptr %cnf_path,        ptr %a3, align 8
  store ptr %out_path,        ptr %a4, align 8
  store ptr null,             ptr %a5, align 8
  call void @io_flush_all()
  %vk_av = call i32 @gpu_vk_available()
  %vk_ok = icmp ne i32 %vk_av, 0
  br i1 %vk_ok, label %gpu_inproc, label %gpu_fork_exec

gpu_inproc:
  %gr_ec = call i32 @gpu_runner_main(i32 5, ptr %argv)
  call void @io_flush_all()
  %gr_ok = icmp eq i32 %gr_ec, 0
  br i1 %gr_ok, label %read_out, label %ret_handoff

gpu_fork_exec:
  %pid = call i32 @sys_fork()
  %is_ch = icmp eq i32 %pid, 0
  br i1 %is_ch, label %gpu_ch, label %gpu_pa

gpu_ch:
  %envp = call ptr @sys_get_envp()
  call i64 @sys_execve(ptr @.smt_gpu_runner, ptr %argv, ptr %envp)
  call void @sys_exit(i32 127)
  unreachable

gpu_pa:
  %bad_f = icmp slt i32 %pid, 0
  br i1 %bad_f, label %ret_handoff, label %gpu_wt
gpu_wt:
  %wst = alloca i32, align 4
  store i32 0, ptr %wst, align 4
  call i32 @sys_wait4(i32 %pid, ptr %wst)
  %wsv = load i32, ptr %wst, align 4
  %wsh = lshr i32 %wsv, 8
  %wec = and i32 %wsh, 255
  %ok_ec = icmp eq i32 %wec, 0
  br i1 %ok_ec, label %read_out, label %ret_handoff

read_out:
  %olen_p = alloca i64, align 8
  store i64 0, ptr %olen_p, align 8
  %obuf = call ptr @io_read_file(ptr %arena, ptr %out_path, ptr %olen_p)
  %has_o = icmp ne ptr %obuf, null
  br i1 %has_o, label %chk_sat, label %ret_handoff

chk_sat:
  %sflag = load i32, ptr %obuf, align 4
  %got_sat = icmp ne i32 %sflag, 0
  br i1 %got_sat, label %verify_clauses, label %ret_handoff

verify_clauses:
  ; 100% soundness check: verify every clause against GPU witness before accepting!
  br label %vc_loop
vc_loop:
  %pos = phi i32 [ 0, %verify_clauses ], [ %npos, %vc_ok ]
  %vcd = icmp sge i32 %pos, %cu
  br i1 %vcd, label %copy_witness, label %vc_cl
vc_cl:
  %p64 = sext i32 %pos to i64
  %clp = getelementptr inbounds i32, ptr %cd, i64 %p64
  %cl = load i32, ptr %clp, align 4
  %p1 = add i32 %pos, 1
  %npos = add i32 %p1, %cl
  br label %vc_lit
vc_lit:
  %j = phi i32 [ 0, %vc_cl ], [ %nj, %vc_lnext ]
  %jd = icmp sge i32 %j, %cl
  br i1 %jd, label %ret_handoff, label %vc_lbody
vc_lbody:
  %lp_i = add i32 %p1, %j
  %lp64 = sext i32 %lp_i to i64
  %lp = getelementptr inbounds i32, ptr %cd, i64 %lp64
  %lit = load i32, ptr %lp, align 4
  %var = lshr i32 %lit, 1
  %pol = and i32 %lit, 1
  %v64 = zext i32 %var to i64
  %op = getelementptr inbounds i32, ptr %obuf, i64 %v64
  %ov = load i32, ptr %op, align 4
  %want = xor i32 %pol, 1
  %hit = icmp eq i32 %ov, %want
  br i1 %hit, label %vc_ok, label %vc_lnext
vc_lnext:
  %nj = add i32 %j, 1
  br label %vc_lit
vc_ok:
  br label %vc_loop

copy_witness:
  br label %cw_loop
cw_loop:
  %ci = phi i32 [ 1, %copy_witness ], [ %nci, %cw_step ]
  %cwd = icmp sgt i32 %ci, %nv
  br i1 %cwd, label %ret_sat, label %cw_step
cw_step:
  %ci64 = sext i32 %ci to i64
  %op2 = getelementptr inbounds i32, ptr %obuf, i64 %ci64
  %ov2 = load i32, ptr %op2, align 4
  %ov_is_t = icmp ne i32 %ov2, 0
  %ov8 = select i1 %ov_is_t, i8 1, i8 -1
  %vp2 = getelementptr inbounds i8, ptr %vals, i64 %ci64
  store i8 %ov8, ptr %vp2, align 1
  %nci = add i32 %ci, 1
  br label %cw_loop

ret_sat:
  call i32 @sys_unlink(ptr %cnf_path)
  call i32 @sys_unlink(ptr %out_path)
  ret i32 1
ret_unsat:
  ret i32 -1
ret_handoff:
  call i32 @sys_unlink(ptr %cnf_path)
  call i32 @sys_unlink(ptr %out_path)
  ret i32 0
}

; =============================================================================
; PART 3: Exported Entry Point — @smt_run_bmc
; =============================================================================
; Returns:
;   0  = UNSAT up to max_len (no invariant violation found)
;   12 = SAT (invariant violation / counterexample found & printed)
;   -1 = Spec could not be encoded symbolically (caller may fall back to CPU BFS)
define i32 @smt_run_bmc(ptr %mod, ptr %cfg, i64 %max_len, ptr %emit_smt_path, i32 %use_gpu) {
entry:
  %t0_ms = call i64 @sys_time_ms()
  call void @io_println_cstr(ptr @.smt_banner)

  %arena = alloca %Arena, align 8
  call i32 @arena_init(ptr %arena, i64 67108864) ; 64 MB demand-paged arena

  %init_p = alloca ptr, align 8
  %next_p = alloca ptr, align 8
  store ptr null, ptr %init_p, align 8
  store ptr null, ptr %next_p, align 8
  %p_sp_c = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %spec_sym = load i32, ptr %p_sp_c, align 4
  %has_spec = icmp ne i32 %spec_sym, 0
  br i1 %has_spec, label %res_spec, label %res_init_next

res_spec:
  %r_sp = call i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %init_p, ptr %next_p)
  br label %res_done

res_init_next:
  %p_isym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %isym_c = load i32, ptr %p_isym, align 4
  %iop_c = call ptr @module_find_op(ptr %mod, i32 %isym_c)
  %has_io = icmp ne ptr %iop_c, null
  br i1 %has_io, label %set_io, label %chk_nx_c
set_io:
  %p_iob_c = getelementptr inbounds %AstNode, ptr %iop_c, i32 0, i32 5
  %iob_c = load ptr, ptr %p_iob_c, align 8
  store ptr %iob_c, ptr %init_p, align 8
  br label %chk_nx_c
chk_nx_c:
  %p_nsym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %nsym_c = load i32, ptr %p_nsym, align 4
  %nop_c = call ptr @module_find_op(ptr %mod, i32 %nsym_c)
  %has_no = icmp ne ptr %nop_c, null
  br i1 %has_no, label %set_no, label %res_done
set_no:
  %p_nob_c = getelementptr inbounds %AstNode, ptr %nop_c, i32 0, i32 5
  %nob_c = load ptr, ptr %p_nob_c, align 8
  store ptr %nob_c, ptr %next_p, align 8
  br label %res_done

res_done:
  %init_node = load ptr, ptr %init_p, align 8
  %next_node = load ptr, ptr %next_p, align 8
  %has_init = icmp ne ptr %init_node, null
  br i1 %has_init, label %setup_ctx, label %fail_nospec

fail_nospec:
  call void @io_print_cstr(ptr @.smt_err_nospec)
  call void @io_flush_all()
  call void @arena_destroy(ptr %arena)
  ret i32 -1

setup_ctx:
  %ctx = alloca %SmtCtx, align 8
  call ptr @rt_memset(ptr %ctx, i8 0, i64 144)
  store ptr %arena, ptr %ctx, align 8
  %p_cm = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 2
  store ptr %mod, ptr %p_cm, align 8
  %p_cc = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 3
  store ptr %cfg, ptr %p_cc, align 8

  %ev = alloca %Env, align 8
  call ptr @rt_memset(ptr %ev, i8 0, i64 48)
  store ptr %mod, ptr %ev, align 8
  %p_cev = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 4
  store ptr %ev, ptr %p_cev, align 8

  %p_mnv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nvars = load i32, ptr %p_mnv, align 4
  %p_cnv = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 5
  store i32 %nvars, ptr %p_cnv, align 4

  %nv64 = sext i32 %nvars to i64
  %vbytes = mul i64 %nv64, 64
  %vinfo_arr = call ptr @arena_alloc(ptr %arena, i64 %vbytes)
  call ptr @rt_memset(ptr %vinfo_arr, i8 0, i64 %vbytes)
  %p_cvars = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 6
  store ptr %vinfo_arr, ptr %p_cvars, align 8

  %p_mvsyms = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %mvsyms = load ptr, ptr %p_mvsyms, align 8

  ; Initialize each SmtVarInfo
  br label %init_vi_loop
init_vi_loop:
  %i = phi i32 [ 0, %setup_ctx ], [ %ni, %init_vi_step ]
  %id = icmp sge i32 %i, %nvars
  br i1 %id, label %infer_doms, label %init_vi_step
init_vi_step:
  %i64 = sext i32 %i to i64
  %vsp = getelementptr inbounds i32, ptr %mvsyms, i64 %i64
  %vsym = load i32, ptr %vsp, align 4
  %vi = getelementptr inbounds %SmtVarInfo, ptr %vinfo_arr, i64 %i64
  store i32 %vsym, ptr %vi, align 4
  %p_al = getelementptr inbounds %SmtVarInfo, ptr %vi, i32 0, i32 2
  store i32 1, ptr %p_al, align 4
  %darr = call ptr @arena_alloc(ptr %arena, i64 2048) ; up to 256 vals/var
  %p_dv = getelementptr inbounds %SmtVarInfo, ptr %vi, i32 0, i32 6
  store ptr %darr, ptr %p_dv, align 8
  %ni = add i32 %i, 1
  br label %init_vi_loop

infer_doms:
  call void @smt_infer_init_conj(ptr %ctx, ptr %init_node)
  ; Also inspect invariants (e.g. TypeOK == small \in 0..3 /\ big \in 0..5) for finite domains
  %p_ci_d = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %ci_d = load ptr, ptr %p_ci_d, align 8
  %p_ni_d = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %ni_d = load i64, ptr %p_ni_d, align 8
  br label %inv_dom_loop
inv_dom_loop:
  %idi = phi i64 [ 0, %infer_doms ], [ %nidi, %inv_dom_next ]
  %idd = icmp sge i64 %idi, %ni_d
  br i1 %idd, label %inv_dom_done, label %inv_dom_step
inv_dom_step:
  %idsp = getelementptr inbounds i32, ptr %ci_d, i64 %idi
  %idsym = load i32, ptr %idsp, align 4
  %idop = call ptr @module_find_op(ptr %mod, i32 %idsym)
  %has_idop = icmp ne ptr %idop, null
  br i1 %has_idop, label %inv_dom_scan, label %inv_dom_next
inv_dom_scan:
  %p_idob = getelementptr inbounds %AstNode, ptr %idop, i32 0, i32 5
  %idob = load ptr, ptr %p_idob, align 8
  call void @smt_infer_init_conj(ptr %ctx, ptr %idob)
  call void @smt_collect_next_vals(ptr %ctx, ptr %idob, i32 0)
  br label %inv_dom_next
inv_dom_next:
  %nidi = add i64 %idi, 1
  br label %inv_dom_loop
inv_dom_done:
  call void @smt_collect_next_vals(ptr %ctx, ptr %next_node, i32 0)
  ; Close integer scalar domains over [min_v..max_v] when max_v - min_v <= 64
  br label %cls_var_loop
cls_var_loop:
  %cvi = phi i32 [ 0, %inv_dom_done ], [ %ncvi, %cls_var_next ]
  %cvd = icmp sge i32 %cvi, %nvars
  br i1 %cvd, label %cls_done, label %cls_var_body
cls_var_body:
  %cvi64 = sext i32 %cvi to i64
  %cvinfo = getelementptr inbounds %SmtVarInfo, ptr %vinfo_arr, i64 %cvi64
  %p_cvk = getelementptr inbounds %SmtVarInfo, ptr %cvinfo, i32 0, i32 1
  %cvk = load i32, ptr %p_cvk, align 4
  %cv_is_sc = icmp eq i32 %cvk, 0
  %p_cdl = getelementptr inbounds %SmtVarInfo, ptr %cvinfo, i32 0, i32 3
  %cdl = load i32, ptr %p_cdl, align 4
  %cv_ge2 = icmp sge i32 %cdl, 2
  %cv_try = and i1 %cv_is_sc, %cv_ge2
  br i1 %cv_try, label %cls_scan_init, label %cls_var_next
cls_scan_init:
  %p_cdv = getelementptr inbounds %SmtVarInfo, ptr %cvinfo, i32 0, i32 6
  %cdv = load ptr, ptr %p_cdv, align 8
  %cdl64 = sext i32 %cdl to i64
  br label %cls_scan_l
cls_scan_l:
  %csi = phi i64 [ 0, %cls_scan_init ], [ %ncsi, %cls_scan_ok ]
  %cmin = phi i64 [ 9223372036854775807, %cls_scan_init ], [ %ncmin, %cls_scan_ok ]
  %cmax = phi i64 [ -9223372036854775808, %cls_scan_init ], [ %ncmax, %cls_scan_ok ]
  %csd = icmp sge i64 %csi, %cdl64
  br i1 %csd, label %cls_fill_chk, label %cls_scan_s
cls_scan_s:
  %csep = getelementptr inbounds ptr, ptr %cdv, i64 %csi
  %csel = load ptr, ptr %csep, align 8
  %cs_nn = icmp ne ptr %csel, null
  br i1 %cs_nn, label %cls_scan_tag, label %cls_var_next
cls_scan_tag:
  %cs_tag = load i32, ptr %csel, align 4
  %cs_int = icmp eq i32 %cs_tag, 1
  br i1 %cs_int, label %cls_scan_ok, label %cls_var_next
cls_scan_ok:
  %p_csiv = getelementptr inbounds %Val, ptr %csel, i32 0, i32 3
  %csiv = load i64, ptr %p_csiv, align 8
  %is_lt = icmp slt i64 %csiv, %cmin
  %ncmin = select i1 %is_lt, i64 %csiv, i64 %cmin
  %is_gt = icmp sgt i64 %csiv, %cmax
  %ncmax = select i1 %is_gt, i64 %csiv, i64 %cmax
  %ncsi = add i64 %csi, 1
  br label %cls_scan_l
cls_fill_chk:
  %cspan = sub i64 %cmax, %cmin
  %cf_ok1 = icmp slt i64 %cmin, %cmax
  %cf_ok2 = icmp sle i64 %cspan, 64
  %cf_ok = and i1 %cf_ok1, %cf_ok2
  br i1 %cf_ok, label %cls_fill_l, label %cls_var_next
cls_fill_l:
  %cfv = phi i64 [ %cmin, %cls_fill_chk ], [ %ncfv, %cls_fill_s ]
  %cfd = icmp sgt i64 %cfv, %cmax
  br i1 %cfd, label %cls_var_next, label %cls_fill_s
cls_fill_s:
  %cfval = call ptr @val_make_int(ptr %arena, i64 %cfv)
  %cfdl0 = load i32, ptr %p_cdl, align 4
  %cfdl1 = call i32 @smt_dom_add(ptr %cdv, i32 %cfdl0, i32 256, ptr %cfval)
  store i32 %cfdl1, ptr %p_cdl, align 4
  %ncfv = add i64 %cfv, 1
  br label %cls_fill_l
cls_var_next:
  %ncvi = add i32 %cvi, 1
  br label %cls_var_loop
cls_done:

  ; Verify all vars have non-empty finite domain & compute total_slots + var_slot_off
  %vso_b = shl i64 %nv64, 2
  %vso = call ptr @arena_alloc(ptr %arena, i64 %vso_b)
  %p_cvso = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 8
  store ptr %vso, ptr %p_cvso, align 8
  br label %chk_dom_loop
chk_dom_loop:
  %di = phi i32 [ 0, %cls_done ], [ %ndi, %chk_dom_ok ]
  %ts = phi i32 [ 0, %cls_done ], [ %nts, %chk_dom_ok ]
  %dd = icmp sge i32 %di, %nvars
  br i1 %dd, label %dom_ready, label %chk_dom_body
chk_dom_body:
  %di64 = sext i32 %di to i64
  %vi_c = getelementptr inbounds %SmtVarInfo, ptr %vinfo_arr, i64 %di64
  %p_dl_c = getelementptr inbounds %SmtVarInfo, ptr %vi_c, i32 0, i32 3
  %dl_c = load i32, ptr %p_dl_c, align 4
  %has_d = icmp sgt i32 %dl_c, 0
  br i1 %has_d, label %chk_dom_ok, label %fail_dom
chk_dom_ok:
  %vsop = getelementptr inbounds i32, ptr %vso, i64 %di64
  store i32 %ts, ptr %vsop, align 4
  %p_al_c = getelementptr inbounds %SmtVarInfo, ptr %vi_c, i32 0, i32 2
  %al_c = load i32, ptr %p_al_c, align 4
  %nts = add i32 %ts, %al_c
  %ndi = add i32 %di, 1
  br label %chk_dom_loop

fail_dom:
  call void @io_print_cstr(ptr @.smt_err_dom)
  call void @io_flush_all()
  call void @arena_destroy(ptr %arena)
  ret i32 -1

dom_ready:
  %p_cts = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 9
  store i32 %ts, ptr %p_cts, align 4
  ; Allocate local binding tables
  %ls = call ptr @arena_alloc(ptr %arena, i64 256)
  %lv = call ptr @arena_alloc(ptr %arena, i64 512)
  %lt = call ptr @arena_alloc(ptr %arena, i64 512)
  %p_cls = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 12
  store ptr %ls, ptr %p_cls, align 8
  %p_clv = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 13
  store ptr %lv, ptr %p_clv, align 8
  %p_clt = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 14
  store ptr %lt, ptr %p_clt, align 8

  ; Optional SMT-LIB2 export (--emit-smt)
  %do_emit = icmp ne ptr %emit_smt_path, null
  br i1 %do_emit, label %emit_smt2_file, label %bmc_start

emit_smt2_file:
  %sb = alloca %Buf, align 8
  call i32 @buf_init(ptr %sb, i64 4096)
  call void @buf_push_cstr(ptr %sb, ptr @.smt2_hdr_clean)
  br label %es_loop
es_loop:
  %ei = phi i32 [ 0, %emit_smt2_file ], [ %nei, %es_next ]
  %ed = icmp sge i32 %ei, %nvars
  br i1 %ed, label %es_write, label %es_body
es_body:
  %ei64 = sext i32 %ei to i64
  %evi = getelementptr inbounds %SmtVarInfo, ptr %vinfo_arr, i64 %ei64
  %esym = load i32, ptr %evi, align 4
  %estr = call ptr @intern_get(i32 %esym)
  %p_eal = getelementptr inbounds %SmtVarInfo, ptr %evi, i32 0, i32 2
  %eal = load i32, ptr %p_eal, align 4
  br label %es_sloop
es_sloop:
  %esj = phi i32 [ 0, %es_body ], [ %nesj, %es_sstep ]
  %esjd = icmp sge i32 %esj, %eal
  br i1 %esjd, label %es_next, label %es_sstep
es_sstep:
  call void @buf_push_cstr(ptr %sb, ptr @.smt2_decl1)
  call void @buf_push_cstr(ptr %sb, ptr %estr)
  call void @buf_push_cstr(ptr %sb, ptr @.smt2_us)
  %esj64 = sext i32 %esj to i64
  call void @buf_push_dec(ptr %sb, i64 %esj64)
  call void @buf_push_cstr(ptr %sb, ptr @.smt2_decl2)
  %nesj = add i32 %esj, 1
  br label %es_sloop
es_next:
  %nei = add i32 %ei, 1
  br label %es_loop
es_write:
  call void @buf_push_cstr(ptr %sb, ptr @.smt2_tail)
  %sb_d = load ptr, ptr %sb, align 8
  %p_sbl = getelementptr inbounds %Buf, ptr %sb, i32 0, i32 1
  %sb_l = load i64, ptr %p_sbl, align 8
  %wr = call i64 @io_write_file(ptr %emit_smt_path, ptr %sb_d, i64 %sb_l)
  call void @io_print_cstr(ptr @.smt_emitted)
  call void @io_println_cstr(ptr %emit_smt_path)
  call void @buf_free(ptr %sb)
  br label %bmc_start

bmc_start:
  %p_ninvs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %ninvs = load i64, ptr %p_ninvs, align 8
  %p_invs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %invs = load ptr, ptr %p_invs, align 8
  %max_k32 = trunc i64 %max_len to i32
  %cdcl = alloca %Cdcl, align 8
  %p_ccdcl = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 1
  store ptr %cdcl, ptr %p_ccdcl, align 8

  br label %bmc_loop

bmc_loop:
  %k = phi i32 [ 0, %bmc_start ], [ %nk, %bmc_next ]
  %kdone = icmp sgt i32 %k, %max_k32
  br i1 %kdone, label %bmc_all_unsat, label %bmc_step

bmc_step:
  %step_arena = alloca %Arena, align 8
  call i32 @arena_init(ptr %step_arena, i64 67108864)
  call void @cdcl_init(ptr %cdcl, ptr %step_arena, i32 65536, i32 1048576)

  ; Allocate step_oh[(k+1) * total_slots]
  %k1 = add i32 %k, 1
  %tot_s = mul i32 %k1, %ts
  %tot_s64 = sext i32 %tot_s to i64
  %soh_b = shl i64 %tot_s64, 2
  %soh = call ptr @arena_alloc(ptr %step_arena, i64 %soh_b)
  %p_csoh = getelementptr inbounds %SmtCtx, ptr %ctx, i32 0, i32 7
  store ptr %soh, ptr %p_csoh, align 8

  ; Create one-hot CDCL variables + Exactly-One + AllDifferent for steps t = 0..k
  br label %alloc_t_loop
alloc_t_loop:
  %at = phi i32 [ 0, %bmc_step ], [ %nat, %alloc_t_next ]
  %atd = icmp sgt i32 %at, %k
  br i1 %atd, label %enc_init, label %alloc_v_loop
alloc_v_loop:
  %av = phi i32 [ 0, %alloc_t_loop ], [ %nav, %alloc_v_next ]
  %avd = icmp sge i32 %av, %nvars
  br i1 %avd, label %alloc_t_next, label %alloc_v_body
alloc_v_body:
  %av64 = sext i32 %av to i64
  %avi = getelementptr inbounds %SmtVarInfo, ptr %vinfo_arr, i64 %av64
  %p_aal = getelementptr inbounds %SmtVarInfo, ptr %avi, i32 0, i32 2
  %aal = load i32, ptr %p_aal, align 4
  %p_adl = getelementptr inbounds %SmtVarInfo, ptr %avi, i32 0, i32 3
  %adl = load i32, ptr %p_adl, align 4
  %p_ap = getelementptr inbounds %SmtVarInfo, ptr %avi, i32 0, i32 4
  %aperm = load i32, ptr %p_ap, align 4
  %vso_p = getelementptr inbounds i32, ptr %vso, i64 %av64
  %voff = load i32, ptr %vso_p, align 4
  %t_base = mul i32 %at, %ts
  %vt_base = add i32 %t_base, %voff
  br label %alloc_s_loop
alloc_s_loop:
  %as = phi i32 [ 0, %alloc_v_body ], [ %nas, %alloc_s_next ]
  %first_voh = phi i32 [ 0, %alloc_v_body ], [ %fvoh_next, %alloc_s_next ]
  %asd = icmp sge i32 %as, %aal
  br i1 %asd, label %alloc_v_perm, label %alloc_s_body
alloc_s_body:
  %oh0 = call i32 @cdcl_new_var(ptr %cdcl)
  br label %alloc_d_loop
alloc_d_loop:
  %ad = phi i32 [ 1, %alloc_s_body ], [ %nad, %alloc_d_step ]
  %add_d = icmp sge i32 %ad, %adl
  br i1 %add_d, label %alloc_s_eo, label %alloc_d_step
alloc_d_step:
  %dv_id = call i32 @cdcl_new_var(ptr %cdcl)
  %nad = add i32 %ad, 1
  br label %alloc_d_loop
alloc_s_eo:
  call void @cdcl_assert_exactly_one(ptr %cdcl, i32 %oh0, i32 %adl)
  %sidx = add i32 %vt_base, %as
  %sidx64 = sext i32 %sidx to i64
  %sohp = getelementptr inbounds i32, ptr %soh, i64 %sidx64
  store i32 %oh0, ptr %sohp, align 4
  %as0 = icmp eq i32 %as, 0
  %fvoh_next = select i1 %as0, i32 %oh0, i32 %first_voh
  br label %alloc_s_next
alloc_s_next:
  %nas = add i32 %as, 1
  br label %alloc_s_loop
alloc_v_perm:
  %do_perm = icmp ne i32 %aperm, 0
  br i1 %do_perm, label %emit_perm, label %alloc_v_next
emit_perm:
  call void @cdcl_assert_alldiff(ptr %cdcl, i32 %first_voh, i32 %aal, i32 %adl)
  br label %alloc_v_next
alloc_v_next:
  %nav = add i32 %av, 1
  br label %alloc_v_loop
alloc_t_next:
  %nat = add i32 %at, 1
  br label %alloc_t_loop

enc_init:
  %init_lit = call i32 @smt_enc_bool(ptr %ctx, ptr %init_node, i32 0)
  call void @cdcl_add_unit(ptr %cdcl, i32 %init_lit)

  ; Encode Next(t, t+1) for t = 0 .. k-1
  br label %enc_next_loop
enc_next_loop:
  %nt_i = phi i32 [ 0, %enc_init ], [ %nnt_i, %enc_next_step ]
  %ntd = icmp sge i32 %nt_i, %k
  br i1 %ntd, label %enc_inv, label %enc_next_step
enc_next_step:
  %nl = call i32 @smt_enc_bool(ptr %ctx, ptr %next_node, i32 %nt_i)
  call void @cdcl_add_unit(ptr %cdcl, i32 %nl)
  %nnt_i = add i32 %nt_i, 1
  br label %enc_next_loop

enc_inv:
  ; Assert ~(Inv_0(k) /\ Inv_1(k) /\ ...) and record each inv's literal for accurate reporting
  %has_invs = icmp sgt i64 %ninvs, 0
  br i1 %has_invs, label %inv_alloc, label %bmc_next_clean
inv_alloc:
  %il_bytes = shl i64 %ninvs, 2
  %inv_lits = call ptr @arena_alloc(ptr %step_arena, i64 %il_bytes)
  br label %inv_loop
inv_loop:
  %ii = phi i64 [ 0, %inv_alloc ], [ %nii, %inv_join ]
  %iacc = phi i32 [ 2, %inv_alloc ], [ %niacc, %inv_join ]
  %id_l = icmp sge i64 %ii, %ninvs
  br i1 %id_l, label %assert_not_inv, label %inv_step
inv_step:
  %isp = getelementptr inbounds i32, ptr %invs, i64 %ii
  %isym = load i32, ptr %isp, align 4
  %iop = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_iop = icmp ne ptr %iop, null
  br i1 %has_iop, label %inv_enc, label %inv_skip
inv_enc:
  %p_iob = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %iob = load ptr, ptr %p_iob, align 8
  %il = call i32 @smt_enc_bool(ptr %ctx, ptr %iob, i32 %k)
  %ilp = getelementptr inbounds i32, ptr %inv_lits, i64 %ii
  store i32 %il, ptr %ilp, align 4
  %comb_i = call i32 @cdcl_mk_and(ptr %cdcl, i32 %iacc, i32 %il)
  br label %inv_join
inv_skip:
  %ilp_s = getelementptr inbounds i32, ptr %inv_lits, i64 %ii
  store i32 2, ptr %ilp_s, align 4
  br label %inv_join
inv_join:
  %niacc = phi i32 [ %comb_i, %inv_enc ], [ %iacc, %inv_skip ]
  %nii = add i64 %ii, 1
  br label %inv_loop

assert_not_inv:
  %ninv = xor i32 %iacc, 1
  call void @cdcl_add_unit(ptr %cdcl, i32 %ninv)
  %try_g = icmp ne i32 %use_gpu, 0
  br i1 %try_g, label %do_gpu_solve, label %do_cpu_solve

do_gpu_solve:
  %gr = call i32 @smt_gpu_try_solve(ptr %cdcl, ptr %step_arena)
  %g_sat = icmp eq i32 %gr, 1
  br i1 %g_sat, label %on_sat, label %chk_g_unsat
chk_g_unsat:
  %g_un = icmp slt i32 %gr, 0
  br i1 %g_un, label %bmc_next_clean, label %do_cpu_solve

do_cpu_solve:
  %sat = call i32 @cdcl_solve(ptr %cdcl)
  %is_sat = icmp ne i32 %sat, 0
  br i1 %is_sat, label %on_sat, label %bmc_next_clean

on_sat:
  %t1_ms = call i64 @sys_time_ms()
  %dt_s = sub i64 %t1_ms, %t0_ms
  ; Find which invariant in invs[0..ninvs-1] is FALSE in the satisfying model
  br label %find_viol
find_viol:
  %fvi = phi i64 [ 0, %on_sat ], [ %nfvi, %fv_next ]
  %fvd = icmp sge i64 %fvi, %ninvs
  br i1 %fvd, label %fv_default, label %fv_body
fv_body:
  %fvlp = getelementptr inbounds i32, ptr %inv_lits, i64 %fvi
  %fvlit = load i32, ptr %fvlp, align 4
  %fvv = call i32 @cdcl_lit_val(ptr %cdcl, i32 %fvlit)
  %is_viol = icmp eq i32 %fvv, -1
  br i1 %is_viol, label %fv_hit, label %fv_next
fv_next:
  %nfvi = add i64 %fvi, 1
  br label %find_viol
fv_hit:
  %fv_sp = getelementptr inbounds i32, ptr %invs, i64 %fvi
  %vsym_hit = load i32, ptr %fv_sp, align 4
  br label %fv_print
fv_default:
  %inv0_sym = load i32, ptr %invs, align 4
  br label %fv_print
fv_print:
  %viol_sym = phi i32 [ %vsym_hit, %fv_hit ], [ %inv0_sym, %fv_default ]
  %inv0_str = call ptr @intern_get(i32 %viol_sym)
  call void @smt_print_trace(ptr %ctx, i32 %k, ptr %inv0_str)
  call void @smt_print_stats(ptr %cdcl, i64 %dt_s)
  call void @io_flush_all()
  call void @arena_destroy(ptr %step_arena)
  call void @arena_destroy(ptr %arena)
  ret i32 12

bmc_next_clean:
  call void @arena_destroy(ptr %step_arena)
  br label %bmc_next

bmc_next:
  %nk = add i32 %k, 1
  br label %bmc_loop

bmc_all_unsat:
  %t2_ms = call i64 @sys_time_ms()
  %dt_u = sub i64 %t2_ms, %t0_ms
  call void @io_println_cstr(ptr @.smt_unsat_msg)
  call void @io_print_cstr(ptr @.smt_len_msg)
  call void @io_print_i64(i64 %max_len)
  call void @io_print_cstr(ptr @.smt_nl)
  call void @smt_print_stats(ptr %cdcl, i64 %dt_u)
  call void @io_flush_all()
  call void @arena_destroy(ptr %arena)
  ret i32 0
}

define internal void @smt_print_stats(ptr %cdcl, i64 %dt_ms) {
entry:
  %p_nv = getelementptr inbounds %Cdcl, ptr %cdcl, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %p_nc = getelementptr inbounds %Cdcl, ptr %cdcl, i32 0, i32 25
  %nc = load i32, ptr %p_nc, align 4
  %nc64 = sext i32 %nc to i64
  %p_cf = getelementptr inbounds %Cdcl, ptr %cdcl, i32 0, i32 22
  %cf = load i64, ptr %p_cf, align 8
  call void @io_print_cstr(ptr @.smt_stats_1)
  call void @io_print_i64(i64 %nv64)
  call void @io_print_cstr(ptr @.smt_stats_v)
  call void @io_print_i64(i64 %nc64)
  call void @io_print_cstr(ptr @.smt_stats_c)
  call void @io_print_i64(i64 %cf)
  call void @io_print_cstr(ptr @.smt_stats_cf)
  call void @io_print_i64(i64 %dt_ms)
  call void @io_println_cstr(ptr @.smt_stats_ms)
  ret void
}
