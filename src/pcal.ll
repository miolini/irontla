; =============================================================================
; IronTLA PlusCal-to-TLA+ Transpiler (src/pcal.ll) - Pure no_std LLVM IR
; =============================================================================
; Target-independent 64-bit LLVM IR (datalayout & triple come from runtime/sys_<target>.ll)
;
; Exports:
;   i32 @pcal_transpile(ptr %arena, ptr %src, i64 %len, ptr %out_path)
;
; Translates P-syntax PlusCal algorithms (`(* --algorithm Name ... *)` /
; `(* --fair algorithm Name ... *)`) into model-checkable TLA+ between
; `\* BEGIN TRANSLATION` and `\* END TRANSLATION` markers.
; =============================================================================

; === BEGIN IRON_TLA_ABI_TYPES ===
%Arena     = type { ptr, i64, i64 }
%Buf       = type { ptr, i64, i64 }
; === END IRON_TLA_ABI_TYPES ===

; Variable descriptor: { name_ptr, name_len, init_ptr, init_len, is_in }
%PcalVar   = type { ptr, i64, ptr, i64, i32 }

; Label block: { name_ptr, name_len, body_ptr, body_len, assigns_mask, sets_pc }
%PcalBlock = type { ptr, i64, ptr, i64, i64, i32 }

; Transpiler state
; 0: src (ptr)
; 1: len (i64)
; 2: pos (i64)
; 3: is_fair (i32)
; 4: num_vars (i32)
; 5: vars ([32 x %PcalVar])
; 6: def_ptr (ptr)
; 7: def_len (i64)
; 8: num_blocks (i32)
; 9: blocks ([64 x %PcalBlock])
; 10: arena (ptr)
%PcalState = type { ptr, i64, i64, i32, i32, [32 x %PcalVar], ptr, i64, i32, [64 x %PcalBlock], ptr }

; Runtime declarations
declare ptr  @arena_alloc(ptr, i64)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i64  @rt_strlen(ptr)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_nl(i32)

; Keyword & template strings
@.k_fair      = private unnamed_addr constant [6 x i8]  c"--fair"
@.k_algo      = private unnamed_addr constant [11 x i8] c"--algorithm"
@.k_algo2     = private unnamed_addr constant [9 x i8]  c"algorithm"
@.k_var       = private unnamed_addr constant [8 x i8]  c"variable"
@.k_vars      = private unnamed_addr constant [9 x i8]  c"variables"
@.k_define    = private unnamed_addr constant [6 x i8]  c"define"
@.k_begin     = private unnamed_addr constant [5 x i8]  c"begin"
@.k_end       = private unnamed_addr constant [3 x i8]  c"end"
@.k_if        = private unnamed_addr constant [2 x i8]  c"if"
@.k_then      = private unnamed_addr constant [4 x i8]  c"then"
@.k_elsif     = private unnamed_addr constant [5 x i8]  c"elsif"
@.k_else      = private unnamed_addr constant [4 x i8]  c"else"
@.k_while     = private unnamed_addr constant [5 x i8]  c"while"
@.k_do        = private unnamed_addr constant [2 x i8]  c"do"
@.k_either    = private unnamed_addr constant [6 x i8]  c"either"
@.k_or        = private unnamed_addr constant [2 x i8]  c"or"
@.k_with      = private unnamed_addr constant [4 x i8]  c"with"
@.k_await     = private unnamed_addr constant [5 x i8]  c"await"
@.k_when      = private unnamed_addr constant [4 x i8]  c"when"
@.k_skip      = private unnamed_addr constant [4 x i8]  c"skip"
@.k_assert    = private unnamed_addr constant [6 x i8]  c"assert"
@.k_print     = private unnamed_addr constant [5 x i8]  c"print"
@.k_goto      = private unnamed_addr constant [4 x i8]  c"goto"
@.k_in        = private unnamed_addr constant [3 x i8]  c"\5Cin"

@.m_begin     = private unnamed_addr constant [20 x i8] c"\5C* BEGIN TRANSLATION"
@.m_end       = private unnamed_addr constant [18 x i8] c"\5C* END TRANSLATION"
@.s_lbl1      = private unnamed_addr constant [5 x i8]  c"Lbl_1"
@.s_done      = private unnamed_addr constant [4 x i8]  c"Done"

@.t_btrans    = private unnamed_addr constant [22 x i8] c"\5C* BEGIN TRANSLATION\0A\00"
@.t_etrans    = private unnamed_addr constant [21 x i8] c"\0A\5C* END TRANSLATION\0A\00"
@.t_vars_kw   = private unnamed_addr constant [11 x i8] c"VARIABLES \00"
@.t_comma     = private unnamed_addr constant [3 x i8]  c", \00"
@.t_pc        = private unnamed_addr constant [3 x i8]  c"pc\00"
@.t_nl        = private unnamed_addr constant [2 x i8]  c"\0A\00"
@.t_nl2       = private unnamed_addr constant [3 x i8]  c"\0A\0A\00"
@.t_vars_def  = private unnamed_addr constant [12 x i8] c"vars == << \00"
@.t_rangle    = private unnamed_addr constant [5 x i8]  c" >>\0A\00"
@.t_init_hdr  = private unnamed_addr constant [13 x i8] c"\0AInit == \0A\00\00\00"
@.t_conj      = private unnamed_addr constant [12 x i8] c"        /\5C \00"
@.t_eq        = private unnamed_addr constant [4 x i8]  c" = \00"
@.t_in_op     = private unnamed_addr constant [6 x i8]  c" \5Cin \00"
@.t_pc_eq_q   = private unnamed_addr constant [18 x i8] c"        /\5C pc = \22\00"
@.t_quote_nl  = private unnamed_addr constant [3 x i8]  c"\22\0A\00"
@.t_def_eq    = private unnamed_addr constant [14 x i8] c" == /\5C pc = \22\00"
@.t_pcp_eq    = private unnamed_addr constant [19 x i8] c"        /\5C pc' = \22\00"
@.t_unch_one  = private unnamed_addr constant [22 x i8] c"        /\5C UNCHANGED \00"
@.t_unch_tup  = private unnamed_addr constant [25 x i8] c"        /\5C UNCHANGED << \00"
@.t_term      = private unnamed_addr constant [48 x i8] c"\0ATerminating == pc = \22Done\22 /\5C UNCHANGED vars\0A\0A\00"
@.t_next      = private unnamed_addr constant [9 x i8]  c"Next == \00"
@.t_disj      = private unnamed_addr constant [5 x i8]  c" \5C/ \00"
@.t_term_nm   = private unnamed_addr constant [13 x i8] c"Terminating\0A\00"
@.t_spec      = private unnamed_addr constant [31 x i8] c"\0ASpec == Init /\5C [][Next]_vars\00"
@.t_fair_wf   = private unnamed_addr constant [19 x i8] c" /\5C WF_vars(Next)\0A\00"
@.t_term_prop = private unnamed_addr constant [33 x i8] c"\0ATermination == <>(pc = \22Done\22)\0A\00"
@.t_prime_eq  = private unnamed_addr constant [5 x i8]  c"' = \00"
@.t_true      = private unnamed_addr constant [6 x i8]  c"TRUE\0A\00"
@.t_lp        = private unnamed_addr constant [2 x i8]  c"(\00"
@.t_rp_nl     = private unnamed_addr constant [3 x i8]  c")\0A\00"
@.t_assert1   = private unnamed_addr constant [8 x i8]  c"Assert(\00"
@.t_assert2   = private unnamed_addr constant [28 x i8] c", \22Failure of assertion.\22)\0A\00"
@.t_print1    = private unnamed_addr constant [8 x i8]  c"PrintT(\00"
@.t_if1       = private unnamed_addr constant [4 x i8]  c"IF \00"
@.t_then1     = private unnamed_addr constant [7 x i8]  c" THEN \00"
@.t_else1     = private unnamed_addr constant [7 x i8]  c" ELSE \00"
@.t_ex1       = private unnamed_addr constant [4 x i8]  c"\5CE \00"
@.t_col1      = private unnamed_addr constant [4 x i8]  c" : \00"
@.t_pc_eq_s   = private unnamed_addr constant [8 x i8]  c"pc' = \22\00"
@.t_and_sp    = private unnamed_addr constant [5 x i8]  c" /\5C \00"
@.t_q         = private unnamed_addr constant [2 x i8]  c"\22\00"
@.t_unch_sp   = private unnamed_addr constant [11 x i8] c"UNCHANGED \00"
@.t_unch_all  = private unnamed_addr constant [14 x i8] c"UNCHANGED << \00"
@.t_rangle2   = private unnamed_addr constant [4 x i8]  c" >>\00"
@.t_true_s    = private unnamed_addr constant [5 x i8]  c"TRUE\00"
@.t_rp        = private unnamed_addr constant [2 x i8]  c")\00"

