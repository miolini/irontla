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
; 11:front_len, 12:front_base, 13:shutdown, 14:pad
%ParCtrl   = type { i64, i64, i64, i32, i32, i64, ptr, i64, i32, i32, i64, i64, i64, i32, i32 }

; Symmetry acceleration representation (96B)
; 0:valid (0=none, 1=factored 2-group orbit |G|<=256, 2=canonical first-appearance |G|>256),
; 1:lut_len, 2:sym_to_group (i32[lut_len]: 0=none, 1..K=orbit),
; 3:g0_luts, 4:g0_n, 5:g1_luts, 6:g1_n, 7:g01_luts,
; 8:el_cache_keys (i64[512]), 9:el_cache_vecs (i64[512*g01_n]),
; 10:canon_syms (ptr: i32[16 * 64] canonical sorted model sym_ids per orbit), 11:num_orbits (i32), 12:pad (i32)
%SymFactor = type { i32, i32, ptr, ptr, i64, ptr, i64, ptr, ptr, ptr, ptr, i32, i32 }

; Streaming callback context for single-worker BFS (@checker_seq_next_cb)
%SeqCbCtx  = type { ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, i64, i64, i64, i64, ptr, ptr, ptr, ptr, ptr, ptr, i32, i32, i32, i32, i32, i32, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, i32, i32 }

; Streaming callback context for parallel BFS worker (@checker_par_next_cb)
%ParCbCtx  = type { ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr, i64, i64, i64, i64, i64, i32, i32, i32, i32 }

; Open-addressing fp -> state_idx map for graph recording (liveness & -dump dot)
%FpIdxMap  = type { ptr, ptr, i64, i64 }

; Tarjan SCC & liveness checking context
%FairSpec  = type { i32, i32, ptr, ptr } ; { kind (10=WF,11=SF), pad, action_ast, vars_ast }

@g_workers       = internal global i32 1, align 4
@g_no_trace      = internal global i32 0, align 4
@g_simulate      = internal global i32 0, align 4
@g_sim_num       = internal global i64 100, align 8
@g_seed          = internal global i64 42, align 8
@g_difftrace     = internal global i32 0, align 4
@g_continue      = internal global i32 0, align 4
@g_tool          = internal global i32 0, align 4
@g_dump_dot_path = internal global ptr null, align 8
@g_diskfp_path   = internal global ptr null, align 8

@g_stat_level     = internal global i64 0, align 8
@g_stat_distinct  = internal global i64 0, align 8
@g_stat_generated = internal global i64 0, align 8
@g_stat_diameter  = internal global i64 0, align 8

; -----------------------------------------------------------------------------
; External Runtime & Cross-Module Declarations
; -----------------------------------------------------------------------------
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare ptr  @sys_mmap(ptr, i64, i32, i32, i32, i64)
declare ptr  @sys_mmap_shared(i64)
declare i32  @sys_munmap(ptr, i64)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare void @sys_sched_yield()
declare i32  @sys_ulock_wait(ptr, i32)
declare i32  @sys_ulock_wake_all(ptr)
declare void @sys_exit(i32) noreturn

declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i32  @rt_memcmp(ptr, ptr, i64)
declare i64  @hash_mix64(i64)
declare i64  @hash_combine(i64, i64)

declare i32  @arena_init(ptr, i64)
declare ptr  @arena_alloc(ptr, i64)
declare void @arena_reset(ptr)
declare void @arena_destroy(ptr)

declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_i64(ptr, i64)
declare i32  @buf_push_ptr(ptr, ptr)
declare void @buf_free(ptr)

declare i32  @fp_set_init(ptr, i64)
declare i32  @fp_set_init_shared(ptr, i64)
declare i32  @fp_set_init_file(ptr, ptr, i64)
declare i32  @fp_set_insert(ptr, i64)
declare i32  @fp_set_insert_atomic(ptr, i64)
declare i32  @fp_set_contains_atomic(ptr, i64)
declare void @fp_set_insert_batch(ptr, ptr, i64)
declare void @fp_set_insert_batch_atomic(ptr, ptr, i64)
declare void @fp_set_free(ptr)
declare void @llvm.prefetch.p0(ptr, i32 immarg, i32 immarg, i32 immarg)

declare ptr  @intern_get_str(i32, ptr)

declare void @io_write_str(i32, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()

declare ptr  @module_find_op(ptr, i32)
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
declare void @val_print(ptr)
declare i64  @val_fp(ptr)
declare i64  @val_hash(ptr)
declare i64  @val_hash_permuted_models(ptr, ptr, i32)
declare i64  @val_sym_mask(ptr, ptr, i32)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare ptr  @val_perm_compose(ptr, ptr, ptr)

declare ptr  @eval_expr(ptr, ptr, ptr)
declare i32  @eval_bool(ptr, ptr, ptr)
declare i32  @eval_action_prop(ptr, ptr, ptr, ptr, ptr)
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
@.str_err_resolve    = private unnamed_addr constant [50 x i8] c"Error: Failed to resolve SPECIFICATION operator.\0A\00"
@.str_err_no_init    = private unnamed_addr constant [43 x i8] c"Error: INIT operator not found in module.\0A\00"
@.str_err_no_next    = private unnamed_addr constant [43 x i8] c"Error: NEXT operator not found in module.\0A\00"
@.str_err_no_inv     = private unnamed_addr constant [29 x i8] c"Error: Invariant not found: \00"
@.str_err_no_constr  = private unnamed_addr constant [30 x i8] c"Error: Constraint not found: \00"
@.str_err_oom        = private unnamed_addr constant [34 x i8] c"Error: Out of memory during BFS.\0A\00"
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
@.str_dot_hdr        = private unnamed_addr constant [19 x i8] c"digraph IronTLA {\0A\00"
@.str_dot_node1      = private unnamed_addr constant [4 x i8] c"  s\00"
@.str_dot_arrow      = private unnamed_addr constant [6 x i8] c" -> s\00"
@.str_dot_semi       = private unnamed_addr constant [3 x i8] c";\0A\00"
@.str_dot_ftr        = private unnamed_addr constant [3 x i8] c"}\0A\00"
@.str_sim_done       = private unnamed_addr constant [24 x i8] c"Simulation traces run: \00"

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
  call void @io_write_i64(i32 1, i64 %gen)
  call void @io_write_cstr(i32 1, ptr @.str_stats_gen)
  call void @io_write_i64(i32 1, i64 %dist)
  call void @io_write_cstr(i32 1, ptr @.str_stats_dist)
  call void @io_write_i64(i32 1, i64 %qleft)
  call void @io_write_cstr(i32 1, ptr @.str_stats_qleft)
  call void @io_write_cstr(i32 1, ptr @.str_depth_prefix)
  call void @io_write_i64(i32 1, i64 %depth)
  call void @io_write_cstr(i32 1, ptr @.str_dot_nl)
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_print_trace(ptr %mod, ptr %states_arr, i64 %target_idx)
; Walks parent_idx from target_idx to -1, reverses, and prints State 1..N.
; -----------------------------------------------------------------------------
define internal void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %target_idx) {
entry:
  %trace_buf = alloca %Buf, align 8
  %rc = call i32 @buf_init(ptr %trace_buf, i64 4096)
  %init_err = icmp slt i32 %rc, 0
  br i1 %init_err, label %done_no_free, label %walk_loop

walk_loop:
  %cur_idx = phi i64 [ %target_idx, %entry ], [ %parent_idx, %walk_step ]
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
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %state_num)
  %is_first = icmp eq i64 %state_num, 1
  br i1 %is_first, label %hdr_init, label %hdr_action

hdr_init:
  call void @io_write_cstr(i32 1, ptr @.str_state_init)
  br label %print_body

hdr_action:
  call void @io_write_cstr(i32 1, ptr @.str_state_action)
  br label %print_body

print_body:
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %prev_st, ptr %s_ptr)
  call void @io_write_nl(i32 1)
  br label %print_cont

print_cont:
  %k_next = add i64 %k, 1
  %more = icmp slt i64 %k_next, %n_states
  br i1 %more, label %print_loop, label %cleanup

