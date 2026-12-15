; IronTLA no_std Runtime - Windows x86_64 (Win64 COFF, zero CRT / zero libc)
; Calls ONLY Win32 kernel32.dll APIs directly; zero MSVCRT/UCRT symbols.

target datalayout = "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-windows-msvc"

declare i32 @irontla_main(i32 %argc, ptr %argv)
declare void @io_flush_all()

; Win32 kernel32.dll API declarations (zero CRT)
declare ptr  @GetStdHandle(i32)
declare i32  @WriteFile(ptr, ptr, i32, ptr, ptr)
declare i32  @ReadFile(ptr, ptr, i32, ptr, ptr)
declare ptr  @CreateFileA(ptr, i32, i32, ptr, i32, i32, ptr)
declare i32  @CloseHandle(ptr)
declare i32  @GetFileSizeEx(ptr, ptr)
declare i32  @SetFilePointerEx(ptr, i64, ptr, i32)
declare i32  @SetEndOfFile(ptr)
declare ptr  @VirtualAlloc(ptr, i64, i32, i32)
declare i32  @VirtualFree(ptr, i64, i32)
declare ptr  @CreateFileMappingA(ptr, ptr, i32, i32, i32, ptr)
declare ptr  @MapViewOfFile(ptr, i32, i32, i32, i64)
declare void @ExitProcess(i32) noreturn
declare void @GetSystemInfo(ptr)
declare i32  @SwitchToThread()
declare ptr  @GetCommandLineA()
declare ptr  @CreateThread(ptr, i64, ptr, ptr, i32, ptr)
declare i32  @WaitForSingleObject(ptr, i32)
declare ptr  @CreateEventA(ptr, i32, i32, ptr)
declare i32  @SetEvent(ptr)
declare i32  @ResetEvent(ptr)
declare i64  @GetTickCount64()

; File descriptor table mapping POSIX-style fd (3..63) -> Win32 HANDLE
@g_win_fds = internal global [64 x ptr] zeroinitializer, align 8
@g_win_argv = internal global [64 x ptr] zeroinitializer, align 8
@g_win_cmdbuf = internal global [4096 x i8] zeroinitializer, align 8
; Hash-indexed Win32 manual-reset Event handles backing @sys_ulock_wait/@sys_ulock_wake_all
@g_win_events = internal global [64 x ptr] zeroinitializer, align 8

@llvm.used = appending global [4 x ptr] [ptr @sys_thread_spawn, ptr @sys_thread_join, ptr @sys_ulock_wait, ptr @sys_ulock_wake_all], section "llvm.metadata"

define internal ptr @win_fd_to_handle(i32 %fd) {
entry:
  %is0 = icmp eq i32 %fd, 0
  br i1 %is0, label %h_in, label %c1
h_in:
  %hi = call ptr @GetStdHandle(i32 -10)
  ret ptr %hi
c1:
  %is1 = icmp eq i32 %fd, 1
  br i1 %is1, label %h_out, label %c2
h_out:
  %ho = call ptr @GetStdHandle(i32 -11)
  ret ptr %ho
c2:
  %is2 = icmp eq i32 %fd, 2
  br i1 %is2, label %h_err, label %c_tbl
h_err:
  %he = call ptr @GetStdHandle(i32 -12)
  ret ptr %he
c_tbl:
  %ge3 = icmp sge i32 %fd, 3
  %lt64 = icmp slt i32 %fd, 64
  %ok = and i1 %ge3, %lt64
  br i1 %ok, label %load_h, label %ret_null
load_h:
  %idx = zext i32 %fd to i64
  %p = getelementptr inbounds [64 x ptr], ptr @g_win_fds, i64 0, i64 %idx
  %h = load ptr, ptr %p, align 8
  ret ptr %h
ret_null:
  ret ptr null
}

