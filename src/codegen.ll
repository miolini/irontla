; =============================================================================
; IronTLA AOT Spec-to-LLVM-IR Compiler (src/codegen.ll) - Pure no_std LLVM IR
; =============================================================================
; Exports:
;   i32 @codegen_emit_ll(ptr %arena, ptr %mod, ptr %cfg, ptr %out_path)
;
; Emits a standalone, compilable LLVM IR (.ll) module specialized for the
; loaded TLA+ specification:
;   - Constant-folded module & config metadata globals + @aot_spec_info
;   - Directly AOT-compiled native LLVM IR invariant checkers (@aot_check_inv_N)
;     for integer/boolean/interval predicates reading %State.vals[var_idx] directly
;   - @aot_check_invariants, @aot_init, @aot_next hooks
; Written directly via raw macOS syscalls (@sys_open / @sys_write / @sys_close).
; =============================================================================

; Target-independent 64-bit LLVM IR (datalayout & triple come from runtime/sys_<target>.ll)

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

; Internal codegen emitter state
; 0: out (%Buf)
; 1: mod (ptr)
; 2: next_reg (i64)
%CgState = type { %Buf, ptr, i64 }

; Runtime & parser declarations
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare i64  @rt_strlen(ptr)
declare ptr  @intern_get_str(i32, ptr)
declare ptr  @module_find_op(ptr, i32)
declare i32  @module_find_var(ptr, i32)
declare i32  @module_find_const(ptr, i32)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_nl(i32)

; String templates for emitted LLVM IR
@.s_banner1  = private unnamed_addr constant [61 x i8] c"; ==========================================================\0A"
@.s_banner2  = private unnamed_addr constant [40 x i8] c"; IronTLA AOT-Compiled TLA+ Module: \00\00\00\00"
@.s_nl       = private unnamed_addr constant [2 x i8]  c"\0A\00"
@.s_hdr_types = private unnamed_addr constant [532 x i8] c"; Target-independent 64-bit LLVM IR\0A\0A%Arena     = type { ptr, i64, i64 }\0A%Val       = type { i32, i32, i64, i64, i64, ptr }\0A%State     = type { ptr, i32, i32, i64, i64 }\0A%StateList = type { ptr, i64, i64 }\0A%Module    = type { i32, i32, ptr, i32, i32, ptr, ptr, ptr, ptr, i64, ptr, i64, ptr, i64 }\0A%Config    = type { i32, i32, i32, i32, ptr, i64, ptr, i64, ptr, i64, ptr, i64, i64, i32, i32 }\0A\0Adeclare i32 @eval_init(ptr, ptr, ptr, ptr)\0Adeclare i32 @eval_next(ptr, ptr, ptr, ptr, ptr)\0Adeclare i32 @checker_run(ptr, ptr, ptr, ptr)\0A\0A\00"

@.s_g_mod_p1 = private unnamed_addr constant [32 x i8] c"@AOT_MOD_NAME = constant [\00\00\00\00\00\00"
@.s_g_arr_x  = private unnamed_addr constant [10 x i8] c" x i8] c\22\00"
@.s_g_end_s  = private unnamed_addr constant [6 x i8]  c"\5C00\22\0A\00"
@.s_g_nvars  = private unnamed_addr constant [30 x i8] c"@AOT_NUM_VARS = constant i32 \00"
@.s_g_ncsts  = private unnamed_addr constant [32 x i8] c"@AOT_NUM_CONSTS = constant i32 \00"
@.s_g_nops   = private unnamed_addr constant [29 x i8] c"@AOT_NUM_OPS = constant i64 \00"
@.s_g_ninvs  = private unnamed_addr constant [30 x i8] c"@AOT_NUM_INVS = constant i64 \00"
@.s_g_chkdl  = private unnamed_addr constant [36 x i8] c"@AOT_CHECK_DEADLOCK = constant i32 \00"
@.s_g_var_p1 = private unnamed_addr constant [10 x i8] c"@AOT_VAR_\00"
@.s_g_var_p2 = private unnamed_addr constant [14 x i8] c" = constant [\00"

@.s_spec_info = private unnamed_addr constant [361 x i8] c"\0Adefine i32 @aot_spec_info(ptr %out_vars, ptr %out_consts, ptr %out_invs) #0 {\0Aentry:\0A  %nv = load i32, ptr @AOT_NUM_VARS, align 4\0A  %nc = load i32, ptr @AOT_NUM_CONSTS, align 4\0A  %ni = load i64, ptr @AOT_NUM_INVS, align 8\0A  store i32 %nv, ptr %out_vars, align 4\0A  store i32 %nc, ptr %out_consts, align 4\0A  store i64 %ni, ptr %out_invs, align 8\0A  ret i32 0\0A}\0A\0A\00"

@.s_hooks = private unnamed_addr constant [389 x i8] c"define i32 @aot_init(ptr %arena, ptr %mod, ptr %init_node, ptr %out_list) #0 {\0Aentry:\0A  %rc = call i32 @eval_init(ptr %arena, ptr %mod, ptr %init_node, ptr %out_list)\0A  ret i32 %rc\0A}\0A\0Adefine i32 @aot_next(ptr %arena, ptr %mod, ptr %cur, ptr %next_node, ptr %out_list) #0 {\0Aentry:\0A  %rc = call i32 @eval_next(ptr %arena, ptr %mod, ptr %cur, ptr %next_node, ptr %out_list)\0A  ret i32 %rc\0A}\0A\0A\00"

@.s_inv_hdr1 = private unnamed_addr constant [26 x i8] c"; AOT Invariant: \00\00\00\00\00\00\00\00\00"
@.s_inv_fn1  = private unnamed_addr constant [27 x i8] c"define i32 @aot_check_inv_\00"
@.s_inv_fn2  = private unnamed_addr constant [129 x i8] c"(ptr %st) #0 {\0Aentry:\0A  %p_vals = getelementptr inbounds %State, ptr %st, i32 0, i32 0\0A  %vals = load ptr, ptr %p_vals, align 8\0A\00"
@.s_inv_ret1 = private unnamed_addr constant [18 x i8] c"  %res = zext i1 \00"
@.s_inv_ret2 = private unnamed_addr constant [27 x i8] c" to i32\0A  ret i32 %res\0A}\0A\0A\00"
@.s_inv_fb   = private unnamed_addr constant [39 x i8] c"(ptr %st) #0 {\0Aentry:\0A  ret i32 -1\0A}\0A\0A\00"