@.err_no_pcal = private unnamed_addr constant [39 x i8] c"PlusCal error: no --algorithm found\0A\00\00\00"
@.err_open    = private unnamed_addr constant [34 x i8] c"PlusCal error: cannot write file\0A\00"

; -----------------------------------------------------------------------------
; Buffer & character helpers
; -----------------------------------------------------------------------------
define private void @pc_puts(ptr %buf, ptr %s, i64 %n) #0 {
entry:
  %pos = icmp sgt i64 %n, 0
  br i1 %pos, label %do_p, label %done
do_p:
  call i32 @buf_push_bytes(ptr %buf, ptr %s, i64 %n)
  br label %done
done:
  ret void
}

define private void @pc_cstr(ptr %buf, ptr %s) #0 {
entry:
  %n = call i64 @rt_strlen(ptr %s)
  call void @pc_puts(ptr %buf, ptr %s, i64 %n)
  ret void
}

define private i1 @pc_is_ws(i8 %c) #0 {
entry:
  %s = icmp eq i8 %c, 32
  %t = icmp eq i8 %c, 9
  %n = icmp eq i8 %c, 10
  %r = icmp eq i8 %c, 13
  %a = or i1 %s, %t
  %b = or i1 %n, %r
  %res = or i1 %a, %b
  ret i1 %res
}

define private i1 @pc_is_idchar(i8 %c) #0 {
entry:
  %a1 = icmp uge i8 %c, 65
  %a2 = icmp ule i8 %c, 90
  %u  = and i1 %a1, %a2
  %b1 = icmp uge i8 %c, 97
  %b2 = icmp ule i8 %c, 122
  %l  = and i1 %b1, %b2
  %d1 = icmp uge i8 %c, 48
  %d2 = icmp ule i8 %c, 57
  %d  = and i1 %d1, %d2
  %us = icmp eq i8 %c, 95
  %ul = or i1 %u, %l
  %du = or i1 %d, %us
  %res = or i1 %ul, %du
  ret i1 %res
}

define private i8 @pc_peek(ptr %st, i64 %off) #0 {
entry:
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %pos = load i64, ptr %p_pos, align 8
  %len = load i64, ptr %p_len, align 8
  %idx = add i64 %pos, %off
  %oob = icmp sge i64 %idx, %len
  br i1 %oob, label %z, label %ld
z:
  ret i8 0
ld:
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %src = load ptr, ptr %p_src, align 8
  %pc = getelementptr inbounds i8, ptr %src, i64 %idx
  %c = load i8, ptr %pc, align 1
  ret i8 %c
}

define private void @pc_skip_ws(ptr %st) #0 {
entry:
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  br label %loop
loop:
  %pos = load i64, ptr %p_pos, align 8
  %eof = icmp sge i64 %pos, %len
  br i1 %eof, label %done, label %chk
chk:
  %c = call i8 @pc_peek(ptr %st, i64 0)
  %ws = call i1 @pc_is_ws(i8 %c)
  br i1 %ws, label %adv, label %chk_cmt
adv:
  %np = add i64 %pos, 1
  store i64 %np, ptr %p_pos, align 8
  br label %loop
chk_cmt:
  ; Skip \* line comments inside PlusCal
  %is_bs = icmp eq i8 %c, 92
  br i1 %is_bs, label %chk_st, label %done
chk_st:
  %c1 = call i8 @pc_peek(ptr %st, i64 1)
  %is_st = icmp eq i8 %c1, 42
  br i1 %is_st, label %eat_line, label %done
eat_line:
  %p2 = load i64, ptr %p_pos, align 8
  %eof2 = icmp sge i64 %p2, %len
  br i1 %eof2, label %done, label %el_chk
el_chk:
  %lc = call i8 @pc_peek(ptr %st, i64 0)
  %nl = icmp eq i8 %lc, 10
  %p2n = add i64 %p2, 1
  store i64 %p2n, ptr %p_pos, align 8
  br i1 %nl, label %loop, label %eat_line
done:
  ret void
}

; Check if current pos matches word %w[%wlen] followed by non-idchar
define private i1 @pc_match_kw(ptr %st, ptr %w, i64 %wlen) #0 {
entry:
  call void @pc_skip_ws(ptr %st)
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %src = load ptr, ptr %p_src, align 8
  %len = load i64, ptr %p_len, align 8
  %pos = load i64, ptr %p_pos, align 8
  %rem = sub i64 %len, %pos
  %ok_len = icmp sge i64 %rem, %wlen
  br i1 %ok_len, label %cmp, label %no
cmp:
  %ptr = getelementptr inbounds i8, ptr %src, i64 %pos
  %eq = call i1 @rt_streq(ptr %ptr, i64 %wlen, ptr %w, i64 %wlen)
  br i1 %eq, label %chk_end, label %no
chk_end:
  %after = call i8 @pc_peek(ptr %st, i64 %wlen)
  %is_id = call i1 @pc_is_idchar(i8 %after)
  %not_id = xor i1 %is_id, true
  ret i1 %not_id
no:
  ret i1 false
}

define private i1 @pc_eat_kw(ptr %st, ptr %w, i64 %wlen) #0 {
entry:
  %m = call i1 @pc_match_kw(ptr %st, ptr %w, i64 %wlen)
  br i1 %m, label %yes, label %no
yes:
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %pos = load i64, ptr %p_pos, align 8
  %np = add i64 %pos, %wlen
  store i64 %np, ptr %p_pos, align 8
  ret i1 true
no:
  ret i1 false
}

; Read an identifier into (*out_ptr, *out_len). Returns 1 if read, 0 otherwise.
define private i1 @pc_read_ident(ptr %st, ptr %out_ptr, ptr %out_len) #0 {
entry:
  call void @pc_skip_ws(ptr %st)
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %src = load ptr, ptr %p_src, align 8
  %start = load i64, ptr %p_pos, align 8
  %c0 = call i8 @pc_peek(ptr %st, i64 0)
  %ok0 = call i1 @pc_is_idchar(i8 %c0)
  br i1 %ok0, label %loop, label %fail
loop:
  %c = call i8 @pc_peek(ptr %st, i64 0)
  %ok = call i1 @pc_is_idchar(i8 %c)
  br i1 %ok, label %step, label %done
step:
  %p = load i64, ptr %p_pos, align 8
  %pn = add i64 %p, 1
  store i64 %pn, ptr %p_pos, align 8
  br label %loop
done:
  %end = load i64, ptr %p_pos, align 8
  %n = sub i64 %end, %start
  %ptr = getelementptr inbounds i8, ptr %src, i64 %start
  store ptr %ptr, ptr %out_ptr, align 8
  store i64 %n, ptr %out_len, align 8
  ret i1 true
fail:
  store ptr null, ptr %out_ptr, align 8
  store i64 0, ptr %out_len, align 8
  ret i1 false
}

; Find variable index by name in %PcalState. Returns 0..num_vars-1 or -1.
define private i32 @pc_find_var(ptr %st, ptr %name, i64 %nlen) #0 {
entry:
  %p_nv = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %in, %next ]
  %done = icmp sge i32 %i, %nv
  br i1 %done, label %nf, label %chk
chk:
  %i64 = sext i32 %i to i64
  %pp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %i64, i32 0
  %pl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %i64, i32 1
  %vp = load ptr, ptr %pp, align 8
  %vl = load i64, ptr %pl, align 8
  %eq = call i1 @rt_streq(ptr %vp, i64 %vl, ptr %name, i64 %nlen)
  br i1 %eq, label %found, label %next
found:
  ret i32 %i
next:
  %in = add i32 %i, 1
  br label %loop
nf:
  ret i32 -1
}

; Read raw TLA+ expression until delimiter (';' or stop_kw), balancing (), [], {}, <<>>
; stop_mode: 0 = stop at ';', 1 = stop at 'then', 2 = stop at 'do', 3 = stop at ',' or ';'
define private void @pc_read_expr(ptr %st, i32 %stop_mode, ptr %out_ptr, ptr %out_len) #0 {
entry:
  call void @pc_skip_ws(ptr %st)
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %src = load ptr, ptr %p_src, align 8
  %len = load i64, ptr %p_len, align 8
  %start = load i64, ptr %p_pos, align 8
  br label %loop

loop:
  %depth = phi i32 [ 0, %entry ], [ %d_next, %step ]
  %pos = load i64, ptr %p_pos, align 8
  %eof = icmp sge i64 %pos, %len
  br i1 %eof, label %finish, label %chk_zero

chk_zero:
  %at0 = icmp eq i32 %depth, 0
  br i1 %at0, label %chk_stop, label %chk_delim

