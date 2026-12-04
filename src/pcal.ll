; =============================================================================
; IronTLA PlusCal-to-TLA+ Transpiler (src/pcal.ll) - Pure no_std LLVM IR
; =============================================================================
; Target-independent 64-bit LLVM IR (datalayout & triple come from runtime/sys_<target>.ll)
;
; Exports:
;   i32 @pcal_transpile(ptr %arena, ptr %src, i64 %len, ptr %out_path)
;
; Supports P-syntax AND C-syntax (`{ ... }`), single-process AND multi-process
; (`process (Name \in Set)` / `fair process (Name \in Set)` / `process Name = val`),
; `macro Name(p1, ...) begin ... end macro;` inline expansion, `define`, `variables`,
; `if/elsif/else`, `while`, `either/or`, `with x \in S do`, `await`, `skip`,
; `assert`, `print`, `goto`.
; =============================================================================

%Arena     = type { ptr, i64, i64 }
%Buf       = type { ptr, i64, i64 }

; Variable descriptor: { name_ptr, name_len, init_ptr, init_len, is_in }
%PcalVar   = type { ptr, i64, ptr, i64, i32 }

; Label block: { name_ptr, name_len, body_ptr, body_len, assigns_mask, sets_pc, proc_idx }
%PcalBlock = type { ptr, i64, ptr, i64, i64, i32, i32 }

; Process descriptor: { name_ptr, name_len, set_ptr, set_len, is_eq, is_fair, first_blk, num_blks }
%PcalProc  = type { ptr, i64, ptr, i64, i32, i32, i32, i32 }

; Macro descriptor: { name_ptr, name_len, num_params, param_ptrs, param_lens, body_ptr, body_len }
%PcalMacro = type { ptr, i64, i32, [8 x ptr], [8 x i64], ptr, i64 }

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
; 11: num_procs (i32)
; 12: procs ([16 x %PcalProc])
; 13: num_macros (i32)
; 14: macros ([16 x %PcalMacro])
; Procedure entry mapping: { proc_name_ptr, proc_name_len, entry_lbl_ptr, entry_lbl_len }
%PcalPrd   = type { ptr, i64, ptr, i64 }

; 15: cur_proc (i32)  ; -1 for single-process, >=0 for multi-process
; 16: main_first_blk (i32)
; 17: num_prds (i32)
; 18: prds ([8 x %PcalPrd])
%PcalState = type { ptr, i64, i64, i32, i32, [32 x %PcalVar], ptr, i64, i32, [64 x %PcalBlock], ptr, i32, [16 x %PcalProc], i32, [16 x %PcalMacro], i32, i32, i32, [8 x %PcalPrd] }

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

@.k_fair      = private unnamed_addr constant [6 x i8]  c"--fair"
@.k_fair_kw   = private unnamed_addr constant [4 x i8]  c"fair"
@.k_algo      = private unnamed_addr constant [11 x i8] c"--algorithm"
@.k_algo2     = private unnamed_addr constant [9 x i8]  c"algorithm"
@.k_var       = private unnamed_addr constant [8 x i8]  c"variable"
@.k_vars      = private unnamed_addr constant [9 x i8]  c"variables"
@.k_define    = private unnamed_addr constant [6 x i8]  c"define"
@.k_macro     = private unnamed_addr constant [5 x i8]  c"macro"
@.k_process   = private unnamed_addr constant [7 x i8]  c"process"
@.k_procedure = private unnamed_addr constant [9 x i8]  c"procedure"
@.k_call      = private unnamed_addr constant [4 x i8]  c"call"
@.k_return    = private unnamed_addr constant [6 x i8]  c"return"
@.s_stack     = private unnamed_addr constant [5 x i8]  c"stack"
@.s_empty_seq = private unnamed_addr constant [5 x i8]  c"<< >>"
@.t_call1     = private unnamed_addr constant [29 x i8] c"stack' = << [procedure |-> \22\00"
@.t_call2     = private unnamed_addr constant [12 x i8] c"\22, pc |-> \22\00"
@.t_call3     = private unnamed_addr constant [26 x i8] c"\22] >> \5Co stack /\5C pc' = \22\00"
@.t_ret_s     = private unnamed_addr constant [45 x i8] c"pc' = Head(stack).pc /\5C stack' = Tail(stack)\00"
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
@.t_init_hdr  = private unnamed_addr constant [11 x i8] c"\0AInit == \0A\00"
@.t_conj      = private unnamed_addr constant [12 x i8] c"        /\5C \00"
@.t_eq        = private unnamed_addr constant [4 x i8]  c" = \00"
@.t_in_op     = private unnamed_addr constant [6 x i8]  c" \5Cin \00"
@.t_pc_eq_q   = private unnamed_addr constant [18 x i8] c"        /\5C pc = \22\00"
@.t_quote_nl  = private unnamed_addr constant [3 x i8]  c"\22\0A\00"
@.t_def_eq    = private unnamed_addr constant [22 x i8] c" ==\0A        /\5C pc = \22\00"
@.t_pdef_eq   = private unnamed_addr constant [34 x i8] c"(self) ==\0A        /\5C pc[self] = \22\00"
@.t_pcp_eq    = private unnamed_addr constant [19 x i8] c"        /\5C pc' = \22\00"
@.t_ppcp_eq   = private unnamed_addr constant [40 x i8] c"        /\5C pc' = [pc EXCEPT ![self] = \22\00"
@.t_ppcp_end  = private unnamed_addr constant [4 x i8]  c"\22]\0A\00"
@.t_term      = private unnamed_addr constant [48 x i8] c"\0ATerminating == pc = \22Done\22 /\5C UNCHANGED vars\0A\0A\00"
@.t_mterm     = private unnamed_addr constant [78 x i8] c"\0ATerminating == (\5CA self \5Cin ProcSet : pc[self] = \22Done\22) /\5C UNCHANGED vars\0A\0A\00"
@.t_next      = private unnamed_addr constant [9 x i8]  c"Next == \00"
@.t_disj      = private unnamed_addr constant [5 x i8]  c" \5C/ \00"
@.t_term_nm   = private unnamed_addr constant [13 x i8] c"Terminating\0A\00"
@.t_spec      = private unnamed_addr constant [31 x i8] c"\0ASpec == Init /\5C [][Next]_vars\00"
@.t_fair_wf   = private unnamed_addr constant [19 x i8] c" /\5C WF_vars(Next)\0A\00"
@.t_term_prop = private unnamed_addr constant [33 x i8] c"\0ATermination == <>(pc = \22Done\22)\0A\00"
@.t_mterm_pr  = private unnamed_addr constant [61 x i8] c"\0ATermination == <>(\5CA self \5Cin ProcSet : pc[self] = \22Done\22)\0A\00"
@.t_prime_eq  = private unnamed_addr constant [5 x i8]  c"' = \00"
@.t_lp        = private unnamed_addr constant [2 x i8]  c"(\00"
@.t_rp        = private unnamed_addr constant [2 x i8]  c")\00"
@.t_lb        = private unnamed_addr constant [2 x i8]  c"{\00"
@.t_rb        = private unnamed_addr constant [2 x i8]  c"}\00"
@.t_assert1   = private unnamed_addr constant [8 x i8]  c"Assert(\00"
@.t_assert2   = private unnamed_addr constant [27 x i8] c", \22Failure of assertion.\22)\00"
@.t_print1    = private unnamed_addr constant [8 x i8]  c"PrintT(\00"
@.t_if1       = private unnamed_addr constant [4 x i8]  c"IF \00"
@.t_then1     = private unnamed_addr constant [7 x i8]  c" THEN \00"
@.t_else1     = private unnamed_addr constant [7 x i8]  c" ELSE \00"
@.t_ex1       = private unnamed_addr constant [4 x i8]  c"\5CE \00"
@.t_col1      = private unnamed_addr constant [4 x i8]  c" : \00"
@.t_pc_eq_s   = private unnamed_addr constant [8 x i8]  c"pc' = \22\00"
@.t_ppc_eq_s  = private unnamed_addr constant [29 x i8] c"pc' = [pc EXCEPT ![self] = \22\00"
@.t_qrb       = private unnamed_addr constant [3 x i8]  c"\22]\00"
@.t_and_sp    = private unnamed_addr constant [5 x i8]  c" /\5C \00"
@.t_q         = private unnamed_addr constant [2 x i8]  c"\22\00"
@.t_unch_sp   = private unnamed_addr constant [11 x i8] c"UNCHANGED \00"
@.t_unch_all  = private unnamed_addr constant [14 x i8] c"UNCHANGED << \00"
@.t_rangle2   = private unnamed_addr constant [4 x i8]  c" >>\00"
@.t_true_s    = private unnamed_addr constant [5 x i8]  c"TRUE\00"
@.t_procset   = private unnamed_addr constant [12 x i8] c"ProcSet == \00"
@.t_cup       = private unnamed_addr constant [7 x i8]  c" \5Ccup \00"
@.t_mpc_init1 = private unnamed_addr constant [39 x i8] c"        /\5C pc = [self \5Cin ProcSet |-> \00"
@.t_mpc_case  = private unnamed_addr constant [6 x i8]  c"CASE \00"
@.t_mpc_box   = private unnamed_addr constant [5 x i8]  c" [] \00"
@.t_mpc_sin   = private unnamed_addr constant [10 x i8] c"self \5Cin \00"
@.t_mpc_seq   = private unnamed_addr constant [8 x i8]  c"self = \00"
@.t_mpc_arr   = private unnamed_addr constant [6 x i8]  c" -> \22\00"
@.t_mpc_end   = private unnamed_addr constant [3 x i8]  c"]\0A\00"
@.t_self_call = private unnamed_addr constant [7 x i8]  c"(self)\00"
@.t_pdef_op   = private unnamed_addr constant [11 x i8] c"(self) == \00"
@.t_mnext1    = private unnamed_addr constant [14 x i8] c"(\5CE self \5Cin \00"
@.t_mnext_eq  = private unnamed_addr constant [2 x i8]  c"(\00"
@.t_mwf1      = private unnamed_addr constant [25 x i8] c"\0A        /\5C \5CA self \5Cin \00"
@.t_mwf2      = private unnamed_addr constant [12 x i8] c" : WF_vars(\00"
@.t_mwf_eq    = private unnamed_addr constant [21 x i8] c"\0A        /\5C WF_vars(\00"
@.t_msf2      = private unnamed_addr constant [12 x i8] c" : SF_vars(\00"
@.t_msf_eq    = private unnamed_addr constant [21 x i8] c"\0A        /\5C SF_vars(\00"