@.s_all_inv1 = private unnamed_addr constant [55 x i8] c"define i32 @aot_check_invariants(ptr %st) #0 {\0Aentry:\0A\00"
@.s_all_c1   = private unnamed_addr constant [15 x i8] c"  %r\00\00\00\00\00\00\00\00\00\00\00"
@.s_all_c2   = private unnamed_addr constant [28 x i8] c" = call i32 @aot_check_inv_\00"
@.s_all_c3   = private unnamed_addr constant [15 x i8] c"(ptr %st)\0A  %f\00"
@.s_all_c4   = private unnamed_addr constant [16 x i8] c" = icmp eq i32 \00"
@.s_all_c5   = private unnamed_addr constant [15 x i8] c", 0\0A  br i1 %f\00"
@.s_all_c6   = private unnamed_addr constant [15 x i8] c", label %fail_\00"
@.s_all_c7   = private unnamed_addr constant [15 x i8] c", label %next_\00"
@.s_all_f1   = private unnamed_addr constant [6 x i8]  c"fail_\00"
@.s_all_f2   = private unnamed_addr constant [13 x i8] c":\0A  ret i32 \00"
@.s_all_n1   = private unnamed_addr constant [6 x i8]  c"next_\00"
@.s_all_n2   = private unnamed_addr constant [3 x i8]  c":\0A\00"
@.s_all_r     = private unnamed_addr constant [3 x i8]  c"%r\00"
@.s_all_ok   = private unnamed_addr constant [16 x i8] c"  ret i32 0\0A}\0A\0A\00"
@.s_init_n1  = private unnamed_addr constant [56 x i8] c"define i32 @aot_init_native(ptr %out_vals) #0 {\0Aentry:\0A\00"
@.s_init_st1 = private unnamed_addr constant [5 x i8] c"  %s\00"
@.s_init_st2 = private unnamed_addr constant [51 x i8] c" = getelementptr inbounds i64, ptr %out_vals, i64 \00"
@.s_init_st3 = private unnamed_addr constant [14 x i8] c"\0A  store i64 \00"
@.s_init_st4 = private unnamed_addr constant [9 x i8] c", ptr %s\00"
@.s_init_st5 = private unnamed_addr constant [11 x i8] c", align 8\0A\00"
@.s_init_r1  = private unnamed_addr constant [16 x i8] c"  ret i32 1\0A}\0A\0A\00"
@.s_init_fb  = private unnamed_addr constant [72 x i8] c"define i32 @aot_init_native(ptr %out_vals) #0 {\0Aentry:\0A  ret i32 -1\0A}\0A\0A\00"
@.s_next_n1  = private unnamed_addr constant [76 x i8] c"define i32 @aot_next_native(ptr %cur_vals, ptr %out_next_vals) #0 {\0Aentry:\0A\00"
@.s_next_fb  = private unnamed_addr constant [92 x i8] c"define i32 @aot_next_native(ptr %cur_vals, ptr %out_next_vals) #0 {\0Aentry:\0A  ret i32 -1\0A}\0A\0A\00"
@.s_nv_gep   = private unnamed_addr constant [51 x i8] c" = getelementptr inbounds i64, ptr %cur_vals, i64 \00"
@.s_nv_out1  = private unnamed_addr constant [67 x i8] c"  %out_slot = getelementptr inbounds i64, ptr %out_next_vals, i64 \00"
@.s_nv_out2  = private unnamed_addr constant [15 x i8] c"\0A  store i64 %\00"
@.s_nv_out3  = private unnamed_addr constant [41 x i8] c", ptr %out_slot, align 8\0A  ret i32 1\0A}\0A\0A\00"

@.s_attrs    = private unnamed_addr constant [35 x i8] c"attributes #0 = { \22no-builtins\22 }\0A\00"

; IR instruction fragments for expression compiler
@.s_ind      = private unnamed_addr constant [4 x i8]  c"  %\00"
@.s_pct      = private unnamed_addr constant [2 x i8]  c"%\00"
@.s_vslot1   = private unnamed_addr constant [47 x i8] c" = getelementptr inbounds ptr, ptr %vals, i64 \00"
@.s_vload1   = private unnamed_addr constant [19 x i8] c" = load ptr, ptr %\00"
@.s_align8   = private unnamed_addr constant [11 x i8] c", align 8\0A\00"
@.s_vafld1   = private unnamed_addr constant [38 x i8] c" = getelementptr inbounds %Val, ptr %\00"
@.s_vafld2   = private unnamed_addr constant [16 x i8] c", i32 0, i32 3\0A\00"
@.s_i64ld    = private unnamed_addr constant [19 x i8] c" = load i64, ptr %\00"
@.s_i64tr    = private unnamed_addr constant [17 x i8] c" = icmp ne i64 %\00"
@.s_comma0   = private unnamed_addr constant [5 x i8]  c", 0\0A\00"
@.s_add0     = private unnamed_addr constant [15 x i8] c" = add i64 0, \00"
@.s_i1sel    = private unnamed_addr constant [19 x i8] c" = icmp ne i32 0, \00"
@.s_op_add   = private unnamed_addr constant [13 x i8] c" = add i64 %\00"
@.s_op_sub   = private unnamed_addr constant [13 x i8] c" = sub i64 %\00"
@.s_op_mul   = private unnamed_addr constant [13 x i8] c" = mul i64 %\00"
@.s_op_eq    = private unnamed_addr constant [17 x i8] c" = icmp eq i64 %\00"
@.s_op_ne    = private unnamed_addr constant [17 x i8] c" = icmp ne i64 %\00"
@.s_op_slt   = private unnamed_addr constant [18 x i8] c" = icmp slt i64 %\00"
@.s_op_sle   = private unnamed_addr constant [18 x i8] c" = icmp sle i64 %\00"
@.s_op_sgt   = private unnamed_addr constant [18 x i8] c" = icmp sgt i64 %\00"
@.s_op_sge   = private unnamed_addr constant [18 x i8] c" = icmp sge i64 %\00"
@.s_op_and   = private unnamed_addr constant [12 x i8] c" = and i1 %\00"
@.s_op_or    = private unnamed_addr constant [11 x i8] c" = or i1 %\00"
@.s_op_xor   = private unnamed_addr constant [12 x i8] c" = xor i1 %\00"
@.s_op_eq1   = private unnamed_addr constant [16 x i8] c" = icmp eq i1 %\00"
@.s_op_not1  = private unnamed_addr constant [8 x i8]  c", true\0A\00"
@.s_op_neg   = private unnamed_addr constant [16 x i8] c" = sub i64 0, %\00"
@.s_cmpct    = private unnamed_addr constant [4 x i8]  c", %\00"
@.s_sel_i64  = private unnamed_addr constant [15 x i8] c" = select i1 %\00"
@.s_sel_m1   = private unnamed_addr constant [8 x i8]  c", i64 %\00"
@.s_sel_b1   = private unnamed_addr constant [7 x i8]  c", i1 %\00"

@.err_open   = private unnamed_addr constant [32 x i8] c"Error: cannot open AOT out file\00"

; -----------------------------------------------------------------------------
; Buffer emission helpers
; -----------------------------------------------------------------------------
define private void @cg_puts(ptr %cg, ptr %s, i64 %n) #0 {
entry:
  %p_buf = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 0
  call i32 @buf_push_bytes(ptr %p_buf, ptr %s, i64 %n)
  ret void
}

define private void @cg_cstr(ptr %cg, ptr %s) #0 {
entry:
  %n = call i64 @rt_strlen(ptr %s)
  call void @cg_puts(ptr %cg, ptr %s, i64 %n)
  ret void
}

define private void @cg_i64(ptr %cg, i64 %val) #0 {
entry:
  %tmp = alloca [32 x i8], align 1
  %is_neg = icmp slt i64 %val, 0
  br i1 %is_neg, label %neg, label %pos
neg:
  %dash = alloca i8, align 1
  store i8 45, ptr %dash, align 1
  call void @cg_puts(ptr %cg, ptr %dash, i64 1)
  %abs = sub i64 0, %val
  br label %conv
pos:
  br label %conv
conv:
  %u0 = phi i64 [ %abs, %neg ], [ %val, %pos ]
  %is_z = icmp eq i64 %u0, 0
  br i1 %is_z, label %zero, label %loop
zero:
  %zc = alloca i8, align 1
  store i8 48, ptr %zc, align 1
  call void @cg_puts(ptr %cg, ptr %zc, i64 1)
  ret void
