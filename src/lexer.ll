; =============================================================================
; IronTLA Lexer (src/lexer.ll) - Pure no_std LLVM IR
; =============================================================================
; Exports:
;   ptr @lex_tla(ptr %arena, ptr %src, i64 %len, ptr %out_count)
;   ptr @lex_cfg(ptr %arena, ptr %src, i64 %len, ptr %out_count)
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

declare i32 @llvm.cttz.i32(i32, i1 immarg)

; Internal lexer state
; 0: src (ptr)
; 1: len (i64)
; 2: pos (i64)
; 3: line (i32)
; 4: col (i32)
; 5: bol (i32)       ; 1 if no token emitted on current line yet
; 6: mode (i32)      ; 0 = TLA+, 1 = CFG
; 7: prev_kind (i32) ; kind of last emitted token (for ]_var / >>_var disambiguation)
; 8: err (i32)       ; 1 if lex error occurred
; 9: arena (ptr)
; 10: tok_buf (%Buf) ; grows dynamically in bytes (40B per %Token)
; 11: mod_depth (i32); nesting depth of ---- MODULE ... ====
%LexState = type { ptr, i64, i64, i32, i32, i32, i32, i32, i32, ptr, %Buf, i32 }

; Runtime declarations
declare ptr  @arena_alloc(ptr, i64)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare i32  @intern_str(ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)

; String constants for keywords & backslash ops
@.kw_MODULE      = private unnamed_addr constant [6 x i8]  c"MODULE"
@.kw_EXTENDS     = private unnamed_addr constant [7 x i8]  c"EXTENDS"
@.kw_VARIABLE    = private unnamed_addr constant [8 x i8]  c"VARIABLE"
@.kw_VARIABLES   = private unnamed_addr constant [9 x i8]  c"VARIABLES"
@.kw_CONSTANT    = private unnamed_addr constant [8 x i8]  c"CONSTANT"
@.kw_CONSTANTS   = private unnamed_addr constant [9 x i8]  c"CONSTANTS"
@.kw_ASSUME      = private unnamed_addr constant [6 x i8]  c"ASSUME"
@.kw_ASSUMPTION  = private unnamed_addr constant [10 x i8] c"ASSUMPTION"
@.kw_AXIOM       = private unnamed_addr constant [5 x i8]  c"AXIOM"
@.kw_THEOREM     = private unnamed_addr constant [7 x i8]  c"THEOREM"
@.kw_LEMMA       = private unnamed_addr constant [5 x i8]  c"LEMMA"
@.kw_COROLLARY   = private unnamed_addr constant [9 x i8]  c"COROLLARY"
@.kw_PROPOSITION = private unnamed_addr constant [11 x i8] c"PROPOSITION"
@.kw_LOCAL       = private unnamed_addr constant [5 x i8]  c"LOCAL"
@.kw_INSTANCE    = private unnamed_addr constant [8 x i8]  c"INSTANCE"
@.kw_WITH        = private unnamed_addr constant [4 x i8]  c"WITH"
@.kw_LET         = private unnamed_addr constant [3 x i8]  c"LET"
@.kw_IN          = private unnamed_addr constant [2 x i8]  c"IN"
@.kw_IF          = private unnamed_addr constant [2 x i8]  c"IF"
@.kw_THEN        = private unnamed_addr constant [4 x i8]  c"THEN"
@.kw_ELSE        = private unnamed_addr constant [4 x i8]  c"ELSE"
@.kw_CASE        = private unnamed_addr constant [4 x i8]  c"CASE"
@.kw_OTHER       = private unnamed_addr constant [5 x i8]  c"OTHER"
@.kw_CHOOSE      = private unnamed_addr constant [6 x i8]  c"CHOOSE"
@.kw_EXCEPT      = private unnamed_addr constant [6 x i8]  c"EXCEPT"
@.kw_UNCHANGED   = private unnamed_addr constant [9 x i8]  c"UNCHANGED"
@.kw_ENABLED     = private unnamed_addr constant [7 x i8]  c"ENABLED"
@.kw_DOMAIN      = private unnamed_addr constant [6 x i8]  c"DOMAIN"
@.kw_SUBSET      = private unnamed_addr constant [6 x i8]  c"SUBSET"
@.kw_UNION       = private unnamed_addr constant [5 x i8]  c"UNION"
@.kw_TRUE        = private unnamed_addr constant [4 x i8]  c"TRUE"
@.kw_FALSE       = private unnamed_addr constant [5 x i8]  c"FALSE"
@.kw_BOOLEAN     = private unnamed_addr constant [7 x i8]  c"BOOLEAN"
@.kw_RECURSIVE   = private unnamed_addr constant [9 x i8]  c"RECURSIVE"

@.bs_in          = private unnamed_addr constant [2 x i8] c"in"
@.bs_notin       = private unnamed_addr constant [5 x i8] c"notin"
@.bs_subseteq    = private unnamed_addr constant [8 x i8] c"subseteq"
@.bs_cup         = private unnamed_addr constant [3 x i8] c"cup"
@.bs_union       = private unnamed_addr constant [5 x i8] c"union"
@.bs_cap         = private unnamed_addr constant [3 x i8] c"cap"
@.bs_intersect   = private unnamed_addr constant [9 x i8] c"intersect"
@.bs_div         = private unnamed_addr constant [3 x i8] c"div"
@.bs_o           = private unnamed_addr constant [1 x i8] c"o"
@.bs_circ        = private unnamed_addr constant [4 x i8] c"circ"
@.bs_A           = private unnamed_addr constant [1 x i8] c"A"
@.bs_AA          = private unnamed_addr constant [2 x i8] c"AA"
@.bs_E           = private unnamed_addr constant [1 x i8] c"E"
@.bs_EE          = private unnamed_addr constant [2 x i8] c"EE"
@.bs_X           = private unnamed_addr constant [1 x i8] c"X"
@.bs_times       = private unnamed_addr constant [5 x i8] c"times"
@.bs_lnot        = private unnamed_addr constant [4 x i8] c"lnot"
@.bs_neg         = private unnamed_addr constant [3 x i8] c"neg"
@.bs_land        = private unnamed_addr constant [4 x i8] c"land"
@.bs_lor         = private unnamed_addr constant [3 x i8] c"lor"
@.bs_leq         = private unnamed_addr constant [3 x i8] c"leq"
@.bs_geq         = private unnamed_addr constant [3 x i8] c"geq"
@.bs_equiv       = private unnamed_addr constant [5 x i8] c"equiv"
@.bs_prec        = private unnamed_addr constant [4 x i8] c"prec"
@.bs_succ        = private unnamed_addr constant [4 x i8] c"succ"
@.bs_oplus       = private unnamed_addr constant [5 x i8] c"oplus"
@.bs_sqcap       = private unnamed_addr constant [5 x i8] c"sqcap"
@.bs_sqcup       = private unnamed_addr constant [5 x i8] c"sqcup"
@.bs_otimes      = private unnamed_addr constant [6 x i8] c"otimes"
@.bs_ll          = private unnamed_addr constant [2 x i8] c"ll"
@.bs_gg          = private unnamed_addr constant [2 x i8] c"gg"
@.bs_wr          = private unnamed_addr constant [2 x i8] c"wr"
@.bs_sim         = private unnamed_addr constant [3 x i8] c"sim"
@.bs_neq         = private unnamed_addr constant [3 x i8] c"neq"
@.bs_cong        = private unnamed_addr constant [4 x i8] c"cong"
@.bs_star        = private unnamed_addr constant [4 x i8] c"star"
@.bs_odot        = private unnamed_addr constant [4 x i8] c"odot"
@.bs_cdot        = private unnamed_addr constant [4 x i8] c"cdot"
@.bs_uplus       = private unnamed_addr constant [5 x i8] c"uplus"
@.bs_doteq       = private unnamed_addr constant [5 x i8] c"doteq"
@.bs_simeq       = private unnamed_addr constant [5 x i8] c"simeq"
@.bs_asymp       = private unnamed_addr constant [5 x i8] c"asymp"
@.bs_ominus      = private unnamed_addr constant [6 x i8] c"ominus"
@.bs_oslash      = private unnamed_addr constant [6 x i8] c"oslash"
@.bs_subset      = private unnamed_addr constant [6 x i8] c"subset"
@.bs_supset      = private unnamed_addr constant [6 x i8] c"supset"
@.bs_approx      = private unnamed_addr constant [6 x i8] c"approx"
@.bs_propto      = private unnamed_addr constant [6 x i8] c"propto"
@.bs_preceq      = private unnamed_addr constant [6 x i8] c"preceq"
@.bs_succeq      = private unnamed_addr constant [6 x i8] c"succeq"
@.bs_bullet      = private unnamed_addr constant [6 x i8] c"bullet"
@.bs_bigcirc     = private unnamed_addr constant [7 x i8] c"bigcirc"
@.bs_supseteq    = private unnamed_addr constant [8 x i8] c"supseteq"
@.bs_sqsubset    = private unnamed_addr constant [8 x i8] c"sqsubset"
@.bs_sqsupset    = private unnamed_addr constant [8 x i8] c"sqsupset"
@.bs_setminus    = private unnamed_addr constant [8 x i8] c"setminus"
@.bs_sqsubseteq  = private unnamed_addr constant [10 x i8] c"sqsubseteq"
@.bs_sqsupseteq  = private unnamed_addr constant [10 x i8] c"sqsupseteq"

@.err_lex_prefix = private unnamed_addr constant [20 x i8] c"Lexer error at line\00"
@.err_lex_col    = private unnamed_addr constant [7 x i8]  c", col \00"
@.err_lex_colon  = private unnamed_addr constant [3 x i8]  c": \00"
@.err_unterm_str = private unnamed_addr constant [20 x i8] c"unterminated string\00"
@.err_unterm_cmt = private unnamed_addr constant [27 x i8] c"unterminated block comment\00"
@.err_bad_char   = private unnamed_addr constant [21 x i8] c"unexpected character\00"
@.err_bad_bs     = private unnamed_addr constant [27 x i8] c"unknown backslash operator\00"

; -----------------------------------------------------------------------------
; Character classification helpers
; -----------------------------------------------------------------------------
define private i1 @is_alpha(i8 %c) #0 {
entry:
  %lo1 = icmp uge i8 %c, 65   ; 'A'
  %hi1 = icmp ule i8 %c, 90   ; 'Z'
  %upper = and i1 %lo1, %hi1
  %lo2 = icmp uge i8 %c, 97   ; 'a'
  %hi2 = icmp ule i8 %c, 122  ; 'z'
  %lower = and i1 %lo2, %hi2
  %res = or i1 %upper, %lower
  ret i1 %res
}

define private i1 @is_digit(i8 %c) #0 {
entry:
  %lo = icmp uge i8 %c, 48    ; '0'
  %hi = icmp ule i8 %c, 57    ; '9'
  %res = and i1 %lo, %hi
  ret i1 %res
}

define private i1 @is_ident_char(i8 %c) #0 {
entry:
  %a = call i1 @is_alpha(i8 %c)
  %d = call i1 @is_digit(i8 %c)
  %u = icmp eq i8 %c, 95      ; '_'
  %ad = or i1 %a, %d
  %res = or i1 %ad, %u
  ret i1 %res
}

define private i1 @is_hex_digit(i8 %c) #0 {
entry:
  %d = call i1 @is_digit(i8 %c)
  %lo1 = icmp uge i8 %c, 65
  %hi1 = icmp ule i8 %c, 70
  %u = and i1 %lo1, %hi1
  %lo2 = icmp uge i8 %c, 97
  %hi2 = icmp ule i8 %c, 102
  %l = and i1 %lo2, %hi2
  %ul = or i1 %u, %l
  %res = or i1 %d, %ul
  ret i1 %res
}