@.err_no_pcal = private unnamed_addr constant [37 x i8] c"PlusCal error: no --algorithm found\0A\00"
@.err_open    = private unnamed_addr constant [34 x i8] c"PlusCal error: cannot write file\0A\00"

; -----------------------------------------------------------------------------
; Buffer & scanner helpers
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

define private i1 @pc_eat_ch(ptr %st, i8 %ch) #0 {
entry:
  call void @pc_skip_ws(ptr %st)
  %c = call i8 @pc_peek(ptr %st, i64 0)
  %eq = icmp eq i8 %c, %ch
  br i1 %eq, label %yes, label %no
yes:
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %pos = load i64, ptr %p_pos, align 8
  %np = add i64 %pos, 1
  store i64 %np, ptr %p_pos, align 8
  ret i1 true
no:
  ret i1 false
}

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

define private i1 @pc_match_kw_noskip(ptr %st, ptr %w, i64 %wlen) #0 {
entry:
  %p_src = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %src = load ptr, ptr %p_src, align 8
  %len = load i64, ptr %p_len, align 8
  %pos = load i64, ptr %p_pos, align 8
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

define private i32 @pc_find_macro(ptr %st, ptr %name, i64 %nlen) #0 {
entry:
  %p_nm = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 13
  %nm = load i32, ptr %p_nm, align 4
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %in, %next ]
  %done = icmp sge i32 %i, %nm
  br i1 %done, label %nf, label %chk
chk:
  %i64 = sext i32 %i to i64
  %pp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %i64, i32 0
  %pl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %i64, i32 1
  %mp = load ptr, ptr %pp, align 8
  %ml = load i64, ptr %pl, align 8
  %eq = call i1 @rt_streq(ptr %mp, i64 %ml, ptr %name, i64 %nlen)
  br i1 %eq, label %found, label %next
found:
  ret i32 %i
next:
  %in = add i32 %i, 1
  br label %loop
nf:
  ret i32 -1
}

; Read raw TLA+ expression until delimiter:
; stop_mode: 0=';' or '}'/end/else/elsif/or, 1='then' or '{', 2='do' or '{', 3=',' or ';' or '}', 4=')' or ',', 5='do' only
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
    i32 4, label %sm_arg
    i32 5, label %sm_do_only
  ]

sm_semi:
  %is_sc = icmp eq i8 %c0, 59 ; ';'
  %is_rb = icmp eq i8 %c0, 125 ; '}'
  %p1_bar = icmp eq i8 %c0, 124 ; '|'
  %p2_bar = icmp eq i8 %c1, 124 ; '|'
  %is_par = and i1 %p1_bar, %p2_bar
  %sc_rb0 = or i1 %is_sc, %is_rb
  %sc_rb = or i1 %sc_rb0, %is_par
  br i1 %sc_rb, label %finish, label %chk_kw_end
chk_kw_end:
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
  %t_lb = icmp eq i8 %c0, 123 ; '{'
  %tstop = or i1 %kw_t, %t_lb
  br i1 %tstop, label %finish, label %chk_delim

sm_do:
  %kw_d = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_do, i64 2)
  %d_lb = icmp eq i8 %c0, 123 ; '{'
  %dstop = or i1 %kw_d, %d_lb
  br i1 %dstop, label %finish, label %chk_delim

sm_var:
  %is_cm = icmp eq i8 %c0, 44 ; ','
  %is_s2 = icmp eq i8 %c0, 59 ; ';'
  %is_r2 = icmp eq i8 %c0, 125 ; '}'
  %v1 = or i1 %is_cm, %is_s2
  %vstop = or i1 %v1, %is_r2
  br i1 %vstop, label %finish, label %chk_delim

sm_arg:
  %is_ac = icmp eq i8 %c0, 44 ; ','
  %is_ap = icmp eq i8 %c0, 41 ; ')'
  %astop = or i1 %is_ac, %is_ap
  br i1 %astop, label %finish, label %chk_delim

sm_do_only:
  %kw_do5 = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_do, i64 2)
  br i1 %kw_do5, label %finish, label %chk_delim

chk_delim:
  %cd = call i8 @pc_peek(ptr %st, i64 0)
  %is_o1 = icmp eq i8 %cd, 40
  %is_o2 = icmp eq i8 %cd, 91
  %is_o3 = icmp eq i8 %cd, 123
  %o12 = or i1 %is_o1, %is_o2
  %is_open = or i1 %o12, %is_o3
  br i1 %is_open, label %inc_d, label %chk_close
inc_d:
  %di = add i32 %depth, 1
  br label %step
chk_close:
  %is_c1 = icmp eq i8 %cd, 41
  %is_c2 = icmp eq i8 %cd, 93
  %is_c3 = icmp eq i8 %cd, 125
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

; Emit `pc' = "lbl"` or `pc' = [pc EXCEPT ![self] = "lbl"]` depending on cur_proc
define private void @pc_emit_pc_assign(ptr %st, ptr %buf, ptr %lbl_p, i64 %lbl_l) #0 {
entry:
  %p_cp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 15
  %cp = load i32, ptr %p_cp, align 4
  %is_mp = icmp sge i32 %cp, 0
  br i1 %is_mp, label %mp, label %sp
mp:
  call void @pc_cstr(ptr %buf, ptr @.t_ppc_eq_s)
  call void @pc_puts(ptr %buf, ptr %lbl_p, i64 %lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_qrb)
  ret void
sp:
  call void @pc_cstr(ptr %buf, ptr @.t_pc_eq_s)
  call void @pc_puts(ptr %buf, ptr %lbl_p, i64 %lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_q)
  ret void
}

define private void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %assigned_mask) #0 {
entry:
  %p_nv = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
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
  %is_col = icmp eq i8 %c0, 58
  %not_eq = icmp ne i8 %c1, 61
  %res = and i1 %is_col, %not_eq
  store i64 %saved, ptr %p_pos, align 8
  ret i1 %res
no:
  store i64 %saved, ptr %p_pos, align 8
  ret i1 false
}

; Expand macro %midx with args (%arg_ptrs, %arg_lens, %nargs) into %out_buf
define private void @pc_expand_macro(ptr %st, i32 %midx, ptr %arg_ptrs, ptr %arg_lens, i32 %nargs, ptr %out_buf) #0 {
entry:
  %m64 = sext i32 %midx to i64
  %p_np = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %m64, i32 2
  %p_bp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %m64, i32 5
  %p_bl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %m64, i32 6
  %np = load i32, ptr %p_np, align 4
  %bp = load ptr, ptr %p_bp, align 8
  %bl = load i64, ptr %p_bl, align 8
  %ch = alloca i8, align 1
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %in, %adv ]
  %done = icmp sge i64 %i, %bl
  br i1 %done, label %ret_d, label %chk
chk:
  %p = getelementptr inbounds i8, ptr %bp, i64 %i
  %c = load i8, ptr %p, align 1
  %is_id = call i1 @pc_is_idchar(i8 %c)
  br i1 %is_id, label %scan_id, label %emit_ch
emit_ch:
  store i8 %c, ptr %ch, align 1
  call void @pc_puts(ptr %out_buf, ptr %ch, i64 1)
  %i1 = add i64 %i, 1
  br label %adv

scan_id:
  br label %id_l
id_l:
  %j = phi i64 [ %i, %scan_id ], [ %jn, %id_step ]
  %jd = icmp sge i64 %j, %bl
  br i1 %jd, label %id_done, label %id_chk
id_chk:
  %pj = getelementptr inbounds i8, ptr %bp, i64 %j
  %cj = load i8, ptr %pj, align 1
  %jid = call i1 @pc_is_idchar(i8 %cj)
  br i1 %jid, label %id_step, label %id_done
id_step:
  %jn = add i64 %j, 1
  br label %id_l
id_done:
  %wlen = sub i64 %j, %i
  ; Check if word matches any macro param
  br label %pm_l
pm_l:
  %k = phi i32 [ 0, %id_done ], [ %kn, %pm_next ]
  %kd = icmp sge i32 %k, %np
  br i1 %kd, label %no_match, label %pm_chk
pm_chk:
  %k64 = sext i32 %k to i64
  %ppp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %m64, i32 3, i64 %k64
  %ppl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %m64, i32 4, i64 %k64
  %pp = load ptr, ptr %ppp, align 8
  %pl = load i64, ptr %ppl, align 8
  %meq = call i1 @rt_streq(ptr %p, i64 %wlen, ptr %pp, i64 %pl)
  br i1 %meq, label %do_sub, label %pm_next
do_sub:
  %klt = icmp slt i32 %k, %nargs
  br i1 %klt, label %put_arg, label %no_match
put_arg:
  %ap_p = getelementptr inbounds ptr, ptr %arg_ptrs, i64 %k64
  %al_p = getelementptr inbounds i64, ptr %arg_lens, i64 %k64
  %ap = load ptr, ptr %ap_p, align 8
  %al = load i64, ptr %al_p, align 8
  call void @pc_puts(ptr %out_buf, ptr %ap, i64 %al)
  br label %adv
pm_next:
  %kn = add i32 %k, 1
  br label %pm_l
no_match:
  call void @pc_puts(ptr %out_buf, ptr %p, i64 %wlen)
  br label %adv

adv:
  %in = phi i64 [ %i1, %emit_ch ], [ %j, %put_arg ], [ %j, %no_match ]
  br label %loop
