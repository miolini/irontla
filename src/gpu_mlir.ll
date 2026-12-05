; =============================================================================
; IronTLA Portable GPU MLIR Code Generator (src/gpu_mlir.ll) - Pure no_std IR
; =============================================================================
; Exports:
;   i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %out_path)
;
; Analyzes a parsed TLA+ %Module + %Config for flat integer state spaces and
; emits portable MLIR 23.1.4 `gpu` dialect (gpu.module @irontla_gpu) using
; strictly i32 storage-buffer atomics (compatible with SPIR-V/Vulkan/MoltenVK,
; NVIDIA NVPTX/CUDA, and AMD ROCDL/ROCm).
;
; Returns 0 on success, -1 if the spec uses features requiring the CPU engine
; (so `irontla --gpu` falls back cleanly to the no_std CPU model checker).
; =============================================================================

; Target-independent 64-bit LLVM IR (datalayout & triple come from runtime/sys_<target>.ll)

; === BEGIN IRON_TLA_ABI_TYPES ===
%Arena     = type { ptr, i64, i64 }                                                     ; 24B
%Buf       = type { ptr, i64, i64 }                                                     ; 24B
%FpSet     = type { ptr, i64, i64, i1 }                                                 ; 32B
%Str       = type { ptr, i64 }                                                          ; 16B
%Token     = type { i32, i32, i64, ptr, i32, i32, i32, i32 }                            ; 40B
%AstNode   = type { i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, i64 }                  ; 64B
%KVEntry   = type { ptr, ptr }                                                          ; 16B
%Val       = type { i32, i32, i64, i64, i64, ptr }                                      ; 40B
%State     = type { ptr, i32, i32, i64, i64 }                                           ; 32B
%StateList = type { ptr, i64, i64 }                                                     ; 24B
%Env       = type { ptr, ptr, ptr, ptr, ptr, i32, i32 }                                 ; 48B
%Module    = type { i32, i32, ptr, i32, i32, ptr, ptr, ptr, ptr, i64, ptr, i64, ptr, i64 } ; 96B
%Config    = type { i32, i32, i32, i32, ptr, i64, ptr, i64, ptr, i64, ptr, i64, i64, i32, i32 } ; 96B
; === END IRON_TLA_ABI_TYPES ===

; GPU MLIR Emitter context
@g_cfg_span_cnt  = external global i32
@g_cfg_span_sym  = external global [32 x i32]
@g_cfg_span_lo   = external global [32 x i64]
@g_cfg_span_hi   = external global [32 x i64]

@g_gpu_fail_reason     = internal global ptr @.gm_r_unsup, align 8
@g_gpu_fail_has_detail = internal global i32 0, align 4
@g_gpu_fail_buf        = internal global [512 x i8] zeroinitializer, align 8
@g_gpu_ok_buf          = internal global [512 x i8] zeroinitializer, align 8
@g_gpu_last_nvars      = global i32 0, align 4
@g_gpu_last_bit_packed = global i32 0, align 4
@g_gpu_last_var_sym    = global [16 x i32] zeroinitializer, align 4
@g_gpu_last_fld_sym    = global [16 x i32] zeroinitializer, align 4
@g_gpu_last_min        = global [16 x i64] zeroinitializer, align 8
@g_gpu_last_span       = global [16 x i64] zeroinitializer, align 8
@g_gpu_last_shift      = global [16 x i64] zeroinitializer, align 8
@g_gpu_last_mask       = global [16 x i64] zeroinitializer, align 8
@g_gpu_last_dlo        = global [16 x i64] zeroinitializer, align 8
@g_gpu_last_nenums     = global i32 0, align 4
@g_gpu_last_enum_syms  = global [64 x i32] zeroinitializer, align 4
@g_gpu_nconstrs        = internal global i32 0, align 4
@g_gpu_constr_nodes    = internal global [16 x ptr] zeroinitializer, align 8
@g_gpu_u_bidx_reg      = internal global i64 -1, align 8
@.g_nm_edges           = private unnamed_addr constant [13 x i8] c"edges_kernel\00"
@.g_ld_ctrl            = private unnamed_addr constant [22 x i8] c" = memref.load %ctrl[\00"
@.g_edge_post          = private unnamed_addr constant [142 x i8] c"      scf.yield %g_end : i32\0A        } else {\0A          scf.yield %c0_g : i32\0A        }\0A        scf.yield %g_acc : i32\0A      }\0A\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
@.gm_r_unsup   = private unnamed_addr constant [54 x i8] c"unsupported expression or operator in Init/Next/Inv\00\00\00"
@.gm_r_nvars   = private unnamed_addr constant [41 x i8] c"state variables must be between 1 and 16\00"
@.gm_r_feat    = private unnamed_addr constant [61 x i8] c"SYMMETRY directive requires CPU\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
@.gm_r_slots0  = private unnamed_addr constant [79 x i8] c"expanded state slots exceed 16 (functions use 1 slot/elem) or unsupported Init\00"
@.gm_r_bitset  = private unnamed_addr constant [120 x i8] c"dense bitset product exceeds 1,073,741,824 (128 MB VRAM cap; add TypeOK bounds like x \5Cin lo..hi; unbounded span is 16)\00"
@.gm_r_invs    = private unnamed_addr constant [37 x i8] c"more than 16 invariants or not found\00"
@.gm_d_unsup   = private unnamed_addr constant [13 x i8] c"unsupported \00"
@.gm_d_atline  = private unnamed_addr constant [10 x i8] c" at line \00"
@.gm_d_bs1     = private unnamed_addr constant [62 x i8] c"dense bitset product > 1,073,741,824 (128 MB VRAM); slots: \00\00\00"
@.gm_d_bs2     = private unnamed_addr constant [55 x i8] c" (add TypeOK x \5Cin lo..hi or .cfg SPAN x = lo..hi)\00\00\00\00\00"
@.gm_d_ok1     = private unnamed_addr constant [7 x i8]  c"slots=\00"
@.gm_d_ok2     = private unnamed_addr constant [3 x i8]  c" (\00"
@.gm_d_ok3     = private unnamed_addr constant [18 x i8] c"), bitset_states=\00"
@.gm_d_col     = private unnamed_addr constant [2 x i8]  c":\00"
@.gm_d_cm      = private unnamed_addr constant [3 x i8]  c", \00"
@.gm_k_bin     = private unnamed_addr constant [16 x i8] c"binary operator\00"
@.gm_k_if      = private unnamed_addr constant [13 x i8] c"IF/THEN/ELSE\00"
@.gm_k_unch    = private unnamed_addr constant [10 x i8] c"UNCHANGED\00"
@.gm_k_quant   = private unnamed_addr constant [11 x i8] c"quantifier\00"
@.gm_k_set     = private unnamed_addr constant [12 x i8] c"set literal\00"
@.gm_k_sflt    = private unnamed_addr constant [11 x i8] c"set filter\00"
@.gm_k_smap    = private unnamed_addr constant [8 x i8]  c"set map\00"
@.gm_k_seq     = private unnamed_addr constant [15 x i8] c"tuple/sequence\00"
@.gm_k_rec     = private unnamed_addr constant [7 x i8]  c"record\00"
@.gm_k_fdef    = private unnamed_addr constant [17 x i8] c"function literal\00"
@.gm_k_fapp    = private unnamed_addr constant [21 x i8] c"function application\00"
@.gm_k_exc     = private unnamed_addr constant [7 x i8]  c"EXCEPT\00"
@.gm_k_call    = private unnamed_addr constant [14 x i8] c"operator call\00"
@.gm_k_expr    = private unnamed_addr constant [11 x i8] c"expression\00"

define ptr @gpu_mlir_last_reason() {
entry:
  %r = load ptr, ptr @g_gpu_fail_reason, align 8
  ret ptr %r
}

define ptr @gpu_mlir_last_summary() {
entry:
  ret ptr @g_gpu_ok_buf
}

define internal i64 @gm_sbuf_append(ptr %dst, i64 %pos, ptr %src, i64 %len) {
entry:
  br label %lp
lp:
  %i = phi i64 [ 0, %entry ], [ %ni, %st ]
  %p = phi i64 [ %pos, %entry ], [ %np, %st ]
  %d1 = icmp sge i64 %i, %len
  %d2 = icmp sge i64 %p, 508
  %done = or i1 %d1, %d2
  br i1 %done, label %fin, label %st
st:
  %sp = getelementptr inbounds i8, ptr %src, i64 %i
  %ch = load i8, ptr %sp, align 1
  %dp = getelementptr inbounds i8, ptr %dst, i64 %p
  store i8 %ch, ptr %dp, align 1
  %ni = add i64 %i, 1
  %np = add i64 %p, 1
  br label %lp
fin:
  %zp = getelementptr inbounds i8, ptr %dst, i64 %p
  store i8 0, ptr %zp, align 1
  ret i64 %p
}

define internal i64 @gm_sbuf_cstr(ptr %dst, i64 %pos, ptr %cstr) {
entry:
  %len = call i64 @rt_strlen(ptr %cstr)
  %p = call i64 @gm_sbuf_append(ptr %dst, i64 %pos, ptr %cstr, i64 %len)
  ret i64 %p
}

define internal i64 @gm_sbuf_i64(ptr %dst, i64 %pos, i64 %val) {
entry:
  %tmp = alloca [32 x i8], align 1
  %is_z = icmp eq i64 %val, 0
  br i1 %is_z, label %z0, label %pos_chk
z0:
  store i8 48, ptr %tmp, align 1
  %pz = call i64 @gm_sbuf_append(ptr %dst, i64 %pos, ptr %tmp, i64 1)
  ret i64 %pz
pos_chk:
  %is_neg = icmp slt i64 %val, 0
  %neg_v = sub i64 0, %val
  %abs_v = select i1 %is_neg, i64 %neg_v, i64 %val
  br label %dloop
dloop:
  %v = phi i64 [ %abs_v, %pos_chk ], [ %nv, %dloop ]
  %idx = phi i64 [ 31, %pos_chk ], [ %nidx, %dloop ]
  %rem = urem i64 %v, 10
  %nv = udiv i64 %v, 10
  %d8 = trunc i64 %rem to i8
  %ch = add i8 %d8, 48
  %tp = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx
  store i8 %ch, ptr %tp, align 1
  %nidx = sub i64 %idx, 1
  %more = icmp ne i64 %nv, 0
  br i1 %more, label %dloop, label %ddone
ddone:
  br i1 %is_neg, label %put_m, label %emit_d
put_m:
  %mp = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %nidx
  store i8 45, ptr %mp, align 1
  %st_m = sub i64 %nidx, 1
  br label %emit_d
emit_d:
  %st0 = phi i64 [ %nidx, %ddone ], [ %st_m, %put_m ]
  %start = add i64 %st0, 1
  %len = sub i64 32, %start
  %sp = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %start
  %p = call i64 @gm_sbuf_append(ptr %dst, i64 %pos, ptr %sp, i64 %len)
  ret i64 %p
}

define internal void @gm_record_fail(ptr %node) {
entry:
  %had = load i32, ptr @g_gpu_fail_has_detail, align 4
  %is0 = icmp eq i32 %had, 0
  %nn = icmp ne ptr %node, null
  %go = and i1 %is0, %nn
  br i1 %go, label %fmt, label %ret
fmt:
  store i32 1, ptr @g_gpu_fail_has_detail, align 4
  %k = load i32, ptr %node, align 4
  %p_ln = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %ln32 = load i32, ptr %p_ln, align 4
  %ln64 = sext i32 %ln32 to i64
  switch i32 %k, label %k_def [
    i32 11, label %k_11
    i32 14, label %k_14
    i32 18, label %k_18
    i32 20, label %k_20
    i32 23, label %k_23
    i32 24, label %k_24
    i32 25, label %k_25
    i32 26, label %k_26
    i32 32, label %k_32
    i32 34, label %k_34
    i32 36, label %k_36
    i32 37, label %k_37
    i32 40, label %k_40
  ]
k_11: br label %k_join
k_14: br label %k_join
k_18: br label %k_join
k_20: br label %k_join
k_23: br label %k_join
k_24: br label %k_join
k_25: br label %k_join
k_26: br label %k_join
k_32: br label %k_join
k_34: br label %k_join
k_36: br label %k_join
k_37: br label %k_join
k_40: br label %k_join
k_def: br label %k_join
k_join:
  %kname = phi ptr [ @.gm_k_bin, %k_11 ], [ @.gm_k_if, %k_14 ], [ @.gm_k_unch, %k_18 ], [ @.gm_k_quant, %k_20 ], [ @.gm_k_set, %k_23 ], [ @.gm_k_sflt, %k_24 ], [ @.gm_k_smap, %k_25 ], [ @.gm_k_seq, %k_26 ], [ @.gm_k_rec, %k_32 ], [ @.gm_k_fdef, %k_34 ], [ @.gm_k_fapp, %k_36 ], [ @.gm_k_exc, %k_37 ], [ @.gm_k_call, %k_40 ], [ @.gm_k_expr, %k_def ]
  %p1 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 0, ptr @.gm_d_unsup)
  %p2 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 %p1, ptr %kname)
  %has_ln = icmp sgt i64 %ln64, 0
  br i1 %has_ln, label %add_ln, label %done_fmt
add_ln:
  %p3 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 %p2, ptr @.gm_d_atline)
  %p4 = call i64 @gm_sbuf_i64(ptr @g_gpu_fail_buf, i64 %p3, i64 %ln64)
  br label %done_fmt
done_fmt:
  store ptr @g_gpu_fail_buf, ptr @g_gpu_fail_reason, align 8
  br label %ret
ret:
  ret void
}
;  0: out (%Buf)
;  1: mod (ptr)
;  2: cfg (ptr)
;  3: next_reg (i64)
;  4: nvars (i32)
;  5: has_inv (i32)
;  6: check_deadlock (i32)
;  7: visited_words (i64)
;  8: total_states (i64)
;  9: max_frontier (i64)
; 10: emit_mode (i32)       ; 0=init, 1=bfs_ab, 2=bfs_ba
; 11: nconsts (i32)
; 12: nlocals (i32)
; 13: ninvs (i32)
; 14: max_lit (i64)
; 15: const_syms ([32 x i32])
; 16: const_vals ([32 x i64])
; 17: local_syms ([16 x i32])
; 18: local_regs ([16 x i64])
; 19: var_min ([16 x i64])
; 20: var_span ([16 x i64])
; 21: var_has_rng ([16 x i32])
; 22: cur_regs ([16 x i64])
; 23: nxt_regs ([16 x i64])
; 24: inv_nodes ([16 x ptr])
; 25: slot_var_sym ([16 x i32])
; 26: slot_fld_sym ([16 x i32])
; 27: at_reg (i64)
; 28: rec_alias_sym (i32)
; 29: rec_alias_var (i32)
; 30: is_packed (i32)       ; 1 if all slots fit in <= 32 bits (1 i32 per frontier state)
; 31: var_shift ([16 x i64])
; 32: var_mask ([16 x i64])
; 33: par_init_arm (i32)    ; 1 while awaiting outermost scf.for in parallel @init_kernel
; 34: par_init_inner (i64)  ; inner scf.for result reg when wrapped in scf.if (%plox < %hix)
; 35: bit_idx_packed (i32)  ; 1 if packed i32 is used directly as bitset index (0 muli!)
; 36: nenums (i32)
; 37: enum_syms ([64 x i32])
; 38: ncsets (i32)
; 39: cset_syms ([16 x i32])
; 40: cset_lo ([16 x i64])
; 41: cset_hi ([16 x i64])
; 42: slot_func_dlo ([16 x i64])
%GpuCtx = type {
  %Buf, ptr, ptr, i64,
  i32, i32, i32, i64, i64, i64,
  i32, i32, i32, i32, i64,
  [32 x i32], [32 x i64],
  [16 x i32], [16 x i64],
  [16 x i64], [16 x i64], [16 x i32],
  [16 x i64], [16 x i64],
  [16 x ptr],
  [16 x i32], [16 x i32],
  i64, i32, i32,
  i32, [16 x i64], [16 x i64],
  i32, i64, i32,
  i32, [64 x i32],
  i32, [16 x i32], [16 x i64], [16 x i64],
  [16 x i64]
}

define internal i64 @gm_sbuf_slots(ptr %dst, i64 %pos0, ptr %ctx, i64 %nv64, i64 %def_sp) {
entry:
  %len_p = alloca i64, align 8
  br label %lp
lp:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %p = phi i64 [ %pos0, %entry ], [ %p4, %next ]
  %done = icmp sge i64 %i, %nv64
  br i1 %done, label %fin, label %step
step:
  %gt0 = icmp sgt i64 %i, 0
  br i1 %gt0, label %cm, label %nm
cm:
  %pc = call i64 @gm_sbuf_cstr(ptr %dst, i64 %p, ptr @.gm_d_cm)
  br label %nm
nm:
  %p1 = phi i64 [ %p, %step ], [ %pc, %cm ]
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %vs = load i32, ptr %vp, align 4
  %sptr = call ptr @intern_get_str(i32 %vs, ptr %len_p)
  %slen = load i64, ptr %len_p, align 8
  %p2 = call i64 @gm_sbuf_append(ptr %dst, i64 %p1, ptr %sptr, i64 %slen)
  %p3 = call i64 @gm_sbuf_cstr(ptr %dst, i64 %p2, ptr @.gm_d_col)
  %hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %i
  %hv = load i32, ptr %hp, align 4
  %has_r = icmp ne i32 %hv, 0
  %spp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %i
  %sp_u = load i64, ptr %spp, align 8
  %sp_v = select i1 %has_r, i64 %sp_u, i64 %def_sp
  %p4 = call i64 @gm_sbuf_i64(ptr %dst, i64 %p3, i64 %sp_v)
  br label %next
next:
  %ni = add i64 %i, 1
  br label %lp
fin:
  ret i64 %p
}

; External runtime & parser/eval declarations (zero libc!)
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare ptr  @rt_memset(ptr, i8, i64)
declare i64  @rt_strlen(ptr)
declare ptr  @module_find_op(ptr, i32)
declare i32  @module_find_var(ptr, i32)
declare i32  @eval_resolve_spec(ptr, i32, ptr, ptr)
declare ptr  @intern_get_str(i32, ptr)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i32  @intern_str(ptr, i64)

; =============================================================================
; String Constants for MLIR 23.1.4 Emission
; =============================================================================
@.g_meta1 = private unnamed_addr constant [27 x i8] c"// IRONTLA_GPU_META nvars=\00"
@.g_meta2 = private unnamed_addr constant [24 x i8] c" dedup=0 visited_words=\00"
@.g_meta3 = private unnamed_addr constant [15 x i8] c" max_frontier=\00"
@.g_meta4 = private unnamed_addr constant [10 x i8] c" has_inv=\00"
@.g_meta5 = private unnamed_addr constant [17 x i8] c" check_deadlock=\00"
@.g_meta6 = private unnamed_addr constant [10 x i8] c" init_wg=\00"
@.g_meta7 = private unnamed_addr constant [12 x i8] c" var_names=\00"
@.g_dot   = private unnamed_addr constant [2 x i8]  c".\00"
@.g_cma   = private unnamed_addr constant [2 x i8]  c",\00"
@.g_lbr   = private unnamed_addr constant [2 x i8]  c"[\00"
@.g_rbr   = private unnamed_addr constant [2 x i8]  c"]\00"
@.g_bool_s = private unnamed_addr constant [8 x i8] c"BOOLEAN\00"
@.g_nl    = private unnamed_addr constant [2 x i8]  c"\0A\00"

@.g_mod_hdr = private unnamed_addr constant [303 x i8] c"module attributes {\0A  gpu.container_module,\0A  spirv.target_env = #spirv.target_env<\0A    #spirv.vce<v1.3, [Shader], [SPV_KHR_storage_buffer_storage_class]>,\0A    #spirv.resource_limits<max_compute_workgroup_invocations = 256, max_compute_workgroup_size = [256, 1, 1]>\0A  >\0A} {\0A  gpu.module @irontla_gpu {\0A\00"
@.g_mod_end = private unnamed_addr constant [7 x i8] c"  }\0A}\0A\00"

@.g_fn_sig1 = private unnamed_addr constant [15 x i8] c"    gpu.func @\00"
@.g_fn_sig2 = private unnamed_addr constant [557 x i8] c"(\0A      %front_a: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 0)>},\0A      %front_b: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 1)>},\0A      %visited: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 2)>},\0A      %ctrl: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 3)>},\0A      %indirect: memref<?xi32> {spirv.interface_var_abi = #spirv.interface_var_abi<(0, 4)>}\0A    ) kernel attributes {\0A      spirv.entry_point_abi = #spirv.entry_point_abi<workgroup_size = [\00"
@.g_fn_sig3 = private unnamed_addr constant [18 x i8] c", 1, 1]>\0A    } {\0A\00"
@.g_fn_end  = private unnamed_addr constant [24 x i8] c"      gpu.return\0A    }\0A\00"

@.g_nm_init  = private unnamed_addr constant [12 x i8] c"init_kernel\00"
@.g_nm_ab    = private unnamed_addr constant [12 x i8] c"bfs_step_ab\00"
@.g_nm_ba    = private unnamed_addr constant [12 x i8] c"bfs_step_ba\00"
@.g_nm_pab   = private unnamed_addr constant [16 x i8] c"prepare_next_ab\00"
@.g_nm_pba   = private unnamed_addr constant [16 x i8] c"prepare_next_ba\00"
@.g_wg256    = private unnamed_addr constant [4 x i8]  c"256\00"
@.g_wg1      = private unnamed_addr constant [2 x i8]  c"1\00"

@.g_init_pre = private unnamed_addr constant [351 x i8] c"      %tx = gpu.thread_id x\0A      %bx = gpu.block_id x\0A      %c0_idx = arith.constant 0 : index\0A      %c1_idx = arith.constant 1 : index\0A      %is_t0 = arith.cmpi eq, %tx, %c0_idx : index\0A      %is_b0 = arith.cmpi eq, %bx, %c0_idx : index\0A      %is_root = arith.andi %is_t0, %is_b0 : i1\0A      scf.if %is_root {\0A      %g_init = arith.constant 0 : i32\0A\00"

@.g_init_par_pre = private unnamed_addr constant [287 x i8] c"      %tx = gpu.thread_id x\0A      %bx = gpu.block_id x\0A      %bd = gpu.block_dim x\0A      %gd = gpu.grid_dim x\0A      %par_nt = arith.muli %gd, %bd : index\0A      %par_bm = arith.muli %bx, %bd : index\0A      %par_gid = arith.addi %par_bm, %tx : index\0A      %g_init = arith.constant 0 : i32\0A\00"

@.g_init_par_post = private unnamed_addr constant [514 x i8] c"      %ip_z0 = arith.constant 0 : i32\0A      %ip_pos = arith.cmpi sgt, %g_end, %ip_z0 : i32\0A      scf.if %ip_pos {\0A        %ip_bx32 = arith.index_cast %bx : index to i32\0A        %ip_c3 = arith.constant 3 : i32\0A        %ip_c10 = arith.constant 10 : i32\0A        %ip_m = arith.andi %ip_bx32, %ip_c3 : i32\0A        %ip_s32 = arith.addi %ip_m, %ip_c10 : i32\0A        %ip_slot = arith.index_cast %ip_s32 : i32 to index\0A        %ip_old = memref.atomic_rmw addi %g_end, %ctrl[%ip_slot] : (i32, memref<?xi32>) -> i32\0A      }\0A\00"

@.g_init_post = private unnamed_addr constant [1242 x i8] c"      %ci0 = arith.constant 0 : index\0A      %ci1 = arith.constant 1 : index\0A      %ci2 = arith.constant 2 : index\0A      %ci4 = arith.constant 4 : index\0A      %ci6 = arith.constant 6 : index\0A      %ci7 = arith.constant 7 : index\0A      %c1_32 = arith.constant 1 : i32\0A      %c0_32 = arith.constant 0 : i32\0A      %c1023 = arith.constant 1023 : i32\0A      %c1024 = arith.constant 1024 : i32\0A      %icnt = memref.load %ctrl[%ci1] : memref<?xi32>\0A      memref.store %icnt, %ctrl[%ci0] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci1] : memref<?xi32>\0A      memref.store %icnt, %ctrl[%ci2] : memref<?xi32>\0A      memref.store %icnt, %ctrl[%ci4] : memref<?xi32>\0A      memref.store %c1_32, %ctrl[%ci6] : memref<?xi32>\0A      %ierr = memref.load %ctrl[%ci7] : memref<?xi32>\0A      %inoerr = arith.cmpi eq, %ierr, %c0_32 : i32\0A      %ipos = arith.cmpi sgt, %icnt, %c0_32 : i32\0A      %igo = arith.andi %inoerr, %ipos : i1\0A      %ip1023 = arith.addi %icnt, %c1023 : i32\0A      %iwgs = arith.divsi %ip1023, %c1024 : i32\0A      %igx = arith.select %igo, %iwgs, %c0_32 : i32\0A      memref.store %igx, %indirect[%ci0] : memref<?xi32>\0A      memref.store %c1_32, %indirect[%ci1] : memref<?xi32>\0A      memref.store %c1_32, %indirect[%ci2] : memref<?xi32>\0A      }\0A\00"

@.g_bfs_pre = private unnamed_addr constant [782 x i8] c"      %bx = gpu.block_id x\0A      %tx = gpu.thread_id x\0A      %bd = gpu.block_dim x\0A      %gid_mul = arith.muli %bx, %bd : index\0A      %tid_base = arith.addi %gid_mul, %tx : index\0A      %c0_idx = arith.constant 0 : index\0A      %c1_idx = arith.constant 1 : index\0A      %c4_idx = arith.constant 4 : index\0A      %gid0 = arith.muli %tid_base, %c4_idx : index\0A      %flen_32 = memref.load %ctrl[%c0_idx] : memref<?xi32>\0A      %flen = arith.index_cast %flen_32 : i32 to index\0A      %c0_g = arith.constant 0 : i32\0A      %g_tot = scf.for %cs = %c0_idx to %c4_idx step %c1_idx iter_args(%g_acc = %c0_g) -> (i32) {\0A        %gid = arith.addi %gid0, %cs : index\0A        %inb = arith.cmpi ult, %gid, %flen : index\0A        %g_step = scf.if %inb -> (i32) {\0A      %g_start = arith.constant 0 : i32\0A\00"

@.g_bfs_dl_hdr = private unnamed_addr constant [294 x i8] c"      %dl_c0 = arith.constant 0 : i32\0A      %dl_is0 = arith.cmpi eq, %g_end, %dl_c0 : i32\0A      scf.if %dl_is0 {\0A        %dl_c11 = arith.constant 11 : i32\0A        %dl_ci7 = arith.constant 7 : index\0A        %dl_old = memref.atomic_rmw maxs %dl_c11, %ctrl[%dl_ci7] : (i32, memref<?xi32>) -> i32\0A\00"

@.g_bfs_post = private unnamed_addr constant [649 x i8] c"      scf.yield %g_end : i32\0A        } else {\0A          scf.yield %c0_g : i32\0A        }\0A        %g_next = arith.addi %g_acc, %g_step : i32\0A        scf.yield %g_next : i32\0A      }\0A      %g_pos = arith.cmpi sgt, %g_tot, %c0_g : i32\0A      scf.if %g_pos {\0A        %bx_32 = arith.index_cast %bx : index to i32\0A        %c3_32 = arith.constant 3 : i32\0A        %c10_32 = arith.constant 10 : i32\0A        %bx_m = arith.andi %bx_32, %c3_32 : i32\0A        %gs_32 = arith.addi %bx_m, %c10_32 : i32\0A        %gen_slot = arith.index_cast %gs_32 : i32 to index\0A        %gen_old = memref.atomic_rmw addi %g_tot, %ctrl[%gen_slot] : (i32, memref<?xi32>) -> i32\0A      }\0A\00"

@.g_prep_body = private unnamed_addr constant [2862 x i8] c"      %ci0 = arith.constant 0 : index\0A      %ci1 = arith.constant 1 : index\0A      %ci2 = arith.constant 2 : index\0A      %ci3 = arith.constant 3 : index\0A      %ci4 = arith.constant 4 : index\0A      %ci5 = arith.constant 5 : index\0A      %ci6 = arith.constant 6 : index\0A      %ci7 = arith.constant 7 : index\0A      %ci10 = arith.constant 10 : index\0A      %ci11 = arith.constant 11 : index\0A      %ci12 = arith.constant 12 : index\0A      %ci13 = arith.constant 13 : index\0A      %c0_32 = arith.constant 0 : i32\0A      %c1_32 = arith.constant 1 : i32\0A      %c1023 = arith.constant 1023 : i32\0A      %c1024 = arith.constant 1024 : i32\0A      %lg0 = memref.load %ctrl[%ci10] : memref<?xi32>\0A      %lg1 = memref.load %ctrl[%ci11] : memref<?xi32>\0A      %lg2 = memref.load %ctrl[%ci12] : memref<?xi32>\0A      %lg3 = memref.load %ctrl[%ci13] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci10] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci11] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci12] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci13] : memref<?xi32>\0A      %lg01 = arith.addi %lg0, %lg1 : i32\0A      %lg23 = arith.addi %lg2, %lg3 : i32\0A      %lgen = arith.addi %lg01, %lg23 : i32\0A      %glo = memref.load %ctrl[%ci4] : memref<?xi32>\0A      %glo2 = arith.addi %glo, %lgen : i32\0A      memref.store %glo2, %ctrl[%ci4] : memref<?xi32>\0A      %gcar_b = arith.cmpi ult, %glo2, %glo : i32\0A      scf.if %gcar_b {\0A        %ghi = memref.load %ctrl[%ci5] : memref<?xi32>\0A        %ghi2 = arith.addi %ghi, %c1_32 : i32\0A        memref.store %ghi2, %ctrl[%ci5] : memref<?xi32>\0A      }\0A      %n = memref.load %ctrl[%ci1] : memref<?xi32>\0A      memref.store %n, %ctrl[%ci0] : memref<?xi32>\0A      memref.store %c0_32, %ctrl[%ci1] : memref<?xi32>\0A      %err = memref.load %ctrl[%ci7] : memref<?xi32>\0A      %noerr = arith.cmpi eq, %err, %c0_32 : i32\0A      %hasn = arith.cmpi sgt, %n, %c0_32 : i32\0A      %go = arith.andi %noerr, %hasn : i1\0A      scf.if %go {\0A        %dlo = memref.load %ctrl[%ci2] : memref<?xi32>\0A        %dlo2 = arith.addi %dlo, %n : i32\0A        memref.store %dlo2, %ctrl[%ci2] : memref<?xi32>\0A        %dcar_b = arith.cmpi ult, %dlo2, %dlo : i32\0A        scf.if %dcar_b {\0A          %dhi = memref.load %ctrl[%ci3] : memref<?xi32>\0A          %dhi2 = arith.addi %dhi, %c1_32 : i32\0A          memref.store %dhi2, %ctrl[%ci3] : memref<?xi32>\0A        }\0A        %dep = memref.load %ctrl[%ci6] : memref<?xi32>\0A        %dep2 = arith.addi %dep, %c1_32 : i32\0A        memref.store %dep2, %ctrl[%ci6] : memref<?xi32>\0A        %np1023 = arith.addi %n, %c1023 : i32\0A        %wgs = arith.divsi %np1023, %c1024 : i32\0A        memref.store %wgs, %indirect[%ci0] : memref<?xi32>\0A      } else {\0A        memref.store %c0_32, %indirect[%ci0] : memref<?xi32>\0A      }\0A      memref.store %c1_32, %indirect[%ci1] : memref<?xi32>\0A      memref.store %c1_32, %indirect[%ci2] : memref<?xi32>\0A\00"

