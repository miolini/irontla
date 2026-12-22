; =============================================================================
; IronTLA Parser (src/parser.ll) - Pure no_std LLVM IR
; =============================================================================
; Exports:
;   ptr @parse_module(ptr %arena, ptr %tokens, i64 %num_tokens)
;   i32 @parse_cfg(ptr %arena, ptr %tokens, i64 %num_tokens, ptr %out_cfg)
;   ptr @module_find_op(ptr %mod, i32 %sym_id)
;   i32 @module_find_var(ptr %mod, i32 %sym_id)
;   i32 @module_find_const(ptr %mod, i32 %sym_id)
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

; Internal parser state
; 0: arena (ptr)
; 1: tokens (ptr)
; 2: num_tokens (i64)
; 3: pos (i64)
; 4: err (i32)
; 5: col_depth (i32)
; 6: col_stack ([64 x i32])
; 7: rec_buf (ptr)
; 8: rec_depth (i32)
%ParseState = type { ptr, ptr, i64, i64, i32, i32, [64 x i32], ptr, i32 }

; External declarations
declare ptr  @arena_alloc(ptr, i64)
declare ptr  @ast_new(ptr, i32, i32, i32)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare i32  @buf_push_ptr(ptr, ptr)
declare void @buf_free(ptr)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare ptr  @intern_get_str(i32, ptr)
declare i32  @intern_str(ptr, i64)

; Side-table for extended .cfg directives (zero %Config ABI size change)
; { cfg_ptr, action_constraint_sym, view_sym, alias_sym, postcondition_sym }
%CfgExt = type { ptr, i32, i32, i32, i32 }
@g_cfg_ext     = internal global [16 x %CfgExt] zeroinitializer
@g_cfg_ext_cnt = internal global i32 0

; Side-table for AST_OP_DEF and action AST node source spans (zero %AstNode ABI size change)
; { node_ptr, start_col, end_line, end_col }
%AstSpan = type { ptr, i32, i32, i32 }
@g_ast_spans    = internal global [16384 x %AstSpan] zeroinitializer
@g_ast_span_cnt = internal global i32 0
@g_ps_silent    = internal global i32 0

@.sany_proc  = private unnamed_addr constant [32 x i8] c"Semantic processing of module \00\00"
@.sany_ok    = private unnamed_addr constant [37 x i8] c"Parsing completed. No errors found.\0A\00"
@.sany_dvar  = private unnamed_addr constant [33 x i8] c"SANY error: duplicate VARIABLE \00\00"
@.sany_dcst  = private unnamed_addr constant [33 x i8] c"SANY error: duplicate CONSTANT \00\00"
@.sany_dop   = private unnamed_addr constant [33 x i8] c"SANY error: duplicate operator \00\00"
@.sany_rec_arity1 = private unnamed_addr constant [15 x i8] c"Definition of \00"
@.sany_rec_arity2 = private unnamed_addr constant [54 x i8] c" has different arity than its RECURSIVE declaration.\0A\00"
@.sany_arity = private unnamed_addr constant [36 x i8] c"SANY error: wrong arity in call to \00"
@.sany_dprim = private unnamed_addr constant [45 x i8] c"SANY level error: double prime not allowed\0A\00\00"
@.sany_lprim = private unnamed_addr constant [61 x i8] c"SANY level error: primed variable not allowed in ASSUME/Inv\0A\00"

; Diagnostic & keyword strings
@.err_parse      = private unnamed_addr constant [21 x i8] c"Parse error at line \00"
@.err_col        = private unnamed_addr constant [7 x i8]  c", col \00"
@.err_sep        = private unnamed_addr constant [3 x i8]  c": \00"
@.err_expected   = private unnamed_addr constant [17 x i8] c"unexpected token\00"
@.err_mod_hdr    = private unnamed_addr constant [31 x i8] c"expected ---- MODULE Name ----\00"
@.err_expr       = private unnamed_addr constant [20 x i8] c"expected expression\00"
@.err_cfg        = private unnamed_addr constant [23 x i8] c"invalid .cfg directive\00"
@.err_nest       = private unnamed_addr constant [31 x i8] c"maximum nesting depth exceeded\00"

@.str_LAMBDA     = private unnamed_addr constant [6 x i8]  c"LAMBDA"
@.str_Init       = private unnamed_addr constant [4 x i8]  c"Init"
@.str_opa        = private unnamed_addr constant [6 x i8]  c"__op_a"
@.str_opb        = private unnamed_addr constant [6 x i8]  c"__op_b"
@.str_PROOF      = private unnamed_addr constant [5 x i8]  c"PROOF"
@.str_QED        = private unnamed_addr constant [3 x i8]  c"QED"
@.str_OBVIOUS    = private unnamed_addr constant [7 x i8]  c"OBVIOUS"
@.str_OMITTED    = private unnamed_addr constant [7 x i8]  c"OMITTED"
@.str_BY         = private unnamed_addr constant [2 x i8]  c"BY"
@.str_USE        = private unnamed_addr constant [3 x i8]  c"USE"
@.str_HIDE       = private unnamed_addr constant [4 x i8]  c"HIDE"
@.str_SUFFICES   = private unnamed_addr constant [8 x i8]  c"SUFFICES"
@.str_PICK       = private unnamed_addr constant [4 x i8]  c"PICK"
@.str_WITNESS    = private unnamed_addr constant [7 x i8]  c"WITNESS"

@.cfg_SPEC       = private unnamed_addr constant [13 x i8] c"SPECIFICATION"
@.cfg_INIT       = private unnamed_addr constant [4 x i8]  c"INIT"
@.cfg_NEXT       = private unnamed_addr constant [4 x i8]  c"NEXT"
@.cfg_INV        = private unnamed_addr constant [9 x i8]  c"INVARIANT"
@.cfg_INVS       = private unnamed_addr constant [10 x i8] c"INVARIANTS"
@.cfg_PROP       = private unnamed_addr constant [8 x i8]  c"PROPERTY"
@.cfg_PROPS      = private unnamed_addr constant [10 x i8] c"PROPERTIES"
@.cfg_CONST      = private unnamed_addr constant [8 x i8]  c"CONSTANT"
@.cfg_CONSTS     = private unnamed_addr constant [9 x i8]  c"CONSTANTS"
@.cfg_CONSTR     = private unnamed_addr constant [10 x i8] c"CONSTRAINT"
@.cfg_CONSTRS    = private unnamed_addr constant [11 x i8] c"CONSTRAINTS"
@.cfg_SCONSTR    = private unnamed_addr constant [16 x i8] c"STATE_CONSTRAINT"
@.cfg_SCONSTRS   = private unnamed_addr constant [17 x i8] c"STATE_CONSTRAINTS"
@.cfg_ACONSTR    = private unnamed_addr constant [17 x i8] c"ACTION_CONSTRAINT"
@.cfg_ACONSTRS   = private unnamed_addr constant [18 x i8] c"ACTION_CONSTRAINTS"
@.cfg_CHKDL      = private unnamed_addr constant [14 x i8] c"CHECK_DEADLOCK"
@.cfg_SYMMETRY   = private unnamed_addr constant [8 x i8]  c"SYMMETRY"
@.cfg_VIEW       = private unnamed_addr constant [4 x i8]  c"VIEW"
@.cfg_ALIAS      = private unnamed_addr constant [5 x i8]  c"ALIAS"
@.cfg_POST       = private unnamed_addr constant [13 x i8] c"POSTCONDITION"
@.cfg_POSTS      = private unnamed_addr constant [14 x i8] c"POSTCONDITIONS"
@.cfg_SPAN       = private unnamed_addr constant [4 x i8]  c"SPAN"
@.cfg_SPANS      = private unnamed_addr constant [5 x i8]  c"SPANS"

@g_cfg_span_cnt  = global i32 0, align 4
@g_cfg_span_sym  = global [32 x i32] zeroinitializer, align 4
@g_cfg_span_lo   = global [32 x i64] zeroinitializer, align 8
@g_cfg_span_hi   = global [32 x i64] zeroinitializer, align 8

; =============================================================================
; Token access & column stack helpers
; =============================================================================
define private ptr @ps_tok_at(ptr %ps, i64 %off) #0 {
entry:
  %p_toks = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 1
  %p_num  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 2
  %p_pos  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %toks = load ptr, ptr %p_toks, align 8
  %num  = load i64, ptr %p_num, align 8
  %pos  = load i64, ptr %p_pos, align 8
  %idx  = add i64 %pos, %off
  %last = sub i64 %num, 1
  %oob  = icmp sge i64 %idx, %num
  %clamped = select i1 %oob, i64 %last, i64 %idx
  %ptr_t = getelementptr inbounds %Token, ptr %toks, i64 %clamped
  ret ptr %ptr_t
}

define private i32 @ps_kind(ptr %ps, i64 %off) #0 {
entry:
  %t = call ptr @ps_tok_at(ptr %ps, i64 %off)
  %pk = getelementptr inbounds %Token, ptr %t, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  ret i32 %k
}

define private i32 @ps_sym(ptr %ps, i64 %off) #0 {
entry:
  %t = call ptr @ps_tok_at(ptr %ps, i64 %off)
  %p = getelementptr inbounds %Token, ptr %t, i32 0, i32 1
  %v = load i32, ptr %p, align 4
  ret i32 %v
}

define private i64 @ps_int(ptr %ps, i64 %off) #0 {
entry:
  %t = call ptr @ps_tok_at(ptr %ps, i64 %off)
  %p = getelementptr inbounds %Token, ptr %t, i32 0, i32 2
  %v = load i64, ptr %p, align 8
  ret i64 %v
}

define private i32 @ps_line(ptr %ps, i64 %off) #0 {
entry:
  %t = call ptr @ps_tok_at(ptr %ps, i64 %off)
  %p = getelementptr inbounds %Token, ptr %t, i32 0, i32 5
  %v = load i32, ptr %p, align 4
  ret i32 %v
}

define private i32 @ps_col(ptr %ps, i64 %off) #0 {
entry:
  %t = call ptr @ps_tok_at(ptr %ps, i64 %off)
  %p = getelementptr inbounds %Token, ptr %t, i32 0, i32 6
  %v = load i32, ptr %p, align 4
  ret i32 %v
}

define private i1 @ps_text_eq(ptr %ps, i64 %off, ptr %s, i64 %slen) #0 {
entry:
  %t = call ptr @ps_tok_at(ptr %ps, i64 %off)
  %pp = getelementptr inbounds %Token, ptr %t, i32 0, i32 3
  %pl = getelementptr inbounds %Token, ptr %t, i32 0, i32 4
  %tp = load ptr, ptr %pp, align 8
  %tl32 = load i32, ptr %pl, align 4
  %tl64 = sext i32 %tl32 to i64
  %eq = call i1 @rt_streq(ptr %tp, i64 %tl64, ptr %s, i64 %slen)
  ret i1 %eq
}

define private void @ps_adv(ptr %ps) #0 {
entry:
  %p_pos = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %p_num = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 2
  %pos = load i64, ptr %p_pos, align 8
  %num = load i64, ptr %p_num, align 8
  %last = sub i64 %num, 1
  %can = icmp slt i64 %pos, %last
  br i1 %can, label %inc, label %done
inc:
  %npos = add i64 %pos, 1
  store i64 %npos, ptr %p_pos, align 8
  br label %done
done:
  ret void
}

define private ptr @ps_arena(ptr %ps) #0 {
entry:
  %p = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 0
  %a = load ptr, ptr %p, align 8
  ret ptr %a
}

define private void @ps_error(ptr %ps, ptr %msg) #0 {
entry:
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %already = load i32, ptr %p_err, align 4
  %is_set = icmp ne i32 %already, 0
  br i1 %is_set, label %done, label %chk_silent
chk_silent:
  store i32 1, ptr %p_err, align 4
  %sil = load i32, ptr @g_ps_silent, align 4
  %is_sil = icmp ne i32 %sil, 0
  br i1 %is_sil, label %done, label %report
report:
  %line = call i32 @ps_line(ptr %ps, i64 0)
  %col  = call i32 @ps_col(ptr %ps, i64 0)
  call void @io_write_cstr(i32 2, ptr @.err_parse)
  %l64 = sext i32 %line to i64
  call void @io_write_i64(i32 2, i64 %l64)
  call void @io_write_cstr(i32 2, ptr @.err_col)
  %c64 = sext i32 %col to i64
  call void @io_write_i64(i32 2, i64 %c64)
  call void @io_write_cstr(i32 2, ptr @.err_sep)
  call void @io_write_cstr(i32 2, ptr %msg)
  call void @io_write_nl(i32 2)
  br label %done
done:
  ret void
}

define private i1 @ps_expect(ptr %ps, i32 %want) #0 {
entry:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %ok = icmp eq i32 %k, %want
  br i1 %ok, label %yes, label %no
yes:
  call void @ps_adv(ptr %ps)
  ret i1 true
no:
  call void @ps_error(ptr %ps, ptr @.err_expected)
  ret i1 false
}

define private i32 @ps_min_col(ptr %ps) #0 {
entry:
  %p_d = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 5
  %d = load i32, ptr %p_d, align 4
  %empty = icmp sle i32 %d, 0
  br i1 %empty, label %ret0, label %top
ret0:
  ret i32 0
top:
  %idx = sub i32 %d, 1
  %idx64 = sext i32 %idx to i64
  %slot = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 6, i64 %idx64
  %v = load i32, ptr %slot, align 4
  ret i32 %v
}

define private void @ps_push_col(ptr %ps, i32 %col) #0 {
entry:
  %p_d = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 5
  %d = load i32, ptr %p_d, align 4
  %ok = icmp slt i32 %d, 64
  br i1 %ok, label %do_push, label %overflow
do_push:
  %idx64 = sext i32 %d to i64
  %slot = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 6, i64 %idx64
  store i32 %col, ptr %slot, align 4
  %nd = add i32 %d, 1
  store i32 %nd, ptr %p_d, align 4
  br label %done
overflow:
  call void @ps_error(ptr %ps, ptr @.err_nest)
  br label %done
done:
  ret void
}

define private void @ps_pop_col(ptr %ps) #0 {
entry:
  %p_d = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 5
  %d = load i32, ptr %p_d, align 4
  %ok = icmp sgt i32 %d, 0
  br i1 %ok, label %do_pop, label %done
do_pop:
  %nd = sub i32 %d, 1
  store i32 %nd, ptr %p_d, align 4
  br label %done
done:
  ret void
}

; Copy %Buf contents into %arena and free %Buf. Returns ptr (or null if len==0).
define private ptr @buf_to_arena(ptr %arena, ptr %buf, ptr %out_bytes) #0 {
entry:
  %p_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_len  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %data = load ptr, ptr %p_data, align 8
  %len  = load i64, ptr %p_len, align 8
  %has_out = icmp ne ptr %out_bytes, null
  br i1 %has_out, label %st_len, label %chk_zero
st_len:
  store i64 %len, ptr %out_bytes, align 8
  br label %chk_zero
chk_zero:
  %is_z = icmp sle i64 %len, 0
  br i1 %is_z, label %ret_null, label %do_copy
ret_null:
  call void @buf_free(ptr %buf)
  ret ptr null
do_copy:
  %dst = call ptr @arena_alloc(ptr %arena, i64 %len)
  %oom = icmp eq ptr %dst, null
  br i1 %oom, label %ret_null, label %cp
cp:
  call ptr @rt_memcpy(ptr %dst, ptr %data, i64 %len)
  call void @buf_free(ptr %buf)
  ret ptr %dst
}

; Push an i32 into %Buf
define private void @buf_push_i32(ptr %buf, i32 %val) #0 {
entry:
  %tmp = alloca i32, align 4
  store i32 %val, ptr %tmp, align 4
  call i32 @buf_push_bytes(ptr %buf, ptr %tmp, i64 4)
  ret void
}

; =============================================================================
; Bound parsing helpers: x \in S, x, y \in S, <<x, y>> \in S
; =============================================================================

; Lookahead: does current position start a bound (`IDENT \in`, `IDENT , ... \in`, or `<< ... >> \in`)?
define private i1 @ps_is_bound_start(ptr %ps) #0 {
entry:
  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_la = icmp eq i32 %k0, 66 ; TOK_LANGLE '<<'
  br i1 %is_la, label %scan_tuple, label %chk_ident

scan_tuple:
  br label %tl
tl:
  %off = phi i64 [ 1, %scan_tuple ], [ %off_next, %tl_step ]
  %tk = call i32 @ps_kind(ptr %ps, i64 %off)
  %is_id = icmp eq i32 %tk, 10
  %is_cm = icmp eq i32 %tk, 68
  %ok_t = or i1 %is_id, %is_cm
  br i1 %ok_t, label %tl_step, label %tl_end
tl_step:
  %off_next = add i64 %off, 1
  br label %tl
tl_end:
  %is_ra = icmp eq i32 %tk, 67 ; '>>'
  br i1 %is_ra, label %tl_after, label %ret_false
tl_after:
  %off1 = add i64 %off, 1
  %k_in = call i32 @ps_kind(ptr %ps, i64 %off1)
  %res_t = icmp eq i32 %k_in, 99 ; TOK_IN_OP
  ret i1 %res_t

chk_ident:
  %is_id0 = icmp eq i32 %k0, 10
  br i1 %is_id0, label %scan_ids, label %ret_false

scan_ids:
  br label %il
il:
  %ioff = phi i64 [ 1, %scan_ids ], [ %ioff_next, %il_comma ]
  %ik = call i32 @ps_kind(ptr %ps, i64 %ioff)
  %is_in = icmp eq i32 %ik, 99 ; TOK_IN_OP
  br i1 %is_in, label %ret_true, label %il_chk_c
il_chk_c:
  %is_c = icmp eq i32 %ik, 68 ; ','
  br i1 %is_c, label %il_after_c, label %ret_false
il_after_c:
  %ioff1 = add i64 %ioff, 1
  %ik2 = call i32 @ps_kind(ptr %ps, i64 %ioff1)
  %is_id2 = icmp eq i32 %ik2, 10
  br i1 %is_id2, label %il_comma, label %ret_false
il_comma:
  %ioff_next = add i64 %ioff, 2
  br label %il

ret_true:
  ret i1 true
ret_false:
  ret i1 false
}

; Parse a single AST_BOUND:
;   <<x, y>> \in S   (flags |= 8)
;   x, y \in S       (flags = 0)
;   x                (only when %allow_unbounded == true, child0 = null)
define private ptr @parse_bound(ptr %ps, i1 %allow_unbounded) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  %syms  = alloca %Buf, align 8
  call i32 @buf_init(ptr %syms, i64 32)

  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_la = icmp eq i32 %k0, 66 ; '<<'
  br i1 %is_la, label %tuple_bound, label %plain_bound

tuple_bound:
  call void @ps_adv(ptr %ps) ; eat '<<'
  br label %tb_loop
tb_loop:
  %tsym = call i32 @ps_sym(ptr %ps, i64 0)
  %tok_ok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %tok_ok, label %tb_push, label %fail
tb_push:
  call void @buf_push_i32(ptr %syms, i32 %tsym)
  %tk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %tk, 68
  br i1 %is_cm, label %tb_comma, label %tb_close
tb_comma:
  call void @ps_adv(ptr %ps)
  br label %tb_loop
tb_close:
  %ra_ok = call i1 @ps_expect(ptr %ps, i32 67) ; '>>'
  br i1 %ra_ok, label %parse_dom, label %fail

plain_bound:
  br label %pb_loop
pb_loop:
  %psym = call i32 @ps_sym(ptr %ps, i64 0)
  %pok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %pok, label %pb_push, label %fail
pb_push:
  call void @buf_push_i32(ptr %syms, i32 %psym)
  %pk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_pcm = icmp eq i32 %pk, 68
  br i1 %is_pcm, label %pb_comma, label %parse_dom
pb_comma:
  ; Only consume comma if followed by IDENT (not another bound in multi-bound list if we already saw \in, which we haven't)
  call void @ps_adv(ptr %ps)
  br label %pb_loop

parse_dom:
  %flags = phi i32 [ 8, %tb_close ], [ 0, %pb_push ]
  %kd = call i32 @ps_kind(ptr %ps, i64 0)
  %is_in = icmp eq i32 %kd, 99 ; TOK_IN_OP
  br i1 %is_in, label %has_dom, label %no_dom

has_dom:
  call void @ps_adv(ptr %ps)
  %dom = call ptr @parse_expr(ptr %ps)
  %dom_null = icmp eq ptr %dom, null
  br i1 %dom_null, label %fail, label %build

no_dom:
  br i1 %allow_unbounded, label %build, label %need_in
need_in:
  call void @ps_error(ptr %ps, ptr @.err_expected)
  br label %fail

build:
  %dom_node = phi ptr [ %dom, %has_dom ], [ null, %no_dom ]
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %syms, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 4
  %first_sym = load i32, ptr %arr, align 4
  %node = call ptr @ast_new(ptr %arena, i32 22, i32 %first_sym, i32 %line)
  %p_fl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  store i32 %flags, ptr %p_fl, align 4
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  store ptr %dom_node, ptr %p_c0, align 8
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  store ptr %arr, ptr %p_it, align 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  store i64 %cnt, ptr %p_cn, align 8
  ret ptr %node

fail:
  call void @buf_free(ptr %syms)
  ret ptr null
}

; Parse comma-separated list of AST_BOUNDs into arena array.
; Writes count to *%out_cnt. Returns ptr to %AstNode*[].
define private ptr @parse_bound_list(ptr %ps, i1 %allow_unbounded, ptr %out_cnt) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 32)
  br label %loop

loop:
  %b = call ptr @parse_bound(ptr %ps, i1 %allow_unbounded)
  %bn = icmp eq ptr %b, null
  br i1 %bn, label %fail, label %push

push:
  call i32 @buf_push_ptr(ptr %buf, ptr %b)
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %k, 68 ; ','
  br i1 %is_cm, label %eat_cm, label %done

eat_cm:
  call void @ps_adv(ptr %ps)
  br label %loop

done:
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %buf, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 8
  store i64 %cnt, ptr %out_cnt, align 8
  ret ptr %arr

fail:
  call void @buf_free(ptr %buf)
  store i64 0, ptr %out_cnt, align 8
  ret ptr null
}

; =============================================================================
; Operator definition / parameter helpers (shared by top-level and LET)
; =============================================================================

; Parse parameter list `(p1, p2, F(_, _))` after '(' has been checked.
; Writes count to *%out_cnt. Returns arena ptr to i32[].
define private ptr @parse_param_list(ptr %ps, ptr %out_cnt) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 32)
  call void @ps_adv(ptr %ps) ; eat '('
  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_rp = icmp eq i32 %k0, 61 ; ')'
  br i1 %is_rp, label %close, label %loop

loop:
  %sym = call i32 @ps_sym(ptr %ps, i64 0)
  %ok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %ok, label %push, label %fail

push:
  call void @buf_push_i32(ptr %buf, i32 %sym)
  ; Check for higher-order param signature `F(_, _)`
  %kh = call i32 @ps_kind(ptr %ps, i64 0)
  %is_lp = icmp eq i32 %kh, 60 ; '('
  br i1 %is_lp, label %skip_ho, label %chk_cm

skip_ho:
  call void @ps_adv(ptr %ps)
  br label %ho_loop
ho_loop:
  %hc = call i32 @ps_kind(ptr %ps, i64 0)
  %h_rp = icmp eq i32 %hc, 61
  %h_eof = icmp eq i32 %hc, 0
  %h_done = or i1 %h_rp, %h_eof
  br i1 %h_done, label %ho_end, label %ho_step
ho_step:
  call void @ps_adv(ptr %ps)
  br label %ho_loop
ho_end:
  call i1 @ps_expect(ptr %ps, i32 61)
  br label %chk_cm

chk_cm:
  %kc = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %kc, 68
  br i1 %is_cm, label %eat_cm, label %close

eat_cm:
  call void @ps_adv(ptr %ps)
  br label %loop

close:
  %rok = call i1 @ps_expect(ptr %ps, i32 61)
  br i1 %rok, label %done, label %fail

done:
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %buf, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 4
  store i64 %cnt, ptr %out_cnt, align 8
  ret ptr %arr

fail:
  call void @buf_free(ptr %buf)
  store i64 0, ptr %out_cnt, align 8
  ret ptr null
}

; Parse one RECURSIVE name/signature and retain {symbol, declared arity} for
; the semantic pass. A missing signature is recorded as invalid arity -1.
define private i32 @parse_recursive_item(ptr %ps) #0 {
entry:
  %sym = call i32 @ps_sym(ptr %ps, i64 0)
  %id_ok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %id_ok, label %signature, label %fail
signature:
  %arity_p = alloca i64, align 8
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %lp = icmp eq i32 %k, 60
  br i1 %lp, label %parse_sig, label %record_zero
parse_sig:
  call void @ps_adv(ptr %ps)
  store i64 0, ptr %arity_p, align 8
  br label %sig_item
sig_item:
  %underscore = call i1 @ps_expect(ptr %ps, i32 74)
  br i1 %underscore, label %sig_count, label %fail
sig_count:
  %old_count = load i64, ptr %arity_p, align 8
  %new_count = add i64 %old_count, 1
  store i64 %new_count, ptr %arity_p, align 8
  %sig_kind = call i32 @ps_kind(ptr %ps, i64 0)
  %sig_comma = icmp eq i32 %sig_kind, 68
  br i1 %sig_comma, label %sig_next, label %sig_close
sig_next:
  call void @ps_adv(ptr %ps)
  br label %sig_item
sig_close:
  %sig_end = call i1 @ps_expect(ptr %ps, i32 61)
  br i1 %sig_end, label %record, label %fail
record_zero:
  store i64 -1, ptr %arity_p, align 8
  br label %record
record:
  %bufp = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 7
  %buf = load ptr, ptr %bufp, align 8
  %arity = load i64, ptr %arity_p, align 8
  %arity32 = trunc i64 %arity to i32
  call void @buf_push_i32(ptr %buf, i32 %sym)
  call void @buf_push_i32(ptr %buf, i32 %arity32)
  ret i32 0
fail:
  ret i32 1
}

; Attach a matching RECURSIVE declaration to an operator definition. Flag 32
; means the declaration arity in int_val must be checked by SANY.
define private void @parse_mark_recursive(ptr %ps, ptr %op) #0 {
entry:
  %bufp = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 7
  %buf = load ptr, ptr %bufp, align 8
  %p_len = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %bytes = load i64, ptr %p_len, align 8
  %count = udiv i64 %bytes, 8
  %p_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %data = load ptr, ptr %p_data, align 8
  %sym_p = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 1
  %sym = load i32, ptr %sym_p, align 4
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %step ]
  %done = icmp sge i64 %i, %count
  br i1 %done, label %ret, label %check
check:
  %base = mul i64 %i, 2
  %sp = getelementptr inbounds i32, ptr %data, i64 %base
  %decl_sym = load i32, ptr %sp, align 4
  %match = icmp eq i32 %decl_sym, %sym
  br i1 %match, label %mark, label %step
mark:
  %aidx = add i64 %base, 1
  %arp = getelementptr inbounds i32, ptr %data, i64 %aidx
  %arity = load i32, ptr %arp, align 4
  %flags_p = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 3
  %flags = load i32, ptr %flags_p, align 4
  %new_flags = or i32 %flags, 32
  store i32 %new_flags, ptr %flags_p, align 4
  %ivp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 4
  %arity64 = sext i32 %arity to i64
  store i64 %arity64, ptr %ivp, align 8
  ret void
step:
  %next = add i64 %i, 1
  br label %loop
ret:
  ret void
}

; Parse operator definition starting at IDENT:
;   Op == body
;   Op(p1, p2) == body
;   f[x \in S] == body  (emits AST_OP_DEF with flags|=2, child0=AST_FUNC_DEF)
define private ptr @parse_op_def(ptr %ps, i32 %init_flags) #0 {
entry:
  %arena     = call ptr @ps_arena(ptr %ps)
  %line      = call i32 @ps_line(ptr %ps, i64 0)
  %start_col = call i32 @ps_col(ptr %ps, i64 0)
  %name      = call i32 @ps_sym(ptr %ps, i64 0)
  %ok_id     = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %ok_id, label %chk_kind, label %fail

chk_kind:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_uinf0 = icmp eq i32 %k, 120 ; TOK_USER_INFIX (e.g. a ++ b == body)
  %is_ceq_k = icmp eq i32 %k, 86
  %k_sym0 = call i32 @ps_sym(ptr %ps, i64 0)
  %has_csym = icmp ne i32 %k_sym0, 0
  %is_ceq_def = and i1 %is_ceq_k, %has_csym
  %is_uinf = or i1 %is_uinf0, %is_ceq_def
  br i1 %is_uinf, label %user_infix_def, label %chk_lp_op

