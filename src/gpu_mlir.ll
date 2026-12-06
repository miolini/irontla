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
@g_gpu_last_var_sym    = global [128 x i32] zeroinitializer, align 4
@g_gpu_last_fld_sym    = global [128 x i32] zeroinitializer, align 4
@g_gpu_last_min        = global [128 x i64] zeroinitializer, align 8
@g_gpu_last_span       = global [128 x i64] zeroinitializer, align 8
@g_gpu_last_shift      = global [128 x i64] zeroinitializer, align 8
@g_gpu_last_mask       = global [128 x i64] zeroinitializer, align 8
@g_gpu_last_dlo        = global [128 x i64] zeroinitializer, align 8
@g_gpu_last_nenums     = global i32 0, align 4
@g_gpu_last_enum_syms  = global [64 x i32] zeroinitializer, align 4
@g_gpu_last_enum_is_model = global [64 x i32] zeroinitializer, align 4
@g_gpu_nconstrs        = internal global i32 0, align 4
@g_gpu_constr_nodes    = internal global [16 x ptr] zeroinitializer, align 8
@g_gpu_u_bidx_reg      = internal global i64 -1, align 8
@g_gpu_at_set_slot     = internal global i32 -1, align 4
@g_gpu_at_row_base     = internal global i32 -1, align 4
@g_gpu_intern_hi       = internal global i32 0, align 4
@g_gpu_enum_lo_next    = internal global i32 0, align 4
@g_gpu_enum_hi_next    = internal global i32 32, align 4
@g_gpu_has_packed_tup  = internal global i32 0, align 4
@g_gpu_pk_tup_set_slot = internal global i32 -1, align 4
@g_gpu_use_hash        = internal global i32 0, align 4
@g_gpu_hash_export     = global i32 0, align 4
@g_gpu_for_res_stk     = internal global [32 x i64] zeroinitializer, align 8
@g_gpu_for_res_sp      = internal global i32 0, align 4
@g_gpu_slot_is_set     = global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_set_cnt    = global [130 x i32] zeroinitializer, align 4
@g_gpu_slot_set_elems  = global [2080 x i64] zeroinitializer, align 8
@g_gpu_slot_set_is_enum = global [128 x i32] zeroinitializer, align 4
@g_gpu_loc_set_slot    = internal global [32 x i32] [i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1], align 4
@g_gpu_loc_alias_var   = internal global [32 x i32] zeroinitializer, align 4
@g_gpu_loc_alias_nxt   = internal global [32 x i32] zeroinitializer, align 4
@g_gpu_slot_set_tup_k  = global [130 x i32] zeroinitializer, align 4
@g_gpu_rec_tbl_cnt     = global i32 0, align 4
@g_gpu_rec_tbl_key     = global [256 x i64] zeroinitializer, align 8
@g_gpu_rec_tbl_nf      = global [256 x i32] zeroinitializer, align 4
@g_gpu_rec_tbl_fsym    = global [1024 x i32] zeroinitializer, align 4
@g_gpu_rec_tbl_vals    = global [1024 x i64] zeroinitializer, align 8
@g_gpu_rec_tmp_fsym    = global [4 x i32] zeroinitializer, align 4
@g_gpu_rec_tmp_vals    = global [4 x i64] zeroinitializer, align 8
@g_gpu_sym_nsets       = global i32 0, align 4
@g_gpu_slot_is_bool    = global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_is_enum    = global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_set_tup_is_enum = global [520 x i32] zeroinitializer, align 4
@g_gpu_cset_is_enum    = internal global [16 x i32] zeroinitializer, align 4
@g_gpu_last_fold_is_enum = internal global i32 0, align 4
@g_gpu_last_dom_is_enum  = internal global i32 0, align 4
@g_gpu_sym_lo          = global [2 x i64] zeroinitializer, align 8
@g_gpu_sym_hi          = global [2 x i64] zeroinitializer, align 8
@.g_perm_s             = private unnamed_addr constant [13 x i8] c"Permutations\00"
@.g_perm2              = private unnamed_addr constant [4 x i32] [i32 0, i32 1, i32 1, i32 0]
@.g_perm3              = private unnamed_addr constant [18 x i32] [
  i32 0, i32 1, i32 2,  i32 0, i32 2, i32 1,
  i32 1, i32 0, i32 2,  i32 1, i32 2, i32 0,
  i32 2, i32 0, i32 1,  i32 2, i32 1, i32 0
]
@.g_perm4              = private unnamed_addr constant [96 x i32] [
  i32 0, i32 1, i32 2, i32 3,  i32 0, i32 1, i32 3, i32 2,
  i32 0, i32 2, i32 1, i32 3,  i32 0, i32 2, i32 3, i32 1,
  i32 0, i32 3, i32 1, i32 2,  i32 0, i32 3, i32 2, i32 1,
  i32 1, i32 0, i32 2, i32 3,  i32 1, i32 0, i32 3, i32 2,
  i32 1, i32 2, i32 0, i32 3,  i32 1, i32 2, i32 3, i32 0,
  i32 1, i32 3, i32 0, i32 2,  i32 1, i32 3, i32 2, i32 0,
  i32 2, i32 0, i32 1, i32 3,  i32 2, i32 0, i32 3, i32 1,
  i32 2, i32 1, i32 0, i32 3,  i32 2, i32 1, i32 3, i32 0,
  i32 2, i32 3, i32 0, i32 1,  i32 2, i32 3, i32 1, i32 0,
  i32 3, i32 0, i32 1, i32 2,  i32 3, i32 0, i32 2, i32 1,
  i32 3, i32 1, i32 0, i32 2,  i32 3, i32 1, i32 2, i32 0,
  i32 3, i32 2, i32 0, i32 1,  i32 3, i32 2, i32 1, i32 0
]
@g_gpu_slot_set_tup_vals = global [8320 x i64] zeroinitializer, align 8
@g_gpu_loc_tup_k       = internal global [32 x i32] zeroinitializer, align 4
@g_gpu_loc_tup_regs    = internal global [128 x i64] zeroinitializer, align 8
@g_gpu_loc_has_const   = internal global [32 x i32] zeroinitializer, align 4
@g_gpu_loc_const_val   = internal global [32 x i64] zeroinitializer, align 8
@g_gpu_loc_op_ptr      = internal global [32 x ptr] zeroinitializer, align 8
@g_gpu_slot_d2_len     = global [128 x i64] zeroinitializer, align 8
@g_gpu_slot_d2_lo      = global [128 x i64] zeroinitializer, align 8
@g_gpu_slot_d1_lo      = global [128 x i64] zeroinitializer, align 8
@g_gpu_slot_rfld       = global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_cfg_span   = internal global [128 x i32] zeroinitializer, align 4
@g_gpu_loc_set_rem     = internal global [32 x i32] [i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1, i32 -1], align 4
@g_gpu_call_depth      = internal global i32 0, align 4
@g_gpu_root_mod        = internal global ptr null, align 8
@g_gpu_slot_dyn        = internal global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_has_c      = internal global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_cmin       = internal global [128 x i64] zeroinitializer, align 8
@g_gpu_slot_cmax       = internal global [128 x i64] zeroinitializer, align 8
@g_gpu_slot_has_subset = internal global [128 x i32] zeroinitializer, align 4
@g_gpu_scan_pass       = internal global i32 0, align 4
@g_gpu_slot_gbad       = internal global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_ghas       = internal global [128 x i32] zeroinitializer, align 4
@g_gpu_slot_gmin       = internal global [128 x i64] zeroinitializer, align 8
@g_gpu_slot_gmax       = internal global [128 x i64] zeroinitializer, align 8
@g_gpu_bnd_cnt         = internal global i32 0, align 4
@g_gpu_bnd_sym         = internal global [16 x i32] zeroinitializer, align 4
@g_gpu_bnd_lo          = internal global [16 x i64] zeroinitializer, align 8
@g_gpu_bnd_hi          = internal global [16 x i64] zeroinitializer, align 8
@g_gpu_bnd_tup_slot    = internal global [16 x i32] zeroinitializer, align 4
@g_gpu_collect_all     = internal global i32 0, align 4
@g_gpu_in_audit        = internal global i32 0, align 4
@g_gpu_leaf_failed     = internal global i32 0, align 4
@g_gpu_cur_op_sym      = internal global i32 0, align 4
@g_gpu_blk_cnt         = internal global i32 0, align 4
@g_gpu_blk_kind        = internal global [32 x ptr] zeroinitializer, align 8
@g_gpu_blk_op_sym      = internal global [32 x i32] zeroinitializer, align 4
@g_gpu_blk_line        = internal global [32 x i32] zeroinitializer, align 4
@g_gpu_last_has_rng    = global [128 x i32] zeroinitializer, align 4
@g_gpu_last_bitset_states = global i64 0, align 8
@g_gpu_last_bs_overflow = global i32 0, align 4
@.gm_p_ok1             = private unnamed_addr constant [23 x i8] c"GPU Report: ELIGIBLE (\00"
@.gm_p_no1             = private unnamed_addr constant [25 x i8] c"GPU Report: INELIGIBLE (\00"
@.gm_p_end             = private unnamed_addr constant [3 x i8] c")\0A\00"
@.gm_p_blk1            = private unnamed_addr constant [11 x i8] c"  Blocker \00"
@.gm_p_blk2            = private unnamed_addr constant [15 x i8] c": unsupported \00"
@.gm_p_in              = private unnamed_addr constant [5 x i8] c" in \00"
@.gm_j_elig            = private unnamed_addr constant [13 x i8] c"{\22eligible\22:\00"
@.gm_j_true            = private unnamed_addr constant [5 x i8] c"true\00"
@.gm_j_false           = private unnamed_addr constant [6 x i8] c"false\00"
@.gm_j_bs              = private unnamed_addr constant [18 x i8] c",\22bitset_states\22:\00"
@.gm_j_rsn             = private unnamed_addr constant [12 x i8] c",\22reason\22:\22\00"
@.gm_j_slots           = private unnamed_addr constant [12 x i8] c"\22,\22slots\22:[\00"
@.gm_j_sname           = private unnamed_addr constant [10 x i8] c"{\22name\22:\22\00"
@.gm_j_sspan           = private unnamed_addr constant [10 x i8] c"\22,\22span\22:\00"
@.gm_j_sdef            = private unnamed_addr constant [14 x i8] c",\22defaulted\22:\00"
@.gm_j_blks            = private unnamed_addr constant [15 x i8] c"],\22blockers\22:[\00"
@.gm_j_bcon            = private unnamed_addr constant [15 x i8] c"{\22construct\22:\22\00"
@.gm_j_bop             = private unnamed_addr constant [15 x i8] c"\22,\22operator\22:\22\00"
@.gm_j_bln             = private unnamed_addr constant [10 x i8] c"\22,\22line\22:\00"
@.gm_j_pok             = private unnamed_addr constant [15 x i8] c",\22product_ok\22:\00"
@.gm_j_cblks           = private unnamed_addr constant [25 x i8] c"],\22construct_blockers\22:[\00"
@.gm_j_end             = private unnamed_addr constant [4 x i8] c"]}\0A\00"
@.gm_j_bs_con          = private unnamed_addr constant [15 x i8] c"bitset_product\00"
@.gm_j_cfg_con         = private unnamed_addr constant [7 x i8] c"config\00"
@.gm_j_esc_q           = private unnamed_addr constant [3 x i8] c"\5C\22\00"
@.gm_j_esc_b           = private unnamed_addr constant [3 x i8] c"\5C\5C\00"
@.gm_d_def             = private unnamed_addr constant [10 x i8] c"[default]\00"
@.g_card_s             = private unnamed_addr constant [12 x i8] c"Cardinality\00"
@.g_len_s              = private unnamed_addr constant [4 x i8] c"Len\00"
@.g_head_s             = private unnamed_addr constant [5 x i8] c"Head\00"
@.g_tail_s             = private unnamed_addr constant [5 x i8] c"Tail\00"
@.g_append_s           = private unnamed_addr constant [7 x i8] c"Append\00"
@.g_isfin_s            = private unnamed_addr constant [12 x i8] c"IsFiniteSet\00"
@.g_seq_s              = private unnamed_addr constant [4 x i8] c"Seq\00"
@.g_toset_s            = private unnamed_addr constant [6 x i8] c"ToSet\00"
@.g_selseq_s           = private unnamed_addr constant [10 x i8] c"SelectSeq\00"
@.g_ffos_s             = private unnamed_addr constant [18 x i8] c"FoldFunctionOnSet\00"
@.g_band_s             = private unnamed_addr constant [11 x i8] c"BitwiseAnd\00"
@.g_bor_s              = private unnamed_addr constant [10 x i8] c"BitwiseOr\00"
@.g_nat_s              = private unnamed_addr constant [4 x i8] c"Nat\00"
@.g_typeok_s           = private unnamed_addr constant [7 x i8] c"TypeOK\00"
@.g_typeinv_s          = private unnamed_addr constant [14 x i8] c"TypeInvariant\00"
@.g_typeinv2_s         = private unnamed_addr constant [8 x i8] c"TypeInv\00"
@.g_int_s              = private unnamed_addr constant [4 x i8] c"Int\00"
@.g_amp_s              = private unnamed_addr constant [2 x i8] c"&\00"
@.g_bar_s              = private unnamed_addr constant [2 x i8] c"|\00"
@.g_dot_len            = private unnamed_addr constant [5 x i8] c".len\00"
@.g_nm_edges           = private unnamed_addr constant [13 x i8] c"edges_kernel\00"
@.g_ld_ctrl            = private unnamed_addr constant [22 x i8] c" = memref.load %ctrl[\00"
@.g_edge_post          = private unnamed_addr constant [142 x i8] c"      scf.yield %g_end : i32\0A        } else {\0A          scf.yield %c0_g : i32\0A        }\0A        scf.yield %g_acc : i32\0A      }\0A\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
@.gm_r_unsup   = private unnamed_addr constant [54 x i8] c"unsupported expression or operator in Init/Next/Inv\00\00\00"
@.gm_r_nvars   = private unnamed_addr constant [42 x i8] c"state variables must be between 1 and 128\00"
@.gm_r_feat    = private unnamed_addr constant [61 x i8] c"SYMMETRY directive requires CPU\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00"
@.gm_r_slots0  = private unnamed_addr constant [80 x i8] c"expanded state slots exceed 128 (functions use 1 slot/elem) or unsupported Init\00"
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
@.gm_k_case    = private unnamed_addr constant [5 x i8]  c"CASE\00"
@.gm_k_choose  = private unnamed_addr constant [7 x i8]  c"CHOOSE\00"
@.gm_k_str     = private unnamed_addr constant [15 x i8] c"string literal\00"
@.gm_k_mval    = private unnamed_addr constant [12 x i8] c"model value\00"
@.gm_k_ident   = private unnamed_addr constant [11 x i8] c"identifier\00"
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
  %nn = icmp ne ptr %node, null
  br i1 %nn, label %decode, label %ret
decode:
  %k = load i32, ptr %node, align 4
  %p_ln = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %ln32 = load i32, ptr %p_ln, align 4
  %ln64 = sext i32 %ln32 to i64
  switch i32 %k, label %k_def [
    i32 3,  label %k_3
    i32 4,  label %k_4
    i32 7,  label %k_7
    i32 11, label %k_11
    i32 14, label %k_14
    i32 15, label %k_15
    i32 18, label %k_18
    i32 20, label %k_20
    i32 21, label %k_21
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
k_3:  br label %k_join
k_4:  br label %k_join
k_7:  br label %k_join
k_11: br label %k_join
k_14: br label %k_join
k_15: br label %k_join
k_18: br label %k_join
k_20: br label %k_join
k_21: br label %k_join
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
  %kname = phi ptr [ @.gm_k_str, %k_3 ], [ @.gm_k_ident, %k_4 ], [ @.gm_k_mval, %k_7 ], [ @.gm_k_bin, %k_11 ], [ @.gm_k_if, %k_14 ], [ @.gm_k_case, %k_15 ], [ @.gm_k_unch, %k_18 ], [ @.gm_k_quant, %k_20 ], [ @.gm_k_choose, %k_21 ], [ @.gm_k_set, %k_23 ], [ @.gm_k_sflt, %k_24 ], [ @.gm_k_smap, %k_25 ], [ @.gm_k_seq, %k_26 ], [ @.gm_k_rec, %k_32 ], [ @.gm_k_fdef, %k_34 ], [ @.gm_k_fapp, %k_36 ], [ @.gm_k_exc, %k_37 ], [ @.gm_k_call, %k_40 ], [ @.gm_k_expr, %k_def ]
  ; Record into multi-blocker table when auditing leaves (deepest/first failure per leaf)
  %ca = load i32, ptr @g_gpu_in_audit, align 4
  %lf = load i32, ptr @g_gpu_leaf_failed, align 4
  %ca_b1 = icmp ne i32 %ca, 0
  %ca_b2 = icmp eq i32 %lf, 0
  %ca_b = and i1 %ca_b1, %ca_b2
  br i1 %ca_b, label %blk_dedup, label %chk_first
blk_dedup:
  store i32 1, ptr @g_gpu_leaf_failed, align 4
  %bc = load i32, ptr @g_gpu_blk_cnt, align 4
  %bc64 = sext i32 %bc to i64
  br label %blk_l
blk_l:
  %bi = phi i64 [ 0, %blk_dedup ], [ %nbi, %blk_n ]
  %bd = icmp sge i64 %bi, %bc64
  br i1 %bd, label %blk_add, label %blk_s
blk_s:
  %bkp = getelementptr inbounds [32 x ptr], ptr @g_gpu_blk_kind, i64 0, i64 %bi
  %bkv = load ptr, ptr %bkp, align 8
  %blp = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_line, i64 0, i64 %bi
  %blv = load i32, ptr %blp, align 4
  %bm1 = icmp eq ptr %bkv, %kname
  %bm2 = icmp eq i32 %blv, %ln32
  %bm = and i1 %bm1, %bm2
  br i1 %bm, label %chk_first, label %blk_n
blk_n:
  %nbi = add i64 %bi, 1
  br label %blk_l
blk_add:
  %bfit = icmp slt i32 %bc, 32
  br i1 %bfit, label %blk_put, label %chk_first
blk_put:
  %bkp2 = getelementptr inbounds [32 x ptr], ptr @g_gpu_blk_kind, i64 0, i64 %bc64
  %bop2 = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_op_sym, i64 0, i64 %bc64
  %blp2 = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_line, i64 0, i64 %bc64
  %cur_op = load i32, ptr @g_gpu_cur_op_sym, align 4
  store ptr %kname, ptr %bkp2, align 8
  store i32 %cur_op, ptr %bop2, align 4
  store i32 %ln32, ptr %blp2, align 4
  %bc1 = add i32 %bc, 1
  store i32 %bc1, ptr @g_gpu_blk_cnt, align 4
  br label %chk_first
chk_first:
  %had = load i32, ptr @g_gpu_fail_has_detail, align 4
  %is0 = icmp eq i32 %had, 0
  br i1 %is0, label %fmt, label %ret
fmt:
  store i32 1, ptr @g_gpu_fail_has_detail, align 4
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
  [32 x i32], [32 x i64],
  [128 x i64], [128 x i64], [128 x i32],
  [128 x i64], [128 x i64],
  [16 x ptr],
  [128 x i32], [128 x i32],
  i64, i32, i32,
  i32, [128 x i64], [128 x i64],
  i32, i64, i32,
  i32, [64 x i32],
  i32, [16 x i32], [16 x i64], [16 x i64],
  [128 x i64]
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
  %p4a = call i64 @gm_sbuf_i64(ptr %dst, i64 %p3, i64 %sp_v)
  br i1 %has_r, label %next, label %add_def
add_def:
  %p4d = call i64 @gm_sbuf_cstr(ptr %dst, i64 %p4a, ptr @.gm_d_def)
  br label %next
next:
  %p4 = phi i64 [ %p4a, %nm ], [ %p4d, %add_def ]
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
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_char(i32, i8)
declare void @io_write_nl(i32)
declare void @io_write_i64(i32, i64)
declare i32  @arena_init(ptr, i64)
declare void @arena_destroy(ptr)
declare ptr  @eval_expr(ptr, ptr, ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)

define internal i32 @gm_val_to_i64(ptr %ctx, ptr %val, ptr %out_v) {
entry:
  %nn = icmp ne ptr %val, null
  br i1 %nn, label %sw, label %fail
sw:
  %tag = load i32, ptr %val, align 4
  %pa = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %a = load i64, ptr %pa, align 8
  switch i32 %tag, label %fail [
    i32 0, label %is_int
    i32 1, label %is_int
    i32 2, label %is_str
    i32 3, label %is_mod
  ]
is_int:
  store i64 %a, ptr %out_v, align 8
  ret i32 1
is_str:
  %s32 = trunc i64 %a to i32
  %se = call i64 @gm_intern_enum(ptr %ctx, i32 %s32)
  %sok = icmp sge i64 %se, 0
  br i1 %sok, label %ok_e, label %fail
is_mod:
  %m32 = trunc i64 %a to i32
  %me = call i64 @gm_intern_enum(ptr %ctx, i32 %m32)
  %mok = icmp sge i64 %me, 0
  br i1 %mok, label %ok_m, label %fail
ok_m:
  %mp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %me
  store i32 1, ptr %mp, align 4
  store i64 %me, ptr %out_v, align 8
  ret i32 1
ok_e:
  store i64 %se, ptr %out_v, align 8
  ret i32 1
fail:
  ret i32 0
}

define internal i64 @gm_eval_const_fn_mask(ptr %ctx, ptr %fn_node, i64 %r_arg, i32 %ref_slot) {
entry:
  %rs_ok = icmp sge i32 %ref_slot, 0
  br i1 %rs_ok, label %init_ar, label %fail
init_ar:
  %ar = alloca %Arena, align 8
  %arc = call i32 @arena_init(ptr %ar, i64 4194304)
  %aok = icmp eq i32 %arc, 0
  br i1 %aok, label %do_eval, label %fail
do_eval:
  %env = alloca %Env, align 8
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %e0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 0
  store ptr %mod, ptr %e0, align 8
  %e1 = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  store ptr null, ptr %e1, align 8
  %e2 = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  store ptr null, ptr %e2, align 8
  %e3 = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  store ptr null, ptr %e3, align 8
  %e4 = getelementptr inbounds %Env, ptr %env, i32 0, i32 4
  store ptr null, ptr %e4, align 8
  %e5 = getelementptr inbounds %Env, ptr %env, i32 0, i32 5
  store i32 0, ptr %e5, align 4
  %e6 = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  store i32 0, ptr %e6, align 4
  %fv = call ptr @eval_expr(ptr %ar, ptr %env, ptr %fn_node)
  %fv_nn = icmp ne ptr %fv, null
  br i1 %fv_nn, label %chk_fn, label %fail_ar
chk_fn:
  %ftag = load i32, ptr %fv, align 4
  %is_fn = icmp eq i32 %ftag, 7
  br i1 %is_fn, label %chk_len, label %fail_ar
chk_len:
  %p_fl = getelementptr inbounds %Val, ptr %fv, i32 0, i32 3
  %flen = load i64, ptr %p_fl, align 8
  %fl1 = icmp sgt i64 %flen, 0
  %fl2 = icmp sle i64 %flen, 64
  %fl_ok = and i1 %fl1, %fl2
  br i1 %fl_ok, label %prep, label %fail_ar
prep:
  %p_fd = getelementptr inbounds %Val, ptr %fv, i32 0, i32 5
  %fdata = load ptr, ptr %p_fd, align 8
  %rs64 = sext i32 %ref_slot to i64
  %rcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %rs64
  %rcnt32 = load i32, ptr %rcp, align 4
  %rcnt = sext i32 %rcnt32 to i64
  %rbase = shl i64 %rs64, 4
  %r_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %kv_p = alloca i64, align 8
  %ev_p = alloca i64, align 8
  %sl_p = alloca i64, align 8
  br label %floop
floop:
  %fi = phi i64 [ 0, %prep ], [ %nfi, %fnext ]
  %r_acc = phi i64 [ %r_acc0, %prep ], [ %r_nacc, %fnext ]
  %fd = icmp sge i64 %fi, %flen
  br i1 %fd, label %done, label %fstep
fstep:
  %kp = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %vp = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %kval = load ptr, ptr %kp, align 8
  %vval = load ptr, ptr %vp, align 8
  %kok = call i32 @gm_val_to_i64(ptr %ctx, ptr %kval, ptr %kv_p)
  %kokb = icmp ne i32 %kok, 0
  br i1 %kokb, label %fstep_s, label %fail_ar
fstep_s:
  store i64 0, ptr %sl_p, align 8
  %sarr = call ptr @val_set_to_array(ptr %ar, ptr %vval, ptr %sl_p)
  %slen = load i64, ptr %sl_p, align 8
  %s_ok = icmp sge i64 %slen, 0
  br i1 %s_ok, label %eloop, label %fail_ar
eloop:
  %ei = phi i64 [ 0, %fstep_s ], [ %nei, %enext ]
  %msk = phi i64 [ 0, %fstep_s ], [ %nmsk, %enext ]
  %ed = icmp sge i64 %ei, %slen
  br i1 %ed, label %femit, label %estep
estep:
  %ep = getelementptr inbounds ptr, ptr %sarr, i64 %ei
  %eval0 = load ptr, ptr %ep, align 8
  %eok = call i32 @gm_val_to_i64(ptr %ctx, ptr %eval0, ptr %ev_p)
  %eokb = icmp ne i32 %eok, 0
  br i1 %eokb, label %efind, label %fail_ar
efind:
  %ev = load i64, ptr %ev_p, align 8
  br label %jloop
jloop:
  %ji = phi i64 [ 0, %efind ], [ %nji, %jnext ]
  %jd = icmp sge i64 %ji, %rcnt
  br i1 %jd, label %enext_miss, label %jstep
jstep:
  %jidx = add i64 %rbase, %ji
  %jelp = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %jidx
  %jel = load i64, ptr %jelp, align 8
  %jm = icmp eq i64 %jel, %ev
  br i1 %jm, label %jhit, label %jnext
jhit:
  %jbit = shl i64 1, %ji
  %msk1 = or i64 %msk, %jbit
  br label %enext
jnext:
  %nji = add i64 %ji, 1
  br label %jloop
enext_miss:
  br label %enext
enext:
  %nmsk = phi i64 [ %msk1, %jhit ], [ %msk, %enext_miss ]
  %nei = add i64 %ei, 1
  br label %eloop
femit:
  %kv = load i64, ptr %kv_p, align 8
  %r_kv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %kv)
  %r_mv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %msk)
  %r_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_arg, i64 %r_kv, ptr @.g_t_i32)
  %r_nacc = call i64 @gm_emit_select(ptr %ctx, i64 %r_eq, i64 %r_mv, i64 %r_acc, ptr @.g_t_i32)
  br label %fnext
fnext:
  %nfi = add i64 %fi, 1
  br label %floop
done:
  call void @arena_destroy(ptr %ar)
  ret i64 %r_acc
fail_ar:
  call void @arena_destroy(ptr %ar)
  br label %fail
fail:
  ret i64 -1
}

define internal i32 @gm_fold_const_fn_i64(ptr %ctx, ptr %fn_node, i64 %arg_v, ptr %out_v) {
entry:
  %ar = alloca %Arena, align 8
  %arc = call i32 @arena_init(ptr %ar, i64 4194304)
  %aok = icmp eq i32 %arc, 0
  br i1 %aok, label %do_eval, label %fail
do_eval:
  %env = alloca %Env, align 8
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %e0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 0
  store ptr %mod, ptr %e0, align 8
  %e1 = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  store ptr null, ptr %e1, align 8
  %e2 = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  store ptr null, ptr %e2, align 8
  %e3 = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  store ptr null, ptr %e3, align 8
  %e4 = getelementptr inbounds %Env, ptr %env, i32 0, i32 4
  store ptr null, ptr %e4, align 8
  %e5 = getelementptr inbounds %Env, ptr %env, i32 0, i32 5
  store i32 0, ptr %e5, align 4
  %e6 = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  store i32 0, ptr %e6, align 4
  %fv = call ptr @eval_expr(ptr %ar, ptr %env, ptr %fn_node)
  %fv_nn = icmp ne ptr %fv, null
  br i1 %fv_nn, label %chk_tag, label %fail_ar
chk_tag:
  %ftag = load i32, ptr %fv, align 4
  %is_fn = icmp eq i32 %ftag, 7
  br i1 %is_fn, label %do_fn, label %chk_seq
chk_seq:
  %is_sq = icmp eq i32 %ftag, 5
  br i1 %is_sq, label %do_seq, label %fail_ar
do_seq:
  %p_sl = getelementptr inbounds %Val, ptr %fv, i32 0, i32 3
  %slen = load i64, ptr %p_sl, align 8
  %sidx = sub i64 %arg_v, 1
  %s1 = icmp sge i64 %sidx, 0
  %s2 = icmp slt i64 %sidx, %slen
  %sok = and i1 %s1, %s2
  br i1 %sok, label %do_seq2, label %fail_ar
do_seq2:
  %p_sd = getelementptr inbounds %Val, ptr %fv, i32 0, i32 5
  %sdata = load ptr, ptr %p_sd, align 8
  %sep = getelementptr inbounds ptr, ptr %sdata, i64 %sidx
  %sval = load ptr, ptr %sep, align 8
  %sres = call i32 @gm_val_to_i64(ptr %ctx, ptr %sval, ptr %out_v)
  call void @arena_destroy(ptr %ar)
  ret i32 %sres
do_fn:
  %p_fl = getelementptr inbounds %Val, ptr %fv, i32 0, i32 3
  %flen = load i64, ptr %p_fl, align 8
  %p_fd = getelementptr inbounds %Val, ptr %fv, i32 0, i32 5
  %fdata = load ptr, ptr %p_fd, align 8
  %kv_p = alloca i64, align 8
  br label %floop
floop:
  %fi = phi i64 [ 0, %do_fn ], [ %nfi, %fnext ]
  %fd = icmp sge i64 %fi, %flen
  br i1 %fd, label %fail_ar, label %fstep
fstep:
  %kp = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %vp = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %kval = load ptr, ptr %kp, align 8
  %vval = load ptr, ptr %vp, align 8
  %kok = call i32 @gm_val_to_i64(ptr %ctx, ptr %kval, ptr %kv_p)
  %kokb = icmp ne i32 %kok, 0
  br i1 %kokb, label %fchk, label %fnext
fchk:
  %kv = load i64, ptr %kv_p, align 8
  %km = icmp eq i64 %kv, %arg_v
  br i1 %km, label %fhit, label %fnext
fhit:
  %fres = call i32 @gm_val_to_i64(ptr %ctx, ptr %vval, ptr %out_v)
  call void @arena_destroy(ptr %ar)
  ret i32 %fres
fnext:
  %nfi = add i64 %fi, 1
  br label %floop
fail_ar:
  call void @arena_destroy(ptr %ar)
  br label %fail
fail:
  ret i32 0
}

define internal i64 @gm_eval_const_fn_i32(ptr %ctx, ptr %fn_node, i64 %r_arg) {
entry:
  %ar = alloca %Arena, align 8
  %arc = call i32 @arena_init(ptr %ar, i64 4194304)
  %aok = icmp eq i32 %arc, 0
  br i1 %aok, label %do_eval, label %fail
do_eval:
  %env = alloca %Env, align 8
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %e0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 0
  store ptr %mod, ptr %e0, align 8
  %e1 = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  store ptr null, ptr %e1, align 8
  %e2 = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  store ptr null, ptr %e2, align 8
  %e3 = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  store ptr null, ptr %e3, align 8
  %e4 = getelementptr inbounds %Env, ptr %env, i32 0, i32 4
  store ptr null, ptr %e4, align 8
  %e5 = getelementptr inbounds %Env, ptr %env, i32 0, i32 5
  store i32 0, ptr %e5, align 4
  %e6 = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  store i32 0, ptr %e6, align 4
  %fv = call ptr @eval_expr(ptr %ar, ptr %env, ptr %fn_node)
  %fv_nn = icmp ne ptr %fv, null
  br i1 %fv_nn, label %chk_tag, label %fail_ar
chk_tag:
  %ftag = load i32, ptr %fv, align 4
  %is_fn = icmp eq i32 %ftag, 7
  br i1 %is_fn, label %do_fn, label %chk_seq
chk_seq:
  %is_sq = icmp eq i32 %ftag, 5
  br i1 %is_sq, label %do_seq, label %fail_ar
do_seq:
  %p_sl = getelementptr inbounds %Val, ptr %fv, i32 0, i32 3
  %slen = load i64, ptr %p_sl, align 8
  %sl1 = icmp sgt i64 %slen, 0
  %sl2 = icmp sle i64 %slen, 64
  %sl_ok = and i1 %sl1, %sl2
  br i1 %sl_ok, label %seq_prep, label %fail_ar
seq_prep:
  %p_sd = getelementptr inbounds %Val, ptr %fv, i32 0, i32 5
  %sdata = load ptr, ptr %p_sd, align 8
  %sv_p = alloca i64, align 8
  %r_sa0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %sloop
sloop:
  %si = phi i64 [ 0, %seq_prep ], [ %nsi, %snext ]
  %r_sa = phi i64 [ %r_sa0, %seq_prep ], [ %r_nsa, %snext ]
  %sd = icmp sge i64 %si, %slen
  br i1 %sd, label %done_s, label %sstep
sstep:
  %sep = getelementptr inbounds ptr, ptr %sdata, i64 %si
  %sval = load ptr, ptr %sep, align 8
  %sok = call i32 @gm_val_to_i64(ptr %ctx, ptr %sval, ptr %sv_p)
  %sokb = icmp ne i32 %sok, 0
  br i1 %sokb, label %semit, label %fail_ar
semit:
  %sv = load i64, ptr %sv_p, align 8
  %si1 = add i64 %si, 1
  %r_sk = call i64 @gm_emit_const_i32(ptr %ctx, i64 %si1)
  %r_sv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sv)
  %r_seq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_arg, i64 %r_sk, ptr @.g_t_i32)
  %r_nsa = call i64 @gm_emit_select(ptr %ctx, i64 %r_seq, i64 %r_sv, i64 %r_sa, ptr @.g_t_i32)
  br label %snext
snext:
  %nsi = add i64 %si, 1
  br label %sloop
done_s:
  call void @arena_destroy(ptr %ar)
  ret i64 %r_sa
do_fn:
  %p_fl = getelementptr inbounds %Val, ptr %fv, i32 0, i32 3
  %flen = load i64, ptr %p_fl, align 8
  %fl1 = icmp sgt i64 %flen, 0
  %fl2 = icmp sle i64 %flen, 64
  %fl_ok = and i1 %fl1, %fl2
  br i1 %fl_ok, label %fn_prep, label %fail_ar
fn_prep:
  %p_fd = getelementptr inbounds %Val, ptr %fv, i32 0, i32 5
  %fdata = load ptr, ptr %p_fd, align 8
  %kv_p = alloca i64, align 8
  %vv_p = alloca i64, align 8
  %r_fa0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %floop
floop:
  %fi = phi i64 [ 0, %fn_prep ], [ %nfi, %fnext ]
  %r_fa = phi i64 [ %r_fa0, %fn_prep ], [ %r_nfa, %fnext ]
  %fd = icmp sge i64 %fi, %flen
  br i1 %fd, label %done_f, label %fstep
fstep:
  %kp = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %vp = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %kval = load ptr, ptr %kp, align 8
  %vval = load ptr, ptr %vp, align 8
  %kok = call i32 @gm_val_to_i64(ptr %ctx, ptr %kval, ptr %kv_p)
  %vok = call i32 @gm_val_to_i64(ptr %ctx, ptr %vval, ptr %vv_p)
  %kvok = and i32 %kok, %vok
  %kvokb = icmp ne i32 %kvok, 0
  br i1 %kvokb, label %femit, label %fail_ar
femit:
  %kv = load i64, ptr %kv_p, align 8
  %vv = load i64, ptr %vv_p, align 8
  %r_kv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %kv)
  %r_vv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %vv)
  %r_feq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_arg, i64 %r_kv, ptr @.g_t_i32)
  %r_nfa = call i64 @gm_emit_select(ptr %ctx, i64 %r_feq, i64 %r_vv, i64 %r_fa, ptr @.g_t_i32)
  br label %fnext
fnext:
  %nfi = add i64 %fi, 1
  br label %floop
done_f:
  call void @arena_destroy(ptr %ar)
  ret i64 %r_fa
fail_ar:
  call void @arena_destroy(ptr %ar)
  br label %fail
fail:
  ret i64 -1
}

; =============================================================================
; String Constants for MLIR 23.1.4 Emission
; =============================================================================
@.g_meta1 = private unnamed_addr constant [27 x i8] c"// IRONTLA_GPU_META nvars=\00"
@.g_meta2 = private unnamed_addr constant [24 x i8] c" dedup=0 visited_words=\00"
@.g_meta2_h = private unnamed_addr constant [24 x i8] c" dedup=1 visited_words=\00"
@.g_meta3 = private unnamed_addr constant [15 x i8] c" max_frontier=\00"
@.g_meta4 = private unnamed_addr constant [10 x i8] c" has_inv=\00"
@.g_meta5 = private unnamed_addr constant [17 x i8] c" check_deadlock=\00"
@.g_meta6 = private unnamed_addr constant [10 x i8] c" init_wg=\00"
@.g_meta7 = private unnamed_addr constant [12 x i8] c" var_names=\00"
@.g_meta8 = private unnamed_addr constant [12 x i8] c" inv_names=\00"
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
@.g_st_to_vis = private unnamed_addr constant [12 x i8] c", %visited[\00"
@.g_st_to_ctrl = private unnamed_addr constant [10 x i8] c", %ctrl[\00\00"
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
@.g_at_minu1 = private unnamed_addr constant [27 x i8] c" = memref.atomic_rmw minu \00"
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

define internal i64 @gm_emit_select(ptr %ctx, i64 %rcnd, i64 %rt, i64 %rf, ptr %ty_str) {
entry:
  %r = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r)
  call void @gm_put_str(ptr %ctx, ptr @.g_op_sel)
  call void @gm_put_reg(ptr %ctx, i64 %rcnd)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %rt)
  call void @gm_put_str(ptr %ctx, ptr @.g_comma)
  call void @gm_put_reg(ptr %ctx, i64 %rf)
  call void @gm_put_str(ptr %ctx, ptr %ty_str)
  ret i64 %r
}

; Portable 32-bit SWAR popcount in pure MLIR arith (works on SPIR-V/NVPTX/ROCDL)
define internal i64 @gm_emit_popcount_i32(ptr %ctx, i64 %r_x) {
entry:
  %c1   = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %c2   = call i64 @gm_emit_const_i32(ptr %ctx, i64 2)
  %c4   = call i64 @gm_emit_const_i32(ptr %ctx, i64 4)
  %c24  = call i64 @gm_emit_const_i32(ptr %ctx, i64 24)
  %m55  = call i64 @gm_emit_const_i32(ptr %ctx, i64 1431655765)
  %m33  = call i64 @gm_emit_const_i32(ptr %ctx, i64 858993459)
  %m0f  = call i64 @gm_emit_const_i32(ptr %ctx, i64 252645135)
  %m01  = call i64 @gm_emit_const_i32(ptr %ctx, i64 16843009)
  %s1   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %r_x, i64 %c1, ptr @.g_t_i32)
  %a1   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %s1, i64 %m55, ptr @.g_t_i32)
  %x1   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %r_x, i64 %a1, ptr @.g_t_i32)
  %b1   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %x1, i64 %m33, ptr @.g_t_i32)
  %s2   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %x1, i64 %c2, ptr @.g_t_i32)
  %b2   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %s2, i64 %m33, ptr @.g_t_i32)
  %x2   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %b1, i64 %b2, ptr @.g_t_i32)
  %s4   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %x2, i64 %c4, ptr @.g_t_i32)
  %x3a  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %x2, i64 %s4, ptr @.g_t_i32)
  %x3   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %x3a, i64 %m0f, ptr @.g_t_i32)
  %p1   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %x3, i64 %m01, ptr @.g_t_i32)
  %res  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %p1, i64 %c24, ptr @.g_t_i32)
  ret i64 %res
}

; Insert %val sorted and deduplicated into @g_gpu_slot_set_elems[slot*16 ..], up to 16 elems
define internal void @gm_slot_add_elem(i32 %slot, i64 %val, i32 %is_enum) {
entry:
  %ok1 = icmp sge i32 %slot, 0
  %ok2 = icmp sle i32 %slot, 129
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %go, label %done
go:
  %s64 = sext i32 %slot to i64
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %s64
  %cnt32 = load i32, ptr %cp, align 4
  %cnt = sext i32 %cnt32 to i64
  %base = shl i64 %s64, 4
  %lt16 = icmp slt i32 %slot, 128
  %is_en = icmp ne i32 %is_enum, 0
  %set_en = and i1 %lt16, %is_en
  br i1 %set_en, label %mark_en, label %find_loop
mark_en:
  %ep_en = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_set_is_enum, i64 0, i64 %s64
  store i32 1, ptr %ep_en, align 4
  br label %find_loop
find_loop:
  %i = phi i64 [ 0, %go ], [ 0, %mark_en ], [ %ni, %find_next ]
  %at_end = icmp sge i64 %i, %cnt
  br i1 %at_end, label %insert_pos, label %find_cmp
find_cmp:
  %idx = add i64 %base, %i
  %ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %idx
  %ev = load i64, ptr %ep, align 8
  %eq = icmp eq i64 %ev, %val
  br i1 %eq, label %done, label %find_gt
find_gt:
  %gt = icmp sgt i64 %ev, %val
  br i1 %gt, label %insert_pos, label %find_next
find_next:
  %ni = add i64 %i, 1
  br label %find_loop
insert_pos:
  %pos = phi i64 [ %cnt, %find_loop ], [ %i, %find_gt ]
  %full = icmp sge i64 %cnt, 16
  br i1 %full, label %done, label %shift_loop
shift_loop:
  %j = phi i64 [ %cnt, %insert_pos ], [ %nj, %shift_step ]
  %sdone = icmp sle i64 %j, %pos
  br i1 %sdone, label %do_store, label %shift_step
shift_step:
  %nj = sub i64 %j, 1
  %src_i = add i64 %base, %nj
  %dst_i = add i64 %base, %j
  %sp = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %src_i
  %dp = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %dst_i
  %sv = load i64, ptr %sp, align 8
  store i64 %sv, ptr %dp, align 8
  br label %shift_loop
do_store:
  %pi = add i64 %base, %pos
  %pp = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %pi
  store i64 %val, ptr %pp, align 8
  %ncnt = add i32 %cnt32, 1
  store i32 %ncnt, ptr %cp, align 4
  br label %done
done:
  ret void
}

; Insert a k-tuple (2 <= k <= 4) into @g_gpu_slot_set_tup_vals[(slot*16 + i)*4 + 0..k-1]
define internal void @gm_slot_add_tup(i32 %slot, i32 %k, ptr %vals) {
entry:
  %ok1 = icmp sge i32 %slot, 0
  %ok2 = icmp sle i32 %slot, 129
  %ok3 = icmp sge i32 %k, 2
  %ok4 = icmp sle i32 %k, 4
  %ok12 = and i1 %ok1, %ok2
  %ok34 = and i1 %ok3, %ok4
  %ok = and i1 %ok12, %ok34
  br i1 %ok, label %go, label %done
go:
  %s64 = sext i32 %slot to i64
  %k64 = sext i32 %k to i64
  %tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %s64
  store i32 %k, ptr %tkp, align 4
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %s64
  %cnt32 = load i32, ptr %cp, align 4
  %cnt = sext i32 %cnt32 to i64
  %base = shl i64 %s64, 4
  br label %dup_l
dup_l:
  %i = phi i64 [ 0, %go ], [ %ni, %dup_n ]
  %dd = icmp sge i64 %i, %cnt
  br i1 %dd, label %do_ins, label %dup_c
dup_c:
  %eidx = add i64 %base, %i
  %tbase = shl i64 %eidx, 2
  br label %cmp_l
cmp_l:
  %c = phi i64 [ 0, %dup_c ], [ %nc, %cmp_s ]
  %cd = icmp sge i64 %c, %k64
  br i1 %cd, label %done, label %cmp_s
cmp_s:
  %ti = add i64 %tbase, %c
  %tp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %ti
  %tv = load i64, ptr %tp, align 8
  %vp = getelementptr inbounds i64, ptr %vals, i64 %c
  %vv = load i64, ptr %vp, align 8
  %eq = icmp eq i64 %tv, %vv
  %nc = add i64 %c, 1
  br i1 %eq, label %cmp_l, label %dup_n
dup_n:
  %ni = add i64 %i, 1
  br label %dup_l
do_ins:
  %full = icmp sge i64 %cnt, 16
  br i1 %full, label %done, label %ins_l0
ins_l0:
  %neidx = add i64 %base, %cnt
  %ntbase = shl i64 %neidx, 2
  br label %ins_l
ins_l:
  %ic = phi i64 [ 0, %ins_l0 ], [ %nic, %ins_s ]
  %id = icmp sge i64 %ic, %k64
  br i1 %id, label %ins_fin, label %ins_s
ins_s:
  %vp2 = getelementptr inbounds i64, ptr %vals, i64 %ic
  %vv2 = load i64, ptr %vp2, align 8
  %nti = add i64 %ntbase, %ic
  %ntp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %nti
  store i64 %vv2, ptr %ntp, align 8
  %nic = add i64 %ic, 1
  br label %ins_l
ins_fin:
  %ncnt = add i32 %cnt32, 1
  store i32 %ncnt, ptr %cp, align 4
  br label %done
done:
  ret void
}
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
  %ihi = load i32, ptr @g_gpu_intern_hi, align 4
  %use_hi = icmp ne i32 %ihi, 0
  br i1 %use_hi, label %add_hi, label %add_lo
add_hi:
  %hn = load i32, ptr @g_gpu_enum_hi_next, align 4
  %hfit = icmp slt i32 %hn, 64
  br i1 %hfit, label %put_hi, label %add_lo
put_hi:
  %hn1 = add i32 %hn, 1
  store i32 %hn1, ptr @g_gpu_enum_hi_next, align 4
  %hn64 = sext i32 %hn to i64
  %p_mlh = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 14
  %mlh = load i64, ptr %p_mlh, align 8
  %mlgt = icmp sgt i64 %hn64, %mlh
  %nmlh = select i1 %mlgt, i64 %hn64, i64 %mlh
  store i64 %nmlh, ptr %p_mlh, align 8
  br label %put
add_lo:
  %ln = load i32, ptr @g_gpu_enum_lo_next, align 4
  %lfit = icmp slt i32 %ln, 32
  br i1 %lfit, label %put_lo, label %add_fb
put_lo:
  %ln1 = add i32 %ln, 1
  store i32 %ln1, ptr @g_gpu_enum_lo_next, align 4
  %ln64 = sext i32 %ln to i64
  br label %put
add_fb:
  %fits = icmp slt i32 %ne, 64
  br i1 %fits, label %put_fb, label %fail
put_fb:
  br label %put
put:
  %id64 = phi i64 [ %hn64, %put_hi ], [ %ln64, %put_lo ], [ %ne64, %put_fb ]
  %id32 = trunc i64 %id64 to i32
  %sp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 37, i64 %id64
  store i32 %sym, ptr %sp2, align 4
  %id1 = add i32 %id32, 1
  %gt_ne = icmp sgt i32 %id1, %ne
  %ne1 = select i1 %gt_ne, i32 %id1, i32 %ne
  store i32 %ne1, ptr %p_ne, align 4
  ret i64 %id64
fail:
  ret i64 -1
}

define internal i64 @gm_concat_enum_str(ptr %ctx, i64 %lhs_eid, i32 %rhs_sym) {
entry:
  %p_ne = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 36
  %ne = load i32, ptr %p_ne, align 4
  %ne64 = sext i32 %ne to i64
  %ok1 = icmp sge i64 %lhs_eid, 0
  %ok2 = icmp slt i64 %lhs_eid, %ne64
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %do_cat, label %fail
do_cat:
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 37, i64 %lhs_eid
  %lsym = load i32, ptr %sp, align 4
  %ll_p = alloca i64, align 8
  %rl_p = alloca i64, align 8
  %lptr = call ptr @intern_get_str(i32 %lsym, ptr %ll_p)
  %rptr = call ptr @intern_get_str(i32 %rhs_sym, ptr %rl_p)
  %ll = load i64, ptr %ll_p, align 8
  %rl = load i64, ptr %rl_p, align 8
  %tot = add i64 %ll, %rl
  %fits = icmp sle i64 %tot, 32
  br i1 %fits, label %copy, label %fail
copy:
  %buf = alloca [32 x i8], align 1
  call ptr @rt_memcpy(ptr %buf, ptr %lptr, i64 %ll)
  %dst2 = getelementptr inbounds i8, ptr %buf, i64 %ll
  call ptr @rt_memcpy(ptr %dst2, ptr %rptr, i64 %rl)
  %nsym = call i32 @intern_str(ptr %buf, i64 %tot)
  %neid = call i64 @gm_intern_enum(ptr %ctx, i32 %nsym)
  ret i64 %neid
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

; Register a canonical record key and its (field_sym, val) pairs in the global record table
define internal void @gm_rec_tbl_add(i64 %key, i32 %nf, ptr %fsyms, ptr %vals) {
entry:
  %ok1 = icmp sgt i32 %nf, 0
  %ok2 = icmp sle i32 %nf, 4
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %chk, label %done
chk:
  %cnt32 = load i32, ptr @g_gpu_rec_tbl_cnt, align 4
  %cnt = sext i32 %cnt32 to i64
  br label %dl
dl:
  %i = phi i64 [ 0, %chk ], [ %ni, %dn ]
  %dd = icmp sge i64 %i, %cnt
  br i1 %dd, label %ins, label %ds
ds:
  %kp = getelementptr inbounds [256 x i64], ptr @g_gpu_rec_tbl_key, i64 0, i64 %i
  %kv = load i64, ptr %kp, align 8
  %eq = icmp eq i64 %kv, %key
  br i1 %eq, label %done, label %dn
dn:
  %ni = add i64 %i, 1
  br label %dl
ins:
  %fit = icmp slt i64 %cnt, 256
  br i1 %fit, label %ins2, label %done
ins2:
  %nkp = getelementptr inbounds [256 x i64], ptr @g_gpu_rec_tbl_key, i64 0, i64 %cnt
  store i64 %key, ptr %nkp, align 8
  %nfp = getelementptr inbounds [256 x i32], ptr @g_gpu_rec_tbl_nf, i64 0, i64 %cnt
  store i32 %nf, ptr %nfp, align 4
  %base = shl i64 %cnt, 2
  %nf64 = sext i32 %nf to i64
  br label %fl
fl:
  %fi = phi i64 [ 0, %ins2 ], [ %nfi, %fs ]
  %fd = icmp sge i64 %fi, %nf64
  br i1 %fd, label %fin, label %fs
fs:
  %fsp = getelementptr inbounds i32, ptr %fsyms, i64 %fi
  %fsv = load i32, ptr %fsp, align 4
  %fvp = getelementptr inbounds i64, ptr %vals, i64 %fi
  %fvv = load i64, ptr %fvp, align 8
  %tidx = add i64 %base, %fi
  %tfp = getelementptr inbounds [1024 x i32], ptr @g_gpu_rec_tbl_fsym, i64 0, i64 %tidx
  %tvp = getelementptr inbounds [1024 x i64], ptr @g_gpu_rec_tbl_vals, i64 0, i64 %tidx
  store i32 %fsv, ptr %tfp, align 4
  store i64 %fvv, ptr %tvp, align 8
  %nfi = add i64 %fi, 1
  br label %fl
fin:
  %ncnt = add i32 %cnt32, 1
  store i32 %ncnt, ptr @g_gpu_rec_tbl_cnt, align 4
  br label %done
done:
  ret void
}

; Fold an element of a finite set: int, bool (0/1), string (enum), or model-value ident (enum)
define internal i32 @gm_fold_elem(ptr %ctx, ptr %node, ptr %out) {
entry:
  store i32 0, ptr @g_gpu_last_fold_is_enum, align 4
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
  store i32 1, ptr @g_gpu_last_fold_is_enum, align 4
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
  br i1 %is_idmv, label %k_mval, label %try_set_rec
try_set_rec:
  ; Constant finite set literal {e1, ...} -> canonical bitmask key (0x40000000 | mask)
  %is_se = icmp eq i32 %k, 23
  br i1 %is_se, label %k_set_lit, label %try_rec_lit
k_set_lit:
  %p_sit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %sit = load ptr, ptr %p_sit, align 8
  %p_scn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %scn = load i64, ptr %p_scn, align 8
  %sv_p = alloca i64, align 8
  br label %sl_l
sl_l:
  %si = phi i64 [ 0, %k_set_lit ], [ %nsi, %sl_ok ]
  %sm = phi i64 [ 0, %k_set_lit ], [ %nsm, %sl_ok ]
  %sd = icmp sge i64 %si, %scn
  br i1 %sd, label %sl_done, label %sl_s
sl_s:
  %sep = getelementptr inbounds ptr, ptr %sit, i64 %si
  %sen = load ptr, ptr %sep, align 8
  %srok = call i32 @gm_fold_elem(ptr %ctx, ptr %sen, ptr %sv_p)
  %srb = icmp ne i32 %srok, 0
  br i1 %srb, label %sl_s2, label %fail
sl_s2:
  %sv = load i64, ptr %sv_p, align 8
  %sv_ge0 = icmp sge i64 %sv, 0
  %sv_lt30 = icmp slt i64 %sv, 30
  %sv_ok = and i1 %sv_ge0, %sv_lt30
  br i1 %sv_ok, label %sl_ok, label %fail
sl_ok:
  %sbit = shl i64 1, %sv
  %nsm = or i64 %sm, %sbit
  %nsi = add i64 %si, 1
  br label %sl_l
sl_done:
  %skey = or i64 %sm, 1073741824
  store i64 %skey, ptr %out, align 8
  ret i32 1
try_rec_lit:
  ; Constant record literal [a |-> e1, ...] -> order-independent canonical key (0x20000000 | hash)
  %is_rl = icmp eq i32 %k, 30
  br i1 %is_rl, label %k_rec_lit, label %try_choose
try_choose:
  ; Constant CHOOSE x \in D : TRUE -> first element of domain D
  %is_ch = icmp eq i32 %k, 21
  br i1 %is_ch, label %k_ch_fold, label %fail
k_ch_fold:
  %p_chb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %chb = load ptr, ptr %p_chb, align 8
  %p_chp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %chp = load ptr, ptr %p_chp, align 8
  %ch_nn1 = icmp ne ptr %chb, null
  %ch_nn2 = icmp ne ptr %chp, null
  %ch_nn = and i1 %ch_nn1, %ch_nn2
  br i1 %ch_nn, label %k_ch_f2, label %fail
k_ch_f2:
  %chpk = load i32, ptr %chp, align 4
  %chp_isb = icmp eq i32 %chpk, 2
  br i1 %chp_isb, label %k_ch_f3, label %fail
k_ch_f3:
  %p_chpv = getelementptr inbounds %AstNode, ptr %chp, i32 0, i32 4
  %chpv = load i64, ptr %p_chpv, align 8
  %chp_t = icmp ne i64 %chpv, 0
  br i1 %chp_t, label %k_ch_f4, label %fail
k_ch_f4:
  %p_chd = getelementptr inbounds %AstNode, ptr %chb, i32 0, i32 5
  %chd = load ptr, ptr %p_chd, align 8
  %ch_lo = alloca i64, align 8
  %ch_hi = alloca i64, align 8
  %ch_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %chd, ptr %ch_lo, ptr %ch_hi, i32 0)
  %ch_db = icmp ne i32 %ch_dok, 0
  br i1 %ch_db, label %k_ch_f5, label %fail
k_ch_f5:
  %ch_v = load i64, ptr %ch_lo, align 8
  store i64 %ch_v, ptr %out, align 8
  ret i32 1
k_rec_lit:
  %p_rit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %rit = load ptr, ptr %p_rit, align 8
  %p_rcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rcn = load i64, ptr %p_rcn, align 8
  %rv_p = alloca i64, align 8
  br label %rl_l
rl_l:
  %ri = phi i64 [ 0, %k_rec_lit ], [ %nri, %rl_ok ]
  %rh = phi i64 [ 0, %k_rec_lit ], [ %nrh, %rl_ok ]
  %rd = icmp sge i64 %ri, %rcn
  br i1 %rd, label %rl_done, label %rl_s
rl_s:
  %rep = getelementptr inbounds ptr, ptr %rit, i64 %ri
  %ren = load ptr, ptr %rep, align 8
  %rfs_p = getelementptr inbounds %AstNode, ptr %ren, i32 0, i32 1
  %rfs32 = load i32, ptr %rfs_p, align 4
  %rfs = zext i32 %rfs32 to i64
  %rfv_p = getelementptr inbounds %AstNode, ptr %ren, i32 0, i32 5
  %rfv = load ptr, ptr %rfv_p, align 8
  %rrok = call i32 @gm_fold_elem(ptr %ctx, ptr %rfv, ptr %rv_p)
  %rrb = icmp ne i32 %rrok, 0
  br i1 %rrb, label %rl_ok, label %fail
rl_ok:
  %rv = load i64, ptr %rv_p, align 8
  %rh1 = mul i64 %rfs, 2654435761
  %rh2 = mul i64 %rv, 40503
  %rh3 = xor i64 %rh1, %rh2
  %nrh = add i64 %rh, %rh3
  %nri = add i64 %ri, 1
  br label %rl_l
rl_done:
  %rhm = and i64 %rh, 536870911
  %rkey = or i64 %rhm, 536870912
  store i64 %rkey, ptr %out, align 8
  ret i32 1
k_mval:
  %p_ms = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ms = load i32, ptr %p_ms, align 4
  br i1 %is_id, label %k_mval_chk_op, label %k_mval_intern
k_mval_chk_op:
  %fe_loc = call i64 @gm_find_local(ptr %ctx, i32 %ms)
  %fe_isloc = icmp sge i64 %fe_loc, 0
  br i1 %fe_isloc, label %fail, label %k_mval_chk_var
k_mval_chk_var:
  %fe_sl = call i32 @gm_find_slot(ptr %ctx, i32 %ms, i32 0)
  %fe_isvar = icmp sge i32 %fe_sl, 0
  br i1 %fe_isvar, label %fail, label %k_mval_chk_op2
k_mval_chk_op2:
  %p_fe_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %fe_mod = load ptr, ptr %p_fe_mod, align 8
  %fe_op = call ptr @module_find_op(ptr %fe_mod, i32 %ms)
  %fe_hop = icmp ne ptr %fe_op, null
  br i1 %fe_hop, label %k_mval_op2, label %k_mval_intern
k_mval_op2:
  %p_fe_np = getelementptr inbounds %AstNode, ptr %fe_op, i32 0, i32 9
  %fe_np = load i64, ptr %p_fe_np, align 8
  %fe_is0 = icmp eq i64 %fe_np, 0
  br i1 %fe_is0, label %k_mval_op3, label %k_mval_intern
k_mval_op3:
  %p_fe_bd = getelementptr inbounds %AstNode, ptr %fe_op, i32 0, i32 5
  %fe_bd = load ptr, ptr %p_fe_bd, align 8
  %fe_rec = call i32 @gm_fold_elem(ptr %ctx, ptr %fe_bd, ptr %out)
  ret i32 %fe_rec
k_mval_intern:
  %mid = call i64 @gm_intern_enum(ptr %ctx, i32 %ms)
  %mid_ok = icmp sge i64 %mid, 0
  br i1 %mid_ok, label %mark_mod_en, label %mark_mod_done
mark_mod_en:
  %mep = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %mid
  store i32 1, ptr %mep, align 4
  br label %mark_mod_done
mark_mod_done:
  %ok_m = icmp sge i64 %mid, 0
  br i1 %ok_m, label %ret_m, label %fail
ret_m:
  store i32 1, ptr @g_gpu_last_fold_is_enum, align 4
  store i64 %mid, ptr %out, align 8
  ret i32 1
ret_ok:
  ret i32 1
fail:
  ret i32 0
}

; Resolve a .cfg constant or 0-arg operator to an AST_SET_ENUM of AST_SET_ENUMs (e.g. Offers = {{"a","b"}, ...})
define internal ptr @gm_resolve_const_sos(ptr %ctx, ptr %node) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %ret0, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_se = icmp eq i32 %k, 23
  br i1 %is_se, label %chk_se, label %chk_id
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %ret0
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %p_cfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %cfg = load ptr, ptr %p_cfg, align 8
  %p_ca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_nc = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 9
  %nc = load i64, ptr %p_nc, align 8
  br label %cfgl
cfgl:
  %ci = phi i64 [ 0, %do_id ], [ %nci, %cfgn ]
  %cd = icmp sge i64 %ci, %nc
  br i1 %cd, label %try_op, label %cfgs
cfgs:
  %csl = getelementptr inbounds ptr, ptr %ca, i64 %ci
  %cp = load ptr, ptr %csl, align 8
  %lhsp = getelementptr inbounds %AstNode, ptr %cp, i32 0, i32 1
  %lhs = load i32, ptr %lhsp, align 4
  %cm = icmp eq i32 %lhs, %s
  br i1 %cm, label %cfgh, label %cfgn
cfgh:
  %rp = getelementptr inbounds %AstNode, ptr %cp, i32 0, i32 5
  %rn = load ptr, ptr %rp, align 8
  %rnn = icmp ne ptr %rn, null
  br i1 %rnn, label %deref_id, label %ret0
cfgn:
  %nci = add i64 %ci, 1
  br label %cfgl
try_op:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %op2, label %ret0
op2:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %obnn = icmp ne ptr %ob, null
  br i1 %obnn, label %deref_id, label %ret0
deref_id:
  %cand0 = phi ptr [ %rn, %cfgh ], [ %ob, %op2 ]
  %ck0 = load i32, ptr %cand0, align 4
  %cis_id = icmp eq i32 %ck0, 4
  br i1 %cis_id, label %deref2, label %chk_se_c
deref2:
  %p_ds = getelementptr inbounds %AstNode, ptr %cand0, i32 0, i32 1
  %ds = load i32, ptr %p_ds, align 4
  %p_dm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %dm = load ptr, ptr %p_dm, align 8
  %dop = call ptr @module_find_op(ptr %dm, i32 %ds)
  %hdop = icmp ne ptr %dop, null
  br i1 %hdop, label %deref3, label %ret0
deref3:
  %p_db = getelementptr inbounds %AstNode, ptr %dop, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %dbnn = icmp ne ptr %db, null
  br i1 %dbnn, label %chk_se_c, label %ret0
chk_se_c:
  %cand = phi ptr [ %cand0, %deref_id ], [ %db, %deref3 ]
  %ck = load i32, ptr %cand, align 4
  %c_se = icmp eq i32 %ck, 23
  br i1 %c_se, label %chk_se, label %ret0
chk_se:
  %se = phi ptr [ %node, %chk ], [ %cand, %chk_se_c ]
  %p_sc = getelementptr inbounds %AstNode, ptr %se, i32 0, i32 9
  %sc = load i64, ptr %p_sc, align 8
  %sc_gt0 = icmp sgt i64 %sc, 0
  br i1 %sc_gt0, label %chk_e0, label %ret0
chk_e0:
  %p_si = getelementptr inbounds %AstNode, ptr %se, i32 0, i32 8
  %si = load ptr, ptr %p_si, align 8
  %e0 = load ptr, ptr %si, align 8
  %e0k = load i32, ptr %e0, align 4
  %e0_se = icmp eq i32 %e0k, 23
  br i1 %e0_se, label %ret_se, label %ret0
ret_se:
  ret ptr %se
ret0:
  ret ptr null
}

; Resolve a .cfg constant or 0-arg operator to an AST_SET_MAP whose element expr is a set (e.g. { S \ {i} : i \in S })
define internal ptr @gm_resolve_set_map_sos(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 6
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret0, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_sm = icmp eq i32 %k, 25
  br i1 %is_sm, label %chk_sm, label %chk_id
chk_sm:
  %p_ec = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ec = load ptr, ptr %p_ec, align 8
  %ec_se = call i1 @gm_is_set_expr(ptr %ctx, ptr %ec, i32 0)
  br i1 %ec_se, label %ret_nd, label %ret0
ret_nd:
  ret ptr %node
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %ret0
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %p_cfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %cfg = load ptr, ptr %p_cfg, align 8
  %p_ca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_nc = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 9
  %nc = load i64, ptr %p_nc, align 8
  br label %cfgl
cfgl:
  %ci = phi i64 [ 0, %do_id ], [ %nci, %cfgn ]
  %cd = icmp sge i64 %ci, %nc
  br i1 %cd, label %try_op, label %cfgs
cfgs:
  %csl = getelementptr inbounds ptr, ptr %ca, i64 %ci
  %cp = load ptr, ptr %csl, align 8
  %lhsp = getelementptr inbounds %AstNode, ptr %cp, i32 0, i32 1
  %lhs = load i32, ptr %lhsp, align 4
  %cm = icmp eq i32 %lhs, %s
  br i1 %cm, label %cfgh, label %cfgn
cfgh:
  %rp = getelementptr inbounds %AstNode, ptr %cp, i32 0, i32 5
  %rn = load ptr, ptr %rp, align 8
  %nd1 = add i32 %depth, 1
  %rr1 = call ptr @gm_resolve_set_map_sos(ptr %ctx, ptr %rn, i32 %nd1)
  ret ptr %rr1
cfgn:
  %nci = add i64 %ci, 1
  br label %cfgl
try_op:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %op2, label %ret0
op2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %op3, label %ret0
op3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd2 = add i32 %depth, 1
  %rr2 = call ptr @gm_resolve_set_map_sos(ptr %ctx, ptr %ob, i32 %nd2)
  ret ptr %rr2
ret0:
  ret ptr null
}

; Resolve .cfg constant or 0-arg op to an AST_SET_ENUM whose elements are fixed-length AST_TUPLEs (e.g. MCInitMemInt == {<<p, NoVal>>})
define internal ptr @gm_resolve_tup_set(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 6
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret0, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_se = icmp eq i32 %k, 23
  br i1 %is_se, label %chk_se, label %chk_id
chk_se:
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %c_ok = icmp sge i64 %cnt, 1
  br i1 %c_ok, label %chk_se2, label %ret0
chk_se2:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %e0 = load ptr, ptr %it, align 8
  %e0_nn = icmp ne ptr %e0, null
  br i1 %e0_nn, label %chk_se3, label %ret0
chk_se3:
  %e0k = load i32, ptr %e0, align 4
  %is_t = icmp eq i32 %e0k, 26
  br i1 %is_t, label %chk_se4, label %ret0
chk_se4:
  %p_tc = getelementptr inbounds %AstNode, ptr %e0, i32 0, i32 9
  %tc = load i64, ptr %p_tc, align 8
  %tc1 = icmp sge i64 %tc, 1
  %tc2 = icmp sle i64 %tc, 16
  %tcok = and i1 %tc1, %tc2
  br i1 %tcok, label %ret_nd, label %ret0
ret_nd:
  ret ptr %node
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %ret0
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %p_cfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %cfg = load ptr, ptr %p_cfg, align 8
  %p_ca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_nc = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 9
  %nc = load i64, ptr %p_nc, align 8
  br label %cfgl
cfgl:
  %ci = phi i64 [ 0, %do_id ], [ %nci, %cfgn ]
  %cd = icmp sge i64 %ci, %nc
  br i1 %cd, label %try_op, label %cfgs
cfgs:
  %csl = getelementptr inbounds ptr, ptr %ca, i64 %ci
  %cp = load ptr, ptr %csl, align 8
  %lhsp = getelementptr inbounds %AstNode, ptr %cp, i32 0, i32 1
  %lhs = load i32, ptr %lhsp, align 4
  %cm = icmp eq i32 %lhs, %s
  br i1 %cm, label %cfgh, label %cfgn
cfgh:
  %rp = getelementptr inbounds %AstNode, ptr %cp, i32 0, i32 5
  %rn = load ptr, ptr %rp, align 8
  %nd1 = add i32 %depth, 1
  %rr1 = call ptr @gm_resolve_tup_set(ptr %ctx, ptr %rn, i32 %nd1)
  ret ptr %rr1
cfgn:
  %nci = add i64 %ci, 1
  br label %cfgl
try_op:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %op2, label %ret0
op2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %op3, label %ret0
op3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd2 = add i32 %depth, 1
  %rr2 = call ptr @gm_resolve_tup_set(ptr %ctx, ptr %ob, i32 %nd2)
  ret ptr %rr2
ret0:
  ret ptr null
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
  %csep = getelementptr inbounds [16 x i32], ptr @g_gpu_cset_is_enum, i64 0, i64 %i
  %csev = load i32, ptr %csep, align 4
  store i32 %csev, ptr @g_gpu_last_dom_is_enum, align 4
  ret i32 1
next:
  %ni = add i64 %i, 1
  br label %loop
miss:
  ret i32 0
}

; Helper: resolve DOMAIN f for a fixed-domain state function f (or f') -> [dlo, dlo + cnt - 1]
define internal i32 @gm_find_func_dom_bounds(ptr %ctx, ptr %node, ptr %out_lo, ptr %out_hi) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %fail, label %unw
unw:
  %k = load i32, ptr %node, align 4
  %is_pr = icmp eq i32 %k, 5
  br i1 %is_pr, label %unw_p, label %chk_id
unw_p:
  %pc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c = load ptr, ptr %pc, align 8
  br label %chk_id
chk_id:
  %base = phi ptr [ %node, %unw ], [ %c, %unw_p ]
  %bn = icmp ne ptr %base, null
  br i1 %bn, label %chk_id2, label %fail
chk_id2:
  %bk = load i32, ptr %base, align 4
  %is_id = icmp eq i32 %bk, 4
  br i1 %is_id, label %scan, label %fail
scan:
  %ps = getelementptr inbounds %AstNode, ptr %base, i32 0, i32 1
  %s0 = load i32, ptr %ps, align 4
  %dum = alloca i32, align 4
  store i32 0, ptr %dum, align 4
  %s = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %s0, ptr %dum)
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %lp
lp:
  %i = phi i64 [ 0, %scan ], [ %ni, %next ]
  %cnt = phi i64 [ 0, %scan ], [ %ncnt, %next ]
  %dlo = phi i64 [ 0, %scan ], [ %ndlo, %next ]
  %d = icmp sge i64 %i, %nv64
  br i1 %d, label %done, label %step
step:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %s
  %m2a = icmp slt i32 %fs, 0
  %m2b = icmp sgt i32 %fs, -100
  %m2 = and i1 %m2a, %m2b
  %m = and i1 %m1, %m2
  br i1 %m, label %hit, label %next
hit:
  %dlp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %i
  %dlv = load i64, ptr %dlp, align 8
  %cnt1 = add i64 %cnt, 1
  br label %next
next:
  %ncnt = phi i64 [ %cnt, %step ], [ %cnt1, %hit ]
  %ndlo = phi i64 [ %dlo, %step ], [ %dlv, %hit ]
  %ni = add i64 %i, 1
  br label %lp
done:
  %ok = icmp sgt i64 %cnt, 0
  br i1 %ok, label %ret_ok, label %fail
ret_ok:
  %hi0 = add i64 %dlo, %cnt
  %hi = sub i64 %hi0, 1
  store i64 %dlo, ptr %out_lo, align 8
  store i64 %hi, ptr %out_hi, align 8
  ret i32 1
fail:
  ret i32 0
}

; Resolve a finite contiguous domain (lo..hi, BOOLEAN, cset ident, 0-arg op, DOMAIN f, or AST_SET_ENUM)
define internal i32 @gm_resolve_dom(ptr %ctx, ptr %node, ptr %out_lo, ptr %out_hi, i32 %depth) {
entry:
  store i32 0, ptr @g_gpu_last_dom_is_enum, align 4
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 8
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %chk_dd, label %chk_un_dom
chk_un_dom:
  %is_un = icmp eq i32 %k, 10
  br i1 %is_un, label %do_un_dom, label %chk_id
do_un_dom:
  %puo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uo = load i32, ptr %puo, align 4
  %is_dom = icmp eq i32 %uo, 5
  br i1 %is_dom, label %do_un_dom2, label %fail
do_un_dom2:
  %pdc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %dc0 = load ptr, ptr %pdc0, align 8
  %dr = call i32 @gm_find_func_dom_bounds(ptr %ctx, ptr %dc0, ptr %out_lo, ptr %out_hi)
  ret i32 %dr
chk_dd:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %is_dd = icmp eq i32 %bo, 17
  br i1 %is_dd, label %do_dd, label %chk_cup
chk_cup:
  %is_cup = icmp eq i32 %bo, 21
  br i1 %is_cup, label %do_cup, label %chk_diff
chk_diff:
  ; Support A \ {b} when b is an endpoint of A's contiguous range (e.g. Prisoner \ {Counter})
  %is_diff = icmp eq i32 %bo, 23
  br i1 %is_diff, label %do_diff, label %fail
do_diff:
  %p_dl_d = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %dl_d = load ptr, ptr %p_dl_d, align 8
  %p_dr_d = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %dr_d = load ptr, ptr %p_dr_d, align 8
  %nd_d = add i32 %depth, 1
  %dd_lo_p = alloca i64, align 8
  %dd_hi_p = alloca i64, align 8
  %dd_ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %dl_d, ptr %dd_lo_p, ptr %dd_hi_p, i32 %nd_d)
  %dd_b = icmp ne i32 %dd_ok, 0
  br i1 %dd_b, label %do_diff2, label %fail
do_diff2:
  %dr_d_nn = icmp ne ptr %dr_d, null
  br i1 %dr_d_nn, label %do_diff3, label %fail
do_diff3:
  %dr_dk = load i32, ptr %dr_d, align 4
  %dr_se = icmp eq i32 %dr_dk, 23
  br i1 %dr_se, label %do_diff4, label %fail
do_diff4:
  %p_drc = getelementptr inbounds %AstNode, ptr %dr_d, i32 0, i32 9
  %drc = load i64, ptr %p_drc, align 8
  %dr_c1 = icmp eq i64 %drc, 1
  br i1 %dr_c1, label %do_diff5, label %fail
do_diff5:
  %p_dri = getelementptr inbounds %AstNode, ptr %dr_d, i32 0, i32 8
  %dri = load ptr, ptr %p_dri, align 8
  %dre0 = load ptr, ptr %dri, align 8
  %drv_p = alloca i64, align 8
  %dr_fok = call i32 @gm_fold_elem(ptr %ctx, ptr %dre0, ptr %drv_p)
  %dr_fb = icmp ne i32 %dr_fok, 0
  br i1 %dr_fb, label %do_diff6, label %fail
do_diff6:
  %dd_lo = load i64, ptr %dd_lo_p, align 8
  %dd_hi = load i64, ptr %dd_hi_p, align 8
  %drv = load i64, ptr %drv_p, align 8
  %dd_eq_lo = icmp eq i64 %drv, %dd_lo
  br i1 %dd_eq_lo, label %do_diff_lo, label %do_diff_chk_hi
do_diff_lo:
  %dd_lo1 = add i64 %dd_lo, 1
  %dd_ok_lo = icmp sle i64 %dd_lo1, %dd_hi
  br i1 %dd_ok_lo, label %do_diff_ret_lo, label %fail
do_diff_ret_lo:
  store i64 %dd_lo1, ptr %out_lo, align 8
  store i64 %dd_hi, ptr %out_hi, align 8
  ret i32 1
do_diff_chk_hi:
  %dd_eq_hi = icmp eq i64 %drv, %dd_hi
  br i1 %dd_eq_hi, label %do_diff_hi, label %fail
do_diff_hi:
  %dd_hi1 = sub i64 %dd_hi, 1
  %dd_ok_hi = icmp sle i64 %dd_lo, %dd_hi1
  br i1 %dd_ok_hi, label %do_diff_ret_hi, label %fail
do_diff_ret_hi:
  store i64 %dd_lo, ptr %out_lo, align 8
  store i64 %dd_hi1, ptr %out_hi, align 8
  ret i32 1
do_cup:
  %p_cl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %cl = load ptr, ptr %p_cl, align 8
  %p_cr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %cr = load ptr, ptr %p_cr, align 8
  %lo1_p = alloca i64, align 8
  %hi1_p = alloca i64, align 8
  %lo2_p = alloca i64, align 8
  %hi2_p = alloca i64, align 8
  %ndc = add i32 %depth, 1
  %okc1 = call i32 @gm_resolve_dom(ptr %ctx, ptr %cl, ptr %lo1_p, ptr %hi1_p, i32 %ndc)
  %de_c1 = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %cb1 = icmp ne i32 %okc1, 0
  br i1 %cb1, label %do_cup_r, label %fail
do_cup_r:
  %okc2 = call i32 @gm_resolve_dom(ptr %ctx, ptr %cr, ptr %lo2_p, ptr %hi2_p, i32 %ndc)
  %de_c2 = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %de_cup = or i32 %de_c1, %de_c2
  store i32 %de_cup, ptr @g_gpu_last_dom_is_enum, align 4
  %cb2 = icmp ne i32 %okc2, 0
  br i1 %cb2, label %do_cup2, label %fail
do_cup2:
  %l1 = load i64, ptr %lo1_p, align 8
  %h1 = load i64, ptr %hi1_p, align 8
  %l2 = load i64, ptr %lo2_p, align 8
  %h2 = load i64, ptr %hi2_p, align 8
  %gt_l = icmp sgt i64 %l1, %l2
  %lt_h = icmp slt i64 %h1, %h2
  %max_lo = select i1 %gt_l, i64 %l1, i64 %l2
  %min_hi = select i1 %lt_h, i64 %h1, i64 %h2
  %min_hi1 = add i64 %min_hi, 1
  %cup_contig = icmp sle i64 %max_lo, %min_hi1
  br i1 %cup_contig, label %do_cup_ok, label %fail
do_cup_ok:
  %min_lo = select i1 %gt_l, i64 %l2, i64 %l1
  %max_hi = select i1 %lt_h, i64 %h2, i64 %h1
  store i64 %min_lo, ptr %out_lo, align 8
  store i64 %max_hi, ptr %out_hi, align 8
  ret i32 1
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
  %rd_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %sym)
  %rd_hli = icmp sge i32 %rd_li, 0
  br i1 %rd_hli, label %try_loc_op, label %try_cs2
try_loc_op:
  %rd_li64 = sext i32 %rd_li to i64
  %rd_opp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %rd_li64
  %rd_opn = load ptr, ptr %rd_opp, align 8
  %rd_onn = icmp ne ptr %rd_opn, null
  br i1 %rd_onn, label %try_loc_op2, label %try_cs2
try_loc_op2:
  %rd_nd = add i32 %depth, 1
  %rd_lr = call i32 @gm_resolve_dom(ptr %ctx, ptr %rd_opn, ptr %out_lo, ptr %out_hi, i32 %rd_nd)
  ret i32 %rd_lr
try_cs2:
  %fcs = call i32 @gm_find_cset(ptr %ctx, i32 %sym, ptr %out_lo, ptr %out_hi)
  %fcs_b = icmp ne i32 %fcs, 0
  br i1 %fcs_b, label %ret_ok, label %try_op
try_op:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op0 = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop0 = icmp ne ptr %op0, null
  br i1 %hop0, label %try_op2, label %try_root_op
try_root_op:
  %rmod_rd = load ptr, ptr @g_gpu_root_mod, align 8
  %op1 = call ptr @module_find_op(ptr %rmod_rd, i32 %sym)
  %hop1 = icmp ne ptr %op1, null
  br i1 %hop1, label %try_op2, label %fail
try_op2:
  %op = phi ptr [ %op0, %try_op ], [ %op1, %try_root_op ]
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
  %sen_acc = phi i32 [ 0, %do_se ], [ %nsen_acc, %se_next ]
  %sdone = icmp sge i64 %si, %cnt
  br i1 %sdone, label %se_check, label %se_step
se_step:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %si
  %en = load ptr, ptr %sp, align 8
  ; Never intern a state variable or quantifier/LET bound variable as a model value!
  %enk = load i32, ptr %en, align 4
  %en_is_id = icmp eq i32 %enk, 4
  br i1 %en_is_id, label %se_chk_id, label %se_do_fold
se_chk_id:
  %en_ps = getelementptr inbounds %AstNode, ptr %en, i32 0, i32 1
  %en_sym = load i32, ptr %en_ps, align 4
  %en_sl = call i32 @gm_find_slot(ptr %ctx, i32 %en_sym, i32 0)
  %en_is_sv = icmp sge i32 %en_sl, 0
  br i1 %en_is_sv, label %fail, label %se_chk_bnd
se_chk_bnd:
  %se_bc = load i32, ptr @g_gpu_bnd_cnt, align 4
  %se_bi0 = sub i32 %se_bc, 1
  br label %se_bl
se_bl:
  %se_bi = phi i32 [ %se_bi0, %se_chk_bnd ], [ %nse_bi, %se_bn ]
  %se_bd = icmp slt i32 %se_bi, 0
  br i1 %se_bd, label %se_do_fold, label %se_bs
se_bs:
  %se_bi64 = sext i32 %se_bi to i64
  %se_bsp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %se_bi64
  %se_bsv = load i32, ptr %se_bsp, align 4
  %se_bm = icmp eq i32 %se_bsv, %en_sym
  br i1 %se_bm, label %fail, label %se_bn
se_bn:
  %nse_bi = sub i32 %se_bi, 1
  br label %se_bl
se_do_fold:
  %ev_p = alloca i64, align 8
  %eok = call i32 @gm_fold_elem(ptr %ctx, ptr %en, ptr %ev_p)
  %eok_b = icmp ne i32 %eok, 0
  br i1 %eok_b, label %se_next, label %fail
se_next:
  %ev = load i64, ptr %ev_p, align 8
  %ev_fe = load i32, ptr @g_gpu_last_fold_is_enum, align 4
  %nsen_acc = or i32 %sen_acc, %ev_fe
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
  store i32 %sen_acc, ptr @g_gpu_last_dom_is_enum, align 4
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
  br i1 %dc_b, label %ret_fs, label %chk_fs_sub
chk_fs_sub:
  ; Also allow f \in [D -> SUBSET S] (fixed-domain function of sets)
  %dok_b = icmp ne i32 %dok, 0
  br i1 %dok_b, label %chk_fs_sub2, label %miss
chk_fs_sub2:
  %fsck = load i32, ptr %fsc, align 4
  %fsc_un = icmp eq i32 %fsck, 10
  br i1 %fsc_un, label %chk_fs_sub3, label %miss
chk_fs_sub3:
  %p_fsc_uo = getelementptr inbounds %AstNode, ptr %fsc, i32 0, i32 1
  %fsc_uo = load i32, ptr %p_fsc_uo, align 4
  %fsc_is_sub = icmp eq i32 %fsc_uo, 3
  br i1 %fsc_is_sub, label %ret_fd, label %miss
ret_fs:
  store i32 1, ptr %out_has_c, align 4
  ret i32 1
chk_fd:
  ; Case 2: v = [x \in D |-> e] (bo == 5, rk == 34)
  %is_eq = icmp eq i32 %bo, 5
  %is_fd = icmp eq i32 %rk, 34
  %c2 = and i1 %is_eq, %is_fd
  br i1 %c2, label %do_fd, label %chk_tup
chk_tup:
  ; Case 3: v = <<e1, ..., ek>> (bo == 5, rk == 26, 1 <= k <= 16) -> 1-based fixed-domain slots
  %is_tup = icmp eq i32 %rk, 26
  %c3 = and i1 %is_eq, %is_tup
  br i1 %c3, label %do_tup, label %chk_tupset
chk_tupset:
  ; Case 4: v \in {<<e1, ..., ek>>, ...} (bo == 18) -> 1-based fixed-domain slots
  br i1 %is_in, label %chk_tupset2, label %miss
chk_tupset2:
  %ts_n = call ptr @gm_resolve_tup_set(ptr %ctx, ptr %r, i32 0)
  %ts_ok = icmp ne ptr %ts_n, null
  br i1 %ts_ok, label %do_tupset, label %miss
do_tupset:
  %ts_pit = getelementptr inbounds %AstNode, ptr %ts_n, i32 0, i32 8
  %ts_it = load ptr, ptr %ts_pit, align 8
  %ts_e0 = load ptr, ptr %ts_it, align 8
  %ts_pcn = getelementptr inbounds %AstNode, ptr %ts_e0, i32 0, i32 9
  %ts_tcnt = load i64, ptr %ts_pcn, align 8
  store i64 1, ptr %out_dlo, align 8
  store i64 %ts_tcnt, ptr %out_dhi, align 8
  store i32 0, ptr %out_has_c, align 4
  ret i32 1
do_tup:
  %p_tcnt = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %tcnt = load i64, ptr %p_tcnt, align 8
  %t_ok1 = icmp sge i64 %tcnt, 1
  %t_ok2 = icmp sle i64 %tcnt, 16
  %t_ok = and i1 %t_ok1, %t_ok2
  br i1 %t_ok, label %ret_tup, label %miss
ret_tup:
  store i64 1, ptr %out_dlo, align 8
  store i64 %tcnt, ptr %out_dhi, align 8
  store i32 0, ptr %out_has_c, align 4
  ret i32 1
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
    i32 21, label %k_ch_f
    i32 36, label %k_fapp_f
  ]
k_ch_f:
  ; Constant CHOOSE x \in D : P(x) (e.g. StartPos, EndPos, StartBridge, EndBridge)
  %p_chb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %chb = load ptr, ptr %p_chb, align 8
  %p_chp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %chp = load ptr, ptr %p_chp, align 8
  %ch_nn1 = icmp ne ptr %chb, null
  %ch_nn2 = icmp ne ptr %chp, null
  %ch_nn = and i1 %ch_nn1, %ch_nn2
  br i1 %ch_nn, label %k_ch_f2, label %fail
k_ch_f2:
  %p_chd = getelementptr inbounds %AstNode, ptr %chb, i32 0, i32 5
  %chd = load ptr, ptr %p_chd, align 8
  %ch_lo_p = alloca i64, align 8
  %ch_hi_p = alloca i64, align 8
  %ch_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %chd, ptr %ch_lo_p, ptr %ch_hi_p, i32 0)
  %ch_db = icmp ne i32 %ch_dok, 0
  br i1 %ch_db, label %k_ch_f3, label %fail
k_ch_f3:
  %ch_lo = load i64, ptr %ch_lo_p, align 8
  %ch_hi = load i64, ptr %ch_hi_p, align 8
  %ch_sp = sub i64 %ch_hi, %ch_lo
  %ch_spok = icmp sle i64 %ch_sp, 64
  %p_chnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %ch_nl = load i32, ptr %p_chnl, align 4
  %ch_nlok = icmp slt i32 %ch_nl, 32
  %ch_go = and i1 %ch_spok, %ch_nlok
  br i1 %ch_go, label %k_ch_fl0, label %fail
k_ch_fl0:
  %p_chs = getelementptr inbounds %AstNode, ptr %chb, i32 0, i32 1
  %ch_sym = load i32, ptr %p_chs, align 4
  %ch_nl64 = sext i32 %ch_nl to i64
  %ch_nl1 = add i32 %ch_nl, 1
  %ch_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %ch_nl64
  %ch_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %ch_nl64
  %ch_hcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %ch_nl64
  %ch_cvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %ch_nl64
  store i32 %ch_sym, ptr %ch_lsp, align 4
  store i64 0, ptr %ch_lrp, align 8
  store i32 1, ptr %ch_hcp, align 4
  store i32 %ch_nl1, ptr %p_chnl, align 4
  br label %k_ch_fl
k_ch_fl:
  %ch_v = phi i64 [ %ch_lo, %k_ch_fl0 ], [ %nch_v, %k_ch_fn ]
  %ch_d = icmp sgt i64 %ch_v, %ch_hi
  br i1 %ch_d, label %k_ch_ffail, label %k_ch_fs
k_ch_fs:
  store i64 %ch_v, ptr %ch_cvp, align 8
  %ch_pv = call i32 @gm_fold_cond_static(ptr %ctx, ptr %chp)
  %ch_hit = icmp eq i32 %ch_pv, 1
  br i1 %ch_hit, label %k_ch_fhit, label %k_ch_fn
k_ch_fn:
  %nch_v = add i64 %ch_v, 1
  br label %k_ch_fl
k_ch_fhit:
  call void @gm_unbind_locals(ptr %ctx, i32 %ch_nl)
  store i64 %ch_v, ptr %out, align 8
  ret i32 1
k_ch_ffail:
  call void @gm_unbind_locals(ptr %ctx, i32 %ch_nl)
  ret i32 0
k_fapp_f:
  %p_ff0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ff0 = load ptr, ptr %p_ff0, align 8
  %p_ffc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ffc = load i64, ptr %p_ffc, align 8
  %ff_ok1 = icmp ne ptr %ff0, null
  %ff_ok2 = icmp eq i64 %ffc, 1
  %ff_ok = and i1 %ff_ok1, %ff_ok2
  br i1 %ff_ok, label %k_fapp_f2, label %fail
k_fapp_f2:
  %ff0k = load i32, ptr %ff0, align 4
  %ff0_id = icmp eq i32 %ff0k, 4
  br i1 %ff0_id, label %k_fapp_f3, label %fail
k_fapp_f3:
  %p_ffi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ffi = load ptr, ptr %p_ffi, align 8
  %ff_arg = load ptr, ptr %ffi, align 8
  %ff_av_p = alloca i64, align 8
  %ff_aok = call i32 @gm_fold_int(ptr %ctx, ptr %ff_arg, ptr %ff_av_p)
  %ff_ab = icmp ne i32 %ff_aok, 0
  br i1 %ff_ab, label %k_fapp_f4, label %fail
k_fapp_f4:
  %p_ffs = getelementptr inbounds %AstNode, ptr %ff0, i32 0, i32 1
  %ffs = load i32, ptr %p_ffs, align 4
  %p_ffm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %ffm = load ptr, ptr %p_ffm, align 8
  %ffop = call ptr @module_find_op(ptr %ffm, i32 %ffs)
  %hffop = icmp ne ptr %ffop, null
  br i1 %hffop, label %k_fapp_f5, label %k_fapp_feval
k_fapp_f5:
  %p_ffbd = getelementptr inbounds %AstNode, ptr %ffop, i32 0, i32 5
  %ffbd = load ptr, ptr %p_ffbd, align 8
  %ffbd_nn = icmp ne ptr %ffbd, null
  br i1 %ffbd_nn, label %k_fapp_f6, label %k_fapp_feval
k_fapp_f6:
  %ffbdk = load i32, ptr %ffbd, align 4
  %ffbd_fd = icmp eq i32 %ffbdk, 34
  br i1 %ffbd_fd, label %k_fapp_f7, label %k_fapp_feval
k_fapp_feval:
  %ff_av_e = load i64, ptr %ff_av_p, align 8
  %ff_erc = call i32 @gm_fold_const_fn_i64(ptr %ctx, ptr %ff0, i64 %ff_av_e, ptr %out)
  ret i32 %ff_erc
k_fapp_f7:
  %p_ffbi = getelementptr inbounds %AstNode, ptr %ffbd, i32 0, i32 8
  %ffbi = load ptr, ptr %p_ffbi, align 8
  %ffb0 = load ptr, ptr %ffbi, align 8
  %p_ffps = getelementptr inbounds %AstNode, ptr %ffb0, i32 0, i32 1
  %ffps = load i32, ptr %p_ffps, align 4
  %p_ffbody = getelementptr inbounds %AstNode, ptr %ffbd, i32 0, i32 5
  %ffbody = load ptr, ptr %p_ffbody, align 8
  %p_ffnc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %ffnc = load i32, ptr %p_ffnc, align 4
  %ffnc_ok = icmp slt i32 %ffnc, 32
  br i1 %ffnc_ok, label %k_fapp_f8, label %fail
k_fapp_f8:
  %ffnc64 = sext i32 %ffnc to i64
  %ff_csp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %ffnc64
  %ff_cvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %ffnc64
  %ff_av = load i64, ptr %ff_av_p, align 8
  store i32 %ffps, ptr %ff_csp, align 4
  store i64 %ff_av, ptr %ff_cvp, align 8
  %ffnc1 = add i32 %ffnc, 1
  store i32 %ffnc1, ptr %p_ffnc, align 4
  %ff_res = call i32 @gm_fold_int(ptr %ctx, ptr %ffbody, ptr %out)
  store i32 %ffnc, ptr %p_ffnc, align 4
  ret i32 %ff_res
k_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  store i64 %iv, ptr %out, align 8
  ret i32 1
k_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %li_f = call i32 @gm_find_local_idx(ptr %ctx, i32 %s)
  %has_lif = icmp sge i32 %li_f, 0
  br i1 %has_lif, label %k_id_loc, label %k_id_glob
k_id_loc:
  %lif64 = sext i32 %li_f to i64
  %hcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %lif64
  %hcv = load i32, ptr %hcp, align 4
  %is_hc = icmp ne i32 %hcv, 0
  br i1 %is_hc, label %k_id_loc_ok, label %fail
k_id_loc_ok:
  %cvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %lif64
  %cvv = load i64, ptr %cvp, align 8
  store i64 %cvv, ptr %out, align 8
  ret i32 1
k_id_glob:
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
    i32 14, label %fb_div
    i32 15, label %fb_mod
    i32 16, label %fb_exp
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
fb_div:
  %d0 = icmp eq i64 %rv, 0
  br i1 %d0, label %fail, label %fb_div2
fb_div2:
  %sd = sdiv i64 %lv, %rv
  store i64 %sd, ptr %out, align 8
  ret i32 1
fb_mod:
  %m0 = icmp eq i64 %rv, 0
  br i1 %m0, label %fail, label %fb_mod2
fb_mod2:
  %smod = srem i64 %lv, %rv
  store i64 %smod, ptr %out, align 8
  ret i32 1
fb_exp:
  %e_neg = icmp slt i64 %rv, 0
  %e_big = icmp sgt i64 %rv, 31
  %e_bad = or i1 %e_neg, %e_big
  br i1 %e_bad, label %fail, label %fb_exp_l
fb_exp_l:
  %ei = phi i64 [ 0, %fb_exp ], [ %nei, %fb_exp_s ]
  %eacc = phi i64 [ 1, %fb_exp ], [ %neacc, %fb_exp_s ]
  %edone = icmp sge i64 %ei, %rv
  br i1 %edone, label %fb_exp_d, label %fb_exp_s
fb_exp_s:
  %neacc = mul i64 %eacc, %lv
  %nei = add i64 %ei, 1
  br label %fb_exp_l
fb_exp_d:
  store i64 %eacc, ptr %out, align 8
  ret i32 1
fail:
  ret i32 0
}

; Compute a finite integer range [out_lo .. out_hi] for a constant, bounded scalar/field/function-app state expr,
; affine var +/- const, or IF/THEN/ELSE. Returns 1 on success (with span <= 16), 0 otherwise.
define internal i32 @gm_expr_range(ptr %ctx, ptr %node, ptr %out_lo, ptr %out_hi) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %try_fold [
    i32 4,  label %do_id
    i32 5,  label %do_prime
    i32 11, label %do_bin
    i32 14, label %do_if
    i32 32, label %do_field
    i32 36, label %do_fapp
    i32 40, label %do_call
  ]
do_prime:
  %p_pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0 = load ptr, ptr %p_pc0, align 8
  %rp = call i32 @gm_expr_range(ptr %ctx, ptr %pc0, ptr %out_lo, ptr %out_hi)
  ret i32 %rp
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %cv_p = alloca i64, align 8
  %fc = call i32 @gm_find_const(ptr %ctx, i32 %sym, ptr %cv_p)
  %hfc = icmp ne i32 %fc, 0
  br i1 %hfc, label %ret_const, label %id_chk_var
id_chk_var:
  %vidx = call i32 @gm_find_slot(ptr %ctx, i32 %sym, i32 0)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %id_var_rng, label %id_chk_en
id_var_rng:
  %vi64 = sext i32 %vidx to i64
  %isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64
  %isv = load i32, ptr %isp, align 4
  %not_set = icmp eq i32 %isv, 0
  br i1 %not_set, label %id_var_h, label %fail
id_var_h:
  %hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %vi64
  %hv = load i32, ptr %hp, align 4
  %has_r = icmp ne i32 %hv, 0
  br i1 %has_r, label %id_var_sp, label %id_var_def
id_var_def:
  %sp_p2 = load i32, ptr @g_gpu_scan_pass, align 4
  %is_p2 = icmp eq i32 %sp_p2, 2
  br i1 %is_p2, label %ret_def16, label %fail
ret_def16:
  store i64 0, ptr %out_lo, align 8
  store i64 15, ptr %out_hi, align 8
  ret i32 1
id_var_sp:
  %mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %vi64
  %mn = load i64, ptr %mp, align 8
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %vi64
  %sv = load i64, ptr %sp, align 8
  %sp_ok1 = icmp sge i64 %sv, 1
  %sp_ok2 = icmp sle i64 %sv, 16
  %sp_ok = and i1 %sp_ok1, %sp_ok2
  br i1 %sp_ok, label %id_var_ret, label %fail
id_var_ret:
  %mx = add i64 %mn, %sv
  %mx1 = sub i64 %mx, 1
  store i64 %mn, ptr %out_lo, align 8
  store i64 %mx1, ptr %out_hi, align 8
  ret i32 1
id_chk_en:
  ; Check quantifier / LET bound-variable range stack (innermost first)
  %bc_now = load i32, ptr @g_gpu_bnd_cnt, align 4
  %bi0 = sub i32 %bc_now, 1
  br label %id_bnd_l
id_bnd_l:
  %bi = phi i32 [ %bi0, %id_chk_en ], [ %nbi, %id_bnd_n ]
  %bd = icmp slt i32 %bi, 0
  br i1 %bd, label %id_chk_en2, label %id_bnd_s
id_bnd_s:
  %bi64 = sext i32 %bi to i64
  %bsp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %bi64
  %bsv = load i32, ptr %bsp, align 4
  %bm = icmp eq i32 %bsv, %sym
  br i1 %bm, label %id_bnd_hit, label %id_bnd_n
id_bnd_hit:
  %blp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_lo, i64 0, i64 %bi64
  %bhp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_hi, i64 0, i64 %bi64
  %blv = load i64, ptr %blp, align 8
  %bhv = load i64, ptr %bhp, align 8
  %bsp0 = sub i64 %bhv, %blv
  %bsp1 = add i64 %bsp0, 1
  %bok1 = icmp sge i64 %bsp1, 1
  %bok2 = icmp sle i64 %bsp1, 16
  %bok = and i1 %bok1, %bok2
  br i1 %bok, label %id_bnd_ret, label %id_chk_en2
id_bnd_ret:
  store i64 %blv, ptr %out_lo, align 8
  store i64 %bhv, ptr %out_hi, align 8
  ret i32 1
id_bnd_n:
  %nbi = sub i32 %bi, 1
  br label %id_bnd_l
id_chk_en2:
  %fe = call i64 @gm_find_enum(ptr %ctx, i32 %sym)
  %hfe = icmp sge i64 %fe, 0
  br i1 %hfe, label %ret_enum, label %fail
ret_enum:
  store i64 %fe, ptr %out_lo, align 8
  store i64 %fe, ptr %out_hi, align 8
  ret i32 1
do_field:
  %p_fc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fc0 = load ptr, ptr %p_fc0, align 8
  %p_fs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %fs = load i32, ptr %p_fs, align 4
  %fc_nn = icmp ne ptr %fc0, null
  br i1 %fc_nn, label %df_unw, label %fail
df_unw:
  %fck = load i32, ptr %fc0, align 4
  %fc_pr = icmp eq i32 %fck, 5
  br i1 %fc_pr, label %df_pr, label %df_id
df_pr:
  %p_fpc = getelementptr inbounds %AstNode, ptr %fc0, i32 0, i32 5
  %fpc = load ptr, ptr %p_fpc, align 8
  br label %df_id
df_id:
  %fbase = phi ptr [ %fc0, %df_unw ], [ %fpc, %df_pr ]
  %fbk = load i32, ptr %fbase, align 4
  %fb_id = icmp eq i32 %fbk, 4
  br i1 %fb_id, label %df_sl, label %fail
df_sl:
  %p_fbs = getelementptr inbounds %AstNode, ptr %fbase, i32 0, i32 1
  %fbs = load i32, ptr %p_fbs, align 4
  %fslot = call i32 @gm_find_slot(ptr %ctx, i32 %fbs, i32 %fs)
  %fok_s = icmp sge i32 %fslot, 0
  br i1 %fok_s, label %df_rng, label %fail
df_rng:
  %fs64 = sext i32 %fslot to i64
  %fhp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %fs64
  %fhv = load i32, ptr %fhp, align 4
  %fhas = icmp ne i32 %fhv, 0
  br i1 %fhas, label %df_sp, label %id_var_def
df_sp:
  %fmp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %fs64
  %fmn = load i64, ptr %fmp, align 8
  %fsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %fs64
  %fsv = load i64, ptr %fsp, align 8
  %fok1 = icmp sge i64 %fsv, 1
  %fok2 = icmp sle i64 %fsv, 16
  %fok3 = and i1 %fok1, %fok2
  br i1 %fok3, label %df_ret, label %fail
df_ret:
  %fmx = add i64 %fmn, %fsv
  %fmx1 = sub i64 %fmx, 1
  store i64 %fmn, ptr %out_lo, align 8
  store i64 %fmx1, ptr %out_hi, align 8
  ret i32 1
do_fapp:
  ; f[idx] or f'[idx] -> union [min..max] across all slots of f (using 0..15 for defaulted slots on pass 2)
  %p_fa0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fa0 = load ptr, ptr %p_fa0, align 8
  %fa_nn = icmp ne ptr %fa0, null
  br i1 %fa_nn, label %dfa_unw, label %fail
dfa_unw:
  %fak = load i32, ptr %fa0, align 4
  %fa_pr = icmp eq i32 %fak, 5
  br i1 %fa_pr, label %dfa_pr, label %dfa_id
dfa_pr:
  %p_fapc = getelementptr inbounds %AstNode, ptr %fa0, i32 0, i32 5
  %fapc = load ptr, ptr %p_fapc, align 8
  br label %dfa_id
dfa_id:
  %fabase = phi ptr [ %fa0, %dfa_unw ], [ %fapc, %dfa_pr ]
  %fabk = load i32, ptr %fabase, align 4
  %fab_id = icmp eq i32 %fabk, 4
  br i1 %fab_id, label %dfa_scan, label %fail
dfa_scan:
  %p_fas = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 1
  %fas = load i32, ptr %p_fas, align 4
  %p_fanv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv = load i32, ptr %p_fanv, align 4
  %fanv64 = sext i32 %fanv to i64
  %fa_p2 = load i32, ptr @g_gpu_scan_pass, align 4
  %fa_isp2 = icmp eq i32 %fa_p2, 2
  br label %dfa_l
dfa_l:
  %fai = phi i64 [ 0, %dfa_scan ], [ %nfai, %dfa_n ]
  %fa_cnt = phi i32 [ 0, %dfa_scan ], [ %nfa_cnt, %dfa_n ]
  %fa_lo = phi i64 [ 0, %dfa_scan ], [ %nfa_lo, %dfa_n ]
  %fa_hi = phi i64 [ 0, %dfa_scan ], [ %nfa_hi, %dfa_n ]
  %fad = icmp sge i64 %fai, %fanv64
  br i1 %fad, label %dfa_done, label %dfa_s
dfa_s:
  %favp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fai
  %fav = load i32, ptr %favp, align 4
  %fam = icmp eq i32 %fav, %fas
  br i1 %fam, label %dfa_hit, label %dfa_skip
dfa_hit:
  %fahp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %fai
  %fahv = load i32, ptr %fahp, align 4
  %fahas = icmp ne i32 %fahv, 0
  br i1 %fahas, label %dfa_use, label %dfa_def
dfa_def:
  br i1 %fa_isp2, label %dfa_merge_def, label %fail
dfa_merge_def:
  br label %dfa_merge
dfa_use:
  %famp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %fai
  %famn = load i64, ptr %famp, align 8
  %fasp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %fai
  %fasv = load i64, ptr %fasp, align 8
  %famx0 = add i64 %famn, %fasv
  %famx = sub i64 %famx0, 1
  br label %dfa_merge
dfa_merge:
  %slo = phi i64 [ 0, %dfa_merge_def ], [ %famn, %dfa_use ]
  %shi = phi i64 [ 15, %dfa_merge_def ], [ %famx, %dfa_use ]
  %fa_first = icmp eq i32 %fa_cnt, 0
  %fa_lt = icmp slt i64 %slo, %fa_lo
  %fa_gt = icmp sgt i64 %shi, %fa_hi
  %mlo1 = select i1 %fa_lt, i64 %slo, i64 %fa_lo
  %mhi1 = select i1 %fa_gt, i64 %shi, i64 %fa_hi
  %mlo = select i1 %fa_first, i64 %slo, i64 %mlo1
  %mhi = select i1 %fa_first, i64 %shi, i64 %mhi1
  %cnt1 = add i32 %fa_cnt, 1
  br label %dfa_n
dfa_skip:
  br label %dfa_n
dfa_n:
  %nfa_cnt = phi i32 [ %cnt1, %dfa_merge ], [ %fa_cnt, %dfa_skip ]
  %nfa_lo = phi i64 [ %mlo, %dfa_merge ], [ %fa_lo, %dfa_skip ]
  %nfa_hi = phi i64 [ %mhi, %dfa_merge ], [ %fa_hi, %dfa_skip ]
  %nfai = add i64 %fai, 1
  br label %dfa_l
dfa_done:
  %fa_any = icmp sgt i32 %fa_cnt, 0
  br i1 %fa_any, label %dfa_chk_sp, label %dfa_chk_btup
dfa_chk_sp:
  %fa_sp0 = sub i64 %fa_hi, %fa_lo
  %fa_sp = add i64 %fa_sp0, 1
  %fa_ok1 = icmp sge i64 %fa_sp, 1
  %fa_ok2 = icmp sle i64 %fa_sp, 16
  %fa_ok = and i1 %fa_ok1, %fa_ok2
  br i1 %fa_ok, label %dfa_ret, label %fail
dfa_chk_btup:
  ; Check if %fas is a quantifier-bound tuple variable (e.g. \E m \in inflight : ... m[1] ...)
  %bt_bc = load i32, ptr @g_gpu_bnd_cnt, align 4
  %bt_i0 = sub i32 %bt_bc, 1
  br label %bt_l
bt_l:
  %bt_i = phi i32 [ %bt_i0, %dfa_chk_btup ], [ %nbt_i, %bt_n ]
  %bt_d = icmp slt i32 %bt_i, 0
  br i1 %bt_d, label %fail, label %bt_s
bt_s:
  %bt_i64 = sext i32 %bt_i to i64
  %bt_sp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %bt_i64
  %bt_sv = load i32, ptr %bt_sp, align 4
  %bt_m = icmp eq i32 %bt_sv, %fas
  br i1 %bt_m, label %bt_hit, label %bt_n
bt_n:
  %nbt_i = sub i32 %bt_i, 1
  br label %bt_l
bt_hit:
  %bt_tsp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_tup_slot, i64 0, i64 %bt_i64
  %bt_tsl = load i32, ptr %bt_tsp, align 4
  %bt_has_t = icmp sge i32 %bt_tsl, 0
  br i1 %bt_has_t, label %bt_idx, label %fail
bt_idx:
  ; Evaluate 1-based tuple index from child1 or items[0]
  %bt_pc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bt_c1 = load ptr, ptr %bt_pc1, align 8
  %bt_hc1 = icmp ne ptr %bt_c1, null
  br i1 %bt_hc1, label %bt_idx_go, label %bt_idx_it
bt_idx_it:
  %bt_pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %bt_it = load ptr, ptr %bt_pit, align 8
  %bt_pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %bt_cnt = load i64, ptr %bt_pcnt, align 8
  %bt_hit1 = icmp eq i64 %bt_cnt, 1
  br i1 %bt_hit1, label %bt_idx_it2, label %fail
bt_idx_it2:
  %bt_i0p = getelementptr inbounds ptr, ptr %bt_it, i64 0
  %bt_i0n = load ptr, ptr %bt_i0p, align 8
  br label %bt_idx_go
bt_idx_go:
  %bt_idxn = phi ptr [ %bt_c1, %bt_idx ], [ %bt_i0n, %bt_idx_it2 ]
  %bt_ivp = alloca i64, align 8
  %bt_fok = call i32 @gm_fold_elem(ptr %ctx, ptr %bt_idxn, ptr %bt_ivp)
  %bt_fb = icmp ne i32 %bt_fok, 0
  br i1 %bt_fb, label %bt_rng, label %fail
bt_rng:
  %bt_iv = load i64, ptr %bt_ivp, align 8
  %bt_c = sub i64 %bt_iv, 1
  %bt_tsl64 = sext i32 %bt_tsl to i64
  %bt_tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %bt_tsl64
  %bt_tk32 = load i32, ptr %bt_tkp, align 4
  %bt_tk = sext i32 %bt_tk32 to i64
  %bt_cok1 = icmp sge i64 %bt_c, 0
  %bt_cok2 = icmp slt i64 %bt_c, %bt_tk
  %bt_cok = and i1 %bt_cok1, %bt_cok2
  br i1 %bt_cok, label %bt_scan0, label %fail
bt_scan0:
  %bt_scp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %bt_tsl64
  %bt_sc32 = load i32, ptr %bt_scp, align 4
  %bt_sc = sext i32 %bt_sc32 to i64
  %bt_has_e = icmp sgt i64 %bt_sc, 0
  br i1 %bt_has_e, label %bt_scan1, label %fail
bt_scan1:
  %bt_tbase = shl i64 %bt_tsl64, 6
  %bt_off0 = add i64 %bt_tbase, %bt_c
  %bt_p0 = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %bt_off0
  %bt_v0 = load i64, ptr %bt_p0, align 8
  br label %bt_scan_l
bt_scan_l:
  %bt_j = phi i64 [ 1, %bt_scan1 ], [ %nbt_j, %bt_scan_s ]
  %bt_lo = phi i64 [ %bt_v0, %bt_scan1 ], [ %nbt_lo, %bt_scan_s ]
  %bt_hi = phi i64 [ %bt_v0, %bt_scan1 ], [ %nbt_hi, %bt_scan_s ]
  %bt_jd = icmp sge i64 %bt_j, %bt_sc
  br i1 %bt_jd, label %bt_scan_done, label %bt_scan_s
bt_scan_s:
  %bt_j4 = shl i64 %bt_j, 2
  %bt_off1 = add i64 %bt_tbase, %bt_j4
  %bt_off = add i64 %bt_off1, %bt_c
  %bt_pj = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %bt_off
  %bt_vj = load i64, ptr %bt_pj, align 8
  %bt_lt = icmp slt i64 %bt_vj, %bt_lo
  %bt_gt = icmp sgt i64 %bt_vj, %bt_hi
  %nbt_lo = select i1 %bt_lt, i64 %bt_vj, i64 %bt_lo
  %nbt_hi = select i1 %bt_gt, i64 %bt_vj, i64 %bt_hi
  %nbt_j = add i64 %bt_j, 1
  br label %bt_scan_l
bt_scan_done:
  %bt_sp0 = sub i64 %bt_hi, %bt_lo
  %bt_sp1 = add i64 %bt_sp0, 1
  %bt_ok1 = icmp sge i64 %bt_sp1, 1
  %bt_ok2 = icmp sle i64 %bt_sp1, 16
  %bt_ok = and i1 %bt_ok1, %bt_ok2
  br i1 %bt_ok, label %bt_ret, label %fail
bt_ret:
  store i64 %bt_lo, ptr %out_lo, align 8
  store i64 %bt_hi, ptr %out_hi, align 8
  ret i32 1
dfa_ret:
  store i64 %fa_lo, ptr %out_lo, align 8
  store i64 %fa_hi, ptr %out_hi, align 8
  ret i32 1
do_if:
  %p_ift = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ift = load ptr, ptr %p_ift, align 8
  %p_ife = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ife = load ptr, ptr %p_ife, align 8
  %ilo1 = alloca i64, align 8
  %ihi1 = alloca i64, align 8
  %ilo2 = alloca i64, align 8
  %ihi2 = alloca i64, align 8
  %ir1 = call i32 @gm_expr_range(ptr %ctx, ptr %ift, ptr %ilo1, ptr %ihi1)
  %ir2 = call i32 @gm_expr_range(ptr %ctx, ptr %ife, ptr %ilo2, ptr %ihi2)
  %ib1 = icmp ne i32 %ir1, 0
  %ib2 = icmp ne i32 %ir2, 0
  %ib = and i1 %ib1, %ib2
  br i1 %ib, label %do_if2, label %fail
do_if2:
  %il1 = load i64, ptr %ilo1, align 8
  %ih1 = load i64, ptr %ihi1, align 8
  %il2 = load i64, ptr %ilo2, align 8
  %ih2 = load i64, ptr %ihi2, align 8
  %ilt = icmp slt i64 %il1, %il2
  %igt = icmp sgt i64 %ih1, %ih2
  %ilo = select i1 %ilt, i64 %il1, i64 %il2
  %ihi = select i1 %igt, i64 %ih1, i64 %ih2
  %isp0 = sub i64 %ihi, %ilo
  %isp_if = add i64 %isp0, 1
  %iok = icmp sle i64 %isp_if, 16
  br i1 %iok, label %do_if_ret, label %fail
do_if_ret:
  store i64 %ilo, ptr %out_lo, align 8
  store i64 %ihi, ptr %out_hi, align 8
  ret i32 1
do_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_add = icmp eq i32 %bo, 11
  %is_sub = icmp eq i32 %bo, 12
  %is_as = or i1 %is_add, %is_sub
  br i1 %is_as, label %do_bin2, label %try_fold
do_bin2:
  %pbl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pbl, align 8
  %pbr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pbr, align 8
  %clo_p = alloca i64, align 8
  %chi_p = alloca i64, align 8
  %rc_p = alloca i64, align 8
  %rl = call i32 @gm_expr_range(ptr %ctx, ptr %bl, ptr %clo_p, ptr %chi_p)
  %rr = call i32 @gm_fold_int(ptr %ctx, ptr %brn, ptr %rc_p)
  %ok_lr1 = icmp ne i32 %rl, 0
  %ok_lr2 = icmp ne i32 %rr, 0
  %ok_lr = and i1 %ok_lr1, %ok_lr2
  br i1 %ok_lr, label %do_bin_apply, label %try_fold
do_bin_apply:
  %l0 = load i64, ptr %clo_p, align 8
  %h0 = load i64, ptr %chi_p, align 8
  %rv = load i64, ptr %rc_p, align 8
  %l_add = add i64 %l0, %rv
  %h_add = add i64 %h0, %rv
  %l_sub = sub i64 %l0, %rv
  %h_sub = sub i64 %h0, %rv
  %nl = select i1 %is_add, i64 %l_add, i64 %l_sub
  %nh = select i1 %is_add, i64 %h_add, i64 %h_sub
  store i64 %nl, ptr %out_lo, align 8
  store i64 %nh, ptr %out_hi, align 8
  ret i32 1
try_fold:
  %fv_p = alloca i64, align 8
  %fok = call i32 @gm_fold_elem(ptr %ctx, ptr %node, ptr %fv_p)
  %fb = icmp ne i32 %fok, 0
  br i1 %fb, label %ret_fold, label %fail
ret_fold:
  %fv = load i64, ptr %fv_p, align 8
  store i64 %fv, ptr %out_lo, align 8
  store i64 %fv, ptr %out_hi, align 8
  ret i32 1
do_call:
  %dc_dep = load i32, ptr @g_gpu_call_depth, align 4
  %dc_dok = icmp slt i32 %dc_dep, 6
  br i1 %dc_dok, label %dc_find, label %try_fold
dc_find:
  %dc_psym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %dc_sym = load i32, ptr %dc_psym, align 4
  %dc_pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %dc_mod = load ptr, ptr %dc_pmod, align 8
  %dc_op = call ptr @module_find_op(ptr %dc_mod, i32 %dc_sym)
  %dc_hop = icmp ne ptr %dc_op, null
  br i1 %dc_hop, label %dc_chk_ar, label %try_fold
dc_chk_ar:
  %dc_pnp = getelementptr inbounds %AstNode, ptr %dc_op, i32 0, i32 9
  %dc_np = load i64, ptr %dc_pnp, align 8
  %dc_pna = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %dc_na = load i64, ptr %dc_pna, align 8
  %dc_eq = icmp eq i64 %dc_np, %dc_na
  %dc_le8 = icmp sle i64 %dc_np, 8
  %dc_ar_ok = and i1 %dc_eq, %dc_le8
  br i1 %dc_ar_ok, label %dc_chk_stk, label %try_fold
dc_chk_stk:
  %dc_old = load i32, ptr @g_gpu_bnd_cnt, align 4
  %dc_old64 = sext i32 %dc_old to i64
  %dc_new64 = add i64 %dc_old64, %dc_np
  %dc_fit = icmp sle i64 %dc_new64, 16
  br i1 %dc_fit, label %dc_args_init, label %try_fold
dc_args_init:
  %dc_lo_arr = alloca [8 x i64], align 8
  %dc_hi_arr = alloca [8 x i64], align 8
  %dc_pargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %dc_args = load ptr, ptr %dc_pargs, align 8
  %dc_pparms = getelementptr inbounds %AstNode, ptr %dc_op, i32 0, i32 8
  %dc_parms = load ptr, ptr %dc_pparms, align 8
  br label %dc_arg_l
dc_arg_l:
  %dc_i = phi i64 [ 0, %dc_args_init ], [ %dc_ni, %dc_arg_ok ]
  %dc_ad = icmp sge i64 %dc_i, %dc_np
  br i1 %dc_ad, label %dc_push_init, label %dc_arg_s
dc_arg_s:
  %dc_ap = getelementptr inbounds ptr, ptr %dc_args, i64 %dc_i
  %dc_an = load ptr, ptr %dc_ap, align 8
  %dc_lp = getelementptr inbounds [8 x i64], ptr %dc_lo_arr, i64 0, i64 %dc_i
  %dc_hp = getelementptr inbounds [8 x i64], ptr %dc_hi_arr, i64 0, i64 %dc_i
  %dc_r = call i32 @gm_expr_range(ptr %ctx, ptr %dc_an, ptr %dc_lp, ptr %dc_hp)
  %dc_rok = icmp ne i32 %dc_r, 0
  br i1 %dc_rok, label %dc_arg_ok, label %try_fold
dc_arg_ok:
  %dc_ni = add i64 %dc_i, 1
  br label %dc_arg_l
dc_push_init:
  br label %dc_push_l
dc_push_l:
  %dc_j = phi i64 [ 0, %dc_push_init ], [ %dc_nj, %dc_push_s ]
  %dc_pd = icmp sge i64 %dc_j, %dc_np
  br i1 %dc_pd, label %dc_eval, label %dc_push_s
dc_push_s:
  %dc_pp = getelementptr inbounds i32, ptr %dc_parms, i64 %dc_j
  %dc_ps = load i32, ptr %dc_pp, align 4
  %dc_jlo_p = getelementptr inbounds [8 x i64], ptr %dc_lo_arr, i64 0, i64 %dc_j
  %dc_jhi_p = getelementptr inbounds [8 x i64], ptr %dc_hi_arr, i64 0, i64 %dc_j
  %dc_jlo = load i64, ptr %dc_jlo_p, align 8
  %dc_jhi = load i64, ptr %dc_jhi_p, align 8
  %dc_slot = add i64 %dc_old64, %dc_j
  %dc_sp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %dc_slot
  store i32 %dc_ps, ptr %dc_sp, align 4
  %dc_blp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_lo, i64 0, i64 %dc_slot
  store i64 %dc_jlo, ptr %dc_blp, align 8
  %dc_bhp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_hi, i64 0, i64 %dc_slot
  store i64 %dc_jhi, ptr %dc_bhp, align 8
  %dc_btp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_tup_slot, i64 0, i64 %dc_slot
  store i32 -1, ptr %dc_btp, align 4
  %dc_nj = add i64 %dc_j, 1
  br label %dc_push_l
dc_eval:
  %dc_new32 = trunc i64 %dc_new64 to i32
  store i32 %dc_new32, ptr @g_gpu_bnd_cnt, align 4
  %dc_ndep = add i32 %dc_dep, 1
  store i32 %dc_ndep, ptr @g_gpu_call_depth, align 4
  %dc_pbody = getelementptr inbounds %AstNode, ptr %dc_op, i32 0, i32 5
  %dc_body = load ptr, ptr %dc_pbody, align 8
  %dc_res = call i32 @gm_expr_range(ptr %ctx, ptr %dc_body, ptr %out_lo, ptr %out_hi)
  store i32 %dc_dep, ptr @g_gpu_call_depth, align 4
  store i32 %dc_old, ptr @g_gpu_bnd_cnt, align 4
  ret i32 %dc_res
ret_const:
  %cv = load i64, ptr %cv_p, align 8
  store i64 %cv, ptr %out_lo, align 8
  store i64 %cv, ptr %out_hi, align 8
  ret i32 1
fail:
  ret i32 0
}

; Check if an expression references at most one scalar state variable.
; Updates *io_sym with that variable's sym_id (initialized to 0 by caller).
; Returns 0 if constant, 1 if single scalar state var, 2 if multi-var or unsupported.
define internal i32 @gm_expr_find_var(ptr %ctx, ptr %node, ptr %io_sym) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %ret_bad, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret_bad [
    i32 1,  label %ret_c
    i32 2,  label %ret_c
    i32 3,  label %ret_c
    i32 7,  label %ret_c
    i32 4,  label %k_id
    i32 10, label %k_un
    i32 11, label %k_bin
  ]
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %cv_p = alloca i64, align 8
  %fc = call i32 @gm_find_const(ptr %ctx, i32 %sym, ptr %cv_p)
  %hfc = icmp ne i32 %fc, 0
  br i1 %hfc, label %ret_c, label %id_chk_v
id_chk_v:
  %vidx = call i32 @gm_find_slot(ptr %ctx, i32 %sym, i32 0)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %id_v, label %id_chk_en
id_v:
  %vi64 = sext i32 %vidx to i64
  %isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64
  %isv = load i32, ptr %isp, align 4
  %not_s = icmp eq i32 %isv, 0
  br i1 %not_s, label %id_v2, label %ret_bad
id_v2:
  %cur = load i32, ptr %io_sym, align 4
  %is0 = icmp eq i32 %cur, 0
  br i1 %is0, label %id_set, label %id_cmp
id_set:
  store i32 %sym, ptr %io_sym, align 4
  ret i32 1
id_cmp:
  %same = icmp eq i32 %cur, %sym
  br i1 %same, label %ret_1, label %ret_bad
id_chk_en:
  %fe = call i64 @gm_find_enum(ptr %ctx, i32 %sym)
  %hfe = icmp sge i64 %fe, 0
  br i1 %hfe, label %ret_c, label %ret_bad
k_un:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %ru = call i32 @gm_expr_find_var(ptr %ctx, ptr %c0, ptr %io_sym)
  ret i32 %ru
k_bin:
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pr, align 8
  %rl = call i32 @gm_expr_find_var(ptr %ctx, ptr %bl, ptr %io_sym)
  %bad_l = icmp sge i32 %rl, 2
  br i1 %bad_l, label %ret_bad, label %k_bin_r
k_bin_r:
  %rr = call i32 @gm_expr_find_var(ptr %ctx, ptr %brn, ptr %io_sym)
  %bad_r = icmp sge i32 %rr, 2
  br i1 %bad_r, label %ret_bad, label %k_bin_ok
k_bin_ok:
  %any1 = or i32 %rl, %rr
  ret i32 %any1
ret_c:
  ret i32 0
ret_1:
  ret i32 1
ret_bad:
  ret i32 2
}

; =============================================================================
; Range & Literal Inference Pass (for Direct Bitset Sizing)
; =============================================================================
define internal void @gm_update_var_rng(ptr %ctx, i32 %vidx, i64 %lo, i64 %hi) {
entry:
  %ok1 = icmp sge i32 %vidx, 0
  %ok2 = icmp slt i32 %vidx, 128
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
  %is_rc = icmp eq i32 %k, 30
  %is_r = or i1 %is_rs, %is_rc
  br i1 %is_r, label %ret_self, label %chk_id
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
  br i1 %is_id, label %do_id, label %chk_mr
chk_mr:
  %is_mr = icmp eq i32 %k, 41
  br i1 %is_mr, label %do_mr, label %chk_bin
do_mr:
  %p_mr_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mr_om = load ptr, ptr %p_mr_m, align 8
  %p_mr_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %mr_al = load i32, ptr %p_mr_a, align 4
  %p_mr_o = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mr_o64 = load i64, ptr %p_mr_o, align 8
  %mr_osym = trunc i64 %mr_o64 to i32
  %mr_inst = call ptr @gm_mod_find_instance(ptr %mr_om, i32 %mr_al)
  %mr_hi = icmp ne ptr %mr_inst, null
  br i1 %mr_hi, label %do_mr2, label %ret_null
do_mr2:
  %p_mr_ms = getelementptr inbounds %AstNode, ptr %mr_inst, i32 0, i32 1
  %mr_msym = load i32, ptr %p_mr_ms, align 4
  %mr_sub = call ptr @gm_mod_find_submod(ptr %mr_om, i32 %mr_msym)
  %mr_hs = icmp ne ptr %mr_sub, null
  br i1 %mr_hs, label %do_mr3, label %ret_null
do_mr3:
  %mr_op = call ptr @module_find_op(ptr %mr_sub, i32 %mr_osym)
  %mr_ho = icmp ne ptr %mr_op, null
  br i1 %mr_ho, label %do_mr4, label %ret_null
do_mr4:
  ; Map var_sym through WITH substitutions (lhs <- AST_IDENT(var_sym))
  %p_mr_si = getelementptr inbounds %AstNode, ptr %mr_inst, i32 0, i32 8
  %mr_si = load ptr, ptr %p_mr_si, align 8
  %p_mr_sc = getelementptr inbounds %AstNode, ptr %mr_inst, i32 0, i32 9
  %mr_sc = load i64, ptr %p_mr_sc, align 8
  br label %mr_sl
mr_sl:
  %mr_i = phi i64 [ 0, %do_mr4 ], [ %mr_ni, %mr_sn ]
  %mr_vs = phi i32 [ %var_sym, %do_mr4 ], [ %mr_nvs, %mr_sn ]
  %mr_sd = icmp sge i64 %mr_i, %mr_sc
  br i1 %mr_sd, label %do_mr5, label %mr_ss
mr_ss:
  %mr_sp = getelementptr inbounds ptr, ptr %mr_si, i64 %mr_i
  %mr_subn = load ptr, ptr %mr_sp, align 8
  %p_mr_sr = getelementptr inbounds %AstNode, ptr %mr_subn, i32 0, i32 5
  %mr_sr = load ptr, ptr %p_mr_sr, align 8
  %mr_srnn = icmp ne ptr %mr_sr, null
  br i1 %mr_srnn, label %mr_ss2, label %mr_sn
mr_ss2:
  %mr_srk = load i32, ptr %mr_sr, align 4
  %mr_srid = icmp eq i32 %mr_srk, 4
  br i1 %mr_srid, label %mr_ss3, label %mr_sn
mr_ss3:
  %p_mr_srs = getelementptr inbounds %AstNode, ptr %mr_sr, i32 0, i32 1
  %mr_srs = load i32, ptr %p_mr_srs, align 4
  %mr_sm = icmp eq i32 %mr_srs, %var_sym
  %p_mr_slhs = getelementptr inbounds %AstNode, ptr %mr_subn, i32 0, i32 1
  %mr_slhs = load i32, ptr %p_mr_slhs, align 4
  %mr_pick = select i1 %mr_sm, i32 %mr_slhs, i32 %mr_vs
  br label %mr_sn
mr_sn:
  %mr_nvs = phi i32 [ %mr_vs, %mr_ss ], [ %mr_vs, %mr_ss2 ], [ %mr_pick, %mr_ss3 ]
  %mr_ni = add i64 %mr_i, 1
  br label %mr_sl
do_mr5:
  %p_mr_ob = getelementptr inbounds %AstNode, ptr %mr_op, i32 0, i32 5
  %mr_ob = load ptr, ptr %p_mr_ob, align 8
  store ptr %mr_sub, ptr %p_mr_m, align 8
  %mr_nd = add i32 %depth, 1
  %mr_res = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %mr_ob, i32 %mr_vs, i32 %mr_nd)
  store ptr %mr_om, ptr %p_mr_m, align 8
  ret ptr %mr_res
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
  %is_eq_r = icmp eq i32 %bo, 5
  %is_in_eq = or i1 %is_in, %is_eq_r
  br i1 %is_in_eq, label %do_in, label %rec_ch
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

; Detect whether Init assigns var_sym = <<>> (empty sequence, AST_TUPLE with cnt == 0).
define internal i32 @gm_find_var_seq_init(ptr %ctx, ptr %node, i32 %var_sym, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 12
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret0, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret0 [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 12, label %k_lst
    i32 13, label %k_lst
    i32 14, label %k_if
    i32 20, label %k_q
    i32 40, label %k_id
  ]
k_if:
  %p_ift = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ift = load ptr, ptr %p_ift, align 8
  %p_ife = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ife = load ptr, ptr %p_ife, align 8
  %nd_if = add i32 %depth, 1
  %r_ift = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %ift, i32 %var_sym, i32 %nd_if)
  %h_ift = icmp ne i32 %r_ift, 0
  br i1 %h_ift, label %ret1, label %k_if_e
k_if_e:
  %r_ife = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %ife, i32 %var_sym, i32 %nd_if)
  ret i32 %r_ife
k_q:
  %p_qb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qb = load ptr, ptr %p_qb, align 8
  %nd_q = add i32 %depth, 1
  %r_qb = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %qb, i32 %var_sym, i32 %nd_q)
  ret i32 %r_qb
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %pm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %m = load ptr, ptr %pm, align 8
  %op = call ptr @module_find_op(ptr %m, i32 %s)
  %ho = icmp ne ptr %op, null
  br i1 %ho, label %k_id2, label %ret0
k_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  %is_cl = icmp eq i32 %k, 40
  %ok_sq_op = or i1 %is0, %is_cl
  br i1 %ok_sq_op, label %k_id3, label %ret0
k_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  %ro = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %ob, i32 %var_sym, i32 %nd)
  ret i32 %ro
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %pr, align 8
  %is_eq = icmp eq i32 %bo, 5
  br i1 %is_eq, label %chk_eq, label %chk_and
chk_eq:
  %lnn = icmp ne ptr %l, null
  %rnn = icmp ne ptr %r, null
  %lrnn = and i1 %lnn, %rnn
  br i1 %lrnn, label %chk_eq2, label %ret0
chk_eq2:
  %lk = load i32, ptr %l, align 4
  %rk = load i32, ptr %r, align 4
  %l_id = icmp eq i32 %lk, 4
  %r_tup = icmp eq i32 %rk, 26
  %both = and i1 %l_id, %r_tup
  br i1 %both, label %chk_eq3, label %chk_eq_pr
chk_eq_pr:
  ; Also detect v' = Append(v, ...) or v' = Tail(v) in Next/actions
  %l_pr = icmp eq i32 %lk, 5
  %r_cl = icmp eq i32 %rk, 40
  %pr_cl = and i1 %l_pr, %r_cl
  br i1 %pr_cl, label %chk_eq_pr2, label %ret0
chk_eq_pr2:
  %p_lpc = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 5
  %lpc = load ptr, ptr %p_lpc, align 8
  %lpc_nn = icmp ne ptr %lpc, null
  br i1 %lpc_nn, label %chk_eq_pr3, label %ret0
chk_eq_pr3:
  %lpck = load i32, ptr %lpc, align 4
  %lpc_id = icmp eq i32 %lpck, 4
  br i1 %lpc_id, label %chk_eq_pr4, label %ret0
chk_eq_pr4:
  %p_lpcs = getelementptr inbounds %AstNode, ptr %lpc, i32 0, i32 1
  %lpcs = load i32, ptr %p_lpcs, align 4
  %lpc_m = icmp eq i32 %lpcs, %var_sym
  br i1 %lpc_m, label %chk_eq_pr5, label %ret0
chk_eq_pr5:
  %p_rcs = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 1
  %rcs = load i32, ptr %p_rcs, align 4
  %s_app = call i32 @intern_str(ptr @.g_append_s, i64 6)
  %s_tl = call i32 @intern_str(ptr @.g_tail_s, i64 4)
  %is_app_s = icmp eq i32 %rcs, %s_app
  %is_tl_s = icmp eq i32 %rcs, %s_tl
  %is_sq_op = or i1 %is_app_s, %is_tl_s
  br i1 %is_sq_op, label %ret1, label %ret0
chk_eq3:
  %pls = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 1
  %ls = load i32, ptr %pls, align 4
  %prcn = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %rcn = load i64, ptr %prcn, align 8
  %m1 = icmp eq i32 %ls, %var_sym
  %m2 = icmp eq i64 %rcn, 0
  %m_eq = and i1 %m1, %m2
  br i1 %m_eq, label %ret1, label %ret0
chk_and:
  %is_a = icmp eq i32 %bo, 1
  %is_o = icmp eq i32 %bo, 2
  %is_ao = or i1 %is_a, %is_o
  br i1 %is_ao, label %rec_lr, label %ret0
rec_lr:
  %nd2 = add i32 %depth, 1
  %r1 = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %l, i32 %var_sym, i32 %nd2)
  %h1 = icmp ne i32 %r1, 0
  br i1 %h1, label %ret1, label %rec_r
rec_r:
  %r2 = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %r, i32 %var_sym, i32 %nd2)
  ret i32 %r2
k_lst:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cn = load i64, ptr %pcn, align 8
  %nd3 = add i32 %depth, 1
  br label %lst_l
lst_l:
  %li = phi i64 [ 0, %k_lst ], [ %nli, %lst_n ]
  %ld = icmp sge i64 %li, %cn
  br i1 %ld, label %ret0, label %lst_s
lst_s:
  %ep = getelementptr inbounds ptr, ptr %it, i64 %li
  %en = load ptr, ptr %ep, align 8
  %rl = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %en, i32 %var_sym, i32 %nd3)
  %hl = icmp ne i32 %rl, 0
  br i1 %hl, label %ret1, label %lst_n
lst_n:
  %nli = add i64 %li, 1
  br label %lst_l
ret1:
  ret i32 1
ret0:
  ret i32 0
}

; Detect function-of-records: v = [x \in D |-> [a |-> e1, ...]] or v \in [D -> RecSet]
; Returns AST_RECORD (30) or AST_REC_SET (31) node and stores outer domain [o_d1lo..o_d1hi]
define internal ptr @gm_find_var_frec(ptr %ctx, ptr %node, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %td = icmp sgt i32 %depth, 16
  %st = or i1 %n0, %td
  br i1 %st, label %ret0, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret0 [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 12, label %k_list
    i32 17, label %k_wrap
    i32 20, label %k_wrap
  ]
k_wrap:
  %pwb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %wb = load ptr, ptr %pwb, align 8
  %ndw = add i32 %depth, 1
  %rw = call ptr @gm_find_var_frec(ptr %ctx, ptr %wb, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, i32 %ndw)
  ret ptr %rw
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id2, label %ret0
k_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  %is_cl = icmp eq i32 %k, 40
  %ok_sq_op = or i1 %is0, %is_cl
  br i1 %ok_sq_op, label %k_id3, label %ret0
k_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  %ro = call ptr @gm_find_var_frec(ptr %ctx, ptr %ob, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, i32 %nd)
  ret ptr %ro
k_list:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %nd1 = add i32 %depth, 1
  br label %lst_l
lst_l:
  %li = phi i64 [ 0, %k_list ], [ %nli, %lst_n ]
  %ld = icmp sge i64 %li, %cnt
  br i1 %ld, label %ret0, label %lst_s
lst_s:
  %ep = getelementptr inbounds ptr, ptr %it, i64 %li
  %en = load ptr, ptr %ep, align 8
  %rl = call ptr @gm_find_var_frec(ptr %ctx, ptr %en, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, i32 %nd1)
  %hl = icmp ne ptr %rl, null
  br i1 %hl, label %ret_rl, label %lst_n
ret_rl:
  ret ptr %rl
lst_n:
  %nli = add i64 %li, 1
  br label %lst_l
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %pr, align 8
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %rec_and, label %chk_eq_in
rec_and:
  %nd2 = add i32 %depth, 1
  %ra1 = call ptr @gm_find_var_frec(ptr %ctx, ptr %l, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, i32 %nd2)
  %ha1 = icmp ne ptr %ra1, null
  br i1 %ha1, label %ret_ra1, label %rec_and2
ret_ra1:
  ret ptr %ra1
rec_and2:
  %ra2 = call ptr @gm_find_var_frec(ptr %ctx, ptr %r, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, i32 %nd2)
  ret ptr %ra2
chk_eq_in:
  %is_eq = icmp eq i32 %bo, 5
  %is_in = icmp eq i32 %bo, 18
  %ok_op = or i1 %is_eq, %is_in
  %lnn = icmp ne ptr %l, null
  %rnn = icmp ne ptr %r, null
  %ok0 = and i1 %ok_op, %lnn
  %ok1 = and i1 %ok0, %rnn
  br i1 %ok1, label %chk_lhs, label %ret0
chk_lhs:
  %lk = load i32, ptr %l, align 4
  %lid = icmp eq i32 %lk, 4
  br i1 %lid, label %chk_sym, label %ret0
chk_sym:
  %pls = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 1
  %ls = load i32, ptr %pls, align 4
  %sm = icmp eq i32 %ls, %var_sym
  br i1 %sm, label %chk_rhs, label %ret0
chk_rhs:
  %rk = load i32, ptr %r, align 4
  %is_fd = icmp eq i32 %rk, 34
  br i1 %is_fd, label %do_fdef, label %chk_fset
do_fdef:
  %p_fb = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %fb = load ptr, ptr %p_fb, align 8
  %fbnn = icmp ne ptr %fb, null
  br i1 %fbnn, label %do_fdef2, label %ret0
do_fdef2:
  %fbk = load i32, ptr %fb, align 4
  %fb_rec = icmp eq i32 %fbk, 30
  br i1 %fb_rec, label %do_fdef3, label %ret0
do_fdef3:
  %p_fbi = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 8
  %fbi = load ptr, ptr %p_fbi, align 8
  %p_fbc = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %fbc = load i64, ptr %p_fbc, align 8
  %c1 = icmp eq i64 %fbc, 1
  br i1 %c1, label %do_fdef4, label %ret0
do_fdef4:
  %b0 = load ptr, ptr %fbi, align 8
  %p_d0 = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 5
  %d0 = load ptr, ptr %p_d0, align 8
  %ok_d0 = call i32 @gm_resolve_dom(ptr %ctx, ptr %d0, ptr %o_d1lo, ptr %o_d1hi, i32 0)
  %ok_b0 = icmp ne i32 %ok_d0, 0
  br i1 %ok_b0, label %ret_fb, label %ret0
ret_fb:
  ret ptr %fb
chk_fset:
  %is_fs = icmp eq i32 %rk, 35
  br i1 %is_fs, label %do_fset, label %ret0
do_fset:
  %p_fsd = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %fsd = load ptr, ptr %p_fsd, align 8
  %p_fsc = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 6
  %fsc = load ptr, ptr %p_fsc, align 8
  %rset = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %fsc, i32 0)
  %has_rset = icmp ne ptr %rset, null
  br i1 %has_rset, label %do_fset2, label %ret0
do_fset2:
  %ok_fsd = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsd, ptr %o_d1lo, ptr %o_d1hi, i32 0)
  %ok_fsdb = icmp ne i32 %ok_fsd, 0
  br i1 %ok_fsdb, label %ret_rset, label %ret0
ret_rset:
  ret ptr %rset
ret0:
  ret ptr null
}

; Infer bounded sequence max length from Len(v) < C / Len(v) <= C guards (returns 0 if none found).
define internal i64 @gm_infer_seq_cap(ptr %ctx, ptr %node, i32 %var_sym, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 12
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret0, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret0 [
    i32 11, label %k_bin
    i32 12, label %k_lst
    i32 13, label %k_lst
    i32 14, label %k_if
    i32 20, label %k_c0
    i32 17, label %k_c0
  ]
k_c0:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %nd0 = add i32 %depth, 1
  %rc0 = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %c0, i32 %var_sym, i32 %nd0)
  ret i64 %rc0
k_if:
  %ndf = add i32 %depth, 1
  %pfc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fc = load ptr, ptr %pfc, align 8
  %pft = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ft = load ptr, ptr %pft, align 8
  %pfe = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %fe = load ptr, ptr %pfe, align 8
  %r_fc = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %fc, i32 %var_sym, i32 %ndf)
  %r_ft = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %ft, i32 %var_sym, i32 %ndf)
  %r_fe = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %fe, i32 %var_sym, i32 %ndf)
  %m1 = icmp sgt i64 %r_ft, %r_fc
  %mx1 = select i1 %m1, i64 %r_ft, i64 %r_fc
  %m2 = icmp sgt i64 %r_fe, %mx1
  %mx2 = select i1 %m2, i64 %r_fe, i64 %mx1
  ret i64 %mx2
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %pr, align 8
  ; Check Len(v) < C (bo=7) or Len(v) <= C (bo=8)
  %is_lt = icmp eq i32 %bo, 7
  %is_le = icmp eq i32 %bo, 8
  %is_cmp = or i1 %is_lt, %is_le
  br i1 %is_cmp, label %chk_len, label %rec_bin
chk_len:
  %lnn = icmp ne ptr %l, null
  %rnn = icmp ne ptr %r, null
  %lrnn = and i1 %lnn, %rnn
  br i1 %lrnn, label %chk_len2, label %ret0
chk_len2:
  %lk = load i32, ptr %l, align 4
  %l_call = icmp eq i32 %lk, 40
  br i1 %l_call, label %chk_len3, label %ret0
chk_len3:
  %p_cs = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 1
  %cs = load i32, ptr %p_cs, align 4
  %len_sym = call i32 @intern_str(ptr @.g_len_s, i64 3)
  %is_len = icmp eq i32 %cs, %len_sym
  %p_cac = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 9
  %cac = load i64, ptr %p_cac, align 8
  %cac1 = icmp eq i64 %cac, 1
  %lok = and i1 %is_len, %cac1
  br i1 %lok, label %chk_len4, label %ret0
chk_len4:
  %p_cai = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 8
  %cai = load ptr, ptr %p_cai, align 8
  %a0 = load ptr, ptr %cai, align 8
  %a0k = load i32, ptr %a0, align 4
  %a0_id = icmp eq i32 %a0k, 4
  br i1 %a0_id, label %chk_len5, label %ret0
chk_len5:
  %p_a0s = getelementptr inbounds %AstNode, ptr %a0, i32 0, i32 1
  %a0s = load i32, ptr %p_a0s, align 4
  %a0m = icmp eq i32 %a0s, %var_sym
  br i1 %a0m, label %chk_len6, label %ret0
chk_len6:
  %cv_p = alloca i64, align 8
  %fok = call i32 @gm_fold_int(ptr %ctx, ptr %r, ptr %cv_p)
  %fok_b = icmp ne i32 %fok, 0
  br i1 %fok_b, label %chk_len7, label %ret0
chk_len7:
  %cv = load i64, ptr %cv_p, align 8
  %cv_p1 = add i64 %cv, 1
  %cap = select i1 %is_le, i64 %cv_p1, i64 %cv
  ret i64 %cap
rec_bin:
  %ndb = add i32 %depth, 1
  %rb1 = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %l, i32 %var_sym, i32 %ndb)
  %rb2 = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %r, i32 %var_sym, i32 %ndb)
  %bm = icmp sgt i64 %rb2, %rb1
  %bmx = select i1 %bm, i64 %rb2, i64 %rb1
  ret i64 %bmx
k_lst:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cn = load i64, ptr %pcn, align 8
  %ndl = add i32 %depth, 1
  br label %lst_l
lst_l:
  %li = phi i64 [ 0, %k_lst ], [ %nli, %lst_n ]
  %lmx = phi i64 [ 0, %k_lst ], [ %nlmx, %lst_n ]
  %ld = icmp sge i64 %li, %cn
  br i1 %ld, label %lst_d, label %lst_s
lst_s:
  %ep = getelementptr inbounds ptr, ptr %it, i64 %li
  %en = load ptr, ptr %ep, align 8
  %rl = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %en, i32 %var_sym, i32 %ndl)
  %lg = icmp sgt i64 %rl, %lmx
  %nlmx = select i1 %lg, i64 %rl, i64 %lmx
  br label %lst_n
lst_n:
  %nli = add i64 %li, 1
  br label %lst_l
lst_d:
  ret i64 %lmx
ret0:
  ret i64 0
}

; Detect 2D fixed-domain function (v = [i \in D1 |-> [j \in D2 |-> e]]) or tuple of tuples (v = << <<...>>, ... >>)
define internal i32 @gm_find_var_2d_dom(ptr %ctx, ptr %node, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, ptr %o_d2lo, ptr %o_d2hi, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 10
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret0, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret0 [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 12, label %k_lst
  ]
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %pm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %m = load ptr, ptr %pm, align 8
  %op = call ptr @module_find_op(ptr %m, i32 %s)
  %ho = icmp ne ptr %op, null
  br i1 %ho, label %k_id2, label %ret0
k_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  %is_cl = icmp eq i32 %k, 40
  %ok_sq_op = or i1 %is0, %is_cl
  br i1 %ok_sq_op, label %k_id3, label %ret0
k_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  %ro = call i32 @gm_find_var_2d_dom(ptr %ctx, ptr %ob, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, ptr %o_d2lo, ptr %o_d2hi, i32 %nd)
  ret i32 %ro
k_lst:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cn = load i64, ptr %pcn, align 8
  %nd1 = add i32 %depth, 1
  br label %lst_l
lst_l:
  %li = phi i64 [ 0, %k_lst ], [ %nli, %lst_n ]
  %ld = icmp sge i64 %li, %cn
  br i1 %ld, label %ret0, label %lst_s
lst_s:
  %ep = getelementptr inbounds ptr, ptr %it, i64 %li
  %en = load ptr, ptr %ep, align 8
  %rl = call i32 @gm_find_var_2d_dom(ptr %ctx, ptr %en, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, ptr %o_d2lo, ptr %o_d2hi, i32 %nd1)
  %hl = icmp ne i32 %rl, 0
  br i1 %hl, label %ret1, label %lst_n
lst_n:
  %nli = add i64 %li, 1
  br label %lst_l
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %pr, align 8
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %rec_and, label %chk_eq
rec_and:
  %nd2 = add i32 %depth, 1
  %ra1 = call i32 @gm_find_var_2d_dom(ptr %ctx, ptr %l, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, ptr %o_d2lo, ptr %o_d2hi, i32 %nd2)
  %ha1 = icmp ne i32 %ra1, 0
  br i1 %ha1, label %ret1, label %rec_and2
rec_and2:
  %ra2 = call i32 @gm_find_var_2d_dom(ptr %ctx, ptr %r, i32 %var_sym, ptr %o_d1lo, ptr %o_d1hi, ptr %o_d2lo, ptr %o_d2hi, i32 %nd2)
  ret i32 %ra2
chk_eq:
  %is_eq = icmp eq i32 %bo, 5
  %is_in = icmp eq i32 %bo, 18
  %is_eqin = or i1 %is_eq, %is_in
  %lnn = icmp ne ptr %l, null
  %rnn = icmp ne ptr %r, null
  %ok0 = and i1 %is_eqin, %lnn
  %ok1 = and i1 %ok0, %rnn
  br i1 %ok1, label %chk_lhs, label %ret0
chk_lhs:
  %lk = load i32, ptr %l, align 4
  %lid = icmp eq i32 %lk, 4
  br i1 %lid, label %chk_sym, label %ret0
chk_sym:
  %pls = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 1
  %ls = load i32, ptr %pls, align 4
  %sm = icmp eq i32 %ls, %var_sym
  br i1 %sm, label %chk_rhs, label %ret0
chk_rhs:
  %rk = load i32, ptr %r, align 4
  %is_fd = icmp eq i32 %rk, 34
  br i1 %is_fd, label %do_fd2d, label %chk_fset_cr
chk_fset_cr:
  ; Support v \in [D -> A \X B] as 2D function-of-tuples (d1 = D, d2 = 1..2)
  %is_fsc = icmp eq i32 %rk, 35
  br i1 %is_fsc, label %do_fsc_cr, label %chk_tup2d
do_fsc_cr:
  %p_fsc_d = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %fsc_d = load ptr, ptr %p_fsc_d, align 8
  %p_fsc_c = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 6
  %fsc_c = load ptr, ptr %p_fsc_c, align 8
  %fsc_nn1 = icmp ne ptr %fsc_d, null
  %fsc_nn2 = icmp ne ptr %fsc_c, null
  %fsc_nn = and i1 %fsc_nn1, %fsc_nn2
  br i1 %fsc_nn, label %do_fsc_cr2, label %ret0
do_fsc_cr2:
  %fsc_ck = load i32, ptr %fsc_c, align 4
  %fsc_cb = icmp eq i32 %fsc_ck, 11
  br i1 %fsc_cb, label %do_fsc_cr3, label %ret0
do_fsc_cr3:
  %fsc_bop = getelementptr inbounds %AstNode, ptr %fsc_c, i32 0, i32 1
  %fsc_bo = load i32, ptr %fsc_bop, align 4
  %fsc_is24 = icmp eq i32 %fsc_bo, 24
  br i1 %fsc_is24, label %do_fsc_cr4, label %ret0
do_fsc_cr4:
  %fsc_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc_d, ptr %o_d1lo, ptr %o_d1hi, i32 0)
  %fsc_db = icmp ne i32 %fsc_dok, 0
  br i1 %fsc_db, label %do_fsc_cr5, label %ret0
do_fsc_cr5:
  store i64 1, ptr %o_d2lo, align 8
  store i64 2, ptr %o_d2hi, align 8
  ret i32 1
do_fd2d:
  %p_fb = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %fb = load ptr, ptr %p_fb, align 8
  %fbnn = icmp ne ptr %fb, null
  br i1 %fbnn, label %do_fd2d2, label %ret0
do_fd2d2:
  %fbk = load i32, ptr %fb, align 4
  %fb_fd = icmp eq i32 %fbk, 34
  br i1 %fb_fd, label %do_fd2d3, label %do_fd_chk_tup
do_fd_chk_tup:
  ; Also support function-of-tuples: v = [x \in D1 |-> <<e1, ..., ek>>] (1..k)
  %fb_tp = icmp eq i32 %fbk, 26
  br i1 %fb_tp, label %do_fd_tup, label %ret0
do_fd_tup:
  %p_ftbi = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 8
  %ftbi = load ptr, ptr %p_ftbi, align 8
  %p_ftbc = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %ftbc = load i64, ptr %p_ftbc, align 8
  %p_ftc = getelementptr inbounds %AstNode, ptr %fb, i32 0, i32 9
  %ftc = load i64, ptr %p_ftc, align 8
  %ft_ok1 = icmp eq i64 %ftbc, 1
  %ft_ok2 = icmp sge i64 %ftc, 1
  %ft_ok3 = icmp sle i64 %ftc, 8
  %ft_ok12 = and i1 %ft_ok1, %ft_ok2
  %ft_ok = and i1 %ft_ok12, %ft_ok3
  br i1 %ft_ok, label %do_fd_tup2, label %ret0
do_fd_tup2:
  %ftb0 = load ptr, ptr %ftbi, align 8
  %p_ftd = getelementptr inbounds %AstNode, ptr %ftb0, i32 0, i32 5
  %ftd = load ptr, ptr %p_ftd, align 8
  %ft_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %ftd, ptr %o_d1lo, ptr %o_d1hi, i32 0)
  %ft_db = icmp ne i32 %ft_dok, 0
  br i1 %ft_db, label %do_fd_tup3, label %ret0
do_fd_tup3:
  store i64 1, ptr %o_d2lo, align 8
  store i64 %ftc, ptr %o_d2hi, align 8
  ret i32 1
do_fd2d3:
  %p_fbi1 = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 8
  %fbi1 = load ptr, ptr %p_fbi1, align 8
  %p_fbc1 = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %fbc1 = load i64, ptr %p_fbc1, align 8
  %p_fbi2 = getelementptr inbounds %AstNode, ptr %fb, i32 0, i32 8
  %fbi2 = load ptr, ptr %p_fbi2, align 8
  %p_fbc2 = getelementptr inbounds %AstNode, ptr %fb, i32 0, i32 9
  %fbc2 = load i64, ptr %p_fbc2, align 8
  %c11 = icmp eq i64 %fbc1, 1
  %c21 = icmp eq i64 %fbc2, 1
  %c12 = and i1 %c11, %c21
  br i1 %c12, label %do_fd2d4, label %ret0
do_fd2d4:
  %b1 = load ptr, ptr %fbi1, align 8
  %b2 = load ptr, ptr %fbi2, align 8
  %pd1 = getelementptr inbounds %AstNode, ptr %b1, i32 0, i32 5
  %d1n = load ptr, ptr %pd1, align 8
  %pd2 = getelementptr inbounds %AstNode, ptr %b2, i32 0, i32 5
  %d2n = load ptr, ptr %pd2, align 8
  %r1ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %d1n, ptr %o_d1lo, ptr %o_d1hi, i32 0)
  %r2ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %d2n, ptr %o_d2lo, ptr %o_d2hi, i32 0)
  %r12 = and i32 %r1ok, %r2ok
  %r12b = icmp ne i32 %r12, 0
  br i1 %r12b, label %ret1, label %ret0
chk_tup2d:
  %is_tp = icmp eq i32 %rk, 26
  br i1 %is_tp, label %do_tp2d, label %ret0
do_tp2d:
  %p_tc1 = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 9
  %tc1 = load i64, ptr %p_tc1, align 8
  %tc1_ok = icmp sge i64 %tc1, 1
  br i1 %tc1_ok, label %do_tp2d2, label %ret0
do_tp2d2:
  %p_ti1 = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 8
  %ti1 = load ptr, ptr %p_ti1, align 8
  %t0 = load ptr, ptr %ti1, align 8
  %t0k = load i32, ptr %t0, align 4
  %t0_tp = icmp eq i32 %t0k, 26
  br i1 %t0_tp, label %do_tp2d3, label %ret0
do_tp2d3:
  %p_tc2 = getelementptr inbounds %AstNode, ptr %t0, i32 0, i32 9
  %tc2 = load i64, ptr %p_tc2, align 8
  %tc2_ok = icmp sge i64 %tc2, 1
  br i1 %tc2_ok, label %do_tp2d4, label %ret0
do_tp2d4:
  store i64 1, ptr %o_d1lo, align 8
  store i64 %tc1, ptr %o_d1hi, align 8
  store i64 1, ptr %o_d2lo, align 8
  store i64 %tc2, ptr %o_d2hi, align 8
  ret i32 1
ret1:
  ret i32 1
ret0:
  ret i32 0
}

; Populate flattened slots (plain i32 vars + flattened record fields) into %GpuCtx
define internal i32 @gm_init_slots(ptr %ctx, ptr %init_node, ptr %next_node) {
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
  ; Check init_node for record first; if not found, check init_node for 2D/frec/func/seq before scanning all module ops
  %rs0 = call ptr @gm_find_var_rec_set(ptr %ctx, ptr %init_node, i32 %vsym, i32 0)
  %has_rs0 = icmp ne ptr %rs0, null
  br i1 %has_rs0, label %expand_rec, label %plain_var
scan_ops:
  br label %oloop
oloop:
  %oi = phi i64 [ 0, %scan_ops ], [ %noi, %onext ]
  %odone = icmp sge i64 %oi, %nmops
  br i1 %odone, label %do_plain_var, label %ostep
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
  ; First check if this variable is a 2D function-of-functions or tuple-of-tuples
  %d2_1lo = alloca i64, align 8
  %d2_1hi = alloca i64, align 8
  %d2_2lo = alloca i64, align 8
  %d2_2hi = alloca i64, align 8
  %d2_hit = call i32 @gm_find_var_2d_dom(ptr %ctx, ptr %init_node, i32 %vsym, ptr %d2_1lo, ptr %d2_1hi, ptr %d2_2lo, ptr %d2_2hi, i32 0)
  %d2_is = icmp ne i32 %d2_hit, 0
  br i1 %d2_is, label %expand_2d, label %chk_frec_var
chk_frec_var:
  %fr_dlo = alloca i64, align 8
  %fr_dhi = alloca i64, align 8
  %fr_rec = call ptr @gm_find_var_frec(ptr %ctx, ptr %init_node, i32 %vsym, ptr %fr_dlo, ptr %fr_dhi, i32 0)
  %fr_hit = icmp ne ptr %fr_rec, null
  br i1 %fr_hit, label %expand_frec, label %plain_var_1d
expand_frec:
  %efr_lo = load i64, ptr %fr_dlo, align 8
  %efr_hi = load i64, ptr %fr_dhi, align 8
  %efr_l1a = sub i64 %efr_hi, %efr_lo
  %efr_l1 = add i64 %efr_l1a, 1
  %p_efr_fi = getelementptr inbounds %AstNode, ptr %fr_rec, i32 0, i32 8
  %efr_fi = load ptr, ptr %p_efr_fi, align 8
  %p_efr_fc = getelementptr inbounds %AstNode, ptr %fr_rec, i32 0, i32 9
  %efr_fc = load i64, ptr %p_efr_fc, align 8
  %efr_tot = mul i64 %efr_l1, %efr_fc
  %efr_ok1 = icmp sgt i64 %efr_l1, 0
  %efr_ok2 = icmp sgt i64 %efr_fc, 0
  %efr_ok3 = icmp sle i64 %efr_tot, 128
  %efr_ok12 = and i1 %efr_ok1, %efr_ok2
  %efr_ok = and i1 %efr_ok12, %efr_ok3
  br i1 %efr_ok, label %efr_l1_loop, label %fail
efr_l1_loop:
  %efrk = phi i64 [ 0, %expand_frec ], [ %nefrk, %efr_l1_next ]
  %efr_d1 = icmp sge i64 %efrk, %efr_l1
  br i1 %efr_d1, label %vnext, label %efr_l2_loop
efr_l2_loop:
  %efrj = phi i64 [ 0, %efr_l1_loop ], [ %nefrj, %efr_l2_next ]
  %efr_d2 = icmp sge i64 %efrj, %efr_fc
  br i1 %efr_d2, label %efr_l1_next, label %efr_step
efr_step:
  %efr_cur = load i32, ptr %p_nv, align 4
  %efr_fits = icmp slt i32 %efr_cur, 128
  br i1 %efr_fits, label %efr_put, label %fail
efr_put:
  %efrc64 = sext i32 %efr_cur to i64
  %efr_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %efrc64
  store i32 %vsym, ptr %efr_vp, align 4
  %efr_flat0 = mul i64 %efrk, %efr_fc
  %efr_flat = add i64 %efr_flat0, %efrj
  %efr_f32 = trunc i64 %efr_flat to i32
  %efr_neg1 = add i32 %efr_f32, 1
  %efr_tag = sub i32 0, %efr_neg1
  %efr_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %efrc64
  store i32 %efr_tag, ptr %efr_fp, align 4
  %efr_dp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %efrc64
  store i64 %efr_lo, ptr %efr_dp, align 8
  %efr_d1p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %efrc64
  store i64 %efr_lo, ptr %efr_d1p, align 8
  %efr_d2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %efrc64
  store i64 %efr_fc, ptr %efr_d2p, align 8
  %efr_fep = getelementptr inbounds ptr, ptr %efr_fi, i64 %efrj
  %efr_fen = load ptr, ptr %efr_fep, align 8
  %efr_fsp = getelementptr inbounds %AstNode, ptr %efr_fen, i32 0, i32 1
  %efr_fsym = load i32, ptr %efr_fsp, align 4
  %efr_rfp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %efrc64
  store i32 %efr_fsym, ptr %efr_rfp, align 4
  %efr_ns = add i32 %efr_cur, 1
  store i32 %efr_ns, ptr %p_nv, align 4
  br label %efr_l2_next
efr_l2_next:
  %nefrj = add i64 %efrj, 1
  br label %efr_l2_loop
efr_l1_next:
  %nefrk = add i64 %efrk, 1
  br label %efr_l1_loop
expand_2d:
  %e2_1lo = load i64, ptr %d2_1lo, align 8
  %e2_1hi = load i64, ptr %d2_1hi, align 8
  %e2_2lo = load i64, ptr %d2_2lo, align 8
  %e2_2hi = load i64, ptr %d2_2hi, align 8
  %e2_l1a = sub i64 %e2_1hi, %e2_1lo
  %e2_l1 = add i64 %e2_l1a, 1
  %e2_l2a = sub i64 %e2_2hi, %e2_2lo
  %e2_l2 = add i64 %e2_l2a, 1
  %e2_tot = mul i64 %e2_l1, %e2_l2
  %e2_ok1 = icmp sgt i64 %e2_tot, 0
  %e2_ok2 = icmp sle i64 %e2_tot, 128
  %e2_ok = and i1 %e2_ok1, %e2_ok2
  br i1 %e2_ok, label %e2_loop, label %fail
e2_loop:
  %e2k = phi i64 [ 0, %expand_2d ], [ %ne2k, %e2_next ]
  %e2d = icmp sge i64 %e2k, %e2_tot
  br i1 %e2d, label %vnext, label %e2_step
e2_step:
  %e2_cur = load i32, ptr %p_nv, align 4
  %e2_fits = icmp slt i32 %e2_cur, 128
  br i1 %e2_fits, label %e2_put, label %fail
e2_put:
  %e2c64 = sext i32 %e2_cur to i64
  %e2_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %e2c64
  store i32 %vsym, ptr %e2_vp, align 4
  %e2k32 = trunc i64 %e2k to i32
  %e2_n1 = add i32 %e2k32, 1
  %e2_tag = sub i32 0, %e2_n1
  %e2_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %e2c64
  store i32 %e2_tag, ptr %e2_fp, align 4
  %e2_dp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %e2c64
  store i64 0, ptr %e2_dp, align 8
  %e2_p1 = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %e2c64
  store i64 %e2_1lo, ptr %e2_p1, align 8
  %e2_p2 = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %e2c64
  store i64 %e2_2lo, ptr %e2_p2, align 8
  %e2_pl = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %e2c64
  store i64 %e2_l2, ptr %e2_pl, align 8
  %e2_ns = add i32 %e2_cur, 1
  store i32 %e2_ns, ptr %p_nv, align 4
  br label %e2_next
e2_next:
  %ne2k = add i64 %e2k, 1
  br label %e2_loop
plain_var_1d:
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
  br i1 %f_got0, label %expand_func, label %chk_seq_var
chk_seq_var:
  %sq_hit = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %init_node, i32 %vsym, i32 0)
  %sq_is = icmp ne i32 %sq_hit, 0
  br i1 %sq_is, label %expand_seq, label %chk_seq_nxt
chk_seq_nxt:
  %sq_hitn = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %next_node, i32 %vsym, i32 0)
  %sq_isn = icmp ne i32 %sq_hitn, 0
  br i1 %sq_isn, label %expand_seq, label %chk_seq_mops
chk_seq_mops:
  br label %sq_mo_l
sq_mo_l:
  %sq_moi = phi i64 [ 0, %chk_seq_mops ], [ %nsq_moi, %sq_mo_n ]
  %sq_mod = icmp sge i64 %sq_moi, %nmops
  br i1 %sq_mod, label %scan_ops, label %sq_mo_s
sq_mo_s:
  %sq_mop = getelementptr inbounds ptr, ptr %mops, i64 %sq_moi
  %sq_mo = load ptr, ptr %sq_mop, align 8
  %sq_mobp = getelementptr inbounds %AstNode, ptr %sq_mo, i32 0, i32 5
  %sq_mob = load ptr, ptr %sq_mobp, align 8
  %sq_moh = call i32 @gm_find_var_seq_init(ptr %ctx, ptr %sq_mob, i32 %vsym, i32 0)
  %sq_mois = icmp ne i32 %sq_moh, 0
  br i1 %sq_mois, label %expand_seq, label %sq_mo_n
sq_mo_n:
  %nsq_moi = add i64 %sq_moi, 1
  br label %sq_mo_l
expand_seq:
  ; Infer max sequence length from Len(v) < C / <= C across module ops (default 4, cap 8)
  br label %sq_cap_l
sq_cap_l:
  %sq_oi = phi i64 [ 0, %expand_seq ], [ %nsq_oi, %sq_cap_n ]
  %sq_cap = phi i64 [ 0, %expand_seq ], [ %nsq_cap, %sq_cap_n ]
  %sq_od = icmp sge i64 %sq_oi, %nmops
  br i1 %sq_od, label %sq_cap_done, label %sq_cap_s
sq_cap_s:
  %sq_op_p = getelementptr inbounds ptr, ptr %mops, i64 %sq_oi
  %sq_op = load ptr, ptr %sq_op_p, align 8
  %sq_ob_p = getelementptr inbounds %AstNode, ptr %sq_op, i32 0, i32 5
  %sq_ob = load ptr, ptr %sq_ob_p, align 8
  %sq_c1 = call i64 @gm_infer_seq_cap(ptr %ctx, ptr %sq_ob, i32 %vsym, i32 0)
  %sq_gt = icmp sgt i64 %sq_c1, %sq_cap
  %nsq_cap = select i1 %sq_gt, i64 %sq_c1, i64 %sq_cap
  br label %sq_cap_n
sq_cap_n:
  %nsq_oi = add i64 %sq_oi, 1
  br label %sq_cap_l
sq_cap_done:
  %sq_has_c = icmp sgt i64 %sq_cap, 0
  %sq_c2 = select i1 %sq_has_c, i64 %sq_cap, i64 6
  %sq_big = icmp sgt i64 %sq_c2, 8
  %sq_len = select i1 %sq_big, i64 8, i64 %sq_c2
  ; Emit length slot (fld_sym = -100, dlo = sq_len, range = 0..sq_len)
  %sq_cur0 = load i32, ptr %p_nv, align 4
  %sq_fits0 = icmp slt i32 %sq_cur0, 128
  br i1 %sq_fits0, label %sq_put_len, label %fail
sq_put_len:
  %sq_c064 = sext i32 %sq_cur0 to i64
  %sq_vp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sq_c064
  store i32 %vsym, ptr %sq_vp0, align 4
  %sq_fp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sq_c064
  store i32 -100, ptr %sq_fp0, align 4
  %sq_dp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %sq_c064
  store i64 %sq_len, ptr %sq_dp0, align 8
  call void @gm_update_var_rng(ptr %ctx, i32 %sq_cur0, i64 0, i64 %sq_len)
  %sq_ns0 = add i32 %sq_cur0, 1
  store i32 %sq_ns0, ptr %p_nv, align 4
  br label %sq_el_l
sq_el_l:
  %sqk = phi i64 [ 0, %sq_put_len ], [ %nsqk, %sq_el_n ]
  %sqd = icmp sge i64 %sqk, %sq_len
  br i1 %sqd, label %vnext, label %sq_el_s
sq_el_s:
  %sq_cur = load i32, ptr %p_nv, align 4
  %sq_fits = icmp slt i32 %sq_cur, 128
  br i1 %sq_fits, label %sq_el_put, label %fail
sq_el_put:
  %sqc64 = sext i32 %sq_cur to i64
  %sq_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sqc64
  store i32 %vsym, ptr %sq_vp, align 4
  %sqk32 = trunc i64 %sqk to i32
  %sq_n1 = add i32 %sqk32, 1
  %sq_tag = sub i32 0, %sq_n1
  %sq_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sqc64
  store i32 %sq_tag, ptr %sq_fp, align 4
  %sq_dp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %sqc64
  store i64 1, ptr %sq_dp, align 8
  %sq_ns = add i32 %sq_cur, 1
  store i32 %sq_ns, ptr %p_nv, align 4
  br label %sq_el_n
sq_el_n:
  %nsqk = add i64 %sqk, 1
  br label %sq_el_l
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
  %ef_fits = icmp slt i32 %ef_cur, 128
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
  %fits_p = icmp slt i32 %cur_s, 128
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
  %fits_f = icmp slt i32 %cur_sf, 128
  br i1 %fits_f, label %fstep2, label %fail
fstep2:
  %fslot = getelementptr inbounds ptr, ptr %fi, i64 %fj
  %fnode = load ptr, ptr %fslot, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %p_fdom = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %fdom = load ptr, ptr %p_fdom, align 8
  %rs_k = load i32, ptr %rs, align 4
  %rs_is_lit = icmp eq i32 %rs_k, 30
  br i1 %rs_is_lit, label %fstep_lit, label %fstep_rset
fstep_lit:
  %csf64_l = sext i32 %cur_sf to i64
  %svpf_l = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %csf64_l
  store i32 %vsym, ptr %svpf_l, align 4
  %sfpf_l = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %csf64_l
  store i32 %fsym, ptr %sfpf_l, align 4
  br i1 %rs_is_lit, label %fstep_lit_chk_se, label %fstep_lit_end
fstep_lit_chk_se:
  %fl_se = call i1 @gm_is_set_expr(ptr %ctx, ptr %fdom, i32 0)
  br i1 %fl_se, label %fstep_lit_set, label %fstep_lit_end
fstep_lit_set:
  %isp_fl = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %csf64_l
  store i32 1, ptr %isp_fl, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fdom, i32 %cur_sf, i32 0)
  br label %fstep_lit_end
fstep_lit_end:
  %ns2_l = add i32 %cur_sf, 1
  store i32 %ns2_l, ptr %p_nv, align 4
  br label %fnext
fstep_rset:
  ; Check for set-valued record field (e.g. ShrSet : SUBSET NODE) or function-valued record field (e.g. request : [participants -> BOOLEAN])
  %fdom_k = load i32, ptr %fdom, align 4
  %fdom_is_fs = icmp eq i32 %fdom_k, 35
  br i1 %fdom_is_fs, label %fstep_rset_fset, label %fstep_rset_chk_un
fstep_rset_fset:
  %p_rfs_d = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 5
  %rfs_dn = load ptr, ptr %p_rfs_d, align 8
  %p_rfs_c = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 6
  %rfs_cn = load ptr, ptr %p_rfs_c, align 8
  %rfs_dlo_p = alloca i64, align 8
  %rfs_dhi_p = alloca i64, align 8
  %rfs_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %rfs_dn, ptr %rfs_dlo_p, ptr %rfs_dhi_p, i32 0)
  %rfs_db = icmp ne i32 %rfs_dok, 0
  br i1 %rfs_db, label %fstep_rset_fs2, label %fail
fstep_rset_fs2:
  %rfs_dlo = load i64, ptr %rfs_dlo_p, align 8
  %rfs_dhi = load i64, ptr %rfs_dhi_p, align 8
  %rfs_l0 = sub i64 %rfs_dhi, %rfs_dlo
  %rfs_len = add i64 %rfs_l0, 1
  %rfs_ok1 = icmp sgt i64 %rfs_len, 0
  %rfs_ok2 = icmp sle i64 %rfs_len, 16
  %rfs_ok = and i1 %rfs_ok1, %rfs_ok2
  br i1 %rfs_ok, label %fstep_rset_fs3, label %fail
fstep_rset_fs3:
  %rfs_clo_p = alloca i64, align 8
  %rfs_chi_p = alloca i64, align 8
  %rfs_cok = call i32 @gm_resolve_dom(ptr %ctx, ptr %rfs_cn, ptr %rfs_clo_p, ptr %rfs_chi_p, i32 0)
  %rfs_cb = icmp ne i32 %rfs_cok, 0
  br label %fstep_rset_fsl
fstep_rset_fsl:
  %rfsk = phi i64 [ 0, %fstep_rset_fs3 ], [ %nrfsk, %fstep_rset_fsn ]
  %rfsd = icmp sge i64 %rfsk, %rfs_len
  br i1 %rfsd, label %fnext, label %fstep_rset_fss
fstep_rset_fss:
  %rfs_cur = load i32, ptr %p_nv, align 4
  %rfs_fit = icmp slt i32 %rfs_cur, 128
  br i1 %rfs_fit, label %fstep_rset_fsp, label %fail
fstep_rset_fsp:
  %rfsc64 = sext i32 %rfs_cur to i64
  %rfs_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %rfsc64
  store i32 %vsym, ptr %rfs_vp, align 4
  %rfs_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %rfsc64
  store i32 %fsym, ptr %rfs_fp, align 4
  %rfsk32 = trunc i64 %rfsk to i32
  %rfs_n1 = add i32 %rfsk32, 1
  %rfs_tag = sub i32 0, %rfs_n1
  %rfs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %rfsc64
  store i32 %rfs_tag, ptr %rfs_rp, align 4
  %rfs_dp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %rfsc64
  store i64 %rfs_dlo, ptr %rfs_dp, align 8
  br i1 %rfs_cb, label %fstep_rset_fsr, label %fstep_rset_fsa
fstep_rset_fsr:
  %rfs_clo = load i64, ptr %rfs_clo_p, align 8
  %rfs_chi = load i64, ptr %rfs_chi_p, align 8
  call void @gm_update_var_rng(ptr %ctx, i32 %rfs_cur, i64 %rfs_clo, i64 %rfs_chi)
  br label %fstep_rset_fsa
fstep_rset_fsa:
  %rfs_ns = add i32 %rfs_cur, 1
  store i32 %rfs_ns, ptr %p_nv, align 4
  br label %fstep_rset_fsn
fstep_rset_fsn:
  %nrfsk = add i64 %rfsk, 1
  br label %fstep_rset_fsl
fstep_rset_chk_un:
  %fdom_un = icmp eq i32 %fdom_k, 10
  br i1 %fdom_un, label %fstep_rset_sub, label %fstep_rset_dom
fstep_rset_sub:
  %fdom_uop = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 1
  %fdom_uo = load i32, ptr %fdom_uop, align 4
  %fdom_iss = icmp eq i32 %fdom_uo, 3
  br i1 %fdom_iss, label %fstep_rset_set, label %fstep_rset_dom
fstep_rset_set:
  %csf64_s = sext i32 %cur_sf to i64
  %svpf_s = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %csf64_s
  store i32 %vsym, ptr %svpf_s, align 4
  %sfpf_s = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %csf64_s
  store i32 %fsym, ptr %sfpf_s, align 4
  %isp_rs = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %csf64_s
  store i32 1, ptr %isp_rs, align 4
  %hsp_rs = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %csf64_s
  store i32 1, ptr %hsp_rs, align 4
  %p_fdom_c0 = getelementptr inbounds %AstNode, ptr %fdom, i32 0, i32 5
  %fdom_c0 = load ptr, ptr %p_fdom_c0, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fdom_c0, i32 %cur_sf, i32 0)
  %ns2_s = add i32 %cur_sf, 1
  store i32 %ns2_s, ptr %p_nv, align 4
  br label %fnext
fstep_rset_dom:
  ; Resolve any finite field domain (lo..hi, BOOLEAN, {a, b}, CONSTANT set, operator)
  %flo_p = alloca i64, align 8
  %fhi_p = alloca i64, align 8
  %fdom_ok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fdom, ptr %flo_p, ptr %fhi_p, i32 0)
  %fok_b = icmp ne i32 %fdom_ok, 0
  br i1 %fok_b, label %fstep5, label %fstep_lit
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
  %is_tp2_sr = icmp eq i32 %k, 26
  br i1 %is_tp2_sr, label %chk_tp2_sr, label %chk_int_sr
chk_tp2_sr:
  %tp2_sr_pc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %tp2_sr_c = load i64, ptr %tp2_sr_pc, align 8
  %tp2_sr_2 = icmp eq i64 %tp2_sr_c, 2
  br i1 %tp2_sr_2, label %set_tp2_sr, label %chk_int_sr
set_tp2_sr:
  store i32 1, ptr @g_gpu_has_packed_tup, align 4
  br label %chk_int_sr
chk_int_sr:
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
  br i1 %is_bin, label %chk_in, label %chk_q_or_let
chk_q_or_let:
  %is_q = icmp eq i32 %k, 20
  br i1 %is_q, label %scan_quant, label %chk_let
scan_quant:
  %q_old = load i32, ptr @g_gpu_bnd_cnt, align 4
  %q_pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %q_it = load ptr, ptr %q_pit, align 8
  %q_pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %q_cnt = load i64, ptr %q_pcnt, align 8
  %q_lo_p = alloca i64, align 8
  %q_hi_p = alloca i64, align 8
  br label %sq_l
sq_l:
  %sqi = phi i64 [ 0, %scan_quant ], [ %nsqi, %sq_n ]
  %sqd = icmp sge i64 %sqi, %q_cnt
  br i1 %sqd, label %sq_body, label %sq_s
sq_s:
  %sqp = getelementptr inbounds ptr, ptr %q_it, i64 %sqi
  %sqb = load ptr, ptr %sqp, align 8
  %sq_pdom = getelementptr inbounds %AstNode, ptr %sqb, i32 0, i32 5
  %sq_dom = load ptr, ptr %sq_pdom, align 8
  %sq_rd = call i32 @gm_resolve_dom(ptr %ctx, ptr %sq_dom, ptr %q_lo_p, ptr %q_hi_p, i32 0)
  %sq_ok = icmp ne i32 %sq_rd, 0
  br i1 %sq_ok, label %sq_push, label %sq_set_fb
sq_set_fb:
  ; First check if sq_dom is a tuple-set state variable (e.g. \E m \in inflight : ...)
  %sq_dk = load i32, ptr %sq_dom, align 4
  %sq_d_id = icmp eq i32 %sq_dk, 4
  br i1 %sq_d_id, label %sq_chk_ts, label %sq_set_fb2
sq_chk_ts:
  %sq_dps = getelementptr inbounds %AstNode, ptr %sq_dom, i32 0, i32 1
  %sq_ds = load i32, ptr %sq_dps, align 4
  %sq_dsl = call i32 @gm_find_slot(ptr %ctx, i32 %sq_ds, i32 0)
  %sq_has_dsl = icmp sge i32 %sq_dsl, 0
  br i1 %sq_has_dsl, label %sq_chk_ts2, label %sq_set_fb2
sq_chk_ts2:
  %sq_dsl64 = sext i32 %sq_dsl to i64
  %sq_dtkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %sq_dsl64
  %sq_dtk = load i32, ptr %sq_dtkp, align 4
  %sq_is_ts = icmp sgt i32 %sq_dtk, 0
  br i1 %sq_is_ts, label %sq_push_ts, label %sq_set_fb2
sq_push_ts:
  store i64 0, ptr %q_lo_p, align 8
  store i64 0, ptr %q_hi_p, align 8
  br label %sq_push
sq_set_fb2:
  ; Fallback for non-contiguous / BOP_CUP / set-var domains (e.g. {p1, p2} with enum IDs {0, 2})
  %sq_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 129
  store i32 0, ptr %sq_tcp, align 4
  %sq_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 129
  store i32 0, ptr %sq_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %sq_dom, i32 129, i32 0)
  %sq_sc32 = load i32, ptr %sq_tcp, align 4
  %sq_sc = sext i32 %sq_sc32 to i64
  %sq_has_e = icmp sgt i64 %sq_sc, 0
  br i1 %sq_has_e, label %sq_sf_l0, label %sq_n
sq_sf_l0:
  %sq_e0p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2064
  %sq_e0 = load i64, ptr %sq_e0p, align 8
  br label %sq_sf_l
sq_sf_l:
  %sqk = phi i64 [ 1, %sq_sf_l0 ], [ %nsqk, %sq_sf_s ]
  %sq_min = phi i64 [ %sq_e0, %sq_sf_l0 ], [ %nsq_min, %sq_sf_s ]
  %sq_max = phi i64 [ %sq_e0, %sq_sf_l0 ], [ %nsq_max, %sq_sf_s ]
  %sqkd = icmp sge i64 %sqk, %sq_sc
  br i1 %sqkd, label %sq_sf_fin, label %sq_sf_s
sq_sf_s:
  %sq_idx = add i64 2064, %sqk
  %sq_ekp = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %sq_idx
  %sq_ek = load i64, ptr %sq_ekp, align 8
  %sq_lt = icmp slt i64 %sq_ek, %sq_min
  %sq_gt = icmp sgt i64 %sq_ek, %sq_max
  %nsq_min = select i1 %sq_lt, i64 %sq_ek, i64 %sq_min
  %nsq_max = select i1 %sq_gt, i64 %sq_ek, i64 %sq_max
  %nsqk = add i64 %sqk, 1
  br label %sq_sf_l
sq_sf_fin:
  %sq_sp0 = sub i64 %sq_max, %sq_min
  %sq_sp = add i64 %sq_sp0, 1
  %sq_sf_ok = icmp sle i64 %sq_sp, 16
  br i1 %sq_sf_ok, label %sq_sf_st, label %sq_n
sq_sf_st:
  store i64 %sq_min, ptr %q_lo_p, align 8
  store i64 %sq_max, ptr %q_hi_p, align 8
  br label %sq_push
sq_push:
  %sq_tslot = phi i32 [ -1, %sq_s ], [ %sq_dsl, %sq_push_ts ], [ -1, %sq_sf_st ]
  %sq_lo = load i64, ptr %q_lo_p, align 8
  %sq_hi = load i64, ptr %q_hi_p, align 8
  %sq_ps = getelementptr inbounds %AstNode, ptr %sqb, i32 0, i32 1
  %sq_sym = load i32, ptr %sq_ps, align 4
  %sq_has_s = icmp ne i32 %sq_sym, 0
  br i1 %sq_has_s, label %sq_push1, label %sq_push_m
sq_push1:
  %sq_c1 = load i32, ptr @g_gpu_bnd_cnt, align 4
  %sq_f1 = icmp slt i32 %sq_c1, 16
  br i1 %sq_f1, label %sq_p1_do, label %sq_n
sq_p1_do:
  %sq_c1_64 = sext i32 %sq_c1 to i64
  %sq_sp1 = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %sq_c1_64
  %sq_lp1 = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_lo, i64 0, i64 %sq_c1_64
  %sq_hp1 = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_hi, i64 0, i64 %sq_c1_64
  %sq_tp1 = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_tup_slot, i64 0, i64 %sq_c1_64
  store i32 %sq_sym, ptr %sq_sp1, align 4
  store i64 %sq_lo, ptr %sq_lp1, align 8
  store i64 %sq_hi, ptr %sq_hp1, align 8
  store i32 %sq_tslot, ptr %sq_tp1, align 4
  %sq_c1n = add i32 %sq_c1, 1
  store i32 %sq_c1n, ptr @g_gpu_bnd_cnt, align 4
  br label %sq_n
sq_push_m:
  %sq_pvi = getelementptr inbounds %AstNode, ptr %sqb, i32 0, i32 8
  %sq_vi = load ptr, ptr %sq_pvi, align 8
  %sq_pvc = getelementptr inbounds %AstNode, ptr %sqb, i32 0, i32 9
  %sq_vc = load i64, ptr %sq_pvc, align 8
  br label %sq_ml
sq_ml:
  %sqj = phi i64 [ 0, %sq_push_m ], [ %nsqj, %sq_mn ]
  %sqjd = icmp sge i64 %sqj, %sq_vc
  br i1 %sqjd, label %sq_n, label %sq_ms
sq_ms:
  %sq_cm = load i32, ptr @g_gpu_bnd_cnt, align 4
  %sq_fm = icmp slt i32 %sq_cm, 16
  br i1 %sq_fm, label %sq_ms2, label %sq_mn
sq_ms2:
  %sqjp = getelementptr inbounds ptr, ptr %sq_vi, i64 %sqj
  %sqjn = load ptr, ptr %sqjp, align 8
  %sq_jps = getelementptr inbounds %AstNode, ptr %sqjn, i32 0, i32 1
  %sq_jsym = load i32, ptr %sq_jps, align 4
  %sq_cm64 = sext i32 %sq_cm to i64
  %sq_spm = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %sq_cm64
  %sq_lpm = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_lo, i64 0, i64 %sq_cm64
  %sq_hpm = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_hi, i64 0, i64 %sq_cm64
  %sq_tpm = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_tup_slot, i64 0, i64 %sq_cm64
  store i32 %sq_jsym, ptr %sq_spm, align 4
  store i64 %sq_lo, ptr %sq_lpm, align 8
  store i64 %sq_hi, ptr %sq_hpm, align 8
  store i32 %sq_tslot, ptr %sq_tpm, align 4
  %sq_cmn = add i32 %sq_cm, 1
  store i32 %sq_cmn, ptr @g_gpu_bnd_cnt, align 4
  br label %sq_mn
sq_mn:
  %nsqj = add i64 %sqj, 1
  br label %sq_ml
sq_n:
  %nsqi = add i64 %sqi, 1
  br label %sq_l
sq_body:
  %sq_pb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sq_b = load ptr, ptr %sq_pb, align 8
  %sq_nd = add i32 %depth, 1
  call void @gm_scan_ranges(ptr %ctx, ptr %sq_b, i32 %sq_nd)
  store i32 %q_old, ptr @g_gpu_bnd_cnt, align 4
  ret void
chk_let:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %scan_let, label %chk_call
chk_call:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %scan_call, label %recurse_ch
scan_call:
  %c_ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %c_sym = load i32, ptr %c_ps, align 4
  %c_pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %c_mod = load ptr, ptr %c_pmod, align 8
  %c_op = call ptr @module_find_op(ptr %c_mod, i32 %c_sym)
  %c_hop = icmp ne ptr %c_op, null
  br i1 %c_hop, label %scan_call2, label %recurse_ch
scan_call2:
  %c_pnp = getelementptr inbounds %AstNode, ptr %c_op, i32 0, i32 9
  %c_np = load i64, ptr %c_pnp, align 8
  %c_pac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %c_ac = load i64, ptr %c_pac, align 8
  %c_eqa = icmp eq i64 %c_np, %c_ac
  br i1 %c_eqa, label %scan_call3, label %recurse_ch
scan_call3:
  %c_old = load i32, ptr @g_gpu_bnd_cnt, align 4
  %c_ppi = getelementptr inbounds %AstNode, ptr %c_op, i32 0, i32 8
  %c_pi = load ptr, ptr %c_ppi, align 8
  %c_pai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %c_ai = load ptr, ptr %c_pai, align 8
  %c_lo_p = alloca i64, align 8
  %c_hi_p = alloca i64, align 8
  br label %sc_l
sc_l:
  %sci = phi i64 [ 0, %scan_call3 ], [ %nsci, %sc_n ]
  %scd = icmp sge i64 %sci, %c_np
  br i1 %scd, label %sc_body, label %sc_s
sc_s:
  %sc_ap = getelementptr inbounds ptr, ptr %c_ai, i64 %sci
  %sc_arg = load ptr, ptr %sc_ap, align 8
  %sc_er = call i32 @gm_expr_range(ptr %ctx, ptr %sc_arg, ptr %c_lo_p, ptr %c_hi_p)
  %sc_ok = icmp ne i32 %sc_er, 0
  br i1 %sc_ok, label %sc_push, label %sc_n
sc_push:
  %sc_c = load i32, ptr @g_gpu_bnd_cnt, align 4
  %sc_f = icmp slt i32 %sc_c, 16
  br i1 %sc_f, label %sc_push2, label %sc_n
sc_push2:
  %sc_pp = getelementptr inbounds i32, ptr %c_pi, i64 %sci
  %sc_psym = load i32, ptr %sc_pp, align 4
  %sc_lo = load i64, ptr %c_lo_p, align 8
  %sc_hi = load i64, ptr %c_hi_p, align 8
  %sc_c64 = sext i32 %sc_c to i64
  %sc_sp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %sc_c64
  %sc_lp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_lo, i64 0, i64 %sc_c64
  %sc_hp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_hi, i64 0, i64 %sc_c64
  %sc_tp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_tup_slot, i64 0, i64 %sc_c64
  store i32 %sc_psym, ptr %sc_sp, align 4
  store i64 %sc_lo, ptr %sc_lp, align 8
  store i64 %sc_hi, ptr %sc_hp, align 8
  store i32 -1, ptr %sc_tp, align 4
  %sc_cn = add i32 %sc_c, 1
  store i32 %sc_cn, ptr @g_gpu_bnd_cnt, align 4
  br label %sc_n
sc_n:
  %nsci = add i64 %sci, 1
  br label %sc_l
sc_body:
  %c_pob = getelementptr inbounds %AstNode, ptr %c_op, i32 0, i32 5
  %c_ob = load ptr, ptr %c_pob, align 8
  %c_nd = add i32 %depth, 1
  call void @gm_scan_ranges(ptr %ctx, ptr %c_ob, i32 %c_nd)
  store i32 %c_old, ptr @g_gpu_bnd_cnt, align 4
  ret void
scan_let:
  %l_old = load i32, ptr @g_gpu_bnd_cnt, align 4
  %l_pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %l_it = load ptr, ptr %l_pit, align 8
  %l_pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %l_cnt = load i64, ptr %l_pcnt, align 8
  %l_lo_p = alloca i64, align 8
  %l_hi_p = alloca i64, align 8
  br label %sl_l
sl_l:
  %sli = phi i64 [ 0, %scan_let ], [ %nsli, %sl_n ]
  %sld = icmp sge i64 %sli, %l_cnt
  br i1 %sld, label %sl_body, label %sl_s
sl_s:
  %slp = getelementptr inbounds ptr, ptr %l_it, i64 %sli
  %sldef = load ptr, ptr %slp, align 8
  %sl_pnp = getelementptr inbounds %AstNode, ptr %sldef, i32 0, i32 9
  %sl_np = load i64, ptr %sl_pnp, align 8
  %sl_is0 = icmp eq i64 %sl_np, 0
  br i1 %sl_is0, label %sl_s2, label %sl_n
sl_s2:
  %sl_pb = getelementptr inbounds %AstNode, ptr %sldef, i32 0, i32 5
  %sl_db = load ptr, ptr %sl_pb, align 8
  %sl_er = call i32 @gm_expr_range(ptr %ctx, ptr %sl_db, ptr %l_lo_p, ptr %l_hi_p)
  %sl_ok = icmp ne i32 %sl_er, 0
  br i1 %sl_ok, label %sl_push, label %sl_n
sl_push:
  %sl_c = load i32, ptr @g_gpu_bnd_cnt, align 4
  %sl_f = icmp slt i32 %sl_c, 16
  br i1 %sl_f, label %sl_push2, label %sl_n
sl_push2:
  %sl_ps = getelementptr inbounds %AstNode, ptr %sldef, i32 0, i32 1
  %sl_sym = load i32, ptr %sl_ps, align 4
  %sl_lo = load i64, ptr %l_lo_p, align 8
  %sl_hi = load i64, ptr %l_hi_p, align 8
  %sl_c64 = sext i32 %sl_c to i64
  %sl_sp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_sym, i64 0, i64 %sl_c64
  %sl_lp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_lo, i64 0, i64 %sl_c64
  %sl_hp = getelementptr inbounds [16 x i64], ptr @g_gpu_bnd_hi, i64 0, i64 %sl_c64
  %sl_tp = getelementptr inbounds [16 x i32], ptr @g_gpu_bnd_tup_slot, i64 0, i64 %sl_c64
  store i32 %sl_sym, ptr %sl_sp, align 4
  store i64 %sl_lo, ptr %sl_lp, align 8
  store i64 %sl_hi, ptr %sl_hp, align 8
  store i32 -1, ptr %sl_tp, align 4
  %sl_cn = add i32 %sl_c, 1
  store i32 %sl_cn, ptr @g_gpu_bnd_cnt, align 4
  br label %sl_n
sl_n:
  %nsli = add i64 %sli, 1
  br label %sl_l
sl_body:
  %sl_pbd = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sl_bd = load ptr, ptr %sl_pbd, align 8
  %sl_nd = add i32 %depth, 1
  call void @gm_scan_ranges(ptr %ctx, ptr %sl_bd, i32 %sl_nd)
  store i32 %l_old, ptr @g_gpu_bnd_cnt, align 4
  ret void
chk_in:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %is_in = icmp eq i32 %bo, 18
  %is_eq = icmp eq i32 %bo, 5
  %is_sub = icmp eq i32 %bo, 20
  %is_ni = icmp eq i32 %bo, 19
  %is_in_ni = or i1 %is_in, %is_ni
  %is_set_chk = or i1 %is_eq, %is_sub
  %any_bin = or i1 %is_in_ni, %is_set_chk
  br i1 %any_bin, label %chk_in_var, label %recurse_ch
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
  ; First check if x \in v or x \notin v where RHS is a state variable (collect element into v's universe)
  br i1 %is_in_ni, label %chk_r_setvar, label %chk_l_unw
chk_r_setvar:
  %rk_sv = load i32, ptr %r, align 4
  %r_is_id = icmp eq i32 %rk_sv, 4
  br i1 %r_is_id, label %chk_r_sv2, label %chk_l_unw
chk_r_sv2:
  %p_rvs = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 1
  %rvs = load i32, ptr %p_rvs, align 4
  %rvidx = call i32 @gm_find_slot(ptr %ctx, i32 %rvs, i32 0)
  %is_rv = icmp sge i32 %rvidx, 0
  br i1 %is_rv, label %chk_r_sv_add, label %chk_l_unw
chk_r_sv_add:
  %lk_e = load i32, ptr %l, align 4
  %lk_is_id = icmp eq i32 %lk_e, 4
  br i1 %lk_is_id, label %chk_l_unw, label %chk_r_sv_fold
chk_r_sv_fold:
  %rvev_p = alloca i64, align 8
  %rv_fok = call i32 @gm_fold_elem(ptr %ctx, ptr %l, ptr %rvev_p)
  %rv_fb = icmp ne i32 %rv_fok, 0
  br i1 %rv_fb, label %chk_r_sv_put, label %chk_l_unw
chk_r_sv_put:
  %rvev = load i64, ptr %rvev_p, align 8
  %lk_s = icmp eq i32 %lk_e, 3
  %lk_m = icmp eq i32 %lk_e, 7
  %lk_sm = or i1 %lk_s, %lk_m
  %lk_ei = zext i1 %lk_sm to i32
  call void @gm_slot_add_elem(i32 %rvidx, i64 %rvev, i32 %lk_ei)
  br label %chk_l_unw
chk_l_unw:
  %lk = load i32, ptr %l, align 4
  %l_is_pr = icmp eq i32 %lk, 5
  br i1 %l_is_pr, label %unwrap_pr, label %chk_l_id
unwrap_pr:
  %p_lc0 = getelementptr inbounds %AstNode, ptr %l, i32 0, i32 5
  %lc0 = load ptr, ptr %p_lc0, align 8
  br label %chk_l_id
chk_l_id:
  %vn = phi ptr [ %l, %chk_l_unw ], [ %lc0, %unwrap_pr ]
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
  br i1 %is_v, label %chk_set_assign, label %chk_func_assign
chk_func_assign:
  br i1 %is_eq, label %chk_fa_track, label %chk_fa_in_fs
chk_fa_track:
  call void @gm_track_func_rhs(ptr %ctx, i32 %vs, ptr %r)
  br label %recurse_ch
chk_fa_in_fs:
  ; Handle f \in [D -> SUBSET S] (mark every slot of f as a set bitmask over S)
  br i1 %is_in, label %chk_fa_in2, label %recurse_ch
chk_fa_in2:
  %fa_rk = load i32, ptr %r, align 4
  %fa_is_fs = icmp eq i32 %fa_rk, 35
  br i1 %fa_is_fs, label %chk_fa_in3, label %chk_fa_in_rs
chk_fa_in_rs:
  %fa_rs_n = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %r, i32 0)
  %fa_rs_ok = icmp ne ptr %fa_rs_n, null
  br i1 %fa_rs_ok, label %chk_fa_rs_go, label %recurse_ch
chk_fa_rs_go:
  %p_fars2_i = getelementptr inbounds %AstNode, ptr %fa_rs_n, i32 0, i32 8
  %fars2_i = load ptr, ptr %p_fars2_i, align 8
  %p_fars2_c = getelementptr inbounds %AstNode, ptr %fa_rs_n, i32 0, i32 9
  %fars2_c = load i64, ptr %p_fars2_c, align 8
  %fars2_lo = alloca i64, align 8
  %fars2_hi = alloca i64, align 8
  br label %fars2_l
fars2_l:
  %f2i = phi i64 [ 0, %chk_fa_rs_go ], [ %nf2i, %fars2_n ]
  %f2d = icmp sge i64 %f2i, %fars2_c
  br i1 %f2d, label %recurse_ch, label %fars2_s
fars2_s:
  %f2ep = getelementptr inbounds ptr, ptr %fars2_i, i64 %f2i
  %f2en = load ptr, ptr %f2ep, align 8
  %f2sp = getelementptr inbounds %AstNode, ptr %f2en, i32 0, i32 1
  %f2sym = load i32, ptr %f2sp, align 4
  %f2sl = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 %f2sym)
  %f2sok = icmp sge i32 %f2sl, 0
  br i1 %f2sok, label %fars2_chk, label %fars2_n
fars2_chk:
  %f2sl64 = sext i32 %f2sl to i64
  %f2dp = getelementptr inbounds %AstNode, ptr %f2en, i32 0, i32 5
  %f2dom = load ptr, ptr %f2dp, align 8
  %f2dk = load i32, ptr %f2dom, align 4
  %f2dfs = icmp eq i32 %f2dk, 35
  br i1 %f2dfs, label %fars2_fset, label %fars2_chk_un
fars2_fset:
  %p_f2fc = getelementptr inbounds %AstNode, ptr %f2dom, i32 0, i32 6
  %f2fc = load ptr, ptr %p_f2fc, align 8
  %f2fok = call i32 @gm_resolve_dom(ptr %ctx, ptr %f2fc, ptr %fars2_lo, ptr %fars2_hi, i32 0)
  %f2fb = icmp ne i32 %f2fok, 0
  br i1 %f2fb, label %fars2_fset_upd, label %fars2_fset_nc
fars2_fset_nc:
  %f2f_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %f2f_cp, align 4
  %f2f_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %f2f_tk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %f2fc, i32 128, i32 0)
  %f2f_nc32 = load i32, ptr %f2f_cp, align 4
  %f2f_nc = sext i32 %f2f_nc32 to i64
  %f2f_nok = icmp sgt i64 %f2f_nc, 0
  br i1 %f2f_nok, label %fars2_fset_nc2, label %fars2_n
fars2_fset_nc2:
  %f2f_e0p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2048
  %f2f_v0 = load i64, ptr %f2f_e0p, align 8
  %f2f_li = add i64 2047, %f2f_nc
  %f2f_e1p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %f2f_li
  %f2f_v1 = load i64, ptr %f2f_e1p, align 8
  store i64 %f2f_v0, ptr %fars2_lo, align 8
  store i64 %f2f_v1, ptr %fars2_hi, align 8
  br label %fars2_fset_upd
fars2_fset_upd:
  %f2f_lo = load i64, ptr %fars2_lo, align 8
  %f2f_hi = load i64, ptr %fars2_hi, align 8
  %p_f2fnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %f2fnv = load i32, ptr %p_f2fnv, align 4
  %f2fnv64 = sext i32 %f2fnv to i64
  br label %fars2_fsl
fars2_fsl:
  %f2fsi = phi i64 [ 0, %fars2_fset_upd ], [ %nf2fsi, %fars2_fsn ]
  %f2fsd = icmp sge i64 %f2fsi, %f2fnv64
  br i1 %f2fsd, label %fars2_n, label %fars2_fss
fars2_fss:
  %f2f_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %f2fsi
  %f2f_vs = load i32, ptr %f2f_vp, align 4
  %f2f_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %f2fsi
  %f2f_fs = load i32, ptr %f2f_fp, align 4
  %f2f_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %f2fsi
  %f2f_rs = load i32, ptr %f2f_rp, align 4
  %f2f_m1 = icmp eq i32 %f2f_vs, %vs
  %f2f_m2 = icmp eq i32 %f2f_fs, %f2sym
  %f2f_m3 = icmp slt i32 %f2f_rs, 0
  %f2f_m12 = and i1 %f2f_m1, %f2f_m2
  %f2f_m = and i1 %f2f_m12, %f2f_m3
  br i1 %f2f_m, label %fars2_fsh, label %fars2_fsn
fars2_fsh:
  %f2fsi32 = trunc i64 %f2fsi to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %f2fsi32, i64 %f2f_lo, i64 %f2f_hi)
  br label %fars2_fsn
fars2_fsn:
  %nf2fsi = add i64 %f2fsi, 1
  br label %fars2_fsl
fars2_chk_un:
  %f2dun = icmp eq i32 %f2dk, 10
  br i1 %f2dun, label %fars2_sub, label %fars2_dom
fars2_sub:
  %f2uop = getelementptr inbounds %AstNode, ptr %f2dom, i32 0, i32 1
  %f2uo = load i32, ptr %f2uop, align 4
  %f2iss = icmp eq i32 %f2uo, 3
  br i1 %f2iss, label %fars2_set, label %fars2_dom
fars2_set:
  %f2isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %f2sl64
  store i32 1, ptr %f2isp, align 4
  %f2hsp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %f2sl64
  store i32 1, ptr %f2hsp, align 4
  %f2sc0p = getelementptr inbounds %AstNode, ptr %f2dom, i32 0, i32 5
  %f2sc0 = load ptr, ptr %f2sc0p, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %f2sc0, i32 %f2sl, i32 0)
  br label %fars2_n
fars2_dom:
  %f2dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %f2dom, ptr %fars2_lo, ptr %fars2_hi, i32 0)
  %f2de = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %f2db = icmp ne i32 %f2dok, 0
  br i1 %f2db, label %fars2_upd, label %fars2_nc
fars2_nc:
  %f2_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %f2_cp, align 4
  %f2_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %f2_tk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %f2dom, i32 128, i32 0)
  %f2_nc32 = load i32, ptr %f2_cp, align 4
  %f2_nc = sext i32 %f2_nc32 to i64
  %f2_nok = icmp sgt i64 %f2_nc, 0
  br i1 %f2_nok, label %fars2_nc2, label %fars2_n
fars2_nc2:
  %f2_e0p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2048
  %f2_v0 = load i64, ptr %f2_e0p, align 8
  %f2_li = add i64 2047, %f2_nc
  %f2_e1p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %f2_li
  %f2_v1 = load i64, ptr %f2_e1p, align 8
  store i64 %f2_v0, ptr %fars2_lo, align 8
  store i64 %f2_v1, ptr %fars2_hi, align 8
  br label %fars2_upd
fars2_upd:
  %f2de_f = phi i32 [ %f2de, %fars2_dom ], [ 1, %fars2_nc2 ]
  %f2lv = load i64, ptr %fars2_lo, align 8
  %f2hv = load i64, ptr %fars2_hi, align 8
  call void @gm_update_var_rng(ptr %ctx, i32 %f2sl, i64 %f2lv, i64 %f2hv)
  %f2ise = icmp ne i32 %f2de_f, 0
  br i1 %f2ise, label %fars2_me, label %fars2_n
fars2_me:
  %f2ep_e = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %f2sl64
  store i32 1, ptr %f2ep_e, align 4
  br label %fars2_n
fars2_n:
  %nf2i = add i64 %f2i, 1
  br label %fars2_l
chk_fa_in3:
  %p_fa_c1 = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 6
  %fa_c1 = load ptr, ptr %p_fa_c1, align 8
  %fa_c1_nn = icmp ne ptr %fa_c1, null
  br i1 %fa_c1_nn, label %chk_fa_in4, label %recurse_ch
chk_fa_in4:
  %fa_c1k = load i32, ptr %fa_c1, align 4
  %fa_c1_un = icmp eq i32 %fa_c1k, 10
  br i1 %fa_c1_un, label %chk_fa_in5, label %fa_try_rng
fa_try_rng:
  %fa_rlo_p = alloca i64, align 8
  %fa_rhi_p = alloca i64, align 8
  %fa_rdok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fa_c1, ptr %fa_rlo_p, ptr %fa_rhi_p, i32 0)
  %fa_rdb = icmp ne i32 %fa_rdok, 0
  br i1 %fa_rdb, label %fa_upd_rng0, label %fa_try_rset
fa_try_rset:
  %fa_rset = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %fa_c1, i32 0)
  %fa_hrs = icmp ne ptr %fa_rset, null
  br i1 %fa_hrs, label %fa_rs_init, label %fa_try_subdiff
fa_try_subdiff:
  ; Handle f \in [D -> (SUBSET S) \ {{}}] (non-empty subsets of S)
  %fa_sd_isb = icmp eq i32 %fa_c1k, 11
  br i1 %fa_sd_isb, label %fa_sd2, label %recurse_ch
fa_sd2:
  %p_fasdbo = getelementptr inbounds %AstNode, ptr %fa_c1, i32 0, i32 1
  %fasdbo = load i32, ptr %p_fasdbo, align 4
  %fasd_23 = icmp eq i32 %fasdbo, 23
  br i1 %fasd_23, label %fa_sd3, label %recurse_ch
fa_sd3:
  %p_fasdl = getelementptr inbounds %AstNode, ptr %fa_c1, i32 0, i32 5
  %fasdl = load ptr, ptr %p_fasdl, align 8
  %fasdl_nn = icmp ne ptr %fasdl, null
  br i1 %fasdl_nn, label %fa_sd4, label %recurse_ch
fa_sd4:
  %fasdl_k = load i32, ptr %fasdl, align 4
  %fasdl_un = icmp eq i32 %fasdl_k, 10
  br i1 %fasdl_un, label %fa_sd5, label %recurse_ch
fa_sd5:
  %p_fasdu = getelementptr inbounds %AstNode, ptr %fasdl, i32 0, i32 1
  %fasdu = load i32, ptr %p_fasdu, align 4
  %fasdu_3 = icmp eq i32 %fasdu, 3
  br i1 %fasdu_3, label %fa_sd_mark, label %recurse_ch
fa_sd_mark:
  %p_fasd_s = getelementptr inbounds %AstNode, ptr %fasdl, i32 0, i32 5
  %fasd_s = load ptr, ptr %p_fasd_s, align 8
  %p_fanv_sd = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv_sd = load i32, ptr %p_fanv_sd, align 4
  %fanv_sd64 = sext i32 %fanv_sd to i64
  br label %fa_sd_l
fa_sd_l:
  %fsdi = phi i64 [ 0, %fa_sd_mark ], [ %nfsdi, %fa_sd_n ]
  %fsdd = icmp sge i64 %fsdi, %fanv_sd64
  br i1 %fsdd, label %recurse_ch, label %fa_sd_s
fa_sd_s:
  %fsd_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fsdi
  %fsd_v = load i32, ptr %fsd_vp, align 4
  %fsd_m = icmp eq i32 %fsd_v, %vs
  br i1 %fsd_m, label %fa_sd_hit, label %fa_sd_n
fa_sd_hit:
  %fsd_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fsdi
  store i32 1, ptr %fsd_isp, align 4
  %fsd_hsp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %fsdi
  store i32 1, ptr %fsd_hsp, align 4
  %fsdi32 = trunc i64 %fsdi to i32
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fasd_s, i32 %fsdi32, i32 0)
  br label %fa_sd_n
fa_sd_n:
  %nfsdi = add i64 %fsdi, 1
  br label %fa_sd_l
fa_rs_init:
  %p_fars_fi = getelementptr inbounds %AstNode, ptr %fa_rset, i32 0, i32 8
  %fars_fi = load ptr, ptr %p_fars_fi, align 8
  %p_fars_fc = getelementptr inbounds %AstNode, ptr %fa_rset, i32 0, i32 9
  %fars_fc = load i64, ptr %p_fars_fc, align 8
  %p_fanv_rs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv_rs = load i32, ptr %p_fanv_rs, align 4
  %fanv_rs64 = sext i32 %fanv_rs to i64
  %fars_lo = alloca i64, align 8
  %fars_hi = alloca i64, align 8
  br label %fa_rs_fl
fa_rs_fl:
  %frfi = phi i64 [ 0, %fa_rs_init ], [ %nfrfi, %fa_rs_fn ]
  %frfd = icmp sge i64 %frfi, %fars_fc
  br i1 %frfd, label %recurse_ch, label %fa_rs_fs
fa_rs_fs:
  %frf_ep = getelementptr inbounds ptr, ptr %fars_fi, i64 %frfi
  %frf_en = load ptr, ptr %frf_ep, align 8
  %frf_sp = getelementptr inbounds %AstNode, ptr %frf_en, i32 0, i32 1
  %frf_sym = load i32, ptr %frf_sp, align 4
  %frf_dp = getelementptr inbounds %AstNode, ptr %frf_en, i32 0, i32 5
  %frf_dom = load ptr, ptr %frf_dp, align 8
  %frf_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %frf_dom, ptr %fars_lo, ptr %fars_hi, i32 0)
  %frf_de = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %frf_db = icmp ne i32 %frf_dok, 0
  br i1 %frf_db, label %fa_rs_sl0, label %fa_rs_noncontig
fa_rs_noncontig:
  %frf_cp32 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %frf_cp32, align 4
  %frf_tk32 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %frf_tk32, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %frf_dom, i32 128, i32 0)
  %frf_ncnt32 = load i32, ptr %frf_cp32, align 4
  %frf_ncnt = sext i32 %frf_ncnt32 to i64
  %frf_nok = icmp sgt i64 %frf_ncnt, 0
  br i1 %frf_nok, label %fa_rs_nc_mm, label %fa_rs_fn
fa_rs_nc_mm:
  %frf_ep0 = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2048
  %frf_v0 = load i64, ptr %frf_ep0, align 8
  %frf_last = add i64 2047, %frf_ncnt
  %frf_ep1 = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %frf_last
  %frf_v1 = load i64, ptr %frf_ep1, align 8
  store i64 %frf_v0, ptr %fars_lo, align 8
  store i64 %frf_v1, ptr %fars_hi, align 8
  br label %fa_rs_sl0
fa_rs_sl0:
  %frf_de_fin = phi i32 [ %frf_de, %fa_rs_fs ], [ 1, %fa_rs_nc_mm ]
  %frf_lv = load i64, ptr %fars_lo, align 8
  %frf_hv = load i64, ptr %fars_hi, align 8
  br label %fa_rs_sl
fa_rs_sl:
  %frsi = phi i64 [ 0, %fa_rs_sl0 ], [ %nfrsi, %fa_rs_sn ]
  %frsd = icmp sge i64 %frsi, %fanv_rs64
  br i1 %frsd, label %fa_rs_fn, label %fa_rs_ss
fa_rs_ss:
  %frs_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %frsi
  %frs_v = load i32, ptr %frs_vp, align 4
  %frs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %frsi
  %frs_r = load i32, ptr %frs_rp, align 4
  %frs_m1 = icmp eq i32 %frs_v, %vs
  %frs_m2 = icmp eq i32 %frs_r, %frf_sym
  %frs_m = and i1 %frs_m1, %frs_m2
  br i1 %frs_m, label %fa_rs_hit, label %fa_rs_sn
fa_rs_hit:
  %frsi32 = trunc i64 %frsi to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %frsi32, i64 %frf_lv, i64 %frf_hv)
  %frf_is_e = icmp ne i32 %frf_de_fin, 0
  br i1 %frf_is_e, label %fa_rs_me, label %fa_rs_sn
fa_rs_me:
  %frs_ep = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %frsi
  store i32 1, ptr %frs_ep, align 4
  br label %fa_rs_sn
fa_rs_sn:
  %nfrsi = add i64 %frsi, 1
  br label %fa_rs_sl
fa_rs_fn:
  %nfrfi = add i64 %frfi, 1
  br label %fa_rs_fl
fa_upd_rng0:
  %fa_rlo = load i64, ptr %fa_rlo_p, align 8
  %fa_rhi = load i64, ptr %fa_rhi_p, align 8
  %p_fanv_r = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv_r = load i32, ptr %p_fanv_r, align 4
  %fanv_r64 = sext i32 %fanv_r to i64
  br label %fa_ur_l
fa_ur_l:
  %furi = phi i64 [ 0, %fa_upd_rng0 ], [ %nfuri, %fa_ur_n ]
  %furd = icmp sge i64 %furi, %fanv_r64
  br i1 %furd, label %recurse_ch, label %fa_ur_s
fa_ur_s:
  %fur_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %furi
  %fur_v = load i32, ptr %fur_vp, align 4
  %fur_m = icmp eq i32 %fur_v, %vs
  br i1 %fur_m, label %fa_ur_hit, label %fa_ur_n
fa_ur_hit:
  %furi32 = trunc i64 %furi to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %furi32, i64 %fa_rlo, i64 %fa_rhi)
  br label %fa_ur_n
fa_ur_n:
  %nfuri = add i64 %furi, 1
  br label %fa_ur_l
chk_fa_in5:
  %p_fa_uo = getelementptr inbounds %AstNode, ptr %fa_c1, i32 0, i32 1
  %fa_uo = load i32, ptr %p_fa_uo, align 4
  %fa_is_sub = icmp eq i32 %fa_uo, 3
  br i1 %fa_is_sub, label %fa_mark_sub, label %recurse_ch
fa_mark_sub:
  %p_fa_sub = getelementptr inbounds %AstNode, ptr %fa_c1, i32 0, i32 5
  %fa_sub = load ptr, ptr %p_fa_sub, align 8
  %p_fanv_s = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv_s = load i32, ptr %p_fanv_s, align 4
  %fanv_s64 = sext i32 %fanv_s to i64
  br label %fa_ms_l
fa_ms_l:
  %fmsi = phi i64 [ 0, %fa_mark_sub ], [ %nfmsi, %fa_ms_n ]
  %fmsd = icmp sge i64 %fmsi, %fanv_s64
  br i1 %fmsd, label %recurse_ch, label %fa_ms_s
fa_ms_s:
  %fms_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fmsi
  %fms_v = load i32, ptr %fms_vp, align 4
  %fms_m = icmp eq i32 %fms_v, %vs
  br i1 %fms_m, label %fa_ms_hit, label %fa_ms_n
fa_ms_hit:
  %fms_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fmsi
  store i32 1, ptr %fms_isp, align 4
  %fms_hsp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %fmsi
  store i32 1, ptr %fms_hsp, align 4
  %fmsi32 = trunc i64 %fmsi to i32
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fa_sub, i32 %fmsi32, i32 0)
  br label %fa_ms_n
fa_ms_n:
  %nfmsi = add i64 %fmsi, 1
  br label %fa_ms_l
chk_set_assign:
  ; Check v = set_expr / v' = set_expr / v \subseteq S
  br i1 %is_set_chk, label %chk_sa2, label %chk_sub_in
chk_sa2:
  %r_se = call i1 @gm_is_set_expr(ptr %ctx, ptr %r, i32 0)
  %do_sa = or i1 %is_sub, %r_se
  br i1 %do_sa, label %mark_set_v, label %chk_bool_asgn
chk_bool_asgn:
  br i1 %is_eq, label %chk_ba2, label %recurse_ch
chk_ba2:
  call void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vs, ptr %r, i32 0)
  %rk_ba = load i32, ptr %r, align 4
  %r_is_bool = icmp eq i32 %rk_ba, 2
  br i1 %r_is_bool, label %mark_bool_v, label %recurse_ch
mark_bool_v:
  %vi64_b = sext i32 %vidx to i64
  %ibp_v = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_bool, i64 0, i64 %vi64_b
  store i32 1, ptr %ibp_v, align 4
  call void @gm_update_var_rng(ptr %ctx, i32 %vidx, i64 0, i64 1)
  br label %recurse_ch
mark_set_v:
  %vi64_s = sext i32 %vidx to i64
  %isp_v = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64_s
  store i32 1, ptr %isp_v, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %r, i32 %vidx, i32 0)
  br label %recurse_ch
chk_sub_in:
  ; Check v \in SUBSET S
  br i1 %is_in, label %chk_sub_in2, label %recurse_ch
chk_sub_in2:
  %rk_sub = load i32, ptr %r, align 4
  %r_is_un = icmp eq i32 %rk_sub, 10
  br i1 %r_is_un, label %chk_sub_in3, label %chk_sos_in
chk_sos_in:
  %r_sos = call ptr @gm_resolve_const_sos(ptr %ctx, ptr %r)
  %r_hsos = icmp ne ptr %r_sos, null
  br i1 %r_hsos, label %mark_sos_v, label %chk_smsos_in
chk_smsos_in:
  %r_smsos = call ptr @gm_resolve_set_map_sos(ptr %ctx, ptr %r, i32 0)
  %r_hsmsos = icmp ne ptr %r_smsos, null
  br i1 %r_hsmsos, label %mark_smsos_v, label %fold_dd2
mark_smsos_v:
  %vi64_sms = sext i32 %vidx to i64
  %isp_sms = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64_sms
  store i32 1, ptr %isp_sms, align 4
  %p_smse = getelementptr inbounds %AstNode, ptr %r_smsos, i32 0, i32 5
  %smse = load ptr, ptr %p_smse, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %smse, i32 %vidx, i32 0)
  br label %recurse_ch
mark_sos_v:
  %vi64_sos = sext i32 %vidx to i64
  %isp_sos = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64_sos
  store i32 1, ptr %isp_sos, align 4
  %p_sosi_sc = getelementptr inbounds %AstNode, ptr %r_sos, i32 0, i32 8
  %sosi_sc = load ptr, ptr %p_sosi_sc, align 8
  %p_sosc_sc = getelementptr inbounds %AstNode, ptr %r_sos, i32 0, i32 9
  %sosc_sc = load i64, ptr %p_sosc_sc, align 8
  br label %msos_l
msos_l:
  %msosi = phi i64 [ 0, %mark_sos_v ], [ %nmsosi, %msos_s ]
  %msosd = icmp sge i64 %msosi, %sosc_sc
  br i1 %msosd, label %recurse_ch, label %msos_s
msos_s:
  %msos_ep = getelementptr inbounds ptr, ptr %sosi_sc, i64 %msosi
  %msos_en = load ptr, ptr %msos_ep, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %msos_en, i32 %vidx, i32 0)
  %nmsosi = add i64 %msosi, 1
  br label %msos_l
chk_sub_in3:
  %p_ruo = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 1
  %ruo = load i32, ptr %p_ruo, align 4
  %is_usub = icmp eq i32 %ruo, 3
  br i1 %is_usub, label %mark_subset_v, label %fold_dd2
mark_subset_v:
  %vi64_sub = sext i32 %vidx to i64
  %isp_sub = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64_sub
  store i32 1, ptr %isp_sub, align 4
  %hsp_sub = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %vi64_sub
  store i32 1, ptr %hsp_sub, align 4
  %p_sub_c0 = getelementptr inbounds %AstNode, ptr %r, i32 0, i32 5
  %sub_c0 = load ptr, ptr %p_sub_c0, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %sub_c0, i32 %vidx, i32 0)
  br label %recurse_ch
fold_dd2:
  %lo_p = alloca i64, align 8
  %hi_p = alloca i64, align 8
  %r_dom = call i32 @gm_resolve_dom(ptr %ctx, ptr %r, ptr %lo_p, ptr %hi_p, i32 0)
  %ok_ddb = icmp ne i32 %r_dom, 0
  br i1 %ok_ddb, label %save_dd, label %mark_in_dyn
mark_in_dyn:
  %vi64_d = sext i32 %vidx to i64
  %dp_in = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_dyn, i64 0, i64 %vi64_d
  store i32 1, ptr %dp_in, align 4
  br label %recurse_ch
save_dd:
  %lo_v = load i64, ptr %lo_p, align 8
  %hi_v = load i64, ptr %hi_p, align 8
  call void @gm_update_var_rng(ptr %ctx, i32 %vidx, i64 %lo_v, i64 %hi_v)
  %dd_de = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %dd_ise = icmp ne i32 %dd_de, 0
  br i1 %dd_ise, label %save_dd_me, label %recurse_ch
save_dd_me:
  %dd_vi64 = sext i32 %vidx to i64
  %dd_ep = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %dd_vi64
  store i32 1, ptr %dd_ep, align 4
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
  %k_let_s = icmp eq i32 %k, 17
  %k_12 = or i1 %k_has_ptrs, %k_or
  %k_123 = or i1 %k_12, %k_let_s
  %run_it = and i1 %do_it, %k_123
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

; Track constant-only scalar assignments to infer sound tight spans (e.g. unchanged x = 0 -> span 1, enum modes -> exact span)
define internal void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vsym, ptr %rhs, i32 %depth) {
entry:
  %n0 = icmp eq ptr %rhs, null
  %d0 = icmp sgt i32 %depth, 6
  %badv = icmp slt i32 %vidx, 0
  %badv2 = icmp sge i32 %vidx, 128
  %s1 = or i1 %n0, %d0
  %s2 = or i1 %badv, %badv2
  %stop = or i1 %s1, %s2
  br i1 %stop, label %done, label %sw
sw:
  %vi64 = sext i32 %vidx to i64
  %k = load i32, ptr %rhs, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %chk_stut, label %chk_if
chk_stut:
  %ps = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %is_self = icmp eq i32 %sym, %vsym
  br i1 %is_self, label %done, label %chk_id_const
chk_id_const:
  %icv_p = alloca i64, align 8
  %ifc = call i32 @gm_find_const(ptr %ctx, i32 %sym, ptr %icv_p)
  %ihfc = icmp ne i32 %ifc, 0
  br i1 %ihfc, label %upd_id_c, label %chk_id_enum
upd_id_c:
  %icv = load i64, ptr %icv_p, align 8
  br label %upd_do
chk_id_enum:
  %ife = call i64 @gm_find_enum(ptr %ctx, i32 %sym)
  %ihfe = icmp sge i64 %ife, 0
  br i1 %ihfe, label %upd_id_e, label %try_erng
upd_id_e:
  %ide_ep = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %vi64
  store i32 1, ptr %ide_ep, align 4
  br label %upd_do
chk_if:
  %is_if = icmp eq i32 %k, 14
  br i1 %is_if, label %do_if, label %chk_case
do_if:
  %pt = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 6
  %tn = load ptr, ptr %pt, align 8
  %pe = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 7
  %en = load ptr, ptr %pe, align 8
  %nd = add i32 %depth, 1
  call void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vsym, ptr %tn, i32 %nd)
  call void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vsym, ptr %en, i32 %nd)
  ret void
chk_case:
  %is_case = icmp eq i32 %k, 15
  br i1 %is_case, label %do_case, label %try_fold
do_case:
  %pit = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %ndc = add i32 %depth, 1
  br label %cl
cl:
  %ci = phi i64 [ 0, %do_case ], [ %nci, %cs ]
  %cd = icmp sge i64 %ci, %cnt
  br i1 %cd, label %c_oth, label %cs
cs:
  %ap = getelementptr inbounds ptr, ptr %it, i64 %ci
  %arm = load ptr, ptr %ap, align 8
  %pb = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ab = load ptr, ptr %pb, align 8
  call void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vsym, ptr %ab, i32 %ndc)
  %nci = add i64 %ci, 1
  br label %cl
c_oth:
  %po = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 5
  %oth = load ptr, ptr %po, align 8
  %ho = icmp ne ptr %oth, null
  br i1 %ho, label %c_oth2, label %done
c_oth2:
  call void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vsym, ptr %oth, i32 %ndc)
  ret void
try_fold:
  %is_rl_tc = icmp eq i32 %k, 30
  br i1 %is_rl_tc, label %tc_rec_lit, label %try_fold_go
tc_rec_lit:
  %tc_rfp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %vi64
  %tc_rfs = load i32, ptr %tc_rfp, align 4
  %tc_hrf = icmp ne i32 %tc_rfs, 0
  br i1 %tc_hrf, label %tc_rl_scan, label %done
tc_rl_scan:
  %tc_ritp = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %tc_rit = load ptr, ptr %tc_ritp, align 8
  %tc_rcnp = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %tc_rcn = load i64, ptr %tc_rcnp, align 8
  br label %tc_rl_l
tc_rl_l:
  %tc_ri = phi i64 [ 0, %tc_rl_scan ], [ %ntc_ri, %tc_rl_n ]
  %tc_rd = icmp sge i64 %tc_ri, %tc_rcn
  br i1 %tc_rd, label %done, label %tc_rl_s
tc_rl_s:
  %tc_rep = getelementptr inbounds ptr, ptr %tc_rit, i64 %tc_ri
  %tc_ren = load ptr, ptr %tc_rep, align 8
  %tc_fsp = getelementptr inbounds %AstNode, ptr %tc_ren, i32 0, i32 1
  %tc_fs = load i32, ptr %tc_fsp, align 4
  %tc_fm = icmp eq i32 %tc_fs, %tc_rfs
  br i1 %tc_fm, label %tc_rl_hit, label %tc_rl_n
tc_rl_hit:
  %tc_fvp = getelementptr inbounds %AstNode, ptr %tc_ren, i32 0, i32 5
  %tc_fv = load ptr, ptr %tc_fvp, align 8
  %tc_nd = add i32 %depth, 1
  call void @gm_track_const_rhs(ptr %ctx, i32 %vidx, i32 %vsym, ptr %tc_fv, i32 %tc_nd)
  ret void
tc_rl_n:
  %ntc_ri = add i64 %tc_ri, 1
  br label %tc_rl_l
try_fold_go:
  %fv_p = alloca i64, align 8
  %fok = call i32 @gm_fold_elem(ptr %ctx, ptr %rhs, ptr %fv_p)
  %fb = icmp ne i32 %fok, 0
  br i1 %fb, label %upd_c, label %try_erng
try_erng:
  %sp_p2 = load i32, ptr @g_gpu_scan_pass, align 4
  %is_p2 = icmp ne i32 %sp_p2, 0
  br i1 %is_p2, label %try_erng2, label %mark_dyn
try_erng2:
  %elo_p = alloca i64, align 8
  %ehi_p = alloca i64, align 8
  %eok = call i32 @gm_expr_range(ptr %ctx, ptr %rhs, ptr %elo_p, ptr %ehi_p)
  %eb = icmp ne i32 %eok, 0
  br i1 %eb, label %upd_rng, label %mark_dyn
upd_rng:
  %elo_v = load i64, ptr %elo_p, align 8
  %ehi_v = load i64, ptr %ehi_p, align 8
  br label %upd_do
upd_c:
  %fv = load i64, ptr %fv_p, align 8
  %uc_fe = load i32, ptr @g_gpu_last_fold_is_enum, align 4
  %uc_ise = icmp ne i32 %uc_fe, 0
  br i1 %uc_ise, label %upd_c_me, label %upd_do
upd_c_me:
  %uc_ep = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %vi64
  store i32 1, ptr %uc_ep, align 4
  br label %upd_do
upd_do:
  %u_lo = phi i64 [ %fv, %upd_c ], [ %fv, %upd_c_me ], [ %elo_v, %upd_rng ], [ %icv, %upd_id_c ], [ %ife, %upd_id_e ]
  %u_hi = phi i64 [ %fv, %upd_c ], [ %fv, %upd_c_me ], [ %ehi_v, %upd_rng ], [ %icv, %upd_id_c ], [ %ife, %upd_id_e ]
  %hcp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_c, i64 0, i64 %vi64
  %hc = load i32, ptr %hcp, align 4
  %mn_p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmin, i64 0, i64 %vi64
  %mx_p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmax, i64 0, i64 %vi64
  %had = icmp ne i32 %hc, 0
  br i1 %had, label %upd_merge, label %upd_init
upd_init:
  store i64 %u_lo, ptr %mn_p, align 8
  store i64 %u_hi, ptr %mx_p, align 8
  store i32 1, ptr %hcp, align 4
  ret void
upd_merge:
  %old_mn = load i64, ptr %mn_p, align 8
  %old_mx = load i64, ptr %mx_p, align 8
  %lt = icmp slt i64 %u_lo, %old_mn
  %gt = icmp sgt i64 %u_hi, %old_mx
  %new_mn = select i1 %lt, i64 %u_lo, i64 %old_mn
  %new_mx = select i1 %gt, i64 %u_hi, i64 %old_mx
  store i64 %new_mn, ptr %mn_p, align 8
  store i64 %new_mx, ptr %mx_p, align 8
  ret void
mark_dyn:
  %dp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_dyn, i64 0, i64 %vi64
  store i32 1, ptr %dp, align 4
  ret void
done:
  ret void
}

; Track constant/bounded-RHS assignments across all slots of a multi-slot function variable (f = [i \in D |-> body], f' = [f EXCEPT ![i] = val]).
define internal void @gm_track_func_rhs(ptr %ctx, i32 %vsym, ptr %rhs) {
entry:
  %n0 = icmp eq ptr %rhs, null
  br i1 %n0, label %done, label %chk_ms
chk_ms:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %rk = load i32, ptr %rhs, align 4
  ; Ignore pure stutter f' = f
  %is_id = icmp eq i32 %rk, 4
  br i1 %is_id, label %chk_stut, label %loop_init
chk_stut:
  %ps = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %rs = load i32, ptr %ps, align 4
  %is_self = icmp eq i32 %rs, %vsym
  br i1 %is_self, label %done, label %loop_init
loop_init:
  br label %sl_l
sl_l:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %sl_n ]
  %d = icmp sge i64 %i, %nv64
  br i1 %d, label %done, label %sl_s
sl_s:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %v = load i32, ptr %vp, align 4
  %m = icmp eq i32 %v, %vsym
  br i1 %m, label %sl_hit, label %sl_n
sl_hit:
  %i32 = trunc i64 %i to i32
  %is_fdef = icmp eq i32 %rk, 34
  br i1 %is_fdef, label %do_fdef, label %chk_exc
do_fdef:
  %pb = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 5
  %body = load ptr, ptr %pb, align 8
  %fd_is_set = call i1 @gm_is_set_expr(ptr %ctx, ptr %body, i32 0)
  %p_fbi = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %fbi = load ptr, ptr %p_fbi, align 8
  %p_fbc = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %fbc = load i64, ptr %p_fbc, align 8
  %fb_1 = icmp eq i64 %fbc, 1
  br i1 %fb_1, label %do_fdef_bnd, label %do_fdef_plain
do_fdef_bnd:
  %fb0 = load ptr, ptr %fbi, align 8
  %p_fbs = getelementptr inbounds %AstNode, ptr %fb0, i32 0, i32 1
  %fbs = load i32, ptr %p_fbs, align 4
  %p_fbd = getelementptr inbounds %AstNode, ptr %fb0, i32 0, i32 5
  %fbd = load ptr, ptr %p_fbd, align 8
  %fdlo_p = alloca i64, align 8
  %fdhi_p = alloca i64, align 8
  %fd_rd = call i32 @gm_resolve_dom(ptr %ctx, ptr %fbd, ptr %fdlo_p, ptr %fdhi_p, i32 0)
  %fd_b = icmp ne i32 %fd_rd, 0
  br i1 %fd_b, label %do_fdef_rng, label %do_fdef_plain
do_fdef_rng:
  %fdlo = load i64, ptr %fdlo_p, align 8
  %fdhi = load i64, ptr %fdhi_p, align 8
  %fdd = sub i64 %fdhi, %fdlo
  %fd_ok1 = icmp sge i64 %fdd, 0
  %fd_ok2 = icmp sle i64 %fdd, 15
  %p_fdnc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %fdnc = load i32, ptr %p_fdnc, align 4
  %fd_ok3 = icmp slt i32 %fdnc, 32
  %fd_oka = and i1 %fd_ok1, %fd_ok2
  %fd_ok = and i1 %fd_oka, %fd_ok3
  br i1 %fd_ok, label %do_fdef_l0, label %do_fdef_plain
do_fdef_l0:
  %fdnc64 = sext i32 %fdnc to i64
  %fdnc1 = add i32 %fdnc, 1
  br label %do_fdef_l
do_fdef_l:
  %fdv = phi i64 [ %fdlo, %do_fdef_l0 ], [ %nfdv, %do_fdef_s_next ]
  %fd_done = icmp sgt i64 %fdv, %fdhi
  br i1 %fd_done, label %sl_n, label %do_fdef_s
do_fdef_s:
  %fd_csp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %fdnc64
  %fd_cvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %fdnc64
  store i32 %fbs, ptr %fd_csp, align 4
  store i64 %fdv, ptr %fd_cvp, align 8
  store i32 %fdnc1, ptr %p_fdnc, align 4
  br i1 %fd_is_set, label %do_fdef_s_set, label %do_fdef_s_sc
do_fdef_s_set:
  %fd_isp1 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %i
  store i32 1, ptr %fd_isp1, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %body, i32 %i32, i32 0)
  br label %do_fdef_s_next
do_fdef_s_sc:
  %body_k_tr = load i32, ptr %body, align 4
  %body_is_fd = icmp eq i32 %body_k_tr, 34
  br i1 %body_is_fd, label %do_fdef_s_2d, label %do_fdef_s_1d
do_fdef_s_2d:
  %p_ibody = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 5
  %ibody = load ptr, ptr %p_ibody, align 8
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %ibody, i32 0)
  br label %do_fdef_s_next
do_fdef_s_1d:
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %body, i32 0)
  br label %do_fdef_s_next
do_fdef_s_next:
  store i32 %fdnc, ptr %p_fdnc, align 4
  %nfdv = add i64 %fdv, 1
  br label %do_fdef_l
do_fdef_plain:
  br i1 %fd_is_set, label %do_fdef_p_set, label %do_fdef_p_sc
do_fdef_p_set:
  %fd_isp2 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %i
  store i32 1, ptr %fd_isp2, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %body, i32 %i32, i32 0)
  br label %sl_n
do_fdef_p_sc:
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %body, i32 0)
  br label %sl_n
chk_exc:
  %is_exc = icmp eq i32 %rk, 37
  br i1 %is_exc, label %do_exc, label %chk_if_fn
chk_if_fn:
  %is_if_fn = icmp eq i32 %rk, 14
  br i1 %is_if_fn, label %do_if_fn, label %chk_rec_fn
chk_rec_fn:
  %is_rec_fn = icmp eq i32 %rk, 30
  br i1 %is_rec_fn, label %do_rec_fn, label %chk_seq_fn
chk_seq_fn:
  ; Bounded sequence ops: Append(q, v), Tail(q), <<>>
  %is_seq_call = icmp eq i32 %rk, 40
  br i1 %is_seq_call, label %do_seq_call_tr, label %chk_seq_tup
chk_seq_tup:
  %is_seq_tup = icmp eq i32 %rk, 26
  br i1 %is_seq_tup, label %do_seq_tup_tr, label %do_dyn
do_seq_tup_tr:
  %st_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %st_fs = load i32, ptr %st_fp, align 4
  %st_is_len = icmp eq i32 %st_fs, -100
  br i1 %st_is_len, label %sl_n, label %do_seq_tup_chk
do_seq_tup_chk:
  %st_pcn = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %st_cn = load i64, ptr %st_pcn, align 8
  %st_is0 = icmp eq i64 %st_cn, 0
  br i1 %st_is0, label %do_seq_z0, label %do_tup_el_tr
do_tup_el_tr:
  %st_pit = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %st_it = load ptr, ptr %st_pit, align 8
  %st_neg = sub i32 0, %st_fs
  %st_k32 = sub i32 %st_neg, 1
  %st_k64 = sext i32 %st_k32 to i64
  %st_d2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %i
  %st_d2l = load i64, ptr %st_d2p, align 8
  %st_is2d = icmp sgt i64 %st_d2l, 0
  br i1 %st_is2d, label %do_tup_el_2d, label %do_tup_el_1d
do_tup_el_2d:
  %st_oi = sdiv i64 %st_k64, %st_d2l
  %st_ij = srem i64 %st_k64, %st_d2l
  %st_ok1 = icmp slt i64 %st_oi, %st_cn
  br i1 %st_ok1, label %do_tup_el_2d2, label %do_dyn
do_tup_el_2d2:
  %st_op = getelementptr inbounds ptr, ptr %st_it, i64 %st_oi
  %st_on = load ptr, ptr %st_op, align 8
  %st_ok2 = load i32, ptr %st_on, align 4
  %st_otp = icmp eq i32 %st_ok2, 26
  br i1 %st_otp, label %do_tup_el_2d3, label %do_dyn
do_tup_el_2d3:
  %st_pi2 = getelementptr inbounds %AstNode, ptr %st_on, i32 0, i32 8
  %st_i2 = load ptr, ptr %st_pi2, align 8
  %st_pc2 = getelementptr inbounds %AstNode, ptr %st_on, i32 0, i32 9
  %st_c2 = load i64, ptr %st_pc2, align 8
  %st_ok3 = icmp slt i64 %st_ij, %st_c2
  br i1 %st_ok3, label %do_tup_el_2d4, label %do_dyn
do_tup_el_2d4:
  %st_ep2 = getelementptr inbounds ptr, ptr %st_i2, i64 %st_ij
  %st_en2 = load ptr, ptr %st_ep2, align 8
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %st_en2, i32 0)
  br label %sl_n
do_tup_el_1d:
  %st_1ok = icmp slt i64 %st_k64, %st_cn
  br i1 %st_1ok, label %do_tup_el_1d2, label %do_seq_z0
do_tup_el_1d2:
  %st_ep1 = getelementptr inbounds ptr, ptr %st_it, i64 %st_k64
  %st_en1 = load ptr, ptr %st_ep1, align 8
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %st_en1, i32 0)
  br label %sl_n
do_seq_z0:
  %st_hp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_c, i64 0, i64 %i
  %st_hv = load i32, ptr %st_hp, align 4
  %st_mnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmin, i64 0, i64 %i
  %st_mxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmax, i64 0, i64 %i
  %st_had = icmp ne i32 %st_hv, 0
  br i1 %st_had, label %do_seq_z0_m, label %do_seq_z0_i
do_seq_z0_i:
  store i64 0, ptr %st_mnp, align 8
  store i64 0, ptr %st_mxp, align 8
  store i32 1, ptr %st_hp, align 4
  br label %sl_n
do_seq_z0_m:
  %st_omn = load i64, ptr %st_mnp, align 8
  %st_omx = load i64, ptr %st_mxp, align 8
  %st_lt = icmp slt i64 0, %st_omn
  %st_gt = icmp sgt i64 0, %st_omx
  %st_nmn = select i1 %st_lt, i64 0, i64 %st_omn
  %st_nmx = select i1 %st_gt, i64 0, i64 %st_omx
  store i64 %st_nmn, ptr %st_mnp, align 8
  store i64 %st_nmx, ptr %st_mxp, align 8
  br label %sl_n
do_seq_call_tr:
  %sc_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %sc_fs = load i32, ptr %sc_fp, align 4
  %sc_is_len = icmp eq i32 %sc_fs, -100
  br i1 %sc_is_len, label %sl_n, label %do_seq_call_tr2
do_seq_call_tr2:
  %sc_ps = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %sc_sym = load i32, ptr %sc_ps, align 4
  %sc_app_s = call i32 @intern_str(ptr @.g_append_s, i64 6)
  %sc_is_app = icmp eq i32 %sc_sym, %sc_app_s
  br i1 %sc_is_app, label %do_seq_app_tr, label %do_seq_chk_tail
do_seq_app_tr:
  %sc_pcn = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %sc_cn = load i64, ptr %sc_pcn, align 8
  %sc_is2 = icmp eq i64 %sc_cn, 2
  br i1 %sc_is2, label %do_seq_app_tr2, label %do_dyn
do_seq_app_tr2:
  %sc_pit = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %sc_it = load ptr, ptr %sc_pit, align 8
  %sc_a1p = getelementptr inbounds ptr, ptr %sc_it, i64 1
  %sc_a1 = load ptr, ptr %sc_a1p, align 8
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %sc_a1, i32 0)
  br label %sl_n
do_seq_chk_tail:
  %sc_tl_s = call i32 @intern_str(ptr @.g_tail_s, i64 4)
  %sc_is_tl = icmp eq i32 %sc_sym, %sc_tl_s
  br i1 %sc_is_tl, label %do_seq_z0, label %do_dyn
do_rec_fn:
  %rf_pit = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %rf_it = load ptr, ptr %rf_pit, align 8
  %rf_pcnt = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %rf_cnt = load i64, ptr %rf_pcnt, align 8
  br label %rf_l
rf_l:
  %rfi = phi i64 [ 0, %do_rec_fn ], [ %nrfi, %rf_n ]
  %rfd = icmp sge i64 %rfi, %rf_cnt
  br i1 %rfd, label %done, label %rf_s
rf_s:
  %rfp = getelementptr inbounds ptr, ptr %rf_it, i64 %rfi
  %rfn = load ptr, ptr %rfp, align 8
  %rf_ps = getelementptr inbounds %AstNode, ptr %rfn, i32 0, i32 1
  %rf_fs = load i32, ptr %rf_ps, align 4
  %rf_pv = getelementptr inbounds %AstNode, ptr %rfn, i32 0, i32 5
  %rf_v = load ptr, ptr %rf_pv, align 8
  %rf_sl = call i32 @gm_find_slot(ptr %ctx, i32 %vsym, i32 %rf_fs)
  %rf_ok = icmp sge i32 %rf_sl, 0
  br i1 %rf_ok, label %rf_tr, label %rf_n
rf_tr:
  call void @gm_track_const_rhs(ptr %ctx, i32 %rf_sl, i32 %vsym, ptr %rf_v, i32 0)
  br label %rf_n
rf_n:
  %nrfi = add i64 %rfi, 1
  br label %rf_l
do_if_fn:
  %p_ift_fn = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 6
  %ift_fn = load ptr, ptr %p_ift_fn, align 8
  %p_ife_fn = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 7
  %ife_fn = load ptr, ptr %p_ife_fn, align 8
  call void @gm_track_func_rhs(ptr %ctx, i32 %vsym, ptr %ift_fn)
  call void @gm_track_func_rhs(ptr %ctx, i32 %vsym, ptr %ife_fn)
  ret void
do_exc:
  %p_ex_b = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 5
  %ex_b = load ptr, ptr %p_ex_b, align 8
  %ex_b_nn = icmp ne ptr %ex_b, null
  br i1 %ex_b_nn, label %do_exc_cb, label %do_exc_go
do_exc_cb:
  %ex_bk = load i32, ptr %ex_b, align 4
  %ex_b_ex = icmp eq i32 %ex_bk, 37
  br i1 %ex_b_ex, label %do_exc_rec, label %do_exc_go
do_exc_rec:
  call void @gm_track_func_rhs(ptr %ctx, i32 %vsym, ptr %ex_b)
  br label %do_exc_go
do_exc_go:
  %pit = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  br label %ex_l
ex_l:
  %ei = phi i64 [ 0, %do_exc_go ], [ %nei, %ex_s_next ]
  %ed = icmp sge i64 %ei, %cnt
  br i1 %ed, label %sl_n, label %ex_s
ex_s:
  %up = getelementptr inbounds ptr, ptr %it, i64 %ei
  %un = load ptr, ptr %up, align 8
  %ex_fp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %ex_fs0 = load i32, ptr %ex_fp0, align 4
  %ex_is_rec = icmp sgt i32 %ex_fs0, 0
  br i1 %ex_is_rec, label %ex_s_chk_fld, label %ex_s_go
ex_s_chk_fld:
  %ex_pp_p = getelementptr inbounds %AstNode, ptr %un, i32 0, i32 8
  %ex_pp = load ptr, ptr %ex_pp_p, align 8
  %ex_pc_p = getelementptr inbounds %AstNode, ptr %un, i32 0, i32 9
  %ex_pc = load i64, ptr %ex_pc_p, align 8
  %ex_pc1 = icmp eq i64 %ex_pc, 1
  br i1 %ex_pc1, label %ex_s_cf2, label %ex_s_go
ex_s_cf2:
  %ex_p0 = load ptr, ptr %ex_pp, align 8
  %ex_p0k = load i32, ptr %ex_p0, align 4
  %ex_p0f1 = icmp eq i32 %ex_p0k, 32
  %ex_p0f2 = icmp eq i32 %ex_p0k, 3
  %ex_p0f = or i1 %ex_p0f1, %ex_p0f2
  br i1 %ex_p0f, label %ex_s_cf3, label %ex_s_go
ex_s_cf3:
  %ex_p0sp = getelementptr inbounds %AstNode, ptr %ex_p0, i32 0, i32 1
  %ex_p0s = load i32, ptr %ex_p0sp, align 4
  %ex_fm = icmp eq i32 %ex_p0s, %ex_fs0
  br i1 %ex_fm, label %ex_s_go, label %ex_s_next
ex_s_go:
  %p_uv = getelementptr inbounds %AstNode, ptr %un, i32 0, i32 5
  %uv = load ptr, ptr %p_uv, align 8
  %ex_isp0 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %i
  %ex_isv0 = load i32, ptr %ex_isp0, align 4
  %ex_alr_set = icmp ne i32 %ex_isv0, 0
  %ex_uv_set = call i1 @gm_is_set_expr(ptr %ctx, ptr %uv, i32 0)
  %ex_do_set = or i1 %ex_alr_set, %ex_uv_set
  br i1 %ex_do_set, label %ex_s_set, label %ex_s_sc
ex_s_set:
  store i32 1, ptr %ex_isp0, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %uv, i32 %i32, i32 0)
  br label %ex_s_next
ex_s_sc:
  call void @gm_track_const_rhs(ptr %ctx, i32 %i32, i32 %vsym, ptr %uv, i32 0)
  br label %ex_s_next
ex_s_next:
  %nei = add i64 %ei, 1
  br label %ex_l
do_dyn:
  %dp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_dyn, i64 0, i64 %i
  store i32 1, ptr %dp, align 4
  br label %sl_n
sl_n:
  %ni = add i64 %i, 1
  br label %sl_l
done:
  ret void
}

; Helper: merge [lo..hi] into g_gpu_slot_gmin/gmax[vidx] and mark g_gpu_slot_ghas[vidx] = 1
define internal void @gm_guard_merge(i32 %vidx, i64 %lo, i64 %hi) {
entry:
  %vi64 = sext i32 %vidx to i64
  %hp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_ghas, i64 0, i64 %vi64
  %hv = load i32, ptr %hp, align 4
  %mnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_gmin, i64 0, i64 %vi64
  %mxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_gmax, i64 0, i64 %vi64
  %had = icmp ne i32 %hv, 0
  br i1 %had, label %merge, label %init
init:
  store i64 %lo, ptr %mnp, align 8
  store i64 %hi, ptr %mxp, align 8
  store i32 1, ptr %hp, align 4
  ret void
merge:
  %omn = load i64, ptr %mnp, align 8
  %omx = load i64, ptr %mxp, align 8
  %lt = icmp slt i64 %lo, %omn
  %gt = icmp sgt i64 %hi, %omx
  %nmn = select i1 %lt, i64 %lo, i64 %omn
  %nmx = select i1 %gt, i64 %hi, i64 %omx
  store i64 %nmn, ptr %mnp, align 8
  store i64 %nmx, ptr %mxp, align 8
  ret void
}

; Flatten a conjunction into up to 32 conjuncts in %arr (updating *%cnt_p)
define internal void @gm_flatten_and(ptr %ctx, ptr %node, ptr %arr, ptr %cnt_p, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %c0 = load i64, ptr %cnt_p, align 8
  %full = icmp sge i64 %c0, 32
  %s1 = or i1 %n0, %d0
  %stop = or i1 %s1, %full
  br i1 %stop, label %done, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %push [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 12, label %k_andl
    i32 17, label %k_let
    i32 20, label %k_quant
    i32 40, label %k_call
  ]
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id2, label %push
k_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id3, label %push
k_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  call void @gm_flatten_and(ptr %ctx, ptr %ob, ptr %arr, ptr %cnt_p, i32 %nd)
  ret void
k_call:
  %pcs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %pcs, align 4
  %pcmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %cmod = load ptr, ptr %pcmod, align 8
  %cop = call ptr @module_find_op(ptr %cmod, i32 %csym)
  %hcop = icmp ne ptr %cop, null
  br i1 %hcop, label %k_call2, label %push
k_call2:
  %pcob = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cob = load ptr, ptr %pcob, align 8
  %ndc = add i32 %depth, 1
  call void @gm_flatten_and(ptr %ctx, ptr %cob, ptr %arr, ptr %cnt_p, i32 %ndc)
  ret void
k_let:
  %plb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lb = load ptr, ptr %plb, align 8
  %ndl = add i32 %depth, 1
  call void @gm_flatten_and(ptr %ctx, ptr %lb, ptr %arr, ptr %cnt_p, i32 %ndl)
  ret void
k_quant:
  %pqk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qk = load i32, ptr %pqk, align 4
  %is_ex = icmp eq i32 %qk, 2
  br i1 %is_ex, label %k_q2, label %push
k_q2:
  %pqb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qb = load ptr, ptr %pqb, align 8
  %ndq = add i32 %depth, 1
  call void @gm_flatten_and(ptr %ctx, ptr %qb, ptr %arr, ptr %cnt_p, i32 %ndq)
  ret void
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %k_bin_and, label %push
k_bin_and:
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pr, align 8
  %ndb = add i32 %depth, 1
  call void @gm_flatten_and(ptr %ctx, ptr %bl, ptr %arr, ptr %cnt_p, i32 %ndb)
  call void @gm_flatten_and(ptr %ctx, ptr %brn, ptr %arr, ptr %cnt_p, i32 %ndb)
  ret void
k_andl:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %nda = add i32 %depth, 1
  br label %al_l
al_l:
  %ai = phi i64 [ 0, %k_andl ], [ %nai, %al_s ]
  %ad = icmp sge i64 %ai, %cnt
  br i1 %ad, label %done, label %al_s
al_s:
  %ap = getelementptr inbounds ptr, ptr %it, i64 %ai
  %an = load ptr, ptr %ap, align 8
  call void @gm_flatten_and(ptr %ctx, ptr %an, ptr %arr, ptr %cnt_p, i32 %nda)
  %nai = add i64 %ai, 1
  br label %al_l
push:
  %cur = load i64, ptr %cnt_p, align 8
  %ok = icmp slt i64 %cur, 32
  br i1 %ok, label %push2, label %done
push2:
  %dp = getelementptr inbounds ptr, ptr %arr, i64 %cur
  store ptr %node, ptr %dp, align 8
  %ncur = add i64 %cur, 1
  store i64 %ncur, ptr %cnt_p, align 8
  ret void
done:
  ret void
}

; Helper: returns true if %node is a self-reference to variable %asym (x, @, or f[...])
define internal i1 @gm_is_self_ref(ptr %node, i32 %asym) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %ret_f, label %sw
sw:
  %k = load i32, ptr %node, align 4
  %is_at = icmp eq i32 %k, 6
  br i1 %is_at, label %ret_t, label %chk_id
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_fa
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %m = icmp eq i32 %s, %asym
  ret i1 %m
chk_fa:
  %is_fa = icmp eq i32 %k, 36
  br i1 %is_fa, label %do_fa, label %ret_f
do_fa:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %c0_nn = icmp ne ptr %c0, null
  br i1 %c0_nn, label %do_fa2, label %ret_f
do_fa2:
  %c0k = load i32, ptr %c0, align 4
  %c0_id = icmp eq i32 %c0k, 4
  br i1 %c0_id, label %do_fa3, label %ret_f
do_fa3:
  %pfs = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %fs = load i32, ptr %pfs, align 4
  %fm = icmp eq i32 %fs, %asym
  ret i1 %fm
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

; Helper: extract upper/lower bound on %asym from a possibly compound AND condition (e.g. active /\ x < 3 or 3 > x)
define internal i32 @gm_guard_extract_and_ub(ptr %ctx, ptr %cond, i32 %asym, ptr %out_ub, i32 %depth) {
entry:
  %n0 = icmp eq ptr %cond, null
  %d0 = icmp sgt i32 %depth, 6
  %stop = or i1 %n0, %d0
  br i1 %stop, label %no, label %sw
sw:
  %k = load i32, ptr %cond, align 4
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_al
do_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pl = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 5
  %bl = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 6
  %brn = load ptr, ptr %pr, align 8
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %do_and, label %chk_cmp
do_and:
  %nd = add i32 %depth, 1
  %r1 = call i32 @gm_guard_extract_and_ub(ptr %ctx, ptr %bl, i32 %asym, ptr %out_ub, i32 %nd)
  %ok1 = icmp ne i32 %r1, 0
  br i1 %ok1, label %yes, label %do_and2
do_and2:
  %r2 = call i32 @gm_guard_extract_and_ub(ptr %ctx, ptr %brn, i32 %asym, ptr %out_ub, i32 %nd)
  ret i32 %r2
chk_cmp:
  %ls = call i1 @gm_is_self_ref(ptr %bl, i32 %asym)
  br i1 %ls, label %cmp_l, label %chk_r
cmp_l:
  %is_lt = icmp eq i32 %bo, 7
  %is_le = icmp eq i32 %bo, 8
  %ok_l = or i1 %is_lt, %is_le
  br i1 %ok_l, label %cmp_lf, label %no
cmp_lf:
  %cvp1 = alloca i64, align 8
  %f1 = call i32 @gm_fold_int(ptr %ctx, ptr %brn, ptr %cvp1)
  %fb1 = icmp ne i32 %f1, 0
  br i1 %fb1, label %cmp_lset, label %no
cmp_lset:
  %cv1 = load i64, ptr %cvp1, align 8
  %cv1m1 = sub i64 %cv1, 1
  %ub1 = select i1 %is_lt, i64 %cv1m1, i64 %cv1
  store i64 %ub1, ptr %out_ub, align 8
  ret i32 1
chk_r:
  %rs = call i1 @gm_is_self_ref(ptr %brn, i32 %asym)
  br i1 %rs, label %cmp_r, label %no
cmp_r:
  %is_gt = icmp eq i32 %bo, 9
  %is_ge = icmp eq i32 %bo, 10
  %ok_r = or i1 %is_gt, %is_ge
  br i1 %ok_r, label %cmp_rf, label %no
cmp_rf:
  %cvp2 = alloca i64, align 8
  %f2 = call i32 @gm_fold_int(ptr %ctx, ptr %bl, ptr %cvp2)
  %fb2 = icmp ne i32 %f2, 0
  br i1 %fb2, label %cmp_rset, label %no
cmp_rset:
  %cv2 = load i64, ptr %cvp2, align 8
  %cv2m1 = sub i64 %cv2, 1
  %ub2 = select i1 %is_gt, i64 %cv2m1, i64 %cv2
  store i64 %ub2, ptr %out_ub, align 8
  ret i32 1
chk_al:
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %do_al, label %no
do_al:
  %pit = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %nda = add i32 %depth, 1
  br label %al_l
al_l:
  %ai = phi i64 [ 0, %do_al ], [ %nai, %al_n ]
  %ad = icmp sge i64 %ai, %cnt
  br i1 %ad, label %no, label %al_s
al_s:
  %ap = getelementptr inbounds ptr, ptr %it, i64 %ai
  %an = load ptr, ptr %ap, align 8
  %ra = call i32 @gm_guard_extract_and_ub(ptr %ctx, ptr %an, i32 %asym, ptr %out_ub, i32 %nda)
  %oka = icmp ne i32 %ra, 0
  br i1 %oka, label %yes, label %al_n
al_n:
  %nai = add i64 %ai, 1
  br label %al_l
yes:
  ret i32 1
no:
  ret i32 0
}

; Recursive guard-bounded RHS checker for scalar and multi-slot function counters.
; Handles stutter (v / @ / f[i]), constants/enums, guarded v+k / v-k, nested IF (<, <=, >, >=, arbitrary cond), and CASE.
define internal i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %rhs, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %depth) {
entry:
  %n0 = icmp eq ptr %rhs, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret_bad, label %chk_self
chk_self:
  %is_self = call i1 @gm_is_self_ref(ptr %rhs, i32 %asym)
  br i1 %is_self, label %ret_ok, label %chk_id_ce
chk_id_ce:
  %cv_p = alloca i64, align 8
  %rk = load i32, ptr %rhs, align 4
  %is_id = icmp eq i32 %rk, 4
  br i1 %is_id, label %do_id_ce, label %chk_const
do_id_ce:
  %ps = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %fc = call i32 @gm_find_const(ptr %ctx, i32 %s, ptr %cv_p)
  %hfc = icmp ne i32 %fc, 0
  br i1 %hfc, label %do_const, label %do_id_en
do_id_en:
  %fe = call i64 @gm_find_enum(ptr %ctx, i32 %s)
  %hfe = icmp sge i64 %fe, 0
  br i1 %hfe, label %do_en, label %ret_bad
do_en:
  call void @gm_guard_merge(i32 %avi, i64 %fe, i64 %fe)
  ret i32 1
chk_const:
  %fok = call i32 @gm_fold_elem(ptr %ctx, ptr %rhs, ptr %cv_p)
  %fb = icmp ne i32 %fok, 0
  br i1 %fb, label %do_const, label %chk_step
do_const:
  %cv = load i64, ptr %cv_p, align 8
  call void @gm_guard_merge(i32 %avi, i64 %cv, i64 %cv)
  ret i32 1
chk_step:
  %is_bin = icmp eq i32 %rk, 11
  br i1 %is_bin, label %do_step, label %chk_if
do_step:
  %pbo = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_add = icmp eq i32 %bo, 11
  %is_sub = icmp eq i32 %bo, 12
  %is_as = or i1 %is_add, %is_sub
  br i1 %is_as, label %do_step2, label %ret_bad
do_step2:
  %pl = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 5
  %bl = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 6
  %brn = load ptr, ptr %pr, align 8
  %l_self = call i1 @gm_is_self_ref(ptr %bl, i32 %asym)
  br i1 %l_self, label %do_step_k, label %ret_bad
do_step_k:
  %kv_p = alloca i64, align 8
  %kok = call i32 @gm_fold_int(ptr %ctx, ptr %brn, ptr %kv_p)
  %kb = icmp ne i32 %kok, 0
  br i1 %kb, label %do_step_kv, label %ret_bad
do_step_kv:
  %kv = load i64, ptr %kv_p, align 8
  %kpos = icmp sgt i64 %kv, 0
  br i1 %kpos, label %do_step_dir, label %ret_bad
do_step_dir:
  br i1 %is_add, label %do_up, label %do_dn
do_up:
  %hu = icmp ne i32 %has_ub, 0
  br i1 %hu, label %do_up2, label %ret_bad
do_up2:
  %umax = add i64 %ub_v, %kv
  call void @gm_guard_merge(i32 %avi, i64 %umax, i64 %umax)
  ret i32 1
do_dn:
  %hl = icmp ne i32 %has_lb, 0
  br i1 %hl, label %do_dn2, label %ret_bad
do_dn2:
  %dmin = sub i64 %lb_v, %kv
  call void @gm_guard_merge(i32 %avi, i64 %dmin, i64 %dmin)
  ret i32 1
chk_if:
  %is_if = icmp eq i32 %rk, 14
  br i1 %is_if, label %do_if, label %chk_case
do_if:
  %p_ic = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 5
  %ic = load ptr, ptr %p_ic, align 8
  %p_it = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 6
  %it = load ptr, ptr %p_it, align 8
  %p_ie = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 7
  %ie = load ptr, ptr %p_ie, align 8
  %nd = add i32 %depth, 1
  %ic_nn = icmp ne ptr %ic, null
  br i1 %ic_nn, label %do_if_c, label %do_if_gen
do_if_c:
  %ick = load i32, ptr %ic, align 4
  %ic_bin = icmp eq i32 %ick, 11
  br i1 %ic_bin, label %do_if_c2, label %do_if_gen
do_if_c2:
  %p_icbo = getelementptr inbounds %AstNode, ptr %ic, i32 0, i32 1
  %icbo = load i32, ptr %p_icbo, align 4
  %p_icl = getelementptr inbounds %AstNode, ptr %ic, i32 0, i32 5
  %icl = load ptr, ptr %p_icl, align 8
  %p_icr = getelementptr inbounds %AstNode, ptr %ic, i32 0, i32 6
  %icr = load ptr, ptr %p_icr, align 8
  %icl_self = call i1 @gm_is_self_ref(ptr %icl, i32 %asym)
  br i1 %icl_self, label %do_if_c3, label %do_if_gen
do_if_c3:
  %icv_p = alloca i64, align 8
  %icok = call i32 @gm_fold_int(ptr %ctx, ptr %icr, ptr %icv_p)
  %icb = icmp ne i32 %icok, 0
  br i1 %icb, label %do_if_c4, label %do_if_gen
do_if_c4:
  %icv = load i64, ptr %icv_p, align 8
  %is_lt = icmp eq i32 %icbo, 7
  %is_le = icmp eq i32 %icbo, 8
  %is_ub_c = or i1 %is_lt, %is_le
  br i1 %is_ub_c, label %do_if_ub, label %do_if_chk_lb
do_if_ub:
  %ubm1 = sub i64 %icv, 1
  %tub = select i1 %is_lt, i64 %ubm1, i64 %icv
  %rt1 = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %it, i32 1, i64 %tub, i32 %has_lb, i64 %lb_v, i32 %nd)
  %re1 = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %ie, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %nd)
  %ok1 = and i32 %rt1, %re1
  ret i32 %ok1
do_if_chk_lb:
  %is_gt = icmp eq i32 %icbo, 9
  %is_ge = icmp eq i32 %icbo, 10
  %is_lb_c = or i1 %is_gt, %is_ge
  br i1 %is_lb_c, label %do_if_lb, label %do_if_gen
do_if_lb:
  %lbp1 = add i64 %icv, 1
  %tlb = select i1 %is_gt, i64 %lbp1, i64 %icv
  %eubm1 = sub i64 %icv, 1
  %eub = select i1 %is_gt, i64 %icv, i64 %eubm1
  %rt2 = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %it, i32 %has_ub, i64 %ub_v, i32 1, i64 %tlb, i32 %nd)
  %re2 = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %ie, i32 1, i64 %eub, i32 %has_lb, i64 %lb_v, i32 %nd)
  %ok2 = and i32 %rt2, %re2
  ret i32 %ok2
do_if_gen:
  ; Try extracting upper bound from compound AND / reversed comparison condition (e.g. active /\ x < 3, 3 > x)
  %and_ub_p = alloca i64, align 8
  %has_aub = call i32 @gm_guard_extract_and_ub(ptr %ctx, ptr %ic, i32 %asym, ptr %and_ub_p, i32 0)
  %aub_b = icmp ne i32 %has_aub, 0
  br i1 %aub_b, label %do_if_aub, label %do_if_plain
do_if_aub:
  %aub_v = load i64, ptr %and_ub_p, align 8
  %rt_a = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %it, i32 1, i64 %aub_v, i32 %has_lb, i64 %lb_v, i32 %nd)
  %re_a = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %ie, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %nd)
  %ok_a = and i32 %rt_a, %re_a
  ret i32 %ok_a
do_if_plain:
  %rt3 = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %it, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %nd)
  %re3 = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %ie, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %nd)
  %ok3 = and i32 %rt3, %re3
  ret i32 %ok3
chk_case:
  %is_case = icmp eq i32 %rk, 15
  br i1 %is_case, label %do_case, label %ret_bad
do_case:
  %pit = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 8
  %cit = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 9
  %ccnt = load i64, ptr %pcnt, align 8
  %ndc = add i32 %depth, 1
  br label %cl
cl:
  %ci = phi i64 [ 0, %do_case ], [ %nci, %cs ]
  %cd = icmp sge i64 %ci, %ccnt
  br i1 %cd, label %c_oth, label %cs
cs:
  %ap = getelementptr inbounds ptr, ptr %cit, i64 %ci
  %arm = load ptr, ptr %ap, align 8
  %pb = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ab = load ptr, ptr %pb, align 8
  %rok = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %ab, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %ndc)
  %rb = icmp ne i32 %rok, 0
  %nci = add i64 %ci, 1
  br i1 %rb, label %cl, label %ret_bad
c_oth:
  %po = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 7
  %oth = load ptr, ptr %po, align 8
  %ho = icmp ne ptr %oth, null
  br i1 %ho, label %c_oth2, label %ret_ok
c_oth2:
  %ro = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %oth, i32 %has_ub, i64 %ub_v, i32 %has_lb, i64 %lb_v, i32 %ndc)
  ret i32 %ro
ret_ok:
  ret i32 1
ret_bad:
  ret i32 0
}

; Analyze one flattened action conjunction for guarded counter updates (e.g. s < 3 /\ s' = s + 1 -> s <= 3).
define internal void @gm_check_conj_guards(ptr %ctx, ptr %arr, i64 %nc) {
entry:
  %has_ub = alloca [128 x i32], align 4
  %ub_v   = alloca [128 x i64], align 8
  %has_lb = alloca [128 x i32], align 4
  %lb_v   = alloca [128 x i64], align 8
  call ptr @rt_memset(ptr %has_ub, i8 0, i64 512)
  call ptr @rt_memset(ptr %has_lb, i8 0, i64 512)
  %cv_p = alloca i64, align 8
  %kv_p = alloca i64, align 8
  ; Pass 1: collect comparison guards v < C, v <= C, v > C, v >= C (and reversed)
  br label %g_l
g_l:
  %gi = phi i64 [ 0, %entry ], [ %ngi, %g_n ]
  %gd = icmp sge i64 %gi, %nc
  br i1 %gd, label %a_init, label %g_s
g_s:
  %gp = getelementptr inbounds ptr, ptr %arr, i64 %gi
  %gn = load ptr, ptr %gp, align 8
  %gk = load i32, ptr %gn, align 4
  %gis_b = icmp eq i32 %gk, 11
  br i1 %gis_b, label %g_bin, label %g_n
g_bin:
  %gpbo = getelementptr inbounds %AstNode, ptr %gn, i32 0, i32 1
  %gbo = load i32, ptr %gpbo, align 4
  %g_lt = icmp eq i32 %gbo, 7
  %g_le = icmp eq i32 %gbo, 8
  %g_gt = icmp eq i32 %gbo, 9
  %g_ge = icmp eq i32 %gbo, 10
  %g_fwd = or i1 %g_lt, %g_le
  %g_rev = or i1 %g_gt, %g_ge
  %g_cmp = or i1 %g_fwd, %g_rev
  br i1 %g_cmp, label %g_chk, label %g_n
g_chk:
  %gpl = getelementptr inbounds %AstNode, ptr %gn, i32 0, i32 5
  %gbl = load ptr, ptr %gpl, align 8
  %gpr = getelementptr inbounds %AstNode, ptr %gn, i32 0, i32 6
  %gbr = load ptr, ptr %gpr, align 8
  %glk = load i32, ptr %gbl, align 4
  %grk = load i32, ptr %gbr, align 4
  %gl_id = icmp eq i32 %glk, 4
  br i1 %gl_id, label %g_try_l, label %g_try_r_chk
g_try_l:
  %gl_ok = call i32 @gm_fold_int(ptr %ctx, ptr %gbr, ptr %cv_p)
  %gl_b = icmp ne i32 %gl_ok, 0
  br i1 %gl_b, label %g_apply_l, label %g_try_r_chk
g_apply_l:
  %glps = getelementptr inbounds %AstNode, ptr %gbl, i32 0, i32 1
  %glsym = load i32, ptr %glps, align 4
  %glvi = call i32 @gm_find_slot(ptr %ctx, i32 %glsym, i32 0)
  %gl_isv = icmp sge i32 %glvi, 0
  br i1 %gl_isv, label %g_set_l, label %g_n
g_set_l:
  %glcv = load i64, ptr %cv_p, align 8
  %gl64 = sext i32 %glvi to i64
  br i1 %g_fwd, label %g_set_ub, label %g_set_lb
g_set_ub:
  %ub_m1 = sub i64 %glcv, 1
  %ub_val = select i1 %g_lt, i64 %ub_m1, i64 %glcv
  %hubp = getelementptr inbounds [128 x i32], ptr %has_ub, i64 0, i64 %gl64
  %hubv = load i32, ptr %hubp, align 4
  %ubvp = getelementptr inbounds [128 x i64], ptr %ub_v, i64 0, i64 %gl64
  %had_ub = icmp ne i32 %hubv, 0
  %old_ub = load i64, ptr %ubvp, align 8
  %ub_lt = icmp slt i64 %ub_val, %old_ub
  %new_ub = select i1 %had_ub, i64 %old_ub, i64 %ub_val
  %new_ub2 = select i1 %ub_lt, i64 %ub_val, i64 %new_ub
  store i64 %new_ub2, ptr %ubvp, align 8
  store i32 1, ptr %hubp, align 4
  br label %g_n
g_set_lb:
  %lb_p1 = add i64 %glcv, 1
  %lb_val = select i1 %g_gt, i64 %lb_p1, i64 %glcv
  %hlbp = getelementptr inbounds [128 x i32], ptr %has_lb, i64 0, i64 %gl64
  %hlbv = load i32, ptr %hlbp, align 4
  %lbvp = getelementptr inbounds [128 x i64], ptr %lb_v, i64 0, i64 %gl64
  %had_lb = icmp ne i32 %hlbv, 0
  %old_lb = load i64, ptr %lbvp, align 8
  %lb_gt = icmp sgt i64 %lb_val, %old_lb
  %new_lb = select i1 %had_lb, i64 %old_lb, i64 %lb_val
  %new_lb2 = select i1 %lb_gt, i64 %lb_val, i64 %new_lb
  store i64 %new_lb2, ptr %lbvp, align 8
  store i32 1, ptr %hlbp, align 4
  br label %g_n
g_try_r_chk:
  %gr_id = icmp eq i32 %grk, 4
  br i1 %gr_id, label %g_try_r, label %g_n
g_try_r:
  %gr_ok = call i32 @gm_fold_int(ptr %ctx, ptr %gbl, ptr %cv_p)
  %gr_b = icmp ne i32 %gr_ok, 0
  br i1 %gr_b, label %g_apply_r, label %g_n
g_apply_r:
  %grps = getelementptr inbounds %AstNode, ptr %gbr, i32 0, i32 1
  %grsym = load i32, ptr %grps, align 4
  %grvi = call i32 @gm_find_slot(ptr %ctx, i32 %grsym, i32 0)
  %gr_isv = icmp sge i32 %grvi, 0
  br i1 %gr_isv, label %g_set_r, label %g_n
g_set_r:
  %grcv = load i64, ptr %cv_p, align 8
  %gr64 = sext i32 %grvi to i64
  ; Reversed: C > v (g_gt) -> ub = C-1; C >= v (g_ge) -> ub = C; C < v -> lb = C+1; C <= v -> lb = C
  br i1 %g_rev, label %g_set_rub, label %g_set_rlb
g_set_rub:
  %rub_m1 = sub i64 %grcv, 1
  %rub_val = select i1 %g_gt, i64 %rub_m1, i64 %grcv
  %rhubp = getelementptr inbounds [128 x i32], ptr %has_ub, i64 0, i64 %gr64
  %rhubv = load i32, ptr %rhubp, align 4
  %rubvp = getelementptr inbounds [128 x i64], ptr %ub_v, i64 0, i64 %gr64
  %rhad_ub = icmp ne i32 %rhubv, 0
  %rold_ub = load i64, ptr %rubvp, align 8
  %rub_lt = icmp slt i64 %rub_val, %rold_ub
  %rnew_ub = select i1 %rhad_ub, i64 %rold_ub, i64 %rub_val
  %rnew_ub2 = select i1 %rub_lt, i64 %rub_val, i64 %rnew_ub
  store i64 %rnew_ub2, ptr %rubvp, align 8
  store i32 1, ptr %rhubp, align 4
  br label %g_n
g_set_rlb:
  %rlb_p1 = add i64 %grcv, 1
  %rlb_val = select i1 %g_lt, i64 %rlb_p1, i64 %grcv
  %rhlbp = getelementptr inbounds [128 x i32], ptr %has_lb, i64 0, i64 %gr64
  %rhlbv = load i32, ptr %rhlbp, align 4
  %rlbvp = getelementptr inbounds [128 x i64], ptr %lb_v, i64 0, i64 %gr64
  %rhad_lb = icmp ne i32 %rhlbv, 0
  %rold_lb = load i64, ptr %rlbvp, align 8
  %rlb_gt = icmp sgt i64 %rlb_val, %rold_lb
  %rnew_lb = select i1 %rhad_lb, i64 %rold_lb, i64 %rlb_val
  %rnew_lb2 = select i1 %rlb_gt, i64 %rlb_val, i64 %rnew_lb
  store i64 %rnew_lb2, ptr %rlbvp, align 8
  store i32 1, ptr %rhlbp, align 4
  br label %g_n
g_n:
  %ngi = add i64 %gi, 1
  br label %g_l

  ; Pass 2: inspect primed assignments v' = rhs and v' \in D
a_init:
  br label %a_l
a_l:
  %ai = phi i64 [ 0, %a_init ], [ %nai, %a_n ]
  %ad = icmp sge i64 %ai, %nc
  br i1 %ad, label %done, label %a_s
a_s:
  %ap = getelementptr inbounds ptr, ptr %arr, i64 %ai
  %an = load ptr, ptr %ap, align 8
  %ak = load i32, ptr %an, align 4
  %ais_b = icmp eq i32 %ak, 11
  br i1 %ais_b, label %a_bin, label %a_n
a_bin:
  %apbo = getelementptr inbounds %AstNode, ptr %an, i32 0, i32 1
  %abo = load i32, ptr %apbo, align 4
  %a_eq = icmp eq i32 %abo, 5
  %a_in = icmp eq i32 %abo, 18
  %a_asgn = or i1 %a_eq, %a_in
  br i1 %a_asgn, label %a_chk_pr, label %a_n
a_chk_pr:
  %apl = getelementptr inbounds %AstNode, ptr %an, i32 0, i32 5
  %abl = load ptr, ptr %apl, align 8
  %apr = getelementptr inbounds %AstNode, ptr %an, i32 0, i32 6
  %abr = load ptr, ptr %apr, align 8
  %alk = load i32, ptr %abl, align 4
  %is_pr = icmp eq i32 %alk, 5
  br i1 %is_pr, label %a_unw, label %a_n
a_unw:
  %apc = getelementptr inbounds %AstNode, ptr %abl, i32 0, i32 5
  %ac = load ptr, ptr %apc, align 8
  %ack = load i32, ptr %ac, align 4
  %ac_id = icmp eq i32 %ack, 4
  br i1 %ac_id, label %a_sl, label %a_n
a_sl:
  %aps = getelementptr inbounds %AstNode, ptr %ac, i32 0, i32 1
  %asym = load i32, ptr %aps, align 4
  %avi = call i32 @gm_find_slot(ptr %ctx, i32 %asym, i32 0)
  %a_isv = icmp sge i32 %avi, 0
  br i1 %a_isv, label %a_chk_in, label %a_fn_chk
a_fn_chk:
  ; Multi-slot function guard-bounded updates: f' = [f EXCEPT ![i] = IF @ < 3 THEN @ + 1 ELSE @] or [i \in D |-> ...]
  %p_afnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %afnv = load i32, ptr %p_afnv, align 4
  %afnv64 = sext i32 %afnv to i64
  br label %a_fn_l
a_fn_l:
  %afi = phi i64 [ 0, %a_fn_chk ], [ %nafi, %a_fn_n ]
  %afd = icmp sge i64 %afi, %afnv64
  br i1 %afd, label %a_n, label %a_fn_s
a_fn_s:
  %af_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %afi
  %af_vs = load i32, ptr %af_vp, align 4
  %af_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %afi
  %af_fs = load i32, ptr %af_fp, align 4
  %af_m1 = icmp eq i32 %af_vs, %asym
  %af_m2 = icmp slt i32 %af_fs, 0
  %af_m = and i1 %af_m1, %af_m2
  br i1 %af_m, label %a_fn_hit, label %a_fn_n
a_fn_hit:
  %af_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %afi
  %af_is = load i32, ptr %af_isp, align 4
  %af_ns = icmp eq i32 %af_is, 0
  br i1 %af_ns, label %a_fn_eq, label %a_fn_n
a_fn_eq:
  br i1 %a_eq, label %a_fn_rhs, label %a_fn_bad
a_fn_rhs:
  %afi32 = trunc i64 %afi to i32
  %af_rk = load i32, ptr %abr, align 4
  %af_id = icmp eq i32 %af_rk, 4
  br i1 %af_id, label %a_fn_stut, label %a_fn_chk_fd
a_fn_stut:
  %af_rps = getelementptr inbounds %AstNode, ptr %abr, i32 0, i32 1
  %af_rs = load i32, ptr %af_rps, align 4
  %af_self = icmp eq i32 %af_rs, %asym
  br i1 %af_self, label %a_fn_n, label %a_fn_bad
a_fn_chk_fd:
  %af_fd = icmp eq i32 %af_rk, 34
  br i1 %af_fd, label %a_fn_do_fd, label %a_fn_chk_ex
a_fn_do_fd:
  %af_pbd = getelementptr inbounds %AstNode, ptr %abr, i32 0, i32 5
  %af_bd = load ptr, ptr %af_pbd, align 8
  %af_fok = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %afi32, i32 %asym, ptr %af_bd, i32 0, i64 0, i32 0, i64 0, i32 0)
  %af_fb = icmp ne i32 %af_fok, 0
  br i1 %af_fb, label %a_fn_n, label %a_fn_bad
a_fn_chk_ex:
  %af_ex = icmp eq i32 %af_rk, 37
  br i1 %af_ex, label %a_fn_do_ex, label %a_fn_bad
a_fn_do_ex:
  %af_pit = getelementptr inbounds %AstNode, ptr %abr, i32 0, i32 8
  %af_it = load ptr, ptr %af_pit, align 8
  %af_pcnt = getelementptr inbounds %AstNode, ptr %abr, i32 0, i32 9
  %af_cnt = load i64, ptr %af_pcnt, align 8
  br label %a_fn_exl
a_fn_exl:
  %afei = phi i64 [ 0, %a_fn_do_ex ], [ %nafei, %a_fn_exs ]
  %afed = icmp sge i64 %afei, %af_cnt
  br i1 %afed, label %a_fn_n, label %a_fn_exs
a_fn_exs:
  %af_ep = getelementptr inbounds ptr, ptr %af_it, i64 %afei
  %af_en = load ptr, ptr %af_ep, align 8
  %af_puv = getelementptr inbounds %AstNode, ptr %af_en, i32 0, i32 5
  %af_uv = load ptr, ptr %af_puv, align 8
  %af_eok = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %afi32, i32 %asym, ptr %af_uv, i32 0, i64 0, i32 0, i64 0, i32 0)
  %af_eb = icmp ne i32 %af_eok, 0
  %nafei = add i64 %afei, 1
  br i1 %af_eb, label %a_fn_exl, label %a_fn_bad
a_fn_bad:
  %af_gbp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_gbad, i64 0, i64 %afi
  store i32 1, ptr %af_gbp, align 4
  br label %a_fn_n
a_fn_n:
  %nafi = add i64 %afi, 1
  br label %a_fn_l
a_chk_in:
  %a64 = sext i32 %avi to i64
  %a_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %a64
  %a_is = load i32, ptr %a_isp, align 4
  %a_notset = icmp eq i32 %a_is, 0
  br i1 %a_notset, label %a_chk_eq, label %a_n
a_chk_eq:
  br i1 %a_eq, label %a_rhs, label %a_bad
a_rhs:
  %auhp = getelementptr inbounds [128 x i32], ptr %has_ub, i64 0, i64 %a64
  %auhv = load i32, ptr %auhp, align 4
  %auvp = getelementptr inbounds [128 x i64], ptr %ub_v, i64 0, i64 %a64
  %auv = load i64, ptr %auvp, align 8
  %adhp = getelementptr inbounds [128 x i32], ptr %has_lb, i64 0, i64 %a64
  %adhv = load i32, ptr %adhp, align 4
  %advp = getelementptr inbounds [128 x i64], ptr %lb_v, i64 0, i64 %a64
  %adv = load i64, ptr %advp, align 8
  %ar_ok = call i32 @gm_guard_check_rhs(ptr %ctx, i32 %avi, i32 %asym, ptr %abr, i32 %auhv, i64 %auv, i32 %adhv, i64 %adv, i32 0)
  %ar_b = icmp ne i32 %ar_ok, 0
  br i1 %ar_b, label %a_n, label %a_bad
a_bad:
  %gbp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_gbad, i64 0, i64 %a64
  store i32 1, ptr %gbp, align 4
  br label %a_n
a_n:
  %nai = add i64 %ai, 1
  br label %a_l
done:
  ret void
}

; Recursively split Next into action disjuncts and run @gm_check_conj_guards on each.
define internal void @gm_scan_action_guards(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %done, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %do_conj [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 13, label %k_orl
    i32 14, label %k_if_act
    i32 17, label %k_let
    i32 20, label %k_quant
    i32 40, label %k_call
  ]
k_if_act:
  %p_ia_t = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ia_t = load ptr, ptr %p_ia_t, align 8
  %p_ia_e = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ia_e = load ptr, ptr %p_ia_e, align 8
  %ndia = add i32 %depth, 1
  call void @gm_scan_action_guards(ptr %ctx, ptr %ia_t, i32 %ndia)
  call void @gm_scan_action_guards(ptr %ctx, ptr %ia_e, i32 %ndia)
  ret void
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id2, label %done
k_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id3, label %done
k_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  call void @gm_scan_action_guards(ptr %ctx, ptr %ob, i32 %nd)
  ret void
k_call:
  %pcs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %pcs, align 4
  %pcmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %cmod = load ptr, ptr %pcmod, align 8
  %cop = call ptr @module_find_op(ptr %cmod, i32 %csym)
  %hcop = icmp ne ptr %cop, null
  br i1 %hcop, label %k_call2, label %done
k_call2:
  %pcob = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cob = load ptr, ptr %pcob, align 8
  %ndc = add i32 %depth, 1
  call void @gm_scan_action_guards(ptr %ctx, ptr %cob, i32 %ndc)
  ret void
k_let:
  %plb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lb = load ptr, ptr %plb, align 8
  %ndl = add i32 %depth, 1
  call void @gm_scan_action_guards(ptr %ctx, ptr %lb, i32 %ndl)
  ret void
k_quant:
  %pqk = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qk = load i32, ptr %pqk, align 4
  %is_ex = icmp eq i32 %qk, 2
  br i1 %is_ex, label %k_q2, label %done
k_q2:
  %pqb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qb = load ptr, ptr %pqb, align 8
  %ndq = add i32 %depth, 1
  call void @gm_scan_action_guards(ptr %ctx, ptr %qb, i32 %ndq)
  ret void
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_or = icmp eq i32 %bo, 2
  br i1 %is_or, label %k_bin_or, label %do_conj
k_bin_or:
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pr, align 8
  %ndb = add i32 %depth, 1
  call void @gm_scan_action_guards(ptr %ctx, ptr %bl, i32 %ndb)
  call void @gm_scan_action_guards(ptr %ctx, ptr %brn, i32 %ndb)
  ret void
k_orl:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %ndo = add i32 %depth, 1
  br label %ol_l
ol_l:
  %oi = phi i64 [ 0, %k_orl ], [ %noi, %ol_s ]
  %od = icmp sge i64 %oi, %cnt
  br i1 %od, label %done, label %ol_s
ol_s:
  %op_p = getelementptr inbounds ptr, ptr %it, i64 %oi
  %on = load ptr, ptr %op_p, align 8
  call void @gm_scan_action_guards(ptr %ctx, ptr %on, i32 %ndo)
  %noi = add i64 %oi, 1
  br label %ol_l
do_conj:
  %carr = alloca [32 x ptr], align 8
  %ccnt = alloca i64, align 8
  store i64 0, ptr %ccnt, align 8
  call void @gm_flatten_and(ptr %ctx, ptr %node, ptr %carr, ptr %ccnt, i32 0)
  %nc = load i64, ptr %ccnt, align 8
  call void @gm_check_conj_guards(ptr %ctx, ptr %carr, i64 %nc)
  ret void
done:
  ret void
}

; Infer tight upper bounds from top-level INVARIANT conjuncts (v <= C, v < C, C >= v, C > v, \A k : f[k] <= C)
; Only applied to slots without an explicit TypeOK/.cfg SPAN range; +1 margin preserves EC=12 violation detection.
define internal void @gm_scan_inv_bounds(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %done, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %done [
    i32 4,  label %k_id
    i32 11, label %k_bin
    i32 12, label %k_and_l
    i32 20, label %k_quant
  ]
k_quant:
  %pqb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qb = load ptr, ptr %pqb, align 8
  %ndq = add i32 %depth, 1
  call void @gm_scan_inv_bounds(ptr %ctx, ptr %qb, i32 %ndq)
  ret void
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id2, label %done
k_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id3, label %done
k_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  call void @gm_scan_inv_bounds(ptr %ctx, ptr %ob, i32 %nd)
  ret void
k_and_l:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %nda = add i32 %depth, 1
  br label %al_l
al_l:
  %ai = phi i64 [ 0, %k_and_l ], [ %nai, %al_s ]
  %ad = icmp sge i64 %ai, %cnt
  br i1 %ad, label %done, label %al_s
al_s:
  %ap = getelementptr inbounds ptr, ptr %it, i64 %ai
  %an = load ptr, ptr %ap, align 8
  call void @gm_scan_inv_bounds(ptr %ctx, ptr %an, i32 %nda)
  %nai = add i64 %ai, 1
  br label %al_l
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pbl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pbl, align 8
  %pbr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pbr, align 8
  %is_and = icmp eq i32 %bo, 1
  br i1 %is_and, label %kb_and, label %kb_cmp
kb_and:
  %ndb = add i32 %depth, 1
  call void @gm_scan_inv_bounds(ptr %ctx, ptr %bl, i32 %ndb)
  call void @gm_scan_inv_bounds(ptr %ctx, ptr %brn, i32 %ndb)
  ret void
kb_cmp:
  %is_lt = icmp eq i32 %bo, 7
  %is_le = icmp eq i32 %bo, 8
  %is_gt = icmp eq i32 %bo, 9
  %is_ge = icmp eq i32 %bo, 10
  %is_fwd = or i1 %is_lt, %is_le
  %is_rev = or i1 %is_gt, %is_ge
  %is_ub = or i1 %is_fwd, %is_rev
  br i1 %is_ub, label %kb_norm, label %done
kb_norm:
  %v_nd = select i1 %is_fwd, ptr %bl, ptr %brn
  %c_nd = select i1 %is_fwd, ptr %brn, ptr %bl
  %is_incl = or i1 %is_le, %is_ge
  %cv_p = alloca i64, align 8
  %fok = call i32 @gm_fold_int(ptr %ctx, ptr %c_nd, ptr %cv_p)
  %fb = icmp ne i32 %fok, 0
  br i1 %fb, label %kb_chk_cv, label %done
kb_chk_cv:
  %cv = load i64, ptr %cv_p, align 8
  %cv_ok = icmp sge i64 %cv, 0
  br i1 %cv_ok, label %kb_chk_v, label %done
kb_chk_v:
  %cv_p1 = add i64 %cv, 1
  %hi_v = select i1 %is_incl, i64 %cv_p1, i64 %cv
  %vk = load i32, ptr %v_nd, align 4
  %v_id = icmp eq i32 %vk, 4
  br i1 %v_id, label %kb_chk_sl, label %kb_chk_fa
kb_chk_sl:
  %p_lvs = getelementptr inbounds %AstNode, ptr %v_nd, i32 0, i32 1
  %lvs = load i32, ptr %p_lvs, align 4
  %vidx = call i32 @gm_find_slot(ptr %ctx, i32 %lvs, i32 0)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %kb_chk_has, label %done
kb_chk_has:
  %vi64 = sext i32 %vidx to i64
  %hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %vi64
  %hv = load i32, ptr %hp, align 4
  %no_r = icmp eq i32 %hv, 0
  br i1 %no_r, label %kb_set, label %done
kb_set:
  call void @gm_update_var_rng(ptr %ctx, i32 %vidx, i64 0, i64 %hi_v)
  br label %done
kb_chk_fa:
  %v_fa = icmp eq i32 %vk, 36
  br i1 %v_fa, label %kb_fa2, label %done
kb_fa2:
  %p_fab = getelementptr inbounds %AstNode, ptr %v_nd, i32 0, i32 5
  %fab = load ptr, ptr %p_fab, align 8
  %fab_nn = icmp ne ptr %fab, null
  br i1 %fab_nn, label %kb_fa3, label %done
kb_fa3:
  %fabk = load i32, ptr %fab, align 4
  %fab_id = icmp eq i32 %fabk, 4
  br i1 %fab_id, label %kb_fa4, label %done
kb_fa4:
  %p_fas = getelementptr inbounds %AstNode, ptr %fab, i32 0, i32 1
  %fas = load i32, ptr %p_fas, align 4
  %p_nvf = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nvf = load i32, ptr %p_nvf, align 4
  %nvf64 = sext i32 %nvf to i64
  br label %kb_fal
kb_fal:
  %fi = phi i64 [ 0, %kb_fa4 ], [ %nfi, %kb_fan ]
  %fd = icmp sge i64 %fi, %nvf64
  br i1 %fd, label %done, label %kb_fas
kb_fas:
  %fvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fi
  %fv = load i32, ptr %fvp, align 4
  %fm = icmp eq i32 %fv, %fas
  br i1 %fm, label %kb_fah, label %kb_fan
kb_fah:
  %fhp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %fi
  %fhv = load i32, ptr %fhp, align 4
  %fno = icmp eq i32 %fhv, 0
  br i1 %fno, label %kb_faset, label %kb_fan
kb_faset:
  %fi32 = trunc i64 %fi to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %fi32, i64 0, i64 %hi_v)
  br label %kb_fan
kb_fan:
  %nfi = add i64 %fi, 1
  br label %kb_fal
done:
  ret void
}

; =============================================================================
; MLIR Expression Lowering: i32 (integers) & i1 (booleans)
; Returns SSA reg ID (>= 0), or -1 if unsupported (triggers clean CPU fallback).
; =============================================================================
define internal i32 @gm_find_local_idx(ptr %ctx, i32 %sym) {
entry:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %nl64 = sext i32 %nl to i64
  %i0 = sub i64 %nl64, 1
  br label %loop
loop:
  %i = phi i64 [ %i0, %entry ], [ %ni, %next ]
  %done = icmp slt i64 %i, 0
  br i1 %done, label %not_found, label %chk
chk:
  %sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %i
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %hit, label %next
hit:
  %i32 = trunc i64 %i to i32
  ret i32 %i32
next:
  %ni = sub i64 %i, 1
  br label %loop
not_found:
  ret i32 -1
}

define internal void @gm_unbind_locals(ptr %ctx, i32 %old_nl) {
entry:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %cur_nl = load i32, ptr %p_nl, align 4
  %s0 = sext i32 %old_nl to i64
  %e0 = sext i32 %cur_nl to i64
  br label %loop
loop:
  %i = phi i64 [ %s0, %entry ], [ %ni, %step ]
  %d = icmp sge i64 %i, %e0
  br i1 %d, label %done, label %step
step:
  %p = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %i
  store i32 -1, ptr %p, align 4
  %pa = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_var, i64 0, i64 %i
  store i32 0, ptr %pa, align 4
  %pn = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_nxt, i64 0, i64 %i
  store i32 0, ptr %pn, align 4
  %pt = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %i
  store i32 0, ptr %pt, align 4
  %phc = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %i
  store i32 0, ptr %phc, align 4
  %psr = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_rem, i64 0, i64 %i
  store i32 -1, ptr %psr, align 4
  %pop = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %i
  store ptr null, ptr %pop, align 8
  %ni = add i64 %i, 1
  br label %loop
done:
  store i32 %old_nl, ptr %p_nl, align 4
  ret void
}

; Named module instance resolution for AST_MODULE_REF (M!Op / M!Op(args))
define internal ptr @gm_mod_find_submod(ptr %mod, i32 %name_sym) {
entry:
  %n0 = icmp eq ptr %mod, null
  br i1 %n0, label %miss, label %chk
chk:
  %ms = load i32, ptr %mod, align 4
  %eq = icmp eq i32 %ms, %name_sym
  br i1 %eq, label %hit, label %li
hit:
  ret ptr %mod
li:
  %ps = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %subs = load ptr, ptr %ps, align 8
  %pn = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %ns = load i64, ptr %pn, align 8
  br label %l
l:
  %i = phi i64 [ 0, %li ], [ %ni, %n ]
  %d = icmp sge i64 %i, %ns
  br i1 %d, label %miss, label %s
s:
  %sp = getelementptr inbounds ptr, ptr %subs, i64 %i
  %sub = load ptr, ptr %sp, align 8
  %f = call ptr @gm_mod_find_submod(ptr %sub, i32 %name_sym)
  %ok = icmp ne ptr %f, null
  br i1 %ok, label %rf, label %n
rf:
  ret ptr %f
n:
  %ni = add i64 %i, 1
  br label %l
miss:
  ret ptr null
}

define internal ptr @gm_mod_find_instance(ptr %mod, i32 %alias_sym) {
entry:
  %n0 = icmp eq ptr %mod, null
  br i1 %n0, label %miss, label %s0
s0:
  %pi = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %insts = load ptr, ptr %pi, align 8
  %pn = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %ni = load i64, ptr %pn, align 8
  br label %l
l:
  %i = phi i64 [ 0, %s0 ], [ %n1, %n ]
  %d = icmp sge i64 %i, %ni
  br i1 %d, label %subs0, label %s
s:
  %sp = getelementptr inbounds ptr, ptr %insts, i64 %i
  %inst = load ptr, ptr %sp, align 8
  %pa = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 4
  %a64 = load i64, ptr %pa, align 8
  %a32 = trunc i64 %a64 to i32
  %eq = icmp eq i32 %a32, %alias_sym
  br i1 %eq, label %hit, label %n
hit:
  ret ptr %inst
n:
  %n1 = add i64 %i, 1
  br label %l
subs0:
  %ps = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %subs = load ptr, ptr %ps, align 8
  %pns = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %ns = load i64, ptr %pns, align 8
  br label %sl
sl:
  %j = phi i64 [ 0, %subs0 ], [ %nj, %sn ]
  %sd = icmp sge i64 %j, %ns
  br i1 %sd, label %miss, label %ss
ss:
  %ssp = getelementptr inbounds ptr, ptr %subs, i64 %j
  %sub = load ptr, ptr %ssp, align 8
  %f = call ptr @gm_mod_find_instance(ptr %sub, i32 %alias_sym)
  %ok = icmp ne ptr %f, null
  br i1 %ok, label %rf, label %sn
rf:
  ret ptr %f
sn:
  %nj = add i64 %j, 1
  br label %sl
miss:
  ret ptr null
}

define internal i32 @gm_bind_mod_ref(ptr %ctx, ptr %node, i32 %use_next, ptr %out_body, ptr %out_old_mod, ptr %out_old_nl) {
entry:
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %cmod = load ptr, ptr %p_mod, align 8
  store ptr %cmod, ptr %out_old_mod, align 8
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %onl = load i32, ptr %p_nl, align 4
  store i32 %onl, ptr %out_old_nl, align 4
  %rmod = load ptr, ptr @g_gpu_root_mod, align 8
  %p_al = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %al_sym = load i32, ptr %p_al, align 4
  %p_op64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %op64 = load i64, ptr %p_op64, align 8
  %op_sym = trunc i64 %op64 to i32
  %inst0 = call ptr @gm_mod_find_instance(ptr %cmod, i32 %al_sym)
  %h0 = icmp ne ptr %inst0, null
  br i1 %h0, label %got_inst, label %try_root
try_root:
  %inst1 = call ptr @gm_mod_find_instance(ptr %rmod, i32 %al_sym)
  %h1 = icmp ne ptr %inst1, null
  br i1 %h1, label %got_inst, label %fail
got_inst:
  %inst = phi ptr [ %inst0, %entry ], [ %inst1, %try_root ]
  %p_ms = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 1
  %ms = load i32, ptr %p_ms, align 4
  %tmod = call ptr @gm_mod_find_submod(ptr %rmod, i32 %ms)
  %htm = icmp ne ptr %tmod, null
  br i1 %htm, label %find_op, label %fail
find_op:
  %op = call ptr @module_find_op(ptr %tmod, i32 %op_sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %chk_arity, label %fail
chk_arity:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ac = load i64, ptr %p_ac, align 8
  %aok = icmp eq i64 %np, %ac
  br i1 %aok, label %bind_with, label %fail
bind_with:
  ; Bind WITH substitutions (x <- rhs) in caller module context
  %p_wi = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 8
  %wi = load ptr, ptr %p_wi, align 8
  %p_wc = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 9
  %wc = load i64, ptr %p_wc, align 8
  br label %wl
wl:
  %i = phi i64 [ 0, %bind_with ], [ %ni, %wn ]
  %wd = icmp sge i64 %i, %wc
  br i1 %wd, label %bind_args, label %ws
ws:
  %wep = getelementptr inbounds ptr, ptr %wi, i64 %i
  %wen = load ptr, ptr %wep, align 8
  %p_wlhs = getelementptr inbounds %AstNode, ptr %wen, i32 0, i32 1
  %wlhs = load i32, ptr %p_wlhs, align 4
  %p_wrhs = getelementptr inbounds %AstNode, ptr %wen, i32 0, i32 5
  %wrhs = load ptr, ptr %p_wrhs, align 8
  %wrnn = icmp ne ptr %wrhs, null
  br i1 %wrnn, label %ws2, label %wn
ws2:
  %wrk = load i32, ptr %wrhs, align 4
  %wr_id = icmp eq i32 %wrk, 4
  br i1 %wr_id, label %ws_id, label %ws_expr
ws_id:
  %p_wrs = getelementptr inbounds %AstNode, ptr %wrhs, i32 0, i32 1
  %wrs = load i32, ptr %p_wrs, align 4
  %w_same = icmp eq i32 %wrs, %wlhs
  br i1 %w_same, label %wn, label %ws_id2
ws_id2:
  %w_ms = call i1 @gm_has_multi_slots(ptr %ctx, i32 %wrs)
  br i1 %w_ms, label %ws_alias, label %ws_id_chk_set
ws_id_chk_set:
  %w_cs_lo = alloca i64, align 8
  %w_cs_hi = alloca i64, align 8
  %w_iscs = call i32 @gm_find_cset(ptr %ctx, i32 %wrs, ptr %w_cs_lo, ptr %w_cs_hi)
  %w_csb = icmp ne i32 %w_iscs, 0
  %w_int_s = call i32 @intern_str(ptr @.g_int_s, i64 3)
  %w_nat_s = call i32 @intern_str(ptr @.g_nat_s, i64 3)
  %w_bool_s = call i32 @intern_str(ptr @.g_bool_s, i64 7)
  %w_is_in = icmp eq i32 %wrs, %w_int_s
  %w_is_na = icmp eq i32 %wrs, %w_nat_s
  %w_is_bo = icmp eq i32 %wrs, %w_bool_s
  %w_bi0 = or i1 %w_is_in, %w_is_na
  %w_bi1 = or i1 %w_bi0, %w_is_bo
  %w_skip_i32 = or i1 %w_csb, %w_bi1
  br i1 %w_skip_i32, label %ws_op_bind_e, label %ws_expr
ws_op_bind_e:
  %cnl_oe = load i32, ptr %p_nl, align 4
  %fit_oe = icmp slt i32 %cnl_oe, 32
  br i1 %fit_oe, label %ws_op_bind, label %fail_unb
ws_alias:
  %cnl_a = load i32, ptr %p_nl, align 4
  %fit_a = icmp slt i32 %cnl_a, 32
  br i1 %fit_a, label %ws_alias2, label %fail_unb
ws_alias2:
  %cnl_a64 = sext i32 %cnl_a to i64
  %lsp_a = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl_a64
  %avp_a = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_var, i64 0, i64 %cnl_a64
  store i32 %wlhs, ptr %lsp_a, align 4
  store i32 %wrs, ptr %avp_a, align 4
  %cnl_a1 = add i32 %cnl_a, 1
  store i32 %cnl_a1, ptr %p_nl, align 4
  br label %wn
ws_expr:
  %cnl_e = load i32, ptr %p_nl, align 4
  %fit_e = icmp slt i32 %cnl_e, 32
  br i1 %fit_e, label %ws_expr2, label %fail_unb
ws_expr2:
  %r_wv = call i64 @gm_emit_i32(ptr %ctx, ptr %wrhs, i32 %use_next)
  %ok_wv = icmp sge i64 %r_wv, 0
  br i1 %ok_wv, label %ws_expr3, label %ws_op_bind
ws_op_bind:
  %cnl_ob = phi i32 [ %cnl_e, %ws_expr2 ], [ %cnl_oe, %ws_op_bind_e ]
  ; Non-scalar WITH substitution (e.g. Data <- Message set): bind AST node in g_gpu_loc_op_ptr
  %cnl_o64 = sext i32 %cnl_ob to i64
  %lsp_o = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl_o64
  %lrp_o = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cnl_o64
  %opp_o = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %cnl_o64
  store i32 %wlhs, ptr %lsp_o, align 4
  store i64 -1, ptr %lrp_o, align 8
  store ptr %wrhs, ptr %opp_o, align 8
  %cnl_o1 = add i32 %cnl_ob, 1
  store i32 %cnl_o1, ptr %p_nl, align 4
  br label %wn
ws_expr3:
  %cnl_e64 = sext i32 %cnl_e to i64
  %lsp_e = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl_e64
  %lrp_e = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cnl_e64
  store i32 %wlhs, ptr %lsp_e, align 4
  store i64 %r_wv, ptr %lrp_e, align 8
  %cnl_e1 = add i32 %cnl_e, 1
  store i32 %cnl_e1, ptr %p_nl, align 4
  br label %wn
wn:
  %ni = add i64 %i, 1
  br label %wl
bind_args:
  %p_op_ps = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 8
  %op_ps = load ptr, ptr %p_op_ps, align 8
  %p_ca = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  br label %al
al:
  %ai = phi i64 [ 0, %bind_args ], [ %nai, %an ]
  %ad = icmp sge i64 %ai, %ac
  br i1 %ad, label %done, label %as
as:
  %cnl_c = load i32, ptr %p_nl, align 4
  %fit_c = icmp slt i32 %cnl_c, 32
  br i1 %fit_c, label %as2, label %fail_unb
as2:
  %pp_p = getelementptr inbounds i32, ptr %op_ps, i64 %ai
  %psym = load i32, ptr %pp_p, align 4
  %ap_p = getelementptr inbounds ptr, ptr %ca, i64 %ai
  %anode = load ptr, ptr %ap_p, align 8
  %r_av = call i64 @gm_emit_i32(ptr %ctx, ptr %anode, i32 %use_next)
  %ok_av = icmp sge i64 %r_av, 0
  br i1 %ok_av, label %as3, label %fail_unb
as3:
  %cnl_c64 = sext i32 %cnl_c to i64
  %lsp_c = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl_c64
  %lrp_c = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cnl_c64
  store i32 %psym, ptr %lsp_c, align 4
  store i64 %r_av, ptr %lrp_c, align 8
  %cnl_c1 = add i32 %cnl_c, 1
  store i32 %cnl_c1, ptr %p_nl, align 4
  br label %an
an:
  %nai = add i64 %ai, 1
  br label %al
done:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  store ptr %ob, ptr %out_body, align 8
  store ptr %tmod, ptr %p_mod, align 8
  ret i32 0
fail_unb:
  call void @gm_unbind_locals(ptr %ctx, i32 %onl)
  br label %fail
fail:
  ret i32 -1
}

define internal i1 @gm_has_multi_slots(ptr %ctx, i32 %vsym) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %l
l:
  %i = phi i64 [ 0, %entry ], [ %ni, %n ]
  %d = icmp sge i64 %i, %nv64
  br i1 %d, label %no, label %s
s:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %vsym
  %m2 = icmp ne i32 %fs, 0
  %m = and i1 %m1, %m2
  br i1 %m, label %yes, label %n
n:
  %ni = add i64 %i, 1
  br label %l
yes:
  ret i1 true
no:
  ret i1 false
}

define internal i32 @gm_resolve_var_alias(ptr %ctx, i32 %sym, ptr %io_use_next) {
entry:
  %li = call i32 @gm_find_local_idx(ptr %ctx, i32 %sym)
  %hl = icmp sge i32 %li, 0
  br i1 %hl, label %chk, label %ret_orig
chk:
  %li64 = sext i32 %li to i64
  %ap = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_var, i64 0, i64 %li64
  %av = load i32, ptr %ap, align 4
  %ha = icmp ne i32 %av, 0
  br i1 %ha, label %hit, label %ret_orig
hit:
  %np = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_nxt, i64 0, i64 %li64
  %an = load i32, ptr %np, align 4
  %cur_un = load i32, ptr %io_use_next, align 4
  %new_un = or i32 %cur_un, %an
  store i32 %new_un, ptr %io_use_next, align 4
  ret i32 %av
ret_orig:
  ret i32 %sym
}

; Bind all 0-arg LET definitions into ctx->local_syms/local_regs (supporting scalar/bool & set exprs)
define internal i32 @gm_bind_let_defs(ptr %ctx, ptr %let_node, i32 %use_next, ptr %out_old_nl) {
entry:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %old_nl = load i32, ptr %p_nl, align 4
  store i32 %old_nl, ptr %out_old_nl, align 4
  %p_it = getelementptr inbounds %AstNode, ptr %let_node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %let_node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %d = icmp sge i64 %i, %cnt
  br i1 %d, label %ok, label %step
step:
  %dp = getelementptr inbounds ptr, ptr %it, i64 %i
  %def = load ptr, ptr %dp, align 8
  %dk = load i32, ptr %def, align 4
  %is_op = icmp eq i32 %dk, 42
  br i1 %is_op, label %chk_np, label %fail_unb
chk_np:
  %p_np = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %chk_sp, label %chk_sp_op
chk_sp_op:
  %cnl_op = load i32, ptr %p_nl, align 4
  %fits_op = icmp slt i32 %cnl_op, 32
  br i1 %fits_op, label %store_let_op, label %fail_unb
store_let_op:
  %p_dsym_op = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %dsym_op = load i32, ptr %p_dsym_op, align 4
  %cnl64_op = sext i32 %cnl_op to i64
  %lsp_op = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl64_op
  store i32 %dsym_op, ptr %lsp_op, align 4
  %lrp_op = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cnl64_op
  store i64 -1, ptr %lrp_op, align 8
  %lop_op = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %cnl64_op
  store ptr %def, ptr %lop_op, align 8
  %cnl1_op = add i32 %cnl_op, 1
  store i32 %cnl1_op, ptr %p_nl, align 4
  br label %next
chk_sp:
  %cnl = load i32, ptr %p_nl, align 4
  %fits = icmp slt i32 %cnl, 32
  br i1 %fits, label %eval_def, label %fail_unb
eval_def:
  %p_dsym = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %dsym = load i32, ptr %p_dsym, align 4
  %p_db = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %dbk = load i32, ptr %db, align 4
  %db_is_ex = icmp eq i32 %dbk, 37
  %db_is_fd = icmp eq i32 %dbk, 34
  %db_is_sp = or i1 %db_is_ex, %db_is_fd
  br i1 %db_is_sp, label %store_let_ex, label %eval_def_v
store_let_ex:
  %cnl64_e = sext i32 %cnl to i64
  %lsp_e = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl64_e
  store i32 %dsym, ptr %lsp_e, align 4
  %lrp_e = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cnl64_e
  store i64 -1, ptr %lrp_e, align 8
  %lop_e = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %cnl64_e
  store ptr %db, ptr %lop_e, align 8
  %cnl1_e = add i32 %cnl, 1
  store i32 %cnl1_e, ptr %p_nl, align 4
  br label %next
eval_def_v:
  %is_se = call i1 @gm_is_set_expr(ptr %ctx, ptr %db, i32 0)
  br i1 %is_se, label %eval_set, label %eval_i32
eval_set:
  %sref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %db, i32 0)
  %sref_t = icmp slt i32 %sref0, 0
  br i1 %sref_t, label %eval_set_pop, label %eval_set_m
eval_set_pop:
  %tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %tcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %db, i32 128, i32 0)
  %tcp_n = load i32, ptr %tcp, align 4
  %tcp_z = icmp eq i32 %tcp_n, 0
  br i1 %tcp_z, label %eval_set_scan, label %eval_set_m
eval_set_scan:
  %p_es_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %es_nv = load i32, ptr %p_es_nv, align 4
  %es_nv64 = sext i32 %es_nv to i64
  br label %eval_set_sl
eval_set_sl:
  %esi = phi i64 [ 0, %eval_set_scan ], [ %nesi, %eval_set_sn ]
  %esd = icmp sge i64 %esi, %es_nv64
  br i1 %esd, label %eval_set_m, label %eval_set_ss
eval_set_ss:
  %es_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %esi
  %es_isv = load i32, ptr %es_isp, align 4
  %es_is = icmp ne i32 %es_isv, 0
  br i1 %es_is, label %eval_set_sh, label %eval_set_sn
eval_set_sh:
  %sref_f = trunc i64 %esi to i32
  br label %eval_set_m
eval_set_sn:
  %nesi = add i64 %esi, 1
  br label %eval_set_sl
eval_set_m:
  %sref = phi i32 [ %sref0, %eval_set ], [ 128, %eval_set_pop ], [ 128, %eval_set_sl ], [ %sref_f, %eval_set_sh ]
  %r_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %db, i32 %use_next, i32 %sref)
  %ok_sm = icmp sge i64 %r_sm, 0
  br i1 %ok_sm, label %store_loc, label %fail_unb
eval_i32:
  %r_iv = call i64 @gm_emit_i32(ptr %ctx, ptr %db, i32 %use_next)
  %ok_iv = icmp sge i64 %r_iv, 0
  br i1 %ok_iv, label %store_loc, label %fail_unb
store_loc:
  %r_v = phi i64 [ %r_sm, %eval_set_m ], [ %r_iv, %eval_i32 ]
  %ss_v0 = phi i32 [ %sref, %eval_set_m ], [ -1, %eval_i32 ]
  %pk_ss = load i32, ptr @g_gpu_pk_tup_set_slot, align 4
  %pk_ss_ok = icmp sge i32 %pk_ss, 0
  %ss_neg = icmp slt i32 %ss_v0, 0
  %db_fa = icmp eq i32 %dbk, 36
  %use_pk1 = and i1 %db_fa, %pk_ss_ok
  %use_pk = and i1 %use_pk1, %ss_neg
  %ss_v = select i1 %use_pk, i32 %pk_ss, i32 %ss_v0
  %cnl64 = sext i32 %cnl to i64
  %lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cnl64
  store i32 %dsym, ptr %lsp, align 4
  %lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cnl64
  store i64 %r_v, ptr %lrp, align 8
  %lss = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %cnl64
  store i32 %ss_v, ptr %lss, align 4
  %cnl1 = add i32 %cnl, 1
  store i32 %cnl1, ptr %p_nl, align 4
  br label %next
next:
  %ni = add i64 %i, 1
  br label %loop
ok:
  ret i32 0
fail_unb:
  call void @gm_unbind_locals(ptr %ctx, i32 %old_nl)
  ret i32 -1
}

; Static condition folder for RECURSIVE operator unrolling:
; Returns 1 if statically TRUE, 0 if statically FALSE, -1 if runtime/dynamic.
define internal i32 @gm_is_empty_set_node(ptr %node) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %no, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_se = icmp eq i32 %k, 23
  br i1 %is_se, label %chk_c, label %no
chk_c:
  %pc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %c = load i64, ptr %pc, align 8
  %z = icmp eq i64 %c, 0
  %r = zext i1 %z to i32
  ret i32 %r
no:
  ret i32 0
}

define internal i32 @gm_is_zero_rem_set(ptr %ctx, ptr %node) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %no, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %no
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %li = call i32 @gm_find_local_idx(ptr %ctx, i32 %s)
  %hli = icmp sge i32 %li, 0
  br i1 %hli, label %chk_rem, label %no
chk_rem:
  %li64 = sext i32 %li to i64
  %rp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_rem, i64 0, i64 %li64
  %rv = load i32, ptr %rp, align 4
  %z = icmp eq i32 %rv, 0
  %r = zext i1 %z to i32
  ret i32 %r
no:
  ret i32 0
}

define internal i32 @gm_fold_cond_static(ptr %ctx, ptr %cond) {
entry:
  %n0 = icmp eq ptr %cond, null
  br i1 %n0, label %dyn, label %sw
sw:
  %k = load i32, ptr %cond, align 4
  %is_b = icmp eq i32 %k, 2
  br i1 %is_b, label %do_b, label %chk_un
do_b:
  %piv = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 4
  %iv = load i64, ptr %piv, align 8
  %nz = icmp ne i64 %iv, 0
  %bv = zext i1 %nz to i32
  ret i32 %bv
chk_un:
  %is_un = icmp eq i32 %k, 10
  br i1 %is_un, label %do_un, label %chk_bin
do_un:
  %puo = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 1
  %uo = load i32, ptr %puo, align 4
  %is_not = icmp eq i32 %uo, 0
  br i1 %is_not, label %do_not, label %dyn
do_not:
  %pc0 = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %sub = call i32 @gm_fold_cond_static(ptr %ctx, ptr %c0)
  %ok_s = icmp sge i32 %sub, 0
  br i1 %ok_s, label %flip, label %dyn
flip:
  %fl = xor i32 %sub, 1
  ret i32 %fl
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_q_st
chk_q_st:
  ; Static quantifier folding: \A x \in D : P(x) / \E x \in D : P(x) over constant range D
  %is_qs = icmp eq i32 %k, 20
  br i1 %is_qs, label %do_q_st, label %dyn
do_q_st:
  %p_qaux = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 1
  %qaux = load i32, ptr %p_qaux, align 4
  %q_is_fa = icmp eq i32 %qaux, 0
  %q_is_ex = icmp eq i32 %qaux, 1
  %q_ok_a = or i1 %q_is_fa, %q_is_ex
  %p_qbc = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 9
  %qbc = load i64, ptr %p_qbc, align 8
  %q_bc1 = icmp eq i64 %qbc, 1
  %q_ok1 = and i1 %q_ok_a, %q_bc1
  br i1 %q_ok1, label %do_q_st2, label %dyn
do_q_st2:
  %p_qbi = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 8
  %qbi = load ptr, ptr %p_qbi, align 8
  %qb0 = load ptr, ptr %qbi, align 8
  %p_qbs = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 1
  %qbs = load i32, ptr %p_qbs, align 4
  %q_has_s = icmp ne i32 %qbs, 0
  br i1 %q_has_s, label %do_q_st3, label %dyn
do_q_st3:
  %p_qbd = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %qbd = load ptr, ptr %p_qbd, align 8
  %q_lo_p = alloca i64, align 8
  %q_hi_p = alloca i64, align 8
  %q_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %qbd, ptr %q_lo_p, ptr %q_hi_p, i32 0)
  %q_db = icmp ne i32 %q_dok, 0
  br i1 %q_db, label %do_q_st4, label %dyn
do_q_st4:
  %q_lo = load i64, ptr %q_lo_p, align 8
  %q_hi = load i64, ptr %q_hi_p, align 8
  %q_sp = sub i64 %q_hi, %q_lo
  %q_spok = icmp sle i64 %q_sp, 64
  %p_qnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %q_nl = load i32, ptr %p_qnl, align 4
  %q_nlok = icmp slt i32 %q_nl, 32
  %q_go = and i1 %q_spok, %q_nlok
  br i1 %q_go, label %do_q_stl0, label %dyn
do_q_stl0:
  %p_qbdy = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 5
  %qbdy = load ptr, ptr %p_qbdy, align 8
  %q_nl64 = sext i32 %q_nl to i64
  %q_nl1 = add i32 %q_nl, 1
  %q_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %q_nl64
  %q_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %q_nl64
  %q_hcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %q_nl64
  %q_cvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %q_nl64
  store i32 %qbs, ptr %q_lsp, align 4
  store i64 0, ptr %q_lrp, align 8
  store i32 1, ptr %q_hcp, align 4
  store i32 %q_nl1, ptr %p_qnl, align 4
  br label %do_q_stl
do_q_stl:
  %q_v = phi i64 [ %q_lo, %do_q_stl0 ], [ %nq_v, %do_q_stn ]
  %q_d = icmp sgt i64 %q_v, %q_hi
  br i1 %q_d, label %do_q_stdone, label %do_q_sts
do_q_sts:
  store i64 %q_v, ptr %q_cvp, align 8
  %q_pv = call i32 @gm_fold_cond_static(ptr %ctx, ptr %qbdy)
  %q_isdyn = icmp slt i32 %q_pv, 0
  br i1 %q_isdyn, label %do_q_stdyn, label %do_q_stchk
do_q_stchk:
  %q_stop_val = select i1 %q_is_fa, i32 0, i32 1
  %q_stop = icmp eq i32 %q_pv, %q_stop_val
  br i1 %q_stop, label %do_q_stshort, label %do_q_stn
do_q_stn:
  %nq_v = add i64 %q_v, 1
  br label %do_q_stl
do_q_stshort:
  call void @gm_unbind_locals(ptr %ctx, i32 %q_nl)
  ret i32 %q_stop_val
do_q_stdone:
  call void @gm_unbind_locals(ptr %ctx, i32 %q_nl)
  %q_fin = select i1 %q_is_fa, i32 1, i32 0
  ret i32 %q_fin
do_q_stdyn:
  call void @gm_unbind_locals(ptr %ctx, i32 %q_nl)
  ret i32 -1
do_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pl = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 5
  %bl = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %cond, i32 0, i32 6
  %brn = load ptr, ptr %pr, align 8
  ; Check static integer comparisons (e.g. n = 0, n <= 1)
  %lv_p = alloca i64, align 8
  %rv_p = alloca i64, align 8
  %fl_ok = call i32 @gm_fold_int(ptr %ctx, ptr %bl, ptr %lv_p)
  %fr_ok = call i32 @gm_fold_int(ptr %ctx, ptr %brn, ptr %rv_p)
  %both_f = and i32 %fl_ok, %fr_ok
  %both_b = icmp ne i32 %both_f, 0
  br i1 %both_b, label %cmp_int, label %chk_emp_set
cmp_int:
  %lv = load i64, ptr %lv_p, align 8
  %rv = load i64, ptr %rv_p, align 8
  switch i32 %bo, label %dyn [
    i32 5,  label %c_eq
    i32 6,  label %c_ne
    i32 7,  label %c_lt
    i32 8,  label %c_le
    i32 9,  label %c_gt
    i32 10, label %c_ge
  ]
c_eq:
  %b_eq = icmp eq i64 %lv, %rv
  %r_eq = zext i1 %b_eq to i32
  ret i32 %r_eq
c_ne:
  %b_ne = icmp ne i64 %lv, %rv
  %r_ne = zext i1 %b_ne to i32
  ret i32 %r_ne
c_lt:
  %b_lt = icmp slt i64 %lv, %rv
  %r_lt = zext i1 %b_lt to i32
  ret i32 %r_lt
c_le:
  %b_le = icmp sle i64 %lv, %rv
  %r_le = zext i1 %b_le to i32
  ret i32 %r_le
c_gt:
  %b_gt = icmp sgt i64 %lv, %rv
  %r_gt = zext i1 %b_gt to i32
  ret i32 %r_gt
c_ge:
  %b_ge = icmp sge i64 %lv, %rv
  %r_ge = zext i1 %b_ge to i32
  ret i32 %r_ge
chk_emp_set:
  ; Check S = {} or {} = S (and /=) when S has remaining cardinality bound 0
  %is_eq_s = icmp eq i32 %bo, 5
  %is_ne_s = icmp eq i32 %bo, 6
  %is_en_s = or i1 %is_eq_s, %is_ne_s
  br i1 %is_en_s, label %chk_emp2, label %dyn
chk_emp2:
  ; Check local tuple s = <<>> or <<>> = s (and /=) when s has g_gpu_loc_tup_k != 0 (-1 = empty, >0 = non-empty)
  %lt_lk = load i32, ptr %bl, align 4
  %lt_rk = load i32, ptr %brn, align 4
  %lt_l_id = icmp eq i32 %lt_lk, 4
  %lt_r_tp = icmp eq i32 %lt_rk, 26
  %lt_p1 = and i1 %lt_l_id, %lt_r_tp
  br i1 %lt_p1, label %chk_ltup_r, label %chk_emp_set2
chk_ltup_r:
  %lt_rpc = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %lt_rcnt = load i64, ptr %lt_rpc, align 8
  %lt_remp = icmp eq i64 %lt_rcnt, 0
  br i1 %lt_remp, label %chk_ltup_l, label %chk_emp_set2
chk_ltup_l:
  %lt_lps = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %lt_ls = load i32, ptr %lt_lps, align 4
  %lt_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %lt_ls)
  %lt_hli = icmp sge i32 %lt_li, 0
  br i1 %lt_hli, label %chk_ltup_k, label %chk_emp_set2
chk_ltup_k:
  %lt_li64 = sext i32 %lt_li to i64
  %lt_kp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %lt_li64
  %lt_kv = load i32, ptr %lt_kp, align 4
  %lt_is_em = icmp eq i32 %lt_kv, -1
  br i1 %lt_is_em, label %ret_emp, label %chk_ltup_ne
chk_ltup_ne:
  %lt_is_ne = icmp sgt i32 %lt_kv, 0
  br i1 %lt_is_ne, label %ret_nemp, label %chk_emp_set2
ret_nemp:
  %res_ne = select i1 %is_eq_s, i32 0, i32 1
  ret i32 %res_ne
chk_emp_set2:
  %l_zr = call i32 @gm_is_zero_rem_set(ptr %ctx, ptr %bl)
  %r_em = call i32 @gm_is_empty_set_node(ptr %brn)
  %p1 = and i32 %l_zr, %r_em
  %r_zr = call i32 @gm_is_zero_rem_set(ptr %ctx, ptr %brn)
  %l_em = call i32 @gm_is_empty_set_node(ptr %bl)
  %p2 = and i32 %r_zr, %l_em
  %any_p = or i32 %p1, %p2
  %is_z = icmp ne i32 %any_p, 0
  br i1 %is_z, label %ret_emp, label %dyn
ret_emp:
  %res_e = select i1 %is_eq_s, i32 1, i32 0
  ret i32 %res_e
dyn:
  ret i32 -1
}

define internal i32 @gm_bind_call_args(ptr %ctx, ptr %call_node, i32 %use_next, ptr %out_body, ptr %out_old_nl) {
entry:
  %cd_now = load i32, ptr @g_gpu_call_depth, align 4
  %cd_ok = icmp slt i32 %cd_now, 16
  br i1 %cd_ok, label %cd_pass, label %fail
cd_pass:
  %p_cs = getelementptr inbounds %AstNode, ptr %call_node, i32 0, i32 1
  %cs = load i32, ptr %p_cs, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  ; Check higher-order local op binding (LAMBDA / op parameter) before module lookup
  %ho_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %cs)
  %ho_has = icmp sge i32 %ho_li, 0
  br i1 %ho_has, label %chk_ho_op, label %mod_op_lk
chk_ho_op:
  %ho_li64 = sext i32 %ho_li to i64
  %ho_opp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %ho_li64
  %ho_op = load ptr, ptr %ho_opp, align 8
  %ho_nn = icmp ne ptr %ho_op, null
  br i1 %ho_nn, label %chk_arity, label %mod_op_lk
mod_op_lk:
  %op_m = call ptr @module_find_op(ptr %mod, i32 %cs)
  %hop = icmp ne ptr %op_m, null
  br i1 %hop, label %chk_arity, label %cfg_op_lk
cfg_op_lk:
  ; Resolve .cfg CONSTANT op substitution (e.g. Send <- MCSend, Reply <- MCReply)
  %p_ccfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %ccfg = load ptr, ptr %p_ccfg, align 8
  %p_cca = getelementptr inbounds %Config, ptr %ccfg, i32 0, i32 8
  %cca = load ptr, ptr %p_cca, align 8
  %p_cnc = getelementptr inbounds %Config, ptr %ccfg, i32 0, i32 9
  %cnc = load i64, ptr %p_cnc, align 8
  br label %cfg_op_l
cfg_op_l:
  %coi = phi i64 [ 0, %cfg_op_lk ], [ %ncoi, %cfg_op_n ]
  %cod = icmp sge i64 %coi, %cnc
  br i1 %cod, label %fail, label %cfg_op_s
cfg_op_s:
  %cosp = getelementptr inbounds ptr, ptr %cca, i64 %coi
  %cosn = load ptr, ptr %cosp, align 8
  %co_lp = getelementptr inbounds %AstNode, ptr %cosn, i32 0, i32 1
  %co_ls = load i32, ptr %co_lp, align 4
  %co_m = icmp eq i32 %co_ls, %cs
  br i1 %co_m, label %cfg_op_h, label %cfg_op_n
cfg_op_h:
  %co_rp = getelementptr inbounds %AstNode, ptr %cosn, i32 0, i32 5
  %co_rn = load ptr, ptr %co_rp, align 8
  %co_rnn = icmp ne ptr %co_rn, null
  br i1 %co_rnn, label %cfg_op_h2, label %fail
cfg_op_h2:
  %co_rk = load i32, ptr %co_rn, align 4
  %co_rid = icmp eq i32 %co_rk, 4
  br i1 %co_rid, label %cfg_op_h3, label %fail
cfg_op_h3:
  %co_rsp = getelementptr inbounds %AstNode, ptr %co_rn, i32 0, i32 1
  %co_rs = load i32, ptr %co_rsp, align 4
  %op_cfg = call ptr @module_find_op(ptr %mod, i32 %co_rs)
  %hop_cfg = icmp ne ptr %op_cfg, null
  br i1 %hop_cfg, label %chk_arity, label %fail
cfg_op_n:
  %ncoi = add i64 %coi, 1
  br label %cfg_op_l
chk_arity:
  %op = phi ptr [ %ho_op, %chk_ho_op ], [ %op_m, %mod_op_lk ], [ %op_cfg, %cfg_op_h3 ]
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
  %fits = icmp sle i64 %tot_nl, 32
  br i1 %fits, label %eval_args, label %fail
eval_args:
  %aregs = alloca [8 x i64], align 8
  %assets = alloca [8 x i32], align 4
  %aalias_v = alloca [8 x i32], align 4
  %aalias_n = alloca [8 x i32], align 4
  %ahc = alloca [8 x i32], align 4
  %acv = alloca [8 x i64], align 8
  %arem = alloca [8 x i32], align 4
  %aop_p = alloca [8 x ptr], align 8
  %atup_k = alloca [8 x i32], align 4
  %atup_r = alloca [32 x i64], align 8
  br label %ea_loop
ea_loop:
  %ei = phi i64 [ 0, %eval_args ], [ %nei, %ea_ok ]
  %ed = icmp sge i64 %ei, %ac
  br i1 %ed, label %push_loop, label %ea_step
ea_step:
  %asp = getelementptr inbounds ptr, ptr %ca, i64 %ei
  %anode = load ptr, ptr %asp, align 8
  ; Check for LAMBDA (AST_OP_DEF = 42) higher-order argument
  %ank = load i32, ptr %anode, align 4
  %an_is_lam = icmp eq i32 %ank, 42
  br i1 %an_is_lam, label %ea_is_ho, label %ea_chk_tup
ea_chk_tup:
  %an_is_tup = icmp eq i32 %ank, 26
  br i1 %an_is_tup, label %ea_tup_go, label %ea_chk_tail
ea_chk_tail:
  ; Support Tail(s) where s is a local tuple variable (produces length k-1, or -1 if empty)
  %an_is_cl = icmp eq i32 %ank, 40
  br i1 %an_is_cl, label %ea_chk_tail2, label %ea_chk_pr
ea_chk_tail2:
  %at_cs_p = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 1
  %at_cs = load i32, ptr %at_cs_p, align 4
  %at_tsym = call i32 @intern_str(ptr @.g_tail_s, i64 4)
  %at_ist = icmp eq i32 %at_cs, %at_tsym
  br i1 %at_ist, label %ea_chk_tail3, label %ea_chk_pr
ea_chk_tail3:
  %at_ac_p = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 9
  %at_ac = load i64, ptr %at_ac_p, align 8
  %at_ac1 = icmp eq i64 %at_ac, 1
  br i1 %at_ac1, label %ea_chk_tail4, label %ea_chk_pr
ea_chk_tail4:
  %at_ai_p = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 8
  %at_ai = load ptr, ptr %at_ai_p, align 8
  %at_a0 = load ptr, ptr %at_ai, align 8
  %at_a0k = load i32, ptr %at_a0, align 4
  %at_a0id = icmp eq i32 %at_a0k, 4
  br i1 %at_a0id, label %ea_chk_tail5, label %ea_chk_pr
ea_chk_tail5:
  %at_a0sp = getelementptr inbounds %AstNode, ptr %at_a0, i32 0, i32 1
  %at_a0s = load i32, ptr %at_a0sp, align 4
  %at_tli = call i32 @gm_find_local_idx(ptr %ctx, i32 %at_a0s)
  %at_htli = icmp sge i32 %at_tli, 0
  br i1 %at_htli, label %ea_chk_tail6, label %ea_chk_pr
ea_chk_tail6:
  %at_tli64 = sext i32 %at_tli to i64
  %at_tkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %at_tli64
  %at_tk32 = load i32, ptr %at_tkp, align 4
  %at_tkgt0 = icmp sgt i32 %at_tk32, 0
  br i1 %at_tkgt0, label %ea_tail_do, label %ea_chk_pr
ea_tail_do:
  %at_nk32 = sub i32 %at_tk32, 1
  %at_nk_z = icmp eq i32 %at_nk32, 0
  %at_nk_fin = select i1 %at_nk_z, i32 -1, i32 %at_nk32
  %at_nk64 = sext i32 %at_nk32 to i64
  %at_sbase = shl i64 %at_tli64, 2
  %at_dbase = shl i64 %ei, 2
  br label %ea_tail_l
ea_tail_l:
  %att_i = phi i64 [ 0, %ea_tail_do ], [ %natt_i, %ea_tail_s ]
  %att_d = icmp sge i64 %att_i, %at_nk64
  br i1 %att_d, label %ea_tail_done, label %ea_tail_s
ea_tail_s:
  %att_si0 = add i64 %att_i, 1
  %att_si = add i64 %at_sbase, %att_si0
  %att_sp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %att_si
  %att_rg = load i64, ptr %att_sp, align 8
  %att_di = add i64 %at_dbase, %att_i
  %att_dp = getelementptr inbounds [32 x i64], ptr %atup_r, i64 0, i64 %att_di
  store i64 %att_rg, ptr %att_dp, align 8
  %natt_i = add i64 %att_i, 1
  br label %ea_tail_l
ea_tail_done:
  br label %ea_ok
ea_tup_go:
  %at_tn = phi ptr [ %anode, %ea_chk_tup ], [ %an_mob, %ea_chk_hom_tup2 ]
  %at_pit = getelementptr inbounds %AstNode, ptr %at_tn, i32 0, i32 8
  %at_it = load ptr, ptr %at_pit, align 8
  %at_pcnt = getelementptr inbounds %AstNode, ptr %at_tn, i32 0, i32 9
  %at_cnt = load i64, ptr %at_pcnt, align 8
  %at_ok1 = icmp sge i64 %at_cnt, 1
  %at_ok2 = icmp sle i64 %at_cnt, 4
  %at_ok = and i1 %at_ok1, %at_ok2
  br i1 %at_ok, label %ea_tup_l0, label %ea_chk_pr
ea_tup_l0:
  %at_base = shl i64 %ei, 2
  br label %ea_tup_l
ea_tup_l:
  %ati = phi i64 [ 0, %ea_tup_l0 ], [ %nati, %ea_tup_n ]
  %atd = icmp sge i64 %ati, %at_cnt
  br i1 %atd, label %ea_tup_done, label %ea_tup_s
ea_tup_s:
  %at_ep = getelementptr inbounds ptr, ptr %at_it, i64 %ati
  %at_en = load ptr, ptr %at_ep, align 8
  %at_rg = call i64 @gm_emit_i32(ptr %ctx, ptr %at_en, i32 %use_next)
  %at_rok = icmp sge i64 %at_rg, 0
  br i1 %at_rok, label %ea_tup_n, label %fail
ea_tup_n:
  %at_idx = add i64 %at_base, %ati
  %at_rp = getelementptr inbounds [32 x i64], ptr %atup_r, i64 0, i64 %at_idx
  store i64 %at_rg, ptr %at_rp, align 8
  %nati = add i64 %ati, 1
  br label %ea_tup_l
ea_tup_done:
  %at_k32 = trunc i64 %at_cnt to i32
  br label %ea_ok
ea_is_ho:
  br label %ea_ok
ea_chk_pr:
  ; Check if argument is a multi-slot function/record state var (or forwarded alias)
  %an_is_pr = icmp eq i32 %ank, 5
  br i1 %an_is_pr, label %ea_unw_pr, label %ea_chk_id
ea_unw_pr:
  %p_anpc = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 5
  %anpc = load ptr, ptr %p_anpc, align 8
  br label %ea_chk_id
ea_chk_id:
  %an_base = phi ptr [ %anode, %ea_chk_pr ], [ %anpc, %ea_unw_pr ]
  %an_un0 = phi i32 [ %use_next, %ea_chk_pr ], [ 1, %ea_unw_pr ]
  %an_bk = load i32, ptr %an_base, align 4
  %an_is_id = icmp eq i32 %an_bk, 4
  br i1 %an_is_id, label %ea_chk_ms, label %ea_chk_set
ea_chk_ms:
  %p_ans = getelementptr inbounds %AstNode, ptr %an_base, i32 0, i32 1
  %ans0 = load i32, ptr %p_ans, align 4
  ; Check if ident is a parameterized module op or forwarded higher-order op local
  %an_hli = call i32 @gm_find_local_idx(ptr %ctx, i32 %ans0)
  %an_hhas = icmp sge i32 %an_hli, 0
  br i1 %an_hhas, label %ea_chk_hol, label %ea_chk_hom
ea_chk_hol:
  %an_hli64 = sext i32 %an_hli to i64
  %an_hopp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %an_hli64
  %an_hop = load ptr, ptr %an_hopp, align 8
  %an_hnn = icmp ne ptr %an_hop, null
  br i1 %an_hnn, label %ea_is_ho_fwd, label %ea_chk_ltup
ea_chk_ltup:
  %an_ltkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %an_hli64
  %an_ltk = load i32, ptr %an_ltkp, align 4
  %an_has_lt = icmp ne i32 %an_ltk, 0
  br i1 %an_has_lt, label %ea_ltup_do, label %ea_chk_ms2
ea_ltup_do:
  %an_lt_gt0 = icmp sgt i32 %an_ltk, 0
  %an_lt_n = select i1 %an_lt_gt0, i32 %an_ltk, i32 0
  %an_lt_n64 = sext i32 %an_lt_n to i64
  %an_lt_sb = shl i64 %an_hli64, 2
  %an_lt_db = shl i64 %ei, 2
  br label %ea_ltup_l
ea_ltup_l:
  %alti = phi i64 [ 0, %ea_ltup_do ], [ %nalti, %ea_ltup_s ]
  %altd = icmp sge i64 %alti, %an_lt_n64
  br i1 %altd, label %ea_ltup_done, label %ea_ltup_s
ea_ltup_s:
  %alt_si = add i64 %an_lt_sb, %alti
  %alt_sp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %alt_si
  %alt_rg = load i64, ptr %alt_sp, align 8
  %alt_di = add i64 %an_lt_db, %alti
  %alt_dp = getelementptr inbounds [32 x i64], ptr %atup_r, i64 0, i64 %alt_di
  store i64 %alt_rg, ptr %alt_dp, align 8
  %nalti = add i64 %alti, 1
  br label %ea_ltup_l
ea_ltup_done:
  br label %ea_ok
ea_is_ho_fwd:
  br label %ea_ok
ea_chk_hom:
  %an_mop = call ptr @module_find_op(ptr %mod, i32 %ans0)
  %an_mnn = icmp ne ptr %an_mop, null
  br i1 %an_mnn, label %ea_chk_hom2, label %ea_chk_ms2
ea_chk_hom2:
  %an_mpnp = getelementptr inbounds %AstNode, ptr %an_mop, i32 0, i32 9
  %an_mnp = load i64, ptr %an_mpnp, align 8
  %an_mgt0 = icmp sgt i64 %an_mnp, 0
  br i1 %an_mgt0, label %ea_is_ho_mod, label %ea_chk_hom_tup
ea_chk_hom_tup:
  %an_mobp = getelementptr inbounds %AstNode, ptr %an_mop, i32 0, i32 5
  %an_mob = load ptr, ptr %an_mobp, align 8
  %an_mob_nn = icmp ne ptr %an_mob, null
  br i1 %an_mob_nn, label %ea_chk_hom_tup2, label %ea_chk_ms2
ea_chk_hom_tup2:
  %an_mobk = load i32, ptr %an_mob, align 4
  %an_mob_t = icmp eq i32 %an_mobk, 26
  br i1 %an_mob_t, label %ea_tup_go, label %ea_chk_ms2
ea_is_ho_mod:
  br label %ea_ok
ea_chk_ms2:
  %an_un_p = alloca i32, align 4
  store i32 %an_un0, ptr %an_un_p, align 4
  %ans = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %ans0, ptr %an_un_p)
  %is_ms = call i1 @gm_has_multi_slots(ptr %ctx, i32 %ans)
  br i1 %is_ms, label %ea_is_alias, label %ea_chk_ss_al
ea_chk_ss_al:
  ; Single-slot state var passed as primed (x') or uninitialized in Init (XInit(x)) -> pass as variable alias!
  %ss_sl = call i32 @gm_find_slot(ptr %ctx, i32 %ans, i32 0)
  %ss_ok = icmp sge i32 %ss_sl, 0
  br i1 %ss_ok, label %ea_chk_ss_al2, label %ea_chk_set
ea_chk_ss_al2:
  %ss_un = load i32, ptr %an_un_p, align 4
  %ss_is_pr = icmp ne i32 %ss_un, 0
  br i1 %ss_is_pr, label %ea_is_alias, label %ea_chk_ss_al3
ea_chk_ss_al3:
  %ss_sl64 = sext i32 %ss_sl to i64
  %ss_csp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %ss_sl64
  %ss_cs = load i64, ptr %ss_csp, align 8
  %ss_uninit = icmp slt i64 %ss_cs, 0
  br i1 %ss_uninit, label %ea_is_alias, label %ea_chk_set
ea_is_alias:
  %an_un_fin = load i32, ptr %an_un_p, align 4
  br label %ea_ok
ea_chk_set:
  %a_is_set = call i1 @gm_is_set_expr(ptr %ctx, ptr %anode, i32 0)
  br i1 %a_is_set, label %ea_set, label %ea_i32
ea_set:
  %aref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %anode, i32 0)
  %aref_t = icmp slt i32 %aref0, 0
  br i1 %aref_t, label %ea_set_pop, label %ea_set_m
ea_set_pop:
  %atcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %atcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %anode, i32 128, i32 0)
  br label %ea_set_m
ea_set_m:
  %aref = phi i32 [ %aref0, %ea_set ], [ 128, %ea_set_pop ]
  %areg_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %anode, i32 %use_next, i32 %aref)
  %aok_s = icmp sge i64 %areg_s, 0
  br i1 %aok_s, label %ea_set_rem, label %fail
ea_set_rem:
  ; Compute remaining cardinality bound for recursive set-fold termination (S \ {x} decrements rem by 1)
  %aref64 = sext i32 %aref to i64
  %asrcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %aref64
  %asr_def = load i32, ptr %asrcp, align 4
  %sr_k = load i32, ptr %anode, align 4
  %sr_bin = icmp eq i32 %sr_k, 11
  br i1 %sr_bin, label %ea_sr_b, label %ea_ok
ea_sr_b:
  %sr_pbo = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 1
  %sr_bo = load i32, ptr %sr_pbo, align 4
  %sr_sm = icmp eq i32 %sr_bo, 23
  br i1 %sr_sm, label %ea_sr_l, label %ea_ok
ea_sr_l:
  %sr_pl = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 5
  %sr_l = load ptr, ptr %sr_pl, align 8
  %sr_lnn = icmp ne ptr %sr_l, null
  br i1 %sr_lnn, label %ea_sr_l2, label %ea_ok
ea_sr_l2:
  %sr_lk = load i32, ptr %sr_l, align 4
  %sr_lid = icmp eq i32 %sr_lk, 4
  br i1 %sr_lid, label %ea_sr_l3, label %ea_ok
ea_sr_l3:
  %sr_pls = getelementptr inbounds %AstNode, ptr %sr_l, i32 0, i32 1
  %sr_ls = load i32, ptr %sr_pls, align 4
  %sr_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %sr_ls)
  %sr_hli = icmp sge i32 %sr_li, 0
  br i1 %sr_hli, label %ea_sr_l4, label %ea_ok
ea_sr_l4:
  %sr_li64 = sext i32 %sr_li to i64
  %sr_rp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_rem, i64 0, i64 %sr_li64
  %sr_prev = load i32, ptr %sr_rp, align 4
  %sr_pos = icmp sgt i32 %sr_prev, 0
  %sr_dec = sub i32 %sr_prev, 1
  %sr_fin = select i1 %sr_pos, i32 %sr_dec, i32 0
  %sr_valid = icmp sge i32 %sr_prev, 0
  %sr_use = select i1 %sr_valid, i32 %sr_fin, i32 %asr_def
  br label %ea_ok
ea_i32:
  %areg_i = call i64 @gm_emit_i32(ptr %ctx, ptr %anode, i32 %use_next)
  %aok_i = icmp sge i64 %areg_i, 0
  br i1 %aok_i, label %ea_i32_c, label %fail
ea_i32_c:
  %af_cv_p = alloca i64, align 8
  store i64 0, ptr %af_cv_p, align 8
  %af_hc = call i32 @gm_fold_int(ptr %ctx, ptr %anode, ptr %af_cv_p)
  %af_cv = load i64, ptr %af_cv_p, align 8
  br label %ea_ok
ea_ok:
  %areg = phi i64 [ 0, %ea_is_ho ], [ 0, %ea_tup_done ], [ 0, %ea_tail_done ], [ 0, %ea_ltup_done ], [ 0, %ea_is_ho_fwd ], [ 0, %ea_is_ho_mod ], [ 0, %ea_is_alias ], [ %areg_s, %ea_set_rem ], [ %areg_s, %ea_sr_b ], [ %areg_s, %ea_sr_l ], [ %areg_s, %ea_sr_l2 ], [ %areg_s, %ea_sr_l3 ], [ %areg_s, %ea_sr_l4 ], [ %areg_i, %ea_i32_c ]
  %aset_sl = phi i32 [ -1, %ea_is_ho ], [ -1, %ea_tup_done ], [ -1, %ea_tail_done ], [ -1, %ea_ltup_done ], [ -1, %ea_is_ho_fwd ], [ -1, %ea_is_ho_mod ], [ -1, %ea_is_alias ], [ %aref, %ea_set_rem ], [ %aref, %ea_sr_b ], [ %aref, %ea_sr_l ], [ %aref, %ea_sr_l2 ], [ %aref, %ea_sr_l3 ], [ %aref, %ea_sr_l4 ], [ -1, %ea_i32_c ]
  %aal_v = phi i32 [ 0, %ea_is_ho ], [ 0, %ea_tup_done ], [ 0, %ea_tail_done ], [ 0, %ea_ltup_done ], [ 0, %ea_is_ho_fwd ], [ 0, %ea_is_ho_mod ], [ %ans, %ea_is_alias ], [ 0, %ea_set_rem ], [ 0, %ea_sr_b ], [ 0, %ea_sr_l ], [ 0, %ea_sr_l2 ], [ 0, %ea_sr_l3 ], [ 0, %ea_sr_l4 ], [ 0, %ea_i32_c ]
  %aal_n = phi i32 [ 0, %ea_is_ho ], [ 0, %ea_tup_done ], [ 0, %ea_tail_done ], [ 0, %ea_ltup_done ], [ 0, %ea_is_ho_fwd ], [ 0, %ea_is_ho_mod ], [ %an_un_fin, %ea_is_alias ], [ 0, %ea_set_rem ], [ 0, %ea_sr_b ], [ 0, %ea_sr_l ], [ 0, %ea_sr_l2 ], [ 0, %ea_sr_l3 ], [ 0, %ea_sr_l4 ], [ 0, %ea_i32_c ]
  %a_hc_v = phi i32 [ 0, %ea_is_ho ], [ 0, %ea_tup_done ], [ 0, %ea_tail_done ], [ 0, %ea_ltup_done ], [ 0, %ea_is_ho_fwd ], [ 0, %ea_is_ho_mod ], [ 0, %ea_is_alias ], [ 0, %ea_set_rem ], [ 0, %ea_sr_b ], [ 0, %ea_sr_l ], [ 0, %ea_sr_l2 ], [ 0, %ea_sr_l3 ], [ 0, %ea_sr_l4 ], [ %af_hc, %ea_i32_c ]
  %a_cv_v = phi i64 [ 0, %ea_is_ho ], [ 0, %ea_tup_done ], [ 0, %ea_tail_done ], [ 0, %ea_ltup_done ], [ 0, %ea_is_ho_fwd ], [ 0, %ea_is_ho_mod ], [ 0, %ea_is_alias ], [ 0, %ea_set_rem ], [ 0, %ea_sr_b ], [ 0, %ea_sr_l ], [ 0, %ea_sr_l2 ], [ 0, %ea_sr_l3 ], [ 0, %ea_sr_l4 ], [ %af_cv, %ea_i32_c ]
  %a_rem_v = phi i32 [ -1, %ea_is_ho ], [ -1, %ea_tup_done ], [ -1, %ea_tail_done ], [ -1, %ea_ltup_done ], [ -1, %ea_is_ho_fwd ], [ -1, %ea_is_ho_mod ], [ -1, %ea_is_alias ], [ %asr_def, %ea_set_rem ], [ %asr_def, %ea_sr_b ], [ %asr_def, %ea_sr_l ], [ %asr_def, %ea_sr_l2 ], [ %asr_def, %ea_sr_l3 ], [ %sr_use, %ea_sr_l4 ], [ -1, %ea_i32_c ]
  %a_op_v = phi ptr [ %anode, %ea_is_ho ], [ null, %ea_tup_done ], [ null, %ea_tail_done ], [ null, %ea_ltup_done ], [ %an_hop, %ea_is_ho_fwd ], [ %an_mop, %ea_is_ho_mod ], [ null, %ea_is_alias ], [ null, %ea_set_rem ], [ null, %ea_sr_b ], [ null, %ea_sr_l ], [ null, %ea_sr_l2 ], [ null, %ea_sr_l3 ], [ null, %ea_sr_l4 ], [ null, %ea_i32_c ]
  %a_tk_v = phi i32 [ 0, %ea_is_ho ], [ %at_k32, %ea_tup_done ], [ %at_nk_fin, %ea_tail_done ], [ %an_ltk, %ea_ltup_done ], [ 0, %ea_is_ho_fwd ], [ 0, %ea_is_ho_mod ], [ 0, %ea_is_alias ], [ 0, %ea_set_rem ], [ 0, %ea_sr_b ], [ 0, %ea_sr_l ], [ 0, %ea_sr_l2 ], [ 0, %ea_sr_l3 ], [ 0, %ea_sr_l4 ], [ 0, %ea_i32_c ]
  %arp = getelementptr inbounds [8 x i64], ptr %aregs, i64 0, i64 %ei
  store i64 %areg, ptr %arp, align 8
  %asp2 = getelementptr inbounds [8 x i32], ptr %assets, i64 0, i64 %ei
  store i32 %aset_sl, ptr %asp2, align 4
  %aavp = getelementptr inbounds [8 x i32], ptr %aalias_v, i64 0, i64 %ei
  store i32 %aal_v, ptr %aavp, align 4
  %aanp = getelementptr inbounds [8 x i32], ptr %aalias_n, i64 0, i64 %ei
  store i32 %aal_n, ptr %aanp, align 4
  %ahcp = getelementptr inbounds [8 x i32], ptr %ahc, i64 0, i64 %ei
  store i32 %a_hc_v, ptr %ahcp, align 4
  %acvp = getelementptr inbounds [8 x i64], ptr %acv, i64 0, i64 %ei
  store i64 %a_cv_v, ptr %acvp, align 8
  %aremp = getelementptr inbounds [8 x i32], ptr %arem, i64 0, i64 %ei
  store i32 %a_rem_v, ptr %aremp, align 4
  %aopp = getelementptr inbounds [8 x ptr], ptr %aop_p, i64 0, i64 %ei
  store ptr %a_op_v, ptr %aopp, align 8
  %atkp = getelementptr inbounds [8 x i32], ptr %atup_k, i64 0, i64 %ei
  store i32 %a_tk_v, ptr %atkp, align 4
  %nei = add i64 %ei, 1
  br label %ea_loop
push_loop:
  %pi = phi i64 [ 0, %ea_loop ], [ %npi, %push_next ]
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
  %asp3 = getelementptr inbounds [8 x i32], ptr %assets, i64 0, i64 %pi
  %asv = load i32, ptr %asp3, align 4
  %lssp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %slot
  store i32 %asv, ptr %lssp, align 4
  %aavp2 = getelementptr inbounds [8 x i32], ptr %aalias_v, i64 0, i64 %pi
  %aav2 = load i32, ptr %aavp2, align 4
  %lavp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_var, i64 0, i64 %slot
  store i32 %aav2, ptr %lavp, align 4
  %aanp2 = getelementptr inbounds [8 x i32], ptr %aalias_n, i64 0, i64 %pi
  %aan2 = load i32, ptr %aanp2, align 4
  %lanp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_nxt, i64 0, i64 %slot
  store i32 %aan2, ptr %lanp, align 4
  %ahcp2 = getelementptr inbounds [8 x i32], ptr %ahc, i64 0, i64 %pi
  %ahc2 = load i32, ptr %ahcp2, align 4
  %lhcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %slot
  store i32 %ahc2, ptr %lhcp, align 4
  %acvp2 = getelementptr inbounds [8 x i64], ptr %acv, i64 0, i64 %pi
  %acv2 = load i64, ptr %acvp2, align 8
  %lcvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %slot
  store i64 %acv2, ptr %lcvp, align 8
  %aremp2 = getelementptr inbounds [8 x i32], ptr %arem, i64 0, i64 %pi
  %arem2 = load i32, ptr %aremp2, align 4
  %lremp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_rem, i64 0, i64 %slot
  store i32 %arem2, ptr %lremp, align 4
  %aopp2 = getelementptr inbounds [8 x ptr], ptr %aop_p, i64 0, i64 %pi
  %aop2 = load ptr, ptr %aopp2, align 8
  %lopp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %slot
  store ptr %aop2, ptr %lopp, align 8
  %atkp2 = getelementptr inbounds [8 x i32], ptr %atup_k, i64 0, i64 %pi
  %atk2 = load i32, ptr %atkp2, align 4
  %ltkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %slot
  store i32 %atk2, ptr %ltkp, align 4
  %atk_gt0 = icmp sgt i32 %atk2, 0
  br i1 %atk_gt0, label %push_tup0, label %push_next
push_tup0:
  %atk64 = sext i32 %atk2 to i64
  %ps_sb = shl i64 %pi, 2
  %ps_db = shl i64 %slot, 2
  br label %push_tupl
push_tupl:
  %ptc = phi i64 [ 0, %push_tup0 ], [ %nptc, %push_tups ]
  %ptd = icmp sge i64 %ptc, %atk64
  br i1 %ptd, label %push_next, label %push_tups
push_tups:
  %pt_si = add i64 %ps_sb, %ptc
  %pt_di = add i64 %ps_db, %ptc
  %pt_sp = getelementptr inbounds [32 x i64], ptr %atup_r, i64 0, i64 %pt_si
  %pt_v = load i64, ptr %pt_sp, align 8
  %pt_dp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %pt_di
  store i64 %pt_v, ptr %pt_dp, align 8
  %nptc = add i64 %ptc, 1
  br label %push_tupl
push_next:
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

; =============================================================================
; Bitmask Set-Valued State & Set Expression Helpers
; =============================================================================
; Helper: given AST_FUNC_APP f[idx] or f'[idx], return the first slot index of f (fld_sym < 0), or -1.
define internal i32 @gm_find_fapp_slot(ptr %ctx, ptr %node) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %nf, label %chk
chk:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %c0_nn = icmp ne ptr %c0, null
  br i1 %c0_nn, label %unw, label %nf
unw:
  %c0k = load i32, ptr %c0, align 4
  %is_pr = icmp eq i32 %c0k, 5
  br i1 %is_pr, label %unw_p, label %chk_id
unw_p:
  %p_pc = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %pc = load ptr, ptr %p_pc, align 8
  br label %chk_id
chk_id:
  %base = phi ptr [ %c0, %unw ], [ %pc, %unw_p ]
  %bn = icmp ne ptr %base, null
  br i1 %bn, label %chk_id2, label %nf
chk_id2:
  %bk = load i32, ptr %base, align 4
  %is_id = icmp eq i32 %bk, 4
  br i1 %is_id, label %res_sym, label %nf
res_sym:
  %p_s = getelementptr inbounds %AstNode, ptr %base, i32 0, i32 1
  %s0 = load i32, ptr %p_s, align 4
  %dum_un = alloca i32, align 4
  store i32 0, ptr %dum_un, align 4
  %s = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %s0, ptr %dum_un)
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %lp
lp:
  %i = phi i64 [ 0, %res_sym ], [ %ni, %next ]
  %d = icmp sge i64 %i, %nv64
  br i1 %d, label %nf, label %step
step:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %s
  %m2a = icmp slt i32 %fs, 0
  %m2b = icmp sgt i32 %fs, -100
  %m2 = and i1 %m2a, %m2b
  %m = and i1 %m1, %m2
  br i1 %m, label %hit, label %next
hit:
  %i32 = trunc i64 %i to i32
  ret i32 %i32
next:
  %ni = add i64 %i, 1
  br label %lp
nf:
  ret i32 -1
}

define internal i1 @gm_is_set_expr(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret_f, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret_f [
    i32 4,  label %k_id
    i32 5,  label %k_pr
    i32 10, label %k_un_se
    i32 11, label %k_bin
    i32 14, label %k_if
    i32 15, label %k_case
    i32 17, label %k_let
    i32 23, label %ret_t
    i32 24, label %ret_t
    i32 25, label %ret_t
    i32 33, label %k_field_se
    i32 36, label %k_fapp
    i32 6,  label %k_at
    i32 40, label %k_call
  ]
k_field_se:
  %kf_b0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %kf_b0 = load ptr, ptr %kf_b0p, align 8
  %kf_b0nn = icmp ne ptr %kf_b0, null
  br i1 %kf_b0nn, label %k_field_se2, label %ret_f
k_field_se2:
  %kf_b0k = load i32, ptr %kf_b0, align 4
  %kf_bpr = icmp eq i32 %kf_b0k, 5
  br i1 %kf_bpr, label %k_field_se_pr, label %k_field_se3
k_field_se_pr:
  %kf_prp = getelementptr inbounds %AstNode, ptr %kf_b0, i32 0, i32 5
  %kf_prb = load ptr, ptr %kf_prp, align 8
  %kf_prnn = icmp ne ptr %kf_prb, null
  br i1 %kf_prnn, label %k_field_se3, label %ret_f
k_field_se3:
  %kf_bn = phi ptr [ %kf_b0, %k_field_se2 ], [ %kf_prb, %k_field_se_pr ]
  %kf_bk = load i32, ptr %kf_bn, align 4
  %kf_bid = icmp eq i32 %kf_bk, 4
  br i1 %kf_bid, label %k_field_se4, label %ret_f
k_field_se4:
  %kf_vsp = getelementptr inbounds %AstNode, ptr %kf_bn, i32 0, i32 1
  %kf_vs = load i32, ptr %kf_vsp, align 4
  %kf_fsp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %kf_fs = load i32, ptr %kf_fsp, align 4
  %kf_sl = call i32 @gm_find_slot(ptr %ctx, i32 %kf_vs, i32 %kf_fs)
  %kf_ok = icmp sge i32 %kf_sl, 0
  br i1 %kf_ok, label %k_field_se5, label %ret_f
k_field_se5:
  %kf_sl64 = sext i32 %kf_sl to i64
  %kf_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %kf_sl64
  %kf_isv = load i32, ptr %kf_isp, align 4
  %kf_res = icmp ne i32 %kf_isv, 0
  ret i1 %kf_res
k_un_se:
  %p_uso = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uso = load i32, ptr %p_uso, align 4
  %is_udom = icmp eq i32 %uso, 5
  %is_uuni = icmp eq i32 %uso, 4
  %is_uset = or i1 %is_udom, %is_uuni
  ret i1 %is_uset
k_fapp:
  %fa_sl = call i32 @gm_find_fapp_slot(ptr %ctx, ptr %node)
  %fa_ok = icmp sge i32 %fa_sl, 0
  br i1 %fa_ok, label %k_fapp2, label %ret_f
k_fapp2:
  %fa_sl64 = sext i32 %fa_sl to i64
  %fa_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fa_sl64
  %fa_isv = load i32, ptr %fa_isp, align 4
  %fa_isb = icmp ne i32 %fa_isv, 0
  ret i1 %fa_isb
k_at:
  %at_sl = load i32, ptr @g_gpu_at_set_slot, align 4
  %at_isb = icmp sge i32 %at_sl, 0
  ret i1 %at_isb
k_let:
  %plc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lc0 = load ptr, ptr %plc0, align 8
  %ndl = add i32 %depth, 1
  %rl_let = call i1 @gm_is_set_expr(ptr %ctx, ptr %lc0, i32 %ndl)
  ret i1 %rl_let
k_call:
  %pcs_se = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %cs_se = load i32, ptr %pcs_se, align 4
  %pmod_se = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod_se = load ptr, ptr %pmod_se, align 8
  %op_se = call ptr @module_find_op(ptr %mod_se, i32 %cs_se)
  %hop_se = icmp ne ptr %op_se, null
  br i1 %hop_se, label %k_call_se2, label %ret_f
k_call_se2:
  %pob_se = getelementptr inbounds %AstNode, ptr %op_se, i32 0, i32 5
  %ob_se = load ptr, ptr %pob_se, align 8
  %ndc_se = add i32 %depth, 1
  %rc_se = call i1 @gm_is_set_expr(ptr %ctx, ptr %ob_se, i32 %ndc_se)
  ret i1 %rc_se
k_pr:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %nd = add i32 %depth, 1
  %rp = call i1 @gm_is_set_expr(ptr %ctx, ptr %c0, i32 %nd)
  ret i1 %rp
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %li_se = call i32 @gm_find_local_idx(ptr %ctx, i32 %s)
  %has_li_se = icmp sge i32 %li_se, 0
  br i1 %has_li_se, label %k_id_loc, label %k_id_chk_sl
k_id_loc:
  %li64_se = sext i32 %li_se to i64
  %lssp_se = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %li64_se
  %lssv_se = load i32, ptr %lssp_se, align 4
  %lis_se = icmp sge i32 %lssv_se, 0
  ret i1 %lis_se
k_id_chk_sl:
  %sl = call i32 @gm_find_slot(ptr %ctx, i32 %s, i32 0)
  %has_sl = icmp sge i32 %sl, 0
  br i1 %has_sl, label %k_id_sl, label %k_id_op
k_id_sl:
  %sl64 = sext i32 %sl to i64
  %isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %sl64
  %isv = load i32, ptr %isp, align 4
  %isb = icmp ne i32 %isv, 0
  ret i1 %isb
k_id_op:
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id_op2, label %k_id_cset
k_id_cset:
  %cs_lo_p = alloca i64, align 8
  %cs_hi_p = alloca i64, align 8
  %fcs_se = call i32 @gm_find_cset(ptr %ctx, i32 %s, ptr %cs_lo_p, ptr %cs_hi_p)
  %fcs_b = icmp ne i32 %fcs_se, 0
  ret i1 %fcs_b
k_id_op2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id_op3, label %ret_f
k_id_op3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd2 = add i32 %depth, 1
  %ro = call i1 @gm_is_set_expr(ptr %ctx, ptr %ob, i32 %nd2)
  ret i1 %ro
k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %b0 = icmp eq i32 %bo, 17
  %b1 = icmp eq i32 %bo, 21
  %b2 = icmp eq i32 %bo, 22
  %b3 = icmp eq i32 %bo, 23
  %b4 = icmp eq i32 %bo, 24
  %b01 = or i1 %b0, %b1
  %b23 = or i1 %b2, %b3
  %b0123 = or i1 %b01, %b23
  %b123 = or i1 %b0123, %b4
  ret i1 %b123
k_if:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it = load ptr, ptr %pit, align 8
  %nd3 = add i32 %depth, 1
  %ri = call i1 @gm_is_set_expr(ptr %ctx, ptr %it, i32 %nd3)
  ret i1 %ri
k_case:
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %has_a = icmp sgt i64 %cnt, 0
  br i1 %has_a, label %k_case2, label %ret_f
k_case2:
  %pitm = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %itm = load ptr, ptr %pitm, align 8
  %arm0 = load ptr, ptr %itm, align 8
  %pa1 = getelementptr inbounds %AstNode, ptr %arm0, i32 0, i32 6
  %ae1 = load ptr, ptr %pa1, align 8
  %nd4 = add i32 %depth, 1
  %rc = call i1 @gm_is_set_expr(ptr %ctx, ptr %ae1, i32 %nd4)
  ret i1 %rc
ret_t:
  ret i1 true
ret_f:
  ret i1 false
}

define internal i32 @gm_find_set_ref_slot(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %ret_none, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret_none [
    i32 4,  label %k_id
    i32 5,  label %k_c0
    i32 10, label %k_c0
    i32 11, label %k_bin
    i32 14, label %k_if
    i32 15, label %k_case
    i32 17, label %k_c0
    i32 25, label %k_c0
    i32 33, label %k_field_ref
    i32 36, label %k_fapp_ref
    i32 6,  label %k_at_ref
    i32 40, label %k_call_ref
  ]
k_field_ref:
  %kfr_b0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %kfr_b0 = load ptr, ptr %kfr_b0p, align 8
  %kfr_b0nn = icmp ne ptr %kfr_b0, null
  br i1 %kfr_b0nn, label %k_field_ref2, label %ret_none
k_field_ref2:
  %kfr_b0k = load i32, ptr %kfr_b0, align 4
  %kfr_bpr = icmp eq i32 %kfr_b0k, 5
  br i1 %kfr_bpr, label %k_field_ref_pr, label %k_field_ref3
k_field_ref_pr:
  %kfr_prp = getelementptr inbounds %AstNode, ptr %kfr_b0, i32 0, i32 5
  %kfr_prb = load ptr, ptr %kfr_prp, align 8
  %kfr_prnn = icmp ne ptr %kfr_prb, null
  br i1 %kfr_prnn, label %k_field_ref3, label %ret_none
k_field_ref3:
  %kfr_bn = phi ptr [ %kfr_b0, %k_field_ref2 ], [ %kfr_prb, %k_field_ref_pr ]
  %kfr_bk = load i32, ptr %kfr_bn, align 4
  %kfr_bid = icmp eq i32 %kfr_bk, 4
  br i1 %kfr_bid, label %k_field_ref4, label %ret_none
k_field_ref4:
  %kfr_vsp = getelementptr inbounds %AstNode, ptr %kfr_bn, i32 0, i32 1
  %kfr_vs = load i32, ptr %kfr_vsp, align 4
  %kfr_fsp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %kfr_fs = load i32, ptr %kfr_fsp, align 4
  %kfr_sl = call i32 @gm_find_slot(ptr %ctx, i32 %kfr_vs, i32 %kfr_fs)
  %kfr_ok = icmp sge i32 %kfr_sl, 0
  br i1 %kfr_ok, label %k_field_ref5, label %ret_none
k_field_ref5:
  %kfr_sl64 = sext i32 %kfr_sl to i64
  %kfr_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %kfr_sl64
  %kfr_isv = load i32, ptr %kfr_isp, align 4
  %kfr_set = icmp ne i32 %kfr_isv, 0
  %kfr_ret = select i1 %kfr_set, i32 %kfr_sl, i32 -1
  ret i32 %kfr_ret
k_fapp_ref:
  %fr_sl = call i32 @gm_find_fapp_slot(ptr %ctx, ptr %node)
  %fr_ok = icmp sge i32 %fr_sl, 0
  br i1 %fr_ok, label %k_fapp_ref2, label %ret_none
k_fapp_ref2:
  %fr_sl64 = sext i32 %fr_sl to i64
  %fr_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fr_sl64
  %fr_isv = load i32, ptr %fr_isp, align 4
  %fr_isb = icmp ne i32 %fr_isv, 0
  br i1 %fr_isb, label %k_fapp_ref_ret, label %ret_none
k_fapp_ref_ret:
  ret i32 %fr_sl
k_at_ref:
  %ar_sl = load i32, ptr @g_gpu_at_set_slot, align 4
  ret i32 %ar_sl
k_call_ref:
  %p_crs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %crs = load i32, ptr %p_crs, align 4
  %p_crmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %crmod = load ptr, ptr %p_crmod, align 8
  %crop = call ptr @module_find_op(ptr %crmod, i32 %crs)
  %hcrop = icmp ne ptr %crop, null
  br i1 %hcrop, label %k_call_ref2, label %ret_none
k_call_ref2:
  %p_crob = getelementptr inbounds %AstNode, ptr %crop, i32 0, i32 5
  %crob = load ptr, ptr %p_crob, align 8
  %ndcr = add i32 %depth, 1
  %r_cr = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %crob, i32 %ndcr)
  ret i32 %r_cr
k_c0:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %nd0 = add i32 %depth, 1
  %r0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %c0, i32 %nd0)
  ret i32 %r0
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %li_ref = call i32 @gm_find_local_idx(ptr %ctx, i32 %s)
  %has_lir = icmp sge i32 %li_ref, 0
  br i1 %has_lir, label %k_id_lref, label %k_id_sref
k_id_lref:
  %li64_r = sext i32 %li_ref to i64
  %lssp_r = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %li64_r
  %lssv_r = load i32, ptr %lssp_r, align 4
  ret i32 %lssv_r
k_id_sref:
  %sl = call i32 @gm_find_slot(ptr %ctx, i32 %s, i32 0)
  %has_sl = icmp sge i32 %sl, 0
  br i1 %has_sl, label %k_id_sl, label %k_id_op
k_id_sl:
  %sl64 = sext i32 %sl to i64
  %isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %sl64
  %isv = load i32, ptr %isp, align 4
  %isb = icmp ne i32 %isv, 0
  br i1 %isb, label %ret_sl, label %ret_none
ret_sl:
  ret i32 %sl
k_id_op:
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id_op2, label %ret_none
k_id_op2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id_op3, label %ret_none
k_id_op3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd1 = add i32 %depth, 1
  %ro = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %ob, i32 %nd1)
  ret i32 %ro
k_bin:
  %pbl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pbl, align 8
  %nd2 = add i32 %depth, 1
  %rl = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %bl, i32 %nd2)
  %hl = icmp sge i32 %rl, 0
  br i1 %hl, label %ret_rl, label %k_bin_r
ret_rl:
  ret i32 %rl
k_bin_r:
  %pbr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pbr, align 8
  %rr = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %brn, i32 %nd2)
  ret i32 %rr
k_if:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it = load ptr, ptr %pit, align 8
  %nd3 = add i32 %depth, 1
  %rt = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %it, i32 %nd3)
  %ht = icmp sge i32 %rt, 0
  br i1 %ht, label %ret_rt, label %k_if_e
ret_rt:
  ret i32 %rt
k_if_e:
  %pie = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie = load ptr, ptr %pie, align 8
  %re = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %ie, i32 %nd3)
  ret i32 %re
k_case:
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %pitm = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %itm = load ptr, ptr %pitm, align 8
  %nd4 = add i32 %depth, 1
  br label %kc_l
kc_l:
  %ci = phi i64 [ 0, %k_case ], [ %nci, %kc_n ]
  %cd = icmp sge i64 %ci, %cnt
  br i1 %cd, label %kc_oth, label %kc_s
kc_s:
  %ap = getelementptr inbounds ptr, ptr %itm, i64 %ci
  %arm = load ptr, ptr %ap, align 8
  %pa1 = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ae = load ptr, ptr %pa1, align 8
  %ra = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %ae, i32 %nd4)
  %ha = icmp sge i32 %ra, 0
  br i1 %ha, label %ret_ra, label %kc_n
ret_ra:
  ret i32 %ra
kc_n:
  %nci = add i64 %ci, 1
  br label %kc_l
kc_oth:
  %poth = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %oth = load ptr, ptr %poth, align 8
  %roth = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %oth, i32 %nd4)
  ret i32 %roth
ret_none:
  ret i32 -1
}

; Populate @g_gpu_slot_set_elems[slot] with constant elements from a set AST node
; Enumerate finite AST_REC_SET [a : D1, b : D2, ...] into slot universe (collect=1)
; or return bitmask in ref_slot (collect=0) using canonical record keys (0x20000000 | hash).
define internal i64 @gm_enum_rec_set_mask(ptr %ctx, ptr %items, i64 %idx, i64 %cnt, i64 %acc_h, i32 %slot, i32 %collect) {
entry:
  %done = icmp sge i64 %idx, %cnt
  br i1 %done, label %leaf, label %step
leaf:
  %rhm = and i64 %acc_h, 536870911
  %rkey = or i64 %rhm, 536870912
  %cnt_r32 = trunc i64 %cnt to i32
  call void @gm_rec_tbl_add(i64 %rkey, i32 %cnt_r32, ptr @g_gpu_rec_tmp_fsym, ptr @g_gpu_rec_tmp_vals)
  %is_col = icmp ne i32 %collect, 0
  br i1 %is_col, label %leaf_col, label %leaf_bit
leaf_col:
  call void @gm_slot_add_elem(i32 %slot, i64 %rkey, i32 0)
  ret i64 0
leaf_bit:
  %sl64 = sext i32 %slot to i64
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %sl64
  %ecnt32 = load i32, ptr %cp, align 4
  %ecnt = sext i32 %ecnt32 to i64
  %base = shl i64 %sl64, 4
  br label %lb_l
lb_l:
  %li = phi i64 [ 0, %leaf_bit ], [ %nli, %lb_n ]
  %ld = icmp sge i64 %li, %ecnt
  br i1 %ld, label %lb_miss, label %lb_s
lb_s:
  %eidx = add i64 %base, %li
  %ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %eidx
  %ev = load i64, ptr %ep, align 8
  %eq = icmp eq i64 %ev, %rkey
  br i1 %eq, label %lb_hit, label %lb_n
lb_hit:
  %bit = shl i64 1, %li
  ret i64 %bit
lb_n:
  %nli = add i64 %li, 1
  br label %lb_l
lb_miss:
  ret i64 0
step:
  %fep = getelementptr inbounds ptr, ptr %items, i64 %idx
  %fen = load ptr, ptr %fep, align 8
  %fsp = getelementptr inbounds %AstNode, ptr %fen, i32 0, i32 1
  %fs32 = load i32, ptr %fsp, align 4
  %fs = zext i32 %fs32 to i64
  %fdp = getelementptr inbounds %AstNode, ptr %fen, i32 0, i32 5
  %fdom = load ptr, ptr %fdp, align 8
  %dlo_p = alloca i64, align 8
  %dhi_p = alloca i64, align 8
  %dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fdom, ptr %dlo_p, ptr %dhi_p, i32 0)
  %db = icmp ne i32 %dok, 0
  br i1 %db, label %step2, label %fail
step2:
  %dlo = load i64, ptr %dlo_p, align 8
  %dhi = load i64, ptr %dhi_p, align 8
  %dsp0 = sub i64 %dhi, %dlo
  %dsp = add i64 %dsp0, 1
  %ok1 = icmp sge i64 %dsp, 1
  %ok2 = icmp sle i64 %dsp, 16
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %vloop, label %fail
vloop:
  %v = phi i64 [ %dlo, %step2 ], [ %nv, %vnext ]
  %macc = phi i64 [ 0, %step2 ], [ %nmacc, %vnext ]
  %vd = icmp sgt i64 %v, %dhi
  br i1 %vd, label %vdone, label %vstep
vstep:
  %idx_ok4 = icmp slt i64 %idx, 4
  br i1 %idx_ok4, label %vstep_rec, label %vstep_h
vstep_rec:
  %rt_fp = getelementptr inbounds [4 x i32], ptr @g_gpu_rec_tmp_fsym, i64 0, i64 %idx
  %rt_vp = getelementptr inbounds [4 x i64], ptr @g_gpu_rec_tmp_vals, i64 0, i64 %idx
  store i32 %fs32, ptr %rt_fp, align 4
  store i64 %v, ptr %rt_vp, align 8
  br label %vstep_h
vstep_h:
  %h1 = mul i64 %fs, 2654435761
  %h2 = mul i64 %v, 40503
  %h3 = xor i64 %h1, %h2
  %nh = add i64 %acc_h, %h3
  %nidx = add i64 %idx, 1
  %rm = call i64 @gm_enum_rec_set_mask(ptr %ctx, ptr %items, i64 %nidx, i64 %cnt, i64 %nh, i32 %slot, i32 %collect)
  %rm_ok = icmp sge i64 %rm, 0
  br i1 %rm_ok, label %vnext, label %fail
vnext:
  %nmacc = or i64 %macc, %rm
  %nv = add i64 %v, 1
  br label %vloop
vdone:
  ret i64 %macc
fail:
  ret i64 -1
}

define internal void @gm_collect_const_set_into(ptr %ctx, ptr %node, i32 %slot, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %done, label %try_dom
try_dom:
  %k_pre = load i32, ptr %node, align 4
  %is_se_pre = icmp eq i32 %k_pre, 23
  br i1 %is_se_pre, label %sw, label %try_dom2
try_dom2:
  %lo_p = alloca i64, align 8
  %hi_p = alloca i64, align 8
  %rd = call i32 @gm_resolve_dom(ptr %ctx, ptr %node, ptr %lo_p, ptr %hi_p, i32 %depth)
  %rd_b = icmp ne i32 %rd, 0
  br i1 %rd_b, label %add_dom, label %sw
add_dom:
  %lo = load i64, ptr %lo_p, align 8
  %hi = load i64, ptr %hi_p, align 8
  %df = sub i64 %hi, %lo
  %ok1 = icmp sge i64 %df, 0
  %ok2 = icmp sle i64 %df, 15
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %dom_l, label %done
dom_l:
  %dv = phi i64 [ %lo, %add_dom ], [ %ndv, %dom_s ]
  %dd = icmp sgt i64 %dv, %hi
  br i1 %dd, label %done, label %dom_s
dom_s:
  %dom_nk = load i32, ptr %node, align 4
  %dom_is_id = icmp eq i32 %dom_nk, 4
  %dv_ok1 = icmp sge i64 %dv, 0
  %dv_ok2 = icmp slt i64 %dv, 64
  %dv_in0 = and i1 %dv_ok1, %dv_ok2
  %dv_in = and i1 %dv_in0, %dom_is_id
  %dv_idx = select i1 %dv_in, i64 %dv, i64 0
  %dv_mp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %dv_idx
  %dv_mv = load i32, ptr %dv_mp, align 4
  %dv_en = select i1 %dv_in, i32 %dv_mv, i32 0
  call void @gm_slot_add_elem(i32 %slot, i64 %dv, i32 %dv_en)
  %ndv = add i64 %dv, 1
  br label %dom_l
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %done [
    i32 4,  label %k_id
    i32 5,  label %k_pr
    i32 11, label %k_bin
    i32 14, label %k_if
    i32 15, label %k_case
    i32 17, label %k_pr
    i32 23, label %k_enum
    i32 24, label %k_flt
    i32 25, label %k_smap
    i32 31, label %k_rec_set_col
    i32 40, label %k_call_col
  ]
k_rec_set_col:
  %p_rsci = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %rsci = load ptr, ptr %p_rsci, align 8
  %p_rscc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rscc = load i64, ptr %p_rscc, align 8
  call i64 @gm_enum_rec_set_mask(ptr %ctx, ptr %rsci, i64 0, i64 %rscc, i64 0, i32 %slot, i32 1)
  ret void
k_call_col:
  %p_ccs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ccs = load i32, ptr %p_ccs, align 4
  %p_ccmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %ccmod = load ptr, ptr %p_ccmod, align 8
  %ccop = call ptr @module_find_op(ptr %ccmod, i32 %ccs)
  %hccop = icmp ne ptr %ccop, null
  br i1 %hccop, label %k_call_col2, label %done
k_call_col2:
  %p_ccnc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %cc_onc = load i32, ptr %p_ccnc, align 4
  %p_ccnp = getelementptr inbounds %AstNode, ptr %ccop, i32 0, i32 9
  %ccnp = load i64, ptr %p_ccnp, align 8
  %p_ccac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ccac = load i64, ptr %p_ccac, align 8
  %cc_aok = icmp eq i64 %ccnp, %ccac
  br i1 %cc_aok, label %k_cc_bind, label %done
k_cc_bind:
  %p_ccps = getelementptr inbounds %AstNode, ptr %ccop, i32 0, i32 8
  %ccps = load ptr, ptr %p_ccps, align 8
  %p_ccas = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ccas = load ptr, ptr %p_ccas, align 8
  %ccv_p = alloca i64, align 8
  br label %k_cc_bl
k_cc_bl:
  %ccbi = phi i64 [ 0, %k_cc_bind ], [ %nccbi, %k_cc_bn ]
  %ccbd = icmp sge i64 %ccbi, %ccnp
  br i1 %ccbd, label %k_cc_run, label %k_cc_bs
k_cc_bs:
  %cc_ap = getelementptr inbounds ptr, ptr %ccas, i64 %ccbi
  %cc_an = load ptr, ptr %cc_ap, align 8
  %cc_fok = call i32 @gm_fold_elem(ptr %ctx, ptr %cc_an, ptr %ccv_p)
  %cc_fb = icmp ne i32 %cc_fok, 0
  br i1 %cc_fb, label %k_cc_bs2, label %k_cc_bn
k_cc_bs2:
  %cc_cur = load i32, ptr %p_ccnc, align 4
  %cc_fit = icmp slt i32 %cc_cur, 32
  br i1 %cc_fit, label %k_cc_bs3, label %k_cc_bn
k_cc_bs3:
  %cc_pp = getelementptr inbounds i32, ptr %ccps, i64 %ccbi
  %cc_psym = load i32, ptr %cc_pp, align 4
  %cc_cv = load i64, ptr %ccv_p, align 8
  %cc_c64 = sext i32 %cc_cur to i64
  %cc_csp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %cc_c64
  %cc_cvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %cc_c64
  store i32 %cc_psym, ptr %cc_csp, align 4
  store i64 %cc_cv, ptr %cc_cvp, align 8
  %cc_c1 = add i32 %cc_cur, 1
  store i32 %cc_c1, ptr %p_ccnc, align 4
  br label %k_cc_bn
k_cc_bn:
  %nccbi = add i64 %ccbi, 1
  br label %k_cc_bl
k_cc_run:
  %p_ccob = getelementptr inbounds %AstNode, ptr %ccop, i32 0, i32 5
  %ccob = load ptr, ptr %p_ccob, align 8
  %ndcc = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %ccob, i32 %slot, i32 %ndcc)
  store i32 %cc_onc, ptr %p_ccnc, align 4
  ret void
k_smap:
  ; { e : x \in D } -> collect domain D (range, enum, or set var) and evaluate e (scalar or tuple) over D
  %p_smc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %smc = load i64, ptr %p_smc, align 8
  %sm_1 = icmp eq i64 %smc, 1
  br i1 %sm_1, label %k_smap2, label %done
k_smap2:
  %p_sme = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sme = load ptr, ptr %p_sme, align 8
  %p_smi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %smi = load ptr, ptr %p_smi, align 8
  %smb = load ptr, ptr %smi, align 8
  %p_sms = getelementptr inbounds %AstNode, ptr %smb, i32 0, i32 1
  %sms = load i32, ptr %p_sms, align 4
  %p_smd = getelementptr inbounds %AstNode, ptr %smb, i32 0, i32 5
  %smd = load ptr, ptr %p_smd, align 8
  %sm_dref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %smd, i32 0)
  %sm_use_tmp = icmp slt i32 %sm_dref0, 0
  br i1 %sm_use_tmp, label %k_smap_pop, label %k_smap_dom_ok
k_smap_pop:
  %sm_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 129
  store i32 0, ptr %sm_tcp, align 4
  %sm_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 129
  store i32 0, ptr %sm_ttk, align 4
  %sm_nd = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %smd, i32 129, i32 %sm_nd)
  br label %k_smap_dom_ok
k_smap_dom_ok:
  %sm_dref = phi i32 [ %sm_dref0, %k_smap2 ], [ 129, %k_smap_pop ]
  %sm_dr64 = sext i32 %sm_dref to i64
  %sm_dcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %sm_dr64
  %sm_dcnt32 = load i32, ptr %sm_dcp, align 4
  %sm_dcnt = sext i32 %sm_dcnt32 to i64
  %sm_dbase = shl i64 %sm_dr64, 4
  %sm_has_d = icmp sgt i64 %sm_dcnt, 0
  br i1 %sm_has_d, label %k_smap_nc, label %done
k_smap_nc:
  %p_smnc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %smnc = load i32, ptr %p_smnc, align 4
  %smnc_ok = icmp slt i32 %smnc, 32
  br i1 %smnc_ok, label %k_smap_l0, label %done
k_smap_l0:
  %smnc64 = sext i32 %smnc to i64
  %smnc1 = add i32 %smnc, 1
  %smv_p = alloca i64, align 8
  %smt_vals = alloca [4 x i64], align 8
  %sm_ek = load i32, ptr %sme, align 4
  %sm_e_tup = icmp eq i32 %sm_ek, 26
  br label %k_smap_l
k_smap_l:
  %sm_i = phi i64 [ 0, %k_smap_l0 ], [ %nsm_i, %k_smap_n ]
  %smdone = icmp sge i64 %sm_i, %sm_dcnt
  br i1 %smdone, label %done, label %k_smap_s
k_smap_s:
  %sm_eidx = add i64 %sm_dbase, %sm_i
  %sm_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %sm_eidx
  %smv = load i64, ptr %sm_ep, align 8
  %smcsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %smnc64
  %smcvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %smnc64
  store i32 %sms, ptr %smcsp, align 4
  store i64 %smv, ptr %smcvp, align 8
  store i32 %smnc1, ptr %p_smnc, align 4
  br i1 %sm_e_tup, label %k_smap_tup, label %k_smap_sc
k_smap_tup:
  %p_smtc = getelementptr inbounds %AstNode, ptr %sme, i32 0, i32 9
  %smtc = load i64, ptr %p_smtc, align 8
  %smtk1 = icmp sge i64 %smtc, 2
  %smtk2 = icmp sle i64 %smtc, 4
  %smtk = and i1 %smtk1, %smtk2
  br i1 %smtk, label %k_smap_tup2, label %k_smap_unb
k_smap_tup2:
  %p_smti = getelementptr inbounds %AstNode, ptr %sme, i32 0, i32 8
  %smti = load ptr, ptr %p_smti, align 8
  br label %k_smap_tl
k_smap_tl:
  %smt_j = phi i64 [ 0, %k_smap_tup2 ], [ %nsmt_j, %k_smap_tn ]
  %smt_d = icmp sge i64 %smt_j, %smtc
  br i1 %smt_d, label %k_smap_tadd, label %k_smap_ts
k_smap_ts:
  %smt_ep = getelementptr inbounds ptr, ptr %smti, i64 %smt_j
  %smt_en = load ptr, ptr %smt_ep, align 8
  %smt_vp = getelementptr inbounds [4 x i64], ptr %smt_vals, i64 0, i64 %smt_j
  %smt_ok = call i32 @gm_fold_elem(ptr %ctx, ptr %smt_en, ptr %smt_vp)
  %smt_b = icmp ne i32 %smt_ok, 0
  br i1 %smt_b, label %k_smap_tn, label %k_smap_unb
k_smap_tn:
  %nsmt_j = add i64 %smt_j, 1
  br label %k_smap_tl
k_smap_tadd:
  %smtc32 = trunc i64 %smtc to i32
  call void @gm_slot_add_tup(i32 %slot, i32 %smtc32, ptr %smt_vals)
  br label %k_smap_unb
k_smap_sc:
  %sm_fok = call i32 @gm_fold_elem(ptr %ctx, ptr %sme, ptr %smv_p)
  %sm_fb = icmp ne i32 %sm_fok, 0
  br i1 %sm_fb, label %k_smap_add, label %k_smap_unb
k_smap_add:
  %sm_out = load i64, ptr %smv_p, align 8
  call void @gm_slot_add_elem(i32 %slot, i64 %sm_out, i32 0)
  br label %k_smap_unb
k_smap_unb:
  store i32 %smnc, ptr %p_smnc, align 4
  br label %k_smap_n
k_smap_n:
  %nsm_i = add i64 %sm_i, 1
  br label %k_smap_l
k_pr:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %ndp = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %c0, i32 %slot, i32 %ndp)
  ret void
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %cc_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %s)
  %cc_hli = icmp sge i32 %cc_li, 0
  br i1 %cc_hli, label %k_id_loc_op, label %k_id_slot
k_id_loc_op:
  %cc_li64 = sext i32 %cc_li to i64
  %cc_opp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %cc_li64
  %cc_opn = load ptr, ptr %cc_opp, align 8
  %cc_onn = icmp ne ptr %cc_opn, null
  br i1 %cc_onn, label %k_id_loc_op2, label %k_id_slot
k_id_loc_op2:
  %cc_nd = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %cc_opn, i32 %slot, i32 %cc_nd)
  ret void
k_id_slot:
  %sl = call i32 @gm_find_slot(ptr %ctx, i32 %s, i32 0)
  %has_sl = icmp sge i32 %sl, 0
  br i1 %has_sl, label %k_id_copy, label %k_id_op
k_id_copy:
  %sl64 = sext i32 %sl to i64
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %sl64
  %cnt32 = load i32, ptr %cp, align 4
  %cnt = sext i32 %cnt32 to i64
  %base = shl i64 %sl64, 4
  %enp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_set_is_enum, i64 0, i64 %sl64
  %env = load i32, ptr %enp, align 4
  br label %cp_l
cp_l:
  %ci = phi i64 [ 0, %k_id_copy ], [ %nci, %cp_s ]
  %cd = icmp sge i64 %ci, %cnt
  br i1 %cd, label %done, label %cp_s
cp_s:
  %idx = add i64 %base, %ci
  %ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %idx
  %ev = load i64, ptr %ep, align 8
  call void @gm_slot_add_elem(i32 %slot, i64 %ev, i32 %env)
  %nci = add i64 %ci, 1
  br label %cp_l
k_id_op:
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id_op2, label %k_id_cset
k_id_cset:
  %cs_lo_p = alloca i64, align 8
  %cs_hi_p = alloca i64, align 8
  %cs_ok = call i32 @gm_find_cset(ptr %ctx, i32 %s, ptr %cs_lo_p, ptr %cs_hi_p)
  %cs_b = icmp ne i32 %cs_ok, 0
  br i1 %cs_b, label %k_id_cset2, label %done
k_id_cset2:
  %cs_lo = load i64, ptr %cs_lo_p, align 8
  %cs_hi = load i64, ptr %cs_hi_p, align 8
  %cs_sp0 = sub i64 %cs_hi, %cs_lo
  %cs_sp = add i64 %cs_sp0, 1
  %cs_fit = icmp sle i64 %cs_sp, 16
  br i1 %cs_fit, label %k_id_cset_l, label %done
k_id_cset_l:
  %cs_v = phi i64 [ %cs_lo, %k_id_cset2 ], [ %cs_nv, %k_id_cset_s ]
  %cs_d = icmp sgt i64 %cs_v, %cs_hi
  br i1 %cs_d, label %done, label %k_id_cset_s
k_id_cset_s:
  call void @gm_slot_add_elem(i32 %slot, i64 %cs_v, i32 1)
  %cs_nv = add i64 %cs_v, 1
  br label %k_id_cset_l
k_id_op2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id_op3, label %done
k_id_op3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %ndo = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %ob, i32 %slot, i32 %ndo)
  ret void
k_enum:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ecnt = load i64, ptr %pcnt, align 8
  %ev_p = alloca i64, align 8
  br label %ke_l
ke_l:
  %ei = phi i64 [ 0, %k_enum ], [ %nei, %ke_n ]
  %ed = icmp sge i64 %ei, %ecnt
  br i1 %ed, label %done, label %ke_s
ke_s:
  %ep2 = getelementptr inbounds ptr, ptr %it, i64 %ei
  %en = load ptr, ptr %ep2, align 8
  %ek = load i32, ptr %en, align 4
  %ek_is_tup = icmp eq i32 %ek, 26
  br i1 %ek_is_tup, label %ke_tup, label %ke_chk_id0
ke_tup:
  %p_tcnt = getelementptr inbounds %AstNode, ptr %en, i32 0, i32 9
  %tcnt = load i64, ptr %p_tcnt, align 8
  %tk_ok1 = icmp sge i64 %tcnt, 2
  %tk_ok2 = icmp sle i64 %tcnt, 4
  %tk_ok = and i1 %tk_ok1, %tk_ok2
  br i1 %tk_ok, label %ke_tup2, label %ke_n
ke_tup2:
  %p_tit = getelementptr inbounds %AstNode, ptr %en, i32 0, i32 8
  %tit = load ptr, ptr %p_tit, align 8
  %tlos = alloca [4 x i64], align 8
  %this = alloca [4 x i64], align 8
  %tvals = alloca [4 x i64], align 8
  ; Fast diagonal path: if all components reference at most ONE scalar state var (e.g. <<s, s>>, <<s, s+1>>, <<s, 1>>),
  ; iterate that single variable once instead of taking a Cartesian product!
  %diag_sym_p = alloca i32, align 4
  store i32 0, ptr %diag_sym_p, align 4
  br label %ke_df_l
ke_df_l:
  %dfi = phi i64 [ 0, %ke_tup2 ], [ %ndfi, %ke_df_s ]
  %dfd = icmp sge i64 %dfi, %tcnt
  br i1 %dfd, label %ke_df_done, label %ke_df_s
ke_df_s:
  %dfep = getelementptr inbounds ptr, ptr %tit, i64 %dfi
  %dfen = load ptr, ptr %dfep, align 8
  %dfr = call i32 @gm_expr_find_var(ptr %ctx, ptr %dfen, ptr %diag_sym_p)
  %df_bad = icmp sge i32 %dfr, 2
  %ndfi = add i64 %dfi, 1
  br i1 %df_bad, label %ke_tl_entry, label %ke_df_l
ke_df_done:
  %diag_sym = load i32, ptr %diag_sym_p, align 4
  %has_diag = icmp ne i32 %diag_sym, 0
  br i1 %has_diag, label %ke_diag_chk, label %ke_tl_entry
ke_diag_chk:
  %dg_slt32 = icmp slt i32 %slot, 128
  br i1 %dg_slt32, label %ke_diag_hs, label %ke_diag_rng
ke_diag_hs:
  %dg_s64 = sext i32 %slot to i64
  %dg_hsp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %dg_s64
  %dg_hs = load i32, ptr %dg_hsp, align 4
  %dg_skip = icmp ne i32 %dg_hs, 0
  br i1 %dg_skip, label %ke_n, label %ke_diag_rng
ke_diag_rng:
  %dg_vi = call i32 @gm_find_slot(ptr %ctx, i32 %diag_sym, i32 0)
  %dg_vi64 = sext i32 %dg_vi to i64
  %dg_hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %dg_vi64
  %dg_hv = load i32, ptr %dg_hp, align 4
  %dg_hasr = icmp ne i32 %dg_hv, 0
  br i1 %dg_hasr, label %ke_diag_use, label %ke_diag_p2
ke_diag_use:
  %dg_mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %dg_vi64
  %dg_lo0 = load i64, ptr %dg_mp, align 8
  %dg_sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %dg_vi64
  %dg_sv = load i64, ptr %dg_sp, align 8
  %dg_ok1 = icmp sge i64 %dg_sv, 1
  %dg_ok2 = icmp sle i64 %dg_sv, 16
  %dg_ok = and i1 %dg_ok1, %dg_ok2
  %dg_hi0 = add i64 %dg_lo0, %dg_sv
  %dg_hi1 = sub i64 %dg_hi0, 1
  br i1 %dg_ok, label %ke_diag_nc, label %ke_n
ke_diag_p2:
  %sp_pass = load i32, ptr @g_gpu_scan_pass, align 4
  %is_p2 = icmp ne i32 %sp_pass, 0
  br i1 %is_p2, label %ke_diag_nc, label %ke_n
ke_diag_nc:
  %dg_lo = phi i64 [ %dg_lo0, %ke_diag_use ], [ 0, %ke_diag_p2 ]
  %dg_hi = phi i64 [ %dg_hi1, %ke_diag_use ], [ 15, %ke_diag_p2 ]
  %p_dgnc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 11
  %dgnc = load i32, ptr %p_dgnc, align 4
  %dgnc_ok = icmp slt i32 %dgnc, 32
  br i1 %dgnc_ok, label %ke_diag_l0, label %ke_n
ke_diag_l0:
  %dgnc64 = sext i32 %dgnc to i64
  %dgnc1 = add i32 %dgnc, 1
  %dg_tk32 = trunc i64 %tcnt to i32
  br label %ke_diag_l
ke_diag_l:
  %dg_v = phi i64 [ %dg_lo, %ke_diag_l0 ], [ %ndg_v, %ke_diag_next ]
  %dg_d = icmp sgt i64 %dg_v, %dg_hi
  br i1 %dg_d, label %ke_n, label %ke_diag_s
ke_diag_s:
  %dg_csp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 15, i64 %dgnc64
  %dg_cvp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 16, i64 %dgnc64
  store i32 %diag_sym, ptr %dg_csp, align 4
  store i64 %dg_v, ptr %dg_cvp, align 8
  store i32 %dgnc1, ptr %p_dgnc, align 4
  br label %ke_diag_cl
ke_diag_cl:
  %dgc = phi i64 [ 0, %ke_diag_s ], [ %ndgc, %ke_diag_cn ]
  %dgcd = icmp sge i64 %dgc, %tcnt
  br i1 %dgcd, label %ke_diag_add, label %ke_diag_cs
ke_diag_cs:
  %dgep = getelementptr inbounds ptr, ptr %tit, i64 %dgc
  %dgen = load ptr, ptr %dgep, align 8
  %dgvp = getelementptr inbounds [4 x i64], ptr %tvals, i64 0, i64 %dgc
  %dgfok = call i32 @gm_fold_elem(ptr %ctx, ptr %dgen, ptr %dgvp)
  %dgfb = icmp ne i32 %dgfok, 0
  br i1 %dgfb, label %ke_diag_cn, label %ke_diag_unb
ke_diag_cn:
  %ndgc = add i64 %dgc, 1
  br label %ke_diag_cl
ke_diag_add:
  call void @gm_slot_add_tup(i32 %slot, i32 %dg_tk32, ptr %tvals)
  br label %ke_diag_unb
ke_diag_unb:
  store i32 %dgnc, ptr %p_dgnc, align 4
  br label %ke_diag_next
ke_diag_next:
  %ndg_v = add i64 %dg_v, 1
  br label %ke_diag_l
ke_tl_entry:
  br label %ke_tl
ke_tl:
  %tc = phi i64 [ 0, %ke_tl_entry ], [ %ntc, %ke_tn ]
  %tprod = phi i64 [ 1, %ke_tl_entry ], [ %ntprod, %ke_tn ]
  %td = icmp sge i64 %tc, %tcnt
  br i1 %td, label %ke_tinit, label %ke_ts
ke_ts:
  %tep = getelementptr inbounds ptr, ptr %tit, i64 %tc
  %ten = load ptr, ptr %tep, align 8
  %tlop = getelementptr inbounds [4 x i64], ptr %tlos, i64 0, i64 %tc
  %thip = getelementptr inbounds [4 x i64], ptr %this, i64 0, i64 %tc
  %tfok = call i32 @gm_expr_range(ptr %ctx, ptr %ten, ptr %tlop, ptr %thip)
  %tfb = icmp ne i32 %tfok, 0
  br i1 %tfb, label %ke_tprod_chk, label %ke_n
ke_tprod_chk:
  %tlo_v = load i64, ptr %tlop, align 8
  %thi_v = load i64, ptr %thip, align 8
  %tsp0 = sub i64 %thi_v, %tlo_v
  %tsp = add i64 %tsp0, 1
  %ntprod = mul i64 %tprod, %tsp
  %tp_ok = icmp sle i64 %ntprod, 16
  br i1 %tp_ok, label %ke_tn, label %ke_n
ke_tn:
  %ntc = add i64 %tc, 1
  br label %ke_tl
ke_tinit:
  ; If slot already has an explicit SUBSET S universe, skip dynamic multi-tuple expansion (tprod > 1)
  %ti_dyn = icmp sgt i64 %tprod, 1
  %ti_slt32 = icmp slt i32 %slot, 128
  %ti_chk_hs = and i1 %ti_dyn, %ti_slt32
  br i1 %ti_chk_hs, label %ke_t_hs, label %ke_tinit2
ke_t_hs:
  %ti_s64 = sext i32 %slot to i64
  %ti_hsp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %ti_s64
  %ti_hs = load i32, ptr %ti_hsp, align 4
  %ti_skip = icmp ne i32 %ti_hs, 0
  br i1 %ti_skip, label %ke_n, label %ke_tinit2
ke_tinit2:
  ; Enumerate Cartesian product of [tlos[c] .. this[c]] for c = 0..tcnt-1
  %tk32 = trunc i64 %tcnt to i32
  br label %ke_ti_l
ke_ti_l:
  %ti_c = phi i64 [ 0, %ke_tinit2 ], [ %nti_c, %ke_ti_s ]
  %ti_d = icmp sge i64 %ti_c, %tcnt
  br i1 %ti_d, label %ke_tadd, label %ke_ti_s
ke_ti_s:
  %ti_lp = getelementptr inbounds [4 x i64], ptr %tlos, i64 0, i64 %ti_c
  %ti_lv = load i64, ptr %ti_lp, align 8
  %ti_vp = getelementptr inbounds [4 x i64], ptr %tvals, i64 0, i64 %ti_c
  store i64 %ti_lv, ptr %ti_vp, align 8
  %nti_c = add i64 %ti_c, 1
  br label %ke_ti_l
ke_tadd:
  call void @gm_slot_add_tup(i32 %slot, i32 %tk32, ptr %tvals)
  ; Odometer increment from last component backwards
  %last_c = sub i64 %tcnt, 1
  br label %ke_odo_l
ke_odo_l:
  %oc = phi i64 [ %last_c, %ke_tadd ], [ %noc, %ke_odo_carry ]
  %oc_neg = icmp slt i64 %oc, 0
  br i1 %oc_neg, label %ke_n, label %ke_odo_s
ke_odo_s:
  %ovp = getelementptr inbounds [4 x i64], ptr %tvals, i64 0, i64 %oc
  %ov = load i64, ptr %ovp, align 8
  %nov = add i64 %ov, 1
  %ohp = getelementptr inbounds [4 x i64], ptr %this, i64 0, i64 %oc
  %ohv = load i64, ptr %ohp, align 8
  %o_in = icmp sle i64 %nov, %ohv
  br i1 %o_in, label %ke_odo_set, label %ke_odo_carry
ke_odo_set:
  store i64 %nov, ptr %ovp, align 8
  br label %ke_tadd
ke_odo_carry:
  %olp = getelementptr inbounds [4 x i64], ptr %tlos, i64 0, i64 %oc
  %olv = load i64, ptr %olp, align 8
  store i64 %olv, ptr %ovp, align 8
  %noc = sub i64 %oc, 1
  br label %ke_odo_l
ke_chk_id0:
  %ek_is_id = icmp eq i32 %ek, 4
  br i1 %ek_is_id, label %ke_chk_id, label %ke_fold
ke_chk_id:
  ; Fold AST_IDENT if constant, already-interned enum, or bounded scalar state var
  %ek_ps = getelementptr inbounds %AstNode, ptr %en, i32 0, i32 1
  %ek_sym = load i32, ptr %ek_ps, align 4
  %ek_fc = call i32 @gm_find_const(ptr %ctx, i32 %ek_sym, ptr %ev_p)
  %ek_hfc = icmp ne i32 %ek_fc, 0
  br i1 %ek_hfc, label %ke_add, label %ke_chk_en
ke_chk_en:
  %ek_fe = call i64 @gm_find_enum(ptr %ctx, i32 %ek_sym)
  %ek_hfe = icmp sge i64 %ek_fe, 0
  br i1 %ek_hfe, label %ke_add_en, label %ke_chk_sv
ke_chk_sv:
  %sv_slt32 = icmp slt i32 %slot, 128
  br i1 %sv_slt32, label %ke_sv_hs, label %ke_sv_do
ke_sv_hs:
  %sv_s64 = sext i32 %slot to i64
  %sv_hsp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_subset, i64 0, i64 %sv_s64
  %sv_hs = load i32, ptr %sv_hsp, align 4
  %sv_skip = icmp ne i32 %sv_hs, 0
  br i1 %sv_skip, label %ke_n, label %ke_sv_do
ke_sv_do:
  %sv_lo = alloca i64, align 8
  %sv_hi = alloca i64, align 8
  %sv_ok = call i32 @gm_expr_range(ptr %ctx, ptr %en, ptr %sv_lo, ptr %sv_hi)
  %sv_b = icmp ne i32 %sv_ok, 0
  br i1 %sv_b, label %ke_sv_init, label %ke_n
ke_sv_init:
  %sv_l0 = load i64, ptr %sv_lo, align 8
  %sv_h0 = load i64, ptr %sv_hi, align 8
  br label %ke_sv_l
ke_sv_l:
  %sv_i = phi i64 [ %sv_l0, %ke_sv_init ], [ %nsv_i, %ke_sv_s ]
  %sv_d = icmp sgt i64 %sv_i, %sv_h0
  br i1 %sv_d, label %ke_n, label %ke_sv_s
ke_sv_s:
  call void @gm_slot_add_elem(i32 %slot, i64 %sv_i, i32 0)
  %nsv_i = add i64 %sv_i, 1
  br label %ke_sv_l
ke_add_en:
  call void @gm_slot_add_elem(i32 %slot, i64 %ek_fe, i32 1)
  br label %ke_n
ke_fold:
  %fok = call i32 @gm_fold_elem(ptr %ctx, ptr %en, ptr %ev_p)
  %fb = icmp ne i32 %fok, 0
  br i1 %fb, label %ke_add, label %ke_chk_sv
ke_add:
  %ev2 = load i64, ptr %ev_p, align 8
  %is_s = icmp eq i32 %ek, 3
  %is_m = icmp eq i32 %ek, 7
  %is_sm = or i1 %is_s, %is_m
  %en_i = zext i1 %is_sm to i32
  call void @gm_slot_add_elem(i32 %slot, i64 %ev2, i32 %en_i)
  br label %ke_n
ke_n:
  %nei = add i64 %ei, 1
  br label %ke_l
k_flt:
  %pfb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fbnd = load ptr, ptr %pfb, align 8
  %fb_nn = icmp ne ptr %fbnd, null
  br i1 %fb_nn, label %k_flt2, label %done
k_flt2:
  %pfp_c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %fpred_c = load ptr, ptr %pfp_c, align 8
  %fpred_st = call i32 @gm_fold_cond_static(ptr %ctx, ptr %fpred_c)
  %fpred_f = icmp eq i32 %fpred_st, 0
  br i1 %fpred_f, label %done, label %k_flt3
k_flt3:
  %pfd = getelementptr inbounds %AstNode, ptr %fbnd, i32 0, i32 5
  %fdom = load ptr, ptr %pfd, align 8
  %ndf = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fdom, i32 %slot, i32 %ndf)
  ret void
k_bin:
  %p_cbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %cbo = load i32, ptr %p_cbo, align 4
  %pbl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pbl, align 8
  %pbr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pbr, align 8
  %is_cross = icmp eq i32 %cbo, 24
  br i1 %is_cross, label %k_cross, label %k_bin_rec
k_cross:
  %clo1 = alloca i64, align 8
  %chi1 = alloca i64, align 8
  %clo2 = alloca i64, align 8
  %chi2 = alloca i64, align 8
  %cr1 = call i32 @gm_resolve_dom(ptr %ctx, ptr %bl, ptr %clo1, ptr %chi1, i32 0)
  %cr1_e = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %cr2 = call i32 @gm_resolve_dom(ptr %ctx, ptr %brn, ptr %clo2, ptr %chi2, i32 0)
  %cr2_e = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %cr12 = and i32 %cr1, %cr2
  %cr_ok = icmp ne i32 %cr12, 0
  br i1 %cr_ok, label %k_cross_l0, label %done
k_cross_l0:
  %cr_s64 = sext i32 %slot to i64
  %cr_tb = shl i64 %cr_s64, 2
  %cr_tp0 = getelementptr inbounds [520 x i32], ptr @g_gpu_slot_set_tup_is_enum, i64 0, i64 %cr_tb
  store i32 %cr1_e, ptr %cr_tp0, align 4
  %cr_tb1 = add i64 %cr_tb, 1
  %cr_tp1 = getelementptr inbounds [520 x i32], ptr @g_gpu_slot_set_tup_is_enum, i64 0, i64 %cr_tb1
  store i32 %cr2_e, ptr %cr_tp1, align 4
  %cl1 = load i64, ptr %clo1, align 8
  %ch1 = load i64, ptr %chi1, align 8
  %cl2 = load i64, ptr %clo2, align 8
  %ch2 = load i64, ptr %chi2, align 8
  %cpair = alloca [2 x i64], align 8
  br label %k_cr_o
k_cr_o:
  %ca = phi i64 [ %cl1, %k_cross_l0 ], [ %nca, %k_cr_on ]
  %cad = icmp sgt i64 %ca, %ch1
  br i1 %cad, label %done, label %k_cr_i
k_cr_i:
  %cb = phi i64 [ %cl2, %k_cr_o ], [ %ncb, %k_cr_is ]
  %cbd = icmp sgt i64 %cb, %ch2
  br i1 %cbd, label %k_cr_on, label %k_cr_is
k_cr_is:
  %cp0 = getelementptr inbounds [2 x i64], ptr %cpair, i64 0, i64 0
  %cp1 = getelementptr inbounds [2 x i64], ptr %cpair, i64 0, i64 1
  store i64 %ca, ptr %cp0, align 8
  store i64 %cb, ptr %cp1, align 8
  call void @gm_slot_add_tup(i32 %slot, i32 2, ptr %cpair)
  %ncb = add i64 %cb, 1
  br label %k_cr_i
k_cr_on:
  %nca = add i64 %ca, 1
  br label %k_cr_o
k_bin_rec:
  %ndb = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %bl, i32 %slot, i32 %ndb)
  %is_sminus = icmp eq i32 %cbo, 23
  br i1 %is_sminus, label %done, label %k_bin_rec_r
k_bin_rec_r:
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 %slot, i32 %ndb)
  ret void
k_if:
  %pit2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it2 = load ptr, ptr %pit2, align 8
  %pie2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie2 = load ptr, ptr %pie2, align 8
  %ndi = add i32 %depth, 1
  call void @gm_collect_const_set_into(ptr %ctx, ptr %it2, i32 %slot, i32 %ndi)
  call void @gm_collect_const_set_into(ptr %ctx, ptr %ie2, i32 %slot, i32 %ndi)
  ret void
k_case:
  %pcntc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cntc = load i64, ptr %pcntc, align 8
  %pitmc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %itmc = load ptr, ptr %pitmc, align 8
  %ndc = add i32 %depth, 1
  br label %kcc_l
kcc_l:
  %cci = phi i64 [ 0, %k_case ], [ %ncci, %kcc_s ]
  %ccd = icmp sge i64 %cci, %cntc
  br i1 %ccd, label %kcc_oth, label %kcc_s
kcc_s:
  %cap = getelementptr inbounds ptr, ptr %itmc, i64 %cci
  %carm = load ptr, ptr %cap, align 8
  %cpa1 = getelementptr inbounds %AstNode, ptr %carm, i32 0, i32 6
  %cae = load ptr, ptr %cpa1, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %cae, i32 %slot, i32 %ndc)
  %ncci = add i64 %cci, 1
  br label %kcc_l
kcc_oth:
  %pothc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %othc = load ptr, ptr %pothc, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %othc, i32 %slot, i32 %ndc)
  ret void
done:
  ret void
}

; Emit i32 single-bit mask (1 << idx) for element %r_elem in ref_slot's universe (0 if not in universe)
define internal i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_elem, i32 %ref_slot) {
entry:
  %s64 = sext i32 %ref_slot to i64
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %s64
  %cnt32 = load i32, ptr %cp, align 4
  %cnt = sext i32 %cnt32 to i64
  %base = shl i64 %s64, 4
  %r_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %step ]
  %acc = phi i64 [ %r_z, %entry ], [ %acc2, %step ]
  %d = icmp sge i64 %i, %cnt
  br i1 %d, label %done, label %step
step:
  %idx = add i64 %base, %i
  %ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %idx
  %ev = load i64, ptr %ep, align 8
  %r_ev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ev)
  %r_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_elem, i64 %r_ev, ptr @.g_t_i32)
  %bitv = shl i64 1, %i
  %r_bv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %bitv)
  %r_sel = call i64 @gm_emit_select(ptr %ctx, i64 %r_eq, i64 %r_bv, i64 %r_z, ptr @.g_t_i32)
  %acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %acc, i64 %r_sel, ptr @.g_t_i32)
  %ni = add i64 %i, 1
  br label %loop
done:
  ret i64 %acc
}

; Emit i32 single-bit mask (1 << i) matching tuple AST node <<e0, ..., ek-1>> in ref_slot's tuple universe
define internal i64 @gm_emit_tup_bit(ptr %ctx, ptr %tup_node, i32 %use_next, i32 %ref_slot) {
entry:
  %s64 = sext i32 %ref_slot to i64
  %tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %s64
  %tk32 = load i32, ptr %tkp, align 4
  %tk = sext i32 %tk32 to i64
  %p_tcn = getelementptr inbounds %AstNode, ptr %tup_node, i32 0, i32 9
  %tcn = load i64, ptr %p_tcn, align 8
  %ok1 = icmp sge i64 %tk, 2
  %ok2 = icmp eq i64 %tk, %tcn
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %eval_c, label %fail
eval_c:
  %p_tit = getelementptr inbounds %AstNode, ptr %tup_node, i32 0, i32 8
  %tit = load ptr, ptr %p_tit, align 8
  %cregs = alloca [4 x i64], align 8
  br label %el
el:
  %c = phi i64 [ 0, %eval_c ], [ %nc, %en ]
  %ed = icmp sge i64 %c, %tk
  br i1 %ed, label %match_init, label %es
es:
  %ep = getelementptr inbounds ptr, ptr %tit, i64 %c
  %enode = load ptr, ptr %ep, align 8
  %rv = call i64 @gm_emit_i32(ptr %ctx, ptr %enode, i32 %use_next)
  %vok = icmp sge i64 %rv, 0
  br i1 %vok, label %en, label %fail
en:
  %rp = getelementptr inbounds [4 x i64], ptr %cregs, i64 0, i64 %c
  store i64 %rv, ptr %rp, align 8
  %nc = add i64 %c, 1
  br label %el
match_init:
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %s64
  %cnt32 = load i32, ptr %cp, align 4
  %cnt = sext i32 %cnt32 to i64
  %base = shl i64 %s64, 4
  %r_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_t1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %ml
ml:
  %i = phi i64 [ 0, %match_init ], [ %ni, %mn ]
  %acc = phi i64 [ %r_z, %match_init ], [ %acc2, %mn ]
  %md = icmp sge i64 %i, %cnt
  br i1 %md, label %mdone, label %ms
ms:
  %eidx = add i64 %base, %i
  %tbase = shl i64 %eidx, 2
  br label %cl
cl:
  %ci = phi i64 [ 0, %ms ], [ %nci, %cs ]
  %eq_a = phi i64 [ %r_t1, %ms ], [ %eq_a2, %cs ]
  %cd = icmp sge i64 %ci, %tk
  br i1 %cd, label %mn, label %cs
cs:
  %crp = getelementptr inbounds [4 x i64], ptr %cregs, i64 0, i64 %ci
  %crv = load i64, ptr %crp, align 8
  %ti = add i64 %tbase, %ci
  %tvp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %ti
  %tv = load i64, ptr %tvp, align 8
  %r_tv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %tv)
  %r_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %crv, i64 %r_tv, ptr @.g_t_i32)
  %eq_a2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %eq_a, i64 %r_eq, ptr @.g_t_i1)
  %nci = add i64 %ci, 1
  br label %cl
mn:
  %bitv = shl i64 1, %i
  %r_bv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %bitv)
  %r_sel = call i64 @gm_emit_select(ptr %ctx, i64 %eq_a, i64 %r_bv, i64 %r_z, ptr @.g_t_i32)
  %acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %acc, i64 %r_sel, ptr @.g_t_i32)
  %ni = add i64 %i, 1
  br label %ml
mdone:
  ret i64 %acc
fail:
  ret i64 -1
}

; Lower ANY set expression into an i32 bitmask over ref_slot's universe (0..33)
define internal i64 @gm_emit_set_mask(ptr %ctx, ptr %node, i32 %use_next, i32 %ref_slot) {
entry:
  %n0 = icmp eq ptr %node, null
  br i1 %n0, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %fail [
    i32 4,  label %k_id
    i32 5,  label %k_pr
    i32 10, label %k_un_m
    i32 11, label %k_bin
    i32 14, label %k_if
    i32 15, label %k_case
    i32 17, label %k_let_m
    i32 23, label %k_enum
    i32 24, label %k_flt
    i32 25, label %k_smap_m
    i32 31, label %k_rec_set_m
    i32 33, label %k_field_m
    i32 36, label %k_fapp_m
    i32 6,  label %k_at_m
    i32 40, label %k_call_m
    i32 41, label %k_modref_m
  ]
k_field_m:
  %kfm_b0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %kfm_b0 = load ptr, ptr %kfm_b0p, align 8
  %kfm_b0nn = icmp ne ptr %kfm_b0, null
  br i1 %kfm_b0nn, label %k_field_m2, label %fail
k_field_m2:
  %kfm_b0k = load i32, ptr %kfm_b0, align 4
  %kfm_bpr = icmp eq i32 %kfm_b0k, 5
  br i1 %kfm_bpr, label %k_field_m_pr, label %k_field_m3
k_field_m_pr:
  %kfm_prp = getelementptr inbounds %AstNode, ptr %kfm_b0, i32 0, i32 5
  %kfm_prb = load ptr, ptr %kfm_prp, align 8
  %kfm_prnn = icmp ne ptr %kfm_prb, null
  br i1 %kfm_prnn, label %k_field_m3, label %fail
k_field_m3:
  %kfm_bn = phi ptr [ %kfm_b0, %k_field_m2 ], [ %kfm_prb, %k_field_m_pr ]
  %kfm_un = phi i32 [ %use_next, %k_field_m2 ], [ 1, %k_field_m_pr ]
  %kfm_bk = load i32, ptr %kfm_bn, align 4
  %kfm_bid = icmp eq i32 %kfm_bk, 4
  br i1 %kfm_bid, label %k_field_m4, label %fail
k_field_m4:
  %kfm_vsp = getelementptr inbounds %AstNode, ptr %kfm_bn, i32 0, i32 1
  %kfm_vs = load i32, ptr %kfm_vsp, align 4
  %kfm_fsp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %kfm_fs = load i32, ptr %kfm_fsp, align 4
  %kfm_sl = call i32 @gm_find_slot(ptr %ctx, i32 %kfm_vs, i32 %kfm_fs)
  %kfm_ok = icmp sge i32 %kfm_sl, 0
  br i1 %kfm_ok, label %k_field_m5, label %fail
k_field_m5:
  %kfm_sl64 = sext i32 %kfm_sl to i64
  %kfm_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %kfm_sl64
  %kfm_isv = load i32, ptr %kfm_isp, align 4
  %kfm_set = icmp ne i32 %kfm_isv, 0
  br i1 %kfm_set, label %k_field_m6, label %fail
k_field_m6:
  %kfm_unb = icmp ne i32 %kfm_un, 0
  %kfm_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %kfm_sl64
  %kfm_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %kfm_sl64
  %kfm_rp = select i1 %kfm_unb, ptr %kfm_np, ptr %kfm_cp
  %kfm_rv = load i64, ptr %kfm_rp, align 8
  %kfm_rok = icmp sge i64 %kfm_rv, 0
  br i1 %kfm_rok, label %k_id_same, label %fail
k_modref_m:
  %mrm_bp = alloca ptr, align 8
  %mrm_om = alloca ptr, align 8
  %mrm_onl = alloca i32, align 4
  %mrm_rc = call i32 @gm_bind_mod_ref(ptr %ctx, ptr %node, i32 %use_next, ptr %mrm_bp, ptr %mrm_om, ptr %mrm_onl)
  %mrm_ok = icmp eq i32 %mrm_rc, 0
  br i1 %mrm_ok, label %k_modref_m2, label %fail
k_modref_m2:
  %mrm_b = load ptr, ptr %mrm_bp, align 8
  %r_mrm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %mrm_b, i32 %use_next, i32 %ref_slot)
  %mrm_omv = load ptr, ptr %mrm_om, align 8
  %p_mrm_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  store ptr %mrm_omv, ptr %p_mrm_m, align 8
  %mrm_old = load i32, ptr %mrm_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %mrm_old)
  ret i64 %r_mrm
k_rec_set_m:
  %p_rsmi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %rsmi = load ptr, ptr %p_rsmi, align 8
  %p_rsmc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rsmc = load i64, ptr %p_rsmc, align 8
  %rsm_mask = call i64 @gm_enum_rec_set_mask(ptr %ctx, ptr %rsmi, i64 0, i64 %rsmc, i64 0, i32 %ref_slot, i32 0)
  %rsm_ok = icmp sge i64 %rsm_mask, 0
  br i1 %rsm_ok, label %k_rec_set_m_ret, label %fail
k_rec_set_m_ret:
  %r_rsm = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rsm_mask)
  ret i64 %r_rsm
k_un_m:
  %p_umo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %umo = load i32, ptr %p_umo, align 4
  %um_dom = icmp eq i32 %umo, 5
  br i1 %um_dom, label %k_un_dom, label %k_un_chk_uni
k_un_chk_uni:
  %um_uni = icmp eq i32 %umo, 4
  br i1 %um_uni, label %k_un_uni, label %fail
k_un_uni:
  %p_uuc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uuc = load ptr, ptr %p_uuc, align 8
  %uuc_nn = icmp ne ptr %uuc, null
  br i1 %uuc_nn, label %k_un_uni2, label %fail
k_un_uni2:
  %uuk = load i32, ptr %uuc, align 4
  %uu_smap = icmp eq i32 %uuk, 25
  br i1 %uu_smap, label %k_uu_smap, label %k_uu_chk_enum
k_uu_smap:
  %p_uumc = getelementptr inbounds %AstNode, ptr %uuc, i32 0, i32 9
  %uumc = load i64, ptr %p_uumc, align 8
  %uum_1 = icmp eq i64 %uumc, 1
  br i1 %uum_1, label %k_uu_smap1, label %fail
k_uu_smap1:
  %p_uue = getelementptr inbounds %AstNode, ptr %uuc, i32 0, i32 5
  %uue = load ptr, ptr %p_uue, align 8
  %p_uubi = getelementptr inbounds %AstNode, ptr %uuc, i32 0, i32 8
  %uubi = load ptr, ptr %p_uubi, align 8
  %uub = load ptr, ptr %uubi, align 8
  %uub_nn = icmp ne ptr %uub, null
  br i1 %uub_nn, label %k_uu_smap2, label %fail
k_uu_smap2:
  %p_uuvs = getelementptr inbounds %AstNode, ptr %uub, i32 0, i32 1
  %uuvs = load i32, ptr %p_uuvs, align 4
  %p_uudom = getelementptr inbounds %AstNode, ptr %uub, i32 0, i32 5
  %uudom = load ptr, ptr %p_uudom, align 8
  %uu_lo_p = alloca i64, align 8
  %uu_hi_p = alloca i64, align 8
  %uu_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %uudom, ptr %uu_lo_p, ptr %uu_hi_p, i32 0)
  %uu_db = icmp ne i32 %uu_dok, 0
  br i1 %uu_db, label %k_uu_smap3, label %fail
k_uu_smap3:
  %uu_lo = load i64, ptr %uu_lo_p, align 8
  %uu_hi = load i64, ptr %uu_hi_p, align 8
  %uu_sp0 = sub i64 %uu_hi, %uu_lo
  %uu_sp = add i64 %uu_sp0, 1
  %uu_ok1 = icmp sge i64 %uu_sp, 1
  %uu_ok2 = icmp sle i64 %uu_sp, 16
  %uu_ok = and i1 %uu_ok1, %uu_ok2
  br i1 %uu_ok, label %k_uu_loop0, label %fail
k_uu_loop0:
  %r_uu_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %p_uunloc = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %uu_oldnl = load i32, ptr %p_uunloc, align 4
  %uu_fit = icmp slt i32 %uu_oldnl, 32
  br i1 %uu_fit, label %k_uu_loop, label %fail
k_uu_loop:
  %uu_v = phi i64 [ %uu_lo, %k_uu_loop0 ], [ %uu_nv, %k_uu_next ]
  %r_uu_acc = phi i64 [ %r_uu_acc0, %k_uu_loop0 ], [ %r_uu_acc2, %k_uu_next ]
  %uu_done = icmp sgt i64 %uu_v, %uu_hi
  br i1 %uu_done, label %k_uu_ret, label %k_uu_step
k_uu_step:
  %r_uuv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %uu_v)
  %uu_nl64 = sext i32 %uu_oldnl to i64
  %uu_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %uu_nl64
  %uu_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %uu_nl64
  store i32 %uuvs, ptr %uu_lsp, align 4
  store i64 %r_uuv, ptr %uu_lrp, align 8
  %uu_hcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %uu_nl64
  %uu_cvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %uu_nl64
  store i32 1, ptr %uu_hcp, align 4
  store i64 %uu_v, ptr %uu_cvp, align 8
  %uu_nl1 = add i32 %uu_oldnl, 1
  store i32 %uu_nl1, ptr %p_uunloc, align 4
  %r_uu_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %uue, i32 %use_next, i32 %ref_slot)
  call void @gm_unbind_locals(ptr %ctx, i32 %uu_oldnl)
  %uu_mok = icmp sge i64 %r_uu_m, 0
  br i1 %uu_mok, label %k_uu_next, label %fail
k_uu_next:
  %r_uu_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_uu_acc, i64 %r_uu_m, ptr @.g_t_i32)
  %uu_nv = add i64 %uu_v, 1
  br label %k_uu_loop
k_uu_ret:
  ret i64 %r_uu_acc
k_uu_chk_enum:
  %uu_enum = icmp eq i32 %uuk, 23
  br i1 %uu_enum, label %k_uu_enum, label %fail
k_uu_enum:
  %r_ue_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %p_uei = getelementptr inbounds %AstNode, ptr %uuc, i32 0, i32 8
  %uei = load ptr, ptr %p_uei, align 8
  %p_uec = getelementptr inbounds %AstNode, ptr %uuc, i32 0, i32 9
  %uec = load i64, ptr %p_uec, align 8
  br label %k_ue_loop
k_ue_loop:
  %uei_i = phi i64 [ 0, %k_uu_enum ], [ %nuei_i, %k_ue_next ]
  %r_ue_acc = phi i64 [ %r_ue_acc0, %k_uu_enum ], [ %r_ue_acc2, %k_ue_next ]
  %ue_d = icmp sge i64 %uei_i, %uec
  br i1 %ue_d, label %k_ue_ret, label %k_ue_step
k_ue_step:
  %ue_ep = getelementptr inbounds ptr, ptr %uei, i64 %uei_i
  %ue_en = load ptr, ptr %ue_ep, align 8
  %r_ue_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %ue_en, i32 %use_next, i32 %ref_slot)
  %ue_mok = icmp sge i64 %r_ue_m, 0
  br i1 %ue_mok, label %k_ue_next, label %fail
k_ue_next:
  %r_ue_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_ue_acc, i64 %r_ue_m, ptr @.g_t_i32)
  %nuei_i = add i64 %uei_i, 1
  br label %k_ue_loop
k_ue_ret:
  ret i64 %r_ue_acc
k_un_dom:
  %p_udc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %udc = load ptr, ptr %p_udc, align 8
  %ud_lo_p = alloca i64, align 8
  %ud_hi_p = alloca i64, align 8
  %ud_ok = call i32 @gm_find_func_dom_bounds(ptr %ctx, ptr %udc, ptr %ud_lo_p, ptr %ud_hi_p)
  %ud_b = icmp ne i32 %ud_ok, 0
  br i1 %ud_b, label %k_un_dom2, label %fail
k_un_dom2:
  %ud_lo = load i64, ptr %ud_lo_p, align 8
  %ud_hi = load i64, ptr %ud_hi_p, align 8
  %r_ud_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ud_lo)
  %r_ud_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ud_hi)
  br label %rng_mask
k_fapp_m:
  %fm_sl = call i32 @gm_find_fapp_slot(ptr %ctx, ptr %node)
  %fm_ok = icmp sge i32 %fm_sl, 0
  br i1 %fm_ok, label %k_fapp_m2, label %k_fapp_const_op
k_fapp_const_op:
  ; Constant set-valued function operator: F == [x \in D |-> SetExpr], applied as F[arg]
  ; Also resolves .cfg CONSTANT overrides (e.g. Succ <- SuccVal)
  %p_fm0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fm0 = load ptr, ptr %p_fm0, align 8
  %p_fmc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %fmc = load i64, ptr %p_fmc, align 8
  %fm_ok0 = icmp ne ptr %fm0, null
  %fm_ok1 = icmp eq i64 %fmc, 1
  %fm_ok01 = and i1 %fm_ok0, %fm_ok1
  br i1 %fm_ok01, label %k_fapp_cop1, label %fail
k_fapp_cop1:
  %fm0k = load i32, ptr %fm0, align 4
  %fm0_id = icmp eq i32 %fm0k, 4
  br i1 %fm0_id, label %k_fapp_cop2, label %fail
k_fapp_cop2:
  %p_fmi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fmi = load ptr, ptr %p_fmi, align 8
  %fm_arg = load ptr, ptr %fmi, align 8
  %r_fm_arg = call i64 @gm_emit_i32(ptr %ctx, ptr %fm_arg, i32 %use_next)
  %fm_aok = icmp sge i64 %r_fm_arg, 0
  br i1 %fm_aok, label %k_fapp_cop3, label %fail
k_fapp_cop3:
  %p_fms = getelementptr inbounds %AstNode, ptr %fm0, i32 0, i32 1
  %fms = load i32, ptr %p_fms, align 4
  %p_fmmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %fmmod = load ptr, ptr %p_fmmod, align 8
  %fmop0 = call ptr @module_find_op(ptr %fmmod, i32 %fms)
  %h_fmop0 = icmp ne ptr %fmop0, null
  br i1 %h_fmop0, label %k_fapp_cop5, label %k_fapp_cfg
k_fapp_cfg:
  %p_fmcfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %fmcfg = load ptr, ptr %p_fmcfg, align 8
  %p_fmca = getelementptr inbounds %Config, ptr %fmcfg, i32 0, i32 8
  %fmca = load ptr, ptr %p_fmca, align 8
  %p_fmnc = getelementptr inbounds %Config, ptr %fmcfg, i32 0, i32 9
  %fmnc = load i64, ptr %p_fmnc, align 8
  br label %k_fapp_cfgl
k_fapp_cfgl:
  %fmci = phi i64 [ 0, %k_fapp_cfg ], [ %nfmci, %k_fapp_cfgn ]
  %fmcd = icmp sge i64 %fmci, %fmnc
  br i1 %fmcd, label %k_fapp_pk_m, label %k_fapp_cfgs
k_fapp_cfgs:
  %fmcsl = getelementptr inbounds ptr, ptr %fmca, i64 %fmci
  %fmcp = load ptr, ptr %fmcsl, align 8
  %fm_lhsp = getelementptr inbounds %AstNode, ptr %fmcp, i32 0, i32 1
  %fm_lhs = load i32, ptr %fm_lhsp, align 4
  %fm_cm = icmp eq i32 %fm_lhs, %fms
  br i1 %fm_cm, label %k_fapp_cfgh, label %k_fapp_cfgn
k_fapp_cfgh:
  %fm_rp = getelementptr inbounds %AstNode, ptr %fmcp, i32 0, i32 5
  %fm_rn = load ptr, ptr %fm_rp, align 8
  %fm_rnn = icmp ne ptr %fm_rn, null
  br i1 %fm_rnn, label %k_fapp_cfgh2, label %fail
k_fapp_cfgh2:
  %fm_rk = load i32, ptr %fm_rn, align 4
  %fm_rid = icmp eq i32 %fm_rk, 4
  br i1 %fm_rid, label %k_fapp_cfgh3, label %fail
k_fapp_cfgh3:
  %fm_rsp = getelementptr inbounds %AstNode, ptr %fm_rn, i32 0, i32 1
  %fm_rs = load i32, ptr %fm_rsp, align 4
  %fmop1 = call ptr @module_find_op(ptr %fmmod, i32 %fm_rs)
  %h_fmop1 = icmp ne ptr %fmop1, null
  br i1 %h_fmop1, label %k_fapp_cop5, label %fail
k_fapp_cfgn:
  %nfmci = add i64 %fmci, 1
  br label %k_fapp_cfgl
k_fapp_cop5:
  %fmop = phi ptr [ %fmop0, %k_fapp_cop3 ], [ %fmop1, %k_fapp_cfgh3 ]
  %p_fmnp = getelementptr inbounds %AstNode, ptr %fmop, i32 0, i32 9
  %fmnp = load i64, ptr %p_fmnp, align 8
  %fm_is0 = icmp eq i64 %fmnp, 0
  br i1 %fm_is0, label %k_fapp_cop6, label %fail
k_fapp_cop6:
  %p_fmbd = getelementptr inbounds %AstNode, ptr %fmop, i32 0, i32 5
  %fmbd = load ptr, ptr %p_fmbd, align 8
  %fmbd_nn = icmp ne ptr %fmbd, null
  br i1 %fmbd_nn, label %k_fapp_cop7, label %fail
k_fapp_cop7:
  %fmbk = load i32, ptr %fmbd, align 4
  %fm_isfd = icmp eq i32 %fmbk, 34
  br i1 %fm_isfd, label %k_fapp_cop8, label %k_fapp_eval_c
k_fapp_eval_c:
  %r_fm_ec = call i64 @gm_eval_const_fn_mask(ptr %ctx, ptr %fm0, i64 %r_fm_arg, i32 %ref_slot)
  %fm_ec_ok = icmp sge i64 %r_fm_ec, 0
  br i1 %fm_ec_ok, label %k_fapp_ec_ret, label %k_fapp_pk_m
k_fapp_ec_ret:
  ret i64 %r_fm_ec
k_fapp_pk_m:
  ; Fallback: packed 2-tuple of set masks (e.g. view[1], view[2] in StaleShrink)
  %r_fm_pk = call i64 @gm_emit_i32(ptr %ctx, ptr %node, i32 %use_next)
  %fm_pk_ok = icmp sge i64 %r_fm_pk, 0
  br i1 %fm_pk_ok, label %k_fapp_pk_ret, label %fail
k_fapp_pk_ret:
  ret i64 %r_fm_pk
k_fapp_cop8:
  %p_fmbc = getelementptr inbounds %AstNode, ptr %fmbd, i32 0, i32 9
  %fmbc = load i64, ptr %p_fmbc, align 8
  %fm_bc1 = icmp eq i64 %fmbc, 1
  br i1 %fm_bc1, label %k_fapp_cop9, label %fail
k_fapp_cop9:
  %p_fmbi = getelementptr inbounds %AstNode, ptr %fmbd, i32 0, i32 8
  %fmbi = load ptr, ptr %p_fmbi, align 8
  %fmb0 = load ptr, ptr %fmbi, align 8
  %p_fmps = getelementptr inbounds %AstNode, ptr %fmb0, i32 0, i32 1
  %fmps = load i32, ptr %p_fmps, align 4
  %p_fmbody = getelementptr inbounds %AstNode, ptr %fmbd, i32 0, i32 5
  %fmbody = load ptr, ptr %p_fmbody, align 8
  %p_fmnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %fm_onl = load i32, ptr %p_fmnl, align 4
  %fm_fit = icmp slt i32 %fm_onl, 32
  br i1 %fm_fit, label %k_fapp_cop10, label %fail
k_fapp_cop10:
  %fm_nl64 = sext i32 %fm_onl to i64
  %fm_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %fm_nl64
  %fm_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %fm_nl64
  store i32 %fmps, ptr %fm_lsp, align 4
  store i64 %r_fm_arg, ptr %fm_lrp, align 8
  %fm_nl1 = add i32 %fm_onl, 1
  store i32 %fm_nl1, ptr %p_fmnl, align 4
  %r_fm_res = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fmbody, i32 %use_next, i32 %ref_slot)
  call void @gm_unbind_locals(ptr %ctx, i32 %fm_onl)
  ret i64 %r_fm_res
k_fapp_m2:
  %fm_sl64 = sext i32 %fm_sl to i64
  %fm_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fm_sl64
  %fm_isv = load i32, ptr %fm_isp, align 4
  %fm_isb = icmp ne i32 %fm_isv, 0
  br i1 %fm_isb, label %k_fapp_m3, label %fail
k_fapp_m3:
  %r_fm = call i64 @gm_emit_i32(ptr %ctx, ptr %node, i32 %use_next)
  %fm_rok = icmp sge i64 %r_fm, 0
  br i1 %fm_rok, label %k_id_same, label %fail
k_at_m:
  %am_sl = load i32, ptr @g_gpu_at_set_slot, align 4
  %am_ok = icmp sge i32 %am_sl, 0
  br i1 %am_ok, label %k_at_m2, label %fail
k_at_m2:
  %p_am_reg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  %r_am = load i64, ptr %p_am_reg, align 8
  %am_rok = icmp sge i64 %r_am, 0
  br i1 %am_rok, label %k_id_same, label %fail
k_let_m:
  %lm_onl = alloca i32, align 4
  %lm_br = call i32 @gm_bind_let_defs(ptr %ctx, ptr %node, i32 %use_next, ptr %lm_onl)
  %lm_ok = icmp eq i32 %lm_br, 0
  br i1 %lm_ok, label %k_let_m2, label %fail
k_let_m2:
  %p_lmb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lmb = load ptr, ptr %p_lmb, align 8
  %r_lm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %lmb, i32 %use_next, i32 %ref_slot)
  %lm_old = load i32, ptr %lm_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %lm_old)
  ret i64 %r_lm
k_call_m:
  %cm_bp = alloca ptr, align 8
  %cm_onl = alloca i32, align 4
  %cm_br = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 %use_next, ptr %cm_bp, ptr %cm_onl)
  %cm_ok = icmp eq i32 %cm_br, 0
  br i1 %cm_ok, label %k_call_m2, label %fail
k_call_m2:
  %cm_b = load ptr, ptr %cm_bp, align 8
  %r_cm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %cm_b, i32 %use_next, i32 %ref_slot)
  %cm_old = load i32, ptr %cm_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %cm_old)
  ret i64 %r_cm
k_smap_m:
  ; { e : x \in D } -> emit bitmask over ref_slot
  %p_smmc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %smmc = load i64, ptr %p_smmc, align 8
  %smm_1 = icmp eq i64 %smmc, 1
  br i1 %smm_1, label %k_smap_m2, label %fail
k_smap_m2:
  %p_smme = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %smme = load ptr, ptr %p_smme, align 8
  %p_smmi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %smmi = load ptr, ptr %p_smmi, align 8
  %smmb = load ptr, ptr %smmi, align 8
  %p_smms = getelementptr inbounds %AstNode, ptr %smmb, i32 0, i32 1
  %smms = load i32, ptr %p_smms, align 4
  %p_smmd = getelementptr inbounds %AstNode, ptr %smmb, i32 0, i32 5
  %smmd = load ptr, ptr %p_smmd, align 8
  %smm_nl_p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %smm_nl = load i32, ptr %smm_nl_p, align 4
  %smm_nl_ok = icmp slt i32 %smm_nl, 32
  br i1 %smm_nl_ok, label %k_smap_dom, label %fail
k_smap_dom:
  %smm_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %smmd, i32 0)
  %smm_tmp = icmp slt i32 %smm_ref0, 0
  br i1 %smm_tmp, label %k_smap_pop, label %k_smap_dm
k_smap_pop:
  %smm_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 129
  store i32 0, ptr %smm_tcp, align 4
  %smm_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 129
  store i32 0, ptr %smm_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %smmd, i32 129, i32 0)
  br label %k_smap_dm
k_smap_dm:
  %smm_dref = phi i32 [ %smm_ref0, %k_smap_dom ], [ 129, %k_smap_pop ]
  %r_smmdm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %smmd, i32 %use_next, i32 %smm_dref)
  %ok_smmdm = icmp sge i64 %r_smmdm, 0
  br i1 %ok_smmdm, label %k_smap_init, label %fail
k_smap_init:
  %smm_dr64 = sext i32 %smm_dref to i64
  %smm_dcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %smm_dr64
  %smm_dcnt32 = load i32, ptr %smm_dcp, align 4
  %smm_dcnt = sext i32 %smm_dcnt32 to i64
  %smm_dbase = shl i64 %smm_dr64, 4
  %smm_nl64 = sext i32 %smm_nl to i64
  %smm_nl1 = add i32 %smm_nl, 1
  %r_smmz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %smm_ek = load i32, ptr %smme, align 4
  %smm_e_tup = icmp eq i32 %smm_ek, 26
  %smm_dtkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %smm_dr64
  %smm_dtk32 = load i32, ptr %smm_dtkp, align 4
  %smm_d_tup = icmp sgt i32 %smm_dtk32, 0
  br label %k_smap_loop
k_smap_loop:
  %smmi_k = phi i64 [ 0, %k_smap_init ], [ %nsmmi_k, %k_smap_next ]
  %smm_acc = phi i64 [ %r_smmz, %k_smap_init ], [ %smm_acc2, %k_smap_next ]
  %smm_d = icmp sge i64 %smmi_k, %smm_dcnt
  br i1 %smm_d, label %k_smap_done, label %k_smap_step
k_smap_step:
  %smm_didx = add i64 %smm_dbase, %smmi_k
  br i1 %smm_d_tup, label %k_smap_btup, label %k_smap_bsc
k_smap_btup:
  %smm_dtk = sext i32 %smm_dtk32 to i64
  %smm_tb = shl i64 %smm_didx, 2
  %smm_lb = shl i64 %smm_nl64, 2
  %smm_ltkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %smm_nl64
  store i32 %smm_dtk32, ptr %smm_ltkp, align 4
  br label %k_smap_btl
k_smap_btl:
  %stc = phi i64 [ 0, %k_smap_btup ], [ %nstc, %k_smap_bts ]
  %std = icmp sge i64 %stc, %smm_dtk
  br i1 %std, label %k_smap_btfin, label %k_smap_bts
k_smap_bts:
  %sti = add i64 %smm_tb, %stc
  %stvp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %sti
  %stv = load i64, ptr %stvp, align 8
  %r_stv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %stv)
  %sli = add i64 %smm_lb, %stc
  %slp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %sli
  store i64 %r_stv, ptr %slp, align 8
  %nstc = add i64 %stc, 1
  br label %k_smap_btl
k_smap_btfin:
  %r_stz = call i64 @gm_emit_const_i32(ptr %ctx, i64 %smmi_k)
  br label %k_smap_eval
k_smap_bsc:
  %smm_dep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %smm_didx
  %smm_dev = load i64, ptr %smm_dep, align 8
  %r_smmdev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %smm_dev)
  br label %k_smap_eval
k_smap_eval:
  %r_smm_bind = phi i64 [ %r_stz, %k_smap_btfin ], [ %r_smmdev, %k_smap_bsc ]
  %smm_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %smm_nl64
  store i32 %smms, ptr %smm_lsp, align 4
  %smm_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %smm_nl64
  store i64 %r_smm_bind, ptr %smm_lrp, align 8
  store i32 %smm_nl1, ptr %smm_nl_p, align 4
  br i1 %smm_e_tup, label %k_smap_et, label %k_smap_es
k_smap_et:
  %r_smmeb_t = call i64 @gm_emit_tup_bit(ptr %ctx, ptr %smme, i32 %use_next, i32 %ref_slot)
  call void @gm_unbind_locals(ptr %ctx, i32 %smm_nl)
  %ok_smmet = icmp sge i64 %r_smmeb_t, 0
  br i1 %ok_smmet, label %k_smap_next, label %fail
k_smap_es:
  %r_smmval = call i64 @gm_emit_i32(ptr %ctx, ptr %smme, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %smm_nl)
  %ok_smmv = icmp sge i64 %r_smmval, 0
  br i1 %ok_smmv, label %k_smap_esb, label %fail
k_smap_esb:
  %r_smmeb_s = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_smmval, i32 %ref_slot)
  br label %k_smap_next
k_smap_next:
  %r_smmeb = phi i64 [ %r_smmeb_t, %k_smap_et ], [ %r_smmeb_s, %k_smap_esb ]
  %smm_bit = shl i64 1, %smmi_k
  %r_smmbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %smm_bit)
  %r_smmin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_smmdm, i64 %r_smmbv, ptr @.g_t_i32)
  %r_smminb = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_smmin, i64 %r_smmz, ptr @.g_t_i32)
  %r_smmpick = call i64 @gm_emit_select(ptr %ctx, i64 %r_smminb, i64 %r_smmeb, i64 %r_smmz, ptr @.g_t_i32)
  %smm_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %smm_acc, i64 %r_smmpick, ptr @.g_t_i32)
  %nsmmi_k = add i64 %smmi_k, 1
  br label %k_smap_loop
k_smap_done:
  ret i64 %smm_acc
k_pr:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %rp = call i64 @gm_emit_set_mask(ptr %ctx, ptr %c0, i32 1, i32 %ref_slot)
  ret i64 %rp
k_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  ; Check local set-valued variable first (from SUBSET quant, LET, or op arg)
  %li_m = call i32 @gm_find_local_idx(ptr %ctx, i32 %s)
  %has_lim = icmp sge i32 %li_m, 0
  br i1 %has_lim, label %k_id_loc_m, label %k_id_chk_st
k_id_loc_m:
  %li64_m = sext i32 %li_m to i64
  %lssp_m = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %li64_m
  %lssv_m = load i32, ptr %lssp_m, align 4
  %l_isset = icmp sge i32 %lssv_m, 0
  br i1 %l_isset, label %k_id_loc_rd, label %k_id_loc_op_m
k_id_loc_op_m:
  %lopp_m = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %li64_m
  %lopn_m = load ptr, ptr %lopp_m, align 8
  %lonn_m = icmp ne ptr %lopn_m, null
  br i1 %lonn_m, label %k_id_loc_op_m2, label %k_id_loc_rd
k_id_loc_op_m2:
  %r_lom = call i64 @gm_emit_set_mask(ptr %ctx, ptr %lopn_m, i32 %use_next, i32 %ref_slot)
  ret i64 %r_lom
k_id_loc_rd:
  %lrp_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %li64_m
  %lrv_m = load i64, ptr %lrp_m, align 8
  br label %k_id_same
k_id_chk_st:
  %sl = call i32 @gm_find_slot(ptr %ctx, i32 %s, i32 0)
  %has_sl = icmp sge i32 %sl, 0
  br i1 %has_sl, label %k_id_sl, label %k_id_op
k_id_sl:
  %sl64 = sext i32 %sl to i64
  %isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %sl64
  %isv = load i32, ptr %isp, align 4
  %isb = icmp ne i32 %isv, 0
  br i1 %isb, label %k_id_rd, label %fail
k_id_rd:
  %unb = icmp ne i32 %use_next, 0
  %p_em = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %em = load i32, ptr %p_em, align 4
  %is_init_m = icmp eq i32 %em, 0
  %use_n = or i1 %unb, %is_init_m
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sl64
  %crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sl64
  %vptr = select i1 %use_n, ptr %nrp, ptr %crp
  %rv0 = load i64, ptr %vptr, align 8
  %vok = icmp sge i64 %rv0, 0
  br i1 %vok, label %k_id_same, label %fail
k_id_same:
  %rv = phi i64 [ %lrv_m, %k_id_loc_rd ], [ %rv0, %k_id_rd ], [ %r_fm, %k_fapp_m3 ], [ %r_am, %k_at_m2 ], [ %kfm_rv, %k_field_m6 ]
  %src_sl = phi i32 [ %lssv_m, %k_id_loc_rd ], [ %sl, %k_id_rd ], [ %fm_sl, %k_fapp_m3 ], [ %am_sl, %k_at_m2 ], [ %kfm_sl, %k_field_m6 ]
  %same = icmp eq i32 %src_sl, %ref_slot
  br i1 %same, label %ret_rv, label %k_id_remap
ret_rv:
  ret i64 %rv
k_id_remap:
  ; Remap bits from src_sl's universe to ref_slot's universe (handles both scalar and tuple-set universes)
  %src_sl64 = sext i32 %src_sl to i64
  %ref_sl64 = sext i32 %ref_slot to i64
  %cp_s = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %src_sl64
  %cnt_s32 = load i32, ptr %cp_s, align 4
  %cnt_s = sext i32 %cnt_s32 to i64
  %base_s = shl i64 %src_sl64, 4
  %tkp_s = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %src_sl64
  %tk_s32 = load i32, ptr %tkp_s, align 4
  %tkp_d = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %ref_sl64
  %tk_d32 = load i32, ptr %tkp_d, align 4
  %cp_d = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %ref_sl64
  %cnt_d32 = load i32, ptr %cp_d, align 4
  %cnt_d = sext i32 %cnt_d32 to i64
  %base_d = shl i64 %ref_sl64, 4
  %rm_istup = icmp sge i32 %tk_s32, 2
  %tk_s64 = sext i32 %tk_s32 to i64
  %r_z0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %rm_l
rm_l:
  %ri = phi i64 [ 0, %k_id_remap ], [ %nri, %rm_join ]
  %racc = phi i64 [ %r_z0, %k_id_remap ], [ %racc2, %rm_join ]
  %rd = icmp sge i64 %ri, %cnt_s
  br i1 %rd, label %rm_done, label %rm_s
rm_s:
  %ridx = add i64 %base_s, %ri
  %rbitv = shl i64 1, %ri
  %r_rbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rbitv)
  %r_and = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %rv, i64 %r_rbv, ptr @.g_t_i32)
  %r_nz = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_and, i64 %r_z0, ptr @.g_t_i32)
  br i1 %rm_istup, label %rm_tup_chk, label %rm_sc
rm_tup_chk:
  %rm_tkeq = icmp eq i32 %tk_s32, %tk_d32
  br i1 %rm_tkeq, label %rm_tup_l, label %rm_tup_miss
rm_tup_l:
  %rj = phi i64 [ 0, %rm_tup_chk ], [ %nrj, %rm_tup_n ]
  %rm_jd = icmp sge i64 %rj, %cnt_d
  br i1 %rm_jd, label %rm_tup_miss, label %rm_tup_c0
rm_tup_c0:
  %rm_stbase = shl i64 %ridx, 2
  %rm_didx = add i64 %base_d, %rj
  %rm_dtbase = shl i64 %rm_didx, 2
  br label %rm_tup_cl
rm_tup_cl:
  %rc = phi i64 [ 0, %rm_tup_c0 ], [ %nrc, %rm_tup_cs ]
  %rm_cd = icmp sge i64 %rc, %tk_s64
  br i1 %rm_cd, label %rm_tup_hit, label %rm_tup_cs
rm_tup_cs:
  %rm_si = add i64 %rm_stbase, %rc
  %rm_sp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %rm_si
  %rm_sv = load i64, ptr %rm_sp, align 8
  %rm_di = add i64 %rm_dtbase, %rc
  %rm_dp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %rm_di
  %rm_dv = load i64, ptr %rm_dp, align 8
  %rm_ceq = icmp eq i64 %rm_sv, %rm_dv
  %nrc = add i64 %rc, 1
  br i1 %rm_ceq, label %rm_tup_cl, label %rm_tup_n
rm_tup_n:
  %nrj = add i64 %rj, 1
  br label %rm_tup_l
rm_tup_hit:
  %rm_dbit = shl i64 1, %rj
  %r_dstb_t = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rm_dbit)
  br label %rm_join
rm_tup_miss:
  br label %rm_join
rm_sc:
  %rep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %ridx
  %rev = load i64, ptr %rep, align 8
  %r_evc = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rev)
  %r_dstb_s = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_evc, i32 %ref_slot)
  br label %rm_join
rm_join:
  %r_dstb = phi i64 [ %r_dstb_t, %rm_tup_hit ], [ %r_z0, %rm_tup_miss ], [ %r_dstb_s, %rm_sc ]
  %r_pick = call i64 @gm_emit_select(ptr %ctx, i64 %r_nz, i64 %r_dstb, i64 %r_z0, ptr @.g_t_i32)
  %racc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %racc, i64 %r_pick, ptr @.g_t_i32)
  %nri = add i64 %ri, 1
  br label %rm_l
rm_done:
  ret i64 %racc
k_id_op:
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %k_id_op2, label %k_id_cset
k_id_op2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %k_id_op3, label %fail
k_id_op3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %ro = call i64 @gm_emit_set_mask(ptr %ctx, ptr %ob, i32 %use_next, i32 %ref_slot)
  ret i64 %ro
k_id_cset:
  %clo_p = alloca i64, align 8
  %chi_p = alloca i64, align 8
  %fc = call i32 @gm_find_cset(ptr %ctx, i32 %s, ptr %clo_p, ptr %chi_p)
  %hfc = icmp ne i32 %fc, 0
  br i1 %hfc, label %k_cset_emit, label %fail
k_cset_emit:
  %clv = load i64, ptr %clo_p, align 8
  %chv = load i64, ptr %chi_p, align 8
  %r_cl = call i64 @gm_emit_const_i32(ptr %ctx, i64 %clv)
  %r_ch = call i64 @gm_emit_const_i32(ptr %ctx, i64 %chv)
  br label %rng_mask

k_enum:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ecnt = load i64, ptr %pcnt, align 8
  %r_eacc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %ke_l
ke_l:
  %ei = phi i64 [ 0, %k_enum ], [ %nei, %ke_next ]
  %eacc = phi i64 [ %r_eacc0, %k_enum ], [ %eacc2, %ke_next ]
  %ed = icmp sge i64 %ei, %ecnt
  br i1 %ed, label %ke_done, label %ke_s
ke_s:
  %ep = getelementptr inbounds ptr, ptr %it, i64 %ei
  %en = load ptr, ptr %ep, align 8
  %enk_m = load i32, ptr %en, align 4
  %en_is_tup = icmp eq i32 %enk_m, 26
  br i1 %en_is_tup, label %ke_s_tup, label %ke_s_sc
ke_s_tup:
  %r_eb_t = call i64 @gm_emit_tup_bit(ptr %ctx, ptr %en, i32 %use_next, i32 %ref_slot)
  %ok_ebt = icmp sge i64 %r_eb_t, 0
  br i1 %ok_ebt, label %ke_next, label %fail
ke_s_sc:
  %r_ev = call i64 @gm_emit_i32(ptr %ctx, ptr %en, i32 %use_next)
  %ok_ev = icmp sge i64 %r_ev, 0
  br i1 %ok_ev, label %ke_s_eb, label %fail
ke_s_eb:
  %r_eb_s = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_ev, i32 %ref_slot)
  br label %ke_next
ke_next:
  %r_eb = phi i64 [ %r_eb_t, %ke_s_tup ], [ %r_eb_s, %ke_s_eb ]
  %eacc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %eacc, i64 %r_eb, ptr @.g_t_i32)
  %nei = add i64 %ei, 1
  br label %ke_l
ke_done:
  ret i64 %eacc

k_flt:
  ; {j \in D : P(j)} -> bitmask over ref_slot
  %pfb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fbnd = load ptr, ptr %pfb, align 8
  %pfp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %fpred = load ptr, ptr %pfp, align 8
  %fb_nn = icmp ne ptr %fbnd, null
  %fp_nn = icmp ne ptr %fpred, null
  %f_ok = and i1 %fb_nn, %fp_nn
  br i1 %f_ok, label %kf_dom, label %fail
kf_dom:
  %p_fsym = getelementptr inbounds %AstNode, ptr %fbnd, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %p_fdom = getelementptr inbounds %AstNode, ptr %fbnd, i32 0, i32 5
  %fdom = load ptr, ptr %p_fdom, align 8
  %r_fdom_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fdom, i32 %use_next, i32 %ref_slot)
  %fdom_ok = icmp sge i64 %r_fdom_m, 0
  br i1 %fdom_ok, label %kf_chk_nl, label %fail
kf_chk_nl:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %nl_ok = icmp slt i32 %nl, 32
  br i1 %nl_ok, label %kf_init, label %fail
kf_init:
  %rs64 = sext i32 %ref_slot to i64
  %rcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %rs64
  %rcnt32 = load i32, ptr %rcp, align 4
  %rcnt = sext i32 %rcnt32 to i64
  %rbase = shl i64 %rs64, 4
  %kf_el_sav = alloca [16 x i64], align 8
  %kf_el_src = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %rbase
  call ptr @rt_memcpy(ptr %kf_el_sav, ptr %kf_el_src, i64 128)
  %nl64 = sext i32 %nl to i64
  %nl1 = add i32 %nl, 1
  %r_fz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %kf_loop
kf_loop:
  %fi = phi i64 [ 0, %kf_init ], [ %nfi, %kf_next ]
  %facc = phi i64 [ %r_fz, %kf_init ], [ %facc2, %kf_next ]
  %fd = icmp sge i64 %fi, %rcnt
  br i1 %fd, label %kf_done, label %kf_step
kf_step:
  %fep = getelementptr inbounds [16 x i64], ptr %kf_el_sav, i64 0, i64 %fi
  %fev = load i64, ptr %fep, align 8
  %r_fev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fev)
  %flsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %nl64
  store i32 %fsym, ptr %flsp, align 4
  %flrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %nl64
  store i64 %r_fev, ptr %flrp, align 8
  store i32 %nl1, ptr %p_nl, align 4
  %r_fp = call i64 @gm_emit_i1(ptr %ctx, ptr %fpred, i32 %use_next)
  store i32 %nl, ptr %p_nl, align 4
  %ok_fp = icmp sge i64 %r_fp, 0
  br i1 %ok_fp, label %kf_next, label %fail
kf_next:
  %fbit = shl i64 1, %fi
  %r_fbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fbit)
  %r_in_d = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fdom_m, i64 %r_fbv, ptr @.g_t_i32)
  %r_in_b = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_in_d, i64 %r_fz, ptr @.g_t_i32)
  %r_both = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_in_b, i64 %r_fp, ptr @.g_t_i1)
  %r_keep = call i64 @gm_emit_select(ptr %ctx, i64 %r_both, i64 %r_fbv, i64 %r_fz, ptr @.g_t_i32)
  %facc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %facc, i64 %r_keep, ptr @.g_t_i32)
  %nfi = add i64 %fi, 1
  br label %kf_loop
kf_done:
  %kf_is128 = icmp eq i32 %ref_slot, 128
  br i1 %kf_is128, label %kf_rest, label %kf_ret
kf_rest:
  store i32 %rcnt32, ptr %rcp, align 4
  call ptr @rt_memcpy(ptr %kf_el_src, ptr %kf_el_sav, i64 128)
  br label %kf_ret
kf_ret:
  ret i64 %facc

k_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %pbl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %pbl, align 8
  %pbr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %pbr, align 8
  %is_dd = icmp eq i32 %bo, 17
  br i1 %is_dd, label %k_dd, label %k_chk_cross
k_chk_cross:
  %is_cr_m = icmp eq i32 %bo, 24
  br i1 %is_cr_m, label %k_cr_mask, label %k_setop
k_cr_mask:
  ; A \X B -> full bitmask of all ref_slot tuples whose components lie in A and B
  %r_cl1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %cm_s64 = sext i32 %ref_slot to i64
  %cm_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %cm_s64
  %cm_cnt32 = load i32, ptr %cm_cp, align 4
  %cm_cnt = sext i32 %cm_cnt32 to i64
  %cm_all = shl i64 1, %cm_cnt
  %cm_allm1 = sub i64 %cm_all, 1
  %r_cmall = call i64 @gm_emit_const_i32(ptr %ctx, i64 %cm_allm1)
  ret i64 %r_cmall
k_dd:
  %r_dlo = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %ok_dl = icmp sge i64 %r_dlo, 0
  br i1 %ok_dl, label %k_dd2, label %fail
k_dd2:
  %r_dhi = call i64 @gm_emit_i32(ptr %ctx, ptr %brn, i32 %use_next)
  %ok_dh = icmp sge i64 %r_dhi, 0
  br i1 %ok_dh, label %rng_mask, label %fail
rng_mask:
  %r_rlo = phi i64 [ %r_cl, %k_cset_emit ], [ %r_dlo, %k_dd2 ], [ %r_ud_lo, %k_un_dom2 ]
  %r_rhi = phi i64 [ %r_ch, %k_cset_emit ], [ %r_dhi, %k_dd2 ], [ %r_ud_hi, %k_un_dom2 ]
  %rrs64 = sext i32 %ref_slot to i64
  %rrcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %rrs64
  %rrcnt32 = load i32, ptr %rrcp, align 4
  %rrcnt = sext i32 %rrcnt32 to i64
  %rrbase = shl i64 %rrs64, 4
  %r_rz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %rng_l
rng_l:
  %rgi = phi i64 [ 0, %rng_mask ], [ %nrgi, %rng_s ]
  %rgacc = phi i64 [ %r_rz, %rng_mask ], [ %rgacc2, %rng_s ]
  %rgd = icmp sge i64 %rgi, %rrcnt
  br i1 %rgd, label %rng_done, label %rng_s
rng_s:
  %rgidx = add i64 %rrbase, %rgi
  %rgep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %rgidx
  %rgev = load i64, ptr %rgep, align 8
  %r_rgev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rgev)
  %r_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_rgev, i64 %r_rlo, ptr @.g_t_i32)
  %r_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_rgev, i64 %r_rhi, ptr @.g_t_i32)
  %r_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ge, i64 %r_le, ptr @.g_t_i1)
  %rgbit = shl i64 1, %rgi
  %r_rgbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rgbit)
  %r_rgs = call i64 @gm_emit_select(ptr %ctx, i64 %r_in, i64 %r_rgbv, i64 %r_rz, ptr @.g_t_i32)
  %rgacc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %rgacc, i64 %r_rgs, ptr @.g_t_i32)
  %nrgi = add i64 %rgi, 1
  br label %rng_l
rng_done:
  ret i64 %rgacc

k_setop:
  %ml = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %ref_slot)
  %ok_ml = icmp sge i64 %ml, 0
  br i1 %ok_ml, label %k_setop2, label %fail
k_setop2:
  %mr = call i64 @gm_emit_set_mask(ptr %ctx, ptr %brn, i32 %use_next, i32 %ref_slot)
  %ok_mr = icmp sge i64 %mr, 0
  br i1 %ok_mr, label %k_setop_sw, label %fail
k_setop_sw:
  switch i32 %bo, label %fail [
    i32 21, label %so_cup
    i32 22, label %so_cap
    i32 23, label %so_diff
  ]
so_cup:
  %rcup = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %ml, i64 %mr, ptr @.g_t_i32)
  ret i64 %rcup
so_cap:
  %rcap = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %ml, i64 %mr, ptr @.g_t_i32)
  ret i64 %rcap
so_diff:
  %r_m1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 -1)
  %r_nmr = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %mr, i64 %r_m1, ptr @.g_t_i32)
  %rdiff = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %ml, i64 %r_nmr, ptr @.g_t_i32)
  ret i64 %rdiff

k_if:
  %pic = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ic = load ptr, ptr %pic, align 8
  %pit3 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it3 = load ptr, ptr %pit3, align 8
  %pie3 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie3 = load ptr, ptr %pie3, align 8
  %st_m = call i32 @gm_fold_cond_static(ptr %ctx, ptr %ic)
  %st_mt = icmp eq i32 %st_m, 1
  br i1 %st_mt, label %k_if_st_t, label %k_if_st_cf
k_if_st_t:
  %rt3_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %it3, i32 %use_next, i32 %ref_slot)
  ret i64 %rt3_s
k_if_st_cf:
  %st_mf = icmp eq i32 %st_m, 0
  br i1 %st_mf, label %k_if_st_e, label %k_if_dyn
k_if_st_e:
  %re3_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %ie3, i32 %use_next, i32 %ref_slot)
  ret i64 %re3_s
k_if_dyn:
  %rcnd = call i64 @gm_emit_i1(ptr %ctx, ptr %ic, i32 %use_next)
  %okc = icmp sge i64 %rcnd, 0
  br i1 %okc, label %k_if_t, label %fail
k_if_t:
  %rt3 = call i64 @gm_emit_set_mask(ptr %ctx, ptr %it3, i32 %use_next, i32 %ref_slot)
  %okt3 = icmp sge i64 %rt3, 0
  br i1 %okt3, label %k_if_e, label %fail
k_if_e:
  %re3 = call i64 @gm_emit_set_mask(ptr %ctx, ptr %ie3, i32 %use_next, i32 %ref_slot)
  %oke3 = icmp sge i64 %re3, 0
  br i1 %oke3, label %k_if_s, label %fail
k_if_s:
  %rsel3 = call i64 @gm_emit_select(ptr %ctx, i64 %rcnd, i64 %rt3, i64 %re3, ptr @.g_t_i32)
  ret i64 %rsel3

k_case:
  %p_oth = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %oth = load ptr, ptr %p_oth, align 8
  %has_oth = icmp ne ptr %oth, null
  br i1 %has_oth, label %kc_oth_e, label %kc_oth_z
kc_oth_e:
  %r_oe = call i64 @gm_emit_set_mask(ptr %ctx, ptr %oth, i32 %use_next, i32 %ref_slot)
  %ok_oe = icmp sge i64 %r_oe, 0
  br i1 %ok_oe, label %kc_init, label %fail
kc_oth_z:
  %r_oz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %kc_init
kc_init:
  %r_acc0 = phi i64 [ %r_oe, %kc_oth_e ], [ %r_oz, %kc_oth_z ]
  %p_cit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cit = load ptr, ptr %p_cit, align 8
  %p_ccn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ccn = load i64, ptr %p_ccn, align 8
  %ccn_m1 = sub i64 %ccn, 1
  br label %kc_loop
kc_loop:
  %ci = phi i64 [ %ccn_m1, %kc_init ], [ %nci, %kc_next ]
  %cacc = phi i64 [ %r_acc0, %kc_init ], [ %cacc2, %kc_next ]
  %cd = icmp slt i64 %ci, 0
  br i1 %cd, label %kc_done, label %kc_step
kc_step:
  %cap = getelementptr inbounds ptr, ptr %cit, i64 %ci
  %arm = load ptr, ptr %cap, align 8
  %pa0 = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 5
  %ag = load ptr, ptr %pa0, align 8
  %pa1 = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ae = load ptr, ptr %pa1, align 8
  %r_ag = call i64 @gm_emit_i1(ptr %ctx, ptr %ag, i32 %use_next)
  %ok_ag = icmp sge i64 %r_ag, 0
  br i1 %ok_ag, label %kc_step2, label %fail
kc_step2:
  %r_ae = call i64 @gm_emit_set_mask(ptr %ctx, ptr %ae, i32 %use_next, i32 %ref_slot)
  %ok_ae = icmp sge i64 %r_ae, 0
  br i1 %ok_ae, label %kc_next, label %fail
kc_next:
  %cacc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_ag, i64 %r_ae, i64 %cacc, ptr @.g_t_i32)
  %nci = sub i64 %ci, 1
  br label %kc_loop
kc_done:
  ret i64 %cacc

fail:
  call void @gm_record_fail(ptr %node)
  ret i64 -1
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
    i32 12, label %k_as_bool
    i32 13, label %k_as_bool
    i32 14, label %k_if
    i32 15, label %k_case
    i32 17, label %k_let_i32
    i32 20, label %k_as_bool
    i32 21, label %k_choose
    i32 23, label %k_fold_key
    i32 26, label %k_pack_tup2
    i32 30, label %k_rec_hash
    i32 33, label %k_field
    i32 36, label %k_fapp
    i32 40, label %k_call
    i32 41, label %k_modref_i32
  ]
k_pack_tup2:
  ; Pack 2-tuple <<e1, e2>> into a single i32: 0x40000000 | (e1_en<<29) | (e2_en<<28) | ((e1&0x3FFF)<<14) | (e2&0x3FFF)
  %pt2_pc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %pt2_c = load i64, ptr %pt2_pc, align 8
  %pt2_is2 = icmp eq i64 %pt2_c, 2
  br i1 %pt2_is2, label %k_pack_tup2_go, label %fail
k_pack_tup2_go:
  store i32 1, ptr @g_gpu_has_packed_tup, align 4
  %pt2_pi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %pt2_it = load ptr, ptr %pt2_pi, align 8
  %pt2_n0 = load ptr, ptr %pt2_it, align 8
  %pt2_p1 = getelementptr inbounds ptr, ptr %pt2_it, i64 1
  %pt2_n1 = load ptr, ptr %pt2_p1, align 8
  %r_pt0_a = call i64 @gm_emit_i32(ptr %ctx, ptr %pt2_n0, i32 %use_next)
  %pt_ok0_a = icmp sge i64 %r_pt0_a, 0
  br i1 %pt_ok0_a, label %k_pt2_e1, label %k_pt2_s0
k_pt2_s0:
  %pt0_rsl0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %pt2_n0, i32 0)
  %pt0_hr0 = icmp sge i32 %pt0_rsl0, 0
  br i1 %pt0_hr0, label %k_pt2_s0_go, label %k_pt2_s0_scan
k_pt2_s0_scan:
  %p_pt0nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %pt0nv = load i32, ptr %p_pt0nv, align 4
  %pt0nv64 = sext i32 %pt0nv to i64
  br label %k_pt2_s0_l
k_pt2_s0_l:
  %pt0i = phi i64 [ 0, %k_pt2_s0_scan ], [ %npt0i, %k_pt2_s0_n ]
  %pt0d = icmp sge i64 %pt0i, %pt0nv64
  br i1 %pt0d, label %fail, label %k_pt2_s0_s
k_pt2_s0_s:
  %pt0_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %pt0i
  %pt0_isv = load i32, ptr %pt0_isp, align 4
  %pt0_is = icmp ne i32 %pt0_isv, 0
  br i1 %pt0_is, label %k_pt2_s0_hit, label %k_pt2_s0_n
k_pt2_s0_hit:
  %pt0_rsl1 = trunc i64 %pt0i to i32
  br label %k_pt2_s0_go
k_pt2_s0_n:
  %npt0i = add i64 %pt0i, 1
  br label %k_pt2_s0_l
k_pt2_s0_go:
  %pt0_rsl = phi i32 [ %pt0_rsl0, %k_pt2_s0 ], [ %pt0_rsl1, %k_pt2_s0_hit ]
  store i32 %pt0_rsl, ptr @g_gpu_pk_tup_set_slot, align 4
  %r_pt0_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %pt2_n0, i32 %use_next, i32 %pt0_rsl)
  %pt_ok0_s = icmp sge i64 %r_pt0_sm, 0
  br i1 %pt_ok0_s, label %k_pt2_e1, label %fail
k_pt2_e1:
  %r_pt0 = phi i64 [ %r_pt0_a, %k_pack_tup2_go ], [ %r_pt0_sm, %k_pt2_s0_go ]
  %pt0_rsl_sv = phi i32 [ -1, %k_pack_tup2_go ], [ %pt0_rsl, %k_pt2_s0_go ]
  %r_pt1_a = call i64 @gm_emit_i32(ptr %ctx, ptr %pt2_n1, i32 %use_next)
  %pt_ok1_a = icmp sge i64 %r_pt1_a, 0
  br i1 %pt_ok1_a, label %k_pack_tup2_emit, label %k_pt2_s1
k_pt2_s1:
  %pt1_rsl0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %pt2_n1, i32 0)
  %pt1_hr0 = icmp sge i32 %pt1_rsl0, 0
  %pt1_rsl_a = select i1 %pt1_hr0, i32 %pt1_rsl0, i32 %pt0_rsl_sv
  %pt1_hok = icmp sge i32 %pt1_rsl_a, 0
  br i1 %pt1_hok, label %k_pt2_s1_go, label %k_pt2_s1_scan
k_pt2_s1_scan:
  %p_pt1nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %pt1nv = load i32, ptr %p_pt1nv, align 4
  %pt1nv64 = sext i32 %pt1nv to i64
  br label %k_pt2_s1_l
k_pt2_s1_l:
  %pt1i = phi i64 [ 0, %k_pt2_s1_scan ], [ %npt1i, %k_pt2_s1_n ]
  %pt1d = icmp sge i64 %pt1i, %pt1nv64
  br i1 %pt1d, label %fail, label %k_pt2_s1_s
k_pt2_s1_s:
  %pt1_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %pt1i
  %pt1_isv = load i32, ptr %pt1_isp, align 4
  %pt1_is = icmp ne i32 %pt1_isv, 0
  br i1 %pt1_is, label %k_pt2_s1_hit, label %k_pt2_s1_n
k_pt2_s1_hit:
  %pt1_rsl_b = trunc i64 %pt1i to i32
  br label %k_pt2_s1_go
k_pt2_s1_n:
  %npt1i = add i64 %pt1i, 1
  br label %k_pt2_s1_l
k_pt2_s1_go:
  %pt1_rsl = phi i32 [ %pt1_rsl_a, %k_pt2_s1 ], [ %pt1_rsl_b, %k_pt2_s1_hit ]
  store i32 %pt1_rsl, ptr @g_gpu_pk_tup_set_slot, align 4
  %r_pt1_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %pt2_n1, i32 %use_next, i32 %pt1_rsl)
  %pt_ok1_s = icmp sge i64 %r_pt1_s, 0
  br i1 %pt_ok1_s, label %k_pack_tup2_emit, label %fail
k_pack_tup2_emit:
  %r_pt1 = phi i64 [ %r_pt1_a, %k_pt2_e1 ], [ %r_pt1_s, %k_pt2_s1_go ]
  %pt0_k = load i32, ptr %pt2_n0, align 4
  %pt1_k = load i32, ptr %pt2_n1, align 4
  %pt0_e = icmp eq i32 %pt0_k, 3
  %pt1_e = icmp eq i32 %pt1_k, 3
  %pt_tag0 = select i1 %pt0_e, i64 1610612736, i64 1073741824
  %pt_tag1 = select i1 %pt1_e, i64 268435456, i64 0
  %pt_tag = or i64 %pt_tag0, %pt_tag1
  %r_pt_tag = call i64 @gm_emit_const_i32(ptr %ctx, i64 %pt_tag)
  %r_pt_msk = call i64 @gm_emit_const_i32(ptr %ctx, i64 16383)
  %r_pt_14 = call i64 @gm_emit_const_i32(ptr %ctx, i64 14)
  %r_pt0_m = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_pt0, i64 %r_pt_msk, ptr @.g_t_i32)
  %r_pt0_s = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shl, i64 %r_pt0_m, i64 %r_pt_14, ptr @.g_t_i32)
  %r_pt1_m = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_pt1, i64 %r_pt_msk, ptr @.g_t_i32)
  %r_pt_01 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_pt0_s, i64 %r_pt1_m, ptr @.g_t_i32)
  %r_pt_res = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_pt_tag, i64 %r_pt_01, ptr @.g_t_i32)
  ret i64 %r_pt_res
k_modref_i32:
  %mr32_bp = alloca ptr, align 8
  %mr32_om = alloca ptr, align 8
  %mr32_onl = alloca i32, align 4
  %mr32_rc = call i32 @gm_bind_mod_ref(ptr %ctx, ptr %node, i32 %use_next, ptr %mr32_bp, ptr %mr32_om, ptr %mr32_onl)
  %mr32_ok = icmp eq i32 %mr32_rc, 0
  br i1 %mr32_ok, label %k_modref_i32_2, label %fail
k_modref_i32_2:
  %mr32_b = load ptr, ptr %mr32_bp, align 8
  %r_mr32 = call i64 @gm_emit_i32(ptr %ctx, ptr %mr32_b, i32 %use_next)
  %mr32_omv = load ptr, ptr %mr32_om, align 8
  %p_mr32_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  store ptr %mr32_omv, ptr %p_mr32_m, align 8
  %mr32_old = load i32, ptr %mr32_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %mr32_old)
  ret i64 %r_mr32
k_rec_hash:
  ; Runtime canonical record key: ((sum_i ((fs_i * 2654435761) ^ (v_i * 40503))) & 536870911) | 536870912
  %p_rhi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %rhi = load ptr, ptr %p_rhi, align 8
  %p_rhc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rhc = load i64, ptr %p_rhc, align 8
  %r_rh_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_rh_mul = call i64 @gm_emit_const_i32(ptr %ctx, i64 40503)
  br label %krh_l
krh_l:
  %krhi = phi i64 [ 0, %k_rec_hash ], [ %nkrhi, %krh_n ]
  %r_rh_acc = phi i64 [ %r_rh_acc0, %k_rec_hash ], [ %r_rh_acc2, %krh_n ]
  %krhd = icmp sge i64 %krhi, %rhc
  br i1 %krhd, label %krh_done, label %krh_s
krh_s:
  %krh_ep = getelementptr inbounds ptr, ptr %rhi, i64 %krhi
  %krh_en = load ptr, ptr %krh_ep, align 8
  %krh_fsp = getelementptr inbounds %AstNode, ptr %krh_en, i32 0, i32 1
  %krh_fs32 = load i32, ptr %krh_fsp, align 4
  %krh_fs = zext i32 %krh_fs32 to i64
  %krh_vp = getelementptr inbounds %AstNode, ptr %krh_en, i32 0, i32 5
  %krh_vn = load ptr, ptr %krh_vp, align 8
  %r_krh_v = call i64 @gm_emit_i32(ptr %ctx, ptr %krh_vn, i32 %use_next)
  %ok_krhv = icmp sge i64 %r_krh_v, 0
  br i1 %ok_krhv, label %krh_n, label %fail
krh_n:
  %krh_h1_64 = mul i64 %krh_fs, 2654435761
  %krh_h1_32 = trunc i64 %krh_h1_64 to i32
  %krh_h1 = sext i32 %krh_h1_32 to i64
  %r_krh_h1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %krh_h1)
  %r_krh_h2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %r_krh_v, i64 %r_rh_mul, ptr @.g_t_i32)
  %r_krh_h3 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_krh_h1, i64 %r_krh_h2, ptr @.g_t_i32)
  %r_rh_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_rh_acc, i64 %r_krh_h3, ptr @.g_t_i32)
  %nkrhi = add i64 %krhi, 1
  br label %krh_l
krh_done:
  %r_rh_msk = call i64 @gm_emit_const_i32(ptr %ctx, i64 536870911)
  %r_rh_tag = call i64 @gm_emit_const_i32(ptr %ctx, i64 536870912)
  %r_rh_a = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_rh_acc, i64 %r_rh_msk, ptr @.g_t_i32)
  %r_rh_k = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_rh_a, i64 %r_rh_tag, ptr @.g_t_i32)
  ret i64 %r_rh_k
k_fold_key:
  %fk_p = alloca i64, align 8
  %fk_ok = call i32 @gm_fold_elem(ptr %ctx, ptr %node, ptr %fk_p)
  %fk_b = icmp ne i32 %fk_ok, 0
  br i1 %fk_b, label %k_fold_key_ok, label %fail
k_fold_key_ok:
  %fk_v = load i64, ptr %fk_p, align 8
  %r_fkv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fk_v)
  ret i64 %r_fkv

k_as_bool:
  %r_ab1 = call i64 @gm_emit_i1(ptr %ctx, ptr %node, i32 %use_next)
  %ok_ab1 = icmp sge i64 %r_ab1, 0
  br i1 %ok_ab1, label %k_as_bool2, label %fail
k_as_bool2:
  %r_ab_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_ab_c0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_ab32 = call i64 @gm_emit_select(ptr %ctx, i64 %r_ab1, i64 %r_ab_c1, i64 %r_ab_c0, ptr @.g_t_i32)
  ret i64 %r_ab32

k_let_i32:
  %li32_onl = alloca i32, align 4
  %li32_br = call i32 @gm_bind_let_defs(ptr %ctx, ptr %node, i32 %use_next, ptr %li32_onl)
  %li32_ok = icmp eq i32 %li32_br, 0
  br i1 %li32_ok, label %k_let_i32_2, label %fail
k_let_i32_2:
  %p_li32b = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %li32b = load ptr, ptr %p_li32b, align 8
  %r_li32 = call i64 @gm_emit_i32(ptr %ctx, ptr %li32b, i32 %use_next)
  %li32_old = load i32, ptr %li32_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %li32_old)
  ret i64 %r_li32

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
  br i1 %fab_id, label %kfa_arg, label %kfa_chk_2d
kfa_chk_2d:
  ; Support @[j] inside EXCEPT ![i] = <<..., @[j], ...>> on 2D function-of-tuples
  %fab_at = icmp eq i32 %fabk, 6
  br i1 %fab_at, label %kfa_at_row, label %kfa_chk_2d_fa
kfa_at_row:
  %at_rb = load i32, ptr @g_gpu_at_row_base, align 4
  %at_hrb = icmp sge i32 %at_rb, 0
  br i1 %at_hrb, label %kfa_at_row2, label %fail
kfa_at_row2:
  %at_idxn = load ptr, ptr %fai, align 8
  %at_ivp = alloca i64, align 8
  %at_iok = call i32 @gm_fold_int(ptr %ctx, ptr %at_idxn, ptr %at_ivp)
  %at_ib = icmp ne i32 %at_iok, 0
  br i1 %at_ib, label %kfa_at_row3, label %fail
kfa_at_row3:
  %at_iv = load i64, ptr %at_ivp, align 8
  %at_rb64 = sext i32 %at_rb to i64
  %at_off = sub i64 %at_iv, 1
  %at_sl = add i64 %at_rb64, %at_off
  %at_ok1 = icmp sge i64 %at_sl, 0
  %at_ok2 = icmp slt i64 %at_sl, 128
  %at_ok = and i1 %at_ok1, %at_ok2
  br i1 %at_ok, label %kfa_at_row4, label %fail
kfa_at_row4:
  %at_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %at_sl
  %at_cr = load i64, ptr %at_crp, align 8
  ret i64 %at_cr
kfa_chk_2d_fa:
  ; Support 2D indexing f[i][j] on 2D flattened functions / tuples-of-tuples
  %fab_fa = icmp eq i32 %fabk, 36
  br i1 %fab_fa, label %kfa_2d, label %kfa_chk_recfn
kfa_chk_recfn:
  ; Support record-of-functions indexing: r.fld[i] (g_gpu_slot_rfld < 0)
  %fab_fld = icmp eq i32 %fabk, 33
  br i1 %fab_fld, label %kfa_recfn, label %kfa_packed_tup2
kfa_recfn:
  %p_rf_c0 = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 5
  %rf_c0 = load ptr, ptr %p_rf_c0, align 8
  %rf_c0nn = icmp ne ptr %rf_c0, null
  br i1 %rf_c0nn, label %kfa_recfn2, label %kfa_packed_tup2
kfa_recfn2:
  %rf_c0k = load i32, ptr %rf_c0, align 4
  %rf_c0id = icmp eq i32 %rf_c0k, 4
  br i1 %rf_c0id, label %kfa_recfn3, label %kfa_packed_tup2
kfa_recfn3:
  %p_rf_vs = getelementptr inbounds %AstNode, ptr %rf_c0, i32 0, i32 1
  %rf_vs = load i32, ptr %p_rf_vs, align 4
  %p_rf_fs = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 1
  %rf_fs = load i32, ptr %p_rf_fs, align 4
  %rf_argn = load ptr, ptr %fai, align 8
  %r_rf_arg = call i64 @gm_emit_i32(ptr %ctx, ptr %rf_argn, i32 %use_next)
  %rf_aok = icmp sge i64 %r_rf_arg, 0
  br i1 %rf_aok, label %kfa_recfn4, label %fail
kfa_recfn4:
  %p_rfnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %rfnv = load i32, ptr %p_rfnv, align 4
  %rfnv64 = sext i32 %rfnv to i64
  %rf_unb = icmp ne i32 %fa_un, 0
  br label %kfa_rf_l
kfa_rf_l:
  %rfi = phi i64 [ 0, %kfa_recfn4 ], [ %nrfi, %kfa_rf_n ]
  %rf_acc = phi i64 [ -1, %kfa_recfn4 ], [ %rf_nacc, %kfa_rf_n ]
  %rfd = icmp sge i64 %rfi, %rfnv64
  br i1 %rfd, label %kfa_rf_done, label %kfa_rf_s
kfa_rf_s:
  %rf_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %rfi
  %rf_v = load i32, ptr %rf_vp, align 4
  %rf_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %rfi
  %rf_f = load i32, ptr %rf_fp, align 4
  %rf_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %rfi
  %rf_r = load i32, ptr %rf_rp, align 4
  %rf_m1 = icmp eq i32 %rf_v, %rf_vs
  %rf_m2 = icmp eq i32 %rf_f, %rf_fs
  %rf_m3 = icmp slt i32 %rf_r, 0
  %rf_m12 = and i1 %rf_m1, %rf_m2
  %rf_m = and i1 %rf_m12, %rf_m3
  br i1 %rf_m, label %kfa_rf_hit, label %kfa_rf_n
kfa_rf_hit:
  %rf_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rfi
  %rf_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %rfi
  %rf_nr = load i64, ptr %rf_np, align 8
  %rf_cr = load i64, ptr %rf_cp, align 8
  %rf_val = select i1 %rf_unb, i64 %rf_nr, i64 %rf_cr
  %rf_vok = icmp sge i64 %rf_val, 0
  br i1 %rf_vok, label %kfa_rf_sel, label %fail
kfa_rf_sel:
  %rf_first = icmp slt i64 %rf_acc, 0
  br i1 %rf_first, label %kfa_rf_n, label %kfa_rf_mux
kfa_rf_mux:
  %rf_neg = sub i32 0, %rf_r
  %rf_k32 = sub i32 %rf_neg, 1
  %rf_k64 = sext i32 %rf_k32 to i64
  %rf_dlp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %rfi
  %rf_dlo = load i64, ptr %rf_dlp, align 8
  %rf_dv = add i64 %rf_dlo, %rf_k64
  %r_rf_dv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rf_dv)
  %r_rf_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_rf_arg, i64 %r_rf_dv, ptr @.g_t_i32)
  %r_rf_mx = call i64 @gm_emit_select(ptr %ctx, i64 %r_rf_eq, i64 %rf_val, i64 %rf_acc, ptr @.g_t_i32)
  br label %kfa_rf_n
kfa_rf_n:
  %rf_nacc = phi i64 [ %rf_acc, %kfa_rf_s ], [ %rf_val, %kfa_rf_sel ], [ %r_rf_mx, %kfa_rf_mux ]
  %nrfi = add i64 %rfi, 1
  br label %kfa_rf_l
kfa_rf_done:
  %rf_ok = icmp sge i64 %rf_acc, 0
  br i1 %rf_ok, label %kfa_rf_ret, label %fail
kfa_rf_ret:
  ret i64 %rf_acc
kfa_packed_tup2:
  ; Unpack 2-tuple <<e1, e2>> from scalar i32 expression (e.g. Head(msgQ)[1], pair[2])
  %pk_idxn = load ptr, ptr %fai, align 8
  %pk_ivp = alloca i64, align 8
  %pk_iok = call i32 @gm_fold_int(ptr %ctx, ptr %pk_idxn, ptr %pk_ivp)
  %pk_ib = icmp ne i32 %pk_iok, 0
  br i1 %pk_ib, label %kfa_pk2, label %fail
kfa_pk2:
  %pk_iv = load i64, ptr %pk_ivp, align 8
  %pk_is1 = icmp eq i64 %pk_iv, 1
  %pk_is2 = icmp eq i64 %pk_iv, 2
  %pk_is12 = or i1 %pk_is1, %pk_is2
  br i1 %pk_is12, label %kfa_pk3, label %fail
kfa_pk3:
  %r_pk_v = call i64 @gm_emit_i32(ptr %ctx, ptr %fa0, i32 %use_next)
  %pk_vok = icmp sge i64 %r_pk_v, 0
  br i1 %pk_vok, label %kfa_pk4, label %fail
kfa_pk4:
  %r_pk_msk = call i64 @gm_emit_const_i32(ptr %ctx, i64 16383)
  br i1 %pk_is1, label %kfa_pk_e1, label %kfa_pk_e2
kfa_pk_e1:
  %r_pk_14 = call i64 @gm_emit_const_i32(ptr %ctx, i64 14)
  %r_pk_sh = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %r_pk_v, i64 %r_pk_14, ptr @.g_t_i32)
  %r_pk_1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_pk_sh, i64 %r_pk_msk, ptr @.g_t_i32)
  ret i64 %r_pk_1
kfa_pk_e2:
  %r_pk_2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_pk_v, i64 %r_pk_msk, ptr @.g_t_i32)
  ret i64 %r_pk_2
kfa_2d:
  %p_i0 = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 5
  %i0 = load ptr, ptr %p_i0, align 8
  %p_i0c = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 9
  %i0c = load i64, ptr %p_i0c, align 8
  %i0_ok1 = icmp ne ptr %i0, null
  %i0_ok2 = icmp eq i64 %i0c, 1
  %i0_ok = and i1 %i0_ok1, %i0_ok2
  br i1 %i0_ok, label %kfa_2d2, label %fail
kfa_2d2:
  %i0k = load i32, ptr %i0, align 4
  %i0_pr = icmp eq i32 %i0k, 5
  br i1 %i0_pr, label %kfa_2du, label %kfa_2di
kfa_2du:
  %p_i0pc = getelementptr inbounds %AstNode, ptr %i0, i32 0, i32 5
  %i0pc = load ptr, ptr %p_i0pc, align 8
  br label %kfa_2di
kfa_2di:
  %i0b = phi ptr [ %i0, %kfa_2d2 ], [ %i0pc, %kfa_2du ]
  %i0_un = phi i32 [ %fa_un, %kfa_2d2 ], [ 1, %kfa_2du ]
  %i0bk = load i32, ptr %i0b, align 4
  %i0_isid = icmp eq i32 %i0bk, 4
  br i1 %i0_isid, label %kfa_2d3, label %fail
kfa_2d3:
  %p_i0s = getelementptr inbounds %AstNode, ptr %i0b, i32 0, i32 1
  %i0s0 = load i32, ptr %p_i0s, align 4
  %i0_unp = alloca i32, align 4
  store i32 %i0_un, ptr %i0_unp, align 4
  %i0s = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %i0s0, ptr %i0_unp)
  %i0_une = load i32, ptr %i0_unp, align 4
  %i0_sl = call i32 @gm_find_slot(ptr %ctx, i32 %i0s, i32 -1)
  %i0_slok = icmp sge i32 %i0_sl, 0
  br i1 %i0_slok, label %kfa_2d4, label %fail
kfa_2d4:
  %i0_s64 = sext i32 %i0_sl to i64
  %p_2dlen = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %i0_s64
  %v_2dlen = load i64, ptr %p_2dlen, align 8
  %is_2d = icmp sgt i64 %v_2dlen, 0
  br i1 %is_2d, label %kfa_2d5, label %fail
kfa_2d5:
  %p_2d1lo = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %i0_s64
  %v_2d1lo = load i64, ptr %p_2d1lo, align 8
  %p_2d2lo = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %i0_s64
  %v_2d2lo = load i64, ptr %p_2d2lo, align 8
  %p_i0it = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 8
  %i0it = load ptr, ptr %p_i0it, align 8
  %arg_i = load ptr, ptr %i0it, align 8
  %arg_j = load ptr, ptr %fai, align 8
  %r_ai = call i64 @gm_emit_i32(ptr %ctx, ptr %arg_i, i32 %use_next)
  %r_aj = call i64 @gm_emit_i32(ptr %ctx, ptr %arg_j, i32 %use_next)
  %ok_ai = icmp sge i64 %r_ai, 0
  %ok_aj = icmp sge i64 %r_aj, 0
  %ok_aij = and i1 %ok_ai, %ok_aj
  br i1 %ok_aij, label %kfa_2d6, label %fail
kfa_2d6:
  %r_d1lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %v_2d1lo)
  %r_d2lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %v_2d2lo)
  %r_d2ln = call i64 @gm_emit_const_i32(ptr %ctx, i64 %v_2dlen)
  %r_ioff = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %r_ai, i64 %r_d1lo, ptr @.g_t_i32)
  %r_joff = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %r_aj, i64 %r_d2lo, ptr @.g_t_i32)
  %r_row = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %r_ioff, i64 %r_d2ln, ptr @.g_t_i32)
  %r_flat = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_row, i64 %r_joff, ptr @.g_t_i32)
  br label %kfa_mux_init
kfa_arg:
  %p_fas = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 1
  %fas0 = load i32, ptr %p_fas, align 4
  %fa_argn = load ptr, ptr %fai, align 8
  ; Check for LET-bound (possibly recursive) function: LET f[x \in D] == body IN f[arg]
  %fa_lfd_i = call i32 @gm_find_local_idx(ptr %ctx, i32 %fas0)
  %fa_lfd_h = icmp sge i32 %fa_lfd_i, 0
  br i1 %fa_lfd_h, label %kfa_chk_lfd, label %kfa_arg_ev
kfa_chk_lfd:
  %fa_lfd64 = sext i32 %fa_lfd_i to i64
  %fa_lfd_p = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %fa_lfd64
  %fa_lfd_n = load ptr, ptr %fa_lfd_p, align 8
  %fa_lfd_nn = icmp ne ptr %fa_lfd_n, null
  br i1 %fa_lfd_nn, label %kfa_chk_lfd2, label %kfa_arg_ev
kfa_chk_lfd2:
  %fa_lfd_k = load i32, ptr %fa_lfd_n, align 4
  %fa_lfd_34 = icmp eq i32 %fa_lfd_k, 34
  br i1 %fa_lfd_34, label %kfa_let_fdef, label %kfa_arg_ev
kfa_let_fdef:
  %lfd_dep = load i32, ptr @g_gpu_call_depth, align 4
  %lfd_dok = icmp slt i32 %lfd_dep, 16
  br i1 %lfd_dok, label %kfa_lfd2, label %fail
kfa_lfd2:
  %p_lfdbc = getelementptr inbounds %AstNode, ptr %fa_lfd_n, i32 0, i32 9
  %lfdbc = load i64, ptr %p_lfdbc, align 8
  %lfd_bc1 = icmp eq i64 %lfdbc, 1
  br i1 %lfd_bc1, label %kfa_lfd3, label %fail
kfa_lfd3:
  %p_lfdbi = getelementptr inbounds %AstNode, ptr %fa_lfd_n, i32 0, i32 8
  %lfdbi = load ptr, ptr %p_lfdbi, align 8
  %lfdb0 = load ptr, ptr %lfdbi, align 8
  %p_lfdps = getelementptr inbounds %AstNode, ptr %lfdb0, i32 0, i32 1
  %lfdps = load i32, ptr %p_lfdps, align 4
  %p_lfdbody = getelementptr inbounds %AstNode, ptr %fa_lfd_n, i32 0, i32 5
  %lfdbody = load ptr, ptr %p_lfdbody, align 8
  %p_lfdnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %lfd_onl = load i32, ptr %p_lfdnl, align 4
  %lfd_fit = icmp slt i32 %lfd_onl, 32
  br i1 %lfd_fit, label %kfa_lfd_bind, label %fail
kfa_lfd_bind:
  %lfd_is_se = call i1 @gm_is_set_expr(ptr %ctx, ptr %fa_argn, i32 0)
  br i1 %lfd_is_se, label %kfa_lfd_set, label %kfa_lfd_i32
kfa_lfd_set:
  %lfd_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %fa_argn, i32 0)
  %lfd_reft = icmp slt i32 %lfd_ref0, 0
  br i1 %lfd_reft, label %kfa_lfd_spop, label %kfa_lfd_sm
kfa_lfd_spop:
  %lfd_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %lfd_tcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fa_argn, i32 128, i32 0)
  br label %kfa_lfd_sm
kfa_lfd_sm:
  %lfd_ref = phi i32 [ %lfd_ref0, %kfa_lfd_set ], [ 128, %kfa_lfd_spop ]
  %lfd_reg_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fa_argn, i32 %use_next, i32 %lfd_ref)
  %lfd_sok = icmp sge i64 %lfd_reg_s, 0
  br i1 %lfd_sok, label %kfa_lfd_srem, label %fail
kfa_lfd_srem:
  %lfd_r64 = sext i32 %lfd_ref to i64
  %lfd_rcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %lfd_r64
  %lfd_rdef = load i32, ptr %lfd_rcp, align 4
  %lfd_ak = load i32, ptr %fa_argn, align 4
  %lfd_abin = icmp eq i32 %lfd_ak, 11
  br i1 %lfd_abin, label %kfa_lfd_srb, label %kfa_lfd_go
kfa_lfd_srb:
  %lfd_pbo = getelementptr inbounds %AstNode, ptr %fa_argn, i32 0, i32 1
  %lfd_bo = load i32, ptr %lfd_pbo, align 4
  %lfd_sm = icmp eq i32 %lfd_bo, 23
  br i1 %lfd_sm, label %kfa_lfd_srl, label %kfa_lfd_go
kfa_lfd_srl:
  %lfd_pl = getelementptr inbounds %AstNode, ptr %fa_argn, i32 0, i32 5
  %lfd_l = load ptr, ptr %lfd_pl, align 8
  %lfd_lnn = icmp ne ptr %lfd_l, null
  br i1 %lfd_lnn, label %kfa_lfd_srl2, label %kfa_lfd_go
kfa_lfd_srl2:
  %lfd_lk = load i32, ptr %lfd_l, align 4
  %lfd_lid = icmp eq i32 %lfd_lk, 4
  br i1 %lfd_lid, label %kfa_lfd_srl3, label %kfa_lfd_go
kfa_lfd_srl3:
  %lfd_pls = getelementptr inbounds %AstNode, ptr %lfd_l, i32 0, i32 1
  %lfd_ls = load i32, ptr %lfd_pls, align 4
  %lfd_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %lfd_ls)
  %lfd_hli = icmp sge i32 %lfd_li, 0
  br i1 %lfd_hli, label %kfa_lfd_srl4, label %kfa_lfd_go
kfa_lfd_srl4:
  %lfd_li64 = sext i32 %lfd_li to i64
  %lfd_rp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_rem, i64 0, i64 %lfd_li64
  %lfd_prev = load i32, ptr %lfd_rp, align 4
  %lfd_pos = icmp sgt i32 %lfd_prev, 0
  %lfd_dec = sub i32 %lfd_prev, 1
  %lfd_fin = select i1 %lfd_pos, i32 %lfd_dec, i32 0
  %lfd_val = icmp sge i32 %lfd_prev, 0
  %lfd_ruse = select i1 %lfd_val, i32 %lfd_fin, i32 %lfd_rdef
  br label %kfa_lfd_go
kfa_lfd_i32:
  %lfd_reg_i = call i64 @gm_emit_i32(ptr %ctx, ptr %fa_argn, i32 %use_next)
  %lfd_iok = icmp sge i64 %lfd_reg_i, 0
  br i1 %lfd_iok, label %kfa_lfd_go, label %fail
kfa_lfd_go:
  %lfd_reg = phi i64 [ %lfd_reg_s, %kfa_lfd_srem ], [ %lfd_reg_s, %kfa_lfd_srb ], [ %lfd_reg_s, %kfa_lfd_srl ], [ %lfd_reg_s, %kfa_lfd_srl2 ], [ %lfd_reg_s, %kfa_lfd_srl3 ], [ %lfd_reg_s, %kfa_lfd_srl4 ], [ %lfd_reg_i, %kfa_lfd_i32 ]
  %lfd_ssl = phi i32 [ %lfd_ref, %kfa_lfd_srem ], [ %lfd_ref, %kfa_lfd_srb ], [ %lfd_ref, %kfa_lfd_srl ], [ %lfd_ref, %kfa_lfd_srl2 ], [ %lfd_ref, %kfa_lfd_srl3 ], [ %lfd_ref, %kfa_lfd_srl4 ], [ -1, %kfa_lfd_i32 ]
  %lfd_rem = phi i32 [ %lfd_rdef, %kfa_lfd_srem ], [ %lfd_rdef, %kfa_lfd_srb ], [ %lfd_rdef, %kfa_lfd_srl ], [ %lfd_rdef, %kfa_lfd_srl2 ], [ %lfd_rdef, %kfa_lfd_srl3 ], [ %lfd_ruse, %kfa_lfd_srl4 ], [ -1, %kfa_lfd_i32 ]
  %lfd_nl64 = sext i32 %lfd_onl to i64
  %lfd_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %lfd_nl64
  %lfd_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %lfd_nl64
  %lfd_lssp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %lfd_nl64
  %lfd_lremp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_rem, i64 0, i64 %lfd_nl64
  store i32 %lfdps, ptr %lfd_lsp, align 4
  store i64 %lfd_reg, ptr %lfd_lrp, align 8
  store i32 %lfd_ssl, ptr %lfd_lssp, align 4
  store i32 %lfd_rem, ptr %lfd_lremp, align 4
  %lfd_nl1 = add i32 %lfd_onl, 1
  store i32 %lfd_nl1, ptr %p_lfdnl, align 4
  %lfd_dep1 = add i32 %lfd_dep, 1
  store i32 %lfd_dep1, ptr @g_gpu_call_depth, align 4
  %r_lfd_res = call i64 @gm_emit_i32(ptr %ctx, ptr %lfdbody, i32 %use_next)
  store i32 %lfd_dep, ptr @g_gpu_call_depth, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %lfd_onl)
  ret i64 %r_lfd_res
kfa_arg_ev:
  %r_fidx = call i64 @gm_emit_i32(ptr %ctx, ptr %fa_argn, i32 %use_next)
  %ok_fidx = icmp sge i64 %r_fidx, 0
  br i1 %ok_fidx, label %kfa_chk_ltup, label %fail
kfa_chk_ltup:
  ; Check if base is a local tuple variable (e.g. \A d \in delivered : d[1] = d[2])
  %fa_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %fas0)
  %fa_hli = icmp sge i32 %fa_li, 0
  br i1 %fa_hli, label %kfa_chk_lt2, label %kfa_res_alias
kfa_chk_lt2:
  %fa_li64 = sext i32 %fa_li to i64
  %fa_tkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %fa_li64
  %fa_tk32 = load i32, ptr %fa_tkp, align 4
  %fa_is_lt = icmp sgt i32 %fa_tk32, 0
  br i1 %fa_is_lt, label %kfa_lt_mux, label %kfa_chk_pk_loc
kfa_chk_pk_loc:
  ; If local is a plain scalar (not a var alias), unpack as packed 2-tuple (e.g. pair[1], pair[2])
  %fa_alp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_var, i64 0, i64 %fa_li64
  %fa_alv = load i32, ptr %fa_alp, align 4
  %fa_no_al = icmp eq i32 %fa_alv, 0
  br i1 %fa_no_al, label %kfa_packed_tup2, label %kfa_res_alias
kfa_lt_mux:
  %fa_tk = sext i32 %fa_tk32 to i64
  %fa_tbase = shl i64 %fa_li64, 2
  %fa_tp0 = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %fa_tbase
  %fa_tr0 = load i64, ptr %fa_tp0, align 8
  br label %kfa_lt_l
kfa_lt_l:
  %lti = phi i64 [ 1, %kfa_lt_mux ], [ %nlti, %kfa_lt_s ]
  %ltacc = phi i64 [ %fa_tr0, %kfa_lt_mux ], [ %ltacc2, %kfa_lt_s ]
  %ltd = icmp sge i64 %lti, %fa_tk
  br i1 %ltd, label %kfa_lt_ret, label %kfa_lt_s
kfa_lt_s:
  %lt_idx = add i64 %fa_tbase, %lti
  %lt_rp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %lt_idx
  %lt_rv = load i64, ptr %lt_rp, align 8
  %lt_1b = add i64 %lti, 1
  %r_lt1b = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lt_1b)
  %r_lteq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_fidx, i64 %r_lt1b, ptr @.g_t_i32)
  %ltacc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_lteq, i64 %lt_rv, i64 %ltacc, ptr @.g_t_i32)
  %nlti = add i64 %lti, 1
  br label %kfa_lt_l
kfa_lt_ret:
  ret i64 %ltacc
kfa_res_alias:
  %fa_un_p = alloca i32, align 4
  store i32 %fa_un, ptr %fa_un_p, align 4
  %fas = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %fas0, ptr %fa_un_p)
  %fa_un_r = load i32, ptr %fa_un_p, align 4
  br label %kfa_mux_init
kfa_mux_init:
  %fas_m = phi i32 [ %fas, %kfa_res_alias ], [ %i0s, %kfa_2d6 ]
  %fa_un_m = phi i32 [ %fa_un_r, %kfa_res_alias ], [ %i0_une, %kfa_2d6 ]
  %r_fidx_m = phi i64 [ %r_fidx, %kfa_res_alias ], [ %r_flat, %kfa_2d6 ]
  %p_fanv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fanv = load i32, ptr %p_fanv, align 4
  %fanv64 = sext i32 %fanv to i64
  %fa_unb = icmp ne i32 %fa_un_m, 0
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
  %fa_vm = icmp eq i32 %fa_vs, %fas_m
  %fa_fna = icmp slt i32 %fa_fs, 0
  %fa_fnb = icmp sgt i32 %fa_fs, -100
  %fa_fn = and i1 %fa_fna, %fa_fnb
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
  %r_feq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_fidx_m, i64 %r_fdv, ptr @.g_t_i32)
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
  br i1 %fa_res_ok, label %kfa_ret, label %kfa_const_op
kfa_const_op:
  ; Fallback: constant function operator F == [x \in D |-> body], applied as F[arg]
  ; Also resolves .cfg CONSTANT overrides (e.g. Capacity <- MCCapacity)
  %p_cfsym = getelementptr inbounds %AstNode, ptr %fabase, i32 0, i32 1
  %cf_sym0 = load i32, ptr %p_cfsym, align 4
  %p_cfmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %cfmod = load ptr, ptr %p_cfmod, align 8
  %cfop0 = call ptr @module_find_op(ptr %cfmod, i32 %cf_sym0)
  %h_cfop0 = icmp ne ptr %cfop0, null
  br i1 %h_cfop0, label %kfa_cop2, label %kfa_cfg_lu
kfa_cfg_lu:
  %p_cfcfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %cfcfg = load ptr, ptr %p_cfcfg, align 8
  %p_cfca = getelementptr inbounds %Config, ptr %cfcfg, i32 0, i32 8
  %cfca = load ptr, ptr %p_cfca, align 8
  %p_cfnc = getelementptr inbounds %Config, ptr %cfcfg, i32 0, i32 9
  %cfnc = load i64, ptr %p_cfnc, align 8
  br label %kfa_cfg_l
kfa_cfg_l:
  %cfci = phi i64 [ 0, %kfa_cfg_lu ], [ %ncfci, %kfa_cfg_n ]
  %cfcd = icmp sge i64 %cfci, %cfnc
  br i1 %cfcd, label %kfa_eval_const, label %kfa_cfg_s
kfa_cfg_s:
  %cfslot = getelementptr inbounds ptr, ptr %cfca, i64 %cfci
  %cfcp = load ptr, ptr %cfslot, align 8
  %cf_lhs_p = getelementptr inbounds %AstNode, ptr %cfcp, i32 0, i32 1
  %cf_lhs = load i32, ptr %cf_lhs_p, align 4
  %cf_cm = icmp eq i32 %cf_lhs, %cf_sym0
  br i1 %cf_cm, label %kfa_cfg_hit, label %kfa_cfg_n
kfa_cfg_hit:
  %cf_rp = getelementptr inbounds %AstNode, ptr %cfcp, i32 0, i32 5
  %cf_rn = load ptr, ptr %cf_rp, align 8
  %cf_rnn = icmp ne ptr %cf_rn, null
  br i1 %cf_rnn, label %kfa_cfg_hit2, label %kfa_eval_const
kfa_cfg_hit2:
  %cf_rk = load i32, ptr %cf_rn, align 4
  %cf_rid = icmp eq i32 %cf_rk, 4
  br i1 %cf_rid, label %kfa_cfg_hit3, label %kfa_eval_const
kfa_cfg_hit3:
  %cf_rs_p = getelementptr inbounds %AstNode, ptr %cf_rn, i32 0, i32 1
  %cf_rs = load i32, ptr %cf_rs_p, align 4
  %cfop1 = call ptr @module_find_op(ptr %cfmod, i32 %cf_rs)
  %h_cfop1 = icmp ne ptr %cfop1, null
  br i1 %h_cfop1, label %kfa_cop2, label %kfa_eval_const
kfa_cfg_n:
  %ncfci = add i64 %cfci, 1
  br label %kfa_cfg_l
kfa_cop2:
  %cfop = phi ptr [ %cfop0, %kfa_const_op ], [ %cfop1, %kfa_cfg_hit3 ]
  %p_cfnp = getelementptr inbounds %AstNode, ptr %cfop, i32 0, i32 9
  %cfnp = load i64, ptr %p_cfnp, align 8
  %cf_is0 = icmp eq i64 %cfnp, 0
  br i1 %cf_is0, label %kfa_cop3, label %fail
kfa_cop3:
  %p_cfbd = getelementptr inbounds %AstNode, ptr %cfop, i32 0, i32 5
  %cfbd = load ptr, ptr %p_cfbd, align 8
  %cfbd_nn = icmp ne ptr %cfbd, null
  br i1 %cfbd_nn, label %kfa_cop4, label %fail
kfa_cop4:
  %cfbk = load i32, ptr %cfbd, align 4
  %cf_is_fd = icmp eq i32 %cfbk, 34
  br i1 %cf_is_fd, label %kfa_cop5, label %kfa_eval_const
kfa_eval_const:
  %r_cf_ev = call i64 @gm_eval_const_fn_i32(ptr %ctx, ptr %fabase, i64 %r_fidx_m)
  %cf_ev_ok = icmp sge i64 %r_cf_ev, 0
  br i1 %cf_ev_ok, label %kfa_eval_ret, label %fail
kfa_eval_ret:
  ret i64 %r_cf_ev
kfa_cop5:
  %p_cfbc = getelementptr inbounds %AstNode, ptr %cfbd, i32 0, i32 9
  %cfbc = load i64, ptr %p_cfbc, align 8
  %cf_bc1 = icmp eq i64 %cfbc, 1
  br i1 %cf_bc1, label %kfa_cop6, label %fail
kfa_cop6:
  %p_cfbi = getelementptr inbounds %AstNode, ptr %cfbd, i32 0, i32 8
  %cfbi = load ptr, ptr %p_cfbi, align 8
  %cfb0 = load ptr, ptr %cfbi, align 8
  %p_cfps = getelementptr inbounds %AstNode, ptr %cfb0, i32 0, i32 1
  %cfps = load i32, ptr %p_cfps, align 4
  %p_cfbody = getelementptr inbounds %AstNode, ptr %cfbd, i32 0, i32 5
  %cfbody = load ptr, ptr %p_cfbody, align 8
  %p_cfnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %cf_onl = load i32, ptr %p_cfnl, align 4
  %cf_fit = icmp slt i32 %cf_onl, 32
  br i1 %cf_fit, label %kfa_cop7, label %fail
kfa_cop7:
  %cf_nl64 = sext i32 %cf_onl to i64
  %cf_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %cf_nl64
  %cf_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %cf_nl64
  store i32 %cfps, ptr %cf_lsp, align 4
  store i64 %r_fidx_m, ptr %cf_lrp, align 8
  %cf_nl1 = add i32 %cf_onl, 1
  store i32 %cf_nl1, ptr %p_cfnl, align 4
  %r_cfv = call i64 @gm_emit_i32(ptr %ctx, ptr %cfbody, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %cf_onl)
  ret i64 %r_cfv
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
  br i1 %fb_id, label %kf_sym, label %kf_chk_fapp
kf_chk_fapp:
  ; Support function-of-records field read: f[idx].fld
  %fb_fa = icmp eq i32 %fbk, 36
  br i1 %fb_fa, label %kf_fapp, label %kf_rec_key
kf_fapp:
  %p_kff0 = getelementptr inbounds %AstNode, ptr %fbase, i32 0, i32 5
  %kff0 = load ptr, ptr %p_kff0, align 8
  %p_kffc = getelementptr inbounds %AstNode, ptr %fbase, i32 0, i32 9
  %kffc = load i64, ptr %p_kffc, align 8
  %kff_ok1 = icmp ne ptr %kff0, null
  %kff_ok2 = icmp eq i64 %kffc, 1
  %kff_ok = and i1 %kff_ok1, %kff_ok2
  br i1 %kff_ok, label %kf_fapp2, label %fail
kf_fapp2:
  %kff0k = load i32, ptr %kff0, align 4
  %kff_pr = icmp eq i32 %kff0k, 5
  br i1 %kff_pr, label %kf_fapp_u, label %kf_fapp_i
kf_fapp_u:
  %p_kffu = getelementptr inbounds %AstNode, ptr %kff0, i32 0, i32 5
  %kffu = load ptr, ptr %p_kffu, align 8
  br label %kf_fapp_i
kf_fapp_i:
  %kffb = phi ptr [ %kff0, %kf_fapp2 ], [ %kffu, %kf_fapp_u ]
  %kff_un = phi i32 [ %f_un, %kf_fapp2 ], [ 1, %kf_fapp_u ]
  %kffbk = load i32, ptr %kffb, align 4
  %kff_isid = icmp eq i32 %kffbk, 4
  br i1 %kff_isid, label %kf_fapp3, label %fail
kf_fapp3:
  %p_kffs = getelementptr inbounds %AstNode, ptr %kffb, i32 0, i32 1
  %kffs0 = load i32, ptr %p_kffs, align 4
  %kff_unp = alloca i32, align 4
  store i32 %kff_un, ptr %kff_unp, align 4
  %kffs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %kffs0, ptr %kff_unp)
  %kff_une = load i32, ptr %kff_unp, align 4
  %p_kffi = getelementptr inbounds %AstNode, ptr %fbase, i32 0, i32 8
  %kffi = load ptr, ptr %p_kffi, align 8
  %kff_arg = load ptr, ptr %kffi, align 8
  %r_kff_idx = call i64 @gm_emit_i32(ptr %ctx, ptr %kff_arg, i32 %use_next)
  %ok_kff_i = icmp sge i64 %r_kff_idx, 0
  br i1 %ok_kff_i, label %kf_fapp4, label %fail
kf_fapp4:
  %p_kffnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %kffnv = load i32, ptr %p_kffnv, align 4
  %kffnv64 = sext i32 %kffnv to i64
  %kff_unb = icmp ne i32 %kff_une, 0
  %p_kffem = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %kffem = load i32, ptr %p_kffem, align 4
  %kff_initm = icmp eq i32 %kffem, 0
  br label %kf_fapp_l
kf_fapp_l:
  %kfi = phi i64 [ 0, %kf_fapp4 ], [ %nkfi, %kf_fapp_n ]
  %kf_acc = phi i64 [ -1, %kf_fapp4 ], [ %nkf_acc, %kf_fapp_n ]
  %kfd = icmp sge i64 %kfi, %kffnv64
  br i1 %kfd, label %kf_fapp_done, label %kf_fapp_s
kf_fapp_s:
  %kfs_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %kfi
  %kfs_vs = load i32, ptr %kfs_vp, align 4
  %kfs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %kfi
  %kfs_rs = load i32, ptr %kfs_rp, align 4
  %kfs_m1 = icmp eq i32 %kfs_vs, %kffs
  %kfs_m2 = icmp eq i32 %kfs_rs, %fs
  %kfs_hit = and i1 %kfs_m1, %kfs_m2
  br i1 %kfs_hit, label %kf_fapp_rd, label %kf_fapp_n
kf_fapp_rd:
  %kfs_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %kfi
  %kfs_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %kfi
  %kfs_nr = load i64, ptr %kfs_nrp, align 8
  %kfs_cr = load i64, ptr %kfs_crp, align 8
  %kfs_usen = or i1 %kff_unb, %kff_initm
  %kfs_v = select i1 %kfs_usen, i64 %kfs_nr, i64 %kfs_cr
  %kfs_vok = icmp sge i64 %kfs_v, 0
  br i1 %kfs_vok, label %kf_fapp_sel, label %fail
kf_fapp_sel:
  %kfs_first = icmp slt i64 %kf_acc, 0
  br i1 %kfs_first, label %kf_fapp_n, label %kf_fapp_mux
kf_fapp_mux:
  %kfs_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %kfi
  %kfs_fs = load i32, ptr %kfs_fp, align 4
  %kfs_neg = sub i32 0, %kfs_fs
  %kfs_flat32 = sub i32 %kfs_neg, 1
  %kfs_flat = sext i32 %kfs_flat32 to i64
  %kfs_d2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %kfi
  %kfs_d2 = load i64, ptr %kfs_d2p, align 8
  %kfs_k = sdiv i64 %kfs_flat, %kfs_d2
  %kfs_d1p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %kfi
  %kfs_d1 = load i64, ptr %kfs_d1p, align 8
  %kfs_dv = add i64 %kfs_d1, %kfs_k
  %r_kfs_dv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %kfs_dv)
  %r_kfs_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_kff_idx, i64 %r_kfs_dv, ptr @.g_t_i32)
  %r_kfs_sel = call i64 @gm_emit_select(ptr %ctx, i64 %r_kfs_eq, i64 %kfs_v, i64 %kf_acc, ptr @.g_t_i32)
  br label %kf_fapp_n
kf_fapp_n:
  %nkf_acc = phi i64 [ %kf_acc, %kf_fapp_s ], [ %kfs_v, %kf_fapp_sel ], [ %r_kfs_sel, %kf_fapp_mux ]
  %nkfi = add i64 %kfi, 1
  br label %kf_fapp_l
kf_fapp_done:
  %kff_rok = icmp sge i64 %kf_acc, 0
  br i1 %kff_rok, label %kf_fapp_ret, label %kf_rec_key
kf_fapp_ret:
  ret i64 %kf_acc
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
  %fbs1 = select i1 %use_al, i32 %rav, i32 %fbs0
  %kf_al_n = alloca i32, align 4
  store i32 %f_un, ptr %kf_al_n, align 4
  %fbs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %fbs1, ptr %kf_al_n)
  %f_un_eff = load i32, ptr %kf_al_n, align 4
  %fslot = call i32 @gm_find_slot(ptr %ctx, i32 %fbs, i32 %fs)
  %fok = icmp sge i32 %fslot, 0
  br i1 %fok, label %kf_rd, label %kf_rec_key
kf_rec_key:
  ; Project field `fs` from a runtime canonical record key via @g_gpu_rec_tbl_*
  %rk_cnt32 = load i32, ptr @g_gpu_rec_tbl_cnt, align 4
  %rk_cnt = sext i32 %rk_cnt32 to i64
  %rk_has = icmp sgt i64 %rk_cnt, 0
  br i1 %rk_has, label %kf_rk_ev, label %fail
kf_rk_ev:
  %r_rkv = call i64 @gm_emit_i32(ptr %ctx, ptr %fc0, i32 %use_next)
  %r_rkok = icmp sge i64 %r_rkv, 0
  br i1 %r_rkok, label %kf_rk_l0, label %fail
kf_rk_l0:
  br label %kf_rk_l
kf_rk_l:
  %rki = phi i64 [ 0, %kf_rk_l0 ], [ %nrki, %kf_rk_n ]
  %rk_acc = phi i64 [ -1, %kf_rk_l0 ], [ %nrk_acc, %kf_rk_n ]
  %rkd = icmp sge i64 %rki, %rk_cnt
  br i1 %rkd, label %kf_rk_done, label %kf_rk_s
kf_rk_s:
  %rk_nfp = getelementptr inbounds [256 x i32], ptr @g_gpu_rec_tbl_nf, i64 0, i64 %rki
  %rk_nf32 = load i32, ptr %rk_nfp, align 4
  %rk_nf = sext i32 %rk_nf32 to i64
  %rk_base = shl i64 %rki, 2
  br label %kf_rk_fl
kf_rk_fl:
  %rkf = phi i64 [ 0, %kf_rk_s ], [ %nrkf, %kf_rk_fn ]
  %rkfd = icmp sge i64 %rkf, %rk_nf
  br i1 %rkfd, label %kf_rk_n, label %kf_rk_fs
kf_rk_fs:
  %rk_fi = add i64 %rk_base, %rkf
  %rk_fsp = getelementptr inbounds [1024 x i32], ptr @g_gpu_rec_tbl_fsym, i64 0, i64 %rk_fi
  %rk_fsv = load i32, ptr %rk_fsp, align 4
  %rk_feq = icmp eq i32 %rk_fsv, %fs
  br i1 %rk_feq, label %kf_rk_hit, label %kf_rk_fn
kf_rk_fn:
  %nrkf = add i64 %rkf, 1
  br label %kf_rk_fl
kf_rk_hit:
  %rk_kp = getelementptr inbounds [256 x i64], ptr @g_gpu_rec_tbl_key, i64 0, i64 %rki
  %rk_key = load i64, ptr %rk_kp, align 8
  %rk_vp = getelementptr inbounds [1024 x i64], ptr @g_gpu_rec_tbl_vals, i64 0, i64 %rk_fi
  %rk_val = load i64, ptr %rk_vp, align 8
  %r_rk_val = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rk_val)
  %rk_first = icmp slt i64 %rk_acc, 0
  br i1 %rk_first, label %kf_rk_n, label %kf_rk_mux
kf_rk_mux:
  %r_rk_k = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rk_key)
  %r_rk_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_rkv, i64 %r_rk_k, ptr @.g_t_i32)
  %r_rk_sel = call i64 @gm_emit_select(ptr %ctx, i64 %r_rk_eq, i64 %r_rk_val, i64 %rk_acc, ptr @.g_t_i32)
  br label %kf_rk_n
kf_rk_n:
  %nrk_acc = phi i64 [ %rk_acc, %kf_rk_fl ], [ %r_rk_val, %kf_rk_hit ], [ %r_rk_sel, %kf_rk_mux ]
  %nrki = add i64 %rki, 1
  br label %kf_rk_l
kf_rk_done:
  %rk_res_ok = icmp sge i64 %rk_acc, 0
  br i1 %rk_res_ok, label %kf_rk_ret, label %fail
kf_rk_ret:
  ret i64 %rk_acc
kf_rd:
  %fs64 = sext i32 %fslot to i64
  %f_unb = icmp ne i32 %f_un_eff, 0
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
  br i1 %is_unot, label %k_as_bool, label %fail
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
  %bo_ge11 = icmp sge i32 %bo, 11
  %bo_le15 = icmp sle i32 %bo, 16
  %bo_arith = and i1 %bo_ge11, %bo_le15
  br i1 %bo_arith, label %k_bin_arith, label %k_bin_chk_cat
k_bin_chk_cat:
  %bo_cat = icmp eq i32 %bo, 25
  br i1 %bo_cat, label %k_bin_cat, label %k_as_bool
k_bin_cat:
  ; Bounded string concatenation: s \o "lit" -> pre-intern reachable strings + branch-free select table
  %p_cbl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %cbl = load ptr, ptr %p_cbl, align 8
  %p_cbr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %cbr = load ptr, ptr %p_cbr, align 8
  %cbr_nn = icmp ne ptr %cbr, null
  br i1 %cbr_nn, label %k_bin_cat2, label %fail
k_bin_cat2:
  %cbrk = load i32, ptr %cbr, align 4
  %cbr_str = icmp eq i32 %cbrk, 3
  br i1 %cbr_str, label %k_bin_cat3, label %fail
k_bin_cat3:
  %p_crs = getelementptr inbounds %AstNode, ptr %cbr, i32 0, i32 1
  %crs = load i32, ptr %p_crs, align 4
  %r_clhs = call i64 @gm_emit_i32(ptr %ctx, ptr %cbl, i32 %use_next)
  %ok_clhs = icmp sge i64 %r_clhs, 0
  br i1 %ok_clhs, label %k_bin_cat_exp, label %fail
k_bin_cat_exp:
  ; Pre-expand up to 4 rounds of concat(e, crs) into enum table (capped at 16 enums)
  %p_cne = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 36
  br label %cat_rnd_l
cat_rnd_l:
  %crnd = phi i64 [ 0, %k_bin_cat_exp ], [ %ncrnd, %cat_rnd_n ]
  %crnd_d = icmp sge i64 %crnd, 4
  br i1 %crnd_d, label %cat_tab_init, label %cat_rnd_s
cat_rnd_s:
  %cne32 = load i32, ptr %p_cne, align 4
  %cne_cap = icmp sgt i32 %cne32, 12
  %cne_lim32 = select i1 %cne_cap, i32 12, i32 %cne32
  %cne_lim = sext i32 %cne_lim32 to i64
  br label %cat_el_l
cat_el_l:
  %cei = phi i64 [ 0, %cat_rnd_s ], [ %ncei, %cat_el_s ]
  %ced = icmp sge i64 %cei, %cne_lim
  br i1 %ced, label %cat_rnd_n, label %cat_el_s
cat_el_s:
  %ign_eid = call i64 @gm_concat_enum_str(ptr %ctx, i64 %cei, i32 %crs)
  %ncei = add i64 %cei, 1
  br label %cat_el_l
cat_rnd_n:
  %ncrnd = add i64 %crnd, 1
  br label %cat_rnd_l
cat_tab_init:
  %tne32 = load i32, ptr %p_cne, align 4
  %tne_cap = icmp sgt i32 %tne32, 16
  %tne_l32 = select i1 %tne_cap, i32 16, i32 %tne32
  %tne_l = sext i32 %tne_l32 to i64
  %has_tne = icmp sgt i64 %tne_l, 0
  br i1 %has_tne, label %cat_tab_l, label %fail
cat_tab_l:
  %cti = phi i64 [ 0, %cat_tab_init ], [ %ncti, %cat_tab_n ]
  %ctacc = phi i64 [ %r_clhs, %cat_tab_init ], [ %nctacc, %cat_tab_n ]
  %ctd = icmp sge i64 %cti, %tne_l
  br i1 %ctd, label %cat_tab_done, label %cat_tab_s
cat_tab_s:
  %res_eid = call i64 @gm_concat_enum_str(ptr %ctx, i64 %cti, i32 %crs)
  %res_ok = icmp sge i64 %res_eid, 0
  br i1 %res_ok, label %cat_tab_sel, label %cat_tab_n
cat_tab_sel:
  %r_cti = call i64 @gm_emit_const_i32(ptr %ctx, i64 %cti)
  %r_reid = call i64 @gm_emit_const_i32(ptr %ctx, i64 %res_eid)
  %r_ceq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_clhs, i64 %r_cti, ptr @.g_t_i32)
  %ctacc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_ceq, i64 %r_reid, i64 %ctacc, ptr @.g_t_i32)
  br label %cat_tab_n
cat_tab_n:
  %nctacc = phi i64 [ %ctacc, %cat_tab_s ], [ %ctacc2, %cat_tab_sel ]
  %ncti = add i64 %cti, 1
  br label %cat_tab_l
cat_tab_done:
  ret i64 %ctacc
k_bin_arith:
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
    i32 16, label %b_pow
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
  ; TLA+ floor division (a \div b for b > 0): q = divsi(a, b); r = remsi(a, b); select(r < 0, q - 1, q)
  %rd_q = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_div, i64 %rl, i64 %rr, ptr @.g_t_i32)
  %rd_r = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_rem, i64 %rl, i64 %rr, ptr @.g_t_i32)
  %rd_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %rd_1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %rd_neg = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %rd_r, i64 %rd_z, ptr @.g_t_i32)
  %rd_qm1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %rd_q, i64 %rd_1, ptr @.g_t_i32)
  %rd = call i64 @gm_emit_select(ptr %ctx, i64 %rd_neg, i64 %rd_qm1, i64 %rd_q, ptr @.g_t_i32)
  ret i64 %rd
b_mod:
  ; TLA+ Euclidean modulo (a % b for b > 0): r = remsi(a, b); select(r < 0, r + b, r)
  %rq_r = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_rem, i64 %rl, i64 %rr, ptr @.g_t_i32)
  %rq_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %rq_neg = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %rq_r, i64 %rq_z, ptr @.g_t_i32)
  %rq_fix = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %rq_r, i64 %rr, ptr @.g_t_i32)
  %rq = call i64 @gm_emit_select(ptr %ctx, i64 %rq_neg, i64 %rq_fix, i64 %rq_r, ptr @.g_t_i32)
  ret i64 %rq
b_pow:
  ; 5-bit branch-free binary exponentiation (exact for all i32 exponents 0..31)
  %r_pw_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_pw_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %b_pow_l
b_pow_l:
  %pwi = phi i64 [ 0, %b_pow ], [ %npwi, %b_pow_s ]
  %pw_acc = phi i64 [ %r_pw_acc0, %b_pow ], [ %pw_acc2, %b_pow_s ]
  %pw_base = phi i64 [ %rl, %b_pow ], [ %pw_base2, %b_pow_s ]
  %pwd = icmp sge i64 %pwi, 5
  br i1 %pwd, label %b_pow_done, label %b_pow_s
b_pow_s:
  %pw_bit = shl i64 1, %pwi
  %r_pwb = call i64 @gm_emit_const_i32(ptr %ctx, i64 %pw_bit)
  %r_pwa = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %rr, i64 %r_pwb, ptr @.g_t_i32)
  %r_pwnz = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_pwa, i64 %r_pw_z, ptr @.g_t_i32)
  %r_pwm = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %pw_acc, i64 %pw_base, ptr @.g_t_i32)
  %pw_acc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_pwnz, i64 %r_pwm, i64 %pw_acc, ptr @.g_t_i32)
  %pw_base2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %pw_base, i64 %pw_base, ptr @.g_t_i32)
  %npwi = add i64 %pwi, 1
  br label %b_pow_l
b_pow_done:
  ret i64 %pw_acc

k_if:
  %p_ic = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ic = load ptr, ptr %p_ic, align 8
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %it = load ptr, ptr %p_it, align 8
  %p_ie = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ie = load ptr, ptr %p_ie, align 8
  %st_i = call i32 @gm_fold_cond_static(ptr %ctx, ptr %ic)
  %st_it = icmp eq i32 %st_i, 1
  br i1 %st_it, label %k_if_st_t, label %k_if_st_cf
k_if_st_t:
  %rt_s = call i64 @gm_emit_i32(ptr %ctx, ptr %it, i32 %use_next)
  ret i64 %rt_s
k_if_st_cf:
  %st_if = icmp eq i32 %st_i, 0
  br i1 %st_if, label %k_if_st_e, label %k_if_dyn
k_if_st_e:
  %re_s = call i64 @gm_emit_i32(ptr %ctx, ptr %ie, i32 %use_next)
  ret i64 %re_s
k_if_dyn:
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

k_case:
  %p_coth = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %coth = load ptr, ptr %p_coth, align 8
  %c_hoth = icmp ne ptr %coth, null
  br i1 %c_hoth, label %k_case_oth, label %k_case_oz
k_case_oth:
  %r_coe = call i64 @gm_emit_i32(ptr %ctx, ptr %coth, i32 %use_next)
  %ok_coe = icmp sge i64 %r_coe, 0
  br i1 %ok_coe, label %k_case_init, label %fail
k_case_oz:
  %r_coz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %k_case_init
k_case_init:
  %r_ca0 = phi i64 [ %r_coe, %k_case_oth ], [ %r_coz, %k_case_oz ]
  %p_carms = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %carms = load ptr, ptr %p_carms, align 8
  %p_cacnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cacnt = load i64, ptr %p_cacnt, align 8
  %ca_m1 = sub i64 %cacnt, 1
  br label %k_case_l
k_case_l:
  %cai = phi i64 [ %ca_m1, %k_case_init ], [ %ncai, %k_case_n ]
  %cacc = phi i64 [ %r_ca0, %k_case_init ], [ %cacc2, %k_case_n ]
  %cad = icmp slt i64 %cai, 0
  br i1 %cad, label %k_case_done, label %k_case_s
k_case_s:
  %carmp = getelementptr inbounds ptr, ptr %carms, i64 %cai
  %carm = load ptr, ptr %carmp, align 8
  %pca0 = getelementptr inbounds %AstNode, ptr %carm, i32 0, i32 5
  %cag = load ptr, ptr %pca0, align 8
  %pca1 = getelementptr inbounds %AstNode, ptr %carm, i32 0, i32 6
  %cae = load ptr, ptr %pca1, align 8
  %r_cag = call i64 @gm_emit_i1(ptr %ctx, ptr %cag, i32 %use_next)
  %ok_cag = icmp sge i64 %r_cag, 0
  br i1 %ok_cag, label %k_case_s2, label %fail
k_case_s2:
  %r_cae = call i64 @gm_emit_i32(ptr %ctx, ptr %cae, i32 %use_next)
  %ok_cae = icmp sge i64 %r_cae, 0
  br i1 %ok_cae, label %k_case_n, label %fail
k_case_n:
  %cacc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_cag, i64 %r_cae, i64 %cacc, ptr @.g_t_i32)
  %ncai = sub i64 %cai, 1
  br label %k_case_l
k_case_done:
  ret i64 %cacc

k_choose:
  ; CHOOSE q \in D : P(q) -> deterministic smallest matching element via reverse select
  %p_chb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %chb = load ptr, ptr %p_chb, align 8
  %p_chp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %chp = load ptr, ptr %p_chp, align 8
  %ch_ok1 = icmp ne ptr %chb, null
  %ch_ok2 = icmp ne ptr %chp, null
  %ch_ok = and i1 %ch_ok1, %ch_ok2
  br i1 %ch_ok, label %k_ch2, label %fail
k_ch2:
  %p_chs = getelementptr inbounds %AstNode, ptr %chb, i32 0, i32 1
  %chs = load i32, ptr %p_chs, align 4
  %p_chd = getelementptr inbounds %AstNode, ptr %chb, i32 0, i32 5
  %chd = load ptr, ptr %p_chd, align 8
  %ch_nl_p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %ch_nl = load i32, ptr %ch_nl_p, align 4
  %ch_nl_ok = icmp slt i32 %ch_nl, 32
  br i1 %ch_nl_ok, label %k_ch_dom, label %fail
k_ch_dom:
  ; Save temp slot 32 so CHOOSE inside a set-mask expression (which uses slot 32) does not clobber it
  %ch_sav_cnt = alloca i32, align 4
  %ch_sav_tk = alloca i32, align 4
  %ch_sav_el = alloca [16 x i64], align 8
  %ch_s32_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  %ch_s32_cv = load i32, ptr %ch_s32_cp, align 4
  store i32 %ch_s32_cv, ptr %ch_sav_cnt, align 4
  %ch_s32_tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  %ch_s32_tkv = load i32, ptr %ch_s32_tkp, align 4
  store i32 %ch_s32_tkv, ptr %ch_sav_tk, align 4
  %ch_s32_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2048
  call ptr @rt_memcpy(ptr %ch_sav_el, ptr %ch_s32_ep, i64 128)
  %ch_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %chd, i32 0)
  %ch_use_tmp = icmp slt i32 %ch_ref0, 0
  br i1 %ch_use_tmp, label %k_ch_pop_tmp, label %k_ch_mask
k_ch_pop_tmp:
  store i32 0, ptr %ch_s32_cp, align 4
  store i32 0, ptr %ch_s32_tkp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %chd, i32 128, i32 0)
  br label %k_ch_mask
k_ch_mask:
  %ch_ref = phi i32 [ %ch_ref0, %k_ch_dom ], [ 128, %k_ch_pop_tmp ]
  %r_chm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %chd, i32 %use_next, i32 %ch_ref)
  %ok_chm = icmp sge i64 %r_chm, 0
  br i1 %ok_chm, label %k_ch_init, label %fail
k_ch_init:
  %ch_r64 = sext i32 %ch_ref to i64
  %ch_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %ch_r64
  %ch_cnt32 = load i32, ptr %ch_cp, align 4
  %ch_cnt = sext i32 %ch_cnt32 to i64
  %ch_has = icmp sgt i64 %ch_cnt, 0
  br i1 %ch_has, label %k_ch_go, label %fail
k_ch_go:
  %ch_base = shl i64 %ch_r64, 4
  %ch_ep0 = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %ch_base
  %ch_ev0 = load i64, ptr %ch_ep0, align 8
  %r_ch_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ch_ev0)
  %r_ch_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %ch_nl64 = sext i32 %ch_nl to i64
  %ch_nl1 = add i32 %ch_nl, 1
  %ch_m1 = sub i64 %ch_cnt, 1
  br label %k_ch_l
k_ch_l:
  %chi = phi i64 [ %ch_m1, %k_ch_go ], [ %nchi, %k_ch_n ]
  %chacc = phi i64 [ %r_ch_acc0, %k_ch_go ], [ %chacc2, %k_ch_n ]
  %chd_end = icmp slt i64 %chi, 0
  br i1 %chd_end, label %k_ch_done, label %k_ch_s
k_ch_s:
  %ch_idx = add i64 %ch_base, %chi
  %ch_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %ch_idx
  %ch_ev = load i64, ptr %ch_ep, align 8
  %r_chev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ch_ev)
  %ch_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %ch_nl64
  store i32 %chs, ptr %ch_lsp, align 4
  %ch_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %ch_nl64
  store i64 %r_chev, ptr %ch_lrp, align 8
  store i32 %ch_nl1, ptr %ch_nl_p, align 4
  %r_chp = call i64 @gm_emit_i1(ptr %ctx, ptr %chp, i32 %use_next)
  store i32 %ch_nl, ptr %ch_nl_p, align 4
  %ok_chp = icmp sge i64 %r_chp, 0
  br i1 %ok_chp, label %k_ch_n, label %fail
k_ch_n:
  %ch_bit = shl i64 1, %chi
  %r_chbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ch_bit)
  %r_chin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_chm, i64 %r_chbv, ptr @.g_t_i32)
  %r_chin_b = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_chin, i64 %r_ch_z, ptr @.g_t_i32)
  %r_ch_hit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_chin_b, i64 %r_chp, ptr @.g_t_i1)
  %chacc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_ch_hit, i64 %r_chev, i64 %chacc, ptr @.g_t_i32)
  %nchi = sub i64 %chi, 1
  br label %k_ch_l
k_ch_done:
  %ch_rc = load i32, ptr %ch_sav_cnt, align 4
  store i32 %ch_rc, ptr %ch_s32_cp, align 4
  %ch_rtk = load i32, ptr %ch_sav_tk, align 4
  store i32 %ch_rtk, ptr %ch_s32_tkp, align 4
  call ptr @rt_memcpy(ptr %ch_s32_ep, ptr %ch_sav_el, i64 128)
  ret i64 %chacc

k_call:
  ; Built-in Cardinality(S), Len(q), Head(q)
  %p_ccs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ccs = load i32, ptr %p_ccs, align 4
  %card_sym = call i32 @intern_str(ptr @.g_card_s, i64 11)
  %is_card = icmp eq i32 %ccs, %card_sym
  br i1 %is_card, label %k_card, label %k_chk_seq_op
k_chk_seq_op:
  %len_sym_c = call i32 @intern_str(ptr @.g_len_s, i64 3)
  %is_len_c = icmp eq i32 %ccs, %len_sym_c
  %head_sym_c = call i32 @intern_str(ptr @.g_head_s, i64 4)
  %is_head_c = icmp eq i32 %ccs, %head_sym_c
  %is_lh = or i1 %is_len_c, %is_head_c
  br i1 %is_lh, label %k_seq_lh, label %k_chk_ffos
k_chk_ffos:
  ; CommunityModules FoldFunctionOnSet(+, base, f, S) -> sum_{x \in S} f[x]
  %ffos_s = call i32 @intern_str(ptr @.g_ffos_s, i64 17)
  %is_ffos = icmp eq i32 %ccs, %ffos_s
  br i1 %is_ffos, label %k_ffos, label %k_chk_bits
k_chk_bits:
  %amp_s = call i32 @intern_str(ptr @.g_amp_s, i64 1)
  %band_s = call i32 @intern_str(ptr @.g_band_s, i64 10)
  %bar_s = call i32 @intern_str(ptr @.g_bar_s, i64 1)
  %bor_s = call i32 @intern_str(ptr @.g_bor_s, i64 9)
  %is_ba1 = icmp eq i32 %ccs, %amp_s
  %is_ba2 = icmp eq i32 %ccs, %band_s
  %is_band = or i1 %is_ba1, %is_ba2
  %is_bo1 = icmp eq i32 %ccs, %bar_s
  %is_bo2 = icmp eq i32 %ccs, %bor_s
  %is_bor = or i1 %is_bo1, %is_bo2
  %is_bitop = or i1 %is_band, %is_bor
  br i1 %is_bitop, label %k_bitop, label %k_call_user
k_bitop:
  %p_bac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %bac = load i64, ptr %p_bac, align 8
  %bac2 = icmp eq i64 %bac, 2
  br i1 %bac2, label %k_bitop2, label %fail
k_bitop2:
  %p_bit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %bit = load ptr, ptr %p_bit, align 8
  %ba0 = load ptr, ptr %bit, align 8
  %ba1p = getelementptr inbounds ptr, ptr %bit, i64 1
  %ba1 = load ptr, ptr %ba1p, align 8
  %r_ba0 = call i64 @gm_emit_i32(ptr %ctx, ptr %ba0, i32 %use_next)
  %r_ba1 = call i64 @gm_emit_i32(ptr %ctx, ptr %ba1, i32 %use_next)
  %ba_ok0 = icmp sge i64 %r_ba0, 0
  %ba_ok1 = icmp sge i64 %r_ba1, 0
  %ba_ok = and i1 %ba_ok0, %ba_ok1
  br i1 %ba_ok, label %k_bitop3, label %fail
k_bitop3:
  %bit_op = select i1 %is_band, ptr @.g_op_and, ptr @.g_op_or
  %r_bres = call i64 @gm_emit_binop(ptr %ctx, ptr %bit_op, i64 %r_ba0, i64 %r_ba1, ptr @.g_t_i32)
  ret i64 %r_bres
k_ffos:
  %p_ffac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ffac = load i64, ptr %p_ffac, align 8
  %ffac4 = icmp eq i64 %ffac, 4
  br i1 %ffac4, label %k_ffos2, label %fail
k_ffos2:
  %p_ffit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ffit = load ptr, ptr %p_ffit, align 8
  %ff_base_p = getelementptr inbounds ptr, ptr %ffit, i64 1
  %ff_base = load ptr, ptr %ff_base_p, align 8
  %ff_fn_p = getelementptr inbounds ptr, ptr %ffit, i64 2
  %ff_fn = load ptr, ptr %ff_fn_p, align 8
  %ff_set_p = getelementptr inbounds ptr, ptr %ffit, i64 3
  %ff_set = load ptr, ptr %ff_set_p, align 8
  %r_ff0 = call i64 @gm_emit_i32(ptr %ctx, ptr %ff_base, i32 %use_next)
  %ok_ff0 = icmp sge i64 %r_ff0, 0
  br i1 %ok_ff0, label %k_ffos3, label %fail
k_ffos3:
  %ff_lo_p = alloca i64, align 8
  %ff_hi_p = alloca i64, align 8
  %ff_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %ff_set, ptr %ff_lo_p, ptr %ff_hi_p, i32 0)
  %ff_db = icmp ne i32 %ff_dok, 0
  br i1 %ff_db, label %k_ffos4, label %k_ffos_dynset
k_ffos_dynset:
  %ff_sref = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %ff_set, i32 0)
  %ff_hsref = icmp sge i32 %ff_sref, 0
  br i1 %ff_hsref, label %k_ffos_ds2, label %fail
k_ffos_ds2:
  %r_ff_smask = call i64 @gm_emit_set_mask(ptr %ctx, ptr %ff_set, i32 %use_next, i32 %ff_sref)
  %ok_ff_sm = icmp sge i64 %r_ff_smask, 0
  br i1 %ok_ff_sm, label %k_ffos4, label %fail
k_ffos4:
  %ff_is_dyn = phi i1 [ false, %k_ffos3 ], [ true, %k_ffos_ds2 ]
  %ff_sref_v = phi i32 [ -1, %k_ffos3 ], [ %ff_sref, %k_ffos_ds2 ]
  %r_ff_sm_v = phi i64 [ -1, %k_ffos3 ], [ %r_ff_smask, %k_ffos_ds2 ]
  %ff_lo = load i64, ptr %ff_lo_p, align 8
  %ff_hi = load i64, ptr %ff_hi_p, align 8
  %ff_fnk = load i32, ptr %ff_fn, align 4
  %ff_fn_id = icmp eq i32 %ff_fnk, 4
  br i1 %ff_fn_id, label %k_ffos5, label %fail
k_ffos5:
  %p_fffs = getelementptr inbounds %AstNode, ptr %ff_fn, i32 0, i32 1
  %fffs0 = load i32, ptr %p_fffs, align 4
  %ff_unp = alloca i32, align 4
  store i32 %use_next, ptr %ff_unp, align 4
  %fffs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %fffs0, ptr %ff_unp)
  %ff_une = load i32, ptr %ff_unp, align 4
  %ff_unb = icmp ne i32 %ff_une, 0
  %p_ffnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %ffnv = load i32, ptr %p_ffnv, align 4
  %ffnv64 = sext i32 %ffnv to i64
  %r_ff_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br label %k_ff_l
k_ff_l:
  %ffi = phi i64 [ 0, %k_ffos5 ], [ %nffi, %k_ff_n ]
  %r_ffa = phi i64 [ %r_ff0, %k_ffos5 ], [ %r_ffa2, %k_ff_n ]
  %ffd = icmp sge i64 %ffi, %ffnv64
  br i1 %ffd, label %k_ff_done, label %k_ff_s
k_ff_s:
  %ff_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %ffi
  %ff_vs = load i32, ptr %ff_vp, align 4
  %ff_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %ffi
  %ff_fs = load i32, ptr %ff_fp, align 4
  %ff_m1 = icmp eq i32 %ff_vs, %fffs
  %ff_m2a = icmp slt i32 %ff_fs, 0
  %ff_m2b = icmp sgt i32 %ff_fs, -100
  %ff_m2 = and i1 %ff_m2a, %ff_m2b
  %ff_m = and i1 %ff_m1, %ff_m2
  br i1 %ff_m, label %k_ff_chk, label %k_ff_n
k_ff_chk:
  %ff_neg = sub i32 0, %ff_fs
  %ff_k32 = sub i32 %ff_neg, 1
  %ff_k64 = sext i32 %ff_k32 to i64
  %ff_dp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %ffi
  %ff_dlo = load i64, ptr %ff_dp, align 8
  %ff_dv = add i64 %ff_dlo, %ff_k64
  br i1 %ff_is_dyn, label %k_ff_dyn_add, label %k_ff_stat_chk
k_ff_stat_chk:
  %ff_ge = icmp sge i64 %ff_dv, %ff_lo
  %ff_le = icmp sle i64 %ff_dv, %ff_hi
  %ff_in = and i1 %ff_ge, %ff_le
  br i1 %ff_in, label %k_ff_add, label %k_ff_n
k_ff_dyn_add:
  %ff_nrp_d = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ffi
  %ff_crp_d = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %ffi
  %ff_nr_d = load i64, ptr %ff_nrp_d, align 8
  %ff_cr_d = load i64, ptr %ff_crp_d, align 8
  %ff_rv_d = select i1 %ff_unb, i64 %ff_nr_d, i64 %ff_cr_d
  %r_ff_dv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ff_dv)
  %r_ff_eb = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_ff_dv, i32 %ff_sref_v)
  %r_ff_ba = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ff_sm_v, i64 %r_ff_eb, ptr @.g_t_i32)
  %r_ff_inb = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_ff_ba, i64 %r_ff_z, ptr @.g_t_i32)
  %r_ff_term = call i64 @gm_emit_select(ptr %ctx, i64 %r_ff_inb, i64 %ff_rv_d, i64 %r_ff_z, ptr @.g_t_i32)
  %r_ff_dsum = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_ffa, i64 %r_ff_term, ptr @.g_t_i32)
  br label %k_ff_n
k_ff_add:
  %ff_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ffi
  %ff_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %ffi
  %ff_nr = load i64, ptr %ff_nrp, align 8
  %ff_cr = load i64, ptr %ff_crp, align 8
  %ff_rv = select i1 %ff_unb, i64 %ff_nr, i64 %ff_cr
  %r_ff_sum = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_ffa, i64 %ff_rv, ptr @.g_t_i32)
  br label %k_ff_n
k_ff_n:
  %r_ffa2 = phi i64 [ %r_ffa, %k_ff_s ], [ %r_ffa, %k_ff_stat_chk ], [ %r_ff_sum, %k_ff_add ], [ %r_ff_dsum, %k_ff_dyn_add ]
  %nffi = add i64 %ffi, 1
  br label %k_ff_l
k_ff_done:
  ret i64 %r_ffa
k_seq_lh:
  %p_slac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %slac = load i64, ptr %p_slac, align 8
  %slac1 = icmp eq i64 %slac, 1
  br i1 %slac1, label %k_seq_lh2, label %fail
k_seq_lh2:
  %p_slit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %slit = load ptr, ptr %p_slit, align 8
  %sla0 = load ptr, ptr %slit, align 8
  %slak = load i32, ptr %sla0, align 4
  %sla_pr = icmp eq i32 %slak, 5
  br i1 %sla_pr, label %k_seq_lhu, label %k_seq_lhc
k_seq_lhu:
  %p_sluc = getelementptr inbounds %AstNode, ptr %sla0, i32 0, i32 5
  %sluc = load ptr, ptr %p_sluc, align 8
  br label %k_seq_lhc
k_seq_lhc:
  %slan = phi ptr [ %sla0, %k_seq_lh2 ], [ %sluc, %k_seq_lhu ]
  %sla_un = phi i32 [ %use_next, %k_seq_lh2 ], [ 1, %k_seq_lhu ]
  %slank = load i32, ptr %slan, align 4
  %sla_id = icmp eq i32 %slank, 4
  br i1 %sla_id, label %k_seq_lh3, label %fail
k_seq_lh3:
  %p_slas = getelementptr inbounds %AstNode, ptr %slan, i32 0, i32 1
  %slas0 = load i32, ptr %p_slas, align 4
  ; Check if slas0 is a local tuple variable (Head(s) -> loc_tup_regs[0], Len(s) -> k)
  %sl_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %slas0)
  %sl_hli = icmp sge i32 %sl_li, 0
  br i1 %sl_hli, label %k_seq_lh_lt, label %k_seq_lh3b
k_seq_lh_lt:
  %sl_li64 = sext i32 %sl_li to i64
  %sl_tkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %sl_li64
  %sl_tk32 = load i32, ptr %sl_tkp, align 4
  %sl_ist = icmp ne i32 %sl_tk32, 0
  br i1 %sl_ist, label %k_seq_lh_lt2, label %k_seq_lh3b
k_seq_lh_lt2:
  br i1 %is_len_c, label %k_seq_lt_len, label %k_seq_lt_hd
k_seq_lt_len:
  %sl_tkz = icmp slt i32 %sl_tk32, 0
  %sl_len32 = select i1 %sl_tkz, i32 0, i32 %sl_tk32
  %sl_len64 = sext i32 %sl_len32 to i64
  %r_ltlen = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sl_len64)
  ret i64 %r_ltlen
k_seq_lt_hd:
  %sl_gt0 = icmp sgt i32 %sl_tk32, 0
  br i1 %sl_gt0, label %k_seq_lt_hd2, label %fail
k_seq_lt_hd2:
  %sl_lbase = shl i64 %sl_li64, 2
  %sl_rp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %sl_lbase
  %r_lthd = load i64, ptr %sl_rp, align 8
  ret i64 %r_lthd
k_seq_lh3b:
  %sla_unp = alloca i32, align 4
  store i32 %sla_un, ptr %sla_unp, align 4
  %slas = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %slas0, ptr %sla_unp)
  %sla_une = load i32, ptr %sla_unp, align 4
  %sl_want_fld = select i1 %is_len_c, i32 -100, i32 -1
  %sl_slot = call i32 @gm_find_slot(ptr %ctx, i32 %slas, i32 %sl_want_fld)
  %sl_ok = icmp sge i32 %sl_slot, 0
  br i1 %sl_ok, label %k_seq_lh4, label %fail
k_seq_lh4:
  %sl_s64 = sext i32 %sl_slot to i64
  %p_slem = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %slem = load i32, ptr %p_slem, align 4
  %sl_im = icmp eq i32 %slem, 0
  %sl_unb = icmp ne i32 %sla_une, 0
  %sl_usen = or i1 %sl_unb, %sl_im
  %sl_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sl_s64
  %sl_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sl_s64
  %sl_nr = load i64, ptr %sl_nrp, align 8
  %sl_cr = load i64, ptr %sl_crp, align 8
  %sl_rv = select i1 %sl_usen, i64 %sl_nr, i64 %sl_cr
  ret i64 %sl_rv
k_card:
  %p_cac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cac = load i64, ptr %p_cac, align 8
  %cac_1 = icmp eq i64 %cac, 1
  br i1 %cac_1, label %k_card2, label %fail
k_card2:
  %p_cait = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cait = load ptr, ptr %p_cait, align 8
  %carg0 = load ptr, ptr %cait, align 8
  ; Fast-path Cardinality(DOMAIN x) for bounded sequences, records, state functions, and function/record literals
  %cd_k0 = load i32, ptr %carg0, align 4
  %cd_is_un = icmp eq i32 %cd_k0, 10
  br i1 %cd_is_un, label %k_card_chk_dom, label %k_card_set
k_card_chk_dom:
  %cd_puo = getelementptr inbounds %AstNode, ptr %carg0, i32 0, i32 1
  %cd_uo = load i32, ptr %cd_puo, align 4
  %cd_is_dom = icmp eq i32 %cd_uo, 5
  br i1 %cd_is_dom, label %k_card_dom, label %k_card_set
k_card_dom:
  %cd_px = getelementptr inbounds %AstNode, ptr %carg0, i32 0, i32 5
  %cd_x0 = load ptr, ptr %cd_px, align 8
  %cd_xnn = icmp ne ptr %cd_x0, null
  br i1 %cd_xnn, label %k_card_dom2, label %k_card_set
k_card_dom2:
  %cd_xk = load i32, ptr %cd_x0, align 4
  %cd_x_rec = icmp eq i32 %cd_xk, 30
  br i1 %cd_x_rec, label %k_card_dom_reclit, label %k_card_dom_chkfd
k_card_dom_reclit:
  %cd_prcn = getelementptr inbounds %AstNode, ptr %cd_x0, i32 0, i32 9
  %cd_rcn = load i64, ptr %cd_prcn, align 8
  %r_cd_rl = call i64 @gm_emit_const_i32(ptr %ctx, i64 %cd_rcn)
  ret i64 %r_cd_rl
k_card_dom_chkfd:
  %cd_x_fd = icmp eq i32 %cd_xk, 34
  br i1 %cd_x_fd, label %k_card_dom_fdlit, label %k_card_dom_chkid
k_card_dom_fdlit:
  %cd_pfit = getelementptr inbounds %AstNode, ptr %cd_x0, i32 0, i32 8
  %cd_fit = load ptr, ptr %cd_pfit, align 8
  %cd_fb0 = load ptr, ptr %cd_fit, align 8
  %cd_pfbd = getelementptr inbounds %AstNode, ptr %cd_fb0, i32 0, i32 5
  %cd_fbd = load ptr, ptr %cd_pfbd, align 8
  %cd_flo_p = alloca i64, align 8
  %cd_fhi_p = alloca i64, align 8
  %cd_fok = call i32 @gm_resolve_dom(ptr %ctx, ptr %cd_fbd, ptr %cd_flo_p, ptr %cd_fhi_p, i32 0)
  %cd_fokb = icmp ne i32 %cd_fok, 0
  br i1 %cd_fokb, label %k_card_dom_fdok, label %k_card_set
k_card_dom_fdok:
  %cd_flo = load i64, ptr %cd_flo_p, align 8
  %cd_fhi = load i64, ptr %cd_fhi_p, align 8
  %cd_fdiff = sub i64 %cd_fhi, %cd_flo
  %cd_flen = add i64 %cd_fdiff, 1
  %r_cd_fl = call i64 @gm_emit_const_i32(ptr %ctx, i64 %cd_flen)
  ret i64 %r_cd_fl
k_card_dom_chkid:
  %cd_x_pr = icmp eq i32 %cd_xk, 5
  br i1 %cd_x_pr, label %k_card_dom_unw, label %k_card_dom_id
k_card_dom_unw:
  %cd_puc = getelementptr inbounds %AstNode, ptr %cd_x0, i32 0, i32 5
  %cd_uc = load ptr, ptr %cd_puc, align 8
  br label %k_card_dom_id
k_card_dom_id:
  %cd_xn = phi ptr [ %cd_x0, %k_card_dom_chkid ], [ %cd_uc, %k_card_dom_unw ]
  %cd_xun = phi i32 [ %use_next, %k_card_dom_chkid ], [ 1, %k_card_dom_unw ]
  %cd_xnk = load i32, ptr %cd_xn, align 4
  %cd_xid = icmp eq i32 %cd_xnk, 4
  br i1 %cd_xid, label %k_card_dom_sym, label %k_card_set
k_card_dom_sym:
  %cd_pxs = getelementptr inbounds %AstNode, ptr %cd_xn, i32 0, i32 1
  %cd_xs0 = load i32, ptr %cd_pxs, align 4
  %cd_unp = alloca i32, align 4
  store i32 %cd_xun, ptr %cd_unp, align 4
  %cd_xs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %cd_xs0, ptr %cd_unp)
  %cd_une = load i32, ptr %cd_unp, align 4
  ; 1. Bounded sequence -> return q.len
  %cd_seq_sl = call i32 @gm_find_slot(ptr %ctx, i32 %cd_xs, i32 -100)
  %cd_is_seq = icmp sge i32 %cd_seq_sl, 0
  br i1 %cd_is_seq, label %k_card_dom_seq, label %k_card_dom_cnt
k_card_dom_seq:
  %cd_ss64 = sext i32 %cd_seq_sl to i64
  %cd_pem = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %cd_em = load i32, ptr %cd_pem, align 4
  %cd_im = icmp eq i32 %cd_em, 0
  %cd_unb = icmp ne i32 %cd_une, 0
  %cd_usen = or i1 %cd_unb, %cd_im
  %cd_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %cd_ss64
  %cd_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %cd_ss64
  %cd_nr = load i64, ptr %cd_nrp, align 8
  %cd_cr = load i64, ptr %cd_crp, align 8
  %cd_sv = select i1 %cd_usen, i64 %cd_nr, i64 %cd_cr
  ret i64 %cd_sv
k_card_dom_cnt:
  ; 2. Fixed-domain state function or flat record -> count non-zero fld_sym slots of cd_xs
  %cd_pnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %cd_nv = load i32, ptr %cd_pnv, align 4
  %cd_nv64 = sext i32 %cd_nv to i64
  br label %k_card_dom_cl
k_card_dom_cl:
  %cdi = phi i64 [ 0, %k_card_dom_cnt ], [ %ncdi, %k_card_dom_cn ]
  %cdc = phi i64 [ 0, %k_card_dom_cnt ], [ %ncdc, %k_card_dom_cn ]
  %cdd = icmp sge i64 %cdi, %cd_nv64
  br i1 %cdd, label %k_card_dom_cd, label %k_card_dom_cs
k_card_dom_cs:
  %cd_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %cdi
  %cd_vs = load i32, ptr %cd_vp, align 4
  %cd_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %cdi
  %cd_fs = load i32, ptr %cd_fp, align 4
  %cd_m1 = icmp eq i32 %cd_vs, %cd_xs
  %cd_m2 = icmp ne i32 %cd_fs, 0
  %cd_m = and i1 %cd_m1, %cd_m2
  %cdc1 = add i64 %cdc, 1
  %ncdc = select i1 %cd_m, i64 %cdc1, i64 %cdc
  br label %k_card_dom_cn
k_card_dom_cn:
  %ncdi = add i64 %cdi, 1
  br label %k_card_dom_cl
k_card_dom_cd:
  %cd_has = icmp sgt i64 %cdc, 0
  br i1 %cd_has, label %k_card_dom_ret, label %k_card_set
k_card_dom_ret:
  %r_cd_cnt = call i64 @gm_emit_const_i32(ptr %ctx, i64 %cdc)
  ret i64 %r_cd_cnt
k_card_set:
  %cd_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %carg0, i32 0)
  %cd_tmp = icmp slt i32 %cd_ref0, 0
  br i1 %cd_tmp, label %k_card_tmp, label %k_card_m
k_card_tmp:
  %cd_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %cd_tcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %carg0, i32 128, i32 0)
  br label %k_card_m
k_card_m:
  %cd_ref = phi i32 [ %cd_ref0, %k_card_set ], [ 128, %k_card_tmp ]
  %r_cdm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %carg0, i32 %use_next, i32 %cd_ref)
  %ok_cdm = icmp sge i64 %r_cdm, 0
  br i1 %ok_cdm, label %k_card_pop, label %fail
k_card_pop:
  %r_pop = call i64 @gm_emit_popcount_i32(ptr %ctx, i64 %r_cdm)
  ret i64 %r_pop
k_call_user:
  %cb_p = alloca ptr, align 8
  %onl_p = alloca i32, align 4
  %br_c = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 %use_next, ptr %cb_p, ptr %onl_p)
  %ok_bc = icmp eq i32 %br_c, 0
  br i1 %ok_bc, label %k_call_go, label %fail
k_call_go:
  %cb = load ptr, ptr %cb_p, align 8
  %onl = load i32, ptr %onl_p, align 4
  %cd_u0 = load i32, ptr @g_gpu_call_depth, align 4
  %cd_u1 = add i32 %cd_u0, 1
  store i32 %cd_u1, ptr @g_gpu_call_depth, align 4
  %rc_res = call i64 @gm_emit_i32(ptr %ctx, ptr %cb, i32 %use_next)
  store i32 %cd_u0, ptr @g_gpu_call_depth, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %onl)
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
  ; Check for tuple destructuring pattern <<v1, ..., vk>> \in D (flags & 8)
  %p_bfl = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 3
  %bfl = load i32, ptr %p_bfl, align 4
  %bfl_t = and i32 %bfl, 8
  %is_tpat = icmp ne i32 %bfl_t, 0
  br i1 %is_tpat, label %q_tpat, label %do_bound_reg
q_tpat:
  %tp_pc = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 9
  %tp_c = load i64, ptr %tp_pc, align 8
  %tp_pi = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 8
  %tp_i = load ptr, ptr %tp_pi, align 8
  %tp_pdom = getelementptr inbounds %AstNode, ptr %bn, i32 0, i32 5
  %tp_dom = load ptr, ptr %tp_pdom, align 8
  %tp_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %tp_dom, i32 0)
  %tp_ist = icmp slt i32 %tp_ref0, 0
  br i1 %tp_ist, label %q_tpat_pop, label %q_tpat_m
q_tpat_pop:
  %tp_cp0 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %tp_cp0, align 4
  %tp_tk0 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %tp_tk0, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %tp_dom, i32 128, i32 0)
  br label %q_tpat_m
q_tpat_m:
  %tp_ref = phi i32 [ %tp_ref0, %q_tpat ], [ 128, %q_tpat_pop ]
  %r_tpm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %tp_dom, i32 %use_next, i32 %tp_ref)
  %tp_mok = icmp sge i64 %r_tpm, 0
  br i1 %tp_mok, label %q_tpat_chk, label %fail
q_tpat_chk:
  %tp_r64 = sext i32 %tp_ref to i64
  %tp_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %tp_r64
  %tp_cnt32 = load i32, ptr %tp_cp, align 4
  %tp_cnt = sext i32 %tp_cnt32 to i64
  %tp_tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %tp_r64
  %tp_tk32 = load i32, ptr %tp_tkp, align 4
  %tp_tk = sext i32 %tp_tk32 to i64
  %tp_kok = icmp eq i64 %tp_tk, %tp_c
  %tp_p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %tp_nl = load i32, ptr %tp_p_nl, align 4
  %tp_nl64 = sext i32 %tp_nl to i64
  %tp_tot_nl = add i64 %tp_nl64, %tp_c
  %tp_fits = icmp sle i64 %tp_tot_nl, 32
  %tp_go = and i1 %tp_kok, %tp_fits
  br i1 %tp_go, label %q_tpat_init, label %fail
q_tpat_init:
  %tp_tv_sav = alloca [64 x i64], align 8
  %tp_base = shl i64 %tp_r64, 4
  %tp_tv_b0 = shl i64 %tp_base, 2
  %tp_tv_src = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %tp_tv_b0
  call ptr @rt_memcpy(ptr %tp_tv_sav, ptr %tp_tv_src, i64 512)
  %tp_fa = icmp ne i32 %is_forall, 0
  %tp_idv = select i1 %tp_fa, i64 1, i64 0
  %r_tp_acc0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 %tp_idv)
  %r_tp_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %tp_nb = add i64 %bidx, 1
  %tp_nl_new = trunc i64 %tp_tot_nl to i32
  br label %q_tpat_l
q_tpat_l:
  %tpi = phi i64 [ 0, %q_tpat_init ], [ %ntpi, %q_tpat_n ]
  %r_tp_acc = phi i64 [ %r_tp_acc0, %q_tpat_init ], [ %r_tp_acc2, %q_tpat_n ]
  %tpd = icmp sge i64 %tpi, %tp_cnt
  br i1 %tpd, label %q_tpat_done, label %q_tpat_s
q_tpat_s:
  %tp_tb = shl i64 %tpi, 2
  br label %q_tpat_bl
q_tpat_bl:
  %tpk = phi i64 [ 0, %q_tpat_s ], [ %ntpk, %q_tpat_bs ]
  %tpkd = icmp sge i64 %tpk, %tp_c
  br i1 %tpkd, label %q_tpat_eval, label %q_tpat_bs
q_tpat_bs:
  %tp_sp = getelementptr inbounds i32, ptr %tp_i, i64 %tpk
  %tp_vs = load i32, ptr %tp_sp, align 4
  %tp_vi = add i64 %tp_tb, %tpk
  %tp_vp = getelementptr inbounds [64 x i64], ptr %tp_tv_sav, i64 0, i64 %tp_vi
  %tp_vv = load i64, ptr %tp_vp, align 8
  %r_tp_vv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %tp_vv)
  %tp_lsl = add i64 %tp_nl64, %tpk
  %tp_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %tp_lsl
  %tp_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %tp_lsl
  store i32 %tp_vs, ptr %tp_lsp, align 4
  store i64 %r_tp_vv, ptr %tp_lrp, align 8
  %ntpk = add i64 %tpk, 1
  br label %q_tpat_bl
q_tpat_eval:
  store i32 %tp_nl_new, ptr %tp_p_nl, align 4
  %r_tp_sub = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %tp_nb, i64 0, i64 %bcnt, ptr %body, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %tp_nl)
  %tp_sok = icmp sge i64 %r_tp_sub, 0
  br i1 %tp_sok, label %q_tpat_comb, label %fail
q_tpat_comb:
  %tp_bit = shl i64 1, %tpi
  %r_tp_bit = call i64 @gm_emit_const_i32(ptr %ctx, i64 %tp_bit)
  %r_tp_and = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_tpm, i64 %r_tp_bit, ptr @.g_t_i32)
  %r_tp_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_tp_and, i64 %r_tp_z, ptr @.g_t_i32)
  %r_tp_eff = call i64 @gm_emit_select(ptr %ctx, i64 %r_tp_in, i64 %r_tp_sub, i64 %r_tp_acc0, ptr @.g_t_i1)
  %tp_cop = select i1 %tp_fa, ptr @.g_op_and, ptr @.g_op_or
  %r_tp_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr %tp_cop, i64 %r_tp_acc, i64 %r_tp_eff, ptr @.g_t_i1)
  br label %q_tpat_n
q_tpat_n:
  %ntpi = add i64 %tpi, 1
  br label %q_tpat_l
q_tpat_done:
  ret i64 %r_tp_acc
do_bound_reg:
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
  br i1 %dok_b, label %chk_card, label %q_set_dom
q_set_dom:
  ; Check ConstSetOfSets (\E / \A Q \in Quorum : P(Q)) then SUBSET S
  %qs_nl_p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %qs_nl = load i32, ptr %qs_nl_p, align 4
  %qs_nl_ok = icmp slt i32 %qs_nl, 32
  br i1 %qs_nl_ok, label %q_chk_sos, label %fail
q_chk_sos:
  %q_sos = call ptr @gm_resolve_const_sos(ptr %ctx, ptr %dom)
  %q_hsos = icmp ne ptr %q_sos, null
  br i1 %q_hsos, label %q_sos_go, label %q_chk_subset
q_sos_go:
  %p_qsi = getelementptr inbounds %AstNode, ptr %q_sos, i32 0, i32 8
  %qsos_it = load ptr, ptr %p_qsi, align 8
  %p_qsc = getelementptr inbounds %AstNode, ptr %q_sos, i32 0, i32 9
  %qsc = load i64, ptr %p_qsc, align 8
  %qs_fa_b = icmp ne i32 %is_forall, 0
  %qs_init_v = select i1 %qs_fa_b, i64 1, i64 0
  %r_qs_acc0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 %qs_init_v)
  %qs_op = select i1 %qs_fa_b, ptr @.g_op_and, ptr @.g_op_or
  %qsos_nl64 = sext i32 %qs_nl to i64
  %qsos_nl1 = add i32 %qs_nl, 1
  br label %q_sos_l
q_sos_l:
  %qsi_i = phi i64 [ 0, %q_sos_go ], [ %nqsi_i, %q_sos_n ]
  %r_qs_acc = phi i64 [ %r_qs_acc0, %q_sos_go ], [ %r_qs_acc2, %q_sos_n ]
  %qsi_d = icmp sge i64 %qsi_i, %qsc
  br i1 %qsi_d, label %q_sos_done, label %q_sos_s
q_sos_s:
  %qsi_ep = getelementptr inbounds ptr, ptr %qsos_it, i64 %qsi_i
  %qsi_en = load ptr, ptr %qsi_ep, align 8
  %qsi_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %qsos_nl64
  %qsi_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %qsos_nl64
  %qsi_opp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %qsos_nl64
  store i32 %vsym, ptr %qsi_lsp, align 4
  store i64 -1, ptr %qsi_lrp, align 8
  store ptr %qsi_en, ptr %qsi_opp, align 8
  store i32 %qsos_nl1, ptr %qs_nl_p, align 4
  %r_qs_b = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %next_b, i64 %next_v, i64 %bcnt, ptr %body, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %qs_nl)
  %qs_bok = icmp sge i64 %r_qs_b, 0
  br i1 %qs_bok, label %q_sos_n, label %fail
q_sos_n:
  %r_qs_acc2 = call i64 @gm_emit_binop(ptr %ctx, ptr %qs_op, i64 %r_qs_acc, i64 %r_qs_b, ptr @.g_t_i1)
  %nqsi_i = add i64 %qsi_i, 1
  br label %q_sos_l
q_sos_done:
  ret i64 %r_qs_acc
q_chk_subset:
  %qdk = load i32, ptr %dom, align 4
  %qd_un = icmp eq i32 %qdk, 10
  br i1 %qd_un, label %q_chk_sub2, label %q_sd_ref
q_chk_sub2:
  %p_qduo = getelementptr inbounds %AstNode, ptr %dom, i32 0, i32 1
  %qduo = load i32, ptr %p_qduo, align 4
  %qd_sub = icmp eq i32 %qduo, 3
  br i1 %qd_sub, label %q_sub_go, label %q_sd_ref
q_sub_go:
  %p_qsub_s = getelementptr inbounds %AstNode, ptr %dom, i32 0, i32 5
  %qsub_s = load ptr, ptr %p_qsub_s, align 8
  %qsub_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %qsub_s, i32 0)
  %qsub_tmp = icmp slt i32 %qsub_ref0, 0
  br i1 %qsub_tmp, label %q_sub_pop, label %q_sub_m
q_sub_pop:
  %qsub_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %qsub_tcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %qsub_s, i32 128, i32 0)
  br label %q_sub_m
q_sub_m:
  %qsub_ref = phi i32 [ %qsub_ref0, %q_sub_go ], [ 128, %q_sub_pop ]
  %r_qsubm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %qsub_s, i32 %use_next, i32 %qsub_ref)
  %ok_qsubm = icmp sge i64 %r_qsubm, 0
  br i1 %ok_qsubm, label %q_sub_init, label %fail
q_sub_init:
  %qsub_r64 = sext i32 %qsub_ref to i64
  %qsub_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %qsub_r64
  %qsub_cnt32 = load i32, ptr %qsub_cp, align 4
  %qsub_cnt = sext i32 %qsub_cnt32 to i64
  %qsub_ok = icmp sle i64 %qsub_cnt, 4
  br i1 %qsub_ok, label %q_sub_l0, label %fail
q_sub_l0:
  %qsub_n = shl i64 1, %qsub_cnt
  %qsub_is_fa = icmp ne i32 %is_forall, 0
  %qsub_ib = select i1 %qsub_is_fa, i64 1, i64 0
  %r_qsuba0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 %qsub_ib)
  %r_qsubt1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %qsub_nl64 = sext i32 %qs_nl to i64
  %qsub_nl1 = add i32 %qs_nl, 1
  br label %q_sub_l
q_sub_l:
  %qmi = phi i64 [ 0, %q_sub_l0 ], [ %nqmi, %q_sub_n ]
  %qmacc = phi i64 [ %r_qsuba0, %q_sub_l0 ], [ %qmacc2, %q_sub_n ]
  %qmd = icmp sge i64 %qmi, %qsub_n
  br i1 %qmd, label %q_sub_ret, label %q_sub_s
q_sub_s:
  %r_qmv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qmi)
  %qm_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %qsub_nl64
  store i32 %vsym, ptr %qm_lsp, align 4
  %qm_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %qsub_nl64
  store i64 %r_qmv, ptr %qm_lrp, align 8
  %qm_lss = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %qsub_nl64
  store i32 %qsub_ref, ptr %qm_lss, align 4
  store i32 %qsub_nl1, ptr %qs_nl_p, align 4
  %r_qmsub = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %next_b, i64 %next_v, i64 %bcnt, ptr %body, i32 %use_next)
  store i32 -1, ptr %qm_lss, align 4
  store i32 %qs_nl, ptr %qs_nl_p, align 4
  %ok_qmsub = icmp sge i64 %r_qmsub, 0
  br i1 %ok_qmsub, label %q_sub_comb, label %fail
q_sub_comb:
  %r_qmand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_qmv, i64 %r_qsubm, ptr @.g_t_i32)
  %r_qmin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_qmand, i64 %r_qmv, ptr @.g_t_i32)
  br i1 %qsub_is_fa, label %q_sub_fa, label %q_sub_ex
q_sub_fa:
  %r_qmnin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_qmin, i64 %r_qsubt1, ptr @.g_t_i1)
  %r_qmimp = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_qmnin, i64 %r_qmsub, ptr @.g_t_i1)
  %r_qmfa = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %qmacc, i64 %r_qmimp, ptr @.g_t_i1)
  br label %q_sub_n
q_sub_ex:
  %r_qmboth = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_qmin, i64 %r_qmsub, ptr @.g_t_i1)
  %r_qmex = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %qmacc, i64 %r_qmboth, ptr @.g_t_i1)
  br label %q_sub_n
q_sub_n:
  %qmacc2 = phi i64 [ %r_qmfa, %q_sub_fa ], [ %r_qmex, %q_sub_ex ]
  %nqmi = add i64 %qmi, 1
  br label %q_sub_l
q_sub_ret:
  ret i64 %qmacc

q_sd_ref:
  ; First check for dynamic lo..hi range (e.g. \E j \in 0..tpos : P(j))
  %qdd_k = load i32, ptr %dom, align 4
  %qdd_isb = icmp eq i32 %qdd_k, 11
  br i1 %qdd_isb, label %q_chk_dyndd, label %q_sd_ref2
q_chk_dyndd:
  %p_qddbo = getelementptr inbounds %AstNode, ptr %dom, i32 0, i32 1
  %qddbo = load i32, ptr %p_qddbo, align 4
  %qdd_is17 = icmp eq i32 %qddbo, 17
  br i1 %qdd_is17, label %q_dyndd, label %q_sd_ref2
q_dyndd:
  %p_qddl = getelementptr inbounds %AstNode, ptr %dom, i32 0, i32 5
  %qddl = load ptr, ptr %p_qddl, align 8
  %p_qddh = getelementptr inbounds %AstNode, ptr %dom, i32 0, i32 6
  %qddh = load ptr, ptr %p_qddh, align 8
  %r_qddl = call i64 @gm_emit_i32(ptr %ctx, ptr %qddl, i32 %use_next)
  %r_qddh = call i64 @gm_emit_i32(ptr %ctx, ptr %qddh, i32 %use_next)
  %qdd_ok1 = icmp sge i64 %r_qddl, 0
  %qdd_ok2 = icmp sge i64 %r_qddh, 0
  %qdd_ok = and i1 %qdd_ok1, %qdd_ok2
  br i1 %qdd_ok, label %q_dyndd_emit, label %fail
q_dyndd_emit:
  %qdd_is_fa = icmp ne i32 %is_forall, 0
  %qdd_initv = select i1 %qdd_is_fa, i64 1, i64 0
  %r_qdd_c0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_qdd_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_qdd_init = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qdd_initv)
  %r_qdd_h1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_qddh, i64 %r_qdd_c1, ptr @.g_t_i32)
  %r_qdd_lx = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_qddl)
  %r_qdd_hx = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_qdd_h1)
  %r_qdd_has = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_qdd_lx, i64 %r_qdd_hx, ptr @.g_t_idx)
  %r_qdd_if = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_qdd_if)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_qdd_has)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_qdd_stx = call i64 @gm_emit_const_idx(ptr %ctx, i64 1)
  %r_qdd_fr = call i64 @gm_new_reg(ptr %ctx)
  %r_qdd_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_qdd_ac = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_qdd_fr)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for1)
  call void @gm_put_i64(ptr %ctx, i64 %r_qdd_iv)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_lx)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for3)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_hx)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for4)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_stx)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for5)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_ac)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_init)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for6)
  %r_qdd_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_qdd_iv)
  %qdd_nl64 = sext i32 %qs_nl to i64
  %qdd_nl1 = add i32 %qs_nl, 1
  %qdd_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %qdd_nl64
  %qdd_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %qdd_nl64
  store i32 %vsym, ptr %qdd_lsp, align 4
  store i64 %r_qdd_iv32, ptr %qdd_lrp, align 8
  store i32 %qdd_nl1, ptr %qs_nl_p, align 4
  %r_qdd_sub = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %next_b, i64 %next_v, i64 %bcnt, ptr %body, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %qs_nl)
  %qdd_sok = icmp sge i64 %r_qdd_sub, 0
  br i1 %qdd_sok, label %q_dyndd_fin, label %fail
q_dyndd_fin:
  %r_qdd_b32 = call i64 @gm_emit_select(ptr %ctx, i64 %r_qdd_sub, i64 %r_qdd_c1, i64 %r_qdd_c0, ptr @.g_t_i32)
  %qdd_op = select i1 %qdd_is_fa, ptr @.g_op_and, ptr @.g_op_or
  %r_qdd_nac = call i64 @gm_emit_binop(ptr %ctx, ptr %qdd_op, i64 %r_qdd_ac, i64 %r_qdd_b32, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_nac)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_fr)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_qdd_init)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  %r_qdd_res = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_qdd_if, i64 %r_qdd_c0, ptr @.g_t_i32)
  ret i64 %r_qdd_res
q_sd_ref2:
  %qs_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %dom, i32 0)
  %qs_tmp = icmp slt i32 %qs_ref0, 0
  br i1 %qs_tmp, label %q_sd_pop, label %q_sd_m
q_sd_pop:
  %qs_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %qs_tcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %dom, i32 128, i32 0)
  br label %q_sd_m
q_sd_m:
  %qs_ref = phi i32 [ %qs_ref0, %q_sd_ref2 ], [ 128, %q_sd_pop ]
  %r_qsm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %dom, i32 %use_next, i32 %qs_ref)
  %ok_qsm = icmp sge i64 %r_qsm, 0
  br i1 %ok_qsm, label %q_sd_init, label %fail
q_sd_init:
  %qs_r64 = sext i32 %qs_ref to i64
  %qs_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %qs_r64
  %qs_cnt32 = load i32, ptr %qs_cp, align 4
  %qs_cnt = sext i32 %qs_cnt32 to i64
  %qs_tkp0 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %qs_r64
  %qs_tk32 = load i32, ptr %qs_tkp0, align 4
  %qs_base = shl i64 %qs_r64, 4
  ; Snapshot slot elements & tuple values on stack so nested set ops in body cannot clobber temp slot 128
  %qs_el_sav = alloca [16 x i64], align 8
  %qs_tv_sav = alloca [64 x i64], align 8
  %qs_el_src = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %qs_base
  call ptr @rt_memcpy(ptr %qs_el_sav, ptr %qs_el_src, i64 128)
  %qs_tv_b0 = shl i64 %qs_base, 2
  %qs_tv_src = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %qs_tv_b0
  call ptr @rt_memcpy(ptr %qs_tv_sav, ptr %qs_tv_src, i64 512)
  %qs_is_fa = icmp ne i32 %is_forall, 0
  %qs_ib = select i1 %qs_is_fa, i64 1, i64 0
  %r_qsa0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 %qs_ib)
  %r_qsz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_qst1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %qs_nl64 = sext i32 %qs_nl to i64
  %qs_nl1 = add i32 %qs_nl, 1
  br label %q_sd_l
q_sd_l:
  %qsi = phi i64 [ 0, %q_sd_init ], [ %nqsi, %q_sd_n ]
  %qsacc = phi i64 [ %r_qsa0, %q_sd_init ], [ %qsacc2, %q_sd_n ]
  %qsd = icmp sge i64 %qsi, %qs_cnt
  br i1 %qsd, label %q_sd_ret, label %q_sd_s
q_sd_s:
  %qs_istup = icmp sgt i32 %qs_tk32, 0
  br i1 %qs_istup, label %q_sd_bind_tup, label %q_sd_bind_sc
q_sd_bind_tup:
  %qs_tk = sext i32 %qs_tk32 to i64
  %qs_tbase = shl i64 %qsi, 2
  %qs_lbase = shl i64 %qs_nl64, 2
  %qs_ltkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %qs_nl64
  store i32 %qs_tk32, ptr %qs_ltkp, align 4
  br label %q_sd_tl
q_sd_tl:
  %qtc = phi i64 [ 0, %q_sd_bind_tup ], [ %nqtc, %q_sd_ts ]
  %qtd = icmp sge i64 %qtc, %qs_tk
  br i1 %qtd, label %q_sd_tfin, label %q_sd_ts
q_sd_ts:
  %qti = add i64 %qs_tbase, %qtc
  %qtvp = getelementptr inbounds [64 x i64], ptr %qs_tv_sav, i64 0, i64 %qti
  %qtv = load i64, ptr %qtvp, align 8
  %r_qtv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qtv)
  %qli = add i64 %qs_lbase, %qtc
  %qlp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %qli
  store i64 %r_qtv, ptr %qlp, align 8
  %nqtc = add i64 %qtc, 1
  br label %q_sd_tl
q_sd_tfin:
  %r_qtz = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qsi)
  br label %q_sd_run
q_sd_bind_sc:
  %qs_ep = getelementptr inbounds [16 x i64], ptr %qs_el_sav, i64 0, i64 %qsi
  %qs_ev = load i64, ptr %qs_ep, align 8
  %r_qsev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qs_ev)
  br label %q_sd_run
q_sd_run:
  %r_qs_bind = phi i64 [ %r_qtz, %q_sd_tfin ], [ %r_qsev, %q_sd_bind_sc ]
  %qs_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %qs_nl64
  store i32 %vsym, ptr %qs_lsp, align 4
  %qs_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %qs_nl64
  store i64 %r_qs_bind, ptr %qs_lrp, align 8
  store i32 %qs_nl1, ptr %qs_nl_p, align 4
  %r_qsub = call i64 @gm_emit_quant_i1(ptr %ctx, i32 %is_forall, ptr %bounds, i64 %next_b, i64 %next_v, i64 %bcnt, ptr %body, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %qs_nl)
  %ok_qsub = icmp sge i64 %r_qsub, 0
  br i1 %ok_qsub, label %q_sd_comb, label %fail
q_sd_comb:
  %qs_bit = shl i64 1, %qsi
  %r_qsbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %qs_bit)
  %r_qsand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_qsm, i64 %r_qsbv, ptr @.g_t_i32)
  %r_qsin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_qsand, i64 %r_qsz, ptr @.g_t_i32)
  br i1 %qs_is_fa, label %q_sd_fa, label %q_sd_ex
q_sd_fa:
  %r_qsnin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_qsin, i64 %r_qst1, ptr @.g_t_i1)
  %r_qsimp = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_qsnin, i64 %r_qsub, ptr @.g_t_i1)
  %r_qsfa = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %qsacc, i64 %r_qsimp, ptr @.g_t_i1)
  br label %q_sd_n
q_sd_ex:
  %r_qsboth = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_qsin, i64 %r_qsub, ptr @.g_t_i1)
  %r_qsex = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %qsacc, i64 %r_qsboth, ptr @.g_t_i1)
  br label %q_sd_n
q_sd_n:
  %qsacc2 = phi i64 [ %r_qsfa, %q_sd_fa ], [ %r_qsex, %q_sd_ex ]
  %nqsi = add i64 %qsi, 1
  br label %q_sd_l
q_sd_ret:
  ret i64 %qsacc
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
  %nl_ok = icmp slt i32 %nl, 32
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
  %vs0 = load i32, ptr %p_vs, align 4
  %fe_vn = alloca i32, align 4
  store i32 %v_un, ptr %fe_vn, align 4
  %vs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %vs0, ptr %fe_vn)
  %v_un_eff = load i32, ptr %fe_vn, align 4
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
  %nl_ok = icmp slt i32 %nl, 32
  br i1 %nl_ok, label %fd_init, label %err
fd_init:
  %v_unb = icmp ne i32 %v_un_eff, 0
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
  %feq_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %i
  %feq_isv = load i32, ptr %feq_isp, align 4
  %feq_isset = icmp ne i32 %feq_isv, 0
  br i1 %feq_isset, label %fd_ev_set, label %fd_ev_sc
fd_ev_set:
  %i32_fe = trunc i64 %i to i32
  %rv_set = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fbody, i32 %use_next, i32 %i32_fe)
  br label %fd_ev_join
fd_ev_sc:
  %rv_sc = call i64 @gm_emit_i32(ptr %ctx, ptr %fbody, i32 %use_next)
  br label %fd_ev_join
fd_ev_join:
  %rv = phi i64 [ %rv_set, %fd_ev_set ], [ %rv_sc, %fd_ev_sc ]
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
  ; Check q = <<>> or <<>> = q (empty sequence comparison)
  %sq_rt = icmp eq i32 %rk, 26
  %sq_lt = icmp eq i32 %lk, 26
  %sq_et = or i1 %sq_rt, %sq_lt
  br i1 %sq_et, label %chk_seq_empty, label %chk_vv2
chk_seq_empty:
  %sq_tn = select i1 %sq_rt, ptr %brn, ptr %bl
  %sq_vn0 = select i1 %sq_rt, ptr %bl, ptr %brn
  %sq_tpcn = getelementptr inbounds %AstNode, ptr %sq_tn, i32 0, i32 9
  %sq_tcn = load i64, ptr %sq_tpcn, align 8
  %sq_tc0 = icmp eq i64 %sq_tcn, 0
  br i1 %sq_tc0, label %chk_seq_e2, label %not_fn
chk_seq_e2:
  %sq_vk = load i32, ptr %sq_vn0, align 4
  %sq_vpr = icmp eq i32 %sq_vk, 5
  br i1 %sq_vpr, label %chk_seq_eu, label %chk_seq_ec
chk_seq_eu:
  %sq_puc = getelementptr inbounds %AstNode, ptr %sq_vn0, i32 0, i32 5
  %sq_uc = load ptr, ptr %sq_puc, align 8
  br label %chk_seq_ec
chk_seq_ec:
  %sq_vn = phi ptr [ %sq_vn0, %chk_seq_e2 ], [ %sq_uc, %chk_seq_eu ]
  %sq_un = phi i32 [ %use_next, %chk_seq_e2 ], [ 1, %chk_seq_eu ]
  %sq_vnk = load i32, ptr %sq_vn, align 4
  %sq_vid = icmp eq i32 %sq_vnk, 4
  br i1 %sq_vid, label %chk_seq_e3, label %not_fn
chk_seq_e3:
  %sq_pvs = getelementptr inbounds %AstNode, ptr %sq_vn, i32 0, i32 1
  %sq_vs0 = load i32, ptr %sq_pvs, align 4
  %sq_unp = alloca i32, align 4
  store i32 %sq_un, ptr %sq_unp, align 4
  %sq_vs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %sq_vs0, ptr %sq_unp)
  %sq_une = load i32, ptr %sq_unp, align 4
  %sq_lsl = call i32 @gm_find_slot(ptr %ctx, i32 %sq_vs, i32 -100)
  %sq_lok = icmp sge i32 %sq_lsl, 0
  br i1 %sq_lok, label %chk_seq_e4, label %not_fn
chk_seq_e4:
  %sq_ls64 = sext i32 %sq_lsl to i64
  %sq_pem = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %sq_em = load i32, ptr %sq_pem, align 4
  %sq_im = icmp eq i32 %sq_em, 0
  %sq_unb = icmp ne i32 %sq_une, 0
  %sq_usen = or i1 %sq_unb, %sq_im
  %sq_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sq_ls64
  %sq_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sq_ls64
  %sq_nr = load i64, ptr %sq_nrp, align 8
  %sq_cr = load i64, ptr %sq_crp, align 8
  %sq_lv = select i1 %sq_usen, i64 %sq_nr, i64 %sq_cr
  %sq_c0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %sq_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %sq_lv, i64 %sq_c0, ptr @.g_t_i32)
  br label %fin_ret
chk_vv2:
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
  %ls0 = load i32, ptr %p_ls, align 4
  %p_rs = getelementptr inbounds %AstNode, ptr %rn, i32 0, i32 1
  %rs0 = load i32, ptr %p_rs, align 4
  %vv_lun_p = alloca i32, align 4
  store i32 %l_un, ptr %vv_lun_p, align 4
  %ls = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %ls0, ptr %vv_lun_p)
  %l_un_eff = load i32, ptr %vv_lun_p, align 4
  %vv_run_p = alloca i32, align 4
  store i32 %r_un, ptr %vv_run_p, align 4
  %rs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %rs0, ptr %vv_run_p)
  %r_un_eff = load i32, ptr %vv_run_p, align 4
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
  %lu_b = icmp ne i32 %l_un_eff, 0
  %ru_b = icmp ne i32 %r_un_eff, 0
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
  %res_eq = phi i64 [ %acc, %fd_done ], [ %vacc, %vv_done ], [ %sq_eq, %chk_seq_e4 ]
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

; Lower ENABLED A into an i1 guard predicate (sound for finite-domain actions)
define internal i64 @gm_emit_enabled_i1(ptr %ctx, ptr %node, i32 %use_next) {
entry:
  %is_n = icmp eq ptr %node, null
  br i1 %is_n, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %as_pred [
    i32 4,  label %en_id
    i32 11, label %en_bin
    i32 12, label %en_and_l
    i32 13, label %en_or_l
    i32 14, label %en_if
    i32 17, label %en_let
    i32 18, label %ret_true
    i32 20, label %en_quant
    i32 40, label %en_call
    i32 45, label %en_stutter
  ]
en_stutter:
  %p_es_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %es_a = load i32, ptr %p_es_a, align 4
  %es_box = icmp eq i32 %es_a, 0
  br i1 %es_box, label %ret_true, label %en_stut_ang
en_stut_ang:
  %p_es_c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %es_c = load ptr, ptr %p_es_c, align 8
  %r_esc = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %es_c, i32 %use_next)
  ret i64 %r_esc
en_id:
  %p_is = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %is = load i32, ptr %p_is, align 4
  %p_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %p_mod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %is)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %en_id2, label %as_pred
en_id2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %en_id3, label %as_pred
en_id3:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %r_ob = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %ob, i32 %use_next)
  ret i64 %r_ob
en_call:
  %en_bdy = alloca ptr, align 8
  %en_onl = alloca i32, align 4
  %en_br = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 %use_next, ptr %en_bdy, ptr %en_onl)
  %en_bok = icmp eq i32 %en_br, 0
  br i1 %en_bok, label %en_call3, label %as_pred
en_call3:
  %cob = load ptr, ptr %en_bdy, align 8
  %r_cob = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %cob, i32 %use_next)
  %en_old = load i32, ptr %en_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %en_old)
  ret i64 %r_cob
en_let:
  %el_onl = alloca i32, align 4
  %el_br = call i32 @gm_bind_let_defs(ptr %ctx, ptr %node, i32 %use_next, ptr %el_onl)
  %el_ok = icmp eq i32 %el_br, 0
  br i1 %el_ok, label %en_let2, label %fail
en_let2:
  %p_elb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %elb = load ptr, ptr %p_elb, align 8
  %r_elb = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %elb, i32 %use_next)
  %el_old = load i32, ptr %el_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %el_old)
  ret i64 %r_elb
en_if:
  %p_ic = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %p_ie = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ic = load ptr, ptr %p_ic, align 8
  %it = load ptr, ptr %p_it, align 8
  %ie = load ptr, ptr %p_ie, align 8
  %r_ic = call i64 @gm_emit_i1(ptr %ctx, ptr %ic, i32 %use_next)
  %r_it = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %it, i32 %use_next)
  %r_ie = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %ie, i32 %use_next)
  %ok_i1 = icmp sge i64 %r_ic, 0
  %ok_i2 = icmp sge i64 %r_it, 0
  %ok_i3 = icmp sge i64 %r_ie, 0
  %ok_i12 = and i1 %ok_i1, %ok_i2
  %ok_i = and i1 %ok_i12, %ok_i3
  br i1 %ok_i, label %en_if2, label %fail
en_if2:
  %r_isel = call i64 @gm_emit_select(ptr %ctx, i64 %r_ic, i64 %r_it, i64 %r_ie, ptr @.g_t_i1)
  ret i64 %r_isel
en_and_l:
  %p_ai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ai = load ptr, ptr %p_ai, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ac = load i64, ptr %p_ac, align 8
  %r_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %eal_l
eal_l:
  %eai = phi i64 [ 0, %en_and_l ], [ %neai, %eal_n ]
  %r_ea = phi i64 [ %r_a0, %en_and_l ], [ %r_ea2, %eal_n ]
  %ead = icmp sge i64 %eai, %ac
  br i1 %ead, label %eal_ret, label %eal_s
eal_s:
  %eap = getelementptr inbounds ptr, ptr %ai, i64 %eai
  %ean = load ptr, ptr %eap, align 8
  %r_eav = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %ean, i32 %use_next)
  %ea_ok = icmp sge i64 %r_eav, 0
  br i1 %ea_ok, label %eal_n, label %fail
eal_n:
  %r_ea2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ea, i64 %r_eav, ptr @.g_t_i1)
  %neai = add i64 %eai, 1
  br label %eal_l
eal_ret:
  ret i64 %r_ea
en_or_l:
  %p_oi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oi = load ptr, ptr %p_oi, align 8
  %p_oc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %oc = load i64, ptr %p_oc, align 8
  %r_o0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %eol_l
eol_l:
  %eoi = phi i64 [ 0, %en_or_l ], [ %neoi, %eol_n ]
  %r_eo = phi i64 [ %r_o0, %en_or_l ], [ %r_eo2, %eol_n ]
  %eod = icmp sge i64 %eoi, %oc
  br i1 %eod, label %eol_ret, label %eol_s
eol_s:
  %eop = getelementptr inbounds ptr, ptr %oi, i64 %eoi
  %eon = load ptr, ptr %eop, align 8
  %r_eov = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %eon, i32 %use_next)
  %eo_ok = icmp sge i64 %r_eov, 0
  br i1 %eo_ok, label %eol_n, label %fail
eol_n:
  %r_eo2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_eo, i64 %r_eov, ptr @.g_t_i1)
  %neoi = add i64 %eoi, 1
  br label %eol_l
eol_ret:
  ret i64 %r_eo
en_bin:
  %p_bo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %p_bo, align 4
  %p_bl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bl = load ptr, ptr %p_bl, align 8
  %p_br = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %brn = load ptr, ptr %p_br, align 8
  %eb_and = icmp eq i32 %bo, 1
  %eb_or  = icmp eq i32 %bo, 2
  %eb_log = or i1 %eb_and, %eb_or
  br i1 %eb_log, label %en_bin_log, label %en_bin_asgn
en_bin_log:
  %r_ebl = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %bl, i32 %use_next)
  %r_ebr = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %brn, i32 %use_next)
  %ok_ebl = icmp sge i64 %r_ebl, 0
  %ok_ebr = icmp sge i64 %r_ebr, 0
  %ok_eb = and i1 %ok_ebl, %ok_ebr
  br i1 %ok_eb, label %en_bin_log2, label %fail
en_bin_log2:
  %eb_op = select i1 %eb_and, ptr @.g_op_and, ptr @.g_op_or
  %r_eb2 = call i64 @gm_emit_binop(ptr %ctx, ptr %eb_op, i64 %r_ebl, i64 %r_ebr, ptr @.g_t_i1)
  ret i64 %r_eb2
en_bin_asgn:
  %eb_eq = icmp eq i32 %bo, 5
  %eb_in = icmp eq i32 %bo, 18
  %eb_ai = or i1 %eb_eq, %eb_in
  br i1 %eb_ai, label %en_bin_pr, label %as_pred
en_bin_pr:
  %eb_lk = load i32, ptr %bl, align 4
  %eb_lpr = icmp eq i32 %eb_lk, 5
  br i1 %eb_lpr, label %ret_true, label %as_pred
en_quant:
  ; \E x \in D : body -> OR over x \in D of ENABLED body
  %p_eqt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %eqt = load i32, ptr %p_eqt, align 4
  %is_ex = icmp eq i32 %eqt, 2
  br i1 %is_ex, label %en_q2, label %as_pred
en_q2:
  %p_eqc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %eqc = load i64, ptr %p_eqc, align 8
  %eq_c1 = icmp eq i64 %eqc, 1
  br i1 %eq_c1, label %en_q3, label %fail
en_q3:
  %p_eqi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %eqi = load ptr, ptr %p_eqi, align 8
  %eqb = load ptr, ptr %eqi, align 8
  %p_eqvc = getelementptr inbounds %AstNode, ptr %eqb, i32 0, i32 9
  %eqvc = load i64, ptr %p_eqvc, align 8
  %eq_mv = icmp sgt i64 %eqvc, 0
  br i1 %eq_mv, label %en_q3_mv, label %en_q3_sv
en_q3_mv:
  %p_eqvi = getelementptr inbounds %AstNode, ptr %eqb, i32 0, i32 8
  %eqvi = load ptr, ptr %p_eqvi, align 8
  %eqs_m = load i32, ptr %eqvi, align 4
  br label %en_q3_go
en_q3_sv:
  %p_eqs = getelementptr inbounds %AstNode, ptr %eqb, i32 0, i32 1
  %eqs_s = load i32, ptr %p_eqs, align 4
  br label %en_q3_go
en_q3_go:
  %eqs = phi i32 [ %eqs_m, %en_q3_mv ], [ %eqs_s, %en_q3_sv ]
  %p_eqd = getelementptr inbounds %AstNode, ptr %eqb, i32 0, i32 5
  %eqd = load ptr, ptr %p_eqd, align 8
  %p_eqbd = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %eqbd = load ptr, ptr %p_eqbd, align 8
  %eq_lo_p = alloca i64, align 8
  %eq_hi_p = alloca i64, align 8
  %eq_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %eqd, ptr %eq_lo_p, ptr %eq_hi_p, i32 0)
  %eq_db = icmp ne i32 %eq_dok, 0
  br i1 %eq_db, label %en_q4, label %fail
en_q4:
  %eq_lo = load i64, ptr %eq_lo_p, align 8
  %eq_hi = load i64, ptr %eq_hi_p, align 8
  %eq_sp0 = sub i64 %eq_hi, %eq_lo
  %eq_sp = add i64 %eq_sp0, 1
  %eq_ok1 = icmp sge i64 %eq_sp, 1
  %eq_ok2 = icmp sle i64 %eq_sp, 32
  %eq_ok = and i1 %eq_ok1, %eq_ok2
  br i1 %eq_ok, label %en_q5, label %fail
en_q5:
  %p_eqnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %eq_onl = load i32, ptr %p_eqnl, align 4
  %eq_fit = icmp slt i32 %eq_onl, 32
  br i1 %eq_fit, label %en_q_init, label %fail
en_q_init:
  %r_eq0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  %eq_nl64 = sext i32 %eq_onl to i64
  %eq_nl1 = add i32 %eq_onl, 1
  br label %en_q_l
en_q_l:
  %eq_v = phi i64 [ %eq_lo, %en_q_init ], [ %eq_nv, %en_q_n ]
  %r_eqa = phi i64 [ %r_eq0, %en_q_init ], [ %r_eqa2, %en_q_n ]
  %eq_d = icmp sgt i64 %eq_v, %eq_hi
  br i1 %eq_d, label %en_q_ret, label %en_q_s
en_q_s:
  %r_eqv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %eq_v)
  %eq_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %eq_nl64
  %eq_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %eq_nl64
  store i32 %eqs, ptr %eq_lsp, align 4
  store i64 %r_eqv, ptr %eq_lrp, align 8
  %eq_hcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %eq_nl64
  %eq_cvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %eq_nl64
  store i32 1, ptr %eq_hcp, align 4
  store i64 %eq_v, ptr %eq_cvp, align 8
  store i32 %eq_nl1, ptr %p_eqnl, align 4
  %r_eqb = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %eqbd, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %eq_onl)
  %eq_bok = icmp sge i64 %r_eqb, 0
  br i1 %eq_bok, label %en_q_n, label %fail
en_q_n:
  %r_eqa2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_eqa, i64 %r_eqb, ptr @.g_t_i1)
  %eq_nv = add i64 %eq_v, 1
  br label %en_q_l
en_q_ret:
  ret i64 %r_eqa
as_pred:
  %r_pr = call i64 @gm_emit_i1(ptr %ctx, ptr %node, i32 %use_next)
  ret i64 %r_pr
ret_true:
  %r_t = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  ret i64 %r_t
fail:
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
    i32 15, label %k_case_i1
    i32 17, label %k_let_i1
    i32 20, label %k_quant
    i32 33, label %k_fapp_b
    i32 36, label %k_fapp_b
    i32 40, label %k_call
    i32 41, label %k_modref_i1
  ]
k_modref_i1:
  %mr1_bp = alloca ptr, align 8
  %mr1_om = alloca ptr, align 8
  %mr1_onl = alloca i32, align 4
  %mr1_rc = call i32 @gm_bind_mod_ref(ptr %ctx, ptr %node, i32 %use_next, ptr %mr1_bp, ptr %mr1_om, ptr %mr1_onl)
  %mr1_ok = icmp eq i32 %mr1_rc, 0
  br i1 %mr1_ok, label %k_modref_i1_2, label %fail
k_modref_i1_2:
  %mr1_b = load ptr, ptr %mr1_bp, align 8
  %r_mr1 = call i64 @gm_emit_i1(ptr %ctx, ptr %mr1_b, i32 %use_next)
  %mr1_omv = load ptr, ptr %mr1_om, align 8
  %p_mr1_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  store ptr %mr1_omv, ptr %p_mr1_m, align 8
  %mr1_old = load i32, ptr %mr1_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %mr1_old)
  ret i64 %r_mr1

k_let_i1:
  %li1_onl = alloca i32, align 4
  %li1_br = call i32 @gm_bind_let_defs(ptr %ctx, ptr %node, i32 %use_next, ptr %li1_onl)
  %li1_ok = icmp eq i32 %li1_br, 0
  br i1 %li1_ok, label %k_let_i1_2, label %fail
k_let_i1_2:
  %p_li1b = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %li1b = load ptr, ptr %p_li1b, align 8
  %r_li1 = call i64 @gm_emit_i1(ptr %ctx, ptr %li1b, i32 %use_next)
  %li1_old = load i32, ptr %li1_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %li1_old)
  ret i64 %r_li1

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
  br i1 %is_not, label %do_not, label %chk_en_u
chk_en_u:
  %is_en_u = icmp eq i32 %uo, 6
  br i1 %is_en_u, label %do_en_u, label %fail
do_en_u:
  %p_enc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %enc = load ptr, ptr %p_enc, align 8
  %r_enu = call i64 @gm_emit_enabled_i1(ptr %ctx, ptr %enc, i32 %use_next)
  ret i64 %r_enu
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
    i32 20, label %bc_subseteq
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
  %seq_l = call i1 @gm_is_set_expr(ptr %ctx, ptr %bl, i32 0)
  %seq_r = call i1 @gm_is_set_expr(ptr %ctx, ptr %brn, i32 0)
  %seq_any = or i1 %seq_l, %seq_r
  br i1 %seq_any, label %bc_set_cmp, label %bc_cmp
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
  %sne_l = call i1 @gm_is_set_expr(ptr %ctx, ptr %bl, i32 0)
  %sne_r = call i1 @gm_is_set_expr(ptr %ctx, ptr %brn, i32 0)
  %sne_any = or i1 %sne_l, %sne_r
  br i1 %sne_any, label %bc_set_cmp, label %bc_cmp
bc_set_cmp:
  %sc_is_ne = phi i1 [ false, %bc_cmp_eq ], [ true, %bc_cmp_ne ]
  %sc_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %bl, i32 0)
  %sc_h0 = icmp sge i32 %sc_ref0, 0
  br i1 %sc_h0, label %bc_sc_chk_u, label %bc_sc_r1
bc_sc_r1:
  %sc_ref1 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %brn, i32 0)
  %sc_h1 = icmp sge i32 %sc_ref1, 0
  br i1 %sc_h1, label %bc_sc_chk_u, label %bc_sc_tmp
bc_sc_chk_u:
  %sc_r_cand = phi i32 [ %sc_ref0, %bc_set_cmp ], [ %sc_ref1, %bc_sc_r1 ]
  %sc_rc64 = sext i32 %sc_r_cand to i64
  %sc_rtkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %sc_rc64
  %sc_rtk = load i32, ptr %sc_rtkp, align 4
  %sc_is_tup = icmp sgt i32 %sc_rtk, 0
  %sc_is_32 = icmp eq i32 %sc_r_cand, 128
  %sc_keep = or i1 %sc_is_tup, %sc_is_32
  br i1 %sc_keep, label %bc_sc_emit, label %bc_sc_merge_u
bc_sc_merge_u:
  ; Build union universe in scratch slot 32 (ref_slot elements + bl + brn) so f[s] = {1} never false-matches {}
  %sc_tcp2 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %sc_tcp2, align 4
  %sc_ttk2 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %sc_ttk2, align 4
  %sc_rcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %sc_rc64
  %sc_rcnt32 = load i32, ptr %sc_rcp, align 4
  %sc_rcnt = sext i32 %sc_rcnt32 to i64
  %sc_rbase = shl i64 %sc_rc64, 4
  br label %bc_sc_cp_l
bc_sc_cp_l:
  %scci = phi i64 [ 0, %bc_sc_merge_u ], [ %nscci, %bc_sc_cp_s ]
  %sccd = icmp sge i64 %scci, %sc_rcnt
  br i1 %sccd, label %bc_sc_cp_done, label %bc_sc_cp_s
bc_sc_cp_s:
  %scc_idx = add i64 %sc_rbase, %scci
  %scc_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %scc_idx
  %scc_ev = load i64, ptr %scc_ep, align 8
  call void @gm_slot_add_elem(i32 128, i64 %scc_ev, i32 0)
  %nscci = add i64 %scci, 1
  br label %bc_sc_cp_l
bc_sc_cp_done:
  call void @gm_collect_const_set_into(ptr %ctx, ptr %bl, i32 128, i32 0)
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 128, i32 0)
  br label %bc_sc_emit
bc_sc_tmp:
  %sc_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %sc_tcp, align 4
  %sc_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %sc_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %bl, i32 128, i32 0)
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 128, i32 0)
  br label %bc_sc_emit
bc_sc_emit:
  %sc_ref = phi i32 [ %sc_r_cand, %bc_sc_chk_u ], [ 128, %bc_sc_cp_done ], [ 128, %bc_sc_tmp ]
  %r_sml = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %sc_ref)
  %ok_sml = icmp sge i64 %r_sml, 0
  br i1 %ok_sml, label %bc_sc_emit2, label %fail
bc_sc_emit2:
  %r_smr = call i64 @gm_emit_set_mask(ptr %ctx, ptr %brn, i32 %use_next, i32 %sc_ref)
  %ok_smr = icmp sge i64 %r_smr, 0
  br i1 %ok_smr, label %bc_sc_do, label %fail
bc_sc_do:
  %sc_op = select i1 %sc_is_ne, ptr @.g_cmp_ne, ptr @.g_cmp_eq
  %r_sc = call i64 @gm_emit_binop(ptr %ctx, ptr %sc_op, i64 %r_sml, i64 %r_smr, ptr @.g_t_i32)
  ret i64 %r_sc

bc_subseteq:
  %ss_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %bl, i32 0)
  %ss_h0 = icmp sge i32 %ss_ref0, 0
  br i1 %ss_h0, label %bc_ss_chk_u, label %bc_ss_r1
bc_ss_r1:
  %ss_ref1 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %brn, i32 0)
  %ss_h1 = icmp sge i32 %ss_ref1, 0
  br i1 %ss_h1, label %bc_ss_chk_u, label %bc_ss_tmp
bc_ss_chk_u:
  %ss_r_cand = phi i32 [ %ss_ref0, %bc_subseteq ], [ %ss_ref1, %bc_ss_r1 ]
  %ss_rc64 = sext i32 %ss_r_cand to i64
  %ss_rtkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %ss_rc64
  %ss_rtk = load i32, ptr %ss_rtkp, align 4
  %ss_is_tup = icmp sgt i32 %ss_rtk, 0
  %ss_is_32 = icmp eq i32 %ss_r_cand, 128
  %ss_keep = or i1 %ss_is_tup, %ss_is_32
  br i1 %ss_keep, label %bc_ss_emit, label %bc_ss_merge_u
bc_ss_merge_u:
  %ss_tcp2 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %ss_tcp2, align 4
  %ss_ttk2 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %ss_ttk2, align 4
  %ss_rcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %ss_rc64
  %ss_rcnt32 = load i32, ptr %ss_rcp, align 4
  %ss_rcnt = sext i32 %ss_rcnt32 to i64
  %ss_rbase = shl i64 %ss_rc64, 4
  br label %bc_ss_cp_l
bc_ss_cp_l:
  %ssci = phi i64 [ 0, %bc_ss_merge_u ], [ %nssci, %bc_ss_cp_s ]
  %sscd = icmp sge i64 %ssci, %ss_rcnt
  br i1 %sscd, label %bc_ss_cp_done, label %bc_ss_cp_s
bc_ss_cp_s:
  %ssc_idx = add i64 %ss_rbase, %ssci
  %ssc_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %ssc_idx
  %ssc_ev = load i64, ptr %ssc_ep, align 8
  call void @gm_slot_add_elem(i32 128, i64 %ssc_ev, i32 0)
  %nssci = add i64 %ssci, 1
  br label %bc_ss_cp_l
bc_ss_cp_done:
  call void @gm_collect_const_set_into(ptr %ctx, ptr %bl, i32 128, i32 0)
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 128, i32 0)
  br label %bc_ss_emit
bc_ss_tmp:
  %ss_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %ss_tcp, align 4
  %ss_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %ss_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %bl, i32 128, i32 0)
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 128, i32 0)
  br label %bc_ss_emit
bc_ss_emit:
  %ss_ref = phi i32 [ %ss_r_cand, %bc_ss_chk_u ], [ 128, %bc_ss_cp_done ], [ 128, %bc_ss_tmp ]
  %r_ssa = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %ss_ref)
  %ok_ssa = icmp sge i64 %r_ssa, 0
  br i1 %ok_ssa, label %bc_ss_emit2, label %fail
bc_ss_emit2:
  %r_ssb = call i64 @gm_emit_set_mask(ptr %ctx, ptr %brn, i32 %use_next, i32 %ss_ref)
  %ok_ssb = icmp sge i64 %r_ssb, 0
  br i1 %ok_ssb, label %bc_ss_do, label %fail
bc_ss_do:
  %r_ssand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ssa, i64 %r_ssb, ptr @.g_t_i32)
  %r_ssres = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_ssand, i64 %r_ssa, ptr @.g_t_i32)
  ret i64 %r_ssres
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
  ; 1b. v \in SUBSET S (e.g. TypeOK): lower as v \subseteq S
  %r_is_un = icmp eq i32 %rk, 10
  br i1 %r_is_un, label %bc_in_sub_chk, label %bc_in_chk_setm
bc_in_sub_chk:
  %p_ruo = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %ruo = load i32, ptr %p_ruo, align 4
  %is_usub = icmp eq i32 %ruo, 3
  br i1 %is_usub, label %bc_in_sub_do, label %bc_in_chk_setm
bc_in_sub_do:
  %p_sub_s = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %sub_s = load ptr, ptr %p_sub_s, align 8
  %sub_ref = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %bl, i32 0)
  %sub_rok = icmp sge i32 %sub_ref, 0
  br i1 %sub_rok, label %bc_in_sub_m, label %fail
bc_in_sub_m:
  %r_suba = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %sub_ref)
  %ok_suba = icmp sge i64 %r_suba, 0
  br i1 %ok_suba, label %bc_in_sub_m2, label %fail
bc_in_sub_m2:
  %r_subb = call i64 @gm_emit_set_mask(ptr %ctx, ptr %sub_s, i32 %use_next, i32 %sub_ref)
  %ok_subb = icmp sge i64 %r_subb, 0
  br i1 %ok_subb, label %bc_in_sub_cmp, label %fail
bc_in_sub_cmp:
  %r_suband = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_suba, i64 %r_subb, ptr @.g_t_i32)
  %r_subok = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_suband, i64 %r_suba, ptr @.g_t_i32)
  br i1 %is_ni_f, label %bc_in_sub_neg, label %bc_in_sub_ret
bc_in_sub_neg:
  %r_t1sub = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nsub = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_subok, i64 %r_t1sub, ptr @.g_t_i1)
  ret i64 %r_nsub
bc_in_sub_ret:
  ret i64 %r_subok

bc_in_chk_setm:
  ; 1c. x \in S where S is a set-valued var, set filter, or \cup/\cap/\ expr (skip lo..hi so large ranges stay fast)
  %r_is_dd_chk = icmp eq i32 %rk, 11
  br i1 %r_is_dd_chk, label %bc_in_chk_dd17, label %bc_in_chk_setm2
bc_in_chk_dd17:
  %p_rbo17 = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %rbo17 = load i32, ptr %p_rbo17, align 4
  %is_dd17 = icmp eq i32 %rbo17, 17
  br i1 %is_dd17, label %bc_in_chk_fs2, label %bc_in_chk_setm2
bc_in_chk_setm2:
  ; Check x \in { expr(p) : p \in ToSet(SelectSeq(q, pred)) } / ToSet(q) / SelectSeq(q, pred)
  %bqm_n0 = load i32, ptr %brn, align 4
  %bqm_id = icmp eq i32 %bqm_n0, 4
  br i1 %bqm_id, label %bc_in_sqm_unw, label %bc_in_sqm_chk
bc_in_sqm_unw:
  %bqm_ps = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %bqm_s = load i32, ptr %bqm_ps, align 4
  %bqm_pm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %bqm_m = load ptr, ptr %bqm_pm, align 8
  %bqm_op = call ptr @module_find_op(ptr %bqm_m, i32 %bqm_s)
  %bqm_hop = icmp ne ptr %bqm_op, null
  br i1 %bqm_hop, label %bc_in_sqm_u2, label %bc_in_sqm_chk
bc_in_sqm_u2:
  %bqm_pnp = getelementptr inbounds %AstNode, ptr %bqm_op, i32 0, i32 9
  %bqm_np = load i64, ptr %bqm_pnp, align 8
  %bqm_np0 = icmp eq i64 %bqm_np, 0
  br i1 %bqm_np0, label %bc_in_sqm_u3, label %bc_in_sqm_chk
bc_in_sqm_u3:
  %bqm_pob = getelementptr inbounds %AstNode, ptr %bqm_op, i32 0, i32 5
  %bqm_ob = load ptr, ptr %bqm_pob, align 8
  %bqm_obnn = icmp ne ptr %bqm_ob, null
  br i1 %bqm_obnn, label %bc_in_sqm_chk, label %bc_in_csos_pre
bc_in_sqm_chk:
  %bqm_sm = phi ptr [ %brn, %bc_in_chk_setm2 ], [ %brn, %bc_in_sqm_unw ], [ %brn, %bc_in_sqm_u2 ], [ %bqm_ob, %bc_in_sqm_u3 ]
  %bqm_k = load i32, ptr %bqm_sm, align 4
  %bqm_is25 = icmp eq i32 %bqm_k, 25
  br i1 %bqm_is25, label %bc_in_sqm2, label %bc_in_csos_pre
bc_in_sqm2:
  %bqm_pc = getelementptr inbounds %AstNode, ptr %bqm_sm, i32 0, i32 9
  %bqm_c = load i64, ptr %bqm_pc, align 8
  %bqm_c1 = icmp eq i64 %bqm_c, 1
  br i1 %bqm_c1, label %bc_in_sqm3, label %bc_in_csos_pre
bc_in_sqm3:
  %bqm_pe = getelementptr inbounds %AstNode, ptr %bqm_sm, i32 0, i32 5
  %bqm_expr = load ptr, ptr %bqm_pe, align 8
  %bqm_pi = getelementptr inbounds %AstNode, ptr %bqm_sm, i32 0, i32 8
  %bqm_bi = load ptr, ptr %bqm_pi, align 8
  %bqm_b0 = load ptr, ptr %bqm_bi, align 8
  %bqm_pbs = getelementptr inbounds %AstNode, ptr %bqm_b0, i32 0, i32 1
  %bqm_bsym = load i32, ptr %bqm_pbs, align 4
  %bqm_pd = getelementptr inbounds %AstNode, ptr %bqm_b0, i32 0, i32 5
  %bqm_d0 = load ptr, ptr %bqm_pd, align 8
  %bqm_d0nn = icmp ne ptr %bqm_d0, null
  br i1 %bqm_d0nn, label %bc_in_sqm_ts, label %bc_in_csos_pre
bc_in_sqm_ts:
  %bqm_d0k = load i32, ptr %bqm_d0, align 4
  %bqm_d0c = icmp eq i32 %bqm_d0k, 40
  br i1 %bqm_d0c, label %bc_in_sqm_ts2, label %bc_in_sqm_ss
bc_in_sqm_ts2:
  %bqm_d0sp = getelementptr inbounds %AstNode, ptr %bqm_d0, i32 0, i32 1
  %bqm_d0s = load i32, ptr %bqm_d0sp, align 4
  %bqm_tss = call i32 @intern_str(ptr @.g_toset_s, i64 5)
  %bqm_ists = icmp eq i32 %bqm_d0s, %bqm_tss
  %bqm_d0cp = getelementptr inbounds %AstNode, ptr %bqm_d0, i32 0, i32 9
  %bqm_d0cnt = load i64, ptr %bqm_d0cp, align 8
  %bqm_d0c1 = icmp eq i64 %bqm_d0cnt, 1
  %bqm_tsok = and i1 %bqm_ists, %bqm_d0c1
  br i1 %bqm_tsok, label %bc_in_sqm_ts3, label %bc_in_sqm_ss
bc_in_sqm_ts3:
  %bqm_d0ip = getelementptr inbounds %AstNode, ptr %bqm_d0, i32 0, i32 8
  %bqm_d0i = load ptr, ptr %bqm_d0ip, align 8
  %bqm_d1 = load ptr, ptr %bqm_d0i, align 8
  br label %bc_in_sqm_ss
bc_in_sqm_ss:
  %bqm_d = phi ptr [ %bqm_d0, %bc_in_sqm_ts ], [ %bqm_d0, %bc_in_sqm_ts2 ], [ %bqm_d1, %bc_in_sqm_ts3 ]
  %bqm_dk = load i32, ptr %bqm_d, align 4
  %bqm_dc = icmp eq i32 %bqm_dk, 40
  br i1 %bqm_dc, label %bc_in_sqm_ss2, label %bc_in_csos_pre
bc_in_sqm_ss2:
  %bqm_dsp = getelementptr inbounds %AstNode, ptr %bqm_d, i32 0, i32 1
  %bqm_ds = load i32, ptr %bqm_dsp, align 4
  %bqm_sss = call i32 @intern_str(ptr @.g_selseq_s, i64 9)
  %bqm_isss = icmp eq i32 %bqm_ds, %bqm_sss
  %bqm_dcp = getelementptr inbounds %AstNode, ptr %bqm_d, i32 0, i32 9
  %bqm_dcnt = load i64, ptr %bqm_dcp, align 8
  %bqm_dc2 = icmp eq i64 %bqm_dcnt, 2
  %bqm_ssok = and i1 %bqm_isss, %bqm_dc2
  br i1 %bqm_ssok, label %bc_in_sqm_ss3, label %bc_in_csos_pre
bc_in_sqm_ss3:
  %bqm_dip = getelementptr inbounds %AstNode, ptr %bqm_d, i32 0, i32 8
  %bqm_di = load ptr, ptr %bqm_dip, align 8
  %bqm_qn = load ptr, ptr %bqm_di, align 8
  %bqm_pp1 = getelementptr inbounds ptr, ptr %bqm_di, i64 1
  %bqm_pn = load ptr, ptr %bqm_pp1, align 8
  %bqm_qk = load i32, ptr %bqm_qn, align 4
  %bqm_pk = load i32, ptr %bqm_pn, align 4
  %bqm_qid = icmp eq i32 %bqm_qk, 4
  %bqm_pid = icmp eq i32 %bqm_pk, 4
  %bqm_qpid = and i1 %bqm_qid, %bqm_pid
  br i1 %bqm_qpid, label %bc_in_sqm_go, label %bc_in_csos_pre
bc_in_sqm_go:
  %bqm_qsp = getelementptr inbounds %AstNode, ptr %bqm_qn, i32 0, i32 1
  %bqm_qsym = load i32, ptr %bqm_qsp, align 4
  %bqm_lsl = call i32 @gm_find_slot(ptr %ctx, i32 %bqm_qsym, i32 -100)
  %bqm_hlsl = icmp sge i32 %bqm_lsl, 0
  %bqm_psp = getelementptr inbounds %AstNode, ptr %bqm_pn, i32 0, i32 1
  %bqm_psym = load i32, ptr %bqm_psp, align 4
  %bqm_pm2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %bqm_m2 = load ptr, ptr %bqm_pm2, align 8
  %bqm_pop = call ptr @module_find_op(ptr %bqm_m2, i32 %bqm_psym)
  %bqm_hpop = icmp ne ptr %bqm_pop, null
  %bqm_gok = and i1 %bqm_hlsl, %bqm_hpop
  br i1 %bqm_gok, label %bc_in_sqm_emit, label %bc_in_csos_pre
bc_in_sqm_emit:
  %r_bqm_lhs = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %bqm_lok = icmp sge i64 %r_bqm_lhs, 0
  br i1 %bqm_lok, label %bc_in_sqm_e2, label %fail
bc_in_sqm_e2:
  %bqm_p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %bqm_nl = load i32, ptr %bqm_p_nl, align 4
  %bqm_nlok = icmp slt i32 %bqm_nl, 30
  br i1 %bqm_nlok, label %bc_in_sqm_e3, label %fail
bc_in_sqm_e3:
  %bqm_unb = icmp ne i32 %use_next, 0
  %bqm_lsl64 = sext i32 %bqm_lsl to i64
  %bqm_lnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %bqm_lsl64
  %bqm_lcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %bqm_lsl64
  %bqm_lnr = load i64, ptr %bqm_lnrp, align 8
  %bqm_lcr = load i64, ptr %bqm_lcrp, align 8
  %r_bqm_len = select i1 %bqm_unb, i64 %bqm_lnr, i64 %bqm_lcr
  %r_bqm_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  %bqm_pnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %bqm_nv = load i32, ptr %bqm_pnv, align 4
  %bqm_nv64 = sext i32 %bqm_nv to i64
  %bqm_pp_i = getelementptr inbounds %AstNode, ptr %bqm_pop, i32 0, i32 8
  %bqm_ppi = load ptr, ptr %bqm_pp_i, align 8
  %bqm_ppar = load i32, ptr %bqm_ppi, align 4
  %bqm_pp_b = getelementptr inbounds %AstNode, ptr %bqm_pop, i32 0, i32 5
  %bqm_pbody = load ptr, ptr %bqm_pp_b, align 8
  %bqm_nl64 = sext i32 %bqm_nl to i64
  %bqm_nl1 = add i32 %bqm_nl, 1
  br label %bc_sqm_l
bc_sqm_l:
  %sqmi = phi i64 [ 0, %bc_in_sqm_e3 ], [ %nsqmi, %bc_sqm_n ]
  %r_sqma = phi i64 [ %r_bqm_a0, %bc_in_sqm_e3 ], [ %r_sqma2, %bc_sqm_n ]
  %sqmd = icmp sge i64 %sqmi, %bqm_nv64
  br i1 %sqmd, label %bc_sqm_fin, label %bc_sqm_s
bc_sqm_s:
  %sqm_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sqmi
  %sqm_vs = load i32, ptr %sqm_vp, align 4
  %sqm_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sqmi
  %sqm_fs = load i32, ptr %sqm_fp, align 4
  %sqm_m1 = icmp eq i32 %sqm_vs, %bqm_qsym
  %sqm_m2a = icmp slt i32 %sqm_fs, 0
  %sqm_m2b = icmp sgt i32 %sqm_fs, -100
  %sqm_m2 = and i1 %sqm_m2a, %sqm_m2b
  %sqm_m = and i1 %sqm_m1, %sqm_m2
  br i1 %sqm_m, label %bc_sqm_ev, label %bc_sqm_n
bc_sqm_ev:
  %sqm_enrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sqmi
  %sqm_ecrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sqmi
  %sqm_enr = load i64, ptr %sqm_enrp, align 8
  %sqm_ecr = load i64, ptr %sqm_ecrp, align 8
  %r_sqm_el = select i1 %bqm_unb, i64 %sqm_enr, i64 %sqm_ecr
  %sqm_neg = sub i32 0, %sqm_fs
  %sqm_k32 = sub i32 %sqm_neg, 1
  %sqm_k64 = sext i32 %sqm_k32 to i64
  %r_sqm_k = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sqm_k64)
  %r_sqm_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_sqm_k, i64 %r_bqm_len, ptr @.g_t_i32)
  ; Evaluate pred(q[k])
  %sqm_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %bqm_nl64
  %sqm_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %bqm_nl64
  store i32 %bqm_ppar, ptr %sqm_lsp, align 4
  store i64 %r_sqm_el, ptr %sqm_lrp, align 8
  store i32 %bqm_nl1, ptr %bqm_p_nl, align 4
  %r_sqm_pr = call i64 @gm_emit_i1(ptr %ctx, ptr %bqm_pbody, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %bqm_nl)
  %sqm_prok = icmp sge i64 %r_sqm_pr, 0
  br i1 %sqm_prok, label %bc_sqm_ev2, label %fail
bc_sqm_ev2:
  ; Evaluate expr(q[k])
  store i32 %bqm_bsym, ptr %sqm_lsp, align 4
  store i64 %r_sqm_el, ptr %sqm_lrp, align 8
  store i32 %bqm_nl1, ptr %bqm_p_nl, align 4
  %r_sqm_v = call i64 @gm_emit_i32(ptr %ctx, ptr %bqm_expr, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %bqm_nl)
  %sqm_vok = icmp sge i64 %r_sqm_v, 0
  br i1 %sqm_vok, label %bc_sqm_comb, label %fail
bc_sqm_comb:
  %r_sqm_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_bqm_lhs, i64 %r_sqm_v, ptr @.g_t_i32)
  %r_sqm_c1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqm_in, i64 %r_sqm_pr, ptr @.g_t_i1)
  %r_sqm_hit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqm_c1, i64 %r_sqm_eq, ptr @.g_t_i1)
  %r_sqm_or = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sqma, i64 %r_sqm_hit, ptr @.g_t_i1)
  br label %bc_sqm_n
bc_sqm_n:
  %r_sqma2 = phi i64 [ %r_sqma, %bc_sqm_s ], [ %r_sqm_or, %bc_sqm_comb ]
  %nsqmi = add i64 %sqmi, 1
  br label %bc_sqm_l
bc_sqm_fin:
  br i1 %is_ni_f, label %bc_sqm_inv, label %bc_sqm_ret
bc_sqm_inv:
  %r_sqm_t1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_sqm_neg = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_sqma, i64 %r_sqm_t1, ptr @.g_t_i1)
  ret i64 %r_sqm_neg
bc_sqm_ret:
  ret i64 %r_sqma
bc_in_csos_pre:
  %bc_csos = call ptr @gm_resolve_const_sos(ptr %ctx, ptr %brn)
  %bc_hcsos = icmp ne ptr %bc_csos, null
  br i1 %bc_hcsos, label %bc_in_csos, label %bc_in_chk_sms
bc_in_csos:
  %bcs_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %bl, i32 0)
  %bcs_utmp = icmp slt i32 %bcs_ref0, 0
  br i1 %bcs_utmp, label %bc_in_csos_pop, label %bc_in_csos_m
bc_in_csos_pop:
  %bcs_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %bcs_cp, align 4
  %bcs_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %bcs_tk, align 4
  %p_bcs_i0 = getelementptr inbounds %AstNode, ptr %bc_csos, i32 0, i32 8
  %bcs_i0 = load ptr, ptr %p_bcs_i0, align 8
  %p_bcs_c0 = getelementptr inbounds %AstNode, ptr %bc_csos, i32 0, i32 9
  %bcs_c0 = load i64, ptr %p_bcs_c0, align 8
  br label %bc_in_csos_pl
bc_in_csos_pl:
  %bcs_pi = phi i64 [ 0, %bc_in_csos_pop ], [ %nbcs_pi, %bc_in_csos_ps ]
  %bcs_pd = icmp sge i64 %bcs_pi, %bcs_c0
  br i1 %bcs_pd, label %bc_in_csos_m, label %bc_in_csos_ps
bc_in_csos_ps:
  %bcs_pep = getelementptr inbounds ptr, ptr %bcs_i0, i64 %bcs_pi
  %bcs_pen = load ptr, ptr %bcs_pep, align 8
  call void @gm_collect_const_set_into(ptr %ctx, ptr %bcs_pen, i32 128, i32 0)
  %nbcs_pi = add i64 %bcs_pi, 1
  br label %bc_in_csos_pl
bc_in_csos_m:
  %bcs_ref = phi i32 [ %bcs_ref0, %bc_in_csos ], [ 128, %bc_in_csos_pl ]
  %r_bcs_l = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %bcs_ref)
  %bcs_lok = icmp sge i64 %r_bcs_l, 0
  br i1 %bcs_lok, label %bc_in_csos_l0, label %fail
bc_in_csos_l0:
  %p_bcs_ei = getelementptr inbounds %AstNode, ptr %bc_csos, i32 0, i32 8
  %bcs_ei = load ptr, ptr %p_bcs_ei, align 8
  %p_bcs_ec = getelementptr inbounds %AstNode, ptr %bc_csos, i32 0, i32 9
  %bcs_ec = load i64, ptr %p_bcs_ec, align 8
  %r_bcs_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %bc_in_csos_l
bc_in_csos_l:
  %bcsi = phi i64 [ 0, %bc_in_csos_l0 ], [ %nbcsi, %bc_in_csos_n ]
  %r_bcs_a = phi i64 [ %r_bcs_a0, %bc_in_csos_l0 ], [ %r_bcs_a2, %bc_in_csos_n ]
  %bcsd = icmp sge i64 %bcsi, %bcs_ec
  br i1 %bcsd, label %bc_in_csos_fin, label %bc_in_csos_s
bc_in_csos_s:
  %bcs_ep = getelementptr inbounds ptr, ptr %bcs_ei, i64 %bcsi
  %bcs_en = load ptr, ptr %bcs_ep, align 8
  %r_bcs_rm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bcs_en, i32 %use_next, i32 %bcs_ref)
  %bcs_rmok = icmp sge i64 %r_bcs_rm, 0
  br i1 %bcs_rmok, label %bc_in_csos_n, label %fail
bc_in_csos_n:
  %r_bcs_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_bcs_l, i64 %r_bcs_rm, ptr @.g_t_i32)
  %r_bcs_a2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_bcs_a, i64 %r_bcs_eq, ptr @.g_t_i1)
  %nbcsi = add i64 %bcsi, 1
  br label %bc_in_csos_l
bc_in_csos_fin:
  br i1 %is_ni_f, label %bc_in_csos_neg, label %bc_in_csos_ret
bc_in_csos_neg:
  %r_bcs_t1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_bcs_ng = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_bcs_a, i64 %r_bcs_t1, ptr @.g_t_i1)
  ret i64 %r_bcs_ng
bc_in_csos_ret:
  ret i64 %r_bcs_a
bc_in_chk_sms:
  %bc_sms = call ptr @gm_resolve_set_map_sos(ptr %ctx, ptr %brn, i32 0)
  %bc_hsms = icmp ne ptr %bc_sms, null
  br i1 %bc_hsms, label %bc_in_sms, label %bc_in_chk_setm3
bc_in_sms:
  %bsms_ref = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %bl, i32 0)
  %bsms_rok = icmp sge i32 %bsms_ref, 0
  br i1 %bsms_rok, label %bc_in_sms2, label %fail
bc_in_sms2:
  %r_bsms_l = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %bsms_ref)
  %bsms_lok = icmp sge i64 %r_bsms_l, 0
  br i1 %bsms_lok, label %bc_in_sms3, label %fail
bc_in_sms3:
  %p_bsms_e = getelementptr inbounds %AstNode, ptr %bc_sms, i32 0, i32 5
  %bsms_e = load ptr, ptr %p_bsms_e, align 8
  %p_bsms_bi = getelementptr inbounds %AstNode, ptr %bc_sms, i32 0, i32 8
  %bsms_bi = load ptr, ptr %p_bsms_bi, align 8
  %bsms_b0 = load ptr, ptr %bsms_bi, align 8
  %p_bsms_vs = getelementptr inbounds %AstNode, ptr %bsms_b0, i32 0, i32 1
  %bsms_vs = load i32, ptr %p_bsms_vs, align 4
  %p_bsms_dm = getelementptr inbounds %AstNode, ptr %bsms_b0, i32 0, i32 5
  %bsms_dm = load ptr, ptr %p_bsms_dm, align 8
  %bsms_lo_p = alloca i64, align 8
  %bsms_hi_p = alloca i64, align 8
  %bsms_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %bsms_dm, ptr %bsms_lo_p, ptr %bsms_hi_p, i32 0)
  %bsms_db = icmp ne i32 %bsms_dok, 0
  br i1 %bsms_db, label %bc_in_sms4, label %fail
bc_in_sms4:
  %bsms_lo = load i64, ptr %bsms_lo_p, align 8
  %bsms_hi = load i64, ptr %bsms_hi_p, align 8
  %p_bsms_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %bsms_nl = load i32, ptr %p_bsms_nl, align 4
  %bsms_nlok = icmp slt i32 %bsms_nl, 32
  br i1 %bsms_nlok, label %bc_in_sms5, label %fail
bc_in_sms5:
  %bsms_nl64 = sext i32 %bsms_nl to i64
  %bsms_nl1 = add i32 %bsms_nl, 1
  %r_bsms_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %bc_in_sms_l
bc_in_sms_l:
  %bsms_v = phi i64 [ %bsms_lo, %bc_in_sms5 ], [ %nbsms_v, %bc_in_sms_n ]
  %r_bsms_a = phi i64 [ %r_bsms_a0, %bc_in_sms5 ], [ %r_bsms_a2, %bc_in_sms_n ]
  %bsms_d = icmp sgt i64 %bsms_v, %bsms_hi
  br i1 %bsms_d, label %bc_in_sms_fin, label %bc_in_sms_s
bc_in_sms_s:
  %r_bsms_ev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %bsms_v)
  %bsms_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %bsms_nl64
  %bsms_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %bsms_nl64
  store i32 %bsms_vs, ptr %bsms_lsp, align 4
  store i64 %r_bsms_ev, ptr %bsms_lrp, align 8
  store i32 %bsms_nl1, ptr %p_bsms_nl, align 4
  %r_bsms_em = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bsms_e, i32 %use_next, i32 %bsms_ref)
  store i32 %bsms_nl, ptr %p_bsms_nl, align 4
  %bsms_eok = icmp sge i64 %r_bsms_em, 0
  br i1 %bsms_eok, label %bc_in_sms_n, label %fail
bc_in_sms_n:
  %r_bsms_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_bsms_l, i64 %r_bsms_em, ptr @.g_t_i32)
  %r_bsms_a2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_bsms_a, i64 %r_bsms_eq, ptr @.g_t_i1)
  %nbsms_v = add i64 %bsms_v, 1
  br label %bc_in_sms_l
bc_in_sms_fin:
  br i1 %is_ni_f, label %bc_in_sms_neg, label %bc_in_sms_ret
bc_in_sms_neg:
  %r_bsms_t1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_bsms_ng = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_bsms_a, i64 %r_bsms_t1, ptr @.g_t_i1)
  ret i64 %r_bsms_ng
bc_in_sms_ret:
  ret i64 %r_bsms_a
bc_in_chk_setm3:
  %r_is_setm = call i1 @gm_is_set_expr(ptr %ctx, ptr %brn, i32 0)
  br i1 %r_is_setm, label %bc_in_setm, label %bc_in_chk_fs2
bc_in_setm:
  %bl_k_sm = load i32, ptr %bl, align 4
  %bl_is_tup = icmp eq i32 %bl_k_sm, 26
  br i1 %bl_is_tup, label %bc_in_setm_ref, label %bc_in_setm_sc
bc_in_setm_sc:
  %vx_sm = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %ok_vxsm = icmp sge i64 %vx_sm, 0
  br i1 %ok_vxsm, label %bc_in_setm_ref, label %fail
bc_in_setm_ref:
  %vx_sm_v = phi i64 [ 0, %bc_in_setm ], [ %vx_sm, %bc_in_setm_sc ]
  %sm_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %brn, i32 0)
  %sm_tmp = icmp slt i32 %sm_ref0, 0
  br i1 %sm_tmp, label %bc_in_setm_pop, label %bc_in_setm_chk_bin
bc_in_setm_chk_bin:
  ; For compound binary set ops (e.g. x \in (S1 \cup S2)), merge full universe into scratch slot 32
  %sm_rk = load i32, ptr %brn, align 4
  %sm_is_bin = icmp eq i32 %sm_rk, 11
  %sm_not32 = icmp ne i32 %sm_ref0, 128
  %sm_r64 = sext i32 %sm_ref0 to i64
  %sm_tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %sm_r64
  %sm_tk = load i32, ptr %sm_tkp, align 4
  %sm_not_tup = icmp sle i32 %sm_tk, 0
  %sm_m1 = and i1 %sm_is_bin, %sm_not32
  %sm_merge = and i1 %sm_m1, %sm_not_tup
  br i1 %sm_merge, label %bc_in_setm_pop, label %bc_in_setm_go
bc_in_setm_pop:
  %sm_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %sm_tcp, align 4
  %sm_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %sm_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 128, i32 0)
  br label %bc_in_setm_go
bc_in_setm_go:
  %sm_ref = phi i32 [ %sm_ref0, %bc_in_setm_chk_bin ], [ 128, %bc_in_setm_pop ]
  %r_smm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %brn, i32 %use_next, i32 %sm_ref)
  %ok_smm = icmp sge i64 %r_smm, 0
  br i1 %ok_smm, label %bc_in_setm_bit, label %fail
bc_in_setm_bit:
  br i1 %bl_is_tup, label %bc_in_setm_tb, label %bc_in_setm_sb
bc_in_setm_tb:
  %r_smeb_t = call i64 @gm_emit_tup_bit(ptr %ctx, ptr %bl, i32 %use_next, i32 %sm_ref)
  %ok_smebt = icmp sge i64 %r_smeb_t, 0
  br i1 %ok_smebt, label %bc_in_setm_chk, label %fail
bc_in_setm_sb:
  %r_smeb_s = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %vx_sm_v, i32 %sm_ref)
  br label %bc_in_setm_chk
bc_in_setm_chk:
  %r_smeb = phi i64 [ %r_smeb_t, %bc_in_setm_tb ], [ %r_smeb_s, %bc_in_setm_sb ]
  %r_smand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_smm, i64 %r_smeb, ptr @.g_t_i32)
  %r_smz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %sm_cmp = select i1 %is_ni_f, ptr @.g_cmp_eq, ptr @.g_cmp_ne
  %r_smres = call i64 @gm_emit_binop(ptr %ctx, ptr %sm_cmp, i64 %r_smand, i64 %r_smz, ptr @.g_t_i32)
  ret i64 %r_smres

bc_in_chk_fs2:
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
  %p_fsc_i0 = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %fsc_i0 = load ptr, ptr %p_fsc_i0, align 8
  br label %bc_in_fs_unw
bc_in_fs_unw:
  %fsc_i = phi ptr [ %fsc_i0, %bc_in_fs2 ], [ %fsc_i_nxt, %bc_in_fs_unw_s ]
  %fsc_unw_nn = icmp ne ptr %fsc_i, null
  br i1 %fsc_unw_nn, label %bc_in_fs_unw_k, label %fail
bc_in_fs_unw_k:
  %fsc_unw_kv = load i32, ptr %fsc_i, align 4
  %fsc_unw_is = icmp eq i32 %fsc_unw_kv, 35
  br i1 %fsc_unw_is, label %bc_in_fs_unw_s, label %bc_in_fs_unw_d
bc_in_fs_unw_s:
  %p_fsc_in = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 6
  %fsc_i_nxt = load ptr, ptr %p_fsc_in, align 8
  br label %bc_in_fs_unw
bc_in_fs_unw_d:
  %fclo_p = alloca i64, align 8
  %fchi_p = alloca i64, align 8
  %fc_ok_i = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc_i, ptr %fclo_p, ptr %fchi_p, i32 0)
  %fc_okb = icmp ne i32 %fc_ok_i, 0
  br i1 %fc_okb, label %bc_in_fs3, label %bc_in_fs_sm
bc_in_fs_sm:
  ; Check for f \in [D -> Nat] / [D -> Int] / [D -> SUBSET S]
  %fsm_ck = load i32, ptr %fsc_i, align 4
  %fsm_is_id = icmp eq i32 %fsm_ck, 4
  br i1 %fsm_is_id, label %bc_fs_chk_ni, label %bc_fs_chk_un
bc_fs_chk_ni:
  %p_fsnis = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 1
  %fsnis = load i32, ptr %p_fsnis, align 4
  %nat_s1 = call i32 @intern_str(ptr @.g_nat_s, i64 3)
  %int_s1 = call i32 @intern_str(ptr @.g_int_s, i64 3)
  %is_fs_nat = icmp eq i32 %fsnis, %nat_s1
  br i1 %is_fs_nat, label %bc_fs_nat, label %bc_fs_chk_int
bc_fs_nat:
  store i64 0, ptr %fclo_p, align 8
  store i64 2147483647, ptr %fchi_p, align 8
  br label %bc_in_fs3
bc_fs_chk_int:
  %is_fs_int = icmp eq i32 %fsnis, %int_s1
  br i1 %is_fs_int, label %bc_fs_int, label %bc_in_fs_sm2
bc_fs_int:
  %fs_iv = select i1 %is_ni_f, i64 0, i64 1
  %r_fs_i = call i64 @gm_emit_const_i1(ptr %ctx, i64 %fs_iv)
  ret i64 %r_fs_i
bc_fs_chk_un:
  %fsm_un = icmp eq i32 %fsm_ck, 10
  br i1 %fsm_un, label %bc_fs_sub_chk, label %bc_fs_chk_dd
bc_fs_chk_dd:
  ; Check for dynamic range codomain f \in [D -> lo..hi] (e.g. [Proc -> 0..(nSntYes + nSntYesF)])
  %fsm_isb = icmp eq i32 %fsm_ck, 11
  br i1 %fsm_isb, label %bc_fs_dd2, label %bc_fs_chk_rset
bc_fs_chk_rset:
  %fs_rset = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %fsc_i, i32 0)
  %fs_hrs = icmp ne ptr %fs_rset, null
  br i1 %fs_hrs, label %bc_fs_rset_do, label %bc_in_fs_sm2
bc_fs_rset_do:
  %p_fsr_fi = getelementptr inbounds %AstNode, ptr %fs_rset, i32 0, i32 8
  %fsr_fi = load ptr, ptr %p_fsr_fi, align 8
  %p_fsr_fc = getelementptr inbounds %AstNode, ptr %fs_rset, i32 0, i32 9
  %fsr_fc = load i64, ptr %p_fsr_fc, align 8
  %p_fsrnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fsrnv = load i32, ptr %p_fsrnv, align 4
  %fsrnv64 = sext i32 %fsrnv to i64
  %fsr_unb = icmp ne i32 %use_next, 0
  %r_fsr_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %fsr_lo = alloca i64, align 8
  %fsr_hi = alloca i64, align 8
  br label %bc_fsr_l
bc_fsr_l:
  %fsri = phi i64 [ 0, %bc_fs_rset_do ], [ %nfsri, %bc_fsr_n ]
  %r_fsra = phi i64 [ %r_fsr_a0, %bc_fs_rset_do ], [ %r_fsra2, %bc_fsr_n ]
  %fsrd = icmp sge i64 %fsri, %fsrnv64
  br i1 %fsrd, label %bc_fsr_fin, label %bc_fsr_s
bc_fsr_s:
  %fsr_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fsri
  %fsr_vs = load i32, ptr %fsr_vp, align 4
  %fsr_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %fsri
  %fsr_rs = load i32, ptr %fsr_rp, align 4
  %fsr_m1 = icmp eq i32 %fsr_vs, %blfs
  %fsr_m2 = icmp ne i32 %fsr_rs, 0
  %fsr_m = and i1 %fsr_m1, %fsr_m2
  br i1 %fsr_m, label %bc_fsr_find, label %bc_fsr_n
bc_fsr_find:
  br label %bc_fsr_fl
bc_fsr_fl:
  %fsrfj = phi i64 [ 0, %bc_fsr_find ], [ %nfsrfj, %bc_fsr_fn ]
  %fsrfd = icmp sge i64 %fsrfj, %fsr_fc
  br i1 %fsrfd, label %fail, label %bc_fsr_fs
bc_fsr_fs:
  %fsrf_ep = getelementptr inbounds ptr, ptr %fsr_fi, i64 %fsrfj
  %fsrf_en = load ptr, ptr %fsrf_ep, align 8
  %fsrf_sp = getelementptr inbounds %AstNode, ptr %fsrf_en, i32 0, i32 1
  %fsrf_sym = load i32, ptr %fsrf_sp, align 4
  %fsrf_hit = icmp eq i32 %fsrf_sym, %fsr_rs
  br i1 %fsrf_hit, label %bc_fsr_chk, label %bc_fsr_fn
bc_fsr_fn:
  %nfsrfj = add i64 %fsrfj, 1
  br label %bc_fsr_fl
bc_fsr_chk:
  %fsrf_dp = getelementptr inbounds %AstNode, ptr %fsrf_en, i32 0, i32 5
  %fsrf_dom = load ptr, ptr %fsrf_dp, align 8
  %fsr_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fsri
  %fsr_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fsri
  %fsr_nr = load i64, ptr %fsr_nrp, align 8
  %fsr_cr = load i64, ptr %fsr_crp, align 8
  %fsr_rv = select i1 %fsr_unb, i64 %fsr_nr, i64 %fsr_cr
  %fsrf_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsrf_dom, ptr %fsr_lo, ptr %fsr_hi, i32 0)
  %fsrf_db = icmp ne i32 %fsrf_dok, 0
  br i1 %fsrf_db, label %bc_fsr_cmp, label %bc_fsr_setm
bc_fsr_setm:
  %fsr_cp32 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %fsr_cp32, align 4
  %fsr_tk32 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %fsr_tk32, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fsrf_dom, i32 128, i32 0)
  %r_fsr_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fsrf_dom, i32 %use_next, i32 128)
  %fsr_smok = icmp sge i64 %r_fsr_sm, 0
  br i1 %fsr_smok, label %bc_fsr_sm2, label %fail
bc_fsr_sm2:
  %r_fsr_eb = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %fsr_rv, i32 128)
  %r_fsr_ba = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsr_sm, i64 %r_fsr_eb, ptr @.g_t_i32)
  %r_fsr_z0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_fsr_in_s = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_fsr_ba, i64 %r_fsr_z0, ptr @.g_t_i32)
  %r_fsr_and_s = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsra, i64 %r_fsr_in_s, ptr @.g_t_i1)
  br label %bc_fsr_n
bc_fsr_cmp:
  %fsr_lv = load i64, ptr %fsr_lo, align 8
  %fsr_hv = load i64, ptr %fsr_hi, align 8
  %r_fsr_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fsr_lv)
  %r_fsr_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fsr_hv)
  %r_fsr_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %fsr_rv, i64 %r_fsr_lo, ptr @.g_t_i32)
  %r_fsr_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %fsr_rv, i64 %r_fsr_hi, ptr @.g_t_i32)
  %r_fsr_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsr_ge, i64 %r_fsr_le, ptr @.g_t_i1)
  %r_fsr_and = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsra, i64 %r_fsr_in, ptr @.g_t_i1)
  br label %bc_fsr_n
bc_fsr_n:
  %r_fsra2 = phi i64 [ %r_fsra, %bc_fsr_s ], [ %r_fsr_and, %bc_fsr_cmp ], [ %r_fsr_and_s, %bc_fsr_sm2 ]
  %nfsri = add i64 %fsri, 1
  br label %bc_fsr_l
bc_fsr_fin:
  br i1 %is_ni_f, label %bc_fsr_neg, label %bc_fsr_ret
bc_fsr_neg:
  %r_t1fsr = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nfsr = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fsra, i64 %r_t1fsr, ptr @.g_t_i1)
  ret i64 %r_nfsr
bc_fsr_ret:
  ret i64 %r_fsra
bc_fs_dd2:
  %p_fsdbo = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 1
  %fsdbo = load i32, ptr %p_fsdbo, align 4
  %fsd_17 = icmp eq i32 %fsdbo, 17
  br i1 %fsd_17, label %bc_fs_dd3, label %bc_fs_chk_subdiff
bc_fs_chk_subdiff:
  ; Check for f \in [D -> A \X B] (2D function-of-tuples)
  %fsd_24 = icmp eq i32 %fsdbo, 24
  br i1 %fsd_24, label %bc_fs_cr2, label %bc_fs_chk_sd23
bc_fs_cr2:
  %p_fscr_a = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 5
  %fscr_a = load ptr, ptr %p_fscr_a, align 8
  %p_fscr_b = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 6
  %fscr_b = load ptr, ptr %p_fscr_b, align 8
  %p_fscr_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fscr_nv = load i32, ptr %p_fscr_nv, align 4
  %fscr_nv64 = sext i32 %fscr_nv to i64
  %fscr_unb = icmp ne i32 %use_next, 0
  %r_fscr_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %fscr_lo = alloca i64, align 8
  %fscr_hi = alloca i64, align 8
  br label %bc_fscr_l
bc_fscr_l:
  %fscri = phi i64 [ 0, %bc_fs_cr2 ], [ %nfscri, %bc_fscr_n ]
  %r_fscra = phi i64 [ %r_fscr_a0, %bc_fs_cr2 ], [ %r_fscra2, %bc_fscr_n ]
  %fscrd = icmp sge i64 %fscri, %fscr_nv64
  br i1 %fscrd, label %bc_fscr_fin, label %bc_fscr_s
bc_fscr_s:
  %fscr_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fscri
  %fscr_vs = load i32, ptr %fscr_vp, align 4
  %fscr_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %fscri
  %fscr_fs = load i32, ptr %fscr_fp, align 4
  %fscr_m1 = icmp eq i32 %fscr_vs, %blfs
  %fscr_m2 = icmp slt i32 %fscr_fs, 0
  %fscr_m = and i1 %fscr_m1, %fscr_m2
  br i1 %fscr_m, label %bc_fscr_chk, label %bc_fscr_n
bc_fscr_chk:
  %fscr_neg = sub i32 0, %fscr_fs
  %fscr_fl32 = sub i32 %fscr_neg, 1
  %fscr_fl = sext i32 %fscr_fl32 to i64
  %fscr_col = and i64 %fscr_fl, 1
  %fscr_is0 = icmp eq i64 %fscr_col, 0
  %fscr_dom = select i1 %fscr_is0, ptr %fscr_a, ptr %fscr_b
  %fscr_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fscri
  %fscr_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fscri
  %fscr_nr = load i64, ptr %fscr_nrp, align 8
  %fscr_cr = load i64, ptr %fscr_crp, align 8
  %fscr_rv = select i1 %fscr_unb, i64 %fscr_nr, i64 %fscr_cr
  %fscr_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fscr_dom, ptr %fscr_lo, ptr %fscr_hi, i32 0)
  %fscr_db = icmp ne i32 %fscr_dok, 0
  br i1 %fscr_db, label %bc_fscr_cmp, label %bc_fscr_setm
bc_fscr_cmp:
  %fscr_lv = load i64, ptr %fscr_lo, align 8
  %fscr_hv = load i64, ptr %fscr_hi, align 8
  %r_fscr_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fscr_lv)
  %r_fscr_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fscr_hv)
  %r_fscr_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %fscr_rv, i64 %r_fscr_lo, ptr @.g_t_i32)
  %r_fscr_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %fscr_rv, i64 %r_fscr_hi, ptr @.g_t_i32)
  %r_fscr_ok = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fscr_ge, i64 %r_fscr_le, ptr @.g_t_i1)
  %r_fscr_a1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fscra, i64 %r_fscr_ok, ptr @.g_t_i1)
  br label %bc_fscr_n
bc_fscr_setm:
  %fscr_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %fscr_cp, align 4
  %fscr_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %fscr_tk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fscr_dom, i32 128, i32 0)
  %fscr_ec32 = load i32, ptr %fscr_cp, align 4
  %fscr_ec = sext i32 %fscr_ec32 to i64
  %fscr_hok = icmp sgt i64 %fscr_ec, 0
  br i1 %fscr_hok, label %bc_fscr_sml0, label %fail
bc_fscr_sml0:
  %r_fscr_f0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %bc_fscr_sml
bc_fscr_sml:
  %fscr_k = phi i64 [ 0, %bc_fscr_sml0 ], [ %nfscr_k, %bc_fscr_sms ]
  %r_fscr_or = phi i64 [ %r_fscr_f0, %bc_fscr_sml0 ], [ %r_fscr_or2, %bc_fscr_sms ]
  %fscr_kd = icmp sge i64 %fscr_k, %fscr_ec
  br i1 %fscr_kd, label %bc_fscr_smd, label %bc_fscr_sms
bc_fscr_sms:
  %fscr_ei = add i64 2048, %fscr_k
  %fscr_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %fscr_ei
  %fscr_ev = load i64, ptr %fscr_ep, align 8
  %r_fscr_ev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fscr_ev)
  %r_fscr_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %fscr_rv, i64 %r_fscr_ev, ptr @.g_t_i32)
  %r_fscr_or2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_fscr_or, i64 %r_fscr_eq, ptr @.g_t_i1)
  %nfscr_k = add i64 %fscr_k, 1
  br label %bc_fscr_sml
bc_fscr_smd:
  %r_fscr_a2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fscra, i64 %r_fscr_or, ptr @.g_t_i1)
  br label %bc_fscr_n
bc_fscr_n:
  %r_fscra2 = phi i64 [ %r_fscra, %bc_fscr_s ], [ %r_fscr_a1, %bc_fscr_cmp ], [ %r_fscr_a2, %bc_fscr_smd ]
  %nfscri = add i64 %fscri, 1
  br label %bc_fscr_l
bc_fscr_fin:
  br i1 %is_ni_f, label %bc_fscr_inv, label %bc_fscr_ret
bc_fscr_inv:
  %r_fscr_c1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_fscr_inv = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fscra, i64 %r_fscr_c1, ptr @.g_t_i1)
  ret i64 %r_fscr_inv
bc_fscr_ret:
  ret i64 %r_fscra
bc_fs_chk_sd23:
  ; Check for f \in [D -> (SUBSET S) \ {{}}] (non-empty subsets of S)
  %fsd_23 = icmp eq i32 %fsdbo, 23
  br i1 %fsd_23, label %bc_fs_sd2, label %bc_in_fs_sm2
bc_fs_sd2:
  %p_fsdl_sd = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 5
  %fsdl_sd = load ptr, ptr %p_fsdl_sd, align 8
  %p_fsdr_sd = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 6
  %fsdr_sd = load ptr, ptr %p_fsdr_sd, align 8
  %fsd_lnn = icmp ne ptr %fsdl_sd, null
  %fsd_rnn = icmp ne ptr %fsdr_sd, null
  %fsd_lrnn = and i1 %fsd_lnn, %fsd_rnn
  br i1 %fsd_lrnn, label %bc_fs_sd3, label %bc_in_fs_sm2
bc_fs_sd3:
  %fsd_lk = load i32, ptr %fsdl_sd, align 4
  %fsd_lun = icmp eq i32 %fsd_lk, 10
  br i1 %fsd_lun, label %bc_fs_sd4, label %bc_in_fs_sm2
bc_fs_sd4:
  %p_fsdluo = getelementptr inbounds %AstNode, ptr %fsdl_sd, i32 0, i32 1
  %fsdluo = load i32, ptr %p_fsdluo, align 4
  %fsd_is3 = icmp eq i32 %fsdluo, 3
  br i1 %fsd_is3, label %bc_fs_sd_do, label %bc_in_fs_sm2
bc_fs_sd_do:
  ; Require each slot of blfs to be non-empty (slot != 0) AND subset of S
  %p_fsd_s = getelementptr inbounds %AstNode, ptr %fsdl_sd, i32 0, i32 5
  %fsd_s = load ptr, ptr %p_fsd_s, align 8
  %r_fsd_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_fsd_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %p_fsdnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fsdnv = load i32, ptr %p_fsdnv, align 4
  %fsdnv64 = sext i32 %fsdnv to i64
  %fsd_unb = icmp ne i32 %use_next, 0
  br label %bc_fsd_l
bc_fsd_l:
  %fsdi2 = phi i64 [ 0, %bc_fs_sd_do ], [ %nfsdi2, %bc_fsd_n ]
  %r_fsda = phi i64 [ %r_fsd_a0, %bc_fs_sd_do ], [ %r_fsda2, %bc_fsd_n ]
  %fsdd2 = icmp sge i64 %fsdi2, %fsdnv64
  br i1 %fsdd2, label %bc_fsd_fin, label %bc_fsd_s
bc_fsd_s:
  %fsd_vp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fsdi2
  %fsd_vs2 = load i32, ptr %fsd_vp2, align 4
  %fsd_m = icmp eq i32 %fsd_vs2, %blfs
  br i1 %fsd_m, label %bc_fsd_chk, label %bc_fsd_n
bc_fsd_chk:
  %fsd_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fsdi2
  %fsd_crp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fsdi2
  %fsd_nr = load i64, ptr %fsd_nrp, align 8
  %fsd_cr = load i64, ptr %fsd_crp, align 8
  %fsd_rv = select i1 %fsd_unb, i64 %fsd_nr, i64 %fsd_cr
  %fsdi2_32 = trunc i64 %fsdi2 to i32
  %r_fsd_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fsd_s, i32 %use_next, i32 %fsdi2_32)
  %fsd_smok = icmp sge i64 %r_fsd_sm, 0
  br i1 %fsd_smok, label %bc_fsd_cmp, label %fail
bc_fsd_cmp:
  %r_fsd_m1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 -1)
  %r_fsd_ns = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fsd_sm, i64 %r_fsd_m1, ptr @.g_t_i32)
  %r_fsd_ex = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %fsd_rv, i64 %r_fsd_ns, ptr @.g_t_i32)
  %r_fsd_sub = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_fsd_ex, i64 %r_fsd_z, ptr @.g_t_i32)
  %r_fsd_ne = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %fsd_rv, i64 %r_fsd_z, ptr @.g_t_i32)
  %r_fsd_both = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsd_sub, i64 %r_fsd_ne, ptr @.g_t_i1)
  %r_fsd_and = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsda, i64 %r_fsd_both, ptr @.g_t_i1)
  br label %bc_fsd_n
bc_fsd_n:
  %r_fsda2 = phi i64 [ %r_fsda, %bc_fsd_s ], [ %r_fsd_and, %bc_fsd_cmp ]
  %nfsdi2 = add i64 %fsdi2, 1
  br label %bc_fsd_l
bc_fsd_fin:
  br i1 %is_ni_f, label %bc_fsd_neg, label %bc_fsd_ret
bc_fsd_neg:
  %r_t1fsd = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nfsd = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fsda, i64 %r_t1fsd, ptr @.g_t_i1)
  ret i64 %r_nfsd
bc_fsd_ret:
  ret i64 %r_fsda
bc_fs_dd3:
  %p_fsdl = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 5
  %fsdl = load ptr, ptr %p_fsdl, align 8
  %p_fsdh = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 6
  %fsdh = load ptr, ptr %p_fsdh, align 8
  %r_fclo_d = call i64 @gm_emit_i32(ptr %ctx, ptr %fsdl, i32 %use_next)
  %r_fchi_d = call i64 @gm_emit_i32(ptr %ctx, ptr %fsdh, i32 %use_next)
  %fsd_ok1 = icmp sge i64 %r_fclo_d, 0
  %fsd_ok2 = icmp sge i64 %r_fchi_d, 0
  %fsd_ok = and i1 %fsd_ok1, %fsd_ok2
  br i1 %fsd_ok, label %bc_in_fs3_go, label %fail
bc_fs_sub_chk:
  %p_fsm_uo = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 1
  %fsm_uo = load i32, ptr %p_fsm_uo, align 4
  %fsm_is_sub = icmp eq i32 %fsm_uo, 3
  br i1 %fsm_is_sub, label %bc_fs_sub_do, label %bc_in_fs_sm2
bc_fs_sub_do:
  %p_fss_s = getelementptr inbounds %AstNode, ptr %fsc_i, i32 0, i32 5
  %fss_s = load ptr, ptr %p_fss_s, align 8
  %r_fss_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_fssnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fssnv = load i32, ptr %p_fssnv, align 4
  %fssnv64 = sext i32 %fssnv to i64
  %fss_unb = icmp ne i32 %use_next, 0
  br label %bc_fss_loop
bc_fss_loop:
  %fssi = phi i64 [ 0, %bc_fs_sub_do ], [ %nfssi, %bc_fss_next ]
  %r_fss_a = phi i64 [ %r_fss_a0, %bc_fs_sub_do ], [ %r_fss_a2, %bc_fss_next ]
  %fss_d = icmp sge i64 %fssi, %fssnv64
  br i1 %fss_d, label %bc_fss_fin, label %bc_fss_step
bc_fss_step:
  %fss_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fssi
  %fss_vs = load i32, ptr %fss_vp, align 4
  %fss_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %fssi
  %fss_fs = load i32, ptr %fss_fp, align 4
  %fss_m1 = icmp eq i32 %fss_vs, %blfs
  %fss_m2 = icmp slt i32 %fss_fs, 0
  %fss_m = and i1 %fss_m1, %fss_m2
  br i1 %fss_m, label %bc_fss_chk, label %bc_fss_next
bc_fss_chk:
  %fss_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fssi
  %fss_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fssi
  %fss_p = select i1 %fss_unb, ptr %fss_np, ptr %fss_cp
  %r_fss_v = load i64, ptr %fss_p, align 8
  %fssi32 = trunc i64 %fssi to i32
  %r_fss_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fss_s, i32 %use_next, i32 %fssi32)
  %ok_fssm = icmp sge i64 %r_fss_sm, 0
  br i1 %ok_fssm, label %bc_fss_and, label %fail
bc_fss_and:
  %r_fss_band = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fss_v, i64 %r_fss_sm, ptr @.g_t_i32)
  %r_fss_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_fss_band, i64 %r_fss_v, ptr @.g_t_i32)
  %r_fss_comb = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fss_a, i64 %r_fss_eq, ptr @.g_t_i1)
  br label %bc_fss_next
bc_fss_next:
  %r_fss_a2 = phi i64 [ %r_fss_a, %bc_fss_step ], [ %r_fss_comb, %bc_fss_and ]
  %nfssi = add i64 %fssi, 1
  br label %bc_fss_loop
bc_fss_fin:
  br i1 %is_ni_f, label %bc_fss_neg, label %bc_fss_ret
bc_fss_neg:
  %r_t1fss = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nfss = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fss_a, i64 %r_t1fss, ptr @.g_t_i1)
  ret i64 %r_nfss
bc_fss_ret:
  ret i64 %r_fss_a
bc_in_fs_sm2:
  ; Non-contiguous or general set codomain C in f \in [D -> C]
  %fsm_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %fsm_tcp, align 4
  %fsm_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %fsm_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fsc_i, i32 128, i32 0)
  %r_fsm_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fsc_i, i32 %use_next, i32 128)
  %ok_fsmm = icmp sge i64 %r_fsm_m, 0
  br i1 %ok_fsmm, label %bc_fsm_init, label %fail
bc_fsm_init:
  %r_fsm_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_fsm_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_fsmnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fsmnv = load i32, ptr %p_fsmnv, align 4
  %fsmnv64 = sext i32 %fsmnv to i64
  %fsm_unb = icmp ne i32 %use_next, 0
  br label %bc_fsm_loop
bc_fsm_loop:
  %fsmi = phi i64 [ 0, %bc_fsm_init ], [ %nfsmi, %bc_fsm_next ]
  %r_fsm_a = phi i64 [ %r_fsm_a0, %bc_fsm_init ], [ %r_fsm_a2, %bc_fsm_next ]
  %fsm_d = icmp sge i64 %fsmi, %fsmnv64
  br i1 %fsm_d, label %bc_fsm_fin, label %bc_fsm_step
bc_fsm_step:
  %fsm_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %fsmi
  %fsm_vs = load i32, ptr %fsm_vp, align 4
  %fsm_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %fsmi
  %fsm_fs = load i32, ptr %fsm_fp, align 4
  %fsm_m1 = icmp eq i32 %fsm_vs, %blfs
  %fsm_m2 = icmp slt i32 %fsm_fs, 0
  %fsm_m = and i1 %fsm_m1, %fsm_m2
  br i1 %fsm_m, label %bc_fsm_chk, label %bc_fsm_next
bc_fsm_chk:
  %fsm_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fsmi
  %fsm_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %fsmi
  %fsm_p = select i1 %fsm_unb, ptr %fsm_np, ptr %fsm_cp
  %r_fsmv = load i64, ptr %fsm_p, align 8
  %fsm_vok = icmp sge i64 %r_fsmv, 0
  br i1 %fsm_vok, label %bc_fsm_cmp, label %fail
bc_fsm_cmp:
  %r_fsmeb = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_fsmv, i32 128)
  %r_fsmand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsm_m, i64 %r_fsmeb, ptr @.g_t_i32)
  %r_fsmin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_fsmand, i64 %r_fsm_z, ptr @.g_t_i32)
  %r_fsm_a1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fsm_a, i64 %r_fsmin, ptr @.g_t_i1)
  br label %bc_fsm_next
bc_fsm_next:
  %r_fsm_a2 = phi i64 [ %r_fsm_a, %bc_fsm_step ], [ %r_fsm_a1, %bc_fsm_cmp ]
  %nfsmi = add i64 %fsmi, 1
  br label %bc_fsm_loop
bc_fsm_fin:
  br i1 %is_ni_f, label %bc_fsm_neg, label %bc_fsm_ret
bc_fsm_neg:
  %r_t1fsm = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nfsm = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_fsm_a, i64 %r_t1fsm, ptr @.g_t_i1)
  ret i64 %r_nfsm
bc_fsm_ret:
  ret i64 %r_fsm_a
bc_in_fs3:
  %fclo_v = load i64, ptr %fclo_p, align 8
  %fchi_v = load i64, ptr %fchi_p, align 8
  %r_fclo_c = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fclo_v)
  %r_fchi_c = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fchi_v)
  br label %bc_in_fs3_go
bc_in_fs3_go:
  %r_fclo = phi i64 [ %r_fclo_c, %bc_in_fs3 ], [ %r_fclo_d, %bc_fs_dd3 ]
  %r_fchi = phi i64 [ %r_fchi_c, %bc_in_fs3 ], [ %r_fchi_d, %bc_fs_dd3 ]
  %r_fs_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_fsnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fsnv = load i32, ptr %p_fsnv, align 4
  %fsnv64 = sext i32 %fsnv to i64
  %fs_unb = icmp ne i32 %use_next, 0
  br label %bc_fs_loop
bc_fs_loop:
  %fsi = phi i64 [ 0, %bc_in_fs3_go ], [ %nfsi, %bc_fs_next ]
  %r_fs_a = phi i64 [ %r_fs_a0, %bc_in_fs3_go ], [ %r_fs_a2, %bc_fs_next ]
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
  ; 3. x \in Nat / Int, or x \in S where S resolves via @gm_resolve_dom (Data, BOOLEAN, static lo..hi, etc.)
  %brn_is_id = icmp eq i32 %rk, 4
  br i1 %brn_is_id, label %bc_in_chk_ni, label %bc_in_dom0
bc_in_chk_ni:
  %p_bnis = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %bnis = load i32, ptr %p_bnis, align 4
  %nat_s2 = call i32 @intern_str(ptr @.g_nat_s, i64 3)
  %int_s2 = call i32 @intern_str(ptr @.g_int_s, i64 3)
  %is_b_nat = icmp eq i32 %bnis, %nat_s2
  br i1 %is_b_nat, label %bc_in_nat, label %bc_in_chk_int
bc_in_nat:
  %vx_nat = call i64 @gm_emit_i32(ptr %ctx, ptr %bl, i32 %use_next)
  %ok_vxn = icmp sge i64 %vx_nat, 0
  br i1 %ok_vxn, label %bc_in_nat2, label %fail
bc_in_nat2:
  %r_nz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %nat_op = select i1 %is_ni_f, ptr @.g_cmp_lt, ptr @.g_cmp_ge
  %r_nat = call i64 @gm_emit_binop(ptr %ctx, ptr %nat_op, i64 %vx_nat, i64 %r_nz, ptr @.g_t_i32)
  ret i64 %r_nat
bc_in_chk_int:
  %is_b_int = icmp eq i32 %bnis, %int_s2
  br i1 %is_b_int, label %bc_in_int, label %bc_in_dom0
bc_in_int:
  %bi_v = select i1 %is_ni_f, i64 0, i64 1
  %r_bi = call i64 @gm_emit_const_i1(ptr %ctx, i64 %bi_v)
  ret i64 %r_bi
bc_in_dom0:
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
  br i1 %has_rsi, label %bc_in_r2, label %bc_in_sos
bc_in_sos:
  ; 5. q \in Seq(T) for bounded GPU sequences (AST_CALL "Seq")
  %seq_rcall = icmp eq i32 %rk, 40
  br i1 %seq_rcall, label %bc_in_seq_chk, label %bc_in_sos_real
bc_in_seq_chk:
  %p_sq_cs = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %sq_cs = load i32, ptr %p_sq_cs, align 4
  %sq_want_s = call i32 @intern_str(ptr @.g_seq_s, i64 3)
  %sq_is_seq = icmp eq i32 %sq_cs, %sq_want_s
  %p_sq_cc = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %sq_cc = load i64, ptr %p_sq_cc, align 8
  %sq_c1 = icmp eq i64 %sq_cc, 1
  %sq_lk = load i32, ptr %bl, align 4
  %sq_lid = icmp eq i32 %sq_lk, 4
  %sq_ok1 = and i1 %sq_is_seq, %sq_c1
  %sq_ok = and i1 %sq_ok1, %sq_lid
  br i1 %sq_ok, label %bc_in_seq2, label %fail
bc_in_seq2:
  %p_sq_ls = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %sq_ls = load i32, ptr %p_sq_ls, align 4
  %sq_lsl = call i32 @gm_find_slot(ptr %ctx, i32 %sq_ls, i32 -100)
  %sq_hlsl = icmp sge i32 %sq_lsl, 0
  br i1 %sq_hlsl, label %bc_in_seq3, label %fail
bc_in_seq3:
  %p_sq_ci = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %sq_ci = load ptr, ptr %p_sq_ci, align 8
  %sq_dom = load ptr, ptr %sq_ci, align 8
  %sq_dlo_p = alloca i64, align 8
  %sq_dhi_p = alloca i64, align 8
  %sq_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %sq_dom, ptr %sq_dlo_p, ptr %sq_dhi_p, i32 0)
  %sq_db = icmp ne i32 %sq_dok, 0
  br i1 %sq_db, label %bc_in_seq4, label %bc_in_seq_cr
bc_in_seq_cr:
  ; Support q \in Seq(A \X B) for packed 2-tuple bounded sequences
  %sq_dk = load i32, ptr %sq_dom, align 4
  %sq_dbin = icmp eq i32 %sq_dk, 11
  br i1 %sq_dbin, label %bc_in_seq_cr2, label %fail
bc_in_seq_cr2:
  %sq_dbop = getelementptr inbounds %AstNode, ptr %sq_dom, i32 0, i32 1
  %sq_dbo = load i32, ptr %sq_dbop, align 4
  %sq_dis24 = icmp eq i32 %sq_dbo, 24
  br i1 %sq_dis24, label %bc_in_seq_cr3, label %fail
bc_in_seq_cr3:
  %sq_ca_p = getelementptr inbounds %AstNode, ptr %sq_dom, i32 0, i32 5
  %sq_ca = load ptr, ptr %sq_ca_p, align 8
  %sq_cb_p = getelementptr inbounds %AstNode, ptr %sq_dom, i32 0, i32 6
  %sq_cb = load ptr, ptr %sq_cb_p, align 8
  %sq_lo1_p = alloca i64, align 8
  %sq_hi1_p = alloca i64, align 8
  %sq_lo2_p = alloca i64, align 8
  %sq_hi2_p = alloca i64, align 8
  %sqc_ok1 = call i32 @gm_resolve_dom(ptr %ctx, ptr %sq_ca, ptr %sq_lo1_p, ptr %sq_hi1_p, i32 0)
  %sqc_b1 = icmp ne i32 %sqc_ok1, 0
  br i1 %sqc_b1, label %bc_in_seq_cr3b, label %bc_in_seq_cr_sub1
bc_in_seq_cr_sub1:
  %sqca_k = load i32, ptr %sq_ca, align 4
  %sqca_un = icmp eq i32 %sqca_k, 10
  br i1 %sqca_un, label %bc_in_seq_cr_sub1b, label %fail
bc_in_seq_cr_sub1b:
  %sqca_up = getelementptr inbounds %AstNode, ptr %sq_ca, i32 0, i32 1
  %sqca_uo = load i32, ptr %sqca_up, align 4
  %sqca_iss = icmp eq i32 %sqca_uo, 3
  br i1 %sqca_iss, label %bc_in_seq_cr_sub1c, label %fail
bc_in_seq_cr_sub1c:
  %sqca_c0p = getelementptr inbounds %AstNode, ptr %sq_ca, i32 0, i32 5
  %sqca_c0 = load ptr, ptr %sqca_c0p, align 8
  %sqca_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %sqca_cp, align 4
  %sqca_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %sqca_tk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %sqca_c0, i32 128, i32 0)
  %sqca_n32 = load i32, ptr %sqca_cp, align 4
  %sqca_n = sext i32 %sqca_n32 to i64
  %sqca_ok = icmp sgt i64 %sqca_n, 0
  br i1 %sqca_ok, label %bc_in_seq_cr_sub1d, label %fail
bc_in_seq_cr_sub1d:
  %sqca_p = shl i64 1, %sqca_n
  %sqca_h = sub i64 %sqca_p, 1
  store i64 0, ptr %sq_lo1_p, align 8
  store i64 %sqca_h, ptr %sq_hi1_p, align 8
  br label %bc_in_seq_cr3b
bc_in_seq_cr3b:
  %sqc_ok2 = call i32 @gm_resolve_dom(ptr %ctx, ptr %sq_cb, ptr %sq_lo2_p, ptr %sq_hi2_p, i32 0)
  %sqc_b2 = icmp ne i32 %sqc_ok2, 0
  br i1 %sqc_b2, label %bc_in_seq_cr4, label %bc_in_seq_cr_sub2
bc_in_seq_cr_sub2:
  %sqcb_k = load i32, ptr %sq_cb, align 4
  %sqcb_un = icmp eq i32 %sqcb_k, 10
  br i1 %sqcb_un, label %bc_in_seq_cr_sub2b, label %fail
bc_in_seq_cr_sub2b:
  %sqcb_up = getelementptr inbounds %AstNode, ptr %sq_cb, i32 0, i32 1
  %sqcb_uo = load i32, ptr %sqcb_up, align 4
  %sqcb_iss = icmp eq i32 %sqcb_uo, 3
  br i1 %sqcb_iss, label %bc_in_seq_cr_sub2c, label %fail
bc_in_seq_cr_sub2c:
  %sqcb_c0p = getelementptr inbounds %AstNode, ptr %sq_cb, i32 0, i32 5
  %sqcb_c0 = load ptr, ptr %sqcb_c0p, align 8
  %sqcb_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %sqcb_cp, align 4
  %sqcb_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %sqcb_tk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %sqcb_c0, i32 128, i32 0)
  %sqcb_n32 = load i32, ptr %sqcb_cp, align 4
  %sqcb_n = sext i32 %sqcb_n32 to i64
  %sqcb_ok = icmp sgt i64 %sqcb_n, 0
  br i1 %sqcb_ok, label %bc_in_seq_cr_sub2d, label %fail
bc_in_seq_cr_sub2d:
  %sqcb_p = shl i64 1, %sqcb_n
  %sqcb_h = sub i64 %sqcb_p, 1
  store i64 0, ptr %sq_lo2_p, align 8
  store i64 %sqcb_h, ptr %sq_hi2_p, align 8
  br label %bc_in_seq_cr4
bc_in_seq_cr4:
  %sq_lo1 = load i64, ptr %sq_lo1_p, align 8
  %sq_hi1 = load i64, ptr %sq_hi1_p, align 8
  %sq_lo2 = load i64, ptr %sq_lo2_p, align 8
  %sq_hi2 = load i64, ptr %sq_hi2_p, align 8
  %r_sqc_l1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_lo1)
  %r_sqc_h1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_hi1)
  %r_sqc_l2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_lo2)
  %r_sqc_h2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_hi2)
  %r_sqc_14 = call i64 @gm_emit_const_i32(ptr %ctx, i64 14)
  %r_sqc_mk = call i64 @gm_emit_const_i32(ptr %ctx, i64 16383)
  %sqc_unb = icmp ne i32 %use_next, 0
  %sqc_lsl64 = sext i32 %sq_lsl to i64
  %sqc_lnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sqc_lsl64
  %sqc_lcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sqc_lsl64
  %sqc_lnr = load i64, ptr %sqc_lnrp, align 8
  %sqc_lcr = load i64, ptr %sqc_lcrp, align 8
  %r_sqc_len = select i1 %sqc_unb, i64 %sqc_lnr, i64 %sqc_lcr
  %r_sqc_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_sqcnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %sqcnv = load i32, ptr %p_sqcnv, align 4
  %sqcnv64 = sext i32 %sqcnv to i64
  br label %bc_sqc_l
bc_sqc_l:
  %sqci = phi i64 [ 0, %bc_in_seq_cr4 ], [ %nsqci, %bc_sqc_n ]
  %r_sqca = phi i64 [ %r_sqc_a0, %bc_in_seq_cr4 ], [ %r_sqca2, %bc_sqc_n ]
  %sqcd = icmp sge i64 %sqci, %sqcnv64
  br i1 %sqcd, label %bc_sqc_fin, label %bc_sqc_s
bc_sqc_s:
  %sqc_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sqci
  %sqc_vs = load i32, ptr %sqc_vp, align 4
  %sqc_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sqci
  %sqc_fs = load i32, ptr %sqc_fp, align 4
  %sqc_m1 = icmp eq i32 %sqc_vs, %sq_ls
  %sqc_m2a = icmp slt i32 %sqc_fs, 0
  %sqc_m2b = icmp sgt i32 %sqc_fs, -100
  %sqc_m2 = and i1 %sqc_m2a, %sqc_m2b
  %sqc_m = and i1 %sqc_m1, %sqc_m2
  br i1 %sqc_m, label %bc_sqc_chk, label %bc_sqc_n
bc_sqc_chk:
  %sqc_enrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sqci
  %sqc_ecrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sqci
  %sqc_enr = load i64, ptr %sqc_enrp, align 8
  %sqc_ecr = load i64, ptr %sqc_ecrp, align 8
  %r_sqc_ev = select i1 %sqc_unb, i64 %sqc_enr, i64 %sqc_ecr
  %sqc_neg = sub i32 0, %sqc_fs
  %sqc_k32 = sub i32 %sqc_neg, 1
  %sqc_k64 = sext i32 %sqc_k32 to i64
  %r_sqc_k = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sqc_k64)
  %r_sqc_oob = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_sqc_k, i64 %r_sqc_len, ptr @.g_t_i32)
  %r_sqc_sh = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %r_sqc_ev, i64 %r_sqc_14, ptr @.g_t_i32)
  %r_sqc_e1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqc_sh, i64 %r_sqc_mk, ptr @.g_t_i32)
  %r_sqc_e2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqc_ev, i64 %r_sqc_mk, ptr @.g_t_i32)
  %r_sqc_g1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_sqc_e1, i64 %r_sqc_l1, ptr @.g_t_i32)
  %r_sqc_le1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_sqc_e1, i64 %r_sqc_h1, ptr @.g_t_i32)
  %r_sqc_in1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqc_g1, i64 %r_sqc_le1, ptr @.g_t_i1)
  %r_sqc_g2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_sqc_e2, i64 %r_sqc_l2, ptr @.g_t_i32)
  %r_sqc_le2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_sqc_e2, i64 %r_sqc_h2, ptr @.g_t_i32)
  %r_sqc_in2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqc_g2, i64 %r_sqc_le2, ptr @.g_t_i1)
  %r_sqc_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqc_in1, i64 %r_sqc_in2, ptr @.g_t_i1)
  %r_sqc_ok = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sqc_oob, i64 %r_sqc_in, ptr @.g_t_i1)
  %r_sqc_and = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqca, i64 %r_sqc_ok, ptr @.g_t_i1)
  br label %bc_sqc_n
bc_sqc_n:
  %r_sqca2 = phi i64 [ %r_sqca, %bc_sqc_s ], [ %r_sqc_and, %bc_sqc_chk ]
  %nsqci = add i64 %sqci, 1
  br label %bc_sqc_l
bc_sqc_fin:
  br i1 %is_ni_f, label %bc_sqc_inv, label %bc_sqc_ret
bc_sqc_inv:
  %r_sqc_c1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_sqc_inv = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_sqca, i64 %r_sqc_c1, ptr @.g_t_i1)
  ret i64 %r_sqc_inv
bc_sqc_ret:
  ret i64 %r_sqca
bc_in_seq4:
  %sq_dlo = load i64, ptr %sq_dlo_p, align 8
  %sq_dhi = load i64, ptr %sq_dhi_p, align 8
  %r_sq_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_dlo)
  %r_sq_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_dhi)
  %sq_unb = icmp ne i32 %use_next, 0
  %sq_lsl64 = sext i32 %sq_lsl to i64
  %sq_lnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sq_lsl64
  %sq_lcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sq_lsl64
  %sq_lnr = load i64, ptr %sq_lnrp, align 8
  %sq_lcr = load i64, ptr %sq_lcrp, align 8
  %r_sq_len = select i1 %sq_unb, i64 %sq_lnr, i64 %sq_lcr
  %r_sq_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %p_sqnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %sqnv = load i32, ptr %p_sqnv, align 4
  %sqnv64 = sext i32 %sqnv to i64
  br label %bc_sq_l
bc_sq_l:
  %sqi = phi i64 [ 0, %bc_in_seq4 ], [ %nsqi, %bc_sq_n ]
  %r_sqa = phi i64 [ %r_sq_a0, %bc_in_seq4 ], [ %r_sqa2, %bc_sq_n ]
  %sqd = icmp sge i64 %sqi, %sqnv64
  br i1 %sqd, label %bc_sq_fin, label %bc_sq_s
bc_sq_s:
  %sq_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sqi
  %sq_vs = load i32, ptr %sq_vp, align 4
  %sq_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sqi
  %sq_fs = load i32, ptr %sq_fp, align 4
  %sq_m1 = icmp eq i32 %sq_vs, %sq_ls
  %sq_m2a = icmp slt i32 %sq_fs, 0
  %sq_m2b = icmp sgt i32 %sq_fs, -100
  %sq_m2 = and i1 %sq_m2a, %sq_m2b
  %sq_m = and i1 %sq_m1, %sq_m2
  br i1 %sq_m, label %bc_sq_chk, label %bc_sq_n
bc_sq_chk:
  %sq_enrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sqi
  %sq_ecrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sqi
  %sq_enr = load i64, ptr %sq_enrp, align 8
  %sq_ecr = load i64, ptr %sq_ecrp, align 8
  %r_sq_ev = select i1 %sq_unb, i64 %sq_enr, i64 %sq_ecr
  %sq_neg = sub i32 0, %sq_fs
  %sq_k32 = sub i32 %sq_neg, 1
  %sq_k64 = sext i32 %sq_k32 to i64
  %r_sq_k = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_k64)
  %r_sq_oob = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_sq_k, i64 %r_sq_len, ptr @.g_t_i32)
  %r_sq_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_sq_ev, i64 %r_sq_lo, ptr @.g_t_i32)
  %r_sq_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_sq_ev, i64 %r_sq_hi, ptr @.g_t_i32)
  %r_sq_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sq_ge, i64 %r_sq_le, ptr @.g_t_i1)
  %r_sq_ok = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sq_oob, i64 %r_sq_in, ptr @.g_t_i1)
  %r_sq_and = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_sqa, i64 %r_sq_ok, ptr @.g_t_i1)
  br label %bc_sq_n
bc_sq_n:
  %r_sqa2 = phi i64 [ %r_sqa, %bc_sq_s ], [ %r_sq_and, %bc_sq_chk ]
  %nsqi = add i64 %sqi, 1
  br label %bc_sq_l
bc_sq_fin:
  br i1 %is_ni_f, label %bc_sq_neg, label %bc_sq_ret
bc_sq_neg:
  %r_t1sq = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nsq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_sqa, i64 %r_t1sq, ptr @.g_t_i1)
  ret i64 %r_nsq
bc_sq_ret:
  ret i64 %r_sqa
bc_in_sos_real:
  ; 6. set_var \in ConstSetOfSets (e.g. dealer \in Offers) OR {a, b} \in ConstSetOfSets OR <<a, b>> \in ConstSetOfTuples
  %sos_lk = load i32, ptr %bl, align 4
  %sos_lid = icmp eq i32 %sos_lk, 4
  br i1 %sos_lid, label %bc_sos_setvar, label %bc_sos_pair
bc_sos_setvar:
  %sv_sos = call ptr @gm_resolve_const_sos(ptr %ctx, ptr %brn)
  %sv_hsos = icmp ne ptr %sv_sos, null
  br i1 %sv_hsos, label %bc_sos_sv2, label %fail
bc_sos_sv2:
  %p_svs = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %svs = load i32, ptr %p_svs, align 4
  %sv_sl = call i32 @gm_find_slot(ptr %ctx, i32 %svs, i32 0)
  %sv_hsl = icmp sge i32 %sv_sl, 0
  br i1 %sv_hsl, label %bc_sos_sv3, label %fail
bc_sos_sv3:
  %sv_sl64 = sext i32 %sv_sl to i64
  %sv_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %sv_sl64
  %sv_isv = load i32, ptr %sv_isp, align 4
  %sv_isset = icmp ne i32 %sv_isv, 0
  br i1 %sv_isset, label %bc_sos_sv4, label %fail
bc_sos_sv4:
  %r_sv_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %bl, i32 %use_next, i32 %sv_sl)
  %sv_mok = icmp sge i64 %r_sv_m, 0
  br i1 %sv_mok, label %bc_sos_sv5, label %fail
bc_sos_sv5:
  %p_sv_ei = getelementptr inbounds %AstNode, ptr %sv_sos, i32 0, i32 8
  %sv_ei = load ptr, ptr %p_sv_ei, align 8
  %p_sv_ec = getelementptr inbounds %AstNode, ptr %sv_sos, i32 0, i32 9
  %sv_ec = load i64, ptr %p_sv_ec, align 8
  %r_sv_a0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %bc_sos_svl
bc_sos_svl:
  %svi = phi i64 [ 0, %bc_sos_sv5 ], [ %nsvi, %bc_sos_svn ]
  %r_sva = phi i64 [ %r_sv_a0, %bc_sos_sv5 ], [ %r_sva2, %bc_sos_svn ]
  %svd = icmp sge i64 %svi, %sv_ec
  br i1 %svd, label %bc_sos_svfin, label %bc_sos_svs
bc_sos_svs:
  %sv_ep = getelementptr inbounds ptr, ptr %sv_ei, i64 %svi
  %sv_en = load ptr, ptr %sv_ep, align 8
  %r_sv_em = call i64 @gm_emit_set_mask(ptr %ctx, ptr %sv_en, i32 %use_next, i32 %sv_sl)
  %sv_eok = icmp sge i64 %r_sv_em, 0
  br i1 %sv_eok, label %bc_sos_svn, label %fail
bc_sos_svn:
  %r_sv_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_sv_m, i64 %r_sv_em, ptr @.g_t_i32)
  %r_sva2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sva, i64 %r_sv_eq, ptr @.g_t_i1)
  %nsvi = add i64 %svi, 1
  br label %bc_sos_svl
bc_sos_svfin:
  br i1 %is_ni_f, label %bc_sos_svneg, label %bc_sos_svret
bc_sos_svneg:
  %r_t1sv = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nsv = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_sva, i64 %r_t1sv, ptr @.g_t_i1)
  ret i64 %r_nsv
bc_sos_svret:
  ret i64 %r_sva
bc_sos_pair:
  %sos_lse = icmp eq i32 %sos_lk, 23
  %sos_ltup = icmp eq i32 %sos_lk, 26
  %sos_l_ok = or i1 %sos_lse, %sos_ltup
  %sos_rid = icmp eq i32 %rk, 4
  %sos_ok0 = and i1 %sos_l_ok, %sos_rid
  br i1 %sos_ok0, label %bc_sos_lu, label %fail
bc_sos_lu:
  %p_sos_rs = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %sos_rs = load i32, ptr %p_sos_rs, align 4
  %p_sos_cfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %sos_cfg = load ptr, ptr %p_sos_cfg, align 8
  %p_sos_ca = getelementptr inbounds %Config, ptr %sos_cfg, i32 0, i32 8
  %sos_ca = load ptr, ptr %p_sos_ca, align 8
  %p_sos_nc = getelementptr inbounds %Config, ptr %sos_cfg, i32 0, i32 9
  %sos_nc = load i64, ptr %p_sos_nc, align 8
  br label %bc_sos_cfgl
bc_sos_cfgl:
  %sosci = phi i64 [ 0, %bc_sos_lu ], [ %nsosci, %bc_sos_cfgn ]
  %soscd = icmp sge i64 %sosci, %sos_nc
  br i1 %soscd, label %bc_sos_op, label %bc_sos_cfgs
bc_sos_cfgs:
  %soscsl = getelementptr inbounds ptr, ptr %sos_ca, i64 %sosci
  %soscp = load ptr, ptr %soscsl, align 8
  %sos_lhsp = getelementptr inbounds %AstNode, ptr %soscp, i32 0, i32 1
  %sos_lhs = load i32, ptr %sos_lhsp, align 4
  %sos_cm = icmp eq i32 %sos_lhs, %sos_rs
  br i1 %sos_cm, label %bc_sos_cfgh, label %bc_sos_cfgn
bc_sos_cfgh:
  %sos_rp = getelementptr inbounds %AstNode, ptr %soscp, i32 0, i32 5
  %sos_rn = load ptr, ptr %sos_rp, align 8
  %sos_rnn = icmp ne ptr %sos_rn, null
  br i1 %sos_rnn, label %bc_sos_chk, label %fail
bc_sos_cfgn:
  %nsosci = add i64 %sosci, 1
  br label %bc_sos_cfgl
bc_sos_op:
  %p_sos_mod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %sos_mod = load ptr, ptr %p_sos_mod, align 8
  %sos_opn = call ptr @module_find_op(ptr %sos_mod, i32 %sos_rs)
  %sos_hop = icmp ne ptr %sos_opn, null
  br i1 %sos_hop, label %bc_sos_op2, label %fail
bc_sos_op2:
  %p_sos_ob = getelementptr inbounds %AstNode, ptr %sos_opn, i32 0, i32 5
  %sos_ob = load ptr, ptr %p_sos_ob, align 8
  %sos_obnn = icmp ne ptr %sos_ob, null
  br i1 %sos_obnn, label %bc_sos_chk, label %fail
bc_sos_chk:
  %sos_set0 = phi ptr [ %sos_rn, %bc_sos_cfgh ], [ %sos_ob, %bc_sos_op2 ]
  %sos_sk0 = load i32, ptr %sos_set0, align 4
  %sos_is_id0 = icmp eq i32 %sos_sk0, 4
  br i1 %sos_is_id0, label %bc_sos_deref, label %bc_sos_chk2
bc_sos_deref:
  %p_sos_ds = getelementptr inbounds %AstNode, ptr %sos_set0, i32 0, i32 1
  %sos_ds = load i32, ptr %p_sos_ds, align 4
  %p_sos_dm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %sos_dm = load ptr, ptr %p_sos_dm, align 8
  %sos_dop = call ptr @module_find_op(ptr %sos_dm, i32 %sos_ds)
  %sos_hdop = icmp ne ptr %sos_dop, null
  br i1 %sos_hdop, label %bc_sos_deref2, label %fail
bc_sos_deref2:
  %p_sos_db = getelementptr inbounds %AstNode, ptr %sos_dop, i32 0, i32 5
  %sos_db = load ptr, ptr %p_sos_db, align 8
  %sos_dbnn = icmp ne ptr %sos_db, null
  br i1 %sos_dbnn, label %bc_sos_chk2, label %fail
bc_sos_chk2:
  %sos_set = phi ptr [ %sos_set0, %bc_sos_chk ], [ %sos_db, %bc_sos_deref2 ]
  %sos_sk = load i32, ptr %sos_set, align 4
  %sos_is_se = icmp eq i32 %sos_sk, 23
  br i1 %sos_is_se, label %bc_sos_lhs, label %fail
bc_sos_lhs:
  %p_sos_lc = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 9
  %sos_lc = load i64, ptr %p_sos_lc, align 8
  %sos_lc2 = icmp eq i64 %sos_lc, 2
  br i1 %sos_lc2, label %bc_sos_l2, label %fail
bc_sos_l2:
  %p_sos_li = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 8
  %sos_li = load ptr, ptr %p_sos_li, align 8
  %sos_l0n = load ptr, ptr %sos_li, align 8
  %sos_l1p = getelementptr inbounds ptr, ptr %sos_li, i64 1
  %sos_l1n = load ptr, ptr %sos_l1p, align 8
  %r_sl0 = call i64 @gm_emit_i32(ptr %ctx, ptr %sos_l0n, i32 %use_next)
  %r_sl1 = call i64 @gm_emit_i32(ptr %ctx, ptr %sos_l1n, i32 %use_next)
  %sl_ok0 = icmp sge i64 %r_sl0, 0
  %sl_ok1 = icmp sge i64 %r_sl1, 0
  %sl_ok = and i1 %sl_ok0, %sl_ok1
  br i1 %sl_ok, label %bc_sos_iter0, label %fail
bc_sos_iter0:
  %p_sos_ei = getelementptr inbounds %AstNode, ptr %sos_set, i32 0, i32 8
  %sos_ei = load ptr, ptr %p_sos_ei, align 8
  %p_sos_ec = getelementptr inbounds %AstNode, ptr %sos_set, i32 0, i32 9
  %sos_ec = load i64, ptr %p_sos_ec, align 8
  %r_sos0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %bc_sos_loop
bc_sos_loop:
  %sosi = phi i64 [ 0, %bc_sos_iter0 ], [ %nsosi, %bc_sos_next ]
  %r_sosa = phi i64 [ %r_sos0, %bc_sos_iter0 ], [ %r_sosa2, %bc_sos_next ]
  %sosd = icmp sge i64 %sosi, %sos_ec
  br i1 %sosd, label %bc_sos_fin, label %bc_sos_step
bc_sos_step:
  %sos_ep = getelementptr inbounds ptr, ptr %sos_ei, i64 %sosi
  %sos_en = load ptr, ptr %sos_ep, align 8
  %sos_ek = load i32, ptr %sos_en, align 4
  %sos_ese = icmp eq i32 %sos_ek, %sos_lk
  br i1 %sos_ese, label %bc_sos_s2, label %fail
bc_sos_s2:
  %p_sos_enc = getelementptr inbounds %AstNode, ptr %sos_en, i32 0, i32 9
  %sos_enc = load i64, ptr %p_sos_enc, align 8
  %sos_enc2 = icmp eq i64 %sos_enc, 2
  br i1 %sos_enc2, label %bc_sos_s3, label %bc_sos_skip
bc_sos_skip:
  br label %bc_sos_next
bc_sos_s3:
  %p_sos_eni = getelementptr inbounds %AstNode, ptr %sos_en, i32 0, i32 8
  %sos_eni = load ptr, ptr %p_sos_eni, align 8
  %sos_e0n = load ptr, ptr %sos_eni, align 8
  %sos_e1p = getelementptr inbounds ptr, ptr %sos_eni, i64 1
  %sos_e1n = load ptr, ptr %sos_e1p, align 8
  %r_se0v = call i64 @gm_emit_i32(ptr %ctx, ptr %sos_e0n, i32 %use_next)
  %r_se1v = call i64 @gm_emit_i32(ptr %ctx, ptr %sos_e1n, i32 %use_next)
  %se_ok0 = icmp sge i64 %r_se0v, 0
  %se_ok1 = icmp sge i64 %r_se1v, 0
  %se_ok = and i1 %se_ok0, %se_ok1
  br i1 %se_ok, label %bc_sos_cmp, label %fail
bc_sos_cmp:
  %r_m00 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_sl0, i64 %r_se0v, ptr @.g_t_i32)
  %r_m11 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_sl1, i64 %r_se1v, ptr @.g_t_i32)
  %r_ma = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_m00, i64 %r_m11, ptr @.g_t_i1)
  br i1 %sos_ltup, label %bc_sos_cmp_tup, label %bc_sos_cmp_set
bc_sos_cmp_tup:
  %r_sosa_t = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sosa, i64 %r_ma, ptr @.g_t_i1)
  br label %bc_sos_next
bc_sos_cmp_set:
  %r_m01 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_sl0, i64 %r_se1v, ptr @.g_t_i32)
  %r_m10 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_sl1, i64 %r_se0v, ptr @.g_t_i32)
  %r_mb = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_m01, i64 %r_m10, ptr @.g_t_i1)
  %r_mab = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_ma, i64 %r_mb, ptr @.g_t_i1)
  %r_sosa_hit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sosa, i64 %r_mab, ptr @.g_t_i1)
  br label %bc_sos_next
bc_sos_next:
  %r_sosa2 = phi i64 [ %r_sosa, %bc_sos_skip ], [ %r_sosa_t, %bc_sos_cmp_tup ], [ %r_sosa_hit, %bc_sos_cmp_set ]
  %nsosi = add i64 %sosi, 1
  br label %bc_sos_loop
bc_sos_fin:
  br i1 %is_ni_f, label %bc_sos_neg, label %bc_sos_ret
bc_sos_neg:
  %r_t1sos = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  %r_nsos = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_sosa, i64 %r_t1sos, ptr @.g_t_i1)
  ret i64 %r_nsos
bc_sos_ret:
  ret i64 %r_sosa
bc_in_r2:
  %blk = load i32, ptr %bl, align 4
  %bl_id = icmp eq i32 %blk, 4
  br i1 %bl_id, label %bc_in_r3, label %fail
bc_in_r3:
  %p_bls = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %bls0 = load i32, ptr %p_bls, align 4
  %bir_unp = alloca i32, align 4
  store i32 %use_next, ptr %bir_unp, align 4
  %bls = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %bls0, ptr %bir_unp)
  %p_rfi = getelementptr inbounds %AstNode, ptr %rs_in, i32 0, i32 8
  %rfi = load ptr, ptr %p_rfi, align 8
  %p_rfc = getelementptr inbounds %AstNode, ptr %rs_in, i32 0, i32 9
  %rfc = load i64, ptr %p_rfc, align 8
  %r_true0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %bc_in_rloop
bc_in_rloop:
  %ri_f = phi i64 [ 0, %bc_in_r3 ], [ %nri_f, %bc_in_rnext ]
  %racc_f = phi i64 [ %r_true0, %bc_in_r3 ], [ %nracc_f_j, %bc_in_rnext ]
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
  %rf_k0 = load i32, ptr %rfdom, align 4
  %rf_is_fs = icmp eq i32 %rf_k0, 35
  br i1 %rf_is_fs, label %bc_in_rstep3_fs, label %bc_in_rstep3_sc
bc_in_rstep3_fs:
  %p_rff_c = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 6
  %rff_c = load ptr, ptr %p_rff_c, align 8
  %rff_lo_p = alloca i64, align 8
  %rff_hi_p = alloca i64, align 8
  %rff_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %rff_c, ptr %rff_lo_p, ptr %rff_hi_p, i32 0)
  %rff_db = icmp ne i32 %rff_dok, 0
  br i1 %rff_db, label %bc_in_rfs_dom, label %bc_in_rfs_sm
bc_in_rfs_dom:
  %rff_dlo = load i64, ptr %rff_lo_p, align 8
  %rff_dhi = load i64, ptr %rff_hi_p, align 8
  %r_rff_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rff_dlo)
  %r_rff_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rff_dhi)
  br label %bc_in_rfs_go
bc_in_rfs_sm:
  %rff_cp128 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %rff_cp128, align 4
  %rff_tk128 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %rff_tk128, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %rff_c, i32 128, i32 0)
  %r_rff_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %rff_c, i32 %use_next, i32 128)
  %rff_smok = icmp sge i64 %r_rff_sm, 0
  br i1 %rff_smok, label %bc_in_rfs_go, label %fail
bc_in_rfs_go:
  %rff_use_d = phi i1 [ true, %bc_in_rfs_dom ], [ false, %bc_in_rfs_sm ]
  %r_rff_p1 = phi i64 [ %r_rff_lo, %bc_in_rfs_dom ], [ %r_rff_sm, %bc_in_rfs_sm ]
  %r_rff_p2 = phi i64 [ %r_rff_hi, %bc_in_rfs_dom ], [ 0, %bc_in_rfs_sm ]
  %p_rffnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %rffnv = load i32, ptr %p_rffnv, align 4
  %rffnv64 = sext i32 %rffnv to i64
  br label %bc_in_rfs_l
bc_in_rfs_l:
  %rffi = phi i64 [ 0, %bc_in_rfs_go ], [ %nrffi, %bc_in_rfs_n ]
  %r_rffa = phi i64 [ %racc_f, %bc_in_rfs_go ], [ %r_rffa2, %bc_in_rfs_n ]
  %rffd = icmp sge i64 %rffi, %rffnv64
  br i1 %rffd, label %bc_in_rnext, label %bc_in_rfs_s
bc_in_rfs_s:
  %rff_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %rffi
  %rff_vs = load i32, ptr %rff_vp, align 4
  %rff_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %rffi
  %rff_fs = load i32, ptr %rff_fp, align 4
  %rff_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %rffi
  %rff_rs = load i32, ptr %rff_rp, align 4
  %rff_m1 = icmp eq i32 %rff_vs, %bls
  %rff_m2 = icmp eq i32 %rff_fs, %rfs
  %rff_m3 = icmp slt i32 %rff_rs, 0
  %rff_m12 = and i1 %rff_m1, %rff_m2
  %rff_m = and i1 %rff_m12, %rff_m3
  br i1 %rff_m, label %bc_in_rfs_chk, label %bc_in_rfs_n
bc_in_rfs_chk:
  %rff_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rffi
  %rff_cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %rffi
  %rff_nr = load i64, ptr %rff_np, align 8
  %rff_cr = load i64, ptr %rff_cp, align 8
  %r_rff_v = select i1 %use_nb, i64 %rff_nr, i64 %rff_cr
  br i1 %rff_use_d, label %bc_in_rfs_cd, label %bc_in_rfs_cs
bc_in_rfs_cd:
  %r_rff_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_rff_v, i64 %r_rff_p1, ptr @.g_t_i32)
  %r_rff_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_rff_v, i64 %r_rff_p2, ptr @.g_t_i32)
  %r_rff_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_rff_ge, i64 %r_rff_le, ptr @.g_t_i1)
  %r_rff_a1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_rffa, i64 %r_rff_in, ptr @.g_t_i1)
  br label %bc_in_rfs_n
bc_in_rfs_cs:
  %r_rff_eb = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_rff_v, i32 128)
  %r_rff_ba = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_rff_p1, i64 %r_rff_eb, ptr @.g_t_i32)
  %r_rff_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_rff_in2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_rff_ba, i64 %r_rff_z, ptr @.g_t_i32)
  %r_rff_a2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_rffa, i64 %r_rff_in2, ptr @.g_t_i1)
  br label %bc_in_rfs_n
bc_in_rfs_n:
  %r_rffa2 = phi i64 [ %r_rffa, %bc_in_rfs_s ], [ %r_rff_a1, %bc_in_rfs_cd ], [ %r_rff_a2, %bc_in_rfs_cs ]
  %nrffi = add i64 %rffi, 1
  br label %bc_in_rfs_l
bc_in_rstep3_sc:
  %rf_lo_p = alloca i64, align 8
  %rf_hi_p = alloca i64, align 8
  %rf_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %rfdom, ptr %rf_lo_p, ptr %rf_hi_p, i32 0)
  %rf_db = icmp ne i32 %rf_dok, 0
  br i1 %rf_db, label %bc_in_rstep3_dom, label %bc_in_rstep3_dd
bc_in_rstep3_dom:
  %rf_dlo = load i64, ptr %rf_lo_p, align 8
  %rf_dhi = load i64, ptr %rf_hi_p, align 8
  %r_flo_d = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rf_dlo)
  %r_fhi_d = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rf_dhi)
  br label %bc_in_rstep3_cmp
bc_in_rstep3_dd:
  %rf_k = load i32, ptr %rfdom, align 4
  %rf_is_id = icmp eq i32 %rf_k, 4
  br i1 %rf_is_id, label %bc_in_rstep3_ni, label %bc_in_rstep3_ddb
bc_in_rstep3_ni:
  %p_rfnis = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 1
  %rfnis = load i32, ptr %p_rfnis, align 4
  %rf_nat_s = call i32 @intern_str(ptr @.g_nat_s, i64 3)
  %rf_int_s = call i32 @intern_str(ptr @.g_int_s, i64 3)
  %rf_is_int = icmp eq i32 %rfnis, %rf_int_s
  br i1 %rf_is_int, label %bc_in_rstep3_int, label %bc_in_rstep3_chk_nat
bc_in_rstep3_int:
  br label %bc_in_rnext
bc_in_rstep3_chk_nat:
  %rf_is_nat = icmp eq i32 %rfnis, %rf_nat_s
  br i1 %rf_is_nat, label %bc_in_rstep3_nat, label %bc_in_rstep3_setm
bc_in_rstep3_setm:
  %rf_cp128 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %rf_cp128, align 4
  %rf_tk128 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %rf_tk128, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %rfdom, i32 128, i32 0)
  %r_rf_sm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %rfdom, i32 %use_next, i32 128)
  %rf_smok = icmp sge i64 %r_rf_sm, 0
  br i1 %rf_smok, label %bc_in_rstep3_setm2, label %fail
bc_in_rstep3_setm2:
  %r_rf_eb = call i64 @gm_emit_elem_bit(ptr %ctx, i64 %r_fval, i32 128)
  %r_rf_ba = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_rf_sm, i64 %r_rf_eb, ptr @.g_t_i32)
  %r_rf_z1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_rf_ins = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_rf_ba, i64 %r_rf_z1, ptr @.g_t_i32)
  %nracc_fsm = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %racc_f, i64 %r_rf_ins, ptr @.g_t_i1)
  br label %bc_in_rnext
bc_in_rstep3_nat:
  %r_rf_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_rf_nge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_fval, i64 %r_rf_z, ptr @.g_t_i32)
  %nracc_fn = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %racc_f, i64 %r_rf_nge, ptr @.g_t_i1)
  br label %bc_in_rnext
bc_in_rstep3_ddb:
  %rf_is_un = icmp eq i32 %rf_k, 10
  br i1 %rf_is_un, label %bc_in_rstep3_sub, label %bc_in_rstep3_ddb0
bc_in_rstep3_sub:
  %rf_uop = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 1
  %rf_uo = load i32, ptr %rf_uop, align 4
  %rf_iss = icmp eq i32 %rf_uo, 3
  br i1 %rf_iss, label %bc_in_rstep3_sub2, label %fail
bc_in_rstep3_sub2:
  %rf_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %rs64
  %rf_isv = load i32, ptr %rf_isp, align 4
  %rf_isset = icmp ne i32 %rf_isv, 0
  br i1 %rf_isset, label %bc_in_rstep3_sub3, label %fail
bc_in_rstep3_sub3:
  %rf_sc0p = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 5
  %rf_sc0 = load ptr, ptr %rf_sc0p, align 8
  %r_rf_um = call i64 @gm_emit_set_mask(ptr %ctx, ptr %rf_sc0, i32 %use_next, i32 %rslot)
  %rf_umok = icmp sge i64 %r_rf_um, 0
  br i1 %rf_umok, label %bc_in_rstep3_sub4, label %fail
bc_in_rstep3_sub4:
  %r_rf_m1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 -1)
  %r_rf_nu = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %r_rf_um, i64 %r_rf_m1, ptr @.g_t_i32)
  %r_rf_ex = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_fval, i64 %r_rf_nu, ptr @.g_t_i32)
  %r_rf_z0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_rf_sok = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_rf_ex, i64 %r_rf_z0, ptr @.g_t_i32)
  %nracc_fs = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %racc_f, i64 %r_rf_sok, ptr @.g_t_i1)
  br label %bc_in_rnext
bc_in_rstep3_ddb0:
  %rf_is_b = icmp eq i32 %rf_k, 11
  br i1 %rf_is_b, label %bc_in_rstep3_dd2, label %bc_in_rstep3_setm
bc_in_rstep3_dd2:
  %p_rfl_bo = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 1
  %rfl_bo = load i32, ptr %p_rfl_bo, align 4
  %rfl_is_dd = icmp eq i32 %rfl_bo, 17
  br i1 %rfl_is_dd, label %bc_in_rstep3_dd3, label %bc_in_rstep3_setm
bc_in_rstep3_dd3:
  %p_rfl = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 5
  %rfl = load ptr, ptr %p_rfl, align 8
  %p_rfh = getelementptr inbounds %AstNode, ptr %rfdom, i32 0, i32 6
  %rfh = load ptr, ptr %p_rfh, align 8
  %r_flo_s = call i64 @gm_emit_i32(ptr %ctx, ptr %rfl, i32 %use_next)
  %r_fhi_s = call i64 @gm_emit_i32(ptr %ctx, ptr %rfh, i32 %use_next)
  %rf_ok1 = icmp sge i64 %r_flo_s, 0
  %rf_ok2 = icmp sge i64 %r_fhi_s, 0
  %rf_ok12 = and i1 %rf_ok1, %rf_ok2
  br i1 %rf_ok12, label %bc_in_rstep3_cmp, label %fail
bc_in_rstep3_cmp:
  %r_flo = phi i64 [ %r_flo_d, %bc_in_rstep3_dom ], [ %r_flo_s, %bc_in_rstep3_dd3 ]
  %r_fhi = phi i64 [ %r_fhi_d, %bc_in_rstep3_dom ], [ %r_fhi_s, %bc_in_rstep3_dd3 ]
  %rf_ge = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ge, i64 %r_fval, i64 %r_flo, ptr @.g_t_i32)
  %rf_le = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_fval, i64 %r_fhi, ptr @.g_t_i32)
  %rf_in = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %rf_ge, i64 %rf_le, ptr @.g_t_i1)
  %nracc_f = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %racc_f, i64 %rf_in, ptr @.g_t_i1)
  br label %bc_in_rnext
bc_in_rnext:
  %nracc_f_j = phi i64 [ %nracc_f, %bc_in_rstep3_cmp ], [ %racc_f, %bc_in_rstep3_int ], [ %nracc_fn, %bc_in_rstep3_nat ], [ %nracc_fs, %bc_in_rstep3_sub4 ], [ %nracc_fsm, %bc_in_rstep3_setm2 ], [ %r_rffa, %bc_in_rfs_l ]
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
  %st_b = call i32 @gm_fold_cond_static(ptr %ctx, ptr %ic)
  %st_bt = icmp eq i32 %st_b, 1
  br i1 %st_bt, label %k_if_st_t, label %k_if_st_cf
k_if_st_t:
  %rt2_s = call i64 @gm_emit_i1(ptr %ctx, ptr %it2, i32 %use_next)
  ret i64 %rt2_s
k_if_st_cf:
  %st_bf = icmp eq i32 %st_b, 0
  br i1 %st_bf, label %k_if_st_e, label %k_if_dyn
k_if_st_e:
  %re2_s = call i64 @gm_emit_i1(ptr %ctx, ptr %ie2, i32 %use_next)
  ret i64 %re2_s
k_if_dyn:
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

k_case_i1:
  %p_coth1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %coth1 = load ptr, ptr %p_coth1, align 8
  %c_hoth1 = icmp ne ptr %coth1, null
  br i1 %c_hoth1, label %k_case1_oth, label %k_case1_oz
k_case1_oth:
  %r_coe1 = call i64 @gm_emit_i1(ptr %ctx, ptr %coth1, i32 %use_next)
  %ok_coe1 = icmp sge i64 %r_coe1, 0
  br i1 %ok_coe1, label %k_case1_init, label %fail
k_case1_oz:
  %r_coz1 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  br label %k_case1_init
k_case1_init:
  %r_ca10 = phi i64 [ %r_coe1, %k_case1_oth ], [ %r_coz1, %k_case1_oz ]
  %p_carms1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %carms1 = load ptr, ptr %p_carms1, align 8
  %p_cacnt1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cacnt1 = load i64, ptr %p_cacnt1, align 8
  %ca1_m1 = sub i64 %cacnt1, 1
  br label %k_case1_l
k_case1_l:
  %ca1i = phi i64 [ %ca1_m1, %k_case1_init ], [ %nca1i, %k_case1_n ]
  %ca1acc = phi i64 [ %r_ca10, %k_case1_init ], [ %ca1acc2, %k_case1_n ]
  %ca1d = icmp slt i64 %ca1i, 0
  br i1 %ca1d, label %k_case1_done, label %k_case1_s
k_case1_s:
  %ca1p = getelementptr inbounds ptr, ptr %carms1, i64 %ca1i
  %ca1arm = load ptr, ptr %ca1p, align 8
  %pca10 = getelementptr inbounds %AstNode, ptr %ca1arm, i32 0, i32 5
  %ca1g = load ptr, ptr %pca10, align 8
  %pca11 = getelementptr inbounds %AstNode, ptr %ca1arm, i32 0, i32 6
  %ca1e = load ptr, ptr %pca11, align 8
  %r_ca1g = call i64 @gm_emit_i1(ptr %ctx, ptr %ca1g, i32 %use_next)
  %ok_ca1g = icmp sge i64 %r_ca1g, 0
  br i1 %ok_ca1g, label %k_case1_s2, label %fail
k_case1_s2:
  %r_ca1e = call i64 @gm_emit_i1(ptr %ctx, ptr %ca1e, i32 %use_next)
  %ok_ca1e = icmp sge i64 %r_ca1e, 0
  br i1 %ok_ca1e, label %k_case1_n, label %fail
k_case1_n:
  %ca1acc2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_ca1g, i64 %r_ca1e, i64 %ca1acc, ptr @.g_t_i1)
  %nca1i = sub i64 %ca1i, 1
  br label %k_case1_l
k_case1_done:
  ret i64 %ca1acc

k_call:
  %p_kcsym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %kcsym = load i32, ptr %p_kcsym, align 4
  %isfin_s = call i32 @intern_str(ptr @.g_isfin_s, i64 11)
  %is_isfin = icmp eq i32 %kcsym, %isfin_s
  br i1 %is_isfin, label %k_call_isfin, label %k_call_user
k_call_isfin:
  ; Every GPU-representable set is finite
  %r_isfin = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  ret i64 %r_isfin
k_call_user:
  %cb_p = alloca ptr, align 8
  %onl_p = alloca i32, align 4
  %br_c = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 %use_next, ptr %cb_p, ptr %onl_p)
  %ok_bc = icmp eq i32 %br_c, 0
  br i1 %ok_bc, label %k_call_go, label %fail
k_call_go:
  %cb = load ptr, ptr %cb_p, align 8
  %onl = load i32, ptr %onl_p, align 4
  %rc_res = call i64 @gm_emit_i1(ptr %ctx, ptr %cb, i32 %use_next)
  call void @gm_unbind_locals(ptr %ctx, i32 %onl)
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
; Parse SYMMETRY expression: Permutations(S) or Permutations(S1) \cup Permutations(S2) (|S| <= 4)
define internal i32 @gm_parse_sym_expr(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %n0 = icmp eq ptr %node, null
  %d0 = icmp sgt i32 %depth, 8
  %stop = or i1 %n0, %d0
  br i1 %stop, label %fail, label %sw
sw:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_bin
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %ps, align 4
  %pm = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %m = load ptr, ptr %pm, align 8
  %op = call ptr @module_find_op(ptr %m, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_id2, label %fail
do_id2:
  %pnp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %pnp, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %do_id3, label %fail
do_id3:
  %pob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %pob, align 8
  %nd = add i32 %depth, 1
  %r0 = call i32 @gm_parse_sym_expr(ptr %ctx, ptr %ob, i32 %nd)
  ret i32 %r0
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_call
do_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_cup = icmp eq i32 %bo, 21
  br i1 %is_cup, label %do_cup, label %fail
do_cup:
  %pl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %r = load ptr, ptr %pr, align 8
  %nd1 = add i32 %depth, 1
  %rl = call i32 @gm_parse_sym_expr(ptr %ctx, ptr %l, i32 %nd1)
  %okl = icmp eq i32 %rl, 0
  br i1 %okl, label %do_cup2, label %fail
do_cup2:
  %rr = call i32 @gm_parse_sym_expr(ptr %ctx, ptr %r, i32 %nd1)
  ret i32 %rr
chk_call:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %do_call, label %fail
do_call:
  %pcs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %cs = load i32, ptr %pcs, align 4
  %perms = call i32 @intern_str(ptr @.g_perm_s, i64 12)
  %is_p = icmp eq i32 %cs, %perms
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cn = load i64, ptr %pcn, align 8
  %is1 = icmp eq i64 %cn, 1
  %pok = and i1 %is_p, %is1
  br i1 %pok, label %do_perm, label %fail
do_perm:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %arg = load ptr, ptr %it, align 8
  %lo_p = alloca i64, align 8
  %hi_p = alloca i64, align 8
  %dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %arg, ptr %lo_p, ptr %hi_p, i32 0)
  %db = icmp ne i32 %dok, 0
  br i1 %db, label %do_perm2, label %fail
do_perm2:
  %lo = load i64, ptr %lo_p, align 8
  %hi = load i64, ptr %hi_p, align 8
  %sp0 = sub i64 %hi, %lo
  %sp = add i64 %sp0, 1
  %ok1 = icmp sge i64 %sp, 1
  %ok2 = icmp sle i64 %sp, 4
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %do_perm3, label %fail
do_perm3:
  %triv = icmp eq i64 %sp, 1
  br i1 %triv, label %ret_ok, label %do_add
do_add:
  %ns = load i32, ptr @g_gpu_sym_nsets, align 4
  %fits = icmp slt i32 %ns, 2
  br i1 %fits, label %do_add2, label %fail
do_add2:
  %ns64 = sext i32 %ns to i64
  %lp = getelementptr inbounds [2 x i64], ptr @g_gpu_sym_lo, i64 0, i64 %ns64
  %hp = getelementptr inbounds [2 x i64], ptr @g_gpu_sym_hi, i64 0, i64 %ns64
  store i64 %lo, ptr %lp, align 8
  store i64 %hi, ptr %hp, align 8
  %ns1 = add i32 %ns, 1
  store i32 %ns1, ptr @g_gpu_sym_nsets, align 4
  br label %ret_ok
ret_ok:
  ret i32 0
fail:
  ret i32 -1
}

; Helper: return pointer to permutation p (0..len!-1) of length len (2..4)
define internal ptr @gm_get_perm_ptr(i64 %len, i64 %pidx) {
entry:
  %is2 = icmp eq i64 %len, 2
  br i1 %is2, label %p2, label %chk3
p2:
  %o2 = mul i64 %pidx, 2
  %r2 = getelementptr inbounds [4 x i32], ptr @.g_perm2, i64 0, i64 %o2
  ret ptr %r2
chk3:
  %is3 = icmp eq i64 %len, 3
  br i1 %is3, label %p3, label %p4
p3:
  %o3 = mul i64 %pidx, 3
  %r3 = getelementptr inbounds [18 x i32], ptr @.g_perm3, i64 0, i64 %o3
  ret ptr %r3
p4:
  %o4 = mul i64 %pidx, 4
  %r4 = getelementptr inbounds [96 x i32], ptr @.g_perm4, i64 0, i64 %o4
  ret ptr %r4
}

; Emit branch-free SYMMETRY orbit lex-min canonicalization over ctx->nxt_regs[0..nv-1]
define internal void @gm_emit_sym_canon(ptr %ctx) {
entry:
  %ns = load i32, ptr @g_gpu_sym_nsets, align 4
  %has = icmp sgt i32 %ns, 0
  br i1 %has, label %go, label %done
go:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %orig = alloca [128 x i64], align 8
  %best = alloca [128 x i64], align 8
  %cand = alloca [128 x i64], align 8
  %p_nr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  call ptr @rt_memcpy(ptr %orig, ptr %p_nr, i64 1024)
  call ptr @rt_memcpy(ptr %best, ptr %p_nr, i64 1024)
  ; Compute set sizes and factorial counts for set 0 and optional set 1
  %lo0 = load i64, ptr @g_gpu_sym_lo, align 8
  %hi0 = load i64, ptr @g_gpu_sym_hi, align 8
  %l0a = sub i64 %hi0, %lo0
  %l0 = add i64 %l0a, 1
  %f0a = icmp eq i64 %l0, 2
  %f0b = icmp eq i64 %l0, 3
  %nf0_1 = select i1 %f0b, i64 6, i64 24
  %nf0 = select i1 %f0a, i64 2, i64 %nf0_1
  %has2 = icmp sge i32 %ns, 2
  br i1 %has2, label %s1_init, label %s1_none
s1_init:
  %p_lo1 = getelementptr inbounds [2 x i64], ptr @g_gpu_sym_lo, i64 0, i64 1
  %p_hi1 = getelementptr inbounds [2 x i64], ptr @g_gpu_sym_hi, i64 0, i64 1
  %lo1_v = load i64, ptr %p_lo1, align 8
  %hi1_v = load i64, ptr %p_hi1, align 8
  %l1a = sub i64 %hi1_v, %lo1_v
  %l1_v = add i64 %l1a, 1
  %f1a = icmp eq i64 %l1_v, 2
  %f1b = icmp eq i64 %l1_v, 3
  %nf1_1 = select i1 %f1b, i64 6, i64 24
  %nf1_v = select i1 %f1a, i64 2, i64 %nf1_1
  br label %p0_loop
s1_none:
  br label %p0_loop
p0_loop:
  %lo1 = phi i64 [ %lo1_v, %s1_init ], [ 0, %s1_none ]
  %hi1 = phi i64 [ %hi1_v, %s1_init ], [ -1, %s1_none ]
  %l1 = phi i64 [ %l1_v, %s1_init ], [ 1, %s1_none ]
  %nf1 = phi i64 [ %nf1_v, %s1_init ], [ 1, %s1_none ]
  br label %pl0
pl0:
  %p0 = phi i64 [ 0, %p0_loop ], [ %np0, %pl0_n ]
  %d0 = icmp sge i64 %p0, %nf0
  br i1 %d0, label %write_best, label %pl1_entry
pl1_entry:
  %pp0 = call ptr @gm_get_perm_ptr(i64 %l0, i64 %p0)
  br label %pl1
pl1:
  %p1 = phi i64 [ 0, %pl1_entry ], [ %np1, %pl1_n ]
  %d1 = icmp sge i64 %p1, %nf1
  br i1 %d1, label %pl0_n, label %pl_chk_id
pl_chk_id:
  %z0 = icmp eq i64 %p0, 0
  %z1 = icmp eq i64 %p1, 0
  %is_id = and i1 %z0, %z1
  br i1 %is_id, label %pl1_n, label %pl_apply
pl_apply:
  %pp1 = call ptr @gm_get_perm_ptr(i64 %l1, i64 %p1)
  ; Compute cand[0..nv-1] = perm(orig[0..nv-1])
  br label %sl_l
sl_l:
  %j = phi i64 [ 0, %pl_apply ], [ %nj, %sl_n ]
  %jd = icmp sge i64 %j, %nv64
  br i1 %jd, label %lex_cmp, label %sl_s
sl_s:
  ; Step A: Domain permutation for 1D/frec function slots indexed by sym set 0 or 1
  %vp_j = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %j
  %vs_j = load i32, ptr %vp_j, align 4
  %fp_j = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %j
  %fs_j = load i32, ptr %fp_j, align 4
  %is_fn1 = icmp slt i32 %fs_j, 0
  %is_fn2 = icmp sgt i32 %fs_j, -100
  %is_fn = and i1 %is_fn1, %is_fn2
  br i1 %is_fn, label %sl_dom_chk, label %sl_src_self
sl_dom_chk:
  %d2p_j = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %j
  %d2_j = load i64, ptr %d2p_j, align 8
  %dlo_jp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %j
  %dlo_j = load i64, ptr %dlo_jp, align 8
  %neg_j = sub i32 0, %fs_j
  %flat_j32 = sub i32 %neg_j, 1
  %flat_j = sext i32 %flat_j32 to i64
  %has_d2 = icmp sgt i64 %d2_j, 0
  %d2_div = select i1 %has_d2, i64 %d2_j, i64 1
  %k_j = sdiv i64 %flat_j, %d2_div
  %sub_j = srem i64 %flat_j, %d2_div
  ; Check if dlo_j == lo0 and k_j < l0 (and slot at lo0+l0-1 exists)
  %m0a = icmp eq i64 %dlo_j, %lo0
  %m0b = icmp slt i64 %k_j, %l0
  %m0c = icmp ne i64 %p0, 0
  %m0ab = and i1 %m0a, %m0b
  %m0 = and i1 %m0ab, %m0c
  br i1 %m0, label %sl_dom_p0, label %sl_dom_chk1
sl_dom_p0:
  ; Find inv_perm0[k_j]: index s such that pp0[s] == k_j
  br label %ip0_l
ip0_l:
  %is0 = phi i64 [ 0, %sl_dom_p0 ], [ %nis0, %ip0_n ]
  %is0d = icmp sge i64 %is0, %l0
  br i1 %is0d, label %sl_src_self, label %ip0_s
ip0_s:
  %ip0p = getelementptr inbounds i32, ptr %pp0, i64 %is0
  %ip0v32 = load i32, ptr %ip0p, align 4
  %ip0v = sext i32 %ip0v32 to i64
  %ip0eq = icmp eq i64 %ip0v, %k_j
  br i1 %ip0eq, label %sl_dom_find, label %ip0_n
ip0_n:
  %nis0 = add i64 %is0, 1
  br label %ip0_l
sl_dom_chk1:
  %m1a = icmp eq i64 %dlo_j, %lo1
  %m1b = icmp slt i64 %k_j, %l1
  %m1c = icmp ne i64 %p1, 0
  %m1ab = and i1 %m1a, %m1b
  %m1 = and i1 %m1ab, %m1c
  br i1 %m1, label %sl_dom_p1, label %sl_src_self
sl_dom_p1:
  br label %ip1_l
ip1_l:
  %is1 = phi i64 [ 0, %sl_dom_p1 ], [ %nis1, %ip1_n ]
  %is1d = icmp sge i64 %is1, %l1
  br i1 %is1d, label %sl_src_self, label %ip1_s
ip1_s:
  %ip1p = getelementptr inbounds i32, ptr %pp1, i64 %is1
  %ip1v32 = load i32, ptr %ip1p, align 4
  %ip1v = sext i32 %ip1v32 to i64
  %ip1eq = icmp eq i64 %ip1v, %k_j
  br i1 %ip1eq, label %sl_dom_find, label %ip1_n
ip1_n:
  %nis1 = add i64 %is1, 1
  br label %ip1_l
sl_dom_find:
  %src_k = phi i64 [ %is0, %ip0_s ], [ %is1, %ip1_s ]
  %src_f0 = mul i64 %src_k, %d2_div
  %src_f = add i64 %src_f0, %sub_j
  %src_f32 = trunc i64 %src_f to i32
  %src_p1 = add i32 %src_f32, 1
  %src_tag = sub i32 0, %src_p1
  %src_sl = call i32 @gm_find_slot(ptr %ctx, i32 %vs_j, i32 %src_tag)
  %src_ok = icmp sge i32 %src_sl, 0
  %src_sl64 = sext i32 %src_sl to i64
  %pick_idx = select i1 %src_ok, i64 %src_sl64, i64 %j
  br label %sl_got_src
sl_src_self:
  br label %sl_got_src
sl_got_src:
  %src_idx = phi i64 [ %pick_idx, %sl_dom_find ], [ %j, %sl_src_self ]
  %op_src = getelementptr inbounds [128 x i64], ptr %orig, i64 0, i64 %src_idx
  %r_v0 = load i64, ptr %op_src, align 8
  ; Step B: Value permutation (set mask or scalar model value)
  %isp_j = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %j
  %isv_j = load i32, ptr %isp_j, align 4
  %is_set_j = icmp ne i32 %isv_j, 0
  br i1 %is_set_j, label %sl_perm_set, label %sl_perm_sc0
sl_perm_set:
  %scp_j = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %j
  %sc_j32 = load i32, ptr %scp_j, align 4
  %sc_j = sext i32 %sc_j32 to i64
  %sbase_j = shl i64 %j, 4
  %tkp_j = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %j
  %tk_j32 = load i32, ptr %tkp_j, align 4
  %tk_j = sext i32 %tk_j32 to i64
  %is_tset = icmp sge i64 %tk_j, 2
  %r_sz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  br i1 %is_tset, label %pst_l, label %ps_chk_en
ps_chk_en:
  %senp_j = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_set_is_enum, i64 0, i64 %j
  %senv_j = load i32, ptr %senp_j, align 4
  %s_is_en = icmp ne i32 %senv_j, 0
  br i1 %s_is_en, label %ps_l, label %sl_store_v0
sl_store_v0:
  br label %sl_store
pst_l:
  %tbi = phi i64 [ 0, %sl_perm_set ], [ %ntbi, %pst_n ]
  %r_tacc = phi i64 [ %r_sz, %sl_perm_set ], [ %r_tacc2, %pst_n ]
  %tbd = icmp sge i64 %tbi, %sc_j
  br i1 %tbd, label %sl_store, label %pst_s
pst_s:
  %dst_tup = alloca [4 x i64], align 8
  %t_src_row = add i64 %sbase_j, %tbi
  %t_src_base = shl i64 %t_src_row, 2
  %t_ebase = shl i64 %j, 2
  br label %pst_cl
pst_cl:
  %tc = phi i64 [ 0, %pst_s ], [ %ntc, %pst_cn ]
  %tcd = icmp sge i64 %tc, %tk_j
  br i1 %tcd, label %pst_fl0, label %pst_cs
pst_cs:
  %t_ci = add i64 %t_src_base, %tc
  %t_vp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %t_ci
  %t_v = load i64, ptr %t_vp, align 8
  %t_ei = add i64 %t_ebase, %tc
  %t_ep = getelementptr inbounds [520 x i32], ptr @g_gpu_slot_set_tup_is_enum, i64 0, i64 %t_ei
  %t_ev = load i32, ptr %t_ep, align 4
  %t_ise = icmp ne i32 %t_ev, 0
  br i1 %t_ise, label %pst_m0chk, label %pst_cstore
pst_m0chk:
  %tm0a = icmp sge i64 %t_v, %lo0
  %tm0b = icmp sle i64 %t_v, %hi0
  %tm0 = and i1 %tm0a, %tm0b
  br i1 %tm0, label %pst_m0, label %pst_m1chk
pst_m0:
  %tmo0 = sub i64 %t_v, %lo0
  %tmp0p = getelementptr inbounds i32, ptr %pp0, i64 %tmo0
  %tmp0v32 = load i32, ptr %tmp0p, align 4
  %tmp0v = sext i32 %tmp0v32 to i64
  %t_vm0 = add i64 %lo0, %tmp0v
  br label %pst_cstore
pst_m1chk:
  %tm1a = icmp sge i64 %t_v, %lo1
  %tm1b = icmp sle i64 %t_v, %hi1
  %tm1 = and i1 %tm1a, %tm1b
  br i1 %tm1, label %pst_m1, label %pst_cstore
pst_m1:
  %tmo1 = sub i64 %t_v, %lo1
  %tmp1p = getelementptr inbounds i32, ptr %pp1, i64 %tmo1
  %tmp1v32 = load i32, ptr %tmp1p, align 4
  %tmp1v = sext i32 %tmp1v32 to i64
  %t_vm1 = add i64 %lo1, %tmp1v
  br label %pst_cstore
pst_cstore:
  %t_vfin = phi i64 [ %t_v, %pst_cs ], [ %t_vm0, %pst_m0 ], [ %t_v, %pst_m1chk ], [ %t_vm1, %pst_m1 ]
  %t_dp = getelementptr inbounds [4 x i64], ptr %dst_tup, i64 0, i64 %tc
  store i64 %t_vfin, ptr %t_dp, align 8
  br label %pst_cn
pst_cn:
  %ntc = add i64 %tc, 1
  br label %pst_cl
pst_fl0:
  br label %pst_fl
pst_fl:
  %tbj = phi i64 [ 0, %pst_fl0 ], [ %ntbj, %pst_fn ]
  %tbjd = icmp sge i64 %tbj, %sc_j
  br i1 %tbjd, label %pst_use_bi, label %pst_fs
pst_fs:
  %t_drow = add i64 %sbase_j, %tbj
  %t_dbase = shl i64 %t_drow, 2
  br label %pst_mcl
pst_mcl:
  %tmc = phi i64 [ 0, %pst_fs ], [ %ntmc, %pst_mcn ]
  %tmcd = icmp sge i64 %tmc, %tk_j
  br i1 %tmcd, label %pst_emit, label %pst_mcs
pst_mcs:
  %t_dci = add i64 %t_dbase, %tmc
  %t_dvp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %t_dci
  %t_dv = load i64, ptr %t_dvp, align 8
  %t_evp = getelementptr inbounds [4 x i64], ptr %dst_tup, i64 0, i64 %tmc
  %t_ex = load i64, ptr %t_evp, align 8
  %t_meq = icmp eq i64 %t_dv, %t_ex
  br i1 %t_meq, label %pst_mcn, label %pst_fn
pst_mcn:
  %ntmc = add i64 %tmc, 1
  br label %pst_mcl
pst_fn:
  %ntbj = add i64 %tbj, 1
  br label %pst_fl
pst_use_bi:
  br label %pst_emit
pst_emit:
  %tdst_b = phi i64 [ %tbj, %pst_mcl ], [ %tbi, %pst_use_bi ]
  %tsrc_m = shl i64 1, %tbi
  %tdst_m = shl i64 1, %tdst_b
  %r_tsm = call i64 @gm_emit_const_i32(ptr %ctx, i64 %tsrc_m)
  %r_tdm = call i64 @gm_emit_const_i32(ptr %ctx, i64 %tdst_m)
  %r_tba = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_v0, i64 %r_tsm, ptr @.g_t_i32)
  %r_tbnz = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_tba, i64 %r_sz, ptr @.g_t_i32)
  %r_tbpk = call i64 @gm_emit_select(ptr %ctx, i64 %r_tbnz, i64 %r_tdm, i64 %r_sz, ptr @.g_t_i32)
  %r_tacc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_tacc, i64 %r_tbpk, ptr @.g_t_i32)
  br label %pst_n
pst_n:
  %ntbi = add i64 %tbi, 1
  br label %pst_l
ps_l:
  %bi = phi i64 [ 0, %ps_chk_en ], [ %nbi, %ps_n ]
  %r_sacc = phi i64 [ %r_sz, %ps_chk_en ], [ %r_sacc2, %ps_n ]
  %bd = icmp sge i64 %bi, %sc_j
  br i1 %bd, label %sl_store, label %ps_s
ps_s:
  %beidx = add i64 %sbase_j, %bi
  %bep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %beidx
  %bev = load i64, ptr %bep, align 8
  ; Map bev through perm0 and perm1
  %b_in0a = icmp sge i64 %bev, %lo0
  %b_in0b = icmp sle i64 %bev, %hi0
  %b_in0 = and i1 %b_in0a, %b_in0b
  br i1 %b_in0, label %ps_map0, label %ps_chk1
ps_map0:
  %bo0 = sub i64 %bev, %lo0
  %bp0p = getelementptr inbounds i32, ptr %pp0, i64 %bo0
  %bp0v32 = load i32, ptr %bp0p, align 4
  %bp0v = sext i32 %bp0v32 to i64
  %bev_m0 = add i64 %lo0, %bp0v
  br label %ps_find_dst
ps_chk1:
  %b_in1a = icmp sge i64 %bev, %lo1
  %b_in1b = icmp sle i64 %bev, %hi1
  %b_in1 = and i1 %b_in1a, %b_in1b
  br i1 %b_in1, label %ps_map1, label %ps_find_dst
ps_map1:
  %bo1 = sub i64 %bev, %lo1
  %bp1p = getelementptr inbounds i32, ptr %pp1, i64 %bo1
  %bp1v32 = load i32, ptr %bp1p, align 4
  %bp1v = sext i32 %bp1v32 to i64
  %bev_m1 = add i64 %lo1, %bp1v
  br label %ps_find_dst
ps_find_dst:
  %bev_dst = phi i64 [ %bev_m0, %ps_map0 ], [ %bev_m1, %ps_map1 ], [ %bev, %ps_chk1 ]
  br label %ps_fl
ps_fl:
  %bj = phi i64 [ 0, %ps_find_dst ], [ %nbj, %ps_fn ]
  %bjd = icmp sge i64 %bj, %sc_j
  br i1 %bjd, label %ps_use_bi, label %ps_fs
ps_fs:
  %bdeidx = add i64 %sbase_j, %bj
  %bdep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %bdeidx
  %bdev = load i64, ptr %bdep, align 8
  %bjeq = icmp eq i64 %bdev, %bev_dst
  br i1 %bjeq, label %ps_emit_bit, label %ps_fn
ps_fn:
  %nbj = add i64 %bj, 1
  br label %ps_fl
ps_use_bi:
  br label %ps_emit_bit
ps_emit_bit:
  %dst_b = phi i64 [ %bj, %ps_fs ], [ %bi, %ps_use_bi ]
  %src_mask = shl i64 1, %bi
  %dst_mask = shl i64 1, %dst_b
  %r_sm = call i64 @gm_emit_const_i32(ptr %ctx, i64 %src_mask)
  %r_dm = call i64 @gm_emit_const_i32(ptr %ctx, i64 %dst_mask)
  %r_ba = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_v0, i64 %r_sm, ptr @.g_t_i32)
  %r_bnz = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_ba, i64 %r_sz, ptr @.g_t_i32)
  %r_bpk = call i64 @gm_emit_select(ptr %ctx, i64 %r_bnz, i64 %r_dm, i64 %r_sz, ptr @.g_t_i32)
  %r_sacc2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_sacc, i64 %r_bpk, ptr @.g_t_i32)
  br label %ps_n
ps_n:
  %nbi = add i64 %bi, 1
  br label %ps_l
sl_perm_sc0:
  ; Scalar value remap through perm0 (only if p0 != 0, enum/model slot, not bool, and slot range overlaps lo0..hi0)
  %p0_nz = icmp ne i64 %p0, 0
  %ibp0 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_bool, i64 0, i64 %j
  %ibv0 = load i32, ptr %ibp0, align 4
  %not_b0 = icmp eq i32 %ibv0, 0
  %iep0 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %j
  %iev0 = load i32, ptr %iep0, align 4
  %is_e0 = icmp ne i32 %iev0, 0
  %mnp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %j
  %spp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %j
  %hrp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %j
  %mn0 = load i64, ptr %mnp0, align 8
  %sp0_v = load i64, ptr %spp0, align 8
  %hr0 = load i32, ptr %hrp0, align 4
  %mx0a = add i64 %mn0, %sp0_v
  %mx0 = sub i64 %mx0a, 1
  %ov0a = icmp sle i64 %mn0, %hi0
  %ov0b = icmp sge i64 %mx0, %lo0
  %ov0r = and i1 %ov0a, %ov0b
  %no_hr0 = icmp eq i32 %hr0, 0
  %ov0 = or i1 %ov0r, %no_hr0
  %do_p0a = and i1 %p0_nz, %not_b0
  %do_p0b = and i1 %do_p0a, %is_e0
  %do_p0 = and i1 %do_p0b, %ov0
  br i1 %do_p0, label %sc_p0_l0, label %sl_perm_sc1
sc_p0_l0:
  br label %sc_p0_l
sc_p0_l:
  %sk0 = phi i64 [ 0, %sc_p0_l0 ], [ %nsk0, %sc_p0_s ]
  %r_sc0 = phi i64 [ %r_v0, %sc_p0_l0 ], [ %r_sc0_2, %sc_p0_s ]
  %sk0d = icmp sge i64 %sk0, %l0
  br i1 %sk0d, label %sl_perm_sc1, label %sc_p0_s
sc_p0_s:
  %sp0_in = add i64 %lo0, %sk0
  %sp0_pp = getelementptr inbounds i32, ptr %pp0, i64 %sk0
  %sp0_pv32 = load i32, ptr %sp0_pp, align 4
  %sp0_pv = sext i32 %sp0_pv32 to i64
  %sp0_out = add i64 %lo0, %sp0_pv
  %r_sp0_in = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sp0_in)
  %r_sp0_out = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sp0_out)
  %r_sp0_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_v0, i64 %r_sp0_in, ptr @.g_t_i32)
  %r_sc0_2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_sp0_eq, i64 %r_sp0_out, i64 %r_sc0, ptr @.g_t_i32)
  %nsk0 = add i64 %sk0, 1
  br label %sc_p0_l
sl_perm_sc1:
  %r_v1 = phi i64 [ %r_v0, %sl_perm_sc0 ], [ %r_sc0, %sc_p0_l ]
  %p1_nz = icmp ne i64 %p1, 0
  %ov1a = icmp sle i64 %mn0, %hi1
  %ov1b = icmp sge i64 %mx0, %lo1
  %ov1r = and i1 %ov1a, %ov1b
  %ov1 = or i1 %ov1r, %no_hr0
  %do_p1a = and i1 %p1_nz, %not_b0
  %do_p1b = and i1 %do_p1a, %is_e0
  %do_p1 = and i1 %do_p1b, %ov1
  br i1 %do_p1, label %sc_p1_l0, label %sl_store
sc_p1_l0:
  br label %sc_p1_l
sc_p1_l:
  %sk1 = phi i64 [ 0, %sc_p1_l0 ], [ %nsk1, %sc_p1_s ]
  %r_sc1 = phi i64 [ %r_v1, %sc_p1_l0 ], [ %r_sc1_2, %sc_p1_s ]
  %sk1d = icmp sge i64 %sk1, %l1
  br i1 %sk1d, label %sl_store, label %sc_p1_s
sc_p1_s:
  %sp1_in = add i64 %lo1, %sk1
  %sp1_pp = getelementptr inbounds i32, ptr %pp1, i64 %sk1
  %sp1_pv32 = load i32, ptr %sp1_pp, align 4
  %sp1_pv = sext i32 %sp1_pv32 to i64
  %sp1_out = add i64 %lo1, %sp1_pv
  %r_sp1_in = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sp1_in)
  %r_sp1_out = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sp1_out)
  %r_sp1_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_v1, i64 %r_sp1_in, ptr @.g_t_i32)
  %r_sc1_2 = call i64 @gm_emit_select(ptr %ctx, i64 %r_sp1_eq, i64 %r_sp1_out, i64 %r_sc1, ptr @.g_t_i32)
  %nsk1 = add i64 %sk1, 1
  br label %sc_p1_l
sl_store:
  %r_vfin = phi i64 [ %r_sacc, %ps_l ], [ %r_tacc, %pst_l ], [ %r_v0, %sl_store_v0 ], [ %r_v1, %sl_perm_sc1 ], [ %r_sc1, %sc_p1_l ]
  %cp_j = getelementptr inbounds [128 x i64], ptr %cand, i64 0, i64 %j
  store i64 %r_vfin, ptr %cp_j, align 8
  br label %sl_n
sl_n:
  %nj = add i64 %j, 1
  br label %sl_l
lex_cmp:
  ; Compute is_lt = (cand <_{lex} best) and update best[0..nv-1]
  %r_lt0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 0)
  %r_eq0 = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %lc_l
lc_l:
  %lj = phi i64 [ 0, %lex_cmp ], [ %nlj, %lc_s ]
  %r_lt = phi i64 [ %r_lt0, %lex_cmp ], [ %r_lt2, %lc_s ]
  %r_eq = phi i64 [ %r_eq0, %lex_cmp ], [ %r_eq2, %lc_s ]
  %ljd = icmp sge i64 %lj, %nv64
  br i1 %ljd, label %lc_upd0, label %lc_s
lc_s:
  %lcp = getelementptr inbounds [128 x i64], ptr %cand, i64 0, i64 %lj
  %lcv = load i64, ptr %lcp, align 8
  %lbp = getelementptr inbounds [128 x i64], ptr %best, i64 0, i64 %lj
  %lbv = load i64, ptr %lbp, align 8
  %r_clt = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %lcv, i64 %lbv, ptr @.g_t_i32)
  %r_ceq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %lcv, i64 %lbv, ptr @.g_t_i32)
  %r_andlt = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_eq, i64 %r_clt, ptr @.g_t_i1)
  %r_lt2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_or, i64 %r_lt, i64 %r_andlt, ptr @.g_t_i1)
  %r_eq2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_eq, i64 %r_ceq, ptr @.g_t_i1)
  %nlj = add i64 %lj, 1
  br label %lc_l
lc_upd0:
  br label %lu_l
lu_l:
  %uj = phi i64 [ 0, %lc_upd0 ], [ %nuj, %lu_s ]
  %ujd = icmp sge i64 %uj, %nv64
  br i1 %ujd, label %pl1_n, label %lu_s
lu_s:
  %ucp = getelementptr inbounds [128 x i64], ptr %cand, i64 0, i64 %uj
  %ucv = load i64, ptr %ucp, align 8
  %ubp = getelementptr inbounds [128 x i64], ptr %best, i64 0, i64 %uj
  %ubv = load i64, ptr %ubp, align 8
  %r_nbv = call i64 @gm_emit_select(ptr %ctx, i64 %r_lt, i64 %ucv, i64 %ubv, ptr @.g_t_i32)
  store i64 %r_nbv, ptr %ubp, align 8
  %nuj = add i64 %uj, 1
  br label %lu_l
pl1_n:
  %np1 = add i64 %p1, 1
  br label %pl1
pl0_n:
  %np0 = add i64 %p0, 1
  br label %pl0
write_best:
  call ptr @rt_memcpy(ptr %p_nr, ptr %best, i64 1024)
  br label %done
done:
  ret void
}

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
  br i1 %ok, label %chk_ok, label %chk_unassigned
chk_unassigned:
  ; In Next (cur_regs[0] >= 0), an unassigned slot on a guarded/dead branch emits no successor
  %cr0p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 0
  %cr0 = load i64, ptr %cr0p, align 8
  %in_next = icmp sge i64 %cr0, 0
  br i1 %in_next, label %ret_noop, label %fail
ret_noop:
  ret i64 %gen_in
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
  %sym_save_nr = alloca [128 x i64], align 8
  %sym_ns_c = load i32, ptr @g_gpu_sym_nsets, align 4
  %sym_act = icmp sgt i32 %sym_ns_c, 0
  br i1 %sym_act, label %do_sym_c, label %build_idx2
do_sym_c:
  %p_snr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  call ptr @rt_memcpy(ptr %sym_save_nr, ptr %p_snr, i64 1024)
  call void @gm_emit_sym_canon(ptr %ctx)
  br label %build_idx2
build_idx2:
  %p_bip = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 35
  %bip = load i32, ptr %p_bip, align 4
  %use_bip = icmp ne i32 %bip, 0
  %uh_em = load i32, ptr @g_gpu_use_hash, align 4
  %is_uh_em = icmp ne i32 %uh_em, 0
  br i1 %is_uh_em, label %do_hash_dedup, label %build_idx_bs

do_hash_dedup:
  ; 56-bit wait-free CAS open-addressing hash table (2^24 slots x 32-bit non-zero tag = 64 MB VRAM)
  %h0_init = call i64 @gm_emit_const_i32(ptr %ctx, i64 -2128831035)
  %h1_init = call i64 @gm_emit_const_i32(ptr %ctx, i64 -1640531527)
  %h_p0    = call i64 @gm_emit_const_i32(ptr %ctx, i64 16777619)
  %h_p1    = call i64 @gm_emit_const_i32(ptr %ctx, i64 -2048144777)
  %h_gld   = call i64 @gm_emit_const_i32(ptr %ctx, i64 -1640531527)
  br label %hd_loop
hd_loop:
  %hdi = phi i64 [ 0, %do_hash_dedup ], [ %nhdi, %hd_step ]
  %rh0 = phi i64 [ %h0_init, %do_hash_dedup ], [ %nrh0, %hd_step ]
  %rh1 = phi i64 [ %h1_init, %do_hash_dedup ], [ %nrh1, %hd_step ]
  %hdd = icmp sge i64 %hdi, %nv64
  br i1 %hdd, label %hd_mix, label %hd_step
hd_step:
  %hd_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %hdi
  %hd_vr  = load i64, ptr %hd_nrp, align 8
  %h0_x   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %rh0, i64 %hd_vr, ptr @.g_t_i32)
  %nrh0   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %h0_x, i64 %h_p0, ptr @.g_t_i32)
  %h1_a   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %hd_vr, i64 %h_gld, ptr @.g_t_i32)
  %h1_x   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %rh1, i64 %h1_a, ptr @.g_t_i32)
  %nrh1   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %h1_x, i64 %h_p1, ptr @.g_t_i32)
  %nhdi   = add i64 %hdi, 1
  br label %hd_loop
hd_mix:
  %hm_16  = call i64 @gm_emit_const_i32(ptr %ctx, i64 16)
  %hm_m0  = call i64 @gm_emit_const_i32(ptr %ctx, i64 73244475)
  %hm_m1  = call i64 @gm_emit_const_i32(ptr %ctx, i64 668265261)
  %h0_s1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %rh0, i64 %hm_16, ptr @.g_t_i32)
  %h0_x1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %rh0, i64 %h0_s1, ptr @.g_t_i32)
  %h0_m1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %h0_x1, i64 %hm_m0, ptr @.g_t_i32)
  %h0_s2  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %h0_m1, i64 %hm_16, ptr @.g_t_i32)
  %h0_f   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %h0_m1, i64 %h0_s2, ptr @.g_t_i32)
  %h1_s1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %rh1, i64 %hm_16, ptr @.g_t_i32)
  %h1_x1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %rh1, i64 %h1_s1, ptr @.g_t_i32)
  %h1_m1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %h1_x1, i64 %hm_m1, ptr @.g_t_i32)
  %h1_s2  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_shr, i64 %h1_m1, i64 %hm_16, ptr @.g_t_i32)
  %h1_f   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_xor, i64 %h1_m1, i64 %h1_s2, ptr @.g_t_i32)
  %hd_c0  = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %hd_c1  = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %hd_c2  = call i64 @gm_emit_const_i32(ptr %ctx, i64 2)
  %he_f   = load i32, ptr @g_gpu_hash_export, align 4
  %is_he  = icmp ne i32 %he_f, 0
  %ht_m_v = select i1 %is_he, i64 8388607, i64 16777215
  %hd_msk = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ht_m_v)
  %hd_tz  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %h1_f, i64 %hd_c0, ptr @.g_t_i32)
  %r_tag  = call i64 @gm_emit_select(ptr %ctx, i64 %hd_tz, i64 %hd_c1, i64 %h1_f, ptr @.g_t_i32)
  %r_b0   = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %h0_f, i64 %hd_msk, ptr @.g_t_i32)
  ; scf.for %probe = 0 to 64 step 1 iter_args(%st = 0 : i32) -> (i32)
  %hd_lo  = call i64 @gm_emit_const_idx(ptr %ctx, i64 0)
  %hd_hi  = call i64 @gm_emit_const_idx(ptr %ctx, i64 64)
  %hd_stp = call i64 @gm_emit_const_idx(ptr %ctx, i64 1)
  %r_hst  = call i64 @gm_new_reg(ptr %ctx)
  %r_prb  = call i64 @gm_new_reg(ptr %ctx)
  %r_accp = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_hst)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for1)
  call void @gm_put_i64(ptr %ctx, i64 %r_prb)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %hd_lo)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for3)
  call void @gm_put_reg(ptr %ctx, i64 %hd_hi)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for4)
  call void @gm_put_reg(ptr %ctx, i64 %hd_stp)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for5)
  call void @gm_put_reg(ptr %ctx, i64 %r_accp)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for2)
  call void @gm_put_reg(ptr %ctx, i64 %hd_c0)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_for6)
  %r_pgo  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_accp, i64 %hd_c0, ptr @.g_t_i32)
  %r_pres = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_pres)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_pgo)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_hp32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_prb)
  %r_ps0  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_b0, i64 %r_hp32, ptr @.g_t_i32)
  %r_ps1  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ps0, i64 %hd_msk, ptr @.g_t_i32)
  %r_psx  = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_ps1)
  %r_hcur = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_hcur)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_vis)
  call void @gm_put_reg(ptr %ctx, i64 %r_psx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %r_hdup = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_hcur, i64 %r_tag, ptr @.g_t_i32)
  %r_ir1  = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ir1)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_hdup)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %hd_c2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %r_hemp = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_hcur, i64 %hd_c0, ptr @.g_t_i32)
  %r_ir2  = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ir2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_hemp)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  ; CAS(visited[slot], 0, tag) emitted as atomic_rmw minu, lowered to spirv.AtomicCompareExchange
  %r_cas  = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_cas)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_minu1)
  call void @gm_put_reg(ptr %ctx, i64 %r_tag)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_vis)
  call void @gm_put_reg(ptr %ctx, i64 %r_psx)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  %r_won  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_cas, i64 %hd_c0, ptr @.g_t_i32)
  %r_cdup = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_cas, i64 %r_tag, ptr @.g_t_i32)
  %r_cs1  = call i64 @gm_emit_select(ptr %ctx, i64 %r_cdup, i64 %hd_c2, i64 %hd_c0, ptr @.g_t_i32)
  %r_cs2  = call i64 @gm_emit_select(ptr %ctx, i64 %r_won, i64 %hd_c1, i64 %r_cs1, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_cs2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %hd_c0)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ir2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ir1)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_accp)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_pres)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ; If probe loop exhausted (status == 0), set ctrl[9] = 1 (overflow)
  %r_hovf = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_hst, i64 %hd_c0, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_hovf)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %r_hci9 = call i64 @gm_emit_const_idx(ptr %ctx, i64 9)
  %r_hovo = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_hovo)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_max1)
  call void @gm_put_reg(ptr %ctx, i64 %hd_c1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_hci9)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ; scf.if (%r_hst == 1) { [optional export to visited[8M..]] + check invariants + append to out frontier }
  %r_hnew = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_hst, i64 %hd_c1, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_hnew)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  br i1 %is_he, label %hd_export_st, label %hd_to_inv
hd_export_st:
  ; Append raw state slots into visited[8388608 + sid * nvars ..] for hybrid GPU+CPU liveness decoding
  %r_ci15 = call i64 @gm_emit_const_idx(ptr %ctx, i64 15)
  %r_sid  = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_sid)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_add1)
  call void @gm_put_reg(ptr %ctx, i64 %hd_c1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci15)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  %r_hnv  = call i64 @gm_emit_const_i32(ptr %ctx, i64 %nv64)
  %r_hoff = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_mul, i64 %r_sid, i64 %r_hnv, ptr @.g_t_i32)
  %r_hend = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hoff, i64 %r_hnv, ptr @.g_t_i32)
  %r_hcap = call i64 @gm_emit_const_i32(ptr %ctx, i64 41943040)
  %r_hfit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_le, i64 %r_hend, i64 %r_hcap, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_hfit)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %r_hbas = call i64 @gm_emit_const_i32(ptr %ctx, i64 8388608)
  %r_hbse = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hoff, i64 %r_hbas, ptr @.g_t_i32)
  br label %hd_ex_l
hd_ex_l:
  %hei = phi i64 [ 0, %hd_export_st ], [ %nhei, %hd_ex_s ]
  %hed = icmp sge i64 %hei, %nv64
  br i1 %hed, label %hd_ex_done, label %hd_ex_s
hd_ex_s:
  %he_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %hei
  %he_vr  = load i64, ptr %he_nrp, align 8
  %r_heo  = call i64 @gm_emit_const_i32(ptr %ctx, i64 %hei)
  %r_hep  = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hbse, i64 %r_heo, ptr @.g_t_i32)
  %r_hepx = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hep)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %he_vr)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_to_vis)
  call void @gm_put_reg(ptr %ctx, i64 %r_hepx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  %nhei = add i64 %hei, 1
  br label %hd_ex_l
hd_ex_done:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %r_he9  = call i64 @gm_emit_const_idx(ptr %ctx, i64 9)
  %r_heov = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_heov)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_max1)
  call void @gm_put_reg(ptr %ctx, i64 %hd_c1)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_he9)
  call void @gm_put_str(ptr %ctx, ptr @.g_at_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %hd_to_inv
hd_to_inv:
  %p_ninvs_h = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 13
  %ninvs_h = load i32, ptr %p_ninvs_h, align 4
  %ni64_h = sext i32 %ninvs_h to i64
  br label %inv_loop

build_idx_bs:
  %r_acc0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_ok0  = call i64 @gm_emit_const_i1(ptr %ctx, i64 1)
  br label %idx_loop
idx_loop:
  %ii = phi i64 [ 0, %build_idx_bs ], [ %nii, %idx_next ]
  %r_acc = phi i64 [ %r_acc0, %build_idx_bs ], [ %r_acc2, %idx_next ]
  %r_ok  = phi i64 [ %r_ok0, %build_idx_bs ], [ %r_ok2, %idx_next ]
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
  %ni64_b = sext i32 %ninvs to i64
  br label %inv_loop
inv_loop:
  %r_acc_fin = phi i64 [ %r_acc, %do_bitset_bfs ], [ 0, %hd_to_inv ], [ %r_acc_fin, %inv_ok ]
  %ni64 = phi i64 [ %ni64_b, %do_bitset_bfs ], [ %ni64_h, %hd_to_inv ], [ %ni64, %inv_ok ]
  %ivi = phi i64 [ 0, %do_bitset_bfs ], [ 0, %hd_to_inv ], [ %nivi, %inv_ok ]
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
  ; Record 1-based violated invariant index in ctrl[14] (first violation wins)
  %r_inv_z = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_inv_first = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_eo, i64 %r_inv_z, ptr @.g_t_i32)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void1)
  call void @gm_put_i64(ptr %ctx, i64 %r_inv_first)
  call void @gm_put_str(ptr %ctx, ptr @.g_if_void2)
  %ivi_p1 = add i64 %ivi, 1
  %r_inv_id = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ivi_p1)
  %r_ci14 = call i64 @gm_emit_const_idx(ptr %ctx, i64 14)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_fa)
  call void @gm_put_i64(ptr %ctx, i64 %r_inv_id)
  call void @gm_put_str(ptr %ctx, ptr @.g_st_to_ctrl)
  call void @gm_put_reg(ptr %ctx, i64 %r_ci14)
  call void @gm_put_str(ptr %ctx, ptr @.g_ld_end)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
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
  %r_pk_final = phi i64 [ %r_acc_fin, %st_pk_reuse ], [ %r_pk_acc, %st_pk_loop ]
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
  br i1 %is_uh_em, label %commit_ret_gen, label %st_close_bs
st_close_bs:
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
  br i1 %sym_act, label %sym_rest_nr, label %commit_ret_gen2
sym_rest_nr:
  %p_snr2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  call ptr @rt_memcpy(ptr %p_snr2, ptr %sym_save_nr, i64 1024)
  br label %commit_ret_gen2
commit_ret_gen2:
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
  %s0_u = load i32, ptr %p_s, align 4
  %u_dum = alloca i32, align 4
  store i32 0, ptr %u_dum, align 4
  %s = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %s0_u, ptr %u_dum)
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
  ; Guard against 0-trip scf.for (MLIR convert-scf-to-spirv leaves iter_args Variable uninitialized on 0 trips)
  %r_has_it = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_lox, i64 %r_hix, ptr @.g_t_idx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_res)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_has_it)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_stx = call i64 @gm_emit_const_idx(ptr %ctx, i64 1)
  %r_fres = call i64 @gm_new_reg(ptr %ctx)
  %fsp0 = load i32, ptr @g_gpu_for_res_sp, align 4
  %fsp64 = sext i32 %fsp0 to i64
  %fsp_p = getelementptr inbounds [32 x i64], ptr @g_gpu_for_res_stk, i64 0, i64 %fsp64
  store i64 %r_fres, ptr %fsp_p, align 8
  %fsp1 = add i32 %fsp0, 1
  store i32 %fsp1, ptr @g_gpu_for_res_sp, align 4
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_fres)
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
  br i1 %is_p, label %close_if, label %end_ser
end_ser:
  %fsp_cur = load i32, ptr @g_gpu_for_res_sp, align 4
  %fsp_n = sub i32 %fsp_cur, 1
  store i32 %fsp_n, ptr @g_gpu_for_res_sp, align 4
  %fsp_n64 = sext i32 %fsp_n to i64
  %fsp_ep = getelementptr inbounds [32 x i64], ptr @g_gpu_for_res_stk, i64 0, i64 %fsp_n64
  %r_fres_e = load i64, ptr %fsp_ep, align 8
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_fres_e)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %gen_in)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  br label %done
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
define internal i64 @gm_emit_frec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %sidx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %find
find:
  %i = phi i64 [ %sidx, %entry ], [ %ni, %fnext ]
  %done = icmp sge i64 %i, %nv64
  br i1 %done, label %at_leaf, label %fstep
fstep:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %i
  %fs = load i32, ptr %fp, align 4
  %rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %i
  %rf = load i32, ptr %rp, align 4
  %m1 = icmp eq i32 %vs, %var_sym
  %m2 = icmp slt i32 %fs, 0
  %m3 = icmp sgt i32 %rf, 0
  %m12 = and i1 %m1, %m2
  %m = and i1 %m12, %m3
  br i1 %m, label %hit, label %fnext
fnext:
  %ni = add i64 %i, 1
  br label %find
at_leaf:
  %r_cc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_cc
hit:
  %p_fi = getelementptr inbounds %AstNode, ptr %rec_set, i32 0, i32 8
  %fi = load ptr, ptr %p_fi, align 8
  %p_fc = getelementptr inbounds %AstNode, ptr %rec_set, i32 0, i32 9
  %fc = load i64, ptr %p_fc, align 8
  br label %flook
flook:
  %fj = phi i64 [ 0, %hit ], [ %nfj, %flnext ]
  %fdone = icmp sge i64 %fj, %fc
  br i1 %fdone, label %fail, label %flstep
flstep:
  %fsp = getelementptr inbounds ptr, ptr %fi, i64 %fj
  %fn = load ptr, ptr %fsp, align 8
  %fsp2 = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 1
  %fsym = load i32, ptr %fsp2, align 4
  %fm = icmp eq i32 %fsym, %rf
  br i1 %fm, label %fdom_go, label %flnext
flnext:
  %nfj = add i64 %fj, 1
  br label %flook
fdom_go:
  %p_fdom = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 5
  %fdom = load ptr, ptr %p_fdom, align 8
  %lo_p = alloca i64, align 8
  %hi_p = alloca i64, align 8
  %dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fdom, ptr %lo_p, ptr %hi_p, i32 0)
  %db = icmp ne i32 %dok, 0
  br i1 %db, label %dom_ok, label %dom_nc
dom_ok:
  %lo = load i64, ptr %lo_p, align 8
  %hi = load i64, ptr %hi_p, align 8
  %is_sgl = icmp eq i64 %lo, %hi
  br i1 %is_sgl, label %emit_sgl, label %emit_for
emit_sgl:
  %r_sv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lo)
  %nrp_s = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %i
  store i64 %r_sv, ptr %nrp_s, align 8
  %ns_s = add i64 %i, 1
  %r_sub_s = call i64 @gm_emit_frec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %ns_s, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_sub_s
emit_for:
  %r_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lo)
  %hi1 = add i64 %hi, 1
  %r_hi1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %hi1)
  %r_lox = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_lo)
  %r_hix = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hi1)
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  %r_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_acc = call i64 @gm_new_reg(ptr %ctx)
  %wp_f = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lox, i64 %r_hix, i64 %r_acc, i64 %gen_in)
  %r_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_iv)
  %nrp_f = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %i
  store i64 %r_iv32, ptr %nrp_f, align 8
  %ns_f = add i64 %i, 1
  %r_sub_f = call i64 @gm_emit_frec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %ns_f, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_acc)
  %ok_sf = icmp sge i64 %r_sub_f, 0
  br i1 %ok_sf, label %for_end, label %fail
for_end:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_sub_f, i64 %gen_in, i32 %wp_f)
  ret i64 %r_res
dom_nc:
  %cp128 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %cp128, align 4
  %tk128 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %tk128, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fdom, i32 128, i32 0)
  %nc32 = load i32, ptr %cp128, align 4
  %nc = sext i32 %nc32 to i64
  %nok = icmp sgt i64 %nc, 0
  br i1 %nok, label %dom_nc_go, label %fail
dom_nc_go:
  %nc_vals = alloca [16 x i64], align 8
  %e0p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2048
  %cbytes = shl i64 %nc, 3
  call ptr @rt_memcpy(ptr %nc_vals, ptr %e0p, i64 %cbytes)
  %nrp_n = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %i
  %ns_n = add i64 %i, 1
  br label %nc_l
nc_l:
  %nci = phi i64 [ 0, %dom_nc_go ], [ %nnci, %nc_n ]
  %ncg = phi i64 [ %gen_in, %dom_nc_go ], [ %ncg2, %nc_n ]
  %ncd = icmp sge i64 %nci, %nc
  br i1 %ncd, label %nc_done, label %nc_s
nc_s:
  %ncvp = getelementptr inbounds [16 x i64], ptr %nc_vals, i64 0, i64 %nci
  %ncv = load i64, ptr %ncvp, align 8
  %r_ncv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ncv)
  store i64 %r_ncv, ptr %nrp_n, align 8
  %ncg2 = call i64 @gm_emit_frec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %ns_n, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %ncg)
  %ncok = icmp sge i64 %ncg2, 0
  br i1 %ncok, label %nc_n, label %fail
nc_n:
  %nnci = add i64 %nci, 1
  br label %nc_l
nc_done:
  ret i64 %ncg
fail:
  ret i64 -1
}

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
  %df_k0 = load i32, ptr %fd, align 4
  %df_is_fs = icmp eq i32 %df_k0, 35
  br i1 %df_is_fs, label %df_fset, label %df_sc
df_fset:
  %p_dff_c = getelementptr inbounds %AstNode, ptr %fd, i32 0, i32 6
  %dff_c = load ptr, ptr %p_dff_c, align 8
  %dff_lo_p = alloca i64, align 8
  %dff_hi_p = alloca i64, align 8
  %dff_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %dff_c, ptr %dff_lo_p, ptr %dff_hi_p, i32 0)
  %dff_db = icmp ne i32 %dff_dok, 0
  br i1 %dff_db, label %df_fset2, label %fail
df_fset2:
  %dff_lo = load i64, ptr %dff_lo_p, align 8
  %dff_hi = load i64, ptr %dff_hi_p, align 8
  %dff_sgl = icmp eq i64 %dff_lo, %dff_hi
  br i1 %dff_sgl, label %df_fset_sgl, label %fail
df_fset_sgl:
  %r_dff_v = call i64 @gm_emit_const_i32(ptr %ctx, i64 %dff_lo)
  %p_dffnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %dffnv = load i32, ptr %p_dffnv, align 4
  %dffnv64 = sext i32 %dffnv to i64
  br label %df_fset_sl
df_fset_sl:
  %dffi = phi i64 [ 0, %df_fset_sgl ], [ %ndffi, %df_fset_sn ]
  %dffd = icmp sge i64 %dffi, %dffnv64
  br i1 %dffd, label %df_fset_rec, label %df_fset_ss
df_fset_ss:
  %dff_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %dffi
  %dff_vs = load i32, ptr %dff_vp, align 4
  %dff_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %dffi
  %dff_fs = load i32, ptr %dff_fp, align 4
  %dff_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %dffi
  %dff_rs = load i32, ptr %dff_rp, align 4
  %dff_m1 = icmp eq i32 %dff_vs, %var_sym
  %dff_m2 = icmp eq i32 %dff_fs, %fs
  %dff_m3 = icmp slt i32 %dff_rs, 0
  %dff_m12 = and i1 %dff_m1, %dff_m2
  %dff_m = and i1 %dff_m12, %dff_m3
  br i1 %dff_m, label %df_fset_st, label %df_fset_sn
df_fset_st:
  %dff_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %dffi
  store i64 %r_dff_v, ptr %dff_np, align 8
  br label %df_fset_sn
df_fset_sn:
  %ndffi = add i64 %dffi, 1
  br label %df_fset_sl
df_fset_rec:
  %nfidx_fs = add i64 %fidx, 1
  %r_sub_fs = call i64 @gm_emit_rec_in_loops(ptr %ctx, i32 %var_sym, ptr %rec_set, i64 %nfidx_fs, i32 %alias_sym, ptr %pred, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_sub_fs
df_sc:
  %df_lo_p = alloca i64, align 8
  %df_hi_p = alloca i64, align 8
  %df_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fd, ptr %df_lo_p, ptr %df_hi_p, i32 0)
  %df_db = icmp ne i32 %df_dok, 0
  br i1 %df_db, label %df_dom_const, label %df_dd
df_dom_const:
  %df_dlo = load i64, ptr %df_lo_p, align 8
  %df_dhi = load i64, ptr %df_hi_p, align 8
  %r_lo_d = call i64 @gm_emit_const_i32(ptr %ctx, i64 %df_dlo)
  %r_hi_d = call i64 @gm_emit_const_i32(ptr %ctx, i64 %df_dhi)
  br label %df_emit
df_dd:
  %df_k = load i32, ptr %fd, align 4
  %df_is_b = icmp eq i32 %df_k, 11
  br i1 %df_is_b, label %df_dd2, label %fail
df_dd2:
  %p_lo = getelementptr inbounds %AstNode, ptr %fd, i32 0, i32 5
  %lo = load ptr, ptr %p_lo, align 8
  %p_hi = getelementptr inbounds %AstNode, ptr %fd, i32 0, i32 6
  %hi = load ptr, ptr %p_hi, align 8
  %r_lo_s = call i64 @gm_emit_i32(ptr %ctx, ptr %lo, i32 0)
  %r_hi_s = call i64 @gm_emit_i32(ptr %ctx, ptr %hi, i32 0)
  %ok1 = icmp sge i64 %r_lo_s, 0
  %ok2 = icmp sge i64 %r_hi_s, 0
  %ok12 = and i1 %ok1, %ok2
  br i1 %ok12, label %df_emit, label %fail
df_emit:
  %r_lo = phi i64 [ %r_lo_d, %df_dom_const ], [ %r_lo_s, %df_dd2 ]
  %r_hi = phi i64 [ %r_hi_d, %df_dom_const ], [ %r_hi_s, %df_dd2 ]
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

; Recursive helper: unroll exact finite codomain set elems[0..cnt-1] for f \in [D -> C] when C is non-contiguous
define internal i64 @gm_emit_func_in_set(ptr %ctx, i32 %var_sym, i64 %sidx, ptr %vals, i64 %cnt, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %done = icmp sge i64 %sidx, %nv64
  br i1 %done, label %at_leaf, label %chk_slot
at_leaf:
  %r_cc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_cc
chk_slot:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sidx
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sidx
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %var_sym
  %m2a = icmp slt i32 %fs, 0
  %m2b = icmp sgt i32 %fs, -100
  %m2 = and i1 %m2a, %m2b
  %m = and i1 %m1, %m2
  %nsidx = add i64 %sidx, 1
  br i1 %m, label %do_unroll, label %skip_slot
skip_slot:
  %r_sk = call i64 @gm_emit_func_in_set(ptr %ctx, i32 %var_sym, i64 %nsidx, ptr %vals, i64 %cnt, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_sk
do_unroll:
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sidx
  br label %ul
ul:
  %ui = phi i64 [ 0, %do_unroll ], [ %nui, %un ]
  %ug = phi i64 [ %gen_in, %do_unroll ], [ %r_sub, %un ]
  %ud = icmp sge i64 %ui, %cnt
  br i1 %ud, label %uret, label %us
us:
  %ep = getelementptr inbounds i64, ptr %vals, i64 %ui
  %ev = load i64, ptr %ep, align 8
  %r_ev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ev)
  store i64 %r_ev, ptr %nrp, align 8
  %r_sub = call i64 @gm_emit_func_in_set(ptr %ctx, i32 %var_sym, i64 %nsidx, ptr %vals, i64 %cnt, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %ug)
  store i64 -1, ptr %nrp, align 8
  %ok_sub = icmp sge i64 %r_sub, 0
  br i1 %ok_sub, label %un, label %fail
un:
  %nui = add i64 %ui, 1
  br label %ul
uret:
  ret i64 %ug
fail:
  ret i64 -1
}

; Recursive helper: emit nested scf.for loops for \E tup \in D0 \X D1 [\X D2 [\X D3]] with dynamic range bounds
define internal i64 @gm_emit_exists_cross_dyn(ptr %ctx, ptr %facs, i64 %fi, i64 %fcnt, ptr %fregs, i32 %esym, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %done = icmp sge i64 %fi, %fcnt
  br i1 %done, label %leaf, label %step
leaf:
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %nl = load i32, ptr %p_nl, align 4
  %nl_ok = icmp slt i32 %nl, 32
  br i1 %nl_ok, label %leaf_bind, label %fail
leaf_bind:
  %nl64 = sext i32 %nl to i64
  %nl1 = add i32 %nl, 1
  %lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %nl64
  %lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %nl64
  store i32 %esym, ptr %lsp, align 4
  store i64 0, ptr %lrp, align 8
  %fc32 = trunc i64 %fcnt to i32
  %tkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %nl64
  store i32 %fc32, ptr %tkp, align 4
  %lbase = shl i64 %nl64, 2
  br label %lb_l
lb_l:
  %li = phi i64 [ 0, %leaf_bind ], [ %nli, %lb_s ]
  %ld = icmp sge i64 %li, %fcnt
  br i1 %ld, label %leaf_go, label %lb_s
lb_s:
  %frp = getelementptr inbounds [4 x i64], ptr %fregs, i64 0, i64 %li
  %frv = load i64, ptr %frp, align 8
  %lti = add i64 %lbase, %li
  %ltrp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %lti
  store i64 %frv, ptr %ltrp, align 8
  %nli = add i64 %li, 1
  br label %lb_l
leaf_go:
  store i32 %nl1, ptr %p_nl, align 4
  %r_b = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  call void @gm_unbind_locals(ptr %ctx, i32 %nl)
  ret i64 %r_b
step:
  %fp = getelementptr inbounds [4 x ptr], ptr %facs, i64 0, i64 %fi
  %fn = load ptr, ptr %fp, align 8
  %lo_p = alloca i64, align 8
  %hi_p = alloca i64, align 8
  %dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fn, ptr %lo_p, ptr %hi_p, i32 0)
  %db = icmp ne i32 %dok, 0
  br i1 %db, label %st_const, label %st_dd
st_const:
  %lv = load i64, ptr %lo_p, align 8
  %hv = load i64, ptr %hi_p, align 8
  %r_lo0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %lv)
  %r_hi0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %hv)
  br label %st_for
st_dd:
  %fnk = load i32, ptr %fn, align 4
  %is_bin = icmp eq i32 %fnk, 11
  br i1 %is_bin, label %st_dd2, label %fail
st_dd2:
  %pb = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 1
  %bo = load i32, ptr %pb, align 4
  %is_dd = icmp eq i32 %bo, 17
  br i1 %is_dd, label %st_dd3, label %fail
st_dd3:
  %pl = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 5
  %nl_nd = load ptr, ptr %pl, align 8
  %pr = getelementptr inbounds %AstNode, ptr %fn, i32 0, i32 6
  %nr_nd = load ptr, ptr %pr, align 8
  %r_lo1 = call i64 @gm_emit_i32(ptr %ctx, ptr %nl_nd, i32 0)
  %r_hi1 = call i64 @gm_emit_i32(ptr %ctx, ptr %nr_nd, i32 0)
  %okl = icmp sge i64 %r_lo1, 0
  %okh = icmp sge i64 %r_hi1, 0
  %oklh = and i1 %okl, %okh
  br i1 %oklh, label %st_for, label %fail
st_for:
  %r_lo = phi i64 [ %r_lo0, %st_const ], [ %r_lo1, %st_dd3 ]
  %r_hi = phi i64 [ %r_hi0, %st_const ], [ %r_hi1, %st_dd3 ]
  %r_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_hi1p = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hi, i64 %r_c1, ptr @.g_t_i32)
  %r_lox = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_lo)
  %r_hix = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hi1p)
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  %r_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_acc = call i64 @gm_new_reg(ptr %ctx)
  %wp = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lox, i64 %r_hix, i64 %r_acc, i64 %gen_in)
  %r_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_iv)
  %fsp = getelementptr inbounds [4 x i64], ptr %fregs, i64 0, i64 %fi
  store i64 %r_iv32, ptr %fsp, align 8
  %nfi = add i64 %fi, 1
  %r_sub = call i64 @gm_emit_exists_cross_dyn(ptr %ctx, ptr %facs, i64 %nfi, i64 %fcnt, ptr %fregs, i32 %esym, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_acc)
  %ok_sub = icmp sge i64 %r_sub, 0
  br i1 %ok_sub, label %st_end, label %fail
st_end:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_sub, i64 %gen_in, i32 %wp)
  ret i64 %r_res
fail:
  ret i64 -1
}

; Recursive helper: emit nested scf.for loops for f \in [D -> A \X B] (2D function-of-tuples)
define internal i64 @gm_emit_func_in_cross2(ptr %ctx, i32 %var_sym, i64 %sidx, i64 %r_lo1, i64 %r_hi1, i64 %r_lo2, i64 %r_hi2, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %done = icmp sge i64 %sidx, %nv64
  br i1 %done, label %at_leaf, label %chk_slot
at_leaf:
  %r_cc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_cc
chk_slot:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sidx
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sidx
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %var_sym
  %m2a = icmp slt i32 %fs, 0
  %m2b = icmp sgt i32 %fs, -100
  %m2 = and i1 %m2a, %m2b
  %m = and i1 %m1, %m2
  %nsidx = add i64 %sidx, 1
  br i1 %m, label %do_loop, label %skip_slot
skip_slot:
  %r_sk = call i64 @gm_emit_func_in_cross2(ptr %ctx, i32 %var_sym, i64 %nsidx, i64 %r_lo1, i64 %r_hi1, i64 %r_lo2, i64 %r_hi2, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_sk
do_loop:
  %fneg = sub i32 0, %fs
  %fl32 = sub i32 %fneg, 1
  %fl64 = sext i32 %fl32 to i64
  %col = and i64 %fl64, 1
  %is0 = icmp eq i64 %col, 0
  %r_lo = select i1 %is0, i64 %r_lo1, i64 %r_lo2
  %r_hi = select i1 %is0, i64 %r_hi1, i64 %r_hi2
  %r_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_hi1p = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hi, i64 %r_c1, ptr @.g_t_i32)
  %r_lox = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_lo)
  %r_hix = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hi1p)
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  %r_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_acc = call i64 @gm_new_reg(ptr %ctx)
  %wp = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lox, i64 %r_hix, i64 %r_acc, i64 %gen_in)
  %r_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_iv)
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sidx
  %old_nr = load i64, ptr %nrp, align 8
  store i64 %r_iv32, ptr %nrp, align 8
  %r_sub = call i64 @gm_emit_func_in_cross2(ptr %ctx, i32 %var_sym, i64 %nsidx, i64 %r_lo1, i64 %r_hi1, i64 %r_lo2, i64 %r_hi2, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_acc)
  store i64 %old_nr, ptr %nrp, align 8
  %ok_sub = icmp sge i64 %r_sub, 0
  br i1 %ok_sub, label %end_loop, label %fail
end_loop:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_sub, i64 %gen_in, i32 %wp)
  ret i64 %r_res
fail:
  ret i64 -1
}

; Recursive helper: emit nested scf.for loops for f \in [D -> R] (Init/Next nondeterministic function)
define internal i64 @gm_emit_func_in_loops(ptr %ctx, i32 %var_sym, i64 %sidx, i64 %r_lo, i64 %r_hi, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %p_nv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  %done = icmp sge i64 %sidx, %nv64
  br i1 %done, label %at_leaf, label %chk_slot
at_leaf:
  %r_cc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_cc
chk_slot:
  %vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sidx
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sidx
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %var_sym
  %m2a = icmp slt i32 %fs, 0
  %m2b = icmp sgt i32 %fs, -100
  %m2 = and i1 %m2a, %m2b
  %m = and i1 %m1, %m2
  %nsidx = add i64 %sidx, 1
  br i1 %m, label %do_loop, label %skip_slot
skip_slot:
  %r_sk = call i64 @gm_emit_func_in_loops(ptr %ctx, i32 %var_sym, i64 %nsidx, i64 %r_lo, i64 %r_hi, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_sk
do_loop:
  %r_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_hi1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_hi, i64 %r_c1, ptr @.g_t_i32)
  %r_lox = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_lo)
  %r_hix = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_hi1)
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  %r_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_acc = call i64 @gm_new_reg(ptr %ctx)
  %wp_fn = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_res, i64 %r_iv, i64 %r_lox, i64 %r_hix, i64 %r_acc, i64 %gen_in)
  %r_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_iv)
  %nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sidx
  store i64 %r_iv32, ptr %nrp, align 8
  %r_sub = call i64 @gm_emit_func_in_loops(ptr %ctx, i32 %var_sym, i64 %nsidx, i64 %r_lo, i64 %r_hi, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_acc)
  store i64 -1, ptr %nrp, align 8
  %ok_sub = icmp sge i64 %r_sub, 0
  br i1 %ok_sub, label %df_end, label %fail
df_end:
  call void @gm_emit_for_end(ptr %ctx, i64 %r_sub, i64 %gen_in, i32 %wp_fn)
  ret i64 %r_res
fail:
  ret i64 -1
}

; Recursive helper: emit CASE c1 -> A1 [] c2 -> A2 ... [ [] OTHER -> A_other ] in action context
define internal i64 @gm_emit_case_arms(ptr %ctx, ptr %items, i64 %idx, i64 %cnt, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in) {
entry:
  %done = icmp sge i64 %idx, %cnt
  br i1 %done, label %ret_none, label %step
ret_none:
  ret i64 %gen_in
step:
  %ap = getelementptr inbounds ptr, ptr %items, i64 %idx
  %arm = load ptr, ptr %ap, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 5
  %ac = load ptr, ptr %p_ac, align 8
  %p_ab = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ab = load ptr, ptr %p_ab, align 8
  %is_oth = icmp eq ptr %ac, null
  br i1 %is_oth, label %do_oth, label %do_cond
do_oth:
  %r_oth = call i64 @gm_emit_action_one(ptr %ctx, ptr %ab, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_oth
do_cond:
  %r_cnd = call i64 @gm_emit_i1(ptr %ctx, ptr %ac, i32 0)
  %ok_c = icmp sge i64 %r_cnd, 0
  br i1 %ok_c, label %emit_if, label %fail
emit_if:
  %r_res = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_res)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_cnd)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_t = call i64 @gm_emit_action_one(ptr %ctx, ptr %ab, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_t = icmp sge i64 %r_t, 0
  br i1 %ok_t, label %emit_else, label %fail
emit_else:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_t)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %nidx = add i64 %idx, 1
  %r_e = call i64 @gm_emit_case_arms(ptr %ctx, ptr %items, i64 %nidx, i64 %cnt, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_e = icmp sge i64 %r_e, 0
  br i1 %ok_e, label %emit_end, label %fail
emit_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_e)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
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
  %enl_ok = icmp slt i32 %enl, 32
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
  br i1 %ed_bin, label %db3, label %db_chk_sf
db_chk_sf:
  ; Support \E x \in {y \in D : P(y)} or \E x \in Op(args) where Op returns {y \in D : P(y)} for any range D
  %ed_sf = icmp eq i32 %edk, 24
  %ed_cl = icmp eq i32 %edk, 40
  %ed_sfcl = or i1 %ed_sf, %ed_cl
  br i1 %ed_sfcl, label %db_sf0, label %db_set_mask
db_sf0:
  %sf_p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %sf_onl0 = load i32, ptr %sf_p_nl, align 4
  br i1 %ed_cl, label %db_sf_call, label %db_sf_check
db_sf_call:
  %sf_cb_p = alloca ptr, align 8
  %sf_onl_p = alloca i32, align 4
  %sf_brc = call i32 @gm_bind_call_args(ptr %ctx, ptr %edom, i32 0, ptr %sf_cb_p, ptr %sf_onl_p)
  %sf_bcok = icmp eq i32 %sf_brc, 0
  br i1 %sf_bcok, label %db_sf_c2, label %db_set_mask
db_sf_c2:
  %sf_cb = load ptr, ptr %sf_cb_p, align 8
  %sf_cbnn = icmp ne ptr %sf_cb, null
  br i1 %sf_cbnn, label %db_sf_check, label %db_sf_unb_fb
db_sf_unb_fb:
  call void @gm_unbind_locals(ptr %ctx, i32 %sf_onl0)
  br label %db_set_mask
db_sf_check:
  %sf_node = phi ptr [ %edom, %db_sf0 ], [ %sf_cb, %db_sf_c2 ]
  %sf_nk = load i32, ptr %sf_node, align 4
  %sf_is24 = icmp eq i32 %sf_nk, 24
  br i1 %sf_is24, label %db_sf_dom, label %db_sf_unb_fb
db_sf_dom:
  %p_sfb = getelementptr inbounds %AstNode, ptr %sf_node, i32 0, i32 5
  %sfb = load ptr, ptr %p_sfb, align 8
  %p_sfp = getelementptr inbounds %AstNode, ptr %sf_node, i32 0, i32 6
  %sfp = load ptr, ptr %p_sfp, align 8
  %sf_nn1 = icmp ne ptr %sfb, null
  %sf_nn2 = icmp ne ptr %sfp, null
  %sf_nn = and i1 %sf_nn1, %sf_nn2
  br i1 %sf_nn, label %db_sf_dom2, label %db_sf_unb_fb
db_sf_dom2:
  %p_sfys = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 1
  %sfys = load i32, ptr %p_sfys, align 4
  %p_sfdom = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 5
  %sfdom = load ptr, ptr %p_sfdom, align 8
  %sf_lo_p = alloca i64, align 8
  %sf_hi_p = alloca i64, align 8
  %sf_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %sfdom, ptr %sf_lo_p, ptr %sf_hi_p, i32 0)
  %sf_db = icmp ne i32 %sf_dok, 0
  br i1 %sf_db, label %db_sf_r_st, label %db_sf_chk_dd
db_sf_r_st:
  %sf_lv = load i64, ptr %sf_lo_p, align 8
  %sf_hv = load i64, ptr %sf_hi_p, align 8
  %r_sf_lo0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sf_lv)
  %r_sf_hi0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sf_hv)
  br label %db_sf_loop
db_sf_chk_dd:
  %sfdk = load i32, ptr %sfdom, align 4
  %sfd_bin = icmp eq i32 %sfdk, 11
  br i1 %sfd_bin, label %db_sf_dd2, label %db_sf_unb_fb
db_sf_dd2:
  %p_sfdbo = getelementptr inbounds %AstNode, ptr %sfdom, i32 0, i32 1
  %sfdbo = load i32, ptr %p_sfdbo, align 4
  %sfd_isdd = icmp eq i32 %sfdbo, 17
  br i1 %sfd_isdd, label %db_sf_dd3, label %db_sf_unb_fb
db_sf_dd3:
  %p_sfdl = getelementptr inbounds %AstNode, ptr %sfdom, i32 0, i32 5
  %sfdl = load ptr, ptr %p_sfdl, align 8
  %p_sfdr = getelementptr inbounds %AstNode, ptr %sfdom, i32 0, i32 6
  %sfdr = load ptr, ptr %p_sfdr, align 8
  %r_sf_lo1 = call i64 @gm_emit_i32(ptr %ctx, ptr %sfdl, i32 0)
  %r_sf_hi1 = call i64 @gm_emit_i32(ptr %ctx, ptr %sfdr, i32 0)
  %sf_okl = icmp sge i64 %r_sf_lo1, 0
  %sf_okh = icmp sge i64 %r_sf_hi1, 0
  %sf_oklh = and i1 %sf_okl, %sf_okh
  br i1 %sf_oklh, label %db_sf_loop, label %db_sf_unb_fb
db_sf_loop:
  %r_sf_lo = phi i64 [ %r_sf_lo0, %db_sf_r_st ], [ %r_sf_lo1, %db_sf_dd3 ]
  %r_sf_hi = phi i64 [ %r_sf_hi0, %db_sf_r_st ], [ %r_sf_hi1, %db_sf_dd3 ]
  %sf_nl = load i32, ptr %sf_p_nl, align 4
  %sf_nl_ok = icmp slt i32 %sf_nl, 30
  br i1 %sf_nl_ok, label %db_sf_emit, label %db_sf_unb_fb
db_sf_emit:
  %r_sf_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_sf_hp1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_sf_hi, i64 %r_sf_c1, ptr @.g_t_i32)
  %r_sf_loi = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_sf_lo)
  %r_sf_hii = call i64 @gm_emit_i32_to_idx(ptr %ctx, i64 %r_sf_hp1)
  %r_sf_res = call i64 @gm_new_reg(ptr %ctx)
  %r_sf_iv = call i64 @gm_new_reg(ptr %ctx)
  %r_sf_acc = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_emit_for_hdr(ptr %ctx, i64 %r_sf_res, i64 %r_sf_iv, i64 %r_sf_loi, i64 %r_sf_hii, i64 %r_sf_acc, i64 %gen_in, i32 0)
  %r_sf_iv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_sf_iv)
  ; Bind filter var sfys -> r_sf_iv32 to evaluate filter predicate P(y)
  %sf_nl64 = sext i32 %sf_nl to i64
  %sf_lsp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %sf_nl64
  %sf_lrp0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %sf_nl64
  store i32 %sfys, ptr %sf_lsp0, align 4
  store i64 %r_sf_iv32, ptr %sf_lrp0, align 8
  %sf_nl1 = add i32 %sf_nl, 1
  store i32 %sf_nl1, ptr %sf_p_nl, align 4
  %r_sf_pred = call i64 @gm_emit_i1(ptr %ctx, ptr %sfp, i32 0)
  call void @gm_unbind_locals(ptr %ctx, i32 %sf_onl0)
  %sf_pok = icmp sge i64 %r_sf_pred, 0
  br i1 %sf_pok, label %db_sf_if, label %fail
db_sf_if:
  ; Bind existential var esym -> r_sf_iv32 inside scf.if %r_sf_pred
  %r_sf_if = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_sf_if)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_sf_pred)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %sf_onl64 = sext i32 %sf_onl0 to i64
  %sf_lsp1 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %sf_onl64
  %sf_lrp1 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %sf_onl64
  store i32 %esym, ptr %sf_lsp1, align 4
  store i64 %r_sf_iv32, ptr %sf_lrp1, align 8
  %sf_onl1 = add i32 %sf_onl0, 1
  store i32 %sf_onl1, ptr %sf_p_nl, align 4
  %r_sf_b = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_sf_acc)
  call void @gm_unbind_locals(ptr %ctx, i32 %sf_onl0)
  %sf_bok = icmp sge i64 %r_sf_b, 0
  br i1 %sf_bok, label %db_sf_end, label %fail
db_sf_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_sf_b)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_sf_acc)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_emit_for_end(ptr %ctx, i64 %r_sf_if, i64 %gen_in)
  ret i64 %r_sf_res
db3:
  %p_edbo = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 1
  %edbo = load i32, ptr %p_edbo, align 4
  %ed_dd = icmp eq i32 %edbo, 17
  br i1 %ed_dd, label %db4, label %db_set_mask
db_set_mask:
  ; Check ConstSetOfSets (\E Q \in Quorum : Body) then SUBSET S
  %esm_nl_p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %esm_nl = load i32, ptr %esm_nl_p, align 4
  %esm_nl_ok = icmp slt i32 %esm_nl, 32
  br i1 %esm_nl_ok, label %db_chk_sos, label %fail
db_chk_sos:
  %esos = call ptr @gm_resolve_const_sos(ptr %ctx, ptr %edom)
  %ehsos = icmp ne ptr %esos, null
  br i1 %ehsos, label %db_sos_go, label %db_chk_subset
db_sos_go:
  %p_esosi = getelementptr inbounds %AstNode, ptr %esos, i32 0, i32 8
  %esosi = load ptr, ptr %p_esosi, align 8
  %p_esosc = getelementptr inbounds %AstNode, ptr %esos, i32 0, i32 9
  %esosc = load i64, ptr %p_esosc, align 8
  %esos_nl64 = sext i32 %esm_nl to i64
  %esos_nl1 = add i32 %esm_nl, 1
  br label %db_sos_l
db_sos_l:
  %esos_i = phi i64 [ 0, %db_sos_go ], [ %nesos_i, %db_sos_n ]
  %esos_g = phi i64 [ %gen_in, %db_sos_go ], [ %esos_gn, %db_sos_n ]
  %esos_d = icmp sge i64 %esos_i, %esosc
  br i1 %esos_d, label %db_sos_done, label %db_sos_s
db_sos_s:
  %esos_ep = getelementptr inbounds ptr, ptr %esosi, i64 %esos_i
  %esos_en = load ptr, ptr %esos_ep, align 8
  %esos_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %esos_nl64
  %esos_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %esos_nl64
  %esos_opp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %esos_nl64
  store i32 %esym, ptr %esos_lsp, align 4
  store i64 -1, ptr %esos_lrp, align 8
  store ptr %esos_en, ptr %esos_opp, align 8
  store i32 %esos_nl1, ptr %esm_nl_p, align 4
  %esos_gn = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %esos_g)
  call void @gm_unbind_locals(ptr %ctx, i32 %esm_nl)
  %esos_ok = icmp sge i64 %esos_gn, 0
  br i1 %esos_ok, label %db_sos_n, label %fail
db_sos_n:
  %nesos_i = add i64 %esos_i, 1
  br label %db_sos_l
db_sos_done:
  ret i64 %esos_g
db_chk_subset:
  %ed_un = icmp eq i32 %edk, 10
  br i1 %ed_un, label %db_chk_sub2, label %db_chk_cross
db_chk_cross:
  ; Dynamic Cartesian product \E tup \in D1 \X D2 [\X D3 [\X D4]] (e.g. (0..a) \X (0..b) \X (0..c))
  %ed_cr_bin = icmp eq i32 %edk, 11
  br i1 %ed_cr_bin, label %db_chk_cr2, label %db_sm_ref
db_chk_cr2:
  %ed_bop = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 1
  %ed_bo = load i32, ptr %ed_bop, align 4
  %ed_iscr = icmp eq i32 %ed_bo, 24
  br i1 %ed_iscr, label %db_cr_flat0, label %db_sm_ref
db_cr_flat0:
  ; Flatten left-nested BOP_CROSS into up to 4 factors (in left-to-right order)
  %cr_rev = alloca [4 x ptr], align 8
  %cr_fac = alloca [4 x ptr], align 8
  %cr_reg = alloca [4 x i64], align 8
  br label %db_cr_fl
db_cr_fl:
  %cr_cur = phi ptr [ %edom, %db_cr_flat0 ], [ %cr_l, %db_cr_push ]
  %cr_n = phi i64 [ 0, %db_cr_flat0 ], [ %ncr_n, %db_cr_push ]
  %cr_k = load i32, ptr %cr_cur, align 4
  %cr_isb = icmp eq i32 %cr_k, 11
  br i1 %cr_isb, label %db_cr_chk, label %db_cr_last
db_cr_chk:
  %cr_bop = getelementptr inbounds %AstNode, ptr %cr_cur, i32 0, i32 1
  %cr_bo = load i32, ptr %cr_bop, align 4
  %cr_is24 = icmp eq i32 %cr_bo, 24
  %cr_fit = icmp slt i64 %cr_n, 3
  %cr_go = and i1 %cr_is24, %cr_fit
  br i1 %cr_go, label %db_cr_push, label %db_cr_last
db_cr_push:
  %cr_pl = getelementptr inbounds %AstNode, ptr %cr_cur, i32 0, i32 5
  %cr_l = load ptr, ptr %cr_pl, align 8
  %cr_pr = getelementptr inbounds %AstNode, ptr %cr_cur, i32 0, i32 6
  %cr_r = load ptr, ptr %cr_pr, align 8
  %cr_rp = getelementptr inbounds [4 x ptr], ptr %cr_rev, i64 0, i64 %cr_n
  store ptr %cr_r, ptr %cr_rp, align 8
  %ncr_n = add i64 %cr_n, 1
  br label %db_cr_fl
db_cr_last:
  %cr_lp = getelementptr inbounds [4 x ptr], ptr %cr_rev, i64 0, i64 %cr_n
  store ptr %cr_cur, ptr %cr_lp, align 8
  %cr_tot = add i64 %cr_n, 1
  br label %db_cr_rev_l
db_cr_rev_l:
  %cri = phi i64 [ 0, %db_cr_last ], [ %ncri, %db_cr_rev_s ]
  %crd = icmp sge i64 %cri, %cr_tot
  br i1 %crd, label %db_cr_run, label %db_cr_rev_s
db_cr_rev_s:
  %cr_si0 = sub i64 %cr_tot, 1
  %cr_si = sub i64 %cr_si0, %cri
  %cr_sp = getelementptr inbounds [4 x ptr], ptr %cr_rev, i64 0, i64 %cr_si
  %cr_fn = load ptr, ptr %cr_sp, align 8
  %cr_dp = getelementptr inbounds [4 x ptr], ptr %cr_fac, i64 0, i64 %cri
  store ptr %cr_fn, ptr %cr_dp, align 8
  %ncri = add i64 %cri, 1
  br label %db_cr_rev_l
db_cr_run:
  %r_cr_res = call i64 @gm_emit_exists_cross_dyn(ptr %ctx, ptr %cr_fac, i64 0, i64 %cr_tot, ptr %cr_reg, i32 %esym, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %cr_ok = icmp sge i64 %r_cr_res, 0
  br i1 %cr_ok, label %db_cr_ret, label %db_sm_ref
db_cr_ret:
  ret i64 %r_cr_res
db_chk_sub2:
  %p_eduo = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 1
  %eduo = load i32, ptr %p_eduo, align 4
  %ed_sub = icmp eq i32 %eduo, 3
  br i1 %ed_sub, label %db_sub_go, label %db_sm_ref
db_sub_go:
  %p_esub_s = getelementptr inbounds %AstNode, ptr %edom, i32 0, i32 5
  %esub_s = load ptr, ptr %p_esub_s, align 8
  %esub_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %esub_s, i32 0)
  %esub_tmp = icmp slt i32 %esub_ref0, 0
  br i1 %esub_tmp, label %db_sub_pop, label %db_sub_m
db_sub_pop:
  %esub_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %esub_tcp, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %esub_s, i32 128, i32 0)
  br label %db_sub_m
db_sub_m:
  %esub_ref = phi i32 [ %esub_ref0, %db_sub_go ], [ 128, %db_sub_pop ]
  %r_esubm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %esub_s, i32 0, i32 %esub_ref)
  %ok_esubm = icmp sge i64 %r_esubm, 0
  br i1 %ok_esubm, label %db_sub_for, label %fail
db_sub_for:
  %esub_r64 = sext i32 %esub_ref to i64
  %esub_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %esub_r64
  %esub_cnt32 = load i32, ptr %esub_cp, align 4
  %esub_cnt = sext i32 %esub_cnt32 to i64
  %esub_n = shl i64 1, %esub_cnt
  %r_eslo0 = call i64 @gm_emit_const_idx(ptr %ctx, i64 0)
  %r_eshi0 = call i64 @gm_emit_const_idx(ptr %ctx, i64 %esub_n)
  %r_esres = call i64 @gm_new_reg(ptr %ctx)
  %r_esiv = call i64 @gm_new_reg(ptr %ctx)
  %r_esacc = call i64 @gm_new_reg(ptr %ctx)
  %wp_esub = call i32 @gm_emit_for_hdr(ptr %ctx, i64 %r_esres, i64 %r_esiv, i64 %r_eslo0, i64 %r_eshi0, i64 %r_esacc, i64 %gen_in)
  %r_esiv32 = call i64 @gm_emit_idx_to_i32(ptr %ctx, i64 %r_esiv)
  %r_esand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_esiv32, i64 %r_esubm, ptr @.g_t_i32)
  %r_esin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_esand, i64 %r_esiv32, ptr @.g_t_i32)
  %r_esif = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_esif)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_esin)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %esub_nl64 = sext i32 %esm_nl to i64
  %esub_nl1 = add i32 %esm_nl, 1
  %esub_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %esub_nl64
  store i32 %esym, ptr %esub_lsp, align 4
  %esub_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %esub_nl64
  store i64 %r_esiv32, ptr %esub_lrp, align 8
  %esub_lss = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_set_slot, i64 0, i64 %esub_nl64
  store i32 %esub_ref, ptr %esub_lss, align 4
  store i32 %esub_nl1, ptr %esm_nl_p, align 4
  %r_esubb = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_esacc)
  store i32 -1, ptr %esub_lss, align 4
  store i32 %esm_nl, ptr %esm_nl_p, align 4
  %ok_esubb = icmp sge i64 %r_esubb, 0
  br i1 %ok_esubb, label %db_sub_end, label %fail
db_sub_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_esubb)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_esacc)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  call void @gm_emit_for_end(ptr %ctx, i64 %r_esif, i64 %gen_in, i32 %wp_esub)
  ret i64 %r_esres

db_sm_ref:
  %esm_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %edom, i32 0)
  %esm_tmp = icmp slt i32 %esm_ref0, 0
  br i1 %esm_tmp, label %db_sm_pop, label %db_sm_m
db_sm_pop:
  %esm_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %esm_tcp, align 4
  %esm_tk0 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %esm_tk0, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %edom, i32 128, i32 0)
  br label %db_sm_m
db_sm_m:
  %esm_ref = phi i32 [ %esm_ref0, %db_sm_ref ], [ 128, %db_sm_pop ]
  %r_esmm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %edom, i32 0, i32 %esm_ref)
  %ok_esmm = icmp sge i64 %r_esmm, 0
  br i1 %ok_esmm, label %db_sm_init, label %fail
db_sm_init:
  %esm_r64 = sext i32 %esm_ref to i64
  %esm_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %esm_r64
  %esm_cnt32 = load i32, ptr %esm_cp, align 4
  %esm_cnt = sext i32 %esm_cnt32 to i64
  %esm_tkp0 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %esm_r64
  %esm_tk32 = load i32, ptr %esm_tkp0, align 4
  %esm_base = shl i64 %esm_r64, 4
  ; Snapshot slot elements & tuple values on stack so nested quantifiers/invariants cannot clobber temp slot 128
  %esm_el_sav = alloca [16 x i64], align 8
  %esm_tv_sav = alloca [64 x i64], align 8
  %esm_el_src = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %esm_base
  call ptr @rt_memcpy(ptr %esm_el_sav, ptr %esm_el_src, i64 128)
  %esm_tv_b0 = shl i64 %esm_base, 2
  %esm_tv_src = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %esm_tv_b0
  call ptr @rt_memcpy(ptr %esm_tv_sav, ptr %esm_tv_src, i64 512)
  %r_esmz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %esm_nl64 = sext i32 %esm_nl to i64
  %esm_nl1 = add i32 %esm_nl, 1
  br label %db_sm_loop
db_sm_loop:
  %esmi = phi i64 [ 0, %db_sm_init ], [ %nesmi, %db_sm_next ]
  %esmg = phi i64 [ %gen_in, %db_sm_init ], [ %r_smif, %db_sm_next ]
  %esmd = icmp sge i64 %esmi, %esm_cnt
  br i1 %esmd, label %db_sm_done, label %db_sm_step
db_sm_step:
  %esm_bit = shl i64 1, %esmi
  %r_esmbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %esm_bit)
  %r_esmand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_esmm, i64 %r_esmbv, ptr @.g_t_i32)
  %r_esmin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_esmand, i64 %r_esmz, ptr @.g_t_i32)
  %r_smif = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_smif)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_esmin)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %esm_istup = icmp sgt i32 %esm_tk32, 0
  br i1 %esm_istup, label %db_sm_btup, label %db_sm_bsc
db_sm_btup:
  %esm_tk = sext i32 %esm_tk32 to i64
  %esm_tbase = shl i64 %esmi, 2
  %esm_lbase = shl i64 %esm_nl64, 2
  %esm_ltkp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_tup_k, i64 0, i64 %esm_nl64
  store i32 %esm_tk32, ptr %esm_ltkp, align 4
  br label %db_sm_tl
db_sm_tl:
  %etc = phi i64 [ 0, %db_sm_btup ], [ %netc, %db_sm_ts ]
  %etd = icmp sge i64 %etc, %esm_tk
  br i1 %etd, label %db_sm_tfin, label %db_sm_ts
db_sm_ts:
  %eti = add i64 %esm_tbase, %etc
  %etvp = getelementptr inbounds [64 x i64], ptr %esm_tv_sav, i64 0, i64 %eti
  %etv = load i64, ptr %etvp, align 8
  %r_etv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %etv)
  %eli = add i64 %esm_lbase, %etc
  %elp = getelementptr inbounds [128 x i64], ptr @g_gpu_loc_tup_regs, i64 0, i64 %eli
  store i64 %r_etv, ptr %elp, align 8
  %netc = add i64 %etc, 1
  br label %db_sm_tl
db_sm_tfin:
  %r_etz = call i64 @gm_emit_const_i32(ptr %ctx, i64 %esmi)
  br label %db_sm_run
db_sm_bsc:
  %esm_ep = getelementptr inbounds [16 x i64], ptr %esm_el_sav, i64 0, i64 %esmi
  %esm_ev = load i64, ptr %esm_ep, align 8
  %r_esmev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %esm_ev)
  br label %db_sm_run
db_sm_run:
  %r_esm_bind = phi i64 [ %r_etz, %db_sm_tfin ], [ %r_esmev, %db_sm_bsc ]
  %esm_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %esm_nl64
  store i32 %esym, ptr %esm_lsp, align 4
  %esm_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %esm_nl64
  store i64 %r_esm_bind, ptr %esm_lrp, align 8
  store i32 %esm_nl1, ptr %esm_nl_p, align 4
  %r_esmb = call i64 @gm_emit_exists_bounds(ptr %ctx, ptr %bounds, i64 %nbidx, i64 %nvidx, i64 %bcnt, ptr %body, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %esmg)
  call void @gm_unbind_locals(ptr %ctx, i32 %esm_nl)
  %ok_esmb = icmp sge i64 %r_esmb, 0
  br i1 %ok_esmb, label %db_sm_next, label %fail
db_sm_next:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_esmb)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %esmg)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  %nesmi = add i64 %esmi, 1
  br label %db_sm_loop
db_sm_done:
  ret i64 %esmg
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
  %nl_fits = icmp slt i32 %nl, 32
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

; Helper: return 1 if AST (or called ops) contains AST_PRIME(5), AST_UNCHANGED(18), or AST_MODULE_REF(41)
define internal i32 @gm_has_action_ast(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 8
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret0, label %sw
sw:
  %k = load i32, ptr %node, align 4
  %is_pr = icmp eq i32 %k, 5
  %is_un = icmp eq i32 %k, 18
  %is_mr = icmp eq i32 %k, 41
  %a0 = or i1 %is_pr, %is_un
  %a1 = or i1 %a0, %is_mr
  br i1 %a1, label %ret1, label %chk_call
chk_call:
  %is_c = icmp eq i32 %k, 40
  %is_id = icmp eq i32 %k, 4
  %is_cid = or i1 %is_c, %is_id
  br i1 %is_cid, label %do_op, label %chk_ch
do_op:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %p_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %m = load ptr, ptr %p_m, align 8
  %op = call ptr @module_find_op(ptr %m, i32 %s)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_op2, label %chk_ch
do_op2:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %nd0 = add i32 %depth, 1
  %ro = call i32 @gm_has_action_ast(ptr %ctx, ptr %ob, i32 %nd0)
  %ho = icmp ne i32 %ro, 0
  br i1 %ho, label %ret1, label %chk_ch
chk_ch:
  %is_leaf = icmp sle i32 %k, 7
  br i1 %is_leaf, label %ret0, label %chk_ch2
chk_ch2:
  %nd = add i32 %depth, 1
  %p0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p0, align 8
  %r0 = call i32 @gm_has_action_ast(ptr %ctx, ptr %c0, i32 %nd)
  %h0 = icmp ne i32 %r0, 0
  br i1 %h0, label %ret1, label %chk_c1
chk_c1:
  %p1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p1, align 8
  %r1 = call i32 @gm_has_action_ast(ptr %ctx, ptr %c1, i32 %nd)
  %h1 = icmp ne i32 %r1, 0
  br i1 %h1, label %ret1, label %chk_c2
chk_c2:
  %p2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p2, align 8
  %r2 = call i32 @gm_has_action_ast(ptr %ctx, ptr %c2, i32 %nd)
  %h2 = icmp ne i32 %r2, 0
  br i1 %h2, label %ret1, label %chk_it
chk_it:
  %it_ok = icmp eq i32 %k, 12
  %it_ok2 = icmp eq i32 %k, 13
  %it_ok3 = icmp eq i32 %k, 40
  %it_ok4 = icmp eq i32 %k, 17
  %it_a = or i1 %it_ok, %it_ok2
  %it_b = or i1 %it_ok3, %it_ok4
  %it_go = or i1 %it_a, %it_b
  br i1 %it_go, label %do_it, label %ret0
do_it:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %pcn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cn = load i64, ptr %pcn, align 8
  %inn = icmp ne ptr %it, null
  br i1 %inn, label %itl, label %ret0
itl:
  %ii = phi i64 [ 0, %do_it ], [ %nii, %itn ]
  %idn = icmp sge i64 %ii, %cn
  br i1 %idn, label %ret0, label %its
its:
  %iep = getelementptr inbounds ptr, ptr %it, i64 %ii
  %ien = load ptr, ptr %iep, align 8
  %ri = call i32 @gm_has_action_ast(ptr %ctx, ptr %ien, i32 %nd)
  %hi = icmp ne i32 %ri, 0
  br i1 %hi, label %ret1, label %itn
itn:
  %nii = add i64 %ii, 1
  br label %itl
ret1:
  ret i32 1
ret0:
  ret i32 0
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
    i32 15, label %a_case
    i32 17, label %a_let
    i32 18, label %a_unchanged
    i32 20, label %a_exists
    i32 40, label %a_call
    i32 41, label %a_modref
    i32 45, label %a_stutter
  ]
a_modref:
  %mra_bp = alloca ptr, align 8
  %mra_om = alloca ptr, align 8
  %mra_onl = alloca i32, align 4
  %mra_rc = call i32 @gm_bind_mod_ref(ptr %ctx, ptr %node, i32 0, ptr %mra_bp, ptr %mra_om, ptr %mra_onl)
  %mra_ok = icmp eq i32 %mra_rc, 0
  br i1 %mra_ok, label %a_modref2, label %fail
a_modref2:
  %mra_b = load ptr, ptr %mra_bp, align 8
  %r_mra = call i64 @gm_emit_action_one(ptr %ctx, ptr %mra_b, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %mra_omv = load ptr, ptr %mra_om, align 8
  %p_mra_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  store ptr %mra_omv, ptr %p_mra_m, align 8
  %mra_old = load i32, ptr %mra_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %mra_old)
  ret i64 %r_mra

a_stutter:
  ; [A]_v (aux == 0) == A \/ UNCHANGED v
  %p_st_aux = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %st_aux = load i32, ptr %p_st_aux, align 4
  %st_is_box = icmp eq i32 %st_aux, 0
  br i1 %st_is_box, label %a_stutter2, label %fail
a_stutter2:
  %p_st_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %st_a = load ptr, ptr %p_st_a, align 8
  %p_st_v = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %st_v = load ptr, ptr %p_st_v, align 8
  %r_st1 = call i64 @gm_emit_action_one(ptr %ctx, ptr %st_a, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %st1_ok = icmp sge i64 %r_st1, 0
  br i1 %st1_ok, label %a_stutter3, label %fail
a_stutter3:
  %st_un = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %st_un, i8 0, i64 64)
  store i32 18, ptr %st_un, align 4
  %p_st_uc = getelementptr inbounds %AstNode, ptr %st_un, i32 0, i32 5
  store ptr %st_v, ptr %p_st_uc, align 8
  %r_st2 = call i64 @gm_emit_action_one(ptr %ctx, ptr %st_un, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %r_st1)
  ret i64 %r_st2

a_let:
  %al_onl = alloca i32, align 4
  %al_br = call i32 @gm_bind_let_defs(ptr %ctx, ptr %node, i32 0, ptr %al_onl)
  %al_ok = icmp eq i32 %al_br, 0
  br i1 %al_ok, label %a_let2, label %fail
a_let2:
  %p_alb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %alb = load ptr, ptr %p_alb, align 8
  %r_al_let = call i64 @gm_emit_action_one(ptr %ctx, ptr %alb, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %al_old = load i32, ptr %al_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %al_old)
  ret i64 %r_al_let

a_call:
  %ac_not_init = icmp eq i32 %is_init, 0
  br i1 %ac_not_init, label %a_call_chk_g, label %a_call_bind
a_call_chk_g:
  %ac_ha = call i32 @gm_has_action_ast(ptr %ctx, ptr %node, i32 0)
  %ac_is_g = icmp eq i32 %ac_ha, 0
  br i1 %ac_is_g, label %as_guard, label %a_call_bind
a_call_bind:
  %acb_p = alloca ptr, align 8
  %aonl_p = alloca i32, align 4
  %abr_c = call i32 @gm_bind_call_args(ptr %ctx, ptr %node, i32 0, ptr %acb_p, ptr %aonl_p)
  %aok_bc = icmp eq i32 %abr_c, 0
  br i1 %aok_bc, label %a_call_go, label %fail
a_call_go:
  %acb = load ptr, ptr %acb_p, align 8
  %aonl = load i32, ptr %aonl_p, align 4
  %arc_res = call i64 @gm_emit_action_one(ptr %ctx, ptr %acb, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  call void @gm_unbind_locals(ptr %ctx, i32 %aonl)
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
  %saved_nr = alloca [128 x i64], align 8
  %p_nrs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  br label %save_or
save_or:
  %si = phi i64 [ 0, %a_or_list ], [ %nsi, %save_or_s ]
  %sd = icmp sge i64 %si, 128
  br i1 %sd, label %or_loop, label %save_or_s
save_or_s:
  %sp_src = getelementptr inbounds [32 x i64], ptr %p_nrs, i64 0, i64 %si
  %sv = load i64, ptr %sp_src, align 8
  %sp_dst = getelementptr inbounds [128 x i64], ptr %saved_nr, i64 0, i64 %si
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
  %rd_r = icmp sge i64 %ri_r, 128
  br i1 %rd_r, label %or_run, label %or_rest_s
or_rest_s:
  %rs_src = getelementptr inbounds [128 x i64], ptr %saved_nr, i64 0, i64 %ri_r
  %rv_r = load i64, ptr %rs_src, align 8
  %rs_dst = getelementptr inbounds [32 x i64], ptr %p_nrs, i64 0, i64 %ri_r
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
  %is_asgn0 = or i1 %l_pr, %l_init_id
  br i1 %is_asgn0, label %ab_eq_var, label %ab_eq_chk_al
ab_eq_chk_al:
  br i1 %l_id, label %ab_eq_chk_al2, label %as_guard
ab_eq_chk_al2:
  %al_psp = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 1
  %al_ps = load i32, ptr %al_psp, align 4
  %al_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %al_ps)
  %al_hli = icmp sge i32 %al_li, 0
  br i1 %al_hli, label %ab_eq_chk_al3, label %as_guard
ab_eq_chk_al3:
  %al_li64 = sext i32 %al_li to i64
  %al_nxp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_nxt, i64 0, i64 %al_li64
  %al_nxv = load i32, ptr %al_nxp, align 4
  %al_is_n0 = icmp ne i32 %al_nxv, 0
  %al_vp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_alias_var, i64 0, i64 %al_li64
  %al_vv = load i32, ptr %al_vp, align 4
  %al_hv = icmp ne i32 %al_vv, 0
  %al_in = and i1 %in_b, %al_hv
  %al_is_n = or i1 %al_is_n0, %al_in
  br i1 %al_is_n, label %ab_eq_var, label %as_guard
ab_eq_var:
  br i1 %l_pr, label %ab_eq_unw, label %ab_eq_id
ab_eq_unw:
  %p_plc = getelementptr inbounds %AstNode, ptr %bl, i32 0, i32 5
  %plc = load ptr, ptr %p_plc, align 8
  br label %ab_eq_id
ab_eq_id:
  %vnode = phi ptr [ %bl, %ab_eq_var ], [ %plc, %ab_eq_unw ]
  %p_vs = getelementptr inbounds %AstNode, ptr %vnode, i32 0, i32 1
  %vs0 = load i32, ptr %p_vs, align 4
  %eq_dum = alloca i32, align 4
  store i32 0, ptr %eq_dum, align 4
  %vs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %vs0, ptr %eq_dum)
  ; Check for flat-record/func EXCEPT: v' = [v EXCEPT !.f1 = e1, ...] / [v EXCEPT ![i] = e] / v' = _let_except
  %brk_ex = load i32, ptr %brn, align 4
  %is_let_r = icmp eq i32 %brk_ex, 17
  br i1 %is_let_r, label %ab_eq_let, label %ab_eq_chk_ex
ab_eq_let:
  ; v' = LET ... IN rhs -> bind LET defs, recurse on v' = rhs, then unbind!
  %eql_onl = alloca i32, align 4
  %eql_br = call i32 @gm_bind_let_defs(ptr %ctx, ptr %brn, i32 0, ptr %eql_onl)
  %eql_ok = icmp eq i32 %eql_br, 0
  br i1 %eql_ok, label %ab_eq_let2, label %ab_eq_let_seqwin
ab_eq_let_seqwin:
  ; Sliding-window sequence idiom: q' = LET s == Append(q, e) IN IF Len(s) > L THEN Tail(s) ELSE s
  %sw_lsl = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 -100)
  %sw_hlsl = icmp sge i32 %sw_lsl, 0
  br i1 %sw_hlsl, label %ab_eq_sw2, label %fail
ab_eq_sw2:
  %p_sw_dc = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %sw_dc = load i64, ptr %p_sw_dc, align 8
  %sw_dc1 = icmp eq i64 %sw_dc, 1
  br i1 %sw_dc1, label %ab_eq_sw3, label %fail
ab_eq_sw3:
  %p_sw_di = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %sw_di = load ptr, ptr %p_sw_di, align 8
  %sw_d0 = load ptr, ptr %sw_di, align 8
  %p_sw_db = getelementptr inbounds %AstNode, ptr %sw_d0, i32 0, i32 5
  %sw_db = load ptr, ptr %p_sw_db, align 8
  %sw_dbk = load i32, ptr %sw_db, align 4
  %sw_is_c = icmp eq i32 %sw_dbk, 40
  br i1 %sw_is_c, label %ab_eq_sw4, label %fail
ab_eq_sw4:
  %p_sw_cs = getelementptr inbounds %AstNode, ptr %sw_db, i32 0, i32 1
  %sw_cs = load i32, ptr %p_sw_cs, align 4
  %sw_app_s = call i32 @intern_str(ptr @.g_append_s, i64 6)
  %sw_is_a = icmp eq i32 %sw_cs, %sw_app_s
  %p_sw_ac = getelementptr inbounds %AstNode, ptr %sw_db, i32 0, i32 9
  %sw_ac = load i64, ptr %p_sw_ac, align 8
  %sw_ac2 = icmp eq i64 %sw_ac, 2
  %sw_aok = and i1 %sw_is_a, %sw_ac2
  br i1 %sw_aok, label %ab_eq_sw5, label %fail
ab_eq_sw5:
  %p_sw_ai = getelementptr inbounds %AstNode, ptr %sw_db, i32 0, i32 8
  %sw_ai = load ptr, ptr %p_sw_ai, align 8
  %sw_ep1 = getelementptr inbounds ptr, ptr %sw_ai, i64 1
  %sw_en = load ptr, ptr %sw_ep1, align 8
  %r_sw_el = call i64 @gm_emit_i32(ptr %ctx, ptr %sw_en, i32 0)
  %sw_eok = icmp sge i64 %r_sw_el, 0
  br i1 %sw_eok, label %ab_eq_sw6, label %fail
ab_eq_sw6:
  %p_sw_bd = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %sw_bd = load ptr, ptr %p_sw_bd, align 8
  %sw_bdk = load i32, ptr %sw_bd, align 4
  %sw_is_if = icmp eq i32 %sw_bdk, 14
  br i1 %sw_is_if, label %ab_eq_sw7, label %fail
ab_eq_sw7:
  %p_sw_cnd = getelementptr inbounds %AstNode, ptr %sw_bd, i32 0, i32 5
  %sw_cnd = load ptr, ptr %p_sw_cnd, align 8
  %p_sw_cr = getelementptr inbounds %AstNode, ptr %sw_cnd, i32 0, i32 6
  %sw_cr = load ptr, ptr %p_sw_cr, align 8
  %sw_lv_p = alloca i64, align 8
  %sw_lok = call i32 @gm_fold_int(ptr %ctx, ptr %sw_cr, ptr %sw_lv_p)
  %sw_lb = icmp ne i32 %sw_lok, 0
  br i1 %sw_lb, label %ab_eq_sw8, label %fail
ab_eq_sw8:
  %sw_L = load i64, ptr %sw_lv_p, align 8
  %sw_lsl64 = sext i32 %sw_lsl to i64
  %sw_lcrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sw_lsl64
  %r_sw_len = load i64, ptr %sw_lcrp, align 8
  %r_sw_L = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sw_L)
  %r_sw_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  %r_sw_lt = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_sw_len, i64 %r_sw_L, ptr @.g_t_i32)
  %r_sw_l1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %r_sw_len, i64 %r_sw_c1, ptr @.g_t_i32)
  %r_sw_nl = call i64 @gm_emit_select(ptr %ctx, i64 %r_sw_lt, i64 %r_sw_l1, i64 %r_sw_L, ptr @.g_t_i32)
  %sw_lnrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sw_lsl64
  store i64 %r_sw_nl, ptr %sw_lnrp, align 8
  %sw_cap_p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %sw_lsl64
  %sw_cap = load i64, ptr %sw_cap_p, align 8
  %sw_Lm1 = sub i64 %sw_L, 1
  br label %ab_eq_sw_l
ab_eq_sw_l:
  %swk = phi i64 [ 0, %ab_eq_sw8 ], [ %nswk, %ab_eq_sw_n ]
  %swd = icmp sge i64 %swk, %sw_cap
  br i1 %swd, label %ab_eq_sw_done, label %ab_eq_sw_s
ab_eq_sw_s:
  %swk32 = trunc i64 %swk to i32
  %sw_kn1 = add i32 %swk32, 1
  %sw_tag = sub i32 0, %sw_kn1
  %sw_esl = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 %sw_tag)
  %sw_eok2 = icmp sge i32 %sw_esl, 0
  br i1 %sw_eok2, label %ab_eq_sw_u, label %ab_eq_sw_n
ab_eq_sw_u:
  %sw_e64 = sext i32 %sw_esl to i64
  %sw_ecp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sw_e64
  %r_sw_cur = load i64, ptr %sw_ecp, align 8
  %sw_oob = icmp sge i64 %swk, %sw_L
  br i1 %sw_oob, label %ab_eq_sw_keep, label %ab_eq_sw_u2
ab_eq_sw_keep:
  %sw_enp_k = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sw_e64
  store i64 %r_sw_cur, ptr %sw_enp_k, align 8
  br label %ab_eq_sw_n
ab_eq_sw_u2:
  %r_sw_k = call i64 @gm_emit_const_i32(ptr %ctx, i64 %swk)
  %r_sw_eq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_sw_len, i64 %r_sw_k, ptr @.g_t_i32)
  %r_sw_ap = call i64 @gm_emit_select(ptr %ctx, i64 %r_sw_eq, i64 %r_sw_el, i64 %r_sw_cur, ptr @.g_t_i32)
  %sw_is_last = icmp eq i64 %swk, %sw_Lm1
  br i1 %sw_is_last, label %ab_eq_sw_sh_l, label %ab_eq_sw_sh_n
ab_eq_sw_sh_l:
  br label %ab_eq_sw_sh_j
ab_eq_sw_sh_n:
  %sw_kn2 = add i32 %swk32, 2
  %sw_tag2 = sub i32 0, %sw_kn2
  %sw_esl2 = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 %sw_tag2)
  %sw_e2_64 = sext i32 %sw_esl2 to i64
  %sw_e2cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sw_e2_64
  %r_sw_nxt = load i64, ptr %sw_e2cp, align 8
  br label %ab_eq_sw_sh_j
ab_eq_sw_sh_j:
  %r_sw_sh = phi i64 [ %r_sw_el, %ab_eq_sw_sh_l ], [ %r_sw_nxt, %ab_eq_sw_sh_n ]
  %r_sw_fin = call i64 @gm_emit_select(ptr %ctx, i64 %r_sw_lt, i64 %r_sw_ap, i64 %r_sw_sh, ptr @.g_t_i32)
  %sw_enp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sw_e64
  store i64 %r_sw_fin, ptr %sw_enp, align 8
  br label %ab_eq_sw_n
ab_eq_sw_n:
  %nswk = add i64 %swk, 1
  br label %ab_eq_sw_l
ab_eq_sw_done:
  %r_sw_cc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_sw_cc
ab_eq_let2:
  %eql_pb = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %eql_b = load ptr, ptr %eql_pb, align 8
  %eql_syn = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %eql_syn, i8 0, i64 64)
  store i32 11, ptr %eql_syn, align 4
  %eql_sp1 = getelementptr inbounds %AstNode, ptr %eql_syn, i32 0, i32 1
  store i32 5, ptr %eql_sp1, align 4
  %eql_sp5 = getelementptr inbounds %AstNode, ptr %eql_syn, i32 0, i32 5
  store ptr %bl, ptr %eql_sp5, align 8
  %eql_sp6 = getelementptr inbounds %AstNode, ptr %eql_syn, i32 0, i32 6
  store ptr %eql_b, ptr %eql_sp6, align 8
  %r_eql = call i64 @gm_emit_action_one(ptr %ctx, ptr %eql_syn, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %eql_old = load i32, ptr %eql_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %eql_old)
  ret i64 %r_eql
ab_eq_chk_ex:
  %is_ex = icmp eq i32 %brk_ex, 37
  br i1 %is_ex, label %ab_eq_except, label %ab_eq_chk_letex
ab_eq_chk_letex:
  %is_lex_id = icmp eq i32 %brk_ex, 4
  br i1 %is_lex_id, label %ab_eq_chk_letex2, label %ab_eq_chk_fdef
ab_eq_chk_letex2:
  %p_lexs = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %lexs = load i32, ptr %p_lexs, align 4
  %lex_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %lexs)
  %lex_hli = icmp sge i32 %lex_li, 0
  br i1 %lex_hli, label %ab_eq_chk_letex3, label %ab_eq_chk_opex
ab_eq_chk_opex:
  %p_opex_m = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %opex_m = load ptr, ptr %p_opex_m, align 8
  %opex_op = call ptr @module_find_op(ptr %opex_m, i32 %lexs)
  %opex_h = icmp ne ptr %opex_op, null
  br i1 %opex_h, label %ab_eq_chk_opex2, label %ab_eq_chk_fdef
ab_eq_chk_opex2:
  %p_opex_np = getelementptr inbounds %AstNode, ptr %opex_op, i32 0, i32 9
  %opex_np = load i64, ptr %p_opex_np, align 8
  %opex_0 = icmp eq i64 %opex_np, 0
  br i1 %opex_0, label %ab_eq_chk_opex3, label %ab_eq_chk_fdef
ab_eq_chk_opex3:
  %p_opex_b = getelementptr inbounds %AstNode, ptr %opex_op, i32 0, i32 5
  %opex_b = load ptr, ptr %p_opex_b, align 8
  %opex_bnn = icmp ne ptr %opex_b, null
  br i1 %opex_bnn, label %ab_eq_chk_opex4, label %ab_eq_chk_fdef
ab_eq_chk_opex4:
  %opex_bk = load i32, ptr %opex_b, align 4
  %opex_37 = icmp eq i32 %opex_bk, 37
  br i1 %opex_37, label %ab_eq_except, label %ab_eq_chk_fdef
ab_eq_chk_letex3:
  %lex_li64 = sext i32 %lex_li to i64
  %lex_opp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %lex_li64
  %lex_op = load ptr, ptr %lex_opp, align 8
  %lex_nn = icmp ne ptr %lex_op, null
  br i1 %lex_nn, label %ab_eq_chk_letex4, label %ab_eq_chk_fdef
ab_eq_chk_letex4:
  %lex_k = load i32, ptr %lex_op, align 4
  %lex_is37 = icmp eq i32 %lex_k, 37
  br i1 %lex_is37, label %ab_eq_except, label %ab_eq_chk_fdef
ab_eq_chk_fdef:
  ; Check for flattened function construction: v = [x \in D |-> body] (AST_FUNC_DEF = 34)
  %is_fdef = icmp eq i32 %brk_ex, 34
  br i1 %is_fdef, label %ab_eq_fdef, label %ab_eq_chk_tup
ab_eq_chk_tup:
  ; Check for fixed-length tuple/sequence assignment: v = <<e1, ..., ek>> (AST_TUPLE = 26)
  %is_tup_a = icmp eq i32 %brk_ex, 26
  br i1 %is_tup_a, label %ab_eq_tup, label %ab_eq_chk_rec
ab_eq_chk_rec:
  ; Check for flat record literal assignment: v = [a |-> e1, b |-> e2] (AST_RECORD = 30)
  %is_rec_a = icmp eq i32 %brk_ex, 30
  br i1 %is_rec_a, label %ab_eq_rec, label %ab_eq_chk_seqcall
ab_eq_chk_seqcall:
  ; Check for bounded sequence Append(q, v) or Tail(q) (AST_CALL = 40), or user call returning multi-slot value
  %is_sqc_a = icmp eq i32 %brk_ex, 40
  br i1 %is_sqc_a, label %ab_eq_seqcall, label %ab_eq_chk_ifst
ab_eq_chk_ifst:
  ; Static IF short-circuit for multi-slot assignment (e.g. SeqFromSet's IF S = {} THEN <<>> ELSE ...)
  %is_ifst = icmp eq i32 %brk_ex, 14
  br i1 %is_ifst, label %ab_eq_ifst2, label %ab_eq_plain
ab_eq_ifst2:
  %ifst_ms = call i1 @gm_has_multi_slots(ptr %ctx, i32 %vs)
  br i1 %ifst_ms, label %ab_eq_ifst3, label %ab_eq_plain
ab_eq_ifst3:
  %ifst_cp = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %ifst_c = load ptr, ptr %ifst_cp, align 8
  %ifst_v = call i32 @gm_fold_cond_static(ptr %ctx, ptr %ifst_c)
  %ifst_ok = icmp sge i32 %ifst_v, 0
  br i1 %ifst_ok, label %ab_eq_ifst4, label %ab_eq_plain
ab_eq_ifst4:
  %ifst_tp = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %ifst_t = load ptr, ptr %ifst_tp, align 8
  %ifst_ep = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 7
  %ifst_e = load ptr, ptr %ifst_ep, align 8
  %ifst_ist = icmp eq i32 %ifst_v, 1
  %ifst_br = select i1 %ifst_ist, ptr %ifst_t, ptr %ifst_e
  %ifst_syn = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %ifst_syn, i8 0, i64 64)
  store i32 11, ptr %ifst_syn, align 4
  %ifst_sp1 = getelementptr inbounds %AstNode, ptr %ifst_syn, i32 0, i32 1
  store i32 5, ptr %ifst_sp1, align 4
  %ifst_sp5 = getelementptr inbounds %AstNode, ptr %ifst_syn, i32 0, i32 5
  store ptr %bl, ptr %ifst_sp5, align 8
  %ifst_sp6 = getelementptr inbounds %AstNode, ptr %ifst_syn, i32 0, i32 6
  store ptr %ifst_br, ptr %ifst_sp6, align 8
  %r_ifst = call i64 @gm_emit_action_one(ptr %ctx, ptr %ifst_syn, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_ifst
ab_eq_seqcall:
  %sqc_ps = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %sqc_sym = load i32, ptr %sqc_ps, align 4
  %sqc_app_s = call i32 @intern_str(ptr @.g_append_s, i64 6)
  %sqc_tl_s = call i32 @intern_str(ptr @.g_tail_s, i64 4)
  %sqc_is_app = icmp eq i32 %sqc_sym, %sqc_app_s
  %sqc_is_tl = icmp eq i32 %sqc_sym, %sqc_tl_s
  %sqc_is_at = or i1 %sqc_is_app, %sqc_is_tl
  br i1 %sqc_is_at, label %ab_eq_seqcall2, label %ab_eq_ucall
ab_eq_ucall:
  %uc_ms = call i1 @gm_has_multi_slots(ptr %ctx, i32 %vs)
  br i1 %uc_ms, label %ab_eq_ucall2, label %ab_eq_plain
ab_eq_ucall2:
  %uc_bp = alloca ptr, align 8
  %uc_onl = alloca i32, align 4
  %uc_rc = call i32 @gm_bind_call_args(ptr %ctx, ptr %brn, i32 0, ptr %uc_bp, ptr %uc_onl)
  %uc_ok = icmp eq i32 %uc_rc, 0
  br i1 %uc_ok, label %ab_eq_ucall3, label %ab_eq_plain
ab_eq_ucall3:
  %uc_b = load ptr, ptr %uc_bp, align 8
  %uc_syn = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %uc_syn, i8 0, i64 64)
  store i32 11, ptr %uc_syn, align 4
  %uc_sp1 = getelementptr inbounds %AstNode, ptr %uc_syn, i32 0, i32 1
  store i32 5, ptr %uc_sp1, align 4
  %uc_sp5 = getelementptr inbounds %AstNode, ptr %uc_syn, i32 0, i32 5
  store ptr %bl, ptr %uc_sp5, align 8
  %uc_sp6 = getelementptr inbounds %AstNode, ptr %uc_syn, i32 0, i32 6
  store ptr %uc_b, ptr %uc_sp6, align 8
  %r_uc_eq = call i64 @gm_emit_action_one(ptr %ctx, ptr %uc_syn, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %uc_old = load i32, ptr %uc_onl, align 4
  call void @gm_unbind_locals(ptr %ctx, i32 %uc_old)
  ret i64 %r_uc_eq
ab_eq_seqcall2:
  %sqc_pcn = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %sqc_cn = load i64, ptr %sqc_pcn, align 8
  %sqc_want = select i1 %sqc_is_app, i64 2, i64 1
  %sqc_cok = icmp eq i64 %sqc_cn, %sqc_want
  br i1 %sqc_cok, label %ab_eq_seqcall3, label %fail
ab_eq_seqcall3:
  %sqc_pit = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %sqc_it = load ptr, ptr %sqc_pit, align 8
  %sqc_a0 = load ptr, ptr %sqc_it, align 8
  %sqc_a0k = load i32, ptr %sqc_a0, align 4
  %sqc_a0_id = icmp eq i32 %sqc_a0k, 4
  br i1 %sqc_a0_id, label %ab_eq_seqcall4, label %fail
ab_eq_seqcall4:
  %sqc_pa0s = getelementptr inbounds %AstNode, ptr %sqc_a0, i32 0, i32 1
  %sqc_qsym = load i32, ptr %sqc_pa0s, align 4
  %sqc_qlsl = call i32 @gm_find_slot(ptr %ctx, i32 %sqc_qsym, i32 -100)
  %sqc_vlsl = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 -100)
  %sqc_ok1 = icmp sge i32 %sqc_qlsl, 0
  %sqc_ok2 = icmp sge i32 %sqc_vlsl, 0
  %sqc_ok12 = and i1 %sqc_ok1, %sqc_ok2
  br i1 %sqc_ok12, label %ab_eq_seqcall5, label %fail
ab_eq_seqcall5:
  %sqc_qls64 = sext i32 %sqc_qlsl to i64
  %sqc_qlen_p = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sqc_qls64
  %sqc_rlen = load i64, ptr %sqc_qlen_p, align 8
  %sqc_c0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %sqc_c1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 1)
  br i1 %sqc_is_app, label %ab_sq_ev_app, label %ab_sq_save_init
ab_sq_ev_app:
  %sqc_a1p = getelementptr inbounds ptr, ptr %sqc_it, i64 1
  %sqc_a1 = load ptr, ptr %sqc_a1p, align 8
  %sqc_rval0 = call i64 @gm_emit_i32(ptr %ctx, ptr %sqc_a1, i32 0)
  %sqc_rvok = icmp sge i64 %sqc_rval0, 0
  br i1 %sqc_rvok, label %ab_sq_save_init, label %fail
ab_sq_save_init:
  %sqc_rval = phi i64 [ %sqc_c0, %ab_eq_seqcall5 ], [ %sqc_rval0, %ab_sq_ev_app ]
  %sqc_save = alloca [128 x i64], align 8
  %p_sqnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %sqnv = load i32, ptr %p_sqnv, align 4
  %sqnv64 = sext i32 %sqnv to i64
  br label %ab_sq_l
ab_sq_l:
  %sqi = phi i64 [ 0, %ab_sq_save_init ], [ %nsqi, %ab_sq_n ]
  %sqd_l = icmp sge i64 %sqi, %sqnv64
  br i1 %sqd_l, label %ab_sq_run, label %ab_sq_s
ab_sq_s:
  %sq_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sqi
  %sq_ov = load i64, ptr %sq_np, align 8
  %sq_sp = getelementptr inbounds [128 x i64], ptr %sqc_save, i64 0, i64 %sqi
  store i64 %sq_ov, ptr %sq_sp, align 8
  %sq_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %sqi
  %sq_vs = load i32, ptr %sq_vp, align 4
  %sq_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %sqi
  %sq_fs = load i32, ptr %sq_fp, align 4
  %sq_mv = icmp eq i32 %sq_vs, %vs
  br i1 %sq_mv, label %ab_sq_upd, label %ab_sq_n
ab_sq_upd:
  %sq_islen = icmp eq i32 %sq_fs, -100
  br i1 %sq_islen, label %ab_sq_upd_len, label %ab_sq_upd_el
ab_sq_upd_len:
  br i1 %sqc_is_app, label %ab_sq_len_inc, label %ab_sq_len_dec
ab_sq_len_inc:
  %r_nlen_a = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_add, i64 %sqc_rlen, i64 %sqc_c1, ptr @.g_t_i32)
  store i64 %r_nlen_a, ptr %sq_np, align 8
  br label %ab_sq_n
ab_sq_len_dec:
  %r_nlen_t = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_sub, i64 %sqc_rlen, i64 %sqc_c1, ptr @.g_t_i32)
  store i64 %r_nlen_t, ptr %sq_np, align 8
  br label %ab_sq_n
ab_sq_upd_el:
  %sq_neg = sub i32 0, %sq_fs
  %sq_k32 = sub i32 %sq_neg, 1
  %sq_k64 = sext i32 %sq_k32 to i64
  br i1 %sqc_is_app, label %ab_sq_el_app, label %ab_sq_el_tl
ab_sq_el_app:
  %sq_qesl = call i32 @gm_find_slot(ptr %ctx, i32 %sqc_qsym, i32 %sq_fs)
  %sq_qes64 = sext i32 %sq_qesl to i64
  %sq_qecp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sq_qes64
  %sq_qecv = load i64, ptr %sq_qecp, align 8
  %r_sqk = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_k64)
  %r_sqeq = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %sqc_rlen, i64 %r_sqk, ptr @.g_t_i32)
  %r_sqnv = call i64 @gm_emit_select(ptr %ctx, i64 %r_sqeq, i64 %sqc_rval, i64 %sq_qecv, ptr @.g_t_i32)
  store i64 %r_sqnv, ptr %sq_np, align 8
  br label %ab_sq_n
ab_sq_el_tl:
  %sq_nxfs = sub i32 %sq_fs, 1
  %sq_nxsl = call i32 @gm_find_slot(ptr %ctx, i32 %sqc_qsym, i32 %sq_nxfs)
  %sq_has_nx = icmp sge i32 %sq_nxsl, 0
  br i1 %sq_has_nx, label %ab_sq_tl_sh, label %ab_sq_tl_z
ab_sq_tl_sh:
  %sq_nxs64 = sext i32 %sq_nxsl to i64
  %sq_nxcp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %sq_nxs64
  %sq_nxcv = load i64, ptr %sq_nxcp, align 8
  %sq_kp1 = add i64 %sq_k64, 1
  %r_sqkp1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %sq_kp1)
  %r_sqin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_lt, i64 %r_sqkp1, i64 %sqc_rlen, ptr @.g_t_i32)
  %r_sqtv = call i64 @gm_emit_select(ptr %ctx, i64 %r_sqin, i64 %sq_nxcv, i64 %sqc_c0, ptr @.g_t_i32)
  store i64 %r_sqtv, ptr %sq_np, align 8
  br label %ab_sq_n
ab_sq_tl_z:
  store i64 %sqc_c0, ptr %sq_np, align 8
  br label %ab_sq_n
ab_sq_n:
  %nsqi = add i64 %sqi, 1
  br label %ab_sq_l
ab_sq_run:
  %r_sqc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %ab_sq_rs
ab_sq_rs:
  %sqrj = phi i64 [ 0, %ab_sq_run ], [ %nsqrj, %ab_sq_rss ]
  %sqrd = icmp sge i64 %sqrj, %sqnv64
  br i1 %sqrd, label %ab_sq_ret, label %ab_sq_rss
ab_sq_rss:
  %sq_rsp = getelementptr inbounds [128 x i64], ptr %sqc_save, i64 0, i64 %sqrj
  %sq_rsv = load i64, ptr %sq_rsp, align 8
  %sq_rnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %sqrj
  store i64 %sq_rsv, ptr %sq_rnp, align 8
  %nsqrj = add i64 %sqrj, 1
  br label %ab_sq_rs
ab_sq_ret:
  ret i64 %r_sqc
ab_eq_rec:
  %p_rit = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %rit = load ptr, ptr %p_rit, align 8
  %p_rcn = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %rcn = load i64, ptr %p_rcn, align 8
  %rec_save = alloca [128 x i64], align 8
  %p_rnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %rnv = load i32, ptr %p_rnv, align 4
  %rnv64 = sext i32 %rnv to i64
  br label %ab_rec_sv_l
ab_rec_sv_l:
  %rsvi = phi i64 [ 0, %ab_eq_rec ], [ %nrsvi, %ab_rec_sv_s ]
  %rsvd = icmp sge i64 %rsvi, %rnv64
  br i1 %rsvd, label %ab_rec_l, label %ab_rec_sv_s
ab_rec_sv_s:
  %rsv_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rsvi
  %rsv_ov = load i64, ptr %rsv_np, align 8
  %rsv_sp = getelementptr inbounds [128 x i64], ptr %rec_save, i64 0, i64 %rsvi
  store i64 %rsv_ov, ptr %rsv_sp, align 8
  %nrsvi = add i64 %rsvi, 1
  br label %ab_rec_sv_l
ab_rec_l:
  %rfi_a = phi i64 [ 0, %ab_rec_sv_l ], [ %nrfi_a, %ab_rec_st ]
  %rfd_a = icmp sge i64 %rfi_a, %rcn
  br i1 %rfd_a, label %ab_rec_run, label %ab_rec_s
ab_rec_s:
  %rfp_a = getelementptr inbounds ptr, ptr %rit, i64 %rfi_a
  %rfn_a = load ptr, ptr %rfp_a, align 8
  %p_rfs_a = getelementptr inbounds %AstNode, ptr %rfn_a, i32 0, i32 1
  %rfs_a = load i32, ptr %p_rfs_a, align 4
  %p_rfv_a = getelementptr inbounds %AstNode, ptr %rfn_a, i32 0, i32 5
  %rfv_a = load ptr, ptr %p_rfv_a, align 8
  %rf_sl_a = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 %rfs_a)
  %rf_ok_a = icmp sge i32 %rf_sl_a, 0
  br i1 %rf_ok_a, label %ab_rec_ev, label %fail
ab_rec_ev:
  %rf_sl64_e = sext i32 %rf_sl_a to i64
  %rf_isp_e = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %rf_sl64_e
  %rf_isv_e = load i32, ptr %rf_isp_e, align 4
  %rf_iset_e = icmp ne i32 %rf_isv_e, 0
  br i1 %rf_iset_e, label %ab_rec_ev_s, label %ab_rec_ev_i
ab_rec_ev_s:
  %r_rfv_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %rfv_a, i32 0, i32 %rf_sl_a)
  br label %ab_rec_ev_j
ab_rec_ev_i:
  %r_rfv_i = call i64 @gm_emit_i32(ptr %ctx, ptr %rfv_a, i32 0)
  br label %ab_rec_ev_j
ab_rec_ev_j:
  %r_rfv = phi i64 [ %r_rfv_s, %ab_rec_ev_s ], [ %r_rfv_i, %ab_rec_ev_i ]
  %rf_vok = icmp sge i64 %r_rfv, 0
  br i1 %rf_vok, label %ab_rec_st, label %fail
ab_rec_st:
  %rf_sl64 = sext i32 %rf_sl_a to i64
  %rf_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rf_sl64
  store i64 %r_rfv, ptr %rf_np, align 8
  %nrfi_a = add i64 %rfi_a, 1
  br label %ab_rec_l
ab_rec_run:
  %r_rc_a = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %ab_rec_rs
ab_rec_rs:
  %rrj = phi i64 [ 0, %ab_rec_run ], [ %nrrj, %ab_rec_rss ]
  %rrd = icmp sge i64 %rrj, %rnv64
  br i1 %rrd, label %ab_rec_ret, label %ab_rec_rss
ab_rec_rss:
  %rrs = getelementptr inbounds [128 x i64], ptr %rec_save, i64 0, i64 %rrj
  %rrv = load i64, ptr %rrs, align 8
  %rrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rrj
  store i64 %rrv, ptr %rrp, align 8
  %nrrj = add i64 %rrj, 1
  br label %ab_rec_rs
ab_rec_ret:
  ret i64 %r_rc_a
ab_eq_tup:
  %p_tit = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 8
  %tit = load ptr, ptr %p_tit, align 8
  %p_tcn = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 9
  %tcn = load i64, ptr %p_tcn, align 8
  %tup_save = alloca [128 x i64], align 8
  %p_tnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %tnv = load i32, ptr %p_tnv, align 4
  %tnv64 = sext i32 %tnv to i64
  br label %ab_tup_loop
ab_tup_loop:
  %ti = phi i64 [ 0, %ab_eq_tup ], [ %nti, %ab_tup_next ]
  %td = icmp sge i64 %ti, %tnv64
  br i1 %td, label %ab_tup_run, label %ab_tup_step
ab_tup_step:
  %t_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ti
  %t_ov = load i64, ptr %t_np, align 8
  %t_sp = getelementptr inbounds [128 x i64], ptr %tup_save, i64 0, i64 %ti
  store i64 %t_ov, ptr %t_sp, align 8
  %t_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %ti
  %t_vs = load i32, ptr %t_vp, align 4
  %t_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %ti
  %t_fs = load i32, ptr %t_fp, align 4
  %t_m1 = icmp eq i32 %t_vs, %vs
  %t_is_len = icmp eq i32 %t_fs, -100
  %t_mlen = and i1 %t_m1, %t_is_len
  br i1 %t_mlen, label %ab_tup_set_len, label %ab_tup_chk_el
ab_tup_set_len:
  %r_tlen = call i64 @gm_emit_const_i32(ptr %ctx, i64 %tcn)
  store i64 %r_tlen, ptr %t_np, align 8
  br label %ab_tup_next
ab_tup_chk_el:
  %t_m2a = icmp slt i32 %t_fs, 0
  %t_m2b = icmp sgt i32 %t_fs, -100
  %t_m2 = and i1 %t_m2a, %t_m2b
  %t_m = and i1 %t_m1, %t_m2
  br i1 %t_m, label %ab_tup_eval, label %ab_tup_next
ab_tup_eval:
  %t_neg = sub i32 0, %t_fs
  %t_k32 = sub i32 %t_neg, 1
  %t_k64 = sext i32 %t_k32 to i64
  ; Check for 2D tuple-of-tuples: << <<e11, e12>>, ... >>
  %t_d2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %ti
  %t_d2l = load i64, ptr %t_d2p, align 8
  %t_is2d = icmp sgt i64 %t_d2l, 0
  br i1 %t_is2d, label %ab_tup_2d, label %ab_tup_1d
ab_tup_2d:
  %t_oi = sdiv i64 %t_k64, %t_d2l
  %t_ij = srem i64 %t_k64, %t_d2l
  %t_o_inb = icmp slt i64 %t_oi, %tcn
  br i1 %t_o_inb, label %ab_tup_2d2, label %fail
ab_tup_2d2:
  %t_oep = getelementptr inbounds ptr, ptr %tit, i64 %t_oi
  %t_oen = load ptr, ptr %t_oep, align 8
  %t_oek = load i32, ptr %t_oen, align 4
  %t_oe_tp = icmp eq i32 %t_oek, 26
  br i1 %t_oe_tp, label %ab_tup_2d3, label %fail
ab_tup_2d3:
  %t_pit2 = getelementptr inbounds %AstNode, ptr %t_oen, i32 0, i32 8
  %t_it2 = load ptr, ptr %t_pit2, align 8
  %t_pcn2 = getelementptr inbounds %AstNode, ptr %t_oen, i32 0, i32 9
  %t_cn2 = load i64, ptr %t_pcn2, align 8
  %t_i_inb = icmp slt i64 %t_ij, %t_cn2
  br i1 %t_i_inb, label %ab_tup_2d4, label %fail
ab_tup_2d4:
  %t_iep = getelementptr inbounds ptr, ptr %t_it2, i64 %t_ij
  %t_ien = load ptr, ptr %t_iep, align 8
  %r_tv2d = call i64 @gm_emit_i32(ptr %ctx, ptr %t_ien, i32 0)
  %t_vok2d = icmp sge i64 %r_tv2d, 0
  br i1 %t_vok2d, label %ab_tup_st2d, label %fail
ab_tup_st2d:
  store i64 %r_tv2d, ptr %t_np, align 8
  br label %ab_tup_next
ab_tup_1d:
  %t_inb = icmp slt i64 %t_k64, %tcn
  br i1 %t_inb, label %ab_tup_ev2, label %ab_tup_chk_pad
ab_tup_chk_pad:
  %t_has_len = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 -100)
  %t_is_seq = icmp sge i32 %t_has_len, 0
  br i1 %t_is_seq, label %ab_tup_pad0, label %fail
ab_tup_pad0:
  %r_tz0 = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  store i64 %r_tz0, ptr %t_np, align 8
  br label %ab_tup_next
ab_tup_ev2:
  %t_ep = getelementptr inbounds ptr, ptr %tit, i64 %t_k64
  %t_en = load ptr, ptr %t_ep, align 8
  %r_tv = call i64 @gm_emit_i32(ptr %ctx, ptr %t_en, i32 0)
  %t_vok = icmp sge i64 %r_tv, 0
  br i1 %t_vok, label %ab_tup_st, label %fail
ab_tup_st:
  store i64 %r_tv, ptr %t_np, align 8
  br label %ab_tup_next
ab_tup_next:
  %nti = add i64 %ti, 1
  br label %ab_tup_loop
ab_tup_run:
  %r_tc = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  br label %ab_tup_rs
ab_tup_rs:
  %trj = phi i64 [ 0, %ab_tup_run ], [ %ntrj, %ab_tup_rss ]
  %trd = icmp sge i64 %trj, %tnv64
  br i1 %trd, label %ab_tup_ret, label %ab_tup_rss
ab_tup_rss:
  %trs = getelementptr inbounds [128 x i64], ptr %tup_save, i64 0, i64 %trj
  %trv = load i64, ptr %trs, align 8
  %trp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %trj
  store i64 %trv, ptr %trp, align 8
  %ntrj = add i64 %trj, 1
  br label %ab_tup_rs
ab_tup_ret:
  ret i64 %r_tc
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
  %fd_save = alloca [128 x i64], align 8
  %p_fdnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %fdnv = load i32, ptr %p_fdnv, align 4
  %fdnv64 = sext i32 %fdnv to i64
  %p_fdnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %fdnl = load i32, ptr %p_fdnl, align 4
  %fdnl_ok = icmp slt i32 %fdnl, 32
  br i1 %fdnl_ok, label %ab_fd_loop, label %fail
ab_fd_loop:
  %fdi = phi i64 [ 0, %ab_fd2 ], [ %nfdi, %ab_fd_next ]
  %fdd = icmp sge i64 %fdi, %fdnv64
  br i1 %fdd, label %ab_fd_run, label %ab_fd_step
ab_fd_step:
  %fd_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fdi
  %fd_ov = load i64, ptr %fd_np, align 8
  %fd_sp = getelementptr inbounds [128 x i64], ptr %fd_save, i64 0, i64 %fdi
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
  ; Check for nested 2D function literal [i \in D1 |-> [j \in D2 |-> inner_body]]
  %fd_d2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %fdi
  %fd_d2l = load i64, ptr %fd_d2p, align 8
  %fd_bk_c = load i32, ptr %fdbody, align 4
  %fd_2da = icmp sgt i64 %fd_d2l, 0
  %fd_2db = icmp eq i32 %fd_bk_c, 34
  %fd_is2d = and i1 %fd_2da, %fd_2db
  br i1 %fd_is2d, label %ab_fd_eval2d, label %ab_fd_chk_frec
ab_fd_chk_frec:
  %fd_rfp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %fdi
  %fd_rfs = load i32, ptr %fd_rfp, align 4
  %fd_fr1 = icmp ne i32 %fd_rfs, 0
  %fd_fr2 = icmp eq i32 %fd_bk_c, 30
  %fd_isfr = and i1 %fd_fr1, %fd_fr2
  br i1 %fd_isfr, label %ab_fd_eval_frec, label %ab_fd_eval1d
ab_fd_eval_frec:
  %fd_fr_1lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %fdi
  %fd_fr_1lo = load i64, ptr %fd_fr_1lp, align 8
  %fd_fr_qi = sdiv i64 %fd_k64, %fd_d2l
  %fd_fr_v1 = add i64 %fd_fr_1lo, %fd_fr_qi
  %r_fdfr_v1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fd_fr_v1)
  %fdfr_nl64 = sext i32 %fdnl to i64
  %fdfr_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %fdfr_nl64
  store i32 %fdbs, ptr %fdfr_lsp, align 4
  %fdfr_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %fdfr_nl64
  store i64 %r_fdfr_v1, ptr %fdfr_lrp, align 8
  %fdfr_hcp = getelementptr inbounds [32 x i32], ptr @g_gpu_loc_has_const, i64 0, i64 %fdfr_nl64
  %fdfr_cvp = getelementptr inbounds [32 x i64], ptr @g_gpu_loc_const_val, i64 0, i64 %fdfr_nl64
  store i32 1, ptr %fdfr_hcp, align 4
  store i64 %fd_fr_v1, ptr %fdfr_cvp, align 8
  %fdfr_nl1 = add i32 %fdnl, 1
  store i32 %fdfr_nl1, ptr %p_fdnl, align 4
  %p_fdfr_fi = getelementptr inbounds %AstNode, ptr %fdbody, i32 0, i32 8
  %fdfr_fi = load ptr, ptr %p_fdfr_fi, align 8
  %p_fdfr_fc = getelementptr inbounds %AstNode, ptr %fdbody, i32 0, i32 9
  %fdfr_fc = load i64, ptr %p_fdfr_fc, align 8
  br label %ab_fdfr_fl
ab_fdfr_fl:
  %fdfr_j = phi i64 [ 0, %ab_fd_eval_frec ], [ %nfdfr_j, %ab_fdfr_fn ]
  %fdfr_d = icmp sge i64 %fdfr_j, %fdfr_fc
  br i1 %fdfr_d, label %ab_fdfr_fail, label %ab_fdfr_fs
ab_fdfr_fail:
  call void @gm_unbind_locals(ptr %ctx, i32 %fdnl)
  br label %fail
ab_fdfr_fs:
  %fdfr_ep = getelementptr inbounds ptr, ptr %fdfr_fi, i64 %fdfr_j
  %fdfr_en = load ptr, ptr %fdfr_ep, align 8
  %fdfr_sp = getelementptr inbounds %AstNode, ptr %fdfr_en, i32 0, i32 1
  %fdfr_sym = load i32, ptr %fdfr_sp, align 4
  %fdfr_hit = icmp eq i32 %fdfr_sym, %fd_rfs
  br i1 %fdfr_hit, label %ab_fdfr_ev, label %ab_fdfr_fn
ab_fdfr_fn:
  %nfdfr_j = add i64 %fdfr_j, 1
  br label %ab_fdfr_fl
ab_fdfr_ev:
  %fdfr_vp = getelementptr inbounds %AstNode, ptr %fdfr_en, i32 0, i32 5
  %fdfr_ve = load ptr, ptr %fdfr_vp, align 8
  %r_fdfr_val = call i64 @gm_emit_i32(ptr %ctx, ptr %fdfr_ve, i32 0)
  br label %ab_fd_ev_join
ab_fd_eval2d:
  %fd_nl2_ok = icmp slt i32 %fdnl, 31
  br i1 %fd_nl2_ok, label %ab_fd_2d2, label %fail
ab_fd_2d2:
  %fd_1lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %fdi
  %fd_1lo = load i64, ptr %fd_1lp, align 8
  %fd_2lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %fdi
  %fd_2lo = load i64, ptr %fd_2lp, align 8
  %fd_qi = sdiv i64 %fd_k64, %fd_d2l
  %fd_rj = srem i64 %fd_k64, %fd_d2l
  %fd_v1 = add i64 %fd_1lo, %fd_qi
  %fd_v2 = add i64 %fd_2lo, %fd_rj
  %r_fdv1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fd_v1)
  %fdbk2 = load i32, ptr %fdbody, align 4
  %fdb_istup = icmp eq i32 %fdbk2, 26
  br i1 %fdb_istup, label %ab_fd_2dtup, label %ab_fd_2dfd
ab_fd_2dtup:
  %p_ft2i = getelementptr inbounds %AstNode, ptr %fdbody, i32 0, i32 8
  %ft2i = load ptr, ptr %p_ft2i, align 8
  %ft2ep = getelementptr inbounds ptr, ptr %ft2i, i64 %fd_rj
  %ft2en = load ptr, ptr %ft2ep, align 8
  %fdnl64_t = sext i32 %fdnl to i64
  %fd_lsp_t = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %fdnl64_t
  %fd_lrp_t = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %fdnl64_t
  store i32 %fdbs, ptr %fd_lsp_t, align 4
  store i64 %r_fdv1, ptr %fd_lrp_t, align 8
  %fdnl1_t = add i32 %fdnl, 1
  store i32 %fdnl1_t, ptr %p_fdnl, align 4
  %r_fdv_2dt = call i64 @gm_emit_i32(ptr %ctx, ptr %ft2en, i32 0)
  br label %ab_fd_ev_join
ab_fd_2dfd:
  %r_fdv2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fd_v2)
  %p_ib2i = getelementptr inbounds %AstNode, ptr %fdbody, i32 0, i32 8
  %ib2i = load ptr, ptr %p_ib2i, align 8
  %ib20 = load ptr, ptr %ib2i, align 8
  %p_bs2 = getelementptr inbounds %AstNode, ptr %ib20, i32 0, i32 1
  %fdbs2 = load i32, ptr %p_bs2, align 4
  %p_ib2b = getelementptr inbounds %AstNode, ptr %fdbody, i32 0, i32 5
  %ib2b = load ptr, ptr %p_ib2b, align 8
  %fdnl64_2 = sext i32 %fdnl to i64
  %fdnl64_2p = add i64 %fdnl64_2, 1
  %fd_lsp_a = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %fdnl64_2
  store i32 %fdbs, ptr %fd_lsp_a, align 4
  %fd_lrp_a = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %fdnl64_2
  store i64 %r_fdv1, ptr %fd_lrp_a, align 8
  %fd_lsp_b = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %fdnl64_2p
  store i32 %fdbs2, ptr %fd_lsp_b, align 4
  %fd_lrp_b = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %fdnl64_2p
  store i64 %r_fdv2, ptr %fd_lrp_b, align 8
  %fdnl2 = add i32 %fdnl, 2
  store i32 %fdnl2, ptr %p_fdnl, align 4
  %r_fdv_2d = call i64 @gm_emit_i32(ptr %ctx, ptr %ib2b, i32 0)
  br label %ab_fd_ev_join
ab_fd_eval1d:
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
  %fd_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fdi
  %fd_isv = load i32, ptr %fd_isp, align 4
  %fd_isset = icmp ne i32 %fd_isv, 0
  br i1 %fd_isset, label %ab_fd_ev_set, label %ab_fd_ev_sc
ab_fd_ev_set:
  %fdi32 = trunc i64 %fdi to i32
  %r_fdv_set = call i64 @gm_emit_set_mask(ptr %ctx, ptr %fdbody, i32 0, i32 %fdi32)
  %fdv_sok = icmp sge i64 %r_fdv_set, 0
  br i1 %fdv_sok, label %ab_fd_ev_join, label %ab_fd_ev_sc
ab_fd_ev_sc:
  %r_fdv_sc = call i64 @gm_emit_i32(ptr %ctx, ptr %fdbody, i32 0)
  br label %ab_fd_ev_join
ab_fd_ev_join:
  %r_fdv = phi i64 [ %r_fdv_set, %ab_fd_ev_set ], [ %r_fdv_sc, %ab_fd_ev_sc ], [ %r_fdv_2d, %ab_fd_2dfd ], [ %r_fdv_2dt, %ab_fd_2dtup ], [ %r_fdfr_val, %ab_fdfr_ev ]
  call void @gm_unbind_locals(ptr %ctx, i32 %fdnl)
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
  %fdrs = getelementptr inbounds [128 x i64], ptr %fd_save, i64 0, i64 %fdrj
  %fdrv = load i64, ptr %fdrs, align 8
  %fdrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %fdrj
  store i64 %fdrv, ptr %fdrp, align 8
  %nfdrj = add i64 %fdrj, 1
  br label %ab_fd_rs
ab_fd_ret:
  ret i64 %r_fdc
ab_eq_except:
  %ex_root = phi ptr [ %brn, %ab_eq_chk_ex ], [ %lex_op, %ab_eq_chk_letex4 ], [ %opex_b, %ab_eq_chk_opex4 ]
  ; Support single and nested/chained EXCEPT: f' = [[f EXCEPT ![1] = 0] EXCEPT ![2] = 1]
  %ex_chain = alloca [16 x ptr], align 8
  br label %ab_ex_unw
ab_ex_unw:
  %ex_cur = phi ptr [ %ex_root, %ab_eq_except ], [ %ex_base_n, %ab_ex_push2 ], [ %ex_let_n, %ab_ex_let2 ]
  %ex_dep = phi i64 [ 0, %ab_eq_except ], [ %nex_dep, %ab_ex_push2 ], [ %ex_dep, %ab_ex_let2 ]
  %ex_ck = load i32, ptr %ex_cur, align 4
  %ex_is_e = icmp eq i32 %ex_ck, 37
  br i1 %ex_is_e, label %ab_ex_push, label %ab_ex_chk_id
ab_ex_push:
  %ex_fits = icmp slt i64 %ex_dep, 16
  br i1 %ex_fits, label %ab_ex_push2, label %fail
ab_ex_push2:
  %ex_cp_p = getelementptr inbounds [16 x ptr], ptr %ex_chain, i64 0, i64 %ex_dep
  store ptr %ex_cur, ptr %ex_cp_p, align 8
  %p_ex_bn = getelementptr inbounds %AstNode, ptr %ex_cur, i32 0, i32 5
  %ex_base_n = load ptr, ptr %p_ex_bn, align 8
  %ex_bn_nn = icmp ne ptr %ex_base_n, null
  %nex_dep = add i64 %ex_dep, 1
  br i1 %ex_bn_nn, label %ab_ex_unw, label %fail
ab_ex_chk_id:
  %exb_id = icmp eq i32 %ex_ck, 4
  br i1 %exb_id, label %ab_ex2, label %fail
ab_ex2:
  %p_exbs = getelementptr inbounds %AstNode, ptr %ex_cur, i32 0, i32 1
  %exbs0 = load i32, ptr %p_exbs, align 4
  %ex_dum = alloca i32, align 4
  store i32 0, ptr %ex_dum, align 4
  %exbs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %exbs0, ptr %ex_dum)
  %ex_same = icmp eq i32 %exbs, %vs
  br i1 %ex_same, label %ab_ex3, label %ab_ex_let
ab_ex_let:
  %ex_li = call i32 @gm_find_local_idx(ptr %ctx, i32 %exbs)
  %ex_hli = icmp sge i32 %ex_li, 0
  br i1 %ex_hli, label %ab_ex_let2, label %fail
ab_ex_let2:
  %ex_li64 = sext i32 %ex_li to i64
  %ex_lp = getelementptr inbounds [32 x ptr], ptr @g_gpu_loc_op_ptr, i64 0, i64 %ex_li64
  %ex_let_n = load ptr, ptr %ex_lp, align 8
  %ex_lnn = icmp ne ptr %ex_let_n, null
  br i1 %ex_lnn, label %ab_ex_unw, label %fail
ab_ex3:
  ; Save nxt_regs, initialize all slots of `vs` from cur_regs
  %ex_save = alloca [128 x i64], align 8
  %p_exnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %exnv = load i32, ptr %p_exnv, align 4
  %exnv64 = sext i32 %exnv to i64
  br label %ex_init_l
ex_init_l:
  %exi = phi i64 [ 0, %ab_ex3 ], [ %nexi, %ex_init_n ]
  %exd = icmp sge i64 %exi, %exnv64
  br i1 %exd, label %ex_chain_init, label %ex_init_s
ex_init_s:
  %exnp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %exi
  %exov = load i64, ptr %exnp, align 8
  %exsp = getelementptr inbounds [128 x i64], ptr %ex_save, i64 0, i64 %exi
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
ex_chain_init:
  %ex_ch0 = sub i64 %ex_dep, 1
  br label %ex_chain_l
ex_chain_l:
  %ech_i = phi i64 [ %ex_ch0, %ex_chain_init ], [ %nech_i, %ex_chain_next ]
  %ech_d = icmp slt i64 %ech_i, 0
  br i1 %ech_d, label %ex_run, label %ex_specs
ex_chain_next:
  %nech_i = sub i64 %ech_i, 1
  br label %ex_chain_l
ex_specs:
  %ech_p = getelementptr inbounds [16 x ptr], ptr %ex_chain, i64 0, i64 %ech_i
  %cur_exn = load ptr, ptr %ech_p, align 8
  %p_exsi = getelementptr inbounds %AstNode, ptr %cur_exn, i32 0, i32 8
  %exsi = load ptr, ptr %p_exsi, align 8
  %p_exsc = getelementptr inbounds %AstNode, ptr %cur_exn, i32 0, i32 9
  %exsc = load i64, ptr %p_exsc, align 8
  br label %exs_l
exs_l:
  %esi = phi i64 [ 0, %ex_specs ], [ %nesi, %exs_ok ], [ %nesi_f, %exs_fn_done ]
  %esd = icmp sge i64 %esi, %exsc
  br i1 %esd, label %ex_chain_next, label %exs_step
exs_step:
  %essp = getelementptr inbounds ptr, ptr %exsi, i64 %esi
  %spn = load ptr, ptr %essp, align 8
  %p_sppi = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 8
  %sppi = load ptr, ptr %p_sppi, align 8
  %p_sppc = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 9
  %sppc = load i64, ptr %p_sppc, align 8
  %pc_is1 = icmp eq i64 %sppc, 1
  br i1 %pc_is1, label %exs_s2, label %exs_chk_p2
exs_chk_p2:
  ; Support 2-level path ![idx].fld = val on function-of-records
  %pc_is2 = icmp eq i64 %sppc, 2
  br i1 %pc_is2, label %exs_p2_chk, label %fail
exs_p2_chk:
  %p2_n0 = load ptr, ptr %sppi, align 8
  %p2_n1p = getelementptr inbounds ptr, ptr %sppi, i64 1
  %p2_n1 = load ptr, ptr %p2_n1p, align 8
  %p2_n1k = load i32, ptr %p2_n1, align 4
  %p2_f1 = icmp eq i32 %p2_n1k, 32
  %p2_f2 = icmp eq i32 %p2_n1k, 3
  %p2_isf = or i1 %p2_f1, %p2_f2
  br i1 %p2_isf, label %exs_p2_go, label %exs_p2_2d
exs_p2_2d:
  ; 2D function EXCEPT ![i][j] = val
  %r_2di = call i64 @gm_emit_i32(ptr %ctx, ptr %p2_n0, i32 0)
  %ok_2di = icmp sge i64 %r_2di, 0
  br i1 %ok_2di, label %exs_p2_2d2, label %fail
exs_p2_2d2:
  %r_2dj = call i64 @gm_emit_i32(ptr %ctx, ptr %p2_n1, i32 0)
  %ok_2dj = icmp sge i64 %r_2dj, 0
  br i1 %ok_2dj, label %exs_p2_2dl, label %fail
exs_p2_2dl:
  %d2i = phi i64 [ 0, %exs_p2_2d2 ], [ %nd2i, %exs_p2_2dn ]
  %d2d = icmp sge i64 %d2i, %exnv64
  br i1 %d2d, label %exs_fn_done, label %exs_p2_2ds
exs_p2_2ds:
  %d2_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %d2i
  %d2_vs = load i32, ptr %d2_vp, align 4
  %d2_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %d2i
  %d2_fs = load i32, ptr %d2_fp, align 4
  %d2_lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %d2i
  %d2_lv = load i64, ptr %d2_lp, align 8
  %d2_m1 = icmp eq i32 %d2_vs, %vs
  %d2_m2 = icmp slt i32 %d2_fs, 0
  %d2_m3 = icmp sgt i64 %d2_lv, 0
  %d2_m12 = and i1 %d2_m1, %d2_m2
  %d2_m = and i1 %d2_m12, %d2_m3
  br i1 %d2_m, label %exs_p2_2du, label %exs_p2_2dn
exs_p2_2du:
  %d2_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %d2i
  %d2_old = load i64, ptr %d2_nrp, align 8
  %p_at_d2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 %d2_old, ptr %p_at_d2, align 8
  %p_spv_d2 = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 5
  %spv_d2 = load ptr, ptr %p_spv_d2, align 8
  %r_d2_nv = call i64 @gm_emit_i32(ptr %ctx, ptr %spv_d2, i32 0)
  store i64 -1, ptr %p_at_d2, align 8
  %ok_d2nv = icmp sge i64 %r_d2_nv, 0
  br i1 %ok_d2nv, label %exs_p2_2dsel, label %fail
exs_p2_2dsel:
  %d2_neg = sub i32 0, %d2_fs
  %d2_fl32 = sub i32 %d2_neg, 1
  %d2_fl = sext i32 %d2_fl32 to i64
  %d2_k1 = sdiv i64 %d2_fl, %d2_lv
  %d2_k2 = srem i64 %d2_fl, %d2_lv
  %d2_1lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %d2i
  %d2_1lo = load i64, ptr %d2_1lp, align 8
  %d2_2lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %d2i
  %d2_2lo = load i64, ptr %d2_2lp, align 8
  %d2_v1 = add i64 %d2_1lo, %d2_k1
  %d2_v2 = add i64 %d2_2lo, %d2_k2
  %r_d2v1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %d2_v1)
  %r_d2v2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %d2_v2)
  %r_d2h1 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_2di, i64 %r_d2v1, ptr @.g_t_i32)
  %r_d2h2 = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_2dj, i64 %r_d2v2, ptr @.g_t_i32)
  %r_d2hit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_d2h1, i64 %r_d2h2, ptr @.g_t_i1)
  %r_d2sel = call i64 @gm_emit_select(ptr %ctx, i64 %r_d2hit, i64 %r_d2_nv, i64 %d2_old, ptr @.g_t_i32)
  store i64 %r_d2sel, ptr %d2_nrp, align 8
  br label %exs_p2_2dn
exs_p2_2dn:
  %nd2i = add i64 %d2i, 1
  br label %exs_p2_2dl
exs_p2_go:
  %p_p2fs = getelementptr inbounds %AstNode, ptr %p2_n1, i32 0, i32 1
  %p2_fsym = load i32, ptr %p_p2fs, align 4
  %r_p2idx = call i64 @gm_emit_i32(ptr %ctx, ptr %p2_n0, i32 0)
  %ok_p2idx = icmp sge i64 %r_p2idx, 0
  br i1 %ok_p2idx, label %exs_p2_loop, label %fail
exs_p2_loop:
  %p2i = phi i64 [ 0, %exs_p2_go ], [ %np2i, %exs_p2_next ]
  %p2d = icmp sge i64 %p2i, %exnv64
  br i1 %p2d, label %exs_fn_done, label %exs_p2_step
exs_p2_step:
  %p2_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %p2i
  %p2_vs = load i32, ptr %p2_vp, align 4
  %p2_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %p2i
  %p2_rs = load i32, ptr %p2_rp, align 4
  %p2_m1 = icmp eq i32 %p2_vs, %vs
  %p2_m2 = icmp eq i32 %p2_rs, %p2_fsym
  %p2_m = and i1 %p2_m1, %p2_m2
  br i1 %p2_m, label %exs_p2_upd, label %exs_p2_next
exs_p2_upd:
  %p2_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %p2i
  %p2_old = load i64, ptr %p2_nrp, align 8
  %p_at_p2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 %p2_old, ptr %p_at_p2, align 8
  %p_spv_p2 = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 5
  %spv_p2 = load ptr, ptr %p_spv_p2, align 8
  %r_p2_nv = call i64 @gm_emit_i32(ptr %ctx, ptr %spv_p2, i32 0)
  store i64 -1, ptr %p_at_p2, align 8
  %ok_p2nv = icmp sge i64 %r_p2_nv, 0
  br i1 %ok_p2nv, label %exs_p2_sel, label %fail
exs_p2_sel:
  %p2_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %p2i
  %p2_fs = load i32, ptr %p2_fp, align 4
  %p2_neg = sub i32 0, %p2_fs
  %p2_fl32 = sub i32 %p2_neg, 1
  %p2_fl = sext i32 %p2_fl32 to i64
  %p2_d2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %p2i
  %p2_d2 = load i64, ptr %p2_d2p, align 8
  %p2_k = sdiv i64 %p2_fl, %p2_d2
  %p2_d1p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %p2i
  %p2_d1 = load i64, ptr %p2_d1p, align 8
  %p2_dv = add i64 %p2_d1, %p2_k
  %r_p2dv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %p2_dv)
  %r_p2hit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_p2idx, i64 %r_p2dv, ptr @.g_t_i32)
  %r_p2sel = call i64 @gm_emit_select(ptr %ctx, i64 %r_p2hit, i64 %r_p2_nv, i64 %p2_old, ptr @.g_t_i32)
  store i64 %r_p2sel, ptr %p2_nrp, align 8
  br label %exs_p2_next
exs_p2_next:
  %np2i = add i64 %p2i, 1
  br label %exs_p2_loop
exs_s2:
  %pn0 = load ptr, ptr %sppi, align 8
  %pn0_k = load i32, ptr %pn0, align 4
  %pn0_is_fld1 = icmp eq i32 %pn0_k, 32
  %pn0_is_fld2 = icmp eq i32 %pn0_k, 3
  %pn0_is_fld = or i1 %pn0_is_fld1, %pn0_is_fld2
  br i1 %pn0_is_fld, label %exs_rec_fld, label %exs_fn_idx
exs_rec_fld:
  %p_fsym_e = getelementptr inbounds %AstNode, ptr %pn0, i32 0, i32 1
  %fsym_e = load i32, ptr %p_fsym_e, align 4
  %eslot = call i32 @gm_find_slot(ptr %ctx, i32 %vs, i32 %fsym_e)
  %esok = icmp sge i32 %eslot, 0
  br i1 %esok, label %exs_rec_chk_rf, label %fail
exs_rec_chk_rf:
  %esl64_c = sext i32 %eslot to i64
  %es_rfp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %esl64_c
  %es_rfv = load i32, ptr %es_rfp, align 4
  %es_is_rf = icmp slt i32 %es_rfv, 0
  br i1 %es_is_rf, label %exs_rf_at, label %exs_s3
exs_rf_at:
  ; [r EXCEPT !.fld = [@ EXCEPT ![i] = val, ...]]
  %p_rfa_v = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 5
  %rfa_v = load ptr, ptr %p_rfa_v, align 8
  %rfa_vk = load i32, ptr %rfa_v, align 4
  %rfa_is_ex = icmp eq i32 %rfa_vk, 37
  br i1 %rfa_is_ex, label %exs_rf_at2, label %fail
exs_rf_at2:
  %p_rfa_c0 = getelementptr inbounds %AstNode, ptr %rfa_v, i32 0, i32 5
  %rfa_c0 = load ptr, ptr %p_rfa_c0, align 8
  %rfa_c0k = load i32, ptr %rfa_c0, align 4
  %rfa_is_at = icmp eq i32 %rfa_c0k, 6
  br i1 %rfa_is_at, label %exs_rf_at3, label %fail
exs_rf_at3:
  %p_rfa_si = getelementptr inbounds %AstNode, ptr %rfa_v, i32 0, i32 8
  %rfa_si = load ptr, ptr %p_rfa_si, align 8
  %p_rfa_sc = getelementptr inbounds %AstNode, ptr %rfa_v, i32 0, i32 9
  %rfa_sc = load i64, ptr %p_rfa_sc, align 8
  br label %exs_rfa_ol
exs_rfa_ol:
  %rfaj = phi i64 [ 0, %exs_rf_at3 ], [ %nrfaj, %exs_rfa_on ]
  %rfad = icmp sge i64 %rfaj, %rfa_sc
  br i1 %rfad, label %exs_fn_done, label %exs_rfa_os
exs_rfa_os:
  %rfa_sp = getelementptr inbounds ptr, ptr %rfa_si, i64 %rfaj
  %rfa_sn = load ptr, ptr %rfa_sp, align 8
  %p_rfa_pc = getelementptr inbounds %AstNode, ptr %rfa_sn, i32 0, i32 9
  %rfa_pc = load i64, ptr %p_rfa_pc, align 8
  %rfa_p1 = icmp eq i64 %rfa_pc, 1
  br i1 %rfa_p1, label %exs_rfa_os2, label %fail
exs_rfa_os2:
  %p_rfa_pi = getelementptr inbounds %AstNode, ptr %rfa_sn, i32 0, i32 8
  %rfa_pi = load ptr, ptr %p_rfa_pi, align 8
  %rfa_idxn = load ptr, ptr %rfa_pi, align 8
  %r_rfa_idx = call i64 @gm_emit_i32(ptr %ctx, ptr %rfa_idxn, i32 0)
  %rfa_iok = icmp sge i64 %r_rfa_idx, 0
  br i1 %rfa_iok, label %exs_rfa_il, label %fail
exs_rfa_il:
  %rfak = phi i64 [ 0, %exs_rfa_os2 ], [ %nrfak, %exs_rfa_in ]
  %rfakd = icmp sge i64 %rfak, %exnv64
  br i1 %rfakd, label %exs_rfa_on, label %exs_rfa_is
exs_rfa_is:
  %rfa_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %rfak
  %rfa_vs = load i32, ptr %rfa_vp, align 4
  %rfa_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %rfak
  %rfa_fs = load i32, ptr %rfa_fp, align 4
  %rfa_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %rfak
  %rfa_rs = load i32, ptr %rfa_rp, align 4
  %rfa_m1 = icmp eq i32 %rfa_vs, %vs
  %rfa_m2 = icmp eq i32 %rfa_fs, %fsym_e
  %rfa_m3 = icmp slt i32 %rfa_rs, 0
  %rfa_m12 = and i1 %rfa_m1, %rfa_m2
  %rfa_m = and i1 %rfa_m12, %rfa_m3
  br i1 %rfa_m, label %exs_rfa_upd, label %exs_rfa_in
exs_rfa_upd:
  %rfa_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %rfak
  %rfa_old = load i64, ptr %rfa_nrp, align 8
  %p_at_rfa = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 %rfa_old, ptr %p_at_rfa, align 8
  %p_rfa_nv = getelementptr inbounds %AstNode, ptr %rfa_sn, i32 0, i32 5
  %rfa_nv_n = load ptr, ptr %p_rfa_nv, align 8
  %r_rfa_nv = call i64 @gm_emit_i32(ptr %ctx, ptr %rfa_nv_n, i32 0)
  store i64 -1, ptr %p_at_rfa, align 8
  %rfa_nvok = icmp sge i64 %r_rfa_nv, 0
  br i1 %rfa_nvok, label %exs_rfa_sel, label %fail
exs_rfa_sel:
  %rfa_neg = sub i32 0, %rfa_rs
  %rfa_k32 = sub i32 %rfa_neg, 1
  %rfa_k64 = sext i32 %rfa_k32 to i64
  %rfa_dlp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %rfak
  %rfa_dlo = load i64, ptr %rfa_dlp, align 8
  %rfa_dv = add i64 %rfa_dlo, %rfa_k64
  %r_rfa_dv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %rfa_dv)
  %r_rfa_hit = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_eq, i64 %r_rfa_idx, i64 %r_rfa_dv, ptr @.g_t_i32)
  %r_rfa_sel = call i64 @gm_emit_select(ptr %ctx, i64 %r_rfa_hit, i64 %r_rfa_nv, i64 %rfa_old, ptr @.g_t_i32)
  store i64 %r_rfa_sel, ptr %rfa_nrp, align 8
  br label %exs_rfa_in
exs_rfa_in:
  %nrfak = add i64 %rfak, 1
  br label %exs_rfa_il
exs_rfa_on:
  %nrfaj = add i64 %rfaj, 1
  br label %exs_rfa_ol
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
  %ef_m2a = icmp slt i32 %ef_fs2, 0
  %ef_m2b = icmp sgt i32 %ef_fs2, -100
  %ef_m2 = and i1 %ef_m2a, %ef_m2b
  %ef_m = and i1 %ef_m1, %ef_m2
  br i1 %ef_m, label %exs_fn_upd, label %exs_fn_next
exs_fn_upd:
  %ef_nrp2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %efi
  %ef_old = load i64, ptr %ef_nrp2, align 8
  %p_at_ef = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 27
  store i64 %ef_old, ptr %p_at_ef, align 8
  %p_spv_f = getelementptr inbounds %AstNode, ptr %spn, i32 0, i32 5
  %spv_f = load ptr, ptr %p_spv_f, align 8
  %ef_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %efi
  %ef_isv = load i32, ptr %ef_isp, align 4
  %ef_isset = icmp ne i32 %ef_isv, 0
  br i1 %ef_isset, label %exs_fn_ev_set, label %exs_fn_ev_sc
exs_fn_ev_set:
  %efi32 = trunc i64 %efi to i32
  %old_at_sl = load i32, ptr @g_gpu_at_set_slot, align 4
  store i32 %efi32, ptr @g_gpu_at_set_slot, align 4
  %r_ef_nv_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %spv_f, i32 0, i32 %efi32)
  store i32 %old_at_sl, ptr @g_gpu_at_set_slot, align 4
  %ef_sok = icmp sge i64 %r_ef_nv_s, 0
  br i1 %ef_sok, label %exs_fn_ev_join, label %exs_fn_ev_sc
exs_fn_ev_sc:
  %ef_rfp2 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %efi
  %ef_rfs2 = load i32, ptr %ef_rfp2, align 4
  %ef_spvk = load i32, ptr %spv_f, align 4
  %ef_fr1 = icmp sgt i32 %ef_rfs2, 0
  %ef_fr2 = icmp eq i32 %ef_spvk, 30
  %ef_isfr = and i1 %ef_fr1, %ef_fr2
  br i1 %ef_isfr, label %exs_fn_ev_frec, label %exs_fn_ev_chk_frex
exs_fn_ev_chk_frex:
  ; [f EXCEPT ![i] = [@ EXCEPT !.f1 = e1, !.f2 = e2, ...]] on function-of-records
  %ef_fr3 = icmp eq i32 %ef_spvk, 37
  %ef_isfrex = and i1 %ef_fr1, %ef_fr3
  br i1 %ef_isfrex, label %exs_fn_ev_frex, label %exs_fn_ev_sc_plain
exs_fn_ev_frex:
  %p_efx_c0 = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 5
  %efx_c0 = load ptr, ptr %p_efx_c0, align 8
  %efx_c0k = load i32, ptr %efx_c0, align 4
  %efx_at = icmp eq i32 %efx_c0k, 6
  br i1 %efx_at, label %exs_fn_ev_frex2, label %fail
exs_fn_ev_frex2:
  %p_efx_si = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 8
  %efx_si = load ptr, ptr %p_efx_si, align 8
  %p_efx_sc = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 9
  %efx_sc = load i64, ptr %p_efx_sc, align 8
  br label %exs_fx_fl
exs_fx_fl:
  %exfxj = phi i64 [ 0, %exs_fn_ev_frex2 ], [ %nexfxj, %exs_fx_fn ]
  %exfxd = icmp sge i64 %exfxj, %efx_sc
  br i1 %exfxd, label %exs_fx_keep, label %exs_fx_fs
exs_fx_fs:
  %exfx_sp = getelementptr inbounds ptr, ptr %efx_si, i64 %exfxj
  %exfx_sn = load ptr, ptr %exfx_sp, align 8
  %p_exfx_pc = getelementptr inbounds %AstNode, ptr %exfx_sn, i32 0, i32 9
  %exfx_pc = load i64, ptr %p_exfx_pc, align 8
  %exfx_p1 = icmp eq i64 %exfx_pc, 1
  br i1 %exfx_p1, label %exs_fx_fs2, label %exs_fx_fn
exs_fx_fs2:
  %p_exfx_pi = getelementptr inbounds %AstNode, ptr %exfx_sn, i32 0, i32 8
  %exfx_pi = load ptr, ptr %p_exfx_pi, align 8
  %exfx_p0 = load ptr, ptr %exfx_pi, align 8
  %p_exfx_sym = getelementptr inbounds %AstNode, ptr %exfx_p0, i32 0, i32 1
  %exfx_sym = load i32, ptr %p_exfx_sym, align 4
  %exfx_hit = icmp eq i32 %exfx_sym, %ef_rfs2
  br i1 %exfx_hit, label %exs_fx_ev, label %exs_fx_fn
exs_fx_fn:
  %nexfxj = add i64 %exfxj, 1
  br label %exs_fx_fl
exs_fx_ev:
  %p_exfx_v = getelementptr inbounds %AstNode, ptr %exfx_sn, i32 0, i32 5
  %exfx_ve = load ptr, ptr %p_exfx_v, align 8
  %r_ef_nv_fx = call i64 @gm_emit_i32(ptr %ctx, ptr %exfx_ve, i32 0)
  br label %exs_fn_ev_join
exs_fx_keep:
  br label %exs_fn_ev_join
exs_fn_ev_frec:
  %p_efr_fi2 = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 8
  %efr_fi2 = load ptr, ptr %p_efr_fi2, align 8
  %p_efr_fc2 = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 9
  %efr_fc2 = load i64, ptr %p_efr_fc2, align 8
  br label %exs_fr_fl
exs_fr_fl:
  %exfrj = phi i64 [ 0, %exs_fn_ev_frec ], [ %nexfrj, %exs_fr_fn ]
  %exfrd = icmp sge i64 %exfrj, %efr_fc2
  br i1 %exfrd, label %fail, label %exs_fr_fs
exs_fr_fs:
  %exfr_ep = getelementptr inbounds ptr, ptr %efr_fi2, i64 %exfrj
  %exfr_en = load ptr, ptr %exfr_ep, align 8
  %exfr_sp = getelementptr inbounds %AstNode, ptr %exfr_en, i32 0, i32 1
  %exfr_sym = load i32, ptr %exfr_sp, align 4
  %exfr_hit = icmp eq i32 %exfr_sym, %ef_rfs2
  br i1 %exfr_hit, label %exs_fr_ev, label %exs_fr_fn
exs_fr_fn:
  %nexfrj = add i64 %exfrj, 1
  br label %exs_fr_fl
exs_fr_ev:
  %exfr_vp = getelementptr inbounds %AstNode, ptr %exfr_en, i32 0, i32 5
  %exfr_ve = load ptr, ptr %exfr_vp, align 8
  %r_ef_nv_fr = call i64 @gm_emit_i32(ptr %ctx, ptr %exfr_ve, i32 0)
  br label %exs_fn_ev_join
exs_fn_ev_sc_plain:
  %spvf_k2d = load i32, ptr %spv_f, align 4
  %spvf_is_fd = icmp eq i32 %spvf_k2d, 34
  br i1 %spvf_is_fd, label %exs_fn_ev_2drow, label %exs_fn_ev_chk_tup
exs_fn_ev_chk_tup:
  %spvf_is_tp = icmp eq i32 %spvf_k2d, 26
  br i1 %spvf_is_tp, label %exs_fn_ev_2dtup, label %exs_fn_ev_sc_i
exs_fn_ev_2dtup:
  %ef_d2p_t = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %efi
  %ef_d2v_t = load i64, ptr %ef_d2p_t, align 8
  %ef_has_2dt = icmp sgt i64 %ef_d2v_t, 0
  br i1 %ef_has_2dt, label %exs_fn_ev_2dtup2, label %exs_fn_ev_sc_i
exs_fn_ev_2dtup2:
  %ef_tneg = sub i32 0, %ef_fs2
  %ef_tfl32 = sub i32 %ef_tneg, 1
  %ef_tfl = sext i32 %ef_tfl32 to i64
  %ef_tk2 = srem i64 %ef_tfl, %ef_d2v_t
  %ef_tpc = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 9
  %ef_tc = load i64, ptr %ef_tpc, align 8
  %ef_tok = icmp slt i64 %ef_tk2, %ef_tc
  br i1 %ef_tok, label %exs_fn_ev_2dtup3, label %fail
exs_fn_ev_2dtup3:
  %ef_tpi = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 8
  %ef_ti = load ptr, ptr %ef_tpi, align 8
  %ef_tep = getelementptr inbounds ptr, ptr %ef_ti, i64 %ef_tk2
  %ef_ten = load ptr, ptr %ef_tep, align 8
  %ef_rb64 = sub i64 %efi, %ef_tk2
  %ef_rb32 = trunc i64 %ef_rb64 to i32
  store i32 %ef_rb32, ptr @g_gpu_at_row_base, align 4
  %r_ef_nv_2dt = call i64 @gm_emit_i32(ptr %ctx, ptr %ef_ten, i32 0)
  store i32 -1, ptr @g_gpu_at_row_base, align 4
  br label %exs_fn_ev_join
exs_fn_ev_2drow:
  %ef_d2p_r = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %efi
  %ef_d2v_r = load i64, ptr %ef_d2p_r, align 8
  %ef_has_2d = icmp sgt i64 %ef_d2v_r, 0
  br i1 %ef_has_2d, label %exs_fn_ev_2drow2, label %exs_fn_ev_sc_i
exs_fn_ev_2drow2:
  %ef_rneg = sub i32 0, %ef_fs2
  %ef_rfl32 = sub i32 %ef_rneg, 1
  %ef_rfl = sext i32 %ef_rfl32 to i64
  %ef_rk2 = srem i64 %ef_rfl, %ef_d2v_r
  %ef_2lop = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %efi
  %ef_2lo = load i64, ptr %ef_2lop, align 8
  %ef_rv2 = add i64 %ef_2lo, %ef_rk2
  %p_rbi = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 8
  %rbi = load ptr, ptr %p_rbi, align 8
  %rb0 = load ptr, ptr %rbi, align 8
  %p_rbs = getelementptr inbounds %AstNode, ptr %rb0, i32 0, i32 1
  %rbs = load i32, ptr %p_rbs, align 4
  %p_rbd = getelementptr inbounds %AstNode, ptr %spv_f, i32 0, i32 5
  %rbd = load ptr, ptr %p_rbd, align 8
  %p_rnl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %rnl = load i32, ptr %p_rnl, align 4
  %rnl_ok = icmp slt i32 %rnl, 32
  br i1 %rnl_ok, label %exs_fn_ev_2drow3, label %fail
exs_fn_ev_2drow3:
  %r_ef_k2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ef_rv2)
  %rnl64 = sext i32 %rnl to i64
  %rnl1 = add i32 %rnl, 1
  %r_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %rnl64
  %r_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %rnl64
  store i32 %rbs, ptr %r_lsp, align 4
  store i64 %r_ef_k2, ptr %r_lrp, align 8
  store i32 %rnl1, ptr %p_rnl, align 4
  %r_ef_nv_2d = call i64 @gm_emit_i32(ptr %ctx, ptr %rbd, i32 0)
  store i32 %rnl, ptr %p_rnl, align 4
  br label %exs_fn_ev_join
exs_fn_ev_sc_i:
  %r_ef_nv_i = call i64 @gm_emit_i32(ptr %ctx, ptr %spv_f, i32 0)
  br label %exs_fn_ev_join
exs_fn_ev_join:
  %r_ef_nv = phi i64 [ %r_ef_nv_s, %exs_fn_ev_set ], [ %r_ef_nv_i, %exs_fn_ev_sc_i ], [ %r_ef_nv_2d, %exs_fn_ev_2drow3 ], [ %r_ef_nv_2dt, %exs_fn_ev_2dtup3 ], [ %r_ef_nv_fr, %exs_fr_ev ], [ %r_ef_nv_fx, %exs_fx_ev ], [ %ef_old, %exs_fx_keep ]
  store i64 -1, ptr %p_at_ef, align 8
  %ok_efnv = icmp sge i64 %r_ef_nv, 0
  br i1 %ok_efnv, label %exs_fn_sel, label %fail
exs_fn_sel:
  %ef_neg2 = sub i32 0, %ef_fs2
  %ef_k32 = sub i32 %ef_neg2, 1
  %ef_k64_0 = sext i32 %ef_k32 to i64
  %ef_rfp3 = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %efi
  %ef_rfs3 = load i32, ptr %ef_rfp3, align 4
  %ef_d2p3_c = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %efi
  %ef_d2v3_c = load i64, ptr %ef_d2p3_c, align 8
  %ef_dlop2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 42, i64 %efi
  %ef_dlo2_0 = load i64, ptr %ef_dlop2, align 8
  %ef_has_rf3a = icmp ne i32 %ef_rfs3, 0
  %ef_has_rf3b = icmp sgt i64 %ef_d2v3_c, 0
  %ef_has_rf3 = or i1 %ef_has_rf3a, %ef_has_rf3b
  br i1 %ef_has_rf3, label %exs_fn_sel_fr, label %exs_fn_sel_1d
exs_fn_sel_fr:
  %ef_k64_fr = sdiv i64 %ef_k64_0, %ef_d2v3_c
  %ef_d1p3 = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %efi
  %ef_d1v3 = load i64, ptr %ef_d1p3, align 8
  br label %exs_fn_sel_1d
exs_fn_sel_1d:
  %ef_k64 = phi i64 [ %ef_k64_0, %exs_fn_sel ], [ %ef_k64_fr, %exs_fn_sel_fr ]
  %ef_dlo2 = phi i64 [ %ef_dlo2_0, %exs_fn_sel ], [ %ef_d1v3, %exs_fn_sel_fr ]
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
  %es_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %esl64
  %es_isv = load i32, ptr %es_isp, align 4
  %es_isset = icmp ne i32 %es_isv, 0
  br i1 %es_isset, label %exs_s3_set, label %exs_s3_sc
exs_s3_set:
  %es_old_at = load i32, ptr @g_gpu_at_set_slot, align 4
  store i32 %eslot, ptr @g_gpu_at_set_slot, align 4
  %r_nv_es = call i64 @gm_emit_set_mask(ptr %ctx, ptr %spv, i32 0, i32 %eslot)
  store i32 %es_old_at, ptr @g_gpu_at_set_slot, align 4
  br label %exs_s3_j
exs_s3_sc:
  %r_nv_ei = call i64 @gm_emit_i32(ptr %ctx, ptr %spv, i32 0)
  br label %exs_s3_j
exs_s3_j:
  %r_nv_e = phi i64 [ %r_nv_es, %exs_s3_set ], [ %r_nv_ei, %exs_s3_sc ]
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
  %ers = getelementptr inbounds [128 x i64], ptr %ex_save, i64 0, i64 %erj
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
  ; Handle multi-slot variable stutter/copy assignment: f' = f (or f' = g), or f' = IF c THEN T ELSE E
  %rhs_id_k = load i32, ptr %brn, align 4
  %rhs_is_id = icmp eq i32 %rhs_id_k, 4
  br i1 %rhs_is_id, label %ab_eq_copy, label %ab_eq_chk_if
ab_eq_chk_if:
  %rhs_is_if = icmp eq i32 %rhs_id_k, 14
  br i1 %rhs_is_if, label %ab_eq_ms_if, label %as_guard
ab_eq_ms_if:
  %p_ms_ic = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 5
  %ms_ic = load ptr, ptr %p_ms_ic, align 8
  %p_ms_it = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %ms_it = load ptr, ptr %p_ms_it, align 8
  %p_ms_ie = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 7
  %ms_ie = load ptr, ptr %p_ms_ie, align 8
  %r_ms_cnd = call i64 @gm_emit_i1(ptr %ctx, ptr %ms_ic, i32 0)
  %ok_ms_c = icmp sge i64 %r_ms_cnd, 0
  br i1 %ok_ms_c, label %ab_eq_ms_if2, label %fail
ab_eq_ms_if2:
  %eq_t_node = alloca %AstNode, align 8
  %eq_e_node = alloca %AstNode, align 8
  call ptr @rt_memcpy(ptr %eq_t_node, ptr %node, i64 64)
  call ptr @rt_memcpy(ptr %eq_e_node, ptr %node, i64 64)
  %p_et_r = getelementptr inbounds %AstNode, ptr %eq_t_node, i32 0, i32 6
  store ptr %ms_it, ptr %p_et_r, align 8
  %p_ee_r = getelementptr inbounds %AstNode, ptr %eq_e_node, i32 0, i32 6
  store ptr %ms_ie, ptr %p_ee_r, align 8
  %r_ms_res = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ms_res)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_ms_cnd)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  %r_ms_t = call i64 @gm_emit_action_one(ptr %ctx, ptr %eq_t_node, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_ms_t = icmp sge i64 %r_ms_t, 0
  br i1 %ok_ms_t, label %ab_eq_ms_el, label %fail
ab_eq_ms_el:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ms_t)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  %r_ms_e = call i64 @gm_emit_action_one(ptr %ctx, ptr %eq_e_node, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  %ok_ms_e = icmp sge i64 %r_ms_e, 0
  br i1 %ok_ms_e, label %ab_eq_ms_end, label %fail
ab_eq_ms_end:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ms_e)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  ret i64 %r_ms_res
ab_eq_copy:
  %p_rhs_s = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %rhs_s = load i32, ptr %p_rhs_s, align 4
  %cp_save = alloca [128 x i64], align 8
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
  %cp_sp = getelementptr inbounds [128 x i64], ptr %cp_save, i64 0, i64 %cpi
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
  %cprs = getelementptr inbounds [128 x i64], ptr %cp_save, i64 0, i64 %cprj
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
  %cpgs = getelementptr inbounds [128 x i64], ptr %cp_save, i64 0, i64 %cpgj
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
  %eq_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %vi64
  %eq_isv = load i32, ptr %eq_isp, align 4
  %eq_isset = icmp ne i32 %eq_isv, 0
  br i1 %eq_isset, label %ab_eq_do_set, label %ab_eq_do_i32
ab_eq_do_set:
  %r_rhs_s = call i64 @gm_emit_set_mask(ptr %ctx, ptr %brn, i32 0, i32 %vidx)
  br label %ab_eq_chk_rhs
ab_eq_do_i32:
  %r_rhs_i = call i64 @gm_emit_i32(ptr %ctx, ptr %brn, i32 0)
  br label %ab_eq_chk_rhs
ab_eq_chk_rhs:
  %r_rhs = phi i64 [ %r_rhs_s, %ab_eq_do_set ], [ %r_rhs_i, %ab_eq_do_i32 ]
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
  %ivs0 = load i32, ptr %p_ivs, align 4
  %in_dum = alloca i32, align 4
  store i32 0, ptr %in_dum, align 4
  %ivs = call i32 @gm_resolve_var_alias(ptr %ctx, i32 %ivs0, ptr %in_dum)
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
  br i1 %has_rssf, label %ab_in_run_rs, label %ab_in_plain
ab_in_chk_rs:
  %rs_da = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %brn, i32 0)
  %has_rsda = icmp ne ptr %rs_da, null
  br i1 %has_rsda, label %ab_in_run_rs, label %ab_in_chk_fset
ab_in_chk_fset:
  %fsk_in = load i32, ptr %brn, align 4
  %is_fset_in = icmp eq i32 %fsk_in, 35
  br i1 %is_fset_in, label %ab_in_fset, label %ab_in_chk_tupset
ab_in_chk_tupset:
  %ab_ts = call ptr @gm_resolve_tup_set(ptr %ctx, ptr %brn, i32 0)
  %ab_hts = icmp ne ptr %ab_ts, null
  br i1 %ab_hts, label %ab_in_tupset, label %ab_in_plain
ab_in_tupset:
  %p_atsi = getelementptr inbounds %AstNode, ptr %ab_ts, i32 0, i32 8
  %atsi = load ptr, ptr %p_atsi, align 8
  %p_atsc = getelementptr inbounds %AstNode, ptr %ab_ts, i32 0, i32 9
  %atsc = load i64, ptr %p_atsc, align 8
  %ats_save = alloca [128 x i64], align 8
  %p_atsnv = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 4
  %atsnv = load i32, ptr %p_atsnv, align 4
  %atsnv64 = sext i32 %atsnv to i64
  %p_ats_nr0 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  call ptr @rt_memcpy(ptr %ats_save, ptr %p_ats_nr0, i64 1024)
  br label %ab_ts_ol
ab_ts_ol:
  %ats_i = phi i64 [ 0, %ab_in_tupset ], [ %nats_i, %ab_ts_on ]
  %ats_g = phi i64 [ %gen_in, %ab_in_tupset ], [ %ats_g2, %ab_ts_on ]
  %ats_od = icmp sge i64 %ats_i, %atsc
  br i1 %ats_od, label %ab_ts_done, label %ab_ts_os
ab_ts_os:
  %ats_ep = getelementptr inbounds ptr, ptr %atsi, i64 %ats_i
  %ats_tn = load ptr, ptr %ats_ep, align 8
  %p_atsti = getelementptr inbounds %AstNode, ptr %ats_tn, i32 0, i32 8
  %atsti = load ptr, ptr %p_atsti, align 8
  %p_atstc = getelementptr inbounds %AstNode, ptr %ats_tn, i32 0, i32 9
  %atstc = load i64, ptr %p_atstc, align 8
  br label %ab_ts_il
ab_ts_il:
  %ats_j = phi i64 [ 0, %ab_ts_os ], [ %nats_j, %ab_ts_in ]
  %ats_id = icmp sge i64 %ats_j, %atsnv64
  br i1 %ats_id, label %ab_ts_run, label %ab_ts_is
ab_ts_is:
  %ats_vp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25, i64 %ats_j
  %ats_vs = load i32, ptr %ats_vp, align 4
  %ats_fp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26, i64 %ats_j
  %ats_fs = load i32, ptr %ats_fp, align 4
  %ats_m1 = icmp eq i32 %ats_vs, %ivs
  %ats_m2 = icmp slt i32 %ats_fs, 0
  %ats_m = and i1 %ats_m1, %ats_m2
  br i1 %ats_m, label %ab_ts_ev, label %ab_ts_in
ab_ts_ev:
  %ats_neg = sub i32 0, %ats_fs
  %ats_k32 = sub i32 %ats_neg, 1
  %ats_k64 = sext i32 %ats_k32 to i64
  %ats_inb = icmp slt i64 %ats_k64, %atstc
  br i1 %ats_inb, label %ab_ts_ev2, label %ab_ts_fail
ab_ts_ev2:
  %ats_tep = getelementptr inbounds ptr, ptr %atsti, i64 %ats_k64
  %ats_ten = load ptr, ptr %ats_tep, align 8
  %r_ats_v = call i64 @gm_emit_i32(ptr %ctx, ptr %ats_ten, i32 0)
  %ats_vok = icmp sge i64 %r_ats_v, 0
  br i1 %ats_vok, label %ab_ts_st, label %ab_ts_fail
ab_ts_st:
  %ats_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ats_j
  store i64 %r_ats_v, ptr %ats_nrp, align 8
  br label %ab_ts_in
ab_ts_in:
  %nats_j = add i64 %ats_j, 1
  br label %ab_ts_il
ab_ts_run:
  %ats_g2 = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %ats_g)
  %ats_gok = icmp sge i64 %ats_g2, 0
  br i1 %ats_gok, label %ab_ts_on, label %ab_ts_fail
ab_ts_on:
  %nats_i = add i64 %ats_i, 1
  br label %ab_ts_ol
ab_ts_done:
  call ptr @rt_memcpy(ptr %p_ats_nr0, ptr %ats_save, i64 1024)
  ret i64 %ats_g
ab_ts_fail:
  call ptr @rt_memcpy(ptr %p_ats_nr0, ptr %ats_save, i64 1024)
  br label %fail
ab_in_fset:
  %p_fsc_in = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 6
  %fsc_in = load ptr, ptr %p_fsc_in, align 8
  ; Check for f \in [D -> [f1: S1, ...]] (function-of-records)
  %fsc_rs = call ptr @gm_resolve_rec_set(ptr %ctx, ptr %fsc_in, i32 0)
  %fsc_hrs = icmp ne ptr %fsc_rs, null
  br i1 %fsc_hrs, label %ab_in_fset_frec, label %ab_in_fset_chk_cr
ab_in_fset_frec:
  %r_fsl_fr = call i64 @gm_emit_frec_in_loops(ptr %ctx, i32 %ivs, ptr %fsc_rs, i64 0, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_fsl_fr
ab_in_fset_chk_cr:
  ; Check for f \in [D -> A \X B] (2D function-of-tuples)
  %fsc_ink = load i32, ptr %fsc_in, align 4
  %fsc_in_bin = icmp eq i32 %fsc_ink, 11
  br i1 %fsc_in_bin, label %ab_in_fset_cr, label %ab_in_fset_chk_un
ab_in_fset_cr:
  %fsc_cr_bop = getelementptr inbounds %AstNode, ptr %fsc_in, i32 0, i32 1
  %fsc_cr_bo = load i32, ptr %fsc_cr_bop, align 4
  %fsc_is_cr = icmp eq i32 %fsc_cr_bo, 24
  br i1 %fsc_is_cr, label %ab_in_fset_cr2, label %ab_in_fset_col
ab_in_fset_cr2:
  %fsc_cr_ap = getelementptr inbounds %AstNode, ptr %fsc_in, i32 0, i32 5
  %fsc_cr_a = load ptr, ptr %fsc_cr_ap, align 8
  %fsc_cr_bp = getelementptr inbounds %AstNode, ptr %fsc_in, i32 0, i32 6
  %fsc_cr_b = load ptr, ptr %fsc_cr_bp, align 8
  %fsc_lo1_p = alloca i64, align 8
  %fsc_hi1_p = alloca i64, align 8
  %fsc_lo2_p = alloca i64, align 8
  %fsc_hi2_p = alloca i64, align 8
  %fsc_ok1 = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc_cr_a, ptr %fsc_lo1_p, ptr %fsc_hi1_p, i32 0)
  %fsc_ok2 = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc_cr_b, ptr %fsc_lo2_p, ptr %fsc_hi2_p, i32 0)
  %fsc_ok12 = and i32 %fsc_ok1, %fsc_ok2
  %fsc_okb = icmp ne i32 %fsc_ok12, 0
  br i1 %fsc_okb, label %ab_in_fset_cr3, label %fail
ab_in_fset_cr3:
  %fsc_lo1 = load i64, ptr %fsc_lo1_p, align 8
  %fsc_hi1 = load i64, ptr %fsc_hi1_p, align 8
  %fsc_lo2 = load i64, ptr %fsc_lo2_p, align 8
  %fsc_hi2 = load i64, ptr %fsc_hi2_p, align 8
  %r_fsc_lo1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fsc_lo1)
  %r_fsc_hi1 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fsc_hi1)
  %r_fsc_lo2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fsc_lo2)
  %r_fsc_hi2 = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fsc_hi2)
  %r_fsl_cr = call i64 @gm_emit_func_in_cross2(ptr %ctx, i32 %ivs, i64 0, i64 %r_fsc_lo1, i64 %r_fsc_hi1, i64 %r_fsc_lo2, i64 %r_fsc_hi2, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_fsl_cr
ab_in_fset_chk_un:
  ; Check for f \in [D -> SUBSET S]: each slot loops 0 .. (1 << |S|) - 1
  %fsc_in_un = icmp eq i32 %fsc_ink, 10
  br i1 %fsc_in_un, label %ab_in_fset_sub, label %ab_in_fset_col
ab_in_fset_sub:
  %fsc_uop = getelementptr inbounds %AstNode, ptr %fsc_in, i32 0, i32 1
  %fsc_uo = load i32, ptr %fsc_uop, align 4
  %fsc_iss = icmp eq i32 %fsc_uo, 3
  br i1 %fsc_iss, label %ab_in_fset_sub2, label %ab_in_fset_col
ab_in_fset_sub2:
  %fsc_sc0p = getelementptr inbounds %AstNode, ptr %fsc_in, i32 0, i32 5
  %fsc_sc0 = load ptr, ptr %fsc_sc0p, align 8
  %fs_sub_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %fs_sub_cp, align 4
  %fs_sub_tk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %fs_sub_tk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fsc_sc0, i32 128, i32 0)
  %fs_scnt32 = load i32, ptr %fs_sub_cp, align 4
  %fs_scnt = sext i32 %fs_scnt32 to i64
  %fs_s1 = icmp sge i64 %fs_scnt, 1
  %fs_s2 = icmp sle i64 %fs_scnt, 8
  %fs_sok = and i1 %fs_s1, %fs_s2
  br i1 %fs_sok, label %ab_in_fset_sub3, label %fail
ab_in_fset_sub3:
  %fs_pow = shl i64 1, %fs_scnt
  %fs_shi = sub i64 %fs_pow, 1
  %r_fs_slo = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_fs_shi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fs_shi)
  %r_fsl_sub = call i64 @gm_emit_func_in_loops(ptr %ctx, i32 %ivs, i64 0, i64 %r_fs_slo, i64 %r_fs_shi, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_fsl_sub
ab_in_fset_col:
  ; Collect exact finite codomain elements into scratch slot 128 to handle non-contiguous enum sets (e.g. {"NO", "YES"})
  %fs_cp32 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %fs_cp32, align 4
  %fs_tk32 = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %fs_tk32, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %fsc_in, i32 128, i32 0)
  %fs_cnt32 = load i32, ptr %fs_cp32, align 4
  %fs_cnt = sext i32 %fs_cnt32 to i64
  %fs_has_el = icmp sgt i64 %fs_cnt, 0
  br i1 %fs_has_el, label %ab_in_fset_chk, label %ab_in_fset_dom
ab_in_fset_chk:
  %fs_e0p = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 2048
  %fs_e0 = load i64, ptr %fs_e0p, align 8
  %fs_lasti = add i64 2048, %fs_cnt
  %fs_lasti1 = sub i64 %fs_lasti, 1
  %fs_elp = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %fs_lasti1
  %fs_el = load i64, ptr %fs_elp, align 8
  %fs_sp0 = sub i64 %fs_el, %fs_e0
  %fs_sp = add i64 %fs_sp0, 1
  %fs_contig = icmp eq i64 %fs_sp, %fs_cnt
  br i1 %fs_contig, label %ab_in_fset_cgo, label %ab_in_fset_nc
ab_in_fset_cgo:
  %r_fs_clo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fs_e0)
  %r_fs_chi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fs_el)
  %r_fsl_c = call i64 @gm_emit_func_in_loops(ptr %ctx, i32 %ivs, i64 0, i64 %r_fs_clo, i64 %r_fs_chi, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_fsl_c
ab_in_fset_nc:
  ; Copy elems to stack (scratch slot 32 may be reused in recursive calls)
  %fs_vals = alloca [16 x i64], align 8
  %fs_cbytes = shl i64 %fs_cnt, 3
  call ptr @rt_memcpy(ptr %fs_vals, ptr %fs_e0p, i64 %fs_cbytes)
  %r_fsl_nc = call i64 @gm_emit_func_in_set(ptr %ctx, i32 %ivs, i64 0, ptr %fs_vals, i64 %fs_cnt, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_fsl_nc
ab_in_fset_dom:
  %fs_rlo_p = alloca i64, align 8
  %fs_rhi_p = alloca i64, align 8
  %fs_rok = call i32 @gm_resolve_dom(ptr %ctx, ptr %fsc_in, ptr %fs_rlo_p, ptr %fs_rhi_p, i32 0)
  %fs_rb = icmp ne i32 %fs_rok, 0
  br i1 %fs_rb, label %ab_in_fset_go, label %ab_in_plain
ab_in_fset_go:
  %fs_rlo = load i64, ptr %fs_rlo_p, align 8
  %fs_rhi = load i64, ptr %fs_rhi_p, align 8
  %r_fs_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fs_rlo)
  %r_fs_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %fs_rhi)
  %r_fsl = call i64 @gm_emit_func_in_loops(ptr %ctx, i32 %ivs, i64 0, i64 %r_fs_lo, i64 %r_fs_hi, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_fsl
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
  ; Check v \in SUBSET S (or v' \in SUBSET S) for set-valued state variable
  %ivi64_s = sext i32 %ividx to i64
  %iv_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %ivi64_s
  %iv_isv = load i32, ptr %iv_isp, align 4
  %iv_isset = icmp ne i32 %iv_isv, 0
  %brn_k_in = load i32, ptr %brn, align 4
  %brn_un_in = icmp eq i32 %brn_k_in, 10
  %try_sub_in = and i1 %iv_isset, %brn_un_in
  br i1 %try_sub_in, label %ab_in_sub_chk, label %ab_in_chk_sos
ab_in_chk_sos:
  br i1 %iv_isset, label %ab_in_sos_lu, label %ab_in_chk_dom
ab_in_sos_lu:
  %ab_sos = call ptr @gm_resolve_const_sos(ptr %ctx, ptr %brn)
  %ab_hsos = icmp ne ptr %ab_sos, null
  br i1 %ab_hsos, label %ab_in_sos_run, label %ab_in_smsos_lu
ab_in_smsos_lu:
  %ab_sms = call ptr @gm_resolve_set_map_sos(ptr %ctx, ptr %brn, i32 0)
  %ab_hsms = icmp ne ptr %ab_sms, null
  br i1 %ab_hsms, label %ab_in_smsos_run, label %ab_in_chk_dom
ab_in_smsos_run:
  %p_asms_e = getelementptr inbounds %AstNode, ptr %ab_sms, i32 0, i32 5
  %asms_e = load ptr, ptr %p_asms_e, align 8
  %p_asms_bi = getelementptr inbounds %AstNode, ptr %ab_sms, i32 0, i32 8
  %asms_bi = load ptr, ptr %p_asms_bi, align 8
  %asms_b0 = load ptr, ptr %asms_bi, align 8
  %p_asms_vs = getelementptr inbounds %AstNode, ptr %asms_b0, i32 0, i32 1
  %asms_vs = load i32, ptr %p_asms_vs, align 4
  %p_asms_dm = getelementptr inbounds %AstNode, ptr %asms_b0, i32 0, i32 5
  %asms_dm = load ptr, ptr %p_asms_dm, align 8
  %asms_lo_p = alloca i64, align 8
  %asms_hi_p = alloca i64, align 8
  %asms_dok = call i32 @gm_resolve_dom(ptr %ctx, ptr %asms_dm, ptr %asms_lo_p, ptr %asms_hi_p, i32 0)
  %asms_db = icmp ne i32 %asms_dok, 0
  br i1 %asms_db, label %ab_in_smsos_go, label %fail
ab_in_smsos_go:
  %asms_lo = load i64, ptr %asms_lo_p, align 8
  %asms_hi = load i64, ptr %asms_hi_p, align 8
  %p_asms_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  %asms_nl = load i32, ptr %p_asms_nl, align 4
  %asms_nlok = icmp slt i32 %asms_nl, 32
  br i1 %asms_nlok, label %ab_in_smsos_l0, label %fail
ab_in_smsos_l0:
  %asms_nl64 = sext i32 %asms_nl to i64
  %asms_nl1 = add i32 %asms_nl, 1
  %asms_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ivi64_s
  %asms_old = load i64, ptr %asms_nrp, align 8
  br label %ab_in_smsos_l
ab_in_smsos_l:
  %asms_v = phi i64 [ %asms_lo, %ab_in_smsos_l0 ], [ %nasms_v, %ab_in_smsos_n ]
  %asms_g = phi i64 [ %gen_in, %ab_in_smsos_l0 ], [ %asms_g2, %ab_in_smsos_n ]
  %asms_d = icmp sgt i64 %asms_v, %asms_hi
  br i1 %asms_d, label %ab_in_smsos_done, label %ab_in_smsos_s
ab_in_smsos_s:
  %r_asms_ev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %asms_v)
  %asms_lsp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 17, i64 %asms_nl64
  %asms_lrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 18, i64 %asms_nl64
  store i32 %asms_vs, ptr %asms_lsp, align 4
  store i64 %r_asms_ev, ptr %asms_lrp, align 8
  store i32 %asms_nl1, ptr %p_asms_nl, align 4
  %r_asms_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %asms_e, i32 0, i32 %ividx)
  store i32 %asms_nl, ptr %p_asms_nl, align 4
  %asms_mok = icmp sge i64 %r_asms_m, 0
  br i1 %asms_mok, label %ab_in_smsos_s2, label %ab_in_smsos_fail
ab_in_smsos_s2:
  store i64 %r_asms_m, ptr %asms_nrp, align 8
  %asms_g2 = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %asms_g)
  %asms_gok = icmp sge i64 %asms_g2, 0
  br i1 %asms_gok, label %ab_in_smsos_n, label %ab_in_smsos_fail
ab_in_smsos_n:
  %nasms_v = add i64 %asms_v, 1
  br label %ab_in_smsos_l
ab_in_smsos_done:
  store i64 %asms_old, ptr %asms_nrp, align 8
  ret i64 %asms_g
ab_in_smsos_fail:
  store i64 %asms_old, ptr %asms_nrp, align 8
  br label %fail
ab_in_sos_run:
  %p_abs_ei = getelementptr inbounds %AstNode, ptr %ab_sos, i32 0, i32 8
  %abs_ei = load ptr, ptr %p_abs_ei, align 8
  %p_abs_ec = getelementptr inbounds %AstNode, ptr %ab_sos, i32 0, i32 9
  %abs_ec = load i64, ptr %p_abs_ec, align 8
  %abs_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ivi64_s
  %abs_old = load i64, ptr %abs_nrp, align 8
  br label %ab_sos_l
ab_sos_l:
  %absi = phi i64 [ 0, %ab_in_sos_run ], [ %nabsi, %ab_sos_n ]
  %absg = phi i64 [ %gen_in, %ab_in_sos_run ], [ %absg2, %ab_sos_n ]
  %absd = icmp sge i64 %absi, %abs_ec
  br i1 %absd, label %ab_sos_done, label %ab_sos_s
ab_sos_s:
  %abs_ep = getelementptr inbounds ptr, ptr %abs_ei, i64 %absi
  %abs_en = load ptr, ptr %abs_ep, align 8
  %r_abs_m = call i64 @gm_emit_set_mask(ptr %ctx, ptr %abs_en, i32 0, i32 %ividx)
  %abs_mok = icmp sge i64 %r_abs_m, 0
  br i1 %abs_mok, label %ab_sos_go, label %ab_sos_fail
ab_sos_go:
  store i64 %r_abs_m, ptr %abs_nrp, align 8
  %absg2 = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %absg)
  store i64 %abs_old, ptr %abs_nrp, align 8
  %abs_gok = icmp sge i64 %absg2, 0
  br i1 %abs_gok, label %ab_sos_n, label %fail
ab_sos_n:
  %nabsi = add i64 %absi, 1
  br label %ab_sos_l
ab_sos_fail:
  store i64 %abs_old, ptr %abs_nrp, align 8
  br label %fail
ab_sos_done:
  ret i64 %absg
ab_in_sub_chk:
  %p_inuo = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %inuo = load i32, ptr %p_inuo, align 4
  %is_in_sub = icmp eq i32 %inuo, 3
  br i1 %is_in_sub, label %ab_in_sub_emit, label %ab_in_chk_dom
ab_in_sub_emit:
  %iv_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %ivi64_s
  %iv_cnt32 = load i32, ptr %iv_cp, align 4
  %iv_cnt = sext i32 %iv_cnt32 to i64
  %iv_maxm = shl i64 1, %iv_cnt
  %iv_hi = sub i64 %iv_maxm, 1
  %r_sub_lo = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %r_sub_hi = call i64 @gm_emit_const_i32(ptr %ctx, i64 %iv_hi)
  br label %ab_in_emit
ab_in_chk_dom:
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
  br i1 %ir_bin, label %ab_in_dd2, label %ab_in_chk_sm
ab_in_dd2:
  %p_irbo = getelementptr inbounds %AstNode, ptr %brn, i32 0, i32 1
  %irbo = load i32, ptr %p_irbo, align 4
  %is_idd = icmp eq i32 %irbo, 17
  br i1 %is_idd, label %ab_in_loop, label %ab_in_chk_sm
ab_in_chk_sm:
  %ir_is_sm = call i1 @gm_is_set_expr(ptr %ctx, ptr %brn, i32 0)
  br i1 %ir_is_sm, label %ab_in_sm_ref, label %fail
ab_in_sm_ref:
  %ism_ref0 = call i32 @gm_find_set_ref_slot(ptr %ctx, ptr %brn, i32 0)
  %ism_tmp = icmp slt i32 %ism_ref0, 0
  br i1 %ism_tmp, label %ab_in_sm_pop, label %ab_in_sm_m
ab_in_sm_pop:
  %ism_tcp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 128
  store i32 0, ptr %ism_tcp, align 4
  %ism_ttk = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 128
  store i32 0, ptr %ism_ttk, align 4
  call void @gm_collect_const_set_into(ptr %ctx, ptr %brn, i32 128, i32 0)
  br label %ab_in_sm_m
ab_in_sm_m:
  %ism_ref = phi i32 [ %ism_ref0, %ab_in_sm_ref ], [ 128, %ab_in_sm_pop ]
  %r_ismm = call i64 @gm_emit_set_mask(ptr %ctx, ptr %brn, i32 0, i32 %ism_ref)
  %ok_ismm = icmp sge i64 %r_ismm, 0
  br i1 %ok_ismm, label %ab_in_sm_init, label %fail
ab_in_sm_init:
  %ism_r64 = sext i32 %ism_ref to i64
  %ism_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %ism_r64
  %ism_cnt32 = load i32, ptr %ism_cp, align 4
  %ism_cnt = sext i32 %ism_cnt32 to i64
  %ism_base = shl i64 %ism_r64, 4
  %r_ismz = call i64 @gm_emit_const_i32(ptr %ctx, i64 0)
  %ism_vi64 = sext i32 %ividx to i64
  %ism_nrp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %ism_vi64
  br label %ab_in_sm_loop
ab_in_sm_loop:
  %ismi = phi i64 [ 0, %ab_in_sm_init ], [ %nismi, %ab_in_sm_next ]
  %ismg = phi i64 [ %gen_in, %ab_in_sm_init ], [ %r_ismif, %ab_in_sm_next ]
  %ismd = icmp sge i64 %ismi, %ism_cnt
  br i1 %ismd, label %ab_in_sm_done, label %ab_in_sm_step
ab_in_sm_step:
  %ism_idx = add i64 %ism_base, %ismi
  %ism_ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %ism_idx
  %ism_ev = load i64, ptr %ism_ep, align 8
  %r_ismev = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ism_ev)
  %ism_bit = shl i64 1, %ismi
  %r_ismbv = call i64 @gm_emit_const_i32(ptr %ctx, i64 %ism_bit)
  %r_ismand = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_op_and, i64 %r_ismm, i64 %r_ismbv, ptr @.g_t_i32)
  %r_ismin = call i64 @gm_emit_binop(ptr %ctx, ptr @.g_cmp_ne, i64 %r_ismand, i64 %r_ismz, ptr @.g_t_i32)
  %r_ismif = call i64 @gm_new_reg(ptr %ctx)
  call void @gm_put_str(ptr %ctx, ptr @.g_ind)
  call void @gm_put_i64(ptr %ctx, i64 %r_ismif)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if1)
  call void @gm_put_i64(ptr %ctx, i64 %r_ismin)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_if2)
  store i64 %r_ismev, ptr %ism_nrp, align 8
  %r_ismb = call i64 @gm_emit_action_seq(ptr %ctx, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %ismg)
  store i64 -1, ptr %ism_nrp, align 8
  %ok_ismb = icmp sge i64 %r_ismb, 0
  br i1 %ok_ismb, label %ab_in_sm_next, label %fail
ab_in_sm_next:
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %r_ismb)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_el)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd1)
  call void @gm_put_reg(ptr %ctx, i64 %ismg)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_yd2)
  call void @gm_put_str(ptr %ctx, ptr @.g_scf_end)
  %nismi = add i64 %ismi, 1
  br label %ab_in_sm_loop
ab_in_sm_done:
  ret i64 %ismg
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
  %r_lo32 = phi i64 [ %r_islo, %ab_in_sdom ], [ %r_sub_lo, %ab_in_sub_emit ], [ %r_lo32_0, %ab_in_loop ]
  %r_hi32 = phi i64 [ %r_ishi, %ab_in_sdom ], [ %r_sub_hi, %ab_in_sub_emit ], [ %r_hi32_0, %ab_in_loop ]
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
  %u_save = alloca [128 x i64], align 8
  %p_unrs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23
  br label %u_sv_l
u_sv_l:
  %ui = phi i64 [ 0, %a_unchanged ], [ %nui, %u_sv_s ]
  %ud = icmp sge i64 %ui, 128
  br i1 %ud, label %u_do, label %u_sv_s
u_sv_s:
  %us = getelementptr inbounds [32 x i64], ptr %p_unrs, i64 0, i64 %ui
  %uv = load i64, ptr %us, align 8
  %up = getelementptr inbounds [128 x i64], ptr %u_save, i64 0, i64 %ui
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
  %urd = icmp sge i64 %uri, 128
  br i1 %urd, label %u_ret, label %u_rs_s
u_rs_s:
  %urs = getelementptr inbounds [128 x i64], ptr %u_save, i64 0, i64 %uri
  %urv = load i64, ptr %urs, align 8
  %urp = getelementptr inbounds [32 x i64], ptr %p_unrs, i64 0, i64 %uri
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

a_case:
  %p_cs_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cs_it = load ptr, ptr %p_cs_it, align 8
  %p_cs_cn = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cs_cn = load i64, ptr %p_cs_cn, align 8
  %r_cs = call i64 @gm_emit_case_arms(ptr %ctx, ptr %cs_it, i64 0, i64 %cs_cn, ptr %rest, i64 %r_idx, i64 %r_cnt, i32 %is_init, i64 %gen_in)
  ret i64 %r_cs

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
  %r_gd = call i64 @gm_emit_i1(ptr %ctx, ptr %node, i32 %is_init)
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
  store i32 0, ptr @g_gpu_blk_cnt, align 4
  store i32 0, ptr @g_gpu_cur_op_sym, align 4
  store i32 0, ptr @g_gpu_last_nvars, align 4
  store i64 0, ptr @g_gpu_last_bitset_states, align 8
  store i32 0, ptr @g_gpu_last_bs_overflow, align 4
  call ptr @rt_memset(ptr @g_gpu_last_has_rng, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_last_enum_is_model, i8 0, i64 256)
  call ptr @rt_memset(ptr @g_gpu_slot_is_set, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_set_cnt, i8 0, i64 520)
  call ptr @rt_memset(ptr @g_gpu_slot_set_is_enum, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_loc_set_slot, i8 -1, i64 128)
  call ptr @rt_memset(ptr @g_gpu_loc_alias_var, i8 0, i64 128)
  call ptr @rt_memset(ptr @g_gpu_loc_alias_nxt, i8 0, i64 128)
  call ptr @rt_memset(ptr @g_gpu_loc_op_ptr, i8 0, i64 256)
  call ptr @rt_memset(ptr @g_gpu_slot_d2_len, i8 0, i64 1024)
  call ptr @rt_memset(ptr @g_gpu_slot_d2_lo, i8 0, i64 1024)
  call ptr @rt_memset(ptr @g_gpu_slot_d1_lo, i8 0, i64 1024)
  call ptr @rt_memset(ptr @g_gpu_slot_rfld, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_set_tup_k, i8 0, i64 520)
  store i32 0, ptr @g_gpu_rec_tbl_cnt, align 4
  store i32 0, ptr @g_gpu_sym_nsets, align 4
  call ptr @rt_memset(ptr @g_gpu_slot_is_bool, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_is_enum, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_set_tup_is_enum, i8 0, i64 2080)
  call ptr @rt_memset(ptr @g_gpu_cset_is_enum, i8 0, i64 64)
  call ptr @rt_memset(ptr @g_gpu_loc_tup_k, i8 0, i64 128)
  call ptr @rt_memset(ptr @g_gpu_loc_has_const, i8 0, i64 128)
  call ptr @rt_memset(ptr @g_gpu_loc_set_rem, i8 -1, i64 128)
  store i32 0, ptr @g_gpu_call_depth, align 4
  call ptr @rt_memset(ptr @g_gpu_slot_dyn, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_has_c, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_cmin, i8 0, i64 1024)
  call ptr @rt_memset(ptr @g_gpu_slot_cmax, i8 0, i64 1024)
  call ptr @rt_memset(ptr @g_gpu_slot_has_subset, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_gbad, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_ghas, i8 0, i64 512)
  call ptr @rt_memset(ptr @g_gpu_slot_gmin, i8 0, i64 1024)
  call ptr @rt_memset(ptr @g_gpu_slot_gmax, i8 0, i64 1024)
  store i32 0, ptr @g_gpu_bnd_cnt, align 4
  store i32 0, ptr @g_gpu_scan_pass, align 4
  store i32 -1, ptr @g_gpu_at_set_slot, align 4
  store i32 -1, ptr @g_gpu_at_row_base, align 4
  store i32 0, ptr @g_gpu_intern_hi, align 4
  store i32 0, ptr @g_gpu_enum_lo_next, align 4
  store i32 32, ptr @g_gpu_enum_hi_next, align 4
  store i32 0, ptr @g_gpu_has_packed_tup, align 4
  store i32 -1, ptr @g_gpu_pk_tup_set_slot, align 4
  store i32 0, ptr @g_gpu_use_hash, align 4
  store i32 0, ptr @g_gpu_hash_export, align 4
  store i32 0, ptr @g_gpu_for_res_sp, align 4
  store ptr %mod, ptr @g_gpu_root_mod, align 8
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
  %nv_ok2 = icmp sle i32 %nv, 128
  %nv_ok = and i1 %nv_ok1, %nv_ok2
  br i1 %nv_ok, label %check_features, label %ret_fail_nvars

ret_fail_nvars:
  store ptr @.gm_r_nvars, ptr @g_gpu_fail_reason, align 8
  br label %ret_fail

check_features:
  ; SYMMETRY is parsed after constants/csets are folded (resolve_init_next); unsupported forms fail there
  br label %init_ctx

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
  br i1 %cs_b, label %fold_cs_store, label %fold_c_elem
fold_c_elem:
  ; Model-value (CONSTANT K = k), string (CONSTANT K = "k"), or boolean cfg constants
  ; Standalone model values get enum IDs 32..63 so they never collide with small integer ranges 0..31!
  %fe_rk = load i32, ptr %crhs, align 4
  %fe_is_mv4 = icmp eq i32 %fe_rk, 4
  %fe_is_mv7 = icmp eq i32 %fe_rk, 7
  %fe_is_mv = or i1 %fe_is_mv4, %fe_is_mv7
  %fe_hi_v = zext i1 %fe_is_mv to i32
  store i32 %fe_hi_v, ptr @g_gpu_intern_hi, align 4
  %fe_ok = call i32 @gm_fold_elem(ptr %ctx, ptr %crhs, ptr %cval_p)
  store i32 0, ptr @g_gpu_intern_hi, align 4
  %fe_b = icmp ne i32 %fe_ok, 0
  br i1 %fe_b, label %fold_c_store, label %fold_c_fail
fold_c_fail:
  ; Skip complex cfg constant sets (e.g. set-of-sets) in flat table; Init/Next/Inv will validate actual uses
  br label %fold_c_ok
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
  %cs_de = load i32, ptr @g_gpu_last_dom_is_enum, align 4
  %cs_ep = getelementptr inbounds [16 x i32], ptr @g_gpu_cset_is_enum, i64 0, i64 %ncs64
  store i32 %cs_de, ptr %cs_ep, align 4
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
  ; Parse SYMMETRY operator if configured (Permutations(S1) [\cup Permutations(S2)], |S| <= 4)
  %p_sym2 = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 14
  %sym_f2 = load i32, ptr %p_sym2, align 4
  %has_sym2 = icmp ne i32 %sym_f2, 0
  br i1 %has_sym2, label %parse_sym, label %resolve_init_next2
parse_sym:
  %sym_op = call ptr @module_find_op(ptr %mod, i32 %sym_f2)
  %sym_hop = icmp ne ptr %sym_op, null
  br i1 %sym_hop, label %parse_sym2, label %ret_fail_feat
parse_sym2:
  %p_sym_ob = getelementptr inbounds %AstNode, ptr %sym_op, i32 0, i32 5
  %sym_ob = load ptr, ptr %p_sym_ob, align 8
  %sym_rc = call i32 @gm_parse_sym_expr(ptr %ctx, ptr %sym_ob, i32 0)
  %sym_ok = icmp eq i32 %sym_rc, 0
  br i1 %sym_ok, label %resolve_init_next2, label %ret_fail_feat
resolve_init_next2:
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
  %sl_rc = call i32 @gm_init_slots(ptr %ctx, ptr %init_node, ptr %next_node)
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
  %tok_s = call i32 @intern_str(ptr @.g_typeok_s, i64 6)
  %tok_op = call ptr @module_find_op(ptr %mod, i32 %tok_s)
  %tok_h = icmp ne ptr %tok_op, null
  br i1 %tok_h, label %scan_tok, label %chk_tinv
scan_tok:
  %tok_bp = getelementptr inbounds %AstNode, ptr %tok_op, i32 0, i32 5
  %tok_b = load ptr, ptr %tok_bp, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %tok_b, i32 0)
  br label %chk_tinv
chk_tinv:
  %tinv_s = call i32 @intern_str(ptr @.g_typeinv_s, i64 13)
  %tinv_op = call ptr @module_find_op(ptr %mod, i32 %tinv_s)
  %tinv_h = icmp ne ptr %tinv_op, null
  br i1 %tinv_h, label %scan_tinv, label %chk_tinv2
scan_tinv:
  %tinv_bp = getelementptr inbounds %AstNode, ptr %tinv_op, i32 0, i32 5
  %tinv_b = load ptr, ptr %tinv_bp, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %tinv_b, i32 0)
  br label %chk_tinv2
chk_tinv2:
  %tinv2_s = call i32 @intern_str(ptr @.g_typeinv2_s, i64 7)
  %tinv2_op = call ptr @module_find_op(ptr %mod, i32 %tinv2_s)
  %tinv2_h = icmp ne ptr %tinv2_op, null
  br i1 %tinv2_h, label %scan_tinv2, label %scan_mops_pre
scan_tinv2:
  %tinv2_bp = getelementptr inbounds %AstNode, ptr %tinv2_op, i32 0, i32 5
  %tinv2_b = load ptr, ptr %tinv2_bp, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %tinv2_b, i32 0)
  br label %scan_mops_pre
scan_mops_pre:
  %p_mops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %mops = load ptr, ptr %p_mops, align 8
  %p_nmops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %nmops = load i64, ptr %p_nmops, align 8
  br label %mops_loop
mops_loop:
  %mi = phi i64 [ 0, %scan_mops_pre ], [ %nmi, %mops_next ]
  %md = icmp sge i64 %mi, %nmops
  br i1 %md, label %scan_inv_ub, label %mops_step
mops_step:
  %ms = getelementptr inbounds ptr, ptr %mops, i64 %mi
  %mop = load ptr, ptr %ms, align 8
  %p_mocnt = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 9
  %mocnt = load i64, ptr %p_mocnt, align 8
  %mo_zero = icmp eq i64 %mocnt, 0
  br i1 %mo_zero, label %mops_scan, label %mops_next
mops_scan:
  %p_mob = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 5
  %mob = load ptr, ptr %p_mob, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %mob, i32 0)
  br label %mops_next
mops_next:
  %nmi = add i64 %mi, 1
  br label %mops_loop

scan_inv_ub:
  ; Infer tight upper bounds from .cfg INVARIANTs (v <= C -> 0..C+1, v < C -> 0..C) for still-unbounded slots
  br label %siu_loop
siu_loop:
  %siui = phi i64 [ 0, %scan_inv_ub ], [ %nsiui, %siu_step ]
  %siud = icmp sge i64 %siui, %ninvs
  br i1 %siud, label %compute_bitset, label %siu_step
siu_step:
  %siup = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 24, i64 %siui
  %siub = load ptr, ptr %siup, align 8
  call void @gm_scan_inv_bounds(ptr %ctx, ptr %siub, i32 0)
  %nsiui = add i64 %siui, 1
  br label %siu_loop

compute_bitset:
  %nv64 = sext i32 %snv to i64
  ; Apply sound constant-only scalar ranges (unchanged Init x = 0 -> span 1, constant-only enums -> exact span)
  br label %co_loop
co_loop:
  %coi = phi i64 [ 0, %compute_bitset ], [ %ncoi, %co_next ]
  %cod = icmp sge i64 %coi, %nv64
  br i1 %cod, label %co_done, label %co_step
co_step:
  %co_hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %coi
  %co_hv = load i32, ptr %co_hp, align 4
  %co_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %coi
  %co_is = load i32, ptr %co_isp, align 4
  %co_dp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_dyn, i64 0, i64 %coi
  %co_dv = load i32, ptr %co_dp, align 4
  %co_hcp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_c, i64 0, i64 %coi
  %co_hc = load i32, ptr %co_hcp, align 4
  %co_has_r = icmp ne i32 %co_hv, 0
  %co_ok2 = icmp eq i32 %co_is, 0
  %co_ok3 = icmp eq i32 %co_dv, 0
  %co_ok4 = icmp ne i32 %co_hc, 0
  %co_allow = or i1 %co_has_r, %co_ok3
  %co_a = and i1 %co_ok2, %co_ok4
  %co_ok = and i1 %co_a, %co_allow
  br i1 %co_ok, label %co_set, label %co_next
co_set:
  %co_mnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmin, i64 0, i64 %coi
  %co_mxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmax, i64 0, i64 %coi
  %co_mn = load i64, ptr %co_mnp, align 8
  %co_mx = load i64, ptr %co_mxp, align 8
  %coi32 = trunc i64 %coi to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %coi32, i64 %co_mn, i64 %co_mx)
  br label %co_next
co_next:
  %ncoi = add i64 %coi, 1
  br label %co_loop
co_done:
  ; Sound guard-bounded counter inference (e.g. Init x = 0 /\ Next: x < C /\ x' = x + 1 -> x \in 0..C)
  call void @gm_scan_action_guards(ptr %ctx, ptr %next_node, i32 0)
  br label %gb_loop
gb_loop:
  %gbi = phi i64 [ 0, %co_done ], [ %ngbi, %gb_next ]
  %gbd = icmp sge i64 %gbi, %nv64
  br i1 %gbd, label %gb_done, label %gb_step
gb_step:
  %gb_hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %gbi
  %gb_hv = load i32, ptr %gb_hp, align 4
  %gb_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %gbi
  %gb_is = load i32, ptr %gb_isp, align 4
  %gb_bp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_gbad, i64 0, i64 %gbi
  %gb_bv = load i32, ptr %gb_bp, align 4
  %gb_gp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_ghas, i64 0, i64 %gbi
  %gb_gv = load i32, ptr %gb_gp, align 4
  %gb_hcp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_c, i64 0, i64 %gbi
  %gb_hc = load i32, ptr %gb_hcp, align 4
  %gb_o1 = icmp eq i32 %gb_hv, 0
  %gb_o2 = icmp eq i32 %gb_is, 0
  %gb_o3 = icmp eq i32 %gb_bv, 0
  %gb_o4 = icmp ne i32 %gb_gv, 0
  %gb_o5 = icmp ne i32 %gb_hc, 0
  %gb_a = and i1 %gb_o1, %gb_o2
  %gb_b = and i1 %gb_o3, %gb_o4
  %gb_ab = and i1 %gb_a, %gb_b
  %gb_ok = and i1 %gb_ab, %gb_o5
  br i1 %gb_ok, label %gb_set, label %gb_next
gb_set:
  %gb_cmnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmin, i64 0, i64 %gbi
  %gb_cmxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmax, i64 0, i64 %gbi
  %gb_gmnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_gmin, i64 0, i64 %gbi
  %gb_gmxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_gmax, i64 0, i64 %gbi
  %gb_cmn = load i64, ptr %gb_cmnp, align 8
  %gb_cmx = load i64, ptr %gb_cmxp, align 8
  %gb_gmn = load i64, ptr %gb_gmnp, align 8
  %gb_gmx = load i64, ptr %gb_gmxp, align 8
  %gb_lt = icmp slt i64 %gb_gmn, %gb_cmn
  %gb_gt = icmp sgt i64 %gb_gmx, %gb_cmx
  %gb_lo = select i1 %gb_lt, i64 %gb_gmn, i64 %gb_cmn
  %gb_hi = select i1 %gb_gt, i64 %gb_gmx, i64 %gb_cmx
  %gbi32 = trunc i64 %gbi to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %gbi32, i64 %gb_lo, i64 %gb_hi)
  br label %gb_next
gb_next:
  %ngbi = add i64 %gbi, 1
  br label %gb_loop
gb_done:
  ; Pass 2: propagate inferred scalar ranges to multi-slot functions (e.g. gOf = [i |-> 0], gOf' = [gOf EXCEPT ![i] = nextId])
  call ptr @rt_memset(ptr @g_gpu_slot_dyn, i8 0, i64 128)
  call ptr @rt_memset(ptr @g_gpu_slot_has_c, i8 0, i64 128)
  call ptr @rt_memset(ptr @g_gpu_slot_cmin, i8 0, i64 256)
  call ptr @rt_memset(ptr @g_gpu_slot_cmax, i8 0, i64 256)
  store i32 1, ptr @g_gpu_scan_pass, align 4
  call void @gm_scan_ranges(ptr %ctx, ptr %init_node, i32 0)
  call void @gm_scan_ranges(ptr %ctx, ptr %next_node, i32 0)
  br label %mops2_loop
mops2_loop:
  %m2i = phi i64 [ 0, %gb_done ], [ %nm2i, %mops2_next ]
  %m2d = icmp sge i64 %m2i, %nmops
  br i1 %m2d, label %invs2_init, label %mops2_step
mops2_step:
  %m2s = getelementptr inbounds ptr, ptr %mops, i64 %m2i
  %m2op = load ptr, ptr %m2s, align 8
  %p_m2ocnt = getelementptr inbounds %AstNode, ptr %m2op, i32 0, i32 9
  %m2ocnt = load i64, ptr %p_m2ocnt, align 8
  %m2o_zero = icmp eq i64 %m2ocnt, 0
  br i1 %m2o_zero, label %mops2_scan, label %mops2_next
mops2_scan:
  %p_m2ob = getelementptr inbounds %AstNode, ptr %m2op, i32 0, i32 5
  %m2ob = load ptr, ptr %p_m2ob, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %m2ob, i32 0)
  br label %mops2_next
mops2_next:
  %nm2i = add i64 %m2i, 1
  br label %mops2_loop
invs2_init:
  ; Also scan configured INVARIANT bodies (including those imported via unnamed INSTANCE)
  br label %invs2_loop
invs2_loop:
  %i2i = phi i64 [ 0, %invs2_init ], [ %ni2i, %invs2_next ]
  %i2d = icmp sge i64 %i2i, %ninvs
  br i1 %i2d, label %co2_loop, label %invs2_step
invs2_step:
  %i2_np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 24, i64 %i2i
  %i2_nd = load ptr, ptr %i2_np, align 8
  call void @gm_scan_ranges(ptr %ctx, ptr %i2_nd, i32 0)
  br label %invs2_next
invs2_next:
  %ni2i = add i64 %i2i, 1
  br label %invs2_loop
co2_loop:
  %co2i = phi i64 [ 0, %invs2_loop ], [ %nco2i, %co2_next ]
  %co2d = icmp sge i64 %co2i, %nv64
  br i1 %co2d, label %co2_done, label %co2_step
co2_step:
  %co2_hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %co2i
  %co2_hv = load i32, ptr %co2_hp, align 4
  %co2_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %co2i
  %co2_is = load i32, ptr %co2_isp, align 4
  %co2_dp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_dyn, i64 0, i64 %co2i
  %co2_dv = load i32, ptr %co2_dp, align 4
  %co2_hcp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_has_c, i64 0, i64 %co2i
  %co2_hc = load i32, ptr %co2_hcp, align 4
  %co2_ok1 = icmp eq i32 %co2_hv, 0
  %co2_ok2 = icmp eq i32 %co2_is, 0
  %co2_ok3 = icmp eq i32 %co2_dv, 0
  %co2_ok4 = icmp ne i32 %co2_hc, 0
  %co2_a = and i1 %co2_ok1, %co2_ok2
  %co2_b = and i1 %co2_ok3, %co2_ok4
  %co2_ok = and i1 %co2_a, %co2_b
  br i1 %co2_ok, label %co2_set, label %co2_chk_dyn
co2_chk_dyn:
  %co2_dok = and i1 %co2_a, %co2_ok4
  br i1 %co2_dok, label %co2_dyn_rng, label %co2_next
co2_dyn_rng:
  %co2_dmnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmin, i64 0, i64 %co2i
  %co2_dmxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmax, i64 0, i64 %co2i
  %co2_dmn = load i64, ptr %co2_dmnp, align 8
  %co2_dmx = load i64, ptr %co2_dmxp, align 8
  %co2_lt0 = icmp slt i64 %co2_dmn, 0
  %co2_ge16 = icmp sge i64 %co2_dmx, 16
  %co2_oob = or i1 %co2_lt0, %co2_ge16
  br i1 %co2_oob, label %co2_dyn_set, label %co2_next
co2_dyn_set:
  %co2_lo = select i1 %co2_lt0, i64 %co2_dmn, i64 0
  %co2_hi = select i1 %co2_ge16, i64 %co2_dmx, i64 15
  %co2di32 = trunc i64 %co2i to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %co2di32, i64 %co2_lo, i64 %co2_hi)
  br label %co2_next
co2_set:
  %co2_mnp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmin, i64 0, i64 %co2i
  %co2_mxp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_cmax, i64 0, i64 %co2i
  %co2_mn = load i64, ptr %co2_mnp, align 8
  %co2_mx = load i64, ptr %co2_mxp, align 8
  %co2i32 = trunc i64 %co2i to i32
  call void @gm_update_var_rng(ptr %ctx, i32 %co2i32, i64 %co2_mn, i64 %co2_mx)
  br label %co2_next
co2_next:
  %nco2i = add i64 %co2i, 1
  br label %co2_loop
co2_done:
  store i32 0, ptr @g_gpu_scan_pass, align 4
  ; Apply explicit .cfg SPAN var = lo..hi overrides to matching slots
  call ptr @rt_memset(ptr @g_gpu_slot_cfg_span, i8 0, i64 512)
  %csp_cnt32 = load i32, ptr @g_cfg_span_cnt, align 4
  %csp_cnt = sext i32 %csp_cnt32 to i64
  br label %csp_loop
csp_loop:
  %cspi = phi i64 [ 0, %co2_done ], [ %ncspi, %csp_next ]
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
  %csl_csp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_cfg_span, i64 0, i64 %csli
  store i32 1, ptr %csl_csp, align 4
  br label %csp_sl_next
csp_sl_next:
  %ncsli = add i64 %csli, 1
  br label %csp_sl_loop
csp_next:
  %ncspi = add i64 %cspi, 1
  br label %csp_loop
csp_done:
  ; Pass 3: now that all scalar/function ranges (including .cfg SPAN) are finalized, expand set/tuple literals containing state vars (e.g. {<<s, s>>}, {<<f[s], 1>>}, {s})
  store i32 2, ptr @g_gpu_scan_pass, align 4
  call void @gm_scan_ranges(ptr %ctx, ptr %init_node, i32 0)
  call void @gm_scan_ranges(ptr %ctx, ptr %next_node, i32 0)
  store i32 0, ptr @g_gpu_scan_pass, align 4
  ; Finalize set-valued state variable bitmask spans: 0 .. (1 << set_cnt) - 1
  br label %set_sp_loop
set_sp_loop:
  %ssi = phi i64 [ 0, %csp_done ], [ %nssi, %set_sp_next ]
  %ssd = icmp sge i64 %ssi, %nv64
  br i1 %ssd, label %set_sp_done, label %set_sp_chk
set_sp_chk:
  %ss_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %ssi
  %ss_isv = load i32, ptr %ss_isp, align 4
  %ss_is = icmp ne i32 %ss_isv, 0
  br i1 %ss_is, label %set_sp_do, label %set_sp_next
set_sp_do:
  %ss_cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %ssi
  %ss_cnt0 = load i32, ptr %ss_cp, align 4
  %ss_z = icmp sle i32 %ss_cnt0, 0
  br i1 %ss_z, label %set_sp_def, label %set_sp_rng
set_sp_def:
  %ssi32 = trunc i64 %ssi to i32
  call void @gm_slot_add_elem(i32 %ssi32, i64 0, i32 0)
  br label %set_sp_rng
set_sp_rng:
  ; Respect explicit .cfg SPAN override on set-valued slots when provided
  %ss_csp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_cfg_span, i64 0, i64 %ssi
  %ss_csv = load i32, ptr %ss_csp, align 4
  %ss_has_cfg = icmp ne i32 %ss_csv, 0
  br i1 %ss_has_cfg, label %set_sp_next, label %set_sp_rng2
set_sp_rng2:
  %ss_cnt32 = load i32, ptr %ss_cp, align 4
  %ss_cnt = sext i32 %ss_cnt32 to i64
  %ss_span = shl i64 1, %ss_cnt
  %ss_mp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 19, i64 %ssi
  %ss_sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20, i64 %ssi
  %ss_hp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21, i64 %ssi
  store i64 0, ptr %ss_mp, align 8
  store i64 %ss_span, ptr %ss_sp, align 8
  store i32 1, ptr %ss_hp, align 4
  br label %set_sp_next
set_sp_next:
  %nssi = add i64 %ssi, 1
  br label %set_sp_loop
set_sp_done:
  %p_ml2 = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 14
  %ml2 = load i64, ptr %p_ml2, align 8
  %def_sp0 = add i64 %ml2, 2
  %def_sp_ok = icmp sgt i64 %def_sp0, 16
  %def_sp = select i1 %def_sp_ok, i64 %def_sp0, i64 16
  br label %bs_loop
bs_loop:
  %bi = phi i64 [ 0, %set_sp_done ], [ %nbi, %bs_next ]
  %prod = phi i64 [ 1, %set_sp_done ], [ %nprod, %bs_next ]
  %bs_ovf = phi i1 [ false, %set_sp_done ], [ %nbs_ovf, %bs_next ]
  %has_def = phi i1 [ false, %set_sp_done ], [ %nhas_def, %bs_next ]
  %bdone = icmp sge i64 %bi, %nv64
  br i1 %bdone, label %bs_chk_ovf, label %bs_chk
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
  %nhas_def = phi i1 [ true, %bs_def ], [ %has_def, %bs_use ]
  %m_ovf = mul i64 %prod, %sp_v
  %too_big = icmp sgt i64 %m_ovf, 1073741824
  %nbs_ovf = or i1 %bs_ovf, %too_big
  %nprod = select i1 %bs_ovf, i64 %prod, i64 %m_ovf
  br label %bs_next
bs_next:
  %nbi = add i64 %bi, 1
  br label %bs_loop
bs_chk_ovf:
  ; Always snapshot slot metadata and bitset_states for --gpu-report / --gpu-report=json
  store i32 %snv, ptr @g_gpu_last_nvars, align 4
  store i64 %prod, ptr @g_gpu_last_bitset_states, align 8
  %ovf_i32 = zext i1 %bs_ovf to i32
  store i32 %ovf_i32, ptr @g_gpu_last_bs_overflow, align 4
  %p_sn0_vs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 25
  %p_sn0_fs = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 26
  %p_sn0_sp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 20
  %p_sn0_hr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 21
  call ptr @rt_memcpy(ptr @g_gpu_last_var_sym, ptr %p_sn0_vs, i64 512)
  call ptr @rt_memcpy(ptr @g_gpu_last_fld_sym, ptr %p_sn0_fs, i64 512)
  call ptr @rt_memcpy(ptr @g_gpu_last_span, ptr %p_sn0_sp, i64 1024)
  call ptr @rt_memcpy(ptr @g_gpu_last_has_rng, ptr %p_sn0_hr, i64 512)
  %rk_c = load i32, ptr @g_gpu_rec_tbl_cnt, align 4
  %has_rk0 = icmp sgt i32 %rk_c, 0
  %pt_c = load i32, ptr @g_gpu_has_packed_tup, align 4
  %has_pt = icmp ne i32 %pt_c, 0
  %has_rk = or i1 %has_rk0, %has_pt
  %rk_hash = and i1 %has_rk, %has_def
  %use_h = or i1 %bs_ovf, %rk_hash
  br i1 %use_h, label %chk_hash_fb, label %bs_done
chk_hash_fb:
  ; Switch to dedup=1 GPU CAS hash table (64 MB VRAM); if PROPERTY liveness is active, split 32MB hash + 32MB state export!
  %p_hnp = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %hnp = load i64, ptr %p_hnp, align 8
  %need_he = icmp sgt i64 %hnp, 0
  %he_v = zext i1 %need_he to i32
  store i32 %he_v, ptr @g_gpu_hash_export, align 4
  br label %enable_hash_dedup
enable_hash_dedup:
  store i32 1, ptr @g_gpu_use_hash, align 4
  store i32 0, ptr @g_gpu_last_bs_overflow, align 4
  store i64 16777216, ptr @g_gpu_last_bitset_states, align 8
  br label %bs_done
ret_fail_bitset:
  %bs_p1 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 0, ptr @.gm_d_bs1)
  %bs_p2 = call i64 @gm_sbuf_slots(ptr @g_gpu_fail_buf, i64 %bs_p1, ptr %ctx, i64 %nv64, i64 %def_sp)
  %bs_p3 = call i64 @gm_sbuf_cstr(ptr @g_gpu_fail_buf, i64 %bs_p2, ptr @.gm_d_bs2)
  store ptr @g_gpu_fail_buf, ptr @g_gpu_fail_reason, align 8
  store i32 1, ptr @g_gpu_fail_has_detail, align 4
  %bs_ca = load i32, ptr @g_gpu_collect_all, align 4
  %bs_cab = icmp ne i32 %bs_ca, 0
  br i1 %bs_cab, label %ret_fail_bs_audit, label %ret_fail
ret_fail_bs_audit:
  %bs_bi = call i32 @buf_init(ptr %ctx, i64 16384)
  %bs_bok = icmp eq i32 %bs_bi, 0
  br i1 %bs_bok, label %ret_fail_bs_aud2, label %ret_fail
ret_fail_bs_aud2:
  call void @gm_audit_all(ptr %ctx, ptr %init_node, ptr %next_node, i64 %ninvs)
  call void @buf_free(ptr %ctx)
  br label %ret_fail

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
  %uh_pk = load i32, ptr @g_gpu_use_hash, align 4
  %is_uh_pk = icmp ne i32 %uh_pk, 0
  %not_uh = xor i1 %is_uh_pk, true
  %pk_gt1 = icmp sgt i64 %nv64, 1
  %pk_le32 = icmp sle i64 %pk_sh, 32
  %can_pk0 = and i1 %pk_gt1, %pk_le32
  %can_pk = and i1 %can_pk0, %not_uh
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
  call ptr @rt_memcpy(ptr @g_gpu_last_var_sym, ptr %p_sn_vs, i64 512)
  call ptr @rt_memcpy(ptr @g_gpu_last_fld_sym, ptr %p_sn_fs, i64 512)
  call ptr @rt_memcpy(ptr @g_gpu_last_min, ptr %p_sn_mn, i64 1024)
  call ptr @rt_memcpy(ptr @g_gpu_last_span, ptr %p_sn_sp, i64 1024)
  call ptr @rt_memcpy(ptr @g_gpu_last_shift, ptr %p_sn_sh, i64 1024)
  call ptr @rt_memcpy(ptr @g_gpu_last_mask, ptr %p_sn_mk, i64 1024)
  call ptr @rt_memcpy(ptr @g_gpu_last_dlo, ptr %p_sn_dl, i64 1024)
  %sn_ne = load i32, ptr %p_sn_ne, align 4
  store i32 %sn_ne, ptr @g_gpu_last_nenums, align 4
  call ptr @rt_memcpy(ptr @g_gpu_last_enum_syms, ptr %p_sn_es, i64 256)
  %bip_p31 = add i64 %bip_tot, 31
  %bip_w = lshr i64 %bip_p31, 5
  %words_use0 = select i1 %can_bip, i64 %bip_w, i64 %words
  %he_wu = load i32, ptr @g_gpu_hash_export, align 4
  %is_he_wu = icmp ne i32 %he_wu, 0
  %words_h = select i1 %is_he_wu, i64 50331648, i64 16777216
  %words_use = select i1 %is_uh_pk, i64 %words_h, i64 %words_use0
  store i64 %words_use, ptr %p_vw, align 8
  %meta_nv = select i1 %can_pk, i64 1, i64 %nv64
  ; Tight frontier capacity: clamp(prod, 256, 4194304); for dedup=1 cap at 16M/nvars (<= 64MB/buffer)
  %mf_c1 = icmp sgt i64 %prod, 4194304
  %mf_1 = select i1 %mf_c1, i64 4194304, i64 %prod
  %mf_c2 = icmp slt i64 %mf_1, 256
  %mf_bs = select i1 %mf_c2, i64 256, i64 %mf_1
  %mf_h0 = sdiv i64 33554432, %nv64
  %mf_hc = icmp sgt i64 %mf_h0, 2097152
  %mf_h = select i1 %mf_hc, i64 2097152, i64 %mf_h0
  %mf = select i1 %is_uh_pk, i64 %mf_h, i64 %mf_bs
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
  %meta2_ptr = select i1 %is_uh_pk, ptr @.g_meta2_h, ptr @.g_meta2
  call void @gm_put_str(ptr %ctx, ptr %meta2_ptr)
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
  %vn_is_slen = icmp eq i32 %vn_fs, -100
  br i1 %vn_is_slen, label %vn_seq_len, label %vn_chk_fn2
vn_seq_len:
  call void @gm_put_str(ptr %ctx, ptr @.g_dot_len)
  br label %vn_next
vn_chk_fn2:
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
  %has_inv_nm = icmp sgt i64 %ninvs, 0
  br i1 %has_inv_nm, label %inm_hdr, label %inm_done
inm_hdr:
  call void @gm_put_str(ptr %ctx, ptr @.g_meta8)
  br label %inm_loop
inm_loop:
  %ini = phi i64 [ 0, %inm_hdr ], [ %nini, %inm_next ]
  %ind = icmp sge i64 %ini, %ninvs
  br i1 %ind, label %inm_done, label %inm_step
inm_step:
  %in_gt0 = icmp sgt i64 %ini, 0
  br i1 %in_gt0, label %inm_cma, label %inm_put
inm_cma:
  call void @gm_put_str(ptr %ctx, ptr @.g_cma)
  br label %inm_put
inm_put:
  %in_sp = getelementptr inbounds i32, ptr %invs, i64 %ini
  %in_sym = load i32, ptr %in_sp, align 4
  %in_str = call ptr @intern_get_str(i32 %in_sym, ptr %vn_len_p)
  %in_l = load i64, ptr %vn_len_p, align 8
  call i32 @buf_push_bytes(ptr %ctx, ptr %in_str, i64 %in_l)
  br label %inm_next
inm_next:
  %nini = add i64 %ini, 1
  br label %inm_loop
inm_done:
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
  %ri = phi i64 [ 0, %inm_done ], [ %nri, %rst_step ]
  %rd = icmp sge i64 %ri, 128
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
  ; 6. Emit @edges_kernel when PROPERTY liveness is configured AND dense bitset (dedup=0) is used
  %p_ek_np = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %ek_np = load i64, ptr %p_ek_np, align 8
  %uh_ek = load i32, ptr @g_gpu_use_hash, align 4
  %ek_not_h = icmp eq i32 %uh_ek, 0
  %ek_has_p = icmp sgt i64 %ek_np, 0
  %want_ek = and i1 %ek_has_p, %ek_not_h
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
  %sn_ne2 = load i32, ptr %p_sn_ne, align 4
  store i32 %sn_ne2, ptr @g_gpu_last_nenums, align 4
  call ptr @rt_memcpy(ptr @g_gpu_last_enum_syms, ptr %p_sn_es, i64 256)
  %data = load ptr, ptr %ctx, align 8
  %p_len = getelementptr inbounds %Buf, ptr %ctx, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  call i64 @sys_write(i32 %fd, ptr %data, i64 %len)
  call i32 @sys_close(i32 %fd)
  call void @buf_free(ptr %ctx)
  ret i32 0

fail_free:
  %ff_ca = load i32, ptr @g_gpu_collect_all, align 4
  %ff_cab = icmp ne i32 %ff_ca, 0
  br i1 %ff_cab, label %fail_free_audit, label %fail_free_end
fail_free_audit:
  call void @gm_audit_all(ptr %ctx, ptr %init_node, ptr %next_node, i64 %ninvs)
  br label %fail_free_end
fail_free_end:
  call void @buf_free(ptr %ctx)
  ret i32 -1

ret_fail:
  ret i32 -1
}

; =============================================================================
; Multi-Blocker Audit & Structured Report (--gpu-report / --gpu-report=json)
; =============================================================================
define void @gpu_mlir_set_report_mode(i32 %mode) {
entry:
  store i32 %mode, ptr @g_gpu_collect_all, align 4
  ret void
}

define internal void @gm_audit_reset_ctx(ptr %ctx, i32 %is_init) {
entry:
  store i32 0, ptr @g_gpu_leaf_failed, align 4
  %p_len = getelementptr inbounds %Buf, ptr %ctx, i32 0, i32 1
  store i64 0, ptr %p_len, align 8
  %p_nr = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 3
  store i64 0, ptr %p_nr, align 8
  %p_nl = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 12
  store i32 0, ptr %p_nl, align 4
  %p_em = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 10
  %em_v = select i1 false, i32 0, i32 1
  %is_i = icmp ne i32 %is_init, 0
  %em_use = select i1 %is_i, i32 0, i32 %em_v
  store i32 %em_use, ptr %p_em, align 4
  %cur_v = select i1 %is_i, i64 -1, i64 0
  br label %rl
rl:
  %i = phi i64 [ 0, %entry ], [ %ni, %rs ]
  %d = icmp sge i64 %i, 128
  br i1 %d, label %done, label %rs
rs:
  %cp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 22, i64 %i
  store i64 %cur_v, ptr %cp, align 8
  %np = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 23, i64 %i
  store i64 -1, ptr %np, align 8
  %ni = add i64 %i, 1
  br label %rl
done:
  ret void
}

define internal void @gm_audit_action_tree(ptr %ctx, ptr %node, i32 %is_init, i32 %depth) {
entry:
  %nn = icmp ne ptr %node, null
  %dok = icmp slt i32 %depth, 12
  %go = and i1 %nn, %dok
  br i1 %go, label %chk, label %ret
chk:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_bin
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_id2, label %leaf
do_id2:
  %pcnt = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %z = icmp eq i64 %cnt, 0
  br i1 %z, label %do_id3, label %leaf
do_id3:
  %saved = load i32, ptr @g_gpu_cur_op_sym, align 4
  store i32 %sym, ptr @g_gpu_cur_op_sym, align 4
  %pb = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %bd = load ptr, ptr %pb, align 8
  %nd = add i32 %depth, 1
  call void @gm_audit_action_tree(ptr %ctx, ptr %bd, i32 %is_init, i32 %nd)
  store i32 %saved, ptr @g_gpu_cur_op_sym, align 4
  ret void
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_list
do_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_or = icmp eq i32 %bo, 2
  br i1 %is_or, label %do_bin_rec, label %leaf
do_bin_rec:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %pc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %pc1, align 8
  %ndb = add i32 %depth, 1
  call void @gm_audit_action_tree(ptr %ctx, ptr %c0, i32 %is_init, i32 %ndb)
  call void @gm_audit_action_tree(ptr %ctx, ptr %c1, i32 %is_init, i32 %ndb)
  ret void
chk_list:
  %is_dl = icmp eq i32 %k, 13
  br i1 %is_dl, label %do_list, label %leaf
do_list:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %plcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lcnt = load i64, ptr %plcnt, align 8
  %ndl = add i32 %depth, 1
  br label %dl_l
dl_l:
  %li = phi i64 [ 0, %do_list ], [ %nli, %dl_s ]
  %ld = icmp sge i64 %li, %lcnt
  br i1 %ld, label %ret, label %dl_s
dl_s:
  %lip = getelementptr inbounds ptr, ptr %it, i64 %li
  %lin = load ptr, ptr %lip, align 8
  call void @gm_audit_action_tree(ptr %ctx, ptr %lin, i32 %is_init, i32 %ndl)
  %nli = add i64 %li, 1
  br label %dl_l
leaf:
  call void @gm_audit_reset_ctx(ptr %ctx, i32 %is_init)
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %leaf_call, label %leaf_emit
leaf_call:
  %csaved = load i32, ptr @g_gpu_cur_op_sym, align 4
  %pcs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %pcs, align 4
  store i32 %csym, ptr @g_gpu_cur_op_sym, align 4
  call i64 @gm_emit_action_one(ptr %ctx, ptr %node, ptr null, i64 0, i64 0, i32 %is_init, i64 -11)
  store i32 %csaved, ptr @g_gpu_cur_op_sym, align 4
  ret void
leaf_emit:
  call i64 @gm_emit_action_one(ptr %ctx, ptr %node, ptr null, i64 0, i64 0, i32 %is_init, i64 -11)
  ret void
ret:
  ret void
}

define internal void @gm_audit_bool_tree(ptr %ctx, ptr %node, i32 %depth) {
entry:
  %nn = icmp ne ptr %node, null
  %dok = icmp slt i32 %depth, 12
  %go = and i1 %nn, %dok
  br i1 %go, label %chk, label %ret
chk:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_bin
do_id:
  %ps = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %ps, align 4
  %pmod = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 1
  %mod = load ptr, ptr %pmod, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %hop = icmp ne ptr %op, null
  br i1 %hop, label %do_id2, label %leaf
do_id2:
  %pcnt = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %cnt = load i64, ptr %pcnt, align 8
  %z = icmp eq i64 %cnt, 0
  br i1 %z, label %do_id3, label %leaf
do_id3:
  %saved = load i32, ptr @g_gpu_cur_op_sym, align 4
  store i32 %sym, ptr @g_gpu_cur_op_sym, align 4
  %pb = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %bd = load ptr, ptr %pb, align 8
  %nd = add i32 %depth, 1
  call void @gm_audit_bool_tree(ptr %ctx, ptr %bd, i32 %nd)
  store i32 %saved, ptr @g_gpu_cur_op_sym, align 4
  ret void
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %do_bin, label %chk_list
do_bin:
  %pbo = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bo = load i32, ptr %pbo, align 4
  %is_and = icmp eq i32 %bo, 1
  %is_or = icmp eq i32 %bo, 2
  %is_ao = or i1 %is_and, %is_or
  br i1 %is_ao, label %do_bin_rec, label %leaf
do_bin_rec:
  %pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %pc0, align 8
  %pc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %pc1, align 8
  %ndb = add i32 %depth, 1
  call void @gm_audit_bool_tree(ptr %ctx, ptr %c0, i32 %ndb)
  call void @gm_audit_bool_tree(ptr %ctx, ptr %c1, i32 %ndb)
  ret void
chk_list:
  %is_cl = icmp eq i32 %k, 12
  %is_dl = icmp eq i32 %k, 13
  %is_ls = or i1 %is_cl, %is_dl
  br i1 %is_ls, label %do_list, label %leaf
do_list:
  %pit = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %pit, align 8
  %plcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lcnt = load i64, ptr %plcnt, align 8
  %ndl = add i32 %depth, 1
  br label %dl_l
dl_l:
  %li = phi i64 [ 0, %do_list ], [ %nli, %dl_s ]
  %ld = icmp sge i64 %li, %lcnt
  br i1 %ld, label %ret, label %dl_s
dl_s:
  %lip = getelementptr inbounds ptr, ptr %it, i64 %li
  %lin = load ptr, ptr %lip, align 8
  call void @gm_audit_bool_tree(ptr %ctx, ptr %lin, i32 %ndl)
  %nli = add i64 %li, 1
  br label %dl_l
leaf:
  call void @gm_audit_reset_ctx(ptr %ctx, i32 0)
  call i64 @gm_emit_i1(ptr %ctx, ptr %node, i32 0)
  ret void
ret:
  ret void
}

define internal void @gm_audit_all(ptr %ctx, ptr %init_node, ptr %next_node, i64 %ninvs) {
entry:
  store i32 0, ptr @g_gpu_blk_cnt, align 4
  store i32 1, ptr @g_gpu_in_audit, align 4
  ; Suppress invariant emission during Init/Next audit so Inv blockers are attributed strictly to their INVARIANT op
  %p_hi = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 5
  %saved_hi = load i32, ptr %p_hi, align 4
  store i32 0, ptr %p_hi, align 4
  %p_ni = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 13
  %saved_ni = load i32, ptr %p_ni, align 4
  store i32 0, ptr %p_ni, align 4
  %p_cfg = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 2
  %cfg = load ptr, ptr %p_cfg, align 8
  ; 1. Audit Init
  %p_is = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %isym = load i32, ptr %p_is, align 4
  store i32 %isym, ptr @g_gpu_cur_op_sym, align 4
  call void @gm_audit_action_tree(ptr %ctx, ptr %init_node, i32 1, i32 0)
  ; 2. Audit Next
  %p_ns = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %nsym = load i32, ptr %p_ns, align 4
  store i32 %nsym, ptr @g_gpu_cur_op_sym, align 4
  call void @gm_audit_action_tree(ptr %ctx, ptr %next_node, i32 0, i32 0)
  ; 3. Audit all INVARIANTs
  %p_invs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %invs = load ptr, ptr %p_invs, align 8
  br label %il
il:
  %ii = phi i64 [ 0, %entry ], [ %nii, %is ]
  %id = icmp sge i64 %ii, %ninvs
  br i1 %id, label %done, label %is
is:
  %isp = getelementptr inbounds i32, ptr %invs, i64 %ii
  %is_sym = load i32, ptr %isp, align 4
  store i32 %is_sym, ptr @g_gpu_cur_op_sym, align 4
  %ibp = getelementptr inbounds %GpuCtx, ptr %ctx, i32 0, i32 24, i64 %ii
  %ib = load ptr, ptr %ibp, align 8
  call void @gm_audit_bool_tree(ptr %ctx, ptr %ib, i32 0)
  %nii = add i64 %ii, 1
  br label %il
done:
  store i32 %saved_hi, ptr %p_hi, align 4
  store i32 %saved_ni, ptr %p_ni, align 4
  store i32 0, ptr @g_gpu_in_audit, align 4
  store i32 0, ptr @g_gpu_cur_op_sym, align 4
  ret void
}

define internal void @gm_write_json_cstr(ptr %s) {
entry:
  %nn = icmp ne ptr %s, null
  br i1 %nn, label %l, label %ret
l:
  %i = phi i64 [ 0, %entry ], [ %ni, %n ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %c = load i8, ptr %p, align 1
  %z = icmp eq i8 %c, 0
  br i1 %z, label %ret, label %chk
chk:
  %is_q = icmp eq i8 %c, 34
  br i1 %is_q, label %w_q, label %chk_b
w_q:
  call void @io_write_cstr(i32 1, ptr @.gm_j_esc_q)
  br label %n
chk_b:
  %is_b = icmp eq i8 %c, 92
  br i1 %is_b, label %w_b, label %chk_ctl
w_b:
  call void @io_write_cstr(i32 1, ptr @.gm_j_esc_b)
  br label %n
chk_ctl:
  %is_ctl = icmp ult i8 %c, 32
  %ch = select i1 %is_ctl, i8 32, i8 %c
  call void @io_write_char(i32 1, i8 %ch)
  br label %n
n:
  %ni = add i64 %i, 1
  br label %l
ret:
  ret void
}

define internal void @gm_write_sym_name(i32 %sym) {
entry:
  %ok = icmp sgt i32 %sym, 0
  br i1 %ok, label %do, label %ret
do:
  %lp = alloca i64, align 8
  %s = call ptr @intern_get_str(i32 %sym, ptr %lp)
  %l = load i64, ptr %lp, align 8
  %nn = icmp ne ptr %s, null
  %pos = icmp sgt i64 %l, 0
  %go = and i1 %nn, %pos
  br i1 %go, label %w, label %ret
w:
  call void @io_write_str(i32 1, ptr %s, i64 %l)
  br label %ret
ret:
  ret void
}

define void @gpu_mlir_print_report(i32 %eligible, i32 %as_json) {
entry:
  %j = icmp ne i32 %as_json, 0
  br i1 %j, label %do_json, label %do_plain

do_plain:
  %el = icmp ne i32 %eligible, 0
  br i1 %el, label %pl_ok, label %pl_no
pl_ok:
  call void @io_write_cstr(i32 1, ptr @.gm_p_ok1)
  call void @io_write_cstr(i32 1, ptr @g_gpu_ok_buf)
  call void @io_write_cstr(i32 1, ptr @.gm_p_end)
  ret void
pl_no:
  %rsn = load ptr, ptr @g_gpu_fail_reason, align 8
  call void @io_write_cstr(i32 1, ptr @.gm_p_no1)
  call void @io_write_cstr(i32 1, ptr %rsn)
  call void @io_write_cstr(i32 1, ptr @.gm_p_end)
  %bc = load i32, ptr @g_gpu_blk_cnt, align 4
  %ovf = load i32, ptr @g_gpu_last_bs_overflow, align 4
  %gt1 = icmp sgt i32 %bc, 1
  %has_and_ovf1 = icmp sgt i32 %bc, 0
  %has_and_ovf2 = icmp ne i32 %ovf, 0
  %has_and_ovf = and i1 %has_and_ovf1, %has_and_ovf2
  %show_list = or i1 %gt1, %has_and_ovf
  br i1 %show_list, label %pl_bl_init, label %ret_done
pl_bl_init:
  %bc64 = sext i32 %bc to i64
  br label %pl_bl_l
pl_bl_l:
  %bi = phi i64 [ 0, %pl_bl_init ], [ %nbi, %pl_bl_n ]
  %bd = icmp sge i64 %bi, %bc64
  br i1 %bd, label %ret_done, label %pl_bl_s
pl_bl_s:
  %bnum = add i64 %bi, 1
  call void @io_write_cstr(i32 1, ptr @.gm_p_blk1)
  call void @io_write_i64(i32 1, i64 %bnum)
  call void @io_write_cstr(i32 1, ptr @.gm_p_blk2)
  %bkp = getelementptr inbounds [32 x ptr], ptr @g_gpu_blk_kind, i64 0, i64 %bi
  %bkv = load ptr, ptr %bkp, align 8
  call void @io_write_cstr(i32 1, ptr %bkv)
  %bop = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_op_sym, i64 0, i64 %bi
  %bov = load i32, ptr %bop, align 4
  %has_op = icmp sgt i32 %bov, 0
  br i1 %has_op, label %pl_bl_op, label %pl_bl_ln
pl_bl_op:
  call void @io_write_cstr(i32 1, ptr @.gm_p_in)
  call void @gm_write_sym_name(i32 %bov)
  br label %pl_bl_ln
pl_bl_ln:
  %blp = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_line, i64 0, i64 %bi
  %blv = load i32, ptr %blp, align 4
  %has_ln = icmp sgt i32 %blv, 0
  br i1 %has_ln, label %pl_bl_ln2, label %pl_bl_nl
pl_bl_ln2:
  %bl64 = sext i32 %blv to i64
  call void @io_write_cstr(i32 1, ptr @.gm_d_atline)
  call void @io_write_i64(i32 1, i64 %bl64)
  br label %pl_bl_nl
pl_bl_nl:
  call void @io_write_nl(i32 1)
  br label %pl_bl_n
pl_bl_n:
  %nbi = add i64 %bi, 1
  br label %pl_bl_l

do_json:
  %jel = icmp ne i32 %eligible, 0
  call void @io_write_cstr(i32 1, ptr @.gm_j_elig)
  %j_tf = select i1 %jel, ptr @.gm_j_true, ptr @.gm_j_false
  call void @io_write_cstr(i32 1, ptr %j_tf)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bs)
  %j_bs = load i64, ptr @g_gpu_last_bitset_states, align 8
  call void @io_write_i64(i32 1, i64 %j_bs)
  call void @io_write_cstr(i32 1, ptr @.gm_j_pok)
  %j_pok_ovf = load i32, ptr @g_gpu_last_bs_overflow, align 4
  %j_pok_b = icmp eq i32 %j_pok_ovf, 0
  %j_pok_s = select i1 %j_pok_b, ptr @.gm_j_true, ptr @.gm_j_false
  call void @io_write_cstr(i32 1, ptr %j_pok_s)
  call void @io_write_cstr(i32 1, ptr @.gm_j_rsn)
  br i1 %jel, label %j_slots_hdr, label %j_rsn_w
j_rsn_w:
  %j_rsn = load ptr, ptr @g_gpu_fail_reason, align 8
  call void @gm_write_json_cstr(ptr %j_rsn)
  br label %j_slots_hdr
j_slots_hdr:
  call void @io_write_cstr(i32 1, ptr @.gm_j_slots)
  %j_nv32 = load i32, ptr @g_gpu_last_nvars, align 4
  %j_nv = sext i32 %j_nv32 to i64
  br label %j_sl_l
j_sl_l:
  %si = phi i64 [ 0, %j_slots_hdr ], [ %nsi, %j_sl_n ]
  %sd = icmp sge i64 %si, %j_nv
  br i1 %sd, label %j_blks_hdr, label %j_sl_s
j_sl_s:
  %s_gt0 = icmp sgt i64 %si, 0
  br i1 %s_gt0, label %j_sl_cma, label %j_sl_obj
j_sl_cma:
  call void @io_write_char(i32 1, i8 44)
  br label %j_sl_obj
j_sl_obj:
  call void @io_write_cstr(i32 1, ptr @.gm_j_sname)
  %svp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %si
  %svs = load i32, ptr %svp, align 4
  call void @gm_write_sym_name(i32 %svs)
  %sfp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %si
  %sfs = load i32, ptr %sfp, align 4
  %shf = icmp sgt i32 %sfs, 0
  br i1 %shf, label %j_sl_fld, label %j_sl_chkfn
j_sl_fld:
  call void @io_write_char(i32 1, i8 46)
  call void @gm_write_sym_name(i32 %sfs)
  br label %j_sl_sp
j_sl_chkfn:
  %s_is_slen = icmp eq i32 %sfs, -100
  br i1 %s_is_slen, label %j_sl_slen, label %j_sl_chkfn2
j_sl_slen:
  call void @io_write_cstr(i32 1, ptr @.g_dot_len)
  br label %j_sl_sp
j_sl_chkfn2:
  %sfn = icmp slt i32 %sfs, 0
  br i1 %sfn, label %j_sl_fn, label %j_sl_sp
j_sl_fn:
  %sneg = sub i32 0, %sfs
  %sk = sub i32 %sneg, 1
  %sk64 = sext i32 %sk to i64
  call void @io_write_char(i32 1, i8 91)
  call void @io_write_i64(i32 1, i64 %sk64)
  call void @io_write_char(i32 1, i8 93)
  br label %j_sl_sp
j_sl_sp:
  call void @io_write_cstr(i32 1, ptr @.gm_j_sspan)
  %ssp = getelementptr inbounds [128 x i64], ptr @g_gpu_last_span, i64 0, i64 %si
  %ssv = load i64, ptr %ssp, align 8
  call void @io_write_i64(i32 1, i64 %ssv)
  call void @io_write_cstr(i32 1, ptr @.gm_j_sdef)
  %shp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_has_rng, i64 0, i64 %si
  %shv = load i32, ptr %shp, align 4
  %sdef = icmp eq i32 %shv, 0
  %sdef_s = select i1 %sdef, ptr @.gm_j_true, ptr @.gm_j_false
  call void @io_write_cstr(i32 1, ptr %sdef_s)
  call void @io_write_char(i32 1, i8 125)
  br label %j_sl_n
j_sl_n:
  %nsi = add i64 %si, 1
  br label %j_sl_l

j_blks_hdr:
  call void @io_write_cstr(i32 1, ptr @.gm_j_blks)
  br i1 %jel, label %j_fin, label %j_bl_init
j_bl_init:
  %j_bc32 = load i32, ptr @g_gpu_blk_cnt, align 4
  %j_bc = sext i32 %j_bc32 to i64
  br label %j_bl_l
j_bl_l:
  %jbi = phi i64 [ 0, %j_bl_init ], [ %njbi, %j_bl_n ]
  %jbd = icmp sge i64 %jbi, %j_bc
  br i1 %jbd, label %j_bl_extra, label %j_bl_s
j_bl_s:
  %jb_gt0 = icmp sgt i64 %jbi, 0
  br i1 %jb_gt0, label %j_bl_cma, label %j_bl_obj
j_bl_cma:
  call void @io_write_char(i32 1, i8 44)
  br label %j_bl_obj
j_bl_obj:
  call void @io_write_cstr(i32 1, ptr @.gm_j_bcon)
  %jbkp = getelementptr inbounds [32 x ptr], ptr @g_gpu_blk_kind, i64 0, i64 %jbi
  %jbkv = load ptr, ptr %jbkp, align 8
  call void @gm_write_json_cstr(ptr %jbkv)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bop)
  %jbop = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_op_sym, i64 0, i64 %jbi
  %jbov = load i32, ptr %jbop, align 4
  call void @gm_write_sym_name(i32 %jbov)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bln)
  %jblp = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_line, i64 0, i64 %jbi
  %jblv = load i32, ptr %jblp, align 4
  %jbl64 = sext i32 %jblv to i64
  call void @io_write_i64(i32 1, i64 %jbl64)
  call void @io_write_char(i32 1, i8 125)
  br label %j_bl_n
j_bl_n:
  %njbi = add i64 %jbi, 1
  br label %j_bl_l

j_bl_extra:
  %j_ovf = load i32, ptr @g_gpu_last_bs_overflow, align 4
  %j_is_ovf = icmp ne i32 %j_ovf, 0
  br i1 %j_is_ovf, label %j_bl_bs, label %j_bl_chk0
j_bl_bs:
  %j_hc1 = icmp sgt i64 %j_bc, 0
  br i1 %j_hc1, label %j_bl_bs_c, label %j_bl_bs_o
j_bl_bs_c:
  call void @io_write_char(i32 1, i8 44)
  br label %j_bl_bs_o
j_bl_bs_o:
  call void @io_write_cstr(i32 1, ptr @.gm_j_bcon)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bs_con)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bop)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bln)
  call void @io_write_i64(i32 1, i64 0)
  call void @io_write_char(i32 1, i8 125)
  br label %j_fin
j_bl_chk0:
  %j_z0 = icmp eq i64 %j_bc, 0
  br i1 %j_z0, label %j_bl_cfg, label %j_fin
j_bl_cfg:
  call void @io_write_cstr(i32 1, ptr @.gm_j_bcon)
  call void @io_write_cstr(i32 1, ptr @.gm_j_cfg_con)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bop)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bln)
  call void @io_write_i64(i32 1, i64 0)
  call void @io_write_char(i32 1, i8 125)
  br label %j_fin

j_fin:
  call void @io_write_cstr(i32 1, ptr @.gm_j_cblks)
  br i1 %jel, label %j_fin_end, label %j_cbl_init
j_cbl_init:
  %j_cbc32 = load i32, ptr @g_gpu_blk_cnt, align 4
  %j_cbc = sext i32 %j_cbc32 to i64
  br label %j_cbl_l
j_cbl_l:
  %jcbi = phi i64 [ 0, %j_cbl_init ], [ %njcbi, %j_cbl_n ]
  %jcbd = icmp sge i64 %jcbi, %j_cbc
  br i1 %jcbd, label %j_fin_end, label %j_cbl_s
j_cbl_s:
  %jcb_gt0 = icmp sgt i64 %jcbi, 0
  br i1 %jcb_gt0, label %j_cbl_cma, label %j_cbl_obj
j_cbl_cma:
  call void @io_write_char(i32 1, i8 44)
  br label %j_cbl_obj
j_cbl_obj:
  call void @io_write_cstr(i32 1, ptr @.gm_j_bcon)
  %jcbkp = getelementptr inbounds [32 x ptr], ptr @g_gpu_blk_kind, i64 0, i64 %jcbi
  %jcbkv = load ptr, ptr %jcbkp, align 8
  call void @gm_write_json_cstr(ptr %jcbkv)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bop)
  %jcbop = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_op_sym, i64 0, i64 %jcbi
  %jcbov = load i32, ptr %jcbop, align 4
  call void @gm_write_sym_name(i32 %jcbov)
  call void @io_write_cstr(i32 1, ptr @.gm_j_bln)
  %jcblp = getelementptr inbounds [32 x i32], ptr @g_gpu_blk_line, i64 0, i64 %jcbi
  %jcblv = load i32, ptr %jcblp, align 4
  %jcbl64 = sext i32 %jcblv to i64
  call void @io_write_i64(i32 1, i64 %jcbl64)
  call void @io_write_char(i32 1, i8 125)
  br label %j_cbl_n
j_cbl_n:
  %njcbi = add i64 %jcbi, 1
  br label %j_cbl_l
j_fin_end:
  call void @io_write_cstr(i32 1, ptr @.gm_j_end)
  ret void

ret_done:
  ret void
}
