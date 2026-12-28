; =============================================================================
; IronTLA Model Checker (src/checker.ll)
; =============================================================================
; Pure no_std LLVM IR implementation of TLC-compatible BFS model checking:
;   - 64-bit fingerprint deduplication via @fp_set_*
;   - Growable BFS state array with parent-index shortest trace reconstruction
;   - ASSUME, INVARIANT, CONSTRAINT, depth limit, and deadlock checking
;   - Exact TLC counters (states_generated, distinct_states, depth) & output
; =============================================================================

; Target-independent 64-bit LLVM IR (triple & datalayout provided by runtime/sys_<target>.ll)

; === BEGIN IRON_TLA_ABI_TYPES ===
; Runtime structs (from research/llvm_nostd.md)
%Arena     = type { ptr, i64, i64 }                                                     ; 24B: { base, used, cap }
%Buf       = type { ptr, i64, i64 }                                                     ; 24B: { data, len, cap }
%FpSet     = type { ptr, i64, i64, i1 }                                                 ; 32B: { table, cap, count, has_zero }

; Core IronTLA structs (zero implicit padding, 8-byte aligned)
%Str       = type { ptr, i64 }                                                          ; 16B: { data, len }
%Token     = type { i32, i32, i64, ptr, i32, i32, i32, i32 }                            ; 40B: { kind, sym_id, int_val, text_ptr, text_len, line, col, flags }
%AstNode   = type { i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, i64 }                  ; 64B: { kind, op_or_sym, line, flags, int_val, child0, child1, child2, items, count }
%KVEntry   = type { ptr, ptr }                                                          ; 16B: { key, val }
%Val       = type { i32, i32, i64, i64, i64, ptr }                                      ; 40B: { tag, flags, hash, a, b, data }
%State     = type { ptr, i32, i32, i64, i64 }                                           ; 32B: { vals, num_vars, depth, fp, parent_idx }
%StateList = type { ptr, i64, i64 }                                                     ; 24B: { items, len, cap }
%Env       = type { ptr, ptr, ptr, ptr, ptr, i32, i32 }                                 ; 48B: { module, cur_state, next_state, parent, val, sym_id, flags }
%Module    = type { i32, i32, ptr, i32, i32, ptr, ptr, ptr, ptr, i64, ptr, i64, ptr, i64 } ; 96B
%Config    = type { i32, i32, i32, i32, ptr, i64, ptr, i64, ptr, i64, ptr, i64, i64, i32, i32 } ; 96B
; === END IRON_TLA_ABI_TYPES ===

; Shared control block for persistent multi-core BFS (104B, MAP_SHARED at par_ctrl+0; %FpSet at par_ctrl+128)
; 0:next_idx, 1:gen_count, 2:out_count, 3:err_code, 4:err_sym, 5:err_parent_idx,
; 6:err_state, 7:pool_used, 8:level_gen(i32, futex), 9:active_workers(i32), 10:done_count,
; 11:front_len, 12:front_base, 13:shutdown, 14:fp_full(i32)
%ParCtrl   = type { i64, i64, i64, i32, i32, i64, ptr, i64, i32, i32, i64, i64, i64, i32, i32 }

; Symmetry acceleration representation (96B)
; 0:valid (0=none, 1=factored 2-group orbit |G|<=256, 2=canonical first-appearance |G|>256),
; 1:lut_len, 2:sym_to_group (i32[lut_len]: 0=none, 1..K=orbit),
; 3:g0_luts, 4:g0_n, 5:g1_luts, 6:g1_n, 7:g01_luts,
; 8:el_cache_keys (i64[512]), 9:el_cache_vecs (i64[512*g01_n]),
; 10:canon_syms (ptr: i32[16 * 64] canonical sorted model sym_ids per orbit), 11:num_orbits (i32), 12:pad (i32)
%SymFactor = type { i32, i32, ptr, ptr, i64, ptr, i64, ptr, ptr, ptr, ptr, i32, i32 }

; Streaming callback context for single-worker BFS (@checker_seq_next_cb)
%SeqCbCtx  = type { ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, i64, i64, i64, i64, ptr, ptr, ptr, ptr, ptr, ptr, i32, i32, i32, i32, i32, i32, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, i32, i32, ptr }
%DiskTrace = type { i32, i32, ptr, i64, i64 }

; Streaming callback context for parallel BFS worker (@checker_par_next_cb)
%ParCbCtx  = type { ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, i64, i64, i64, i64, i64, i32, i32, i32, i32 }

; Open-addressing fp -> state_idx map for graph recording (liveness & -dump dot)
%FpIdxMap  = type { ptr, ptr, i64, i64 }

; Tarjan SCC & liveness checking context
%FairSpec  = type { i32, i32, ptr, ptr } ; { kind (10=WF,11=SF), pad, action_ast, vars_ast }
%LtlNode   = type { i32, i32, i32, i32, ptr } ; { kind(0=T,1=F,2=A,3=~A,4=AND,5=OR,6=BOX,7=DIA), idx, c0, c1, ast }
%TabNode   = type { i64, i64, i64, i64 }       ; { now_pos, now_neg, next_mask, sat_dia_mask }

@g_workers       = internal global i32 1, align 4
@g_par_out_buf   = internal global [256 x ptr] zeroinitializer, align 64
@g_par_out_cnt   = internal global i64 0, align 64
@g_par_gen_acc   = internal global i64 0, align 64
@g_par_fp_ins_acc = internal global i64 0, align 64

define internal i32 @checker_par_flush_out(ptr %ctrl, ptr %out_states) {
entry:
  %cnt = load i64, ptr @g_par_out_cnt, align 8
  %has = icmp sgt i64 %cnt, 0
  br i1 %has, label %do_flush, label %ret_ok
do_flush:
  store i64 0, ptr @g_par_out_cnt, align 8
  %p_ocnt = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 2
  %base = atomicrmw add ptr %p_ocnt, i64 %cnt monotonic, align 8
  %end = add i64 %base, %cnt
  %full = icmp sgt i64 %end, 536870912
  br i1 %full, label %ret_oom, label %do_copy
do_copy:
  %dst = getelementptr inbounds ptr, ptr %out_states, i64 %base
  %bytes = shl i64 %cnt, 3
  call ptr @rt_memcpy(ptr %dst, ptr @g_par_out_buf, i64 %bytes)
  br label %ret_ok
ret_ok:
  ret i32 0
ret_oom:
  ret i32 -1
}
@g_no_trace      = internal global i32 0, align 4
@g_can_pp_rec    = internal global i32 0, align 4
@g_par_view_body = internal global ptr null, align 8
@g_view_sym_pa   = internal global ptr null, align 8
@g_view_sym_la   = internal global ptr null, align 8
@g_view_sym_sf   = internal global ptr null, align 8
@g_view_sym_np   = internal global i64 0, align 8
@g_view_sym_ll   = internal global i32 0, align 4
@g_view_sym_mo   = internal global i32 0, align 4
@g_simulate      = internal global i32 0, align 4
@g_sim_num       = internal global i64 100, align 8
@g_seed          = internal global i64 42, align 8
@g_difftrace     = internal global i32 0, align 4
@g_continue      = internal global i32 0, align 4
@g_tool          = internal global i32 0, align 4
@g_dump_dot_path = internal global ptr null, align 8
@g_dump_json_path = internal global ptr null, align 8
@g_gpu_last_nvars      = external global i32
@g_gpu_last_bit_packed = external global i32
@g_gpu_last_var_sym    = external global [128 x i32]
@g_gpu_last_fld_sym    = external global [128 x i32]
@g_gpu_last_min        = external global [128 x i64]
@g_gpu_last_span       = external global [128 x i64]
@g_gpu_last_shift      = external global [128 x i64]
@g_gpu_last_mask       = external global [128 x i64]
@g_gpu_last_dlo        = external global [128 x i64]
@g_gpu_last_nenums     = external global i32
@g_gpu_last_enum_syms  = external global [64 x i32]
@g_gpu_last_enum_is_model = external global [64 x i32]
@g_gpu_hash_export     = external global i32
@g_gpu_slot_is_set     = external global [128 x i32]
@g_gpu_slot_is_enum    = external global [128 x i32]
@g_gpu_slot_is_bool    = external global [128 x i32]
@g_gpu_slot_is_rec_tag = external global [128 x i32]
@g_gpu_slot_rfld       = external global [128 x i32]
@g_gpu_slot_rfld_k     = external global [128 x i32]
@g_gpu_slot_set_cnt    = external global [130 x i32]
@g_gpu_slot_set_elems  = external global [2080 x i64]
@g_gpu_slot_set_is_enum = external global [128 x i32]
@g_gpu_slot_set_tup_k  = external global [130 x i32]
@g_gpu_slot_set_tup_vals = external global [8320 x i64]
@g_gpu_slot_set_tup_is_enum = external global [520 x i32]
@g_gpu_rec_tbl_is_enum = external global [1024 x i32]
@g_gpu_slot_d1_lo      = external global [128 x i64]
@g_gpu_slot_d2_lo      = external global [128 x i64]
@g_gpu_slot_d2_len     = external global [128 x i64]
@g_gpu_slot_is_fseq    = external global [128 x i8]
@g_gpu_rec_tbl_cnt     = external global i32
@g_gpu_rec_tbl_key     = external global [256 x i64]
@g_gpu_rec_tbl_nf      = external global [256 x i32]
@g_gpu_rec_tbl_fsym    = external global [1024 x i32]
@g_gpu_rec_tbl_vals    = external global [1024 x i64]

declare i32 @llvm.cttz.i32(i32, i1)
declare ptr @rt_memset(ptr, i8, i64)

@g_diskfp_path   = internal global ptr null, align 8
@g_diskpool_path = internal global ptr null, align 8

@g_ckpt_path     = internal global ptr null, align 8
@g_ckpt_min      = internal global i64 0, align 8
@g_recover_path  = internal global ptr null, align 8
@g_coverage      = internal global i64 0, align 8
@g_dfid          = internal global i64 0, align 8
@g_gen_spec_te   = internal global i32 0, align 4
@g_disktrace_path = internal global ptr null, align 8
@g_cur_next_node = internal global ptr null, align 8
@g_fair_wit_cnt  = internal global i64 0, align 8
@g_fair_wit_u    = internal global [64 x i64] zeroinitializer, align 8
@g_fair_wit_v    = internal global [64 x i64] zeroinitializer, align 8

@g_stat_level     = internal global i64 0, align 8
@g_stat_distinct  = internal global i64 0, align 8
@g_stat_generated = internal global i64 0, align 8
@g_stat_diameter  = internal global i64 0, align 8

@.s_IsFiniteSet_chk = private unnamed_addr constant [11 x i8] c"IsFiniteSet"
@.s_FiniteSets_chk  = private unnamed_addr constant [10 x i8] c"FiniteSets"
@.s_FiniteSetsExt_c = private unnamed_addr constant [13 x i8] c"FiniteSetsExt"
@.s_Bags_chk        = private unnamed_addr constant [4 x i8] c"Bags"
@.s_BagsExt_chk     = private unnamed_addr constant [7 x i8] c"BagsExt"
@.s_Statistics_chk  = private unnamed_addr constant [10 x i8] c"Statistics"
@.str_err_undef_isfs = private unnamed_addr constant [39 x i8] c"Error: Undefined operator IsFiniteSet\0A\00"

; -----------------------------------------------------------------------------
; External Runtime & Cross-Module Declarations
; -----------------------------------------------------------------------------
declare i32  @sys_open(ptr, i32, i32)
declare i32  @intern_str(ptr, i64)
declare i64  @sys_read(i32, ptr, i64)
declare i64  @sys_lseek(i32, i64, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare i32  @sys_ftruncate(i32, i64)
declare ptr  @sys_mmap_file(i32, i64)
declare ptr  @sys_mmap(ptr, i64, i32, i32, i32, i64)
declare ptr  @sys_mmap_shared(i64)
declare i32  @sys_munmap(ptr, i64)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare void @sys_sched_yield()
declare i32  @sys_ulock_wait(ptr, i32)
declare i32  @sys_ulock_wake_all(ptr)
declare void @sys_exit(i32) noreturn
declare i64  @sys_time_ms()

declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i32  @rt_memcmp(ptr, ptr, i64)
declare i64  @hash_mix64(i64)
declare i64  @hash_combine(i64, i64)

declare i32  @arena_init(ptr, i64)
declare ptr  @arena_alloc(ptr, i64)
declare void @arena_reset(ptr)
declare void @arena_destroy(ptr)

declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare i32  @buf_push_i64(ptr, i64)
declare i32  @buf_push_ptr(ptr, ptr)

define internal i32 @buf_push_u32(ptr %buf, i64 %val) {
entry:
  %tmp = alloca i32, align 4
  %v32 = trunc i64 %val to i32
  store i32 %v32, ptr %tmp, align 4
  %rc = call i32 @buf_push_bytes(ptr %buf, ptr %tmp, i64 4)
  ret i32 %rc
}
declare void @buf_free(ptr)

declare i32  @fp_set_init(ptr, i64)
declare i32  @fp_set_init_shared(ptr, i64)
declare i32  @fp_set_grow_shared(ptr)
declare i32  @fp_set_reset_grow_shared(ptr)
declare i32  @fp_set_init_file(ptr, ptr, i64)
declare i32  @fp_set_insert(ptr, i64)
declare i32  @fp_set_insert_atomic(ptr, i64)
declare i32  @fp_set_insert_atomic_nocnt(ptr, i64)
declare i32  @fp_set_contains_atomic(ptr, i64)
declare i32  @fp_set_insert_batch(ptr, ptr, i64)
declare i32  @fp_set_insert_batch_atomic(ptr, ptr, i64)
declare i64  @fp_set_insert_batch_atomic_nocnt(ptr, ptr, i64)
declare void @fp_set_free(ptr)
declare void @llvm.prefetch.p0(ptr, i32 immarg, i32 immarg, i32 immarg)

declare ptr  @intern_get_str(i32, ptr)

declare void @io_write_str(i32, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()

declare ptr  @module_find_op(ptr, i32)
declare void @module_op_cache_enable()
declare i32  @ast_get_span(ptr, ptr, ptr, ptr)
declare i32  @cfg_get_action_constraint(ptr)
declare i32  @cfg_get_view(ptr)
declare i32  @cfg_get_alias(ptr)
declare i32  @cfg_get_postcondition(ptr)

declare i64  @state_fp(ptr)
declare i64  @state_permute_fp(ptr, ptr, ptr)
declare i64  @state_fp_permuted(ptr, ptr, i32)
declare i64  @state_fp_permuted_models(ptr, ptr, i32)
declare ptr  @state_deep_copy(ptr, ptr)
declare ptr  @state_deep_copy_shared(ptr, ptr, ptr)
declare void @state_print(ptr, ptr)
declare i32  @val_eq(ptr, ptr)
declare i32  @val_take_cmp_err()
declare ptr  @val_make_bool(ptr, i64)
declare ptr  @val_make_int(ptr, i64)
declare ptr  @val_make_str(ptr, i32)
declare ptr  @val_make_model(ptr, i32)
declare ptr  @val_make_interval(ptr, i64, i64)
declare ptr  @val_make_set(ptr, ptr, i64)
declare ptr  @val_make_seq(ptr, ptr, i64)
declare ptr  @val_make_record(ptr, ptr, i64)
declare ptr  @rec_pool_ensure()
declare ptr  @val_make_func(ptr, ptr, i64)
declare void @val_print(ptr)
declare void @val_print_fd(i32, ptr)
declare i64  @val_fp(ptr)
declare i64  @val_hash(ptr)
declare i64  @val_hash_permuted_models(ptr, ptr, i32)
declare i64  @val_sym_mask(ptr, ptr, i32)
declare i64  @val_set_card(ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare i32  @module_find_var(ptr, i32)
declare ptr  @val_perm_compose(ptr, ptr, ptr)
declare ptr  @val_permute(ptr, ptr, ptr)

declare ptr  @eval_expr(ptr, ptr, ptr)
declare i32  @eval_bool(ptr, ptr, ptr)
declare i32  @eval_set_suppress_err(i32)
declare i32  @eval_set_allow_unassigned(i32)
declare void @eval_set_early_constraints(ptr, ptr)
declare i32  @eval_action_prop(ptr, ptr, ptr, ptr, ptr)
declare void @state_list_push(ptr, ptr, ptr)
declare i32  @aot_cpu_get_mode()
declare i32  @aot_cpu_run(ptr, ptr, ptr, ptr, ptr, ptr, i64, i32, i32, i64)
declare i32  @aot_gpu_emit_mlir(ptr, ptr, ptr, ptr, ptr, ptr, i64, i32, i64, ptr)
declare i32  @eval_init(ptr, ptr, ptr, ptr)
declare i32  @eval_next(ptr, ptr, ptr, ptr, ptr)
declare i64  @eval_next_cb(ptr, ptr, ptr, ptr, ptr, ptr)
declare i32  @eval_resolve_spec(ptr, i32, ptr, ptr)
declare void @eval_clear_state_cache()

; -----------------------------------------------------------------------------
; String Constants (TLC-compatible messages)
; -----------------------------------------------------------------------------
@.str_computing_init = private unnamed_addr constant [29 x i8] c"Computing initial states...\0A\00"
@.str_finished_init1 = private unnamed_addr constant [36 x i8] c"Finished computing initial states: \00"
@.str_finished_init2 = private unnamed_addr constant [29 x i8] c" distinct states generated.\0A\00"
@.str_finished_init2_sg = private unnamed_addr constant [28 x i8] c" distinct state generated.\0A\00"

@.str_completed      = private unnamed_addr constant [52 x i8] c"Model checking completed. No error has been found.\0A\00"
@.str_stats_gen      = private unnamed_addr constant [20 x i8] c" states generated, \00"
@.str_stats_dist     = private unnamed_addr constant [25 x i8] c" distinct states found, \00"
@.str_stats_qleft    = private unnamed_addr constant [24 x i8] c" states left on queue.\0A\00"
@.str_depth_prefix   = private unnamed_addr constant [49 x i8] c"The depth of the complete state graph search is \00"
@.str_dot_nl         = private unnamed_addr constant [3 x i8] c".\0A\00"

@.str_err_inv1       = private unnamed_addr constant [18 x i8] c"Error: Invariant \00"
@.str_err_inv2       = private unnamed_addr constant [15 x i8] c" is violated.\0A\00"
@.str_err_deadlock   = private unnamed_addr constant [26 x i8] c"Error: Deadlock reached.\0A\00"
@.str_err_behavior   = private unnamed_addr constant [42 x i8] c"Error: The behavior up to this point is:\0A\00"
@.str_err_assume     = private unnamed_addr constant [29 x i8] c"Error: Assumption is false.\0A\00"

@.str_state_prefix   = private unnamed_addr constant [7 x i8] c"State \00"
@.str_state_init     = private unnamed_addr constant [23 x i8] c": <Initial predicate>\0A\00"
@.str_state_action   = private unnamed_addr constant [12 x i8] c": <Action>\0A\00"

@.str_err_no_spec    = private unnamed_addr constant [58 x i8] c"Error: Configuration must specify INIT or SPECIFICATION.\0A\00"
@.str_no_states_init = private unnamed_addr constant [29 x i8] c"Computing initial states...\0A\00"
@.str_no_states_done = private unnamed_addr constant [64 x i8] c"Finished computing initial states: 0 distinct state generated.\0A\00"
@.str_model_ok       = private unnamed_addr constant [52 x i8] c"Model checking completed. No error has been found.\0A\00"
@.str_zero_state_counts = private unnamed_addr constant [70 x i8] c"0 states generated, 0 distinct states found, 0 states left on queue.\0A\00"
@.str_err_resolve    = private unnamed_addr constant [50 x i8] c"Error: Failed to resolve SPECIFICATION operator.\0A\00"
@.str_err_no_init    = private unnamed_addr constant [43 x i8] c"Error: INIT operator not found in module.\0A\00"
@.str_err_no_next    = private unnamed_addr constant [43 x i8] c"Error: NEXT operator not found in module.\0A\00"
@.str_err_no_inv     = private unnamed_addr constant [29 x i8] c"Error: Invariant not found: \00"
@.str_err_no_constr  = private unnamed_addr constant [30 x i8] c"Error: Constraint not found: \00"
@.str_live_oom1 = private unnamed_addr constant [57 x i8] c"Error: Liveness graph memory allocation failed (states: \00"
@.str_live_oom2 = private unnamed_addr constant [10 x i8] c", edges: \00"
@.str_live_oom3 = private unnamed_addr constant [20 x i8] c", requested bytes: \00"
@.str_live_oom4 = private unnamed_addr constant [4 x i8] c").\0A\00"
@.str_live_overflow = private unnamed_addr constant [62 x i8] c"Error: Liveness graph size exceeds supported limits (states: \00"
@.str_err_oom        = private unnamed_addr constant [34 x i8] c"Error: Out of memory during BFS.\0A\00"
@.str_oom_slab       = private unnamed_addr constant [25 x i8] c"Error: par_pool full.\0A\00\00\00"
@.str_oom_copy       = private unnamed_addr constant [30 x i8] c"Error: state_copy arena OOM.\0A\00"
@.str_oom_out        = private unnamed_addr constant [31 x i8] c"Error: par_out_states full.\0A\00\00\00"
@.str_err_init_eval  = private unnamed_addr constant [43 x i8] c"Error: Failed to evaluate initial states.\0A\00"
@.str_err_next_eval  = private unnamed_addr constant [40 x i8] c"Error: Failed to evaluate next states.\0A\00"
@.str_err_inv_eval   = private unnamed_addr constant [38 x i8] c"Error: Failed to evaluate invariant.\0A\00"
@.str_err_prop1      = private unnamed_addr constant [28 x i8] c"Error: Temporal properties \00"
@.str_err_prop2      = private unnamed_addr constant [17 x i8] c" were violated.\0A\00"
@.str_err_actprop1   = private unnamed_addr constant [24 x i8] c"Error: Action property \00"
@.str_err_post1      = private unnamed_addr constant [22 x i8] c"Error: Postcondition \00"
@.str_back_to1       = private unnamed_addr constant [15 x i8] c"Back to state \00"
@.str_back_to2       = private unnamed_addr constant [12 x i8] c": <Action>\0A\00"
@.str_stuttering     = private unnamed_addr constant [14 x i8] c"<Stuttering>\0A\00"
@.str_diff_prefix    = private unnamed_addr constant [4 x i8] c"/\5C \00"
@.str_diff_eq        = private unnamed_addr constant [4 x i8] c" = \00"
@.str_tool_start1    = private unnamed_addr constant [15 x i8] c"@!@!@STARTMSG \00"
@.str_tool_colon     = private unnamed_addr constant [2 x i8] c":\00"
@.str_tool_end1      = private unnamed_addr constant [13 x i8] c"@!@!@ENDMSG \00"
@.str_tool_tail      = private unnamed_addr constant [8 x i8] c" @!@!@\0A\00"
@.str_err_big_int    = private unnamed_addr constant [36 x i8] c"Error: Integer arithmetic overflow\0A\00"
@.str_dot_hdr        = private unnamed_addr constant [19 x i8] c"digraph IronTLA {\0A\00"
@.str_dot_node1      = private unnamed_addr constant [4 x i8] c"  s\00"
@.str_dot_arrow      = private unnamed_addr constant [6 x i8] c" -> s\00"
@.str_dot_semi       = private unnamed_addr constant [3 x i8] c";\0A\00"
@.str_dot_ftr        = private unnamed_addr constant [3 x i8] c"}\0A\00"
@.str_json_hdr       = private unnamed_addr constant [13 x i8] c"{\22states\22:[\0A\00"
@.str_json_st1       = private unnamed_addr constant [9 x i8]  c"  {\22id\22:\00"
@.str_json_st2       = private unnamed_addr constant [7 x i8]  c",\22fp\22:\00"
@.str_json_st3       = private unnamed_addr constant [10 x i8] c",\22depth\22:\00"
@.str_json_st4       = private unnamed_addr constant [11 x i8] c",\22parent\22:\00"
@.str_json_st_end    = private unnamed_addr constant [2 x i8]  c"}\00"
@.str_json_comma     = private unnamed_addr constant [3 x i8]  c",\0A\00"
@.str_json_mid       = private unnamed_addr constant [14 x i8] c"\0A],\22edges\22:[\0A\00"
@.str_json_e1        = private unnamed_addr constant [4 x i8]  c"  [\00"
@.str_json_e2        = private unnamed_addr constant [2 x i8]  c",\00"
@.str_json_e3        = private unnamed_addr constant [2 x i8]  c"]\00"
@.str_json_ftr       = private unnamed_addr constant [5 x i8]  c"\0A]}\0A\00"
@.str_tool_starting  = private unnamed_addr constant [13 x i8] c"Starting...\0A\00"
@.str_fin_in = private unnamed_addr constant [13 x i8] c"Finished in \00"
@.str_fin_zero = private unnamed_addr constant [2 x i8] c"0\00"
@.str_fin_min = private unnamed_addr constant [5 x i8] c"min \00"
@.str_fin_s = private unnamed_addr constant [3 x i8] c"s\0A\00"
@.str_tool_finished  = private unnamed_addr constant [17 x i8] c"Finished in 00s\0A\00"
@.str_cov_hdr = private unnamed_addr constant [26 x i8] c"The coverage statistics:\0A\00"
@.str_cov_end = private unnamed_addr constant [20 x i8] c"End of statistics.\0A\00"
@.str_cov_init = private unnamed_addr constant [12 x i8] c"<Init line \00"
@.str_cov_next = private unnamed_addr constant [12 x i8] c"<Next line \00"
@.str_cov_act = private unnamed_addr constant [4 x i8] c"  <\00"
@.str_cov_line = private unnamed_addr constant [7 x i8] c" line \00"
@.str_cov_col = private unnamed_addr constant [17 x i8] c", col 1 to line \00"
@.str_cov_col2 = private unnamed_addr constant [19 x i8] c", col 1 of module \00"
@.str_cov_close = private unnamed_addr constant [4 x i8] c">: \00"
@.str_cov_anon = private unnamed_addr constant [7 x i8] c"action\00"
@.str_rcv_start = private unnamed_addr constant [35 x i8] c"Starting recovery from checkpoint \00"
@.str_rcv_done1 = private unnamed_addr constant [21 x i8] c"Recovery completed. \00"
@.str_rcv_done2 = private unnamed_addr constant [58 x i8] c" distinct states recovered from checkpoint and verified.\0A\00"
@.str_rcv_bad = private unnamed_addr constant [44 x i8] c"Error: Invalid or missing checkpoint file: \00"
@.str_rcv_mismatch = private unnamed_addr constant [77 x i8] c"Error: Checkpoint does not match this model (distinct state count differs).\0A\00"
@.str_ckpt_wrote = private unnamed_addr constant [26 x i8] c"Checkpointing completed: \00"
@.str_ckpt_wrote2 = private unnamed_addr constant [20 x i8] c" states written to \00"
@.str_colon = private unnamed_addr constant [2 x i8] c":\00"
@.str_nm_init = private unnamed_addr constant [5 x i8] c"Init\00"
@.str_nm_next = private unnamed_addr constant [5 x i8] c"Next\00"
@.str_nm_spec = private unnamed_addr constant [5 x i8] c"Spec\00"
@.str_act_hdr1 = private unnamed_addr constant [4 x i8] c": <\00"
@.str_act_hdr2 = private unnamed_addr constant [7 x i8] c" line \00"
@.str_act_hdr3 = private unnamed_addr constant [12 x i8] c" of module \00"
@.str_act_hdr4 = private unnamed_addr constant [3 x i8] c">\0A\00"
@.str_te_suf = private unnamed_addr constant [12 x i8] c"_TTrace.tla\00"
@.str_te_m1 = private unnamed_addr constant [13 x i8] c"---- MODULE \00"
@.str_te_m2 = private unnamed_addr constant [22 x i8] c"_TTrace ----\0AEXTENDS \00"
@.str_te_m3 = private unnamed_addr constant [32 x i8] c", TLC, Sequences\0A_TTrace == <<\0A\00"
@.str_te_rec1 = private unnamed_addr constant [4 x i8] c"  [\00"
@.str_te_map = private unnamed_addr constant [6 x i8] c" |-> \00"
@.str_te_sep = private unnamed_addr constant [3 x i8] c", \00"
@.str_te_rec2 = private unnamed_addr constant [2 x i8] c"]\00"
@.str_te_cm = private unnamed_addr constant [3 x i8] c",\0A\00"
@.str_te_end = private unnamed_addr constant [10 x i8] c"\0A>>\0A====\0A\00"
@.str_err_unsup_prop = private unnamed_addr constant [62 x i8] c"Error: Temporal property not checked: unsupported node (line \00"
@.str_rparen_nl = private unnamed_addr constant [3 x i8] c")\0A\00"
@.str_span_col1 = private unnamed_addr constant [7 x i8] c", col \00"
@.str_span_to = private unnamed_addr constant [10 x i8] c" to line \00"
@.str_default_ckpt = private unnamed_addr constant [13 x i8] c"irontla.ckpt\00"
@.str_sim_done       = private unnamed_addr constant [24 x i8] c"Simulation traces run: \00"
@.str_err_inv_cfalse = private unnamed_addr constant [25 x i8] c"Error: The invariant of \00"
@.str_err_is_false   = private unnamed_addr constant [21 x i8] c" is equal to FALSE\0A\00\00"
@.str_err_prop_cf    = private unnamed_addr constant [21 x i8] c"Error: The property \00"
@.str_err_prop_taut  = private unnamed_addr constant [26 x i8] c"Error: Temporal property \00"
@.s_tlcget_chk      = private unnamed_addr constant [7 x i8]  c"TLCGet\00"
@.s_tlcset_chk      = private unnamed_addr constant [7 x i8]  c"TLCSet\00"
@.s_randelem_chk    = private unnamed_addr constant [14 x i8] c"RandomElement\00"
@.str_err_is_taut    = private unnamed_addr constant [17 x i8] c" is a tautology\0A\00"
@.str_err_missing_rec1 = private unnamed_addr constant [51 x i8] c"Error: Recursive operator missing RECURSIVE decl: \00"
@.str_err_nl           = private unnamed_addr constant [2 x i8]  c"\0A\00"
@.str_err_sany_ta      = private unnamed_addr constant [50 x i8] c"Error: Temporal formula in arithmetic operation.\0A\00"
@.str_err_sany_le      = private unnamed_addr constant [41 x i8] c"Error: Label not allowed inside EXCEPT.\0A\00"
@.s_TLC_chk            = private unnamed_addr constant [4 x i8]  c"TLC\00"
@.s_TLCExt_chk         = private unnamed_addr constant [7 x i8]  c"TLCExt\00"
@.str_err_sany_tlc     = private unnamed_addr constant [46 x i8] c"Error: Operator :> or @@ requires module TLC\0A\00"
@g_ltl_must_eval       = internal global i64 0

; -----------------------------------------------------------------------------
; Helper: @checker_print_sym(i32 %fd, i32 %sym_id)
; -----------------------------------------------------------------------------
define internal void @checker_print_sym(i32 %fd, i32 %sym_id) {
entry:
  %len_p = alloca i64, align 8
  store i64 0, ptr %len_p, align 8
  %s = call ptr @intern_get_str(i32 %sym_id, ptr %len_p)
  %is_null = icmp eq ptr %s, null
  br i1 %is_null, label %done, label %write

write:
  %len = load i64, ptr %len_p, align 8
  call void @io_write_str(i32 %fd, ptr %s, i64 %len)
  br label %done

done:
  ret void
}


; -----------------------------------------------------------------------------
; Helper: @checker_init_env(ptr %env, ptr %mod, ptr %state)
; Initializes a stack-allocated root %Env for state-predicate evaluation.
; -----------------------------------------------------------------------------
define internal void @checker_init_env(ptr %env, ptr %mod, ptr %state) {
entry:
  %p0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 0
  store ptr %mod, ptr %p0, align 8
  %p1 = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  store ptr %state, ptr %p1, align 8
  %p2 = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  store ptr null, ptr %p2, align 8
  %p3 = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  store ptr null, ptr %p3, align 8
  %p4 = getelementptr inbounds %Env, ptr %env, i32 0, i32 4
  store ptr null, ptr %p4, align 8
  %p5 = getelementptr inbounds %Env, ptr %env, i32 0, i32 5
  store i32 0, ptr %p5, align 4
  %p6 = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  store i32 0, ptr %p6, align 4
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_print_stats(i64 %gen, i64 %dist, i64 %qleft, i64 %depth)
; -----------------------------------------------------------------------------
define internal void @checker_print_stats(i64 %gen, i64 %dist, i64 %qleft, i64 %depth) {
entry:
  call void @checker_tool_start(i64 2199, i64 0)
  call void @io_write_i64(i32 1, i64 %gen)
  call void @io_write_cstr(i32 1, ptr @.str_stats_gen)
  call void @io_write_i64(i32 1, i64 %dist)
  call void @io_write_cstr(i32 1, ptr @.str_stats_dist)
  call void @io_write_i64(i32 1, i64 %qleft)
  call void @io_write_cstr(i32 1, ptr @.str_stats_qleft)
  call void @io_write_cstr(i32 1, ptr @.str_depth_prefix)
  call void @io_write_i64(i32 1, i64 %depth)
  call void @io_write_cstr(i32 1, ptr @.str_dot_nl)
  call void @checker_tool_end(i64 2199)
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_print_trace(ptr %mod, ptr %states_arr, i64 %target_idx)
; Walks parent_idx from target_idx to -1, reverses, and prints State 1..N.
; -----------------------------------------------------------------------------
define internal void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %target_idx) {
entry:
  %trace_buf = alloca %Buf, align 8
  %act_sym_p = alloca i32, align 4
  %act_ln_p  = alloca i64, align 8
  %sp_col1_p = alloca i32, align 4
  %sp_ln2_p  = alloca i32, align 4
  %sp_col2_p = alloca i32, align 4
  %sa_null = icmp eq ptr %states_arr, null
  %ti_neg  = icmp slt i64 %target_idx, 0
  %bad_arg = or i1 %sa_null, %ti_neg
  br i1 %bad_arg, label %done_no_free, label %pt_init

pt_init:
  %rc = call i32 @buf_init(ptr %trace_buf, i64 4096)
  %init_err = icmp slt i32 %rc, 0
  br i1 %init_err, label %done_no_free, label %walk_loop

walk_loop:
  %cur_idx = phi i64 [ %target_idx, %pt_init ], [ %parent_idx, %walk_step ]
  %valid = icmp sge i64 %cur_idx, 0
  br i1 %valid, label %walk_step, label %print_init

walk_step:
  %prc = call i32 @buf_push_i64(ptr %trace_buf, i64 %cur_idx)
  %st_slot = getelementptr inbounds ptr, ptr %states_arr, i64 %cur_idx
  %st = load ptr, ptr %st_slot, align 8
  %p_parent = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  %parent_idx = load i64, ptr %p_parent, align 8
  br label %walk_loop

print_init:
  %p_tdata = getelementptr inbounds %Buf, ptr %trace_buf, i32 0, i32 0
  %p_tlen  = getelementptr inbounds %Buf, ptr %trace_buf, i32 0, i32 1
  %tdata = load ptr, ptr %p_tdata, align 8
  %tbytes = load i64, ptr %p_tlen, align 8
  %n_states = ashr i64 %tbytes, 3
  %has_any = icmp sgt i64 %n_states, 0
  br i1 %has_any, label %print_loop, label %cleanup

print_loop:
  %k = phi i64 [ 0, %print_init ], [ %k_next, %print_cont ]
  %prev_st = phi ptr [ null, %print_init ], [ %s_ptr, %print_cont ]
  %rev_idx = sub i64 %n_states, 1
  %pos = sub i64 %rev_idx, %k
  %idx_ptr = getelementptr inbounds i64, ptr %tdata, i64 %pos
  %state_idx = load i64, ptr %idx_ptr, align 8
  %s_slot = getelementptr inbounds ptr, ptr %states_arr, i64 %state_idx
  %s_ptr = load ptr, ptr %s_slot, align 8

  %state_num = add i64 %k, 1
  call void @checker_tool_start(i64 2217, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %state_num)
  %is_first = icmp eq i64 %state_num, 1
  br i1 %is_first, label %hdr_init, label %hdr_action

hdr_init:
  call void @io_write_cstr(i32 1, ptr @.str_state_init)
  br label %print_body

hdr_action:
  %anext = load ptr, ptr @g_cur_next_node, align 8
  %afound = call i1 @checker_find_action(ptr %scratch_arena, ptr %mod, ptr %anext, ptr %prev_st, ptr %s_ptr, ptr %act_sym_p, ptr %act_ln_p)
  br i1 %afound, label %hdr_named_act, label %hdr_anon_act

hdr_named_act:
  %asym_v = load i32, ptr %act_sym_p, align 4
  %aln_v  = load i64, ptr %act_ln_p, align 8
  %amn_p  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %amn_v  = load i32, ptr %amn_p, align 4
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr1)
  call void @checker_print_sym(i32 1, i32 %asym_v)
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr2)
  call void @io_write_i64(i32 1, i64 %aln_v)
  %aop_sp = call ptr @module_find_op(ptr %mod, i32 %asym_v)
  %has_aop = icmp ne ptr %aop_sp, null
  br i1 %has_aop, label %hdr_try_span, label %hdr_named_tail

hdr_try_span:
  %sp_ok = call i32 @ast_get_span(ptr %aop_sp, ptr %sp_col1_p, ptr %sp_ln2_p, ptr %sp_col2_p)
  %has_sp = icmp ne i32 %sp_ok, 0
  br i1 %has_sp, label %hdr_print_span, label %hdr_named_tail

hdr_print_span:
  %sc1_32 = load i32, ptr %sp_col1_p, align 4
  %sl2_32 = load i32, ptr %sp_ln2_p, align 4
  %sc2_32 = load i32, ptr %sp_col2_p, align 4
  %sc1 = sext i32 %sc1_32 to i64
  %sl2 = sext i32 %sl2_32 to i64
  %sc2 = sext i32 %sc2_32 to i64
  call void @io_write_cstr(i32 1, ptr @.str_span_col1)
  call void @io_write_i64(i32 1, i64 %sc1)
  call void @io_write_cstr(i32 1, ptr @.str_span_to)
  call void @io_write_i64(i32 1, i64 %sl2)
  call void @io_write_cstr(i32 1, ptr @.str_span_col1)
  call void @io_write_i64(i32 1, i64 %sc2)
  br label %hdr_named_tail

hdr_named_tail:
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr3)
  call void @checker_print_sym(i32 1, i32 %amn_v)
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr4)
  br label %print_body

hdr_anon_act:
  call void @io_write_cstr(i32 1, ptr @.str_state_action)
  br label %print_body

print_body:
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %prev_st, ptr %s_ptr)
  call void @io_write_nl(i32 1)
  call void @checker_tool_end(i64 2217)
  br label %print_cont

print_cont:
  %k_next = add i64 %k, 1
  %more = icmp slt i64 %k_next, %n_states
  br i1 %more, label %print_loop, label %cleanup

cleanup:
  %gte_f = load i32, ptr @g_gen_spec_te, align 4
  %do_gte = icmp ne i32 %gte_f, 0
  br i1 %do_gte, label %emit_te, label %do_free_tb

emit_te:
  call void @checker_write_spec_te(ptr %mod, ptr %states_arr, ptr %tdata, i64 %n_states)
  br label %do_free_tb

do_free_tb:
  call void @buf_free(ptr %trace_buf)
  ret void

done_no_free:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_assumes(ptr %state_arena, ptr %mod) -> i32
; Evaluates any unnamed ASSUME nodes stored in mod->ops (op_or_sym == 0).
; Returns 0 if all hold, 10 (EC_ASSUMPTION) on failure.
; -----------------------------------------------------------------------------
define internal i32 @checker_check_assumes(ptr %state_arena, ptr %mod) {
entry:
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_num = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops = load ptr, ptr %p_ops, align 8
  %num = load i64, ptr %p_num, align 8
  %has_ops = icmp sgt i64 %num, 0
  br i1 %has_ops, label %loop_init, label %ok

loop_init:
  %env = alloca %Env, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr null)
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_next, %cont ]
  %slot = getelementptr inbounds ptr, ptr %ops, i64 %i
  %node = load ptr, ptr %slot, align 8
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %cont, label %check_node

check_node:
  %p_sym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %p_flags = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %flags = load i32, ptr %p_flags, align 4
  %flag_bit = and i32 %flags, 16
  %has_flag = icmp ne i32 %flag_bit, 0
  %is_unnamed = icmp eq i32 %sym, 0
  %is_assume = or i1 %has_flag, %is_unnamed
  br i1 %is_assume, label %eval_assume, label %cont

eval_assume:
  %p_body = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %body_null = icmp eq ptr %body, null
  br i1 %body_null, label %cont, label %do_eval

do_eval:
  %is_cl = call i1 @checker_is_const_level(ptr %mod, ptr %body, i32 0)
  br i1 %is_cl, label %do_eval_go, label %fail_assume_nonconst

fail_assume_nonconst:
  call void @io_write_cstr(i32 1, ptr @.str_err_assume)
  call void @io_flush_all()
  ret i32 150

do_eval_go:
  %p_used_a = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %saved_used_a = load i64, ptr %p_used_a, align 8
  %res = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %body)
  call void @eval_clear_state_cache()
  store i64 %saved_used_a, ptr %p_used_a, align 8
  %passed = icmp eq i32 %res, 1
  br i1 %passed, label %cont, label %fail_assume

fail_assume:
  call void @io_write_cstr(i32 1, ptr @.str_err_assume)
  call void @io_flush_all()
  ret i32 10

cont:
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num
  br i1 %more, label %loop, label %ok

ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_invariants(ptr %state_arena, ptr %mod, ptr %cfg,
;                                   ptr %state, ptr %out_violated_sym) -> i32
; Returns: 0 = all hold, 1 = violated (*out_violated_sym set), -1 = eval error.
define internal i1 @checker_is_const_false_expr(ptr %arena, ptr %mod, ptr %node) {
entry:
  %isn = icmp eq ptr %node, null
  br i1 %isn, label %ret_f, label %chk_c

chk_c:
  %is_c = call i1 @checker_is_const_level(ptr %mod, ptr %node, i32 0)
  br i1 %is_c, label %eval_c, label %chk_non_const

eval_c:
  %env = alloca %Env, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr null)
  %old_sup = call i32 @eval_set_suppress_err(i32 1)
  %r = call i32 @eval_bool(ptr %arena, ptr %env, ptr %node)
  %r_sup = call i32 @eval_set_suppress_err(i32 %old_sup)
  %is_f = icmp eq i32 %r, 0
  ret i1 %is_f

chk_non_const:
  %k = load i32, ptr %node, align 4
  %is_q = icmp eq i32 %k, 20
  br i1 %is_q, label %chk_ex_q, label %chk_if_nc

chk_ex_q:
  %p_o = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %o = load i32, ptr %p_o, align 4
  %is_ex = icmp eq i32 %o, 2
  %p_qc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qc = load i64, ptr %p_qc, align 8
  %is_qc1 = icmp eq i64 %qc, 1
  %ex_ok = and i1 %is_ex, %is_qc1
  br i1 %ex_ok, label %ex_dom, label %ret_f

ex_dom:
  %p_qi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qi = load ptr, ptr %p_qi, align 8
  %qi_ok = icmp ne ptr %qi, null
  br i1 %qi_ok, label %ex_dom2, label %ret_f

ex_dom2:
  %qb0 = load ptr, ptr %qi, align 8
  %qb0_ok = icmp ne ptr %qb0, null
  br i1 %qb0_ok, label %ex_dom3, label %ret_f

ex_dom3:
  %p_qd = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %qd = load ptr, ptr %p_qd, align 8
  %env_q = alloca %Env, align 8
  call void @checker_init_env(ptr %env_q, ptr %mod, ptr null)
  %sup_q = call i32 @eval_set_suppress_err(i32 1)
  %qdv = call ptr @eval_expr(ptr %arena, ptr %env_q, ptr %qd)
  call i32 @eval_set_suppress_err(i32 %sup_q)
  %qdv_n = icmp eq ptr %qdv, null
  br i1 %qdv_n, label %ret_f, label %ex_card

ex_card:
  %qcd = call i64 @val_set_card(ptr %qdv)
  %qemp = icmp eq i64 %qcd, 0
  ret i1 %qemp

chk_if_nc:
  %is_if = icmp eq i32 %k, 14
  br i1 %is_if, label %do_if_nc, label %ret_f

do_if_nc:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %c0_c = call i1 @checker_is_const_level(ptr %mod, ptr %c0, i32 0)
  br i1 %c0_c, label %eval_if_cond, label %ret_f

eval_if_cond:
  %env_if = alloca %Env, align 8
  call void @checker_init_env(ptr %env_if, ptr %mod, ptr null)
  %sup_if = call i32 @eval_set_suppress_err(i32 1)
  %cr = call i32 @eval_bool(ptr %arena, ptr %env_if, ptr %c0)
  call i32 @eval_set_suppress_err(i32 %sup_if)
  %cr_t = icmp eq i32 %cr, 1
  br i1 %cr_t, label %if_take_t, label %if_chk_f

if_take_t:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %rt = call i1 @checker_is_const_false_expr(ptr %arena, ptr %mod, ptr %c1)
  ret i1 %rt

if_chk_f:
  %cr_f = icmp eq i32 %cr, 0
  br i1 %cr_f, label %if_take_e, label %ret_f

if_take_e:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  %re = call i1 @checker_is_const_false_expr(ptr %arena, ptr %mod, ptr %c2)
  ret i1 %re

ret_f:
  ret i1 false
}

define internal i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_0, label %chk_pure

chk_pure:
  %ht = call i1 @checker_has_temporal(ptr %mod, ptr %node, i32 0)
  %hp = call i1 @checker_has_prime(ptr %mod, ptr %node, i32 0)
  %not_pure = or i1 %ht, %hp
  br i1 %not_pure, label %disp, label %do_pure

do_pure:
  %is_d0 = icmp eq i32 %depth, 0
  br i1 %is_d0, label %ret_0, label %eval_pure

eval_pure:
  %p_u = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %su = load i64, ptr %p_u, align 8
  %ev = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %node)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_u, align 8
  %is_err = icmp slt i32 %ev, 0
  br i1 %is_err, label %ret_err, label %ret_0

disp:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %opp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %k = load i32, ptr %kp, align 4
  %op = load i32, ptr %opp, align 4
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  %d1 = add i32 %depth, 1
  %is_t46 = icmp eq i32 %k, 46
  br i1 %is_t46, label %do_t46, label %chk_not

do_t46:
  %is_dia = icmp eq i32 %op, 9
  br i1 %is_dia, label %rec_c0_tail, label %chk_box

chk_box:
  %is_box = icmp eq i32 %op, 8
  br i1 %is_box, label %do_box, label %ret_0

do_box:
  %box_d0 = icmp eq i32 %depth, 0
  %c0_nn = icmp ne ptr %c0, null
  %box_chk = and i1 %box_d0, %c0_nn
  br i1 %box_chk, label %do_box_pure, label %rec_c0_tail

do_box_pure:
  %b_ht = call i1 @checker_has_temporal(ptr %mod, ptr %c0, i32 0)
  %b_hp = call i1 @checker_has_prime(ptr %mod, ptr %c0, i32 0)
  %b_np = or i1 %b_ht, %b_hp
  br i1 %b_np, label %do_box_ae, label %ret_0

do_box_ae:
  %b_dia = call ptr @checker_tchild(ptr %c0, i32 9)
  %b_dia_nn = icmp ne ptr %b_dia, null
  br i1 %b_dia_nn, label %do_box_ae_pure, label %rec_c0_tail

do_box_ae_pure:
  %ba_ht = call i1 @checker_has_temporal(ptr %mod, ptr %b_dia, i32 0)
  %ba_hp = call i1 @checker_has_prime(ptr %mod, ptr %b_dia, i32 0)
  %ba_np = or i1 %ba_ht, %ba_hp
  br i1 %ba_np, label %rec_c0_tail, label %ret_0

rec_c0_tail:
  %r_t = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %c0, i32 %d1)
  ret i32 %r_t

chk_not:
  %is_u10 = icmp eq i32 %k, 10
  %is_o1 = icmp eq i32 %op, 1
  %is_not = and i1 %is_u10, %is_o1
  br i1 %is_not, label %rec_c0_tail, label %chk_bin

chk_bin:
  %is_b11 = icmp eq i32 %k, 11
  br i1 %is_b11, label %do_bin, label %chk_andl

do_bin:
  %is_and = icmp eq i32 %op, 1
  br i1 %is_and, label %bin_and, label %bin_chk_or

bin_and:
  %cf_a0 = call i1 @checker_is_const_false_expr(ptr %state_arena, ptr %mod, ptr %c0)
  br i1 %cf_a0, label %ret_0, label %bin_and_cf1

bin_and_cf1:
  %cf_a1 = call i1 @checker_is_const_false_expr(ptr %state_arena, ptr %mod, ptr %c1)
  br i1 %cf_a1, label %ret_0, label %bin_and_sc0

bin_and_sc0:
  %a0_nn = icmp ne ptr %c0, null
  br i1 %a0_nn, label %bin_and_sc0_p, label %rec_both

bin_and_sc0_p:
  %a0_ht = call i1 @checker_has_temporal(ptr %mod, ptr %c0, i32 0)
  %a0_hp = call i1 @checker_has_prime(ptr %mod, ptr %c0, i32 0)
  %a0_np = or i1 %a0_ht, %a0_hp
  br i1 %a0_np, label %rec_both, label %bin_and_sc0_eval

bin_and_sc0_eval:
  %p_ua0 = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %sua0 = load i64, ptr %p_ua0, align 8
  %eva0 = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %c0)
  call void @eval_clear_state_cache()
  store i64 %sua0, ptr %p_ua0, align 8
  %a0_err = icmp slt i32 %eva0, 0
  br i1 %a0_err, label %ret_err, label %bin_and_sc0_chk

bin_and_sc0_chk:
  %a0_f = icmp eq i32 %eva0, 0
  br i1 %a0_f, label %ret_0, label %rec_both

bin_chk_or:
  %is_or = icmp eq i32 %op, 2
  %is_iff = icmp eq i32 %op, 4
  %is_oriff = or i1 %is_or, %is_iff
  br i1 %is_oriff, label %rec_both, label %bin_chk_imp

bin_chk_imp:
  %is_imp = icmp eq i32 %op, 3
  br i1 %is_imp, label %bin_imp, label %bin_chk_lt

bin_imp:
  %cf_i0 = call i1 @checker_is_const_false_expr(ptr %state_arena, ptr %mod, ptr %c0)
  br i1 %cf_i0, label %ret_0, label %bin_imp_box

bin_imp_box:
  %i0_nn = icmp ne ptr %c0, null
  br i1 %i0_nn, label %bin_imp_box2, label %rec_both

bin_imp_box2:
  %i0_k = load i32, ptr %c0, align 4
  %i0_opp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %i0_op = load i32, ptr %i0_opp, align 4
  %i0_46 = icmp eq i32 %i0_k, 46
  %i0_8 = icmp eq i32 %i0_op, 8
  %i0_box = and i1 %i0_46, %i0_8
  br i1 %i0_box, label %ret_0, label %rec_both

bin_chk_lt:
  %is_lt = icmp eq i32 %op, 28
  br i1 %is_lt, label %bin_lt, label %ret_0

bin_lt:
  %cf_l0 = call i1 @checker_is_const_false_expr(ptr %state_arena, ptr %mod, ptr %c0)
  br i1 %cf_l0, label %ret_0, label %bin_lt_lchk

bin_lt_lchk:
  %l0_nn = icmp ne ptr %c0, null
  br i1 %l0_nn, label %bin_lt_lchk2, label %bin_lt_rchk

bin_lt_lchk2:
  %l0_k = load i32, ptr %c0, align 4
  %l0_opp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %l0_op = load i32, ptr %l0_opp, align 4
  %l0_46 = icmp eq i32 %l0_k, 46
  %l0_8 = icmp eq i32 %l0_op, 8
  %l0_box = and i1 %l0_46, %l0_8
  br i1 %l0_box, label %ret_0, label %bin_lt_lchk_dia

bin_lt_lchk_dia:
  %l0_9 = icmp eq i32 %l0_op, 9
  %l0_dia = and i1 %l0_46, %l0_9
  br i1 %l0_dia, label %rec_both_1, label %bin_lt_lchk_lt

bin_lt_lchk_lt:
  %l0_11 = icmp eq i32 %l0_k, 11
  %l0_28 = icmp eq i32 %l0_op, 28
  %l0_lt = and i1 %l0_11, %l0_28
  br i1 %l0_lt, label %bin_lt_lchk_lt_rhs, label %bin_lt_rchk

bin_lt_lchk_lt_rhs:
  %l1_cf = call i1 @checker_is_const_false_expr(ptr %state_arena, ptr %mod, ptr %c1)
  br i1 %l1_cf, label %bin_lt_rchk, label %ret_0

bin_lt_rchk:
  %l1_nn = icmp ne ptr %c1, null
  br i1 %l1_nn, label %bin_lt_rchk2, label %rec_both

bin_lt_rchk2:
  %l1_k = load i32, ptr %c1, align 4
  %l1_opp = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 1
  %l1_op = load i32, ptr %l1_opp, align 4
  %l1_11 = icmp eq i32 %l1_k, 11
  %l1_28 = icmp eq i32 %l1_op, 28
  %l1_lt = and i1 %l1_11, %l1_28
  br i1 %l1_lt, label %bin_lt_rchk3, label %rec_both

bin_lt_rchk3:
  %l1_c0p = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 5
  %l1_c0 = load ptr, ptr %l1_c0p, align 8
  %l1_c0_nn = icmp ne ptr %l1_c0, null
  br i1 %l1_c0_nn, label %bin_lt_rchk4, label %rec_both

bin_lt_rchk4:
  %l1_c0_k = load i32, ptr %l1_c0, align 4
  %l1_c0_opp = getelementptr inbounds %AstNode, ptr %l1_c0, i32 0, i32 1
  %l1_c0_op = load i32, ptr %l1_c0_opp, align 4
  %l1_c0_46 = icmp eq i32 %l1_c0_k, 46
  %l1_c0_8 = icmp eq i32 %l1_c0_op, 8
  %l1_c0_box = and i1 %l1_c0_46, %l1_c0_8
  br i1 %l1_c0_box, label %ret_0, label %rec_both

rec_both:
  %r_b0 = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %c0, i32 %d1)
  %b0_err = icmp slt i32 %r_b0, 0
  br i1 %b0_err, label %ret_err, label %rec_both_1

rec_both_1:
  %r_b1 = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %c1, i32 %d1)
  ret i32 %r_b1

chk_andl:
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %do_andl, label %chk_orl

do_andl:
  %al_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %al_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %al_items = load ptr, ptr %al_ip, align 8
  %al_cnt = load i64, ptr %al_cp, align 8
  %al_ok1 = icmp ne ptr %al_items, null
  %al_ok2 = icmp sgt i64 %al_cnt, 0
  %al_ok = and i1 %al_ok1, %al_ok2
  br i1 %al_ok, label %al_cf_loop, label %ret_0

al_cf_loop:
  %ali = phi i64 [ 0, %do_andl ], [ %ali_n, %al_cf_next ]
  %al_sl = getelementptr inbounds ptr, ptr %al_items, i64 %ali
  %al_it = load ptr, ptr %al_sl, align 8
  %al_cf = call i1 @checker_is_const_false_expr(ptr %state_arena, ptr %mod, ptr %al_it)
  br i1 %al_cf, label %ret_0, label %al_cf_next

al_cf_next:
  %ali_n = add i64 %ali, 1
  %al_more = icmp slt i64 %ali_n, %al_cnt
  br i1 %al_more, label %al_cf_loop, label %or_loop

chk_orl:
  %is_ol = icmp eq i32 %k, 13
  br i1 %is_ol, label %do_orl, label %chk_if

do_orl:
  %ol_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ol_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ol_items = load ptr, ptr %ol_ip, align 8
  %ol_cnt = load i64, ptr %ol_cp, align 8
  %ol_ok1 = icmp ne ptr %ol_items, null
  %ol_ok2 = icmp sgt i64 %ol_cnt, 0
  %ol_ok = and i1 %ol_ok1, %ol_ok2
  br i1 %ol_ok, label %or_loop, label %ret_0

or_loop:
  %li_arr = phi ptr [ %al_items, %al_cf_next ], [ %ol_items, %do_orl ], [ %li_arr, %or_next ]
  %li_cnt = phi i64 [ %al_cnt, %al_cf_next ], [ %ol_cnt, %do_orl ], [ %li_cnt, %or_next ]
  %oi = phi i64 [ 0, %al_cf_next ], [ 0, %do_orl ], [ %oi_n, %or_next ]
  %o_sl = getelementptr inbounds ptr, ptr %li_arr, i64 %oi
  %o_it = load ptr, ptr %o_sl, align 8
  %r_oi = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %o_it, i32 %d1)
  %oi_err = icmp slt i32 %r_oi, 0
  br i1 %oi_err, label %ret_err, label %or_next

or_next:
  %oi_n = add i64 %oi, 1
  %o_more = icmp slt i64 %oi_n, %li_cnt
  br i1 %o_more, label %or_loop, label %ret_0

chk_if:
  %is_if = icmp eq i32 %k, 14
  br i1 %is_if, label %do_if, label %chk_ident

do_if:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %if_cc = call i1 @checker_is_const_level(ptr %mod, ptr %c0, i32 0)
  br i1 %if_cc, label %do_if_ceval, label %do_if_all

do_if_ceval:
  %p_uif = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %suif = load i64, ptr %p_uif, align 8
  %evif = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %c0)
  call void @eval_clear_state_cache()
  store i64 %suif, ptr %p_uif, align 8
  %if_err = icmp slt i32 %evif, 0
  br i1 %if_err, label %ret_err, label %do_if_branch

do_if_branch:
  %if_t = icmp eq i32 %evif, 1
  %if_arm = select i1 %if_t, ptr %c1, ptr %c2
  %r_ifa = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %if_arm, i32 %d1)
  ret i32 %r_ifa

do_if_all:
  %r_if0 = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %c0, i32 %d1)
  %if0_err = icmp slt i32 %r_if0, 0
  br i1 %if0_err, label %ret_err, label %do_if_all1

do_if_all1:
  %r_if1 = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %c1, i32 %d1)
  %if1_err = icmp slt i32 %r_if1, 0
  br i1 %if1_err, label %ret_err, label %do_if_all2

do_if_all2:
  %r_if2 = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %c2, i32 %d1)
  ret i32 %r_if2

chk_ident:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_ident, label %ret_0

do_ident:
  %id_op = call ptr @module_find_op(ptr %mod, i32 %op)
  %id_ok = icmp ne ptr %id_op, null
  br i1 %id_ok, label %do_ident2, label %ret_0

do_ident2:
  %id_ncp = getelementptr inbounds %AstNode, ptr %id_op, i32 0, i32 9
  %id_nc = load i64, ptr %id_ncp, align 8
  %id_0 = icmp eq i64 %id_nc, 0
  br i1 %id_0, label %do_ident3, label %ret_0

do_ident3:
  %id_bp = getelementptr inbounds %AstNode, ptr %id_op, i32 0, i32 5
  %id_b = load ptr, ptr %id_bp, align 8
  %r_id = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %id_b, i32 %d1)
  ret i32 %r_id

ret_err:
  ret i32 -1

ret_0:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_invariants(ptr %state_arena, ptr %mod, ptr %cfg,
;                                    ptr %state, ptr %out_violated_sym) -> i32
; Returns: 0 = all ok, 1 = violated (*out_violated_sym set), -1 = eval error.
; -----------------------------------------------------------------------------
define internal i32 @checker_check_invariants(ptr %state_arena, ptr %mod, ptr %cfg, ptr %state, ptr %out_violated_sym, i32 %is_init) {
entry:
  %env = alloca %Env, align 8
  %sp_wbuf = alloca %Buf, align 8
  %sp_wbuf2 = alloca %Buf, align 8
  %p_props = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %p_pnum  = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %props   = load ptr, ptr %p_props, align 8
  %pnum    = load i64, ptr %p_pnum, align 8
  %has_pr  = icmp sgt i64 %pnum, 0
  %is_init_b = icmp ne i32 %is_init, 0
  %init_live = and i1 %is_init_b, %has_pr
  br i1 %init_live, label %sp_live_init, label %invs_entry

sp_live_init:
  call void @checker_init_env(ptr %env, ptr %mod, ptr %state)
  call i32 @buf_init(ptr %sp_wbuf, i64 64)
  br label %sp_live_loop

sp_live_loop:
  %lpi = phi i64 [ 0, %sp_live_init ], [ %lpi_n, %sp_live_next ]
  %lpsp = getelementptr inbounds i32, ptr %props, i64 %lpi
  %lpsym = load i32, ptr %lpsp, align 4
  %lpop = call ptr @module_find_op(ptr %mod, i32 %lpsym)
  %lpop_null = icmp eq ptr %lpop, null
  br i1 %lpop_null, label %sp_live_next, label %sp_live_body

sp_live_body:
  %lpbp = getelementptr inbounds %AstNode, ptr %lpop, i32 0, i32 5
  %lpbody = load ptr, ptr %lpbp, align 8
  %lpb_null = icmp eq ptr %lpbody, null
  br i1 %lpb_null, label %sp_live_next, label %sp_live_expand

sp_live_expand:
  %sp_wlenp = getelementptr inbounds %Buf, ptr %sp_wbuf, i32 0, i32 1
  store i64 0, ptr %sp_wlenp, align 8
  %sp_erc = call i32 @checker_expand_prop(ptr %state_arena, ptr %mod, ptr %lpbody, ptr %sp_wbuf, i32 0)
  %sp_wbytes = load i64, ptr %sp_wlenp, align 8
  %sp_wcnt = lshr i64 %sp_wbytes, 3
  %sp_whas = icmp sgt i64 %sp_wcnt, 0
  br i1 %sp_whas, label %sp_live_item_loop, label %sp_live_next

sp_live_item_loop:
  %li_idx = phi i64 [ 0, %sp_live_expand ], [ %li_idx_n, %sp_live_item_next ]
  %sp_wdat = load ptr, ptr %sp_wbuf, align 8
  %li_p = getelementptr inbounds ptr, ptr %sp_wdat, i64 %li_idx
  %li_node = load ptr, ptr %li_p, align 8
  %p_u512w = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %su512w = load i64, ptr %p_u512w, align 8
  %r512w = call i32 @checker_sp512_eval_preds(ptr %state_arena, ptr %mod, ptr %env, ptr %li_node, i32 0)
  store i64 %su512w, ptr %p_u512w, align 8
  %e512w = icmp slt i32 %r512w, 0
  br i1 %e512w, label %sp_live_err, label %sp_live_item_next

sp_live_err:
  call void @buf_free(ptr %sp_wbuf)
  br label %eval_err

sp_live_item_next:
  %li_idx_n = add i64 %li_idx, 1
  %li_more = icmp slt i64 %li_idx_n, %sp_wcnt
  br i1 %li_more, label %sp_live_item_loop, label %sp_live_next

sp_live_next:
  %lpi_n = add i64 %lpi, 1
  %lpmore = icmp slt i64 %lpi_n, %pnum
  br i1 %lpmore, label %sp_live_loop, label %sp_live_done

sp_live_done:
  call void @buf_free(ptr %sp_wbuf)
  br i1 %is_init_b, label %invs_entry, label %ret_all_ok

ret_all_ok:
  ret i32 0

invs_entry:
  %p_invs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %p_num  = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %invs = load ptr, ptr %p_invs, align 8
  %num  = load i64, ptr %p_num, align 8
  %has_invs = icmp sgt i64 %num, 0
  br i1 %has_invs, label %loop_init, label %chk_state_props

loop_init:
  call void @checker_init_env(ptr %env, ptr %mod, ptr %state)
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_next, %cont ]
  %sym_p = getelementptr inbounds i32, ptr %invs, i64 %i
  %sym = load i32, ptr %sym_p, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %not_found = icmp eq ptr %op, null
  br i1 %not_found, label %err_not_found, label %do_eval

err_not_found:
  call void @io_write_cstr(i32 2, ptr @.str_err_no_inv)
  call void @checker_print_sym(i32 2, i32 %sym)
  call void @io_write_nl(i32 2)
  ret i32 -1

do_eval:
  %p_body = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %p_used_i = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %saved_used_i = load i64, ptr %p_used_i, align 8
  %res = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %body)
  call void @eval_clear_state_cache()
  store i64 %saved_used_i, ptr %p_used_i, align 8
  %is_true = icmp eq i32 %res, 1
  br i1 %is_true, label %cont, label %check_false

check_false:
  %is_false = icmp eq i32 %res, 0
  br i1 %is_false, label %violated, label %eval_err

violated:
  store i32 %sym, ptr %out_violated_sym, align 4
  ret i32 1

eval_err:
  call void @io_write_cstr(i32 2, ptr @.str_err_inv_eval)
  ret i32 -1

cont:
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num
  br i1 %more, label %loop, label %chk_state_props

chk_state_props:
  ; Also check pure unlabelled state-level []P PROPERTY entries ONCE per distinct state!
  br i1 %has_pr, label %sp_init, label %all_ok

sp_init:
  call void @checker_init_env(ptr %env, ptr %mod, ptr %state)
  call i32 @buf_init(ptr %sp_wbuf2, i64 64)
  br label %sp_loop

sp_loop:
  %pi = phi i64 [ 0, %sp_init ], [ %pi_n, %sp_next ]
  %psp = getelementptr inbounds i32, ptr %props, i64 %pi
  %psym = load i32, ptr %psp, align 4
  %pop = call ptr @module_find_op(ptr %mod, i32 %psym)
  %pop_null = icmp eq ptr %pop, null
  br i1 %pop_null, label %sp_next, label %sp_chk_box

sp_chk_box:
  %pbp = getelementptr inbounds %AstNode, ptr %pop, i32 0, i32 5
  %pbody = load ptr, ptr %pbp, align 8
  %pb_null = icmp eq ptr %pbody, null
  br i1 %pb_null, label %sp_next, label %sp_expand2

sp_expand2:
  %sp2_wlenp = getelementptr inbounds %Buf, ptr %sp_wbuf2, i32 0, i32 1
  store i64 0, ptr %sp2_wlenp, align 8
  %sp2_erc = call i32 @checker_expand_prop(ptr %state_arena, ptr %mod, ptr %pbody, ptr %sp_wbuf2, i32 0)
  %sp2_wbytes = load i64, ptr %sp2_wlenp, align 8
  %sp2_wcnt = lshr i64 %sp2_wbytes, 3
  %sp2_whas = icmp sgt i64 %sp2_wcnt, 0
  br i1 %sp2_whas, label %sp_item_loop, label %sp_next

sp_item_loop:
  %si_idx = phi i64 [ 0, %sp_expand2 ], [ %si_idx_n, %sp_item_next ]
  %sp2_wdat = load ptr, ptr %sp_wbuf2, align 8
  %si_p = getelementptr inbounds ptr, ptr %sp2_wdat, i64 %si_idx
  %si_node_raw = load ptr, ptr %si_p, align 8
  %si_node = call ptr @checker_simplify_temporal(ptr %state_arena, ptr %mod, ptr %si_node_raw)
  %pk_p = getelementptr inbounds %AstNode, ptr %si_node, i32 0, i32 0
  %po_p = getelementptr inbounds %AstNode, ptr %si_node, i32 0, i32 1
  %pfl_p = getelementptr inbounds %AstNode, ptr %si_node, i32 0, i32 3
  %pk = load i32, ptr %pk_p, align 4
  %po = load i32, ptr %po_p, align 4
  %pfl = load i32, ptr %pfl_p, align 4
  %is_lbl_bit = and i32 %pfl, 131072
  %is_unlabelled = icmp eq i32 %is_lbl_bit, 0
  %is_t46 = icmp eq i32 %pk, 46
  %is_box8 = icmp eq i32 %po, 8
  %is_box0 = and i1 %is_t46, %is_box8
  %is_box = and i1 %is_box0, %is_unlabelled
  br i1 %is_box, label %sp_chk_inner, label %sp_item_next

sp_chk_inner:
  %pin_p = getelementptr inbounds %AstNode, ptr %si_node, i32 0, i32 5
  %pinner = load ptr, ptr %pin_p, align 8
  %pin_null = icmp eq ptr %pinner, null
  br i1 %pin_null, label %sp_item_next, label %sp_chk_pure

sp_chk_pure:
  %sp_ht = call i1 @checker_has_temporal(ptr %mod, ptr %pinner, i32 0)
  br i1 %sp_ht, label %sp_item_next, label %sp_chk_prime

sp_chk_prime:
  %sp_hp = call i1 @checker_has_prime(ptr %mod, ptr %pinner, i32 0)
  br i1 %sp_hp, label %sp_item_next, label %sp_eval

sp_eval:
  %p_used_sp = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %saved_u_sp = load i64, ptr %p_used_sp, align 8
  %sp_res = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %pinner)
  call void @eval_clear_state_cache()
  store i64 %saved_u_sp, ptr %p_used_sp, align 8
  %sp_true = icmp eq i32 %sp_res, 1
  br i1 %sp_true, label %sp_item_next, label %sp_chk_f

sp_chk_f:
  %sp_false = icmp eq i32 %sp_res, 0
  br i1 %sp_false, label %sp_viol, label %sp_err

sp_viol:
  call void @buf_free(ptr %sp_wbuf2)
  store i32 %psym, ptr %out_violated_sym, align 4
  ret i32 1

sp_err:
  call void @buf_free(ptr %sp_wbuf2)
  br label %eval_err

sp_item_next:
  %si_idx_n = add i64 %si_idx, 1
  %si_more = icmp slt i64 %si_idx_n, %sp2_wcnt
  br i1 %si_more, label %sp_item_loop, label %sp_next

sp_next:
  %pi_n = add i64 %pi, 1
  %pmore = icmp slt i64 %pi_n, %pnum
  br i1 %pmore, label %sp_loop, label %sp_all_ok

sp_all_ok:
  call void @buf_free(ptr %sp_wbuf2)
  br label %all_ok

all_ok:
  %next_live = and i1 %is_init_b, false
  %not_init = xor i1 %is_init_b, true
  %do_next_live = and i1 %not_init, %has_pr
  br i1 %do_next_live, label %sp_live_init, label %ret_all_ok
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_constraints(ptr %state_arena, ptr %mod, ptr %cfg,
;                                    ptr %state) -> i32
; Returns: 1 = satisfies all constraints, 0 = filtered out, -1 = eval error.
; -----------------------------------------------------------------------------
define internal i32 @checker_check_constraints(ptr %state_arena, ptr %mod, ptr %cfg, ptr %state) {
entry:
  %p_cs  = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 10
  %p_num = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 11
  %cs  = load ptr, ptr %p_cs, align 8
  %num = load i64, ptr %p_num, align 8
  %has_cs = icmp sgt i64 %num, 0
  br i1 %has_cs, label %loop_init, label %pass

loop_init:
  %env = alloca %Env, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %state)
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_next, %cont ]
  %sym_p = getelementptr inbounds i32, ptr %cs, i64 %i
  %sym = load i32, ptr %sym_p, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %not_found = icmp eq ptr %op, null
  br i1 %not_found, label %err_not_found, label %do_eval

err_not_found:
  call void @io_write_cstr(i32 2, ptr @.str_err_no_constr)
  call void @checker_print_sym(i32 2, i32 %sym)
  call void @io_write_nl(i32 2)
  ret i32 -1

do_eval:
  %p_body = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %p_used_c = getelementptr inbounds %Arena, ptr %state_arena, i32 0, i32 1
  %saved_used_c = load i64, ptr %p_used_c, align 8
  %res = call i32 @eval_bool(ptr %state_arena, ptr %env, ptr %body)
  call void @eval_clear_state_cache()
  store i64 %saved_used_c, ptr %p_used_c, align 8
  %is_true = icmp eq i32 %res, 1
  br i1 %is_true, label %cont, label %check_false

check_false:
  %is_false = icmp eq i32 %res, 0
  br i1 %is_false, label %filtered, label %eval_err

filtered:
  ret i32 0

eval_err:
  ret i32 -1

cont:
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num
  br i1 %more, label %loop, label %pass

pass:
  ret i32 1
}

; -----------------------------------------------------------------------------
; Helper: @checker_build_sym_group(ptr %perm_arena, ptr %mod, ptr %cfg,
;                                  ptr %out_perms_buf) -> i64
; If cfg->symmetry_sym != 0, evaluates the symmetry generator set and computes
; its finite group closure via BFS using @val_perm_compose + @val_fp dedup
; (capped at 4096 permutations). Returns the number of permutations in buf.
; -----------------------------------------------------------------------------
define internal i64 @checker_build_sym_group(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %out_perms_buf) {
entry:
  %env       = alloca %Env, align 8
  %gen_len_p = alloca i64, align 8
  %perm_fps  = alloca %FpSet, align 8
  %count_p   = alloca i64, align 8
  %head_p    = alloca i64, align 8

  %p_sym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 14
  %sym_id = load i32, ptr %p_sym, align 4
  %has_sym = icmp ne i32 %sym_id, 0
  br i1 %has_sym, label %lookup, label %ret_zero

lookup:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym_id)
  %op_null = icmp eq ptr %op, null
  br i1 %op_null, label %ret_zero, label %eval_gens

eval_gens:
  call void @checker_init_env(ptr %env, ptr %mod, ptr null)
  %p_body = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %gen_set = call ptr @eval_expr(ptr %perm_arena, ptr %env, ptr %body)
  %gs_null = icmp eq ptr %gen_set, null
  br i1 %gs_null, label %ret_zero, label %to_arr

to_arr:
  store i64 0, ptr %gen_len_p, align 8
  %gen_arr = call ptr @val_set_to_array(ptr %perm_arena, ptr %gen_set, ptr %gen_len_p)
  %gen_len = load i64, ptr %gen_len_p, align 8
  %has_gens = icmp sgt i64 %gen_len, 0
  %arr_ok = icmp ne ptr %gen_arr, null
  %can_build = and i1 %has_gens, %arr_ok
  br i1 %can_build, label %init_structs, label %ret_zero

init_structs:
  %fp_rc = call i32 @fp_set_init(ptr %perm_fps, i64 512)
  %fp_err = icmp slt i32 %fp_rc, 0
  br i1 %fp_err, label %ret_zero, label %init_buf

init_buf:
  %b_rc = call i32 @buf_init(ptr %out_perms_buf, i64 4096)
  %b_err = icmp slt i32 %b_rc, 0
  br i1 %b_err, label %fail_free_fp, label %seed_init

fail_free_fp:
  call void @fp_set_free(ptr %perm_fps)
  ret i64 0

seed_init:
  store i64 0, ptr %count_p, align 8
  store i64 0, ptr %head_p, align 8
  br label %seed_loop

seed_loop:
  %si = phi i64 [ 0, %seed_init ], [ %si_next, %seed_cont ]
  %g_slot = getelementptr inbounds ptr, ptr %gen_arr, i64 %si
  %g = load ptr, ptr %g_slot, align 8
  %g_null = icmp eq ptr %g, null
  br i1 %g_null, label %seed_cont, label %seed_ins

seed_ins:
  %gfp = call i64 @val_fp(ptr %g)
  %gins = call i32 @fp_set_insert(ptr %perm_fps, i64 %gfp)
  %gnew = icmp eq i32 %gins, 1
  br i1 %gnew, label %seed_push, label %seed_cont

seed_push:
  call i32 @buf_push_ptr(ptr %out_perms_buf, ptr %g)
  %c0 = load i64, ptr %count_p, align 8
  %c1 = add i64 %c0, 1
  store i64 %c1, ptr %count_p, align 8
  br label %seed_cont

seed_cont:
  %si_next = add i64 %si, 1
  %seed_more = icmp slt i64 %si_next, %gen_len
  br i1 %seed_more, label %seed_loop, label %bfs_loop

bfs_loop:
  %h = load i64, ptr %head_p, align 8
  %cnt = load i64, ptr %count_p, align 8
  %h_lt = icmp slt i64 %h, %cnt
  %under_cap = icmp slt i64 %cnt, 4096
  %do_bfs = and i1 %h_lt, %under_cap
  br i1 %do_bfs, label %bfs_body, label %done

bfs_body:
  %p_bdata = getelementptr inbounds %Buf, ptr %out_perms_buf, i32 0, i32 0
  %bdata = load ptr, ptr %p_bdata, align 8
  %p_slot = getelementptr inbounds ptr, ptr %bdata, i64 %h
  %p = load ptr, ptr %p_slot, align 8
  br label %gen_loop

gen_loop:
  %gi = phi i64 [ 0, %bfs_body ], [ %gi_next, %gen_cont ]
  %gg_slot = getelementptr inbounds ptr, ptr %gen_arr, i64 %gi
  %gg = load ptr, ptr %gg_slot, align 8
  %comp = call ptr @val_perm_compose(ptr %perm_arena, ptr %p, ptr %gg)
  %comp_null = icmp eq ptr %comp, null
  br i1 %comp_null, label %gen_cont, label %gen_ins

gen_ins:
  %cfp = call i64 @val_fp(ptr %comp)
  %cins = call i32 @fp_set_insert(ptr %perm_fps, i64 %cfp)
  %cnew = icmp eq i32 %cins, 1
  br i1 %cnew, label %gen_push, label %gen_cont

gen_push:
  call i32 @buf_push_ptr(ptr %out_perms_buf, ptr %comp)
  %cc0 = load i64, ptr %count_p, align 8
  %cc1 = add i64 %cc0, 1
  store i64 %cc1, ptr %count_p, align 8
  %hit_cap = icmp sge i64 %cc1, 4096
  br i1 %hit_cap, label %done, label %gen_cont

gen_cont:
  %gi_next = add i64 %gi, 1
  %gen_more = icmp slt i64 %gi_next, %gen_len
  br i1 %gen_more, label %gen_loop, label %bfs_next

bfs_next:
  %h_next = add i64 %h, 1
  store i64 %h_next, ptr %head_p, align 8
  br label %bfs_loop

done:
  call void @fp_set_free(ptr %perm_fps)
  %final_cnt = load i64, ptr %count_p, align 8
  ret i64 %final_cnt

ret_zero:
  ret i64 0
}

; -----------------------------------------------------------------------------
; Exported: @checker_set_workers(i32 %n)
; Sets the worker count for BFS (1 = single-process fast path, 2..16 = parallel).
; -----------------------------------------------------------------------------
define void @checker_set_workers(i32 %n) {
entry:
  %lt1 = icmp slt i32 %n, 1
  %c1 = select i1 %lt1, i32 1, i32 %n
  %gt128 = icmp sgt i32 %c1, 128
  %c2 = select i1 %gt128, i32 128, i32 %c1
  store i32 %c2, ptr @g_workers, align 4
  ret void
}

; -----------------------------------------------------------------------------
; Exported: @checker_set_no_trace(i32 %flag)
; Enables frontier-only ping-pong state arenas when flag != 0 (-noTrace).
; -----------------------------------------------------------------------------
define void @checker_set_no_trace(i32 %flag) {
entry:
  %nz = icmp ne i32 %flag, 0
  %v = zext i1 %nz to i32
  store i32 %v, ptr @g_no_trace, align 4
  ret void
}

define void @checker_set_simulate(i32 %en, i64 %num) {
entry:
  ; mode: 0 = bfs, 1 = simulate, 2 = generate
  store i32 %en, ptr @g_simulate, align 4
  %pos = icmp sgt i64 %num, 0
  %n = select i1 %pos, i64 %num, i64 100
  store i64 %n, ptr @g_sim_num, align 8
  ret void
}

define i32 @checker_get_mode() {
entry:
  %v = load i32, ptr @g_simulate, align 4
  ret i32 %v
}

define i32 @checker_is_simulate() {
entry:
  %v = load i32, ptr @g_simulate, align 4
  %nz = icmp ne i32 %v, 0
  %r = zext i1 %nz to i32
  ret i32 %r
}

define void @checker_set_seed(i64 %seed) {
entry:
  store i64 %seed, ptr @g_seed, align 8
  ret void
}

define void @checker_set_difftrace(i32 %en) {
entry:
  %nz = icmp ne i32 %en, 0
  %v = zext i1 %nz to i32
  store i32 %v, ptr @g_difftrace, align 4
  ret void
}

define void @checker_set_continue(i32 %en) {
entry:
  %nz = icmp ne i32 %en, 0
  %v = zext i1 %nz to i32
  store i32 %v, ptr @g_continue, align 4
  ret void
}

define void @checker_set_tool(i32 %en) {
entry:
  %nz = icmp ne i32 %en, 0
  %v = zext i1 %nz to i32
  store i32 %v, ptr @g_tool, align 4
  ret void
}

define void @checker_set_dump_dot(ptr %path) {
entry:
  store ptr %path, ptr @g_dump_dot_path, align 8
  ret void
}

define void @checker_set_dump_json(ptr %path) {
entry:
  store ptr %path, ptr @g_dump_json_path, align 8
  ret void
}

define void @checker_set_diskfp(ptr %path) {
entry:
  store ptr %path, ptr @g_diskfp_path, align 8
  ret void
}

define void @checker_set_diskpool(ptr %path) {
entry:
  store ptr %path, ptr @g_diskpool_path, align 8
  ret void
}

; Exported: @checker_get_stat(i32 %which) -> i64
; 0=level, 1=distinct, 2=generated, 3=diameter
define void @checker_set_checkpoint(ptr %path) {
entry:
  store i64 0, ptr @g_ckpt_min, align 8
  %isnull = icmp eq ptr %path, null
  br i1 %isnull, label %set_path, label %chk_dig

chk_dig:
  %c0 = load i8, ptr %path, align 1
  %z0 = icmp eq i8 %c0, 0
  br i1 %z0, label %set_path, label %dig_loop

dig_loop:
  %i = phi i64 [ 0, %chk_dig ], [ %i1, %dig_step ]
  %acc = phi i64 [ 0, %chk_dig ], [ %acc1, %dig_step ]
  %cp = getelementptr inbounds i8, ptr %path, i64 %i
  %ch = load i8, ptr %cp, align 1
  %at_end = icmp eq i8 %ch, 0
  br i1 %at_end, label %is_num, label %dig_chk

dig_chk:
  %ge0 = icmp uge i8 %ch, 48
  %le9 = icmp ule i8 %ch, 57
  %isd = and i1 %ge0, %le9
  br i1 %isd, label %dig_step, label %set_path

dig_step:
  %d64 = zext i8 %ch to i64
  %dv = sub i64 %d64, 48
  %acc10 = mul i64 %acc, 10
  %acc1 = add i64 %acc10, %dv
  %i1 = add i64 %i, 1
  br label %dig_loop

is_num:
  %pos = icmp sgt i64 %acc, 0
  %mins = select i1 %pos, i64 %acc, i64 1
  store i64 %mins, ptr @g_ckpt_min, align 8
  store ptr @.str_default_ckpt, ptr @g_ckpt_path, align 8
  ret void

set_path:
  store ptr %path, ptr @g_ckpt_path, align 8
  ret void
}

define void @checker_set_recover(ptr %path) {
entry:
  store ptr %path, ptr @g_recover_path, align 8
  ret void
}

define void @checker_set_coverage(i64 %v) {
entry:
  store i64 %v, ptr @g_coverage, align 8
  ret void
}

define void @checker_set_dfid(i64 %v) {
entry:
  store i64 %v, ptr @g_dfid, align 8
  ret void
}

define void @checker_set_gen_spec_te(i32 %en) {
entry:
  store i32 %en, ptr @g_gen_spec_te, align 4
  ret void
}

define void @checker_set_disktrace(ptr %path) {
entry:
  store ptr %path, ptr @g_disktrace_path, align 8
  ret void
}

define i64 @checker_get_stat(i32 %which) {
entry:
  switch i32 %which, label %ret0 [
    i32 0, label %s0
    i32 1, label %s1
    i32 2, label %s2
    i32 3, label %s3
  ]
s0:
  %v0 = load i64, ptr @g_stat_level, align 8
  ret i64 %v0
s1:
  %v1 = load i64, ptr @g_stat_distinct, align 8
  ret i64 %v1
s2:
  %v2 = load i64, ptr @g_stat_generated, align 8
  ret i64 %v2
s3:
  %v3 = load i64, ptr @g_stat_diameter, align 8
  ret i64 %v3
ret0:
  ret i64 0
}

; -----------------------------------------------------------------------------
; Tool-mode message framing (@!@!@STARTMSG / @!@!@ENDMSG)
; -----------------------------------------------------------------------------
define internal void @checker_tool_start(i64 %code, i64 %sev) {
entry:
  %t = load i32, ptr @g_tool, align 4
  %en = icmp ne i32 %t, 0
  br i1 %en, label %emit, label %done
emit:
  call void @io_write_cstr(i32 1, ptr @.str_tool_start1)
  call void @io_write_i64(i32 1, i64 %code)
  call void @io_write_cstr(i32 1, ptr @.str_tool_colon)
  call void @io_write_i64(i32 1, i64 %sev)
  call void @io_write_cstr(i32 1, ptr @.str_tool_tail)
  br label %done
done:
  ret void
}


define internal void @checker_tool_end_text(i64 %code) {
entry:
  %t = load i32, ptr @g_tool, align 4
  %en = icmp ne i32 %t, 0
  br i1 %en, label %emit, label %done
emit:
  call void @io_write_cstr(i32 1, ptr @.str_tool_starting)
  call void @checker_tool_end(i64 %code)
  br label %done
done:
  ret void
}

define internal void @checker_tool_end(i64 %code) {
entry:
  %t = load i32, ptr @g_tool, align 4
  %en = icmp ne i32 %t, 0
  br i1 %en, label %emit, label %done
emit:
  call void @io_write_cstr(i32 1, ptr @.str_tool_end1)
  call void @io_write_i64(i32 1, i64 %code)
  call void @io_write_cstr(i32 1, ptr @.str_tool_tail)
  br label %done
done:
  ret void
}


; -----------------------------------------------------------------------------
; State printing with ALIAS and -difftrace support
; -----------------------------------------------------------------------------
define internal void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %prev_st, ptr %cur_st) {
entry:
  %env = alloca %Env, align 8
  %has_alias = icmp ne ptr %alias_body, null
  br i1 %has_alias, label %do_alias, label %chk_diff

do_alias:
  %p_used = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_u = load i64, ptr %p_used, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %cur_st)
  %av = call ptr @eval_expr(ptr %scratch_arena, ptr %env, ptr %alias_body)
  %av_ok = icmp ne ptr %av, null
  br i1 %av_ok, label %print_alias_val, label %alias_fallback

print_alias_val:
  call void @val_print(ptr %av)
  call void @io_write_nl(i32 1)
  call void @eval_clear_state_cache()
  store i64 %saved_u, ptr %p_used, align 8
  ret void

alias_fallback:
  call void @eval_clear_state_cache()
  store i64 %saved_u, ptr %p_used, align 8
  call void @state_print(ptr %mod, ptr %cur_st)
  ret void

chk_diff:
  %dt = load i32, ptr @g_difftrace, align 4
  %use_dt = icmp ne i32 %dt, 0
  %has_prev = icmp ne ptr %prev_st, null
  %do_dt = and i1 %use_dt, %has_prev
  br i1 %do_dt, label %diff_init, label %full_print

full_print:
  call void @state_print(ptr %mod, ptr %cur_st)
  ret void

diff_init:
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %p_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %vs = load ptr, ptr %p_vs, align 8
  %p_pv = getelementptr inbounds %State, ptr %prev_st, i32 0, i32 0
  %p_cv = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 0
  %pvals = load ptr, ptr %p_pv, align 8
  %cvals = load ptr, ptr %p_cv, align 8
  %changed_p = alloca i32, align 4
  store i32 0, ptr %changed_p, align 4
  %has_vars = icmp sgt i64 %nv, 0
  br i1 %has_vars, label %diff_loop, label %diff_done

diff_loop:
  %k = phi i64 [ 0, %diff_init ], [ %k_n, %diff_cont ]
  %ps = getelementptr inbounds ptr, ptr %pvals, i64 %k
  %cs = getelementptr inbounds ptr, ptr %cvals, i64 %k
  %pv = load ptr, ptr %ps, align 8
  %cv = load ptr, ptr %cs, align 8
  %eq = call i32 @val_eq(ptr %pv, ptr %cv)
  %same = icmp ne i32 %eq, 0
  br i1 %same, label %diff_cont, label %diff_emit

diff_emit:
  store i32 1, ptr %changed_p, align 4
  call void @io_write_cstr(i32 1, ptr @.str_diff_prefix)
  %sym_p = getelementptr inbounds i32, ptr %vs, i64 %k
  %sym = load i32, ptr %sym_p, align 4
  call void @checker_print_sym(i32 1, i32 %sym)
  call void @io_write_cstr(i32 1, ptr @.str_diff_eq)
  call void @val_print(ptr %cv)
  call void @io_write_nl(i32 1)
  br label %diff_cont

diff_cont:
  %k_n = add i64 %k, 1
  %k_more = icmp slt i64 %k_n, %nv
  br i1 %k_more, label %diff_loop, label %diff_done

diff_done:
  %chg = load i32, ptr %changed_p, align 4
  %no_chg = icmp eq i32 %chg, 0
  br i1 %no_chg, label %print_stutter, label %diff_ret

print_stutter:
  call void @io_write_cstr(i32 1, ptr @.str_stuttering)
  br label %diff_ret

diff_ret:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_eval_view_fp(ptr %scratch_arena, ptr %mod, ptr %view_body, ptr %st) -> i64
; If view_body != null, computes @val_hash(@eval_expr(view_body)) instead of @state_fp.
; -----------------------------------------------------------------------------
define internal i64 @checker_eval_view_fp(ptr %scratch_arena, ptr %mod, ptr %view_body, ptr %st) {
entry:
  %env = alloca %Env, align 8
  %p_used = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_u = load i64, ptr %p_used, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %st)
  %vv = call ptr @eval_expr(ptr %scratch_arena, ptr %env, ptr %view_body)
  %vv_ok = icmp ne ptr %vv, null
  br i1 %vv_ok, label %hash_v, label %fallback

hash_v:
  %vnp = load i64, ptr @g_view_sym_np, align 8
  %v_has_sym = icmp sgt i64 %vnp, 0
  br i1 %v_has_sym, label %hash_v_sym, label %hash_v_plain

hash_v_plain:
  %vh_p = call i64 @val_hash(ptr %vv)
  br label %hash_v_done

hash_v_sym:
  %vslot = alloca ptr, align 8
  store ptr %vv, ptr %vslot, align 8
  %vst = alloca %State, align 8
  %vs0 = getelementptr inbounds %State, ptr %vst, i32 0, i32 0
  store ptr %vslot, ptr %vs0, align 8
  %vs1 = getelementptr inbounds %State, ptr %vst, i32 0, i32 1
  store i32 1, ptr %vs1, align 4
  %vs2 = getelementptr inbounds %State, ptr %vst, i32 0, i32 2
  store i32 0, ptr %vs2, align 4
  %vs3 = getelementptr inbounds %State, ptr %vst, i32 0, i32 3
  store i64 0, ptr %vs3, align 8
  %vs4 = getelementptr inbounds %State, ptr %vst, i32 0, i32 4
  store i64 -1, ptr %vs4, align 8
  %vsf = load ptr, ptr @g_view_sym_sf, align 8
  %vsf_vp = getelementptr inbounds %SymFactor, ptr %vsf, i32 0, i32 0
  %vsf_v = load i32, ptr %vsf_vp, align 4
  %v_is_c2 = icmp eq i32 %vsf_v, 2
  br i1 %v_is_c2, label %hash_v_c2, label %hash_v_orb

hash_v_c2:
  %vh_c2 = call i64 @checker_canon_relabel_fp(ptr %scratch_arena, ptr %vst, ptr %vsf)
  br label %hash_v_done

hash_v_orb:
  %vpa = load ptr, ptr @g_view_sym_pa, align 8
  %vla = load ptr, ptr @g_view_sym_la, align 8
  %vll = load i32, ptr @g_view_sym_ll, align 4
  %vmo = load i32, ptr @g_view_sym_mo, align 4
  %vfp0 = call i64 @state_fp(ptr %vst)
  %vh_orb = call i64 @checker_par_canon_fp(ptr %scratch_arena, ptr %vst, i64 %vfp0, ptr %vpa, ptr %vla, i32 %vll, i32 %vmo, ptr %vsf, i64 %vnp)
  br label %hash_v_done

hash_v_done:
  %vh = phi i64 [ %vh_p, %hash_v_plain ], [ %vh_c2, %hash_v_c2 ], [ %vh_orb, %hash_v_orb ]
  call void @eval_clear_state_cache()
  store i64 %saved_u, ptr %p_used, align 8
  ret i64 %vh

fallback:
  call void @eval_clear_state_cache()
  store i64 %saved_u, ptr %p_used, align 8
  %sfp = call i64 @state_fp(ptr %st)
  ret i64 %sfp
}

; -----------------------------------------------------------------------------
; Open-addressing %FpIdxMap (fp -> state_idx) for state graph recording
; -----------------------------------------------------------------------------
define internal i32 @fpidx_init(ptr %m, i64 %cap_pow2) {
entry:
  %kbytes = shl i64 %cap_pow2, 3
  %vbytes = shl i64 %cap_pow2, 2
  %keys = call ptr @sys_mmap(ptr null, i64 %kbytes, i32 3, i32 4098, i32 -1, i64 0)
  %k_null = icmp eq ptr %keys, null
  br i1 %k_null, label %fail, label %alloc_v
alloc_v:
  %vals = call ptr @sys_mmap(ptr null, i64 %vbytes, i32 3, i32 4098, i32 -1, i64 0)
  %v_null = icmp eq ptr %vals, null
  br i1 %v_null, label %fail_k, label %ok
fail_k:
  call i32 @sys_munmap(ptr %keys, i64 %kbytes)
  ret i32 -1
ok:
  %p0 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %p3 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 3
  store ptr %keys, ptr %p0, align 8
  store ptr %vals, ptr %p1, align 8
  store i64 %cap_pow2, ptr %p2, align 8
  store i64 0, ptr %p3, align 8
  ret i32 0
fail:
  ret i32 -1
}

define internal void @fpidx_free(ptr %m) {
entry:
  %p0 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %keys = load ptr, ptr %p0, align 8
  %vals = load ptr, ptr %p1, align 8
  %cap  = load i64, ptr %p2, align 8
  %kbytes = shl i64 %cap, 3
  %vbytes = shl i64 %cap, 2
  %hk = icmp ne ptr %keys, null
  br i1 %hk, label %uk, label %chk_v
uk:
  call i32 @sys_munmap(ptr %keys, i64 %kbytes)
  br label %chk_v
chk_v:
  %hv = icmp ne ptr %vals, null
  br i1 %hv, label %uv, label %done
uv:
  call i32 @sys_munmap(ptr %vals, i64 %vbytes)
  br label %done
done:
  store ptr null, ptr %p0, align 8
  store ptr null, ptr %p1, align 8
  store i64 0, ptr %p2, align 8
  ret void
}

define internal void @fpidx_grow(ptr %m) {
entry:
  %p0 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %keys = load ptr, ptr %p0, align 8
  %vals = load ptr, ptr %p1, align 8
  %cap  = load i64, ptr %p2, align 8
  %ncap = shl i64 %cap, 1
  %nkbytes = shl i64 %ncap, 3
  %nvbytes = shl i64 %ncap, 2
  %okbytes = shl i64 %cap, 3
  %ovbytes = shl i64 %cap, 2
  %nkeys = call ptr @sys_mmap(ptr null, i64 %nkbytes, i32 3, i32 4098, i32 -1, i64 0)
  %nk_null = icmp eq ptr %nkeys, null
  br i1 %nk_null, label %ret, label %alloc_v
alloc_v:
  %nvals = call ptr @sys_mmap(ptr null, i64 %nvbytes, i32 3, i32 4098, i32 -1, i64 0)
  %nv_null = icmp eq ptr %nvals, null
  br i1 %nv_null, label %fail_k, label %rehash
fail_k:
  call i32 @sys_munmap(ptr %nkeys, i64 %nkbytes)
  br label %ret
rehash:
  %nmask = sub i64 %ncap, 1
  br label %loop
loop:
  %i = phi i64 [ 0, %rehash ], [ %i_n, %next ]
  %vp = getelementptr inbounds i32, ptr %vals, i64 %i
  %vv = load i32, ptr %vp, align 4
  %occ = icmp ne i32 %vv, 0
  br i1 %occ, label %move, label %next
move:
  %kp = getelementptr inbounds i64, ptr %keys, i64 %i
  %kv = load i64, ptr %kp, align 8
  %h = call i64 @hash_mix64(i64 %kv)
  %s0 = and i64 %h, %nmask
  br label %probe
probe:
  %slot = phi i64 [ %s0, %move ], [ %slot_n, %probe_step ]
  %nvp = getelementptr inbounds i32, ptr %nvals, i64 %slot
  %nvv = load i32, ptr %nvp, align 4
  %free = icmp eq i32 %nvv, 0
  br i1 %free, label %put, label %probe_step
probe_step:
  %sl1 = add i64 %slot, 1
  %slot_n = and i64 %sl1, %nmask
  br label %probe
put:
  %nkp = getelementptr inbounds i64, ptr %nkeys, i64 %slot
  store i64 %kv, ptr %nkp, align 8
  store i32 %vv, ptr %nvp, align 4
  br label %next
next:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cap
  br i1 %more, label %loop, label %swap
swap:
  call i32 @sys_munmap(ptr %keys, i64 %okbytes)
  call i32 @sys_munmap(ptr %vals, i64 %ovbytes)
  store ptr %nkeys, ptr %p0, align 8
  store ptr %nvals, ptr %p1, align 8
  store i64 %ncap, ptr %p2, align 8
  br label %ret
ret:
  ret void
}

define internal void @fpidx_put(ptr %m, i64 %fp, i64 %idx) {
entry:
  call void @fpidx_put_mode(ptr %m, i64 %fp, i64 %idx, i32 0)
  ret void
}

define internal void @fpidx_upsert(ptr %m, i64 %fp, i64 %idx) {
entry:
  call void @fpidx_put_mode(ptr %m, i64 %fp, i64 %idx, i32 1)
  ret void
}

define internal void @fpidx_put_mode(ptr %m, i64 %fp, i64 %idx, i32 %mode) {
entry:
  %p3g = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 3
  %p2g = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %cnt_g = load i64, ptr %p3g, align 8
  %cap_g = load i64, ptr %p2g, align 8
  %cap_z = icmp sle i64 %cap_g, 0
  br i1 %cap_z, label %done, label %chk_grow

chk_grow:
  %cnt4 = shl i64 %cnt_g, 2
  %cap3 = mul i64 %cap_g, 3
  %need_grow = icmp sge i64 %cnt4, %cap3
  br i1 %need_grow, label %do_grow, label %start
do_grow:
  call void @fpidx_grow(ptr %m)
  br label %start
start:
  %p0 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %p3 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 3
  %keys = load ptr, ptr %p0, align 8
  %vals = load ptr, ptr %p1, align 8
  %cap  = load i64, ptr %p2, align 8
  %cnt  = load i64, ptr %p3, align 8
  %k_bad = icmp eq ptr %keys, null
  %v_bad = icmp eq ptr %vals, null
  %kv_bad = or i1 %k_bad, %v_bad
  %cap_m1 = sub i64 %cap, 1
  %full0 = icmp sge i64 %cnt, %cap_m1
  %full = or i1 %kv_bad, %full0
  br i1 %full, label %done, label %probe_init

probe_init:
  %nz_fp = icmp eq i64 %fp, 0
  %efp = select i1 %nz_fp, i64 1, i64 %fp
  %h = call i64 @hash_mix64(i64 %efp)
  %slot0 = and i64 %h, %cap_m1
  br label %probe

probe:
  %slot = phi i64 [ %slot0, %probe_init ], [ %slot_n, %step ]
  %vp = getelementptr inbounds i32, ptr %vals, i64 %slot
  %vv = load i32, ptr %vp, align 4
  %empty = icmp eq i32 %vv, 0
  br i1 %empty, label %insert, label %chk_eq

chk_eq:
  %kp = getelementptr inbounds i64, ptr %keys, i64 %slot
  %kv = load i64, ptr %kp, align 8
  %same = icmp eq i64 %kv, %efp
  br i1 %same, label %found, label %step

found:
  %is_up = icmp ne i32 %mode, 0
  br i1 %is_up, label %overwrite, label %done

overwrite:
  %idx1o = add i64 %idx, 1
  %idx1o32 = trunc i64 %idx1o to i32
  store i32 %idx1o32, ptr %vp, align 4
  br label %done

step:
  %s1 = add i64 %slot, 1
  %slot_n = and i64 %s1, %cap_m1
  br label %probe

insert:
  %kp_i = getelementptr inbounds i64, ptr %keys, i64 %slot
  store i64 %efp, ptr %kp_i, align 8
  %idx1 = add i64 %idx, 1
  %idx1_32 = trunc i64 %idx1 to i32
  store i32 %idx1_32, ptr %vp, align 4
  %cnt1 = add i64 %cnt, 1
  store i64 %cnt1, ptr %p3, align 8
  br label %done

done:
  ret void
}


define internal i64 @fpidx_get(ptr %m, i64 %fp) {
entry:
  %p0 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %keys = load ptr, ptr %p0, align 8
  %vals = load ptr, ptr %p1, align 8
  %cap  = load i64, ptr %p2, align 8
  %gk_bad = icmp eq ptr %keys, null
  %gv_bad = icmp eq ptr %vals, null
  %gc_bad = icmp sle i64 %cap, 0
  %g_b1 = or i1 %gk_bad, %gv_bad
  %g_bad = or i1 %g_b1, %gc_bad
  br i1 %g_bad, label %not_found, label %fg_go

fg_go:
  %cap_m1 = sub i64 %cap, 1
  %nz_fp = icmp eq i64 %fp, 0
  %efp = select i1 %nz_fp, i64 1, i64 %fp
  %h = call i64 @hash_mix64(i64 %efp)
  %slot0 = and i64 %h, %cap_m1
  br label %probe

probe:
  %slot = phi i64 [ %slot0, %fg_go ], [ %slot_n, %step ]
  %vp = getelementptr inbounds i32, ptr %vals, i64 %slot
  %vv32 = load i32, ptr %vp, align 4
  %empty = icmp eq i32 %vv32, 0
  br i1 %empty, label %not_found, label %chk_eq

chk_eq:
  %kp = getelementptr inbounds i64, ptr %keys, i64 %slot
  %kv = load i64, ptr %kp, align 8
  %same = icmp eq i64 %kv, %efp
  br i1 %same, label %found, label %step

step:
  %s1 = add i64 %slot, 1
  %slot_n = and i64 %s1, %cap_m1
  br label %probe

found:
  %vv = zext i32 %vv32 to i64
  %idx = sub i64 %vv, 1
  ret i64 %idx

not_found:
  ret i64 -1
}

; -----------------------------------------------------------------------------
; Helper: @checker_dump_dot_file(ptr %path, i64 %num_states, ptr %edge_u, ptr %edge_v, i64 %num_edges)
; Writes Graphviz DOT digraph via raw syscalls (O_WRONLY|O_CREAT|O_TRUNC = 1537).
; -----------------------------------------------------------------------------
define internal void @checker_dump_dot_file(ptr %path, i64 %num_states, ptr %edge_u, ptr %edge_v, i64 %num_edges) {
entry:
  %fd = call i32 @sys_open(ptr %path, i32 1537, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %done, label %write_hdr

write_hdr:
  call void @io_write_cstr(i32 %fd, ptr @.str_dot_hdr)
  %has_e = icmp sgt i64 %num_edges, 0
  br i1 %has_e, label %eloop, label %write_ftr

eloop:
  %i = phi i64 [ 0, %write_hdr ], [ %i_n, %eloop ]
  %up = getelementptr inbounds i32, ptr %edge_u, i64 %i
  %vp = getelementptr inbounds i32, ptr %edge_v, i64 %i
  %u32 = load i32, ptr %up, align 4
  %v32 = load i32, ptr %vp, align 4
  %u = zext i32 %u32 to i64
  %v = zext i32 %v32 to i64
  call void @io_write_cstr(i32 %fd, ptr @.str_dot_node1)
  call void @io_write_i64(i32 %fd, i64 %u)
  call void @io_write_cstr(i32 %fd, ptr @.str_dot_arrow)
  call void @io_write_i64(i32 %fd, i64 %v)
  call void @io_write_cstr(i32 %fd, ptr @.str_dot_semi)
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %num_edges
  br i1 %more, label %eloop, label %write_ftr

write_ftr:
  call void @io_write_cstr(i32 %fd, ptr @.str_dot_ftr)
  call i32 @sys_close(i32 %fd)
  br label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_dump_json_file(ptr %path, ptr %states_arr, i64 %num_states, ptr %edge_u, ptr %edge_v, i64 %num_edges)
; Writes JSON state graph {"states":[...],"edges":[[u,v],...]} via raw syscalls.
; -----------------------------------------------------------------------------
define internal void @checker_dump_json_file(ptr %path, ptr %states_arr, i64 %num_states, ptr %edge_u, ptr %edge_v, i64 %num_edges) {
entry:
  %fd = call i32 @sys_open(ptr %path, i32 1537, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %done, label %write_hdr

write_hdr:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_hdr)
  %has_s = icmp sgt i64 %num_states, 0
  br i1 %has_s, label %sloop, label %write_mid

sloop:
  %si = phi i64 [ 0, %write_hdr ], [ %si_n, %sloop_cont ]
  %sp = getelementptr inbounds ptr, ptr %states_arr, i64 %si
  %st = load ptr, ptr %sp, align 8
  %fp_p = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  %dp_p = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  %pa_p = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  %fp = load i64, ptr %fp_p, align 8
  %dp32 = load i32, ptr %dp_p, align 4
  %dp = sext i32 %dp32 to i64
  %pa = load i64, ptr %pa_p, align 8
  %need_c = icmp sgt i64 %si, 0
  br i1 %need_c, label %s_comma, label %s_body

s_comma:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_comma)
  br label %s_body

s_body:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_st1)
  call void @io_write_i64(i32 %fd, i64 %si)
  call void @io_write_cstr(i32 %fd, ptr @.str_json_st2)
  call void @io_write_i64(i32 %fd, i64 %fp)
  call void @io_write_cstr(i32 %fd, ptr @.str_json_st3)
  call void @io_write_i64(i32 %fd, i64 %dp)
  call void @io_write_cstr(i32 %fd, ptr @.str_json_st4)
  call void @io_write_i64(i32 %fd, i64 %pa)
  call void @io_write_cstr(i32 %fd, ptr @.str_json_st_end)
  br label %sloop_cont

sloop_cont:
  %si_n = add i64 %si, 1
  %smore = icmp slt i64 %si_n, %num_states
  br i1 %smore, label %sloop, label %write_mid

write_mid:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_mid)
  %has_e = icmp sgt i64 %num_edges, 0
  br i1 %has_e, label %eloop, label %write_ftr

eloop:
  %ei = phi i64 [ 0, %write_mid ], [ %ei_n, %eloop_cont ]
  %up = getelementptr inbounds i32, ptr %edge_u, i64 %ei
  %vp = getelementptr inbounds i32, ptr %edge_v, i64 %ei
  %u32 = load i32, ptr %up, align 4
  %v32 = load i32, ptr %vp, align 4
  %u = zext i32 %u32 to i64
  %v = zext i32 %v32 to i64
  %ec = icmp sgt i64 %ei, 0
  br i1 %ec, label %e_comma, label %e_body

e_comma:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_comma)
  br label %e_body

e_body:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_e1)
  call void @io_write_i64(i32 %fd, i64 %u)
  call void @io_write_cstr(i32 %fd, ptr @.str_json_e2)
  call void @io_write_i64(i32 %fd, i64 %v)
  call void @io_write_cstr(i32 %fd, ptr @.str_json_e3)
  br label %eloop_cont

eloop_cont:
  %ei_n = add i64 %ei, 1
  %emore = icmp slt i64 %ei_n, %num_edges
  br i1 %emore, label %eloop, label %write_ftr

write_ftr:
  call void @io_write_cstr(i32 %fd, ptr @.str_json_ftr)
  call i32 @sys_close(i32 %fd)
  br label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_rng_next(ptr %seed_p) -> i64 (SplitMix64 PRNG)
; -----------------------------------------------------------------------------
define internal i64 @checker_rng_next(ptr %seed_p) {
entry:
  %s0 = load i64, ptr %seed_p, align 8
  %s1 = add i64 %s0, -7046029254386353131 ; 0x9e3779b97f4a7c15
  store i64 %s1, ptr %seed_p, align 8
  %r = call i64 @hash_mix64(i64 %s1)
  ret i64 %r
}

; -----------------------------------------------------------------------------
; Helper: @checker_run_simulate(...) -> i32
; TLC -simulate mode: runs @g_sim_num random traces up to depth D (default 100).
; -----------------------------------------------------------------------------
define internal i32 @checker_run_simulate(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %init_node, ptr %next_node, ptr %ac_body, ptr %alias_body) {
entry:
  %rng_p        = alloca i64, align 8
  %init_list    = alloca %StateList, align 8
  %next_list    = alloca %StateList, align 8
  %violated_sym = alloca i32, align 4
  %trace_buf    = alloca %Buf, align 8
  %tot_gen_p    = alloca i64, align 8
  %max_d_p      = alloca i64, align 8

  %seed0 = load i64, ptr @g_seed, align 8
  store i64 %seed0, ptr %rng_p, align 8
  store i32 0, ptr %violated_sym, align 4
  store i64 0, ptr %tot_gen_p, align 8
  store i64 0, ptr %max_d_p, align 8

  %num_traces = load i64, ptr @g_sim_num, align 8
  %p_md = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %cfg_md = load i64, ptr %p_md, align 8
  %has_md = icmp sgt i64 %cfg_md, 0
  %sim_depth = select i1 %has_md, i64 %cfg_md, i64 100
  %p_dl = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %check_dl = load i32, ptr %p_dl, align 4

  call i32 @buf_init(ptr %trace_buf, i64 4096)

  ; Compute initial states once into state_arena
  %il0 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 0
  %il1 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il2 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 2
  store ptr null, ptr %il0, align 8
  store i64 0, ptr %il1, align 8
  store i64 0, ptr %il2, align 8
  %irc = call i32 @eval_init(ptr %state_arena, ptr %mod, ptr %init_node, ptr %init_list)
  %ierr = icmp ne i32 %irc, 0
  br i1 %ierr, label %sim_err_75, label %sim_chk_init

sim_chk_init:
  %init_items = load ptr, ptr %il0, align 8
  %init_len   = load i64, ptr %il1, align 8
  %has_init   = icmp sgt i64 %init_len, 0
  br i1 %has_init, label %trace_loop, label %sim_done

trace_loop:
  %ti = phi i64 [ 0, %sim_chk_init ], [ %ti_n, %trace_next ]
  ; Reset trace_buf len to 0
  %tb_len_p = getelementptr inbounds %Buf, ptr %trace_buf, i32 0, i32 1
  store i64 0, ptr %tb_len_p, align 8

  %r0 = call i64 @checker_rng_next(ptr %rng_p)
  %iidx = urem i64 %r0, %init_len
  %islot = getelementptr inbounds ptr, ptr %init_items, i64 %iidx
  %st0 = load ptr, ptr %islot, align 8
  call i32 @buf_push_ptr(ptr %trace_buf, ptr %st0)
  %g0 = load i64, ptr %tot_gen_p, align 8
  %g1 = add i64 %g0, 1
  store i64 %g1, ptr %tot_gen_p, align 8

  ; Check invariants and initial properties on initial state
  %inv0 = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st0, ptr %violated_sym, i32 1)
  %v0 = icmp eq i32 %inv0, 1
  br i1 %v0, label %sim_inv_viol, label %sim_chk_ip

sim_chk_ip:
  %ip0 = call i32 @checker_check_refine_init(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st0, ptr %violated_sym)
  %ip_v0 = icmp eq i32 %ip0, 1
  br i1 %ip_v0, label %sim_ap_viol, label %sim_chk_ip_inv

sim_chk_ip_inv:
  %ip_i0 = icmp eq i32 %ip0, 2
  br i1 %ip_i0, label %sim_inv_viol, label %sim_chk_ip_err

sim_chk_ip_err:
  %ip_e0 = icmp slt i32 %ip0, 0
  br i1 %ip_e0, label %sim_err_75, label %step_loop

step_loop:
  %step = phi i64 [ 1, %sim_chk_ip_err ], [ %step_n, %step_cont ]
  %cur_st = phi ptr [ %st0, %sim_chk_ip_err ], [ %nxt_copy, %step_cont ]
  %md_c = load i64, ptr %max_d_p, align 8
  %gt_m = icmp sgt i64 %step, %md_c
  %md_n = select i1 %gt_m, i64 %step, i64 %md_c
  store i64 %md_n, ptr %max_d_p, align 8

  %at_lim = icmp sge i64 %step, %sim_depth
  %no_nxt = icmp eq ptr %next_node, null
  %stop_t = or i1 %at_lim, %no_nxt
  br i1 %stop_t, label %trace_next, label %step_eval

step_eval:
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  %nl0 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 0
  %nl1 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 1
  %nl2 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 2
  store ptr null, ptr %nl0, align 8
  store i64 0, ptr %nl1, align 8
  store i64 0, ptr %nl2, align 8
  %nrc = call i32 @eval_next(ptr %scratch_arena, ptr %mod, ptr %cur_st, ptr %next_node, ptr %next_list)
  %nerr = icmp ne i32 %nrc, 0
  br i1 %nerr, label %sim_err_75, label %step_pick

step_pick:
  %nitems = load ptr, ptr %nl0, align 8
  %nlen   = load i64, ptr %nl1, align 8
  %zero_n = icmp sle i64 %nlen, 0
  br i1 %zero_n, label %step_deadlock, label %step_choose

step_deadlock:
  %dl_en = icmp ne i32 %check_dl, 0
  br i1 %dl_en, label %sim_dl_viol, label %trace_next

step_choose:
  %r1 = call i64 @checker_rng_next(ptr %rng_p)
  %nidx = urem i64 %r1, %nlen
  %nslot = getelementptr inbounds ptr, ptr %nitems, i64 %nidx
  %cand = load ptr, ptr %nslot, align 8
  %gs0 = load i64, ptr %tot_gen_p, align 8
  %gs1 = add i64 %gs0, 1
  store i64 %gs1, ptr %tot_gen_p, align 8

  ; Check CONSTRAINT and ACTION_CONSTRAINT
  %crc = call i32 @checker_check_constraints(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cand)
  %c_ok = icmp eq i32 %crc, 1
  br i1 %c_ok, label %step_chk_ac, label %sim_excl_chk

step_chk_ac:
  %has_ac = icmp ne ptr %ac_body, null
  br i1 %has_ac, label %do_sim_ac, label %step_copy

do_sim_ac:
  %acrc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %ac_body, ptr %cur_st, ptr %cand)
  %ac_ok = icmp eq i32 %acrc, 1
  br i1 %ac_ok, label %step_copy, label %sim_excl_chk

sim_excl_chk:
  %sim_ec = call ptr @state_deep_copy_shared(ptr %state_arena, ptr %scratch_arena, ptr %cand)
  %sim_ec_ok = icmp ne ptr %sim_ec, null
  br i1 %sim_ec_ok, label %sim_excl_inv, label %trace_next

sim_excl_inv:
  %sim_ei = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %sim_ec, ptr %violated_sym, i32 0)
  %sim_ev = icmp eq i32 %sim_ei, 1
  br i1 %sim_ev, label %sim_excl_viol, label %sim_excl_ap

sim_excl_ap:
  %sim_eap = call i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cur_st, ptr %sim_ec, ptr %violated_sym)
  %sim_eap_v = icmp eq i32 %sim_eap, 1
  br i1 %sim_eap_v, label %sim_excl_ap_viol, label %sim_excl_ap_chk2

sim_excl_ap_chk2:
  %sim_eap_i = icmp eq i32 %sim_eap, 2
  br i1 %sim_eap_i, label %sim_excl_viol, label %sim_excl_ap_chk3

sim_excl_ap_chk3:
  %sim_eap_e = icmp slt i32 %sim_eap, 0
  br i1 %sim_eap_e, label %sim_err_75, label %trace_next

sim_excl_ap_viol:
  call i32 @buf_push_ptr(ptr %trace_buf, ptr %sim_ec)
  br label %sim_ap_viol

sim_excl_viol:
  call i32 @buf_push_ptr(ptr %trace_buf, ptr %sim_ec)
  br label %sim_inv_viol

step_copy:
  %nxt_copy = call ptr @state_deep_copy_shared(ptr %state_arena, ptr %scratch_arena, ptr %cand)
  call i32 @buf_push_ptr(ptr %trace_buf, ptr %nxt_copy)
  %inv1 = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %nxt_copy, ptr %violated_sym, i32 0)
  %v1 = icmp eq i32 %inv1, 1
  br i1 %v1, label %sim_inv_viol, label %step_chk_ap

step_chk_ap:
  %ap1 = call i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_copy, ptr %violated_sym)
  %ap1_v = icmp eq i32 %ap1, 1
  br i1 %ap1_v, label %sim_ap_viol, label %step_chk_ap2

step_chk_ap2:
  %ap1_i = icmp eq i32 %ap1, 2
  br i1 %ap1_i, label %sim_inv_viol, label %step_chk_ap3

step_chk_ap3:
  %ap1_e = icmp slt i32 %ap1, 0
  br i1 %ap1_e, label %sim_err_75, label %step_cont

step_cont:
  %step_n = add i64 %step, 1
  br label %step_loop

trace_next:
  %ti_n = add i64 %ti, 1
  %t_more = icmp slt i64 %ti_n, %num_traces
  br i1 %t_more, label %trace_loop, label %sim_done

sim_inv_viol:
  %vsym = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  br label %sim_print_trace

sim_ap_viol:
  %avsym = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %avsym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  br label %sim_print_trace

sim_dl_viol:
  call void @checker_tool_start(i64 2114, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @checker_tool_end(i64 2114)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  br label %sim_print_trace

sim_print_trace:
  %sim_rc = phi i32 [ 12, %sim_inv_viol ], [ 13, %sim_ap_viol ], [ 11, %sim_dl_viol ]
  %tb_dp = getelementptr inbounds %Buf, ptr %trace_buf, i32 0, i32 0
  %tb_lp = getelementptr inbounds %Buf, ptr %trace_buf, i32 0, i32 1
  %tarr = load ptr, ptr %tb_dp, align 8
  %tbytes = load i64, ptr %tb_lp, align 8
  %tcnt = ashr i64 %tbytes, 3
  br label %spt_loop

spt_loop:
  %pk = phi i64 [ 0, %sim_print_trace ], [ %pk_n, %spt_loop ]
  %pprev = phi ptr [ null, %sim_print_trace ], [ %pst, %spt_loop ]
  %psl = getelementptr inbounds ptr, ptr %tarr, i64 %pk
  %pst = load ptr, ptr %psl, align 8
  %pnum = add i64 %pk, 1
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %pnum)
  %is1 = icmp eq i64 %pnum, 1
  %hdr = select i1 %is1, ptr @.str_state_init, ptr @.str_state_action
  call void @io_write_cstr(i32 1, ptr %hdr)
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %pprev, ptr %pst)
  call void @io_write_nl(i32 1)
  %pk_n = add i64 %pk, 1
  %pmore = icmp slt i64 %pk_n, %tcnt
  br i1 %pmore, label %spt_loop, label %sim_ret_err

sim_ret_err:
  %eg = load i64, ptr %tot_gen_p, align 8
  %ed = load i64, ptr %max_d_p, align 8
  call void @checker_print_stats(i64 %eg, i64 %eg, i64 0, i64 %ed)
  call void @buf_free(ptr %trace_buf)
  ret i32 %sim_rc

sim_done:
  call void @io_write_cstr(i32 1, ptr @.str_completed)
  call void @io_write_cstr(i32 1, ptr @.str_sim_done)
  call void @io_write_i64(i32 1, i64 %num_traces)
  call void @io_write_nl(i32 1)
  %fg = load i64, ptr %tot_gen_p, align 8
  %fd = load i64, ptr %max_d_p, align 8
  call void @checker_print_stats(i64 %fg, i64 %fg, i64 0, i64 %fd)
  call void @buf_free(ptr %trace_buf)
  ret i32 0

sim_err_75:
  call void @buf_free(ptr %trace_buf)
  ret i32 75
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg,
;                                     ptr %cur_st, ptr %nxt_st, ptr %out_sym) -> i32
; Evaluates safety action properties ([][A]_v or []P where P is non-temporal)
; from cfg->prop_syms on transition (cur_st -> nxt_st).
; Returns 0 = ok, 1 = violated (*out_sym set), -1 = eval error.
; -----------------------------------------------------------------------------
define internal i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_st, ptr %out_sym) {
entry:
  %rinit_p = alloca ptr, align 8
  %rnext_p = alloca ptr, align 8
  %syn_node = alloca %AstNode, align 8
  %p_props = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %p_num   = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %props   = load ptr, ptr %p_props, align 8
  %num     = load i64, ptr %p_num, align 8
  %has     = icmp sgt i64 %num, 0
  br i1 %has, label %ap_init, label %ok

ap_init:
  %ap_wbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ap_wbuf, i64 64)
  br label %loop

loop:
  %i = phi i64 [ 0, %ap_init ], [ %i_n, %cont ]
  %sp = getelementptr inbounds i32, ptr %props, i64 %i
  %sym = load i32, ptr %sp, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %op_null = icmp eq ptr %op, null
  br i1 %op_null, label %cont, label %chk_body

chk_body:
  %bp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %body = load ptr, ptr %bp, align 8
  %b_null = icmp eq ptr %body, null
  br i1 %b_null, label %cont, label %ap_expand

ap_expand:
  %ap_wlenp = getelementptr inbounds %Buf, ptr %ap_wbuf, i32 0, i32 1
  store i64 0, ptr %ap_wlenp, align 8
  %ap_erc = call i32 @checker_expand_prop(ptr %scratch_arena, ptr %mod, ptr %body, ptr %ap_wbuf, i32 0)
  %ap_wbytes = load i64, ptr %ap_wlenp, align 8
  %ap_wcnt = lshr i64 %ap_wbytes, 3
  %ap_whas = icmp sgt i64 %ap_wcnt, 0
  br i1 %ap_whas, label %ap_item_loop, label %cont

ap_item_loop:
  %ai = phi i64 [ 0, %ap_expand ], [ %ai_n, %ap_item_next ]
  %ap_wdat = load ptr, ptr %ap_wbuf, align 8
  %ai_p = getelementptr inbounds ptr, ptr %ap_wdat, i64 %ai
  %body_u = load ptr, ptr %ai_p, align 8
  %b_flp = getelementptr inbounds %AstNode, ptr %body_u, i32 0, i32 3
  %b_fl = load i32, ptr %b_flp, align 4
  %b_lbl = and i32 %b_fl, 131072
  %b_is_lbl = icmp ne i32 %b_lbl, 0
  br i1 %b_is_lbl, label %ap_item_next, label %chk_box_run

chk_box_run:
  %bk_p = getelementptr inbounds %AstNode, ptr %body_u, i32 0, i32 0
  %bo_p = getelementptr inbounds %AstNode, ptr %body_u, i32 0, i32 1
  %bk = load i32, ptr %bk_p, align 4
  %bo = load i32, ptr %bo_p, align 4
  ; AST_TEMPORAL = 46, UOP_BOX = 8
  %is_t = icmp eq i32 %bk, 46
  %is_b = icmp eq i32 %bo, 8
  %is_box = and i1 %is_t, %is_b
  br i1 %is_box, label %chk_inner, label %chk_refine

chk_refine:
  ; Refinement / spec-conjunction property (e.g. PROPERTY M!Spec or Init /\ [][Next]_v)
  %r41 = icmp eq i32 %bk, 41
  %r4  = icmp eq i32 %bk, 4
  %r12 = icmp eq i32 %bk, 12
  %rb11 = icmp eq i32 %bk, 11
  %rb1 = icmp eq i32 %bo, 1
  %rband = and i1 %rb11, %rb1
  %rf1 = or i1 %r41, %r4
  %rf2 = or i1 %rf1, %r12
  %rf = or i1 %rf2, %rband
  br i1 %rf, label %do_refine, label %ap_item_next

do_refine:
  %is41 = icmp eq i32 %bk, 41
  br i1 %is41, label %chk_ap_41_spec, label %refine_resolve

chk_ap_41_spec:
  %ap_iv_p = getelementptr inbounds %AstNode, ptr %body_u, i32 0, i32 4
  %ap_iv = load i64, ptr %ap_iv_p, align 8
  %ap_msym = trunc i64 %ap_iv to i32
  %ap_spec_sym = call i32 @intern_str(ptr @.str_nm_spec, i64 4)
  %ap_is_spec = icmp eq i32 %ap_msym, %ap_spec_sym
  br i1 %ap_is_spec, label %refine_eval, label %refine_resolve

refine_resolve:
  store ptr null, ptr %rinit_p, align 8
  store ptr null, ptr %rnext_p, align 8
  %rrc = call i32 @eval_resolve_spec(ptr %mod, i32 %sym, ptr %rinit_p, ptr %rnext_p)
  %rok = icmp eq i32 %rrc, 0
  br i1 %rok, label %refine_next, label %ap_item_next

refine_next:
  %rn = load ptr, ptr %rnext_p, align 8
  %rn_null = icmp eq ptr %rn, null
  br i1 %rn_null, label %ap_item_next, label %refine_eval

refine_eval:
  %rp_u = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %rsu = load i64, ptr %rp_u, align 8
  %rrc2 = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %body_u, ptr %cur_st, ptr %nxt_st)
  call void @eval_clear_state_cache()
  store i64 %rsu, ptr %rp_u, align 8
  %r_passed = icmp eq i32 %rrc2, 1
  br i1 %r_passed, label %ap_item_next, label %refine_chk_err

refine_chk_err:
  %r_is_f = icmp eq i32 %rrc2, 0
  br i1 %r_is_f, label %violated, label %err

chk_inner:
  %ip = getelementptr inbounds %AstNode, ptr %body_u, i32 0, i32 5
  %inner = load ptr, ptr %ip, align 8
  %in_null = icmp eq ptr %inner, null
  br i1 %in_null, label %ap_item_next, label %chk_not_liveness

chk_not_liveness:
  %skip = call i1 @checker_has_temporal(ptr %mod, ptr %inner, i32 0)
  br i1 %skip, label %ap_item_next, label %chk_has_prime_ap

chk_has_prime_ap:
  ; Pure state-level []P (zero primes) is checked ONCE per distinct state in @checker_check_invariants!
  %ap_hp = call i1 @checker_has_prime(ptr %mod, ptr %inner, i32 0)
  br i1 %ap_hp, label %do_eval, label %ap_item_next

do_eval:
  %p_u = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %p_u, align 8
  %rc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %inner, ptr %cur_st, ptr %nxt_st)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_u, align 8
  %passed = icmp eq i32 %rc, 1
  br i1 %passed, label %ap_item_next, label %chk_viol

chk_viol:
  %is_f = icmp eq i32 %rc, 0
  br i1 %is_f, label %violated_box, label %err

violated_box:
  call void @buf_free(ptr %ap_wbuf)
  store i32 %sym, ptr %out_sym, align 4
  %box_hp = call i1 @checker_has_prime(ptr %mod, ptr %inner, i32 0)
  %box_rc = select i1 %box_hp, i32 1, i32 2
  ret i32 %box_rc

violated:
  call void @buf_free(ptr %ap_wbuf)
  store i32 %sym, ptr %out_sym, align 4
  ret i32 1

err:
  call void @buf_free(ptr %ap_wbuf)
  ret i32 -1

ap_item_next:
  %ai_n = add i64 %ai, 1
  %ai_more = icmp slt i64 %ai_n, %ap_wcnt
  br i1 %ai_more, label %ap_item_loop, label %cont

cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %num
  br i1 %more, label %loop, label %ap_done

ap_done:
  call void @buf_free(ptr %ap_wbuf)
  br label %ok

ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_extract_fairness(ptr %mod, ptr %node, ptr %fair_arr, ptr %fair_cnt_p, i32 %depth)
; Recursively extracts WF_v(A) (op=10) and SF_v(A) (op=11) from SPECIFICATION.
; -----------------------------------------------------------------------------
define internal void @checker_extract_fairness(ptr %sc, ptr %mod, ptr %node, ptr %fair_arr, ptr %fair_cnt_p, i32 %depth) {
entry:
  %env_q = alloca %Env, align 8
  %qlen_p = alloca i64, align 8
  %n_null = icmp eq ptr %node, null
  %too_d  = icmp sgt i32 %depth, 16
  %stop = or i1 %n_null, %too_d
  br i1 %stop, label %done, label %chk_kind

chk_kind:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  switch i32 %k, label %done [
    i32 46, label %k_temporal
    i32 12, label %k_and_list
    i32 11, label %k_binary
    i32 4,  label %k_ident
    i32 20, label %k_quant
  ]

k_quant:
  ; \A b0, b1, ... : WF_v(A) / SF_v(A) (supports multi-bound & multi-var!)
  %is_fa = icmp eq i32 %o, 1
  %qcp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qcnt = load i64, ptr %qcp, align 8
  %is_1b = icmp sgt i64 %qcnt, 0
  %q_ok = and i1 %is_fa, %is_1b
  br i1 %q_ok, label %kq_eval, label %done

kq_eval:
  %qip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qitems = load ptr, ptr %qip, align 8
  %qbnd = load ptr, ptr %qitems, align 8
  %qdom_p = getelementptr inbounds %AstNode, ptr %qbnd, i32 0, i32 5
  %qdom = load ptr, ptr %qdom_p, align 8
  %qbc_p = getelementptr inbounds %AstNode, ptr %qbnd, i32 0, i32 9
  %qbc = load i64, ptr %qbc_p, align 8
  %qb_hi = icmp sgt i64 %qbc, 0
  br i1 %qb_hi, label %kq_sym_it, label %kq_sym_op

kq_sym_it:
  %qbit_p = getelementptr inbounds %AstNode, ptr %qbnd, i32 0, i32 8
  %qbit = load ptr, ptr %qbit_p, align 8
  %qbs1 = load i32, ptr %qbit, align 4
  br label %kq_sym_ok

kq_sym_op:
  %qbop_p = getelementptr inbounds %AstNode, ptr %qbnd, i32 0, i32 1
  %qbs2 = load i32, ptr %qbop_p, align 4
  br label %kq_sym_ok

kq_sym_ok:
  %qbsym = phi i32 [ %qbs1, %kq_sym_it ], [ %qbs2, %kq_sym_op ]
  call void @checker_init_env(ptr %env_q, ptr %mod, ptr null)
  %dv = call ptr @eval_expr(ptr %sc, ptr %env_q, ptr %qdom)
  %dv_ok = icmp ne ptr %dv, null
  br i1 %dv_ok, label %kq_arr, label %done

kq_arr:
  %qarr = call ptr @val_set_to_array(ptr %sc, ptr %dv, ptr %qlen_p)
  %qlen = load i64, ptr %qlen_p, align 8
  %qhas = icmp sgt i64 %qlen, 0
  br i1 %qhas, label %kq_loop_init, label %done

kq_loop_init:
  %qbp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbody0 = load ptr, ptr %qbp, align 8
  %dq = add i32 %depth, 1
  %q_more_mv = icmp sgt i64 %qbc, 1
  br i1 %q_more_mv, label %kq_clone_mv, label %kq_chk_more_b

kq_clone_mv:
  ; Multi-var AST_BOUND (e.g. \A n, o \in Node : ...): peel items[0] and keep items[1..qbc-1]
  %qbnd2 = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %qbnd2, ptr %qbnd, i64 64)
  %qbit_src_p = getelementptr inbounds %AstNode, ptr %qbnd, i32 0, i32 8
  %qbit_src = load ptr, ptr %qbit_src_p, align 8
  %qbit_nxt = getelementptr inbounds i32, ptr %qbit_src, i64 1
  %qbc_nxt = sub i64 %qbc, 1
  %qb2_ip = getelementptr inbounds %AstNode, ptr %qbnd2, i32 0, i32 8
  %qb2_cp = getelementptr inbounds %AstNode, ptr %qbnd2, i32 0, i32 9
  store ptr %qbit_nxt, ptr %qb2_ip, align 8
  store i64 %qbc_nxt, ptr %qb2_cp, align 8
  %qitems_sz = shl i64 %qcnt, 3
  %qitems2 = call ptr @arena_alloc(ptr %sc, i64 %qitems_sz)
  call ptr @rt_memcpy(ptr %qitems2, ptr %qitems, i64 %qitems_sz)
  store ptr %qbnd2, ptr %qitems2, align 8
  %qrest_mv = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %qrest_mv, ptr %node, i64 64)
  %qrm_ip = getelementptr inbounds %AstNode, ptr %qrest_mv, i32 0, i32 8
  store ptr %qitems2, ptr %qrm_ip, align 8
  br label %kq_loop_go

kq_chk_more_b:
  %q_more_b = icmp sgt i64 %qcnt, 1
  br i1 %q_more_b, label %kq_clone_rest, label %kq_use_body

kq_clone_rest:
  %qrest_n = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %qrest_n, ptr %node, i64 64)
  %qr_ip = getelementptr inbounds %AstNode, ptr %qrest_n, i32 0, i32 8
  %qr_cp = getelementptr inbounds %AstNode, ptr %qrest_n, i32 0, i32 9
  %qr_it = getelementptr inbounds ptr, ptr %qitems, i64 1
  %qr_c1 = sub i64 %qcnt, 1
  store ptr %qr_it, ptr %qr_ip, align 8
  store i64 %qr_c1, ptr %qr_cp, align 8
  br label %kq_loop_go

kq_use_body:
  br label %kq_loop_go

kq_loop_go:
  %qbody = phi ptr [ %qrest_mv, %kq_clone_mv ], [ %qrest_n, %kq_clone_rest ], [ %qbody0, %kq_use_body ]
  br label %kq_loop

kq_loop:
  %qi = phi i64 [ 0, %kq_loop_go ], [ %qi_n, %kq_loop ]
  %qelp = getelementptr inbounds ptr, ptr %qarr, i64 %qi
  %qel = load ptr, ptr %qelp, align 8
  %subst_b = call ptr @checker_subst_ast(ptr %sc, ptr %qbody, i32 %qbsym, ptr %qel, i32 0)
  call void @checker_extract_fairness(ptr %sc, ptr %mod, ptr %subst_b, ptr %fair_arr, ptr %fair_cnt_p, i32 %dq)
  %qi_n = add i64 %qi, 1
  %qmore = icmp slt i64 %qi_n, %qlen
  br i1 %qmore, label %kq_loop, label %done

k_temporal:
  %is_wf = icmp eq i32 %o, 10
  %is_sf = icmp eq i32 %o, 11
  %is_f  = or i1 %is_wf, %is_sf
  br i1 %is_f, label %add_fair, label %done

add_fair:
  %cnt = load i32, ptr %fair_cnt_p, align 4
  %fit = icmp slt i32 %cnt, 32
  br i1 %fit, label %do_add, label %done

do_add:
  %c64 = sext i32 %cnt to i64
  %fs = getelementptr inbounds %FairSpec, ptr %fair_arr, i64 %c64
  %fp0 = getelementptr inbounds %FairSpec, ptr %fs, i32 0, i32 0
  %fp2 = getelementptr inbounds %FairSpec, ptr %fs, i32 0, i32 2
  %fp3 = getelementptr inbounds %FairSpec, ptr %fs, i32 0, i32 3
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %act = load ptr, ptr %c0p, align 8
  %vars = load ptr, ptr %c1p, align 8
  store i32 %o, ptr %fp0, align 4
  store ptr %act, ptr %fp2, align 8
  store ptr %vars, ptr %fp3, align 8
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %fair_cnt_p, align 4
  br label %done

k_and_list:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %icnt = load i64, ptr %cp, align 8
  %has_i = icmp sgt i64 %icnt, 0
  br i1 %has_i, label %al_loop, label %done

al_loop:
  %ai = phi i64 [ 0, %k_and_list ], [ %ai_n, %al_loop ]
  %as = getelementptr inbounds ptr, ptr %items, i64 %ai
  %an = load ptr, ptr %as, align 8
  %d1 = add i32 %depth, 1
  call void @checker_extract_fairness(ptr %sc, ptr %mod, ptr %an, ptr %fair_arr, ptr %fair_cnt_p, i32 %d1)
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %icnt
  br i1 %amore, label %al_loop, label %done

k_binary:
  %is_and = icmp eq i32 %o, 1
  br i1 %is_and, label %bin_and, label %done

bin_and:
  %bc0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc0 = load ptr, ptr %bc0p, align 8
  %bc1 = load ptr, ptr %bc1p, align 8
  %d2 = add i32 %depth, 1
  call void @checker_extract_fairness(ptr %sc, ptr %mod, ptr %bc0, ptr %fair_arr, ptr %fair_cnt_p, i32 %d2)
  call void @checker_extract_fairness(ptr %sc, ptr %mod, ptr %bc1, ptr %fair_arr, ptr %fair_cnt_p, i32 %d2)
  br label %done

k_ident:
  %iop = call ptr @module_find_op(ptr %mod, i32 %o)
  %iop_null = icmp eq ptr %iop, null
  br i1 %iop_null, label %done, label %ki_rec

ki_rec:
  %ibp = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %ibp, align 8
  %d3 = add i32 %depth, 1
  call void @checker_extract_fairness(ptr %sc, ptr %mod, ptr %ib, ptr %fair_arr, ptr %fair_cnt_p, i32 %d3)
  br label %done

done:
  ret void
}

; Callback for checking ENABLED <<A>>_v at state u (handles SYMMETRY quotient edges):
; ctx = [ scratch_arena(ptr), mod(ptr), fv(ptr), v_u(ptr), u_fp(i64), enabled_flag(i64) ]
define internal i1 @checker_cfg_has_liveness(ptr %arena, ptr %mod, ptr %cfg) {
entry:
  %wbuf = alloca %Buf, align 8
  %p_props = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %p_pnum  = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %props   = load ptr, ptr %p_props, align 8
  %pnum    = load i64, ptr %p_pnum, align 8
  %has_pr  = icmp sgt i64 %pnum, 0
  br i1 %has_pr, label %init_w, label %ret_no

init_w:
  call i32 @buf_init(ptr %wbuf, i64 64)
  %wlenp = getelementptr inbounds %Buf, ptr %wbuf, i32 0, i32 1
  br label %ploop

ploop:
  %pi = phi i64 [ 0, %init_w ], [ %pi_n, %pnext ]
  %psp = getelementptr inbounds i32, ptr %props, i64 %pi
  %psym = load i32, ptr %psp, align 4
  %pop = call ptr @module_find_op(ptr %mod, i32 %psym)
  %pop_n = icmp eq ptr %pop, null
  br i1 %pop_n, label %pnext, label %pbody_chk

pbody_chk:
  %pbp = getelementptr inbounds %AstNode, ptr %pop, i32 0, i32 5
  %pb = load ptr, ptr %pbp, align 8
  %pb_n = icmp eq ptr %pb, null
  br i1 %pb_n, label %pnext, label %pexp

pexp:
  store i64 0, ptr %wlenp, align 8
  %erc = call i32 @checker_expand_prop(ptr %arena, ptr %mod, ptr %pb, ptr %wbuf, i32 0)
  %wbytes = load i64, ptr %wlenp, align 8
  %wcnt = lshr i64 %wbytes, 3
  %whas = icmp sgt i64 %wcnt, 0
  br i1 %whas, label %iloop, label %pnext

iloop:
  %ii = phi i64 [ 0, %pexp ], [ %ii_n, %inext ]
  %wdat = load ptr, ptr %wbuf, align 8
  %ip = getelementptr inbounds ptr, ptr %wdat, i64 %ii
  %inode = load ptr, ptr %ip, align 8
  %sn = call ptr @checker_simplify_temporal(ptr %arena, ptr %mod, ptr %inode)
  %ht = call i1 @checker_has_temporal(ptr %mod, ptr %sn, i32 0)
  br i1 %ht, label %chk_box, label %inext

chk_box:
  %sk = load i32, ptr %sn, align 4
  %sop_p = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 1
  %sop = load i32, ptr %sop_p, align 4
  %is_box = icmp eq i32 %sk, 46
  %is_o8 = icmp eq i32 %sop, 8
  %both_b = and i1 %is_box, %is_o8
  br i1 %both_b, label %chk_box_in, label %ret_yes_free

chk_box_in:
  %bc0_p = getelementptr inbounds %AstNode, ptr %sn, i32 0, i32 5
  %bc0 = load ptr, ptr %bc0_p, align 8
  %in_ht = call i1 @checker_has_temporal(ptr %mod, ptr %bc0, i32 0)
  br i1 %in_ht, label %ret_yes_free, label %inext

inext:
  %ii_n = add i64 %ii, 1
  %imore = icmp slt i64 %ii_n, %wcnt
  br i1 %imore, label %iloop, label %pnext

pnext:
  %pi_n = add i64 %pi, 1
  %pmore = icmp slt i64 %pi_n, %pnum
  br i1 %pmore, label %ploop, label %ret_no_free

ret_yes_free:
  call void @buf_free(ptr %wbuf)
  ret i1 true

ret_no_free:
  call void @buf_free(ptr %wbuf)
  br label %ret_no

ret_no:
  ret i1 false
}

define internal i32 @checker_fair_en_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %env_u = alloca %Env, align 8
  %env_n = alloca %Env, align 8
  %p_fv = getelementptr inbounds i64, ptr %ctx, i64 2
  %fv_i = load i64, ptr %p_fv, align 8
  %fv = inttoptr i64 %fv_i to ptr
  %has_fv = icmp ne ptr %fv, null
  br i1 %has_fv, label %chk_fv, label %chk_fp

chk_fv:
  %p_ust = getelementptr inbounds i64, ptr %ctx, i64 3
  %ust_i = load i64, ptr %p_ust, align 8
  %ust_v = inttoptr i64 %ust_i to ptr
  %ust_ok = icmp ne ptr %ust_v, null
  br i1 %ust_ok, label %eval_vn, label %chk_fp

eval_vn:
  %p_sc = getelementptr inbounds i64, ptr %ctx, i64 0
  %p_mod = getelementptr inbounds i64, ptr %ctx, i64 1
  %sc_i = load i64, ptr %p_sc, align 8
  %mod_i = load i64, ptr %p_mod, align 8
  %sc = inttoptr i64 %sc_i to ptr
  %mod = inttoptr i64 %mod_i to ptr
  call void @checker_init_env(ptr %env_u, ptr %mod, ptr %ust_v)
  %v_u = call ptr @eval_expr(ptr %sc, ptr %env_u, ptr %fv)
  %vu_ok = icmp ne ptr %v_u, null
  br i1 %vu_ok, label %eval_vn_nxt, label %eval_err_cb

eval_vn_nxt:
  call void @checker_init_env(ptr %env_n, ptr %mod, ptr %nxt_st)
  %v_n = call ptr @eval_expr(ptr %sc, ptr %env_n, ptr %fv)
  %vn_ok = icmp ne ptr %v_n, null
  br i1 %vn_ok, label %cmp_v, label %eval_err_cb

eval_err_cb:
  %p_fl_e = getelementptr inbounds i64, ptr %ctx, i64 5
  store i64 -1, ptr %p_fl_e, align 8
  ret i32 1

cmp_v:
  %veq = call i32 @val_eq(ptr %v_u, ptr %v_n)
  %vce = call i32 @val_take_cmp_err()
  %vce_nz = icmp ne i32 %vce, 0
  br i1 %vce_nz, label %eval_err_cb, label %cmp_v_ok

cmp_v_ok:
  %vdiff = icmp eq i32 %veq, 0
  br i1 %vdiff, label %hit, label %no_hit

chk_fp:
  %p_ufp = getelementptr inbounds i64, ptr %ctx, i64 4
  %ufp = load i64, ptr %p_ufp, align 8
  %nfp = call i64 @state_fp(ptr %nxt_st)
  %fdiff = icmp ne i64 %nfp, %ufp
  br i1 %fdiff, label %hit, label %no_hit

hit:
  %p_fl = getelementptr inbounds i64, ptr %ctx, i64 5
  store i64 1, ptr %p_fl, align 8
  ret i32 1

no_hit:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_scc_is_fair(...) -> i32 (1 if SCC satisfies all WF/SF specs)
; -----------------------------------------------------------------------------
define internal i32 @checker_scc_is_fair(
    ptr %scratch_arena, ptr %mod, ptr %states_arr,
    ptr %adj_off, ptr %adj_to,
    ptr %scc_nodes, i64 %scc_sz, ptr %in_scc,
    ptr %fair_arr, i32 %fair_cnt) {
entry:
  store i64 0, ptr @g_fair_wit_cnt, align 8
  %stut = alloca %AstNode, align 8
  %en_ctx = alloca [6 x i64], align 8
  %env_vu = alloca %Env, align 8
  %has_f = icmp sgt i32 %fair_cnt, 0
  br i1 %has_f, label %setup, label %is_fair

setup:
  %st_z0 = getelementptr inbounds i64, ptr %stut, i64 0
  %st_z1 = getelementptr inbounds i64, ptr %stut, i64 1
  %st_z2 = getelementptr inbounds i64, ptr %stut, i64 2
  %st_z3 = getelementptr inbounds i64, ptr %stut, i64 3
  %st_z4 = getelementptr inbounds i64, ptr %stut, i64 4
  %st_z5 = getelementptr inbounds i64, ptr %stut, i64 5
  %st_z6 = getelementptr inbounds i64, ptr %stut, i64 6
  %st_z7 = getelementptr inbounds i64, ptr %stut, i64 7
  store i64 0, ptr %st_z0, align 8
  store i64 0, ptr %st_z1, align 8
  store i64 0, ptr %st_z2, align 8
  store i64 0, ptr %st_z3, align 8
  store i64 0, ptr %st_z4, align 8
  store i64 0, ptr %st_z5, align 8
  store i64 0, ptr %st_z6, align 8
  store i64 0, ptr %st_z7, align 8
  %st_k = getelementptr inbounds %AstNode, ptr %stut, i32 0, i32 0
  %st_o = getelementptr inbounds %AstNode, ptr %stut, i32 0, i32 1
  %st_c0 = getelementptr inbounds %AstNode, ptr %stut, i32 0, i32 5
  %st_c1 = getelementptr inbounds %AstNode, ptr %stut, i32 0, i32 6
  store i32 45, ptr %st_k, align 4 ; AST_STUTTER
  store i32 1, ptr %st_o, align 4  ; <<A>>_v
  %fc64 = sext i32 %fair_cnt to i64
  br label %f_loop

f_loop:
  %fi = phi i64 [ 0, %setup ], [ %fi_n, %f_cont ]
  %fs = getelementptr inbounds %FairSpec, ptr %fair_arr, i64 %fi
  %fk_p = getelementptr inbounds %FairSpec, ptr %fs, i32 0, i32 0
  %fa_p = getelementptr inbounds %FairSpec, ptr %fs, i32 0, i32 2
  %fv_p = getelementptr inbounds %FairSpec, ptr %fs, i32 0, i32 3
  %fk = load i32, ptr %fk_p, align 4
  %fa = load ptr, ptr %fa_p, align 8
  %fv = load ptr, ptr %fv_p, align 8
  store ptr %fa, ptr %st_c0, align 8
  store ptr %fv, ptr %st_c1, align 8

  ; Check:
  ; - has_internal_action: some edge (u -> w) with u, w in SCC satisfies <<A>>_v
  ; - all_enabled: every u in SCC has some outgoing edge (u -> w) in full graph satisfying <<A>>_v
  ; - some_enabled: some u in SCC has some outgoing edge (u -> w) in full graph satisfying <<A>>_v
  br label %u_loop

u_loop:
  %ui = phi i64 [ 0, %f_loop ], [ %ui_n, %u_cont ]
  %has_int = phi i1 [ false, %f_loop ], [ %has_int_n, %u_cont ]
  %all_en  = phi i1 [ true, %f_loop ],  [ %all_en_n, %u_cont ]
  %some_en = phi i1 [ false, %f_loop ], [ %some_en_n, %u_cont ]

  %un_p = getelementptr inbounds i64, ptr %scc_nodes, i64 %ui
  %u = load i64, ptr %un_p, align 8
  %ust_p = getelementptr inbounds ptr, ptr %states_arr, i64 %u
  %ust = load ptr, ptr %ust_p, align 8

  %ao0_p = getelementptr inbounds i64, ptr %adj_off, i64 %u
  %u1 = add i64 %u, 1
  %ao1_p = getelementptr inbounds i64, ptr %adj_off, i64 %u1
  %e_start = load i64, ptr %ao0_p, align 8
  %e_end   = load i64, ptr %ao1_p, align 8
  %has_e = icmp slt i64 %e_start, %e_end
  br i1 %has_e, label %e_loop, label %u_no_e

u_no_e:
  br label %u_chk_fb

e_loop:
  %ei = phi i64 [ %e_start, %u_loop ], [ %ei_n, %e_cont ]
  %u_en = phi i1 [ false, %u_loop ], [ %u_en_n, %e_cont ]
  %u_int = phi i1 [ %has_int, %u_loop ], [ %u_int_n, %e_cont ]
  %wp = getelementptr inbounds i32, ptr %adj_to, i64 %ei
  %w32 = load i32, ptr %wp, align 4
  %w = zext i32 %w32 to i64
  %wst_p = getelementptr inbounds ptr, ptr %states_arr, i64 %w
  %wst = load ptr, ptr %wst_p, align 8

  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %p_su, align 8
  %arc_a = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %fa, ptr %ust, ptr %wst)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %arca_err = icmp slt i32 %arc_a, 0
  br i1 %arca_err, label %ret_fair_err, label %e_chk_a_ok

e_chk_a_ok:
  %arca_t = icmp eq i32 %arc_a, 1
  br i1 %arca_t, label %e_eval_stut, label %e_act_false

e_eval_stut:
  %arc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %stut, ptr %ust, ptr %wst)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %arc_err = icmp slt i32 %arc, 0
  br i1 %arc_err, label %ret_fair_err, label %e_chk_act

ret_fair_err:
  ret i32 -1

e_chk_act:
  %act_ok = icmp eq i32 %arc, 1
  br i1 %act_ok, label %e_act_true, label %e_act_false

e_act_true:
  %in_p = getelementptr inbounds i8, ptr %in_scc, i64 %w
  %in_v = load i8, ptr %in_p, align 1
  %w_in = icmp ne i8 %in_v, 0
  %not_u_int = xor i1 %u_int, true
  %rec_wit = and i1 %w_in, %not_u_int
  br i1 %rec_wit, label %e_rec_wit, label %e_act_done

e_rec_wit:
  %fw_cnt = load i64, ptr @g_fair_wit_cnt, align 8
  %fw_ok = icmp slt i64 %fw_cnt, 64
  br i1 %fw_ok, label %e_store_wit, label %e_act_done

e_store_wit:
  %fw_up = getelementptr inbounds [64 x i64], ptr @g_fair_wit_u, i64 0, i64 %fw_cnt
  %fw_vp = getelementptr inbounds [64 x i64], ptr @g_fair_wit_v, i64 0, i64 %fw_cnt
  store i64 %u, ptr %fw_up, align 8
  store i64 %w, ptr %fw_vp, align 8
  %fw_cnt_n = add i64 %fw_cnt, 1
  store i64 %fw_cnt_n, ptr @g_fair_wit_cnt, align 8
  br label %e_act_done

e_act_done:
  %u_int_t = or i1 %u_int, %w_in
  br label %e_cont

e_act_false:
  br label %e_cont

e_cont:
  %u_en_n  = phi i1 [ true, %e_act_done ], [ %u_en, %e_act_false ]
  %u_int_n = phi i1 [ %u_int_t, %e_act_done ], [ %u_int, %e_act_false ]
  %ei_n = add i64 %ei, 1
  %e_more = icmp slt i64 %ei_n, %e_end
  br i1 %e_more, label %e_loop, label %u_after_e

u_after_e:
  br label %u_chk_fb

u_chk_fb:
  %u_en_e = phi i1 [ false, %u_no_e ], [ %u_en_n, %u_after_e ]
  %has_int_e = phi i1 [ %has_int, %u_no_e ], [ %u_int_n, %u_after_e ]
  %need_fb = xor i1 %u_en_e, true
  br i1 %need_fb, label %u_do_fb, label %u_cont

u_do_fb:
  ; Fallback: directly test ENABLED <<A>>_v via @eval_next_cb (essential under SYMMETRY where adj_to holds canonicalized targets)
  %p_su_fb = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su_fb = load i64, ptr %p_su_fb, align 8
  %u_fp_fb = call i64 @state_fp(ptr %ust)
  %ec0 = getelementptr inbounds i64, ptr %en_ctx, i64 0
  %ec1 = getelementptr inbounds i64, ptr %en_ctx, i64 1
  %ec2 = getelementptr inbounds i64, ptr %en_ctx, i64 2
  %ec3 = getelementptr inbounds i64, ptr %en_ctx, i64 3
  %ec4 = getelementptr inbounds i64, ptr %en_ctx, i64 4
  %ec5 = getelementptr inbounds i64, ptr %en_ctx, i64 5
  %sc_pi = ptrtoint ptr %scratch_arena to i64
  %mod_pi = ptrtoint ptr %mod to i64
  %fv_pi = ptrtoint ptr %fv to i64
  %vu_pi = ptrtoint ptr %ust to i64
  store i64 %sc_pi, ptr %ec0, align 8
  store i64 %mod_pi, ptr %ec1, align 8
  store i64 %fv_pi, ptr %ec2, align 8
  store i64 %vu_pi, ptr %ec3, align 8
  store i64 %u_fp_fb, ptr %ec4, align 8
  store i64 0, ptr %ec5, align 8
  %old_au_fb = call i32 @eval_set_allow_unassigned(i32 1)
  %fb_nn = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %fa, ptr %ust, ptr @checker_fair_en_cb, ptr %en_ctx)
  call i32 @eval_set_allow_unassigned(i32 %old_au_fb)
  call void @eval_clear_state_cache()
  store i64 %su_fb, ptr %p_su_fb, align 8
  %fb_err = icmp slt i64 %fb_nn, 0
  br i1 %fb_err, label %ret_fair_err, label %u_fb_ok

u_fb_ok:
  %fb_hit = load i64, ptr %ec5, align 8
  %fb_hit_err = icmp slt i64 %fb_hit, 0
  br i1 %fb_hit_err, label %ret_fair_err, label %u_fb_ok2

u_fb_ok2:
  %u_en_fb = icmp ne i64 %fb_hit, 0
  br label %u_cont

u_cont:
  %u_en_fin  = phi i1 [ %u_en_e, %u_chk_fb ], [ %u_en_fb, %u_fb_ok2 ]
  %has_int_n = phi i1 [ %has_int_e, %u_chk_fb ], [ %has_int_e, %u_fb_ok2 ]
  %all_en_n  = and i1 %all_en, %u_en_fin
  %some_en_n = or i1 %some_en, %u_en_fin
  %ui_n = add i64 %ui, 1
  %u_more = icmp slt i64 %ui_n, %scc_sz
  br i1 %u_more, label %u_loop, label %f_check

f_check:
  ; If action occurred inside SCC, fairness is satisfied
  br i1 %has_int_n, label %f_cont, label %f_check_en

f_check_en:
  ; WF (10): violated if all_en_n is true; SF (11): violated if some_en_n is true
  %is_wf = icmp eq i32 %fk, 10
  %unfair = select i1 %is_wf, i1 %all_en_n, i1 %some_en_n
  br i1 %unfair, label %not_fair, label %f_cont

f_cont:
  %fi_n = add i64 %fi, 1
  %f_more = icmp slt i64 %fi_n, %fc64
  br i1 %f_more, label %f_loop, label %is_fair

is_fair:
  ret i32 1

not_fair:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_print_lasso(ptr %scratch_arena, ptr %mod, ptr %alias_body,
;                              ptr %states_arr, i64 %entry_idx,
;                              ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V)
; Prints shortest prefix State 1..J to entry_idx, then cycle inside SCC back to J.
; -----------------------------------------------------------------------------
define internal void @checker_print_action_hdr(ptr %sc, ptr %mod, ptr %prev_st, ptr %cur_st) {
entry:
  %has_prev = icmp ne ptr %prev_st, null
  %anext = load ptr, ptr @g_cur_next_node, align 8
  %has_next = icmp ne ptr %anext, null
  %can_find = and i1 %has_prev, %has_next
  br i1 %can_find, label %try_find, label %anon

try_find:
  %act_sym_p = alloca i32, align 4
  %act_ln_p  = alloca i64, align 8
  %sp_col1_p = alloca i32, align 4
  %sp_ln2_p  = alloca i32, align 4
  %sp_col2_p = alloca i32, align 4
  %afound = call i1 @checker_find_action(ptr %sc, ptr %mod, ptr %anext, ptr %prev_st, ptr %cur_st, ptr %act_sym_p, ptr %act_ln_p)
  br i1 %afound, label %named, label %anon

named:
  %asym_v = load i32, ptr %act_sym_p, align 4
  %aln_v  = load i64, ptr %act_ln_p, align 8
  %amn_p  = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %amn_v  = load i32, ptr %amn_p, align 4
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr1)
  call void @checker_print_sym(i32 1, i32 %asym_v)
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr2)
  call void @io_write_i64(i32 1, i64 %aln_v)
  %aop_sp = call ptr @module_find_op(ptr %mod, i32 %asym_v)
  %has_aop = icmp ne ptr %aop_sp, null
  br i1 %has_aop, label %try_span, label %named_tail

try_span:
  %sp_ok = call i32 @ast_get_span(ptr %aop_sp, ptr %sp_col1_p, ptr %sp_ln2_p, ptr %sp_col2_p)
  %has_sp = icmp ne i32 %sp_ok, 0
  br i1 %has_sp, label %print_span, label %named_tail

print_span:
  %sc1_32 = load i32, ptr %sp_col1_p, align 4
  %sl2_32 = load i32, ptr %sp_ln2_p, align 4
  %sc2_32 = load i32, ptr %sp_col2_p, align 4
  %sc1 = sext i32 %sc1_32 to i64
  %sl2 = sext i32 %sl2_32 to i64
  %sc2 = sext i32 %sc2_32 to i64
  call void @io_write_cstr(i32 1, ptr @.str_span_col1)
  call void @io_write_i64(i32 1, i64 %sc1)
  call void @io_write_cstr(i32 1, ptr @.str_span_to)
  call void @io_write_i64(i32 1, i64 %sl2)
  call void @io_write_cstr(i32 1, ptr @.str_span_col1)
  call void @io_write_i64(i32 1, i64 %sc2)
  br label %named_tail

named_tail:
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr3)
  call void @checker_print_sym(i32 1, i32 %amn_v)
  call void @io_write_cstr(i32 1, ptr @.str_act_hdr4)
  ret void

anon:
  call void @io_write_cstr(i32 1, ptr @.str_state_action)
  ret void
}

define internal i1 @checker_scc_bfs_path(
    ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V,
    i64 %start, i64 %target, ptr %out_path,
    ptr %vis, ptr %par, ptr %q) {
entry:
  %s_ok0 = icmp sge i64 %start, 0
  %s_ok1 = icmp slt i64 %start, %V
  %t_ok0 = icmp sge i64 %target, 0
  %t_ok1 = icmp slt i64 %target, %V
  %ok0 = and i1 %s_ok0, %s_ok1
  %ok1 = and i1 %t_ok0, %t_ok1
  %ok = and i1 %ok0, %ok1
  br i1 %ok, label %init, label %ret_false

init:
  ; Zero vis[0..V-1]
  br label %z_loop

z_loop:
  %zi = phi i64 [ 0, %init ], [ %zi_n, %z_loop ]
  %zp = getelementptr inbounds i8, ptr %vis, i64 %zi
  store i8 0, ptr %zp, align 1
  %zi_n = add i64 %zi, 1
  %z_more = icmp slt i64 %zi_n, %V
  br i1 %z_more, label %z_loop, label %bfs_setup

bfs_setup:
  ; Mark start visited only when target != start so self-cycles are found
  %same = icmp eq i64 %start, %target
  br i1 %same, label %push_start, label %mark_start

mark_start:
  %vsp = getelementptr inbounds i8, ptr %vis, i64 %start
  store i8 1, ptr %vsp, align 1
  br label %push_start

push_start:
  store i64 %start, ptr %q, align 8
  br label %bfs_loop

bfs_loop:
  %head = phi i64 [ 0, %push_start ], [ %head_n, %bfs_next_u ]
  %tail = phi i64 [ 1, %push_start ], [ %tail_u, %bfs_next_u ]
  %has_q = icmp slt i64 %head, %tail
  br i1 %has_q, label %pop_u, label %ret_false

pop_u:
  %up = getelementptr inbounds i64, ptr %q, i64 %head
  %u = load i64, ptr %up, align 8
  %head_n = add i64 %head, 1
  %ao0p = getelementptr inbounds i64, ptr %adj_off, i64 %u
  %u1 = add i64 %u, 1
  %ao1p = getelementptr inbounds i64, ptr %adj_off, i64 %u1
  %es = load i64, ptr %ao0p, align 8
  %ee = load i64, ptr %ao1p, align 8
  %has_e = icmp slt i64 %es, %ee
  br i1 %has_e, label %e_loop, label %e_none

e_none:
  br label %bfs_next_u

e_loop:
  %ei = phi i64 [ %es, %pop_u ], [ %ei_n, %e_cont ]
  %tail_c = phi i64 [ %tail, %pop_u ], [ %tail_n, %e_cont ]
  %wp = getelementptr inbounds i32, ptr %adj_to, i64 %ei
  %w32 = load i32, ptr %wp, align 4
  %w = zext i32 %w32 to i64
  %inp = getelementptr inbounds i8, ptr %in_scc, i64 %w
  %inv = load i8, ptr %inp, align 1
  %w_scc = icmp ne i8 %inv, 0
  br i1 %w_scc, label %chk_target, label %e_skip

chk_target:
  %hit = icmp eq i64 %w, %target
  br i1 %hit, label %found, label %chk_vis

chk_vis:
  %vwp = getelementptr inbounds i8, ptr %vis, i64 %w
  %vw = load i8, ptr %vwp, align 1
  %unvis = icmp eq i8 %vw, 0
  br i1 %unvis, label %enq_w, label %e_skip

enq_w:
  store i8 1, ptr %vwp, align 1
  %pwp = getelementptr inbounds i64, ptr %par, i64 %w
  store i64 %u, ptr %pwp, align 8
  %qtp = getelementptr inbounds i64, ptr %q, i64 %tail_c
  store i64 %w, ptr %qtp, align 8
  %tail_inc = add i64 %tail_c, 1
  br label %e_cont

e_skip:
  br label %e_cont

e_cont:
  %tail_n = phi i64 [ %tail_inc, %enq_w ], [ %tail_c, %e_skip ]
  %ei_n = add i64 %ei, 1
  %more_e = icmp slt i64 %ei_n, %ee
  br i1 %more_e, label %e_loop, label %bfs_next_u

bfs_next_u:
  %tail_u = phi i64 [ %tail, %e_none ], [ %tail_n, %e_cont ]
  br label %bfs_loop

found:
  %tmp = alloca %Buf, align 8
  call i32 @buf_init(ptr %tmp, i64 256)
  call i32 @buf_push_i64(ptr %tmp, i64 %target)
  br label %rec_walk

rec_walk:
  %cur = phi i64 [ %u, %found ], [ %pcur, %rec_push ]
  %at_start = icmp eq i64 %cur, %start
  br i1 %at_start, label %rec_rev, label %rec_push

rec_push:
  call i32 @buf_push_i64(ptr %tmp, i64 %cur)
  %pcur_p = getelementptr inbounds i64, ptr %par, i64 %cur
  %pcur = load i64, ptr %pcur_p, align 8
  br label %rec_walk

rec_rev:
  %td_p = getelementptr inbounds %Buf, ptr %tmp, i32 0, i32 0
  %tl_p = getelementptr inbounds %Buf, ptr %tmp, i32 0, i32 1
  %tdata = load ptr, ptr %td_p, align 8
  %tbytes = load i64, ptr %tl_p, align 8
  %tlen = ashr i64 %tbytes, 3
  %has_t = icmp sgt i64 %tlen, 0
  br i1 %has_t, label %rev_loop, label %rev_done

rev_loop:
  %ri = phi i64 [ 0, %rec_rev ], [ %ri_n, %rev_loop ]
  %rm1 = sub i64 %tlen, 1
  %rpos = sub i64 %rm1, %ri
  %rp = getelementptr inbounds i64, ptr %tdata, i64 %rpos
  %rv = load i64, ptr %rp, align 8
  call i32 @buf_push_i64(ptr %out_path, i64 %rv)
  %ri_n = add i64 %ri, 1
  %rmore = icmp slt i64 %ri_n, %tlen
  br i1 %rmore, label %rev_loop, label %rev_done

rev_done:
  call void @buf_free(ptr %tmp)
  ret i1 true

ret_false:
  ret i1 false
}

define internal void @checker_print_lasso(
    ptr %scratch_arena, ptr %mod, ptr %alias_body,
    ptr %states_arr, i64 %entry_idx,
    ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V) {
entry:
  ; 1. Collect prefix from init to entry_idx via parent_idx
  %pref_buf = alloca %Buf, align 8
  %cyc_buf  = alloca %Buf, align 8
  call i32 @buf_init(ptr %pref_buf, i64 4096)
  call i32 @buf_init(ptr %cyc_buf, i64 4096)
  br label %p_walk

p_walk:
  %cur = phi i64 [ %entry_idx, %entry ], [ %par, %p_step ]
  %ok = icmp sge i64 %cur, 0
  br i1 %ok, label %p_step, label %p_find_stop

p_step:
  call i32 @buf_push_i64(ptr %pref_buf, i64 %cur)
  %sp = getelementptr inbounds ptr, ptr %states_arr, i64 %cur
  %st = load ptr, ptr %sp, align 8
  %pp = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  %par = load i64, ptr %pp, align 8
  br label %p_walk

p_find_stop:
  %pd_p = getelementptr inbounds %Buf, ptr %pref_buf, i32 0, i32 0
  %pl_p = getelementptr inbounds %Buf, ptr %pref_buf, i32 0, i32 1
  %pdata = load ptr, ptr %pd_p, align 8
  %pbytes = load i64, ptr %pl_p, align 8
  %plen = ashr i64 %pbytes, 3
  %plen_m1 = sub i64 %plen, 1
  %has_in_scc = icmp ne ptr %in_scc, null
  %has_pref = icmp sgt i64 %plen, 0
  %can_scan = and i1 %has_in_scc, %has_pref
  br i1 %can_scan, label %p_scan_scc, label %p_print_init

p_scan_scc:
  %si = phi i64 [ 0, %p_find_stop ], [ %si_n, %p_scan_next ]
  %spos = sub i64 %plen_m1, %si
  %sip = getelementptr inbounds i64, ptr %pdata, i64 %spos
  %ssidx = load i64, ptr %sip, align 8
  %sin_p = getelementptr inbounds i8, ptr %in_scc, i64 %ssidx
  %sin_v = load i8, ptr %sin_p, align 1
  %in_cyc = icmp ne i8 %sin_v, 0
  br i1 %in_cyc, label %p_print_init, label %p_scan_next

p_scan_next:
  %si_n = add i64 %si, 1
  %s_more = icmp slt i64 %si_n, %plen
  br i1 %s_more, label %p_scan_scc, label %p_print_init

p_print_init:
  %p_stop = phi i64 [ %plen_m1, %p_find_stop ], [ %si, %p_scan_scc ], [ %plen_m1, %p_scan_next ]
  %print_len = add i64 %p_stop, 1
  %lpos = sub i64 %plen_m1, %p_stop
  %lp = getelementptr inbounds i64, ptr %pdata, i64 %lpos
  %loop_entry = load i64, ptr %lp, align 8
  %has_p0 = icmp sgt i64 %print_len, 0
  br i1 %has_p0, label %p_loop, label %print_back_fallback

p_loop:
  %k = phi i64 [ 0, %p_print_init ], [ %k_n, %p_loop_next ]
  %prev = phi ptr [ null, %p_print_init ], [ %pst, %p_loop_next ]
  %pos = sub i64 %plen_m1, %k
  %ip = getelementptr inbounds i64, ptr %pdata, i64 %pos
  %sidx = load i64, ptr %ip, align 8
  %psl = getelementptr inbounds ptr, ptr %states_arr, i64 %sidx
  %pst = load ptr, ptr %psl, align 8
  %snum = add i64 %k, 1
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %snum)
  %is1 = icmp eq i64 %snum, 1
  br i1 %is1, label %p_hdr_init, label %p_hdr_act

p_hdr_init:
  call void @io_write_cstr(i32 1, ptr @.str_state_init)
  br label %p_body

p_hdr_act:
  call void @checker_print_action_hdr(ptr %scratch_arena, ptr %mod, ptr %prev, ptr %pst)
  br label %p_body

p_body:
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %prev, ptr %pst)
  call void @io_write_nl(i32 1)
  br label %p_loop_next

p_loop_next:
  %k_n = add i64 %k, 1
  %pmore = icmp slt i64 %k_n, %print_len
  br i1 %pmore, label %p_loop, label %build_cycle

build_cycle:
  %v_ok = icmp sgt i64 %V, 0
  %adj_ok = icmp ne ptr %adj_off, null
  %can_cyc = and i1 %v_ok, %adj_ok
  %can_cyc2 = and i1 %can_cyc, %has_in_scc
  br i1 %can_cyc2, label %alloc_bfs, label %print_back_fallback

alloc_bfs:
  ; Allocate vis (V), covered (V), par (8*V), q (8*V) via sys_mmap_shared
  %v_al = add i64 %V, 7
  %v_aln = and i64 %v_al, -8
  %v8 = mul i64 %V, 8
  %tot0 = add i64 %v_aln, %v_aln
  %tot1 = add i64 %tot0, %v8
  %tot_bytes = add i64 %tot1, %v8
  %bfs_mem = call ptr @sys_mmap_shared(i64 %tot_bytes)
  %mem_bad = icmp eq ptr %bfs_mem, null
  br i1 %mem_bad, label %print_back_fallback, label %bfs_init_ptrs

bfs_init_ptrs:
  %vis_p = getelementptr inbounds i8, ptr %bfs_mem, i64 0
  %cov_p = getelementptr inbounds i8, ptr %bfs_mem, i64 %v_aln
  %par_p = getelementptr inbounds i8, ptr %bfs_mem, i64 %tot0
  %q_p   = getelementptr inbounds i8, ptr %bfs_mem, i64 %tot1
  %le_cov = getelementptr inbounds i8, ptr %cov_p, i64 %loop_entry
  store i8 1, ptr %le_cov, align 1
  %fw_cnt = load i64, ptr @g_fair_wit_cnt, align 8
  %has_fw = icmp sgt i64 %fw_cnt, 0
  br i1 %has_fw, label %phase_a, label %phase_b_prep

phase_a:
  %fi = phi i64 [ 0, %bfs_init_ptrs ], [ %fi_n, %pa_next ]
  %pa_cur = phi i64 [ %loop_entry, %bfs_init_ptrs ], [ %pa_cur_n, %pa_next ]
  %wup = getelementptr inbounds [64 x i64], ptr @g_fair_wit_u, i64 0, i64 %fi
  %wvp = getelementptr inbounds [64 x i64], ptr @g_fair_wit_v, i64 0, i64 %fi
  %wu = load i64, ptr %wup, align 8
  %wv = load i64, ptr %wvp, align 8
  %wu_ok = icmp slt i64 %wu, %V
  %wv_ok = icmp slt i64 %wv, %V
  %w_bounds = and i1 %wu_ok, %wv_ok
  br i1 %w_bounds, label %pa_chk_scc, label %pa_skip

pa_chk_scc:
  %wui_p = getelementptr inbounds i8, ptr %in_scc, i64 %wu
  %wvi_p = getelementptr inbounds i8, ptr %in_scc, i64 %wv
  %wui = load i8, ptr %wui_p, align 1
  %wvi = load i8, ptr %wvi_p, align 1
  %wu_scc = icmp ne i8 %wui, 0
  %wv_scc = icmp ne i8 %wvi, 0
  %w_scc = and i1 %wu_scc, %wv_scc
  br i1 %w_scc, label %pa_reach_wu, label %pa_skip

pa_reach_wu:
  %need_path = icmp ne i64 %pa_cur, %wu
  br i1 %need_path, label %pa_bfs, label %pa_push_wv

pa_bfs:
  %cl_p0 = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 1
  %prev_cb = load i64, ptr %cl_p0, align 8
  %prev_cl = ashr i64 %prev_cb, 3
  %pa_found = call i1 @checker_scc_bfs_path(ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V, i64 %pa_cur, i64 %wu, ptr %cyc_buf, ptr %vis_p, ptr %par_p, ptr %q_p)
  br i1 %pa_found, label %pa_mark_cov, label %pa_skip

pa_mark_cov:
  %cd_p0 = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 0
  %cdata0 = load ptr, ptr %cd_p0, align 8
  %new_cb0 = load i64, ptr %cl_p0, align 8
  %new_cl0 = ashr i64 %new_cb0, 3
  %mc_ok = icmp slt i64 %prev_cl, %new_cl0
  br i1 %mc_ok, label %pa_cov_loop, label %pa_push_wv

pa_cov_loop:
  %mci = phi i64 [ %prev_cl, %pa_mark_cov ], [ %mci_n, %pa_cov_loop ]
  %mc_ep = getelementptr inbounds i64, ptr %cdata0, i64 %mci
  %mc_e = load i64, ptr %mc_ep, align 8
  %mc_cp = getelementptr inbounds i8, ptr %cov_p, i64 %mc_e
  store i8 1, ptr %mc_cp, align 1
  %mci_n = add i64 %mci, 1
  %mc_more = icmp slt i64 %mci_n, %new_cl0
  br i1 %mc_more, label %pa_cov_loop, label %pa_push_wv

pa_push_wv:
  call i32 @buf_push_i64(ptr %cyc_buf, i64 %wv)
  %wv_cp = getelementptr inbounds i8, ptr %cov_p, i64 %wv
  store i8 1, ptr %wv_cp, align 1
  br label %pa_next

pa_skip:
  br label %pa_next

pa_next:
  %pa_cur_n = phi i64 [ %wv, %pa_push_wv ], [ %pa_cur, %pa_skip ]
  %fi_n = add i64 %fi, 1
  %pa_more = icmp slt i64 %fi_n, %fw_cnt
  br i1 %pa_more, label %phase_a, label %phase_b_prep

phase_b_prep:
  %pb_start_cur = phi i64 [ %loop_entry, %bfs_init_ptrs ], [ %pa_cur_n, %pa_next ]
  br label %phase_b

phase_b:
  %vi = phi i64 [ 0, %phase_b_prep ], [ %vi_n, %pb_next ]
  %pb_cur = phi i64 [ %pb_start_cur, %phase_b_prep ], [ %pb_cur_n, %pb_next ]
  %cl_p1 = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 1
  %cb1 = load i64, ptr %cl_p1, align 8
  %cl1 = ashr i64 %cb1, 3
  %under_cap = icmp slt i64 %cl1, 256
  br i1 %under_cap, label %pb_chk_v, label %phase_c

pb_chk_v:
  %vin_p = getelementptr inbounds i8, ptr %in_scc, i64 %vi
  %vin = load i8, ptr %vin_p, align 1
  %v_in_scc = icmp ne i8 %vin, 0
  br i1 %v_in_scc, label %pb_chk_cov, label %pb_skip

pb_chk_cov:
  %vcov_p = getelementptr inbounds i8, ptr %cov_p, i64 %vi
  %vcov = load i8, ptr %vcov_p, align 1
  %v_uncov = icmp eq i8 %vcov, 0
  br i1 %v_uncov, label %pb_bfs, label %pb_skip

pb_bfs:
  %pb_found = call i1 @checker_scc_bfs_path(ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V, i64 %pb_cur, i64 %vi, ptr %cyc_buf, ptr %vis_p, ptr %par_p, ptr %q_p)
  br i1 %pb_found, label %pb_mark_cov, label %pb_skip

pb_mark_cov:
  %cd_p1 = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 0
  %cdata1 = load ptr, ptr %cd_p1, align 8
  %new_cb1 = load i64, ptr %cl_p1, align 8
  %new_cl1 = ashr i64 %new_cb1, 3
  %mc_ok1 = icmp slt i64 %cl1, %new_cl1
  br i1 %mc_ok1, label %pb_cov_loop, label %pb_next

pb_cov_loop:
  %mci1 = phi i64 [ %cl1, %pb_mark_cov ], [ %mci1_n, %pb_cov_loop ]
  %mc1_ep = getelementptr inbounds i64, ptr %cdata1, i64 %mci1
  %mc1_e = load i64, ptr %mc1_ep, align 8
  %mc1_cp = getelementptr inbounds i8, ptr %cov_p, i64 %mc1_e
  store i8 1, ptr %mc1_cp, align 1
  %mci1_n = add i64 %mci1, 1
  %mc1_more = icmp slt i64 %mci1_n, %new_cl1
  br i1 %mc1_more, label %pb_cov_loop, label %pb_next

pb_skip:
  br label %pb_next

pb_next:
  %pb_cur_n = phi i64 [ %vi, %pb_mark_cov ], [ %vi, %pb_cov_loop ], [ %pb_cur, %pb_skip ]
  %vi_n = add i64 %vi, 1
  %pb_more = icmp slt i64 %vi_n, %V
  br i1 %pb_more, label %phase_b, label %phase_c

phase_c:
  %pc_cur = phi i64 [ %pb_cur, %phase_b ], [ %pb_cur_n, %pb_next ]
  %cl_pc = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 1
  %cb_pc = load i64, ptr %cl_pc, align 8
  %cl_val = ashr i64 %cb_pc, 3
  %cyc_empty = icmp eq i64 %cl_val, 0
  %not_at_le = icmp ne i64 %pc_cur, %loop_entry
  %need_close = or i1 %cyc_empty, %not_at_le
  br i1 %need_close, label %pc_bfs, label %print_cycle

pc_bfs:
  call i1 @checker_scc_bfs_path(ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V, i64 %pc_cur, i64 %loop_entry, ptr %cyc_buf, ptr %vis_p, ptr %par_p, ptr %q_p)
  br label %print_cycle

print_cycle:
  %cd_fin_p = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 0
  %cl_fin_p = getelementptr inbounds %Buf, ptr %cyc_buf, i32 0, i32 1
  %cdata = load ptr, ptr %cd_fin_p, align 8
  %cbytes = load i64, ptr %cl_fin_p, align 8
  %clen = ashr i64 %cbytes, 3
  %has_cyc = icmp sgt i64 %clen, 0
  br i1 %has_cyc, label %c_prep, label %c_fallback

c_prep:
  %le_st_p = getelementptr inbounds ptr, ptr %states_arr, i64 %loop_entry
  %le_st = load ptr, ptr %le_st_p, align 8
  %clen_m1 = sub i64 %clen, 1
  %has_mid = icmp sgt i64 %clen_m1, 0
  br i1 %has_mid, label %c_loop, label %c_back

c_loop:
  %ci = phi i64 [ 0, %c_prep ], [ %ci_n, %c_loop ]
  %cprev = phi ptr [ %le_st, %c_prep ], [ %cst, %c_loop ]
  %cip = getelementptr inbounds i64, ptr %cdata, i64 %ci
  %csidx = load i64, ptr %cip, align 8
  %csl = getelementptr inbounds ptr, ptr %states_arr, i64 %csidx
  %cst = load ptr, ptr %csl, align 8
  %csnum0 = add i64 %print_len, 1
  %csnum = add i64 %csnum0, %ci
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %csnum)
  call void @checker_print_action_hdr(ptr %scratch_arena, ptr %mod, ptr %cprev, ptr %cst)
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %cprev, ptr %cst)
  call void @io_write_nl(i32 1)
  %ci_n = add i64 %ci, 1
  %cmore = icmp slt i64 %ci_n, %clen_m1
  br i1 %cmore, label %c_loop, label %c_back

c_back:
  %back_prev = phi ptr [ %le_st, %c_prep ], [ %cst, %c_loop ]
  call void @io_write_cstr(i32 1, ptr @.str_back_to1)
  call void @io_write_i64(i32 1, i64 %print_len)
  call void @checker_print_action_hdr(ptr %scratch_arena, ptr %mod, ptr %back_prev, ptr %le_st)
  call i32 @sys_munmap(ptr %bfs_mem, i64 %tot_bytes)
  br label %done

c_fallback:
  call i32 @sys_munmap(ptr %bfs_mem, i64 %tot_bytes)
  br label %print_back_fallback

print_back_fallback:
  %fb_num = phi i64 [ %plen, %p_print_init ], [ %print_len, %build_cycle ], [ %print_len, %alloc_bfs ], [ %print_len, %c_fallback ]
  call void @io_write_cstr(i32 1, ptr @.str_back_to1)
  call void @io_write_i64(i32 1, i64 %fb_num)
  call void @io_write_cstr(i32 1, ptr @.str_back_to2)
  br label %done

done:
  call void @buf_free(ptr %cyc_buf)
  call void @buf_free(ptr %pref_buf)
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_liveness(...) -> i32 (0 = all pass, 13 = liveness violated)
; Builds CSR graph from (edge_u, edge_v), extracts WF/SF from SPECIFICATION,
; and checks []<>P, P ~> Q, <>P, <>[]P via Tarjan SCC + fairness!
; -----------------------------------------------------------------------------
; Helper: simplify idempotent nested temporal operators (mch#504):
;   []([]X) -> []X, <>(<>X) -> <>X, <>[]<>X -> []<>X, []<>[]X -> <>[]X
define internal ptr @checker_simplify_temporal(ptr %sc, ptr %mod, ptr %node) {
entry:
  br label %loop

loop:
  %cur = phi ptr [ %node, %entry ], [ %next, %retry ]
  %is_null = icmp eq ptr %cur, null
  br i1 %is_null, label %done, label %chk_t

chk_t:
  %k = load i32, ptr %cur, align 4
  %is_10 = icmp eq i32 %k, 10
  br i1 %is_10, label %chk_not, label %chk_bin_or

chk_not:
  %p_nop = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %nop = load i32, ptr %p_nop, align 4
  %is_not = icmp eq i32 %nop, 1
  br i1 %is_not, label %chk_not_c0, label %done

chk_not_c0:
  %p_nc0 = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 5
  %nc0 = load ptr, ptr %p_nc0, align 8
  %nc0_ok = icmp ne ptr %nc0, null
  br i1 %nc0_ok, label %chk_not_c0k, label %done

chk_not_c0k:
  %nc0_k = load i32, ptr %nc0, align 4
  %nc0_10 = icmp eq i32 %nc0_k, 10
  br i1 %nc0_10, label %chk_dbl_not, label %chk_not_t46

chk_dbl_not:
  %p_nc0o = getelementptr inbounds %AstNode, ptr %nc0, i32 0, i32 1
  %nc0o = load i32, ptr %p_nc0o, align 4
  %is_dn = icmp eq i32 %nc0o, 1
  br i1 %is_dn, label %do_dbl_not, label %done

do_dbl_not:
  %p_nc1 = getelementptr inbounds %AstNode, ptr %nc0, i32 0, i32 5
  %nc1 = load ptr, ptr %p_nc1, align 8
  br label %retry_with_nc1

chk_not_t46:
  %nc0_46 = icmp eq i32 %nc0_k, 46
  br i1 %nc0_46, label %chk_not_bd, label %done

chk_not_bd:
  %p_nbo = getelementptr inbounds %AstNode, ptr %nc0, i32 0, i32 1
  %nbo = load i32, ptr %p_nbo, align 4
  %nb_box = icmp eq i32 %nbo, 8
  %nb_dia = icmp eq i32 %nbo, 9
  %nb_bd = or i1 %nb_box, %nb_dia
  br i1 %nb_bd, label %push_not_in, label %done

push_not_in:
  %p_nbc0 = getelementptr inbounds %AstNode, ptr %nc0, i32 0, i32 5
  %nbc0 = load ptr, ptr %p_nbc0, align 8
  %not_in = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memset(ptr %not_in, i8 0, i64 64)
  %nik = getelementptr inbounds %AstNode, ptr %not_in, i32 0, i32 0
  %nio = getelementptr inbounds %AstNode, ptr %not_in, i32 0, i32 1
  %nic = getelementptr inbounds %AstNode, ptr %not_in, i32 0, i32 5
  store i32 10, ptr %nik, align 4
  store i32 1, ptr %nio, align 4
  store ptr %nbc0, ptr %nic, align 8
  %not_in_s = call ptr @checker_simplify_temporal(ptr %sc, ptr %mod, ptr %not_in)
  %flipped_op = select i1 %nb_box, i32 9, i32 8
  %dual = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memset(ptr %dual, i8 0, i64 64)
  %dk2 = getelementptr inbounds %AstNode, ptr %dual, i32 0, i32 0
  %do2 = getelementptr inbounds %AstNode, ptr %dual, i32 0, i32 1
  %dc2 = getelementptr inbounds %AstNode, ptr %dual, i32 0, i32 5
  store i32 46, ptr %dk2, align 4
  store i32 %flipped_op, ptr %do2, align 4
  store ptr %not_in_s, ptr %dc2, align 8
  br label %retry_with_dual

chk_bin_or:
  %is_b11 = icmp eq i32 %k, 11
  br i1 %is_b11, label %chk_bo_or, label %chk_46

chk_bo_or:
  %p_bop = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %is_or2 = icmp eq i32 %bop, 2
  br i1 %is_or2, label %chk_or_cf, label %chk_46

chk_or_cf:
  %p_orl = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 5
  %p_orr = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 6
  %orl = load ptr, ptr %p_orl, align 8
  %orr = load ptr, ptr %p_orr, align 8
  %orl_cf = call i1 @checker_is_const_false_expr(ptr %sc, ptr %mod, ptr %orl)
  br i1 %orl_cf, label %retry_with_orr, label %chk_orr_cf

chk_orr_cf:
  %orr_cf = call i1 @checker_is_const_false_expr(ptr %sc, ptr %mod, ptr %orr)
  br i1 %orr_cf, label %retry_with_orl, label %chk_or_dia

chk_or_dia:
  %orl_dc = call ptr @checker_tchild(ptr %orl, i32 9)
  %orr_dc = call ptr @checker_tchild(ptr %orr, i32 9)
  %orl_is_d = icmp ne ptr %orl_dc, null
  %orr_is_d = icmp ne ptr %orr_dc, null
  %both_dia = and i1 %orl_is_d, %orr_is_d
  br i1 %both_dia, label %merge_dia_or, label %chk_46

merge_dia_or:
  %or_in = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memset(ptr %or_in, i8 0, i64 64)
  %oik = getelementptr inbounds %AstNode, ptr %or_in, i32 0, i32 0
  %oio = getelementptr inbounds %AstNode, ptr %or_in, i32 0, i32 1
  %oic0 = getelementptr inbounds %AstNode, ptr %or_in, i32 0, i32 5
  %oic1 = getelementptr inbounds %AstNode, ptr %or_in, i32 0, i32 6
  store i32 11, ptr %oik, align 4
  store i32 2, ptr %oio, align 4
  store ptr %orl_dc, ptr %oic0, align 8
  store ptr %orr_dc, ptr %oic1, align 8
  %dia_merged = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memset(ptr %dia_merged, i8 0, i64 64)
  %dmk = getelementptr inbounds %AstNode, ptr %dia_merged, i32 0, i32 0
  %dmo = getelementptr inbounds %AstNode, ptr %dia_merged, i32 0, i32 1
  %dmc0 = getelementptr inbounds %AstNode, ptr %dia_merged, i32 0, i32 5
  store i32 46, ptr %dmk, align 4
  store i32 9, ptr %dmo, align 4
  store ptr %or_in, ptr %dmc0, align 8
  br label %retry_with_dm

retry_with_orr:
  br label %retry

retry_with_orl:
  br label %retry

chk_46:
  %is_46 = icmp eq i32 %k, 46
  br i1 %is_46, label %chk_op, label %chk_true_lt

chk_true_lt:
  ; Unwrap TRUE ~> (([]A) ~> B) -> ([]A) ~> B
  %tlt_is_b11 = icmp eq i32 %k, 11
  br i1 %tlt_is_b11, label %chk_tlt_op, label %done
chk_tlt_op:
  %tlt_opp = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %tlt_op = load i32, ptr %tlt_opp, align 4
  %tlt_is_lt = icmp eq i32 %tlt_op, 28
  br i1 %tlt_is_lt, label %chk_tlt_c0, label %done
chk_tlt_c0:
  %tlt_c0p = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 5
  %tlt_c1p = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 6
  %tlt_c0 = load ptr, ptr %tlt_c0p, align 8
  %tlt_c1 = load ptr, ptr %tlt_c1p, align 8
  %tlt_ok0 = icmp ne ptr %tlt_c0, null
  %tlt_ok1 = icmp ne ptr %tlt_c1, null
  %tlt_both = and i1 %tlt_ok0, %tlt_ok1
  br i1 %tlt_both, label %chk_tlt_true, label %done
chk_tlt_true:
  %tlt_c0_k = load i32, ptr %tlt_c0, align 4
  %tlt_c0_ivp = getelementptr inbounds %AstNode, ptr %tlt_c0, i32 0, i32 4
  %tlt_c0_iv = load i64, ptr %tlt_c0_ivp, align 8
  %tlt_is_b = icmp eq i32 %tlt_c0_k, 2
  %tlt_is_1 = icmp eq i64 %tlt_c0_iv, 1
  %tlt_is_true = and i1 %tlt_is_b, %tlt_is_1
  br i1 %tlt_is_true, label %chk_tlt_rhs, label %done
chk_tlt_rhs:
  %tlt_r_k = load i32, ptr %tlt_c1, align 4
  %tlt_r_opp = getelementptr inbounds %AstNode, ptr %tlt_c1, i32 0, i32 1
  %tlt_r_op = load i32, ptr %tlt_r_opp, align 4
  %tlt_r_11 = icmp eq i32 %tlt_r_k, 11
  %tlt_r_28 = icmp eq i32 %tlt_r_op, 28
  %tlt_r_lt = and i1 %tlt_r_11, %tlt_r_28
  br i1 %tlt_r_lt, label %chk_tlt_rbox, label %done
chk_tlt_rbox:
  %tlt_rc0p = getelementptr inbounds %AstNode, ptr %tlt_c1, i32 0, i32 5
  %tlt_rc0 = load ptr, ptr %tlt_rc0p, align 8
  %tlt_rc0_nn = icmp ne ptr %tlt_rc0, null
  br i1 %tlt_rc0_nn, label %chk_tlt_rbox2, label %done
chk_tlt_rbox2:
  %tlt_rc0_k = load i32, ptr %tlt_rc0, align 4
  %tlt_rc0_opp = getelementptr inbounds %AstNode, ptr %tlt_rc0, i32 0, i32 1
  %tlt_rc0_op = load i32, ptr %tlt_rc0_opp, align 4
  %tlt_rc0_46 = icmp eq i32 %tlt_rc0_k, 46
  %tlt_rc0_8 = icmp eq i32 %tlt_rc0_op, 8
  %tlt_rc0_box = and i1 %tlt_rc0_46, %tlt_rc0_8
  br i1 %tlt_rc0_box, label %use_tlt_c1, label %done
use_tlt_c1:
  %tlt_s = call ptr @checker_simplify_temporal(ptr %sc, ptr %mod, ptr %tlt_c1)
  ret ptr %tlt_s

chk_op:
  %p_op = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 1
  %op = load i32, ptr %p_op, align 4
  %p_c0 = getelementptr inbounds %AstNode, ptr %cur, i32 0, i32 5
  %c0_raw = load ptr, ptr %p_c0, align 8
  %c0_ok = icmp ne ptr %c0_raw, null
  br i1 %c0_ok, label %chk_c0_rec, label %done

chk_c0_rec:
  %c0_s = call ptr @checker_simplify_temporal(ptr %sc, ptr %mod, ptr %c0_raw)
  %c0_chg = icmp ne ptr %c0_s, %c0_raw
  br i1 %c0_chg, label %chk_c0_upd, label %chk_c0

chk_c0_upd:
  %cur_cl = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %cur_cl, ptr %cur, i64 64)
  %cur_c0p = getelementptr inbounds %AstNode, ptr %cur_cl, i32 0, i32 5
  store ptr %c0_s, ptr %cur_c0p, align 8
  br label %retry_with_cl

chk_c0:
  %c0 = phi ptr [ %c0_raw, %chk_c0_rec ]
  %c0_k = load i32, ptr %c0, align 4
  %c0_46 = icmp eq i32 %c0_k, 46
  %c0_11 = icmp eq i32 %c0_k, 11
  %c0_ok_k = or i1 %c0_46, %c0_11
  br i1 %c0_ok_k, label %chk_c0_op, label %done

chk_c0_op:
  %p_op1 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %op1 = load i32, ptr %p_op1, align 4
  br i1 %c0_46, label %chk_c0_t46, label %chk_box_lt

chk_c0_t46:
  ; Same op: []([]X) -> []X or <>(<>X) -> <>X
  %is_box_or_dia = icmp eq i32 %op, 8
  %is_dia = icmp eq i32 %op, 9
  %is_bd = or i1 %is_box_or_dia, %is_dia
  %same_op = icmp eq i32 %op, %op1
  %idem = and i1 %is_bd, %same_op
  br i1 %idem, label %use_c0, label %chk_alt3

chk_alt3:
  ; Alternating 3-deep: <>[]<>X -> []<>X, []<>[]X -> <>[]X
  %p_c1 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %c1 = load ptr, ptr %p_c1, align 8
  %c1_ok = icmp ne ptr %c1, null
  br i1 %c1_ok, label %chk_c1, label %chk_box_lt

chk_c1:
  %c1_k = load i32, ptr %c1, align 4
  %c1_46 = icmp eq i32 %c1_k, 46
  br i1 %c1_46, label %chk_c1_op, label %chk_box_lt

chk_c1_op:
  %p_op2 = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 1
  %op2 = load i32, ptr %p_op2, align 4
  %op1_diff = icmp ne i32 %op, %op1
  %op2_same = icmp eq i32 %op, %op2
  %op1_bd = icmp eq i32 %op1, 8
  %op1_d = icmp eq i32 %op1, 9
  %op1_ok = or i1 %op1_bd, %op1_d
  %a1 = and i1 %is_bd, %op1_ok
  %a2 = and i1 %op1_diff, %op2_same
  %a3 = and i1 %a1, %a2
  br i1 %a3, label %use_c0, label %chk_box_lt

chk_box_lt:
  ; [](A ~> B) -> A ~> B, []WF_v(A) -> WF_v(A) (do NOT unwrap []SF_v(A))
  %is_b_lt = icmp eq i32 %op, 8
  %c0_is_bin = icmp eq i32 %c0_k, 11
  %c0_is_lt = icmp eq i32 %op1, 28
  %blt_1 = and i1 %is_b_lt, %c0_is_bin
  %blt_ok = and i1 %blt_1, %c0_is_lt
  %c0_is_t46 = icmp eq i32 %c0_k, 46
  %c0_is_wf = icmp eq i32 %op1, 10
  %bfair_1 = and i1 %is_b_lt, %c0_is_t46
  %bfair_ok = and i1 %bfair_1, %c0_is_wf
  %box_unw_ok = or i1 %blt_ok, %bfair_ok
  br i1 %box_unw_ok, label %use_c0, label %done

use_c0:
  br label %retry

retry_with_nc1:
  br label %retry

retry_with_dual:
  br label %retry

retry_with_dm:
  br label %retry

retry_with_cl:
  br label %retry

retry:
  %next = phi ptr [ %c0, %use_c0 ], [ %nc1, %retry_with_nc1 ], [ %dual, %retry_with_dual ], [ %orr, %retry_with_orr ], [ %orl, %retry_with_orl ], [ %dia_merged, %retry_with_dm ], [ %cur_cl, %retry_with_cl ]
  br label %loop

done:
  ret ptr %cur
}

define internal i32 @checker_check_liveness(
    ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %alias_body,
    ptr %states_arr, i64 %V,
    ptr %edge_u, ptr %edge_v, i64 %E,
    ptr %edge_u_buf, ptr %edge_v_buf) {
entry:
  %live_arena = alloca %Arena, align 8
  %fair_v_env = alloca %Env, align 8
  %p_props = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %p_nprop = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %props   = load ptr, ptr %p_props, align 8
  %nprops  = load i64, ptr %p_nprop, align 8
  %has_p   = icmp sgt i64 %nprops, 0
  %has_v   = icmp sgt i64 %V, 0
  %do_live = and i1 %has_p, %has_v
  br i1 %do_live, label %init_live_arena, label %ret_ok

init_live_arena:
  %cur_nn0 = load ptr, ptr @g_cur_next_node, align 8
  %need_nn = icmp eq ptr %cur_nn0, null
  br i1 %need_nn, label %live_res_next, label %live_nn_done

live_res_next:
  %l_spec_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %l_spec_sym = load i32, ptr %l_spec_p, align 4
  %l_has_spec = icmp ne i32 %l_spec_sym, 0
  br i1 %l_has_spec, label %live_res_spec, label %live_res_cfg_next

live_res_spec:
  %l_ini_p = alloca ptr, align 8
  %l_nxt_p = alloca ptr, align 8
  store ptr null, ptr %l_ini_p, align 8
  store ptr null, ptr %l_nxt_p, align 8
  %l_src = call i32 @eval_resolve_spec(ptr %mod, i32 %l_spec_sym, ptr %l_ini_p, ptr %l_nxt_p)
  %l_src_ok = icmp eq i32 %l_src, 0
  br i1 %l_src_ok, label %live_store_spec_next, label %live_nn_done

live_store_spec_next:
  %l_nxt_v = load ptr, ptr %l_nxt_p, align 8
  store ptr %l_nxt_v, ptr @g_cur_next_node, align 8
  br label %live_nn_done

live_res_cfg_next:
  %l_nsym_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %l_nsym = load i32, ptr %l_nsym_p, align 4
  %l_has_nsym = icmp ne i32 %l_nsym, 0
  br i1 %l_has_nsym, label %live_find_next_op, label %live_nn_done

live_find_next_op:
  %l_nop = call ptr @module_find_op(ptr %mod, i32 %l_nsym)
  %l_nop_ok = icmp ne ptr %l_nop, null
  br i1 %l_nop_ok, label %live_store_op_next, label %live_nn_done

live_store_op_next:
  %l_nbody_p = getelementptr inbounds %AstNode, ptr %l_nop, i32 0, i32 5
  %l_nbody = load ptr, ptr %l_nbody_p, align 8
  store ptr %l_nbody, ptr @g_cur_next_node, align 8
  br label %live_nn_done

live_nn_done:
  ; CSR uses 16*(V+1)+8*max(E,1), and the work arrays use
  ; 6*align8(V)+7*8*V. Leave room for alignment and mmap rounding.
  %max_v = icmp ugt i64 %V, 118248359446855679
  %neg_e = icmp slt i64 %E, 0
  %bad_v = or i1 %max_v, %neg_e
  br i1 %bad_v, label %live_size_overflow, label %size_edges

size_edges:
  %vertex_bytes = mul i64 %V, 78
  %remaining = sub i64 9223372036854743000, %vertex_bytes
  %max_edges = udiv i64 %remaining, 8
  %too_many_edges = icmp ugt i64 %E, %max_edges
  br i1 %too_many_edges, label %live_size_overflow, label %size_ready

size_ready:
  %edge_bytes = mul i64 %E, 4
  %graph_bytes = add i64 %vertex_bytes, %edge_bytes
  %live_bytes = add i64 %graph_bytes, 128
  %la_rc = call i32 @arena_init(ptr %live_arena, i64 %live_bytes)
  %la_err = icmp slt i32 %la_rc, 0
  br i1 %la_err, label %live_oom_no_destroy, label %build_csr

live_size_overflow:
  call void @io_write_cstr(i32 2, ptr @.str_live_overflow)
  call void @io_write_i64(i32 2, i64 %V)
  call void @io_write_cstr(i32 2, ptr @.str_live_oom2)
  call void @io_write_i64(i32 2, i64 %E)
  call void @io_write_cstr(i32 2, ptr @.str_live_oom4)
  call void @io_flush_all()
  ret i32 152

live_oom:
  call void @arena_destroy(ptr %live_arena)
  br label %live_oom_no_destroy

live_oom_no_destroy:
  call void @io_write_cstr(i32 2, ptr @.str_live_oom1)
  call void @io_write_i64(i32 2, i64 %V)
  call void @io_write_cstr(i32 2, ptr @.str_live_oom2)
  call void @io_write_i64(i32 2, i64 %E)
  call void @io_write_cstr(i32 2, ptr @.str_live_oom3)
  call void @io_write_i64(i32 2, i64 %live_bytes)
  call void @io_write_cstr(i32 2, ptr @.str_live_oom4)
  call void @io_flush_all()
  ret i32 152

build_csr:
  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_u = load i64, ptr %p_su, align 8
  %v1 = add i64 %V, 1
  %v1_b8 = shl i64 %v1, 3
  %e_b4_raw = shl i64 %E, 2
  %e_zero = icmp sle i64 %e_b4_raw, 0
  %e_b4 = select i1 %e_zero, i64 8, i64 %e_b4_raw
  %adj_off = call ptr @arena_alloc(ptr %live_arena, i64 %v1_b8)
  %adj_cur = call ptr @arena_alloc(ptr %live_arena, i64 %v1_b8)
  %adj_to  = call ptr @arena_alloc(ptr %live_arena, i64 %e_b4)
  %csr_n1 = icmp eq ptr %adj_off, null
  %csr_n2 = icmp eq ptr %adj_cur, null
  %csr_n3 = icmp eq ptr %adj_to, null
  %csr_n12 = or i1 %csr_n1, %csr_n2
  %csr_oom = or i1 %csr_n12, %csr_n3
  br i1 %csr_oom, label %live_oom, label %build_csr_ok

build_csr_ok:
  %has_e = icmp sgt i64 %E, 0
  br i1 %has_e, label %deg_loop, label %extract_fair

deg_loop:
  %di = phi i64 [ 0, %build_csr_ok ], [ %di_n, %deg_loop ]
  %up = getelementptr inbounds i32, ptr %edge_u, i64 %di
  %u32 = load i32, ptr %up, align 4
  %u = zext i32 %u32 to i64
  %u_next = add i64 %u, 1
  %dp = getelementptr inbounds i64, ptr %adj_off, i64 %u_next
  %dc = load i64, ptr %dp, align 8
  %dc1 = add i64 %dc, 1
  store i64 %dc1, ptr %dp, align 8
  %di_n = add i64 %di, 1
  %dmore = icmp slt i64 %di_n, %E
  br i1 %dmore, label %deg_loop, label %prefix_loop

prefix_loop:
  %pi = phi i64 [ 1, %deg_loop ], [ %pi_n, %prefix_loop ]
  %pm1 = sub i64 %pi, 1
  %p0p = getelementptr inbounds i64, ptr %adj_off, i64 %pm1
  %p1p = getelementptr inbounds i64, ptr %adj_off, i64 %pi
  %v0 = load i64, ptr %p0p, align 8
  %v1v = load i64, ptr %p1p, align 8
  %sum = add i64 %v0, %v1v
  store i64 %sum, ptr %p1p, align 8
  %pi_n = add i64 %pi, 1
  %pmore = icmp sle i64 %pi_n, %V
  br i1 %pmore, label %prefix_loop, label %copy_cur

copy_cur:
  call ptr @rt_memcpy(ptr %adj_cur, ptr %adj_off, i64 %v1_b8)
  br label %fill_loop

fill_loop:
  %fi = phi i64 [ 0, %copy_cur ], [ %fi_n, %fill_loop ]
  %fup = getelementptr inbounds i32, ptr %edge_u, i64 %fi
  %fvp = getelementptr inbounds i32, ptr %edge_v, i64 %fi
  %fu32 = load i32, ptr %fup, align 4
  %fv32 = load i32, ptr %fvp, align 4
  %fu = zext i32 %fu32 to i64
  %cp = getelementptr inbounds i64, ptr %adj_cur, i64 %fu
  %pos = load i64, ptr %cp, align 8
  %pos1 = add i64 %pos, 1
  store i64 %pos1, ptr %cp, align 8
  %tp = getelementptr inbounds i32, ptr %adj_to, i64 %pos
  store i32 %fv32, ptr %tp, align 4
  %fi_n = add i64 %fi, 1
  %fmore = icmp slt i64 %fi_n, %E
  br i1 %fmore, label %fill_loop, label %free_raw_edges

free_raw_edges:
  ; Release raw (edge_u, edge_v) buffers immediately after CSR adj_to is populated,
  ; before Tarjan SCC / BFS work arrays fault in (~56-64 MB peak RSS saved on large specs).
  %has_eub = icmp ne ptr %edge_u_buf, null
  br i1 %has_eub, label %do_free_eub, label %chk_free_evb

do_free_eub:
  call void @buf_free(ptr %edge_u_buf)
  br label %chk_free_evb

chk_free_evb:
  %has_evb = icmp ne ptr %edge_v_buf, null
  br i1 %has_evb, label %do_free_evb, label %extract_fair

do_free_evb:
  call void @buf_free(ptr %edge_v_buf)
  br label %extract_fair

extract_fair:
  %fair_arr = alloca [32 x %FairSpec], align 8
  %fair_cnt_p = alloca i32, align 4
  store i32 0, ptr %fair_cnt_p, align 4
  %p_spec = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %spec_sym = load i32, ptr %p_spec, align 4
  %has_spec = icmp ne i32 %spec_sym, 0
  br i1 %has_spec, label %do_ext_fair, label %alloc_work

do_ext_fair:
  %sop = call ptr @module_find_op(ptr %mod, i32 %spec_sym)
  %sop_ok = icmp ne ptr %sop, null
  br i1 %sop_ok, label %do_ext_fair2, label %alloc_work

do_ext_fair2:
  %sbp = getelementptr inbounds %AstNode, ptr %sop, i32 0, i32 5
  %sbody = load ptr, ptr %sbp, align 8
  call void @checker_extract_fairness(ptr %scratch_arena, ptr %mod, ptr %sbody, ptr %fair_arr, ptr %fair_cnt_p, i32 0)
  br label %alloc_work

alloc_work:
  %fair_cnt = load i32, ptr %fair_cnt_p, align 4
  %v_b8 = shl i64 %V, 3
  %allow   = call ptr @arena_alloc(ptr %live_arena, i64 %V)
  %trigger = call ptr @arena_alloc(ptr %live_arena, i64 %V)
  %reach   = call ptr @arena_alloc(ptr %live_arena, i64 %V)
  %pmask   = call ptr @arena_alloc(ptr %live_arena, i64 %V)
  %in_scc  = call ptr @arena_alloc(ptr %live_arena, i64 %V)
  %dfn     = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %low     = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %on_stk  = call ptr @arena_alloc(ptr %live_arena, i64 %V)
  %t_stk   = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %scc_buf = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %bfs_q   = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %env     = alloca %Env, align 8
  %t_timer_p = alloca i64, align 8
  %t_top_p   = alloca i64, align 8
  %q_head_p  = alloca i64, align 8
  %q_tail_p  = alloca i64, align 8
  %c_sp_p    = alloca i64, align 8
  %m9_p_all  = alloca ptr, align 8
  %m9_q_all  = alloca ptr, align 8
  %m9_ph_p   = alloca i32, align 4
  %q_len_p   = alloca i64, align 8
  %q_idx_p   = alloca i64, align 8
  %q_arr_p   = alloca ptr, align 8
  %q_sym_p   = alloca i32, align 4
  %q_body_p  = alloca ptr, align 8
  %q_save_u_p = alloca i64, align 8
  %cur_bsym_p = alloca i32, align 4
  %cur_bval_p = alloca ptr, align 8
  %cur_node_p = alloca ptr, align 8
  %work_buf   = alloca %Buf, align 8
  %w_idx_p    = alloca i64, align 8
  %w_len_p    = alloca i64, align 8
  %prop_fs    = alloca %FairSpec, align 8
  %pf_en_ctx  = alloca [6 x i64], align 8
  %cur_fair_arr_p = alloca ptr, align 8
  %cur_fair_cnt_p = alloca i32, align 8
  %dia_chain  = alloca [16 x ptr], align 8
  %dia_clen_p = alloca i32, align 4
  %dia_stg_p  = alloca i32, align 4
  %outer_env = alloca %Env, align 8
  %outer_sym_p = alloca i32, align 4
  %outer_val_p = alloca ptr, align 8
  %inner_arr_p = alloca ptr, align 8
  %inner_len_p = alloca i64, align 8
  %inner_idx_p = alloca i64, align 8
  %inner_sym_p = alloca i32, align 4
  %inner_body_p = alloca ptr, align 8
  %call_u    = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %call_e    = call ptr @arena_alloc(ptr %live_arena, i64 %v_b8)
  %aw_null0 = icmp eq ptr %allow, null
  %aw_null1 = icmp eq ptr %trigger, null
  %aw_any1 = or i1 %aw_null0, %aw_null1
  %aw_null2 = icmp eq ptr %reach, null
  %aw_any2 = or i1 %aw_any1, %aw_null2
  %aw_null3 = icmp eq ptr %pmask, null
  %aw_any3 = or i1 %aw_any2, %aw_null3
  %aw_null4 = icmp eq ptr %in_scc, null
  %aw_any4 = or i1 %aw_any3, %aw_null4
  %aw_null5 = icmp eq ptr %dfn, null
  %aw_any5 = or i1 %aw_any4, %aw_null5
  %aw_null6 = icmp eq ptr %low, null
  %aw_any6 = or i1 %aw_any5, %aw_null6
  %aw_null7 = icmp eq ptr %on_stk, null
  %aw_any7 = or i1 %aw_any6, %aw_null7
  %aw_null8 = icmp eq ptr %t_stk, null
  %aw_any8 = or i1 %aw_any7, %aw_null8
  %aw_null9 = icmp eq ptr %scc_buf, null
  %aw_any9 = or i1 %aw_any8, %aw_null9
  %aw_null10 = icmp eq ptr %bfs_q, null
  %aw_any10 = or i1 %aw_any9, %aw_null10
  %aw_null11 = icmp eq ptr %call_u, null
  %aw_any11 = or i1 %aw_any10, %aw_null11
  %aw_null12 = icmp eq ptr %call_e, null
  %aw_any12 = or i1 %aw_any11, %aw_null12
  %aw_oom = or i1 %aw_any12, false
  br i1 %aw_oom, label %live_oom, label %init_wbuf

init_wbuf:
  call i32 @buf_init(ptr %work_buf, i64 1024)
  %has_fc_pre = icmp sgt i32 %fair_cnt, 0
  %v_le_50k = icmp sle i64 %V, 50000
  %do_fair_pre0 = and i1 %has_fc_pre, %v_le_50k
  br i1 %do_fair_pre0, label %chk_cfg_live, label %prop_loop

chk_cfg_live:
  %cfg_has_live = call i1 @checker_cfg_has_liveness(ptr %scratch_arena, ptr %mod, ptr %cfg)
  br i1 %cfg_has_live, label %fair_pre_init, label %prop_loop

fair_pre_init:
  %fp_stut = alloca %AstNode, align 8
  %fp_en_ctx = alloca [6 x i64], align 8
  %fp_env_vu = alloca %Env, align 8
  call ptr @rt_memset(ptr %fp_stut, i8 0, i64 64)
  %fp_sk = getelementptr inbounds %AstNode, ptr %fp_stut, i32 0, i32 0
  %fp_so = getelementptr inbounds %AstNode, ptr %fp_stut, i32 0, i32 1
  %fp_sc0 = getelementptr inbounds %AstNode, ptr %fp_stut, i32 0, i32 5
  %fp_sc1 = getelementptr inbounds %AstNode, ptr %fp_stut, i32 0, i32 6
  store i32 45, ptr %fp_sk, align 4
  store i32 1, ptr %fp_so, align 4
  %fp_fc64 = sext i32 %fair_cnt to i64
  br label %fair_pre_floop

fair_pre_floop:
  %fp_fi = phi i64 [ 0, %fair_pre_init ], [ %fp_fi_n, %fair_pre_fnext ]
  %fp_fdone = icmp sge i64 %fp_fi, %fp_fc64
  br i1 %fp_fdone, label %prop_loop, label %fair_pre_fbody

fair_pre_fbody:
  %fp_fs = getelementptr inbounds %FairSpec, ptr %fair_arr, i64 %fp_fi
  %fp_fkp = getelementptr inbounds %FairSpec, ptr %fp_fs, i32 0, i32 0
  %fp_fk = load i32, ptr %fp_fkp, align 4
  %fp_is_sf = icmp eq i32 %fp_fk, 11
  %fp_fap = getelementptr inbounds %FairSpec, ptr %fp_fs, i32 0, i32 2
  %fp_fvp = getelementptr inbounds %FairSpec, ptr %fp_fs, i32 0, i32 3
  %fp_fa = load ptr, ptr %fp_fap, align 8
  %fp_fv = load ptr, ptr %fp_fvp, align 8
  store ptr %fp_fa, ptr %fp_sc0, align 8
  store ptr %fp_fv, ptr %fp_sc1, align 8
  %fp_has_e = icmp sgt i64 %E, 0
  br i1 %fp_has_e, label %fair_pre_uloop, label %fair_pre_fb_uloop

fair_pre_uloop:
  %fp_u = phi i64 [ 0, %fair_pre_fbody ], [ %fp_u_n, %fair_pre_unext ]
  %fp_udone = icmp sge i64 %fp_u, %V
  br i1 %fp_udone, label %fair_pre_fb_uloop, label %fair_pre_ubody

fair_pre_ubody:
  %fp_ustp = getelementptr inbounds ptr, ptr %states_arr, i64 %fp_u
  %fp_ust = load ptr, ptr %fp_ustp, align 8
  %fp_ao0 = getelementptr inbounds i64, ptr %adj_off, i64 %fp_u
  %fp_u1 = add i64 %fp_u, 1
  %fp_ao1 = getelementptr inbounds i64, ptr %adj_off, i64 %fp_u1
  %fp_es = load i64, ptr %fp_ao0, align 8
  %fp_ee = load i64, ptr %fp_ao1, align 8
  br label %fair_pre_eloop

fair_pre_eloop:
  %fp_ei = phi i64 [ %fp_es, %fair_pre_ubody ], [ %fp_ei_n, %fair_pre_enext ]
  %fp_edone = icmp sge i64 %fp_ei, %fp_ee
  br i1 %fp_edone, label %fair_pre_unext, label %fair_pre_ebody

fair_pre_ebody:
  %fp_wp = getelementptr inbounds i32, ptr %adj_to, i64 %fp_ei
  %fp_w32 = load i32, ptr %fp_wp, align 4
  %fp_w = zext i32 %fp_w32 to i64
  %fp_wstp = getelementptr inbounds ptr, ptr %states_arr, i64 %fp_w
  %fp_wst = load ptr, ptr %fp_wstp, align 8
  %fp_su = load i64, ptr %p_su, align 8
  %fp_arc_a = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %fp_fa, ptr %fp_ust, ptr %fp_wst)
  call void @eval_clear_state_cache()
  store i64 %fp_su, ptr %p_su, align 8
  %fp_aaerr = icmp slt i32 %fp_arc_a, 0
  br i1 %fp_aaerr, label %liveness_err_75, label %fair_pre_chk_a

fair_pre_chk_a:
  %fp_a_ok = icmp eq i32 %fp_arc_a, 1
  br i1 %fp_a_ok, label %fair_pre_eval_stut, label %fair_pre_enext

fair_pre_eval_stut:
  %fp_arc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %fp_stut, ptr %fp_ust, ptr %fp_wst)
  call void @eval_clear_state_cache()
  store i64 %fp_su, ptr %p_su, align 8
  %fp_aerr = icmp slt i32 %fp_arc, 0
  br i1 %fp_aerr, label %liveness_err_75, label %fair_pre_enext

fair_pre_enext:
  %fp_ei_n = add i64 %fp_ei, 1
  br label %fair_pre_eloop

fair_pre_unext:
  %fp_u_n = add i64 %fp_u, 1
  br label %fair_pre_uloop

fair_pre_fb_uloop:
  %fb_u = phi i64 [ 0, %fair_pre_fbody ], [ 0, %fair_pre_uloop ], [ %fb_u_n, %fair_pre_fb_unext ]
  %fb_udone = icmp sge i64 %fb_u, %V
  br i1 %fb_udone, label %fair_pre_fnext, label %fair_pre_fb_ubody

fair_pre_fb_ubody:
  %fb_ustp = getelementptr inbounds ptr, ptr %states_arr, i64 %fb_u
  %fb_ust = load ptr, ptr %fb_ustp, align 8
  %fb_su = load i64, ptr %p_su, align 8
  %fb_ufp = call i64 @state_fp(ptr %fb_ust)
  %fpec0 = getelementptr inbounds i64, ptr %fp_en_ctx, i64 0
  %fpec1 = getelementptr inbounds i64, ptr %fp_en_ctx, i64 1
  %fpec2 = getelementptr inbounds i64, ptr %fp_en_ctx, i64 2
  %fpec3 = getelementptr inbounds i64, ptr %fp_en_ctx, i64 3
  %fpec4 = getelementptr inbounds i64, ptr %fp_en_ctx, i64 4
  %fpec5 = getelementptr inbounds i64, ptr %fp_en_ctx, i64 5
  %fp_sc_pi = ptrtoint ptr %scratch_arena to i64
  %fp_mod_pi = ptrtoint ptr %mod to i64
  %fp_fv_pi = ptrtoint ptr %fp_fv to i64
  %fp_vu_pi = ptrtoint ptr %fb_ust to i64
  store i64 %fp_sc_pi, ptr %fpec0, align 8
  store i64 %fp_mod_pi, ptr %fpec1, align 8
  store i64 %fp_fv_pi, ptr %fpec2, align 8
  store i64 %fp_vu_pi, ptr %fpec3, align 8
  store i64 %fb_ufp, ptr %fpec4, align 8
  store i64 0, ptr %fpec5, align 8
  %fp_old_au = call i32 @eval_set_allow_unassigned(i32 1)
  %fp_nn = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %fp_fa, ptr %fb_ust, ptr @checker_fair_en_cb, ptr %fp_en_ctx)
  call i32 @eval_set_allow_unassigned(i32 %fp_old_au)
  call void @eval_clear_state_cache()
  store i64 %fb_su, ptr %p_su, align 8
  %fp_nn_err = icmp slt i64 %fp_nn, 0
  br i1 %fp_nn_err, label %liveness_err_75, label %fair_pre_fb_chk_v

fair_pre_fb_chk_v:
  %fp_fv_nn = icmp ne ptr %fp_fv, null
  %fp_eval_v_ok = and i1 %fp_is_sf, %fp_fv_nn
  br i1 %fp_eval_v_ok, label %fair_pre_fb_eval_v, label %fair_pre_fb_chk

fair_pre_fb_eval_v:
  call void @checker_init_env(ptr %fair_v_env, ptr %mod, ptr %fb_ust)
  %fp_vv = call ptr @eval_expr(ptr %scratch_arena, ptr %fair_v_env, ptr %fp_fv)
  %fp_vv_null = icmp eq ptr %fp_vv, null
  br i1 %fp_vv_null, label %liveness_err_75, label %fair_pre_fb_chk

fair_pre_fb_chk:
  %fp_hit = load i64, ptr %fpec5, align 8
  %fp_hit_err = icmp slt i64 %fp_hit, 0
  br i1 %fp_hit_err, label %liveness_err_75, label %fair_pre_fb_unext

fair_pre_fb_unext:
  %fb_u_n = add i64 %fb_u, 1
  br label %fair_pre_fb_uloop

fair_pre_fnext:
  %fp_fi_n = add i64 %fp_fi, 1
  br label %fair_pre_floop

prop_loop:
  %pri = phi i64 [ 0, %init_wbuf ], [ 0, %chk_cfg_live ], [ 0, %fair_pre_floop ], [ %pri_n, %prop_cont ]
  %psp = getelementptr inbounds i32, ptr %props, i64 %pri
  %psym = load i32, ptr %psp, align 4
  %pop = call ptr @module_find_op(ptr %mod, i32 %psym)
  %pop_null = icmp eq ptr %pop, null
  br i1 %pop_null, label %prop_cont, label %prop_classify

prop_classify:
  store i32 0, ptr %m9_ph_p, align 4
  store i64 0, ptr %q_len_p, align 8
  store i64 0, ptr %q_idx_p, align 8
  store ptr null, ptr %q_arr_p, align 8
  store i32 0, ptr %q_sym_p, align 4
  store ptr null, ptr %q_body_p, align 8
  store i32 0, ptr %cur_bsym_p, align 4
  store ptr null, ptr %cur_bval_p, align 8
  store i32 0, ptr %outer_sym_p, align 4
  store ptr null, ptr %outer_val_p, align 8
  store i64 0, ptr %inner_len_p, align 8
  %qsu0 = load i64, ptr %p_su, align 8
  store i64 %qsu0, ptr %q_save_u_p, align 8
  %pbp = getelementptr inbounds %AstNode, ptr %pop, i32 0, i32 5
  %pbody0 = load ptr, ptr %pbp, align 8
  %pb_null = icmp eq ptr %pbody0, null
  br i1 %pb_null, label %prop_cont, label %chk_quant_prop

chk_quant_prop:
  ; Reset work_buf length to 0 and expand pbody0 into atomic temporal/safety conjuncts
  %wb_lp = getelementptr inbounds %Buf, ptr %work_buf, i32 0, i32 1
  store i64 0, ptr %wb_lp, align 8
  %exp_rc = call i32 @checker_expand_prop(ptr %scratch_arena, ptr %mod, ptr %pbody0, ptr %work_buf, i32 0)
  %exp_err = icmp slt i32 %exp_rc, 0
  br i1 %exp_err, label %exp_failed, label %exp_ok

exp_failed:
  store ptr %pbody0, ptr %cur_node_p, align 8
  br label %prop_unsupported

exp_ok:
  %wb_bytes = load i64, ptr %wb_lp, align 8
  %wb_cnt = ashr i64 %wb_bytes, 3
  store i64 %wb_cnt, ptr %w_len_p, align 8
  store i64 0, ptr %w_idx_p, align 8
  %has_w = icmp sgt i64 %wb_cnt, 0
  br i1 %has_w, label %w_iter_step, label %prop_cont_restore

w_iter_step:
  %wi_cur = load i64, ptr %w_idx_p, align 8
  %wb_dp = getelementptr inbounds %Buf, ptr %work_buf, i32 0, i32 0
  %wb_arr = load ptr, ptr %wb_dp, align 8
  %w_el_p = getelementptr inbounds ptr, ptr %wb_arr, i64 %wi_cur
  %w_node = load ptr, ptr %w_el_p, align 8
  store ptr %w_node, ptr %cur_node_p, align 8
  store i32 0, ptr %m9_ph_p, align 4
  store ptr %fair_arr, ptr %cur_fair_arr_p, align 8
  store i32 %fair_cnt, ptr %cur_fair_cnt_p, align 4
  br label %chk_kind

chk_kind:
  %pbody_raw = phi ptr [ %w_node, %w_iter_step ], [ %im_r, %if_append_new ]
  %pbody = call ptr @checker_simplify_temporal(ptr %scratch_arena, ptr %mod, ptr %pbody_raw)
  %pk_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 0
  %po_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 1
  %pk = load i32, ptr %pk_p, align 4
  %po = load i32, ptr %po_p, align 4
  ; Mode: 1 = []<>P, 2 = P ~> Q, 3 = <>P, 4 = <>[]P
  ; Check P ~> Q (AST_BINARY=11, BOP_LEADSTO=28)
  %is_b11 = icmp eq i32 %pk, 11
  %is_o28 = icmp eq i32 %po, 28
  %is_lt  = and i1 %is_b11, %is_o28
  br i1 %is_lt, label %mode_leadsto, label %chk_impl

chk_impl:
  %is_o3 = icmp eq i32 %po, 3
  %is_impl = and i1 %is_b11, %is_o3
  br i1 %is_impl, label %mode_impl_chk, label %chk_conj_ae

chk_conj_ae:
  %ca_ok = call i1 @checker_match_conj_ae(ptr %pbody, ptr %m9_p_all, ptr %m9_q_all)
  br i1 %ca_ok, label %mode_conj_ae, label %chk_or_ae

chk_or_ae:
  %oa_ok = call i1 @checker_match_or_ae_act(ptr %pbody, ptr %m9_p_all, ptr %m9_q_all)
  br i1 %oa_ok, label %mode_or_ae_act, label %chk_box_or_dia

chk_box_or_dia:
  %bod_is_or = call i1 @checker_is_bin(ptr %pbody, i32 2)
  br i1 %bod_is_or, label %chk_bod_sides, label %chk_temp

chk_bod_sides:
  %bod_lp = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 5
  %bod_rp = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 6
  %bod_l = load ptr, ptr %bod_lp, align 8
  %bod_r = load ptr, ptr %bod_rp, align 8
  %bod_l_box = call ptr @checker_tchild(ptr %bod_l, i32 8)
  %bod_r_dia = call ptr @checker_tchild(ptr %bod_r, i32 9)
  %bod_lr_ok1 = icmp ne ptr %bod_l_box, null
  %bod_lr_ok2 = icmp ne ptr %bod_r_dia, null
  %bod_lr_ok = and i1 %bod_lr_ok1, %bod_lr_ok2
  br i1 %bod_lr_ok, label %mode_box_or_dia_lr, label %chk_bod_rl

chk_bod_rl:
  %bod_r_box = call ptr @checker_tchild(ptr %bod_r, i32 8)
  %bod_l_dia = call ptr @checker_tchild(ptr %bod_l, i32 9)
  %bod_rl_ok1 = icmp ne ptr %bod_r_box, null
  %bod_rl_ok2 = icmp ne ptr %bod_l_dia, null
  %bod_rl_ok = and i1 %bod_rl_ok1, %bod_rl_ok2
  br i1 %bod_rl_ok, label %mode_box_or_dia_rl, label %chk_temp

mode_box_or_dia_lr:
  br label %mode_box_or_dia

mode_box_or_dia_rl:
  br label %mode_box_or_dia

mode_box_or_dia:
  %bod_P = phi ptr [ %bod_l_box, %mode_box_or_dia_lr ], [ %bod_r_box, %mode_box_or_dia_rl ]
  %bod_Q = phi ptr [ %bod_r_dia, %mode_box_or_dia_lr ], [ %bod_l_dia, %mode_box_or_dia_rl ]
  br label %eval_pred_masks

mode_or_ae_act:
  %oa_P = load ptr, ptr %m9_p_all, align 8
  %oa_A = load ptr, ptr %m9_q_all, align 8
  br label %eval_pred_masks

mode_conj_ae:
  %ca_P = load ptr, ptr %m9_p_all, align 8
  %ca_Q = load ptr, ptr %m9_q_all, align 8
  br label %eval_pred_masks

mode_impl_chk:
  %im_l_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 5
  %im_r_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 6
  %im_l = load ptr, ptr %im_l_p, align 8
  %im_r = load ptr, ptr %im_r_p, align 8
  %im_ls0 = call ptr @checker_simplify_temporal(ptr %scratch_arena, ptr %mod, ptr %im_l)
  %im_ls0_box = call ptr @checker_tchild(ptr %im_ls0, i32 8)
  %im_ls0_hb = icmp ne ptr %im_ls0_box, null
  br i1 %im_ls0_hb, label %impl_chk_bwf, label %impl_chk_fair_node

impl_chk_bwf:
  %im_bwf_k = load i32, ptr %im_ls0_box, align 4
  %im_bwf_op = getelementptr inbounds %AstNode, ptr %im_ls0_box, i32 0, i32 1
  %im_bwf_o = load i32, ptr %im_bwf_op, align 4
  %im_bwf_k46 = icmp eq i32 %im_bwf_k, 46
  %im_bwf_w = icmp eq i32 %im_bwf_o, 10
  %im_bwf_s = icmp eq i32 %im_bwf_o, 11
  %im_bwf_ws = or i1 %im_bwf_w, %im_bwf_s
  %im_bwf_ok = and i1 %im_bwf_k46, %im_bwf_ws
  %im_ls_sel = select i1 %im_bwf_ok, ptr %im_ls0_box, ptr %im_ls0
  br label %impl_chk_fair_node

impl_chk_fair_node:
  %im_ls = phi ptr [ %im_ls0, %mode_impl_chk ], [ %im_ls_sel, %impl_chk_bwf ]
  %im_lsk = load i32, ptr %im_ls, align 4
  %im_lso_p = getelementptr inbounds %AstNode, ptr %im_ls, i32 0, i32 1
  %im_lso = load i32, ptr %im_lso_p, align 4
  %im_l_46 = icmp eq i32 %im_lsk, 46
  %im_l_wf = icmp eq i32 %im_lso, 10
  %im_l_sf = icmp eq i32 %im_lso, 11
  %im_l_ws = or i1 %im_l_wf, %im_l_sf
  %im_l_fair = and i1 %im_l_46, %im_l_ws
  br i1 %im_l_fair, label %impl_fair_unwrap, label %mode_impl_chk1

impl_fair_unwrap:
  %if_c0p = getelementptr inbounds %AstNode, ptr %im_ls, i32 0, i32 5
  %if_c1p = getelementptr inbounds %AstNode, ptr %im_ls, i32 0, i32 6
  %if_a = load ptr, ptr %if_c0p, align 8
  %if_v = load ptr, ptr %if_c1p, align 8
  %old_fc = load i32, ptr %cur_fair_cnt_p, align 4
  %old_fa = load ptr, ptr %cur_fair_arr_p, align 8
  %new_fc = add i32 %old_fc, 1
  %old_fc64 = sext i32 %old_fc to i64
  %new_fc64 = sext i32 %new_fc to i64
  %sz_p = getelementptr inbounds %FairSpec, ptr null, i64 %new_fc64
  %sz_bytes = ptrtoint ptr %sz_p to i64
  %new_fa = call ptr @arena_alloc(ptr %scratch_arena, i64 %sz_bytes)
  %has_old_f = icmp sgt i32 %old_fc, 0
  br i1 %has_old_f, label %if_copy_old, label %if_append_new

if_copy_old:
  %old_sz_p = getelementptr inbounds %FairSpec, ptr null, i64 %old_fc64
  %old_bytes = ptrtoint ptr %old_sz_p to i64
  call ptr @rt_memcpy(ptr %new_fa, ptr %old_fa, i64 %old_bytes)
  br label %if_append_new

if_append_new:
  %nfs = getelementptr inbounds %FairSpec, ptr %new_fa, i64 %old_fc64
  %nfp0 = getelementptr inbounds %FairSpec, ptr %nfs, i32 0, i32 0
  %nfp2 = getelementptr inbounds %FairSpec, ptr %nfs, i32 0, i32 2
  %nfp3 = getelementptr inbounds %FairSpec, ptr %nfs, i32 0, i32 3
  store i32 %im_lso, ptr %nfp0, align 4
  store ptr %if_a, ptr %nfp2, align 8
  store ptr %if_v, ptr %nfp3, align 8
  store ptr %new_fa, ptr %cur_fair_arr_p, align 8
  store i32 %new_fc, ptr %cur_fair_cnt_p, align 4
  br label %chk_kind

mode_impl_chk1:
  ; 1) (<>[]P) => ([]<>Q) [mode 7]
  %im_lc = call ptr @checker_tchild(ptr %im_l, i32 9)
  %im_P = call ptr @checker_tchild(ptr %im_lc, i32 8)
  %im_rc = call ptr @checker_tchild(ptr %im_r, i32 8)
  %im_Q = call ptr @checker_tchild(ptr %im_rc, i32 9)
  %im_pn = icmp eq ptr %im_P, null
  %im_qn = icmp eq ptr %im_Q, null
  %im_bad = or i1 %im_pn, %im_qn
  br i1 %im_bad, label %mode_impl_chk2, label %mode_impl

mode_impl_chk2:
  ; 2) ([]P) => <>Q [mode 14] vs ([]<>P) => <>Q [mode 24]
  %im_lp_box = call ptr @checker_tchild(ptr %im_l, i32 8)
  %im_rq_dia = call ptr @checker_tchild(ptr %im_r, i32 9)
  %ok_14a = icmp ne ptr %im_lp_box, null
  %ok_14b = icmp ne ptr %im_rq_dia, null
  %is_m14 = and i1 %ok_14a, %ok_14b
  br i1 %is_m14, label %mode_impl_chk2_ae, label %mode_impl_chk3

mode_impl_chk2_ae:
  %im_lp_ae = call ptr @checker_tchild(ptr %im_lp_box, i32 9)
  %is_m24 = icmp ne ptr %im_lp_ae, null
  br i1 %is_m24, label %mode_ae_imp_dia, label %mode_box_imp_dia

mode_ae_imp_dia:
  br label %eval_pred_masks

mode_box_imp_dia:
  br label %eval_pred_masks

mode_impl_chk3:
  ; 3a) P => <>[]Q [mode 19] vs 3b) P => <>Q [mode 11]
  br i1 %ok_14b, label %mode_impl_chk3_ea, label %mode_impl_chk4

mode_impl_chk3_ea:
  %im_rq_ea = call ptr @checker_tchild(ptr %im_rq_dia, i32 8)
  %is_m19 = icmp ne ptr %im_rq_ea, null
  br i1 %is_m19, label %mode_p_imp_ea, label %mode_p_imp_dia

mode_p_imp_ea:
  br label %eval_pred_masks

mode_p_imp_dia:
  br label %eval_pred_masks

mode_impl_chk4:
  ; 4) P => []Q [mode 13]
  %im_rq_box = call ptr @checker_tchild(ptr %im_r, i32 8)
  %ok_13 = icmp ne ptr %im_rq_box, null
  br i1 %ok_13, label %mode_p_imp_box, label %chk_unsup_or_skip

mode_p_imp_box:
  br label %eval_pred_masks

mode_impl:
  br label %eval_pred_masks

mode_leadsto:
  %lt_p_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 5
  %lt_q_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 6
  %lt_p0 = load ptr, ptr %lt_p_p, align 8
  %lt_q0 = load ptr, ptr %lt_q_p, align 8
  %lt_p1 = call ptr @checker_simplify_temporal(ptr %scratch_arena, ptr %mod, ptr %lt_p0)
  %lt_q1 = call ptr @checker_simplify_temporal(ptr %scratch_arena, ptr %mod, ptr %lt_q0)
  ; Unwrap (<>P) ~> Q -> P ~> Q
  %lt_p_dia = call ptr @checker_tchild(ptr %lt_p1, i32 9)
  %lt_p_unw = icmp ne ptr %lt_p_dia, null
  %lt_p = select i1 %lt_p_unw, ptr %lt_p_dia, ptr %lt_p1
  ; Unwrap P ~> <>Q -> P ~> Q
  %lt_q_dia = call ptr @checker_tchild(ptr %lt_q1, i32 9)
  %lt_q_unw = icmp ne ptr %lt_q_dia, null
  %lt_q = select i1 %lt_q_unw, ptr %lt_q_dia, ptr %lt_q1
  %lt_is_cf = call i1 @checker_is_const_false_expr(ptr %scratch_arena, ptr %mod, ptr %lt_p)
  br i1 %lt_is_cf, label %q_iter_next, label %lt_chk_prime

lt_chk_prime:
  %lt_q_has_prime = call i1 @checker_has_prime(ptr %mod, ptr %lt_q, i32 0)
  br i1 %lt_q_has_prime, label %liveness_err_75, label %lt_chk_rhs_box

lt_chk_rhs_box:
  ; P ~> []<>Q -> P ~> Q [mode 2]; P ~> []Q -> mode 15
  %lt_q_box = call ptr @checker_tchild(ptr %lt_q, i32 8)
  %lt_qb_ok = icmp ne ptr %lt_q_box, null
  br i1 %lt_qb_ok, label %lt_chk_rhs_ae, label %lt_chk_lhs

lt_chk_rhs_ae:
  %lt_q_ae = call ptr @checker_tchild(ptr %lt_q_box, i32 9)
  %lt_qae_ok = icmp ne ptr %lt_q_ae, null
  br i1 %lt_qae_ok, label %mode_lt_ae, label %lt_chk_lhs_box

lt_chk_lhs_box:
  %lt_p_box = call ptr @checker_tchild(ptr %lt_p, i32 8)
  %lt_pb_ok = icmp ne ptr %lt_p_box, null
  br i1 %lt_pb_ok, label %mode_lt_box_box, label %mode_lt_box_m15

mode_lt_box_box:
  br label %eval_pred_masks

mode_lt_ae:
  br label %eval_pred_masks

mode_lt_box_m15:
  br label %eval_pred_masks

lt_chk_lhs:
  %lt_pk = load i32, ptr %lt_p, align 4
  br label %lt_chk_nested

lt_chk_nested:
  ; ([]P) ~> Q == ([]<>P) => ([]<>Q) [mode 7]
  %lt_is_t = icmp eq i32 %lt_pk, 46
  br i1 %lt_is_t, label %lt_chk_box, label %lt_chk_lt

lt_chk_box:
  %lt_pop_p = getelementptr inbounds %AstNode, ptr %lt_p, i32 0, i32 1
  %lt_pop = load i32, ptr %lt_pop_p, align 4
  %lt_is_box = icmp eq i32 %lt_pop, 8
  br i1 %lt_is_box, label %mode_box_leadsto_m7, label %lt_go

mode_box_leadsto_m7:
  %lt_bp_p = getelementptr inbounds %AstNode, ptr %lt_p, i32 0, i32 5
  %lt_bp = load ptr, ptr %lt_bp_p, align 8
  ; Check ([]<>P) ~> Q [mode 26]
  %lt_bp_dia = call ptr @checker_tchild(ptr %lt_bp, i32 9)
  %is_ae_lt = icmp ne ptr %lt_bp_dia, null
  br i1 %is_ae_lt, label %mode_ae_leadsto, label %mode_blt_chk_imp

mode_ae_leadsto:
  br label %eval_pred_masks

mode_blt_chk_imp:
  ; Check [](A => <>B) ~> R == (A ~> B) ~> R [mode 21]
  %lbp_imp = call i1 @checker_is_bin(ptr %lt_bp, i32 3)
  br i1 %lbp_imp, label %lbp_chk_dia, label %mode_blt_chk_ea

mode_blt_chk_ea:
  ; Distinguish (<>[]P) ~> Q [mode 25] from ([]P) ~> Q [mode 7]
  br i1 %lt_p_unw, label %mode_ea_leadsto, label %eval_pred_masks

mode_ea_leadsto:
  br label %eval_pred_masks

lbp_chk_dia:
  %lbp_ap = getelementptr inbounds %AstNode, ptr %lt_bp, i32 0, i32 5
  %lbp_rp = getelementptr inbounds %AstNode, ptr %lt_bp, i32 0, i32 6
  %lbp_A = load ptr, ptr %lbp_ap, align 8
  %lbp_rhs = load ptr, ptr %lbp_rp, align 8
  %lbp_B = call ptr @checker_tchild(ptr %lbp_rhs, i32 9)
  %lbp_is_dia = icmp ne ptr %lbp_B, null
  br i1 %lbp_is_dia, label %mode_box_imp_lt, label %mode_blt_chk_ea

mode_box_imp_lt:
  br label %eval_pred_masks

lt_chk_lt:
  ; (P ~> Q) ~> R == ([]<>P /\ <>[]~Q) \/ []<>R [mode 21]
  %lt_is_b11 = icmp eq i32 %lt_pk, 11
  br i1 %lt_is_b11, label %lt_chk_lt_op, label %lt_go

lt_chk_lt_op:
  %lt_lop_p = getelementptr inbounds %AstNode, ptr %lt_p, i32 0, i32 1
  %lt_lop = load i32, ptr %lt_lop_p, align 4
  %lt_is_28 = icmp eq i32 %lt_lop, 28
  br i1 %lt_is_28, label %mode_lt_lt, label %lt_go

mode_lt_lt:
  %ltl_pp = getelementptr inbounds %AstNode, ptr %lt_p, i32 0, i32 5
  %ltl_qp = getelementptr inbounds %AstNode, ptr %lt_p, i32 0, i32 6
  %ltl_P = load ptr, ptr %ltl_pp, align 8
  %ltl_Q = load ptr, ptr %ltl_qp, align 8
  br label %eval_pred_masks

lt_chk_false:
  %lt_pvp = getelementptr inbounds %AstNode, ptr %lt_p, i32 0, i32 4
  %lt_pv = load i64, ptr %lt_pvp, align 8
  %lt_is_f = icmp eq i64 %lt_pv, 0
  br i1 %lt_is_f, label %q_iter_next, label %lt_go

lt_go:
  br label %eval_pred_masks

chk_temp:
  %is_t46 = icmp eq i32 %pk, 46
  br i1 %is_t46, label %chk_temp_op, label %chk_unsup_or_skip

chk_temp_op:
  %c0_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 5
  %c0 = load ptr, ptr %c0_p, align 8
  %c0_null = icmp eq ptr %c0, null
  br i1 %c0_null, label %chk_unsup_or_skip, label %chk_box_dia

chk_box_dia:
  %is_box = icmp eq i32 %po, 8
  br i1 %is_box, label %chk_box_inner, label %chk_dia

chk_box_inner:
  %c0k_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 0
  %c0o_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %c0k = load i32, ptr %c0k_p, align 4
  %c0o = load i32, ptr %c0o_p, align 4
  ; []<>P
  %in_t = icmp eq i32 %c0k, 46
  %in_d = icmp eq i32 %c0o, 9
  %is_ae = and i1 %in_t, %in_d
  br i1 %is_ae, label %mode_ae, label %chk_box_impl

chk_box_impl:
  ; [](P ~> Q)
  %bi_is_blt = call i1 @checker_is_bin(ptr %c0, i32 28)
  br i1 %bi_is_blt, label %mode_box_leadsto, label %chk_box_imp2

mode_box_leadsto:
  %blt_pp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %blt_qp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 6
  %blt_P = load ptr, ptr %blt_pp, align 8
  %blt_Q = load ptr, ptr %blt_qp, align 8
  br label %eval_pred_masks

chk_box_imp2:
  ; [](P => <>Q) or [](P => (Q ~> R))
  %bi_is_imp = call i1 @checker_is_bin(ptr %c0, i32 3)
  br i1 %bi_is_imp, label %box_impl_rhs, label %chk_box_safe_skip

box_impl_rhs:
  %bi_pp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %bi_rp = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 6
  %bi_P = load ptr, ptr %bi_pp, align 8
  %bi_rhs = load ptr, ptr %bi_rp, align 8
  %bi_is_lt = call i1 @checker_is_bin(ptr %bi_rhs, i32 28)
  br i1 %bi_is_lt, label %mode_box_impl, label %box_impl_chk_dia

box_impl_chk_dia:
  %bi_dia_q = call ptr @checker_tchild(ptr %bi_rhs, i32 9)
  %bi_is_dia = icmp ne ptr %bi_dia_q, null
  br i1 %bi_is_dia, label %box_impl_chk_ea, label %box_impl_chk_box

box_impl_chk_ea:
  ; Distinguish [](P => <>[]Q) [mode 15] vs [](P => <>Q) [mode 2]
  %bi_ea_q = call ptr @checker_tchild(ptr %bi_dia_q, i32 8)
  %bi_is_ea = icmp ne ptr %bi_ea_q, null
  br i1 %bi_is_ea, label %mode_box_impl_ea, label %mode_box_impl_dia

mode_box_impl_ea:
  br label %eval_pred_masks

box_impl_chk_box:
  ; [](P => []Q) [mode 12]
  %bi_box_q = call ptr @checker_tchild(ptr %bi_rhs, i32 8)
  %bi_is_box = icmp ne ptr %bi_box_q, null
  br i1 %bi_is_box, label %mode_box_impl_box, label %chk_box_safe_skip

mode_box_impl_box:
  br label %eval_pred_masks

mode_box_impl_dia:
  br label %eval_pred_masks

chk_box_safe_skip:
  ; Check [](\E x \in Dom : (P(x) => <>[]Q(x))) (e.g. bcastFolklore!ReliableChan)
  %bex_k = call i32 @checker_node_kind(ptr %c0)
  %bex_is_q = icmp eq i32 %bex_k, 20
  br i1 %bex_is_q, label %chk_bex_op, label %chk_box_safe_skip2

chk_bex_op:
  %bex_op_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %bex_op = load i32, ptr %bex_op_p, align 4
  %bex_is_ex = icmp eq i32 %bex_op, 2
  %bex_cnt_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 9
  %bex_cnt = load i64, ptr %bex_cnt_p, align 8
  %bex_c1 = icmp eq i64 %bex_cnt, 1
  %bex_ok1 = and i1 %bex_is_ex, %bex_c1
  br i1 %bex_ok1, label %chk_bex_body, label %chk_box_safe_skip2

chk_bex_body:
  %bex_it_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 8
  %bex_it = load ptr, ptr %bex_it_p, align 8
  %bex_b0 = load ptr, ptr %bex_it, align 8
  %bex_b0c_p = getelementptr inbounds %AstNode, ptr %bex_b0, i32 0, i32 9
  %bex_b0c = load i64, ptr %bex_b0c_p, align 8
  %bex_1var = icmp sle i64 %bex_b0c, 1
  %bex_bd_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %bex_bd = load ptr, ptr %bex_bd_p, align 8
  %bex_imp = call i1 @checker_is_bin(ptr %bex_bd, i32 3)
  %bex_ok2 = and i1 %bex_1var, %bex_imp
  br i1 %bex_ok2, label %chk_bex_ea, label %chk_box_safe_skip2

chk_bex_ea:
  %bex_pp = getelementptr inbounds %AstNode, ptr %bex_bd, i32 0, i32 5
  %bex_rp = getelementptr inbounds %AstNode, ptr %bex_bd, i32 0, i32 6
  %bex_P = load ptr, ptr %bex_pp, align 8
  %bex_R = load ptr, ptr %bex_rp, align 8
  %bex_dia = call ptr @checker_tchild(ptr %bex_R, i32 9)
  %bex_hd = icmp ne ptr %bex_dia, null
  br i1 %bex_hd, label %chk_bex_ea2, label %chk_box_safe_skip2

chk_bex_ea2:
  %bex_Q = call ptr @checker_tchild(ptr %bex_dia, i32 8)
  %bex_hq = icmp ne ptr %bex_Q, null
  br i1 %bex_hq, label %chk_bex_pure, label %chk_box_safe_skip2

chk_bex_pure:
  %bex_pt = call i1 @checker_has_temporal(ptr %mod, ptr %bex_P, i32 0)
  %bex_qt = call i1 @checker_has_temporal(ptr %mod, ptr %bex_Q, i32 0)
  %bex_anyt = or i1 %bex_pt, %bex_qt
  br i1 %bex_anyt, label %chk_box_safe_skip2, label %run_bex_ea

run_bex_ea:
  %bex_b0_hi = icmp sgt i64 %bex_b0c, 0
  br i1 %bex_b0_hi, label %bex_sym_it, label %bex_sym_op

bex_sym_it:
  %bex_bit_p = getelementptr inbounds %AstNode, ptr %bex_b0, i32 0, i32 8
  %bex_bit = load ptr, ptr %bex_bit_p, align 8
  %bex_s1 = load i32, ptr %bex_bit, align 4
  br label %bex_sym_ok

bex_sym_op:
  %bex_sym_p = getelementptr inbounds %AstNode, ptr %bex_b0, i32 0, i32 1
  %bex_s2 = load i32, ptr %bex_sym_p, align 4
  br label %bex_sym_ok

bex_sym_ok:
  %bex_sym = phi i32 [ %bex_s1, %bex_sym_it ], [ %bex_s2, %bex_sym_op ]
  %bex_dom_p = getelementptr inbounds %AstNode, ptr %bex_b0, i32 0, i32 5
  %bex_dom = load ptr, ptr %bex_dom_p, align 8
  %bex_rc = call i32 @checker_check_box_exists_impl_ea(
      ptr %scratch_arena, ptr %mod, ptr %alias_body,
      ptr %states_arr, i64 %V, ptr %adj_off, ptr %adj_to,
      ptr %fair_arr, i32 %fair_cnt,
      i32 %bex_sym, ptr %bex_dom, ptr %bex_P, ptr %bex_Q,
      ptr %allow, ptr %trigger, ptr %reach, ptr %in_scc,
      ptr %dfn, ptr %low, ptr %on_stk, ptr %t_stk, ptr %scc_buf, ptr %bfs_q, ptr %call_u, ptr %call_e)
  %bex_v13 = icmp eq i32 %bex_rc, 13
  br i1 %bex_v13, label %bex_ret_13, label %bex_chk_err

bex_ret_13:
  call void @arena_destroy(ptr %live_arena)
  ret i32 13

bex_chk_err:
  %bex_err = icmp ne i32 %bex_rc, 0
  br i1 %bex_err, label %chk_box_safe_skip2, label %q_iter_next

chk_box_safe_skip2:
  ; If []inner has NO temporal operators: unlabelled was already checked during BFS;
  ; labelled []P or [][A]_v must be checked here in liveness!
  %box_has_t = call i1 @checker_has_temporal(ptr %mod, ptr %c0, i32 0)
  br i1 %box_has_t, label %prop_unsupported, label %chk_box_lbl

chk_box_lbl:
  %pb_flp = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 3
  %pb_fl = load i32, ptr %pb_flp, align 4
  %pb_lbl_b = and i32 %pb_fl, 131072
  %pb_is_lbl = icmp ne i32 %pb_lbl_b, 0
  br i1 %pb_is_lbl, label %chk_lbl_box_go, label %q_iter_next

chk_lbl_box_go:
  %lbl_hp = call i1 @checker_has_prime(ptr %mod, ptr %c0, i32 0)
  %lbl_ck = load i32, ptr %c0, align 4
  %lbl_is_act = icmp eq i32 %lbl_ck, 45
  %lbl_act = or i1 %lbl_hp, %lbl_is_act
  br i1 %lbl_act, label %lbl_act_loop, label %lbl_st_loop

lbl_st_loop:
  %lsi = phi i64 [ 0, %chk_lbl_box_go ], [ %lsi_n, %lbl_st_next ]
  %ls_done = icmp sge i64 %lsi, %V
  br i1 %ls_done, label %q_iter_next, label %lbl_st_body

lbl_st_body:
  %ls_p = getelementptr inbounds ptr, ptr %states_arr, i64 %lsi
  %ls_st = load ptr, ptr %ls_p, align 8
  %ls_su = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %ls_st)
  %ls_r = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %c0)
  call void @eval_clear_state_cache()
  store i64 %ls_su, ptr %p_su, align 8
  %ls_err = icmp slt i32 %ls_r, 0
  br i1 %ls_err, label %lbl_err_75, label %lbl_st_chk

lbl_st_chk:
  %ls_ok = icmp eq i32 %ls_r, 1
  br i1 %ls_ok, label %lbl_st_next, label %lbl_viol_st

lbl_st_next:
  %lsi_n = add i64 %lsi, 1
  br label %lbl_st_loop

lbl_viol_st:
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2110)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 12

lbl_act_loop:
  %lau = phi i64 [ 0, %chk_lbl_box_go ], [ %lau_n, %lbl_act_unext ]
  %la_done = icmp sge i64 %lau, %V
  br i1 %la_done, label %q_iter_next, label %lbl_act_u

lbl_act_u:
  %la_ustp = getelementptr inbounds ptr, ptr %states_arr, i64 %lau
  %la_ust = load ptr, ptr %la_ustp, align 8
  %la_a0p = getelementptr inbounds i64, ptr %adj_off, i64 %lau
  %lau1 = add i64 %lau, 1
  %la_a1p = getelementptr inbounds i64, ptr %adj_off, i64 %lau1
  %la_es = load i64, ptr %la_a0p, align 8
  %la_ee = load i64, ptr %la_a1p, align 8
  br label %lbl_act_eloop

lbl_act_eloop:
  %lae = phi i64 [ %la_es, %lbl_act_u ], [ %lae_n, %lbl_act_enext ]
  %lae_done = icmp sge i64 %lae, %la_ee
  br i1 %lae_done, label %lbl_act_unext, label %lbl_act_ebody

lbl_act_ebody:
  %la_wp = getelementptr inbounds i32, ptr %adj_to, i64 %lae
  %la_w32 = load i32, ptr %la_wp, align 4
  %la_w = zext i32 %la_w32 to i64
  %la_wstp = getelementptr inbounds ptr, ptr %states_arr, i64 %la_w
  %la_wst = load ptr, ptr %la_wstp, align 8
  %la_su = load i64, ptr %p_su, align 8
  %la_r = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %c0, ptr %la_ust, ptr %la_wst)
  call void @eval_clear_state_cache()
  store i64 %la_su, ptr %p_su, align 8
  %lbl_aerr = icmp slt i32 %la_r, 0
  br i1 %lbl_aerr, label %lbl_err_75, label %lbl_act_chk

lbl_act_chk:
  %la_ok = icmp eq i32 %la_r, 1
  br i1 %la_ok, label %lbl_act_enext, label %lbl_viol_act

lbl_viol_act:
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2110)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 13

lbl_act_enext:
  %lae_n = add i64 %lae, 1
  br label %lbl_act_eloop

lbl_act_unext:
  %lau_n = add i64 %lau, 1
  br label %lbl_act_loop

lbl_err_75:
  br label %liveness_err_75

mode_box_impl:
  %bi_qp = getelementptr inbounds %AstNode, ptr %bi_rhs, i32 0, i32 5
  %bi_rrp = getelementptr inbounds %AstNode, ptr %bi_rhs, i32 0, i32 6
  %bi_Q = load ptr, ptr %bi_qp, align 8
  %bi_R = load ptr, ptr %bi_rrp, align 8
  br label %eval_pred_masks

mode_ae:
  %ae_p_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %ae_p = load ptr, ptr %ae_p_p, align 8
  %ae_k = call i32 @checker_node_kind(ptr %ae_p)
  %ae_is_act = icmp eq i32 %ae_k, 45
  br i1 %ae_is_act, label %mode_ae_act, label %mode_ae_state

mode_ae_state:
  %ae_c_ok = call i1 @checker_match_p_and_ae(ptr %ae_p, ptr %m9_p_all, ptr %m9_q_all)
  br i1 %ae_c_ok, label %mode_ae_nested, label %mode_ae_plain

mode_ae_nested:
  %aen_P = load ptr, ptr %m9_p_all, align 8
  %aen_Q = load ptr, ptr %m9_q_all, align 8
  br label %eval_pred_masks

mode_ae_plain:
  br label %eval_pred_masks

mode_ae_act:
  br label %eval_pred_masks

chk_dia:
  %is_dia = icmp eq i32 %po, 9
  br i1 %is_dia, label %chk_dia_inner, label %chk_prop_fair

chk_prop_fair:
  %is_pwf = icmp eq i32 %po, 10
  %is_psf = icmp eq i32 %po, 11
  %is_pf = or i1 %is_pwf, %is_psf
  br i1 %is_pf, label %mode_prop_fair, label %chk_unsup_or_skip

mode_prop_fair:
  %pf_c1p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 6
  %pf_vars = load ptr, ptr %pf_c1p, align 8
  %pf_m = select i1 %is_pwf, i32 16, i32 17
  %pfs0 = getelementptr inbounds %FairSpec, ptr %prop_fs, i32 0, i32 0
  %pfs2 = getelementptr inbounds %FairSpec, ptr %prop_fs, i32 0, i32 2
  %pfs3 = getelementptr inbounds %FairSpec, ptr %prop_fs, i32 0, i32 3
  store i32 %po, ptr %pfs0, align 4
  store ptr %c0, ptr %pfs2, align 8
  store ptr %pf_vars, ptr %pfs3, align 8
  br i1 %v_le_50k, label %pf_pre_uloop, label %mode_prop_fair_done

pf_pre_uloop:
  %pf_u = phi i64 [ 0, %mode_prop_fair ], [ %pf_u_n, %pf_pre_unext ]
  %pf_udone = icmp sge i64 %pf_u, %V
  br i1 %pf_udone, label %mode_prop_fair_done, label %pf_pre_ubody

pf_pre_ubody:
  %pf_ustp = getelementptr inbounds ptr, ptr %states_arr, i64 %pf_u
  %pf_ust = load ptr, ptr %pf_ustp, align 8
  %pf_su = load i64, ptr %p_su, align 8
  %pf_ufp = call i64 @state_fp(ptr %pf_ust)
  %pfec0 = getelementptr inbounds i64, ptr %pf_en_ctx, i64 0
  %pfec1 = getelementptr inbounds i64, ptr %pf_en_ctx, i64 1
  %pfec2 = getelementptr inbounds i64, ptr %pf_en_ctx, i64 2
  %pfec3 = getelementptr inbounds i64, ptr %pf_en_ctx, i64 3
  %pfec4 = getelementptr inbounds i64, ptr %pf_en_ctx, i64 4
  %pfec5 = getelementptr inbounds i64, ptr %pf_en_ctx, i64 5
  %pf_sc_pi = ptrtoint ptr %scratch_arena to i64
  %pf_mod_pi = ptrtoint ptr %mod to i64
  %pf_fv_pi = ptrtoint ptr %pf_vars to i64
  %pf_vu_pi = ptrtoint ptr %pf_ust to i64
  store i64 %pf_sc_pi, ptr %pfec0, align 8
  store i64 %pf_mod_pi, ptr %pfec1, align 8
  store i64 %pf_fv_pi, ptr %pfec2, align 8
  store i64 %pf_vu_pi, ptr %pfec3, align 8
  store i64 %pf_ufp, ptr %pfec4, align 8
  store i64 0, ptr %pfec5, align 8
  %pf_old_au = call i32 @eval_set_allow_unassigned(i32 1)
  %pf_nn = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %c0, ptr %pf_ust, ptr @checker_fair_en_cb, ptr %pf_en_ctx)
  call i32 @eval_set_allow_unassigned(i32 %pf_old_au)
  call void @eval_clear_state_cache()
  store i64 %pf_su, ptr %p_su, align 8
  %pf_nn_err = icmp slt i64 %pf_nn, 0
  br i1 %pf_nn_err, label %liveness_err_75, label %pf_pre_chk_v

pf_pre_chk_v:
  %pf_vars_nn = icmp ne ptr %pf_vars, null
  %pf_is_sf = icmp eq i32 %po, 11
  %pf_eval_v_ok = and i1 %pf_is_sf, %pf_vars_nn
  br i1 %pf_eval_v_ok, label %pf_pre_eval_v, label %pf_pre_chk

pf_pre_eval_v:
  call void @checker_init_env(ptr %fair_v_env, ptr %mod, ptr %pf_ust)
  %pf_vv = call ptr @eval_expr(ptr %scratch_arena, ptr %fair_v_env, ptr %pf_vars)
  %pf_vv_null = icmp eq ptr %pf_vv, null
  br i1 %pf_vv_null, label %liveness_err_75, label %pf_pre_chk

pf_pre_chk:
  %pf_hit = load i64, ptr %pfec5, align 8
  %pf_hit_err = icmp slt i64 %pf_hit, 0
  br i1 %pf_hit_err, label %liveness_err_75, label %pf_pre_unext

pf_pre_unext:
  %pf_u_n = add i64 %pf_u, 1
  br label %pf_pre_uloop

mode_prop_fair_done:
  br label %eval_pred_masks

chk_dia_inner:
  %c0_s = call ptr @checker_simplify_temporal(ptr %scratch_arena, ptr %mod, ptr %c0)
  %dk_p = getelementptr inbounds %AstNode, ptr %c0_s, i32 0, i32 0
  %do_p = getelementptr inbounds %AstNode, ptr %c0_s, i32 0, i32 1
  %dk = load i32, ptr %dk_p, align 4
  %do = load i32, ptr %do_p, align 4
  ; <>(P ~> Q) == ([]<>P) => ([]<>Q) [mode 20]
  %di_b11 = icmp eq i32 %dk, 11
  %di_28 = icmp eq i32 %do, 28
  %is_dia_lt = and i1 %di_b11, %di_28
  br i1 %is_dia_lt, label %mode_dia_lt, label %chk_dia_ea

mode_dia_lt:
  %dlt_pp = getelementptr inbounds %AstNode, ptr %c0_s, i32 0, i32 5
  %dlt_qp = getelementptr inbounds %AstNode, ptr %c0_s, i32 0, i32 6
  %dlt_P = load ptr, ptr %dlt_pp, align 8
  %dlt_Q = load ptr, ptr %dlt_qp, align 8
  br label %eval_pred_masks

chk_dia_ea:
  %di_t = icmp eq i32 %dk, 46
  %di_b = icmp eq i32 %do, 8
  %is_ea = and i1 %di_t, %di_b
  br i1 %is_ea, label %mode_ea, label %mode_ev

mode_ea:
  %ea_p_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %ea_p = load ptr, ptr %ea_p_p, align 8
  %ea_k = call i32 @checker_node_kind(ptr %ea_p)
  %ea_is_act = icmp eq i32 %ea_k, 45
  br i1 %ea_is_act, label %mode_ea_act, label %mode_ea_state

mode_ea_state:
  br label %eval_pred_masks

mode_ea_act:
  br label %eval_pred_masks

mode_ev:
  store i32 0, ptr %dia_clen_p, align 4
  %dc_ok = call i1 @checker_extract_dia_chain(ptr %mod, ptr %pbody, ptr %dia_chain, ptr %dia_clen_p, i32 0)
  %dc_len = load i32, ptr %dia_clen_p, align 4
  %is_deep_chain = icmp sgt i32 %dc_len, 2
  %use_deep = and i1 %dc_ok, %is_deep_chain
  br i1 %use_deep, label %mode_dia_chain_run, label %mode_ev_2

mode_dia_chain_run:
  %dcr_rc = call i32 @checker_check_dia_chain(
      ptr %scratch_arena, ptr %live_arena, ptr %mod, ptr %alias_body,
      ptr %states_arr, i64 %V, ptr %adj_off, ptr %adj_to,
      ptr %fair_arr, i32 %fair_cnt,
      ptr %dia_chain, i32 %dc_len,
      ptr %allow, ptr %trigger, ptr %reach, ptr %pmask, ptr %in_scc,
      ptr %dfn, ptr %low, ptr %on_stk, ptr %t_stk, ptr %scc_buf, ptr %bfs_q, ptr %call_u, ptr %call_e,
      i32 %psym)
  %dcr_v = icmp eq i32 %dcr_rc, 13
  br i1 %dcr_v, label %dcr_ret_13, label %dcr_chk_err

dcr_ret_13:
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 13

dcr_chk_err:
  %dcr_err = icmp ne i32 %dcr_rc, 0
  br i1 %dcr_err, label %prop_unsupported, label %q_iter_next

mode_ev_2:
  %ev_c_ok = call i1 @checker_match_p_and_dia(ptr %c0, ptr %m9_p_all, ptr %m9_q_all)
  br i1 %ev_c_ok, label %mode_ev_nested, label %mode_ev_plain

mode_ev_nested:
  %evn_P = load ptr, ptr %m9_p_all, align 8
  %evn_Q = load ptr, ptr %m9_q_all, align 8
  store i32 1, ptr %m9_ph_p, align 4
  br label %eval_pred_masks

mode_ev_plain:
  br label %eval_pred_masks

eval_pred_masks:
  %lmode = phi i32 [ 2, %lt_go ], [ 2, %mode_lt_ae ], [ 15, %mode_lt_box_m15 ], [ 22, %mode_lt_box_box ], [ 2, %mode_box_leadsto ], [ 2, %mode_box_impl_dia ], [ 1, %mode_ae_plain ], [ 10, %mode_ae_nested ], [ 10, %mode_conj_ae ], [ 5, %mode_ae_act ], [ 4, %mode_ea_state ], [ 6, %mode_ea_act ], [ 3, %mode_ev_plain ], [ 9, %mode_ev_nested ], [ 3, %m9_phase2 ], [ 7, %mode_impl ], [ 7, %mode_blt_chk_ea ], [ 25, %mode_ea_leadsto ], [ 26, %mode_ae_leadsto ], [ 21, %mode_box_imp_lt ], [ 8, %mode_box_impl ], [ 11, %mode_p_imp_dia ], [ 12, %mode_box_impl_box ], [ 13, %mode_p_imp_box ], [ 14, %mode_box_imp_dia ], [ 24, %mode_ae_imp_dia ], [ 15, %mode_box_impl_ea ], [ %pf_m, %mode_prop_fair_done ], [ 18, %mode_or_ae_act ], [ 23, %mode_box_or_dia ], [ 19, %mode_p_imp_ea ], [ 20, %mode_dia_lt ], [ 21, %mode_lt_lt ]
  %pred_p = phi ptr [ %lt_p, %lt_go ], [ %lt_p, %mode_lt_ae ], [ %lt_p, %mode_lt_box_m15 ], [ %lt_p_box, %mode_lt_box_box ], [ %blt_P, %mode_box_leadsto ], [ %bi_P, %mode_box_impl_dia ], [ %ae_p, %mode_ae_plain ], [ %aen_P, %mode_ae_nested ], [ %ca_P, %mode_conj_ae ], [ %ae_p, %mode_ae_act ], [ %ea_p, %mode_ea_state ], [ %ea_p, %mode_ea_act ], [ %c0, %mode_ev_plain ], [ %evn_P, %mode_ev_nested ], [ %pred_p, %m9_phase2 ], [ %im_P, %mode_impl ], [ %lt_bp, %mode_blt_chk_ea ], [ %lt_bp, %mode_ea_leadsto ], [ %lt_bp_dia, %mode_ae_leadsto ], [ %lbp_A, %mode_box_imp_lt ], [ %bi_P, %mode_box_impl ], [ %im_l, %mode_p_imp_dia ], [ %bi_P, %mode_box_impl_box ], [ %im_l, %mode_p_imp_box ], [ %im_lp_box, %mode_box_imp_dia ], [ %im_lp_ae, %mode_ae_imp_dia ], [ %bi_P, %mode_box_impl_ea ], [ null, %mode_prop_fair_done ], [ %oa_P, %mode_or_ae_act ], [ %bod_P, %mode_box_or_dia ], [ %im_l, %mode_p_imp_ea ], [ %dlt_P, %mode_dia_lt ], [ %ltl_P, %mode_lt_lt ]
  %pred_q = phi ptr [ %lt_q, %lt_go ], [ %lt_q_ae, %mode_lt_ae ], [ %lt_q_box, %mode_lt_box_m15 ], [ %lt_q_box, %mode_lt_box_box ], [ %blt_Q, %mode_box_leadsto ], [ %bi_dia_q, %mode_box_impl_dia ], [ null, %mode_ae_plain ], [ %aen_Q, %mode_ae_nested ], [ %ca_Q, %mode_conj_ae ], [ null, %mode_ae_act ], [ null, %mode_ea_state ], [ null, %mode_ea_act ], [ null, %mode_ev_plain ], [ %evn_Q, %mode_ev_nested ], [ null, %m9_phase2 ], [ %im_Q, %mode_impl ], [ %lt_q, %mode_blt_chk_ea ], [ %lt_q, %mode_ea_leadsto ], [ %lt_q, %mode_ae_leadsto ], [ %lbp_B, %mode_box_imp_lt ], [ %bi_Q, %mode_box_impl ], [ %im_rq_dia, %mode_p_imp_dia ], [ %bi_box_q, %mode_box_impl_box ], [ %im_rq_box, %mode_p_imp_box ], [ %im_rq_dia, %mode_box_imp_dia ], [ %im_rq_dia, %mode_ae_imp_dia ], [ %bi_ea_q, %mode_box_impl_ea ], [ null, %mode_prop_fair_done ], [ %oa_A, %mode_or_ae_act ], [ %bod_Q, %mode_box_or_dia ], [ %im_rq_ea, %mode_p_imp_ea ], [ %dlt_Q, %mode_dia_lt ], [ %ltl_Q, %mode_lt_lt ]
  %pred_r = phi ptr [ null, %lt_go ], [ null, %mode_lt_ae ], [ null, %mode_lt_box_m15 ], [ null, %mode_lt_box_box ], [ null, %mode_box_leadsto ], [ null, %mode_box_impl_dia ], [ null, %mode_ae_plain ], [ null, %mode_ae_nested ], [ null, %mode_conj_ae ], [ null, %mode_ae_act ], [ null, %mode_ea_state ], [ null, %mode_ea_act ], [ null, %mode_ev_plain ], [ null, %mode_ev_nested ], [ null, %m9_phase2 ], [ null, %mode_impl ], [ null, %mode_blt_chk_ea ], [ null, %mode_ea_leadsto ], [ null, %mode_ae_leadsto ], [ %lt_q, %mode_box_imp_lt ], [ %bi_R, %mode_box_impl ], [ null, %mode_p_imp_dia ], [ null, %mode_box_impl_box ], [ null, %mode_p_imp_box ], [ null, %mode_box_imp_dia ], [ null, %mode_ae_imp_dia ], [ null, %mode_box_impl_ea ], [ null, %mode_prop_fair_done ], [ null, %mode_or_ae_act ], [ null, %mode_box_or_dia ], [ null, %mode_p_imp_ea ], [ null, %mode_dia_lt ], [ %lt_q, %mode_lt_lt ]

  ; Reject unsupported nested temporal operators inside leaf state predicates!
  %chk_pt = call i1 @checker_has_temporal(ptr %mod, ptr %pred_p, i32 0)
  %chk_qt = call i1 @checker_has_temporal(ptr %mod, ptr %pred_q, i32 0)
  %chk_rt = call i1 @checker_has_temporal(ptr %mod, ptr %pred_r, i32 0)
  %chk_pqt = or i1 %chk_pt, %chk_qt
  %chk_anyt = or i1 %chk_pqt, %chk_rt
  br i1 %chk_anyt, label %prop_unsupported, label %mask_loop

mask_loop:
  %mi = phi i64 [ 0, %eval_pred_masks ], [ %mi_n, %mask_cont ]
  %ms_p = getelementptr inbounds ptr, ptr %states_arr, i64 %mi
  %mst = load ptr, ptr %ms_p, align 8
  %em_d = sub i32 %lmode, 5
  %is_em0 = icmp ult i32 %em_d, 2
  %em_d16 = sub i32 %lmode, 16
  %is_em16 = icmp ult i32 %em_d16, 2
  %is_em = or i1 %is_em0, %is_em16
  br i1 %is_em, label %mask_em, label %mask_eval

mask_em:
  br label %mask_store

mask_eval:
  %msu = load i64, ptr %p_su, align 8
  %m_bsym = load i32, ptr %cur_bsym_p, align 4
  %m_bval = load ptr, ptr %cur_bval_p, align 8
  %me_is21 = icmp eq i32 %lmode, 21
  br i1 %me_is21, label %mask_m21_r_first, label %mask_eval_p

mask_m21_r_first:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_21f = load i32, ptr %outer_sym_p, align 4
  %outer_val_21f = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_21f, ptr %outer_val_21f)
  %rr21f = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_r)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rr21f_e = icmp slt i32 %rr21f, 0
  br i1 %rr21f_e, label %prop_unsupported, label %mask_m21_r_chk

mask_m21_r_chk:
  %r21f_true = icmp eq i32 %rr21f, 1
  br i1 %r21f_true, label %mask_skip_zero, label %mask_eval_p

mask_eval_p:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_0 = load i32, ptr %outer_sym_p, align 4
  %outer_val_0 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_0, ptr %outer_val_0)
  %rp = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_p)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rp_err = icmp slt i32 %rp, 0
  br i1 %rp_err, label %prop_unsupported, label %mask_eval_ok

mask_eval_ok:
  %p_true = icmp eq i32 %rp, 1

  %is_m2 = icmp eq i32 %lmode, 2
  br i1 %is_m2, label %mask_m2, label %mask_chk78

mask_chk78:
  %is_m7 = icmp eq i32 %lmode, 7
  %is_m8x = icmp eq i32 %lmode, 8
  %is_m25 = icmp eq i32 %lmode, 25
  %is_m725 = or i1 %is_m7, %is_m25
  %is_m78 = or i1 %is_m725, %is_m8x
  br i1 %is_m78, label %mask_m78, label %mask_chk910

mask_chk910:
  %is_m9 = icmp eq i32 %lmode, 9
  %is_m10 = icmp eq i32 %lmode, 10
  %is_m910 = or i1 %is_m9, %is_m10
  br i1 %is_m910, label %mask_m910, label %mask_chk1115

mask_chk1115:
  %is_m11a = icmp sge i32 %lmode, 11
  %is_m15b = icmp sle i32 %lmode, 15
  %is_m1115a = and i1 %is_m11a, %is_m15b
  %is_m19m = icmp eq i32 %lmode, 19
  %is_m22m = icmp eq i32 %lmode, 22
  %is_m23m = icmp eq i32 %lmode, 23
  %is_m24m = icmp eq i32 %lmode, 24
  %is_m26m = icmp eq i32 %lmode, 26
  %is_m1115b = or i1 %is_m1115a, %is_m19m
  %is_m1115c = or i1 %is_m1115b, %is_m22m
  %is_m1115d = or i1 %is_m1115c, %is_m23m
  %is_m1115e = or i1 %is_m1115d, %is_m24m
  %is_m1115 = or i1 %is_m1115e, %is_m26m
  br i1 %is_m1115, label %mask_m1115, label %mask_chk2021

mask_chk2021:
  %is_m20 = icmp eq i32 %lmode, 20
  %is_m21 = icmp eq i32 %lmode, 21
  %is_m2021 = or i1 %is_m20, %is_m21
  br i1 %is_m2021, label %mask_m2021, label %mask_m134

mask_m2021:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_20 = load i32, ptr %outer_sym_p, align 4
  %outer_val_20 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_20, ptr %outer_val_20)
  %rq20 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rq20_e = icmp slt i32 %rq20, 0
  br i1 %rq20_e, label %prop_unsupported, label %mask_m2021_qok

mask_m2021_qok:
  %q_t20 = icmp eq i32 %rq20, 1
  br i1 %is_m21, label %mask_m21r, label %mask_m2021_join

mask_m21r:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_21 = load i32, ptr %outer_sym_p, align 4
  %outer_val_21 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_21, ptr %outer_val_21)
  %rr21 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_r)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rr21_e = icmp slt i32 %rr21, 0
  br i1 %rr21_e, label %prop_unsupported, label %mask_m21r_ok

mask_m21r_ok:
  %r_t21 = icmp eq i32 %rr21, 1
  br label %mask_m2021_join

mask_m2021_join:
  %rt21 = phi i1 [ false, %mask_m2021_qok ], [ %r_t21, %mask_m21r_ok ]
  %nq20 = xor i1 %q_t20, true
  %nr21 = xor i1 %rt21, true
  %a2021b = select i1 %is_m21, i1 %nr21, i1 %nq20
  %pm2021b = select i1 %is_m21, i1 %q_t20, i1 false
  %a2021 = zext i1 %a2021b to i8
  %t2021 = zext i1 %p_true to i8
  %pm2021 = zext i1 %pm2021b to i8
  br label %mask_store

mask_m1115:
  %is_m14_chk = icmp eq i32 %lmode, 14
  %is_m22_chk = icmp eq i32 %lmode, 22
  %is_14_or_22 = or i1 %is_m14_chk, %is_m22_chk
  %p_false_14 = xor i1 %p_true, true
  %m14_skip = and i1 %is_14_or_22, %p_false_14
  br i1 %m14_skip, label %mask_skip_zero, label %mask_m1115_go

mask_m1115_go:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %rq11 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rq11_e = icmp slt i32 %rq11, 0
  br i1 %rq11_e, label %prop_unsupported, label %mask_m1115_ok

mask_m1115_ok:
  %q_t11 = icmp eq i32 %rq11, 1
  %q_f11 = xor i1 %q_t11, true
  %m11_pp = getelementptr inbounds %State, ptr %mst, i32 0, i32 4
  %m11_par = load i64, ptr %m11_pp, align 8
  %m11_init = icmp slt i64 %m11_par, 0
  %m11_ip = and i1 %m11_init, %p_true
  %m11_inq = and i1 %m11_init, %q_f11
  %m11_ipnq = and i1 %m11_ip, %q_f11
  %m11_pnq = and i1 %p_true, %q_f11
  %is_m11 = icmp eq i32 %lmode, 11
  %is_m12 = icmp eq i32 %lmode, 12
  %is_m13 = icmp eq i32 %lmode, 13
  %is_m14m = icmp eq i32 %lmode, 14
  %is_m2346_a = or i1 %is_m23m, %is_m24m
  %is_m2346 = or i1 %is_m2346_a, %is_m26m
  %is_m11_or_2346 = or i1 %is_m11, %is_m2346
  %is_m13_19 = or i1 %is_m13, %is_m19m
  ; allow: m11/23/24/26=!Q, m12=1, m13=1, m14=P&&!Q, m15=1, m19=1, m22=P
  %al_a = select i1 %is_m11_or_2346, i1 %q_f11, i1 true
  %al_b = select i1 %is_m22_chk, i1 %p_true, i1 %al_a
  %al_1115 = select i1 %is_m14m, i1 %m11_pnq, i1 %al_b
  ; trigger: m11=init&&P&&!Q, m12=P, m13=init&&P, m14=init&&P&&!Q, m15=P, m19=init&&P, m23/m24=init&&!Q, m26=0
  %tr_a = select i1 %is_m13_19, i1 %m11_ip, i1 %p_true
  %tr_b = select i1 %is_m2346_a, i1 %m11_inq, i1 %tr_a
  %tr_c = select i1 %is_m26m, i1 false, i1 %tr_b
  %is_11_14 = or i1 %is_m11, %is_m14m
  %tr_1115 = select i1 %is_11_14, i1 %m11_ipnq, i1 %tr_c
  ; pmask: m12/m13=Q, m23=!P, m24/m26=P, others=!Q
  %is_12_13 = or i1 %is_m12, %is_m13
  %is_24_26 = or i1 %is_m24m, %is_m26m
  %pm_a = select i1 %is_12_13, i1 %q_t11, i1 %q_f11
  %pm_b = select i1 %is_m23m, i1 %p_false_14, i1 %pm_a
  %pm_1115 = select i1 %is_24_26, i1 %p_true, i1 %pm_b
  %a1115 = zext i1 %al_1115 to i8
  %t1115 = zext i1 %tr_1115 to i8
  %pm1115 = zext i1 %pm_1115 to i8
  br label %mask_store

mask_m910:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_1 = load i32, ptr %outer_sym_p, align 4
  %outer_val_1 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_1, ptr %outer_val_1)
  %rq9 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rq9_e = icmp slt i32 %rq9, 0
  br i1 %rq9_e, label %prop_unsupported, label %mask_m910_ok

mask_m910_ok:
  %q_true9 = icmp eq i32 %rq9, 1
  %q_false9 = xor i1 %q_true9, true
  ; Mode 9: allow = !Q, trigger = P && !Q, pmask = P
  ; Mode 10: allow = 1, trigger = P, pmask = Q
  %a910b = select i1 %is_m10, i1 true, i1 %q_false9
  %p_and_nq9 = and i1 %p_true, %q_false9
  %t910b = select i1 %is_m10, i1 %p_true, i1 %p_and_nq9
  %pm910b = select i1 %is_m10, i1 %q_true9, i1 %p_true
  %a910 = zext i1 %a910b to i8
  %t910 = zext i1 %t910b to i8
  %pm910 = zext i1 %pm910b to i8
  br label %mask_store

mask_m78:
  %is_m7_chk = icmp eq i32 %lmode, 7
  %p_false_7 = xor i1 %p_true, true
  %m7_skip = and i1 %is_m7_chk, %p_false_7
  br i1 %m7_skip, label %mask_skip_zero, label %mask_m78_go

mask_m78_go:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_2 = load i32, ptr %outer_sym_p, align 4
  %outer_val_2 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_2, ptr %outer_val_2)
  %rq7 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rq7_e = icmp slt i32 %rq7, 0
  br i1 %rq7_e, label %prop_unsupported, label %mask_m78_ok

mask_m78_ok:
  %q_true7 = icmp eq i32 %rq7, 1
  br i1 %is_m8x, label %mask_m8r, label %mask_m78_join

mask_m8r:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_3 = load i32, ptr %outer_sym_p, align 4
  %outer_val_3 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_3, ptr %outer_val_3)
  %rr8 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_r)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rr8_e = icmp slt i32 %rr8, 0
  br i1 %rr8_e, label %prop_unsupported, label %mask_m8r_ok

mask_m8r_ok:
  %r_true8 = icmp eq i32 %rr8, 1
  br label %mask_m78_join

mask_m78_join:
  %r_t = phi i1 [ false, %mask_m78_ok ], [ %r_true8, %mask_m8r_ok ]
  %not_r = xor i1 %r_t, true
  %a78b = select i1 %is_m8x, i1 %not_r, i1 %p_true
  %q_and_nr = and i1 %q_true7, %not_r
  %t78b = select i1 %is_m8x, i1 %q_and_nr, i1 %q_true7
  %a78 = zext i1 %a78b to i8
  %t78 = zext i1 %t78b to i8
  %pm78 = zext i1 %p_true to i8
  br label %mask_store

mask_m2:
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %mst, i32 %m_bsym, ptr %m_bval)
  %outer_sym_4 = load i32, ptr %outer_sym_p, align 4
  %outer_val_4 = load ptr, ptr %outer_val_p, align 8
  call void @checker_add_outer_env(ptr %env, ptr %outer_env, ptr %mod, ptr %mst, i32 %outer_sym_4, ptr %outer_val_4)
  %rq = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %rq_e = icmp slt i32 %rq, 0
  br i1 %rq_e, label %prop_unsupported, label %mask_m2_ok

mask_m2_ok:
  %q_false = icmp eq i32 %rq, 0
  %a2 = zext i1 %q_false to i8
  %t2b = and i1 %p_true, %q_false
  %t2 = zext i1 %t2b to i8
  br label %mask_store

mask_m134:
  %p_false = xor i1 %p_true, true
  %is_m4 = icmp eq i32 %lmode, 4
  %a134b = select i1 %is_m4, i1 true, i1 %p_false
  %a134 = zext i1 %a134b to i8
  %is_m3 = icmp eq i32 %lmode, 3
  %ppar_p = getelementptr inbounds %State, ptr %mst, i32 0, i32 4
  %ppar = load i64, ptr %ppar_p, align 8
  %is_init_st = icmp slt i64 %ppar, 0
  %t3b = and i1 %is_init_st, %p_false
  %t134b = select i1 %is_m3, i1 %t3b, i1 %p_false
  %t134 = zext i1 %t134b to i8
  br label %mask_store

mask_skip_zero:
  br label %mask_store

mask_store:
  %av = phi i8 [ 1, %mask_em ], [ 0, %mask_skip_zero ], [ %a2, %mask_m2_ok ], [ %a134, %mask_m134 ], [ %a78, %mask_m78_join ], [ %a910, %mask_m910_ok ], [ %a1115, %mask_m1115_ok ], [ %a2021, %mask_m2021_join ]
  %tv = phi i8 [ 0, %mask_em ], [ 0, %mask_skip_zero ], [ %t2, %mask_m2_ok ], [ %t134, %mask_m134 ], [ %t78, %mask_m78_join ], [ %t910, %mask_m910_ok ], [ %t1115, %mask_m1115_ok ], [ %t2021, %mask_m2021_join ]
  %pmv = phi i8 [ 0, %mask_em ], [ 0, %mask_skip_zero ], [ 0, %mask_m2_ok ], [ 0, %mask_m134 ], [ %pm78, %mask_m78_join ], [ %pm910, %mask_m910_ok ], [ %pm1115, %mask_m1115_ok ], [ %pm2021, %mask_m2021_join ]
  %ap = getelementptr inbounds i8, ptr %allow, i64 %mi
  %tp_m = getelementptr inbounds i8, ptr %trigger, i64 %mi
  %rp_m = getelementptr inbounds i8, ptr %reach, i64 %mi
  %pm_p = getelementptr inbounds i8, ptr %pmask, i64 %mi
  %df_p = getelementptr inbounds i64, ptr %dfn, i64 %mi
  %os_p = getelementptr inbounds i8, ptr %on_stk, i64 %mi
  store i8 %av, ptr %ap, align 1
  store i8 %tv, ptr %tp_m, align 1
  store i8 0, ptr %rp_m, align 1
  store i8 %pmv, ptr %pm_p, align 1
  store i64 0, ptr %df_p, align 8
  store i8 0, ptr %os_p, align 1
  br label %mask_cont

mask_cont:
  %mi_n = add i64 %mi, 1
  %mmore = icmp slt i64 %mi_n, %V
  br i1 %mmore, label %mask_loop, label %pre_m8

pre_m8:
  %is_m8b = icmp eq i32 %lmode, 8
  br i1 %is_m8b, label %pr_init, label %pre_m9

pre_m9:
  %is_m9b = icmp eq i32 %lmode, 9
  br i1 %is_m9b, label %m9_init, label %compute_reach

m9_init:
  ; BFS from init states through !P states (pmask==0), marking first-P boundary in reach[]
  store i64 0, ptr %q_head_p, align 8
  store i64 0, ptr %q_tail_p, align 8
  br label %m9_seed

m9_seed:
  %m9i = phi i64 [ 0, %m9_init ], [ %m9i_n, %m9_seed_c ]
  %m9sp = getelementptr inbounds ptr, ptr %states_arr, i64 %m9i
  %m9st = load ptr, ptr %m9sp, align 8
  %m9pp = getelementptr inbounds %State, ptr %m9st, i32 0, i32 4
  %m9par = load i64, ptr %m9pp, align 8
  %m9_is_i = icmp slt i64 %m9par, 0
  br i1 %m9_is_i, label %m9_seed_add, label %m9_seed_c

m9_seed_add:
  %m9r_p = getelementptr inbounds i8, ptr %reach, i64 %m9i
  store i8 1, ptr %m9r_p, align 1
  %m9pm_p = getelementptr inbounds i8, ptr %pmask, i64 %m9i
  %m9pm = load i8, ptr %m9pm_p, align 1
  %m9_notp = icmp eq i8 %m9pm, 0
  br i1 %m9_notp, label %m9_seed_push, label %m9_seed_c

m9_seed_push:
  %m9qt = load i64, ptr %q_tail_p, align 8
  %m9qs = getelementptr inbounds i64, ptr %bfs_q, i64 %m9qt
  store i64 %m9i, ptr %m9qs, align 8
  %m9qt1 = add i64 %m9qt, 1
  store i64 %m9qt1, ptr %q_tail_p, align 8
  br label %m9_seed_c

m9_seed_c:
  %m9i_n = add i64 %m9i, 1
  %m9sm = icmp slt i64 %m9i_n, %V
  br i1 %m9sm, label %m9_seed, label %m9_bfs

m9_bfs:
  %m9qh = load i64, ptr %q_head_p, align 8
  %m9qt2 = load i64, ptr %q_tail_p, align 8
  %m9m = icmp slt i64 %m9qh, %m9qt2
  br i1 %m9m, label %m9_pop, label %pr_fix

m9_pop:
  %m9up = getelementptr inbounds i64, ptr %bfs_q, i64 %m9qh
  %m9u = load i64, ptr %m9up, align 8
  %m9qh1 = add i64 %m9qh, 1
  store i64 %m9qh1, ptr %q_head_p, align 8
  %m9a0 = getelementptr inbounds i64, ptr %adj_off, i64 %m9u
  %m9u1 = add i64 %m9u, 1
  %m9a1 = getelementptr inbounds i64, ptr %adj_off, i64 %m9u1
  %m9es = load i64, ptr %m9a0, align 8
  %m9ee = load i64, ptr %m9a1, align 8
  %m9he = icmp slt i64 %m9es, %m9ee
  br i1 %m9he, label %m9_e, label %m9_bfs

m9_e:
  %m9ei = phi i64 [ %m9es, %m9_pop ], [ %m9ei_n, %m9_ec ]
  %m9wp = getelementptr inbounds i32, ptr %adj_to, i64 %m9ei
  %m9w32 = load i32, ptr %m9wp, align 4
  %m9w = zext i32 %m9w32 to i64
  %m9wr = getelementptr inbounds i8, ptr %reach, i64 %m9w
  %m9wrv = load i8, ptr %m9wr, align 1
  %m9new = icmp eq i8 %m9wrv, 0
  br i1 %m9new, label %m9_mark, label %m9_ec

m9_mark:
  store i8 1, ptr %m9wr, align 1
  %m9wpm_p = getelementptr inbounds i8, ptr %pmask, i64 %m9w
  %m9wpm = load i8, ptr %m9wpm_p, align 1
  %m9w_np = icmp eq i8 %m9wpm, 0
  br i1 %m9w_np, label %m9_push, label %m9_ec

m9_push:
  %m9qt3 = load i64, ptr %q_tail_p, align 8
  %m9qs3 = getelementptr inbounds i64, ptr %bfs_q, i64 %m9qt3
  store i64 %m9w, ptr %m9qs3, align 8
  %m9qt4 = add i64 %m9qt3, 1
  store i64 %m9qt4, ptr %q_tail_p, align 8
  br label %m9_ec

m9_ec:
  %m9ei_n = add i64 %m9ei, 1
  %m9em = icmp slt i64 %m9ei_n, %m9ee
  br i1 %m9em, label %m9_e, label %m9_bfs

pr_init:
  store i64 0, ptr %q_head_p, align 8
  store i64 0, ptr %q_tail_p, align 8
  br label %pr_seed

pr_seed:
  %psi = phi i64 [ 0, %pr_init ], [ %psi_n, %pr_seed_cont ]
  %psm_p = getelementptr inbounds i8, ptr %pmask, i64 %psi
  %psm = load i8, ptr %psm_p, align 1
  %psm_b = icmp ne i8 %psm, 0
  br i1 %psm_b, label %pr_seed_add, label %pr_seed_cont

pr_seed_add:
  %psr_p = getelementptr inbounds i8, ptr %reach, i64 %psi
  store i8 1, ptr %psr_p, align 1
  %pst = load i64, ptr %q_tail_p, align 8
  %psq = getelementptr inbounds i64, ptr %bfs_q, i64 %pst
  store i64 %psi, ptr %psq, align 8
  %pst1 = add i64 %pst, 1
  store i64 %pst1, ptr %q_tail_p, align 8
  br label %pr_seed_cont

pr_seed_cont:
  %psi_n = add i64 %psi, 1
  %psmore = icmp slt i64 %psi_n, %V
  br i1 %psmore, label %pr_seed, label %pr_bfs

pr_bfs:
  %pqh = load i64, ptr %q_head_p, align 8
  %pqt = load i64, ptr %q_tail_p, align 8
  %pq_more = icmp slt i64 %pqh, %pqt
  br i1 %pq_more, label %pr_pop, label %pr_fix

pr_pop:
  %pqu_p = getelementptr inbounds i64, ptr %bfs_q, i64 %pqh
  %pqu = load i64, ptr %pqu_p, align 8
  %pqh1 = add i64 %pqh, 1
  store i64 %pqh1, ptr %q_head_p, align 8
  %pa0 = getelementptr inbounds i64, ptr %adj_off, i64 %pqu
  %pqu1 = add i64 %pqu, 1
  %pa1 = getelementptr inbounds i64, ptr %adj_off, i64 %pqu1
  %pe_s = load i64, ptr %pa0, align 8
  %pe_e = load i64, ptr %pa1, align 8
  %pe_has = icmp slt i64 %pe_s, %pe_e
  br i1 %pe_has, label %pr_e, label %pr_bfs

pr_e:
  %pei = phi i64 [ %pe_s, %pr_pop ], [ %pei_n, %pr_e_cont ]
  %pwp = getelementptr inbounds i32, ptr %adj_to, i64 %pei
  %pw32 = load i32, ptr %pwp, align 4
  %pw = zext i32 %pw32 to i64
  %pwr = getelementptr inbounds i8, ptr %reach, i64 %pw
  %pwrv = load i8, ptr %pwr, align 1
  %pw_new = icmp eq i8 %pwrv, 0
  br i1 %pw_new, label %pr_push, label %pr_e_cont

pr_push:
  store i8 1, ptr %pwr, align 1
  %pqt2 = load i64, ptr %q_tail_p, align 8
  %pqs2 = getelementptr inbounds i64, ptr %bfs_q, i64 %pqt2
  store i64 %pw, ptr %pqs2, align 8
  %pqt3 = add i64 %pqt2, 1
  store i64 %pqt3, ptr %q_tail_p, align 8
  br label %pr_e_cont

pr_e_cont:
  %pei_n = add i64 %pei, 1
  %pe_m = icmp slt i64 %pei_n, %pe_e
  br i1 %pe_m, label %pr_e, label %pr_bfs

pr_fix:
  br label %pr_fix_loop

pr_fix_loop:
  %pfi = phi i64 [ 0, %pr_fix ], [ %pfi_n, %pr_fix_loop ]
  %pft_p = getelementptr inbounds i8, ptr %trigger, i64 %pfi
  %pfr_p = getelementptr inbounds i8, ptr %reach, i64 %pfi
  %pft = load i8, ptr %pft_p, align 1
  %pfr = load i8, ptr %pfr_p, align 1
  %pfn = and i8 %pft, %pfr
  store i8 %pfn, ptr %pft_p, align 1
  store i8 0, ptr %pfr_p, align 1
  %pfi_n = add i64 %pfi, 1
  %pf_more = icmp slt i64 %pfi_n, %V
  br i1 %pf_more, label %pr_fix_loop, label %compute_reach

; Compute reachability in allowed subgraph from trigger states (for mode 2 & 3)
compute_reach:
  store i64 0, ptr %q_head_p, align 8
  store i64 0, ptr %q_tail_p, align 8
  br label %seed_r_loop

seed_r_loop:
  %sri = phi i64 [ 0, %compute_reach ], [ %sri_n, %seed_r_cont ]
  %sr_tp = getelementptr inbounds i8, ptr %trigger, i64 %sri
  %sr_tv = load i8, ptr %sr_tp, align 1
  %sr_ok = icmp ne i8 %sr_tv, 0
  br i1 %sr_ok, label %seed_r_add, label %seed_r_cont

seed_r_add:
  %sr_rp = getelementptr inbounds i8, ptr %reach, i64 %sri
  store i8 1, ptr %sr_rp, align 1
  %qt = load i64, ptr %q_tail_p, align 8
  %qs = getelementptr inbounds i64, ptr %bfs_q, i64 %qt
  store i64 %sri, ptr %qs, align 8
  %qt1 = add i64 %qt, 1
  store i64 %qt1, ptr %q_tail_p, align 8
  br label %seed_r_cont

seed_r_cont:
  %sri_n = add i64 %sri, 1
  %srmore = icmp slt i64 %sri_n, %V
  br i1 %srmore, label %seed_r_loop, label %r_bfs_loop

r_bfs_loop:
  %qh = load i64, ptr %q_head_p, align 8
  %qt_c = load i64, ptr %q_tail_p, align 8
  %r_more = icmp slt i64 %qh, %qt_c
  br i1 %r_more, label %r_bfs_pop, label %chk_reach_safety

chk_reach_safety:
  %is_rs12 = icmp eq i32 %lmode, 12
  %is_rs13 = icmp eq i32 %lmode, 13
  %is_rs = or i1 %is_rs12, %is_rs13
  br i1 %is_rs, label %rs_loop, label %chk_m23_bfs

chk_m23_bfs:
  %is_m23_bfs = icmp eq i32 %lmode, 23
  br i1 %is_m23_bfs, label %m23_pass2_init, label %tarjan_start

m23_pass2_init:
  store i64 0, ptr %q_head_p, align 8
  store i64 0, ptr %q_tail_p, align 8
  br label %m23_seed_loop

m23_seed_loop:
  %m23i = phi i64 [ 0, %m23_pass2_init ], [ %m23i_n, %m23_seed_next ]
  %m23_rp = getelementptr inbounds i8, ptr %reach, i64 %m23i
  %m23_rv = load i8, ptr %m23_rp, align 1
  %m23_pmp = getelementptr inbounds i8, ptr %pmask, i64 %m23i
  %m23_pmv = load i8, ptr %m23_pmp, align 1
  %m23_r1 = icmp ne i8 %m23_rv, 0
  %m23_q1 = icmp ne i8 %m23_pmv, 0
  %m23_keep = and i1 %m23_r1, %m23_q1
  br i1 %m23_keep, label %m23_seed_add, label %m23_seed_clr

m23_seed_add:
  store i8 1, ptr %m23_rp, align 1
  %m23qt = load i64, ptr %q_tail_p, align 8
  %m23qs = getelementptr inbounds i64, ptr %bfs_q, i64 %m23qt
  store i64 %m23i, ptr %m23qs, align 8
  %m23qt1 = add i64 %m23qt, 1
  store i64 %m23qt1, ptr %q_tail_p, align 8
  br label %m23_seed_next

m23_seed_clr:
  store i8 0, ptr %m23_rp, align 1
  br label %m23_seed_next

m23_seed_next:
  %m23i_n = add i64 %m23i, 1
  %m23_more = icmp slt i64 %m23i_n, %V
  br i1 %m23_more, label %m23_seed_loop, label %m23_bfs_loop

m23_bfs_loop:
  %m23qh = load i64, ptr %q_head_p, align 8
  %m23qt_c = load i64, ptr %q_tail_p, align 8
  %m23_rm = icmp slt i64 %m23qh, %m23qt_c
  br i1 %m23_rm, label %m23_bfs_pop, label %tarjan_start

m23_bfs_pop:
  %m23qu_p = getelementptr inbounds i64, ptr %bfs_q, i64 %m23qh
  %m23qu = load i64, ptr %m23qu_p, align 8
  %m23qh1 = add i64 %m23qh, 1
  store i64 %m23qh1, ptr %q_head_p, align 8
  %m23a0 = getelementptr inbounds i64, ptr %adj_off, i64 %m23qu
  %m23qu1 = add i64 %m23qu, 1
  %m23a1 = getelementptr inbounds i64, ptr %adj_off, i64 %m23qu1
  %m23e_s = load i64, ptr %m23a0, align 8
  %m23e_e = load i64, ptr %m23a1, align 8
  %m23h_e = icmp slt i64 %m23e_s, %m23e_e
  br i1 %m23h_e, label %m23_e_loop, label %m23_bfs_loop

m23_e_loop:
  %m23ei = phi i64 [ %m23e_s, %m23_bfs_pop ], [ %m23ei_n, %m23_e_cont ]
  %m23wp = getelementptr inbounds i32, ptr %adj_to, i64 %m23ei
  %m23w32 = load i32, ptr %m23wp, align 4
  %m23w = zext i32 %m23w32 to i64
  %m23wa = getelementptr inbounds i8, ptr %allow, i64 %m23w
  %m23wav = load i8, ptr %m23wa, align 1
  %m23wr = getelementptr inbounds i8, ptr %reach, i64 %m23w
  %m23wrv = load i8, ptr %m23wr, align 1
  %m23ok1 = icmp ne i8 %m23wav, 0
  %m23ok2 = icmp eq i8 %m23wrv, 0
  %m23add = and i1 %m23ok1, %m23ok2
  br i1 %m23add, label %m23_e_push, label %m23_e_cont

m23_e_push:
  store i8 1, ptr %m23wr, align 1
  %m23rqt = load i64, ptr %q_tail_p, align 8
  %m23rqs = getelementptr inbounds i64, ptr %bfs_q, i64 %m23rqt
  store i64 %m23w, ptr %m23rqs, align 8
  %m23rqt1 = add i64 %m23rqt, 1
  store i64 %m23rqt1, ptr %q_tail_p, align 8
  br label %m23_e_cont

m23_e_cont:
  %m23ei_n = add i64 %m23ei, 1
  %m23e_m = icmp slt i64 %m23ei_n, %m23e_e
  br i1 %m23e_m, label %m23_e_loop, label %m23_bfs_loop

rs_loop:
  %rsi = phi i64 [ 0, %chk_reach_safety ], [ %rsi_n, %rs_cont ]
  %rs_rp = getelementptr inbounds i8, ptr %reach, i64 %rsi
  %rs_rv = load i8, ptr %rs_rp, align 1
  %rs_pmp = getelementptr inbounds i8, ptr %pmask, i64 %rsi
  %rs_pmv = load i8, ptr %rs_pmp, align 1
  %rs_r1 = icmp ne i8 %rs_rv, 0
  %rs_q0 = icmp eq i8 %rs_pmv, 0
  %rs_bad = and i1 %rs_r1, %rs_q0
  br i1 %rs_bad, label %rs_violated, label %rs_cont

rs_cont:
  %rsi_n = add i64 %rsi, 1
  %rs_more = icmp slt i64 %rsi_n, %V
  br i1 %rs_more, label %rs_loop, label %q_iter_next

rs_violated:
  call void @checker_tool_start(i64 2116, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2116)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %rsi)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  %rs_rc = select i1 %is_rs, i32 12, i32 13
  ret i32 %rs_rc

r_bfs_pop:
  %qu_p = getelementptr inbounds i64, ptr %bfs_q, i64 %qh
  %qu = load i64, ptr %qu_p, align 8
  %qh1 = add i64 %qh, 1
  store i64 %qh1, ptr %q_head_p, align 8
  %ra0 = getelementptr inbounds i64, ptr %adj_off, i64 %qu
  %qu1 = add i64 %qu, 1
  %ra1 = getelementptr inbounds i64, ptr %adj_off, i64 %qu1
  %re_s = load i64, ptr %ra0, align 8
  %re_e = load i64, ptr %ra1, align 8
  %rh_e = icmp slt i64 %re_s, %re_e
  br i1 %rh_e, label %r_e_loop, label %r_bfs_loop

r_e_loop:
  %rei = phi i64 [ %re_s, %r_bfs_pop ], [ %rei_n, %r_e_cont ]
  %rwp = getelementptr inbounds i32, ptr %adj_to, i64 %rei
  %rw32 = load i32, ptr %rwp, align 4
  %rw = zext i32 %rw32 to i64
  %rwa = getelementptr inbounds i8, ptr %allow, i64 %rw
  %rwav = load i8, ptr %rwa, align 1
  %rwr = getelementptr inbounds i8, ptr %reach, i64 %rw
  %rwrv = load i8, ptr %rwr, align 1
  %rw_ok1 = icmp ne i8 %rwav, 0
  %rw_ok2 = icmp eq i8 %rwrv, 0
  %rw_add = and i1 %rw_ok1, %rw_ok2
  br i1 %rw_add, label %r_e_push, label %r_e_cont

r_e_push:
  store i8 1, ptr %rwr, align 1
  %rqt = load i64, ptr %q_tail_p, align 8
  %rqs = getelementptr inbounds i64, ptr %bfs_q, i64 %rqt
  store i64 %rw, ptr %rqs, align 8
  %rqt1 = add i64 %rqt, 1
  store i64 %rqt1, ptr %q_tail_p, align 8
  br label %r_e_cont

r_e_cont:
  %rei_n = add i64 %rei, 1
  %re_m = icmp slt i64 %rei_n, %re_e
  br i1 %re_m, label %r_e_loop, label %r_bfs_loop

; Iterative Tarjan's SCC over allowed & reachable subgraph
tarjan_start:
  %ts_is5 = icmp eq i32 %lmode, 5
  %ts_is6 = icmp eq i32 %lmode, 6
  %ts_act_pre = or i1 %ts_is5, %ts_is6
  br i1 %ts_act_pre, label %act_pre_chk_e, label %tarjan_go

act_pre_chk_e:
  %ap_has_e = icmp sgt i64 %E, 0
  br i1 %ap_has_e, label %act_pre_uloop, label %act_pre_stut_loop

act_pre_uloop:
  %ap_u = phi i64 [ 0, %act_pre_chk_e ], [ %ap_u_n, %act_pre_unext ]
  %ap_udone = icmp sge i64 %ap_u, %V
  br i1 %ap_udone, label %tarjan_go, label %act_pre_ubody

act_pre_ubody:
  %ap_ustp = getelementptr inbounds ptr, ptr %states_arr, i64 %ap_u
  %ap_ust = load ptr, ptr %ap_ustp, align 8
  %ap_ao0 = getelementptr inbounds i64, ptr %adj_off, i64 %ap_u
  %ap_u1 = add i64 %ap_u, 1
  %ap_ao1 = getelementptr inbounds i64, ptr %adj_off, i64 %ap_u1
  %ap_es = load i64, ptr %ap_ao0, align 8
  %ap_ee = load i64, ptr %ap_ao1, align 8
  br label %act_pre_eloop

act_pre_eloop:
  %ap_ei = phi i64 [ %ap_es, %act_pre_ubody ], [ %ap_ei_n, %act_pre_enext ]
  %ap_edone = icmp sge i64 %ap_ei, %ap_ee
  br i1 %ap_edone, label %act_pre_unext, label %act_pre_ebody

act_pre_ebody:
  %ap_wp = getelementptr inbounds i32, ptr %adj_to, i64 %ap_ei
  %ap_w32 = load i32, ptr %ap_wp, align 4
  %ap_w = zext i32 %ap_w32 to i64
  %ap_wstp = getelementptr inbounds ptr, ptr %states_arr, i64 %ap_w
  %ap_wst = load ptr, ptr %ap_wstp, align 8
  %ap_su = load i64, ptr %p_su, align 8
  %ap_rc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %pred_p, ptr %ap_ust, ptr %ap_wst)
  call void @eval_clear_state_cache()
  store i64 %ap_su, ptr %p_su, align 8
  %ap_err = icmp slt i32 %ap_rc, 0
  br i1 %ap_err, label %liveness_err_75, label %act_pre_enext

act_pre_enext:
  %ap_ei_n = add i64 %ap_ei, 1
  br label %act_pre_eloop

act_pre_unext:
  %ap_u_n = add i64 %ap_u, 1
  br label %act_pre_uloop

act_pre_stut_loop:
  %aps_u = phi i64 [ 0, %act_pre_chk_e ], [ %aps_u_n, %act_pre_stut_next ]
  %aps_done = icmp sge i64 %aps_u, %V
  br i1 %aps_done, label %tarjan_go, label %act_pre_stut_body

act_pre_stut_body:
  %aps_ustp = getelementptr inbounds ptr, ptr %states_arr, i64 %aps_u
  %aps_ust = load ptr, ptr %aps_ustp, align 8
  %aps_su = load i64, ptr %p_su, align 8
  %aps_rc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %pred_p, ptr %aps_ust, ptr %aps_ust)
  call void @eval_clear_state_cache()
  store i64 %aps_su, ptr %p_su, align 8
  %aps_err = icmp slt i32 %aps_rc, 0
  br i1 %aps_err, label %liveness_err_75, label %act_pre_stut_next

act_pre_stut_next:
  %aps_u_n = add i64 %aps_u, 1
  br label %act_pre_stut_loop

tarjan_go:
  store i64 0, ptr %t_timer_p, align 8
  store i64 0, ptr %t_top_p, align 8
  br label %t_root_loop

t_root_loop:
  %ru = phi i64 [ 0, %tarjan_go ], [ %ru_n, %t_root_cont ]
  %ra_p = getelementptr inbounds i8, ptr %allow, i64 %ru
  %ra_v = load i8, ptr %ra_p, align 1
  %rd_p = getelementptr inbounds i64, ptr %dfn, i64 %ru
  %rd_v = load i64, ptr %rd_p, align 8
  %ru_ok1 = icmp ne i8 %ra_v, 0
  %ru_ok2 = icmp eq i64 %rd_v, 0
  %ru_go = and i1 %ru_ok1, %ru_ok2
  br i1 %ru_go, label %t_dfs_init, label %t_root_cont

t_dfs_init:
  ; Push root onto explicit DFS call stack (call_u[0]=ru, call_e[0]=adj_off[ru])
  %tm0 = load i64, ptr %t_timer_p, align 8
  %tm1 = add i64 %tm0, 1
  store i64 %tm1, ptr %t_timer_p, align 8
  store i64 %tm1, ptr %rd_p, align 8
  %rl_p = getelementptr inbounds i64, ptr %low, i64 %ru
  store i64 %tm1, ptr %rl_p, align 8
  %ros_p = getelementptr inbounds i8, ptr %on_stk, i64 %ru
  store i8 1, ptr %ros_p, align 1
  %tt0 = load i64, ptr %t_top_p, align 8
  %ts0 = getelementptr inbounds i64, ptr %t_stk, i64 %tt0
  store i64 %ru, ptr %ts0, align 8
  %tt1 = add i64 %tt0, 1
  store i64 %tt1, ptr %t_top_p, align 8

  %rao0 = getelementptr inbounds i64, ptr %adj_off, i64 %ru
  %re0 = load i64, ptr %rao0, align 8
  store i64 %ru, ptr %call_u, align 8
  store i64 %re0, ptr %call_e, align 8
  store i64 1, ptr %c_sp_p, align 8
  br label %t_dfs_loop

t_dfs_loop:
  %csp = load i64, ptr %c_sp_p, align 8
  %has_f_dfs = icmp sgt i64 %csp, 0
  br i1 %has_f_dfs, label %t_dfs_top, label %t_root_cont

t_dfs_top:
  %ctop = sub i64 %csp, 1
  %cup = getelementptr inbounds i64, ptr %call_u, i64 %ctop
  %cep = getelementptr inbounds i64, ptr %call_e, i64 %ctop
  %cu = load i64, ptr %cup, align 8
  %ce = load i64, ptr %cep, align 8
  %cu1 = add i64 %cu, 1
  %ce_end_p = getelementptr inbounds i64, ptr %adj_off, i64 %cu1
  %ce_end = load i64, ptr %ce_end_p, align 8
  %e_left = icmp slt i64 %ce, %ce_end
  br i1 %e_left, label %t_dfs_edge, label %t_dfs_finish_u

t_dfs_edge:
  %ce1 = add i64 %ce, 1
  store i64 %ce1, ptr %cep, align 8
  %cwp = getelementptr inbounds i32, ptr %adj_to, i64 %ce
  %cw32 = load i32, ptr %cwp, align 4
  %cw = zext i32 %cw32 to i64
  %cwa_p = getelementptr inbounds i8, ptr %allow, i64 %cw
  %cwa = load i8, ptr %cwa_p, align 1
  %cw_al = icmp ne i8 %cwa, 0
  br i1 %cw_al, label %t_dfs_chk_w, label %t_dfs_loop

t_dfs_chk_w:
  %cwd_p = getelementptr inbounds i64, ptr %dfn, i64 %cw
  %cwd = load i64, ptr %cwd_p, align 8
  %cw_unvis = icmp eq i64 %cwd, 0
  br i1 %cw_unvis, label %t_dfs_push_w, label %t_dfs_back_edge

t_dfs_push_w:
  %tm_a = load i64, ptr %t_timer_p, align 8
  %tm_b = add i64 %tm_a, 1
  store i64 %tm_b, ptr %t_timer_p, align 8
  store i64 %tm_b, ptr %cwd_p, align 8
  %cwl_p = getelementptr inbounds i64, ptr %low, i64 %cw
  store i64 %tm_b, ptr %cwl_p, align 8
  %cwos_p = getelementptr inbounds i8, ptr %on_stk, i64 %cw
  store i8 1, ptr %cwos_p, align 1
  %tta = load i64, ptr %t_top_p, align 8
  %tsa = getelementptr inbounds i64, ptr %t_stk, i64 %tta
  store i64 %cw, ptr %tsa, align 8
  %ttb = add i64 %tta, 1
  store i64 %ttb, ptr %t_top_p, align 8

  %wao = getelementptr inbounds i64, ptr %adj_off, i64 %cw
  %we0 = load i64, ptr %wao, align 8
  %ncup = getelementptr inbounds i64, ptr %call_u, i64 %csp
  %ncep = getelementptr inbounds i64, ptr %call_e, i64 %csp
  store i64 %cw, ptr %ncup, align 8
  store i64 %we0, ptr %ncep, align 8
  %csp1 = add i64 %csp, 1
  store i64 %csp1, ptr %c_sp_p, align 8
  br label %t_dfs_loop

t_dfs_back_edge:
  %bwos_p = getelementptr inbounds i8, ptr %on_stk, i64 %cw
  %bwos = load i8, ptr %bwos_p, align 1
  %is_on = icmp ne i8 %bwos, 0
  br i1 %is_on, label %t_upd_low_be, label %t_dfs_loop

t_upd_low_be:
  %cul_p = getelementptr inbounds i64, ptr %low, i64 %cu
  %cul = load i64, ptr %cul_p, align 8
  %lt_be = icmp slt i64 %cwd, %cul
  %nl_be = select i1 %lt_be, i64 %cwd, i64 %cul
  store i64 %nl_be, ptr %cul_p, align 8
  br label %t_dfs_loop

t_dfs_finish_u:
  ; Pop u from DFS stack; update parent's low if ctop > 0
  store i64 %ctop, ptr %c_sp_p, align 8
  %ful_p = getelementptr inbounds i64, ptr %low, i64 %cu
  %fud_p = getelementptr inbounds i64, ptr %dfn, i64 %cu
  %ful = load i64, ptr %ful_p, align 8
  %fud = load i64, ptr %fud_p, align 8
  %has_par = icmp sgt i64 %ctop, 0
  br i1 %has_par, label %t_upd_par_low, label %t_chk_scc_root

t_upd_par_low:
  %par_idx = sub i64 %ctop, 1
  %par_up = getelementptr inbounds i64, ptr %call_u, i64 %par_idx
  %par_u = load i64, ptr %par_up, align 8
  %par_lp = getelementptr inbounds i64, ptr %low, i64 %par_u
  %par_l = load i64, ptr %par_lp, align 8
  %lt_par = icmp slt i64 %ful, %par_l
  %nl_par = select i1 %lt_par, i64 %ful, i64 %par_l
  store i64 %nl_par, ptr %par_lp, align 8
  br label %t_chk_scc_root

t_chk_scc_root:
  %is_root = icmp eq i64 %ful, %fud
  br i1 %is_root, label %t_pop_scc, label %t_dfs_loop

t_pop_scc:
  ; Pop SCC into scc_buf[0..scc_sz-1], mark in_scc[x] = 1
  br label %scc_pop_loop

scc_pop_loop:
  %ssz = phi i64 [ 0, %t_pop_scc ], [ %ssz1, %scc_pop_loop ]
  %any_r = phi i1 [ false, %t_pop_scc ], [ %any_r1, %scc_pop_loop ]
  %any_t = phi i1 [ false, %t_pop_scc ], [ %any_t1, %scc_pop_loop ]
  %any_q = phi i1 [ false, %t_pop_scc ], [ %any_q1, %scc_pop_loop ]
  %tt_cur = load i64, ptr %t_top_p, align 8
  %tt_m1 = sub i64 %tt_cur, 1
  store i64 %tt_m1, ptr %t_top_p, align 8
  %x_p = getelementptr inbounds i64, ptr %t_stk, i64 %tt_m1
  %x = load i64, ptr %x_p, align 8
  %xos = getelementptr inbounds i8, ptr %on_stk, i64 %x
  store i8 0, ptr %xos, align 1
  %xin = getelementptr inbounds i8, ptr %in_scc, i64 %x
  store i8 1, ptr %xin, align 1
  %sb_s = getelementptr inbounds i64, ptr %scc_buf, i64 %ssz
  store i64 %x, ptr %sb_s, align 8
  %xr_p = getelementptr inbounds i8, ptr %reach, i64 %x
  %xr_v = load i8, ptr %xr_p, align 1
  %xr_b = icmp ne i8 %xr_v, 0
  %any_r1 = or i1 %any_r, %xr_b
  %xt_p = getelementptr inbounds i8, ptr %trigger, i64 %x
  %xt_v = load i8, ptr %xt_p, align 1
  %xt_b = icmp ne i8 %xt_v, 0
  %any_t1 = or i1 %any_t, %xt_b
  %xq_p = getelementptr inbounds i8, ptr %pmask, i64 %x
  %xq_v = load i8, ptr %xq_p, align 1
  %xq_b = icmp ne i8 %xq_v, 0
  %any_q1 = or i1 %any_q, %xq_b
  %ssz1 = add i64 %ssz, 1
  %done_pop = icmp eq i64 %x, %cu
  br i1 %done_pop, label %scc_analyze, label %scc_pop_loop

scc_analyze:
  ; Every state permits a stuttering step under [][Next]_vars. Fairness is
  ; checked separately below and can rule out an infinite stuttering run.
  br label %scc_chk_mode

scc_chk_mode:
  %em_d2 = sub i32 %lmode, 5
  %is_em2 = icmp ult i32 %em_d2, 2
  br i1 %is_em2, label %scc_edge_chk, label %scc_chk_m1618

scc_chk_m1618:
  %is_m18 = icmp eq i32 %lmode, 18
  br i1 %is_m18, label %scc_m18_chk, label %scc_chk_m1617

scc_m18_chk:
  ; Mode 18: []<>P \/ []<><<A>>_v (we are in allow=!P, so []<>P is false; violate if no <<A>>_v edge in SCC!)
  %m18_mask = call i32 @checker_scc_edge_scan(ptr %scratch_arena, ptr %mod, ptr %states_arr, ptr %adj_off, ptr %adj_to, ptr %scc_buf, i64 %ssz1, ptr %in_scc, ptr %pred_q)
  %m18_err = icmp slt i32 %m18_mask, 0
  br i1 %m18_err, label %liveness_err_75, label %scc_m18_chk2
scc_m18_chk2:
  %m18_b0 = and i32 %m18_mask, 1
  %m18_no_act = icmp eq i32 %m18_b0, 0
  br i1 %m18_no_act, label %scc_chk_fair, label %scc_clear

scc_chk_m1617:
  %m16_d = sub i32 %lmode, 16
  %is_m1617 = icmp ult i32 %m16_d, 2
  br i1 %is_m1617, label %scc_m1617_chk, label %scc_chk_mode2

scc_m1617_chk:
  ; Mode 16/17: PROPERTY WF_v(A) / SF_v(A) — violated if SCC fails prop_fs AND is fair w.r.t. spec's fair_arr!
  %pfs_ok = call i32 @checker_scc_is_fair(
      ptr %scratch_arena, ptr %mod, ptr %states_arr,
      ptr %adj_off, ptr %adj_to,
      ptr %scc_buf, i64 %ssz1, ptr %in_scc,
      ptr %prop_fs, i32 1)
  %pfs_err = icmp slt i32 %pfs_ok, 0
  br i1 %pfs_err, label %liveness_err_75, label %scc_m1617_chk2
scc_m1617_chk2:
  %pfs_viol = icmp eq i32 %pfs_ok, 0
  br i1 %pfs_viol, label %scc_chk_fair, label %scc_clear

scc_edge_chk:
  %emask = call i32 @checker_scc_edge_scan(ptr %scratch_arena, ptr %mod, ptr %states_arr, ptr %adj_off, ptr %adj_to, ptr %scc_buf, i64 %ssz1, ptr %in_scc, ptr %pred_p)
  %em_err = icmp slt i32 %emask, 0
  br i1 %em_err, label %liveness_err_75, label %scc_edge_chk2
scc_edge_chk2:
  %em_b0 = and i32 %emask, 1
  %em_has_true = icmp ne i32 %em_b0, 0
  %em_b1 = and i32 %emask, 2
  %em_has_false = icmp ne i32 %em_b1, 0
  %em_no_true = xor i1 %em_has_true, true
  %em_is5 = icmp eq i32 %lmode, 5
  %em_viol = select i1 %em_is5, i1 %em_no_true, i1 %em_has_false
  br i1 %em_viol, label %scc_chk_fair, label %scc_clear

scc_chk_mode2:
  ; Mode 1 ([]<>P): any fair non-trivial/terminal SCC in ~P violates!
  ; Mode 2 (P ~> Q) & Mode 3 (<>P): must have any_r1 == true!
  ; Mode 4 (<>[]P): must have any_t1 == true (some !P in SCC)!
  %is_m1 = icmp eq i32 %lmode, 1
  %is_m4c = icmp eq i32 %lmode, 4
  %cond_23 = select i1 %is_m4c, i1 %any_t1, i1 %any_r1
  %is_m7c0 = icmp eq i32 %lmode, 7
  %is_m25c = icmp eq i32 %lmode, 25
  %is_m7c = or i1 %is_m7c0, %is_m25c
  %no_t7 = xor i1 %any_t1, true
  %cond_237 = select i1 %is_m7c, i1 %no_t7, i1 %cond_23
  %is_m10c = icmp eq i32 %lmode, 10
  %both_pq = and i1 %any_t1, %any_q1
  %miss_pq = xor i1 %both_pq, true
  %cond_23710 = select i1 %is_m10c, i1 %miss_pq, i1 %cond_237
  %is_m15c = icmp eq i32 %lmode, 15
  %is_m19c = icmp eq i32 %lmode, 19
  %is_m22c = icmp eq i32 %lmode, 22
  %is_m24c = icmp eq i32 %lmode, 24
  %is_m15_19a = or i1 %is_m15c, %is_m19c
  %is_m15_19b = or i1 %is_m15_19a, %is_m22c
  %is_m15_19c = or i1 %is_m15_19b, %is_m24c
  %r_and_nq = and i1 %any_r1, %any_q1
  %cond_19 = select i1 %is_m15_19c, i1 %r_and_nq, i1 %cond_23710
  %is_m26c = icmp eq i32 %lmode, 26
  %cond_26 = select i1 %is_m26c, i1 %any_q1, i1 %cond_19
  %is_m20c = icmp eq i32 %lmode, 20
  %cond_20 = select i1 %is_m20c, i1 %any_t1, i1 %cond_26
  %is_m21c = icmp eq i32 %lmode, 21
  %no_p21 = xor i1 %any_t1, true
  %m21_viol = or i1 %no_p21, %any_q1
  %cond_all = select i1 %is_m21c, i1 %m21_viol, i1 %cond_20
  %cond_ok = select i1 %is_m1, i1 true, i1 %cond_all
  br i1 %cond_ok, label %scc_chk_fair, label %scc_clear

scc_chk_fair:
  %use_fair_arr = load ptr, ptr %cur_fair_arr_p, align 8
  %use_fair_cnt = load i32, ptr %cur_fair_cnt_p, align 4
  %fair_ok = call i32 @checker_scc_is_fair(
      ptr %scratch_arena, ptr %mod, ptr %states_arr,
      ptr %adj_off, ptr %adj_to,
      ptr %scc_buf, i64 %ssz1, ptr %in_scc,
      ptr %use_fair_arr, i32 %use_fair_cnt)
  %fair_err = icmp slt i32 %fair_ok, 0
  br i1 %fair_err, label %liveness_err_75, label %scc_chk_fair2
scc_chk_fair2:
  %is_fair_v = icmp ne i32 %fair_ok, 0
  br i1 %is_fair_v, label %liveness_violated, label %scc_clear

liveness_err_75:
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 75

liveness_violated:
  call void @checker_tool_start(i64 2116, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @checker_print_lasso(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %cu, ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V)
  call void @checker_tool_end(i64 2116)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 13

scc_clear:
  %cli = phi i64 [ 0, %scc_chk_fair2 ], [ 0, %scc_chk_mode2 ], [ 0, %scc_edge_chk2 ], [ 0, %scc_m18_chk2 ], [ 0, %scc_m1617_chk2 ], [ %cli_n, %scc_clear ]
  %clx_p = getelementptr inbounds i64, ptr %scc_buf, i64 %cli
  %clx = load i64, ptr %clx_p, align 8
  %clin = getelementptr inbounds i8, ptr %in_scc, i64 %clx
  store i8 0, ptr %clin, align 1
  %cli_n = add i64 %cli, 1
  %cl_m = icmp slt i64 %cli_n, %ssz1
  br i1 %cl_m, label %scc_clear, label %t_dfs_loop

t_root_cont:
  %ru_n = add i64 %ru, 1
  %ru_m = icmp slt i64 %ru_n, %V
  br i1 %ru_m, label %t_root_loop, label %chk_m9_p2

chk_m9_p2:
  %m9_ph = load i32, ptr %m9_ph_p, align 4
  %do_p2 = icmp eq i32 %m9_ph, 1
  br i1 %do_p2, label %m9_phase2, label %q_iter_next

m9_phase2:
  store i32 0, ptr %m9_ph_p, align 4
  br label %eval_pred_masks

chk_unsup_or_skip:
  ; If cur_node contains any temporal operator (and wasn't matched above), fail loudly!
  %cn_u = load ptr, ptr %cur_node_p, align 8
  %cn_ht = call i1 @checker_has_temporal(ptr %mod, ptr %cn_u, i32 0)
  br i1 %cn_ht, label %chk_unsup_is_spec, label %chk_skip_lbl_state

chk_skip_lbl_state:
  %cn_flp = getelementptr inbounds %AstNode, ptr %cn_u, i32 0, i32 3
  %cn_fl = load i32, ptr %cn_flp, align 4
  %cn_lbl_b = and i32 %cn_fl, 131072
  %cn_is_lbl = icmp ne i32 %cn_lbl_b, 0
  br i1 %cn_is_lbl, label %chk_skip_lbl_prime, label %q_iter_next

chk_skip_lbl_prime:
  %cn_hp = call i1 @checker_has_prime(ptr %mod, ptr %cn_u, i32 0)
  br i1 %cn_hp, label %q_iter_next, label %chk_skip_lbl_eval

chk_skip_lbl_eval:
  %cn_st0 = load ptr, ptr %states_arr, align 8
  %cn_su = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %cn_st0)
  %cn_r = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %cn_u)
  call void @eval_clear_state_cache()
  store i64 %cn_su, ptr %p_su, align 8
  %cn_err = icmp slt i32 %cn_r, 0
  br i1 %cn_err, label %liveness_err_75, label %chk_skip_lbl_ok

chk_skip_lbl_ok:
  %cn_ok = icmp eq i32 %cn_r, 1
  br i1 %cn_ok, label %q_iter_next, label %lbl_viol_st

chk_unsup_is_spec:
  ; Allow refinement M!Spec / spec-conjunction (already checked by refine_init + action_props)
  %cn_k_p = getelementptr inbounds %AstNode, ptr %cn_u, i32 0, i32 0
  %cn_k = load i32, ptr %cn_k_p, align 4
  %is_spec_mr = icmp eq i32 %cn_k, 41
  br i1 %is_spec_mr, label %q_iter_next, label %chk_ex_box_quant

chk_ex_box_quant:
  ; Check \E q \in S : [](P(q)) where S is const and P is pure state predicate
  %exb_is_q = icmp eq i32 %cn_k, 20
  %exb_op_p = getelementptr inbounds %AstNode, ptr %cn_u, i32 0, i32 1
  %exb_op = load i32, ptr %exb_op_p, align 4
  %exb_is_ex = icmp eq i32 %exb_op, 2
  %exb_cnt_p = getelementptr inbounds %AstNode, ptr %cn_u, i32 0, i32 9
  %exb_cnt = load i64, ptr %exb_cnt_p, align 8
  %exb_c1 = icmp eq i64 %exb_cnt, 1
  %exb_ok0 = and i1 %exb_is_q, %exb_is_ex
  %exb_ok1 = and i1 %exb_ok0, %exb_c1
  br i1 %exb_ok1, label %exb_chk_b0, label %prop_unsupported

exb_chk_b0:
  %exb_it_p = getelementptr inbounds %AstNode, ptr %cn_u, i32 0, i32 8
  %exb_it = load ptr, ptr %exb_it_p, align 8
  %exb_b0 = load ptr, ptr %exb_it, align 8
  %exb_fl_p = getelementptr inbounds %AstNode, ptr %exb_b0, i32 0, i32 3
  %exb_fl = load i32, ptr %exb_fl_p, align 4
  %exb_nt = icmp eq i32 %exb_fl, 0
  %exb_vc_p = getelementptr inbounds %AstNode, ptr %exb_b0, i32 0, i32 9
  %exb_vc = load i64, ptr %exb_vc_p, align 8
  %exb_1v = icmp sle i64 %exb_vc, 1
  %exb_bd_p = getelementptr inbounds %AstNode, ptr %cn_u, i32 0, i32 5
  %exb_bd = load ptr, ptr %exb_bd_p, align 8
  %exb_P = call ptr @checker_tchild(ptr %exb_bd, i32 8)
  %exb_hp = icmp ne ptr %exb_P, null
  %exb_ok2 = and i1 %exb_nt, %exb_1v
  %exb_ok3 = and i1 %exb_ok2, %exb_hp
  br i1 %exb_ok3, label %exb_chk_pure, label %prop_unsupported

exb_chk_pure:
  %exb_pt = call i1 @checker_has_temporal(ptr %mod, ptr %exb_P, i32 0)
  %exb_pp = call i1 @checker_has_prime(ptr %mod, ptr %exb_P, i32 0)
  %exb_bad = or i1 %exb_pt, %exb_pp
  br i1 %exb_bad, label %prop_unsupported, label %exb_eval_dom

exb_eval_dom:
  %exb_hi = icmp sgt i64 %exb_vc, 0
  br i1 %exb_hi, label %exb_sym_it, label %exb_sym_op

exb_sym_it:
  %exb_bit_p = getelementptr inbounds %AstNode, ptr %exb_b0, i32 0, i32 8
  %exb_bit = load ptr, ptr %exb_bit_p, align 8
  %exb_s1 = load i32, ptr %exb_bit, align 4
  br label %exb_sym_ok

exb_sym_op:
  %exb_s2p = getelementptr inbounds %AstNode, ptr %exb_b0, i32 0, i32 1
  %exb_s2 = load i32, ptr %exb_s2p, align 4
  br label %exb_sym_ok

exb_sym_ok:
  %exb_sym = phi i32 [ %exb_s1, %exb_sym_it ], [ %exb_s2, %exb_sym_op ]
  %exb_dp = getelementptr inbounds %AstNode, ptr %exb_b0, i32 0, i32 5
  %exb_dom = load ptr, ptr %exb_dp, align 8
  %exb_su0 = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr null)
  %exb_dv = call ptr @eval_expr(ptr %scratch_arena, ptr %env, ptr %exb_dom)
  %exb_dn = icmp eq ptr %exb_dv, null
  br i1 %exb_dn, label %liveness_err_75, label %exb_dom_arr

exb_dom_arr:
  %exb_dlp = alloca i64, align 8
  %exb_arr = call ptr @val_set_to_array(ptr %scratch_arena, ptr %exb_dv, ptr %exb_dlp)
  %exb_dlen = load i64, ptr %exb_dlp, align 8
  %exb_inf = icmp slt i64 %exb_dlen, 0
  br i1 %exb_inf, label %liveness_err_75, label %exb_q_loop

exb_q_loop:
  %exb_qi = phi i64 [ 0, %exb_dom_arr ], [ %exb_qi_n, %exb_q_next ]
  %exb_qdone = icmp sge i64 %exb_qi, %exb_dlen
  br i1 %exb_qdone, label %lbl_viol_st, label %exb_q_body

exb_q_body:
  %exb_qp = getelementptr inbounds ptr, ptr %exb_arr, i64 %exb_qi
  %exb_qval = load ptr, ptr %exb_qp, align 8
  br label %exb_s_loop

exb_s_loop:
  %exb_si = phi i64 [ 0, %exb_q_body ], [ %exb_si_n, %exb_s_next ]
  %exb_sdone = icmp sge i64 %exb_si, %V
  br i1 %exb_sdone, label %exb_pass_done, label %exb_s_body

exb_s_body:
  %exb_stp = getelementptr inbounds ptr, ptr %states_arr, i64 %exb_si
  %exb_st = load ptr, ptr %exb_stp, align 8
  %exb_su = load i64, ptr %p_su, align 8
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %exb_st, i32 %exb_sym, ptr %exb_qval)
  %exb_r = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %exb_P)
  call void @eval_clear_state_cache()
  store i64 %exb_su, ptr %p_su, align 8
  %exb_err = icmp slt i32 %exb_r, 0
  br i1 %exb_err, label %liveness_err_75, label %exb_s_chk

exb_s_chk:
  %exb_t = icmp eq i32 %exb_r, 1
  br i1 %exb_t, label %exb_s_next, label %exb_q_next

exb_s_next:
  %exb_si_n = add i64 %exb_si, 1
  br label %exb_s_loop

exb_q_next:
  %exb_qi_n = add i64 %exb_qi, 1
  br label %exb_q_loop

exb_pass_done:
  call void @eval_clear_state_cache()
  store i64 %exb_su0, ptr %p_su, align 8
  br label %q_iter_next

prop_unsupported:
  %un_n = load ptr, ptr %cur_node_p, align 8
  %un_has = icmp ne ptr %un_n, null
  br i1 %un_has, label %un_try_ltl, label %un_print

un_try_ltl:
  %un_fa = load ptr, ptr %cur_fair_arr_p, align 8
  %un_fc = load i32, ptr %cur_fair_cnt_p, align 4
  %ltl_cu_p = alloca i64, align 8
  store i64 0, ptr %ltl_cu_p, align 8
  %ltl_rc = call i32 @checker_ltl_tableau(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %un_n, ptr %states_arr, i64 %V, ptr %adj_off, ptr %adj_to, ptr %un_fa, i32 %un_fc, ptr %ltl_cu_p, ptr %in_scc)
  %ltl_ok = icmp eq i32 %ltl_rc, 0
  br i1 %ltl_ok, label %q_iter_next, label %un_chk_v13

un_chk_v13:
  %ltl_v13 = icmp eq i32 %ltl_rc, 1
  br i1 %ltl_v13, label %ltl_viol_13, label %un_chk_v12

ltl_viol_13:
  %ltl_cu = load i64, ptr %ltl_cu_p, align 8
  call void @checker_tool_start(i64 2116, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @checker_print_lasso(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %ltl_cu, ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V)
  call void @checker_tool_end(i64 2116)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 13

un_chk_v12:
  %ltl_v12 = icmp eq i32 %ltl_rc, 2
  br i1 %ltl_v12, label %ltl_viol_12, label %un_chk_err

ltl_viol_12:
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2110)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 12

un_chk_err:
  %ltl_err = icmp eq i32 %ltl_rc, -1
  br i1 %ltl_err, label %liveness_err_75, label %un_ld_ln

un_ld_ln:
  %un_lp = getelementptr inbounds %AstNode, ptr %un_n, i32 0, i32 2
  %un_l32 = load i32, ptr %un_lp, align 4
  %un_l64 = sext i32 %un_l32 to i64
  br label %un_print

un_print:
  %un_line = phi i64 [ 0, %prop_unsupported ], [ %un_l64, %un_ld_ln ]
  call void @io_write_cstr(i32 2, ptr @.str_err_unsup_prop)
  call void @io_write_i64(i32 2, i64 %un_line)
  call void @io_write_cstr(i32 2, ptr @.str_rparen_nl)
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 75

q_iter_next:
  %wn_len = load i64, ptr %w_len_p, align 8
  %wn_idx = load i64, ptr %w_idx_p, align 8
  %wn_next = add i64 %wn_idx, 1
  store i64 %wn_next, ptr %w_idx_p, align 8
  %wn_more = icmp slt i64 %wn_next, %wn_len
  br i1 %wn_more, label %w_iter_step, label %prop_cont_restore

prop_cont_restore:
  %qsu_r = load i64, ptr %q_save_u_p, align 8
  store i64 %qsu_r, ptr %p_su, align 8
  br label %prop_cont

prop_cont:
  %pri_n = add i64 %pri, 1
  %pr_m = icmp slt i64 %pri_n, %nprops
  br i1 %pr_m, label %prop_loop, label %done_ok

done_ok:
  call void @buf_free(ptr %work_buf)
  call void @arena_destroy(ptr %live_arena)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 0

ret_ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_compile_sym_luts(ptr %perm_arena, ptr %perms_arr,
;                                   i64 %num_perms, ptr %out_lut_len) -> ptr
; Compiles each VAL_FUNC/VAL_RECORD permutation over VAL_MODEL/VAL_STR keys
; into a flat i32[max_sym+1] LUT for zero-alloc @state_fp_permuted.
; Returns ptr to array of `num_perms` LUT pointers, or null if non-symbol keys.
; -----------------------------------------------------------------------------
define internal ptr @checker_compile_sym_luts(ptr %perm_arena, ptr %perms_arr, i64 %num_perms, ptr %out_lut_len, ptr %out_model_only) {
entry:
  %has_any = icmp sgt i64 %num_perms, 0
  br i1 %has_any, label %scan_init, label %ret_null

scan_init:
  %max_sym_p = alloca i64, align 8
  %model_only_p = alloca i32, align 4
  store i64 0, ptr %max_sym_p, align 8
  store i32 1, ptr %model_only_p, align 4
  br label %scan_outer

scan_outer:
  %pi = phi i64 [ 0, %scan_init ], [ %pi_next, %scan_outer_cont ]
  %p_slot = getelementptr inbounds ptr, ptr %perms_arr, i64 %pi
  %perm = load ptr, ptr %p_slot, align 8
  %p_null = icmp eq ptr %perm, null
  br i1 %p_null, label %ret_null, label %scan_chk_tag

scan_chk_tag:
  %p_tag_ptr = getelementptr inbounds %Val, ptr %perm, i32 0, i32 0
  %p_tag = load i32, ptr %p_tag_ptr, align 4
  %is_func = icmp eq i32 %p_tag, 7
  %is_rec  = icmp eq i32 %p_tag, 6
  %tag_ok  = or i1 %is_func, %is_rec
  br i1 %tag_ok, label %scan_inner_init, label %ret_null

scan_inner_init:
  %p_len_ptr = getelementptr inbounds %Val, ptr %perm, i32 0, i32 3
  %p_dat_ptr = getelementptr inbounds %Val, ptr %perm, i32 0, i32 5
  %plen = load i64, ptr %p_len_ptr, align 8
  %pdat = load ptr, ptr %p_dat_ptr, align 8
  %has_kv = icmp sgt i64 %plen, 0
  br i1 %has_kv, label %scan_inner, label %scan_outer_cont

scan_inner:
  %ki = phi i64 [ 0, %scan_inner_init ], [ %ki_next, %scan_inner_cont ]
  %kv_p = getelementptr inbounds %KVEntry, ptr %pdat, i64 %ki
  %k_ptr = getelementptr inbounds %KVEntry, ptr %kv_p, i32 0, i32 0
  %v_ptr = getelementptr inbounds %KVEntry, ptr %kv_p, i32 0, i32 1
  %k = load ptr, ptr %k_ptr, align 8
  %v = load ptr, ptr %v_ptr, align 8
  %k_tag_p = getelementptr inbounds %Val, ptr %k, i32 0, i32 0
  %v_tag_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %k_tag = load i32, ptr %k_tag_p, align 4
  %v_tag = load i32, ptr %v_tag_p, align 4
  %k_m = icmp eq i32 %k_tag, 3
  %k_s = icmp eq i32 %k_tag, 2
  %k_ok = or i1 %k_m, %k_s
  %v_m = icmp eq i32 %v_tag, 3
  %v_s = icmp eq i32 %v_tag, 2
  %v_ok = or i1 %v_m, %v_s
  %both_ok = and i1 %k_ok, %v_ok
  br i1 %both_ok, label %scan_chk_model_only, label %ret_null

scan_chk_model_only:
  %both_model = and i1 %k_m, %v_m
  br i1 %both_model, label %scan_chk_bounds, label %clear_model_only

clear_model_only:
  store i32 0, ptr %model_only_p, align 4
  br label %scan_chk_bounds

scan_chk_bounds:
  %ka_p = getelementptr inbounds %Val, ptr %k, i32 0, i32 3
  %va_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %ka = load i64, ptr %ka_p, align 8
  %va = load i64, ptr %va_p, align 8
  %k_pos = icmp sgt i64 %ka, 0
  %k_lim = icmp slt i64 %ka, 65536
  %v_pos = icmp sgt i64 %va, 0
  %v_lim = icmp slt i64 %va, 65536
  %b1 = and i1 %k_pos, %k_lim
  %b2 = and i1 %v_pos, %v_lim
  %b_ok = and i1 %b1, %b2
  br i1 %b_ok, label %scan_upd_max, label %ret_null

scan_upd_max:
  %ms0 = load i64, ptr %max_sym_p, align 8
  %gt_k = icmp sgt i64 %ka, %ms0
  %ms1 = select i1 %gt_k, i64 %ka, i64 %ms0
  %gt_v = icmp sgt i64 %va, %ms1
  %ms2 = select i1 %gt_v, i64 %va, i64 %ms1
  store i64 %ms2, ptr %max_sym_p, align 8
  br label %scan_inner_cont

scan_inner_cont:
  %ki_next = add i64 %ki, 1
  %ki_more = icmp slt i64 %ki_next, %plen
  br i1 %ki_more, label %scan_inner, label %scan_outer_cont

scan_outer_cont:
  %pi_next = add i64 %pi, 1
  %pi_more = icmp slt i64 %pi_next, %num_perms
  br i1 %pi_more, label %scan_outer, label %alloc_luts

alloc_luts:
  %max_sym = load i64, ptr %max_sym_p, align 8
  %lut_len64 = add i64 %max_sym, 1
  %lut_len32 = trunc i64 %lut_len64 to i32
  store i32 %lut_len32, ptr %out_lut_len, align 4

  %arr_bytes = shl i64 %num_perms, 3
  %luts_arr = call ptr @arena_alloc(ptr %perm_arena, i64 %arr_bytes)
  %arr_null = icmp eq ptr %luts_arr, null
  br i1 %arr_null, label %ret_null, label %fill_outer

fill_outer:
  %fi = phi i64 [ 0, %alloc_luts ], [ %fi_next, %fill_outer_cont ]
  %lut_bytes = shl i64 %lut_len64, 2
  %lut = call ptr @arena_alloc(ptr %perm_arena, i64 %lut_bytes)
  %lut_null = icmp eq ptr %lut, null
  br i1 %lut_null, label %ret_null, label %fill_store_ptr

fill_store_ptr:
  %lslot = getelementptr inbounds ptr, ptr %luts_arr, i64 %fi
  store ptr %lut, ptr %lslot, align 8
  %fp_slot = getelementptr inbounds ptr, ptr %perms_arr, i64 %fi
  %fperm = load ptr, ptr %fp_slot, align 8
  %fp_len_p = getelementptr inbounds %Val, ptr %fperm, i32 0, i32 3
  %fp_dat_p = getelementptr inbounds %Val, ptr %fperm, i32 0, i32 5
  %fplen = load i64, ptr %fp_len_p, align 8
  %fpdat = load ptr, ptr %fp_dat_p, align 8
  %fhas_kv = icmp sgt i64 %fplen, 0
  br i1 %fhas_kv, label %fill_inner, label %fill_outer_cont

fill_inner:
  %fki = phi i64 [ 0, %fill_store_ptr ], [ %fki_next, %fill_inner ]
  %fkv = getelementptr inbounds %KVEntry, ptr %fpdat, i64 %fki
  %fk = load ptr, ptr %fkv, align 8
  %fv_p = getelementptr inbounds %KVEntry, ptr %fkv, i32 0, i32 1
  %fv = load ptr, ptr %fv_p, align 8
  %fka_p = getelementptr inbounds %Val, ptr %fk, i32 0, i32 3
  %fva_p = getelementptr inbounds %Val, ptr %fv, i32 0, i32 3
  %fka = load i64, ptr %fka_p, align 8
  %fva = load i64, ptr %fva_p, align 8
  %fva32 = trunc i64 %fva to i32
  %lut_entry = getelementptr inbounds i32, ptr %lut, i64 %fka
  store i32 %fva32, ptr %lut_entry, align 4
  %fki_next = add i64 %fki, 1
  %fki_more = icmp slt i64 %fki_next, %fplen
  br i1 %fki_more, label %fill_inner, label %fill_outer_cont

fill_outer_cont:
  %fi_next = add i64 %fi, 1
  %fi_more = icmp slt i64 %fi_next, %num_perms
  br i1 %fi_more, label %fill_outer, label %ret_luts

ret_luts:
  %mo_final = load i32, ptr %model_only_p, align 4
  store i32 %mo_final, ptr %out_model_only, align 4
  ret ptr %luts_arr

ret_null:
  store i32 0, ptr %out_lut_len, align 4
  store i32 0, ptr %out_model_only, align 4
  ret ptr null
}

; -----------------------------------------------------------------------------
; Helper: @checker_uf_find(ptr %parent, i32 %x) -> i32
; -----------------------------------------------------------------------------
define internal i32 @checker_uf_find(ptr %parent, i32 %x) {
entry:
  br label %loop

loop:
  %cur = phi i32 [ %x, %entry ], [ %p, %step ]
  %cur64 = sext i32 %cur to i64
  %slot = getelementptr inbounds i32, ptr %parent, i64 %cur64
  %p = load i32, ptr %slot, align 4
  %eq = icmp eq i32 %p, %cur
  br i1 %eq, label %done, label %step

step:
  br label %loop

done:
  ret i32 %cur
}

; -----------------------------------------------------------------------------
; Helper: @checker_lut_in_list(ptr %list, i64 %cnt, ptr %lut, i64 %lut_bytes) -> i1
; -----------------------------------------------------------------------------
define internal i1 @checker_lut_in_list(ptr %list, i64 %cnt, ptr %lut, i64 %lut_bytes) {
entry:
  %has = icmp sgt i64 %cnt, 0
  br i1 %has, label %loop, label %not_found

loop:
  %i = phi i64 [ 0, %entry ], [ %i_next, %cont ]
  %slot = getelementptr inbounds ptr, ptr %list, i64 %i
  %cand = load ptr, ptr %slot, align 8
  %cmp = call i32 @rt_memcmp(ptr %cand, ptr %lut, i64 %lut_bytes)
  %eq = icmp eq i32 %cmp, 0
  br i1 %eq, label %found, label %cont

cont:
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %cnt
  br i1 %more, label %loop, label %not_found

found:
  ret i1 true

not_found:
  ret i1 false
}

; -----------------------------------------------------------------------------
; Helper: @checker_build_sym_factor(ptr %perm_arena, ptr %luts_arr, i32 %lut_len,
;                                   i32 %model_only, i64 %num_perms, ptr %out_sf)
; Detects when model-only symmetry partitions into 2 disjoint-domain factor
; groups G0, G1 (G = G0 x G1) and builds sym_to_group, g0_luts, g1_luts, g01_luts.
; -----------------------------------------------------------------------------
define internal void @checker_build_sym_factor(ptr %perm_arena, ptr %luts_arr, i32 %lut_len, i32 %model_only, i64 %num_perms, ptr %out_sf) {
entry:
  %p_valid = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 0
  store i32 0, ptr %p_valid, align 4

  %ok1 = icmp ne i32 %model_only, 0
  %ok2 = icmp ne ptr %luts_arr, null
  %ok3 = icmp sge i64 %num_perms, 4
  %ok4 = icmp sgt i32 %lut_len, 1
  %a1 = and i1 %ok1, %ok2
  %a2 = and i1 %ok3, %ok4
  %can = and i1 %a1, %a2
  br i1 %can, label %init_uf, label %ret_fail

init_uf:
  %ll64 = sext i32 %lut_len to i64
  %lut_bytes = shl i64 %ll64, 2
  %parent = call ptr @arena_alloc(ptr %perm_arena, i64 %lut_bytes)
  %moved  = call ptr @arena_alloc(ptr %perm_arena, i64 %lut_bytes)
  %p_ok = icmp ne ptr %parent, null
  %m_ok = icmp ne ptr %moved, null
  %alloc_ok = and i1 %p_ok, %m_ok
  br i1 %alloc_ok, label %uf_init_loop, label %ret_fail

uf_init_loop:
  %ui = phi i64 [ 0, %init_uf ], [ %ui_next, %uf_init_loop ]
  %ui32 = trunc i64 %ui to i32
  %up = getelementptr inbounds i32, ptr %parent, i64 %ui
  store i32 %ui32, ptr %up, align 4
  %ui_next = add i64 %ui, 1
  %ui_more = icmp slt i64 %ui_next, %ll64
  br i1 %ui_more, label %uf_init_loop, label %norm_outer

; Normalize fixed points (lut[k] == k -> 0) and union moved pairs (k, lut[k])
norm_outer:
  %pi = phi i64 [ 0, %uf_init_loop ], [ %pi_next, %norm_outer_cont ]
  %pslot = getelementptr inbounds ptr, ptr %luts_arr, i64 %pi
  %plut = load ptr, ptr %pslot, align 8
  br label %norm_inner

norm_inner:
  %ki = phi i64 [ 0, %norm_outer ], [ %ki_next, %norm_inner_cont ]
  %kp = getelementptr inbounds i32, ptr %plut, i64 %ki
  %kv = load i32, ptr %kp, align 4
  %ki32 = trunc i64 %ki to i32
  %is_zero = icmp eq i32 %kv, 0
  br i1 %is_zero, label %norm_inner_cont, label %norm_chk_fix

norm_chk_fix:
  %is_fix = icmp eq i32 %kv, %ki32
  br i1 %is_fix, label %norm_clear_fix, label %norm_union

norm_clear_fix:
  store i32 0, ptr %kp, align 4
  br label %norm_inner_cont

norm_union:
  %mp_k = getelementptr inbounds i32, ptr %moved, i64 %ki
  store i32 1, ptr %mp_k, align 4
  %kv64 = sext i32 %kv to i64
  %mp_v = getelementptr inbounds i32, ptr %moved, i64 %kv64
  store i32 1, ptr %mp_v, align 4
  %rk = call i32 @checker_uf_find(ptr %parent, i32 %ki32)
  %rv = call i32 @checker_uf_find(ptr %parent, i32 %kv)
  %diff_r = icmp ne i32 %rk, %rv
  br i1 %diff_r, label %do_union, label %norm_inner_cont

do_union:
  %rv64 = sext i32 %rv to i64
  %pr_v = getelementptr inbounds i32, ptr %parent, i64 %rv64
  store i32 %rk, ptr %pr_v, align 4
  br label %norm_inner_cont

norm_inner_cont:
  %ki_next = add i64 %ki, 1
  %ki_more = icmp slt i64 %ki_next, %ll64
  br i1 %ki_more, label %norm_inner, label %norm_outer_cont

norm_outer_cont:
  %pi_next = add i64 %pi, 1
  %pi_more = icmp slt i64 %pi_next, %num_perms
  br i1 %pi_more, label %norm_outer, label %chk_large_sym

; If |G| > 256: build O(|state|) canonical first-appearance relabeling tables (valid = 2)
chk_large_sym:
  %is_large = icmp sgt i64 %num_perms, 256
  br i1 %is_large, label %build_canon_tables, label %find_comps

build_canon_tables:
  %cs_s2g = call ptr @arena_alloc(ptr %perm_arena, i64 %lut_bytes)
  %cs_tbl = call ptr @arena_alloc(ptr %perm_arena, i64 4096) ; 16 orbits * 64 * 4 bytes
  %cs_roots = alloca [16 x i32], align 4
  %cs_counts = alloca [16 x i32], align 4
  %cs_norb_p = alloca i32, align 4
  store i32 0, ptr %cs_norb_p, align 4
  %cs_ok1 = icmp ne ptr %cs_s2g, null
  %cs_ok2 = icmp ne ptr %cs_tbl, null
  %cs_ok = and i1 %cs_ok1, %cs_ok2
  br i1 %cs_ok, label %cs_zero_cnts, label %ret_fail

cs_zero_cnts:
  %zi = phi i64 [ 0, %build_canon_tables ], [ %zi_n, %cs_zero_cnts ]
  %zp = getelementptr inbounds i32, ptr %cs_counts, i64 %zi
  store i32 0, ptr %zp, align 4
  %zr = getelementptr inbounds i32, ptr %cs_roots, i64 %zi
  store i32 -1, ptr %zr, align 4
  %zi_n = add i64 %zi, 1
  %z_more = icmp slt i64 %zi_n, 16
  br i1 %z_more, label %cs_zero_cnts, label %cs_scan_loop

cs_scan_loop:
  %csi = phi i64 [ 0, %cs_zero_cnts ], [ %csi_n, %cs_scan_cont ]
  %csm_p = getelementptr inbounds i32, ptr %moved, i64 %csi
  %csm = load i32, ptr %csm_p, align 4
  %csm_nz = icmp ne i32 %csm, 0
  br i1 %csm_nz, label %cs_find_orb, label %cs_scan_cont

cs_find_orb:
  %csi32 = trunc i64 %csi to i32
  %csr = call i32 @checker_uf_find(ptr %parent, i32 %csi32)
  %norb = load i32, ptr %cs_norb_p, align 4
  %norb64 = sext i32 %norb to i64
  %has_orb = icmp sgt i64 %norb64, 0
  br i1 %has_orb, label %cs_orb_search, label %cs_new_orb

cs_orb_search:
  %oi = phi i64 [ 0, %cs_find_orb ], [ %oi_n, %cs_orb_next ]
  %orp = getelementptr inbounds i32, ptr %cs_roots, i64 %oi
  %orv = load i32, ptr %orp, align 4
  %or_eq = icmp eq i32 %orv, %csr
  br i1 %or_eq, label %cs_assign_orb, label %cs_orb_next

cs_orb_next:
  %oi_n = add i64 %oi, 1
  %oi_more = icmp slt i64 %oi_n, %norb64
  br i1 %oi_more, label %cs_orb_search, label %cs_new_orb

cs_new_orb:
  %orb_fit = icmp slt i32 %norb, 16
  br i1 %orb_fit, label %cs_add_orb, label %ret_fail

cs_add_orb:
  %new_rp = getelementptr inbounds i32, ptr %cs_roots, i64 %norb64
  store i32 %csr, ptr %new_rp, align 4
  %norb1 = add i32 %norb, 1
  store i32 %norb1, ptr %cs_norb_p, align 4
  br label %cs_assign_orb

cs_assign_orb:
  %oid = phi i64 [ %oi, %cs_orb_search ], [ %norb64, %cs_add_orb ]
  %oid1 = add i64 %oid, 1
  %oid1_32 = trunc i64 %oid1 to i32
  %s2g_slot = getelementptr inbounds i32, ptr %cs_s2g, i64 %csi
  store i32 %oid1_32, ptr %s2g_slot, align 4
  %cnt_p = getelementptr inbounds i32, ptr %cs_counts, i64 %oid
  %cnt_v = load i32, ptr %cnt_p, align 4
  %cnt_fit = icmp slt i32 %cnt_v, 64
  br i1 %cnt_fit, label %cs_store_sym, label %ret_fail

cs_store_sym:
  %cnt64 = sext i32 %cnt_v to i64
  %tbl_base = shl i64 %oid, 6
  %tbl_idx = add i64 %tbl_base, %cnt64
  %tbl_slot = getelementptr inbounds i32, ptr %cs_tbl, i64 %tbl_idx
  store i32 %csi32, ptr %tbl_slot, align 4
  %cnt_v1 = add i32 %cnt_v, 1
  store i32 %cnt_v1, ptr %cnt_p, align 4
  br label %cs_scan_cont

cs_scan_cont:
  %csi_n = add i64 %csi, 1
  %csi_more = icmp slt i64 %csi_n, %ll64
  br i1 %csi_more, label %cs_scan_loop, label %cs_commit

cs_commit:
  %fnorb = load i32, ptr %cs_norb_p, align 4
  %has_f = icmp sgt i32 %fnorb, 0
  br i1 %has_f, label %cs_store_sf, label %ret_fail

cs_store_sf:
  %cf_p1 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 1
  %cf_p2 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 2
  %cf_p10 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 10
  %cf_p11 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 11
  store i32 %lut_len, ptr %cf_p1, align 4
  store ptr %cs_s2g, ptr %cf_p2, align 8
  store ptr %cs_tbl, ptr %cf_p10, align 8
  store i32 %fnorb, ptr %cf_p11, align 4
  store i32 2, ptr %p_valid, align 4
  ret void

; Find distinct roots of moved symbols; require exactly 2 components
find_comps:
  %root0_p = alloca i32, align 4
  %root1_p = alloca i32, align 4
  %ncomp_p = alloca i32, align 4
  store i32 -1, ptr %root0_p, align 4
  store i32 -1, ptr %root1_p, align 4
  store i32 0, ptr %ncomp_p, align 4
  br label %comp_loop

comp_loop:
  %ci = phi i64 [ 0, %find_comps ], [ %ci_next, %comp_cont ]
  %cmp_p = getelementptr inbounds i32, ptr %moved, i64 %ci
  %cm = load i32, ptr %cmp_p, align 4
  %is_mv = icmp ne i32 %cm, 0
  br i1 %is_mv, label %comp_chk, label %comp_cont

comp_chk:
  %ci32 = trunc i64 %ci to i32
  %cr = call i32 @checker_uf_find(ptr %parent, i32 %ci32)
  %r0 = load i32, ptr %root0_p, align 4
  %eq0 = icmp eq i32 %cr, %r0
  br i1 %eq0, label %comp_cont, label %comp_chk1

comp_chk1:
  %r1 = load i32, ptr %root1_p, align 4
  %eq1 = icmp eq i32 %cr, %r1
  br i1 %eq1, label %comp_cont, label %comp_new

comp_new:
  %nc = load i32, ptr %ncomp_p, align 4
  %is_c0 = icmp eq i32 %nc, 0
  br i1 %is_c0, label %set_r0, label %chk_c1

set_r0:
  store i32 %cr, ptr %root0_p, align 4
  store i32 1, ptr %ncomp_p, align 4
  br label %comp_cont

chk_c1:
  %is_c1 = icmp eq i32 %nc, 1
  br i1 %is_c1, label %set_r1, label %ret_fail

set_r1:
  store i32 %cr, ptr %root1_p, align 4
  store i32 2, ptr %ncomp_p, align 4
  br label %comp_cont

comp_cont:
  %ci_next = add i64 %ci, 1
  %ci_more = icmp slt i64 %ci_next, %ll64
  br i1 %ci_more, label %comp_loop, label %chk_two_comps

chk_two_comps:
  %final_nc = load i32, ptr %ncomp_p, align 4
  %exact2 = icmp eq i32 %final_nc, 2
  br i1 %exact2, label %build_s2g, label %ret_fail

build_s2g:
  %s2g = call ptr @arena_alloc(ptr %perm_arena, i64 %lut_bytes)
  %s2g_null = icmp eq ptr %s2g, null
  br i1 %s2g_null, label %ret_fail, label %s2g_init

s2g_init:
  %fr0 = load i32, ptr %root0_p, align 4
  br label %s2g_loop

s2g_loop:
  %si = phi i64 [ 0, %s2g_init ], [ %si_next, %s2g_cont ]
  %sm_p = getelementptr inbounds i32, ptr %moved, i64 %si
  %sm = load i32, ptr %sm_p, align 4
  %sm_nz = icmp ne i32 %sm, 0
  br i1 %sm_nz, label %s2g_set, label %s2g_cont

s2g_set:
  %si32 = trunc i64 %si to i32
  %sr = call i32 @checker_uf_find(ptr %parent, i32 %si32)
  %in0 = icmp eq i32 %sr, %fr0
  %grp = select i1 %in0, i32 1, i32 2
  %sg_p = getelementptr inbounds i32, ptr %s2g, i64 %si
  store i32 %grp, ptr %sg_p, align 4
  br label %s2g_cont

s2g_cont:
  %si_next = add i64 %si, 1
  %si_more = icmp slt i64 %si_next, %ll64
  br i1 %si_more, label %s2g_loop, label %extract_groups

; Extract deduplicated G0 (fixes group 2), G1 (fixes group 1), and count unique_G
extract_groups:
  %g0_luts = call ptr @arena_alloc(ptr %perm_arena, i64 1024) ; up to 128 ptrs
  %g1_luts = call ptr @arena_alloc(ptr %perm_arena, i64 1024) ; up to 128 ptrs
  %uniq_bytes = shl i64 %num_perms, 3
  %uniq_luts = call ptr @arena_alloc(ptr %perm_arena, i64 %uniq_bytes)
  %g0_cnt_p = alloca i64, align 8
  %g1_cnt_p = alloca i64, align 8
  %uq_cnt_p = alloca i64, align 8
  store i64 0, ptr %g0_cnt_p, align 8
  store i64 0, ptr %g1_cnt_p, align 8
  store i64 0, ptr %uq_cnt_p, align 8
  br label %ext_outer

ext_outer:
  %ei = phi i64 [ 0, %extract_groups ], [ %ei_next, %ext_outer_cont ]
  %eslot = getelementptr inbounds ptr, ptr %luts_arr, i64 %ei
  %elut = load ptr, ptr %eslot, align 8
  ; Dedup across full group
  %uqc = load i64, ptr %uq_cnt_p, align 8
  %in_uq = call i1 @checker_lut_in_list(ptr %uniq_luts, i64 %uqc, ptr %elut, i64 %lut_bytes)
  br i1 %in_uq, label %ext_outer_cont, label %ext_add_uq

ext_add_uq:
  %uq_slot = getelementptr inbounds ptr, ptr %uniq_luts, i64 %uqc
  store ptr %elut, ptr %uq_slot, align 8
  %uqc1 = add i64 %uqc, 1
  store i64 %uqc1, ptr %uq_cnt_p, align 8
  ; Determine which groups elut moves (moves1 / moves2)
  br label %ext_chk_loop

ext_chk_loop:
  %ek = phi i64 [ 0, %ext_add_uq ], [ %ek_next, %ext_chk_cont ]
  %mv1 = phi i1 [ false, %ext_add_uq ], [ %mv1_n, %ext_chk_cont ]
  %mv2 = phi i1 [ false, %ext_add_uq ], [ %mv2_n, %ext_chk_cont ]
  %ek_p = getelementptr inbounds i32, ptr %elut, i64 %ek
  %ek_v = load i32, ptr %ek_p, align 4
  %ek_nz = icmp ne i32 %ek_v, 0
  br i1 %ek_nz, label %ext_chk_grp, label %ext_chk_keep

ext_chk_grp:
  %esg_p = getelementptr inbounds i32, ptr %s2g, i64 %ek
  %esg = load i32, ptr %esg_p, align 4
  %is_g1 = icmp eq i32 %esg, 1
  %is_g2 = icmp eq i32 %esg, 2
  %mv1_s = or i1 %mv1, %is_g1
  %mv2_s = or i1 %mv2, %is_g2
  br label %ext_chk_cont

ext_chk_keep:
  br label %ext_chk_cont

ext_chk_cont:
  %mv1_n = phi i1 [ %mv1_s, %ext_chk_grp ], [ %mv1, %ext_chk_keep ]
  %mv2_n = phi i1 [ %mv2_s, %ext_chk_grp ], [ %mv2, %ext_chk_keep ]
  %ek_next = add i64 %ek, 1
  %ek_more = icmp slt i64 %ek_next, %ll64
  br i1 %ek_more, label %ext_chk_loop, label %ext_classify

ext_classify:
  ; If !mv2 -> belongs to G0 (including identity!)
  br i1 %mv2_n, label %ext_chk_g1, label %ext_add_g0

ext_add_g0:
  %g0c = load i64, ptr %g0_cnt_p, align 8
  %g0_fit = icmp slt i64 %g0c, 128
  br i1 %g0_fit, label %do_add_g0, label %ret_fail

do_add_g0:
  %g0_slot = getelementptr inbounds ptr, ptr %g0_luts, i64 %g0c
  store ptr %elut, ptr %g0_slot, align 8
  %g0c1 = add i64 %g0c, 1
  store i64 %g0c1, ptr %g0_cnt_p, align 8
  br label %ext_chk_g1

ext_chk_g1:
  ; If !mv1 -> belongs to G1 (including identity!)
  br i1 %mv1_n, label %ext_outer_cont, label %ext_add_g1

ext_add_g1:
  %g1c = load i64, ptr %g1_cnt_p, align 8
  %g1_fit = icmp slt i64 %g1c, 128
  br i1 %g1_fit, label %do_add_g1, label %ret_fail

do_add_g1:
  %g1_slot = getelementptr inbounds ptr, ptr %g1_luts, i64 %g1c
  store ptr %elut, ptr %g1_slot, align 8
  %g1c1 = add i64 %g1c, 1
  store i64 %g1c1, ptr %g1_cnt_p, align 8
  br label %ext_outer_cont

ext_outer_cont:
  %ei_next = add i64 %ei, 1
  %ei_more = icmp slt i64 %ei_next, %num_perms
  br i1 %ei_more, label %ext_outer, label %verify_product

verify_product:
  %g0_n = load i64, ptr %g0_cnt_p, align 8
  %g1_n = load i64, ptr %g1_cnt_p, align 8
  %uq_n = load i64, ptr %uq_cnt_p, align 8
  %prod = mul i64 %g0_n, %g1_n
  %g0_ge2 = icmp sge i64 %g0_n, 2
  %g1_ge2 = icmp sge i64 %g1_n, 2
  %exact_prod = icmp eq i64 %prod, %uq_n
  %prod_lim = icmp sle i64 %prod, 4096
  %vp1 = and i1 %g0_ge2, %g1_ge2
  %vp2 = and i1 %exact_prod, %prod_lim
  %vp_ok = and i1 %vp1, %vp2
  br i1 %vp_ok, label %build_g01, label %ret_fail

; Build merged product LUTs g01_luts[i * g1_n + j] (disjoint supports -> simple merge!)
build_g01:
  %g01_bytes = shl i64 %prod, 3
  %g01_luts = call ptr @arena_alloc(ptr %perm_arena, i64 %g01_bytes)
  %g01_null = icmp eq ptr %g01_luts, null
  br i1 %g01_null, label %ret_fail, label %b01_i

b01_i:
  %bi = phi i64 [ 0, %build_g01 ], [ %bi_next, %b01_i_cont ]
  %l0_slot = getelementptr inbounds ptr, ptr %g0_luts, i64 %bi
  %l0 = load ptr, ptr %l0_slot, align 8
  br label %b01_j

b01_j:
  %bj = phi i64 [ 0, %b01_i ], [ %bj_next, %b01_j_cont ]
  %l1_slot = getelementptr inbounds ptr, ptr %g1_luts, i64 %bj
  %l1 = load ptr, ptr %l1_slot, align 8
  %l01 = call ptr @arena_alloc(ptr %perm_arena, i64 %lut_bytes)
  %l01_null = icmp eq ptr %l01, null
  br i1 %l01_null, label %ret_fail, label %b01_merge

b01_merge:
  %bk = phi i64 [ 0, %b01_j ], [ %bk_next, %b01_merge ]
  %p0k = getelementptr inbounds i32, ptr %l0, i64 %bk
  %p1k = getelementptr inbounds i32, ptr %l1, i64 %bk
  %v0k = load i32, ptr %p0k, align 4
  %v1k = load i32, ptr %p1k, align 4
  %has0 = icmp ne i32 %v0k, 0
  %mvk = select i1 %has0, i32 %v0k, i32 %v1k
  %p01k = getelementptr inbounds i32, ptr %l01, i64 %bk
  store i32 %mvk, ptr %p01k, align 4
  %bk_next = add i64 %bk, 1
  %bk_more = icmp slt i64 %bk_next, %ll64
  br i1 %bk_more, label %b01_merge, label %b01_j_cont

b01_j_cont:
  %ij_base = mul i64 %bi, %g1_n
  %ij = add i64 %ij_base, %bj
  %g01_slot = getelementptr inbounds ptr, ptr %g01_luts, i64 %ij
  store ptr %l01, ptr %g01_slot, align 8
  %bj_next = add i64 %bj, 1
  %bj_more = icmp slt i64 %bj_next, %g1_n
  br i1 %bj_more, label %b01_j, label %b01_i_cont

b01_i_cont:
  %bi_next = add i64 %bi, 1
  %bi_more = icmp slt i64 %bi_next, %g0_n
  br i1 %bi_more, label %b01_i, label %commit_sf

commit_sf:
  %sf_p1 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 1
  %sf_p2 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 2
  %sf_p3 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 3
  %sf_p4 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 4
  %sf_p5 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 5
  %sf_p6 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 6
  %sf_p7 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 7
  %sf_p8 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 8
  %sf_p9 = getelementptr inbounds %SymFactor, ptr %out_sf, i32 0, i32 9
  store i32 %lut_len, ptr %sf_p1, align 4
  store ptr %s2g, ptr %sf_p2, align 8
  store ptr %g0_luts, ptr %sf_p3, align 8
  store i64 %g0_n, ptr %sf_p4, align 8
  store ptr %g1_luts, ptr %sf_p5, align 8
  store i64 %g1_n, ptr %sf_p6, align 8
  store ptr %g01_luts, ptr %sf_p7, align 8
  store ptr null, ptr %sf_p8, align 8
  store ptr null, ptr %sf_p9, align 8
  ; Allocate 512-entry per-element orbit cache when g0_n * g1_n <= 256 (e.g. 144 -> 576 KB)
  %can_cache = icmp sle i64 %prod, 256
  br i1 %can_cache, label %alloc_el_cache, label %sf_mark_valid

alloc_el_cache:
  %ckeys = call ptr @arena_alloc(ptr %perm_arena, i64 4096) ; 512 * 8
  %vec_elems = shl i64 %prod, 9                             ; 512 * prod
  %vec_bytes = shl i64 %vec_elems, 3                        ; * 8
  %cvecs = call ptr @arena_alloc(ptr %perm_arena, i64 %vec_bytes)
  %ck_ok = icmp ne ptr %ckeys, null
  %cv_ok = icmp ne ptr %cvecs, null
  %both_c = and i1 %ck_ok, %cv_ok
  br i1 %both_c, label %store_el_cache, label %sf_mark_valid

store_el_cache:
  store ptr %ckeys, ptr %sf_p8, align 8
  store ptr %cvecs, ptr %sf_p9, align 8
  br label %sf_mark_valid

sf_mark_valid:
  store i32 1, ptr %p_valid, align 4
  ret void

ret_fail:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_canon_walk_val(...) & @checker_canon_relabel_fp(...)
; O(|state|) canonical first-appearance relabeling for large symmetry groups
; (|G| > 256, sf->valid == 2). Assigns each encountered VAL_MODEL symbol its
; first-appearance canonical representative in its orbit, then hashes with
; @state_fp_permuted_models.
; -----------------------------------------------------------------------------
define internal void @checker_canon_walk_val(ptr %v, ptr %s2g, i32 %ll, ptr %canon_syms, ptr %relabel_lut, ptr %next_slot) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %done, label %chk_flags

chk_flags:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %fl7 = and i32 %fl, 7
  %no_model = icmp eq i32 %fl7, 3
  br i1 %no_model, label %done, label %chk_tag

chk_tag:
  %p_tag = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %tag = load i32, ptr %p_tag, align 4
  switch i32 %tag, label %done [
    i32 3, label %w_model
    i32 4, label %w_arr
    i32 5, label %w_arr
    i32 6, label %w_kv
    i32 7, label %w_kv
  ]

w_model:
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %a64 = load i64, ptr %p_a, align 8
  %ll64 = sext i32 %ll to i64
  %in_lo = icmp sgt i64 %a64, 0
  %in_hi = icmp slt i64 %a64, %ll64
  %in_b = and i1 %in_lo, %in_hi
  br i1 %in_b, label %wm_chk, label %done

wm_chk:
  %grp_p = getelementptr inbounds i32, ptr %s2g, i64 %a64
  %grp = load i32, ptr %grp_p, align 4
  %in_grp = icmp sgt i32 %grp, 0
  br i1 %in_grp, label %wm_chk_seen, label %done

wm_chk_seen:
  %rl_p = getelementptr inbounds i32, ptr %relabel_lut, i64 %a64
  %rl_v = load i32, ptr %rl_p, align 4
  %unseen = icmp eq i32 %rl_v, 0
  br i1 %unseen, label %wm_assign, label %done

wm_assign:
  %g0 = sub i32 %grp, 1
  %g0_64 = sext i32 %g0 to i64
  %ns_p = getelementptr inbounds i32, ptr %next_slot, i64 %g0_64
  %slot = load i32, ptr %ns_p, align 4
  %slot_ok = icmp slt i32 %slot, 64
  br i1 %slot_ok, label %wm_store, label %done

wm_store:
  %slot64 = sext i32 %slot to i64
  %cbase = shl i64 %g0_64, 6
  %cidx = add i64 %cbase, %slot64
  %cs_p = getelementptr inbounds i32, ptr %canon_syms, i64 %cidx
  %csym = load i32, ptr %cs_p, align 4
  store i32 %csym, ptr %rl_p, align 4
  %slot1 = add i32 %slot, 1
  store i32 %slot1, ptr %ns_p, align 4
  br label %done

w_arr:
  %p_alen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %p_adat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %alen = load i64, ptr %p_alen, align 8
  %adat = load ptr, ptr %p_adat, align 8
  %has_a = icmp sgt i64 %alen, 0
  br i1 %has_a, label %wa_loop, label %done

wa_loop:
  %ai = phi i64 [ 0, %w_arr ], [ %ai_n, %wa_loop ]
  %ae_p = getelementptr inbounds ptr, ptr %adat, i64 %ai
  %ae = load ptr, ptr %ae_p, align 8
  call void @checker_canon_walk_val(ptr %ae, ptr %s2g, i32 %ll, ptr %canon_syms, ptr %relabel_lut, ptr %next_slot)
  %ai_n = add i64 %ai, 1
  %ai_more = icmp slt i64 %ai_n, %alen
  br i1 %ai_more, label %wa_loop, label %done

w_kv:
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %p_kdat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %klen = load i64, ptr %p_klen, align 8
  %kdat = load ptr, ptr %p_kdat, align 8
  %has_k = icmp sgt i64 %klen, 0
  br i1 %has_k, label %wk_loop, label %done

wk_loop:
  %ki = phi i64 [ 0, %w_kv ], [ %ki_n, %wk_loop ]
  %kv = getelementptr inbounds %KVEntry, ptr %kdat, i64 %ki
  %kk = load ptr, ptr %kv, align 8
  %kv_p = getelementptr inbounds %KVEntry, ptr %kv, i32 0, i32 1
  %kv_v = load ptr, ptr %kv_p, align 8
  call void @checker_canon_walk_val(ptr %kk, ptr %s2g, i32 %ll, ptr %canon_syms, ptr %relabel_lut, ptr %next_slot)
  call void @checker_canon_walk_val(ptr %kv_v, ptr %s2g, i32 %ll, ptr %canon_syms, ptr %relabel_lut, ptr %next_slot)
  %ki_n = add i64 %ki, 1
  %ki_more = icmp slt i64 %ki_n, %klen
  br i1 %ki_more, label %wk_loop, label %done

done:
  ret void
}


define internal i64 @checker_canon_relabel_fp(ptr %scratch_arena, ptr %st, ptr %sf) {
entry:
  %next_slot = alloca [16 x i32], align 4
  %p_used = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_used = load i64, ptr %p_used, align 8

  %p_ll  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 1
  %p_s2g = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 2
  %p_cs  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 10
  %ll    = load i32, ptr %p_ll, align 4
  %s2g   = load ptr, ptr %p_s2g, align 8
  %cs    = load ptr, ptr %p_cs, align 8

  %ll64 = sext i32 %ll to i64
  %rl_bytes = shl i64 %ll64, 2
  %rl_lut = call ptr @arena_alloc(ptr %scratch_arena, i64 %rl_bytes)
  br label %z_loop

z_loop:
  %zi = phi i64 [ 0, %entry ], [ %zi_n, %z_loop ]
  %zp = getelementptr inbounds i32, ptr %next_slot, i64 %zi
  store i32 0, ptr %zp, align 4
  %zi_n = add i64 %zi, 1
  %z_more = icmp slt i64 %zi_n, 16
  br i1 %z_more, label %z_loop, label %walk_state

walk_state:
  %p_vals = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %p_nv   = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %vals   = load ptr, ptr %p_vals, align 8
  %nv32   = load i32, ptr %p_nv, align 4
  %nv     = sext i32 %nv32 to i64
  %has_v  = icmp sgt i64 %nv, 0
  br i1 %has_v, label %ws_loop, label %compute_fp

ws_loop:
  %wi = phi i64 [ 0, %walk_state ], [ %wi_n, %ws_loop ]
  %vs = getelementptr inbounds ptr, ptr %vals, i64 %wi
  %vv = load ptr, ptr %vs, align 8
  call void @checker_canon_walk_val(ptr %vv, ptr %s2g, i32 %ll, ptr %cs, ptr %rl_lut, ptr %next_slot)
  %wi_n = add i64 %wi, 1
  %wi_more = icmp slt i64 %wi_n, %nv
  br i1 %wi_more, label %ws_loop, label %compute_fp

compute_fp:
  %fp = call i64 @state_fp_permuted_models(ptr %st, ptr %rl_lut, i32 %ll)
  store i64 %saved_used, ptr %p_used, align 8
  ret i64 %fp
}

; -----------------------------------------------------------------------------
; Helper: @checker_factored_orbit(ptr %scratch_arena, ptr %fpset, ptr %st,
;                                 ptr %sf, i32 %use_atomic, i32 %mode,
;                                 ptr %out_min_fp) -> i32
; Factored product-group symmetry orbit hashing (|G0| + |G1| instead of |G0|*|G1|).
; mode == 0: insert all |G0|*|G1| state fps into fpset.
; mode == 1: compute min_{i,j} fp into *out_min_fp (no fpset insertion).
; Returns 0 on success, -1 on OOM.
; -----------------------------------------------------------------------------
define internal i32 @checker_factored_orbit(ptr %scratch_arena, ptr %fpset, ptr %st, ptr %sf, i32 %use_atomic, i32 %mode, ptr %out_min_fp) {
entry:
  %sum0_p   = alloca i64, align 8
  %min_fp_p = alloca i64, align 8
  %p_used = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_used = load i64, ptr %p_used, align 8

  %p_vals = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %p_nv   = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %vals   = load ptr, ptr %p_vals, align 8
  %nv32   = load i32, ptr %p_nv, align 4
  %nv     = sext i32 %nv32 to i64

  %p_ll   = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 1
  %p_s2g  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 2
  %p_g0l  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 3
  %p_g0n  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 4
  %p_g1l  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 5
  %p_g1n  = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 6
  %p_g01l = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 7
  %p_ck   = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 8
  %p_cv   = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 9
  %ll     = load i32, ptr %p_ll, align 4
  %s2g    = load ptr, ptr %p_s2g, align 8
  %g0l    = load ptr, ptr %p_g0l, align 8
  %g0n    = load i64, ptr %p_g0n, align 8
  %g1l    = load ptr, ptr %p_g1l, align 8
  %g1n    = load i64, ptr %p_g1n, align 8
  %g01l   = load ptr, ptr %p_g01l, align 8
  %ckeys  = load ptr, ptr %p_ck, align 8
  %cvecs  = load ptr, ptr %p_cv, align 8
  %has_el_cache = icmp ne ptr %ckeys, null
  %g01n   = mul i64 %g0n, %g1n

  ; Per-variable metadata in scratch_arena: masks[nv], h0[nv], ptrs[nv]
  %nv_b4 = shl i64 %nv, 2
  %nv_b8 = shl i64 %nv, 3
  %var_masks = call ptr @arena_alloc(ptr %scratch_arena, i64 %nv_b4)
  %var_h0    = call ptr @arena_alloc(ptr %scratch_arena, i64 %nv_b8)
  %var_ptrs  = call ptr @arena_alloc(ptr %scratch_arena, i64 %nv_b8)
  %has_vars = icmp sgt i64 %nv, 0
  br i1 %has_vars, label %var_loop, label %combine_init

; --- Phase 1: Precompute factored per-variable hashes ---
var_loop:
  %k = phi i64 [ 0, %entry ], [ %k_next, %var_cont ]
  %vslot = getelementptr inbounds ptr, ptr %vals, i64 %k
  %v = load ptr, ptr %vslot, align 8
  %m64 = call i64 @val_sym_mask(ptr %v, ptr %s2g, i32 %ll)
  %m32 = trunc i64 %m64 to i32
  %mask = and i32 %m32, 3
  %mp = getelementptr inbounds i32, ptr %var_masks, i64 %k
  store i32 %mask, ptr %mp, align 4

  switch i32 %mask, label %var_m3 [
    i32 0, label %var_m0
    i32 1, label %var_m1
    i32 2, label %var_m2
  ]

var_m0:
  %vh0 = call i64 @val_hash(ptr %v)
  %h0p = getelementptr inbounds i64, ptr %var_h0, i64 %k
  store i64 %vh0, ptr %h0p, align 8
  br label %var_cont

var_m1:
  %b1 = shl i64 %g0n, 3
  %arr1 = call ptr @arena_alloc(ptr %scratch_arena, i64 %b1)
  %vp1 = getelementptr inbounds ptr, ptr %var_ptrs, i64 %k
  store ptr %arr1, ptr %vp1, align 8
  br label %m1_loop

m1_loop:
  %m1i = phi i64 [ 0, %var_m1 ], [ %m1i_n, %m1_loop ]
  %l0s = getelementptr inbounds ptr, ptr %g0l, i64 %m1i
  %l0p = load ptr, ptr %l0s, align 8
  %h1v = call i64 @val_hash_permuted_models(ptr %v, ptr %l0p, i32 %ll)
  %a1s = getelementptr inbounds i64, ptr %arr1, i64 %m1i
  store i64 %h1v, ptr %a1s, align 8
  %m1i_n = add i64 %m1i, 1
  %m1_more = icmp slt i64 %m1i_n, %g0n
  br i1 %m1_more, label %m1_loop, label %var_cont

var_m2:
  %b2 = shl i64 %g1n, 3
  %arr2 = call ptr @arena_alloc(ptr %scratch_arena, i64 %b2)
  %vp2 = getelementptr inbounds ptr, ptr %var_ptrs, i64 %k
  store ptr %arr2, ptr %vp2, align 8
  br label %m2_loop

m2_loop:
  %m2j = phi i64 [ 0, %var_m2 ], [ %m2j_n, %m2_loop ]
  %l1s = getelementptr inbounds ptr, ptr %g1l, i64 %m2j
  %l1p = load ptr, ptr %l1s, align 8
  %h2v = call i64 @val_hash_permuted_models(ptr %v, ptr %l1p, i32 %ll)
  %a2s = getelementptr inbounds i64, ptr %arr2, i64 %m2j
  store i64 %h2v, ptr %a2s, align 8
  %m2j_n = add i64 %m2j, 1
  %m2_more = icmp slt i64 %m2j_n, %g1n
  br i1 %m2_more, label %m2_loop, label %var_cont

var_m3:
  %b3 = shl i64 %g01n, 3
  %arr3 = call ptr @arena_alloc(ptr %scratch_arena, i64 %b3)
  %vp3 = getelementptr inbounds ptr, ptr %var_ptrs, i64 %k
  store ptr %arr3, ptr %vp3, align 8
  %vtag_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %vtag = load i32, ptr %vtag_p, align 4
  %is_set = icmp eq i32 %vtag, 4
  br i1 %is_set, label %m3_set, label %m3_full_loop

; Factored VAL_SET (e.g. messages): partition elements by mask (0, 1, 2, 3)!
m3_set:
  %slen_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %sdat_p = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %slen = load i64, ptr %slen_p, align 8
  %sdat = load ptr, ptr %sdat_p, align 8
  %sb1 = shl i64 %g0n, 3
  %sb2 = shl i64 %g1n, 3
  %sum1 = call ptr @arena_alloc(ptr %scratch_arena, i64 %sb1)
  %sum2 = call ptr @arena_alloc(ptr %scratch_arena, i64 %sb2)
  %sum3 = call ptr @arena_alloc(ptr %scratch_arena, i64 %b3)
  store i64 0, ptr %sum0_p, align 8
  %has_el = icmp sgt i64 %slen, 0
  br i1 %has_el, label %set_el_loop, label %set_fin_i

set_el_loop:
  %ei = phi i64 [ 0, %m3_set ], [ %ei_n, %set_el_cont ]
  %es = getelementptr inbounds ptr, ptr %sdat, i64 %ei
  %el = load ptr, ptr %es, align 8
  %em64 = call i64 @val_sym_mask(ptr %el, ptr %s2g, i32 %ll)
  %em32 = trunc i64 %em64 to i32
  %em = and i32 %em32, 3
  switch i32 %em, label %el_m3 [
    i32 0, label %el_m0
    i32 1, label %el_m1
    i32 2, label %el_m2
  ]

el_m0:
  %eh0 = call i64 @val_hash(ptr %el)
  %emh0 = call i64 @hash_mix64(i64 %eh0)
  %s0_cur = load i64, ptr %sum0_p, align 8
  %s0_new = add i64 %s0_cur, %emh0
  store i64 %s0_new, ptr %sum0_p, align 8
  br label %set_el_cont

el_m1:
  br label %el_m1_loop

el_m1_loop:
  %e1i = phi i64 [ 0, %el_m1 ], [ %e1i_n, %el_m1_loop ]
  %el0s = getelementptr inbounds ptr, ptr %g0l, i64 %e1i
  %el0p = load ptr, ptr %el0s, align 8
  %eh1 = call i64 @val_hash_permuted_models(ptr %el, ptr %el0p, i32 %ll)
  %emh1 = call i64 @hash_mix64(i64 %eh1)
  %s1p = getelementptr inbounds i64, ptr %sum1, i64 %e1i
  %s1c = load i64, ptr %s1p, align 8
  %s1n = add i64 %s1c, %emh1
  store i64 %s1n, ptr %s1p, align 8
  %e1i_n = add i64 %e1i, 1
  %e1_more = icmp slt i64 %e1i_n, %g0n
  br i1 %e1_more, label %el_m1_loop, label %set_el_cont

el_m2:
  br label %el_m2_loop

el_m2_loop:
  %e2j = phi i64 [ 0, %el_m2 ], [ %e2j_n, %el_m2_loop ]
  %el1s = getelementptr inbounds ptr, ptr %g1l, i64 %e2j
  %el1p = load ptr, ptr %el1s, align 8
  %eh2 = call i64 @val_hash_permuted_models(ptr %el, ptr %el1p, i32 %ll)
  %emh2 = call i64 @hash_mix64(i64 %eh2)
  %s2p = getelementptr inbounds i64, ptr %sum2, i64 %e2j
  %s2c = load i64, ptr %s2p, align 8
  %s2n = add i64 %s2c, %emh2
  store i64 %s2n, ptr %s2p, align 8
  %e2j_n = add i64 %e2j, 1
  %e2_more = icmp slt i64 %e2j_n, %g1n
  br i1 %e2_more, label %el_m2_loop, label %set_el_cont

el_m3:
  br i1 %has_el_cache, label %el_m3_chk_cache, label %el_m3_loop

el_m3_chk_cache:
  %el_h = call i64 @val_hash(ptr %el)
  %el_h_nz = icmp ne i64 %el_h, 0
  br i1 %el_h_nz, label %el_m3_probe, label %el_m3_loop

el_m3_probe:
  %cslot = and i64 %el_h, 511
  %ck_p = getelementptr inbounds i64, ptr %ckeys, i64 %cslot
  %ck_v = load i64, ptr %ck_p, align 8
  %vec_off = mul i64 %cslot, %g01n
  %cvec = getelementptr inbounds i64, ptr %cvecs, i64 %vec_off
  %c_hit = icmp eq i64 %ck_v, %el_h
  br i1 %c_hit, label %el_m3_neon_init, label %el_m3_fill_loop

; Cache hit: <4 x i64> SIMD accumulation sum3[k] += cvec[k] (AVX2 vpaddq / NEON add.2d / RVV vadd.vv)
el_m3_neon_init:
  %g01_vlim = and i64 %g01n, -4
  %has_v = icmp sgt i64 %g01_vlim, 0
  br i1 %has_v, label %el_m3_neon_loop, label %el_m3_tail_chk

el_m3_neon_loop:
  %vk = phi i64 [ 0, %el_m3_neon_init ], [ %vk_n, %el_m3_neon_loop ]
  %vs_p = getelementptr inbounds i64, ptr %sum3, i64 %vk
  %vc_p = getelementptr inbounds i64, ptr %cvec, i64 %vk
  %vs_v = load <4 x i64>, ptr %vs_p, align 8
  %vc_v = load <4 x i64>, ptr %vc_p, align 8
  %vs_n = add <4 x i64> %vs_v, %vc_v
  store <4 x i64> %vs_n, ptr %vs_p, align 8
  %vk_n = add i64 %vk, 4
  %v_more = icmp slt i64 %vk_n, %g01_vlim
  br i1 %v_more, label %el_m3_neon_loop, label %el_m3_tail_chk

el_m3_tail_chk:
  %has_tail = icmp slt i64 %g01_vlim, %g01n
  br i1 %has_tail, label %el_m3_tail, label %set_el_cont

el_m3_tail:
  %tk = phi i64 [ %g01_vlim, %el_m3_tail_chk ], [ %tk_n, %el_m3_tail ]
  %ts_p = getelementptr inbounds i64, ptr %sum3, i64 %tk
  %tc_p = getelementptr inbounds i64, ptr %cvec, i64 %tk
  %ts_v = load i64, ptr %ts_p, align 8
  %tc_v = load i64, ptr %tc_p, align 8
  %ts_n = add i64 %ts_v, %tc_v
  store i64 %ts_n, ptr %ts_p, align 8
  %tk_n = add i64 %tk, 1
  %t_more = icmp slt i64 %tk_n, %g01n
  br i1 %t_more, label %el_m3_tail, label %set_el_cont

; Cache miss: compute once into cvec, store key, and accumulate into sum3
el_m3_fill_loop:
  %f3ij = phi i64 [ 0, %el_m3_probe ], [ %f3ij_n, %el_m3_fill_loop ]
  %fl01s = getelementptr inbounds ptr, ptr %g01l, i64 %f3ij
  %fl01p = load ptr, ptr %fl01s, align 8
  %feh3 = call i64 @val_hash_permuted_models(ptr %el, ptr %fl01p, i32 %ll)
  %femh3 = call i64 @hash_mix64(i64 %feh3)
  %cv_ep = getelementptr inbounds i64, ptr %cvec, i64 %f3ij
  store i64 %femh3, ptr %cv_ep, align 8
  %fs3p = getelementptr inbounds i64, ptr %sum3, i64 %f3ij
  %fs3c = load i64, ptr %fs3p, align 8
  %fs3n = add i64 %fs3c, %femh3
  store i64 %fs3n, ptr %fs3p, align 8
  %f3ij_n = add i64 %f3ij, 1
  %f3_more = icmp slt i64 %f3ij_n, %g01n
  br i1 %f3_more, label %el_m3_fill_loop, label %el_m3_fill_commit

el_m3_fill_commit:
  store i64 %el_h, ptr %ck_p, align 8
  br label %set_el_cont

el_m3_loop:
  %e3ij = phi i64 [ 0, %el_m3 ], [ 0, %el_m3_chk_cache ], [ %e3ij_n, %el_m3_loop ]
  %el01s = getelementptr inbounds ptr, ptr %g01l, i64 %e3ij
  %el01p = load ptr, ptr %el01s, align 8
  %eh3 = call i64 @val_hash_permuted_models(ptr %el, ptr %el01p, i32 %ll)
  %emh3 = call i64 @hash_mix64(i64 %eh3)
  %s3p = getelementptr inbounds i64, ptr %sum3, i64 %e3ij
  %s3c = load i64, ptr %s3p, align 8
  %s3n = add i64 %s3c, %emh3
  store i64 %s3n, ptr %s3p, align 8
  %e3ij_n = add i64 %e3ij, 1
  %e3_more = icmp slt i64 %e3ij_n, %g01n
  br i1 %e3_more, label %el_m3_loop, label %set_el_cont

set_el_cont:
  %ei_n = add i64 %ei, 1
  %ei_more = icmp slt i64 %ei_n, %slen
  br i1 %ei_more, label %set_el_loop, label %set_fin_i

set_fin_i:
  %s0_tot = load i64, ptr %sum0_p, align 8
  br label %set_fin_iloop

set_fin_iloop:
  %sfi = phi i64 [ 0, %set_fin_i ], [ %sfi_n, %set_fin_icont ]
  %s1_fp = getelementptr inbounds i64, ptr %sum1, i64 %sfi
  %s1_fv = load i64, ptr %s1_fp, align 8
  %s01 = add i64 %s0_tot, %s1_fv
  %sf_base = mul i64 %sfi, %g1n
  br label %set_fin_jloop

set_fin_jloop:
  %sfj = phi i64 [ 0, %set_fin_iloop ], [ %sfj_n, %set_fin_jloop ]
  %s2_fp = getelementptr inbounds i64, ptr %sum2, i64 %sfj
  %s2_fv = load i64, ptr %s2_fp, align 8
  %sf_ij = add i64 %sf_base, %sfj
  %s3_fp = getelementptr inbounds i64, ptr %sum3, i64 %sf_ij
  %s3_fv = load i64, ptr %s3_fp, align 8
  %s012 = add i64 %s01, %s2_fv
  %s_all = add i64 %s012, %s3_fv
  ; Exact v5 VAL_SET formula: hash_combine(5000011, hash_combine(slen, s_all))
  %sh_inner = call i64 @hash_combine(i64 %slen, i64 %s_all)
  %sh_fin = call i64 @hash_combine(i64 5000011, i64 %sh_inner)
  %a3_sfp = getelementptr inbounds i64, ptr %arr3, i64 %sf_ij
  store i64 %sh_fin, ptr %a3_sfp, align 8
  %sfj_n = add i64 %sfj, 1
  %sfj_more = icmp slt i64 %sfj_n, %g1n
  br i1 %sfj_more, label %set_fin_jloop, label %set_fin_icont

set_fin_icont:
  %sfi_n = add i64 %sfi, 1
  %sfi_more = icmp slt i64 %sfi_n, %g0n
  br i1 %sfi_more, label %set_fin_iloop, label %var_cont

m3_full_loop:
  %m3ij = phi i64 [ 0, %var_m3 ], [ %m3ij_n, %m3_full_loop ]
  %l01s = getelementptr inbounds ptr, ptr %g01l, i64 %m3ij
  %l01p = load ptr, ptr %l01s, align 8
  %h3v = call i64 @val_hash_permuted_models(ptr %v, ptr %l01p, i32 %ll)
  %a3s = getelementptr inbounds i64, ptr %arr3, i64 %m3ij
  store i64 %h3v, ptr %a3s, align 8
  %m3ij_n = add i64 %m3ij, 1
  %m3_more = icmp slt i64 %m3ij_n, %g01n
  br i1 %m3_more, label %m3_full_loop, label %var_cont

var_cont:
  %k_next = add i64 %k, 1
  %k_more = icmp slt i64 %k_next, %nv
  br i1 %k_more, label %var_loop, label %combine_init

; --- Phase 2: Tight register combination over i in 0..g0n, j in 0..g1n ---
combine_init:
  %init_sh = call i64 @hash_combine(i64 9000011, i64 %nv)
  %is_min_mode = icmp eq i32 %mode, 1
  %is_par_ins = icmp eq i32 %mode, 2
  %need_min = or i1 %is_min_mode, %is_par_ins
  %is_atom = icmp ne i32 %use_atomic, 0
  %orbit_bytes = shl i64 %g01n, 3
  %orbit_fps = call ptr @arena_alloc(ptr %scratch_arena, i64 %orbit_bytes)
  br i1 %need_min, label %load_init_min, label %comb_i

load_init_min:
  %m0_in = load i64, ptr %out_min_fp, align 8
  store i64 %m0_in, ptr %min_fp_p, align 8
  br label %comb_i

comb_i:
  %ci = phi i64 [ 0, %combine_init ], [ 0, %load_init_min ], [ %ci_n, %comb_i_cont ]
  %c_base = mul i64 %ci, %g1n
  br label %comb_j

comb_j:
  %cj = phi i64 [ 0, %comb_i ], [ %cj_n, %comb_j_cont ]
  %c_ij = add i64 %c_base, %cj
  br i1 %has_vars, label %comb_k, label %comb_emit

comb_k:
  %ck = phi i64 [ 0, %comb_j ], [ %ck_n, %comb_k_cont ]
  %acc = phi i64 [ %init_sh, %comb_j ], [ %acc2, %comb_k_cont ]
  %cmp_mp = getelementptr inbounds i32, ptr %var_masks, i64 %ck
  %cmask = load i32, ptr %cmp_mp, align 4
  switch i32 %cmask, label %ck_m3 [
    i32 0, label %ck_m0
    i32 1, label %ck_m1
    i32 2, label %ck_m2
  ]

ck_m0:
  %ch0_p = getelementptr inbounds i64, ptr %var_h0, i64 %ck
  %ch0 = load i64, ptr %ch0_p, align 8
  br label %comb_k_cont

ck_m1:
  %cvp1 = getelementptr inbounds ptr, ptr %var_ptrs, i64 %ck
  %ca1 = load ptr, ptr %cvp1, align 8
  %ch1_p = getelementptr inbounds i64, ptr %ca1, i64 %ci
  %ch1 = load i64, ptr %ch1_p, align 8
  br label %comb_k_cont

ck_m2:
  %cvp2 = getelementptr inbounds ptr, ptr %var_ptrs, i64 %ck
  %ca2 = load ptr, ptr %cvp2, align 8
  %ch2_p = getelementptr inbounds i64, ptr %ca2, i64 %cj
  %ch2 = load i64, ptr %ch2_p, align 8
  br label %comb_k_cont

ck_m3:
  %cvp3 = getelementptr inbounds ptr, ptr %var_ptrs, i64 %ck
  %ca3 = load ptr, ptr %cvp3, align 8
  %ch3_p = getelementptr inbounds i64, ptr %ca3, i64 %c_ij
  %ch3 = load i64, ptr %ch3_p, align 8
  br label %comb_k_cont

comb_k_cont:
  %cvh = phi i64 [ %ch0, %ck_m0 ], [ %ch1, %ck_m1 ], [ %ch2, %ck_m2 ], [ %ch3, %ck_m3 ]
  %acc2 = call i64 @hash_combine(i64 %acc, i64 %cvh)
  %ck_n = add i64 %ck, 1
  %ck_more = icmp slt i64 %ck_n, %nv
  br i1 %ck_more, label %comb_k, label %comb_emit

comb_emit:
  %st_h = phi i64 [ %init_sh, %comb_j ], [ %acc2, %comb_k_cont ]
  br i1 %is_par_ins, label %emit_par_both, label %chk_emit_min

emit_par_both:
  %ofp_slot_p = getelementptr inbounds i64, ptr %orbit_fps, i64 %c_ij
  store i64 %st_h, ptr %ofp_slot_p, align 8
  %cur_mp = load i64, ptr %min_fp_p, align 8
  %lt_mp = icmp ult i64 %st_h, %cur_mp
  %new_mp = select i1 %lt_mp, i64 %st_h, i64 %cur_mp
  store i64 %new_mp, ptr %min_fp_p, align 8
  br label %comb_j_cont

chk_emit_min:
  br i1 %is_min_mode, label %emit_min, label %emit_ins

emit_min:
  %cur_m = load i64, ptr %min_fp_p, align 8
  %lt_m = icmp ult i64 %st_h, %cur_m
  %new_m = select i1 %lt_m, i64 %st_h, i64 %cur_m
  store i64 %new_m, ptr %min_fp_p, align 8
  br label %comb_j_cont

emit_ins:
  %ofp_slot = getelementptr inbounds i64, ptr %orbit_fps, i64 %c_ij
  store i64 %st_h, ptr %ofp_slot, align 8
  br label %comb_j_cont

comb_j_cont:
  %cj_n = add i64 %cj, 1
  %cj_more = icmp slt i64 %cj_n, %g1n
  br i1 %cj_more, label %comb_j, label %comb_i_cont

comb_i_cont:
  %ci_n = add i64 %ci, 1
  %ci_more = icmp slt i64 %ci_n, %g0n
  br i1 %ci_more, label %comb_i, label %done_ok

done_ok:
  br i1 %is_par_ins, label %do_par_ins, label %chk_done_min

do_par_ins:
  %p_raw_fp = load i64, ptr %out_min_fp, align 8
  %p_fin_m = load i64, ptr %min_fp_p, align 8
  %p_rc_m = call i32 @fp_set_insert_atomic_nocnt(ptr %fpset, i64 %p_fin_m)
  %p_m_full = icmp slt i32 %p_rc_m, 0
  br i1 %p_m_full, label %restore_full, label %do_par_chk_new

do_par_chk_new:
  %p_is_new = icmp eq i32 %p_rc_m, 1
  br i1 %p_is_new, label %do_par_fill, label %restore_dup

do_par_fill:
  %p_rc_r = call i32 @fp_set_insert_atomic_nocnt(ptr %fpset, i64 %p_raw_fp)
  %p_r_full = icmp slt i32 %p_rc_r, 0
  br i1 %p_r_full, label %restore_full, label %do_par_batch

do_par_batch:
  %p_b_cnt = call i64 @fp_set_insert_batch_atomic_nocnt(ptr %fpset, ptr %orbit_fps, i64 %g01n)
  %p_b_full = icmp slt i64 %p_b_cnt, 0
  br i1 %p_b_full, label %restore_full, label %do_par_ret_new

do_par_ret_new:
  %p_r64 = sext i32 %p_rc_r to i64
  %p_tot1 = add i64 1, %p_r64
  %p_tot = add i64 %p_tot1, %p_b_cnt
  store i64 %p_tot, ptr %out_min_fp, align 8
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 1

restore_dup:
  store i64 0, ptr %out_min_fp, align 8
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 0

restore_full:
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 -1

chk_done_min:
  br i1 %is_min_mode, label %store_out_min, label %do_batch_ins

do_batch_ins:
  br i1 %is_atom, label %batch_atom, label %batch_seq

batch_atom:
  %ba_rc = call i32 @fp_set_insert_batch_atomic(ptr %fpset, ptr %orbit_fps, i64 %g01n)
  %ba_full = icmp slt i32 %ba_rc, 0
  br i1 %ba_full, label %restore_full, label %restore_ok

batch_seq:
  %bs_rc = call i32 @fp_set_insert_batch(ptr %fpset, ptr %orbit_fps, i64 %g01n)
  %bs_full = icmp slt i32 %bs_rc, 0
  br i1 %bs_full, label %restore_full, label %restore_ok

store_out_min:
  %fin_m = load i64, ptr %min_fp_p, align 8
  store i64 %fin_m, ptr %out_min_fp, align 8
  br label %restore_ok

restore_ok:
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_insert_orbit(ptr %scratch_arena, ptr %fpset, ptr %st,
;                               ptr %perms_arr, ptr %luts_arr, i32 %lut_len,
;                               i64 %num_perms, i32 %use_atomic) -> i32
; Group-orbit symmetry fast-path: inserts permuted fingerprints for every p in
; sym_group into fpset using zero-alloc @state_fp_permuted when LUTs exist.
; Returns 0 on success, -1 on OOM.
; -----------------------------------------------------------------------------
define internal i32 @checker_insert_orbit(ptr %scratch_arena, ptr %fpset, ptr %st, ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms, i32 %use_atomic) {
entry:
  %has_sym = icmp sgt i64 %num_perms, 0
  br i1 %has_sym, label %chk_factored, label %ok

chk_factored:
  %has_sf_ptr = icmp ne ptr %sym_factor, null
  br i1 %has_sf_ptr, label %chk_sf_valid, label %loop_init

chk_sf_valid:
  %p_sfv = getelementptr inbounds %SymFactor, ptr %sym_factor, i32 0, i32 0
  %sfv = load i32, ptr %p_sfv, align 4
  %use_sf = icmp eq i32 %sfv, 1
  br i1 %use_sf, label %run_factored, label %loop_init

run_factored:
  %frc = call i32 @checker_factored_orbit(ptr %scratch_arena, ptr %fpset, ptr %st, ptr %sym_factor, i32 %use_atomic, i32 0, ptr null)
  ret i32 %frc

loop_init:
  %has_luts = icmp ne ptr %luts_arr, null
  %is_mo    = icmp ne i32 %model_only, 0
  %is_atom  = icmp ne i32 %use_atomic, 0
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_next, %cont ]
  br i1 %has_luts, label %use_lut, label %use_perm

use_lut:
  %l_slot = getelementptr inbounds ptr, ptr %luts_arr, i64 %i
  %lut = load ptr, ptr %l_slot, align 8
  br i1 %is_mo, label %use_lut_mo, label %use_lut_gen

use_lut_mo:
  %pfp_mo = call i64 @state_fp_permuted_models(ptr %st, ptr %lut, i32 %lut_len)
  br label %do_insert

use_lut_gen:
  %pfp_lut = call i64 @state_fp_permuted(ptr %st, ptr %lut, i32 %lut_len)
  br label %do_insert

use_perm:
  %p_slot = getelementptr inbounds ptr, ptr %perms_arr, i64 %i
  %perm = load ptr, ptr %p_slot, align 8
  %pfp_gen = call i64 @state_permute_fp(ptr %scratch_arena, ptr %st, ptr %perm)
  br label %do_insert

do_insert:
  %pfp = phi i64 [ %pfp_mo, %use_lut_mo ], [ %pfp_lut, %use_lut_gen ], [ %pfp_gen, %use_perm ]
  br i1 %is_atom, label %ins_atom, label %ins_seq

ins_atom:
  %ins_a = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %pfp)
  br label %chk_ins

ins_seq:
  %ins_s = call i32 @fp_set_insert(ptr %fpset, i64 %pfp)
  br label %chk_ins

chk_ins:
  %ins = phi i32 [ %ins_a, %ins_atom ], [ %ins_s, %ins_seq ]
  %oom = icmp slt i32 %ins, 0
  br i1 %oom, label %err_oom, label %cont

cont:
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num_perms
  br i1 %more, label %loop, label %ok

ok:
  ret i32 0

err_oom:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; Helper: @checker_par_canon_fp(ptr %scratch_arena, ptr %st, i64 %fp0,
;                               ptr %perms_arr, ptr %luts_arr, i32 %lut_len,
;                               i64 %num_perms) -> i64
; Computes race-free canonical orbit representative min(fp0, min_p perm_fp(st,p))
; for atomic parallel deduplication when SYMMETRY is enabled.
; -----------------------------------------------------------------------------
define internal i64 @checker_par_canon_fp(ptr %scratch_arena, ptr %st, i64 %fp0, ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms) {
entry:
  %min_out = alloca i64, align 8
  %has_sym = icmp sgt i64 %num_perms, 0
  br i1 %has_sym, label %chk_factored, label %ret_fp0

chk_factored:
  %has_sf_ptr = icmp ne ptr %sym_factor, null
  br i1 %has_sf_ptr, label %chk_sf_valid, label %loop_init

chk_sf_valid:
  %p_sfv = getelementptr inbounds %SymFactor, ptr %sym_factor, i32 0, i32 0
  %sfv = load i32, ptr %p_sfv, align 4
  %use_sf = icmp eq i32 %sfv, 1
  br i1 %use_sf, label %run_factored, label %loop_init

run_factored:
  store i64 %fp0, ptr %min_out, align 8
  %frc = call i32 @checker_factored_orbit(ptr %scratch_arena, ptr null, ptr %st, ptr %sym_factor, i32 0, i32 1, ptr %min_out)
  %fmin = load i64, ptr %min_out, align 8
  ret i64 %fmin

ret_fp0:
  ret i64 %fp0

loop_init:
  %has_luts = icmp ne ptr %luts_arr, null
  %is_mo    = icmp ne i32 %model_only, 0
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_next, %cont ]
  %min_fp = phi i64 [ %fp0, %loop_init ], [ %new_min, %cont ]
  br i1 %has_luts, label %use_lut, label %use_perm

use_lut:
  %l_slot = getelementptr inbounds ptr, ptr %luts_arr, i64 %i
  %lut = load ptr, ptr %l_slot, align 8
  br i1 %is_mo, label %use_lut_mo, label %use_lut_gen

use_lut_mo:
  %pfp_mo = call i64 @state_fp_permuted_models(ptr %st, ptr %lut, i32 %lut_len)
  br label %cont

use_lut_gen:
  %pfp_l = call i64 @state_fp_permuted(ptr %st, ptr %lut, i32 %lut_len)
  br label %cont

use_perm:
  %p_slot = getelementptr inbounds ptr, ptr %perms_arr, i64 %i
  %perm = load ptr, ptr %p_slot, align 8
  %pfp_g = call i64 @state_permute_fp(ptr %scratch_arena, ptr %st, ptr %perm)
  br label %cont

cont:
  %pfp = phi i64 [ %pfp_mo, %use_lut_mo ], [ %pfp_l, %use_lut_gen ], [ %pfp_g, %use_perm ]
  %lt = icmp ult i64 %pfp, %min_fp
  %new_min = select i1 %lt, i64 %pfp, i64 %min_fp
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num_perms
  br i1 %more, label %loop, label %done

done:
  ret i64 %new_min
}

; -----------------------------------------------------------------------------
; Helper: @checker_par_sym_insert(...) -> i32 (1=NEW, 0=DUP, -1=FULL)
; Single-pass canonical orbit min + atomic insert + orbit fill. Eliminates the
; 2x orbit recomputation that previously happened in parallel SYMMETRY BFS.
; Stores newly inserted fingerprint count into *ins_cnt_out.
; -----------------------------------------------------------------------------
define internal i32 @checker_par_sym_insert(ptr %scratch_arena, ptr %fpset, ptr %st, i64 %fp0, ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms, ptr %ins_cnt_out) {
entry:
  store i64 0, ptr %ins_cnt_out, align 8
  %has_sf_ptr = icmp ne ptr %sym_factor, null
  br i1 %has_sf_ptr, label %chk_sf_valid, label %loop_init

chk_sf_valid:
  %p_sfv = getelementptr inbounds %SymFactor, ptr %sym_factor, i32 0, i32 0
  %sfv = load i32, ptr %p_sfv, align 4
  %use_sf = icmp eq i32 %sfv, 1
  br i1 %use_sf, label %run_factored, label %loop_init

run_factored:
  store i64 %fp0, ptr %ins_cnt_out, align 8
  %frc = call i32 @checker_factored_orbit(ptr %scratch_arena, ptr %fpset, ptr %st, ptr %sym_factor, i32 1, i32 2, ptr %ins_cnt_out)
  ret i32 %frc

loop_init:
  %p_used = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_used = load i64, ptr %p_used, align 8
  %obytes = shl i64 %num_perms, 3
  %orb_buf = call ptr @arena_alloc(ptr %scratch_arena, i64 %obytes)
  %has_luts = icmp ne ptr %luts_arr, null
  %is_mo    = icmp ne i32 %model_only, 0
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %i_next, %cont ]
  %min_fp = phi i64 [ %fp0, %loop_init ], [ %new_min, %cont ]
  br i1 %has_luts, label %use_lut, label %use_perm

use_lut:
  %l_slot = getelementptr inbounds ptr, ptr %luts_arr, i64 %i
  %lut = load ptr, ptr %l_slot, align 8
  br i1 %is_mo, label %use_lut_mo, label %use_lut_gen

use_lut_mo:
  %pfp_mo = call i64 @state_fp_permuted_models(ptr %st, ptr %lut, i32 %lut_len)
  br label %cont

use_lut_gen:
  %pfp_l = call i64 @state_fp_permuted(ptr %st, ptr %lut, i32 %lut_len)
  br label %cont

use_perm:
  %p_slot = getelementptr inbounds ptr, ptr %perms_arr, i64 %i
  %perm = load ptr, ptr %p_slot, align 8
  %pfp_g = call i64 @state_permute_fp(ptr %scratch_arena, ptr %st, ptr %perm)
  br label %cont

cont:
  %pfp = phi i64 [ %pfp_mo, %use_lut_mo ], [ %pfp_l, %use_lut_gen ], [ %pfp_g, %use_perm ]
  %os = getelementptr inbounds i64, ptr %orb_buf, i64 %i
  store i64 %pfp, ptr %os, align 8
  %lt = icmp ult i64 %pfp, %min_fp
  %new_min = select i1 %lt, i64 %pfp, i64 %min_fp
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num_perms
  br i1 %more, label %loop, label %ins_min

ins_min:
  %rc_m = call i32 @fp_set_insert_atomic_nocnt(ptr %fpset, i64 %new_min)
  %m_full = icmp slt i32 %rc_m, 0
  br i1 %m_full, label %ret_full, label %chk_new

chk_new:
  %is_new = icmp eq i32 %rc_m, 1
  br i1 %is_new, label %fill_orb, label %ret_dup

fill_orb:
  %rc_r = call i32 @fp_set_insert_atomic_nocnt(ptr %fpset, i64 %fp0)
  %r_full = icmp slt i32 %rc_r, 0
  br i1 %r_full, label %ret_full, label %fill_batch

fill_batch:
  %b_cnt = call i64 @fp_set_insert_batch_atomic_nocnt(ptr %fpset, ptr %orb_buf, i64 %num_perms)
  %b_full = icmp slt i64 %b_cnt, 0
  br i1 %b_full, label %ret_full, label %ret_new

ret_new:
  %r64 = sext i32 %rc_r to i64
  %t1 = add i64 1, %r64
  %tot = add i64 %t1, %b_cnt
  store i64 %tot, ptr %ins_cnt_out, align 8
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 1

ret_dup:
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 0

ret_full:
  store i64 %saved_used, ptr %p_used, align 8
  ret i32 -1
}

; -----------------------------------------------------------------------------
; Helper: @checker_par_shutdown_workers(...)
; Shuts down and reaps persistent worker processes and resets pool state so
; the parent can safely grow MAP_SHARED tables (e.g. shared_fpset) and re-fork.
; -----------------------------------------------------------------------------
define internal void @checker_par_shutdown_workers(
    ptr %pc, ptr %pids_arr, ptr %cur_gen_p, ptr %workers_forked_p, ptr %actual_spawned_p, i32 %workers) {
entry:
  %wf = load i32, ptr %workers_forked_p, align 4
  %has_wf = icmp ne i32 %wf, 0
  br i1 %has_wf, label %do_sd, label %done

do_sd:
  %sd_flag = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 13
  %sd_lgen = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 8
  store atomic i32 1, ptr %sd_flag release, align 4
  %sd_g0 = load i32, ptr %cur_gen_p, align 4
  %sd_g1 = add i32 %sd_g0, 1
  store atomic i32 %sd_g1, ptr %sd_lgen release, align 4
  %sd_wake = call i32 @sys_ulock_wake_all(ptr %sd_lgen)
  %reap_n32 = sub i32 %workers, 1
  %reap_n = sext i32 %reap_n32 to i64
  %has_r = icmp sgt i64 %reap_n, 0
  br i1 %has_r, label %reap_loop, label %reset_pool

reap_loop:
  %rwj = phi i64 [ 0, %do_sd ], [ %rwj_next, %reap_cont ]
  %rwp_slot = getelementptr inbounds i32, ptr %pids_arr, i64 %rwj
  %rwpid = load i32, ptr %rwp_slot, align 4
  %rvalid = icmp sgt i32 %rwpid, 0
  br i1 %rvalid, label %do_reap, label %reap_cont

do_reap:
  %rwrc = call i32 @sys_wait4(i32 %rwpid, ptr null)
  store i32 0, ptr %rwp_slot, align 4
  br label %reap_cont

reap_cont:
  %rwj_next = add i64 %rwj, 1
  %reap_more = icmp slt i64 %rwj_next, %reap_n
  br i1 %reap_more, label %reap_loop, label %reset_pool

reset_pool:
  store atomic i32 0, ptr %sd_flag release, align 4
  store atomic i32 0, ptr %sd_lgen release, align 4
  store i32 0, ptr %cur_gen_p, align 4
  store i32 0, ptr %workers_forked_p, align 4
  store i32 0, ptr %actual_spawned_p, align 4
  br label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_par_claim_slab(ptr %ctrl, ptr %par_pool, ptr %out_arena) -> i32
; Claims a 4 MB MAP_SHARED slab from ctrl->pool_used into out_arena.
; Returns 0 on success, -1 on OOM.
; -----------------------------------------------------------------------------
define internal i32 @checker_par_claim_slab(ptr %ctrl, ptr %par_pool, ptr %out_arena) {
entry:
  %p_pool_used = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 7
  %off = atomicrmw add ptr %p_pool_used, i64 4194304 monotonic, align 8
  %end = add i64 %off, 4194304
  %rec = load i32, ptr @g_can_pp_rec, align 4
  %is_rec = icmp ne i32 %rec, 0
  %in_h0 = icmp slt i64 %off, 34359738368
  %use_h0_lim = and i1 %is_rec, %in_h0
  %lim = select i1 %use_h0_lim, i64 34359738368, i64 68719476736
  %oom = icmp sgt i64 %end, %lim
  br i1 %oom, label %fail, label %ok

ok:
  %base = getelementptr inbounds i8, ptr %par_pool, i64 %off
  %p0 = getelementptr inbounds %Arena, ptr %out_arena, i32 0, i32 0
  %p1 = getelementptr inbounds %Arena, ptr %out_arena, i32 0, i32 1
  %p2 = getelementptr inbounds %Arena, ptr %out_arena, i32 0, i32 2
  store ptr %base, ptr %p0, align 8
  store i64 0, ptr %p1, align 8
  store i64 4194304, ptr %p2, align 8
  ret i32 0

fail:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; Callback: @checker_seq_next_cb(ptr %ctx, ptr %nxt_st) -> i32
; Zero-copy streaming successor handler for single-worker (and tiny-level) BFS.
; Returns 0 to continue enumeration, 1 to stop early on violation/error.
; -----------------------------------------------------------------------------
define internal i32 @checker_seq_next_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %p_sc   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 0
  %p_dst  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 1
  %p_mod  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 2
  %p_cfg  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 3
  %p_fp   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 4
  %p_sb   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 5
  %p_pa   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 6
  %p_la   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 7
  %p_sf   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 8
  %p_np   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 9
  %p_head = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 10
  %p_cfp  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 11
  %p_nd64 = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 12
  %p_genp = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 13
  %p_dstp = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 14
  %p_mdp  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 15
  %p_vsym = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 16
  %p_pctl = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 17
  %p_ppol = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 18
  %p_ll   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 19
  %p_mo   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 20
  %p_atom = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 21
  %p_src  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 22
  %p_nt   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 23
  %p_cst  = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 25
  %p_ac   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 26
  %p_view = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 27
  %p_fmap = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 28
  %p_eu   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 29
  %p_ev   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 30
  %p_al   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 31
  %p_ferr = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 32
  %p_hprp = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 33
  %p_dt   = getelementptr inbounds %SeqCbCtx, ptr %ctx, i32 0, i32 35

  %sc     = load ptr, ptr %p_sc, align 8
  %mod    = load ptr, ptr %p_mod, align 8
  %cfg    = load ptr, ptr %p_cfg, align 8
  %genp   = load ptr, ptr %p_genp, align 8
  %cur_st = load ptr, ptr %p_cst, align 8
  %head   = load i64, ptr %p_head, align 8

  ; Count generated successor before CONSTRAINT filtering (exact TLC semantics)
  %sg0 = load i64, ptr %genp, align 8
  %sg1 = add i64 %sg0, 1
  store i64 %sg1, ptr %genp, align 8
  store i64 %sg1, ptr @g_stat_generated, align 8

  %ncs_rc = call i32 @checker_check_constraints(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st)
  %ncs_err = icmp slt i32 %ncs_rc, 0
  br i1 %ncs_err, label %stop_75, label %cs_ok

cs_ok:
  %ncs_pass = icmp eq i32 %ncs_rc, 1
  br i1 %ncs_pass, label %chk_ac, label %excluded_chk

chk_ac:
  %ac_body = load ptr, ptr %p_ac, align 8
  %has_ac = icmp ne ptr %ac_body, null
  br i1 %has_ac, label %do_ac, label %chk_act_props

do_ac:
  %ac_su_p = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  %ac_su = load i64, ptr %ac_su_p, align 8
  %ac_rc = call i32 @eval_action_prop(ptr %sc, ptr %mod, ptr %ac_body, ptr %cur_st, ptr %nxt_st)
  call void @eval_clear_state_cache()
  store i64 %ac_su, ptr %ac_su_p, align 8
  %ac_err = icmp slt i32 %ac_rc, 0
  br i1 %ac_err, label %stop_75, label %ac_chk_pass

ac_chk_pass:
  %ac_pass = icmp eq i32 %ac_rc, 1
  br i1 %ac_pass, label %chk_act_props, label %excluded_chk

excluded_chk:
  ; Check invariants and implied action properties even on CONSTRAINT/ACTION_CONSTRAINT-excluded successors (mch/irontla#3)
  %ex_vsym_p = load ptr, ptr %p_vsym, align 8
  %ex_irc = call i32 @checker_check_invariants(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st, ptr %ex_vsym_p, i32 0)
  %ex_viol = icmp eq i32 %ex_irc, 1
  br i1 %ex_viol, label %ex_inv_viol, label %ex_chk_ierr

ex_chk_ierr:
  %ex_ierr = icmp slt i32 %ex_irc, 0
  br i1 %ex_ierr, label %stop_76, label %excluded_chk_ap

ex_inv_viol:
  %ex_ctf = load i32, ptr @g_continue, align 4
  %ex_cont = icmp ne i32 %ex_ctf, 0
  br i1 %ex_cont, label %ex_cont_viol, label %stop_state_prop

ex_cont_viol:
  %ex_dst = load ptr, ptr %p_dst, align 8
  %ex_sb = load ptr, ptr %p_sb, align 8
  %ex_nd = load i64, ptr %p_nd64, align 8
  %ex_cp = call ptr @state_deep_copy_shared(ptr %ex_dst, ptr %sc, ptr %nxt_st)
  %ex_cp_ok = icmp ne ptr %ex_cp, null
  br i1 %ex_cp_ok, label %ex_cont_print, label %excluded_chk_ap

ex_cont_print:
  %ex_d32 = trunc i64 %ex_nd to i32
  %ex_dp_f = getelementptr inbounds %State, ptr %ex_cp, i32 0, i32 2
  store i32 %ex_d32, ptr %ex_dp_f, align 4
  %ex_pp_f = getelementptr inbounds %State, ptr %ex_cp, i32 0, i32 4
  store i64 %head, ptr %ex_pp_f, align 8
  call i32 @buf_push_ptr(ptr %ex_sb, ptr %ex_cp)
  %ex_vsc = load i32, ptr %ex_vsym_p, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %ex_vsc)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %ex_al_c = load ptr, ptr %p_al, align 8
  %ex_sbdp = getelementptr inbounds %Buf, ptr %ex_sb, i32 0, i32 0
  %ex_sblp = getelementptr inbounds %Buf, ptr %ex_sb, i32 0, i32 1
  %ex_sbd = load ptr, ptr %ex_sbdp, align 8
  %ex_sbl = load i64, ptr %ex_sblp, align 8
  %ex_sbc = ashr i64 %ex_sbl, 3
  %ex_idx = sub i64 %ex_sbc, 1
  call void @checker_print_trace(ptr %sc, ptr %mod, ptr %ex_al_c, ptr %ex_sbd, i64 %ex_idx)
  %ex_sbl_pop = sub i64 %ex_sbl, 8
  store i64 %ex_sbl_pop, ptr %ex_sblp, align 8
  %ex_ferrp = load ptr, ptr %p_ferr, align 8
  %ex_ferr0 = load i32, ptr %ex_ferrp, align 4
  %ex_nofe = icmp eq i32 %ex_ferr0, 0
  %ex_ferr1 = select i1 %ex_nofe, i32 12, i32 %ex_ferr0
  store i32 %ex_ferr1, ptr %ex_ferrp, align 4
  br label %excluded_chk_ap

excluded_chk_ap:
  %ex_hprp = load i32, ptr %p_hprp, align 4
  %ex_do_ap = icmp ne i32 %ex_hprp, 0
  br i1 %ex_do_ap, label %ex_act_props, label %cont_ok

ex_act_props:
  %ex_aprc = call i32 @checker_check_action_props(ptr %sc, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_st, ptr %ex_vsym_p)
  %ex_apv = icmp eq i32 %ex_aprc, 1
  br i1 %ex_apv, label %stop_act_prop, label %ex_ap_chk2

ex_ap_chk2:
  %ex_api = icmp eq i32 %ex_aprc, 2
  br i1 %ex_api, label %stop_state_prop, label %ex_ap_chk3

ex_ap_chk3:
  %ex_ape = icmp slt i32 %ex_aprc, 0
  br i1 %ex_ape, label %stop_75, label %cont_ok

chk_act_props:
  br label %chk_fp

chk_fp:
  %view_body = load ptr, ptr %p_view, align 8
  %has_view = icmp ne ptr %view_body, null
  br i1 %has_view, label %fp_view, label %chk_fp_sym

fp_view:
  %old_lvl_v = load i64, ptr @g_stat_level, align 8
  %nxt_lvl_v = load i64, ptr %p_nd64, align 8
  store i64 %nxt_lvl_v, ptr @g_stat_level, align 8
  %nfp_v = call i64 @checker_eval_view_fp(ptr %sc, ptr %mod, ptr %view_body, ptr %nxt_st)
  store i64 %old_lvl_v, ptr @g_stat_level, align 8
  br label %fp_ready

chk_fp_sym:
  %sf = load ptr, ptr %p_sf, align 8
  %sf_v_p = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 0
  %sf_v = load i32, ptr %sf_v_p, align 4
  %is_canon = icmp eq i32 %sf_v, 2
  br i1 %is_canon, label %fp_canon, label %fp_raw

fp_canon:
  %nfp_c = call i64 @checker_canon_relabel_fp(ptr %sc, ptr %nxt_st, ptr %sf)
  br label %fp_ready

fp_raw:
  %p_nfp_r = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 3
  %nfp_r = load i64, ptr %p_nfp_r, align 8
  br label %fp_ready

fp_ready:
  %nfp = phi i64 [ %nfp_v, %fp_view ], [ %nfp_c, %fp_canon ], [ %nfp_r, %fp_raw ]
  %is_canon_f = phi i1 [ true, %fp_view ], [ true, %fp_canon ], [ false, %fp_raw ]
  %fmap = load ptr, ptr %p_fmap, align 8
  %rec_g = icmp ne ptr %fmap, null
  %cfp = load i64, ptr %p_cfp, align 8
  %is_self = icmp eq i64 %nfp, %cfp
  br i1 %is_self, label %on_self_loop, label %do_ins

on_self_loop:
  br i1 %rec_g, label %rec_self_edge, label %bfs_chk_ap_seen

rec_self_edge:
  %eu_s = load ptr, ptr %p_eu, align 8
  %ev_s = load ptr, ptr %p_ev, align 8
  call i32 @buf_push_u32(ptr %eu_s, i64 %head)
  call i32 @buf_push_u32(ptr %ev_s, i64 %head)
  br label %bfs_chk_ap_seen

do_ins:
  %fpset = load ptr, ptr %p_fp, align 8
  %use_atom = load i32, ptr %p_atom, align 4
  %is_atom = icmp ne i32 %use_atom, 0
  br i1 %is_atom, label %ins_a, label %ins_s

ins_a:
  %ra = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %nfp)
  br label %ins_chk

ins_s:
  %rs = call i32 @fp_set_insert(ptr %fpset, i64 %nfp)
  br label %ins_chk

ins_chk:
  %nins = phi i32 [ %ra, %ins_a ], [ %rs, %ins_s ]
  %nins_oom = icmp slt i32 %nins, 0
  br i1 %nins_oom, label %stop_152, label %chk_new

chk_new:
  %is_new = icmp eq i32 %nins, 1
  br i1 %is_new, label %on_new, label %on_dup

on_dup:
  br i1 %rec_g, label %rec_dup_edge, label %bfs_chk_ap_seen

rec_dup_edge:
  %dup_idx = call i64 @fpidx_get(ptr %fmap, i64 %nfp)
  %dup_ok = icmp sge i64 %dup_idx, 0
  br i1 %dup_ok, label %do_rec_dup, label %bfs_chk_ap_seen

do_rec_dup:
  %eu_d = load ptr, ptr %p_eu, align 8
  %ev_d = load ptr, ptr %p_ev, align 8
  call i32 @buf_push_u32(ptr %eu_d, i64 %head)
  call i32 @buf_push_u32(ptr %ev_d, i64 %dup_idx)
  br label %bfs_chk_ap_seen

on_new:
  ; Only expand orbit if NOT canonical relabeling / VIEW mode
  br i1 %is_canon_f, label %prep_copy, label %do_orbit

do_orbit:
  %sf_o = load ptr, ptr %p_sf, align 8
  %pa = load ptr, ptr %p_pa, align 8
  %la = load ptr, ptr %p_la, align 8
  %ll = load i32, ptr %p_ll, align 4
  %mo = load i32, ptr %p_mo, align 4
  %np = load i64, ptr %p_np, align 8
  %orb_rc = call i32 @checker_insert_orbit(ptr %sc, ptr %fpset, ptr %nxt_st, ptr %pa, ptr %la, i32 %ll, i32 %mo, ptr %sf_o, i64 %np, i32 %use_atom)
  %orb_oom = icmp slt i32 %orb_rc, 0
  br i1 %orb_oom, label %stop_152, label %prep_copy

prep_copy:
  %dst_arena = load ptr, ptr %p_dst, align 8
  br i1 %is_atom, label %chk_slab, label %do_copy

chk_slab:
  %du_p = getelementptr inbounds %Arena, ptr %dst_arena, i32 0, i32 1
  %du = load i64, ptr %du_p, align 8
  %d_full = icmp sgt i64 %du, 3670016
  br i1 %d_full, label %refill_slab, label %do_copy

refill_slab:
  %pctl = load ptr, ptr %p_pctl, align 8
  %ppol = load ptr, ptr %p_ppol, align 8
  %sl_rc = call i32 @checker_par_claim_slab(ptr %pctl, ptr %ppol, ptr %dst_arena)
  %sl_oom = icmp slt i32 %sl_rc, 0
  br i1 %sl_oom, label %stop_152, label %do_copy

do_copy:
  %no_tr = load i32, ptr %p_nt, align 4
  %is_nt = icmp ne i32 %no_tr, 0
  br i1 %is_nt, label %copy_full, label %copy_shared

copy_full:
  %np_f = call ptr @state_deep_copy(ptr %dst_arena, ptr %nxt_st)
  br label %copy_done

copy_shared:
  %np_s = call ptr @state_deep_copy_shared(ptr %dst_arena, ptr %sc, ptr %nxt_st)
  br label %copy_done

copy_done:
  %nxt_perm = phi ptr [ %np_f, %copy_full ], [ %np_s, %copy_shared ]
  %np_null = icmp eq ptr %nxt_perm, null
  br i1 %np_null, label %stop_152, label %store_state

store_state:
  %nd64 = load i64, ptr %p_nd64, align 8
  %nd32 = trunc i64 %nd64 to i32
  %p_nfp = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 3
  store i64 %nfp, ptr %p_nfp, align 8
  %p_nd  = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 2
  store i32 %nd32, ptr %p_nd, align 4
  %p_npf = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 4
  store i64 %head, ptr %p_npf, align 8

  %sb = load ptr, ptr %p_sb, align 8
  %prc = call i32 @buf_push_ptr(ptr %sb, ptr %nxt_perm)
  %perr = icmp slt i32 %prc, 0
  br i1 %perr, label %stop_152, label %upd_stats

upd_stats:
  %dstp = load ptr, ptr %p_dstp, align 8
  %sd0 = load i64, ptr %dstp, align 8
  %sd1 = add i64 %sd0, 1
  store i64 %sd1, ptr %dstp, align 8
  store i64 %sd1, ptr @g_stat_distinct, align 8

  %mdp = load ptr, ptr %p_mdp, align 8
  %md0 = load i64, ptr %mdp, align 8
  %md_gt = icmp sgt i64 %nd64, %md0
  %md1 = select i1 %md_gt, i64 %nd64, i64 %md0
  store i64 %md1, ptr %mdp, align 8
  store i64 %md1, ptr @g_stat_diameter, align 8
  %dt_cb = load ptr, ptr %p_dt, align 8
  %has_dt_cb = icmp ne ptr %dt_cb, null
  br i1 %has_dt_cb, label %rec_dt_cb, label %after_dt_cb

rec_dt_cb:
  call void @disktrace_append(ptr %dt_cb, i64 %nfp, i64 %head, i64 %nd64, i64 0, i64 0)
  br label %after_dt_cb

after_dt_cb:
  br i1 %rec_g, label %rec_new_edge, label %chk_invs

rec_new_edge:
  call void @fpidx_put(ptr %fmap, i64 %nfp, i64 %sd0)
  %eu_n = load ptr, ptr %p_eu, align 8
  %ev_n = load ptr, ptr %p_ev, align 8
  call i32 @buf_push_u32(ptr %eu_n, i64 %head)
  call i32 @buf_push_u32(ptr %ev_n, i64 %sd0)
  br label %chk_invs

chk_invs:
  %vsym_p = load ptr, ptr %p_vsym, align 8
  %inv_rc = call i32 @checker_check_invariants(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_perm, ptr %vsym_p, i32 0)
  %inv_viol = icmp eq i32 %inv_rc, 1
  br i1 %inv_viol, label %on_inv_viol, label %chk_inv_err

on_inv_viol:
  %ct_f = load i32, ptr @g_continue, align 4
  %do_cont = icmp ne i32 %ct_f, 0
  br i1 %do_cont, label %cont_inv_viol, label %stop_12

cont_inv_viol:
  %vs_c = load i32, ptr %vsym_p, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vs_c)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %al_c = load ptr, ptr %p_al, align 8
  %sb_dp_c = getelementptr inbounds %Buf, ptr %sb, i32 0, i32 0
  %sb_d_c = load ptr, ptr %sb_dp_c, align 8
  call void @checker_print_trace(ptr %sc, ptr %mod, ptr %al_c, ptr %sb_d_c, i64 %sd0)
  %ferr_p = load ptr, ptr %p_ferr, align 8
  %ferr0 = load i32, ptr %ferr_p, align 4
  %no_fe = icmp eq i32 %ferr0, 0
  %ferr1 = select i1 %no_fe, i32 12, i32 %ferr0
  store i32 %ferr1, ptr %ferr_p, align 4
  br label %cont_ok

chk_inv_err:
  %inv_err = icmp slt i32 %inv_rc, 0
  br i1 %inv_err, label %stop_76, label %bfs_chk_ap_new

bfs_chk_ap_seen:
  %hprp_s = load i32, ptr %p_hprp, align 4
  %do_ap_s = icmp ne i32 %hprp_s, 0
  br i1 %do_ap_s, label %bfs_do_ap, label %cont_ok

bfs_chk_ap_new:
  %hprp_n = load i32, ptr %p_hprp, align 4
  %do_ap_n = icmp ne i32 %hprp_n, 0
  br i1 %do_ap_n, label %bfs_do_ap, label %cont_ok

bfs_do_ap:
  %vsym_ap = load ptr, ptr %p_vsym, align 8
  %ap_rc = call i32 @checker_check_action_props(ptr %sc, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_st, ptr %vsym_ap)
  %ap_viol = icmp eq i32 %ap_rc, 1
  br i1 %ap_viol, label %stop_act_prop, label %do_ap_chk_inv

do_ap_chk_inv:
  %ap_inv = icmp eq i32 %ap_rc, 2
  br i1 %ap_inv, label %stop_state_prop, label %do_ap_chk_err

do_ap_chk_err:
  %ap_err = icmp slt i32 %ap_rc, 0
  br i1 %ap_err, label %stop_75, label %cont_ok

cont_ok:
  ret i32 0

stop_state_prop:
  %sp_dst = load ptr, ptr %p_dst, align 8
  %sp_sb  = load ptr, ptr %p_sb, align 8
  %sp_dp  = load ptr, ptr %p_dstp, align 8
  %sp_nd  = load i64, ptr %p_nd64, align 8
  %sp_cp  = call ptr @state_deep_copy_shared(ptr %sp_dst, ptr %sc, ptr %nxt_st)
  %sp_cp_ok = icmp ne ptr %sp_cp, null
  br i1 %sp_cp_ok, label %stop_sp_push, label %stop_sp_ret

stop_sp_push:
  %sp_d32 = trunc i64 %sp_nd to i32
  %sp_dp_f = getelementptr inbounds %State, ptr %sp_cp, i32 0, i32 2
  store i32 %sp_d32, ptr %sp_dp_f, align 4
  %sp_pp_f = getelementptr inbounds %State, ptr %sp_cp, i32 0, i32 4
  store i64 %head, ptr %sp_pp_f, align 8
  call i32 @buf_push_ptr(ptr %sp_sb, ptr %sp_cp)
  br label %stop_sp_ret

stop_sp_ret:
  store i32 12, ptr %p_src, align 4
  ret i32 1

stop_act_prop:
  %ap_dst = load ptr, ptr %p_dst, align 8
  %ap_sb  = load ptr, ptr %p_sb, align 8
  %ap_dp  = load ptr, ptr %p_dstp, align 8
  %ap_nd  = load i64, ptr %p_nd64, align 8
  %ap_cp  = call ptr @state_deep_copy_shared(ptr %ap_dst, ptr %sc, ptr %nxt_st)
  %ap_cp_ok = icmp ne ptr %ap_cp, null
  br i1 %ap_cp_ok, label %stop_ap_push, label %stop_ap_ret

stop_ap_push:
  %ap_d32 = trunc i64 %ap_nd to i32
  %ap_dp_f = getelementptr inbounds %State, ptr %ap_cp, i32 0, i32 2
  store i32 %ap_d32, ptr %ap_dp_f, align 4
  %ap_pp_f = getelementptr inbounds %State, ptr %ap_cp, i32 0, i32 4
  store i64 %head, ptr %ap_pp_f, align 8
  call i32 @buf_push_ptr(ptr %ap_sb, ptr %ap_cp)
  br label %stop_ap_ret

stop_ap_ret:
  store i32 112, ptr %p_src, align 4
  ret i32 1

stop_12:
  store i32 12, ptr %p_src, align 4
  ret i32 1

stop_75:
  store i32 75, ptr %p_src, align 4
  ret i32 1

stop_76:
  store i32 76, ptr %p_src, align 4
  ret i32 1

stop_152:
  store i32 152, ptr %p_src, align 4
  ret i32 1
}

; -----------------------------------------------------------------------------
; Callback: @checker_par_next_cb(ptr %ctx, ptr %nxt_st) -> i32
; Zero-copy streaming successor handler for parallel BFS workers.
; -----------------------------------------------------------------------------
define internal i32 @checker_par_next_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %p_sc   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 0
  %p_wa   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 1
  %p_mod  = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 2
  %p_cfg  = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 3
  %p_fp   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 4
  %p_ctrl = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 5
  %p_out  = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 6
  %p_pool = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 7
  %p_pa   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 8
  %p_la   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 9
  %p_sf   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 10
  %p_vsym = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 11
  %p_np   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 12
  %p_gidx = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 13
  %p_cfp  = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 14
  %p_nd64 = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 15
  %p_lgen = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 16
  %p_ll   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 17
  %p_mo   = getelementptr inbounds %ParCbCtx, ptr %ctx, i32 0, i32 18

  %sc   = load ptr, ptr %p_sc, align 8
  %mod  = load ptr, ptr %p_mod, align 8
  %cfg  = load ptr, ptr %p_cfg, align 8
  %ctrl = load ptr, ptr %p_ctrl, align 8

  %lg0 = load i64, ptr %p_lgen, align 8
  %lg1 = add i64 %lg0, 1
  store i64 %lg1, ptr %p_lgen, align 8

  %ncs_rc = call i32 @checker_check_constraints(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st)
  %ncs_err = icmp slt i32 %ncs_rc, 0
  br i1 %ncs_err, label %w_err_75, label %cs_ok

cs_ok:
  %ncs_pass = icmp eq i32 %ncs_rc, 1
  br i1 %ncs_pass, label %dedup, label %par_excl_chk

par_excl_chk:
  %pe_vsym_p = load ptr, ptr %p_vsym, align 8
  %pe_irc = call i32 @checker_check_invariants(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st, ptr %pe_vsym_p, i32 0)
  %pe_viol = icmp eq i32 %pe_irc, 1
  br i1 %pe_viol, label %par_excl_viol, label %par_excl_chk_err

par_excl_chk_err:
  %pe_err = icmp slt i32 %pe_irc, 0
  br i1 %pe_err, label %w_err_76, label %cont_ok

par_excl_viol:
  %pe_ec12 = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %pe_cx = cmpxchg ptr %pe_ec12, i32 0, i32 12 acq_rel monotonic
  %pe_won = extractvalue { i32, i1 } %pe_cx, 1
  br i1 %pe_won, label %par_excl_copy, label %stop_now

par_excl_copy:
  %pe_wa = load ptr, ptr %p_wa, align 8
  %pe_wa_p1 = getelementptr inbounds %Arena, ptr %pe_wa, i32 0, i32 1
  %pe_wa_used = load i64, ptr %pe_wa_p1, align 8
  %pe_need_ref = icmp sgt i64 %pe_wa_used, 3670016
  br i1 %pe_need_ref, label %pe_refill, label %pe_do_copy

pe_refill:
  %pe_pool = load ptr, ptr %p_pool, align 8
  %pe_r_rc = call i32 @checker_par_claim_slab(ptr %ctrl, ptr %pe_pool, ptr %pe_wa)
  %pe_r_oom = icmp slt i32 %pe_r_rc, 0
  br i1 %pe_r_oom, label %w_oom_slab, label %pe_do_copy

pe_do_copy:
  %pe_rec_c = load i32, ptr @g_can_pp_rec, align 4
  %pe_full_c = icmp ne i32 %pe_rec_c, 0
  br i1 %pe_full_c, label %pe_cp_full, label %pe_cp_sh

pe_cp_full:
  %pe_np_f = call ptr @state_deep_copy(ptr %pe_wa, ptr %nxt_st)
  br label %pe_cp_done

pe_cp_sh:
  %pe_np_s = call ptr @state_deep_copy_shared(ptr %pe_wa, ptr %sc, ptr %nxt_st)
  br label %pe_cp_done

pe_cp_done:
  %pe_perm = phi ptr [ %pe_np_f, %pe_cp_full ], [ %pe_np_s, %pe_cp_sh ]
  %pe_null = icmp eq ptr %pe_perm, null
  br i1 %pe_null, label %w_oom_copy, label %pe_store

pe_store:
  %pe_nd64 = load i64, ptr %p_nd64, align 8
  %pe_nd32 = trunc i64 %pe_nd64 to i32
  %pe_gidx = load i64, ptr %p_gidx, align 8
  %pe_p_nd = getelementptr inbounds %State, ptr %pe_perm, i32 0, i32 2
  store i32 %pe_nd32, ptr %pe_p_nd, align 4
  %pe_p_npf = getelementptr inbounds %State, ptr %pe_perm, i32 0, i32 4
  store i64 %pe_gidx, ptr %pe_p_npf, align 8
  %pe_vs = load i32, ptr %pe_vsym_p, align 4
  %pe_esym = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 4
  %pe_est  = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 6
  store i32 %pe_vs, ptr %pe_esym, align 4
  store ptr %pe_perm, ptr %pe_est, align 8
  br label %stop_now

dedup:
  %sf = load ptr, ptr %p_sf, align 8
  %sf_v_p = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 0
  %sf_v = load i32, ptr %sf_v_p, align 4
  %is_canon = icmp eq i32 %sf_v, 2
  %pvb = load ptr, ptr @g_par_view_body, align 8
  %has_pvb = icmp ne ptr %pvb, null
  br i1 %has_pvb, label %fp_view_par, label %fp_no_view_par

fp_view_par:
  %np_vp = load i64, ptr %p_np, align 8
  %vp_hs = icmp sgt i64 %np_vp, 0
  %vp_nc = xor i1 %is_canon, true
  %vp_orb = and i1 %vp_hs, %vp_nc
  br i1 %vp_orb, label %fp_view_orb_par, label %fp_view_plain_par

fp_view_plain_par:
  %nfp_vp = call i64 @checker_eval_view_fp(ptr %sc, ptr %mod, ptr %pvb, ptr %nxt_st)
  br label %fp_ready

fp_view_orb_par:
  ; Fast O(1) duplicate pre-check on raw VIEW fp, falling back to single-pass canonical orbit insert on miss.
  %vo_pu = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  %vo_su = load i64, ptr %vo_pu, align 8
  %vo_env = alloca %Env, align 8
  call void @checker_init_env(ptr %vo_env, ptr %mod, ptr %nxt_st)
  %vo_vv = call ptr @eval_expr(ptr %sc, ptr %vo_env, ptr %pvb)
  %vo_ok = icmp ne ptr %vo_vv, null
  br i1 %vo_ok, label %vo_chk, label %vo_fb

vo_fb:
  call void @eval_clear_state_cache()
  store i64 %vo_su, ptr %vo_pu, align 8
  br label %fp_raw

vo_chk:
  %vo_sl = alloca ptr, align 8
  store ptr %vo_vv, ptr %vo_sl, align 8
  %vo_st = alloca %State, align 8
  %vo_s0 = getelementptr inbounds %State, ptr %vo_st, i32 0, i32 0
  store ptr %vo_sl, ptr %vo_s0, align 8
  %vo_s1 = getelementptr inbounds %State, ptr %vo_st, i32 0, i32 1
  store i32 1, ptr %vo_s1, align 4
  %vo_s2 = getelementptr inbounds %State, ptr %vo_st, i32 0, i32 2
  store i32 0, ptr %vo_s2, align 4
  %vo_s3 = getelementptr inbounds %State, ptr %vo_st, i32 0, i32 3
  store i64 0, ptr %vo_s3, align 8
  %vo_s4 = getelementptr inbounds %State, ptr %vo_st, i32 0, i32 4
  store i64 -1, ptr %vo_s4, align 8
  %vo_fp0 = call i64 @state_fp(ptr %vo_st)
  %vo_fp = load ptr, ptr %p_fp, align 8
  %vo_seen = call i32 @fp_set_contains_atomic(ptr %vo_fp, i64 %vo_fp0)
  %vo_dup = icmp eq i32 %vo_seen, 1
  br i1 %vo_dup, label %vo_ret_dup, label %vo_ins

vo_ins:
  %vo_pa = load ptr, ptr %p_pa, align 8
  %vo_la = load ptr, ptr %p_la, align 8
  %vo_ll = load i32, ptr %p_ll, align 4
  %vo_mo = load i32, ptr %p_mo, align 4
  %vo_cp = alloca i64, align 8
  %vo_rc = call i32 @checker_par_sym_insert(ptr %sc, ptr %vo_fp, ptr %vo_st, i64 %vo_fp0, ptr %vo_pa, ptr %vo_la, i32 %vo_ll, i32 %vo_mo, ptr %sf, i64 %np_vp, ptr %vo_cp)
  %vo_add = load i64, ptr %vo_cp, align 8
  call void @eval_clear_state_cache()
  store i64 %vo_su, ptr %vo_pu, align 8
  %vo_oom = icmp slt i32 %vo_rc, 0
  br i1 %vo_oom, label %w_fp_full, label %vo_chk_new

vo_chk_new:
  %vo_new = icmp eq i32 %vo_rc, 1
  br i1 %vo_new, label %vo_acc, label %cont_ok

vo_acc:
  %vo_a0 = load i64, ptr @g_par_fp_ins_acc, align 8
  %vo_a1 = add i64 %vo_a0, %vo_add
  store i64 %vo_a1, ptr @g_par_fp_ins_acc, align 8
  br label %copy_state

vo_ret_dup:
  call void @eval_clear_state_cache()
  store i64 %vo_su, ptr %vo_pu, align 8
  br label %cont_ok

fp_no_view_par:
  br i1 %is_canon, label %fp_canon, label %fp_raw

fp_canon:
  %nfp_c = call i64 @checker_canon_relabel_fp(ptr %sc, ptr %nxt_st, ptr %sf)
  br label %fp_ready

fp_raw:
  %p_nfp_r = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 3
  %nfp_r = load i64, ptr %p_nfp_r, align 8
  br label %fp_ready

fp_ready:
  %nfp = phi i64 [ %nfp_vp, %fp_view_plain_par ], [ %nfp_c, %fp_canon ], [ %nfp_r, %fp_raw ]
  %cfp = load i64, ptr %p_cfp, align 8
  %is_self = icmp eq i64 %nfp, %cfp
  br i1 %is_self, label %cont_ok, label %chk_contains

chk_contains:
  %fpset = load ptr, ptr %p_fp, align 8
  %seen = call i32 @fp_set_contains_atomic(ptr %fpset, i64 %nfp)
  %is_dup = icmp eq i32 %seen, 1
  br i1 %is_dup, label %cont_ok, label %try_ins

try_ins:
  %np = load i64, ptr %p_np, align 8
  %has_sym = icmp sgt i64 %np, 0
  ; Skip raw-state orbit insertion when canonical relabeling OR VIEW is active
  ; (checker_eval_view_fp already computes the canonical SYMMETRY-reduced VIEW fingerprint).
  %skip_orbit = or i1 %is_canon, %has_pvb
  %not_canon = xor i1 %skip_orbit, true
  %use_orbit = and i1 %has_sym, %not_canon
  br i1 %use_orbit, label %sym_ins, label %nosym_ins

nosym_ins:
  %ins_ns = call i32 @fp_set_insert_atomic_nocnt(ptr %fpset, i64 %nfp)
  %ins_ns_oom = icmp slt i32 %ins_ns, 0
  br i1 %ins_ns_oom, label %w_fp_full, label %ns_chk

ns_chk:
  %ns_new = icmp eq i32 %ins_ns, 1
  br i1 %ns_new, label %ns_acc_cnt, label %cont_ok

ns_acc_cnt:
  %fpa_n0 = load i64, ptr @g_par_fp_ins_acc, align 8
  %fpa_n1 = add i64 %fpa_n0, 1
  store i64 %fpa_n1, ptr @g_par_fp_ins_acc, align 8
  br label %copy_state

sym_ins:
  %pa = load ptr, ptr %p_pa, align 8
  %la = load ptr, ptr %p_la, align 8
  %ll = load i32, ptr %p_ll, align 4
  %mo = load i32, ptr %p_mo, align 4
  %sym_cnt_p = alloca i64, align 8
  %ins_c = call i32 @checker_par_sym_insert(ptr %sc, ptr %fpset, ptr %nxt_st, i64 %nfp, ptr %pa, ptr %la, i32 %ll, i32 %mo, ptr %sf, i64 %np, ptr %sym_cnt_p)
  %ins_c_oom = icmp slt i32 %ins_c, 0
  br i1 %ins_c_oom, label %w_fp_full, label %c_chk

c_chk:
  %c_new = icmp eq i32 %ins_c, 1
  br i1 %c_new, label %sym_acc_cnt, label %cont_ok

sym_acc_cnt:
  %sc_add = load i64, ptr %sym_cnt_p, align 8
  %fpa_s0 = load i64, ptr @g_par_fp_ins_acc, align 8
  %fpa_s1 = add i64 %fpa_s0, %sc_add
  store i64 %fpa_s1, ptr @g_par_fp_ins_acc, align 8
  br label %copy_state

copy_state:
  %nfp_cs = phi i64 [ %nfp, %ns_acc_cnt ], [ %nfp, %sym_acc_cnt ], [ %vo_fp0, %vo_acc ]
  %wa = load ptr, ptr %p_wa, align 8
  %wa_p1 = getelementptr inbounds %Arena, ptr %wa, i32 0, i32 1
  %wa_used = load i64, ptr %wa_p1, align 8
  %need_refill = icmp sgt i64 %wa_used, 3670016
  br i1 %need_refill, label %refill_slab, label %do_copy

refill_slab:
  %ppool = load ptr, ptr %p_pool, align 8
  %r_rc = call i32 @checker_par_claim_slab(ptr %ctrl, ptr %ppool, ptr %wa)
  %r_oom = icmp slt i32 %r_rc, 0
  br i1 %r_oom, label %w_oom_slab, label %do_copy

do_copy:
  %par_rec_c = load i32, ptr @g_can_pp_rec, align 4
  %par_full_c = icmp ne i32 %par_rec_c, 0
  br i1 %par_full_c, label %par_cp_full, label %par_cp_shared
par_cp_full:
  %np_pf = call ptr @state_deep_copy(ptr %wa, ptr %nxt_st)
  br label %par_cp_done
par_cp_shared:
  %np_ps = call ptr @state_deep_copy_shared(ptr %wa, ptr %sc, ptr %nxt_st)
  br label %par_cp_done
par_cp_done:
  %nxt_perm = phi ptr [ %np_pf, %par_cp_full ], [ %np_ps, %par_cp_shared ]
  %np_null = icmp eq ptr %nxt_perm, null
  br i1 %np_null, label %w_oom_copy, label %store_perm

store_perm:
  %nd64 = load i64, ptr %p_nd64, align 8
  %nd32 = trunc i64 %nd64 to i32
  %gidx = load i64, ptr %p_gidx, align 8
  %p_nfp = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 3
  store i64 %nfp_cs, ptr %p_nfp, align 8
  %p_nd  = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 2
  store i32 %nd32, ptr %p_nd, align 4
  %p_npf = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 4
  store i64 %gidx, ptr %p_npf, align 8

  %lcnt = load i64, ptr @g_par_out_cnt, align 8
  %lslot = getelementptr inbounds [256 x ptr], ptr @g_par_out_buf, i64 0, i64 %lcnt
  store ptr %nxt_perm, ptr %lslot, align 8
  %lcnt1 = add i64 %lcnt, 1
  store i64 %lcnt1, ptr @g_par_out_cnt, align 8
  %need_fl = icmp sge i64 %lcnt1, 256
  br i1 %need_fl, label %do_par_fl, label %store_out

do_par_fl:
  %out_states_fl = load ptr, ptr %p_out, align 8
  %fl_rc = call i32 @checker_par_flush_out(ptr %ctrl, ptr %out_states_fl)
  %fl_oom = icmp slt i32 %fl_rc, 0
  br i1 %fl_oom, label %w_oom_out, label %store_out

store_out:

  %vsym_p = load ptr, ptr %p_vsym, align 8
  %ninv_rc = call i32 @checker_check_invariants(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_perm, ptr %vsym_p, i32 0)
  %ninv_viol = icmp eq i32 %ninv_rc, 1
  br i1 %ninv_viol, label %w_inv_viol, label %chk_inv_err

chk_inv_err:
  %ninv_err = icmp slt i32 %ninv_rc, 0
  br i1 %ninv_err, label %w_err_76, label %cont_ok

w_inv_viol:
  %p_ec12 = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %iv_cx = cmpxchg ptr %p_ec12, i32 0, i32 12 acq_rel monotonic
  %iv_won = extractvalue { i32, i1 } %iv_cx, 1
  br i1 %iv_won, label %w_iv_store, label %stop_now

w_iv_store:
  %vs = load i32, ptr %vsym_p, align 4
  %p_esym = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 4
  %p_est  = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 6
  store i32 %vs, ptr %p_esym, align 4
  store ptr %nxt_perm, ptr %p_est, align 8
  br label %stop_now

w_err_75:
  %p_ec75 = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %e75 = cmpxchg ptr %p_ec75, i32 0, i32 75 acq_rel monotonic
  br label %stop_now

w_err_76:
  %p_ec76 = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %e76 = cmpxchg ptr %p_ec76, i32 0, i32 76 acq_rel monotonic
  br label %stop_now

w_fp_full:
  %p_fpf_cb = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 14
  store atomic i32 1, ptr %p_fpf_cb release, align 4
  br label %stop_now

w_oom_slab:
  %p_ecoom_s = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %eoom_s = cmpxchg ptr %p_ecoom_s, i32 0, i32 152 acq_rel monotonic
  %eoom_sw = extractvalue { i32, i1 } %eoom_s, 1
  br i1 %eoom_sw, label %w_oom_slab_msg, label %stop_now
w_oom_slab_msg:
  call void @io_write_cstr(i32 2, ptr @.str_oom_slab)
  call void @io_flush_all()
  br label %stop_now

w_oom_copy:
  %p_ecoom_c = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %eoom_c = cmpxchg ptr %p_ecoom_c, i32 0, i32 152 acq_rel monotonic
  %eoom_cw = extractvalue { i32, i1 } %eoom_c, 1
  br i1 %eoom_cw, label %w_oom_copy_msg, label %stop_now
w_oom_copy_msg:
  call void @io_write_cstr(i32 2, ptr @.str_oom_copy)
  call void @io_flush_all()
  br label %stop_now

w_oom_out:
  %p_ecoom_o = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %eoom_o = cmpxchg ptr %p_ecoom_o, i32 0, i32 152 acq_rel monotonic
  %eoom_ow = extractvalue { i32, i1 } %eoom_o, 1
  br i1 %eoom_ow, label %w_oom_out_msg, label %stop_now
w_oom_out_msg:
  call void @io_write_cstr(i32 2, ptr @.str_oom_out)
  call void @io_flush_all()
  br label %stop_now

cont_ok:
  ret i32 0

stop_now:
  ret i32 1
}

; -----------------------------------------------------------------------------
; Helper: @checker_par_do_level(...)
; Expands one parallel BFS level using @eval_next_cb streaming callback and
; guided self-scheduling with dynamic W_eff (ctrl->active_workers).
; -----------------------------------------------------------------------------
define internal void @checker_par_do_level(
    ptr %mod, ptr %cfg, ptr %next_node,
    ptr %fpset, ptr %front_states,
    ptr %ctrl, ptr %out_states, ptr %par_pool,
    ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms,
    ptr %scratch_arena, ptr %w_out_arena) {
entry:
  %cb_ctx       = alloca %ParCbCtx, align 8
  %violated_sym = alloca i32, align 4
  %batch_cur_p  = alloca i64, align 8
  %batch_end_p  = alloca i64, align 8
  store i32 0, ptr %violated_sym, align 4
  ; If ping-pong par_pool recycling is active, force worker to claim a fresh slab in the active half
  %pp_rec_w = load i32, ptr @g_can_pp_rec, align 4
  %do_w_rst = icmp ne i32 %pp_rec_w, 0
  br i1 %do_w_rst, label %w_rst_slab, label %w_rst_done
w_rst_slab:
  %p_wa_u = getelementptr inbounds %Arena, ptr %w_out_arena, i32 0, i32 1
  store i64 4194304, ptr %p_wa_u, align 8
  br label %w_rst_done
w_rst_done:

  %p_next_idx   = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 0
  %p_gen_count  = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 1
  %p_err_code   = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %p_fp_full    = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 14
  %p_err_pidx   = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 5
  %p_act_w      = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 9
  %p_front_len  = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 11
  %p_front_base = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 12

  %front_len  = load i64, ptr %p_front_len, align 8
  %front_base = load i64, ptr %p_front_base, align 8
  %w_eff32    = load i32, ptr %p_act_w, align 4
  %w_eff64    = sext i32 %w_eff32 to i64
  %gss_denom  = shl i64 %w_eff64, 2 ; 4 * W_eff

  %p_deadlock = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %check_deadlock = load i32, ptr %p_deadlock, align 4
  %p_max_depth_cfg = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %cfg_max_depth = load i64, ptr %p_max_depth_cfg, align 8

  ; Populate invariant fields of %ParCbCtx once per level
  %c0  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 0
  %c1  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 1
  %c2  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 2
  %c3  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 3
  %c4  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 4
  %c5  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 5
  %c6  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 6
  %c7  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 7
  %c8  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 8
  %c9  = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 9
  %c10 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 10
  %c11 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 11
  %c12 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 12
  %c13 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 13
  %c14 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 14
  %c15 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 15
  %c16 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 16
  %c17 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 17
  %c18 = getelementptr inbounds %ParCbCtx, ptr %cb_ctx, i32 0, i32 18
  store ptr %scratch_arena, ptr %c0, align 8
  store ptr %w_out_arena, ptr %c1, align 8
  store ptr %mod, ptr %c2, align 8
  store ptr %cfg, ptr %c3, align 8
  store ptr %fpset, ptr %c4, align 8
  store ptr %ctrl, ptr %c5, align 8
  store ptr %out_states, ptr %c6, align 8
  store ptr %par_pool, ptr %c7, align 8
  store ptr %perms_arr, ptr %c8, align 8
  store ptr %luts_arr, ptr %c9, align 8
  store ptr %sym_factor, ptr %c10, align 8
  store ptr %violated_sym, ptr %c11, align 8
  store i64 %num_perms, ptr %c12, align 8
  store i32 %lut_len, ptr %c17, align 4
  store i32 %model_only, ptr %c18, align 4
  br label %claim_loop

claim_loop:
  %cur_err = load atomic i32, ptr %p_err_code monotonic, align 4
  %cur_fpf = load atomic i32, ptr %p_fp_full monotonic, align 4
  %has_err0 = or i32 %cur_err, %cur_fpf
  %has_err = icmp ne i32 %has_err0, 0
  br i1 %has_err, label %level_done, label %do_claim

do_claim:
  %cur_ni = load atomic i64, ptr %p_next_idx monotonic, align 8
  %ni_done = icmp sge i64 %cur_ni, %front_len
  br i1 %ni_done, label %level_done, label %do_claim_atomic

do_claim_atomic:
  %rem = sub i64 %front_len, %cur_ni
  %b0 = sdiv i64 %rem, %gss_denom
  %b_lt1 = icmp slt i64 %b0, 1
  %b1 = select i1 %b_lt1, i64 1, i64 %b0
  %b_gt64 = icmp sgt i64 %b1, 64
  %batch_sz = select i1 %b_gt64, i64 64, i64 %b1
  %b_start = atomicrmw add ptr %p_next_idx, i64 %batch_sz monotonic, align 8
  %out_of_work = icmp sge i64 %b_start, %front_len
  br i1 %out_of_work, label %level_done, label %init_batch

init_batch:
  %b_end0 = add i64 %b_start, %batch_sz
  %b_over = icmp sgt i64 %b_end0, %front_len
  %b_end  = select i1 %b_over, i64 %front_len, i64 %b_end0
  store i64 %b_start, ptr %batch_cur_p, align 8
  store i64 %b_end, ptr %batch_end_p, align 8
  br label %batch_loop

batch_loop:
  %b_err = load atomic i32, ptr %p_err_code monotonic, align 4
  %b_fpf = load atomic i32, ptr %p_fp_full monotonic, align 4
  %b_err0 = or i32 %b_err, %b_fpf
  %b_has_err = icmp ne i32 %b_err0, 0
  br i1 %b_has_err, label %level_done, label %batch_chk

batch_chk:
  %local_idx = load i64, ptr %batch_cur_p, align 8
  %b_lim = load i64, ptr %batch_end_p, align 8
  %b_more = icmp slt i64 %local_idx, %b_lim
  br i1 %b_more, label %expand_state, label %claim_loop

batch_next:
  %b_cur_n = add i64 %local_idx, 1
  store i64 %b_cur_n, ptr %batch_cur_p, align 8
  br label %batch_loop

expand_state:
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  %pf_idx = add i64 %local_idx, 2
  %pf_ok = icmp slt i64 %pf_idx, %b_lim
  br i1 %pf_ok, label %do_par_pf, label %expand_load

do_par_pf:
  %pf_slot = getelementptr inbounds ptr, ptr %front_states, i64 %pf_idx
  %pf_st = load ptr, ptr %pf_slot, align 8
  call void @llvm.prefetch.p0(ptr %pf_st, i32 0, i32 3, i32 1)
  br label %expand_load

expand_load:
  %global_idx = add i64 %front_base, %local_idx
  %cur_slot = getelementptr inbounds ptr, ptr %front_states, i64 %local_idx
  %cur_st = load ptr, ptr %cur_slot, align 8
  %p_cur_fp_w = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 3
  %cur_fp_w = load i64, ptr %p_cur_fp_w, align 8

  %p_cur_depth = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 2
  %cur_depth32 = load i32, ptr %p_cur_depth, align 4
  %cur_depth = sext i32 %cur_depth32 to i64

  %has_dlim = icmp sgt i64 %cfg_max_depth, 0
  %at_dlim  = icmp sge i64 %cur_depth, %cfg_max_depth
  %skip_d   = and i1 %has_dlim, %at_dlim
  br i1 %skip_d, label %batch_next, label %eval_nxt

eval_nxt:
  %nxt_d64 = add i64 %cur_depth, 1
  store i64 %global_idx, ptr %c13, align 8
  store i64 %cur_fp_w, ptr %c14, align 8
  store i64 %nxt_d64, ptr %c15, align 8
  store i64 0, ptr %c16, align 8

  %n_succ = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %next_node, ptr %cur_st, ptr @checker_par_next_cb, ptr %cb_ctx)
  %lgen = load i64, ptr %c16, align 8
  %has_lg = icmp sgt i64 %lgen, 0
  br i1 %has_lg, label %add_gen, label %chk_ne_rc

add_gen:
  %gacc0 = load i64, ptr @g_par_gen_acc, align 8
  %gacc1 = add i64 %gacc0, %lgen
  store i64 %gacc1, ptr @g_par_gen_acc, align 8
  br label %chk_ne_rc

chk_ne_rc:
  %ne_err = icmp slt i64 %n_succ, 0
  br i1 %ne_err, label %w_err_75, label %chk_deadlock

chk_deadlock:
  %zero_s = icmp eq i64 %n_succ, 0
  br i1 %zero_s, label %chk_dl, label %batch_next

chk_dl:
  %dl_en = icmp ne i32 %check_deadlock, 0
  %dl_fpf = load atomic i32, ptr %p_fp_full acquire, align 4
  %dl_nofpf = icmp eq i32 %dl_fpf, 0
  %dl_go = and i1 %dl_en, %dl_nofpf
  br i1 %dl_go, label %w_deadlock, label %batch_next

w_deadlock:
  %dl_cx = cmpxchg ptr %p_err_code, i32 0, i32 11 acq_rel monotonic
  %dl_won = extractvalue { i32, i1 } %dl_cx, 1
  br i1 %dl_won, label %w_dl_store, label %level_done

w_dl_store:
  store i64 %global_idx, ptr %p_err_pidx, align 8
  br label %level_done

w_err_75:
  %e75 = cmpxchg ptr %p_err_code, i32 0, i32 75 acq_rel monotonic
  br label %level_done

level_done:
  %fl_fin = call i32 @checker_par_flush_out(ptr %ctrl, ptr %out_states)
  %fl_fin_oom = icmp slt i32 %fl_fin, 0
  br i1 %fl_fin_oom, label %level_oom, label %level_flush_gen

level_oom:
  %e152_fl = cmpxchg ptr %p_err_code, i32 0, i32 152 acq_rel monotonic
  br label %level_flush_gen

level_flush_gen:
  %gacc_fin = load i64, ptr @g_par_gen_acc, align 8
  %has_gacc = icmp sgt i64 %gacc_fin, 0
  br i1 %has_gacc, label %level_add_gen, label %level_flush_fp

level_add_gen:
  store i64 0, ptr @g_par_gen_acc, align 8
  %old_gf = atomicrmw add ptr %p_gen_count, i64 %gacc_fin monotonic, align 8
  br label %level_flush_fp

level_flush_fp:
  %fpacc_fin = load i64, ptr @g_par_fp_ins_acc, align 8
  %has_fpacc = icmp sgt i64 %fpacc_fin, 0
  br i1 %has_fpacc, label %level_add_fp, label %level_ret

level_add_fp:
  store i64 0, ptr @g_par_fp_ins_acc, align 8
  %p_fp_cnt_fl = getelementptr inbounds %FpSet, ptr %fpset, i32 0, i32 2
  %old_fpc = atomicrmw add ptr %p_fp_cnt_fl, i64 %fpacc_fin monotonic, align 8
  br label %level_ret

level_ret:
  ret void
}


; -----------------------------------------------------------------------------
; Helper: @checker_par_worker_loop(...)
; Persistent worker main loop with Darwin futex (@sys_ulock_wait) zero-CPU sleep
; and dynamic W_eff gating (worker_id < ctrl->active_workers).
; -----------------------------------------------------------------------------
define internal void @checker_par_worker_loop(
    i32 %worker_id,
    ptr %mod, ptr %cfg, ptr %next_node,
    ptr %fpset, ptr %front_states,
    ptr %ctrl, ptr %out_states, ptr %par_pool,
    ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms,
    ptr %scratch_arena) {
entry:
  %w_out_arena = alloca %Arena, align 8
  %wa_init_p0 = getelementptr inbounds %Arena, ptr %w_out_arena, i32 0, i32 0
  %wa_init_p1 = getelementptr inbounds %Arena, ptr %w_out_arena, i32 0, i32 1
  %wa_init_p2 = getelementptr inbounds %Arena, ptr %w_out_arena, i32 0, i32 2
  store ptr null, ptr %wa_init_p0, align 8
  store i64 0, ptr %wa_init_p1, align 8
  store i64 0, ptr %wa_init_p2, align 8
  br label %loop_init

loop_init:
  %p_level_gen  = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 8
  %p_act_w      = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 9
  %p_done_count = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 10
  %p_shutdown   = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 13
  br label %wait_gen

wait_gen:
  %my_gen = phi i32 [ 0, %loop_init ], [ %cur_gen, %after_level ]
  br label %spin

spin:
  %spins = phi i32 [ 0, %wait_gen ], [ %spins_n, %do_yield ], [ 0, %do_futex ]
  %cur_gen = load atomic i32, ptr %p_level_gen acquire, align 4
  %woke = icmp ne i32 %cur_gen, %my_gen
  br i1 %woke, label %chk_shutdown, label %chk_spin_lim

chk_spin_lim:
  %too_many = icmp sge i32 %spins, 64
  br i1 %too_many, label %do_futex, label %do_yield

do_yield:
  call void @sys_sched_yield()
  %spins_n = add i32 %spins, 1
  br label %spin

do_futex:
  %urc = call i32 @sys_ulock_wait(ptr %p_level_gen, i32 %my_gen)
  br label %spin

chk_shutdown:
  %sd = load atomic i32, ptr %p_shutdown acquire, align 4
  %is_sd = icmp ne i32 %sd, 0
  br i1 %is_sd, label %exit_worker, label %chk_active

chk_active:
  %act_w = load i32, ptr %p_act_w, align 4
  %is_act = icmp slt i32 %worker_id, %act_w
  br i1 %is_act, label %run_level, label %after_level

run_level:
  %wa_base_cur = load ptr, ptr %wa_init_p0, align 8
  %need_init_slab = icmp eq ptr %wa_base_cur, null
  br i1 %need_init_slab, label %claim_init_slab, label %do_run_level

claim_init_slab:
  %slab_rc = call i32 @checker_par_claim_slab(ptr %ctrl, ptr %par_pool, ptr %w_out_arena)
  %slab_err = icmp slt i32 %slab_rc, 0
  br i1 %slab_err, label %level_slab_oom, label %do_run_level

level_slab_oom:
  %p_ec_so = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %cx_so = cmpxchg ptr %p_ec_so, i32 0, i32 152 acq_rel monotonic
  br label %after_level

do_run_level:
  call void @checker_par_do_level(
      ptr %mod, ptr %cfg, ptr %next_node,
      ptr %fpset, ptr %front_states,
      ptr %ctrl, ptr %out_states, ptr %par_pool,
      ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms,
      ptr %scratch_arena, ptr %w_out_arena)
  br label %after_level

after_level:
  %prev_done = atomicrmw add ptr %p_done_count, i64 1 acq_rel, align 8
  br label %wait_gen

exit_worker:
  call void @sys_exit(i32 0)
  unreachable
}

define internal ptr @checker_lookup_op_body(ptr %mod, i32 %sym) {
entry:
  %has = icmp ne i32 %sym, 0
  br i1 %has, label %find, label %ret_null

find:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %ok = icmp ne ptr %op, null
  br i1 %ok, label %load_b, label %ret_null

load_b:
  %bp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %b = load ptr, ptr %bp, align 8
  ret ptr %b

ret_null:
  ret ptr null
}

define internal i1 @checker_mod_extends_tlc(ptr %mod) {
entry:
  %isn = icmp eq ptr %mod, null
  br i1 %isn, label %ret_no, label %chk_ext

chk_ext:
  %s_tlc = call i32 @intern_str(ptr @.s_TLC_chk, i64 3)
  %s_tlce = call i32 @intern_str(ptr @.s_TLCExt_chk, i64 6)
  %p_ne = getelementptr inbounds %Module, ptr %mod, i32 0, i32 4
  %p_es = getelementptr inbounds %Module, ptr %mod, i32 0, i32 7
  %ne = load i32, ptr %p_ne, align 4
  %es = load ptr, ptr %p_es, align 8
  %ne64 = sext i32 %ne to i64
  %has_e = icmp sgt i64 %ne64, 0
  %e_ok = icmp ne ptr %es, null
  %go_e = and i1 %has_e, %e_ok
  br i1 %go_e, label %eloop, label %chk_sub

eloop:
  %ei = phi i64 [ 0, %chk_ext ], [ %ei_n, %enext ]
  %ep = getelementptr inbounds i32, ptr %es, i64 %ei
  %ev = load i32, ptr %ep, align 4
  %m0 = icmp eq i32 %ev, %s_tlc
  %m1 = icmp eq i32 %ev, %s_tlce
  %m01 = or i1 %m0, %m1
  br i1 %m01, label %ret_yes, label %enext

enext:
  %ei_n = add i64 %ei, 1
  %emore = icmp slt i64 %ei_n, %ne64
  br i1 %emore, label %eloop, label %chk_sub

chk_sub:
  %p_ns = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %p_sm = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %ns = load i64, ptr %p_ns, align 8
  %sm = load ptr, ptr %p_sm, align 8
  %has_s = icmp sgt i64 %ns, 0
  %s_ok = icmp ne ptr %sm, null
  %go_s = and i1 %has_s, %s_ok
  br i1 %go_s, label %sloop, label %ret_no

sloop:
  %si = phi i64 [ 0, %chk_sub ], [ %si_n, %snext ]
  %sp = getelementptr inbounds ptr, ptr %sm, i64 %si
  %sub = load ptr, ptr %sp, align 8
  %sr = call i1 @checker_mod_extends_tlc(ptr %sub)
  br i1 %sr, label %ret_yes, label %snext

snext:
  %si_n = add i64 %si, 1
  %smore = icmp slt i64 %si_n, %ns
  br i1 %smore, label %sloop, label %ret_no

ret_yes:
  ret i1 true

ret_no:
  ret i1 false
}

define internal i1 @checker_mod_extends_finitesets(ptr %mod) {
entry:
  %isn = icmp eq ptr %mod, null
  br i1 %isn, label %ret_no, label %chk_def

chk_def:
  %s_isf = call i32 @intern_str(ptr @.s_IsFiniteSet_chk, i64 11)
  %uop = call ptr @module_find_op(ptr %mod, i32 %s_isf)
  %has_uop = icmp ne ptr %uop, null
  br i1 %has_uop, label %ret_yes, label %chk_ext

chk_ext:
  %s_fs  = call i32 @intern_str(ptr @.s_FiniteSets_chk, i64 10)
  %s_fse = call i32 @intern_str(ptr @.s_FiniteSetsExt_c, i64 13)
  %s_bg  = call i32 @intern_str(ptr @.s_Bags_chk, i64 4)
  %s_bge = call i32 @intern_str(ptr @.s_BagsExt_chk, i64 7)
  %s_st  = call i32 @intern_str(ptr @.s_Statistics_chk, i64 10)
  %p_ne = getelementptr inbounds %Module, ptr %mod, i32 0, i32 4
  %p_es = getelementptr inbounds %Module, ptr %mod, i32 0, i32 7
  %ne = load i32, ptr %p_ne, align 4
  %es = load ptr, ptr %p_es, align 8
  %ne64 = sext i32 %ne to i64
  %has_e = icmp sgt i64 %ne64, 0
  %e_ok = icmp ne ptr %es, null
  %go_e = and i1 %has_e, %e_ok
  br i1 %go_e, label %eloop, label %chk_sub

eloop:
  %ei = phi i64 [ 0, %chk_ext ], [ %ei_n, %enext ]
  %ep = getelementptr inbounds i32, ptr %es, i64 %ei
  %ev = load i32, ptr %ep, align 4
  %m0 = icmp eq i32 %ev, %s_fs
  %m1 = icmp eq i32 %ev, %s_fse
  %m2 = icmp eq i32 %ev, %s_bg
  %m3 = icmp eq i32 %ev, %s_bge
  %m4 = icmp eq i32 %ev, %s_st
  %m01 = or i1 %m0, %m1
  %m23 = or i1 %m2, %m3
  %m03 = or i1 %m01, %m23
  %m04 = or i1 %m03, %m4
  br i1 %m04, label %ret_yes, label %enext

enext:
  %ei_n = add i64 %ei, 1
  %emore = icmp slt i64 %ei_n, %ne64
  br i1 %emore, label %eloop, label %chk_sub

chk_sub:
  %p_ns = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %p_sm = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %ns = load i64, ptr %p_ns, align 8
  %sm = load ptr, ptr %p_sm, align 8
  %has_s = icmp sgt i64 %ns, 0
  %s_ok = icmp ne ptr %sm, null
  %go_s = and i1 %has_s, %s_ok
  br i1 %go_s, label %sloop, label %ret_no

sloop:
  %si = phi i64 [ 0, %chk_sub ], [ %si_n, %snext ]
  %sp = getelementptr inbounds ptr, ptr %sm, i64 %si
  %sub = load ptr, ptr %sp, align 8
  %sr = call i1 @checker_mod_extends_finitesets(ptr %sub)
  br i1 %sr, label %ret_yes, label %snext

snext:
  %si_n = add i64 %si, 1
  %smore = icmp slt i64 %si_n, %ns
  br i1 %smore, label %sloop, label %ret_no

ret_yes:
  ret i1 true

ret_no:
  ret i1 false
}

define internal i1 @checker_ast_calls_sym(ptr %node, i32 %sym, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 32
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk

chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_mr = icmp eq i32 %k, 41
  br i1 %is_mr, label %ret_no, label %chk_call

chk_call:
  %is_cl = icmp eq i32 %k, 40
  %is_s = icmp eq i32 %o, %sym
  %hit = and i1 %is_cl, %is_s
  br i1 %hit, label %ret_yes, label %chk_c0

chk_c0:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @checker_ast_calls_sym(ptr %c0, i32 %sym, i32 %d1)
  br i1 %r0, label %ret_yes, label %chk_c1

chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @checker_ast_calls_sym(ptr %c1, i32 %sym, i32 %d1)
  br i1 %r1, label %ret_yes, label %chk_c2

chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_items

do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @checker_ast_calls_sym(ptr %c2, i32 %sym, i32 %d1)
  br i1 %r2, label %ret_yes, label %chk_items

chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_no, label %do_items

do_items:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %it_loop, label %ret_no

it_loop:
  %i = phi i64 [ 0, %do_items ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ri = call i1 @checker_ast_calls_sym(ptr %ch, i32 %sym, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_cont

it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %ret_no

ret_yes:
  ret i1 true

ret_no:
  ret i1 false
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_missing_recursive(ptr %mod) -> i32
; Returns 150 if an operator calls itself without a RECURSIVE declaration, else 0.
; -----------------------------------------------------------------------------
define internal i32 @checker_check_missing_recursive(ptr %mod) {
entry:
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_nops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops = load ptr, ptr %p_ops, align 8
  %nops = load i64, ptr %p_nops, align 8
  %has_ops = icmp sgt i64 %nops, 0
  br i1 %has_ops, label %loop, label %ret_ok

loop:
  %i = phi i64 [ 0, %entry ], [ %in, %next ]
  %sp = getelementptr inbounds ptr, ptr %ops, i64 %i
  %op = load ptr, ptr %sp, align 8
  %onn = icmp ne ptr %op, null
  br i1 %onn, label %chk_op, label %next

chk_op:
  %p_sym = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %sym_ok = icmp sgt i32 %sym, 0
  %p_fl = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %rec_bit = and i32 %fl, 34
  %not_rec = icmp eq i32 %rec_bit, 0
  %p_b = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %b = load ptr, ptr %p_b, align 8
  %b_ok = icmp ne ptr %b, null
  %c1 = and i1 %sym_ok, %not_rec
  %c2 = and i1 %c1, %b_ok
  br i1 %c2, label %chk_func, label %next

chk_func:
  %bk = load i32, ptr %b, align 4
  %not_fdef = icmp ne i32 %bk, 34
  br i1 %not_fdef, label %chk_call, label %next

chk_call:
  %hit = call i1 @checker_ast_calls_sym(ptr %b, i32 %sym, i32 0)
  br i1 %hit, label %err_rec, label %next

err_rec:
  call void @io_write_cstr(i32 2, ptr @.str_err_missing_rec1)
  call void @checker_print_sym(i32 2, i32 %sym)
  call void @io_write_cstr(i32 2, ptr @.str_err_nl)
  call void @io_flush_all()
  ret i32 150

next:
  %in = add i64 %i, 1
  %more = icmp slt i64 %in, %nops
  br i1 %more, label %loop, label %ret_ok

ret_ok:
  ret i32 0
}

; Static SANY AST checks for temporal arithmetic (sany-001) and labels inside EXCEPT (sany-002).
define internal i32 @checker_ast_sany_err(ptr %mod, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 32
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_0, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %o = load i32, ptr %op, align 4
  %is_mr = icmp eq i32 %k, 41
  br i1 %is_mr, label %ret_0, label %chk_ta
chk_ta:
  %is_bin = icmp eq i32 %k, 11
  %ge11 = icmp sge i32 %o, 11
  %le16 = icmp sle i32 %o, 16
  %is_ar = and i1 %ge11, %le16
  %ta_go = and i1 %is_bin, %is_ar
  br i1 %ta_go, label %do_ta, label %chk_tlc_op

chk_tlc_op:
  %is_o26 = icmp eq i32 %o, 26
  %is_o27 = icmp eq i32 %o, 27
  %is_tlc_o = or i1 %is_o26, %is_o27
  %tlc_go = and i1 %is_bin, %is_tlc_o
  br i1 %tlc_go, label %do_tlc_chk, label %chk_exc

do_tlc_chk:
  %has_tlc = call i1 @checker_mod_extends_tlc(ptr %mod)
  br i1 %has_tlc, label %chk_c0, label %err_tlc_op

err_tlc_op:
  call void @io_write_cstr(i32 2, ptr @.str_err_sany_tlc)
  call void @io_flush_all()
  ret i32 150
do_ta:
  %ta_c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ta_c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ta_c0 = load ptr, ptr %ta_c0p, align 8
  %ta_c1 = load ptr, ptr %ta_c1p, align 8
  %ta_h0 = call i1 @checker_has_temporal(ptr %mod, ptr %ta_c0, i32 0)
  %ta_h1 = call i1 @checker_has_temporal(ptr %mod, ptr %ta_c1, i32 0)
  %ta_hit = or i1 %ta_h0, %ta_h1
  br i1 %ta_hit, label %err_ta, label %chk_c0
err_ta:
  call void @io_write_cstr(i32 2, ptr @.str_err_sany_ta)
  call void @io_flush_all()
  ret i32 150
chk_exc:
  %is_exc = icmp eq i32 %k, 37
  br i1 %is_exc, label %do_exc, label %chk_c0
do_exc:
  %ex_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ex_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ex_i = load ptr, ptr %ex_ip, align 8
  %ex_c = load i64, ptr %ex_cp, align 8
  %ex_ok1 = icmp ne ptr %ex_i, null
  %ex_ok2 = icmp sgt i64 %ex_c, 0
  %ex_go = and i1 %ex_ok1, %ex_ok2
  br i1 %ex_go, label %ex_loop, label %chk_c0
ex_loop:
  %ei = phi i64 [ 0, %do_exc ], [ %ei1, %ex_next ]
  %esp = getelementptr inbounds ptr, ptr %ex_i, i64 %ei
  %spec = load ptr, ptr %esp, align 8
  %sp_ok = icmp ne ptr %spec, null
  br i1 %sp_ok, label %ex_chk_val, label %ex_next
ex_chk_val:
  %sp_vp = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 5
  %sp_v = load ptr, ptr %sp_vp, align 8
  %sv_ok = icmp ne ptr %sp_v, null
  br i1 %sv_ok, label %ex_chk_fl, label %ex_next
ex_chk_fl:
  %sv_flp = getelementptr inbounds %AstNode, ptr %sp_v, i32 0, i32 3
  %sv_fl = load i32, ptr %sv_flp, align 4
  %sv_lbl = and i32 %sv_fl, 131072
  %sv_hit = icmp ne i32 %sv_lbl, 0
  br i1 %sv_hit, label %err_le, label %ex_next
err_le:
  call void @io_write_cstr(i32 2, ptr @.str_err_sany_le)
  call void @io_flush_all()
  ret i32 150
ex_next:
  %ei1 = add i64 %ei, 1
  %ex_more = icmp slt i64 %ei1, %ex_c
  br i1 %ex_more, label %ex_loop, label %chk_c0
chk_c0:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i32 @checker_ast_sany_err(ptr %mod, ptr %c0, i32 %d1)
  %r0nz = icmp ne i32 %r0, 0
  br i1 %r0nz, label %ret_r0, label %chk_c1
ret_r0:
  ret i32 %r0
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i32 @checker_ast_sany_err(ptr %mod, ptr %c1, i32 %d1)
  %r1nz = icmp ne i32 %r1, 0
  br i1 %r1nz, label %ret_r1, label %chk_c2
ret_r1:
  ret i32 %r1
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_items
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i32 @checker_ast_sany_err(ptr %mod, ptr %c2, i32 %d1)
  %r2nz = icmp ne i32 %r2, 0
  br i1 %r2nz, label %ret_r2, label %chk_items
ret_r2:
  ret i32 %r2
chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_0, label %do_items
do_items:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %it_loop, label %ret_0
it_loop:
  %ii = phi i64 [ 0, %do_items ], [ %ii1, %it_next ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %ii
  %ch = load ptr, ptr %sl, align 8
  %ri = call i32 @checker_ast_sany_err(ptr %mod, ptr %ch, i32 %d1)
  %rinz = icmp ne i32 %ri, 0
  br i1 %rinz, label %ret_ri, label %it_next
ret_ri:
  ret i32 %ri
it_next:
  %ii1 = add i64 %ii, 1
  %more = icmp slt i64 %ii1, %cnt
  br i1 %more, label %it_loop, label %ret_0
ret_0:
  ret i32 0
}

define internal i32 @checker_ast_has_big_int(ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 64
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_0, label %chk_k
chk_k:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %kp, align 4
  %is_int = icmp eq i32 %k, 1
  br i1 %is_int, label %chk_int, label %chk_c0
chk_int:
  %ivp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %ivp, align 8
  %gt_max = icmp sgt i64 %iv, 2147483647
  %lt_min = icmp slt i64 %iv, -2147483648
  %ovf = or i1 %gt_max, %lt_min
  br i1 %ovf, label %ret_1, label %ret_0
ret_1:
  ret i32 1
chk_c0:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i32 @checker_ast_has_big_int(ptr %c0, i32 %d1)
  %r0nz = icmp ne i32 %r0, 0
  br i1 %r0nz, label %ret_1, label %chk_c1
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i32 @checker_ast_has_big_int(ptr %c1, i32 %d1)
  %r1nz = icmp ne i32 %r1, 0
  br i1 %r1nz, label %ret_1, label %chk_c2
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_items
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i32 @checker_ast_has_big_int(ptr %c2, i32 %d1)
  %r2nz = icmp ne i32 %r2, 0
  br i1 %r2nz, label %ret_1, label %chk_items
chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_0, label %do_items
do_items:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %it_loop, label %ret_0
it_loop:
  %ii = phi i64 [ 0, %do_items ], [ %ii1, %it_next ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %ii
  %ch = load ptr, ptr %sl, align 8
  %ri = call i32 @checker_ast_has_big_int(ptr %ch, i32 %d1)
  %rinz = icmp ne i32 %ri, 0
  br i1 %rinz, label %ret_1, label %it_next
it_next:
  %ii1 = add i64 %ii, 1
  %more = icmp slt i64 %ii1, %cnt
  br i1 %more, label %it_loop, label %ret_0
ret_0:
  ret i32 0
}

define internal i32 @checker_check_int32_literals(ptr %mod) {
entry:
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_nops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops = load ptr, ptr %p_ops, align 8
  %nops = load i64, ptr %p_nops, align 8
  %has_ops = icmp sgt i64 %nops, 0
  br i1 %has_ops, label %loop, label %ret_ok
loop:
  %i = phi i64 [ 0, %entry ], [ %in, %next ]
  %sp = getelementptr inbounds ptr, ptr %ops, i64 %i
  %op = load ptr, ptr %sp, align 8
  %onn = icmp ne ptr %op, null
  br i1 %onn, label %chk_op, label %next
chk_op:
  %p_b = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %b = load ptr, ptr %p_b, align 8
  %rc = call i32 @checker_ast_has_big_int(ptr %b, i32 0)
  %rc_nz = icmp ne i32 %rc, 0
  br i1 %rc_nz, label %err_ovf, label %next
err_ovf:
  call void @io_write_cstr(i32 2, ptr @.str_err_big_int)
  call void @io_flush_all()
  ret i32 75
next:
  %in = add i64 %i, 1
  %more = icmp slt i64 %in, %nops
  br i1 %more, label %loop, label %ret_ok
ret_ok:
  ret i32 0
}

define internal i32 @checker_check_sany_ast(ptr %mod) {
entry:
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_nops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops = load ptr, ptr %p_ops, align 8
  %nops = load i64, ptr %p_nops, align 8
  %has_ops = icmp sgt i64 %nops, 0
  br i1 %has_ops, label %loop, label %ret_ok
loop:
  %i = phi i64 [ 0, %entry ], [ %in, %next ]
  %sp = getelementptr inbounds ptr, ptr %ops, i64 %i
  %op = load ptr, ptr %sp, align 8
  %onn = icmp ne ptr %op, null
  br i1 %onn, label %chk_op, label %next
chk_op:
  %p_b = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %b = load ptr, ptr %p_b, align 8
  %rc = call i32 @checker_ast_sany_err(ptr %mod, ptr %b, i32 0)
  %rc_nz = icmp ne i32 %rc, 0
  br i1 %rc_nz, label %ret_rc, label %next
ret_rc:
  ret i32 %rc
next:
  %in = add i64 %i, 1
  %more = icmp slt i64 %in, %nops
  br i1 %more, label %loop, label %ret_ok
ret_ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Exported: @checker_run_prechecks(ptr %mod) -> i32
; Runs ASSUME / missing RECURSIVE / SANY / int32-literal checks before GPU dispatch.
; -----------------------------------------------------------------------------
define i32 @checker_run_prechecks(ptr %mod) {
entry:
  %sc = alloca %Arena, align 8
  %rc0 = call i32 @arena_init(ptr %sc, i64 67108864)
  %err0 = icmp slt i32 %rc0, 0
  br i1 %err0, label %ret_oom, label %chk_assume

ret_oom:
  ret i32 152

chk_assume:
  %a_rc = call i32 @checker_check_assumes(ptr %sc, ptr %mod)
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %sc)
  %a_fail = icmp ne i32 %a_rc, 0
  br i1 %a_fail, label %ret_err_a, label %chk_mrec

ret_err_a:
  call void @arena_destroy(ptr %sc)
  ret i32 %a_rc

chk_mrec:
  %m_rc = call i32 @checker_check_missing_recursive(ptr %mod)
  %m_fail = icmp ne i32 %m_rc, 0
  br i1 %m_fail, label %ret_err_m, label %chk_sany

ret_err_m:
  call void @arena_destroy(ptr %sc)
  ret i32 %m_rc

chk_sany:
  %s_rc = call i32 @checker_check_sany_ast(ptr %mod)
  %s_fail = icmp ne i32 %s_rc, 0
  br i1 %s_fail, label %ret_err_s, label %chk_i32

ret_err_s:
  call void @arena_destroy(ptr %sc)
  ret i32 %s_rc

chk_i32:
  %i_rc = call i32 @checker_check_int32_literals(ptr %mod)
  call void @arena_destroy(ptr %sc)
  ret i32 %i_rc
}

; -----------------------------------------------------------------------------
; Exported: @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg) -> i32
; -----------------------------------------------------------------------------
define i32 @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg) {
entry:
  call void @eval_set_early_constraints(ptr %mod, ptr %cfg)
  %t0_ms = call i64 @sys_time_ms()
  call void @checker_tool_start(i64 2185, i64 0)
  call void @checker_tool_end_text(i64 2185)
  ; Scratch arena (256 MB demand-paged mmap) reset after every BFS state expansion
  %scratch_arena = alloca %Arena, align 8
  %sc_rc = call i32 @arena_init(ptr %scratch_arena, i64 4294967296)
  %sc_err = icmp slt i32 %sc_rc, 0
  br i1 %sc_err, label %err_oom_no_scratch, label %check_finitesets

check_finitesets:
  %fs_ok = call i1 @checker_mod_extends_finitesets(ptr %mod)
  br i1 %fs_ok, label %check_assumes, label %scan_isfs

scan_isfs:
  %s_isf_chk = call i32 @intern_str(ptr @.s_IsFiniteSet_chk, i64 11)
  %p_ops_f = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %p_nops_f = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %ops_f = load ptr, ptr %p_ops_f, align 8
  %nops_f = load i64, ptr %p_nops_f, align 8
  %has_ops_f = icmp sgt i64 %nops_f, 0
  br i1 %has_ops_f, label %isf_loop, label %check_assumes

isf_loop:
  %isf_i = phi i64 [ 0, %scan_isfs ], [ %isf_in, %isf_next ]
  %isf_sp = getelementptr inbounds ptr, ptr %ops_f, i64 %isf_i
  %isf_op = load ptr, ptr %isf_sp, align 8
  %isf_onn = icmp ne ptr %isf_op, null
  br i1 %isf_onn, label %isf_chk_body, label %isf_next

isf_chk_body:
  %isf_bp = getelementptr inbounds %AstNode, ptr %isf_op, i32 0, i32 5
  %isf_b = load ptr, ptr %isf_bp, align 8
  %isf_hit = call i1 @checker_ast_calls_sym(ptr %isf_b, i32 %s_isf_chk, i32 0)
  br i1 %isf_hit, label %err_undef_isfs, label %isf_next

isf_next:
  %isf_in = add i64 %isf_i, 1
  %isf_more = icmp slt i64 %isf_in, %nops_f
  br i1 %isf_more, label %isf_loop, label %check_assumes

err_undef_isfs:
  call void @io_write_cstr(i32 2, ptr @.str_err_undef_isfs)
  call void @io_flush_all()
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 150

err_oom_no_scratch:
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  call void @io_flush_all()
  ret i32 152

check_assumes:
  ; 1. Check ASSUME statements before exploration
  %assume_rc = call i32 @checker_check_assumes(ptr %scratch_arena, ptr %mod)
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  %assume_fail = icmp ne i32 %assume_rc, 0
  br i1 %assume_fail, label %ret_assume_err, label %check_missing_rec

check_missing_rec:
  %mrec_rc = call i32 @checker_check_missing_recursive(ptr %mod)
  %mrec_fail = icmp ne i32 %mrec_rc, 0
  br i1 %mrec_fail, label %ret_mrec_err, label %check_sany_ast

check_sany_ast:
  %sany_rc = call i32 @checker_check_sany_ast(ptr %mod)
  %sany_fail = icmp ne i32 %sany_rc, 0
  br i1 %sany_fail, label %ret_sany_err, label %check_int32_lits

check_int32_lits:
  %i32_rc = call i32 @checker_check_int32_literals(ptr %mod)
  %i32_fail = icmp ne i32 %i32_rc, 0
  br i1 %i32_fail, label %ret_i32_err, label %resolve_spec

ret_i32_err:
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 %i32_rc

ret_sany_err:
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 %sany_rc

ret_mrec_err:
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 %mrec_rc

ret_assume_err:
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 %assume_rc

resolve_spec:
  %init_node_p = alloca ptr, align 8
  %next_node_p = alloca ptr, align 8
  store ptr null, ptr %init_node_p, align 8
  store ptr null, ptr %next_node_p, align 8

  %p_spec_sym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %spec_sym = load i32, ptr %p_spec_sym, align 4
  %has_spec = icmp ne i32 %spec_sym, 0
  br i1 %has_spec, label %use_spec, label %use_init_next

use_spec:
  %spec_rc = call i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %init_node_p, ptr %next_node_p)
  %spec_err = icmp ne i32 %spec_rc, 0
  br i1 %spec_err, label %err_resolve_spec, label %bfs_setup

err_resolve_spec:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_resolve)
  call void @io_flush_all()
  ret i32 151

use_init_next:
  %p_init_sym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %p_next_sym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %init_sym = load i32, ptr %p_init_sym, align 4
  %next_sym = load i32, ptr %p_next_sym, align 4
  %no_init = icmp eq i32 %init_sym, 0
  br i1 %no_init, label %err_no_spec, label %lookup_init

err_no_spec:
  call void @arena_destroy(ptr %scratch_arena)
  ; TLC accepts a constants-only configuration as an empty model and reports
  ; successful completion with zero generated states.
  call void @io_write_cstr(i32 1, ptr @.str_no_states_init)
  call void @io_write_cstr(i32 1, ptr @.str_no_states_done)
  call void @io_write_cstr(i32 1, ptr @.str_model_ok)
  call void @io_write_cstr(i32 1, ptr @.str_zero_state_counts)
  call void @io_flush_all()
  ret i32 0

lookup_init:
  %init_op = call ptr @module_find_op(ptr %mod, i32 %init_sym)
  %init_missing = icmp eq ptr %init_op, null
  br i1 %init_missing, label %err_no_init, label %set_init_node

err_no_init:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_no_init)
  call void @io_flush_all()
  ret i32 151

set_init_node:
  %p_init_body = getelementptr inbounds %AstNode, ptr %init_op, i32 0, i32 5
  %init_body = load ptr, ptr %p_init_body, align 8
  store ptr %init_body, ptr %init_node_p, align 8

  %has_next_sym = icmp ne i32 %next_sym, 0
  br i1 %has_next_sym, label %lookup_next, label %bfs_setup

lookup_next:
  %next_op = call ptr @module_find_op(ptr %mod, i32 %next_sym)
  %next_missing = icmp eq ptr %next_op, null
  br i1 %next_missing, label %err_no_next, label %set_next_node

err_no_next:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_no_next)
  call void @io_flush_all()
  ret i32 151

set_next_node:
  %p_next_body = getelementptr inbounds %AstNode, ptr %next_op, i32 0, i32 5
  %next_body = load ptr, ptr %p_next_body, align 8
  store ptr %next_body, ptr %next_node_p, align 8
  br label %bfs_setup

bfs_setup:
  ; mch#505: pre-check constant FALSE invariants (exit 151) and constant/tautological properties (exit 151 / 77)
  %pre_env = alloca %Env, align 8
  call void @checker_init_env(ptr %pre_env, ptr %mod, ptr null)
  %pre_invs_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %pre_inum_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %pre_invs = load ptr, ptr %pre_invs_p, align 8
  %pre_inum = load i64, ptr %pre_inum_p, align 8
  br label %pre_inv_loop

pre_inv_loop:
  %pre_ii = phi i64 [ 0, %bfs_setup ], [ %pre_in, %pre_inv_next ]
  %pre_idone = icmp sge i64 %pre_ii, %pre_inum
  br i1 %pre_idone, label %pre_prop_init, label %pre_inv_body

pre_inv_body:
  %pre_isp = getelementptr inbounds i32, ptr %pre_invs, i64 %pre_ii
  %pre_isym = load i32, ptr %pre_isp, align 4
  %pre_iop = call ptr @module_find_op(ptr %mod, i32 %pre_isym)
  %pre_io_ok = icmp ne ptr %pre_iop, null
  br i1 %pre_io_ok, label %pre_inv_chk, label %pre_inv_next

pre_inv_chk:
  %pre_ibp = getelementptr inbounds %AstNode, ptr %pre_iop, i32 0, i32 5
  %pre_ib = load ptr, ptr %pre_ibp, align 8
  %pre_ib_ok = icmp ne ptr %pre_ib, null
  br i1 %pre_ib_ok, label %pre_inv_pure, label %pre_inv_next

pre_inv_pure:
  %pre_ib_c = call i1 @checker_is_const_level(ptr %mod, ptr %pre_ib, i32 0)
  br i1 %pre_ib_c, label %pre_inv_eval, label %pre_inv_next

pre_inv_eval:
  %pre_sup1 = call i32 @eval_set_suppress_err(i32 1)
  %pre_ir = call i32 @eval_bool(ptr %scratch_arena, ptr %pre_env, ptr %pre_ib)
  %pre_sup1r = call i32 @eval_set_suppress_err(i32 %pre_sup1)
  %pre_ierr = icmp slt i32 %pre_ir, 0
  br i1 %pre_ierr, label %pre_inv_next, label %pre_inv_chk_f

pre_inv_chk_f:
  %pre_if = icmp eq i32 %pre_ir, 0
  br i1 %pre_if, label %pre_inv_false, label %pre_inv_next

pre_inv_false:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_inv_cfalse)
  call void @checker_print_sym(i32 2, i32 %pre_isym)
  call void @io_write_cstr(i32 2, ptr @.str_err_is_false)
  call void @io_flush_all()
  ret i32 151

pre_inv_next:
  %pre_in = add i64 %pre_ii, 1
  br label %pre_inv_loop

pre_prop_init:
  %pre_props_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %pre_pnum_p = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %pre_props = load ptr, ptr %pre_props_p, align 8
  %pre_pnum = load i64, ptr %pre_pnum_p, align 8
  br label %pre_prop_loop

pre_prop_loop:
  %pre_pi = phi i64 [ 0, %pre_prop_init ], [ %pre_pn, %pre_prop_next ]
  %pre_pdone = icmp sge i64 %pre_pi, %pre_pnum
  br i1 %pre_pdone, label %bfs_setup_go, label %pre_prop_body

pre_prop_body:
  %pre_psp = getelementptr inbounds i32, ptr %pre_props, i64 %pre_pi
  %pre_psym = load i32, ptr %pre_psp, align 4
  %pre_pop = call ptr @module_find_op(ptr %mod, i32 %pre_psym)
  %pre_po_ok = icmp ne ptr %pre_pop, null
  br i1 %pre_po_ok, label %pre_prop_chk, label %pre_prop_next

pre_prop_chk:
  %pre_pbp = getelementptr inbounds %AstNode, ptr %pre_pop, i32 0, i32 5
  %pre_pb = load ptr, ptr %pre_pbp, align 8
  %pre_pb_ok = icmp ne ptr %pre_pb, null
  br i1 %pre_pb_ok, label %pre_prop_chk_lbl0, label %pre_prop_next

pre_prop_chk_lbl0:
  %pre_pfl_p = getelementptr inbounds %AstNode, ptr %pre_pb, i32 0, i32 3
  %pre_pfl = load i32, ptr %pre_pfl_p, align 4
  %pre_plbl = and i32 %pre_pfl, 131072
  %pre_is_lbl = icmp ne i32 %pre_plbl, 0
  br i1 %pre_is_lbl, label %pre_prop_lbl_taut, label %pre_prop_conj_cf

pre_prop_lbl_taut:
  %pre_ltaut = call i1 @checker_is_temporal_tautology(ptr %scratch_arena, ptr %mod, ptr %pre_env, ptr %pre_pb, i32 0)
  br i1 %pre_ltaut, label %pre_prop_taut, label %pre_prop_lbl_litf

pre_prop_lbl_litf:
  %pre_lk = load i32, ptr %pre_pb, align 4
  %pre_l_isb = icmp eq i32 %pre_lk, 2
  br i1 %pre_l_isb, label %pre_prop_lbl_litf2, label %pre_prop_next

pre_prop_lbl_litf2:
  %pre_livp = getelementptr inbounds %AstNode, ptr %pre_pb, i32 0, i32 4
  %pre_liv = load i64, ptr %pre_livp, align 8
  %pre_l_isf = icmp eq i64 %pre_liv, 0
  br i1 %pre_l_isf, label %pre_prop_false, label %pre_prop_next

pre_prop_conj_cf:
  %pre_qk = load i32, ptr %pre_pb, align 4
  %pre_isq = icmp eq i32 %pre_qk, 20
  br i1 %pre_isq, label %pre_prop_qdom_chk, label %pre_prop_lt_chk

pre_prop_lt_chk:
  %pre_is_b11 = icmp eq i32 %pre_qk, 11
  br i1 %pre_is_b11, label %pre_prop_lt_chk2, label %pre_prop_conj_cf_go

pre_prop_lt_chk2:
  %pre_lt_op_p = getelementptr inbounds %AstNode, ptr %pre_pb, i32 0, i32 1
  %pre_lt_op = load i32, ptr %pre_lt_op_p, align 4
  %pre_is_lt = icmp eq i32 %pre_lt_op, 28
  br i1 %pre_is_lt, label %pre_lt_lhs_chk, label %pre_prop_conj_cf_go

pre_lt_lhs_chk:
  %pre_lt_lhsp = getelementptr inbounds %AstNode, ptr %pre_pb, i32 0, i32 5
  %pre_lt_lhs = load ptr, ptr %pre_lt_lhsp, align 8
  %pre_lt_c = call i1 @checker_is_const_level(ptr %mod, ptr %pre_lt_lhs, i32 0)
  br i1 %pre_lt_c, label %pre_lt_lhs_eval, label %pre_prop_conj_cf_go

pre_lt_lhs_eval:
  %pre_lt_v = call ptr @eval_expr(ptr %scratch_arena, ptr %pre_env, ptr %pre_lt_lhs)
  %pre_lt_vn = icmp eq ptr %pre_lt_v, null
  br i1 %pre_lt_vn, label %pre_prop_qdom_err, label %pre_prop_conj_cf_go

pre_prop_qdom_chk:
  %pre_qcp = getelementptr inbounds %AstNode, ptr %pre_pb, i32 0, i32 9
  %pre_qc = load i64, ptr %pre_qcp, align 8
  %pre_qc1 = icmp eq i64 %pre_qc, 1
  br i1 %pre_qc1, label %pre_prop_qdom_chk2, label %pre_prop_conj_cf_go

pre_prop_qdom_chk2:
  %pre_qip = getelementptr inbounds %AstNode, ptr %pre_pb, i32 0, i32 8
  %pre_qi = load ptr, ptr %pre_qip, align 8
  %pre_qb0 = load ptr, ptr %pre_qi, align 8
  %pre_qdp = getelementptr inbounds %AstNode, ptr %pre_qb0, i32 0, i32 5
  %pre_qd = load ptr, ptr %pre_qdp, align 8
  %pre_qdc = call i1 @checker_is_const_level(ptr %mod, ptr %pre_qd, i32 0)
  br i1 %pre_qdc, label %pre_prop_qdom_eval, label %pre_prop_conj_cf_go

pre_prop_qdom_eval:
  %pre_qdv = call ptr @eval_expr(ptr %scratch_arena, ptr %pre_env, ptr %pre_qd)
  %pre_qdn = icmp eq ptr %pre_qdv, null
  br i1 %pre_qdn, label %pre_prop_qdom_chk_set, label %pre_prop_conj_cf_go

pre_prop_qdom_chk_set:
  %pre_qdk = load i32, ptr %pre_qd, align 4
  %pre_qdis_set = icmp eq i32 %pre_qdk, 23
  br i1 %pre_qdis_set, label %pre_prop_next, label %pre_prop_qdom_err

pre_prop_qdom_err:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_flush_all()
  ret i32 75

pre_prop_conj_cf_go:
  %pre_sup2 = call i32 @eval_set_suppress_err(i32 1)
  %pre_cf_r = call i32 @checker_has_const_false_conj(ptr %scratch_arena, ptr %mod, ptr %pre_env, ptr %pre_pb)
  %pre_sup2r = call i32 @eval_set_suppress_err(i32 %pre_sup2)
  %pre_cf_err = icmp slt i32 %pre_cf_r, 0
  br i1 %pre_cf_err, label %pre_prop_next, label %pre_prop_conj_chk

pre_prop_conj_chk:
  %pre_cf_hit = icmp sgt i32 %pre_cf_r, 0
  br i1 %pre_cf_hit, label %pre_prop_false, label %pre_prop_const

pre_prop_const:
  %pre_taut = call i1 @checker_is_temporal_tautology(ptr %scratch_arena, ptr %mod, ptr %pre_env, ptr %pre_pb, i32 0)
  br i1 %pre_taut, label %pre_prop_taut, label %pre_prop_chk_const_lvl

pre_prop_chk_const_lvl:
  %pre_pb_k = load i32, ptr %pre_pb, align 4
  %pre_pb_is_call = icmp eq i32 %pre_pb_k, 40
  br i1 %pre_pb_is_call, label %pre_prop_next, label %pre_prop_chk_cl_go

pre_prop_chk_cl_go:
  %pre_pb_c = call i1 @checker_is_const_level(ptr %mod, ptr %pre_pb, i32 0)
  br i1 %pre_pb_c, label %pre_prop_eval, label %pre_prop_next

pre_prop_eval:
  %pre_sup4 = call i32 @eval_set_suppress_err(i32 1)
  %pre_pr = call i32 @eval_bool(ptr %scratch_arena, ptr %pre_env, ptr %pre_pb)
  %pre_sup4r = call i32 @eval_set_suppress_err(i32 %pre_sup4)
  %pre_perr = icmp slt i32 %pre_pr, 0
  br i1 %pre_perr, label %pre_prop_next, label %pre_prop_chk_f

pre_prop_chk_f:
  %pre_pf = icmp eq i32 %pre_pr, 0
  br i1 %pre_pf, label %pre_prop_false, label %pre_prop_chk_t

pre_prop_false:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_prop_cf)
  call void @checker_print_sym(i32 2, i32 %pre_psym)
  call void @io_write_cstr(i32 2, ptr @.str_err_is_false)
  call void @io_flush_all()
  ret i32 151

pre_prop_chk_t:
  %pre_pt = icmp eq i32 %pre_pr, 1
  %pre_pht = call i1 @checker_has_temporal(ptr %mod, ptr %pre_pb, i32 0)
  %pre_pt_taut = and i1 %pre_pt, %pre_pht
  br i1 %pre_pt_taut, label %pre_prop_taut, label %pre_prop_next

pre_prop_taut:
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_prop_taut)
  call void @checker_print_sym(i32 2, i32 %pre_psym)
  call void @io_write_cstr(i32 2, ptr @.str_err_is_taut)
  call void @io_flush_all()
  ret i32 77

pre_prop_next:
  %pre_pn = add i64 %pre_pi, 1
  br label %pre_prop_loop

bfs_setup_go:
  %init_node = load ptr, ptr %init_node_p, align 8
  %next_node = load ptr, ptr %next_node_p, align 8
  store ptr %next_node, ptr @g_cur_next_node, align 8

  ; Resolve extended .cfg directives (ACTION_CONSTRAINT, VIEW, ALIAS, POSTCONDITION)
  %ac_sym    = call i32 @cfg_get_action_constraint(ptr %cfg)
  %view_sym  = call i32 @cfg_get_view(ptr %cfg)
  %alias_sym = call i32 @cfg_get_alias(ptr %cfg)
  %post_sym  = call i32 @cfg_get_postcondition(ptr %cfg)
  %ac_body    = call ptr @checker_lookup_op_body(ptr %mod, i32 %ac_sym)
  %view_body  = call ptr @checker_lookup_op_body(ptr %mod, i32 %view_sym)
  %alias_body = call ptr @checker_lookup_op_body(ptr %mod, i32 %alias_sym)
  %post_body  = call ptr @checker_lookup_op_body(ptr %mod, i32 %post_sym)

  ; Dispatch -simulate mode directly
  %sim_flag = load i32, ptr @g_simulate, align 4
  %do_sim = icmp ne i32 %sim_flag, 0
  br i1 %do_sim, label %run_sim_mode, label %chk_dfid_mode

chk_dfid_mode:
  %dfid_v = load i64, ptr @g_dfid, align 8
  %do_dfid = icmp ne i64 %dfid_v, 0
  br i1 %do_dfid, label %run_dfid_mode, label %bfs_alloc_locals

run_dfid_mode:
  %dfid_rc = call i32 @checker_run_dfid(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %init_node, ptr %next_node, ptr %ac_body, ptr %alias_body, i64 %dfid_v)
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_flush_all()
  ret i32 %dfid_rc

run_sim_mode:
  %sim_rc = call i32 @checker_run_simulate(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %init_node, ptr %next_node, ptr %ac_body, ptr %alias_body)
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_flush_all()
  ret i32 %sim_rc

bfs_alloc_locals:
  %fpset_local = alloca %FpSet, align 8
  %fpset_p = alloca ptr, align 8
  %parent_w_arena = alloca %Arena, align 8
  %ping_arena = alloca %Arena, align 8
  %pong_arena = alloca %Arena, align 8
  %cur_dst_arena_p = alloca ptr, align 8
  %cur_old_arena_p = alloca ptr, align 8
  %level_end_p = alloca i64, align 8
  %aot_tried_p = alloca i32, align 4
  %rf_vo_env = alloca %Env, align 8
  %rf_vo_sl = alloca ptr, align 8
  %rf_vo_st = alloca %State, align 8
  %rf_ins_cnt_p = alloca i64, align 8
  store i32 0, ptr %aot_tried_p, align 4
  %aot_auto_elig_p = alloca i32, align 4
  store i32 0, ptr %aot_auto_elig_p, align 4
  %aot_init_list = alloca %StateList, align 8
  call ptr @rt_memset(ptr %aot_init_list, i8 0, i64 24)
  %seq_cb_ctx = alloca %SeqCbCtx, align 8
  %states_buf = alloca %Buf, align 8
  %sym_buf = alloca %Buf, align 8
  %fpidx_map = alloca %FpIdxMap, align 8
  %edge_u_buf = alloca %Buf, align 8
  %edge_v_buf = alloca %Buf, align 8
  %disk_trace = alloca %DiskTrace, align 8
  %first_err_p = alloca i32, align 4
  %violated_sym = alloca i32, align 4
  %lut_len_p = alloca i32, align 4
  %model_only_p = alloca i32, align 4
  %sym_factor = alloca %SymFactor, align 8
  call void @module_op_cache_enable()
  %pids_arr = alloca [128 x i32], align 4
  %par_ctrl_p  = alloca ptr, align 8
  %par_front_p = alloca ptr, align 8
  %par_out_p   = alloca ptr, align 8
  %par_pool_p  = alloca ptr, align 8
  %err_st_idx_p = alloca i64, align 8
  %workers_forked_p = alloca i32, align 4
  %actual_spawned_p = alloca i32, align 4
  %cur_gen_p = alloca i32, align 4
  store ptr %fpset_local, ptr %fpset_p, align 8
  store i32 0, ptr %first_err_p, align 4
  store i32 0, ptr %violated_sym, align 4
  store i32 0, ptr %lut_len_p, align 4
  store ptr null, ptr %par_ctrl_p, align 8
  store ptr null, ptr %par_front_p, align 8
  store ptr null, ptr %par_out_p, align 8
  store ptr null, ptr %par_pool_p, align 8
  store i32 0, ptr %workers_forked_p, align 4
  store i32 0, ptr %actual_spawned_p, align 4
  store i32 0, ptr %cur_gen_p, align 4
  ; Zero-init fpidx_map, edge_u_buf, edge_v_buf so cleanup is always safe
  %fm0 = getelementptr inbounds %FpIdxMap, ptr %fpidx_map, i32 0, i32 0
  %fm1 = getelementptr inbounds %FpIdxMap, ptr %fpidx_map, i32 0, i32 1
  %fm2 = getelementptr inbounds %FpIdxMap, ptr %fpidx_map, i32 0, i32 2
  %fm3 = getelementptr inbounds %FpIdxMap, ptr %fpidx_map, i32 0, i32 3
  store ptr null, ptr %fm0, align 8
  store ptr null, ptr %fm1, align 8
  store i64 0, ptr %fm2, align 8
  store i64 0, ptr %fm3, align 8
  %eu0 = getelementptr inbounds %Buf, ptr %edge_u_buf, i32 0, i32 0
  %eu1 = getelementptr inbounds %Buf, ptr %edge_u_buf, i32 0, i32 1
  %eu2 = getelementptr inbounds %Buf, ptr %edge_u_buf, i32 0, i32 2
  store ptr null, ptr %eu0, align 8
  store i64 0, ptr %eu1, align 8
  store i64 0, ptr %eu2, align 8
  %ev0 = getelementptr inbounds %Buf, ptr %edge_v_buf, i32 0, i32 0
  %ev1 = getelementptr inbounds %Buf, ptr %edge_v_buf, i32 0, i32 1
  %ev2 = getelementptr inbounds %Buf, ptr %edge_v_buf, i32 0, i32 2
  store ptr null, ptr %ev0, align 8
  store i64 0, ptr %ev1, align 8
  store i64 0, ptr %ev2, align 8
  %dt0 = getelementptr inbounds %DiskTrace, ptr %disk_trace, i32 0, i32 0
  %dt2 = getelementptr inbounds %DiskTrace, ptr %disk_trace, i32 0, i32 2
  %dt3 = getelementptr inbounds %DiskTrace, ptr %disk_trace, i32 0, i32 3
  %dt4 = getelementptr inbounds %DiskTrace, ptr %disk_trace, i32 0, i32 4
  store i32 -1, ptr %dt0, align 4
  store ptr null, ptr %dt2, align 8
  store i64 0, ptr %dt3, align 8
  store i64 0, ptr %dt4, align 8
  ; Zero-init ping_arena & pong_arena so arena_destroy is always safe
  %pi0 = getelementptr inbounds %Arena, ptr %ping_arena, i32 0, i32 0
  %pi1 = getelementptr inbounds %Arena, ptr %ping_arena, i32 0, i32 1
  %pi2 = getelementptr inbounds %Arena, ptr %ping_arena, i32 0, i32 2
  store ptr null, ptr %pi0, align 8
  store i64 0, ptr %pi1, align 8
  store i64 0, ptr %pi2, align 8
  %pa0 = getelementptr inbounds %Arena, ptr %pong_arena, i32 0, i32 0
  %pa1 = getelementptr inbounds %Arena, ptr %pong_arena, i32 0, i32 1
  %pa2 = getelementptr inbounds %Arena, ptr %pong_arena, i32 0, i32 2
  store ptr null, ptr %pa0, align 8
  store i64 0, ptr %pa1, align 8
  store i64 0, ptr %pa2, align 8

  ; Zero-init sym_buf so buf_free is always safe
  %sym_b0 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 0
  %sym_b1 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 1
  %sym_b2 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 2
  store ptr null, ptr %sym_b0, align 8
  store i64 0, ptr %sym_b1, align 8
  store i64 0, ptr %sym_b2, align 8

  ; Build SYMMETRY permutation group and compile flat i32 LUTs (if configured)
  ; Skip trivial 1-permutation group (e.g. Permutations({i1}) = {identity}) for zero overhead
  store i32 0, ptr %model_only_p, align 4
  %num_perms_raw = call i64 @checker_build_sym_group(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %sym_buf)
  %sym_triv = icmp sle i64 %num_perms_raw, 1
  %num_perms = select i1 %sym_triv, i64 0, i64 %num_perms_raw
  %perms_arr = load ptr, ptr %sym_b0, align 8
  %luts_arr  = call ptr @checker_compile_sym_luts(ptr %perm_arena, ptr %perms_arr, i64 %num_perms, ptr %lut_len_p, ptr %model_only_p)
  %lut_len   = load i32, ptr %lut_len_p, align 4
  %model_only = load i32, ptr %model_only_p, align 4
  call void @checker_build_sym_factor(ptr %perm_arena, ptr %luts_arr, i32 %lut_len, i32 %model_only, i64 %num_perms, ptr %sym_factor)

  ; Determine extended feature flags & force single-worker when graph/view/ac/diskfp/continue active
  %p_nprops_c = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %nprops_c   = load i64, ptr %p_nprops_c, align 8
  %has_props  = icmp sgt i64 %nprops_c, 0
  %has_props_i32 = zext i1 %has_props to i32
  %dump_dot_path = load ptr, ptr @g_dump_dot_path, align 8
  %has_dot    = icmp ne ptr %dump_dot_path, null
  %dump_json_path = load ptr, ptr @g_dump_json_path, align 8
  %has_json   = icmp ne ptr %dump_json_path, null
  %rec_g0     = or i1 %has_props, %has_dot
  %record_graph = or i1 %rec_g0, %has_json
  %diskfp_path = load ptr, ptr @g_diskfp_path, align 8
  %has_diskfp = icmp ne ptr %diskfp_path, null
  %disktr_path = load ptr, ptr @g_disktrace_path, align 8
  %has_disktr = icmp ne ptr %disktr_path, null
  %rcv_path_c = load ptr, ptr @g_recover_path, align 8
  %has_rcv_c  = icmp ne ptr %rcv_path_c, null
  %ckpt_path_c = load ptr, ptr @g_ckpt_path, align 8
  %has_ckpt_c  = icmp ne ptr %ckpt_path_c, null
  %has_ck_or_rc = or i1 %has_rcv_c, %has_ckpt_c
  %cont_flag  = load i32, ptr @g_continue, align 4
  %has_cont   = icmp ne i32 %cont_flag, 0
  %has_ac_f   = icmp ne ptr %ac_body, null
  %has_view_f = icmp ne ptr %view_body, null
  store ptr %view_body, ptr @g_par_view_body, align 8
  store ptr %perms_arr, ptr @g_view_sym_pa, align 8
  store ptr %luts_arr, ptr @g_view_sym_la, align 8
  store ptr %sym_factor, ptr @g_view_sym_sf, align 8
  store i64 %num_perms, ptr @g_view_sym_np, align 8
  store i32 %lut_len, ptr @g_view_sym_ll, align 4
  store i32 %model_only, ptr @g_view_sym_mo, align 4
  %fseq0 = or i1 %has_diskfp, %has_disktr
  %fseq1 = or i1 %fseq0, %has_ck_or_rc
  %fseq2 = or i1 %fseq1, %has_cont
  %force_seq = or i1 %fseq2, %has_ac_f
  %not_fseq = xor i1 %force_seq, true

  %workers = load i32, ptr @g_workers, align 4
  %no_trace = load i32, ptr @g_no_trace, align 4
  %w_gt1 = icmp sgt i32 %workers, 1
  %is_par = and i1 %w_gt1, %not_fseq
  %not_par = xor i1 %is_par, true
  %nt_flag = icmp ne i32 %no_trace, 0
  %nt_ok = and i1 %nt_flag, %not_par
  %not_rec_g = xor i1 %record_graph, true
  %nt_ok2 = and i1 %nt_ok, %not_rec_g
  %use_pingpong = and i1 %nt_ok2, %not_fseq
  %use_pp_i32 = zext i1 %use_pingpong to i32
  %use_atomic = zext i1 %is_par to i32
  %graph_post = and i1 %record_graph, %is_par
  %graph_seq = and i1 %record_graph, %not_par
  %dst_state_arena0 = select i1 %is_par, ptr %parent_w_arena, ptr %state_arena
  %dst_state_arena = select i1 %use_pingpong, ptr %ping_arena, ptr %dst_state_arena0
  store ptr %dst_state_arena, ptr %cur_dst_arena_p, align 8
  store ptr %ping_arena, ptr %cur_old_arena_p, align 8
  store i64 0, ptr %level_end_p, align 8
  br i1 %record_graph, label %init_graph_structs, label %chk_pp_init

init_graph_structs:
  %ig_r0 = call i32 @fpidx_init(ptr %fpidx_map, i64 65536)
  %ig_r1 = call i32 @buf_init(ptr %edge_u_buf, i64 32768)
  %ig_r2 = call i32 @buf_init(ptr %edge_v_buf, i64 32768)
  %ig_e0 = icmp slt i32 %ig_r0, 0
  %ig_e1 = icmp slt i32 %ig_r1, 0
  %ig_e2 = icmp slt i32 %ig_r2, 0
  %ig_e01 = or i1 %ig_e0, %ig_e1
  %ig_oom = or i1 %ig_e01, %ig_e2
  br i1 %ig_oom, label %err_oom_early, label %chk_pp_init

chk_pp_init:
  br i1 %has_disktr, label %init_disktr_bb, label %chk_pp_init2

init_disktr_bb:
  call i32 @disktrace_init(ptr %disk_trace, ptr %disktr_path, i64 262144)
  br label %chk_pp_init2

chk_pp_init2:
  br i1 %use_pingpong, label %init_ping_pong, label %chk_par_init

init_ping_pong:
  %ping_rc = call i32 @arena_init(ptr %ping_arena, i64 1073741824)
  %ping_err = icmp slt i32 %ping_rc, 0
  br i1 %ping_err, label %err_oom_early, label %init_pong

init_pong:
  %pong_rc = call i32 @arena_init(ptr %pong_arena, i64 1073741824)
  %pong_err = icmp slt i32 %pong_rc, 0
  br i1 %pong_err, label %err_oom_early, label %chk_par_init

chk_par_init:
  br i1 %is_par, label %init_par_mem, label %init_seq_fp

init_par_mem:
  ; Allocate MAP_SHARED control block first; place %FpSet at offset 128 inside it
  %pctrl = call ptr @sys_mmap_shared(i64 16384)
  %pctrl_null = icmp eq ptr %pctrl, null
  br i1 %pctrl_null, label %err_oom_early, label %alloc_par_fp

alloc_par_fp:
  store ptr %pctrl, ptr %par_ctrl_p, align 8
  %shared_fpset = getelementptr inbounds i8, ptr %pctrl, i64 256
  store ptr %shared_fpset, ptr %fpset_p, align 8
  %fp_rc_par = call i32 @fp_set_init_shared(ptr %shared_fpset, i64 2097152)
  %fp_err_par = icmp slt i32 %fp_rc_par, 0
  br i1 %fp_err_par, label %err_oom_early, label %alloc_par_front

alloc_par_front:
  %pfront = call ptr @sys_mmap_shared(i64 4294967296)
  %pfront_null = icmp eq ptr %pfront, null
  br i1 %pfront_null, label %err_oom_fp, label %alloc_par_out

alloc_par_out:
  store ptr %pfront, ptr %par_front_p, align 8
  %pout = call ptr @sys_mmap_shared(i64 4294967296)
  %pout_null = icmp eq ptr %pout, null
  br i1 %pout_null, label %err_oom_fp, label %alloc_par_pool

alloc_par_pool:
  store ptr %pout, ptr %par_out_p, align 8
  %dp_path = load ptr, ptr @g_diskpool_path, align 8
  %has_dp = icmp ne ptr %dp_path, null
  br i1 %has_dp, label %alloc_par_pool_disk, label %alloc_par_pool_anon

alloc_par_pool_disk:
  %dp_fd = call i32 @sys_open(ptr %dp_path, i32 1538, i32 420)
  %dp_fbad = icmp slt i32 %dp_fd, 0
  br i1 %dp_fbad, label %err_oom_fp, label %alloc_par_pool_trunc

alloc_par_pool_trunc:
  %dp_trc = call i32 @sys_ftruncate(i32 %dp_fd, i64 68719476736)
  %dp_tbad = icmp slt i32 %dp_trc, 0
  br i1 %dp_tbad, label %alloc_par_pool_failc, label %alloc_par_pool_map

alloc_par_pool_map:
  %ppool_d = call ptr @sys_mmap_file(i32 %dp_fd, i64 68719476736)
  call i32 @sys_close(i32 %dp_fd)
  br label %alloc_par_pool_chk

alloc_par_pool_failc:
  call i32 @sys_close(i32 %dp_fd)
  br label %err_oom_fp

alloc_par_pool_anon:
  %ppool_a = call ptr @sys_mmap_shared(i64 68719476736)
  br label %alloc_par_pool_chk

alloc_par_pool_chk:
  %ppool = phi ptr [ %ppool_d, %alloc_par_pool_map ], [ %ppool_a, %alloc_par_pool_anon ]
  %ppool_null = icmp eq ptr %ppool, null
  br i1 %ppool_null, label %err_oom_fp, label %init_parent_slab

init_parent_slab:
  store ptr %ppool, ptr %par_pool_p, align 8
  %rec_pool_pre = call ptr @rec_pool_ensure()
  %pslab_rc = call i32 @checker_par_claim_slab(ptr %pctrl, ptr %ppool, ptr %parent_w_arena)
  %pslab_err = icmp slt i32 %pslab_rc, 0
  br i1 %pslab_err, label %err_oom_fp, label %buf_setup

init_seq_fp:
  br i1 %has_diskfp, label %init_disk_fp, label %init_mem_fp

init_disk_fp:
  %fp_rc_d = call i32 @fp_set_init_file(ptr %fpset_local, ptr %diskfp_path, i64 131072)
  %fp_err_d = icmp slt i32 %fp_rc_d, 0
  br i1 %fp_err_d, label %err_oom_early, label %buf_setup

init_mem_fp:
  %has_sym_grp = icmp sgt i64 %num_perms, 0
  %fp_init_cap = select i1 %has_sym_grp, i64 32768, i64 4096
  %fp_rc = call i32 @fp_set_init(ptr %fpset_local, i64 %fp_init_cap)
  %fp_err = icmp slt i32 %fp_rc, 0
  br i1 %fp_err, label %err_oom_early, label %buf_setup

err_oom_early:
  call void @buf_free(ptr %sym_buf)
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  call void @io_flush_all()
  ret i32 152

buf_setup:
  %fpset = load ptr, ptr %fpset_p, align 8
  %buf_rc = call i32 @buf_init(ptr %states_buf, i64 32768)
  %buf_err = icmp slt i32 %buf_rc, 0
  br i1 %buf_err, label %err_oom_fp, label %compute_init

err_oom_fp:
  %fp_oom = load ptr, ptr %fpset_p, align 8
  call void @fp_set_free(ptr %fp_oom)
  call void @buf_free(ptr %sym_buf)
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  call void @io_flush_all()
  ret i32 152

compute_init:
  ; Counters stored in stack allocas for clean control flow
  %states_gen_p  = alloca i64, align 8
  %distinct_p    = alloca i64, align 8
  %max_depth_p   = alloca i64, align 8
  %head_p        = alloca i64, align 8
  %first_unexp_p = alloca i64, align 8
  %next_list     = alloca %StateList, align 8
  store i64 0, ptr %states_gen_p, align 8
  store i64 0, ptr %distinct_p, align 8
  store i64 0, ptr %max_depth_p, align 8
  store i64 0, ptr %head_p, align 8
  store i64 -1, ptr %first_unexp_p, align 8

  ; Load config flags we need repeatedly
  %p_deadlock = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %check_deadlock = load i32, ptr %p_deadlock, align 4
  %p_max_depth_cfg = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %cfg_max_depth = load i64, ptr %p_max_depth_cfg, align 8

  %aot_m_rcv = call i32 @aot_cpu_get_mode()
  %not_aot_rcv = icmp ne i32 %aot_m_rcv, 1
  %do_interp_rcv = and i1 %has_rcv_c, %not_aot_rcv
  br i1 %do_interp_rcv, label %do_true_recover, label %do_normal_init

do_true_recover:
  call void @io_write_cstr(i32 1, ptr @.str_rcv_start)
  call void @io_write_cstr(i32 1, ptr %rcv_path_c)
  call void @io_write_nl(i32 1)
  %rcv_fmap = select i1 %record_graph, ptr %fpidx_map, ptr null
  %rcv_rc2 = call i32 @checker_recover_checkpoint(ptr %rcv_path_c, ptr %state_arena, ptr %scratch_arena, ptr %fpset, ptr %states_buf, ptr %states_gen_p, ptr %distinct_p, ptr %max_depth_p, ptr %head_p, ptr %rcv_fmap)
  %rcv_bad2 = icmp slt i32 %rcv_rc2, 0
  br i1 %rcv_bad2, label %true_rcv_fail, label %true_rcv_ok

true_rcv_fail:
  call void @io_write_cstr(i32 2, ptr @.str_rcv_bad)
  call void @io_write_cstr(i32 2, ptr %rcv_path_c)
  call void @io_write_nl(i32 2)
  br label %exit_1

true_rcv_ok:
  %rcv_dist_v = load i64, ptr %distinct_p, align 8
  call void @io_write_cstr(i32 1, ptr @.str_rcv_done1)
  call void @io_write_i64(i32 1, i64 %rcv_dist_v)
  call void @io_write_cstr(i32 1, ptr @.str_rcv_done2)
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  br label %bfs_setup_seq_cb

do_normal_init:
  call void @checker_tool_start(i64 2189, i64 0)
  call void @io_write_cstr(i32 1, ptr @.str_computing_init)
  call void @checker_tool_end(i64 2189)

  ; Evaluate Init states in scratch_arena
  %init_list = alloca %StateList, align 8
  %il_p0 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 0
  %il_p1 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il_p2 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 2
  store ptr null, ptr %il_p0, align 8
  store i64 0, ptr %il_p1, align 8
  store i64 0, ptr %il_p2, align 8

  %init_eval_rc = call i32 @eval_init(ptr %scratch_arena, ptr %mod, ptr %init_node, ptr %init_list)
  %init_eval_err = icmp ne i32 %init_eval_rc, 0
  br i1 %init_eval_err, label %err_init_eval, label %process_init_check

err_init_eval:
  call void @io_write_cstr(i32 2, ptr @.str_err_init_eval)
  br label %exit_75

process_init_check:
  %aot_m = call i32 @aot_cpu_get_mode()
  %aot_force = icmp eq i32 %aot_m, 1
  %aot_auto  = icmp eq i32 %aot_m, 0
  %aot_c1 = xor i1 %record_graph, true
  %aot_c2 = xor i1 %force_seq, true
  %aot_c3 = xor i1 %has_view_f, true
  %p_ncon_a = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 11
  %ncon_a = load i64, ptr %p_ncon_a, align 8
  %aot_c4 = icmp eq i64 %ncon_a, 0
  %aot_c5 = icmp eq i32 %alias_sym, 0
  %aot_c6 = icmp eq i32 %post_sym, 0
  %aot_e0 = and i1 %aot_c1, %aot_c3
  %aot_e1 = and i1 %aot_e0, %aot_c4
  %aot_e2 = and i1 %aot_e1, %aot_c5
  %aot_e3 = and i1 %aot_e2, %aot_c6
  %aot_elig = and i1 %aot_e3, %aot_c2
  %aot_auto_elig = and i1 %aot_auto, %aot_elig
  %aot_ae32 = zext i1 %aot_auto_elig to i32
  store i32 %aot_ae32, ptr %aot_auto_elig_p, align 4
  %aot_ok3 = and i1 %aot_force, %aot_elig
  br i1 %aot_ok3, label %try_aot_cpu, label %save_aot_init_chk

save_aot_init_chk:
  %si_len = load i64, ptr %il_p1, align 8
  %si_ok0 = icmp sgt i64 %si_len, 0
  %si_ok1 = icmp sle i64 %si_len, 16
  %si_ok2 = and i1 %si_ok0, %si_ok1
  %si_do  = and i1 %aot_auto_elig, %si_ok2
  br i1 %si_do, label %save_aot_init_loop_init, label %process_init_check_go

save_aot_init_loop_init:
  %si_src_it = load ptr, ptr %il_p0, align 8
  br label %save_aot_init_loop

save_aot_init_loop:
  %sii_a = phi i64 [ 0, %save_aot_init_loop_init ], [ %sii_a1, %save_aot_init_body ]
  %sii_d = icmp sge i64 %sii_a, %si_len
  br i1 %sii_d, label %process_init_check_go, label %save_aot_init_body

save_aot_init_body:
  %si_sp = getelementptr inbounds ptr, ptr %si_src_it, i64 %sii_a
  %si_st = load ptr, ptr %si_sp, align 8
  %si_cp = call ptr @state_deep_copy(ptr %perm_arena, ptr %si_st)
  call void @state_list_push(ptr %perm_arena, ptr %aot_init_list, ptr %si_cp)
  %sii_a1 = add i64 %sii_a, 1
  br label %save_aot_init_loop

try_aot_cpu:
  %p_cdl_a = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %cdl_a = load i32, ptr %p_cdl_a, align 4
  %p_md_a = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %md_a = load i64, ptr %p_md_a, align 8
  %aot_rc = call i32 @aot_cpu_run(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %init_list, ptr %next_node, ptr %perms_arr, i64 %num_perms, i32 %workers, i32 %cdl_a, i64 %md_a)
  %aot_done = icmp sge i32 %aot_rc, 0
  br i1 %aot_done, label %aot_ret, label %process_init_check_go

aot_ret:
  call void @io_flush_all()
  ret i32 %aot_rc

process_init_check_go:
  %init_items = load ptr, ptr %il_p0, align 8
  %init_len   = load i64, ptr %il_p1, align 8
  %has_init_states = icmp sgt i64 %init_len, 0
  br i1 %has_init_states, label %init_loop, label %init_done

init_loop:
  %ii = phi i64 [ 0, %process_init_check_go ], [ %ii_next, %init_cont ]
  %st_slot = getelementptr inbounds ptr, ptr %init_items, i64 %ii
  %st = load ptr, ptr %st_slot, align 8

  ; Check state constraints on initial state
  %cs_rc = call i32 @checker_check_constraints(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st)
  %cs_err = icmp slt i32 %cs_rc, 0
  br i1 %cs_err, label %exit_75, label %init_cs_ok

init_cs_ok:
  %cs_pass = icmp eq i32 %cs_rc, 1
  br i1 %cs_pass, label %init_count_gen, label %init_excl_chk

init_excl_chk:
  %iex_rc = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st, ptr %violated_sym, i32 1)
  %iex_v = icmp eq i32 %iex_rc, 1
  br i1 %iex_v, label %init_excl_push_inv, label %init_excl_chk_err

init_excl_chk_err:
  %iex_e = icmp slt i32 %iex_rc, 0
  br i1 %iex_e, label %exit_76, label %init_excl_chk_ref

init_excl_chk_ref:
  br i1 %has_props, label %init_excl_ref, label %init_cont

init_excl_ref:
  %iex_rf = call i32 @checker_check_refine_init(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st, ptr %violated_sym)
  %iex_rfv = icmp eq i32 %iex_rf, 1
  br i1 %iex_rfv, label %init_excl_push_prop, label %init_excl_rfi

init_excl_rfi:
  %iex_rfi2 = icmp eq i32 %iex_rf, 2
  br i1 %iex_rfi2, label %init_excl_push_inv, label %init_excl_rfe

init_excl_rfe:
  %iex_rf_err = icmp slt i32 %iex_rf, 0
  br i1 %iex_rf_err, label %exit_76, label %init_cont

init_excl_push_inv:
  %iex_cp1 = call ptr @state_deep_copy_shared(ptr %dst_state_arena, ptr %scratch_arena, ptr %st)
  %iex_cp1_ok = icmp ne ptr %iex_cp1, null
  br i1 %iex_cp1_ok, label %init_excl_do_pinv, label %exit_oom

init_excl_do_pinv:
  %iex_d1 = getelementptr inbounds %State, ptr %iex_cp1, i32 0, i32 2
  store i32 1, ptr %iex_d1, align 4
  %iex_p1 = getelementptr inbounds %State, ptr %iex_cp1, i32 0, i32 4
  store i64 -1, ptr %iex_p1, align 8
  call i32 @buf_push_ptr(ptr %states_buf, ptr %iex_cp1)
  br label %init_inv_violated

init_excl_push_prop:
  %iex_cp2 = call ptr @state_deep_copy_shared(ptr %dst_state_arena, ptr %scratch_arena, ptr %st)
  %iex_cp2_ok = icmp ne ptr %iex_cp2, null
  br i1 %iex_cp2_ok, label %init_excl_do_pprop, label %exit_oom

init_excl_do_pprop:
  %iex_d2 = getelementptr inbounds %State, ptr %iex_cp2, i32 0, i32 2
  store i32 1, ptr %iex_d2, align 4
  %iex_p2 = getelementptr inbounds %State, ptr %iex_cp2, i32 0, i32 4
  store i64 -1, ptr %iex_p2, align 8
  call i32 @buf_push_ptr(ptr %states_buf, ptr %iex_cp2)
  br label %init_prop_violated

init_count_gen:
  ; Count every constraint-passing raw initial state toward states_generated (matches Java TLC under SYMMETRY)
  %ig0 = load i64, ptr %states_gen_p, align 8
  %ig1 = add i64 %ig0, 1
  store i64 %ig1, ptr %states_gen_p, align 8
  store i64 %ig1, ptr @g_stat_generated, align 8
  br label %init_fp

init_fp:
  br i1 %has_view_f, label %init_fp_view, label %init_fp_sym

init_fp_view:
  store i64 1, ptr @g_stat_level, align 8
  %fp_v = call i64 @checker_eval_view_fp(ptr %scratch_arena, ptr %mod, ptr %view_body, ptr %st)
  br label %init_fp_ins

init_fp_sym:
  ; O(1) fingerprint check first (or canonical relabel fp when |G| > 256)
  %isf_vp = getelementptr inbounds %SymFactor, ptr %sym_factor, i32 0, i32 0
  %isf_v = load i32, ptr %isf_vp, align 4
  %init_is_canon0 = icmp eq i32 %isf_v, 2
  br i1 %init_is_canon0, label %init_fp_canon, label %init_fp_raw

init_fp_canon:
  %fp_c = call i64 @checker_canon_relabel_fp(ptr %scratch_arena, ptr %st, ptr %sym_factor)
  br label %init_fp_ins

init_fp_raw:
  %fp_r = call i64 @state_fp(ptr %st)
  br label %init_fp_ins

init_fp_ins:
  %fp = phi i64 [ %fp_v, %init_fp_view ], [ %fp_c, %init_fp_canon ], [ %fp_r, %init_fp_raw ]
  %init_is_canon = phi i1 [ true, %init_fp_view ], [ true, %init_fp_canon ], [ false, %init_fp_raw ]
  br i1 %is_par, label %init_fp_atom, label %init_fp_seq

init_fp_atom:
  ; Grow shared FpSet before inserting if load factor >= 70% (no workers forked yet!)
  %ifp_cap_p = getelementptr inbounds %FpSet, ptr %fpset, i32 0, i32 1
  %ifp_cnt_p = getelementptr inbounds %FpSet, ptr %fpset, i32 0, i32 2
  %ifp_cap = load i64, ptr %ifp_cap_p, align 8
  %ifp_cnt = load i64, ptr %ifp_cnt_p, align 8
  %ic10 = mul i64 %ifp_cnt, 10
  %ik7  = mul i64 %ifp_cap, 7
  %ineed_grow = icmp sge i64 %ic10, %ik7
  br i1 %ineed_grow, label %init_fp_grow, label %init_fp_do_atom

init_fp_grow:
  %ig_rc = call i32 @fp_set_grow_shared(ptr %fpset)
  %ig_err = icmp slt i32 %ig_rc, 0
  br i1 %ig_err, label %exit_oom, label %init_fp_do_atom

init_fp_do_atom:
  %ins_a = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %fp)
  br label %init_fp_chk

init_fp_seq:
  %ins_s = call i32 @fp_set_insert(ptr %fpset, i64 %fp)
  br label %init_fp_chk

init_fp_chk:
  %ins = phi i32 [ %ins_a, %init_fp_do_atom ], [ %ins_s, %init_fp_seq ]
  %ins_oom = icmp slt i32 %ins, 0
  br i1 %ins_oom, label %exit_oom, label %init_check_new

init_check_new:
  %is_new = icmp eq i32 %ins, 1
  br i1 %is_new, label %init_orbit_chk, label %init_cont

init_orbit_chk:
  br i1 %init_is_canon, label %init_add, label %init_orbit

init_orbit:
  %iorb_rc = call i32 @checker_insert_orbit(ptr %scratch_arena, ptr %fpset, ptr %st, ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms, i32 %use_atomic)
  %iorb_oom = icmp slt i32 %iorb_rc, 0
  br i1 %iorb_oom, label %exit_oom, label %init_add

init_add:
  br i1 %is_par, label %init_chk_slab, label %init_do_copy

init_chk_slab:
  %ipw_u_p = getelementptr inbounds %Arena, ptr %parent_w_arena, i32 0, i32 1
  %ipw_u = load i64, ptr %ipw_u_p, align 8
  %ipw_full = icmp sgt i64 %ipw_u, 3670016
  br i1 %ipw_full, label %init_refill_slab, label %init_do_copy

init_refill_slab:
  %ir_pc = load ptr, ptr %par_ctrl_p, align 8
  %ir_pp = load ptr, ptr %par_pool_p, align 8
  %ir_rc = call i32 @checker_par_claim_slab(ptr %ir_pc, ptr %ir_pp, ptr %parent_w_arena)
  %ir_oom = icmp slt i32 %ir_rc, 0
  br i1 %ir_oom, label %exit_oom, label %init_do_copy

init_do_copy:
  %st_perm = call ptr @state_deep_copy_shared(ptr %dst_state_arena, ptr %scratch_arena, ptr %st)
  %st_perm_null = icmp eq ptr %st_perm, null
  br i1 %st_perm_null, label %exit_oom, label %init_store

init_store:
  %p_st_fp = getelementptr inbounds %State, ptr %st_perm, i32 0, i32 3
  store i64 %fp, ptr %p_st_fp, align 8
  %p_st_depth = getelementptr inbounds %State, ptr %st_perm, i32 0, i32 2
  store i32 1, ptr %p_st_depth, align 4
  %p_st_parent = getelementptr inbounds %State, ptr %st_perm, i32 0, i32 4
  store i64 -1, ptr %p_st_parent, align 8

  %push_rc = call i32 @buf_push_ptr(ptr %states_buf, ptr %st_perm)
  %push_err = icmp slt i32 %push_rc, 0
  br i1 %push_err, label %exit_oom, label %init_inc

init_inc:
  %g1 = load i64, ptr %states_gen_p, align 8
  %d0 = load i64, ptr %distinct_p, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %distinct_p, align 8
  store i64 %d1, ptr @g_stat_distinct, align 8
  store i64 1, ptr %max_depth_p, align 8
  store i64 1, ptr @g_stat_diameter, align 8
  store i64 1, ptr @g_stat_level, align 8
  br i1 %record_graph, label %init_put_fmap, label %init_chk_dt

init_put_fmap:
  call void @fpidx_put(ptr %fpidx_map, i64 %fp, i64 %d0)
  br label %init_chk_dt

init_chk_dt:
  br i1 %has_disktr, label %init_put_dt, label %init_chk_invs

init_put_dt:
  call void @disktrace_append(ptr %disk_trace, i64 %fp, i64 -1, i64 1, i64 0, i64 0)
  br label %init_chk_invs

init_chk_invs:
  ; Check invariants on initial state (using scratch_arena)
  %inv_rc = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st_perm, ptr %violated_sym, i32 1)
  %inv_viol = icmp eq i32 %inv_rc, 1
  br i1 %inv_viol, label %init_inv_violated, label %init_inv_check_err

init_inv_check_err:
  %inv_err = icmp slt i32 %inv_rc, 0
  br i1 %inv_err, label %exit_76, label %init_chk_refine

init_chk_refine:
  br i1 %has_props, label %init_do_refine, label %init_cont

init_do_refine:
  %rf_rc = call i32 @checker_check_refine_init(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st_perm, ptr %violated_sym)
  %rf_viol = icmp eq i32 %rf_rc, 1
  br i1 %rf_viol, label %init_prop_violated, label %init_rf_chk_inv

init_rf_chk_inv:
  %rf_inv = icmp eq i32 %rf_rc, 2
  br i1 %rf_inv, label %init_inv_violated, label %init_rf_chk_err

init_rf_chk_err:
  %rf_err = icmp slt i32 %rf_rc, 0
  br i1 %rf_err, label %exit_76, label %init_cont

init_prop_violated:
  %vsym_ip = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2116, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %vsym_ip)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2116)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %p_sb_data_ip = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %p_sb_len_ip  = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 1
  %sb_data_ip = load ptr, ptr %p_sb_data_ip, align 8
  %sb_len_ip  = load i64, ptr %p_sb_len_ip, align 8
  %sb_cnt_ip  = ashr i64 %sb_len_ip, 3
  %tr_idx_ip  = sub i64 %sb_cnt_ip, 1
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_data_ip, i64 %tr_idx_ip)
  %ip_g = load i64, ptr %states_gen_p, align 8
  %ip_d = load i64, ptr %distinct_p, align 8
  call void @checker_print_stats(i64 %ip_g, i64 %ip_d, i64 %ip_d, i64 1)
  br label %exit_13

init_inv_violated:
  %i_in_mod = phi i1 [ true, %init_chk_invs ], [ false, %init_excl_do_pinv ], [ true, %init_rf_chk_inv ]
  %vsym_init = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym_init)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %p_sb_data_i = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %p_sb_len_i  = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 1
  %sb_data_i = load ptr, ptr %p_sb_data_i, align 8
  %sb_len_i  = load i64, ptr %p_sb_len_i, align 8
  %sb_cnt_i  = ashr i64 %sb_len_i, 3
  %tr_idx_i  = sub i64 %sb_cnt_i, 1
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_data_i, i64 %tr_idx_i)
  br i1 %has_cont, label %init_inv_cont, label %init_inv_stop

init_inv_cont:
  br i1 %i_in_mod, label %init_inv_cont_keep, label %init_inv_cont_pop

init_inv_cont_pop:
  %sb_len_pop = sub i64 %sb_len_i, 8
  store i64 %sb_len_pop, ptr %p_sb_len_i, align 8
  br label %init_inv_cont_keep

init_inv_cont_keep:
  %ife0 = load i32, ptr %first_err_p, align 4
  %ino_fe = icmp eq i32 %ife0, 0
  %ife1 = select i1 %ino_fe, i32 12, i32 %ife0
  store i32 %ife1, ptr %first_err_p, align 4
  br label %init_cont

init_inv_stop:
  %ii_g = load i64, ptr %states_gen_p, align 8
  %ii_d = load i64, ptr %distinct_p, align 8
  call void @checker_print_stats(i64 %ii_g, i64 %ii_d, i64 %ii_d, i64 1)
  br label %exit_12

init_cont:
  %ii_next = add i64 %ii, 1
  %ii_more = icmp slt i64 %ii_next, %init_len
  br i1 %ii_more, label %init_loop, label %init_done

init_done:
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  %init_dist = load i64, ptr %distinct_p, align 8
  ; In -noTrace ping-pong mode: depth 1 is in state_arena, depth 2 goes into pong_arena!
  store i64 %init_dist, ptr %level_end_p, align 8
  br i1 %use_pingpong, label %init_set_pong, label %init_print_cnt

init_set_pong:
  store ptr %pong_arena, ptr %cur_dst_arena_p, align 8
  store ptr %ping_arena, ptr %cur_old_arena_p, align 8
  br label %init_print_cnt

init_print_cnt:
  call void @checker_tool_start(i64 2190, i64 0)
  call void @io_write_cstr(i32 1, ptr @.str_finished_init1)
  call void @io_write_i64(i32 1, i64 %init_dist)
  %is_one_init = icmp eq i64 %init_dist, 1
  br i1 %is_one_init, label %init_done_sg, label %init_done_pl

init_done_sg:
  call void @io_write_cstr(i32 1, ptr @.str_finished_init2_sg)
  br label %bfs_setup_seq_cb

init_done_pl:
  call void @io_write_cstr(i32 1, ptr @.str_finished_init2)
  br label %bfs_setup_seq_cb

bfs_setup_seq_cb:
  call void @checker_tool_end(i64 2190)
  ; Pre-populate invariant fields of %SeqCbCtx once before BFS loop
  %sc_p0  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 0
  %sc_p1  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 1
  %sc_p2  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 2
  %sc_p3  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 3
  %sc_p4  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 4
  %sc_p5  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 5
  %sc_p6  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 6
  %sc_p7  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 7
  %sc_p8  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 8
  %sc_p9  = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 9
  %sc_p10 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 10
  %sc_p11 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 11
  %sc_p12 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 12
  %sc_p13 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 13
  %sc_p14 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 14
  %sc_p15 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 15
  %sc_p16 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 16
  %sc_p17 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 17
  %sc_p18 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 18
  %sc_p19 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 19
  %sc_p20 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 20
  %sc_p21 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 21
  %sc_p22 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 22
  %sc_p23 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 23
  %sc_p25 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 25
  %sc_p26 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 26
  %sc_p27 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 27
  %sc_p28 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 28
  %sc_p29 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 29
  %sc_p30 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 30
  %sc_p31 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 31
  %sc_p32 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 32
  %sc_p33 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 33
  %sc_p35 = getelementptr inbounds %SeqCbCtx, ptr %seq_cb_ctx, i32 0, i32 35
  %init_pctrl = load ptr, ptr %par_ctrl_p, align 8
  %init_ppool = load ptr, ptr %par_pool_p, align 8
  %fmap_ptr = select i1 %graph_seq, ptr %fpidx_map, ptr null
  store ptr %scratch_arena, ptr %sc_p0, align 8
  store ptr %mod, ptr %sc_p2, align 8
  store ptr %cfg, ptr %sc_p3, align 8
  store ptr %fpset, ptr %sc_p4, align 8
  store ptr %states_buf, ptr %sc_p5, align 8
  store ptr %perms_arr, ptr %sc_p6, align 8
  store ptr %luts_arr, ptr %sc_p7, align 8
  store ptr %sym_factor, ptr %sc_p8, align 8
  store i64 %num_perms, ptr %sc_p9, align 8
  store ptr %states_gen_p, ptr %sc_p13, align 8
  store ptr %distinct_p, ptr %sc_p14, align 8
  store ptr %max_depth_p, ptr %sc_p15, align 8
  store ptr %violated_sym, ptr %sc_p16, align 8
  store ptr %init_pctrl, ptr %sc_p17, align 8
  store ptr %init_ppool, ptr %sc_p18, align 8
  store i32 %lut_len, ptr %sc_p19, align 4
  store i32 %model_only, ptr %sc_p20, align 4
  store i32 %use_atomic, ptr %sc_p21, align 4
  store i32 0, ptr %sc_p22, align 4
  store i32 %use_pp_i32, ptr %sc_p23, align 4
  store ptr null, ptr %sc_p25, align 8
  store ptr %ac_body, ptr %sc_p26, align 8
  store ptr %view_body, ptr %sc_p27, align 8
  store ptr %fmap_ptr, ptr %sc_p28, align 8
  store ptr %edge_u_buf, ptr %sc_p29, align 8
  store ptr %edge_v_buf, ptr %sc_p30, align 8
  store ptr %alias_body, ptr %sc_p31, align 8
  store ptr %first_err_p, ptr %sc_p32, align 8
  store i32 %has_props_i32, ptr %sc_p33, align 4
  %dt_ptr = select i1 %has_disktr, ptr %disk_trace, ptr null
  store ptr %dt_ptr, ptr %sc_p35, align 8
  ; Enable ping-pong 2x8GB par_pool recycling when -noTrace is active and no liveness/dump needs past levels
  %nt_rec = load i32, ptr @g_no_trace, align 4
  %dd_rec = load ptr, ptr @g_dump_dot_path, align 8
  %dj_rec = load ptr, ptr @g_dump_json_path, align 8
  %r_c1 = icmp ne i32 %nt_rec, 0
  %r_c2 = icmp eq i32 %has_props_i32, 0
  %r_c3 = icmp eq ptr %dd_rec, null
  %r_c4 = icmp eq ptr %dj_rec, null
  %r_c5 = icmp ne ptr %init_pctrl, null
  %r_sfvp = getelementptr inbounds %SymFactor, ptr %sym_factor, i32 0, i32 0
  %r_sfv = load i32, ptr %r_sfvp, align 4
  %r_noperm = icmp sle i64 %num_perms, 0
  %r_iscanon = icmp eq i32 %r_sfv, 2
  %r_c6 = or i1 %r_noperm, %r_iscanon
  %r_a1 = and i1 %r_c1, %r_c2
  %r_a2 = and i1 %r_c3, %r_c4
  %r_a3 = and i1 %r_a1, %r_a2
  %r_a4 = and i1 %r_a3, %r_c5
  %can_pp_rec = and i1 %r_a4, %r_c6
  %can_pp_rec32 = zext i1 %can_pp_rec to i32
  store i32 %can_pp_rec32, ptr @g_can_pp_rec, align 4
  %sc23_v = or i32 %use_pp_i32, %can_pp_rec32
  store i32 %sc23_v, ptr %sc_p23, align 4
  %par_half_p = alloca i32, align 4
  store i32 1, ptr %par_half_p, align 4
  %last_rec_d_p = alloca i32, align 4
  store i32 -1, ptr %last_rec_d_p, align 4
  br label %bfs_loop

; -----------------------------------------------------------------------------
; Main BFS Loop
; -----------------------------------------------------------------------------
bfs_loop:
  %head = load i64, ptr %head_p, align 8
  %cur_dist = load i64, ptr %distinct_p, align 8
  %bfs_more = icmp slt i64 %head, %cur_dist
  br i1 %bfs_more, label %bfs_chk_aot_promote, label %bfs_complete

bfs_chk_aot_promote:
  %aot_ae_v = load i32, ptr %aot_auto_elig_p, align 4
  %aot_ae_b = icmp ne i32 %aot_ae_v, 0
  %aot_ge = icmp sge i64 %cur_dist, 4096
  %aot_p0 = and i1 %aot_ae_b, %aot_ge
  br i1 %aot_p0, label %bfs_chk_aot_tried, label %bfs_maybe_recycle

bfs_chk_aot_tried:
  %aot_tr = load i32, ptr %aot_tried_p, align 4
  %aot_nt = icmp eq i32 %aot_tr, 0
  %ail_len_p = getelementptr inbounds %StateList, ptr %aot_init_list, i32 0, i32 1
  %ail_len = load i64, ptr %ail_len_p, align 8
  %ail_ok = icmp sgt i64 %ail_len, 0
  %aot_go = and i1 %aot_nt, %ail_ok
  br i1 %aot_go, label %bfs_do_aot_promote, label %bfs_maybe_recycle

bfs_do_aot_promote:
  store i32 1, ptr %aot_tried_p, align 4
  %p_cdl_a2 = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %cdl_a2 = load i32, ptr %p_cdl_a2, align 4
  %p_md_a2 = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %md_a2 = load i64, ptr %p_md_a2, align 8
  %aot_rc2 = call i32 @aot_cpu_run(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %aot_init_list, ptr %next_node, ptr %perms_arr, i64 %num_perms, i32 %workers, i32 %cdl_a2, i64 %md_a2)
  %aot_ok_p = icmp sge i32 %aot_rc2, 0
  br i1 %aot_ok_p, label %bfs_aot_exit, label %bfs_maybe_recycle

bfs_aot_exit:
  %pc_ex = load ptr, ptr %par_ctrl_p, align 8
  %has_pc_ex = icmp ne ptr %pc_ex, null
  br i1 %has_pc_ex, label %bfs_aot_shut, label %bfs_aot_ret
bfs_aot_shut:
  call void @checker_par_shutdown_workers(ptr %pc_ex, ptr %pids_arr, ptr %cur_gen_p, ptr %workers_forked_p, ptr %actual_spawned_p, i32 %workers)
  br label %bfs_aot_ret
bfs_aot_ret:
  call void @io_flush_all()
  ret i32 %aot_rc2

bfs_maybe_recycle:
  br i1 %can_pp_rec, label %bfs_chk_rec_d, label %bfs_dispatch

bfs_chk_rec_d:
  ; Only ping-pong recycle on parallel levels (frontier >= 64), where 100% of the
  ; next frontier is produced by this level into one 8 GB half of par_pool.
  %rec_front = sub i64 %cur_dist, %head
  %rec_is_par = icmp sge i64 %rec_front, 64
  br i1 %rec_is_par, label %bfs_do_recycle, label %bfs_dispatch

bfs_do_recycle:
  %ph_cur = load i32, ptr %par_half_p, align 4
  %ph_nxt = xor i32 %ph_cur, 1
  store i32 %ph_nxt, ptr %par_half_p, align 4
  %ph_hi = icmp ne i32 %ph_cur, 0
  %ph_base = select i1 %ph_hi, i64 34359738368, i64 0
  %pc_pu_r = getelementptr inbounds %ParCtrl, ptr %init_pctrl, i32 0, i32 7
  store i64 %ph_base, ptr %pc_pu_r, align 8
  %pwa_u_r = getelementptr inbounds %Arena, ptr %parent_w_arena, i32 0, i32 1
  store i64 4194304, ptr %pwa_u_r, align 8
  br label %bfs_dispatch

bfs_dispatch:
  %frontier = sub i64 %cur_dist, %head
  ; Lazy worker fork threshold: only use parallel workers when frontier >= 64
  %big_front = icmp sge i64 %frontier, 64
  %has_nxt_par = icmp ne ptr %next_node, null
  %par_c1 = and i1 %is_par, %big_front
  %do_par = and i1 %par_c1, %has_nxt_par
  br i1 %do_par, label %bfs_parallel_level, label %bfs_pop

; -----------------------------------------------------------------------------
; Persistent Multi-Core Level-Synchronous Parallel BFS (lazy fork on first big level!)
; -----------------------------------------------------------------------------
bfs_parallel_level:
  %pc = load ptr, ptr %par_ctrl_p, align 8
  %pf = load ptr, ptr %par_front_p, align 8
  %po = load ptr, ptr %par_out_p, align 8
  %pp = load ptr, ptr %par_pool_p, align 8
  %p_sb_data_par = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %sb_data_par = load ptr, ptr %p_sb_data_par, align 8

  ; Lazy fork W-1 persistent workers on the first level with frontier >= 64
  %wf_now = load i32, ptr %workers_forked_p, align 4
  %need_fork = icmp eq i32 %wf_now, 0
  br i1 %need_fork, label %lazy_spawn_pool, label %par_publish

lazy_spawn_pool:
  call void @io_flush_all()
  %w_sub1_32 = sub i32 %workers, 1
  %w_sub1 = sext i32 %w_sub1_32 to i64
  br label %spawn_loop

spawn_loop:
  %swi = phi i64 [ 0, %lazy_spawn_pool ], [ %swi_next, %spawn_parent ]
  %spid = call i32 @sys_fork()
  %s_is_child = icmp eq i32 %spid, 0
  br i1 %s_is_child, label %spawn_child, label %spawn_parent

spawn_child:
  %wid64 = add i64 %swi, 1
  %wid32 = trunc i64 %wid64 to i32
  call void @checker_par_worker_loop(
      i32 %wid32,
      ptr %mod, ptr %cfg, ptr %next_node,
      ptr %fpset, ptr %pf,
      ptr %pc, ptr %po, ptr %pp,
      ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms,
      ptr %scratch_arena)
  unreachable

spawn_parent:
  %spid_slot = getelementptr inbounds i32, ptr %pids_arr, i64 %swi
  store i32 %spid, ptr %spid_slot, align 4
  %fork_ok = icmp sgt i32 %spid, 0
  %as0 = load i32, ptr %actual_spawned_p, align 4
  %as_inc = zext i1 %fork_ok to i32
  %as1 = add i32 %as0, %as_inc
  store i32 %as1, ptr %actual_spawned_p, align 4
  %swi_next = add i64 %swi, 1
  %spawn_more = icmp slt i64 %swi_next, %w_sub1
  br i1 %spawn_more, label %spawn_loop, label %spawn_done

spawn_done:
  store i32 1, ptr %workers_forked_p, align 4
  br label %par_publish

par_publish:
  %front_oom = icmp sgt i64 %frontier, 536870912
  br i1 %front_oom, label %exit_oom, label %par_publish_copy

par_publish_copy:
  ; Publish current frontier slice into MAP_SHARED par_front_states (reload states_buf->data in case rf_keep_push grew it!)
  %sb_pub_data = load ptr, ptr %states_buf, align 8
  %front_src = getelementptr inbounds ptr, ptr %sb_pub_data, i64 %head
  %front_bytes = shl i64 %frontier, 3
  call ptr @rt_memcpy(ptr %pf, ptr %front_src, i64 %front_bytes)

  ; Initialize per-level fields in %ParCtrl (with dynamic W_eff = clamp(front_len / 16, 2, W))
  %pc_nidx  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 0
  %pc_gen   = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 1
  %pc_ocnt  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 2
  %pc_ecod  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 3
  %pc_esym  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 4
  %pc_epid  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 5
  %pc_est   = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 6
  %pc_lgen  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 8
  %pc_actw  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 9
  %pc_dcnt  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 10
  %pc_flen  = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 11
  %pc_fbase = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 12
  %pc_fpfull = getelementptr inbounds %ParCtrl, ptr %pc, i32 0, i32 14
  %f_div16  = ashr i64 %frontier, 4
  %f_d32    = trunc i64 %f_div16 to i32
  %w_lt2    = icmp slt i32 %f_d32, 2
  %w_c1     = select i1 %w_lt2, i32 2, i32 %f_d32
  %w_gtw    = icmp sgt i32 %w_c1, %workers
  %w_eff    = select i1 %w_gtw, i32 %workers, i32 %w_c1
  store i64 0, ptr %pc_nidx, align 8
  store i64 0, ptr %pc_gen, align 8
  store i64 0, ptr %pc_ocnt, align 8
  store i32 0, ptr %pc_ecod, align 4
  store i32 0, ptr %pc_esym, align 4
  store i64 -1, ptr %pc_epid, align 8
  store ptr null, ptr %pc_est, align 8
  store i32 %w_eff, ptr %pc_actw, align 4
  store i64 0, ptr %pc_dcnt, align 8
  store i64 %frontier, ptr %pc_flen, align 8
  store i64 %head, ptr %pc_fbase, align 8
  store i32 0, ptr %pc_fpfull, align 4

  ; Wake persistent workers via release store on i32 level_gen + Darwin futex wake_all!
  %g_prev = load i32, ptr %cur_gen_p, align 4
  %g_next = add i32 %g_prev, 1
  store i32 %g_next, ptr %cur_gen_p, align 4
  store atomic i32 %g_next, ptr %pc_lgen release, align 4
  %wake_rc = call i32 @sys_ulock_wake_all(ptr %pc_lgen)

  ; Parent participates as worker 0!
  call void @checker_par_do_level(
      ptr %mod, ptr %cfg, ptr %next_node,
      ptr %fpset, ptr %pf,
      ptr %pc, ptr %po, ptr %pp,
      ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms,
      ptr %scratch_arena, ptr %parent_w_arena)

  ; Wait for all actually-spawned persistent workers to complete this level
  %need_done32 = load i32, ptr %actual_spawned_p, align 4
  %need_done = sext i32 %need_done32 to i64
  br label %barrier_spin

barrier_spin:
  %bspins = phi i32 [ 0, %par_publish_copy ], [ %bspins_n, %barrier_pause ], [ 0, %barrier_yield ]
  %cur_done = load atomic i64, ptr %pc_dcnt acquire, align 8
  %all_done = icmp sge i64 %cur_done, %need_done
  br i1 %all_done, label %par_collect, label %barrier_chk_spin

barrier_chk_spin:
  %b_many = icmp sge i32 %bspins, 256
  br i1 %b_many, label %barrier_yield, label %barrier_pause

barrier_pause:
  call void @sys_sched_yield()
  %bspins_n = add i32 %bspins, 1
  br label %barrier_spin

barrier_yield:
  call void @sys_sched_yield()
  br label %barrier_spin

par_collect:
  ; Check fatal/real error codes (12=invariant, 11=deadlock, 75/76, 152=OOM) BEFORE fp_full
  ; so a concurrent mid-level shared_fpset overflow can never mask a violation.
  %ecode_pre = load i32, ptr %pc_ecod, align 4
  %has_real_err = icmp ne i32 %ecode_pre, 0
  br i1 %has_real_err, label %par_collect_ok, label %par_chk_fp_full

par_chk_fp_full:
  %fpfull_pre = load atomic i32, ptr %pc_fpfull acquire, align 4
  %is_fp_full = icmp ne i32 %fpfull_pre, 0
  br i1 %is_fp_full, label %par_retry_fp_full, label %par_collect_ok

par_retry_fp_full:
  call void @checker_par_shutdown_workers(ptr %pc, ptr %pids_arr, ptr %cur_gen_p, ptr %workers_forked_p, ptr %actual_spawned_p, i32 %workers)
  ; Preserve all valid d+1 states already discovered by workers before fp_full
  %rf_oc_raw = load i64, ptr %pc_ocnt, align 8
  %rf_oc_hi = icmp sgt i64 %rf_oc_raw, 536870912
  %rf_oc = select i1 %rf_oc_hi, i64 536870912, i64 %rf_oc_raw
  %rf_has_o = icmp sgt i64 %rf_oc, 0
  br i1 %rf_has_o, label %rf_keep_loop, label %rf_grow_fp

rf_keep_loop:
  %rf_ki = phi i64 [ 0, %par_retry_fp_full ], [ %rf_ki_n, %rf_keep_cont ]
  %rf_oslot = getelementptr inbounds ptr, ptr %po, i64 %rf_ki
  %rf_ost = load ptr, ptr %rf_oslot, align 8
  %rf_onull = icmp eq ptr %rf_ost, null
  br i1 %rf_onull, label %rf_keep_cont, label %rf_keep_push

rf_keep_push:
  %rf_dc = load i64, ptr %distinct_p, align 8
  %rf_push = call i32 @buf_push_ptr(ptr %states_buf, ptr %rf_ost)
  %rf_perr = icmp slt i32 %rf_push, 0
  br i1 %rf_perr, label %exit_oom, label %rf_keep_upd

rf_keep_upd:
  %rf_dn = add i64 %rf_dc, 1
  store i64 %rf_dn, ptr %distinct_p, align 8
  %rf_p_od = getelementptr inbounds %State, ptr %rf_ost, i32 0, i32 2
  %rf_od32 = load i32, ptr %rf_p_od, align 4
  %rf_od64 = sext i32 %rf_od32 to i64
  %rf_md_cur = load i64, ptr %max_depth_p, align 8
  %rf_od_gt = icmp sgt i64 %rf_od64, %rf_md_cur
  %rf_md_nxt = select i1 %rf_od_gt, i64 %rf_od64, i64 %rf_md_cur
  store i64 %rf_md_nxt, ptr %max_depth_p, align 8
  br label %rf_keep_cont

rf_keep_cont:
  %rf_ki_n = add i64 %rf_ki, 1
  %rf_kmore = icmp slt i64 %rf_ki_n, %rf_oc
  br i1 %rf_kmore, label %rf_keep_loop, label %rf_grow_fp

rf_grow_fp:
  %rf_has_sym = icmp sgt i64 %num_perms, 0
  %rf_sfvp = getelementptr inbounds %SymFactor, ptr %sym_factor, i32 0, i32 0
  %rf_sfv = load i32, ptr %rf_sfvp, align 4
  %rf_nc = icmp ne i32 %rf_sfv, 2
  %rf_use_orb = and i1 %rf_has_sym, %rf_nc
  br i1 %rf_use_orb, label %rf_grow_orb, label %rf_grow_plain

rf_grow_plain:
  %rf_grc = call i32 @fp_set_grow_shared(ptr %fpset)
  %rf_gerr = icmp slt i32 %rf_grc, 0
  br i1 %rf_gerr, label %exit_oom, label %lazy_spawn_pool

rf_grow_orb:
  ; Under orbit-insertion SYMMETRY, checker_par_sym_insert may leave an orphaned min_fp
  ; if the table filled mid-orbit. Reset-grow and rebuild cleanly from states_buf[0..distinct-1].
  %rf_ogrc = call i32 @fp_set_reset_grow_shared(ptr %fpset)
  %rf_ogerr = icmp slt i32 %rf_ogrc, 0
  br i1 %rf_ogerr, label %exit_oom, label %rf_rb_init

rf_rb_init:
  %rf_tot_dist = load i64, ptr %distinct_p, align 8
  %rf_rb_empty = icmp sle i64 %rf_tot_dist, 0
  br i1 %rf_rb_empty, label %lazy_spawn_pool, label %rf_rb_prep

rf_rb_prep:
  %rf_sb_data = load ptr, ptr %p_sb_data_par, align 8
  %rf_pvb = load ptr, ptr @g_par_view_body, align 8
  %rf_has_pvb = icmp ne ptr %rf_pvb, null
  %rf_fpc_p = getelementptr inbounds %FpSet, ptr %fpset, i32 0, i32 2
  %rf_sc_up = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  br label %rf_rb_loop

rf_rb_loop:
  %rf_ri = phi i64 [ 0, %rf_rb_prep ], [ %rf_ri_n, %rf_rb_cont ]
  %rf_st_p = getelementptr inbounds ptr, ptr %rf_sb_data, i64 %rf_ri
  %rf_st = load ptr, ptr %rf_st_p, align 8
  br i1 %rf_has_pvb, label %rf_rb_view, label %rf_rb_raw

rf_rb_view:
  %rf_su = load i64, ptr %rf_sc_up, align 8
  call void @checker_init_env(ptr %rf_vo_env, ptr %mod, ptr %rf_st)
  %rf_vv = call ptr @eval_expr(ptr %scratch_arena, ptr %rf_vo_env, ptr %rf_pvb)
  %rf_vv_ok = icmp ne ptr %rf_vv, null
  br i1 %rf_vv_ok, label %rf_rb_vok, label %rf_rb_vfb

rf_rb_vfb:
  call void @eval_clear_state_cache()
  store i64 %rf_su, ptr %rf_sc_up, align 8
  %rf_fb_fpp = getelementptr inbounds %State, ptr %rf_st, i32 0, i32 3
  %rf_fb_fp = load i64, ptr %rf_fb_fpp, align 8
  %rf_fb_rc = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %rf_fb_fp)
  %rf_fb_full = icmp slt i32 %rf_fb_rc, 0
  br i1 %rf_fb_full, label %rf_grow_orb, label %rf_rb_cont

rf_rb_vok:
  store ptr %rf_vv, ptr %rf_vo_sl, align 8
  %rf_vs0 = getelementptr inbounds %State, ptr %rf_vo_st, i32 0, i32 0
  store ptr %rf_vo_sl, ptr %rf_vs0, align 8
  %rf_vs1 = getelementptr inbounds %State, ptr %rf_vo_st, i32 0, i32 1
  store i32 1, ptr %rf_vs1, align 4
  %rf_vs2 = getelementptr inbounds %State, ptr %rf_vo_st, i32 0, i32 2
  store i32 0, ptr %rf_vs2, align 4
  %rf_vs3 = getelementptr inbounds %State, ptr %rf_vo_st, i32 0, i32 3
  store i64 0, ptr %rf_vs3, align 8
  %rf_vs4 = getelementptr inbounds %State, ptr %rf_vo_st, i32 0, i32 4
  store i64 -1, ptr %rf_vs4, align 8
  %rf_vo_fp0 = call i64 @state_fp(ptr %rf_vo_st)
  %rf_vo_rc = call i32 @checker_par_sym_insert(ptr %scratch_arena, ptr %fpset, ptr %rf_vo_st, i64 %rf_vo_fp0, ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms, ptr %rf_ins_cnt_p)
  %rf_vo_add = load i64, ptr %rf_ins_cnt_p, align 8
  call void @eval_clear_state_cache()
  store i64 %rf_su, ptr %rf_sc_up, align 8
  %rf_vo_full = icmp slt i32 %rf_vo_rc, 0
  br i1 %rf_vo_full, label %rf_grow_orb, label %rf_rb_vchk

rf_rb_vchk:
  %rf_vo_new = icmp eq i32 %rf_vo_rc, 1
  br i1 %rf_vo_new, label %rf_rb_vacc, label %rf_rb_cont

rf_rb_vacc:
  %rf_vc0 = load i64, ptr %rf_fpc_p, align 8
  %rf_vc1 = add i64 %rf_vc0, %rf_vo_add
  store i64 %rf_vc1, ptr %rf_fpc_p, align 8
  br label %rf_rb_cont

rf_rb_raw:
  %rf_r_fpp = getelementptr inbounds %State, ptr %rf_st, i32 0, i32 3
  %rf_r_fp0 = load i64, ptr %rf_r_fpp, align 8
  %rf_r_rc = call i32 @checker_par_sym_insert(ptr %scratch_arena, ptr %fpset, ptr %rf_st, i64 %rf_r_fp0, ptr %perms_arr, ptr %luts_arr, i32 %lut_len, i32 %model_only, ptr %sym_factor, i64 %num_perms, ptr %rf_ins_cnt_p)
  %rf_r_add = load i64, ptr %rf_ins_cnt_p, align 8
  %rf_r_full = icmp slt i32 %rf_r_rc, 0
  br i1 %rf_r_full, label %rf_grow_orb, label %rf_rb_rchk

rf_rb_rchk:
  %rf_r_new = icmp eq i32 %rf_r_rc, 1
  br i1 %rf_r_new, label %rf_rb_racc, label %rf_rb_cont

rf_rb_racc:
  %rf_rc0 = load i64, ptr %rf_fpc_p, align 8
  %rf_rc1 = add i64 %rf_rc0, %rf_r_add
  store i64 %rf_rc1, ptr %rf_fpc_p, align 8
  br label %rf_rb_cont

rf_rb_cont:
  %rf_ri_n = add nuw nsw i64 %rf_ri, 1
  %rf_rmore = icmp slt i64 %rf_ri_n, %rf_tot_dist
  br i1 %rf_rmore, label %rf_rb_loop, label %lazy_spawn_pool

par_collect_ok:
  ; Accumulate generated state count
  %pgen = load i64, ptr %pc_gen, align 8
  %g_old = load i64, ptr %states_gen_p, align 8
  %g_new = add i64 %g_old, %pgen
  store i64 %g_new, ptr %states_gen_p, align 8

  ; Append all newly discovered states from par_out_states into states_buf (clamped to 33554432!)
  %ocnt_raw = load i64, ptr %pc_ocnt, align 8
  %ocnt_hi = icmp sgt i64 %ocnt_raw, 536870912
  %ocnt = select i1 %ocnt_hi, i64 536870912, i64 %ocnt_raw
  %err_st_ptr = load ptr, ptr %pc_est, align 8
  store i64 -1, ptr %err_st_idx_p, align 8
  %has_out = icmp sgt i64 %ocnt, 0
  br i1 %has_out, label %collect_loop, label %par_check_err

collect_loop:
  %oi = phi i64 [ 0, %par_collect_ok ], [ %oi_next, %collect_cont ]
  %oslot = getelementptr inbounds ptr, ptr %po, i64 %oi
  %ost = load ptr, ptr %oslot, align 8
  %ost_null = icmp eq ptr %ost, null
  br i1 %ost_null, label %collect_cont, label %collect_push

collect_push:
  %d_cur = load i64, ptr %distinct_p, align 8
  %opush = call i32 @buf_push_ptr(ptr %states_buf, ptr %ost)
  %opush_err = icmp slt i32 %opush, 0
  br i1 %opush_err, label %exit_oom, label %collect_upd

collect_upd:
  %d_nxt = add i64 %d_cur, 1
  store i64 %d_nxt, ptr %distinct_p, align 8
  %p_od = getelementptr inbounds %State, ptr %ost, i32 0, i32 2
  %od32 = load i32, ptr %p_od, align 4
  %od64 = sext i32 %od32 to i64
  %md_cur = load i64, ptr %max_depth_p, align 8
  %od_gt = icmp sgt i64 %od64, %md_cur
  %md_nxt = select i1 %od_gt, i64 %od64, i64 %md_cur
  store i64 %md_nxt, ptr %max_depth_p, align 8
  %is_est = icmp eq ptr %ost, %err_st_ptr
  br i1 %is_est, label %mark_est_idx, label %collect_cont

mark_est_idx:
  store i64 %d_cur, ptr %err_st_idx_p, align 8
  br label %collect_cont

collect_cont:
  %oi_next = add i64 %oi, 1
  %oi_more = icmp slt i64 %oi_next, %ocnt
  br i1 %oi_more, label %collect_loop, label %par_check_err

par_check_err:
  %ecode = load i32, ptr %pc_ecod, align 4
  %is_ok = icmp eq i32 %ecode, 0
  br i1 %is_ok, label %par_advance, label %par_handle_err

par_advance:
  ; Grow shared FpSet at level barrier when load factor >= 70% (all workers parked!)
  %fp_cap_p = getelementptr inbounds %FpSet, ptr %fpset, i32 0, i32 1
  %fp_cnt_p = getelementptr inbounds %FpSet, ptr %fpset, i32 0, i32 2
  %fp_cap = load i64, ptr %fp_cap_p, align 8
  %fp_cnt = load i64, ptr %fp_cnt_p, align 8
  %c10 = mul i64 %fp_cnt, 10
  %k7  = mul i64 %fp_cap, 7
  %need_fp_grow = icmp sge i64 %c10, %k7
  br i1 %need_fp_grow, label %par_grow_fp, label %par_adv_done

par_grow_fp:
  ; Shut down persistent workers BEFORE growing MAP_SHARED fpset so re-forked workers inherit the new mapping!
  call void @checker_par_shutdown_workers(ptr %pc, ptr %pids_arr, ptr %cur_gen_p, ptr %workers_forked_p, ptr %actual_spawned_p, i32 %workers)
  %fpg_rc = call i32 @fp_set_grow_shared(ptr %fpset)
  %fpg_err = icmp slt i32 %fpg_rc, 0
  br i1 %fpg_err, label %exit_oom, label %par_adv_done

par_adv_done:
  store i64 %cur_dist, ptr %head_p, align 8
  br label %bfs_loop

par_handle_err:
  %is_e12 = icmp eq i32 %ecode, 12
  br i1 %is_e12, label %par_err_12, label %par_chk_11

par_err_12:
  %pe_sym = load i32, ptr %pc_esym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %pe_sym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %est_idx0 = load i64, ptr %err_st_idx_p, align 8
  %est_neg = icmp slt i64 %est_idx0, 0
  %est_has_p = icmp ne ptr %err_st_ptr, null
  %est_push = and i1 %est_neg, %est_has_p
  br i1 %est_push, label %par_err_12_push, label %par_err_12_print

par_err_12_push:
  call i32 @buf_push_ptr(ptr %states_buf, ptr %err_st_ptr)
  %p12_sblp = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 1
  %p12_sbl = load i64, ptr %p12_sblp, align 8
  %p12_sbc = ashr i64 %p12_sbl, 3
  %p12_idx_p = sub i64 %p12_sbc, 1
  br label %par_err_12_print

par_err_12_print:
  %est_idx = phi i64 [ %est_idx0, %par_err_12 ], [ %p12_idx_p, %par_err_12_push ]
  %sb_d12 = load ptr, ptr %p_sb_data_par, align 8
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_d12, i64 %est_idx)
  %p12_g = load i64, ptr %states_gen_p, align 8
  %p12_d = load i64, ptr %distinct_p, align 8
  %p12_m = load i64, ptr %max_depth_p, align 8
  %p12_q0 = sub i64 %p12_d, %cur_dist
  %p12_qn = icmp slt i64 %p12_q0, 0
  %p12_q = select i1 %p12_qn, i64 0, i64 %p12_q0
  call void @checker_print_stats(i64 %p12_g, i64 %p12_d, i64 %p12_q, i64 %p12_m)
  br label %exit_12

par_chk_11:
  %is_e11 = icmp eq i32 %ecode, 11
  br i1 %is_e11, label %par_err_11, label %par_chk_75

par_err_11:
  call void @checker_tool_start(i64 2114, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @checker_tool_end(i64 2114)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %sb_d11 = load ptr, ptr %p_sb_data_par, align 8
  %dl_idx = load i64, ptr %pc_epid, align 8
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_d11, i64 %dl_idx)
  %p11_g = load i64, ptr %states_gen_p, align 8
  %p11_d = load i64, ptr %distinct_p, align 8
  %p11_m = load i64, ptr %max_depth_p, align 8
  %p11_q = sub i64 %p11_d, %cur_dist
  call void @checker_print_stats(i64 %p11_g, i64 %p11_d, i64 %p11_q, i64 %p11_m)
  br label %exit_11

par_chk_75:
  %is_e75 = icmp eq i32 %ecode, 75
  br i1 %is_e75, label %exit_75, label %par_chk_76

par_chk_76:
  %is_e76 = icmp eq i32 %ecode, 76
  br i1 %is_e76, label %exit_76, label %exit_oom

bfs_pop:
  %p_sb_data = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %sb_data = load ptr, ptr %p_sb_data, align 8
  ; Prefetch states_buf[head + 2]
  %seq_pf_idx = add i64 %head, 2
  %seq_pf_ok = icmp slt i64 %seq_pf_idx, %cur_dist
  br i1 %seq_pf_ok, label %do_seq_pf, label %bfs_pop_load

do_seq_pf:
  %seq_pf_slot = getelementptr inbounds ptr, ptr %sb_data, i64 %seq_pf_idx
  %seq_pf_st = load ptr, ptr %seq_pf_slot, align 8
  call void @llvm.prefetch.p0(ptr %seq_pf_st, i32 0, i32 3, i32 1)
  br label %bfs_pop_load

bfs_pop_load:
  %cur_slot = getelementptr inbounds ptr, ptr %sb_data, i64 %head
  %cur_st = load ptr, ptr %cur_slot, align 8
  %p_cur_fp_s = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 3
  %cur_fp_s = load i64, ptr %p_cur_fp_s, align 8

  %p_cur_depth = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 2
  %cur_depth32 = load i32, ptr %p_cur_depth, align 4
  %cur_depth = sext i32 %cur_depth32 to i64
  store i64 %cur_depth, ptr @g_stat_level, align 8

  ; Respect -depth N limit if configured (> 0)
  %has_depth_lim = icmp sgt i64 %cfg_max_depth, 0
  %at_depth_lim  = icmp sge i64 %cur_depth, %cfg_max_depth
  %skip_depth    = and i1 %has_depth_lim, %at_depth_lim
  br i1 %skip_depth, label %mark_unexp, label %bfs_check_next_node

mark_unexp:
  %fu0 = load i64, ptr %first_unexp_p, align 8
  %fu_neg = icmp slt i64 %fu0, 0
  %fu1 = select i1 %fu_neg, i64 %head, i64 %fu0
  store i64 %fu1, ptr %first_unexp_p, align 8
  br label %bfs_advance

bfs_check_next_node:
  %no_next_node = icmp eq ptr %next_node, null
  br i1 %no_next_node, label %check_deadlock_no_succ, label %bfs_eval_next

bfs_eval_next:
  %nxt_depth64 = add i64 %cur_depth, 1
  %cur_dst_a = load ptr, ptr %cur_dst_arena_p, align 8
  store ptr %cur_dst_a, ptr %sc_p1, align 8
  store i64 %head, ptr %sc_p10, align 8
  store i64 %cur_fp_s, ptr %sc_p11, align 8
  store i64 %nxt_depth64, ptr %sc_p12, align 8
  store i32 0, ptr %sc_p22, align 4
  store ptr %cur_st, ptr %sc_p25, align 8

  %seq_nsucc = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %next_node, ptr %cur_st, ptr @checker_seq_next_cb, ptr %seq_cb_ctx)
  %stop_rc = load i32, ptr %sc_p22, align 4
  %has_stop = icmp ne i32 %stop_rc, 0
  br i1 %has_stop, label %seq_handle_stop, label %seq_chk_eval_rc

seq_handle_stop:
  %st_is12 = icmp eq i32 %stop_rc, 12
  br i1 %st_is12, label %succ_inv_violated, label %seq_st_112

seq_st_112:
  %st_is112 = icmp eq i32 %stop_rc, 112
  br i1 %st_is112, label %succ_act_prop_violated, label %seq_st_75

seq_st_75:
  %st_is75 = icmp eq i32 %stop_rc, 75
  br i1 %st_is75, label %exit_75, label %seq_st_76

seq_st_76:
  %st_is76 = icmp eq i32 %stop_rc, 76
  br i1 %st_is76, label %exit_76, label %exit_oom

seq_chk_eval_rc:
  %ne_err = icmp slt i64 %seq_nsucc, 0
  br i1 %ne_err, label %err_next_eval, label %bfs_check_succs

err_next_eval:
  call void @io_write_cstr(i32 2, ptr @.str_err_next_eval)
  br label %exit_75

bfs_check_succs:
  %zero_succs = icmp eq i64 %seq_nsucc, 0
  br i1 %zero_succs, label %check_deadlock_no_succ, label %bfs_advance

check_deadlock_no_succ:
  %dl_enabled = icmp ne i32 %check_deadlock, 0
  br i1 %dl_enabled, label %deadlock_found, label %bfs_advance

deadlock_found:
  call void @checker_tool_start(i64 2114, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @checker_tool_end(i64 2114)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  br i1 %use_pingpong, label %dl_no_trace_st, label %dl_full_trace

dl_no_trace_st:
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %cur_depth)
  call void @io_write_cstr(i32 1, ptr @.str_state_action)
  call void @state_print(ptr %mod, ptr %cur_st)
  call void @io_write_nl(i32 1)
  br label %dl_print_stats

dl_full_trace:
  %sb_data_dl = load ptr, ptr %p_sb_data, align 8
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_data_dl, i64 %head)
  br label %dl_print_stats

dl_print_stats:
  br i1 %has_cont, label %dl_cont_mode, label %dl_stop_mode

dl_cont_mode:
  %dfe0 = load i32, ptr %first_err_p, align 4
  %dno_fe = icmp eq i32 %dfe0, 0
  %dfe1 = select i1 %dno_fe, i32 11, i32 %dfe0
  store i32 %dfe1, ptr %first_err_p, align 4
  br label %bfs_advance

dl_stop_mode:
  %dl_gen   = load i64, ptr %states_gen_p, align 8
  %dl_dist  = load i64, ptr %distinct_p, align 8
  %dl_depth = load i64, ptr %max_depth_p, align 8
  %dl_h1    = add i64 %head, 1
  %dl_qleft = sub i64 %dl_dist, %dl_h1
  call void @checker_print_stats(i64 %dl_gen, i64 %dl_dist, i64 %dl_qleft, i64 %dl_depth)
  br label %exit_11

succ_act_prop_violated:
  %vsym_ap_v = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %vsym_ap_v)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %ap_sd1 = load i64, ptr %distinct_p, align 8
  %ap_sg1 = load i64, ptr %states_gen_p, align 8
  %ap_md1 = load i64, ptr %max_depth_p, align 8
  %ap_sbd = load ptr, ptr %p_sb_data, align 8
  %ap_sblp = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 1
  %ap_sbl = load i64, ptr %ap_sblp, align 8
  %ap_sbc = ashr i64 %ap_sbl, 3
  %ap_sd0 = sub i64 %ap_sbc, 1
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %ap_sbd, i64 %ap_sd0)
  %ap_vh1 = add i64 %head, 1
  %ap_q0 = sub i64 %ap_sd1, %ap_vh1
  %ap_qneg = icmp slt i64 %ap_q0, 0
  %ap_qleft = select i1 %ap_qneg, i64 0, i64 %ap_q0
  call void @checker_print_stats(i64 %ap_sg1, i64 %ap_sd1, i64 %ap_qleft, i64 %ap_md1)
  br label %exit_13

succ_inv_violated:
  %vsym_s = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym_s)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %sd1_v = load i64, ptr %distinct_p, align 8
  %sg1_v = load i64, ptr %states_gen_p, align 8
  %md1_v = load i64, ptr %max_depth_p, align 8
  %sb_data_v = load ptr, ptr %p_sb_data, align 8
  %sb_len_pv = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 1
  %sb_len_v = load i64, ptr %sb_len_pv, align 8
  %sb_cnt_v = ashr i64 %sb_len_v, 3
  %sd0_v = sub i64 %sb_cnt_v, 1
  br i1 %use_pingpong, label %inv_no_trace_st, label %inv_full_trace

inv_no_trace_st:
  %vs_slot = getelementptr inbounds ptr, ptr %sb_data_v, i64 %sd0_v
  %vs_st = load ptr, ptr %vs_slot, align 8
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %nxt_depth64)
  call void @io_write_cstr(i32 1, ptr @.str_state_action)
  call void @state_print(ptr %mod, ptr %vs_st)
  call void @io_write_nl(i32 1)
  br label %inv_print_stats

inv_full_trace:
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_data_v, i64 %sd0_v)
  br label %inv_print_stats

inv_print_stats:
  %vh1 = add i64 %head, 1
  %vq0 = sub i64 %sd1_v, %vh1
  %vqneg = icmp slt i64 %vq0, 0
  %vqleft = select i1 %vqneg, i64 0, i64 %vq0
  call void @checker_print_stats(i64 %sg1_v, i64 %sd1_v, i64 %vqleft, i64 %md1_v)
  br label %exit_12

bfs_advance:
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  %head_next = add i64 %head, 1
  store i64 %head_next, ptr %head_p, align 8
  ; In -noTrace ping-pong mode: when head_next reaches level_end, reset old arena & swap!
  br i1 %use_pingpong, label %pp_chk_level, label %bfs_loop

pp_chk_level:
  %cur_lend = load i64, ptr %level_end_p, align 8
  %at_lend = icmp eq i64 %head_next, %cur_lend
  br i1 %at_lend, label %pp_swap, label %bfs_loop

pp_swap:
  %old_a = load ptr, ptr %cur_old_arena_p, align 8
  %dst_a = load ptr, ptr %cur_dst_arena_p, align 8
  call void @arena_reset(ptr %old_a)
  store ptr %dst_a, ptr %cur_old_arena_p, align 8
  store ptr %old_a, ptr %cur_dst_arena_p, align 8
  %new_lend = load i64, ptr %distinct_p, align 8
  store i64 %new_lend, ptr %level_end_p, align 8
  br label %bfs_loop

; -----------------------------------------------------------------------------
; Completion & Exit Paths
; -----------------------------------------------------------------------------
bfs_complete:
  ; Release BFS-only fingerprint set and parallel frontier buffers immediately before graph pass & liveness
  call void @fp_set_free(ptr %fpset)
  %bf_pfront = load ptr, ptr %par_front_p, align 8
  %bf_has_pf = icmp ne ptr %bf_pfront, null
  br i1 %bf_has_pf, label %bf_unmap_pf, label %bf_chk_po

bf_unmap_pf:
  call i32 @sys_munmap(ptr %bf_pfront, i64 4294967296)
  store ptr null, ptr %par_front_p, align 8
  br label %bf_chk_po

bf_chk_po:
  %bf_pout = load ptr, ptr %par_out_p, align 8
  %bf_has_po = icmp ne ptr %bf_pout, null
  br i1 %bf_has_po, label %bf_unmap_po, label %bf_complete_go

bf_unmap_po:
  call i32 @sys_munmap(ptr %bf_pout, i64 4294967296)
  store ptr null, ptr %par_out_p, align 8
  br label %bf_complete_go

bf_complete_go:
  %not_par_tr = xor i1 %use_pingpong, true
  %fin_gen   = load i64, ptr %states_gen_p, align 8
  %fin_dist  = load i64, ptr %distinct_p, align 8
  %fin_depth = load i64, ptr %max_depth_p, align 8
  %p_sb_fin  = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %sb_fin    = load ptr, ptr %p_sb_fin, align 8
  br i1 %graph_post, label %do_graph_post, label %after_graph_post

do_graph_post:
  %gp_rc = call i32 @checker_graph_pass_par(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %alias_body, ptr %next_node, ptr %states_buf, i64 %fin_dist, ptr %fpidx_map, ptr %edge_u_buf, ptr %edge_v_buf, i32 %workers)
  %gp_viol = icmp ne i32 %gp_rc, 0
  br i1 %gp_viol, label %gp_failed, label %after_graph_post

gp_failed:
  %gp_is75 = icmp eq i32 %gp_rc, 75
  br i1 %gp_is75, label %exit_75, label %gp_failed_12

gp_failed_12:
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_13

after_graph_post:
  %eu_fin    = load ptr, ptr %eu0, align 8
  %ev_fin    = load ptr, ptr %ev0, align 8
  %eu_bytes  = load i64, ptr %eu1, align 8
  %num_edges = ashr i64 %eu_bytes, 2

  ; 0. Write full-state checkpoint if -checkpoint <path> was requested
  %ckpt_path = load ptr, ptr @g_ckpt_path, align 8
  %has_ckpt = icmp ne ptr %ckpt_path, null
  %ckpt_ok = and i1 %has_ckpt, %not_par_tr
  br i1 %ckpt_ok, label %do_ckpt, label %chk_dump_pre

do_ckpt:
  %fu_fin = load i64, ptr %first_unexp_p, align 8
  %has_fu = icmp sge i64 %fu_fin, 0
  %res_head = select i1 %has_fu, i64 %fu_fin, i64 %fin_dist
  call void @checker_write_checkpoint(ptr %ckpt_path, ptr %sb_fin, i64 %fin_dist, i64 %res_head, i64 %fin_gen, i64 %fin_depth)
  br label %chk_dump_pre

chk_dump_pre:
  ; 1. Dump Graphviz DOT / JSON state graph if -dump dot/json <file> was specified
  br i1 %has_dot, label %do_dump_dot, label %chk_dump_json

do_dump_dot:
  call void @checker_dump_dot_file(ptr %dump_dot_path, i64 %fin_dist, ptr %eu_fin, ptr %ev_fin, i64 %num_edges)
  br label %chk_dump_json

chk_dump_json:
  br i1 %has_json, label %do_dump_json, label %chk_liveness_step

do_dump_json:
  call void @checker_dump_json_file(ptr %dump_json_path, ptr %sb_fin, i64 %fin_dist, ptr %eu_fin, ptr %ev_fin, i64 %num_edges)
  br label %chk_liveness_step

chk_liveness_step:
  ; 2. Run liveness / temporal SCC checker if PROPERTY directives are present
  br i1 %has_props, label %do_liveness_step, label %chk_postcond_step

do_liveness_step:
  call void @io_flush_all()
  ; Free fpidx_map before allocating live_arena & Tarjan CSR (~32 MB peak RSS saved)
  call void @fpidx_free(ptr %fpidx_map)
  call void @arena_reset(ptr %scratch_arena)
  %live_rc = call i32 @checker_check_liveness(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %alias_body, ptr %sb_fin, i64 %fin_dist, ptr %eu_fin, ptr %ev_fin, i64 %num_edges, ptr %edge_u_buf, ptr %edge_v_buf)
  %live_viol = icmp eq i32 %live_rc, 13
  br i1 %live_viol, label %liveness_failed, label %chk_live_inv

chk_live_inv:
  %live_inv = icmp eq i32 %live_rc, 12
  br i1 %live_inv, label %liveness_inv_failed, label %chk_live_err

liveness_inv_failed:
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_12

chk_live_err:
  %live_oom = icmp eq i32 %live_rc, 152
  br i1 %live_oom, label %exit_live_oom, label %chk_live_err2

chk_live_err2:
  %live_err = icmp ne i32 %live_rc, 0
  br i1 %live_err, label %exit_75, label %chk_postcond_step

liveness_failed:
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_13

chk_postcond_step:
  ; 3. Evaluate POSTCONDITION if configured
  %has_post = icmp ne ptr %post_body, null
  br i1 %has_post, label %do_postcond, label %chk_continue_err

do_postcond:
  %post_env = alloca %Env, align 8
  call void @checker_init_env(ptr %post_env, ptr %mod, ptr null)
  call void @arena_reset(ptr %scratch_arena)
  %post_rc = call i32 @eval_bool(ptr %scratch_arena, ptr %post_env, ptr %post_body)
  %post_ok = icmp eq i32 %post_rc, 1
  br i1 %post_ok, label %chk_continue_err, label %postcond_failed

postcond_failed:
  call void @io_write_cstr(i32 1, ptr @.str_err_post1)
  call void @checker_print_sym(i32 1, i32 %post_sym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_10

chk_continue_err:
  ; 4. If -continue recorded an earlier violation, print stats and return that error code
  %fin_ferr = load i32, ptr %first_err_p, align 4
  %had_ferr = icmp ne i32 %fin_ferr, 0
  br i1 %had_ferr, label %exit_first_err, label %chk_cov

chk_cov:
  %cov_v = load i64, ptr @g_coverage, align 8
  %cov_on = icmp ne i64 %cov_v, 0
  %cov_ok = and i1 %cov_on, %not_par_tr
  br i1 %cov_ok, label %do_cov, label %bfs_print_success

do_cov:
  call void @checker_print_coverage(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %init_node, ptr %next_node, ptr %sb_fin, i64 %fin_dist)
  br label %bfs_print_success

exit_first_err:
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_cleanup

bfs_print_success:
  call void @checker_tool_start(i64 2193, i64 0)
  call void @io_write_cstr(i32 1, ptr @.str_completed)
  call void @checker_tool_end(i64 2193)
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  call void @checker_tool_start(i64 2186, i64 0)
  call void @checker_print_finished_time(i64 %t0_ms)
  call void @checker_tool_end(i64 2186)
  br label %exit_cleanup

exit_10:
  br label %exit_cleanup

exit_1:
  br label %exit_cleanup

exit_11:
  br label %exit_cleanup

exit_12:
  br label %exit_cleanup

exit_13:
  br label %exit_cleanup

exit_75:
  br label %exit_cleanup

exit_76:
  br label %exit_cleanup

exit_live_oom:
  br label %exit_cleanup

exit_oom:
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  br label %exit_cleanup

exit_cleanup:
  %ret_code = phi i32 [ 0, %bfs_print_success ], [ %fin_ferr, %exit_first_err ], [ 10, %exit_10 ], [ 1, %exit_1 ], [ 11, %exit_11 ], [ 12, %exit_12 ], [ 13, %exit_13 ], [ 75, %exit_75 ], [ 75, %exit_76 ], [ 152, %exit_oom ], [ 152, %exit_live_oom ]
  ; Shut down & reap persistent workers ONCE before freeing shared memory
  %wf = load i32, ptr %workers_forked_p, align 4
  %has_wf = icmp ne i32 %wf, 0
  br i1 %has_wf, label %shutdown_pool, label %free_structs

shutdown_pool:
  %sd_pc = load ptr, ptr %par_ctrl_p, align 8
  %sd_flag = getelementptr inbounds %ParCtrl, ptr %sd_pc, i32 0, i32 13
  %sd_lgen = getelementptr inbounds %ParCtrl, ptr %sd_pc, i32 0, i32 8
  store atomic i32 1, ptr %sd_flag release, align 4
  %sd_g0 = load i32, ptr %cur_gen_p, align 4
  %sd_g1 = add i32 %sd_g0, 1
  store atomic i32 %sd_g1, ptr %sd_lgen release, align 4
  %sd_wake = call i32 @sys_ulock_wake_all(ptr %sd_lgen)
  %reap_n32 = sub i32 %workers, 1
  %reap_n = sext i32 %reap_n32 to i64
  br label %reap_loop

reap_loop:
  %rwj = phi i64 [ 0, %shutdown_pool ], [ %rwj_next, %reap_cont ]
  %rwp_slot = getelementptr inbounds i32, ptr %pids_arr, i64 %rwj
  %rwpid = load i32, ptr %rwp_slot, align 4
  %rvalid = icmp sgt i32 %rwpid, 0
  br i1 %rvalid, label %do_reap, label %reap_cont

do_reap:
  %rwrc = call i32 @sys_wait4(i32 %rwpid, ptr null)
  br label %reap_cont

reap_cont:
  %rwj_next = add i64 %rwj, 1
  %reap_more = icmp slt i64 %rwj_next, %reap_n
  br i1 %reap_more, label %reap_loop, label %free_structs

free_structs:
  ; Free fpset BEFORE unmapping par_ctrl (since shared %FpSet lives at par_ctrl+128)
  call void @fp_set_free(ptr %fpset)
  call void @fpidx_free(ptr %fpidx_map)
  call void @disktrace_free(ptr %disk_trace)
  call void @buf_free(ptr %edge_u_buf)
  call void @buf_free(ptr %edge_v_buf)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @arena_destroy(ptr %ping_arena)
  call void @arena_destroy(ptr %pong_arena)
  call void @arena_destroy(ptr %scratch_arena)

  %c_pctrl = load ptr, ptr %par_ctrl_p, align 8
  %has_pctrl = icmp ne ptr %c_pctrl, null
  br i1 %has_pctrl, label %unmap_pctrl, label %chk_pfront

unmap_pctrl:
  call i32 @sys_munmap(ptr %c_pctrl, i64 16384)
  br label %chk_pfront

chk_pfront:
  %c_pfront = load ptr, ptr %par_front_p, align 8
  %has_pfront = icmp ne ptr %c_pfront, null
  br i1 %has_pfront, label %unmap_pfront, label %chk_pout

unmap_pfront:
  call i32 @sys_munmap(ptr %c_pfront, i64 4294967296)
  br label %chk_pout

chk_pout:
  %c_pout = load ptr, ptr %par_out_p, align 8
  %has_pout = icmp ne ptr %c_pout, null
  br i1 %has_pout, label %unmap_pout, label %chk_ppool

unmap_pout:
  call i32 @sys_munmap(ptr %c_pout, i64 4294967296)
  br label %chk_ppool

chk_ppool:
  %c_ppool = load ptr, ptr %par_pool_p, align 8
  %has_ppool = icmp ne ptr %c_ppool, null
  br i1 %has_ppool, label %unmap_ppool, label %final_free

unmap_ppool:
  call i32 @sys_munmap(ptr %c_ppool, i64 68719476736)
  br label %final_free

final_free:
  call void @io_flush_all()
  ret i32 %ret_code
}


; -----------------------------------------------------------------------------
; Small AST helpers for nested LTL pattern matching
; -----------------------------------------------------------------------------
define internal i32 @checker_node_kind(ptr %n) {
entry:
  %isn = icmp eq ptr %n, null
  br i1 %isn, label %ret0, label %ld
ld:
  %kp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 0
  %k = load i32, ptr %kp, align 4
  ret i32 %k
ret0:
  ret i32 -1
}

; Returns child0 of a temporal node (kind 46) with sub-op %op, else null.
define internal ptr @checker_tchild(ptr %n, i32 %op) {
entry:
  %isn = icmp eq ptr %n, null
  br i1 %isn, label %nul, label %ld
ld:
  %kp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 0
  %op_p = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op_p, align 4
  %k_ok = icmp eq i32 %k, 46
  %o_ok = icmp eq i32 %o, %op
  %ok = and i1 %k_ok, %o_ok
  br i1 %ok, label %get, label %nul
get:
  %cp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 5
  %c = load ptr, ptr %cp, align 8
  ret ptr %c
nul:
  ret ptr null
}

; True if %n is AST_BINARY (kind 11) with BOP %op.
define internal i1 @checker_is_bin(ptr %n, i32 %op) {
entry:
  %isn = icmp eq ptr %n, null
  br i1 %isn, label %no, label %ld
ld:
  %kp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 0
  %op_p = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op_p, align 4
  %k_ok = icmp eq i32 %k, 11
  %o_ok = icmp eq i32 %o, %op
  %ok = and i1 %k_ok, %o_ok
  ret i1 %ok
no:
  ret i1 false
}

; -----------------------------------------------------------------------------
; Helper: @checker_scc_edge_scan(...) -> i32 bitmask
; bit0 = some edge (u->w) inside SCC satisfies action %act
; bit1 = some edge inside SCC violates action %act
; -----------------------------------------------------------------------------
define internal i32 @checker_scc_edge_scan(ptr %scratch_arena, ptr %mod, ptr %states_arr, ptr %adj_off, ptr %adj_to, ptr %scc_nodes, i64 %sz, ptr %in_scc, ptr %act) {
entry:
  %has = icmp sgt i64 %sz, 0
  br i1 %has, label %u_loop, label %ret0

u_loop:
  %ui = phi i64 [ 0, %entry ], [ %ui_n, %u_cont ]
  %mask_u = phi i32 [ 0, %entry ], [ %mask_e, %u_cont ]
  %un_p = getelementptr inbounds i64, ptr %scc_nodes, i64 %ui
  %u = load i64, ptr %un_p, align 8
  %ust_p = getelementptr inbounds ptr, ptr %states_arr, i64 %u
  %ust = load ptr, ptr %ust_p, align 8
  %ao0 = getelementptr inbounds i64, ptr %adj_off, i64 %u
  %u1 = add i64 %u, 1
  %ao1 = getelementptr inbounds i64, ptr %adj_off, i64 %u1
  %e_s = load i64, ptr %ao0, align 8
  %e_e = load i64, ptr %ao1, align 8
  %has_e = icmp slt i64 %e_s, %e_e
  br i1 %has_e, label %e_loop, label %u_cont_noe

u_cont_noe:
  br label %u_cont

e_loop:
  %ei = phi i64 [ %e_s, %u_loop ], [ %ei_n, %e_cont ]
  %mask_i = phi i32 [ %mask_u, %u_loop ], [ %mask_n, %e_cont ]
  %wp = getelementptr inbounds i32, ptr %adj_to, i64 %ei
  %w32 = load i32, ptr %wp, align 4
  %w = zext i32 %w32 to i64
  %inp = getelementptr inbounds i8, ptr %in_scc, i64 %w
  %inv = load i8, ptr %inp, align 1
  %w_in = icmp ne i8 %inv, 0
  br i1 %w_in, label %e_eval, label %e_cont_same

e_eval:
  %wst_p = getelementptr inbounds ptr, ptr %states_arr, i64 %w
  %wst = load ptr, ptr %wst_p, align 8
  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %p_su, align 8
  %rc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %act, ptr %ust, ptr %wst)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %rc_err = icmp slt i32 %rc, 0
  br i1 %rc_err, label %ret_edge_err, label %e_eval_ok

ret_edge_err:
  ret i32 -1

e_eval_ok:
  %rc_t = icmp eq i32 %rc, 1
  %bit = select i1 %rc_t, i32 1, i32 2
  %mask_or = or i32 %mask_i, %bit
  br label %e_cont

e_cont_same:
  br label %e_cont

e_cont:
  %mask_n = phi i32 [ %mask_or, %e_eval_ok ], [ %mask_i, %e_cont_same ]
  %ei_n = add i64 %ei, 1
  %e_more = icmp slt i64 %ei_n, %e_e
  br i1 %e_more, label %e_loop, label %e_done

e_done:
  br label %u_cont

u_cont:
  %mask_e = phi i32 [ %mask_u, %u_cont_noe ], [ %mask_n, %e_done ]
  %ui_n = add i64 %ui, 1
  %full = icmp eq i32 %mask_e, 3
  %u_more = icmp slt i64 %ui_n, %sz
  %go = select i1 %full, i1 false, i1 %u_more
  br i1 %go, label %u_loop, label %fin

fin:
  ret i32 %mask_e

ret0:
  ret i32 0
}


; -----------------------------------------------------------------------------
; Helper: @checker_check_refine_init(scratch, mod, cfg, st, out_sym) -> i32
; For PROPERTY bodies that are spec conjunctions / module refs (M!Spec),
; resolves Init via @eval_resolve_spec and checks it on the initial state.
; Returns 0 = ok, 1 = violated (*out_sym set).
; -----------------------------------------------------------------------------
define internal i32 @checker_check_refine_init(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st, ptr %out_sym) {
entry:
  %rinit_p = alloca ptr, align 8
  %rnext_p = alloca ptr, align 8
  %syn_node = alloca %AstNode, align 8
  %env = alloca %Env, align 8
  %p_props = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %p_num   = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %props   = load ptr, ptr %p_props, align 8
  %num     = load i64, ptr %p_num, align 8
  %has     = icmp sgt i64 %num, 0
  br i1 %has, label %loop, label %ok

loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %cont ]
  %sp = getelementptr inbounds i32, ptr %props, i64 %i
  %sym = load i32, ptr %sp, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %op_null = icmp eq ptr %op, null
  br i1 %op_null, label %cont, label %chk_body

chk_body:
  %bp = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %body = load ptr, ptr %bp, align 8
  %ri_b_k0 = load i32, ptr %body, align 4
  %ri_is_mref = icmp eq i32 %ri_b_k0, 41 ; AST_MOD_REF (e.g. M!Spec refinement)
  %bk_p = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 0
  %bo_p = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 1
  %bk = load i32, ptr %bk_p, align 4
  %bo = load i32, ptr %bo_p, align 4
  %ri_body_ht = call i1 @checker_has_temporal(ptr %mod, ptr %body, i32 0)
  %ri_wbuf = alloca %Buf, align 8
  call i32 @buf_init(ptr %ri_wbuf, i64 64)
  %ri_erc = call i32 @checker_expand_prop(ptr %scratch_arena, ptr %mod, ptr %body, ptr %ri_wbuf, i32 0)
  %ri_wlen_p = getelementptr inbounds %Buf, ptr %ri_wbuf, i32 0, i32 1
  %ri_wbytes = load i64, ptr %ri_wlen_p, align 8
  %ri_wcnt = ashr i64 %ri_wbytes, 3
  %ri_wdat_p = getelementptr inbounds %Buf, ptr %ri_wbuf, i32 0, i32 0
  %ri_wdat = load ptr, ptr %ri_wdat_p, align 8
  br label %ri_exp_loop

ri_exp_loop:
  %ri_ei = phi i64 [ 0, %chk_body ], [ %ri_eni, %ri_exp_next ]
  %ri_edone = icmp sge i64 %ri_ei, %ri_wcnt
  br i1 %ri_edone, label %ri_exp_done, label %ri_exp_body

ri_exp_body:
  %ri_lslot = getelementptr inbounds ptr, ptr %ri_wdat, i64 %ri_ei
  %ri_leaf = load ptr, ptr %ri_lslot, align 8
  %ri_lflp = getelementptr inbounds %AstNode, ptr %ri_leaf, i32 0, i32 3
  %ri_lfl = load i32, ptr %ri_lflp, align 4
  %ri_llbl = and i32 %ri_lfl, 262144
  %ri_l_is_lbl = icmp ne i32 %ri_llbl, 0
  br label %ri_exp_chk_mr

ri_exp_chk_mr:
  %ri_lk = load i32, ptr %ri_leaf, align 4
  %ri_l_mr = icmp eq i32 %ri_lk, 41
  br i1 %ri_l_mr, label %ri_exp_next, label %ri_exp_chk_tp

ri_exp_chk_tp:
  %ri_lht = call i1 @checker_has_temporal(ptr %mod, ptr %ri_leaf, i32 0)
  %ri_lhp = call i1 @checker_has_prime(ptr %mod, ptr %ri_leaf, i32 0)
  %ri_ltp = or i1 %ri_lht, %ri_lhp
  br i1 %ri_ltp, label %ri_exp_next, label %ri_exp_eval

ri_exp_eval:
  %p_su_l = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su_l = load i64, ptr %p_su_l, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %st)
  %rc_l = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %ri_leaf)
  call void @eval_clear_state_cache()
  store i64 %su_l, ptr %p_su_l, align 8
  %l_ok = icmp eq i32 %rc_l, 1
  br i1 %l_ok, label %ri_exp_next, label %ri_exp_fail

ri_exp_fail:
  call void @buf_free(ptr %ri_wbuf)
  %l_err = icmp slt i32 %rc_l, 0
  br i1 %l_err, label %ret_ri_err, label %ri_exp_viol

ri_exp_viol:
  store i32 %sym, ptr %out_sym, align 4
  %ri_is_if = icmp eq i32 %bk, 14
  %ri_is_t_if = and i1 %ri_is_if, %ri_body_ht
  %ri_v2 = or i1 %ri_is_t_if, %ri_l_is_lbl
  %ri_vrc = select i1 %ri_v2, i32 2, i32 1
  ret i32 %ri_vrc

ri_exp_next:
  %ri_eni = add i64 %ri_ei, 1
  br label %ri_exp_loop

ri_exp_done:
  call void @buf_free(ptr %ri_wbuf)
  br label %ri_after_conj

ret_ri_err:
  ret i32 -1

ri_after_conj:
  %r41 = icmp eq i32 %bk, 41
  %r4  = icmp eq i32 %bk, 4
  %r12 = icmp eq i32 %bk, 12
  %rb11 = icmp eq i32 %bk, 11
  %rb1 = icmp eq i32 %bo, 1
  %rband = and i1 %rb11, %rb1
  %rf1 = or i1 %r41, %r4
  %rf2 = or i1 %rf1, %r12
  %rf = or i1 %rf2, %rband
  br i1 %rf, label %do_resolve, label %cont

do_resolve:
  %is41i = icmp eq i32 %bk, 41
  br i1 %is41i, label %chk_41_spec, label %do_resolve2

chk_41_spec:
  ; Only synthesize M!Init when the referenced member is Spec (not M!Live / M!Prop)
  %b_iv_p = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 4
  %b_iv = load i64, ptr %b_iv_p, align 8
  %b_msym = trunc i64 %b_iv to i32
  %spec_sym = call i32 @intern_str(ptr @.str_nm_spec, i64 4)
  %is_spec_m = icmp eq i32 %b_msym, %spec_sym
  br i1 %is_spec_m, label %ref_init, label %do_resolve2

ref_init:
  call void @checker_make_ref(ptr %syn_node, ptr %body, ptr @.str_nm_init)
  %rinit_syn = getelementptr inbounds %AstNode, ptr %syn_node, i32 0
  br label %do_eval_syn

do_eval_syn:
  %p_su0 = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su0 = load i64, ptr %p_su0, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %st)
  %rc0 = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %rinit_syn)
  call void @eval_clear_state_cache()
  store i64 %su0, ptr %p_su0, align 8
  %passed0 = icmp eq i32 %rc0, 1
  br i1 %passed0, label %cont, label %violated

do_resolve2:
  store ptr null, ptr %rinit_p, align 8
  store ptr null, ptr %rnext_p, align 8
  %rrc = call i32 @eval_resolve_spec(ptr %mod, i32 %sym, ptr %rinit_p, ptr %rnext_p)
  %rok = icmp eq i32 %rrc, 0
  br i1 %rok, label %eval_init, label %cont

eval_init:
  %rinit = load ptr, ptr %rinit_p, align 8
  %ri_null = icmp eq ptr %rinit, null
  br i1 %ri_null, label %cont, label %do_eval

do_eval:
  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %st)
  %rc = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %rinit)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %passed = icmp eq i32 %rc, 1
  br i1 %passed, label %cont, label %violated

violated:
  store i32 %sym, ptr %out_sym, align 4
  ret i32 1

cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %num
  br i1 %more, label %loop, label %ok

ok:
  ret i32 0
}


; =============================================================================
; DFID: iterative-deepening depth-first search (-dfid N)
; =============================================================================
define internal i64 @dfid_ld(ptr %bufs, i32 %w, i64 %i) {
entry:
  %b = getelementptr inbounds %Buf, ptr %bufs, i32 %w
  %dp = getelementptr inbounds %Buf, ptr %b, i32 0, i32 0
  %d = load ptr, ptr %dp, align 8
  %p = getelementptr inbounds i64, ptr %d, i64 %i
  %v = load i64, ptr %p, align 8
  ret i64 %v
}

define internal void @dfid_st(ptr %bufs, i32 %w, i64 %i, i64 %v) {
entry:
  %b = getelementptr inbounds %Buf, ptr %bufs, i32 %w
  %dp = getelementptr inbounds %Buf, ptr %b, i32 0, i32 0
  %d = load ptr, ptr %dp, align 8
  %p = getelementptr inbounds i64, ptr %d, i64 %i
  store i64 %v, ptr %p, align 8
  ret void
}

define internal i64 @dfid_depth(ptr %bufs) {
entry:
  %lp = getelementptr inbounds %Buf, ptr %bufs, i32 0, i32 1
  %l = load i64, ptr %lp, align 8
  %n = ashr i64 %l, 3
  ret i64 %n
}

define internal void @dfid_push(ptr %bufs, i64 %items, i64 %n, i64 %cur, i64 %used) {
entry:
  %b0 = getelementptr inbounds %Buf, ptr %bufs, i32 0
  %b1 = getelementptr inbounds %Buf, ptr %bufs, i32 1
  %b2 = getelementptr inbounds %Buf, ptr %bufs, i32 2
  %b3 = getelementptr inbounds %Buf, ptr %bufs, i32 3
  call i32 @buf_push_i64(ptr %b0, i64 %items)
  call i32 @buf_push_i64(ptr %b1, i64 %n)
  call i32 @buf_push_i64(ptr %b2, i64 %cur)
  call i32 @buf_push_i64(ptr %b3, i64 %used)
  ret void
}

define internal void @dfid_pop(ptr %bufs) {
entry:
  br label %loop
loop:
  %w = phi i32 [ 0, %entry ], [ %w_n, %loop ]
  %b = getelementptr inbounds %Buf, ptr %bufs, i32 %w
  %lp = getelementptr inbounds %Buf, ptr %b, i32 0, i32 1
  %l = load i64, ptr %lp, align 8
  %l1 = sub i64 %l, 8
  store i64 %l1, ptr %lp, align 8
  %w_n = add i32 %w, 1
  %more = icmp slt i32 %w_n, 4
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal void @dfid_reset(ptr %bufs) {
entry:
  br label %loop
loop:
  %w = phi i32 [ 0, %entry ], [ %w_n, %loop ]
  %b = getelementptr inbounds %Buf, ptr %bufs, i32 %w
  %lp = getelementptr inbounds %Buf, ptr %b, i32 0, i32 1
  store i64 0, ptr %lp, align 8
  %w_n = add i32 %w, 1
  %more = icmp slt i32 %w_n, 4
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal void @dfid_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %bufs) {
entry:
  %n = call i64 @dfid_depth(ptr %bufs)
  %has = icmp sgt i64 %n, 0
  br i1 %has, label %loop, label %done
loop:
  %j = phi i64 [ 0, %entry ], [ %j_n, %loop ]
  %prev = phi ptr [ null, %entry ], [ %st, %loop ]
  %items_i = call i64 @dfid_ld(ptr %bufs, i32 0, i64 %j)
  %cur_i = call i64 @dfid_ld(ptr %bufs, i32 2, i64 %j)
  %items = inttoptr i64 %items_i to ptr
  %idx = sub i64 %cur_i, 1
  %sp = getelementptr inbounds ptr, ptr %items, i64 %idx
  %st = load ptr, ptr %sp, align 8
  %num = add i64 %j, 1
  call void @checker_tool_start(i64 2217, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %num)
  %is1 = icmp eq i64 %num, 1
  %hdr = select i1 %is1, ptr @.str_state_init, ptr @.str_state_action
  call void @io_write_cstr(i32 1, ptr %hdr)
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %prev, ptr %st)
  call void @io_write_nl(i32 1)
  call void @checker_tool_end(i64 2217)
  %j_n = add i64 %j, 1
  %more = icmp slt i64 %j_n, %n
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal i32 @checker_run_dfid(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %init_node, ptr %next_node, ptr %ac_body, ptr %alias_body, i64 %start_depth) {
entry:
  %bufs = alloca [4 x %Buf], align 8
  %vmap = alloca %FpIdxMap, align 8
  %init_list = alloca %StateList, align 8
  %next_list = alloca %StateList, align 8
  %violated_sym = alloca i32, align 4
  %gen_p = alloca i64, align 8
  %dist_p = alloca i64, align 8
  %maxd_p = alloca i64, align 8
  %cut_p = alloca i32, align 4
  %lim_p = alloca i64, align 8
  store i32 0, ptr %violated_sym, align 4
  store i64 0, ptr %gen_p, align 8
  store i64 0, ptr %dist_p, align 8
  store i64 0, ptr %maxd_p, align 8
  store i32 0, ptr %cut_p, align 4
  store i64 %start_depth, ptr %lim_p, align 8
  %vm0 = getelementptr inbounds %FpIdxMap, ptr %vmap, i32 0, i32 0
  %vm1 = getelementptr inbounds %FpIdxMap, ptr %vmap, i32 0, i32 1
  %vm2 = getelementptr inbounds %FpIdxMap, ptr %vmap, i32 0, i32 2
  %vm3 = getelementptr inbounds %FpIdxMap, ptr %vmap, i32 0, i32 3
  store ptr null, ptr %vm0, align 8
  store ptr null, ptr %vm1, align 8
  store i64 0, ptr %vm2, align 8
  store i64 0, ptr %vm3, align 8
  %p_dl = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %check_dl = load i32, ptr %p_dl, align 4
  %b0 = getelementptr inbounds %Buf, ptr %bufs, i32 0
  %b1 = getelementptr inbounds %Buf, ptr %bufs, i32 1
  %b2 = getelementptr inbounds %Buf, ptr %bufs, i32 2
  %b3 = getelementptr inbounds %Buf, ptr %bufs, i32 3
  call i32 @buf_init(ptr %b0, i64 1024)
  call i32 @buf_init(ptr %b1, i64 1024)
  call i32 @buf_init(ptr %b2, i64 1024)
  call i32 @buf_init(ptr %b3, i64 1024)
  call void @io_write_cstr(i32 1, ptr @.str_computing_init)

  %il0 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 0
  %il1 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il2 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 2
  store ptr null, ptr %il0, align 8
  store i64 0, ptr %il1, align 8
  store i64 0, ptr %il2, align 8
  %irc = call i32 @eval_init(ptr %state_arena, ptr %mod, ptr %init_node, ptr %init_list)
  %ierr = icmp ne i32 %irc, 0
  br i1 %ierr, label %fin_75, label %have_init

have_init:
  %init_items = load ptr, ptr %il0, align 8
  %init_len = load i64, ptr %il1, align 8
  %init_items_i = ptrtoint ptr %init_items to i64
  %has_init = icmp sgt i64 %init_len, 0
  br i1 %has_init, label %pass_start, label %fin_ok

pass_start:
  call void @fpidx_free(ptr %vmap)
  call i32 @fpidx_init(ptr %vmap, i64 4096)
  store i64 0, ptr %gen_p, align 8
  store i64 0, ptr %dist_p, align 8
  store i64 0, ptr %maxd_p, align 8
  store i32 0, ptr %cut_p, align 4
  call void @dfid_reset(ptr %bufs)
  call void @dfid_push(ptr %bufs, i64 %init_items_i, i64 %init_len, i64 0, i64 0)
  br label %frame_loop

frame_loop:
  %fd = call i64 @dfid_depth(ptr %bufs)
  %fd_zero = icmp eq i64 %fd, 0
  br i1 %fd_zero, label %pass_end, label %frame_top

frame_top:
  %top = sub i64 %fd, 1
  %f_items_i = call i64 @dfid_ld(ptr %bufs, i32 0, i64 %top)
  %f_n = call i64 @dfid_ld(ptr %bufs, i32 1, i64 %top)
  %f_cur = call i64 @dfid_ld(ptr %bufs, i32 2, i64 %top)
  %has_more = icmp slt i64 %f_cur, %f_n
  br i1 %has_more, label %take, label %do_pop

do_pop:
  %f_used = call i64 @dfid_ld(ptr %bufs, i32 3, i64 %top)
  %is_f0 = icmp eq i64 %top, 0
  br i1 %is_f0, label %pop_only, label %pop_restore

pop_restore:
  %pu = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  store i64 %f_used, ptr %pu, align 8
  br label %pop_only

pop_only:
  call void @dfid_pop(ptr %bufs)
  br label %frame_loop

take:
  %items = inttoptr i64 %f_items_i to ptr
  %slot = getelementptr inbounds ptr, ptr %items, i64 %f_cur
  %cand = load ptr, ptr %slot, align 8
  %cur1 = add i64 %f_cur, 1
  call void @dfid_st(ptr %bufs, i32 2, i64 %top, i64 %cur1)
  %g0 = load i64, ptr %gen_p, align 8
  %g1 = add i64 %g0, 1
  store i64 %g1, ptr %gen_p, align 8
  %crc = call i32 @checker_check_constraints(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cand)
  %c_ok = icmp eq i32 %crc, 1
  br i1 %c_ok, label %chk_ac, label %dfid_excl_chk

chk_ac:
  %has_ac = icmp ne ptr %ac_body, null
  %not_f0 = icmp sgt i64 %top, 0
  %do_ac = and i1 %has_ac, %not_f0
  br i1 %do_ac, label %eval_ac, label %after_ac

eval_ac:
  %pt = sub i64 %top, 1
  %pitems_i = call i64 @dfid_ld(ptr %bufs, i32 0, i64 %pt)
  %pcur = call i64 @dfid_ld(ptr %bufs, i32 2, i64 %pt)
  %pitems = inttoptr i64 %pitems_i to ptr
  %pidx = sub i64 %pcur, 1
  %psl = getelementptr inbounds ptr, ptr %pitems, i64 %pidx
  %pst = load ptr, ptr %psl, align 8
  %acrc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %ac_body, ptr %pst, ptr %cand)
  call void @eval_clear_state_cache()
  %ac_pass = icmp eq i32 %acrc, 1
  br i1 %ac_pass, label %after_ac, label %dfid_excl_chk

dfid_excl_chk:
  %df_ex_rc = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cand, ptr %violated_sym, i32 0)
  %df_ex_v = icmp eq i32 %df_ex_rc, 1
  br i1 %df_ex_v, label %inv_viol, label %dfid_excl_ap_chk

dfid_excl_ap_chk:
  %df_ex_is0 = icmp eq i64 %top, 0
  br i1 %df_ex_is0, label %dfid_excl_ip, label %dfid_excl_ap

dfid_excl_ip:
  %df_ex_ip = call i32 @checker_check_refine_init(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cand, ptr %violated_sym)
  %df_ex_ipv = icmp eq i32 %df_ex_ip, 1
  br i1 %df_ex_ipv, label %ap_viol, label %dfid_excl_ip_inv

dfid_excl_ip_inv:
  %df_ex_ipi = icmp eq i32 %df_ex_ip, 2
  br i1 %df_ex_ipi, label %inv_viol, label %dfid_excl_ip_err

dfid_excl_ip_err:
  %df_ex_ipe = icmp slt i32 %df_ex_ip, 0
  br i1 %df_ex_ipe, label %fin_75, label %frame_loop

dfid_excl_ap:
  %df_ex_pt = sub i64 %top, 1
  %df_ex_pi = call i64 @dfid_ld(ptr %bufs, i32 0, i64 %df_ex_pt)
  %df_ex_pc = call i64 @dfid_ld(ptr %bufs, i32 2, i64 %df_ex_pt)
  %df_ex_pa = inttoptr i64 %df_ex_pi to ptr
  %df_ex_px = sub i64 %df_ex_pc, 1
  %df_ex_psl = getelementptr inbounds ptr, ptr %df_ex_pa, i64 %df_ex_px
  %df_ex_pst = load ptr, ptr %df_ex_psl, align 8
  %df_ex_ap = call i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %df_ex_pst, ptr %cand, ptr %violated_sym)
  %df_ex_apv = icmp eq i32 %df_ex_ap, 1
  br i1 %df_ex_apv, label %ap_viol, label %dfid_excl_ap_chk2

dfid_excl_ap_chk2:
  %df_ex_api = icmp eq i32 %df_ex_ap, 2
  br i1 %df_ex_api, label %inv_viol, label %dfid_excl_ap_chk3

dfid_excl_ap_chk3:
  %df_ex_ape = icmp slt i32 %df_ex_ap, 0
  br i1 %df_ex_ape, label %fin_75, label %frame_loop

after_ac:
  br label %after_ap

after_ap:
  %nd = add i64 %top, 1
  %fp = call i64 @state_fp(ptr %cand)
  %old = call i64 @fpidx_get(ptr %vmap, i64 %fp)
  %seen = icmp sge i64 %old, 0
  %shallow = icmp sle i64 %old, %nd
  %skip = and i1 %seen, %shallow
  br i1 %skip, label %frame_loop, label %visit

visit:
  call void @fpidx_upsert(ptr %vmap, i64 %fp, i64 %nd)
  %md0 = load i64, ptr %maxd_p, align 8
  %md_gt = icmp sgt i64 %nd, %md0
  %md1 = select i1 %md_gt, i64 %nd, i64 %md0
  store i64 %md1, ptr %maxd_p, align 8
  br i1 %seen, label %dfid_chk_ap_post, label %first_visit

first_visit:
  %d0 = load i64, ptr %dist_p, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %dist_p, align 8
  %inv_rc = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cand, ptr %violated_sym, i32 0)
  %inv_v = icmp eq i32 %inv_rc, 1
  br i1 %inv_v, label %inv_viol, label %first_visit_ip

first_visit_ip:
  %fv_is0 = icmp eq i64 %top, 0
  br i1 %fv_is0, label %first_visit_ip_do, label %dfid_chk_ap_post

first_visit_ip_do:
  %fv_ip = call i32 @checker_check_refine_init(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %cand, ptr %violated_sym)
  %fv_ipv = icmp eq i32 %fv_ip, 1
  br i1 %fv_ipv, label %ap_viol, label %first_visit_ip_inv

first_visit_ip_inv:
  %fv_ipi = icmp eq i32 %fv_ip, 2
  br i1 %fv_ipi, label %inv_viol, label %first_visit_ip_err

first_visit_ip_err:
  %fv_ipe = icmp slt i32 %fv_ip, 0
  br i1 %fv_ipe, label %fin_75, label %dfid_chk_ap_post

dfid_chk_ap_post:
  %df_top_pos = icmp sgt i64 %top, 0
  br i1 %df_top_pos, label %dfid_chk_ap, label %expand

dfid_chk_ap:
  %df_pt = sub i64 %top, 1
  %df_pi = call i64 @dfid_ld(ptr %bufs, i32 0, i64 %df_pt)
  %df_pc = call i64 @dfid_ld(ptr %bufs, i32 2, i64 %df_pt)
  %df_pa = inttoptr i64 %df_pi to ptr
  %df_px = sub i64 %df_pc, 1
  %df_psl = getelementptr inbounds ptr, ptr %df_pa, i64 %df_px
  %df_pst = load ptr, ptr %df_psl, align 8
  %df_ap = call i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %df_pst, ptr %cand, ptr %violated_sym)
  %df_apv = icmp eq i32 %df_ap, 1
  br i1 %df_apv, label %ap_viol, label %dfid_chk_ap2

dfid_chk_ap2:
  %df_api = icmp eq i32 %df_ap, 2
  br i1 %df_api, label %inv_viol, label %dfid_chk_ap3

dfid_chk_ap3:
  %df_ape = icmp slt i32 %df_ap, 0
  br i1 %df_ape, label %fin_75, label %expand

expand:
  %lim = load i64, ptr %lim_p, align 8
  %pu2 = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %pu2, align 8
  %no_next = icmp eq ptr %next_node, null
  br i1 %no_next, label %no_succ, label %do_next

do_next:
  call void @eval_clear_state_cache()
  %nl0 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 0
  %nl1 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 1
  %nl2 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 2
  store ptr null, ptr %nl0, align 8
  store i64 0, ptr %nl1, align 8
  store i64 0, ptr %nl2, align 8
  %nrc = call i32 @eval_next(ptr %scratch_arena, ptr %mod, ptr %cand, ptr %next_node, ptr %next_list)
  %nerr = icmp ne i32 %nrc, 0
  br i1 %nerr, label %fin_75, label %have_next

have_next:
  %nitems = load ptr, ptr %nl0, align 8
  %nlen = load i64, ptr %nl1, align 8
  %zero_n = icmp sle i64 %nlen, 0
  br i1 %zero_n, label %no_succ, label %has_succ

no_succ:
  %dl_en = icmp ne i32 %check_dl, 0
  br i1 %dl_en, label %dl_viol, label %frame_loop

has_succ:
  %at_lim = icmp sge i64 %nd, %lim
  br i1 %at_lim, label %cut_here, label %push_children

cut_here:
  store i32 1, ptr %cut_p, align 4
  store i64 %su, ptr %pu2, align 8
  br label %frame_loop

push_children:
  %nitems_i = ptrtoint ptr %nitems to i64
  call void @dfid_push(ptr %bufs, i64 %nitems_i, i64 %nlen, i64 0, i64 %su)
  br label %frame_loop

inv_viol:
  %vsym = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @dfid_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %bufs)
  br label %fin_12

ap_viol:
  %apvsym = load i32, ptr %violated_sym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %apvsym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @dfid_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %bufs)
  br label %fin_13

dl_viol:
  call void @checker_tool_start(i64 2114, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @checker_tool_end(i64 2114)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @dfid_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %bufs)
  br label %fin_11

pass_end:
  %cut = load i32, ptr %cut_p, align 4
  %was_cut = icmp ne i32 %cut, 0
  br i1 %was_cut, label %next_pass, label %fin_ok

next_pass:
  %lim_o = load i64, ptr %lim_p, align 8
  %lim_n = add i64 %lim_o, 1
  store i64 %lim_n, ptr %lim_p, align 8
  br label %pass_start

fin_ok:
  call void @checker_tool_start(i64 2193, i64 0)
  call void @io_write_cstr(i32 1, ptr @.str_completed)
  call void @checker_tool_end(i64 2193)
  br label %fin_stats_0

fin_stats_0:
  %fg = load i64, ptr %gen_p, align 8
  %fdist = load i64, ptr %dist_p, align 8
  %fmd = load i64, ptr %maxd_p, align 8
  call void @checker_print_stats(i64 %fg, i64 %fdist, i64 0, i64 %fmd)
  br label %fin_cleanup_0

fin_12:
  %g12 = load i64, ptr %gen_p, align 8
  %d12 = load i64, ptr %dist_p, align 8
  %m12 = load i64, ptr %maxd_p, align 8
  call void @checker_print_stats(i64 %g12, i64 %d12, i64 0, i64 %m12)
  br label %fin_cleanup_12

fin_13:
  %g13 = load i64, ptr %gen_p, align 8
  %d13 = load i64, ptr %dist_p, align 8
  %m13 = load i64, ptr %maxd_p, align 8
  call void @checker_print_stats(i64 %g13, i64 %d13, i64 0, i64 %m13)
  br label %fin_cleanup_13

fin_11:
  %g11 = load i64, ptr %gen_p, align 8
  %d11 = load i64, ptr %dist_p, align 8
  %m11 = load i64, ptr %maxd_p, align 8
  call void @checker_print_stats(i64 %g11, i64 %d11, i64 0, i64 %m11)
  br label %fin_cleanup_11

fin_75:
  br label %fin_cleanup_75

fin_cleanup_0:
  br label %fin_cleanup
fin_cleanup_12:
  br label %fin_cleanup
fin_cleanup_13:
  br label %fin_cleanup
fin_cleanup_11:
  br label %fin_cleanup
fin_cleanup_75:
  br label %fin_cleanup

fin_cleanup:
  %rcv = phi i32 [ 0, %fin_cleanup_0 ], [ 12, %fin_cleanup_12 ], [ 13, %fin_cleanup_13 ], [ 11, %fin_cleanup_11 ], [ 75, %fin_cleanup_75 ]
  call void @fpidx_free(ptr %vmap)
  call void @buf_free(ptr %b0)
  call void @buf_free(ptr %b1)
  call void @buf_free(ptr %b2)
  call void @buf_free(ptr %b3)
  ret i32 %rcv
}


; =============================================================================
; Checkpoint / recovery (-checkpoint <file> / -recover <file>)
; File: 6 x i64 header { magic, version, n_states, head, generated, depth }
;       followed by n_states x { fp, parent_idx, depth } (3 x i64 each)
; =============================================================================
define internal i32 @ck_write_all(i32 %fd, ptr %buf, i64 %len) {
entry:
  br label %loop
loop:
  %off = phi i64 [ 0, %entry ], [ %off_n, %cont ]
  %left = sub i64 %len, %off
  %done = icmp sle i64 %left, 0
  br i1 %done, label %ok, label %wr
wr:
  %p = getelementptr inbounds i8, ptr %buf, i64 %off
  %w = call i64 @sys_write(i32 %fd, ptr %p, i64 %left)
  %bad = icmp sle i64 %w, 0
  br i1 %bad, label %fail, label %cont
cont:
  %off_n = add i64 %off, %w
  br label %loop
ok:
  ret i32 0
fail:
  ret i32 -1
}

define internal i32 @ck_read_all(i32 %fd, ptr %buf, i64 %len) {
entry:
  br label %loop
loop:
  %off = phi i64 [ 0, %entry ], [ %off_n, %cont ]
  %left = sub i64 %len, %off
  %done = icmp sle i64 %left, 0
  br i1 %done, label %ok, label %rd
rd:
  %p = getelementptr inbounds i8, ptr %buf, i64 %off
  %r = call i64 @sys_read(i32 %fd, ptr %p, i64 %left)
  %bad = icmp sle i64 %r, 0
  br i1 %bad, label %fail, label %cont
cont:
  %off_n = add i64 %off, %r
  br label %loop
ok:
  ret i32 0
fail:
  ret i32 -1
}

define internal i32 @ck_write_i64(i32 %fd, i64 %v) {
entry:
  %tmp = alloca i64, align 8
  store i64 %v, ptr %tmp, align 8
  %rc = call i32 @ck_write_all(i32 %fd, ptr %tmp, i64 8)
  ret i32 %rc
}

define internal i32 @ck_read_i64(i32 %fd, ptr %out) {
entry:
  %rc = call i32 @ck_read_all(i32 %fd, ptr %out, i64 8)
  ret i32 %rc
}

define internal i32 @ck_write_val(i32 %fd, ptr %v) {
entry:
  %slen_p = alloca i64, align 8
  %isnull = icmp eq ptr %v, null
  br i1 %isnull, label %w_null, label %ld
w_null:
  %rc0 = call i32 @ck_write_i64(i32 %fd, i64 -1)
  ret i32 %rc0
ld:
  %tp = getelementptr inbounds %Val, ptr %v, i32 0, i32 0
  %ap = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %bp = getelementptr inbounds %Val, ptr %v, i32 0, i32 4
  %dp = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %tag32 = load i32, ptr %tp, align 4
  %tag = sext i32 %tag32 to i64
  %a = load i64, ptr %ap, align 8
  %b = load i64, ptr %bp, align 8
  %data = load ptr, ptr %dp, align 8
  %rt = call i32 @ck_write_i64(i32 %fd, i64 %tag)
  %tbad = icmp slt i32 %rt, 0
  br i1 %tbad, label %fail, label %sw
sw:
  switch i32 %tag32, label %ok [
    i32 0, label %w_a
    i32 1, label %w_a
    i32 2, label %w_sym
    i32 3, label %w_sym
    i32 4, label %w_arr
    i32 5, label %w_arr
    i32 6, label %w_kv
    i32 7, label %w_kv
    i32 8, label %w_ab
  ]
w_a:
  %ra = call i32 @ck_write_i64(i32 %fd, i64 %a)
  ret i32 %ra
w_ab:
  %rab1 = call i32 @ck_write_i64(i32 %fd, i64 %a)
  %rab2 = call i32 @ck_write_i64(i32 %fd, i64 %b)
  %ab_err = or i32 %rab1, %rab2
  ret i32 %ab_err
w_sym:
  %sym32 = trunc i64 %a to i32
  store i64 0, ptr %slen_p, align 8
  %sptr = call ptr @intern_get_str(i32 %sym32, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  %rl = call i32 @ck_write_i64(i32 %fd, i64 %slen)
  %lbad = icmp slt i32 %rl, 0
  br i1 %lbad, label %fail, label %w_sym_b
w_sym_b:
  %rb = call i32 @ck_write_all(i32 %fd, ptr %sptr, i64 %slen)
  ret i32 %rb
w_arr:
  %rla = call i32 @ck_write_i64(i32 %fd, i64 %a)
  %abad = icmp slt i32 %rla, 0
  br i1 %abad, label %fail, label %arr_chk
arr_chk:
  %has_a = icmp sgt i64 %a, 0
  br i1 %has_a, label %arr_loop, label %ok
arr_loop:
  %ai = phi i64 [ 0, %arr_chk ], [ %ai_n, %arr_cont ]
  %ep = getelementptr inbounds ptr, ptr %data, i64 %ai
  %ev = load ptr, ptr %ep, align 8
  %re = call i32 @ck_write_val(i32 %fd, ptr %ev)
  %ebad = icmp slt i32 %re, 0
  br i1 %ebad, label %fail, label %arr_cont
arr_cont:
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %a
  br i1 %amore, label %arr_loop, label %ok
w_kv:
  %rlk = call i32 @ck_write_i64(i32 %fd, i64 %a)
  %kbad = icmp slt i32 %rlk, 0
  br i1 %kbad, label %fail, label %kv_chk
kv_chk:
  %has_k = icmp sgt i64 %a, 0
  br i1 %has_k, label %kv_loop, label %ok
kv_loop:
  %ki = phi i64 [ 0, %kv_chk ], [ %ki_n, %kv_cont ]
  %kp = getelementptr inbounds %KVEntry, ptr %data, i64 %ki
  %kkp = getelementptr inbounds %KVEntry, ptr %kp, i32 0, i32 0
  %kvp = getelementptr inbounds %KVEntry, ptr %kp, i32 0, i32 1
  %kk = load ptr, ptr %kkp, align 8
  %kv = load ptr, ptr %kvp, align 8
  %rk1 = call i32 @ck_write_val(i32 %fd, ptr %kk)
  %rk2 = call i32 @ck_write_val(i32 %fd, ptr %kv)
  %kerr = or i32 %rk1, %rk2
  %kb = icmp slt i32 %kerr, 0
  br i1 %kb, label %fail, label %kv_cont
kv_cont:
  %ki_n = add i64 %ki, 1
  %kmore = icmp slt i64 %ki_n, %a
  br i1 %kmore, label %kv_loop, label %ok
ok:
  ret i32 0
fail:
  ret i32 -1
}

define internal ptr @ck_read_val(i32 %fd, ptr %arena, ptr %sc) {
entry:
  %tag_p = alloca i64, align 8
  %a_p   = alloca i64, align 8
  %b_p   = alloca i64, align 8
  %rt = call i32 @ck_read_i64(i32 %fd, ptr %tag_p)
  %tbad = icmp slt i32 %rt, 0
  br i1 %tbad, label %fail, label %sw
sw:
  %tag64 = load i64, ptr %tag_p, align 8
  %is_null_tag = icmp eq i64 %tag64, -1
  br i1 %is_null_tag, label %r_null, label %sw_tag
sw_tag:
  %tag = trunc i64 %tag64 to i32
  switch i32 %tag, label %fail [
    i32 0, label %r_bool
    i32 1, label %r_int
    i32 2, label %r_sym
    i32 3, label %r_sym
    i32 4, label %r_arr
    i32 5, label %r_arr
    i32 6, label %r_kv
    i32 7, label %r_kv
    i32 8, label %r_intv
  ]
r_null:
  ret ptr null
r_bool:
  %rb = call i32 @ck_read_i64(i32 %fd, ptr %a_p)
  %bbad = icmp slt i32 %rb, 0
  br i1 %bbad, label %fail, label %mk_bool
mk_bool:
  %bv = load i64, ptr %a_p, align 8
  %vb = call ptr @val_make_bool(ptr %arena, i64 %bv)
  ret ptr %vb
r_int:
  %ri = call i32 @ck_read_i64(i32 %fd, ptr %a_p)
  %ibad = icmp slt i32 %ri, 0
  br i1 %ibad, label %fail, label %mk_int
mk_int:
  %iv = load i64, ptr %a_p, align 8
  %vi = call ptr @val_make_int(ptr %arena, i64 %iv)
  ret ptr %vi
r_sym:
  %rl = call i32 @ck_read_i64(i32 %fd, ptr %a_p)
  %lbad = icmp slt i32 %rl, 0
  br i1 %lbad, label %fail, label %r_sym_b
r_sym_b:
  %slen = load i64, ptr %a_p, align 8
  %alloc_l = add i64 %slen, 1
  %sbuf = call ptr @arena_alloc(ptr %sc, i64 %alloc_l)
  %rsb = call i32 @ck_read_all(i32 %fd, ptr %sbuf, i64 %slen)
  %sbbad = icmp slt i32 %rsb, 0
  br i1 %sbbad, label %fail, label %mk_sym
mk_sym:
  %sid = call i32 @intern_str(ptr %sbuf, i64 %slen)
  %is_str = icmp eq i32 %tag, 2
  br i1 %is_str, label %mk_s, label %mk_m
mk_s:
  %vs = call ptr @val_make_str(ptr %arena, i32 %sid)
  ret ptr %vs
mk_m:
  %vm = call ptr @val_make_model(ptr %arena, i32 %sid)
  ret ptr %vm
r_intv:
  %r1 = call i32 @ck_read_i64(i32 %fd, ptr %a_p)
  %r2 = call i32 @ck_read_i64(i32 %fd, ptr %b_p)
  %r12 = or i32 %r1, %r2
  %vbad = icmp slt i32 %r12, 0
  br i1 %vbad, label %fail, label %mk_intv
mk_intv:
  %lo = load i64, ptr %a_p, align 8
  %hi = load i64, ptr %b_p, align 8
  %vit = call ptr @val_make_interval(ptr %arena, i64 %lo, i64 %hi)
  ret ptr %vit
r_arr:
  %ral = call i32 @ck_read_i64(i32 %fd, ptr %a_p)
  %albad = icmp slt i32 %ral, 0
  br i1 %albad, label %fail, label %arr_alloc
arr_alloc:
  %alen = load i64, ptr %a_p, align 8
  %ab = shl i64 %alen, 3
  %has_a = icmp sgt i64 %alen, 0
  br i1 %has_a, label %arr_do, label %arr_empty
arr_empty:
  %is_set0 = icmp eq i32 %tag, 4
  br i1 %is_set0, label %mk_set0, label %mk_seq0
mk_set0:
  %s0 = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %s0
mk_seq0:
  %q0 = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %q0
arr_do:
  %arr = call ptr @arena_alloc(ptr %sc, i64 %ab)
  br label %arr_loop
arr_loop:
  %ai = phi i64 [ 0, %arr_do ], [ %ai_n, %arr_loop ]
  %ev = call ptr @ck_read_val(i32 %fd, ptr %arena, ptr %sc)
  %ep = getelementptr inbounds ptr, ptr %arr, i64 %ai
  store ptr %ev, ptr %ep, align 8
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %alen
  br i1 %amore, label %arr_loop, label %arr_mk
arr_mk:
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %mk_set, label %mk_seq
mk_set:
  %vs2 = call ptr @val_make_set(ptr %arena, ptr %arr, i64 %alen)
  ret ptr %vs2
mk_seq:
  %vq2 = call ptr @val_make_seq(ptr %arena, ptr %arr, i64 %alen)
  ret ptr %vq2
r_kv:
  %rkl = call i32 @ck_read_i64(i32 %fd, ptr %a_p)
  %klbad = icmp slt i32 %rkl, 0
  br i1 %klbad, label %fail, label %kv_alloc
kv_alloc:
  %klen = load i64, ptr %a_p, align 8
  %kb = shl i64 %klen, 4
  %has_k = icmp sgt i64 %klen, 0
  br i1 %has_k, label %kv_do, label %kv_empty
kv_empty:
  %is_rec0 = icmp eq i32 %tag, 6
  br i1 %is_rec0, label %mk_rec0, label %mk_fn0
mk_rec0:
  %vr0 = call ptr @val_make_record(ptr %arena, ptr null, i64 0)
  ret ptr %vr0
mk_fn0:
  %vf0 = call ptr @val_make_func(ptr %arena, ptr null, i64 0)
  ret ptr %vf0
kv_do:
  %kvs = call ptr @arena_alloc(ptr %sc, i64 %kb)
  br label %kv_loop
kv_loop:
  %ki = phi i64 [ 0, %kv_do ], [ %ki_n, %kv_loop ]
  %kk = call ptr @ck_read_val(i32 %fd, ptr %arena, ptr %sc)
  %kv = call ptr @ck_read_val(i32 %fd, ptr %arena, ptr %sc)
  %kp = getelementptr inbounds %KVEntry, ptr %kvs, i64 %ki
  %kkp = getelementptr inbounds %KVEntry, ptr %kp, i32 0, i32 0
  %kvp = getelementptr inbounds %KVEntry, ptr %kp, i32 0, i32 1
  store ptr %kk, ptr %kkp, align 8
  store ptr %kv, ptr %kvp, align 8
  %ki_n = add i64 %ki, 1
  %kmore = icmp slt i64 %ki_n, %klen
  br i1 %kmore, label %kv_loop, label %kv_mk
kv_mk:
  %is_rec = icmp eq i32 %tag, 6
  br i1 %is_rec, label %mk_rec, label %mk_fn
mk_rec:
  %vr = call ptr @val_make_record(ptr %arena, ptr %kvs, i64 %klen)
  ret ptr %vr
mk_fn:
  %vf = call ptr @val_make_func(ptr %arena, ptr %kvs, i64 %klen)
  ret ptr %vf
fail:
  ret ptr null
}

define internal void @checker_write_checkpoint(ptr %path, ptr %states_arr, i64 %n, i64 %head, i64 %gen, i64 %depth) {
entry:
  %hdr = alloca [7 x i64], align 8
  %shdr = alloca [3 x i64], align 8
  %fd = call i32 @sys_open(ptr %path, i32 1537, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %done, label %chk_nv
chk_nv:
  %has_n = icmp sgt i64 %n, 0
  br i1 %has_n, label %ld_nv, label %write_hdr
ld_nv:
  %st0 = load ptr, ptr %states_arr, align 8
  %nvp = getelementptr inbounds %State, ptr %st0, i32 0, i32 1
  %nv32 = load i32, ptr %nvp, align 4
  %nv64 = sext i32 %nv32 to i64
  br label %write_hdr
write_hdr:
  %num_vars = phi i64 [ 0, %chk_nv ], [ %nv64, %ld_nv ]
  %h0 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 0
  %h1 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 1
  %h2 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 2
  %h3 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 3
  %h4 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 4
  %h5 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 5
  %h6 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 6
  store i64 5784119745437016114, ptr %h0, align 8 ; 'ITLACKP2'
  store i64 2, ptr %h1, align 8
  store i64 %n, ptr %h2, align 8
  store i64 %head, ptr %h3, align 8
  store i64 %gen, ptr %h4, align 8
  store i64 %depth, ptr %h5, align 8
  store i64 %num_vars, ptr %h6, align 8
  %hrc = call i32 @ck_write_all(i32 %fd, ptr %hdr, i64 56)
  br i1 %has_n, label %st_loop, label %close
st_loop:
  %i = phi i64 [ 0, %write_hdr ], [ %i_n, %st_cont ]
  %sp = getelementptr inbounds ptr, ptr %states_arr, i64 %i
  %st = load ptr, ptr %sp, align 8
  %vp_p = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %fp_p = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  %pa_p = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  %de_p = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  %vals = load ptr, ptr %vp_p, align 8
  %fpv = load i64, ptr %fp_p, align 8
  %pav = load i64, ptr %pa_p, align 8
  %dev32 = load i32, ptr %de_p, align 4
  %dev = sext i32 %dev32 to i64
  %s0 = getelementptr inbounds [3 x i64], ptr %shdr, i64 0, i64 0
  %s1 = getelementptr inbounds [3 x i64], ptr %shdr, i64 0, i64 1
  %s2 = getelementptr inbounds [3 x i64], ptr %shdr, i64 0, i64 2
  store i64 %fpv, ptr %s0, align 8
  store i64 %pav, ptr %s1, align 8
  store i64 %dev, ptr %s2, align 8
  call i32 @ck_write_all(i32 %fd, ptr %shdr, i64 24)
  %has_v = icmp sgt i64 %num_vars, 0
  br i1 %has_v, label %v_loop, label %st_cont
v_loop:
  %vi = phi i64 [ 0, %st_loop ], [ %vi_n, %v_loop ]
  %vslot = getelementptr inbounds ptr, ptr %vals, i64 %vi
  %val = load ptr, ptr %vslot, align 8
  call i32 @ck_write_val(i32 %fd, ptr %val)
  %vi_n = add i64 %vi, 1
  %vmore = icmp slt i64 %vi_n, %num_vars
  br i1 %vmore, label %v_loop, label %st_cont
st_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %n
  br i1 %more, label %st_loop, label %close
close:
  call i32 @sys_close(i32 %fd)
  call void @io_write_cstr(i32 1, ptr @.str_ckpt_wrote)
  call void @io_write_i64(i32 1, i64 %n)
  call void @io_write_cstr(i32 1, ptr @.str_ckpt_wrote2)
  call void @io_write_cstr(i32 1, ptr %path)
  call void @io_write_nl(i32 1)
  br label %done
done:
  ret void
}

; True mid-BFS checkpoint recovery: restores %FpSet + all %State values + counters + head.
define internal i32 @checker_recover_checkpoint(
    ptr %path, ptr %state_arena, ptr %sc, ptr %fpset, ptr %states_buf,
    ptr %gen_p, ptr %dist_p, ptr %maxd_p, ptr %head_p, ptr %fmap) {
entry:
  %hdr = alloca [7 x i64], align 8
  %shdr = alloca [3 x i64], align 8
  %fd = call i32 @sys_open(ptr %path, i32 0, i32 0)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %fail, label %rd_hdr
rd_hdr:
  %hrc = call i32 @ck_read_all(i32 %fd, ptr %hdr, i64 56)
  %hbad = icmp slt i32 %hrc, 0
  br i1 %hbad, label %fail_c, label %chk_hdr
chk_hdr:
  %h0 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 0
  %h1 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 1
  %h2 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 2
  %h3 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 3
  %h4 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 4
  %h5 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 5
  %h6 = getelementptr inbounds [7 x i64], ptr %hdr, i64 0, i64 6
  %magic = load i64, ptr %h0, align 8
  %ver   = load i64, ptr %h1, align 8
  %n     = load i64, ptr %h2, align 8
  %head  = load i64, ptr %h3, align 8
  %gen   = load i64, ptr %h4, align 8
  %depth = load i64, ptr %h5, align 8
  %nv    = load i64, ptr %h6, align 8
  %m_ok = icmp eq i64 %magic, 5784119745437016114
  %v_ok = icmp eq i64 %ver, 2
  %mv = and i1 %m_ok, %v_ok
  %n_ok = icmp sge i64 %n, 0
  %ok_h = and i1 %mv, %n_ok
  br i1 %ok_h, label %load_states, label %fail_c
load_states:
  %nv32 = trunc i64 %nv to i32
  %nv_b = shl i64 %nv, 3
  %has_fmap = icmp ne ptr %fmap, null
  %has_n = icmp sgt i64 %n, 0
  br i1 %has_n, label %st_loop, label %finish
st_loop:
  %i = phi i64 [ 0, %load_states ], [ %i_n, %st_cont ]
  %src = call i32 @ck_read_all(i32 %fd, ptr %shdr, i64 24)
  %sbad = icmp slt i32 %src, 0
  br i1 %sbad, label %fail_c, label %alloc_st
alloc_st:
  %s0 = getelementptr inbounds [3 x i64], ptr %shdr, i64 0, i64 0
  %s1 = getelementptr inbounds [3 x i64], ptr %shdr, i64 0, i64 1
  %s2 = getelementptr inbounds [3 x i64], ptr %shdr, i64 0, i64 2
  %fpv = load i64, ptr %s0, align 8
  %pav = load i64, ptr %s1, align 8
  %dev = load i64, ptr %s2, align 8
  %dev32 = trunc i64 %dev to i32
  %st = call ptr @arena_alloc(ptr %state_arena, i64 32)
  %vals = call ptr @arena_alloc(ptr %state_arena, i64 %nv_b)
  %p0 = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %p1 = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %p2 = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  %p3 = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  %p4 = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  store ptr %vals, ptr %p0, align 8
  store i32 %nv32, ptr %p1, align 4
  store i32 %dev32, ptr %p2, align 4
  store i64 %fpv, ptr %p3, align 8
  store i64 %pav, ptr %p4, align 8
  %has_v = icmp sgt i64 %nv, 0
  br i1 %has_v, label %v_loop, label %st_ins
v_loop:
  %vi = phi i64 [ 0, %alloc_st ], [ %vi_n, %v_loop ]
  %val = call ptr @ck_read_val(i32 %fd, ptr %state_arena, ptr %sc)
  %vslot = getelementptr inbounds ptr, ptr %vals, i64 %vi
  store ptr %val, ptr %vslot, align 8
  %vi_n = add i64 %vi, 1
  %vmore = icmp slt i64 %vi_n, %nv
  br i1 %vmore, label %v_loop, label %st_ins
st_ins:
  call void @arena_reset(ptr %sc)
  call i32 @fp_set_insert(ptr %fpset, i64 %fpv)
  call i32 @buf_push_ptr(ptr %states_buf, ptr %st)
  br i1 %has_fmap, label %put_fm, label %st_cont
put_fm:
  call void @fpidx_put(ptr %fmap, i64 %fpv, i64 %i)
  br label %st_cont
st_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %n
  br i1 %more, label %st_loop, label %finish
finish:
  call i32 @sys_close(i32 %fd)
  store i64 %gen, ptr %gen_p, align 8
  store i64 %n, ptr %dist_p, align 8
  store i64 %depth, ptr %maxd_p, align 8
  store i64 %head, ptr %head_p, align 8
  store i64 %gen, ptr @g_stat_generated, align 8
  store i64 %n, ptr @g_stat_distinct, align 8
  store i64 %depth, ptr @g_stat_diameter, align 8
  ret i32 0
fail_c:
  call i32 @sys_close(i32 %fd)
  br label %fail
fail:
  ret i32 -1
}

; =============================================================================
; Post-BFS transition graph pass (parallel BFS + PROPERTY / -dump dot)
; ctx words: 0 fmap, 1 eu, 2 ev, 3 cur_idx, 4 mod, 5 cfg, 6 scratch, 7 cur_st,
;            8 viol_sym_ptr, 9 flag, 10 state_arena, 11 states_buf, 12 cur_depth
; =============================================================================
; Helper: canonical VIEW / SYMMETRY fingerprint for successor lookup in @fpidx_map during graph pass
define internal i64 @checker_graph_succ_fp(ptr %sc, ptr %mod, ptr %nxt_st) {
entry:
  %vb = load ptr, ptr @g_par_view_body, align 8
  %has_v = icmp ne ptr %vb, null
  br i1 %has_v, label %do_view, label %chk_sym

do_view:
  %vfp = call i64 @checker_eval_view_fp(ptr %sc, ptr %mod, ptr %vb, ptr %nxt_st)
  ret i64 %vfp

chk_sym:
  %np = load i64, ptr @g_view_sym_np, align 8
  %has_sym = icmp sgt i64 %np, 0
  br i1 %has_sym, label %do_sym, label %raw

do_sym:
  %sf = load ptr, ptr @g_view_sym_sf, align 8
  %sf_vp = getelementptr inbounds %SymFactor, ptr %sf, i32 0, i32 0
  %sf_v = load i32, ptr %sf_vp, align 4
  %is_c2 = icmp eq i32 %sf_v, 2
  br i1 %is_c2, label %sym_c2, label %sym_orb

sym_c2:
  %cfp = call i64 @checker_canon_relabel_fp(ptr %sc, ptr %nxt_st, ptr %sf)
  ret i64 %cfp

sym_orb:
  %pa = load ptr, ptr @g_view_sym_pa, align 8
  %la = load ptr, ptr @g_view_sym_la, align 8
  %ll = load i32, ptr @g_view_sym_ll, align 4
  %mo = load i32, ptr @g_view_sym_mo, align 4
  %rfp_p = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 3
  %rfp = load i64, ptr %rfp_p, align 8
  %ofp = call i64 @checker_par_canon_fp(ptr %sc, ptr %nxt_st, i64 %rfp, ptr %pa, ptr %la, i32 %ll, i32 %mo, ptr %sf, i64 %np)
  ret i64 %ofp

raw:
  %nfp_p = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 3
  %nfp = load i64, ptr %nfp_p, align 8
  ret i64 %nfp
}

define internal i32 @checker_graph_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  %c2 = getelementptr inbounds i64, ptr %ctx, i64 2
  %c3 = getelementptr inbounds i64, ptr %ctx, i64 3
  %c4 = getelementptr inbounds i64, ptr %ctx, i64 4
  %c5 = getelementptr inbounds i64, ptr %ctx, i64 5
  %c6 = getelementptr inbounds i64, ptr %ctx, i64 6
  %c7 = getelementptr inbounds i64, ptr %ctx, i64 7
  %c8 = getelementptr inbounds i64, ptr %ctx, i64 8
  %c9 = getelementptr inbounds i64, ptr %ctx, i64 9
  %c10 = getelementptr inbounds i64, ptr %ctx, i64 10
  %c11 = getelementptr inbounds i64, ptr %ctx, i64 11
  %c12 = getelementptr inbounds i64, ptr %ctx, i64 12
  %fmap = load ptr, ptr %c0, align 8
  %eu = load ptr, ptr %c1, align 8
  %ev = load ptr, ptr %c2, align 8
  %cur_idx = load i64, ptr %c3, align 8
  %mod = load ptr, ptr %c4, align 8
  %cfg = load ptr, ptr %c5, align 8
  %sc = load ptr, ptr %c6, align 8
  %cur_st = load ptr, ptr %c7, align 8
  %vsym_p = load ptr, ptr %c8, align 8
  %crc = call i32 @checker_check_constraints(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st)
  %c_ok = icmp eq i32 %crc, 1
  br i1 %c_ok, label %chk_ap, label %ret0

chk_ap:
  %apc = call i32 @checker_check_action_props(ptr %sc, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_st, ptr %vsym_p)
  %ap_v = icmp eq i32 %apc, 1
  br i1 %ap_v, label %viol, label %chk_ap_err

chk_ap_err:
  %ap_e = icmp slt i32 %apc, 0
  br i1 %ap_e, label %ap_eval_err, label %edge

ap_eval_err:
  store i64 2, ptr %c9, align 8
  ret i32 1

edge:
  %c12_e = getelementptr inbounds i64, ptr %ctx, i64 12
  %cd_e = load i64, ptr %c12_e, align 8
  %old_lvl_g = load i64, ptr @g_stat_level, align 8
  %nxt_lvl_g = add i64 %cd_e, 1
  store i64 %nxt_lvl_g, ptr @g_stat_level, align 8
  %nfp = call i64 @checker_graph_succ_fp(ptr %sc, ptr %mod, ptr %nxt_st)
  store i64 %old_lvl_g, ptr @g_stat_level, align 8
  %j = call i64 @fpidx_get(ptr %fmap, i64 %nfp)
  %found = icmp sge i64 %j, 0
  br i1 %found, label %push, label %ret0

push:
  call i32 @buf_push_u32(ptr %eu, i64 %cur_idx)
  call i32 @buf_push_u32(ptr %ev, i64 %j)
  br label %ret0

viol:
  %sa = load ptr, ptr %c10, align 8
  %sbuf = load ptr, ptr %c11, align 8
  %cd = load i64, ptr %c12, align 8
  %cp = call ptr @state_deep_copy_shared(ptr %sa, ptr %sc, ptr %nxt_st)
  %cp_ok = icmp ne ptr %cp, null
  br i1 %cp_ok, label %viol_push, label %viol_ret

viol_push:
  %nd = add i64 %cd, 1
  %nd32 = trunc i64 %nd to i32
  %dp = getelementptr inbounds %State, ptr %cp, i32 0, i32 2
  store i32 %nd32, ptr %dp, align 4
  %pp = getelementptr inbounds %State, ptr %cp, i32 0, i32 4
  store i64 %cur_idx, ptr %pp, align 8
  call i32 @buf_push_ptr(ptr %sbuf, ptr %cp)
  br label %viol_ret

viol_ret:
  store i64 1, ptr %c9, align 8
  ret i32 1

ret0:
  ret i32 0
}

define internal i32 @checker_graph_pass(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %alias_body, ptr %next_node, ptr %states_buf, i64 %N, ptr %fmap, ptr %eu, ptr %ev) {
entry:
  %ctx = alloca [13 x i64], align 8
  %vsym = alloca i32, align 4
  store i32 0, ptr %vsym, align 4
  %ok1 = icmp ne ptr %next_node, null
  %ok2 = icmp sgt i64 %N, 0
  %go = and i1 %ok1, %ok2
  br i1 %go, label %fill, label %ret_ok

fill:
  %sb_dp = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %data0 = load ptr, ptr %sb_dp, align 8
  br label %fill_loop

fill_loop:
  %fi = phi i64 [ 0, %fill ], [ %fi_n, %fill_loop ]
  %fsp = getelementptr inbounds ptr, ptr %data0, i64 %fi
  %fst = load ptr, ptr %fsp, align 8
  %ffp_p = getelementptr inbounds %State, ptr %fst, i32 0, i32 3
  %ffp = load i64, ptr %ffp_p, align 8
  call void @fpidx_put(ptr %fmap, i64 %ffp, i64 %fi)
  %fi_n = add i64 %fi, 1
  %fmore = icmp slt i64 %fi_n, %N
  br i1 %fmore, label %fill_loop, label %setup

setup:
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  %c2 = getelementptr inbounds i64, ptr %ctx, i64 2
  %c3 = getelementptr inbounds i64, ptr %ctx, i64 3
  %c4 = getelementptr inbounds i64, ptr %ctx, i64 4
  %c5 = getelementptr inbounds i64, ptr %ctx, i64 5
  %c6 = getelementptr inbounds i64, ptr %ctx, i64 6
  %c7 = getelementptr inbounds i64, ptr %ctx, i64 7
  %c8 = getelementptr inbounds i64, ptr %ctx, i64 8
  %c9 = getelementptr inbounds i64, ptr %ctx, i64 9
  %c10 = getelementptr inbounds i64, ptr %ctx, i64 10
  %c11 = getelementptr inbounds i64, ptr %ctx, i64 11
  %c12 = getelementptr inbounds i64, ptr %ctx, i64 12
  store ptr %fmap, ptr %c0, align 8
  store ptr %eu, ptr %c1, align 8
  store ptr %ev, ptr %c2, align 8
  store ptr %mod, ptr %c4, align 8
  store ptr %cfg, ptr %c5, align 8
  store ptr %scratch_arena, ptr %c6, align 8
  store ptr %vsym, ptr %c8, align 8
  store i64 0, ptr %c9, align 8
  store ptr %state_arena, ptr %c10, align 8
  store ptr %states_buf, ptr %c11, align 8
  br label %scan

scan:
  %i = phi i64 [ 0, %setup ], [ %i_n, %scan_cont ]
  %data = load ptr, ptr %sb_dp, align 8
  %sp = getelementptr inbounds ptr, ptr %data, i64 %i
  %st = load ptr, ptr %sp, align 8
  %dp = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  %d32 = load i32, ptr %dp, align 4
  %d64 = sext i32 %d32 to i64
  store i64 %i, ptr %c3, align 8
  store ptr %st, ptr %c7, align 8
  store i64 %d64, ptr %c12, align 8
  %n = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %next_node, ptr %st, ptr @checker_graph_cb, ptr %ctx)
  %flag = load i64, ptr %c9, align 8
  %hit = icmp ne i64 %flag, 0
  br i1 %hit, label %report, label %scan_cont

scan_cont:
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %N
  br i1 %more, label %scan, label %ret_ok

report:
  %is_ev_err = icmp eq i64 %flag, 2
  br i1 %is_ev_err, label %ret_err75, label %report_viol

ret_err75:
  ret i32 75

report_viol:
  %vs = load i32, ptr %vsym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %vs)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  %rdata = load ptr, ptr %sb_dp, align 8
  %rlp = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 1
  %rlen = load i64, ptr %rlp, align 8
  %rcnt = ashr i64 %rlen, 3
  %ridx = sub i64 %rcnt, 1
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %rdata, i64 %ridx)
  ret i32 13

ret_ok:
  ret i32 0
}

; =============================================================================
; Action coverage profiling (-coverage N)
; ctx words: 0 cm, 1 gen_ptr, 2 dist_ptr, 3 mod, 4 cfg, 5 scratch
; =============================================================================
define internal i32 @checker_cov_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  %c2 = getelementptr inbounds i64, ptr %ctx, i64 2
  %c3 = getelementptr inbounds i64, ptr %ctx, i64 3
  %c4 = getelementptr inbounds i64, ptr %ctx, i64 4
  %c5 = getelementptr inbounds i64, ptr %ctx, i64 5
  %cm = load ptr, ptr %c0, align 8
  %gp = load ptr, ptr %c1, align 8
  %dp = load ptr, ptr %c2, align 8
  %mod = load ptr, ptr %c3, align 8
  %cfg = load ptr, ptr %c4, align 8
  %sc = load ptr, ptr %c5, align 8
  %g0 = load i64, ptr %gp, align 8
  %g1 = add i64 %g0, 1
  store i64 %g1, ptr %gp, align 8
  %crc = call i32 @checker_check_constraints(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st)
  %c_ok = icmp eq i32 %crc, 1
  br i1 %c_ok, label %chk, label %done
chk:
  %nfp_p = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 3
  %nfp = load i64, ptr %nfp_p, align 8
  %old = call i64 @fpidx_get(ptr %cm, i64 %nfp)
  %is_new = icmp slt i64 %old, 0
  br i1 %is_new, label %add, label %done
add:
  call void @fpidx_put(ptr %cm, i64 %nfp, i64 0)
  %d0 = load i64, ptr %dp, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %dp, align 8
  br label %done
done:
  ret i32 0
}

define internal void @checker_flatten_or(ptr %node, ptr %arr, ptr %cnt_p, i32 %depth) {
entry:
  %n_null = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 16
  %stop = or i1 %n_null, %too_d
  br i1 %stop, label %done, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  switch i32 %k, label %leaf [
    i32 13, label %or_list
    i32 11, label %binary
  ]
or_list:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %has = icmp sgt i64 %cnt, 0
  br i1 %has, label %ol_loop, label %done
ol_loop:
  %i = phi i64 [ 0, %or_list ], [ %i_n, %ol_loop ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %d1 = add i32 %depth, 1
  call void @checker_flatten_or(ptr %ch, ptr %arr, ptr %cnt_p, i32 %d1)
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %ol_loop, label %done
binary:
  %is_or = icmp eq i32 %o, 2
  br i1 %is_or, label %bin_or, label %leaf
bin_or:
  %b0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %b1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %b0 = load ptr, ptr %b0p, align 8
  %b1 = load ptr, ptr %b1p, align 8
  %d2 = add i32 %depth, 1
  call void @checker_flatten_or(ptr %b0, ptr %arr, ptr %cnt_p, i32 %d2)
  call void @checker_flatten_or(ptr %b1, ptr %arr, ptr %cnt_p, i32 %d2)
  br label %done
leaf:
  %lc = load i32, ptr %cnt_p, align 4
  %fit = icmp slt i32 %lc, 64
  br i1 %fit, label %add, label %done
add:
  %lc64 = sext i32 %lc to i64
  %slot = getelementptr inbounds ptr, ptr %arr, i64 %lc64
  store ptr %node, ptr %slot, align 8
  %lc1 = add i32 %lc, 1
  store i32 %lc1, ptr %cnt_p, align 4
  br label %done
done:
  ret void
}

define internal void @checker_cov_label(ptr %mod, ptr %node, i32 %prefix_kind) {
entry:
  ; prints "<Name line L, col 1 to line L, col 1 of module M>: "
  %sym_ok = icmp ne ptr %node, null
  br i1 %sym_ok, label %lbl, label %anon
lbl:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %lp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %line32 = load i32, ptr %lp, align 4
  %line = sext i32 %line32 to i64
  %is_id = icmp eq i32 %k, 4
  %is_call = icmp eq i32 %k, 40
  %named = or i1 %is_id, %is_call
  br i1 %named, label %name_sym, label %name_anon
name_sym:
  call void @checker_print_sym(i32 1, i32 %o)
  br label %rest
name_anon:
  call void @io_write_cstr(i32 1, ptr @.str_cov_anon)
  br label %rest
rest:
  call void @io_write_cstr(i32 1, ptr @.str_cov_line)
  call void @io_write_i64(i32 1, i64 %line)
  call void @io_write_cstr(i32 1, ptr @.str_cov_col)
  call void @io_write_i64(i32 1, i64 %line)
  call void @io_write_cstr(i32 1, ptr @.str_cov_col2)
  %mn_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %mn = load i32, ptr %mn_p, align 4
  call void @checker_print_sym(i32 1, i32 %mn)
  call void @io_write_cstr(i32 1, ptr @.str_cov_close)
  ret void
anon:
  call void @io_write_cstr(i32 1, ptr @.str_cov_anon)
  call void @io_write_cstr(i32 1, ptr @.str_cov_close)
  ret void
}

define internal void @checker_print_coverage(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %init_node, ptr %next_node, ptr %states_arr, i64 %N) {
entry:
  %leaves = alloca [64 x ptr], align 8
  %lcnt_p = alloca i32, align 4
  %gen = alloca [64 x i64], align 8
  %dist = alloca [64 x i64], align 8
  %cm = alloca %FpIdxMap, align 8
  %ctx = alloca [6 x i64], align 8
  store i32 0, ptr %lcnt_p, align 4
  %cm0 = getelementptr inbounds %FpIdxMap, ptr %cm, i32 0, i32 0
  %cm1 = getelementptr inbounds %FpIdxMap, ptr %cm, i32 0, i32 1
  %cm2 = getelementptr inbounds %FpIdxMap, ptr %cm, i32 0, i32 2
  %cm3 = getelementptr inbounds %FpIdxMap, ptr %cm, i32 0, i32 3
  store ptr null, ptr %cm0, align 8
  store ptr null, ptr %cm1, align 8
  store i64 0, ptr %cm2, align 8
  store i64 0, ptr %cm3, align 8
  br label %zero_loop

zero_loop:
  %zi = phi i64 [ 0, %entry ], [ %zi_n, %zero_loop ]
  %zg = getelementptr inbounds i64, ptr %gen, i64 %zi
  %zd = getelementptr inbounds i64, ptr %dist, i64 %zi
  store i64 0, ptr %zg, align 8
  store i64 0, ptr %zd, align 8
  %zi_n = add i64 %zi, 1
  %zmore = icmp slt i64 %zi_n, 64
  br i1 %zmore, label %zero_loop, label %flat

flat:
  call void @checker_flatten_or(ptr %next_node, ptr %leaves, ptr %lcnt_p, i32 0)
  %lcnt32 = load i32, ptr %lcnt_p, align 4
  %lcnt = sext i32 %lcnt32 to i64
  %rc = call i32 @fpidx_init(ptr %cm, i64 4096)
  %mrc = icmp slt i32 %rc, 0
  br i1 %mrc, label %ret, label %seed

seed:
  %has_n = icmp sgt i64 %N, 0
  br i1 %has_n, label %seed_loop, label %print
seed_loop:
  %si = phi i64 [ 0, %seed ], [ %si_n, %seed_cont ]
  %n_init = phi i64 [ 0, %seed ], [ %n_init_n, %seed_cont ]
  %ssp = getelementptr inbounds ptr, ptr %states_arr, i64 %si
  %sst = load ptr, ptr %ssp, align 8
  %spp = getelementptr inbounds %State, ptr %sst, i32 0, i32 4
  %spar = load i64, ptr %spp, align 8
  %is_init = icmp slt i64 %spar, 0
  br i1 %is_init, label %seed_put, label %seed_cont
seed_put:
  %sfp_p = getelementptr inbounds %State, ptr %sst, i32 0, i32 3
  %sfp = load i64, ptr %sfp_p, align 8
  call void @fpidx_put(ptr %cm, i64 %sfp, i64 0)
  br label %seed_cont
seed_cont:
  %inc = zext i1 %is_init to i64
  %n_init_n = add i64 %n_init, %inc
  %si_n = add i64 %si, 1
  %smore = icmp slt i64 %si_n, %N
  br i1 %smore, label %seed_loop, label %sweep_init

sweep_init:
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  %c2 = getelementptr inbounds i64, ptr %ctx, i64 2
  %c3 = getelementptr inbounds i64, ptr %ctx, i64 3
  %c4 = getelementptr inbounds i64, ptr %ctx, i64 4
  %c5 = getelementptr inbounds i64, ptr %ctx, i64 5
  store ptr %cm, ptr %c0, align 8
  store ptr %mod, ptr %c3, align 8
  store ptr %cfg, ptr %c4, align 8
  store ptr %scratch_arena, ptr %c5, align 8
  %has_l = icmp sgt i64 %lcnt, 0
  br i1 %has_l, label %sweep, label %print_n

sweep:
  %ui = phi i64 [ 0, %sweep_init ], [ %ui_n, %sweep_cont ]
  %usp = getelementptr inbounds ptr, ptr %states_arr, i64 %ui
  %ust = load ptr, ptr %usp, align 8
  br label %leaf_loop

leaf_loop:
  %lj = phi i64 [ 0, %sweep ], [ %lj_n, %leaf_cont ]
  %lsl = getelementptr inbounds ptr, ptr %leaves, i64 %lj
  %leaf = load ptr, ptr %lsl, align 8
  %gp = getelementptr inbounds i64, ptr %gen, i64 %lj
  %dp = getelementptr inbounds i64, ptr %dist, i64 %lj
  store ptr %gp, ptr %c1, align 8
  store ptr %dp, ptr %c2, align 8
  %nn = call i64 @eval_next_cb(ptr %scratch_arena, ptr %mod, ptr %leaf, ptr %ust, ptr @checker_cov_cb, ptr %ctx)
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %scratch_arena)
  br label %leaf_cont

leaf_cont:
  %lj_n = add i64 %lj, 1
  %lmore = icmp slt i64 %lj_n, %lcnt
  br i1 %lmore, label %leaf_loop, label %sweep_cont

sweep_cont:
  %ui_n = add i64 %ui, 1
  %umore = icmp slt i64 %ui_n, %N
  br i1 %umore, label %sweep, label %print

print_n:
  br label %print

print:
  %ninit_f = phi i64 [ 0, %seed ], [ %n_init_n, %sweep_cont ], [ %n_init_n, %print_n ]
  call void @io_write_cstr(i32 1, ptr @.str_cov_hdr)
  call void @io_write_cstr(i32 1, ptr @.str_cov_init)
  call void @checker_cov_label_tail(ptr %mod, ptr %init_node)
  call void @io_write_i64(i32 1, i64 %ninit_f)
  call void @io_write_cstr(i32 1, ptr @.str_colon)
  call void @io_write_i64(i32 1, i64 %ninit_f)
  call void @io_write_nl(i32 1)
  br label %sum_loop_init

sum_loop_init:
  br label %sum_loop

sum_loop:
  %mi = phi i64 [ 0, %sum_loop_init ], [ %mi_n, %sum_loop ]
  %sg = phi i64 [ 0, %sum_loop_init ], [ %sg_n, %sum_loop ]
  %sd = phi i64 [ 0, %sum_loop_init ], [ %sd_n, %sum_loop ]
  %more_s = icmp slt i64 %mi, %lcnt
  %mgp = getelementptr inbounds i64, ptr %gen, i64 %mi
  %mdp = getelementptr inbounds i64, ptr %dist, i64 %mi
  %mgv = load i64, ptr %mgp, align 8
  %mdv = load i64, ptr %mdp, align 8
  %sg_add = select i1 %more_s, i64 %mgv, i64 0
  %sd_add = select i1 %more_s, i64 %mdv, i64 0
  %sg_n = add i64 %sg, %sg_add
  %sd_n = add i64 %sd, %sd_add
  %mi_n = add i64 %mi, 1
  %cont_s = icmp slt i64 %mi_n, %lcnt
  br i1 %cont_s, label %sum_loop, label %print_next

print_next:
  call void @io_write_cstr(i32 1, ptr @.str_cov_next)
  call void @checker_cov_label_tail(ptr %mod, ptr %next_node)
  call void @io_write_i64(i32 1, i64 %sd_n)
  call void @io_write_cstr(i32 1, ptr @.str_colon)
  call void @io_write_i64(i32 1, i64 %sg_n)
  call void @io_write_nl(i32 1)
  %has_l2 = icmp sgt i64 %lcnt, 0
  br i1 %has_l2, label %act_loop, label %end

act_loop:
  %ai = phi i64 [ 0, %print_next ], [ %ai_n, %act_loop ]
  %asl = getelementptr inbounds ptr, ptr %leaves, i64 %ai
  %anode = load ptr, ptr %asl, align 8
  %agp = getelementptr inbounds i64, ptr %gen, i64 %ai
  %adp = getelementptr inbounds i64, ptr %dist, i64 %ai
  %agv = load i64, ptr %agp, align 8
  %adv = load i64, ptr %adp, align 8
  call void @io_write_cstr(i32 1, ptr @.str_cov_act)
  call void @checker_cov_label(ptr %mod, ptr %anode, i32 0)
  call void @io_write_i64(i32 1, i64 %adv)
  call void @io_write_cstr(i32 1, ptr @.str_colon)
  call void @io_write_i64(i32 1, i64 %agv)
  call void @io_write_nl(i32 1)
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %lcnt
  br i1 %amore, label %act_loop, label %end

end:
  call void @io_write_cstr(i32 1, ptr @.str_cov_end)
  call void @fpidx_free(ptr %cm)
  ret void

ret:
  ret void
}

; Prints "line L, col 1 to line L, col 1 of module M>: " for a header node.
define internal void @checker_cov_label_tail(ptr %mod, ptr %node) {
entry:
  %has = icmp ne ptr %node, null
  br i1 %has, label %ld, label %zero
ld:
  %lp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %l32 = load i32, ptr %lp, align 4
  %l = sext i32 %l32 to i64
  br label %out
zero:
  br label %out
out:
  %line = phi i64 [ %l, %ld ], [ 0, %zero ]
  call void @io_write_i64(i32 1, i64 %line)
  call void @io_write_cstr(i32 1, ptr @.str_cov_col)
  call void @io_write_i64(i32 1, i64 %line)
  call void @io_write_cstr(i32 1, ptr @.str_cov_col2)
  %mn_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %mn = load i32, ptr %mn_p, align 4
  call void @checker_print_sym(i32 1, i32 %mn)
  call void @io_write_cstr(i32 1, ptr @.str_cov_close)
  ret void
}


; Copies MODULE_REF node %body into %dst and replaces the referenced op name
; (AstNode.int_val) with the interned symbol of %name (C string).
define internal void @checker_make_ref(ptr %dst, ptr %body, ptr %name) {
entry:
  call ptr @rt_memcpy(ptr %dst, ptr %body, i64 64)
  %sym = call i32 @intern_str(ptr %name, i64 4)
  %s64 = sext i32 %sym to i64
  %p4 = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 4
  store i64 %s64, ptr %p4, align 8
  ret void
}

define internal ptr @checker_find_instance(ptr %mod, i32 %alias) {
entry:
  %p_insts = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %insts = load ptr, ptr %p_insts, align 8
  %p_ni = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %ni = load i64, ptr %p_ni, align 8
  %has = icmp sgt i64 %ni, 0
  br i1 %has, label %loop, label %nf
loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %next ]
  %slot = getelementptr inbounds ptr, ptr %insts, i64 %i
  %inst = load ptr, ptr %slot, align 8
  %pa = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 4
  %a64 = load i64, ptr %pa, align 8
  %a32 = trunc i64 %a64 to i32
  %eq = icmp eq i32 %a32, %alias
  br i1 %eq, label %found, label %next
next:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %ni
  br i1 %more, label %loop, label %nf
found:
  ret ptr %inst
nf:
  ret ptr null
}

; Refinement step check for `PROPERTY M!Spec`: returns 1 if transition cur->nxt
; is an abstract M!Next step OR a stuttering step (all substituted exprs unchanged).
define internal i32 @checker_refine_trans(ptr %sc, ptr %mod, ptr %body, ptr %cur, ptr %nxt, ptr %syn) {
entry:
  %env_c = alloca %Env, align 8
  %env_n = alloca %Env, align 8
  %alias_p = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 1
  %alias = load i32, ptr %alias_p, align 4
  %inst = call ptr @checker_find_instance(ptr %mod, i32 %alias)
  %has_inst = icmp ne ptr %inst, null
  br i1 %has_inst, label %stut_setup, label %do_next

stut_setup:
  %ip = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 9
  %subs = load ptr, ptr %ip, align 8
  %nsub = load i64, ptr %cp, align 8
  %has_sub = icmp sgt i64 %nsub, 0
  br i1 %has_sub, label %sub_loop, label %do_next

sub_loop:
  %si = phi i64 [ 0, %stut_setup ], [ %si_n, %sub_cont ]
  %ssl = getelementptr inbounds ptr, ptr %subs, i64 %si
  %sub = load ptr, ptr %ssl, align 8
  %rp = getelementptr inbounds %AstNode, ptr %sub, i32 0, i32 5
  %rhs = load ptr, ptr %rp, align 8
  %p_su = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  %su = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env_c, ptr %mod, ptr %cur)
  %vc = call ptr @eval_expr(ptr %sc, ptr %env_c, ptr %rhs)
  call void @checker_init_env(ptr %env_n, ptr %mod, ptr %nxt)
  %vn = call ptr @eval_expr(ptr %sc, ptr %env_n, ptr %rhs)
  %vc_ok = icmp ne ptr %vc, null
  %vn_ok = icmp ne ptr %vn, null
  %both = and i1 %vc_ok, %vn_ok
  br i1 %both, label %cmp, label %changed

cmp:
  %eqv = call i32 @val_eq(ptr %vc, ptr %vn)
  %is_eq = icmp ne i32 %eqv, 0
  br i1 %is_eq, label %sub_cont, label %changed

changed:
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  br label %do_next

sub_cont:
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %si_n = add i64 %si, 1
  %smore = icmp slt i64 %si_n, %nsub
  br i1 %smore, label %sub_loop, label %stuttering

stuttering:
  ret i32 1

do_next:
  call void @checker_make_ref(ptr %syn, ptr %body, ptr @.str_nm_next)
  %p_su2 = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  %su2 = load i64, ptr %p_su2, align 8
  %rc = call i32 @eval_action_prop(ptr %sc, ptr %mod, ptr %syn, ptr %cur, ptr %nxt)
  call void @eval_clear_state_cache()
  store i64 %su2, ptr %p_su2, align 8
  %ok = icmp eq i32 %rc, 1
  %r = zext i1 %ok to i32
  ret i32 %r
}


; =============================================================================
; Wave 3 Helpers: Nested LTL matchers, Action Finder, -generateSpecTE, DiskTrace
; =============================================================================
define internal i1 @checker_split_conj2(ptr %n, ptr %out0, ptr %out1) {
entry:
  %isn = icmp eq ptr %n, null
  br i1 %isn, label %no, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_b = icmp eq i32 %k, 11
  %is_and = icmp eq i32 %o, 1
  %ba = and i1 %is_b, %is_and
  br i1 %ba, label %bin, label %chk_al
bin:
  %c0p = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 6
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  store ptr %c0, ptr %out0, align 8
  store ptr %c1, ptr %out1, align 8
  ret i1 true
chk_al:
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %al, label %no
al:
  %cntp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 9
  %cnt = load i64, ptr %cntp, align 8
  %eq2 = icmp eq i64 %cnt, 2
  br i1 %eq2, label %al2, label %no
al2:
  %ip = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 8
  %items = load ptr, ptr %ip, align 8
  %i0p = getelementptr inbounds ptr, ptr %items, i64 0
  %i1p = getelementptr inbounds ptr, ptr %items, i64 1
  %i0 = load ptr, ptr %i0p, align 8
  %i1 = load ptr, ptr %i1p, align 8
  store ptr %i0, ptr %out0, align 8
  store ptr %i1, ptr %out1, align 8
  ret i1 true
no:
  ret i1 false
}

; Matches P /\ <>Q or <>Q /\ P -> out_p = P, out_q = Q
define internal i1 @checker_match_p_and_dia(ptr %n, ptr %out_p, ptr %out_q) {
entry:
  %a_p = alloca ptr, align 8
  %b_p = alloca ptr, align 8
  %ok = call i1 @checker_split_conj2(ptr %n, ptr %a_p, ptr %b_p)
  br i1 %ok, label %chk, label %no
chk:
  %a = load ptr, ptr %a_p, align 8
  %b = load ptr, ptr %b_p, align 8
  %bd = call ptr @checker_tchild(ptr %b, i32 9)
  %b_is_d = icmp ne ptr %bd, null
  br i1 %b_is_d, label %ret_ab, label %chk_rev
ret_ab:
  store ptr %a, ptr %out_p, align 8
  store ptr %bd, ptr %out_q, align 8
  ret i1 true
chk_rev:
  %ad = call ptr @checker_tchild(ptr %a, i32 9)
  %a_is_d = icmp ne ptr %ad, null
  br i1 %a_is_d, label %ret_ba, label %no
ret_ba:
  store ptr %b, ptr %out_p, align 8
  store ptr %ad, ptr %out_q, align 8
  ret i1 true
no:
  ret i1 false
}

; Matches P /\ []<>Q or []<>Q /\ P -> out_p = P, out_q = Q
define internal i1 @checker_match_p_and_ae(ptr %n, ptr %out_p, ptr %out_q) {
entry:
  %a_p = alloca ptr, align 8
  %b_p = alloca ptr, align 8
  %ok = call i1 @checker_split_conj2(ptr %n, ptr %a_p, ptr %b_p)
  br i1 %ok, label %chk, label %no
chk:
  %a = load ptr, ptr %a_p, align 8
  %b = load ptr, ptr %b_p, align 8
  %bb = call ptr @checker_tchild(ptr %b, i32 8)
  %bd = call ptr @checker_tchild(ptr %bb, i32 9)
  %b_ok = icmp ne ptr %bd, null
  br i1 %b_ok, label %ret_ab, label %chk_rev
ret_ab:
  store ptr %a, ptr %out_p, align 8
  store ptr %bd, ptr %out_q, align 8
  ret i1 true
chk_rev:
  %ab = call ptr @checker_tchild(ptr %a, i32 8)
  %ad = call ptr @checker_tchild(ptr %ab, i32 9)
  %a_ok = icmp ne ptr %ad, null
  br i1 %a_ok, label %ret_ba, label %no
ret_ba:
  store ptr %b, ptr %out_p, align 8
  store ptr %ad, ptr %out_q, align 8
  ret i1 true
no:
  ret i1 false
}

; Matches ([]<>P) /\ ([]<>Q) -> out_p = P, out_q = Q
define internal i1 @checker_match_conj_ae(ptr %n, ptr %out_p, ptr %out_q) {
entry:
  %a_p = alloca ptr, align 8
  %b_p = alloca ptr, align 8
  %ok = call i1 @checker_split_conj2(ptr %n, ptr %a_p, ptr %b_p)
  br i1 %ok, label %chk, label %no
chk:
  %a = load ptr, ptr %a_p, align 8
  %b = load ptr, ptr %b_p, align 8
  %ab = call ptr @checker_tchild(ptr %a, i32 8)
  %ad = call ptr @checker_tchild(ptr %ab, i32 9)
  %bb = call ptr @checker_tchild(ptr %b, i32 8)
  %bd = call ptr @checker_tchild(ptr %bb, i32 9)
  %ok1 = icmp ne ptr %ad, null
  %ok2 = icmp ne ptr %bd, null
  %both = and i1 %ok1, %ok2
  br i1 %both, label %yes, label %no
yes:
  store ptr %ad, ptr %out_p, align 8
  store ptr %bd, ptr %out_q, align 8
  ret i1 true
no:
  ret i1 false
}

; Callback for @checker_find_action: ctx = [ target_fp, matched_flag ]
define internal i32 @checker_match_fp_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %tp = getelementptr inbounds i64, ptr %ctx, i64 0
  %tfp = load i64, ptr %tp, align 8
  %fp = call i64 @state_fp(ptr %nxt_st)
  %eq = icmp eq i64 %fp, %tfp
  br i1 %eq, label %hit, label %miss
hit:
  %mp = getelementptr inbounds i64, ptr %ctx, i64 1
  store i64 1, ptr %mp, align 8
  ret i32 1
miss:
  ret i32 0
}

; Identifies which named action disjunct of %next_node produced %prev_st -> %cur_st
define internal i1 @checker_test_action_match(ptr %sc, ptr %mod, ptr %node, ptr %prev_st, i64 %tfp) {
entry:
  %ctx = alloca [2 x i64], align 8
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  store i64 %tfp, ptr %c0, align 8
  store i64 0, ptr %c1, align 8
  %p_su = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  %su = load i64, ptr %p_su, align 8
  %nn = call i64 @eval_next_cb(ptr %sc, ptr %mod, ptr %node, ptr %prev_st, ptr @checker_match_fp_cb, ptr %ctx)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %hit = load i64, ptr %c1, align 8
  %res = icmp ne i64 %hit, 0
  ret i1 %res
}

; Recursively finds the most specific named leaf action disjunct in %node that transitions %prev_st -> %tfp.
define internal i1 @checker_find_action_rec(
    ptr %sc, ptr %mod, ptr %node, ptr %prev_st, i64 %tfp,
    ptr %out_sym, ptr %out_line, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 16
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk

chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %d1 = add i32 %depth, 1
  switch i32 %k, label %ret_no [
    i32 13, label %k_or_list
    i32 11, label %k_binary
    i32 4,  label %k_ident
    i32 40, label %k_call
    i32 20, label %k_quant
    i32 17, label %k_let
  ]

k_or_list:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %has_i = icmp sgt i64 %cnt, 0
  br i1 %has_i, label %ol_loop, label %ret_no

ol_loop:
  %oi = phi i64 [ 0, %k_or_list ], [ %oi_n, %ol_cont ]
  %osl = getelementptr inbounds ptr, ptr %items, i64 %oi
  %och = load ptr, ptr %osl, align 8
  %om = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %och, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  br i1 %om, label %ret_yes, label %ol_cont

ol_cont:
  %oi_n = add i64 %oi, 1
  %omore = icmp slt i64 %oi_n, %cnt
  br i1 %omore, label %ol_loop, label %ret_no

k_binary:
  %is_or = icmp eq i32 %o, 2
  br i1 %is_or, label %bin_or, label %ret_no

bin_or:
  %b0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %b1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %b0 = load ptr, ptr %b0p, align 8
  %b1 = load ptr, ptr %b1p, align 8
  %bm0 = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %b0, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  br i1 %bm0, label %ret_yes, label %bin_or2

bin_or2:
  %bm1 = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %b1, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  br i1 %bm1, label %ret_yes, label %ret_no

k_ident:
  ; First try recursing into the operator body (e.g. Next == StepA \/ StepB) for a more specific disjunct
  %iop = call ptr @module_find_op(ptr %mod, i32 %o)
  %has_iop = icmp ne ptr %iop, null
  br i1 %has_iop, label %ki_rec, label %ki_test

ki_rec:
  %ibp = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %ibp, align 8
  %sub_m = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %ib, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  br i1 %sub_m, label %ret_yes, label %ki_test

ki_test:
  %im = call i1 @checker_test_action_match(ptr %sc, ptr %mod, ptr %node, ptr %prev_st, i64 %tfp)
  br i1 %im, label %ki_hit, label %ret_no

ki_hit:
  store i32 %o, ptr %out_sym, align 4
  br i1 %has_iop, label %ki_def_ln, label %ki_node_ln

ki_def_ln:
  %ilp_d = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 2
  %il32_d = load i32, ptr %ilp_d, align 4
  %il64_d = sext i32 %il32_d to i64
  store i64 %il64_d, ptr %out_line, align 8
  ret i1 true

ki_node_ln:
  %ilp_n = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %il32_n = load i32, ptr %ilp_n, align 4
  %il64_n = sext i32 %il32_n to i64
  store i64 %il64_n, ptr %out_line, align 8
  ret i1 true

k_call:
  ; Calls can be wrapper operators too (Next(args) == A / B). Search their
  ; definitions first so the outer wrapper is only the fallback label.
  %cop0 = call ptr @module_find_op(ptr %mod, i32 %o)
  %has_cop0 = icmp ne ptr %cop0, null
  br i1 %has_cop0, label %kc_recurse, label %kc_test

kc_recurse:
  %cbp0 = getelementptr inbounds %AstNode, ptr %cop0, i32 0, i32 5
  %cb0 = load ptr, ptr %cbp0, align 8
  %cm_sub = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %cb0, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  br i1 %cm_sub, label %ret_yes, label %kc_test

kc_test:
  %cm = call i1 @checker_test_action_match(ptr %sc, ptr %mod, ptr %node, ptr %prev_st, i64 %tfp)
  br i1 %cm, label %kc_hit, label %ret_no

kc_hit:
  store i32 %o, ptr %out_sym, align 4
  br i1 %has_cop0, label %kc_def_ln, label %kc_node_ln

kc_def_ln:
  %clp_d = getelementptr inbounds %AstNode, ptr %cop0, i32 0, i32 2
  %cl32_d = load i32, ptr %clp_d, align 4
  %cl64_d = sext i32 %cl32_d to i64
  store i64 %cl64_d, ptr %out_line, align 8
  ret i1 true

kc_node_ln:
  %clp_n = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %cl32_n = load i32, ptr %clp_n, align 4
  %cl64_n = sext i32 %cl32_n to i64
  store i64 %cl64_n, ptr %out_line, align 8
  ret i1 true

k_quant:
  ; \E x \in S : Body — first prune by testing the whole quantifier
  %is_ex = icmp eq i32 %o, 2
  br i1 %is_ex, label %kq_test, label %ret_no

kq_test:
  %qm = call i1 @checker_test_action_match(ptr %sc, ptr %mod, ptr %node, ptr %prev_st, i64 %tfp)
  br i1 %qm, label %kq_unwrap, label %ret_no

kq_unwrap:
  %qbp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qb = load ptr, ptr %qbp, align 8
  %qb_null = icmp eq ptr %qb, null
  br i1 %qb_null, label %ret_no, label %kq_chk_body

kq_chk_body:
  %qbk_p = getelementptr inbounds %AstNode, ptr %qb, i32 0, i32 0
  %qbo_p = getelementptr inbounds %AstNode, ptr %qb, i32 0, i32 1
  %qbk = load i32, ptr %qbk_p, align 4
  %qbo = load i32, ptr %qbo_p, align 4
  ; Direct named call/ident inside \E x \in S : Act(x)
  %qb_is_id = icmp eq i32 %qbk, 4
  %qb_is_call = icmp eq i32 %qbk, 40
  %qb_named = or i1 %qb_is_id, %qb_is_call
  br i1 %qb_named, label %kq_hit_named, label %kq_chk_or

kq_hit_named:
  store i32 %qbo, ptr %out_sym, align 4
  %qop = call ptr @module_find_op(ptr %mod, i32 %qbo)
  %has_qop = icmp ne ptr %qop, null
  br i1 %has_qop, label %kq_def_ln, label %kq_node_ln

kq_def_ln:
  %qlp_d = getelementptr inbounds %AstNode, ptr %qop, i32 0, i32 2
  %ql32_d = load i32, ptr %qlp_d, align 4
  %ql64_d = sext i32 %ql32_d to i64
  store i64 %ql64_d, ptr %out_line, align 8
  ret i1 true

kq_node_ln:
  %qlp_n = getelementptr inbounds %AstNode, ptr %qb, i32 0, i32 2
  %ql32_n = load i32, ptr %qlp_n, align 4
  %ql64_n = sext i32 %ql32_n to i64
  store i64 %ql64_n, ptr %out_line, align 8
  ret i1 true

kq_chk_or:
  ; Disjunction inside \E x \in S : (Act1(x) \/ Act2(x)) — flatten and test synthetic \E clones!
  %qleaves = alloca [64 x ptr], align 8
  %qlcnt_p = alloca i32, align 4
  %qsyn = alloca %AstNode, align 8
  store i32 0, ptr %qlcnt_p, align 4
  call void @checker_flatten_or(ptr %qb, ptr %qleaves, ptr %qlcnt_p, i32 0)
  %qlcnt32 = load i32, ptr %qlcnt_p, align 4
  %qlcnt = sext i32 %qlcnt32 to i64
  %qhas_l = icmp sgt i64 %qlcnt, 1
  br i1 %qhas_l, label %kq_or_init, label %ret_no

kq_or_init:
  call ptr @rt_memcpy(ptr %qsyn, ptr %node, i64 64)
  %qsyn_c0 = getelementptr inbounds %AstNode, ptr %qsyn, i32 0, i32 5
  br label %kq_or_loop

kq_or_loop:
  %qli = phi i64 [ 0, %kq_or_init ], [ %qli_n, %kq_or_cont ]
  %qlsl = getelementptr inbounds ptr, ptr %qleaves, i64 %qli
  %qlf = load ptr, ptr %qlsl, align 8
  store ptr %qlf, ptr %qsyn_c0, align 8
  %qlm = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %qsyn, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  br i1 %qlm, label %ret_yes, label %kq_or_cont

kq_or_cont:
  %qli_n = add i64 %qli, 1
  %qlmore = icmp slt i64 %qli_n, %qlcnt
  br i1 %qlmore, label %kq_or_loop, label %ret_no

k_let:
  %lm = call i1 @checker_test_action_match(ptr %sc, ptr %mod, ptr %node, ptr %prev_st, i64 %tfp)
  br i1 %lm, label %kl_rec, label %ret_no

kl_rec:
  %lbp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lb = load ptr, ptr %lbp, align 8
  %lres = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %lb, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 %d1)
  ret i1 %lres

ret_yes:
  ret i1 true

ret_no:
  ret i1 false
}

define internal i1 @checker_find_action(ptr %sc, ptr %mod, ptr %next_node, ptr %prev_st, ptr %cur_st, ptr %out_sym, ptr %out_line) {
entry:
  %ok1 = icmp ne ptr %next_node, null
  %ok2 = icmp ne ptr %prev_st, null
  %ok3 = icmp ne ptr %cur_st, null
  %ok12 = and i1 %ok1, %ok2
  %ok = and i1 %ok12, %ok3
  br i1 %ok, label %go, label %no
go:
  %tfp = call i64 @state_fp(ptr %cur_st)
  %res = call i1 @checker_find_action_rec(ptr %sc, ptr %mod, ptr %next_node, ptr %prev_st, i64 %tfp, ptr %out_sym, ptr %out_line, i32 0)
  ret i1 %res
no:
  ret i1 false
}

; Writes <Module>_TTrace.tla containing counterexample trace states (tdata is reversed!)
define internal void @checker_write_spec_te(ptr %mod, ptr %states_arr, ptr %tdata, i64 %n_states) {
entry:
  %path = alloca [256 x i8], align 1
  %mlen_p = alloca i64, align 8
  %has = icmp sgt i64 %n_states, 0
  br i1 %has, label %build_path, label %done
build_path:
  %mn_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %mn = load i32, ptr %mn_p, align 4
  %mstr = call ptr @intern_get_str(i32 %mn, ptr %mlen_p)
  %mlen0 = load i64, ptr %mlen_p, align 8
  %too_big = icmp sgt i64 %mlen0, 220
  %mlen = select i1 %too_big, i64 220, i64 %mlen0
  call ptr @rt_memcpy(ptr %path, ptr %mstr, i64 %mlen)
  %suf_dst = getelementptr inbounds i8, ptr %path, i64 %mlen
  call ptr @rt_memcpy(ptr %suf_dst, ptr @.str_te_suf, i64 12)
  %fd = call i32 @sys_open(ptr %path, i32 1537, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %done, label %hdr
hdr:
  call void @io_write_cstr(i32 %fd, ptr @.str_te_m1)
  call void @checker_print_sym(i32 %fd, i32 %mn)
  call void @io_write_cstr(i32 %fd, ptr @.str_te_m2)
  call void @checker_print_sym(i32 %fd, i32 %mn)
  call void @io_write_cstr(i32 %fd, ptr @.str_te_m3)
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %p_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %vsyms = load ptr, ptr %p_vs, align 8
  br label %st_loop
st_loop:
  %k = phi i64 [ 0, %hdr ], [ %k_n, %st_cont ]
  %rev = sub i64 %n_states, 1
  %pos = sub i64 %rev, %k
  %ip = getelementptr inbounds i64, ptr %tdata, i64 %pos
  %sidx = load i64, ptr %ip, align 8
  %sp = getelementptr inbounds ptr, ptr %states_arr, i64 %sidx
  %st = load ptr, ptr %sp, align 8
  %vp_p = getelementptr inbounds %State, ptr %st, i32 0, i32 0
  %vals = load ptr, ptr %vp_p, align 8
  call void @io_write_cstr(i32 %fd, ptr @.str_te_rec1)
  %has_v = icmp sgt i64 %nv, 0
  br i1 %has_v, label %v_loop, label %st_close
v_loop:
  %vi = phi i64 [ 0, %st_loop ], [ %vi_n, %v_cont ]
  %gt0 = icmp sgt i64 %vi, 0
  br i1 %gt0, label %v_sep, label %v_body
v_sep:
  call void @io_write_cstr(i32 %fd, ptr @.str_te_sep)
  br label %v_body
v_body:
  %vsp = getelementptr inbounds i32, ptr %vsyms, i64 %vi
  %vsym = load i32, ptr %vsp, align 4
  call void @checker_print_sym(i32 %fd, i32 %vsym)
  call void @io_write_cstr(i32 %fd, ptr @.str_te_map)
  %valp = getelementptr inbounds ptr, ptr %vals, i64 %vi
  %val = load ptr, ptr %valp, align 8
  call void @val_print_fd(i32 %fd, ptr %val)
  br label %v_cont
v_cont:
  %vi_n = add i64 %vi, 1
  %vmore = icmp slt i64 %vi_n, %nv
  br i1 %vmore, label %v_loop, label %st_close
st_close:
  call void @io_write_cstr(i32 %fd, ptr @.str_te_rec2)
  %k_n = add i64 %k, 1
  %more = icmp slt i64 %k_n, %n_states
  br i1 %more, label %st_cm, label %st_cont
st_cm:
  call void @io_write_cstr(i32 %fd, ptr @.str_te_cm)
  br label %st_cont
st_cont:
  br i1 %more, label %st_loop, label %ftr
ftr:
  call void @io_write_cstr(i32 %fd, ptr @.str_te_end)
  call void @io_flush_all()
  call i32 @sys_close(i32 %fd)
  br label %done
done:
  ret void
}

; Disk-backed trace store (-disktrace <path>): 40 bytes/entry { fp, parent, depth, act_sym, act_line }
define internal i32 @disktrace_init(ptr %dt, ptr %path, i64 %cap) {
entry:
  %bytes = mul i64 %cap, 40
  %fd = call i32 @sys_open(ptr %path, i32 1538, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %fail, label %trunc
trunc:
  %trc = call i32 @sys_ftruncate(i32 %fd, i64 %bytes)
  %tbad = icmp slt i32 %trc, 0
  br i1 %tbad, label %fail_c, label %map
map:
  %base = call ptr @sys_mmap_file(i32 %fd, i64 %bytes)
  %mbad = icmp eq ptr %base, null
  br i1 %mbad, label %fail_c, label %ok
ok:
  %p0 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 0
  %p2 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 2
  %p3 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 3
  %p4 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 4
  store i32 %fd, ptr %p0, align 4
  store ptr %base, ptr %p2, align 8
  store i64 0, ptr %p3, align 8
  store i64 %cap, ptr %p4, align 8
  ret i32 0
fail_c:
  call i32 @sys_close(i32 %fd)
  br label %fail
fail:
  ret i32 -1
}

define internal void @disktrace_append(ptr %dt, i64 %fp, i64 %parent, i64 %depth, i64 %asym, i64 %aline) {
entry:
  %p2 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 2
  %p3 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 3
  %p4 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 4
  %base = load ptr, ptr %p2, align 8
  %cnt = load i64, ptr %p3, align 8
  %cap = load i64, ptr %p4, align 8
  %ok1 = icmp ne ptr %base, null
  %ok2 = icmp slt i64 %cnt, %cap
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %put, label %done
put:
  %off = mul i64 %cnt, 5
  %q0 = getelementptr inbounds i64, ptr %base, i64 %off
  %o1 = add i64 %off, 1
  %q1 = getelementptr inbounds i64, ptr %base, i64 %o1
  %o2 = add i64 %off, 2
  %q2 = getelementptr inbounds i64, ptr %base, i64 %o2
  %o3 = add i64 %off, 3
  %q3 = getelementptr inbounds i64, ptr %base, i64 %o3
  %o4 = add i64 %off, 4
  %q4 = getelementptr inbounds i64, ptr %base, i64 %o4
  store i64 %fp, ptr %q0, align 8
  store i64 %parent, ptr %q1, align 8
  store i64 %depth, ptr %q2, align 8
  store i64 %asym, ptr %q3, align 8
  store i64 %aline, ptr %q4, align 8
  %cnt1 = add i64 %cnt, 1
  store i64 %cnt1, ptr %p3, align 8
  br label %done
done:
  ret void
}

define internal void @disktrace_free(ptr %dt) {
entry:
  %p0 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 0
  %p2 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 2
  %p4 = getelementptr inbounds %DiskTrace, ptr %dt, i32 0, i32 4
  %fd = load i32, ptr %p0, align 4
  %base = load ptr, ptr %p2, align 8
  %cap = load i64, ptr %p4, align 8
  %has_b = icmp ne ptr %base, null
  br i1 %has_b, label %unmap, label %chk_fd
unmap:
  %bytes = mul i64 %cap, 40
  call i32 @sys_munmap(ptr %base, i64 %bytes)
  br label %chk_fd
chk_fd:
  %has_f = icmp sge i32 %fd, 0
  br i1 %has_f, label %cl, label %done
cl:
  call i32 @sys_close(i32 %fd)
  br label %done
done:
  store i32 -1, ptr %p0, align 4
  store ptr null, ptr %p2, align 8
  ret void
}


; =============================================================================
; Helpers for #193: bound %Env init & recursive temporal AST detector
; =============================================================================
define internal void @checker_init_env_bound(ptr %env, ptr %mod, ptr %state, i32 %bsym, ptr %bval) {
entry:
  %p0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 0
  %p1 = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %p2 = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %p3 = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  %p4 = getelementptr inbounds %Env, ptr %env, i32 0, i32 4
  %p5 = getelementptr inbounds %Env, ptr %env, i32 0, i32 5
  %p6 = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  store ptr %mod, ptr %p0, align 8
  store ptr %state, ptr %p1, align 8
  store ptr null, ptr %p2, align 8
  store ptr null, ptr %p3, align 8
  store ptr %bval, ptr %p4, align 8
  store i32 %bsym, ptr %p5, align 4
  %has_b = icmp ne i32 %bsym, 0
  %fl = select i1 %has_b, i32 32, i32 0
  store i32 %fl, ptr %p6, align 4
  ret void
}

define internal void @checker_add_outer_env(ptr %env, ptr %outer, ptr %mod, ptr %state, i32 %sym, ptr %val) {
entry:
  %has = icmp ne i32 %sym, 0
  br i1 %has, label %bind, label %done
bind:
  call void @checker_init_env_bound(ptr %outer, ptr %mod, ptr %state, i32 %sym, ptr %val)
  %parent = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  store ptr %outer, ptr %parent, align 8
  br label %done
done:
  ret void
}

; Recursively returns true if %node contains AST_TEMPORAL (46) or BOP_LEADSTO (28).
define internal i1 @checker_has_temporal(ptr %mod, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  ; AST_TEMPORAL = 46
  %is_t = icmp eq i32 %k, 46
  br i1 %is_t, label %ret_yes, label %chk_lt
chk_lt:
  ; AST_BINARY(11) with BOP_LEADSTO(28)
  %is_b = icmp eq i32 %k, 11
  %is_l = icmp eq i32 %o, 28
  %bl = and i1 %is_b, %is_l
  br i1 %bl, label %ret_yes, label %chk_id
chk_id:
  ; AST_IDENT (4): follow 0-arg operator in %mod if present
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %follow_id, label %chk_call
follow_id:
  %opn = call ptr @module_find_op(ptr %mod, i32 %o)
  %opn_ok = icmp ne ptr %opn, null
  br i1 %opn_ok, label %follow_id2, label %ret_no
follow_id2:
  %ocnt_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 9
  %ocnt = load i64, ptr %ocnt_p, align 8
  %is_0arg = icmp eq i64 %ocnt, 0
  br i1 %is_0arg, label %follow_id3, label %ret_no
follow_id3:
  %ob_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 5
  %ob = load ptr, ptr %ob_p, align 8
  %d_id = add i32 %depth, 1
  %r_id = call i1 @checker_has_temporal(ptr %mod, ptr %ob, i32 %d_id)
  ret i1 %r_id
chk_call:
  ; AST_CALL (40): check callee body; if false, still scan call args in chk_c0/items
  %is_cl = icmp eq i32 %k, 40
  br i1 %is_cl, label %follow_cl, label %chk_c0
follow_cl:
  %cop = call ptr @module_find_op(ptr %mod, i32 %o)
  %cop_ok = icmp ne ptr %cop, null
  br i1 %cop_ok, label %follow_cl2, label %chk_c0
follow_cl2:
  %cb_p = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cb = load ptr, ptr %cb_p, align 8
  %d_cl = add i32 %depth, 1
  %r_cl = call i1 @checker_has_temporal(ptr %mod, ptr %cb, i32 %d_cl)
  br i1 %r_cl, label %ret_yes, label %chk_c0
chk_c0:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @checker_has_temporal(ptr %mod, ptr %c0, i32 %d1)
  br i1 %r0, label %ret_yes, label %chk_c1
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @checker_has_temporal(ptr %mod, ptr %c1, i32 %d1)
  br i1 %r1, label %ret_yes, label %chk_c2
chk_c2:
  ; Only recurse into child2 on AST_IF (14) / AST_CASE (15) (eval caches %Val/%BcChunk in child2 on other nodes!)
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_items
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @checker_has_temporal(ptr %mod, ptr %c2, i32 %d1)
  br i1 %r2, label %ret_yes, label %chk_items
chk_items:
  ; Never treat i32[] items on AST_BOUND (22) or AST_OP_DEF (42) as %AstNode*[]!
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_no, label %do_items
do_items:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %it_loop, label %ret_no
it_loop:
  %i = phi i64 [ 0, %do_items ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ri = call i1 @checker_has_temporal(ptr %mod, ptr %ch, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_cont
it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %ret_no
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i1 @checker_is_const_level(ptr %mod, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  br i1 %isn, label %ret_no, label %chk_depth
chk_depth:
  %tood = icmp sgt i32 %depth, 32
  br i1 %tood, label %ret_yes, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_p = icmp eq i32 %k, 5
  %is_u = icmp eq i32 %k, 18
  %is_mr = icmp eq i32 %k, 41
  %is_s = icmp eq i32 %k, 45
  %is_t = icmp eq i32 %k, 46
  %pu = or i1 %is_p, %is_u
  %pum = or i1 %pu, %is_mr
  %st = or i1 %is_s, %is_t
  %pust = or i1 %pum, %st
  br i1 %pust, label %ret_no, label %chk_en
chk_en:
  %is_u10 = icmp eq i32 %k, 10
  %is_en6 = icmp eq i32 %o, 6
  %is_en = and i1 %is_u10, %is_en6
  br i1 %is_en, label %ret_no, label %chk_lt
chk_lt:
  %is_b11 = icmp eq i32 %k, 11
  %is_lt28 = icmp eq i32 %o, 28
  %is_lt = and i1 %is_b11, %is_lt28
  br i1 %is_lt, label %ret_no, label %chk_id
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_call
do_id:
  %vi = call i32 @module_find_var(ptr %mod, i32 %o)
  %is_var = icmp sge i32 %vi, 0
  br i1 %is_var, label %ret_no, label %do_id_op
do_id_op:
  %s_tg = call i32 @intern_str(ptr @.s_tlcget_chk, i64 6)
  %s_ts = call i32 @intern_str(ptr @.s_tlcset_chk, i64 6)
  %s_re = call i32 @intern_str(ptr @.s_randelem_chk, i64 13)
  %is_tg = icmp eq i32 %o, %s_tg
  %is_ts = icmp eq i32 %o, %s_ts
  %is_re = icmp eq i32 %o, %s_re
  %t12 = or i1 %is_tg, %is_ts
  %is_impure = or i1 %t12, %is_re
  br i1 %is_impure, label %ret_no, label %do_id_find
do_id_find:
  %opn = call ptr @module_find_op(ptr %mod, i32 %o)
  %opn_ok = icmp ne ptr %opn, null
  br i1 %opn_ok, label %do_id_0arg, label %ret_yes
do_id_0arg:
  %ob_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 5
  %ob = load ptr, ptr %ob_p, align 8
  %ob_ok = icmp ne ptr %ob, null
  br i1 %ob_ok, label %do_id_rec, label %ret_yes
do_id_rec:
  %d_id = add i32 %depth, 1
  %r_id = call i1 @checker_is_const_level(ptr %mod, ptr %ob, i32 %d_id)
  ret i1 %r_id
chk_call:
  %is_cl = icmp eq i32 %k, 40
  br i1 %is_cl, label %do_call, label %chk_c0
do_call:
  %c_tg = call i32 @intern_str(ptr @.s_tlcget_chk, i64 6)
  %c_ts = call i32 @intern_str(ptr @.s_tlcset_chk, i64 6)
  %c_re = call i32 @intern_str(ptr @.s_randelem_chk, i64 13)
  %c_is_tg = icmp eq i32 %o, %c_tg
  %c_is_ts = icmp eq i32 %o, %c_ts
  %c_is_re = icmp eq i32 %o, %c_re
  %c12 = or i1 %c_is_tg, %c_is_ts
  %c_imp = or i1 %c12, %c_is_re
  br i1 %c_imp, label %ret_no, label %do_call_op
do_call_op:
  %cop = call ptr @module_find_op(ptr %mod, i32 %o)
  %cop_ok = icmp ne ptr %cop, null
  br i1 %cop_ok, label %do_call_body, label %chk_c0
do_call_body:
  %cob_p = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cob = load ptr, ptr %cob_p, align 8
  %d_cb = add i32 %depth, 1
  %rcb = call i1 @checker_is_const_level(ptr %mod, ptr %cob, i32 %d_cb)
  br i1 %rcb, label %do_call_chk_params, label %ret_no
do_call_chk_params:
  %cop_psp = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 8
  %cop_npp = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 9
  %cop_ps = load ptr, ptr %cop_psp, align 8
  %cop_np = load i64, ptr %cop_npp, align 8
  %ca_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ca_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ca_it = load ptr, ptr %ca_ip, align 8
  %ca_cn = load i64, ptr %ca_cp, align 8
  %ca_ok1 = icmp ne ptr %ca_it, null
  %ca_ok2 = icmp sgt i64 %ca_cn, 0
  %ca_go = and i1 %ca_ok1, %ca_ok2
  br i1 %ca_go, label %ca_loop, label %ret_yes
ca_loop:
  %cai = phi i64 [ 0, %do_call_chk_params ], [ %cai_n, %ca_cont ]
  %ca_has_p = icmp slt i64 %cai, %cop_np
  %ca_ps_ok = icmp ne ptr %cop_ps, null
  %ca_chk_p = and i1 %ca_has_p, %ca_ps_ok
  br i1 %ca_chk_p, label %ca_test_p, label %ca_eval_arg
ca_test_p:
  %ca_psp = getelementptr inbounds i32, ptr %cop_ps, i64 %cai
  %ca_psym = load i32, ptr %ca_psp, align 4
  %ca_used = call i1 @checker_op_uses_param(ptr %mod, ptr %cob, i32 %ca_psym, i32 0)
  br i1 %ca_used, label %ca_eval_arg, label %ca_cont
ca_eval_arg:
  %ca_sl = getelementptr inbounds ptr, ptr %ca_it, i64 %cai
  %ca_arg = load ptr, ptr %ca_sl, align 8
  %ca_nn = icmp ne ptr %ca_arg, null
  br i1 %ca_nn, label %ca_eval_go, label %ca_cont
ca_eval_go:
  %ca_r = call i1 @checker_is_const_level(ptr %mod, ptr %ca_arg, i32 %d_cb)
  br i1 %ca_r, label %ca_cont, label %ret_no
ca_cont:
  %cai_n = add i64 %cai, 1
  %ca_more = icmp slt i64 %cai_n, %ca_cn
  br i1 %ca_more, label %ca_loop, label %ret_yes
chk_c0:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %do_let, label %chk_c0_go
do_let:
  %d1_let = add i32 %depth, 1
  %lt_bdp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lt_bd = load ptr, ptr %lt_bdp, align 8
  %lt_bd_ok = call i1 @checker_is_const_level(ptr %mod, ptr %lt_bd, i32 %d1_let)
  br i1 %lt_bd_ok, label %do_let_defs, label %ret_no
do_let_defs:
  %lt_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %lt_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lt_it = load ptr, ptr %lt_ip, align 8
  %lt_cn = load i64, ptr %lt_cp, align 8
  %lt_ok1 = icmp ne ptr %lt_it, null
  %lt_ok2 = icmp sgt i64 %lt_cn, 0
  %lt_go = and i1 %lt_ok1, %lt_ok2
  br i1 %lt_go, label %lt_loop, label %ret_yes
lt_loop:
  %lti = phi i64 [ 0, %do_let_defs ], [ %lti_n, %lt_cont ]
  %lt_sl = getelementptr inbounds ptr, ptr %lt_it, i64 %lti
  %lt_def = load ptr, ptr %lt_sl, align 8
  %lt_dnn = icmp ne ptr %lt_def, null
  br i1 %lt_dnn, label %lt_chk_use, label %lt_cont
lt_chk_use:
  %lt_op_p = getelementptr inbounds %AstNode, ptr %lt_def, i32 0, i32 1
  %lt_op = load i32, ptr %lt_op_p, align 4
  %lt_in_bd = call i1 @checker_op_uses_param(ptr %mod, ptr %lt_bd, i32 %lt_op, i32 0)
  br i1 %lt_in_bd, label %lt_chk_def, label %lt_chk_other
lt_chk_other:
  br label %lt_o_loop
lt_o_loop:
  %lto = phi i64 [ 0, %lt_chk_other ], [ %lto_n, %lt_o_next ]
  %lto_done = icmp sge i64 %lto, %lt_cn
  br i1 %lto_done, label %lt_cont, label %lt_o_body
lt_o_body:
  %lto_same = icmp eq i64 %lto, %lti
  br i1 %lto_same, label %lt_o_next, label %lt_o_b2
lt_o_b2:
  %lto_sl = getelementptr inbounds ptr, ptr %lt_it, i64 %lto
  %lto_def = load ptr, ptr %lto_sl, align 8
  %lto_nn = icmp ne ptr %lto_def, null
  br i1 %lto_nn, label %lt_o_b3, label %lt_o_next
lt_o_b3:
  %lto_opp = getelementptr inbounds %AstNode, ptr %lto_def, i32 0, i32 1
  %lto_op = load i32, ptr %lto_opp, align 4
  %lto_u1 = call i1 @checker_op_uses_param(ptr %mod, ptr %lt_bd, i32 %lto_op, i32 0)
  br i1 %lto_u1, label %lt_o_b4, label %lt_o_next
lt_o_b4:
  %lto_rhsp = getelementptr inbounds %AstNode, ptr %lto_def, i32 0, i32 5
  %lto_rhs = load ptr, ptr %lto_rhsp, align 8
  %lto_u2 = call i1 @checker_op_uses_param(ptr %mod, ptr %lto_rhs, i32 %lt_op, i32 0)
  br i1 %lto_u2, label %lt_chk_def, label %lt_o_next
lt_o_next:
  %lto_n = add i64 %lto, 1
  br label %lt_o_loop
lt_chk_def:
  %lt_rhsp = getelementptr inbounds %AstNode, ptr %lt_def, i32 0, i32 5
  %lt_rhs = load ptr, ptr %lt_rhsp, align 8
  %lt_r = call i1 @checker_is_const_level(ptr %mod, ptr %lt_rhs, i32 %d1_let)
  br i1 %lt_r, label %lt_cont, label %ret_no
lt_cont:
  %lti_n = add i64 %lti, 1
  %lt_more = icmp slt i64 %lti_n, %lt_cn
  br i1 %lt_more, label %lt_loop, label %ret_yes
chk_c0_go:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %c0_nn = icmp ne ptr %c0, null
  br i1 %c0_nn, label %do_c0, label %chk_c1
do_c0:
  %r0 = call i1 @checker_is_const_level(ptr %mod, ptr %c0, i32 %d1)
  br i1 %r0, label %chk_c1, label %ret_no
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %c1_nn = icmp ne ptr %c1, null
  br i1 %c1_nn, label %do_c1, label %chk_c2
do_c1:
  %r1 = call i1 @checker_is_const_level(ptr %mod, ptr %c1, i32 %d1)
  br i1 %r1, label %chk_c2, label %ret_no
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_items
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %c2_nn = icmp ne ptr %c2, null
  br i1 %c2_nn, label %do_c2_go, label %chk_items
do_c2_go:
  %r2 = call i1 @checker_is_const_level(ptr %mod, ptr %c2, i32 %d1)
  br i1 %r2, label %chk_items, label %ret_no
chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_yes, label %do_items
do_items:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %it_loop, label %ret_yes
it_loop:
  %i = phi i64 [ 0, %do_items ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ch_nn = icmp ne ptr %ch, null
  br i1 %ch_nn, label %it_chk, label %it_cont
it_chk:
  %ri = call i1 @checker_is_const_level(ptr %mod, ptr %ch, i32 %d1)
  br i1 %ri, label %it_cont, label %ret_no
it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %ret_yes
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i1 @checker_op_uses_param(ptr %mod, ptr %node, i32 %psym, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk
chk:
  %d1 = add i32 %depth, 1
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %opp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %opp, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_call
do_id:
  %hit = icmp eq i32 %o, %psym
  ret i1 %hit
chk_call:
  %is_cl = icmp eq i32 %k, 40
  br i1 %is_cl, label %do_call, label %chk_let
do_call:
  %cl_hit = icmp eq i32 %o, %psym
  br i1 %cl_hit, label %ret_yes, label %do_call_lu
do_call_lu:
  %callee = call ptr @module_find_op(ptr %mod, i32 %o)
  %cal_nn = icmp ne ptr %callee, null
  br i1 %cal_nn, label %do_call_ar, label %chk_c0
do_call_ar:
  %cal_c0p = getelementptr inbounds %AstNode, ptr %callee, i32 0, i32 5
  %cal_c0 = load ptr, ptr %cal_c0p, align 8
  %cal_psp = getelementptr inbounds %AstNode, ptr %callee, i32 0, i32 8
  %cal_ps = load ptr, ptr %cal_psp, align 8
  %cal_npp = getelementptr inbounds %AstNode, ptr %callee, i32 0, i32 9
  %cal_np = load i64, ptr %cal_npp, align 8
  %n_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %n_it = load ptr, ptr %n_ip, align 8
  %n_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %n_cn = load i64, ptr %n_cp, align 8
  %ar_eq = icmp eq i64 %cal_np, %n_cn
  %c0_nn = icmp ne ptr %cal_c0, null
  %ps_nn = icmp ne ptr %cal_ps, null
  %it_nn = icmp ne ptr %n_it, null
  %ok_a = and i1 %ar_eq, %c0_nn
  %ok_b = and i1 %ps_nn, %it_nn
  %ok_c = and i1 %ok_a, %ok_b
  br i1 %ok_c, label %cl_loop_pre, label %chk_c0
cl_loop_pre:
  %n_gt0 = icmp sgt i64 %n_cn, 0
  br i1 %n_gt0, label %cl_loop, label %ret_no
cl_loop:
  %ji = phi i64 [ 0, %cl_loop_pre ], [ %ji_n, %cl_cont ]
  %j_psp = getelementptr inbounds i32, ptr %cal_ps, i64 %ji
  %j_psym = load i32, ptr %j_psp, align 4
  %j_u1 = call i1 @checker_op_uses_param(ptr %mod, ptr %cal_c0, i32 %j_psym, i32 %d1)
  br i1 %j_u1, label %cl_chk_arg, label %cl_cont
cl_chk_arg:
  %j_ap = getelementptr inbounds ptr, ptr %n_it, i64 %ji
  %j_arg = load ptr, ptr %j_ap, align 8
  %j_u2 = call i1 @checker_op_uses_param(ptr %mod, ptr %j_arg, i32 %psym, i32 %d1)
  br i1 %j_u2, label %ret_yes, label %cl_cont
cl_cont:
  %ji_n = add i64 %ji, 1
  %j_more = icmp slt i64 %ji_n, %n_cn
  br i1 %j_more, label %cl_loop, label %ret_no
chk_let:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %do_let, label %chk_c0
do_let:
  %l_bdp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %l_bd = load ptr, ptr %l_bdp, align 8
  %l_ubd = call i1 @checker_op_uses_param(ptr %mod, ptr %l_bd, i32 %psym, i32 %d1)
  br i1 %l_ubd, label %ret_yes, label %do_let_defs
do_let_defs:
  %l_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %l_it = load ptr, ptr %l_ip, align 8
  %l_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %l_cn = load i64, ptr %l_cp, align 8
  %l_ok1 = icmp ne ptr %l_it, null
  %l_ok2 = icmp sgt i64 %l_cn, 0
  %l_go = and i1 %l_ok1, %l_ok2
  br i1 %l_go, label %dl_loop, label %ret_no
dl_loop:
  %li = phi i64 [ 0, %do_let_defs ], [ %li_n, %dl_cont ]
  %l_sl = getelementptr inbounds ptr, ptr %l_it, i64 %li
  %l_def = load ptr, ptr %l_sl, align 8
  %l_dnn = icmp ne ptr %l_def, null
  br i1 %l_dnn, label %dl_chk, label %dl_cont
dl_chk:
  %l_opp = getelementptr inbounds %AstNode, ptr %l_def, i32 0, i32 1
  %l_op = load i32, ptr %l_opp, align 4
  %l_u1 = call i1 @checker_op_uses_param(ptr %mod, ptr %l_bd, i32 %l_op, i32 %d1)
  br i1 %l_u1, label %dl_chk_rhs, label %dl_cont
dl_chk_rhs:
  %l_rhsp = getelementptr inbounds %AstNode, ptr %l_def, i32 0, i32 5
  %l_rhs = load ptr, ptr %l_rhsp, align 8
  %l_u2 = call i1 @checker_op_uses_param(ptr %mod, ptr %l_rhs, i32 %psym, i32 %d1)
  br i1 %l_u2, label %ret_yes, label %dl_cont
dl_cont:
  %li_n = add i64 %li, 1
  %l_more = icmp slt i64 %li_n, %l_cn
  br i1 %l_more, label %dl_loop, label %ret_no
chk_c0:
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @checker_op_uses_param(ptr %mod, ptr %c0, i32 %psym, i32 %d1)
  br i1 %r0, label %ret_yes, label %chk_c1
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @checker_op_uses_param(ptr %mod, ptr %c1, i32 %psym, i32 %d1)
  br i1 %r1, label %ret_yes, label %chk_c2
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @checker_op_uses_param(ptr %mod, ptr %c2, i32 %psym, i32 %d1)
  br i1 %r2, label %ret_yes, label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_no, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %icnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %icnt, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %it_loop, label %ret_no
it_loop:
  %i = phi i64 [ 0, %do_it ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ri = call i1 @checker_op_uses_param(ptr %mod, ptr %ch, i32 %psym, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_cont
it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %icnt
  br i1 %more, label %it_loop, label %ret_no
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i1 @checker_ast_uses_any_sym(ptr %node, ptr %syms, i64 %cnt, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %no_s = icmp sle i64 %cnt, 0
  %stop0 = or i1 %isn, %tood
  %stop = or i1 %stop0, %no_s
  br i1 %stop, label %ret_no, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %chk_id, label %chk_c0
chk_id:
  %p_o = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %o = load i32, ptr %p_o, align 4
  br label %id_loop
id_loop:
  %ii = phi i64 [ 0, %chk_id ], [ %ii_n, %id_next ]
  %idone = icmp sge i64 %ii, %cnt
  br i1 %idone, label %ret_no, label %id_body
id_body:
  %sp = getelementptr inbounds i32, ptr %syms, i64 %ii
  %sv = load i32, ptr %sp, align 4
  %hit = icmp eq i32 %o, %sv
  br i1 %hit, label %ret_yes, label %id_next
id_next:
  %ii_n = add i64 %ii, 1
  br label %id_loop
chk_c0:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @checker_ast_uses_any_sym(ptr %c0, ptr %syms, i64 %cnt, i32 %d1)
  br i1 %r0, label %ret_yes, label %chk_c1
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @checker_ast_uses_any_sym(ptr %c1, ptr %syms, i64 %cnt, i32 %d1)
  br i1 %r1, label %ret_yes, label %chk_c2
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @checker_ast_uses_any_sym(ptr %c2, ptr %syms, i64 %cnt, i32 %d1)
  br i1 %r2, label %ret_yes, label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_no, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %icnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %icnt, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %it_loop, label %ret_no
it_loop:
  %i = phi i64 [ 0, %do_it ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ri = call i1 @checker_ast_uses_any_sym(ptr %ch, ptr %syms, i64 %cnt, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_cont
it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %icnt
  br i1 %more, label %it_loop, label %ret_no
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk_ht
chk_ht:
  %ht = call i1 @checker_has_temporal(ptr %mod, ptr %node, i32 0)
  %k0 = load i32, ptr %node, align 4
  %is_q0 = icmp eq i32 %k0, 20
  %ht_or_q = or i1 %ht, %is_q0
  br i1 %ht_or_q, label %chk_kind, label %ret_no
chk_kind:
  %k = load i32, ptr %node, align 4
  %p_o = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %o = load i32, ptr %p_o, align 4
  %d1 = add i32 %depth, 1
  switch i32 %k, label %ret_no [
    i32 4,  label %do_id
    i32 46, label %do_t46
    i32 11, label %do_bin
    i32 14, label %do_if
    i32 20, label %do_quant
    i32 17, label %do_let
  ]
do_id:
  %op = call ptr @module_find_op(ptr %mod, i32 %o)
  %op_ok = icmp ne ptr %op, null
  br i1 %op_ok, label %do_id2, label %ret_no
do_id2:
  %p_np = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ob_ok = icmp ne ptr %ob, null
  %id_go = and i1 %is0, %ob_ok
  br i1 %id_go, label %do_id3, label %ret_no
do_id3:
  %rid = call i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %ob, i32 %d1)
  ret i1 %rid
do_t46:
  ret i1 false
do_bin:
  %p_bl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_br = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bl = load ptr, ptr %p_bl, align 8
  %br_n = load ptr, ptr %p_br, align 8
  %is_or = icmp eq i32 %o, 2
  br i1 %is_or, label %bin_or, label %bin_chk_imp
bin_or:
  %bl_c = call i1 @checker_is_const_level(ptr %mod, ptr %bl, i32 0)
  br i1 %bl_c, label %bin_or_el, label %bin_or_rl
bin_or_el:
  %sup1 = call i32 @eval_set_suppress_err(i32 1)
  %ev1 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bl)
  call i32 @eval_set_suppress_err(i32 %sup1)
  %ev1_t = icmp eq i32 %ev1, 1
  br i1 %ev1_t, label %ret_yes, label %bin_or_rl
bin_or_rl:
  %rl_t = call i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %bl, i32 %d1)
  br i1 %rl_t, label %ret_yes, label %bin_or_r
bin_or_r:
  %br_c = call i1 @checker_is_const_level(ptr %mod, ptr %br_n, i32 0)
  br i1 %br_c, label %bin_or_er, label %bin_or_rr
bin_or_er:
  %sup2 = call i32 @eval_set_suppress_err(i32 1)
  %ev2 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %br_n)
  call i32 @eval_set_suppress_err(i32 %sup2)
  %ev2_t = icmp eq i32 %ev2, 1
  br i1 %ev2_t, label %ret_yes, label %bin_or_rr
bin_or_rr:
  %rr_t = call i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %br_n, i32 %d1)
  ret i1 %rr_t
bin_chk_imp:
  %is_imp = icmp eq i32 %o, 3
  br i1 %is_imp, label %bin_imp, label %ret_no
bin_imp:
  %sup3 = call i32 @eval_set_suppress_err(i32 1)
  %ev3 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bl)
  call i32 @eval_set_suppress_err(i32 %sup3)
  %ev3_f = icmp eq i32 %ev3, 0
  br i1 %ev3_f, label %ret_yes, label %bin_imp_r
bin_imp_r:
  %imp_rc = call i1 @checker_is_const_level(ptr %mod, ptr %br_n, i32 0)
  br i1 %imp_rc, label %bin_imp_er, label %bin_imp_rr
bin_imp_er:
  %sup4 = call i32 @eval_set_suppress_err(i32 1)
  %ev4 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %br_n)
  call i32 @eval_set_suppress_err(i32 %sup4)
  %ev4_t = icmp eq i32 %ev4, 1
  br i1 %ev4_t, label %ret_yes, label %bin_imp_rr
bin_imp_rr:
  %imp_rt = call i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %br_n, i32 %d1)
  ret i1 %imp_rt
do_if:
  %p_ic0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_ic1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %p_ic2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ic0 = load ptr, ptr %p_ic0, align 8
  %ic1 = load ptr, ptr %p_ic1, align 8
  %ic2 = load ptr, ptr %p_ic2, align 8
  %ic0_c = call i1 @checker_is_const_level(ptr %mod, ptr %ic0, i32 0)
  br i1 %ic0_c, label %if_eval_c, label %ret_no
if_eval_c:
  %sup5 = call i32 @eval_set_suppress_err(i32 1)
  %ic0_r = call i32 @eval_bool(ptr %arena, ptr %env, ptr %ic0)
  call i32 @eval_set_suppress_err(i32 %sup5)
  %ic0_ok = icmp sge i32 %ic0_r, 0
  br i1 %ic0_ok, label %if_pick, label %ret_no
if_pick:
  %ic0_t = icmp ne i32 %ic0_r, 0
  %ibr = select i1 %ic0_t, ptr %ic1, ptr %ic2
  %ibr_c = call i1 @checker_is_const_level(ptr %mod, ptr %ibr, i32 0)
  br i1 %ibr_c, label %if_eval_br, label %if_rec_br
if_eval_br:
  %sup6 = call i32 @eval_set_suppress_err(i32 1)
  %ibr_r = call i32 @eval_bool(ptr %arena, ptr %env, ptr %ibr)
  call i32 @eval_set_suppress_err(i32 %sup6)
  %ibr_t = icmp eq i32 %ibr_r, 1
  br i1 %ibr_t, label %ret_yes, label %if_rec_br
if_rec_br:
  %ibr_rec = call i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %ibr, i32 %d1)
  ret i1 %ibr_rec
do_quant:
  %is_fa = icmp eq i32 %o, 1
  %p_qc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qc = load i64, ptr %p_qc, align 8
  %is_c1 = icmp eq i64 %qc, 1
  %q_ok = and i1 %is_fa, %is_c1
  br i1 %q_ok, label %q_dom, label %ret_no
q_dom:
  %p_qi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qi = load ptr, ptr %p_qi, align 8
  %qb0 = load ptr, ptr %qi, align 8
  %p_qd = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %qd = load ptr, ptr %p_qd, align 8
  %sup7 = call i32 @eval_set_suppress_err(i32 1)
  %qdv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %qd)
  call i32 @eval_set_suppress_err(i32 %sup7)
  %qdv_n = icmp eq ptr %qdv, null
  br i1 %qdv_n, label %ret_no, label %q_card
q_card:
  %qcd = call i64 @val_set_card(ptr %qdv)
  %qemp = icmp eq i64 %qcd, 0
  ret i1 %qemp
do_let:
  %p_ld = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_lc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %p_lb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ldefs = load ptr, ptr %p_ld, align 8
  %lcnt = load i64, ptr %p_lc, align 8
  %lbod = load ptr, ptr %p_lb, align 8
  br label %tlet_loop
tlet_loop:
  %li = phi i64 [ 0, %do_let ], [ %lni, %tlet_next ]
  %lcur = phi ptr [ %lbod, %do_let ], [ %lsub, %tlet_next ]
  %ldone = icmp sge i64 %li, %lcnt
  br i1 %ldone, label %tlet_done, label %tlet_body
tlet_body:
  %ld_p = getelementptr inbounds ptr, ptr %ldefs, i64 %li
  %ld = load ptr, ptr %ld_p, align 8
  %p_ldnp = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 9
  %ldnp = load i64, ptr %p_ldnp, align 8
  %ld_0 = icmp eq i64 %ldnp, 0
  %p_ldb = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 5
  %ldb = load ptr, ptr %p_ldb, align 8
  %ldb_c = call i1 @checker_is_const_level(ptr %mod, ptr %ldb, i32 0)
  %ld_can = and i1 %ld_0, %ldb_c
  br i1 %ld_can, label %tlet_eval, label %tlet_skip
tlet_eval:
  %sup8 = call i32 @eval_set_suppress_err(i32 1)
  %ld_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ldb)
  call i32 @eval_set_suppress_err(i32 %sup8)
  %ld_ok = icmp ne ptr %ld_v, null
  br i1 %ld_ok, label %tlet_subst, label %tlet_skip
tlet_subst:
  %p_ldsym = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 1
  %ldsym = load i32, ptr %p_ldsym, align 4
  %lsub_ok = call ptr @checker_subst_ast(ptr %arena, ptr %lcur, i32 %ldsym, ptr %ld_v, i32 0)
  br label %tlet_next
tlet_skip:
  br label %tlet_next
tlet_next:
  %lsub = phi ptr [ %lsub_ok, %tlet_subst ], [ %lcur, %tlet_skip ]
  %lni = add i64 %li, 1
  br label %tlet_loop
tlet_done:
  %rlet = call i1 @checker_is_temporal_tautology(ptr %arena, ptr %mod, ptr %env, ptr %lcur, i32 %d1)
  ret i1 %rlet
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

define internal i32 @checker_has_const_false_conj(ptr %arena, ptr %mod, ptr %env, ptr %node) {
entry:
  %r = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %node, i32 0, i1 true)
  ret i32 %r
}

define internal i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %node, i32 %depth, i1 %allow_expr) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 32
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_0, label %chk_lbl
chk_lbl:
  %flp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl = load i32, ptr %flp, align 4
  %has_lbl = and i32 %fl, 131072
  %is_lbl = icmp ne i32 %has_lbl, 0
  br i1 %is_lbl, label %chk_lbl_allow, label %chk
chk_lbl_allow:
  %lbl_d0 = icmp eq i32 %depth, 0
  %lbl_sp = and i32 %fl, 262144
  %lbl_nsp = icmp eq i32 %lbl_sp, 0
  %lbl_ok0 = and i1 %lbl_d0, %lbl_nsp
  br i1 %lbl_ok0, label %chk_lbl_ht, label %ret_0
chk_lbl_ht:
  %lbl_ht = call i1 @checker_has_temporal(ptr %mod, ptr %node, i32 0)
  br i1 %lbl_ht, label %ret_0, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_b11 = icmp eq i32 %k, 11
  %is_o1 = icmp eq i32 %o, 1
  %is_and = and i1 %is_b11, %is_o1
  br i1 %is_and, label %do_and, label %chk_or
do_and:
  %d1 = add i32 %depth, 1
  %l_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %r_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %l = load ptr, ptr %l_p, align 8
  %r = load ptr, ptr %r_p, align 8
  %rl = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %l, i32 %d1, i1 false)
  %rl_nz = icmp ne i32 %rl, 0
  br i1 %rl_nz, label %ret_rl, label %do_and_r
ret_rl:
  ret i32 %rl
do_and_r:
  %rr = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %r, i32 %d1, i1 false)
  ret i32 %rr
chk_or:
  %is_o2 = icmp eq i32 %o, 2
  %is_or = and i1 %is_b11, %is_o2
  br i1 %is_or, label %ret_0, label %chk_al
chk_al:
  %is_al = icmp eq i32 %k, 12
  br i1 %is_al, label %do_al, label %chk_id
do_al:
  %d2 = add i32 %depth, 1
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %has_it = icmp sgt i64 %cnt, 0
  br i1 %has_it, label %al_loop, label %ret_0
al_loop:
  %ai = phi i64 [ 0, %do_al ], [ %ai_n, %al_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %ai
  %ch = load ptr, ptr %sl, align 8
  %rc = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %ch, i32 %d2, i1 false)
  %rc_nz = icmp ne i32 %rc, 0
  br i1 %rc_nz, label %ret_rc, label %al_cont
ret_rc:
  ret i32 %rc
al_cont:
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %cnt
  br i1 %amore, label %al_loop, label %ret_0
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_let
do_id:
  %id_op = call ptr @module_find_op(ptr %mod, i32 %o)
  %id_ok = icmp ne ptr %id_op, null
  br i1 %id_ok, label %do_id2, label %chk_leaf
do_id2:
  %p_idnp = getelementptr inbounds %AstNode, ptr %id_op, i32 0, i32 9
  %idnp = load i64, ptr %p_idnp, align 8
  %id_z = icmp eq i64 %idnp, 0
  %p_idb = getelementptr inbounds %AstNode, ptr %id_op, i32 0, i32 5
  %idb = load ptr, ptr %p_idb, align 8
  %idb_ok = icmp ne ptr %idb, null
  %id_go = and i1 %id_z, %idb_ok
  br i1 %id_go, label %do_id3, label %chk_leaf
do_id3:
  %idb_k = load i32, ptr %idb, align 4
  %idb_isb = icmp eq i32 %idb_k, 2
  br i1 %idb_isb, label %do_id_litf, label %do_id3_rec
do_id_litf:
  %idb_ivp = getelementptr inbounds %AstNode, ptr %idb, i32 0, i32 4
  %idb_iv = load i64, ptr %idb_ivp, align 8
  %idb_isf = icmp eq i64 %idb_iv, 0
  br i1 %idb_isf, label %do_call_ret1, label %do_id3_rec
do_id3_rec:
  %d3 = add i32 %depth, 1
  %rid = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %idb, i32 %d3, i1 true)
  ret i32 %rid
chk_let:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %do_let, label %chk_call
do_let:
  %p_ldefs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_lcnt  = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %p_lbod  = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ldefs = load ptr, ptr %p_ldefs, align 8
  %lcnt  = load i64, ptr %p_lcnt, align 8
  %lbod  = load ptr, ptr %p_lbod, align 8
  br label %let_loop
let_loop:
  %li = phi i64 [ 0, %do_let ], [ %lni, %let_next ]
  %lcur = phi ptr [ %lbod, %do_let ], [ %lsub, %let_next ]
  %ldone = icmp sge i64 %li, %lcnt
  br i1 %ldone, label %let_done, label %let_body
let_body:
  %ld_p = getelementptr inbounds ptr, ptr %ldefs, i64 %li
  %ld = load ptr, ptr %ld_p, align 8
  %p_ldnp = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 9
  %ldnp = load i64, ptr %p_ldnp, align 8
  %ld_0 = icmp eq i64 %ldnp, 0
  %p_ldb = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 5
  %ldb = load ptr, ptr %p_ldb, align 8
  br i1 %ld_0, label %let_chk_const, label %let_chk_pfalse

let_chk_const:
  %ldb_c = call i1 @checker_is_const_level(ptr %mod, ptr %ldb, i32 0)
  br i1 %ldb_c, label %let_eval, label %let_skip

let_chk_pfalse:
  %ldb_ok = icmp ne ptr %ldb, null
  br i1 %ldb_ok, label %let_chk_pf2, label %let_skip

let_chk_pf2:
  %ldb_k = load i32, ptr %ldb, align 4
  %ldb_isb = icmp eq i32 %ldb_k, 2
  br i1 %ldb_isb, label %let_chk_pf3, label %let_skip

let_chk_pf3:
  %ldb_ivp = getelementptr inbounds %AstNode, ptr %ldb, i32 0, i32 4
  %ldb_iv = load i64, ptr %ldb_ivp, align 8
  %ldb_isf = icmp eq i64 %ldb_iv, 0
  br i1 %ldb_isf, label %let_subst_call, label %let_skip

let_subst_call:
  %p_ldcsym = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 1
  %ldcsym = load i32, ptr %p_ldcsym, align 4
  %lsub_call = call ptr @checker_subst_call_ast(ptr %arena, ptr %lcur, i32 %ldcsym, ptr %ldb, i32 0)
  br label %let_next

let_eval:
  %ld_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ldb)
  %ld_ok = icmp ne ptr %ld_v, null
  br i1 %ld_ok, label %let_subst, label %let_skip
let_subst:
  %p_ldsym = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 1
  %ldsym = load i32, ptr %p_ldsym, align 4
  %lsub_ok = call ptr @checker_subst_ast(ptr %arena, ptr %lcur, i32 %ldsym, ptr %ld_v, i32 0)
  br label %let_next
let_skip:
  br label %let_next
let_next:
  %lsub = phi ptr [ %lsub_ok, %let_subst ], [ %lsub_call, %let_subst_call ], [ %lcur, %let_skip ]
  %lni = add i64 %li, 1
  br label %let_loop
let_done:
  %d4 = add i32 %depth, 1
  %rlet = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %lcur, i32 %d4, i1 %allow_expr)
  ret i32 %rlet
chk_call:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %do_call, label %chk_quant
do_call:
  %cop = call ptr @module_find_op(ptr %mod, i32 %o)
  %cop_ok = icmp ne ptr %cop, null
  br i1 %cop_ok, label %do_call2, label %chk_leaf
do_call2:
  %p_cop_b = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cop_b = load ptr, ptr %p_cop_b, align 8
  %cop_b_ok = icmp ne ptr %cop_b, null
  br i1 %cop_b_ok, label %do_call3, label %chk_leaf
do_call3:
  %cb_k = load i32, ptr %cop_b, align 4
  %cb_is_b = icmp eq i32 %cb_k, 2
  br i1 %cb_is_b, label %do_call_lit_f, label %do_call_chk_id
do_call_lit_f:
  %cb_ivp = getelementptr inbounds %AstNode, ptr %cop_b, i32 0, i32 4
  %cb_iv = load i64, ptr %cb_ivp, align 8
  %cb_isf = icmp eq i64 %cb_iv, 0
  br i1 %cb_isf, label %do_call_ret1, label %ret_0
do_call_ret1:
  ret i32 1
do_call_chk_id:
  %cb_is_id = icmp eq i32 %cb_k, 4
  br i1 %cb_is_id, label %do_call_param, label %ret_0
do_call_param:
  %p_cbsym = getelementptr inbounds %AstNode, ptr %cop_b, i32 0, i32 1
  %cbsym = load i32, ptr %p_cbsym, align 4
  %p_cop_par = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 8
  %p_cop_nc  = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 9
  %cop_par = load ptr, ptr %p_cop_par, align 8
  %cop_nc  = load i64, ptr %p_cop_nc, align 8
  %p_args = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_argc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %args = load ptr, ptr %p_args, align 8
  %argc = load i64, ptr %p_argc, align 8
  %cop_nc_lt = icmp slt i64 %cop_nc, %argc
  %min_c = select i1 %cop_nc_lt, i64 %cop_nc, i64 %argc
  %par_ok = icmp ne ptr %cop_par, null
  %arg_ok = icmp ne ptr %args, null
  %pa_ok = and i1 %par_ok, %arg_ok
  %has_pa = icmp sgt i64 %min_c, 0
  %pa_go = and i1 %pa_ok, %has_pa
  br i1 %pa_go, label %pa_loop, label %ret_0
pa_loop:
  %pai = phi i64 [ 0, %do_call_param ], [ %pai_n, %pa_next ]
  %ps_p = getelementptr inbounds i32, ptr %cop_par, i64 %pai
  %ps_v = load i32, ptr %ps_p, align 4
  %ps_hit = icmp eq i32 %ps_v, %cbsym
  br i1 %ps_hit, label %pa_hit, label %pa_next
pa_hit:
  %arg_slot = getelementptr inbounds ptr, ptr %args, i64 %pai
  %arg_node = load ptr, ptr %arg_slot, align 8
  %d5 = add i32 %depth, 1
  %r_pa = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %arg_node, i32 %d5, i1 %allow_expr)
  ret i32 %r_pa
pa_next:
  %pai_n = add i64 %pai, 1
  %pa_more = icmp slt i64 %pai_n, %min_c
  br i1 %pa_more, label %pa_loop, label %ret_0
chk_quant:
  %is_q = icmp eq i32 %k, 20
  %is_fa = icmp eq i32 %o, 1
  %p_qc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qc = load i64, ptr %p_qc, align 8
  %is_qc1 = icmp eq i64 %qc, 1
  %q_c1 = and i1 %is_q, %is_fa
  %q_ok = and i1 %q_c1, %is_qc1
  br i1 %q_ok, label %do_quant, label %chk_leaf
do_quant:
  %p_qi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qi = load ptr, ptr %p_qi, align 8
  %qi_ok = icmp ne ptr %qi, null
  br i1 %qi_ok, label %do_quant2, label %ret_0
do_quant2:
  %qb0 = load ptr, ptr %qi, align 8
  %qb0_ok = icmp ne ptr %qb0, null
  br i1 %qb0_ok, label %do_quant3, label %ret_0
do_quant3:
  %p_qd = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %qd = load ptr, ptr %p_qd, align 8
  %sup_q = call i32 @eval_set_suppress_err(i32 1)
  %qdv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %qd)
  call i32 @eval_set_suppress_err(i32 %sup_q)
  %qdv_ok = icmp ne ptr %qdv, null
  br i1 %qdv_ok, label %do_quant_card, label %ret_0
do_quant_card:
  %qcd = call i64 @val_set_card(ptr %qdv)
  %qnonemp = icmp sgt i64 %qcd, 0
  br i1 %qnonemp, label %do_quant_body, label %ret_0
do_quant_body:
  %p_qbod = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbod = load ptr, ptr %p_qbod, align 8
  %d6 = add i32 %depth, 1
  %r_qb = call i32 @checker_has_const_false_conj_d(ptr %arena, ptr %mod, ptr %env, ptr %qbod, i32 %d6, i1 %allow_expr)
  ret i32 %r_qb
chk_leaf:
  br i1 %allow_expr, label %chk_leaf_expr, label %chk_leaf_lit
chk_leaf_lit:
  %lf_is_b = icmp eq i32 %k, 2
  br i1 %lf_is_b, label %chk_leaf_lit2, label %chk_leaf_rc
chk_leaf_rc:
  %lf_flp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %lf_fl = load i32, ptr %lf_flp, align 4
  %lf_rc = and i32 %lf_fl, 128
  %lf_is_rc = icmp ne i32 %lf_rc, 0
  br i1 %lf_is_rc, label %eval_c, label %ret_0
chk_leaf_lit2:
  %lf_ivp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %lf_iv = load i64, ptr %lf_ivp, align 8
  %lf_isf = icmp eq i64 %lf_iv, 0
  %lf_res = zext i1 %lf_isf to i32
  ret i32 %lf_res
chk_leaf_expr:
  %is_c = call i1 @checker_is_const_level(ptr %mod, ptr %node, i32 0)
  br i1 %is_c, label %eval_c, label %ret_0
eval_c:
  %sup_e = call i32 @eval_set_suppress_err(i32 1)
  %ev = call i32 @eval_bool(ptr %arena, ptr %env, ptr %node)
  call i32 @eval_set_suppress_err(i32 %sup_e)
  %ev_err = icmp slt i32 %ev, 0
  br i1 %ev_err, label %ret_0, label %eval_chk
eval_chk:
  %ev_f = icmp eq i32 %ev, 0
  %res = zext i1 %ev_f to i32
  ret i32 %res
ret_0:
  ret i32 0
}

; Clones %node in %sc, substituting AST_CALL(op_or_sym == %csym) -> %rep.
define internal ptr @checker_subst_call_ast(ptr %sc, ptr %node, i32 %csym, ptr %rep, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_same, label %clone
ret_same:
  ret ptr %node
clone:
  %dst = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %dst, ptr %node, i64 64)
  %kp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_cl = icmp eq i32 %k, 40
  %is_sym = icmp eq i32 %o, %csym
  %hit = and i1 %is_cl, %is_sym
  br i1 %hit, label %do_subst, label %rec_children
do_subst:
  ret ptr %rep
rec_children:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 6
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  %nc0 = call ptr @checker_subst_call_ast(ptr %sc, ptr %c0, i32 %csym, ptr %rep, i32 %d1)
  %nc1 = call ptr @checker_subst_call_ast(ptr %sc, ptr %c1, i32 %csym, ptr %rep, i32 %d1)
  store ptr %nc0, ptr %c0p, align 8
  store ptr %nc1, ptr %c1p, align 8
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p2 = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 7
  %c2 = load ptr, ptr %c2p2, align 8
  %nc2 = call ptr @checker_subst_call_ast(ptr %sc, ptr %c2, i32 %csym, ptr %rep, i32 %d1)
  store ptr %nc2, ptr %c2p2, align 8
  br label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %done, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %clone_it, label %done
clone_it:
  %ib = shl i64 %cnt, 3
  %nitems = call ptr @arena_alloc(ptr %sc, i64 %ib)
  store ptr %nitems, ptr %ip, align 8
  br label %it_loop
it_loop:
  %ii = phi i64 [ 0, %clone_it ], [ %ii_n, %it_loop ]
  %os = getelementptr inbounds ptr, ptr %items, i64 %ii
  %ov = load ptr, ptr %os, align 8
  %nv = call ptr @checker_subst_call_ast(ptr %sc, ptr %ov, i32 %csym, ptr %rep, i32 %d1)
  %ns = getelementptr inbounds ptr, ptr %nitems, i64 %ii
  store ptr %nv, ptr %ns, align 8
  %ii_n = add i64 %ii, 1
  %more = icmp slt i64 %ii_n, %cnt
  br i1 %more, label %it_loop, label %done
done:
  ret ptr %dst
}


; Clones %node in %sc, substituting AST_IDENT(op_or_sym == %bsym) -> AST_FLAG_RES_CONST (128) with child2 = %bval.
define internal ptr @checker_subst_ast(ptr %sc, ptr %node, i32 %bsym, ptr %bval, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_same, label %clone
ret_same:
  ret ptr %node
clone:
  %dst = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %dst, ptr %node, i64 64)
  %kp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_id = icmp eq i32 %k, 4
  %is_sym = icmp eq i32 %o, %bsym
  %hit = and i1 %is_id, %is_sym
  br i1 %hit, label %do_subst, label %rec_children
do_subst:
  %flp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 3
  %c2p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 7
  store i32 128, ptr %flp, align 4 ; AST_FLAG_RES_CONST
  store ptr %bval, ptr %c2p, align 8
  ret ptr %dst
rec_children:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 6
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  %nc0 = call ptr @checker_subst_ast(ptr %sc, ptr %c0, i32 %bsym, ptr %bval, i32 %d1)
  %nc1 = call ptr @checker_subst_ast(ptr %sc, ptr %c1, i32 %bsym, ptr %bval, i32 %d1)
  store ptr %nc0, ptr %c0p, align 8
  store ptr %nc1, ptr %c1p, align 8
  ; Only recurse child2 on AST_IF (14) / AST_CASE (15)
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p2 = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 7
  %c2 = load ptr, ptr %c2p2, align 8
  %nc2 = call ptr @checker_subst_ast(ptr %sc, ptr %c2, i32 %bsym, ptr %bval, i32 %d1)
  store ptr %nc2, ptr %c2p2, align 8
  br label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %done, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %alloc_it, label %done
alloc_it:
  %ib = shl i64 %cnt, 3
  %nitems = call ptr @arena_alloc(ptr %sc, i64 %ib)
  store ptr %nitems, ptr %ip, align 8
  br label %it_loop
it_loop:
  %i = phi i64 [ 0, %alloc_it ], [ %i_n, %it_loop ]
  %os = getelementptr inbounds ptr, ptr %items, i64 %i
  %ns = getelementptr inbounds ptr, ptr %nitems, i64 %i
  %ch = load ptr, ptr %os, align 8
  %nch = call ptr @checker_subst_ast(ptr %sc, ptr %ch, i32 %bsym, ptr %bval, i32 %d1)
  store ptr %nch, ptr %ns, align 8
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %done
done:
  ret ptr %dst
}

define internal ptr @checker_subst_ast_expr(ptr %sc, ptr %node, i32 %bsym, ptr %bexpr, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_same, label %clone
ret_same:
  ret ptr %node
clone:
  %dst = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %dst, ptr %node, i64 64)
  %kp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_id = icmp eq i32 %k, 4
  %is_sym = icmp eq i32 %o, %bsym
  %hit = and i1 %is_id, %is_sym
  br i1 %hit, label %do_subst, label %rec_children
do_subst:
  %flp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 3
  %ofl = load i32, ptr %flp, align 4
  %olbl = and i32 %ofl, 131072
  %has_olbl = icmp ne i32 %olbl, 0
  br i1 %has_olbl, label %subst_lbl, label %subst_plain
subst_lbl:
  %bc = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %bc, ptr %bexpr, i64 64)
  %bc_flp = getelementptr inbounds %AstNode, ptr %bc, i32 0, i32 3
  %bc_fl0 = load i32, ptr %bc_flp, align 4
  %bc_fl1 = or i32 %bc_fl0, 131072
  store i32 %bc_fl1, ptr %bc_flp, align 4
  ret ptr %bc
subst_plain:
  ret ptr %bexpr
rec_children:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 6
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  %nc0 = call ptr @checker_subst_ast_expr(ptr %sc, ptr %c0, i32 %bsym, ptr %bexpr, i32 %d1)
  %nc1 = call ptr @checker_subst_ast_expr(ptr %sc, ptr %c1, i32 %bsym, ptr %bexpr, i32 %d1)
  store ptr %nc0, ptr %c0p, align 8
  store ptr %nc1, ptr %c1p, align 8
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p2 = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 7
  %c2 = load ptr, ptr %c2p2, align 8
  %nc2 = call ptr @checker_subst_ast_expr(ptr %sc, ptr %c2, i32 %bsym, ptr %bexpr, i32 %d1)
  store ptr %nc2, ptr %c2p2, align 8
  br label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %done, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %alloc_it, label %done
alloc_it:
  %ib = shl i64 %cnt, 3
  %nitems = call ptr @arena_alloc(ptr %sc, i64 %ib)
  store ptr %nitems, ptr %ip, align 8
  br label %it_loop
it_loop:
  %i = phi i64 [ 0, %alloc_it ], [ %i_n, %it_loop ]
  %os = getelementptr inbounds ptr, ptr %items, i64 %i
  %ns = getelementptr inbounds ptr, ptr %nitems, i64 %i
  %ch = load ptr, ptr %os, align 8
  %nch = call ptr @checker_subst_ast_expr(ptr %sc, ptr %ch, i32 %bsym, ptr %bexpr, i32 %d1)
  store ptr %nch, ptr %ns, align 8
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %done
done:
  ret ptr %dst
}

define internal ptr @checker_subst_ast_call(ptr %sc, ptr %node, i32 %fsym, ptr %fdef, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_same, label %clone
ret_same:
  ret ptr %node
clone:
  %dst = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %dst, ptr %node, i64 64)
  %kp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %d1 = add i32 %depth, 1
  %is_call = icmp eq i32 %k, 40
  %is_sym = icmp eq i32 %o, %fsym
  %hit0 = and i1 %is_call, %is_sym
  br i1 %hit0, label %chk_arity, label %rec_children
chk_arity:
  %ip_c = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 8
  %cp_c = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 9
  %args = load ptr, ptr %ip_c, align 8
  %acnt = load i64, ptr %cp_c, align 8
  %f_psp = getelementptr inbounds %AstNode, ptr %fdef, i32 0, i32 8
  %f_npp = getelementptr inbounds %AstNode, ptr %fdef, i32 0, i32 9
  %f_bp  = getelementptr inbounds %AstNode, ptr %fdef, i32 0, i32 5
  %f_ps  = load ptr, ptr %f_psp, align 8
  %f_np  = load i64, ptr %f_npp, align 8
  %f_bod = load ptr, ptr %f_bp, align 8
  %arity_ok = icmp eq i64 %acnt, %f_np
  %bod_ok = icmp ne ptr %f_bod, null
  %do_csubst = and i1 %arity_ok, %bod_ok
  br i1 %do_csubst, label %call_subst_init, label %rec_children
call_subst_init:
  %has_p = icmp sgt i64 %f_np, 0
  br i1 %has_p, label %call_subst_loop, label %call_subst_done
call_subst_loop:
  %pi = phi i64 [ 0, %call_subst_init ], [ %pi_n, %call_subst_loop ]
  %cur_b = phi ptr [ %f_bod, %call_subst_init ], [ %next_b, %call_subst_loop ]
  %psym_p = getelementptr inbounds i32, ptr %f_ps, i64 %pi
  %psym = load i32, ptr %psym_p, align 4
  %arg_p = getelementptr inbounds ptr, ptr %args, i64 %pi
  %arg_raw = load ptr, ptr %arg_p, align 8
  %arg_sub = call ptr @checker_subst_ast_call(ptr %sc, ptr %arg_raw, i32 %fsym, ptr %fdef, i32 %d1)
  %next_b = call ptr @checker_subst_ast_expr(ptr %sc, ptr %cur_b, i32 %psym, ptr %arg_sub, i32 0)
  %pi_n = add i64 %pi, 1
  %pmore = icmp slt i64 %pi_n, %f_np
  br i1 %pmore, label %call_subst_loop, label %call_subst_done
call_subst_done:
  %fin_b = phi ptr [ %f_bod, %call_subst_init ], [ %next_b, %call_subst_loop ]
  %c_flp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 3
  %c_fl = load i32, ptr %c_flp, align 4
  %c_lbl = and i32 %c_fl, 131072
  %has_clbl = icmp ne i32 %c_lbl, 0
  br i1 %has_clbl, label %csubst_lbl, label %csubst_plain
csubst_lbl:
  %fc = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %fc, ptr %fin_b, i64 64)
  %fc_flp = getelementptr inbounds %AstNode, ptr %fc, i32 0, i32 3
  %fc_fl0 = load i32, ptr %fc_flp, align 4
  %fc_fl1 = or i32 %fc_fl0, 131072
  store i32 %fc_fl1, ptr %fc_flp, align 4
  ret ptr %fc
csubst_plain:
  ret ptr %fin_b
rec_children:
  %c0p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 6
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  %nc0 = call ptr @checker_subst_ast_call(ptr %sc, ptr %c0, i32 %fsym, ptr %fdef, i32 %d1)
  %nc1 = call ptr @checker_subst_ast_call(ptr %sc, ptr %c1, i32 %fsym, ptr %fdef, i32 %d1)
  store ptr %nc0, ptr %c0p, align 8
  store ptr %nc1, ptr %c1p, align 8
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p2 = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 7
  %c2 = load ptr, ptr %c2p2, align 8
  %nc2 = call ptr @checker_subst_ast_call(ptr %sc, ptr %c2, i32 %fsym, ptr %fdef, i32 %d1)
  store ptr %nc2, ptr %c2p2, align 8
  br label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %done, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %alloc_it, label %done
alloc_it:
  %ib = shl i64 %cnt, 3
  %nitems = call ptr @arena_alloc(ptr %sc, i64 %ib)
  store ptr %nitems, ptr %ip, align 8
  br label %it_loop
it_loop:
  %i = phi i64 [ 0, %alloc_it ], [ %i_n, %it_loop ]
  %os = getelementptr inbounds ptr, ptr %items, i64 %i
  %ns = getelementptr inbounds ptr, ptr %nitems, i64 %i
  %ch = load ptr, ptr %os, align 8
  %nch = call ptr @checker_subst_ast_call(ptr %sc, ptr %ch, i32 %fsym, ptr %fdef, i32 %d1)
  store ptr %nch, ptr %ns, align 8
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %done
done:
  ret ptr %dst
}


; Helpers for AST_MODULE_REF liveness expansion (e.g. EWD998Chan!EWD998!TD!Live)
define internal ptr @checker_find_submod(ptr %rmod, i32 %msym) {
entry:
  %p_sm = getelementptr inbounds %Module, ptr %rmod, i32 0, i32 12
  %p_ns = getelementptr inbounds %Module, ptr %rmod, i32 0, i32 13
  %sms = load ptr, ptr %p_sm, align 8
  %ns = load i64, ptr %p_ns, align 8
  %has = icmp sgt i64 %ns, 0
  br i1 %has, label %loop, label %nf
loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %next ]
  %sl = getelementptr inbounds ptr, ptr %sms, i64 %i
  %sm = load ptr, ptr %sl, align 8
  %nm = load i32, ptr %sm, align 4
  %eq = icmp eq i32 %nm, %msym
  br i1 %eq, label %found, label %next
next:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %ns
  br i1 %more, label %loop, label %nf
found:
  ret ptr %sm
nf:
  ret ptr null
}

define internal ptr @checker_resolve_modref_mod(ptr %rmod, ptr %node) {
entry:
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %has_c0 = icmp ne ptr %c0, null
  br i1 %has_c0, label %rec, label %base
base:
  %op_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %alias = load i32, ptr %op_p, align 4
  %inst0 = call ptr @checker_find_instance(ptr %rmod, i32 %alias)
  %ok0 = icmp ne ptr %inst0, null
  br i1 %ok0, label %ret_mod0, label %nf
ret_mod0:
  %im0_p = getelementptr inbounds %AstNode, ptr %inst0, i32 0, i32 1
  %im0 = load i32, ptr %im0_p, align 4
  %tm0 = call ptr @checker_find_submod(ptr %rmod, i32 %im0)
  ret ptr %tm0
rec:
  %pmod = call ptr @checker_resolve_modref_mod(ptr %rmod, ptr %c0)
  %pok = icmp ne ptr %pmod, null
  br i1 %pok, label %find_step, label %nf
find_step:
  %iv_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 4
  %iv = load i64, ptr %iv_p, align 8
  %al1 = trunc i64 %iv to i32
  %inst1 = call ptr @checker_find_instance(ptr %pmod, i32 %al1)
  %ok1 = icmp ne ptr %inst1, null
  br i1 %ok1, label %ret_mod1, label %try_root
try_root:
  %inst2 = call ptr @checker_find_instance(ptr %rmod, i32 %al1)
  %ok2 = icmp ne ptr %inst2, null
  br i1 %ok2, label %ret_mod2, label %nf
ret_mod1:
  %im1_p = getelementptr inbounds %AstNode, ptr %inst1, i32 0, i32 1
  %im1 = load i32, ptr %im1_p, align 4
  %tm1 = call ptr @checker_find_submod(ptr %rmod, i32 %im1)
  ret ptr %tm1
ret_mod2:
  %im2_p = getelementptr inbounds %AstNode, ptr %inst2, i32 0, i32 1
  %im2 = load i32, ptr %im2_p, align 4
  %tm2 = call ptr @checker_find_submod(ptr %rmod, i32 %im2)
  ret ptr %tm2
nf:
  ret ptr null
}

; Clones temporal formula %expr from instantiated module, wrapping leaf AST_IDENTs as %ref_node!<sym>
define internal ptr @checker_wrap_modref_idents(ptr %sc, ptr %ref_node, ptr %expr, i32 %depth) {
entry:
  %isn = icmp eq ptr %expr, null
  %tood = icmp sgt i32 %depth, 16
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_same, label %chk
ret_same:
  ret ptr %expr
chk:
  %kp = getelementptr inbounds %AstNode, ptr %expr, i32 0, i32 0
  %k = load i32, ptr %kp, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %wrap_id, label %chk_rec
wrap_id:
  %op_p = getelementptr inbounds %AstNode, ptr %expr, i32 0, i32 1
  %sym = load i32, ptr %op_p, align 4
  %dst = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %dst, ptr %ref_node, i64 64)
  %s64 = sext i32 %sym to i64
  %p4 = getelementptr inbounds %AstNode, ptr %dst, i32 0, i32 4
  store i64 %s64, ptr %p4, align 8
  ret ptr %dst
chk_rec:
  ; Recurse into AST_BINARY(11), AST_UNARY(10), AST_TEMPORAL(46)
  %is_b = icmp eq i32 %k, 11
  %is_u = icmp eq i32 %k, 10
  %is_t = icmp eq i32 %k, 46
  %r1 = or i1 %is_b, %is_u
  %r2 = or i1 %r1, %is_t
  br i1 %r2, label %do_rec, label %ret_same
do_rec:
  %cl = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %cl, ptr %expr, i64 64)
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %cl, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %cl, i32 0, i32 6
  %c0 = load ptr, ptr %c0p, align 8
  %c1 = load ptr, ptr %c1p, align 8
  %nc0 = call ptr @checker_wrap_modref_idents(ptr %sc, ptr %ref_node, ptr %c0, i32 %d1)
  %nc1 = call ptr @checker_wrap_modref_idents(ptr %sc, ptr %ref_node, ptr %c1, i32 %d1)
  store ptr %nc0, ptr %c0p, align 8
  store ptr %nc1, ptr %c1p, align 8
  ret ptr %cl
}

; =============================================================================
; Helper: @checker_expand_prop(sc, mod, node, work_buf, depth) -> i32
; Recursively expands conjunctions (/\), multi-bound/multi-var \A e \in S : ...,
; IF C THEN T ELSE E, and 0-arg op refs into atomic temporal/safety items.
; =============================================================================
define internal i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %node, ptr %work_buf, i32 %depth) {
entry:
  %env_e  = alloca %Env, align 8
  %qlen_p = alloca i64, align 8
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_ok, label %chk

chk:
  %c_flp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %c_fl = load i32, ptr %c_flp, align 4
  %c_lbl = and i32 %c_fl, 131072
  %is_lbl = icmp ne i32 %c_lbl, 0
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %d1 = add i32 %depth, 1
  br i1 %is_lbl, label %chk_lbl_conj, label %chk_sw

chk_lbl_conj:
  %lbl_al = icmp eq i32 %k, 12
  br i1 %lbl_al, label %lbl_split_al, label %chk_lbl_bin

chk_lbl_bin:
  %lbl_b11 = icmp eq i32 %k, 11
  %lbl_o1 = icmp eq i32 %o, 1
  %lbl_band = and i1 %lbl_b11, %lbl_o1
  br i1 %lbl_band, label %lbl_split_bin, label %push_leaf

lbl_split_al:
  %lal_ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %lal_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lal_items = load ptr, ptr %lal_ip, align 8
  %lal_cnt = load i64, ptr %lal_cp, align 8
  %lal_has = icmp sgt i64 %lal_cnt, 0
  br i1 %lal_has, label %lal_loop, label %ret_ok

lal_loop:
  %lai = phi i64 [ 0, %lbl_split_al ], [ %lai_n, %lal_cont ]
  %lasl = getelementptr inbounds ptr, ptr %lal_items, i64 %lai
  %lach0 = load ptr, ptr %lasl, align 8
  %lach = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %lach, ptr %lach0, i64 64)
  %lach_flp = getelementptr inbounds %AstNode, ptr %lach, i32 0, i32 3
  %lach_fl0 = load i32, ptr %lach_flp, align 4
  %lach_fl1 = or i32 %lach_fl0, 393216
  store i32 %lach_fl1, ptr %lach_flp, align 4
  %larc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %lach, ptr %work_buf, i32 %d1)
  %laerr = icmp slt i32 %larc, 0
  br i1 %laerr, label %ret_err, label %lal_cont

lal_cont:
  %lai_n = add i64 %lai, 1
  %lamore = icmp slt i64 %lai_n, %lal_cnt
  br i1 %lamore, label %lal_loop, label %ret_ok

lbl_split_bin:
  %lb0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lb1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %lb0_raw = load ptr, ptr %lb0p, align 8
  %lb1_raw = load ptr, ptr %lb1p, align 8
  %lb0 = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %lb0, ptr %lb0_raw, i64 64)
  %lb0_flp = getelementptr inbounds %AstNode, ptr %lb0, i32 0, i32 3
  %lb0_fl0 = load i32, ptr %lb0_flp, align 4
  %lb0_fl1 = or i32 %lb0_fl0, 393216
  store i32 %lb0_fl1, ptr %lb0_flp, align 4
  %lb1 = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %lb1, ptr %lb1_raw, i64 64)
  %lb1_flp = getelementptr inbounds %AstNode, ptr %lb1, i32 0, i32 3
  %lb1_fl0 = load i32, ptr %lb1_flp, align 4
  %lb1_fl1 = or i32 %lb1_fl0, 393216
  store i32 %lb1_fl1, ptr %lb1_flp, align 4
  %lbrc0 = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %lb0, ptr %work_buf, i32 %d1)
  %lberr0 = icmp slt i32 %lbrc0, 0
  br i1 %lberr0, label %ret_err, label %lbl_split_bin2

lbl_split_bin2:
  %lbrc1 = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %lb1, ptr %work_buf, i32 %d1)
  ret i32 %lbrc1

chk_sw:
  switch i32 %k, label %push_leaf [
    i32 12, label %k_and_list
    i32 11, label %k_binary
    i32 20, label %k_quant
    i32 14, label %k_if
    i32 4,  label %k_ident
    i32 41, label %k_modref
    i32 17, label %k_let
  ]

k_let:
  %kl_dp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %kl_cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %kl_bp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %kl_defs = load ptr, ptr %kl_dp, align 8
  %kl_cnt  = load i64, ptr %kl_cp, align 8
  %kl_bod  = load ptr, ptr %kl_bp, align 8
  call void @checker_init_env(ptr %env_e, ptr %mod, ptr null)
  br label %kl_loop
kl_loop:
  %kli = phi i64 [ 0, %k_let ], [ %klni, %kl_next ]
  %klcur = phi ptr [ %kl_bod, %k_let ], [ %klsub, %kl_next ]
  %kldone = icmp sge i64 %kli, %kl_cnt
  br i1 %kldone, label %kl_done, label %kl_body
kl_body:
  %kld_p = getelementptr inbounds ptr, ptr %kl_defs, i64 %kli
  %kld = load ptr, ptr %kld_p, align 8
  %p_kldsym = getelementptr inbounds %AstNode, ptr %kld, i32 0, i32 1
  %kldsym = load i32, ptr %p_kldsym, align 4
  %p_kldnp = getelementptr inbounds %AstNode, ptr %kld, i32 0, i32 9
  %kldnp = load i64, ptr %p_kldnp, align 8
  %kld_0 = icmp eq i64 %kldnp, 0
  %p_kldb = getelementptr inbounds %AstNode, ptr %kld, i32 0, i32 5
  %kldb = load ptr, ptr %p_kldb, align 8
  br i1 %kld_0, label %kl_chk_const, label %kl_subst_call

kl_chk_const:
  %kldb_c = call i1 @checker_is_const_level(ptr %mod, ptr %kldb, i32 0)
  br i1 %kldb_c, label %kl_eval, label %kl_subst_expr

kl_eval:
  %kl_sup = call i32 @eval_set_suppress_err(i32 1)
  %kld_v = call ptr @eval_expr(ptr %sc, ptr %env_e, ptr %kldb)
  %kl_supr = call i32 @eval_set_suppress_err(i32 %kl_sup)
  %kld_ok = icmp ne ptr %kld_v, null
  br i1 %kld_ok, label %kl_subst, label %kl_subst_expr

kl_subst:
  %klsub_ok = call ptr @checker_subst_ast(ptr %sc, ptr %klcur, i32 %kldsym, ptr %kld_v, i32 0)
  br label %kl_next

kl_subst_expr:
  %klsub_e = call ptr @checker_subst_ast_expr(ptr %sc, ptr %klcur, i32 %kldsym, ptr %kldb, i32 0)
  br label %kl_next

kl_subst_call:
  %klsub_c = call ptr @checker_subst_ast_call(ptr %sc, ptr %klcur, i32 %kldsym, ptr %kld, i32 0)
  br label %kl_next

kl_next:
  %klsub = phi ptr [ %klsub_ok, %kl_subst ], [ %klsub_e, %kl_subst_expr ], [ %klsub_c, %kl_subst_call ]
  %klni = add i64 %kli, 1
  br label %kl_loop
kl_done:
  %kl_rc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %klcur, ptr %work_buf, i32 %d1)
  ret i32 %kl_rc

k_modref:
  ; Unwrap M!...!Op temporal properties (not Spec) by wrapping leaf idents with M!...!<ident>
  %mr_iv_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mr_iv = load i64, ptr %mr_iv_p, align 8
  %mr_msym = trunc i64 %mr_iv to i32
  %mr_spec = call i32 @intern_str(ptr @.str_nm_spec, i64 4)
  %mr_is_spec = icmp eq i32 %mr_msym, %mr_spec
  br i1 %mr_is_spec, label %push_leaf, label %k_mr_resolve

k_mr_resolve:
  %mr_tmod = call ptr @checker_resolve_modref_mod(ptr %mod, ptr %node)
  %mr_tm_ok = icmp ne ptr %mr_tmod, null
  br i1 %mr_tm_ok, label %k_mr_op, label %push_leaf

k_mr_op:
  %mr_op = call ptr @module_find_op(ptr %mr_tmod, i32 %mr_msym)
  %mr_op_ok = icmp ne ptr %mr_op, null
  br i1 %mr_op_ok, label %k_mr_body, label %push_leaf

k_mr_body:
  %mr_bp = getelementptr inbounds %AstNode, ptr %mr_op, i32 0, i32 5
  %mr_b = load ptr, ptr %mr_bp, align 8
  %mr_ht = call i1 @checker_has_temporal(ptr %mr_tmod, ptr %mr_b, i32 0)
  br i1 %mr_ht, label %k_mr_wrap, label %ret_ok

k_mr_wrap:
  %mr_wrapped = call ptr @checker_wrap_modref_idents(ptr %sc, ptr %node, ptr %mr_b, i32 0)
  %mr_rc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %mr_wrapped, ptr %work_buf, i32 %d1)
  ret i32 %mr_rc

k_and_list:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %has_i = icmp sgt i64 %cnt, 0
  br i1 %has_i, label %al_loop, label %ret_ok

al_loop:
  %ai = phi i64 [ 0, %k_and_list ], [ %ai_n, %al_cont ]
  %asl = getelementptr inbounds ptr, ptr %items, i64 %ai
  %ach = load ptr, ptr %asl, align 8
  %arc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %ach, ptr %work_buf, i32 %d1)
  %aerr = icmp slt i32 %arc, 0
  br i1 %aerr, label %ret_err, label %al_cont

al_cont:
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %cnt
  br i1 %amore, label %al_loop, label %ret_ok

k_binary:
  %is_and = icmp eq i32 %o, 1
  br i1 %is_and, label %bin_and, label %push_leaf

bin_and:
  br label %bin_and_split

bin_and_split:
  %b0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %b1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %b0 = load ptr, ptr %b0p, align 8
  %b1 = load ptr, ptr %b1p, align 8
  %brc0 = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %b0, ptr %work_buf, i32 %d1)
  %berr0 = icmp slt i32 %brc0, 0
  br i1 %berr0, label %ret_err, label %bin_and2

bin_and2:
  %brc1 = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %b1, ptr %work_buf, i32 %d1)
  ret i32 %brc1

k_quant:
  ; Unroll \A b0, b1, ... : body (handling multi-bound & multi-var bounds!)
  %is_fa = icmp eq i32 %o, 1
  br i1 %is_fa, label %kq_chk_t, label %push_leaf

kq_chk_t:
  %qbp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbody = load ptr, ptr %qbp, align 8
  %q_ht = call i1 @checker_has_temporal(ptr %mod, ptr %qbody, i32 0)
  br i1 %q_ht, label %kq_unroll, label %push_leaf

kq_unroll:
  %qip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qcp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qitems = load ptr, ptr %qip, align 8
  %qcnt = load i64, ptr %qcp, align 8
  %q_has_b = icmp sgt i64 %qcnt, 0
  br i1 %q_has_b, label %kq_eval_b0, label %ret_err

kq_eval_b0:
  %b0n = load ptr, ptr %qitems, align 8
  %b0_dom_p = getelementptr inbounds %AstNode, ptr %b0n, i32 0, i32 5
  %b0_dom = load ptr, ptr %b0_dom_p, align 8
  %b0_cnt_p = getelementptr inbounds %AstNode, ptr %b0n, i32 0, i32 9
  %b0_cnt = load i64, ptr %b0_cnt_p, align 8
  %b0_has_it = icmp sgt i64 %b0_cnt, 0
  br i1 %b0_has_it, label %kq_s_it, label %kq_s_op

kq_s_it:
  %b0_it_p = getelementptr inbounds %AstNode, ptr %b0n, i32 0, i32 8
  %b0_it = load ptr, ptr %b0_it_p, align 8
  %qsym1 = load i32, ptr %b0_it, align 4
  br label %kq_s_done

kq_s_op:
  %b0_op_p = getelementptr inbounds %AstNode, ptr %b0n, i32 0, i32 1
  %qsym2 = load i32, ptr %b0_op_p, align 4
  br label %kq_s_done

kq_s_done:
  %qsym = phi i32 [ %qsym1, %kq_s_it ], [ %qsym2, %kq_s_op ]
  call void @checker_init_env(ptr %env_e, ptr %mod, ptr null)
  %dv = call ptr @eval_expr(ptr %sc, ptr %env_e, ptr %b0_dom)
  %dv_null = icmp eq ptr %dv, null
  br i1 %dv_null, label %ret_err, label %kq_to_arr

kq_to_arr:
  %qarr = call ptr @val_set_to_array(ptr %sc, ptr %dv, ptr %qlen_p)
  %qlen = load i64, ptr %qlen_p, align 8
  %q_has_el = icmp sgt i64 %qlen, 0
  br i1 %q_has_el, label %kq_build_rest, label %ret_ok

kq_build_rest:
  ; Build %rest_node: if b0_cnt > 1, same quant with b0's items+1; else if qcnt > 1, quant with items+1; else qbody!
  %more_vars = icmp sgt i64 %b0_cnt, 1
  br i1 %more_vars, label %kq_rest_var, label %kq_chk_more_b

kq_rest_var:
  %nb0 = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %nb0, ptr %b0n, i64 64)
  %nb0_it_p = getelementptr inbounds %AstNode, ptr %nb0, i32 0, i32 8
  %nb0_cnt_p = getelementptr inbounds %AstNode, ptr %nb0, i32 0, i32 9
  %old_v_it = load ptr, ptr %nb0_it_p, align 8
  %new_v_it = getelementptr inbounds i32, ptr %old_v_it, i64 1
  %new_v_cnt = sub i64 %b0_cnt, 1
  store ptr %new_v_it, ptr %nb0_it_p, align 8
  store i64 %new_v_cnt, ptr %nb0_cnt_p, align 8
  %nq_items = call ptr @arena_alloc(ptr %sc, i64 %qcnt)
  %q_bytes = shl i64 %qcnt, 3
  %nq_it2 = call ptr @arena_alloc(ptr %sc, i64 %q_bytes)
  call ptr @rt_memcpy(ptr %nq_it2, ptr %qitems, i64 %q_bytes)
  store ptr %nb0, ptr %nq_it2, align 8
  %nq1 = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %nq1, ptr %node, i64 64)
  %nq1_ip = getelementptr inbounds %AstNode, ptr %nq1, i32 0, i32 8
  store ptr %nq_it2, ptr %nq1_ip, align 8
  br label %kq_loop_init

kq_chk_more_b:
  %more_b = icmp sgt i64 %qcnt, 1
  br i1 %more_b, label %kq_rest_b, label %kq_rest_body

kq_rest_b:
  %nq2 = call ptr @arena_alloc(ptr %sc, i64 64)
  call ptr @rt_memcpy(ptr %nq2, ptr %node, i64 64)
  %nq2_ip = getelementptr inbounds %AstNode, ptr %nq2, i32 0, i32 8
  %nq2_cp = getelementptr inbounds %AstNode, ptr %nq2, i32 0, i32 9
  %next_qit = getelementptr inbounds ptr, ptr %qitems, i64 1
  %next_qcnt = sub i64 %qcnt, 1
  store ptr %next_qit, ptr %nq2_ip, align 8
  store i64 %next_qcnt, ptr %nq2_cp, align 8
  br label %kq_loop_init

kq_rest_body:
  br label %kq_loop_init

kq_loop_init:
  %rest_node = phi ptr [ %nq1, %kq_rest_var ], [ %nq2, %kq_rest_b ], [ %qbody, %kq_rest_body ]
  br label %kq_loop

kq_loop:
  %qi = phi i64 [ 0, %kq_loop_init ], [ %qi_n, %kq_cont ]
  %qelp = getelementptr inbounds ptr, ptr %qarr, i64 %qi
  %qel = load ptr, ptr %qelp, align 8
  %sub_n = call ptr @checker_subst_ast(ptr %sc, ptr %rest_node, i32 %qsym, ptr %qel, i32 0)
  %qrc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %sub_n, ptr %work_buf, i32 %d1)
  %qerr = icmp slt i32 %qrc, 0
  br i1 %qerr, label %ret_err, label %kq_cont

kq_cont:
  %qi_n = add i64 %qi, 1
  %qmore = icmp slt i64 %qi_n, %qlen
  br i1 %qmore, label %kq_loop, label %ret_ok

k_if:
  %ic0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ic1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ic2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ic0 = load ptr, ptr %ic0p, align 8
  %ic1 = load ptr, ptr %ic1p, align 8
  %ic2 = load ptr, ptr %ic2p, align 8
  %ic0_c = call i1 @checker_is_const_level(ptr %mod, ptr %ic0, i32 0)
  br i1 %ic0_c, label %k_if_const, label %k_if_chk_t

k_if_const:
  call void @checker_init_env(ptr %env_e, ptr %mod, ptr null)
  %if_sup = call i32 @eval_set_suppress_err(i32 1)
  %ic0_b = call i32 @eval_bool(ptr %sc, ptr %env_e, ptr %ic0)
  %if_supr = call i32 @eval_set_suppress_err(i32 %if_sup)
  %ic0_ok = icmp sge i32 %ic0_b, 0
  br i1 %ic0_ok, label %k_if_pick, label %k_if_chk_t

k_if_pick:
  %ic0_t = icmp ne i32 %ic0_b, 0
  %if_br = select i1 %ic0_t, ptr %ic1, ptr %ic2
  %if_rc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %if_br, ptr %work_buf, i32 %d1)
  ret i32 %if_rc

k_if_chk_t:
  ; IF C THEN T ELSE E -> (C => T) and ((~C) => E)
  %ht_if = call i1 @checker_has_temporal(ptr %mod, ptr %node, i32 0)
  br i1 %ht_if, label %k_if_split, label %push_leaf

k_if_split:
  ; Build C => T
  %imp1 = call ptr @arena_alloc(ptr %sc, i64 64)
  %i1k = getelementptr inbounds %AstNode, ptr %imp1, i32 0, i32 0
  %i1o = getelementptr inbounds %AstNode, ptr %imp1, i32 0, i32 1
  %i1c0 = getelementptr inbounds %AstNode, ptr %imp1, i32 0, i32 5
  %i1c1 = getelementptr inbounds %AstNode, ptr %imp1, i32 0, i32 6
  store i32 11, ptr %i1k, align 4
  store i32 3, ptr %i1o, align 4
  store ptr %ic0, ptr %i1c0, align 8
  store ptr %ic1, ptr %i1c1, align 8
  ; Build ~C
  %notc = call ptr @arena_alloc(ptr %sc, i64 64)
  %nck = getelementptr inbounds %AstNode, ptr %notc, i32 0, i32 0
  %nco = getelementptr inbounds %AstNode, ptr %notc, i32 0, i32 1
  %ncc0 = getelementptr inbounds %AstNode, ptr %notc, i32 0, i32 5
  store i32 10, ptr %nck, align 4
  store i32 1, ptr %nco, align 4
  store ptr %ic0, ptr %ncc0, align 8
  ; Build (~C) => E
  %imp2 = call ptr @arena_alloc(ptr %sc, i64 64)
  %i2k = getelementptr inbounds %AstNode, ptr %imp2, i32 0, i32 0
  %i2o = getelementptr inbounds %AstNode, ptr %imp2, i32 0, i32 1
  %i2c0 = getelementptr inbounds %AstNode, ptr %imp2, i32 0, i32 5
  %i2c1 = getelementptr inbounds %AstNode, ptr %imp2, i32 0, i32 6
  store i32 11, ptr %i2k, align 4
  store i32 3, ptr %i2o, align 4
  store ptr %notc, ptr %i2c0, align 8
  store ptr %ic2, ptr %i2c1, align 8
  %irc1 = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %imp1, ptr %work_buf, i32 %d1)
  %ierr1 = icmp slt i32 %irc1, 0
  br i1 %ierr1, label %ret_err, label %k_if2

k_if2:
  %irc2 = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %imp2, ptr %work_buf, i32 %d1)
  ret i32 %irc2

k_ident:
  %iop = call ptr @module_find_op(ptr %mod, i32 %o)
  %has_iop = icmp ne ptr %iop, null
  br i1 %has_iop, label %ki_chk0, label %push_leaf

ki_chk0:
  %icnt_p = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 9
  %icnt = load i64, ptr %icnt_p, align 8
  %is0 = icmp eq i64 %icnt, 0
  br i1 %is0, label %ki_unw, label %push_leaf

ki_unw:
  %ibp = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %ibp, align 8
  %kirc = call i32 @checker_expand_prop(ptr %sc, ptr %mod, ptr %ib, ptr %work_buf, i32 %d1)
  ret i32 %kirc

push_leaf:
  call i32 @buf_push_ptr(ptr %work_buf, ptr %node)
  ret i32 0

ret_ok:
  ret i32 0

ret_err:
  ret i32 -1
}


; =============================================================================
; Helpers for #217: @checker_has_prime & @checker_match_or_ae_act
; =============================================================================
define internal i1 @checker_has_prime(ptr %mod, ptr %node, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 24
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_p = icmp eq i32 %k, 5
  %is_u = icmp eq i32 %k, 18
  %is_s = icmp eq i32 %k, 45
  %pu = or i1 %is_p, %is_u
  %pus = or i1 %pu, %is_s
  br i1 %pus, label %ret_yes, label %chk_en
chk_en:
  ; AST_UNARY(10) with UOP_ENABLED(6) is state-level (does not depend on next_state)!
  %is_u10 = icmp eq i32 %k, 10
  %is_en6 = icmp eq i32 %o, 6
  %is_en  = and i1 %is_u10, %is_en6
  br i1 %is_en, label %ret_no, label %chk_id
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %follow_id, label %chk_c0
follow_id:
  %opn = call ptr @module_find_op(ptr %mod, i32 %o)
  %opn_ok = icmp ne ptr %opn, null
  br i1 %opn_ok, label %follow_id2, label %ret_no
follow_id2:
  %ocnt_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 9
  %ocnt = load i64, ptr %ocnt_p, align 8
  %is0 = icmp eq i64 %ocnt, 0
  br i1 %is0, label %follow_id3, label %ret_no
follow_id3:
  %ob_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 5
  %ob = load ptr, ptr %ob_p, align 8
  %d_id = add i32 %depth, 1
  %r_id = call i1 @checker_has_prime(ptr %mod, ptr %ob, i32 %d_id)
  ret i1 %r_id
chk_c0:
  %d1 = add i32 %depth, 1
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @checker_has_prime(ptr %mod, ptr %c0, i32 %d1)
  br i1 %r0, label %ret_yes, label %chk_c1
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @checker_has_prime(ptr %mod, ptr %c1, i32 %d1)
  br i1 %r1, label %ret_yes, label %chk_c2
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_it
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @checker_has_prime(ptr %mod, ptr %c2, i32 %d1)
  br i1 %r2, label %ret_yes, label %chk_it
chk_it:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_no, label %do_it
do_it:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %it_loop, label %ret_no
it_loop:
  %i = phi i64 [ 0, %do_it ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ri = call i1 @checker_has_prime(ptr %mod, ptr %ch, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_cont
it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %ret_no
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

; Matches ([]<>P) \/ ([]<><<A>>_v) or ([]<><<A>>_v) \/ ([]<>P) -> out_p = P, out_a = <<A>>_v
define internal i1 @checker_match_or_ae_act(ptr %n, ptr %out_p, ptr %out_a) {
entry:
  %isn = icmp eq ptr %n, null
  br i1 %isn, label %no, label %chk
chk:
  %kp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 0
  %op = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 1
  %k = load i32, ptr %kp, align 4
  %o = load i32, ptr %op, align 4
  %is_b = icmp eq i32 %k, 11
  %is_or = icmp eq i32 %o, 2
  %bo = and i1 %is_b, %is_or
  br i1 %bo, label %from_bin, label %chk_ol
from_bin:
  %c0p = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 5
  %c1p = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 6
  %a0 = load ptr, ptr %c0p, align 8
  %b0 = load ptr, ptr %c1p, align 8
  br label %check_pair
chk_ol:
  %is_ol = icmp eq i32 %k, 13
  br i1 %is_ol, label %ol_cnt, label %no
ol_cnt:
  %cp = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 9
  %cnt = load i64, ptr %cp, align 8
  %eq2 = icmp eq i64 %cnt, 2
  br i1 %eq2, label %from_ol, label %no
from_ol:
  %ip = getelementptr inbounds %AstNode, ptr %n, i32 0, i32 8
  %items = load ptr, ptr %ip, align 8
  %a1 = load ptr, ptr %items, align 8
  %i1p = getelementptr inbounds ptr, ptr %items, i64 1
  %b1 = load ptr, ptr %i1p, align 8
  br label %check_pair
check_pair:
  %a = phi ptr [ %a0, %from_bin ], [ %a1, %from_ol ]
  %b = phi ptr [ %b0, %from_bin ], [ %b1, %from_ol ]
  %ab = call ptr @checker_tchild(ptr %a, i32 8)
  %ad = call ptr @checker_tchild(ptr %ab, i32 9)
  %bb = call ptr @checker_tchild(ptr %b, i32 8)
  %bd = call ptr @checker_tchild(ptr %bb, i32 9)
  %ok1 = icmp ne ptr %ad, null
  %ok2 = icmp ne ptr %bd, null
  %both = and i1 %ok1, %ok2
  br i1 %both, label %chk_kinds, label %no
chk_kinds:
  %ak = call i32 @checker_node_kind(ptr %ad)
  %bk = call i32 @checker_node_kind(ptr %bd)
  %b_is_act = icmp eq i32 %bk, 45
  br i1 %b_is_act, label %ret_ab, label %chk_rev
ret_ab:
  store ptr %ad, ptr %out_p, align 8
  store ptr %bd, ptr %out_a, align 8
  ret i1 true
chk_rev:
  %a_is_act = icmp eq i32 %ak, 45
  br i1 %a_is_act, label %ret_ba, label %no
ret_ba:
  store ptr %bd, ptr %out_p, align 8
  store ptr %ad, ptr %out_a, align 8
  ret i1 true
no:
  ret i1 false
}


; =============================================================================
; Helper: @checker_print_finished_time(i64 %t0_ms)
; Prints TLC-compatible "Finished in XXs\n" or "Finished in MMmin XXs\n".
; =============================================================================
define internal void @checker_print_finished_time(i64 %t0_ms) {
entry:
  %t1 = call i64 @sys_time_ms()
  %d0 = sub i64 %t1, %t0_ms
  %neg = icmp slt i64 %d0, 0
  %d = select i1 %neg, i64 0, i64 %d0
  %secs = sdiv i64 %d, 1000
  call void @io_write_cstr(i32 1, ptr @.str_fin_in)
  %ge60 = icmp sge i64 %secs, 60
  br i1 %ge60, label %fmt_min, label %fmt_sec

fmt_min:
  %mins = sdiv i64 %secs, 60
  %rem  = srem i64 %secs, 60
  %m_lt10 = icmp slt i64 %mins, 10
  br i1 %m_lt10, label %m_pad, label %m_val

m_pad:
  call void @io_write_cstr(i32 1, ptr @.str_fin_zero)
  br label %m_val

m_val:
  call void @io_write_i64(i32 1, i64 %mins)
  call void @io_write_cstr(i32 1, ptr @.str_fin_min)
  %r_lt10 = icmp slt i64 %rem, 10
  br i1 %r_lt10, label %r_pad, label %r_val

r_pad:
  call void @io_write_cstr(i32 1, ptr @.str_fin_zero)
  br label %r_val

r_val:
  call void @io_write_i64(i32 1, i64 %rem)
  call void @io_write_cstr(i32 1, ptr @.str_fin_s)
  ret void

fmt_sec:
  %s_lt10 = icmp slt i64 %secs, 10
  br i1 %s_lt10, label %s_pad, label %s_val

s_pad:
  call void @io_write_cstr(i32 1, ptr @.str_fin_zero)
  br label %s_val

s_val:
  call void @io_write_i64(i32 1, i64 %secs)
  call void @io_write_cstr(i32 1, ptr @.str_fin_s)
  ret void
}


; =============================================================================
; Parallel Post-BFS Transition Graph Pass (@checker_graph_pass_par)
; Expands all N states in parallel across W forked workers into per-worker
; MAP_SHARED edge slabs (zero lock contention!), then merges into CSR edge_u/v.
; =============================================================================
; par_ctx words (i64):
;   0: fmap, 1: slab_base (i64 pairs u,v), 2: edge_cnt_ptr, 3: cur_idx,
;   4: mod, 5: cfg, 6: scratch, 7: cur_st, 8: gctl, 9: slab_cap_edges
define internal i32 @checker_graph_par_cb(ptr %ctx, ptr %nxt_st) {
entry:
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  %c2 = getelementptr inbounds i64, ptr %ctx, i64 2
  %c3 = getelementptr inbounds i64, ptr %ctx, i64 3
  %c4 = getelementptr inbounds i64, ptr %ctx, i64 4
  %c5 = getelementptr inbounds i64, ptr %ctx, i64 5
  %c6 = getelementptr inbounds i64, ptr %ctx, i64 6
  %c7 = getelementptr inbounds i64, ptr %ctx, i64 7
  %c8 = getelementptr inbounds i64, ptr %ctx, i64 8
  %c9 = getelementptr inbounds i64, ptr %ctx, i64 9
  %fmap = load ptr, ptr %c0, align 8
  %slab = load ptr, ptr %c1, align 8
  %ecp  = load ptr, ptr %c2, align 8
  %cur_idx = load i64, ptr %c3, align 8
  %mod  = load ptr, ptr %c4, align 8
  %cfg  = load ptr, ptr %c5, align 8
  %sc   = load ptr, ptr %c6, align 8
  %cur_st = load ptr, ptr %c7, align 8
  %gctl = load ptr, ptr %c8, align 8
  %cap  = load i64, ptr %c9, align 8
  %vsym_l = alloca i32, align 4
  store i32 0, ptr %vsym_l, align 4

  %crc = call i32 @checker_check_constraints(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_st)
  %c_ok = icmp eq i32 %crc, 1
  br i1 %c_ok, label %chk_ap, label %ret0

chk_ap:
  %apc = call i32 @checker_check_action_props(ptr %sc, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_st, ptr %vsym_l)
  %ap_v = icmp eq i32 %apc, 1
  br i1 %ap_v, label %on_viol, label %chk_ap_e

chk_ap_e:
  %ap_e = icmp slt i32 %apc, 0
  br i1 %ap_e, label %on_err, label %rec_edge

rec_edge:
  %cd_p32_p = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 2
  %cd_p32 = load i32, ptr %cd_p32_p, align 4
  %cd_p64 = sext i32 %cd_p32 to i64
  %old_lvl_gp = load i64, ptr @g_stat_level, align 8
  %nxt_lvl_gp = add i64 %cd_p64, 1
  store i64 %nxt_lvl_gp, ptr @g_stat_level, align 8
  %nfp = call i64 @checker_graph_succ_fp(ptr %sc, ptr %mod, ptr %nxt_st)
  store i64 %old_lvl_gp, ptr @g_stat_level, align 8
  %j = call i64 @fpidx_get(ptr %fmap, i64 %nfp)
  %found = icmp sge i64 %j, 0
  br i1 %found, label %push, label %ret0

push:
  %ec = load i64, ptr %ecp, align 8
  %fit = icmp slt i64 %ec, %cap
  br i1 %fit, label %do_push, label %on_err

do_push:
  %off = shl i64 %ec, 1
  %off1 = add i64 %off, 1
  %up = getelementptr inbounds i32, ptr %slab, i64 %off
  %vp = getelementptr inbounds i32, ptr %slab, i64 %off1
  %cu32 = trunc i64 %cur_idx to i32
  %j32  = trunc i64 %j to i32
  store i32 %cu32, ptr %up, align 4
  store i32 %j32, ptr %vp, align 4
  %ec1 = add i64 %ec, 1
  store i64 %ec1, ptr %ecp, align 8
  br label %ret0

on_viol:
  %e1 = getelementptr inbounds i64, ptr %gctl, i64 1
  %cx = cmpxchg ptr %e1, i64 0, i64 13 acq_rel monotonic
  %won = extractvalue { i64, i1 } %cx, 1
  br i1 %won, label %st_viol, label %ret1
st_viol:
  %vs32 = load i32, ptr %vsym_l, align 4
  %vs64 = sext i32 %vs32 to i64
  %e2 = getelementptr inbounds i64, ptr %gctl, i64 2
  %e3 = getelementptr inbounds i64, ptr %gctl, i64 3
  store i64 %vs64, ptr %e2, align 8
  store i64 %cur_idx, ptr %e3, align 8
  br label %ret1

on_err:
  %ee1 = getelementptr inbounds i64, ptr %gctl, i64 1
  %cxe = cmpxchg ptr %ee1, i64 0, i64 75 acq_rel monotonic
  br label %ret1

ret1:
  ret i32 1
ret0:
  ret i32 0
}

define internal void @checker_graph_par_worker(
    i64 %wid, ptr %sc, ptr %mod, ptr %cfg, ptr %next_node,
    ptr %data, i64 %N, ptr %fmap, ptr %gctl, ptr %slab, i64 %slab_cap) {
entry:
  %ctx = alloca [10 x i64], align 8
  %c0 = getelementptr inbounds i64, ptr %ctx, i64 0
  %c1 = getelementptr inbounds i64, ptr %ctx, i64 1
  %c2 = getelementptr inbounds i64, ptr %ctx, i64 2
  %c3 = getelementptr inbounds i64, ptr %ctx, i64 3
  %c4 = getelementptr inbounds i64, ptr %ctx, i64 4
  %c5 = getelementptr inbounds i64, ptr %ctx, i64 5
  %c6 = getelementptr inbounds i64, ptr %ctx, i64 6
  %c7 = getelementptr inbounds i64, ptr %ctx, i64 7
  %c8 = getelementptr inbounds i64, ptr %ctx, i64 8
  %c9 = getelementptr inbounds i64, ptr %ctx, i64 9
  %ec_idx = add i64 %wid, 4
  %ecp = getelementptr inbounds i64, ptr %gctl, i64 %ec_idx
  store i64 0, ptr %ecp, align 8
  store ptr %fmap, ptr %c0, align 8
  store ptr %slab, ptr %c1, align 8
  store ptr %ecp, ptr %c2, align 8
  store ptr %mod, ptr %c4, align 8
  store ptr %cfg, ptr %c5, align 8
  store ptr %sc, ptr %c6, align 8
  store ptr %gctl, ptr %c8, align 8
  store i64 %slab_cap, ptr %c9, align 8
  %e1 = getelementptr inbounds i64, ptr %gctl, i64 1
  br label %chunk_loop

chunk_loop:
  %ev = load atomic i64, ptr %e1 acquire, align 8
  %has_err = icmp ne i64 %ev, 0
  br i1 %has_err, label %done, label %grab

grab:
  %start = atomicrmw add ptr %gctl, i64 64 monotonic, align 8
  %at_end = icmp sge i64 %start, %N
  br i1 %at_end, label %done, label %prep_chunk

prep_chunk:
  %end0 = add i64 %start, 64
  %gt_n = icmp sgt i64 %end0, %N
  %end = select i1 %gt_n, i64 %N, i64 %end0
  br label %st_loop

st_loop:
  %i = phi i64 [ %start, %prep_chunk ], [ %i_n, %st_cont ]
  %sp = getelementptr inbounds ptr, ptr %data, i64 %i
  %st = load ptr, ptr %sp, align 8
  store i64 %i, ptr %c3, align 8
  store ptr %st, ptr %c7, align 8
  %nn = call i64 @eval_next_cb(ptr %sc, ptr %mod, ptr %next_node, ptr %st, ptr @checker_graph_par_cb, ptr %ctx)
  call void @eval_clear_state_cache()
  call void @arena_reset(ptr %sc)
  %ev2 = load atomic i64, ptr %e1 acquire, align 8
  %err2 = icmp ne i64 %ev2, 0
  br i1 %err2, label %done, label %st_cont

st_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %end
  br i1 %more, label %st_loop, label %chunk_loop

done:
  ret void
}

define internal i32 @checker_graph_pass_par(
    ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %alias_body,
    ptr %next_node, ptr %states_buf, i64 %N, ptr %fmap, ptr %eu, ptr %ev, i32 %workers) {
entry:
  %use_par1 = icmp sgt i32 %workers, 1
  %use_par2 = icmp sge i64 %N, 256
  %has_nxt  = icmp ne ptr %next_node, null
  %up12 = and i1 %use_par1, %use_par2
  %do_par = and i1 %up12, %has_nxt
  br i1 %do_par, label %par_init, label %seq_fallback

seq_fallback:
  %seq_rc = call i32 @checker_graph_pass(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr %alias_body, ptr %next_node, ptr %states_buf, i64 %N, ptr %fmap, ptr %eu, ptr %ev)
  ret i32 %seq_rc

par_init:
  %w64_0 = sext i32 %workers to i64
  %w_gt16 = icmp sgt i64 %w64_0, 16
  %W = select i1 %w_gt16, i64 16, i64 %w64_0
  %sb_dp = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %data = load ptr, ptr %sb_dp, align 8
  ; Fill fpidx_map once in parent (read-only across all forked workers!)
  br label %fill_loop

fill_loop:
  %fi = phi i64 [ 0, %par_init ], [ %fi_n, %fill_loop ]
  %fsp = getelementptr inbounds ptr, ptr %data, i64 %fi
  %fst = load ptr, ptr %fsp, align 8
  %ffp_p = getelementptr inbounds %State, ptr %fst, i32 0, i32 3
  %ffp = load i64, ptr %ffp_p, align 8
  call void @fpidx_put(ptr %fmap, i64 %ffp, i64 %fi)
  %fi_n = add i64 %fi, 1
  %fmore = icmp slt i64 %fi_n, %N
  br i1 %fmore, label %fill_loop, label %alloc_shared

alloc_shared:
  %gctl = call ptr @sys_mmap_shared(i64 4096)
  %gctl_null = icmp eq ptr %gctl, null
  br i1 %gctl_null, label %seq_fallback, label %alloc_slabs

alloc_slabs:
  ; 1 GB per worker = 134,217,728 compact i32-pair edges per worker (demand-paged MAP_SHARED)
  %slabs = alloca [128 x ptr], align 8
  %pids  = alloca [128 x i32], align 4
  br label %as_loop

as_loop:
  %ai = phi i64 [ 0, %alloc_slabs ], [ %ai_n, %as_ok ]
  %sl = call ptr @sys_mmap_shared(i64 1073741824)
  %sl_null = icmp eq ptr %sl, null
  br i1 %sl_null, label %as_fail, label %as_ok

as_ok:
  %sl_slot = getelementptr inbounds ptr, ptr %slabs, i64 %ai
  store ptr %sl, ptr %sl_slot, align 8
  %ai_n = add i64 %ai, 1
  %amore = icmp slt i64 %ai_n, %W
  br i1 %amore, label %as_loop, label %fork_workers

as_fail:
  %af_has = icmp sgt i64 %ai, 0
  br i1 %af_has, label %af_loop, label %af_ctl

af_loop:
  %afi = phi i64 [ 0, %as_fail ], [ %afi_n, %af_loop ]
  %af_s = getelementptr inbounds ptr, ptr %slabs, i64 %afi
  %af_p = load ptr, ptr %af_s, align 8
  call i32 @sys_munmap(ptr %af_p, i64 1073741824)
  %afi_n = add i64 %afi, 1
  %af_m = icmp slt i64 %afi_n, %ai
  br i1 %af_m, label %af_loop, label %af_ctl

af_ctl:
  call i32 @sys_munmap(ptr %gctl, i64 4096)
  br label %seq_fallback

fork_workers:
  call void @io_flush_all()
  br label %fk_loop

fk_loop:
  %wi = phi i64 [ 1, %fork_workers ], [ %wi_n, %fk_parent ]
  %pid = call i32 @sys_fork()
  %is_ch = icmp eq i32 %pid, 0
  br i1 %is_ch, label %fk_child, label %fk_parent

fk_child:
  %ch_sl_p = getelementptr inbounds ptr, ptr %slabs, i64 %wi
  %ch_sl = load ptr, ptr %ch_sl_p, align 8
  call void @checker_graph_par_worker(i64 %wi, ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %next_node, ptr %data, i64 %N, ptr %fmap, ptr %gctl, ptr %ch_sl, i64 134217728)
  call void @sys_exit(i32 0)
  unreachable

fk_parent:
  %pid_s = getelementptr inbounds i32, ptr %pids, i64 %wi
  store i32 %pid, ptr %pid_s, align 4
  %wi_n = add i64 %wi, 1
  %wmore = icmp slt i64 %wi_n, %W
  br i1 %wmore, label %fk_loop, label %run_parent

run_parent:
  %p0_sl = load ptr, ptr %slabs, align 8
  call void @checker_graph_par_worker(i64 0, ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %next_node, ptr %data, i64 %N, ptr %fmap, ptr %gctl, ptr %p0_sl, i64 134217728)
  br label %wait_loop

wait_loop:
  %rj = phi i64 [ 1, %run_parent ], [ %rj_n, %wait_cont ]
  %rp_s = getelementptr inbounds i32, ptr %pids, i64 %rj
  %rpid = load i32, ptr %rp_s, align 4
  %r_ok = icmp sgt i32 %rpid, 0
  br i1 %r_ok, label %do_wait, label %wait_cont

do_wait:
  call i32 @sys_wait4(i32 %rpid, ptr null)
  br label %wait_cont

wait_cont:
  %rj_n = add i64 %rj, 1
  %rmore = icmp slt i64 %rj_n, %W
  br i1 %rmore, label %wait_loop, label %check_res

check_res:
  %e1_p = getelementptr inbounds i64, ptr %gctl, i64 1
  %err_v = load i64, ptr %e1_p, align 8
  %had_err = icmp ne i64 %err_v, 0
  br i1 %had_err, label %par_err, label %merge_edges

merge_edges:
  br label %mw_loop

mw_loop:
  %mw = phi i64 [ 0, %merge_edges ], [ %mw_n, %mw_cont ]
  %mec_idx = add i64 %mw, 4
  %mec_p = getelementptr inbounds i64, ptr %gctl, i64 %mec_idx
  %mec = load i64, ptr %mec_p, align 8
  %mhas = icmp sgt i64 %mec, 0
  br i1 %mhas, label %me_init, label %mw_cont

me_init:
  %msl_p = getelementptr inbounds ptr, ptr %slabs, i64 %mw
  %msl = load ptr, ptr %msl_p, align 8
  br label %me_loop

me_loop:
  %ei = phi i64 [ 0, %me_init ], [ %ei_n, %me_loop ]
  %o0 = shl i64 %ei, 1
  %o1 = add i64 %o0, 1
  %u_p = getelementptr inbounds i32, ptr %msl, i64 %o0
  %v_p = getelementptr inbounds i32, ptr %msl, i64 %o1
  %uv32 = load i32, ptr %u_p, align 4
  %vv32 = load i32, ptr %v_p, align 4
  %uv = zext i32 %uv32 to i64
  %vv = zext i32 %vv32 to i64
  call i32 @buf_push_u32(ptr %eu, i64 %uv)
  call i32 @buf_push_u32(ptr %ev, i64 %vv)
  %ei_n = add i64 %ei, 1
  %emore = icmp slt i64 %ei_n, %mec
  br i1 %emore, label %me_loop, label %me_unmap

me_unmap:
  ; Release this worker's 1 GB MAP_SHARED edge slab immediately after merging
  call i32 @sys_munmap(ptr %msl, i64 1073741824)
  store ptr null, ptr %msl_p, align 8
  br label %mw_cont

mw_cont:
  %mw_n = add i64 %mw, 1
  %mwmore = icmp slt i64 %mw_n, %W
  br i1 %mwmore, label %mw_loop, label %cleanup_ok

par_err:
  %is13 = icmp eq i64 %err_v, 13
  br i1 %is13, label %par_report_13, label %cleanup_75

par_report_13:
  %e2_p = getelementptr inbounds i64, ptr %gctl, i64 2
  %e3_p = getelementptr inbounds i64, ptr %gctl, i64 3
  %vs64 = load i64, ptr %e2_p, align 8
  %vs32 = trunc i64 %vs64 to i32
  %vp_idx = load i64, ptr %e3_p, align 8
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %vs32)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %data, i64 %vp_idx)
  br label %cleanup_13

cleanup_ok:
  br label %cleanup_all
cleanup_13:
  br label %cleanup_all
cleanup_75:
  br label %cleanup_all

cleanup_all:
  %rc_fin = phi i32 [ 0, %cleanup_ok ], [ 13, %cleanup_13 ], [ 75, %cleanup_75 ]
  br label %unmap_loop

unmap_loop:
  %ui = phi i64 [ 0, %cleanup_all ], [ %ui_n, %unmap_cont ]
  %us_p = getelementptr inbounds ptr, ptr %slabs, i64 %ui
  %us = load ptr, ptr %us_p, align 8
  %us_ok = icmp ne ptr %us, null
  br i1 %us_ok, label %unmap_do, label %unmap_cont
unmap_do:
  call i32 @sys_munmap(ptr %us, i64 1073741824)
  br label %unmap_cont
unmap_cont:
  %ui_n = add i64 %ui, 1
  %umore = icmp slt i64 %ui_n, %W
  br i1 %umore, label %unmap_loop, label %unmap_ctl

unmap_ctl:
  call i32 @sys_munmap(ptr %gctl, i64 4096)
  ret i32 %rc_fin
}

; =============================================================================
; Deeply Nested Diamond Chain: <>(P0 /\ <>(P1 /\ ... /\ <>P_{K-1}))
; =============================================================================
define internal i1 @checker_extract_dia_chain(ptr %mod, ptr %node, ptr %preds, ptr %cnt_p, i32 %depth) {
entry:
  %a_p = alloca ptr, align 8
  %b_p = alloca ptr, align 8
  %tood = icmp sge i32 %depth, 16
  br i1 %tood, label %no, label %chk_dia
chk_dia:
  %inner = call ptr @checker_tchild(ptr %node, i32 9)
  %is_d = icmp ne ptr %inner, null
  br i1 %is_d, label %chk_split, label %no
chk_split:
  %is_conj = call i1 @checker_split_conj2(ptr %inner, ptr %a_p, ptr %b_p)
  br i1 %is_conj, label %try_conj, label %base_leaf
try_conj:
  %a = load ptr, ptr %a_p, align 8
  %b = load ptr, ptr %b_p, align 8
  %a_ht = call i1 @checker_has_temporal(ptr %mod, ptr %a, i32 0)
  %b_is_d = call ptr @checker_tchild(ptr %b, i32 9)
  %b_ok = icmp ne ptr %b_is_d, null
  %a_pure = xor i1 %a_ht, true
  %ab_ok = and i1 %a_pure, %b_ok
  br i1 %ab_ok, label %push_a_rec_b, label %try_rev
push_a_rec_b:
  %c0 = load i32, ptr %cnt_p, align 4
  %c0_64 = sext i32 %c0 to i64
  %s0 = getelementptr inbounds ptr, ptr %preds, i64 %c0_64
  store ptr %a, ptr %s0, align 8
  %c1 = add i32 %c0, 1
  store i32 %c1, ptr %cnt_p, align 4
  %d1 = add i32 %depth, 1
  %r1 = call i1 @checker_extract_dia_chain(ptr %mod, ptr %b, ptr %preds, ptr %cnt_p, i32 %d1)
  ret i1 %r1
try_rev:
  %b_ht = call i1 @checker_has_temporal(ptr %mod, ptr %b, i32 0)
  %a_is_d = call ptr @checker_tchild(ptr %a, i32 9)
  %a_ok = icmp ne ptr %a_is_d, null
  %b_pure = xor i1 %b_ht, true
  %ba_ok = and i1 %b_pure, %a_ok
  br i1 %ba_ok, label %push_b_rec_a, label %base_leaf
push_b_rec_a:
  %rc0 = load i32, ptr %cnt_p, align 4
  %rc0_64 = sext i32 %rc0 to i64
  %rs0 = getelementptr inbounds ptr, ptr %preds, i64 %rc0_64
  store ptr %b, ptr %rs0, align 8
  %rc1 = add i32 %rc0, 1
  store i32 %rc1, ptr %cnt_p, align 4
  %rd1 = add i32 %depth, 1
  %rr1 = call i1 @checker_extract_dia_chain(ptr %mod, ptr %a, ptr %preds, ptr %cnt_p, i32 %rd1)
  ret i1 %rr1
base_leaf:
  %in_ht = call i1 @checker_has_temporal(ptr %mod, ptr %inner, i32 0)
  br i1 %in_ht, label %no, label %push_last
push_last:
  %lc0 = load i32, ptr %cnt_p, align 4
  %lc0_64 = sext i32 %lc0 to i64
  %ls0 = getelementptr inbounds ptr, ptr %preds, i64 %lc0_64
  store ptr %inner, ptr %ls0, align 8
  %lc1 = add i32 %lc0, 1
  store i32 %lc1, ptr %cnt_p, align 4
  ret i1 true
no:
  ret i1 false
}

; Evaluates <>(P[0] /\ <>(P[1] /\ ... /\ <>P[K-1])) via K-stage reachability + Tarjan SCC!
define internal i32 @checker_check_dia_chain(
    ptr %scratch_arena, ptr %live_arena, ptr %mod, ptr %alias_body,
    ptr %states_arr, i64 %V, ptr %adj_off, ptr %adj_to,
    ptr %fair_arr, i32 %fair_cnt,
    ptr %preds, i32 %K,
    ptr %allow, ptr %trigger, ptr %reach, ptr %pmask, ptr %in_scc,
    ptr %dfn, ptr %low, ptr %on_stk, ptr %t_stk, ptr %scc_buf, ptr %bfs_q, ptr %call_u, ptr %call_e,
    i32 %psym) {
entry:
  %env = alloca %Env, align 8
  %q_head_p = alloca i64, align 8
  %q_tail_p = alloca i64, align 8
  %t_timer_p = alloca i64, align 8
  %t_top_p = alloca i64, align 8
  %c_sp_p = alloca i64, align 8
  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  ; Seed initial states into trigger[] for stage 0
  br label %init_seed

init_seed:
  %si = phi i64 [ 0, %entry ], [ %si_n, %init_seed ]
  %ssp = getelementptr inbounds ptr, ptr %states_arr, i64 %si
  %sst = load ptr, ptr %ssp, align 8
  %spp = getelementptr inbounds %State, ptr %sst, i32 0, i32 4
  %spar = load i64, ptr %spp, align 8
  %is_i = icmp slt i64 %spar, 0
  %iv = zext i1 %is_i to i8
  %stp = getelementptr inbounds i8, ptr %trigger, i64 %si
  store i8 %iv, ptr %stp, align 1
  %si_n = add i64 %si, 1
  %sm = icmp slt i64 %si_n, %V
  br i1 %sm, label %init_seed, label %stage_loop

stage_loop:
  %stg = phi i32 [ 0, %init_seed ], [ %stg_n, %stage_next ]
  %stg64 = sext i32 %stg to i64
  %pp_slot = getelementptr inbounds ptr, ptr %preds, i64 %stg64
  %pred = load ptr, ptr %pp_slot, align 8
  ; 1. Evaluate pred on all states: pmask[u] = P[stg](u), allow[u] = !P[stg](u)
  br label %eval_loop

eval_loop:
  %ei = phi i64 [ 0, %stage_loop ], [ %ei_n, %eval_ok ]
  %esp = getelementptr inbounds ptr, ptr %states_arr, i64 %ei
  %est = load ptr, ptr %esp, align 8
  %su = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %est)
  %rc = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %r_err = icmp slt i32 %rc, 0
  br i1 %r_err, label %ret_err, label %eval_ok

eval_ok:
  %pt = icmp eq i32 %rc, 1
  %pf = xor i1 %pt, true
  %pmv = zext i1 %pt to i8
  %alv = zext i1 %pf to i8
  %pmp = getelementptr inbounds i8, ptr %pmask, i64 %ei
  %alp = getelementptr inbounds i8, ptr %allow, i64 %ei
  %rp  = getelementptr inbounds i8, ptr %reach, i64 %ei
  %dfp = getelementptr inbounds i64, ptr %dfn, i64 %ei
  %osp = getelementptr inbounds i8, ptr %on_stk, i64 %ei
  store i8 %pmv, ptr %pmp, align 1
  store i8 %alv, ptr %alp, align 1
  store i8 0, ptr %rp, align 1
  store i64 0, ptr %dfp, align 8
  store i8 0, ptr %osp, align 1
  %ei_n = add i64 %ei, 1
  %em = icmp slt i64 %ei_n, %V
  br i1 %em, label %eval_loop, label %bfs_init

bfs_init:
  ; 2. BFS from trigger[] through allow[] (!P[stg]), marking BOTH reached !P[stg] AND boundary P[stg] in reach[]!
  store i64 0, ptr %q_head_p, align 8
  store i64 0, ptr %q_tail_p, align 8
  br label %seed_q

seed_q:
  %sqi = phi i64 [ 0, %bfs_init ], [ %sqi_n, %seed_q_c ]
  %sqt_p = getelementptr inbounds i8, ptr %trigger, i64 %sqi
  %sqt = load i8, ptr %sqt_p, align 1
  %sq_ok = icmp ne i8 %sqt, 0
  br i1 %sq_ok, label %seed_q_mark, label %seed_q_c

seed_q_mark:
  %sqr_p = getelementptr inbounds i8, ptr %reach, i64 %sqi
  store i8 1, ptr %sqr_p, align 1
  %sqa_p = getelementptr inbounds i8, ptr %allow, i64 %sqi
  %sqa = load i8, ptr %sqa_p, align 1
  %sq_exp = icmp ne i8 %sqa, 0
  br i1 %sq_exp, label %seed_q_push, label %seed_q_c

seed_q_push:
  %qt0 = load i64, ptr %q_tail_p, align 8
  %qs0 = getelementptr inbounds i64, ptr %bfs_q, i64 %qt0
  store i64 %sqi, ptr %qs0, align 8
  %qt1 = add i64 %qt0, 1
  store i64 %qt1, ptr %q_tail_p, align 8
  br label %seed_q_c

seed_q_c:
  %sqi_n = add i64 %sqi, 1
  %sqm = icmp slt i64 %sqi_n, %V
  br i1 %sqm, label %seed_q, label %bfs_loop

bfs_loop:
  %qh = load i64, ptr %q_head_p, align 8
  %qt = load i64, ptr %q_tail_p, align 8
  %bm = icmp slt i64 %qh, %qt
  br i1 %bm, label %bfs_pop, label %tarjan_init

bfs_pop:
  %qu_p = getelementptr inbounds i64, ptr %bfs_q, i64 %qh
  %qu = load i64, ptr %qu_p, align 8
  %qh1 = add i64 %qh, 1
  store i64 %qh1, ptr %q_head_p, align 8
  %ao0 = getelementptr inbounds i64, ptr %adj_off, i64 %qu
  %qu1 = add i64 %qu, 1
  %ao1 = getelementptr inbounds i64, ptr %adj_off, i64 %qu1
  %es = load i64, ptr %ao0, align 8
  %ee = load i64, ptr %ao1, align 8
  %he = icmp slt i64 %es, %ee
  br i1 %he, label %be_loop, label %bfs_loop

be_loop:
  %bei = phi i64 [ %es, %bfs_pop ], [ %bei_n, %be_c ]
  %bwp = getelementptr inbounds i32, ptr %adj_to, i64 %bei
  %bw32 = load i32, ptr %bwp, align 4
  %bw = zext i32 %bw32 to i64
  %bwr = getelementptr inbounds i8, ptr %reach, i64 %bw
  %bwrv = load i8, ptr %bwr, align 1
  %bw_new = icmp eq i8 %bwrv, 0
  br i1 %bw_new, label %be_mark, label %be_c

be_mark:
  store i8 1, ptr %bwr, align 1
  %bwa_p = getelementptr inbounds i8, ptr %allow, i64 %bw
  %bwa = load i8, ptr %bwa_p, align 1
  %bw_al = icmp ne i8 %bwa, 0
  br i1 %bw_al, label %be_push, label %be_c

be_push:
  %bqt = load i64, ptr %q_tail_p, align 8
  %bqs = getelementptr inbounds i64, ptr %bfs_q, i64 %bqt
  store i64 %bw, ptr %bqs, align 8
  %bqt1 = add i64 %bqt, 1
  store i64 %bqt1, ptr %q_tail_p, align 8
  br label %be_c

be_c:
  %bei_n = add i64 %bei, 1
  %bem = icmp slt i64 %bei_n, %ee
  br i1 %bem, label %be_loop, label %bfs_loop

tarjan_init:
  ; 3. Iterative Tarjan SCC in allow[] (!P[stg]): any fair SCC intersecting reach[] violates!
  store i64 0, ptr %t_timer_p, align 8
  store i64 0, ptr %t_top_p, align 8
  br label %tr_loop

tr_loop:
  %ru = phi i64 [ 0, %tarjan_init ], [ %ru_n, %tr_cont ]
  %ra_p = getelementptr inbounds i8, ptr %allow, i64 %ru
  %ra = load i8, ptr %ra_p, align 1
  %rr_p = getelementptr inbounds i8, ptr %reach, i64 %ru
  %rr = load i8, ptr %rr_p, align 1
  %rd_p = getelementptr inbounds i64, ptr %dfn, i64 %ru
  %rd = load i64, ptr %rd_p, align 8
  %ok1 = icmp ne i8 %ra, 0
  %ok2 = icmp ne i8 %rr, 0
  %ok3 = icmp eq i64 %rd, 0
  %ok12 = and i1 %ok1, %ok2
  %go = and i1 %ok12, %ok3
  br i1 %go, label %td_init, label %tr_cont

td_init:
  %tm0 = load i64, ptr %t_timer_p, align 8
  %tm1 = add i64 %tm0, 1
  store i64 %tm1, ptr %t_timer_p, align 8
  store i64 %tm1, ptr %rd_p, align 8
  %rl_p = getelementptr inbounds i64, ptr %low, i64 %ru
  store i64 %tm1, ptr %rl_p, align 8
  %ros_p = getelementptr inbounds i8, ptr %on_stk, i64 %ru
  store i8 1, ptr %ros_p, align 1
  %tt0 = load i64, ptr %t_top_p, align 8
  %ts0 = getelementptr inbounds i64, ptr %t_stk, i64 %tt0
  store i64 %ru, ptr %ts0, align 8
  %tt1 = add i64 %tt0, 1
  store i64 %tt1, ptr %t_top_p, align 8
  %rao0 = getelementptr inbounds i64, ptr %adj_off, i64 %ru
  %re0 = load i64, ptr %rao0, align 8
  store i64 %ru, ptr %call_u, align 8
  store i64 %re0, ptr %call_e, align 8
  store i64 1, ptr %c_sp_p, align 8
  br label %td_loop

td_loop:
  %csp = load i64, ptr %c_sp_p, align 8
  %hf = icmp sgt i64 %csp, 0
  br i1 %hf, label %td_top, label %tr_cont

td_top:
  %ctop = sub i64 %csp, 1
  %cup = getelementptr inbounds i64, ptr %call_u, i64 %ctop
  %cep = getelementptr inbounds i64, ptr %call_e, i64 %ctop
  %cu = load i64, ptr %cup, align 8
  %ce = load i64, ptr %cep, align 8
  %cu1 = add i64 %cu, 1
  %ce_ep = getelementptr inbounds i64, ptr %adj_off, i64 %cu1
  %ce_e = load i64, ptr %ce_ep, align 8
  %el = icmp slt i64 %ce, %ce_e
  br i1 %el, label %td_edge, label %td_fin

td_edge:
  %ce1 = add i64 %ce, 1
  store i64 %ce1, ptr %cep, align 8
  %cwp = getelementptr inbounds i32, ptr %adj_to, i64 %ce
  %cw32 = load i32, ptr %cwp, align 4
  %cw = zext i32 %cw32 to i64
  %cwa_p = getelementptr inbounds i8, ptr %allow, i64 %cw
  %cwa = load i8, ptr %cwa_p, align 1
  %cwal = icmp ne i8 %cwa, 0
  br i1 %cwal, label %td_chkw, label %td_loop

td_chkw:
  %cwd_p = getelementptr inbounds i64, ptr %dfn, i64 %cw
  %cwd = load i64, ptr %cwd_p, align 8
  %unv = icmp eq i64 %cwd, 0
  br i1 %unv, label %td_pushw, label %td_be

td_pushw:
  %tma = load i64, ptr %t_timer_p, align 8
  %tmb = add i64 %tma, 1
  store i64 %tmb, ptr %t_timer_p, align 8
  store i64 %tmb, ptr %cwd_p, align 8
  %cwlp = getelementptr inbounds i64, ptr %low, i64 %cw
  store i64 %tmb, ptr %cwlp, align 8
  %cwosp = getelementptr inbounds i8, ptr %on_stk, i64 %cw
  store i8 1, ptr %cwosp, align 1
  %tta = load i64, ptr %t_top_p, align 8
  %tsa = getelementptr inbounds i64, ptr %t_stk, i64 %tta
  store i64 %cw, ptr %tsa, align 8
  %ttb = add i64 %tta, 1
  store i64 %ttb, ptr %t_top_p, align 8
  %wao = getelementptr inbounds i64, ptr %adj_off, i64 %cw
  %we0 = load i64, ptr %wao, align 8
  %ncup = getelementptr inbounds i64, ptr %call_u, i64 %csp
  %ncep = getelementptr inbounds i64, ptr %call_e, i64 %csp
  store i64 %cw, ptr %ncup, align 8
  store i64 %we0, ptr %ncep, align 8
  %csp1 = add i64 %csp, 1
  store i64 %csp1, ptr %c_sp_p, align 8
  br label %td_loop

td_be:
  %bosp = getelementptr inbounds i8, ptr %on_stk, i64 %cw
  %bos = load i8, ptr %bosp, align 1
  %ison = icmp ne i8 %bos, 0
  br i1 %ison, label %td_updbe, label %td_loop

td_updbe:
  %culp = getelementptr inbounds i64, ptr %low, i64 %cu
  %cul = load i64, ptr %culp, align 8
  %ltb = icmp slt i64 %cwd, %cul
  %nlb = select i1 %ltb, i64 %cwd, i64 %cul
  store i64 %nlb, ptr %culp, align 8
  br label %td_loop

td_fin:
  store i64 %ctop, ptr %c_sp_p, align 8
  %fulp = getelementptr inbounds i64, ptr %low, i64 %cu
  %fudp = getelementptr inbounds i64, ptr %dfn, i64 %cu
  %ful = load i64, ptr %fulp, align 8
  %fud = load i64, ptr %fudp, align 8
  %hp = icmp sgt i64 %ctop, 0
  br i1 %hp, label %td_updp, label %td_root

td_updp:
  %pi = sub i64 %ctop, 1
  %pup = getelementptr inbounds i64, ptr %call_u, i64 %pi
  %pu = load i64, ptr %pup, align 8
  %plp = getelementptr inbounds i64, ptr %low, i64 %pu
  %pl = load i64, ptr %plp, align 8
  %ltp = icmp slt i64 %ful, %pl
  %nlp = select i1 %ltp, i64 %ful, i64 %pl
  store i64 %nlp, ptr %plp, align 8
  br label %td_root

td_root:
  %isr = icmp eq i64 %ful, %fud
  br i1 %isr, label %td_pop, label %td_loop

td_pop:
  br label %pop_loop

pop_loop:
  %ssz = phi i64 [ 0, %td_pop ], [ %ssz1, %pop_loop ]
  %ttc = load i64, ptr %t_top_p, align 8
  %ttm = sub i64 %ttc, 1
  store i64 %ttm, ptr %t_top_p, align 8
  %xp = getelementptr inbounds i64, ptr %t_stk, i64 %ttm
  %x = load i64, ptr %xp, align 8
  %xosp = getelementptr inbounds i8, ptr %on_stk, i64 %x
  store i8 0, ptr %xosp, align 1
  %xinp = getelementptr inbounds i8, ptr %in_scc, i64 %x
  store i8 1, ptr %xinp, align 1
  %sbs = getelementptr inbounds i64, ptr %scc_buf, i64 %ssz
  store i64 %x, ptr %sbs, align 8
  %ssz1 = add i64 %ssz, 1
  %dp = icmp eq i64 %x, %cu
  br i1 %dp, label %scc_chk, label %pop_loop

scc_chk:
  %gt1 = icmp sgt i64 %ssz1, 1
  br i1 %gt1, label %scc_fair, label %scc_sng

scc_sng:
  %s0p = getelementptr inbounds i64, ptr %adj_off, i64 %cu
  %s1p = getelementptr inbounds i64, ptr %adj_off, i64 %cu1
  %ses = load i64, ptr %s0p, align 8
  %see = load i64, ptr %s1p, align 8
  %term = icmp eq i64 %ses, %see
  br i1 %term, label %scc_fair, label %scc_sl

scc_sl:
  %sli = phi i64 [ %ses, %scc_sng ], [ %sli_n, %scc_sl_c ]
  %slwp = getelementptr inbounds i32, ptr %adj_to, i64 %sli
  %slw32 = load i32, ptr %slwp, align 4
  %slw = zext i32 %slw32 to i64
  %issl = icmp eq i64 %slw, %cu
  br i1 %issl, label %scc_fair, label %scc_sl_c

scc_sl_c:
  %sli_n = add i64 %sli, 1
  %slm = icmp slt i64 %sli_n, %see
  br i1 %slm, label %scc_sl, label %scc_clr

scc_fair:
  %fok = call i32 @checker_scc_is_fair(ptr %scratch_arena, ptr %mod, ptr %states_arr, ptr %adj_off, ptr %adj_to, ptr %scc_buf, i64 %ssz1, ptr %in_scc, ptr %fair_arr, i32 %fair_cnt)
  %ferr = icmp slt i32 %fok, 0
  br i1 %ferr, label %ret_75_fair, label %scc_fair_chk
scc_fair_chk:
  %isf = icmp ne i32 %fok, 0
  br i1 %isf, label %violated, label %scc_clr
ret_75_fair:
  ret i32 75

violated:
  call void @checker_tool_start(i64 2116, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2116)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @checker_print_lasso(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %cu, ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V)
  ret i32 13

scc_clr:
  %cli = phi i64 [ 0, %scc_fair_chk ], [ 0, %scc_sl_c ], [ %cli_n, %scc_clr ]
  %clxp = getelementptr inbounds i64, ptr %scc_buf, i64 %cli
  %clx = load i64, ptr %clxp, align 8
  %clin = getelementptr inbounds i8, ptr %in_scc, i64 %clx
  store i8 0, ptr %clin, align 1
  %cli_n = add i64 %cli, 1
  %clm = icmp slt i64 %cli_n, %ssz1
  br i1 %clm, label %scc_clr, label %td_loop

tr_cont:
  %ru_n = add i64 %ru, 1
  %rum = icmp slt i64 %ru_n, %V
  br i1 %rum, label %tr_loop, label %prep_next_stage

prep_next_stage:
  ; Next stage seeds: trigger[u] = reach[u] & pmask[u] (first-P[stg] boundary!)
  br label %pns_loop

pns_loop:
  %ni = phi i64 [ 0, %prep_next_stage ], [ %ni_n, %pns_loop ]
  %nrp = getelementptr inbounds i8, ptr %reach, i64 %ni
  %npmp = getelementptr inbounds i8, ptr %pmask, i64 %ni
  %ntp = getelementptr inbounds i8, ptr %trigger, i64 %ni
  %nrv = load i8, ptr %nrp, align 1
  %npmv = load i8, ptr %npmp, align 1
  %ntv = and i8 %nrv, %npmv
  store i8 %ntv, ptr %ntp, align 1
  %ni_n = add i64 %ni, 1
  %nm = icmp slt i64 %ni_n, %V
  br i1 %nm, label %pns_loop, label %stage_next

stage_next:
  %stg_n = add i32 %stg, 1
  %smore = icmp slt i32 %stg_n, %K
  br i1 %smore, label %stage_loop, label %ret_ok

ret_ok:
  ret i32 0
ret_err:
  ret i32 75
}

; =============================================================================
; []( \E x \in Dom : (P(x) => <>[]Q(x)) ) — Exact Fair-SCC Checker
; =============================================================================
define internal i32 @checker_check_box_exists_impl_ea(
    ptr %scratch_arena, ptr %mod, ptr %alias_body,
    ptr %states_arr, i64 %V, ptr %adj_off, ptr %adj_to,
    ptr %fair_arr, i32 %fair_cnt,
    i32 %bsym, ptr %dom_ast, ptr %pred_p, ptr %pred_q,
    ptr %allow, ptr %trigger, ptr %reach, ptr %in_scc,
    ptr %dfn, ptr %low, ptr %on_stk, ptr %t_stk, ptr %scc_buf, ptr %bfs_q, ptr %call_u, ptr %call_e) {
entry:
  %env = alloca %Env, align 8
  %dlen_p = alloca i64, align 8
  %q_head_p = alloca i64, align 8
  %q_tail_p = alloca i64, align 8
  %t_timer_p = alloca i64, align 8
  %t_top_p = alloca i64, align 8
  %c_sp_p = alloca i64, align 8
  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1

  call void @checker_init_env(ptr %env, ptr %mod, ptr null)
  %dom_v = call ptr @eval_expr(ptr %scratch_arena, ptr %env, ptr %dom_ast)
  %dom_ok = icmp ne ptr %dom_v, null
  br i1 %dom_ok, label %get_darr, label %ret_unsup

get_darr:
  store i64 0, ptr %dlen_p, align 8
  %darr = call ptr @val_set_to_array(ptr %scratch_arena, ptr %dom_v, ptr %dlen_p)
  %K = load i64, ptr %dlen_p, align 8
  %k_ge1 = icmp sge i64 %K, 1
  %k_le64 = icmp sle i64 %K, 64
  %k_ok = and i1 %k_ge1, %k_le64
  br i1 %k_ok, label %alloc_qm, label %ret_unsup

alloc_qm:
  %qm_bytes = shl i64 %V, 3
  %q_mask = call ptr @sys_mmap(ptr null, i64 %qm_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %qm_ok = icmp ne ptr %q_mask, null
  br i1 %qm_ok, label %prep_mask, label %ret_unsup

prep_mask:
  %is64 = icmp eq i64 %K, 64
  %sh_k = shl i64 1, %K
  %m_lt64 = sub i64 %sh_k, 1
  %full_mask = select i1 %is64, i64 -1, i64 %m_lt64
  %su_base = load i64, ptr %p_su, align 8
  store i64 0, ptr %q_head_p, align 8
  store i64 0, ptr %q_tail_p, align 8
  br label %eval_u

eval_u:
  %u = phi i64 [ 0, %prep_mask ], [ %u_n, %eval_u_cont ]
  %ust_p = getelementptr inbounds ptr, ptr %states_arr, i64 %u
  %ust = load ptr, ptr %ust_p, align 8
  br label %eval_k

eval_k:
  %k = phi i64 [ 0, %eval_u ], [ %k_n, %eval_k_next ]
  %all_p = phi i1 [ true, %eval_u ], [ %all_p_n, %eval_k_next ]
  %qm_acc = phi i64 [ 0, %eval_u ], [ %qm_acc_n, %eval_k_next ]
  %dv_p = getelementptr inbounds ptr, ptr %darr, i64 %k
  %dv = load ptr, ptr %dv_p, align 8
  call void @checker_init_env_bound(ptr %env, ptr %mod, ptr %ust, i32 %bsym, ptr %dv)
  %prc = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_p)
  %qrc = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %su_base, ptr %p_su, align 8
  %p_err = icmp slt i32 %prc, 0
  %q_err = icmp slt i32 %qrc, 0
  %any_err = or i1 %p_err, %q_err
  br i1 %any_err, label %fail_unmap, label %eval_k_ok

eval_k_ok:
  %pt = icmp eq i32 %prc, 1
  %qt = icmp eq i32 %qrc, 1
  %all_p_n = and i1 %all_p, %pt
  %bit_k = shl i64 1, %k
  %qm_set = or i64 %qm_acc, %bit_k
  %qm_acc_n = select i1 %qt, i64 %qm_set, i64 %qm_acc
  br label %eval_k_next

eval_k_next:
  %k_n = add i64 %k, 1
  %k_more = icmp slt i64 %k_n, %K
  br i1 %k_more, label %eval_k, label %eval_u_done

eval_u_done:
  %qmp = getelementptr inbounds i64, ptr %q_mask, i64 %u
  store i64 %qm_acc_n, ptr %qmp, align 8
  %alp = getelementptr inbounds i8, ptr %allow, i64 %u
  store i8 1, ptr %alp, align 1
  %rp = getelementptr inbounds i8, ptr %reach, i64 %u
  %dfp = getelementptr inbounds i64, ptr %dfn, i64 %u
  %lwp = getelementptr inbounds i64, ptr %low, i64 %u
  %osp = getelementptr inbounds i8, ptr %on_stk, i64 %u
  %isp = getelementptr inbounds i8, ptr %in_scc, i64 %u
  store i64 0, ptr %dfp, align 8
  store i64 0, ptr %lwp, align 8
  store i8 0, ptr %osp, align 1
  store i8 0, ptr %isp, align 1
  br i1 %all_p_n, label %seed_u, label %no_seed_u

seed_u:
  store i8 1, ptr %rp, align 1
  %qt0 = load i64, ptr %q_tail_p, align 8
  %qp0 = getelementptr inbounds i64, ptr %bfs_q, i64 %qt0
  store i64 %u, ptr %qp0, align 8
  %qt1 = add i64 %qt0, 1
  store i64 %qt1, ptr %q_tail_p, align 8
  br label %eval_u_cont

no_seed_u:
  store i8 0, ptr %rp, align 1
  br label %eval_u_cont

eval_u_cont:
  %u_n = add i64 %u, 1
  %u_more = icmp slt i64 %u_n, %V
  br i1 %u_more, label %eval_u, label %bfs_start

bfs_start:
  %has_seeds = load i64, ptr %q_tail_p, align 8
  %any_seed = icmp sgt i64 %has_seeds, 0
  br i1 %any_seed, label %bfs_loop, label %ok_unmap

bfs_loop:
  %qh = load i64, ptr %q_head_p, align 8
  %qtl = load i64, ptr %q_tail_p, align 8
  %q_more = icmp slt i64 %qh, %qtl
  br i1 %q_more, label %bfs_pop, label %tarjan_init

bfs_pop:
  %qhp = getelementptr inbounds i64, ptr %bfs_q, i64 %qh
  %bu = load i64, ptr %qhp, align 8
  %qh1 = add i64 %qh, 1
  store i64 %qh1, ptr %q_head_p, align 8
  %es_p = getelementptr inbounds i64, ptr %adj_off, i64 %bu
  %bu1 = add i64 %bu, 1
  %ee_p = getelementptr inbounds i64, ptr %adj_off, i64 %bu1
  %es = load i64, ptr %es_p, align 8
  %ee = load i64, ptr %ee_p, align 8
  %he = icmp slt i64 %es, %ee
  br i1 %he, label %be_loop, label %bfs_loop

be_loop:
  %bei = phi i64 [ %es, %bfs_pop ], [ %bei_n, %be_c ]
  %bwp = getelementptr inbounds i32, ptr %adj_to, i64 %bei
  %bw32 = load i32, ptr %bwp, align 4
  %bw = zext i32 %bw32 to i64
  %bwr = getelementptr inbounds i8, ptr %reach, i64 %bw
  %bwrv = load i8, ptr %bwr, align 1
  %bw_new = icmp eq i8 %bwrv, 0
  br i1 %bw_new, label %be_push, label %be_c

be_push:
  store i8 1, ptr %bwr, align 1
  %qtc = load i64, ptr %q_tail_p, align 8
  %qcp = getelementptr inbounds i64, ptr %bfs_q, i64 %qtc
  store i64 %bw, ptr %qcp, align 8
  %qtc1 = add i64 %qtc, 1
  store i64 %qtc1, ptr %q_tail_p, align 8
  br label %be_c

be_c:
  %bei_n = add i64 %bei, 1
  %bem = icmp slt i64 %bei_n, %ee
  br i1 %bem, label %be_loop, label %bfs_loop

tarjan_init:
  store i64 0, ptr %t_timer_p, align 8
  store i64 0, ptr %t_top_p, align 8
  br label %t_root

t_root:
  %ru = phi i64 [ 0, %tarjan_init ], [ %ru_n, %t_root_c ]
  %rrp = getelementptr inbounds i8, ptr %reach, i64 %ru
  %rrv = load i8, ptr %rrp, align 1
  %rdfp = getelementptr inbounds i64, ptr %dfn, i64 %ru
  %rdfv = load i64, ptr %rdfp, align 8
  %r_r = icmp ne i8 %rrv, 0
  %r_u = icmp eq i64 %rdfv, 0
  %do_r = and i1 %r_r, %r_u
  br i1 %do_r, label %t_start, label %t_root_c

t_start:
  %tm0 = load i64, ptr %t_timer_p, align 8
  %tm1 = add i64 %tm0, 1
  store i64 %tm1, ptr %t_timer_p, align 8
  store i64 %tm1, ptr %rdfp, align 8
  %rlwp = getelementptr inbounds i64, ptr %low, i64 %ru
  store i64 %tm1, ptr %rlwp, align 8
  %tt0 = load i64, ptr %t_top_p, align 8
  %ttp0 = getelementptr inbounds i64, ptr %t_stk, i64 %tt0
  store i64 %ru, ptr %ttp0, align 8
  %tt1 = add i64 %tt0, 1
  store i64 %tt1, ptr %t_top_p, align 8
  %rosp = getelementptr inbounds i8, ptr %on_stk, i64 %ru
  store i8 1, ptr %rosp, align 1
  %re0p = getelementptr inbounds i64, ptr %adj_off, i64 %ru
  %re0 = load i64, ptr %re0p, align 8
  store i64 %ru, ptr %call_u, align 8
  store i64 %re0, ptr %call_e, align 8
  store i64 1, ptr %c_sp_p, align 8
  br label %t_dfs

t_dfs:
  %csp = load i64, ptr %c_sp_p, align 8
  %cs_ok = icmp sgt i64 %csp, 0
  br i1 %cs_ok, label %t_step, label %t_root_c

t_step:
  %ctop = sub i64 %csp, 1
  %cup = getelementptr inbounds i64, ptr %call_u, i64 %ctop
  %cep = getelementptr inbounds i64, ptr %call_e, i64 %ctop
  %cu = load i64, ptr %cup, align 8
  %ce = load i64, ptr %cep, align 8
  %cu1 = add i64 %cu, 1
  %cee_p = getelementptr inbounds i64, ptr %adj_off, i64 %cu1
  %cee = load i64, ptr %cee_p, align 8
  %hce = icmp slt i64 %ce, %cee
  br i1 %hce, label %t_edge, label %t_post

t_edge:
  %ce1 = add i64 %ce, 1
  store i64 %ce1, ptr %cep, align 8
  %cwp = getelementptr inbounds i32, ptr %adj_to, i64 %ce
  %cw32 = load i32, ptr %cwp, align 4
  %cw = zext i32 %cw32 to i64
  %cwrp = getelementptr inbounds i8, ptr %reach, i64 %cw
  %cwr = load i8, ptr %cwrp, align 1
  %cw_in = icmp ne i8 %cwr, 0
  br i1 %cw_in, label %t_e2, label %t_dfs

t_e2:
  %cw_dfp = getelementptr inbounds i64, ptr %dfn, i64 %cw
  %cw_df = load i64, ptr %cw_dfp, align 8
  %cw_unv = icmp eq i64 %cw_df, 0
  br i1 %cw_unv, label %t_push_w, label %t_back

t_push_w:
  %tm2 = load i64, ptr %t_timer_p, align 8
  %tm3 = add i64 %tm2, 1
  store i64 %tm3, ptr %t_timer_p, align 8
  store i64 %tm3, ptr %cw_dfp, align 8
  %cw_lwp = getelementptr inbounds i64, ptr %low, i64 %cw
  store i64 %tm3, ptr %cw_lwp, align 8
  %tt2 = load i64, ptr %t_top_p, align 8
  %ttp2 = getelementptr inbounds i64, ptr %t_stk, i64 %tt2
  store i64 %cw, ptr %ttp2, align 8
  %tt3 = add i64 %tt2, 1
  store i64 %tt3, ptr %t_top_p, align 8
  %cw_osp = getelementptr inbounds i8, ptr %on_stk, i64 %cw
  store i8 1, ptr %cw_osp, align 1
  %cwe_p = getelementptr inbounds i64, ptr %adj_off, i64 %cw
  %cwe = load i64, ptr %cwe_p, align 8
  %nup = getelementptr inbounds i64, ptr %call_u, i64 %csp
  %nep = getelementptr inbounds i64, ptr %call_e, i64 %csp
  store i64 %cw, ptr %nup, align 8
  store i64 %cwe, ptr %nep, align 8
  %csp1 = add i64 %csp, 1
  store i64 %csp1, ptr %c_sp_p, align 8
  br label %t_dfs

t_back:
  %cw_osp2 = getelementptr inbounds i8, ptr %on_stk, i64 %cw
  %cw_os = load i8, ptr %cw_osp2, align 1
  %is_os = icmp ne i8 %cw_os, 0
  br i1 %is_os, label %t_upd_b, label %t_dfs

t_upd_b:
  %cu_lwp = getelementptr inbounds i64, ptr %low, i64 %cu
  %cu_lw = load i64, ptr %cu_lwp, align 8
  %b_lt = icmp slt i64 %cw_df, %cu_lw
  %cu_nlw = select i1 %b_lt, i64 %cw_df, i64 %cu_lw
  store i64 %cu_nlw, ptr %cu_lwp, align 8
  br label %t_dfs

t_post:
  store i64 %ctop, ptr %c_sp_p, align 8
  %has_par = icmp sgt i64 %ctop, 0
  br i1 %has_par, label %t_upd_par, label %t_chk_scc

t_upd_par:
  %pidx = sub i64 %ctop, 1
  %pup = getelementptr inbounds i64, ptr %call_u, i64 %pidx
  %pu = load i64, ptr %pup, align 8
  %cu_lwp2 = getelementptr inbounds i64, ptr %low, i64 %cu
  %pu_lwp = getelementptr inbounds i64, ptr %low, i64 %pu
  %cu_lw2 = load i64, ptr %cu_lwp2, align 8
  %pu_lw = load i64, ptr %pu_lwp, align 8
  %p_lt = icmp slt i64 %cu_lw2, %pu_lw
  %pu_nlw = select i1 %p_lt, i64 %cu_lw2, i64 %pu_lw
  store i64 %pu_nlw, ptr %pu_lwp, align 8
  br label %t_chk_scc

t_chk_scc:
  %cu_dfp2 = getelementptr inbounds i64, ptr %dfn, i64 %cu
  %cu_lwp3 = getelementptr inbounds i64, ptr %low, i64 %cu
  %cu_df2 = load i64, ptr %cu_dfp2, align 8
  %cu_lw3 = load i64, ptr %cu_lwp3, align 8
  %is_root = icmp eq i64 %cu_lw3, %cu_df2
  br i1 %is_root, label %scc_pop_init, label %t_dfs

scc_pop_init:
  br label %scc_pop

scc_pop:
  %ssz = phi i64 [ 0, %scc_pop_init ], [ %ssz1, %scc_pop ]
  %and_q = phi i64 [ %full_mask, %scc_pop_init ], [ %and_q1, %scc_pop ]
  %tt4 = load i64, ptr %t_top_p, align 8
  %tt5 = sub i64 %tt4, 1
  store i64 %tt5, ptr %t_top_p, align 8
  %ttp5 = getelementptr inbounds i64, ptr %t_stk, i64 %tt5
  %sn = load i64, ptr %ttp5, align 8
  %sn_osp = getelementptr inbounds i8, ptr %on_stk, i64 %sn
  store i8 0, ptr %sn_osp, align 1
  %sn_isp = getelementptr inbounds i8, ptr %in_scc, i64 %sn
  store i8 1, ptr %sn_isp, align 1
  %sb_p = getelementptr inbounds i64, ptr %scc_buf, i64 %ssz
  store i64 %sn, ptr %sb_p, align 8
  %sn_qmp = getelementptr inbounds i64, ptr %q_mask, i64 %sn
  %sn_qm = load i64, ptr %sn_qmp, align 8
  %and_q1 = and i64 %and_q, %sn_qm
  %ssz1 = add i64 %ssz, 1
  %pop_d = icmp eq i64 %sn, %cu
  br i1 %pop_d, label %scc_chk_q, label %scc_pop

scc_chk_q:
  %scc_bad = icmp eq i64 %and_q1, 0
  br i1 %scc_bad, label %scc_chk_nt, label %scc_clr

scc_chk_nt:
  %gt1 = icmp sgt i64 %ssz1, 1
  br i1 %gt1, label %scc_fair, label %scc_sng

scc_sng:
  %ses_p = getelementptr inbounds i64, ptr %adj_off, i64 %cu
  %cu1s = add i64 %cu, 1
  %see_p = getelementptr inbounds i64, ptr %adj_off, i64 %cu1s
  %ses = load i64, ptr %ses_p, align 8
  %see = load i64, ptr %see_p, align 8
  %shse = icmp slt i64 %ses, %see
  br i1 %shse, label %scc_sl, label %scc_clr

scc_sl:
  %sli = phi i64 [ %ses, %scc_sng ], [ %sli_n, %scc_sl_c ]
  %slwp = getelementptr inbounds i32, ptr %adj_to, i64 %sli
  %slw32 = load i32, ptr %slwp, align 4
  %slw = zext i32 %slw32 to i64
  %issl = icmp eq i64 %slw, %cu
  br i1 %issl, label %scc_fair, label %scc_sl_c

scc_sl_c:
  %sli_n = add i64 %sli, 1
  %slm = icmp slt i64 %sli_n, %see
  br i1 %slm, label %scc_sl, label %scc_clr

scc_fair:
  %fok = call i32 @checker_scc_is_fair(ptr %scratch_arena, ptr %mod, ptr %states_arr, ptr %adj_off, ptr %adj_to, ptr %scc_buf, i64 %ssz1, ptr %in_scc, ptr %fair_arr, i32 %fair_cnt)
  %ferr = icmp slt i32 %fok, 0
  br i1 %ferr, label %ret_75_fair2, label %scc_fair_chk2
scc_fair_chk2:
  %isf = icmp eq i32 %fok, 1
  br i1 %isf, label %scc_viol, label %scc_clr
ret_75_fair2:
  call i32 @sys_munmap(ptr %q_mask, i64 %qm_bytes)
  ret i32 75

scc_viol:
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @checker_tool_end(i64 2110)
  call void @checker_tool_start(i64 2121, i64 4)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_tool_end(i64 2121)
  call void @checker_print_lasso(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %cu, ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V)
  call i32 @sys_munmap(ptr %q_mask, i64 %qm_bytes)
  ret i32 13

scc_clr:
  %ci = phi i64 [ 0, %scc_chk_q ], [ 0, %scc_sng ], [ 0, %scc_sl_c ], [ 0, %scc_fair_chk2 ], [ %ci_n, %scc_clr ]
  %csp2 = getelementptr inbounds i64, ptr %scc_buf, i64 %ci
  %cn = load i64, ptr %csp2, align 8
  %cisp = getelementptr inbounds i8, ptr %in_scc, i64 %cn
  store i8 0, ptr %cisp, align 1
  %ci_n = add i64 %ci, 1
  %cm = icmp slt i64 %ci_n, %ssz1
  br i1 %cm, label %scc_clr, label %t_dfs

t_root_c:
  %ru_n = add i64 %ru, 1
  %ru_m = icmp slt i64 %ru_n, %V
  br i1 %ru_m, label %t_root, label %ok_unmap

ok_unmap:
  call i32 @sys_munmap(ptr %q_mask, i64 %qm_bytes)
  ret i32 0

fail_unmap:
  call i32 @sys_munmap(ptr %q_mask, i64 %qm_bytes)
  ret i32 75

ret_unsup:
  ret i32 75
}

; =============================================================================
; Hybrid GPU BFS + CPU Liveness / Fairness (@checker_run_gpu_liveness)
; Reads GPU visited bitset exported by irontla-gpu-runner (--export-visited),
; decodes reachable states using Init state as exact %Val type template,
; builds edges in parallel via @checker_graph_pass_par, and runs full Tarjan
; SCC + WF/SF fairness + nested LTL verification via @checker_check_liveness.
; =============================================================================
define internal ptr @gpu_decode_scalar(ptr %arena, ptr %tmpl, i64 %val) {
entry:
  ; Check for packed 2-tuple key (0x40000000 | (e1_en<<29) | (e2_en<<28) | (e1<<14) | e2)
  %pt_ge = icmp sge i64 %val, 1073741824
  br i1 %pt_ge, label %pt_dec, label %chk_rk_dec
pt_dec:
  %pt_sh = lshr i64 %val, 14
  %pt_e1 = and i64 %pt_sh, 16383
  %pt_e2 = and i64 %val, 16383
  %pt_b1 = and i64 %val, 536870912
  %pt_is_en1 = icmp ne i64 %pt_b1, 0
  %pt_b2 = and i64 %val, 268435456
  %pt_is_en2 = icmp ne i64 %pt_b2, 0
  %pt_els = call ptr @arena_alloc(ptr %arena, i64 16)
  br i1 %pt_is_en1, label %pt_d1_en, label %pt_d1_int
pt_d1_en:
  %pt_s1p = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %pt_e1
  %pt_s1 = load i32, ptr %pt_s1p, align 4
  %pt_m1p = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %pt_e1
  %pt_m1 = load i32, ptr %pt_m1p, align 4
  %pt_ism1 = icmp ne i32 %pt_m1, 0
  br i1 %pt_ism1, label %pt_d1_m, label %pt_d1_s
pt_d1_m:
  %pt_v1m = call ptr @val_make_model(ptr %arena, i32 %pt_s1)
  br label %pt_d1_done
pt_d1_s:
  %pt_v1s = call ptr @val_make_str(ptr %arena, i32 %pt_s1)
  br label %pt_d1_done
pt_d1_int:
  %pt_v1i = call ptr @val_make_int(ptr %arena, i64 %pt_e1)
  br label %pt_d1_done
pt_d1_done:
  %pt_v1 = phi ptr [ %pt_v1m, %pt_d1_m ], [ %pt_v1s, %pt_d1_s ], [ %pt_v1i, %pt_d1_int ]
  store ptr %pt_v1, ptr %pt_els, align 8
  br i1 %pt_is_en2, label %pt_d2_en, label %pt_d2_chk_rk
pt_d2_chk_rk:
  %pt_e2_isrk = icmp sge i64 %pt_e2, 8192
  br i1 %pt_e2_isrk, label %pt_d2_rk, label %pt_d2_int
pt_d2_rk:
  %pt_e2_lo = and i64 %pt_e2, 8191
  %pt_e2_key = or i64 %pt_e2_lo, 536870912
  %pt_v2rk = call ptr @gpu_decode_scalar(ptr %arena, ptr null, i64 %pt_e2_key)
  br label %pt_d2_done
pt_d2_en:
  %pt_s2p = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %pt_e2
  %pt_s2 = load i32, ptr %pt_s2p, align 4
  %pt_m2p = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %pt_e2
  %pt_m2 = load i32, ptr %pt_m2p, align 4
  %pt_ism2 = icmp ne i32 %pt_m2, 0
  br i1 %pt_ism2, label %pt_d2_m, label %pt_d2_s
pt_d2_m:
  %pt_v2m = call ptr @val_make_model(ptr %arena, i32 %pt_s2)
  br label %pt_d2_done
pt_d2_s:
  %pt_v2s = call ptr @val_make_str(ptr %arena, i32 %pt_s2)
  br label %pt_d2_done
pt_d2_int:
  %pt_v2i = call ptr @val_make_int(ptr %arena, i64 %pt_e2)
  br label %pt_d2_done
pt_d2_done:
  %pt_v2 = phi ptr [ %pt_v2m, %pt_d2_m ], [ %pt_v2s, %pt_d2_s ], [ %pt_v2i, %pt_d2_int ], [ %pt_v2rk, %pt_d2_rk ]
  %pt_p1 = getelementptr inbounds [2 x ptr], ptr %pt_els, i64 0, i64 1
  store ptr %pt_v2, ptr %pt_p1, align 8
  %pt_seq = call ptr @val_make_seq(ptr %arena, ptr %pt_els, i64 2)
  ret ptr %pt_seq
chk_rk_dec:
  ; Check for 30-bit canonical record key (0x20000000 | hash)
  %rk_ge = icmp sge i64 %val, 536870912
  %rk_lt = icmp slt i64 %val, 1073741824
  %rk_is = and i1 %rk_ge, %rk_lt
  br i1 %rk_is, label %rk_search, label %chk_tmpl
rk_search:
  %rk_cnt32 = load i32, ptr @g_gpu_rec_tbl_cnt, align 4
  %rk_cnt = sext i32 %rk_cnt32 to i64
  br label %rk_loop
rk_loop:
  %rki = phi i64 [ 0, %rk_search ], [ %nrki, %rk_next ]
  %rkd = icmp sge i64 %rki, %rk_cnt
  br i1 %rkd, label %chk_tmpl, label %rk_step
rk_step:
  %rkp = getelementptr inbounds [256 x i64], ptr @g_gpu_rec_tbl_key, i64 0, i64 %rki
  %rkv = load i64, ptr %rkp, align 8
  %rkm = icmp eq i64 %rkv, %val
  br i1 %rkm, label %rk_hit, label %rk_next
rk_next:
  %nrki = add i64 %rki, 1
  br label %rk_loop
rk_hit:
  %rk_nfp = getelementptr inbounds [256 x i32], ptr @g_gpu_rec_tbl_nf, i64 0, i64 %rki
  %rk_nf32 = load i32, ptr %rk_nfp, align 4
  %rk_nf = sext i32 %rk_nf32 to i64
  %rk_base = shl i64 %rki, 2
  %rk_kvs = alloca [4 x %KVEntry], align 8
  %rk_ne32 = load i32, ptr @g_gpu_last_nenums, align 4
  %rk_ne = sext i32 %rk_ne32 to i64
  br label %rk_fl
rk_fl:
  %rkj = phi i64 [ 0, %rk_hit ], [ %nrkj, %rk_fn ]
  %rkfd = icmp sge i64 %rkj, %rk_nf
  br i1 %rkfd, label %rk_done, label %rk_fs
rk_fs:
  %rk_ti = add i64 %rk_base, %rkj
  %rk_fsp = getelementptr inbounds [1024 x i32], ptr @g_gpu_rec_tbl_fsym, i64 0, i64 %rk_ti
  %rk_fsym = load i32, ptr %rk_fsp, align 4
  %rk_fvp = getelementptr inbounds [1024 x i64], ptr @g_gpu_rec_tbl_vals, i64 0, i64 %rk_ti
  %rk_fv = load i64, ptr %rk_fvp, align 8
  %rk_k = call ptr @val_make_str(ptr %arena, i32 %rk_fsym)
  %rk_e1 = icmp sge i64 %rk_fv, 0
  %rk_e2 = icmp slt i64 %rk_fv, %rk_ne
  %rk_ise = and i1 %rk_e1, %rk_e2
  br i1 %rk_ise, label %rk_fen, label %rk_fint
rk_fen:
  %rk_esp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %rk_fv
  %rk_esym = load i32, ptr %rk_esp, align 4
  %rk_emp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %rk_fv
  %rk_em = load i32, ptr %rk_emp, align 4
  %rk_ism = icmp ne i32 %rk_em, 0
  br i1 %rk_ism, label %rk_fmod, label %rk_fstr
rk_fmod:
  %rk_vm = call ptr @val_make_model(ptr %arena, i32 %rk_esym)
  br label %rk_fput
rk_fstr:
  %rk_vs = call ptr @val_make_str(ptr %arena, i32 %rk_esym)
  br label %rk_fput
rk_fint:
  %rk_vi = call ptr @val_make_int(ptr %arena, i64 %rk_fv)
  br label %rk_fput
rk_fput:
  %rk_v = phi ptr [ %rk_vm, %rk_fmod ], [ %rk_vs, %rk_fstr ], [ %rk_vi, %rk_fint ]
  %rk_kp = getelementptr inbounds [4 x %KVEntry], ptr %rk_kvs, i64 0, i64 %rkj, i32 0
  %rk_vp = getelementptr inbounds [4 x %KVEntry], ptr %rk_kvs, i64 0, i64 %rkj, i32 1
  store ptr %rk_k, ptr %rk_kp, align 8
  store ptr %rk_v, ptr %rk_vp, align 8
  br label %rk_fn
rk_fn:
  %nrkj = add i64 %rkj, 1
  br label %rk_fl
rk_done:
  %rk_rec = call ptr @val_make_record(ptr %arena, ptr %rk_kvs, i64 %rk_nf)
  ret ptr %rk_rec
chk_tmpl:
  %t_nn = icmp ne ptr %tmpl, null
  br i1 %t_nn, label %sw, label %mk_int
sw:
  %tag = load i32, ptr %tmpl, align 4
  switch i32 %tag, label %mk_int [
    i32 0, label %mk_bool
    i32 2, label %mk_str
    i32 3, label %mk_model
  ]
mk_bool:
  %rb = call ptr @val_make_bool(ptr %arena, i64 %val)
  ret ptr %rb
mk_str:
  %ok_s = icmp ult i64 %val, 64
  br i1 %ok_s, label %do_str, label %mk_int
do_str:
  %sp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %val
  %ssym = load i32, ptr %sp, align 4
  %rs = call ptr @val_make_str(ptr %arena, i32 %ssym)
  ret ptr %rs
mk_model:
  %ok_m = icmp ult i64 %val, 64
  br i1 %ok_m, label %do_model, label %mk_int
do_model:
  %mp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %val
  %msym = load i32, ptr %mp, align 4
  %rm = call ptr @val_make_model(ptr %arena, i32 %msym)
  ret ptr %rm
mk_int:
  %ri = call ptr @val_make_int(ptr %arena, i64 %val)
  ret ptr %ri
}

define internal i64 @gpu_find_slot_val(i32 %vsym, i32 %fsym, ptr %slot_vals, i64 %snv) {
entry:
  br label %lp
lp:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %snv
  br i1 %done, label %nf, label %step
step:
  %vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %vsym
  %m2 = icmp eq i32 %fs, %fsym
  %m = and i1 %m1, %m2
  br i1 %m, label %hit, label %next
hit:
  %svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %i
  %sv = load i64, ptr %svp, align 8
  ret i64 %sv
next:
  %ni = add i64 %i, 1
  br label %lp
nf:
  ret i64 0
}

define internal i64 @gpu_find_slot_idx(i32 %vsym, i32 %fsym, i64 %snv) {
entry:
  br label %lp
lp:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %snv
  br i1 %done, label %nf, label %step
step:
  %vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %vsym
  %m2 = icmp eq i32 %fs, %fsym
  %m = and i1 %m1, %m2
  br i1 %m, label %hit, label %next
hit:
  ret i64 %i
next:
  %ni = add i64 %i, 1
  br label %lp
nf:
  ret i64 -1
}

define internal i64 @gpu_find_func_slot_idx(i32 %vsym, i64 %dom_val, i64 %snv) {
entry:
  br label %lp
lp:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %snv
  br i1 %done, label %nf, label %step
step:
  %vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %vsym
  %m2a = icmp slt i32 %fs, 0
  %m2b = icmp sgt i32 %fs, -100
  %m2 = and i1 %m2a, %m2b
  %m = and i1 %m1, %m2
  br i1 %m, label %chk_dv, label %next
chk_dv:
  %neg = sub i32 0, %fs
  %k32 = sub i32 %neg, 1
  %k64 = sext i32 %k32 to i64
  %dlp = getelementptr inbounds [128 x i64], ptr @g_gpu_last_dlo, i64 0, i64 %i
  %dlo = load i64, ptr %dlp, align 8
  %dv = add i64 %dlo, %k64
  %dm = icmp eq i64 %dv, %dom_val
  br i1 %dm, label %hit, label %next
hit:
  ret i64 %i
next:
  %ni = add i64 %i, 1
  br label %lp
nf:
  ret i64 -1
}

define internal ptr @gpu_decode_set_slot(ptr %arena, i64 %slot_idx, i64 %mask) {
entry:
  %cp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_cnt, i64 0, i64 %slot_idx
  %cnt32 = load i32, ptr %cp, align 4
  %cnt = sext i32 %cnt32 to i64
  %enp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_set_is_enum, i64 0, i64 %slot_idx
  %env = load i32, ptr %enp, align 4
  %isen = icmp ne i32 %env, 0
  %base = shl i64 %slot_idx, 4
  %els = alloca [16 x ptr], align 8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %k = phi i64 [ 0, %entry ], [ %nk, %next ]
  %d = icmp sge i64 %i, %cnt
  br i1 %d, label %done, label %step
step:
  %bit = shl i64 1, %i
  %andv = and i64 %mask, %bit
  %has = icmp ne i64 %andv, 0
  br i1 %has, label %add, label %next
add:
  %idx = add i64 %base, %i
  %tkp = getelementptr inbounds [130 x i32], ptr @g_gpu_slot_set_tup_k, i64 0, i64 %slot_idx
  %tk32 = load i32, ptr %tkp, align 4
  %istup = icmp sgt i32 %tk32, 0
  br i1 %istup, label %mk_tup, label %mk_sc
mk_tup:
  %tk = sext i32 %tk32 to i64
  %tbase = shl i64 %idx, 2
  %tebase = shl i64 %slot_idx, 2
  %tels = alloca [4 x ptr], align 8
  br label %tl
tl:
  %tc = phi i64 [ 0, %mk_tup ], [ %ntc, %ts_put ]
  %td = icmp sge i64 %tc, %tk
  br i1 %td, label %tfin, label %ts
ts:
  %ti = add i64 %tbase, %tc
  %tvp = getelementptr inbounds [8320 x i64], ptr @g_gpu_slot_set_tup_vals, i64 0, i64 %ti
  %tv = load i64, ptr %tvp, align 8
  %tei = add i64 %tebase, %tc
  %tep = getelementptr inbounds [520 x i32], ptr @g_gpu_slot_set_tup_is_enum, i64 0, i64 %tei
  %tev = load i32, ptr %tep, align 4
  %tise = icmp ne i32 %tev, 0
  br i1 %tise, label %ts_en, label %ts_int
ts_en:
  %tsp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %tv
  %tsym = load i32, ptr %tsp, align 4
  %tmp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %tv
  %tmv = load i32, ptr %tmp, align 4
  %tism = icmp ne i32 %tmv, 0
  br i1 %tism, label %ts_mod, label %ts_str
ts_mod:
  %tv_m = call ptr @val_make_model(ptr %arena, i32 %tsym)
  br label %ts_put
ts_str:
  %tv_s = call ptr @val_make_str(ptr %arena, i32 %tsym)
  br label %ts_put
ts_int:
  %tv_i = call ptr @val_make_int(ptr %arena, i64 %tv)
  br label %ts_put
ts_put:
  %tvi = phi ptr [ %tv_m, %ts_mod ], [ %tv_s, %ts_str ], [ %tv_i, %ts_int ]
  %tp = getelementptr inbounds [4 x ptr], ptr %tels, i64 0, i64 %tc
  store ptr %tvi, ptr %tp, align 8
  %ntc = add i64 %tc, 1
  br label %tl
tfin:
  %vseq = call ptr @val_make_seq(ptr %arena, ptr %tels, i64 %tk)
  br label %put
mk_sc:
  %ep = getelementptr inbounds [2080 x i64], ptr @g_gpu_slot_set_elems, i64 0, i64 %idx
  %ev = load i64, ptr %ep, align 8
  %is_rkey = icmp sge i64 %ev, 536870912
  br i1 %is_rkey, label %mk_rec_find, label %mk_sc_norm
mk_rec_find:
  %rcnt32 = load i32, ptr @g_gpu_rec_tbl_cnt, align 4
  %rcnt = sext i32 %rcnt32 to i64
  br label %mrf_l
mrf_l:
  %ri = phi i64 [ 0, %mk_rec_find ], [ %nri, %mrf_n ]
  %rd = icmp sge i64 %ri, %rcnt
  br i1 %rd, label %mk_sc_norm, label %mrf_s
mrf_s:
  %rkp = getelementptr inbounds [256 x i64], ptr @g_gpu_rec_tbl_key, i64 0, i64 %ri
  %rkv = load i64, ptr %rkp, align 8
  %rkm = icmp eq i64 %rkv, %ev
  br i1 %rkm, label %mrf_hit, label %mrf_n
mrf_n:
  %nri = add i64 %ri, 1
  br label %mrf_l
mrf_hit:
  %rnfp = getelementptr inbounds [256 x i32], ptr @g_gpu_rec_tbl_nf, i64 0, i64 %ri
  %rnf32 = load i32, ptr %rnfp, align 4
  %rnf = sext i32 %rnf32 to i64
  %rbase = shl i64 %ri, 2
  %rkvs = alloca [4 x %KVEntry], align 8
  br label %mrf_fl
mrf_fl:
  %rf = phi i64 [ 0, %mrf_hit ], [ %nrf, %mrf_fp ]
  %rfd = icmp sge i64 %rf, %rnf
  br i1 %rfd, label %mrf_done, label %mrf_fs
mrf_fs:
  %rfi = add i64 %rbase, %rf
  %rfsp = getelementptr inbounds [1024 x i32], ptr @g_gpu_rec_tbl_fsym, i64 0, i64 %rfi
  %rfs = load i32, ptr %rfsp, align 4
  %rfvp = getelementptr inbounds [1024 x i64], ptr @g_gpu_rec_tbl_vals, i64 0, i64 %rfi
  %rfv = load i64, ptr %rfvp, align 8
  %rfep = getelementptr inbounds [1024 x i32], ptr @g_gpu_rec_tbl_is_enum, i64 0, i64 %rfi
  %rfe = load i32, ptr %rfep, align 4
  %rf_fk = call ptr @val_make_str(ptr %arena, i32 %rfs)
  %rf_ise = icmp ne i32 %rfe, 0
  br i1 %rf_ise, label %mrf_en, label %mrf_int
mrf_en:
  %rf_esp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %rfv
  %rf_esym = load i32, ptr %rf_esp, align 4
  %rf_emp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %rfv
  %rf_emv = load i32, ptr %rf_emp, align 4
  %rf_ism = icmp ne i32 %rf_emv, 0
  br i1 %rf_ism, label %mrf_mod, label %mrf_str
mrf_mod:
  %rf_vm = call ptr @val_make_model(ptr %arena, i32 %rf_esym)
  br label %mrf_fp
mrf_str:
  %rf_vs = call ptr @val_make_str(ptr %arena, i32 %rf_esym)
  br label %mrf_fp
mrf_int:
  %rf_vi = call ptr @val_make_int(ptr %arena, i64 %rfv)
  br label %mrf_fp
mrf_fp:
  %rf_val = phi ptr [ %rf_vm, %mrf_mod ], [ %rf_vs, %mrf_str ], [ %rf_vi, %mrf_int ]
  %rkv_kp = getelementptr inbounds [4 x %KVEntry], ptr %rkvs, i64 0, i64 %rf, i32 0
  %rkv_vp = getelementptr inbounds [4 x %KVEntry], ptr %rkvs, i64 0, i64 %rf, i32 1
  store ptr %rf_fk, ptr %rkv_kp, align 8
  store ptr %rf_val, ptr %rkv_vp, align 8
  %nrf = add i64 %rf, 1
  br label %mrf_fl
mrf_done:
  %vrec = call ptr @val_make_record(ptr %arena, ptr %rkvs, i64 %rnf)
  br label %put
mk_sc_norm:
  br i1 %isen, label %mk_str, label %mk_int
mk_str:
  %sp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %ev
  %sym = load i32, ptr %sp, align 4
  %imp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %ev
  %imv = load i32, ptr %imp, align 4
  %is_mv = icmp ne i32 %imv, 0
  br i1 %is_mv, label %mk_mod, label %mk_str2
mk_mod:
  %vm2 = call ptr @val_make_model(ptr %arena, i32 %sym)
  br label %put
mk_str2:
  %vs2 = call ptr @val_make_str(ptr %arena, i32 %sym)
  br label %put
mk_int:
  %vi = call ptr @val_make_int(ptr %arena, i64 %ev)
  br label %put
put:
  %val = phi ptr [ %vseq, %tfin ], [ %vrec, %mrf_done ], [ %vm2, %mk_mod ], [ %vs2, %mk_str2 ], [ %vi, %mk_int ]
  %dst = getelementptr inbounds [16 x ptr], ptr %els, i64 0, i64 %k
  store ptr %val, ptr %dst, align 8
  %k1 = add i64 %k, 1
  br label %next
next:
  %nk = phi i64 [ %k, %step ], [ %k1, %put ]
  %ni = add i64 %i, 1
  br label %loop
done:
  %sv = call ptr @val_make_set(ptr %arena, ptr %els, i64 %k)
  ret ptr %sv
}

define internal i64 @gpu_find_func_slot_val(i32 %vsym, i64 %dom_val, ptr %slot_vals, i64 %snv) {
entry:
  br label %lp
lp:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %snv
  br i1 %done, label %nf, label %step
step:
  %vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %i
  %vs = load i32, ptr %vp, align 4
  %fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %i
  %fs = load i32, ptr %fp, align 4
  %m1 = icmp eq i32 %vs, %vsym
  %m2 = icmp slt i32 %fs, 0
  %m = and i1 %m1, %m2
  br i1 %m, label %chk_dv, label %next
chk_dv:
  %neg = sub i32 0, %fs
  %k32 = sub i32 %neg, 1
  %k64 = sext i32 %k32 to i64
  %dlp = getelementptr inbounds [128 x i64], ptr @g_gpu_last_dlo, i64 0, i64 %i
  %dlo = load i64, ptr %dlp, align 8
  %dv = add i64 %dlo, %k64
  %dm = icmp eq i64 %dv, %dom_val
  br i1 %dm, label %hit, label %next
hit:
  %svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %i
  %sv = load i64, ptr %svp, align 8
  ret i64 %sv
next:
  %ni = add i64 %i, 1
  br label %lp
nf:
  ret i64 0
}

define internal i64 @gpu_key_to_dom_val(ptr %kval) {
entry:
  %tag = load i32, ptr %kval, align 4
  %p_a = getelementptr inbounds %Val, ptr %kval, i32 0, i32 3
  %a = load i64, ptr %p_a, align 8
  %is_int = icmp eq i32 %tag, 1
  br i1 %is_int, label %ret_a, label %find_enum
ret_a:
  ret i64 %a
find_enum:
  %a32 = trunc i64 %a to i32
  %ne32 = load i32, ptr @g_gpu_last_nenums, align 4
  %ne = sext i32 %ne32 to i64
  br label %el
el:
  %i = phi i64 [ 0, %find_enum ], [ %ni, %en ]
  %done = icmp sge i64 %i, %ne
  br i1 %done, label %ret_a, label %es
es:
  %ep = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %i
  %ev = load i32, ptr %ep, align 4
  %eq = icmp eq i32 %ev, %a32
  br i1 %eq, label %hit, label %en
hit:
  ret i64 %i
en:
  %ni = add i64 %i, 1
  br label %el
}

define internal ptr @gpu_reconstruct_state(ptr %arena, ptr %mod, ptr %tmpl_st, ptr %slot_vals, i64 %snv) {
entry:
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv32 = load i32, ptr %p_nv, align 4
  %nv = sext i32 %nv32 to i64
  %p_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %vsyms = load ptr, ptr %p_vs, align 8
  %tvals = load ptr, ptr %tmpl_st, align 8
  %st = call ptr @arena_alloc(ptr %arena, i64 32)
  %st_n = icmp eq ptr %st, null
  br i1 %st_n, label %fail, label %alloc_v
alloc_v:
  %vbytes = shl i64 %nv, 3
  %vals = call ptr @arena_alloc(ptr %arena, i64 %vbytes)
  %v_n = icmp eq ptr %vals, null
  br i1 %v_n, label %fail, label %init_st
init_st:
  store ptr %vals, ptr %st, align 8
  %p_snv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  store i32 %nv32, ptr %p_snv, align 4
  %p_sdp = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  store i32 1, ptr %p_sdp, align 4
  %p_spr = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  store i64 0, ptr %p_spr, align 8
  br label %vloop
vloop:
  %vi = phi i64 [ 0, %init_st ], [ %nvi, %vstore ]
  %vd = icmp sge i64 %vi, %nv
  br i1 %vd, label %vdone, label %vstep
vstep:
  %vsp = getelementptr inbounds i32, ptr %vsyms, i64 %vi
  %vsym = load i32, ptr %vsp, align 4
  %tvp = getelementptr inbounds ptr, ptr %tvals, i64 %vi
  %tv = load ptr, ptr %tvp, align 8
  %tv_tag = load i32, ptr %tv, align 4
  %is_rec = icmp eq i32 %tv_tag, 6
  br i1 %is_rec, label %do_rec, label %chk_fn
do_rec:
  ; Check if this record var has a sentinel tag slot (e.g. s \in {top} \cup [id: ..., ctxt: ..., val: ...])
  br label %dr_tag_l
dr_tag_l:
  %dti = phi i64 [ 0, %do_rec ], [ %ndti, %dr_tag_n ]
  %dtd = icmp sge i64 %dti, %snv
  br i1 %dtd, label %do_rec_norm, label %dr_tag_s
dr_tag_s:
  %dt_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %dti
  %dt_vs = load i32, ptr %dt_vp, align 4
  %dt_tp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_rec_tag, i64 0, i64 %dti
  %dt_tv = load i32, ptr %dt_tp, align 4
  %dt_m1 = icmp eq i32 %dt_vs, %vsym
  %dt_m2 = icmp ne i32 %dt_tv, 0
  %dt_m = and i1 %dt_m1, %dt_m2
  br i1 %dt_m, label %dr_tag_hit, label %dr_tag_n
dr_tag_n:
  %ndti = add i64 %dti, 1
  br label %dr_tag_l
dr_tag_hit:
  %dt_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %dti
  %dt_sv = load i64, ptr %dt_svp, align 8
  %dt_act = icmp ne i64 %dt_sv, 0
  br i1 %dt_act, label %dr_ret_tmpl, label %dr_build_alt
dr_ret_tmpl:
  br label %vstore
dr_build_alt:
  %akvs = alloca [16 x %KVEntry], align 8
  br label %dr_alt_l
dr_alt_l:
  %dai = phi i64 [ 0, %dr_build_alt ], [ %ndai, %dr_alt_n ]
  %dak = phi i64 [ 0, %dr_build_alt ], [ %ndak, %dr_alt_n ]
  %dad = icmp sge i64 %dai, %snv
  br i1 %dad, label %dr_alt_done, label %dr_alt_s
dr_alt_s:
  %da_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %dai
  %da_vs = load i32, ptr %da_vp, align 4
  %da_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %dai
  %da_fs = load i32, ptr %da_fp, align 4
  %da_tp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_rec_tag, i64 0, i64 %dai
  %da_tv = load i32, ptr %da_tp, align 4
  %da_m1 = icmp eq i32 %da_vs, %vsym
  %da_m2 = icmp sgt i32 %da_fs, 0
  %da_m3 = icmp eq i32 %da_tv, 0
  %da_m12 = and i1 %da_m1, %da_m2
  %da_m = and i1 %da_m12, %da_m3
  br i1 %da_m, label %dr_alt_add, label %dr_alt_n
dr_alt_add:
  %da_fk = call ptr @val_make_str(ptr %arena, i32 %da_fs)
  %da_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %dai
  %da_sv = load i64, ptr %da_svp, align 8
  %da_ep = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %dai
  %da_ev = load i32, ptr %da_ep, align 4
  %da_ise = icmp ne i32 %da_ev, 0
  br i1 %da_ise, label %dr_alt_en, label %dr_alt_chk_b
dr_alt_en:
  %da_esp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %da_sv
  %da_esym = load i32, ptr %da_esp, align 4
  %da_emp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %da_sv
  %da_emv = load i32, ptr %da_emp, align 4
  %da_ism = icmp ne i32 %da_emv, 0
  br i1 %da_ism, label %dr_alt_mod, label %dr_alt_str
dr_alt_mod:
  %da_vm = call ptr @val_make_model(ptr %arena, i32 %da_esym)
  br label %dr_alt_put
dr_alt_str:
  %da_vs2 = call ptr @val_make_str(ptr %arena, i32 %da_esym)
  br label %dr_alt_put
dr_alt_chk_b:
  %da_bp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_bool, i64 0, i64 %dai
  %da_bv = load i32, ptr %da_bp, align 4
  %da_isb = icmp ne i32 %da_bv, 0
  br i1 %da_isb, label %dr_alt_bool, label %dr_alt_int
dr_alt_bool:
  %da_b1 = icmp ne i64 %da_sv, 0
  %da_b8 = zext i1 %da_b1 to i8
  %da_vb = call ptr @val_make_bool(ptr %arena, i8 %da_b8)
  br label %dr_alt_put
dr_alt_int:
  %da_vi = call ptr @val_make_int(ptr %arena, i64 %da_sv)
  br label %dr_alt_put
dr_alt_put:
  %da_val = phi ptr [ %da_vm, %dr_alt_mod ], [ %da_vs2, %dr_alt_str ], [ %da_vb, %dr_alt_bool ], [ %da_vi, %dr_alt_int ]
  %dak_p = getelementptr inbounds [16 x %KVEntry], ptr %akvs, i64 0, i64 %dak, i32 0
  %dav_p = getelementptr inbounds [16 x %KVEntry], ptr %akvs, i64 0, i64 %dak, i32 1
  store ptr %da_fk, ptr %dak_p, align 8
  store ptr %da_val, ptr %dav_p, align 8
  %dak1 = add i64 %dak, 1
  br label %dr_alt_n
dr_alt_n:
  %ndak = phi i64 [ %dak, %dr_alt_s ], [ %dak1, %dr_alt_put ]
  %ndai = add i64 %dai, 1
  br label %dr_alt_l
dr_alt_done:
  %arval = call ptr @val_make_record(ptr %arena, ptr %akvs, i64 %dak)
  br label %vstore
do_rec_norm:
  %p_rlen = getelementptr inbounds %Val, ptr %tv, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %p_rdata = getelementptr inbounds %Val, ptr %tv, i32 0, i32 5
  %rdata = load ptr, ptr %p_rdata, align 8
  %rkvs = alloca [16 x %KVEntry], align 8
  br label %rloop
rloop:
  %ri = phi i64 [ 0, %do_rec_norm ], [ %nri, %rstep_put ]
  %rd = icmp sge i64 %ri, %rlen
  br i1 %rd, label %rdone, label %rstep
rstep:
  %rk_p = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 0
  %rv_p = getelementptr inbounds %KVEntry, ptr %rdata, i64 %ri, i32 1
  %rk = load ptr, ptr %rk_p, align 8
  %rv_t = load ptr, ptr %rv_p, align 8
  %p_rka = getelementptr inbounds %Val, ptr %rk, i32 0, i32 3
  %rka = load i64, ptr %p_rka, align 8
  %rka32 = trunc i64 %rka to i32
  %rvt_tag = load i32, ptr %rv_t, align 4
  %rvt_is_fn = icmp eq i32 %rvt_tag, 7
  br i1 %rvt_is_fn, label %rstep_fn, label %rstep_norm
rstep_fn:
  %p_rflen = getelementptr inbounds %Val, ptr %rv_t, i32 0, i32 3
  %rflen = load i64, ptr %p_rflen, align 8
  %p_rfdata = getelementptr inbounds %Val, ptr %rv_t, i32 0, i32 5
  %rfdata = load ptr, ptr %p_rfdata, align 8
  %rfkvs = alloca [16 x %KVEntry], align 8
  br label %rfloop
rfloop:
  %rfj = phi i64 [ 0, %rstep_fn ], [ %nrfj, %rf_put ]
  %rfd = icmp sge i64 %rfj, %rflen
  br i1 %rfd, label %rf_done, label %rf_step
rf_step:
  %rfk_p = getelementptr inbounds %KVEntry, ptr %rfdata, i64 %rfj, i32 0
  %rfv_p = getelementptr inbounds %KVEntry, ptr %rfdata, i64 %rfj, i32 1
  %rfk = load ptr, ptr %rfk_p, align 8
  %rfv_t = load ptr, ptr %rfv_p, align 8
  %rf_domv = call i64 @gpu_key_to_dom_val(ptr %rfk)
  br label %rf_sl_l
rf_sl_l:
  %rfsi = phi i64 [ 0, %rf_step ], [ %nrfsi, %rf_sl_n ]
  %rfsd = icmp sge i64 %rfsi, %snv
  br i1 %rfsd, label %rf_sl_z, label %rf_sl_s
rf_sl_s:
  %rfs_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %rfsi
  %rfs_vs = load i32, ptr %rfs_vp, align 4
  %rfs_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %rfsi
  %rfs_fs = load i32, ptr %rfs_fp, align 4
  %rfs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %rfsi
  %rfs_rs = load i32, ptr %rfs_rp, align 4
  %rfs_m1 = icmp eq i32 %rfs_vs, %vsym
  %rfs_m2 = icmp eq i32 %rfs_fs, %rka32
  %rfs_m3 = icmp slt i32 %rfs_rs, 0
  %rfs_m12 = and i1 %rfs_m1, %rfs_m2
  %rfs_m = and i1 %rfs_m12, %rfs_m3
  br i1 %rfs_m, label %rf_sl_dv, label %rf_sl_n
rf_sl_dv:
  %rfs_neg = sub i32 0, %rfs_rs
  %rfs_k32 = sub i32 %rfs_neg, 1
  %rfs_k64 = sext i32 %rfs_k32 to i64
  %rfs_dp = getelementptr inbounds [128 x i64], ptr @g_gpu_last_dlo, i64 0, i64 %rfsi
  %rfs_dlo = load i64, ptr %rfs_dp, align 8
  %rfs_dv = add i64 %rfs_dlo, %rfs_k64
  %rfs_hit = icmp eq i64 %rfs_dv, %rf_domv
  br i1 %rfs_hit, label %rf_sl_hit, label %rf_sl_n
rf_sl_n:
  %nrfsi = add i64 %rfsi, 1
  br label %rf_sl_l
rf_sl_z:
  %rfdv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %rfv_t, i64 0)
  br label %rf_put
rf_sl_hit:
  %rf_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %rfsi
  %rf_sv = load i64, ptr %rf_svp, align 8
  %rf_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %rfsi
  %rf_isv = load i32, ptr %rf_isp, align 4
  %rf_isset = icmp ne i32 %rf_isv, 0
  br i1 %rf_isset, label %rf_sl_set, label %rf_sl_sc
rf_sl_set:
  %rfdv_s = call ptr @gpu_decode_set_slot(ptr %arena, i64 %rfsi, i64 %rf_sv)
  br label %rf_put
rf_sl_sc:
  %rf_enp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %rfsi
  %rf_env = load i32, ptr %rf_enp, align 4
  %rf_t_tag = load i32, ptr %rfv_t, align 4
  %rf_not_en = icmp eq i32 %rf_env, 0
  %rf_is_mod = icmp eq i32 %rf_t_tag, 3
  %rf_mix = and i1 %rf_not_en, %rf_is_mod
  br i1 %rf_mix, label %rf_sl_mix, label %rf_sl_sc2
rf_sl_mix:
  %rf_m_ok1 = icmp sge i64 %rf_sv, 0
  %rf_m_ok2 = icmp slt i64 %rf_sv, 64
  %rf_m_ok = and i1 %rf_m_ok1, %rf_m_ok2
  br i1 %rf_m_ok, label %rf_sl_mix2, label %rf_sl_int
rf_sl_mix2:
  %rf_m_sp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %rf_sv
  %rf_m_es = load i32, ptr %rf_m_sp, align 4
  %rf_t_sp = getelementptr inbounds %Val, ptr %rfv_t, i32 0, i32 3
  %rf_t_s64 = load i64, ptr %rf_t_sp, align 8
  %rf_t_s32 = trunc i64 %rf_t_s64 to i32
  %rf_is_same = icmp eq i32 %rf_m_es, %rf_t_s32
  br i1 %rf_is_same, label %rf_sl_sc2, label %rf_sl_int
rf_sl_int:
  %rfdv_i = call ptr @val_make_int(ptr %arena, i64 %rf_sv)
  br label %rf_put
rf_sl_sc2:
  %rfdv1 = call ptr @gpu_decode_scalar(ptr %arena, ptr %rfv_t, i64 %rf_sv)
  br label %rf_put
rf_put:
  %rfdv = phi ptr [ %rfdv0, %rf_sl_z ], [ %rfdv_s, %rf_sl_set ], [ %rfdv_i, %rf_sl_int ], [ %rfdv1, %rf_sl_sc2 ]
  %drfk_p = getelementptr inbounds [16 x %KVEntry], ptr %rfkvs, i64 0, i64 %rfj, i32 0
  %drfv_p = getelementptr inbounds [16 x %KVEntry], ptr %rfkvs, i64 0, i64 %rfj, i32 1
  store ptr %rfk, ptr %drfk_p, align 8
  store ptr %rfdv, ptr %drfv_p, align 8
  %nrfj = add i64 %rfj, 1
  br label %rfloop
rf_done:
  %rdv_fn = call ptr @val_make_func(ptr %arena, ptr %rfkvs, i64 %rflen)
  br label %rstep_put
rstep_norm:
  %rsl = call i64 @gpu_find_slot_idx(i32 %vsym, i32 %rka32, i64 %snv)
  %rsv = call i64 @gpu_find_slot_val(i32 %vsym, i32 %rka32, ptr %slot_vals, i64 %snv)
  %rsl_ok = icmp sge i64 %rsl, 0
  br i1 %rsl_ok, label %rstep_chk_set, label %rstep_sc
rstep_chk_set:
  %r_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %rsl
  %r_isv = load i32, ptr %r_isp, align 4
  %r_isset = icmp ne i32 %r_isv, 0
  br i1 %r_isset, label %rstep_set, label %rstep_sc
rstep_set:
  %rdv_s = call ptr @gpu_decode_set_slot(ptr %arena, i64 %rsl, i64 %rsv)
  br label %rstep_put
rstep_sc:
  %rdv_c = call ptr @gpu_decode_scalar(ptr %arena, ptr %rv_t, i64 %rsv)
  br label %rstep_put
rstep_put:
  %rdv = phi ptr [ %rdv_s, %rstep_set ], [ %rdv_c, %rstep_sc ], [ %rdv_fn, %rf_done ]
  %dk_p = getelementptr inbounds [16 x %KVEntry], ptr %rkvs, i64 0, i64 %ri, i32 0
  %dv_p = getelementptr inbounds [16 x %KVEntry], ptr %rkvs, i64 0, i64 %ri, i32 1
  store ptr %rk, ptr %dk_p, align 8
  store ptr %rdv, ptr %dv_p, align 8
  %nri = add i64 %ri, 1
  br label %rloop
rdone:
  %rval = call ptr @val_make_record(ptr %arena, ptr %rkvs, i64 %rlen)
  br label %vstore
chk_fn:
  %is_fn = icmp eq i32 %tv_tag, 7
  br i1 %is_fn, label %do_fn, label %chk_seq
do_fn:
  %p_flen = getelementptr inbounds %Val, ptr %tv, i32 0, i32 3
  %flen = load i64, ptr %p_flen, align 8
  %p_fdata = getelementptr inbounds %Val, ptr %tv, i32 0, i32 5
  %fdata = load ptr, ptr %p_fdata, align 8
  %fkvs = alloca [16 x %KVEntry], align 8
  br label %floop
floop:
  %fi = phi i64 [ 0, %do_fn ], [ %nfi, %fstep_put ]
  %fd = icmp sge i64 %fi, %flen
  br i1 %fd, label %fdone, label %fstep
fstep:
  %fk_p = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 0
  %fv_p = getelementptr inbounds %KVEntry, ptr %fdata, i64 %fi, i32 1
  %fk = load ptr, ptr %fk_p, align 8
  %fv_t = load ptr, ptr %fv_p, align 8
  %domv = call i64 @gpu_key_to_dom_val(ptr %fk)
  %fvt_tag = load i32, ptr %fv_t, align 4
  %fvt_is_rec = icmp eq i32 %fvt_tag, 6
  br i1 %fvt_is_rec, label %fstep_frec, label %fstep_chk_2d
fstep_chk_2d:
  %fvt_is_fn = icmp eq i32 %fvt_tag, 7
  br i1 %fvt_is_fn, label %fstep_2d, label %fstep_chk_fseq
fstep_chk_fseq:
  %fvt_is_tp = icmp eq i32 %fvt_tag, 5
  br i1 %fvt_is_tp, label %fstep_fseq, label %fstep_norm
fstep_fseq:
  %fsq_els = alloca [16 x ptr], align 8
  br label %fsq_find_l
fsq_find_l:
  %fsqi = phi i64 [ 0, %fstep_fseq ], [ %nfsqi, %fsq_find_n ]
  %fsqd = icmp sge i64 %fsqi, %snv
  br i1 %fsqd, label %fsq_empty, label %fsq_find_s
fsq_find_s:
  %fsq_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %fsqi
  %fsq_vs = load i32, ptr %fsq_vp, align 4
  %fsq_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %fsqi
  %fsq_fs = load i32, ptr %fsq_fp, align 4
  %fsq_is_p = getelementptr inbounds [128 x i8], ptr @g_gpu_slot_is_fseq, i64 0, i64 %fsqi
  %fsq_is_v = load i8, ptr %fsq_is_p, align 1
  %fsq_m1 = icmp eq i32 %fsq_vs, %vsym
  %fsq_m2 = icmp slt i32 %fsq_fs, 0
  %fsq_m3 = icmp ne i8 %fsq_is_v, 0
  %fsq_m12 = and i1 %fsq_m1, %fsq_m2
  %fsq_m = and i1 %fsq_m12, %fsq_m3
  br i1 %fsq_m, label %fsq_find_chk, label %fsq_find_n
fsq_find_chk:
  %fsq_neg = sub i32 0, %fsq_fs
  %fsq_fl32 = sub i32 %fsq_neg, 1
  %fsq_fl = sext i32 %fsq_fl32 to i64
  %fsq_lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %fsqi
  %fsq_d2l = load i64, ptr %fsq_lp, align 8
  %fsq_k1 = sdiv i64 %fsq_fl, %fsq_d2l
  %fsq_k2 = srem i64 %fsq_fl, %fsq_d2l
  %fsq_1p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %fsqi
  %fsq_1lo = load i64, ptr %fsq_1p, align 8
  %fsq_v1 = add i64 %fsq_1lo, %fsq_k1
  %fsq_h1 = icmp eq i64 %fsq_v1, %domv
  %fsq_h2 = icmp eq i64 %fsq_k2, 0
  %fsq_hit = and i1 %fsq_h1, %fsq_h2
  br i1 %fsq_hit, label %fsq_build, label %fsq_find_n
fsq_find_n:
  %nfsqi = add i64 %fsqi, 1
  br label %fsq_find_l
fsq_empty:
  %fdv_fsq0 = call ptr @val_make_seq(ptr %arena, ptr %fsq_els, i64 0)
  br label %fstep_put
fsq_build:
  %fsq_lenp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %fsqi
  %fsq_len0 = load i64, ptr %fsq_lenp, align 8
  %fsq_lt0 = icmp slt i64 %fsq_len0, 0
  %fsq_l1 = select i1 %fsq_lt0, i64 0, i64 %fsq_len0
  %fsq_cap = sub i64 %fsq_d2l, 1
  %fsq_gt = icmp sgt i64 %fsq_l1, %fsq_cap
  %fsq_len = select i1 %fsq_gt, i64 %fsq_cap, i64 %fsq_l1
  br label %fsq_el_l
fsq_el_l:
  %fsqj = phi i64 [ 0, %fsq_build ], [ %nfsqj, %fsq_el_put ]
  %fsqjd = icmp sge i64 %fsqj, %fsq_len
  br i1 %fsqjd, label %fsq_done, label %fsq_el_s
fsq_el_s:
  %fsq_esl0 = add i64 %fsqi, 1
  %fsq_esl = add i64 %fsq_esl0, %fsqj
  %fsq_evp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %fsq_esl
  %fsq_ev = load i64, ptr %fsq_evp, align 8
  %fsq_ep_is = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %fsq_esl
  %fsq_e_en = load i32, ptr %fsq_ep_is, align 4
  %fsq_e_is = icmp ne i32 %fsq_e_en, 0
  br i1 %fsq_e_is, label %fsq_el_en, label %fsq_el_int
fsq_el_en:
  %fsq_esp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %fsq_ev
  %fsq_esym = load i32, ptr %fsq_esp, align 4
  %fsq_emp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %fsq_ev
  %fsq_emod = load i32, ptr %fsq_emp, align 4
  %fsq_ism = icmp ne i32 %fsq_emod, 0
  br i1 %fsq_ism, label %fsq_el_mod, label %fsq_el_str
fsq_el_mod:
  %fsq_dv_em = call ptr @val_make_model(ptr %arena, i32 %fsq_esym)
  br label %fsq_el_put
fsq_el_str:
  %fsq_dv_es = call ptr @val_make_str(ptr %arena, i32 %fsq_esym)
  br label %fsq_el_put
fsq_el_int:
  %fsq_dv_i = call ptr @val_make_int(ptr %arena, i64 %fsq_ev)
  br label %fsq_el_put
fsq_el_put:
  %fsq_dv = phi ptr [ %fsq_dv_em, %fsq_el_mod ], [ %fsq_dv_es, %fsq_el_str ], [ %fsq_dv_i, %fsq_el_int ]
  %fsq_dst = getelementptr inbounds [16 x ptr], ptr %fsq_els, i64 0, i64 %fsqj
  store ptr %fsq_dv, ptr %fsq_dst, align 8
  %nfsqj = add i64 %fsqj, 1
  br label %fsq_el_l
fsq_done:
  %fdv_fsq = call ptr @val_make_seq(ptr %arena, ptr %fsq_els, i64 %fsq_len)
  br label %fstep_put
fstep_2d:
  %p_f2len = getelementptr inbounds %Val, ptr %fv_t, i32 0, i32 3
  %f2len = load i64, ptr %p_f2len, align 8
  %p_f2data = getelementptr inbounds %Val, ptr %fv_t, i32 0, i32 5
  %f2data = load ptr, ptr %p_f2data, align 8
  %f2kvs = alloca [16 x %KVEntry], align 8
  br label %f2_loop
f2_loop:
  %f2j = phi i64 [ 0, %fstep_2d ], [ %nf2j, %f2_put ]
  %f2d = icmp sge i64 %f2j, %f2len
  br i1 %f2d, label %f2_done, label %f2_step
f2_step:
  %f2k_p = getelementptr inbounds %KVEntry, ptr %f2data, i64 %f2j, i32 0
  %f2v_p = getelementptr inbounds %KVEntry, ptr %f2data, i64 %f2j, i32 1
  %f2k = load ptr, ptr %f2k_p, align 8
  %f2v_t = load ptr, ptr %f2v_p, align 8
  %domv2 = call i64 @gpu_key_to_dom_val(ptr %f2k)
  br label %f2_sl_l
f2_sl_l:
  %f2si = phi i64 [ 0, %f2_step ], [ %nf2si, %f2_sl_n ]
  %f2sd = icmp sge i64 %f2si, %snv
  br i1 %f2sd, label %f2_sl_z, label %f2_sl_s
f2_sl_s:
  %f2s_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %f2si
  %f2s_vs = load i32, ptr %f2s_vp, align 4
  %f2s_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %f2si
  %f2s_fs = load i32, ptr %f2s_fp, align 4
  %f2s_lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %f2si
  %f2s_dl = load i64, ptr %f2s_lp, align 8
  %f2s_m1 = icmp eq i32 %f2s_vs, %vsym
  %f2s_m2 = icmp slt i32 %f2s_fs, 0
  %f2s_m3 = icmp sgt i64 %f2s_dl, 0
  %f2s_m12 = and i1 %f2s_m1, %f2s_m2
  %f2s_m = and i1 %f2s_m12, %f2s_m3
  br i1 %f2s_m, label %f2_sl_chk, label %f2_sl_n
f2_sl_chk:
  %f2s_neg = sub i32 0, %f2s_fs
  %f2s_fl32 = sub i32 %f2s_neg, 1
  %f2s_fl = sext i32 %f2s_fl32 to i64
  %f2s_k1 = sdiv i64 %f2s_fl, %f2s_dl
  %f2s_k2 = srem i64 %f2s_fl, %f2s_dl
  %f2s_1p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d1_lo, i64 0, i64 %f2si
  %f2s_1lo = load i64, ptr %f2s_1p, align 8
  %f2s_2p = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %f2si
  %f2s_2lo = load i64, ptr %f2s_2p, align 8
  %f2s_v1 = add i64 %f2s_1lo, %f2s_k1
  %f2s_v2 = add i64 %f2s_2lo, %f2s_k2
  %f2s_h1 = icmp eq i64 %f2s_v1, %domv
  %f2s_h2 = icmp eq i64 %f2s_v2, %domv2
  %f2s_hit = and i1 %f2s_h1, %f2s_h2
  br i1 %f2s_hit, label %f2_sl_hit, label %f2_sl_n
f2_sl_n:
  %nf2si = add i64 %f2si, 1
  br label %f2_sl_l
f2_sl_z:
  %f2dv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %f2v_t, i64 0)
  br label %f2_put
f2_sl_hit:
  %f2_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %f2si
  %f2_sv = load i64, ptr %f2_svp, align 8
  %f2dv1 = call ptr @gpu_decode_scalar(ptr %arena, ptr %f2v_t, i64 %f2_sv)
  br label %f2_put
f2_put:
  %f2dv = phi ptr [ %f2dv0, %f2_sl_z ], [ %f2dv1, %f2_sl_hit ]
  %df2k_p = getelementptr inbounds [16 x %KVEntry], ptr %f2kvs, i64 0, i64 %f2j, i32 0
  %df2v_p = getelementptr inbounds [16 x %KVEntry], ptr %f2kvs, i64 0, i64 %f2j, i32 1
  store ptr %f2k, ptr %df2k_p, align 8
  store ptr %f2dv, ptr %df2v_p, align 8
  %nf2j = add i64 %f2j, 1
  br label %f2_loop
f2_done:
  %fdv_2d = call ptr @val_make_func(ptr %arena, ptr %f2kvs, i64 %f2len)
  br label %fstep_put
fstep_frec:
  %p_frlen = getelementptr inbounds %Val, ptr %fv_t, i32 0, i32 3
  %frlen = load i64, ptr %p_frlen, align 8
  %p_frdata = getelementptr inbounds %Val, ptr %fv_t, i32 0, i32 5
  %frdata = load ptr, ptr %p_frdata, align 8
  %frkvs = alloca [16 x %KVEntry], align 8
  br label %fr_loop
fr_loop:
  %frj = phi i64 [ 0, %fstep_frec ], [ %nfrj, %fr_put ]
  %frd = icmp sge i64 %frj, %frlen
  br i1 %frd, label %fr_done, label %fr_step
fr_step:
  %frk_p = getelementptr inbounds %KVEntry, ptr %frdata, i64 %frj, i32 0
  %frv_p = getelementptr inbounds %KVEntry, ptr %frdata, i64 %frj, i32 1
  %frk = load ptr, ptr %frk_p, align 8
  %frv_t = load ptr, ptr %frv_p, align 8
  %p_frka = getelementptr inbounds %Val, ptr %frk, i32 0, i32 3
  %frka = load i64, ptr %p_frka, align 8
  %frka32 = trunc i64 %frka to i32
  %frvt_tag = load i32, ptr %frv_t, align 4
  %frvt_is_fn = icmp eq i32 %frvt_tag, 7
  br i1 %frvt_is_fn, label %fr_fn_init, label %fr_sl_l
fr_fn_init:
  %frf_len_p = getelementptr inbounds %Val, ptr %frv_t, i32 0, i32 3
  %frf_len = load i64, ptr %frf_len_p, align 8
  %frf_dat_p = getelementptr inbounds %Val, ptr %frv_t, i32 0, i32 5
  %frf_dat = load ptr, ptr %frf_dat_p, align 8
  %frf_kvs = alloca [16 x %KVEntry], align 8
  br label %fr_fn_l
fr_fn_l:
  %frfk = phi i64 [ 0, %fr_fn_init ], [ %nfrfk, %fr_fn_put ]
  %frf_done = icmp sge i64 %frfk, %frf_len
  br i1 %frf_done, label %fr_fn_mk, label %fr_fn_s
fr_fn_s:
  %frfk_p = getelementptr inbounds %KVEntry, ptr %frf_dat, i64 %frfk, i32 0
  %frfv_p = getelementptr inbounds %KVEntry, ptr %frf_dat, i64 %frfk, i32 1
  %frfk_v = load ptr, ptr %frfk_p, align 8
  %frfv_t = load ptr, ptr %frfv_p, align 8
  %frf_domv = call i64 @gpu_key_to_dom_val(ptr %frfk_v)
  br label %fr_fn_sl
fr_fn_sl:
  %frfsi = phi i64 [ 0, %fr_fn_s ], [ %nfrfsi, %fr_fn_sn ]
  %frfsd = icmp sge i64 %frfsi, %snv
  br i1 %frfsd, label %fr_fn_z, label %fr_fn_ss
fr_fn_ss:
  %frfs_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %frfsi
  %frfs_vs = load i32, ptr %frfs_vp, align 4
  %frfs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %frfsi
  %frfs_rs = load i32, ptr %frfs_rp, align 4
  %frfs_kp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld_k, i64 0, i64 %frfsi
  %frfs_kv = load i32, ptr %frfs_kp, align 4
  %frfs_m1 = icmp eq i32 %frfs_vs, %vsym
  %frfs_m2 = icmp eq i32 %frfs_rs, %frka32
  %frfs_m3 = icmp slt i32 %frfs_kv, 0
  %frfs_m12 = and i1 %frfs_m1, %frfs_m2
  %frfs_m = and i1 %frfs_m12, %frfs_m3
  br i1 %frfs_m, label %fr_fn_chk, label %fr_fn_sn
fr_fn_chk:
  %frfs_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %frfsi
  %frfs_fs = load i32, ptr %frfs_fp, align 4
  %frfs_neg = sub i32 0, %frfs_fs
  %frfs_fl32 = sub i32 %frfs_neg, 1
  %frfs_fl = sext i32 %frfs_fl32 to i64
  %frfs_d2lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %frfsi
  %frfs_d2l = load i64, ptr %frfs_d2lp, align 8
  %frfs_div = select i1 %frvt_is_fn, i64 %frfs_d2l, i64 %frlen
  %frfs_k1 = sdiv i64 %frfs_fl, %frfs_div
  %frfs_d1p = getelementptr inbounds [128 x i64], ptr @g_gpu_last_dlo, i64 0, i64 %frfsi
  %frfs_d1lo = load i64, ptr %frfs_d1p, align 8
  %frfs_dv1 = add i64 %frfs_d1lo, %frfs_k1
  %frfs_kneg = sub i32 0, %frfs_kv
  %frfs_k2_32 = sub i32 %frfs_kneg, 1
  %frfs_k2 = sext i32 %frfs_k2_32 to i64
  %frfs_d2op = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_lo, i64 0, i64 %frfsi
  %frfs_d2lo = load i64, ptr %frfs_d2op, align 8
  %frfs_dv2 = add i64 %frfs_d2lo, %frfs_k2
  %frfs_h1 = icmp eq i64 %frfs_dv1, %domv
  %frfs_h2 = icmp eq i64 %frfs_dv2, %frf_domv
  %frfs_hit = and i1 %frfs_h1, %frfs_h2
  br i1 %frfs_hit, label %fr_fn_hit, label %fr_fn_sn
fr_fn_sn:
  %nfrfsi = add i64 %frfsi, 1
  br label %fr_fn_sl
fr_fn_z:
  %frf_dv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %frfv_t, i64 0)
  br label %fr_fn_put
fr_fn_hit:
  %frf_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %frfsi
  %frf_sv = load i64, ptr %frf_svp, align 8
  %frf_dv1 = call ptr @gpu_decode_scalar(ptr %arena, ptr %frfv_t, i64 %frf_sv)
  br label %fr_fn_put
fr_fn_put:
  %frf_dv = phi ptr [ %frf_dv0, %fr_fn_z ], [ %frf_dv1, %fr_fn_hit ]
  %dfrfk_p = getelementptr inbounds [16 x %KVEntry], ptr %frf_kvs, i64 0, i64 %frfk, i32 0
  %dfrfv_p = getelementptr inbounds [16 x %KVEntry], ptr %frf_kvs, i64 0, i64 %frfk, i32 1
  store ptr %frfk_v, ptr %dfrfk_p, align 8
  store ptr %frf_dv, ptr %dfrfv_p, align 8
  %nfrfk = add i64 %frfk, 1
  br label %fr_fn_l
fr_fn_mk:
  %frdv_fn = call ptr @val_make_func(ptr %arena, ptr %frf_kvs, i64 %frf_len)
  br label %fr_put
fr_sl_l:
  %frsi = phi i64 [ 0, %fr_step ], [ %nfrsi, %fr_sl_n ]
  %frsd = icmp sge i64 %frsi, %snv
  br i1 %frsd, label %fr_sl_z, label %fr_sl_s
fr_sl_s:
  %frs_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %frsi
  %frs_vs = load i32, ptr %frs_vp, align 4
  %frs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %frsi
  %frs_rs = load i32, ptr %frs_rp, align 4
  %frs_m1 = icmp eq i32 %frs_vs, %vsym
  %frs_m2 = icmp eq i32 %frs_rs, %frka32
  %frs_m12 = and i1 %frs_m1, %frs_m2
  br i1 %frs_m12, label %fr_sl_chk_k, label %fr_sl_n
fr_sl_chk_k:
  %frs_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %frsi
  %frs_fs = load i32, ptr %frs_fp, align 4
  %frs_neg = sub i32 0, %frs_fs
  %frs_fl32 = sub i32 %frs_neg, 1
  %frs_fl = sext i32 %frs_fl32 to i64
  %frs_d2lp = getelementptr inbounds [128 x i64], ptr @g_gpu_slot_d2_len, i64 0, i64 %frsi
  %frs_d2l = load i64, ptr %frs_d2lp, align 8
  %frs_has_d2 = icmp sgt i64 %frs_d2l, 0
  %frs_div = select i1 %frs_has_d2, i64 %frs_d2l, i64 %frlen
  %frs_k = sdiv i64 %frs_fl, %frs_div
  %frs_dp = getelementptr inbounds [128 x i64], ptr @g_gpu_last_dlo, i64 0, i64 %frsi
  %frs_dlo = load i64, ptr %frs_dp, align 8
  %frs_dv = add i64 %frs_dlo, %frs_k
  %frs_hit = icmp eq i64 %frs_dv, %domv
  br i1 %frs_hit, label %fr_sl_hit, label %fr_sl_n
fr_sl_n:
  %nfrsi = add i64 %frsi, 1
  br label %fr_sl_l
fr_sl_z:
  %frdv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %frv_t, i64 0)
  br label %fr_put
fr_sl_hit:
  %fr_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %frsi
  %fr_sv = load i64, ptr %fr_svp, align 8
  %frdv1 = call ptr @gpu_decode_scalar(ptr %arena, ptr %frv_t, i64 %fr_sv)
  br label %fr_put
fr_put:
  %frdv = phi ptr [ %frdv0, %fr_sl_z ], [ %frdv1, %fr_sl_hit ], [ %frdv_fn, %fr_fn_mk ]
  %dfrk_p = getelementptr inbounds [16 x %KVEntry], ptr %frkvs, i64 0, i64 %frj, i32 0
  %dfrv_p = getelementptr inbounds [16 x %KVEntry], ptr %frkvs, i64 0, i64 %frj, i32 1
  store ptr %frk, ptr %dfrk_p, align 8
  store ptr %frdv, ptr %dfrv_p, align 8
  %nfrj = add i64 %frj, 1
  br label %fr_loop
fr_done:
  %fdv_fr = call ptr @val_make_record(ptr %arena, ptr %frkvs, i64 %frlen)
  br label %fstep_put
fstep_norm:
  %fsl = call i64 @gpu_find_func_slot_idx(i32 %vsym, i64 %domv, i64 %snv)
  %fsl_ok = icmp sge i64 %fsl, 0
  br i1 %fsl_ok, label %fstep_val, label %fstep_zero
fstep_zero:
  %fdv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %fv_t, i64 0)
  br label %fstep_put
fstep_val:
  %fsv_p = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %fsl
  %fsv = load i64, ptr %fsv_p, align 8
  %f_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %fsl
  %f_isv = load i32, ptr %f_isp, align 4
  %f_isset = icmp ne i32 %f_isv, 0
  br i1 %f_isset, label %fstep_set, label %fstep_sc
fstep_set:
  %fdv_s = call ptr @gpu_decode_set_slot(ptr %arena, i64 %fsl, i64 %fsv)
  br label %fstep_put
fstep_sc:
  %fdv_c = call ptr @gpu_decode_scalar(ptr %arena, ptr %fv_t, i64 %fsv)
  br label %fstep_put
fstep_put:
  %fdv = phi ptr [ %fdv0, %fstep_zero ], [ %fdv_s, %fstep_set ], [ %fdv_c, %fstep_sc ], [ %fdv_fr, %fr_done ], [ %fdv_2d, %f2_done ], [ %fdv_fsq0, %fsq_empty ], [ %fdv_fsq, %fsq_done ]
  %dfk_p = getelementptr inbounds [16 x %KVEntry], ptr %fkvs, i64 0, i64 %fi, i32 0
  %dfv_p = getelementptr inbounds [16 x %KVEntry], ptr %fkvs, i64 0, i64 %fi, i32 1
  store ptr %fk, ptr %dfk_p, align 8
  store ptr %fdv, ptr %dfv_p, align 8
  %nfi = add i64 %fi, 1
  br label %floop
fdone:
  %fval = call ptr @val_make_func(ptr %arena, ptr %fkvs, i64 %flen)
  br label %vstore
chk_seq:
  %is_seq = icmp eq i32 %tv_tag, 5
  br i1 %is_seq, label %do_seq, label %chk_set
chk_set:
  %is_set1 = icmp eq i32 %tv_tag, 4
  %is_set2 = icmp eq i32 %tv_tag, 8
  %is_set = or i1 %is_set1, %is_set2
  br i1 %is_set, label %do_set, label %do_sc
do_set:
  ; Find slot index for %vsym (fld=0) and decode bitmask into canonical VAL_SET
  br label %ds_find
ds_find:
  %dfi = phi i64 [ 0, %do_set ], [ %ndfi, %ds_fnext ]
  %dfd = icmp sge i64 %dfi, %snv
  br i1 %dfd, label %ds_empty, label %ds_fstep
ds_fstep:
  %df_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %dfi
  %df_vs = load i32, ptr %df_vp, align 4
  %df_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %dfi
  %df_fs = load i32, ptr %df_fp, align 4
  %df_m1 = icmp eq i32 %df_vs, %vsym
  %df_m2 = icmp eq i32 %df_fs, 0
  %df_m = and i1 %df_m1, %df_m2
  br i1 %df_m, label %ds_decode, label %ds_fnext
ds_fnext:
  %ndfi = add i64 %dfi, 1
  br label %ds_find
ds_empty:
  %emp_s = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  br label %vstore
ds_decode:
  %ds_mp = getelementptr inbounds i64, ptr %slot_vals, i64 %dfi
  %ds_mask = load i64, ptr %ds_mp, align 8
  %setval = call ptr @gpu_decode_set_slot(ptr %arena, i64 %dfi, i64 %ds_mask)
  br label %vstore
do_seq:
  %p_slen = getelementptr inbounds %Val, ptr %tv, i32 0, i32 3
  %slen0 = load i64, ptr %p_slen, align 8
  %p_sdata = getelementptr inbounds %Val, ptr %tv, i32 0, i32 5
  %sdata = load ptr, ptr %p_sdata, align 8
  ; Check if this variable is a bounded GPU sequence (fld_sym == -100)
  %sq_lidx = call i64 @gpu_find_slot_idx(i32 %vsym, i32 -100, i64 %snv)
  %sq_is_b = icmp sge i64 %sq_lidx, 0
  br i1 %sq_is_b, label %do_seq_bl, label %do_seq_go
do_seq_bl:
  %sq_lvp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %sq_lidx
  %sq_lval = load i64, ptr %sq_lvp, align 8
  br label %do_seq_go
do_seq_go:
  %slen = phi i64 [ %slen0, %do_seq ], [ %sq_lval, %do_seq_bl ]
  %sels = alloca [16 x ptr], align 8
  br label %sloop
sloop:
  %si = phi i64 [ 0, %do_seq_go ], [ %nsi, %sstep_put ]
  %sd = icmp sge i64 %si, %slen
  br i1 %sd, label %sdone, label %sstep
sstep:
  %s_has_t = icmp slt i64 %si, %slen0
  br i1 %s_has_t, label %sstep_gt, label %sstep_nt
sstep_gt:
  %st_p = getelementptr inbounds ptr, ptr %sdata, i64 %si
  %st_t0 = load ptr, ptr %st_p, align 8
  br label %sstep_t
sstep_nt:
  br label %sstep_t
sstep_t:
  %st_t = phi ptr [ %st_t0, %sstep_gt ], [ null, %sstep_nt ]
  %sdom = add i64 %si, 1
  %st_tnn = icmp ne ptr %st_t, null
  br i1 %st_tnn, label %sstep_chk_rec, label %sstep_norm
sstep_chk_rec:
  %st_ttag = load i32, ptr %st_t, align 4
  %st_is_rec = icmp eq i32 %st_ttag, 6
  br i1 %st_is_rec, label %sstep_frec, label %sstep_norm
sstep_frec:
  %p_sfrlen = getelementptr inbounds %Val, ptr %st_t, i32 0, i32 3
  %sfrlen = load i64, ptr %p_sfrlen, align 8
  %p_sfrdata = getelementptr inbounds %Val, ptr %st_t, i32 0, i32 5
  %sfrdata = load ptr, ptr %p_sfrdata, align 8
  %sfrkvs = alloca [16 x %KVEntry], align 8
  br label %sfr_loop
sfr_loop:
  %sfrj = phi i64 [ 0, %sstep_frec ], [ %nsfrj, %sfr_put ]
  %sfrd = icmp sge i64 %sfrj, %sfrlen
  br i1 %sfrd, label %sfr_done, label %sfr_step
sfr_step:
  %sfrk_p = getelementptr inbounds %KVEntry, ptr %sfrdata, i64 %sfrj, i32 0
  %sfrv_p = getelementptr inbounds %KVEntry, ptr %sfrdata, i64 %sfrj, i32 1
  %sfrk = load ptr, ptr %sfrk_p, align 8
  %sfrv_t = load ptr, ptr %sfrv_p, align 8
  %p_sfrka = getelementptr inbounds %Val, ptr %sfrk, i32 0, i32 3
  %sfrka = load i64, ptr %p_sfrka, align 8
  %sfrka32 = trunc i64 %sfrka to i32
  br label %sfr_sl_l
sfr_sl_l:
  %sfrsi = phi i64 [ 0, %sfr_step ], [ %nsfrsi, %sfr_sl_n ]
  %sfrsd = icmp sge i64 %sfrsi, %snv
  br i1 %sfrsd, label %sfr_sl_z, label %sfr_sl_s
sfr_sl_s:
  %sfrs_vp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_var_sym, i64 0, i64 %sfrsi
  %sfrs_vs = load i32, ptr %sfrs_vp, align 4
  %sfrs_rp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_rfld, i64 0, i64 %sfrsi
  %sfrs_rs = load i32, ptr %sfrs_rp, align 4
  %sfrs_m1 = icmp eq i32 %sfrs_vs, %vsym
  %sfrs_m2 = icmp eq i32 %sfrs_rs, %sfrka32
  %sfrs_m12 = and i1 %sfrs_m1, %sfrs_m2
  br i1 %sfrs_m12, label %sfr_sl_chk_k, label %sfr_sl_n
sfr_sl_chk_k:
  %sfrs_fp = getelementptr inbounds [128 x i32], ptr @g_gpu_last_fld_sym, i64 0, i64 %sfrsi
  %sfrs_fs = load i32, ptr %sfrs_fp, align 4
  %sfrs_neg = sub i32 0, %sfrs_fs
  %sfrs_fl32 = sub i32 %sfrs_neg, 1
  %sfrs_fl = sext i32 %sfrs_fl32 to i64
  %sfrs_k = sdiv i64 %sfrs_fl, %sfrlen
  %sfrs_dp = getelementptr inbounds [128 x i64], ptr @g_gpu_last_dlo, i64 0, i64 %sfrsi
  %sfrs_dlo = load i64, ptr %sfrs_dp, align 8
  %sfrs_dv = add i64 %sfrs_dlo, %sfrs_k
  %sfrs_hit = icmp eq i64 %sfrs_dv, %sdom
  br i1 %sfrs_hit, label %sfr_sl_hit, label %sfr_sl_n
sfr_sl_n:
  %nsfrsi = add i64 %sfrsi, 1
  br label %sfr_sl_l
sfr_sl_z:
  %sfrdv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %sfrv_t, i64 0)
  br label %sfr_put
sfr_sl_hit:
  %sfr_svp = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %sfrsi
  %sfr_sv = load i64, ptr %sfr_svp, align 8
  %sfrdv1 = call ptr @gpu_decode_scalar(ptr %arena, ptr %sfrv_t, i64 %sfr_sv)
  br label %sfr_put
sfr_put:
  %sfrdv = phi ptr [ %sfrdv0, %sfr_sl_z ], [ %sfrdv1, %sfr_sl_hit ]
  %dsfrk_p = getelementptr inbounds [16 x %KVEntry], ptr %sfrkvs, i64 0, i64 %sfrj, i32 0
  %dsfrv_p = getelementptr inbounds [16 x %KVEntry], ptr %sfrkvs, i64 0, i64 %sfrj, i32 1
  store ptr %sfrk, ptr %dsfrk_p, align 8
  store ptr %sfrdv, ptr %dsfrv_p, align 8
  %nsfrj = add i64 %sfrj, 1
  br label %sfr_loop
sfr_done:
  %sdv_fr = call ptr @val_make_record(ptr %arena, ptr %sfrkvs, i64 %sfrlen)
  br label %sstep_put
sstep_norm:
  %ssl = call i64 @gpu_find_func_slot_idx(i32 %vsym, i64 %sdom, i64 %snv)
  %ssl_ok = icmp sge i64 %ssl, 0
  br i1 %ssl_ok, label %sstep_val, label %sstep_zero
sstep_zero:
  %sdv0 = call ptr @gpu_decode_scalar(ptr %arena, ptr %st_t, i64 0)
  br label %sstep_put
sstep_val:
  %ssv_p = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %ssl
  %ssv = load i64, ptr %ssv_p, align 8
  %s_isp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_set, i64 0, i64 %ssl
  %s_isv = load i32, ptr %s_isp, align 4
  %s_isset = icmp ne i32 %s_isv, 0
  br i1 %s_isset, label %sstep_set, label %sstep_sc_chk
sstep_sc_chk:
  %s_nt_en = icmp eq ptr %st_t, null
  br i1 %s_nt_en, label %sstep_chk_en, label %sstep_sc
sstep_chk_en:
  %s_enp = getelementptr inbounds [128 x i32], ptr @g_gpu_slot_is_enum, i64 0, i64 %ssl
  %s_env = load i32, ptr %s_enp, align 4
  %s_isen = icmp ne i32 %s_env, 0
  br i1 %s_isen, label %sstep_enum, label %sstep_sc
sstep_enum:
  %s_ep1 = icmp sge i64 %ssv, 0
  %s_ep2 = icmp slt i64 %ssv, 64
  %s_epok = and i1 %s_ep1, %s_ep2
  br i1 %s_epok, label %sstep_enum2, label %sstep_sc
sstep_enum2:
  %s_esp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_syms, i64 0, i64 %ssv
  %s_esym = load i32, ptr %s_esp, align 4
  %s_emp = getelementptr inbounds [64 x i32], ptr @g_gpu_last_enum_is_model, i64 0, i64 %ssv
  %s_emod = load i32, ptr %s_emp, align 4
  %s_ism = icmp ne i32 %s_emod, 0
  br i1 %s_ism, label %sstep_emodel, label %sstep_estr
sstep_emodel:
  %sdv_em = call ptr @val_make_model(ptr %arena, i32 %s_esym)
  br label %sstep_put
sstep_estr:
  %sdv_es = call ptr @val_make_str(ptr %arena, i32 %s_esym)
  br label %sstep_put
sstep_int:
  %sdv_i = call ptr @val_make_int(ptr %arena, i64 %ssv)
  br label %sstep_put
sstep_set:
  %sdv_s = call ptr @gpu_decode_set_slot(ptr %arena, i64 %ssl, i64 %ssv)
  br label %sstep_put
sstep_sc:
  %sdv_c = call ptr @gpu_decode_scalar(ptr %arena, ptr %st_t, i64 %ssv)
  br label %sstep_put
sstep_put:
  %sdv = phi ptr [ %sdv0, %sstep_zero ], [ %sdv_s, %sstep_set ], [ %sdv_c, %sstep_sc ], [ %sdv_i, %sstep_int ], [ %sdv_fr, %sfr_done ], [ %sdv_em, %sstep_emodel ], [ %sdv_es, %sstep_estr ]
  %ds_p = getelementptr inbounds [16 x ptr], ptr %sels, i64 0, i64 %si
  store ptr %sdv, ptr %ds_p, align 8
  %nsi = add i64 %si, 1
  br label %sloop
sdone:
  %sqval = call ptr @val_make_seq(ptr %arena, ptr %sels, i64 %slen)
  br label %vstore
do_sc:
  %scv = call i64 @gpu_find_slot_val(i32 %vsym, i32 0, ptr %slot_vals, i64 %snv)
  %sval = call ptr @gpu_decode_scalar(ptr %arena, ptr %tv, i64 %scv)
  br label %vstore
vstore:
  %vout = phi ptr [ %rval, %rdone ], [ %tv, %dr_ret_tmpl ], [ %arval, %dr_alt_done ], [ %fval, %fdone ], [ %sqval, %sdone ], [ %emp_s, %ds_empty ], [ %setval, %ds_decode ], [ %sval, %do_sc ]
  %vslot = getelementptr inbounds ptr, ptr %vals, i64 %vi
  store ptr %vout, ptr %vslot, align 8
  %nvi = add i64 %vi, 1
  br label %vloop
vdone:
  ret ptr %st
fail:
  ret ptr null
}

define i32 @checker_run_gpu_liveness(ptr %state_arena, ptr %mod, ptr %cfg, ptr %vis_path) {
entry:
  %t0_ms = call i64 @sys_time_ms()
  %fd = call i32 @sys_open(ptr %vis_path, i32 0, i32 0)
  %fd_bad = icmp slt i32 %fd, 0
  br i1 %fd_bad, label %err_io, label %rd_hdr
err_io:
  ret i32 151

rd_hdr:
  %hdr = alloca [6 x i64], align 8
  %hr = call i64 @sys_read(i32 %fd, ptr %hdr, i64 48)
  %h_ok = icmp eq i64 %hr, 48
  br i1 %h_ok, label %chk_magic, label %err_close
chk_magic:
  %h0p = getelementptr inbounds [6 x i64], ptr %hdr, i64 0, i64 0
  %h1p = getelementptr inbounds [6 x i64], ptr %hdr, i64 0, i64 1
  %h2p = getelementptr inbounds [6 x i64], ptr %hdr, i64 0, i64 2
  %h3p = getelementptr inbounds [6 x i64], ptr %hdr, i64 0, i64 3
  %h4p = getelementptr inbounds [6 x i64], ptr %hdr, i64 0, i64 4
  %h5p = getelementptr inbounds [6 x i64], ptr %hdr, i64 0, i64 5
  %magic = load i64, ptr %h0p, align 8
  %gpu_dist = load i64, ptr %h1p, align 8
  %gpu_gen = load i64, ptr %h2p, align 8
  %gpu_depth = load i64, ptr %h3p, align 8
  %vis_words = load i64, ptr %h4p, align 8
  %gpu_edges = load i64, ptr %h5p, align 8
  %m_ok = icmp eq i64 %magic, 5283933728219288369
  %vw_pos = icmp sgt i64 %vis_words, 0
  %vw_cap = icmp sle i64 %vis_words, 1073741824
  %gd_ok0 = icmp sge i64 %gpu_dist, 0
  %gd_ok1 = icmp sle i64 %gpu_dist, 1073741824
  %ge_ok0 = icmp sge i64 %gpu_edges, 0
  %ge_ok1 = icmp sle i64 %gpu_edges, 1073741824
  %h_a = and i1 %m_ok, %vw_pos
  %h_b = and i1 %vw_cap, %gd_ok0
  %h_c = and i1 %gd_ok1, %ge_ok0
  %h_d = and i1 %h_a, %h_b
  %h_e = and i1 %h_c, %ge_ok1
  %hdr_ok = and i1 %h_d, %h_e
  br i1 %hdr_ok, label %rd_vis, label %err_close

err_close:
  call i32 @sys_close(i32 %fd)
  ret i32 151

rd_vis:
  %vis_bytes = shl i64 %vis_words, 2
  %vis_buf = call ptr @sys_mmap(ptr null, i64 %vis_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %vb_null = icmp eq ptr %vis_buf, null
  br i1 %vb_null, label %err_close, label %rd_vis_loop
rd_vis_loop:
  %roff = phi i64 [ 0, %rd_vis ], [ %nroff, %rd_vis_step ]
  %rdone = icmp sge i64 %roff, %vis_bytes
  br i1 %rdone, label %rd_edges_chk, label %rd_vis_step
rd_vis_step:
  %rrem = sub i64 %vis_bytes, %roff
  %rptr = getelementptr inbounds i8, ptr %vis_buf, i64 %roff
  %got = call i64 @sys_read(i32 %fd, ptr %rptr, i64 %rrem)
  %gok = icmp sgt i64 %got, 0
  %nroff = add i64 %roff, %got
  br i1 %gok, label %rd_vis_loop, label %err_close_vis

err_close_vis:
  call i32 @sys_munmap(ptr %vis_buf, i64 %vis_bytes)
  br label %err_close

rd_edges_chk:
  %ebuf_p = alloca ptr, align 8
  %ebytes_p = alloca i64, align 8
  store ptr null, ptr %ebuf_p, align 8
  store i64 0, ptr %ebytes_p, align 8
  %has_ge = icmp sgt i64 %gpu_edges, 0
  br i1 %has_ge, label %rd_edges_alloc, label %rd_vis_done
rd_edges_alloc:
  %ebytes = shl i64 %gpu_edges, 3
  %ebuf0 = call ptr @sys_mmap(ptr null, i64 %ebytes, i32 3, i32 4098, i32 -1, i64 0)
  %eb_nn = icmp ne ptr %ebuf0, null
  br i1 %eb_nn, label %rd_edges_go, label %rd_vis_done
rd_edges_go:
  store ptr %ebuf0, ptr %ebuf_p, align 8
  store i64 %ebytes, ptr %ebytes_p, align 8
  br label %rd_edges_loop
rd_edges_loop:
  %eoff = phi i64 [ 0, %rd_edges_go ], [ %neoff, %rd_edges_step ]
  %edone = icmp sge i64 %eoff, %ebytes
  br i1 %edone, label %rd_vis_done, label %rd_edges_step
rd_edges_step:
  %erem = sub i64 %ebytes, %eoff
  %eptr = getelementptr inbounds i8, ptr %ebuf0, i64 %eoff
  %egot = call i64 @sys_read(i32 %fd, ptr %eptr, i64 %erem)
  %egok = icmp sgt i64 %egot, 0
  %neoff = add i64 %eoff, %egot
  br i1 %egok, label %rd_edges_loop, label %err_close_edges

err_close_edges:
  call i32 @sys_munmap(ptr %ebuf0, i64 %ebytes)
  br label %err_close_vis

rd_vis_done:
  call i32 @sys_close(i32 %fd)

  %scratch_arena = alloca %Arena, align 8
  %sc_rc = call i32 @arena_init(ptr %scratch_arena, i64 134217728)
  %sc_err = icmp slt i32 %sc_rc, 0
  br i1 %sc_err, label %unmap_vis_oom, label %resolve_spec

unmap_vis_oom:
  %eb_oom = load ptr, ptr %ebuf_p, align 8
  %eb_oom_sz = load i64, ptr %ebytes_p, align 8
  %has_eb_oom = icmp ne ptr %eb_oom, null
  br i1 %has_eb_oom, label %unmap_eb_oom, label %unmap_vis_oom2
unmap_eb_oom:
  call i32 @sys_munmap(ptr %eb_oom, i64 %eb_oom_sz)
  br label %unmap_vis_oom2
unmap_vis_oom2:
  call i32 @sys_munmap(ptr %vis_buf, i64 %vis_bytes)
  ret i32 152

resolve_spec:
  %init_node_p = alloca ptr, align 8
  %next_node_p = alloca ptr, align 8
  store ptr null, ptr %init_node_p, align 8
  store ptr null, ptr %next_node_p, align 8
  %p_spec_sym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %spec_sym = load i32, ptr %p_spec_sym, align 4
  %has_spec = icmp ne i32 %spec_sym, 0
  br i1 %has_spec, label %use_spec, label %use_in
use_spec:
  %src = call i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %init_node_p, ptr %next_node_p)
  %sok = icmp eq i32 %src, 0
  br i1 %sok, label %have_spec, label %cleanup_75
use_in:
  %p_is = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %p_ns = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %isym = load i32, ptr %p_is, align 4
  %nsym = load i32, ptr %p_ns, align 4
  %iop = call ptr @module_find_op(ptr %mod, i32 %isym)
  %nop = call ptr @module_find_op(ptr %mod, i32 %nsym)
  %ok1 = icmp ne ptr %iop, null
  %ok2 = icmp ne ptr %nop, null
  %ok12 = and i1 %ok1, %ok2
  br i1 %ok12, label %st_in, label %cleanup_75
st_in:
  %p_ib = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %p_nb = getelementptr inbounds %AstNode, ptr %nop, i32 0, i32 5
  %ib = load ptr, ptr %p_ib, align 8
  %nb = load ptr, ptr %p_nb, align 8
  store ptr %ib, ptr %init_node_p, align 8
  store ptr %nb, ptr %next_node_p, align 8
  br label %have_spec

have_spec:
  %init_node = load ptr, ptr %init_node_p, align 8
  %next_node = load ptr, ptr %next_node_p, align 8
  %states_buf = alloca %Buf, align 8
  %edge_u_buf = alloca %Buf, align 8
  %edge_v_buf = alloca %Buf, align 8
  %fpidx_map  = alloca %FpIdxMap, align 8
  call i32 @buf_init(ptr %states_buf, i64 65536)
  call i32 @buf_init(ptr %edge_u_buf, i64 65536)
  call i32 @buf_init(ptr %edge_v_buf, i64 65536)
  %cap0 = mul i64 %gpu_dist, 4
  %cap1 = icmp slt i64 %cap0, 4096
  %cap_min = select i1 %cap1, i64 4096, i64 %cap0
  br label %cap_p2_loop
cap_p2_loop:
  %cap_p2 = phi i64 [ 4096, %have_spec ], [ %cap_p2_n, %cap_p2_step ]
  %cap_p2_ok = icmp sge i64 %cap_p2, %cap_min
  br i1 %cap_p2_ok, label %cap_p2_done, label %cap_p2_step
cap_p2_step:
  %cap_p2_n = shl i64 %cap_p2, 1
  br label %cap_p2_loop
cap_p2_done:
  %fpi_rc = call i32 @fpidx_init(ptr %fpidx_map, i64 %cap_p2)
  %fpi_bad = icmp slt i32 %fpi_rc, 0
  br i1 %fpi_bad, label %cleanup_all_75, label %eval_init_gl
eval_init_gl:

  ; Evaluate Init on CPU to get exact initial states (depth=0) and %Val type template
  %init_list = alloca %StateList, align 8
  call ptr @rt_memset(ptr %init_list, i8 0, i64 24)
  %i_rc = call i32 @eval_init(ptr %scratch_arena, ptr %mod, ptr %init_node, ptr %init_list)
  %i_ok = icmp eq i32 %i_rc, 0
  br i1 %i_ok, label %init_add_prep, label %cleanup_all_75

init_add_prep:
  %il_items = load ptr, ptr %init_list, align 8
  %p_il_len = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il_len = load i64, ptr %p_il_len, align 8
  %has_i0 = icmp sgt i64 %il_len, 0
  br i1 %has_i0, label %init_add_loop, label %cleanup_all_75

init_add_loop:
  %ii = phi i64 [ 0, %init_add_prep ], [ %nii, %init_add_next ]
  %icnt = phi i64 [ 0, %init_add_prep ], [ %nicnt, %init_add_next ]
  %idone = icmp sge i64 %ii, %il_len
  br i1 %idone, label %decode_gpu_prep, label %init_add_step
init_add_step:
  %isp = getelementptr inbounds ptr, ptr %il_items, i64 %ii
  %ist = load ptr, ptr %isp, align 8
  %ifp = call i64 @state_fp(ptr %ist)
  %iex = call i64 @fpidx_get(ptr %fpidx_map, i64 %ifp)
  %inew = icmp slt i64 %iex, 0
  br i1 %inew, label %init_add_put, label %init_add_next
init_add_put:
  %icp = call ptr @state_deep_copy(ptr %state_arena, ptr %ist)
  %icp_null = icmp eq ptr %icp, null
  br i1 %icp_null, label %cleanup_all_75, label %init_add_put_ok
init_add_put_ok:
  %p_ifp = getelementptr inbounds %State, ptr %icp, i32 0, i32 3
  %p_id = getelementptr inbounds %State, ptr %icp, i32 0, i32 2
  %p_ipr = getelementptr inbounds %State, ptr %icp, i32 0, i32 4
  store i64 %ifp, ptr %p_ifp, align 8
  store i32 0, ptr %p_id, align 4
  store i64 -1, ptr %p_ipr, align 8
  call void @fpidx_put(ptr %fpidx_map, i64 %ifp, i64 %icnt)
  %ip_rc = call i32 @buf_push_ptr(ptr %states_buf, ptr %icp)
  %ip_bad = icmp slt i32 %ip_rc, 0
  br i1 %ip_bad, label %cleanup_all_75, label %init_add_put_inc
init_add_put_inc:
  %icnt1 = add i64 %icnt, 1
  br label %init_add_next
init_add_next:
  %nicnt = phi i64 [ %icnt, %init_add_step ], [ %icnt1, %init_add_put_inc ]
  %nii = add i64 %ii, 1
  br label %init_add_loop

decode_gpu_prep:
  %sb_d0 = load ptr, ptr %states_buf, align 8
  %tmpl_st = load ptr, ptr %sb_d0, align 8
  %snv32 = load i32, ptr @g_gpu_last_nvars, align 4
  %snv = sext i32 %snv32 to i64
  %is_bp32 = load i32, ptr @g_gpu_last_bit_packed, align 4
  %is_bp = icmp ne i32 %is_bp32, 0
  %slot_vals = alloca [128 x i64], align 8
  %dist_p = alloca i64, align 8
  store i64 %icnt, ptr %dist_p, align 8
  ; Allocate bit_to_id[vis_words * 32] (stores state_idx + 1) when GPU edges are present
  %ebuf_chk = load ptr, ptr %ebuf_p, align 8
  %use_gpu_e = icmp ne ptr %ebuf_chk, null
  %b2i_bytes = shl i64 %vis_words, 7
  %b2i_p = alloca ptr, align 8
  store ptr null, ptr %b2i_p, align 8
  %hx_flag = load i32, ptr @g_gpu_hash_export, align 4
  %is_hx = icmp ne i32 %hx_flag, 0
  br i1 %is_hx, label %hx_loop_init, label %chk_alloc_b2i
hx_loop_init:
  ; Validate dedup=1 hash-export bounds before reading vis_buf[8388608 + hi * snv ..]
  %snv_ok0 = icmp sge i64 %snv, 0
  %snv_ok1 = icmp sle i64 %snv, 128
  %vw_hx_ok = icmp sge i64 %vis_words, 8388608
  %hx_avail = sub i64 %vis_words, 8388608
  %hx_need = mul i64 %gpu_dist, %snv
  %hx_fits = icmp sle i64 %hx_need, %hx_avail
  %hx_b0 = and i1 %snv_ok0, %snv_ok1
  %hx_b1 = and i1 %vw_hx_ok, %hx_fits
  %hx_ok = and i1 %hx_b0, %hx_b1
  br i1 %hx_ok, label %hx_loop, label %cleanup_dec_75
hx_loop:
  %hxi = phi i64 [ 0, %hx_loop_init ], [ %nhxi, %hx_next ]
  %hxd = icmp sge i64 %hxi, %gpu_dist
  br i1 %hxd, label %decode_done, label %hx_step
hx_step:
  %hx_base0 = mul i64 %hxi, %snv
  %hx_base  = add i64 %hx_base0, 8388608
  br label %hx_sl_l
hx_sl_l:
  %hxj = phi i64 [ 0, %hx_step ], [ %nhxj, %hx_sl_s ]
  %hxs_d = icmp sge i64 %hxj, %snv
  br i1 %hxs_d, label %hx_build, label %hx_sl_s
hx_sl_s:
  %hx_off = add i64 %hx_base, %hxj
  %hx_vp  = getelementptr inbounds i32, ptr %vis_buf, i64 %hx_off
  %hx_v32 = load i32, ptr %hx_vp, align 4
  %hx_v64 = sext i32 %hx_v32 to i64
  %hx_out = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %hxj
  store i64 %hx_v64, ptr %hx_out, align 8
  %nhxj = add i64 %hxj, 1
  br label %hx_sl_l
hx_build:
  %hx_st = call ptr @gpu_reconstruct_state(ptr %state_arena, ptr %mod, ptr %tmpl_st, ptr %slot_vals, i64 %snv)
  %hx_nn = icmp ne ptr %hx_st, null
  br i1 %hx_nn, label %hx_fp, label %cleanup_dec_75
hx_fp:
  %hx_nfp = call i64 @state_fp(ptr %hx_st)
  %hx_ex  = call i64 @fpidx_get(ptr %fpidx_map, i64 %hx_nfp)
  %hx_new = icmp slt i64 %hx_ex, 0
  br i1 %hx_new, label %hx_put, label %hx_next
hx_put:
  %hx_cd = load i64, ptr %dist_p, align 8
  %hx_pfp = getelementptr inbounds %State, ptr %hx_st, i32 0, i32 3
  store i64 %hx_nfp, ptr %hx_pfp, align 8
  call void @fpidx_put(ptr %fpidx_map, i64 %hx_nfp, i64 %hx_cd)
  %hxp_rc = call i32 @buf_push_ptr(ptr %states_buf, ptr %hx_st)
  %hxp_bad = icmp slt i32 %hxp_rc, 0
  br i1 %hxp_bad, label %cleanup_dec_75, label %hx_put_inc
hx_put_inc:
  %hx_cd1 = add i64 %hx_cd, 1
  store i64 %hx_cd1, ptr %dist_p, align 8
  br label %hx_next
hx_next:
  %nhxi = add i64 %hxi, 1
  br label %hx_loop
chk_alloc_b2i:
  br i1 %use_gpu_e, label %alloc_b2i, label %wloop
alloc_b2i:
  %b2i_m = call ptr @sys_mmap(ptr null, i64 %b2i_bytes, i32 3, i32 4098, i32 -1, i64 0)
  store ptr %b2i_m, ptr %b2i_p, align 8
  br label %wloop

wloop:
  %wi = phi i64 [ 0, %chk_alloc_b2i ], [ 0, %alloc_b2i ], [ %nwi, %wnext ]
  %wdone = icmp sge i64 %wi, %vis_words
  br i1 %wdone, label %decode_done, label %wstep
wstep:
  %wp = getelementptr inbounds i32, ptr %vis_buf, i64 %wi
  %w0 = load i32, ptr %wp, align 4
  %wnz = icmp ne i32 %w0, 0
  br i1 %wnz, label %bloop, label %wnext
bloop:
  %w = phi i32 [ %w0, %wstep ], [ %w_clr, %bnext ]
  %tz32 = call i32 @llvm.cttz.i32(i32 %w, i1 true)
  %tz64 = zext i32 %tz32 to i64
  %wsh = shl i64 %wi, 5
  %bidx = or i64 %wsh, %tz64
  br i1 %is_bp, label %dec_bp, label %dec_mr
dec_bp:
  br label %bp_l
bp_l:
  %bk = phi i64 [ 0, %dec_bp ], [ %nbk, %bp_s ]
  %bd = icmp sge i64 %bk, %snv
  br i1 %bd, label %dec_build, label %bp_s
bp_s:
  %sh_p = getelementptr inbounds [128 x i64], ptr @g_gpu_last_shift, i64 0, i64 %bk
  %mk_p = getelementptr inbounds [128 x i64], ptr @g_gpu_last_mask, i64 0, i64 %bk
  %mn_p = getelementptr inbounds [128 x i64], ptr @g_gpu_last_min, i64 0, i64 %bk
  %shv = load i64, ptr %sh_p, align 8
  %mkv = load i64, ptr %mk_p, align 8
  %mnv = load i64, ptr %mn_p, align 8
  %bs1 = lshr i64 %bidx, %shv
  %bs2 = and i64 %bs1, %mkv
  %bsv = add i64 %bs2, %mnv
  %bs_out = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %bk
  store i64 %bsv, ptr %bs_out, align 8
  %nbk = add i64 %bk, 1
  br label %bp_l

dec_mr:
  %snv_m1 = sub i64 %snv, 1
  br label %mr_l
mr_l:
  %mk = phi i64 [ %snv_m1, %dec_mr ], [ %nmk, %mr_s ]
  %mrem = phi i64 [ %bidx, %dec_mr ], [ %nmrem, %mr_s ]
  %md = icmp slt i64 %mk, 0
  br i1 %md, label %dec_build, label %mr_s
mr_s:
  %sp_p = getelementptr inbounds [128 x i64], ptr @g_gpu_last_span, i64 0, i64 %mk
  %mn_p2 = getelementptr inbounds [128 x i64], ptr @g_gpu_last_min, i64 0, i64 %mk
  %spv = load i64, ptr %sp_p, align 8
  %mnv2 = load i64, ptr %mn_p2, align 8
  %mmod = urem i64 %mrem, %spv
  %nmrem = udiv i64 %mrem, %spv
  %msv = add i64 %mmod, %mnv2
  %ms_out = getelementptr inbounds [128 x i64], ptr %slot_vals, i64 0, i64 %mk
  store i64 %msv, ptr %ms_out, align 8
  %nmk = sub i64 %mk, 1
  br label %mr_l

dec_build:
  %nst = call ptr @gpu_reconstruct_state(ptr %state_arena, ptr %mod, ptr %tmpl_st, ptr %slot_vals, i64 %snv)
  %nst_nn = icmp ne ptr %nst, null
  br i1 %nst_nn, label %dec_fp, label %cleanup_dec_75
dec_fp:
  %nfp = call i64 @state_fp(ptr %nst)
  %ex = call i64 @fpidx_get(ptr %fpidx_map, i64 %nfp)
  %is_new = icmp slt i64 %ex, 0
  br i1 %is_new, label %dec_put, label %dec_map_ex
dec_map_ex:
  %b2i_ex = load ptr, ptr %b2i_p, align 8
  %has_b2i_ex = icmp ne ptr %b2i_ex, null
  br i1 %has_b2i_ex, label %dec_map_ex_st, label %bnext
dec_map_ex_st:
  %ex1 = add i64 %ex, 1
  %ex1_32 = trunc i64 %ex1 to i32
  %b2i_ep = getelementptr inbounds i32, ptr %b2i_ex, i64 %bidx
  store i32 %ex1_32, ptr %b2i_ep, align 4
  br label %bnext
dec_put:
  %cd = load i64, ptr %dist_p, align 8
  %p_nfp = getelementptr inbounds %State, ptr %nst, i32 0, i32 3
  store i64 %nfp, ptr %p_nfp, align 8
  call void @fpidx_put(ptr %fpidx_map, i64 %nfp, i64 %cd)
  %dp_rc = call i32 @buf_push_ptr(ptr %states_buf, ptr %nst)
  %dp_bad = icmp slt i32 %dp_rc, 0
  br i1 %dp_bad, label %cleanup_dec_75, label %dec_put_b2i_chk
dec_put_b2i_chk:
  %b2i_nw = load ptr, ptr %b2i_p, align 8
  %has_b2i_nw = icmp ne ptr %b2i_nw, null
  br i1 %has_b2i_nw, label %dec_put_b2i, label %dec_put_inc
dec_put_b2i:
  %cd_p1 = add i64 %cd, 1
  %cd_p1_32 = trunc i64 %cd_p1 to i32
  %b2i_np = getelementptr inbounds i32, ptr %b2i_nw, i64 %bidx
  store i32 %cd_p1_32, ptr %b2i_np, align 4
  br label %dec_put_inc
dec_put_inc:
  %cd1 = add i64 %cd, 1
  store i64 %cd1, ptr %dist_p, align 8
  br label %bnext
bnext:
  %wm1 = sub i32 %w, 1
  %w_clr = and i32 %w, %wm1
  %wmore = icmp ne i32 %w_clr, 0
  br i1 %wmore, label %bloop, label %wnext
wnext:
  %nwi = add i64 %wi, 1
  br label %wloop

decode_done:
  call i32 @sys_munmap(ptr %vis_buf, i64 %vis_bytes)
  %fin_dist = load i64, ptr %dist_p, align 8
  %ebuf_fin = load ptr, ptr %ebuf_p, align 8
  %ebytes_fin = load i64, ptr %ebytes_p, align 8
  %b2i_fin = load ptr, ptr %b2i_p, align 8
  %has_ge_ok1 = icmp ne ptr %ebuf_fin, null
  %has_ge_ok2 = icmp ne ptr %b2i_fin, null
  %fast_gpu_edges = and i1 %has_ge_ok1, %has_ge_ok2
  br i1 %fast_gpu_edges, label %load_gpu_edges, label %fallback_cpu_edges

load_gpu_edges:
  ; Zero CPU Next evaluation: map GPU-extracted (u_bidx, v_bidx) -> (u_id, v_id) in O(E)!
  %uid_slot = alloca i32, align 4
  %vid_slot = alloca i32, align 4
  %max_bidx = shl i64 %vis_words, 5
  br label %ge_loop
ge_loop:
  %gei = phi i64 [ 0, %load_gpu_edges ], [ %ngei, %ge_next ]
  %ged = icmp sge i64 %gei, %gpu_edges
  br i1 %ged, label %ge_done, label %ge_step
ge_step:
  %ge2 = shl i64 %gei, 1
  %ge2p1 = or i64 %ge2, 1
  %gup = getelementptr inbounds i32, ptr %ebuf_fin, i64 %ge2
  %gvp = getelementptr inbounds i32, ptr %ebuf_fin, i64 %ge2p1
  %gub32 = load i32, ptr %gup, align 4
  %gvb32 = load i32, ptr %gvp, align 4
  %gub = zext i32 %gub32 to i64
  %gvb = zext i32 %gvb32 to i64
  %gub_ok = icmp ult i64 %gub, %max_bidx
  %gvb_ok = icmp ult i64 %gvb, %max_bidx
  %gb_ok = and i1 %gub_ok, %gvb_ok
  br i1 %gb_ok, label %ge_map, label %ge_next
ge_map:
  %u1p = getelementptr inbounds i32, ptr %b2i_fin, i64 %gub
  %v1p = getelementptr inbounds i32, ptr %b2i_fin, i64 %gvb
  %u1 = load i32, ptr %u1p, align 4
  %v1 = load i32, ptr %v1p, align 4
  %u1_ok = icmp sgt i32 %u1, 0
  %v1_ok = icmp sgt i32 %v1, 0
  %uv_ok = and i1 %u1_ok, %v1_ok
  br i1 %uv_ok, label %ge_push, label %ge_next
ge_push:
  %uid = sub i32 %u1, 1
  %vid = sub i32 %v1, 1
  store i32 %uid, ptr %uid_slot, align 4
  store i32 %vid, ptr %vid_slot, align 4
  call i32 @buf_push_bytes(ptr %edge_u_buf, ptr %uid_slot, i64 4)
  call i32 @buf_push_bytes(ptr %edge_v_buf, ptr %vid_slot, i64 4)
  br label %ge_next
ge_next:
  %ngei = add i64 %gei, 1
  br label %ge_loop
ge_done:
  call i32 @sys_munmap(ptr %ebuf_fin, i64 %ebytes_fin)
  call i32 @sys_munmap(ptr %b2i_fin, i64 %b2i_bytes)
  br label %run_live

fallback_cpu_edges:
  %fb_he = icmp ne ptr %ebuf_fin, null
  br i1 %fb_he, label %fb_ue, label %fb_chk_b
fb_ue:
  call i32 @sys_munmap(ptr %ebuf_fin, i64 %ebytes_fin)
  br label %fb_chk_b
fb_chk_b:
  %fb_hb = icmp ne ptr %b2i_fin, null
  br i1 %fb_hb, label %fb_ub, label %fb_run_gp
fb_ub:
  call i32 @sys_munmap(ptr %b2i_fin, i64 %b2i_bytes)
  br label %fb_run_gp
fb_run_gp:
  %gw = load i32, ptr @g_workers, align 4
  %gp_rc = call i32 @checker_graph_pass_par(ptr %scratch_arena, ptr %state_arena, ptr %mod, ptr %cfg, ptr null, ptr %next_node, ptr %states_buf, i64 %fin_dist, ptr %fpidx_map, ptr %edge_u_buf, ptr %edge_v_buf, i32 %gw)
  %gp_err = icmp ne i32 %gp_rc, 0
  br i1 %gp_err, label %gp_fail, label %run_live

gp_fail:
  call void @fpidx_free(ptr %fpidx_map)
  call void @buf_free(ptr %edge_u_buf)
  call void @buf_free(ptr %edge_v_buf)
  call void @buf_free(ptr %states_buf)
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 %gp_rc

run_live:
  call void @fpidx_free(ptr %fpidx_map)
  call void @arena_reset(ptr %scratch_arena)
  %sb_fin = load ptr, ptr %states_buf, align 8
  %eu_fin = load ptr, ptr %edge_u_buf, align 8
  %ev_fin = load ptr, ptr %edge_v_buf, align 8
  %p_eub = getelementptr inbounds %Buf, ptr %edge_u_buf, i32 0, i32 1
  %eu_bytes = load i64, ptr %p_eub, align 8
  %num_edges = ashr i64 %eu_bytes, 2
  ; Verify action properties ([][A]_v) on all GPU-extracted transitions before SCC liveness
  %ap_vsym = alloca i32, align 4
  store i32 0, ptr %ap_vsym, align 4
  %ap_sym_buf = alloca %Buf, align 8
  %ap_sb0 = getelementptr inbounds %Buf, ptr %ap_sym_buf, i32 0, i32 0
  %ap_sb1 = getelementptr inbounds %Buf, ptr %ap_sym_buf, i32 0, i32 1
  %ap_sb2 = getelementptr inbounds %Buf, ptr %ap_sym_buf, i32 0, i32 2
  store ptr null, ptr %ap_sb0, align 8
  store i64 0, ptr %ap_sb1, align 8
  store i64 0, ptr %ap_sb2, align 8
  %ap_nperms = call i64 @checker_build_sym_group(ptr %state_arena, ptr %mod, ptr %cfg, ptr %ap_sym_buf)
  %ap_perms_arr = load ptr, ptr %ap_sb0, align 8
  ; Verify state-level []P properties (and invariants) on all GPU-discovered states
  br label %sp_st_loop
sp_st_loop:
  %spsi = phi i64 [ 0, %run_live ], [ %nspsi, %sp_st_next ]
  %spsd = icmp sge i64 %spsi, %fin_dist
  br i1 %spsd, label %ap_edge_loop, label %sp_st_step
sp_st_step:
  %sp_stp = getelementptr inbounds ptr, ptr %sb_fin, i64 %spsi
  %sp_st = load ptr, ptr %sp_stp, align 8
  call void @arena_reset(ptr %scratch_arena)
  %sp_rc = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %sp_st, ptr %ap_vsym, i32 0)
  %sp_viol = icmp eq i32 %sp_rc, 1
  br i1 %sp_viol, label %ap_viol_12, label %sp_st_next
sp_st_next:
  %nspsi = add i64 %spsi, 1
  br label %sp_st_loop
ap_edge_loop:
  %apei = phi i64 [ 0, %sp_st_loop ], [ %napei, %ap_edge_next ]
  %aped = icmp sge i64 %apei, %num_edges
  br i1 %aped, label %ap_edge_done, label %ap_edge_step
ap_edge_step:
  %apu_p = getelementptr inbounds i32, ptr %eu_fin, i64 %apei
  %apv_p = getelementptr inbounds i32, ptr %ev_fin, i64 %apei
  %apu32 = load i32, ptr %apu_p, align 4
  %apv32 = load i32, ptr %apv_p, align 4
  %apu64 = zext i32 %apu32 to i64
  %apv64 = zext i32 %apv32 to i64
  %ap_usp = getelementptr inbounds ptr, ptr %sb_fin, i64 %apu64
  %ap_vsp = getelementptr inbounds ptr, ptr %sb_fin, i64 %apv64
  %ap_ust = load ptr, ptr %ap_usp, align 8
  %ap_vst = load ptr, ptr %ap_vsp, align 8
  call void @arena_reset(ptr %scratch_arena)
  %ap_rc = call i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %ap_ust, ptr %ap_vst, ptr %ap_vsym)
  %ap_is1 = icmp eq i32 %ap_rc, 1
  br i1 %ap_is1, label %ap_try_sym, label %ap_chk_inv
ap_try_sym:
  %ap_hsym = icmp sgt i64 %ap_nperms, 0
  br i1 %ap_hsym, label %ap_sym_l, label %ap_viol_13
ap_sym_l:
  %ap_pi = phi i64 [ 0, %ap_try_sym ], [ %nap_pi, %ap_sym_n ]
  %ap_pd = icmp sge i64 %ap_pi, %ap_nperms
  br i1 %ap_pd, label %ap_viol_13, label %ap_sym_s
ap_sym_s:
  call void @arena_reset(ptr %scratch_arena)
  %ap_pp = getelementptr inbounds ptr, ptr %ap_perms_arr, i64 %ap_pi
  %ap_pf = load ptr, ptr %ap_pp, align 8
  %ap_vvals_p = getelementptr inbounds %State, ptr %ap_vst, i32 0, i32 0
  %ap_vvals = load ptr, ptr %ap_vvals_p, align 8
  %ap_vnv_p = getelementptr inbounds %State, ptr %ap_vst, i32 0, i32 1
  %ap_vnv32 = load i32, ptr %ap_vnv_p, align 4
  %ap_vnv = sext i32 %ap_vnv32 to i64
  %ap_pvals_sz = shl i64 %ap_vnv, 3
  %ap_pvals = call ptr @arena_alloc(ptr %scratch_arena, i64 %ap_pvals_sz)
  %ap_pst = call ptr @arena_alloc(ptr %scratch_arena, i64 32)
  %ap_pst_vp = getelementptr inbounds %State, ptr %ap_pst, i32 0, i32 0
  store ptr %ap_pvals, ptr %ap_pst_vp, align 8
  %ap_pst_np = getelementptr inbounds %State, ptr %ap_pst, i32 0, i32 1
  store i32 %ap_vnv32, ptr %ap_pst_np, align 4
  br label %ap_sym_vl
ap_sym_vl:
  %ap_vi = phi i64 [ 0, %ap_sym_s ], [ %nap_vi, %ap_sym_vs ]
  %ap_vd = icmp sge i64 %ap_vi, %ap_vnv
  br i1 %ap_vd, label %ap_sym_chk, label %ap_sym_vs
ap_sym_vs:
  %ap_svp = getelementptr inbounds ptr, ptr %ap_vvals, i64 %ap_vi
  %ap_sv = load ptr, ptr %ap_svp, align 8
  %ap_pv = call ptr @val_permute(ptr %scratch_arena, ptr %ap_sv, ptr %ap_pf)
  %ap_dvp = getelementptr inbounds ptr, ptr %ap_pvals, i64 %ap_vi
  store ptr %ap_pv, ptr %ap_dvp, align 8
  %nap_vi = add i64 %ap_vi, 1
  br label %ap_sym_vl
ap_sym_chk:
  %ap_prc = call i32 @checker_check_action_props(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %ap_ust, ptr %ap_pst, ptr %ap_vsym)
  %ap_pok = icmp eq i32 %ap_prc, 0
  br i1 %ap_pok, label %ap_edge_next, label %ap_sym_n
ap_sym_n:
  %nap_pi = add i64 %ap_pi, 1
  br label %ap_sym_l
ap_chk_inv:
  %ap_is2 = icmp eq i32 %ap_rc, 2
  br i1 %ap_is2, label %ap_viol_12, label %ap_edge_next
ap_edge_next:
  %napei = add i64 %apei, 1
  br label %ap_edge_loop
ap_viol_13:
  %ap_sym13 = load i32, ptr %ap_vsym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %ap_sym13)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_print_stats(i64 %gpu_gen, i64 %fin_dist, i64 0, i64 %gpu_depth)
  call void @buf_free(ptr %edge_u_buf)
  call void @buf_free(ptr %edge_v_buf)
  call void @buf_free(ptr %states_buf)
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 13
ap_viol_12:
  %ap_sym12 = load i32, ptr %ap_vsym, align 4
  call void @checker_tool_start(i64 2110, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %ap_sym12)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @checker_tool_end(i64 2110)
  call void @checker_print_stats(i64 %gpu_gen, i64 %fin_dist, i64 0, i64 %gpu_depth)
  call void @buf_free(ptr %edge_u_buf)
  call void @buf_free(ptr %edge_v_buf)
  call void @buf_free(ptr %states_buf)
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 12
ap_edge_done:
  call void @arena_reset(ptr %scratch_arena)
  %live_rc = call i32 @checker_check_liveness(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr null, ptr %sb_fin, i64 %fin_dist, ptr %eu_fin, ptr %ev_fin, i64 %num_edges, ptr %edge_u_buf, ptr %edge_v_buf)
  %is_ok = icmp eq i32 %live_rc, 0
  br i1 %is_ok, label %live_ok, label %live_fail

live_ok:
  call void @checker_tool_start(i64 2193, i64 0)
  call void @io_write_cstr(i32 1, ptr @.str_completed)
  call void @checker_tool_end(i64 2193)
  call void @checker_print_stats(i64 %gpu_gen, i64 %fin_dist, i64 0, i64 %gpu_depth)
  call void @checker_tool_start(i64 2186, i64 0)
  call void @checker_print_finished_time(i64 %t0_ms)
  call void @checker_tool_end(i64 2186)
  br label %done_all

live_fail:
  call void @checker_print_stats(i64 %gpu_gen, i64 %fin_dist, i64 0, i64 %gpu_depth)
  br label %done_all

done_all:
  call void @buf_free(ptr %edge_u_buf)
  call void @buf_free(ptr %edge_v_buf)
  call void @buf_free(ptr %states_buf)
  call void @arena_destroy(ptr %scratch_arena)
  call void @io_flush_all()
  ret i32 %live_rc

cleanup_dec_75:
  %b2i_cl = load ptr, ptr %b2i_p, align 8
  %has_b2i_cl = icmp ne ptr %b2i_cl, null
  br i1 %has_b2i_cl, label %unmap_b2i_cl, label %cleanup_all_75
unmap_b2i_cl:
  call i32 @sys_munmap(ptr %b2i_cl, i64 %b2i_bytes)
  br label %cleanup_all_75
cleanup_all_75:
  call void @fpidx_free(ptr %fpidx_map)
  call void @buf_free(ptr %edge_u_buf)
  call void @buf_free(ptr %edge_v_buf)
  call void @buf_free(ptr %states_buf)
  br label %cleanup_75
cleanup_75:
  %eb_cl = load ptr, ptr %ebuf_p, align 8
  %eb_cl_sz = load i64, ptr %ebytes_p, align 8
  %has_eb_cl = icmp ne ptr %eb_cl, null
  br i1 %has_eb_cl, label %unmap_eb_cl, label %cleanup_75_vis
unmap_eb_cl:
  call i32 @sys_munmap(ptr %eb_cl, i64 %eb_cl_sz)
  br label %cleanup_75_vis
cleanup_75_vis:
  call i32 @sys_munmap(ptr %vis_buf, i64 %vis_bytes)
  call void @arena_destroy(ptr %scratch_arena)
  ret i32 75
}

; =============================================================================
; Packed-State GPU MLIR Fallback Wrapper (@checker_aot_gpu_emit_mlir)
; =============================================================================
; Called from main.ll when --gpu or --emit-mlir is requested and the flat-slot
; gpu_mlir.ll emitter returns ineligible. Resolves Init/Next/SYMMETRY and emits
; portable packed-state MLIR via @aot_gpu_emit_mlir (safety-only specs).
; =============================================================================
define i32 @checker_aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %out_path) {
entry:
  ; Only safety-only specs (no PROPERTY / CONSTRAINT / ACTION_CONSTRAINT / VIEW)
  %p_nprops = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %nprops = load i64, ptr %p_nprops, align 8
  %has_p = icmp sgt i64 %nprops, 0
  br i1 %has_p, label %ret_fail, label %chk_con

chk_con:
  %p_ncon = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 11
  %ncon = load i64, ptr %p_ncon, align 8
  %has_con = icmp sgt i64 %ncon, 0
  br i1 %has_con, label %ret_fail, label %chk_ext

chk_ext:
  %ac_sym = call i32 @cfg_get_action_constraint(ptr %cfg)
  %vw_sym = call i32 @cfg_get_view(ptr %cfg)
  %al_sym = call i32 @cfg_get_alias(ptr %cfg)
  %po_sym = call i32 @cfg_get_postcondition(ptr %cfg)
  %has_ac = icmp ne i32 %ac_sym, 0
  %has_vw = icmp ne i32 %vw_sym, 0
  %has_al = icmp ne i32 %al_sym, 0
  %has_po = icmp ne i32 %po_sym, 0
  %has_ex0 = or i1 %has_ac, %has_vw
  %has_ex1 = or i1 %has_al, %has_po
  %has_ex = or i1 %has_ex0, %has_ex1
  br i1 %has_ex, label %ret_fail, label %resolve_spec

resolve_spec:
  call void @module_op_cache_enable()
  %init_p = alloca ptr, align 8
  %next_p = alloca ptr, align 8
  store ptr null, ptr %init_p, align 8
  store ptr null, ptr %next_p, align 8
  %p_spec = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %spec_sym = load i32, ptr %p_spec, align 4
  %has_spec = icmp ne i32 %spec_sym, 0
  br i1 %has_spec, label %do_spec, label %do_in

do_spec:
  %src = call i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %init_p, ptr %next_p)
  %sok = icmp eq i32 %src, 0
  br i1 %sok, label %eval_in, label %ret_fail

do_in:
  %p_isym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 0
  %p_nsym = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %nsym = load i32, ptr %p_nsym, align 4
  %iok = icmp ne i32 %isym, 0
  %nok = icmp ne i32 %nsym, 0
  %inok = and i1 %iok, %nok
  br i1 %inok, label %lk_in, label %ret_fail

lk_in:
  %iop = call ptr @module_find_op(ptr %mod, i32 %isym)
  %nop = call ptr @module_find_op(ptr %mod, i32 %nsym)
  %iok2 = icmp ne ptr %iop, null
  %nok2 = icmp ne ptr %nop, null
  %inok2 = and i1 %iok2, %nok2
  br i1 %inok2, label %set_in, label %ret_fail

set_in:
  %ibp = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %nbp = getelementptr inbounds %AstNode, ptr %nop, i32 0, i32 5
  %ib = load ptr, ptr %ibp, align 8
  %nb = load ptr, ptr %nbp, align 8
  store ptr %ib, ptr %init_p, align 8
  store ptr %nb, ptr %next_p, align 8
  br label %eval_in

eval_in:
  %init_node = load ptr, ptr %init_p, align 8
  %next_node = load ptr, ptr %next_p, align 8
  %nn_ok = icmp ne ptr %next_node, null
  br i1 %nn_ok, label %do_eval_init, label %ret_fail

do_eval_init:
  %scratch_ar = alloca %Arena, align 8
  call i32 @arena_init(ptr %scratch_ar, i64 16777216)
  %init_list = alloca %StateList, align 8
  call ptr @rt_memset(ptr %init_list, i8 0, i64 24)
  %erc = call i32 @eval_init(ptr %scratch_ar, ptr %mod, ptr %init_node, ptr %init_list)
  %eok = icmp eq i32 %erc, 0
  br i1 %eok, label %do_sym, label %fail_ar

do_sym:
  %sym_buf = alloca %Buf, align 8
  call ptr @rt_memset(ptr %sym_buf, i8 0, i64 24)
  %np_raw = call i64 @checker_build_sym_group(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %sym_buf)
  %triv = icmp sle i64 %np_raw, 1
  %num_perms = select i1 %triv, i64 0, i64 %np_raw
  %sb0 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 0
  %perms_arr = load ptr, ptr %sb0, align 8

  %p_cdl = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %cdl = load i32, ptr %p_cdl, align 4
  %p_md = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %md = load i64, ptr %p_md, align 8

  %rc = call i32 @aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %init_list, ptr %next_node, ptr %perms_arr, i64 %num_perms, i32 %cdl, i64 %md, ptr %out_path)
  call void @buf_free(ptr %sym_buf)
  call void @arena_destroy(ptr %scratch_ar)
  ret i32 %rc

fail_ar:
  call void @arena_destroy(ptr %scratch_ar)
  br label %ret_fail

ret_fail:
  ret i32 -1
}

; =============================================================================
; General LTL Tableau + Product-Graph Generalized Buchi Automaton Checker
; =============================================================================
; Allocates a %LtlNode in nodes[0..63]; returns node index or -1 on overflow.
define internal i32 @checker_ltl_add_node(ptr %nodes, ptr %num_p, i32 %kind, i32 %idx, i32 %c0, i32 %c1, ptr %ast) {
entry:
  %n = load i32, ptr %num_p, align 4
  ; Algebraic folding for AND(4), OR(5), BOX(6), DIA(7)
  %is_and = icmp eq i32 %kind, 4
  br i1 %is_and, label %fold_and, label %chk_or
fold_and:
  %a_same = icmp eq i32 %c0, %c1
  br i1 %a_same, label %ret_c0, label %fa_k
fa_k:
  %ac0_64 = sext i32 %c0 to i64
  %ac1_64 = sext i32 %c1 to i64
  %ap0 = getelementptr inbounds %LtlNode, ptr %nodes, i64 %ac0_64
  %ap1 = getelementptr inbounds %LtlNode, ptr %nodes, i64 %ac1_64
  %ak0 = load i32, ptr %ap0, align 4
  %ak1 = load i32, ptr %ap1, align 4
  %a0f = icmp eq i32 %ak0, 1
  %a1f = icmp eq i32 %ak1, 1
  %af = or i1 %a0f, %a1f
  br i1 %af, label %ret_false, label %fa_t
fa_t:
  %a0t = icmp eq i32 %ak0, 0
  br i1 %a0t, label %ret_c1, label %fa_t1
fa_t1:
  %a1t = icmp eq i32 %ak1, 0
  br i1 %a1t, label %ret_c0, label %dedup

chk_or:
  %is_or = icmp eq i32 %kind, 5
  br i1 %is_or, label %fold_or, label %chk_box
fold_or:
  %o_same = icmp eq i32 %c0, %c1
  br i1 %o_same, label %ret_c0, label %fo_k
fo_k:
  %oc0_64 = sext i32 %c0 to i64
  %oc1_64 = sext i32 %c1 to i64
  %op0 = getelementptr inbounds %LtlNode, ptr %nodes, i64 %oc0_64
  %op1 = getelementptr inbounds %LtlNode, ptr %nodes, i64 %oc1_64
  %ok0 = load i32, ptr %op0, align 4
  %ok1 = load i32, ptr %op1, align 4
  %o0t = icmp eq i32 %ok0, 0
  %o1t = icmp eq i32 %ok1, 0
  %ot = or i1 %o0t, %o1t
  br i1 %ot, label %ret_true, label %fo_f
fo_f:
  %o0f = icmp eq i32 %ok0, 1
  br i1 %o0f, label %ret_c1, label %fo_f1
fo_f1:
  %o1f = icmp eq i32 %ok1, 1
  br i1 %o1f, label %ret_c0, label %dedup

chk_box:
  %is_box = icmp eq i32 %kind, 6
  %is_dia = icmp eq i32 %kind, 7
  %is_bd = or i1 %is_box, %is_dia
  br i1 %is_bd, label %fold_bd, label %dedup
fold_bd:
  %bc0_64 = sext i32 %c0 to i64
  %bp0 = getelementptr inbounds %LtlNode, ptr %nodes, i64 %bc0_64
  %bk0 = load i32, ptr %bp0, align 4
  %b_tf = icmp sle i32 %bk0, 1
  %b_idem = icmp eq i32 %bk0, %kind
  %b_collapse = or i1 %b_tf, %b_idem
  br i1 %b_collapse, label %ret_c0, label %dedup

ret_c0:
  ret i32 %c0
ret_c1:
  ret i32 %c1
ret_true:
  %rt_n = call i32 @checker_ltl_add_node(ptr %nodes, ptr %num_p, i32 0, i32 0, i32 -1, i32 -1, ptr null)
  ret i32 %rt_n
ret_false:
  %rf_n = call i32 @checker_ltl_add_node(ptr %nodes, ptr %num_p, i32 1, i32 0, i32 -1, i32 -1, ptr null)
  ret i32 %rf_n

dedup:
  br label %dd_loop
dd_loop:
  %di = phi i32 [ 0, %dedup ], [ %di1, %dd_next ]
  %dd_done = icmp sge i32 %di, %n
  br i1 %dd_done, label %chk_full, label %dd_body
dd_body:
  %di64 = sext i32 %di to i64
  %dp = getelementptr inbounds %LtlNode, ptr %nodes, i64 %di64
  %dk = load i32, ptr %dp, align 4
  %dp1 = getelementptr inbounds %LtlNode, ptr %dp, i32 0, i32 1
  %didx = load i32, ptr %dp1, align 4
  %dp2 = getelementptr inbounds %LtlNode, ptr %dp, i32 0, i32 2
  %dc0 = load i32, ptr %dp2, align 4
  %dp3 = getelementptr inbounds %LtlNode, ptr %dp, i32 0, i32 3
  %dc1 = load i32, ptr %dp3, align 4
  %dp4 = getelementptr inbounds %LtlNode, ptr %dp, i32 0, i32 4
  %dast = load ptr, ptr %dp4, align 8
  %ek = icmp eq i32 %dk, %kind
  %ec0 = icmp eq i32 %dc0, %c0
  %ec1 = icmp eq i32 %dc1, %c1
  %east = icmp eq ptr %dast, %ast
  %is_d7 = icmp eq i32 %kind, 7
  %eidx = icmp eq i32 %didx, %idx
  %idx_ok = or i1 %is_d7, %eidx
  %m1 = and i1 %ek, %idx_ok
  %m2 = and i1 %ec0, %ec1
  %m3 = and i1 %m1, %m2
  %m4 = and i1 %m3, %east
  br i1 %m4, label %dd_hit, label %dd_next
dd_hit:
  ret i32 %di
dd_next:
  %di1 = add i32 %di, 1
  br label %dd_loop

chk_full:
  %full = icmp sge i32 %n, 64
  br i1 %full, label %ovf, label %ok
ok:
  %n1 = add i32 %n, 1
  store i32 %n1, ptr %num_p, align 4
  %n64 = sext i32 %n to i64
  %p = getelementptr inbounds %LtlNode, ptr %nodes, i64 %n64
  %p0 = getelementptr inbounds %LtlNode, ptr %p, i32 0, i32 0
  %p1 = getelementptr inbounds %LtlNode, ptr %p, i32 0, i32 1
  %p2 = getelementptr inbounds %LtlNode, ptr %p, i32 0, i32 2
  %p3 = getelementptr inbounds %LtlNode, ptr %p, i32 0, i32 3
  %p4 = getelementptr inbounds %LtlNode, ptr %p, i32 0, i32 4
  store i32 %kind, ptr %p0, align 4
  store i32 %idx, ptr %p1, align 4
  store i32 %c0, ptr %p2, align 4
  store i32 %c1, ptr %p3, align 4
  store ptr %ast, ptr %p4, align 8
  ret i32 %n
ovf:
  ret i32 -1
}

; Interns a state/action predicate AST into atoms[0..63]; returns atom index or -1.
define internal i32 @checker_ltl_intern_atom(ptr %mod, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %ast) {
entry:
  %na = load i32, ptr %na_p, align 4
  br label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %done = icmp sge i32 %i, %na
  br i1 %done, label %add, label %body
body:
  %i64 = sext i32 %i to i64
  %ap = getelementptr inbounds ptr, ptr %atoms, i64 %i64
  %av = load ptr, ptr %ap, align 8
  %eq = icmp eq ptr %av, %ast
  br i1 %eq, label %found, label %next
found:
  ret i32 %i
next:
  %i1 = add i32 %i, 1
  br label %loop
add:
  %full = icmp sge i32 %na, 64
  br i1 %full, label %ovf, label %do_add
do_add:
  %na64 = sext i32 %na to i64
  %nap = getelementptr inbounds ptr, ptr %atoms, i64 %na64
  store ptr %ast, ptr %nap, align 8
  %hp = call i1 @checker_has_prime(ptr %mod, ptr %ast, i32 0)
  %k0 = load i32, ptr %ast, align 4
  %is_st = icmp eq i32 %k0, 45
  %is_a = or i1 %hp, %is_st
  %a8 = zext i1 %is_a to i8
  %aap = getelementptr inbounds i8, ptr %atom_act, i64 %na64
  store i8 %a8, ptr %aap, align 1
  %na1 = add i32 %na, 1
  store i32 %na1, ptr %na_p, align 4
  ret i32 %na
ovf:
  ret i32 -1
}

; Compiles AST to LTL NNF (%LtlNode graph). Returns node index, -1 (eval err), or -2 (unsupported).
define internal i32 @checker_ltl_compile(
    ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p,
    ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p,
    ptr %ast, i1 %neg, i32 %depth) {
entry:
  %isn = icmp eq ptr %ast, null
  %tood = icmp sgt i32 %depth, 28
  %bad = or i1 %isn, %tood
  br i1 %bad, label %ret_unsup, label %chk

chk:
  %d1 = add i32 %depth, 1
  %k = load i32, ptr %ast, align 4
  %op_p = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 1
  %o = load i32, ptr %op_p, align 4
  %c0_p = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 5
  %c1_p = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 6
  %c2_p = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 7
  %c0 = load ptr, ptr %c0_p, align 8
  %c1 = load ptr, ptr %c1_p, align 8
  %c2 = load ptr, ptr %c2_p, align 8

  ; Literal BOOL (k=2)
  %is_b2 = icmp eq i32 %k, 2
  br i1 %is_b2, label %do_bool, label %chk_not

do_bool:
  %iv_p = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 4
  %iv = load i64, ptr %iv_p, align 8
  %bv = icmp ne i64 %iv, 0
  %ebv = xor i1 %bv, %neg
  %bk = select i1 %ebv, i32 0, i32 1
  %rb = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 %bk, i32 0, i32 -1, i32 -1, ptr null)
  %rb_bad = icmp slt i32 %rb, 0
  %rb_r = select i1 %rb_bad, i32 -2, i32 %rb
  ret i32 %rb_r

chk_not:
  %is_u10 = icmp eq i32 %k, 10
  %is_not = icmp eq i32 %o, 1
  %do_n = and i1 %is_u10, %is_not
  br i1 %do_n, label %do_not, label %chk_temp

do_not:
  %nneg = xor i1 %neg, true
  %rn = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c0, i1 %nneg, i32 %d1)
  ret i32 %rn

chk_temp:
  %is_t46 = icmp eq i32 %k, 46
  br i1 %is_t46, label %do_temp, label %chk_bin

do_temp:
  %is_box = icmp eq i32 %o, 8
  %is_dia = icmp eq i32 %o, 9
  %is_bd = or i1 %is_box, %is_dia
  br i1 %is_bd, label %do_bd, label %ret_unsup

do_bd:
  %tc = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c0, i1 %neg, i32 %d1)
  %tc_bad = icmp slt i32 %tc, 0
  br i1 %tc_bad, label %ret_tc_err, label %do_bd_mk

ret_tc_err:
  ret i32 %tc

do_bd_mk:
  %eff_box = xor i1 %is_box, %neg
  br i1 %eff_box, label %mk_box, label %mk_dia

mk_box:
  %rbox = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 6, i32 0, i32 %tc, i32 -1, ptr null)
  %rbox_b = icmp slt i32 %rbox, 0
  %rbox_r = select i1 %rbox_b, i32 -2, i32 %rbox
  ret i32 %rbox_r

mk_dia:
  %nd = load i32, ptr %nd_p, align 4
  %nd_full = icmp sge i32 %nd, 64
  br i1 %nd_full, label %ret_unsup, label %mk_dia_go

mk_dia_go:
  %rdia = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 7, i32 %nd, i32 %tc, i32 -1, ptr null)
  %rdia_b = icmp slt i32 %rdia, 0
  br i1 %rdia_b, label %ret_unsup, label %mk_dia_save

mk_dia_save:
  %nd64 = sext i32 %nd to i64
  %dnp = getelementptr inbounds i32, ptr %dia_nodes, i64 %nd64
  store i32 %rdia, ptr %dnp, align 4
  %nd1 = add i32 %nd, 1
  store i32 %nd1, ptr %nd_p, align 4
  ret i32 %rdia

chk_bin:
  %is_b11 = icmp eq i32 %k, 11
  br i1 %is_b11, label %do_bin, label %chk_if

do_bin:
  %is_and = icmp eq i32 %o, 1
  %is_or = icmp eq i32 %o, 2
  %is_imp = icmp eq i32 %o, 3
  %is_lt = icmp eq i32 %o, 28
  %any_b = or i1 %is_and, %is_or
  %any_b2 = or i1 %any_b, %is_imp
  %any_b3 = or i1 %any_b2, %is_lt
  br i1 %any_b3, label %bin_dispatch, label %chk_atom_leaf

bin_dispatch:
  br i1 %is_lt, label %bin_lt, label %bin_aoi

bin_lt:
  ; A ~> B == [](~A \/ <>B); ~(A ~> B) == <>([]~B /\ A)
  ; Compile RHS B first so B's atoms are evaluated before dead A atoms.
  %lt_b = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c1, i1 %neg, i32 %d1)
  %lt_bb = icmp slt i32 %lt_b, 0
  br i1 %lt_bb, label %ret_lt_b, label %bin_lt_a
ret_lt_b:
  ret i32 %lt_b
bin_lt_a:
  %lt_na = xor i1 %neg, true
  %lt_a = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c0, i1 %lt_na, i32 %d1)
  %lt_ab = icmp slt i32 %lt_a, 0
  br i1 %lt_ab, label %ret_lt_a, label %bin_lt_build
ret_lt_a:
  ret i32 %lt_a
bin_lt_build:
  br i1 %neg, label %bin_lt_neg, label %bin_lt_pos

bin_lt_pos:
  %ndp = load i32, ptr %nd_p, align 4
  %ndp_f = icmp sge i32 %ndp, 64
  br i1 %ndp_f, label %ret_unsup, label %bin_lt_pos2
bin_lt_pos2:
  %lt_db = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 7, i32 %ndp, i32 %lt_b, i32 -1, ptr null)
  %lt_db_e = icmp slt i32 %lt_db, 0
  br i1 %lt_db_e, label %ret_unsup, label %bin_lt_pos3
bin_lt_pos3:
  %ndp64 = sext i32 %ndp to i64
  %dnpp = getelementptr inbounds i32, ptr %dia_nodes, i64 %ndp64
  store i32 %lt_db, ptr %dnpp, align 4
  %ndp1 = add i32 %ndp, 1
  store i32 %ndp1, ptr %nd_p, align 4
  %lt_or = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 5, i32 0, i32 %lt_a, i32 %lt_db, ptr null)
  %lt_bx = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 6, i32 0, i32 %lt_or, i32 -1, ptr null)
  %lt_bx_b = icmp slt i32 %lt_bx, 0
  %lt_bx_r = select i1 %lt_bx_b, i32 -2, i32 %lt_bx
  ret i32 %lt_bx_r

bin_lt_neg:
  %ndn = load i32, ptr %nd_p, align 4
  %ndn_f = icmp sge i32 %ndn, 64
  br i1 %ndn_f, label %ret_unsup, label %bin_lt_neg2
bin_lt_neg2:
  %lt_bbx = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 6, i32 0, i32 %lt_b, i32 -1, ptr null)
  %lt_an = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 4, i32 0, i32 %lt_bbx, i32 %lt_a, ptr null)
  %lt_an_e = icmp slt i32 %lt_an, 0
  br i1 %lt_an_e, label %ret_unsup, label %bin_lt_neg3
bin_lt_neg3:
  %lt_di = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 7, i32 %ndn, i32 %lt_an, i32 -1, ptr null)
  %lt_di_e = icmp slt i32 %lt_di, 0
  br i1 %lt_di_e, label %ret_unsup, label %bin_lt_neg4
bin_lt_neg4:
  %ndn64 = sext i32 %ndn to i64
  %dnpn = getelementptr inbounds i32, ptr %dia_nodes, i64 %ndn64
  store i32 %lt_di, ptr %dnpn, align 4
  %ndn1 = add i32 %ndn, 1
  store i32 %ndn1, ptr %nd_p, align 4
  ret i32 %lt_di

bin_aoi:
  %neg_l = xor i1 %neg, %is_imp
  %la = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c0, i1 %neg_l, i32 %d1)
  %la_b = icmp slt i32 %la, 0
  br i1 %la_b, label %ret_la, label %bin_aoi_r
ret_la:
  ret i32 %la
bin_aoi_r:
  %ra = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c1, i1 %neg, i32 %d1)
  %ra_b = icmp slt i32 %ra, 0
  br i1 %ra_b, label %ret_ra, label %bin_aoi_mk
ret_ra:
  ret i32 %ra
bin_aoi_mk:
  %base_and = icmp eq i32 %o, 1
  %eff_and = xor i1 %base_and, %neg
  %bknd = select i1 %eff_and, i32 4, i32 5
  %rbo = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 %bknd, i32 0, i32 %la, i32 %ra, ptr null)
  %rbo_b = icmp slt i32 %rbo, 0
  %rbo_r = select i1 %rbo_b, i32 -2, i32 %rbo
  ret i32 %rbo_r

chk_if:
  %is_if = icmp eq i32 %k, 14
  br i1 %is_if, label %do_if, label %chk_let

do_if:
  %if_ht = call i1 @checker_has_temporal(ptr %mod, ptr %ast, i32 0)
  br i1 %if_ht, label %do_if_t, label %chk_atom_leaf

do_if_t:
  %if_cc = call i1 @checker_is_const_level(ptr %mod, ptr %c0, i32 0)
  br i1 %if_cc, label %do_if_const, label %do_if_sym

do_if_const:
  %if_env = alloca %Env, align 8
  call void @checker_init_env(ptr %if_env, ptr %mod, ptr null)
  %if_cv = call i32 @eval_bool(ptr %sc, ptr %if_env, ptr %c0)
  %if_cerr = icmp slt i32 %if_cv, 0
  br i1 %if_cerr, label %ret_eval_err, label %do_if_pick

do_if_pick:
  %if_ct = icmp ne i32 %if_cv, 0
  %if_br = select i1 %if_ct, ptr %c1, ptr %c2
  %rif = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %if_br, i1 %neg, i32 %d1)
  ret i32 %rif

do_if_sym:
  ; (c0 /\ c1) \/ (~c0 /\ c2) -> compile without assuming constant condition
  %if_c0p = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c0, i1 false, i32 %d1)
  %if_c0n = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c0, i1 true, i32 %d1)
  %if_t = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c1, i1 %neg, i32 %d1)
  %if_e = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c2, i1 %neg, i32 %d1)
  %if_ok0 = or i32 %if_c0p, %if_c0n
  %if_ok1 = or i32 %if_t, %if_e
  %if_ok = or i32 %if_ok0, %if_ok1
  %if_bad = icmp slt i32 %if_ok, 0
  br i1 %if_bad, label %ret_unsup, label %do_if_mk

do_if_mk:
  ; Mark c0 atom in @g_ltl_must_eval so dead IF conditions (e.g. x % x) still trap on eval error
  %c0_nd64 = sext i32 %if_c0p to i64
  %c0_ndp = getelementptr inbounds %LtlNode, ptr %nodes, i64 %c0_nd64
  %c0_ndk = load i32, ptr %c0_ndp, align 4
  %c0_isa = icmp eq i32 %c0_ndk, 2
  br i1 %c0_isa, label %do_if_mark, label %do_if_mk_emit
do_if_mark:
  %c0_idxp = getelementptr inbounds %LtlNode, ptr %c0_ndp, i32 0, i32 1
  %c0_idx = load i32, ptr %c0_idxp, align 4
  %c0_i64 = sext i32 %c0_idx to i64
  %c0_bit = shl i64 1, %c0_i64
  %me0 = load i64, ptr @g_ltl_must_eval, align 8
  %me1 = or i64 %me0, %c0_bit
  store i64 %me1, ptr @g_ltl_must_eval, align 8
  br label %do_if_mk_emit
do_if_mk_emit:
  %if_lk = select i1 %neg, i32 5, i32 4
  %if_rk = select i1 %neg, i32 4, i32 5
  %if_a1 = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 4, i32 0, i32 %if_c0p, i32 %if_t, ptr null)
  %if_a2 = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 4, i32 0, i32 %if_c0n, i32 %if_e, ptr null)
  %if_or = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 5, i32 0, i32 %if_a1, i32 %if_a2, ptr null)
  %if_or_b = icmp slt i32 %if_or, 0
  %if_or_r = select i1 %if_or_b, i32 -2, i32 %if_or
  ret i32 %if_or_r

chk_let:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %do_let, label %chk_quant

do_let:
  %p_ld = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 8
  %p_lc = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 9
  %ldefs = load ptr, ptr %p_ld, align 8
  %lcnt = load i64, ptr %p_lc, align 8
  %l_env = alloca %Env, align 8
  call void @checker_init_env(ptr %l_env, ptr %mod, ptr null)
  br label %let_lp

let_lp:
  %li = phi i64 [ 0, %do_let ], [ %li1, %let_next ]
  %lcur = phi ptr [ %c0, %do_let ], [ %lsub, %let_next ]
  %ldone = icmp sge i64 %li, %lcnt
  br i1 %ldone, label %let_done, label %let_body

let_body:
  %ldp = getelementptr inbounds ptr, ptr %ldefs, i64 %li
  %ld = load ptr, ptr %ldp, align 8
  %ldnp_p = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 9
  %ldnp = load i64, ptr %ldnp_p, align 8
  %ld0 = icmp eq i64 %ldnp, 0
  br i1 %ld0, label %let_sub0, label %let_skip

let_sub0:
  %ldb_p = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 5
  %ldb = load ptr, ptr %ldb_p, align 8
  %lds_p = getelementptr inbounds %AstNode, ptr %ld, i32 0, i32 1
  %lds = load i32, ptr %lds_p, align 4
  %ld_cc = call i1 @checker_is_const_level(ptr %mod, ptr %ldb, i32 0)
  br i1 %ld_cc, label %let_eval, label %let_sub_expr

let_eval:
  %ld_v = call ptr @eval_expr(ptr %sc, ptr %l_env, ptr %ldb)
  %ld_ok = icmp ne ptr %ld_v, null
  br i1 %ld_ok, label %let_do_sub, label %ret_eval_err

let_do_sub:
  %lsub_n = call ptr @checker_subst_ast(ptr %sc, ptr %lcur, i32 %lds, ptr %ld_v, i32 0)
  br label %let_next

let_sub_expr:
  %lsub_e = call ptr @checker_subst_ast_expr(ptr %sc, ptr %lcur, i32 %lds, ptr %ldb, i32 0)
  br label %let_next

let_skip:
  br label %let_next

let_next:
  %lsub = phi ptr [ %lsub_n, %let_do_sub ], [ %lsub_e, %let_sub_expr ], [ %lcur, %let_skip ]
  %li1 = add i64 %li, 1
  br label %let_lp

let_done:
  %rl = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %lcur, i1 %neg, i32 %d1)
  ret i32 %rl

chk_quant:
  %is_q = icmp eq i32 %k, 20
  br i1 %is_q, label %do_quant, label %chk_id_call

do_quant:
  %q_ht = call i1 @checker_has_temporal(ptr %mod, ptr %ast, i32 0)
  br i1 %q_ht, label %do_quant_t, label %chk_atom_leaf

do_quant_t:
  %q_fa = icmp eq i32 %o, 1
  %q_ex = icmp eq i32 %o, 2
  %q_ok1 = or i1 %q_fa, %q_ex
  %p_qc = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 9
  %qc = load i64, ptr %p_qc, align 8
  %q_c1 = icmp eq i64 %qc, 1
  %q_go = and i1 %q_ok1, %q_c1
  br i1 %q_go, label %do_quant_dom, label %ret_unsup

do_quant_dom:
  %p_qi = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 8
  %qi = load ptr, ptr %p_qi, align 8
  %qb0 = load ptr, ptr %qi, align 8
  %qb0_flp = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 3
  %qb0_fl = load i32, ptr %qb0_flp, align 4
  %qb0_vc_p = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 9
  %qb0_vc = load i64, ptr %qb0_vc_p, align 8
  %q_ntup = icmp eq i32 %qb0_fl, 0
  %q_1v = icmp sle i64 %qb0_vc, 1
  %q_bnd_ok = and i1 %q_ntup, %q_1v
  br i1 %q_bnd_ok, label %do_quant_eval, label %ret_unsup

do_quant_eval:
  %q_dp = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %q_dom = load ptr, ptr %q_dp, align 8
  %q_env = alloca %Env, align 8
  call void @checker_init_env(ptr %q_env, ptr %mod, ptr null)
  %q_dv = call ptr @eval_expr(ptr %sc, ptr %q_env, ptr %q_dom)
  %q_dn = icmp eq ptr %q_dv, null
  br i1 %q_dn, label %ret_eval_err, label %do_quant_arr

do_quant_arr:
  %q_lp = alloca i64, align 8
  %q_arr = call ptr @val_set_to_array(ptr %sc, ptr %q_dv, ptr %q_lp)
  %q_len = load i64, ptr %q_lp, align 8
  %q_inf = icmp slt i64 %q_len, 0
  %q_big = icmp sgt i64 %q_len, 16
  %q_bad = or i1 %q_inf, %q_big
  br i1 %q_bad, label %ret_unsup, label %do_quant_empty

do_quant_empty:
  %q_ez = icmp eq i64 %q_len, 0
  br i1 %q_ez, label %do_quant_ret_empty, label %do_quant_unroll

do_quant_ret_empty:
  %q_et = xor i1 %q_fa, %neg
  %q_ek = select i1 %q_et, i32 0, i32 1
  %rqe = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 %q_ek, i32 0, i32 -1, i32 -1, ptr null)
  %rqe_b = icmp slt i32 %rqe, 0
  %rqe_r = select i1 %rqe_b, i32 -2, i32 %rqe
  ret i32 %rqe_r

do_quant_unroll:
  %q_hi = icmp sgt i64 %qb0_vc, 0
  br i1 %q_hi, label %qu_s_it, label %qu_s_op
qu_s_it:
  %q_itp = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 8
  %q_it = load ptr, ptr %q_itp, align 8
  %q_s1 = load i32, ptr %q_it, align 4
  br label %qu_sym_ok
qu_s_op:
  %q_s2p = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 1
  %q_s2 = load i32, ptr %q_s2p, align 4
  br label %qu_sym_ok
qu_sym_ok:
  %q_sym = phi i32 [ %q_s1, %qu_s_it ], [ %q_s2, %qu_s_op ]
  %q_comb_k = select i1 %q_fa, i32 4, i32 5
  %q_comb_eff = xor i1 %q_fa, %neg
  %q_ck = select i1 %q_comb_eff, i32 4, i32 5
  br label %qu_loop

qu_loop:
  %qui = phi i64 [ 0, %qu_sym_ok ], [ %qui1, %qu_next ]
  %qacc = phi i32 [ -1, %qu_sym_ok ], [ %qacc1, %qu_next ]
  %qu_done = icmp sge i64 %qui, %q_len
  br i1 %qu_done, label %qu_fin, label %qu_body

qu_body:
  %qup = getelementptr inbounds ptr, ptr %q_arr, i64 %qui
  %quv = load ptr, ptr %qup, align 8
  %qu_sub = call ptr @checker_subst_ast(ptr %sc, ptr %c0, i32 %q_sym, ptr %quv, i32 0)
  %qu_c = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %qu_sub, i1 %neg, i32 %d1)
  %qu_cb = icmp slt i32 %qu_c, 0
  br i1 %qu_cb, label %ret_qu_err, label %qu_join

ret_qu_err:
  ret i32 %qu_c

qu_join:
  %qu_first = icmp slt i32 %qacc, 0
  br i1 %qu_first, label %qu_first_n, label %qu_pair

qu_first_n:
  br label %qu_next

qu_pair:
  %qp_n = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 %q_ck, i32 0, i32 %qacc, i32 %qu_c, ptr null)
  %qp_nb = icmp slt i32 %qp_n, 0
  br i1 %qp_nb, label %ret_unsup, label %qu_next

qu_next:
  %qacc1 = phi i32 [ %qu_c, %qu_first_n ], [ %qp_n, %qu_pair ]
  %qui1 = add i64 %qui, 1
  br label %qu_loop

qu_fin:
  ret i32 %qacc

chk_id_call:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %chk_call

do_id:
  %id_op = call ptr @module_find_op(ptr %mod, i32 %o)
  %id_ok = icmp ne ptr %id_op, null
  br i1 %id_ok, label %do_id2, label %chk_atom_leaf

do_id2:
  %id_np_p = getelementptr inbounds %AstNode, ptr %id_op, i32 0, i32 9
  %id_np = load i64, ptr %id_np_p, align 8
  %id_z = icmp eq i64 %id_np, 0
  %id_bp = getelementptr inbounds %AstNode, ptr %id_op, i32 0, i32 5
  %id_b = load ptr, ptr %id_bp, align 8
  %id_bok = icmp ne ptr %id_b, null
  %id_go = and i1 %id_z, %id_bok
  br i1 %id_go, label %do_id4, label %chk_atom_leaf

do_id4:
  %rid = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %id_b, i1 %neg, i32 %d1)
  ret i32 %rid

chk_call:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %do_call, label %chk_atom_leaf

do_call:
  %cop = call ptr @module_find_op(ptr %mod, i32 %o)
  %cop_ok = icmp ne ptr %cop, null
  br i1 %cop_ok, label %do_call2, label %chk_atom_leaf

do_call2:
  %cb_p = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cb = load ptr, ptr %cb_p, align 8
  %cb_ok = icmp ne ptr %cb, null
  br i1 %cb_ok, label %do_call3, label %chk_atom_leaf

do_call3:
  %c_ht = call i1 @checker_has_temporal(ptr %mod, ptr %cb, i32 0)
  br i1 %c_ht, label %do_call4, label %chk_atom_leaf

do_call4:
  %c_sub = call ptr @checker_subst_ast_call(ptr %sc, ptr %ast, i32 %o, ptr %cop, i32 0)
  %c_ok = icmp ne ptr %c_sub, null
  br i1 %c_ok, label %do_call5, label %ret_unsup

do_call5:
  %rc = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %c_sub, i1 %neg, i32 %d1)
  ret i32 %rc

chk_atom_leaf:
  %a_ht = call i1 @checker_has_temporal(ptr %mod, ptr %ast, i32 0)
  br i1 %a_ht, label %ret_unsup, label %do_atom

do_atom:
  %aidx = call i32 @checker_ltl_intern_atom(ptr %mod, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %ast)
  %a_bad = icmp slt i32 %aidx, 0
  br i1 %a_bad, label %ret_unsup, label %do_atom_mk

do_atom_mk:
  %ak = select i1 %neg, i32 3, i32 2
  %ra2 = call i32 @checker_ltl_add_node(ptr %nodes, ptr %nn_p, i32 %ak, i32 %aidx, i32 -1, i32 -1, ptr null)
  %ra2_b = icmp slt i32 %ra2, 0
  %ra2_r = select i1 %ra2_b, i32 -2, i32 %ra2
  ret i32 %ra2_r

ret_eval_err:
  ret i32 -1

ret_unsup:
  ret i32 -2
}

; Expands LTL obligation set %todo_mask into %TabNode states; appends new ones into tabs[0..255]
; and pushes their indices onto %out_buf (i32 array) via %out_cnt_p. Returns 0 on ok, -2 on overflow.
define internal i32 @checker_ltl_expand(
    ptr %nodes, ptr %dia_nodes, i32 %num_dias,
    i64 %todo_mask, i64 %now_pos, i64 %now_neg, i64 %next_mask, i64 %sat_mask,
    ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %depth) {
entry:
  %tood = icmp sgt i32 %depth, 64
  br i1 %tood, label %ret_ovf, label %chk_done

chk_done:
  %done = icmp eq i64 %todo_mask, 0
  br i1 %done, label %leaf, label %step

leaf:
  ; If pos & neg conflict, prune
  %conf = and i64 %now_pos, %now_neg
  %is_conf = icmp ne i64 %conf, 0
  br i1 %is_conf, label %ret_ok, label %leaf_sat

leaf_sat:
  ; Any DIA d NOT deferred in next_mask satisfies acceptance condition d
  br label %ls_loop

ls_loop:
  %di = phi i32 [ 0, %leaf_sat ], [ %di1, %ls_next ]
  %sm = phi i64 [ %sat_mask, %leaf_sat ], [ %sm1, %ls_next ]
  %ldone = icmp sge i32 %di, %num_dias
  br i1 %ldone, label %leaf_dedup, label %ls_body

ls_body:
  %di64 = sext i32 %di to i64
  %dnp = getelementptr inbounds i32, ptr %dia_nodes, i64 %di64
  %dn = load i32, ptr %dnp, align 4
  %dn64 = sext i32 %dn to i64
  %dbit = shl i64 1, %dn64
  %is_def = and i64 %next_mask, %dbit
  %not_def = icmp eq i64 %is_def, 0
  %sbit = shl i64 1, %di64
  %sm_set = or i64 %sm, %sbit
  %sm1 = select i1 %not_def, i64 %sm_set, i64 %sm
  br label %ls_next

ls_next:
  %di1 = add i32 %di, 1
  br label %ls_loop

leaf_dedup:
  %nt = load i32, ptr %ntab_p, align 4
  br label %dd_loop

dd_loop:
  %ti = phi i32 [ 0, %leaf_dedup ], [ %ti1, %dd_next ]
  %dd_done = icmp sge i32 %ti, %nt
  br i1 %dd_done, label %dd_add, label %dd_body

dd_body:
  %ti64 = sext i32 %ti to i64
  %tp = getelementptr inbounds %TabNode, ptr %tabs, i64 %ti64
  %t0 = load i64, ptr %tp, align 8
  %tp1 = getelementptr inbounds %TabNode, ptr %tp, i32 0, i32 1
  %t1 = load i64, ptr %tp1, align 8
  %tp2 = getelementptr inbounds %TabNode, ptr %tp, i32 0, i32 2
  %t2 = load i64, ptr %tp2, align 8
  %tp3 = getelementptr inbounds %TabNode, ptr %tp, i32 0, i32 3
  %t3 = load i64, ptr %tp3, align 8
  %e0 = icmp eq i64 %t0, %now_pos
  %e1 = icmp eq i64 %t1, %now_neg
  %e2 = icmp eq i64 %t2, %next_mask
  %e3 = icmp eq i64 %t3, %sm
  %e01 = and i1 %e0, %e1
  %e23 = and i1 %e2, %e3
  %all_eq = and i1 %e01, %e23
  br i1 %all_eq, label %dd_hit, label %dd_next

dd_hit:
  br label %push_out

dd_next:
  %ti1 = add i32 %ti, 1
  br label %dd_loop

dd_add:
  %t_full = icmp sge i32 %nt, 1024
  br i1 %t_full, label %ret_ovf, label %dd_ins

dd_ins:
  %nt64 = sext i32 %nt to i64
  %np = getelementptr inbounds %TabNode, ptr %tabs, i64 %nt64
  %np1 = getelementptr inbounds %TabNode, ptr %np, i32 0, i32 1
  %np2 = getelementptr inbounds %TabNode, ptr %np, i32 0, i32 2
  %np3 = getelementptr inbounds %TabNode, ptr %np, i32 0, i32 3
  store i64 %now_pos, ptr %np, align 8
  store i64 %now_neg, ptr %np1, align 8
  store i64 %next_mask, ptr %np2, align 8
  store i64 %sm, ptr %np3, align 8
  %nt1 = add i32 %nt, 1
  store i32 %nt1, ptr %ntab_p, align 4
  br label %push_out

push_out:
  %qidx = phi i32 [ %ti, %dd_hit ], [ %nt, %dd_ins ]
  %oc = load i32, ptr %out_cnt_p, align 4
  ; Avoid duplicate push in out_arr
  br label %po_chk

po_chk:
  %pi = phi i32 [ 0, %push_out ], [ %pi1, %po_next ]
  %po_done = icmp sge i32 %pi, %oc
  br i1 %po_done, label %po_ins, label %po_b

po_b:
  %pi64 = sext i32 %pi to i64
  %op = getelementptr inbounds i32, ptr %out_arr, i64 %pi64
  %ov = load i32, ptr %op, align 4
  %peq = icmp eq i32 %ov, %qidx
  br i1 %peq, label %ret_ok, label %po_next

po_next:
  %pi1 = add i32 %pi, 1
  br label %po_chk

po_ins:
  %oc64 = sext i32 %oc to i64
  %oip = getelementptr inbounds i32, ptr %out_arr, i64 %oc64
  store i32 %qidx, ptr %oip, align 4
  %oc1 = add i32 %oc, 1
  store i32 %oc1, ptr %out_cnt_p, align 4
  br label %ret_ok

step:
  %tz64 = call i64 @llvm.cttz.i64(i64 %todo_mask, i1 true)
  %bit_m = shl i64 1, %tz64
  %todo_rest = xor i64 %todo_mask, %bit_m
  %ndp = getelementptr inbounds %LtlNode, ptr %nodes, i64 %tz64
  %nk_p = getelementptr inbounds %LtlNode, ptr %ndp, i32 0, i32 0
  %ni_p = getelementptr inbounds %LtlNode, ptr %ndp, i32 0, i32 1
  %nc0_p = getelementptr inbounds %LtlNode, ptr %ndp, i32 0, i32 2
  %nc1_p = getelementptr inbounds %LtlNode, ptr %ndp, i32 0, i32 3
  %nk = load i32, ptr %nk_p, align 4
  %ni = load i32, ptr %ni_p, align 4
  %nc0 = load i32, ptr %nc0_p, align 4
  %nc1 = load i32, ptr %nc1_p, align 4
  %d1 = add i32 %depth, 1
  switch i32 %nk, label %ret_ovf [
    i32 0, label %st_true
    i32 1, label %ret_ok
    i32 2, label %st_atom
    i32 3, label %st_natom
    i32 4, label %st_and
    i32 5, label %st_or
    i32 6, label %st_box
    i32 7, label %st_dia
  ]

st_true:
  %rt = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %todo_rest, i64 %now_pos, i64 %now_neg, i64 %next_mask, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %rt

st_atom:
  %ni64 = sext i32 %ni to i64
  %ab = shl i64 1, %ni64
  %has_n = and i64 %now_neg, %ab
  %bad_a = icmp ne i64 %has_n, 0
  br i1 %bad_a, label %ret_ok, label %st_atom_go
st_atom_go:
  %np_n = or i64 %now_pos, %ab
  %ra = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %todo_rest, i64 %np_n, i64 %now_neg, i64 %next_mask, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %ra

st_natom:
  %nni64 = sext i32 %ni to i64
  %nab = shl i64 1, %nni64
  %has_p = and i64 %now_pos, %nab
  %bad_na = icmp ne i64 %has_p, 0
  br i1 %bad_na, label %ret_ok, label %st_natom_go
st_natom_go:
  %nn_n = or i64 %now_neg, %nab
  %rna = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %todo_rest, i64 %now_pos, i64 %nn_n, i64 %next_mask, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %rna

st_and:
  %c0s = sext i32 %nc0 to i64
  %c1s = sext i32 %nc1 to i64
  %b0 = shl i64 1, %c0s
  %b1 = shl i64 1, %c1s
  %b01 = or i64 %b0, %b1
  %td_and = or i64 %todo_rest, %b01
  %rand = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %td_and, i64 %now_pos, i64 %now_neg, i64 %next_mask, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %rand

st_or:
  %oc0s = sext i32 %nc0 to i64
  %oc1s = sext i32 %nc1 to i64
  %ob0 = shl i64 1, %oc0s
  %ob1 = shl i64 1, %oc1s
  %td_o0 = or i64 %todo_rest, %ob0
  %ro0 = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %td_o0, i64 %now_pos, i64 %now_neg, i64 %next_mask, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  %ro0_b = icmp slt i32 %ro0, 0
  br i1 %ro0_b, label %ret_ovf, label %st_or2
st_or2:
  %td_o1 = or i64 %todo_rest, %ob1
  %ro1 = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %td_o1, i64 %now_pos, i64 %now_neg, i64 %next_mask, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %ro1

st_box:
  %bc0s = sext i32 %nc0 to i64
  %bb0 = shl i64 1, %bc0s
  %td_b = or i64 %todo_rest, %bb0
  %nx_b = or i64 %next_mask, %bit_m
  %rbox = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %td_b, i64 %now_pos, i64 %now_neg, i64 %nx_b, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %rbox

st_dia:
  ; Branch 1: fulfill now
  %dc0s = sext i32 %nc0 to i64
  %db0 = shl i64 1, %dc0s
  %di64s = sext i32 %ni to i64
  %dsb = shl i64 1, %di64s
  %td_d1 = or i64 %todo_rest, %db0
  %sat_d1 = or i64 %sat_mask, %dsb
  %rd1 = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %td_d1, i64 %now_pos, i64 %now_neg, i64 %next_mask, i64 %sat_d1, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  %rd1_b = icmp slt i32 %rd1, 0
  br i1 %rd1_b, label %ret_ovf, label %st_dia2
st_dia2:
  ; Branch 2: defer to next
  %nx_d2 = or i64 %next_mask, %bit_m
  %rd2 = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %todo_rest, i64 %now_pos, i64 %now_neg, i64 %nx_d2, i64 %sat_mask, ptr %tabs, ptr %ntab_p, ptr %out_arr, ptr %out_cnt_p, i32 %d1)
  ret i32 %rd2

ret_ok:
  ret i32 0
ret_ovf:
  ret i32 -2
}

; Evaluates all state atoms required by tableau node %q on state %s (edge atoms checked on edge).
; Returns 1 = match, 0 = mismatch, -1 = eval error.
define internal i32 @checker_ltl_eval_node(
    ptr %sc, ptr %mod, ptr %states_arr, ptr %atoms, ptr %atom_act, i32 %num_atoms,
    ptr %atom_cache, ptr %tabs, i64 %s, i64 %q) {
entry:
  %env = alloca %Env, align 8
  %tp = getelementptr inbounds %TabNode, ptr %tabs, i64 %q
  %pos = load i64, ptr %tp, align 8
  %neg_p = getelementptr inbounds %TabNode, ptr %tp, i32 0, i32 1
  %neg = load i64, ptr %neg_p, align 8
  %na64 = sext i32 %num_atoms to i64
  %s_off = mul i64 %s, %na64
  %stp = getelementptr inbounds ptr, ptr %states_arr, i64 %s
  %st = load ptr, ptr %stp, align 8
  %p_su = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  br label %loop

loop:
  %ai = phi i32 [ 0, %entry ], [ %ai1, %next ]
  %done = icmp sge i32 %ai, %num_atoms
  br i1 %done, label %match, label %body

body:
  %ai64 = sext i32 %ai to i64
  %bit = shl i64 1, %ai64
  %in_p = and i64 %pos, %bit
  %in_n = and i64 %neg, %bit
  %need_p = icmp ne i64 %in_p, 0
  %need_n = icmp ne i64 %in_n, 0
  %need = or i1 %need_p, %need_n
  br i1 %need, label %chk_act, label %next

chk_act:
  %aap = getelementptr inbounds i8, ptr %atom_act, i64 %ai64
  %is_act = load i8, ptr %aap, align 1
  %is_st = icmp eq i8 %is_act, 0
  br i1 %is_st, label %chk_cache, label %next

chk_cache:
  %cidx = add i64 %s_off, %ai64
  %cp = getelementptr inbounds i8, ptr %atom_cache, i64 %cidx
  %cv = load i8, ptr %cp, align 1
  %uncached = icmp slt i8 %cv, 0
  br i1 %uncached, label %do_eval, label %chk_val

do_eval:
  %su0 = load i64, ptr %p_su, align 8
  %ap = getelementptr inbounds ptr, ptr %atoms, i64 %ai64
  %ast = load ptr, ptr %ap, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %st)
  %er = call i32 @eval_bool(ptr %sc, ptr %env, ptr %ast)
  call void @eval_clear_state_cache()
  store i64 %su0, ptr %p_su, align 8
  %is_err = icmp slt i32 %er, 0
  br i1 %is_err, label %ret_err, label %save_c

save_c:
  %eb = icmp ne i32 %er, 0
  %ev8 = zext i1 %eb to i8
  store i8 %ev8, ptr %cp, align 1
  br label %chk_val

chk_val:
  %v8 = phi i8 [ %cv, %chk_cache ], [ %ev8, %save_c ]
  %vt = icmp ne i8 %v8, 0
  br i1 %need_p, label %chk_p, label %chk_n

chk_p:
  br i1 %vt, label %next, label %mismatch

chk_n:
  br i1 %vt, label %mismatch, label %next

next:
  %ai1 = add i32 %ai, 1
  br label %loop

match:
  ret i32 1
mismatch:
  ret i32 0
ret_err:
  ret i32 -1
}

; Evaluates action atoms on edge (s -> s_next) for tableau node %q.
; Returns 1 = match, 0 = mismatch, -1 = eval error.
define internal i32 @checker_ltl_eval_edge(
    ptr %sc, ptr %mod, ptr %states_arr, ptr %atoms, ptr %atom_act, i32 %num_atoms,
    ptr %tabs, i64 %s, i64 %sn, i64 %q) {
entry:
  %env = alloca %Env, align 8
  %tp = getelementptr inbounds %TabNode, ptr %tabs, i64 %q
  %pos = load i64, ptr %tp, align 8
  %neg_p = getelementptr inbounds %TabNode, ptr %tp, i32 0, i32 1
  %neg = load i64, ptr %neg_p, align 8
  %stp0 = getelementptr inbounds ptr, ptr %states_arr, i64 %s
  %stp1 = getelementptr inbounds ptr, ptr %states_arr, i64 %sn
  %st0 = load ptr, ptr %stp0, align 8
  %st1 = load ptr, ptr %stp1, align 8
  %p_su = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  br label %loop

loop:
  %ai = phi i32 [ 0, %entry ], [ %ai1, %next ]
  %done = icmp sge i32 %ai, %num_atoms
  br i1 %done, label %match, label %body

body:
  %ai64 = sext i32 %ai to i64
  %bit = shl i64 1, %ai64
  %in_p = and i64 %pos, %bit
  %in_n = and i64 %neg, %bit
  %need_p = icmp ne i64 %in_p, 0
  %need_n = icmp ne i64 %in_n, 0
  %need = or i1 %need_p, %need_n
  br i1 %need, label %chk_act, label %next

chk_act:
  %aap = getelementptr inbounds i8, ptr %atom_act, i64 %ai64
  %is_act = load i8, ptr %aap, align 1
  %is_a = icmp ne i8 %is_act, 0
  br i1 %is_a, label %do_eval, label %next

do_eval:
  %su0 = load i64, ptr %p_su, align 8
  %ap = getelementptr inbounds ptr, ptr %atoms, i64 %ai64
  %ast = load ptr, ptr %ap, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %st0)
  %p_nxt = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  store ptr %st1, ptr %p_nxt, align 8
  %er = call i32 @eval_bool(ptr %sc, ptr %env, ptr %ast)
  call void @eval_clear_state_cache()
  store i64 %su0, ptr %p_su, align 8
  %is_err = icmp slt i32 %er, 0
  br i1 %is_err, label %ret_err, label %chk_val

chk_val:
  %vt = icmp ne i32 %er, 0
  br i1 %need_p, label %chk_p, label %chk_n

chk_p:
  br i1 %vt, label %next, label %mismatch

chk_n:
  br i1 %vt, label %mismatch, label %next

next:
  %ai1 = add i32 %ai, 1
  br label %loop

match:
  ret i32 1
mismatch:
  ret i32 0
ret_err:
  ret i32 -1
}

; Check whether %node syntactically contains <> (or ~[] / WF / SF under polarity %neg).
define internal i1 @checker_ast_has_dia(ptr %mod, ptr %node, i1 %neg, i32 %depth) {
entry:
  %isn = icmp eq ptr %node, null
  %tood = icmp sgt i32 %depth, 32
  %stop = or i1 %isn, %tood
  br i1 %stop, label %ret_no, label %chk
chk:
  %k = load i32, ptr %node, align 4
  %op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %o = load i32, ptr %op, align 4
  %d1 = add i32 %depth, 1
  %is_t46 = icmp eq i32 %k, 46
  br i1 %is_t46, label %do_t46, label %chk_u
do_t46:
  %is_box46 = icmp eq i32 %o, 8
  br i1 %is_box46, label %do_box46, label %chk_dia46
do_box46:
  br i1 %neg, label %ret_yes, label %do_box46_rec
do_box46_rec:
  %b46_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %b46_c = load ptr, ptr %b46_p, align 8
  %rb46 = call i1 @checker_ast_has_dia(ptr %mod, ptr %b46_c, i1 false, i32 %d1)
  ret i1 %rb46
chk_dia46:
  %is_dia46 = icmp eq i32 %o, 9
  br i1 %is_dia46, label %do_dia46, label %do_fair46
do_dia46:
  %pos_dia = xor i1 %neg, true
  br i1 %pos_dia, label %ret_yes, label %do_dia46_rec
do_dia46_rec:
  %d46_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %d46_c = load ptr, ptr %d46_p, align 8
  %rd46 = call i1 @checker_ast_has_dia(ptr %mod, ptr %d46_c, i1 true, i32 %d1)
  ret i1 %rd46
do_fair46:
  %pf46 = xor i1 %neg, true
  ret i1 %pf46
chk_u:
  %is_u = icmp eq i32 %k, 10
  br i1 %is_u, label %do_u, label %chk_b
do_u:
  %is_not = icmp eq i32 %o, 1
  br i1 %is_not, label %do_not, label %chk_ud
do_not:
  %nneg = xor i1 %neg, true
  %un_p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %un_c = load ptr, ptr %un_p, align 8
  %rnot = call i1 @checker_ast_has_dia(ptr %mod, ptr %un_c, i1 %nneg, i32 %d1)
  ret i1 %rnot
chk_ud:
  %is_d = icmp eq i32 %o, 4
  br i1 %is_d, label %do_dia46, label %chk_id
chk_b:
  %is_b = icmp eq i32 %k, 11
  br i1 %is_b, label %do_b, label %chk_id
do_b:
  %is_l = icmp eq i32 %o, 28
  br i1 %is_l, label %do_lt, label %chk_imp
do_lt:
  %lt_pos = xor i1 %neg, true
  br i1 %lt_pos, label %ret_yes, label %do_lt_rec
do_lt_rec:
  %lt_c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lt_c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %lt_c0 = load ptr, ptr %lt_c0p, align 8
  %lt_c1 = load ptr, ptr %lt_c1p, align 8
  %rlt0 = call i1 @checker_ast_has_dia(ptr %mod, ptr %lt_c0, i1 false, i32 %d1)
  br i1 %rlt0, label %ret_yes, label %do_lt_rec1
do_lt_rec1:
  %rlt1 = call i1 @checker_ast_has_dia(ptr %mod, ptr %lt_c1, i1 true, i32 %d1)
  ret i1 %rlt1
chk_imp:
  %is_imp = icmp eq i32 %o, 3
  br i1 %is_imp, label %do_imp, label %chk_iff
do_imp:
  %imp_c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %imp_c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %imp_c0 = load ptr, ptr %imp_c0p, align 8
  %imp_c1 = load ptr, ptr %imp_c1p, align 8
  %imp_lneg = xor i1 %neg, true
  %ri0 = call i1 @checker_ast_has_dia(ptr %mod, ptr %imp_c0, i1 %imp_lneg, i32 %d1)
  br i1 %ri0, label %ret_yes, label %do_imp1
do_imp1:
  %ri1 = call i1 @checker_ast_has_dia(ptr %mod, ptr %imp_c1, i1 %neg, i32 %d1)
  ret i1 %ri1
chk_iff:
  %is_iff = icmp eq i32 %o, 4
  br i1 %is_iff, label %do_iff, label %chk_c0
do_iff:
  %iff_ht = call i1 @checker_has_temporal(ptr %mod, ptr %node, i32 0)
  ret i1 %iff_ht
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %follow_id, label %chk_call
follow_id:
  %opn = call ptr @module_find_op(ptr %mod, i32 %o)
  %opn_ok = icmp ne ptr %opn, null
  br i1 %opn_ok, label %follow_id2, label %ret_no
follow_id2:
  %ocnt_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 9
  %ocnt = load i64, ptr %ocnt_p, align 8
  %is_0arg = icmp eq i64 %ocnt, 0
  br i1 %is_0arg, label %follow_id3, label %ret_no
follow_id3:
  %ob_p = getelementptr inbounds %AstNode, ptr %opn, i32 0, i32 5
  %ob = load ptr, ptr %ob_p, align 8
  %r_id = call i1 @checker_ast_has_dia(ptr %mod, ptr %ob, i1 %neg, i32 %d1)
  ret i1 %r_id
chk_call:
  %is_cl = icmp eq i32 %k, 40
  br i1 %is_cl, label %follow_cl, label %chk_c0
follow_cl:
  %cop = call ptr @module_find_op(ptr %mod, i32 %o)
  %cop_ok = icmp ne ptr %cop, null
  br i1 %cop_ok, label %follow_cl2, label %chk_c0
follow_cl2:
  %cb_p = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cb = load ptr, ptr %cb_p, align 8
  %r_cl = call i1 @checker_ast_has_dia(ptr %mod, ptr %cb, i1 %neg, i32 %d1)
  br i1 %r_cl, label %ret_yes, label %chk_c0
chk_c0:
  %c0p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %c0p, align 8
  %r0 = call i1 @checker_ast_has_dia(ptr %mod, ptr %c0, i1 %neg, i32 %d1)
  br i1 %r0, label %ret_yes, label %chk_c1
chk_c1:
  %c1p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %c1p, align 8
  %r1 = call i1 @checker_ast_has_dia(ptr %mod, ptr %c1, i1 %neg, i32 %d1)
  br i1 %r1, label %ret_yes, label %chk_c2
chk_c2:
  %is_if = icmp eq i32 %k, 14
  %is_cs = icmp eq i32 %k, 15
  %has_c2 = or i1 %is_if, %is_cs
  br i1 %has_c2, label %do_c2, label %chk_items
do_c2:
  %c2p = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %c2p, align 8
  %r2 = call i1 @checker_ast_has_dia(ptr %mod, ptr %c2, i1 %neg, i32 %d1)
  br i1 %r2, label %ret_yes, label %chk_items
chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_it = or i1 %is_bnd, %is_opd
  br i1 %skip_it, label %ret_no, label %do_items
do_items:
  %ip = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %items = load ptr, ptr %ip, align 8
  %cnt = load i64, ptr %cp, align 8
  %ok1 = icmp ne ptr %items, null
  %ok2 = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %ok1, %ok2
  br i1 %ok_it, label %it_loop, label %ret_no
it_loop:
  %i = phi i64 [ 0, %do_items ], [ %i_n, %it_cont ]
  %sl = getelementptr inbounds ptr, ptr %items, i64 %i
  %ch = load ptr, ptr %sl, align 8
  %ri = call i1 @checker_ast_has_dia(ptr %mod, ptr %ch, i1 %neg, i32 %d1)
  br i1 %ri, label %ret_yes, label %it_cont
it_cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %cnt
  br i1 %more, label %it_loop, label %ret_no
ret_yes:
  ret i1 true
ret_no:
  ret i1 false
}

; General LTL tableau product-graph checker.
; Returns: 0 = holds, 1 = temporal violated (exit 13), 2 = safety violated (exit 12),
;         -1 = eval error (exit 75), -2 = unsupported/overflow.
define internal i32 @checker_ltl_tableau(
    ptr %sc, ptr %mod, ptr %cfg, ptr %prop_ast,
    ptr %states_arr, i64 %V, ptr %adj_off, ptr %adj_to,
    ptr %fair_arr, i32 %fair_cnt, ptr %out_cu, ptr %out_in_scc) {
entry:
  store i64 0, ptr @g_ltl_must_eval, align 8
  store i64 0, ptr @g_fair_wit_cnt, align 8
  %p_su = getelementptr inbounds %Arena, ptr %sc, i32 0, i32 1
  %su_entry = load i64, ptr %p_su, align 8
  %nodes = call ptr @arena_alloc(ptr %sc, i64 1536) ; 64 * 24 bytes
  %atoms = call ptr @arena_alloc(ptr %sc, i64 512)  ; 64 * 8 bytes
  %atom_act = call ptr @arena_alloc(ptr %sc, i64 64)
  %dia_nodes = call ptr @arena_alloc(ptr %sc, i64 256)
  %nn_p = alloca i32, align 4
  %na_p = alloca i32, align 4
  %nd_p = alloca i32, align 4
  store i32 0, ptr %nn_p, align 4
  store i32 0, ptr %na_p, align 4
  store i32 0, ptr %nd_p, align 4

  ; Compile negated property (~phi) into NNF
  %root = call i32 @checker_ltl_compile(ptr %sc, ptr %mod, ptr %nodes, ptr %nn_p, ptr %atoms, ptr %atom_act, ptr %na_p, ptr %dia_nodes, ptr %nd_p, ptr %prop_ast, i1 true, i32 0)
  %root_bad = icmp slt i32 %root, 0
  br i1 %root_bad, label %ret_compile_err, label %chk_triv

ret_compile_err:
  store i64 %su_entry, ptr %p_su, align 8
  ret i32 %root

chk_triv:
  %num_atoms = load i32, ptr %na_p, align 4
  %num_dias = load i32, ptr %nd_p, align 4
  ; Check if positive formula has any <> (i.e. negated formula has any BOX, kind == 6)
  %nn_tot = load i32, ptr %nn_p, align 4
  br label %chk_box_loop

chk_box_loop:
  %bi = phi i32 [ 0, %chk_triv ], [ %bi1, %chk_box_next ]
  %has_box = phi i1 [ false, %chk_triv ], [ %hb1, %chk_box_next ]
  %bdone = icmp sge i32 %bi, %nn_tot
  br i1 %bdone, label %expand_init, label %chk_box_body

chk_box_body:
  %bi64 = sext i32 %bi to i64
  %bnp = getelementptr inbounds %LtlNode, ptr %nodes, i64 %bi64
  %bnk = load i32, ptr %bnp, align 4
  %is_bx = icmp eq i32 %bnk, 6
  %hb1 = or i1 %has_box, %is_bx
  br label %chk_box_next

chk_box_next:
  %bi1 = add i32 %bi, 1
  br label %chk_box_loop

expand_init:
  %me_mask = load i64, ptr @g_ltl_must_eval, align 8
  %has_me = icmp ne i64 %me_mask, 0
  %has_v = icmp sgt i64 %V, 0
  %chk_me = and i1 %has_me, %has_v
  br i1 %chk_me, label %me_init, label %expand_init_go

me_init:
  %me_env = alloca %Env, align 8
  %me_st0 = load ptr, ptr %states_arr, align 8
  call void @checker_init_env(ptr %me_env, ptr %mod, ptr %me_st0)
  br label %me_loop

me_loop:
  %me_m = phi i64 [ %me_mask, %me_init ], [ %me_m1, %me_step ]
  %me_done = icmp eq i64 %me_m, 0
  br i1 %me_done, label %expand_init_go, label %me_step

me_step:
  %me_tz = call i64 @llvm.cttz.i64(i64 %me_m, i1 true)
  %me_bit = shl i64 1, %me_tz
  %me_m1 = xor i64 %me_m, %me_bit
  %me_ap = getelementptr inbounds ptr, ptr %atoms, i64 %me_tz
  %me_ast = load ptr, ptr %me_ap, align 8
  %me_r = call i32 @eval_bool(ptr %sc, ptr %me_env, ptr %me_ast)
  %me_err = icmp slt i32 %me_r, 0
  br i1 %me_err, label %ret_eval_err, label %me_loop

expand_init_go:
  ; is_safety = !(has_box || orig_has_dia) so algebraic folding never hides <>
  %orig_has_dia = call i1 @checker_ast_has_dia(ptr %mod, ptr %prop_ast, i1 false, i32 0)
  %has_live = or i1 %has_box, %orig_has_dia
  %is_safety = xor i1 %has_live, true
  %viol_code = select i1 %is_safety, i32 2, i32 1

  %tabs = call ptr @arena_alloc(ptr %sc, i64 32768) ; 1024 * 32 bytes
  %ntab_p = alloca i32, align 4
  store i32 0, ptr %ntab_p, align 4
  %init_q = call ptr @arena_alloc(ptr %sc, i64 4096) ; 1024 * 4 bytes
  %ninit_p = alloca i32, align 4
  store i32 0, ptr %ninit_p, align 4

  %r64 = sext i32 %root to i64
  %rmask = shl i64 1, %r64
  %ex0 = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %rmask, i64 0, i64 0, i64 0, i64 0, ptr %tabs, ptr %ntab_p, ptr %init_q, ptr %ninit_p, i32 0)
  %ex0_b = icmp slt i32 %ex0, 0
  br i1 %ex0_b, label %ret_unsup, label %chk_init_empty

chk_init_empty:
  %ninit = load i32, ptr %ninit_p, align 4
  %init_z = icmp eq i32 %ninit, 0
  br i1 %init_z, label %ret_holds, label %build_succ

build_succ:
  %succ_arr = call ptr @arena_alloc(ptr %sc, i64 4194304) ; 1024 * 1024 * 4
  %succ_cnt = call ptr @arena_alloc(ptr %sc, i64 4096)   ; 1024 * 4
  br label %succ_loop

succ_loop:
  %sq = phi i32 [ 0, %build_succ ], [ %sq1, %succ_next ]
  %nt_cur = load i32, ptr %ntab_p, align 4
  %sq_done = icmp sge i32 %sq, %nt_cur
  br i1 %sq_done, label %init_tarjan, label %succ_body

succ_body:
  %sq64 = sext i32 %sq to i64
  %stp = getelementptr inbounds %TabNode, ptr %tabs, i64 %sq64
  %nxp = getelementptr inbounds %TabNode, ptr %stp, i32 0, i32 2
  %nxm = load i64, ptr %nxp, align 8
  %s_off = mul i64 %sq64, 1024
  %s_dst = getelementptr inbounds i32, ptr %succ_arr, i64 %s_off
  %sc_p = getelementptr inbounds i32, ptr %succ_cnt, i64 %sq64
  store i32 0, ptr %sc_p, align 4
  %exs = call i32 @checker_ltl_expand(ptr %nodes, ptr %dia_nodes, i32 %num_dias, i64 %nxm, i64 0, i64 0, i64 0, i64 0, ptr %tabs, ptr %ntab_p, ptr %s_dst, ptr %sc_p, i32 0)
  %exs_b = icmp slt i32 %exs, 0
  br i1 %exs_b, label %ret_unsup, label %succ_next

succ_next:
  %sq1 = add i32 %sq, 1
  br label %succ_loop

init_tarjan:
  %ntab = load i32, ptr %ntab_p, align 4
  %ntab64 = sext i32 %ntab to i64
  %P = mul i64 %V, %ntab64
  %too_big = icmp sgt i64 %P, 2000000
  br i1 %too_big, label %ret_unsup, label %alloc_prod

alloc_prod:
  ; Full acceptance mask for all DIA nodes: (1 << num_dias) - 1
  %nd64_a = sext i32 %num_dias to i64
  %sh_d = shl i64 1, %nd64_a
  %full_dia = sub i64 %sh_d, 1

  %na64_a = sext i32 %num_atoms to i64
  %cache_sz = mul i64 %V, %na64_a
  %cache_sz_nz = icmp sgt i64 %cache_sz, 0
  %cache_alloc = select i1 %cache_sz_nz, i64 %cache_sz, i64 8
  %atom_cache = call ptr @arena_alloc(ptr %sc, i64 %cache_alloc)
  call ptr @rt_memset(ptr %atom_cache, i8 -1, i64 %cache_alloc)

  %p_4b = shl i64 %P, 2
  %p_8b = shl i64 %P, 3
  %dfn = call ptr @arena_alloc(ptr %sc, i64 %p_4b)
  %low = call ptr @arena_alloc(ptr %sc, i64 %p_4b)
  %on_st = call ptr @arena_alloc(ptr %sc, i64 %P)
  %t_stk = call ptr @arena_alloc(ptr %sc, i64 %p_8b)
  %dfs_stk = call ptr @arena_alloc(ptr %sc, i64 %p_8b)
  %dfs_ei = call ptr @arena_alloc(ptr %sc, i64 %p_8b)
  %dfs_qi = call ptr @arena_alloc(ptr %sc, i64 %p_4b)
  %scc_buf = call ptr @arena_alloc(ptr %sc, i64 %p_8b)
  %proj_buf = call ptr @arena_alloc(ptr %sc, i64 %p_8b)
  %in_proj = call ptr @arena_alloc(ptr %sc, i64 %V)
  call ptr @rt_memset(ptr %dfn, i8 0, i64 %p_4b)
  call ptr @rt_memset(ptr %on_st, i8 0, i64 %P)
  call ptr @rt_memset(ptr %in_proj, i8 0, i64 %V)

  ; Check whether top-level formula is a [] or ~> invariant over all states
  %pk0 = load i32, ptr %prop_ast, align 4
  %po0_p = getelementptr inbounds %AstNode, ptr %prop_ast, i32 0, i32 1
  %po0 = load i32, ptr %po0_p, align 4
  %is_t_box = icmp eq i32 %pk0, 46
  %is_op_box = icmp eq i32 %po0, 8
  %t1 = and i1 %is_t_box, %is_op_box
  %is_t_bin = icmp eq i32 %pk0, 11
  %is_op_lt = icmp eq i32 %po0, 28
  %t2 = and i1 %is_t_bin, %is_op_lt
  %all_roots = or i1 %t1, %t2
  %max_root_s = select i1 %all_roots, i64 %V, i64 1

  %t_cnt_p = alloca i32, align 4
  %ts_sp_p = alloca i64, align 8
  %ds_sp_p = alloca i64, align 8
  store i32 0, ptr %t_cnt_p, align 4
  store i64 0, ptr %ts_sp_p, align 8

  br label %root_s_loop

root_s_loop:
  %rs = phi i64 [ 0, %alloc_prod ], [ %rs1, %root_s_next ]
  %rs_done = icmp sge i64 %rs, %max_root_s
  br i1 %rs_done, label %ret_holds, label %root_q_loop

root_q_loop:
  %rqi = phi i32 [ 0, %root_s_loop ], [ %rqi1, %root_q_next ]
  %rq_done = icmp sge i32 %rqi, %ninit
  br i1 %rq_done, label %root_s_next, label %root_q_body

root_q_body:
  %rqi64 = sext i32 %rqi to i64
  %iqp = getelementptr inbounds i32, ptr %init_q, i64 %rqi64
  %iq32 = load i32, ptr %iqp, align 4
  %rq = sext i32 %iq32 to i64
  %rp0 = mul i64 %rs, %ntab64
  %rp = add i64 %rp0, %rq
  %rdfnp = getelementptr inbounds i32, ptr %dfn, i64 %rp
  %rdfnv = load i32, ptr %rdfnp, align 4
  %r_vis = icmp ne i32 %rdfnv, 0
  br i1 %r_vis, label %root_q_next, label %root_chk_ev

root_chk_ev:
  %rev = call i32 @checker_ltl_eval_node(ptr %sc, ptr %mod, ptr %states_arr, ptr %atoms, ptr %atom_act, i32 %num_atoms, ptr %atom_cache, ptr %tabs, i64 %rs, i64 %rq)
  %rev_err = icmp slt i32 %rev, 0
  br i1 %rev_err, label %ret_eval_err, label %root_chk_ok

root_chk_ok:
  %rev_m = icmp eq i32 %rev, 1
  br i1 %rev_m, label %tarjan_start_root, label %root_q_next

tarjan_start_root:
  %tc0 = load i32, ptr %t_cnt_p, align 4
  %tc1 = add i32 %tc0, 1
  store i32 %tc1, ptr %t_cnt_p, align 4
  store i32 %tc1, ptr %rdfnp, align 4
  %rlowp = getelementptr inbounds i32, ptr %low, i64 %rp
  store i32 %tc1, ptr %rlowp, align 4
  %ronp = getelementptr inbounds i8, ptr %on_st, i64 %rp
  store i8 1, ptr %ronp, align 1
  %tssp0 = load i64, ptr %ts_sp_p, align 8
  %tstp0 = getelementptr inbounds i64, ptr %t_stk, i64 %tssp0
  store i64 %rp, ptr %tstp0, align 8
  %tssp1 = add i64 %tssp0, 1
  store i64 %tssp1, ptr %ts_sp_p, align 8

  ; Push root frame onto DFS stack: ei = -1 means self-loop (s -> s) first, then adj_off[s]..adj_off[s+1]-1
  store i64 %rp, ptr %dfs_stk, align 8
  store i64 -1, ptr %dfs_ei, align 8
  store i32 0, ptr %dfs_qi, align 4
  store i64 1, ptr %ds_sp_p, align 8
  br label %dfs_loop

dfs_loop:
  %dssp = load i64, ptr %ds_sp_p, align 8
  %dfs_empty = icmp sle i64 %dssp, 0
  br i1 %dfs_empty, label %root_q_next, label %dfs_top

dfs_top:
  %top_i = sub i64 %dssp, 1
  %up_p = getelementptr inbounds i64, ptr %dfs_stk, i64 %top_i
  %up = load i64, ptr %up_p, align 8
  %us = sdiv i64 %up, %ntab64
  %uq = srem i64 %up, %ntab64
  %sc_up = getelementptr inbounds i32, ptr %succ_cnt, i64 %uq
  %n_sq = load i32, ptr %sc_up, align 4

  %ei_p = getelementptr inbounds i64, ptr %dfs_ei, i64 %top_i
  %qi_p = getelementptr inbounds i32, ptr %dfs_qi, i64 %top_i
  %cur_ei = load i64, ptr %ei_p, align 8
  %cur_qi = load i32, ptr %qi_p, align 4

  %ao_e = add i64 %us, 1
  %ao_ep = getelementptr inbounds i64, ptr %adj_off, i64 %ao_e
  %edge_end = load i64, ptr %ao_ep, align 8
  %e_done = icmp sge i64 %cur_ei, %edge_end
  br i1 %e_done, label %dfs_pop, label %dfs_step_q

dfs_step_q:
  %q_done = icmp sge i32 %cur_qi, %n_sq
  br i1 %q_done, label %dfs_next_e, label %dfs_try_edge

dfs_next_e:
  %ao_sp = getelementptr inbounds i64, ptr %adj_off, i64 %us
  %edge_start = load i64, ptr %ao_sp, align 8
  %was_self = icmp slt i64 %cur_ei, 0
  %ei_n0 = add i64 %cur_ei, 1
  %ei_next = select i1 %was_self, i64 %edge_start, i64 %ei_n0
  store i64 %ei_next, ptr %ei_p, align 8
  store i32 0, ptr %qi_p, align 4
  br label %dfs_loop

dfs_try_edge:
  %cur_qi1 = add i32 %cur_qi, 1
  store i32 %cur_qi1, ptr %qi_p, align 4
  %is_self_e = icmp slt i64 %cur_ei, 0
  br i1 %is_self_e, label %dfs_vs_self, label %dfs_vs_adj

dfs_vs_self:
  br label %dfs_vs_ok

dfs_vs_adj:
  %atp = getelementptr inbounds i32, ptr %adj_to, i64 %cur_ei
  %v32 = load i32, ptr %atp, align 4
  %v64 = zext i32 %v32 to i64
  br label %dfs_vs_ok

dfs_vs_ok:
  %vs = phi i64 [ %us, %dfs_vs_self ], [ %v64, %dfs_vs_adj ]
  ; First check action atoms on edge (us -> vs) for uq
  %eev = call i32 @checker_ltl_eval_edge(ptr %sc, ptr %mod, ptr %states_arr, ptr %atoms, ptr %atom_act, i32 %num_atoms, ptr %tabs, i64 %us, i64 %vs, i64 %uq)
  %eev_err = icmp slt i32 %eev, 0
  br i1 %eev_err, label %ret_eval_err, label %dfs_chk_eev

dfs_chk_eev:
  %eev_m = icmp eq i32 %eev, 1
  br i1 %eev_m, label %dfs_get_vq, label %dfs_loop

dfs_get_vq:
  %sq_base = mul i64 %uq, 1024
  %cur_qi64 = sext i32 %cur_qi to i64
  %sq_idx = add i64 %sq_base, %cur_qi64
  %sqp = getelementptr inbounds i32, ptr %succ_arr, i64 %sq_idx
  %vq32 = load i32, ptr %sqp, align 4
  %vq = sext i32 %vq32 to i64
  %vp0 = mul i64 %vs, %ntab64
  %vp = add i64 %vp0, %vq
  %vdfnp = getelementptr inbounds i32, ptr %dfn, i64 %vp
  %vdfn = load i32, ptr %vdfnp, align 4
  %v_unvis = icmp eq i32 %vdfn, 0
  br i1 %v_unvis, label %dfs_visit_new, label %dfs_chk_onstk

dfs_visit_new:
  %vev = call i32 @checker_ltl_eval_node(ptr %sc, ptr %mod, ptr %states_arr, ptr %atoms, ptr %atom_act, i32 %num_atoms, ptr %atom_cache, ptr %tabs, i64 %vs, i64 %vq)
  %vev_err = icmp slt i32 %vev, 0
  br i1 %vev_err, label %ret_eval_err, label %dfs_chk_vev

dfs_chk_vev:
  %vev_m = icmp eq i32 %vev, 1
  br i1 %vev_m, label %dfs_push_child, label %dfs_loop

dfs_push_child:
  %tc_c = load i32, ptr %t_cnt_p, align 4
  %tc_n = add i32 %tc_c, 1
  store i32 %tc_n, ptr %t_cnt_p, align 4
  store i32 %tc_n, ptr %vdfnp, align 4
  %vlowp = getelementptr inbounds i32, ptr %low, i64 %vp
  store i32 %tc_n, ptr %vlowp, align 4
  %vonp = getelementptr inbounds i8, ptr %on_st, i64 %vp
  store i8 1, ptr %vonp, align 1
  %tssp_c = load i64, ptr %ts_sp_p, align 8
  %tstp_c = getelementptr inbounds i64, ptr %t_stk, i64 %tssp_c
  store i64 %vp, ptr %tstp_c, align 8
  %tssp_c1 = add i64 %tssp_c, 1
  store i64 %tssp_c1, ptr %ts_sp_p, align 8

  %dspp = getelementptr inbounds i64, ptr %dfs_stk, i64 %dssp
  %deip = getelementptr inbounds i64, ptr %dfs_ei, i64 %dssp
  %dqip = getelementptr inbounds i32, ptr %dfs_qi, i64 %dssp
  store i64 %vp, ptr %dspp, align 8
  store i64 -1, ptr %deip, align 8
  store i32 0, ptr %dqip, align 4
  %dssp1 = add i64 %dssp, 1
  store i64 %dssp1, ptr %ds_sp_p, align 8
  br label %dfs_loop

dfs_chk_onstk:
  %vonp2 = getelementptr inbounds i8, ptr %on_st, i64 %vp
  %von2 = load i8, ptr %vonp2, align 1
  %is_on = icmp ne i8 %von2, 0
  br i1 %is_on, label %dfs_upd_low, label %dfs_loop

dfs_upd_low:
  %ulowp = getelementptr inbounds i32, ptr %low, i64 %up
  %ulow = load i32, ptr %ulowp, align 4
  %lt_l = icmp slt i32 %vdfn, %ulow
  %nlow = select i1 %lt_l, i32 %vdfn, i32 %ulow
  store i32 %nlow, ptr %ulowp, align 4
  br label %dfs_loop

dfs_pop:
  store i64 %top_i, ptr %ds_sp_p, align 8
  %has_par = icmp sgt i64 %top_i, 0
  br i1 %has_par, label %dfs_prop_low, label %dfs_chk_scc_root

dfs_prop_low:
  %par_i = sub i64 %top_i, 1
  %parp_p = getelementptr inbounds i64, ptr %dfs_stk, i64 %par_i
  %parp = load i64, ptr %parp_p, align 8
  %ulowp2 = getelementptr inbounds i32, ptr %low, i64 %up
  %ulow2 = load i32, ptr %ulowp2, align 4
  %plowp = getelementptr inbounds i32, ptr %low, i64 %parp
  %plow = load i32, ptr %plowp, align 4
  %lt_p = icmp slt i32 %ulow2, %plow
  %nplow = select i1 %lt_p, i32 %ulow2, i32 %plow
  store i32 %nplow, ptr %plowp, align 4
  br label %dfs_chk_scc_root

dfs_chk_scc_root:
  %udfnp = getelementptr inbounds i32, ptr %dfn, i64 %up
  %udfn = load i32, ptr %udfnp, align 4
  %ulowp3 = getelementptr inbounds i32, ptr %low, i64 %up
  %ulow3 = load i32, ptr %ulowp3, align 4
  %is_root = icmp eq i32 %udfn, %ulow3
  br i1 %is_root, label %pop_scc_init, label %dfs_loop

pop_scc_init:
  br label %pop_scc_loop

pop_scc_loop:
  %ssz = phi i64 [ 0, %pop_scc_init ], [ %ssz1, %pop_scc_loop ]
  %sat_or = phi i64 [ 0, %pop_scc_init ], [ %sat_or1, %pop_scc_loop ]
  %tssp_p = load i64, ptr %ts_sp_p, align 8
  %tssp_m = sub i64 %tssp_p, 1
  store i64 %tssp_m, ptr %ts_sp_p, align 8
  %wpp = getelementptr inbounds i64, ptr %t_stk, i64 %tssp_m
  %wp = load i64, ptr %wpp, align 8
  %wonp = getelementptr inbounds i8, ptr %on_st, i64 %wp
  store i8 0, ptr %wonp, align 1
  %sbp = getelementptr inbounds i64, ptr %scc_buf, i64 %ssz
  store i64 %wp, ptr %sbp, align 8
  %wq = srem i64 %wp, %ntab64
  %wtp = getelementptr inbounds %TabNode, ptr %tabs, i64 %wq
  %wsat_p = getelementptr inbounds %TabNode, ptr %wtp, i32 0, i32 3
  %wsat = load i64, ptr %wsat_p, align 8
  %sat_or1 = or i64 %sat_or, %wsat
  %ssz1 = add i64 %ssz, 1
  %pop_done = icmp eq i64 %wp, %up
  br i1 %pop_done, label %chk_scc_acc, label %pop_scc_loop

chk_scc_acc:
  %all_dia = icmp eq i64 %sat_or1, %full_dia
  br i1 %all_dia, label %chk_nontriv, label %dfs_loop

chk_nontriv:
  %gt1 = icmp sgt i64 %ssz1, 1
  br i1 %gt1, label %proj_scc, label %chk_self_scc

chk_self_scc:
  ; Check if single product node (us, uq) has self-edge (us -> us) and uq -> uq
  %sc_uq = load i32, ptr %sc_up, align 4
  %uq_base = mul i64 %uq, 1024
  br label %self_q_loop

self_q_loop:
  %sqi = phi i32 [ 0, %chk_self_scc ], [ %sqi1, %self_q_next ]
  %sq_end = icmp sge i32 %sqi, %sc_uq
  br i1 %sq_end, label %dfs_loop, label %self_q_body

self_q_body:
  %sqi64 = sext i32 %sqi to i64
  %sidx = add i64 %uq_base, %sqi64
  %ssp = getelementptr inbounds i32, ptr %succ_arr, i64 %sidx
  %ssq32 = load i32, ptr %ssp, align 4
  %ssq = sext i32 %ssq32 to i64
  %is_uq_self = icmp eq i64 %ssq, %uq
  br i1 %is_uq_self, label %self_chk_edge, label %self_q_next

self_q_next:
  %sqi1 = add i32 %sqi, 1
  br label %self_q_loop

self_chk_edge:
  %sev = call i32 @checker_ltl_eval_edge(ptr %sc, ptr %mod, ptr %states_arr, ptr %atoms, ptr %atom_act, i32 %num_atoms, ptr %tabs, i64 %us, i64 %us, i64 %uq)
  %sev_err = icmp slt i32 %sev, 0
  br i1 %sev_err, label %ret_eval_err, label %self_chk_ok

self_chk_ok:
  %sev_m = icmp eq i32 %sev, 1
  br i1 %sev_m, label %proj_scc, label %dfs_loop

proj_scc:
  ; Project unique states into proj_buf[0..psz-1] & in_proj[]
  br label %proj_loop

proj_loop:
  %pi_i = phi i64 [ 0, %proj_scc ], [ %pi_n, %proj_next ]
  %psz = phi i64 [ 0, %proj_scc ], [ %psz1, %proj_next ]
  %pdone = icmp sge i64 %pi_i, %ssz1
  br i1 %pdone, label %chk_fair, label %proj_body

proj_body:
  %pp = getelementptr inbounds i64, ptr %scc_buf, i64 %pi_i
  %pv = load i64, ptr %pp, align 8
  %ps = sdiv i64 %pv, %ntab64
  %ipp = getelementptr inbounds i8, ptr %in_proj, i64 %ps
  %ipv = load i8, ptr %ipp, align 1
  %ip_new = icmp eq i8 %ipv, 0
  br i1 %ip_new, label %proj_add, label %proj_skip

proj_add:
  store i8 1, ptr %ipp, align 1
  %pbp = getelementptr inbounds i64, ptr %proj_buf, i64 %psz
  store i64 %ps, ptr %pbp, align 8
  %psz_a = add i64 %psz, 1
  br label %proj_next

proj_skip:
  br label %proj_next

proj_next:
  %psz1 = phi i64 [ %psz_a, %proj_add ], [ %psz, %proj_skip ]
  %pi_n = add i64 %pi_i, 1
  br label %proj_loop

chk_fair:
  %fok = call i32 @checker_scc_is_fair(ptr %sc, ptr %mod, ptr %states_arr, ptr %adj_off, ptr %adj_to, ptr %proj_buf, i64 %psz, ptr %in_proj, ptr %fair_arr, i32 %fair_cnt)
  ; Clear in_proj
  br label %clr_loop

clr_loop:
  %ci = phi i64 [ 0, %chk_fair ], [ %ci1, %clr_loop ]
  %cp_i = getelementptr inbounds i64, ptr %proj_buf, i64 %ci
  %cs = load i64, ptr %cp_i, align 8
  %cip = getelementptr inbounds i8, ptr %in_proj, i64 %cs
  store i8 0, ptr %cip, align 1
  %ci1 = add i64 %ci, 1
  %cmore = icmp slt i64 %ci1, %psz
  br i1 %cmore, label %clr_loop, label %chk_fair_res

chk_fair_res:
  %ferr = icmp slt i32 %fok, 0
  br i1 %ferr, label %ret_eval_err, label %chk_fair_hit

chk_fair_hit:
  %fhit = icmp ne i32 %fok, 0
  br i1 %fhit, label %save_lasso_hit, label %dfs_loop

save_lasso_hit:
  %has_cu = icmp ne ptr %out_cu, null
  %has_ps = icmp sgt i64 %psz, 0
  %save_cu = and i1 %has_cu, %has_ps
  br i1 %save_cu, label %do_save_cu, label %chk_save_scc

do_save_cu:
  %cu0 = load i64, ptr %proj_buf, align 8
  store i64 %cu0, ptr %out_cu, align 8
  br label %chk_save_scc

chk_save_scc:
  %has_oscc = icmp ne ptr %out_in_scc, null
  %do_oscc = and i1 %has_oscc, %has_ps
  br i1 %do_oscc, label %do_save_scc_z, label %ret_violated

do_save_scc_z:
  call ptr @rt_memset(ptr %out_in_scc, i8 0, i64 %V)
  br label %save_scc_lp

save_scc_lp:
  %si_o = phi i64 [ 0, %do_save_scc_z ], [ %si_o1, %save_scc_lp ]
  %sp_o = getelementptr inbounds i64, ptr %proj_buf, i64 %si_o
  %sv_o = load i64, ptr %sp_o, align 8
  %osp = getelementptr inbounds i8, ptr %out_in_scc, i64 %sv_o
  store i8 1, ptr %osp, align 1
  %si_o1 = add i64 %si_o, 1
  %sm_o = icmp slt i64 %si_o1, %psz
  br i1 %sm_o, label %save_scc_lp, label %ret_violated

root_q_next:
  %rqi1 = add i32 %rqi, 1
  br label %root_q_loop

root_s_next:
  %rs1 = add i64 %rs, 1
  br label %root_s_loop

ret_holds:
  store i64 %su_entry, ptr %p_su, align 8
  ret i32 0

ret_violated:
  store i64 %su_entry, ptr %p_su, align 8
  ret i32 %viol_code

ret_eval_err:
  store i64 %su_entry, ptr %p_su, align 8
  ret i32 -1

ret_unsup:
  store i64 %su_entry, ptr %p_su, align 8
  ret i32 -2
}
