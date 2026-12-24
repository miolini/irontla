# IronTLA Makefile - 100% no_std LLVM IR (.ll) multi-architecture build system
# Zero C/Rust sources, zero libc calls.
# Uses whole-program LLVM IR LTO: llvm-link -> opt internalize+O3 -> llc -O3 -> link.
#
# Supported targets (TARGET=...):
#   arm64-darwin     (default) -> build/irontla                   (Apple Silicon NEON)
#   x86_64-darwin              -> build/irontla-x86_64-darwin     (runtime CPUID dispatch: v1/v2/v3)
#   arm64-linux                -> build/irontla-arm64-linux       (static ELF, AArch64 NEON)
#   x86_64-linux               -> build/irontla-x86_64-linux      (static ELF, runtime CPUID dispatch: v1/v2/v3)
#   riscv64-linux              -> build/irontla-riscv64-linux     (static ELF, RV64GC+Zba+Zbb+V)
#   riscv64-linux-gc           -> build/irontla-riscv64-linux-gc  (static ELF, RV64GC+Zba+Zbb, no RVV)
#   x86_64-windows             -> build/irontla-x86_64-windows.exe (PE32+ Win64, runtime CPUID dispatch: v1/v2/v3, 0 CRT)
#   arm64-windows              -> build/irontla-arm64-windows.exe  (PE32+ ARM64, NEON, 0 CRT)

TARGET     ?= arm64-darwin
X86_CPU    ?= multi
X86_SINGLE_CPU := $(if $(filter multi,$(X86_CPU)),x86-64,$(X86_CPU))
VERSION    := $(strip $(shell cat VERSION))

CLANG      ?= /usr/bin/clang
LLVM_BIN   ?= /opt/homebrew/opt/llvm/bin
LLVM_AS    ?= $(LLVM_BIN)/llvm-as
LLVM_LINK  ?= $(LLVM_BIN)/llvm-link
OPT        ?= $(LLVM_BIN)/opt
LLC        ?= $(LLVM_BIN)/llc
LD_LLD     ?= /opt/homebrew/bin/ld.lld
LLD_LINK   ?= /opt/homebrew/bin/lld-link
LLVM_DLLTOOL ?= $(LLVM_BIN)/llvm-dlltool
LLVM_NM    ?= $(LLVM_BIN)/llvm-nm
LLVM_OBJCOPY ?= $(LLVM_BIN)/llvm-objcopy
LLVM_DIS     ?= $(LLVM_BIN)/llvm-dis

OPT_FLAGS  := --disable-simplify-libcalls --internalize-public-api-list=start,irontla_entry,__chkstk,_fltused -passes='internalize,default<O3>'
LLVM_FLAGS := -O2 -fno-builtin -Wno-override-module