define i64 @sys_write(i32 %fd, ptr %buf, i64 %len) {
entry:
  %h = call ptr @win_fd_to_handle(i32 %fd)
  %is_null = icmp eq ptr %h, null
  br i1 %is_null, label %fail, label %do_write
do_write:
  %written = alloca i32, align 4
  store i32 0, ptr %written, align 4
  %len32 = trunc i64 %len to i32
  %ok = call i32 @WriteFile(ptr %h, ptr %buf, i32 %len32, ptr %written, ptr null)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %ret_w, label %fail
ret_w:
  %w = load i32, ptr %written, align 4
  %w64 = zext i32 %w to i64
  ret i64 %w64
fail:
  ret i64 -1
}

define i64 @sys_read(i32 %fd, ptr %buf, i64 %len) {
entry:
  %h = call ptr @win_fd_to_handle(i32 %fd)
  %is_null = icmp eq ptr %h, null
  br i1 %is_null, label %fail, label %do_read
do_read:
  %nread = alloca i32, align 4
  store i32 0, ptr %nread, align 4
  %len32 = trunc i64 %len to i32
  %ok = call i32 @ReadFile(ptr %h, ptr %buf, i32 %len32, ptr %nread, ptr null)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %ret_r, label %fail
ret_r:
  %r = load i32, ptr %nread, align 4
  %r64 = zext i32 %r to i64
  ret i64 %r64
fail:
  ret i64 -1
}

; Translates canonical open flags (0=O_RDONLY, 1=O_WRONLY, 2=O_RDWR, 0x200=O_CREAT, 0x400=O_TRUNC)
define i32 @sys_open(ptr %path, i32 %flags, i32 %mode) {
entry:
  %acc = and i32 %flags, 3
  %is_ro = icmp eq i32 %acc, 0
  %is_wo = icmp eq i32 %acc, 1
  ; GENERIC_READ=0x80000000 (-2147483648), GENERIC_WRITE=0x40000000 (1073741824), RW=-1073741824
  %a1 = select i1 %is_wo, i32 1073741824, i32 -1073741824
  %desired = select i1 %is_ro, i32 -2147483648, i32 %a1
  %has_creat = and i32 %flags, 512
  %c_nz = icmp ne i32 %has_creat, 0
  ; CREATE_ALWAYS=2, OPEN_EXISTING=3
  %disp = select i1 %c_nz, i32 2, i32 3
  ; FILE_SHARE_READ|FILE_SHARE_WRITE=3, FILE_ATTRIBUTE_NORMAL=128
  %h = call ptr @CreateFileA(ptr %path, i32 %desired, i32 3, ptr null, i32 %disp, i32 128, ptr null)
  %h_int = ptrtoint ptr %h to i64
  %invalid = icmp eq i64 %h_int, -1
  %is_null = icmp eq ptr %h, null
  %bad = or i1 %invalid, %is_null
  br i1 %bad, label %fail, label %find_slot

find_slot:
  br label %slot_loop
slot_loop:
  %i = phi i64 [ 3, %find_slot ], [ %i_n, %slot_next ]
  %more = icmp slt i64 %i, 64
  br i1 %more, label %slot_body, label %fail_close
slot_body:
  %p = getelementptr inbounds [64 x ptr], ptr @g_win_fds, i64 0, i64 %i
  %cur = load ptr, ptr %p, align 8
  %free = icmp eq ptr %cur, null
  br i1 %free, label %take_slot, label %slot_next
take_slot:
  store ptr %h, ptr %p, align 8
  %fd = trunc i64 %i to i32
  ret i32 %fd
slot_next:
  %i_n = add i64 %i, 1
  br label %slot_loop

fail_close:
  %cc = call i32 @CloseHandle(ptr %h)
  br label %fail
fail:
  ret i32 -1
}

define i32 @sys_close(i32 %fd) {
entry:
  %ge3 = icmp sge i32 %fd, 3
  %lt64 = icmp slt i32 %fd, 64
  %ok = and i1 %ge3, %lt64
  br i1 %ok, label %do_close, label %done
do_close:
  %idx = zext i32 %fd to i64
  %p = getelementptr inbounds [64 x ptr], ptr @g_win_fds, i64 0, i64 %idx
  %h = load ptr, ptr %p, align 8
  store ptr null, ptr %p, align 8
  %nz = icmp ne ptr %h, null
  br i1 %nz, label %call_close, label %done
call_close:
  %rc = call i32 @CloseHandle(ptr %h)
  br label %done
done:
  ret i32 0
}

