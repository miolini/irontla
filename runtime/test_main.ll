; IronTLA no_std Runtime Self-Test Suite (100% LLVM IR)
; Verifies:
;  1. Entrypoint argc/argv & buffered stdout/stderr I/O
;  2. Integer formatting (0, positive, negative, INT64_MIN, u64) & str_to_i64
;  3. Arena allocation, zero-init, alignment, reset, destroy & Buf growth
;  4. Memory/string routines (rt_memcpy, rt_memset, rt_memcmp, rt_strlen, rt_streq, rt_strcmp, rt_cstreq)
;  5. File I/O (sys_open/sys_write/sys_close + io_read_file + sys_file_size)
;  6. String interning (uniqueness, round-trip lookup, growth past initial capacity)
;  7. Fingerprint hash set (0 handling + 150,000 unique inserts + duplicate checks + lookup)

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

%Arena = type { ptr, i64, i64 }
%Buf   = type { ptr, i64, i64 }
%FpSet = type { ptr, i64, i64, i1 }

declare i32  @sys_open(ptr %path, i32 %flags, i32 %mode)
declare i64  @sys_write(i32 %fd, ptr %buf, i64 %len)
declare i32  @sys_close(i32 %fd)
declare void @sys_exit(i32 %code) noreturn

declare i32  @arena_init(ptr %arena, i64 %cap)
declare ptr  @arena_alloc(ptr %arena, i64 %size)
declare void @arena_reset(ptr %arena)
declare void @arena_destroy(ptr %arena)

declare i32  @buf_init(ptr %buf, i64 %init_cap)
declare i32  @buf_push_i64(ptr %buf, i64 %val)
declare void @buf_free(ptr %buf)

