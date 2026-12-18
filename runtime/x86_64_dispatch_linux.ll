; Linux x86-64 multi-tier entry dispatcher (v1 SSE2 / v2 SSE4.2 / v3 AVX2).
module asm ".text"
module asm ".globl _start"
module asm ".type _start, @function"
module asm "_start:"
module asm "  movq (%rsp), %rdi"
module asm "  leaq 8(%rsp), %rsi"
module asm "  andq $-16, %rsp"
module asm "  call irontla_entry"
module asm ".size _start, .-_start"

declare i32 @irontla_x86_isa_level()
declare void @irontla_entry_v1(i32, ptr) noreturn
declare void @irontla_entry_v2(i32, ptr) noreturn
declare void @irontla_entry_v3(i32, ptr) noreturn

define void @irontla_entry(i32 %argc, ptr %argv) noreturn {
entry:
  %lvl = call i32 @irontla_x86_isa_level()
  %is3 = icmp eq i32 %lvl, 3
  br i1 %is3, label %go_v3, label %chk2
go_v3:
  tail call void @irontla_entry_v3(i32 %argc, ptr %argv)
  unreachable
chk2:
  %is2 = icmp eq i32 %lvl, 2
  br i1 %is2, label %go_v2, label %go_v1
go_v2:
  tail call void @irontla_entry_v2(i32 %argc, ptr %argv)
  unreachable
go_v1:
  tail call void @irontla_entry_v1(i32 %argc, ptr %argv)
  unreachable
}
