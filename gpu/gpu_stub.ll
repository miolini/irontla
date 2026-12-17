; Stub GPU runner linked into static Linux `irontla` binaries so they remain
; 100% `-static -nostdlib` with zero undefined symbols. On Linux, `irontla`
; delegates to the companion dynamically-linked `irontla-gpu-runner` binary.

define i32 @gpu_vk_available() {
entry:
  ret i32 0
}

define i32 @gpu_runner_main(i32 %argc, ptr %argv) {
entry:
  ret i32 127
}