chk_stop:
  %c0 = call i8 @pc_peek(ptr %st, i64 0)
  %c1 = call i8 @pc_peek(ptr %st, i64 1)
  ; Stop at '*)'
  %is_st = icmp eq i8 %c0, 42
  %is_rp = icmp eq i8 %c1, 41
  %is_endc = and i1 %is_st, %is_rp
  br i1 %is_endc, label %finish, label %sm_switch

sm_switch:
  switch i32 %stop_mode, label %chk_delim [
    i32 0, label %sm_semi
    i32 1, label %sm_then
    i32 2, label %sm_do
    i32 3, label %sm_var
  ]

sm_semi:
  %is_sc = icmp eq i8 %c0, 59 ; ';'
  br i1 %is_sc, label %finish, label %chk_kw_end
chk_kw_end:
  ; Also stop before 'else', 'elsif', 'or', 'end' if semicolon was omitted
  %kw_e = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_end, i64 3)
  %kw_l = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_else, i64 4)
  %kw_i = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_elsif, i64 5)
  %kw_o = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_or, i64 2)
  %k1 = or i1 %kw_e, %kw_l
  %k2 = or i1 %kw_i, %kw_o
  %ks = or i1 %k1, %k2
  br i1 %ks, label %finish, label %chk_delim

sm_then:
  %kw_t = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_then, i64 4)
  br i1 %kw_t, label %finish, label %chk_delim

sm_do:
  %kw_d = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_do, i64 2)
  br i1 %kw_d, label %finish, label %chk_delim

sm_var:
  %is_cm = icmp eq i8 %c0, 44 ; ','
  %is_s2 = icmp eq i8 %c0, 59 ; ';'
  %vstop = or i1 %is_cm, %is_s2
  br i1 %vstop, label %finish, label %chk_delim

chk_delim:
  %cd = call i8 @pc_peek(ptr %st, i64 0)
  %is_o1 = icmp eq i8 %cd, 40  ; '('
  %is_o2 = icmp eq i8 %cd, 91  ; '['
  %is_o3 = icmp eq i8 %cd, 123 ; '{'
  %o12 = or i1 %is_o1, %is_o2
  %is_open = or i1 %o12, %is_o3
  br i1 %is_open, label %inc_d, label %chk_close
inc_d:
  %di = add i32 %depth, 1
  br label %step
chk_close:
  %is_c1 = icmp eq i8 %cd, 41  ; ')'
  %is_c2 = icmp eq i8 %cd, 93  ; ']'
  %is_c3 = icmp eq i8 %cd, 125 ; '}'
  %c12 = or i1 %is_c1, %is_c2
  %is_cls = or i1 %c12, %is_c3
  br i1 %is_cls, label %dec_d, label %keep_d
dec_d:
  %dd = sub i32 %depth, 1
  br label %step
keep_d:
  br label %step

step:
  %d_next = phi i32 [ %di, %inc_d ], [ %dd, %dec_d ], [ %depth, %keep_d ]
  %p_cur = load i64, ptr %p_pos, align 8
  %p_nxt = add i64 %p_cur, 1
  store i64 %p_nxt, ptr %p_pos, align 8
  br label %loop

finish:
  %end0 = load i64, ptr %p_pos, align 8
  ; Trim trailing whitespace
  br label %trim
trim:
  %end = phi i64 [ %end0, %finish ], [ %end_m1, %trim_step ]
  %gt = icmp sgt i64 %end, %start
  br i1 %gt, label %trim_chk, label %trim_done
trim_chk:
  %end_m1 = sub i64 %end, 1
  %tp = getelementptr inbounds i8, ptr %src, i64 %end_m1
  %tc = load i8, ptr %tp, align 1
  %tws = call i1 @pc_is_ws(i8 %tc)
  br i1 %tws, label %trim_step, label %trim_done
trim_step:
  br label %trim
trim_done:
  %n = sub i64 %end, %start
  %res_ptr = getelementptr inbounds i8, ptr %src, i64 %start
  store ptr %res_ptr, ptr %out_ptr, align 8
  store i64 %n, ptr %out_len, align 8
  ret void
}

define private i1 @pc_match_kw_noskip(ptr %st, ptr %w, i64 %wlen) #0 {
entry:
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %src = load ptr, ptr %p_src, align 8
  %len = load i64, ptr %p_len, align 8
  %pos = load i64, ptr %p_pos, align 8
  ; Check previous char is not an idchar
  %has_prev = icmp sgt i64 %pos, 0
  br i1 %has_prev, label %chk_prev, label %chk_rem
chk_prev:
  %pm1 = sub i64 %pos, 1
  %pp = getelementptr inbounds i8, ptr %src, i64 %pm1
  %pc = load i8, ptr %pp, align 1
  %pid = call i1 @pc_is_idchar(i8 %pc)
  br i1 %pid, label %no, label %chk_rem
chk_rem:
  %rem = sub i64 %len, %pos
  %ok_len = icmp sge i64 %rem, %wlen
  br i1 %ok_len, label %cmp, label %no
cmp:
  %ptr = getelementptr inbounds i8, ptr %src, i64 %pos
  %eq = call i1 @rt_streq(ptr %ptr, i64 %wlen, ptr %w, i64 %wlen)
  br i1 %eq, label %chk_end, label %no
chk_end:
  %after = call i8 @pc_peek(ptr %st, i64 %wlen)
  %is_id = call i1 @pc_is_idchar(i8 %after)
  %not_id = xor i1 %is_id, true
  ret i1 %not_id
no:
  ret i1 false
}

; Find substring %needle[%nlen] in %hay[%hlen] starting at %from. Returns index or -1.
define private i64 @pc_find_substr(ptr %hay, i64 %hlen, i64 %from, ptr %needle, i64 %nlen) #0 {
entry:
  %lim = sub i64 %hlen, %nlen
  br label %loop
loop:
  %i = phi i64 [ %from, %entry ], [ %in, %next ]
  %done = icmp sgt i64 %i, %lim
  br i1 %done, label %nf, label %cmp
cmp:
  %p = getelementptr inbounds i8, ptr %hay, i64 %i
  %eq = call i1 @rt_streq(ptr %p, i64 %nlen, ptr %needle, i64 %nlen)
  br i1 %eq, label %found, label %next
found:
  ret i64 %i
next:
  %in = add i64 %i, 1
  br label %loop
nf:
  ret i64 -1
}

; Emit `UNCHANGED << v1, v2 >>` (or `UNCHANGED v1`, or `TRUE` if mask covers all vars)
define private void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %assigned_mask) #0 {
entry:
  %p_nv = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  ; Count unassigned vars
  br label %cnt_loop
cnt_loop:
  %ci = phi i32 [ 0, %entry ], [ %cin, %cnt_next ]
  %ucnt = phi i32 [ 0, %entry ], [ %ucnt_n, %cnt_next ]
  %last_u = phi i32 [ -1, %entry ], [ %last_u_n, %cnt_next ]
  %cdone = icmp sge i32 %ci, %nv
  br i1 %cdone, label %cnt_done, label %cnt_chk
cnt_chk:
  %ci64 = zext i32 %ci to i64
  %bit = shl i64 1, %ci64
  %m = and i64 %assigned_mask, %bit
  %is_u = icmp eq i64 %m, 0
  %uc1 = add i32 %ucnt, 1
  %ucnt_n = select i1 %is_u, i32 %uc1, i32 %ucnt
  %last_u_n = select i1 %is_u, i32 %ci, i32 %last_u
  br label %cnt_next
cnt_next:
  %cin = add i32 %ci, 1
  br label %cnt_loop

cnt_done:
  %is0 = icmp eq i32 %ucnt, 0
  br i1 %is0, label %emit_true, label %chk_one
emit_true:
  call void @pc_cstr(ptr %buf, ptr @.t_true_s)
  ret void
chk_one:
  %is1 = icmp eq i32 %ucnt, 1
  br i1 %is1, label %emit_one, label %emit_tup
emit_one:
  %lu64 = sext i32 %last_u to i64
  %pp1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %lu64, i32 0
  %pl1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %lu64, i32 1
  %vp1 = load ptr, ptr %pp1, align 8
  %vl1 = load i64, ptr %pl1, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_unch_sp)
  call void @pc_puts(ptr %buf, ptr %vp1, i64 %vl1)
  ret void

emit_tup:
  call void @pc_cstr(ptr %buf, ptr @.t_unch_all)
  br label %el_loop
el_loop:
  %ei = phi i32 [ 0, %emit_tup ], [ %ein, %el_next ]
  %first = phi i1 [ true, %emit_tup ], [ %first_n, %el_next ]
  %edone = icmp sge i32 %ei, %nv
  br i1 %edone, label %el_done, label %el_chk