ret_d:
  ret void
}

; Parse a sequence of statements (supporting both P-syntax and C-syntax `{ ... }`, macros, multi-proc)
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
  %c0 = call i8 @pc_peek(ptr %st, i64 0)
  %c1 = call i8 @pc_peek(ptr %st, i64 1)
  %e1 = icmp eq i8 %c0, 42
  %e2 = icmp eq i8 %c1, 41
  %is_ec = and i1 %e1, %e2
  %is_rb = icmp eq i8 %c0, 125 ; '}'
  %st0 = or i1 %is_ec, %is_rb
  br i1 %st0, label %done, label %chk_semi

chk_semi:
  %is_sc = icmp eq i8 %c0, 59 ; ';'
  br i1 %is_sc, label %eat_sc, label %chk_par_bar
eat_sc:
  %ps1 = add i64 %pos, 1
  store i64 %ps1, ptr %p_pos, align 8
  br label %loop
chk_par_bar:
  %pb1 = icmp eq i8 %c0, 124
  %pb2 = icmp eq i8 %c1, 124
  %is_pb = and i1 %pb1, %pb2
  br i1 %is_pb, label %eat_pb, label %chk_kws
eat_pb:
  %ps2 = add i64 %pos, 2
  store i64 %ps2, ptr %p_pos, align 8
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
  br i1 %e_gt, label %s_goto, label %chk_call

chk_call:
  %e_cl = call i1 @pc_eat_kw(ptr %st, ptr @.k_call, i64 4)
  br i1 %e_cl, label %s_call, label %chk_ret

s_call:
  %clp = alloca ptr, align 8
  %cll = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %clp, ptr %cll)
  ; Skip optional `(args...)`
  %cl_lp = call i1 @pc_eat_ch(ptr %st, i8 40)
  br i1 %cl_lp, label %cl_skip_args, label %cl_emit
cl_skip_args:
  %cla_p = alloca ptr, align 8
  %cla_l = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 4, ptr %cla_p, ptr %cla_l)
  %cl_more = call i1 @pc_eat_ch(ptr %st, i8 44)
  br i1 %cl_more, label %cl_skip_args, label %cl_eat_rp
cl_eat_rp:
  call i1 @pc_eat_ch(ptr %st, i8 41)
  br label %cl_emit
cl_emit:
  %cl_ptr = load ptr, ptr %clp, align 8
  %cl_len = load i64, ptr %cll, align 8
  ; Look up procedure's actual first label (e.g. Swap -> S1)
  %p_nprd = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 17
  %nprd = load i32, ptr %p_nprd, align 4
  br label %cl_find
cl_find:
  %cfi = phi i32 [ 0, %cl_emit ], [ %cfin, %cl_fnext ]
  %cfd = icmp sge i32 %cfi, %nprd
  br i1 %cfd, label %cl_use_name, label %cl_fchk
cl_fchk:
  %cfi64 = sext i32 %cfi to i64
  %cfp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %cfi64, i32 0
  %cfl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %cfi64, i32 1
  %cpv = load ptr, ptr %cfp, align 8
  %clv = load i64, ptr %cfl, align 8
  %cfeq = call i1 @rt_streq(ptr %cpv, i64 %clv, ptr %cl_ptr, i64 %cl_len)
  br i1 %cfeq, label %cl_found, label %cl_fnext
cl_fnext:
  %cfin = add i32 %cfi, 1
  br label %cl_find
cl_found:
  %cep = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %cfi64, i32 2
  %cel = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %cfi64, i32 3
  %tgt_p1 = load ptr, ptr %cep, align 8
  %tgt_l1 = load i64, ptr %cel, align 8
  br label %cl_do_emit
cl_use_name:
  br label %cl_do_emit
cl_do_emit:
  %tgt_p = phi ptr [ %tgt_p1, %cl_found ], [ %cl_ptr, %cl_use_name ]
  %tgt_l = phi i64 [ %tgt_l1, %cl_found ], [ %cl_len, %cl_use_name ]
  call void @pc_cstr(ptr %buf, ptr @.t_call1)
  call void @pc_puts(ptr %buf, ptr %cl_ptr, i64 %cl_len)
  call void @pc_cstr(ptr %buf, ptr @.t_call2)
  call void @pc_puts(ptr %buf, ptr %next_lbl_p, i64 %next_lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_call3)
  call void @pc_puts(ptr %buf, ptr %tgt_p, i64 %tgt_l)
  call void @pc_cstr(ptr %buf, ptr @.t_q)
  %st_idx = call i32 @pc_find_var(ptr %st, ptr @.s_stack, i64 5)
  %has_stv = icmp sge i32 %st_idx, 0
  br i1 %has_stv, label %cl_mark_st, label %cl_done
cl_mark_st:
  %sti64 = zext i32 %st_idx to i64
  %stbit = shl i64 1, %sti64
  %cl_om = load i64, ptr %io_mask, align 8
  %cl_nm = or i64 %cl_om, %stbit
  store i64 %cl_nm, ptr %io_mask, align 8
  br label %cl_done
cl_done:
  store i32 1, ptr %io_sets_pc, align 4
  br label %loop

chk_ret:
  %e_rt = call i1 @pc_eat_kw(ptr %st, ptr @.k_return, i64 6)
  br i1 %e_rt, label %s_ret, label %chk_if

s_ret:
  call void @pc_cstr(ptr %buf, ptr @.t_ret_s)
  %rt_idx = call i32 @pc_find_var(ptr %st, ptr @.s_stack, i64 5)
  %has_rtv = icmp sge i32 %rt_idx, 0
  br i1 %has_rtv, label %rt_mark_st, label %rt_done
rt_mark_st:
  %rti64 = zext i32 %rt_idx to i64
  %rtbit = shl i64 1, %rti64
  %rt_om = load i64, ptr %io_mask, align 8
  %rt_nm = or i64 %rt_om, %rtbit
  store i64 %rt_nm, ptr %io_mask, align 8
  br label %rt_done
rt_done:
  store i32 1, ptr %io_sets_pc, align 4
  br label %loop

s_goto:
  %gp = alloca ptr, align 8
  %gl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %gp, ptr %gl)
  %g_ptr = load ptr, ptr %gp, align 8
  %g_len = load i64, ptr %gl, align 8
  call void @pc_emit_pc_assign(ptr %st, ptr %buf, ptr %g_ptr, i64 %g_len)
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
  call void @pc_read_expr(ptr %st, i32 2, ptr %wcp, ptr %wcl) ; stop at 'do' or '{'
  %w_cstyle = call i1 @pc_eat_ch(ptr %st, i8 123) ; '{'
  br i1 %w_cstyle, label %w_body_go, label %w_eat_do
w_eat_do:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_do, i64 2)
  br label %w_body_go
w_body_go:
  %wc_ptr = load ptr, ptr %wcp, align 8
  %wc_len = load i64, ptr %wcl, align 8
  %wbody = alloca %Buf, align 8
  call i32 @buf_init(ptr %wbody, i64 256)
  %wmask = alloca i64, align 8
  %wspc  = alloca i32, align 4
  store i64 0, ptr %wmask, align 8
  store i32 0, ptr %wspc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %wbody, ptr %wmask, ptr %wspc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br i1 %w_cstyle, label %w_eat_rb, label %w_eat_end
w_eat_rb:
  call i1 @pc_eat_ch(ptr %st, i8 125) ; '}'
  br label %w_emit
w_eat_end:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_while, i64 5)
  br label %w_emit

w_emit:
  %wm = load i64, ptr %wmask, align 8
  %wspv = load i32, ptr %wspc, align 4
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
  %w_need_pc = icmp eq i32 %wspv, 0
  br i1 %w_need_pc, label %w_emit_pc, label %w_after_pc
w_emit_pc:
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_pc_assign(ptr %st, ptr %buf, ptr %cur_lbl_p, i64 %cur_lbl_l)
  br label %w_after_pc
w_after_pc:
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_else1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_emit_pc_assign(ptr %st, ptr %buf, ptr %next_lbl_p, i64 %next_lbl_l)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 0)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)

  call void @buf_free(ptr %wbody)
  store i64 -1, ptr %io_mask, align 8
  store i32 1, ptr %io_sets_pc, align 4
  br label %loop

chk_either:
  %e_ei = call i1 @pc_eat_kw(ptr %st, ptr @.k_either, i64 6)
  br i1 %e_ei, label %s_either, label %chk_with

s_either:
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  %efirst = alloca i32, align 4
  %e_any_spc = alloca i32, align 4
  store i32 1, ptr %efirst, align 4
  store i32 0, ptr %e_any_spc, align 4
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
  %ei_cs = call i1 @pc_eat_ch(ptr %st, i8 123)
  %ebuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ebuf, i64 128)
  %emask = alloca i64, align 8
  %espc  = alloca i32, align 4
  store i64 0, ptr %emask, align 8
  store i32 0, ptr %espc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %ebuf, ptr %emask, ptr %espc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br i1 %ei_cs, label %ei_rb, label %ei_emit_b
ei_rb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  br label %ei_emit_b
ei_emit_b:
  %p_ebd = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 0
  %p_ebl = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 1
  %ebd = load ptr, ptr %p_ebd, align 8
  %ebl = load i64, ptr %p_ebl, align 8
  %emv = load i64, ptr %emask, align 8
  %espv = load i32, ptr %espc, align 4
  %eas0 = load i32, ptr %e_any_spc, align 4
  %eas1 = or i32 %eas0, %espv
  store i32 %eas1, ptr %e_any_spc, align 4
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %ebd, i64 %ebl)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %emv)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @buf_free(ptr %ebuf)
  %more_or = call i1 @pc_eat_kw(ptr %st, ptr @.k_or, i64 2)
  br i1 %more_or, label %ei_loop, label %ei_end
ei_end:
  br i1 %ei_cs, label %ei_close_rp, label %ei_eat_end
ei_eat_end:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_either, i64 6)
  br label %ei_close_rp
