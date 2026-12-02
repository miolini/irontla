# IronTLA Makefile - 100% no_std LLVM IR (.ll) multi-architecture build system
# Zero C/Rust sources, zero libc calls.
# Uses whole-program LLVM IR LTO: llvm-link -> opt internalize+O3 -> llc -O3 -> link.
#
# Supported targets (TARGET=...):
#   arm64-darwin     (default) -> build/irontla               (Apple Silicon NEON)
#   x86_64-darwin              -> build/irontla-x86_64-darwin (x86_64 AVX2/BMI2/POPCNT)
#   x86_64-linux               -> build/irontla-x86_64-linux  (static ELF, x86-64-v3 AVX2/BMI2/POPCNT)
#   riscv64-linux              -> build/irontla-riscv64-linux (static ELF, RV64GC+Zba+Zbb+V)
#   riscv64-linux-gc           -> build/irontla-riscv64-linux-gc (static ELF, RV64GC+Zba+Zbb, no RVV)

TARGET     ?= arm64-darwin

CLANG      ?= /usr/bin/clang
LLVM_BIN   ?= /opt/homebrew/opt/llvm/bin
LLVM_AS    ?= $(LLVM_BIN)/llvm-as
LLVM_LINK  ?= $(LLVM_BIN)/llvm-link
OPT        ?= $(LLVM_BIN)/opt
LLC        ?= $(LLVM_BIN)/llc
LD_LLD     ?= /opt/homebrew/bin/ld.lld
LLVM_NM    ?= $(LLVM_BIN)/llvm-nm

OPT_FLAGS  := --disable-simplify-libcalls --internalize-public-api-list=start,irontla_entry -passes='internalize,default<O3>'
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
  LLC_FLAGS  := -O3 -march=x86-64 -mattr=+avx2,+sse4.2,+popcnt,+bmi2 -filetype=obj -relocation-model=pic
  TARGET_BIN := $(BUILD_DIR)/irontla-x86_64-darwin
  TEST_BIN   := $(BUILD_DIR)/test_runtime-x86_64-darwin
  LINK_CMD    = $(CLANG) -arch x86_64 -nostdlib -lSystem -e _start
  NM_CMD     := nm -u
else ifeq ($(TARGET),x86_64-linux)
  SYS_SRC    := runtime/sys_x86_64_linux.ll
  LLC_FLAGS  := -O3 -march=x86-64 -mcpu=x86-64-v3 -mattr=+avx2,+bmi2,+popcnt -filetype=obj -relocation-model=static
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
else
  $(error Unknown TARGET '$(TARGET)'. Supported: arm64-darwin, x86_64-darwin, x86_64-linux, riscv64-linux, riscv64-linux-gc)
endif

RT_SRCS    := $(SYS_SRC) $(RT_COMMON)
ALL_LL     := $(wildcard runtime/*.ll) $(SRC_SRCS)
T_PREFIX   := $(BUILD_DIR)/$(TARGET)

.PHONY: all clean test-runtime verify-ir check-nostd all-targets

all: $(TARGET_BIN)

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
	$(LINK_CMD) $< -o $@

# Whole-program LTO build for runtime self-test
$(TEST_BIN): $(RT_SRCS) runtime/test_main.ll
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(RT_SRCS) runtime/test_main.ll -o $(T_PREFIX)_test.bc
	$(OPT) $(OPT_FLAGS) $(T_PREFIX)_test.bc -o $(T_PREFIX)_test.opt.bc
	$(LLC) $(LLC_FLAGS) $(T_PREFIX)_test.opt.bc -o $(T_PREFIX)_test.o
	$(LINK_CMD) $(T_PREFIX)_test.o -o $@

verify-ir:
	@if [ -x "$(LLVM_AS)" ]; then \
	  for f in $(ALL_LL); do \
	    echo "VERIFY $$f"; \
	    "$(LLVM_AS)" "$$f" -o /dev/null || exit 1; \
	  done; \
	fi

check-nostd: $(TARGET_BIN)
	@UNDEF=$$($(NM_CMD) $(TARGET_BIN) | wc -l | tr -d ' '); \
	echo "Undefined symbols in $(TARGET_BIN): $$UNDEF"; \
	if [ "$$UNDEF" != "0" ]; then \
	  $(NM_CMD) $(TARGET_BIN); \
	  exit 1; \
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
	$(MAKE) TARGET=x86_64-linux     check-nostd
	$(MAKE) TARGET=riscv64-linux    check-nostd
	$(MAKE) TARGET=riscv64-linux-gc check-nostd

clean:
	rm -rf $(BUILD_DIR)