cleanup:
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
; -----------------------------------------------------------------------------
define internal i32 @checker_check_invariants(ptr %state_arena, ptr %mod, ptr %cfg, ptr %state, ptr %out_violated_sym) {
entry:
  %p_invs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %p_num  = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  %invs = load ptr, ptr %p_invs, align 8
  %num  = load i64, ptr %p_num, align 8
  %has_invs = icmp sgt i64 %num, 0
  br i1 %has_invs, label %loop_init, label %all_ok

loop_init:
  %env = alloca %Env, align 8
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
  br i1 %more, label %loop, label %all_ok

all_ok:
  ret i32 0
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
  %gt16 = icmp sgt i32 %c1, 16
  %c2 = select i1 %gt16, i32 16, i32 %c1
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
  %nz = icmp ne i32 %en, 0
  %v = zext i1 %nz to i32
  store i32 %v, ptr @g_simulate, align 4
  %pos = icmp sgt i64 %num, 0
  %n = select i1 %pos, i64 %num, i64 100
  store i64 %n, ptr @g_sim_num, align 8
  ret void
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

define void @checker_set_diskfp(ptr %path) {
entry:
  store ptr %path, ptr @g_diskfp_path, align 8
  ret void
}

; Exported: @checker_get_stat(i32 %which) -> i64
; 0=level, 1=distinct, 2=generated, 3=diameter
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
  %vh = call i64 @val_hash(ptr %vv)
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
  %bytes = shl i64 %cap_pow2, 3
  %keys = call ptr @sys_mmap(ptr null, i64 %bytes, i32 3, i32 4098, i32 -1, i64 0)
  %k_null = icmp eq ptr %keys, null
  br i1 %k_null, label %fail, label %alloc_v
alloc_v:
  %vals = call ptr @sys_mmap(ptr null, i64 %bytes, i32 3, i32 4098, i32 -1, i64 0)
  %v_null = icmp eq ptr %vals, null
  br i1 %v_null, label %fail_k, label %ok
fail_k:
  call i32 @sys_munmap(ptr %keys, i64 %bytes)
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
  %bytes = shl i64 %cap, 3
  %hk = icmp ne ptr %keys, null
  br i1 %hk, label %uk, label %chk_v
uk:
  call i32 @sys_munmap(ptr %keys, i64 %bytes)
  br label %chk_v
chk_v:
  %hv = icmp ne ptr %vals, null
  br i1 %hv, label %uv, label %done
uv:
  call i32 @sys_munmap(ptr %vals, i64 %bytes)
  br label %done
done:
  store ptr null, ptr %p0, align 8
  store ptr null, ptr %p1, align 8
  store i64 0, ptr %p2, align 8
  ret void
}

define internal void @fpidx_put(ptr %m, i64 %fp, i64 %idx) {
entry:
  %p0 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 0
  %p1 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 1
  %p2 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 2
  %p3 = getelementptr inbounds %FpIdxMap, ptr %m, i32 0, i32 3
  %keys = load ptr, ptr %p0, align 8
  %vals = load ptr, ptr %p1, align 8
  %cap  = load i64, ptr %p2, align 8
  %cnt  = load i64, ptr %p3, align 8
  %cap_m1 = sub i64 %cap, 1
  %full = icmp sge i64 %cnt, %cap_m1
  br i1 %full, label %done, label %probe_init

probe_init:
  ; Encode fp == 0 as 1 (vals stores idx+1 so 0 means empty!)
  %nz_fp = icmp eq i64 %fp, 0
  %efp = select i1 %nz_fp, i64 1, i64 %fp
  %h = call i64 @hash_mix64(i64 %efp)
  %slot0 = and i64 %h, %cap_m1
  br label %probe

probe:
  %slot = phi i64 [ %slot0, %probe_init ], [ %slot_n, %step ]
  %vp = getelementptr inbounds i64, ptr %vals, i64 %slot
  %vv = load i64, ptr %vp, align 8
  %empty = icmp eq i64 %vv, 0
  br i1 %empty, label %insert, label %chk_eq

chk_eq:
  %kp = getelementptr inbounds i64, ptr %keys, i64 %slot
  %kv = load i64, ptr %kp, align 8
  %same = icmp eq i64 %kv, %efp
  br i1 %same, label %done, label %step

step:
  %s1 = add i64 %slot, 1
  %slot_n = and i64 %s1, %cap_m1
  br label %probe

insert:
  %kp_i = getelementptr inbounds i64, ptr %keys, i64 %slot
  store i64 %efp, ptr %kp_i, align 8
  %idx1 = add i64 %idx, 1
  store i64 %idx1, ptr %vp, align 8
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
  %cap_m1 = sub i64 %cap, 1
  %nz_fp = icmp eq i64 %fp, 0
  %efp = select i1 %nz_fp, i64 1, i64 %fp
  %h = call i64 @hash_mix64(i64 %efp)
  %slot0 = and i64 %h, %cap_m1
  br label %probe

probe:
  %slot = phi i64 [ %slot0, %entry ], [ %slot_n, %step ]
  %vp = getelementptr inbounds i64, ptr %vals, i64 %slot
  %vv = load i64, ptr %vp, align 8
  %empty = icmp eq i64 %vv, 0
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
  %up = getelementptr inbounds i64, ptr %edge_u, i64 %i
  %vp = getelementptr inbounds i64, ptr %edge_v, i64 %i
  %u = load i64, ptr %up, align 8
  %v = load i64, ptr %vp, align 8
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

  ; Check invariants on initial state
  %inv0 = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st0, ptr %violated_sym)
  %v0 = icmp eq i32 %inv0, 1
  br i1 %v0, label %sim_inv_viol, label %step_loop

step_loop:
  %step = phi i64 [ 1, %trace_loop ], [ %step_n, %step_cont ]
  %cur_st = phi ptr [ %st0, %trace_loop ], [ %nxt_copy, %step_cont ]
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
  br i1 %c_ok, label %step_chk_ac, label %trace_next

step_chk_ac:
  %has_ac = icmp ne ptr %ac_body, null
  br i1 %has_ac, label %do_sim_ac, label %step_copy

do_sim_ac:
  %acrc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %ac_body, ptr %cur_st, ptr %cand)
  %ac_ok = icmp eq i32 %acrc, 1
  br i1 %ac_ok, label %step_copy, label %trace_next

step_copy:
  %nxt_copy = call ptr @state_deep_copy_shared(ptr %state_arena, ptr %scratch_arena, ptr %cand)
  call i32 @buf_push_ptr(ptr %trace_buf, ptr %nxt_copy)
  %inv1 = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %nxt_copy, ptr %violated_sym)
  %v1 = icmp eq i32 %inv1, 1
  br i1 %v1, label %sim_inv_viol, label %step_cont

step_cont:
  %step_n = add i64 %step, 1
  br label %step_loop

trace_next:
  %ti_n = add i64 %ti, 1
  %t_more = icmp slt i64 %ti_n, %num_traces
  br i1 %t_more, label %trace_loop, label %sim_done

sim_inv_viol:
  %vsym = load i32, ptr %violated_sym, align 4
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  br label %sim_print_trace

sim_dl_viol:
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  br label %sim_print_trace

sim_print_trace:
  %sim_rc = phi i32 [ 12, %sim_inv_viol ], [ 11, %sim_dl_viol ]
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
  %b_null = icmp eq ptr %body, null
  br i1 %b_null, label %cont, label %chk_box

chk_box:
  %bk_p = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 0
  %bo_p = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 1
  %bk = load i32, ptr %bk_p, align 4
  %bo = load i32, ptr %bo_p, align 4
  ; AST_TEMPORAL = 46, UOP_BOX = 8
  %is_t = icmp eq i32 %bk, 46
  %is_b = icmp eq i32 %bo, 8
  %is_box = and i1 %is_t, %is_b
  br i1 %is_box, label %chk_inner, label %cont

chk_inner:
  %ip = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 5
  %inner = load ptr, ptr %ip, align 8
  %in_null = icmp eq ptr %inner, null
  br i1 %in_null, label %cont, label %chk_not_liveness

chk_not_liveness:
  %ik_p = getelementptr inbounds %AstNode, ptr %inner, i32 0, i32 0
  %io_p = getelementptr inbounds %AstNode, ptr %inner, i32 0, i32 1
  %ik = load i32, ptr %ik_p, align 4
  %io = load i32, ptr %io_p, align 4
  ; Skip []<>P (inner is AST_TEMPORAL=46) and [](P ~> Q) (AST_BINARY=11, BOP_LEADSTO=28)
  %is_in_temp = icmp eq i32 %ik, 46
  %is_bin = icmp eq i32 %ik, 11
  %is_lt = icmp eq i32 %io, 28
  %is_leadsto = and i1 %is_bin, %is_lt
  %skip = or i1 %is_in_temp, %is_leadsto
  br i1 %skip, label %cont, label %do_eval