el_chk:
  %ei64 = zext i32 %ei to i64
  %ebit = shl i64 1, %ei64
  %em = and i64 %assigned_mask, %ebit
  %e_u = icmp eq i64 %em, 0
  br i1 %e_u, label %el_put, label %el_skip
el_put:
  br i1 %first, label %el_v, label %el_cm
el_cm:
  call void @pc_cstr(ptr %buf, ptr @.t_comma)
  br label %el_v
el_v:
  %epp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ei64, i32 0
  %epl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ei64, i32 1
  %evp = load ptr, ptr %epp, align 8
  %evl = load i64, ptr %epl, align 8
  call void @pc_puts(ptr %buf, ptr %evp, i64 %evl)
  br label %el_next
el_skip:
  br label %el_next
el_next:
  %first_n = phi i1 [ false, %el_v ], [ %first, %el_skip ]
  %ein = add i32 %ei, 1
  br label %el_loop
el_done:
  call void @pc_cstr(ptr %buf, ptr @.t_rangle2)
  ret void
}

; Check if current position is a label `Ident :` (NOT `:=`)
define private i1 @pc_is_label_here(ptr %st) #0 {
entry:
  call void @pc_skip_ws(ptr %st)
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %saved = load i64, ptr %p_pos, align 8
  %np = alloca ptr, align 8
  %nl = alloca i64, align 8
  %ok = call i1 @pc_read_ident(ptr %st, ptr %np, ptr %nl)
  br i1 %ok, label %chk_col, label %no
chk_col:
  call void @pc_skip_ws(ptr %st)
  %c0 = call i8 @pc_peek(ptr %st, i64 0)
  %c1 = call i8 @pc_peek(ptr %st, i64 1)
  %is_col = icmp eq i8 %c0, 58 ; ':'
  %not_eq = icmp ne i8 %c1, 61 ; not '='
  %res = and i1 %is_col, %not_eq
  store i64 %saved, ptr %p_pos, align 8
  ret i1 %res
no:
  store i64 %saved, ptr %p_pos, align 8
  ret i1 false
}

; Parse a sequence of statements until block/branch terminator, emitting inline TLA+ conjuncts
; into %buf, updating *%io_mask (assigned var bitmask) and *%io_sets_pc (1 if pc' was set).
; %cur_lbl_p/%cur_lbl_l/%next_lbl_p/%next_lbl_l used for `while` loops.
define private void @pc_parse_stmts(ptr %st, ptr %buf, ptr %io_mask, ptr %io_sets_pc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l) #0 {
entry:
  %first_p = alloca i32, align 4
  store i32 1, ptr %first_p, align 4
  br label %loop

loop:
  call void @pc_skip_ws(ptr %st)
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %pos = load i64, ptr %p_pos, align 8
  %len = load i64, ptr %p_len, align 8
  %eof = icmp sge i64 %pos, %len
  br i1 %eof, label %done, label %chk_stop

chk_stop:
  ; Stop at '*)' or 'end' or 'else' or 'elsif' or 'or' or a new label 'L:'
  %c0 = call i8 @pc_peek(ptr %st, i64 0)
  %c1 = call i8 @pc_peek(ptr %st, i64 1)
  %e1 = icmp eq i8 %c0, 42
  %e2 = icmp eq i8 %c1, 41
  %is_ec = and i1 %e1, %e2
  br i1 %is_ec, label %done, label %chk_semi

chk_semi:
  %is_sc = icmp eq i8 %c0, 59 ; stray ';'
  br i1 %is_sc, label %eat_sc, label %chk_kws
eat_sc:
  %ps1 = add i64 %pos, 1
  store i64 %ps1, ptr %p_pos, align 8
  br label %loop

chk_kws:
  %m_end = call i1 @pc_match_kw(ptr %st, ptr @.k_end, i64 3)
  %m_els = call i1 @pc_match_kw(ptr %st, ptr @.k_else, i64 4)
  %m_eli = call i1 @pc_match_kw(ptr %st, ptr @.k_elsif, i64 5)
  %m_or  = call i1 @pc_match_kw(ptr %st, ptr @.k_or, i64 2)
  %k12 = or i1 %m_end, %m_els
  %k34 = or i1 %m_eli, %m_or
  %kstop = or i1 %k12, %k34
  br i1 %kstop, label %done, label %chk_lbl

chk_lbl:
  %is_lbl = call i1 @pc_is_label_here(ptr %st)
  br i1 %is_lbl, label %done, label %emit_sep

emit_sep:
  %is_f = load i32, ptr %first_p, align 4
  %f0 = icmp eq i32 %is_f, 0
  br i1 %f0, label %put_and, label %clr_f
put_and:
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  br label %dispatch
clr_f:
  store i32 0, ptr %first_p, align 4
  br label %dispatch

dispatch:
  %e_skip = call i1 @pc_eat_kw(ptr %st, ptr @.k_skip, i64 4)
  br i1 %e_skip, label %s_skip, label %chk_await

s_skip:
  call void @pc_cstr(ptr %buf, ptr @.t_true_s)
  br label %loop

chk_await:
  %e_aw = call i1 @pc_eat_kw(ptr %st, ptr @.k_await, i64 5)
  %e_wh = call i1 @pc_eat_kw(ptr %st, ptr @.k_when, i64 4)
  %is_aw = or i1 %e_aw, %e_wh
  br i1 %is_aw, label %s_await, label %chk_assert

s_await:
  %ap = alloca ptr, align 8
  %al = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 0, ptr %ap, ptr %al)
  %a_ptr = load ptr, ptr %ap, align 8
  %a_len = load i64, ptr %al, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %a_ptr, i64 %a_len)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  br label %loop

chk_assert:
  %e_as = call i1 @pc_eat_kw(ptr %st, ptr @.k_assert, i64 6)
  br i1 %e_as, label %s_assert, label %chk_print

s_assert:
  %asp = alloca ptr, align 8
  %asl = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 0, ptr %asp, ptr %asl)
  %as_ptr = load ptr, ptr %asp, align 8
  %as_len = load i64, ptr %asl, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_assert1)
  call void @pc_puts(ptr %buf, ptr %as_ptr, i64 %as_len)
  call void @pc_cstr(ptr %buf, ptr @.t_assert2)
  br label %loop

chk_print:
  %e_pr = call i1 @pc_eat_kw(ptr %st, ptr @.k_print, i64 5)
  br i1 %e_pr, label %s_print, label %chk_goto

s_print:
  %prp = alloca ptr, align 8
  %prl = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 0, ptr %prp, ptr %prl)
  %pr_ptr = load ptr, ptr %prp, align 8
  %pr_len = load i64, ptr %prl, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_print1)
  call void @pc_puts(ptr %buf, ptr %pr_ptr, i64 %pr_len)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  br label %loop

chk_goto:
  %e_gt = call i1 @pc_eat_kw(ptr %st, ptr @.k_goto, i64 4)
  br i1 %e_gt, label %s_goto, label %chk_if

s_goto:
  %gp = alloca ptr, align 8
  %gl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %gp, ptr %gl)
  %g_ptr = load ptr, ptr %gp, align 8
  %g_len = load i64, ptr %gl, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_pc_eq_s)
  call void @pc_puts(ptr %buf, ptr %g_ptr, i64 %g_len)
  call void @pc_cstr(ptr %buf, ptr @.t_q)
  store i32 1, ptr %io_sets_pc, align 4
  br label %loop

chk_if:
  %e_if = call i1 @pc_eat_kw(ptr %st, ptr @.k_if, i64 2)
  br i1 %e_if, label %s_if, label %chk_while