; Small MLIR emission fragments
@.g_ind    = private unnamed_addr constant [9 x i8]  c"      %r\00"
@.g_r      = private unnamed_addr constant [3 x i8]  c"%r\00"
@.g_c_i32  = private unnamed_addr constant [20 x i8] c" = arith.constant \00\00"
@.g_t_i32  = private unnamed_addr constant [8 x i8]  c" : i32\0A\00"
@.g_t_i1   = private unnamed_addr constant [7 x i8]  c" : i1\0A\00"
@.g_t_idx  = private unnamed_addr constant [10 x i8] c" : index\0A\00"
@.g_comma  = private unnamed_addr constant [3 x i8]  c", \00"
@.g_eq_sp  = private unnamed_addr constant [4 x i8]  c" = \00"
@.g_op_add = private unnamed_addr constant [15 x i8] c" = arith.addi \00"
@.g_op_sub = private unnamed_addr constant [15 x i8] c" = arith.subi \00"
@.g_op_mul = private unnamed_addr constant [15 x i8] c" = arith.muli \00"
@.g_op_div = private unnamed_addr constant [16 x i8] c" = arith.divsi \00"
@.g_op_rem = private unnamed_addr constant [16 x i8] c" = arith.remsi \00"
@.g_op_and = private unnamed_addr constant [15 x i8] c" = arith.andi \00"
@.g_op_or  = private unnamed_addr constant [14 x i8] c" = arith.ori \00"
@.g_op_xor = private unnamed_addr constant [15 x i8] c" = arith.xori \00"
@.g_op_shl = private unnamed_addr constant [15 x i8] c" = arith.shli \00"
@.g_op_shr = private unnamed_addr constant [16 x i8] c" = arith.shrui \00"
@.g_op_sel = private unnamed_addr constant [17 x i8] c" = arith.select \00"
@.g_cmp_eq = private unnamed_addr constant [19 x i8] c" = arith.cmpi eq, \00"
@.g_cmp_ne = private unnamed_addr constant [19 x i8] c" = arith.cmpi ne, \00"
@.g_cmp_lt = private unnamed_addr constant [20 x i8] c" = arith.cmpi slt, \00"
@.g_cmp_le = private unnamed_addr constant [20 x i8] c" = arith.cmpi sle, \00"
@.g_cmp_gt = private unnamed_addr constant [20 x i8] c" = arith.cmpi sgt, \00"
@.g_cmp_ge = private unnamed_addr constant [20 x i8] c" = arith.cmpi sge, \00"
@.g_ic_i2x = private unnamed_addr constant [21 x i8] c" = arith.index_cast \00"
@.g_i32_to_idx = private unnamed_addr constant [17 x i8] c" : i32 to index\0A\00"
@.g_idx_to_i32 = private unnamed_addr constant [17 x i8] c" : index to i32\0A\00"
@.g_ld_fa  = private unnamed_addr constant [25 x i8] c" = memref.load %front_a[\00"
@.g_ld_fb  = private unnamed_addr constant [25 x i8] c" = memref.load %front_b[\00"
@.g_ld_vis = private unnamed_addr constant [25 x i8] c" = memref.load %visited[\00"
@.g_ld_end = private unnamed_addr constant [19 x i8] c"] : memref<?xi32>\0A\00"
@.g_st_fa  = private unnamed_addr constant [22 x i8] c"      memref.store %r\00"
@.g_st_to_fa = private unnamed_addr constant [12 x i8] c", %front_a[\00"
@.g_st_to_fb = private unnamed_addr constant [12 x i8] c", %front_b[\00"
@.g_base_m = private unnamed_addr constant [23 x i8] c" = arith.muli %gid, %r\00"
@.g_scf_if1 = private unnamed_addr constant [13 x i8] c" = scf.if %r\00"
@.g_scf_if2 = private unnamed_addr constant [13 x i8] c" -> (i32) {\0A\00"
@.g_scf_el  = private unnamed_addr constant [16 x i8] c"      } else {\0A\00"
@.g_scf_yd1 = private unnamed_addr constant [17 x i8] c"      scf.yield \00"
@.g_scf_yd2 = private unnamed_addr constant [8 x i8]  c" : i32\0A\00"
@.g_scf_end = private unnamed_addr constant [9 x i8]  c"      }\0A\00"
@.g_scf_for1 = private unnamed_addr constant [14 x i8] c" = scf.for %r\00"
@.g_scf_for2 = private unnamed_addr constant [4 x i8]  c" = \00"
@.g_scf_for3 = private unnamed_addr constant [5 x i8]  c" to \00"
@.g_scf_for4 = private unnamed_addr constant [7 x i8]  c" step \00"
@.g_scf_for5 = private unnamed_addr constant [12 x i8] c" iter_args(\00"
@.g_scf_for6 = private unnamed_addr constant [14 x i8] c") -> (i32) {\0A\00"
@.g_at_ori1  = private unnamed_addr constant [26 x i8] c" = memref.atomic_rmw ori \00"
@.g_at_vis   = private unnamed_addr constant [12 x i8] c", %visited[\00"
@.g_at_end   = private unnamed_addr constant [33 x i8] c"] : (i32, memref<?xi32>) -> i32\0A\00"
@.g_at_add1  = private unnamed_addr constant [27 x i8] c" = memref.atomic_rmw addi \00"
@.g_at_max1  = private unnamed_addr constant [27 x i8] c" = memref.atomic_rmw maxs \00"
@.g_at_ctrl  = private unnamed_addr constant [9 x i8]  c", %ctrl[\00"
@.g_if_void1 = private unnamed_addr constant [16 x i8] c"      scf.if %r\00"
@.g_if_void2 = private unnamed_addr constant [4 x i8]  c" {\0A\00"
@.g_gend_eq  = private unnamed_addr constant [27 x i8] c"      %g_end = arith.addi \00"
@.g_gend_z   = private unnamed_addr constant [17 x i8] c", %g_zero : i32\0A\00"
@.g_gzero    = private unnamed_addr constant [40 x i8] c"      %g_zero = arith.constant 0 : i32\0A\00"
@.g_g_start  = private unnamed_addr constant [9 x i8]  c"%g_start\00"
@.g_g_init   = private unnamed_addr constant [8 x i8]  c"%g_init\00"
@.g_gid_str  = private unnamed_addr constant [5 x i8]  c"%gid\00"
@.g_par_gid  = private unnamed_addr constant [9 x i8]  c"%par_gid\00"
@.g_par_nt   = private unnamed_addr constant [8 x i8]  c"%par_nt\00"

; =============================================================================
; Low-Level Buffer Emission Helpers
; =============================================================================
define internal void @gm_put_str(ptr %ctx, ptr %s) {
entry:
  %len = call i64 @rt_strlen(ptr %s)
  call i32 @buf_push_bytes(ptr %ctx, ptr %s, i64 %len)
  ret void
}

define internal void @gm_put_i64(ptr %ctx, i64 %v) {
entry:
  %buf = alloca [32 x i8], align 1
  %is_neg = icmp slt i64 %v, 0
  %neg_v = sub i64 0, %v
  %abs_v = select i1 %is_neg, i64 %neg_v, i64 %v
  %is_z = icmp eq i64 %abs_v, 0
  br i1 %is_z, label %put_zero, label %digits

put_zero:
  store i8 48, ptr %buf, align 1
  call i32 @buf_push_bytes(ptr %ctx, ptr %buf, i64 1)
  ret void

digits:
  br label %loop

loop:
  %cur = phi i64 [ %abs_v, %digits ], [ %q, %step ]
  %pos = phi i64 [ 31, %digits ], [ %npos, %step ]
  %done = icmp eq i64 %cur, 0
  br i1 %done, label %sign, label %step

step:
  %q = udiv i64 %cur, 10
  %r = urem i64 %cur, 10
  %ch = add i64 %r, 48
  %ch8 = trunc i64 %ch to i8
  %slot = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %pos
  store i8 %ch8, ptr %slot, align 1
  %npos = sub i64 %pos, 1
  br label %loop

sign:
  br i1 %is_neg, label %add_minus, label %emit

add_minus:
  %mslot = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %pos
  store i8 45, ptr %mslot, align 1
  %pos_m = sub i64 %pos, 1
  br label %emit

emit:
  %start_m1 = phi i64 [ %pos, %sign ], [ %pos_m, %add_minus ]
  %start = add i64 %start_m1, 1
  %cnt = sub i64 32, %start
  %ptr_s = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %start
  call i32 @buf_push_bytes(ptr %ctx, ptr %ptr_s, i64 %cnt)
  ret void
}

define internal i64 @gm_new_reg(ptr %ctx) {
entry:
  %p_nr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 3
  %r = load i64, ptr %p_nr, align 8
  %nr = add i64 %r, 1
  store i64 %nr, ptr %p_nr, align 8
  ret i64 %r
}

define internal void @gm_put_reg(ptr %ctx, i64 %r) {
entry:
  %is_start = icmp eq i64 %r, -10
  br i1 %is_start, label %put_st, label %chk_init
put_st:
  call void @gm_put_str(ptr %ctx, ptr @.g_g_start)
  ret void
chk_init:
  %is_in = icmp eq i64 %r, -11
  br i1 %is_in, label %put_in, label %put_norm
put_in:
  call void @gm_put_str(ptr %ctx, ptr @.g_g_init)
  ret void
put_norm:
  call void @gm_put_str(ptr %ctx, ptr @.g_r)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  ret void
}

define internal i64 @gm_emit_const_i32(ptr %ctx, i64 %val) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr @.g_c_i32)
  call void @gm_put_i64(ptr %ctx, i64 %val)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_i32)
  ret i64 %r
}

define internal i64 @gm_emit_const_i1(ptr %ctx, i64 %bval) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr @.g_c_i32)
  call void @gm_put_i64(ptr %ctx, i64 %bval)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_i1)
  ret i64 %r
}

define internal i64 @gm_emit_const_idx(ptr %ctx, i64 %val) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr @.g_c_i32)
  call void @gm_put_i64(ptr %ctx, i64 %val)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_idx)
  ret i64 %r
}

define internal i64 @gm_emit_binop(ptr %ctx, ptr %op_str, i64 %lhs, i64 %rhs, ptr %ty_str) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr %op_str)
  call void @gm_put_reg(ptr %ctx, i64 %lhs)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %rhs)
  call void @gm_put_str(ptr %ctx, ptr %ty_str)
  ret i64 %r
}

define internal i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %v32) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr @.g_ic_i2x)
  call void @gm_put_reg(ptr %ctx, i64 %v32)
  call void @gm_put_str(ptr %ctx, ptr @.g_i32_to_idx)
  ret i64 %r
}

define internal i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %vidx) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr @.g_ic_i2x)
  call void @gm_put_reg(ptr %ctx, i64 %vidx)
  call void @gm_put_str(ptr %ctx, ptr @.g_idx_to_i32)
  ret i64 %r
}

; =============================================================================
; Constant Folding & Symbol Lookup Helpers
; =============================================================================
; Intern a string or model-value symbol into dense enum ID 0..63
define internal i64 @gm_intern_enum(ptr %ctx, i32 %sym) {
entry:
  %p_ne = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 36
  %ne = load i32, ptr %p_ne, align 4
  %ne64 = sext i32 %ne to i64
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %ne64
  br i1 %done, label %add, label %step
step:
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 37, i64 %i
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %found, label %next
found:
  ret i64 %i
next:
  %ni = add i64 %i, 1
  br label %loop
add:
  %fits = icmp slt i32 %ne, 64
  br i1 %fits, label %put, label %fail
put:
  %sp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 37, i64 %ne64
  store i32 %sym, ptr %sp2, align 4
  %ne1 = add i32 %ne, 1
  store i32 %ne1, ptr %p_ne, align 4
  ret i64 %ne64
fail:
  ret i64 -1
}

define internal i64 @gm_find_enum(ptr %ctx, i32 %sym) {
entry:
  %p_ne = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 36
  %ne = load i32, ptr %p_ne, align 4
  %ne64 = sext i32 %ne to i64
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %ne64
  br i1 %done, label %miss, label %step
step:
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 37, i64 %i
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %hit, label %next
hit:
  ret i64 %i
next:
  %ni = add i64 %i, 1
  br label %loop
miss:
  ret i64 -1
}

; Fold an element of a finite set: int, bool (0/1), string (enum), or model-value ident (enum)
define internal i32 @gm_fold_elem(ptr %ctx, ptr %node, ptr %out) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_b = icmp eq i32 %k, 2
  br i1 %is_b, label %k_bool, label %chk_s
k_bool:
  %p_bv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %p_bv, align 8
  store i64 %bv, ptr %out, align 8
  ret i32 1
chk_s:
  %is_s = icmp eq i32 %k, 3
  br i1 %is_s, label %k_str, label %try_int
k_str:
  %p_ss = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ss = load i32, ptr %p_ss, align 4
  %eid = call i64 @gm_intern_enum(ptr %ctx, i32 %ss)
  %ok_e = icmp sge i64 %eid, 0
  br i1 %ok_e, label %ret_e, label %fail
ret_e:
  store i64 %eid, ptr %out, align 8
  ret i32 1
try_int:
  %fi = call i32 @gm_fold_int(ptr %ctx, ptr %node, ptr %out)
  %fi_b = icmp ne i32 %fi, 0
  br i1 %fi_b, label %ret_ok, label %try_mval
try_mval:
  %is_id = icmp eq i32 %k, 4
  %is_mv = icmp eq i32 %k, 7
  %is_idmv = or i1 %is_id, %is_mv
  br i1 %is_idmv, label %k_mval, label %fail
k_mval:
  %p_ms = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ms = load i32, ptr %p_ms, align 4
  %mid = call i64 @gm_intern_enum(ptr %ctx, i32 %ms)
  %ok_m = icmp sge i64 %mid, 0
  br i1 %ok_m, label %ret_m, label %fail
ret_m:
  store i64 %mid, ptr %out, align 8
  ret i32 1
ret_ok:
  ret i32 1
fail:
  ret i32 0
}

define internal i32 @gm_find_cset(ptr %ctx, i32 %sym, ptr %out_lo, ptr %out_hi) {
entry:
  %p_nc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 38
  %nc = load i32, ptr %p_nc, align 4
  %nc64 = sext i32 %nc to i64
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %nc64
  br i1 %done, label %miss, label %step
step:
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 39, i64 %i
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %hit, label %next
hit:
  %lp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 40, i64 %i
  %hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 41, i64 %i
  %lv = load i64, ptr %lp, align 8
  %hv = load i64, ptr %hp, align 8
  store i64 %lv, ptr %out_lo, align 8
  store i64 %hv, ptr %out_hi, align 8
  ret i32 1
next:
  %ni = add i64 %i, 1
  br label %loop
miss:
  ret i32 0
}

; Resolve a finite contiguous domain (lo..hi, BOOLEAN, cset ident, 0-arg op, or AST_SET_ENUM)
define internal i32 @gm_resolve_dom(ptr %ctx, ptr %node, ptr %out_lo, ptr %out_hi, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 8
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %chk_dd, label %chk_id
chk_dd:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %is_dd = icmp eq i32 %bo, 17
  br i1 %is_dd, label %do_dd, label %fail
do_dd:
  %p_l = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %p_l, align 8
  %p_r = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %p_r, align 8
  %ok1 = call i32 @gm_fold_int(ptr %ctx, ptr %l, ptr %out_lo)
  %ok2 = call i32 @gm_fold_int(ptr %ctx, ptr %r, ptr %out_hi)
  %ok12 = and i32 %ok1, %ok2
  ret i32 %ok12
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_se
do_id:
  %p_sym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %bsym = call i32 @intern_str(ptr @.g_bool_s, i64 7)
  %is_bool = icmp eq i32 %sym, %bsym
  br i1 %is_bool, label %ret_bool, label %try_cs
ret_bool:
  store i64 0, ptr %out_lo, align 8
  store i64 1, ptr %out_hi, align 8
  ret i32 1
try_cs:
  %fcs = call i32 @gm_find_cset(ptr %ctx, i32 %sym, ptr %out_lo, ptr %out_hi)
  %fcs_b = icmp ne i32 %fcs, 0
  br i1 %fcs_b, label %ret_ok, label %try_op
try_op:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %try_op2, label %fail
try_op2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %try_op3, label %fail
try_op3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd = add i32 %depth, 1
  %rr = call i32 @gm_resolve_dom(ptr %ctx, ptr %ob, ptr %out_lo, ptr %out_hi, i32 %nd)
  ret i32 %rr
chk_se:
  %is_se = icmp eq i32 %k, 23
  br i1 %is_se, label %do_se, label %fail
do_se:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %c_ok = icmp sgt i64 %cnt, 0
  %c_le = icmp sle i64 %cnt, 32
  %c_v = and i1 %c_ok, %c_le
  br i1 %c_v, label %se_loop, label %fail
se_loop:
  %si = phi i64 [ 0, %do_se ], [ %nsi, %se_next ]
  %slo = phi i64 [ 9223372036854775807, %do_se ], [ %nslo, %se_next ]
  %shi = phi i64 [ -9223372036854775808, %do_se ], [ %nshi, %se_next ]
  %sdone = icmp sge i64 %si, %cnt
  br i1 %sdone, label %se_check, label %se_step
se_step:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %si
  %en = load ptr, ptr %sp, align 8
  %ev_p = alloca i64, align 8
  %eok = call i32 @gm_fold_elem(ptr %ctx, ptr %en, ptr %ev_p)
  %eok_b = icmp ne i32 %eok, 0
  br i1 %eok_b, label %se_next, label %fail
se_next:
  %ev = load i64, ptr %ev_p, align 8
  %lt = icmp slt i64 %ev, %slo
  %nslo = select i1 %lt, i64 %ev, i64 %slo
  %gt = icmp sgt i64 %ev, %shi
  %nshi = select i1 %gt, i64 %ev, i64 %shi
  %nsi = add i64 %si, 1
  br label %se_loop
se_check:
  ; Verify contiguous: hi - lo + 1 == cnt (all distinct elements form lo..hi)
  %diff = sub i64 %shi, %slo
  %span = add i64 %diff, 1
  %contig = icmp eq i64 %span, %cnt
  br i1 %contig, label %se_ret, label %fail
se_ret:
  store i64 %slo, ptr %out_lo, align 8
  store i64 %shi, ptr %out_hi, align 8
  ret i32 1
ret_ok:
  ret i32 1
fail:
  ret i32 0
}

; Search AST for `vsym \in [D -> C]` or `vsym = [x \in D |-> e]` to flatten fixed-domain functions
define internal i32 @gm_find_var_func_dom(ptr %ctx, ptr %node, i32 %vsym, ptr %out_dlo, ptr %out_dhi, ptr %out_clo, ptr %out_chi, ptr %out_has_c, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 10
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %miss, label %sw
sw:
  %k = load i32, ptr %node, align 4
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %chk_bin, label %chk_list
chk_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %p_l = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %p_l, align 8
  %p_r = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %p_r, align 8
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %rec_and, label %chk_in_eq
rec_and:
  %nd0 = add i32 %depth, 1
  %r1 = call i32 @gm_find_var_func_dom(ptr %ctx, ptr %l, i32 %vsym, ptr %out_dlo, ptr %out_dhi, ptr %out_clo, ptr %out_chi, ptr %out_has_c, i32 %nd0)
  %h1 = icmp ne i32 %r1, 0
  br i1 %h1, label %ret1, label %rec_and2
rec_and2:
  %r2 = call i32 @gm_find_var_func_dom(ptr %ctx, ptr %r, i32 %vsym, ptr %out_dlo, ptr %out_dhi, ptr %out_clo, ptr %out_chi, ptr %out_has_c, i32 %nd0)
  ret i32 %r2
chk_in_eq:
  %ln = icmp eq ptr %l, null
  %rn = icmp eq ptr %r, null
  %lrn = or i1 %ln, %rn
  br i1 %lrn, label %miss, label %chk_lhs
chk_lhs:
  %lk = load i32, ptr %l, align 4
  %l_id = icmp eq i32 %lk, 4
  br i1 %l_id, label %chk_lsym, label %miss
chk_lsym:
  %p_ls = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 1
  %ls = load i32, ptr %p_ls, align 4
  %sm = icmp eq i32 %ls, %vsym
  br i1 %sm, label %chk_rhs, label %miss
chk_rhs:
  %rk = load i32, ptr %r, align 4
  ; Case 1: v \in [D -> C] (bo == 18, rk == 35)
  %is_in = icmp eq i32 %bo, 18
  %is_fs = icmp eq i32 %rk, 35
  %c1 = and i1 %is_in, %is_fs
  br i1 %c1, label %do_fs, label %chk_fd
do_fs:
  %p_fsd = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %fsd = load ptr, ptr %p_fsd, align 8
  %p_fsc = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 6
  %fsc = load ptr, ptr %p_fsc, align 8
  %dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsd, ptr %out_dlo, ptr %out_dhi, i32 0)
  %cok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc, ptr %out_clo, ptr %out_chi, i32 0)
  %dcok = and i32 %dok, %cok
  %dc_b = icmp ne i32 %dcok, 0
  br i1 %dc_b, label %ret_fs, label %miss
ret_fs:
  store i32 1, ptr %out_has_c, align 4
  ret i32 1
chk_fd:
  ; Case 2: v = [x \in D |-> e] (bo == 5, rk == 34)
  %is_eq = icmp eq i32 %bo, 5
  %is_fd = icmp eq i32 %rk, 34
  %c2 = and i1 %is_eq, %is_fd
  br i1 %c2, label %do_fd, label %miss
do_fd:
  %p_fbi = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 8
  %fbi = load ptr, ptr %p_fbi, align 8
  %p_fbc = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %fbc = load i64, ptr %p_fbc, align 8
  %f_is1 = icmp eq i64 %fbc, 1
  br i1 %f_is1, label %do_fd2, label %miss
do_fd2:
  %fb0 = load ptr, ptr %fbi, align 8
  %p_fbd = getelementptr inbounds %AstNode, ptr %fb0, i32 0, i32 5
  %fbd = load ptr, ptr %p_fbd, align 8
  %fdok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fbd, ptr %out_dlo, ptr %out_dhi, i32 0)
  %fd_b = icmp ne i32 %fdok, 0
  br i1 %fd_b, label %ret_fd, label %miss
ret_fd:
  store i32 0, ptr %out_has_c, align 4
  ret i32 1
chk_list:
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %do_list, label %chk_id_op
do_list:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %nd1 = add i32 %depth, 1
  br label %lloop
lloop:
  %li = phi i64 [ 0, %do_list ], [ %nli, %lnext ]
  %ld = icmp sge i64 %li, %cnt
  br i1 %ld, label %miss, label %lstep
lstep:
  %lp = getelementptr inbounds ptr, ptr %it, i64 %li
  %ln2 = load ptr, ptr %lp, align 8
  %lr = call i32 @gm_find_var_func_dom(ptr %ctx, ptr %ln2, i32 %vsym, ptr %out_dlo, ptr %out_dhi, ptr %out_clo, ptr %out_chi, ptr %out_has_c, i32 %nd1)
  %lok = icmp ne i32 %lr, 0
  br i1 %lok, label %ret1, label %lnext
lnext:
  %nli = add i64 %li, 1
  br label %lloop
chk_id_op:
  %is_id2 = icmp eq i32 %k, 4
  br i1 %is_id2, label %do_id_op, label %miss
do_id_op:
  %p_is = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %is = load i32, ptr %p_is, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %is)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_id_op2, label %miss
do_id_op2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %do_id_op3, label %miss
do_id_op3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd2 = add i32 %depth, 1
  %rr2 = call i32 @gm_find_var_func_dom(ptr %ctx, ptr %ob, i32 %vsym, ptr %out_dlo, ptr %out_dhi, ptr %out_clo, ptr %out_chi, ptr %out_has_c, i32 %nd2)
  ret i32 %rr2
ret1:
  ret i32 1
miss:
  ret i32 0
}

define internal i32 @gm_find_const(ptr %ctx, i32 %sym, ptr %out_val) {
entry:
  %p_nc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %nc = load i32, ptr %p_nc, align 4
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i32 %i, %nc
  br i1 %done, label %miss, label %chk
chk:
  %i64 = sext i32 %i to i64
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %i64
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %hit, label %next
hit:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %i64
  %v = load i64, ptr %vp, align 8
  store i64 %v, ptr %out_val, align 8
  ret i32 1
next:
  %ni = add i32 %i, 1
  br label %loop
miss:
  ret i32 0
}

define internal i64 @gm_find_local(ptr %ctx, i32 %sym) {
entry:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %i0 = sub i32 %nl, 1
  br label %loop
loop:
  %i = phi i32 [ %i0, %entry ], [ %ni, %next ]
  %done = icmp slt i32 %i, 0
  br i1 %done, label %miss, label %chk
chk:
  %i64 = sext i32 %i to i64
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %i64
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %hit, label %next
hit:
  %rp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %i64
  %r = load i64, ptr %rp, align 8
  ret i64 %r
next:
  %ni = sub i32 %i, 1
  br label %loop
miss:
  ret i64 -1
}

; Try to evaluate an AST expression to a compile-time constant i64.
; Returns 1 on success (storing result into %out), 0 otherwise.
define internal i32 @gm_fold_int(ptr %ctx, ptr %node, ptr %out) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %fail [
    i32 1,  label %k_int
    i32 4,  label %k_id
    i32 10, label %k_un
    i32 11, label %k_bin
  ]
k_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  store i64 %iv, ptr %out, align 8
  ret i32 1
k_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %fc = call i32 @gm_find_const(ptr %ctx, i32 %s, ptr %out)
  %hc = icmp ne i32 %fc, 0
  br i1 %hc, label %ok1, label %k_id_op
ok1:
  ret i32 1
k_id_op:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id_op2, label %fail
k_id_op2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id_op3, label %fail
k_id_op3:
  %p_b = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %b = load ptr, ptr %p_b, align 8
  %rf = call i32 @gm_fold_int(ptr %ctx, ptr %b, ptr %out)
  ret i32 %rf
k_un:
  %p_uo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uo = load i32, ptr %p_uo, align 4
  %is_neg = icmp eq i32 %uo, 2
  br i1 %is_neg, label %k_un_neg, label %fail
k_un_neg:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call i32 @gm_fold_int(ptr %ctx, ptr %c0, ptr %out)
  %ok0 = icmp ne i32 %r0, 0
  br i1 %ok0, label %k_un_do, label %fail
k_un_do:
  %v0 = load i64, ptr %out, align 8
  %nv = sub i64 0, %v0
  store i64 %nv, ptr %out, align 8
  ret i32 1
k_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %p_bl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %p_bl, align 8
  %p_br = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %p_br, align 8
  %lv_p = alloca i64, align 8
  %rv_p = alloca i64, align 8
  %rl = call i32 @gm_fold_int(ptr %ctx, ptr %bl, ptr %lv_p)
  %rr = call i32 @gm_fold_int(ptr %ctx, ptr %brn, ptr %rv_p)
  %okl = icmp ne i32 %rl, 0
  %okr = icmp ne i32 %rr, 0
  %oklr = and i1 %okl, %okr
  br i1 %oklr, label %k_bin_do, label %fail
k_bin_do:
  %lv = load i64, ptr %lv_p, align 8
  %rv = load i64, ptr %rv_p, align 8
  switch i32 %bo, label %fail [
    i32 11, label %fb_add
    i32 12, label %fb_sub
    i32 13, label %fb_mul
  ]
fb_add:
  %sa = add i64 %lv, %rv
  store i64 %sa, ptr %out, align 8
  ret i32 1
fb_sub:
  %ss = sub i64 %lv, %rv
  store i64 %ss, ptr %out, align 8
  ret i32 1
fb_mul:
  %sm = mul i64 %lv, %rv
  store i64 %sm, ptr %out, align 8
  ret i32 1
fail:
  ret i32 0
}

; =============================================================================
; Range & Literal Inference Pass (for Direct Bitset Sizing)
; =============================================================================
define internal void @gm_update_var_rng(ptr %ctx, i32 %vidx, i64 %lo, i64 %hi) {
entry:
  %ok1 = icmp sge i32 %vidx, 0
  %ok2 = icmp slt i32 %vidx, 16
  %ok3 = icmp sle i64 %lo, %hi
  %ok12 = and i1 %ok1, %ok2
  %ok = and i1 %ok12, %ok3
  br i1 %ok, label %do_upd, label %ret_blk
do_upd:
  %vi64 = sext i32 %vidx to i64
  %hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %vi64
  %h = load i32, ptr %hp, align 4
  %mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %vi64
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %vi64
  %had = icmp ne i32 %h, 0
  br i1 %had, label %merge, label %set_new
set_new:
  store i32 1, ptr %hp, align 4
  store i64 %lo, ptr %mp, align 8
  %diff0 = sub i64 %hi, %lo
  %span0 = add i64 %diff0, 1
  store i64 %span0, ptr %sp, align 8
  ret void
merge:
  %old_lo = load i64, ptr %mp, align 8
  %old_sp = load i64, ptr %sp, align 8
  %old_hi0 = add i64 %old_lo, %old_sp
  %old_hi = sub i64 %old_hi0, 1
  %lt_lo = icmp slt i64 %lo, %old_lo
  %new_lo = select i1 %lt_lo, i64 %lo, i64 %old_lo
  %gt_hi = icmp sgt i64 %hi, %old_hi
  %new_hi = select i1 %gt_hi, i64 %hi, i64 %old_hi
  store i64 %new_lo, ptr %mp, align 8
  %diff1 = sub i64 %new_hi, %new_lo
  %span1 = add i64 %diff1, 1
  store i64 %span1, ptr %sp, align 8
  ret void
ret_blk:
  ret void
}

; =============================================================================
; Flat-Record Slot Lookup & Detection
; =============================================================================
define internal i32 @gm_find_slot(ptr %ctx, i32 %var_sym, i32 %fld_sym) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %nv64
  br i1 %done, label %not_found, label %step
step:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %v = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %f = load i32, ptr %fp, align 4
  %eqv = icmp eq i32 %v, %var_sym
  %eqf = icmp eq i32 %f, %fld_sym
  %both = and i1 %eqv, %eqf
  br i1 %both, label %found, label %next
found:
  %i32v = trunc i64 %i to i32
  ret i32 %i32v
next:
  %ni = add i64 %i, 1
  br label %loop
not_found:
  ret i32 -1
}

define internal ptr @gm_resolve_rec_set(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 8
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret_null, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_rs = icmp eq i32 %k, 31
  br i1 %is_rs, label %ret_self, label %chk_id
ret_self:
  ret ptr %node
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %ret_null
do_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_id2, label %ret_null
do_id2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %do_id3, label %ret_null
do_id3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd = add i32 %depth, 1
  %res = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %ob, i32 %nd)
  ret ptr %res
ret_null:
  ret ptr null
}

; Scan AST for `var_sym \in RecSet` or `var_sym \in {c \in RecSet : P}`
define internal ptr @gm_find_var_rec_set(ptr %ctx, ptr %node, i32 %var_sym, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 12
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret_null, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_bin
do_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_id2, label %ret_null
do_id2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %do_id3, label %ret_null
do_id3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd = add i32 %depth, 1
  %r_op = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %ob, i32 %var_sym, i32 %nd)
  ret ptr %r_op
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_list
do_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %is_in = icmp eq i32 %bo, 18
  br i1 %is_in, label %do_in, label %rec_ch
do_in:
  %p_l = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %p_l, align 8
  %p_r = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %p_r, align 8
  %ln = icmp eq ptr %l, null
  %rn = icmp eq ptr %r, null
  %lrn = or i1 %ln, %rn
  br i1 %lrn, label %rec_ch, label %do_in2
do_in2:
  %lk = load i32, ptr %l, align 4
  %l_id = icmp eq i32 %lk, 4
  br i1 %l_id, label %do_in3, label %rec_ch
do_in3:
  %p_ls = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 1
  %ls = load i32, ptr %p_ls, align 4
  %eq_v = icmp eq i32 %ls, %var_sym
  br i1 %eq_v, label %do_in4, label %rec_ch
do_in4:
  %rk = load i32, ptr %r, align 4
  %is_sf = icmp eq i32 %rk, 24
  br i1 %is_sf, label %do_sf, label %do_rs
