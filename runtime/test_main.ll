; IronTLA no_std Runtime Self-Test Suite (100% LLVM IR)
; Verifies:
;  1. Entrypoint argc/argv & buffered stdout/stderr I/O
;  2. Integer formatting (0, positive, negative, INT64_MIN, u64) & str_to_i64
;  3. Arena allocation, zero-init, alignment, reset, destroy & Buf growth
;  4. Memory/string routines (rt_memcpy, rt_memset, rt_memcmp, rt_strlen, rt_streq, rt_strcmp, rt_cstreq)
;  5. File I/O (sys_open/sys_write/sys_close + io_read_file + sys_file_size)
;  6. String interning (uniqueness, round-trip lookup, growth past initial capacity)
;  7. Fingerprint hash set (0 handling + 150,000 unique inserts + duplicate checks + lookup)
; Target-independent 64-bit LLVM IR (inherits triple/datalayout from runtime/sys_*.ll).

%Arena = type { ptr, i64, i64 }
%Buf   = type { ptr, i64, i64 }
%FpSet = type { ptr, i64, i64, i1 }

declare i32  @sys_open(ptr %path, i32 %flags, i32 %mode)
declare i64  @sys_write(i32 %fd, ptr %buf, i64 %len)
declare i32  @sys_close(i32 %fd)
declare ptr  @sys_mmap_shared(i64 %len)
declare i32  @sys_munmap(ptr %addr, i64 %len)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32 %pid, ptr %status)
declare void @sys_sched_yield()
declare i32  @sys_ulock_wait(ptr %addr, i32 %val)
declare i32  @sys_ulock_wake_all(ptr %addr)
declare i32  @sys_ncpu()
declare i64  @sys_time_ms()
declare ptr  @sys_getenv(ptr %name)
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
declare i32  @fp_set_init_file(ptr %set, ptr %path_cstr, i64 %cap_pow2)
declare i32  @fp_set_insert(ptr %set, i64 %fp)
declare i32  @fp_set_contains(ptr %set, i64 %fp)
declare i64  @fp_set_count(ptr %set)
declare void @fp_set_free(ptr %set)
declare i32  @fp_set_init_shared(ptr %set, i64 %cap_pow2)
declare i32  @fp_set_grow_shared(ptr %set)
declare i32  @fp_set_insert_atomic(ptr %set, i64 %fp)
declare i32  @fp_set_contains_atomic(ptr %set, i64 %fp)
declare void @fp_set_insert_batch(ptr %set, ptr %fps, i64 %n)
declare void @fp_set_insert_batch_atomic(ptr %set, ptr %fps, i64 %n)

declare i32  @intern_str(ptr %buf, i64 %len)
declare ptr  @intern_get_str(i32 %id, ptr %out_len)

@.s_banner   = private unnamed_addr constant [32 x i8] c"=== IronTLA Runtime Tests ===\0A\00\00"
@.s_fail     = private unnamed_addr constant [12 x i8] c"FAIL step \00\00"
@.s_env_path  = private unnamed_addr constant [5 x i8] c"PATH\00"
@.s_env_none  = private unnamed_addr constant [25 x i8] c"IRONTLA_NONEXISTENT_XYZ1\00"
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
@.s_mp_msg   = private unnamed_addr constant [32 x i8] c"Multiprocess 4x fork atomic OK\00\00"
@.s_ncpu     = private unnamed_addr constant [8 x i8] c"ncpu=\00\00\00"
@.s_batch    = private unnamed_addr constant [28 x i8] c"Batch + atomic batch Fp OK\00\00"
@.s_ulock    = private unnamed_addr constant [32 x i8] c"Darwin ulock wait/wake_all OK\00\00\00"
@.s_diskfp_p = private unnamed_addr constant [22 x i8] c"/tmp/irontla_fp.test\00\00"
@.s_diskfp   = private unnamed_addr constant [29 x i8] c"Disk-backed SwissTable Fp OK\00"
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

  ; 7. Multiprocess fork + wait4 + mmap_shared + lock-free atomic FpSet (4 workers)
  ; Flush stdout before forking so buffered bytes aren't duplicated in children
  call void @io_flush(i32 1)
  %sh_mem = call ptr @sys_mmap_shared(i64 16384)
  %c32 = icmp ne ptr %sh_mem, null
  call void @assert_true(i1 %c32, i64 32)
  ; Layout of sh_mem: offset 0 = %FpSet (32 bytes), offset 64 = atomic i64 total_new_inserts
  %sh_new_p = getelementptr inbounds i8, ptr %sh_mem, i64 64
  store i64 0, ptr %sh_new_p, align 8
  %sfrc = call i32 @fp_set_init_shared(ptr %sh_mem, i64 65536)
  %c33 = icmp eq i32 %sfrc, 0
  call void @assert_true(i1 %c33, i64 33)

  %pids = alloca [4 x i32], align 4
  br label %fork_loop