s_if:
  call void @pc_parse_if(ptr %st, ptr %buf, ptr %io_mask, ptr %io_sets_pc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br label %loop

chk_while:
  %e_wl = call i1 @pc_eat_kw(ptr %st, ptr @.k_while, i64 5)
  br i1 %e_wl, label %s_while, label %chk_either

s_while:
  %wcp = alloca ptr, align 8
  %wcl = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 2, ptr %wcp, ptr %wcl) ; stop at 'do'
  call i1 @pc_eat_kw(ptr %st, ptr @.k_do, i64 2)
  %wc_ptr = load ptr, ptr %wcp, align 8
  %wc_len = load i64, ptr %wcl, align 8

  %wbody = alloca %Buf, align 8
  call i32 @buf_init(ptr %wbody, i64 256)
  %wmask = alloca i64, align 8
  %wspc  = alloca i32, align 4
  store i64 0, ptr %wmask, align 8
  store i32 0, ptr %wspc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %wbody, ptr %wmask, ptr %wspc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_while, i64 5)

  ; Emit: (IF (cond) THEN ((wbody) /\ UNCHANGED_nonw /\ pc' = "cur_lbl") ELSE (pc' = "next_lbl" /\ UNCHANGED_all))
  %wm = load i64, ptr %wmask, align 8
  %p_wbd = getelementptr inbounds %Buf, ptr %wbody, i32 0, i32 0
  %p_wbl = getelementptr inbounds %Buf, ptr %wbody, i32 0, i32 1
  %wbd = load ptr, ptr %p_wbd, align 8
  %wbl = load i64, ptr %p_wbl, align 8

  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_cstr(ptr %buf, ptr @.t_if1)
  call void @pc_puts(ptr %buf, ptr %wc_ptr, i64 %wc_len)
  call void @pc_cstr(ptr %buf, ptr @.t_then1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %wbd, i64 %wbl)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %wm)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_cstr(ptr %buf, ptr @.t_pc_eq_s)
  call void @pc_puts(ptr %buf, ptr %cur_lbl_p, i64 %cur_lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_q)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_else1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_cstr(ptr %buf, ptr @.t_pc_eq_s)
  call void @pc_puts(ptr %buf, ptr %next_lbl_p, i64 %next_lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_q)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 0)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)

  call void @buf_free(ptr %wbody)
  ; All vars handled inside the IF/ELSE branches
  store i64 -1, ptr %io_mask, align 8
  store i32 1, ptr %io_sets_pc, align 4
  br label %loop

chk_either:
  %e_ei = call i1 @pc_eat_kw(ptr %st, ptr @.k_either, i64 6)
  br i1 %e_ei, label %s_either, label %chk_with

s_either:
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  %efirst = alloca i32, align 4
  store i32 1, ptr %efirst, align 4
  br label %ei_loop
ei_loop:
  %efv = load i32, ptr %efirst, align 4
  %ef0 = icmp eq i32 %efv, 0
  br i1 %ef0, label %ei_or_sep, label %ei_clr
ei_or_sep:
  call void @pc_cstr(ptr %buf, ptr @.t_disj)
  br label %ei_branch
ei_clr:
  store i32 0, ptr %efirst, align 4
  br label %ei_branch
ei_branch:
  %ebuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ebuf, i64 128)
  %emask = alloca i64, align 8
  %espc  = alloca i32, align 4
  store i64 0, ptr %emask, align 8
  store i32 0, ptr %espc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %ebuf, ptr %emask, ptr %espc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  %p_ebd = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 0
  %p_ebl = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 1
  %ebd = load ptr, ptr %p_ebd, align 8
  %ebl = load i64, ptr %p_ebl, align 8
  %emv = load i64, ptr %emask, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %ebd, i64 %ebl)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %emv)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @buf_free(ptr %ebuf)
  %more_or = call i1 @pc_eat_kw(ptr %st, ptr @.k_or, i64 2)
  br i1 %more_or, label %ei_loop, label %ei_end
ei_end:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_either, i64 6)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  store i64 -1, ptr %io_mask, align 8
  br label %loop

chk_with:
  %e_wi = call i1 @pc_eat_kw(ptr %st, ptr @.k_with, i64 4)
  br i1 %e_wi, label %s_with, label %s_assign

s_with:
  %wvp = alloca ptr, align 8
  %wvl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %wvp, ptr %wvl)
  call void @pc_skip_ws(ptr %st)
  ; eat '\in' or '='
  %is_win = call i1 @pc_eat_kw(ptr %st, ptr @.k_in, i64 3)
  br i1 %is_win, label %w_dom, label %w_eat_eq
w_eat_eq:
  %wp0 = load i64, ptr %p_pos, align 8
  %wp1 = add i64 %wp0, 1
  store i64 %wp1, ptr %p_pos, align 8
  br label %w_dom
w_dom:
  %wdp = alloca ptr, align 8
  %wdl = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 2, ptr %wdp, ptr %wdl) ; stop at 'do'
  call i1 @pc_eat_kw(ptr %st, ptr @.k_do, i64 2)
  %wv_ptr = load ptr, ptr %wvp, align 8
  %wv_len = load i64, ptr %wvl, align 8
  %wd_ptr = load ptr, ptr %wdp, align 8
  %wd_len = load i64, ptr %wdl, align 8
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_cstr(ptr %buf, ptr @.t_ex1)
  call void @pc_puts(ptr %buf, ptr %wv_ptr, i64 %wv_len)
  call void @pc_cstr(ptr %buf, ptr @.t_in_op)
  call void @pc_puts(ptr %buf, ptr %wd_ptr, i64 %wd_len)
  call void @pc_cstr(ptr %buf, ptr @.t_col1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_parse_stmts(ptr %st, ptr %buf, ptr %io_mask, ptr %io_sets_pc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_with, i64 4)
  br label %loop

s_assign:
  ; Assignment: `var := expr;`
  %vp = alloca ptr, align 8
  %vl = alloca i64, align 8
  %ok_v = call i1 @pc_read_ident(ptr %st, ptr %vp, ptr %vl)
  br i1 %ok_v, label %as_col, label %done
as_col:
  call void @pc_skip_ws(ptr %st)
  %ac0 = call i8 @pc_peek(ptr %st, i64 0)
  %ac1 = call i8 @pc_peek(ptr %st, i64 1)
  %is_as1 = icmp eq i8 %ac0, 58 ; ':'
  %is_as2 = icmp eq i8 %ac1, 61 ; '='
  %is_as  = and i1 %is_as1, %is_as2
  br i1 %is_as, label %as_rhs, label %done
as_rhs:
  %ap0 = load i64, ptr %p_pos, align 8
  %ap2 = add i64 %ap0, 2
  store i64 %ap2, ptr %p_pos, align 8
  %ep = alloca ptr, align 8
  %el = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 0, ptr %ep, ptr %el)
  %v_ptr = load ptr, ptr %vp, align 8
  %v_len = load i64, ptr %vl, align 8
  %e_ptr = load ptr, ptr %ep, align 8
  %e_len = load i64, ptr %el, align 8
  call void @pc_puts(ptr %buf, ptr %v_ptr, i64 %v_len)
  call void @pc_cstr(ptr %buf, ptr @.t_prime_eq)
  call void @pc_puts(ptr %buf, ptr %e_ptr, i64 %e_len)
  %vidx = call i32 @pc_find_var(ptr %st, ptr %v_ptr, i64 %v_len)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %mark_v, label %loop
mark_v:
  %vi64 = zext i32 %vidx to i64
  %vbit = shl i64 1, %vi64
  %om = load i64, ptr %io_mask, align 8
  %nm = or i64 %om, %vbit
  store i64 %nm, ptr %io_mask, align 8
  br label %loop

done:
  %was_empty = load i32, ptr %first_p, align 4
  %is_e = icmp ne i32 %was_empty, 0
  br i1 %is_e, label %emit_emp_true, label %ret_d
emit_emp_true:
  call void @pc_cstr(ptr %buf, ptr @.t_true_s)
  br label %ret_d
ret_d:
  ret void
}

; Parse `if cond then ... [elsif cond then ...] [else ...] end if`
define private void @pc_parse_if(ptr %st, ptr %buf, ptr %io_mask, ptr %io_sets_pc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l) #0 {
entry:
  %cp = alloca ptr, align 8
  %cl = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 1, ptr %cp, ptr %cl) ; stop at 'then'
  call i1 @pc_eat_kw(ptr %st, ptr @.k_then, i64 4)
  %c_ptr = load ptr, ptr %cp, align 8
  %c_len = load i64, ptr %cl, align 8

  %tbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %tbuf, i64 128)
  %tmask = alloca i64, align 8
  %tspc  = alloca i32, align 4
  store i64 0, ptr %tmask, align 8
  store i32 0, ptr %tspc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %tbuf, ptr %tmask, ptr %tspc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)

  %ebuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ebuf, i64 128)
  %emask = alloca i64, align 8
  %espc  = alloca i32, align 4
  store i64 0, ptr %emask, align 8
  store i32 0, ptr %espc, align 4

  %is_elsif = call i1 @pc_eat_kw(ptr %st, ptr @.k_elsif, i64 5)
  br i1 %is_elsif, label %do_elsif, label %chk_else

