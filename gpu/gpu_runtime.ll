; =============================================================================
; IronTLA GPU Runner no_std Runtime & Fixed-Arity Formatting Helpers
; =============================================================================
; Pure target-independent 64-bit LLVM IR. Backed by runtime/sys_*.ll,
; runtime/mem.ll, and runtime/io.ll — zero libc/CRT symbols, zero va_arg ABI
; dependencies across macOS, Linux, and Windows (arm64, x86_64, riscv64).
; =============================================================================

declare ptr  @sys_mmap(ptr, i64, i32, i32, i32, i64)
declare ptr  @sys_mmap_file(i32, i64)
declare i32  @sys_munmap(ptr, i64)
declare i32  @sys_open(ptr, i32, i32)
declare i32  @sys_close(i32)
declare i64  @sys_read(i32, ptr, i64)
declare i64  @sys_write(i32, ptr, i64)
declare i64  @sys_lseek(i32, i64, i32)
declare i32  @sys_mkdir(ptr)
declare i32  @sys_unlink(ptr)
declare i32  @sys_rename(ptr, ptr)
declare void @sys_sleep_us(i32)
declare i64  @sys_time_us()
declare i32  @sys_system(ptr)
declare i32  @sys_os_id()
declare ptr  @sys_temp_dir(ptr, i64)

declare ptr  @rt_memcpy(ptr, ptr, i64)
declare ptr  @rt_memset(ptr, i8, i64)
declare i64  @rt_strlen(ptr)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_flush(i32)
declare void @io_flush_all()
declare { i64, i1 } @llvm.umul.with.overflow.i64(i64, i64)
declare { i64, i1 } @llvm.uadd.with.overflow.i64(i64, i64)

%GStr = type { ptr, i64, i64 }

; -----------------------------------------------------------------------------
; Cross-platform cache directory (/tmp/irontla_gpu_cache or <TEMP>/irontla_gpu_cache)
; -----------------------------------------------------------------------------
@g_cache_dir_buf  = internal global [512 x i8] zeroinitializer, align 1
@g_cache_dir_init = internal global i32 0, align 4
@.gr_s_cdir_sfx   = private unnamed_addr constant [19 x i8] c"/irontla_gpu_cache\00"

define ptr @g_cache_dir() {
entry:
  %done = load atomic i32, ptr @g_cache_dir_init acquire, align 4
  %is_done = icmp ne i32 %done, 0
  br i1 %is_done, label %ret_buf, label %init
init:
  %tbuf = alloca [384 x i8], align 1
  %td = call ptr @sys_temp_dir(ptr %tbuf, i64 384)
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr @g_cache_dir_buf, i64 512)
  call void @gs_cstr(ptr %gs, ptr %td)
  call void @gs_str(ptr %gs, ptr @.gr_s_cdir_sfx, i64 18)
  call void @gs_end(ptr %gs)
  store atomic i32 1, ptr @g_cache_dir_init release, align 4
  br label %ret_buf
ret_buf:
  ret ptr @g_cache_dir_buf
}

; -----------------------------------------------------------------------------
; Heap allocator backed by sys_mmap / sys_munmap (16-byte size header)
; -----------------------------------------------------------------------------
define ptr @g_malloc(i64 %n) {
entry:
  %bad = icmp ugt i64 %n, 9223372036854759424
  br i1 %bad, label %fail, label %do_alloc
do_alloc:
  %tot0 = add i64 %n, 16
  %tot1 = add i64 %tot0, 16383
  %aligned = and i64 %tot1, -16384
  %base = call ptr @sys_mmap(ptr null, i64 %aligned, i32 3, i32 4098, i32 -1, i64 0)
  %ok = icmp ne ptr %base, null
  br i1 %ok, label %good, label %fail
good:
  store i64 %aligned, ptr %base, align 8
  %res = getelementptr inbounds i8, ptr %base, i64 16
  ret ptr %res
fail:
  ret ptr null
}

define ptr @g_calloc(i64 %cnt, i64 %sz) {
entry:
  %mr = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %cnt, i64 %sz)
  %ov = extractvalue { i64, i1 } %mr, 1
  br i1 %ov, label %fail, label %ok
ok:
  %n = extractvalue { i64, i1 } %mr, 0
  ; sys_mmap returns zero-initialized pages on all targets
  %p = call ptr @g_malloc(i64 %n)
  ret ptr %p
fail:
  ret ptr null
}

define void @g_free(ptr %p) {
entry:
  %is_null = icmp eq ptr %p, null
  br i1 %is_null, label %done, label %do_free
do_free:
  %base = getelementptr i8, ptr %p, i64 -16
  %sz = load i64, ptr %base, align 8
  call i32 @sys_munmap(ptr %base, i64 %sz)
  br label %done
done:
  ret void
}

; -----------------------------------------------------------------------------
; Memory & string helpers
; -----------------------------------------------------------------------------
define ptr @g_memcpy(ptr %dst, ptr %src, i64 %n) {
entry:
  %r = call ptr @rt_memcpy(ptr %dst, ptr %src, i64 %n)
  ret ptr %r
}

define ptr @g_memset(ptr %dst, i32 %val, i64 %n) {
entry:
  %v8 = trunc i32 %val to i8
  %r = call ptr @rt_memset(ptr %dst, i8 %v8, i64 %n)
  ret ptr %r
}

define i64 @g_strlen(ptr %s) {
entry:
  %r = call i64 @rt_strlen(ptr %s)
  ret i64 %r
}

define i32 @g_strcmp(ptr %a, ptr %b) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %next ]
  %pa = getelementptr inbounds i8, ptr %a, i64 %i
  %pb = getelementptr inbounds i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa, align 1
  %cb = load i8, ptr %pb, align 1
  %eq = icmp eq i8 %ca, %cb
  br i1 %eq, label %chk0, label %diff
chk0:
  %is0 = icmp eq i8 %ca, 0
  br i1 %is0, label %same, label %next
next:
  %i1 = add i64 %i, 1
  br label %loop
same:
  ret i32 0
diff:
  %ua = zext i8 %ca to i32
  %ub = zext i8 %cb to i32
  %d = sub i32 %ua, %ub
  ret i32 %d
}