define private i64 @hex_val(i8 %c) #0 {
entry:
  %is_d = icmp ule i8 %c, 57
  br i1 %is_d, label %dig, label %check_u
dig:
  %v1 = sub i8 %c, 48
  %r1 = zext i8 %v1 to i64
  ret i64 %r1
check_u:
  %is_u = icmp ule i8 %c, 70
  br i1 %is_u, label %up, label %lo
up:
  %v2 = sub i8 %c, 55
  %r2 = zext i8 %v2 to i64
  ret i64 %r2
lo:
  %v3 = sub i8 %c, 87
  %r3 = zext i8 %v3 to i64
  ret i64 %r3
}

; -----------------------------------------------------------------------------
; Emit a %Token into %LexState.tok_buf
; -----------------------------------------------------------------------------
define private void @lex_emit(ptr %ls, i32 %kind, i32 %sym_id, i64 %int_val, ptr %text_ptr, i32 %text_len, i32 %line, i32 %col) #0 {
entry:
  %tok = alloca %Token, align 8
  %p_bol = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 5
  %bol = load i32, ptr %p_bol, align 4
  store i32 0, ptr %p_bol, align 4

  %p_prev = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 7
  store i32 %kind, ptr %p_prev, align 4

  %is_mod_kw = icmp eq i32 %kind, 20
  br i1 %is_mod_kw, label %inc_md, label %after_md
inc_md:
  %p_md = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 11
  %md = load i32, ptr %p_md, align 4
  %md1 = add i32 %md, 1
  store i32 %md1, ptr %p_md, align 4
  br label %after_md
after_md:

  %f0 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 0
  store i32 %kind, ptr %f0, align 4
  %f1 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 1
  store i32 %sym_id, ptr %f1, align 4
  %f2 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 2
  store i64 %int_val, ptr %f2, align 8
  %f3 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 3
  store ptr %text_ptr, ptr %f3, align 8
  %f4 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 4
  store i32 %text_len, ptr %f4, align 4
  %f5 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 5
  store i32 %line, ptr %f5, align 4
  %f6 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 6
  store i32 %col, ptr %f6, align 4
  %f7 = getelementptr inbounds %Token, ptr %tok, i32 0, i32 7
  store i32 %bol, ptr %f7, align 4

  %p_buf = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 10
  %rc = call i32 @buf_push_bytes(ptr %p_buf, ptr %tok, i64 40)
  %oom = icmp ne i32 %rc, 0
  br i1 %oom, label %on_oom, label %ret_ok
on_oom:
  %p_err = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 8
  store i32 1, ptr %p_err, align 4
  br label %ret_ok
ret_ok:
  ret void
}

; Report lexer error
define private void @lex_error(ptr %ls, i32 %line, i32 %col, ptr %msg) #0 {
entry:
  %p_err = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 8
  store i32 1, ptr %p_err, align 4
  call void @io_write_cstr(i32 2, ptr @.err_lex_prefix)
  call void @io_write_cstr(i32 2, ptr @.err_lex_colon)
  %l64 = sext i32 %line to i64
  call void @io_write_i64(i32 2, i64 %l64)
  call void @io_write_cstr(i32 2, ptr @.err_lex_col)
  %c64 = sext i32 %col to i64
  call void @io_write_i64(i32 2, i64 %c64)
  call void @io_write_cstr(i32 2, ptr @.err_lex_colon)
  call void @io_write_cstr(i32 2, ptr %msg)
  call void @io_write_nl(i32 2)
  ret void
}

; Peek byte at pos + offset (returns 0 if out of bounds)
define private i8 @lex_peek(ptr %ls, i64 %off) #0 {
entry:
  %p_pos = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_len = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 1
  %pos = load i64, ptr %p_pos, align 8
  %len = load i64, ptr %p_len, align 8
  %idx = add i64 %pos, %off
  %oob = icmp sge i64 %idx, %len
  br i1 %oob, label %ret_zero, label %do_load
ret_zero:
  ret i8 0
do_load:
  %p_src = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %src = load ptr, ptr %p_src, align 8
  %ptr_c = getelementptr inbounds i8, ptr %src, i64 %idx
  %c = load i8, ptr %ptr_c, align 1
  ret i8 %c
}

; Advance by n non-newline bytes (increments pos and col by n)
define private void @lex_adv(ptr %ls, i64 %n) #0 {
entry:
  %p_pos = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_col = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %pos = load i64, ptr %p_pos, align 8
  %col = load i32, ptr %p_col, align 4
  %npos = add i64 %pos, %n
  %n32 = trunc i64 %n to i32
  %ncol = add i32 %col, %n32
  store i64 %npos, ptr %p_pos, align 8
  store i32 %ncol, ptr %p_col, align 4
  ret void
}

; -----------------------------------------------------------------------------
; Skip prose before "---- MODULE" in TLA+ mode
; Searches for 4+ '-' followed by spaces/tabs and "MODULE" + non-ident char.
; Leaves pos/line/col right at the start of "----".
; If not found, leaves pos at 0 (for small snippets).
; -----------------------------------------------------------------------------
define private i1 @lex_skip_to_module_header(ptr %ls) #0 {
entry:
  %p_src  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %p_len  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 1
  %p_pos0 = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_ln0  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_cl0  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %src   = load ptr, ptr %p_src, align 8
  %len   = load i64, ptr %p_len, align 8
  %pos0  = load i64, ptr %p_pos0, align 8
  %line0 = load i32, ptr %p_ln0, align 4
  %col0  = load i32, ptr %p_cl0, align 4
  br label %loop

loop:
  %i = phi i64 [ %pos0, %entry ], [ %i_next, %adv ]
  %line = phi i32 [ %line0, %entry ], [ %line_next, %adv ]
  %col = phi i32 [ %col0, %entry ], [ %col_next, %adv ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %not_found, label %check_dash

check_dash:
  %pc = getelementptr inbounds i8, ptr %src, i64 %i
  %c = load i8, ptr %pc, align 1
  %is_dash = icmp eq i8 %c, 45 ; '-'
  br i1 %is_dash, label %count_dashes, label %adv_char

count_dashes:
  br label %dash_loop
dash_loop:
  %j = phi i64 [ %i, %count_dashes ], [ %j_next, %dash_more ]
  %j_oob = icmp sge i64 %j, %len
  br i1 %j_oob, label %dash_done, label %dash_chk
dash_chk:
  %pj = getelementptr inbounds i8, ptr %src, i64 %j
  %cj = load i8, ptr %pj, align 1
  %jd = icmp eq i8 %cj, 45
  br i1 %jd, label %dash_more, label %dash_done
dash_more:
  %j_next = add i64 %j, 1
  br label %dash_loop
dash_done:
  %dcnt = sub i64 %j, %i
  %ge4 = icmp sge i64 %dcnt, 4
  br i1 %ge4, label %skip_ws, label %adv_char

skip_ws:
  br label %ws_loop
ws_loop:
  %k = phi i64 [ %j, %skip_ws ], [ %k_next, %ws_more ]
  %k_oob = icmp sge i64 %k, %len
  br i1 %k_oob, label %adv_char, label %ws_chk
ws_chk:
  %pk = getelementptr inbounds i8, ptr %src, i64 %k
  %ck = load i8, ptr %pk, align 1
  %is_sp = icmp eq i8 %ck, 32
  %is_tb = icmp eq i8 %ck, 9
  %is_ws = or i1 %is_sp, %is_tb
  br i1 %is_ws, label %ws_more, label %check_mod
ws_more:
  %k_next = add i64 %k, 1
  br label %ws_loop

check_mod:
  %rem = sub i64 %len, %k
  %has6 = icmp sge i64 %rem, 6
  br i1 %has6, label %cmp_mod, label %adv_char
cmp_mod:
  %pmod = getelementptr inbounds i8, ptr %src, i64 %k
  %is_mod = call i1 @rt_streq(ptr %pmod, i64 6, ptr @.kw_MODULE, i64 6)
  br i1 %is_mod, label %check_mod_end, label %adv_char
check_mod_end:
  %k6 = add i64 %k, 6
  %at_end = icmp sge i64 %k6, %len
  br i1 %at_end, label %found, label %chk_after
chk_after:
  %pa = getelementptr inbounds i8, ptr %src, i64 %k6
  %ca = load i8, ptr %pa, align 1
  %is_id = call i1 @is_ident_char(i8 %ca)
  br i1 %is_id, label %adv_char, label %found

found:
  %p_pos = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %p_bol = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 5
  store i64 %i, ptr %p_pos, align 8
  store i32 %line, ptr %p_line, align 4
  store i32 %col, ptr %p_col, align 4
  store i32 1, ptr %p_bol, align 4
  ret i1 true

adv_char:
  %is_nl = icmp eq i8 %c, 10
  br i1 %is_nl, label %on_nl, label %chk_cr
chk_cr:
  %is_cr = icmp eq i8 %c, 13
  br i1 %is_cr, label %on_cr, label %on_other
on_nl:
  %l1 = add i32 %line, 1
  %i_nl = add i64 %i, 1
  br label %adv
on_cr:
  %i_p1 = add i64 %i, 1
  %has_n = icmp slt i64 %i_p1, %len
  br i1 %has_n, label %cr_peek, label %cr_one
cr_peek:
  %p_n = getelementptr inbounds i8, ptr %src, i64 %i_p1
  %cn = load i8, ptr %p_n, align 1
  %is_lf = icmp eq i8 %cn, 10
  %cr_step = select i1 %is_lf, i64 2, i64 1
  br label %cr_done
cr_one:
  br label %cr_done
cr_done:
  %step_cr = phi i64 [ %cr_step, %cr_peek ], [ 1, %cr_one ]
  %l_cr = add i32 %line, 1
  %i_cr = add i64 %i, %step_cr
  br label %adv
on_other:
  %c1 = add i32 %col, 1
  %i_ot = add i64 %i, 1
  br label %adv
adv:
  %line_next = phi i32 [ %l1, %on_nl ], [ %l_cr, %cr_done ], [ %line, %on_other ]
  %col_next  = phi i32 [ 1, %on_nl ],   [ 1, %cr_done ],    [ %c1, %on_other ]
  %i_next    = phi i64 [ %i_nl, %on_nl ], [ %i_cr, %cr_done ], [ %i_ot, %on_other ]
  br label %loop

not_found:
  ret i1 false
}

; -----------------------------------------------------------------------------
; Match TLA+ keyword -> returns TOK_* or TOK_IDENT (10)
; -----------------------------------------------------------------------------
define private i32 @match_tla_keyword(ptr %p, i64 %n) #0 {
entry:
  switch i64 %n, label %not_kw [
    i64 2,  label %len2
    i64 3,  label %len3
    i64 4,  label %len4
    i64 5,  label %len5
    i64 6,  label %len6
    i64 7,  label %len7
    i64 8,  label %len8
    i64 9,  label %len9
    i64 10, label %len10
    i64 11, label %len11
  ]

len2:
  %k_IN = call i1 @rt_streq(ptr %p, i64 2, ptr @.kw_IN, i64 2)
  br i1 %k_IN, label %r_IN, label %c_IF
r_IN:
  ret i32 30
c_IF:
  %k_IF = call i1 @rt_streq(ptr %p, i64 2, ptr @.kw_IF, i64 2)
  br i1 %k_IF, label %r_IF, label %not_kw