user_infix_def:
  %ui_op = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %ui_rhs = call i32 @ps_sym(ptr %ps, i64 0)
  %ui_rok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %ui_rok, label %ui_def_eq, label %fail
ui_def_eq:
  %ui_dok = call i1 @ps_expect(ptr %ps, i32 80) ; '=='
  br i1 %ui_dok, label %ui_body, label %fail
ui_body:
  %ui_b = call ptr @parse_expr(ptr %ps)
  %ui_bn = icmp eq ptr %ui_b, null
  br i1 %ui_bn, label %fail, label %ui_build
ui_build:
  %ui_par = call ptr @arena_alloc(ptr %arena, i64 8)
  store i32 %name, ptr %ui_par, align 4
  %ui_p1 = getelementptr inbounds i32, ptr %ui_par, i64 1
  store i32 %ui_rhs, ptr %ui_p1, align 4
  %ui_node = call ptr @ast_new(ptr %arena, i32 42, i32 %ui_op, i32 %line)
  %ui_fl = getelementptr inbounds %AstNode, ptr %ui_node, i32 0, i32 3
  %ui_c0 = getelementptr inbounds %AstNode, ptr %ui_node, i32 0, i32 5
  %ui_it = getelementptr inbounds %AstNode, ptr %ui_node, i32 0, i32 8
  %ui_cn = getelementptr inbounds %AstNode, ptr %ui_node, i32 0, i32 9
  store i32 %init_flags, ptr %ui_fl, align 4
  store ptr %ui_b, ptr %ui_c0, align 8
  store ptr %ui_par, ptr %ui_it, align 8
  store i64 2, ptr %ui_cn, align 8
  call void @ast_record_span(ptr %ps, ptr %ui_node, i32 %start_col)
  ret ptr %ui_node

chk_lp_op:
  %is_lp = icmp eq i32 %k, 60 ; '('
  br i1 %is_lp, label %with_params, label %chk_fdef

with_params:
  %pcnt_p = alloca i64, align 8
  %params = call ptr @parse_param_list(ptr %ps, ptr %pcnt_p)
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %ev = load i32, ptr %p_err, align 4
  %has_e = icmp ne i32 %ev, 0
  br i1 %has_e, label %fail, label %expect_def

chk_fdef:
  %is_lb = icmp eq i32 %k, 62 ; '[' -> f[x \in S] == body
  br i1 %is_lb, label %func_def, label %no_params

func_def:
  call void @ps_adv(ptr %ps) ; eat '['
  call void @ps_push_col(ptr %ps, i32 0)
  %bcnt_p = alloca i64, align 8
  %bounds = call ptr @parse_bound_list(ptr %ps, i1 false, ptr %bcnt_p)
  call void @ps_pop_col(ptr %ps)
  %bn = icmp eq ptr %bounds, null
  br i1 %bn, label %fail, label %fdef_rb
fdef_rb:
  %rb_ok = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %rb_ok, label %fdef_def, label %fail
fdef_def:
  %def_ok = call i1 @ps_expect(ptr %ps, i32 80) ; '=='
  br i1 %def_ok, label %fdef_body, label %fail
fdef_body:
  %fbody = call ptr @parse_expr(ptr %ps)
  %fbn = icmp eq ptr %fbody, null
  br i1 %fbn, label %fail, label %fdef_build
fdef_build:
  %fnode = call ptr @ast_new(ptr %arena, i32 34, i32 0, i32 %line) ; AST_FUNC_DEF
  %bcnt = load i64, ptr %bcnt_p, align 8
  %fc0 = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  store ptr %fbody, ptr %fc0, align 8
  %fit = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 8
  store ptr %bounds, ptr %fit, align 8
  %fcn = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 9
  store i64 %bcnt, ptr %fcn, align 8

  %opn = call ptr @ast_new(ptr %arena, i32 42, i32 %name, i32 %line) ; AST_OP_DEF
  %fl = or i32 %init_flags, 2 ; AST_FLAG_RECURSIVE
  %op_fl = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 3
  store i32 %fl, ptr %op_fl, align 4
  %op_c0 = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 5
  store ptr %fnode, ptr %op_c0, align 8
  call void @ast_record_span(ptr %ps, ptr %opn, i32 %start_col)
  ret ptr %opn

no_params:
  br label %expect_def

expect_def:
  %par_arr = phi ptr [ %params, %with_params ], [ null, %no_params ]
  %par_cnt = phi i64 [ 0, %no_params ], [ 1, %with_params ] ; placeholder, reload below
  %real_cnt_ptr = phi ptr [ %pcnt_p, %with_params ], [ null, %no_params ]
  %dok = call i1 @ps_expect(ptr %ps, i32 80) ; '=='
  br i1 %dok, label %parse_body, label %fail

parse_body:
  %body = call ptr @parse_expr(ptr %ps)
  %body_null = icmp eq ptr %body, null
  br i1 %body_null, label %fail, label %build_op

build_op:
  %has_p = icmp ne ptr %real_cnt_ptr, null
  br i1 %has_p, label %ld_pcnt, label %zero_pcnt
ld_pcnt:
  %loaded_pcnt = load i64, ptr %real_cnt_ptr, align 8
  br label %finish_op
zero_pcnt:
  br label %finish_op
finish_op:
  %final_pcnt = phi i64 [ %loaded_pcnt, %ld_pcnt ], [ 0, %zero_pcnt ]
  %op = call ptr @ast_new(ptr %arena, i32 42, i32 %name, i32 %line)
  %p_ofl = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 3
  store i32 %init_flags, ptr %p_ofl, align 4
  %p_oc0 = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  store ptr %body, ptr %p_oc0, align 8
  %p_oit = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 8
  store ptr %par_arr, ptr %p_oit, align 8
  %p_ocn = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  store i64 %final_pcnt, ptr %p_ocn, align 8
  call void @ast_record_span(ptr %ps, ptr %op, i32 %start_col)
  ret ptr %op

fail:
  ret ptr null
}

; =============================================================================
; Expression Parser (Precedence Climbing + Indentation-Sensitive Junctions)
; =============================================================================

; Map infix token kind to { bp, bop } via two tiny helpers
define private i32 @infix_bp(i32 %tok_kind) #0 {
entry:
  switch i32 %tok_kind, label %none [
    i32 84,  label %bp10   ; =>
    i32 85,  label %bp20   ; <=>
    i32 114, label %bp20   ; ~>
    i32 81,  label %bp30   ; /\
    i32 82,  label %bp30   ; \/
    i32 86,  label %bp50   ; =
    i32 87,  label %bp50   ; /=, #
    i32 88,  label %bp50   ; <
    i32 89,  label %bp50   ; <=, =<
    i32 90,  label %bp50   ; >
    i32 91,  label %bp50   ; >=
    i32 99,  label %bp50   ; \in
    i32 100, label %bp50   ; \notin
    i32 101, label %bp50   ; \subseteq
    i32 116, label %bp60   ; @@
    i32 115, label %bp70   ; :>
    i32 102, label %bp80   ; \cup
    i32 103, label %bp80   ; \cap
    i32 104, label %bp80   ; \
    i32 98,  label %bp90   ; ..
    i32 92,  label %bp100  ; +
    i32 105, label %bp100  ; \X
    i32 120, label %bp100  ; user-defined infix (++, --, **, //, \oplus, ...)
    i32 93,  label %bp110  ; -
    i32 96,  label %bp110  ; %
    i32 94,  label %bp130  ; *
    i32 95,  label %bp130  ; \div
    i32 106, label %bp130  ; \o
    i32 97,  label %bp140  ; ^
  ]
bp10:  ret i32 10
bp20:  ret i32 20
bp30:  ret i32 30
bp50:  ret i32 50
bp60:  ret i32 60
bp70:  ret i32 70
bp80:  ret i32 80
bp90:  ret i32 90
bp100: ret i32 100
bp110: ret i32 110
bp130: ret i32 130
bp140: ret i32 140
none:  ret i32 0
}

define private i32 @infix_bop(i32 %tok_kind) #0 {
entry:
  switch i32 %tok_kind, label %none [
    i32 81,  label %b1
    i32 82,  label %b2
    i32 84,  label %b3
    i32 85,  label %b4
    i32 86,  label %b5
    i32 87,  label %b6
    i32 88,  label %b7
    i32 89,  label %b8
    i32 90,  label %b9
    i32 91,  label %b10
    i32 92,  label %b11
    i32 93,  label %b12
    i32 94,  label %b13
    i32 95,  label %b14
    i32 96,  label %b15
    i32 97,  label %b16
    i32 98,  label %b17
    i32 99,  label %b18
    i32 100, label %b19
    i32 101, label %b20
    i32 102, label %b21
    i32 103, label %b22
    i32 104, label %b23
    i32 105, label %b24
    i32 106, label %b25
    i32 115, label %b26
    i32 116, label %b27
    i32 114, label %b28
  ]
b1:  ret i32 1
b2:  ret i32 2
b3:  ret i32 3
b4:  ret i32 4
b5:  ret i32 5
b6:  ret i32 6
b7:  ret i32 7
b8:  ret i32 8
b9:  ret i32 9
b10: ret i32 10
b11: ret i32 11
b12: ret i32 12
b13: ret i32 13
b14: ret i32 14
b15: ret i32 15
b16: ret i32 16
b17: ret i32 17
b18: ret i32 18
b19: ret i32 19
b20: ret i32 20
b21: ret i32 21
b22: ret i32 22
b23: ret i32 23
b24: ret i32 24
b25: ret i32 25
b26: ret i32 26
b27: ret i32 27
b28: ret i32 28
none: ret i32 0
}

; Top-level expression entry
define private ptr @parse_expr(ptr %ps) #0 {
entry:
  %r = call ptr @parse_expr_bp(ptr %ps, i32 1)
  ret ptr %r
}

; Precedence climbing expression parser
define private ptr @parse_expr_bp(ptr %ps, i32 %min_bp) #0 {
entry:
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %ev = load i32, ptr %p_err, align 4
  %has_err = icmp ne i32 %ev, 0
  br i1 %has_err, label %ret_null_early, label %chk_depth

chk_depth:
  %p_rd = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 8
  %rd = load i32, ptr %p_rd, align 4
  %too_deep = icmp sge i32 %rd, 512
  br i1 %too_deep, label %depth_err, label %enter_body

depth_err:
  call void @ps_error(ptr %ps, ptr @.err_nest)
  ret ptr null

ret_null_early:
  ret ptr null

enter_body:
  %rd1 = add i32 %rd, 1
  store i32 %rd1, ptr %p_rd, align 4
  %arena = call ptr @ps_arena(ptr %ps)
  br label %skip_labels

skip_labels:
  ; Handle TLA+ subexpression labels `Label:: expr` and `Label(p1, p2, ...):: expr`
  %lk0 = call i32 @ps_kind(ptr %ps, i64 0)
  %lk1 = call i32 @ps_kind(ptr %ps, i64 1)
  %lk2 = call i32 @ps_kind(ptr %ps, i64 2)
  %l_id = icmp eq i32 %lk0, 10
  %l_c1 = icmp eq i32 %lk1, 69
  %l_c2 = icmp eq i32 %lk2, 69
  %l_a  = and i1 %l_id, %l_c1
  %is_lbl = and i1 %l_a, %l_c2
  br i1 %is_lbl, label %eat_label, label %chk_param_lbl

chk_param_lbl:
  %l_lp = icmp eq i32 %lk1, 60 ; '('
  %l_id_lp = and i1 %l_id, %l_lp
  br i1 %l_id_lp, label %scan_plbl_init, label %after_labels

scan_plbl_init:
  br label %scan_plbl_loop

scan_plbl_loop:
  %pl_idx = phi i64 [ 2, %scan_plbl_init ], [ %pl_next, %scan_plbl_comma ]
  %pl_pk = call i32 @ps_kind(ptr %ps, i64 %pl_idx)
  %pl_is_id = icmp eq i32 %pl_pk, 10
  br i1 %pl_is_id, label %scan_plbl_after_id, label %after_labels

scan_plbl_after_id:
  %pl_a1 = add i64 %pl_idx, 1
  %pl_ak = call i32 @ps_kind(ptr %ps, i64 %pl_a1)
  %pl_is_comma = icmp eq i32 %pl_ak, 68 ; ','
  br i1 %pl_is_comma, label %scan_plbl_comma, label %scan_plbl_chk_rp

scan_plbl_comma:
  %pl_next = add i64 %pl_idx, 2
  br label %scan_plbl_loop

scan_plbl_chk_rp:
  %pl_is_rp = icmp eq i32 %pl_ak, 61 ; ')'
  br i1 %pl_is_rp, label %scan_plbl_chk_dc, label %after_labels

scan_plbl_chk_dc:
  %pl_dc1_i = add i64 %pl_idx, 2
  %pl_dc2_i = add i64 %pl_idx, 3
  %pl_dc1 = call i32 @ps_kind(ptr %ps, i64 %pl_dc1_i)
  %pl_dc2 = call i32 @ps_kind(ptr %ps, i64 %pl_dc2_i)
  %pl_is_d1 = icmp eq i32 %pl_dc1, 69
  %pl_is_d2 = icmp eq i32 %pl_dc2, 69
  %pl_is_dc = and i1 %pl_is_d1, %pl_is_d2
  br i1 %pl_is_dc, label %eat_plbl_init, label %after_labels

eat_plbl_init:
  %pl_total = add i64 %pl_idx, 4
  br label %eat_plbl_loop

eat_plbl_loop:
  %pl_ei = phi i64 [ 0, %eat_plbl_init ], [ %pl_en, %eat_plbl_step ]
  %pl_edone = icmp sge i64 %pl_ei, %pl_total
  br i1 %pl_edone, label %eat_label_inner, label %eat_plbl_step

eat_plbl_step:
  call void @ps_adv(ptr %ps)
  %pl_en = add i64 %pl_ei, 1
  br label %eat_plbl_loop

eat_label:
  call void @ps_adv(ptr %ps) ; eat Label
  call void @ps_adv(ptr %ps) ; eat ':'
  call void @ps_adv(ptr %ps) ; eat ':'
  br label %eat_label_inner

eat_label_inner:
  %lbl_inner = call ptr @parse_expr_bp(ptr %ps, i32 %min_bp)
  store i32 %rd, ptr %p_rd, align 4
  %lbl_ok = icmp ne ptr %lbl_inner, null
  br i1 %lbl_ok, label %mark_label, label %ret_lbl

mark_label:
  %lbl_flp = getelementptr inbounds %AstNode, ptr %lbl_inner, i32 0, i32 3
  %lbl_fl = load i32, ptr %lbl_flp, align 4
  %lbl_fl2 = or i32 %lbl_fl, 131072
  store i32 %lbl_fl2, ptr %lbl_flp, align 4
  br label %ret_lbl

ret_lbl:
  ret ptr %lbl_inner

after_labels:
  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %c0 = call i32 @ps_col(ptr %ps, i64 0)
  %min_col = call i32 @ps_min_col(ptr %ps)

  ; Check for indentation-sensitive vertical junction list (/\' or \/)
  %is_and = icmp eq i32 %k0, 81
  %is_or  = icmp eq i32 %k0, 82
  %is_junc = or i1 %is_and, %is_or
  %col_ok = icmp sgt i32 %c0, %min_col
  %start_junc = and i1 %is_junc, %col_ok
  br i1 %start_junc, label %do_junc, label %do_prefix

do_junc:
  %jnode = call ptr @parse_junction_list(ptr %ps, i32 %k0, i32 %c0)
  %jn_null = icmp eq ptr %jnode, null
  br i1 %jn_null, label %fail, label %infix_loop

do_prefix:
  %lhs0 = call ptr @parse_prefix(ptr %ps)
  %lhs0_null = icmp eq ptr %lhs0, null
  br i1 %lhs0_null, label %fail, label %infix_loop

infix_loop:
  %lhs = phi ptr [ %lhs0, %do_prefix ], [ %jnode, %do_junc ], [ %bin_node, %infix_next ]
  %tk = call i32 @ps_kind(ptr %ps, i64 0)
  %bp = call i32 @infix_bp(i32 %tk)
  %too_low = icmp slt i32 %bp, %min_bp
  br i1 %too_low, label %done, label %chk_col

chk_col:
  %tcol = call i32 @ps_col(ptr %ps, i64 0)
  %mc = call i32 @ps_min_col(ptr %ps)
  %in_col = icmp sgt i32 %tcol, %mc
  br i1 %in_col, label %chk_tlaps_step, label %done

chk_tlaps_step:
  ; Do not consume TLAPS proof step `<n>...` at start of a line (any col) as infix `<`
  %is_lt_tk = icmp eq i32 %tk, 88 ; '<'
  br i1 %is_lt_tk, label %chk_tlaps_bol, label %do_infix
chk_tlaps_bol:
  %t_cur = call ptr @ps_tok_at(ptr %ps, i64 0)
  %p_bol = getelementptr inbounds %Token, ptr %t_cur, i32 0, i32 7
  %bol_v = load i32, ptr %p_bol, align 4
  %is_bol = icmp ne i32 %bol_v, 0
  br i1 %is_bol, label %chk_tlaps_step2, label %do_infix
chk_tlaps_step2:
  %tk_n1 = call i32 @ps_kind(ptr %ps, i64 1)
  %tk_n2 = call i32 @ps_kind(ptr %ps, i64 2)
  %n1_int = icmp eq i32 %tk_n1, 11 ; INT
  %n2_gt  = icmp eq i32 %tk_n2, 90 ; '>'
  %is_pstep = and i1 %n1_int, %n2_gt
  br i1 %is_pstep, label %done, label %do_infix

do_infix:
  %line = call i32 @ps_line(ptr %ps, i64 0)
  %uisym = call i32 @ps_sym(ptr %ps, i64 0)
  %bop  = call i32 @infix_bop(i32 %tk)
  call void @ps_adv(ptr %ps)
  ; Right-associative for => (bp=10); left-associative for others
  %is_rassoc = icmp eq i32 %bp, 10
  %bp_p1 = add i32 %bp, 1
  %rhs_bp = select i1 %is_rassoc, i32 %bp, i32 %bp_p1
  %rhs = call ptr @parse_expr_bp(ptr %ps, i32 %rhs_bp)
  %rhs_null = icmp eq ptr %rhs, null
  br i1 %rhs_null, label %fail, label %infix_kind

infix_kind:
  %is_ui_tok = icmp eq i32 %tk, 120
  br i1 %is_ui_tok, label %infix_user_call, label %infix_bin

infix_user_call:
  %uargs = call ptr @arena_alloc(ptr %arena, i64 16)
  store ptr %lhs, ptr %uargs, align 8
  %ua1 = getelementptr inbounds ptr, ptr %uargs, i64 1
  store ptr %rhs, ptr %ua1, align 8
  %ucall = call ptr @ast_new(ptr %arena, i32 40, i32 %uisym, i32 %line) ; AST_CALL
  %p_uit = getelementptr inbounds %AstNode, ptr %ucall, i32 0, i32 8
  %p_ucn = getelementptr inbounds %AstNode, ptr %ucall, i32 0, i32 9
  store ptr %uargs, ptr %p_uit, align 8
  store i64 2, ptr %p_ucn, align 8
  br label %infix_next

infix_bin:
  %bnode = call ptr @ast_new(ptr %arena, i32 11, i32 %bop, i32 %line)
  %p_c0 = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 6
  store ptr %lhs, ptr %p_c0, align 8
  store ptr %rhs, ptr %p_c1, align 8
  %is_band = icmp eq i32 %bop, 1
  %is_bor  = icmp eq i32 %bop, 2
  %is_bact = or i1 %is_band, %is_bor
  br i1 %is_bact, label %infix_bin_span, label %infix_next
infix_bin_span:
  call void @ast_record_span(ptr %ps, ptr %bnode, i32 %c0)
  br label %infix_next

infix_next:
  %bin_node = phi ptr [ %ucall, %infix_user_call ], [ %bnode, %infix_bin ], [ %bnode, %infix_bin_span ]
  br label %infix_loop

done:
  store i32 %rd, ptr %p_rd, align 4
  ret ptr %lhs

fail:
  store i32 %rd, ptr %p_rd, align 4
  ret ptr null
}

; Parse vertical junction list (/\ or \/) aligned at column %jcol
define private ptr @parse_junction_list(ptr %ps, i32 %jkind, i32 %jcol) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  %outer_min = call i32 @ps_min_col(ptr %ps)
  %buf   = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 64)
  call void @ps_push_col(ptr %ps, i32 %jcol)
  br label %loop

loop:
  %cur_jcol = phi i32 [ %jcol, %entry ], [ %next_jcol, %cont_loop ]
  %is_first = phi i1 [ true, %entry ], [ false, %cont_loop ]
  call void @ps_adv(ptr %ps) ; eat '/\' or '\/'
  %item = call ptr @parse_expr_bp(ptr %ps, i32 1)
  %inull = icmp eq ptr %item, null
  br i1 %inull, label %fail, label %push

push:
  call i32 @buf_push_ptr(ptr %buf, ptr %item)
  %nk = call i32 @ps_kind(ptr %ps, i64 0)
  %nc = call i32 @ps_col(ptr %ps, i64 0)
  %same_k = icmp eq i32 %nk, %jkind
  %same_c = icmp eq i32 %nc, %cur_jcol
  %exact_more = and i1 %same_k, %same_c
  br i1 %exact_more, label %cont_same, label %chk_relax

chk_relax:
  ; TLA+ allows `Op == /\ e1\n  /\ e2` where item 0 started after `==` and item 1 aligns left (outer_min < nc < cur_jcol)
  %gt_outer = icmp sgt i32 %nc, %outer_min
  %lt_cur   = icmp slt i32 %nc, %cur_jcol
  %r1 = and i1 %is_first, %same_k
  %r2 = and i1 %gt_outer, %lt_cur
  %relax = and i1 %r1, %r2
  br i1 %relax, label %do_relax, label %done

do_relax:
  call void @ps_pop_col(ptr %ps)
  call void @ps_push_col(ptr %ps, i32 %nc)
  br label %cont_loop

cont_same:
  br label %cont_loop

cont_loop:
  %next_jcol = phi i32 [ %cur_jcol, %cont_same ], [ %nc, %do_relax ]
  br label %loop

done:
  call void @ps_pop_col(ptr %ps)
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %buf, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 8
  %is_and = icmp eq i32 %jkind, 81
  %ast_k = select i1 %is_and, i32 12, i32 13 ; AST_AND_LIST / AST_OR_LIST
  %node = call ptr @ast_new(ptr %arena, i32 %ast_k, i32 0, i32 %line)
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  store ptr %arr, ptr %p_it, align 8
  store i64 %cnt, ptr %p_cn, align 8
  call void @ast_record_span(ptr %ps, ptr %node, i32 %jcol)
  ret ptr %node

fail:
  call void @ps_pop_col(ptr %ps)
  call void @buf_free(ptr %buf)
  ret ptr null
}

; Prefix & low-precedence expressions (quantifiers, IF, CASE, LET, unary ops, postfix)
define private ptr @parse_prefix(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %k0    = call i32 @ps_kind(ptr %ps, i64 0)
  %line  = call i32 @ps_line(ptr %ps, i64 0)

  switch i32 %k0, label %do_postfix [
    i32 83,  label %u_not        ; ~
    i32 93,  label %u_neg        ; -
    i32 41,  label %u_subset     ; SUBSET
    i32 42,  label %u_union      ; UNION
    i32 40,  label %u_domain     ; DOMAIN
    i32 39,  label %u_enabled    ; ENABLED
    i32 38,  label %u_unchanged  ; UNCHANGED
    i32 112, label %u_box        ; []
    i32 113, label %u_diamond    ; <>
    i32 48,  label %u_wf         ; WF_
    i32 47,  label %u_sf         ; SF_
    i32 110, label %do_forall    ; \A
    i32 111, label %do_exists    ; \E
    i32 36,  label %do_choose    ; CHOOSE
    i32 31,  label %do_if        ; IF
    i32 34,  label %do_case      ; CASE
    i32 29,  label %do_let       ; LET
  ]

u_not:
  call void @ps_adv(ptr %ps)
  %e_not = call ptr @parse_expr_bp(ptr %ps, i32 40)
  %n_not = icmp eq ptr %e_not, null
  br i1 %n_not, label %fail, label %mk_not
mk_not:
  %r_not = call ptr @ast_new(ptr %arena, i32 10, i32 1, i32 %line)
  %p_not = getelementptr inbounds %AstNode, ptr %r_not, i32 0, i32 5
  store ptr %e_not, ptr %p_not, align 8
  ret ptr %r_not

u_neg:
  call void @ps_adv(ptr %ps)
  %e_neg = call ptr @parse_expr_bp(ptr %ps, i32 120)
  %n_neg = icmp eq ptr %e_neg, null
  br i1 %n_neg, label %fail, label %mk_neg
mk_neg:
  %r_neg = call ptr @ast_new(ptr %arena, i32 10, i32 2, i32 %line)
  %p_neg = getelementptr inbounds %AstNode, ptr %r_neg, i32 0, i32 5
  store ptr %e_neg, ptr %p_neg, align 8
  ret ptr %r_neg

u_subset:
  call void @ps_adv(ptr %ps)
  %e_sub = call ptr @parse_expr_bp(ptr %ps, i32 81)
  %n_sub = icmp eq ptr %e_sub, null
  br i1 %n_sub, label %fail, label %mk_sub
mk_sub:
  %r_sub = call ptr @ast_new(ptr %arena, i32 10, i32 3, i32 %line)
  %p_sub = getelementptr inbounds %AstNode, ptr %r_sub, i32 0, i32 5
  store ptr %e_sub, ptr %p_sub, align 8
  ret ptr %r_sub

u_union:
  call void @ps_adv(ptr %ps)
  %e_uni = call ptr @parse_expr_bp(ptr %ps, i32 80)
  %n_uni = icmp eq ptr %e_uni, null
  br i1 %n_uni, label %fail, label %mk_uni
mk_uni:
  %r_uni = call ptr @ast_new(ptr %arena, i32 10, i32 4, i32 %line)
  %p_uni = getelementptr inbounds %AstNode, ptr %r_uni, i32 0, i32 5
  store ptr %e_uni, ptr %p_uni, align 8
  ret ptr %r_uni

u_domain:
  call void @ps_adv(ptr %ps)
  %e_dom = call ptr @parse_expr_bp(ptr %ps, i32 90)
  %n_dom = icmp eq ptr %e_dom, null
  br i1 %n_dom, label %fail, label %mk_dom
mk_dom:
  %r_dom = call ptr @ast_new(ptr %arena, i32 10, i32 5, i32 %line)
  %p_dom = getelementptr inbounds %AstNode, ptr %r_dom, i32 0, i32 5
  store ptr %e_dom, ptr %p_dom, align 8
  ret ptr %r_dom

u_enabled:
  call void @ps_adv(ptr %ps)
  %e_en = call ptr @parse_expr_bp(ptr %ps, i32 40)
  %n_en = icmp eq ptr %e_en, null
  br i1 %n_en, label %fail, label %mk_en
mk_en:
  %r_en = call ptr @ast_new(ptr %arena, i32 10, i32 6, i32 %line)
  %p_en = getelementptr inbounds %AstNode, ptr %r_en, i32 0, i32 5
  store ptr %e_en, ptr %p_en, align 8
  ret ptr %r_en

u_unchanged:
  call void @ps_adv(ptr %ps)
  %e_un = call ptr @parse_postfix(ptr %ps)
  %n_un = icmp eq ptr %e_un, null
  br i1 %n_un, label %fail, label %mk_un
mk_un:
  %r_un = call ptr @ast_new(ptr %arena, i32 18, i32 0, i32 %line) ; AST_UNCHANGED
  %p_un = getelementptr inbounds %AstNode, ptr %r_un, i32 0, i32 5
  store ptr %e_un, ptr %p_un, align 8
  ret ptr %r_un

u_box:
  call void @ps_adv(ptr %ps)
  %e_bx = call ptr @parse_expr_bp(ptr %ps, i32 40)
  %n_bx = icmp eq ptr %e_bx, null
  br i1 %n_bx, label %fail, label %mk_bx
mk_bx:
  %r_bx = call ptr @ast_new(ptr %arena, i32 46, i32 8, i32 %line) ; AST_TEMPORAL(UOP_BOX)
  %p_bx = getelementptr inbounds %AstNode, ptr %r_bx, i32 0, i32 5
  store ptr %e_bx, ptr %p_bx, align 8
  ret ptr %r_bx

u_diamond:
  call void @ps_adv(ptr %ps)
  %e_dm = call ptr @parse_expr_bp(ptr %ps, i32 40)
  %n_dm = icmp eq ptr %e_dm, null
  br i1 %n_dm, label %fail, label %mk_dm
mk_dm:
  %r_dm = call ptr @ast_new(ptr %arena, i32 46, i32 9, i32 %line) ; AST_TEMPORAL(UOP_DIAMOND)
  %p_dm = getelementptr inbounds %AstNode, ptr %r_dm, i32 0, i32 5
  store ptr %e_dm, ptr %p_dm, align 8
  ret ptr %r_dm

u_wf:
  %rwf = call ptr @parse_fairness(ptr %ps, i32 10)
  ret ptr %rwf

u_sf:
  %rsf = call ptr @parse_fairness(ptr %ps, i32 11)
  ret ptr %rsf

do_forall:
  %rfa = call ptr @parse_quant(ptr %ps, i32 1)
  ret ptr %rfa

do_exists:
  %rex = call ptr @parse_quant(ptr %ps, i32 2)
  ret ptr %rex

do_choose:
  %rch = call ptr @parse_choose(ptr %ps)
  ret ptr %rch

do_if:
  %rif = call ptr @parse_if(ptr %ps)
  ret ptr %rif

do_case:
  %rcs = call ptr @parse_case(ptr %ps)
  ret ptr %rcs

do_let:
  %rlt = call ptr @parse_let(ptr %ps)
  ret ptr %rlt

do_postfix:
  %rp = call ptr @parse_postfix(ptr %ps)
  ret ptr %rp

fail:
  ret ptr null
}