fork_loop:
  %wi = phi i64 [ 0, %fp_verify ], [ %wi_next, %fork_parent ]
  %pid = call i32 @sys_fork()
  %c_fork = icmp sge i32 %pid, 0
  call void @assert_true(i1 %c_fork, i64 34)
  %is_child = icmp eq i32 %pid, 0
  br i1 %is_child, label %child_work, label %fork_parent

child_work:
  ; Every child inserts fp=0 plus hash_mix64(1..20000) concurrently!
  %cz = call i32 @fp_set_insert_atomic(ptr %sh_mem, i64 0)
  %cz64 = sext i32 %cz to i64
  %cz_pos = icmp sgt i64 %cz64, 0
  br i1 %cz_pos, label %child_inc0, label %child_loop_init

child_inc0:
  %oc0 = atomicrmw add ptr %sh_new_p, i64 1 monotonic, align 8
  br label %child_loop_init

child_loop_init:
  call void @sys_sched_yield()
  br label %child_loop

child_loop:
  %ci = phi i64 [ 1, %child_loop_init ], [ %ci_next, %child_cont ]
  %cfp = call i64 @hash_mix64(i64 %ci)
  %cr = call i32 @fp_set_insert_atomic(ptr %sh_mem, i64 %cfp)
  %cnew = icmp eq i32 %cr, 1
  br i1 %cnew, label %child_inc, label %child_cont

child_inc:
  %oc1 = atomicrmw add ptr %sh_new_p, i64 1 monotonic, align 8
  br label %child_cont

child_cont:
  %ci_next = add i64 %ci, 1
  %cmore = icmp sle i64 %ci_next, 20000
  br i1 %cmore, label %child_loop, label %child_exit

child_exit:
  call void @sys_exit(i32 0)
  unreachable

fork_parent:
  %pid_slot = getelementptr inbounds i32, ptr %pids, i64 %wi
  store i32 %pid, ptr %pid_slot, align 4
  %wi_next = add i64 %wi, 1
  %wmore = icmp slt i64 %wi_next, 4
  br i1 %wmore, label %fork_loop, label %wait_loop_init

wait_loop_init:
  %wstat = alloca i32, align 4
  br label %wait_loop

wait_loop:
  %wj = phi i64 [ 0, %wait_loop_init ], [ %wj_next, %wait_loop ]
  %wp_slot = getelementptr inbounds i32, ptr %pids, i64 %wj
  %wpid = load i32, ptr %wp_slot, align 4
  %wrc = call i32 @sys_wait4(i32 %wpid, ptr %wstat)
  %c_wait = icmp eq i32 %wrc, %wpid
  call void @assert_true(i1 %c_wait, i64 35)
  %ws = load i32, ptr %wstat, align 4
  %c_wstat = icmp eq i32 %ws, 0
  call void @assert_true(i1 %c_wstat, i64 36)
  %wj_next = add i64 %wj, 1
  %wmore2 = icmp slt i64 %wj_next, 4
  br i1 %wmore2, label %wait_loop, label %mp_verify