BUILD_DIR  := build
RT_COMMON  := runtime/mem.ll runtime/io.ll runtime/hash.ll
SRC_SRCS   := $(wildcard src/*.ll)

ifeq ($(TARGET),arm64-darwin)
  SYS_SRC    := runtime/sys_arm64_darwin.ll
  LLC_FLAGS  := -O3 -mcpu=native -filetype=obj -relocation-model=pic
  TARGET_BIN := $(BUILD_DIR)/irontla
  TEST_BIN   := $(BUILD_DIR)/test_runtime
  LINK_CMD    = $(CLANG) -nostdlib -lSystem -e _start
  NM_CMD     := nm -u
else ifeq ($(TARGET),x86_64-darwin)
  SYS_SRC    := runtime/sys_x86_64_darwin.ll
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=$(X86_SINGLE_CPU) -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic
  TARGET_BIN := $(BUILD_DIR)/irontla-x86_64-darwin
  TEST_BIN   := $(BUILD_DIR)/test_runtime-x86_64-darwin
  LINK_CMD    = $(CLANG) -arch x86_64 -nostdlib -lSystem -e _start
  NM_CMD     := nm -u
else ifeq ($(TARGET),arm64-linux)
  SYS_SRC    := runtime/sys_arm64_linux.ll
  LLC_FLAGS  := -O3 -march=aarch64 -mcpu=generic -mattr=+neon,+lse -filetype=obj -relocation-model=static
  TARGET_BIN := $(BUILD_DIR)/irontla-arm64-linux
  TEST_BIN   := $(BUILD_DIR)/test_runtime-arm64-linux
  LINK_CMD    = $(LD_LLD) -static -nostdlib -e _start
  NM_CMD     := $(LLVM_NM) -u
else ifeq ($(TARGET),x86_64-linux)
  SYS_SRC    := runtime/sys_x86_64_linux.ll
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=$(X86_SINGLE_CPU) -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=static
  TARGET_BIN := $(BUILD_DIR)/irontla-x86_64-linux
  TEST_BIN   := $(BUILD_DIR)/test_runtime-x86_64-linux
  LINK_CMD    = $(LD_LLD) -static -nostdlib -e _start
  NM_CMD     := $(LLVM_NM) -u
else ifeq ($(TARGET),riscv64-linux)
  SYS_SRC    := runtime/sys_riscv64_linux.ll
  LLC_FLAGS  := -O3 -march=riscv64 -mcpu=generic-rv64 -mattr=+m,+a,+f,+d,+c,+zba,+zbb,+v -filetype=obj -relocation-model=static
  TARGET_BIN := $(BUILD_DIR)/irontla-riscv64-linux
  TEST_BIN   := $(BUILD_DIR)/test_runtime-riscv64-linux
  LINK_CMD    = $(LD_LLD) -static -nostdlib -e _start
  NM_CMD     := $(LLVM_NM) -u
else ifeq ($(TARGET),riscv64-linux-gc)
  SYS_SRC    := runtime/sys_riscv64_linux.ll
  LLC_FLAGS  := -O3 -march=riscv64 -mcpu=generic-rv64 -mattr=+m,+a,+f,+d,+c,+zba,+zbb -filetype=obj -relocation-model=static
  TARGET_BIN := $(BUILD_DIR)/irontla-riscv64-linux-gc
  TEST_BIN   := $(BUILD_DIR)/test_runtime-riscv64-linux-gc
  LINK_CMD    = $(LD_LLD) -static -nostdlib -e _start
  NM_CMD     := $(LLVM_NM) -u
else ifeq ($(TARGET),x86_64-windows)
  SYS_SRC    := runtime/sys_x86_64_windows.ll
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=$(X86_SINGLE_CPU) -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic
  TARGET_BIN := $(BUILD_DIR)/irontla-x86_64-windows.exe
  TEST_BIN   := $(BUILD_DIR)/test_runtime-x86_64-windows.exe
  WIN_MACH   := x64
  WIN_DLLM   := i386:x86-64
  WIN_LIB    := $(BUILD_DIR)/kernel32-x86_64.lib
  NM_CMD     := $(LLVM_NM) -u
else ifeq ($(TARGET),arm64-windows)
  SYS_SRC    := runtime/sys_arm64_windows.ll
  LLC_FLAGS  := -O3 -march=aarch64 -mcpu=generic -mattr=+neon,+lse -filetype=obj -relocation-model=pic
  TARGET_BIN := $(BUILD_DIR)/irontla-arm64-windows.exe
  TEST_BIN   := $(BUILD_DIR)/test_runtime-arm64-windows.exe
  WIN_MACH   := arm64
  WIN_DLLM   := arm64
  WIN_LIB    := $(BUILD_DIR)/kernel32-arm64.lib
  NM_CMD     := $(LLVM_NM) -u
else
  $(error Unknown TARGET '$(TARGET)'. Supported: arm64-darwin, x86_64-darwin, arm64-linux, x86_64-linux, riscv64-linux, riscv64-linux-gc, x86_64-windows, arm64-windows)
endif

RT_SRCS    := $(SYS_SRC) $(RT_COMMON)
GPU_INPROC := gpu/irontla_gpu_runner.ll gpu/gpu_runtime.ll gpu/gpu_vk_loader.ll
ifeq ($(TARGET),arm64-darwin)
  GPU_SRCS := $(GPU_INPROC)
else ifeq ($(TARGET),x86_64-darwin)
  GPU_SRCS := $(GPU_INPROC)
else ifeq ($(TARGET),x86_64-windows)
  GPU_SRCS := $(GPU_INPROC)
else ifeq ($(TARGET),arm64-windows)
  GPU_SRCS := $(GPU_INPROC)
else
  GPU_SRCS := gpu/gpu_stub.ll
endif
ifeq ($(TARGET),x86_64-linux)
  GPU_RUNNER_EMBED := $(BUILD_DIR)/x86_64-linux_gpu_runner_embed.ll
else ifeq ($(TARGET),arm64-linux)
  GPU_RUNNER_EMBED := $(BUILD_DIR)/arm64-linux_gpu_runner_embed.ll
else
  GPU_RUNNER_EMBED := runtime/gpu_runner_stub.ll
endif
ALL_LL     := $(wildcard runtime/*.ll) $(SRC_SRCS) $(wildcard gpu/*.ll)
T_PREFIX   := $(BUILD_DIR)/$(TARGET)

.PHONY: all clean test-runtime verify-ir check-nostd all-targets gpu

all: $(TARGET_BIN)

$(T_PREFIX)_aot_rt.bc: $(SYS_SRC) runtime/mem.ll runtime/io.ll runtime/aot_bfs_runtime.ll
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(SYS_SRC) runtime/mem.ll runtime/io.ll runtime/aot_bfs_runtime.ll -o $@

$(T_PREFIX)_aot_rt.o: $(T_PREFIX)_aot_rt.bc
	$(OPT) --disable-simplify-libcalls -passes='default<O3>' $< -o $(T_PREFIX)_aot_rt.opt.bc
	$(LLC) $(LLC_FLAGS) $(T_PREFIX)_aot_rt.opt.bc -o $@

$(T_PREFIX)_aot_rt_embed.ll: $(T_PREFIX)_aot_rt.o scripts/bin2ll.sh
	sh scripts/bin2ll.sh $< $@

$(BUILD_DIR)/aot_runtime.bc: $(SYS_SRC) runtime/mem.ll runtime/io.ll runtime/aot_bfs_runtime.ll
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(SYS_SRC) runtime/mem.ll runtime/io.ll runtime/aot_bfs_runtime.ll -o $@

$(BUILD_DIR)/aot_runtime.o: $(BUILD_DIR)/aot_runtime.bc
	$(OPT) --disable-simplify-libcalls -passes='default<O3>' $< -o $(BUILD_DIR)/aot_runtime.opt.bc
	$(LLC) $(LLC_FLAGS) $(BUILD_DIR)/aot_runtime.opt.bc -o $@

# Individual .ll -> .o pattern rules (useful for per-module compile checks)
$(BUILD_DIR)/runtime/%.o: runtime/%.ll
	@mkdir -p $(dir $@)
	$(CLANG) $(LLVM_FLAGS) -c $< -o $@

$(BUILD_DIR)/src/%.o: src/%.ll
	@mkdir -p $(dir $@)
	$(CLANG) $(LLVM_FLAGS) -c $< -o $@

$(BUILD_DIR)/x86_64-linux_gpu_runner_embed.ll: $(BUILD_DIR)/irontla-gpu-runner-x86_64-linux scripts/bin2ll.sh
	sh scripts/bin2ll.sh $< $@ g_gpu_runner

$(BUILD_DIR)/arm64-linux_gpu_runner_embed.ll: $(BUILD_DIR)/irontla-gpu-runner-arm64-linux scripts/bin2ll.sh
	sh scripts/bin2ll.sh $< $@ g_gpu_runner

# Whole-program LLVM IR LTO build for $(TARGET_BIN)
$(T_PREFIX).bc: $(RT_SRCS) $(SRC_SRCS) $(GPU_SRCS) $(T_PREFIX)_aot_rt_embed.ll $(GPU_RUNNER_EMBED)
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(RT_SRCS) $(SRC_SRCS) $(GPU_SRCS) $(T_PREFIX)_aot_rt_embed.ll $(GPU_RUNNER_EMBED) -o $@

$(T_PREFIX).opt.bc: $(T_PREFIX).bc
	$(OPT) $(OPT_FLAGS) $< -o $@

$(T_PREFIX).o: $(T_PREFIX).opt.bc
	$(LLC) $(LLC_FLAGS) $< -o $@

ifeq ($(X86_CPU),multi)
  X86_MULTI := $(filter x86_64-darwin x86_64-linux x86_64-windows,$(TARGET))
else
  X86_MULTI :=
endif

ifneq ($(X86_MULTI),)
$(TARGET_BIN): $(T_PREFIX).opt.bc runtime/x86_64_cpuid.ll runtime/x86_64_dispatch_linux.ll runtime/x86_64_dispatch_darwin.ll runtime/x86_64_dispatch_windows.ll
	@mkdir -p $(BUILD_DIR)
	@if [ "$(TARGET)" = "x86_64-linux" ]; then \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64    -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=static $< -o $(T_PREFIX).v1.o && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64-v2 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=static $< -o $(T_PREFIX).v2.o && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64-v3 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=static $< -o $(T_PREFIX).v3.o && \
	  for s in 1 2 3; do \
	    $(LLVM_OBJCOPY) --localize-symbol=_start --redefine-sym=irontla_entry=irontla_entry_v$$s $(T_PREFIX).v$$s.o; \
	  done; \
	  $(LLVM_LINK) runtime/x86_64_cpuid.ll runtime/x86_64_dispatch_linux.ll -o $(T_PREFIX).dispatch.bc && \
	  $(OPT) -passes='default<O3>' $(T_PREFIX).dispatch.bc -o $(T_PREFIX).dispatch.opt.bc && \
	  $(LLC) -O3 -mtriple=x86_64-unknown-linux-gnu -march=x86-64 -mcpu=x86-64 -filetype=obj -relocation-model=static $(T_PREFIX).dispatch.opt.bc -o $(T_PREFIX).dispatch.o && \
	  $(LINK_CMD) $(T_PREFIX).dispatch.o $(T_PREFIX).v1.o $(T_PREFIX).v2.o $(T_PREFIX).v3.o -o $@; \
	elif [ "$(TARGET)" = "x86_64-darwin" ]; then \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64    -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic $< -o $(T_PREFIX).v1.o && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64-v2 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic $< -o $(T_PREFIX).v2.o && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64-v3 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic $< -o $(T_PREFIX).v3.o && \
	  for s in 1 2 3; do \
	    $(LLVM_OBJCOPY) --redefine-sym=_start=_irontla_entry_v$$s $(T_PREFIX).v$$s.o; \
	  done; \
	  $(LLVM_LINK) runtime/x86_64_cpuid.ll runtime/x86_64_dispatch_darwin.ll -o $(T_PREFIX).dispatch.bc && \
	  $(OPT) -passes='default<O3>' $(T_PREFIX).dispatch.bc -o $(T_PREFIX).dispatch.opt.bc && \
	  $(LLC) -O3 -mtriple=x86_64-apple-darwin -march=x86-64 -mcpu=x86-64 -filetype=obj -relocation-model=pic $(T_PREFIX).dispatch.opt.bc -o $(T_PREFIX).dispatch.o && \
	  $(LINK_CMD) $(T_PREFIX).dispatch.o $(T_PREFIX).v1.o $(T_PREFIX).v2.o $(T_PREFIX).v3.o -o $@; \
	else \
	  $(LLVM_DIS) $< -o $(T_PREFIX).opt.ll && \
	  sed 's/define void @start(/define void @irontla_entry_v1(/' $(T_PREFIX).opt.ll > $(T_PREFIX).v1.ll && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic $(T_PREFIX).v1.ll -o $(T_PREFIX).v1.o && \
	  for s in 2 3; do \
	    awk -v s=$$s '\
	      /^@_fltused = global i32 0/ { print "@_fltused = external global i32, align 4"; next } \
	      /^@llvm\.used = appending global / { next } \
	      /^define .*@(sys_thread_|sys_ulock_)/ { sub(/^define /, "define internal "); print; next } \
	      /^define void @__chkstk\(/ { skip=1; print "declare void @__chkstk()"; next } \
	      skip && /^\}/ { skip=0; next } \
	      skip { next } \
	      /^define void @start\(/ { sub(/@start\(/, "@irontla_entry_v" s "("); print; next } \
	      { print } \
	    ' $(T_PREFIX).opt.ll > $(T_PREFIX).v$$s.ll; \
	  done && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64-v2 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic $(T_PREFIX).v2.ll -o $(T_PREFIX).v2.o && \
	  $(LLC) -O3 -march=x86-64 -mcpu=x86-64-v3 -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic $(T_PREFIX).v3.ll -o $(T_PREFIX).v3.o && \
	  $(LLVM_LINK) runtime/x86_64_cpuid.ll runtime/x86_64_dispatch_windows.ll -o $(T_PREFIX).dispatch.bc && \
	  $(OPT) -passes='default<O3>' $(T_PREFIX).dispatch.bc -o $(T_PREFIX).dispatch.opt.bc && \
	  $(LLC) -O3 -mtriple=x86_64-pc-windows-msvc -march=x86-64 -mcpu=x86-64 -filetype=obj -relocation-model=pic $(T_PREFIX).dispatch.opt.bc -o $(T_PREFIX).dispatch.o && \
	  $(LLVM_DLLTOOL) -m $(WIN_DLLM) -d runtime/kernel32.def -l $(WIN_LIB) && \
	  $(LLD_LINK) /nologo /subsystem:console /entry:start /machine:$(WIN_MACH) /nodefaultlib $(T_PREFIX).dispatch.o $(T_PREFIX).v1.o $(T_PREFIX).v2.o $(T_PREFIX).v3.o $(WIN_LIB) /out:$@; \
	fi
else
$(TARGET_BIN): $(T_PREFIX).o
	@mkdir -p $(BUILD_DIR)
	@if [ "$(TARGET)" = "x86_64-windows" ] || [ "$(TARGET)" = "arm64-windows" ]; then \
	  $(LLVM_DLLTOOL) -m $(WIN_DLLM) -d runtime/kernel32.def -l $(WIN_LIB) && \
	  $(LLD_LINK) /nologo /subsystem:console /entry:start /machine:$(WIN_MACH) /nodefaultlib $< $(WIN_LIB) /out:$@; \
	else \
	  $(LINK_CMD) $< -o $@; \
	fi
endif

# Whole-program LTO build for runtime self-test
$(TEST_BIN): $(RT_SRCS) runtime/test_main.ll
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(RT_SRCS) runtime/test_main.ll -o $(T_PREFIX)_test.bc
	$(OPT) $(OPT_FLAGS) $(T_PREFIX)_test.bc -o $(T_PREFIX)_test.opt.bc
	$(LLC) $(LLC_FLAGS) $(T_PREFIX)_test.opt.bc -o $(T_PREFIX)_test.o
	@if [ "$(TARGET)" = "x86_64-windows" ] || [ "$(TARGET)" = "arm64-windows" ]; then \
	  $(LLVM_DLLTOOL) -m $(WIN_DLLM) -d runtime/kernel32.def -l $(WIN_LIB) && \
	  $(LLD_LINK) /nologo /subsystem:console /entry:start /machine:$(WIN_MACH) /nodefaultlib $(T_PREFIX)_test.o $(WIN_LIB) /out:$@; \
	else \
	  $(LINK_CMD) $(T_PREFIX)_test.o -o $@; \
	fi

verify-ir:
	@if [ -x "$(LLVM_AS)" ]; then \
	  for f in $(ALL_LL); do \
	    echo "VERIFY $$f"; \
	    "$(LLVM_AS)" "$$f" -o /dev/null || exit 1; \
	  done; \
	fi

check-nostd: $(TARGET_BIN)
	@if [ "$(TARGET)" = "x86_64-windows" ] || [ "$(TARGET)" = "arm64-windows" ]; then \
	  OBJS="$(T_PREFIX).o"; \
	  if [ -n "$(X86_MULTI)" ]; then OBJS="$(T_PREFIX).dispatch.o $(T_PREFIX).v1.o $(T_PREFIX).v2.o $(T_PREFIX).v3.o"; fi; \
	  BAD=$$($(NM_CMD) $$OBJS | awk '/:$$/ || /^$$/ {next} {print $$NF}' | grep -Ev '^(__imp_)?(irontla_entry_v[123]|irontla_x86_isa_level|__chkstk|_fltused|AddVectoredExceptionHandler|GetStdHandle|WriteFile|ReadFile|CreateFileA|CloseHandle|GetFileSizeEx|SetFilePointerEx|SetEndOfFile|VirtualAlloc|VirtualFree|CreateFileMappingA|MapViewOfFile|ExitProcess|GetSystemInfo|SwitchToThread|GetCommandLineA|CreateThread|WaitForSingleObject|CreateEventA|SetEvent|ResetEvent|GetTickCount64|GlobalMemoryStatusEx|LoadLibraryA|GetProcAddress|FreeLibrary|CreateDirectoryA|DeleteFileA|MoveFileExA|Sleep|QueryPerformanceCounter|QueryPerformanceFrequency|CreateProcessA|GetExitCodeProcess|GetTempPathA)$$' || true); \
	  if [ -n "$$BAD" ]; then \
	    echo "Disallowed CRT/libc symbols in $(T_PREFIX).o:"; \
	    echo "$$BAD"; \
	    exit 1; \
	  fi; \
	  echo "Verified $(TARGET_BIN): 0 CRT/libc symbols (Win32 kernel32-only + lazy vulkan-1.dll)"; \
	elif [ "$(TARGET)" = "arm64-darwin" ] || [ "$(TARGET)" = "x86_64-darwin" ]; then \
	  BAD=$$($(NM_CMD) $(TARGET_BIN) | sed '/^$$/d' | grep -Ev '^_?(dlopen|dlsym|dlclose)$$' || true); \
	  if [ -n "$$BAD" ]; then \
	    echo "Disallowed undefined symbols in $(TARGET_BIN):"; \
	    echo "$$BAD"; \
	    exit 1; \
	  fi; \
	  echo "Verified $(TARGET_BIN): 0 libc symbols (libSystem dlopen/dlsym/dlclose only for lazy Vulkan)"; \
	else \
	  UNDEF=$$($(NM_CMD) $(TARGET_BIN) | wc -l | tr -d ' '); \
	  echo "Undefined symbols in $(TARGET_BIN): $$UNDEF"; \
	  if [ "$$UNDEF" != "0" ]; then \
	    $(NM_CMD) $(TARGET_BIN); \
	    exit 1; \
	  fi; \
	fi

test-runtime: $(TEST_BIN)
	@UNDEF=$$($(NM_CMD) $(TEST_BIN) | wc -l | tr -d ' '); \
	echo "Undefined symbols in $(TEST_BIN): $$UNDEF"; \
	if [ "$$UNDEF" != "0" ]; then \
	  $(NM_CMD) $(TEST_BIN); \
	  exit 1; \
	fi
	./$(TEST_BIN) hello world

all-targets: verify-ir
	$(MAKE) TARGET=arm64-darwin     check-nostd
	$(MAKE) TARGET=x86_64-darwin    check-nostd
	$(MAKE) TARGET=arm64-linux      check-nostd
	$(MAKE) TARGET=x86_64-linux     check-nostd
	$(MAKE) TARGET=riscv64-linux    check-nostd
	$(MAKE) TARGET=riscv64-linux-gc check-nostd
	$(MAKE) TARGET=x86_64-windows   check-nostd
	$(MAKE) TARGET=arm64-windows    check-nostd

# Standalone Vulkan/MLIR GPU runner (dynamic vkGetInstanceProcAddr, zero -lvulkan at link time).
# Note: macOS & Windows `irontla` binaries already embed GPU support directly; this target builds
# the companion dynamic binary for Linux (where `irontla` stays -static -nostdlib) and native use.
GPU_RUNNER := $(BUILD_DIR)/irontla-gpu-runner
UNAME_S    := $(shell uname -s)

$(GPU_RUNNER): $(SYS_SRC) $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll
	@mkdir -p $(BUILD_DIR)
	@if [ "$(UNAME_S)" = "Darwin" ]; then \
	  $(LLVM_LINK) $(SYS_SRC) $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll -o $(BUILD_DIR)/gpu_runner.bc && \
	  $(OPT) $(OPT_FLAGS) $(BUILD_DIR)/gpu_runner.bc -o $(BUILD_DIR)/gpu_runner.opt.bc && \
	  $(LLC) -O3 -mcpu=native -filetype=obj -relocation-model=pic $(BUILD_DIR)/gpu_runner.opt.bc -o $(BUILD_DIR)/gpu_runner.o && \
	  $(CLANG) -nostdlib -lSystem -e _start $(BUILD_DIR)/gpu_runner.o -o $@; \
	else \
	  $(LLVM_LINK) --override=gpu/gpu_runner_linux_dl.ll $(SYS_SRC) $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll -o $(BUILD_DIR)/gpu_runner.bc && \
	  $(OPT) $(OPT_FLAGS) $(BUILD_DIR)/gpu_runner.bc -o $(BUILD_DIR)/gpu_runner.opt.bc && \
	  $(LLC) -O3 -mcpu=native -filetype=obj -relocation-model=pic $(BUILD_DIR)/gpu_runner.opt.bc -o $(BUILD_DIR)/gpu_runner.o && \
	  $(LD_LLD) -e _start $(BUILD_DIR)/gpu_runner.o -ldl -lc -o $@; \
	fi

# Cross-compile standalone Linux dynamic Vulkan GPU runners (no Linux sysroot or Vulkan SDK required).
# Generates a tiny synthetic libdl.so.2/libc.so.6 stub so DT_NEEDED entries are emitted for ld-linux.so.
$(BUILD_DIR)/irontla-gpu-runner-x86_64-linux: runtime/sys_x86_64_linux.ll $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll gpu/gpu_runner_linux_dl.ll
	@mkdir -p $(BUILD_DIR)/stubs
	printf 'define ptr @dlopen(ptr %%a, i32 %%b) { ret ptr null }\ndefine ptr @dlsym(ptr %%a, ptr %%b) { ret ptr null }\ndefine i32 @dlclose(ptr %%a) { ret i32 0 }\n' > $(BUILD_DIR)/stubs/dl_stub.ll
	$(LLC) -O0 -mtriple=x86_64-unknown-linux-gnu -filetype=obj -relocation-model=pic $(BUILD_DIR)/stubs/dl_stub.ll -o $(BUILD_DIR)/stubs/dl_x86_64.o
	$(LD_LLD) -shared -soname libc.so.6 $(BUILD_DIR)/stubs/dl_x86_64.o -o $(BUILD_DIR)/stubs/libc_x86_64.so
	$(LD_LLD) -shared -soname libdl.so.2 $(BUILD_DIR)/stubs/dl_x86_64.o -o $(BUILD_DIR)/stubs/libdl_x86_64.so
	$(LLVM_LINK) --override=gpu/gpu_runner_linux_dl.ll runtime/sys_x86_64_linux.ll $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll -o $(BUILD_DIR)/gpu_runner_x86_64_linux.bc
	$(OPT) $(OPT_FLAGS) $(BUILD_DIR)/gpu_runner_x86_64_linux.bc -o $(BUILD_DIR)/gpu_runner_x86_64_linux.opt.bc
	$(LLC) -O3 -march=x86-64 -mcpu=$(X86_SINGLE_CPU) -filetype=obj -relocation-model=pic $(BUILD_DIR)/gpu_runner_x86_64_linux.opt.bc -o $(BUILD_DIR)/gpu_runner_x86_64_linux.o
	$(LD_LLD) -e _start --dynamic-linker=/lib64/ld-linux-x86-64.so.2 --no-as-needed $(BUILD_DIR)/gpu_runner_x86_64_linux.o $(BUILD_DIR)/stubs/libdl_x86_64.so $(BUILD_DIR)/stubs/libc_x86_64.so -o $@

$(BUILD_DIR)/irontla-gpu-runner-arm64-linux: runtime/sys_arm64_linux.ll $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll gpu/gpu_runner_linux_dl.ll
	@mkdir -p $(BUILD_DIR)/stubs
	printf 'define ptr @dlopen(ptr %%a, i32 %%b) { ret ptr null }\ndefine ptr @dlsym(ptr %%a, ptr %%b) { ret ptr null }\ndefine i32 @dlclose(ptr %%a) { ret i32 0 }\n' > $(BUILD_DIR)/stubs/dl_stub.ll
	$(LLC) -O0 -mtriple=aarch64-unknown-linux-gnu -filetype=obj -relocation-model=pic $(BUILD_DIR)/stubs/dl_stub.ll -o $(BUILD_DIR)/stubs/dl_arm64.o
	$(LD_LLD) -shared -soname libc.so.6 $(BUILD_DIR)/stubs/dl_arm64.o -o $(BUILD_DIR)/stubs/libc_arm64.so
	$(LD_LLD) -shared -soname libdl.so.2 $(BUILD_DIR)/stubs/dl_arm64.o -o $(BUILD_DIR)/stubs/libdl_arm64.so
	$(LLVM_LINK) --override=gpu/gpu_runner_linux_dl.ll runtime/sys_arm64_linux.ll $(RT_COMMON) $(GPU_INPROC) gpu/gpu_runner_entry.ll -o $(BUILD_DIR)/gpu_runner_arm64_linux.bc
	$(OPT) $(OPT_FLAGS) $(BUILD_DIR)/gpu_runner_arm64_linux.bc -o $(BUILD_DIR)/gpu_runner_arm64_linux.opt.bc
	$(LLC) -O3 -march=aarch64 -mcpu=generic -filetype=obj -relocation-model=pic $(BUILD_DIR)/gpu_runner_arm64_linux.opt.bc -o $(BUILD_DIR)/gpu_runner_arm64_linux.o
	$(LD_LLD) -e _start --dynamic-linker=/lib/ld-linux-aarch64.so.1 --no-as-needed $(BUILD_DIR)/gpu_runner_arm64_linux.o $(BUILD_DIR)/stubs/libdl_arm64.so $(BUILD_DIR)/stubs/libc_arm64.so -o $@

.PHONY: gpu-linux
gpu-linux: $(BUILD_DIR)/irontla-gpu-runner-x86_64-linux $(BUILD_DIR)/irontla-gpu-runner-arm64-linux

gpu: $(GPU_RUNNER)

test-gpu-corpus: $(BIN)
	bash tests/test_gpu_corpus.sh

check-version:
	@grep -q "IronTLA $(VERSION) " src/main.ll || { echo "ERROR: src/main.ll @.str_version does not match VERSION ($(VERSION))"; exit 1; }
	@grep -q "version-v$(VERSION)" README.md || { echo "ERROR: README.md badge does not match VERSION ($(VERSION))"; exit 1; }
	@echo "Version check OK: v$(VERSION)"

clean:
	rm -rf $(BUILD_DIR)