r_IF:
  ret i32 31

len3:
  %k_LET = call i1 @rt_streq(ptr %p, i64 3, ptr @.kw_LET, i64 3)
  br i1 %k_LET, label %r_LET, label %not_kw
r_LET:
  ret i32 29

len4:
  %k_WITH = call i1 @rt_streq(ptr %p, i64 4, ptr @.kw_WITH, i64 4)
  br i1 %k_WITH, label %r_WITH, label %c_THEN
r_WITH:
  ret i32 28
c_THEN:
  %k_THEN = call i1 @rt_streq(ptr %p, i64 4, ptr @.kw_THEN, i64 4)
  br i1 %k_THEN, label %r_THEN, label %c_ELSE
r_THEN:
  ret i32 32
c_ELSE:
  %k_ELSE = call i1 @rt_streq(ptr %p, i64 4, ptr @.kw_ELSE, i64 4)
  br i1 %k_ELSE, label %r_ELSE, label %c_CASE
r_ELSE:
  ret i32 33
c_CASE:
  %k_CASE = call i1 @rt_streq(ptr %p, i64 4, ptr @.kw_CASE, i64 4)
  br i1 %k_CASE, label %r_CASE, label %c_TRUE
r_CASE:
  ret i32 34
c_TRUE:
  %k_TRUE = call i1 @rt_streq(ptr %p, i64 4, ptr @.kw_TRUE, i64 4)
  br i1 %k_TRUE, label %r_TRUE, label %not_kw
r_TRUE:
  ret i32 43

len5:
  %k_LOCAL = call i1 @rt_streq(ptr %p, i64 5, ptr @.kw_LOCAL, i64 5)
  br i1 %k_LOCAL, label %r_LOCAL, label %c_OTHER
r_LOCAL:
  ret i32 26
c_OTHER:
  %k_OTHER = call i1 @rt_streq(ptr %p, i64 5, ptr @.kw_OTHER, i64 5)
  br i1 %k_OTHER, label %r_OTHER, label %c_UNION
r_OTHER:
  ret i32 35
c_UNION:
  %k_UNION = call i1 @rt_streq(ptr %p, i64 5, ptr @.kw_UNION, i64 5)
  br i1 %k_UNION, label %r_UNION, label %c_FALSE
r_UNION:
  ret i32 42
c_FALSE:
  %k_FALSE = call i1 @rt_streq(ptr %p, i64 5, ptr @.kw_FALSE, i64 5)
  br i1 %k_FALSE, label %r_FALSE, label %c_AXIOM
r_FALSE:
  ret i32 44
c_AXIOM:
  %k_AXIOM = call i1 @rt_streq(ptr %p, i64 5, ptr @.kw_AXIOM, i64 5)
  br i1 %k_AXIOM, label %r_AXIOM, label %c_LEMMA
r_AXIOM:
  ret i32 24
c_LEMMA:
  %k_LEMMA = call i1 @rt_streq(ptr %p, i64 5, ptr @.kw_LEMMA, i64 5)
  br i1 %k_LEMMA, label %r_LEMMA, label %not_kw
r_LEMMA:
  ret i32 25

len6:
  %k_MODULE = call i1 @rt_streq(ptr %p, i64 6, ptr @.kw_MODULE, i64 6)
  br i1 %k_MODULE, label %r_MODULE, label %c_ASSUME
r_MODULE:
  ret i32 20
c_ASSUME:
  %k_ASSUME = call i1 @rt_streq(ptr %p, i64 6, ptr @.kw_ASSUME, i64 6)
  br i1 %k_ASSUME, label %r_ASSUME, label %c_CHOOSE
r_ASSUME:
  ret i32 24
c_CHOOSE:
  %k_CHOOSE = call i1 @rt_streq(ptr %p, i64 6, ptr @.kw_CHOOSE, i64 6)
  br i1 %k_CHOOSE, label %r_CHOOSE, label %c_EXCEPT
r_CHOOSE:
  ret i32 36
c_EXCEPT:
  %k_EXCEPT = call i1 @rt_streq(ptr %p, i64 6, ptr @.kw_EXCEPT, i64 6)
  br i1 %k_EXCEPT, label %r_EXCEPT, label %c_DOMAIN
r_EXCEPT:
  ret i32 37
c_DOMAIN:
  %k_DOMAIN = call i1 @rt_streq(ptr %p, i64 6, ptr @.kw_DOMAIN, i64 6)
  br i1 %k_DOMAIN, label %r_DOMAIN, label %c_SUBSET
r_DOMAIN:
  ret i32 40
c_SUBSET:
  %k_SUBSET = call i1 @rt_streq(ptr %p, i64 6, ptr @.kw_SUBSET, i64 6)
  br i1 %k_SUBSET, label %r_SUBSET, label %not_kw
r_SUBSET:
  ret i32 41

len7:
  %k_EXTENDS = call i1 @rt_streq(ptr %p, i64 7, ptr @.kw_EXTENDS, i64 7)
  br i1 %k_EXTENDS, label %r_EXTENDS, label %c_THEOREM
r_EXTENDS:
  ret i32 21
c_THEOREM:
  %k_THEOREM = call i1 @rt_streq(ptr %p, i64 7, ptr @.kw_THEOREM, i64 7)
  br i1 %k_THEOREM, label %r_THEOREM, label %c_ENABLED
r_THEOREM:
  ret i32 25
c_ENABLED:
  %k_ENABLED = call i1 @rt_streq(ptr %p, i64 7, ptr @.kw_ENABLED, i64 7)
  br i1 %k_ENABLED, label %r_ENABLED, label %c_BOOLEAN
r_ENABLED:
  ret i32 39
c_BOOLEAN:
  %k_BOOLEAN = call i1 @rt_streq(ptr %p, i64 7, ptr @.kw_BOOLEAN, i64 7)
  br i1 %k_BOOLEAN, label %r_BOOLEAN, label %not_kw
r_BOOLEAN:
  ret i32 45

len8:
  %k_VARIABLE = call i1 @rt_streq(ptr %p, i64 8, ptr @.kw_VARIABLE, i64 8)
  br i1 %k_VARIABLE, label %r_VARIABLE, label %c_CONSTANT
r_VARIABLE:
  ret i32 22
c_CONSTANT:
  %k_CONSTANT = call i1 @rt_streq(ptr %p, i64 8, ptr @.kw_CONSTANT, i64 8)
  br i1 %k_CONSTANT, label %r_CONSTANT, label %c_INSTANCE
r_CONSTANT:
  ret i32 23
c_INSTANCE:
  %k_INSTANCE = call i1 @rt_streq(ptr %p, i64 8, ptr @.kw_INSTANCE, i64 8)
  br i1 %k_INSTANCE, label %r_INSTANCE, label %not_kw
r_INSTANCE:
  ret i32 27

len9:
  %k_VARIABLES = call i1 @rt_streq(ptr %p, i64 9, ptr @.kw_VARIABLES, i64 9)
  br i1 %k_VARIABLES, label %r_VARIABLES, label %c_CONSTANTS
r_VARIABLES:
  ret i32 22
c_CONSTANTS:
  %k_CONSTANTS = call i1 @rt_streq(ptr %p, i64 9, ptr @.kw_CONSTANTS, i64 9)
  br i1 %k_CONSTANTS, label %r_CONSTANTS, label %c_UNCHANGED
r_CONSTANTS:
  ret i32 23
c_UNCHANGED:
  %k_UNCHANGED = call i1 @rt_streq(ptr %p, i64 9, ptr @.kw_UNCHANGED, i64 9)
  br i1 %k_UNCHANGED, label %r_UNCHANGED, label %c_RECURSIVE
r_UNCHANGED:
  ret i32 38
c_RECURSIVE:
  %k_RECURSIVE = call i1 @rt_streq(ptr %p, i64 9, ptr @.kw_RECURSIVE, i64 9)
  br i1 %k_RECURSIVE, label %r_RECURSIVE, label %c_COROLLARY
r_RECURSIVE:
  ret i32 46
c_COROLLARY:
  %k_COROLLARY = call i1 @rt_streq(ptr %p, i64 9, ptr @.kw_COROLLARY, i64 9)
  br i1 %k_COROLLARY, label %r_COROLLARY, label %not_kw
r_COROLLARY:
  ret i32 25

len10:
  %k_ASSUMPTION = call i1 @rt_streq(ptr %p, i64 10, ptr @.kw_ASSUMPTION, i64 10)
  br i1 %k_ASSUMPTION, label %r_ASSUMPTION, label %not_kw
r_ASSUMPTION:
  ret i32 24

len11:
  %k_PROPOSITION = call i1 @rt_streq(ptr %p, i64 11, ptr @.kw_PROPOSITION, i64 11)
  br i1 %k_PROPOSITION, label %r_PROPOSITION, label %not_kw
r_PROPOSITION:
  ret i32 25

not_kw:
  ret i32 10 ; TOK_IDENT
}

; -----------------------------------------------------------------------------
; Match backslash operator name (text after '\') -> returns TOK_* or 0 if unknown
; -----------------------------------------------------------------------------
define private i32 @match_bs_op(ptr %p, i64 %n) #0 {
entry:
  switch i64 %n, label %unknown [
    i64 1, label %len1
    i64 2, label %len2
    i64 3, label %len3
    i64 4, label %len4
    i64 5, label %len5
    i64 6, label %len6
    i64 7, label %len7
    i64 8, label %len8
    i64 9, label %len9
    i64 10, label %len10
  ]

len1:
  %c0 = load i8, ptr %p, align 1
  switch i8 %c0, label %unknown [
    i8 65,  label %r_FORALL  ; 'A'
    i8 69,  label %r_EXISTS  ; 'E'
    i8 88,  label %r_CROSS   ; 'X'
    i8 111, label %r_CONCAT  ; 'o'
  ]
r_FORALL:
  ret i32 110
r_EXISTS:
  ret i32 111
r_CROSS:
  ret i32 105
r_CONCAT:
  ret i32 106

len2:
  %b_in = call i1 @rt_streq(ptr %p, i64 2, ptr @.bs_in, i64 2)
  br i1 %b_in, label %r_IN_OP, label %c_AA
r_IN_OP:
  ret i32 99
c_AA:
  %b_AA = call i1 @rt_streq(ptr %p, i64 2, ptr @.bs_AA, i64 2)
  br i1 %b_AA, label %r_FORALL, label %c_EE
c_EE:
  %b_EE = call i1 @rt_streq(ptr %p, i64 2, ptr @.bs_EE, i64 2)
  br i1 %b_EE, label %r_EXISTS, label %c_ll
c_ll:
  %b_ll = call i1 @rt_streq(ptr %p, i64 2, ptr @.bs_ll, i64 2)
  br i1 %b_ll, label %r_UINFIX, label %c_gg
c_gg:
  %b_gg = call i1 @rt_streq(ptr %p, i64 2, ptr @.bs_gg, i64 2)
  br i1 %b_gg, label %r_UINFIX, label %c_wr
c_wr:
  %b_wr = call i1 @rt_streq(ptr %p, i64 2, ptr @.bs_wr, i64 2)
  br i1 %b_wr, label %r_UINFIX, label %unknown

len3:
  %b_cup = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_cup, i64 3)
  br i1 %b_cup, label %r_CUP, label %c_cap
r_CUP:
  ret i32 102
c_cap:
  %b_cap = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_cap, i64 3)
  br i1 %b_cap, label %r_CAP, label %c_div
r_CAP:
  ret i32 103