do_eval:
  %p_u = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %p_u, align 8
  %rc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %inner, ptr %cur_st, ptr %nxt_st)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_u, align 8
  %passed = icmp eq i32 %rc, 1
  br i1 %passed, label %cont, label %chk_viol

chk_viol:
  %is_f = icmp eq i32 %rc, 0
  br i1 %is_f, label %violated, label %err

violated:
  store i32 %sym, ptr %out_sym, align 4
  ret i32 1

err:
  ret i32 -1

cont:
  %i_n = add i64 %i, 1
  %more = icmp slt i64 %i_n, %num
  br i1 %more, label %loop, label %ok

ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Helper: @checker_extract_fairness(ptr %mod, ptr %node, ptr %fair_arr, ptr %fair_cnt_p, i32 %depth)
; Recursively extracts WF_v(A) (op=10) and SF_v(A) (op=11) from SPECIFICATION.
; -----------------------------------------------------------------------------
define internal void @checker_extract_fairness(ptr %mod, ptr %node, ptr %fair_arr, ptr %fair_cnt_p, i32 %depth) {
entry:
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
  ]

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
  call void @checker_extract_fairness(ptr %mod, ptr %an, ptr %fair_arr, ptr %fair_cnt_p, i32 %d1)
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
  call void @checker_extract_fairness(ptr %mod, ptr %bc0, ptr %fair_arr, ptr %fair_cnt_p, i32 %d2)
  call void @checker_extract_fairness(ptr %mod, ptr %bc1, ptr %fair_arr, ptr %fair_cnt_p, i32 %d2)
  br label %done

k_ident:
  %iop = call ptr @module_find_op(ptr %mod, i32 %o)
  %iop_null = icmp eq ptr %iop, null
  br i1 %iop_null, label %done, label %ki_rec

ki_rec:
  %ibp = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %ib = load ptr, ptr %ibp, align 8
  %d3 = add i32 %depth, 1
  call void @checker_extract_fairness(ptr %mod, ptr %ib, ptr %fair_arr, ptr %fair_cnt_p, i32 %d3)
  br label %done

done:
  ret void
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
  %has_f = icmp sgt i32 %fair_cnt, 0
  br i1 %has_f, label %setup, label %is_fair

setup:
  %stut = alloca %AstNode, align 8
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
  br label %u_cont

e_loop:
  %ei = phi i64 [ %e_start, %u_loop ], [ %ei_n, %e_cont ]
  %u_en = phi i1 [ false, %u_loop ], [ %u_en_n, %e_cont ]
  %u_int = phi i1 [ %has_int, %u_loop ], [ %u_int_n, %e_cont ]
  %wp = getelementptr inbounds i64, ptr %adj_to, i64 %ei
  %w = load i64, ptr %wp, align 8
  %wst_p = getelementptr inbounds ptr, ptr %states_arr, i64 %w
  %wst = load ptr, ptr %wst_p, align 8

  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %su = load i64, ptr %p_su, align 8
  %arc = call i32 @eval_action_prop(ptr %scratch_arena, ptr %mod, ptr %stut, ptr %ust, ptr %wst)
  call void @eval_clear_state_cache()
  store i64 %su, ptr %p_su, align 8
  %act_ok = icmp eq i32 %arc, 1
  br i1 %act_ok, label %e_act_true, label %e_act_false

e_act_true:
  %in_p = getelementptr inbounds i8, ptr %in_scc, i64 %w
  %in_v = load i8, ptr %in_p, align 1
  %w_in = icmp ne i8 %in_v, 0
  %u_int_t = or i1 %u_int, %w_in
  br label %e_cont

e_act_false:
  br label %e_cont

e_cont:
  %u_en_n  = phi i1 [ true, %e_act_true ], [ %u_en, %e_act_false ]
  %u_int_n = phi i1 [ %u_int_t, %e_act_true ], [ %u_int, %e_act_false ]
  %ei_n = add i64 %ei, 1
  %e_more = icmp slt i64 %ei_n, %e_end
  br i1 %e_more, label %e_loop, label %u_after_e

u_after_e:
  br label %u_cont

u_cont:
  %u_en_fin  = phi i1 [ false, %u_no_e ], [ %u_en_n, %u_after_e ]
  %has_int_n = phi i1 [ %has_int, %u_no_e ], [ %u_int_n, %u_after_e ]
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
define internal void @checker_print_lasso(
    ptr %scratch_arena, ptr %mod, ptr %alias_body,
    ptr %states_arr, i64 %entry_idx,
    ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V) {
entry:
  ; 1. Print prefix from init to entry_idx via parent_idx
  %pref_buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %pref_buf, i64 4096)
  br label %p_walk

p_walk:
  %cur = phi i64 [ %entry_idx, %entry ], [ %par, %p_step ]
  %ok = icmp sge i64 %cur, 0
  br i1 %ok, label %p_step, label %p_print_init

p_step:
  call i32 @buf_push_i64(ptr %pref_buf, i64 %cur)
  %sp = getelementptr inbounds ptr, ptr %states_arr, i64 %cur
  %st = load ptr, ptr %sp, align 8
  %pp = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  %par = load i64, ptr %pp, align 8
  br label %p_walk

p_print_init:
  %pd_p = getelementptr inbounds %Buf, ptr %pref_buf, i32 0, i32 0
  %pl_p = getelementptr inbounds %Buf, ptr %pref_buf, i32 0, i32 1
  %pdata = load ptr, ptr %pd_p, align 8
  %pbytes = load i64, ptr %pl_p, align 8
  %plen = ashr i64 %pbytes, 3
  br label %p_loop

p_loop:
  %k = phi i64 [ 0, %p_print_init ], [ %k_n, %p_loop ]
  %prev = phi ptr [ null, %p_print_init ], [ %pst, %p_loop ]
  %r0 = sub i64 %plen, 1
  %pos = sub i64 %r0, %k
  %ip = getelementptr inbounds i64, ptr %pdata, i64 %pos
  %sidx = load i64, ptr %ip, align 8
  %psl = getelementptr inbounds ptr, ptr %states_arr, i64 %sidx
  %pst = load ptr, ptr %psl, align 8
  %snum = add i64 %k, 1
  call void @io_write_cstr(i32 1, ptr @.str_state_prefix)
  call void @io_write_i64(i32 1, i64 %snum)
  %is1 = icmp eq i64 %snum, 1
  %hdr = select i1 %is1, ptr @.str_state_init, ptr @.str_state_action
  call void @io_write_cstr(i32 1, ptr %hdr)
  call void @checker_print_state_fmt(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %prev, ptr %pst)
  call void @io_write_nl(i32 1)
  %k_n = add i64 %k, 1
  %pmore = icmp slt i64 %k_n, %plen
  br i1 %pmore, label %p_loop, label %print_back

print_back:
  ; Print "Back to state <plen>: <Action>\n"
  call void @io_write_cstr(i32 1, ptr @.str_back_to1)
  call void @io_write_i64(i32 1, i64 %plen)
  call void @io_write_cstr(i32 1, ptr @.str_back_to2)
  call void @buf_free(ptr %pref_buf)
  ret void
}