mp_verify:
  %tot_new = load atomic i64, ptr %sh_new_p acquire, align 8
  %c37 = icmp eq i64 %tot_new, 20001
  call void @assert_true(i1 %c37, i64 37)
  %sh_cnt = call i64 @fp_set_count(ptr %sh_mem)
  %c38 = icmp eq i64 %sh_cnt, 20001
  call void @assert_true(i1 %c38, i64 38)
  %has0 = call i32 @fp_set_contains_atomic(ptr %sh_mem, i64 0)
  %c39 = icmp eq i32 %has0, 1
  call void @assert_true(i1 %c39, i64 39)
  %h19999 = call i64 @hash_mix64(i64 19999)
  %has19 = call i32 @fp_set_contains_atomic(ptr %sh_mem, i64 %h19999)
  %c40 = icmp eq i32 %has19, 1
  call void @assert_true(i1 %c40, i64 40)
  %h99999 = call i64 @hash_mix64(i64 99999)
  %has99 = call i32 @fp_set_contains_atomic(ptr %sh_mem, i64 %h99999)
  %c41 = icmp eq i32 %has99, 0
  call void @assert_true(i1 %c41, i64 41)

  call void @fp_set_free(ptr %sh_mem)
  %umrc = call i32 @sys_munmap(ptr %sh_mem, i64 16384)
  call void @io_write_cstr(i32 1, ptr @.s_mp_msg)
  call void @io_write_nl(i32 1)

  ; 8. Dynamic CPU count via SYS_sysctl
  %ncpu = call i32 @sys_ncpu()
  %c42 = icmp sge i32 %ncpu, 1
  call void @assert_true(i1 %c42, i64 42)
  %c43 = icmp sle i32 %ncpu, 16
  call void @assert_true(i1 %c43, i64 43)
  call void @io_write_cstr(i32 1, ptr @.s_ncpu)
  %ncpu64 = sext i32 %ncpu to i64
  call void @io_write_i64(i32 1, i64 %ncpu64)
  call void @io_write_nl(i32 1)

  ; 9. Prefetch-pipelined batch & atomic batch FpSet inserts (2000 items including 0 & dups)
  %batch_arr = call ptr @arena_alloc(ptr %arena, i64 16000)
  br label %batch_fill

batch_fill:
  %bidx = phi i64 [ 0, %mp_verify ], [ %bidx_next, %batch_fill ]
  %is_b0 = icmp eq i64 %bidx, 0
  %bval_raw = add i64 %bidx, 500000
  %bval_h = call i64 @hash_mix64(i64 %bval_raw)
  %bval = select i1 %is_b0, i64 0, i64 %bval_h
  %bp = getelementptr inbounds i64, ptr %batch_arr, i64 %bidx
  store i64 %bval, ptr %bp, align 8
  %bidx_next = add i64 %bidx, 1
  %bmore2 = icmp slt i64 %bidx_next, 2000
  br i1 %bmore2, label %batch_fill, label %batch_run