loop:
  %u = phi i64 [ %u0, %conv ], [ %un, %loop ]
  %idx = phi i64 [ 31, %conv ], [ %idxn, %loop ]
  %rem = urem i64 %u, 10
  %d8 = trunc i64 %rem to i8
  %ch = add i8 %d8, 48
  %p = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx
  store i8 %ch, ptr %p, align 1
  %un = udiv i64 %u, 10
  %idxn = sub i64 %idx, 1
  %more = icmp ne i64 %un, 0
  br i1 %more, label %loop, label %emit
emit:
  %start = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx
  %len = sub i64 32, %idx
  call void @cg_puts(ptr %cg, ptr %start, i64 %len)
  ret void
}

define private i64 @cg_alloc_reg(ptr %cg) #0 {
entry:
  %p_r = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 2
  %r = load i64, ptr %p_r, align 8
  %rn = add i64 %r, 1
  store i64 %rn, ptr %p_r, align 8
  ret i64 %r
}

; Emit `%r = <op> %a, %b\n`
define private i64 @cg_emit_binop(ptr %cg, ptr %op_str, i64 %ra, i64 %rb) #0 {
entry:
  %r = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r)
  call void @cg_cstr(ptr %cg, ptr %op_str)
  call void @cg_i64(ptr %cg, i64 %ra)
  call void @cg_cstr(ptr %cg, ptr @.s_cmpct)
  call void @cg_i64(ptr %cg, i64 %rb)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %r
}

; -----------------------------------------------------------------------------
; Recursive AOT expression compiler for scalar integer (want_bool=0) and
; boolean (want_bool=1) expressions.
; Returns register number >= 1 on success, or -1 if expression uses unsupported
; TLA+ constructs (caller falls back to returning -1 from @aot_check_inv_N).
; -----------------------------------------------------------------------------
define private i64 @cg_compile_i64(ptr %cg, ptr %node) #0 {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %unsup, label %dispatch
dispatch:
  %pk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  switch i32 %k, label %unsup [
    i32 1,  label %k_int
    i32 4,  label %k_ident
    i32 10, label %k_unary
    i32 11, label %k_binary
    i32 14, label %k_if
  ]

k_int:
  %piv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %piv, align 8
  %ri = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %ri)
  call void @cg_cstr(ptr %cg, ptr @.s_add0)
  call void @cg_i64(ptr %cg, i64 %iv)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %ri

k_ident:
  %psym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %psym, align 4
  %p_mod = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  ; 1. State variable?
  %vidx = call i32 @module_find_var(ptr %mod, i32 %sym)
  %is_var = icmp sge i32 %vidx, 0
  br i1 %is_var, label %emit_var, label %chk_const

emit_var:
  %vidx64 = sext i32 %vidx to i64
  %r1 = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r1)
  call void @cg_cstr(ptr %cg, ptr @.s_vslot1)
  call void @cg_i64(ptr %cg, i64 %vidx64)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)

  %r2 = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r2)
  call void @cg_cstr(ptr %cg, ptr @.s_vload1)
  call void @cg_i64(ptr %cg, i64 %r1)
  call void @cg_cstr(ptr %cg, ptr @.s_align8)

  %r3 = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r3)
  call void @cg_cstr(ptr %cg, ptr @.s_vafld1)
  call void @cg_i64(ptr %cg, i64 %r2)
  call void @cg_cstr(ptr %cg, ptr @.s_vafld2)

  %r4 = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r4)
  call void @cg_cstr(ptr %cg, ptr @.s_i64ld)
  call void @cg_i64(ptr %cg, i64 %r3)
  call void @cg_cstr(ptr %cg, ptr @.s_align8)
  ret i64 %r4

chk_const:
  %cidx = call i32 @module_find_const(ptr %mod, i32 %sym)
  %is_cst = icmp sge i32 %cidx, 0
  br i1 %is_cst, label %emit_const, label %chk_op0

emit_const:
  %p_cvals = getelementptr inbounds %Module, ptr %mod, i32 0, i32 6
  %cvals = load ptr, ptr %p_cvals, align 8
  %cv_null = icmp eq ptr %cvals, null
  br i1 %cv_null, label %unsup, label %ld_cval
ld_cval:
  %cidx64 = sext i32 %cidx to i64
  %cslot = getelementptr inbounds ptr, ptr %cvals, i64 %cidx64
  %cv = load ptr, ptr %cslot, align 8
  %c_null = icmp eq ptr %cv, null
  br i1 %c_null, label %unsup, label %chk_cint
chk_cint:
  %ptag = getelementptr inbounds %Val, ptr %cv, i32 0, i32 0
  %tag = load i32, ptr %ptag, align 4
  %is_int = icmp eq i32 %tag, 1 ; VAL_INT
  br i1 %is_int, label %fold_cint, label %unsup
fold_cint:
  %pa = getelementptr inbounds %Val, ptr %cv, i32 0, i32 3
  %ca = load i64, ptr %pa, align 8
  %rc = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %rc)
  call void @cg_cstr(ptr %cg, ptr @.s_add0)
  call void @cg_i64(ptr %cg, i64 %ca)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %rc

chk_op0:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %onull = icmp eq ptr %op, null
  br i1 %onull, label %unsup, label %chk_op0_arity
chk_op0_arity:
  %p_ocnt = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %ocnt = load i64, ptr %p_ocnt, align 8
  %is0 = icmp eq i64 %ocnt, 0
  br i1 %is0, label %inline_op0, label %unsup
inline_op0:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i64 @cg_compile_i64(ptr %cg, ptr %ob)
  ret i64 %ro

k_unary:
  %puop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %puop, align 4
  %is_neg = icmp eq i32 %uop, 2 ; UOP_NEG
  br i1 %is_neg, label %do_neg, label %unsup
do_neg:
  %puc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %puc0, align 8
  %ru = call i64 @cg_compile_i64(ptr %cg, ptr %uc0)
  %ufail = icmp slt i64 %ru, 0
  br i1 %ufail, label %unsup, label %emit_neg
emit_neg:
  %rn = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %rn)
  call void @cg_cstr(ptr %cg, ptr @.s_op_neg)
  call void @cg_i64(ptr %cg, i64 %ru)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %rn

k_binary:
  %pbop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %pbop, align 4
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c0 = load ptr, ptr %pc0, align 8
  %c1 = load ptr, ptr %pc1, align 8
  %ra = call i64 @cg_compile_i64(ptr %cg, ptr %c0)
  %fa = icmp slt i64 %ra, 0
  br i1 %fa, label %unsup, label %bin_rhs
bin_rhs:
  %rb = call i64 @cg_compile_i64(ptr %cg, ptr %c1)
  %fb = icmp slt i64 %rb, 0
  br i1 %fb, label %unsup, label %bin_disp
bin_disp:
  switch i32 %bop, label %unsup [
    i32 11, label %b_add
    i32 12, label %b_sub
    i32 13, label %b_mul
  ]
b_add:
  %radd = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_add, i64 %ra, i64 %rb)
  ret i64 %radd
b_sub:
  %rsub = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %ra, i64 %rb)
  ret i64 %rsub
b_mul:
  %rmul = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_mul, i64 %ra, i64 %rb)
  ret i64 %rmul

k_if:
  %pic0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pic1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %pic2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ic0 = load ptr, ptr %pic0, align 8
  %ic1 = load ptr, ptr %pic1, align 8
  %ic2 = load ptr, ptr %pic2, align 8
  %rcnd = call i64 @cg_compile_i1(ptr %cg, ptr %ic0)
  %fcnd = icmp slt i64 %rcnd, 0
  br i1 %fcnd, label %unsup, label %if_t
