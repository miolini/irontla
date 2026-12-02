; =============================================================================
; IronTLA TLATeX Pretty-Printer (src/tlatex.ll) - Pure no_std LLVM IR
; =============================================================================
; Target-independent 64-bit LLVM IR (datalayout & triple come from runtime/sys_<target>.ll)
;
; Exports:
;   i32 @tlatex_render(ptr %arena, ptr %src, i64 %len, ptr %out_path)
;
; Converts a TLA+ specification into a standalone LaTeX document with math-mode
; formatting for TLA+ operators, written via raw syscalls (0 libc symbols).
; =============================================================================

%Arena = type { ptr, i64, i64 }
%Buf   = type { ptr, i64, i64 }

declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare i64  @rt_strlen(ptr)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare void @io_write_cstr(i32, ptr)

@.tx_hdr  = private unnamed_addr constant [133 x i8] c"\5Cdocumentclass{article}\0A\5Cusepackage{amsmath,amssymb}\0A\5Cusepackage[margin=1in]{geometry}\0A\5Cbegin{document}\0A\5Cbegin{flushleft}\0A\5Cttfamily\0A\00"
@.tx_ftr  = private unnamed_addr constant [33 x i8]  c"\0A\5Cend{flushleft}\0A\5Cend{document}\0A\00"
@.tx_nl   = private unnamed_addr constant [4 x i8]   c"\5C\5C\0A\00"
@.tx_sp   = private unnamed_addr constant [3 x i8]   c"~ \00"
@.tx_and  = private unnamed_addr constant [8 x i8]   c"$\5Cland$\00"
@.tx_or   = private unnamed_addr constant [7 x i8]   c"$\5Clor$\00"
@.tx_imp  = private unnamed_addr constant [14 x i8]  c"$\5CRightarrow$\00"
@.tx_iff  = private unnamed_addr constant [18 x i8]  c"$\5CLeftrightarrow$\00"
@.tx_in   = private unnamed_addr constant [6 x i8]   c"$\5Cin$\00"
@.tx_sub  = private unnamed_addr constant [12 x i8]  c"$\5Csubseteq$\00"
@.tx_fa   = private unnamed_addr constant [10 x i8]  c"$\5Cforall$\00"
@.tx_ex   = private unnamed_addr constant [10 x i8]  c"$\5Cexists$\00"
@.tx_la   = private unnamed_addr constant [10 x i8]  c"$\5Clangle$\00"
@.tx_ra   = private unnamed_addr constant [10 x i8]  c"$\5Crangle$\00"
@.tx_mp   = private unnamed_addr constant [10 x i8]  c"$\5Cmapsto$\00"
@.tx_ar   = private unnamed_addr constant [14 x i8]  c"$\5Crightarrow$\00"
@.tx_le   = private unnamed_addr constant [7 x i8]   c"$\5Cleq$\00"
@.tx_ge   = private unnamed_addr constant [7 x i8]   c"$\5Cgeq$\00"
@.tx_neq  = private unnamed_addr constant [7 x i8]   c"$\5Cneq$\00"
@.tx_def  = private unnamed_addr constant [13 x i8]  c"$\5Ctriangleq$\00"
@.tx_esc_us = private unnamed_addr constant [3 x i8] c"\5C_\00"
@.tx_esc_lb = private unnamed_addr constant [3 x i8] c"\5C{\00"
@.tx_esc_rb = private unnamed_addr constant [3 x i8] c"\5C}\00"
@.tx_esc_pc = private unnamed_addr constant [3 x i8] c"\5C%\00"
@.tx_esc_bs = private unnamed_addr constant [17 x i8] c"\5Ctextbackslash{}\00"

@.m_in    = private unnamed_addr constant [3 x i8] c"\5Cin"
@.m_sub   = private unnamed_addr constant [9 x i8] c"\5Csubseteq"
@.m_fa    = private unnamed_addr constant [2 x i8] c"\5CA"
@.m_ex    = private unnamed_addr constant [2 x i8] c"\5CE"
@.m_iff   = private unnamed_addr constant [3 x i8] c"<=>"
@.m_mp    = private unnamed_addr constant [3 x i8] c"|->"

@.err_tx  = private unnamed_addr constant [34 x i8] c"TLATeX error: cannot open output\0A\00"

define private void @tx_cstr(ptr %buf, ptr %s) #0 {
entry:
  %n = call i64 @rt_strlen(ptr %s)
  call i32 @buf_push_bytes(ptr %buf, ptr %s, i64 %n)
  ret void
}

define private i8 @tx_at(ptr %src, i64 %len, i64 %idx) #0 {
entry:
  %oob = icmp sge i64 %idx, %len
  br i1 %oob, label %z, label %ld
z:
  ret i8 0