c_div:
  %b_div = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_div, i64 3)
  br i1 %b_div, label %r_DIV, label %c_neg
r_DIV:
  ret i32 95
c_neg:
  %b_neg = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_neg, i64 3)
  br i1 %b_neg, label %r_NOT, label %c_lor
r_NOT:
  ret i32 83
c_lor:
  %b_lor = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_lor, i64 3)
  br i1 %b_lor, label %r_OR, label %c_leq
r_OR:
  ret i32 82
c_leq:
  %b_leq = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_leq, i64 3)
  br i1 %b_leq, label %r_LE, label %c_geq
r_LE:
  ret i32 89
c_geq:
  %b_geq = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_geq, i64 3)
  br i1 %b_geq, label %r_GE, label %c_sim
c_sim:
  %b_sim = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_sim, i64 3)
  br i1 %b_sim, label %r_UINFIX, label %c_neq
c_neq:
  %b_neq = call i1 @rt_streq(ptr %p, i64 3, ptr @.bs_neq, i64 3)
  br i1 %b_neq, label %r_NEQ, label %unknown
r_NEQ:
  ret i32 87
r_GE:
  ret i32 91

len4:
  %b_circ = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_circ, i64 4)
  br i1 %b_circ, label %r_CONCAT, label %c_lnot
c_lnot:
  %b_lnot = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_lnot, i64 4)
  br i1 %b_lnot, label %r_NOT, label %c_land
c_land:
  %b_land = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_land, i64 4)
  br i1 %b_land, label %r_AND, label %c_prec
c_prec:
  %b_prec = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_prec, i64 4)
  br i1 %b_prec, label %r_UINFIX, label %c_succ
c_succ:
  %b_succ = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_succ, i64 4)
  br i1 %b_succ, label %r_UINFIX, label %c_cong
c_cong:
  %b_cong = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_cong, i64 4)
  br i1 %b_cong, label %r_UINFIX, label %c_star
c_star:
  %b_star = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_star, i64 4)
  br i1 %b_star, label %r_UINFIX, label %c_odot
c_odot:
  %b_odot = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_odot, i64 4)
  br i1 %b_odot, label %r_UINFIX, label %c_cdot
c_cdot:
  %b_cdot = call i1 @rt_streq(ptr %p, i64 4, ptr @.bs_cdot, i64 4)
  br i1 %b_cdot, label %r_UINFIX, label %unknown
r_AND:
  ret i32 81
r_UINFIX:
  ret i32 120

len5:
  %b_notin = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_notin, i64 5)
  br i1 %b_notin, label %r_NOTIN, label %c_union
r_NOTIN:
  ret i32 100
c_union:
  %b_union = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_union, i64 5)
  br i1 %b_union, label %r_CUP, label %c_times
c_times:
  %b_times = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_times, i64 5)
  br i1 %b_times, label %r_CROSS, label %c_equiv
c_equiv:
  %b_equiv = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_equiv, i64 5)
  br i1 %b_equiv, label %r_IFF, label %c_oplus
c_oplus:
  %b_oplus = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_oplus, i64 5)
  br i1 %b_oplus, label %r_UINFIX, label %c_sqcap
c_sqcap:
  %b_sqcap = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_sqcap, i64 5)
  br i1 %b_sqcap, label %r_UINFIX, label %c_sqcup
c_sqcup:
  %b_sqcup = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_sqcup, i64 5)
  br i1 %b_sqcup, label %r_UINFIX, label %c_uplus
c_uplus:
  %b_uplus = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_uplus, i64 5)
  br i1 %b_uplus, label %r_UINFIX, label %c_doteq
c_doteq:
  %b_doteq = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_doteq, i64 5)
  br i1 %b_doteq, label %r_UINFIX, label %c_simeq
c_simeq:
  %b_simeq = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_simeq, i64 5)
  br i1 %b_simeq, label %r_UINFIX, label %c_asymp
c_asymp:
  %b_asymp = call i1 @rt_streq(ptr %p, i64 5, ptr @.bs_asymp, i64 5)
  br i1 %b_asymp, label %r_UINFIX, label %unknown
r_IFF:
  ret i32 85

len6:
  %b_otimes = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_otimes, i64 6)
  br i1 %b_otimes, label %r_UINFIX, label %c_ominus
c_ominus:
  %b_ominus = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_ominus, i64 6)
  br i1 %b_ominus, label %r_UINFIX, label %c_oslash
c_oslash:
  %b_oslash = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_oslash, i64 6)
  br i1 %b_oslash, label %r_UINFIX, label %c_subset
c_subset:
  %b_subset = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_subset, i64 6)
  br i1 %b_subset, label %r_UINFIX, label %c_supset
c_supset:
  %b_supset = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_supset, i64 6)
  br i1 %b_supset, label %r_UINFIX, label %c_approx
c_approx:
  %b_approx = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_approx, i64 6)
  br i1 %b_approx, label %r_UINFIX, label %c_propto
c_propto:
  %b_propto = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_propto, i64 6)
  br i1 %b_propto, label %r_UINFIX, label %c_preceq
c_preceq:
  %b_preceq = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_preceq, i64 6)
  br i1 %b_preceq, label %r_UINFIX, label %c_succeq
c_succeq:
  %b_succeq = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_succeq, i64 6)
  br i1 %b_succeq, label %r_UINFIX, label %c_bullet
c_bullet:
  %b_bullet = call i1 @rt_streq(ptr %p, i64 6, ptr @.bs_bullet, i64 6)
  br i1 %b_bullet, label %r_UINFIX, label %unknown

len7:
  %b_bigcirc = call i1 @rt_streq(ptr %p, i64 7, ptr @.bs_bigcirc, i64 7)
  br i1 %b_bigcirc, label %r_UINFIX, label %unknown

len8:
  %b_subseteq = call i1 @rt_streq(ptr %p, i64 8, ptr @.bs_subseteq, i64 8)
  br i1 %b_subseteq, label %r_SUBSETEQ, label %c_supseteq
c_supseteq:
  %b_supseteq = call i1 @rt_streq(ptr %p, i64 8, ptr @.bs_supseteq, i64 8)
  br i1 %b_supseteq, label %r_UINFIX, label %c_sqsubset
c_sqsubset:
  %b_sqsubset = call i1 @rt_streq(ptr %p, i64 8, ptr @.bs_sqsubset, i64 8)
  br i1 %b_sqsubset, label %r_UINFIX, label %c_sqsupset
c_sqsupset:
  %b_sqsupset = call i1 @rt_streq(ptr %p, i64 8, ptr @.bs_sqsupset, i64 8)
  br i1 %b_sqsupset, label %r_UINFIX, label %c_setminus
c_setminus:
  %b_setminus = call i1 @rt_streq(ptr %p, i64 8, ptr @.bs_setminus, i64 8)
  br i1 %b_setminus, label %r_SETMINUS, label %unknown
r_SETMINUS:
  ret i32 104
r_SUBSETEQ:
  ret i32 101

len9:
  %b_intersect = call i1 @rt_streq(ptr %p, i64 9, ptr @.bs_intersect, i64 9)
  br i1 %b_intersect, label %r_CAP, label %unknown

len10:
  %b_sqsubseteq = call i1 @rt_streq(ptr %p, i64 10, ptr @.bs_sqsubseteq, i64 10)
  br i1 %b_sqsubseteq, label %r_UINFIX, label %c_sqsupseteq
c_sqsupseteq:
  %b_sqsupseteq = call i1 @rt_streq(ptr %p, i64 10, ptr @.bs_sqsupseteq, i64 10)
  br i1 %b_sqsupseteq, label %r_UINFIX, label %unknown

unknown:
  ; Not a recognized TLA+ Table-7 backslash operator: return 0 so lex_backslash emits '\' (TOK_SETMINUS=104)
  ; and lets the following identifier (e.g. a\b, b\a, Server\Joining) lex normally.
  ret i32 0
}

; -----------------------------------------------------------------------------
; Skip whitespace and comments (line comments \* and nested block comments (* *))
; -----------------------------------------------------------------------------
define private void @lex_skip_ws_and_comments(ptr %ls) #0 {
entry:
  %p_pos  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_len  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 1
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %p_bol  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 5
  br label %loop

loop:
  %pos = load i64, ptr %p_pos, align 8
  %len = load i64, ptr %p_len, align 8
  %eof = icmp sge i64 %pos, %len
  br i1 %eof, label %done, label %check

check:
  %c = call i8 @lex_peek(ptr %ls, i64 0)
  %is_sp = icmp eq i8 %c, 32
  br i1 %is_sp, label %sp, label %chk_tab

sp:
  %sp_e32 = add i64 %pos, 32
  %sp_has32 = icmp sle i64 %sp_e32, %len
  br i1 %sp_has32, label %sp_v32, label %sp_one

sp_v32:
  %p_src_ls = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %src_ls = load ptr, ptr %p_src_ls, align 8
  %sp_vp = getelementptr inbounds i8, ptr %src_ls, i64 %pos
  %sp_vec = load <32 x i8>, ptr %sp_vp, align 1
  %sp_eq = icmp eq <32 x i8> %sp_vec, <i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32, i8 32>
  %sp_m = bitcast <32 x i1> %sp_eq to i32
  %sp_ne = xor i32 %sp_m, -1
  %sp_all = icmp eq i32 %sp_ne, 0
  br i1 %sp_all, label %sp_adv32, label %sp_advtz

sp_adv32:
  call void @lex_adv(ptr %ls, i64 32)
  br label %loop

sp_advtz:
  %sp_tz = call i32 @llvm.cttz.i32(i32 %sp_ne, i1 true)
  %sp_tz64 = zext i32 %sp_tz to i64
  call void @lex_adv(ptr %ls, i64 %sp_tz64)
  br label %loop

sp_one:
  call void @lex_adv(ptr %ls, i64 1)
  br label %loop

chk_tab:
  %is_tab = icmp eq i8 %c, 9
  br i1 %is_tab, label %tab, label %chk_nl

tab:
  %tpos = add i64 %pos, 1
  store i64 %tpos, ptr %p_pos, align 8
  %col = load i32, ptr %p_col, align 4
  %cm1 = sub i32 %col, 1
  %aligned = and i32 %cm1, -8
  %ncol = add i32 %aligned, 9
  store i32 %ncol, ptr %p_col, align 4
  br label %loop

chk_nl:
  %is_nl = icmp eq i8 %c, 10
  br i1 %is_nl, label %nl, label %chk_cr

nl:
  %npos = add i64 %pos, 1
  store i64 %npos, ptr %p_pos, align 8
  %line = load i32, ptr %p_line, align 4
  %nline = add i32 %line, 1
  store i32 %nline, ptr %p_line, align 4
  store i32 1, ptr %p_col, align 4
  store i32 1, ptr %p_bol, align 4
  br label %loop

chk_cr:
  %is_cr = icmp eq i8 %c, 13
  br i1 %is_cr, label %cr, label %chk_ff

cr:
  %c2 = call i8 @lex_peek(ptr %ls, i64 1)
  %is_crlf = icmp eq i8 %c2, 10
  %step = select i1 %is_crlf, i64 2, i64 1
  %cpos = add i64 %pos, %step
  store i64 %cpos, ptr %p_pos, align 8
  %line2 = load i32, ptr %p_line, align 4
  %nline2 = add i32 %line2, 1
  store i32 %nline2, ptr %p_line, align 4
  store i32 1, ptr %p_col, align 4
  store i32 1, ptr %p_bol, align 4
  br label %loop