define i32 @g_strncmp(ptr %a, ptr %b, i64 %n) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %next ]
  %done = icmp uge i64 %i, %n
  br i1 %done, label %same, label %body
body:
  %pa = getelementptr inbounds i8, ptr %a, i64 %i
  %pb = getelementptr inbounds i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa, align 1
  %cb = load i8, ptr %pb, align 1
  %eq = icmp eq i8 %ca, %cb
  br i1 %eq, label %chk0, label %diff
chk0:
  %is0 = icmp eq i8 %ca, 0
  br i1 %is0, label %same, label %next
next:
  %i1 = add i64 %i, 1
  br label %loop
same:
  ret i32 0
diff:
  %ua = zext i8 %ca to i32
  %ub = zext i8 %cb to i32
  %d = sub i32 %ua, %ub
  ret i32 %d
}

define ptr @g_strchr(ptr %s, i32 %c) {
entry:
  %c8 = trunc i32 %c to i8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %next ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %ch = load i8, ptr %p, align 1
  %eq = icmp eq i8 %ch, %c8
  br i1 %eq, label %found, label %chk0
chk0:
  %is0 = icmp eq i8 %ch, 0
  br i1 %is0, label %none, label %next
next:
  %i1 = add i64 %i, 1
  br label %loop
found:
  ret ptr %p
none:
  ret ptr null
}

define ptr @g_strstr(ptr %hay, ptr %ndl) {
entry:
  %nlen = call i64 @rt_strlen(ptr %ndl)
  %empty = icmp eq i64 %nlen, 0
  br i1 %empty, label %ret_hay, label %outer
ret_hay:
  ret ptr %hay
outer:
  %i = phi i64 [ 0, %entry ], [ %i1, %outer_n ]
  %hp = getelementptr inbounds i8, ptr %hay, i64 %i
  %hc = load i8, ptr %hp, align 1
  %h0 = icmp eq i8 %hc, 0
  br i1 %h0, label %none, label %cmp
cmp:
  %r = call i32 @g_strncmp(ptr %hp, ptr %ndl, i64 %nlen)
  %ok = icmp eq i32 %r, 0
  br i1 %ok, label %found, label %outer_n
outer_n:
  %i1 = add i64 %i, 1
  br label %outer
found:
  ret ptr %hp
none:
  ret ptr null
}

@g_strtok_cur = internal global ptr null, align 8

define internal i1 @g_is_delim(i8 %c, ptr %delim) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %next ]
  %p = getelementptr inbounds i8, ptr %delim, i64 %i
  %d = load i8, ptr %p, align 1
  %is0 = icmp eq i8 %d, 0
  br i1 %is0, label %no, label %chk
chk:
  %eq = icmp eq i8 %c, %d
  br i1 %eq, label %yes, label %next
next:
  %i1 = add i64 %i, 1
  br label %loop
yes:
  ret i1 true
no:
  ret i1 false
}

define ptr @g_strtok(ptr %s, ptr %delim) {
entry:
  %has_s = icmp ne ptr %s, null
  %prev = load ptr, ptr @g_strtok_cur, align 8
  %cur0 = select i1 %has_s, ptr %s, ptr %prev
  %is_null = icmp eq ptr %cur0, null
  br i1 %is_null, label %none, label %skip
skip:
  %p = phi ptr [ %cur0, %entry ], [ %p1, %skip_n ]
  %c = load i8, ptr %p, align 1
  %is0 = icmp eq i8 %c, 0
  br i1 %is0, label %end_none, label %skip_chk
skip_chk:
  %isd = call i1 @g_is_delim(i8 %c, ptr %delim)
  br i1 %isd, label %skip_n, label %scan
skip_n:
  %p1 = getelementptr inbounds i8, ptr %p, i64 1
  br label %skip
scan:
  %q = phi ptr [ %p, %skip_chk ], [ %q1, %scan_n ]
  %qc = load i8, ptr %q, align 1
  %q0 = icmp eq i8 %qc, 0
  br i1 %q0, label %end_tok, label %scan_chk
scan_chk:
  %qd = call i1 @g_is_delim(i8 %qc, ptr %delim)
  br i1 %qd, label %cut_tok, label %scan_n
scan_n:
  %q1 = getelementptr inbounds i8, ptr %q, i64 1
  br label %scan
cut_tok:
  store i8 0, ptr %q, align 1
  %qn = getelementptr inbounds i8, ptr %q, i64 1
  store ptr %qn, ptr @g_strtok_cur, align 8
  ret ptr %p
end_tok:
  store ptr null, ptr @g_strtok_cur, align 8
  ret ptr %p
end_none:
  store ptr null, ptr @g_strtok_cur, align 8
  ret ptr null
none:
  ret ptr null
}