if_t:
  %rt = call i64 @cg_compile_i64(ptr %cg, ptr %ic1)
  %ft = icmp slt i64 %rt, 0
  br i1 %ft, label %unsup, label %if_e
if_e:
  %re = call i64 @cg_compile_i64(ptr %cg, ptr %ic2)
  %fe = icmp slt i64 %re, 0
  br i1 %fe, label %unsup, label %if_sel
if_sel:
  %rs = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %rs)
  call void @cg_cstr(ptr %cg, ptr @.s_sel_i64)
  call void @cg_i64(ptr %cg, i64 %rcnd)
  call void @cg_cstr(ptr %cg, ptr @.s_sel_m1)
  call void @cg_i64(ptr %cg, i64 %rt)
  call void @cg_cstr(ptr %cg, ptr @.s_sel_m1)
  call void @cg_i64(ptr %cg, i64 %re)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %rs

unsup:
  ret i64 -1
}

; Compile boolean expression into an `i1` SSA register (returns reg >= 1 or -1)
define private i64 @cg_compile_i1(ptr %cg, ptr %node) #0 {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %unsup, label %dispatch
dispatch:
  %pk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  switch i32 %k, label %unsup [
    i32 2,  label %k_bool
    i32 4,  label %k_ident
    i32 10, label %k_unary
    i32 11, label %k_binary
    i32 12, label %k_and_list
    i32 13, label %k_or_list
    i32 14, label %k_if
  ]

k_bool:
  %piv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %piv, align 8
  %rb = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %rb)
  call void @cg_cstr(ptr %cg, ptr @.s_i1sel)
  call void @cg_i64(ptr %cg, i64 %iv)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %rb

k_ident:
  %psym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %psym, align 4
  %p_mod = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %onull = icmp eq ptr %op, null
  br i1 %onull, label %unsup, label %chk_op0
chk_op0:
  %p_ocnt = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %ocnt = load i64, ptr %p_ocnt, align 8
  %is0 = icmp eq i64 %ocnt, 0
  br i1 %is0, label %in_op, label %unsup
in_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i64 @cg_compile_i1(ptr %cg, ptr %ob)
  ret i64 %ro

k_unary:
  %puop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %puop, align 4
  %is_not = icmp eq i32 %uop, 1 ; UOP_NOT
  br i1 %is_not, label %do_not, label %unsup
do_not:
  %puc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %puc0, align 8
  %ru = call i64 @cg_compile_i1(ptr %cg, ptr %uc0)
  %uf = icmp slt i64 %ru, 0
  br i1 %uf, label %unsup, label %emit_not
emit_not:
  %rn = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %rn)
  call void @cg_cstr(ptr %cg, ptr @.s_op_xor)
  call void @cg_i64(ptr %cg, i64 %ru)
  call void @cg_cstr(ptr %cg, ptr @.s_op_not1)
  ret i64 %rn

k_binary:
  %pbop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %pbop, align 4
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c0 = load ptr, ptr %pc0, align 8
  %c1 = load ptr, ptr %pc1, align 8

  switch i32 %bop, label %unsup [
    i32 1,  label %b_and
    i32 2,  label %b_or
    i32 3,  label %b_imp
    i32 4,  label %b_iff
    i32 5,  label %b_cmp
    i32 6,  label %b_cmp
    i32 7,  label %b_cmp
    i32 8,  label %b_cmp
    i32 9,  label %b_cmp
    i32 10, label %b_cmp
    i32 18, label %b_in
  ]

b_and:
  %la = call i64 @cg_compile_i1(ptr %cg, ptr %c0)
  %fla = icmp slt i64 %la, 0
  br i1 %fla, label %unsup, label %b_and2
b_and2:
  %ra = call i64 @cg_compile_i1(ptr %cg, ptr %c1)
  %fra = icmp slt i64 %ra, 0
  br i1 %fra, label %unsup, label %b_and3
b_and3:
  %rand = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_and, i64 %la, i64 %ra)
  ret i64 %rand

b_or:
  %lo = call i64 @cg_compile_i1(ptr %cg, ptr %c0)
  %flo = icmp slt i64 %lo, 0
  br i1 %flo, label %unsup, label %b_or2
b_or2:
  %ro2 = call i64 @cg_compile_i1(ptr %cg, ptr %c1)
  %fro2 = icmp slt i64 %ro2, 0
  br i1 %fro2, label %unsup, label %b_or3
b_or3:
  %ror = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_or, i64 %lo, i64 %ro2)
  ret i64 %ror

b_imp:
  %li = call i64 @cg_compile_i1(ptr %cg, ptr %c0)
  %fli = icmp slt i64 %li, 0
  br i1 %fli, label %unsup, label %b_imp2
b_imp2:
  %ri2 = call i64 @cg_compile_i1(ptr %cg, ptr %c1)
  %fri2 = icmp slt i64 %ri2, 0
  br i1 %fri2, label %unsup, label %b_imp3
b_imp3:
  %nli = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %nli)
  call void @cg_cstr(ptr %cg, ptr @.s_op_xor)
  call void @cg_i64(ptr %cg, i64 %li)
  call void @cg_cstr(ptr %cg, ptr @.s_op_not1)
  %rimp = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_or, i64 %nli, i64 %ri2)
  ret i64 %rimp

b_iff:
  %lf = call i64 @cg_compile_i1(ptr %cg, ptr %c0)
  %flf = icmp slt i64 %lf, 0
  br i1 %flf, label %unsup, label %b_iff2
b_iff2:
  %rf2 = call i64 @cg_compile_i1(ptr %cg, ptr %c1)
  %frf2 = icmp slt i64 %rf2, 0
  br i1 %frf2, label %unsup, label %b_iff3
b_iff3:
  %riff = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_eq1, i64 %lf, i64 %rf2)
  ret i64 %riff

b_cmp:
  %ca = call i64 @cg_compile_i64(ptr %cg, ptr %c0)
  %fca = icmp slt i64 %ca, 0
  br i1 %fca, label %unsup, label %b_cmp2
b_cmp2:
  %cb = call i64 @cg_compile_i64(ptr %cg, ptr %c1)
  %fcb = icmp slt i64 %cb, 0
  br i1 %fcb, label %unsup, label %b_cmp3
b_cmp3:
  switch i32 %bop, label %unsup [
    i32 5,  label %c_eq
    i32 6,  label %c_ne
    i32 7,  label %c_lt
    i32 8,  label %c_le
    i32 9,  label %c_gt
    i32 10, label %c_ge
  ]
c_eq: %req = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_eq,  i64 %ca, i64 %cb)
      ret i64 %req
c_ne: %rne = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_ne,  i64 %ca, i64 %cb)
      ret i64 %rne
c_lt: %rlt = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_slt, i64 %ca, i64 %cb)
      ret i64 %rlt
c_le: %rle = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sle, i64 %ca, i64 %cb)
      ret i64 %rle
c_gt: %rgt = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sgt, i64 %ca, i64 %cb)
      ret i64 %rgt
c_ge: %rge = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sge, i64 %ca, i64 %cb)
      ret i64 %rge

; Specialize `x \in lo..hi` -> (x >= lo) /\ (x <= hi)
b_in:
  %c1_null = icmp eq ptr %c1, null
  br i1 %c1_null, label %unsup, label %chk_dd
