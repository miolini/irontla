; IronTLA no_std Runtime - macOS x86_64 Raw Syscalls & Entry Point
; Zero libc / libSystem calls: all OS calls use x86_64 `syscall` directly.
; Darwin x86_64 convention: rax = 0x2000000 + num; args in rdi, rsi, rdx, r10, r8, r9;
; CF=1 on error (rax = errno); rdx != 0 indicates child return on SYS_fork.

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-apple-macosx14.0.0"

declare i32 @irontla_main(i32 %argc, ptr %argv)
declare void @io_flush_all()

; SYS_write = 0x2000004
define i64 @sys_write(i32 %fd, ptr %buf, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554436, i64 %fd64, ptr %buf, i64 %len)
  %ret = extractvalue { i64, i64 } %res, 0
  ret i64 %ret
}

; SYS_read = 0x2000003
define i64 @sys_read(i32 %fd, ptr %buf, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554435, i64 %fd64, ptr %buf, i64 %len)
  %ret = extractvalue { i64, i64 } %res, 0
  ret i64 %ret
}

; SYS_open = 0x2000005
define i32 @sys_open(ptr %path, i32 %flags, i32 %mode) {
entry:
  %flags64 = zext i32 %flags to i64
  %mode64 = zext i32 %mode to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554437, ptr %path, i64 %flags64, i64 %mode64)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_close = 0x2000006
define i32 @sys_close(i32 %fd) {
entry:
  %fd64 = sext i32 %fd to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554438, i64 %fd64)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_fstat64 = 0x2000153 (144-byte struct stat on macOS x86_64; st_size at offset 96)
define i32 @sys_fstat(i32 %fd, ptr %statbuf) {
entry:
  %fd64 = sext i32 %fd to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554771, i64 %fd64, ptr %statbuf)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

define i64 @sys_file_size(i32 %fd) {
entry:
  %st = alloca [144 x i8], align 8
  %rc = call i32 @sys_fstat(i32 %fd, ptr %st)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %good, label %fail

good:
  %sz_ptr = getelementptr inbounds i8, ptr %st, i64 96
  %sz = load i64, ptr %sz_ptr, align 8
  ret i64 %sz

fail:
  %rc64 = sext i32 %rc to i64
  ret i64 %rc64
}

; SYS_lseek = 0x20000c7
define i64 @sys_lseek(i32 %fd, i64 %offset, i32 %whence) {
entry:
  %fd64 = sext i32 %fd to i64
  %w64 = sext i32 %whence to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554631, i64 %fd64, i64 %offset, i64 %w64)
  %ret = extractvalue { i64, i64 } %res, 0
  ret i64 %ret
}

; SYS_mmap = 0x20000c5
define ptr @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset) {
entry:
  %prot64 = zext i32 %prot to i64
  %flags64 = zext i32 %flags to i64
  %fd64 = sext i32 %fd to i64
  %res = call { ptr, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Axorl %eax, %eax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},{r10},{r8},{r9},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554629, ptr %addr, i64 %len, i64 %prot64, i64 %flags64, i64 %fd64, i64 %offset)
  %ret = extractvalue { ptr, i64 } %res, 0
  ret ptr %ret
}

; Anonymous shared mmap (PROT_READ|PROT_WRITE=3, MAP_SHARED|MAP_ANON=0x1001=4097)
define ptr @sys_mmap_shared(i64 %len) {
entry:
  %valid = icmp sgt i64 %len, 0
  %req = select i1 %valid, i64 %len, i64 4096
  %tmp = add i64 %req, 4095
  %aligned = and i64 %tmp, -4096
  %p = call ptr @sys_mmap(ptr null, i64 %aligned, i32 3, i32 4097, i32 -1, i64 0)
  ret ptr %p
}

; SYS_munmap = 0x2000049
define i32 @sys_munmap(ptr %addr, i64 %len) {
entry:
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554505, ptr %addr, i64 %len)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_madvise = 0x200004b (33554507), MADV_DONTNEED = 4
define i32 @sys_madvise_dontneed(ptr %addr, i64 %len) {
entry:
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554507, ptr %addr, i64 %len, i64 4)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; Darwin automatically promotes aligned anonymous mappings; do NOT call MADV_WILLNEED (which eagerly faults pages)
define i32 @sys_madvise_hugepage(ptr %addr, i64 %len) {
entry:
  ret i32 0
}

; SYS_ftruncate = 0x20000c9 (33554633)
define i32 @sys_ftruncate(i32 %fd, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554633, i64 %fd64, i64 %len)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; File-backed shared mmap (PROT_READ|PROT_WRITE=3, MAP_SHARED=1, offset=0)
define ptr @sys_mmap_file(i32 %fd, i64 %len) {
entry:
  %p = call ptr @sys_mmap(ptr null, i64 %len, i32 3, i32 1, i32 %fd, i64 0)
  ret ptr %p
}