; -----------------------------------------------------------------------------
; Helper: @checker_check_liveness(...) -> i32 (0 = all pass, 13 = liveness violated)
; Builds CSR graph from (edge_u, edge_v), extracts WF/SF from SPECIFICATION,
; and checks []<>P, P ~> Q, <>P, <>[]P via Tarjan SCC + fairness!
; -----------------------------------------------------------------------------
define internal i32 @checker_check_liveness(
    ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %alias_body,
    ptr %states_arr, i64 %V,
    ptr %edge_u, ptr %edge_v, i64 %E) {
entry:
  %p_props = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 6
  %p_nprop = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %props   = load ptr, ptr %p_props, align 8
  %nprops  = load i64, ptr %p_nprop, align 8
  %has_p   = icmp sgt i64 %nprops, 0
  %has_v   = icmp sgt i64 %V, 0
  %do_live = and i1 %has_p, %has_v
  br i1 %do_live, label %build_csr, label %ret_ok

build_csr:
  ; Build CSR adjacency list in scratch_arena
  %p_su = getelementptr inbounds %Arena, ptr %scratch_arena, i32 0, i32 1
  %saved_u = load i64, ptr %p_su, align 8
  %v1 = add i64 %V, 1
  %v1_b8 = shl i64 %v1, 3
  %e_b8  = shl i64 %E, 3
  %adj_off = call ptr @arena_alloc(ptr %scratch_arena, i64 %v1_b8)
  %adj_cur = call ptr @arena_alloc(ptr %scratch_arena, i64 %v1_b8)
  %adj_to  = call ptr @arena_alloc(ptr %scratch_arena, i64 %e_b8)
  %has_e = icmp sgt i64 %E, 0
  br i1 %has_e, label %deg_loop, label %extract_fair

deg_loop:
  %di = phi i64 [ 0, %build_csr ], [ %di_n, %deg_loop ]
  %up = getelementptr inbounds i64, ptr %edge_u, i64 %di
  %u = load i64, ptr %up, align 8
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
  %fup = getelementptr inbounds i64, ptr %edge_u, i64 %fi
  %fvp = getelementptr inbounds i64, ptr %edge_v, i64 %fi
  %fu = load i64, ptr %fup, align 8
  %fv = load i64, ptr %fvp, align 8
  %cp = getelementptr inbounds i64, ptr %adj_cur, i64 %fu
  %pos = load i64, ptr %cp, align 8
  %pos1 = add i64 %pos, 1
  store i64 %pos1, ptr %cp, align 8
  %tp = getelementptr inbounds i64, ptr %adj_to, i64 %pos
  store i64 %fv, ptr %tp, align 8
  %fi_n = add i64 %fi, 1
  %fmore = icmp slt i64 %fi_n, %E
  br i1 %fmore, label %fill_loop, label %extract_fair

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
  call void @checker_extract_fairness(ptr %mod, ptr %sbody, ptr %fair_arr, ptr %fair_cnt_p, i32 0)
  br label %alloc_work

alloc_work:
  %fair_cnt = load i32, ptr %fair_cnt_p, align 4
  %v_b8 = shl i64 %V, 3
  %allow   = call ptr @arena_alloc(ptr %scratch_arena, i64 %V)
  %trigger = call ptr @arena_alloc(ptr %scratch_arena, i64 %V)
  %reach   = call ptr @arena_alloc(ptr %scratch_arena, i64 %V)
  %in_scc  = call ptr @arena_alloc(ptr %scratch_arena, i64 %V)
  %dfn     = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  %low     = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  %on_stk  = call ptr @arena_alloc(ptr %scratch_arena, i64 %V)
  %t_stk   = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  %scc_buf = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  %bfs_q   = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  %env     = alloca %Env, align 8
  %t_timer_p = alloca i64, align 8
  %t_top_p   = alloca i64, align 8
  %q_head_p  = alloca i64, align 8
  %q_tail_p  = alloca i64, align 8
  %c_sp_p    = alloca i64, align 8
  %call_u    = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  %call_e    = call ptr @arena_alloc(ptr %scratch_arena, i64 %v_b8)
  br label %prop_loop

prop_loop:
  %pri = phi i64 [ 0, %alloc_work ], [ %pri_n, %prop_cont ]
  %psp = getelementptr inbounds i32, ptr %props, i64 %pri
  %psym = load i32, ptr %psp, align 4
  %pop = call ptr @module_find_op(ptr %mod, i32 %psym)
  %pop_null = icmp eq ptr %pop, null
  br i1 %pop_null, label %prop_cont, label %prop_classify

prop_classify:
  %pbp = getelementptr inbounds %AstNode, ptr %pop, i32 0, i32 5
  %pbody = load ptr, ptr %pbp, align 8
  %pb_null = icmp eq ptr %pbody, null
  br i1 %pb_null, label %prop_cont, label %chk_kind

chk_kind:
  %pk_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 0
  %po_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 1
  %pk = load i32, ptr %pk_p, align 4
  %po = load i32, ptr %po_p, align 4
  ; Mode: 1 = []<>P, 2 = P ~> Q, 3 = <>P, 4 = <>[]P
  ; Check P ~> Q (AST_BINARY=11, BOP_LEADSTO=28)
  %is_b11 = icmp eq i32 %pk, 11
  %is_o28 = icmp eq i32 %po, 28
  %is_lt  = and i1 %is_b11, %is_o28
  br i1 %is_lt, label %mode_leadsto, label %chk_temp

mode_leadsto:
  %lt_p_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 5
  %lt_q_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 6
  %lt_p = load ptr, ptr %lt_p_p, align 8
  %lt_q = load ptr, ptr %lt_q_p, align 8
  br label %eval_pred_masks

chk_temp:
  %is_t46 = icmp eq i32 %pk, 46
  br i1 %is_t46, label %chk_temp_op, label %prop_cont

chk_temp_op:
  %c0_p = getelementptr inbounds %AstNode, ptr %pbody, i32 0, i32 5
  %c0 = load ptr, ptr %c0_p, align 8
  %c0_null = icmp eq ptr %c0, null
  br i1 %c0_null, label %prop_cont, label %chk_box_dia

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
  br i1 %is_ae, label %mode_ae, label %prop_cont

mode_ae:
  %ae_p_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %ae_p = load ptr, ptr %ae_p_p, align 8
  br label %eval_pred_masks

chk_dia:
  %is_dia = icmp eq i32 %po, 9
  br i1 %is_dia, label %chk_dia_inner, label %prop_cont

chk_dia_inner:
  %dk_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 0
  %do_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %dk = load i32, ptr %dk_p, align 4
  %do = load i32, ptr %do_p, align 4
  %di_t = icmp eq i32 %dk, 46
  %di_b = icmp eq i32 %do, 8
  %is_ea = and i1 %di_t, %di_b
  br i1 %is_ea, label %mode_ea, label %mode_ev

mode_ea:
  %ea_p_p = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 5
  %ea_p = load ptr, ptr %ea_p_p, align 8
  br label %eval_pred_masks

mode_ev:
  br label %eval_pred_masks

eval_pred_masks:
  %lmode = phi i32 [ 2, %mode_leadsto ], [ 1, %mode_ae ], [ 4, %mode_ea ], [ 3, %mode_ev ]
  %pred_p = phi ptr [ %lt_p, %mode_leadsto ], [ %ae_p, %mode_ae ], [ %ea_p, %mode_ea ], [ %c0, %mode_ev ]
  %pred_q = phi ptr [ %lt_q, %mode_leadsto ], [ null, %mode_ae ], [ null, %mode_ea ], [ null, %mode_ev ]

  ; Evaluate allow[u] and trigger[u] for every state u in 0..V-1
  br label %mask_loop

mask_loop:
  %mi = phi i64 [ 0, %eval_pred_masks ], [ %mi_n, %mask_cont ]
  %ms_p = getelementptr inbounds ptr, ptr %states_arr, i64 %mi
  %mst = load ptr, ptr %ms_p, align 8
  %msu = load i64, ptr %p_su, align 8
  call void @checker_init_env(ptr %env, ptr %mod, ptr %mst)
  %rp = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_p)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
  %p_true = icmp eq i32 %rp, 1

  %is_m2 = icmp eq i32 %lmode, 2
  br i1 %is_m2, label %mask_m2, label %mask_m134

mask_m2:
  call void @checker_init_env(ptr %env, ptr %mod, ptr %mst)
  %rq = call i32 @eval_bool(ptr %scratch_arena, ptr %env, ptr %pred_q)
  call void @eval_clear_state_cache()
  store i64 %msu, ptr %p_su, align 8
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
  ; For <>P (mode 3), trigger is initial state with !P; for <>[]P (mode 4), trigger is !P; for []<>P (mode 1), trigger is !P
  %is_m3 = icmp eq i32 %lmode, 3
  %ppar_p = getelementptr inbounds %State, ptr %mst, i32 0, i32 4
  %ppar = load i64, ptr %ppar_p, align 8
  %is_init_st = icmp slt i64 %ppar, 0
  %t3b = and i1 %is_init_st, %p_false
  %t134b = select i1 %is_m3, i1 %t3b, i1 %p_false
  %t134 = zext i1 %t134b to i8
  br label %mask_store

mask_store:
  %av = phi i8 [ %a2, %mask_m2 ], [ %a134, %mask_m134 ]
  %tv = phi i8 [ %t2, %mask_m2 ], [ %t134, %mask_m134 ]
  %ap = getelementptr inbounds i8, ptr %allow, i64 %mi
  %tp_m = getelementptr inbounds i8, ptr %trigger, i64 %mi
  %rp_m = getelementptr inbounds i8, ptr %reach, i64 %mi
  %df_p = getelementptr inbounds i64, ptr %dfn, i64 %mi
  %os_p = getelementptr inbounds i8, ptr %on_stk, i64 %mi
  store i8 %av, ptr %ap, align 1
  store i8 %tv, ptr %tp_m, align 1
  store i8 0, ptr %rp_m, align 1
  store i64 0, ptr %df_p, align 8
  store i8 0, ptr %os_p, align 1
  br label %mask_cont