chk_ff:
  %is_ff = icmp eq i8 %c, 12 ; form feed
  br i1 %is_ff, label %sp, label %chk_line_cmt

chk_line_cmt:
  %is_bs = icmp eq i8 %c, 92 ; '\'
  br i1 %is_bs, label %chk_bs_star, label %chk_blk_cmt

chk_bs_star:
  %cn = call i8 @lex_peek(ptr %ls, i64 1)
  %is_star = icmp eq i8 %cn, 42 ; '*'
  br i1 %is_star, label %line_cmt, label %done

line_cmt:
  call void @lex_adv(ptr %ls, i64 2)
  br label %lcmt_loop
lcmt_loop:
  %lp = load i64, ptr %p_pos, align 8
  %leof = icmp sge i64 %lp, %len
  br i1 %leof, label %done, label %lcmt_chk
lcmt_chk:
  %lc = call i8 @lex_peek(ptr %ls, i64 0)
  %l_nl = icmp eq i8 %lc, 10
  %l_cr = icmp eq i8 %lc, 13
  %l_end = or i1 %l_nl, %l_cr
  br i1 %l_end, label %loop, label %lcmt_adv
lcmt_adv:
  call void @lex_adv(ptr %ls, i64 1)
  br label %lcmt_loop

chk_blk_cmt:
  %is_lp = icmp eq i8 %c, 40 ; '('
  br i1 %is_lp, label %chk_lp_star, label %done
chk_lp_star:
  %cn2 = call i8 @lex_peek(ptr %ls, i64 1)
  %is_star2 = icmp eq i8 %cn2, 42 ; '*'
  br i1 %is_star2, label %blk_cmt, label %done

blk_cmt:
  %start_line = load i32, ptr %p_line, align 4
  %start_col  = load i32, ptr %p_col, align 4
  call void @lex_adv(ptr %ls, i64 2)
  br label %bcmt_loop

bcmt_loop:
  %depth = phi i32 [ 1, %blk_cmt ], [ %depth_next, %bcmt_cont ]
  %dzero = icmp eq i32 %depth, 0
  br i1 %dzero, label %loop, label %bcmt_check_eof

bcmt_check_eof:
  %bp = load i64, ptr %p_pos, align 8
  %beof = icmp sge i64 %bp, %len
  br i1 %beof, label %bcmt_unterm, label %bcmt_body

bcmt_unterm:
  call void @lex_error(ptr %ls, i32 %start_line, i32 %start_col, ptr @.err_unterm_cmt)
  ret void

bcmt_body:
  %bc0 = call i8 @lex_peek(ptr %ls, i64 0)
  %bc1 = call i8 @lex_peek(ptr %ls, i64 1)
  %open1 = icmp eq i8 %bc0, 40
  %open2 = icmp eq i8 %bc1, 42
  %is_open = and i1 %open1, %open2
  br i1 %is_open, label %bcmt_nest, label %bcmt_chk_close

bcmt_nest:
  call void @lex_adv(ptr %ls, i64 2)
  %d_inc = add i32 %depth, 1
  br label %bcmt_cont

bcmt_chk_close:
  %cls1 = icmp eq i8 %bc0, 42
  %cls2 = icmp eq i8 %bc1, 41
  %is_cls = and i1 %cls1, %cls2
  br i1 %is_cls, label %bcmt_close, label %bcmt_chk_nl

bcmt_close:
  call void @lex_adv(ptr %ls, i64 2)
  %d_dec = sub i32 %depth, 1
  br label %bcmt_cont

bcmt_chk_nl:
  %bnl = icmp eq i8 %bc0, 10
  br i1 %bnl, label %bcmt_nl, label %bcmt_chk_cr

bcmt_chk_cr:
  %bcr = icmp eq i8 %bc0, 13
  br i1 %bcr, label %bcmt_cr, label %bcmt_other

bcmt_cr:
  %bc_lf = icmp eq i8 %bc1, 10
  %bcr_step = select i1 %bc_lf, i64 2, i64 1
  %bcr_p = add i64 %bp, %bcr_step
  store i64 %bcr_p, ptr %p_pos, align 8
  %bl_cr = load i32, ptr %p_line, align 4
  %bnl_cr = add i32 %bl_cr, 1
  store i32 %bnl_cr, ptr %p_line, align 4
  store i32 1, ptr %p_col, align 4
  store i32 1, ptr %p_bol, align 4
  br label %bcmt_cont

bcmt_nl:
  %bnp = add i64 %bp, 1
  store i64 %bnp, ptr %p_pos, align 8
  %bl = load i32, ptr %p_line, align 4
  %bnl2 = add i32 %bl, 1
  store i32 %bnl2, ptr %p_line, align 4
  store i32 1, ptr %p_col, align 4
  store i32 1, ptr %p_bol, align 4
  br label %bcmt_cont

bcmt_other:
  call void @lex_adv(ptr %ls, i64 1)
  br label %bcmt_cont

bcmt_cont:
  %depth_next = phi i32 [ %d_inc, %bcmt_nest ], [ %d_dec, %bcmt_close ], [ %depth, %bcmt_cr ], [ %depth, %bcmt_nl ], [ %depth, %bcmt_other ]
  br label %bcmt_loop

done:
  ret void
}

; -----------------------------------------------------------------------------
; Scan string literal starting at '"'
; -----------------------------------------------------------------------------
define private void @lex_string(ptr %ls) #0 {
entry:
  %p_src  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %p_len  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 1
  %p_pos  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %src = load ptr, ptr %p_src, align 8
  %len = load i64, ptr %p_len, align 8
  %start_pos  = load i64, ptr %p_pos, align 8
  %start_line = load i32, ptr %p_line, align 4
  %start_col  = load i32, ptr %p_col, align 4

  %tmp_buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %tmp_buf, i64 64)
  call void @lex_adv(ptr %ls, i64 1) ; skip opening '"'
  %ch_slot = alloca i8, align 1
  br label %loop

loop:
  %pos = load i64, ptr %p_pos, align 8
  %eof = icmp sge i64 %pos, %len
  br i1 %eof, label %unterm, label %body

unterm:
  call void @buf_free(ptr %tmp_buf)
  call void @lex_error(ptr %ls, i32 %start_line, i32 %start_col, ptr @.err_unterm_str)
  ret void

body:
  %c = call i8 @lex_peek(ptr %ls, i64 0)
  %is_q = icmp eq i8 %c, 34 ; '"'
  br i1 %is_q, label %finish, label %chk_esc

chk_esc:
  %is_bs = icmp eq i8 %c, 92 ; '\'
  br i1 %is_bs, label %esc, label %plain

esc:
  call void @lex_adv(ptr %ls, i64 1)
  %pos2 = load i64, ptr %p_pos, align 8
  %eof2 = icmp sge i64 %pos2, %len
  br i1 %eof2, label %unterm, label %esc_char

esc_char:
  %ec = call i8 @lex_peek(ptr %ls, i64 0)
  %ec_nl = icmp eq i8 %ec, 10
  %ec_cr = icmp eq i8 %ec, 13
  %ec_eol = or i1 %ec_nl, %ec_cr
  br i1 %ec_eol, label %unterm, label %esc_char_ok
esc_char_ok:
  call void @lex_adv(ptr %ls, i64 1)
  switch i8 %ec, label %esc_lit [
    i8 110, label %esc_n ; 'n'
    i8 116, label %esc_t ; 't'
    i8 114, label %esc_r ; 'r'
    i8 102, label %esc_f ; 'f'
  ]
esc_n:
  store i8 10, ptr %ch_slot, align 1
  br label %push_ch
esc_t:
  store i8 9, ptr %ch_slot, align 1
  br label %push_ch
esc_r:
  store i8 13, ptr %ch_slot, align 1
  br label %push_ch
esc_f:
  store i8 12, ptr %ch_slot, align 1
  br label %push_ch
esc_lit:
  store i8 %ec, ptr %ch_slot, align 1
  br label %push_ch

plain:
  %is_nl = icmp eq i8 %c, 10
  %is_cr_s = icmp eq i8 %c, 13
  %is_eol_s = or i1 %is_nl, %is_cr_s
  br i1 %is_eol_s, label %unterm, label %plain_ok
plain_ok:
  call void @lex_adv(ptr %ls, i64 1)
  store i8 %c, ptr %ch_slot, align 1
  br label %push_ch

push_ch:
  %prc = call i32 @buf_push_bytes(ptr %tmp_buf, ptr %ch_slot, i64 1)
  %poom = icmp ne i32 %prc, 0
  br i1 %poom, label %str_oom, label %loop
str_oom:
  call void @buf_free(ptr %tmp_buf)
  %p_serr = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 8
  store i32 1, ptr %p_serr, align 4
  ret void

finish:
  call void @lex_adv(ptr %ls, i64 1) ; skip closing '"'
  %p_tdata = getelementptr inbounds %Buf, ptr %tmp_buf, i32 0, i32 0
  %p_tlen  = getelementptr inbounds %Buf, ptr %tmp_buf, i32 0, i32 1
  %tdata = load ptr, ptr %p_tdata, align 8
  %tlen  = load i64, ptr %p_tlen, align 8
  %sym = call i32 @intern_str(ptr %tdata, i64 %tlen)
  call void @buf_free(ptr %tmp_buf)
  %end_pos = load i64, ptr %p_pos, align 8
  %raw_len64 = sub i64 %end_pos, %start_pos
  %raw_len32 = trunc i64 %raw_len64 to i32
  %text_ptr = getelementptr inbounds i8, ptr %src, i64 %start_pos
  call void @lex_emit(ptr %ls, i32 12, i32 %sym, i64 0, ptr %text_ptr, i32 %raw_len32, i32 %start_line, i32 %start_col)
  ret void
}

; -----------------------------------------------------------------------------
; Scan integer literal (decimal)
; -----------------------------------------------------------------------------
define private void @lex_number(ptr %ls) #0 {
entry:
  %p_src  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %p_pos  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %src = load ptr, ptr %p_src, align 8
  %start_pos  = load i64, ptr %p_pos, align 8
  %start_line = load i32, ptr %p_line, align 4
  %start_col  = load i32, ptr %p_col, align 4
  br label %loop

loop:
  %acc = phi i64 [ 0, %entry ], [ %acc_next, %dig ]
  %c = call i8 @lex_peek(ptr %ls, i64 0)
  %is_d = call i1 @is_digit(i8 %c)
  br i1 %is_d, label %dig, label %done

dig:
  %d8 = sub i8 %c, 48
  %d64 = zext i8 %d8 to i64
  %acc_big = icmp ugt i64 %acc, 2147483648
  %mul = mul i64 %acc, 10
  %raw_next = add i64 %mul, %d64
  %next_big = icmp ugt i64 %raw_next, 2147483648
  %ovf = or i1 %acc_big, %next_big
  %acc_next = select i1 %ovf, i64 2147483649, i64 %raw_next
  call void @lex_adv(ptr %ls, i64 1)
  br label %loop

done:
  ; In TLA+, digit-prefixed tokens containing letters/underscores (e.g. 2PCwithBTM, 1a) are identifiers!
  %after_a = call i1 @is_alpha(i8 %c)
  %after_u = icmp eq i8 %c, 95
  %is_id_num = or i1 %after_a, %after_u
  br i1 %is_id_num, label %num_id_loop, label %emit_num

num_id_loop:
  %nic = call i8 @lex_peek(ptr %ls, i64 0)
  %ni_ok = call i1 @is_ident_char(i8 %nic)
  br i1 %ni_ok, label %num_id_adv, label %emit_num_id