; SYS_fork = 0x2000002 (Darwin x86_64: rdx != 0 in child -> return 0)
define i32 @sys_fork() {
entry:
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajc 1f\0Atestq %rdx, %rdx\0Ajz 2f\0Axorl %eax, %eax\0Ajmp 2f\0A1:\0Anegq %rax\0A2:",
    "={rax},={rdx},{rax},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554434)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_wait4 = 0x2000007
define i32 @sys_wait4(i32 %pid, ptr %status) {
entry:
  %pid64 = sext i32 %pid to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},{r10},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554439, i64 %pid64, ptr %status, i64 0, ptr null)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

define i32 @sys_wait4_nohang(i32 %pid, ptr %status) {
entry:
  %pid64 = sext i32 %pid to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},{r10},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554439, i64 %pid64, ptr %status, i64 1, ptr null)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; Spin-wait backoff hint (x86_64 PAUSE)
define void @sys_sched_yield() alwaysinline {
entry:
  call void asm sideeffect "pause", "~{memory}"()
  ret void
}

; SYS_ulock_wait = 0x2000203 (UL_COMPARE_AND_WAIT_SHARED = 3)
define i32 @sys_ulock_wait(ptr %addr, i32 %val) {
entry:
  %val64 = zext i32 %val to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},{r10},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554947, i64 3, ptr %addr, i64 %val64, i64 500)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_ulock_wake = 0x2000204 (UL_COMPARE_AND_WAIT_SHARED | ULF_WAKE_ALL = 0x103 = 259)
define i32 @sys_ulock_wake_all(ptr %addr) {
entry:
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554948, i64 259, ptr %addr, i64 0)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_sysctl = 0x20000ca
define internal i32 @sys_sysctl_raw(ptr %mib, i32 %namelen, ptr %oldp, ptr %oldlenp) {
entry:
  %nlen64 = zext i32 %namelen to i64
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},{r10},{r8},{r9},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554634, ptr %mib, i64 %nlen64, ptr %oldp, ptr %oldlenp, ptr null, i64 0)
  %ret64 = extractvalue { i64, i64 } %res, 0
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

define i32 @sys_ncpu() {
entry:
  %mib = alloca [2 x i32], align 4
  %val = alloca i32, align 4
  %len = alloca i64, align 8

  %mib0 = getelementptr inbounds [2 x i32], ptr %mib, i64 0, i64 0
  %mib1 = getelementptr inbounds [2 x i32], ptr %mib, i64 0, i64 1
  store i32 6, ptr %mib0, align 4
  store i32 25, ptr %mib1, align 4
  store i32 0, ptr %val, align 4
  store i64 4, ptr %len, align 8
  %rc1 = call i32 @sys_sysctl_raw(ptr %mib, i32 2, ptr %val, ptr %len)
  %ok1 = icmp eq i32 %rc1, 0
  br i1 %ok1, label %check_val1, label %try_ncpu

check_val1:
  %v1 = load i32, ptr %val, align 4
  %pos1 = icmp sgt i32 %v1, 0
  br i1 %pos1, label %clamp, label %try_ncpu

try_ncpu:
  store i32 3, ptr %mib1, align 4
  store i32 0, ptr %val, align 4
  store i64 4, ptr %len, align 8
  %rc2 = call i32 @sys_sysctl_raw(ptr %mib, i32 2, ptr %val, ptr %len)
  %ok2 = icmp eq i32 %rc2, 0
  br i1 %ok2, label %check_val2, label %fallback

check_val2:
  %v2 = load i32, ptr %val, align 4
  %pos2 = icmp sgt i32 %v2, 0
  br i1 %pos2, label %clamp, label %fallback

clamp:
  %raw = phi i32 [ %v1, %check_val1 ], [ %v2, %check_val2 ]
  %lt1 = icmp slt i32 %raw, 1
  %c1 = select i1 %lt1, i32 1, i32 %raw
  %gt128 = icmp sgt i32 %c1, 128
  %c2 = select i1 %gt128, i32 128, i32 %c1
  ret i32 %c2

fallback:
  ret i32 4
}

; Return total physical RAM in bytes via sysctl(CTL_HW=6, HW_MEMSIZE=24)
define i64 @sys_total_ram() {
entry:
  %mib = alloca [2 x i32], align 4
  %val = alloca i64, align 8
  %len = alloca i64, align 8
  %mib0 = getelementptr inbounds [2 x i32], ptr %mib, i64 0, i64 0
  %mib1 = getelementptr inbounds [2 x i32], ptr %mib, i64 0, i64 1
  store i32 6, ptr %mib0, align 4
  store i32 24, ptr %mib1, align 4
  store i64 0, ptr %val, align 8
  store i64 8, ptr %len, align 8
  %rc = call i32 @sys_sysctl_raw(ptr %mib, i32 2, ptr %val, ptr %len)
  %ok = icmp eq i32 %rc, 0
  %v = load i64, ptr %val, align 8
  %pos = icmp sgt i64 %v, 0
  %good = and i1 %ok, %pos
  %res = select i1 %good, i64 %v, i64 17179869184
  ret i64 %res
}

