; =============================================================================
; IronTLA Model Checker (src/checker.ll)
; =============================================================================
; Pure no_std LLVM IR implementation of TLC-compatible BFS model checking:
;   - 64-bit fingerprint deduplication via @fp_set_*
;   - Growable BFS state array with parent-index shortest trace reconstruction
;   - ASSUME, INVARIANT, CONSTRAINT, depth limit, and deadlock checking
;   - Exact TLC counters (states_generated, distinct_states, depth) & output
; =============================================================================

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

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

; -----------------------------------------------------------------------------
; External Runtime & Cross-Module Declarations
; -----------------------------------------------------------------------------
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_i64(ptr, i64)
declare i32  @buf_push_ptr(ptr, ptr)
declare void @buf_free(ptr)

declare i32  @fp_set_init(ptr, i64)
declare i32  @fp_set_insert(ptr, i64)
declare void @fp_set_free(ptr)

declare ptr  @intern_get_str(i32, ptr)

declare void @io_write_str(i32, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()

declare ptr  @module_find_op(ptr, i32)

declare i64  @state_fp(ptr)
declare i64  @state_permute_fp(ptr, ptr, ptr)
declare void @state_print(ptr, ptr)
declare i64  @val_fp(ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare ptr  @val_perm_compose(ptr, ptr, ptr)

declare ptr  @eval_expr(ptr, ptr, ptr)
declare i32  @eval_bool(ptr, ptr, ptr)
declare i32  @eval_init(ptr, ptr, ptr, ptr)
declare i32  @eval_next(ptr, ptr, ptr, ptr, ptr)
declare i32  @eval_resolve_spec(ptr, i32, ptr, ptr)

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
define internal void @checker_print_trace(ptr %mod, ptr %states_arr, i64 %target_idx) {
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
  call void @state_print(ptr %mod, ptr %s_ptr)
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
; Helper: @checker_canonical_fp(ptr %state_arena, ptr %st,
;                               ptr %perms_arr, i64 %num_perms) -> i64
; Computes canonical state fingerprint: min_{p in sym_group} state_permute_fp
; (unsigned ult), starting from state_fp(st).
; -----------------------------------------------------------------------------
define internal i64 @checker_canonical_fp(ptr %state_arena, ptr %st, ptr %perms_arr, i64 %num_perms) {
entry:
  %fp0 = call i64 @state_fp(ptr %st)
  %has_sym = icmp sgt i64 %num_perms, 0
  br i1 %has_sym, label %loop, label %ret_fp0

ret_fp0:
  ret i64 %fp0

loop:
  %i = phi i64 [ 0, %entry ], [ %i_next, %loop ]
  %min_fp = phi i64 [ %fp0, %entry ], [ %new_min, %loop ]
  %p_slot = getelementptr inbounds ptr, ptr %perms_arr, i64 %i
  %perm = load ptr, ptr %p_slot, align 8
  %pfp = call i64 @state_permute_fp(ptr %state_arena, ptr %st, ptr %perm)
  %is_lt = icmp ult i64 %pfp, %min_fp
  %new_min = select i1 %is_lt, i64 %pfp, i64 %min_fp
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %num_perms
  br i1 %more, label %loop, label %done

done:
  ret i64 %new_min
}

; -----------------------------------------------------------------------------
; Exported: @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg) -> i32
; -----------------------------------------------------------------------------
define i32 @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg) {
entry:
  ; 1. Check ASSUME statements before exploration
  %assume_rc = call i32 @checker_check_assumes(ptr %state_arena, ptr %mod)
  %assume_fail = icmp ne i32 %assume_rc, 0
  br i1 %assume_fail, label %ret_assume_err, label %resolve_spec

ret_assume_err:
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
  call void @io_write_cstr(i32 2, ptr @.str_err_no_spec)
  call void @io_flush_all()
  ret i32 151

lookup_init:
  %init_op = call ptr @module_find_op(ptr %mod, i32 %init_sym)
  %init_missing = icmp eq ptr %init_op, null
  br i1 %init_missing, label %err_no_init, label %set_init_node

err_no_init:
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

  %fpset = alloca %FpSet, align 8
  %states_buf = alloca %Buf, align 8
  %sym_buf = alloca %Buf, align 8
  %violated_sym = alloca i32, align 4
  store i32 0, ptr %violated_sym, align 4
  ; Zero-init sym_buf so buf_free is always safe
  %sym_b0 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 0
  %sym_b1 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 1
  %sym_b2 = getelementptr inbounds %Buf, ptr %sym_buf, i32 0, i32 2
  store ptr null, ptr %sym_b0, align 8
  store i64 0, ptr %sym_b1, align 8
  store i64 0, ptr %sym_b2, align 8

  %fp_rc = call i32 @fp_set_init(ptr %fpset, i64 4096)
  %fp_err = icmp slt i32 %fp_rc, 0
  br i1 %fp_err, label %err_oom_early, label %buf_setup

err_oom_early:
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  call void @io_flush_all()
  ret i32 152

buf_setup:
  %buf_rc = call i32 @buf_init(ptr %states_buf, i64 32768)
  %buf_err = icmp slt i32 %buf_rc, 0
  br i1 %buf_err, label %err_oom_fp, label %compute_init

err_oom_fp:
  call void @fp_set_free(ptr %fpset)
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

  ; Build SYMMETRY permutation group (if configured)
  %num_perms = call i64 @checker_build_sym_group(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %sym_buf)
  %perms_arr = load ptr, ptr %sym_b0, align 8

  call void @io_write_cstr(i32 1, ptr @.str_computing_init)

  ; Evaluate Init states
  %init_list = alloca %StateList, align 8
  %il_p0 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 0
  %il_p1 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 1
  %il_p2 = getelementptr inbounds %StateList, ptr %init_list, i32 0, i32 2
  store ptr null, ptr %il_p0, align 8
  store i64 0, ptr %il_p1, align 8
  store i64 0, ptr %il_p2, align 8

  %init_eval_rc = call i32 @eval_init(ptr %state_arena, ptr %mod, ptr %init_node, ptr %init_list)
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
  %cs_rc = call i32 @checker_check_constraints(ptr %state_arena, ptr %mod, ptr %cfg, ptr %st)
  %cs_err = icmp slt i32 %cs_rc, 0
  br i1 %cs_err, label %exit_75, label %init_cs_ok

init_cs_ok:
  %cs_pass = icmp eq i32 %cs_rc, 1
  br i1 %cs_pass, label %init_fp, label %init_cont

init_fp:
  %fp = call i64 @checker_canonical_fp(ptr %state_arena, ptr %st, ptr %perms_arr, i64 %num_perms)
  %p_st_fp = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  store i64 %fp, ptr %p_st_fp, align 8

  %ins = call i32 @fp_set_insert(ptr %fpset, i64 %fp)
  %ins_oom = icmp slt i32 %ins, 0
  br i1 %ins_oom, label %exit_oom, label %init_check_new

init_check_new:
  %is_new = icmp eq i32 %ins, 1
  br i1 %is_new, label %init_add, label %init_cont

init_add:
  %p_st_depth = getelementptr inbounds %State, ptr %st, i32 0, i32 2
  store i32 1, ptr %p_st_depth, align 4
  %p_st_parent = getelementptr inbounds %State, ptr %st, i32 0, i32 4
  store i64 -1, ptr %p_st_parent, align 8

  %push_rc = call i32 @buf_push_ptr(ptr %states_buf, ptr %st)
  %push_err = icmp slt i32 %push_rc, 0
  br i1 %push_err, label %exit_oom, label %init_inc

init_inc:
  %g0 = load i64, ptr %states_gen_p, align 8
  %g1 = add i64 %g0, 1
  store i64 %g1, ptr %states_gen_p, align 8

  %d0 = load i64, ptr %distinct_p, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %distinct_p, align 8
  store i64 1, ptr %max_depth_p, align 8

  ; Check invariants on initial state
  %inv_rc = call i32 @checker_check_invariants(ptr %state_arena, ptr %mod, ptr %cfg, ptr %st, ptr %violated_sym)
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
  call void @checker_print_trace(ptr %mod, ptr %sb_data_i, i64 %d0)
  call void @checker_print_stats(i64 %g1, i64 %d1, i64 %d1, i64 1)
  br label %exit_12

init_cont:
  %ii_next = add i64 %ii, 1
  %ii_more = icmp slt i64 %ii_next, %init_len
  br i1 %ii_more, label %init_loop, label %init_done

init_done:
  %init_dist = load i64, ptr %distinct_p, align 8
  call void @io_write_cstr(i32 1, ptr @.str_finished_init1)
  call void @io_write_i64(i32 1, i64 %init_dist)
  %is_one_init = icmp eq i64 %init_dist, 1
  br i1 %is_one_init, label %init_done_sg, label %init_done_pl

init_done_sg:
  call void @io_write_cstr(i32 1, ptr @.str_finished_init2_sg)
  br label %bfs_loop

init_done_pl:
  call void @io_write_cstr(i32 1, ptr @.str_finished_init2)
  br label %bfs_loop

; -----------------------------------------------------------------------------
; Main BFS Loop
; -----------------------------------------------------------------------------
bfs_loop:
  %head = load i64, ptr %head_p, align 8
  %cur_dist = load i64, ptr %distinct_p, align 8
  %bfs_more = icmp slt i64 %head, %cur_dist
  br i1 %bfs_more, label %bfs_pop, label %bfs_complete

bfs_pop:
  %p_sb_data = getelementptr inbounds %Buf, ptr %states_buf, i32 0, i32 0
  %sb_data = load ptr, ptr %p_sb_data, align 8
  %cur_slot = getelementptr inbounds ptr, ptr %sb_data, i64 %head
  %cur_st = load ptr, ptr %cur_slot, align 8

  %p_cur_depth = getelementptr inbounds %State, ptr %cur_st, i32 0, i32 2
  %cur_depth32 = load i32, ptr %p_cur_depth, align 4
  %cur_depth = sext i32 %cur_depth32 to i64

  ; Respect -depth N limit if configured (> 0)
  %has_depth_lim = icmp sgt i64 %cfg_max_depth, 0
  %at_depth_lim  = icmp sge i64 %cur_depth, %cfg_max_depth
  %skip_depth    = and i1 %has_depth_lim, %at_depth_lim
  br i1 %skip_depth, label %bfs_advance, label %bfs_check_next_node

bfs_check_next_node:
  %no_next_node = icmp eq ptr %next_node, null
  br i1 %no_next_node, label %check_deadlock_no_succ, label %bfs_eval_next

bfs_eval_next:
  %nl_p0 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 0
  %nl_p1 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 1
  %nl_p2 = getelementptr inbounds %StateList, ptr %next_list, i32 0, i32 2
  store ptr null, ptr %nl_p0, align 8
  store i64 0, ptr %nl_p1, align 8
  store i64 0, ptr %nl_p2, align 8

  %ne_rc = call i32 @eval_next(ptr %state_arena, ptr %mod, ptr %cur_st, ptr %next_node, ptr %next_list)
  %ne_err = icmp ne i32 %ne_rc, 0
  br i1 %ne_err, label %err_next_eval, label %bfs_check_succs

err_next_eval:
  call void @io_write_cstr(i32 2, ptr @.str_err_next_eval)
  br label %exit_75

bfs_check_succs:
  %next_items = load ptr, ptr %nl_p0, align 8
  %next_len   = load i64, ptr %nl_p1, align 8
  %zero_succs = icmp sle i64 %next_len, 0
  br i1 %zero_succs, label %check_deadlock_no_succ, label %succ_loop_init

check_deadlock_no_succ:
  %dl_enabled = icmp ne i32 %check_deadlock, 0
  br i1 %dl_enabled, label %deadlock_found, label %bfs_advance

deadlock_found:
  call void @io_write_cstr(i32 1, ptr @.str_err_deadlock)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  %sb_data_dl = load ptr, ptr %p_sb_data, align 8
  call void @checker_print_trace(ptr %mod, ptr %sb_data_dl, i64 %head)
  %dl_gen   = load i64, ptr %states_gen_p, align 8
  %dl_dist  = load i64, ptr %distinct_p, align 8
  %dl_depth = load i64, ptr %max_depth_p, align 8
  %dl_h1    = add i64 %head, 1
  %dl_qleft = sub i64 %dl_dist, %dl_h1
  call void @checker_print_stats(i64 %dl_gen, i64 %dl_dist, i64 %dl_qleft, i64 %dl_depth)
  br label %exit_11

succ_loop_init:
  %nxt_depth64 = add i64 %cur_depth, 1
  %nxt_depth32 = trunc i64 %nxt_depth64 to i32
  br label %succ_loop

succ_loop:
  %j = phi i64 [ 0, %succ_loop_init ], [ %j_next, %succ_cont ]
  %nxt_slot = getelementptr inbounds ptr, ptr %next_items, i64 %j
  %nxt_st = load ptr, ptr %nxt_slot, align 8

  ; TLC increments states_generated for every successor produced by Next before CONSTRAINT filtering
  %sg0 = load i64, ptr %states_gen_p, align 8
  %sg1 = add i64 %sg0, 1
  store i64 %sg1, ptr %states_gen_p, align 8

  ; Check state constraints on successor state
  %ncs_rc = call i32 @checker_check_constraints(ptr %state_arena, ptr %mod, ptr %cfg, ptr %nxt_st)
  %ncs_err = icmp slt i32 %ncs_rc, 0
  br i1 %ncs_err, label %exit_75, label %succ_cs_ok

succ_cs_ok:
  %ncs_pass = icmp eq i32 %ncs_rc, 1
  br i1 %ncs_pass, label %succ_count, label %succ_cont

succ_count:
  %nfp = call i64 @checker_canonical_fp(ptr %state_arena, ptr %nxt_st, ptr %perms_arr, i64 %num_perms)
  %p_nxt_fp = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 3
  store i64 %nfp, ptr %p_nxt_fp, align 8

  %nins = call i32 @fp_set_insert(ptr %fpset, i64 %nfp)
  %nins_oom = icmp slt i32 %nins, 0
  br i1 %nins_oom, label %exit_oom, label %succ_check_new

succ_check_new:
  %nxt_is_new = icmp eq i32 %nins, 1
  br i1 %nxt_is_new, label %succ_add, label %succ_cont

succ_add:
  %p_nxt_depth = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 2
  store i32 %nxt_depth32, ptr %p_nxt_depth, align 4
  %p_nxt_parent = getelementptr inbounds %State, ptr %nxt_st, i32 0, i32 4
  store i64 %head, ptr %p_nxt_parent, align 8

  %npush_rc = call i32 @buf_push_ptr(ptr %states_buf, ptr %nxt_st)
  %npush_err = icmp slt i32 %npush_rc, 0
  br i1 %npush_err, label %exit_oom, label %succ_update_stats

succ_update_stats:
  %sd0 = load i64, ptr %distinct_p, align 8
  %sd1 = add i64 %sd0, 1
  store i64 %sd1, ptr %distinct_p, align 8

  %md0 = load i64, ptr %max_depth_p, align 8
  %md_gt = icmp sgt i64 %nxt_depth64, %md0
  %md1 = select i1 %md_gt, i64 %nxt_depth64, i64 %md0
  store i64 %md1, ptr %max_depth_p, align 8

  ; Check invariants on newly discovered successor state
  %ninv_rc = call i32 @checker_check_invariants(ptr %state_arena, ptr %mod, ptr %cfg, ptr %nxt_st, ptr %violated_sym)
  %ninv_viol = icmp eq i32 %ninv_rc, 1
  br i1 %ninv_viol, label %succ_inv_violated, label %succ_inv_check_err

succ_inv_check_err:
  %ninv_err = icmp slt i32 %ninv_rc, 0
  br i1 %ninv_err, label %exit_76, label %succ_cont

succ_inv_violated:
  %vsym_s = load i32, ptr %violated_sym, align 4
  call void @io_write_cstr(i32 1, ptr @.str_err_inv1)
  call void @checker_print_sym(i32 1, i32 %vsym_s)
  call void @io_write_cstr(i32 1, ptr @.str_err_inv2)
  call void @io_write_cstr(i32 1, ptr @.str_err_behavior)
  %sb_data_v = load ptr, ptr %p_sb_data, align 8
  call void @checker_print_trace(ptr %mod, ptr %sb_data_v, i64 %sd0)
  %vh1 = add i64 %head, 1
  %vqleft = sub i64 %sd1, %vh1
  call void @checker_print_stats(i64 %sg1, i64 %sd1, i64 %vqleft, i64 %md1)
  br label %exit_12

succ_cont:
  %j_next = add i64 %j, 1
  %j_more = icmp slt i64 %j_next, %next_len
  br i1 %j_more, label %succ_loop, label %bfs_advance

bfs_advance:
  %head_next = add i64 %head, 1
  store i64 %head_next, ptr %head_p, align 8
  br label %bfs_loop

; -----------------------------------------------------------------------------
; Completion & Exit Paths
; -----------------------------------------------------------------------------
bfs_complete:
  call void @io_write_cstr(i32 1, ptr @.str_completed)
  %fin_gen   = load i64, ptr %states_gen_p, align 8
  %fin_dist  = load i64, ptr %distinct_p, align 8
  %fin_depth = load i64, ptr %max_depth_p, align 8
  call void @checker_print_stats(i64 %fin_gen, i64 %fin_dist, i64 0, i64 %fin_depth)
  call void @fp_set_free(ptr %fpset)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @io_flush_all()
  ret i32 0

exit_11:
  call void @fp_set_free(ptr %fpset)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @io_flush_all()
  ret i32 11

exit_12:
  call void @fp_set_free(ptr %fpset)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @io_flush_all()
  ret i32 12

exit_75:
  call void @fp_set_free(ptr %fpset)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @io_flush_all()
  ret i32 75

exit_76:
  call void @fp_set_free(ptr %fpset)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @io_flush_all()
  ret i32 76

exit_oom:
  call void @io_write_cstr(i32 2, ptr @.str_err_oom)
  call void @fp_set_free(ptr %fpset)
  call void @buf_free(ptr %states_buf)
  call void @buf_free(ptr %sym_buf)
  call void @io_flush_all()
  ret i32 152
}