mask_cont:
  %mi_n = add i64 %mi, 1
  %mmore = icmp slt i64 %mi_n, %V
  br i1 %mmore, label %mask_loop, label %compute_reach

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
  br i1 %r_more, label %r_bfs_pop, label %tarjan_start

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
  %rwp = getelementptr inbounds i64, ptr %adj_to, i64 %rei
  %rw = load i64, ptr %rwp, align 8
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
  store i64 0, ptr %t_timer_p, align 8
  store i64 0, ptr %t_top_p, align 8
  br label %t_root_loop

t_root_loop:
  %ru = phi i64 [ 0, %tarjan_start ], [ %ru_n, %t_root_cont ]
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
  %cwp = getelementptr inbounds i64, ptr %adj_to, i64 %ce
  %cw = load i64, ptr %cwp, align 8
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
  %ssz1 = add i64 %ssz, 1
  %done_pop = icmp eq i64 %x, %cu
  br i1 %done_pop, label %scc_analyze, label %scc_pop_loop

scc_analyze:
  ; Check if SCC is non-trivial (ssz > 1, OR self-loop, OR terminal state out_deg == 0)
  %gt1 = icmp sgt i64 %ssz1, 1
  br i1 %gt1, label %scc_chk_mode, label %scc_chk_single

scc_chk_single:
  ; Single node cu: check if terminal (out_deg == 0) or self-loop (cu -> cu)
  %s0_p = getelementptr inbounds i64, ptr %adj_off, i64 %cu
  %s1_p = getelementptr inbounds i64, ptr %adj_off, i64 %cu1
  %se_s = load i64, ptr %s0_p, align 8
  %se_e = load i64, ptr %s1_p, align 8
  %is_term = icmp eq i64 %se_s, %se_e
  br i1 %is_term, label %scc_chk_mode, label %scc_chk_self_loop

scc_chk_self_loop:
  %sli = phi i64 [ %se_s, %scc_chk_single ], [ %sli_n, %scc_sl_cont ]
  %slw_p = getelementptr inbounds i64, ptr %adj_to, i64 %sli
  %slw = load i64, ptr %slw_p, align 8
  %is_sl = icmp eq i64 %slw, %cu
  br i1 %is_sl, label %scc_chk_mode, label %scc_sl_cont

scc_sl_cont:
  %sli_n = add i64 %sli, 1
  %sl_m = icmp slt i64 %sli_n, %se_e
  br i1 %sl_m, label %scc_chk_self_loop, label %scc_clear

scc_chk_mode:
  ; Mode 1 ([]<>P): any fair non-trivial/terminal SCC in ~P violates!
  ; Mode 2 (P ~> Q) & Mode 3 (<>P): must have any_r1 == true!
  ; Mode 4 (<>[]P): must have any_t1 == true (some !P in SCC)!
  %is_m1 = icmp eq i32 %lmode, 1
  %is_m4c = icmp eq i32 %lmode, 4
  %cond_23 = select i1 %is_m4c, i1 %any_t1, i1 %any_r1
  %cond_ok = select i1 %is_m1, i1 true, i1 %cond_23
  br i1 %cond_ok, label %scc_chk_fair, label %scc_clear

scc_chk_fair:
  %fair_ok = call i32 @checker_scc_is_fair(
      ptr %scratch_arena, ptr %mod, ptr %states_arr,
      ptr %adj_off, ptr %adj_to,
      ptr %scc_buf, i64 %ssz1, ptr %in_scc,
      ptr %fair_arr, i32 %fair_cnt)
  %is_fair_v = icmp ne i32 %fair_ok, 0
  br i1 %is_fair_v, label %liveness_violated, label %scc_clear

liveness_violated:
  call void @checker_tool_start(i64 2116, i64 1)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop1)
  call void @checker_print_sym(i32 1, i32 %psym)
  call void @io_write_cstr(i32 1, ptr @.str_err_prop2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  call void @checker_print_lasso(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %states_arr, i64 %cu, ptr %adj_off, ptr %adj_to, ptr %in_scc, i64 %V)
  call void @checker_tool_end(i64 2116)
  store i64 %saved_u, ptr %p_su, align 8
  ret i32 13

scc_clear:
  %cli = phi i64 [ 0, %scc_chk_fair ], [ 0, %scc_chk_mode ], [ 0, %scc_sl_cont ], [ %cli_n, %scc_clear ]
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
  br i1 %ru_m, label %t_root_loop, label %prop_cont

prop_cont:
  %pri_n = add i64 %pri, 1
  %pr_m = icmp slt i64 %pri_n, %nprops
  br i1 %pr_m, label %prop_loop, label %done_ok

done_ok:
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
  %is_atom = icmp ne i32 %use_atomic, 0
  %orbit_bytes = shl i64 %g01n, 3
  %orbit_fps = call ptr @arena_alloc(ptr %scratch_arena, i64 %orbit_bytes)
  br i1 %is_min_mode, label %load_init_min, label %comb_i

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
  br i1 %is_min_mode, label %store_out_min, label %do_batch_ins

do_batch_ins:
  br i1 %is_atom, label %batch_atom, label %batch_seq

batch_atom:
  call void @fp_set_insert_batch_atomic(ptr %fpset, ptr %orbit_fps, i64 %g01n)
  br label %restore_ok

batch_seq:
  call void @fp_set_insert_batch(ptr %fpset, ptr %orbit_fps, i64 %g01n)
  br label %restore_ok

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
; Helper: @checker_par_claim_slab(ptr %ctrl, ptr %par_pool, ptr %out_arena) -> i32
; Claims a 4 MB MAP_SHARED slab from ctrl->pool_used into out_arena.
; Returns 0 on success, -1 on OOM.
; -----------------------------------------------------------------------------
define internal i32 @checker_par_claim_slab(ptr %ctrl, ptr %par_pool, ptr %out_arena) {
entry:
  %p_pool_used = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 7
  %off = atomicrmw add ptr %p_pool_used, i64 4194304 monotonic, align 8
  %end = add i64 %off, 4194304
  %oom = icmp sgt i64 %end, 268435456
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
  br i1 %ncs_pass, label %chk_ac, label %cont_ok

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
  br i1 %ac_pass, label %chk_act_props, label %cont_ok

chk_act_props:
  %hprp = load i32, ptr %p_hprp, align 4
  %do_ap = icmp ne i32 %hprp, 0
  br i1 %do_ap, label %do_act_props, label %chk_fp

do_act_props:
  %vsym_ap = load ptr, ptr %p_vsym, align 8
  %ap_rc = call i32 @checker_check_action_props(ptr %sc, ptr %mod, ptr %cfg, ptr %cur_st, ptr %nxt_st, ptr %vsym_ap)
  %ap_viol = icmp eq i32 %ap_rc, 1
  br i1 %ap_viol, label %stop_act_prop, label %chk_fp

chk_fp:
  %view_body = load ptr, ptr %p_view, align 8
  %has_view = icmp ne ptr %view_body, null
  br i1 %has_view, label %fp_view, label %chk_fp_sym

fp_view:
  %nfp_v = call i64 @checker_eval_view_fp(ptr %sc, ptr %mod, ptr %view_body, ptr %nxt_st)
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
  br i1 %rec_g, label %rec_self_edge, label %cont_ok

rec_self_edge:
  %eu_s = load ptr, ptr %p_eu, align 8
  %ev_s = load ptr, ptr %p_ev, align 8
  call i32 @buf_push_i64(ptr %eu_s, i64 %head)
  call i32 @buf_push_i64(ptr %ev_s, i64 %head)
  br label %cont_ok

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
  br i1 %rec_g, label %rec_dup_edge, label %cont_ok

rec_dup_edge:
  %dup_idx = call i64 @fpidx_get(ptr %fmap, i64 %nfp)
  %dup_ok = icmp sge i64 %dup_idx, 0
  br i1 %dup_ok, label %do_rec_dup, label %cont_ok

do_rec_dup:
  %eu_d = load ptr, ptr %p_eu, align 8
  %ev_d = load ptr, ptr %p_ev, align 8
  call i32 @buf_push_i64(ptr %eu_d, i64 %head)
  call i32 @buf_push_i64(ptr %ev_d, i64 %dup_idx)
  br label %cont_ok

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

  ; Record new state & edge in graph if enabled
  br i1 %rec_g, label %rec_new_edge, label %chk_invs

rec_new_edge:
  call void @fpidx_put(ptr %fmap, i64 %nfp, i64 %sd0)
  %eu_n = load ptr, ptr %p_eu, align 8
  %ev_n = load ptr, ptr %p_ev, align 8
  call i32 @buf_push_i64(ptr %eu_n, i64 %head)
  call i32 @buf_push_i64(ptr %ev_n, i64 %sd0)
  br label %chk_invs

chk_invs:
  %vsym_p = load ptr, ptr %p_vsym, align 8
  %inv_rc = call i32 @checker_check_invariants(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_perm, ptr %vsym_p)
  %inv_viol = icmp eq i32 %inv_rc, 1
  br i1 %inv_viol, label %on_inv_viol, label %chk_inv_err

on_inv_viol:
  %ct_f = load i32, ptr @g_continue, align 4
  %do_cont = icmp ne i32 %ct_f, 0
  br i1 %do_cont, label %cont_inv_viol, label %stop_12

cont_inv_viol:
  %vs_c = load i32, ptr %vsym_p, align 4
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vs_c)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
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
  br i1 %inv_err, label %stop_76, label %cont_ok

cont_ok:
  ret i32 0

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
  %ap_d0 = load i64, ptr %ap_dp, align 8
  %ap_d1 = add i64 %ap_d0, 1
  store i64 %ap_d1, ptr %ap_dp, align 8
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
  br i1 %ncs_pass, label %dedup, label %cont_ok

dedup:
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
  %nfp = phi i64 [ %nfp_c, %fp_canon ], [ %nfp_r, %fp_raw ]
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
  %do_orbit_sym = and i1 %has_sym, %is_canon
  ; Wait: do orbit sym only when has_sym && !is_canon!
  %not_canon = xor i1 %is_canon, true
  %use_orbit = and i1 %has_sym, %not_canon
  br i1 %use_orbit, label %sym_ins, label %nosym_ins

nosym_ins:
  %ins_ns = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %nfp)
  %ins_ns_oom = icmp slt i32 %ins_ns, 0
  br i1 %ins_ns_oom, label %w_oom, label %ns_chk