ei_close_rp:
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  store i64 -1, ptr %io_mask, align 8
  %eas_fin = load i32, ptr %e_any_spc, align 4
  %eas_set = icmp ne i32 %eas_fin, 0
  br i1 %eas_set, label %ei_set_pc, label %loop
ei_set_pc:
  store i32 1, ptr %io_sets_pc, align 4
  br label %loop

chk_with:
  %e_wi = call i1 @pc_eat_kw(ptr %st, ptr @.k_with, i64 4)
  br i1 %e_wi, label %s_with, label %s_ident_stmt

s_with:
  %w_lp = call i1 @pc_eat_ch(ptr %st, i8 40) ; C-syntax with (x \in S) { ... }
  %wvp = alloca ptr, align 8
  %wvl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %wvp, ptr %wvl)
  call void @pc_skip_ws(ptr %st)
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
  %wd_mode = select i1 %w_lp, i32 4, i32 5
  call void @pc_read_expr(ptr %st, i32 %wd_mode, ptr %wdp, ptr %wdl)
  br i1 %w_lp, label %w_eat_rp, label %w_eat_do2
w_eat_rp:
  call i1 @pc_eat_ch(ptr %st, i8 41)
  call i1 @pc_eat_ch(ptr %st, i8 123)
  br label %w_do_body
w_eat_do2:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_do, i64 2)
  br label %w_do_body
w_do_body:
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
  br i1 %w_lp, label %w_eat_rb2, label %w_eat_ew
w_eat_rb2:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  br label %loop
w_eat_ew:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_with, i64 4)
  br label %loop

s_ident_stmt:
  ; Either MacroName(args...) or Assignment `var := expr;`
  %vp = alloca ptr, align 8
  %vl = alloca i64, align 8
  %ok_v = call i1 @pc_read_ident(ptr %st, ptr %vp, ptr %vl)
  br i1 %ok_v, label %chk_macro_or_as, label %done
chk_macro_or_as:
  %v_ptr = load ptr, ptr %vp, align 8
  %v_len = load i64, ptr %vl, align 8
  %is_mlp = call i1 @pc_eat_ch(ptr %st, i8 40) ; '('
  br i1 %is_mlp, label %do_macro_call, label %as_col

do_macro_call:
  %midx = call i32 @pc_find_macro(ptr %st, ptr %v_ptr, i64 %v_len)
  %arg_ptrs = alloca [8 x ptr], align 8
  %arg_lens = alloca [8 x i64], align 8
  %nargs_p = alloca i32, align 4
  store i32 0, ptr %nargs_p, align 4
  %is_empty_a = call i1 @pc_eat_ch(ptr %st, i8 41)
  br i1 %is_empty_a, label %run_macro, label %ma_loop
ma_loop:
  %na = load i32, ptr %nargs_p, align 4
  %na64 = sext i32 %na to i64
  %aep = alloca ptr, align 8
  %ael = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 4, ptr %aep, ptr %ael)
  %na_ok = icmp slt i32 %na, 8
  br i1 %na_ok, label %ma_st, label %ma_sep
ma_st:
  %apv = load ptr, ptr %aep, align 8
  %alv = load i64, ptr %ael, align 8
  %aps = getelementptr inbounds [8 x ptr], ptr %arg_ptrs, i64 0, i64 %na64
  %als = getelementptr inbounds [8 x i64], ptr %arg_lens, i64 0, i64 %na64
  store ptr %apv, ptr %aps, align 8
  store i64 %alv, ptr %als, align 8
  %na1 = add i32 %na, 1
  store i32 %na1, ptr %nargs_p, align 4
  br label %ma_sep
ma_sep:
  %has_cm = call i1 @pc_eat_ch(ptr %st, i8 44)
  br i1 %has_cm, label %ma_loop, label %ma_close
ma_close:
  call i1 @pc_eat_ch(ptr %st, i8 41)
  br label %run_macro

run_macro:
  %has_m = icmp sge i32 %midx, 0
  br i1 %has_m, label %expand_m, label %loop
expand_m:
  %mbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %mbuf, i64 256)
  %nargs_v = load i32, ptr %nargs_p, align 4
  call void @pc_expand_macro(ptr %st, i32 %midx, ptr %arg_ptrs, ptr %arg_lens, i32 %nargs_v, ptr %mbuf)
  ; Temporarily swap src/len/pos to parse expanded macro body
  %p_msrc = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 0
  %p_mlen = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %saved_src = load ptr, ptr %p_msrc, align 8
  %saved_len = load i64, ptr %p_mlen, align 8
  %saved_pos = load i64, ptr %p_pos, align 8
  %p_mbd = getelementptr inbounds %Buf, ptr %mbuf, i32 0, i32 0
  %p_mbl = getelementptr inbounds %Buf, ptr %mbuf, i32 0, i32 1
  %mbd = load ptr, ptr %p_mbd, align 8
  %mbl = load i64, ptr %p_mbl, align 8
  store ptr %mbd, ptr %p_msrc, align 8
  store i64 %mbl, ptr %p_mlen, align 8
  store i64 0, ptr %p_pos, align 8
  call void @pc_parse_stmts(ptr %st, ptr %buf, ptr %io_mask, ptr %io_sets_pc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  store ptr %saved_src, ptr %p_msrc, align 8
  store i64 %saved_len, ptr %p_mlen, align 8
  store i64 %saved_pos, ptr %p_pos, align 8
  call void @buf_free(ptr %mbuf)
  br label %loop

as_col:
  call void @pc_skip_ws(ptr %st)
  %ac0 = call i8 @pc_peek(ptr %st, i64 0)
  %ac1 = call i8 @pc_peek(ptr %st, i64 1)
  %is_as1 = icmp eq i8 %ac0, 58
  %is_as2 = icmp eq i8 %ac1, 61
  %is_as  = and i1 %is_as1, %is_as2
  br i1 %is_as, label %as_rhs, label %done
as_rhs:
  %ap0 = load i64, ptr %p_pos, align 8
  %ap2 = add i64 %ap0, 2
  store i64 %ap2, ptr %p_pos, align 8
  %ep = alloca ptr, align 8
  %el = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 0, ptr %ep, ptr %el)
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

define private void @pc_parse_if(ptr %st, ptr %buf, ptr %io_mask, ptr %io_sets_pc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l) #0 {
entry:
  %cp = alloca ptr, align 8
  %cl = alloca i64, align 8
  call void @pc_read_expr(ptr %st, i32 1, ptr %cp, ptr %cl) ; stop at 'then' or '{'
  %c_style = call i1 @pc_eat_ch(ptr %st, i8 123)
  br i1 %c_style, label %if_tb, label %if_eat_then
if_eat_then:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_then, i64 4)
  br label %if_tb
if_tb:
  %c_ptr = load ptr, ptr %cp, align 8
  %c_len = load i64, ptr %cl, align 8

  %tbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %tbuf, i64 128)
  %tmask = alloca i64, align 8
  %tspc  = alloca i32, align 4
  store i64 0, ptr %tmask, align 8
  store i32 0, ptr %tspc, align 4
  call void @pc_parse_stmts(ptr %st, ptr %tbuf, ptr %tmask, ptr %tspc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br i1 %c_style, label %if_eat_trb, label %if_eb_init
if_eat_trb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  br label %if_eb_init

if_eb_init:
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
  %e_cs = call i1 @pc_eat_ch(ptr %st, i8 123)
  call void @pc_parse_stmts(ptr %st, ptr %ebuf, ptr %emask, ptr %espc, ptr %cur_lbl_p, i64 %cur_lbl_l, ptr %next_lbl_p, i64 %next_lbl_l)
  br i1 %e_cs, label %eat_erb, label %eat_end_if
eat_erb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  br label %emit
no_else:
  call void @pc_cstr(ptr %ebuf, ptr @.t_true_s)
  br i1 %c_style, label %emit, label %eat_end_if
eat_end_if:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_if, i64 2)
  br label %emit

emit:
  %tm = load i64, ptr %tmask, align 8
  %em = load i64, ptr %emask, align 8
  %tspv = load i32, ptr %tspc, align 4
  %espv = load i32, ptr %espc, align 4
  %any_spc_i = or i32 %tspv, %espv
  %has_if_spc = icmp ne i32 %any_spc_i, 0
  %p_td = getelementptr inbounds %Buf, ptr %tbuf, i32 0, i32 0
  %p_tl = getelementptr inbounds %Buf, ptr %tbuf, i32 0, i32 1
  %td = load ptr, ptr %p_td, align 8
  %tl = load i64, ptr %p_tl, align 8
  %p_ed = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 0
  %p_el = getelementptr inbounds %Buf, ptr %ebuf, i32 0, i32 1
  %ed = load ptr, ptr %p_ed, align 8
  %el = load i64, ptr %p_el, align 8

  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_cstr(ptr %buf, ptr @.t_if1)
  call void @pc_puts(ptr %buf, ptr %c_ptr, i64 %c_len)
  call void @pc_cstr(ptr %buf, ptr @.t_then1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %td, i64 %tl)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %tm)
  %t_need_pc = and i1 %has_if_spc, true
  %t_no_pc   = icmp eq i32 %tspv, 0
  %t_add_pc  = and i1 %t_need_pc, %t_no_pc
  br i1 %t_add_pc, label %if_t_pc, label %if_t_done
if_t_pc:
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_pc_assign(ptr %st, ptr %buf, ptr %next_lbl_p, i64 %next_lbl_l)
  br label %if_t_done
if_t_done:
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_else1)
  call void @pc_cstr(ptr %buf, ptr @.t_lp)
  call void @pc_puts(ptr %buf, ptr %ed, i64 %el)
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_unchanged_inline(ptr %st, ptr %buf, i64 %em)
  %e_no_pc  = icmp eq i32 %espv, 0
  %e_add_pc = and i1 %has_if_spc, %e_no_pc
  br i1 %e_add_pc, label %if_e_pc, label %if_e_done
