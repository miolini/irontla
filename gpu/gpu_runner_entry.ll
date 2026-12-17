; Standalone entry point for `irontla-gpu-runner` (links with `runtime/sys_*.ll`).

declare i32 @gpu_runner_main(i32 %argc, ptr %argv)

define i32 @irontla_main(i32 %argc, ptr %argv) {
entry:
  %rc = call i32 @gpu_runner_main(i32 %argc, ptr %argv)
  ret i32 %rc
}