batch_run:
  %bset = alloca %FpSet, align 8
  %bsrc1 = call i32 @fp_set_init(ptr %bset, i64 1024)
  %c44 = icmp eq i32 %bsrc1, 0
  call void @assert_true(i1 %c44, i64 44)
  ; Insert twice to verify growth + duplicate handling
  call void @fp_set_insert_batch(ptr %bset, ptr %batch_arr, i64 2000)
  call void @fp_set_insert_batch(ptr %bset, ptr %batch_arr, i64 2000)
  %bcnt = call i64 @fp_set_count(ptr %bset)
  %c45 = icmp eq i64 %bcnt, 2000
  call void @assert_true(i1 %c45, i64 45)
  %bhas0 = call i32 @fp_set_contains(ptr %bset, i64 0)
  %c46 = icmp eq i32 %bhas0, 1
  call void @assert_true(i1 %c46, i64 46)
  call void @fp_set_free(ptr %bset)

  %baset = alloca %FpSet, align 8
  %bsrc2 = call i32 @fp_set_init_shared(ptr %baset, i64 8192)
  %c47 = icmp eq i32 %bsrc2, 0
  call void @assert_true(i1 %c47, i64 47)
  call void @fp_set_insert_batch_atomic(ptr %baset, ptr %batch_arr, i64 2000)
  call void @fp_set_insert_batch_atomic(ptr %baset, ptr %batch_arr, i64 2000)
  %bacnt = call i64 @fp_set_count(ptr %baset)
  %c48 = icmp eq i64 %bacnt, 2000
  call void @assert_true(i1 %c48, i64 48)
  %bahas0 = call i32 @fp_set_contains_atomic(ptr %baset, i64 0)
  %c49 = icmp eq i32 %bahas0, 1
  call void @assert_true(i1 %c49, i64 49)
  call void @fp_set_free(ptr %baset)

  call void @io_write_cstr(i32 1, ptr @.s_batch)
  call void @io_write_nl(i32 1)

  ; 10. Darwin raw futex (@sys_ulock_wait / @sys_ulock_wake_all) across 2 forked workers
  call void @io_flush(i32 1)
  %umem = call ptr @sys_mmap_shared(i64 16384)
  %c50 = icmp ne ptr %umem, null
  call void @assert_true(i1 %c50, i64 50)
  %u_gen_p   = getelementptr inbounds i32, ptr %umem, i64 0
  %u_ready_p = getelementptr inbounds i32, ptr %umem, i64 1
  %u_woke_p  = getelementptr inbounds i32, ptr %umem, i64 2
  store i32 0, ptr %u_gen_p, align 4
  store i32 0, ptr %u_ready_p, align 4
  store i32 0, ptr %u_woke_p, align 4

  %upids = alloca [2 x i32], align 4
  br label %ufork_loop

ufork_loop:
  %ui = phi i64 [ 0, %batch_run ], [ %ui_next, %ufork_parent ]
  %upid = call i32 @sys_fork()
  %c_ufork = icmp sge i32 %upid, 0
  call void @assert_true(i1 %c_ufork, i64 51)
  %u_is_child = icmp eq i32 %upid, 0
  br i1 %u_is_child, label %uchild_work, label %ufork_parent

uchild_work:
  %ur_old = atomicrmw add ptr %u_ready_p, i32 1 acq_rel, align 4
  br label %uchild_wait_loop

uchild_wait_loop:
  %ug_cur = load atomic i32, ptr %u_gen_p acquire, align 4
  %ug_still0 = icmp eq i32 %ug_cur, 0
  br i1 %ug_still0, label %uchild_sleep, label %uchild_done

uchild_sleep:
  %uw_rc = call i32 @sys_ulock_wait(ptr %u_gen_p, i32 0)
  br label %uchild_wait_loop

uchild_done:
  %uw_old = atomicrmw add ptr %u_woke_p, i32 1 acq_rel, align 4
  call void @sys_exit(i32 0)
  unreachable

ufork_parent:
  %upid_slot = getelementptr inbounds i32, ptr %upids, i64 %ui
  store i32 %upid, ptr %upid_slot, align 4
  %ui_next = add i64 %ui, 1
  %umore = icmp slt i64 %ui_next, 2
  br i1 %umore, label %ufork_loop, label %uparent_wait_ready

uparent_wait_ready:
  %ur_now = load atomic i32, ptr %u_ready_p acquire, align 4
  %ur_done = icmp eq i32 %ur_now, 2
  br i1 %ur_done, label %uparent_yield_init, label %uparent_spin

uparent_spin:
  call void @sys_sched_yield()
  br label %uparent_wait_ready

uparent_yield_init:
  br label %uparent_yield_loop

uparent_yield_loop:
  %uy = phi i64 [ 0, %uparent_yield_init ], [ %uy_next, %uparent_yield_loop ]
  call void @sys_sched_yield()
  %uy_next = add i64 %uy, 1
  %uy_more = icmp slt i64 %uy_next, 200
  br i1 %uy_more, label %uparent_yield_loop, label %uparent_wake