chk_dd:
  %p_rk = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 0
  %p_ro = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 1
  %rk = load i32, ptr %p_rk, align 4
  %ro3 = load i32, ptr %p_ro, align 4
  %is_bin = icmp eq i32 %rk, 11
  %is_dd  = icmp eq i32 %ro3, 17 ; BOP_DOTDOT
  %ok_dd  = and i1 %is_bin, %is_dd
  br i1 %ok_dd, label %compile_dd, label %unsup
compile_dd:
  %rx = call i64 @cg_compile_i64(ptr %cg, ptr %c0)
  %fx = icmp slt i64 %rx, 0
  br i1 %fx, label %unsup, label %dd_lo
dd_lo:
  %p_lo = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 5
  %p_hi = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 6
  %n_lo = load ptr, ptr %p_lo, align 8
  %n_hi = load ptr, ptr %p_hi, align 8
  %rlo = call i64 @cg_compile_i64(ptr %cg, ptr %n_lo)
  %flo2 = icmp slt i64 %rlo, 0
  br i1 %flo2, label %unsup, label %dd_hi
dd_hi:
  %rhi = call i64 @cg_compile_i64(ptr %cg, ptr %n_hi)
  %fhi = icmp slt i64 %rhi, 0
  br i1 %fhi, label %unsup, label %dd_emit
dd_emit:
  %ge_r = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sge, i64 %rx, i64 %rlo)
  %le_r = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sle, i64 %rx, i64 %rhi)
  %in_r = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_and, i64 %ge_r, i64 %le_r)
  ret i64 %in_r

k_and_list:
  %p_ait = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_acn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ait = load ptr, ptr %p_ait, align 8
  %acn = load i64, ptr %p_acn, align 8
  %az = icmp sle i64 %acn, 0
  br i1 %az, label %unsup, label %al_first
al_first:
  %a0 = load ptr, ptr %ait, align 8
  %ra0 = call i64 @cg_compile_i1(ptr %cg, ptr %a0)
  %fa0 = icmp slt i64 %ra0, 0
  br i1 %fa0, label %unsup, label %al_loop
al_loop:
  %ai = phi i64 [ 1, %al_first ], [ %ain, %al_comb ]
  %aacc = phi i64 [ %ra0, %al_first ], [ %anext, %al_comb ]
  %adone = icmp sge i64 %ai, %acn
  br i1 %adone, label %al_ret, label %al_step
al_step:
  %aslot = getelementptr inbounds ptr, ptr %ait, i64 %ai
  %aitem = load ptr, ptr %aslot, align 8
  %rai = call i64 @cg_compile_i1(ptr %cg, ptr %aitem)
  %fai = icmp slt i64 %rai, 0
  br i1 %fai, label %unsup, label %al_comb
al_comb:
  %anext = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_and, i64 %aacc, i64 %rai)
  %ain = add i64 %ai, 1
  br label %al_loop
al_ret:
  ret i64 %aacc

k_or_list:
  %p_oit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_ocn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %oit = load ptr, ptr %p_oit, align 8
  %ocn = load i64, ptr %p_ocn, align 8
  %oz = icmp sle i64 %ocn, 0
  br i1 %oz, label %unsup, label %ol_first
ol_first:
  %o0 = load ptr, ptr %oit, align 8
  %ro0 = call i64 @cg_compile_i1(ptr %cg, ptr %o0)
  %fo0 = icmp slt i64 %ro0, 0
  br i1 %fo0, label %unsup, label %ol_loop
ol_loop:
  %oi = phi i64 [ 1, %ol_first ], [ %oin, %ol_comb ]
  %oacc = phi i64 [ %ro0, %ol_first ], [ %onext, %ol_comb ]
  %odone = icmp sge i64 %oi, %ocn
  br i1 %odone, label %ol_ret, label %ol_step
ol_step:
  %oslot = getelementptr inbounds ptr, ptr %oit, i64 %oi
  %oitem = load ptr, ptr %oslot, align 8
  %roi = call i64 @cg_compile_i1(ptr %cg, ptr %oitem)
  %foi = icmp slt i64 %roi, 0
  br i1 %foi, label %unsup, label %ol_comb
ol_comb:
  %onext = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_or, i64 %oacc, i64 %roi)
  %oin = add i64 %oi, 1
  br label %ol_loop
ol_ret:
  ret i64 %oacc

k_if:
  %pic0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pic1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %pic2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ic0 = load ptr, ptr %pic0, align 8
  %ic1 = load ptr, ptr %pic1, align 8
  %ic2 = load ptr, ptr %pic2, align 8
  %rcnd = call i64 @cg_compile_i1(ptr %cg, ptr %ic0)
  %fcnd = icmp slt i64 %rcnd, 0
  br i1 %fcnd, label %unsup, label %if_t
if_t:
  %rt = call i64 @cg_compile_i1(ptr %cg, ptr %ic1)
  %ft = icmp slt i64 %rt, 0
  br i1 %ft, label %unsup, label %if_e
if_e:
  %re = call i64 @cg_compile_i1(ptr %cg, ptr %ic2)
  %fe = icmp slt i64 %re, 0
  br i1 %fe, label %unsup, label %if_sel
if_sel:
  %rs = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %rs)
  call void @cg_cstr(ptr %cg, ptr @.s_sel_i64)
  call void @cg_i64(ptr %cg, i64 %rcnd)
  call void @cg_cstr(ptr %cg, ptr @.s_sel_b1)
  call void @cg_i64(ptr %cg, i64 %rt)
  call void @cg_cstr(ptr %cg, ptr @.s_sel_b1)
  call void @cg_i64(ptr %cg, i64 %re)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %rs

unsup:
  ret i64 -1
}

; =============================================================================
; Exported: @codegen_emit_ll(ptr %arena, ptr %mod, ptr %cfg, ptr %out_path) -> i32
; Returns 0 on success, non-zero on error.
; =============================================================================
define i32 @codegen_emit_ll(ptr %arena, ptr %mod, ptr %cfg, ptr %out_path) #0 {
entry:
  %cg = alloca %CgState, align 8
  %p_buf = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 0
  %p_mod = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 1
  %p_reg = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 2
  call i32 @buf_init(ptr %p_buf, i64 8192)
  store ptr %mod, ptr %p_mod, align 8
  store i64 1, ptr %p_reg, align 8

  ; Banner + module name
  %p_msym = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %msym = load i32, ptr %p_msym, align 4
  %mlen_p = alloca i64, align 8
  %mstr = call ptr @intern_get_str(i32 %msym, ptr %mlen_p)
  %mlen = load i64, ptr %mlen_p, align 8

  call void @cg_puts(ptr %cg, ptr @.s_banner1, i64 61)
  call void @cg_cstr(ptr %cg, ptr @.s_banner2)
  call void @cg_puts(ptr %cg, ptr %mstr, i64 %mlen)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_puts(ptr %cg, ptr @.s_banner1, i64 61)
  call void @cg_cstr(ptr %cg, ptr @.s_hdr_types)

  ; Metadata globals
  %mlen_p1 = add i64 %mlen, 1
  call void @cg_cstr(ptr %cg, ptr @.s_g_mod_p1)
  call void @cg_i64(ptr %cg, i64 %mlen_p1)
  call void @cg_cstr(ptr %cg, ptr @.s_g_arr_x)
  call void @cg_puts(ptr %cg, ptr %mstr, i64 %mlen)
  call void @cg_cstr(ptr %cg, ptr @.s_g_end_s)

  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %p_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %p_nc = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %p_no = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %nv = load i32, ptr %p_nv, align 4
  %vs = load ptr, ptr %p_vs, align 8
  %nc = load i32, ptr %p_nc, align 4
  %no = load i64, ptr %p_no, align 8
  %nv64 = sext i32 %nv to i64
  %nc64 = sext i32 %nc to i64

  %p_ni = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %p_is = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %p_dl = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %ni = load i64, ptr %p_ni, align 8
  %is = load ptr, ptr %p_is, align 8
  %dl = load i32, ptr %p_dl, align 4
  %dl64 = sext i32 %dl to i64

  call void @cg_cstr(ptr %cg, ptr @.s_g_nvars)
  call void @cg_i64(ptr %cg, i64 %nv64)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_cstr(ptr %cg, ptr @.s_g_ncsts)
  call void @cg_i64(ptr %cg, i64 %nc64)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_cstr(ptr %cg, ptr @.s_g_nops)
  call void @cg_i64(ptr %cg, i64 %no)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_cstr(ptr %cg, ptr @.s_g_ninvs)
  call void @cg_i64(ptr %cg, i64 %ni)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_cstr(ptr %cg, ptr @.s_g_chkdl)
  call void @cg_i64(ptr %cg, i64 %dl64)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)

  ; Emit variable name globals @AOT_VAR_0 .. @AOT_VAR_{nv-1}
  br label %var_loop
