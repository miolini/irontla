# IronTLA Makefile - 100% no_std LLVM IR (.ll) build system (zero libc / zero C sources)
# Uses whole-program LLVM IR LTO (llvm-link -> opt internalize+O3 -> llc -O3 -mcpu=native).

CLANG      ?= /usr/bin/clang
LLVM_BIN   ?= /opt/homebrew/opt/llvm/bin
LLVM_AS    ?= $(LLVM_BIN)/llvm-as
LLVM_LINK  ?= $(LLVM_BIN)/llvm-link
OPT        ?= $(LLVM_BIN)/opt
LLC        ?= $(LLVM_BIN)/llc

LLVM_FLAGS := -O2 -fno-builtin -Wno-override-module
OPT_FLAGS  := --disable-simplify-libcalls --internalize-public-api-list=start -passes='internalize,default<O3>'
LLC_FLAGS  := -O3 -mcpu=native -filetype=obj -relocation-model=pic
LDFLAGS    := -nostdlib -lSystem -e _start

BUILD_DIR  := build
RT_SRCS    := runtime/sys.ll runtime/mem.ll runtime/io.ll runtime/hash.ll
RT_OBJS    := $(patsubst runtime/%.ll,$(BUILD_DIR)/runtime/%.o,$(RT_SRCS))

SRC_SRCS   := $(wildcard src/*.ll)
SRC_OBJS   := $(patsubst src/%.ll,$(BUILD_DIR)/src/%.o,$(SRC_SRCS))

TEST_BIN   := $(BUILD_DIR)/test_runtime
TARGET_BIN := $(BUILD_DIR)/irontla

.PHONY: all clean test-runtime verify-ir check-nostd

all: $(TARGET_BIN)

# Individual .ll -> .o pattern rules (useful for per-module compile checks)
$(BUILD_DIR)/runtime/%.o: runtime/%.ll
	@mkdir -p $(dir $@)
	$(CLANG) $(LLVM_FLAGS) -c $< -o $@

$(BUILD_DIR)/src/%.o: src/%.ll
	@mkdir -p $(dir $@)
	$(CLANG) $(LLVM_FLAGS) -c $< -o $@

# Whole-program LLVM IR LTO build for build/irontla
$(BUILD_DIR)/irontla.bc: $(RT_SRCS) $(SRC_SRCS)
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(RT_SRCS) $(SRC_SRCS) -o $@

$(BUILD_DIR)/irontla.opt.bc: $(BUILD_DIR)/irontla.bc
	$(OPT) $(OPT_FLAGS) $< -o $@

$(BUILD_DIR)/irontla.o: $(BUILD_DIR)/irontla.opt.bc
	$(LLC) $(LLC_FLAGS) $< -o $@

$(TARGET_BIN): $(BUILD_DIR)/irontla.o
	@mkdir -p $(BUILD_DIR)
	$(CLANG) $(LDFLAGS) $< -o $@

# Whole-program LTO build for runtime self-test
$(TEST_BIN): $(RT_SRCS) runtime/test_main.ll
	@mkdir -p $(BUILD_DIR)
	$(LLVM_LINK) $(RT_SRCS) runtime/test_main.ll -o $(BUILD_DIR)/test_runtime.bc
	$(OPT) $(OPT_FLAGS) $(BUILD_DIR)/test_runtime.bc -o $(BUILD_DIR)/test_runtime.opt.bc
	$(LLC) $(LLC_FLAGS) $(BUILD_DIR)/test_runtime.opt.bc -o $(BUILD_DIR)/test_runtime.o
	$(CLANG) $(LDFLAGS) $(BUILD_DIR)/test_runtime.o -o $@

verify-ir:
	@if [ -x "$(LLVM_AS)" ]; then \
	  for f in $(RT_SRCS) runtime/test_main.ll $(SRC_SRCS); do \
	    echo "VERIFY $$f"; \
	    "$(LLVM_AS)" "$$f" -o /dev/null || exit 1; \
	  done; \
	fi

check-nostd: $(TARGET_BIN)
	@UNDEF=$$(nm -u $(TARGET_BIN) | wc -l | tr -d ' '); \
	echo "Undefined symbols in $(TARGET_BIN): $$UNDEF"; \
	if [ "$$UNDEF" != "0" ]; then \
	  nm -u $(TARGET_BIN); \
	  exit 1; \
	fi

test-runtime: $(TEST_BIN)
	@UNDEF=$$(nm -u $(TEST_BIN) | wc -l | tr -d ' '); \
	echo "Undefined symbols in $(TEST_BIN): $$UNDEF"; \
	if [ "$$UNDEF" != "0" ]; then \
	  nm -u $(TEST_BIN); \
	  exit 1; \
	fi
	./$(TEST_BIN) hello world

clean:
	rm -rf $(BUILD_DIR)