do_sf:
  %p_sfb = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %sfb = load ptr, ptr %p_sfb, align 8
  %sfb_nn = icmp ne ptr %sfb, null
  br i1 %sfb_nn, label %do_sf2, label %ret_null
do_sf2:
  %p_dom = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 5
  %dom = load ptr, ptr %p_dom, align 8
  %rs_sf = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %dom, i32 0)
  ret ptr %rs_sf
do_rs:
  %rs_d = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %r, i32 0)
  ret ptr %rs_d
chk_list:
  %is_and = icmp eq i32 %k, 12
  %is_or = icmp eq i32 %k, 13
  %is_l = or i1 %is_and, %is_or
  br i1 %is_l, label %do_list, label %rec_ch
do_list:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %nd2 = add i32 %depth, 1
  br label %lloop
lloop:
  %li = phi i64 [ 0, %do_list ], [ %nli, %lnext ]
  %ld = icmp sge i64 %li, %cnt
  br i1 %ld, label %ret_null, label %lstep
lstep:
  %lsp = getelementptr inbounds ptr, ptr %it, i64 %li
  %lnode = load ptr, ptr %lsp, align 8
  %lr = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %lnode, i32 %var_sym, i32 %nd2)
  %lfound = icmp ne ptr %lr, null
  br i1 %lfound, label %lret, label %lnext
lret:
  ret ptr %lr
lnext:
  %nli = add i64 %li, 1
  br label %lloop
rec_ch:
  %nd3 = add i32 %depth, 1
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %c0, i32 %var_sym, i32 %nd3)
  %f0 = icmp ne ptr %r0, null
  br i1 %f0, label %ret_r0, label %rec_c1
ret_r0:
  ret ptr %r0
rec_c1:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %r1 = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %c1, i32 %var_sym, i32 %nd3)
  ret ptr %r1
ret_null:
  ret ptr null
}

; Populate flattened slots (plain i32 vars + flattened record fields) into %GpuCtx
define internal i32 @gm_init_slots(ptr %ctx, ptr %init_node) {
entry:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %p_mnv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %mnv = load i32, ptr %p_mnv, align 4
  %mnv64 = sext i32 %mnv to i64
  %p_vsyms = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %vsyms = load ptr, ptr %p_vsyms, align 8
  %p_mops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %mops = load ptr, ptr %p_mops, align 8
  %p_nmops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %nmops = load i64, ptr %p_nmops, align 8
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  store i32 0, ptr %p_nv, align 4
  br label %vloop
vloop:
  %vi = phi i64 [ 0, %entry ], [ %nvi, %vnext ]
  %vdone = icmp sge i64 %vi, %mnv64
  br i1 %vdone, label %ok, label %vstep
vstep:
  %vsp = getelementptr inbounds i32, ptr %vsyms, i64 %vi
  %vsym = load i32, ptr %vsp, align 4
  ; Check init_node first, then all module ops (e.g. TypeInvariant)
  %rs0 = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %init_node, i32 %vsym, i32 0)
  %has_rs0 = icmp ne ptr %rs0, null
  br i1 %has_rs0, label %expand_rec, label %scan_ops
scan_ops:
  br label %oloop
oloop:
  %oi = phi i64 [ 0, %scan_ops ], [ %noi, %onext ]
  %odone = icmp sge i64 %oi, %nmops
  br i1 %odone, label %plain_var, label %ostep
ostep:
  %osp = getelementptr inbounds ptr, ptr %mops, i64 %oi
  %opn = load ptr, ptr %osp, align 8
  %p_ob = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %rso = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %ob, i32 %vsym, i32 0)
  %has_rso = icmp ne ptr %rso, null
  br i1 %has_rso, label %expand_rec, label %onext
onext:
  %noi = add i64 %oi, 1
  br label %oloop
plain_var:
  ; Check if this variable is a fixed-domain function (v \in [D -> C] or v = [x \in D |-> e])
  %fd_dlo = alloca i64, align 8
  %fd_dhi = alloca i64, align 8
  %fd_clo = alloca i64, align 8
  %fd_chi = alloca i64, align 8
  %fd_hc  = alloca i32, align 4
  %f_hit0 = call i32 @gm_find_var_func_dom(ptr %ctx, ptr %init_node, i32 %vsym, ptr %fd_dlo, ptr %fd_dhi, ptr %fd_clo, ptr %fd_chi, ptr %fd_hc, i32 0)
  %f_hc0 = load i32, ptr %fd_hc, align 4
  %f_got0 = icmp ne i32 %f_hit0, 0
  %f_hcb0 = icmp ne i32 %f_hc0, 0
  %f_full0 = and i1 %f_got0, %f_hcb0
  br i1 %f_full0, label %expand_func, label %scan_fops
scan_fops:
  br label %foloop
foloop:
  %foi = phi i64 [ 0, %scan_fops ], [ %nfoi, %fonext ]
  %fodone = icmp sge i64 %foi, %nmops
  br i1 %fodone, label %chk_f_fallback, label %fostep
fostep:
  %fosp = getelementptr inbounds ptr, ptr %mops, i64 %foi
  %fopn = load ptr, ptr %fosp, align 8
  %p_fob = getelementptr inbounds %AstNode, ptr %fopn, i32 0, i32 5
  %fob = load ptr, ptr %p_fob, align 8
  %f_hito = call i32 @gm_find_var_func_dom(ptr %ctx, ptr %fob, i32 %vsym, ptr %fd_dlo, ptr %fd_dhi, ptr %fd_clo, ptr %fd_chi, ptr %fd_hc, i32 0)
  %f_hco = load i32, ptr %fd_hc, align 4
  %f_goto = icmp ne i32 %f_hito, 0
  %f_hcbo = icmp ne i32 %f_hco, 0
  %f_fullo = and i1 %f_goto, %f_hcbo
  br i1 %f_fullo, label %expand_func, label %fonext
fonext:
  %nfoi = add i64 %foi, 1
  br label %foloop
chk_f_fallback:
  br i1 %f_got0, label %expand_func, label %do_plain_var
expand_func:
  %ef_dlo = load i64, ptr %fd_dlo, align 8
  %ef_dhi = load i64, ptr %fd_dhi, align 8
  %ef_hc  = load i32, ptr %fd_hc, align 4
  %ef_clo = load i64, ptr %fd_clo, align 8
  %ef_chi = load i64, ptr %fd_chi, align 8
  %ef_diff = sub i64 %ef_dhi, %ef_dlo
  %ef_len = add i64 %ef_diff, 1
  %ef_ok1 = icmp sgt i64 %ef_len, 0
  %ef_ok2 = icmp sle i64 %ef_len, 16
  %ef_ok = and i1 %ef_ok1, %ef_ok2
  br i1 %ef_ok, label %ef_loop, label %fail
ef_loop:
  %efk = phi i64 [ 0, %expand_func ], [ %nefk, %ef_next ]
  %efd = icmp sge i64 %efk, %ef_len
  br i1 %efd, label %vnext, label %ef_step
ef_step:
  %ef_cur = load i32, ptr %p_nv, align 4
  %ef_fits = icmp slt i32 %ef_cur, 16
  br i1 %ef_fits, label %ef_put, label %fail
ef_put:
  %efc64 = sext i32 %ef_cur to i64
  %ef_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %efc64
  store i32 %vsym, ptr %ef_vp, align 4
  %efk32 = trunc i64 %efk to i32
  %ef_neg1 = add i32 %efk32, 1
  %ef_tag = sub i32 0, %ef_neg1
  %ef_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %efc64
  store i32 %ef_tag, ptr %ef_fp, align 4
  %ef_dp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %efc64
  store i64 %ef_dlo, ptr %ef_dp, align 8
  %ef_hasc = icmp ne i32 %ef_hc, 0
  br i1 %ef_hasc, label %ef_setrng, label %ef_adv
ef_setrng:
  call void @gm_update_var_rng(ptr %ctx, i32 %ef_cur, i64 %ef_clo, i64 %ef_chi)
  br label %ef_adv
ef_adv:
  %ef_ns = add i32 %ef_cur, 1
  store i32 %ef_ns, ptr %p_nv, align 4
  br label %ef_next
ef_next:
  %nefk = add i64 %efk, 1
  br label %ef_loop
do_plain_var:
  %cur_s = load i32, ptr %p_nv, align 4
  %fits_p = icmp slt i32 %cur_s, 16
  br i1 %fits_p, label %add_plain, label %fail
add_plain:
  %cs64 = sext i32 %cur_s to i64
  %svp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %cs64
  store i32 %vsym, ptr %svp, align 4
  %sfp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %cs64
  store i32 0, ptr %sfp, align 4
  %ns1 = add i32 %cur_s, 1
  store i32 %ns1, ptr %p_nv, align 4
  br label %vnext
expand_rec:
  %rs = phi ptr [ %rs0, %vstep ], [ %rso, %ostep ]
  %p_fi = getelementptr inbounds %AstNode, ptr %rs, i32 0, i32 8
  %fi = load ptr, ptr %p_fi, align 8
  %p_fc = getelementptr inbounds %AstNode, ptr %rs, i32 0, i32 9
  %fc = load i64, ptr %p_fc, align 8
  %fc_ok = icmp sgt i64 %fc, 0
  br i1 %fc_ok, label %floop, label %fail
floop:
  %fj = phi i64 [ 0, %expand_rec ], [ %nfj, %fnext ]
  %fdone = icmp sge i64 %fj, %fc
  br i1 %fdone, label %vnext, label %fstep
fstep:
  %cur_sf = load i32, ptr %p_nv, align 4
  %fits_f = icmp slt i32 %cur_sf, 16
  br i1 %fits_f, label %fstep2, label %fail
fstep2:
  %fslot = getelementptr inbounds ptr, ptr %fi, i64 %fj
  %fnode = load ptr, ptr %fslot, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %p_fdom = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %fdom = load ptr, ptr %p_fdom, align 8
  ; Verify field domain is foldable lo..hi
  %fdk = load i32, ptr %fdom, align 4
  %fd_bin = icmp eq i32 %fdk, 11
  br i1 %fd_bin, label %fstep3, label %fail
fstep3:
  %p_fdbo = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 1
  %fdbo = load i32, ptr %p_fdbo, align 4
  %fd_dd = icmp eq i32 %fdbo, 17
  br i1 %fd_dd, label %fstep4, label %fail
fstep4:
  %p_flo = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 5
  %flo = load ptr, ptr %p_flo, align 8
  %p_fhi = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 6
  %fhi = load ptr, ptr %p_fhi, align 8
  %flo_p = alloca i64, align 8
  %fhi_p = alloca i64, align 8
  %fok1 = call i32 @gm_fold_int(ptr %ctx, ptr %flo, ptr %flo_p)
  %fok2 = call i32 @gm_fold_int(ptr %ctx, ptr %fhi, ptr %fhi_p)
  %fok12 = and i32 %fok1, %fok2
  %fok_b = icmp ne i32 %fok12, 0
  br i1 %fok_b, label %fstep5, label %fail
fstep5:
  %csf64 = sext i32 %cur_sf to i64
  %svpf = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %csf64
  store i32 %vsym, ptr %svpf, align 4
  %sfpf = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %csf64
  store i32 %fsym, ptr %sfpf, align 4
  %flv = load i64, ptr %flo_p, align 8
  %fhv = load i64, ptr %fhi_p, align 8
  call void @gm_update_var_rng(ptr %ctx, i32 %cur_sf, i64 %flv, i64 %fhv)
  %ns2 = add i32 %cur_sf, 1
  store i32 %ns2, ptr %p_nv, align 4
  br label %fnext
fnext:
  %nfj = add i64 %fj, 1
  br label %floop
vnext:
  %nvi = add i64 %vi, 1
  br label %vloop
ok:
  ret i32 0
fail:
  ret i32 -1
}

define internal void @gm_scan_ranges(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 24
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret_blk, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_int = icmp eq i32 %k, 1
  br i1 %is_int, label %rec_lit, label %chk_id
rec_lit:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  %p_ml = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 14
  %ml = load i64, ptr %p_ml, align 8
  %gt = icmp sgt i64 %iv, %ml
  br i1 %gt, label %upd_ml, label %ret_blk
upd_ml:
  store i64 %iv, ptr %p_ml, align 8
  ret void
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %scan_id_op, label %chk_bin
scan_id_op:
  %p_is = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %is = load i32, ptr %p_is, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %is)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %scan_id_op2, label %ret_blk
scan_id_op2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %scan_id_op3, label %ret_blk
scan_id_op3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd = add i32 %depth, 1
  call void @gm_scan_ranges(ptr %ctx, ptr %ob, i32 %nd)
  ret void
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %chk_in, label %recurse_ch
chk_in:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %is_in = icmp eq i32 %bo, 18
  br i1 %is_in, label %chk_in_var, label %recurse_ch
chk_in_var:
  %p_l = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %p_l, align 8
  %p_r = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %p_r, align 8
  %ln = icmp eq ptr %l, null
  %rn = icmp eq ptr %r, null
  %lrn = or i1 %ln, %rn
  br i1 %lrn, label %recurse_ch, label %chk_in_v2
chk_in_v2:
  %lk = load i32, ptr %l, align 4
  %l_is_pr = icmp eq i32 %lk, 5
  br i1 %l_is_pr, label %unwrap_pr, label %chk_l_id
unwrap_pr:
  %p_lc0 = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 5
  %lc0 = load ptr, ptr %p_lc0, align 8
  br label %chk_l_id
chk_l_id:
  %vn = phi ptr [ %l, %chk_in_v2 ], [ %lc0, %unwrap_pr ]
  %vnn = icmp eq ptr %vn, null
  br i1 %vnn, label %recurse_ch, label %chk_l_id2
chk_l_id2:
  %vnk = load i32, ptr %vn, align 4
  %is_vid = icmp eq i32 %vnk, 4
  br i1 %is_vid, label %chk_r_dotdot, label %recurse_ch
chk_r_dotdot:
  %p_vs = getelementptr inbounds %AstNode, ptr %vn, i32 0, i32 1
  %vs = load i32, ptr %p_vs, align 4
  %vidx = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 0)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %fold_dd2, label %recurse_ch
fold_dd2:
  %lo_p = alloca i64, align 8
  %hi_p = alloca i64, align 8
  %r_dom = call i32 @gm_resolve_dom(ptr %ctx, ptr %r, ptr %lo_p, ptr %hi_p, i32 0)
  %ok_ddb = icmp ne i32 %r_dom, 0
  br i1 %ok_ddb, label %save_dd, label %recurse_ch
save_dd:
  %lo_v = load i64, ptr %lo_p, align 8
  %hi_v = load i64, ptr %hi_p, align 8
  call void @gm_update_var_rng(ptr %ctx, i32 %vidx, i64 %lo_v, i64 %hi_v)
  br label %recurse_ch
recurse_ch:
  %nd2 = add i32 %depth, 1
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %c0, i32 %nd2)
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %c1, i32 %nd2)
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %c2, i32 %nd2)
  %p_items = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %items = load ptr, ptr %p_items, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_it = icmp ne ptr %items, null
  %pos_c = icmp sgt i64 %cnt, 0
  %do_it = and i1 %has_it, %pos_c
  %k_has_ptrs = icmp eq i32 %k, 12
  %k_or = icmp eq i32 %k, 13
  %k_12 = or i1 %k_has_ptrs, %k_or
  %run_it = and i1 %do_it, %k_12
  br i1 %run_it, label %it_loop, label %ret_blk
it_loop:
  %ii = phi i64 [ 0, %recurse_ch ], [ %nii, %it_step ]
  %idone = icmp sge i64 %ii, %cnt
  br i1 %idone, label %ret_blk, label %it_step
it_step:
  %islot = getelementptr inbounds ptr, ptr %items, i64 %ii
  %in = load ptr, ptr %islot, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %in, i32 %nd2)
  %nii = add i64 %ii, 1
  br label %it_loop
ret_blk:
  ret void
}

; =============================================================================
; MLIR Expression Lowering: i32 (integers) & i1 (booleans)
; Returns SSA reg ID (>= 0), or -1 if unsupported (triggers clean CPU fallback).
; =============================================================================
define internal i32 @gm_bind_call_args(ptr %ctx, ptr %call_node, i32 %use_next, ptr %out_body, ptr %out_old_nl) {
entry:
  %p_cs = getelementptr inbounds %AstNode, ptr %call_node, i32 0, i32 1
  %cs = load i32, ptr %p_cs, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %cs)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %chk_arity, label %fail
chk_arity:
  %p_ca = getelementptr inbounds %AstNode, ptr %call_node, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %call_node, i32 0, i32 9
  %ac = load i64, ptr %p_ac, align 8
  %p_ps = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 8
  %ps = load ptr, ptr %p_ps, align 8
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %eq_a = icmp eq i64 %ac, %np
  %le_8 = icmp sle i64 %ac, 8
  %ok_a = and i1 %eq_a, %le_8
  br i1 %ok_a, label %chk_loc, label %fail
chk_loc:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %old_nl = load i32, ptr %p_nl, align 4
  %old_nl64 = sext i32 %old_nl to i64
  %tot_nl = add i64 %old_nl64, %ac
  %fits = icmp sle i64 %tot_nl, 16
  br i1 %fits, label %eval_args, label %fail
eval_args:
  %aregs = alloca [8 x i64], align 8
  br label %ea_loop
ea_loop:
  %ei = phi i64 [ 0, %eval_args ], [ %nei, %ea_ok ]
  %ed = icmp sge i64 %ei, %ac
  br i1 %ed, label %push_loop, label %ea_step
ea_step:
  %asp = getelementptr inbounds ptr, ptr %ca, i64 %ei
  %anode = load ptr, ptr %asp, align 8
  %areg = call i64 @gm_emit_i32(ptr %ctx, ptr %anode, i32 %use_next)
  %aok = icmp sge i64 %areg, 0
  br i1 %aok, label %ea_ok, label %fail
ea_ok:
  %arp = getelementptr inbounds [8 x i64], ptr %aregs, i64 0, i64 %ei
  store i64 %areg, ptr %arp, align 8
  %nei = add i64 %ei, 1
  br label %ea_loop
push_loop:
  %pi = phi i64 [ 0, %ea_loop ], [ %npi, %push_step ]
  %pd = icmp sge i64 %pi, %ac
  br i1 %pd, label %done, label %push_step
push_step:
  %slot = add i64 %old_nl64, %pi
  %psp = getelementptr inbounds i32, ptr %ps, i64 %pi
  %psym = load i32, ptr %psp, align 4
  %lnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %slot
  store i32 %psym, ptr %lnp, align 4
  %arp2 = getelementptr inbounds [8 x i64], ptr %aregs, i64 0, i64 %pi
  %arv = load i64, ptr %arp2, align 8
  %lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %slot
  store i64 %arv, ptr %lrp, align 8
  %npi = add i64 %pi, 1
  br label %push_loop
done:
  %new_nl32 = trunc i64 %tot_nl to i32
  store i32 %new_nl32, ptr %p_nl, align 4
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  store ptr %ob, ptr %out_body, align 8
  store i32 %old_nl, ptr %out_old_nl, align 4
  ret i32 0
fail:
  ret i32 -1
}

define internal i64 @gm_emit_i32(ptr %ctx, ptr %node, i32 %use_next) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %fail [
    i32 1,  label %k_int
    i32 2,  label %k_bool
    i32 3,  label %k_str
    i32 4,  label %k_ident
    i32 5,  label %k_prime
    i32 6,  label %k_at
    i32 7,  label %k_str
    i32 10, label %k_un
    i32 11, label %k_bin
    i32 14, label %k_if
    i32 33, label %k_field
    i32 36, label %k_fapp
    i32 40, label %k_call
  ]

k_bool:
  %p_bv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %p_bv, align 8
  %rbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %bv)
  ret i64 %rbv

k_str:
  %p_ssym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ssym = load i32, ptr %p_ssym, align 4
  %seid = call i64 @gm_intern_enum(ptr %ctx, i32 %ssym)
  %se_ok = icmp sge i64 %seid, 0
  br i1 %se_ok, label %k_str_ok, label %fail
k_str_ok:
  %rsv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %seid)
  ret i64 %rsv

k_fapp:
  ; Flattened fixed-domain function application: f[idx] -> branch-free arith.select mux
  %p_fa0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fa0 = load ptr, ptr %p_fa0, align 8
  %p_fai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fai = load ptr, ptr %p_fai, align 8
  %p_fac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %fac = load i64, ptr %p_fac, align 8
  %fa_ok1 = icmp ne ptr %fa0, null
  %fa_ok2 = icmp eq i64 %fac, 1
  %fa_ok = and i1 %fa_ok1, %fa_ok2
  br i1 %fa_ok, label %kfa_chk, label %fail
kfa_chk:
  %fak = load i32, ptr %fa0, align 4
  %fa_pr = icmp eq i32 %fak, 5
  br i1 %fa_pr, label %kfa_unw, label %kfa_id
kfa_unw:
  %p_fapc = getelementptr inbounds %AstNode, ptr %fa0, i32 0, i32 5
  %fapc = load ptr, ptr %p_fapc, align 8
  br label %kfa_id
kfa_id:
  %fabase = phi ptr [ %fa0, %kfa_chk ], [ %fapc, %kfa_unw ]
  %fa_un = phi i32 [ %use_next, %kfa_chk ], [ 1, %kfa_unw ]
  %fabk = load i32, ptr %fabase, align 4
  %fab_id = icmp eq i32 %fabk, 4
  br i1 %fab_id, label %kfa_arg, label %fail
kfa_arg:
  %p_fas = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 1
  %fas = load i32, ptr %p_fas, align 4
  %fa_argn = load ptr, ptr %fai, align 8
  %r_fidx = call i64 @gm_emit_i32(ptr %ctx, ptr %fa_argn, i32 %use_next)
  %ok_fidx = icmp sge i64 %r_fidx, 0
  br i1 %ok_fidx, label %kfa_mux_init, label %fail
kfa_mux_init:
  %p_fanv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv = load i32, ptr %p_fanv, align 4
  %fanv64 = sext i32 %fanv to i64
  %fa_unb = icmp ne i32 %fa_un, 0
  %p_faem = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %faem = load i32, ptr %p_faem, align 4
  %fa_initm = icmp eq i32 %faem, 0
  br label %kfa_loop
kfa_loop:
  %fki = phi i64 [ 0, %kfa_mux_init ], [ %nfki, %kfa_next ]
  %fa_acc = phi i64 [ -1, %kfa_mux_init ], [ %nfa_acc, %kfa_next ]
  %fkd = icmp sge i64 %fki, %fanv64
  br i1 %fkd, label %kfa_done, label %kfa_step
kfa_step:
  %fa_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fki
  %fa_vs = load i32, ptr %fa_vp, align 4
  %fa_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %fki
  %fa_fs = load i32, ptr %fa_fp, align 4
  %fa_vm = icmp eq i32 %fa_vs, %fas
  %fa_fn = icmp slt i32 %fa_fs, 0
  %fa_hit = and i1 %fa_vm, %fa_fn
  br i1 %fa_hit, label %kfa_rd, label %kfa_next
kfa_rd:
  %fa_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fki
  %fa_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fki
  %fa_nr = load i64, ptr %fa_nrp, align 8
  %fa_cr = load i64, ptr %fa_crp, align 8
  %fa_use_n = or i1 %fa_unb, %fa_initm
  %fa_v = select i1 %fa_use_n, i64 %fa_nr, i64 %fa_cr
  %fa_vok = icmp sge i64 %fa_v, 0
  br i1 %fa_vok, label %kfa_sel, label %fail
kfa_sel:
  %fa_first = icmp slt i64 %fa_acc, 0
  br i1 %fa_first, label %kfa_next, label %kfa_mux
kfa_mux:
  %fa_neg = sub i32 0, %fa_fs
  %fa_k32 = sub i32 %fa_neg, 1
  %fa_k64 = sext i32 %fa_k32 to i64
  %fa_dlop = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %fki
  %fa_dlo = load i64, ptr %fa_dlop, align 8
  %fa_dv = add i64 %fa_dlo, %fa_k64
  %r_fdv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fa_dv)
  %r_feq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_fidx, i64 %r_fdv, ptr @.g_t_i32)
  %r_fsel = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_fsel)
  call void @gm_put_str(ptr %ctx, ptr @.g_op_sel)
  call void @gm_put_reg(ptr %ctx, i64 %r_feq)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %fa_v)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %fa_acc)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_i32)
  br label %kfa_next
kfa_next:
  %nfa_acc = phi i64 [ %fa_acc, %kfa_step ], [ %fa_v, %kfa_sel ], [ %r_fsel, %kfa_mux ]
  %nfki = add i64 %fki, 1
  br label %kfa_loop
kfa_done:
  %fa_res_ok = icmp sge i64 %fa_acc, 0
  br i1 %fa_res_ok, label %kfa_ret, label %fail
kfa_ret:
  ret i64 %fa_acc

k_at:
  %p_at = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  %at_r = load i64, ptr %p_at, align 8
  ret i64 %at_r

k_field:
  %p_fc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fc0 = load ptr, ptr %p_fc0, align 8
  %p_fs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %fs = load i32, ptr %p_fs, align 4
  %f_nn = icmp ne ptr %fc0, null
  br i1 %f_nn, label %kf_chk, label %fail
kf_chk:
  %fk = load i32, ptr %fc0, align 4
  %f_pr = icmp eq i32 %fk, 5
  br i1 %f_pr, label %kf_unw, label %kf_id
kf_unw:
  %p_fpc = getelementptr inbounds %AstNode, ptr %fc0, i32 0, i32 5
  %fpc = load ptr, ptr %p_fpc, align 8
  br label %kf_id
kf_id:
  %fbase = phi ptr [ %fc0, %kf_chk ], [ %fpc, %kf_unw ]
  %f_un = phi i32 [ %use_next, %kf_chk ], [ 1, %kf_unw ]
  %fbk = load i32, ptr %fbase, align 4
  %fb_id = icmp eq i32 %fbk, 4
  br i1 %fb_id, label %kf_sym, label %fail
kf_sym:
  %p_fbs = getelementptr inbounds %AstNode, ptr %fbase, i32 0, i32 1
  %fbs0 = load i32, ptr %p_fbs, align 4
  %p_ras = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 28
  %ras = load i32, ptr %p_ras, align 4
  %is_al = icmp eq i32 %fbs0, %ras
  %has_al = icmp ne i32 %ras, 0
  %use_al = and i1 %is_al, %has_al
  %p_rav = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 29
  %rav = load i32, ptr %p_rav, align 4
  %fbs = select i1 %use_al, i32 %rav, i32 %fbs0
  %fslot = call i32 @gm_find_slot(ptr %ctx, i32 %fbs, i32 %fs)
  %fok = icmp sge i32 %fslot, 0
  br i1 %fok, label %kf_rd, label %fail
kf_rd:
  %fs64 = sext i32 %fslot to i64
  %f_unb = icmp ne i32 %f_un, 0
  br i1 %f_unb, label %kf_nxt, label %kf_cur
kf_nxt:
  %fnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fs64
  %fnr = load i64, ptr %fnrp, align 8
  %fhn = icmp sge i64 %fnr, 0
  br i1 %fhn, label %kf_rn, label %fail
kf_rn:
  ret i64 %fnr
kf_cur:
  %fcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fs64
  %fcr = load i64, ptr %fcrp, align 8
  %fhc = icmp sge i64 %fcr, 0
  br i1 %fhc, label %kf_rc, label %fail
kf_rc:
  ret i64 %fcr

k_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  %ri = call i64 @gm_emit_const_i32(ptr %ctx, i64 %iv)
  ret i64 %ri

k_prime:
  %p_pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0 = load ptr, ptr %p_pc0, align 8
  %rp = call i64 @gm_emit_i32(ptr %ctx, ptr %pc0, i32 1)
  ret i64 %rp

k_ident:
  %p_sym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  ; 1. Local bound variable (e.g. \E x \in lo..hi)
  %lreg = call i64 @gm_find_local(ptr %ctx, i32 %sym)
  %has_l = icmp sge i64 %lreg, 0
  br i1 %has_l, label %ret_lreg, label %chk_var
ret_lreg:
  ret i64 %lreg

chk_var:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %vi = call i32 @gm_find_slot(ptr %ctx, i32 %sym, i32 0)
  %is_v = icmp sge i32 %vi, 0
  br i1 %is_v, label %read_var, label %chk_const
read_var:
  %vi64 = sext i32 %vi to i64
  %use_n = icmp ne i32 %use_next, 0
  br i1 %use_n, label %read_nxt, label %read_cur
read_nxt:
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %vi64
  %nreg = load i64, ptr %nrp, align 8
  %has_nr = icmp sge i64 %nreg, 0
  br i1 %has_nr, label %ret_nr, label %fail
ret_nr:
  ret i64 %nreg
read_cur:
  %crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %vi64
  %creg = load i64, ptr %crp, align 8
  %has_cr = icmp sge i64 %creg, 0
  br i1 %has_cr, label %ret_cr, label %read_cur_init
read_cur_init:
  %p_em_rc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %em_rc = load i32, ptr %p_em_rc, align 4
  %is_init_rc = icmp eq i32 %em_rc, 0
  br i1 %is_init_rc, label %read_nxt, label %fail
ret_cr:
  ret i64 %creg

chk_const:
  %cv_p = alloca i64, align 8
  %fc = call i32 @gm_find_const(ptr %ctx, i32 %sym, ptr %cv_p)
  %hc = icmp ne i32 %fc, 0
  br i1 %hc, label %emit_cv, label %chk_op0
emit_cv:
  %cv = load i64, ptr %cv_p, align 8
  %rc = call i64 @gm_emit_const_i32(ptr %ctx, i64 %cv)
  ret i64 %rc

chk_op0:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %chk_op0_np, label %chk_enum
chk_enum:
  %eid_k = call i64 @gm_find_enum(ptr %ctx, i32 %sym)
  %he_k = icmp sge i64 %eid_k, 0
  br i1 %he_k, label %ret_enum_k, label %fail
ret_enum_k:
  %re_k = call i64 @gm_emit_const_i32(ptr %ctx, i64 %eid_k)
  ret i64 %re_k
chk_op0_np:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %eval_op0, label %fail
eval_op0:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i64 @gm_emit_i32(ptr %ctx, ptr %ob, i32 %use_next)
  ret i64 %ro

k_un:
  %p_uo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uo = load i32, ptr %p_uo, align 4
  %is_neg = icmp eq i32 %uo, 2
  br i1 %is_neg, label %do_neg, label %chk_un_not
chk_un_not:
  %is_unot = icmp eq i32 %uo, 1
  br i1 %is_unot, label %do_unot, label %fail
do_unot:
  %p_un0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %un0 = load ptr, ptr %p_un0, align 8
  %rv_un = call i64 @gm_emit_i32(ptr %ctx, ptr %un0, i32 %use_next)
  %ok_un = icmp sge i64 %rv_un, 0
  br i1 %ok_un, label %do_unot2, label %fail
do_unot2:
  %r_u1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_unr = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %rv_un, i64 %r_u1, ptr @.g_t_i32)
  ret i64 %r_unr
do_neg:
  %p_uc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %rv0 = call i64 @gm_emit_i32(ptr %ctx, ptr %uc0, i32 %use_next)
  %ok0 = icmp sge i64 %rv0, 0
  br i1 %ok0, label %do_neg2, label %fail
do_neg2:
  %rz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %rn = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %rz, i64 %rv0, ptr @.g_t_i32)
  ret i64 %rn

k_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %p_bl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %p_bl, align 8
  %p_br = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %p_br, align 8
  %rl = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %okl = icmp sge i64 %rl, 0
  br i1 %okl, label %k_bin_r, label %fail
k_bin_r:
  %rr = call i64 @gm_emit_i32(ptr %ctx, ptr %brn, i32 %use_next)
  %okr = icmp sge i64 %rr, 0
  br i1 %okr, label %k_bin_sw, label %fail
k_bin_sw:
  switch i32 %bo, label %fail [
    i32 11, label %b_add
    i32 12, label %b_sub
    i32 13, label %b_mul
    i32 14, label %b_div
    i32 15, label %b_mod
  ]