var_loop:
  %vi = phi i64 [ 0, %entry ], [ %vin, %var_body ]
  %vdone = icmp sge i64 %vi, %nv64
  br i1 %vdone, label %emit_info, label %var_body
var_body:
  %vslot = getelementptr inbounds i32, ptr %vs, i64 %vi
  %vsym = load i32, ptr %vslot, align 4
  %vlen_p = alloca i64, align 8
  %vstr = call ptr @intern_get_str(i32 %vsym, ptr %vlen_p)
  %vlen = load i64, ptr %vlen_p, align 8
  %vlen_p1 = add i64 %vlen, 1
  call void @cg_cstr(ptr %cg, ptr @.s_g_var_p1)
  call void @cg_i64(ptr %cg, i64 %vi)
  call void @cg_cstr(ptr %cg, ptr @.s_g_var_p2)
  call void @cg_i64(ptr %cg, i64 %vlen_p1)
  call void @cg_cstr(ptr %cg, ptr @.s_g_arr_x)
  call void @cg_puts(ptr %cg, ptr %vstr, i64 %vlen)
  call void @cg_cstr(ptr %cg, ptr @.s_g_end_s)
  %vin = add i64 %vi, 1
  br label %var_loop

emit_info:
  call void @cg_cstr(ptr %cg, ptr @.s_spec_info)
  call void @cg_cstr(ptr %cg, ptr @.s_hooks)

  ; Emit specialized @aot_check_inv_<i>(ptr %st) -> i32 (1=pass, 0=violated, -1=delegate)
  br label %inv_loop
inv_loop:
  %ii = phi i64 [ 0, %emit_info ], [ %iin, %inv_next ]
  %idone = icmp sge i64 %ii, %ni
  br i1 %idone, label %emit_all_invs, label %inv_body

inv_body:
  %islot = getelementptr inbounds i32, ptr %is, i64 %ii
  %isym = load i32, ptr %islot, align 4
  %ilen_p = alloca i64, align 8
  %istr = call ptr @intern_get_str(i32 %isym, ptr %ilen_p)
  %ilen = load i64, ptr %ilen_p, align 8

  call void @cg_cstr(ptr %cg, ptr @.s_inv_hdr1)
  call void @cg_puts(ptr %cg, ptr %istr, i64 %ilen)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)

  ; Save buffer length so we can roll back if expression isn't scalar-compilable
  %p_blen = getelementptr inbounds %Buf, ptr %p_buf, i32 0, i32 1
  %saved_len = load i64, ptr %p_blen, align 8
  store i64 1, ptr %p_reg, align 8

  call void @cg_cstr(ptr %cg, ptr @.s_inv_fn1)
  call void @cg_i64(ptr %cg, i64 %ii)
  call void @cg_cstr(ptr %cg, ptr @.s_inv_fn2)

  %iop = call ptr @module_find_op(ptr %mod, i32 %isym)
  %ionull = icmp eq ptr %iop, null
  br i1 %ionull, label %inv_fallback, label %inv_try
inv_try:
  %p_ib = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %p_ib, align 8
  %r_inv = call i64 @cg_compile_i1(ptr %cg, ptr %ib)
  %ifail = icmp slt i64 %r_inv, 0
  br i1 %ifail, label %inv_fallback, label %inv_ok

inv_ok:
  call void @cg_cstr(ptr %cg, ptr @.s_inv_ret1)
  call void @cg_cstr(ptr %cg, ptr @.s_pct)
  call void @cg_i64(ptr %cg, i64 %r_inv)
  call void @cg_cstr(ptr %cg, ptr @.s_inv_ret2)
  br label %inv_next

inv_fallback:
  store i64 %saved_len, ptr %p_blen, align 8
  call void @cg_cstr(ptr %cg, ptr @.s_inv_fn1)
  call void @cg_i64(ptr %cg, i64 %ii)
  call void @cg_cstr(ptr %cg, ptr @.s_inv_fb)
  br label %inv_next

inv_next:
  %iin = add i64 %ii, 1
  br label %inv_loop

emit_all_invs:
  call void @cg_cstr(ptr %cg, ptr @.s_all_inv1)
  br label %all_loop
all_loop:
  %ai = phi i64 [ 0, %emit_all_invs ], [ %ain, %all_body ]
  %adone = icmp sge i64 %ai, %ni
  br i1 %adone, label %all_done, label %all_body
all_body:
  %ai_p1 = add i64 %ai, 1
  call void @cg_cstr(ptr %cg, ptr @.s_all_c1)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_c2)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_c3)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_c4)
  call void @cg_cstr(ptr %cg, ptr @.s_all_r)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_c5)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_c6)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_c7)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_cstr(ptr %cg, ptr @.s_all_f1)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_f2)
  call void @cg_i64(ptr %cg, i64 %ai_p1)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  call void @cg_cstr(ptr %cg, ptr @.s_all_n1)
  call void @cg_i64(ptr %cg, i64 %ai)
  call void @cg_cstr(ptr %cg, ptr @.s_all_n2)
  %ain = add i64 %ai, 1
  br label %all_loop

all_done:
  call void @cg_cstr(ptr %cg, ptr @.s_all_ok)
  call void @cg_emit_native_init_next(ptr %cg, ptr %mod, ptr %cfg)
  call void @cg_cstr(ptr %cg, ptr @.s_attrs)

  ; Write buffer to %out_path via raw macOS syscalls
  ; O_WRONLY (1) | O_CREAT (512) | O_TRUNC (1024) = 1537, mode 0644 = 420
  %fd = call i32 @sys_open(ptr %out_path, i32 1537, i32 420)
  %open_bad = icmp slt i32 %fd, 0
  br i1 %open_bad, label %err_open, label %write_loop_init

write_loop_init:
  %p_data = getelementptr inbounds %Buf, ptr %p_buf, i32 0, i32 0
  %p_len2 = getelementptr inbounds %Buf, ptr %p_buf, i32 0, i32 1
  %data = load ptr, ptr %p_data, align 8
  %total = load i64, ptr %p_len2, align 8
  br label %wloop

wloop:
  %off = phi i64 [ 0, %write_loop_init ], [ %off_next, %wstep ]
  %rem = sub i64 %total, %off
  %wdone = icmp sle i64 %rem, 0
  br i1 %wdone, label %wclose, label %wcall