ld:
  %p = getelementptr inbounds i8, ptr %src, i64 %idx
  %c = load i8, ptr %p, align 1
  ret i8 %c
}

define i32 @tlatex_render(ptr %arena, ptr %src, i64 %len, ptr %out_path) #0 {
entry:
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 8192)
  call void @tx_cstr(ptr %buf, ptr @.tx_hdr)
  %ch = alloca i8, align 1
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %in, %adv ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %finish, label %body

body:
  %c0 = call i8 @tx_at(ptr %src, i64 %len, i64 %i)
  %i1 = add i64 %i, 1
  %c1 = call i8 @tx_at(ptr %src, i64 %len, i64 %i1)
  %rem = sub i64 %len, %i
  %pcur = getelementptr inbounds i8, ptr %src, i64 %i

  ; Check newline
  %is_nl = icmp eq i8 %c0, 10
  br i1 %is_nl, label %do_nl, label %chk_cr
do_nl:
  call void @tx_cstr(ptr %buf, ptr @.tx_nl)
  br label %adv1
chk_cr:
  %is_cr = icmp eq i8 %c0, 13
  br i1 %is_cr, label %adv1, label %chk_3

chk_3:
  %ge3 = icmp sge i64 %rem, 3
  br i1 %ge3, label %chk_iff, label %chk_2
chk_iff:
  %m_iff = call i1 @rt_streq(ptr %pcur, i64 3, ptr @.m_iff, i64 3)
  br i1 %m_iff, label %do_iff, label %chk_mp
do_iff:
  call void @tx_cstr(ptr %buf, ptr @.tx_iff)
  br label %adv3
chk_mp:
  %m_mp = call i1 @rt_streq(ptr %pcur, i64 3, ptr @.m_mp, i64 3)
  br i1 %m_mp, label %do_mp, label %chk_sub
do_mp:
  call void @tx_cstr(ptr %buf, ptr @.tx_mp)
  br label %adv3
chk_sub:
  %ge9 = icmp sge i64 %rem, 9
  br i1 %ge9, label %do_sub_cmp, label %chk_in
do_sub_cmp:
  %m_sub = call i1 @rt_streq(ptr %pcur, i64 9, ptr @.m_sub, i64 9)
  br i1 %m_sub, label %do_sub, label %chk_in
do_sub:
  call void @tx_cstr(ptr %buf, ptr @.tx_sub)
  %i9 = add i64 %i, 9
  br label %adv
chk_in:
  %m_in = call i1 @rt_streq(ptr %pcur, i64 3, ptr @.m_in, i64 3)
  br i1 %m_in, label %do_in, label %chk_2
do_in:
  call void @tx_cstr(ptr %buf, ptr @.tx_in)
  br label %adv3

chk_2:
  ; /\ , \/ , => , <= , >= , /= , == , << , >> , -> , \A , \E
  %a1 = icmp eq i8 %c0, 47
  %a2 = icmp eq i8 %c1, 92
  %is_and = and i1 %a1, %a2
  br i1 %is_and, label %do_and, label %c_or
do_and:
  call void @tx_cstr(ptr %buf, ptr @.tx_and)
  br label %adv2
c_or:
  %o1 = icmp eq i8 %c0, 92
  %o2 = icmp eq i8 %c1, 47
  %is_or = and i1 %o1, %o2
  br i1 %is_or, label %do_or, label %c_fa
do_or:
  call void @tx_cstr(ptr %buf, ptr @.tx_or)
  br label %adv2
c_fa:
  %f2 = icmp eq i8 %c1, 65
  %is_fa = and i1 %o1, %f2
  br i1 %is_fa, label %do_fa, label %c_ex
do_fa:
  call void @tx_cstr(ptr %buf, ptr @.tx_fa)
  br label %adv2
c_ex:
  %e2 = icmp eq i8 %c1, 69
  %is_ex = and i1 %o1, %e2
  br i1 %is_ex, label %do_ex, label %c_imp
do_ex:
  call void @tx_cstr(ptr %buf, ptr @.tx_ex)
  br label %adv2
c_imp:
  %im1 = icmp eq i8 %c0, 61
  %im2 = icmp eq i8 %c1, 62
  %is_imp = and i1 %im1, %im2
  br i1 %is_imp, label %do_imp, label %c_def
do_imp:
  call void @tx_cstr(ptr %buf, ptr @.tx_imp)
  br label %adv2
c_def:
  %df2 = icmp eq i8 %c1, 61
  %is_def = and i1 %im1, %df2
  br i1 %is_def, label %chk_eq4, label %c_le
chk_eq4:
  %i2 = add i64 %i, 2
  %c2 = call i8 @tx_at(ptr %src, i64 %len, i64 %i2)
  %not_eq3 = icmp ne i8 %c2, 61
  br i1 %not_eq3, label %do_def, label %c_1
