; Runtime x86-64 ISA level probe via CPUID + XGETBV.
; Compiled with -march=x86-64 -mcpu=x86-64 so it runs on every x86-64 CPU.
; Returns:
;   1 = baseline x86-64 (SSE2)
;   2 = x86-64-v2 (SSE3, SSSE3, CMPXCHG16B, LAHF/SAHF, SSE4.1, SSE4.2, POPCNT)
;   3 = x86-64-v3 (v2 + AVX, AVX2, FMA, F16C, MOVBE, LZCNT, BMI1, BMI2, OSXSAVE)

define internal { i32, i32, i32, i32 } @x86_cpuid(i32 %leaf, i32 %subleaf) alwaysinline {
entry:
  %res = call { i32, i32, i32, i32 } asm sideeffect
    "cpuid",
    "={eax},={ebx},={ecx},={edx},{eax},{ecx},~{dirflag},~{fpsr},~{flags}"
    (i32 %leaf, i32 %subleaf)
  ret { i32, i32, i32, i32 } %res
}

define internal i32 @x86_xgetbv0() alwaysinline {
entry:
  %res = call { i32, i32 } asm sideeffect
    "xgetbv",
    "={eax},={edx},{ecx},~{dirflag},~{fpsr},~{flags}"
    (i32 0)
  %eax = extractvalue { i32, i32 } %res, 0
  ret i32 %eax
}

define i32 @irontla_x86_isa_level() {
entry:
  %r0 = call { i32, i32, i32, i32 } @x86_cpuid(i32 0, i32 0)
  %max_leaf = extractvalue { i32, i32, i32, i32 } %r0, 0
  %has_l1 = icmp uge i32 %max_leaf, 1
  br i1 %has_l1, label %chk_ext, label %ret_v1

chk_ext:
  ; 0x80000000 = -2147483648, 0x80000001 = -2147483647
  %re0 = call { i32, i32, i32, i32 } @x86_cpuid(i32 -2147483648, i32 0)
  %max_ext = extractvalue { i32, i32, i32, i32 } %re0, 0
  %has_ext1 = icmp uge i32 %max_ext, -2147483647
  br i1 %has_ext1, label %chk_v2, label %ret_v1

chk_v2:
  %r1 = call { i32, i32, i32, i32 } @x86_cpuid(i32 1, i32 0)
  %ecx1 = extractvalue { i32, i32, i32, i32 } %r1, 2
  %re1 = call { i32, i32, i32, i32 } @x86_cpuid(i32 -2147483647, i32 0)
  %ext_ecx = extractvalue { i32, i32, i32, i32 } %re1, 2

  ; ecx1 bits: SSE3(0) | SSSE3(9) | CMPXCHG16B(13) | SSE4.1(19) | SSE4.2(20) | POPCNT(23) = 0x00982201 = 9970177
  %v2_m1 = and i32 %ecx1, 9970177
  %v2_ok1 = icmp eq i32 %v2_m1, 9970177
  ; ext_ecx bit 0: LAHF/SAHF
  %v2_m2 = and i32 %ext_ecx, 1
  %v2_ok2 = icmp eq i32 %v2_m2, 1
  %v2_ok = and i1 %v2_ok1, %v2_ok2
  br i1 %v2_ok, label %chk_v3_pre, label %ret_v1

chk_v3_pre:
  ; ecx1 bits: FMA(12) | MOVBE(22) | OSXSAVE(27) | AVX(28) | F16C(29) = 0x38401000 = 943722496
  %v3_m1 = and i32 %ecx1, 943722496
  %v3_ok1 = icmp eq i32 %v3_m1, 943722496
  ; ext_ecx bit 5: LZCNT/ABM = 32
  %v3_m2 = and i32 %ext_ecx, 32
  %v3_ok2 = icmp eq i32 %v3_m2, 32
  %has_l7 = icmp uge i32 %max_leaf, 7
  %v3_pre1 = and i1 %v3_ok1, %v3_ok2
  %v3_pre = and i1 %v3_pre1, %has_l7
  br i1 %v3_pre, label %chk_xcr0, label %ret_v2

chk_xcr0:
  %xcr0 = call i32 @x86_xgetbv0()
  ; XCR0 bits 1 (XMM) and 2 (YMM) = 6
  %xcr0_ok = and i32 %xcr0, 6
  %has_ymm = icmp eq i32 %xcr0_ok, 6
  br i1 %has_ymm, label %chk_leaf7, label %ret_v2

chk_leaf7:
  %r7 = call { i32, i32, i32, i32 } @x86_cpuid(i32 7, i32 0)
  %ebx7 = extractvalue { i32, i32, i32, i32 } %r7, 1
  ; ebx7 bits: BMI1(3) | AVX2(5) | BMI2(8) = 0x00000128 = 296
  %v3_m7 = and i32 %ebx7, 296
  %v3_ok7 = icmp eq i32 %v3_m7, 296
  br i1 %v3_ok7, label %ret_v3, label %ret_v2

ret_v1:
  ret i32 1

ret_v2:
  ret i32 2

ret_v3:
  ret i32 3
}