define i32 @sys_fstat(i32 %fd, ptr %statbuf) {
entry:
  %sz = call i64 @sys_file_size(i32 %fd)
  %bad = icmp slt i64 %sz, 0
  br i1 %bad, label %fail, label %ok
ok:
  %p_sz = getelementptr inbounds i8, ptr %statbuf, i64 96
  store i64 %sz, ptr %p_sz, align 8
  ret i32 0
fail:
  ret i32 -1
}

define i64 @sys_file_size(i32 %fd) {
entry:
  %h = call ptr @win_fd_to_handle(i32 %fd)
  %is_null = icmp eq ptr %h, null
  br i1 %is_null, label %fail, label %do_sz
do_sz:
  %sz = alloca i64, align 8
  store i64 0, ptr %sz, align 8
  %ok = call i32 @GetFileSizeEx(ptr %h, ptr %sz)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %ret_sz, label %fail
ret_sz:
  %v = load i64, ptr %sz, align 8
  ret i64 %v
fail:
  ret i64 -1
}

define i64 @sys_lseek(i32 %fd, i64 %offset, i32 %whence) {
entry:
  %h = call ptr @win_fd_to_handle(i32 %fd)
  %is_null = icmp eq ptr %h, null
  br i1 %is_null, label %fail, label %do_seek
do_seek:
  %newp = alloca i64, align 8
  store i64 0, ptr %newp, align 8
  %ok = call i32 @SetFilePointerEx(ptr %h, i64 %offset, ptr %newp, i32 %whence)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %ret_p, label %fail
ret_p:
  %v = load i64, ptr %newp, align 8
  ret i64 %v
fail:
  ret i64 -1
}

define i32 @sys_ftruncate(i32 %fd, i64 %len) {
entry:
  %h = call ptr @win_fd_to_handle(i32 %fd)
  %is_null = icmp eq ptr %h, null
  br i1 %is_null, label %fail, label %do_trunc
do_trunc:
  %pos = call i64 @sys_lseek(i32 %fd, i64 %len, i32 0)
  %ok1 = icmp sge i64 %pos, 0
  br i1 %ok1, label %do_eof, label %fail
do_eof:
  %ok2 = call i32 @SetEndOfFile(ptr %h)
  %good = icmp ne i32 %ok2, 0
  %rc = select i1 %good, i32 0, i32 -1
  ret i32 %rc
fail:
  ret i32 -1
}

; Anonymous memory via VirtualAlloc (MEM_COMMIT|MEM_RESERVE=0x3000, PAGE_READWRITE=4)
define ptr @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset) {
entry:
  %p = call ptr @VirtualAlloc(ptr %addr, i64 %len, i32 12288, i32 4)
  ret ptr %p
}

define ptr @sys_mmap_shared(i64 %len) {
entry:
  %p = call ptr @VirtualAlloc(ptr null, i64 %len, i32 12288, i32 4)
  ret ptr %p
}

define ptr @sys_mmap_file(i32 %fd, i64 %len) {
entry:
  %h = call ptr @win_fd_to_handle(i32 %fd)
  %is_null = icmp eq ptr %h, null
  br i1 %is_null, label %fail, label %do_map
do_map:
  %hi = lshr i64 %len, 32
  %hi32 = trunc i64 %hi to i32
  %lo32 = trunc i64 %len to i32
  ; PAGE_READWRITE = 4
  %fm = call ptr @CreateFileMappingA(ptr %h, ptr null, i32 4, i32 %hi32, i32 %lo32, ptr null)
  %fm_null = icmp eq ptr %fm, null
  br i1 %fm_null, label %fail, label %do_view
do_view:
  ; FILE_MAP_ALL_ACCESS = 0xF001F (983071)
  %view = call ptr @MapViewOfFile(ptr %fm, i32 983071, i32 0, i32 0, i64 %len)
  %cc = call i32 @CloseHandle(ptr %fm)
  ret ptr %view
fail:
  ret ptr null
}