num_id_adv:
  call void @lex_adv(ptr %ls, i64 1)
  br label %num_id_loop
emit_num_id:
  %id_end = load i64, ptr %p_pos, align 8
  %id_n64 = sub i64 %id_end, %start_pos
  %id_n32 = trunc i64 %id_n64 to i32
  %id_ptr = getelementptr inbounds i8, ptr %src, i64 %start_pos
  %id_sym = call i32 @intern_str(ptr %id_ptr, i64 %id_n64)
  call void @lex_emit(ptr %ls, i32 10, i32 %id_sym, i64 0, ptr %id_ptr, i32 %id_n32, i32 %start_line, i32 %start_col)
  ret void

emit_num:
  %end_pos = load i64, ptr %p_pos, align 8
  %n64 = sub i64 %end_pos, %start_pos
  %n32 = trunc i64 %n64 to i32
  %text_ptr = getelementptr inbounds i8, ptr %src, i64 %start_pos
  call void @lex_emit(ptr %ls, i32 11, i32 0, i64 %acc, ptr %text_ptr, i32 %n32, i32 %start_line, i32 %start_col)
  ret void
}

; -----------------------------------------------------------------------------
; Scan identifier / keyword / WF_ / SF_ / _
; -----------------------------------------------------------------------------
define private void @lex_ident(ptr %ls) #0 {
entry:
  %p_src  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %p_pos  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %p_mode = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 6
  %p_prev = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 7
  %src = load ptr, ptr %p_src, align 8
  %start_pos  = load i64, ptr %p_pos, align 8
  %start_line = load i32, ptr %p_line, align 4
  %start_col  = load i32, ptr %p_col, align 4
  %mode = load i32, ptr %p_mode, align 4
  %text_ptr = getelementptr inbounds i8, ptr %src, i64 %start_pos

  %c0 = call i8 @lex_peek(ptr %ls, i64 0)
  %c1 = call i8 @lex_peek(ptr %ls, i64 1)
  %c2 = call i8 @lex_peek(ptr %ls, i64 2)

  ; Check leading '_'
  %is_us = icmp eq i8 %c0, 95
  br i1 %is_us, label %chk_us, label %chk_fair

chk_us:
  %prev = load i32, ptr %p_prev, align 4
  %after_rb = icmp eq i32 %prev, 63 ; TOK_RBRACKET
  %after_ra = icmp eq i32 %prev, 67 ; TOK_RANGLE
  %after_sub = or i1 %after_rb, %after_ra
  %c1_id = call i1 @is_ident_char(i8 %c1)
  %not_c1_id = xor i1 %c1_id, true
  %emit_us = or i1 %after_sub, %not_c1_id
  br i1 %emit_us, label %do_us, label %scan_loop

do_us:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 74, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %start_line, i32 %start_col)
  ret void

chk_fair:
  %is_tla = icmp eq i32 %mode, 0
  br i1 %is_tla, label %chk_wf, label %scan_loop

chk_wf:
  %is_W = icmp eq i8 %c0, 87  ; 'W'
  %is_F = icmp eq i8 %c1, 70  ; 'F'
  %is_u = icmp eq i8 %c2, 95  ; '_'
  %wf1 = and i1 %is_W, %is_F
  %is_wf = and i1 %wf1, %is_u
  br i1 %is_wf, label %do_wf, label %chk_sf

do_wf:
  call void @lex_adv(ptr %ls, i64 3)
  call void @lex_emit(ptr %ls, i32 48, i32 0, i64 0, ptr %text_ptr, i32 3, i32 %start_line, i32 %start_col)
  ret void

chk_sf:
  %is_S = icmp eq i8 %c0, 83  ; 'S'
  %sf1 = and i1 %is_S, %is_F
  %is_sf = and i1 %sf1, %is_u
  br i1 %is_sf, label %do_sf, label %scan_loop

do_sf:
  call void @lex_adv(ptr %ls, i64 3)
  call void @lex_emit(ptr %ls, i32 47, i32 0, i64 0, ptr %text_ptr, i32 3, i32 %start_line, i32 %start_col)
  ret void

scan_loop:
  %ci = call i8 @lex_peek(ptr %ls, i64 0)
  %is_id = call i1 @is_ident_char(i8 %ci)
  br i1 %is_id, label %scan_adv, label %scan_done

scan_adv:
  call void @lex_adv(ptr %ls, i64 1)
  br label %scan_loop

scan_done:
  %end_pos = load i64, ptr %p_pos, align 8
  %n64 = sub i64 %end_pos, %start_pos
  %n32 = trunc i64 %n64 to i32
  %sym = call i32 @intern_str(ptr %text_ptr, i64 %n64)
  %is_tla2 = icmp eq i32 %mode, 0
  br i1 %is_tla2, label %tla_kw, label %cfg_kw

tla_kw:
  %kw = call i32 @match_tla_keyword(ptr %text_ptr, i64 %n64)
  call void @lex_emit(ptr %ls, i32 %kw, i32 %sym, i64 0, ptr %text_ptr, i32 %n32, i32 %start_line, i32 %start_col)
  ret void

cfg_kw:
  %is_tr = call i1 @rt_streq(ptr %text_ptr, i64 %n64, ptr @.kw_TRUE, i64 4)
  br i1 %is_tr, label %cfg_true, label %cfg_chk_f
cfg_true:
  call void @lex_emit(ptr %ls, i32 43, i32 %sym, i64 0, ptr %text_ptr, i32 %n32, i32 %start_line, i32 %start_col)
  ret void
cfg_chk_f:
  %is_fa = call i1 @rt_streq(ptr %text_ptr, i64 %n64, ptr @.kw_FALSE, i64 5)
  br i1 %is_fa, label %cfg_false, label %cfg_id
cfg_false:
  call void @lex_emit(ptr %ls, i32 44, i32 %sym, i64 0, ptr %text_ptr, i32 %n32, i32 %start_line, i32 %start_col)
  ret void
cfg_id:
  call void @lex_emit(ptr %ls, i32 10, i32 %sym, i64 0, ptr %text_ptr, i32 %n32, i32 %start_line, i32 %start_col)
  ret void
}

; -----------------------------------------------------------------------------
; Scan backslash token: \/, \in, \cup, \A, \b01, \o07, \h0f, or \ (SETMINUS)
; -----------------------------------------------------------------------------
define private void @lex_backslash(ptr %ls) #0 {
entry:
  %p_src  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %p_pos  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %src = load ptr, ptr %p_src, align 8
  %start_pos  = load i64, ptr %p_pos, align 8
  %start_line = load i32, ptr %p_line, align 4
  %start_col  = load i32, ptr %p_col, align 4
  %text_ptr = getelementptr inbounds i8, ptr %src, i64 %start_pos

  %c1 = call i8 @lex_peek(ptr %ls, i64 1)
  %is_slash = icmp eq i8 %c1, 47 ; '/'
  br i1 %is_slash, label %do_or, label %chk_alpha

do_or:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 82, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %start_line, i32 %start_col)
  ret void

chk_alpha:
  %is_a = call i1 @is_alpha(i8 %c1)
  br i1 %is_a, label %chk_radix, label %do_setminus

do_setminus:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 104, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %start_line, i32 %start_col)
  ret void

chk_radix:
  %c2 = call i8 @lex_peek(ptr %ls, i64 2)
  %is_b1 = icmp eq i8 %c1, 98  ; 'b'
  %is_b2 = icmp eq i8 %c1, 66  ; 'B'
  %is_b  = or i1 %is_b1, %is_b2
  %c2_01 = icmp ule i8 %c2, 49
  %c2_ge0 = icmp uge i8 %c2, 48
  %is_bin_dig = and i1 %c2_ge0, %c2_01
  %is_bin = and i1 %is_b, %is_bin_dig
  br i1 %is_bin, label %scan_bin, label %chk_oct

scan_bin:
  call void @lex_adv(ptr %ls, i64 2)
  br label %bin_loop
bin_loop:
  %bacc = phi i64 [ 0, %scan_bin ], [ %bacc_next, %bin_dig ]
  %bc = call i8 @lex_peek(ptr %ls, i64 0)
  %b0 = icmp uge i8 %bc, 48
  %b1 = icmp ule i8 %bc, 49
  %bd = and i1 %b0, %b1
  br i1 %bd, label %bin_dig, label %radix_done
bin_dig:
  %bv = sub i8 %bc, 48
  %bv64 = zext i8 %bv to i64
  %bsh = shl i64 %bacc, 1
  %bacc_next = or i64 %bsh, %bv64
  call void @lex_adv(ptr %ls, i64 1)
  br label %bin_loop

chk_oct:
  %is_o1 = icmp eq i8 %c1, 111 ; 'o'
  %is_o2 = icmp eq i8 %c1, 79  ; 'O'
  %is_o  = or i1 %is_o1, %is_o2
  %c2_07 = icmp ule i8 %c2, 55
  %is_oct_dig = and i1 %c2_ge0, %c2_07
  %is_oct = and i1 %is_o, %is_oct_dig
  br i1 %is_oct, label %scan_oct, label %chk_hex

scan_oct:
  call void @lex_adv(ptr %ls, i64 2)
  br label %oct_loop
oct_loop:
  %oacc = phi i64 [ 0, %scan_oct ], [ %oacc_next, %oct_dig ]
  %oc = call i8 @lex_peek(ptr %ls, i64 0)
  %o0 = icmp uge i8 %oc, 48
  %o1 = icmp ule i8 %oc, 55
  %od = and i1 %o0, %o1
  br i1 %od, label %oct_dig, label %radix_done
oct_dig:
  %ov = sub i8 %oc, 48
  %ov64 = zext i8 %ov to i64
  %osh = shl i64 %oacc, 3
  %oacc_next = or i64 %osh, %ov64
  call void @lex_adv(ptr %ls, i64 1)
  br label %oct_loop

chk_hex:
  %is_h1 = icmp eq i8 %c1, 104 ; 'h'
  %is_h2 = icmp eq i8 %c1, 72  ; 'H'
  %is_h  = or i1 %is_h1, %is_h2
  %c2_hx = call i1 @is_hex_digit(i8 %c2)
  %is_hex = and i1 %is_h, %c2_hx
  br i1 %is_hex, label %scan_hex, label %scan_bs_word

scan_hex:
  call void @lex_adv(ptr %ls, i64 2)
  br label %hex_loop
hex_loop:
  %hacc = phi i64 [ 0, %scan_hex ], [ %hacc_next, %hex_dig ]
  %hc = call i8 @lex_peek(ptr %ls, i64 0)
  %hd = call i1 @is_hex_digit(i8 %hc)
  br i1 %hd, label %hex_dig, label %radix_done
hex_dig:
  %hv64 = call i64 @hex_val(i8 %hc)
  %hsh = shl i64 %hacc, 4
  %hacc_next = or i64 %hsh, %hv64
  call void @lex_adv(ptr %ls, i64 1)
  br label %hex_loop

radix_done:
  %rval = phi i64 [ %bacc, %bin_loop ], [ %oacc, %oct_loop ], [ %hacc, %hex_loop ]
  %rend = load i64, ptr %p_pos, align 8
  %rn64 = sub i64 %rend, %start_pos
  %rn32 = trunc i64 %rn64 to i32
  call void @lex_emit(ptr %ls, i32 11, i32 0, i64 %rval, ptr %text_ptr, i32 %rn32, i32 %start_line, i32 %start_col)
  ret void

scan_bs_word:
  call void @lex_adv(ptr %ls, i64 1) ; skip '\'
  %word_start = load i64, ptr %p_pos, align 8
  br label %word_loop