b_add:
  %ra = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %rl, i64 %rr, ptr @.g_t_i32)
  ret i64 %ra
b_sub:
  %rs = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %rl, i64 %rr, ptr @.g_t_i32)
  ret i64 %rs
b_mul:
  %rm = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %rl, i64 %rr, ptr @.g_t_i32)
  ret i64 %rm
b_div:
  %rd = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_div, i64 %rl, i64 %rr, ptr @.g_t_i32)
  ret i64 %rd
b_mod:
  %rq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_rem, i64 %rl, i64 %rr, ptr @.g_t_i32)
  ret i64 %rq

k_if:
  %p_ic = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ic = load ptr, ptr %p_ic, align 8
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it = load ptr, ptr %p_it, align 8
  %p_ie = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie = load ptr, ptr %p_ie, align 8
  %rcnd = call i64 @gm_emit_i1(ptr %ctx, ptr %ic, i32 %use_next)
  %okc = icmp sge i64 %rcnd, 0
  br i1 %okc, label %k_if_t, label %fail
k_if_t:
  %rt = call i64 @gm_emit_i32(ptr %ctx, ptr %it, i32 %use_next)
  %okt = icmp sge i64 %rt, 0
  br i1 %okt, label %k_if_e, label %fail
k_if_e:
  %re = call i64 @gm_emit_i32(ptr %ctx, ptr %ie, i32 %use_next)
  %oke = icmp sge i64 %re, 0
  br i1 %oke, label %k_if_sel, label %fail
k_if_sel:
  %rsel = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %rsel)
  call void @gm_put_str(ptr %ctx, ptr @.g_op_sel)
  call void @gm_put_reg(ptr %ctx, i64 %rcnd)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %rt)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %re)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_i32)
  ret i64 %rsel

k_call:
  %cb_p = alloca ptr, align 8
  %onl_p = alloca i32, align 4
  %br_c = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 %use_next, ptr %cb_p, ptr %onl_p)
  %ok_bc = icmp eq i32 %br_c, 0
  br i1 %ok_bc, label %k_call_go, label %fail
k_call_go:
  %cb = load ptr, ptr %cb_p, align 8
  %onl = load i32, ptr %onl_p, align 4
  %rc_res = call i64 @gm_emit_i32(ptr %ctx, ptr %cb, i32 %use_next)
  %p_nl_c = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  store i32 %onl, ptr %p_nl_c, align 4
  ret i64 %rc_res

fail:
  call void @gm_record_fail(ptr %node)
  ret i64 -1
}

; Unroll bounded \A / \E over finite domains (|S| <= 16) into straight-line i1 SSA
; Supports multi-var AST_BOUND (e.g. \A rm1, rm2 \in RM : P)
define internal i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %bidx, i64 %vidx, i64 %bcnt, ptr %body, i32 %use_next) {
entry:
  %bdone = icmp sge i64 %bidx, %bcnt
  br i1 %bdone, label %eval_body, label %do_bound
eval_body:
  %rb = call i64 @gm_emit_i1(ptr %ctx, ptr %body, i32 %use_next)
  ret i64 %rb
do_bound:
  %bsp = getelementptr inbounds ptr, ptr %bounds, i64 %bidx
  %bn = load ptr, ptr %bsp, align 8
  %p_bc = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 9
  %bvc = load i64, ptr %p_bc, align 8
  %has_multi = icmp sgt i64 %bvc, 0
  br i1 %has_multi, label %get_mv, label %get_sv
get_mv:
  %p_bi = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 8
  %bi = load ptr, ptr %p_bi, align 8
  %bsp_m = getelementptr inbounds i32, ptr %bi, i64 %vidx
  %vsym_m = load i32, ptr %bsp_m, align 4
  %nvidx_m = add i64 %vidx, 1
  %mv_end = icmp sge i64 %nvidx_m, %bvc
  %nbidx_m = select i1 %mv_end, i64 %bidx, i64 %bidx
  %nbidx_m2 = add i64 %bidx, 1
  %next_b_m = select i1 %mv_end, i64 %nbidx_m2, i64 %bidx
  %next_v_m = select i1 %mv_end, i64 0, i64 %nvidx_m
  br label %res_dom
get_sv:
  %p_vs_s = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 1
  %vsym_s = load i32, ptr %p_vs_s, align 4
  %next_b_s = add i64 %bidx, 1
  br label %res_dom
res_dom:
  %vsym = phi i32 [ %vsym_m, %get_mv ], [ %vsym_s, %get_sv ]
  %next_b = phi i64 [ %next_b_m, %get_mv ], [ %next_b_s, %get_sv ]
  %next_v = phi i64 [ %next_v_m, %get_mv ], [ 0, %get_sv ]
  %p_dom = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 5
  %dom = load ptr, ptr %p_dom, align 8
  %dlo_p = alloca i64, align 8
  %dhi_p = alloca i64, align 8
  %dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %dom, ptr %dlo_p, ptr %dhi_p, i32 0)
  %dok_b = icmp ne i32 %dok, 0
  br i1 %dok_b, label %chk_card, label %fail
chk_card:
  %dlo = load i64, ptr %dlo_p, align 8
  %dhi = load i64, ptr %dhi_p, align 8
  %ddiff = sub i64 %dhi, %dlo
  %dlen = add i64 %ddiff, 1
  %c_ok1 = icmp sge i64 %dlen, 0
  %c_ok2 = icmp sle i64 %dlen, 16
  %c_ok = and i1 %c_ok1, %c_ok2
  br i1 %c_ok, label %chk_loc, label %fail
chk_loc:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %nl_ok = icmp slt i32 %nl, 16
  br i1 %nl_ok, label %init_acc, label %fail
init_acc:
  %is_fa = icmp ne i32 %is_forall, 0
  %init_b = select i1 %is_fa, i64 1, i64 0
  %r_acc0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 %init_b)
  %comb_op = select i1 %is_fa, ptr @.g_op_and, ptr @.g_op_or
  %nl64 = sext i32 %nl to i64
  %nl1 = add i32 %nl, 1
  br label %qloop
qloop:
  %qv = phi i64 [ %dlo, %init_acc ], [ %nqv, %qnext ]
  %r_acc = phi i64 [ %r_acc0, %init_acc ], [ %r_acc2, %qnext ]
  %qdone = icmp sgt i64 %qv, %dhi
  br i1 %qdone, label %qret, label %qstep
qstep:
  %r_qv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qv)
  %lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %nl64
  store i32 %vsym, ptr %lsp, align 4
  %lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %nl64
  store i64 %r_qv, ptr %lrp, align 8
  store i32 %nl1, ptr %p_nl, align 4
  %r_sub = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %next_b, i64 %next_v, i64 %bcnt, ptr %body, i32 %use_next)
  store i32 %nl, ptr %p_nl, align 4
  %sub_ok = icmp sge i64 %r_sub, 0
  br i1 %sub_ok, label %qnext, label %fail
qnext:
  %r_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr %comb_op, i64 %r_acc, i64 %r_sub, ptr @.g_t_i1)
  %nqv = add i64 %qv, 1
  br label %qloop
qret:
  ret i64 %r_acc
fail:
  ret i64 -1
}

; Helper: emit fixed-domain function equality f = [x \in D |-> body], [x \in D |-> body] = f, or f = g.
; Returns >= 0 (i1 reg) if handled, -2 if not a function comparison, -1 on error.
define internal i64 @gm_emit_func_eq(ptr %ctx, ptr %bl, ptr %brn, i32 %use_next, i1 %is_ne) {
entry:
  %lk = load i32, ptr %bl, align 4
  %rk = load i32, ptr %brn, align 4
  %r_fdef = icmp eq i32 %rk, 34
  %l_fdef = icmp eq i32 %lk, 34
  br i1 %r_fdef, label %try_var_fdef, label %chk_rev
chk_rev:
  br i1 %l_fdef, label %try_fdef_var, label %chk_var_var
try_var_fdef:
  br label %do_fdef
try_fdef_var:
  br label %do_fdef
do_fdef:
  %vn0 = phi ptr [ %bl, %try_var_fdef ], [ %brn, %try_fdef_var ]
  %fn0 = phi ptr [ %brn, %try_var_fdef ], [ %bl, %try_fdef_var ]
  %vk0 = load i32, ptr %vn0, align 4
  %v_pr = icmp eq i32 %vk0, 5
  br i1 %v_pr, label %v_unw, label %v_chk_id
v_unw:
  %p_vc = getelementptr inbounds %AstNode, ptr %vn0, i32 0, i32 5
  %vc = load ptr, ptr %p_vc, align 8
  br label %v_chk_id
v_chk_id:
  %vn = phi ptr [ %vn0, %do_fdef ], [ %vc, %v_unw ]
  %v_un = phi i32 [ %use_next, %do_fdef ], [ 1, %v_unw ]
  %vk = load i32, ptr %vn, align 4
  %is_id = icmp eq i32 %vk, 4
  br i1 %is_id, label %v_sym, label %not_fn
v_sym:
  %p_vs = getelementptr inbounds %AstNode, ptr %vn, i32 0, i32 1
  %vs = load i32, ptr %p_vs, align 4
  %p_fbi = getelementptr inbounds %AstNode, ptr %fn0, i32 0, i32 8
  %fbi = load ptr, ptr %p_fbi, align 8
  %p_fbc = getelementptr inbounds %AstNode, ptr %fn0, i32 0, i32 9
  %fbc = load i64, ptr %p_fbc, align 8
  %fb_ok = icmp eq i64 %fbc, 1
  br i1 %fb_ok, label %fd_prep, label %err
fd_prep:
  %fb0 = load ptr, ptr %fbi, align 8
  %p_fbs = getelementptr inbounds %AstNode, ptr %fb0, i32 0, i32 1
  %fbs = load i32, ptr %p_fbs, align 4
  %p_fbody = getelementptr inbounds %AstNode, ptr %fn0, i32 0, i32 5
  %fbody = load ptr, ptr %p_fbody, align 8
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %nl_ok = icmp slt i32 %nl, 16
  br i1 %nl_ok, label %fd_init, label %err
fd_init:
  %v_unb = icmp ne i32 %v_un, 0
  %p_em = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %em = load i32, ptr %p_em, align 4
  %is_im = icmp eq i32 %em, 0
  %use_n = or i1 %v_unb, %is_im
  %r_acc0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %fd_loop
fd_loop:
  %i = phi i64 [ 0, %fd_init ], [ %ni, %fd_next ]
  %acc = phi i64 [ %r_acc0, %fd_init ], [ %nacc, %fd_next ]
  %hits = phi i64 [ 0, %fd_init ], [ %nhits, %fd_next ]
  %done = icmp sge i64 %i, %nv64
  br i1 %done, label %fd_done, label %fd_step
fd_step:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %svs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %sfs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %svs, %vs
  %m2 = icmp slt i32 %sfs, 0
  %m = and i1 %m1, %m2
  br i1 %m, label %fd_cmp, label %fd_next
fd_cmp:
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %i
  %crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %i
  %nr = load i64, ptr %nrp, align 8
  %cr = load i64, ptr %crp, align 8
  %lv = select i1 %use_n, i64 %nr, i64 %cr
  %lv_ok = icmp sge i64 %lv, 0
  br i1 %lv_ok, label %fd_eval_rhs, label %err
fd_eval_rhs:
  %neg = sub i32 0, %sfs
  %k32 = sub i32 %neg, 1
  %k64 = sext i32 %k32 to i64
  %dlop = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %i
  %dlo = load i64, ptr %dlop, align 8
  %dv = add i64 %dlo, %k64
  %r_dv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %dv)
  %nl64 = sext i32 %nl to i64
  %lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %nl64
  store i32 %fbs, ptr %lsp, align 4
  %lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %nl64
  store i64 %r_dv, ptr %lrp, align 8
  %nl1 = add i32 %nl, 1
  store i32 %nl1, ptr %p_nl, align 4
  %rv = call i64 @gm_emit_i32(ptr %ctx, ptr %fbody, i32 %use_next)
  store i32 %nl, ptr %p_nl, align 4
  %rv_ok = icmp sge i64 %rv, 0
  br i1 %rv_ok, label %fd_and, label %err
fd_and:
  %eqk = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %lv, i64 %rv, ptr @.g_t_i32)
  %acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %acc, i64 %eqk, ptr @.g_t_i1)
  %hits2 = add i64 %hits, 1
  br label %fd_next
fd_next:
  %nacc = phi i64 [ %acc, %fd_step ], [ %acc2, %fd_and ]
  %nhits = phi i64 [ %hits, %fd_step ], [ %hits2, %fd_and ]
  %ni = add i64 %i, 1
  br label %fd_loop
fd_done:
  %any_h = icmp sgt i64 %hits, 0
  br i1 %any_h, label %fin_ret, label %not_fn

chk_var_var:
  ; Check f = g where both sides are function variables (AST_IDENT or AST_PRIME)
  %lv_p = icmp eq i32 %lk, 5
  %lv_i = icmp eq i32 %lk, 4
  %lv_ok0 = or i1 %lv_p, %lv_i
  %rv_p = icmp eq i32 %rk, 5
  %rv_i = icmp eq i32 %rk, 4
  %rv_ok0 = or i1 %rv_p, %rv_i
  %both_v = and i1 %lv_ok0, %rv_ok0
  br i1 %both_v, label %vv_unw, label %not_fn
vv_unw:
  br i1 %lv_p, label %vv_lu, label %vv_lc
vv_lu:
  %p_lc = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 5
  %lc = load ptr, ptr %p_lc, align 8
  br label %vv_lc
vv_lc:
  %ln = phi ptr [ %bl, %vv_unw ], [ %lc, %vv_lu ]
  %l_un = phi i32 [ %use_next, %vv_unw ], [ 1, %vv_lu ]
  br i1 %rv_p, label %vv_ru, label %vv_rc
vv_ru:
  %p_rc = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %rc = load ptr, ptr %p_rc, align 8
  br label %vv_rc
vv_rc:
  %rn = phi ptr [ %brn, %vv_lc ], [ %rc, %vv_ru ]
  %r_un = phi i32 [ %use_next, %vv_lc ], [ 1, %vv_ru ]
  %lnk = load i32, ptr %ln, align 4
  %rnk = load i32, ptr %rn, align 4
  %l_isid = icmp eq i32 %lnk, 4
  %r_isid = icmp eq i32 %rnk, 4
  %both_id = and i1 %l_isid, %r_isid
  br i1 %both_id, label %vv_syms, label %not_fn
vv_syms:
  %p_ls = getelementptr inbounds %AstNode, ptr %ln, i32 0, i32 1
  %ls = load i32, ptr %p_ls, align 4
  %p_rs = getelementptr inbounds %AstNode, ptr %rn, i32 0, i32 1
  %rs = load i32, ptr %p_rs, align 4
  ; Only treat as multi-slot comparison if plain scalar slot 0 does NOT exist
  %lsc = call i32 @gm_find_slot(ptr %ctx, i32 %ls, i32 0)
  %l_multi = icmp slt i32 %lsc, 0
  br i1 %l_multi, label %vv_init, label %not_fn
vv_init:
  %p_vnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %vnv = load i32, ptr %p_vnv, align 4
  %vnv64 = sext i32 %vnv to i64
  %p_vem = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %vem = load i32, ptr %p_vem, align 4
  %v_im = icmp eq i32 %vem, 0
  %lu_b = icmp ne i32 %l_un, 0
  %ru_b = icmp ne i32 %r_un, 0
  %l_usen = or i1 %lu_b, %v_im
  %r_usen = or i1 %ru_b, %v_im
  %v_acc0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %vv_loop
vv_loop:
  %vi = phi i64 [ 0, %vv_init ], [ %nvi, %vv_next ]
  %vacc = phi i64 [ %v_acc0, %vv_init ], [ %nvacc, %vv_next ]
  %vhits = phi i64 [ 0, %vv_init ], [ %nvhits, %vv_next ]
  %vdone = icmp sge i64 %vi, %vnv64
  br i1 %vdone, label %vv_done, label %vv_step
vv_step:
  %vvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %vi
  %vvs = load i32, ptr %vvp, align 4
  %vfp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %vi
  %vfs = load i32, ptr %vfp, align 4
  %vm1 = icmp eq i32 %vvs, %ls
  %vm2 = icmp ne i32 %vfs, 0
  %vm = and i1 %vm1, %vm2
  br i1 %vm, label %vv_find_r, label %vv_next
vv_find_r:
  %rslot = call i32 @gm_find_slot(ptr %ctx, i32 %rs, i32 %vfs)
  %rs_ok = icmp sge i32 %rslot, 0
  br i1 %rs_ok, label %vv_cmp, label %not_fn
vv_cmp:
  %rs64 = sext i32 %rslot to i64
  %lnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %vi
  %lcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %vi
  %lnr = load i64, ptr %lnrp, align 8
  %lcr = load i64, ptr %lcrp, align 8
  %lval = select i1 %l_usen, i64 %lnr, i64 %lcr
  %rnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rs64
  %rcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %rs64
  %rnr = load i64, ptr %rnrp, align 8
  %rcr = load i64, ptr %rcrp, align 8
  %rval = select i1 %r_usen, i64 %rnr, i64 %rcr
  %vok1 = icmp sge i64 %lval, 0
  %vok2 = icmp sge i64 %rval, 0
  %vok = and i1 %vok1, %vok2
  br i1 %vok, label %vv_and, label %err
vv_and:
  %veq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %lval, i64 %rval, ptr @.g_t_i32)
  %vacc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %vacc, i64 %veq, ptr @.g_t_i1)
  %vhits2 = add i64 %vhits, 1
  br label %vv_next
vv_next:
  %nvacc = phi i64 [ %vacc, %vv_step ], [ %vacc2, %vv_and ]
  %nvhits = phi i64 [ %vhits, %vv_step ], [ %vhits2, %vv_and ]
  %nvi = add i64 %vi, 1
  br label %vv_loop
vv_done:
  %vany = icmp sgt i64 %vhits, 0
  br i1 %vany, label %fin_ret, label %not_fn

fin_ret:
  %res_eq = phi i64 [ %acc, %fd_done ], [ %vacc, %vv_done ]
  br i1 %is_ne, label %fin_neg, label %fin_ok
fin_neg:
  %c1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %nres = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %res_eq, i64 %c1, ptr @.g_t_i1)
  ret i64 %nres
fin_ok:
  ret i64 %res_eq

not_fn:
  ret i64 -2
err:
  ret i64 -1
}

define internal i64 @gm_emit_i1(ptr %ctx, ptr %node, i32 %use_next) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %fail [
    i32 2,  label %k_bool
    i32 4,  label %k_id
    i32 10, label %k_un
    i32 11, label %k_bin
    i32 12, label %k_and_list
    i32 13, label %k_or_list
    i32 14, label %k_if
    i32 20, label %k_quant
    i32 36, label %k_fapp_b
    i32 40, label %k_call
  ]

k_quant:
  %p_qsk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qsk = load i32, ptr %p_qsk, align 4
  %is_fa_q = icmp eq i32 %qsk, 1
  %is_ex_q = icmp eq i32 %qsk, 2
  %q_ok = or i1 %is_fa_q, %is_ex_q
  br i1 %q_ok, label %k_quant2, label %fail
k_quant2:
  %q_fa_i = zext i1 %is_fa_q to i32
  %p_qbi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qbi = load ptr, ptr %p_qbi, align 8
  %p_qbc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qbc = load i64, ptr %p_qbc, align 8
  %p_qbd = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbd = load ptr, ptr %p_qbd, align 8
  %r_q = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %q_fa_i, ptr %qbi, i64 0, i64 0, i64 %qbc, ptr %qbd, i32 %use_next)
  ret i64 %r_q

k_fapp_b:
  %r_fbv = call i64 @gm_emit_i32(ptr %ctx, ptr %node, i32 %use_next)
  %ok_fbv = icmp sge i64 %r_fbv, 0
  br i1 %ok_fbv, label %k_fb_cmp, label %fail
k_fb_cmp:
  %r_fb0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_fbr = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_fbv, i64 %r_fb0, ptr @.g_t_i32)
  ret i64 %r_fbr

k_bool:
  %p_bv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %p_bv, align 8
  %rb = call i64 @gm_emit_const_i1(ptr %ctx, i64 %bv)
  ret i64 %rb

k_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id_np, label %k_id_bvar
k_id_bvar:
  %r_bvv = call i64 @gm_emit_i32(ptr %ctx, ptr %node, i32 %use_next)
  %ok_bvv = icmp sge i64 %r_bvv, 0
  br i1 %ok_bvv, label %k_id_bcmp, label %fail
k_id_bcmp:
  %r_bv0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_bvr = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_bvv, i64 %r_bv0, ptr @.g_t_i32)
  ret i64 %r_bvr
k_id_np:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id_eval, label %fail
k_id_eval:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i64 @gm_emit_i1(ptr %ctx, ptr %ob, i32 %use_next)
  ret i64 %ro

k_un:
  %p_uo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uo = load i32, ptr %p_uo, align 4
  %is_not = icmp eq i32 %uo, 1
  br i1 %is_not, label %do_not, label %fail
do_not:
  %p_uc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %r0 = call i64 @gm_emit_i1(ptr %ctx, ptr %uc0, i32 %use_next)
  %ok0 = icmp sge i64 %r0, 0
  br i1 %ok0, label %do_not2, label %fail
do_not2:
  %rt = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %rn = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r0, i64 %rt, ptr @.g_t_i1)
  ret i64 %rn

k_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %p_bl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %p_bl, align 8
  %p_br = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %p_br, align 8
  switch i32 %bo, label %fail [
    i32 1,  label %bb_and
    i32 2,  label %bb_or
    i32 3,  label %bb_impl
    i32 4,  label %bb_iff
    i32 5,  label %bc_eq
    i32 6,  label %bc_ne
    i32 7,  label %bc_lt
    i32 8,  label %bc_le
    i32 9,  label %bc_gt
    i32 10, label %bc_ge
    i32 18, label %bc_in
    i32 19, label %bc_notin
  ]
bb_and:
  %al = call i64 @gm_emit_i1(ptr %ctx, ptr %bl, i32 %use_next)
  %oka1 = icmp sge i64 %al, 0
  br i1 %oka1, label %bb_and2, label %fail
bb_and2:
  %ar = call i64 @gm_emit_i1(ptr %ctx, ptr %brn, i32 %use_next)
  %oka2 = icmp sge i64 %ar, 0
  br i1 %oka2, label %bb_and3, label %fail
bb_and3:
  %ra = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %al, i64 %ar, ptr @.g_t_i1)
  ret i64 %ra

bb_or:
  %ol = call i64 @gm_emit_i1(ptr %ctx, ptr %bl, i32 %use_next)
  %oko1 = icmp sge i64 %ol, 0
  br i1 %oko1, label %bb_or2, label %fail
bb_or2:
  %orv = call i64 @gm_emit_i1(ptr %ctx, ptr %brn, i32 %use_next)
  %oko2 = icmp sge i64 %orv, 0
  br i1 %oko2, label %bb_or3, label %fail
bb_or3:
  %ro2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %ol, i64 %orv, ptr @.g_t_i1)
  ret i64 %ro2

bb_impl:
  %il = call i64 @gm_emit_i1(ptr %ctx, ptr %bl, i32 %use_next)
  %oki1 = icmp sge i64 %il, 0
  br i1 %oki1, label %bb_impl2, label %fail
bb_impl2:
  %ir = call i64 @gm_emit_i1(ptr %ctx, ptr %brn, i32 %use_next)
  %oki2 = icmp sge i64 %ir, 0
  br i1 %oki2, label %bb_impl3, label %fail
bb_impl3:
  %it1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %inl = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %il, i64 %it1, ptr @.g_t_i1)
  %rim = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %inl, i64 %ir, ptr @.g_t_i1)
  ret i64 %rim

bb_iff:
  %fl = call i64 @gm_emit_i1(ptr %ctx, ptr %bl, i32 %use_next)
  %okf1 = icmp sge i64 %fl, 0
  br i1 %okf1, label %bb_iff2, label %fail
bb_iff2:
  %fr = call i64 @gm_emit_i1(ptr %ctx, ptr %brn, i32 %use_next)
  %okf2 = icmp sge i64 %fr, 0
  br i1 %okf2, label %bb_iff3, label %fail
bb_iff3:
  %riff = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %fl, i64 %fr, ptr @.g_t_i1)
  ret i64 %riff

bc_eq:
  %feq_r = call i64 @gm_emit_func_eq(ptr %ctx, ptr %bl, ptr %brn, i32 %use_next, i1 false)
  %feq_hit = icmp sge i64 %feq_r, 0
  br i1 %feq_hit, label %bc_feq_ret, label %bc_feq_chk
bc_feq_ret:
  ret i64 %feq_r
bc_feq_chk:
  %feq_err = icmp eq i64 %feq_r, -1
  br i1 %feq_err, label %fail, label %bc_cmp_eq
bc_cmp_eq:
  br label %bc_cmp
bc_ne:
  %fne_r = call i64 @gm_emit_func_eq(ptr %ctx, ptr %bl, ptr %brn, i32 %use_next, i1 true)
  %fne_hit = icmp sge i64 %fne_r, 0
  br i1 %fne_hit, label %bc_fne_ret, label %bc_fne_chk
bc_fne_ret:
  ret i64 %fne_r
bc_fne_chk:
  %fne_err = icmp eq i64 %fne_r, -1
  br i1 %fne_err, label %fail, label %bc_cmp_ne
bc_cmp_ne:
  br label %bc_cmp
bc_lt:
  br label %bc_cmp
bc_le:
  br label %bc_cmp
bc_gt:
  br label %bc_cmp
bc_ge:
  br label %bc_cmp
bc_cmp:
  %cmp_op = phi ptr [ @.g_cmp_eq, %bc_cmp_eq ], [ @.g_cmp_ne, %bc_cmp_ne ], [ @.g_cmp_lt, %bc_lt ], [ @.g_cmp_le, %bc_le ], [ @.g_cmp_gt, %bc_gt ], [ @.g_cmp_ge, %bc_ge ]
  %cl = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %okcl = icmp sge i64 %cl, 0
  br i1 %okcl, label %bc_cmp2, label %fail
bc_cmp2:
  %cr = call i64 @gm_emit_i32(ptr %ctx, ptr %brn, i32 %use_next)
  %okcr = icmp sge i64 %cr, 0
  br i1 %okcr, label %bc_cmp3, label %fail
bc_cmp3:
  %rcmp = call i64 @gm_emit_binop(ptr %ctx, ptr %cmp_op, i64 %cl, i64 %cr, ptr @.g_t_i32)
  ret i64 %rcmp

bc_notin:
  ; Negate bc_in via temporary binary node check? Simply reuse bc_in logic with flag!
  br label %bc_in
bc_in:
  %is_ni_f = phi i1 [ false, %k_bin ], [ true, %bc_notin ]
  ; 1. x \in {e1, e2, ...} (AST_SET_ENUM, kind 23)
  %rk = load i32, ptr %brn, align 4
  %r_is_se = icmp eq i32 %rk, 23
  br i1 %r_is_se, label %bc_in_se, label %bc_in_chk_fs
bc_in_se:
  %vx_se = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %ok_vxse = icmp sge i64 %vx_se, 0
  br i1 %ok_vxse, label %bc_in_se2, label %fail
bc_in_se2:
  %p_sei = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %sei = load ptr, ptr %p_sei, align 8
  %p_sec = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %sec = load i64, ptr %p_sec, align 8
  %r_se0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %bc_se_loop
bc_se_loop:
  %sei_i = phi i64 [ 0, %bc_in_se2 ], [ %nsei_i, %bc_se_next ]
  %r_se_a = phi i64 [ %r_se0, %bc_in_se2 ], [ %r_se_a2, %bc_se_next ]
  %se_d = icmp sge i64 %sei_i, %sec
  br i1 %se_d, label %bc_in_fin_se, label %bc_se_step
bc_se_step:
  %se_ep = getelementptr inbounds ptr, ptr %sei, i64 %sei_i
  %se_en = load ptr, ptr %se_ep, align 8
  %r_sev = call i64 @gm_emit_i32(ptr %ctx, ptr %se_en, i32 %use_next)
  %ok_sev = icmp sge i64 %r_sev, 0
  br i1 %ok_sev, label %bc_se_next, label %fail
bc_se_next:
  %r_seeq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %vx_se, i64 %r_sev, ptr @.g_t_i32)
  %r_se_a2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_se_a, i64 %r_seeq, ptr @.g_t_i1)
  %nsei_i = add i64 %sei_i, 1
  br label %bc_se_loop
bc_in_fin_se:
  br i1 %is_ni_f, label %bc_in_neg_se, label %bc_in_ret_se
bc_in_neg_se:
  %r_t1se = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nse = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_se_a, i64 %r_t1se, ptr @.g_t_i1)
  ret i64 %r_nse
bc_in_ret_se:
  ret i64 %r_se_a

bc_in_chk_fs:
  ; 2. f \in [D -> C] (AST_FUNC_SET, kind 35)
  %r_is_fs = icmp eq i32 %rk, 35
  br i1 %r_is_fs, label %bc_in_fs, label %bc_in_chk_dom
bc_in_fs:
  %bl_fk = load i32, ptr %bl, align 4
  %bl_fid = icmp eq i32 %bl_fk, 4
  br i1 %bl_fid, label %bc_in_fs2, label %fail
bc_in_fs2:
  %p_blfs = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %blfs = load i32, ptr %p_blfs, align 4
  %p_fsc_i = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %fsc_i = load ptr, ptr %p_fsc_i, align 8
  %fclo_p = alloca i64, align 8
  %fchi_p = alloca i64, align 8
  %fc_ok_i = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc_i, ptr %fclo_p, ptr %fchi_p, i32 0)
  %fc_okb = icmp ne i32 %fc_ok_i, 0
  br i1 %fc_okb, label %bc_in_fs3, label %fail
bc_in_fs3:
  %fclo_v = load i64, ptr %fclo_p, align 8
  %fchi_v = load i64, ptr %fchi_p, align 8
  %r_fclo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fclo_v)
  %r_fchi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fchi_v)
  %r_fs_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_fsnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fsnv = load i32, ptr %p_fsnv, align 4
  %fsnv64 = sext i32 %fsnv to i64
  %fs_unb = icmp ne i32 %use_next, 0
  br label %bc_fs_loop
bc_fs_loop:
  %fsi = phi i64 [ 0, %bc_in_fs3 ], [ %nfsi, %bc_fs_next ]
  %r_fs_a = phi i64 [ %r_fs_a0, %bc_in_fs3 ], [ %r_fs_a2, %bc_fs_next ]
  %fs_d = icmp sge i64 %fsi, %fsnv64
  br i1 %fs_d, label %bc_fs_fin, label %bc_fs_step
bc_fs_step:
  %fs_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fsi
  %fs_vs = load i32, ptr %fs_vp, align 4
  %fs_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %fsi
  %fs_fs = load i32, ptr %fs_fp, align 4
  %fs_m1 = icmp eq i32 %fs_vs, %blfs
  %fs_m2 = icmp slt i32 %fs_fs, 0
  %fs_m = and i1 %fs_m1, %fs_m2
  br i1 %fs_m, label %bc_fs_chk, label %bc_fs_next
bc_fs_chk:
  %fs_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fsi
  %fs_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fsi
  %fs_p = select i1 %fs_unb, ptr %fs_np, ptr %fs_cp
  %r_fsv = load i64, ptr %fs_p, align 8
  %fs_vok = icmp sge i64 %r_fsv, 0
  br i1 %fs_vok, label %bc_fs_cmp, label %fail
bc_fs_cmp:
  %fs_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_fsv, i64 %r_fclo, ptr @.g_t_i32)
  %fs_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_fsv, i64 %r_fchi, ptr @.g_t_i32)
  %fs_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %fs_ge, i64 %fs_le, ptr @.g_t_i1)
  %r_fs_a1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fs_a, i64 %fs_in, ptr @.g_t_i1)
  br label %bc_fs_next