define i64 @g_strtol(ptr %s, ptr %endp, i32 %base) {
entry:
  br label %ws
ws:
  %i = phi i64 [ 0, %entry ], [ %i1, %ws_n ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %c = load i8, ptr %p, align 1
  %is_sp = icmp eq i8 %c, 32
  %is_tb = icmp eq i8 %c, 9
  %is_nl = icmp eq i8 %c, 10
  %is_cr = icmp eq i8 %c, 13
  %w1 = or i1 %is_sp, %is_tb
  %w2 = or i1 %is_nl, %is_cr
  %w = or i1 %w1, %w2
  br i1 %w, label %ws_n, label %sign
ws_n:
  %i1 = add i64 %i, 1
  br label %ws
sign:
  %is_neg = icmp eq i8 %c, 45
  %is_pos = icmp eq i8 %c, 43
  %has_sg = or i1 %is_neg, %is_pos
  %i_d0 = add i64 %i, 1
  %j0 = select i1 %has_sg, i64 %i_d0, i64 %i
  %b64 = sext i32 %base to i64
  %b_ok = icmp sge i64 %b64, 2
  %b = select i1 %b_ok, i64 %b64, i64 10
  br label %digits
digits:
  %j = phi i64 [ %j0, %sign ], [ %j1, %acc ]
  %val = phi i64 [ 0, %sign ], [ %val1, %acc ]
  %any = phi i1 [ false, %sign ], [ true, %acc ]
  %ovf = phi i1 [ false, %sign ], [ %ovf1, %acc ]
  %dp = getelementptr inbounds i8, ptr %s, i64 %j
  %dc = load i8, ptr %dp, align 1
  %ge0 = icmp uge i8 %dc, 48
  %le9 = icmp ule i8 %dc, 57
  %is_dig = and i1 %ge0, %le9
  br i1 %is_dig, label %d_num, label %chk_lo
d_num:
  %d0 = sub i8 %dc, 48
  %dv0 = zext i8 %d0 to i64
  br label %chk_b
chk_lo:
  %gea = icmp uge i8 %dc, 97
  %lef = icmp ule i8 %dc, 102
  %is_lo = and i1 %gea, %lef
  br i1 %is_lo, label %d_lo, label %chk_hi
d_lo:
  %d1 = sub i8 %dc, 87
  %dv1 = zext i8 %d1 to i64
  br label %chk_b
chk_hi:
  %geA = icmp uge i8 %dc, 65
  %leF = icmp ule i8 %dc, 70
  %is_hi = and i1 %geA, %leF
  br i1 %is_hi, label %d_hi, label %done
d_hi:
  %d2 = sub i8 %dc, 55
  %dv2 = zext i8 %d2 to i64
  br label %chk_b
chk_b:
  %dv = phi i64 [ %dv0, %d_num ], [ %dv1, %d_lo ], [ %dv2, %d_hi ]
  %ok_d = icmp slt i64 %dv, %b
  br i1 %ok_d, label %acc, label %done
acc:
  %mr = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %val, i64 %b)
  %vm = extractvalue { i64, i1 } %mr, 0
  %m_ov = extractvalue { i64, i1 } %mr, 1
  %ar = call { i64, i1 } @llvm.uadd.with.overflow.i64(i64 %vm, i64 %dv)
  %val1 = extractvalue { i64, i1 } %ar, 0
  %a_ov = extractvalue { i64, i1 } %ar, 1
  %ovf_step = or i1 %m_ov, %a_ov
  %ovf1 = or i1 %ovf, %ovf_step
  %j1 = add i64 %j, 1
  br label %digits
done:
  %has_ep = icmp ne ptr %endp, null
  br i1 %has_ep, label %set_ep, label %ret_v
set_ep:
  %ep_val = select i1 %any, ptr %dp, ptr %s
  store ptr %ep_val, ptr %endp, align 8
  br label %ret_v
ret_v:
  %max_abs = select i1 %is_neg, i64 -9223372036854775808, i64 9223372036854775807
  %gt_max = icmp ugt i64 %val, %max_abs
  %is_ovf = or i1 %ovf, %gt_max
  %nval = sub i64 0, %val
  %norm = select i1 %is_neg, i64 %nval, i64 %val
  %clamp = select i1 %is_neg, i64 -9223372036854775808, i64 9223372036854775807
  %res = select i1 %is_ovf, i64 %clamp, i64 %norm
  ret i64 %res
}

define i64 @g_atoll(ptr %s) {
entry:
  %r = call i64 @g_strtol(ptr %s, ptr null, i32 10)
  ret i64 %r
}

; -----------------------------------------------------------------------------
; FILE* shim (stores fd + 1 as opaque pointer; zero heap allocation)
; -----------------------------------------------------------------------------
define ptr @g_fopen(ptr %path, ptr %mode) {
entry:
  %m0 = load i8, ptr %mode, align 1
  %is_w = icmp eq i8 %m0, 119
  br i1 %is_w, label %open_w, label %chk_r
open_w:
  ; O_WRONLY|O_CREAT|O_TRUNC = 1|512|1024 = 1537
  br label %do_open
chk_r:
  %is_r = icmp eq i8 %m0, 114
  br i1 %is_r, label %open_r, label %fail
open_r:
  %p1 = getelementptr inbounds i8, ptr %mode, i64 1
  %m1 = load i8, ptr %p1, align 1
  %is_plus = icmp eq i8 %m1, 43
  %fl_r = select i1 %is_plus, i32 2, i32 0
  br label %do_open
do_open:
  %fl = phi i32 [ 1537, %open_w ], [ %fl_r, %open_r ]
  %fd = call i32 @sys_open(ptr %path, i32 %fl, i32 420)
  %ok = icmp sge i32 %fd, 0
  br i1 %ok, label %good, label %fail
good:
  %fd64 = zext i32 %fd to i64
  %enc = add i64 %fd64, 1
  %p = inttoptr i64 %enc to ptr
  ret ptr %p
fail:
  ret ptr null
}

define i32 @g_fclose(ptr %f) {
entry:
  %is_null = icmp eq ptr %f, null
  br i1 %is_null, label %ok, label %do_c
do_c:
  %enc = ptrtoint ptr %f to i64
  %fd64 = sub i64 %enc, 1
  %fd = trunc i64 %fd64 to i32
  %r = call i32 @sys_close(i32 %fd)
  ret i32 %r
ok:
  ret i32 0
}

define i32 @g_fseek(ptr %f, i64 %off, i32 %whence) {
entry:
  %is_null = icmp eq ptr %f, null
  br i1 %is_null, label %fail, label %do_seek
do_seek:
  %enc = ptrtoint ptr %f to i64
  %fd64 = sub i64 %enc, 1
  %fd = trunc i64 %fd64 to i32
  %r = call i64 @sys_lseek(i32 %fd, i64 %off, i32 %whence)
  %ok = icmp sge i64 %r, 0
  %rc = select i1 %ok, i32 0, i32 -1
  ret i32 %rc
fail:
  ret i32 -1
}

define i64 @g_ftell(ptr %f) {
entry:
  %is_null = icmp eq ptr %f, null
  br i1 %is_null, label %fail, label %do_tell
do_tell:
  %enc = ptrtoint ptr %f to i64
  %fd64 = sub i64 %enc, 1
  %fd = trunc i64 %fd64 to i32
  %r = call i64 @sys_lseek(i32 %fd, i64 0, i32 1)
  ret i64 %r
fail:
  ret i64 -1
}