word_loop:
  %wc = call i8 @lex_peek(ptr %ls, i64 0)
  %wa = call i1 @is_alpha(i8 %wc)
  br i1 %wa, label %word_adv, label %word_done
word_adv:
  call void @lex_adv(ptr %ls, i64 1)
  br label %word_loop

word_done:
  %wend = load i64, ptr %p_pos, align 8
  %wlen = sub i64 %wend, %word_start
  %wptr = getelementptr inbounds i8, ptr %src, i64 %word_start
  %tok_kind = call i32 @match_bs_op(ptr %wptr, i64 %wlen)
  %is_unk = icmp eq i32 %tok_kind, 0
  br i1 %is_unk, label %bad_bs, label %emit_bs

bad_bs:
  ; Unknown backslash operator (e.g. Server\Joining): emit '\' (TOK_SETMINUS=104) and let identifier follow.
  store i64 %word_start, ptr %p_pos, align 8
  %bs_col1 = add i32 %start_col, 1
  store i32 %bs_col1, ptr %p_col, align 4
  call void @lex_emit(ptr %ls, i32 104, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %start_line, i32 %start_col)
  ret void

emit_bs:
  %full_len64 = sub i64 %wend, %start_pos
  %full_len32 = trunc i64 %full_len64 to i32
  %is_ui = icmp eq i32 %tok_kind, 120
  br i1 %is_ui, label %bs_intern, label %bs_no_intern
bs_intern:
  %bs_sym = call i32 @intern_str(ptr %text_ptr, i64 %full_len64)
  call void @lex_emit(ptr %ls, i32 120, i32 %bs_sym, i64 0, ptr %text_ptr, i32 %full_len32, i32 %start_line, i32 %start_col)
  ret void
bs_no_intern:
  call void @lex_emit(ptr %ls, i32 %tok_kind, i32 0, i64 0, ptr %text_ptr, i32 %full_len32, i32 %start_line, i32 %start_col)
  ret void
}

; -----------------------------------------------------------------------------
; Core lexing loop shared by @lex_tla (mode=0) and @lex_cfg (mode=1)
; -----------------------------------------------------------------------------
define private ptr @lex_run(ptr %arena, ptr %src, i64 %len, ptr %out_count, i32 %mode) #0 {
entry:
  %ls = alloca %LexState, align 8
  %p_src  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 0
  %p_len  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 1
  %p_pos  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 2
  %p_line = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 3
  %p_col  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 4
  %p_bol  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 5
  %p_mode = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 6
  %p_prev = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 7
  %p_err  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 8
  %p_ar   = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 9
  %p_buf  = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 10

  store ptr %src, ptr %p_src, align 8
  store i64 %len, ptr %p_len, align 8
  store i64 0, ptr %p_pos, align 8
  store i32 1, ptr %p_line, align 4
  store i32 1, ptr %p_col, align 4
  store i32 1, ptr %p_bol, align 4
  store i32 %mode, ptr %p_mode, align 4
  store i32 0, ptr %p_prev, align 4
  store i32 0, ptr %p_err, align 4
  store ptr %arena, ptr %p_ar, align 8
  %p_md0 = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 11
  store i32 0, ptr %p_md0, align 4
  %bi_rc = call i32 @buf_init(ptr %p_buf, i64 4096)
  %bi_fail = icmp ne i32 %bi_rc, 0
  br i1 %bi_fail, label %fail, label %chk_mode

chk_mode:
  %is_tla = icmp eq i32 %mode, 0
  br i1 %is_tla, label %skip_hdr, label %main_loop

skip_hdr:
  call i1 @lex_skip_to_module_header(ptr %ls)
  br label %main_loop

main_loop:
  call void @lex_skip_ws_and_comments(ptr %ls)
  %err1 = load i32, ptr %p_err, align 4
  %has_err1 = icmp ne i32 %err1, 0
  br i1 %has_err1, label %fail, label %chk_eof

chk_eof:
  %pos = load i64, ptr %p_pos, align 8
  %eof = icmp sge i64 %pos, %len
  br i1 %eof, label %emit_eof, label %dispatch

dispatch:
  %line = load i32, ptr %p_line, align 4
  %col  = load i32, ptr %p_col, align 4
  %text_ptr = getelementptr inbounds i8, ptr %src, i64 %pos
  %c0 = call i8 @lex_peek(ptr %ls, i64 0)

  ; Digits
  %is_d = call i1 @is_digit(i8 %c0)
  br i1 %is_d, label %do_num, label %chk_id

do_num:
  call void @lex_number(ptr %ls)
  br label %main_loop

chk_id:
  %is_a = call i1 @is_alpha(i8 %c0)
  %is_u = icmp eq i8 %c0, 95
  %is_id0 = or i1 %is_a, %is_u
  br i1 %is_id0, label %do_id, label %chk_str

do_id:
  call void @lex_ident(ptr %ls)
  br label %main_loop

chk_str:
  %is_q = icmp eq i8 %c0, 34 ; '"'
  br i1 %is_q, label %do_str, label %chk_bs

do_str:
  call void @lex_string(ptr %ls)
  br label %after_scan

chk_bs:
  %is_bs = icmp eq i8 %c0, 92 ; '\'
  br i1 %is_bs, label %do_bs, label %punct_switch

do_bs:
  call void @lex_backslash(ptr %ls)
  br label %after_scan