bc_fs_next:
  %r_fs_a2 = phi i64 [ %r_fs_a, %bc_fs_step ], [ %r_fs_a1, %bc_fs_cmp ]
  %nfsi = add i64 %fsi, 1
  br label %bc_fs_loop
bc_fs_fin:
  br i1 %is_ni_f, label %bc_fs_neg, label %bc_fs_ret
bc_fs_neg:
  %r_t1fs = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nfs = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fs_a, i64 %r_t1fs, ptr @.g_t_i1)
  ret i64 %r_nfs
bc_fs_ret:
  ret i64 %r_fs_a

bc_in_chk_dom:
  ; 3. x \in S where S resolves via @gm_resolve_dom (Data, BOOLEAN, static lo..hi, etc.)
  %dlo_in = alloca i64, align 8
  %dhi_in = alloca i64, align 8
  %rd_ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %brn, ptr %dlo_in, ptr %dhi_in, i32 0)
  %rd_b = icmp ne i32 %rd_ok, 0
  br i1 %rd_b, label %bc_in_sdom, label %bc_in_dyn
bc_in_sdom:
  %vx_sd = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %ok_vxsd = icmp sge i64 %vx_sd, 0
  br i1 %ok_vxsd, label %bc_in_sdom2, label %fail
bc_in_sdom2:
  %sdlv = load i64, ptr %dlo_in, align 8
  %sdhv = load i64, ptr %dhi_in, align 8
  %r_sdlo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sdlv)
  %r_sdhi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sdhv)
  %sd_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %vx_sd, i64 %r_sdlo, ptr @.g_t_i32)
  %sd_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %vx_sd, i64 %r_sdhi, ptr @.g_t_i32)
  %r_sdin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %sd_ge, i64 %sd_le, ptr @.g_t_i1)
  br i1 %is_ni_f, label %bc_sd_neg, label %bc_sd_ret
bc_sd_neg:
  %r_t1sd = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nsd = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_sdin, i64 %r_t1sd, ptr @.g_t_i1)
  ret i64 %r_nsd
bc_sd_ret:
  ret i64 %r_sdin

bc_in_dyn:
  ; 4. Dynamic x \in lo..hi  OR  rec_var \in RecSet
  %r_bin = icmp eq i32 %rk, 11
  br i1 %r_bin, label %bc_in2, label %bc_in_rec
bc_in_rec:
  %rs_in = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %brn, i32 0)
  %has_rsi = icmp ne ptr %rs_in, null
  br i1 %has_rsi, label %bc_in_r2, label %fail
bc_in_r2:
  %blk = load i32, ptr %bl, align 4
  %bl_id = icmp eq i32 %blk, 4
  br i1 %bl_id, label %bc_in_r3, label %fail
bc_in_r3:
  %p_bls = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %bls = load i32, ptr %p_bls, align 4
  %p_rfi = getelementptr inbounds %AstNode, ptr %rs_in, i32 0, i32 8
  %rfi = load ptr, ptr %p_rfi, align 8
  %p_rfc = getelementptr inbounds %AstNode, ptr %rs_in, i32 0, i32 9
  %rfc = load i64, ptr %p_rfc, align 8
  %r_true0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %bc_in_rloop
bc_in_rloop:
  %ri_f = phi i64 [ 0, %bc_in_r3 ], [ %nri_f, %bc_in_rnext ]
  %racc_f = phi i64 [ %r_true0, %bc_in_r3 ], [ %nracc_f, %bc_in_rnext ]
  %rd_f = icmp sge i64 %ri_f, %rfc
  br i1 %rd_f, label %bc_in_rret, label %bc_in_rstep
bc_in_rstep:
  %rfsp = getelementptr inbounds ptr, ptr %rfi, i64 %ri_f
  %rfn = load ptr, ptr %rfsp, align 8
  %p_rfs = getelementptr inbounds %AstNode, ptr %rfn, i32 0, i32 1
  %rfs = load i32, ptr %p_rfs, align 4
  %rslot = call i32 @gm_find_slot(ptr %ctx, i32 %bls, i32 %rfs)
  %rs_ok = icmp sge i32 %rslot, 0
  br i1 %rs_ok, label %bc_in_rstep2, label %fail
bc_in_rstep2:
  %rs64 = sext i32 %rslot to i64
  %use_nb = icmp ne i32 %use_next, 0
  %rs_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rs64
  %rs_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %rs64
  %rs_ptr = select i1 %use_nb, ptr %rs_np, ptr %rs_cp
  %r_fval = load i64, ptr %rs_ptr, align 8
  %r_fvok = icmp sge i64 %r_fval, 0
  br i1 %r_fvok, label %bc_in_rstep3, label %fail
bc_in_rstep3:
  %p_rfdom = getelementptr inbounds %AstNode, ptr %rfn, i32 0, i32 5
  %rfdom = load ptr, ptr %p_rfdom, align 8
  %p_rfl = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 5
  %rfl = load ptr, ptr %p_rfl, align 8
  %p_rfh = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 6
  %rfh = load ptr, ptr %p_rfh, align 8
  %r_flo = call i64 @gm_emit_i32(ptr %ctx, ptr %rfl, i32 %use_next)
  %r_fhi = call i64 @gm_emit_i32(ptr %ctx, ptr %rfh, i32 %use_next)
  %rf_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_fval, i64 %r_flo, ptr @.g_t_i32)
  %rf_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_fval, i64 %r_fhi, ptr @.g_t_i32)
  %rf_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %rf_ge, i64 %rf_le, ptr @.g_t_i1)
  %nracc_f = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %racc_f, i64 %rf_in, ptr @.g_t_i1)
  br label %bc_in_rnext
bc_in_rnext:
  %nri_f = add i64 %ri_f, 1
  br label %bc_in_rloop
bc_in_rret:
  ret i64 %racc_f
bc_in2:
  %p_rbo = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %rbo = load i32, ptr %p_rbo, align 4
  %is_dd = icmp eq i32 %rbo, 17
  br i1 %is_dd, label %bc_in3, label %fail
bc_in3:
  %vx = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %okvx = icmp sge i64 %vx, 0
  br i1 %okvx, label %bc_in4, label %fail
bc_in4:
  %p_dl = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %dl = load ptr, ptr %p_dl, align 8
  %p_dh = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %dh = load ptr, ptr %p_dh, align 8
  %vlo = call i64 @gm_emit_i32(ptr %ctx, ptr %dl, i32 %use_next)
  %vhi = call i64 @gm_emit_i32(ptr %ctx, ptr %dh, i32 %use_next)
  %okl2 = icmp sge i64 %vlo, 0
  %okh2 = icmp sge i64 %vhi, 0
  %oklh = and i1 %okl2, %okh2
  br i1 %oklh, label %bc_in5, label %fail
bc_in5:
  %cge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %vx, i64 %vlo, ptr @.g_t_i32)
  %cle = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %vx, i64 %vhi, ptr @.g_t_i32)
  %rin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %cge, i64 %cle, ptr @.g_t_i1)
  ret i64 %rin

k_and_list:
  br label %k_list
k_or_list:
  br label %k_list
k_list:
  %is_and = phi i1 [ true, %k_and_list ], [ false, %k_or_list ]
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %emp = icmp sle i64 %cnt, 0
  br i1 %emp, label %list_emp, label %list_first
list_emp:
  %ev = select i1 %is_and, i64 1, i64 0
  %re = call i64 @gm_emit_const_i1(ptr %ctx, i64 %ev)
  ret i64 %re
list_first:
  %n0 = load ptr, ptr %it, align 8
  %rfirst = call i64 @gm_emit_i1(ptr %ctx, ptr %n0, i32 %use_next)
  %okf = icmp sge i64 %rfirst, 0
  br i1 %okf, label %list_loop, label %fail
list_loop:
  %li = phi i64 [ 1, %list_first ], [ %nli, %list_comb ]
  %acc = phi i64 [ %rfirst, %list_first ], [ %nacc, %list_comb ]
  %ld = icmp sge i64 %li, %cnt
  br i1 %ld, label %list_ret, label %list_step
list_step:
  %ls = getelementptr inbounds ptr, ptr %it, i64 %li
  %ln = load ptr, ptr %ls, align 8
  %rlv = call i64 @gm_emit_i1(ptr %ctx, ptr %ln, i32 %use_next)
  %oklv = icmp sge i64 %rlv, 0
  br i1 %oklv, label %list_comb, label %fail
list_comb:
  %lop = select i1 %is_and, ptr @.g_op_and, ptr @.g_op_or
  %nacc = call i64 @gm_emit_binop(ptr %ctx, ptr %lop, i64 %acc, i64 %rlv, ptr @.g_t_i1)
  %nli = add i64 %li, 1
  br label %list_loop
list_ret:
  ret i64 %acc

k_if:
  %p_ic = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ic = load ptr, ptr %p_ic, align 8
  %p_it2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it2 = load ptr, ptr %p_it2, align 8
  %p_ie2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie2 = load ptr, ptr %p_ie2, align 8
  %rcnd = call i64 @gm_emit_i1(ptr %ctx, ptr %ic, i32 %use_next)
  %rt2 = call i64 @gm_emit_i1(ptr %ctx, ptr %it2, i32 %use_next)
  %re2 = call i64 @gm_emit_i1(ptr %ctx, ptr %ie2, i32 %use_next)
  %ok1 = icmp sge i64 %rcnd, 0
  %ok2 = icmp sge i64 %rt2, 0
  %ok3 = icmp sge i64 %re2, 0
  %ok12 = and i1 %ok1, %ok2
  %ok = and i1 %ok12, %ok3
  br i1 %ok, label %k_if_sel, label %fail
k_if_sel:
  %rsel = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %rsel)
  call void @gm_put_str(ptr %ctx, ptr @.g_op_sel)
  call void @gm_put_reg(ptr %ctx, i64 %rcnd)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %rt2)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %re2)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_i1)
  ret i64 %rsel

k_call:
  %cb_p = alloca ptr, align 8
  %onl_p = alloca i32, align 4
  %br_c = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 %use_next, ptr %cb_p, ptr %onl_p)
  %ok_bc = icmp eq i32 %br_c, 0
  br i1 %ok_bc, label %k_call_go, label %fail
k_call_go:
  %cb = load ptr, ptr %cb_p, align 8
  %onl = load i32, ptr %onl_p, align 4
  %rc_res = call i64 @gm_emit_i1(ptr %ctx, ptr %cb, i32 %use_next)
  %p_nl_c = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  store i32 %onl, ptr %p_nl_c, align 4
  ret i64 %rc_res

fail:
  call void @gm_record_fail(ptr %node)
  ret i64 -1
}

; =============================================================================
; Emit Leaf State Commit:
;   1. Verify all N_VARS have assigned next-state regs (nxt_regs[0..N-1])
;   2. Compute dense bitset index + range bounds check (overflow -> ctrl[9]=1)
;   3. Wait-free `memref.atomic_rmw ori` test-and-set on %visited
;   4. If NEW: check all INVARIANTs inline (violation -> atomic_rmw maxs 12, ctrl[7]),
;      reserve slot via `atomic_rmw addi 1, ctrl[1]`, store N_VARS i32s to out frontier
;   5. Return %gen_in + 1
; =============================================================================
; Atomically claim ctrl[8]=1 and snapshot cur/nxt state into ctrl[16..16+nvars-1]
define internal void @gm_emit_save_err_state(ptr %ctx, i32 %use_next) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %r_cnv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %nv64)
  %r_c0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_ci8 = call i64 @gm_emit_const_idx(ptr %ctx, i64 8)
  %r_old = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_old)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ori1)
  call void @gm_put_reg(ptr %ctx, i64 %r_cnv)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci8)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  %r_first = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_old, i64 %r_c0, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_first)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %is_nxt = icmp ne i32 %use_next, 0
  br label %loop
loop:
  %k = phi i64 [ 0, %entry ], [ %nk, %step ]
  %done = icmp sge i64 %k, %nv64
  br i1 %done, label %fin, label %step
step:
  %rp_n = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %k
  %rp_c = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %k
  %rp = select i1 %is_nxt, ptr %rp_n, ptr %rp_c
  %vr = load i64, ptr %rp, align 8
  %slot_i = add i64 %k, 16
  %r_ci = call i64 @gm_emit_const_idx(ptr %ctx, i64 %slot_i)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %vr)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %nk = add i64 %k, 1
  br label %loop
fin:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ret void
}

define internal i64 @gm_emit_commit_state(ptr %ctx, i64 %gen_in) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  ; Check all vars assigned
  br label %chk_loop
chk_loop:
  %ci = phi i64 [ 0, %entry ], [ %nci, %chk_ok ]
  %cdone = icmp sge i64 %ci, %nv64
  br i1 %cdone, label %chk_constrs, label %chk_step
chk_step:
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ci
  %nr = load i64, ptr %nrp, align 8
  %ok = icmp sge i64 %nr, 0
  br i1 %ok, label %chk_ok, label %fail
chk_ok:
  %nci = add i64 %ci, 1
  br label %chk_loop

chk_constrs:
  %ncn32 = load i32, ptr @g_gpu_nconstrs, align 4
  %has_cn = icmp sgt i32 %ncn32, 0
  br i1 %has_cn, label %eval_constrs, label %build_idx
eval_constrs:
  %ncn64 = sext i32 %ncn32 to i64
  %r_cok0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %cn_loop
cn_loop:
  %cni = phi i64 [ 0, %eval_constrs ], [ %ncni, %cn_and ]
  %r_cok = phi i64 [ %r_cok0, %eval_constrs ], [ %r_cok2, %cn_and ]
  %cnd = icmp sge i64 %cni, %ncn64
  br i1 %cnd, label %cn_wrap, label %cn_step
cn_step:
  %cnp = getelementptr inbounds [16 x ptr], ptr @g_gpu_constr_nodes, i64 0, i64 %cni
  %cnn = load ptr, ptr %cnp, align 8
  %r_cnv = call i64 @gm_emit_i1(ptr %ctx, ptr %cnn, i32 1)
  %cn_ok = icmp sge i64 %r_cnv, 0
  br i1 %cn_ok, label %cn_and, label %fail
cn_and:
  %r_cok2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_cok, i64 %r_cnv, ptr @.g_t_i1)
  %ncni = add i64 %cni, 1
  br label %cn_loop
cn_wrap:
  %r_cn_res = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_cn_res)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_cok)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  br label %build_idx

build_idx:
  %cn_res_v = phi i64 [ -1, %chk_constrs ], [ %r_cn_res, %cn_wrap ]
  %r_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_ok0  = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_bip = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 35
  %bip = load i32, ptr %p_bip, align 4
  %use_bip = icmp ne i32 %bip, 0
  br label %idx_loop
idx_loop:
  %ii = phi i64 [ 0, %build_idx ], [ %nii, %idx_next ]
  %r_acc = phi i64 [ %r_acc0, %build_idx ], [ %r_acc2, %idx_next ]
  %r_ok  = phi i64 [ %r_ok0, %build_idx ], [ %r_ok2, %idx_next ]
  %idone = icmp sge i64 %ii, %nv64
  br i1 %idone, label %do_bitset, label %idx_step
idx_step:
  %v_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ii
  %v_r = load i64, ptr %v_nrp, align 8
  %v_mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %ii
  %v_min = load i64, ptr %v_mp, align 8
  %v_sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %ii
  %v_span = load i64, ptr %v_sp, align 8
  %r_sp  = call i64 @gm_emit_const_i32(ptr %ctx, i64 %v_span)
  %r_z   = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %has_vmin = icmp ne i64 %v_min, 0
  br i1 %has_vmin, label %idx_sub, label %idx_chk
idx_sub:
  %r_min = call i64 @gm_emit_const_i32(ptr %ctx, i64 %v_min)
  %r_off0 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %v_r, i64 %r_min, ptr @.g_t_i32)
  br label %idx_chk
idx_chk:
  %r_off = phi i64 [ %v_r, %idx_step ], [ %r_off0, %idx_sub ]
  %r_ge0 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_off, i64 %r_z, ptr @.g_t_i32)
  %r_lts = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_off, i64 %r_sp, ptr @.g_t_i32)
  %r_in  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ge0, i64 %r_lts, ptr @.g_t_i1)
  %r_ok2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ok, i64 %r_in, ptr @.g_t_i1)
  br i1 %use_bip, label %idx_bip, label %idx_mul
idx_bip:
  %b_shp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 31, i64 %ii
  %b_sh = load i64, ptr %b_shp, align 8
  %b_has_sh = icmp sgt i64 %b_sh, 0
  br i1 %b_has_sh, label %idx_bip_sh, label %idx_bip_or
idx_bip_sh:
  %r_bsh = call i64 @gm_emit_const_i32(ptr %ctx, i64 %b_sh)
  %r_bshv = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shl, i64 %r_off, i64 %r_bsh, ptr @.g_t_i32)
  br label %idx_bip_or
idx_bip_or:
  %r_bv = phi i64 [ %r_off, %idx_bip ], [ %r_bshv, %idx_bip_sh ]
  %b_is0 = icmp eq i64 %ii, 0
  br i1 %b_is0, label %idx_next, label %idx_bip_do_or
idx_bip_do_or:
  %r_bor = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_acc, i64 %r_bv, ptr @.g_t_i32)
  br label %idx_next
idx_mul:
  %r_mul = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %r_acc, i64 %r_sp, ptr @.g_t_i32)
  %r_madd = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_mul, i64 %r_off, ptr @.g_t_i32)
  br label %idx_next
idx_next:
  %r_acc2 = phi i64 [ %r_bv, %idx_bip_or ], [ %r_bor, %idx_bip_do_or ], [ %r_madd, %idx_mul ]
  %nii = add i64 %ii, 1
  br label %idx_loop

do_bitset:
  %p_em_eb = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %em_eb = load i32, ptr %p_em_eb, align 4
  %is_edge_em = icmp eq i32 %em_eb, 3
  br i1 %is_edge_em, label %do_edge_emit, label %do_bitset_bfs

do_edge_emit:
  ; Edge extraction mode (em == 3): emit (u_bidx, v_bidx) into front_b[2*e], front_b[2*e+1]
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_ok)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %re_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %re_i14 = call i64 @gm_emit_const_idx(ptr %ctx, i64 14)
  %re_i1 = call i64 @gm_emit_const_idx(ptr %ctx, i64 1)
  %re_i15 = call i64 @gm_emit_const_idx(ptr %ctx, i64 15)
  %re_slot = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %re_slot)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_add1)
  call void @gm_put_reg(ptr %ctx, i64 %re_c1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %re_i14)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  %re_max = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %re_max)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %re_i1)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %re_fits = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %re_slot, i64 %re_max, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %re_fits)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %re_e2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shl, i64 %re_slot, i64 %re_c1, ptr @.g_t_i32)
  %re_e2x = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %re_e2)
  %re_e2p1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %re_e2, i64 %re_c1, ptr @.g_t_i32)
  %re_e2p1x = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %re_e2p1)
  %re_ub = load i64, ptr @g_gpu_u_bidx_reg, align 8
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %re_ub)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_to_fb)
  call void @gm_put_reg(ptr %ctx, i64 %re_e2x)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %r_acc)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_to_fb)
  call void @gm_put_reg(ptr %ctx, i64 %re_e2p1x)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %re_ov = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %re_ov)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_max1)
  call void @gm_put_reg(ptr %ctx, i64 %re_c1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %re_i15)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %commit_ret_gen

do_bitset_bfs:
  ; scf.if %r_ok { ... } else { ctrl[9] = 1 }
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_ok)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)

  %r_c5  = call i64 @gm_emit_const_i32(ptr %ctx, i64 5)
  %r_c31 = call i64 @gm_emit_const_i32(ptr %ctx, i64 31)
  %r_c1  = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_c0  = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_w32 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %r_acc, i64 %r_c5, ptr @.g_t_i32)
  %r_widx = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_w32)
  %r_bpos = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_acc, i64 %r_c31, ptr @.g_t_i32)
  %r_mask = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shl, i64 %r_c1, i64 %r_bpos, ptr @.g_t_i32)
  ; Non-atomic pre-check: skip global atomic_rmw ori for already-visited states (~75-95%)
  %r_vcur = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_vcur)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_vis)
  call void @gm_put_reg(ptr %ctx, i64 %r_widx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %r_vhas = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_vcur, i64 %r_mask, ptr @.g_t_i32)
  %r_vmay = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_vhas, i64 %r_c0, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_vmay)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  ; old = memref.atomic_rmw ori %mask, %visited[%widx]
  %r_old = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_old)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ori1)
  call void @gm_put_reg(ptr %ctx, i64 %r_mask)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_vis)
  call void @gm_put_reg(ptr %ctx, i64 %r_widx)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  %r_was = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_old, i64 %r_mask, ptr @.g_t_i32)
  %r_new = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_was, i64 %r_c0, ptr @.g_t_i32)

  ; scf.if %r_new { check invariants + append to out frontier }
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_new)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)

  ; Inline INVARIANT checks on the newly discovered state (use_next = 1)
  %p_ninvs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 13
  %ninvs = load i32, ptr %p_ninvs, align 4
  %ni64 = sext i32 %ninvs to i64
  br label %inv_loop
inv_loop:
  %ivi = phi i64 [ 0, %do_bitset_bfs ], [ %nivi, %inv_ok ]
  %ivdone = icmp sge i64 %ivi, %ni64
  br i1 %ivdone, label %push_front, label %inv_step
inv_step:
  %ivp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 24, i64 %ivi
  %ivn = load ptr, ptr %ivp, align 8
  %r_iv = call i64 @gm_emit_i1(ptr %ctx, ptr %ivn, i32 1)
  %iv_good = icmp sge i64 %r_iv, 0
  br i1 %iv_good, label %inv_chk, label %fail
inv_chk:
  %r_t1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_viol = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_iv, i64 %r_t1, ptr @.g_t_i1)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_viol)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %r_c12 = call i64 @gm_emit_const_i32(ptr %ctx, i64 12)
  %r_ci7 = call i64 @gm_emit_const_idx(ptr %ctx, i64 7)
  %r_eo = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_eo)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_max1)
  call void @gm_put_reg(ptr %ctx, i64 %r_c12)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci7)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  call void @gm_emit_save_err_state(ptr %ctx, i32 1)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %inv_ok
inv_ok:
  %nivi = add i64 %ivi, 1
  br label %inv_loop

push_front:
  ; slot = atomic_rmw addi 1, ctrl[1]
  %r_one = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_ci1 = call i64 @gm_emit_const_idx(ptr %ctx, i64 1)
  %r_slot = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_slot)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_add1)
  call void @gm_put_reg(ptr %ctx, i64 %r_one)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  %p_mf = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 9
  %mf = load i64, ptr %p_mf, align 8
  %r_mf = call i64 @gm_emit_const_i32(ptr %ctx, i64 %mf)
  %r_sfits = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_slot, i64 %r_mf, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_sfits)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)

  %p_em = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %em = load i32, ptr %p_em, align 4
  %to_b = icmp eq i32 %em, 1
  %st_dst = select i1 %to_b, ptr @.g_st_to_fb, ptr @.g_st_to_fa
  %p_pk_s = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 30
  %pk_s = load i32, ptr %p_pk_s, align 4
  %is_pk_s = icmp ne i32 %pk_s, 0
  br i1 %is_pk_s, label %st_pack_init, label %st_unpk_init

st_pack_init:
  ; If bit_idx_packed==1, %r_acc IS ALREADY the packed 1xi32 frontier word!
  br i1 %use_bip, label %st_pk_reuse, label %st_pk_loop
st_pk_reuse:
  br label %st_pk_store
st_pk_loop:
  %pi = phi i64 [ 0, %st_pack_init ], [ %npi, %st_pk_next ]
  %r_pk_acc = phi i64 [ -1, %st_pack_init ], [ %nr_pk, %st_pk_next ]
  %pdone = icmp sge i64 %pi, %nv64
  br i1 %pdone, label %st_pk_store, label %st_pk_step
st_pk_step:
  %ps_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %pi
  %ps_vr = load i64, ptr %ps_nrp, align 8
  %ps_mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %pi
  %ps_min = load i64, ptr %ps_mp, align 8
  %ps_has_m = icmp ne i64 %ps_min, 0
  br i1 %ps_has_m, label %st_pk_sub, label %st_pk_sh
st_pk_sub:
  %r_pmin = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ps_min)
  %r_pd0 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %ps_vr, i64 %r_pmin, ptr @.g_t_i32)
  br label %st_pk_sh
st_pk_sh:
  %r_pd = phi i64 [ %ps_vr, %st_pk_step ], [ %r_pd0, %st_pk_sub ]
  %ps_shp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 31, i64 %pi
  %ps_sh = load i64, ptr %ps_shp, align 8
  %ps_has_sh = icmp sgt i64 %ps_sh, 0
  br i1 %ps_has_sh, label %st_pk_do_sh, label %st_pk_or
st_pk_do_sh:
  %r_psh = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ps_sh)
  %r_psv0 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shl, i64 %r_pd, i64 %r_psh, ptr @.g_t_i32)
  br label %st_pk_or
st_pk_or:
  %r_psv = phi i64 [ %r_pd, %st_pk_sh ], [ %r_psv0, %st_pk_do_sh ]
  %pk_first = icmp eq i64 %pi, 0
  br i1 %pk_first, label %st_pk_next, label %st_pk_do_or
st_pk_do_or:
  %r_por = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_pk_acc, i64 %r_psv, ptr @.g_t_i32)
  br label %st_pk_next
st_pk_next:
  %nr_pk = phi i64 [ %r_psv, %st_pk_or ], [ %r_por, %st_pk_do_or ]
  %npi = add i64 %pi, 1
  br label %st_pk_loop
st_pk_store:
  %r_pk_final = phi i64 [ %r_acc, %st_pk_reuse ], [ %r_pk_acc, %st_pk_loop ]
  %r_sl_idx = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_slot)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %r_pk_final)
  call void @gm_put_str(ptr %ctx, ptr %st_dst)
  call void @gm_put_reg(ptr %ctx, i64 %r_sl_idx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  br label %st_done

st_unpk_init:
  %r_nv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %nv64)
  %r_base32 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %r_slot, i64 %r_nv, ptr @.g_t_i32)
  br label %st_loop
st_loop:
  %si = phi i64 [ 0, %st_unpk_init ], [ %nsi, %st_step ]
  %sdone = icmp sge i64 %si, %nv64
  br i1 %sdone, label %st_done, label %st_step
st_step:
  %s_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %si
  %s_vr = load i64, ptr %s_nrp, align 8
  %r_off_s = call i64 @gm_emit_const_i32(ptr %ctx, i64 %si)
  %r_p32 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_base32, i64 %r_off_s, ptr @.g_t_i32)
  %r_pidx = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_p32)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %s_vr)
  call void @gm_put_str(ptr %ctx, ptr %st_dst)
  call void @gm_put_reg(ptr %ctx, i64 %r_pidx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %nsi = add i64 %si, 1
  br label %st_loop

st_done:
  ; else branch for frontier overflow
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %r_ov1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_ci9 = call i64 @gm_emit_const_idx(ptr %ctx, i64 9)
  %r_ov_o = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ov_o)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_max1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ov1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci9)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ; close scf.if %r_new
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ; close scf.if %r_vmay (non-atomic visited pre-check)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ; else branch for bitset range overflow
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %r_ov2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_ci9b = call i64 @gm_emit_const_idx(ptr %ctx, i64 9)
  %r_ov_o2 = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ov_o2)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_max1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ov2)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci9b)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %commit_ret_gen

commit_ret_gen:
  ; return gen_in + 1 (closing scf.if for CONSTRAINT if active)
  %r_g1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_gout = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %gen_in, i64 %r_g1, ptr @.g_t_i32)
  br i1 %has_cn, label %close_cn_if, label %ret_gout
close_cn_if:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_gout)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ret i64 %cn_res_v
ret_gout:
  ret i64 %r_gout

fail:
  ret i64 -1
}

; =============================================================================
; Action Lowering (Continuation-Passing over Conjunction Arrays)
; Lowered purely to structured scf.if / scf.for threading %gen_cnt (i32).
; =============================================================================
define internal i64 @gm_emit_action_seq(ptr %ctx, ptr %nodes, i64 %idx, i64 %cnt, i32 %is_init, i64 %gen_in) {
entry:
  %done = icmp sge i64 %idx, %cnt
  br i1 %done, label %leaf, label %step
leaf:
  %r_com = call i64 @gm_emit_commit_state(ptr %ctx, i64 %gen_in)
  ret i64 %r_com
step:
  %slot = getelementptr inbounds ptr, ptr %nodes, i64 %idx
  %n = load ptr, ptr %slot, align 8
  %nidx = add i64 %idx, 1
  %r = call i64 @gm_emit_action_one(ptr %ctx, ptr %n, ptr %nodes, i64 %nidx, i64 %cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r
}

; Helper: assign UNCHANGED target (single var, tuple <<v1,v2>>, or 0-arg op like `vars`)
define internal i32 @gm_apply_unchanged(ptr %ctx, ptr %target) {
entry:
  %is_n = icmp eq ptr %target, null
  br i1 %is_n, label %fail, label %chk
chk:
  %k = load i32, ptr %target, align 4
  %is_tup = icmp eq i32 %k, 26
  br i1 %is_tup, label %do_tup, label %chk_id
do_tup:
  %p_it = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  br label %tloop
tloop:
  %i = phi i64 [ 0, %do_tup ], [ %ni, %tstep_ok ]
  %td = icmp sge i64 %i, %cnt
  br i1 %td, label %ok, label %tstep
tstep:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %i
  %sub = load ptr, ptr %sp, align 8
  %r = call i32 @gm_apply_unchanged(ptr %ctx, ptr %sub)
  %rok = icmp eq i32 %r, 0
  br i1 %rok, label %tstep_ok, label %fail
tstep_ok:
  %ni = add i64 %i, 1
  br label %tloop
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %fail
do_id:
  %p_s = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %p_nv_u = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv_u = load i32, ptr %p_nv_u, align 4
  %nv_u64 = sext i32 %nv_u to i64
  br label %u_sloop
u_sloop:
  %usi = phi i64 [ 0, %do_id ], [ %nusi, %u_snext ]
  %ufnd = phi i32 [ 0, %do_id ], [ %nufnd, %u_snext ]
  %usd = icmp sge i64 %usi, %nv_u64
  br i1 %usd, label %u_sdone, label %u_sstep
u_sstep:
  %usvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %usi
  %usv = load i32, ptr %usvp, align 4
  %useq = icmp eq i32 %usv, %s
  br i1 %useq, label %u_scopy, label %u_snext
u_scopy:
  %crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %usi
  %cr = load i64, ptr %crp, align 8
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %usi
  store i64 %cr, ptr %nrp, align 8
  br label %u_snext
u_snext:
  %nufnd = phi i32 [ %ufnd, %u_sstep ], [ 1, %u_scopy ]
  %nusi = add i64 %usi, 1
  br label %u_sloop
u_sdone:
  %u_hit = icmp ne i32 %ufnd, 0
  br i1 %u_hit, label %ok, label %try_op
try_op:
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %try_op2, label %fail
try_op2:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ro = call i32 @gm_apply_unchanged(ptr %ctx, ptr %ob)
  ret i32 %ro
ok:
  ret i32 0
fail:
  ret i32 -1
}

; Helper: detect if Init AST has a range/record/exists loop (eligible for parallel init_wg=64)
define internal i32 @gm_has_init_loop(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 12
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret0, label %chk
chk:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret0 [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 12, label %k_andl
    i32 20, label %k_q
  ]
k_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id2, label %ret0
k_id2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id3, label %ret0
k_id3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd = add i32 %depth, 1
  %ro = call i32 @gm_has_init_loop(ptr %ctx, ptr %ob, i32 %nd)
  ret i32 %ro
k_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %is_in = icmp eq i32 %bo, 18
  br i1 %is_in, label %ret1, label %kb_and
kb_and:
  %is_a = icmp eq i32 %bo, 1
  br i1 %is_a, label %kb_a2, label %ret0
kb_a2:
  %nd2 = add i32 %depth, 1
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call i32 @gm_has_init_loop(ptr %ctx, ptr %c0, i32 %nd2)
  %h0 = icmp ne i32 %r0, 0
  br i1 %h0, label %ret1, label %kb_a3
kb_a3:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %r1 = call i32 @gm_has_init_loop(ptr %ctx, ptr %c1, i32 %nd2)
  ret i32 %r1
k_andl:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %nd3 = add i32 %depth, 1
  br label %al_loop
al_loop:
  %ai = phi i64 [ 0, %k_andl ], [ %nai, %al_next ]
  %ad = icmp sge i64 %ai, %cnt
  br i1 %ad, label %ret0, label %al_step
al_step:
  %asp = getelementptr inbounds ptr, ptr %it, i64 %ai
  %an = load ptr, ptr %asp, align 8
  %ar = call i32 @gm_has_init_loop(ptr %ctx, ptr %an, i32 %nd3)
  %ah = icmp ne i32 %ar, 0
  br i1 %ah, label %ret1, label %al_next
al_next:
  %nai = add i64 %ai, 1
  br label %al_loop
k_q:
  %p_qo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qo = load i32, ptr %p_qo, align 4
  %is_ex = icmp eq i32 %qo, 2
  br i1 %is_ex, label %ret1, label %ret0
ret1:
  ret i32 1
ret0:
  ret i32 0
}

; Helper: emit scf.for header (returns 1 if wrapped in parallel scf.if guard, else 0)
define internal i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lox, i64 %r_hix, i64 %r_acc, i64 %gen_in) {
entry:
  %p_arm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 33
  %arm = load i32, ptr %p_arm, align 4
  %is_par = icmp ne i32 %arm, 0
  br i1 %is_par, label %do_par, label %do_ser
do_par:
  store i32 0, ptr %p_arm, align 4
  %r_plox = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_plox)
  call void @gm_put_str(ptr %ctx, ptr @.g_op_add)
  call void @gm_put_reg(ptr %ctx, i64 %r_lox)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_str(ptr %ctx, ptr @.g_par_gid)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_idx)
  %r_inrng = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_plox, i64 %r_hix, ptr @.g_t_idx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_res)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_inrng)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_inner = call i64 @gm_new_reg(ptr %ctx)
  %p_inn = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 34
  store i64 %r_inner, ptr %p_inn, align 8
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_inner)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for1)
  call void @gm_put_i64(ptr %ctx, i64 %r_iv)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %r_plox)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for3)
  call void @gm_put_reg(ptr %ctx, i64 %r_hix)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for4)
  call void @gm_put_str(ptr %ctx, ptr @.g_par_nt)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for5)
  call void @gm_put_reg(ptr %ctx, i64 %r_acc)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for6)
  ret i32 1