if_e_pc:
  call void @pc_cstr(ptr %buf, ptr @.t_and_sp)
  call void @pc_emit_pc_assign(ptr %st, ptr %buf, ptr %next_lbl_p, i64 %next_lbl_l)
  br label %if_e_done
if_e_done:
  call void @pc_cstr(ptr %buf, ptr @.t_rp)
  call void @pc_cstr(ptr %buf, ptr @.t_rp)

  call void @buf_free(ptr %tbuf)
  call void @buf_free(ptr %ebuf)
  store i64 -1, ptr %io_mask, align 8
  br i1 %has_if_spc, label %if_prop_spc, label %if_ret
if_prop_spc:
  store i32 1, ptr %io_sets_pc, align 4
  br label %if_ret
if_ret:
  ret void
}

; Parse labeled blocks until `end` or `}` or EOF, tagging each with %proc_idx
define private void @pc_parse_blocks(ptr %st, i32 %proc_idx) #0 {
entry:
  %p_pos = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 2
  %p_len = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 1
  %p_nb  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 8
  %p_ar  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 10
  %p_cp  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 15
  %len   = load i64, ptr %p_len, align 8
  %arena = load ptr, ptr %p_ar, align 8
  store i32 %proc_idx, ptr %p_cp, align 4
  br label %blk_loop

blk_loop:
  call void @pc_skip_ws(ptr %st)
  %b_end = call i1 @pc_match_kw(ptr %st, ptr @.k_end, i64 3)
  %bp_c = load i64, ptr %p_pos, align 8
  %beof = icmp sge i64 %bp_c, %len
  %bc0 = call i8 @pc_peek(ptr %st, i64 0)
  %b_rb = icmp eq i8 %bc0, 125 ; '}'
  %bs1 = or i1 %b_end, %beof
  %bstop = or i1 %bs1, %b_rb
  br i1 %bstop, label %done, label %chk_blk_lbl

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

  %p_bbd = getelementptr inbounds %Buf, ptr %bbuf, i32 0, i32 0
  %p_bbl = getelementptr inbounds %Buf, ptr %bbuf, i32 0, i32 1
  %bbd = load ptr, ptr %p_bbd, align 8
  %bbl = load i64, ptr %p_bbl, align 8
  %acopy = call ptr @arena_alloc(ptr %arena, i64 %bbl)
  call ptr @rt_memcpy(ptr %acopy, ptr %bbd, i64 %bbl)
  call void @buf_free(ptr %bbuf)

  %nb = load i32, ptr %p_nb, align 4
  %bfull = icmp sge i32 %nb, 64
  br i1 %bfull, label %done, label %st_blk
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
  %b6 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nb64, i32 6
  store ptr %lbl_ptr, ptr %b0, align 8
  store i64 %lbl_len, ptr %b1, align 8
  store ptr %acopy,   ptr %b2, align 8
  store i64 %bbl,     ptr %b3, align 8
  store i64 %bm,      ptr %b4, align 8
  store i32 %bs,      ptr %b5, align 4
  store i32 %proc_idx, ptr %b6, align 4
  %nb1 = add i32 %nb, 1
  store i32 %nb1, ptr %p_nb, align 4
  br label %blk_loop

done:
  ret void
}

; =============================================================================
; Exported: @pcal_transpile(ptr %arena, ptr %src, i64 %len, ptr %out_path) -> i32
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
  %p_np  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 11
  %p_nm  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 13
  %p_cp  = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 15

  store ptr %src, ptr %p_src, align 8
  store i64 %len, ptr %p_len, align 8
  store i64 0, ptr %p_pos, align 8
  store i32 0, ptr %p_fr, align 4
  store i32 0, ptr %p_nv, align 4
  store ptr null, ptr %p_dp, align 8
  store i64 0, ptr %p_dl, align 8
  store i32 0, ptr %p_nb, align 4
  store ptr %arena, ptr %p_ar, align 8
  store i32 0, ptr %p_np, align 4
  store i32 0, ptr %p_nm, align 4
  store i32 -1, ptr %p_cp, align 4
  %p_mfb = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 16
  %p_nprd0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 17
  store i32 0, ptr %p_mfb, align 4
  store i32 0, ptr %p_nprd0, align 4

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
  %anp = alloca ptr, align 8
  %anl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %anp, ptr %anl)
  ; Optional C-syntax '{' after algorithm Name
  call i1 @pc_eat_ch(ptr %st, i8 123)

  ; 2. Top-level loop for `variables`, `define`, `macro`, `process`, or `begin`
  br label %decl_loop

decl_loop:
  call void @pc_skip_ws(ptr %st)
  %dp_now = load i64, ptr %p_pos, align 8
  %deof = icmp sge i64 %dp_now, %len
  br i1 %deof, label %emit_tla, label %decl_chk

decl_chk:
  %dc0 = call i8 @pc_peek(ptr %st, i64 0)
  %dc1 = call i8 @pc_peek(ptr %st, i64 1)
  %d_ec1 = icmp eq i8 %dc0, 42
  %d_ec2 = icmp eq i8 %dc1, 41
  %d_ec  = and i1 %d_ec1, %d_ec2
  %d_rb  = icmp eq i8 %dc0, 125 ; '}'
  %d_end = call i1 @pc_match_kw(ptr %st, ptr @.k_end, i64 3)
  %ds1 = or i1 %d_ec, %d_rb
  %dstop = or i1 %ds1, %d_end
  br i1 %dstop, label %emit_tla, label %chk_vars_kw

chk_vars_kw:
  %hv1 = call i1 @pc_eat_kw(ptr %st, ptr @.k_vars, i64 9)
  %hv2 = call i1 @pc_eat_kw(ptr %st, ptr @.k_var, i64 8)
  %hvs = or i1 %hv1, %hv2
  br i1 %hvs, label %var_loop, label %chk_def_kw

var_loop:
  call void @pc_skip_ws(ptr %st)
  %v_def = call i1 @pc_match_kw(ptr %st, ptr @.k_define, i64 6)
  %v_mac = call i1 @pc_match_kw(ptr %st, ptr @.k_macro, i64 5)
  %v_prd = call i1 @pc_match_kw(ptr %st, ptr @.k_procedure, i64 9)
  %v_prc = call i1 @pc_match_kw(ptr %st, ptr @.k_process, i64 7)
  %v_fr  = call i1 @pc_match_kw(ptr %st, ptr @.k_fair_kw, i64 4)
  %v_beg = call i1 @pc_match_kw(ptr %st, ptr @.k_begin, i64 5)
  %v_lb  = icmp eq i8 %dc0, 123
  %vs12 = or i1 %v_def, %v_mac
  %vs34 = or i1 %v_prc, %v_fr
  %vs56 = or i1 %v_beg, %v_lb
  %vs14 = or i1 %vs12, %vs34
  %vs15 = or i1 %vs14, %v_prd
  %vstop = or i1 %vs15, %vs56
  br i1 %vstop, label %decl_loop, label %read_var
read_var:
  %vn_p = alloca ptr, align 8
  %vn_l = alloca i64, align 8
  %ok_vn = call i1 @pc_read_ident(ptr %st, ptr %vn_p, ptr %vn_l)
  br i1 %ok_vn, label %var_op, label %decl_loop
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

chk_def_kw:
  %hdef = call i1 @pc_eat_kw(ptr %st, ptr @.k_define, i64 6)
  br i1 %hdef, label %read_define, label %chk_mac_kw
read_define:
  %def_cs = call i1 @pc_eat_ch(ptr %st, i8 123)
  call void @pc_skip_ws(ptr %st)
  %d_start = load i64, ptr %p_pos, align 8
  br label %def_scan
def_scan:
  %dp_c = load i64, ptr %p_pos, align 8
  %deof2 = icmp sge i64 %dp_c, %len
  br i1 %deof2, label %decl_loop, label %def_chk
def_chk:
  %dc_cur = call i8 @pc_peek(ptr %st, i64 0)
  %is_drb = icmp eq i8 %dc_cur, 125
  %is_cs_end = and i1 %def_cs, %is_drb
  %is_ed = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_end, i64 3)
  %d_done = or i1 %is_cs_end, %is_ed
  br i1 %d_done, label %def_done, label %def_step
def_step:
  %dp_n = add i64 %dp_c, 1
  store i64 %dp_n, ptr %p_pos, align 8
  br label %def_scan
def_done:
  %dlen = sub i64 %dp_c, %d_start
  %dptr = getelementptr inbounds i8, ptr %src, i64 %d_start
  store ptr %dptr, ptr %p_dp, align 8
  store i64 %dlen, ptr %p_dl, align 8
  br i1 %def_cs, label %def_eat_rb, label %def_eat_end
def_eat_rb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop
def_eat_end:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_define, i64 6)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop

chk_mac_kw:
  %hmac = call i1 @pc_eat_kw(ptr %st, ptr @.k_macro, i64 5)
  br i1 %hmac, label %read_macro, label %chk_proc_kw
read_macro:
  %mnp = alloca ptr, align 8
  %mnl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %mnp, ptr %mnl)
  %nm = load i32, ptr %p_nm, align 4
  %nm64 = sext i32 %nm to i64
  %m_ok = icmp slt i32 %nm, 16
  %mnp_v = load ptr, ptr %mnp, align 8
  %mnl_v = load i64, ptr %mnl, align 8
  %mp_cnt = alloca i32, align 4
  store i32 0, ptr %mp_cnt, align 4
  %has_mlp = call i1 @pc_eat_ch(ptr %st, i8 40)
  br i1 %has_mlp, label %mp_loop, label %mac_body_start
mp_loop:
  %is_mrp = call i1 @pc_eat_ch(ptr %st, i8 41)
  br i1 %is_mrp, label %mac_body_start, label %mp_read
mp_read:
  %mpp = alloca ptr, align 8
  %mpl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %mpp, ptr %mpl)
  %mpc = load i32, ptr %mp_cnt, align 4
  %mp_ok = icmp slt i32 %mpc, 8
  %both_ok = and i1 %m_ok, %mp_ok
  br i1 %both_ok, label %mp_st, label %mp_sep