define void @g_rewind(ptr %f) {
entry:
  %is_null = icmp eq ptr %f, null
  br i1 %is_null, label %done, label %do_rew
do_rew:
  %enc = ptrtoint ptr %f to i64
  %fd64 = sub i64 %enc, 1
  %fd = trunc i64 %fd64 to i32
  call i64 @sys_lseek(i32 %fd, i64 0, i32 0)
  br label %done
done:
  ret void
}

define i64 @g_fread(ptr %buf, i64 %sz, i64 %cnt, ptr %f) {
entry:
  %is_null = icmp eq ptr %f, null
  br i1 %is_null, label %ret0, label %chk_mul
chk_mul:
  %mr = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %sz, i64 %cnt)
  %ov = extractvalue { i64, i1 } %mr, 1
  %tot = extractvalue { i64, i1 } %mr, 0
  %is0 = icmp eq i64 %tot, 0
  %bad = or i1 %ov, %is0
  br i1 %bad, label %ret0, label %start
start:
  %enc = ptrtoint ptr %f to i64
  %fd64 = sub i64 %enc, 1
  %fd = trunc i64 %fd64 to i32
  br label %loop
loop:
  %got = phi i64 [ 0, %start ], [ %got1, %cont ]
  %rem = sub i64 %tot, %got
  %done = icmp eq i64 %rem, 0
  br i1 %done, label %fin, label %rd
rd:
  %p = getelementptr inbounds i8, ptr %buf, i64 %got
  %n = call i64 @sys_read(i32 %fd, ptr %p, i64 %rem)
  %ok = icmp sgt i64 %n, 0
  br i1 %ok, label %cont, label %chk_eintr
chk_eintr:
  %is_eintr = icmp eq i64 %n, -4
  br i1 %is_eintr, label %rd, label %fin
cont:
  %got1 = add i64 %got, %n
  br label %loop
fin:
  %res = udiv i64 %got, %sz
  ret i64 %res
ret0:
  ret i64 0
}

define i64 @g_fwrite(ptr %buf, i64 %sz, i64 %cnt, ptr %f) {
entry:
  %is_null = icmp eq ptr %f, null
  br i1 %is_null, label %ret0, label %chk_mul
chk_mul:
  %mr = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %sz, i64 %cnt)
  %ov = extractvalue { i64, i1 } %mr, 1
  %tot = extractvalue { i64, i1 } %mr, 0
  %is0 = icmp eq i64 %tot, 0
  %bad = or i1 %ov, %is0
  br i1 %bad, label %ret0, label %start
start:
  %enc = ptrtoint ptr %f to i64
  %fd64 = sub i64 %enc, 1
  %fd = trunc i64 %fd64 to i32
  br label %loop
loop:
  %put = phi i64 [ 0, %start ], [ %put1, %cont ]
  %rem = sub i64 %tot, %put
  %done = icmp eq i64 %rem, 0
  br i1 %done, label %fin, label %wr
wr:
  %p = getelementptr inbounds i8, ptr %buf, i64 %put
  %n = call i64 @sys_write(i32 %fd, ptr %p, i64 %rem)
  %ok = icmp sgt i64 %n, 0
  br i1 %ok, label %cont, label %chk_eintr
chk_eintr:
  %is_eintr = icmp eq i64 %n, -4
  br i1 %is_eintr, label %wr, label %fin
cont:
  %put1 = add i64 %put, %n
  br label %loop
fin:
  %res = udiv i64 %put, %sz
  ret i64 %res
ret0:
  ret i64 0
}

define i32 @g_fputs(ptr %s, ptr %f) {
entry:
  %len = call i64 @rt_strlen(ptr %s)
  %nw = call i64 @g_fwrite(ptr %s, i64 1, i64 %len, ptr %f)
  %ok = icmp eq i64 %nw, %len
  %rc = select i1 %ok, i32 0, i32 -1
  ret i32 %rc
}

define i32 @g_fputc(i32 %c, ptr %f) {
entry:
  %b = alloca i8, align 1
  %c8 = trunc i32 %c to i8
  store i8 %c8, ptr %b, align 1
  %nw = call i64 @g_fwrite(ptr %b, i64 1, i64 1, ptr %f)
  %ok = icmp eq i64 %nw, 1
  %rc = select i1 %ok, i32 %c, i32 -1
  ret i32 %rc
}

define i32 @g_fflush(ptr %f) {
entry:
  call void @io_flush_all()
  ret i32 0
}

; -----------------------------------------------------------------------------
; POSIX / OS shims
; -----------------------------------------------------------------------------
define i32 @g_access(ptr %path, i32 %mode) {
entry:
  %fd = call i32 @sys_open(ptr %path, i32 0, i32 0)
  %ok = icmp sge i32 %fd, 0
  br i1 %ok, label %yes, label %no
yes:
  call i32 @sys_close(i32 %fd)
  ret i32 0
no:
  ret i32 -1
}

define i32 @g_open_rw(ptr %path) {
entry:
  %fd = call i32 @sys_open(ptr %path, i32 2, i32 0)
  ret i32 %fd
}

define i32 @g_close(i32 %fd) {
entry:
  %r = call i32 @sys_close(i32 %fd)
  ret i32 %r
}

define i64 @g_write(i32 %fd, ptr %buf, i64 %n) {
entry:
  %r = call i64 @sys_write(i32 %fd, ptr %buf, i64 %n)
  ret i64 %r
}

define ptr @g_mmap_file(i32 %fd, i64 %len) {
entry:
  %p = call ptr @sys_mmap_file(i32 %fd, i64 %len)
  ret ptr %p
}

define i32 @g_munmap(ptr %p, i64 %len) {
entry:
  %r = call i32 @sys_munmap(ptr %p, i64 %len)
  ret i32 %r
}

define i32 @g_mkdir(ptr %path, i16 %mode) {
entry:
  %r = call i32 @sys_mkdir(ptr %path)
  ret i32 %r
}

define i32 @g_unlink(ptr %path) {
entry:
  %r = call i32 @sys_unlink(ptr %path)
  ret i32 %r
}

define i32 @g_rename(ptr %oldp, ptr %newp) {
entry:
  %r = call i32 @sys_rename(ptr %oldp, ptr %newp)
  ret i32 %r
}

define i32 @g_usleep(i32 %us) {
entry:
  call void @sys_sleep_us(i32 %us)
  ret i32 0
}