do_ser:
  %r_stx = call i64 @gm_emit_const_idx(ptr %ctx, i64 1)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_res)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for1)
  call void @gm_put_i64(ptr %ctx, i64 %r_iv)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %r_lox)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for3)
  call void @gm_put_reg(ptr %ctx, i64 %r_hix)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for4)
  call void @gm_put_reg(ptr %ctx, i64 %r_stx)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for5)
  call void @gm_put_reg(ptr %ctx, i64 %r_acc)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for6)
  ret i32 0
}

define internal void @gm_emit_for_end(ptr %ctx, i64 %r_body, i64 %gen_in, i32 %was_par) {
entry:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_body)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  %is_p = icmp ne i32 %was_par, 0
  br i1 %is_p, label %close_if, label %done
close_if:
  %p_inn = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 34
  %r_inn = load i64, ptr %p_inn, align 8
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_inn)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %done
done:
  ret void
}

; Recursive helper: emit nested scf.for loops over all fields of `rec_set` for `var_sym \in {alias \in rec_set : pred}`
define internal i64 @gm_emit_rec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %fidx, i32 %alias_sym, ptr %pred, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %p_fi = getelementptr inbounds %AstNode, ptr %rec_set, i32 0, i32 8
  %fi = load ptr, ptr %p_fi, align 8
  %p_fc = getelementptr inbounds %AstNode, ptr %rec_set, i32 0, i32 9
  %fc = load i64, ptr %p_fc, align 8
  %done = icmp sge i64 %fidx, %fc
  br i1 %done, label %at_leaf, label %do_field
at_leaf:
  %has_p = icmp ne ptr %pred, null
  br i1 %has_p, label %do_pred, label %do_cont
do_pred:
  %p_ras = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 28
  %p_rav = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 29
  store i32 %alias_sym, ptr %p_ras, align 4
  store i32 %var_sym, ptr %p_rav, align 4
  %r_gd = call i64 @gm_emit_i1(ptr %ctx, ptr %pred, i32 1)
  store i32 0, ptr %p_ras, align 4
  store i32 0, ptr %p_rav, align 4
  %ok_gd = icmp sge i64 %r_gd, 0
  br i1 %ok_gd, label %do_pred_if, label %fail
do_pred_if:
  %r_gres = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_gres)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_gd)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_gc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_gc = icmp sge i64 %r_gc, 0
  br i1 %ok_gc, label %do_pred_end, label %fail
do_pred_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_gc)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ret i64 %r_gres
do_cont:
  %r_cc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_cc
do_field:
  %fsp = getelementptr inbounds ptr, ptr %fi, i64 %fidx
  %fnode = load ptr, ptr %fsp, align 8
  %p_fs = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fs = load i32, ptr %p_fs, align 4
  %slot = call i32 @gm_find_slot(ptr %ctx, i32 %var_sym, i32 %fs)
  %sok = icmp sge i32 %slot, 0
  br i1 %sok, label %df2, label %fail
df2:
  %p_fd = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %fd = load ptr, ptr %p_fd, align 8
  %p_lo = getelementptr inbounds %AstNode, ptr %fd, i32 0, i32 5
  %lo = load ptr, ptr %p_lo, align 8
  %p_hi = getelementptr inbounds %AstNode, ptr %fd, i32 0, i32 6
  %hi = load ptr, ptr %p_hi, align 8
  %r_lo = call i64 @gm_emit_i32(ptr %ctx, ptr %lo, i32 0)
  %r_hi = call i64 @gm_emit_i32(ptr %ctx, ptr %hi, i32 0)
  %ok1 = icmp sge i64 %r_lo, 0
  %ok2 = icmp sge i64 %r_hi, 0
  %ok12 = and i1 %ok1, %ok2
  br i1 %ok12, label %df_emit, label %fail
df_emit:
  %r_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_hi1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hi, i64 %r_c1, ptr @.g_t_i32)
  %r_lox = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_lo)
  %r_hix = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hi1)
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  %r_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_acc = call i64 @gm_new_reg(ptr %ctx)
  %wp_rec = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lox, i64 %r_hix, i64 %r_acc, i64 %gen_in)
  %r_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_iv)
  %sl64 = sext i32 %slot to i64
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sl64
  store i64 %r_iv32, ptr %nrp, align 8
  %nfidx = add i64 %fidx, 1
  %r_sub = call i64 @gm_emit_rec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %nfidx, i32 %alias_sym, ptr %pred, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_acc)
  store i64 -1, ptr %nrp, align 8
  %ok_sub = icmp sge i64 %r_sub, 0
  br i1 %ok_sub, label %df_end, label %fail
df_end:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_sub, i64 %gen_in, i32 %wp_rec)
  ret i64 %r_res
fail:
  ret i64 -1
}

; Recursive helper: emit nested scf.for loops (or enum unroll) for \E x1, x2 \in D1, y \in D2 : body
define internal i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %bidx, i64 %vidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %done = icmp sge i64 %bidx, %bcnt
  br i1 %done, label %at_body, label %do_bound
at_body:
  %r_b = call i64 @gm_emit_action_one(ptr %ctx, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_b
do_bound:
  %bsp = getelementptr inbounds ptr, ptr %bounds, i64 %bidx
  %eb0 = load ptr, ptr %bsp, align 8
  %p_ebvc = getelementptr inbounds %AstNode, ptr %eb0, i32 0, i32 9
  %ebvc = load i64, ptr %p_ebvc, align 8
  %eb_multi = icmp sgt i64 %ebvc, 0
  br i1 %eb_multi, label %eb_get_mv, label %eb_get_sv
eb_get_mv:
  %p_ebi = getelementptr inbounds %AstNode, ptr %eb0, i32 0, i32 8
  %ebi = load ptr, ptr %p_ebi, align 8
  %ebsp_m = getelementptr inbounds i32, ptr %ebi, i64 %vidx
  %esym_m = load i32, ptr %ebsp_m, align 4
  %nvidx_m = add i64 %vidx, 1
  %mv_end = icmp sge i64 %nvidx_m, %ebvc
  %nbidx_m2 = add i64 %bidx, 1
  %next_b_m = select i1 %mv_end, i64 %nbidx_m2, i64 %bidx
  %next_v_m = select i1 %mv_end, i64 0, i64 %nvidx_m
  br label %eb_dom
eb_get_sv:
  %p_esym_s = getelementptr inbounds %AstNode, ptr %eb0, i32 0, i32 1
  %esym_s = load i32, ptr %p_esym_s, align 4
  %next_b_s = add i64 %bidx, 1
  br label %eb_dom
eb_dom:
  %esym = phi i32 [ %esym_m, %eb_get_mv ], [ %esym_s, %eb_get_sv ]
  %nbidx = phi i64 [ %next_b_m, %eb_get_mv ], [ %next_b_s, %eb_get_sv ]
  %nvidx = phi i64 [ %next_v_m, %eb_get_mv ], [ 0, %eb_get_sv ]
  %p_edom = getelementptr inbounds %AstNode, ptr %eb0, i32 0, i32 5
  %edom = load ptr, ptr %p_edom, align 8
  %ed_nn = icmp ne ptr %edom, null
  br i1 %ed_nn, label %db2, label %fail
db2:
  %eslo_p = alloca i64, align 8
  %eshi_p = alloca i64, align 8
  %es_ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %edom, ptr %eslo_p, ptr %eshi_p, i32 0)
  %es_b = icmp ne i32 %es_ok, 0
  br i1 %es_b, label %db_sdom, label %db_dyn
db_sdom:
  %eslv = load i64, ptr %eslo_p, align 8
  %eshv = load i64, ptr %eshi_p, align 8
  %r_eslo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %eslv)
  %r_eshi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %eshv)
  br label %db_chk_loc
db_dyn:
  %edk = load i32, ptr %edom, align 4
  %ed_enum = icmp eq i32 %edk, 23
  br i1 %ed_enum, label %db_enum, label %db_chk_bin
db_enum:
  ; Non-contiguous finite set enum {e1, e2, ...}: unroll over items[0..scnt-1]
  %p_se_it = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 8
  %se_it = load ptr, ptr %p_se_it, align 8
  %p_se_cnt = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 9
  %se_cnt = load i64, ptr %p_se_cnt, align 8
  %se_ok1 = icmp sgt i64 %se_cnt, 0
  %se_ok2 = icmp sle i64 %se_cnt, 16
  %se_ok = and i1 %se_ok1, %se_ok2
  br i1 %se_ok, label %db_enum_loc, label %fail
db_enum_loc:
  %p_enl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %enl = load i32, ptr %p_enl, align 4
  %enl_ok = icmp slt i32 %enl, 16
  br i1 %enl_ok, label %db_enum_loop, label %fail
db_enum_loop:
  %eki = phi i64 [ 0, %db_enum_loc ], [ %neki, %db_enum_next ]
  %eg_cur = phi i64 [ %gen_in, %db_enum_loc ], [ %eg_nxt, %db_enum_next ]
  %ekd = icmp sge i64 %eki, %se_cnt
  br i1 %ekd, label %db_enum_done, label %db_enum_step
db_enum_step:
  %ek_p = getelementptr inbounds ptr, ptr %se_it, i64 %eki
  %ek_n = load ptr, ptr %ek_p, align 8
  %r_ekv = call i64 @gm_emit_i32(ptr %ctx, ptr %ek_n, i32 0)
  %ekv_ok = icmp sge i64 %r_ekv, 0
  br i1 %ekv_ok, label %db_enum_bind, label %fail
db_enum_bind:
  %enl64 = sext i32 %enl to i64
  %elsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %enl64
  store i32 %esym, ptr %elsp, align 4
  %elrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %enl64
  store i64 %r_ekv, ptr %elrp, align 8
  %enl1 = add i32 %enl, 1
  store i32 %enl1, ptr %p_enl, align 4
  %eg_nxt = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %eg_cur)
  store i32 %enl, ptr %p_enl, align 4
  %eg_ok = icmp sge i64 %eg_nxt, 0
  br i1 %eg_ok, label %db_enum_next, label %fail
db_enum_next:
  %neki = add i64 %eki, 1
  br label %db_enum_loop
db_enum_done:
  ret i64 %eg_cur
db_chk_bin:
  %ed_bin = icmp eq i32 %edk, 11
  br i1 %ed_bin, label %db3, label %fail
db3:
  %p_edbo = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 1
  %edbo = load i32, ptr %p_edbo, align 4
  %ed_dd = icmp eq i32 %edbo, 17
  br i1 %ed_dd, label %db4, label %fail
db4:
  %p_elo = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 5
  %elo = load ptr, ptr %p_elo, align 8
  %p_ehi = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 6
  %ehi = load ptr, ptr %p_ehi, align 8
  %r_elo0 = call i64 @gm_emit_i32(ptr %ctx, ptr %elo, i32 0)
  %r_ehi0 = call i64 @gm_emit_i32(ptr %ctx, ptr %ehi, i32 0)
  %ok_el = icmp sge i64 %r_elo0, 0
  %ok_eh = icmp sge i64 %r_ehi0, 0
  %ok_elh = and i1 %ok_el, %ok_eh
  br i1 %ok_elh, label %db_chk_loc, label %fail
db_chk_loc:
  %r_elo = phi i64 [ %r_eslo, %db_sdom ], [ %r_elo0, %db4 ]
  %r_ehi = phi i64 [ %r_eshi, %db_sdom ], [ %r_ehi0, %db4 ]
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %nl_fits = icmp slt i32 %nl, 16
  br i1 %nl_fits, label %db_emit, label %fail
db_emit:
  %r_ec1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_ehi1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_ehi, i64 %r_ec1, ptr @.g_t_i32)
  %r_elo_x = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_elo)
  %r_ehi_x = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_ehi1)
  %r_eres = call i64 @gm_new_reg(ptr %ctx)
  %r_eiv  = call i64 @gm_new_reg(ptr %ctx)
  %r_eacc = call i64 @gm_new_reg(ptr %ctx)
  %wp_ex = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_eres, i64 %r_eiv, i64 %r_elo_x, i64 %r_ehi_x, i64 %r_eacc, i64 %gen_in)
  %r_eiv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_eiv)
  %nl64 = sext i32 %nl to i64
  %lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %nl64
  store i32 %esym, ptr %lsp, align 4
  %lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %nl64
  store i64 %r_eiv32, ptr %lrp, align 8
  %nl1 = add i32 %nl, 1
  store i32 %nl1, ptr %p_nl, align 4
  %r_eb = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_eacc)
  store i32 %nl, ptr %p_nl, align 4
  %ok_eb = icmp sge i64 %r_eb, 0
  br i1 %ok_eb, label %db_end, label %fail
db_end:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_eb, i64 %gen_in, i32 %wp_ex)
  ret i64 %r_eres
fail:
  ret i64 -1
}

; Lower a single action node `node` followed by continuation `rest[r_idx .. r_cnt-1]`.
define internal i64 @gm_emit_action_one(ptr %ctx, ptr %node, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %as_guard [
    i32 4,  label %a_ident
    i32 11, label %a_bin
    i32 12, label %a_and_list
    i32 13, label %a_or_list
    i32 14, label %a_if
    i32 18, label %a_unchanged
    i32 20, label %a_exists
    i32 40, label %a_call
  ]

a_call:
  %acb_p = alloca ptr, align 8
  %aonl_p = alloca i32, align 4
  %abr_c = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 0, ptr %acb_p, ptr %aonl_p)
  %aok_bc = icmp eq i32 %abr_c, 0
  br i1 %aok_bc, label %a_call_go, label %fail
a_call_go:
  %acb = load ptr, ptr %acb_p, align 8
  %aonl = load i32, ptr %aonl_p, align 4
  %arc_res = call i64 @gm_emit_action_one(ptr %ctx, ptr %acb, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ap_nl_c = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  store i32 %aonl, ptr %ap_nl_c, align 4
  ret i64 %arc_res

a_ident:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %a_ident2, label %as_guard
a_ident2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %a_ident3, label %fail
a_ident3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %r_id = call i64 @gm_emit_action_one(ptr %ctx, ptr %ob, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_id

a_and_list:
  %p_ait = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ait = load ptr, ptr %p_ait, align 8
  %p_acnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %acnt = load i64, ptr %p_acnt, align 8
  ; Build combined array [ait[0..acnt-1], rest[r_idx..r_cnt-1]] on stack (max 64)
  %rem = sub i64 %r_cnt, %r_idx
  %tot = add i64 %acnt, %rem
  %fits = icmp sle i64 %tot, 64
  br i1 %fits, label %a_and_copy, label %fail
a_and_copy:
  %comb = alloca [64 x ptr], align 8
  br label %a_c1
a_c1:
  %i1 = phi i64 [ 0, %a_and_copy ], [ %ni1, %a_c1_s ]
  %d1 = icmp sge i64 %i1, %acnt
  br i1 %d1, label %a_c2, label %a_c1_s
a_c1_s:
  %s1 = getelementptr inbounds ptr, ptr %ait, i64 %i1
  %v1 = load ptr, ptr %s1, align 8
  %p1 = getelementptr inbounds [64 x ptr], ptr %comb, i64 0, i64 %i1
  store ptr %v1, ptr %p1, align 8
  %ni1 = add i64 %i1, 1
  br label %a_c1
a_c2:
  %i2 = phi i64 [ 0, %a_c1 ], [ %ni2, %a_c2_s ]
  %d2 = icmp sge i64 %i2, %rem
  br i1 %d2, label %a_c_run, label %a_c2_s
a_c2_s:
  %ri = add i64 %r_idx, %i2
  %s2 = getelementptr inbounds ptr, ptr %rest, i64 %ri
  %v2 = load ptr, ptr %s2, align 8
  %wi = add i64 %acnt, %i2
  %p2 = getelementptr inbounds [64 x ptr], ptr %comb, i64 0, i64 %wi
  store ptr %v2, ptr %p2, align 8
  %ni2 = add i64 %i2, 1
  br label %a_c2
a_c_run:
  %r_al = call i64 @gm_emit_action_seq(ptr %ctx, ptr %comb, i64 0, i64 %tot, i32 %is_init, i64 %gen_in)
  ret i64 %r_al

a_or_list:
  %p_oit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oit = load ptr, ptr %p_oit, align 8
  %p_ocnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ocnt = load i64, ptr %p_ocnt, align 8
  ; Save nxt_regs snapshot so each disjunct starts from the same partial assignment
  %saved_nr = alloca [16 x i64], align 8
  %p_nrs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  br label %save_or
save_or:
  %si = phi i64 [ 0, %a_or_list ], [ %nsi, %save_or_s ]
  %sd = icmp sge i64 %si, 16
  br i1 %sd, label %or_loop, label %save_or_s
save_or_s:
  %sp_src = getelementptr inbounds [16 x i64], ptr %p_nrs, i64 0, i64 %si
  %sv = load i64, ptr %sp_src, align 8
  %sp_dst = getelementptr inbounds [16 x i64], ptr %saved_nr, i64 0, i64 %si
  store i64 %sv, ptr %sp_dst, align 8
  %nsi = add i64 %si, 1
  br label %save_or
or_loop:
  %oi = phi i64 [ 0, %save_or ], [ %noi, %or_next ]
  %gcur = phi i64 [ %gen_in, %save_or ], [ %gnxt, %or_next ]
  %odone = icmp sge i64 %oi, %ocnt
  br i1 %odone, label %or_done, label %or_restore
or_restore:
  %ri_r = phi i64 [ 0, %or_loop ], [ %nri_r, %or_rest_s ]
  %rd_r = icmp sge i64 %ri_r, 16
  br i1 %rd_r, label %or_run, label %or_rest_s
or_rest_s:
  %rs_src = getelementptr inbounds [16 x i64], ptr %saved_nr, i64 0, i64 %ri_r
  %rv_r = load i64, ptr %rs_src, align 8
  %rs_dst = getelementptr inbounds [16 x i64], ptr %p_nrs, i64 0, i64 %ri_r
  store i64 %rv_r, ptr %rs_dst, align 8
  %nri_r = add i64 %ri_r, 1
  br label %or_restore
or_run:
  %oslot = getelementptr inbounds ptr, ptr %oit, i64 %oi
  %onode = load ptr, ptr %oslot, align 8
  %gnxt = call i64 @gm_emit_action_one(ptr %ctx, ptr %onode, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gcur)
  %ok_o = icmp sge i64 %gnxt, 0
  br i1 %ok_o, label %or_next, label %fail
or_next:
  %noi = add i64 %oi, 1
  br label %or_loop
or_done:
  ret i64 %gcur

a_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %p_bl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %p_bl, align 8
  %p_br = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %p_br, align 8
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %ab_and, label %ab_chk_or
ab_and:
  ; Conjunction: bl /\ brn followed by rest
  %rem_b = sub i64 %r_cnt, %r_idx
  %tot_b = add i64 %rem_b, 2
  %fits_b = icmp sle i64 %tot_b, 64
  br i1 %fits_b, label %ab_and_go, label %fail
ab_and_go:
  %comb_b = alloca [64 x ptr], align 8
  store ptr %bl, ptr %comb_b, align 8
  %cb1 = getelementptr inbounds [64 x ptr], ptr %comb_b, i64 0, i64 1
  store ptr %brn, ptr %cb1, align 8
  br label %ab_c
ab_c:
  %bi = phi i64 [ 0, %ab_and_go ], [ %nbi, %ab_cs ]
  %bd = icmp sge i64 %bi, %rem_b
  br i1 %bd, label %ab_run, label %ab_cs
ab_cs:
  %bri = add i64 %r_idx, %bi
  %bs = getelementptr inbounds ptr, ptr %rest, i64 %bri
  %bv = load ptr, ptr %bs, align 8
  %bwi = add i64 %bi, 2
  %bp = getelementptr inbounds [64 x ptr], ptr %comb_b, i64 0, i64 %bwi
  store ptr %bv, ptr %bp, align 8
  %nbi = add i64 %bi, 1
  br label %ab_c
ab_run:
  %r_ba = call i64 @gm_emit_action_seq(ptr %ctx, ptr %comb_b, i64 0, i64 %tot_b, i32 %is_init, i64 %gen_in)
  ret i64 %r_ba

ab_chk_or:
  %is_or = icmp eq i32 %bo, 2
  br i1 %is_or, label %ab_or, label %ab_chk_eq
ab_or:
  %pair_o = alloca [2 x ptr], align 8
  store ptr %bl, ptr %pair_o, align 8
  %po1 = getelementptr inbounds [2 x ptr], ptr %pair_o, i64 0, i64 1
  store ptr %brn, ptr %po1, align 8
  %fake_or = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %fake_or, i8 0, i64 64)
  store i32 13, ptr %fake_or, align 4
  %p_foi = getelementptr inbounds %AstNode, ptr %fake_or, i32 0, i32 8
  store ptr %pair_o, ptr %p_foi, align 8
  %p_foc = getelementptr inbounds %AstNode, ptr %fake_or, i32 0, i32 9
  store i64 2, ptr %p_foc, align 8
  %r_bo = call i64 @gm_emit_action_one(ptr %ctx, ptr %fake_or, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_bo

ab_chk_eq:
  ; Assignment x' = expr (or x = expr in Init)
  %is_eq = icmp eq i32 %bo, 5
  br i1 %is_eq, label %ab_eq_chk_lhs, label %ab_chk_in
ab_eq_chk_lhs:
  %lk = load i32, ptr %bl, align 4
  %l_pr = icmp eq i32 %lk, 5
  %l_id = icmp eq i32 %lk, 4
  %in_b = icmp ne i32 %is_init, 0
  %l_init_id = and i1 %l_id, %in_b
  %is_asgn = or i1 %l_pr, %l_init_id
  br i1 %is_asgn, label %ab_eq_var, label %as_guard
ab_eq_var:
  br i1 %l_pr, label %ab_eq_unw, label %ab_eq_id
ab_eq_unw:
  %p_plc = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 5
  %plc = load ptr, ptr %p_plc, align 8
  br label %ab_eq_id
ab_eq_id:
  %vnode = phi ptr [ %bl, %ab_eq_var ], [ %plc, %ab_eq_unw ]
  %p_vs = getelementptr inbounds %AstNode, ptr %vnode, i32 0, i32 1
  %vs = load i32, ptr %p_vs, align 4
  ; Check for flat-record/func EXCEPT: v' = [v EXCEPT !.f1 = e1, ...] / [v EXCEPT ![i] = e]
  %brk_ex = load i32, ptr %brn, align 4
  %is_ex = icmp eq i32 %brk_ex, 37
  br i1 %is_ex, label %ab_eq_except, label %ab_eq_chk_fdef
ab_eq_chk_fdef:
  ; Check for flattened function construction: v = [x \in D |-> body] (AST_FUNC_DEF = 34)
  %is_fdef = icmp eq i32 %brk_ex, 34
  br i1 %is_fdef, label %ab_eq_fdef, label %ab_eq_plain
ab_eq_fdef:
  %p_fdbi = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %fdbi = load ptr, ptr %p_fdbi, align 8
  %p_fdbc = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %fdbc = load i64, ptr %p_fdbc, align 8
  %fd_is1 = icmp eq i64 %fdbc, 1
  br i1 %fd_is1, label %ab_fd2, label %fail
ab_fd2:
  %fdb0 = load ptr, ptr %fdbi, align 8
  %p_fdbs = getelementptr inbounds %AstNode, ptr %fdb0, i32 0, i32 1
  %fdbs = load i32, ptr %p_fdbs, align 4
  %p_fdbody = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %fdbody = load ptr, ptr %p_fdbody, align 8
  %fd_save = alloca [16 x i64], align 8
  %p_fdnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fdnv = load i32, ptr %p_fdnv, align 4
  %fdnv64 = sext i32 %fdnv to i64
  %p_fdnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %fdnl = load i32, ptr %p_fdnl, align 4
  %fdnl_ok = icmp slt i32 %fdnl, 16
  br i1 %fdnl_ok, label %ab_fd_loop, label %fail
ab_fd_loop:
  %fdi = phi i64 [ 0, %ab_fd2 ], [ %nfdi, %ab_fd_next ]
  %fdd = icmp sge i64 %fdi, %fdnv64
  br i1 %fdd, label %ab_fd_run, label %ab_fd_step
ab_fd_step:
  %fd_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fdi
  %fd_ov = load i64, ptr %fd_np, align 8
  %fd_sp = getelementptr inbounds [16 x i64], ptr %fd_save, i64 0, i64 %fdi
  store i64 %fd_ov, ptr %fd_sp, align 8
  %fd_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fdi
  %fd_vs = load i32, ptr %fd_vp, align 4
  %fd_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %fdi
  %fd_fs = load i32, ptr %fd_fp, align 4
  %fd_m1 = icmp eq i32 %fd_vs, %vs
  %fd_m2 = icmp slt i32 %fd_fs, 0
  %fd_m = and i1 %fd_m1, %fd_m2
  br i1 %fd_m, label %ab_fd_eval, label %ab_fd_next
ab_fd_eval:
  %fd_neg = sub i32 0, %fd_fs
  %fd_k32 = sub i32 %fd_neg, 1
  %fd_k64 = sext i32 %fd_k32 to i64
  %fd_dlop = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %fdi
  %fd_dlo = load i64, ptr %fd_dlop, align 8
  %fd_dv = add i64 %fd_dlo, %fd_k64
  %r_fddv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fd_dv)
  %fdnl64 = sext i32 %fdnl to i64
  %fd_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %fdnl64
  store i32 %fdbs, ptr %fd_lsp, align 4
  %fd_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %fdnl64
  store i64 %r_fddv, ptr %fd_lrp, align 8
  %fdnl1 = add i32 %fdnl, 1
  store i32 %fdnl1, ptr %p_fdnl, align 4
  %r_fdv = call i64 @gm_emit_i32(ptr %ctx, ptr %fdbody, i32 0)
  store i32 %fdnl, ptr %p_fdnl, align 4
  %fd_vok = icmp sge i64 %r_fdv, 0
  br i1 %fd_vok, label %ab_fd_st, label %fail
ab_fd_st:
  store i64 %r_fdv, ptr %fd_np, align 8
  br label %ab_fd_next
ab_fd_next:
  %nfdi = add i64 %fdi, 1
  br label %ab_fd_loop
ab_fd_run:
  %r_fdc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %ab_fd_rs
ab_fd_rs:
  %fdrj = phi i64 [ 0, %ab_fd_run ], [ %nfdrj, %ab_fd_rss ]
  %fdrd = icmp sge i64 %fdrj, %fdnv64
  br i1 %fdrd, label %ab_fd_ret, label %ab_fd_rss
ab_fd_rss:
  %fdrs = getelementptr inbounds [16 x i64], ptr %fd_save, i64 0, i64 %fdrj
  %fdrv = load i64, ptr %fdrs, align 8
  %fdrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fdrj
  store i64 %fdrv, ptr %fdrp, align 8
  %nfdrj = add i64 %fdrj, 1
  br label %ab_fd_rs
ab_fd_ret:
  ret i64 %r_fdc
ab_eq_except:
  %p_exb = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %exb = load ptr, ptr %p_exb, align 8
  %exb_k = load i32, ptr %exb, align 4
  %exb_id = icmp eq i32 %exb_k, 4
  br i1 %exb_id, label %ab_ex2, label %fail
ab_ex2:
  %p_exbs = getelementptr inbounds %AstNode, ptr %exb, i32 0, i32 1
  %exbs = load i32, ptr %p_exbs, align 4
  %ex_same = icmp eq i32 %exbs, %vs
  br i1 %ex_same, label %ab_ex3, label %fail
ab_ex3:
  ; Save nxt_regs, initialize all slots of `vs` from cur_regs
  %ex_save = alloca [16 x i64], align 8
  %p_exnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %exnv = load i32, ptr %p_exnv, align 4
  %exnv64 = sext i32 %exnv to i64
  br label %ex_init_l
ex_init_l:
  %exi = phi i64 [ 0, %ab_ex3 ], [ %nexi, %ex_init_n ]
  %exd = icmp sge i64 %exi, %exnv64
  br i1 %exd, label %ex_specs, label %ex_init_s
ex_init_s:
  %exnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %exi
  %exov = load i64, ptr %exnp, align 8
  %exsp = getelementptr inbounds [16 x i64], ptr %ex_save, i64 0, i64 %exi
  store i64 %exov, ptr %exsp, align 8
  %exvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %exi
  %exv = load i32, ptr %exvp, align 4
  %exm = icmp eq i32 %exv, %vs
  br i1 %exm, label %ex_cp, label %ex_init_n
ex_cp:
  %excp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %exi
  %excv = load i64, ptr %excp, align 8
  store i64 %excv, ptr %exnp, align 8
  br label %ex_init_n
ex_init_n:
  %nexi = add i64 %exi, 1
  br label %ex_init_l
ex_specs:
  %p_exsi = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %exsi = load ptr, ptr %p_exsi, align 8
  %p_exsc = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %exsc = load i64, ptr %p_exsc, align 8
  br label %exs_l
exs_l:
  %esi = phi i64 [ 0, %ex_specs ], [ %nesi, %exs_ok ], [ %nesi_f, %exs_fn_done ]
  %esd = icmp sge i64 %esi, %exsc
  br i1 %esd, label %ex_run, label %exs_step
exs_step:
  %essp = getelementptr inbounds ptr, ptr %exsi, i64 %esi
  %spn = load ptr, ptr %essp, align 8
  %p_sppi = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 8
  %sppi = load ptr, ptr %p_sppi, align 8
  %p_sppc = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 9
  %sppc = load i64, ptr %p_sppc, align 8
  %pc_is1 = icmp eq i64 %sppc, 1
  br i1 %pc_is1, label %exs_s2, label %fail
exs_s2:
  %pn0 = load ptr, ptr %sppi, align 8
  %pn0_k = load i32, ptr %pn0, align 4
  %pn0_is_fld = icmp eq i32 %pn0_k, 32
  br i1 %pn0_is_fld, label %exs_rec_fld, label %exs_fn_idx
exs_rec_fld:
  %p_fsym_e = getelementptr inbounds %AstNode, ptr %pn0, i32 0, i32 1
  %fsym_e = load i32, ptr %p_fsym_e, align 4
  %eslot = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 %fsym_e)
  %esok = icmp sge i32 %eslot, 0
  br i1 %esok, label %exs_s3, label %fail