mp_st:
  %mpc64 = sext i32 %mpc to i64
  %mpp_v = load ptr, ptr %mpp, align 8
  %mpl_v = load i64, ptr %mpl, align 8
  %ms_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 3, i64 %mpc64
  %ms_l = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 4, i64 %mpc64
  store ptr %mpp_v, ptr %ms_p, align 8
  store i64 %mpl_v, ptr %ms_l, align 8
  %mpc1 = add i32 %mpc, 1
  store i32 %mpc1, ptr %mp_cnt, align 4
  br label %mp_sep
mp_sep:
  call i1 @pc_eat_ch(ptr %st, i8 44)
  br label %mp_loop

mac_body_start:
  %mac_cs = call i1 @pc_eat_ch(ptr %st, i8 123)
  br i1 %mac_cs, label %mac_scan_init, label %mac_eat_beg
mac_eat_beg:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_begin, i64 5)
  br label %mac_scan_init
mac_scan_init:
  call void @pc_skip_ws(ptr %st)
  %mb_start = load i64, ptr %p_pos, align 8
  br label %mac_scan
mac_scan:
  %mb_c = load i64, ptr %p_pos, align 8
  %mbeof = icmp sge i64 %mb_c, %len
  br i1 %mbeof, label %decl_loop, label %mac_chk
mac_chk:
  %mc_cur = call i8 @pc_peek(ptr %st, i64 0)
  %is_mrb = icmp eq i8 %mc_cur, 125
  %is_mcs_e = and i1 %mac_cs, %is_mrb
  %is_med = call i1 @pc_match_kw_noskip(ptr %st, ptr @.k_end, i64 3)
  %m_done = or i1 %is_mcs_e, %is_med
  br i1 %m_done, label %mac_done, label %mac_step
mac_step:
  %mb_n = add i64 %mb_c, 1
  store i64 %mb_n, ptr %p_pos, align 8
  br label %mac_scan
mac_done:
  %mblen = sub i64 %mb_c, %mb_start
  %mbptr = getelementptr inbounds i8, ptr %src, i64 %mb_start
  br i1 %m_ok, label %mac_save, label %mac_skip_end
mac_save:
  %mpc_f = load i32, ptr %mp_cnt, align 4
  %m0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 0
  %m1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 1
  %m2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 2
  %m5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 5
  %m6 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 14, i64 %nm64, i32 6
  store ptr %mnp_v, ptr %m0, align 8
  store i64 %mnl_v, ptr %m1, align 8
  store i32 %mpc_f, ptr %m2, align 4
  store ptr %mbptr, ptr %m5, align 8
  store i64 %mblen, ptr %m6, align 8
  %nm1 = add i32 %nm, 1
  store i32 %nm1, ptr %p_nm, align 4
  br label %mac_skip_end
mac_skip_end:
  br i1 %mac_cs, label %mac_eat_rb, label %mac_eat_em
mac_eat_rb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop
mac_eat_em:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_macro, i64 5)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop

chk_proc_kw:
  %hprd = call i1 @pc_eat_kw(ptr %st, ptr @.k_procedure, i64 9)
  br i1 %hprd, label %read_procedure, label %chk_real_proc

read_procedure:
  ; Register `stack = << >>` variable if not already present
  %has_stk = call i32 @pc_find_var(ptr %st, ptr @.s_stack, i64 5)
  %need_stk = icmp slt i32 %has_stk, 0
  br i1 %need_stk, label %add_stk, label %prd_name
add_stk:
  %snv = load i32, ptr %p_nv, align 4
  %snv_ok = icmp slt i32 %snv, 32
  br i1 %snv_ok, label %do_add_stk, label %prd_name
do_add_stk:
  %snv64 = sext i32 %snv to i64
  %ss0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %snv64, i32 0
  %ss1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %snv64, i32 1
  %ss2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %snv64, i32 2
  %ss3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %snv64, i32 3
  %ss4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 5, i64 %snv64, i32 4
  store ptr @.s_stack,     ptr %ss0, align 8
  store i64 5,             ptr %ss1, align 8
  store ptr @.s_empty_seq, ptr %ss2, align 8
  store i64 5,             ptr %ss3, align 8
  store i32 0,             ptr %ss4, align 4
  %snv1 = add i32 %snv, 1
  store i32 %snv1, ptr %p_nv, align 4
  br label %prd_name
prd_name:
  %prd_np = alloca ptr, align 8
  %prd_nl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %prd_np, ptr %prd_nl)
  ; Skip optional `(params...)`
  %prd_lp = call i1 @pc_eat_ch(ptr %st, i8 40)
  br i1 %prd_lp, label %prd_ploop, label %prd_open
prd_ploop:
  %prd_rp = call i1 @pc_eat_ch(ptr %st, i8 41)
  br i1 %prd_rp, label %prd_open, label %prd_parg
prd_parg:
  %prd_pp = alloca ptr, align 8
  %prd_pl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %prd_pp, ptr %prd_pl)
  call i1 @pc_eat_ch(ptr %st, i8 44)
  br label %prd_ploop
prd_open:
  %prd_cs = call i1 @pc_eat_ch(ptr %st, i8 123)
  br i1 %prd_cs, label %prd_parse, label %prd_eat_beg
prd_eat_beg:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_begin, i64 5)
  br label %prd_parse
prd_parse:
  %prd_b0 = load i32, ptr %p_nb, align 4
  call void @pc_parse_blocks(ptr %st, i32 -1)
  ; Rename first block of procedure from Lbl_1 to procedure name if unlabeled
  %prd_b1 = load i32, ptr %p_nb, align 4
  %prd_has_b = icmp sgt i32 %prd_b1, %prd_b0
  br i1 %prd_has_b, label %prd_chk_lbl, label %prd_close
prd_chk_lbl:
  %pb064 = sext i32 %prd_b0 to i64
  %pb0p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %pb064, i32 0
  %pb0l = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %pb064, i32 1
  %b0p = load ptr, ptr %pb0p, align 8
  %b0l = load i64, ptr %pb0l, align 8
  %is_auto = call i1 @rt_streq(ptr %b0p, i64 %b0l, ptr @.s_lbl1, i64 5)
  br i1 %is_auto, label %prd_ren, label %prd_close_chk
prd_ren:
  %pnpv = load ptr, ptr %prd_np, align 8
  %pnlv = load i64, ptr %prd_nl, align 8
  store ptr %pnpv, ptr %pb0p, align 8
  store i64 %pnlv, ptr %pb0l, align 8
  br label %prd_reg_entry
prd_close_chk:
  br label %prd_reg_entry
prd_reg_entry:
  %e_p = load ptr, ptr %pb0p, align 8
  %e_l = load i64, ptr %pb0l, align 8
  %p_npr = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 17
  %npr = load i32, ptr %p_npr, align 4
  %npr_ok = icmp slt i32 %npr, 8
  br i1 %npr_ok, label %prd_st_ref, label %prd_close
prd_st_ref:
  %npr64 = sext i32 %npr to i64
  %pnpv2 = load ptr, ptr %prd_np, align 8
  %pnlv2 = load i64, ptr %prd_nl, align 8
  %r0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %npr64, i32 0
  %r1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %npr64, i32 1
  %r2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %npr64, i32 2
  %r3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 18, i64 %npr64, i32 3
  store ptr %pnpv2, ptr %r0, align 8
  store i64 %pnlv2, ptr %r1, align 8
  store ptr %e_p,   ptr %r2, align 8
  store i64 %e_l,   ptr %r3, align 8
  %npr1 = add i32 %npr, 1
  store i32 %npr1, ptr %p_npr, align 4
  br label %prd_close
prd_close:
  br i1 %prd_cs, label %prd_rb, label %prd_end
prd_rb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop
prd_end:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_procedure, i64 9)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop

chk_real_proc:
  %p_is_fair = call i1 @pc_eat_kw(ptr %st, ptr @.k_fair_kw, i64 4)
  br i1 %p_is_fair, label %chk_fair_plus, label %no_fair_proc
chk_fair_plus:
  %p_is_sf = call i1 @pc_eat_ch(ptr %st, i8 43) ; '+' for fair+ process
  %fr_val = select i1 %p_is_sf, i32 2, i32 1
  br label %eat_proc_kw
no_fair_proc:
  br label %eat_proc_kw
eat_proc_kw:
  %p_fair_mode = phi i32 [ %fr_val, %chk_fair_plus ], [ 0, %no_fair_proc ]
  %hproc = call i1 @pc_eat_kw(ptr %st, ptr @.k_process, i64 7)
  br i1 %hproc, label %read_proc, label %chk_begin_kw

read_proc:
  %p_lp = call i1 @pc_eat_ch(ptr %st, i8 40)
  %pnp = alloca ptr, align 8
  %pnl = alloca i64, align 8
  call i1 @pc_read_ident(ptr %st, ptr %pnp, ptr %pnl)
  call void @pc_skip_ws(ptr %st)
  %p_in = call i1 @pc_eat_kw(ptr %st, ptr @.k_in, i64 3)
  br i1 %p_in, label %p_set_read, label %p_eq_eat
p_eq_eat:
  call i1 @pc_eat_ch(ptr %st, i8 61)
  br label %p_set_read
p_set_read:
  %p_is_eq = xor i1 %p_in, true
  %psp = alloca ptr, align 8
  %psl = alloca i64, align 8
  %ps_mode = select i1 %p_lp, i32 4, i32 1
  call void @pc_read_expr(ptr %st, i32 %ps_mode, ptr %psp, ptr %psl)
  br i1 %p_lp, label %p_eat_rp, label %p_body_open
p_eat_rp:
  call i1 @pc_eat_ch(ptr %st, i8 41)
  br label %p_body_open