do_elsif:
  call void @pc_parse_if(ptr %st, ptr %ebuf, ptr %emask, ptr %espc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br label %emit

chk_else:
  %is_else = call i1 @pc_eat_kw(ptr %st, ptr @.k_else, i64 4)
  br i1 %is_else, label %do_else, label %no_else
do_else:
  call void @pc_parse_stmts(ptr %st, ptr %ebuf, ptr %emask, ptr %espc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br label %eat_end_if
no_else:
  call void @pc_cstr(ptr %ebuf, ptr @.t_true_s)
  br label %eat_end_if
eat_end_if:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_if, i64 2)
  br label %emit

emit:
  %tm = load i64, ptr %tmask, align 8
  %em = load i64, ptr %emask, align 8
  %p_td = getelementptr inbounds %Buf, ptr %tbuf, i32 0, i32 0
  %p_tl = getelementptr inbounds %Buf, ptr %tbuf, i32 0, i32 1
  %td = load ptr, ptr %p_td, align 8
  %tl = load i64, ptr %p_tl, align 8
  %p_ed = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 0
  %p_el = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 1
  %ed = load ptr, ptr %p_ed, align 8
  %el = load i64, ptr %p_el, align 8

  ; Unify branch masks: emit UNCHANGED for vars assigned in one branch but not the other
  %both = or i64 %tm, %em
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_cstr(ptr %buf, ptr @.t_if1)
  call void @pc_puts(ptr %buf, ptr %c_ptr, i64 %c_len)
  call void @pc_cstr(ptr %buf, ptr @.t_then1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %td, i64 %tl)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %tm)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_else1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %ed, i64 %el)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %em)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)

  call void @buf_free(ptr %tbuf)
  call void @buf_free(ptr %ebuf)
  store i64 -1, ptr %io_mask, align 8
  ret void
}

; =============================================================================
; Exported: @pcal_transpile(ptr %arena, ptr %src, i64 %len, ptr %out_path) -> i32
; Returns 0 on success, 1 on error.
; =============================================================================
define i32 @pcal_transpile(ptr %arena, ptr %src, i64 %len, ptr %out_path) #0 {
entry:
  %st = alloca %PcalState, align 8
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %p_fr  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 3
  %p_nv  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 4
  %p_dp  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 6
  %p_dl  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 7
  %p_nb  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 8
  %p_ar  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 10

  store ptr %src, ptr %p_src, align 8
  store i64 %len, ptr %p_len, align 8
  store i64 0, ptr %p_pos, align 8
  store i32 0, ptr %p_fr, align 4
  store i32 0, ptr %p_nv, align 4
  store ptr null, ptr %p_dp, align 8
  store i64 0, ptr %p_dl, align 8
  store i32 0, ptr %p_nb, align 4
  store ptr %arena, ptr %p_ar, align 8

  ; 1. Locate `--fair algorithm` or `--algorithm`
  %fair_pos = call i64 @pc_find_substr(ptr %src, i64 %len, i64 0, ptr @.k_fair, i64 6)
  %has_fair = icmp sge i64 %fair_pos, 0
  br i1 %has_fair, label %set_fair, label %find_algo

set_fair:
  store i32 1, ptr %p_fr, align 4
  %f6 = add i64 %fair_pos, 6
  store i64 %f6, ptr %p_pos, align 8
  call i1 @pc_eat_kw(ptr %st, ptr @.k_algo2, i64 9)
  br label %after_hdr

find_algo:
  %algo_pos = call i64 @pc_find_substr(ptr %src, i64 %len, i64 0, ptr @.k_algo, i64 11)
  %has_algo = icmp sge i64 %algo_pos, 0
  br i1 %has_algo, label %set_algo, label %no_pcal

set_algo:
  %a11 = add i64 %algo_pos, 11
  store i64 %a11, ptr %p_pos, align 8
  br label %after_hdr

no_pcal:
  call void @io_write_cstr(i32 2, ptr @.err_no_pcal)
  ret i32 1

after_hdr:
  ; Skip algorithm name
  %anp = alloca ptr, align 8
  %anl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %anp, ptr %anl)

  ; 2. Optional `variables` / `variable` block
  %has_v1 = call i1 @pc_eat_kw(ptr %st, ptr @.k_vars, i64 9)
  %has_v2 = call i1 @pc_eat_kw(ptr %st, ptr @.k_var, i64 8)
  %has_vars = or i1 %has_v1, %has_v2
  br i1 %has_vars, label %var_loop, label %chk_define

var_loop:
  call void @pc_skip_ws(ptr %st)
  %is_def = call i1 @pc_match_kw(ptr %st, ptr @.k_define, i64 6)
  %is_beg = call i1 @pc_match_kw(ptr %st, ptr @.k_begin, i64 5)
  %vstop = or i1 %is_def, %is_beg
  br i1 %vstop, label %chk_define, label %read_var

read_var:
  %vn_p = alloca ptr, align 8
  %vn_l = alloca i64, align 8
  %ok_vn = call i1 @pc_read_ident(ptr %st, ptr %vn_p, ptr %vn_l)
  br i1 %ok_vn, label %var_op, label %chk_define
var_op:
  call void @pc_skip_ws(ptr %st)
  %is_vin = call i1 @pc_eat_kw(ptr %st, ptr @.k_in, i64 3)
  br i1 %is_vin, label %var_rhs, label %var_eq
var_eq:
  %vp0 = load i64, ptr %p_pos, align 8
  %vp1 = add i64 %vp0, 1
  store i64 %vp1, ptr %p_pos, align 8
  br label %var_rhs
var_rhs:
  %vin_flag = phi i32 [ 1, %var_op ], [ 0, %var_eq ]
  %vi_p = alloca ptr, align 8
  %vi_l = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 3, ptr %vi_p, ptr %vi_l)
  ; Eat ',' or ';'
  %vc = call i8 @pc_peek(ptr %st, i64 0)
  %v_cm = icmp eq i8 %vc, 44
  %v_sc = icmp eq i8 %vc, 59
  %v_sep = or i1 %v_cm, %v_sc
  br i1 %v_sep, label %eat_vsep, label %store_var
eat_vsep:
  %vs0 = load i64, ptr %p_pos, align 8
  %vs1 = add i64 %vs0, 1
  store i64 %vs1, ptr %p_pos, align 8
  br label %store_var
store_var:
  %nv = load i32, ptr %p_nv, align 4
  %vfull = icmp sge i32 %nv, 32
  br i1 %vfull, label %var_loop, label %do_st_var
do_st_var:
  %nv64 = sext i32 %nv to i64
  %vnp = load ptr, ptr %vn_p, align 8
  %vnl = load i64, ptr %vn_l, align 8
  %vip = load ptr, ptr %vi_p, align 8
  %vil = load i64, ptr %vi_l, align 8
  %s0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %nv64, i32 0
  %s1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %nv64, i32 1
  %s2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %nv64, i32 2
  %s3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %nv64, i32 3
  %s4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %nv64, i32 4
  store ptr %vnp, ptr %s0, align 8
  store i64 %vnl, ptr %s1, align 8
  store ptr %vip, ptr %s2, align 8
  store i64 %vil, ptr %s3, align 8
  store i32 %vin_flag, ptr %s4, align 4
  %nv1 = add i32 %nv, 1
  store i32 %nv1, ptr %p_nv, align 4
  br label %var_loop

chk_define:
  %has_def = call i1 @pc_eat_kw(ptr %st, ptr @.k_define, i64 6)
  br i1 %has_def, label %read_define, label %expect_begin
read_define:
  call void @pc_skip_ws(ptr %st)
  %d_start = load i64, ptr %p_pos, align 8
  br label %def_scan
def_scan:
  %dp_c = load i64, ptr %p_pos, align 8
  %deof = icmp sge i64 %dp_c, %len
  br i1 %deof, label %expect_begin, label %def_chk
def_chk:
  %is_ed = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_end, i64 3)
  br i1 %is_ed, label %def_done, label %def_step
def_step:
  %dp_n = add i64 %dp_c, 1
  store i64 %dp_n, ptr %p_pos, align 8
  br label %def_scan
def_done:
  %dlen = sub i64 %dp_c, %d_start
  %dptr = getelementptr inbounds i8, ptr %src, i64 %d_start
  store ptr %dptr, ptr %p_dp, align 8
  store i64 %dlen, ptr %p_dl, align 8
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_define, i64 6)
  call void @pc_skip_ws(ptr %st)
  %dsc = call i8 @pc_peek(ptr %st, i64 0)
  %is_dsc = icmp eq i8 %dsc, 59
  br i1 %is_dsc, label %eat_dsc, label %expect_begin
eat_dsc:
  %dp2 = load i64, ptr %p_pos, align 8
  %dp3 = add i64 %dp2, 1
  store i64 %dp3, ptr %p_pos, align 8
  br label %expect_begin

expect_begin:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_begin, i64 5)

  ; 3. Parse labeled blocks (first pass: collect labels + body buffers)
  ; We parse blocks sequentially; for `while` next_lbl, we peek or use "Done" if last
  br label %blk_loop

blk_loop:
  call void @pc_skip_ws(ptr %st)
  %b_end = call i1 @pc_match_kw(ptr %st, ptr @.k_end, i64 3)
  %bp_c = load i64, ptr %p_pos, align 8
  %beof = icmp sge i64 %bp_c, %len
  %bstop = or i1 %b_end, %beof
  br i1 %bstop, label %emit_tla, label %chk_blk_lbl