ns_chk:
  %ns_new = icmp eq i32 %ins_ns, 1
  br i1 %ns_new, label %copy_state, label %cont_ok

sym_ins:
  %pa = load ptr, ptr %p_pa, align 8
  %la = load ptr, ptr %p_la, align 8
  %ll = load i32, ptr %p_ll, align 4
  %mo = load i32, ptr %p_mo, align 4
  %cfp_orb = call i64 @checker_par_canon_fp(ptr %sc, ptr %nxt_st, i64 %nfp, ptr %pa, ptr %la, i32 %ll, i32 %mo, ptr %sf, i64 %np)
  %ins_c = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %cfp_orb)
  %ins_c_oom = icmp slt i32 %ins_c, 0
  br i1 %ins_c_oom, label %w_oom, label %c_chk

c_chk:
  %c_new = icmp eq i32 %ins_c, 1
  br i1 %c_new, label %fill_orbit, label %cont_ok

fill_orbit:
  %ins_raw = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %nfp)
  %orb_rc = call i32 @checker_insert_orbit(ptr %sc, ptr %fpset, ptr %nxt_st, ptr %pa, ptr %la, i32 %ll, i32 %mo, ptr %sf, i64 %np, i32 1)
  %orb_oom = icmp slt i32 %orb_rc, 0
  br i1 %orb_oom, label %w_oom, label %copy_state

copy_state:
  %wa = load ptr, ptr %p_wa, align 8
  %wa_p1 = getelementptr inbounds %Arena, ptr %wa, i32 0, i32 1
  %wa_used = load i64, ptr %wa_p1, align 8
  %need_refill = icmp sgt i64 %wa_used, 3670016
  br i1 %need_refill, label %refill_slab, label %do_copy

refill_slab:
  %ppool = load ptr, ptr %p_pool, align 8
  %r_rc = call i32 @checker_par_claim_slab(ptr %ctrl, ptr %ppool, ptr %wa)
  %r_oom = icmp slt i32 %r_rc, 0
  br i1 %r_oom, label %w_oom, label %do_copy

do_copy:
  %nxt_perm = call ptr @state_deep_copy_shared(ptr %wa, ptr %sc, ptr %nxt_st)
  %np_null = icmp eq ptr %nxt_perm, null
  br i1 %np_null, label %w_oom, label %store_perm

store_perm:
  %nd64 = load i64, ptr %p_nd64, align 8
  %nd32 = trunc i64 %nd64 to i32
  %gidx = load i64, ptr %p_gidx, align 8
  %p_nfp = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 3
  store i64 %nfp, ptr %p_nfp, align 8
  %p_nd  = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 2
  store i32 %nd32, ptr %p_nd, align 4
  %p_npf = getelementptr inbounds %State, ptr %nxt_perm, i32 0, i32 4
  store i64 %gidx, ptr %p_npf, align 8

  %p_ocnt = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 2
  %oidx = atomicrmw add ptr %p_ocnt, i64 1 monotonic, align 8
  %out_full = icmp sge i64 %oidx, 262144
  br i1 %out_full, label %w_oom, label %store_out

store_out:
  %out_states = load ptr, ptr %p_out, align 8
  %out_slot = getelementptr inbounds ptr, ptr %out_states, i64 %oidx
  store ptr %nxt_perm, ptr %out_slot, align 8

  %vsym_p = load ptr, ptr %p_vsym, align 8
  %ninv_rc = call i32 @checker_check_invariants(ptr %sc, ptr %mod, ptr %cfg, ptr %nxt_perm, ptr %vsym_p)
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

w_oom:
  %p_ecoom = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
  %eoom = cmpxchg ptr %p_ecoom, i32 0, i32 152 acq_rel monotonic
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

  %p_next_idx   = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 0
  %p_gen_count  = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 1
  %p_err_code   = getelementptr inbounds %ParCtrl, ptr %ctrl, i32 0, i32 3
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
  %has_err = icmp ne i32 %cur_err, 0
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
  %b_gt16 = icmp sgt i64 %b1, 16
  %batch_sz = select i1 %b_gt16, i64 16, i64 %b1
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
  %b_has_err = icmp ne i32 %b_err, 0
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
  %old_g = atomicrmw add ptr %p_gen_count, i64 %lgen monotonic, align 8
  br label %chk_ne_rc

chk_ne_rc:
  %ne_err = icmp slt i64 %n_succ, 0
  br i1 %ne_err, label %w_err_75, label %chk_deadlock

chk_deadlock:
  %zero_s = icmp eq i64 %n_succ, 0
  br i1 %zero_s, label %chk_dl, label %batch_next

chk_dl:
  %dl_en = icmp ne i32 %check_deadlock, 0
  br i1 %dl_en, label %w_deadlock, label %batch_next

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
  %slab_rc = call i32 @checker_par_claim_slab(ptr %ctrl, ptr %par_pool, ptr %w_out_arena)
  %slab_err = icmp slt i32 %slab_rc, 0
  br i1 %slab_err, label %exit_worker, label %loop_init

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