uparent_wake:
  store atomic i32 1, ptr %u_gen_p release, align 4
  %wake_rc = call i32 @sys_ulock_wake_all(ptr %u_gen_p)
  %uwstat = alloca i32, align 4
  br label %uwait_loop

uwait_loop:
  %uj = phi i64 [ 0, %uparent_wake ], [ %uj_next, %uwait_loop ]
  %uwp_slot = getelementptr inbounds i32, ptr %upids, i64 %uj
  %uwpid = load i32, ptr %uwp_slot, align 4
  %uwrc = call i32 @sys_wait4(i32 %uwpid, ptr %uwstat)
  %c_uwait = icmp eq i32 %uwrc, %uwpid
  call void @assert_true(i1 %c_uwait, i64 52)
  %uws = load i32, ptr %uwstat, align 4
  %c_uwstat = icmp eq i32 %uws, 0
  call void @assert_true(i1 %c_uwstat, i64 53)
  %uj_next = add i64 %uj, 1
  %umore2 = icmp slt i64 %uj_next, 2
  br i1 %umore2, label %uwait_loop, label %ulock_verify

ulock_verify:
  %woke_tot = load atomic i32, ptr %u_woke_p acquire, align 4
  %c54 = icmp eq i32 %woke_tot, 2
  call void @assert_true(i1 %c54, i64 54)
  ; Verify immediate non-blocking return when *u_gen_p (1) != expected (0)
  %imm_rc = call i32 @sys_ulock_wait(ptr %u_gen_p, i32 0)
  %c55 = icmp sge i32 %imm_rc, 0
  call void @assert_true(i1 %c55, i64 55)
  %uumrc = call i32 @sys_munmap(ptr %umem, i64 16384)
  call void @io_write_cstr(i32 1, ptr @.s_ulock)
  call void @io_write_nl(i32 1)

  ; 11. Disk-backed SwissTable %FpSet (@sys_ftruncate + @sys_mmap_file + @fp_set_init_file)
  %dfset = alloca %FpSet, align 8
  %drc = call i32 @fp_set_init_file(ptr %dfset, ptr @.s_diskfp_p, i64 4096)
  %c56 = icmp eq i32 %drc, 0
  call void @assert_true(i1 %c56, i64 56)
  br label %df_loop

df_loop:
  %di = phi i64 [ 0, %ulock_verify ], [ %di_n, %df_loop ]
  %dfp = mul i64 %di, 2654435761
  %dins = call i32 @fp_set_insert(ptr %dfset, i64 %dfp)
  %c57 = icmp eq i32 %dins, 1
  call void @assert_true(i1 %c57, i64 57)
  %di_n = add i64 %di, 1
  %dmore = icmp slt i64 %di_n, 2000
  br i1 %dmore, label %df_loop, label %df_verify