wcall:
  %wptr = getelementptr inbounds i8, ptr %data, i64 %off
  %nw = call i64 @sys_write(i32 %fd, ptr %wptr, i64 %rem)
  %werr = icmp sle i64 %nw, 0
  br i1 %werr, label %wfail, label %wstep

wstep:
  %off_next = add i64 %off, %nw
  br label %wloop

wclose:
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %p_buf)
  ret i32 0

wfail:
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %p_buf)
  ret i32 1

err_open:
  call void @io_write_cstr(i32 2, ptr @.err_open)
  call void @io_write_nl(i32 2)
  call void @buf_free(ptr %p_buf)
  ret i32 1
}

; Helper: compile scalar i64 expr reading flat i64 array `%cur_vals[vidx]`
define private i64 @cg_compile_flat_i64(ptr %cg, ptr %node) #0 {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %unsup, label %disp
disp:
  %pk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  switch i32 %k, label %unsup [
    i32 1,  label %k_int
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 14, label %k_if
  ]
k_int:
  %piv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %piv, align 8
  %ri = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %ri)
  call void @cg_cstr(ptr %cg, ptr @.s_add0)
  call void @cg_i64(ptr %cg, i64 %iv)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  ret i64 %ri
k_id:
  %psym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %psym, align 4
  %p_mod = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %vidx = call i32 @module_find_var(ptr %mod, i32 %sym)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %ev, label %unsup
ev:
  %v64 = sext i32 %vidx to i64
  %r1 = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r1)
  call void @cg_cstr(ptr %cg, ptr @.s_nv_gep)
  call void @cg_i64(ptr %cg, i64 %v64)
  call void @cg_cstr(ptr %cg, ptr @.s_nl)
  %r2 = call i64 @cg_alloc_reg(ptr %cg)
  call void @cg_cstr(ptr %cg, ptr @.s_ind)
  call void @cg_i64(ptr %cg, i64 %r2)
  call void @cg_cstr(ptr %cg, ptr @.s_i64ld)
  call void @cg_i64(ptr %cg, i64 %r1)
  call void @cg_cstr(ptr %cg, ptr @.s_align8)
  ret i64 %r2
k_bin:
  %pbop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %pbop, align 4
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c0 = load ptr, ptr %pc0, align 8
  %c1 = load ptr, ptr %pc1, align 8
  %ra = call i64 @cg_compile_flat_i64(ptr %cg, ptr %c0)
  %fa = icmp slt i64 %ra, 0
  br i1 %fa, label %unsup, label %kb2
kb2:
  %rb = call i64 @cg_compile_flat_i64(ptr %cg, ptr %c1)
  %fb = icmp slt i64 %rb, 0
  br i1 %fb, label %unsup, label %kb3
kb3:
  switch i32 %bop, label %unsup [
    i32 11, label %ba
    i32 12, label %bs
    i32 13, label %bm
  ]
ba: %radd = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_add, i64 %ra, i64 %rb)
    ret i64 %radd
bs: %rsub = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_sub, i64 %ra, i64 %rb)
    ret i64 %rsub
bm: %rmul = call i64 @cg_emit_binop(ptr %cg, ptr @.s_op_mul, i64 %ra, i64 %rb)
    ret i64 %rmul
k_if:
  %ic0 = load ptr, ptr getelementptr inbounds (%AstNode, ptr null, i32 0, i32 5), align 8
  br label %unsup
unsup:
  ret i64 -1
}

; Emit @aot_init_native and @aot_next_native (native LLVM IR for simple integer specs, -1 fallback otherwise)
define private void @cg_emit_native_init_next(ptr %cg, ptr %mod, ptr %cfg) #0 {
entry:
  %p_buf = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 0
  %p_blen = getelementptr inbounds %Buf, ptr %p_buf, i32 0, i32 1
  %p_reg  = getelementptr inbounds %CgState, ptr %cg, i32 0, i32 2

  ; Find Init AST node (cfg->init_sym, or first conjunct of cfg->spec_sym)
  %p_is = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %p_ss = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %isym = load i32, ptr %p_is, align 4
  %ssym = load i32, ptr %p_ss, align 4
  %has_i = icmp ne i32 %isym, 0
  br i1 %has_i, label %ld_init_op, label %try_spec
ld_init_op:
  %iop1 = call ptr @module_find_op(ptr %mod, i32 %isym)
  br label %got_init_op
try_spec:
  %has_s = icmp ne i32 %ssym, 0
  br i1 %has_s, label %ld_spec, label %init_fb
ld_spec:
  %sop = call ptr @module_find_op(ptr %mod, i32 %ssym)
  %snull = icmp eq ptr %sop, null
  br i1 %snull, label %init_fb, label %spec_body
spec_body:
  %psb = getelementptr inbounds %AstNode, ptr %sop, i32 0, i32 5
  %sb = load ptr, ptr %psb, align 8
  %sb_n = icmp eq ptr %sb, null
  br i1 %sb_n, label %init_fb, label %spec_chk
spec_chk:
  %psbk = getelementptr inbounds %AstNode, ptr %sb, i32 0, i32 0
  %sbk = load i32, ptr %psbk, align 4
  %is_bin = icmp eq i32 %sbk, 11
  br i1 %is_bin, label %spec_c0, label %spec_al
spec_c0:
  %psc0 = getelementptr inbounds %AstNode, ptr %sb, i32 0, i32 5
  %sc0 = load ptr, ptr %psc0, align 8
  br label %spec_id
spec_al:
  %is_al = icmp eq i32 %sbk, 12
  br i1 %is_al, label %spec_al0, label %init_fb
spec_al0:
  %psit = getelementptr inbounds %AstNode, ptr %sb, i32 0, i32 8
  %sit = load ptr, ptr %psit, align 8
  %sit_n = icmp eq ptr %sit, null
  br i1 %sit_n, label %init_fb, label %spec_al1
spec_al1:
  %sa0 = load ptr, ptr %sit, align 8
  br label %spec_id
spec_id:
  %cand = phi ptr [ %sc0, %spec_c0 ], [ %sa0, %spec_al1 ]
  %cn = icmp eq ptr %cand, null
  br i1 %cn, label %init_fb, label %spec_id2
spec_id2:
  %pck = getelementptr inbounds %AstNode, ptr %cand, i32 0, i32 0
  %ck = load i32, ptr %pck, align 4
  %is_id = icmp eq i32 %ck, 4
  br i1 %is_id, label %spec_id3, label %init_fb
spec_id3:
  %pcs = getelementptr inbounds %AstNode, ptr %cand, i32 0, i32 1
  %cs = load i32, ptr %pcs, align 4
  %iop2 = call ptr @module_find_op(ptr %mod, i32 %cs)
  br label %got_init_op

got_init_op:
  %iop = phi ptr [ %iop1, %ld_init_op ], [ %iop2, %spec_id3 ]
  %inull = icmp eq ptr %iop, null
  br i1 %inull, label %init_fb, label %try_init_ast
try_init_ast:
  %pib = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %pib, align 8
  %ibn = icmp eq ptr %ib, null
  br i1 %ibn, label %init_fb, label %chk_init_list
chk_init_list:
  %ibk_p = getelementptr inbounds %AstNode, ptr %ib, i32 0, i32 0
  %ibk = load i32, ptr %ibk_p, align 4
  %is_ilist = icmp eq i32 %ibk, 12 ; AST_AND_LIST (e.g. DieHard Init: big = 0 /\ small = 0)
  br i1 %is_ilist, label %emit_ilist, label %init_fb

