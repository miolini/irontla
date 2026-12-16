# IronTLA Makefile - 100% no_std LLVM IR (.ll) multi-architecture build system
# Zero C/Rust sources, zero libc calls.
# Uses whole-program LLVM IR LTO: llvm-link -> opt internalize+O3 -> llc -O3 -> link.
#
# Supported targets (TARGET=...):
#   arm64-darwin     (default) -> build/irontla                   (Apple Silicon NEON)
#   x86_64-darwin              -> build/irontla-x86_64-darwin     (x86-64-v3 AVX2/BMI2/POPCNT)
#   arm64-linux                -> build/irontla-arm64-linux       (static ELF, AArch64 NEON)
#   x86_64-linux               -> build/irontla-x86_64-linux      (static ELF, x86-64-v3 AVX2/BMI2/POPCNT)
#   riscv64-linux              -> build/irontla-riscv64-linux     (static ELF, RV64GC+Zba+Zbb+V)
#   riscv64-linux-gc           -> build/irontla-riscv64-linux-gc  (static ELF, RV64GC+Zba+Zbb, no RVV)
#   x86_64-windows             -> build/irontla-x86_64-windows.exe (PE32+ Win64, x86-64-v3, 0 CRT)
#   arm64-windows              -> build/irontla-arm64-windows.exe  (PE32+ ARM64, NEON, 0 CRT)

TARGET     ?= arm64-darwin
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

OPT_FLAGS  := --disable-simplify-libcalls --internalize-public-api-list=start,irontla_entry,__chkstk -passes='internalize,default<O3>'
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
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=x86-64-v3 -mattr=+avx2,+bmi,+bmi2,+popcnt,+lzcnt,+sse4.2,+movbe -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic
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
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=x86-64-v3 -mattr=+avx2,+bmi,+bmi2,+popcnt,+lzcnt,+sse4.2,+movbe -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=static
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
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=x86-64-v3 -mattr=+avx2,+bmi,+bmi2,+popcnt,+lzcnt,+sse4.2,+movbe -x86-align-branch-boundary=32 -x86-align-branch=fused+jcc+jmp -filetype=obj -relocation-model=pic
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
ALL_LL     := $(wildcard runtime/*.ll) $(SRC_SRCS) $(wildcard gpu/*.ll)
T_PREFIX   := $(BUILD_DIR)/$(TARGET)

.PHONY: all clean test-runtime verify-ir check-nostd all-targets gpu

all: $(TARGET_BIN) $(BUILD_DIR)/aot_runtime.bc $(BUILD_DIR)/aot_runtime.o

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

# Whole-program LLVM IR LTO build for $(TARGET_BIN)
$(T_PREFIX).bc: $(RT_SRCS) $(SRC_SRCS)
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(RT_SRCS) $(SRC_SRCS) -o $@

$(T_PREFIX).opt.bc: $(T_PREFIX).bc
	$(OPT) $(OPT_FLAGS) $< -o $@

$(T_PREFIX).o: $(T_PREFIX).opt.bc
	$(LLC) $(LLC_FLAGS) $< -o $@

$(TARGET_BIN): $(T_PREFIX).o
	@mkdir -p $(BUILD_DIR)
	@if [ "$(TARGET)" = "x86_64-windows" ] || [ "$(TARGET)" = "arm64-windows" ]; then \
	  $(LLVM_DLLTOOL) -m $(WIN_DLLM) -d runtime/kernel32.def -l $(WIN_LIB) && \
	  $(LLD_LINK) /nologo /subsystem:console /entry:start /machine:$(WIN_MACH) /nodefaultlib $< $(WIN_LIB) /out:$@; \
	else \
	  $(LINK_CMD) $< -o $@; \
	fi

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
	  BAD=$$($(NM_CMD) $(T_PREFIX).o | awk '{print $$NF}' | grep -Ev '^(__imp_)?(GetStdHandle|WriteFile|ReadFile|CreateFileA|CloseHandle|GetFileSizeEx|SetFilePointerEx|SetEndOfFile|VirtualAlloc|VirtualFree|CreateFileMappingA|MapViewOfFile|ExitProcess|GetSystemInfo|SwitchToThread|GetCommandLineA|CreateThread|WaitForSingleObject|CreateEventA|SetEvent|ResetEvent|GetTickCount64|GlobalMemoryStatusEx)$$' || true); \
	  if [ -n "$$BAD" ]; then \
	    echo "Disallowed CRT/libc symbols in $(T_PREFIX).o:"; \
	    echo "$$BAD"; \
	    exit 1; \
	  fi; \
	  echo "Verified $(TARGET_BIN): 0 CRT/libc symbols (Win32 kernel32-only)"; \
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

# Optional Vulkan/MLIR GPU runner in pure LLVM IR (keeps build/irontla 100% no_std with 0 libc symbols)
GPU_RUNNER := $(BUILD_DIR)/irontla-gpu-runner
UNAME_S    := $(shell uname -s)
ifeq ($(UNAME_S),Darwin)
  VULKAN_LDFLAGS ?= -L/opt/homebrew/lib -Wl,-rpath,/opt/homebrew/lib -lvulkan
else
  VULKAN_LDFLAGS ?= $(shell pkg-config --libs vulkan 2>/dev/null || echo -lvulkan)
endif

$(GPU_RUNNER): gpu/irontla_gpu_runner.ll
	@mkdir -p $(BUILD_DIR)
	$(OPT) -O3 $< -o $(BUILD_DIR)/gpu_runner.opt.bc
	$(LLC) -O3 -mcpu=native -filetype=obj -relocation-model=pic $(BUILD_DIR)/gpu_runner.opt.bc -o $(BUILD_DIR)/gpu_runner.o
	$(CLANG) $(BUILD_DIR)/gpu_runner.o -o $@ $(VULKAN_LDFLAGS)

gpu: $(GPU_RUNNER)

test-gpu-corpus: $(BIN)
	bash tests/test_gpu_corpus.sh

check-version:
	@grep -q "IronTLA $(VERSION) " src/main.ll || { echo "ERROR: src/main.ll @.str_version does not match VERSION ($(VERSION))"; exit 1; }
	@grep -q "version-v$(VERSION)" README.md || { echo "ERROR: README.md badge does not match VERSION ($(VERSION))"; exit 1; }
	@echo "Version check OK: v$(VERSION)"

clean:
	rm -rf $(BUILD_DIR)