exs_fn_idx:
  ; Flattened function EXCEPT ![idx] = val -> branch-free arith.select over slots of vs
  %r_exidx = call i64 @gm_emit_i32(ptr %ctx, ptr %pn0, i32 0)
  %ok_exidx = icmp sge i64 %r_exidx, 0
  br i1 %ok_exidx, label %exs_fn_loop, label %fail
exs_fn_loop:
  %efi = phi i64 [ 0, %exs_fn_idx ], [ %nefi, %exs_fn_next ]
  %efd_l = icmp sge i64 %efi, %exnv64
  br i1 %efd_l, label %exs_fn_done, label %exs_fn_step
exs_fn_step:
  %ef_vp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %efi
  %ef_vs2 = load i32, ptr %ef_vp2, align 4
  %ef_fp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %efi
  %ef_fs2 = load i32, ptr %ef_fp2, align 4
  %ef_m1 = icmp eq i32 %ef_vs2, %vs
  %ef_m2 = icmp slt i32 %ef_fs2, 0
  %ef_m = and i1 %ef_m1, %ef_m2
  br i1 %ef_m, label %exs_fn_upd, label %exs_fn_next
exs_fn_upd:
  %ef_nrp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %efi
  %ef_old = load i64, ptr %ef_nrp2, align 8
  %p_at_ef = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 %ef_old, ptr %p_at_ef, align 8
  %p_spv_f = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 5
  %spv_f = load ptr, ptr %p_spv_f, align 8
  %r_ef_nv = call i64 @gm_emit_i32(ptr %ctx, ptr %spv_f, i32 0)
  store i64 -1, ptr %p_at_ef, align 8
  %ok_efnv = icmp sge i64 %r_ef_nv, 0
  br i1 %ok_efnv, label %exs_fn_sel, label %fail
exs_fn_sel:
  %ef_neg2 = sub i32 0, %ef_fs2
  %ef_k32 = sub i32 %ef_neg2, 1
  %ef_k64 = sext i32 %ef_k32 to i64
  %ef_dlop2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %efi
  %ef_dlo2 = load i64, ptr %ef_dlop2, align 8
  %ef_dv2 = add i64 %ef_dlo2, %ef_k64
  %r_efdv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ef_dv2)
  %r_efhit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_exidx, i64 %r_efdv, ptr @.g_t_i32)
  %r_efsel = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_efsel)
  call void @gm_put_str(ptr %ctx, ptr @.g_op_sel)
  call void @gm_put_reg(ptr %ctx, i64 %r_efhit)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %r_ef_nv)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %ef_old)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_i32)
  store i64 %r_efsel, ptr %ef_nrp2, align 8
  br label %exs_fn_next
exs_fn_next:
  %nefi = add i64 %efi, 1
  br label %exs_fn_loop
exs_fn_done:
  %nesi_f = add i64 %esi, 1
  br label %exs_l
exs_s3:
  %esl64 = sext i32 %eslot to i64
  %es_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %esl64
  %old_at = load i64, ptr %es_nrp, align 8
  %p_at_e = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 %old_at, ptr %p_at_e, align 8
  %p_spv = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 5
  %spv = load ptr, ptr %p_spv, align 8
  %r_nv_e = call i64 @gm_emit_i32(ptr %ctx, ptr %spv, i32 0)
  store i64 -1, ptr %p_at_e, align 8
  %ok_nve = icmp sge i64 %r_nv_e, 0
  br i1 %ok_nve, label %exs_ok, label %fail
exs_ok:
  store i64 %r_nv_e, ptr %es_nrp, align 8
  %nesi = add i64 %esi, 1
  br label %exs_l
ex_run:
  %r_exc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %ex_rs_l
ex_rs_l:
  %erj = phi i64 [ 0, %ex_run ], [ %nerj, %ex_rs_s ]
  %erd = icmp sge i64 %erj, %exnv64
  br i1 %erd, label %ex_ret, label %ex_rs_s
ex_rs_s:
  %ers = getelementptr inbounds [16 x i64], ptr %ex_save, i64 0, i64 %erj
  %erv = load i64, ptr %ers, align 8
  %erp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %erj
  store i64 %erv, ptr %erp, align 8
  %nerj = add i64 %erj, 1
  br label %ex_rs_l
ex_ret:
  ret i64 %r_exc

ab_eq_plain:
  %vidx = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 0)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %ab_eq_eval, label %ab_eq_chk_copy
ab_eq_chk_copy:
  ; Handle multi-slot variable stutter/copy assignment: f' = f (or f' = g)
  %rhs_id_k = load i32, ptr %brn, align 4
  %rhs_is_id = icmp eq i32 %rhs_id_k, 4
  br i1 %rhs_is_id, label %ab_eq_copy, label %as_guard
ab_eq_copy:
  %p_rhs_s = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %rhs_s = load i32, ptr %p_rhs_s, align 4
  %cp_save = alloca [16 x i64], align 8
  %p_cpnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %cpnv = load i32, ptr %p_cpnv, align 4
  %cpnv64 = sext i32 %cpnv to i64
  br label %ab_cp_loop
ab_cp_loop:
  %cpi = phi i64 [ 0, %ab_eq_copy ], [ %ncpi, %ab_cp_next ]
  %cphits = phi i64 [ 0, %ab_eq_copy ], [ %ncphits, %ab_cp_next ]
  %cpd = icmp sge i64 %cpi, %cpnv64
  br i1 %cpd, label %ab_cp_done, label %ab_cp_step
ab_cp_step:
  %cp_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %cpi
  %cp_ov = load i64, ptr %cp_np, align 8
  %cp_sp = getelementptr inbounds [16 x i64], ptr %cp_save, i64 0, i64 %cpi
  store i64 %cp_ov, ptr %cp_sp, align 8
  %cp_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %cpi
  %cp_vs = load i32, ptr %cp_vp, align 4
  %cp_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %cpi
  %cp_fs = load i32, ptr %cp_fp, align 4
  %cp_m1 = icmp eq i32 %cp_vs, %vs
  %cp_m2 = icmp ne i32 %cp_fs, 0
  %cp_m = and i1 %cp_m1, %cp_m2
  br i1 %cp_m, label %ab_cp_find, label %ab_cp_next
ab_cp_find:
  %cp_rsl = call i32 @gm_find_slot(ptr %ctx, i32 %rhs_s, i32 %cp_fs)
  %cp_rok = icmp sge i32 %cp_rsl, 0
  br i1 %cp_rok, label %ab_cp_set, label %ab_cp_restore_guard
ab_cp_set:
  %cp_r64 = sext i32 %cp_rsl to i64
  %cp_rcp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %cp_r64
  %cp_rv = load i64, ptr %cp_rcp, align 8
  %cp_rvok = icmp sge i64 %cp_rv, 0
  br i1 %cp_rvok, label %ab_cp_st, label %ab_cp_restore_guard
ab_cp_st:
  store i64 %cp_rv, ptr %cp_np, align 8
  %cph2 = add i64 %cphits, 1
  br label %ab_cp_next
ab_cp_next:
  %ncphits = phi i64 [ %cphits, %ab_cp_step ], [ %cph2, %ab_cp_st ]
  %ncpi = add i64 %cpi, 1
  br label %ab_cp_loop
ab_cp_done:
  %cp_any = icmp sgt i64 %cphits, 0
  br i1 %cp_any, label %ab_cp_run, label %as_guard
ab_cp_run:
  %r_cpc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %ab_cp_rs
ab_cp_rs:
  %cprj = phi i64 [ 0, %ab_cp_run ], [ %ncprj, %ab_cp_rss ]
  %cprd = icmp sge i64 %cprj, %cpnv64
  br i1 %cprd, label %ab_cp_ret, label %ab_cp_rss
ab_cp_rss:
  %cprs = getelementptr inbounds [16 x i64], ptr %cp_save, i64 0, i64 %cprj
  %cprv = load i64, ptr %cprs, align 8
  %cprp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %cprj
  store i64 %cprv, ptr %cprp, align 8
  %ncprj = add i64 %cprj, 1
  br label %ab_cp_rs
ab_cp_ret:
  ret i64 %r_cpc
ab_cp_restore_guard:
  ; Restore any partially written slots before falling back to as_guard
  br label %ab_cpg_rs
ab_cpg_rs:
  %cpgj = phi i64 [ 0, %ab_cp_restore_guard ], [ %ncpgj, %ab_cpg_rss ]
  %cpgd = icmp sge i64 %cpgj, %cpi
  br i1 %cpgd, label %as_guard, label %ab_cpg_rss
ab_cpg_rss:
  %cpgs = getelementptr inbounds [16 x i64], ptr %cp_save, i64 0, i64 %cpgj
  %cpgv = load i64, ptr %cpgs, align 8
  %cpgp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %cpgj
  store i64 %cpgv, ptr %cpgp, align 8
  %ncpgj = add i64 %cpgj, 1
  br label %ab_cpg_rs
ab_eq_eval:
  %vi64 = sext i32 %vidx to i64
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %vi64
  %cur_a = load i64, ptr %nrp, align 8
  %already = icmp sge i64 %cur_a, 0
  br i1 %already, label %as_guard, label %ab_eq_do
ab_eq_do:
  %r_rhs = call i64 @gm_emit_i32(ptr %ctx, ptr %brn, i32 0)
  %ok_rhs = icmp sge i64 %r_rhs, 0
  br i1 %ok_rhs, label %ab_eq_cont, label %fail
ab_eq_cont:
  store i64 %r_rhs, ptr %nrp, align 8
  %r_eqc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  store i64 -1, ptr %nrp, align 8
  ret i64 %r_eqc

ab_chk_in:
  ; Nondeterministic assignment: x' \in lo..hi (or x \in lo..hi in Init)
  %is_in = icmp eq i32 %bo, 18
  br i1 %is_in, label %ab_in_lhs, label %as_guard
ab_in_lhs:
  %ilk = load i32, ptr %bl, align 4
  %il_pr = icmp eq i32 %ilk, 5
  %il_id = icmp eq i32 %ilk, 4
  %in_b2 = icmp ne i32 %is_init, 0
  %il_init = and i1 %il_id, %in_b2
  %is_in_a = or i1 %il_pr, %il_init
  br i1 %is_in_a, label %ab_in_var, label %as_guard
ab_in_var:
  br i1 %il_pr, label %ab_in_unw, label %ab_in_id
ab_in_unw:
  %p_ilc = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 5
  %ilc = load ptr, ptr %p_ilc, align 8
  br label %ab_in_id
ab_in_id:
  %ivn = phi ptr [ %bl, %ab_in_var ], [ %ilc, %ab_in_unw ]
  %p_ivs = getelementptr inbounds %AstNode, ptr %ivn, i32 0, i32 1
  %ivs = load i32, ptr %p_ivs, align 4
  ; Check for flat-record set filter {c \in RecSet : P} or RecSet
  %irk0 = load i32, ptr %brn, align 4
  %is_sf_in = icmp eq i32 %irk0, 24
  br i1 %is_sf_in, label %ab_in_sf, label %ab_in_chk_rs
ab_in_sf:
  %p_sfb_a = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %sfb_a = load ptr, ptr %p_sfb_a, align 8
  %p_sfp_a = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %sfp_a = load ptr, ptr %p_sfp_a, align 8
  %p_als = getelementptr inbounds %AstNode, ptr %sfb_a, i32 0, i32 1
  %als = load i32, ptr %p_als, align 4
  %p_sfdom = getelementptr inbounds %AstNode, ptr %sfb_a, i32 0, i32 5
  %sfdom = load ptr, ptr %p_sfdom, align 8
  %rs_sfa = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %sfdom, i32 0)
  %has_rssf = icmp ne ptr %rs_sfa, null
  br i1 %has_rssf, label %ab_in_run_rs, label %fail
ab_in_chk_rs:
  %rs_da = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %brn, i32 0)
  %has_rsda = icmp ne ptr %rs_da, null
  br i1 %has_rsda, label %ab_in_run_rs, label %ab_in_plain
ab_in_run_rs:
  %rs_use = phi ptr [ %rs_sfa, %ab_in_sf ], [ %rs_da, %ab_in_chk_rs ]
  %al_use = phi i32 [ %als, %ab_in_sf ], [ 0, %ab_in_chk_rs ]
  %pr_use = phi ptr [ %sfp_a, %ab_in_sf ], [ null, %ab_in_chk_rs ]
  %r_rsl = call i64 @gm_emit_rec_in_loops(ptr %ctx, i32 %ivs, ptr %rs_use, i64 0, i32 %al_use, ptr %pr_use, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_rsl
ab_in_plain:
  %ividx = call i32 @gm_find_slot(ptr %ctx, i32 %ivs, i32 0)
  %is_iv = icmp sge i32 %ividx, 0
  br i1 %is_iv, label %ab_in_chk_dd, label %as_guard
ab_in_chk_dd:
  %in_slo = alloca i64, align 8
  %in_shi = alloca i64, align 8
  %in_sok = call i32 @gm_resolve_dom(ptr %ctx, ptr %brn, ptr %in_slo, ptr %in_shi, i32 0)
  %in_sb = icmp ne i32 %in_sok, 0
  br i1 %in_sb, label %ab_in_sdom, label %ab_in_dyn
ab_in_sdom:
  %ins_lv = load i64, ptr %in_slo, align 8
  %ins_hv = load i64, ptr %in_shi, align 8
  %r_islo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ins_lv)
  %r_ishi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ins_hv)
  br label %ab_in_emit
ab_in_dyn:
  %irk = load i32, ptr %brn, align 4
  %ir_bin = icmp eq i32 %irk, 11
  br i1 %ir_bin, label %ab_in_dd2, label %fail
ab_in_dd2:
  %p_irbo = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %irbo = load i32, ptr %p_irbo, align 4
  %is_idd = icmp eq i32 %irbo, 17
  br i1 %is_idd, label %ab_in_loop, label %fail
ab_in_loop:
  %p_ilo = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %ilo = load ptr, ptr %p_ilo, align 8
  %p_ihi = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %ihi = load ptr, ptr %p_ihi, align 8
  %r_lo32_0 = call i64 @gm_emit_i32(ptr %ctx, ptr %ilo, i32 0)
  %r_hi32_0 = call i64 @gm_emit_i32(ptr %ctx, ptr %ihi, i32 0)
  %ok_lh1 = icmp sge i64 %r_lo32_0, 0
  %ok_lh2 = icmp sge i64 %r_hi32_0, 0
  %ok_lh = and i1 %ok_lh1, %ok_lh2
  br i1 %ok_lh, label %ab_in_emit, label %fail
ab_in_emit:
  %r_lo32 = phi i64 [ %r_islo, %ab_in_sdom ], [ %r_lo32_0, %ab_in_loop ]
  %r_hi32 = phi i64 [ %r_ishi, %ab_in_sdom ], [ %r_hi32_0, %ab_in_loop ]
  %r_c1_32 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_hi1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hi32, i64 %r_c1_32, ptr @.g_t_i32)
  %r_lo_x = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_lo32)
  %r_hi_x = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hi1)
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  %r_iv  = call i64 @gm_new_reg(ptr %ctx)
  %r_acc = call i64 @gm_new_reg(ptr %ctx)
  %wp_in = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lo_x, i64 %r_hi_x, i64 %r_acc, i64 %gen_in)
  %r_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_iv)
  %ivi64 = sext i32 %ividx to i64
  %inrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ivi64
  store i64 %r_iv32, ptr %inrp, align 8
  %r_body = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_acc)
  store i64 -1, ptr %inrp, align 8
  %ok_ib = icmp sge i64 %r_body, 0
  br i1 %ok_ib, label %ab_in_end, label %fail
ab_in_end:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_body, i64 %gen_in, i32 %wp_in)
  ret i64 %r_res

a_unchanged:
  %p_ut = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ut = load ptr, ptr %p_ut, align 8
  ; Save nxt_regs, apply unchanged, recurse, restore
  %u_save = alloca [16 x i64], align 8
  %p_unrs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  br label %u_sv_l
u_sv_l:
  %ui = phi i64 [ 0, %a_unchanged ], [ %nui, %u_sv_s ]
  %ud = icmp sge i64 %ui, 16
  br i1 %ud, label %u_do, label %u_sv_s
u_sv_s:
  %us = getelementptr inbounds [16 x i64], ptr %p_unrs, i64 0, i64 %ui
  %uv = load i64, ptr %us, align 8
  %up = getelementptr inbounds [16 x i64], ptr %u_save, i64 0, i64 %ui
  store i64 %uv, ptr %up, align 8
  %nui = add i64 %ui, 1
  br label %u_sv_l
u_do:
  %ur = call i32 @gm_apply_unchanged(ptr %ctx, ptr %ut)
  %uok = icmp eq i32 %ur, 0
  br i1 %uok, label %u_cont, label %fail
u_cont:
  %r_uc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %u_rs_l
u_rs_l:
  %uri = phi i64 [ 0, %u_cont ], [ %nuri, %u_rs_s ]
  %urd = icmp sge i64 %uri, 16
  br i1 %urd, label %u_ret, label %u_rs_s
u_rs_s:
  %urs = getelementptr inbounds [16 x i64], ptr %u_save, i64 0, i64 %uri
  %urv = load i64, ptr %urs, align 8
  %urp = getelementptr inbounds [16 x i64], ptr %p_unrs, i64 0, i64 %uri
  store i64 %urv, ptr %urp, align 8
  %nuri = add i64 %uri, 1
  br label %u_rs_l
u_ret:
  ret i64 %r_uc

a_if:
  %p_ifc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ifc = load ptr, ptr %p_ifc, align 8
  %p_ift = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ift = load ptr, ptr %p_ift, align 8
  %p_ife = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ife = load ptr, ptr %p_ife, align 8
  %r_icnd = call i64 @gm_emit_i1(ptr %ctx, ptr %ifc, i32 0)
  %ok_ic = icmp sge i64 %r_icnd, 0
  br i1 %ok_ic, label %a_if_emit, label %fail
a_if_emit:
  %r_ifres = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ifres)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_icnd)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_t = call i64 @gm_emit_action_one(ptr %ctx, ptr %ift, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_t = icmp sge i64 %r_t, 0
  br i1 %ok_t, label %a_if_else, label %fail
a_if_else:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_t)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %r_e = call i64 @gm_emit_action_one(ptr %ctx, ptr %ife, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_e = icmp sge i64 %r_e, 0
  br i1 %ok_e, label %a_if_end, label %fail
a_if_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_e)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ret i64 %r_ifres

a_exists:
  ; AST_QUANT (20): op_or_sym=2 (QUANT_EXISTS), child0=body, items=bounds, count=nb
  %p_qop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qop = load i32, ptr %p_qop, align 4
  %is_exq = icmp eq i32 %qop, 2
  br i1 %is_exq, label %a_ex_go, label %as_guard
a_ex_go:
  %p_ebody = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ebody = load ptr, ptr %p_ebody, align 8
  %p_eb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %eb = load ptr, ptr %p_eb, align 8
  %p_ecnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ecnt = load i64, ptr %p_ecnt, align 8
  %has_eb = icmp sgt i64 %ecnt, 0
  br i1 %has_eb, label %a_ex_run, label %fail
a_ex_run:
  %r_eres = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %eb, i64 0, i64 0, i64 %ecnt, ptr %ebody, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_eres

as_guard:
  ; Pure boolean guard predicate: scf.if %g -> (i32) { cont } else { yield gen_in }
  %r_gd = call i64 @gm_emit_i1(ptr %ctx, ptr %node, i32 0)
  %ok_gd = icmp sge i64 %r_gd, 0
  br i1 %ok_gd, label %gd_emit, label %fail
gd_emit:
  %r_gres = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_gres)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_gd)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_gc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_gc = icmp sge i64 %r_gc, 0
  br i1 %ok_gc, label %gd_end, label %fail
gd_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_gc)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ret i64 %r_gres

fail:
  call void @gm_record_fail(ptr %node)
  ret i64 -1
}

; =============================================================================
; Emit One BFS Kernel (@bfs_step_ab or @bfs_step_ba)
; =============================================================================
define internal i32 @gm_emit_bfs_kernel(ptr %ctx, ptr %fn_name, ptr %next_node, i32 %mode) {
entry:
  %p_em = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  store i32 %mode, ptr %p_em, align 4
  %p_nr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 3
  store i64 0, ptr %p_nr, align 8

  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig1)
  call void @gm_put_str(ptr %ctx, ptr %fn_name)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig2)
  call void @gm_put_str(ptr %ctx, ptr @.g_wg256)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig3)
  call void @gm_put_str(ptr %ctx, ptr @.g_bfs_pre)

  ; Load current state vars from front_a (mode=1) or front_b (mode=2)
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %from_a = icmp eq i32 %mode, 1
  %ld_str = select i1 %from_a, ptr @.g_ld_fa, ptr @.g_ld_fb
  %p_pk_l = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 30
  %pk_l = load i32, ptr %p_pk_l, align 4
  %is_pk_l = icmp ne i32 %pk_l, 0
  br i1 %is_pk_l, label %ld_pack, label %ld_unpk

ld_pack:
  ; Single coalesced 32-bit load: %r_pk = memref.load %front_in[%gid]
  %r_pk = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_pk)
  call void @gm_put_str(ptr %ctx, ptr %ld_str)
  call void @gm_put_str(ptr %ctx, ptr @.g_gid_str)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  br label %ld_pk_loop
ld_pk_loop:
  %pvi = phi i64 [ 0, %ld_pack ], [ %npvi, %ld_pk_store ]
  %pld = icmp sge i64 %pvi, %nv64
  br i1 %pld, label %run_next, label %ld_pk_step
ld_pk_step:
  %lshp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 31, i64 %pvi
  %lsh = load i64, ptr %lshp, align 8
  %l_has_sh = icmp sgt i64 %lsh, 0
  br i1 %l_has_sh, label %ld_pk_shr, label %ld_pk_msk
ld_pk_shr:
  %r_lsh = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lsh)
  %r_ls0 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %r_pk, i64 %r_lsh, ptr @.g_t_i32)
  br label %ld_pk_msk
ld_pk_msk:
  %r_ls = phi i64 [ %r_pk, %ld_pk_step ], [ %r_ls0, %ld_pk_shr ]
  %lmp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 32, i64 %pvi
  %lmsk = load i64, ptr %lmp, align 8
  %r_lmsk = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lmsk)
  %r_lm = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ls, i64 %r_lmsk, ptr @.g_t_i32)
  %lminp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %pvi
  %lmin = load i64, ptr %lminp, align 8
  %l_has_m = icmp ne i64 %lmin, 0
  br i1 %l_has_m, label %ld_pk_add, label %ld_pk_store
ld_pk_add:
  %r_lmin = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lmin)
  %r_lv0 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_lm, i64 %r_lmin, ptr @.g_t_i32)
  br label %ld_pk_store
ld_pk_store:
  %r_lv = phi i64 [ %r_lm, %ld_pk_msk ], [ %r_lv0, %ld_pk_add ]
  %pcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %pvi
  store i64 %r_lv, ptr %pcrp, align 8
  %pnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %pvi
  store i64 -1, ptr %pnrp, align 8
  %npvi = add i64 %pvi, 1
  br label %ld_pk_loop

ld_unpk:
  %r_nvx = call i64 @gm_emit_const_idx(ptr %ctx, i64 %nv64)
  %r_base = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_base)
  call void @gm_put_str(ptr %ctx, ptr @.g_base_m)
  call void @gm_put_i64(ptr %ctx, i64 %r_nvx)
  call void @gm_put_str(ptr %ctx, ptr @.g_t_idx)
  br label %ld_loop
ld_loop:
  %vi = phi i64 [ 0, %ld_unpk ], [ %nvi, %ld_step ]
  %ldone = icmp sge i64 %vi, %nv64
  br i1 %ldone, label %run_next, label %ld_step
ld_step:
  %r_off = call i64 @gm_emit_const_idx(ptr %ctx, i64 %vi)
  %r_pos = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_base, i64 %r_off, ptr @.g_t_idx)
  %r_v = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_v)
  call void @gm_put_str(ptr %ctx, ptr %ld_str)
  call void @gm_put_reg(ptr %ctx, i64 %r_pos)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %vi
  store i64 %r_v, ptr %crp, align 8
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %vi
  store i64 -1, ptr %nrp, align 8
  %nvi = add i64 %vi, 1
  br label %ld_loop

run_next:
  %r_gend = call i64 @gm_emit_action_one(ptr %ctx, ptr %next_node, ptr null, i64 0, i64 0, i32 0, i64 -10)
  %ok_n = icmp sge i64 %r_gend, 0
  br i1 %ok_n, label %fin, label %fail

fin:
  call void @gm_put_str(ptr %ctx, ptr @.g_gzero)
  call void @gm_put_str(ptr %ctx, ptr @.g_gend_eq)
  call void @gm_put_reg(ptr %ctx, i64 %r_gend)
  call void @gm_put_str(ptr %ctx, ptr @.g_gend_z)
  %p_dl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 6
  %dl = load i32, ptr %p_dl, align 4
  %chk_dl = icmp ne i32 %dl, 0
  br i1 %chk_dl, label %emit_dl, label %emit_post
emit_dl:
  call void @gm_put_str(ptr %ctx, ptr @.g_bfs_dl_hdr)
  call void @gm_emit_save_err_state(ptr %ctx, i32 0)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %emit_post
emit_post:
  call void @gm_put_str(ptr %ctx, ptr @.g_bfs_post)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_end)
  ret i32 0

fail:
  ret i32 -1
}

; =============================================================================
; Emit GPU Edge-Extraction Kernel (@edges_kernel, mode = 3)
; Input: front_a[0..N-1] = reachable bit indices, ctrl[0] = N, ctrl[1] = max_edges
; Output: front_b[2*e], front_b[2*e+1] = (u_bidx, v_bidx), ctrl[14] = num_edges, ctrl[15] = overflow
; =============================================================================
define internal i32 @gm_emit_edges_kernel(ptr %ctx, ptr %next_node) {
entry:
  %p_em = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  store i32 3, ptr %p_em, align 4
  %p_nr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 3
  store i64 0, ptr %p_nr, align 8

  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig1)
  call void @gm_put_str(ptr %ctx, ptr @.g_nm_edges)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig2)
  call void @gm_put_str(ptr %ctx, ptr @.g_wg256)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig3)
  call void @gm_put_str(ptr %ctx, ptr @.g_bfs_pre)

  ; Load u_bidx = front_a[%gid]
  %r_u = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_u)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_fa)
  call void @gm_put_str(ptr %ctx, ptr @.g_gid_str)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  store i64 %r_u, ptr @g_gpu_u_bidx_reg, align 8

  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %p_bip = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 35
  %bip = load i32, ptr %p_bip, align 4
  %is_bip = icmp ne i32 %bip, 0
  br i1 %is_bip, label %dec_bp, label %dec_mr

dec_bp:
  br label %bp_loop
bp_loop:
  %bi = phi i64 [ 0, %dec_bp ], [ %nbi, %bp_next ]
  %bd = icmp sge i64 %bi, %nv64
  br i1 %bd, label %run_e_next, label %bp_step
bp_step:
  %b_shp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 31, i64 %bi
  %b_sh = load i64, ptr %b_shp, align 8
  %b_mkp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 32, i64 %bi
  %b_mk = load i64, ptr %b_mkp, align 8
  %b_mnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %bi
  %b_mn = load i64, ptr %b_mnp, align 8
  %b_hsh = icmp sgt i64 %b_sh, 0
  br i1 %b_hsh, label %bp_sh, label %bp_mk
bp_sh:
  %r_bsh = call i64 @gm_emit_const_i32(ptr %ctx, i64 %b_sh)
  %r_bs1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %r_u, i64 %r_bsh, ptr @.g_t_i32)
  br label %bp_mk
bp_mk:
  %r_b0 = phi i64 [ %r_u, %bp_step ], [ %r_bs1, %bp_sh ]
  %r_bmk = call i64 @gm_emit_const_i32(ptr %ctx, i64 %b_mk)
  %r_b1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_b0, i64 %r_bmk, ptr @.g_t_i32)
  %b_hmn = icmp ne i64 %b_mn, 0
  br i1 %b_hmn, label %bp_add, label %bp_next
bp_add:
  %r_bmn = call i64 @gm_emit_const_i32(ptr %ctx, i64 %b_mn)
  %r_b2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_b1, i64 %r_bmn, ptr @.g_t_i32)
  br label %bp_next
bp_next:
  %r_bv = phi i64 [ %r_b1, %bp_mk ], [ %r_b2, %bp_add ]
  %b_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %bi
  store i64 %r_bv, ptr %b_crp, align 8
  %b_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %bi
  store i64 -1, ptr %b_nrp, align 8
  %nbi = add i64 %bi, 1
  br label %bp_loop

dec_mr:
  %nv_m1 = sub i64 %nv64, 1
  br label %mr_loop
mr_loop:
  %mi = phi i64 [ %nv_m1, %dec_mr ], [ %nmi, %mr_next ]
  %r_rem = phi i64 [ %r_u, %dec_mr ], [ %nr_rem, %mr_next ]
  %md = icmp slt i64 %mi, 0
  br i1 %md, label %run_e_next, label %mr_step
mr_step:
  %m_spp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %mi
  %m_sp = load i64, ptr %m_spp, align 8
  %m_mnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %mi
  %m_mn = load i64, ptr %m_mnp, align 8
  %r_msp = call i64 @gm_emit_const_i32(ptr %ctx, i64 %m_sp)
  %r_moff = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_rem, i64 %r_rem, i64 %r_msp, ptr @.g_t_i32)
  %nr_rem = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_div, i64 %r_rem, i64 %r_msp, ptr @.g_t_i32)
  %m_hmn = icmp ne i64 %m_mn, 0
  br i1 %m_hmn, label %mr_add, label %mr_next
mr_add:
  %r_mmn = call i64 @gm_emit_const_i32(ptr %ctx, i64 %m_mn)
  %r_mv2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_moff, i64 %r_mmn, ptr @.g_t_i32)
  br label %mr_next
mr_next:
  %r_mv = phi i64 [ %r_moff, %mr_step ], [ %r_mv2, %mr_add ]
  %m_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %mi
  store i64 %r_mv, ptr %m_crp, align 8
  %m_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %mi
  store i64 -1, ptr %m_nrp, align 8
  %nmi = sub i64 %mi, 1
  br label %mr_loop

run_e_next:
  %r_egend = call i64 @gm_emit_action_one(ptr %ctx, ptr %next_node, ptr null, i64 0, i64 0, i32 0, i64 -10)
  %ok_en = icmp sge i64 %r_egend, 0
  br i1 %ok_en, label %e_fin, label %e_fail

e_fin:
  call void @gm_put_str(ptr %ctx, ptr @.g_gzero)
  call void @gm_put_str(ptr %ctx, ptr @.g_gend_eq)
  call void @gm_put_reg(ptr %ctx, i64 %r_egend)
  call void @gm_put_str(ptr %ctx, ptr @.g_gend_z)
  call void @gm_put_str(ptr %ctx, ptr @.g_edge_post)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_end)
  ret i32 0

e_fail:
  ret i32 -1
}