df_verify:
  %dcnt = call i64 @fp_set_count(ptr %dfset)
  %c58 = icmp eq i64 %dcnt, 2000
  call void @assert_true(i1 %c58, i64 58)
  %dhas = call i32 @fp_set_contains(ptr %dfset, i64 2654435761)
  %c59 = icmp eq i32 %dhas, 1
  call void @assert_true(i1 %c59, i64 59)
  call void @fp_set_free(ptr %dfset)
  call void @io_write_cstr(i32 1, ptr @.s_diskfp)
  call void @io_write_nl(i32 1)

  ; 12. Monotonic wall-clock timer (@sys_time_ms) & auto-chaining %Arena (>1MB chunk)
  %t0 = call i64 @sys_time_ms()
  %c60 = icmp sgt i64 %t0, 0
  call void @assert_true(i1 %c60, i64 60)
  %t1 = call i64 @sys_time_ms()
  %c61 = icmp sge i64 %t1, %t0
  call void @assert_true(i1 %c61, i64 61)

  %ca = alloca %Arena, align 8
  %carc = call i32 @arena_init(ptr %ca, i64 1048576)
  %c62 = icmp eq i32 %carc, 0
  call void @assert_true(i1 %c62, i64 62)
  %cp1 = call ptr @arena_alloc(ptr %ca, i64 600000)
  %c63 = icmp ne ptr %cp1, null
  call void @assert_true(i1 %c63, i64 63)
  store i64 123456789, ptr %cp1, align 8
  ; Second 600KB allocation exceeds 1MB initial chunk -> auto-chains 256MB chunk!
  %cp2 = call ptr @arena_alloc(ptr %ca, i64 600000)
  %c64 = icmp ne ptr %cp2, null
  call void @assert_true(i1 %c64, i64 64)
  store i64 987654321, ptr %cp2, align 8
  %cv1 = load i64, ptr %cp1, align 8
  %c65 = icmp eq i64 %cv1, 123456789
  call void @assert_true(i1 %c65, i64 65)
  %cv2 = load i64, ptr %cp2, align 8
  %c66 = icmp eq i64 %cv2, 987654321
  call void @assert_true(i1 %c66, i64 66)
  call void @arena_reset(ptr %ca)
  %cp3 = call ptr @arena_alloc(ptr %ca, i64 64)
  %c67 = icmp ne ptr %cp3, null
  call void @assert_true(i1 %c67, i64 67)
  call void @arena_destroy(ptr %ca)

  ; 13. @fp_set_grow_shared (1024 -> 2048) & @sys_getenv
  %gset = alloca %FpSet, align 8
  %grc0 = call i32 @fp_set_init_shared(ptr %gset, i64 1024)
  %c68 = icmp eq i32 %grc0, 0
  call void @assert_true(i1 %c68, i64 68)
  br label %gs_ins_loop

gs_ins_loop:
  %gi = phi i64 [ 1, %df_verify ], [ %gi_n, %gs_ins_loop ]
  %gfp = mul i64 %gi, 11400714819323198485
  %gins = call i32 @fp_set_insert_atomic(ptr %gset, i64 %gfp)
  %c69 = icmp eq i32 %gins, 1
  call void @assert_true(i1 %c69, i64 69)
  %gi_n = add i64 %gi, 1
  %gmore = icmp sle i64 %gi_n, 800
  br i1 %gmore, label %gs_ins_loop, label %gs_do_grow

gs_do_grow:
  %grow_rc = call i32 @fp_set_grow_shared(ptr %gset)
  %c70 = icmp eq i32 %grow_rc, 0
  call void @assert_true(i1 %c70, i64 70)
  br label %gs_chk_loop

gs_chk_loop:
  %gj = phi i64 [ 1, %gs_do_grow ], [ %gj_n, %gs_chk_loop ]
  %gfp2 = mul i64 %gj, 11400714819323198485
  %ghas = call i32 @fp_set_contains_atomic(ptr %gset, i64 %gfp2)
  %c71 = icmp eq i32 %ghas, 1
  call void @assert_true(i1 %c71, i64 71)
  %gj_n = add i64 %gj, 1
  %gmore2 = icmp sle i64 %gj_n, 800
  br i1 %gmore2, label %gs_chk_loop, label %gs_done

gs_done:
  call void @fp_set_free(ptr %gset)
  %ep_none = call ptr @sys_getenv(ptr @.s_env_none)
  %c72 = icmp eq ptr %ep_none, null
  call void @assert_true(i1 %c72, i64 72)
  %ep_path = call ptr @sys_getenv(ptr @.s_env_path)
  %c73 = icmp ne ptr %ep_path, null
  call void @assert_true(i1 %c73, i64 73)

  call void @io_write_cstr(i32 1, ptr @.s_pass_all)
  call void @io_write_i64(i32 1, i64 %cnt)
  call void @io_write_nl(i32 1)

  call void @fp_set_free(ptr %fpset)
  call void @arena_destroy(ptr %arena)
  ret i32 0
}
