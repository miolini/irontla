# IronTLA `no_std` LLVM IR Toolchain & Runtime Specification

## 1. Host Environment (Verified)

- **OS / Architecture**: macOS arm64 (`Darwin 27.3.0`, `RELEASE_ARM64_T6020`)
- **System Compiler**: Apple clang 21.0.0 (`/usr/bin/clang`)
- **Homebrew LLVM**: LLVM 23.1.4 (`/opt/homebrew/opt/llvm/bin/{clang,llvm-as,opt,llc,llvm-link}`)
- **SDK**: `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk`

## 2. Target Triple & Data Layout

All `.ll` files in IronTLA (both `runtime/*.ll` and `src/*.ll`) must use modern LLVM IR with opaque pointers (`ptr`) and the following header:

```llvm
target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"
```

- Verified identical datalayout across both Apple clang 21 and Homebrew clang 23.
- Using `arm64-apple-macosx14.0.0` with `-Wno-override-module` compiles cleanly without warnings on both toolchains.

## 3. Compiling & Linking in `no_std` Mode (Zero libc)

### Whole-Program LLVM IR LTO Pipeline (`Makefile` default for `build/irontla` and `build/test_runtime`)
```sh
llvm-link runtime/*.ll src/*.ll -o build/irontla.bc
opt --disable-simplify-libcalls --internalize-public-api-list=start -passes='internalize,default<O3>' build/irontla.bc -o build/irontla.opt.bc
llc -O3 -mcpu=native -filetype=obj -relocation-model=pic build/irontla.opt.bc -o build/irontla.o
clang -nostdlib -lSystem -e _start build/irontla.o -o build/irontla
```
- **Important LLVM IR `-O2`/`-O3` gotcha**: Clang's `-fno-builtin` flag applies only to C/C++ frontends, not `.ll` inputs. Any `.ll` function containing a byte-copy/zero/strlen loop that LLVM's `LoopIdiomRecognize` pass could lower into libc `memcpy`/`memset`/`bzero`/`strlen` MUST carry `"no-builtins"` (`attributes #0 = { "no-builtins" }`), and `opt` is invoked with `--disable-simplify-libcalls`.
- Per-module compile check: `clang -O2 -fno-builtin -Wno-override-module -c <file>.ll -o <file>.o`.
- Optional IR verification: `/opt/homebrew/opt/llvm/bin/llvm-as <file>.ll -o /dev/null`.
- **Why `-lSystem` is required on macOS arm64**: Apple's `ld` and `dyld` refuse to load dynamic Mach-O executables that do not carry an `LC_LOAD_DYLIB` reference to `/usr/lib/libSystem.B.dylib` (`ld: dynamic executables or dylibs must link with libSystem.dylib`).
- **Zero libc calls verified**: `nm -u build/irontla` reports **0** undefined symbols. Every OS interaction goes directly through arm64 `svc #0x80` inline assembly in `runtime/sys.ll` (with `={x0},={x1}` outputs so Darwin's `(x0, x1)` return pair is 100% safe under LTO inlining).
- **Entry point**: LLVM symbol `@start` compiles to Mach-O `_start`. `dyld` invokes `_start` with `x0 = argc (i32)` and `x1 = argv (ptr)`. `@start` calls `@irontla_main(i32 %argc, ptr %argv)`, flushes buffered stdout/stderr via `@io_flush_all()`, and terminates via `@sys_exit(i32 %rc)`.

## 4. macOS arm64 Syscall ABI & Constants

- **Instruction**: `svc #0x80`
- **Syscall number register**: `x16` (plain positive BSD syscall number)
- **Argument registers**: `x0, x1, x2, x3, x4, x5`
- **Return register**: `x0` (and `x1` for `SYS_fork`: `x1 != 0` indicates child process)
- **Error convention**: Carry flag (`C`) is set on error (`b.cs`), with positive `errno` in `x0`. Our wrappers negate `x0` (`b.cc 1f; neg x0, x0; 1:`) so integer-returning syscalls return `-errno` (`< 0`), and `@sys_mmap` / `@sys_mmap_shared` return `null` on error.

### Verified Syscall Numbers (`<sys/syscall.h>`)
| Name | Number (`x16`) | Signature |
|---|---:|---|
| `SYS_exit` | `1` | `(i32 code) -> noreturn` |
| `SYS_fork` | `2` | `() -> i32` (`x1 != 0` => returns `0` in child, child PID in parent) |
| `SYS_read` | `3` | `(i32 fd, ptr buf, i64 len) -> i64` |
| `SYS_write` | `4` | `(i32 fd, ptr buf, i64 len) -> i64` |
| `SYS_open` | `5` | `(ptr path, i32 flags, i32 mode) -> i32` |
| `SYS_close` | `6` | `(i32 fd) -> i32` |
| `SYS_wait4` | `7` | `(i32 pid, ptr status, i32 options, ptr rusage) -> i32` |
| `SYS_munmap` | `73` | `(ptr addr, i64 len) -> i32` |
| `SYS_mmap` | `197` | `(ptr addr, i64 len, i32 prot, i32 flags, i32 fd, i64 off) -> ptr` |
| `SYS_lseek` | `199` | `(i32 fd, i64 off, i32 whence) -> i64` |
| `SYS_sysctl` | `202` | `(ptr mib, i32 namelen, ptr oldp, ptr oldlenp, ptr newp, i64 newlen) -> i32` |
| `SYS_fstat64` | `339` | `(i32 fd, ptr statbuf) -> i32` |
| `SYS_ulock_wait` | `515` | `(i32 op, ptr addr, i64 val, i32 timeout_us) -> i32` |
| `SYS_ulock_wake` | `516` | `(i32 op, ptr addr, i64 wake_val) -> i32` |

### Verified Constants
- `open` flags: `O_RDONLY = 0`, `O_WRONLY = 1`, `O_CREAT = 512 (0x200)`, `O_TRUNC = 1024 (0x400)`
- `mmap` prot: `PROT_READ = 1`, `PROT_WRITE = 2`, `PROT_READ | PROT_WRITE = 3`
- `mmap` flags: `MAP_SHARED = 1 (0x0001)`, `MAP_PRIVATE = 2 (0x0002)`, `MAP_ANON = 4096 (0x1000)`, `MAP_PRIVATE | MAP_ANON = 4098 (0x1002)`, `MAP_SHARED | MAP_ANON = 4097 (0x1001)`
- `sysctl` MIBs: `CTL_HW = 6`, `HW_AVAILCPU = 25`, `HW_NCPU = 3`
- `ulock` ops: `UL_COMPARE_AND_WAIT_SHARED = 3`, `ULF_WAKE_ALL = 0x100` (`UL_COMPARE_AND_WAIT_SHARED | ULF_WAKE_ALL = 0x103 = 259`)
- macOS arm64 page size: `16384` (16 KiB)
- `struct stat` (64-bit, `SYS_fstat64`): `sizeof = 144` bytes, `offsetof(st_mode) = 4`, `offsetof(st_size) = 96` (`i64`).

## 5. Exported Runtime ABI (`runtime/*.ll`)

### Struct Layouts
```llvm
%Arena = type { ptr, i64, i64 }       ; 24 bytes: { base, used, cap }
%Buf   = type { ptr, i64, i64 }       ; 24 bytes: { data, len, cap } (bytes)
%FpSet = type { ptr, i64, i64, i1 }   ; 32 bytes: { table, cap, count, has_zero } (tail byte 25 = is_swiss)
```

### `runtime/sys.ll`
```llvm
declare i64  @sys_write(i32 %fd, ptr %buf, i64 %len)
declare i64  @sys_read(i32 %fd, ptr %buf, i64 %len)
declare i32  @sys_open(ptr %path, i32 %flags, i32 %mode)
declare i32  @sys_close(i32 %fd)
declare i32  @sys_fstat(i32 %fd, ptr %statbuf)
declare i64  @sys_file_size(i32 %fd)
declare i64  @sys_lseek(i32 %fd, i64 %offset, i32 %whence)
declare ptr  @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset)
declare ptr  @sys_mmap_shared(i64 %len)                 ; 16KB-aligned MAP_SHARED|MAP_ANON
declare i32  @sys_munmap(ptr %addr, i64 %len)
declare i32  @sys_fork()                                ; 0 in child, child PID in parent, <0 on error
declare i32  @sys_wait4(i32 %pid, ptr %status)
declare void @sys_sched_yield()                         ; arm64 `yield` hint
declare i32  @sys_ncpu()                                ; CTL_HW/HW_AVAILCPU clamped to 1..16 (fallback 4)
declare i32  @sys_ulock_wait(ptr %addr, i32 %val)       ; cross-process Darwin futex wait
declare i32  @sys_ulock_wake_all(ptr %addr)             ; cross-process Darwin futex wake all
declare void @sys_exit(i32 %code) noreturn
; Entry point calls:
declare i32  @irontla_main(i32 %argc, ptr %argv)
```

### `runtime/mem.ll`
```llvm
declare i32  @arena_init(ptr %arena, i64 %cap)
declare ptr  @arena_alloc(ptr %arena, i64 %size)        ; 8-byte aligned, zero-initialized
declare void @arena_reset(ptr %arena)
declare void @arena_destroy(ptr %arena)

declare i32  @buf_init(ptr %buf, i64 %init_cap)
declare i32  @buf_reserve(ptr %buf, i64 %needed)
declare i32  @buf_push_bytes(ptr %buf, ptr %src, i64 %n)
declare i32  @buf_push_i64(ptr %buf, i64 %val)
declare i32  @buf_push_ptr(ptr %buf, ptr %val)
declare void @buf_free(ptr %buf)

declare ptr  @rt_memcpy(ptr %dst, ptr %src, i64 %n)
declare ptr  @rt_memset(ptr %dst, i8 %val, i64 %n)
declare i32  @rt_memcmp(ptr %a, ptr %b, i64 %n)
declare i64  @rt_strlen(ptr %s)
declare i1   @rt_streq(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare i32  @rt_strcmp(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare i32  @rt_cstrcmp(ptr %a, ptr %b)
declare i1   @rt_cstreq(ptr %a, ptr %b)
```

### `runtime/io.ll`
```llvm
declare void @io_flush(i32 %fd)
declare void @io_flush_all()
declare void @io_write_str(i32 %fd, ptr %buf, i64 %len)
declare void @io_write_cstr(i32 %fd, ptr %cstr)
declare void @io_write_char(i32 %fd, i8 %ch)
declare void @io_write_i64(i32 %fd, i64 %val)
declare void @io_write_u64(i32 %fd, i64 %val)
declare void @io_write_nl(i32 %fd)
declare ptr  @io_read_file(ptr %arena, ptr %path, ptr %out_len)
declare i64  @str_to_i64(ptr %buf, i64 %len, ptr %out_ok)
```

### `runtime/hash.ll`
```llvm
declare i64  @fnv1a_64(ptr %data, i64 %len)
declare i64  @hash_mix64(i64 %x)
declare i64  @hash_bytes(ptr %data, i64 %len)
declare i64  @hash_combine(i64 %h1, i64 %h2)

declare i32  @fp_set_init(ptr %set, i64 %init_cap)      ; NEON 16-way SwissTable (1-byte ctrl tags, 87.5% load)
declare i32  @fp_set_init_shared(ptr %set, i64 %cap_pow2) ; lock-free MAP_SHARED atomic table
declare i32  @fp_set_insert(ptr %set, i64 %fp)          ; 1 if new, 0 if already present
declare i32  @fp_set_insert_atomic(ptr %set, i64 %fp)   ; lock-free cmpxchg insert
declare void @fp_set_insert_batch(ptr %set, ptr %fps, i64 %n) ; prefetch-pipelined batch insert (8 ahead)
declare void @fp_set_insert_batch_atomic(ptr %set, ptr %fps, i64 %n)
declare i32  @fp_set_contains(ptr %set, i64 %fp)        ; 1 if present, 0 if not
declare i32  @fp_set_contains_atomic(ptr %set, i64 %fp) ; atomic acquire lookup
declare i64  @fp_set_count(ptr %set)
declare void @fp_set_free(ptr %set)

declare i32  @intern_str(ptr %buf, i64 %len)            ; returns unique i32 symbol ID >= 1
declare ptr  @intern_get_str(i32 %id, ptr %out_len)     ; returns NUL-terminated ptr, writes len to *out_len
```


---

## 6. Multi-Architecture Backends (`x86_64-darwin`, `x86_64-linux`, `riscv64-linux`, `x86_64-windows`)

All 14 portable `.ll` modules (`runtime/mem.ll`, `runtime/io.ll`, `runtime/hash.ll`, `runtime/test_main.ll`, and all 10 `src/*.ll` modules) omit hardcoded `target datalayout`/`target triple` directives and inherit target metadata from the selected OS backend during `llvm-link`:

| `TARGET` | Backend File | Triple | Syscall / OS ABI & Entry | Flag / API Notes |
| :--- | :--- | :--- | :--- | :--- |
| `arm64-darwin` | `runtime/sys_arm64_darwin.ll` | `arm64-apple-macosx14.0.0` | `svc #0x80` (`x16`), `cntvct_el0` `@sys_time_ms`, `@sys_get_envp`, `LC_MAIN` `@start(argc, argv)` | Native Darwin (`~{cc},~{memory}`) |
| `x86_64-darwin` | `runtime/sys_x86_64_darwin.ll` | `x86_64-apple-macosx14.0.0` | `syscall` (`rax = 0x2000000 + nr`, `rdx != 0` child fork, `SYS_gettimeofday` `@sys_time_ms`, `@sys_get_envp`, `pause`), `LC_MAIN` `@start` | Native Darwin (`~{dirflag},~{fpsr},~{flags},~{memory}`) |
| `x86_64-linux` | `runtime/sys_x86_64_linux.ll` | `x86_64-unknown-linux-gnu` | `syscall` (`read=0`, `write=1`, `close=3`, `fstat=5` [off 48], `lseek=8`, `mmap=9`, `munmap=11`, `fork=57`, `wait4=61`, `ftruncate=77`, `futex=202`, `sched_getaffinity=204`, `clock_gettime=228`, `exit_group=231`, `openat=257`, `pause`), ELF `_start` -> `@irontla_entry` | `O_CREAT`/`O_TRUNC` (`0x200->0x40`, `0x400->0x200`), `MAP_ANON` (`0x1000->0x4020` incl. `MAP_NORESERVE`), `~{dirflag},~{fpsr},~{flags}` |
| `riscv64-linux` / `riscv64-linux-gc` | `runtime/sys_riscv64_linux.ll` | `riscv64-unknown-linux-gnu` | `ecall` (`a7`: `ftruncate=46`, `openat=56`, `close=57`, `lseek=62`, `read=63`, `write=64`, `fstat=80` [off 48], `exit_group=94`, `futex=98`, `clock_gettime=113`, `sched_getaffinity=123`, `munmap=215`, `clone(SIGCHLD)=220`, `mmap=222`, `wait4=260`, Zihintpause `.insn 0x0100000f`), ELF `_start` -> `@irontla_entry` | Same Darwin->Linux translation incl. `MAP_NORESERVE` (`0x4020`) |
| `x86_64-windows` | `runtime/sys_x86_64_windows.ll` | `x86_64-pc-windows-msvc` | Win64 ABI calling strictly 22 `kernel32.dll` APIs (`CreateFileA`, `ReadFile`, `WriteFile`, `CloseHandle`, `GetFileSizeEx`, `SetFilePointerEx`, `SetEndOfFile`, `VirtualAlloc`, `VirtualFree`, `CreateFileMappingA`, `MapViewOfFile`, `GetSystemInfo`, `SwitchToThread`, `GetCommandLineA`, `GetStdHandle`, `ExitProcess`, `CreateThread`, `WaitForSingleObject`, `CreateEventA`, `SetEvent`, `ResetEvent`, `GetTickCount64`), `@sys_thread_spawn`/`@sys_thread_join`, Event-backed `@sys_ulock_*`, `@start` CLI parser, native `@__chkstk` | 0 CRT/libc symbols; 64-entry FD->HANDLE + Event tables |

### Verified Cross-Target Linking & Codegen (`make all-targets`)
- All 6 targets build cleanly across all 19 `.ll` modules (`verify-ir` OK) with **0 undefined libc/CRT symbols** (`nm -u` / `llvm-nm -u`).
- `arm64-darwin` (477 KB) & `x86_64-darwin` (487 KB, Rosetta 2): **118/118 PASS** across all 9 suites + **90/90 (100.0%) `tlaplus/Examples`** corpus sweep.
- `x86_64-linux` (489 KB, `-mcpu=x86-64-v3 -mattr=+avx2,+bmi2,+popcnt`): static ELF via `ld.lld -static -nostdlib -e _start`; AVX2 `vpaddq`/`vpmovmskb`, `tzcntl`, `popcntl`, `pause`.
- `riscv64-linux` (387 KB, `-mattr=+m,+a,+f,+d,+c,+zba,+zbb,+v`): static ELF via `ld.lld`; RVV `vset*vli`/`vle64.v`/`vmseq.vx`/`vadd.vv`, `sh*add`, `ctz`/`cpop`.
- `riscv64-linux-gc` (388 KB, `-mattr=+m,+a,+f,+d,+c,+zba,+zbb`): static ELF via `ld.lld`; `sh*add`, `ctz`/`cpop`, and **0 RVV instructions**.
- `x86_64-windows` (499 KB, `-mcpu=x86-64-v3 -mattr=+avx2,+bmi2,+popcnt -filetype=obj`): Win64 COFF `build/irontla-x86_64-windows.obj`; strictly 22 `kernel32.dll` imports, 0 CRT/libc symbols, native `@__chkstk` stack probe, AVX2/BMI2 SIMD verified via `llvm-objdump`.

### Disk-Backed Fingerprint Set Syscalls & Exports (All 4 Backends)
- `SYS_ftruncate`: Darwin `201` (`0x20000c9` on x86_64), x86_64-linux `77`, riscv64-linux `46`.
- `declare i32 @sys_ftruncate(i32 %fd, i64 %len)`
- `declare ptr @sys_mmap_file(i32 %fd, i64 %len)` (`PROT_READ|PROT_WRITE`, `MAP_SHARED`, offset `0`)
- `declare i32 @fp_set_init_file(ptr %set, ptr %path_cstr, i64 %cap_pow2)` (16KB-aligned `O_RDWR|O_CREAT|O_TRUNC` file-backed SwissTable `%FpSet`).
