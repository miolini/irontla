# IronTLA Makefile - 100% no_std LLVM IR (.ll) build system (zero libc / zero C sources)

CLANG      ?= /usr/bin/clang
LLVM_AS    ?= /opt/homebrew/opt/llvm/bin/llvm-as
LLVM_FLAGS := -O2 -fno-builtin -Wno-override-module
LDFLAGS    := -nostdlib -lSystem -e _start

BUILD_DIR  := build
RT_SRCS    := runtime/sys.ll runtime/mem.ll runtime/io.ll runtime/hash.ll
RT_OBJS    := $(patsubst runtime/%.ll,$(BUILD_DIR)/runtime/%.o,$(RT_SRCS))

SRC_SRCS   := $(wildcard src/*.ll)
SRC_OBJS   := $(patsubst src/%.ll,$(BUILD_DIR)/src/%.o,$(SRC_SRCS))

TEST_OBJ   := $(BUILD_DIR)/runtime/test_main.o
TEST_BIN   := $(BUILD_DIR)/test_runtime
TARGET_BIN := $(BUILD_DIR)/irontla

.PHONY: all clean test-runtime verify-ir check-nostd

all: $(TARGET_BIN)

$(BUILD_DIR)/runtime/%.o: runtime/%.ll
	@mkdir -p $(dir $@)
	$(CLANG) $(LLVM_FLAGS) -c $< -o $@

$(BUILD_DIR)/src/%.o: src/%.ll
	@mkdir -p $(dir $@)
	$(CLANG) $(LLVM_FLAGS) -c $< -o $@

$(TARGET_BIN): $(RT_OBJS) $(SRC_OBJS)
	@mkdir -p $(dir $@)
	$(CLANG) $(LDFLAGS) $(RT_OBJS) $(SRC_OBJS) -o $@

$(TEST_BIN): $(RT_OBJS) $(TEST_OBJ)
	@mkdir -p $(dir $@)
	$(CLANG) $(LDFLAGS) $(RT_OBJS) $(TEST_OBJ) -o $@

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

test-runtime: verify-ir $(TEST_BIN)
	@UNDEF=$$(nm -u $(TEST_BIN) | wc -l | tr -d ' '); \
	echo "Undefined symbols in $(TEST_BIN): $$UNDEF"; \
	if [ "$$UNDEF" != "0" ]; then \
	  nm -u $(TEST_BIN); \
	  exit 1; \
	fi
	./$(TEST_BIN) hello world

clean:
	rm -rf $(BUILD_DIR)