chk_blk_lbl:
  %has_lbl = call i1 @pc_is_label_here(ptr %st)
  br i1 %has_lbl, label %read_lbl, label %auto_lbl
read_lbl:
  %lp = alloca ptr, align 8
  %ll = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %lp, ptr %ll)
  call void @pc_skip_ws(ptr %st)
  %lpos0 = load i64, ptr %p_pos, align 8
  %lpos1 = add i64 %lpos0, 1 ; eat ':'
  store i64 %lpos1, ptr %p_pos, align 8
  %l_ptr_r = load ptr, ptr %lp, align 8
  %l_len_r = load i64, ptr %ll, align 8
  br label %parse_blk_body
auto_lbl:
  br label %parse_blk_body

parse_blk_body:
  %lbl_ptr = phi ptr [ %l_ptr_r, %read_lbl ], [ @.s_lbl1, %auto_lbl ]
  %lbl_len = phi i64 [ %l_len_r, %read_lbl ], [ 5, %auto_lbl ]

  %bbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %bbuf, i64 256)
  %bmask = alloca i64, align 8
  %bspc  = alloca i32, align 4
  store i64 0, ptr %bmask, align 8
  store i32 0, ptr %bspc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %bbuf, ptr %bmask, ptr %bspc, ptr %lbl_ptr, i64 %lbl_len, ptr @.s_done, i64 4)

  ; Copy body to arena
  %p_bbd = getelementptr inbounds %Buf, ptr %bbuf, i32 0, i32 0
  %p_bbl = getelementptr inbounds %Buf, ptr %bbuf, i32 0, i32 1
  %bbd = load ptr, ptr %p_bbd, align 8
  %bbl = load i64, ptr %p_bbl, align 8
  %acopy = call ptr @arena_alloc(ptr %arena, i64 %bbl)
  call ptr @rt_memcpy(ptr %acopy, ptr %bbd, i64 %bbl)
  call void @buf_free(ptr %bbuf)

  %nb = load i32, ptr %p_nb, align 4
  %bfull = icmp sge i32 %nb, 64
  br i1 %bfull, label %emit_tla, label %st_blk
st_blk:
  %nb64 = sext i32 %nb to i64
  %bm = load i64, ptr %bmask, align 8
  %bs = load i32, ptr %bspc, align 4
  %b0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 0
  %b1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 1
  %b2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 2
  %b3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 3
  %b4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 4
  %b5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 5
  store ptr %lbl_ptr, ptr %b0, align 8
  store i64 %lbl_len, ptr %b1, align 8
  store ptr %acopy,   ptr %b2, align 8
  store i64 %bbl,     ptr %b3, align 8
  store i64 %bm,      ptr %b4, align 8
  store i32 %bs,      ptr %b5, align 4
  %nb1 = add i32 %nb, 1
  store i32 %nb1, ptr %p_nb, align 4
  br label %blk_loop

  ; 4. Emit translated TLA+ into %tla_buf
emit_tla:
  %tla = alloca %Buf, align 8
  call i32 @buf_init(ptr %tla, i64 4096)
  call void @pc_cstr(ptr %tla, ptr @.t_btrans)

  ; VARIABLES v1, v2, pc
  call void @pc_cstr(ptr %tla, ptr @.t_vars_kw)
  %n_vars = load i32, ptr %p_nv, align 4
  br label %ev_loop
ev_loop:
  %evi = phi i32 [ 0, %emit_tla ], [ %evin, %ev_body ]
  %evd = icmp sge i32 %evi, %n_vars
  br i1 %evd, label %ev_pc, label %ev_body
ev_body:
  %evi64 = sext i32 %evi to i64
  %evp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %evi64, i32 0
  %evl_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %evi64, i32 1
  %evp = load ptr, ptr %evp_p, align 8
  %evl = load i64, ptr %evl_p, align 8
  call void @pc_puts(ptr %tla, ptr %evp, i64 %evl)
  call void @pc_cstr(ptr %tla, ptr @.t_comma)
  %evin = add i32 %evi, 1
  br label %ev_loop
ev_pc:
  call void @pc_cstr(ptr %tla, ptr @.t_pc)
  call void @pc_cstr(ptr %tla, ptr @.t_nl2)

  ; Optional define block
  %def_p = load ptr, ptr %p_dp, align 8
  %def_l = load i64, ptr %p_dl, align 8
  %has_def2 = icmp sgt i64 %def_l, 0
  br i1 %has_def2, label %emit_def, label %emit_vars_tup
emit_def:
  call void @pc_puts(ptr %tla, ptr %def_p, i64 %def_l)
  call void @pc_cstr(ptr %tla, ptr @.t_nl2)
  br label %emit_vars_tup

emit_vars_tup:
  ; vars == << v1, v2, pc >>
  call void @pc_cstr(ptr %tla, ptr @.t_vars_def)
  br label %vt_loop
vt_loop:
  %vti = phi i32 [ 0, %emit_vars_tup ], [ %vtin, %vt_body ]
  %vtd = icmp sge i32 %vti, %n_vars
  br i1 %vtd, label %vt_pc, label %vt_body
vt_body:
  %vti64 = sext i32 %vti to i64
  %vtp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %vti64, i32 0
  %vtl_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %vti64, i32 1
  %vtp = load ptr, ptr %vtp_p, align 8
  %vtl = load i64, ptr %vtl_p, align 8
  call void @pc_puts(ptr %tla, ptr %vtp, i64 %vtl)
  call void @pc_cstr(ptr %tla, ptr @.t_comma)
  %vtin = add i32 %vti, 1
  br label %vt_loop
vt_pc:
  call void @pc_cstr(ptr %tla, ptr @.t_pc)
  call void @pc_cstr(ptr %tla, ptr @.t_rangle)

  ; Init ==
  call void @pc_cstr(ptr %tla, ptr @.t_init_hdr)
  br label %in_loop
in_loop:
  %ini = phi i32 [ 0, %vt_pc ], [ %inin, %in_body ]
  %ind = icmp sge i32 %ini, %n_vars
  br i1 %ind, label %in_pc, label %in_body
in_body:
  %ini64 = sext i32 %ini to i64
  %inp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ini64, i32 0
  %inl_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ini64, i32 1
  %iip_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ini64, i32 2
  %iil_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ini64, i32 3
  %iflg_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %ini64, i32 4
  %inp = load ptr, ptr %inp_p, align 8
  %inl = load i64, ptr %inl_p, align 8
  %iip = load ptr, ptr %iip_p, align 8
  %iil = load i64, ptr %iil_p, align 8
  %iflg = load i32, ptr %iflg_p, align 4
  call void @pc_cstr(ptr %tla, ptr @.t_conj)
  call void @pc_puts(ptr %tla, ptr %inp, i64 %inl)
  %use_in = icmp ne i32 %iflg, 0
  %op_s = select i1 %use_in, ptr @.t_in_op, ptr @.t_eq
  call void @pc_cstr(ptr %tla, ptr %op_s)
  call void @pc_puts(ptr %tla, ptr %iip, i64 %iil)
  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  %inin = add i32 %ini, 1
  br label %in_loop
in_pc:
  %n_blks = load i32, ptr %p_nb, align 4
  %has_blks = icmp sgt i32 %n_blks, 0
  call void @pc_cstr(ptr %tla, ptr @.t_pc_eq_q)
  br i1 %has_blks, label %in_pc_first, label %in_pc_done
in_pc_first:
  %f0p_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 0, i32 0
  %f0l_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 0, i32 1
  %f0p = load ptr, ptr %f0p_p, align 8
  %f0l = load i64, ptr %f0l_p, align 8
  call void @pc_puts(ptr %tla, ptr %f0p, i64 %f0l)
  br label %in_pc_end
in_pc_done:
  call void @pc_puts(ptr %tla, ptr @.s_done, i64 4)
  br label %in_pc_end
in_pc_end:
  call void @pc_cstr(ptr %tla, ptr @.t_quote_nl)

  ; Emit each labeled action
  br label %ab_loop
ab_loop:
  %abi = phi i32 [ 0, %in_pc_end ], [ %abin, %ab_next ]
  %abd = icmp sge i32 %abi, %n_blks
  br i1 %abd, label %emit_next, label %ab_body