; Return available free disk bytes at %path via Darwin x86_64 SYS_statfs64 (0x2000159 = 33554777)
define i64 @sys_free_disk(ptr %path) {
entry:
  %buf = alloca [2176 x i8], align 8
  %rc = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554777, ptr %path, ptr %buf)
  %ok = icmp eq i64 %rc, 0
  br i1 %ok, label %calc, label %fail
calc:
  %bs32 = load i32, ptr %buf, align 4
  %bs64 = zext i32 %bs32 to i64
  %p_ba = getelementptr inbounds i8, ptr %buf, i64 24
  %ba = load i64, ptr %p_ba, align 8
  %bytes = mul i64 %bs64, %ba
  ret i64 %bytes
fail:
  ret i64 -1
}

; Punch a sparse hole in [off, off+len) via Darwin x86_64 SYS_fcntl (0x200005c = 33554524), F_PUNCHHOLE = 99
define i32 @sys_punch_hole(i32 %fd, i64 %off, i64 %len) {
entry:
  %bad = icmp sle i64 %len, 0
  br i1 %bad, label %ret_ok, label %do_punch
ret_ok:
  ret i32 0
do_punch:
  %fp = alloca { i32, i32, i64, i64 }, align 8
  %p0 = getelementptr inbounds { i32, i32, i64, i64 }, ptr %fp, i32 0, i32 0
  %p1 = getelementptr inbounds { i32, i32, i64, i64 }, ptr %fp, i32 0, i32 1
  %p2 = getelementptr inbounds { i32, i32, i64, i64 }, ptr %fp, i32 0, i32 2
  %p3 = getelementptr inbounds { i32, i32, i64, i64 }, ptr %fp, i32 0, i32 3
  store i32 0, ptr %p0, align 4
  store i32 0, ptr %p1, align 4
  store i64 %off, ptr %p2, align 8
  store i64 %len, ptr %p3, align 8
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554524, i64 %fd64, i64 99, ptr %fp)
  %rc32 = trunc i64 %rc64 to i32
  ret i32 %rc32
}

; Disable OS page-cache caching for sequential spill fds via Darwin x86_64 SYS_fcntl (0x200005c), F_NOCACHE = 48
define i32 @sys_set_nocache(i32 %fd) {
entry:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554524, i64 %fd64, i64 48, i64 1)
  %rc32 = trunc i64 %rc64 to i32
  ret i32 %rc32
}

; SYS_pread = 0x2000099 (33554585)
define i64 @sys_pread(i32 %fd, ptr %buf, i64 %len, i64 %off) {
entry:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},{rdx},{r10},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554585, i64 %fd64, ptr %buf, i64 %len, i64 %off)
  ret i64 %rc64
}

; SYS_pwrite = 0x200009a (33554586)
define i64 @sys_pwrite(i32 %fd, ptr %buf, i64 %len, i64 %off) {
entry:
  %fd64 = sext i32 %fd to i64
  %rc64 = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},{rdx},{r10},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554586, i64 %fd64, ptr %buf, i64 %len, i64 %off)
  ret i64 %rc64
}

; Wall-clock time in milliseconds via Darwin SYS_gettimeofday (0x2000074 = 33554548)
; Darwin x86_64 gettimeofday(&tv, NULL, NULL) returns tv_sec in rax, tv_usec in rdx (and writes tv).
define i64 @sys_time_ms() {
entry:
  %tv = alloca [2 x i64], align 8
  %p0 = getelementptr inbounds [2 x i64], ptr %tv, i64 0, i64 0
  %p1 = getelementptr inbounds [2 x i64], ptr %tv, i64 0, i64 1
  store i64 0, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Axorl %eax, %eax\0Axorl %edx, %edx\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554548, ptr %tv, ptr null, ptr null)
  %r_sec = extractvalue { i64, i64 } %res, 0
  %r_usec = extractvalue { i64, i64 } %res, 1
  %has_reg = icmp sgt i64 %r_sec, 0
  %m_sec = load i64, ptr %p0, align 8
  %m_usec = load i64, ptr %p1, align 8
  %sec = select i1 %has_reg, i64 %r_sec, i64 %m_sec
  %usec_raw = select i1 %has_reg, i64 %r_usec, i64 %m_usec
  %usec32 = trunc i64 %usec_raw to i32
  %usec = sext i32 %usec32 to i64
  %sec_ms = mul i64 %sec, 1000
  %sub_ms = sdiv i64 %usec, 1000
  %ms = add i64 %sec_ms, %sub_ms
  ret i64 %ms
}