; MEM_RELEASE = 0x8000 (32768)
define i32 @sys_munmap(ptr %addr, i64 %len) {
entry:
  %ok = call i32 @VirtualFree(ptr %addr, i64 0, i32 32768)
  %good = icmp ne i32 %ok, 0
  %rc = select i1 %good, i32 0, i32 -1
  ret i32 %rc
}

define i32 @sys_madvise_dontneed(ptr %addr, i64 %len) {
entry:
  ret i32 0
}

define i32 @sys_madvise_hugepage(ptr %addr, i64 %len) {
entry:
  ret i32 0
}

; Win32 has no POSIX fork; return -1 so checker stays in single-worker fast path.
define i32 @sys_fork() {
entry:
  ret i32 -1
}

define i64 @sys_free_disk(ptr %path) {
entry:
  ret i64 1099511627776
}

define i32 @sys_punch_hole(i32 %fd, i64 %off, i64 %len) {
entry:
  ret i32 0
}

define i32 @sys_set_nocache(i32 %fd) {
entry:
  ret i32 0
}

define i64 @sys_pread(i32 %fd, ptr %buf, i64 %len, i64 %off) {
entry:
  ret i64 -1
}

define i64 @sys_pwrite(i32 %fd, ptr %buf, i64 %len, i64 %off) {
entry:
  ret i64 -1
}

define i32 @sys_wait4(i32 %pid, ptr %status) {
entry:
  ret i32 -1
}

define i64 @sys_execve(ptr %path, ptr %argv, ptr %envp) {
entry:
  ret i64 -1
}

define i64 @sys_dup2(i64 %oldfd, i64 %newfd) {
entry:
  ret i64 -1
}

define void @sys_sched_yield() alwaysinline {
entry:
  call void asm sideeffect "pause", "~{memory}"()
  %rc = call i32 @SwitchToThread()
  ret void
}

; Native Win32 multi-core thread spawn & join via kernel32.dll (zero CRT)
define ptr @sys_thread_spawn(ptr %fn, ptr %arg) {
entry:
  %h = call ptr @CreateThread(ptr null, i64 0, ptr %fn, ptr %arg, i32 0, ptr null)
  ret ptr %h
}

define i32 @sys_thread_join(ptr %handle) {
entry:
  %is_null = icmp eq ptr %handle, null
  br i1 %is_null, label %fail, label %do_wait
do_wait:
  ; INFINITE = 0xFFFFFFFF (-1)
  %w = call i32 @WaitForSingleObject(ptr %handle, i32 -1)
  %c = call i32 @CloseHandle(ptr %handle)
  %ok = icmp eq i32 %w, 0
  %rc = select i1 %ok, i32 0, i32 -1
  ret i32 %rc
fail:
  ret i32 -1
}

; Lazily allocate a Win32 manual-reset Event for wait-address %addr
define internal ptr @win_get_event(ptr %addr) {
entry:
  %pi = ptrtoint ptr %addr to i64
  %sh = lshr i64 %pi, 3
  %idx = and i64 %sh, 63
  %slot = getelementptr inbounds [64 x ptr], ptr @g_win_events, i64 0, i64 %idx
  %cur = load atomic ptr, ptr %slot acquire, align 8
  %has = icmp ne ptr %cur, null
  br i1 %has, label %ret_cur, label %mk_ev
ret_cur:
  ret ptr %cur
mk_ev:
  ; bManualReset = 1, bInitialState = 0
  %ev = call ptr @CreateEventA(ptr null, i32 1, i32 0, ptr null)
  %ev_null = icmp eq ptr %ev, null
  br i1 %ev_null, label %ret_null, label %install
install:
  %cx = cmpxchg ptr %slot, ptr null, ptr %ev acq_rel acquire
  %won = extractvalue { ptr, i1 } %cx, 1
  br i1 %won, label %ret_ev, label %lost
ret_ev:
  ret ptr %ev
lost:
  %existing = extractvalue { ptr, i1 } %cx, 0
  %cc = call i32 @CloseHandle(ptr %ev)
  ret ptr %existing
ret_null:
  ret ptr null
}

