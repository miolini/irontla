; IronTLA no_std Runtime - macOS arm64 Raw Syscalls & Entry Point
; Zero libc / libSystem calls: all OS calls use arm64 svc #0x80 directly.

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

declare i32 @irontla_main(i32 %argc, ptr %argv)
declare void @io_flush_all()

; SYS_write = 4
define i64 @sys_write(i32 %fd, ptr %buf, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret = call i64 asm sideeffect
    "mov x16, #4\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},{x1},{x2},~{x16},~{cc},~{memory}"
    (i64 %fd64, ptr %buf, i64 %len)
  ret i64 %ret
}

; SYS_read = 3
define i64 @sys_read(i32 %fd, ptr %buf, i64 %len) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret = call i64 asm sideeffect
    "mov x16, #3\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},{x1},{x2},~{x16},~{cc},~{memory}"
    (i64 %fd64, ptr %buf, i64 %len)
  ret i64 %ret
}

; SYS_open = 5
define i32 @sys_open(ptr %path, i32 %flags, i32 %mode) {
entry:
  %flags64 = zext i32 %flags to i64
  %mode64 = zext i32 %mode to i64
  %ret64 = call i64 asm sideeffect
    "mov x16, #5\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},{x1},{x2},~{x16},~{cc},~{memory}"
    (ptr %path, i64 %flags64, i64 %mode64)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_close = 6
define i32 @sys_close(i32 %fd) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret64 = call i64 asm sideeffect
    "mov x16, #6\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},~{x16},~{cc},~{memory}"
    (i64 %fd64)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_fstat64 = 339 (144-byte struct stat on macOS arm64; st_size is i64 at offset 96)
define i32 @sys_fstat(i32 %fd, ptr %statbuf) {
entry:
  %fd64 = sext i32 %fd to i64
  %ret64 = call i64 asm sideeffect
    "mov x16, #339\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},{x1},~{x16},~{cc},~{memory}"
    (i64 %fd64, ptr %statbuf)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; Convenience helper: returns file size in bytes, or < 0 on error.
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

; SYS_lseek = 199
define i64 @sys_lseek(i32 %fd, i64 %offset, i32 %whence) {
entry:
  %fd64 = sext i32 %fd to i64
  %w64 = sext i32 %whence to i64
  %ret = call i64 asm sideeffect
    "mov x16, #199\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},{x1},{x2},~{x16},~{cc},~{memory}"
    (i64 %fd64, i64 %offset, i64 %w64)
  ret i64 %ret
}

; SYS_mmap = 197 (returns mapped pointer, or null on error)
define ptr @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset) {
entry:
  %prot64 = zext i32 %prot to i64
  %flags64 = zext i32 %flags to i64
  %fd64 = sext i32 %fd to i64
  %ret = call ptr asm sideeffect
    "mov x16, #197\0Asvc #0x80\0Ab.cc 1f\0Amov x0, #0\0A1:",
    "={x0},{x0},{x1},{x2},{x3},{x4},{x5},~{x16},~{cc},~{memory}"
    (ptr %addr, i64 %len, i64 %prot64, i64 %flags64, i64 %fd64, i64 %offset)
  ret ptr %ret
}

; SYS_munmap = 73
define i32 @sys_munmap(ptr %addr, i64 %len) {
entry:
  %ret64 = call i64 asm sideeffect
    "mov x16, #73\0Asvc #0x80\0Ab.cc 1f\0Aneg x0, x0\0A1:",
    "={x0},{x0},{x1},~{x16},~{cc},~{memory}"
    (ptr %addr, i64 %len)
  %ret = trunc i64 %ret64 to i32
  ret i32 %ret
}

; SYS_exit = 1
define void @sys_exit(i32 %code) noreturn {
entry:
  %c64 = sext i32 %code to i64
  call void asm sideeffect
    "mov x16, #1\0Asvc #0x80",
    "{x0},~{x16}"
    (i64 %c64)
  unreachable
}

; Mach-O entry point (_start). dyld passes x0 = argc, x1 = argv.
define void @start(i32 %argc, ptr %argv) noreturn {
entry:
  %rc = call i32 @irontla_main(i32 %argc, ptr %argv)
  call void @io_flush_all()
  call void @sys_exit(i32 %rc)
  unreachable
}