define i64 @g_time_us() {
entry:
  %t = call i64 @sys_time_us()
  ret i64 %t
}

define i32 @g_system(ptr %cmd) {
entry:
  call void @io_flush_all()
  %r = call i32 @sys_system(ptr %cmd)
  ret i32 %r
}

; -----------------------------------------------------------------------------
; Bounded string builder %GStr (no va_arg, 100% ABI-safe across all 8 targets)
; -----------------------------------------------------------------------------
define void @gs_init(ptr %gs, ptr %buf, i64 %cap) {
entry:
  %p0 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 0
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %p2 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 2
  store ptr %buf, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  store i64 %cap, ptr %p2, align 8
  ret void
}

define void @gs_ch(ptr %gs, i8 %c) {
entry:
  %p0 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 0
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %p2 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 2
  %pos = load i64, ptr %p1, align 8
  %cap = load i64, ptr %p2, align 8
  %lim = sub i64 %cap, 1
  %ok = icmp slt i64 %pos, %lim
  br i1 %ok, label %put, label %done
put:
  %buf = load ptr, ptr %p0, align 8
  %dp = getelementptr inbounds i8, ptr %buf, i64 %pos
  store i8 %c, ptr %dp, align 1
  %pos1 = add i64 %pos, 1
  store i64 %pos1, ptr %p1, align 8
  br label %done
done:
  ret void
}

define void @gs_str(ptr %gs, ptr %s, i64 %len) {
entry:
  %p0 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 0
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %p2 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 2
  %pos = load i64, ptr %p1, align 8
  %cap = load i64, ptr %p2, align 8
  %lim = sub i64 %cap, 1
  %avail = sub i64 %lim, %pos
  %ok = icmp sgt i64 %avail, 0
  br i1 %ok, label %copy, label %done
copy:
  %lt = icmp slt i64 %len, %avail
  %n = select i1 %lt, i64 %len, i64 %avail
  %nz = icmp sgt i64 %n, 0
  br i1 %nz, label %do_cp, label %done
do_cp:
  %buf = load ptr, ptr %p0, align 8
  %dp = getelementptr inbounds i8, ptr %buf, i64 %pos
  call ptr @rt_memcpy(ptr %dp, ptr %s, i64 %n)
  %pos1 = add i64 %pos, %n
  store i64 %pos1, ptr %p1, align 8
  br label %done
done:
  ret void
}

define void @gs_cstr(ptr %gs, ptr %s) {
entry:
  %is_null = icmp eq ptr %s, null
  br i1 %is_null, label %done, label %go
go:
  %len = call i64 @rt_strlen(ptr %s)
  call void @gs_str(ptr %gs, ptr %s, i64 %len)
  br label %done
done:
  ret void
}

define void @gs_end(ptr %gs) {
entry:
  %p0 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 0
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %p2 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 2
  %cap = load i64, ptr %p2, align 8
  %ok = icmp sgt i64 %cap, 0
  br i1 %ok, label %put, label %done
put:
  %pos = load i64, ptr %p1, align 8
  %buf = load ptr, ptr %p0, align 8
  %dp = getelementptr inbounds i8, ptr %buf, i64 %pos
  store i8 0, ptr %dp, align 1
  br label %done
done:
  ret void
}

define void @gs_u64(ptr %gs, i64 %v) {
entry:
  %tmp = alloca [24 x i8], align 1
  %is0 = icmp eq i64 %v, 0
  br i1 %is0, label %z, label %loop
z:
  call void @gs_ch(ptr %gs, i8 48)
  ret void
loop:
  %cur = phi i64 [ %v, %entry ], [ %nxt, %loop ]
  %cnt = phi i64 [ 0, %entry ], [ %cnt1, %loop ]
  %rem = urem i64 %cur, 10
  %d = add i64 %rem, 48
  %d8 = trunc i64 %d to i8
  %tp = getelementptr inbounds [24 x i8], ptr %tmp, i64 0, i64 %cnt
  store i8 %d8, ptr %tp, align 1
  %nxt = udiv i64 %cur, 10
  %cnt1 = add i64 %cnt, 1
  %more = icmp ne i64 %nxt, 0
  br i1 %more, label %loop, label %emit
emit:
  %k = phi i64 [ %cnt1, %loop ], [ %k1, %emit ]
  %k1 = sub i64 %k, 1
  %ep = getelementptr inbounds [24 x i8], ptr %tmp, i64 0, i64 %k1
  %ec = load i8, ptr %ep, align 1
  call void @gs_ch(ptr %gs, i8 %ec)
  %em = icmp ne i64 %k1, 0
  br i1 %em, label %emit, label %done
done:
  ret void
}

define void @gs_i64(ptr %gs, i64 %v) {
entry:
  %neg = icmp slt i64 %v, 0
  br i1 %neg, label %do_neg, label %do_pos
do_neg:
  call void @gs_ch(ptr %gs, i8 45)
  %nv = sub i64 0, %v
  call void @gs_u64(ptr %gs, i64 %nv)
  ret void
do_pos:
  call void @gs_u64(ptr %gs, i64 %v)
  ret void
}

@.gr_hex = private unnamed_addr constant [17 x i8] c"0123456789abcdef\00"

define void @gs_hex16(ptr %gs, i64 %v) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %loop ]
  %i_sub = sub i64 15, %i
  %sh = shl i64 %i_sub, 2
  %nib0 = lshr i64 %v, %sh
  %nib = and i64 %nib0, 15
  %hp = getelementptr inbounds [17 x i8], ptr @.gr_hex, i64 0, i64 %nib
  %hc = load i8, ptr %hp, align 1
  call void @gs_ch(ptr %gs, i8 %hc)
  %i1 = add i64 %i, 1
  %more = icmp ult i64 %i1, 16
  br i1 %more, label %loop, label %done
done:
  ret void
}