p_body_open:
  %p_cs = call i1 @pc_eat_ch(ptr %st, i8 123)
  br i1 %p_cs, label %p_rec, label %p_eat_beg
p_eat_beg:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_begin, i64 5)
  br label %p_rec
p_rec:
  %np_idx = load i32, ptr %p_np, align 4
  %first_b = load i32, ptr %p_nb, align 4
  call void @pc_parse_blocks(ptr %st, i32 %np_idx)
  %after_b = load i32, ptr %p_nb, align 4
  %cnt_b = sub i32 %after_b, %first_b
  %np_ok = icmp slt i32 %np_idx, 16
  br i1 %np_ok, label %p_store, label %p_close
p_store:
  %np64 = sext i32 %np_idx to i64
  %pnp_v = load ptr, ptr %pnp, align 8
  %pnl_v = load i64, ptr %pnl, align 8
  %psp_v = load ptr, ptr %psp, align 8
  %psl_v = load i64, ptr %psl, align 8
  %eq32 = zext i1 %p_is_eq to i32
  %fr32 = add i32 %p_fair_mode, 0
  %q0 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 0
  %q1 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 1
  %q2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 2
  %q3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 3
  %q4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 4
  %q5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 5
  %q6 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 6
  %q7 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %np64, i32 7
  store ptr %pnp_v, ptr %q0, align 8
  store i64 %pnl_v, ptr %q1, align 8
  store ptr %psp_v, ptr %q2, align 8
  store i64 %psl_v, ptr %q3, align 8
  store i32 %eq32,  ptr %q4, align 4
  store i32 %fr32,  ptr %q5, align 4
  store i32 %first_b, ptr %q6, align 4
  store i32 %cnt_b, ptr %q7, align 4
  %np1 = add i32 %np_idx, 1
  store i32 %np1, ptr %p_np, align 4
  br label %p_close
p_close:
  br i1 %p_cs, label %p_eat_rb, label %p_eat_ep
p_eat_rb:
  call i1 @pc_eat_ch(ptr %st, i8 125)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop
p_eat_ep:
  call i1 @pc_eat_kw(ptr %st, ptr @.k_end, i64 3)
  call i1 @pc_eat_kw(ptr %st, ptr @.k_process, i64 7)
  call i1 @pc_eat_ch(ptr %st, i8 59)
  br label %decl_loop

chk_begin_kw:
  %hbeg = call i1 @pc_eat_kw(ptr %st, ptr @.k_begin, i64 5)
  %hcs_b = call i1 @pc_eat_ch(ptr %st, i8 123)
  %mfb_cur = load i32, ptr %p_nb, align 4
  store i32 %mfb_cur, ptr %p_mfb, align 4
  call void @pc_parse_blocks(ptr %st, i32 -1)
  br label %emit_tla

  ; 4. Emit translated TLA+ into %tla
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
  br i1 %has_def2, label %emit_def, label %emit_procset
emit_def:
  call void @pc_puts(ptr %tla, ptr %def_p, i64 %def_l)
  call void @pc_cstr(ptr %tla, ptr @.t_nl2)
  br label %emit_procset

emit_procset:
  %n_procs = load i32, ptr %p_np, align 4
  %is_multi = icmp sgt i32 %n_procs, 0
  br i1 %is_multi, label %do_procset, label %emit_vars_tup
do_procset:
  call void @pc_cstr(ptr %tla, ptr @.t_procset)
  br label %ps_loop
ps_loop:
  %psi = phi i32 [ 0, %do_procset ], [ %psin, %ps_next ]
  %psd = icmp sge i32 %psi, %n_procs
  br i1 %psd, label %ps_end, label %ps_body
ps_body:
  %ps_gt0 = icmp sgt i32 %psi, 0
  br i1 %ps_gt0, label %ps_cup, label %ps_val
ps_cup:
  call void @pc_cstr(ptr %tla, ptr @.t_cup)
  br label %ps_val
ps_val:
  %psi64 = sext i32 %psi to i64
  %psp2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %psi64, i32 2
  %psl2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %psi64, i32 3
  %peq2 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %psi64, i32 4
  %ps_p = load ptr, ptr %psp2, align 8
  %ps_l = load i64, ptr %psl2, align 8
  %peq_v = load i32, ptr %peq2, align 4
  %is_eqp = icmp ne i32 %peq_v, 0
  br i1 %is_eqp, label %ps_brace, label %ps_paren
ps_brace:
  call void @pc_cstr(ptr %tla, ptr @.t_lb)
  call void @pc_puts(ptr %tla, ptr %ps_p, i64 %ps_l)
  call void @pc_cstr(ptr %tla, ptr @.t_rb)
  br label %ps_next
ps_paren:
  call void @pc_cstr(ptr %tla, ptr @.t_lp)
  call void @pc_puts(ptr %tla, ptr %ps_p, i64 %ps_l)
  call void @pc_cstr(ptr %tla, ptr @.t_rp)
  br label %ps_next
ps_next:
  %psin = add i32 %psi, 1
  br label %ps_loop
ps_end:
  call void @pc_cstr(ptr %tla, ptr @.t_nl2)
  br label %emit_vars_tup

emit_vars_tup:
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
  br i1 %is_multi, label %in_pc_multi, label %in_pc_single

in_pc_multi:
  call void @pc_cstr(ptr %tla, ptr @.t_mpc_init1)
  %one_p = icmp eq i32 %n_procs, 1
  br i1 %one_p, label %in_mp_one, label %in_mp_case
in_mp_one:
  call void @pc_cstr(ptr %tla, ptr @.t_q)
  %f0p_m = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 0, i32 0
  %f0l_m = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 0, i32 1
  %f0pm = load ptr, ptr %f0p_m, align 8
  %f0lm = load i64, ptr %f0l_m, align 8
  call void @pc_puts(ptr %tla, ptr %f0pm, i64 %f0lm)
  call void @pc_cstr(ptr %tla, ptr @.t_q)
  call void @pc_cstr(ptr %tla, ptr @.t_mpc_end)
  br label %emit_actions
in_mp_case:
  call void @pc_cstr(ptr %tla, ptr @.t_mpc_case)
  br label %mc_loop
mc_loop:
  %mci = phi i32 [ 0, %in_mp_case ], [ %mcin, %mc_next ]
  %mcd = icmp sge i32 %mci, %n_procs
  br i1 %mcd, label %mc_end, label %mc_body
mc_body:
  %mc_gt0 = icmp sgt i32 %mci, 0
  br i1 %mc_gt0, label %mc_box, label %mc_arm
mc_box:
  call void @pc_cstr(ptr %tla, ptr @.t_mpc_box)
  br label %mc_arm
mc_arm:
  %mci64 = sext i32 %mci to i64
  %mcp = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mci64, i32 2
  %mcl = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mci64, i32 3
  %mce = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mci64, i32 4
  %mcf = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mci64, i32 6
  %mc_p = load ptr, ptr %mcp, align 8
  %mc_l = load i64, ptr %mcl, align 8
  %mc_e = load i32, ptr %mce, align 4
  %mc_fb = load i32, ptr %mcf, align 4
  %mc_is_eq = icmp ne i32 %mc_e, 0
  %mc_op = select i1 %mc_is_eq, ptr @.t_mpc_seq, ptr @.t_mpc_sin
  call void @pc_cstr(ptr %tla, ptr %mc_op)
  call void @pc_puts(ptr %tla, ptr %mc_p, i64 %mc_l)
  call void @pc_cstr(ptr %tla, ptr @.t_mpc_arr)
  %fb64 = sext i32 %mc_fb to i64
  %fbp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %fb64, i32 0
  %fbl_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %fb64, i32 1
  %fbp = load ptr, ptr %fbp_p, align 8
  %fbl = load i64, ptr %fbl_p, align 8
  call void @pc_puts(ptr %tla, ptr %fbp, i64 %fbl)
  call void @pc_cstr(ptr %tla, ptr @.t_q)
  br label %mc_next
mc_next:
  %mcin = add i32 %mci, 1
  br label %mc_loop
mc_end:
  call void @pc_cstr(ptr %tla, ptr @.t_mpc_end)
  br label %emit_actions

in_pc_single:
  %has_blks = icmp sgt i32 %n_blks, 0
  call void @pc_cstr(ptr %tla, ptr @.t_pc_eq_q)
  br i1 %has_blks, label %in_pc_first, label %in_pc_done
in_pc_first:
  %mfb_v = load i32, ptr %p_mfb, align 4
  %mfb_ok = icmp slt i32 %mfb_v, %n_blks
  %mfb_idx = select i1 %mfb_ok, i32 %mfb_v, i32 0
  %mfb64 = sext i32 %mfb_idx to i64
  %f0p_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %mfb64, i32 0
  %f0l_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %mfb64, i32 1
  %f0p = load ptr, ptr %f0p_p, align 8
  %f0l = load i64, ptr %f0l_p, align 8
  call void @pc_puts(ptr %tla, ptr %f0p, i64 %f0l)
  br label %in_pc_end
in_pc_done:
  call void @pc_puts(ptr %tla, ptr @.s_done, i64 4)
  br label %in_pc_end
in_pc_end:
  call void @pc_cstr(ptr %tla, ptr @.t_quote_nl)
  br label %emit_actions

emit_actions:
  br label %ab_loop
ab_loop:
  %abi = phi i32 [ 0, %emit_actions ], [ %abin, %ab_next ]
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
  %bpr_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %abi64, i32 6
  %blp = load ptr, ptr %blp_p, align 8
  %bll = load i64, ptr %bll_p, align 8
  %bbp = load ptr, ptr %bbp_p, align 8
  %bbl2 = load i64, ptr %bbl_p, align 8
  %bmk = load i64, ptr %bmk_p, align 8
  %bsp = load i32, ptr %bsp_p, align 4
  %bpr = load i32, ptr %bpr_p, align 4
  %b_is_mp = icmp sge i32 %bpr, 0

  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  call void @pc_puts(ptr %tla, ptr %blp, i64 %bll)
  %def_hdr = select i1 %b_is_mp, ptr @.t_pdef_eq, ptr @.t_def_eq
  call void @pc_cstr(ptr %tla, ptr %def_hdr)
  call void @pc_puts(ptr %tla, ptr %blp, i64 %bll)
  call void @pc_cstr(ptr %tla, ptr @.t_quote_nl)
  call void @pc_cstr(ptr %tla, ptr @.t_conj)
  call void @pc_puts(ptr %tla, ptr %bbp, i64 %bbl2)
  call void @pc_cstr(ptr %tla, ptr @.t_nl)

  %need_pc = icmp eq i32 %bsp, 0
  br i1 %need_pc, label %ab_pc, label %ab_unch