punct_switch:
  %c1 = call i8 @lex_peek(ptr %ls, i64 1)
  %c2 = call i8 @lex_peek(ptr %ls, i64 2)
  switch i8 %c0, label %bad_char [
    i8 40,  label %tok_lparen    ; '('
    i8 41,  label %tok_rparen    ; ')'
    i8 91,  label %tok_lbracket  ; '[' or '[]'
    i8 93,  label %tok_rbracket  ; ']'
    i8 123, label %tok_lbrace    ; '{'
    i8 125, label %tok_rbrace    ; '}'
    i8 44,  label %tok_comma     ; ','
    i8 58,  label %tok_colon     ; ':' or ':>'
    i8 46,  label %tok_dot       ; '.' or '..'
    i8 33,  label %tok_bang      ; '!'
    i8 64,  label %tok_at        ; '@' or '@@'
    i8 39,  label %tok_prime     ; '''
    i8 43,  label %tok_plus      ; '+'
    i8 42,  label %tok_star      ; '*'
    i8 37,  label %tok_mod       ; '%'
    i8 94,  label %tok_pow       ; '^'
    i8 35,  label %tok_hash      ; '#'
    i8 126, label %tok_tilde     ; '~' or '~>'
    i8 47,  label %tok_slash     ; '/\' or '/='
    i8 45,  label %tok_minus     ; '-', '->', '----'
    i8 61,  label %tok_eq        ; '=', '==', '=>', '=<', '===='
    i8 60,  label %tok_lt        ; '<', '<=', '<=>', '<-', '<<', '<>'
    i8 62,  label %tok_gt        ; '>', '>=', '>>'
    i8 124, label %tok_pipe      ; '|->' or '|'
    i8 38,  label %tok_amp       ; '&'
  ]

tok_lparen:
  ; Check for TLA+ parenthesized infix operators: (+), (-), (.), (/), (\X)
  %lp_rp2 = icmp eq i8 %c2, 41 ; ')'
  %lp_pl  = icmp eq i8 %c1, 43 ; '+'
  %lp_mn  = icmp eq i8 %c1, 45 ; '-'
  %lp_dt  = icmp eq i8 %c1, 46 ; '.'
  %lp_sl  = icmp eq i8 %c1, 47 ; '/'
  %lp_o1  = or i1 %lp_pl, %lp_mn
  %lp_o2  = or i1 %lp_dt, %lp_sl
  %lp_op  = or i1 %lp_o1, %lp_o2
  %is_p3  = and i1 %lp_rp2, %lp_op
  br i1 %is_p3, label %do_pinfix3, label %chk_pinfix4
do_pinfix3:
  call void @lex_adv(ptr %ls, i64 3)
  %p3_sym = call i32 @intern_str(ptr %text_ptr, i64 3)
  call void @lex_emit(ptr %ls, i32 120, i32 %p3_sym, i64 0, ptr %text_ptr, i32 3, i32 %line, i32 %col)
  br label %main_loop
chk_pinfix4:
  %lp_bs = icmp eq i8 %c1, 92 ; '\'
  %lp_X  = icmp eq i8 %c2, 88 ; 'X'
  %c3_lp = call i8 @lex_peek(ptr %ls, i64 3)
  %lp_rp3 = icmp eq i8 %c3_lp, 41 ; ')'
  %lp_4a = and i1 %lp_bs, %lp_X
  %is_p4 = and i1 %lp_4a, %lp_rp3
  br i1 %is_p4, label %do_pinfix4, label %do_lparen1
do_pinfix4:
  call void @lex_adv(ptr %ls, i64 4)
  %p4_sym = call i32 @intern_str(ptr %text_ptr, i64 4)
  call void @lex_emit(ptr %ls, i32 120, i32 %p4_sym, i64 0, ptr %text_ptr, i32 4, i32 %line, i32 %col)
  br label %main_loop
do_lparen1:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 60, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_rparen:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 61, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_lbracket:
  %is_box = icmp eq i8 %c1, 93 ; ']'
  br i1 %is_box, label %do_box, label %do_lbr
do_box:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 112, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_lbr:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 62, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_rbracket:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 63, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_lbrace:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 64, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_rbrace:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 65, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_comma:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 68, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_colon:
  %is_cgt = icmp eq i8 %c1, 62 ; '>'
  br i1 %is_cgt, label %do_cgt, label %chk_ceq
chk_ceq:
  %is_ceq = icmp eq i8 %c1, 61 ; '=' (Apalache assignment :=)
  br i1 %is_ceq, label %do_ceq, label %do_col
do_ceq:
  call void @lex_adv(ptr %ls, i64 2)
  %ceq_sym = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 86, i32 %ceq_sym, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_cgt:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 115, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_col:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 69, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_dot:
  %is_dd = icmp eq i8 %c1, 46 ; '.'
  br i1 %is_dd, label %do_dd, label %do_dot
do_dd:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 98, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_dot:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 70, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_bang:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 71, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_at:
  %is_atat = icmp eq i8 %c1, 64 ; '@'
  br i1 %is_atat, label %do_atat, label %do_at
do_atat:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 116, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_at:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 72, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_prime:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 73, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_plus:
  %is_pp = icmp eq i8 %c1, 43 ; '+'
  br i1 %is_pp, label %do_pp, label %do_plus
do_pp:
  call void @lex_adv(ptr %ls, i64 2)
  %pp_sym = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 120, i32 %pp_sym, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_plus:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 92, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_star:
  %is_ss = icmp eq i8 %c1, 42 ; '*'
  br i1 %is_ss, label %do_ss, label %do_star
do_ss:
  call void @lex_adv(ptr %ls, i64 2)
  %ss_sym = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 120, i32 %ss_sym, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_star:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 94, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_mod:
  %is_mod_pair = icmp eq i8 %c1, 37
  br i1 %is_mod_pair, label %do_mod_pair, label %do_mod_single
do_mod_pair:
  call void @lex_adv(ptr %ls, i64 2)
  %mod_pair_sym = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 120, i32 %mod_pair_sym, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_mod_single:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 96, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_pow:
  %is_pplus = icmp eq i8 %c1, 43 ; '+'
  br i1 %is_pplus, label %do_pplus, label %chk_pstar
do_pplus:
  call void @lex_adv(ptr %ls, i64 2)
  %pp_s = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 121, i32 %pp_s, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_pstar:
  %is_pstar = icmp eq i8 %c1, 42 ; '*'
  br i1 %is_pstar, label %do_pstar, label %chk_pxor
do_pstar:
  call void @lex_adv(ptr %ls, i64 2)
  %ps_s = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 122, i32 %ps_s, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_pxor:
  %is_pxor = icmp eq i8 %c1, 94 ; '^'
  br i1 %is_pxor, label %do_pxor, label %do_pow1
do_pxor:
  call void @lex_adv(ptr %ls, i64 2)
  %px_s = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 120, i32 %px_s, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_pow1:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 97, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_hash:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 87, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_tilde:
  %is_lt2 = icmp eq i8 %c1, 62 ; '>'
  br i1 %is_lt2, label %do_leadsto, label %do_not
do_leadsto:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 114, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_not:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 83, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_slash:
  %is_and = icmp eq i8 %c1, 92 ; '\'
  br i1 %is_and, label %do_and, label %chk_neq
do_and:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 81, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_neq:
  %is_neq = icmp eq i8 %c1, 61 ; '='
  br i1 %is_neq, label %do_neq, label %chk_ss2
chk_ss2:
  %is_sl2 = icmp eq i8 %c1, 47 ; '/'
  br i1 %is_sl2, label %do_sl2, label %bad_char
do_sl2:
  call void @lex_adv(ptr %ls, i64 2)
  %sl_sym = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 120, i32 %sl_sym, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_neq:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 87, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop

tok_minus:
  %is_arr = icmp eq i8 %c1, 62 ; '>'
  br i1 %is_arr, label %do_arr, label %chk_dashes
do_arr:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 108, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_dashes:
  %c3 = call i8 @lex_peek(ptr %ls, i64 3)
  %d1 = icmp eq i8 %c1, 45
  %d2 = icmp eq i8 %c2, 45
  %d3 = icmp eq i8 %c3, 45
  %d12 = and i1 %d1, %d2
  %d123 = and i1 %d12, %d3
  br i1 %d123, label %do_mod_start, label %do_minus
do_mod_start:
  br label %dash_eat
dash_eat:
  %dc = call i8 @lex_peek(ptr %ls, i64 0)
  %dis = icmp eq i8 %dc, 45
  br i1 %dis, label %dash_step, label %dash_emit
dash_step:
  call void @lex_adv(ptr %ls, i64 1)
  br label %dash_eat
dash_emit:
  %dend = load i64, ptr %p_pos, align 8
  %dlen64 = sub i64 %dend, %pos
  %dlen32 = trunc i64 %dlen64 to i32
  call void @lex_emit(ptr %ls, i32 2, i32 0, i64 0, ptr %text_ptr, i32 %dlen32, i32 %line, i32 %col)
  br label %main_loop
do_minus:
  %is_mm = icmp eq i8 %c1, 45 ; '-'
  br i1 %is_mm, label %do_mm, label %do_m1
do_mm:
  call void @lex_adv(ptr %ls, i64 2)
  %mm_sym = call i32 @intern_str(ptr %text_ptr, i64 2)
  call void @lex_emit(ptr %ls, i32 120, i32 %mm_sym, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_m1:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 93, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_eq:
  %e3 = call i8 @lex_peek(ptr %ls, i64 3)
  %e1 = icmp eq i8 %c1, 61
  %e2 = icmp eq i8 %c2, 61
  %e3b = icmp eq i8 %e3, 61
  %e12 = and i1 %e1, %e2
  %e123 = and i1 %e12, %e3b
  br i1 %e123, label %do_mod_end, label %chk_def
do_mod_end:
  br label %eq_eat
eq_eat:
  %ec = call i8 @lex_peek(ptr %ls, i64 0)
  %eis = icmp eq i8 %ec, 61
  br i1 %eis, label %eq_step, label %eq_emit
eq_step:
  call void @lex_adv(ptr %ls, i64 1)
  br label %eq_eat
eq_emit:
  %eend = load i64, ptr %p_pos, align 8
  %elen64 = sub i64 %eend, %pos
  %elen32 = trunc i64 %elen64 to i32
  call void @lex_emit(ptr %ls, i32 3, i32 0, i64 0, ptr %text_ptr, i32 %elen32, i32 %line, i32 %col)
  ; In TLA+ mode, ==== decrements module nesting depth; only outermost ==== ends lexing
  %end_tla = icmp eq i32 %mode, 0
  br i1 %end_tla, label %dec_md, label %main_loop
dec_md:
  %p_md2 = getelementptr inbounds %LexState, ptr %ls, i32 0, i32 11
  %md2 = load i32, ptr %p_md2, align 4
  %md2_dec = sub i32 %md2, 1
  store i32 %md2_dec, ptr %p_md2, align 4
  %at_outer = icmp sle i32 %md2_dec, 0
  br i1 %at_outer, label %chk_next_mod, label %main_loop
chk_next_mod:
  %has_next_mod = call i1 @lex_skip_to_module_header(ptr %ls)
  br i1 %has_next_mod, label %main_loop, label %emit_eof
chk_def:
  br i1 %e1, label %do_def, label %chk_imp
do_def:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 80, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_imp:
  %is_imp = icmp eq i8 %c1, 62 ; '>'
  br i1 %is_imp, label %do_imp, label %chk_eqlt
do_imp:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 84, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_eqlt:
  %is_eqlt = icmp eq i8 %c1, 60 ; '<'
  br i1 %is_eqlt, label %do_eqlt, label %do_eq
do_eqlt:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 89, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_eq:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 86, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_lt:
  %lt_eq = icmp eq i8 %c1, 61 ; '='
  br i1 %lt_eq, label %chk_iff, label %chk_larrow
chk_iff:
  %iff_gt = icmp eq i8 %c2, 62 ; '>'
  br i1 %iff_gt, label %do_iff, label %do_le
do_iff:
  call void @lex_adv(ptr %ls, i64 3)
  call void @lex_emit(ptr %ls, i32 85, i32 0, i64 0, ptr %text_ptr, i32 3, i32 %line, i32 %col)
  br label %main_loop
do_le:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 89, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_larrow:
  %lt_dash = icmp eq i8 %c1, 45 ; '-'
  br i1 %lt_dash, label %do_larrow, label %chk_langle
do_larrow:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 109, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_langle:
  %lt_lt = icmp eq i8 %c1, 60 ; '<'
  br i1 %lt_lt, label %do_langle, label %chk_diamond
do_langle:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 66, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_diamond:
  %lt_gt = icmp eq i8 %c1, 62 ; '>'
  br i1 %lt_gt, label %do_diamond, label %do_lt
do_diamond:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 113, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_lt:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 88, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_gt:
  %gt_eq = icmp eq i8 %c1, 61 ; '='
  br i1 %gt_eq, label %do_ge, label %chk_rangle
do_ge:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 91, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
chk_rangle:
  %gt_gt = icmp eq i8 %c1, 62 ; '>'
  br i1 %gt_gt, label %do_rangle, label %do_gt
do_rangle:
  call void @lex_adv(ptr %ls, i64 2)
  call void @lex_emit(ptr %ls, i32 67, i32 0, i64 0, ptr %text_ptr, i32 2, i32 %line, i32 %col)
  br label %main_loop
do_gt:
  call void @lex_adv(ptr %ls, i64 1)
  call void @lex_emit(ptr %ls, i32 90, i32 0, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_pipe:
  %p1 = icmp eq i8 %c1, 45 ; '-'
  %p2 = icmp eq i8 %c2, 62 ; '>'
  %is_mapsto = and i1 %p1, %p2
  br i1 %is_mapsto, label %do_mapsto, label %do_pipe1
do_mapsto:
  call void @lex_adv(ptr %ls, i64 3)
  call void @lex_emit(ptr %ls, i32 107, i32 0, i64 0, ptr %text_ptr, i32 3, i32 %line, i32 %col)
  br label %main_loop
do_pipe1:
  call void @lex_adv(ptr %ls, i64 1)
  %pi_s = call i32 @intern_str(ptr %text_ptr, i64 1)
  call void @lex_emit(ptr %ls, i32 120, i32 %pi_s, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

tok_amp:
  call void @lex_adv(ptr %ls, i64 1)
  %am_s = call i32 @intern_str(ptr %text_ptr, i64 1)
  call void @lex_emit(ptr %ls, i32 120, i32 %am_s, i64 0, ptr %text_ptr, i32 1, i32 %line, i32 %col)
  br label %main_loop

bad_char:
  call void @lex_error(ptr %ls, i32 %line, i32 %col, ptr @.err_bad_char)
  br label %fail

after_scan:
  %err2 = load i32, ptr %p_err, align 4
  %has_err2 = icmp ne i32 %err2, 0
  br i1 %has_err2, label %fail, label %main_loop

emit_eof:
  %eline = load i32, ptr %p_line, align 4
  %ecol  = load i32, ptr %p_col, align 4
  %epos  = load i64, ptr %p_pos, align 8
  %eptr  = getelementptr inbounds i8, ptr %src, i64 %epos
  call void @lex_emit(ptr %ls, i32 0, i32 0, i64 0, ptr %eptr, i32 0, i32 %eline, i32 %ecol)
  %err_end = load i32, ptr %p_err, align 4
  %has_err_end = icmp ne i32 %err_end, 0
  br i1 %has_err_end, label %fail, label %copy_prep

copy_prep:
  %p_bdata = getelementptr inbounds %Buf, ptr %p_buf, i32 0, i32 0
  %p_blen  = getelementptr inbounds %Buf, ptr %p_buf, i32 0, i32 1
  %bdata = load ptr, ptr %p_bdata, align 8
  %blen  = load i64, ptr %p_blen, align 8
  %bd_null = icmp eq ptr %bdata, null
  %bl_zero = icmp sle i64 %blen, 0
  %bd_bad = or i1 %bd_null, %bl_zero
  br i1 %bd_bad, label %fail, label %alloc_out
alloc_out:
  %res_arr = call ptr @arena_alloc(ptr %arena, i64 %blen)
  %oom = icmp eq ptr %res_arr, null
  br i1 %oom, label %fail, label %copy_out

copy_out:
  call ptr @rt_memcpy(ptr %res_arr, ptr %bdata, i64 %blen)
  call void @buf_free(ptr %p_buf)
  %count = udiv i64 %blen, 40
  %has_out = icmp ne ptr %out_count, null
  br i1 %has_out, label %store_cnt, label %ret_ok
store_cnt:
  store i64 %count, ptr %out_count, align 8
  br label %ret_ok
ret_ok:
  ret ptr %res_arr

fail:
  call void @buf_free(ptr %p_buf)
  %has_out_f = icmp ne ptr %out_count, null
  br i1 %has_out_f, label %store_zero, label %ret_null
store_zero:
  store i64 0, ptr %out_count, align 8
  br label %ret_null
ret_null:
  ret ptr null
}

; =============================================================================
; Exported API
; =============================================================================
define ptr @lex_tla(ptr %arena, ptr %src, i64 %len, ptr %out_count) #0 {
entry:
  %r = call ptr @lex_run(ptr %arena, ptr %src, i64 %len, ptr %out_count, i32 0)
  ret ptr %r
}

define ptr @lex_cfg(ptr %arena, ptr %src, i64 %len, ptr %out_count) #0 {
entry:
  %r = call ptr @lex_run(ptr %arena, ptr %src, i64 %len, ptr %out_count, i32 1)
  ret ptr %r
}

attributes #0 = { "no-builtins" }