; Win32 futex-equivalent wait/wake_all backed by manual-reset Events (zero CRT)
define i32 @sys_ulock_wait(ptr %addr, i32 %val) {
entry:
  %ev = call ptr @win_get_event(ptr %addr)
  %ev_null = icmp eq ptr %ev, null
  br i1 %ev_null, label %fallback, label %check_val
check_val:
  %r = call i32 @ResetEvent(ptr %ev)
  %cur = load atomic i32, ptr %addr seq_cst, align 4
  %still_eq = icmp eq i32 %cur, %val
  br i1 %still_eq, label %do_wait, label %done
do_wait:
  ; Bounded 10ms wait prevents any ResetEvent/SetEvent lost-wakeup race
  %w = call i32 @WaitForSingleObject(ptr %ev, i32 10)
  br label %done
fallback:
  call void @sys_sched_yield()
  br label %done
done:
  ret i32 0
}

define i32 @sys_ulock_wake_all(ptr %addr) {
entry:
  %ev = call ptr @win_get_event(ptr %addr)
  %ev_null = icmp eq ptr %ev, null
  br i1 %ev_null, label %done, label %do_wake
do_wake:
  %s = call i32 @SetEvent(ptr %ev)
  br label %done
done:
  ret i32 0
}

; SYSTEM_INFO (48 bytes on Win64; dwNumberOfProcessors is i32 at offset 32)
define i32 @sys_ncpu() {
entry:
  %si = alloca [48 x i8], align 8
  call void @GetSystemInfo(ptr %si)
  %p_n = getelementptr inbounds i8, ptr %si, i64 32
  %n = load i32, ptr %p_n, align 4
  %lt1 = icmp slt i32 %n, 1
  %r1 = select i1 %lt1, i32 1, i32 %n
  %gt128 = icmp sgt i32 %r1, 128
  %r2 = select i1 %gt128, i32 128, i32 %r1
  ret i32 %r2
}

declare dllimport i32 @GlobalMemoryStatusEx(ptr)

define i64 @sys_total_ram() {
entry:
  %ms = alloca [64 x i8], align 8
  store i32 64, ptr %ms, align 4
  %ok = call i32 @GlobalMemoryStatusEx(ptr %ms)
  %nz = icmp ne i32 %ok, 0
  br i1 %nz, label %read_ram, label %fb
read_ram:
  %p_tot = getelementptr inbounds i8, ptr %ms, i64 8
  %tot = load i64, ptr %p_tot, align 8
  %pos = icmp sgt i64 %tot, 0
  %res = select i1 %pos, i64 %tot, i64 17179869184
  ret i64 %res
fb:
  ret i64 17179869184
}

define ptr @sys_get_envp() {
entry:
  ret ptr null
}

define i64 @sys_time_ms() {
entry:
  %ms = call i64 @GetTickCount64()
  ret i64 %ms
}

define void @sys_exit(i32 %code) noreturn {
entry:
  call void @ExitProcess(i32 %code)
  unreachable
}

; Win64 stack-probe helper (__chkstk) for stack frames >= 4096 bytes.
; Preserves all registers and probes each 4096-byte guard page down to rsp - rax.
define void @__chkstk() naked {
entry:
  call void asm sideeffect "subq $$16, %rsp\0Amovq %r10, (%rsp)\0Amovq %r11, 8(%rsp)\0Axorq %r11, %r11\0Aleaq 24(%rsp), %r10\0Asubq %rax, %r10\0Acmovbq %r11, %r10\0Amovq %gs:16, %r11\0Acmpq %r11, %r10\0Ajae 2f\0Aandq $$-4096, %r10\0A1:\0Aleaq -4096(%r11), %r11\0Atestb %r11b, (%r11)\0Acmpq %r10, %r11\0Ajne 1b\0A2:\0Amovq (%rsp), %r10\0Amovq 8(%rsp), %r11\0Aaddq $$16, %rsp\0Aretq\0A", ""()
  unreachable
}