; -----------------------------------------------------------------------------
; Exported: @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg) -> i32
; -----------------------------------------------------------------------------
define i32 @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg) {
entry:
  ; Scratch arena (256 MB demand-paged mmap) reset after every BFS state expansion
  %scratch_arena = alloca %Arena, align 8
  %sc_rc = call i32 @arena_init(ptr %scratch_arena, i64 268435456)
  %sc_err = icmp slt i32 %sc_rc, 0
  br i1 %sc_err, label %err_oom_no_scratch, label %check_assumes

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
  br i1 %assume_fail, label %ret_assume_err, label %resolve_spec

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
  call void @io_write_cstr(i32 2, ptr @.str_err_no_spec)
  call void @io_flush_all()
  ret i32 151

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
  %init_node = load ptr, ptr %init_node_p, align 8
  %next_node = load ptr, ptr %next_node_p, align 8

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
  br i1 %do_sim, label %run_sim_mode, label %bfs_alloc_locals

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
  %seq_cb_ctx = alloca %SeqCbCtx, align 8
  %states_buf = alloca %Buf, align 8
  %sym_buf = alloca %Buf, align 8
  %fpidx_map = alloca %FpIdxMap, align 8
  %edge_u_buf = alloca %Buf, align 8
  %edge_v_buf = alloca %Buf, align 8
  %first_err_p = alloca i32, align 4
  %violated_sym = alloca i32, align 4
  %lut_len_p = alloca i32, align 4
  %model_only_p = alloca i32, align 4
  %sym_factor = alloca %SymFactor, align 8
  %pids_arr = alloca [16 x i32], align 4
  %par_ctrl_p  = alloca ptr, align 8
  %par_front_p = alloca ptr, align 8
  %par_out_p   = alloca ptr, align 8
  %par_pool_p  = alloca ptr, align 8
  %err_st_idx_p = alloca i64, align 8
  %workers_forked_p = alloca i32, align 4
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
  store i32 0, ptr %model_only_p, align 4
  %num_perms = call i64 @checker_build_sym_group(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %sym_buf)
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
  %record_graph = or i1 %has_props, %has_dot
  %diskfp_path = load ptr, ptr @g_diskfp_path, align 8
  %has_diskfp = icmp ne ptr %diskfp_path, null
  %cont_flag  = load i32, ptr @g_continue, align 4
  %has_cont   = icmp ne i32 %cont_flag, 0
  %has_ac_f   = icmp ne ptr %ac_body, null
  %has_view_f = icmp ne ptr %view_body, null
  %fseq1 = or i1 %record_graph, %has_diskfp
  %fseq2 = or i1 %fseq1, %has_cont
  %fseq3 = or i1 %fseq2, %has_ac_f
  %force_seq = or i1 %fseq3, %has_view_f
  %not_fseq = xor i1 %force_seq, true

  %workers = load i32, ptr @g_workers, align 4
  %no_trace = load i32, ptr @g_no_trace, align 4
  %w_gt1 = icmp sgt i32 %workers, 1
  %is_par = and i1 %w_gt1, %not_fseq
  %not_par = xor i1 %is_par, true
  %nt_flag = icmp ne i32 %no_trace, 0
  %nt_ok = and i1 %nt_flag, %not_par
  %use_pingpong = and i1 %nt_ok, %not_fseq
  %use_pp_i32 = zext i1 %use_pingpong to i32
  %use_atomic = zext i1 %is_par to i32
  %dst_state_arena0 = select i1 %is_par, ptr %parent_w_arena, ptr %state_arena
  %dst_state_arena = select i1 %use_pingpong, ptr %ping_arena, ptr %dst_state_arena0
  store ptr %dst_state_arena, ptr %cur_dst_arena_p, align 8
  store ptr %ping_arena, ptr %cur_old_arena_p, align 8
  store i64 0, ptr %level_end_p, align 8
  br i1 %record_graph, label %init_graph_structs, label %chk_pp_init

init_graph_structs:
  call i32 @fpidx_init(ptr %fpidx_map, i64 65536)
  call i32 @buf_init(ptr %edge_u_buf, i64 32768)
  call i32 @buf_init(ptr %edge_v_buf, i64 32768)
  br label %chk_pp_init

chk_pp_init:
  br i1 %use_pingpong, label %init_ping_pong, label %chk_par_init

init_ping_pong:
  %ping_rc = call i32 @arena_init(ptr %ping_arena, i64 134217728)
  %ping_err = icmp slt i32 %ping_rc, 0
  br i1 %ping_err, label %err_oom_early, label %init_pong

init_pong:
  %pong_rc = call i32 @arena_init(ptr %pong_arena, i64 134217728)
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
  %shared_fpset = getelementptr inbounds i8, ptr %pctrl, i64 128
  store ptr %shared_fpset, ptr %fpset_p, align 8
  %fp_rc_par = call i32 @fp_set_init_shared(ptr %shared_fpset, i64 1048576)
  %fp_err_par = icmp slt i32 %fp_rc_par, 0
  br i1 %fp_err_par, label %err_oom_early, label %alloc_par_front

alloc_par_front:
  %pfront = call ptr @sys_mmap_shared(i64 2097152)
  %pfront_null = icmp eq ptr %pfront, null
  br i1 %pfront_null, label %err_oom_fp, label %alloc_par_out

alloc_par_out:
  store ptr %pfront, ptr %par_front_p, align 8
  %pout = call ptr @sys_mmap_shared(i64 2097152)
  %pout_null = icmp eq ptr %pout, null
  br i1 %pout_null, label %err_oom_fp, label %alloc_par_pool

alloc_par_pool:
  store ptr %pout, ptr %par_out_p, align 8
  %ppool = call ptr @sys_mmap_shared(i64 268435456)
  %ppool_null = icmp eq ptr %ppool, null
  br i1 %ppool_null, label %err_oom_fp, label %init_parent_slab

init_parent_slab:
  store ptr %ppool, ptr %par_pool_p, align 8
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
  %next_list     = alloca %StateList, align 8
  store i64 0, ptr %states_gen_p, align 8
  store i64 0, ptr %distinct_p, align 8
  store i64 0, ptr %max_depth_p, align 8
  store i64 0, ptr %head_p, align 8

  ; Load config flags we need repeatedly
  %p_deadlock = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  %check_deadlock = load i32, ptr %p_deadlock, align 4
  %p_max_depth_cfg = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %cfg_max_depth = load i64, ptr %p_max_depth_cfg, align 8

  call void @io_write_cstr(i32 1, ptr @.str_computing_init)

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
  %init_items = load ptr, ptr %il_p0, align 8
  %init_len   = load i64, ptr %il_p1, align 8
  %has_init_states = icmp sgt i64 %init_len, 0
  br i1 %has_init_states, label %init_loop, label %init_done

init_loop:
  %ii = phi i64 [ 0, %process_init_check ], [ %ii_next, %init_cont ]
  %st_slot = getelementptr inbounds ptr, ptr %init_items, i64 %ii
  %st = load ptr, ptr %st_slot, align 8

  ; Check state constraints on initial state
  %cs_rc = call i32 @checker_check_constraints(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st)
  %cs_err = icmp slt i32 %cs_rc, 0
  br i1 %cs_err, label %exit_75, label %init_cs_ok

init_cs_ok:
  %cs_pass = icmp eq i32 %cs_rc, 1
  br i1 %cs_pass, label %init_fp, label %init_cont

init_fp:
  br i1 %has_view_f, label %init_fp_view, label %init_fp_sym

init_fp_view:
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
  %ins_a = call i32 @fp_set_insert_atomic(ptr %fpset, i64 %fp)
  br label %init_fp_chk

init_fp_seq:
  %ins_s = call i32 @fp_set_insert(ptr %fpset, i64 %fp)
  br label %init_fp_chk

init_fp_chk:
  %ins = phi i32 [ %ins_a, %init_fp_atom ], [ %ins_s, %init_fp_seq ]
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
  %g0 = load i64, ptr %states_gen_p, align 8
  %g1 = add i64 %g0, 1
  store i64 %g1, ptr %states_gen_p, align 8
  store i64 %g1, ptr @g_stat_generated, align 8

  %d0 = load i64, ptr %distinct_p, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %distinct_p, align 8
  store i64 %d1, ptr @g_stat_distinct, align 8
  store i64 1, ptr %max_depth_p, align 8
  store i64 1, ptr @g_stat_diameter, align 8
  store i64 1, ptr @g_stat_level, align 8
  br i1 %record_graph, label %init_put_fmap, label %init_chk_invs

init_put_fmap:
  call void @fpidx_put(ptr %fpidx_map, i64 %fp, i64 %d0)
  br label %init_chk_invs

init_chk_invs:
  ; Check invariants on initial state (using scratch_arena)
  %inv_rc = call i32 @checker_check_invariants(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %st_perm, ptr %violated_sym)
  %inv_viol = icmp eq i32 %inv_rc, 1
  br i1 %inv_viol, label %init_inv_violated, label %init_inv_check_err

init_inv_check_err:
  %inv_err = icmp slt i32 %inv_rc, 0
  br i1 %inv_err, label %exit_76, label %init_cont

init_inv_violated:
  %vsym_init = load i32, ptr %violated_sym, align 4
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym_init)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  %p_sb_data_i = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %sb_data_i = load ptr, ptr %p_sb_data_i, align 8
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_data_i, i64 %d0)
  br i1 %has_cont, label %init_inv_cont, label %init_inv_stop

init_inv_cont:
  %ife0 = load i32, ptr %first_err_p, align 4
  %ino_fe = icmp eq i32 %ife0, 0
  %ife1 = select i1 %ino_fe, i32 12, i32 %ife0
  store i32 %ife1, ptr %first_err_p, align 4
  br label %init_cont

init_inv_stop:
  call void @checker_print_stats(i64 %g1, i64 %d1, i64 %d1, i64 1)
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
  %init_pctrl = load ptr, ptr %par_ctrl_p, align 8
  %init_ppool = load ptr, ptr %par_pool_p, align 8
  %fmap_ptr = select i1 %record_graph, ptr %fpidx_map, ptr null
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
  br label %bfs_loop