define void @gs_f2(ptr %gs, double %v) {
entry:
  %neg = fcmp olt double %v, 0.0
  %av = select i1 %neg, double 0.0, double %v
  %s0 = fmul double %av, 100.0
  %s1 = fadd double %s0, 0.5
  %iv = fptoui double %s1 to i64
  %whole = udiv i64 %iv, 100
  %frac = urem i64 %iv, 100
  call void @gs_u64(ptr %gs, i64 %whole)
  call void @gs_ch(ptr %gs, i8 46)
  %d1 = udiv i64 %frac, 10
  %d2 = urem i64 %frac, 10
  %c1 = add i64 %d1, 48
  %c2 = add i64 %d2, 48
  %b1 = trunc i64 %c1 to i8
  %b2 = trunc i64 %c2 to i8
  call void @gs_ch(ptr %gs, i8 %b1)
  call void @gs_ch(ptr %gs, i8 %b2)
  ret void
}

define void @gs_f3(ptr %gs, double %v) {
entry:
  %neg = fcmp olt double %v, 0.0
  %av = select i1 %neg, double 0.0, double %v
  %s0 = fmul double %av, 1000.0
  %s1 = fadd double %s0, 0.5
  %iv = fptoui double %s1 to i64
  %whole = udiv i64 %iv, 1000
  %frac = urem i64 %iv, 1000
  call void @gs_u64(ptr %gs, i64 %whole)
  call void @gs_ch(ptr %gs, i8 46)
  %d1 = udiv i64 %frac, 100
  %r1 = urem i64 %frac, 100
  %d2 = udiv i64 %r1, 10
  %d3 = urem i64 %r1, 10
  %b1 = trunc i64 %d1 to i8
  %b2 = trunc i64 %d2 to i8
  %b3 = trunc i64 %d3 to i8
  %c1 = add i8 %b1, 48
  %c2 = add i8 %b2, 48
  %c3 = add i8 %b3, 48
  call void @gs_ch(ptr %gs, i8 %c1)
  call void @gs_ch(ptr %gs, i8 %c2)
  call void @gs_ch(ptr %gs, i8 %c3)
  ret void
}

; -----------------------------------------------------------------------------
; High-level fixed-arity print & format functions
; -----------------------------------------------------------------------------
define void @gf_print_cstr(ptr %s) {
entry:
  call void @io_write_cstr(i32 1, ptr %s)
  ret void
}

@.gr_st1 = private unnamed_addr constant [20 x i8] c" states generated, \00"
@.gr_st2 = private unnamed_addr constant [49 x i8] c" distinct states found, 0 states left on queue.\0A\00"