ab_pc:
  %pcp_hdr = select i1 %b_is_mp, ptr @.t_ppcp_eq, ptr @.t_pcp_eq
  call void @pc_cstr(ptr %tla, ptr %pcp_hdr)
  %nxt_i = add i32 %abi, 1
  %has_nxt = icmp slt i32 %nxt_i, %n_blks
  br i1 %has_nxt, label %ab_chk_same_p, label %ab_nxt_done
ab_chk_same_p:
  %nx64 = sext i32 %nxt_i to i64
  %nxpr_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %nx64, i32 6
  %nxpr = load i32, ptr %nxpr_p, align 4
  %same_p = icmp eq i32 %nxpr, %bpr
  br i1 %same_p, label %ab_nxt_lbl, label %ab_nxt_done
ab_nxt_lbl:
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
  %pcp_end = select i1 %b_is_mp, ptr @.t_ppcp_end, ptr @.t_quote_nl
  call void @pc_cstr(ptr %tla, ptr %pcp_end)
  br label %ab_unch

ab_unch:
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
  br i1 %is_multi, label %emit_multi_next, label %emit_single_next

emit_multi_next:
  ; Emit ProcName(self) == L1(self) \/ L2(self) ...
  br label %pm_loop
pm_loop:
  %pmi = phi i32 [ 0, %emit_multi_next ], [ %pmin, %pm_end_p ]
  %pmd = icmp sge i32 %pmi, %n_procs
  br i1 %pmd, label %pm_done, label %pm_body
pm_body:
  %pmi64 = sext i32 %pmi to i64
  %pnp3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %pmi64, i32 0
  %pnl3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %pmi64, i32 1
  %pfb3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %pmi64, i32 6
  %pnb3 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %pmi64, i32 7
  %pn_p = load ptr, ptr %pnp3, align 8
  %pn_l = load i64, ptr %pnl3, align 8
  %pfb = load i32, ptr %pfb3, align 4
  %pnb = load i32, ptr %pnb3, align 4
  %pend = add i32 %pfb, %pnb
  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  call void @pc_puts(ptr %tla, ptr %pn_p, i64 %pn_l)
  call void @pc_cstr(ptr %tla, ptr @.t_pdef_op)
  br label %pb_loop
pb_loop:
  %pbi = phi i32 [ %pfb, %pm_body ], [ %pbin, %pb_step ]
  %pbd = icmp sge i32 %pbi, %pend
  br i1 %pbd, label %pm_end_p, label %pb_item
pb_item:
  %pb_gt = icmp sgt i32 %pbi, %pfb
  br i1 %pb_gt, label %pb_disj, label %pb_lbl
pb_disj:
  call void @pc_cstr(ptr %tla, ptr @.t_disj)
  br label %pb_lbl
pb_lbl:
  %pbi64 = sext i32 %pbi to i64
  %pblp_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %pbi64, i32 0
  %pbll_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 9, i64 %pbi64, i32 1
  %pblp = load ptr, ptr %pblp_p, align 8
  %pbll = load i64, ptr %pbll_p, align 8
  call void @pc_puts(ptr %tla, ptr %pblp, i64 %pbll)
  call void @pc_cstr(ptr %tla, ptr @.t_self_call)
  br label %pb_step
pb_step:
  %pbin = add i32 %pbi, 1
  br label %pb_loop
pm_end_p:
  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  %pmin = add i32 %pmi, 1
  br label %pm_loop

pm_done:
  call void @pc_cstr(ptr %tla, ptr @.t_mterm)
  call void @pc_cstr(ptr %tla, ptr @.t_next)
  br label %mn_loop
mn_loop:
  %mni = phi i32 [ 0, %pm_done ], [ %mnin, %mn_next ]
  %mnd = icmp sge i32 %mni, %n_procs
  br i1 %mnd, label %mn_end, label %mn_body
mn_body:
  %mni64 = sext i32 %mni to i64
  %mnp4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mni64, i32 0
  %mnl4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mni64, i32 1
  %msp4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mni64, i32 2
  %msl4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mni64, i32 3
  %meq4 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %mni64, i32 4
  %mn_p = load ptr, ptr %mnp4, align 8
  %mn_l = load i64, ptr %mnl4, align 8
  %mn_sp = load ptr, ptr %msp4, align 8
  %mn_sl = load i64, ptr %msl4, align 8
  %meq_v = load i32, ptr %meq4, align 4
  %mn_eq = icmp ne i32 %meq_v, 0
  br i1 %mn_eq, label %mn_do_eq, label %mn_do_in
mn_do_eq:
  call void @pc_puts(ptr %tla, ptr %mn_p, i64 %mn_l)
  call void @pc_cstr(ptr %tla, ptr @.t_lp)
  call void @pc_puts(ptr %tla, ptr %mn_sp, i64 %mn_sl)
  call void @pc_cstr(ptr %tla, ptr @.t_rp)
  br label %mn_next
mn_do_in:
  call void @pc_cstr(ptr %tla, ptr @.t_mnext1)
  call void @pc_puts(ptr %tla, ptr %mn_sp, i64 %mn_sl)
  call void @pc_cstr(ptr %tla, ptr @.t_col1)
  call void @pc_puts(ptr %tla, ptr %mn_p, i64 %mn_l)
  call void @pc_cstr(ptr %tla, ptr @.t_self_call)
  call void @pc_cstr(ptr %tla, ptr @.t_rp)
  br label %mn_next
mn_next:
  call void @pc_cstr(ptr %tla, ptr @.t_disj)
  %mnin = add i32 %mni, 1
  br label %mn_loop
mn_end:
  call void @pc_cstr(ptr %tla, ptr @.t_term_nm)
  call void @pc_cstr(ptr %tla, ptr @.t_spec)
  ; Emit WF_vars for any fair process (or --fair algorithm)
  br label %mwf_loop
mwf_loop:
  %wfi = phi i32 [ 0, %mn_end ], [ %wfin, %mwf_next ]
  %wfd = icmp sge i32 %wfi, %n_procs
  br i1 %wfd, label %mwf_done, label %mwf_body
mwf_body:
  %wfi64 = sext i32 %wfi to i64
  %wff_p = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %wfi64, i32 5
  %wff = load i32, ptr %wff_p, align 4
  %alg_f = load i32, ptr %p_fr, align 4
  %any_f = or i32 %wff, %alg_f
  %do_f = icmp ne i32 %any_f, 0
  br i1 %do_f, label %mwf_emit, label %mwf_next
mwf_emit:
  %is_sf = icmp eq i32 %wff, 2
  %wfp5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %wfi64, i32 0
  %wfl5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %wfi64, i32 1
  %wsp5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %wfi64, i32 2
  %wsl5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %wfi64, i32 3
  %weq5 = getelementptr inbounds %PcalState, ptr %st, i32 0, i32 12, i64 %wfi64, i32 4
  %wf_np = load ptr, ptr %wfp5, align 8
  %wf_nl = load i64, ptr %wfl5, align 8
  %wf_sp = load ptr, ptr %wsp5, align 8
  %wf_sl = load i64, ptr %wsl5, align 8
  %wf_eq = load i32, ptr %weq5, align 4
  %is_weq = icmp ne i32 %wf_eq, 0
  br i1 %is_weq, label %mwf_eq, label %mwf_in
mwf_eq:
  %f_eq_hdr = select i1 %is_sf, ptr @.t_msf_eq, ptr @.t_mwf_eq
  call void @pc_cstr(ptr %tla, ptr %f_eq_hdr)
  call void @pc_puts(ptr %tla, ptr %wf_np, i64 %wf_nl)
  call void @pc_cstr(ptr %tla, ptr @.t_lp)
  call void @pc_puts(ptr %tla, ptr %wf_sp, i64 %wf_sl)
  call void @pc_cstr(ptr %tla, ptr @.t_rp)
  call void @pc_cstr(ptr %tla, ptr @.t_rp)
  br label %mwf_next
mwf_in:
  call void @pc_cstr(ptr %tla, ptr @.t_mwf1)
  call void @pc_puts(ptr %tla, ptr %wf_sp, i64 %wf_sl)
  %f_in_hdr = select i1 %is_sf, ptr @.t_msf2, ptr @.t_mwf2
  call void @pc_cstr(ptr %tla, ptr %f_in_hdr)
  call void @pc_puts(ptr %tla, ptr %wf_np, i64 %wf_nl)
  call void @pc_cstr(ptr %tla, ptr @.t_self_call)
  call void @pc_cstr(ptr %tla, ptr @.t_rp)
  br label %mwf_next
mwf_next:
  %wfin = add i32 %wfi, 1
  br label %mwf_loop
mwf_done:
  call void @pc_cstr(ptr %tla, ptr @.t_nl)
  call void @pc_cstr(ptr %tla, ptr @.t_mterm_pr)
  call void @pc_cstr(ptr %tla, ptr @.t_etrans)
  br label %do_splice

emit_single_next:
  call void @pc_cstr(ptr %tla, ptr @.t_term)
  call void @pc_cstr(ptr %tla, ptr @.t_next)
  br label %nx_loop
nx_loop:
  %nxi = phi i32 [ 0, %emit_single_next ], [ %nxin, %nx_body ]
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
  br label %do_splice

  ; 5. Splice into original source and write to %out_path
do_splice:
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