; =============================================================================
; Exported Entry: i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %out_path)
; =============================================================================
define i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %out_path) {
entry:
  store ptr @.gm_r_unsup, ptr @g_gpu_fail_reason, align 8
  store i32 0, ptr @g_gpu_fail_has_detail, align 4
  %m_null = icmp eq ptr %mod, null
  %c_null = icmp eq ptr %cfg, null
  %o_null = icmp eq ptr %out_path, null
  %a1 = or i1 %m_null, %c_null
  %any_n = or i1 %a1, %o_null
  br i1 %any_n, label %ret_fail, label %check_cfg

check_cfg:
  ; Reject if num_vars <= 0 or > 16
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %nv_ok1 = icmp sgt i32 %nv, 0
  %nv_ok2 = icmp sle i32 %nv, 16
  %nv_ok = and i1 %nv_ok1, %nv_ok2
  br i1 %nv_ok, label %check_features, label %ret_fail_nvars

ret_fail_nvars:
  store ptr @.gm_r_nvars, ptr @g_gpu_fail_reason, align 8
  br label %ret_fail

check_features:
  ; Reject only SYMMETRY (PROPERTY uses hybrid GPU+CPU liveness; CONSTRAINT executes on GPU)
  %p_sym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 14
  %sym_f = load i32, ptr %p_sym, align 4
  %f_ok = icmp eq i32 %sym_f, 0
  br i1 %f_ok, label %init_ctx, label %ret_fail_feat

ret_fail_feat:
  store ptr @.gm_r_feat, ptr @g_gpu_fail_reason, align 8
  br label %ret_fail

init_ctx:
  %ctx = alloca %GpuCtx, align 8
  %ctx_sz = ptrtoint ptr getelementptr (%GpuCtx, ptr null, i32 1) to i64
  call ptr @rt_memset(ptr %ctx, i8 0, i64 %ctx_sz)
  %p_cm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  store ptr %mod, ptr %p_cm, align 8
  %p_cc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  store ptr %cfg, ptr %p_cc, align 8
  %p_cnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  store i32 %nv, ptr %p_cnv, align 4
  %p_dlf = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %dlf = load i32, ptr %p_dlf, align 4
  %p_cdl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 6
  store i32 %dlf, ptr %p_cdl, align 4
  %p_cat = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 -1, ptr %p_cat, align 8

  ; Fold integer CONSTANT assignments from %Config
  %p_ca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_nca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 9
  %nca = load i64, ptr %p_nca, align 8
  br label %fold_c_loop
fold_c_loop:
  %ci = phi i64 [ 0, %init_ctx ], [ %nci, %fold_c_ok ]
  %cdone = icmp sge i64 %ci, %nca
  br i1 %cdone, label %resolve_init_next, label %fold_c_step
fold_c_step:
  %cslot = getelementptr inbounds ptr, ptr %ca, i64 %ci
  %cnode = load ptr, ptr %cslot, align 8
  %p_csym = getelementptr inbounds %AstNode, ptr %cnode, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %p_crhs = getelementptr inbounds %AstNode, ptr %cnode, i32 0, i32 5
  %crhs = load ptr, ptr %p_crhs, align 8
  %cval_p = alloca i64, align 8
  %fc_ok = call i32 @gm_fold_int(ptr %ctx, ptr %crhs, ptr %cval_p)
  %fc_b = icmp ne i32 %fc_ok, 0
  br i1 %fc_b, label %fold_c_store, label %fold_c_set
fold_c_set:
  %cslo_p = alloca i64, align 8
  %cshi_p = alloca i64, align 8
  %cs_ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %crhs, ptr %cslo_p, ptr %cshi_p, i32 0)
  %cs_b = icmp ne i32 %cs_ok, 0
  br i1 %cs_b, label %fold_cs_store, label %ret_fail
fold_cs_store:
  %p_ncs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 38
  %ncs = load i32, ptr %p_ncs, align 4
  %ncs_ok = icmp slt i32 %ncs, 16
  br i1 %ncs_ok, label %fold_cs_put, label %ret_fail
fold_cs_put:
  %ncs64 = sext i32 %ncs to i64
  %cssp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 39, i64 %ncs64
  store i32 %csym, ptr %cssp, align 4
  %cslo = load i64, ptr %cslo_p, align 8
  %cshi = load i64, ptr %cshi_p, align 8
  %cslp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 40, i64 %ncs64
  store i64 %cslo, ptr %cslp, align 8
  %cshp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 41, i64 %ncs64
  store i64 %cshi, ptr %cshp, align 8
  %ncs1 = add i32 %ncs, 1
  store i32 %ncs1, ptr %p_ncs, align 4
  br label %fold_c_ok
fold_c_store:
  %cval = load i64, ptr %cval_p, align 8
  %p_nc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %nc = load i32, ptr %p_nc, align 4
  %nc_ok = icmp slt i32 %nc, 32
  br i1 %nc_ok, label %fold_c_put, label %ret_fail
fold_c_put:
  %nc64 = sext i32 %nc to i64
  %csp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %nc64
  store i32 %csym, ptr %csp, align 4
  %cvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %nc64
  store i64 %cval, ptr %cvp, align 8
  %nc1 = add i32 %nc, 1
  store i32 %nc1, ptr %p_nc, align 4
  ; Track max literal/const for bitset fallback sizing
  %p_ml = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 14
  %ml = load i64, ptr %p_ml, align 8
  %gt_ml = icmp sgt i64 %cval, %ml
  br i1 %gt_ml, label %fold_c_ml, label %fold_c_ok
fold_c_ml:
  store i64 %cval, ptr %p_ml, align 8
  br label %fold_c_ok
fold_c_ok:
  %nci = add i64 %ci, 1
  br label %fold_c_loop

resolve_init_next:
  %init_p = alloca ptr, align 8
  %next_p = alloca ptr, align 8
  store ptr null, ptr %init_p, align 8
  store ptr null, ptr %next_p, align 8
  %p_spec = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %spec_sym = load i32, ptr %p_spec, align 4
  %has_spec = icmp ne i32 %spec_sym, 0
  br i1 %has_spec, label %res_spec, label %res_init_next_direct
res_spec:
  %sr = call i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %init_p, ptr %next_p)
  %s_ok = icmp eq i32 %sr, 0
  br i1 %s_ok, label %have_in, label %ret_fail
res_init_next_direct:
  %p_is = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %isym = load i32, ptr %p_is, align 4
  %p_ns = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %nsym = load i32, ptr %p_ns, align 4
  %iop = call ptr @module_find_op(ptr %mod, i32 %isym)
  %nop = call ptr @module_find_op(ptr %mod, i32 %nsym)
  %in_nn = icmp ne ptr %iop, null
  %nx_nn = icmp ne ptr %nop, null
  %both_nn = and i1 %in_nn, %nx_nn
  br i1 %both_nn, label %res_dir_ok, label %ret_fail
res_dir_ok:
  %p_ib = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %p_ib, align 8
  %p_nb = getelementptr inbounds %AstNode, ptr %nop, i32 0, i32 5
  %nb = load ptr, ptr %p_nb, align 8
  store ptr %ib, ptr %init_p, align 8
  store ptr %nb, ptr %next_p, align 8
  br label %have_in

have_in:
  %init_node = load ptr, ptr %init_p, align 8
  %next_node = load ptr, ptr %next_p, align 8
  %in_ok = icmp ne ptr %init_node, null
  %nx_ok = icmp ne ptr %next_node, null
  %b_ok = and i1 %in_ok, %nx_ok
  br i1 %b_ok, label %collect_invs, label %ret_fail

collect_invs:
  %p_invs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %invs = load ptr, ptr %p_invs, align 8
  %p_ninvs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %ninvs = load i64, ptr %p_ninvs, align 8
  %inv_fits = icmp sle i64 %ninvs, 16
  br i1 %inv_fits, label %inv_col_loop, label %ret_fail_invs
ret_fail_invs:
  store ptr @.gm_r_invs, ptr @g_gpu_fail_reason, align 8
  br label %ret_fail
inv_col_loop:
  %ivi = phi i64 [ 0, %collect_invs ], [ %nivi, %inv_col_next ]
  %ivd = icmp sge i64 %ivi, %ninvs
  br i1 %ivd, label %scan_all, label %inv_col_step
inv_col_step:
  %ivsp = getelementptr inbounds i32, ptr %invs, i64 %ivi
  %ivsym = load i32, ptr %ivsp, align 4
  %ivop = call ptr @module_find_op(ptr %mod, i32 %ivsym)
  %ivh = icmp ne ptr %ivop, null
  br i1 %ivh, label %inv_col_put, label %ret_fail
inv_col_put:
  %p_ivb = getelementptr inbounds %AstNode, ptr %ivop, i32 0, i32 5
  %ivb = load ptr, ptr %p_ivb, align 8
  %ivdp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 24, i64 %ivi
  store ptr %ivb, ptr %ivdp, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %ivb, i32 0)
  br label %inv_col_next
inv_col_next:
  %nivi = add i64 %ivi, 1
  br label %inv_col_loop

scan_all:
  ; Collect .cfg CONSTRAINT operator bodies for GPU evaluation
  store i32 0, ptr @g_gpu_nconstrs, align 4
  %p_cons_a = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 10
  %cons_a = load ptr, ptr %p_cons_a, align 8
  %p_ncons = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 11
  %ncons = load i64, ptr %p_ncons, align 8
  %cn_fits = icmp sle i64 %ncons, 16
  br i1 %cn_fits, label %cn_col_loop, label %ret_fail
cn_col_loop:
  %cni_c = phi i64 [ 0, %scan_all ], [ %ncni_c, %cn_col_next ]
  %cnd_c = icmp sge i64 %cni_c, %ncons
  br i1 %cnd_c, label %cn_col_done, label %cn_col_step
cn_col_step:
  %cnsp = getelementptr inbounds i32, ptr %cons_a, i64 %cni_c
  %cnsym = load i32, ptr %cnsp, align 4
  %cnop = call ptr @module_find_op(ptr %mod, i32 %cnsym)
  %cnh = icmp ne ptr %cnop, null
  br i1 %cnh, label %cn_col_put, label %ret_fail
cn_col_put:
  %p_cnb = getelementptr inbounds %AstNode, ptr %cnop, i32 0, i32 5
  %cnb = load ptr, ptr %p_cnb, align 8
  %cndp = getelementptr inbounds [16 x ptr], ptr @g_gpu_constr_nodes, i64 0, i64 %cni_c
  store ptr %cnb, ptr %cndp, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %cnb, i32 0)
  br label %cn_col_next
cn_col_next:
  %ncni_c = add i64 %cni_c, 1
  br label %cn_col_loop
cn_col_done:
  %ncons32 = trunc i64 %ncons to i32
  store i32 %ncons32, ptr @g_gpu_nconstrs, align 4
  %sl_rc = call i32 @gm_init_slots(ptr %ctx, ptr %init_node)
  %sl_ok = icmp eq i32 %sl_rc, 0
  br i1 %sl_ok, label %scan_all2, label %ret_fail_slots
ret_fail_slots:
  store ptr @.gm_r_slots0, ptr @g_gpu_fail_reason, align 8
  br label %ret_fail
scan_all2:
  %p_snv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %snv = load i32, ptr %p_snv, align 4
  %ninvs32 = trunc i64 %ninvs to i32
  %p_cni = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 13
  store i32 %ninvs32, ptr %p_cni, align 4
  %has_iv_b = icmp sgt i64 %ninvs, 0
  %has_iv = zext i1 %has_iv_b to i32
  %p_hiv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 5
  store i32 %has_iv, ptr %p_hiv, align 4
  call void @gm_scan_ranges(ptr %ctx, ptr %init_node, i32 0)
  call void @gm_scan_ranges(ptr %ctx, ptr %next_node, i32 0)
  ; Also scan all top-level module ops (e.g. TypeOK / TypeInvariant even if not in .cfg)
  %p_mops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %mops = load ptr, ptr %p_mops, align 8
  %p_nmops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %nmops = load i64, ptr %p_nmops, align 8
  br label %mops_loop
mops_loop:
  %mi = phi i64 [ 0, %scan_all2 ], [ %nmi, %mops_step ]
  %md = icmp sge i64 %mi, %nmops
  br i1 %md, label %compute_bitset, label %mops_step
mops_step:
  %ms = getelementptr inbounds ptr, ptr %mops, i64 %mi
  %mop = load ptr, ptr %ms, align 8
  %p_mob = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 5
  %mob = load ptr, ptr %p_mob, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %mob, i32 0)
  %nmi = add i64 %mi, 1
  br label %mops_loop

compute_bitset:
  %nv64 = sext i32 %snv to i64
  ; Apply explicit .cfg SPAN var = lo..hi overrides to matching slots
  %csp_cnt32 = load i32, ptr @g_cfg_span_cnt, align 4
  %csp_cnt = sext i32 %csp_cnt32 to i64
  br label %csp_loop
csp_loop:
  %cspi = phi i64 [ 0, %compute_bitset ], [ %ncspi, %csp_next ]
  %cspd = icmp sge i64 %cspi, %csp_cnt
  br i1 %cspd, label %csp_done, label %csp_step
csp_step:
  %csp_sp = getelementptr inbounds [32 x i32], ptr @g_cfg_span_sym, i64 0, i64 %cspi
  %csp_sym = load i32, ptr %csp_sp, align 4
  %csp_lp = getelementptr inbounds [32 x i64], ptr @g_cfg_span_lo, i64 0, i64 %cspi
  %csp_lo = load i64, ptr %csp_lp, align 8
  %csp_hp = getelementptr inbounds [32 x i64], ptr @g_cfg_span_hi, i64 0, i64 %cspi
  %csp_hi = load i64, ptr %csp_hp, align 8
  %csp_diff = sub i64 %csp_hi, %csp_lo
  %csp_span = add i64 %csp_diff, 1
  %csp_pos = icmp sgt i64 %csp_span, 0
  br i1 %csp_pos, label %csp_sl_loop, label %csp_next
csp_sl_loop:
  %csli = phi i64 [ 0, %csp_step ], [ %ncsli, %csp_sl_next ]
  %csld = icmp sge i64 %csli, %nv64
  br i1 %csld, label %csp_next, label %csp_sl_step
csp_sl_step:
  %csl_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %csli
  %csl_vs = load i32, ptr %csl_vp, align 4
  %csl_m = icmp eq i32 %csl_vs, %csp_sym
  br i1 %csl_m, label %csp_sl_set, label %csp_sl_next
csp_sl_set:
  %csl_mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %csli
  %csl_sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %csli
  %csl_hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %csli
  store i64 %csp_lo, ptr %csl_mp, align 8
  store i64 %csp_span, ptr %csl_sp, align 8
  store i32 1, ptr %csl_hp, align 4
  br label %csp_sl_next
csp_sl_next:
  %ncsli = add i64 %csli, 1
  br label %csp_sl_loop
csp_next:
  %ncspi = add i64 %cspi, 1
  br label %csp_loop
csp_done:
  %p_ml2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 14
  %ml2 = load i64, ptr %p_ml2, align 8
  %def_sp0 = add i64 %ml2, 2
  %def_sp_ok = icmp sgt i64 %def_sp0, 16
  %def_sp = select i1 %def_sp_ok, i64 %def_sp0, i64 16
  br label %bs_loop
bs_loop:
  %bi = phi i64 [ 0, %csp_done ], [ %nbi, %bs_next ]
  %prod = phi i64 [ 1, %csp_done ], [ %nprod, %bs_next ]
  %bdone = icmp sge i64 %bi, %nv64
  br i1 %bdone, label %bs_done, label %bs_chk
bs_chk:
  %hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %bi
  %h = load i32, ptr %hp, align 4
  %has_r = icmp ne i32 %h, 0
  br i1 %has_r, label %bs_use, label %bs_def
bs_def:
  %mp_d = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %bi
  store i64 0, ptr %mp_d, align 8
  %sp_d = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %bi
  store i64 %def_sp, ptr %sp_d, align 8
  br label %bs_mul
bs_use:
  %sp_u = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %bi
  %span_u = load i64, ptr %sp_u, align 8
  br label %bs_mul
bs_mul:
  %sp_v = phi i64 [ %def_sp, %bs_def ], [ %span_u, %bs_use ]
  %nprod = mul i64 %prod, %sp_v
  ; Cap bitset at 2^30 = 1,073,741,824 states (128 MB VRAM; safely fits signed i32)
  %too_big = icmp sgt i64 %nprod, 1073741824
  br i1 %too_big, label %ret_fail_bitset, label %bs_next
ret_fail_bitset:
  %bs_p1 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 0, ptr @.gm_d_bs1)
  %bs_p2 = call i64 @gm_sbuf_slots(ptr @g_gpu_fail_buf, i64 %bs_p1, ptr %ctx, i64 %nv64, i64 %def_sp)
  %bs_p3 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 %bs_p2, ptr @.gm_d_bs2)
  store ptr @g_gpu_fail_buf, ptr @g_gpu_fail_reason, align 8
  br label %ret_fail
bs_next:
  %nbi = add i64 %bi, 1
  br label %bs_loop

bs_done:
  %ok_p1 = call i64 @gm_sbuf_cstr(ptr @g_gpu_ok_buf, i64 0, ptr @.gm_d_ok1)
  %ok_p2 = call i64 @gm_sbuf_i64(ptr @g_gpu_ok_buf, i64 %ok_p1, i64 %nv64)
  %ok_p3 = call i64 @gm_sbuf_cstr(ptr @g_gpu_ok_buf, i64 %ok_p2, ptr @.gm_d_ok2)
  %ok_p4 = call i64 @gm_sbuf_slots(ptr @g_gpu_ok_buf, i64 %ok_p3, ptr %ctx, i64 %nv64, i64 %def_sp)
  %ok_p5 = call i64 @gm_sbuf_cstr(ptr @g_gpu_ok_buf, i64 %ok_p4, ptr @.gm_d_ok3)
  %ok_p6 = call i64 @gm_sbuf_i64(ptr @g_gpu_ok_buf, i64 %ok_p5, i64 %prod)
  %p_ts = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 8
  store i64 %prod, ptr %p_ts, align 8
  %p31 = add i64 %prod, 31
  %words = lshr i64 %p31, 5
  %p_vw = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 7
  store i64 %words, ptr %p_vw, align 8
  ; Compute bit-packing layout: pack all slots into 1 i32 when nvars > 1 and sum(bits) <= 32
  br label %pk_calc
pk_calc:
  %pki = phi i64 [ 0, %bs_done ], [ %npki, %pk_next ]
  %pk_sh = phi i64 [ 0, %bs_done ], [ %npk_sh, %pk_next ]
  %pkd = icmp sge i64 %pki, %nv64
  br i1 %pkd, label %pk_done, label %pk_step
pk_step:
  %pk_spp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %pki
  %pk_sp = load i64, ptr %pk_spp, align 8
  br label %pk_bits_l
pk_bits_l:
  %b_cnt = phi i64 [ 1, %pk_step ], [ %nb_cnt, %pk_bits_s ]
  %b_cap = phi i64 [ 2, %pk_step ], [ %nb_cap, %pk_bits_s ]
  %pk_b_ok = icmp sge i64 %b_cap, %pk_sp
  %b_max = icmp sge i64 %b_cnt, 32
  %b_stop = or i1 %pk_b_ok, %b_max
  br i1 %b_stop, label %pk_next, label %pk_bits_s
pk_bits_s:
  %nb_cnt = add i64 %b_cnt, 1
  %nb_cap = shl i64 %b_cap, 1
  br label %pk_bits_l
pk_next:
  %pk_shp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 31, i64 %pki
  store i64 %pk_sh, ptr %pk_shp, align 8
  %pk_m1 = shl i64 1, %b_cnt
  %pk_msk = sub i64 %pk_m1, 1
  %pk_mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 32, i64 %pki
  store i64 %pk_msk, ptr %pk_mp, align 8
  %npk_sh = add i64 %pk_sh, %b_cnt
  %npki = add i64 %pki, 1
  br label %pk_calc
pk_done:
  %pk_gt1 = icmp sgt i64 %nv64, 1
  %pk_le32 = icmp sle i64 %pk_sh, 32
  %can_pk = and i1 %pk_gt1, %pk_le32
  %is_pk_v = zext i1 %can_pk to i32
  %p_ispk = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 30
  store i32 %is_pk_v, ptr %p_ispk, align 4
  %pk_le26 = icmp sle i64 %pk_sh, 26
  %bip_tot = shl i64 1, %pk_sh
  %prod_h = lshr i64 %prod, 1
  %prod_15 = add i64 %prod, %prod_h
  %bip_dense = icmp sle i64 %bip_tot, %prod_15
  %can_bip0 = and i1 %can_pk, %pk_le26
  %can_bip = and i1 %can_bip0, %bip_dense
  %bip_v = zext i1 %can_bip to i32
  %p_bip0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 35
  store i32 %bip_v, ptr %p_bip0, align 4
  ; Snapshot slot layout into globals for hybrid GPU BFS + CPU liveness decoding
  store i32 %snv, ptr @g_gpu_last_nvars, align 4
  store i32 %bip_v, ptr @g_gpu_last_bit_packed, align 4
  %p_sn_vs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25
  %p_sn_fs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26
  %p_sn_mn = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19
  %p_sn_sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20
  %p_sn_sh = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 31
  %p_sn_mk = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 32
  %p_sn_dl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42
  %p_sn_ne = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 36
  %p_sn_es = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 37
  call ptr @rt_memcpy(ptr @g_gpu_last_var_sym, ptr %p_sn_vs, i64 64)
  call ptr @rt_memcpy(ptr @g_gpu_last_fld_sym, ptr %p_sn_fs, i64 64)
  call ptr @rt_memcpy(ptr @g_gpu_last_min, ptr %p_sn_mn, i64 128)
  call ptr @rt_memcpy(ptr @g_gpu_last_span, ptr %p_sn_sp, i64 128)
  call ptr @rt_memcpy(ptr @g_gpu_last_shift, ptr %p_sn_sh, i64 128)
  call ptr @rt_memcpy(ptr @g_gpu_last_mask, ptr %p_sn_mk, i64 128)
  call ptr @rt_memcpy(ptr @g_gpu_last_dlo, ptr %p_sn_dl, i64 128)
  %sn_ne = load i32, ptr %p_sn_ne, align 4
  store i32 %sn_ne, ptr @g_gpu_last_nenums, align 4
  call ptr @rt_memcpy(ptr @g_gpu_last_enum_syms, ptr %p_sn_es, i64 256)
  %bip_p31 = add i64 %bip_tot, 31
  %bip_w = lshr i64 %bip_p31, 5
  %words_use = select i1 %can_bip, i64 %bip_w, i64 %words
  store i64 %words_use, ptr %p_vw, align 8
  %meta_nv = select i1 %can_pk, i64 1, i64 %nv64
  ; Tight frontier capacity: clamp(prod, 256, 4194304)
  %mf_c1 = icmp sgt i64 %prod, 4194304
  %mf_1 = select i1 %mf_c1, i64 4194304, i64 %prod
  %mf_c2 = icmp slt i64 %mf_1, 256
  %mf = select i1 %mf_c2, i64 256, i64 %mf_1
  %p_mf = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 9
  store i64 %mf, ptr %p_mf, align 8

  ; Initialize output buffer
  %bi_rc = call i32 @buf_init(ptr %ctx, i64 65536)
  %bi_ok = icmp eq i32 %bi_rc, 0
  br i1 %bi_ok, label %emit_header, label %ret_fail

emit_header:
  %has_il = call i32 @gm_has_init_loop(ptr %ctx, ptr %init_node, i32 0)
  %use_pi = icmp ne i32 %has_il, 0
  %init_wg = select i1 %use_pi, i64 64, i64 1
  call void @gm_put_str(ptr %ctx, ptr @.g_meta1)
  call void @gm_put_i64(ptr %ctx, i64 %meta_nv)
  call void @gm_put_str(ptr %ctx, ptr @.g_meta2)
  call void @gm_put_i64(ptr %ctx, i64 %words_use)
  call void @gm_put_str(ptr %ctx, ptr @.g_meta3)
  call void @gm_put_i64(ptr %ctx, i64 %mf)
  call void @gm_put_str(ptr %ctx, ptr @.g_meta4)
  %hiv64 = sext i32 %has_iv to i64
  call void @gm_put_i64(ptr %ctx, i64 %hiv64)
  call void @gm_put_str(ptr %ctx, ptr @.g_meta5)
  %dlf64 = sext i32 %dlf to i64
  call void @gm_put_i64(ptr %ctx, i64 %dlf64)
  call void @gm_put_str(ptr %ctx, ptr @.g_meta6)
  call void @gm_put_i64(ptr %ctx, i64 %init_wg)
  call void @gm_put_str(ptr %ctx, ptr @.g_meta7)
  %vn_len_p = alloca i64, align 8
  br label %vn_loop
vn_loop:
  %vni = phi i64 [ 0, %emit_header ], [ %nvni, %vn_next ]
  %vnd = icmp sge i64 %vni, %nv64
  br i1 %vnd, label %vn_done, label %vn_step
vn_step:
  %vn_gt0 = icmp sgt i64 %vni, 0
  br i1 %vn_gt0, label %vn_cma, label %vn_var
vn_cma:
  call void @gm_put_str(ptr %ctx, ptr @.g_cma)
  br label %vn_var
vn_var:
  %vn_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %vni
  %vn_vs = load i32, ptr %vn_vp, align 4
  %vn_str = call ptr @intern_get_str(i32 %vn_vs, ptr %vn_len_p)
  %vn_l = load i64, ptr %vn_len_p, align 8
  call i32 @buf_push_bytes(ptr %ctx, ptr %vn_str, i64 %vn_l)
  %vn_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %vni
  %vn_fs = load i32, ptr %vn_fp, align 4
  %vn_hf = icmp sgt i32 %vn_fs, 0
  br i1 %vn_hf, label %vn_fld, label %vn_chk_fn
vn_chk_fn:
  %vn_is_fn = icmp slt i32 %vn_fs, 0
  br i1 %vn_is_fn, label %vn_fn_idx, label %vn_next
vn_fn_idx:
  %vn_neg = sub i32 0, %vn_fs
  %vn_k = sub i32 %vn_neg, 1
  %vn_k64 = sext i32 %vn_k to i64
  call void @gm_put_str(ptr %ctx, ptr @.g_lbr)
  call void @gm_put_i64(ptr %ctx, i64 %vn_k64)
  call void @gm_put_str(ptr %ctx, ptr @.g_rbr)
  br label %vn_next
vn_fld:
  call void @gm_put_str(ptr %ctx, ptr @.g_dot)
  %vn_fstr = call ptr @intern_get_str(i32 %vn_fs, ptr %vn_len_p)
  %vn_fl = load i64, ptr %vn_len_p, align 8
  call i32 @buf_push_bytes(ptr %ctx, ptr %vn_fstr, i64 %vn_fl)
  br label %vn_next
vn_next:
  %nvni = add i64 %vni, 1
  br label %vn_loop
vn_done:
  call void @gm_put_str(ptr %ctx, ptr @.g_nl)
  call void @gm_put_str(ptr %ctx, ptr @.g_mod_hdr)

  ; 1. Emit @init_kernel
  %p_em0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  store i32 0, ptr %p_em0, align 4
  %p_nr0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 3
  store i64 0, ptr %p_nr0, align 8
  ; Reset cur_regs & nxt_regs to -1
  br label %rst_init
rst_init:
  %ri = phi i64 [ 0, %vn_done ], [ %nri, %rst_step ]
  %rd = icmp sge i64 %ri, 16
  br i1 %rd, label %emit_init_k, label %rst_step
rst_step:
  %rcp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %ri
  store i64 -1, ptr %rcp, align 8
  %rnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ri
  store i64 -1, ptr %rnp, align 8
  %nri = add i64 %ri, 1
  br label %rst_init

emit_init_k:
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig1)
  call void @gm_put_str(ptr %ctx, ptr @.g_nm_init)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig2)
  call void @gm_put_str(ptr %ctx, ptr @.g_wg256)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig3)
  %p_pia = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 33
  %pia_v = select i1 %use_pi, i32 1, i32 0
  store i32 %pia_v, ptr %p_pia, align 4
  %ipre_s = select i1 %use_pi, ptr @.g_init_par_pre, ptr @.g_init_pre
  call void @gm_put_str(ptr %ctx, ptr %ipre_s)
  %r_in = call i64 @gm_emit_action_one(ptr %ctx, ptr %init_node, ptr null, i64 0, i64 0, i32 1, i64 -11)
  store i32 0, ptr %p_pia, align 4
  %ok_in = icmp sge i64 %r_in, 0
  br i1 %ok_in, label %init_k_fin, label %fail_free
init_k_fin:
  br i1 %use_pi, label %init_k_par_fin, label %init_k_ser_fin
init_k_par_fin:
  call void @gm_put_str(ptr %ctx, ptr @.g_gzero)
  call void @gm_put_str(ptr %ctx, ptr @.g_gend_eq)
  call void @gm_put_reg(ptr %ctx, i64 %r_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_gend_z)
  call void @gm_put_str(ptr %ctx, ptr @.g_init_par_post)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_end)
  br label %init_k_done
init_k_ser_fin:
  call void @gm_put_str(ptr %ctx, ptr @.g_init_post)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_end)
  br label %init_k_done
init_k_done:

  ; 2. Emit @bfs_step_ab
  %r_ab = call i32 @gm_emit_bfs_kernel(ptr %ctx, ptr @.g_nm_ab, ptr %next_node, i32 1)
  %ok_ab = icmp eq i32 %r_ab, 0
  br i1 %ok_ab, label %emit_pab, label %fail_free

emit_pab:
  ; 3. Emit @prepare_next_ab
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig1)
  call void @gm_put_str(ptr %ctx, ptr @.g_nm_pab)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig2)
  call void @gm_put_str(ptr %ctx, ptr @.g_wg1)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig3)
  call void @gm_put_str(ptr %ctx, ptr @.g_prep_body)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_end)

  ; 4. Emit @bfs_step_ba
  %r_ba = call i32 @gm_emit_bfs_kernel(ptr %ctx, ptr @.g_nm_ba, ptr %next_node, i32 2)
  %ok_ba = icmp eq i32 %r_ba, 0
  br i1 %ok_ba, label %emit_pba, label %fail_free

emit_pba:
  ; 5. Emit @prepare_next_ba
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig1)
  call void @gm_put_str(ptr %ctx, ptr @.g_nm_pba)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig2)
  call void @gm_put_str(ptr %ctx, ptr @.g_wg1)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_sig3)
  call void @gm_put_str(ptr %ctx, ptr @.g_prep_body)
  call void @gm_put_str(ptr %ctx, ptr @.g_fn_end)
  ; 6. Emit @edges_kernel when PROPERTY liveness is configured (moves edge extraction onto GPU!)
  %p_ek_np = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %ek_np = load i64, ptr %p_ek_np, align 8
  %want_ek = icmp sgt i64 %ek_np, 0
  br i1 %want_ek, label %emit_ek, label %emit_mod_end
emit_ek:
  %r_ek = call i32 @gm_emit_edges_kernel(ptr %ctx, ptr %next_node)
  %ok_ek = icmp eq i32 %r_ek, 0
  br i1 %ok_ek, label %emit_mod_end, label %fail_free
emit_mod_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_mod_end)

  ; Write emitted MLIR to %out_path via raw syscalls (O_WRONLY | O_CREAT | O_TRUNC = 0x601 on Darwin/Linux -> use 1537? Wait: check codegen.ll flags!)
  %fd = call i32 @sys_open(ptr %out_path, i32 1537, i32 420)
  %fd_ok = icmp sge i32 %fd, 0
  br i1 %fd_ok, label %do_write, label %fail_free

do_write:
  %data = load ptr, ptr %ctx, align 8
  %p_len = getelementptr inbounds %Buf, ptr %ctx, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  call i64 @sys_write(i32 %fd, ptr %data, i64 %len)
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %ctx)
  ret i32 0

fail_free:
  call void @buf_free(ptr %ctx)
  ret i32 -1

ret_fail:
  ret i32 -1
}
