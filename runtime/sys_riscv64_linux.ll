; IronTLA no_std Runtime - Linux riscv64 Raw Syscalls & Static ELF Entry Point
; Zero libc calls: all OS calls use RISC-V `ecall` (a7 = nr, a0..a5 = args).
; Translates canonical Darwin-style open/mmap flags from portable runtime callers
; to Linux constants so all runtime/*.ll and src/*.ll remain 100% OS-agnostic.

target datalayout = "e-m:e-p:64:64-i64:64-i128:128-n32:64-S128"
target triple = "riscv64-unknown-linux-gnu"

declare i32 @irontla_main(i32 %argc, ptr %argv)
declare void @io_flush_all()
declare i64 @llvm.ctpop.i64(i64)

; Linux ELF _start trampoline: 0(sp) = argc, 8(sp) = argv
module asm ".text"
module asm ".globl _start"
module asm ".type _start, @function"
module asm "_start:"
module asm "  ld a0, 0(sp)"
module asm "  addi a1, sp, 8"
module asm "  andi sp, sp, -16"
module asm "  call irontla_entry"
module asm ".size _start, .-_start"

@g_envp = internal global ptr null, align 8

define ptr @sys_get_envp() {
entry:
  %e = load ptr, ptr @g_envp, align 8
  ret ptr %e
}

define void @irontla_entry(i32 %argc, ptr %argv) noreturn {
entry:
  %ac64 = sext i32 %argc to i64
  %eoff = add i64 %ac64, 1
  %envp = getelementptr inbounds ptr, ptr %argv, i64 %eoff
  store ptr %envp, ptr @g_envp, align 8
  %rc = call i32 @irontla_main(i32 %argc, ptr %argv)
  call void @io_flush_all()
  call void @sys_exit(i32 %rc)
  unreachable
}

; SYS_write = 64
define i64 @sys_write(i32 %fd, ptr %buf, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 64, i64 %fd64, ptr %buf, i64 %len)
  ret i64 %ret
}

; SYS_read = 63
define i64 @sys_read(i32 %fd, ptr %buf, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 63, i64 %fd64, ptr %buf, i64 %len)
  ret i64 %ret
}

; SYS_openat = 56 (AT_FDCWD = -100)
; Translates O_CREAT (0x200->0x40) and O_TRUNC (0x400->0x200) for Linux.
define i32 @sys_open(ptr %path, i32 %flags, i32 %mode) {
entry:
  %acc = and i32 %flags, 3
  %has_creat = and i32 %flags, 512
  %c_nz = icmp ne i32 %has_creat, 0
  %l_creat = select i1 %c_nz, i32 64, i32 0
  %has_trunc = and i32 %flags, 1024
  %t_nz = icmp ne i32 %has_trunc, 0
  %l_trunc = select i1 %t_nz, i32 512, i32 0
  %f1 = or i32 %acc, %l_creat
  %lflags = or i32 %f1, %l_trunc
  %flags64 = zext i32 %lflags to i64
  %mode64 = zext i32 %mode to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 56, i64 -100, ptr %path, i64 %flags64, i64 %mode64)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_close = 57
define i32 @sys_close(i32 %fd) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},~{memory}"
    (i64 57, i64 %fd64)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_fstat = 80 (128-byte struct stat on Linux riscv64; st_size at offset 48)
define i32 @sys_fstat(i32 %fd, ptr %statbuf) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 80, i64 %fd64, ptr %statbuf)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

define i64 @sys_file_size(i32 %fd) {
entry:
  %st = alloca [128 x i8], align 8
  %rc = call i32 @sys_fstat(i32 %fd, ptr %st)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %good, label %fail

good:
  %sz_ptr = getelementptr inbounds i8, ptr %st, i64 48
  %sz = load i64, ptr %sz_ptr, align 8
  ret i64 %sz

fail:
  %rc64 = sext i32 %rc to i64
  ret i64 %rc64
}

; SYS_lseek = 62
define i64 @sys_lseek(i32 %fd, i64 %offset, i32 %whence) {
entry:
  %fd64 = sext i32 %fd to i64
  %w64 = sext i32 %whence to i64
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 62, i64 %fd64, i64 %offset, i64 %w64)
  ret i64 %ret
}

; SYS_mmap = 222 (translates MAP_ANON 0x1000 -> Linux MAP_ANONYMOUS|MAP_NORESERVE 0x4020; returns null on error)
define ptr @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset) {
entry:
  %share_priv = and i32 %flags, 3
  %has_anon = and i32 %flags, 4096
  %a_nz = icmp ne i32 %has_anon, 0
  %l_anon = select i1 %a_nz, i32 16416, i32 0
  %lflags = or i32 %share_priv, %l_anon
  %prot64 = zext i32 %prot to i64
  %flags64 = zext i32 %lflags to i64
  %fd64 = sext i32 %fd to i64
  %raw = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},{x14},{x15},~{memory}"
    (i64 222, ptr %addr, i64 %len, i64 %prot64, i64 %flags64, i64 %fd64, i64 %offset)
  %is_err = icmp ugt i64 %raw, -4096
  %ok_raw = select i1 %is_err, i64 0, i64 %raw
  %ret = inttoptr i64 %ok_raw to ptr
  ret ptr %ret
}

define ptr @sys_mmap_shared(i64 %len) {
entry:
  %valid = icmp sgt i64 %len, 0
  %req = select i1 %valid, i64 %len, i64 4096
  %tmp = add i64 %req, 4095
  %aligned = and i64 %tmp, -4096
  %p = call ptr @sys_mmap(ptr null, i64 %aligned, i32 3, i32 4097, i32 -1, i64 0)
  ret ptr %p
}

; SYS_munmap = 215
define i32 @sys_munmap(ptr %addr, i64 %len) {
entry:
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 215, ptr %addr, i64 %len)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_madvise = 233, MADV_DONTNEED = 4
define i32 @sys_madvise_dontneed(ptr %addr, i64 %len) {
entry:
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 233, ptr %addr, i64 %len, i64 4)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_madvise = 233, MADV_HUGEPAGE = 14 (2MB transparent hugepages)
define i32 @sys_madvise_hugepage(ptr %addr, i64 %len) {
entry:
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 233, ptr %addr, i64 %len, i64 14)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_ftruncate = 46
define i32 @sys_ftruncate(i32 %fd, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 46, i64 %fd64, i64 %len)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; File-backed shared mmap (PROT_READ|PROT_WRITE=3, MAP_SHARED=1, offset=0)
define ptr @sys_mmap_file(i32 %fd, i64 %len) {
entry:
  %p = call ptr @sys_mmap(ptr null, i64 %len, i32 3, i32 1, i32 %fd, i64 0)
  ret ptr %p
}

; SYS_clone = 220 (flags = SIGCHLD = 17, stack = 0 -> fork semantics)
define i32 @sys_fork() {
entry:
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},{x14},~{memory}"
    (i64 220, i64 17, i64 0, i64 0, i64 0, i64 0)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_wait4 = 260
define i32 @sys_wait4(i32 %pid, ptr %status) {
entry:
  %pid64 = sext i32 %pid to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 260, i64 %pid64, ptr %status, i64 0, ptr null)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

define i32 @sys_wait4_nohang(i32 %pid, ptr %status) {
entry:
  %pid64 = sext i32 %pid to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 260, i64 %pid64, ptr %status, i64 1, ptr null)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; Spin-wait backoff hint (RISC-V Zihintpause `pause` = 0x0100000f, NOP on base RV64GC)
define void @sys_sched_yield() alwaysinline {
entry:
  call void asm sideeffect ".word 0x0100000f", "~{memory}"()
  ret void
}

; SYS_futex = 98 (FUTEX_WAIT = 0, shared across forked processes)
define i32 @sys_ulock_wait(ptr %addr, i32 %val) {
entry:
  %val64 = zext i32 %val to i64
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},{x14},{x15},~{memory}"
    (i64 98, ptr %addr, i64 0, i64 %val64, ptr null, ptr null, i64 0)
  %ret0 = trunc i64 %ret64 to i32
  %is_eagain = icmp eq i32 %ret0, -11 ; -EAGAIN: *addr != val, normalize to 0 like Darwin __ulock_wait
  %ret = select i1 %is_eagain, i32 0, i32 %ret0
  ret i32 %ret
}

; SYS_futex = 98 (FUTEX_WAKE = 1, INT32_MAX waiters)
define i32 @sys_ulock_wake_all(ptr %addr) {
entry:
  %ret64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},{x14},{x15},~{memory}"
    (i64 98, ptr %addr, i64 1, i64 2147483647, ptr null, ptr null, i64 0)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_sched_getaffinity = 123 (popcount of 128-bit CPU affinity mask, clamped 1..16)
define i32 @sys_ncpu() {
entry:
  %mask = alloca [2 x i64], align 8
  %p0 = getelementptr inbounds [2 x i64], ptr %mask, i64 0, i64 0
  %p1 = getelementptr inbounds [2 x i64], ptr %mask, i64 0, i64 1
  store i64 0, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  %rc = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 123, i64 0, i64 16, ptr %mask)
  %ok = icmp sgt i64 %rc, 0
  br i1 %ok, label %count_bits, label %fallback

count_bits:
  %m0 = load i64, ptr %p0, align 8
  %m1 = load i64, ptr %p1, align 8
  %c0 = call i64 @llvm.ctpop.i64(i64 %m0)
  %c1 = call i64 @llvm.ctpop.i64(i64 %m1)
  %tot64 = add i64 %c0, %c1
  %tot = trunc i64 %tot64 to i32
  %lt1 = icmp slt i32 %tot, 1
  %r1 = select i1 %lt1, i32 4, i32 %tot
  %gt128 = icmp sgt i32 %r1, 128
  %r2 = select i1 %gt128, i32 128, i32 %r1
  ret i32 %r2

fallback:
  ret i32 4
}

; Return total physical RAM in bytes via SYS_sysinfo = 179
define i64 @sys_total_ram() {
entry:
  %buf = alloca [128 x i8], align 8
  %rc = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},~{memory}"
    (i64 179, ptr %buf)
  %ok = icmp eq i64 %rc, 0
  br i1 %ok, label %read_ram, label %fb
read_ram:
  %p_tr = getelementptr inbounds i8, ptr %buf, i64 32
  %tr = load i64, ptr %p_tr, align 8
  %p_mu = getelementptr inbounds i8, ptr %buf, i64 104
  %mu32 = load i32, ptr %p_mu, align 4
  %mu_pos = icmp sgt i32 %mu32, 0
  %mu_use = select i1 %mu_pos, i32 %mu32, i32 1
  %mu64 = zext i32 %mu_use to i64
  %bytes = mul i64 %tr, %mu64
  %pos = icmp sgt i64 %bytes, 0
  %res = select i1 %pos, i64 %bytes, i64 17179869184
  ret i64 %res
fb:
  ret i64 17179869184
}

; Return available free disk bytes at %path via Linux riscv64 SYS_statfs = 43
define i64 @sys_free_disk(ptr %path) {
entry:
  %buf = alloca [128 x i8], align 8
  %rc = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 43, ptr %path, ptr %buf)
  %ok = icmp eq i64 %rc, 0
  br i1 %ok, label %calc, label %fail
calc:
  %p_bs = getelementptr inbounds i8, ptr %buf, i64 8
  %bs = load i64, ptr %p_bs, align 8
  %p_ba = getelementptr inbounds i8, ptr %buf, i64 32
  %ba = load i64, ptr %p_ba, align 8
  %bytes = mul i64 %bs, %ba
  ret i64 %bytes
fail:
  ret i64 -1
}

; Punch a sparse hole in [off, off+len) via Linux riscv64 SYS_fallocate = 47
; mode = FALLOC_FL_KEEP_SIZE (1) | FALLOC_FL_PUNCH_HOLE (2) = 3
define i32 @sys_punch_hole(i32 %fd, i64 %off, i64 %len) {
entry:
  %bad = icmp sle i64 %len, 0
  br i1 %bad, label %ret_ok, label %do_punch
ret_ok:
  ret i32 0
do_punch:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 47, i64 %fd64, i64 3, i64 %off, i64 %len)
  %rc32 = trunc i64 %rc64 to i32
  ret i32 %rc32
}

; Advise kernel not to keep sequential spill pages in page cache via Linux riscv64 SYS_fadvise64 = 223 (POSIX_FADV_DONTNEED = 4)
define i32 @sys_set_nocache(i32 %fd) {
entry:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 223, i64 %fd64, i64 0, i64 0, i64 4)
  %rc32 = trunc i64 %rc64 to i32
  ret i32 %rc32
}

; SYS_pread64 = 67
define i64 @sys_pread(i32 %fd, ptr %buf, i64 %len, i64 %off) {
entry:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 67, i64 %fd64, ptr %buf, i64 %len, i64 %off)
  ret i64 %rc64
}

; SYS_pwrite64 = 68
define i64 @sys_pwrite(i32 %fd, ptr %buf, i64 %len, i64 %off) {
entry:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 68, i64 %fd64, ptr %buf, i64 %len, i64 %off)
  ret i64 %rc64
}

; Monotonic time in milliseconds via SYS_clock_gettime = 113 (CLOCK_MONOTONIC = 1)
define i64 @sys_time_ms() {
entry:
  %ts = alloca [2 x i64], align 8
  %p0 = getelementptr inbounds [2 x i64], ptr %ts, i64 0, i64 0
  %p1 = getelementptr inbounds [2 x i64], ptr %ts, i64 0, i64 1
  store i64 0, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  %rc = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 113, i64 1, ptr %ts)
  %ok = icmp eq i64 %rc, 0
  br i1 %ok, label %calc, label %zero
calc:
  %sec = load i64, ptr %p0, align 8
  %nsec = load i64, ptr %p1, align 8
  %sec_ms = mul i64 %sec, 1000
  %sub_ms = sdiv i64 %nsec, 1000000
  %ms = add i64 %sec_ms, %sub_ms
  ret i64 %ms
zero:
  ret i64 0
}

; SYS_execve = 221
define i64 @sys_execve(ptr %path, ptr %argv, ptr %envp) {
entry:
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 221, ptr %path, ptr %argv, ptr %envp)
  ret i64 %ret
}

; SYS_dup3 = 24 (flags=0)
define i64 @sys_dup2(i64 %oldfd, i64 %newfd) {
entry:
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 24, i64 %oldfd, i64 %newfd, i64 0)
  ret i64 %ret
}

; SYS_exit_group = 94
define void @sys_exit(i32 %code) noreturn {
entry:
  %c64 = sext i32 %code to i64
  call void asm sideeffect
    "ecall",
    "{x17},{x10}"
    (i64 94, i64 %c64)
  unreachable
}

define i32 @sys_os_id() {
entry:
  ret i32 2
}

define weak ptr @sys_dlopen(ptr %path) {
entry:
  ret ptr null
}

define weak ptr @sys_dlsym(ptr %handle, ptr %sym) {
entry:
  ret ptr null
}

define weak i32 @sys_dlclose(ptr %handle) {
entry:
  ret i32 0
}

; SYS_mkdirat = 34
define i32 @sys_mkdir(ptr %path) {
entry:
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 34, i64 -100, ptr %path, i64 493)
  %r32 = trunc i64 %ret to i32
  ret i32 %r32
}

; SYS_unlinkat = 35
define i32 @sys_unlink(ptr %path) {
entry:
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},~{memory}"
    (i64 35, i64 -100, ptr %path, i64 0)
  %r32 = trunc i64 %ret to i32
  ret i32 %r32
}

; SYS_renameat = 38
define i32 @sys_rename(ptr %oldp, ptr %newp) {
entry:
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},{x12},{x13},~{memory}"
    (i64 38, i64 -100, ptr %oldp, i64 -100, ptr %newp)
  %r32 = trunc i64 %ret to i32
  ret i32 %r32
}

; SYS_nanosleep = 101
define void @sys_sleep_us(i32 %us) {
entry:
  %ok = icmp ugt i32 %us, 0
  br i1 %ok, label %do_sleep, label %done
do_sleep:
  %us64 = zext i32 %us to i64
  %sec = udiv i64 %us64, 1000000
  %rem = urem i64 %us64, 1000000
  %nsec = mul i64 %rem, 1000
  %ts = alloca [2 x i64], align 8
  %p0 = getelementptr inbounds [2 x i64], ptr %ts, i64 0, i64 0
  %p1 = getelementptr inbounds [2 x i64], ptr %ts, i64 0, i64 1
  store i64 %sec, ptr %p0, align 8
  store i64 %nsec, ptr %p1, align 8
  %ret = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 101, ptr %ts, ptr null)
  br label %done
done:
  ret void
}

; SYS_clock_gettime = 113
define i64 @sys_time_us() {
entry:
  %ts = alloca [2 x i64], align 8
  %p0 = getelementptr inbounds [2 x i64], ptr %ts, i64 0, i64 0
  %p1 = getelementptr inbounds [2 x i64], ptr %ts, i64 0, i64 1
  store i64 0, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  %rc = call i64 asm sideeffect
    "ecall",
    "={x10},{x17},{x10},{x11},~{memory}"
    (i64 113, i64 1, ptr %ts)
  %ok = icmp eq i64 %rc, 0
  br i1 %ok, label %calc, label %zero
calc:
  %sec = load i64, ptr %p0, align 8
  %nsec = load i64, ptr %p1, align 8
  %sec_us = mul i64 %sec, 1000000
  %sub_us = sdiv i64 %nsec, 1000
  %us = add i64 %sec_us, %sub_us
  ret i64 %us
zero:
  ret i64 0
}

@g_sh_path = internal constant [8 x i8] c"/bin/sh\00"
@g_sh_c    = internal constant [3 x i8] c"-c\00"

define i32 @sys_system(ptr %cmd) {
entry:
  %pid = call i32 @sys_fork()
  %is_child = icmp eq i32 %pid, 0
  br i1 %is_child, label %child, label %parent
child:
  %argv = alloca [4 x ptr], align 8
  %a0 = getelementptr inbounds [4 x ptr], ptr %argv, i64 0, i64 0
  %a1 = getelementptr inbounds [4 x ptr], ptr %argv, i64 0, i64 1
  %a2 = getelementptr inbounds [4 x ptr], ptr %argv, i64 0, i64 2
  %a3 = getelementptr inbounds [4 x ptr], ptr %argv, i64 0, i64 3
  store ptr @g_sh_path, ptr %a0, align 8
  store ptr @g_sh_c, ptr %a1, align 8
  store ptr %cmd, ptr %a2, align 8
  store ptr null, ptr %a3, align 8
  %envp = call ptr @sys_get_envp()
  call i64 @sys_execve(ptr @g_sh_path, ptr %argv, ptr %envp)
  call void @sys_exit(i32 127)
  unreachable
parent:
  %err = icmp slt i32 %pid, 0
  br i1 %err, label %fail, label %wait
wait:
  %st = alloca i32, align 4
  store i32 0, ptr %st, align 4
  call i32 @sys_wait4(i32 %pid, ptr %st)
  %sv = load i32, ptr %st, align 4
  %ec0 = lshr i32 %sv, 8
  %ec = and i32 %ec0, 255
  ret i32 %ec
fail:
  ret i32 -1
}

@g_tmp_dir = internal constant [5 x i8] c"/tmp\00"

define ptr @sys_temp_dir(ptr %buf, i64 %cap) {
entry:
  ret ptr @g_tmp_dir
}
