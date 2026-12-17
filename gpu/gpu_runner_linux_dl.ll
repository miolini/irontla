; Dynamic `dlopen`/`dlsym`/`dlclose` override for the standalone Linux
; `irontla-gpu-runner` binary (overrides weak stubs in `runtime/sys_*_linux.ll`).
; Loads `libvulkan.so.1` lazily at runtime — no `-lvulkan` required at link time.

declare ptr @dlopen(ptr, i32)
declare ptr @dlsym(ptr, ptr)
declare i32 @dlclose(ptr)

define ptr @sys_dlopen(ptr %path) {
entry:
  ; Linux RTLD_LAZY = 1
  %h = call ptr @dlopen(ptr %path, i32 1)
  ret ptr %h
}

define ptr @sys_dlsym(ptr %handle, ptr %sym) {
entry:
  %p = call ptr @dlsym(ptr %handle, ptr %sym)
  ret ptr %p
}

define i32 @sys_dlclose(ptr %handle) {
entry:
  %r = call i32 @dlclose(ptr %handle)
  ret i32 %r
}