; SYS_execve = 0x200003b (33554491)
define i64 @sys_execve(ptr %path, ptr %argv, ptr %envp) {
entry:
  %ret = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554491, ptr %path, ptr %argv, ptr %envp)
  ret i64 %ret
}

; SYS_dup2 = 0x200005a (33554522)
define i64 @sys_dup2(i64 %oldfd, i64 %newfd) {
entry:
  %ret = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554522, i64 %oldfd, i64 %newfd)
  ret i64 %ret
}

; SYS_exit = 0x2000001
define void @sys_exit(i32 %code) noreturn {
entry:
  %c64 = sext i32 %code to i64
  call void asm sideeffect
    "syscall",
    "{rax},{rdi},~{rcx},~{r11}"
    (i64 33554433, i64 %c64)
  unreachable
}

@g_envp = internal global ptr null, align 8

define ptr @sys_get_envp() {
entry:
  %e = load ptr, ptr @g_envp, align 8
  ret ptr %e
}

define i32 @sys_os_id() {
entry:
  ret i32 1
}

declare ptr @dlopen(ptr, i32)
declare ptr @dlsym(ptr, ptr)
declare i32 @dlclose(ptr)

define ptr @sys_dlopen(ptr %path) {
entry:
  %h = call ptr @dlopen(ptr %path, i32 5)
  ret ptr %h
}

define ptr @sys_dlsym(ptr %handle, ptr %sym) {
entry:
  %p = call ptr @dlsym(ptr %handle, ptr %sym)
  ret ptr %p
}

define i32 @sys_dlclose(ptr %handle) {
entry:
  %r = call i32 @dlclose(ptr %handle)
  ret i32 %r
}

; SYS_mkdir = 0x2000088 (33554568)
define i32 @sys_mkdir(ptr %path) {
entry:
  %ret = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554568, ptr %path, i64 493)
  %r32 = trunc i64 %ret to i32
  ret i32 %r32
}

; SYS_unlink = 0x200000a (33554442)
define i32 @sys_unlink(ptr %path) {
entry:
  %ret = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554442, ptr %path)
  %r32 = trunc i64 %ret to i32
  ret i32 %r32
}

; SYS_rename = 0x2000080 (33554560)
define i32 @sys_rename(ptr %oldp, ptr %newp) {
entry:
  %ret = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554560, ptr %oldp, ptr %newp)
  %r32 = trunc i64 %ret to i32
  ret i32 %r32
}

; SYS_ulock_wait = 0x2000203 (33554947)
define void @sys_sleep_us(i32 %us) {
entry:
  %ok = icmp ugt i32 %us, 0
  br i1 %ok, label %do_wait, label %done
do_wait:
  %dummy = alloca i32, align 4
  store i32 0, ptr %dummy, align 4
  %us64 = zext i32 %us to i64
  %ret = call i64 asm sideeffect
    "syscall\0Ajnc 1f\0Anegq %rax\0A1:",
    "={rax},{rax},{rdi},{rsi},{rdx},{r10},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554947, i64 1, ptr %dummy, i64 0, i64 %us64)
  br label %done
done:
  ret void
}

define i64 @sys_time_us() {
entry:
  %tv = alloca [2 x i64], align 8
  %p0 = getelementptr inbounds [2 x i64], ptr %tv, i64 0, i64 0
  %p1 = getelementptr inbounds [2 x i64], ptr %tv, i64 0, i64 1
  store i64 0, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  %res = call { i64, i64 } asm sideeffect
    "syscall\0Ajnc 1f\0Axorl %eax, %eax\0Axorl %edx, %edx\0A1:",
    "={rax},={rdx},{rax},{rdi},{rsi},{rdx},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags},~{memory}"
    (i64 33554548, ptr %tv, ptr null, ptr null)
  %r_sec = extractvalue { i64, i64 } %res, 0
  %r_usec = extractvalue { i64, i64 } %res, 1
  %has_reg = icmp sgt i64 %r_sec, 0
  %m_sec = load i64, ptr %p0, align 8
  %m_usec = load i64, ptr %p1, align 8
  %sec = select i1 %has_reg, i64 %r_sec, i64 %m_sec
  %usec_raw = select i1 %has_reg, i64 %r_usec, i64 %m_usec
  %usec32 = trunc i64 %usec_raw to i32
  %usec = sext i32 %usec32 to i64
  %sec_us = mul i64 %sec, 1000000
  %us = add i64 %sec_us, %usec
  ret i64 %us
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

; Mach-O LC_MAIN entry point (_start). dyld passes rdi = argc, rsi = argv (envp = argv + argc + 1).
define void @start(i32 %argc, ptr %argv) noreturn {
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