do_def:
  call void @tx_cstr(ptr %buf, ptr @.tx_def)
  br label %adv2
c_le:
  %lt1 = icmp eq i8 %c0, 60
  %is_le = and i1 %lt1, %df2
  br i1 %is_le, label %do_le, label %c_la
do_le:
  call void @tx_cstr(ptr %buf, ptr @.tx_le)
  br label %adv2
c_la:
  %lt2 = icmp eq i8 %c1, 60
  %is_la = and i1 %lt1, %lt2
  br i1 %is_la, label %do_la, label %c_ge
do_la:
  call void @tx_cstr(ptr %buf, ptr @.tx_la)
  br label %adv2
c_ge:
  %gt1 = icmp eq i8 %c0, 62
  %is_ge = and i1 %gt1, %df2
  br i1 %is_ge, label %do_ge, label %c_ra
do_ge:
  call void @tx_cstr(ptr %buf, ptr @.tx_ge)
  br label %adv2
c_ra:
  %gt2 = icmp eq i8 %c1, 62
  %is_ra = and i1 %gt1, %gt2
  br i1 %is_ra, label %do_ra, label %c_neq
do_ra:
  call void @tx_cstr(ptr %buf, ptr @.tx_ra)
  br label %adv2
c_neq:
  %is_neq = and i1 %a1, %df2
  br i1 %is_neq, label %do_neq, label %c_ar
do_neq:
  call void @tx_cstr(ptr %buf, ptr @.tx_neq)
  br label %adv2
c_ar:
  %mn1 = icmp eq i8 %c0, 45
  %is_ar = and i1 %mn1, %gt2
  br i1 %is_ar, label %do_ar, label %c_1
do_ar:
  call void @tx_cstr(ptr %buf, ptr @.tx_ar)
  br label %adv2

c_1:
  switch i8 %c0, label %plain [
    i8 35,  label %do_hash   ; '#'
    i8 95,  label %do_us     ; '_'
    i8 123, label %do_lb     ; '{'
    i8 125, label %do_rb     ; '}'
    i8 37,  label %do_pc     ; '%'
    i8 92,  label %do_bs     ; '\'
  ]
do_hash:
  call void @tx_cstr(ptr %buf, ptr @.tx_neq)
  br label %adv1
do_us:
  call void @tx_cstr(ptr %buf, ptr @.tx_esc_us)
  br label %adv1
do_lb:
  call void @tx_cstr(ptr %buf, ptr @.tx_esc_lb)
  br label %adv1
do_rb:
  call void @tx_cstr(ptr %buf, ptr @.tx_esc_rb)
  br label %adv1
do_pc:
  call void @tx_cstr(ptr %buf, ptr @.tx_esc_pc)
  br label %adv1
do_bs:
  call void @tx_cstr(ptr %buf, ptr @.tx_esc_bs)
  br label %adv1
plain:
  store i8 %c0, ptr %ch, align 1
  call i32 @buf_push_bytes(ptr %buf, ptr %ch, i64 1)
  br label %adv1

adv1:
  %n1 = add i64 %i, 1
  br label %adv
adv2:
  %n2 = add i64 %i, 2
  br label %adv
adv3:
  %n3 = add i64 %i, 3
  br label %adv
adv:
  %in = phi i64 [ %n1, %adv1 ], [ %n2, %adv2 ], [ %n3, %adv3 ], [ %i9, %do_sub ]
  br label %loop

finish:
  call void @tx_cstr(ptr %buf, ptr @.tx_ftr)
  %fd = call i32 @sys_open(ptr %out_path, i32 1537, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %err_open, label %w_init
w_init:
  %p_d = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_l = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %d = load ptr, ptr %p_d, align 8
  %l = load i64, ptr %p_l, align 8
  br label %w_loop
w_loop:
  %off = phi i64 [ 0, %w_init ], [ %off_n, %w_step ]
  %wrem = sub i64 %l, %off
  %wdone = icmp sle i64 %wrem, 0
  br i1 %wdone, label %w_ok, label %w_call
w_call:
  %wp = getelementptr inbounds i8, ptr %d, i64 %off
  %nw = call i64 @sys_write(i32 %fd, ptr %wp, i64 %wrem)
  %wbad = icmp sle i64 %nw, 0
  br i1 %wbad, label %w_fail, label %w_step
w_step:
  %off_n = add i64 %off, %nw
  br label %w_loop
w_ok:
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %buf)
  ret i32 0
w_fail:
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %buf)
  ret i32 1
err_open:
  call void @io_write_cstr(i32 2, ptr @.err_tx)
  call void @buf_free(ptr %buf)
  ret i32 1
}

attributes #0 = { "no-builtins" }