; Parse action/fairness subscript: bare IDENT (without consuming '(') or <<...>>
define private ptr @parse_subscript(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %k0    = call i32 @ps_kind(ptr %ps, i64 0)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  %is_id = icmp eq i32 %k0, 10
  br i1 %is_id, label %sub_id, label %sub_other
sub_id:
  %sym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %n0 = call ptr @ast_new(ptr %arena, i32 4, i32 %sym, i32 %line)
  br label %sub_bang_loop
sub_bang_loop:
  %cur = phi ptr [ %n0, %sub_id ], [ %mr, %sub_mk_mr ]
  %cur_sym = phi i32 [ %sym, %sub_id ], [ %op_sym, %sub_mk_mr ]
  %bk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_bang = icmp eq i32 %bk, 71 ; '!'
  br i1 %is_bang, label %sub_bang_step, label %sub_done
sub_bang_step:
  %bline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '!'
  %op_sym = call i32 @ps_sym(ptr %ps, i64 0)
  %bok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %bok, label %sub_mk_mr, label %sub_fail
sub_mk_mr:
  %mr = call ptr @ast_new(ptr %arena, i32 41, i32 %cur_sym, i32 %bline) ; AST_MODULE_REF
  %p_miv = getelementptr inbounds %AstNode, ptr %mr, i32 0, i32 4
  %p_mc0 = getelementptr inbounds %AstNode, ptr %mr, i32 0, i32 5
  %op_sym64 = sext i32 %op_sym to i64
  store i64 %op_sym64, ptr %p_miv, align 8
  store ptr %cur, ptr %p_mc0, align 8
  br label %sub_bang_loop
sub_done:
  ret ptr %cur
sub_fail:
  ret ptr null
sub_other:
  %r = call ptr @parse_primary(ptr %ps)
  ret ptr %r
}

; WF_vars(action) / SF_vars(action)
define private ptr @parse_fairness(ptr %ps, i32 %fkind) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat WF_ or SF_
  %vars = call ptr @parse_subscript(ptr %ps)
  %vn = icmp eq ptr %vars, null
  br i1 %vn, label %fail, label %lp
lp:
  %lp_ok = call i1 @ps_expect(ptr %ps, i32 60) ; '('
  br i1 %lp_ok, label %body, label %fail
body:
  call void @ps_push_col(ptr %ps, i32 0)
  %act = call ptr @parse_expr(ptr %ps)
  call void @ps_pop_col(ptr %ps)
  %an = icmp eq ptr %act, null
  br i1 %an, label %fail, label %rp
rp:
  %rp_ok = call i1 @ps_expect(ptr %ps, i32 61) ; ')'
  br i1 %rp_ok, label %build, label %fail
build:
  %node = call ptr @ast_new(ptr %arena, i32 46, i32 %fkind, i32 %line)
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  store ptr %act, ptr %p_c0, align 8
  store ptr %vars, ptr %p_c1, align 8
  ret ptr %node
fail:
  ret ptr null
}

; \A / \E bounds : body
define private ptr @parse_quant(ptr %ps, i32 %qkind) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  %qcol  = call i32 @ps_col(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat \A or \E
  %bcnt_p = alloca i64, align 8
  %bounds = call ptr @parse_bound_list(ptr %ps, i1 true, ptr %bcnt_p)
  %bn = icmp eq ptr %bounds, null
  br i1 %bn, label %fail, label %col
col:
  %cok = call i1 @ps_expect(ptr %ps, i32 69) ; ':'
  br i1 %cok, label %body, label %fail
body:
  %b = call ptr @parse_expr(ptr %ps)
  %bnull = icmp eq ptr %b, null
  br i1 %bnull, label %fail, label %build
build:
  %bcnt = load i64, ptr %bcnt_p, align 8
  %node = call ptr @ast_new(ptr %arena, i32 20, i32 %qkind, i32 %line) ; AST_QUANT
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  store ptr %b, ptr %p_c0, align 8
  store ptr %bounds, ptr %p_it, align 8
  store i64 %bcnt, ptr %p_cn, align 8
  call void @ast_record_span(ptr %ps, ptr %node, i32 %qcol)
  ret ptr %node
fail:
  ret ptr null
}

; CHOOSE x [\in S] : body
define private ptr @parse_choose(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat CHOOSE
  %bnd = call ptr @parse_bound(ptr %ps, i1 true)
  %bn = icmp eq ptr %bnd, null
  br i1 %bn, label %fail, label %col
col:
  %cok = call i1 @ps_expect(ptr %ps, i32 69) ; ':'
  br i1 %cok, label %body, label %fail
body:
  %b = call ptr @parse_expr(ptr %ps)
  %bnull = icmp eq ptr %b, null
  br i1 %bnull, label %fail, label %build
build:
  %node = call ptr @ast_new(ptr %arena, i32 21, i32 0, i32 %line) ; AST_CHOOSE
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  store ptr %bnd, ptr %p_c0, align 8
  store ptr %b, ptr %p_c1, align 8
  ret ptr %node
fail:
  ret ptr null
}

; IF cond THEN e1 ELSE e2
define private ptr @parse_if(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat IF
  %cond = call ptr @parse_expr(ptr %ps)
  %cn = icmp eq ptr %cond, null
  br i1 %cn, label %fail, label %then_kw
then_kw:
  %tok = call i1 @ps_expect(ptr %ps, i32 32) ; THEN
  br i1 %tok, label %then_e, label %fail
then_e:
  %e1 = call ptr @parse_expr(ptr %ps)
  %e1n = icmp eq ptr %e1, null
  br i1 %e1n, label %fail, label %else_kw
else_kw:
  %eok = call i1 @ps_expect(ptr %ps, i32 33) ; ELSE
  br i1 %eok, label %else_e, label %fail
else_e:
  %e2 = call ptr @parse_expr(ptr %ps)
  %e2n = icmp eq ptr %e2, null
  br i1 %e2n, label %fail, label %build
build:
  %node = call ptr @ast_new(ptr %arena, i32 14, i32 0, i32 %line) ; AST_IF
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  store ptr %cond, ptr %p_c0, align 8
  store ptr %e1, ptr %p_c1, align 8
  store ptr %e2, ptr %p_c2, align 8
  ret ptr %node
fail:
  ret ptr null
}

; CASE p1 -> e1 [] p2 -> e2 [[] OTHER -> eN]
define private ptr @parse_case(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat CASE
  %arms = alloca %Buf, align 8
  call i32 @buf_init(ptr %arms, i64 64)
  br label %arm_loop

arm_loop:
  %aline = call i32 @ps_line(ptr %ps, i64 0)
  %guard = call ptr @parse_expr(ptr %ps)
  %gn = icmp eq ptr %guard, null
  br i1 %gn, label %fail, label %arr_kw
arr_kw:
  %aok = call i1 @ps_expect(ptr %ps, i32 108) ; '->'
  br i1 %aok, label %res_e, label %fail
res_e:
  %res = call ptr @parse_expr(ptr %ps)
  %rn = icmp eq ptr %res, null
  br i1 %rn, label %fail, label %mk_arm
mk_arm:
  %arm = call ptr @ast_new(ptr %arena, i32 16, i32 0, i32 %aline) ; AST_CASE_ARM
  %pa0 = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 5
  %pa1 = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  store ptr %guard, ptr %pa0, align 8
  store ptr %res, ptr %pa1, align 8
  call i32 @buf_push_ptr(ptr %arms, ptr %arm)

  %nk = call i32 @ps_kind(ptr %ps, i64 0)
  %nc = call i32 @ps_col(ptr %ps, i64 0)
  %mc = call i32 @ps_min_col(ptr %ps)
  %is_sep = icmp eq i32 %nk, 112 ; TOK_BOX '[]'
  %col_ok = icmp sgt i32 %nc, %mc
  %more = and i1 %is_sep, %col_ok
  br i1 %more, label %eat_sep, label %done_no_other

eat_sep:
  call void @ps_adv(ptr %ps) ; eat '[]'
  %ko = call i32 @ps_kind(ptr %ps, i64 0)
  %is_other = icmp eq i32 %ko, 35 ; TOK_OTHER
  br i1 %is_other, label %parse_other, label %arm_loop

parse_other:
  call void @ps_adv(ptr %ps) ; eat OTHER
  %ook = call i1 @ps_expect(ptr %ps, i32 108) ; '->'
  br i1 %ook, label %other_e, label %fail
other_e:
  %oe = call ptr @parse_expr(ptr %ps)
  %oen = icmp eq ptr %oe, null
  br i1 %oen, label %fail, label %build

done_no_other:
  br label %build

build:
  %other_node = phi ptr [ %oe, %other_e ], [ null, %done_no_other ]
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %arms, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 8
  %node = call ptr @ast_new(ptr %arena, i32 15, i32 0, i32 %line) ; AST_CASE
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  store ptr %other_node, ptr %p_c2, align 8
  store ptr %arr, ptr %p_it, align 8
  store i64 %cnt, ptr %p_cn, align 8
  ret ptr %node

fail:
  call void @buf_free(ptr %arms)
  ret ptr null
}

; LET defs... IN body
define private ptr @parse_let(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat LET
  %defs = alloca %Buf, align 8
  call i32 @buf_init(ptr %defs, i64 64)
  br label %def_loop

def_loop:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_in = icmp eq i32 %k, 30 ; TOK_IN
  br i1 %is_in, label %eat_in, label %chk_rec

chk_rec:
  %is_rec = icmp eq i32 %k, 46 ; TOK_RECURSIVE
  br i1 %is_rec, label %skip_rec, label %parse_one

skip_rec:
  call void @ps_adv(ptr %ps)
  br label %rec_loop
rec_loop:
  %rk = call i32 @ps_kind(ptr %ps, i64 0)
  %r_id = icmp eq i32 %rk, 10
  br i1 %r_id, label %rec_eat_id, label %def_loop
rec_eat_id:
  call void @ps_adv(ptr %ps)
  %rk2 = call i32 @ps_kind(ptr %ps, i64 0)
  %r_lp = icmp eq i32 %rk2, 60
  br i1 %r_lp, label %rec_ho, label %rec_cm
rec_ho:
  call void @ps_adv(ptr %ps)
  br label %rho_l
rho_l:
  %rhk = call i32 @ps_kind(ptr %ps, i64 0)
  %rh_rp = icmp eq i32 %rhk, 61
  %rh_eof = icmp eq i32 %rhk, 0
  %rh_d = or i1 %rh_rp, %rh_eof
  br i1 %rh_d, label %rho_e, label %rho_s
rho_s:
  call void @ps_adv(ptr %ps)
  br label %rho_l
rho_e:
  call i1 @ps_expect(ptr %ps, i32 61)
  br label %rec_cm
rec_cm:
  %rk3 = call i32 @ps_kind(ptr %ps, i64 0)
  %r_c = icmp eq i32 %rk3, 68
  br i1 %r_c, label %rec_eat_c, label %def_loop
rec_eat_c:
  call void @ps_adv(ptr %ps)
  br label %rec_loop

parse_one:
  %is_eof = icmp eq i32 %k, 0
  br i1 %is_eof, label %fail, label %chk_let_inst
chk_let_inst:
  %is_li = call i1 @ps_is_inst_def(ptr %ps)
  br i1 %is_li, label %do_let_inst, label %do_def
do_let_inst:
  %lisym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %lik = call i32 @ps_kind(ptr %ps, i64 0)
  %li_lp = icmp eq i32 %lik, 60
  br i1 %li_lp, label %li_eat_p, label %li_eat_def
li_eat_p:
  %li_pcnt = alloca i64, align 8
  call ptr @parse_param_list(ptr %ps, ptr %li_pcnt)
  br label %li_eat_def
li_eat_def:
  call void @ps_adv(ptr %ps) ; eat '=='
  %li_node = call ptr @parse_instance(ptr %ps, i32 %lisym, i32 0)
  %li_null = icmp eq ptr %li_node, null
  br i1 %li_null, label %fail, label %push_let_inst
push_let_inst:
  call i32 @buf_push_ptr(ptr %defs, ptr %li_node)
  br label %def_loop
do_def:
  %d = call ptr @parse_op_def(ptr %ps, i32 0)
  %dn = icmp eq ptr %d, null
  br i1 %dn, label %fail, label %push_def
push_def:
  call i32 @buf_push_ptr(ptr %defs, ptr %d)
  br label %def_loop

eat_in:
  call void @ps_adv(ptr %ps) ; eat IN
  %body = call ptr @parse_expr(ptr %ps)
  %bn = icmp eq ptr %body, null
  br i1 %bn, label %fail, label %build

build:
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %defs, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 8
  %node = call ptr @ast_new(ptr %arena, i32 17, i32 0, i32 %line) ; AST_LET
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  store ptr %body, ptr %p_c0, align 8
  store ptr %arr, ptr %p_it, align 8
  store i64 %cnt, ptr %p_cn, align 8
  ret ptr %node

fail:
  call void @buf_free(ptr %defs)
  ret ptr null
}