; Win64 no-CRT entry point: parses GetCommandLineA() into argc/argv and calls @irontla_main
define void @start() noreturn {
entry:
  %cmd = call ptr @GetCommandLineA()
  br label %parse_loop

parse_loop:
  %si = phi i64 [ 0, %entry ], [ %si_skip, %skip_ws ], [ %si_tok_end, %tok_end ]
  %di = phi i64 [ 0, %entry ], [ %di, %skip_ws ], [ %di_tok_end, %tok_end ]
  %argc = phi i32 [ 0, %entry ], [ %argc, %skip_ws ], [ %argc_n, %tok_end ]
  %p_c = getelementptr inbounds i8, ptr %cmd, i64 %si
  %ch = load i8, ptr %p_c, align 1
  %is_end = icmp eq i8 %ch, 0
  br i1 %is_end, label %run_main, label %check_ws

check_ws:
  %is_sp = icmp eq i8 %ch, 32
  %is_tb = icmp eq i8 %ch, 9
  %is_ws = or i1 %is_sp, %is_tb
  br i1 %is_ws, label %skip_ws, label %start_tok

skip_ws:
  %si_skip = add i64 %si, 1
  br label %parse_loop

start_tok:
  %full = icmp sge i32 %argc, 63
  br i1 %full, label %run_main, label %tok_init

tok_init:
  %tok_ptr = getelementptr inbounds [4096 x i8], ptr @g_win_cmdbuf, i64 0, i64 %di
  %aidx = zext i32 %argc to i64
  %p_av = getelementptr inbounds [64 x ptr], ptr @g_win_argv, i64 0, i64 %aidx
  store ptr %tok_ptr, ptr %p_av, align 8
  %in_q0 = icmp eq i8 %ch, 34
  %si0 = select i1 %in_q0, i64 1, i64 0
  %si_start = add i64 %si, %si0
  br label %tok_loop

tok_loop:
  %tsi = phi i64 [ %si_start, %tok_init ], [ %tsi_n, %skip_store_ch ]
  %tdi = phi i64 [ %di, %tok_init ], [ %tdi_n, %skip_store_ch ]
  %ptc = getelementptr inbounds i8, ptr %cmd, i64 %tsi
  %tc = load i8, ptr %ptc, align 1
  %t_nul = icmp eq i8 %tc, 0
  br i1 %t_nul, label %tok_end, label %tok_chk_end

tok_chk_end:
  br i1 %in_q0, label %chk_q, label %chk_sp
chk_q:
  %end_q = icmp eq i8 %tc, 34
  br i1 %end_q, label %tok_end_q, label %tok_copy
chk_sp:
  %tsp = icmp eq i8 %tc, 32
  %ttb = icmp eq i8 %tc, 9
  %tws = or i1 %tsp, %ttb
  br i1 %tws, label %tok_end, label %tok_copy

tok_copy:
  %buf_ok = icmp slt i64 %tdi, 4094
  br i1 %buf_ok, label %do_store_ch, label %skip_store_ch
do_store_ch:
  %pd = getelementptr inbounds [4096 x i8], ptr @g_win_cmdbuf, i64 0, i64 %tdi
  store i8 %tc, ptr %pd, align 1
  %tdi_inc = add i64 %tdi, 1
  br label %skip_store_ch
skip_store_ch:
  %tdi_n = phi i64 [ %tdi, %tok_copy ], [ %tdi_inc, %do_store_ch ]
  %tsi_n = add i64 %tsi, 1
  br label %tok_loop

tok_end_q:
  %tsi_q = add i64 %tsi, 1
  br label %tok_end

tok_end:
  %si_tok_end = phi i64 [ %tsi, %tok_loop ], [ %tsi, %chk_sp ], [ %tsi_q, %tok_end_q ]
  %p_nul = getelementptr inbounds [4096 x i8], ptr @g_win_cmdbuf, i64 0, i64 %tdi
  store i8 0, ptr %p_nul, align 1
  %di_tok_end = add i64 %tdi, 1
  %argc_n = add i32 %argc, 1
  br label %parse_loop

run_main:
  %rc = call i32 @irontla_main(i32 %argc, ptr @g_win_argv)
  call void @io_flush_all()
  call void @sys_exit(i32 %rc)
  unreachable
}