; -----------------------------------------------------------------------------
; Main BFS Loop
; -----------------------------------------------------------------------------
bfs_loop:
  %head = load i64, ptr %head_p, align 8
  %cur_dist = load i64, ptr %distinct_p, align 8
  %bfs_more = icmp slt i64 %head, %cur_dist
  br i1 %bfs_more, label %bfs_dispatch, label %bfs_complete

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
  %swi_next = add i64 %swi, 1
  %spawn_more = icmp slt i64 %swi_next, %w_sub1
  br i1 %spawn_more, label %spawn_loop, label %spawn_done

spawn_done:
  store i32 1, ptr %workers_forked_p, align 4
  br label %par_publish

par_publish:

  ; Publish current frontier slice into MAP_SHARED par_front_states
  %front_src = getelementptr inbounds ptr, ptr %sb_data_par, i64 %head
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

  ; Wait for all W - 1 persistent workers to complete this level
  %need_done32 = sub i32 %workers, 1
  %need_done = sext i32 %need_done32 to i64
  br label %barrier_spin

barrier_spin:
  %cur_done = load atomic i64, ptr %pc_dcnt acquire, align 8
  %all_done = icmp sge i64 %cur_done, %need_done
  br i1 %all_done, label %par_collect, label %barrier_yield

barrier_yield:
  call void @sys_sched_yield()
  br label %barrier_spin

par_collect:
  ; Accumulate generated state count
  %pgen = load i64, ptr %pc_gen, align 8
  %g_old = load i64, ptr %states_gen_p, align 8
  %g_new = add i64 %g_old, %pgen
  store i64 %g_new, ptr %states_gen_p, align 8

  ; Append all newly discovered states from par_out_states into states_buf
  %ocnt = load i64, ptr %pc_ocnt, align 8
  %err_st_ptr = load ptr, ptr %pc_est, align 8
  store i64 -1, ptr %err_st_idx_p, align 8
  %has_out = icmp sgt i64 %ocnt, 0
  br i1 %has_out, label %collect_loop, label %par_check_err

collect_loop:
  %oi = phi i64 [ 0, %par_collect ], [ %oi_next, %collect_cont ]
  %oslot = getelementptr inbounds ptr, ptr %po, i64 %oi
  %ost = load ptr, ptr %oslot, align 8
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
  store i64 %cur_dist, ptr %head_p, align 8
  br label %bfs_loop

par_handle_err:
  %is_e12 = icmp eq i32 %ecode, 12
  br i1 %is_e12, label %par_err_12, label %par_chk_11

par_err_12:
  %pe_sym = load i32, ptr %pc_esym, align 4
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %pe_sym)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  %sb_d12 = load ptr, ptr %p_sb_data_par, align 8
  %est_idx = load i64, ptr %err_st_idx_p, align 8
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %sb_d12, i64 %est_idx)
  %p12_g = load i64, ptr %states_gen_p, align 8
  %p12_d = load i64, ptr %distinct_p, align 8
  %p12_m = load i64, ptr %max_depth_p, align 8
  %p12_q = sub i64 %p12_d, %cur_dist
  call void @checker_print_stats(i64 %p12_g, i64 %p12_d, i64 %p12_q, i64 %p12_m)
  br label %exit_12

par_chk_11:
  %is_e11 = icmp eq i32 %ecode, 11
  br i1 %is_e11, label %par_err_11, label %par_chk_75

par_err_11:
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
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
  br i1 %skip_depth, label %bfs_advance, label %bfs_check_next_node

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
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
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
  call void @io_write_cstr(i32 1, ptr @.str_err_actprop1)
  call void @checker_print_sym(i32 1, i32 %vsym_ap_v)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  %ap_sd1 = load i64, ptr %distinct_p, align 8
  %ap_sd0 = sub i64 %ap_sd1, 1
  %ap_sg1 = load i64, ptr %states_gen_p, align 8
  %ap_md1 = load i64, ptr %max_depth_p, align 8
  %ap_sbd = load ptr, ptr %p_sb_data, align 8
  call void @checker_print_trace(ptr %scratch_arena, ptr %mod, ptr %alias_body, ptr %ap_sbd, i64 %ap_sd0)
  %ap_vh1 = add i64 %head, 1
  %ap_qleft = sub i64 %ap_sd1, %ap_vh1
  call void @checker_print_stats(i64 %ap_sg1, i64 %ap_sd1, i64 %ap_qleft, i64 %ap_md1)
  br label %exit_12

succ_inv_violated:
  %vsym_s = load i32, ptr %violated_sym, align 4
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym_s)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  %sd1_v = load i64, ptr %distinct_p, align 8
  %sd0_v = sub i64 %sd1_v, 1
  %sg1_v = load i64, ptr %states_gen_p, align 8
  %md1_v = load i64, ptr %max_depth_p, align 8
  %sb_data_v = load ptr, ptr %p_sb_data, align 8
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
  %vqleft = sub i64 %sd1_v, %vh1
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
  %fin_gen   = load i64, ptr %states_gen_p, align 8
  %fin_dist  = load i64, ptr %distinct_p, align 8
  %fin_depth = load i64, ptr %max_depth_p, align 8
  %p_sb_fin  = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %sb_fin    = load ptr, ptr %p_sb_fin, align 8
  %eu_fin    = load ptr, ptr %eu0, align 8
  %ev_fin    = load ptr, ptr %ev0, align 8
  %eu_bytes  = load i64, ptr %eu1, align 8
  %num_edges = ashr i64 %eu_bytes, 3

  ; 1. Dump Graphviz DOT state graph if -dump dot <file> was specified
  br i1 %has_dot, label %do_dump_dot, label %chk_liveness_step

do_dump_dot:
  call void @checker_dump_dot_file(ptr %dump_dot_path, i64 %fin_dist, ptr %eu_fin, ptr %ev_fin, i64 %num_edges)
  br label %chk_liveness_step

chk_liveness_step:
  ; 2. Run liveness / temporal SCC checker if PROPERTY directives are present
  br i1 %has_props, label %do_liveness_step, label %chk_postcond_step

do_liveness_step:
  call void @arena_reset(ptr %scratch_arena)
  %live_rc = call i32 @checker_check_liveness(ptr %scratch_arena, ptr %mod, ptr %cfg, ptr %alias_body, ptr %sb_fin, i64 %fin_dist, ptr %eu_fin, ptr %ev_fin, i64 %num_edges)
  %live_viol = icmp eq i32 %live_rc, 13
  br i1 %live_viol, label %liveness_failed, label %chk_postcond_step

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
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_10

chk_continue_err:
  ; 4. If -continue recorded an earlier violation, print stats and return that error code
  %fin_ferr = load i32, ptr %first_err_p, align 4
  %had_ferr = icmp ne i32 %fin_ferr, 0
  br i1 %had_ferr, label %exit_first_err, label %bfs_print_success

exit_first_err:
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  br label %exit_cleanup

bfs_print_success:
  call void @checker_tool_start(i64 2186, i64 0)
  call void @io_write_cstr(i32 1, ptr @.str_completed)
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  call void @checker_tool_end(i64 2186)
  br label %exit_cleanup

exit_10:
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

exit_oom:
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  br label %exit_cleanup

exit_cleanup:
  %ret_code = phi i32 [ 0, %bfs_print_success ], [ %fin_ferr, %exit_first_err ], [ 10, %exit_10 ], [ 11, %exit_11 ], [ 12, %exit_12 ], [ 13, %exit_13 ], [ 75, %exit_75 ], [ 76, %exit_76 ], [ 152, %exit_oom ]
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
  call i32 @sys_munmap(ptr %c_pfront, i64 2097152)
  br label %chk_pout

chk_pout:
  %c_pout = load ptr, ptr %par_out_p, align 8
  %has_pout = icmp ne ptr %c_pout, null
  br i1 %has_pout, label %unmap_pout, label %chk_ppool

unmap_pout:
  call i32 @sys_munmap(ptr %c_pout, i64 2097152)
  br label %chk_ppool

chk_ppool:
  %c_ppool = load ptr, ptr %par_pool_p, align 8
  %has_ppool = icmp ne ptr %c_ppool, null
  br i1 %has_ppool, label %unmap_ppool, label %final_free

unmap_ppool:
  call i32 @sys_munmap(ptr %c_ppool, i64 268435456)
  br label %final_free

final_free:
  call void @io_flush_all()
  ret i32 %ret_code
}