ab_body:
  %abi64 = sext i32 %abi to i64
  %blp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 0
  %bll_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 1
  %bbp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 2
  %bbl_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 3
  %bmk_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 4
  %bsp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 5
  %blp = load ptr, ptr %blp_p, align 8
  %bll = load i64, ptr %bll_p, align 8
  %bbp = load ptr, ptr %bbp_p, align 8
  %bbl2 = load i64, ptr %bbl_p, align 8
  %bmk = load i64, ptr %bmk_p, align 8
  %bsp = load i32, ptr %bsp_p, align 4

  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  call void @pc_puts(ptr %tla, ptr %blp, i64 %bll)
  call void @pc_cstr(ptr %tla, ptr @.t_def_eq)
  call void @pc_puts(ptr %tla, ptr %blp, i64 %bll)
  call void @pc_cstr(ptr %tla, ptr @.t_quote_nl)
  call void @pc_cstr(ptr %tla, ptr @.t_conj)
  call void @pc_puts(ptr %tla, ptr %bbp, i64 %bbl2)
  call void @pc_cstr(ptr %tla, ptr @.t_nl)

  ; Emit pc' = "<next>" if not already set by goto/while
  %need_pc = icmp eq i32 %bsp, 0
  br i1 %need_pc, label %ab_pc, label %ab_unch
ab_pc:
  call void @pc_cstr(ptr %tla, ptr @.t_pcp_eq)
  %nxt_i = add i32 %abi, 1
  %has_nxt = icmp slt i32 %nxt_i, %n_blks
  br i1 %has_nxt, label %ab_nxt_lbl, label %ab_nxt_done
ab_nxt_lbl:
  %nx64 = sext i32 %nxt_i to i64
  %nxp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nx64, i32 0
  %nxl_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nx64, i32 1
  %nxp = load ptr, ptr %nxp_p, align 8
  %nxl = load i64, ptr %nxl_p, align 8
  call void @pc_puts(ptr %tla, ptr %nxp, i64 %nxl)
  br label %ab_pc_end
ab_nxt_done:
  call void @pc_puts(ptr %tla, ptr @.s_done, i64 4)
  br label %ab_pc_end
ab_pc_end:
  call void @pc_cstr(ptr %tla, ptr @.t_quote_nl)
  br label %ab_unch

ab_unch:
  ; Emit UNCHANGED for unassigned vars if mask != -1
  %handled = icmp eq i64 %bmk, -1
  br i1 %handled, label %ab_next, label %ab_do_unch
ab_do_unch:
  call void @pc_cstr(ptr %tla, ptr @.t_conj)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %tla, i64 %bmk)
  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  br label %ab_next

ab_next:
  %abin = add i32 %abi, 1
  br label %ab_loop

emit_next:
  call void @pc_cstr(ptr %tla, ptr @.t_term)
  call void @pc_cstr(ptr %tla, ptr @.t_next)
  br label %nx_loop
nx_loop:
  %nxi = phi i32 [ 0, %emit_next ], [ %nxin, %nx_body ]
  %nxd = icmp sge i32 %nxi, %n_blks
  br i1 %nxd, label %nx_end, label %nx_body
nx_body:
  %nxi64 = sext i32 %nxi to i64
  %nlp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nxi64, i32 0
  %nll_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nxi64, i32 1
  %nlp = load ptr, ptr %nlp_p, align 8
  %nll = load i64, ptr %nll_p, align 8
  call void @pc_puts(ptr %tla, ptr %nlp, i64 %nll)
  call void @pc_cstr(ptr %tla, ptr @.t_disj)
  %nxin = add i32 %nxi, 1
  br label %nx_loop
nx_end:
  call void @pc_cstr(ptr %tla, ptr @.t_term_nm)
  call void @pc_cstr(ptr %tla, ptr @.t_spec)
  %is_f2 = load i32, ptr %p_fr, align 4
  %want_wf = icmp ne i32 %is_f2, 0
  br i1 %want_wf, label %emit_wf, label %emit_no_wf
emit_wf:
  call void @pc_cstr(ptr %tla, ptr @.t_fair_wf)
  br label %emit_term_p
emit_no_wf:
  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  br label %emit_term_p
emit_term_p:
  call void @pc_cstr(ptr %tla, ptr @.t_term_prop)
  call void @pc_cstr(ptr %tla, ptr @.t_etrans)

  ; 5. Splice into original source and write to %out_path
  %out = alloca %Buf, align 8
  call i32 @buf_init(ptr %out, i64 8192)
  %p_td = getelementptr inbounds %Buf, ptr %tla, i32 0, i32 0
  %p_tl = getelementptr inbounds %Buf, ptr %tla, i32 0, i32 1
  %td = load ptr, ptr %p_td, align 8
  %tl = load i64, ptr %p_tl, align 8

  %bm_pos = call i64 @pc_find_substr(ptr %src, i64 %len, i64 0, ptr @.m_begin, i64 20)
  %has_bm = icmp sge i64 %bm_pos, 0
  br i1 %has_bm, label %splice_markers, label %splice_footer

splice_markers:
  call void @pc_puts(ptr %out, ptr %src, i64 %bm_pos)
  call void @pc_puts(ptr %out, ptr %td, i64 %tl)
  %em_pos = call i64 @pc_find_substr(ptr %src, i64 %len, i64 %bm_pos, ptr @.m_end, i64 18)
  %has_em = icmp sge i64 %em_pos, 0
  br i1 %has_em, label %skip_em_line, label %write_out
skip_em_line:
  %em_s = add i64 %em_pos, 18
  br label %eml_loop
eml_loop:
  %ei = phi i64 [ %em_s, %skip_em_line ], [ %ein2, %eml_step ]
  %ee = icmp sge i64 %ei, %len
  br i1 %ee, label %write_out, label %eml_chk
eml_chk:
  %epc = getelementptr inbounds i8, ptr %src, i64 %ei
  %ec = load i8, ptr %epc, align 1
  %ein2 = add i64 %ei, 1
  %enl = icmp eq i8 %ec, 10
  br i1 %enl, label %append_tail, label %eml_step
eml_step:
  br label %eml_loop
append_tail:
  %tail_p = getelementptr inbounds i8, ptr %src, i64 %ein2
  %tail_l = sub i64 %len, %ein2
  call void @pc_puts(ptr %out, ptr %tail_p, i64 %tail_l)
  br label %write_out

splice_footer:
  ; Find '====' footer
  %eq4 = alloca [4 x i8], align 1
  store [4 x i8] c"====", ptr %eq4, align 1
  %ft_pos = call i64 @pc_find_substr(ptr %src, i64 %len, i64 0, ptr %eq4, i64 4)
  %has_ft = icmp sge i64 %ft_pos, 0
  br i1 %has_ft, label %ins_before_ft, label %append_end
ins_before_ft:
  call void @pc_puts(ptr %out, ptr %src, i64 %ft_pos)
  call void @pc_cstr(ptr %out, ptr @.t_nl)
  call void @pc_puts(ptr %out, ptr %td, i64 %tl)
  %ft_p = getelementptr inbounds i8, ptr %src, i64 %ft_pos
  %ft_l = sub i64 %len, %ft_pos
  call void @pc_puts(ptr %out, ptr %ft_p, i64 %ft_l)
  br label %write_out
append_end:
  call void @pc_puts(ptr %out, ptr %src, i64 %len)
  call void @pc_cstr(ptr %out, ptr @.t_nl)
  call void @pc_puts(ptr %out, ptr %td, i64 %tl)
  br label %write_out

write_out:
  call void @buf_free(ptr %tla)
  %fd = call i32 @sys_open(ptr %out_path, i32 1537, i32 420)
  %bad_fd = icmp slt i32 %fd, 0
  br i1 %bad_fd, label %err_w, label %w_init
w_init:
  %p_od = getelementptr inbounds %Buf, ptr %out, i32 0, i32 0
  %p_ol = getelementptr inbounds %Buf, ptr %out, i32 0, i32 1
  %od = load ptr, ptr %p_od, align 8
  %ol = load i64, ptr %p_ol, align 8
  br label %w_loop
w_loop:
  %woff = phi i64 [ 0, %w_init ], [ %woff_n, %w_step ]
  %wrem = sub i64 %ol, %woff
  %wdone = icmp sle i64 %wrem, 0
  br i1 %wdone, label %w_ok, label %w_call
w_call:
  %wptr = getelementptr inbounds i8, ptr %od, i64 %woff
  %nw = call i64 @sys_write(i32 %fd, ptr %wptr, i64 %wrem)
  %wbad = icmp sle i64 %nw, 0
  br i1 %wbad, label %w_fail, label %w_step
w_step:
  %woff_n = add i64 %woff, %nw
  br label %w_loop
w_ok:
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %out)
  ret i32 0
w_fail:
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %out)
  ret i32 1
err_w:
  call void @io_write_cstr(i32 2, ptr @.err_open)
  call void @buf_free(ptr %out)
  ret i32 1
}

attributes #0 = { "no-builtins" }