define void @gf_print_stats(i64 %gen, i64 %dist) {
entry:
  %buf = alloca [160 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 160)
  call void @gs_u64(ptr %gs, i64 %gen)
  call void @gs_str(ptr %gs, ptr @.gr_st1, i64 19)
  call void @gs_u64(ptr %gs, i64 %dist)
  call void @gs_str(ptr %gs, ptr @.gr_st2, i64 48)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

@.gr_dp1 = private unnamed_addr constant [49 x i8] c"The depth of the complete state graph search is \00"
@.gr_dp2 = private unnamed_addr constant [3 x i8] c".\0A\00"

define void @gf_print_depth(i32 %d) {
entry:
  %buf = alloca [96 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 96)
  call void @gs_str(ptr %gs, ptr @.gr_dp1, i64 48)
  %d64 = zext i32 %d to i64
  call void @gs_u64(ptr %gs, i64 %d64)
  call void @gs_str(ptr %gs, ptr @.gr_dp2, i64 2)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

@.gr_tm1 = private unnamed_addr constant [18 x i8] c"GPU kernel time: \00"
@.gr_tm2 = private unnamed_addr constant [6 x i8] c" ms (\00"
@.gr_tm3 = private unnamed_addr constant [27 x i8] c"M states/s) [Vulkan/MLIR: \00"
@.gr_tm4 = private unnamed_addr constant [3 x i8] c"]\0A\00"

define void @gf_print_gpu_tm(double %ms, double %msps, ptr %dev) {
entry:
  %buf = alloca [384 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 384)
  call void @gs_str(ptr %gs, ptr @.gr_tm1, i64 17)
  call void @gs_f3(ptr %gs, double %ms)
  call void @gs_str(ptr %gs, ptr @.gr_tm2, i64 5)
  call void @gs_f2(ptr %gs, double %msps)
  call void @gs_str(ptr %gs, ptr @.gr_tm3, i64 26)
  call void @gs_cstr(ptr %gs, ptr %dev)
  call void @gs_str(ptr %gs, ptr @.gr_tm4, i64 2)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

@.gr_in1 = private unnamed_addr constant [18 x i8] c"Error: Invariant \00"
@.gr_in2 = private unnamed_addr constant [15 x i8] c" is violated.\0A\00"

define void @gf_print_inv_nm(i32 %len, ptr %p) {
entry:
  %buf = alloca [256 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 256)
  call void @gs_str(ptr %gs, ptr @.gr_in1, i64 17)
  %l64 = sext i32 %len to i64
  call void @gs_str(ptr %gs, ptr %p, i64 %l64)
  call void @gs_str(ptr %gs, ptr @.gr_in2, i64 14)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

@.gr_vv1 = private unnamed_addr constant [4 x i8] c"/\5C \00"
@.gr_vv2 = private unnamed_addr constant [4 x i8] c" = \00"

define void @gf_print_viol_var(i32 %len, ptr %p, i32 %val) {
entry:
  %buf = alloca [256 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 256)
  call void @gs_str(ptr %gs, ptr @.gr_vv1, i64 3)
  %l64 = sext i32 %len to i64
  call void @gs_str(ptr %gs, ptr %p, i64 %l64)
  call void @gs_str(ptr %gs, ptr @.gr_vv2, i64 3)
  %v64 = sext i32 %val to i64
  call void @gs_i64(ptr %gs, i64 %v64)
  call void @gs_ch(ptr %gs, i8 10)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

@.gr_vf1 = private unnamed_addr constant [5 x i8] c"/\5C v\00"

define void @gf_print_viol_var_fb(i64 %k, i32 %val) {
entry:
  %buf = alloca [128 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 128)
  call void @gs_str(ptr %gs, ptr @.gr_vf1, i64 4)
  call void @gs_i64(ptr %gs, i64 %k)
  call void @gs_str(ptr %gs, ptr @.gr_vv2, i64 3)
  %v64 = sext i32 %val to i64
  call void @gs_i64(ptr %gs, i64 %v64)
  call void @gs_ch(ptr %gs, i8 10)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

@.gr_sm1 = private unnamed_addr constant [32 x i8] c"IronTLA GPU SMT (Vulkan/MLIR): \00"
@.gr_sm2 = private unnamed_addr constant [13 x i8] c" threads on \00"
@.gr_sm3 = private unnamed_addr constant [5 x i8] c" in \00"
@.gr_sm4 = private unnamed_addr constant [14 x i8] c" ms (witness=\00"
@.gr_sm5 = private unnamed_addr constant [3 x i8] c")\0A\00"

define void @gf_print_smt_log(i32 %nt, ptr %dev, double %dt, ptr %lbl) {
entry:
  %buf = alloca [384 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 384)
  call void @gs_str(ptr %gs, ptr @.gr_sm1, i64 31)
  %n64 = sext i32 %nt to i64
  call void @gs_i64(ptr %gs, i64 %n64)
  call void @gs_str(ptr %gs, ptr @.gr_sm2, i64 12)
  call void @gs_cstr(ptr %gs, ptr %dev)
  call void @gs_str(ptr %gs, ptr @.gr_sm3, i64 4)
  call void @gs_f2(ptr %gs, double %dt)
  call void @gs_str(ptr %gs, ptr @.gr_sm4, i64 13)
  call void @gs_cstr(ptr %gs, ptr %lbl)
  call void @gs_str(ptr %gs, ptr @.gr_sm5, i64 2)
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call void @io_write_str(i32 1, ptr %buf, i64 %n)
  ret void
}

define void @gf_print_labeled_path(ptr %pfx, ptr %path) {
entry:
  call void @io_write_cstr(i32 1, ptr %pfx)
  call void @io_write_cstr(i32 1, ptr %path)
  %nl = alloca i8, align 1
  store i8 10, ptr %nl, align 1
  call void @io_write_str(i32 1, ptr %nl, i64 1)
  ret void
}

define void @gf_fmt_s_s(ptr %out, i64 %cap, ptr %a, ptr %b) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_cstr(ptr %gs, ptr %a)
  call void @gs_cstr(ptr %gs, ptr %b)
  call void @gs_end(ptr %gs)
  ret void
}

define void @gf_fmt_cache_hex(ptr %out, i64 %cap, ptr %dir, i64 %hash, ptr %ext) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_cstr(ptr %gs, ptr %dir)
  call void @gs_ch(ptr %gs, i8 47)
  call void @gs_hex16(ptr %gs, i64 %hash)
  call void @gs_cstr(ptr %gs, ptr %ext)
  call void @gs_end(ptr %gs)
  ret void
}

define void @gf_fmt_cache_hex_nonce(ptr %out, i64 %cap, ptr %dir, i64 %hash, i64 %nonce, ptr %ext) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_cstr(ptr %gs, ptr %dir)
  call void @gs_ch(ptr %gs, i8 47)
  call void @gs_hex16(ptr %gs, i64 %hash)
  call void @gs_ch(ptr %gs, i8 95)
  call void @gs_hex16(ptr %gs, i64 %nonce)
  call void @gs_cstr(ptr %gs, ptr %ext)
  call void @gs_end(ptr %gs)
  ret void
}

@.gr_cz1 = private unnamed_addr constant [14 x i8] c"      %cas_z_\00"
@.gr_cz2 = private unnamed_addr constant [27 x i8] c" = spirv.Constant 0 : i32\0A\00"
@.gr_cza = private unnamed_addr constant [10 x i8] c", %cas_z_\00"

define void @gf_fprint_cas_z(ptr %f, i32 %id, i32 %is_arg) {
entry:
  %buf = alloca [96 x i8], align 1
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %buf, i64 96)
  %i64 = sext i32 %id to i64
  %a = icmp ne i32 %is_arg, 0
  br i1 %a, label %arg, label %def
arg:
  call void @gs_str(ptr %gs, ptr @.gr_cza, i64 9)
  call void @gs_i64(ptr %gs, i64 %i64)
  br label %wr
def:
  call void @gs_str(ptr %gs, ptr @.gr_cz1, i64 13)
  call void @gs_i64(ptr %gs, i64 %i64)
  call void @gs_str(ptr %gs, ptr @.gr_cz2, i64 26)
  br label %wr
wr:
  %p1 = getelementptr inbounds %GStr, ptr %gs, i32 0, i32 1
  %n = load i64, ptr %p1, align 8
  call i64 @g_fwrite(ptr %buf, i64 1, i64 %n, ptr %f)
  ret void
}

; Shell command builders (matching original compile_mlir_to_spv / nvptx / rocdl)
@.gr_q     = private unnamed_addr constant [2 x i8] c"\22\00"
@.gr_sp1_0 = private unnamed_addr constant [26 x i8] c"if grep -q 'func.func @' \00"
@.gr_sp1_1 = private unnamed_addr constant [8 x i8] c"; then \00"
@.gr_sp1_2 = private unnamed_addr constant [249 x i8] c" --pass-pipeline=\22builtin.module(gpu.module(lift-cf-to-scf,canonicalize,cse,inline,symbol-dce,canonicalize,cse))\22 | sed -e 's/func\\.func @/gpu.func @/g' -e 's/) attributes {/) kernel attributes {/g' -e 's/^\\([[:space:]]*\\)return$/\\1gpu.return/g' | \00"
@.gr_sp1_3 = private unnamed_addr constant [156 x i8] c" --pass-pipeline=\22builtin.module(gpu.module(map-memref-spirv-storage-class),convert-gpu-to-spirv,spirv.module(spirv-lower-abi-attrs,spirv-update-vce))\22 -o \00"
@.gr_sp1_4 = private unnamed_addr constant [8 x i8] c"; else \00"
@.gr_sp1_5 = private unnamed_addr constant [113 x i8] c" --pass-pipeline=\22builtin.module(convert-gpu-to-spirv,spirv.module(spirv-lower-abi-attrs,spirv-update-vce))\22 -o \00"
@.gr_sp1_6 = private unnamed_addr constant [5 x i8] c"; fi\00"

define internal void @gs_quoted(ptr %gs, ptr %s) {
entry:
  %os = call i32 @sys_os_id()
  %is_posix = icmp ne i32 %os, 3
  call void @gs_ch(ptr %gs, i8 34)
  %is_null = icmp eq ptr %s, null
  br i1 %is_null, label %close, label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %next ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %ch = load i8, ptr %p, align 1
  %is0 = icmp eq i8 %ch, 0
  br i1 %is0, label %close, label %chk_esc
chk_esc:
  br i1 %is_posix, label %chk_meta, label %emit
chk_meta:
  %is_q = icmp eq i8 %ch, 34
  %is_bs = icmp eq i8 %ch, 92
  %is_dl = icmp eq i8 %ch, 36
  %is_bt = icmp eq i8 %ch, 96
  %m1 = or i1 %is_q, %is_bs
  %m2 = or i1 %is_dl, %is_bt
  %need_esc = or i1 %m1, %m2
  br i1 %need_esc, label %esc, label %emit
esc:
  call void @gs_ch(ptr %gs, i8 92)
  br label %emit
emit:
  call void @gs_ch(ptr %gs, i8 %ch)
  br label %next
next:
  %i1 = add i64 %i, 1
  br label %loop
close:
  call void @gs_ch(ptr %gs, i8 34)
  ret void
}

define void @gf_fmt_cmd_spv1(ptr %out, i64 %cap, ptr %mlir, ptr %mopt, ptr %m1) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_0)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_1)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_ch(ptr %gs, i8 32)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_2)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_3)
  call void @gs_quoted(ptr %gs, ptr %m1)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_4)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_ch(ptr %gs, i8 32)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_5)
  call void @gs_quoted(ptr %gs, ptr %m1)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_6)
  call void @gs_end(ptr %gs)
  ret void
}