emit_ilist:
  %saved_l = load i64, ptr %p_blen, align 8
  call void @cg_cstr(ptr %cg, ptr @.s_init_n1)
  %pit = getelementptr inbounds %AstNode, ptr %ib, i32 0, i32 8
  %pcn = getelementptr inbounds %AstNode, ptr %ib, i32 0, i32 9
  %its = load ptr, ptr %pit, align 8
  %cnt = load i64, ptr %pcn, align 8
  br label %il_loop
il_loop:
  %ii = phi i64 [ 0, %emit_ilist ], [ %iin, %il_ok ]
  %idone = icmp sge i64 %ii, %cnt
  br i1 %idone, label %il_finish, label %il_step
il_step:
  %sl = getelementptr inbounds ptr, ptr %its, i64 %ii
  %it = load ptr, ptr %sl, align 8
  %tk_p = getelementptr inbounds %AstNode, ptr %it, i32 0, i32 0
  %to_p = getelementptr inbounds %AstNode, ptr %it, i32 0, i32 1
  %tk = load i32, ptr %tk_p, align 4
  %to = load i32, ptr %to_p, align 4
  %ok_eq = icmp eq i32 %tk, 11
  %ok_op = icmp eq i32 %to, 5 ; BOP_EQ
  %ok1 = and i1 %ok_eq, %ok_op
  br i1 %ok1, label %il_chk_lr, label %il_abort
il_chk_lr:
  %pl = getelementptr inbounds %AstNode, ptr %it, i32 0, i32 5
  %pr = getelementptr inbounds %AstNode, ptr %it, i32 0, i32 6
  %ln = load ptr, ptr %pl, align 8
  %rn = load ptr, ptr %pr, align 8
  %lk_p = getelementptr inbounds %AstNode, ptr %ln, i32 0, i32 0
  %rk_p = getelementptr inbounds %AstNode, ptr %rn, i32 0, i32 0
  %lk = load i32, ptr %lk_p, align 4
  %rk = load i32, ptr %rk_p, align 4
  %ok_l = icmp eq i32 %lk, 4 ; AST_IDENT
  %ok_r = icmp eq i32 %rk, 1 ; AST_INT
  %ok2 = and i1 %ok_l, %ok_r
  br i1 %ok2, label %il_var, label %il_abort
il_var:
  %ls_p = getelementptr inbounds %AstNode, ptr %ln, i32 0, i32 1
  %ls = load i32, ptr %ls_p, align 4
  %vidx = call i32 @module_find_var(ptr %mod, i32 %ls)
  %ok_v = icmp sge i32 %vidx, 0
  br i1 %ok_v, label %il_ok, label %il_abort
il_ok:
  %v64 = sext i32 %vidx to i64
  %rv_p = getelementptr inbounds %AstNode, ptr %rn, i32 0, i32 4
  %rv = load i64, ptr %rv_p, align 8
  call void @cg_cstr(ptr %cg, ptr @.s_init_st1)
  call void @cg_i64(ptr %cg, i64 %ii)
  call void @cg_cstr(ptr %cg, ptr @.s_init_st2)
  call void @cg_i64(ptr %cg, i64 %v64)
  call void @cg_cstr(ptr %cg, ptr @.s_init_st3)
  call void @cg_i64(ptr %cg, i64 %rv)
  call void @cg_cstr(ptr %cg, ptr @.s_init_st4)
  call void @cg_i64(ptr %cg, i64 %ii)
  call void @cg_cstr(ptr %cg, ptr @.s_init_st5)
  %iin = add i64 %ii, 1
  br label %il_loop
il_finish:
  call void @cg_cstr(ptr %cg, ptr @.s_init_r1)
  br label %emit_next_native
il_abort:
  store i64 %saved_l, ptr %p_blen, align 8
  br label %init_fb

init_fb:
  call void @cg_cstr(ptr %cg, ptr @.s_init_fb)
  br label %emit_next_native

emit_next_native:
  store i64 1, ptr %p_reg, align 8
  %p_ns = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %nsym = load i32, ptr %p_ns, align 4
  %has_n = icmp ne i32 %nsym, 0
  br i1 %has_n, label %try_next, label %next_fb
try_next:
  %nop = call ptr @module_find_op(ptr %mod, i32 %nsym)
  %nnull = icmp eq ptr %nop, null
  br i1 %nnull, label %next_fb, label %chk_next_eq
chk_next_eq:
  %pnb = getelementptr inbounds %AstNode, ptr %nop, i32 0, i32 5
  %nb = load ptr, ptr %pnb, align 8
  %nbn = icmp eq ptr %nb, null
  br i1 %nbn, label %next_fb, label %chk_nbin
chk_nbin:
  %nbk_p = getelementptr inbounds %AstNode, ptr %nb, i32 0, i32 0
  %nbo_p = getelementptr inbounds %AstNode, ptr %nb, i32 0, i32 1
  %nbk = load i32, ptr %nbk_p, align 4
  %nbo = load i32, ptr %nbo_p, align 4
  %n_ok1 = icmp eq i32 %nbk, 11
  %n_ok2 = icmp eq i32 %nbo, 5 ; BOP_EQ
  %n_ok = and i1 %n_ok1, %n_ok2
  br i1 %n_ok, label %chk_nprime, label %next_fb
chk_nprime:
  %pnl = getelementptr inbounds %AstNode, ptr %nb, i32 0, i32 5
  %pnr = getelementptr inbounds %AstNode, ptr %nb, i32 0, i32 6
  %nln = load ptr, ptr %pnl, align 8
  %nrn = load ptr, ptr %pnr, align 8
  %nlk_p = getelementptr inbounds %AstNode, ptr %nln, i32 0, i32 0
  %nlk = load i32, ptr %nlk_p, align 4
  %is_pr = icmp eq i32 %nlk, 5 ; AST_PRIME
  br i1 %is_pr, label %chk_nvar, label %next_fb
chk_nvar:
  %np0 = getelementptr inbounds %AstNode, ptr %nln, i32 0, i32 5
  %nv_n = load ptr, ptr %np0, align 8
  %nvs_p = getelementptr inbounds %AstNode, ptr %nv_n, i32 0, i32 1
  %nvs = load i32, ptr %nvs_p, align 4
  %nvidx = call i32 @module_find_var(ptr %mod, i32 %nvs)
  %ok_nv = icmp sge i32 %nvidx, 0
  br i1 %ok_nv, label %do_next_emit, label %next_fb
do_next_emit:
  %saved_nl = load i64, ptr %p_blen, align 8
  call void @cg_cstr(ptr %cg, ptr @.s_next_n1)
  %nr = call i64 @cg_compile_flat_i64(ptr %cg, ptr %nrn)
  %nfail = icmp slt i64 %nr, 0
  br i1 %nfail, label %next_abort, label %next_finish
next_finish:
  %nv64 = sext i32 %nvidx to i64
  call void @cg_cstr(ptr %cg, ptr @.s_nv_out1)
  call void @cg_i64(ptr %cg, i64 %nv64)
  call void @cg_cstr(ptr %cg, ptr @.s_nv_out2)
  call void @cg_i64(ptr %cg, i64 %nr)
  call void @cg_cstr(ptr %cg, ptr @.s_nv_out3)
  ret void
next_abort:
  store i64 %saved_nl, ptr %p_blen, align 8
  br label %next_fb
next_fb:
  call void @cg_cstr(ptr %cg, ptr @.s_next_fb)
  ret void
}

attributes #0 = { "no-builtins" }