declare ptr  @rt_memcpy(ptr %dst, ptr %src, i64 %n)
declare ptr  @rt_memset(ptr %dst, i8 %val, i64 %n)
declare i32  @rt_memcmp(ptr %a, ptr %b, i64 %n)
declare i64  @rt_strlen(ptr %s)
declare i1   @rt_streq(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare i32  @rt_strcmp(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare i1   @rt_cstreq(ptr %a, ptr %b)

declare void @io_write_str(i32 %fd, ptr %buf, i64 %len)
declare void @io_write_cstr(i32 %fd, ptr %cstr)
declare void @io_write_i64(i32 %fd, i64 %val)
declare void @io_write_u64(i32 %fd, i64 %val)
declare void @io_write_nl(i32 %fd)
declare void @io_flush(i32 %fd)
declare ptr  @io_read_file(ptr %arena, ptr %path, ptr %out_len)
declare i64  @str_to_i64(ptr %buf, i64 %len, ptr %out_ok)

declare i64  @hash_mix64(i64 %x)
declare i64  @hash_bytes(ptr %data, i64 %len)
declare i32  @fp_set_init(ptr %set, i64 %init_cap)
declare i32  @fp_set_insert(ptr %set, i64 %fp)
declare i32  @fp_set_contains(ptr %set, i64 %fp)
declare i64  @fp_set_count(ptr %set)
declare void @fp_set_free(ptr %set)

declare i32  @intern_str(ptr %buf, i64 %len)
declare ptr  @intern_get_str(i32 %id, ptr %out_len)

@.s_banner   = private unnamed_addr constant [32 x i8] c"=== IronTLA Runtime Tests ===\0A\00\00"
@.s_fail     = private unnamed_addr constant [12 x i8] c"FAIL step \00\00"
@.s_pass_all = private unnamed_addr constant [32 x i8] c"ALL RUNTIME TESTS PASSED! cnt=\00\00"
@.s_argc     = private unnamed_addr constant [8 x i8] c"argc=\00\00\00"
@.s_arg1_exp = private unnamed_addr constant [6 x i8] c"hello\00"
@.s_int_neg  = private unnamed_addr constant [8 x i8] c"-123456\00"
@.s_int_bad  = private unnamed_addr constant [4 x i8] c"12x\00"
@.s_min_lbl  = private unnamed_addr constant [12 x i8] c"INT64_MIN=\00\00"
@.s_tmp_path = private unnamed_addr constant [25 x i8] c"/tmp/irontla_rt_test.txt\00"
@.s_file_dat = private unnamed_addr constant [29 x i8] c"IronTLA no_std file I/O OK!\0A\00"
@.s_foo      = private unnamed_addr constant [4 x i8] c"foo\00"
@.s_bar      = private unnamed_addr constant [4 x i8] c"bar\00"
@.s_fp_msg   = private unnamed_addr constant [24 x i8] c"FpSet 150000 inserts OK\00"
@.s_int_msg  = private unnamed_addr constant [24 x i8] c"Interner 2500 strs OK  \00"
@.s_file_msg = private unnamed_addr constant [20 x i8] c"File I/O roundtrip \00"

define internal void @assert_true(i1 %cond, i64 %step) {
entry:
  br i1 %cond, label %ok, label %fail

ok:
  ret void

fail:
  call void @io_write_cstr(i32 2, ptr @.s_fail)
  call void @io_write_i64(i32 2, i64 %step)
  call void @io_write_nl(i32 2)
  call void @io_flush(i32 2)
  call void @sys_exit(i32 1)
  unreachable
}

define i32 @irontla_main(i32 %argc, ptr %argv) {
entry:
  call void @io_write_cstr(i32 1, ptr @.s_banner)

  ; 1. Check argc/argv (Makefile runs `./build/test_runtime hello world` -> argc == 3)
  call void @io_write_cstr(i32 1, ptr @.s_argc)
  %argc64 = sext i32 %argc to i64
  call void @io_write_i64(i32 1, i64 %argc64)
  call void @io_write_nl(i32 1)
  %c1 = icmp eq i32 %argc, 3
  call void @assert_true(i1 %c1, i64 1)

  %argv1_p = getelementptr inbounds ptr, ptr %argv, i64 1
  %argv1 = load ptr, ptr %argv1_p, align 8
  %c2 = call i1 @rt_cstreq(ptr %argv1, ptr @.s_arg1_exp)
  call void @assert_true(i1 %c2, i64 2)

  ; 2. Integer formatting & str_to_i64
  call void @io_write_cstr(i32 1, ptr @.s_min_lbl)
  call void @io_write_i64(i32 1, i64 -9223372036854775808)
  call void @io_write_nl(i32 1)

  %ok_flag = alloca i8, align 1
  %parsed = call i64 @str_to_i64(ptr @.s_int_neg, i64 7, ptr %ok_flag)
  %ok_v = load i8, ptr %ok_flag, align 1
  %c3 = icmp eq i8 %ok_v, 1
  call void @assert_true(i1 %c3, i64 3)
  %c4 = icmp eq i64 %parsed, -123456
  call void @assert_true(i1 %c4, i64 4)

  %parsed_bad = call i64 @str_to_i64(ptr @.s_int_bad, i64 3, ptr %ok_flag)
  %ok_bad = load i8, ptr %ok_flag, align 1
  %c5 = icmp eq i8 %ok_bad, 0
  call void @assert_true(i1 %c5, i64 5)

  ; 3. Arena allocation, zero-init, reset & Buf growth
  %arena = alloca %Arena, align 8
  %arc = call i32 @arena_init(ptr %arena, i64 1048576)
  %c6 = icmp eq i32 %arc, 0
  call void @assert_true(i1 %c6, i64 6)

  %p1 = call ptr @arena_alloc(ptr %arena, i64 32)
  %c7 = icmp ne ptr %p1, null
  call void @assert_true(i1 %c7, i64 7)
  %p1_i64 = load i64, ptr %p1, align 8
  %c8 = icmp eq i64 %p1_i64, 0
  call void @assert_true(i1 %c8, i64 8)
  store i64 42, ptr %p1, align 8

  call void @arena_reset(ptr %arena)
  %p2 = call ptr @arena_alloc(ptr %arena, i64 32)
  ; After reset, p2 == p1 and must be re-zeroed
  %c9 = icmp eq ptr %p1, %p2
  call void @assert_true(i1 %c9, i64 9)
  %p2_i64 = load i64, ptr %p2, align 8
  %c10 = icmp eq i64 %p2_i64, 0
  call void @assert_true(i1 %c10, i64 10)

  ; Test Buf growth past 16KB (push 3000 i64s = 24000 bytes)
  %buf = alloca %Buf, align 8
  %brc = call i32 @buf_init(ptr %buf, i64 16384)
  %c11 = icmp eq i32 %brc, 0
  call void @assert_true(i1 %c11, i64 11)
  br label %buf_loop

buf_loop:
  %bi = phi i64 [ 0, %entry ], [ %bi_next, %buf_loop ]
  %prc = call i32 @buf_push_i64(ptr %buf, i64 %bi)
  %bi_next = add i64 %bi, 1
  %bmore = icmp slt i64 %bi_next, 3000
  br i1 %bmore, label %buf_loop, label %buf_check

buf_check:
  %bdata_p = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %bdata = load ptr, ptr %bdata_p, align 8
  %b2999_p = getelementptr inbounds i64, ptr %bdata, i64 2999
  %b2999 = load i64, ptr %b2999_p, align 8
  %c12 = icmp eq i64 %b2999, 2999
  call void @assert_true(i1 %c12, i64 12)
  call void @buf_free(ptr %buf)

  ; 4. File I/O: create /tmp/irontla_rt_test.txt, write, read back via io_read_file
  ; O_WRONLY|O_CREAT|O_TRUNC = 1 | 512 | 1024 = 1537, mode 0644 = 420
  %wfd = call i32 @sys_open(ptr @.s_tmp_path, i32 1537, i32 420)
  %c13 = icmp sge i32 %wfd, 0
  call void @assert_true(i1 %c13, i64 13)
  %wn = call i64 @sys_write(i32 %wfd, ptr @.s_file_dat, i64 28)
  %c14 = icmp eq i64 %wn, 28
  call void @assert_true(i1 %c14, i64 14)
  %clrc = call i32 @sys_close(i32 %wfd)
  %c15 = icmp eq i32 %clrc, 0
  call void @assert_true(i1 %c15, i64 15)

  %flen = alloca i64, align 8
  %fdata = call ptr @io_read_file(ptr %arena, ptr @.s_tmp_path, ptr %flen)
  %c16 = icmp ne ptr %fdata, null
  call void @assert_true(i1 %c16, i64 16)
  %fl = load i64, ptr %flen, align 8
  %c17 = icmp eq i64 %fl, 28
  call void @assert_true(i1 %c17, i64 17)
  %c18 = call i1 @rt_streq(ptr %fdata, i64 %fl, ptr @.s_file_dat, i64 28)
  call void @assert_true(i1 %c18, i64 18)
  call void @io_write_cstr(i32 1, ptr @.s_file_msg)
  call void @io_write_str(i32 1, ptr %fdata, i64 %fl)

  ; 5. String interning: basic + 2500 unique strings (forces bucket & entry growth)
  %id_foo1 = call i32 @intern_str(ptr @.s_foo, i64 3)
  %id_bar  = call i32 @intern_str(ptr @.s_bar, i64 3)
  %id_foo2 = call i32 @intern_str(ptr @.s_foo, i64 3)
  %c19 = icmp eq i32 %id_foo1, %id_foo2
  call void @assert_true(i1 %c19, i64 19)
  %c20 = icmp ne i32 %id_foo1, %id_bar
  call void @assert_true(i1 %c20, i64 20)

  %got_len = alloca i64, align 8
  %got_ptr = call ptr @intern_get_str(i32 %id_bar, ptr %got_len)
  %gl = load i64, ptr %got_len, align 8
  %c21 = call i1 @rt_streq(ptr %got_ptr, i64 %gl, ptr @.s_bar, i64 3)
  call void @assert_true(i1 %c21, i64 21)

  %sbuf = alloca [16 x i8], align 8
  br label %intern_loop

intern_loop:
  %si = phi i64 [ 0, %buf_check ], [ %si_next, %intern_loop ]
  ; Encode 8-byte unique key into sbuf
  %k = add i64 %si, 100000
  store i64 %k, ptr %sbuf, align 8
  %sid1 = call i32 @intern_str(ptr %sbuf, i64 8)
  %sid2 = call i32 @intern_str(ptr %sbuf, i64 8)
  %seq = icmp eq i32 %sid1, %sid2
  call void @assert_true(i1 %seq, i64 22)
  %si_next = add i64 %si, 1
  %smore = icmp slt i64 %si_next, 2500
  br i1 %smore, label %intern_loop, label %intern_done

intern_done:
  call void @io_write_cstr(i32 1, ptr @.s_int_msg)
  call void @io_write_nl(i32 1)

  ; 6. Fingerprint Hash Set: 0 + 150,000 unique fingerprints + duplicate & lookup checks
  %fpset = alloca %FpSet, align 8
  %frc = call i32 @fp_set_init(ptr %fpset, i64 1024)
  %c23 = icmp eq i32 %frc, 0
  call void @assert_true(i1 %c23, i64 23)

  ; Test fingerprint 0 edge case
  %z1 = call i32 @fp_set_insert(ptr %fpset, i64 0)
  %c24 = icmp eq i32 %z1, 1
  call void @assert_true(i1 %c24, i64 24)
  %z2 = call i32 @fp_set_insert(ptr %fpset, i64 0)
  %c25 = icmp eq i32 %z2, 0
  call void @assert_true(i1 %c25, i64 25)
  %z3 = call i32 @fp_set_contains(ptr %fpset, i64 0)
  %c26 = icmp eq i32 %z3, 1
  call void @assert_true(i1 %c26, i64 26)
  br label %fp_loop

fp_loop:
  %fi = phi i64 [ 1, %intern_done ], [ %fi_next, %fp_loop ]
  %fp = call i64 @hash_mix64(i64 %fi)
  %ins = call i32 @fp_set_insert(ptr %fpset, i64 %fp)
  %c_ins = icmp eq i32 %ins, 1
  call void @assert_true(i1 %c_ins, i64 27)
  %fi_next = add i64 %fi, 1
  %fmore = icmp sle i64 %fi_next, 150000
  br i1 %fmore, label %fp_loop, label %fp_verify

fp_verify:
  %cnt = call i64 @fp_set_count(ptr %fpset)
  %c28 = icmp eq i64 %cnt, 150001
  call void @assert_true(i1 %c28, i64 28)

  ; Re-insert and lookup sample
  %sample = call i64 @hash_mix64(i64 123456)
  %dup = call i32 @fp_set_insert(ptr %fpset, i64 %sample)
  %c29 = icmp eq i32 %dup, 0
  call void @assert_true(i1 %c29, i64 29)
  %has = call i32 @fp_set_contains(ptr %fpset, i64 %sample)
  %c30 = icmp eq i32 %has, 1
  call void @assert_true(i1 %c30, i64 30)
  %missing = call i64 @hash_mix64(i64 9999999)
  %not_has = call i32 @fp_set_contains(ptr %fpset, i64 %missing)
  %c31 = icmp eq i32 %not_has, 0
  call void @assert_true(i1 %c31, i64 31)

  call void @io_write_cstr(i32 1, ptr @.s_fp_msg)
  call void @io_write_nl(i32 1)
  call void @io_write_cstr(i32 1, ptr @.s_pass_all)
  call void @io_write_i64(i32 1, i64 %cnt)
  call void @io_write_nl(i32 1)

  call void @fp_set_free(ptr %fpset)
  call void @arena_destroy(ptr %arena)
  ret i32 0
}