; Postfix operators: .field, [args...], ', !op[(args...)]
define private ptr @parse_postfix(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %base = call ptr @parse_primary(ptr %ps)
  %bn = icmp eq ptr %base, null
  br i1 %bn, label %fail, label %loop

loop:
  %cur = phi ptr [ %base, %entry ], [ %next_node, %cont ]
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %tcol = call i32 @ps_col(ptr %ps, i64 0)
  %mc = call i32 @ps_min_col(ptr %ps)
  %col_ok = icmp sgt i32 %tcol, %mc
  br i1 %col_ok, label %chk_post, label %done

chk_post:
  switch i32 %k, label %done [
    i32 70,  label %do_dot    ; '.'
    i32 62,  label %do_app    ; '['
    i32 73,  label %do_prime  ; '''
    i32 71,  label %do_bang   ; '!'
    i32 121, label %do_postop ; '^+'
    i32 122, label %do_postop ; '^*'
  ]

do_postop:
  %poline = call i32 @ps_line(ptr %ps, i64 0)
  %posym  = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %poargs = call ptr @arena_alloc(ptr %arena, i64 8)
  store ptr %cur, ptr %poargs, align 8
  %po_n = call ptr @ast_new(ptr %arena, i32 40, i32 %posym, i32 %poline) ; AST_CALL
  %p_poit = getelementptr inbounds %AstNode, ptr %po_n, i32 0, i32 8
  %p_pocn = getelementptr inbounds %AstNode, ptr %po_n, i32 0, i32 9
  store ptr %poargs, ptr %p_poit, align 8
  store i64 1, ptr %p_pocn, align 8
  br label %cont

do_dot:
  %dline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %fsym = call i32 @ps_sym(ptr %ps, i64 0)
  %fok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %fok, label %mk_dot, label %fail
mk_dot:
  %dot_n = call ptr @ast_new(ptr %arena, i32 33, i32 %fsym, i32 %dline) ; AST_FIELD_ACCESS
  %p_dc0 = getelementptr inbounds %AstNode, ptr %dot_n, i32 0, i32 5
  store ptr %cur, ptr %p_dc0, align 8
  br label %cont

do_app:
  %aline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '['
  call void @ps_push_col(ptr %ps, i32 0)
  %abuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %abuf, i64 32)
  br label %app_loop
app_loop:
  %arg = call ptr @parse_expr(ptr %ps)
  %an = icmp eq ptr %arg, null
  br i1 %an, label %app_fail, label %app_push
app_push:
  call i32 @buf_push_ptr(ptr %abuf, ptr %arg)
  %ak = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %ak, 68
  br i1 %is_cm, label %app_cm, label %app_close
app_cm:
  call void @ps_adv(ptr %ps)
  br label %app_loop
app_close:
  call void @ps_pop_col(ptr %ps)
  %rb_ok = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %rb_ok, label %mk_app, label %app_fail2
app_fail:
  call void @ps_pop_col(ptr %ps)
  br label %app_fail2
app_fail2:
  call void @buf_free(ptr %abuf)
  br label %fail
mk_app:
  %abytes_p = alloca i64, align 8
  %aarr = call ptr @buf_to_arena(ptr %arena, ptr %abuf, ptr %abytes_p)
  %abytes = load i64, ptr %abytes_p, align 8
  %acnt = udiv i64 %abytes, 8
  %app_n = call ptr @ast_new(ptr %arena, i32 36, i32 0, i32 %aline) ; AST_FUNC_APP
  %p_ac0 = getelementptr inbounds %AstNode, ptr %app_n, i32 0, i32 5
  %p_ait = getelementptr inbounds %AstNode, ptr %app_n, i32 0, i32 8
  %p_acn = getelementptr inbounds %AstNode, ptr %app_n, i32 0, i32 9
  store ptr %cur, ptr %p_ac0, align 8
  store ptr %aarr, ptr %p_ait, align 8
  store i64 %acnt, ptr %p_acn, align 8
  br label %cont

do_prime:
  %pline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %pr_n = call ptr @ast_new(ptr %arena, i32 5, i32 0, i32 %pline) ; AST_PRIME
  %p_pc0 = getelementptr inbounds %AstNode, ptr %pr_n, i32 0, i32 5
  store ptr %cur, ptr %p_pc0, align 8
  br label %cont

do_bang:
  %bline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '!'
  %bk_after = call i32 @ps_kind(ptr %ps, i64 0)
  %is_b_int = icmp eq i32 %bk_after, 11 ; Op!1, Op!2 subexpr index
  br i1 %is_b_int, label %bang_int_sub, label %chk_b_colon
bang_int_sub:
  %b_idx = call i64 @ps_int(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %p_bis = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %bi_sym = load i32, ptr %p_bis, align 4
  %bi_mr = call ptr @ast_new(ptr %arena, i32 41, i32 %bi_sym, i32 %bline)
  %p_bifl = getelementptr inbounds %AstNode, ptr %bi_mr, i32 0, i32 3
  %p_biiv = getelementptr inbounds %AstNode, ptr %bi_mr, i32 0, i32 4
  %p_bic0 = getelementptr inbounds %AstNode, ptr %bi_mr, i32 0, i32 5
  store i32 1, ptr %p_bifl, align 4
  store i64 %b_idx, ptr %p_biiv, align 8
  store ptr %cur, ptr %p_bic0, align 8
  br label %cont
chk_b_colon:
  %is_b_col = icmp eq i32 %bk_after, 69 ; Op!: theorem/assume reference
  br i1 %is_b_col, label %bang_col_sub, label %bang_ident_sub
bang_col_sub:
  call void @ps_adv(ptr %ps)
  %p_bcs = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %bc_sym = load i32, ptr %p_bcs, align 4
  %bc_mr = call ptr @ast_new(ptr %arena, i32 41, i32 %bc_sym, i32 %bline)
  %p_bcfl = getelementptr inbounds %AstNode, ptr %bc_mr, i32 0, i32 3
  %p_bcc0 = getelementptr inbounds %AstNode, ptr %bc_mr, i32 0, i32 5
  store i32 2, ptr %p_bcfl, align 4
  store ptr %cur, ptr %p_bcc0, align 8
  br label %cont
bang_ident_sub:
  %op_sym = call i32 @ps_sym(ptr %ps, i64 0)
  %bok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %bok, label %bang_args, label %fail
bang_args:
  %p_ckind = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 0
  %ckind = load i32, ptr %p_ckind, align 4
  %is_chained = icmp eq i32 %ckind, 41 ; AST_MODULE_REF
  br i1 %is_chained, label %bang_chain_sym, label %bang_plain_sym
bang_chain_sym:
  %p_civ = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 4
  %civ64 = load i64, ptr %p_civ, align 8
  %csym = trunc i64 %civ64 to i32
  br label %bang_got_sym
bang_plain_sym:
  %p_isym = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %psym_v = load i32, ptr %p_isym, align 4
  br label %bang_got_sym
bang_got_sym:
  %inst_sym = phi i32 [ %csym, %bang_chain_sym ], [ %psym_v, %bang_plain_sym ]
  %bk = call i32 @ps_kind(ptr %ps, i64 0)
  %has_lp = icmp eq i32 %bk, 60 ; '('
  br i1 %has_lp, label %bang_parse_args, label %bang_no_args
bang_parse_args:
  %bcnt_p = alloca i64, align 8
  %barr = call ptr @parse_arg_list(ptr %ps, ptr %bcnt_p)
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %ev = load i32, ptr %p_err, align 4
  %he = icmp ne i32 %ev, 0
  br i1 %he, label %fail, label %bang_ld_cnt
bang_ld_cnt:
  %bcnt_v = load i64, ptr %bcnt_p, align 8
  br label %mk_bang
bang_no_args:
  br label %mk_bang
mk_bang:
  %m_arr = phi ptr [ %barr, %bang_ld_cnt ], [ null, %bang_no_args ]
  %m_cnt = phi i64 [ %bcnt_v, %bang_ld_cnt ], [ 0, %bang_no_args ]
  %mr_n = call ptr @ast_new(ptr %arena, i32 41, i32 %inst_sym, i32 %bline) ; AST_MODULE_REF
  %p_miv = getelementptr inbounds %AstNode, ptr %mr_n, i32 0, i32 4
  %p_mc0 = getelementptr inbounds %AstNode, ptr %mr_n, i32 0, i32 5
  %p_mit = getelementptr inbounds %AstNode, ptr %mr_n, i32 0, i32 8
  %p_mcn = getelementptr inbounds %AstNode, ptr %mr_n, i32 0, i32 9
  %op_sym64 = sext i32 %op_sym to i64
  store i64 %op_sym64, ptr %p_miv, align 8
  store ptr %cur, ptr %p_mc0, align 8
  store ptr %m_arr, ptr %p_mit, align 8
  store i64 %m_cnt, ptr %p_mcn, align 8
  br label %cont

cont:
  %next_node = phi ptr [ %dot_n, %mk_dot ], [ %app_n, %mk_app ], [ %pr_n, %do_prime ], [ %bi_mr, %bang_int_sub ], [ %bc_mr, %bang_col_sub ], [ %mr_n, %mk_bang ], [ %po_n, %do_postop ]
  br label %loop

done:
  ret ptr %cur

fail:
  ret ptr null
}

; Parse `(arg1, arg2, ...)` into arena %AstNode*[]
define private ptr @parse_arg_list(ptr %ps, ptr %out_cnt) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  call void @ps_adv(ptr %ps) ; eat '('
  call void @ps_push_col(ptr %ps, i32 0)
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 32)
  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_rp = icmp eq i32 %k0, 61
  br i1 %is_rp, label %close, label %loop

loop:
  ; Check for bare infix operator passed as higher-order argument, e.g. FoldFunctionOnSet(+, 0, f, S)
  %ak0 = call i32 @ps_kind(ptr %ps, i64 0)
  %ak1 = call i32 @ps_kind(ptr %ps, i64 1)
  %a1_cm = icmp eq i32 %ak1, 68 ; ','
  %a1_rp = icmp eq i32 %ak1, 61 ; ')'
  %a1_end = or i1 %a1_cm, %a1_rp
  %a_bp = call i32 @infix_bp(i32 %ak0)
  %a_is_op = icmp sgt i32 %a_bp, 0
  %is_bare_op = and i1 %a1_end, %a_is_op
  br i1 %is_bare_op, label %arg_bare_op, label %arg_normal

arg_bare_op:
  %aline = call i32 @ps_line(ptr %ps, i64 0)
  %asym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat operator token
  %sa = call i32 @intern_str(ptr @.str_opa, i64 6)
  %sb = call i32 @intern_str(ptr @.str_opb, i64 6)
  %na = call ptr @ast_new(ptr %arena, i32 4, i32 %sa, i32 %aline)
  %nb = call ptr @ast_new(ptr %arena, i32 4, i32 %sb, i32 %aline)
  %is_ui_arg = icmp eq i32 %ak0, 120
  br i1 %is_ui_arg, label %arg_op_call, label %arg_op_bin
arg_op_call:
  %ca_arr = call ptr @arena_alloc(ptr %arena, i64 16)
  store ptr %na, ptr %ca_arr, align 8
  %ca1 = getelementptr inbounds ptr, ptr %ca_arr, i64 1
  store ptr %nb, ptr %ca1, align 8
  %c_body = call ptr @ast_new(ptr %arena, i32 40, i32 %asym, i32 %aline)
  %p_cait = getelementptr inbounds %AstNode, ptr %c_body, i32 0, i32 8
  %p_cacn = getelementptr inbounds %AstNode, ptr %c_body, i32 0, i32 9
  store ptr %ca_arr, ptr %p_cait, align 8
  store i64 2, ptr %p_cacn, align 8
  br label %arg_op_wrap
arg_op_bin:
  %abop = call i32 @infix_bop(i32 %ak0)
  %b_body = call ptr @ast_new(ptr %arena, i32 11, i32 %abop, i32 %aline)
  %p_bc0 = getelementptr inbounds %AstNode, ptr %b_body, i32 0, i32 5
  %p_bc1 = getelementptr inbounds %AstNode, ptr %b_body, i32 0, i32 6
  store ptr %na, ptr %p_bc0, align 8
  store ptr %nb, ptr %p_bc1, align 8
  br label %arg_op_wrap
arg_op_wrap:
  %op_body = phi ptr [ %c_body, %arg_op_call ], [ %b_body, %arg_op_bin ]
  %op_pars = call ptr @arena_alloc(ptr %arena, i64 8)
  store i32 %sa, ptr %op_pars, align 4
  %op_p1 = getelementptr inbounds i32, ptr %op_pars, i64 1
  store i32 %sb, ptr %op_p1, align 4
  %lam_op = call ptr @ast_new(ptr %arena, i32 42, i32 0, i32 %aline)
  %p_lbc0 = getelementptr inbounds %AstNode, ptr %lam_op, i32 0, i32 5
  %p_lbit = getelementptr inbounds %AstNode, ptr %lam_op, i32 0, i32 8
  %p_lbcn = getelementptr inbounds %AstNode, ptr %lam_op, i32 0, i32 9
  store ptr %op_body, ptr %p_lbc0, align 8
  store ptr %op_pars, ptr %p_lbit, align 8
  store i64 2, ptr %p_lbcn, align 8
  br label %push

arg_normal:
  %e_norm = call ptr @parse_expr(ptr %ps)
  %en = icmp eq ptr %e_norm, null
  br i1 %en, label %fail, label %push
push:
  %e = phi ptr [ %lam_op, %arg_op_wrap ], [ %e_norm, %arg_normal ]
  call i32 @buf_push_ptr(ptr %buf, ptr %e)
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %k, 68
  br i1 %is_cm, label %eat_cm, label %close
eat_cm:
  call void @ps_adv(ptr %ps)
  br label %loop

close:
  call void @ps_pop_col(ptr %ps)
  %rok = call i1 @ps_expect(ptr %ps, i32 61)
  br i1 %rok, label %done, label %fail2

done:
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %buf, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 8
  store i64 %cnt, ptr %out_cnt, align 8
  ret ptr %arr

fail:
  call void @ps_pop_col(ptr %ps)
  br label %fail2
fail2:
  call void @buf_free(ptr %buf)
  store i64 0, ptr %out_cnt, align 8
  ret ptr null
}

; Primary expressions: literals, idents, LAMBDA, calls, (...), <<...>>, {...}, [...]
define private ptr @parse_primary(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %k0    = call i32 @ps_kind(ptr %ps, i64 0)
  %line  = call i32 @ps_line(ptr %ps, i64 0)

  switch i32 %k0, label %bad [
    i32 11, label %p_int
    i32 43, label %p_true
    i32 44, label %p_false
    i32 45, label %p_boolean
    i32 12, label %p_str
    i32 72, label %p_at
    i32 10, label %p_ident
    i32 60, label %p_paren
    i32 66, label %p_tuple
    i32 64, label %p_set
    i32 62, label %p_bracket
  ]

p_int:
  %iv = call i64 @ps_int(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %ni = call ptr @ast_new(ptr %arena, i32 1, i32 0, i32 %line) ; AST_INT
  %pi = getelementptr inbounds %AstNode, ptr %ni, i32 0, i32 4
  store i64 %iv, ptr %pi, align 8
  ret ptr %ni

p_true:
  call void @ps_adv(ptr %ps)
  %nt = call ptr @ast_new(ptr %arena, i32 2, i32 0, i32 %line) ; AST_BOOL
  %pt = getelementptr inbounds %AstNode, ptr %nt, i32 0, i32 4
  store i64 1, ptr %pt, align 8
  ret ptr %nt

p_false:
  call void @ps_adv(ptr %ps)
  %nf = call ptr @ast_new(ptr %arena, i32 2, i32 0, i32 %line) ; AST_BOOL
  ret ptr %nf

p_boolean:
  %bsym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %nb = call ptr @ast_new(ptr %arena, i32 4, i32 %bsym, i32 %line) ; AST_IDENT("BOOLEAN")
  ret ptr %nb

p_str:
  %ssym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %ns = call ptr @ast_new(ptr %arena, i32 3, i32 %ssym, i32 %line) ; AST_STR
  ret ptr %ns

p_at:
  call void @ps_adv(ptr %ps)
  %na = call ptr @ast_new(ptr %arena, i32 6, i32 0, i32 %line) ; AST_AT
  ret ptr %na

p_ident:
  %is_lam = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.str_LAMBDA, i64 6)
  br i1 %is_lam, label %do_lambda, label %normal_ident

do_lambda:
  call void @ps_adv(ptr %ps) ; eat LAMBDA
  %lbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %lbuf, i64 32)
  br label %lam_loop
lam_loop:
  %lsym = call i32 @ps_sym(ptr %ps, i64 0)
  %lok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %lok, label %lam_push, label %lam_fail
lam_push:
  call void @buf_push_i32(ptr %lbuf, i32 %lsym)
  %lk = call i32 @ps_kind(ptr %ps, i64 0)
  %l_cm = icmp eq i32 %lk, 68
  br i1 %l_cm, label %lam_cm, label %lam_col
lam_cm:
  call void @ps_adv(ptr %ps)
  br label %lam_loop
lam_col:
  %lcok = call i1 @ps_expect(ptr %ps, i32 69) ; ':'
  br i1 %lcok, label %lam_body, label %lam_fail
lam_body:
  %lbody = call ptr @parse_expr(ptr %ps)
  %lbn = icmp eq ptr %lbody, null
  br i1 %lbn, label %lam_fail, label %lam_build
lam_build:
  %lbytes_p = alloca i64, align 8
  %larr = call ptr @buf_to_arena(ptr %arena, ptr %lbuf, ptr %lbytes_p)
  %lbytes = load i64, ptr %lbytes_p, align 8
  %lcnt = udiv i64 %lbytes, 4
  %lnode = call ptr @ast_new(ptr %arena, i32 42, i32 0, i32 %line) ; AST_OP_DEF (op_or_sym=0 -> LAMBDA)
  %p_lc0 = getelementptr inbounds %AstNode, ptr %lnode, i32 0, i32 5
  %p_lit = getelementptr inbounds %AstNode, ptr %lnode, i32 0, i32 8
  %p_lcn = getelementptr inbounds %AstNode, ptr %lnode, i32 0, i32 9
  store ptr %lbody, ptr %p_lc0, align 8
  store ptr %larr, ptr %p_lit, align 8
  store i64 %lcnt, ptr %p_lcn, align 8
  ret ptr %lnode
lam_fail:
  call void @buf_free(ptr %lbuf)
  ret ptr null

normal_ident:
  %idcol = call i32 @ps_col(ptr %ps, i64 0)
  %isym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %nk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_call = icmp eq i32 %nk, 60 ; '('
  br i1 %is_call, label %do_call, label %plain_id

do_call:
  %ccnt_p = alloca i64, align 8
  %carr = call ptr @parse_arg_list(ptr %ps, ptr %ccnt_p)
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %ev = load i32, ptr %p_err, align 4
  %he = icmp ne i32 %ev, 0
  br i1 %he, label %ret_null, label %mk_call
mk_call:
  %ccnt = load i64, ptr %ccnt_p, align 8
  %cn = call ptr @ast_new(ptr %arena, i32 40, i32 %isym, i32 %line) ; AST_CALL
  %p_cit = getelementptr inbounds %AstNode, ptr %cn, i32 0, i32 8
  %p_ccn = getelementptr inbounds %AstNode, ptr %cn, i32 0, i32 9
  store ptr %carr, ptr %p_cit, align 8
  store i64 %ccnt, ptr %p_ccn, align 8
  call void @ast_record_span(ptr %ps, ptr %cn, i32 %idcol)
  ret ptr %cn

plain_id:
  %idn = call ptr @ast_new(ptr %arena, i32 4, i32 %isym, i32 %line) ; AST_IDENT
  ret ptr %idn

p_paren:
  call void @ps_adv(ptr %ps) ; eat '('
  call void @ps_push_col(ptr %ps, i32 0)
  %pe = call ptr @parse_expr(ptr %ps)
  call void @ps_pop_col(ptr %ps)
  %pen = icmp eq ptr %pe, null
  br i1 %pen, label %ret_null, label %p_rp
p_rp:
  %rpok = call i1 @ps_expect(ptr %ps, i32 61) ; ')'
  br i1 %rpok, label %p_ret, label %ret_null
p_ret:
  ; Preserve grouping for Cartesian products: (A \X B) \X C
  ; differs from the unparenthesized three-factor product.
  %pk = load i32, ptr %pe, align 4
  %is_bin_paren = icmp eq i32 %pk, 11
  br i1 %is_bin_paren, label %paren_check_cross, label %paren_return
paren_check_cross:
  %pop_p = getelementptr inbounds %AstNode, ptr %pe, i32 0, i32 1
  %pop = load i32, ptr %pop_p, align 4
  %is_cross_paren = icmp eq i32 %pop, 24
  br i1 %is_cross_paren, label %paren_mark_cross, label %paren_return
paren_mark_cross:
  %pfl_p = getelementptr inbounds %AstNode, ptr %pe, i32 0, i32 3
  %pfl = load i32, ptr %pfl_p, align 4
  %pfl_new = or i32 %pfl, 65536
  store i32 %pfl_new, ptr %pfl_p, align 4
  br label %paren_return
paren_return:
  ret ptr %pe

p_tuple:
  %rt = call ptr @parse_tuple_or_angle(ptr %ps)
  ret ptr %rt

p_set:
  %rs = call ptr @parse_set(ptr %ps)
  ret ptr %rs

p_bracket:
  %rb = call ptr @parse_bracket(ptr %ps)
  ret ptr %rb

bad:
  call void @ps_error(ptr %ps, ptr @.err_expr)
  br label %ret_null
ret_null:
  ret ptr null
}

; << e1, e2, ... >> or << A >>_v
define private ptr @parse_tuple_or_angle(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '<<'
  call void @ps_push_col(ptr %ps, i32 0)
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 32)
  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_ra = icmp eq i32 %k0, 67 ; '>>'
  br i1 %is_ra, label %close, label %loop

loop:
  ; Check for bare infix operator passed as higher-order argument, e.g. FoldFunctionOnSet(+, 0, f, S)
  %ak0 = call i32 @ps_kind(ptr %ps, i64 0)
  %ak1 = call i32 @ps_kind(ptr %ps, i64 1)
  %a1_cm = icmp eq i32 %ak1, 68 ; ','
  %a1_rp = icmp eq i32 %ak1, 61 ; ')'
  %a1_end = or i1 %a1_cm, %a1_rp
  %a_bp = call i32 @infix_bp(i32 %ak0)
  %a_is_op = icmp sgt i32 %a_bp, 0
  %is_bare_op = and i1 %a1_end, %a_is_op
  br i1 %is_bare_op, label %arg_bare_op, label %arg_normal

arg_bare_op:
  %aline = call i32 @ps_line(ptr %ps, i64 0)
  %asym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat operator token
  %sa = call i32 @intern_str(ptr @.str_opa, i64 6)
  %sb = call i32 @intern_str(ptr @.str_opb, i64 6)
  %na = call ptr @ast_new(ptr %arena, i32 4, i32 %sa, i32 %aline)
  %nb = call ptr @ast_new(ptr %arena, i32 4, i32 %sb, i32 %aline)
  %is_ui_arg = icmp eq i32 %ak0, 120
  br i1 %is_ui_arg, label %arg_op_call, label %arg_op_bin
arg_op_call:
  %ca_arr = call ptr @arena_alloc(ptr %arena, i64 16)
  store ptr %na, ptr %ca_arr, align 8
  %ca1 = getelementptr inbounds ptr, ptr %ca_arr, i64 1
  store ptr %nb, ptr %ca1, align 8
  %c_body = call ptr @ast_new(ptr %arena, i32 40, i32 %asym, i32 %aline)
  %p_cait = getelementptr inbounds %AstNode, ptr %c_body, i32 0, i32 8
  %p_cacn = getelementptr inbounds %AstNode, ptr %c_body, i32 0, i32 9
  store ptr %ca_arr, ptr %p_cait, align 8
  store i64 2, ptr %p_cacn, align 8
  br label %arg_op_wrap
arg_op_bin:
  %abop = call i32 @infix_bop(i32 %ak0)
  %b_body = call ptr @ast_new(ptr %arena, i32 11, i32 %abop, i32 %aline)
  %p_bc0 = getelementptr inbounds %AstNode, ptr %b_body, i32 0, i32 5
  %p_bc1 = getelementptr inbounds %AstNode, ptr %b_body, i32 0, i32 6
  store ptr %na, ptr %p_bc0, align 8
  store ptr %nb, ptr %p_bc1, align 8
  br label %arg_op_wrap
arg_op_wrap:
  %op_body = phi ptr [ %c_body, %arg_op_call ], [ %b_body, %arg_op_bin ]
  %op_pars = call ptr @arena_alloc(ptr %arena, i64 8)
  store i32 %sa, ptr %op_pars, align 4
  %op_p1 = getelementptr inbounds i32, ptr %op_pars, i64 1
  store i32 %sb, ptr %op_p1, align 4
  %lam_op = call ptr @ast_new(ptr %arena, i32 42, i32 0, i32 %aline)
  %p_lbc0 = getelementptr inbounds %AstNode, ptr %lam_op, i32 0, i32 5
  %p_lbit = getelementptr inbounds %AstNode, ptr %lam_op, i32 0, i32 8
  %p_lbcn = getelementptr inbounds %AstNode, ptr %lam_op, i32 0, i32 9
  store ptr %op_body, ptr %p_lbc0, align 8
  store ptr %op_pars, ptr %p_lbit, align 8
  store i64 2, ptr %p_lbcn, align 8
  br label %push

arg_normal:
  %e_norm = call ptr @parse_expr(ptr %ps)
  %en = icmp eq ptr %e_norm, null
  br i1 %en, label %fail, label %push
push:
  %e = phi ptr [ %lam_op, %arg_op_wrap ], [ %e_norm, %arg_normal ]
  call i32 @buf_push_ptr(ptr %buf, ptr %e)
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %k, 68
  br i1 %is_cm, label %eat_cm, label %close
eat_cm:
  call void @ps_adv(ptr %ps)
  br label %loop

close:
  call void @ps_pop_col(ptr %ps)
  %rok = call i1 @ps_expect(ptr %ps, i32 67) ; '>>'
  br i1 %rok, label %chk_sub, label %fail2

chk_sub:
  %bytes_out = alloca i64, align 8
  %arr = call ptr @buf_to_arena(ptr %arena, ptr %buf, ptr %bytes_out)
  %bytes = load i64, ptr %bytes_out, align 8
  %cnt = udiv i64 %bytes, 8

  %ka = call i32 @ps_kind(ptr %ps, i64 0)
  %is_us = icmp eq i32 %ka, 74 ; TOK_UNDERSCORE
  %is_one = icmp eq i64 %cnt, 1
  %is_ang_act = and i1 %is_us, %is_one
  br i1 %is_ang_act, label %do_stutter, label %mk_tuple

do_stutter:
  call void @ps_adv(ptr %ps) ; eat '_'
  %vars = call ptr @parse_subscript(ptr %ps)
  %vn = icmp eq ptr %vars, null
  br i1 %vn, label %ret_null, label %mk_stut
mk_stut:
  %act = load ptr, ptr %arr, align 8
  %sn = call ptr @ast_new(ptr %arena, i32 45, i32 1, i32 %line) ; AST_STUTTER(1 = <<A>>_v)
  %p_c0 = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 6
  store ptr %act, ptr %p_c0, align 8
  store ptr %vars, ptr %p_c1, align 8
  ret ptr %sn

mk_tuple:
  %tn = call ptr @ast_new(ptr %arena, i32 26, i32 0, i32 %line) ; AST_TUPLE
  %p_it = getelementptr inbounds %AstNode, ptr %tn, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %tn, i32 0, i32 9
  store ptr %arr, ptr %p_it, align 8
  store i64 %cnt, ptr %p_cn, align 8
  ret ptr %tn

fail:
  call void @ps_pop_col(ptr %ps)
  br label %fail2
fail2:
  call void @buf_free(ptr %buf)
  br label %ret_null
ret_null:
  ret ptr null
}

; { } | { x \in S : P } | { e : x \in S } | { e1, e2, ... }
define private ptr @parse_set(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '{'
  call void @ps_push_col(ptr %ps, i32 0)

  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_rb = icmp eq i32 %k0, 65 ; '}'
  br i1 %is_rb, label %empty_set, label %chk_filter

empty_set:
  call void @ps_pop_col(ptr %ps)
  call void @ps_adv(ptr %ps)
  %enode = call ptr @ast_new(ptr %arena, i32 23, i32 0, i32 %line) ; AST_SET_ENUM (count=0)
  ret ptr %enode

chk_filter:
  ; Check for `{ x \in S : P }` or `{ <<x,y>> \in S : P }`
  ; Careful: `{ x \in S }` is a 1-element set enum of boolean `x \in S`, NOT a filter!
  ; We can tell because a filter ALWAYS has `:` after the domain, whereas a set enum has `,` or `}`!
  ; Even simpler: if `is_bound_start` is true, check if it's `{ IDENT \in ... : ... }` by saving pos!
  %is_bs = call i1 @ps_is_bound_start(ptr %ps)
  br i1 %is_bs, label %try_filter, label %parse_first_expr

try_filter:
  %p_pos = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %saved_pos = load i64, ptr %p_pos, align 8
  %bnd = call ptr @parse_bound(ptr %ps, i1 false)
  %bn = icmp eq ptr %bnd, null
  br i1 %bn, label %restore_for_expr, label %chk_filter_col

chk_filter_col:
  %kf = call i32 @ps_kind(ptr %ps, i64 0)
  %is_col = icmp eq i32 %kf, 69 ; ':'
  br i1 %is_col, label %do_filter, label %restore_for_expr

do_filter:
  call void @ps_adv(ptr %ps) ; eat ':'
  %pred = call ptr @parse_expr(ptr %ps)
  call void @ps_pop_col(ptr %ps)
  %pn = icmp eq ptr %pred, null
  br i1 %pn, label %ret_null, label %filter_rb
filter_rb:
  %fok = call i1 @ps_expect(ptr %ps, i32 65) ; '}'
  br i1 %fok, label %mk_filter, label %ret_null
mk_filter:
  %fn = call ptr @ast_new(ptr %arena, i32 24, i32 0, i32 %line) ; AST_SET_FILTER
  %p_fc0 = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 5
  %p_fc1 = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 6
  store ptr %bnd, ptr %p_fc0, align 8
  store ptr %pred, ptr %p_fc1, align 8
  ret ptr %fn

restore_for_expr:
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  store i32 0, ptr %p_err, align 4
  store i64 %saved_pos, ptr %p_pos, align 8
  br label %parse_first_expr

parse_first_expr:
  %e0 = call ptr @parse_expr(ptr %ps)
  %e0n = icmp eq ptr %e0, null
  br i1 %e0n, label %pop_fail, label %chk_map

chk_map:
  %km = call i32 @ps_kind(ptr %ps, i64 0)
  %is_mcol = icmp eq i32 %km, 69 ; ':'
  br i1 %is_mcol, label %do_map, label %do_enum

do_map:
  call void @ps_adv(ptr %ps) ; eat ':'
  %mcnt_p = alloca i64, align 8
  %mbounds = call ptr @parse_bound_list(ptr %ps, i1 false, ptr %mcnt_p)
  call void @ps_pop_col(ptr %ps)
  %mbn = icmp eq ptr %mbounds, null
  br i1 %mbn, label %ret_null, label %map_rb
map_rb:
  %mok = call i1 @ps_expect(ptr %ps, i32 65) ; '}'
  br i1 %mok, label %mk_map, label %ret_null
mk_map:
  %mcnt = load i64, ptr %mcnt_p, align 8
  %mn = call ptr @ast_new(ptr %arena, i32 25, i32 0, i32 %line) ; AST_SET_MAP
  %p_mc0 = getelementptr inbounds %AstNode, ptr %mn, i32 0, i32 5
  %p_mit = getelementptr inbounds %AstNode, ptr %mn, i32 0, i32 8
  %p_mcn = getelementptr inbounds %AstNode, ptr %mn, i32 0, i32 9
  store ptr %e0, ptr %p_mc0, align 8
  store ptr %mbounds, ptr %p_mit, align 8
  store i64 %mcnt, ptr %p_mcn, align 8
  ret ptr %mn

do_enum:
  %ebuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ebuf, i64 64)
  call i32 @buf_push_ptr(ptr %ebuf, ptr %e0)
  br label %enum_loop
enum_loop:
  %ek = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %ek, 68
  br i1 %is_cm, label %enum_next, label %enum_close
enum_next:
  call void @ps_adv(ptr %ps)
  %ei = call ptr @parse_expr(ptr %ps)
  %ein = icmp eq ptr %ei, null
  br i1 %ein, label %enum_fail, label %enum_push
enum_push:
  call i32 @buf_push_ptr(ptr %ebuf, ptr %ei)
  br label %enum_loop
enum_close:
  call void @ps_pop_col(ptr %ps)
  %eok = call i1 @ps_expect(ptr %ps, i32 65) ; '}'
  br i1 %eok, label %mk_enum, label %enum_fail2
enum_fail:
  call void @ps_pop_col(ptr %ps)
  br label %enum_fail2
enum_fail2:
  call void @buf_free(ptr %ebuf)
  br label %ret_null
mk_enum:
  %ebytes_p = alloca i64, align 8
  %earr = call ptr @buf_to_arena(ptr %arena, ptr %ebuf, ptr %ebytes_p)
  %ebytes = load i64, ptr %ebytes_p, align 8
  %ecnt = udiv i64 %ebytes, 8
  %sn = call ptr @ast_new(ptr %arena, i32 23, i32 0, i32 %line) ; AST_SET_ENUM
  %p_sit = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 8
  %p_scn = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 9
  store ptr %earr, ptr %p_sit, align 8
  store i64 %ecnt, ptr %p_scn, align 8
  ret ptr %sn

pop_fail:
  call void @ps_pop_col(ptr %ps)
  br label %ret_null
ret_null:
  ret ptr null
}

; [ ... ] : record, record set, func def, EXCEPT, func set, or [A]_v
define private ptr @parse_bracket(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '['
  call void @ps_push_col(ptr %ps, i32 0)

  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %k1 = call i32 @ps_kind(ptr %ps, i64 1)

  ; 1. Record literal: [a |-> e1, ...]
  %id0 = icmp eq i32 %k0, 10
  %mp1 = icmp eq i32 %k1, 107 ; '|->'
  %is_rec = and i1 %id0, %mp1
  br i1 %is_rec, label %do_record, label %chk_rec_set

do_record:
  %rbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %rbuf, i64 64)
  br label %rec_loop
rec_loop:
  %rline = call i32 @ps_line(ptr %ps, i64 0)
  %fsym  = call i32 @ps_sym(ptr %ps, i64 0)
  %rok1  = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %rok1, label %rec_mp, label %rec_fail
rec_mp:
  %rok2  = call i1 @ps_expect(ptr %ps, i32 107) ; '|->'
  br i1 %rok2, label %rec_val, label %rec_fail
rec_val:
  %rv = call ptr @parse_expr(ptr %ps)
  %rvn = icmp eq ptr %rv, null
  br i1 %rvn, label %rec_fail, label %rec_push
rec_push:
  %fld = call ptr @ast_new(ptr %arena, i32 32, i32 %fsym, i32 %rline) ; AST_FIELD
  %p_fc0 = getelementptr inbounds %AstNode, ptr %fld, i32 0, i32 5
  store ptr %rv, ptr %p_fc0, align 8
  call i32 @buf_push_ptr(ptr %rbuf, ptr %fld)
  %rk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_rcm = icmp eq i32 %rk, 68
  br i1 %is_rcm, label %rec_cm, label %rec_close
rec_cm:
  call void @ps_adv(ptr %ps)
  br label %rec_loop
rec_close:
  call void @ps_pop_col(ptr %ps)
  %rcok = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %rcok, label %mk_rec, label %rec_fail2
rec_fail:
  call void @ps_pop_col(ptr %ps)
  br label %rec_fail2
rec_fail2:
  call void @buf_free(ptr %rbuf)
  ret ptr null
mk_rec:
  %rbytes_p = alloca i64, align 8
  %rarr = call ptr @buf_to_arena(ptr %arena, ptr %rbuf, ptr %rbytes_p)
  %rbytes = load i64, ptr %rbytes_p, align 8
  %rcnt = udiv i64 %rbytes, 8
  %rnode = call ptr @ast_new(ptr %arena, i32 30, i32 0, i32 %line) ; AST_RECORD
  %p_rit = getelementptr inbounds %AstNode, ptr %rnode, i32 0, i32 8
  %p_rcn = getelementptr inbounds %AstNode, ptr %rnode, i32 0, i32 9
  store ptr %rarr, ptr %p_rit, align 8
  store i64 %rcnt, ptr %p_rcn, align 8
  ret ptr %rnode

chk_rec_set:
  ; 2. Record set: [a : S1, b : S2]
  %cl1 = icmp eq i32 %k1, 69 ; ':'
  %is_rset = and i1 %id0, %cl1
  br i1 %is_rset, label %do_rec_set, label %chk_func_def

do_rec_set:
  %rsbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %rsbuf, i64 64)
  br label %rset_loop
rset_loop:
  %rsline = call i32 @ps_line(ptr %ps, i64 0)
  %rssym  = call i32 @ps_sym(ptr %ps, i64 0)
  %rsok1  = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %rsok1, label %rset_col, label %rset_fail
rset_col:
  %rsok2  = call i1 @ps_expect(ptr %ps, i32 69) ; ':'
  br i1 %rsok2, label %rset_val, label %rset_fail
rset_val:
  %rsv = call ptr @parse_expr(ptr %ps)
  %rsvn = icmp eq ptr %rsv, null
  br i1 %rsvn, label %rset_fail, label %rset_push
rset_push:
  %rsfld = call ptr @ast_new(ptr %arena, i32 32, i32 %rssym, i32 %rsline)
  %p_rsfc0 = getelementptr inbounds %AstNode, ptr %rsfld, i32 0, i32 5
  store ptr %rsv, ptr %p_rsfc0, align 8
  call i32 @buf_push_ptr(ptr %rsbuf, ptr %rsfld)
  %rsk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_rscm = icmp eq i32 %rsk, 68
  br i1 %is_rscm, label %rset_cm, label %rset_close
rset_cm:
  call void @ps_adv(ptr %ps)
  br label %rset_loop
rset_close:
  call void @ps_pop_col(ptr %ps)
  %rscok = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %rscok, label %mk_rset, label %rset_fail2
rset_fail:
  call void @ps_pop_col(ptr %ps)
  br label %rset_fail2
rset_fail2:
  call void @buf_free(ptr %rsbuf)
  ret ptr null
mk_rset:
  %rsbytes_p = alloca i64, align 8
  %rsarr = call ptr @buf_to_arena(ptr %arena, ptr %rsbuf, ptr %rsbytes_p)
  %rsbytes = load i64, ptr %rsbytes_p, align 8
  %rscnt = udiv i64 %rsbytes, 8
  %rsnode = call ptr @ast_new(ptr %arena, i32 31, i32 0, i32 %line) ; AST_RECORD_SET
  %p_rsit = getelementptr inbounds %AstNode, ptr %rsnode, i32 0, i32 8
  %p_rscn = getelementptr inbounds %AstNode, ptr %rsnode, i32 0, i32 9
  store ptr %rsarr, ptr %p_rsit, align 8
  store i64 %rscnt, ptr %p_rscn, align 8
  ret ptr %rsnode

chk_func_def:
  ; 3. Function def: [x \in S |-> e], [x, y \in S |-> e], [<<x, y>> \in S |-> e]
  %is_bs = call i1 @ps_is_bound_start(ptr %ps)
  br i1 %is_bs, label %try_func_def, label %parse_e0

try_func_def:
  %p_pos = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %saved_pos = load i64, ptr %p_pos, align 8
  %bcnt_p = alloca i64, align 8
  %bounds = call ptr @parse_bound_list(ptr %ps, i1 false, ptr %bcnt_p)
  %bn = icmp eq ptr %bounds, null
  br i1 %bn, label %restore_e0, label %chk_fdef_mp
chk_fdef_mp:
  %kmp = call i32 @ps_kind(ptr %ps, i64 0)
  %is_mp = icmp eq i32 %kmp, 107 ; '|->'
  br i1 %is_mp, label %do_func_def, label %restore_e0

do_func_def:
  call void @ps_adv(ptr %ps) ; eat '|->'
  %fbody = call ptr @parse_expr(ptr %ps)
  call void @ps_pop_col(ptr %ps)
  %fbn = icmp eq ptr %fbody, null
  br i1 %fbn, label %ret_null, label %fdef_close
fdef_close:
  %fdok = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %fdok, label %mk_fdef, label %ret_null
mk_fdef:
  %bcnt = load i64, ptr %bcnt_p, align 8
  %fdn = call ptr @ast_new(ptr %arena, i32 34, i32 0, i32 %line) ; AST_FUNC_DEF
  %p_fdc0 = getelementptr inbounds %AstNode, ptr %fdn, i32 0, i32 5
  %p_fdit = getelementptr inbounds %AstNode, ptr %fdn, i32 0, i32 8
  %p_fdcn = getelementptr inbounds %AstNode, ptr %fdn, i32 0, i32 9
  store ptr %fbody, ptr %p_fdc0, align 8
  store ptr %bounds, ptr %p_fdit, align 8
  store i64 %bcnt, ptr %p_fdcn, align 8
  ret ptr %fdn

restore_e0:
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  store i32 0, ptr %p_err, align 4
  store i64 %saved_pos, ptr %p_pos, align 8
  br label %parse_e0

parse_e0:
  %e0 = call ptr @parse_expr(ptr %ps)
  %e0n = icmp eq ptr %e0, null
  br i1 %e0n, label %pop_fail, label %chk_after_e0

chk_after_e0:
  %ka = call i32 @ps_kind(ptr %ps, i64 0)
  %is_exc = icmp eq i32 %ka, 37  ; TOK_EXCEPT
  br i1 %is_exc, label %do_except, label %chk_fset

do_except:
  call void @ps_adv(ptr %ps) ; eat EXCEPT
  %xbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %xbuf, i64 64)
  br label %exc_loop
exc_loop:
  %xline = call i32 @ps_line(ptr %ps, i64 0)
  %xok1 = call i1 @ps_expect(ptr %ps, i32 71) ; '!'
  br i1 %xok1, label %exc_path_init, label %exc_fail
exc_path_init:
  %pbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %pbuf, i64 32)
  br label %exc_path_loop
exc_path_loop:
  %pk = call i32 @ps_kind(ptr %ps, i64 0)
  %p_lb = icmp eq i32 %pk, 62 ; '['
  br i1 %p_lb, label %exc_idx, label %exc_chk_dot
exc_idx:
  %iline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '['
  %ibuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ibuf, i64 32)
  br label %eidx_loop
eidx_loop:
  %ie = call ptr @parse_expr(ptr %ps)
  %ien = icmp eq ptr %ie, null
  br i1 %ien, label %eidx_fail, label %eidx_push
eidx_push:
  call i32 @buf_push_ptr(ptr %ibuf, ptr %ie)
  %ik = call i32 @ps_kind(ptr %ps, i64 0)
  %i_cm = icmp eq i32 %ik, 68
  br i1 %i_cm, label %eidx_cm, label %eidx_close
eidx_cm:
  call void @ps_adv(ptr %ps)
  br label %eidx_loop
eidx_close:
  %irb = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %irb, label %eidx_done, label %eidx_fail
eidx_fail:
  call void @buf_free(ptr %ibuf)
  call void @buf_free(ptr %pbuf)
  br label %exc_fail
eidx_done:
  %ibytes_p = alloca i64, align 8
  %iarr = call ptr @buf_to_arena(ptr %arena, ptr %ibuf, ptr %ibytes_p)
  %ibytes = load i64, ptr %ibytes_p, align 8
  %icnt = udiv i64 %ibytes, 8
  %one_i = icmp eq i64 %icnt, 1
  br i1 %one_i, label %eidx_single, label %eidx_tup
eidx_single:
  %knode1 = load ptr, ptr %iarr, align 8
  call i32 @buf_push_ptr(ptr %pbuf, ptr %knode1)
  br label %exc_path_loop
eidx_tup:
  %ktup = call ptr @ast_new(ptr %arena, i32 26, i32 0, i32 %iline) ; AST_TUPLE
  %p_ktit = getelementptr inbounds %AstNode, ptr %ktup, i32 0, i32 8
  %p_ktcn = getelementptr inbounds %AstNode, ptr %ktup, i32 0, i32 9
  store ptr %iarr, ptr %p_ktit, align 8
  store i64 %icnt, ptr %p_ktcn, align 8
  call i32 @buf_push_ptr(ptr %pbuf, ptr %ktup)
  br label %exc_path_loop

exc_chk_dot:
  %p_dt = icmp eq i32 %pk, 70 ; '.'
  br i1 %p_dt, label %exc_dot, label %exc_eq
exc_dot:
  %dline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat '.'
  %dfsym = call i32 @ps_sym(ptr %ps, i64 0)
  %dok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %dok, label %exc_dot_push, label %exc_dot_fail
exc_dot_fail:
  call void @buf_free(ptr %pbuf)
  br label %exc_fail
exc_dot_push:
  %str_n = call ptr @ast_new(ptr %arena, i32 3, i32 %dfsym, i32 %dline) ; AST_STR
  call i32 @buf_push_ptr(ptr %pbuf, ptr %str_n)
  br label %exc_path_loop

exc_eq:
  %eqok = call i1 @ps_expect(ptr %ps, i32 86) ; '='
  br i1 %eqok, label %exc_val, label %exc_dot_fail
exc_val:
  %xv = call ptr @parse_expr(ptr %ps)
  %xvn = icmp eq ptr %xv, null
  br i1 %xvn, label %exc_dot_fail, label %exc_mk_spec
exc_mk_spec:
  %pbytes_p = alloca i64, align 8
  %parr = call ptr @buf_to_arena(ptr %arena, ptr %pbuf, ptr %pbytes_p)
  %pbytes = load i64, ptr %pbytes_p, align 8
  %pcnt = udiv i64 %pbytes, 8
  %spec = call ptr @ast_new(ptr %arena, i32 38, i32 0, i32 %xline) ; AST_EXCEPT_SPEC
  %p_sc0 = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 5
  %p_sit = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 8
  %p_scn = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 9
  store ptr %xv, ptr %p_sc0, align 8
  store ptr %parr, ptr %p_sit, align 8
  store i64 %pcnt, ptr %p_scn, align 8
  call i32 @buf_push_ptr(ptr %xbuf, ptr %spec)

  %xk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_xcm = icmp eq i32 %xk, 68
  br i1 %is_xcm, label %exc_cm, label %exc_close
exc_cm:
  call void @ps_adv(ptr %ps)
  br label %exc_loop
exc_close:
  call void @ps_pop_col(ptr %ps)
  %xrb = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %xrb, label %mk_exc, label %exc_fail2
exc_fail:
  call void @ps_pop_col(ptr %ps)
  br label %exc_fail2
exc_fail2:
  call void @buf_free(ptr %xbuf)
  ret ptr null
mk_exc:
  %xbytes_p = alloca i64, align 8
  %xarr = call ptr @buf_to_arena(ptr %arena, ptr %xbuf, ptr %xbytes_p)
  %xbytes = load i64, ptr %xbytes_p, align 8
  %xcnt = udiv i64 %xbytes, 8
  %xnode = call ptr @ast_new(ptr %arena, i32 37, i32 0, i32 %line) ; AST_EXCEPT
  %p_xc0 = getelementptr inbounds %AstNode, ptr %xnode, i32 0, i32 5
  %p_xit = getelementptr inbounds %AstNode, ptr %xnode, i32 0, i32 8
  %p_xcn = getelementptr inbounds %AstNode, ptr %xnode, i32 0, i32 9
  store ptr %e0, ptr %p_xc0, align 8
  store ptr %xarr, ptr %p_xit, align 8
  store i64 %xcnt, ptr %p_xcn, align 8
  ret ptr %xnode

chk_fset:
  %is_arr = icmp eq i32 %ka, 108 ; '->'
  br i1 %is_arr, label %do_fset, label %do_stut

do_fset:
  call void @ps_adv(ptr %ps) ; eat '->'
  %e1 = call ptr @parse_expr(ptr %ps)
  call void @ps_pop_col(ptr %ps)
  %e1n = icmp eq ptr %e1, null
  br i1 %e1n, label %ret_null, label %fset_close
fset_close:
  %fsok = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %fsok, label %mk_fset, label %ret_null
mk_fset:
  %fsn = call ptr @ast_new(ptr %arena, i32 35, i32 0, i32 %line) ; AST_FUNC_SET
  %p_fsc0 = getelementptr inbounds %AstNode, ptr %fsn, i32 0, i32 5
  %p_fsc1 = getelementptr inbounds %AstNode, ptr %fsn, i32 0, i32 6
  store ptr %e0, ptr %p_fsc0, align 8
  store ptr %e1, ptr %p_fsc1, align 8
  ret ptr %fsn

do_stut:
  call void @ps_pop_col(ptr %ps)
  %srb = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %srb, label %stut_us, label %ret_null
stut_us:
  %sus = call i1 @ps_expect(ptr %ps, i32 74) ; '_'
  br i1 %sus, label %stut_vars, label %ret_null
stut_vars:
  %svars = call ptr @parse_subscript(ptr %ps)
  %svn = icmp eq ptr %svars, null
  br i1 %svn, label %ret_null, label %mk_stut
mk_stut:
  %stn = call ptr @ast_new(ptr %arena, i32 45, i32 0, i32 %line) ; AST_STUTTER(0 = [A]_v)
  %p_stc0 = getelementptr inbounds %AstNode, ptr %stn, i32 0, i32 5
  %p_stc1 = getelementptr inbounds %AstNode, ptr %stn, i32 0, i32 6
  store ptr %e0, ptr %p_stc0, align 8
  store ptr %svars, ptr %p_stc1, align 8
  ret ptr %stn

pop_fail:
  call void @ps_pop_col(ptr %ps)
  br label %ret_null
ret_null:
  ret ptr null
}

; =============================================================================
; INSTANCE declaration parser
;   [Alias ==] [LOCAL] INSTANCE ModName [WITH p1 <- e1, ...]
; =============================================================================
define private ptr @parse_instance(ptr %ps, i32 %alias_sym, i32 %flags) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %line  = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat INSTANCE
  %mod_sym = call i32 @ps_sym(ptr %ps, i64 0)
  %mok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %mok, label %chk_with, label %fail

chk_with:
  %kw = call i32 @ps_kind(ptr %ps, i64 0)
  %has_w = icmp eq i32 %kw, 28 ; TOK_WITH
  br i1 %has_w, label %do_with, label %no_with

do_with:
  call void @ps_adv(ptr %ps) ; eat WITH
  %sbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %sbuf, i64 32)
  br label %w_loop
w_loop:
  %sline = call i32 @ps_line(ptr %ps, i64 0)
  %tsym = call i32 @ps_sym(ptr %ps, i64 0)
  %tok1 = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %tok1, label %w_la, label %w_fail
w_la:
  %tok2 = call i1 @ps_expect(ptr %ps, i32 109) ; '<-'
  br i1 %tok2, label %w_expr, label %w_fail
w_expr:
  %se = call ptr @parse_expr(ptr %ps)
  %sen = icmp eq ptr %se, null
  br i1 %sen, label %w_fail, label %w_push
w_push:
  %sub = call ptr @ast_new(ptr %arena, i32 44, i32 %tsym, i32 %sline) ; AST_SUBST
  %p_sc0 = getelementptr inbounds %AstNode, ptr %sub, i32 0, i32 5
  store ptr %se, ptr %p_sc0, align 8
  call i32 @buf_push_ptr(ptr %sbuf, ptr %sub)
  %wk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %wk, 68
  br i1 %is_cm, label %w_cm, label %w_done
w_cm:
  call void @ps_adv(ptr %ps)
  br label %w_loop
w_done:
  %sbytes_p = alloca i64, align 8
  %sarr = call ptr @buf_to_arena(ptr %arena, ptr %sbuf, ptr %sbytes_p)
  %sbytes = load i64, ptr %sbytes_p, align 8
  %scnt = udiv i64 %sbytes, 8
  br label %build
w_fail:
  call void @buf_free(ptr %sbuf)
  br label %fail

no_with:
  br label %build

build:
  %sub_arr = phi ptr [ %sarr, %w_done ], [ null, %no_with ]
  %sub_cnt = phi i64 [ %scnt, %w_done ], [ 0, %no_with ]
  %node = call ptr @ast_new(ptr %arena, i32 43, i32 %mod_sym, i32 %line) ; AST_INSTANCE
  %p_fl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  store i32 %flags, ptr %p_fl, align 4
  %alias64 = sext i32 %alias_sym to i64
  store i64 %alias64, ptr %p_iv, align 8
  store ptr %sub_arr, ptr %p_it, align 8
  store i64 %sub_cnt, ptr %p_cn, align 8
  ret ptr %node

fail:
  ret ptr null
}

; Lookahead: is current position `Ident == INSTANCE` or `Ident(p1, ...) == INSTANCE`?
define private i1 @ps_is_inst_def(ptr %ps) #0 {
entry:
  %k1 = call i32 @ps_kind(ptr %ps, i64 1)
  %is_def = icmp eq i32 %k1, 80 ; '=='
  br i1 %is_def, label %chk_i2, label %chk_lp
chk_i2:
  %k2 = call i32 @ps_kind(ptr %ps, i64 2)
  %r1 = icmp eq i32 %k2, 27 ; TOK_INSTANCE
  ret i1 %r1
chk_lp:
  %is_lp = icmp eq i32 %k1, 60 ; '('
  br i1 %is_lp, label %scan_p, label %ret_f
scan_p:
  br label %pl
pl:
  %off = phi i64 [ 2, %scan_p ], [ %off_n, %pl_step ]
  %pk = call i32 @ps_kind(ptr %ps, i64 %off)
  %is_rp = icmp eq i32 %pk, 61 ; ')'
  br i1 %is_rp, label %after_rp, label %pl_chk
pl_chk:
  %is_eof = icmp eq i32 %pk, 0
  br i1 %is_eof, label %ret_f, label %pl_step
pl_step:
  %off_n = add i64 %off, 1
  br label %pl
after_rp:
  %o1 = add i64 %off, 1
  %o2 = add i64 %off, 2
  %kd = call i32 @ps_kind(ptr %ps, i64 %o1)
  %ki = call i32 @ps_kind(ptr %ps, i64 %o2)
  %okd = icmp eq i32 %kd, 80
  %oki = icmp eq i32 %ki, 27
  %res = and i1 %okd, %oki
  ret i1 %res
ret_f:
  ret i1 false
}

; Check if current token is a top-level operator definition starting at column 1:
;   Ident == ... | Ident(...) == ... | Ident[...] == ... | Ident <uop> Ident == ...
define private i1 @ps_is_top_def_at_col1(ptr %ps) #0 {
entry:
  %col = call i32 @ps_col(ptr %ps, i64 0)
  %is_c1 = icmp eq i32 %col, 1
  br i1 %is_c1, label %chk_id, label %ret_f
chk_id:
  %k0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_id = icmp eq i32 %k0, 10
  br i1 %is_id, label %chk_k1, label %ret_f
chk_k1:
  %k1 = call i32 @ps_kind(ptr %ps, i64 1)
  %is_def = icmp eq i32 %k1, 80 ; '=='
  br i1 %is_def, label %ret_t, label %chk_uop
chk_uop:
  %is_ui = icmp eq i32 %k1, 120 ; TOK_USER_INFIX
  br i1 %is_ui, label %chk_uop2, label %chk_lp
chk_uop2:
  %k2u = call i32 @ps_kind(ptr %ps, i64 2)
  %k3u = call i32 @ps_kind(ptr %ps, i64 3)
  %u_id = icmp eq i32 %k2u, 10
  %u_df = icmp eq i32 %k3u, 80
  %u_ok = and i1 %u_id, %u_df
  br i1 %u_ok, label %ret_t, label %ret_f
chk_lp:
  %is_lp = icmp eq i32 %k1, 60 ; '('
  %is_lb = icmp eq i32 %k1, 62 ; '['
  %is_br = or i1 %is_lp, %is_lb
  br i1 %is_br, label %scan_br, label %ret_f
scan_br:
  %close_k = select i1 %is_lp, i32 61, i32 63
  br label %br_loop
br_loop:
  %off = phi i64 [ 2, %scan_br ], [ %off_n, %br_step ]
  %dep = phi i32 [ 1, %scan_br ], [ %dep_n, %br_step ]
  %tk = call i32 @ps_kind(ptr %ps, i64 %off)
  %is_eof = icmp eq i32 %tk, 0
  %too_far = icmp sgt i64 %off, 64
  %stop_bad = or i1 %is_eof, %too_far
  br i1 %stop_bad, label %ret_f, label %br_chk
br_chk:
  %is_op = icmp eq i32 %tk, %k1
  %is_cl = icmp eq i32 %tk, %close_k
  %d1 = add i32 %dep, 1
  %d2 = sub i32 %dep, 1
  %dep_a = select i1 %is_op, i32 %d1, i32 %dep
  %dep_n = select i1 %is_cl, i32 %d2, i32 %dep_a
  %off_n = add i64 %off, 1
  %is_zero = icmp eq i32 %dep_n, 0
  br i1 %is_zero, label %chk_after_br, label %br_step
br_step:
  br label %br_loop
chk_after_br:
  %ka = call i32 @ps_kind(ptr %ps, i64 %off_n)
  %a_def = icmp eq i32 %ka, 80
  br i1 %a_def, label %ret_t, label %ret_f
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

; Skip a THEOREM/LEMMA/COROLLARY/PROPOSITION (plus any TLAPS proof) or top-level USE/HIDE
; until the next top-level module unit.
define private void @skip_theorem_or_proof(ptr %ps) #0 {
entry:
  call void @ps_adv(ptr %ps) ; eat THEOREM / LEMMA / USE / HIDE
  call void @skip_proof_tail(ptr %ps)
  ret void
}

; Skip any remaining proof tokens until the next top-level module unit (0 tokens if already at one).
define private void @skip_proof_tail(ptr %ps) #0 {
entry:
  br label %loop
loop:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_eof = icmp eq i32 %k, 0
  %is_end = icmp eq i32 %k, 3   ; ====
  %is_div = icmp eq i32 %k, 2   ; ----
  %is_ext = icmp eq i32 %k, 21  ; EXTENDS
  %is_var = icmp eq i32 %k, 22  ; VARIABLE(S)
  %is_cst = icmp eq i32 %k, 23  ; CONSTANT(S)
  %is_thm = icmp eq i32 %k, 25  ; THEOREM / LEMMA / ...
  %is_loc = icmp eq i32 %k, 26  ; LOCAL
  %is_ins = icmp eq i32 %k, 27  ; INSTANCE
  %is_rec = icmp eq i32 %k, 46  ; RECURSIVE
  %s0 = or i1 %is_eof, %is_end
  %s1 = or i1 %is_div, %is_ext
  %s2 = or i1 %is_var, %is_cst
  %s3 = or i1 %is_thm, %is_loc
  %s4 = or i1 %is_ins, %is_rec
  %s01 = or i1 %s0, %s1
  %s23 = or i1 %s2, %s3
  %s0123 = or i1 %s01, %s23
  %stop_kw = or i1 %s0123, %s4
  br i1 %stop_kw, label %done, label %chk_col1
chk_col1:
  %col = call i32 @ps_col(ptr %ps, i64 0)
  %is_c1 = icmp eq i32 %col, 1
  br i1 %is_c1, label %chk_c1_unit, label %step
chk_c1_unit:
  %is_asm = icmp eq i32 %k, 24 ; ASSUME / ASSUMPTION / AXIOM at col 1
  br i1 %is_asm, label %done, label %chk_c1_def
chk_c1_def:
  %is_def = call i1 @ps_is_top_def_at_col1(ptr %ps)
  br i1 %is_def, label %done, label %step
step:
  call void @ps_adv(ptr %ps)
  br label %loop
done:
  ret void
}

; =============================================================================
; Exported: @parse_module(ptr %arena, ptr %tokens, i64 %num_tokens) -> %Module*
; =============================================================================
define ptr @parse_module(ptr %arena, ptr %tokens, i64 %num_tokens) #0 {
entry:
  %t_null = icmp eq ptr %tokens, null
  %n_bad  = icmp sle i64 %num_tokens, 0
  %bad_in = or i1 %t_null, %n_bad
  br i1 %bad_in, label %bad_ret, label %init
bad_ret:
  ret ptr null
init:
  %ps = alloca %ParseState, align 8
  %p_ar   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 0
  %p_toks = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 1
  %p_num  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 2
  %p_pos  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %p_err  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %p_cd   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 5
  %p_rb   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 7
  %p_rd   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 8

  store ptr %arena, ptr %p_ar, align 8
  store ptr %tokens, ptr %p_toks, align 8
  store i64 %num_tokens, ptr %p_num, align 8
  store i64 0, ptr %p_pos, align 8
  store i32 0, ptr %p_err, align 4
  store i32 0, ptr %p_cd, align 4
  store ptr null, ptr %p_rb, align 8
  store i32 0, ptr %p_rd, align 4

  %m = call ptr @parse_module_from_ps(ptr %ps)
  %m_null = icmp eq ptr %m, null
  br i1 %m_null, label %ret_m, label %chk_sib_end

chk_sib_end:
  %ek0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_eq4 = icmp eq i32 %ek0, 3 ; TOK_MODULE_END '===='
  br i1 %is_eq4, label %eat_eq4, label %ret_m
eat_eq4:
  call void @ps_adv(ptr %ps)
  %nk0 = call i32 @ps_kind(ptr %ps, i64 0)
  %nk1 = call i32 @ps_kind(ptr %ps, i64 1)
  %n_d = icmp eq i32 %nk0, 2  ; '----'
  %n_m = icmp eq i32 %nk1, 20 ; 'MODULE'
  %has_sib = and i1 %n_d, %n_m
  br i1 %has_sib, label %sib_init, label %ret_m

sib_init:
  %sib_buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %sib_buf, i64 64)
  ; Copy existing inline sub_modules of %m first
  %p_es = getelementptr inbounds %Module, ptr %m, i32 0, i32 12
  %p_en = getelementptr inbounds %Module, ptr %m, i32 0, i32 13
  %es = load ptr, ptr %p_es, align 8
  %en = load i64, ptr %p_en, align 8
  %has_es = icmp sgt i64 %en, 0
  br i1 %has_es, label %copy_es, label %sib_loop
copy_es:
  %es_bytes = shl i64 %en, 3
  call i32 @buf_push_bytes(ptr %sib_buf, ptr %es, i64 %es_bytes)
  br label %sib_loop

sib_loop:
  %sk0 = call i32 @ps_kind(ptr %ps, i64 0)
  %sk1 = call i32 @ps_kind(ptr %ps, i64 1)
  %s_d = icmp eq i32 %sk0, 2
  %s_m = icmp eq i32 %sk1, 20
  %more_sib = and i1 %s_d, %s_m
  br i1 %more_sib, label %sib_parse, label %sib_finish

sib_parse:
  %sib = call ptr @parse_module_from_ps(ptr %ps)
  %sib_null = icmp eq ptr %sib, null
  br i1 %sib_null, label %sib_finish, label %sib_push
sib_push:
  call i32 @buf_push_ptr(ptr %sib_buf, ptr %sib)
  %sek = call i32 @ps_kind(ptr %ps, i64 0)
  %is_seq4 = icmp eq i32 %sek, 3
  br i1 %is_seq4, label %sib_eat_eq4, label %sib_loop
sib_eat_eq4:
  call void @ps_adv(ptr %ps)
  br label %sib_loop

sib_finish:
  %sb_bytes_p = alloca i64, align 8
  %new_subs = call ptr @buf_to_arena(ptr %arena, ptr %sib_buf, ptr %sb_bytes_p)
  %sb_bytes = load i64, ptr %sb_bytes_p, align 8
  %new_nsub = udiv i64 %sb_bytes, 8
  store ptr %new_subs, ptr %p_es, align 8
  store i64 %new_nsub, ptr %p_en, align 8
  br label %ret_m

ret_m:
  ret ptr %m
}

define private ptr @parse_module_from_ps(ptr %ps) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %p_err = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4

  ; Expect: ---- MODULE Name ----
  %ok1 = call i1 @ps_expect(ptr %ps, i32 2) ; TOK_MODULE_START
  br i1 %ok1, label %hdr_mod, label %hdr_err
hdr_mod:
  %ok2 = call i1 @ps_expect(ptr %ps, i32 20) ; TOK_MODULE
  br i1 %ok2, label %hdr_name, label %hdr_err
hdr_name:
  %mod_name = call i32 @ps_sym(ptr %ps, i64 0)
  %ok3 = call i1 @ps_expect(ptr %ps, i32 10) ; TOK_IDENT
  br i1 %ok3, label %hdr_end, label %hdr_err
hdr_end:
  %ok4 = call i1 @ps_expect(ptr %ps, i32 2) ; TOK_MODULE_START
  br i1 %ok4, label %init_bufs, label %hdr_err

hdr_err:
  call void @ps_error(ptr %ps, ptr @.err_mod_hdr)
  ret ptr null

init_bufs:
  %vars_buf   = alloca %Buf, align 8
  %consts_buf = alloca %Buf, align 8
  %ext_buf    = alloca %Buf, align 8
  %ops_buf    = alloca %Buf, align 8
  %inst_buf   = alloca %Buf, align 8
  %sub_buf    = alloca %Buf, align 8
  %rec_buf    = alloca %Buf, align 8
  call i32 @buf_init(ptr %vars_buf, i64 64)
  call i32 @buf_init(ptr %consts_buf, i64 64)
  call i32 @buf_init(ptr %ext_buf, i64 64)
  call i32 @buf_init(ptr %ops_buf, i64 256)
  call i32 @buf_init(ptr %inst_buf, i64 64)
  call i32 @buf_init(ptr %sub_buf, i64 32)
  call i32 @buf_init(ptr %rec_buf, i64 32)
  %p_recbuf = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 7
  %old_recbuf = load ptr, ptr %p_recbuf, align 8
  store ptr %rec_buf, ptr %p_recbuf, align 8
  br label %unit_loop

unit_loop:
  %err = load i32, ptr %p_err, align 4
  %has_err = icmp ne i32 %err, 0
  br i1 %has_err, label %fail, label %dispatch

dispatch:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  switch i32 %k, label %bad_unit [
    i32 0,  label %done         ; TOK_EOF
    i32 3,  label %done         ; TOK_MODULE_END '===='
    i32 2,  label %u_div        ; '----' visual divider
    i32 21, label %u_extends    ; EXTENDS
    i32 22, label %u_vars       ; VARIABLE / VARIABLES
    i32 23, label %u_consts     ; CONSTANT / CONSTANTS
    i32 46, label %u_recursive  ; RECURSIVE
    i32 24, label %u_assume     ; ASSUME / ASSUMPTION / AXIOM
    i32 25, label %u_theorem    ; THEOREM / LEMMA / ...
    i32 26, label %u_local      ; LOCAL
    i32 27, label %u_instance   ; INSTANCE
    i32 10, label %u_ident      ; Op == ... or Alias == INSTANCE ...
  ]

u_div:
  %next_mod = call i32 @ps_kind(ptr %ps, i64 1)
  %is_nested = icmp eq i32 %next_mod, 20 ; TOK_MODULE
  br i1 %is_nested, label %parse_nested_mod, label %skip_div
skip_div:
  call void @ps_adv(ptr %ps)
  br label %unit_loop
parse_nested_mod:
  %sub_m = call ptr @parse_module_from_ps(ptr %ps)
  %sm_null = icmp eq ptr %sub_m, null
  br i1 %sm_null, label %fail, label %push_sub_mod
push_sub_mod:
  call i32 @buf_push_ptr(ptr %sub_buf, ptr %sub_m)
  %end_k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_end_sub = icmp eq i32 %end_k, 3 ; TOK_MODULE_END '===='
  br i1 %is_end_sub, label %eat_sub_end, label %unit_loop
eat_sub_end:
  call void @ps_adv(ptr %ps)
  br label %unit_loop

u_extends:
  call void @ps_adv(ptr %ps)
  br label %ext_loop
ext_loop:
  %esym = call i32 @ps_sym(ptr %ps, i64 0)
  %eok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %eok, label %ext_push, label %fail
ext_push:
  call void @buf_push_i32(ptr %ext_buf, i32 %esym)
  %ek = call i32 @ps_kind(ptr %ps, i64 0)
  %e_cm = icmp eq i32 %ek, 68
  br i1 %e_cm, label %ext_cm, label %unit_loop
ext_cm:
  call void @ps_adv(ptr %ps)
  br label %ext_loop

u_vars:
  call void @ps_adv(ptr %ps)
  br label %var_loop
var_loop:
  %vsym = call i32 @ps_sym(ptr %ps, i64 0)
  %vok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %vok, label %var_push, label %fail
var_push:
  call void @buf_push_i32(ptr %vars_buf, i32 %vsym)
  %vk = call i32 @ps_kind(ptr %ps, i64 0)
  %v_cm = icmp eq i32 %vk, 68
  br i1 %v_cm, label %var_cm, label %unit_loop
var_cm:
  call void @ps_adv(ptr %ps)
  br label %var_loop

u_consts:
  call void @ps_adv(ptr %ps)
  br label %cst_loop
cst_loop:
  %csym = call i32 @ps_sym(ptr %ps, i64 0)
  %cok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %cok, label %cst_push, label %fail
cst_push:
  call void @buf_push_i32(ptr %consts_buf, i32 %csym)
  ; Skip optional higher-order signature `Op(_, _)`
  %ck0 = call i32 @ps_kind(ptr %ps, i64 0)
  %c_lp = icmp eq i32 %ck0, 60
  br i1 %c_lp, label %cst_ho, label %cst_chk_cm
cst_ho:
  call void @ps_adv(ptr %ps)
  br label %cho_l
cho_l:
  %chk = call i32 @ps_kind(ptr %ps, i64 0)
  %ch_rp = icmp eq i32 %chk, 61
  %ch_eof = icmp eq i32 %chk, 0
  %ch_d = or i1 %ch_rp, %ch_eof
  br i1 %ch_d, label %cho_e, label %cho_s
cho_s:
  call void @ps_adv(ptr %ps)
  br label %cho_l
cho_e:
  call i1 @ps_expect(ptr %ps, i32 61)
  br label %cst_chk_cm
cst_chk_cm:
  %ck = call i32 @ps_kind(ptr %ps, i64 0)
  %c_cm = icmp eq i32 %ck, 68
  br i1 %c_cm, label %cst_cm, label %unit_loop
cst_cm:
  call void @ps_adv(ptr %ps)
  br label %cst_loop

u_recursive:
  call void @ps_adv(ptr %ps)
  br label %trec_loop
trec_loop:
  %trierr = call i32 @parse_recursive_item(ptr %ps)
  %triok = icmp eq i32 %trierr, 0
  br i1 %triok, label %trec_cm_chk, label %fail
trec_cm_chk:
  %trk2 = call i32 @ps_kind(ptr %ps, i64 0)
  %tr_cm = icmp eq i32 %trk2, 68
  br i1 %tr_cm, label %trec_cm, label %unit_loop
trec_cm:
  call void @ps_adv(ptr %ps)
  br label %trec_loop

u_assume:
  %aline = call i32 @ps_line(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps) ; eat ASSUME
  ; Optional `Name ==`
  %ak0 = call i32 @ps_kind(ptr %ps, i64 0)
  %ak1 = call i32 @ps_kind(ptr %ps, i64 1)
  %a_id = icmp eq i32 %ak0, 10
  %a_df = icmp eq i32 %ak1, 80 ; '=='
  %has_aname = and i1 %a_id, %a_df
  br i1 %has_aname, label %eat_aname, label %no_aname
eat_aname:
  %asym_v = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  call void @ps_adv(ptr %ps)
  br label %parse_aexpr
no_aname:
  br label %parse_aexpr
parse_aexpr:
  %asym = phi i32 [ %asym_v, %eat_aname ], [ 0, %no_aname ]
  %aexpr = call ptr @parse_expr(ptr %ps)
  %an = icmp eq ptr %aexpr, null
  br i1 %an, label %fail, label %push_assume
push_assume:
  %anode = call ptr @ast_new(ptr %arena, i32 42, i32 %asym, i32 %aline) ; AST_OP_DEF with AST_FLAG_ASSUME (16)
  %p_afl = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 3
  %p_ac0 = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 5
  store i32 16, ptr %p_afl, align 4
  store ptr %aexpr, ptr %p_ac0, align 8
  call i32 @buf_push_ptr(ptr %ops_buf, ptr %anode)
  br label %unit_loop

u_theorem:
  ; Check for named `THEOREM Name == expr` (not `ASSUME ... PROVE ...`); keep as 0-arg AST_OP_DEF for `Name!:` / `ASSUME Name`
  %tline = call i32 @ps_line(ptr %ps, i64 0)
  %tk1 = call i32 @ps_kind(ptr %ps, i64 1)
  %tk2 = call i32 @ps_kind(ptr %ps, i64 2)
  %tk3 = call i32 @ps_kind(ptr %ps, i64 3)
  %t_id1 = icmp eq i32 %tk1, 10
  %t_eq2 = icmp eq i32 %tk2, 80 ; '=='
  %t_not_asm = icmp ne i32 %tk3, 24 ; not ASSUME
  %t_a = and i1 %t_id1, %t_eq2
  %try_named_thm = and i1 %t_a, %t_not_asm
  br i1 %try_named_thm, label %thm_try_parse, label %thm_skip_all

thm_try_parse:
  %p_tpos = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %p_tcd  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 5
  %saved_tpos = load i64, ptr %p_tpos, align 8
  %saved_tcd  = load i32, ptr %p_tcd, align 4
  %tsym = call i32 @ps_sym(ptr %ps, i64 1)
  call void @ps_adv(ptr %ps) ; eat THEOREM/LEMMA
  call void @ps_adv(ptr %ps) ; eat Name
  call void @ps_adv(ptr %ps) ; eat '=='
  store i32 1, ptr @g_ps_silent, align 4 ; silent speculative parse
  %texpr = call ptr @parse_expr(ptr %ps)
  store i32 0, ptr @g_ps_silent, align 4
  %tev = load i32, ptr %p_err, align 4
  store i32 0, ptr %p_err, align 4
  %tok_ok1 = icmp ne ptr %texpr, null
  %tok_ok2 = icmp eq i32 %tev, 0
  %tok_ok  = and i1 %tok_ok1, %tok_ok2
  br i1 %tok_ok, label %thm_keep_op, label %thm_rollback

thm_keep_op:
  %tnode = call ptr @ast_new(ptr %arena, i32 42, i32 %tsym, i32 %tline) ; 0-arg AST_OP_DEF
  %p_tc0 = getelementptr inbounds %AstNode, ptr %tnode, i32 0, i32 5
  store ptr %texpr, ptr %p_tc0, align 8
  call i32 @buf_push_ptr(ptr %ops_buf, ptr %tnode)
  call void @skip_proof_tail(ptr %ps)
  br label %unit_loop

thm_rollback:
  store i64 %saved_tpos, ptr %p_tpos, align 8
  store i32 %saved_tcd, ptr %p_tcd, align 4
  br label %thm_skip_all

thm_skip_all:
  call void @skip_theorem_or_proof(ptr %ps)
  br label %unit_loop

u_local:
  call void @ps_adv(ptr %ps) ; eat LOCAL
  %lk = call i32 @ps_kind(ptr %ps, i64 0)
  %l_inst = icmp eq i32 %lk, 27
  br i1 %l_inst, label %local_inst, label %local_id
local_inst:
  %li = call ptr @parse_instance(ptr %ps, i32 0, i32 1)
  %lin = icmp eq ptr %li, null
  br i1 %lin, label %fail, label %push_linst
push_linst:
  call i32 @buf_push_ptr(ptr %inst_buf, ptr %li)
  br label %unit_loop
local_id:
  ; Could be LOCAL Alias[(params)] == INSTANCE ... or LOCAL Op == ...
  %is_lalias = call i1 @ps_is_inst_def(ptr %ps)
  br i1 %is_lalias, label %local_alias_inst, label %local_op
local_alias_inst:
  %lasym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %lak = call i32 @ps_kind(ptr %ps, i64 0)
  %la_lp = icmp eq i32 %lak, 60
  br i1 %la_lp, label %la_eat_p, label %la_eat_def
la_eat_p:
  %la_pcnt = alloca i64, align 8
  call ptr @parse_param_list(ptr %ps, ptr %la_pcnt)
  br label %la_eat_def
la_eat_def:
  call void @ps_adv(ptr %ps) ; eat '=='
  %lai = call ptr @parse_instance(ptr %ps, i32 %lasym, i32 1)
  %lain = icmp eq ptr %lai, null
  br i1 %lain, label %fail, label %push_lainst
push_lainst:
  call i32 @buf_push_ptr(ptr %inst_buf, ptr %lai)
  br label %unit_loop
local_op:
  %lop = call ptr @parse_op_def(ptr %ps, i32 1)
  %lopn = icmp eq ptr %lop, null
  br i1 %lopn, label %fail, label %push_lop
push_lop:
  call void @parse_mark_recursive(ptr %ps, ptr %lop)
  call i32 @buf_push_ptr(ptr %ops_buf, ptr %lop)
  br label %unit_loop

u_instance:
  %in = call ptr @parse_instance(ptr %ps, i32 0, i32 0)
  %inn = icmp eq ptr %in, null
  br i1 %inn, label %fail, label %push_inst
push_inst:
  call i32 @buf_push_ptr(ptr %inst_buf, ptr %in)
  br label %unit_loop

u_ident:
  ; Check for top-level TLAPS `USE ...` / `HIDE ...` directives
  %is_tuse = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.str_USE, i64 3)
  %is_thid = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.str_HIDE, i64 4)
  %is_tlaps_dir = or i1 %is_tuse, %is_thid
  br i1 %is_tlaps_dir, label %u_tlaps_dir, label %u_ident_real
u_tlaps_dir:
  call void @skip_theorem_or_proof(ptr %ps)
  br label %unit_loop
u_ident_real:
  ; Check for `Alias[(params)] == INSTANCE ...`
  %is_alias = call i1 @ps_is_inst_def(ptr %ps)
  br i1 %is_alias, label %alias_inst, label %top_op
alias_inst:
  %iasym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %iak = call i32 @ps_kind(ptr %ps, i64 0)
  %ia_lp = icmp eq i32 %iak, 60
  br i1 %ia_lp, label %ia_eat_p, label %ia_eat_def
ia_eat_p:
  %ia_pcnt = alloca i64, align 8
  call ptr @parse_param_list(ptr %ps, ptr %ia_pcnt)
  br label %ia_eat_def
ia_eat_def:
  call void @ps_adv(ptr %ps) ; eat '=='
  %ai = call ptr @parse_instance(ptr %ps, i32 %iasym, i32 0)
  %ain = icmp eq ptr %ai, null
  br i1 %ain, label %fail, label %push_ainst
push_ainst:
  call i32 @buf_push_ptr(ptr %inst_buf, ptr %ai)
  br label %unit_loop
top_op:
  %op = call ptr @parse_op_def(ptr %ps, i32 0)
  %opn = icmp eq ptr %op, null
  br i1 %opn, label %fail, label %push_op
push_op:
  call void @parse_mark_recursive(ptr %ps, ptr %op)
  call i32 @buf_push_ptr(ptr %ops_buf, ptr %op)
  br label %unit_loop

bad_unit:
  call void @ps_error(ptr %ps, ptr @.err_expected)
  br label %fail

done:
  %mod = call ptr @arena_alloc(ptr %arena, i64 96) ; sizeof(%Module)
  %oom = icmp eq ptr %mod, null
  br i1 %oom, label %fail, label %fill_mod

fill_mod:
  %vb_p = alloca i64, align 8
  %cb_p = alloca i64, align 8
  %eb_p = alloca i64, align 8
  %ob_p = alloca i64, align 8
  %ib_p = alloca i64, align 8
  %sb_p = alloca i64, align 8
  %v_arr = call ptr @buf_to_arena(ptr %arena, ptr %vars_buf, ptr %vb_p)
  %c_arr = call ptr @buf_to_arena(ptr %arena, ptr %consts_buf, ptr %cb_p)
  %e_arr = call ptr @buf_to_arena(ptr %arena, ptr %ext_buf, ptr %eb_p)
  %o_arr = call ptr @buf_to_arena(ptr %arena, ptr %ops_buf, ptr %ob_p)
  %i_arr = call ptr @buf_to_arena(ptr %arena, ptr %inst_buf, ptr %ib_p)
  %s_arr = call ptr @buf_to_arena(ptr %arena, ptr %sub_buf, ptr %sb_p)

  %vb = load i64, ptr %vb_p, align 8
  %cb = load i64, ptr %cb_p, align 8
  %eb = load i64, ptr %eb_p, align 8
  %ob = load i64, ptr %ob_p, align 8
  %ib = load i64, ptr %ib_p, align 8
  %sb = load i64, ptr %sb_p, align 8
  %n_vars64   = udiv i64 %vb, 4
  %n_consts64 = udiv i64 %cb, 4
  %n_ext64    = udiv i64 %eb, 4
  %n_ops      = udiv i64 %ob, 8
  %n_insts    = udiv i64 %ib, 8
  %n_subs     = udiv i64 %sb, 8
  %n_vars     = trunc i64 %n_vars64 to i32
  %n_consts   = trunc i64 %n_consts64 to i32
  %n_ext      = trunc i64 %n_ext64 to i32

  ; Allocate const_vals array (%Val*[num_consts]) initialized to null
  %has_c = icmp sgt i64 %n_consts64, 0
  br i1 %has_c, label %alloc_cv, label %no_cv
alloc_cv:
  %cv_bytes = shl i64 %n_consts64, 3
  %cv_ptr = call ptr @arena_alloc(ptr %arena, i64 %cv_bytes)
  br label %store_mod
no_cv:
  br label %store_mod

store_mod:
  %cvals = phi ptr [ %cv_ptr, %alloc_cv ], [ null, %no_cv ]
  %m0  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %m1  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %m2  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %m3  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %m4  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 4
  %m5  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 5
  %m6  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 6
  %m7  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 7
  %m8  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %m9  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %m10 = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %m11 = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %m12 = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %m13 = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  store i32 %mod_name, ptr %m0, align 4
  store i32 %n_vars,   ptr %m1, align 4
  store ptr %v_arr,    ptr %m2, align 8
  store i32 %n_consts, ptr %m3, align 4
  store i32 %n_ext,    ptr %m4, align 4
  store ptr %c_arr,    ptr %m5, align 8
  store ptr %cvals,    ptr %m6, align 8
  store ptr %e_arr,    ptr %m7, align 8
  store ptr %o_arr,    ptr %m8, align 8
  store i64 %n_ops,    ptr %m9, align 8
  store ptr %i_arr,    ptr %m10, align 8
  store i64 %n_insts,  ptr %m11, align 8
  store ptr %s_arr,    ptr %m12, align 8
  store i64 %n_subs,   ptr %m13, align 8
  store ptr %old_recbuf, ptr %p_recbuf, align 8
  call void @buf_free(ptr %rec_buf)
  ret ptr %mod

fail:
  store ptr %old_recbuf, ptr %p_recbuf, align 8
  call void @buf_free(ptr %rec_buf)
  call void @buf_free(ptr %vars_buf)
  call void @buf_free(ptr %consts_buf)
  call void @buf_free(ptr %ext_buf)
  call void @buf_free(ptr %ops_buf)
  call void @buf_free(ptr %inst_buf)
  call void @buf_free(ptr %sub_buf)
  ret ptr null
}

; =============================================================================
; .cfg Parser: @parse_cfg(ptr %arena, ptr %tokens, i64 %num_tokens, ptr %out_cfg)
; =============================================================================

; Classify a .cfg directive keyword at current token -> 0 if not a directive
; 1=SPECIFICATION, 2=INIT, 3=NEXT, 4=INVARIANT(S), 5=PROPERTY/IES,
; 6=CONSTANT(S), 7=CONSTRAINT(S)/STATE_CONSTRAINT(S), 8=CHECK_DEADLOCK,
; 9=SKIP_ONE (VIEW/SYMMETRY/ALIAS), 10=SKIP_LIST (ACTION_CONSTRAINT(S)/POSTCONDITION(S))
define private i32 @cfg_directive_kind(ptr %ps) #0 {
entry:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_id = icmp eq i32 %k, 10
  br i1 %is_id, label %check, label %none

check:
  %d1 = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_SPEC, i64 13)
  br i1 %d1, label %r1, label %c2
r1: ret i32 1
c2:
  %d2 = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_INIT, i64 4)
  br i1 %d2, label %r2, label %c3
r2: ret i32 2
c3:
  %d3 = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_NEXT, i64 4)
  br i1 %d3, label %r3, label %c4
r3: ret i32 3
c4:
  %d4a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_INV, i64 9)
  %d4b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_INVS, i64 10)
  %d4 = or i1 %d4a, %d4b
  br i1 %d4, label %r4, label %c5
r4: ret i32 4
c5:
  %d5a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_PROP, i64 8)
  %d5b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_PROPS, i64 10)
  %d5 = or i1 %d5a, %d5b
  br i1 %d5, label %r5, label %c6
r5: ret i32 5
c6:
  %d6a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_CONST, i64 8)
  %d6b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_CONSTS, i64 9)
  %d6 = or i1 %d6a, %d6b
  br i1 %d6, label %r6, label %c7
r6: ret i32 6
c7:
  %d7a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_CONSTR, i64 10)
  %d7b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_CONSTRS, i64 11)
  %d7c = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_SCONSTR, i64 16)
  %d7d = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_SCONSTRS, i64 17)
  %d7ab = or i1 %d7a, %d7b
  %d7cd = or i1 %d7c, %d7d
  %d7 = or i1 %d7ab, %d7cd
  br i1 %d7, label %r7, label %c8
r7: ret i32 7
c8:
  %d8 = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_CHKDL, i64 14)
  br i1 %d8, label %r8, label %c9
r8: ret i32 8
c9:
  %d9a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_SYMMETRY, i64 8)
  br i1 %d9a, label %r11, label %c9_skip
r11: ret i32 11
c9_skip:
  %d9b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_VIEW, i64 4)
  br i1 %d9b, label %r13, label %c9_alias
r13: ret i32 13
c9_alias:
  %d9c = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_ALIAS, i64 5)
  br i1 %d9c, label %r14, label %c10
r14: ret i32 14
c10:
  %d10a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_ACONSTR, i64 17)
  %d10b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_ACONSTRS, i64 18)
  %d10ab = or i1 %d10a, %d10b
  br i1 %d10ab, label %r12, label %c10_post
r12: ret i32 12
c10_post:
  %d10c = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_POST, i64 13)
  %d10d = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_POSTS, i64 14)
  %d10cd = or i1 %d10c, %d10d
  br i1 %d10cd, label %r15, label %c10_span
r15: ret i32 15
c10_span:
  %d16a = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_SPAN, i64 4)
  %d16b = call i1 @ps_text_eq(ptr %ps, i64 0, ptr @.cfg_SPANS, i64 5)
  %d16 = or i1 %d16a, %d16b
  br i1 %d16, label %r16, label %none
r16: ret i32 16

none:
  ret i32 0
}

; Parse a .cfg constant value literal: [ModName]?, int, -int, TRUE/FALSE, string, model_val (or ident if override), { ... }
define private ptr @parse_cfg_val(ptr %ps, i1 %is_override) #0 {
entry:
  %arena = call ptr @ps_arena(ptr %ps)
  %k_init = call i32 @ps_kind(ptr %ps, i64 0)
  %is_lbr = icmp eq i32 %k_init, 62 ; '[' -> optional [ModuleName] scope prefix
  br i1 %is_lbr, label %skip_mod_scope, label %dispatch

skip_mod_scope:
  call void @ps_adv(ptr %ps) ; eat '['
  %ok_mid = call i1 @ps_expect(ptr %ps, i32 10) ; module name ident
  br i1 %ok_mid, label %eat_rbr, label %fail
eat_rbr:
  %ok_rbr = call i1 @ps_expect(ptr %ps, i32 63) ; ']'
  br i1 %ok_rbr, label %dispatch, label %fail

dispatch:
  %k0    = call i32 @ps_kind(ptr %ps, i64 0)
  %line  = call i32 @ps_line(ptr %ps, i64 0)

  switch i32 %k0, label %bad [
    i32 11, label %v_int
    i32 93, label %v_neg
    i32 43, label %v_true
    i32 44, label %v_false
    i32 12, label %v_str
    i32 10, label %v_ident
    i32 64, label %v_set
  ]

v_int:
  %iv = call i64 @ps_int(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %ni = call ptr @ast_new(ptr %arena, i32 1, i32 0, i32 %line)
  %pi = getelementptr inbounds %AstNode, ptr %ni, i32 0, i32 4
  store i64 %iv, ptr %pi, align 8
  ret ptr %ni

v_neg:
  call void @ps_adv(ptr %ps)
  %nv = call i64 @ps_int(ptr %ps, i64 0)
  %ok = call i1 @ps_expect(ptr %ps, i32 11)
  br i1 %ok, label %mk_neg, label %fail
mk_neg:
  %neg = sub i64 0, %nv
  %nn = call ptr @ast_new(ptr %arena, i32 1, i32 0, i32 %line)
  %pn = getelementptr inbounds %AstNode, ptr %nn, i32 0, i32 4
  store i64 %neg, ptr %pn, align 8
  ret ptr %nn

v_true:
  call void @ps_adv(ptr %ps)
  %nt = call ptr @ast_new(ptr %arena, i32 2, i32 0, i32 %line)
  %pt = getelementptr inbounds %AstNode, ptr %nt, i32 0, i32 4
  store i64 1, ptr %pt, align 8
  ret ptr %nt

v_false:
  call void @ps_adv(ptr %ps)
  %nf = call ptr @ast_new(ptr %arena, i32 2, i32 0, i32 %line)
  ret ptr %nf

v_str:
  %ssym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %ns = call ptr @ast_new(ptr %arena, i32 3, i32 %ssym, i32 %line)
  ret ptr %ns

v_ident:
  %isym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %ak = select i1 %is_override, i32 4, i32 7 ; AST_IDENT for <-, AST_MODEL_VAL for =
  %nid = call ptr @ast_new(ptr %arena, i32 %ak, i32 %isym, i32 %line)
  ret ptr %nid

v_set:
  call void @ps_adv(ptr %ps) ; eat '{'
  %sbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %sbuf, i64 64)
  %sk0 = call i32 @ps_kind(ptr %ps, i64 0)
  %is_rb = icmp eq i32 %sk0, 65
  br i1 %is_rb, label %s_close, label %s_loop
s_loop:
  %el = call ptr @parse_cfg_val(ptr %ps, i1 false)
  %eln = icmp eq ptr %el, null
  br i1 %eln, label %s_fail, label %s_push
s_push:
  call i32 @buf_push_ptr(ptr %sbuf, ptr %el)
  %sk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_cm = icmp eq i32 %sk, 68
  br i1 %is_cm, label %s_cm, label %s_close
s_cm:
  call void @ps_adv(ptr %ps)
  br label %s_loop
s_close:
  %sok = call i1 @ps_expect(ptr %ps, i32 65) ; '}'
  br i1 %sok, label %mk_set, label %s_fail
s_fail:
  call void @buf_free(ptr %sbuf)
  ret ptr null
mk_set:
  %sbytes_p = alloca i64, align 8
  %sarr = call ptr @buf_to_arena(ptr %arena, ptr %sbuf, ptr %sbytes_p)
  %sbytes = load i64, ptr %sbytes_p, align 8
  %scnt = udiv i64 %sbytes, 8
  %sn = call ptr @ast_new(ptr %arena, i32 23, i32 0, i32 %line) ; AST_SET_ENUM
  %p_sit = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 8
  %p_scn = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 9
  store ptr %sarr, ptr %p_sit, align 8
  store i64 %scnt, ptr %p_scn, align 8
  ret ptr %sn

bad:
  call void @ps_error(ptr %ps, ptr @.err_cfg)
  br label %fail
fail:
  ret ptr null
}

define i32 @parse_cfg(ptr %arena, ptr %tokens, i64 %num_tokens, ptr %out_cfg) #0 {
entry:
  %t_null = icmp eq ptr %tokens, null
  %c_null = icmp eq ptr %out_cfg, null
  %n_bad  = icmp sle i64 %num_tokens, 0
  %b0 = or i1 %t_null, %c_null
  %bad_in = or i1 %b0, %n_bad
  br i1 %bad_in, label %bad_cfg_ret, label %init_cfg
bad_cfg_ret:
  ret i32 -1
init_cfg:
  %ps = alloca %ParseState, align 8
  %p_ar   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 0
  %p_toks = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 1
  %p_num  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 2
  %p_pos  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %p_err  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 4
  %p_cd   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 5
  %p_rb   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 7
  %p_rd   = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 8
  store ptr %arena, ptr %p_ar, align 8
  store ptr %tokens, ptr %p_toks, align 8
  store i64 %num_tokens, ptr %p_num, align 8
  store i64 0, ptr %p_pos, align 8
  store i32 0, ptr %p_err, align 4
  store i32 0, ptr %p_cd, align 4
  store ptr null, ptr %p_rb, align 8
  store i32 0, ptr %p_rd, align 4

  ; Default check_deadlock = 1 if not already zeroed? Caller zeroes %Config, set default 1
  %p_dl = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 3
  store i32 1, ptr %p_dl, align 4

  %inv_buf = alloca %Buf, align 8
  %prp_buf = alloca %Buf, align 8
  %cst_buf = alloca %Buf, align 8
  %cns_buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %inv_buf, i64 64)
  call i32 @buf_init(ptr %prp_buf, i64 64)
  call i32 @buf_init(ptr %cst_buf, i64 128)
  call i32 @buf_init(ptr %cns_buf, i64 64)
  br label %loop

loop:
  %ev = load i32, ptr %p_err, align 4
  %he = icmp ne i32 %ev, 0
  br i1 %he, label %fail, label %chk_eof

chk_eof:
  %k = call i32 @ps_kind(ptr %ps, i64 0)
  %is_eof = icmp eq i32 %k, 0
  br i1 %is_eof, label %done, label %dispatch

dispatch:
  %dk = call i32 @cfg_directive_kind(ptr %ps)
  switch i32 %dk, label %bad_dir [
    i32 1,  label %d_spec
    i32 2,  label %d_init
    i32 3,  label %d_next
    i32 4,  label %d_inv
    i32 5,  label %d_prop
    i32 6,  label %d_const
    i32 7,  label %d_constr
    i32 8,  label %d_chkdl
    i32 9,  label %d_skip1
    i32 10, label %d_skiplist
    i32 11, label %d_symmetry
    i32 12, label %d_aconstr
    i32 13, label %d_view
    i32 14, label %d_alias
    i32 15, label %d_post
    i32 16, label %d_span
  ]

d_spec:
  call void @ps_adv(ptr %ps)
  %ssym = call i32 @ps_sym(ptr %ps, i64 0)
  %sok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %sok, label %st_spec, label %fail
st_spec:
  %p_spec = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 2
  store i32 %ssym, ptr %p_spec, align 4
  br label %loop

d_init:
  call void @ps_adv(ptr %ps)
  %isym = call i32 @ps_sym(ptr %ps, i64 0)
  %iok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %iok, label %st_init, label %fail
st_init:
  %p_init = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 0
  store i32 %isym, ptr %p_init, align 4
  br label %loop

d_next:
  call void @ps_adv(ptr %ps)
  %nsym = call i32 @ps_sym(ptr %ps, i64 0)
  %nok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %nok, label %st_next, label %fail
st_next:
  %p_next = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 1
  store i32 %nsym, ptr %p_next, align 4
  br label %loop

d_inv:
  call void @ps_adv(ptr %ps)
  br label %inv_l
inv_l:
  %ik = call i32 @ps_kind(ptr %ps, i64 0)
  %i_id = icmp eq i32 %ik, 10
  br i1 %i_id, label %inv_chk, label %loop
inv_chk:
  %id2 = call i32 @cfg_directive_kind(ptr %ps)
  %i_nd = icmp eq i32 %id2, 0
  br i1 %i_nd, label %inv_push, label %loop
inv_push:
  %iv_s = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  call void @buf_push_i32(ptr %inv_buf, i32 %iv_s)
  br label %inv_l

d_prop:
  call void @ps_adv(ptr %ps)
  br label %prp_l
prp_l:
  %pk = call i32 @ps_kind(ptr %ps, i64 0)
  %p_id = icmp eq i32 %pk, 10
  br i1 %p_id, label %prp_chk, label %loop
prp_chk:
  %pd2 = call i32 @cfg_directive_kind(ptr %ps)
  %p_nd = icmp eq i32 %pd2, 0
  br i1 %p_nd, label %prp_push, label %loop
prp_push:
  %pv_s = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  call void @buf_push_i32(ptr %prp_buf, i32 %pv_s)
  br label %prp_l

d_constr:
  call void @ps_adv(ptr %ps)
  br label %cns_l
cns_l:
  %ck = call i32 @ps_kind(ptr %ps, i64 0)
  %c_id = icmp eq i32 %ck, 10
  br i1 %c_id, label %cns_chk, label %loop
cns_chk:
  %cd2 = call i32 @cfg_directive_kind(ptr %ps)
  %c_nd = icmp eq i32 %cd2, 0
  br i1 %c_nd, label %cns_push, label %loop
cns_push:
  %cv_s = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  call void @buf_push_i32(ptr %cns_buf, i32 %cv_s)
  br label %cns_l

d_chkdl:
  call void @ps_adv(ptr %ps)
  %dlk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_tr = icmp eq i32 %dlk, 43
  br i1 %is_tr, label %dl_true, label %dl_chk_f
dl_true:
  call void @ps_adv(ptr %ps)
  store i32 1, ptr %p_dl, align 4
  br label %loop
dl_chk_f:
  %is_fa = icmp eq i32 %dlk, 44
  br i1 %is_fa, label %dl_false, label %bad_dir
dl_false:
  call void @ps_adv(ptr %ps)
  store i32 0, ptr %p_dl, align 4
  br label %loop

d_skip1:
  call void @ps_adv(ptr %ps)
  %sk1ok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %sk1ok, label %loop, label %fail

d_symmetry:
  call void @ps_adv(ptr %ps)
  %symsym = call i32 @ps_sym(ptr %ps, i64 0)
  %symok = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %symok, label %st_sym, label %fail
st_sym:
  %p_sym = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 14
  store i32 %symsym, ptr %p_sym, align 4
  br label %loop

d_aconstr:
  call void @ps_adv(ptr %ps)
  br label %ac_l
ac_l:
  %ack = call i32 @ps_kind(ptr %ps, i64 0)
  %ac_id = icmp eq i32 %ack, 10
  br i1 %ac_id, label %ac_chk, label %loop
ac_chk:
  %acd = call i32 @cfg_directive_kind(ptr %ps)
  %ac_nd = icmp eq i32 %acd, 0
  br i1 %ac_nd, label %ac_set, label %loop
ac_set:
  %ac_s = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  call void @cfg_ext_set(ptr %out_cfg, i32 1, i32 %ac_s)
  br label %ac_l

d_view:
  call void @ps_adv(ptr %ps)
  %vsym2 = call i32 @ps_sym(ptr %ps, i64 0)
  %vok2 = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %vok2, label %st_view, label %fail
st_view:
  call void @cfg_ext_set(ptr %out_cfg, i32 2, i32 %vsym2)
  br label %loop

d_alias:
  call void @ps_adv(ptr %ps)
  %asym2 = call i32 @ps_sym(ptr %ps, i64 0)
  %aok2 = call i1 @ps_expect(ptr %ps, i32 10)
  br i1 %aok2, label %st_alias, label %fail
st_alias:
  call void @cfg_ext_set(ptr %out_cfg, i32 3, i32 %asym2)
  br label %loop

d_post:
  call void @ps_adv(ptr %ps)
  br label %po_l
po_l:
  %pok = call i32 @ps_kind(ptr %ps, i64 0)
  %po_id = icmp eq i32 %pok, 10
  br i1 %po_id, label %po_chk, label %loop
po_chk:
  %pod = call i32 @cfg_directive_kind(ptr %ps)
  %po_nd = icmp eq i32 %pod, 0
  br i1 %po_nd, label %po_set, label %loop
po_set:
  %po_s = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  call void @cfg_ext_set(ptr %out_cfg, i32 4, i32 %po_s)
  br label %po_l

d_skiplist:
  call void @ps_adv(ptr %ps)
  br label %skl_l
skl_l:
  %sklk = call i32 @ps_kind(ptr %ps, i64 0)
  %skl_id = icmp eq i32 %sklk, 10
  br i1 %skl_id, label %skl_chk, label %loop
skl_chk:
  %skld = call i32 @cfg_directive_kind(ptr %ps)
  %skl_nd = icmp eq i32 %skld, 0
  br i1 %skl_nd, label %skl_adv, label %loop
skl_adv:
  call void @ps_adv(ptr %ps)
  br label %skl_l

d_const:
  call void @ps_adv(ptr %ps)
  br label %cst_l
cst_l:
  %tk = call i32 @ps_kind(ptr %ps, i64 0)
  %t_id = icmp eq i32 %tk, 10
  br i1 %t_id, label %cst_chk, label %loop
cst_chk:
  %td = call i32 @cfg_directive_kind(ptr %ps)
  %t_nd = icmp eq i32 %td, 0
  br i1 %t_nd, label %cst_item, label %loop
cst_item:
  %cline = call i32 @ps_line(ptr %ps, i64 0)
  %cname = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %opk = call i32 @ps_kind(ptr %ps, i64 0)
  %is_eq = icmp eq i32 %opk, 86  ; '='
  %is_la = icmp eq i32 %opk, 109 ; '<-'
  %ok_op = or i1 %is_eq, %is_la
  br i1 %ok_op, label %cst_val, label %bad_dir
cst_val:
  call void @ps_adv(ptr %ps)
  %cval = call ptr @parse_cfg_val(ptr %ps, i1 %is_la)
  %cvn = icmp eq ptr %cval, null
  br i1 %cvn, label %fail, label %cst_push
cst_push:
  %sub = call ptr @ast_new(ptr %arena, i32 44, i32 %cname, i32 %cline) ; AST_SUBST
  %cflags = select i1 %is_la, i32 4, i32 0 ; AST_FLAG_CFG_OVERRIDE = 4
  %p_sfl = getelementptr inbounds %AstNode, ptr %sub, i32 0, i32 3
  %p_sc0 = getelementptr inbounds %AstNode, ptr %sub, i32 0, i32 5
  store i32 %cflags, ptr %p_sfl, align 4
  store ptr %cval, ptr %p_sc0, align 8
  call i32 @buf_push_ptr(ptr %cst_buf, ptr %sub)
  br label %cst_l

d_span:
  call void @ps_adv(ptr %ps)
  br label %spn_l
spn_l:
  %spk = call i32 @ps_kind(ptr %ps, i64 0)
  %sp_id = icmp eq i32 %spk, 10
  br i1 %sp_id, label %spn_chk, label %loop
spn_chk:
  %spd = call i32 @cfg_directive_kind(ptr %ps)
  %sp_nd = icmp eq i32 %spd, 0
  br i1 %sp_nd, label %spn_item, label %loop
spn_item:
  %sp_sym = call i32 @ps_sym(ptr %ps, i64 0)
  call void @ps_adv(ptr %ps)
  %sp_eq = call i1 @ps_expect(ptr %ps, i32 86)
  br i1 %sp_eq, label %spn_lo, label %bad_dir
spn_lo:
  %sp_lk0 = call i32 @ps_kind(ptr %ps, i64 0)
  %sp_lneg = icmp eq i32 %sp_lk0, 93
  br i1 %sp_lneg, label %spn_lo_neg, label %spn_lo_pos
spn_lo_neg:
  call void @ps_adv(ptr %ps)
  %sp_lv0 = call i64 @ps_int(ptr %ps, i64 0)
  %sp_lok0 = call i1 @ps_expect(ptr %ps, i32 11)
  br i1 %sp_lok0, label %spn_lo_n2, label %bad_dir
spn_lo_n2:
  %sp_lvn = sub i64 0, %sp_lv0
  br label %spn_dd
spn_lo_pos:
  %sp_lvp = call i64 @ps_int(ptr %ps, i64 0)
  %sp_lok1 = call i1 @ps_expect(ptr %ps, i32 11)
  br i1 %sp_lok1, label %spn_dd, label %bad_dir
spn_dd:
  %sp_lo = phi i64 [ %sp_lvn, %spn_lo_n2 ], [ %sp_lvp, %spn_lo_pos ]
  %sp_ddok = call i1 @ps_expect(ptr %ps, i32 98)
  br i1 %sp_ddok, label %spn_hi, label %bad_dir
spn_hi:
  %sp_hk0 = call i32 @ps_kind(ptr %ps, i64 0)
  %sp_hneg = icmp eq i32 %sp_hk0, 93
  br i1 %sp_hneg, label %spn_hi_neg, label %spn_hi_pos
spn_hi_neg:
  call void @ps_adv(ptr %ps)
  %sp_hv0 = call i64 @ps_int(ptr %ps, i64 0)
  %sp_hok0 = call i1 @ps_expect(ptr %ps, i32 11)
  br i1 %sp_hok0, label %spn_hi_n2, label %bad_dir
spn_hi_n2:
  %sp_hvn = sub i64 0, %sp_hv0
  br label %spn_store
spn_hi_pos:
  %sp_hvp = call i64 @ps_int(ptr %ps, i64 0)
  %sp_hok1 = call i1 @ps_expect(ptr %ps, i32 11)
  br i1 %sp_hok1, label %spn_store, label %bad_dir
spn_store:
  %sp_hi = phi i64 [ %sp_hvn, %spn_hi_n2 ], [ %sp_hvp, %spn_hi_pos ]
  %sp_cnt = load i32, ptr @g_cfg_span_cnt, align 4
  %sp_fits = icmp slt i32 %sp_cnt, 32
  br i1 %sp_fits, label %spn_put, label %spn_l
spn_put:
  %sp_c64 = sext i32 %sp_cnt to i64
  %sp_ps = getelementptr inbounds [32 x i32], ptr @g_cfg_span_sym, i64 0, i64 %sp_c64
  %sp_pl = getelementptr inbounds [32 x i64], ptr @g_cfg_span_lo, i64 0, i64 %sp_c64
  %sp_ph = getelementptr inbounds [32 x i64], ptr @g_cfg_span_hi, i64 0, i64 %sp_c64
  store i32 %sp_sym, ptr %sp_ps, align 4
  store i64 %sp_lo, ptr %sp_pl, align 8
  store i64 %sp_hi, ptr %sp_ph, align 8
  %sp_cnt1 = add i32 %sp_cnt, 1
  store i32 %sp_cnt1, ptr @g_cfg_span_cnt, align 4
  br label %spn_l

bad_dir:
  call void @ps_error(ptr %ps, ptr @.err_cfg)
  br label %fail

done:
  %ib_p = alloca i64, align 8
  %pb_p = alloca i64, align 8
  %cb_p = alloca i64, align 8
  %nb_p = alloca i64, align 8
  %i_arr = call ptr @buf_to_arena(ptr %arena, ptr %inv_buf, ptr %ib_p)
  %p_arr = call ptr @buf_to_arena(ptr %arena, ptr %prp_buf, ptr %pb_p)
  %c_arr = call ptr @buf_to_arena(ptr %arena, ptr %cst_buf, ptr %cb_p)
  %n_arr = call ptr @buf_to_arena(ptr %arena, ptr %cns_buf, ptr %nb_p)

  %ib = load i64, ptr %ib_p, align 8
  %pb = load i64, ptr %pb_p, align 8
  %cb = load i64, ptr %cb_p, align 8
  %nb = load i64, ptr %nb_p, align 8
  %n_invs = udiv i64 %ib, 4
  %n_prps = udiv i64 %pb, 4
  %n_csts = udiv i64 %cb, 8
  %n_cnss = udiv i64 %nb, 4

  %g4  = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 4
  %g5  = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 5
  %g6  = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 6
  %g7  = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 7
  %g8  = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 8
  %g9  = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 9
  %g10 = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 10
  %g11 = getelementptr inbounds %Config, ptr %out_cfg, i32 0, i32 11
  store ptr %i_arr,  ptr %g4,  align 8
  store i64 %n_invs, ptr %g5,  align 8
  store ptr %p_arr,  ptr %g6,  align 8
  store i64 %n_prps, ptr %g7,  align 8
  store ptr %c_arr,  ptr %g8,  align 8
  store i64 %n_csts, ptr %g9,  align 8
  store ptr %n_arr,  ptr %g10, align 8
  store i64 %n_cnss, ptr %g11, align 8
  ret i32 0

fail:
  call void @buf_free(ptr %inv_buf)
  call void @buf_free(ptr %prp_buf)
  call void @buf_free(ptr %cst_buf)
  call void @buf_free(ptr %cns_buf)
  ret i32 1
}

; =============================================================================
; Module Lookup Helpers
; =============================================================================
declare ptr @rt_memset(ptr, i8, i64)

@g_op_cache_en  = internal global i32 0, align 4
@g_op_cache_mod = internal global [8192 x ptr] zeroinitializer, align 8
@g_op_cache_sym = internal global [8192 x i32] zeroinitializer, align 4
@g_op_cache_op  = internal global [8192 x ptr] zeroinitializer, align 8
@g_var_cache_mod = internal global [512 x ptr] zeroinitializer, align 8
@g_var_cache_sym = internal global [512 x i32] zeroinitializer, align 4
@g_var_cache_idx = internal global [512 x i32] zeroinitializer, align 4

define void @module_op_cache_enable() #0 {
entry:
  call ptr @rt_memset(ptr @g_op_cache_mod, i8 0, i64 65536)
  call ptr @rt_memset(ptr @g_var_cache_mod, i8 0, i64 4096)
  store i32 1, ptr @g_op_cache_en, align 4
  ret void
}

define ptr @module_find_op(ptr %mod, i32 %sym_id) #0 {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %not_found, label %chk_sym
chk_sym:
  %is_zero = icmp eq i32 %sym_id, 0
  br i1 %is_zero, label %not_found, label %chk_cache

chk_cache:
  %cen = load i32, ptr @g_op_cache_en, align 4
  %cen_b = icmp ne i32 %cen, 0
  br i1 %cen_b, label %cache_probe, label %scan_ops

cache_probe:
  %m_i = ptrtoint ptr %mod to i64
  %m_sh = lshr i64 %m_i, 4
  %s_z = zext i32 %sym_id to i64
  %s_mul = mul i64 %s_z, 2654435761
  %h0 = xor i64 %m_sh, %s_mul
  %h1 = lshr i64 %h0, 16
  %h2 = xor i64 %h0, %h1
  %cidx = and i64 %h2, 8191
  %cm_p = getelementptr inbounds [8192 x ptr], ptr @g_op_cache_mod, i64 0, i64 %cidx
  %cm = load ptr, ptr %cm_p, align 8
  %cm_eq = icmp eq ptr %cm, %mod
  br i1 %cm_eq, label %cache_chk_s, label %scan_ops

cache_chk_s:
  %cs_p = getelementptr inbounds [8192 x i32], ptr @g_op_cache_sym, i64 0, i64 %cidx
  %cs = load i32, ptr %cs_p, align 4
  %cs_eq = icmp eq i32 %cs, %sym_id
  br i1 %cs_eq, label %cache_hit, label %scan_ops

cache_hit:
  %co_p = getelementptr inbounds [8192 x ptr], ptr @g_op_cache_op, i64 0, i64 %cidx
  %co = load ptr, ptr %co_p, align 8
  ret ptr %co

scan_ops:
  %cidx_save = phi i64 [ 0, %chk_cache ], [ %cidx, %cache_probe ], [ %cidx, %cache_chk_s ]
  %use_c = phi i1 [ false, %chk_cache ], [ true, %cache_probe ], [ true, %cache_chk_s ]
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_num = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops = load ptr, ptr %p_ops, align 8
  %num = load i64, ptr %p_num, align 8
  br label %op_loop

op_loop:
  %i = phi i64 [ 0, %scan_ops ], [ %i_next, %op_next ]
  %done = icmp sge i64 %i, %num
  br i1 %done, label %scan_subs, label %op_chk

op_chk:
  %slot = getelementptr inbounds ptr, ptr %ops, i64 %i
  %op = load ptr, ptr %slot, align 8
  %p_sym = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 1
  %osym = load i32, ptr %p_sym, align 4
  %match = icmp eq i32 %osym, %sym_id
  br i1 %match, label %found, label %op_next

found:
  br label %ret_store

op_next:
  %i_next = add i64 %i, 1
  br label %op_loop

scan_subs:
  %p_subs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %p_nsub = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %subs = load ptr, ptr %p_subs, align 8
  %nsub = load i64, ptr %p_nsub, align 8
  br label %sub_loop

sub_loop:
  %j = phi i64 [ 0, %scan_subs ], [ %j_next, %sub_next ]
  %sdone = icmp sge i64 %j, %nsub
  br i1 %sdone, label %miss_store, label %sub_chk

sub_chk:
  %sslot = getelementptr inbounds ptr, ptr %subs, i64 %j
  %smod = load ptr, ptr %sslot, align 8
  %res = call ptr @module_find_op(ptr %smod, i32 %sym_id)
  %found_sub = icmp ne ptr %res, null
  br i1 %found_sub, label %ret_sub, label %sub_next

ret_sub:
  br label %ret_store

sub_next:
  %j_next = add i64 %j, 1
  br label %sub_loop

miss_store:
  br label %ret_store

ret_store:
  %final_res = phi ptr [ %op, %found ], [ %res, %ret_sub ], [ null, %miss_store ]
  br i1 %use_c, label %do_store, label %do_ret

do_store:
  %sm_p = getelementptr inbounds [8192 x ptr], ptr @g_op_cache_mod, i64 0, i64 %cidx_save
  %ss_p = getelementptr inbounds [8192 x i32], ptr @g_op_cache_sym, i64 0, i64 %cidx_save
  %so_p = getelementptr inbounds [8192 x ptr], ptr @g_op_cache_op, i64 0, i64 %cidx_save
  store ptr %mod, ptr %sm_p, align 8
  store i32 %sym_id, ptr %ss_p, align 4
  store ptr %final_res, ptr %so_p, align 8
  br label %do_ret

do_ret:
  ret ptr %final_res

not_found:
  ret ptr null
}

define i32 @module_find_var(ptr %mod, i32 %sym_id) #0 {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %not_found, label %chk_vc
chk_vc:
  %vcen = load i32, ptr @g_op_cache_en, align 4
  %vcen_b = icmp ne i32 %vcen, 0
  br i1 %vcen_b, label %vc_probe, label %init
vc_probe:
  %vm_i = ptrtoint ptr %mod to i64
  %vm_sh = lshr i64 %vm_i, 4
  %vs_z = zext i32 %sym_id to i64
  %vs_mul = mul i64 %vs_z, 2654435761
  %vh0 = xor i64 %vm_sh, %vs_mul
  %vh1 = lshr i64 %vh0, 16
  %vh2 = xor i64 %vh0, %vh1
  %vidx = and i64 %vh2, 511
  %vcm_p = getelementptr inbounds [512 x ptr], ptr @g_var_cache_mod, i64 0, i64 %vidx
  %vcm = load ptr, ptr %vcm_p, align 8
  %vcm_eq = icmp eq ptr %vcm, %mod
  br i1 %vcm_eq, label %vc_chk_s, label %init
vc_chk_s:
  %vcs_p = getelementptr inbounds [512 x i32], ptr @g_var_cache_sym, i64 0, i64 %vidx
  %vcs = load i32, ptr %vcs_p, align 4
  %vcs_eq = icmp eq i32 %vcs, %sym_id
  br i1 %vcs_eq, label %vc_hit, label %init
vc_hit:
  %vci_p = getelementptr inbounds [512 x i32], ptr @g_var_cache_idx, i64 0, i64 %vidx
  %vci = load i32, ptr %vci_p, align 4
  ret i32 %vci
init:
  %vidx_sv = phi i64 [ 0, %chk_vc ], [ %vidx, %vc_probe ], [ %vidx, %vc_chk_s ]
  %vuse_c  = phi i1 [ false, %chk_vc ], [ true, %vc_probe ], [ true, %vc_chk_s ]
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %p_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %nv = load i32, ptr %p_nv, align 4
  %vs = load ptr, ptr %p_vs, align 8
  br label %loop

loop:
  %i = phi i32 [ 0, %init ], [ %i_next, %next ]
  %done = icmp sge i32 %i, %nv
  br i1 %done, label %miss_v, label %chk

chk:
  %i64 = sext i32 %i to i64
  %slot = getelementptr inbounds i32, ptr %vs, i64 %i64
  %v = load i32, ptr %slot, align 4
  %eq = icmp eq i32 %v, %sym_id
  br i1 %eq, label %found, label %next

found:
  br label %ret_vstore

next:
  %i_next = add i32 %i, 1
  br label %loop

miss_v:
  br label %ret_vstore

ret_vstore:
  %vres = phi i32 [ %i, %found ], [ -1, %miss_v ]
  br i1 %vuse_c, label %do_vstore, label %do_vret

do_vstore:
  %vsm_p = getelementptr inbounds [512 x ptr], ptr @g_var_cache_mod, i64 0, i64 %vidx_sv
  %vss_p = getelementptr inbounds [512 x i32], ptr @g_var_cache_sym, i64 0, i64 %vidx_sv
  %vsi_p = getelementptr inbounds [512 x i32], ptr @g_var_cache_idx, i64 0, i64 %vidx_sv
  store ptr %mod, ptr %vsm_p, align 8
  store i32 %sym_id, ptr %vss_p, align 4
  store i32 %vres, ptr %vsi_p, align 4
  br label %do_vret

do_vret:
  ret i32 %vres

not_found:
  ret i32 -1
}

define i32 @module_find_const(ptr %mod, i32 %sym_id) #0 {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %not_found, label %init
init:
  %p_nc = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %p_cs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 5
  %nc = load i32, ptr %p_nc, align 4
  %cs = load ptr, ptr %p_cs, align 8
  br label %loop

loop:
  %i = phi i32 [ 0, %init ], [ %i_next, %next ]
  %done = icmp sge i32 %i, %nc
  br i1 %done, label %not_found, label %chk

chk:
  %i64 = sext i32 %i to i64
  %slot = getelementptr inbounds i32, ptr %cs, i64 %i64
  %c = load i32, ptr %slot, align 4
  %eq = icmp eq i32 %c, %sym_id
  br i1 %eq, label %found, label %next

found:
  ret i32 %i

next:
  %i_next = add i32 %i, 1
  br label %loop

not_found:
  ret i32 -1
}

; =============================================================================
; Extended .cfg Directive Side-Table (zero %Config ABI size change)
; field: 1=action_constraint, 2=view, 3=alias, 4=postcondition
; =============================================================================
define private void @cfg_ext_set(ptr %cfg, i32 %field, i32 %sym) #0 {
entry:
  %cnt = load i32, ptr @g_cfg_ext_cnt, align 4
  br label %find
find:
  %i = phi i32 [ 0, %entry ], [ %in, %find_next ]
  %done = icmp sge i32 %i, %cnt
  br i1 %done, label %alloc_slot, label %chk
chk:
  %i64 = sext i32 %i to i64
  %p_c = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %i64, i32 0
  %c = load ptr, ptr %p_c, align 8
  %eq = icmp eq ptr %c, %cfg
  br i1 %eq, label %store_f, label %find_next
find_next:
  %in = add i32 %i, 1
  br label %find
alloc_slot:
  %full = icmp sge i32 %cnt, 16
  br i1 %full, label %ret_v, label %init_slot
init_slot:
  %c64 = sext i32 %cnt to i64
  %p_nc = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %c64, i32 0
  store ptr %cfg, ptr %p_nc, align 8
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr @g_cfg_ext_cnt, align 4
  br label %store_f
store_f:
  %idx = phi i64 [ %i64, %chk ], [ %c64, %init_slot ]
  switch i32 %field, label %ret_v [
    i32 1, label %f1
    i32 2, label %f2
    i32 3, label %f3
    i32 4, label %f4
  ]
f1:
  %p1 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %idx, i32 1
  store i32 %sym, ptr %p1, align 4
  ret void
f2:
  %p2 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %idx, i32 2
  store i32 %sym, ptr %p2, align 4
  ret void
f3:
  %p3 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %idx, i32 3
  store i32 %sym, ptr %p3, align 4
  ret void
f4:
  %p4 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %idx, i32 4
  store i32 %sym, ptr %p4, align 4
  ret void
ret_v:
  ret void
}

define private i32 @cfg_ext_get(ptr %cfg, i32 %field) #0 {
entry:
  %cnt = load i32, ptr @g_cfg_ext_cnt, align 4
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %in, %next ]
  %done = icmp sge i32 %i, %cnt
  br i1 %done, label %ret0, label %chk
chk:
  %i64 = sext i32 %i to i64
  %p_c = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %i64, i32 0
  %c = load ptr, ptr %p_c, align 8
  %eq = icmp eq ptr %c, %cfg
  br i1 %eq, label %found, label %next
next:
  %in = add i32 %i, 1
  br label %loop
found:
  switch i32 %field, label %ret0 [
    i32 1, label %g1
    i32 2, label %g2
    i32 3, label %g3
    i32 4, label %g4
  ]
g1:
  %q1 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %i64, i32 1
  %v1 = load i32, ptr %q1, align 4
  ret i32 %v1
g2:
  %q2 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %i64, i32 2
  %v2 = load i32, ptr %q2, align 4
  ret i32 %v2
g3:
  %q3 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %i64, i32 3
  %v3 = load i32, ptr %q3, align 4
  ret i32 %v3
g4:
  %q4 = getelementptr inbounds [16 x %CfgExt], ptr @g_cfg_ext, i64 0, i64 %i64, i32 4
  %v4 = load i32, ptr %q4, align 4
  ret i32 %v4
ret0:
  ret i32 0
}

define i32 @cfg_get_action_constraint(ptr %cfg) #0 {
entry:
  %r = call i32 @cfg_ext_get(ptr %cfg, i32 1)
  ret i32 %r
}

define i32 @cfg_get_view(ptr %cfg) #0 {
entry:
  %r = call i32 @cfg_ext_get(ptr %cfg, i32 2)
  ret i32 %r
}

define i32 @cfg_get_alias(ptr %cfg) #0 {
entry:
  %r = call i32 @cfg_ext_get(ptr %cfg, i32 3)
  ret i32 %r
}

define i32 @cfg_get_postcondition(ptr %cfg) #0 {
entry:
  %r = call i32 @cfg_ext_get(ptr %cfg, i32 4)
  ret i32 %r
}

; =============================================================================
; AST_OP_DEF Source Span Side-Table (zero %AstNode ABI size change)
; =============================================================================
define private void @ast_record_span(ptr %ps, ptr %node, i32 %start_col) #0 {
entry:
  %n_null = icmp eq ptr %node, null
  br i1 %n_null, label %done, label %chk_cap
chk_cap:
  %cnt = load i32, ptr @g_ast_span_cnt, align 4
  %full = icmp sge i32 %cnt, 16384
  br i1 %full, label %done, label %compute_end
compute_end:
  %p_toks = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 1
  %p_num  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 2
  %p_pos  = getelementptr inbounds %ParseState, ptr %ps, i32 0, i32 3
  %toks = load ptr, ptr %p_toks, align 8
  %num  = load i64, ptr %p_num, align 8
  %pos  = load i64, ptr %p_pos, align 8
  %pm1  = sub i64 %pos, 1
  %neg  = icmp slt i64 %pm1, 0
  %idx0 = select i1 %neg, i64 0, i64 %pm1
  %last = sub i64 %num, 1
  %oob  = icmp sge i64 %idx0, %num
  %idx  = select i1 %oob, i64 %last, i64 %idx0
  %tok  = getelementptr inbounds %Token, ptr %toks, i64 %idx
  %p_tl = getelementptr inbounds %Token, ptr %tok, i32 0, i32 4
  %p_ln = getelementptr inbounds %Token, ptr %tok, i32 0, i32 5
  %p_cl = getelementptr inbounds %Token, ptr %tok, i32 0, i32 6
  %tlen = load i32, ptr %p_tl, align 4
  %eln  = load i32, ptr %p_ln, align 4
  %cl   = load i32, ptr %p_cl, align 4
  %has_len = icmp sgt i32 %tlen, 0
  %lm1  = sub i32 %tlen, 1
  %addc = select i1 %has_len, i32 %lm1, i32 0
  %ecl  = add i32 %cl, %addc

  %c64  = sext i32 %cnt to i64
  %s0   = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %c64, i32 0
  %s1   = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %c64, i32 1
  %s2   = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %c64, i32 2
  %s3   = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %c64, i32 3
  store ptr %node, ptr %s0, align 8
  store i32 %start_col, ptr %s1, align 4
  store i32 %eln, ptr %s2, align 4
  store i32 %ecl, ptr %s3, align 4
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr @g_ast_span_cnt, align 4
  br label %done
done:
  ret void
}

; Exported: @ast_get_span(ptr %node, ptr %out_col, ptr %out_end_line, ptr %out_end_col) -> i32
; Returns 1 if span found, 0 otherwise.
define i32 @ast_get_span(ptr %node, ptr %out_col, ptr %out_end_line, ptr %out_end_col) #0 {
entry:
  %n_null = icmp eq ptr %node, null
  br i1 %n_null, label %not_found, label %scan
scan:
  %cnt = load i32, ptr @g_ast_span_cnt, align 4
  br label %loop
loop:
  %i = phi i32 [ 0, %scan ], [ %in, %next ]
  %done = icmp sge i32 %i, %cnt
  br i1 %done, label %not_found, label %chk
chk:
  %i64 = sext i32 %i to i64
  %p_nd = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %i64, i32 0
  %nd = load ptr, ptr %p_nd, align 8
  %eq = icmp eq ptr %nd, %node
  br i1 %eq, label %found, label %next
next:
  %in = add i32 %i, 1
  br label %loop
found:
  %has_c = icmp ne ptr %out_col, null
  br i1 %has_c, label %st_c, label %chk_el
st_c:
  %p1 = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %i64, i32 1
  %v1 = load i32, ptr %p1, align 4
  store i32 %v1, ptr %out_col, align 4
  br label %chk_el
chk_el:
  %has_el = icmp ne ptr %out_end_line, null
  br i1 %has_el, label %st_el, label %chk_ec
st_el:
  %p2 = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %i64, i32 2
  %v2 = load i32, ptr %p2, align 4
  store i32 %v2, ptr %out_end_line, align 4
  br label %chk_ec
chk_ec:
  %has_ec = icmp ne ptr %out_end_col, null
  br i1 %has_ec, label %st_ec, label %ret1
st_ec:
  %p3 = getelementptr inbounds [16384 x %AstSpan], ptr @g_ast_spans, i64 0, i64 %i64, i32 3
  %v3 = load i32, ptr %p3, align 4
  store i32 %v3, ptr %out_end_col, align 4
  br label %ret1
ret1:
  ret i32 1
not_found:
  ret i32 0
}

; =============================================================================
; Standalone SANY Semantic Checker: @sany_check_module(ptr %mod) -> i32
; Checks duplicate vars/consts/ops and operator call arities.
; Returns 0 on success, 150 on semantic error.
; =============================================================================
define private void @sany_print_sym(i32 %fd, i32 %sym) #0 {
entry:
  %lp = alloca i64, align 8
  %s = call ptr @intern_get_str(i32 %sym, ptr %lp)
  %sn = icmp eq ptr %s, null
  br i1 %sn, label %done, label %pr
pr:
  %l = load i64, ptr %lp, align 8
  call void @io_write_str(i32 %fd, ptr %s, i64 %l)
  br label %done
done:
  ret void
}

; Check if %sym is a formal parameter of %cur_op (prevents false-positive arity errors on higher-order params)
define private i1 @sany_is_param(ptr %cur_op, i32 %sym) #0 {
entry:
  %is_null = icmp eq ptr %cur_op, null
  br i1 %is_null, label %ret_f, label %load
load:
  %pit = getelementptr inbounds %AstNode, ptr %cur_op, i32 0, i32 8
  %pcn = getelementptr inbounds %AstNode, ptr %cur_op, i32 0, i32 9
  %its = load ptr, ptr %pit, align 8
  %cnt = load i64, ptr %pcn, align 8
  %it_n = icmp eq ptr %its, null
  br i1 %it_n, label %ret_f, label %loop
loop:
  %i = phi i64 [ 0, %load ], [ %in, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_f, label %chk
chk:
  %sl = getelementptr inbounds i32, ptr %its, i64 %i
  %ps = load i32, ptr %sl, align 4
  %eq = icmp eq i32 %ps, %sym
  br i1 %eq, label %ret_t, label %next
next:
  %in = add i64 %i, 1
  br label %loop
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

define private i32 @sany_check_expr(ptr %mod, ptr %node, ptr %cur_op) #0 {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ok, label %chk
chk:
  %pk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  %is_call = icmp eq i32 %k, 40 ; AST_CALL
  br i1 %is_call, label %chk_call, label %chk_let_skip

chk_let_skip:
  ; Skip LET bodies where local operator defs may shadow top-level op names with different arities
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %ok, label %recurse_children

chk_call:
  %psym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %psym, align 4
  %is_par = call i1 @sany_is_param(ptr %cur_op, i32 %sym)
  br i1 %is_par, label %recurse_children, label %find_op
find_op:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %chk_op_fl, label %recurse_children
chk_op_fl:
  %p_ofl = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 3
  %ofl = load i32, ptr %p_ofl, align 4
  %is_asm = and i32 %ofl, 16
  %skip_asm = icmp ne i32 %is_asm, 0
  br i1 %skip_asm, label %recurse_children, label %cmp_arity
cmp_arity:
  %p_ecnt = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %p_acnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ecnt = load i64, ptr %p_ecnt, align 8
  %acnt = load i64, ptr %p_acnt, align 8
  %bad_a = icmp ne i64 %ecnt, %acnt
  br i1 %bad_a, label %arity_err, label %recurse_children
arity_err:
  call void @io_write_cstr(i32 2, ptr @.sany_arity)
  call void @sany_print_sym(i32 2, i32 %sym)
  call void @io_write_nl(i32 2)
  ret i32 1

recurse_children:
  switch i32 %k, label %ok [
    i32 5,  label %rc_c0        ; AST_PRIME
    i32 10, label %rc_c0        ; AST_UNARY
    i32 11, label %rc_c01       ; AST_BINARY
    i32 12, label %rc_items     ; AST_AND_LIST
    i32 13, label %rc_items     ; AST_OR_LIST
    i32 14, label %rc_c012      ; AST_IF
    i32 15, label %rc_c2_items  ; AST_CASE
    i32 16, label %rc_c01       ; AST_CASE_ARM
    i32 18, label %rc_c0        ; AST_UNCHANGED
    i32 20, label %rc_c0_items  ; AST_QUANT
    i32 21, label %rc_c01       ; AST_CHOOSE
    i32 22, label %rc_c0        ; AST_BOUND (items is i32[])
    i32 23, label %rc_items     ; AST_SET_ENUM
    i32 24, label %rc_c01       ; AST_SET_FILTER
    i32 25, label %rc_c0_items  ; AST_SET_MAP
    i32 26, label %rc_items     ; AST_TUPLE
    i32 30, label %rc_items     ; AST_RECORD
    i32 31, label %rc_items     ; AST_RECORD_SET
    i32 32, label %rc_c0        ; AST_FIELD
    i32 33, label %rc_c0        ; AST_FIELD_ACCESS
    i32 34, label %rc_c0_items  ; AST_FUNC_DEF
    i32 35, label %rc_c01       ; AST_FUNC_SET
    i32 36, label %rc_c0_items  ; AST_FUNC_APP
    i32 37, label %rc_c0_items  ; AST_EXCEPT
    i32 38, label %rc_c0_items  ; AST_EXCEPT_SPEC
    i32 40, label %rc_items     ; AST_CALL
    i32 41, label %rc_items     ; AST_MODULE_REF
    i32 42, label %rc_c0        ; AST_OP_DEF (items is i32[])
    i32 45, label %rc_c01       ; AST_STUTTER
    i32 46, label %rc_c01       ; AST_TEMPORAL
  ]

rc_c0:
  %p0a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %v0a = load ptr, ptr %p0a, align 8
  %r0a = call i32 @sany_check_expr(ptr %mod, ptr %v0a, ptr %cur_op)
  ret i32 %r0a

rc_c01:
  %p0b = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p1b = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %v0b = load ptr, ptr %p0b, align 8
  %v1b = load ptr, ptr %p1b, align 8
  %r0b = call i32 @sany_check_expr(ptr %mod, ptr %v0b, ptr %cur_op)
  %r1b = call i32 @sany_check_expr(ptr %mod, ptr %v1b, ptr %cur_op)
  %s01b = add i32 %r0b, %r1b
  ret i32 %s01b

rc_c012:
  %p0c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p1c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %p2c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %v0c = load ptr, ptr %p0c, align 8
  %v1c = load ptr, ptr %p1c, align 8
  %v2c = load ptr, ptr %p2c, align 8
  %r0c = call i32 @sany_check_expr(ptr %mod, ptr %v0c, ptr %cur_op)
  %r1c = call i32 @sany_check_expr(ptr %mod, ptr %v1c, ptr %cur_op)
  %r2c = call i32 @sany_check_expr(ptr %mod, ptr %v2c, ptr %cur_op)
  %s01c = add i32 %r0c, %r1c
  %s012c = add i32 %s01c, %r2c
  ret i32 %s012c

rc_c0_items:
  %p0d = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %v0d = load ptr, ptr %p0d, align 8
  %r0d = call i32 @sany_check_expr(ptr %mod, ptr %v0d, ptr %cur_op)
  br label %walk_items

rc_c2_items:
  %p2e = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %v2e = load ptr, ptr %p2e, align 8
  %r2e = call i32 @sany_check_expr(ptr %mod, ptr %v2e, ptr %cur_op)
  br label %walk_items

rc_items:
  br label %walk_items

walk_items:
  %sum0 = phi i32 [ %r0d, %rc_c0_items ], [ %r2e, %rc_c2_items ], [ 0, %rc_items ]
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %its = load ptr, ptr %pit, align 8
  %cnt = load i64, ptr %pcn, align 8
  %it_null = icmp eq ptr %its, null
  br i1 %it_null, label %ret_sum, label %it_loop
it_loop:
  %i = phi i64 [ 0, %walk_items ], [ %in, %it_step ]
  %acc = phi i32 [ %sum0, %walk_items ], [ %accn, %it_step ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_acc, label %it_step
it_step:
  %sl = getelementptr inbounds ptr, ptr %its, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ec = call i32 @sany_check_expr(ptr %mod, ptr %ch, ptr %cur_op)
  %accn = add i32 %acc, %ec
  %in = add i64 %i, 1
  br label %it_loop
ret_acc:
  ret i32 %acc
ret_sum:
  ret i32 %sum0
ok:
  ret i32 0
}

define private i32 @sany_check_levels(ptr %node, i1 %in_prime, i1 %forbid_prime) #0 {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ok, label %chk
chk:
  %pk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %pk, align 4
  switch i32 %k, label %ok [
    i32 5,  label %on_prime       ; AST_PRIME
    i32 10, label %on_unary       ; AST_UNARY
    i32 11, label %k_c01          ; AST_BINARY
    i32 12, label %k_items        ; AST_AND_LIST
    i32 13, label %k_items        ; AST_OR_LIST
    i32 14, label %k_c012         ; AST_IF
    i32 15, label %k_c2_items     ; AST_CASE
    i32 16, label %k_c01          ; AST_CASE_ARM
    i32 17, label %k_c0_items     ; AST_LET
    i32 18, label %on_unchanged   ; AST_UNCHANGED
    i32 20, label %k_c0_items     ; AST_QUANT
    i32 21, label %k_c01          ; AST_CHOOSE
    i32 22, label %k_c0           ; AST_BOUND (items is i32[], only child0 is domain!)
    i32 23, label %k_items        ; AST_SET_ENUM
    i32 24, label %k_c01          ; AST_SET_FILTER
    i32 25, label %k_c0_items     ; AST_SET_MAP
    i32 26, label %k_items        ; AST_TUPLE
    i32 30, label %k_items        ; AST_RECORD
    i32 31, label %k_items        ; AST_RECORD_SET
    i32 32, label %k_c0           ; AST_FIELD
    i32 33, label %k_c0           ; AST_FIELD_ACCESS
    i32 34, label %k_c0_items     ; AST_FUNC_DEF
    i32 35, label %k_c01          ; AST_FUNC_SET
    i32 36, label %k_c0_items     ; AST_FUNC_APP
    i32 37, label %k_c0_items     ; AST_EXCEPT
    i32 38, label %k_c0_items     ; AST_EXCEPT_SPEC
    i32 40, label %k_items        ; AST_CALL
    i32 41, label %k_items        ; AST_MODULE_REF
    i32 42, label %k_c0           ; AST_OP_DEF (items is i32[], only child0 is body!)
    i32 45, label %k_c01          ; AST_STUTTER
    i32 46, label %k_c01          ; AST_TEMPORAL
  ]

on_prime:
  br i1 %in_prime, label %err_dbl, label %chk_forb
err_dbl:
  call void @io_write_cstr(i32 2, ptr @.sany_dprim)
  ret i32 1
chk_forb:
  br i1 %forbid_prime, label %err_forb, label %rec_prime
err_forb:
  call void @io_write_cstr(i32 2, ptr @.sany_lprim)
  ret i32 1
rec_prime:
  %pp0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0v = load ptr, ptr %pp0, align 8
  %ep = call i32 @sany_check_levels(ptr %pc0v, i1 true, i1 %forbid_prime)
  ret i32 %ep

on_unchanged:
  br i1 %forbid_prime, label %err_forb, label %k_c0

on_unary:
  %puop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %puop, align 4
  %is_en = icmp eq i32 %uop, 6 ; UOP_ENABLED is state-level!
  br i1 %is_en, label %ok, label %k_c0

k_c0:
  %p0a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %v0a = load ptr, ptr %p0a, align 8
  %r0a = call i32 @sany_check_levels(ptr %v0a, i1 %in_prime, i1 %forbid_prime)
  ret i32 %r0a

k_c01:
  %p0b = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p1b = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %v0b = load ptr, ptr %p0b, align 8
  %v1b = load ptr, ptr %p1b, align 8
  %r0b = call i32 @sany_check_levels(ptr %v0b, i1 %in_prime, i1 %forbid_prime)
  %r1b = call i32 @sany_check_levels(ptr %v1b, i1 %in_prime, i1 %forbid_prime)
  %s01b = add i32 %r0b, %r1b
  ret i32 %s01b

k_c012:
  %p0c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p1c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %p2c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %v0c = load ptr, ptr %p0c, align 8
  %v1c = load ptr, ptr %p1c, align 8
  %v2c = load ptr, ptr %p2c, align 8
  %r0c = call i32 @sany_check_levels(ptr %v0c, i1 %in_prime, i1 %forbid_prime)
  %r1c = call i32 @sany_check_levels(ptr %v1c, i1 %in_prime, i1 %forbid_prime)
  %r2c = call i32 @sany_check_levels(ptr %v2c, i1 %in_prime, i1 %forbid_prime)
  %s01c = add i32 %r0c, %r1c
  %s012c = add i32 %s01c, %r2c
  ret i32 %s012c

k_c0_items:
  %p0d = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %v0d = load ptr, ptr %p0d, align 8
  %r0d = call i32 @sany_check_levels(ptr %v0d, i1 %in_prime, i1 %forbid_prime)
  br label %walk_it

k_c2_items:
  %p2e = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %v2e = load ptr, ptr %p2e, align 8
  %r2e = call i32 @sany_check_levels(ptr %v2e, i1 %in_prime, i1 %forbid_prime)
  br label %walk_it

k_items:
  br label %walk_it

walk_it:
  %base_e = phi i32 [ %r0d, %k_c0_items ], [ %r2e, %k_c2_items ], [ 0, %k_items ]
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %its = load ptr, ptr %pit, align 8
  %cnt = load i64, ptr %pcn, align 8
  %inull = icmp eq ptr %its, null
  br i1 %inull, label %ret_s0, label %iloop
iloop:
  %i = phi i64 [ 0, %walk_it ], [ %in, %istep ]
  %acc = phi i32 [ %base_e, %walk_it ], [ %accn, %istep ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_acc, label %istep
istep:
  %sl = getelementptr inbounds ptr, ptr %its, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ec = call i32 @sany_check_levels(ptr %ch, i1 %in_prime, i1 %forbid_prime)
  %accn = add i32 %acc, %ec
  %in = add i64 %i, 1
  br label %iloop
ret_acc:
  ret i32 %acc
ret_s0:
  ret i32 %base_e
ok:
  ret i32 0
}

; Validate recursive declarations during ordinary model checking as well as SANY.
define i32 @sany_check_recursive(ptr %mod) #0 {
entry:
  %mnull = icmp eq ptr %mod, null
  br i1 %mnull, label %ret_zero, label %load_ops
ret_zero:
  ret i32 0
load_ops:
  %ops_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %ops = load ptr, ptr %ops_p, align 8
  %count_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %count = load i64, ptr %count_p, align 8
  %onull = icmp eq ptr %ops, null
  br i1 %onull, label %ret_zero, label %loop
loop:
  %i = phi i64 [ 0, %load_ops ], [ %next_i, %next ]
  %errs = phi i32 [ 0, %load_ops ], [ %next_errs, %next ]
  %done = icmp uge i64 %i, %count
  br i1 %done, label %finish, label %check
check:
  %slot = getelementptr inbounds ptr, ptr %ops, i64 %i
  %op = load ptr, ptr %slot, align 8
  %op_null = icmp eq ptr %op, null
  br i1 %op_null, label %next, label %chk_flags
chk_flags:
  %fp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 3
  %flags = load i32, ptr %fp, align 4
  %recbit = and i32 %flags, 32
  %has = icmp ne i32 %recbit, 0
  br i1 %has, label %compare, label %next
compare:
  %dp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 4
  %decl = load i64, ptr %dp, align 8
  %ap = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %arity = load i64, ptr %ap, align 8
  %bad = icmp ne i64 %decl, %arity
  br i1 %bad, label %report, label %next
report:
  call void @io_write_cstr(i32 2, ptr @.sany_rec_arity1)
  %sp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 1
  %sym = load i32, ptr %sp, align 4
  call void @sany_print_sym(i32 2, i32 %sym)
  call void @io_write_cstr(i32 2, ptr @.sany_rec_arity2)
  br label %next
next:
  %next_errs = phi i32 [ %errs, %check ], [ %errs, %chk_flags ], [ %errs, %compare ], [ 1, %report ]
  %next_i = add i64 %i, 1
  br label %loop
finish:
  %failed = icmp ne i32 %errs, 0
  %result = select i1 %failed, i32 150, i32 0
  ret i32 %result
}

define i32 @sany_check_module(ptr %mod) #0 {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %fail, label %hdr
hdr:
  %p_msym = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %msym = load i32, ptr %p_msym, align 4
  call void @io_write_cstr(i32 1, ptr @.sany_proc)
  call void @sany_print_sym(i32 1, i32 %msym)
  call void @io_write_nl(i32 1)

  ; 1. Check duplicate VARIABLES
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %p_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %nv = load i32, ptr %p_nv, align 4
  %vs = load ptr, ptr %p_vs, align 8
  %vs_null = icmp eq ptr %vs, null
  %nv_eff = select i1 %vs_null, i32 0, i32 %nv
  br label %v_outer
v_outer:
  %vi = phi i32 [ 0, %hdr ], [ %vin, %v_onext ]
  %verr = phi i32 [ 0, %hdr ], [ %verr2, %v_onext ]
  %vdone = icmp sge i32 %vi, %nv_eff
  br i1 %vdone, label %chk_consts, label %v_inner_init
v_inner_init:
  %vi64 = sext i32 %vi to i64
  %vp = getelementptr inbounds i32, ptr %vs, i64 %vi64
  %v1 = load i32, ptr %vp, align 4
  %vj0 = add i32 %vi, 1
  br label %v_inner
v_inner:
  %vj = phi i32 [ %vj0, %v_inner_init ], [ %vjn, %v_inext ]
  %ve = phi i32 [ %verr, %v_inner_init ], [ %ven, %v_inext ]
  %vjdone = icmp sge i32 %vj, %nv
  br i1 %vjdone, label %v_onext, label %v_cmp
v_cmp:
  %vj64 = sext i32 %vj to i64
  %vp2 = getelementptr inbounds i32, ptr %vs, i64 %vj64
  %v2 = load i32, ptr %vp2, align 4
  %vdup = icmp eq i32 %v1, %v2
  br i1 %vdup, label %v_report, label %v_inext
v_report:
  call void @io_write_cstr(i32 2, ptr @.sany_dvar)
  call void @sany_print_sym(i32 2, i32 %v1)
  call void @io_write_nl(i32 2)
  %ve1 = add i32 %ve, 1
  br label %v_inext
v_inext:
  %ven = phi i32 [ %ve, %v_cmp ], [ %ve1, %v_report ]
  %vjn = add i32 %vj, 1
  br label %v_inner
v_onext:
  %verr2 = phi i32 [ %ve, %v_inner ]
  %vin = add i32 %vi, 1
  br label %v_outer

chk_consts:
  ; 2. Check duplicate CONSTANTS
  %p_nc = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %p_cs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 5
  %nc = load i32, ptr %p_nc, align 4
  %cs = load ptr, ptr %p_cs, align 8
  %cs_null = icmp eq ptr %cs, null
  %nc_eff = select i1 %cs_null, i32 0, i32 %nc
  br label %c_outer
c_outer:
  %ci = phi i32 [ 0, %chk_consts ], [ %cin, %c_onext ]
  %cerr = phi i32 [ %verr, %chk_consts ], [ %cerr2, %c_onext ]
  %cdone = icmp sge i32 %ci, %nc_eff
  br i1 %cdone, label %chk_ops, label %c_inner_init
c_inner_init:
  %ci64 = sext i32 %ci to i64
  %cp = getelementptr inbounds i32, ptr %cs, i64 %ci64
  %c1 = load i32, ptr %cp, align 4
  %cj0 = add i32 %ci, 1
  br label %c_inner
c_inner:
  %cj = phi i32 [ %cj0, %c_inner_init ], [ %cjn, %c_inext ]
  %ce = phi i32 [ %cerr, %c_inner_init ], [ %cen, %c_inext ]
  %cjdone = icmp sge i32 %cj, %nc
  br i1 %cjdone, label %c_onext, label %c_cmp
c_cmp:
  %cj64 = sext i32 %cj to i64
  %cp2 = getelementptr inbounds i32, ptr %cs, i64 %cj64
  %c2 = load i32, ptr %cp2, align 4
  %cdup = icmp eq i32 %c1, %c2
  br i1 %cdup, label %c_report, label %c_inext
c_report:
  call void @io_write_cstr(i32 2, ptr @.sany_dcst)
  call void @sany_print_sym(i32 2, i32 %c1)
  call void @io_write_nl(i32 2)
  %ce1 = add i32 %ce, 1
  br label %c_inext
c_inext:
  %cen = phi i32 [ %ce, %c_cmp ], [ %ce1, %c_report ]
  %cjn = add i32 %cj, 1
  br label %c_inner
c_onext:
  %cerr2 = phi i32 [ %ce, %c_inner ]
  %cin = add i32 %ci, 1
  br label %c_outer

chk_ops:
  ; 3. Check duplicate ops + arity in all op bodies
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_no  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops = load ptr, ptr %p_ops, align 8
  %no  = load i64, ptr %p_no, align 8
  %ops_null = icmp eq ptr %ops, null
  %no_eff = select i1 %ops_null, i64 0, i64 %no
  br label %o_outer
o_outer:
  %oi = phi i64 [ 0, %chk_ops ], [ %oin, %o_onext ]
  %oerr = phi i32 [ %cerr, %chk_ops ], [ %oerr2, %o_onext ]
  %odone = icmp sge i64 %oi, %no_eff
  br i1 %odone, label %finish, label %o_body
o_body:
  %os1 = getelementptr inbounds ptr, ptr %ops, i64 %oi
  %op1 = load ptr, ptr %os1, align 8
  %op1_null = icmp eq ptr %op1, null
  br i1 %op1_null, label %o_onext, label %o_body_ok
o_body_ok:
  %p_ob = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ae = call i32 @sany_check_expr(ptr %mod, ptr %ob, ptr %op1)
  %oerr_a0 = add i32 %oerr, %ae

  %p_fl1 = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 3
  %fl1 = load i32, ptr %p_fl1, align 4
  %is_as1 = and i32 %fl1, 16
  %skip1 = icmp ne i32 %is_as1, 0
  ; Also forbid primed variables in 0-arg Init operator
  %p_nm1 = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 1
  %nm1   = load i32, ptr %p_nm1, align 4
  %p_ar1 = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 9
  %ar1   = load i64, ptr %p_ar1, align 8
  %init_s = call i32 @intern_str(ptr @.str_Init, i64 4)
  %is_init_nm = icmp eq i32 %nm1, %init_s
  %is_init_0  = icmp eq i64 %ar1, 0
  %is_init_op = and i1 %is_init_nm, %is_init_0
  %forb_p1 = or i1 %skip1, %is_init_op
  %le = call i32 @sany_check_levels(ptr %ob, i1 false, i1 %forb_p1)
  %oerr_a = add i32 %oerr_a0, %le
  br i1 %skip1, label %o_onext, label %o_chk_rec_arity
o_chk_rec_arity:
  %is_rec = and i32 %fl1, 32
  %has_rec = icmp ne i32 %is_rec, 0
  br i1 %has_rec, label %o_cmp_rec_arity, label %o_dup_init
o_cmp_rec_arity:
  %p_decl_arity = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 4
  %decl_arity64 = load i64, ptr %p_decl_arity, align 8
  %p_def_arity = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 9
  %def_arity = load i64, ptr %p_def_arity, align 8
  %bad_rec_arity = icmp ne i64 %decl_arity64, %def_arity
  br i1 %bad_rec_arity, label %o_rec_arity_report, label %o_dup_init
o_rec_arity_report:
  call void @io_write_cstr(i32 2, ptr @.sany_rec_arity1)
  %p_rec_sym = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 1
  %rec_sym = load i32, ptr %p_rec_sym, align 4
  call void @sany_print_sym(i32 2, i32 %rec_sym)
  call void @io_write_cstr(i32 2, ptr @.sany_rec_arity2)
  %oerr_rec1 = add i32 %oerr_a, 1
  br label %o_dup_init
o_dup_init:
  %oerr_with_rec = phi i32 [ %oerr_a, %o_chk_rec_arity ], [ %oerr_a, %o_cmp_rec_arity ], [ %oerr_rec1, %o_rec_arity_report ]
  %p_os1 = getelementptr inbounds %AstNode, ptr %op1, i32 0, i32 1
  %sym1 = load i32, ptr %p_os1, align 4
  %oj0 = add i64 %oi, 1
  br label %o_inner
o_inner:
  %oj = phi i64 [ %oj0, %o_dup_init ], [ %ojn, %o_inext ]
  %oe = phi i32 [ %oerr_with_rec, %o_dup_init ], [ %oen, %o_inext ]
  %ojdone = icmp sge i64 %oj, %no
  br i1 %ojdone, label %o_onext, label %o_cmp
o_cmp:
  %os2 = getelementptr inbounds ptr, ptr %ops, i64 %oj
  %op2 = load ptr, ptr %os2, align 8
  %op2_null = icmp eq ptr %op2, null
  br i1 %op2_null, label %o_inext, label %o_cmp_fl
o_cmp_fl:
  %p_fl2 = getelementptr inbounds %AstNode, ptr %op2, i32 0, i32 3
  %fl2 = load i32, ptr %p_fl2, align 4
  %is_as2 = and i32 %fl2, 16
  %skip2 = icmp ne i32 %is_as2, 0
  br i1 %skip2, label %o_inext, label %o_cmp2
o_cmp2:
  %p_os2 = getelementptr inbounds %AstNode, ptr %op2, i32 0, i32 1
  %sym2 = load i32, ptr %p_os2, align 4
  %odup = icmp eq i32 %sym1, %sym2
  br i1 %odup, label %o_report, label %o_inext
o_report:
  call void @io_write_cstr(i32 2, ptr @.sany_dop)
  call void @sany_print_sym(i32 2, i32 %sym1)
  call void @io_write_nl(i32 2)
  %oe1 = add i32 %oe, 1
  br label %o_inext
o_inext:
  %oen = phi i32 [ %oe, %o_cmp ], [ %oe, %o_cmp_fl ], [ %oe, %o_cmp2 ], [ %oe1, %o_report ]
  %ojn = add i64 %oj, 1
  br label %o_inner
o_onext:
  %oerr2 = phi i32 [ %oerr, %o_body ], [ %oerr_a, %o_body_ok ], [ %oe, %o_inner ]
  %oin = add i64 %oi, 1
  br label %o_outer

finish:
  %has_err = icmp ne i32 %oerr, 0
  br i1 %has_err, label %fail, label %ok
ok:
  call void @io_write_cstr(i32 1, ptr @.sany_ok)
  ret i32 0
fail:
  ret i32 150
}

; Exported: @sany_check_invariants(ptr %mod, ptr %cfg) -> i32
; Rejects action-level (primed) expressions in INVARIANT and INIT definitions,
; and mismatched user-operator call arities in module ops (returns 150).
define i32 @sany_check_invariants(ptr %mod, ptr %cfg) #0 {
entry:
  %mnull = icmp eq ptr %mod, null
  %cnull = icmp eq ptr %cfg, null
  %any_n = or i1 %mnull, %cnull
  br i1 %any_n, label %ok, label %chk_init

chk_init:
  ; 1. Reject primed variables inside configured INIT operator (%Config field 0 = init_sym)
  %p_initsym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %initsym = load i32, ptr %p_initsym, align 4
  %has_init = icmp ne i32 %initsym, 0
  br i1 %has_init, label %find_init, label %chk_calls_init
find_init:
  %init_op = call ptr @module_find_op(ptr %mod, i32 %initsym)
  %ionull = icmp eq ptr %init_op, null
  br i1 %ionull, label %chk_calls_init, label %chk_init_body
chk_init_body:
  %p_ib = getelementptr inbounds %AstNode, ptr %init_op, i32 0, i32 5
  %ib = load ptr, ptr %p_ib, align 8
  %ie = call i32 @sany_check_levels(ptr %ib, i1 false, i1 true)
  br label %chk_calls_init

chk_calls_init:
  %errs0 = phi i32 [ 0, %chk_init ], [ 0, %find_init ], [ %ie, %chk_init_body ]
  ; 2. Check user-operator call arities across top-level ops of %mod
  %p_mops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_mno  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %mops = load ptr, ptr %p_mops, align 8
  %mno  = load i64, ptr %p_mno, align 8
  %mops_n = icmp eq ptr %mops, null
  %mno_eff = select i1 %mops_n, i64 0, i64 %mno
  br label %call_loop
call_loop:
  %ci = phi i64 [ 0, %chk_calls_init ], [ %cin, %call_next ]
  %cerrs = phi i32 [ %errs0, %chk_calls_init ], [ %cerrn, %call_next ]
  %cdone = icmp sge i64 %ci, %mno_eff
  br i1 %cdone, label %init, label %call_body
call_body:
  %csl = getelementptr inbounds ptr, ptr %mops, i64 %ci
  %cop = load ptr, ptr %csl, align 8
  %cop_n = icmp eq ptr %cop, null
  br i1 %cop_n, label %call_next, label %call_chk
call_chk:
  %p_cb = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cb = load ptr, ptr %p_cb, align 8
  %ce = call i32 @sany_check_expr(ptr %mod, ptr %cb, ptr %cop)
  %cerr1 = add i32 %cerrs, %ce
  br label %call_next
call_next:
  %cerrn = phi i32 [ %cerrs, %call_body ], [ %cerr1, %call_chk ]
  %cin = add i64 %ci, 1
  br label %call_loop

init:
  %p_is = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %p_ni = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %is = load ptr, ptr %p_is, align 8
  %ni = load i64, ptr %p_ni, align 8
  %is_null = icmp eq ptr %is, null
  %ni_eff = select i1 %is_null, i64 0, i64 %ni
  br label %loop
loop:
  %i = phi i64 [ 0, %init ], [ %in, %next ]
  %errs = phi i32 [ %cerrs, %init ], [ %errn, %next ]
  %done = icmp sge i64 %i, %ni_eff
  br i1 %done, label %finish, label %body
body:
  %sl = getelementptr inbounds i32, ptr %is, i64 %i
  %sym = load i32, ptr %sl, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %onull = icmp eq ptr %op, null
  br i1 %onull, label %next_zero, label %chk_op
chk_op:
  %p_b = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %b = load ptr, ptr %p_b, align 8
  %e = call i32 @sany_check_levels(ptr %b, i1 false, i1 true)
  %e2 = add i32 %errs, %e
  br label %next
next_zero:
  br label %next
next:
  %errn = phi i32 [ %e2, %chk_op ], [ %errs, %next_zero ]
  %in = add i64 %i, 1
  br label %loop
finish:
  %bad = icmp ne i32 %errs, 0
  br i1 %bad, label %fail, label %ok
ok:
  ret i32 0
fail:
  ret i32 150
}

attributes #0 = { "no-builtins" }