@.gr_sp2_1 = private unnamed_addr constant [41 x i8] c" --no-implicit-module --serialize-spirv \00"
@.gr_sp2_2 = private unnamed_addr constant [5 x i8] c" -o \00"

define void @gf_fmt_cmd_spv2(ptr %out, i64 %cap, ptr %mtr, ptr %m2, ptr %tmp) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_quoted(ptr %gs, ptr %mtr)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp2_1)
  call void @gs_quoted(ptr %gs, ptr %m2)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp2_2)
  call void @gs_quoted(ptr %gs, ptr %tmp)
  call void @gs_end(ptr %gs)
  ret void
}

@.gr_nv_2 = private unnamed_addr constant [256 x i8] c" --pass-pipeline=\22builtin.module(gpu.module(lift-cf-to-scf,inline,symbol-dce,canonicalize,cse))\22 | sed -e 's/func\\.func @/gpu.func @/g' -e 's/) attributes {/) kernel attributes {/g' -e 's/^\\([[:space:]]*\\)return$/\\1gpu.return/g' -e 's/, 6>/>/g'; else cat \00"
@.gr_nv_3 = private unnamed_addr constant [8 x i8] c"; fi | \00"
@.gr_nv_4 = private unnamed_addr constant [180 x i8] c" --pass-pipeline=\22builtin.module(nvvm-attach-target{chip=sm_80},convert-scf-to-cf,gpu.module(convert-gpu-to-nvvm,reconcile-unrealized-casts),gpu-module-to-binary{format=isa})\22 -o \00"

define void @gf_fmt_cmd_nvptx(ptr %out, i64 %cap, ptr %mlir, ptr %mopt, ptr %outp) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_0)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_1)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_ch(ptr %gs, i8 32)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_nv_2)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_nv_3)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_cstr(ptr %gs, ptr @.gr_nv_4)
  call void @gs_quoted(ptr %gs, ptr %outp)
  call void @gs_end(ptr %gs)
  ret void
}

@.gr_rc_2 = private unnamed_addr constant [259 x i8] c" --pass-pipeline=\22builtin.module(gpu.module(lift-cf-to-scf,inline,symbol-dce,canonicalize,cse))\22 | sed -e 's/func\\.func @/gpu.func @/g' -e 's/) attributes {/) kernel attributes {/g' -e 's/^\\([[:space:]]*\\)return$/\\1gpu.return/g' -e 's/, 6>/, 5>/g'; else cat \00"
@.gr_rc_4 = private unnamed_addr constant [117 x i8] c" --pass-pipeline=\22builtin.module(convert-scf-to-cf,gpu.module(convert-gpu-to-rocdl,reconcile-unrealized-casts))\22 -o \00"
@.gr_rc2_1 = private unnamed_addr constant [40 x i8] c" --no-implicit-module --mlir-to-llvmir \00"
@.gr_rc2_2 = private unnamed_addr constant [4 x i8] c" | \00"
@.gr_rc2_3 = private unnamed_addr constant [36 x i8] c" -O3 -march=amdgcn -mcpu=gfx90a -o \00"

define void @gf_fmt_cmd_roc1(ptr %out, i64 %cap, ptr %mlir, ptr %mopt, ptr %r1) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_0)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_sp1_1)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_ch(ptr %gs, i8 32)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_rc_2)
  call void @gs_quoted(ptr %gs, ptr %mlir)
  call void @gs_cstr(ptr %gs, ptr @.gr_nv_3)
  call void @gs_quoted(ptr %gs, ptr %mopt)
  call void @gs_cstr(ptr %gs, ptr @.gr_rc_4)
  call void @gs_quoted(ptr %gs, ptr %r1)
  call void @gs_end(ptr %gs)
  ret void
}

define void @gf_fmt_cmd_roc2(ptr %out, i64 %cap, ptr %mtr, ptr %r2, ptr %llc, ptr %outs) {
entry:
  %gs = alloca %GStr, align 8
  call void @gs_init(ptr %gs, ptr %out, i64 %cap)
  call void @gs_quoted(ptr %gs, ptr %mtr)
  call void @gs_cstr(ptr %gs, ptr @.gr_rc2_1)
  call void @gs_quoted(ptr %gs, ptr %r2)
  call void @gs_cstr(ptr %gs, ptr @.gr_rc2_2)
  call void @gs_quoted(ptr %gs, ptr %llc)
  call void @gs_cstr(ptr %gs, ptr @.gr_rc2_3)
  call void @gs_quoted(ptr %gs, ptr %outs)
  call void @gs_end(ptr %gs)
  ret void
}
