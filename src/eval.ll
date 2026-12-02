; =============================================================================
; IronTLA Expression Evaluator & Nondeterministic Next-State Engine (src/eval.ll)
; =============================================================================
; Pure no_std LLVM IR implementation of:
;   - @eval_expr(arena, env, node) -> %Val*
;   - @eval_bool(arena, env, node) -> i32 (1=TRUE, 0=FALSE, -1=error)
;   - @eval_init(arena, mod, init_node, out_list) -> i32
;   - @eval_next(arena, mod, cur_state, next_node, out_list) -> i32
;   - @eval_resolve_spec(mod, spec_sym, out_init_node, out_next_node) -> i32
;   - @eval_bind_constants(arena, mod, cfg) -> i32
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

; Private internal structs (never cross ABI)
%SubstBinding   = type { ptr, ptr }         ; { rhs_ast_node, outer_env }
%RecFuncBinding = type { ptr, ptr, i64 }    ; { op_def, %KVEntry* memo_entries, count }
%PtrVec         = type { ptr, i64, i64 }    ; { items (ptr[]), len, cap }
%KVVec          = type { ptr, i64, i64 }    ; { items (%KVEntry[]), len, cap }

; -----------------------------------------------------------------------------
; External Runtime, ABI, Parser, and Value Declarations
; -----------------------------------------------------------------------------
declare ptr  @arena_alloc(ptr, i64)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare ptr  @rt_memset(ptr, i8, i64)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()
declare i32  @intern_str(ptr, i64)
declare ptr  @intern_get_str(i32, ptr)
declare void @sys_exit(i32) noreturn

declare ptr  @ast_new(ptr, i32, i32, i32)
declare ptr  @state_new(ptr, i32)
declare ptr  @state_clone(ptr, ptr)
declare void @state_list_push(ptr, ptr, ptr)

declare ptr  @module_find_op(ptr, i32)
declare i32  @module_find_var(ptr, i32)
declare i32  @module_find_const(ptr, i32)

declare ptr  @val_make_bool(ptr, i64)
declare ptr  @val_make_int(ptr, i64)
declare ptr  @val_make_str(ptr, i32)
declare ptr  @val_make_model(ptr, i32)
declare ptr  @val_make_interval(ptr, i64, i64)
declare ptr  @val_make_set(ptr, ptr, i64)
declare ptr  @val_make_seq(ptr, ptr, i64)
declare ptr  @val_make_record(ptr, ptr, i64)
declare ptr  @val_make_func(ptr, ptr, i64)

declare i64  @val_set_card(ptr)
declare i32  @val_set_contains(ptr, ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare ptr  @val_func_apply(ptr, ptr)
declare ptr  @val_func_domain(ptr, ptr)
declare i32  @val_cmp(ptr, ptr)
declare i32  @val_eq(ptr, ptr)
declare i64  @val_hash(ptr)
declare i64  @state_fp(ptr)
declare void @val_print(ptr)

; -----------------------------------------------------------------------------
; Diagnostic & Built-in Symbol String Constants
; -----------------------------------------------------------------------------
@.str_err_pfx      = private unnamed_addr constant [8 x i8]  c"Error: \00"
@.str_err_line     = private unnamed_addr constant [8 x i8]  c" (line \00"
@.str_err_rparen   = private unnamed_addr constant [3 x i8]  c")\0A\00"
@.str_err_type     = private unnamed_addr constant [22 x i8] c"Type error in eval\00\00\00\00"
@.str_err_div0     = private unnamed_addr constant [17 x i8] c"Division by zero\00"
@.str_err_undef    = private unnamed_addr constant [21 x i8] c"Undefined identifier\00"
@.str_err_unprimed = private unnamed_addr constant [29 x i8] c"Primed variable not assigned\00"
@.str_err_choose   = private unnamed_addr constant [28 x i8] c"CHOOSE failed to find value\00"
@.str_err_case     = private unnamed_addr constant [29 x i8] c"CASE had no matching arm\00\00\00\00\00"
@.str_err_domain   = private unnamed_addr constant [27 x i8] c"Function applied off-dom\00\00\00"
@.str_err_assert   = private unnamed_addr constant [27 x i8] c"Error: Assertion failed: \00\00"
@.str_err_unassgn  = private unnamed_addr constant [31 x i8] c"State variable not assigned\00\00\00\00"
@.str_err_infset   = private unnamed_addr constant [31 x i8] c"Cannot enumerate infinite set\00\00"
@.str_err_emptyseq = private unnamed_addr constant [25 x i8] c"Head/Tail on empty seq\00\00\00"
@.str_err_spec     = private unnamed_addr constant [32 x i8] c"Cannot resolve SPECIFICATION\00\00\00\00"
@.str_err_at       = private unnamed_addr constant [24 x i8] c"@ used outside EXCEPT\00\00\00"
@.str_err_ast      = private unnamed_addr constant [21 x i8] c"Unsupported AST node\00"
@.str_err_op       = private unnamed_addr constant [20 x i8] c"Undefined operator\00\00"
@.str_err_inst     = private unnamed_addr constant [28 x i8] c"Undefined module/instance\00\00\00"
@.str_true         = private unnamed_addr constant [5 x i8]  c"TRUE\00"
@.str_false        = private unnamed_addr constant [6 x i8]  c"FALSE\00"

; Built-in symbol strings
@.s_BOOLEAN        = private unnamed_addr constant [7 x i8]  c"BOOLEAN"
@.s_Nat            = private unnamed_addr constant [3 x i8]  c"Nat"
@.s_Int            = private unnamed_addr constant [3 x i8]  c"Int"
@.s_STRING         = private unnamed_addr constant [6 x i8]  c"STRING"
@.s_TRUE           = private unnamed_addr constant [4 x i8]  c"TRUE"
@.s_FALSE          = private unnamed_addr constant [5 x i8]  c"FALSE"
@.s_Seq            = private unnamed_addr constant [3 x i8]  c"Seq"
@.s_Len            = private unnamed_addr constant [3 x i8]  c"Len"
@.s_Head           = private unnamed_addr constant [4 x i8]  c"Head"
@.s_Tail           = private unnamed_addr constant [4 x i8]  c"Tail"
@.s_Append         = private unnamed_addr constant [6 x i8]  c"Append"
@.s_SubSeq         = private unnamed_addr constant [6 x i8]  c"SubSeq"
@.s_SelectSeq      = private unnamed_addr constant [9 x i8]  c"SelectSeq"
@.s_IsFiniteSet    = private unnamed_addr constant [11 x i8] c"IsFiniteSet"
@.s_Cardinality    = private unnamed_addr constant [11 x i8] c"Cardinality"
@.s_Assert         = private unnamed_addr constant [6 x i8]  c"Assert"
@.s_Print          = private unnamed_addr constant [5 x i8]  c"Print"
@.s_PrintT         = private unnamed_addr constant [6 x i8]  c"PrintT"
@.s_ToString       = private unnamed_addr constant [8 x i8]  c"ToString"
@.s_Permutations   = private unnamed_addr constant [12 x i8] c"Permutations"
@.s_SortSeq        = private unnamed_addr constant [7 x i8]  c"SortSeq"
@.s_TLCGet         = private unnamed_addr constant [6 x i8]  c"TLCGet"
@.s_TLCSet         = private unnamed_addr constant [6 x i8]  c"TLCSet"
@.s_RandomElement  = private unnamed_addr constant [13 x i8] c"RandomElement"
@.s_TLCEval        = private unnamed_addr constant [7 x i8]  c"TLCEval"
@.s_JavaTime       = private unnamed_addr constant [8 x i8]  c"JavaTime"
@.s_EmptyBag       = private unnamed_addr constant [8 x i8]  c"EmptyBag"
@.s_IsABag         = private unnamed_addr constant [6 x i8]  c"IsABag"
@.s_BagToSet       = private unnamed_addr constant [8 x i8]  c"BagToSet"
@.s_SetToBag       = private unnamed_addr constant [8 x i8]  c"SetToBag"
@.s_BagIn          = private unnamed_addr constant [5 x i8]  c"BagIn"
@.s_CopiesIn       = private unnamed_addr constant [8 x i8]  c"CopiesIn"
@.s_BagUnion       = private unnamed_addr constant [8 x i8]  c"BagUnion"
@.s_SqSubseteq     = private unnamed_addr constant [10 x i8] c"SqSubseteq"
@.s_SubBag         = private unnamed_addr constant [6 x i8]  c"SubBag"
@.s_BagOfAll       = private unnamed_addr constant [8 x i8]  c"BagOfAll"
@.s_BagCardinality = private unnamed_addr constant [14 x i8] c"BagCardinality"
@.s_Naturals       = private unnamed_addr constant [8 x i8]  c"Naturals"
@.s_Integers       = private unnamed_addr constant [8 x i8]  c"Integers"
@.s_Sequences      = private unnamed_addr constant [9 x i8]  c"Sequences"
@.s_FiniteSets     = private unnamed_addr constant [10 x i8] c"FiniteSets"
@.s_TLC            = private unnamed_addr constant [3 x i8]  c"TLC"
@.s_Bags           = private unnamed_addr constant [4 x i8]  c"Bags"

; Cached interned symbol IDs
@g_syms_inited     = internal global i32 0
@g_sym_BOOLEAN     = internal global i32 0
@g_sym_Nat         = internal global i32 0
@g_sym_Int         = internal global i32 0
@g_sym_STRING      = internal global i32 0
@g_sym_TRUE        = internal global i32 0
@g_sym_FALSE       = internal global i32 0
@g_sym_Seq         = internal global i32 0
@g_sym_Len         = internal global i32 0
@g_sym_Head        = internal global i32 0
@g_sym_Tail        = internal global i32 0
@g_sym_Append      = internal global i32 0
@g_sym_SubSeq      = internal global i32 0
@g_sym_SelectSeq   = internal global i32 0
@g_sym_IsFiniteSet = internal global i32 0
@g_sym_Cardinality = internal global i32 0
@g_sym_Assert      = internal global i32 0
@g_sym_Print       = internal global i32 0
@g_sym_PrintT      = internal global i32 0
@g_sym_ToString    = internal global i32 0
@g_sym_Permutations = internal global i32 0
@g_sym_SortSeq     = internal global i32 0
@g_sym_TLCGet      = internal global i32 0
@g_sym_TLCSet      = internal global i32 0
@g_sym_RandomElement = internal global i32 0
@g_sym_TLCEval     = internal global i32 0
@g_sym_JavaTime    = internal global i32 0
@g_sym_EmptyBag    = internal global i32 0
@g_sym_IsABag      = internal global i32 0
@g_sym_BagToSet    = internal global i32 0
@g_sym_SetToBag    = internal global i32 0
@g_sym_BagIn       = internal global i32 0
@g_sym_CopiesIn    = internal global i32 0
@g_sym_BagUnion    = internal global i32 0
@g_sym_SqSubseteq  = internal global i32 0
@g_sym_SubBag      = internal global i32 0
@g_sym_BagOfAll    = internal global i32 0
@g_sym_BagCardinality = internal global i32 0
@g_sym_Naturals    = internal global i32 0
@g_sym_Integers    = internal global i32 0
@g_sym_Sequences   = internal global i32 0
@g_sym_FiniteSets  = internal global i32 0
@g_sym_TLC         = internal global i32 0
@g_sym_Bags        = internal global i32 0

; TLCGet/TLCSet register array (64 slots)
@g_tlc_regs        = internal global [64 x ptr] zeroinitializer

; .cfg CONSTANT override table (supports overriding operator defs like NoNode == ...)
@g_cfg_ovr_syms    = internal global [64 x i32] zeroinitializer
@g_cfg_ovr_vals    = internal global [64 x ptr] zeroinitializer
@g_cfg_ovr_cnt     = internal global i64 0

define internal ptr @eval_lookup_cfg_ovr(i32 %sym_id) {
entry:
  %cnt = load i64, ptr @g_cfg_ovr_cnt, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %not_found, label %body

body:
  %sp = getelementptr inbounds [64 x i32], ptr @g_cfg_ovr_syms, i64 0, i64 %i
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym_id
  br i1 %eq, label %hit, label %next

hit:
  %vp = getelementptr inbounds [64 x ptr], ptr @g_cfg_ovr_vals, i64 0, i64 %i
  %v = load ptr, ptr %vp, align 8
  ret ptr %v

next:
  %ni = add i64 %i, 1
  br label %loop

not_found:
  ret ptr null
}

; -----------------------------------------------------------------------------
; @eval_init_syms() -> void
; -----------------------------------------------------------------------------
define internal void @eval_init_syms() {
entry:
  %done = load i32, ptr @g_syms_inited, align 4
  %is_done = icmp ne i32 %done, 0
  br i1 %is_done, label %ret_blk, label %do_init

do_init:
  store i32 1, ptr @g_syms_inited, align 4
  %s1  = call i32 @intern_str(ptr @.s_BOOLEAN, i64 7)
  store i32 %s1, ptr @g_sym_BOOLEAN, align 4
  %s2  = call i32 @intern_str(ptr @.s_Nat, i64 3)
  store i32 %s2, ptr @g_sym_Nat, align 4
  %s3  = call i32 @intern_str(ptr @.s_Int, i64 3)
  store i32 %s3, ptr @g_sym_Int, align 4
  %s4  = call i32 @intern_str(ptr @.s_STRING, i64 6)
  store i32 %s4, ptr @g_sym_STRING, align 4
  %s5  = call i32 @intern_str(ptr @.s_TRUE, i64 4)
  store i32 %s5, ptr @g_sym_TRUE, align 4
  %s6  = call i32 @intern_str(ptr @.s_FALSE, i64 5)
  store i32 %s6, ptr @g_sym_FALSE, align 4
  %s7  = call i32 @intern_str(ptr @.s_Seq, i64 3)
  store i32 %s7, ptr @g_sym_Seq, align 4
  %s8  = call i32 @intern_str(ptr @.s_Len, i64 3)
  store i32 %s8, ptr @g_sym_Len, align 4
  %s9  = call i32 @intern_str(ptr @.s_Head, i64 4)
  store i32 %s9, ptr @g_sym_Head, align 4
  %s10 = call i32 @intern_str(ptr @.s_Tail, i64 4)
  store i32 %s10, ptr @g_sym_Tail, align 4
  %s11 = call i32 @intern_str(ptr @.s_Append, i64 6)
  store i32 %s11, ptr @g_sym_Append, align 4
  %s12 = call i32 @intern_str(ptr @.s_SubSeq, i64 6)
  store i32 %s12, ptr @g_sym_SubSeq, align 4
  %s13 = call i32 @intern_str(ptr @.s_SelectSeq, i64 9)
  store i32 %s13, ptr @g_sym_SelectSeq, align 4
  %s14 = call i32 @intern_str(ptr @.s_IsFiniteSet, i64 11)
  store i32 %s14, ptr @g_sym_IsFiniteSet, align 4
  %s15 = call i32 @intern_str(ptr @.s_Cardinality, i64 11)
  store i32 %s15, ptr @g_sym_Cardinality, align 4
  %s16 = call i32 @intern_str(ptr @.s_Assert, i64 6)
  store i32 %s16, ptr @g_sym_Assert, align 4
  %s17 = call i32 @intern_str(ptr @.s_Print, i64 5)
  store i32 %s17, ptr @g_sym_Print, align 4
  %s18 = call i32 @intern_str(ptr @.s_PrintT, i64 6)
  store i32 %s18, ptr @g_sym_PrintT, align 4
  %s19 = call i32 @intern_str(ptr @.s_ToString, i64 8)
  store i32 %s19, ptr @g_sym_ToString, align 4
  %s20 = call i32 @intern_str(ptr @.s_Permutations, i64 12)
  store i32 %s20, ptr @g_sym_Permutations, align 4
  %s21 = call i32 @intern_str(ptr @.s_SortSeq, i64 7)
  store i32 %s21, ptr @g_sym_SortSeq, align 4
  %s22 = call i32 @intern_str(ptr @.s_TLCGet, i64 6)
  store i32 %s22, ptr @g_sym_TLCGet, align 4
  %s23 = call i32 @intern_str(ptr @.s_TLCSet, i64 6)
  store i32 %s23, ptr @g_sym_TLCSet, align 4
  %s24 = call i32 @intern_str(ptr @.s_RandomElement, i64 13)
  store i32 %s24, ptr @g_sym_RandomElement, align 4
  %s25 = call i32 @intern_str(ptr @.s_TLCEval, i64 7)
  store i32 %s25, ptr @g_sym_TLCEval, align 4
  %s26 = call i32 @intern_str(ptr @.s_JavaTime, i64 8)
  store i32 %s26, ptr @g_sym_JavaTime, align 4
  %s27 = call i32 @intern_str(ptr @.s_EmptyBag, i64 8)
  store i32 %s27, ptr @g_sym_EmptyBag, align 4
  %s28 = call i32 @intern_str(ptr @.s_IsABag, i64 6)
  store i32 %s28, ptr @g_sym_IsABag, align 4
  %s29 = call i32 @intern_str(ptr @.s_BagToSet, i64 8)
  store i32 %s29, ptr @g_sym_BagToSet, align 4
  %s30 = call i32 @intern_str(ptr @.s_SetToBag, i64 8)
  store i32 %s30, ptr @g_sym_SetToBag, align 4
  %s31 = call i32 @intern_str(ptr @.s_BagIn, i64 5)
  store i32 %s31, ptr @g_sym_BagIn, align 4
  %s32 = call i32 @intern_str(ptr @.s_CopiesIn, i64 8)
  store i32 %s32, ptr @g_sym_CopiesIn, align 4
  %s33 = call i32 @intern_str(ptr @.s_BagUnion, i64 8)
  store i32 %s33, ptr @g_sym_BagUnion, align 4
  %s34 = call i32 @intern_str(ptr @.s_SqSubseteq, i64 10)
  store i32 %s34, ptr @g_sym_SqSubseteq, align 4
  %s35 = call i32 @intern_str(ptr @.s_SubBag, i64 6)
  store i32 %s35, ptr @g_sym_SubBag, align 4
  %s36 = call i32 @intern_str(ptr @.s_BagOfAll, i64 8)
  store i32 %s36, ptr @g_sym_BagOfAll, align 4
  %s37 = call i32 @intern_str(ptr @.s_BagCardinality, i64 14)
  store i32 %s37, ptr @g_sym_BagCardinality, align 4
  %s38 = call i32 @intern_str(ptr @.s_Naturals, i64 8)
  store i32 %s38, ptr @g_sym_Naturals, align 4
  %s39 = call i32 @intern_str(ptr @.s_Integers, i64 8)
  store i32 %s39, ptr @g_sym_Integers, align 4
  %s40 = call i32 @intern_str(ptr @.s_Sequences, i64 9)
  store i32 %s40, ptr @g_sym_Sequences, align 4
  %s41 = call i32 @intern_str(ptr @.s_FiniteSets, i64 10)
  store i32 %s41, ptr @g_sym_FiniteSets, align 4
  %s42 = call i32 @intern_str(ptr @.s_TLC, i64 3)
  store i32 %s42, ptr @g_sym_TLC, align 4
  %s43 = call i32 @intern_str(ptr @.s_Bags, i64 4)
  store i32 %s43, ptr @g_sym_Bags, align 4
  br label %ret_blk

ret_blk:
  ret void
}

; -----------------------------------------------------------------------------
; @eval_err(ptr %msg, i32 %line) -> ptr (always returns null)
; -----------------------------------------------------------------------------
define internal ptr @eval_err(ptr %msg, i32 %line) {
entry:
  call void @io_write_cstr(i32 2, ptr @.str_err_pfx)
  call void @io_write_cstr(i32 2, ptr %msg)
  %has_line = icmp sgt i32 %line, 0
  br i1 %has_line, label %print_line, label %no_line

print_line:
  call void @io_write_cstr(i32 2, ptr @.str_err_line)
  %l64 = sext i32 %line to i64
  call void @io_write_i64(i32 2, i64 %l64)
  call void @io_write_cstr(i32 2, ptr @.str_err_rparen)
  ret ptr null

no_line:
  call void @io_write_nl(i32 2)
  ret ptr null
}

; -----------------------------------------------------------------------------
; Growable Pointer Vector (%PtrVec) & KV Vector (%KVVec) Helpers
; -----------------------------------------------------------------------------
define internal void @ptrvec_push(ptr %arena, ptr %vec, ptr %item) {
entry:
  %p_items = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 0
  %p_len   = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %p_cap   = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 2
  %len = load i64, ptr %p_len, align 8
  %cap = load i64, ptr %p_cap, align 8
  %need_grow = icmp sge i64 %len, %cap
  br i1 %need_grow, label %grow, label %do_store

grow:
  %is_zero = icmp sle i64 %cap, 0
  %dbl = shl i64 %cap, 1
  %ncap = select i1 %is_zero, i64 8, i64 %dbl
  %nbytes = shl i64 %ncap, 3
  %narr = call ptr @arena_alloc(ptr %arena, i64 %nbytes)
  %has_old = icmp sgt i64 %len, 0
  br i1 %has_old, label %copy_old, label %set_new

copy_old:
  %oarr = load ptr, ptr %p_items, align 8
  %obytes = shl i64 %len, 3
  call ptr @rt_memcpy(ptr %narr, ptr %oarr, i64 %obytes)
  br label %set_new

set_new:
  store ptr %narr, ptr %p_items, align 8
  store i64 %ncap, ptr %p_cap, align 8
  br label %do_store

do_store:
  %arr = load ptr, ptr %p_items, align 8
  %slot = getelementptr inbounds ptr, ptr %arr, i64 %len
  store ptr %item, ptr %slot, align 8
  %nlen = add i64 %len, 1
  store i64 %nlen, ptr %p_len, align 8
  ret void
}

define internal void @kvvec_push(ptr %arena, ptr %vec, ptr %key, ptr %val) {
entry:
  %p_items = getelementptr inbounds %KVVec, ptr %vec, i32 0, i32 0
  %p_len   = getelementptr inbounds %KVVec, ptr %vec, i32 0, i32 1
  %p_cap   = getelementptr inbounds %KVVec, ptr %vec, i32 0, i32 2
  %len = load i64, ptr %p_len, align 8
  %cap = load i64, ptr %p_cap, align 8
  %need_grow = icmp sge i64 %len, %cap
  br i1 %need_grow, label %grow, label %do_store

grow:
  %is_zero = icmp sle i64 %cap, 0
  %dbl = shl i64 %cap, 1
  %ncap = select i1 %is_zero, i64 8, i64 %dbl
  %nbytes = shl i64 %ncap, 4
  %narr = call ptr @arena_alloc(ptr %arena, i64 %nbytes)
  %has_old = icmp sgt i64 %len, 0
  br i1 %has_old, label %copy_old, label %set_new

copy_old:
  %oarr = load ptr, ptr %p_items, align 8
  %obytes = shl i64 %len, 4
  call ptr @rt_memcpy(ptr %narr, ptr %oarr, i64 %obytes)
  br label %set_new

set_new:
  store ptr %narr, ptr %p_items, align 8
  store i64 %ncap, ptr %p_cap, align 8
  br label %do_store

do_store:
  %arr = load ptr, ptr %p_items, align 8
  %slot = getelementptr inbounds %KVEntry, ptr %arr, i64 %len
  %pk = getelementptr inbounds %KVEntry, ptr %slot, i32 0, i32 0
  %pv = getelementptr inbounds %KVEntry, ptr %slot, i32 0, i32 1
  store ptr %key, ptr %pk, align 8
  store ptr %val, ptr %pv, align 8
  %nlen = add i64 %len, 1
  store i64 %nlen, ptr %p_len, align 8
  ret void
}

; -----------------------------------------------------------------------------
; %Env Helpers
; flags: bit 0 = ENV_FLAG_PRIMED (1), bit 1 = ENV_FLAG_LOCAL_OP (2), bit 2 = ENV_FLAG_SUBST (4)
; -----------------------------------------------------------------------------
define internal void @env_init_root(ptr %dst, ptr %mod, ptr %cur_st, ptr %next_st) {
entry:
  store ptr %mod, ptr %dst, align 8
  %p1 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 1
  store ptr %cur_st, ptr %p1, align 8
  %p2 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 2
  store ptr %next_st, ptr %p2, align 8
  %p3 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 3
  store ptr null, ptr %p3, align 8
  %p4 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 4
  store ptr null, ptr %p4, align 8
  %p5 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 5
  store i32 0, ptr %p5, align 4
  %p6 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 6
  store i32 0, ptr %p6, align 4
  ret void
}

define internal void @env_push(ptr %dst, ptr %parent, i32 %sym_id, ptr %val, i32 %extra_flags) {
entry:
  %mod = load ptr, ptr %parent, align 8
  %p_cur = getelementptr inbounds %Env, ptr %parent, i32 0, i32 1
  %cur = load ptr, ptr %p_cur, align 8
  %p_nxt = getelementptr inbounds %Env, ptr %parent, i32 0, i32 2
  %nxt = load ptr, ptr %p_nxt, align 8
  %p_pf = getelementptr inbounds %Env, ptr %parent, i32 0, i32 6
  %pf = load i32, ptr %p_pf, align 4
  %primed_bit = and i32 %pf, 1
  %flags = or i32 %primed_bit, %extra_flags
  store ptr %mod, ptr %dst, align 8
  %d1 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 1
  store ptr %cur, ptr %d1, align 8
  %d2 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 2
  store ptr %nxt, ptr %d2, align 8
  %d3 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 3
  store ptr %parent, ptr %d3, align 8
  %d4 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 4
  store ptr %val, ptr %d4, align 8
  %d5 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 5
  store i32 %sym_id, ptr %d5, align 4
  %d6 = getelementptr inbounds %Env, ptr %dst, i32 0, i32 6
  store i32 %flags, ptr %d6, align 4
  ret void
}

define internal ptr @env_root_module(ptr %env) {
entry:
  br label %loop

loop:
  %cur = phi ptr [ %env, %entry ], [ %par, %step ]
  %p_par = getelementptr inbounds %Env, ptr %cur, i32 0, i32 3
  %par = load ptr, ptr %p_par, align 8
  %is_null = icmp eq ptr %par, null
  br i1 %is_null, label %done, label %step

step:
  br label %loop

done:
  %mod = load ptr, ptr %cur, align 8
  ret ptr %mod
}

; Lookup sym_id in lexical chain. Writes binding kind to *out_kind:
; 0 = not found, 1 = value (%Val*), 2 = local op (%AstNode*), 4 = subst (%SubstBinding*)
define internal ptr @env_lookup_local(ptr %env, i32 %sym_id, ptr %out_kind) {
entry:
  br label %loop

loop:
  %cur = phi ptr [ %env, %entry ], [ %par, %next ]
  %is_null = icmp eq ptr %cur, null
  br i1 %is_null, label %not_found, label %check

check:
  %p_sym = getelementptr inbounds %Env, ptr %cur, i32 0, i32 5
  %s = load i32, ptr %p_sym, align 4
  %match = icmp eq i32 %s, %sym_id
  br i1 %match, label %found, label %next

found:
  %p_val = getelementptr inbounds %Env, ptr %cur, i32 0, i32 4
  %v = load ptr, ptr %p_val, align 8
  %p_fl = getelementptr inbounds %Env, ptr %cur, i32 0, i32 6
  %fl = load i32, ptr %p_fl, align 4
  %is_recfn = and i32 %fl, 8
  %b_recfn = icmp ne i32 %is_recfn, 0
  br i1 %b_recfn, label %ret_recfn, label %chk_subst_fl

ret_recfn:
  store i32 8, ptr %out_kind, align 4
  ret ptr %v

chk_subst_fl:
  %is_subst = and i32 %fl, 4
  %b_subst = icmp ne i32 %is_subst, 0
  br i1 %b_subst, label %ret_subst, label %chk_op

ret_subst:
  store i32 4, ptr %out_kind, align 4
  ret ptr %v

chk_op:
  %is_op = and i32 %fl, 2
  %b_op = icmp ne i32 %is_op, 0
  %k = select i1 %b_op, i32 2, i32 1
  store i32 %k, ptr %out_kind, align 4
  ret ptr %v

next:
  %p_par = getelementptr inbounds %Env, ptr %cur, i32 0, i32 3
  %par = load ptr, ptr %p_par, align 8
  br label %loop

not_found:
  store i32 0, ptr %out_kind, align 4
  ret ptr null
}

define internal ptr @env_lookup_at(ptr %env) {
entry:
  br label %loop

loop:
  %cur = phi ptr [ %env, %entry ], [ %par, %next ]
  %is_null = icmp eq ptr %cur, null
  br i1 %is_null, label %not_found, label %check

check:
  %p_sym = getelementptr inbounds %Env, ptr %cur, i32 0, i32 5
  %s = load i32, ptr %p_sym, align 4
  %match = icmp eq i32 %s, -1
  br i1 %match, label %found, label %next

found:
  %p_val = getelementptr inbounds %Env, ptr %cur, i32 0, i32 4
  %v = load ptr, ptr %p_val, align 8
  ret ptr %v

next:
  %p_par = getelementptr inbounds %Env, ptr %cur, i32 0, i32 3
  %par = load ptr, ptr %p_par, align 8
  br label %loop

not_found:
  ret ptr null
}

; Resolve sym_id to a state variable slot index (0..num_vars-1), or -1 if not a state var.
define internal i32 @env_resolve_var_idx(ptr %env, i32 %sym_id) {
entry:
  %kind_p = alloca i32, align 4
  %loc = call ptr @env_lookup_local(ptr %env, i32 %sym_id, ptr %kind_p)
  %kind = load i32, ptr %kind_p, align 4
  %is_val_or_op = icmp eq i32 %kind, 1
  %is_op = icmp eq i32 %kind, 2
  %shadowed = or i1 %is_val_or_op, %is_op
  br i1 %shadowed, label %not_var, label %chk_subst

chk_subst:
  %is_subst = icmp eq i32 %kind, 4
  br i1 %is_subst, label %follow_subst, label %chk_root

follow_subst:
  %rhs = load ptr, ptr %loc, align 8
  %p_oenv = getelementptr inbounds %SubstBinding, ptr %loc, i32 0, i32 1
  %oenv = load ptr, ptr %p_oenv, align 8
  %rk = load i32, ptr %rhs, align 4
  %is_ident = icmp eq i32 %rk, 4
  br i1 %is_ident, label %recurse_subst, label %not_var

recurse_subst:
  %p_rsym = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %rsym = load i32, ptr %p_rsym, align 4
  %idx_s = call i32 @env_resolve_var_idx(ptr %oenv, i32 %rsym)
  ret i32 %idx_s

chk_root:
  %rmod = call ptr @env_root_module(ptr %env)
  %idx = call i32 @module_find_var(ptr %rmod, i32 %sym_id)
  ret i32 %idx

not_var:
  ret i32 -1
}

; Find sub_module in mod (recursively) matching name_sym.
define internal ptr @mod_find_submod(ptr %mod, i32 %name_sym) {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %not_found, label %chk_self

chk_self:
  %ms = load i32, ptr %mod, align 4
  %eq_self = icmp eq i32 %ms, %name_sym
  br i1 %eq_self, label %ret_self, label %loop_init

ret_self:
  ret ptr %mod

loop_init:
  %p_subs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %subs = load ptr, ptr %p_subs, align 8
  %p_nsub = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %nsub = load i64, ptr %p_nsub, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %next ]
  %done = icmp sge i64 %i, %nsub
  br i1 %done, label %not_found, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %subs, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %found = call ptr @mod_find_submod(ptr %sub, i32 %name_sym)
  %ok = icmp ne ptr %found, null
  br i1 %ok, label %ret_found, label %next

ret_found:
  ret ptr %found

next:
  %ni = add i64 %i, 1
  br label %loop

not_found:
  ret ptr null
}

; Find named AST_INSTANCE in mod (matching alias int_val == alias_sym).
define internal ptr @mod_find_instance(ptr %mod, i32 %alias_sym) {
entry:
  %p_insts = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %insts = load ptr, ptr %p_insts, align 8
  %p_ni = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %ni = load i64, ptr %p_ni, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next_i, %next ]
  %done = icmp sge i64 %i, %ni
  br i1 %done, label %not_found, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %insts, i64 %i
  %inst = load ptr, ptr %slot, align 8
  %p_alias = getelementptr inbounds %AstNode, ptr %inst, i32 0, i32 4
  %alias64 = load i64, ptr %p_alias, align 8
  %alias32 = trunc i64 %alias64 to i32
  %eq = icmp eq i32 %alias32, %alias_sym
  br i1 %eq, label %found, label %next

found:
  ret ptr %inst

next:
  %next_i = add i64 %i, 1
  br label %loop

not_found:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Euclidean Arithmetic Helpers
; -----------------------------------------------------------------------------
; TLA+ \div: floor division (a = b * q + r with 0 <= r < b when b > 0)
define internal i64 @tla_div(i64 %a, i64 %b) {
entry:
  %q = sdiv i64 %a, %b
  %r = srem i64 %a, %b
  %r_nz = icmp ne i64 %r, 0
  %x = xor i64 %a, %b
  %diff_sign = icmp slt i64 %x, 0
  %need_adj = and i1 %r_nz, %diff_sign
  %q_adj = sub i64 %q, 1
  %res = select i1 %need_adj, i64 %q_adj, i64 %q
  ret i64 %res
}

; TLA+ %: Euclidean modulo (0 <= res < b for b > 0)
define internal i64 @tla_mod(i64 %a, i64 %b) {
entry:
  %r = srem i64 %a, %b
  %neg = icmp slt i64 %r, 0
  %r_adj = add i64 %r, %b
  %res = select i1 %neg, i64 %r_adj, i64 %r
  ret i64 %res
}

; Integer exponentiation base^exp (exp >= 0)
define internal i64 @tla_pow(i64 %base, i64 %exp) {
entry:
  %neg = icmp slt i64 %exp, 0
  br i1 %neg, label %ret_zero, label %loop

ret_zero:
  ret i64 0

loop:
  %res = phi i64 [ 1, %entry ], [ %nres, %step ]
  %b   = phi i64 [ %base, %entry ], [ %nb, %step ]
  %e   = phi i64 [ %exp, %entry ], [ %ne, %step ]
  %done = icmp eq i64 %e, 0
  br i1 %done, label %ret_res, label %step

step:
  %odd = and i64 %e, 1
  %is_odd = icmp ne i64 %odd, 0
  %mul_r = mul i64 %res, %b
  %nres = select i1 %is_odd, i64 %mul_r, i64 %res
  %nb = mul i64 %b, %b
  %ne = lshr i64 %e, 1
  br label %loop

ret_res:
  ret i64 %res
}

; -----------------------------------------------------------------------------
; @val_func_update(ptr %arena, ptr %func_v, ptr %key_v, ptr %new_v) -> ptr
; Returns a new %Val* with key_v mapped to new_v (if key_v is in DOMAIN func_v).
; Handles VAL_SEQ (5), VAL_RECORD (6), VAL_FUNC (7).
; -----------------------------------------------------------------------------
define internal ptr @val_func_update(ptr %arena, ptr %func_v, ptr %key_v, ptr %new_v) {
entry:
  %tag = load i32, ptr %func_v, align 4
  %p_len = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 3
  %len = load i64, ptr %p_len, align 8
  %p_data = getelementptr inbounds %Val, ptr %func_v, i32 0, i32 5
  %data = load ptr, ptr %p_data, align 8
  switch i32 %tag, label %ret_orig [
    i32 5, label %do_seq
    i32 6, label %do_kv
    i32 7, label %do_kv
  ]

do_seq:
  %ktag = load i32, ptr %key_v, align 4
  %k_is_int = icmp eq i32 %ktag, 1
  br i1 %k_is_int, label %seq_chk, label %ret_orig

seq_chk:
  %p_ka = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 3
  %idx1 = load i64, ptr %p_ka, align 8
  %ge1 = icmp sge i64 %idx1, 1
  %le_len = icmp sle i64 %idx1, %len
  %in_rng = and i1 %ge1, %le_len
  br i1 %in_rng, label %seq_copy, label %ret_orig

seq_copy:
  %sbytes = shl i64 %len, 3
  %sarr = call ptr @arena_alloc(ptr %arena, i64 %sbytes)
  call ptr @rt_memcpy(ptr %sarr, ptr %data, i64 %sbytes)
  %idx0 = sub i64 %idx1, 1
  %sslot = getelementptr inbounds ptr, ptr %sarr, i64 %idx0
  store ptr %new_v, ptr %sslot, align 8
  %sres = call ptr @val_make_seq(ptr %arena, ptr %sarr, i64 %len)
  ret ptr %sres

do_kv:
  %kbytes = shl i64 %len, 4
  %karr = call ptr @arena_alloc(ptr %arena, i64 %kbytes)
  %has_el = icmp sgt i64 %len, 0
  br i1 %has_el, label %kv_copy, label %ret_orig

kv_copy:
  call ptr @rt_memcpy(ptr %karr, ptr %data, i64 %kbytes)
  br label %kv_loop

kv_loop:
  %i = phi i64 [ 0, %kv_copy ], [ %ni, %kv_next ]
  %kdone = icmp sge i64 %i, %len
  br i1 %kdone, label %ret_orig, label %kv_body

kv_body:
  %entry_p = getelementptr inbounds %KVEntry, ptr %karr, i64 %i
  %ek = load ptr, ptr %entry_p, align 8
  %eq = call i32 @val_eq(ptr %ek, ptr %key_v)
  %is_eq = icmp ne i32 %eq, 0
  br i1 %is_eq, label %kv_hit, label %kv_next

kv_hit:
  %pv = getelementptr inbounds %KVEntry, ptr %entry_p, i32 0, i32 1
  store ptr %new_v, ptr %pv, align 8
  %is_rec = icmp eq i32 %tag, 6
  br i1 %is_rec, label %mk_rec, label %mk_fn

mk_rec:
  %rres = call ptr @val_make_record(ptr %arena, ptr %karr, i64 %len)
  ret ptr %rres

mk_fn:
  %fres = call ptr @val_make_func(ptr %arena, ptr %karr, i64 %len)
  ret ptr %fres

kv_next:
  %ni = add i64 %i, 1
  br label %kv_loop

ret_orig:
  ret ptr %func_v
}

; -----------------------------------------------------------------------------
; Lazy Set Membership Checker: @eval_set_member_ast(arena, env, elem_v, set_node)
; Returns 1 (TRUE), 0 (FALSE), or -1 (error).
; Avoids materializing Nat, Int, BOOLEAN, STRING, Seq(S), SUBSET S, [D -> C],
; [f1: S1, ...], and S1 \X S2.
; -----------------------------------------------------------------------------
define internal i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %set_node) {
entry:
  %kind = load i32, ptr %set_node, align 4
  switch i32 %kind, label %fallback [
    i32 4,  label %chk_ident
    i32 10, label %chk_unary
    i32 11, label %chk_binary
    i32 31, label %chk_rec_set
    i32 35, label %chk_func_set
    i32 40, label %chk_call
  ]

chk_ident:
  %p_sym = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %s_nat = load i32, ptr @g_sym_Nat, align 4
  %is_nat = icmp eq i32 %sym, %s_nat
  br i1 %is_nat, label %do_nat, label %chk_int

do_nat:
  %etag1 = load i32, ptr %elem_v, align 4
  %is_i1 = icmp eq i32 %etag1, 1
  br i1 %is_i1, label %nat_ge0, label %ret_false

nat_ge0:
  %p_a1 = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %a1 = load i64, ptr %p_a1, align 8
  %ge0 = icmp sge i64 %a1, 0
  %r1 = zext i1 %ge0 to i32
  ret i32 %r1

chk_int:
  %s_int = load i32, ptr @g_sym_Int, align 4
  %is_int = icmp eq i32 %sym, %s_int
  br i1 %is_int, label %do_int, label %chk_bool

do_int:
  %etag2 = load i32, ptr %elem_v, align 4
  %is_i2 = icmp eq i32 %etag2, 1
  %r2 = zext i1 %is_i2 to i32
  ret i32 %r2

chk_bool:
  %s_bool = load i32, ptr @g_sym_BOOLEAN, align 4
  %is_bool = icmp eq i32 %sym, %s_bool
  br i1 %is_bool, label %do_bool, label %chk_str

do_bool:
  %etag3 = load i32, ptr %elem_v, align 4
  %is_b3 = icmp eq i32 %etag3, 0
  %r3 = zext i1 %is_b3 to i32
  ret i32 %r3

chk_str:
  %s_str = load i32, ptr @g_sym_STRING, align 4
  %is_str = icmp eq i32 %sym, %s_str
  br i1 %is_str, label %do_str, label %fallback

do_str:
  %etag4 = load i32, ptr %elem_v, align 4
  %is_s4 = icmp eq i32 %etag4, 2
  %r4 = zext i1 %is_s4 to i32
  ret i32 %r4

chk_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_sub = icmp eq i32 %uop, 3
  br i1 %is_sub, label %do_subset_mem, label %fallback

do_subset_mem:
  ; elem_v \in SUBSET S  <=>  elem_v is a set and every x in elem_v satisfies x \in S
  %etag5 = load i32, ptr %elem_v, align 4
  %is_s5 = icmp eq i32 %etag5, 4
  %is_iv5 = icmp eq i32 %etag5, 8
  %is_set5 = or i1 %is_s5, %is_iv5
  br i1 %is_set5, label %subset_loop_init, label %ret_false

subset_loop_init:
  %elen_p = alloca i64, align 8
  %earr = call ptr @val_set_to_array(ptr %arena, ptr %elem_v, ptr %elen_p)
  %elen = load i64, ptr %elen_p, align 8
  %p_sub_c0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %sub_c0 = load ptr, ptr %p_sub_c0, align 8
  br label %subset_loop

subset_loop:
  %si = phi i64 [ 0, %subset_loop_init ], [ %sni, %subset_next ]
  %sdone = icmp sge i64 %si, %elen
  br i1 %sdone, label %ret_true, label %subset_body

subset_body:
  %eslot = getelementptr inbounds ptr, ptr %earr, i64 %si
  %ee = load ptr, ptr %eslot, align 8
  %sm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %ee, ptr %sub_c0)
  %serr = icmp slt i32 %sm, 0
  br i1 %serr, label %ret_err, label %subset_chk

subset_chk:
  %sok = icmp ne i32 %sm, 0
  br i1 %sok, label %subset_next, label %ret_false

subset_next:
  %sni = add i64 %si, 1
  br label %subset_loop

chk_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  switch i32 %bop, label %fallback [
    i32 21, label %do_cup_mem
    i32 22, label %do_cap_mem
    i32 23, label %do_diff_mem
    i32 24, label %do_cross_mem
  ]

do_cup_mem:
  ; elem_v \in (A \cup B)  <=>  (elem_v \in A) || (elem_v \in B)
  %p_cup0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %cup0 = load ptr, ptr %p_cup0, align 8
  %mc0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cup0)
  %mc0_err = icmp slt i32 %mc0, 0
  br i1 %mc0_err, label %ret_err, label %cup_chk0

cup_chk0:
  %mc0_t = icmp ne i32 %mc0, 0
  br i1 %mc0_t, label %ret_true, label %cup_rhs

cup_rhs:
  %p_cup1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %cup1 = load ptr, ptr %p_cup1, align 8
  %mc1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cup1)
  ret i32 %mc1

do_cap_mem:
  ; elem_v \in (A \cap B)  <=>  (elem_v \in A) && (elem_v \in B)
  %p_cap0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %cap0 = load ptr, ptr %p_cap0, align 8
  %mk0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cap0)
  %mk0_err = icmp slt i32 %mk0, 0
  br i1 %mk0_err, label %ret_err, label %cap_chk0

cap_chk0:
  %mk0_f = icmp eq i32 %mk0, 0
  br i1 %mk0_f, label %ret_false, label %cap_rhs

cap_rhs:
  %p_cap1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %cap1 = load ptr, ptr %p_cap1, align 8
  %mk1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cap1)
  ret i32 %mk1

do_diff_mem:
  ; elem_v \in (A \ B)  <=>  (elem_v \in A) && !(elem_v \in B)
  %p_dif0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %dif0 = load ptr, ptr %p_dif0, align 8
  %md0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %dif0)
  %md0_err = icmp slt i32 %md0, 0
  br i1 %md0_err, label %ret_err, label %diff_chk0

diff_chk0:
  %md0_f = icmp eq i32 %md0, 0
  br i1 %md0_f, label %ret_false, label %diff_rhs

diff_rhs:
  %p_dif1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %dif1 = load ptr, ptr %p_dif1, align 8
  %md1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %dif1)
  %md1_err = icmp slt i32 %md1, 0
  br i1 %md1_err, label %ret_err, label %diff_inv

diff_inv:
  %md1_z = icmp eq i32 %md1, 0
  %md1_r = zext i1 %md1_z to i32
  ret i32 %md1_r

do_cross_mem:
  ; elem_v \in A \X B: elem_v must be a 2-tuple (VAL_SEQ len 2) with elem[0] \in A and elem[1] \in B
  %etag6 = load i32, ptr %elem_v, align 4
  %is_seq6 = icmp eq i32 %etag6, 5
  br i1 %is_seq6, label %cross_len, label %ret_false

cross_len:
  %p_len6 = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %len6 = load i64, ptr %p_len6, align 8
  %eq2 = icmp eq i64 %len6, 2
  br i1 %eq2, label %cross_chk, label %ret_false

cross_chk:
  %p_dat6 = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %dat6 = load ptr, ptr %p_dat6, align 8
  %e0 = load ptr, ptr %dat6, align 8
  %p_e1 = getelementptr inbounds ptr, ptr %dat6, i64 1
  %e1 = load ptr, ptr %p_e1, align 8
  %p_c0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %m0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %e0, ptr %c0)
  %err0 = icmp slt i32 %m0, 0
  br i1 %err0, label %ret_err, label %cross_chk1

cross_chk1:
  %ok0 = icmp ne i32 %m0, 0
  br i1 %ok0, label %cross_rhs, label %ret_false

cross_rhs:
  %p_c1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %m1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %e1, ptr %c1)
  ret i32 %m1

chk_rec_set:
  ; elem_v \in [f1 : S1, ..., fk : Sk]
  %etag7 = load i32, ptr %elem_v, align 4
  %is_r7 = icmp eq i32 %etag7, 6
  %is_f7 = icmp eq i32 %etag7, 7
  %is_rf7 = or i1 %is_r7, %is_f7
  br i1 %is_rf7, label %rs_len, label %ret_false

rs_len:
  %p_rlen = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %p_fcnt = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %fcnt = load i64, ptr %p_fcnt, align 8
  %eq_len = icmp eq i64 %rlen, %fcnt
  br i1 %eq_len, label %rs_loop_init, label %ret_false

rs_loop_init:
  %p_fitems = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %fitems = load ptr, ptr %p_fitems, align 8
  br label %rs_loop

rs_loop:
  %ri = phi i64 [ 0, %rs_loop_init ], [ %rni, %rs_next ]
  %rdone = icmp sge i64 %ri, %fcnt
  br i1 %rdone, label %ret_true, label %rs_body

rs_body:
  %fslot = getelementptr inbounds ptr, ptr %fitems, i64 %ri
  %fnode = load ptr, ptr %fslot, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %fkey = call ptr @val_make_str(ptr %arena, i32 %fsym)
  %fval = call ptr @val_func_apply(ptr %elem_v, ptr %fkey)
  %fmissing = icmp eq ptr %fval, null
  br i1 %fmissing, label %ret_false, label %rs_chk_val

rs_chk_val:
  %p_fset = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %fset = load ptr, ptr %p_fset, align 8
  %rm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %fval, ptr %fset)
  %rerr = icmp slt i32 %rm, 0
  br i1 %rerr, label %ret_err, label %rs_ok

rs_ok:
  %rb = icmp ne i32 %rm, 0
  br i1 %rb, label %rs_next, label %ret_false

rs_next:
  %rni = add i64 %ri, 1
  br label %rs_loop

chk_func_set:
  ; elem_v \in [D -> C]
  %etag8 = load i32, ptr %elem_v, align 4
  %is_sq8 = icmp eq i32 %etag8, 5
  %is_rc8 = icmp eq i32 %etag8, 6
  %is_fn8 = icmp eq i32 %etag8, 7
  %is_f1 = or i1 %is_sq8, %is_rc8
  %is_any_fn = or i1 %is_f1, %is_fn8
  br i1 %is_any_fn, label %fs_dom, label %ret_false

fs_dom:
  %p_dom_ast = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %dom_ast = load ptr, ptr %p_dom_ast, align 8
  %dom_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %dom_ast)
  %dom_err = icmp eq ptr %dom_v, null
  br i1 %dom_err, label %ret_err, label %fs_chk_dom

fs_chk_dom:
  %actual_dom = call ptr @val_func_domain(ptr %arena, ptr %elem_v)
  %dom_eq = call i32 @val_eq(ptr %actual_dom, ptr %dom_v)
  %dom_ok = icmp ne i32 %dom_eq, 0
  br i1 %dom_ok, label %fs_cod_loop_init, label %ret_false

fs_cod_loop_init:
  %dlen_p = alloca i64, align 8
  %darr = call ptr @val_set_to_array(ptr %arena, ptr %dom_v, ptr %dlen_p)
  %dlen = load i64, ptr %dlen_p, align 8
  %p_cod_ast = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %cod_ast = load ptr, ptr %p_cod_ast, align 8
  br label %fs_loop

fs_loop:
  %fi = phi i64 [ 0, %fs_cod_loop_init ], [ %fni, %fs_next ]
  %fdone = icmp sge i64 %fi, %dlen
  br i1 %fdone, label %ret_true, label %fs_body

fs_body:
  %dslot = getelementptr inbounds ptr, ptr %darr, i64 %fi
  %dk = load ptr, ptr %dslot, align 8
  %fv = call ptr @val_func_apply(ptr %elem_v, ptr %dk)
  %cm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %fv, ptr %cod_ast)
  %cerr = icmp slt i32 %cm, 0
  br i1 %cerr, label %ret_err, label %fs_ok

fs_ok:
  %cb = icmp ne i32 %cm, 0
  br i1 %cb, label %fs_next, label %ret_false

fs_next:
  %fni = add i64 %fi, 1
  br label %fs_loop

chk_call:
  ; Check Seq(S)
  %p_csym = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %s_seq = load i32, ptr @g_sym_Seq, align 4
  %is_seq_call = icmp eq i32 %csym, %s_seq
  br i1 %is_seq_call, label %do_seq_mem, label %fallback

do_seq_mem:
  %p_ccnt = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %ccnt = load i64, ptr %p_ccnt, align 8
  %one_arg = icmp eq i64 %ccnt, 1
  br i1 %one_arg, label %seq_chk_tag, label %fallback

seq_chk_tag:
  %etag9 = load i32, ptr %elem_v, align 4
  %is_sq9 = icmp eq i32 %etag9, 5
  br i1 %is_sq9, label %seq_loop_init, label %seq_chk_empty_fn

seq_chk_empty_fn:
  ; Empty VAL_FUNC or VAL_RECORD is equal to << >>
  %is_fn9 = icmp eq i32 %etag9, 7
  %is_rc9 = icmp eq i32 %etag9, 6
  %is_fr9 = or i1 %is_fn9, %is_rc9
  br i1 %is_fr9, label %seq_chk_zero, label %ret_false

seq_chk_zero:
  %p_zlen = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %zlen = load i64, ptr %p_zlen, align 8
  %is_z = icmp eq i64 %zlen, 0
  br i1 %is_z, label %ret_true, label %ret_false

seq_loop_init:
  %p_slen = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %slen = load i64, ptr %p_slen, align 8
  %p_sdat = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %sdat = load ptr, ptr %p_sdat, align 8
  %p_citems = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %citems = load ptr, ptr %p_citems, align 8
  %elem_set_ast = load ptr, ptr %citems, align 8
  br label %seq_loop

seq_loop:
  %qi = phi i64 [ 0, %seq_loop_init ], [ %qni, %seq_next ]
  %qdone = icmp sge i64 %qi, %slen
  br i1 %qdone, label %ret_true, label %seq_body

seq_body:
  %qslot = getelementptr inbounds ptr, ptr %sdat, i64 %qi
  %qel = load ptr, ptr %qslot, align 8
  %qm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %qel, ptr %elem_set_ast)
  %qerr = icmp slt i32 %qm, 0
  br i1 %qerr, label %ret_err, label %seq_ok

seq_ok:
  %qb = icmp ne i32 %qm, 0
  br i1 %qb, label %seq_next, label %ret_false

seq_next:
  %qni = add i64 %qi, 1
  br label %seq_loop

fallback:
  %set_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %set_node)
  %sv_null = icmp eq ptr %set_v, null
  br i1 %sv_null, label %ret_err, label %do_contains

do_contains:
  %in_res = call i32 @val_set_contains(ptr %set_v, ptr %elem_v)
  ret i32 %in_res

ret_true:
  ret i32 1

ret_false:
  ret i32 0

ret_err:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; Set Binary & Unary Operations
; -----------------------------------------------------------------------------
define internal i32 @eval_set_subset(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %len_p = alloca i64, align 8
  %arr = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %len_p)
  %len = load i64, ptr %len_p, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %ret_true, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %arr, i64 %i
  %el = load ptr, ptr %slot, align 8
  %in = call i32 @val_set_contains(ptr %rhs, ptr %el)
  %ok = icmp ne i32 %in, 0
  br i1 %ok, label %next, label %ret_false

next:
  %ni = add i64 %i, 1
  br label %loop

ret_true:
  ret i32 1

ret_false:
  ret i32 0
}

define internal ptr @eval_set_cup(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %l1_p = alloca i64, align 8
  %l2_p = alloca i64, align 8
  %a1 = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %l1_p)
  %a2 = call ptr @val_set_to_array(ptr %arena, ptr %rhs, ptr %l2_p)
  %l1 = load i64, ptr %l1_p, align 8
  %l2 = load i64, ptr %l2_p, align 8
  %tot = add i64 %l1, %l2
  %is_z = icmp sle i64 %tot, 0
  br i1 %is_z, label %ret_empty, label %alloc

ret_empty:
  %e = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %e

alloc:
  %bytes = shl i64 %tot, 3
  %buf = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %has1 = icmp sgt i64 %l1, 0
  br i1 %has1, label %cp1, label %chk2

cp1:
  %b1 = shl i64 %l1, 3
  call ptr @rt_memcpy(ptr %buf, ptr %a1, i64 %b1)
  br label %chk2

chk2:
  %has2 = icmp sgt i64 %l2, 0
  br i1 %has2, label %cp2, label %finish

cp2:
  %dst2 = getelementptr inbounds ptr, ptr %buf, i64 %l1
  %b2 = shl i64 %l2, 3
  call ptr @rt_memcpy(ptr %dst2, ptr %a2, i64 %b2)
  br label %finish

finish:
  %res = call ptr @val_make_set(ptr %arena, ptr %buf, i64 %tot)
  ret ptr %res
}

define internal ptr @eval_set_cap(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %l1_p = alloca i64, align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %a1 = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %l1_p)
  %l1 = load i64, ptr %l1_p, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %l1
  br i1 %done, label %finish, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %a1, i64 %i
  %el = load ptr, ptr %slot, align 8
  %in = call i32 @val_set_contains(ptr %rhs, ptr %el)
  %ok = icmp ne i32 %in, 0
  br i1 %ok, label %keep, label %next

keep:
  call void @ptrvec_push(ptr %arena, ptr %vec, ptr %el)
  br label %next

next:
  %ni = add i64 %i, 1
  br label %loop

finish:
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  ret ptr %res
}

define internal ptr @eval_set_diff(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %l1_p = alloca i64, align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %a1 = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %l1_p)
  %l1 = load i64, ptr %l1_p, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %l1
  br i1 %done, label %finish, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %a1, i64 %i
  %el = load ptr, ptr %slot, align 8
  %in = call i32 @val_set_contains(ptr %rhs, ptr %el)
  %absent = icmp eq i32 %in, 0
  br i1 %absent, label %keep, label %next

keep:
  call void @ptrvec_push(ptr %arena, ptr %vec, ptr %el)
  br label %next

next:
  %ni = add i64 %i, 1
  br label %loop

finish:
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  ret ptr %res
}

define internal ptr @eval_set_powerset(ptr %arena, ptr %s) {
entry:
  %n_p = alloca i64, align 8
  %arr = call ptr @val_set_to_array(ptr %arena, ptr %s, ptr %n_p)
  %n = load i64, ptr %n_p, align 8
  %tot = shl i64 1, %n
  %out_bytes = shl i64 %tot, 3
  %out = call ptr @arena_alloc(ptr %arena, i64 %out_bytes)
  %tmp_bytes = shl i64 %n, 3
  %tmp_sz = select i1 true, i64 %tmp_bytes, i64 8
  %has_n = icmp sgt i64 %n, 0
  %alloc_sz = select i1 %has_n, i64 %tmp_sz, i64 8
  %tmp = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  br label %mask_loop

mask_loop:
  %mask = phi i64 [ 0, %entry ], [ %nmask, %mask_next ]
  %mdone = icmp sge i64 %mask, %tot
  br i1 %mdone, label %finish, label %bit_loop

bit_loop:
  %b = phi i64 [ 0, %mask_loop ], [ %nb, %bit_next ]
  %cnt = phi i64 [ 0, %mask_loop ], [ %ncnt, %bit_next ]
  %bdone = icmp sge i64 %b, %n
  br i1 %bdone, label %make_sub, label %bit_body

bit_body:
  %bit = shl i64 1, %b
  %has = and i64 %mask, %bit
  %is_set = icmp ne i64 %has, 0
  br i1 %is_set, label %add_el, label %bit_next

add_el:
  %src_p = getelementptr inbounds ptr, ptr %arr, i64 %b
  %el = load ptr, ptr %src_p, align 8
  %dst_p = getelementptr inbounds ptr, ptr %tmp, i64 %cnt
  store ptr %el, ptr %dst_p, align 8
  %cnt1 = add i64 %cnt, 1
  br label %bit_next

bit_next:
  %ncnt = phi i64 [ %cnt, %bit_body ], [ %cnt1, %add_el ]
  %nb = add i64 %b, 1
  br label %bit_loop

make_sub:
  %sub = call ptr @val_make_set(ptr %arena, ptr %tmp, i64 %cnt)
  %oslot = getelementptr inbounds ptr, ptr %out, i64 %mask
  store ptr %sub, ptr %oslot, align 8
  br label %mask_next

mask_next:
  %nmask = add i64 %mask, 1
  br label %mask_loop

finish:
  %res = call ptr @val_make_set(ptr %arena, ptr %out, i64 %tot)
  ret ptr %res
}

define internal ptr @eval_set_union(ptr %arena, ptr %s) {
entry:
  %n_p = alloca i64, align 8
  %m_p = alloca i64, align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %arr = call ptr @val_set_to_array(ptr %arena, ptr %s, ptr %n_p)
  %n = load i64, ptr %n_p, align 8
  br label %outer

outer:
  %i = phi i64 [ 0, %entry ], [ %ni, %outer_next ]
  %odone = icmp sge i64 %i, %n
  br i1 %odone, label %finish, label %outer_body

outer_body:
  %oslot = getelementptr inbounds ptr, ptr %arr, i64 %i
  %sub = load ptr, ptr %oslot, align 8
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %sub, ptr %m_p)
  %m = load i64, ptr %m_p, align 8
  br label %inner

inner:
  %j = phi i64 [ 0, %outer_body ], [ %nj, %inner_body ]
  %idone = icmp sge i64 %j, %m
  br i1 %idone, label %outer_next, label %inner_body

inner_body:
  %islot = getelementptr inbounds ptr, ptr %sarr, i64 %j
  %el = load ptr, ptr %islot, align 8
  call void @ptrvec_push(ptr %arena, ptr %vec, ptr %el)
  %nj = add i64 %j, 1
  br label %inner

outer_next:
  %ni = add i64 %i, 1
  br label %outer

finish:
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  ret ptr %res
}

define internal ptr @eval_set_cross(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %n1_p = alloca i64, align 8
  %n2_p = alloca i64, align 8
  %pair = alloca [2 x ptr], align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %a1 = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %n1_p)
  %a2 = call ptr @val_set_to_array(ptr %arena, ptr %rhs, ptr %n2_p)
  %n1 = load i64, ptr %n1_p, align 8
  %n2 = load i64, ptr %n2_p, align 8
  br label %outer

outer:
  %i = phi i64 [ 0, %entry ], [ %ni, %outer_next ]
  %odone = icmp sge i64 %i, %n1
  br i1 %odone, label %finish, label %outer_body

outer_body:
  %s1 = getelementptr inbounds ptr, ptr %a1, i64 %i
  %e1 = load ptr, ptr %s1, align 8
  store ptr %e1, ptr %pair, align 8
  br label %inner

inner:
  %j = phi i64 [ 0, %outer_body ], [ %nj, %inner_body ]
  %idone = icmp sge i64 %j, %n2
  br i1 %idone, label %outer_next, label %inner_body

inner_body:
  %s2 = getelementptr inbounds ptr, ptr %a2, i64 %j
  %e2 = load ptr, ptr %s2, align 8
  %p1 = getelementptr inbounds [2 x ptr], ptr %pair, i64 0, i64 1
  store ptr %e2, ptr %p1, align 8
  %tup = call ptr @val_make_seq(ptr %arena, ptr %pair, i64 2)
  call void @ptrvec_push(ptr %arena, ptr %vec, ptr %tup)
  %nj = add i64 %j, 1
  br label %inner

outer_next:
  %ni = add i64 %i, 1
  br label %outer

finish:
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  ret ptr %res
}

; f @@ g: function merge (f takes precedence on overlapping keys)
define internal ptr @eval_func_merge(ptr %arena, ptr %f, ptr %g) {
entry:
  %kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %kv, i8 0, i64 24)
  %df = call ptr @val_func_domain(ptr %arena, ptr %f)
  %dg = call ptr @val_func_domain(ptr %arena, ptr %g)
  %nf_p = alloca i64, align 8
  %ng_p = alloca i64, align 8
  %af = call ptr @val_set_to_array(ptr %arena, ptr %df, ptr %nf_p)
  %ag = call ptr @val_set_to_array(ptr %arena, ptr %dg, ptr %ng_p)
  %nf = load i64, ptr %nf_p, align 8
  %ng = load i64, ptr %ng_p, align 8
  br label %loop_f

loop_f:
  %i = phi i64 [ 0, %entry ], [ %ni, %body_f ]
  %done_f = icmp sge i64 %i, %nf
  br i1 %done_f, label %loop_g, label %body_f

body_f:
  %sf = getelementptr inbounds ptr, ptr %af, i64 %i
  %kf = load ptr, ptr %sf, align 8
  %vf = call ptr @val_func_apply(ptr %f, ptr %kf)
  call void @kvvec_push(ptr %arena, ptr %kv, ptr %kf, ptr %vf)
  %ni = add i64 %i, 1
  br label %loop_f

loop_g:
  %j = phi i64 [ 0, %loop_f ], [ %nj, %next_g ]
  %done_g = icmp sge i64 %j, %ng
  br i1 %done_g, label %finish, label %body_g

body_g:
  %sg = getelementptr inbounds ptr, ptr %ag, i64 %j
  %kg = load ptr, ptr %sg, align 8
  %in_f = call i32 @val_set_contains(ptr %df, ptr %kg)
  %not_in_f = icmp eq i32 %in_f, 0
  br i1 %not_in_f, label %add_g, label %next_g

add_g:
  %vg = call ptr @val_func_apply(ptr %g, ptr %kg)
  call void @kvvec_push(ptr %arena, ptr %kv, ptr %kg, ptr %vg)
  br label %next_g

next_g:
  %nj = add i64 %j, 1
  br label %loop_g

finish:
  %items = load ptr, ptr %kv, align 8
  %p_len = getelementptr inbounds %KVVec, ptr %kv, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_func(ptr %arena, ptr %items, i64 %len)
  ret ptr %res
}

; s \o t: sequence (or string) concatenation
define internal ptr @eval_seq_concat(ptr %arena, ptr %a, ptr %b, i32 %line) {
entry:
  %ta = load i32, ptr %a, align 4
  %tb = load i32, ptr %b, align 4
  %both_str = icmp eq i32 %ta, 2
  %b_str = icmp eq i32 %tb, 2
  %do_str = and i1 %both_str, %b_str
  br i1 %do_str, label %concat_str, label %concat_seq

concat_str:
  %la_p = alloca i64, align 8
  %lb_p = alloca i64, align 8
  %p_sa = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %sa64 = load i64, ptr %p_sa, align 8
  %sa32 = trunc i64 %sa64 to i32
  %p_sb = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %sb64 = load i64, ptr %p_sb, align 8
  %sb32 = trunc i64 %sb64 to i32
  %pa = call ptr @intern_get_str(i32 %sa32, ptr %la_p)
  %pb = call ptr @intern_get_str(i32 %sb32, ptr %lb_p)
  %la = load i64, ptr %la_p, align 8
  %lb = load i64, ptr %lb_p, align 8
  %ltot = add i64 %la, %lb
  %buf = call ptr @arena_alloc(ptr %arena, i64 %ltot)
  call ptr @rt_memcpy(ptr %buf, ptr %pa, i64 %la)
  %dst2 = getelementptr inbounds i8, ptr %buf, i64 %la
  call ptr @rt_memcpy(ptr %dst2, ptr %pb, i64 %lb)
  %nsym = call i32 @intern_str(ptr %buf, i64 %ltot)
  %sres = call ptr @val_make_str(ptr %arena, i32 %nsym)
  ret ptr %sres

concat_seq:
  ; Handle VAL_SEQ (5) or empty VAL_FUNC (7) / VAL_RECORD (6)
  %p_lena = getelementptr inbounds %Val, ptr %a, i32 0, i32 3
  %lena = load i64, ptr %p_lena, align 8
  %p_lenb = getelementptr inbounds %Val, ptr %b, i32 0, i32 3
  %lenb = load i64, ptr %p_lenb, align 8
  %p_da = getelementptr inbounds %Val, ptr %a, i32 0, i32 5
  %da = load ptr, ptr %p_da, align 8
  %p_db = getelementptr inbounds %Val, ptr %b, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %tot = add i64 %lena, %lenb
  %is_z = icmp sle i64 %tot, 0
  br i1 %is_z, label %ret_empty_seq, label %alloc_seq

ret_empty_seq:
  %es = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %es

alloc_seq:
  %bytes = shl i64 %tot, 3
  %arr = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %ha = icmp sgt i64 %lena, 0
  br i1 %ha, label %cp_a, label %chk_b

cp_a:
  %ba = shl i64 %lena, 3
  call ptr @rt_memcpy(ptr %arr, ptr %da, i64 %ba)
  br label %chk_b

chk_b:
  %hb = icmp sgt i64 %lenb, 0
  br i1 %hb, label %cp_b, label %mk_seq

cp_b:
  %db_dst = getelementptr inbounds ptr, ptr %arr, i64 %lena
  %bb = shl i64 %lenb, 3
  call ptr @rt_memcpy(ptr %db_dst, ptr %db, i64 %bb)
  br label %mk_seq

mk_seq:
  %qres = call ptr @val_make_seq(ptr %arena, ptr %arr, i64 %tot)
  ret ptr %qres
}

; Recursive helper for [f1 : S1, ..., fk : Sk] (record set enumeration)
define internal i32 @eval_rec_set_rec(ptr %arena, ptr %fkeys, ptr %fsets, ptr %flens, i64 %nf, i64 %idx, ptr %cur_kvs, ptr %out_vec) {
entry:
  %done = icmp sge i64 %idx, %nf
  br i1 %done, label %emit, label %loop_init

emit:
  %rec = call ptr @val_make_record(ptr %arena, ptr %cur_kvs, i64 %nf)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %rec)
  ret i32 0

loop_init:
  %kslot = getelementptr inbounds ptr, ptr %fkeys, i64 %idx
  %key = load ptr, ptr %kslot, align 8
  %sslot = getelementptr inbounds ptr, ptr %fsets, i64 %idx
  %sarr = load ptr, ptr %sslot, align 8
  %lslot = getelementptr inbounds i64, ptr %flens, i64 %idx
  %slen = load i64, ptr %lslot, align 8
  %kv_slot = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %idx
  store ptr %key, ptr %kv_slot, align 8
  %kv_val_p = getelementptr inbounds %KVEntry, ptr %kv_slot, i32 0, i32 1
  %nidx = add i64 %idx, 1
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %body ]
  %ldone = icmp sge i64 %i, %slen
  br i1 %ldone, label %ret_ok, label %body

body:
  %eslot = getelementptr inbounds ptr, ptr %sarr, i64 %i
  %el = load ptr, ptr %eslot, align 8
  store ptr %el, ptr %kv_val_p, align 8
  call i32 @eval_rec_set_rec(ptr %arena, ptr %fkeys, ptr %fsets, ptr %flens, i64 %nf, i64 %nidx, ptr %cur_kvs, ptr %out_vec)
  %ni = add i64 %i, 1
  br label %loop

ret_ok:
  ret i32 0
}

define internal ptr @eval_record_set(ptr %arena, ptr %env, ptr %fields, i64 %count) {
entry:
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %fkeys_b = shl i64 %count, 3
  %fkeys = call ptr @arena_alloc(ptr %arena, i64 %fkeys_b)
  %fsets = call ptr @arena_alloc(ptr %arena, i64 %fkeys_b)
  %flens = call ptr @arena_alloc(ptr %arena, i64 %fkeys_b)
  %kv_b = shl i64 %count, 4
  %cur_kvs = call ptr @arena_alloc(ptr %arena, i64 %kv_b)
  %tmp_len = alloca i64, align 8
  br label %prep_loop

prep_loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %prep_ok ]
  %pdone = icmp sge i64 %i, %count
  br i1 %pdone, label %do_rec, label %prep_body

prep_body:
  %fslot = getelementptr inbounds ptr, ptr %fields, i64 %i
  %fnode = load ptr, ptr %fslot, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %kval = call ptr @val_make_str(ptr %arena, i32 %fsym)
  %ks = getelementptr inbounds ptr, ptr %fkeys, i64 %i
  store ptr %kval, ptr %ks, align 8
  %p_c0 = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %sval = call ptr @eval_expr(ptr %arena, ptr %env, ptr %c0)
  %err = icmp eq ptr %sval, null
  br i1 %err, label %ret_null, label %prep_ok

prep_ok:
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %sval, ptr %tmp_len)
  %slen = load i64, ptr %tmp_len, align 8
  %ss = getelementptr inbounds ptr, ptr %fsets, i64 %i
  store ptr %sarr, ptr %ss, align 8
  %ls = getelementptr inbounds i64, ptr %flens, i64 %i
  store i64 %slen, ptr %ls, align 8
  %ni = add i64 %i, 1
  br label %prep_loop

do_rec:
  call i32 @eval_rec_set_rec(ptr %arena, ptr %fkeys, ptr %fsets, ptr %flens, i64 %count, i64 0, ptr %cur_kvs, ptr %vec)
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  ret ptr %res

ret_null:
  ret ptr null
}

; Recursive helper for [D -> C] (function set enumeration)
define internal void @eval_func_set_rec(ptr %arena, ptr %darr, i64 %dlen, ptr %carr, i64 %clen, i64 %idx, ptr %cur_kvs, ptr %out_vec) {
entry:
  %done = icmp sge i64 %idx, %dlen
  br i1 %done, label %emit, label %loop_init

emit:
  %fn = call ptr @val_make_func(ptr %arena, ptr %cur_kvs, i64 %dlen)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %fn)
  ret void

loop_init:
  %dslot = getelementptr inbounds ptr, ptr %darr, i64 %idx
  %dk = load ptr, ptr %dslot, align 8
  %kv_slot = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %idx
  store ptr %dk, ptr %kv_slot, align 8
  %kv_vp = getelementptr inbounds %KVEntry, ptr %kv_slot, i32 0, i32 1
  %nidx = add i64 %idx, 1
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %body ]
  %ldone = icmp sge i64 %i, %clen
  br i1 %ldone, label %ret_blk, label %body

body:
  %cslot = getelementptr inbounds ptr, ptr %carr, i64 %i
  %cv = load ptr, ptr %cslot, align 8
  store ptr %cv, ptr %kv_vp, align 8
  call void @eval_func_set_rec(ptr %arena, ptr %darr, i64 %dlen, ptr %carr, i64 %clen, i64 %nidx, ptr %cur_kvs, ptr %out_vec)
  %ni = add i64 %i, 1
  br label %loop

ret_blk:
  ret void
}

define internal ptr @eval_func_set(ptr %arena, ptr %dom_v, ptr %cod_v) {
entry:
  %dlen_p = alloca i64, align 8
  %clen_p = alloca i64, align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %darr = call ptr @val_set_to_array(ptr %arena, ptr %dom_v, ptr %dlen_p)
  %carr = call ptr @val_set_to_array(ptr %arena, ptr %cod_v, ptr %clen_p)
  %dlen = load i64, ptr %dlen_p, align 8
  %clen = load i64, ptr %clen_p, align 8
  %has_d = icmp sgt i64 %dlen, 0
  %kv_b = shl i64 %dlen, 4
  %alloc_b = select i1 %has_d, i64 %kv_b, i64 16
  %cur_kvs = call ptr @arena_alloc(ptr %arena, i64 %alloc_b)
  call void @eval_func_set_rec(ptr %arena, ptr %darr, i64 %dlen, ptr %carr, i64 %clen, i64 0, ptr %cur_kvs, ptr %vec)
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  ret ptr %res
}

; -----------------------------------------------------------------------------
; Unified Bound-Variable Iterator for \A, \E (expr & action), CHOOSE,
; {x \in S : P}, {e : bounds}, and [bounds |-> e].
; -----------------------------------------------------------------------------
%ActionExistsCtx = type { ptr, i32, ptr }  ; { cur_partial, is_init, out_list }

; Helper: push tuple destructuring bindings recursively onto stack %Env and recurse to next bound.
define internal i32 @eval_tuple_bind_rec(ptr %arena, ptr %env, ptr %var_syms, i64 %nvars, i64 %vi, ptr %tup_elems, ptr %bounds, i64 %next_b_idx, i64 %b_cnt, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len) {
entry:
  %done = icmp sge i64 %vi, %nvars
  br i1 %done, label %recurse_bounds, label %bind_one

recurse_bounds:
  %r = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %bounds, i64 %next_b_idx, i64 %b_cnt, i64 0, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len)
  ret i32 %r

bind_one:
  %s_p = getelementptr inbounds i32, ptr %var_syms, i64 %vi
  %vsym = load i32, ptr %s_p, align 4
  %e_p = getelementptr inbounds ptr, ptr %tup_elems, i64 %vi
  %vel = load ptr, ptr %e_p, align 8
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %vsym, ptr %vel, i32 0)
  %nvi = add i64 %vi, 1
  %r2 = call i32 @eval_tuple_bind_rec(ptr %arena, ptr %nenv, ptr %var_syms, i64 %nvars, i64 %nvi, ptr %tup_elems, ptr %bounds, i64 %next_b_idx, i64 %b_cnt, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len)
  ret i32 %r2
}

; Return codes: 0 = continue, 2 = short-circuit FALSE (\A), 3 = short-circuit TRUE (\E/CHOOSE), -1 = error
define internal i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %bounds, i64 %b_idx, i64 %b_cnt, i64 %v_idx, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len) {
entry:
  %all_done = icmp sge i64 %b_idx, %b_cnt
  br i1 %all_done, label %leaf, label %get_bound

leaf:
  switch i32 %mode, label %ret_cont [
    i32 0, label %leaf_forall
    i32 1, label %leaf_exists
    i32 2, label %leaf_setmap
    i32 3, label %leaf_funcdef
    i32 4, label %leaf_act_exists
    i32 5, label %leaf_choose
    i32 6, label %leaf_filter
  ]

leaf_forall:
  %bf = call i32 @eval_bool(ptr %arena, ptr %env, ptr %body)
  %bf_err = icmp slt i32 %bf, 0
  br i1 %bf_err, label %ret_err, label %leaf_fa_chk

leaf_fa_chk:
  %bf_false = icmp eq i32 %bf, 0
  br i1 %bf_false, label %ret_sc_false, label %ret_cont

leaf_exists:
  %be = call i32 @eval_bool(ptr %arena, ptr %env, ptr %body)
  %be_err = icmp slt i32 %be, 0
  br i1 %be_err, label %ret_err, label %leaf_ex_chk

leaf_ex_chk:
  %be_true = icmp ne i32 %be, 0
  br i1 %be_true, label %ret_sc_true, label %ret_cont

leaf_setmap:
  %mv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %body)
  %mv_err = icmp eq ptr %mv, null
  br i1 %mv_err, label %ret_err, label %leaf_sm_push

leaf_sm_push:
  call void @ptrvec_push(ptr %arena, ptr %acc, ptr %mv)
  ret i32 0

leaf_funcdef:
  %fv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %body)
  %fv_err = icmp eq ptr %fv, null
  br i1 %fv_err, label %ret_err, label %leaf_fd_key

leaf_fd_key:
  %single_k = icmp eq i64 %key_len, 1
  br i1 %single_k, label %fd_k1, label %fd_ktup

fd_k1:
  %k0 = load ptr, ptr %key_buf, align 8
  call void @kvvec_push(ptr %arena, ptr %acc, ptr %k0, ptr %fv)
  ret i32 0

fd_ktup:
  %ktup = call ptr @val_make_seq(ptr %arena, ptr %key_buf, i64 %key_len)
  call void @kvvec_push(ptr %arena, ptr %acc, ptr %ktup, ptr %fv)
  ret i32 0

leaf_act_exists:
  %act_ps = load ptr, ptr %acc, align 8
  %p_is_init = getelementptr inbounds %ActionExistsCtx, ptr %acc, i32 0, i32 1
  %is_init = load i32, ptr %p_is_init, align 4
  %p_olist = getelementptr inbounds %ActionExistsCtx, ptr %acc, i32 0, i32 2
  %olist = load ptr, ptr %p_olist, align 8
  %cloned = call ptr @state_clone(ptr %arena, ptr %act_ps)
  %aenv = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %aenv, ptr %env, i64 48)
  %init_b = icmp ne i32 %is_init, 0
  br i1 %init_b, label %ae_init, label %ae_next

ae_init:
  %p_acur = getelementptr inbounds %Env, ptr %aenv, i32 0, i32 1
  store ptr %cloned, ptr %p_acur, align 8
  br label %ae_run

ae_next:
  %p_anxt = getelementptr inbounds %Env, ptr %aenv, i32 0, i32 2
  store ptr %cloned, ptr %p_anxt, align 8
  br label %ae_run

ae_run:
  %ar = call i32 @eval_action(ptr %arena, ptr %aenv, ptr %body, ptr %cloned, i32 %is_init, ptr %olist)
  %aerr = icmp slt i32 %ar, 0
  br i1 %aerr, label %ret_err, label %ret_cont

leaf_choose:
  %bc = call i32 @eval_bool(ptr %arena, ptr %env, ptr %body)
  %bc_err = icmp slt i32 %bc, 0
  br i1 %bc_err, label %ret_err, label %leaf_ch_chk

leaf_ch_chk:
  %bc_true = icmp ne i32 %bc, 0
  br i1 %bc_true, label %leaf_ch_hit, label %ret_cont

leaf_ch_hit:
  %ch_val = load ptr, ptr %key_buf, align 8
  store ptr %ch_val, ptr %acc, align 8
  ret i32 3

leaf_filter:
  %bfl = call i32 @eval_bool(ptr %arena, ptr %env, ptr %body)
  %bfl_err = icmp slt i32 %bfl, 0
  br i1 %bfl_err, label %ret_err, label %leaf_fl_chk

leaf_fl_chk:
  %bfl_true = icmp ne i32 %bfl, 0
  br i1 %bfl_true, label %leaf_fl_push, label %ret_cont

leaf_fl_push:
  %fl_val = load ptr, ptr %key_buf, align 8
  call void @ptrvec_push(ptr %arena, ptr %acc, ptr %fl_val)
  ret i32 0

get_bound:
  %bslot = getelementptr inbounds ptr, ptr %bounds, i64 %b_idx
  %bnode = load ptr, ptr %bslot, align 8
  %p_dom = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 5
  %dom_ast = load ptr, ptr %p_dom, align 8
  %dom_null = icmp eq ptr %dom_ast, null
  br i1 %dom_null, label %err_inf, label %eval_dom

err_inf:
  %p_bln = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 2
  %bln = load i32, ptr %p_bln, align 4
  call ptr @eval_err(ptr @.str_err_infset, i32 %bln)
  ret i32 -1

eval_dom:
  %dom_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %dom_ast)
  %dv_null = icmp eq ptr %dom_v, null
  br i1 %dv_null, label %ret_err, label %mat_dom

mat_dom:
  %dlen_p = alloca i64, align 8
  %darr = call ptr @val_set_to_array(ptr %arena, ptr %dom_v, ptr %dlen_p)
  %dlen = load i64, ptr %dlen_p, align 8
  %p_bflags = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 3
  %bflags = load i32, ptr %p_bflags, align 4
  %is_tup_bit = and i32 %bflags, 8
  %is_tup = icmp ne i32 %is_tup_bit, 0
  %p_vcnt = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %vcnt_raw = load i64, ptr %p_vcnt, align 8
  %has_vcnt = icmp sgt i64 %vcnt_raw, 0
  %vcnt = select i1 %has_vcnt, i64 %vcnt_raw, i64 1
  %p_vsyms = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 8
  %vsyms = load ptr, ptr %p_vsyms, align 8
  %p_sym0 = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %sym0 = load i32, ptr %p_sym0, align 4
  br i1 %is_tup, label %tup_loop, label %var_loop_prep

; Tuple destructuring: <<v1, ..., vk>> \in D
tup_loop:
  %ti = phi i64 [ 0, %mat_dom ], [ %nti, %tup_next ]
  %tdone = icmp sge i64 %ti, %dlen
  br i1 %tdone, label %ret_cont, label %tup_body

tup_body:
  %tslot = getelementptr inbounds ptr, ptr %darr, i64 %ti
  %tel = load ptr, ptr %tslot, align 8
  %ttag = load i32, ptr %tel, align 4
  %is_seq = icmp eq i32 %ttag, 5
  br i1 %is_seq, label %tup_chk_len, label %tup_next

tup_chk_len:
  %p_tlen = getelementptr inbounds %Val, ptr %tel, i32 0, i32 3
  %tlen = load i64, ptr %p_tlen, align 8
  %len_ok = icmp eq i64 %tlen, %vcnt
  br i1 %len_ok, label %tup_bind, label %tup_next

tup_bind:
  %p_tdat = getelementptr inbounds %Val, ptr %tel, i32 0, i32 5
  %tdat = load ptr, ptr %p_tdat, align 8
  %kslot_t = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %tel, ptr %kslot_t, align 8
  %nkl_t = add i64 %key_len, 1
  %nb_t = add i64 %b_idx, 1
  %tr = call i32 @eval_tuple_bind_rec(ptr %arena, ptr %env, ptr %vsyms, i64 %vcnt, i64 0, ptr %tdat, ptr %bounds, i64 %nb_t, i64 %b_cnt, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_t)
  %t_stop = icmp ne i32 %tr, 0
  br i1 %t_stop, label %ret_tr, label %tup_next

ret_tr:
  ret i32 %tr

tup_next:
  %nti = add i64 %ti, 1
  br label %tup_loop

; Normal single or multi-variable bound: v_0, v_1, ..., v_{vcnt-1} \in D
var_loop_prep:
  %use_arr = icmp ne ptr %vsyms, null
  %has_arr = and i1 %use_arr, %has_vcnt
  br i1 %has_arr, label %load_arr_sym, label %use_sym0

load_arr_sym:
  %vs_p = getelementptr inbounds i32, ptr %vsyms, i64 %v_idx
  %vs_a = load i32, ptr %vs_p, align 4
  br label %have_sym

use_sym0:
  br label %have_sym

have_sym:
  %cur_sym = phi i32 [ %vs_a, %load_arr_sym ], [ %sym0, %use_sym0 ]
  %nv_idx = add i64 %v_idx, 1
  %more_vars = icmp slt i64 %nv_idx, %vcnt
  %nb_next = add i64 %b_idx, 1
  %next_b = select i1 %more_vars, i64 %b_idx, i64 %nb_next
  %next_v = select i1 %more_vars, i64 %nv_idx, i64 0
  %nkl_v = add i64 %key_len, 1
  %nenv_v = alloca %Env, align 8
  br label %var_loop

var_loop:
  %i = phi i64 [ 0, %have_sym ], [ %ni, %var_next ]
  %vdone = icmp sge i64 %i, %dlen
  br i1 %vdone, label %ret_cont, label %var_body

var_body:
  %eslot = getelementptr inbounds ptr, ptr %darr, i64 %i
  %el = load ptr, ptr %eslot, align 8
  %kslot_v = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %el, ptr %kslot_v, align 8
  call void @env_push(ptr %nenv_v, ptr %env, i32 %cur_sym, ptr %el, i32 0)
  %vr = call i32 @eval_bounds_iter(ptr %arena, ptr %nenv_v, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_v)
  %v_stop = icmp ne i32 %vr, 0
  br i1 %v_stop, label %ret_vr, label %var_next

ret_vr:
  ret i32 %vr

var_next:
  %ni = add i64 %i, 1
  br label %var_loop

ret_cont:
  ret i32 0

ret_sc_false:
  ret i32 2

ret_sc_true:
  ret i32 3

ret_err:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; EXCEPT Recursive Path Updater:
; @eval_except_path(arena, env, cur_func, path_items, p_idx, p_len, val_ast, line)
; -----------------------------------------------------------------------------
define internal ptr @eval_except_path(ptr %arena, ptr %env, ptr %cur_func, ptr %path_items, i64 %p_idx, i64 %p_len, ptr %val_ast, i32 %line) {
entry:
  %pslot = getelementptr inbounds ptr, ptr %path_items, i64 %p_idx
  %pnode = load ptr, ptr %pslot, align 8
  %key_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %pnode)
  %kerr = icmp eq ptr %key_v, null
  br i1 %kerr, label %ret_null, label %lookup_old

lookup_old:
  %old_v = call ptr @val_func_apply(ptr %cur_func, ptr %key_v)
  %missing = icmp eq ptr %old_v, null
  br i1 %missing, label %ret_unchanged, label %chk_last

ret_unchanged:
  ; In TLA+, EXCEPT on a key outside DOMAIN f leaves f unchanged
  ret ptr %cur_func

chk_last:
  %np_idx = add i64 %p_idx, 1
  %is_last = icmp sge i64 %np_idx, %p_len
  br i1 %is_last, label %eval_leaf, label %eval_nested

eval_leaf:
  %env_at = alloca %Env, align 8
  call void @env_push(ptr %env_at, ptr %env, i32 -1, ptr %old_v, i32 0)
  %new_v = call ptr @eval_expr(ptr %arena, ptr %env_at, ptr %val_ast)
  %nerr = icmp eq ptr %new_v, null
  br i1 %nerr, label %ret_null, label %do_update

eval_nested:
  %sub_v = call ptr @eval_except_path(ptr %arena, ptr %env, ptr %old_v, ptr %path_items, i64 %np_idx, i64 %p_len, ptr %val_ast, i32 %line)
  %serr = icmp eq ptr %sub_v, null
  br i1 %serr, label %ret_null, label %do_update

do_update:
  %upd_v = phi ptr [ %new_v, %eval_leaf ], [ %sub_v, %eval_nested ]
  %res = call ptr @val_func_update(ptr %arena, ptr %cur_func, ptr %key_v, ptr %upd_v)
  ret ptr %res

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Operator Invocation Helpers
; -----------------------------------------------------------------------------
; Recursively bind evaluated values (or op-defs) onto stack %Env and evaluate op body.
define internal ptr @eval_call_op_bind(ptr %arena, ptr %call_env, ptr %body_env, ptr %param_syms, i64 %nparams, i64 %idx, ptr %arg_nodes, i64 %argc, ptr %op_body) {
entry:
  %done = icmp sge i64 %idx, %nparams
  br i1 %done, label %run_body, label %bind_param

run_body:
  %res = call ptr @eval_expr(ptr %arena, ptr %body_env, ptr %op_body)
  ret ptr %res

bind_param:
  %ps_p = getelementptr inbounds i32, ptr %param_syms, i64 %idx
  %psym = load i32, ptr %ps_p, align 4
  %aslot = getelementptr inbounds ptr, ptr %arg_nodes, i64 %idx
  %anode = load ptr, ptr %aslot, align 8
  ; Check if anode is a LAMBDA (AST_OP_DEF = 42) or bare AST_IDENT naming an operator (higher-order arg)
  %ak = load i32, ptr %anode, align 4
  %is_lam = icmp eq i32 %ak, 42
  br i1 %is_lam, label %bind_ho_op, label %chk_is_id

chk_is_id:
  %is_id = icmp eq i32 %ak, 4
  br i1 %is_id, label %chk_ho, label %eval_arg

chk_ho:
  %p_asym = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 1
  %asym = load i32, ptr %p_asym, align 4
  %lk_p = alloca i32, align 4
  %loc = call ptr @env_lookup_local(ptr %call_env, i32 %asym, ptr %lk_p)
  %lk = load i32, ptr %lk_p, align 4
  %loc_is_op = icmp eq i32 %lk, 2
  br i1 %loc_is_op, label %bind_ho_op, label %chk_ho_mod

chk_ho_mod:
  %loc_is_val = icmp ne i32 %lk, 0
  br i1 %loc_is_val, label %eval_arg, label %chk_ho_mod2

chk_ho_mod2:
  %vidx = call i32 @env_resolve_var_idx(ptr %call_env, i32 %asym)
  %is_var = icmp sge i32 %vidx, 0
  br i1 %is_var, label %eval_arg, label %chk_ho_mod3

chk_ho_mod3:
  %cmod = load ptr, ptr %call_env, align 8
  %mop = call ptr @module_find_op(ptr %cmod, i32 %asym)
  %has_mop = icmp ne ptr %mop, null
  br i1 %has_mop, label %chk_ho_arity, label %eval_arg

chk_ho_arity:
  %p_mcnt = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 9
  %mcnt = load i64, ptr %p_mcnt, align 8
  %is_paramed = icmp sgt i64 %mcnt, 0
  br i1 %is_paramed, label %bind_ho_op, label %eval_arg

bind_ho_op:
  %ho_op = phi ptr [ %anode, %bind_param ], [ %loc, %chk_ho ], [ %mop, %chk_ho_arity ]
  %nenv_ho = alloca %Env, align 8
  call void @env_push(ptr %nenv_ho, ptr %body_env, i32 %psym, ptr %ho_op, i32 2)
  %nidx_ho = add i64 %idx, 1
  %r_ho = call ptr @eval_call_op_bind(ptr %arena, ptr %call_env, ptr %nenv_ho, ptr %param_syms, i64 %nparams, i64 %nidx_ho, ptr %arg_nodes, i64 %argc, ptr %op_body)
  ret ptr %r_ho

eval_arg:
  %aval = call ptr @eval_expr(ptr %arena, ptr %call_env, ptr %anode)
  %aerr = icmp eq ptr %aval, null
  br i1 %aerr, label %ret_null, label %push_val

push_val:
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %body_env, i32 %psym, ptr %aval, i32 0)
  %nidx = add i64 %idx, 1
  %r = call ptr @eval_call_op_bind(ptr %arena, ptr %call_env, ptr %nenv, ptr %param_syms, i64 %nparams, i64 %nidx, ptr %arg_nodes, i64 %argc, ptr %op_body)
  ret ptr %r

ret_null:
  ret ptr null
}

; Call a 1-arg or 2-arg TLA+ operator (given by AST node: AST_IDENT or AST_OP_DEF) on pre-evaluated %Val*s.
define internal ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %op_arg_node, ptr %v0, ptr %v1, i64 %nvals, i32 %line) {
entry:
  %k = load i32, ptr %op_arg_node, align 4
  %is_def = icmp eq i32 %k, 42
  br i1 %is_def, label %have_op, label %lookup_id

lookup_id:
  %p_sym = getelementptr inbounds %AstNode, ptr %op_arg_node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %lk_p = alloca i32, align 4
  %loc = call ptr @env_lookup_local(ptr %env, i32 %sym, ptr %lk_p)
  %lk = load i32, ptr %lk_p, align 4
  %is_loc_op = icmp eq i32 %lk, 2
  br i1 %is_loc_op, label %have_op, label %lookup_mod

lookup_mod:
  %mod = load ptr, ptr %env, align 8
  %mop = call ptr @module_find_op(ptr %mod, i32 %sym)
  %found = icmp ne ptr %mop, null
  br i1 %found, label %have_op, label %err_op

err_op:
  %e = call ptr @eval_err(ptr @.str_err_op, i32 %line)
  ret ptr %e

have_op:
  %op_def = phi ptr [ %op_arg_node, %entry ], [ %loc, %lookup_id ], [ %mop, %lookup_mod ]
  %p_psyms = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 8
  %psyms = load ptr, ptr %p_psyms, align 8
  %p_body = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %s0 = load i32, ptr %psyms, align 4
  %e1 = alloca %Env, align 8
  call void @env_push(ptr %e1, ptr %env, i32 %s0, ptr %v0, i32 0)
  %has2 = icmp sge i64 %nvals, 2
  br i1 %has2, label %push2, label %run1

push2:
  %p_s1 = getelementptr inbounds i32, ptr %psyms, i64 1
  %s1 = load i32, ptr %p_s1, align 4
  %e2 = alloca %Env, align 8
  call void @env_push(ptr %e2, ptr %e1, i32 %s1, ptr %v1, i32 0)
  %r2 = call ptr @eval_expr(ptr %arena, ptr %e2, ptr %body)
  ret ptr %r2

run1:
  %r1 = call ptr @eval_expr(ptr %arena, ptr %e1, ptr %body)
  ret ptr %r1
}

; -----------------------------------------------------------------------------
; Permutations(S) helper (backtracking over n elements)
; -----------------------------------------------------------------------------
define internal void @eval_perms_rec(ptr %arena, ptr %elems, i64 %n, i64 %idx, ptr %used, ptr %cur_kvs, ptr %out_vec) {
entry:
  %done = icmp sge i64 %idx, %n
  br i1 %done, label %emit, label %loop_init

emit:
  %fn = call ptr @val_make_func(ptr %arena, ptr %cur_kvs, i64 %n)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %fn)
  ret void

loop_init:
  %kslot = getelementptr inbounds ptr, ptr %elems, i64 %idx
  %dk = load ptr, ptr %kslot, align 8
  %kv_slot = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %idx
  store ptr %dk, ptr %kv_slot, align 8
  %kv_vp = getelementptr inbounds %KVEntry, ptr %kv_slot, i32 0, i32 1
  %nidx = add i64 %idx, 1
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %next ]
  %ldone = icmp sge i64 %i, %n
  br i1 %ldone, label %ret_blk, label %body

body:
  %uslot = getelementptr inbounds i8, ptr %used, i64 %i
  %u = load i8, ptr %uslot, align 1
  %is_u = icmp ne i8 %u, 0
  br i1 %is_u, label %next, label %take

take:
  store i8 1, ptr %uslot, align 1
  %vslot = getelementptr inbounds ptr, ptr %elems, i64 %i
  %dv = load ptr, ptr %vslot, align 8
  store ptr %dv, ptr %kv_vp, align 8
  call void @eval_perms_rec(ptr %arena, ptr %elems, i64 %n, i64 %nidx, ptr %used, ptr %cur_kvs, ptr %out_vec)
  store i8 0, ptr %uslot, align 1
  br label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_blk:
  ret void
}

; Format signed i64 into a stack buffer and intern as VAL_STR
define internal ptr @eval_i64_to_val_str(ptr %arena, i64 %val) {
entry:
  %buf = alloca [32 x i8], align 1
  %is_zero = icmp eq i64 %val, 0
  br i1 %is_zero, label %do_zero, label %chk_neg

do_zero:
  store i8 48, ptr %buf, align 1
  %zsym = call i32 @intern_str(ptr %buf, i64 1)
  %zv = call ptr @val_make_str(ptr %arena, i32 %zsym)
  ret ptr %zv

chk_neg:
  %neg = icmp slt i64 %val, 0
  %neg_v = sub i64 0, %val
  %abs_v = select i1 %neg, i64 %neg_v, i64 %val
  br label %rev_loop

rev_loop:
  %cur = phi i64 [ %abs_v, %chk_neg ], [ %ncur, %rev_body ]
  %pos = phi i64 [ 31, %chk_neg ], [ %npos, %rev_body ]
  %done = icmp eq i64 %cur, 0
  br i1 %done, label %maybe_sign, label %rev_body

rev_body:
  %rem = urem i64 %cur, 10
  %ch = add i64 %rem, 48
  %ch8 = trunc i64 %ch to i8
  %slot = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %pos
  store i8 %ch8, ptr %slot, align 1
  %ncur = udiv i64 %cur, 10
  %npos = sub i64 %pos, 1
  br label %rev_loop

maybe_sign:
  br i1 %neg, label %put_minus, label %finish

put_minus:
  %mslot = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %pos
  store i8 45, ptr %mslot, align 1
  %mpos = sub i64 %pos, 1
  br label %finish

finish:
  %start_m1 = phi i64 [ %pos, %maybe_sign ], [ %mpos, %put_minus ]
  %start = add i64 %start_m1, 1
  %len = sub i64 32, %start
  %sptr = getelementptr inbounds [32 x i8], ptr %buf, i64 0, i64 %start
  %sym = call i32 @intern_str(ptr %sptr, i64 %len)
  %res = call ptr @val_make_str(ptr %arena, i32 %sym)
  ret ptr %res
}

; -----------------------------------------------------------------------------
; Standard Library Built-in Dispatcher:
; @eval_builtin_call(arena, env, sym_id, args, argc, line, out_handled) -> ptr
; Sets *out_handled = 1 if sym_id was a built-in (even if error/null returned).
; -----------------------------------------------------------------------------
define internal ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %sym_id, ptr %args, i64 %argc, i32 %line, ptr %out_handled) {
entry:
  store i32 0, ptr %out_handled, align 4

  ; --- Sequences: Len(s) ---
  %s_len = load i32, ptr @g_sym_Len, align 4
  %is_len = icmp eq i32 %sym_id, %s_len
  br i1 %is_len, label %bi_len, label %chk_head

bi_len:
  store i32 1, ptr %out_handled, align 4
  %a0_len = load ptr, ptr %args, align 8
  %v0_len = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_len)
  %e_len = icmp eq ptr %v0_len, null
  br i1 %e_len, label %ret_null, label %bi_len_ok

bi_len_ok:
  %p_l = getelementptr inbounds %Val, ptr %v0_len, i32 0, i32 3
  %lv = load i64, ptr %p_l, align 8
  %r_len = call ptr @val_make_int(ptr %arena, i64 %lv)
  ret ptr %r_len

  ; --- Sequences: Head(s) ---
chk_head:
  %s_head = load i32, ptr @g_sym_Head, align 4
  %is_head = icmp eq i32 %sym_id, %s_head
  br i1 %is_head, label %bi_head, label %chk_tail

bi_head:
  store i32 1, ptr %out_handled, align 4
  %a0_h = load ptr, ptr %args, align 8
  %v0_h = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_h)
  %e_h = icmp eq ptr %v0_h, null
  br i1 %e_h, label %ret_null, label %bi_head_chk

bi_head_chk:
  %p_hl = getelementptr inbounds %Val, ptr %v0_h, i32 0, i32 3
  %hl = load i64, ptr %p_hl, align 8
  %h_empty = icmp sle i64 %hl, 0
  br i1 %h_empty, label %err_emptyseq, label %bi_head_ok

bi_head_ok:
  %p_hd = getelementptr inbounds %Val, ptr %v0_h, i32 0, i32 5
  %hd = load ptr, ptr %p_hd, align 8
  %h0 = load ptr, ptr %hd, align 8
  ret ptr %h0

  ; --- Sequences: Tail(s) ---
chk_tail:
  %s_tail = load i32, ptr @g_sym_Tail, align 4
  %is_tail = icmp eq i32 %sym_id, %s_tail
  br i1 %is_tail, label %bi_tail, label %chk_append

bi_tail:
  store i32 1, ptr %out_handled, align 4
  %a0_t = load ptr, ptr %args, align 8
  %v0_t = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_t)
  %e_t = icmp eq ptr %v0_t, null
  br i1 %e_t, label %ret_null, label %bi_tail_chk

bi_tail_chk:
  %p_tl = getelementptr inbounds %Val, ptr %v0_t, i32 0, i32 3
  %tl = load i64, ptr %p_tl, align 8
  %t_empty = icmp sle i64 %tl, 0
  br i1 %t_empty, label %err_emptyseq, label %bi_tail_ok

bi_tail_ok:
  %p_td = getelementptr inbounds %Val, ptr %v0_t, i32 0, i32 5
  %td = load ptr, ptr %p_td, align 8
  %t_sub = getelementptr inbounds ptr, ptr %td, i64 1
  %t_nlen = sub i64 %tl, 1
  %r_tail = call ptr @val_make_seq(ptr %arena, ptr %t_sub, i64 %t_nlen)
  ret ptr %r_tail

err_emptyseq:
  %ees = call ptr @eval_err(ptr @.str_err_emptyseq, i32 %line)
  ret ptr %ees

  ; --- Sequences: Append(s, e) ---
chk_append:
  %s_app = load i32, ptr @g_sym_Append, align 4
  %is_app = icmp eq i32 %sym_id, %s_app
  br i1 %is_app, label %bi_append, label %chk_subseq

bi_append:
  store i32 1, ptr %out_handled, align 4
  %a0_ap = load ptr, ptr %args, align 8
  %a1_ap_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_ap = load ptr, ptr %a1_ap_p, align 8
  %v0_ap = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ap)
  %e0_ap = icmp eq ptr %v0_ap, null
  br i1 %e0_ap, label %ret_null, label %bi_app_v1

bi_app_v1:
  %v1_ap = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_ap)
  %e1_ap = icmp eq ptr %v1_ap, null
  br i1 %e1_ap, label %ret_null, label %bi_app_do

bi_app_do:
  %p_apl = getelementptr inbounds %Val, ptr %v0_ap, i32 0, i32 3
  %apl = load i64, ptr %p_apl, align 8
  %p_apd = getelementptr inbounds %Val, ptr %v0_ap, i32 0, i32 5
  %apd = load ptr, ptr %p_apd, align 8
  %n_apl = add i64 %apl, 1
  %ap_bytes = shl i64 %n_apl, 3
  %ap_arr = call ptr @arena_alloc(ptr %arena, i64 %ap_bytes)
  %ap_has = icmp sgt i64 %apl, 0
  br i1 %ap_has, label %bi_app_cp, label %bi_app_end

bi_app_cp:
  %old_b = shl i64 %apl, 3
  call ptr @rt_memcpy(ptr %ap_arr, ptr %apd, i64 %old_b)
  br label %bi_app_end

bi_app_end:
  %last_s = getelementptr inbounds ptr, ptr %ap_arr, i64 %apl
  store ptr %v1_ap, ptr %last_s, align 8
  %r_app = call ptr @val_make_seq(ptr %arena, ptr %ap_arr, i64 %n_apl)
  ret ptr %r_app

  ; --- Sequences: SubSeq(s, m, n) ---
chk_subseq:
  %s_sub = load i32, ptr @g_sym_SubSeq, align 4
  %is_sub = icmp eq i32 %sym_id, %s_sub
  br i1 %is_sub, label %bi_subseq, label %chk_selectseq

bi_subseq:
  store i32 1, ptr %out_handled, align 4
  %a0_ss = load ptr, ptr %args, align 8
  %a1_ss_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_ss = load ptr, ptr %a1_ss_p, align 8
  %a2_ss_p = getelementptr inbounds ptr, ptr %args, i64 2
  %a2_ss = load ptr, ptr %a2_ss_p, align 8
  %vs_ss = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ss)
  %vm_ss = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_ss)
  %vn_ss = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a2_ss)
  %ss_ok1 = icmp ne ptr %vs_ss, null
  %ss_ok2 = icmp ne ptr %vm_ss, null
  %ss_ok3 = icmp ne ptr %vn_ss, null
  %ss_ok12 = and i1 %ss_ok1, %ss_ok2
  %ss_ok = and i1 %ss_ok12, %ss_ok3
  br i1 %ss_ok, label %bi_ss_do, label %ret_null

bi_ss_do:
  %p_m = getelementptr inbounds %Val, ptr %vm_ss, i32 0, i32 3
  %m = load i64, ptr %p_m, align 8
  %p_n = getelementptr inbounds %Val, ptr %vn_ss, i32 0, i32 3
  %n = load i64, ptr %p_n, align 8
  %empty_rng = icmp sgt i64 %m, %n
  br i1 %empty_rng, label %bi_ss_empty, label %bi_ss_slice

bi_ss_empty:
  %r_sse = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %r_sse

bi_ss_slice:
  %p_ssd = getelementptr inbounds %Val, ptr %vs_ss, i32 0, i32 5
  %ssd = load ptr, ptr %p_ssd, align 8
  %m0 = sub i64 %m, 1
  %slen = add i64 %n, 1
  %slen2 = sub i64 %slen, %m
  %ss_start = getelementptr inbounds ptr, ptr %ssd, i64 %m0
  %r_ss = call ptr @val_make_seq(ptr %arena, ptr %ss_start, i64 %slen2)
  ret ptr %r_ss

  ; --- Sequences: SelectSeq(s, Test) ---
chk_selectseq:
  %s_sel = load i32, ptr @g_sym_SelectSeq, align 4
  %is_sel = icmp eq i32 %sym_id, %s_sel
  br i1 %is_sel, label %bi_selectseq, label %chk_card

bi_selectseq:
  store i32 1, ptr %out_handled, align 4
  %a0_sl = load ptr, ptr %args, align 8
  %a1_sl_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_sl = load ptr, ptr %a1_sl_p, align 8
  %vs_sl = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sl)
  %sl_null = icmp eq ptr %vs_sl, null
  br i1 %sl_null, label %ret_null, label %bi_sl_loop_init

bi_sl_loop_init:
  %sl_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %sl_vec, i8 0, i64 24)
  %p_sll = getelementptr inbounds %Val, ptr %vs_sl, i32 0, i32 3
  %sll = load i64, ptr %p_sll, align 8
  %p_sld = getelementptr inbounds %Val, ptr %vs_sl, i32 0, i32 5
  %sld = load ptr, ptr %p_sld, align 8
  br label %bi_sl_loop

bi_sl_loop:
  %sli = phi i64 [ 0, %bi_sl_loop_init ], [ %slni, %bi_sl_next ]
  %sldone = icmp sge i64 %sli, %sll
  br i1 %sldone, label %bi_sl_done, label %bi_sl_body

bi_sl_body:
  %sl_slot = getelementptr inbounds ptr, ptr %sld, i64 %sli
  %sl_el = load ptr, ptr %sl_slot, align 8
  %sl_res = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %a1_sl, ptr %sl_el, ptr null, i64 1, i32 %line)
  %sl_err = icmp eq ptr %sl_res, null
  br i1 %sl_err, label %ret_null, label %bi_sl_chk

bi_sl_chk:
  %p_slb = getelementptr inbounds %Val, ptr %sl_res, i32 0, i32 3
  %slb = load i64, ptr %p_slb, align 8
  %sl_keep = icmp ne i64 %slb, 0
  br i1 %sl_keep, label %bi_sl_push, label %bi_sl_next

bi_sl_push:
  call void @ptrvec_push(ptr %arena, ptr %sl_vec, ptr %sl_el)
  br label %bi_sl_next

bi_sl_next:
  %slni = add i64 %sli, 1
  br label %bi_sl_loop

bi_sl_done:
  %sl_items = load ptr, ptr %sl_vec, align 8
  %p_sl_cnt = getelementptr inbounds %PtrVec, ptr %sl_vec, i32 0, i32 1
  %sl_cnt = load i64, ptr %p_sl_cnt, align 8
  %r_sl = call ptr @val_make_seq(ptr %arena, ptr %sl_items, i64 %sl_cnt)
  ret ptr %r_sl

  ; --- FiniteSets: Cardinality(S) ---
chk_card:
  %s_card = load i32, ptr @g_sym_Cardinality, align 4
  %is_card = icmp eq i32 %sym_id, %s_card
  br i1 %is_card, label %bi_card, label %chk_isfin

bi_card:
  store i32 1, ptr %out_handled, align 4
  %a0_c = load ptr, ptr %args, align 8
  %v0_c = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_c)
  %e_c = icmp eq ptr %v0_c, null
  br i1 %e_c, label %ret_null, label %bi_card_ok

bi_card_ok:
  %cn = call i64 @val_set_card(ptr %v0_c)
  %r_card = call ptr @val_make_int(ptr %arena, i64 %cn)
  ret ptr %r_card

  ; --- FiniteSets: IsFiniteSet(S) ---
chk_isfin:
  %s_isf = load i32, ptr @g_sym_IsFiniteSet, align 4
  %is_isf = icmp eq i32 %sym_id, %s_isf
  br i1 %is_isf, label %bi_isfin, label %chk_assert

bi_isfin:
  store i32 1, ptr %out_handled, align 4
  %a0_f = load ptr, ptr %args, align 8
  %v0_f = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_f)
  %e_f = icmp eq ptr %v0_f, null
  br i1 %e_f, label %ret_null, label %bi_isfin_ok

bi_isfin_ok:
  %r_isf = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %r_isf

  ; --- TLC: Assert(val, out) ---
chk_assert:
  %s_as = load i32, ptr @g_sym_Assert, align 4
  %is_as = icmp eq i32 %sym_id, %s_as
  br i1 %is_as, label %bi_assert, label %chk_print

bi_assert:
  store i32 1, ptr %out_handled, align 4
  %a0_as = load ptr, ptr %args, align 8
  %b_as = call i32 @eval_bool(ptr %arena, ptr %env, ptr %a0_as)
  %as_err = icmp slt i32 %b_as, 0
  br i1 %as_err, label %ret_null, label %bi_as_chk

bi_as_chk:
  %as_ok = icmp ne i32 %b_as, 0
  br i1 %as_ok, label %bi_as_pass, label %bi_as_fail

bi_as_pass:
  %r_as = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %r_as

bi_as_fail:
  call void @io_write_cstr(i32 2, ptr @.str_err_assert)
  %has_msg = icmp sge i64 %argc, 2
  br i1 %has_msg, label %bi_as_pmsg, label %bi_as_exit

bi_as_pmsg:
  %a1_as_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_as = load ptr, ptr %a1_as_p, align 8
  %v1_as = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_as)
  %v1_ok = icmp ne ptr %v1_as, null
  br i1 %v1_ok, label %bi_as_pr, label %bi_as_exit

bi_as_pr:
  call void @val_print(ptr %v1_as)
  br label %bi_as_exit

bi_as_exit:
  call void @io_write_nl(i32 2)
  call void @io_flush_all()
  call void @sys_exit(i32 14)
  unreachable

  ; --- TLC: Print(out, val) ---
chk_print:
  %s_pr = load i32, ptr @g_sym_Print, align 4
  %is_pr = icmp eq i32 %sym_id, %s_pr
  br i1 %is_pr, label %bi_print, label %chk_printt

bi_print:
  store i32 1, ptr %out_handled, align 4
  %a0_pr = load ptr, ptr %args, align 8
  %a1_pr_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_pr = load ptr, ptr %a1_pr_p, align 8
  %v0_pr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_pr)
  %v1_pr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_pr)
  %pr_ok = icmp ne ptr %v0_pr, null
  br i1 %pr_ok, label %bi_pr_do, label %ret_null

bi_pr_do:
  call void @val_print(ptr %v0_pr)
  call void @io_write_nl(i32 1)
  ret ptr %v1_pr

  ; --- TLC: PrintT(out) ---
chk_printt:
  %s_prt = load i32, ptr @g_sym_PrintT, align 4
  %is_prt = icmp eq i32 %sym_id, %s_prt
  br i1 %is_prt, label %bi_printt, label %chk_tostring

bi_printt:
  store i32 1, ptr %out_handled, align 4
  %a0_pt = load ptr, ptr %args, align 8
  %v0_pt = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_pt)
  %pt_ok = icmp ne ptr %v0_pt, null
  br i1 %pt_ok, label %bi_pt_do, label %ret_null

bi_pt_do:
  call void @val_print(ptr %v0_pt)
  call void @io_write_nl(i32 1)
  %r_pt = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %r_pt

  ; --- TLC: ToString(v) ---
chk_tostring:
  %s_ts = load i32, ptr @g_sym_ToString, align 4
  %is_ts = icmp eq i32 %sym_id, %s_ts
  br i1 %is_ts, label %bi_tostring, label %chk_perms

bi_tostring:
  store i32 1, ptr %out_handled, align 4
  %a0_ts = load ptr, ptr %args, align 8
  %v0_ts = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ts)
  %ts_null = icmp eq ptr %v0_ts, null
  br i1 %ts_null, label %ret_null, label %bi_ts_sw

bi_ts_sw:
  %ts_tag = load i32, ptr %v0_ts, align 4
  switch i32 %ts_tag, label %bi_ts_def [
    i32 0, label %bi_ts_bool
    i32 1, label %bi_ts_int
    i32 2, label %bi_ts_str
    i32 3, label %bi_ts_mod
  ]

bi_ts_bool:
  %p_tsb = getelementptr inbounds %Val, ptr %v0_ts, i32 0, i32 3
  %tsb = load i64, ptr %p_tsb, align 8
  %ts_is_t = icmp ne i64 %tsb, 0
  %ts_bsym = select i1 %ts_is_t, i32 0, i32 1
  %s_tr = load i32, ptr @g_sym_TRUE, align 4
  %s_fa = load i32, ptr @g_sym_FALSE, align 4
  %bsym = select i1 %ts_is_t, i32 %s_tr, i32 %s_fa
  %r_tsb = call ptr @val_make_str(ptr %arena, i32 %bsym)
  ret ptr %r_tsb

bi_ts_int:
  %p_tsi = getelementptr inbounds %Val, ptr %v0_ts, i32 0, i32 3
  %tsi = load i64, ptr %p_tsi, align 8
  %r_tsi = call ptr @eval_i64_to_val_str(ptr %arena, i64 %tsi)
  ret ptr %r_tsi

bi_ts_str:
  ret ptr %v0_ts

bi_ts_mod:
  %p_tsm = getelementptr inbounds %Val, ptr %v0_ts, i32 0, i32 3
  %tsm64 = load i64, ptr %p_tsm, align 8
  %tsm32 = trunc i64 %tsm64 to i32
  %r_tsm = call ptr @val_make_str(ptr %arena, i32 %tsm32)
  ret ptr %r_tsm

bi_ts_def:
  %empty_sym = call i32 @intern_str(ptr @.str_true, i64 0)
  %r_tsd = call ptr @val_make_str(ptr %arena, i32 %empty_sym)
  ret ptr %r_tsd

  ; --- TLC: Permutations(S) ---
chk_perms:
  %s_pm = load i32, ptr @g_sym_Permutations, align 4
  %is_pm = icmp eq i32 %sym_id, %s_pm
  br i1 %is_pm, label %bi_perms, label %chk_sortseq

bi_perms:
  store i32 1, ptr %out_handled, align 4
  %a0_pm = load ptr, ptr %args, align 8
  %v0_pm = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_pm)
  %pm_null = icmp eq ptr %v0_pm, null
  br i1 %pm_null, label %ret_null, label %bi_pm_do

bi_pm_do:
  %pm_n_p = alloca i64, align 8
  %pm_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %pm_vec, i8 0, i64 24)
  %pm_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_pm, ptr %pm_n_p)
  %pm_n = load i64, ptr %pm_n_p, align 8
  %pm_pos = icmp sgt i64 %pm_n, 0
  %pm_ub = select i1 %pm_pos, i64 %pm_n, i64 1
  %pm_used = call ptr @arena_alloc(ptr %arena, i64 %pm_ub)
  %pm_kvb = shl i64 %pm_ub, 4
  %pm_kvs = call ptr @arena_alloc(ptr %arena, i64 %pm_kvb)
  call void @eval_perms_rec(ptr %arena, ptr %pm_arr, i64 %pm_n, i64 0, ptr %pm_used, ptr %pm_kvs, ptr %pm_vec)
  %pm_items = load ptr, ptr %pm_vec, align 8
  %p_pm_len = getelementptr inbounds %PtrVec, ptr %pm_vec, i32 0, i32 1
  %pm_len = load i64, ptr %p_pm_len, align 8
  %r_pm = call ptr @val_make_set(ptr %arena, ptr %pm_items, i64 %pm_len)
  ret ptr %r_pm

  ; --- TLC: SortSeq(s, Op) ---
chk_sortseq:
  %s_sq = load i32, ptr @g_sym_SortSeq, align 4
  %is_sq = icmp eq i32 %sym_id, %s_sq
  br i1 %is_sq, label %bi_sortseq, label %chk_tlcget

bi_sortseq:
  store i32 1, ptr %out_handled, align 4
  %a0_sq = load ptr, ptr %args, align 8
  %a1_sq_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_sq = load ptr, ptr %a1_sq_p, align 8
  %vs_sq = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sq)
  %sq_null = icmp eq ptr %vs_sq, null
  br i1 %sq_null, label %ret_null, label %bi_sq_do

bi_sq_do:
  %p_sql = getelementptr inbounds %Val, ptr %vs_sq, i32 0, i32 3
  %sql = load i64, ptr %p_sql, align 8
  %sq_le1 = icmp sle i64 %sql, 1
  br i1 %sq_le1, label %bi_sq_ret_orig, label %bi_sq_copy

bi_sq_ret_orig:
  ret ptr %vs_sq

bi_sq_copy:
  %p_sqd = getelementptr inbounds %Val, ptr %vs_sq, i32 0, i32 5
  %sqd = load ptr, ptr %p_sqd, align 8
  %sq_bytes = shl i64 %sql, 3
  %sq_arr = call ptr @arena_alloc(ptr %arena, i64 %sq_bytes)
  call ptr @rt_memcpy(ptr %sq_arr, ptr %sqd, i64 %sq_bytes)
  br label %sq_outer

sq_outer:
  %oi = phi i64 [ 1, %bi_sq_copy ], [ %noi, %sq_outer_next ]
  %odone = icmp sge i64 %oi, %sql
  br i1 %odone, label %sq_finish, label %sq_outer_body

sq_outer_body:
  %k_slot = getelementptr inbounds ptr, ptr %sq_arr, i64 %oi
  %key_el = load ptr, ptr %k_slot, align 8
  %j0 = sub i64 %oi, 1
  br label %sq_inner

sq_inner:
  %ji = phi i64 [ %j0, %sq_outer_body ], [ %nji, %sq_shift ]
  %j_neg = icmp slt i64 %ji, 0
  br i1 %j_neg, label %sq_place, label %sq_cmp

sq_cmp:
  %j_slot = getelementptr inbounds ptr, ptr %sq_arr, i64 %ji
  %j_el = load ptr, ptr %j_slot, align 8
  %cmp_v = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %a1_sq, ptr %key_el, ptr %j_el, i64 2, i32 %line)
  %cmp_err = icmp eq ptr %cmp_v, null
  br i1 %cmp_err, label %ret_null, label %sq_chk

sq_chk:
  %p_cb = getelementptr inbounds %Val, ptr %cmp_v, i32 0, i32 3
  %cb = load i64, ptr %p_cb, align 8
  %less = icmp ne i64 %cb, 0
  br i1 %less, label %sq_shift, label %sq_place

sq_shift:
  %jp1 = add i64 %ji, 1
  %jp1_slot = getelementptr inbounds ptr, ptr %sq_arr, i64 %jp1
  store ptr %j_el, ptr %jp1_slot, align 8
  %nji = sub i64 %ji, 1
  br label %sq_inner

sq_place:
  %ins_idx = add i64 %ji, 1
  %ins_slot = getelementptr inbounds ptr, ptr %sq_arr, i64 %ins_idx
  store ptr %key_el, ptr %ins_slot, align 8
  br label %sq_outer_next

sq_outer_next:
  %noi = add i64 %oi, 1
  br label %sq_outer

sq_finish:
  %r_sq = call ptr @val_make_seq(ptr %arena, ptr %sq_arr, i64 %sql)
  ret ptr %r_sq

  ; --- TLC: TLCGet(k) / TLCSet(k, v) ---
chk_tlcget:
  %s_tg = load i32, ptr @g_sym_TLCGet, align 4
  %is_tg = icmp eq i32 %sym_id, %s_tg
  br i1 %is_tg, label %bi_tlcget, label %chk_tlcset

bi_tlcget:
  store i32 1, ptr %out_handled, align 4
  %a0_tg = load ptr, ptr %args, align 8
  %v0_tg = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_tg)
  %tg_null = icmp eq ptr %v0_tg, null
  br i1 %tg_null, label %ret_null, label %bi_tg_chk

bi_tg_chk:
  %tg_tag = load i32, ptr %v0_tg, align 4
  %tg_int = icmp eq i32 %tg_tag, 1
  br i1 %tg_int, label %bi_tg_idx, label %bi_tg_zero

bi_tg_idx:
  %p_tgi = getelementptr inbounds %Val, ptr %v0_tg, i32 0, i32 3
  %tgi = load i64, ptr %p_tgi, align 8
  %tg_ok1 = icmp sge i64 %tgi, 0
  %tg_ok2 = icmp slt i64 %tgi, 64
  %tg_ok = and i1 %tg_ok1, %tg_ok2
  br i1 %tg_ok, label %bi_tg_load, label %bi_tg_zero

bi_tg_load:
  %tg_slot = getelementptr inbounds [64 x ptr], ptr @g_tlc_regs, i64 0, i64 %tgi
  %tg_val = load ptr, ptr %tg_slot, align 8
  %tg_has = icmp ne ptr %tg_val, null
  br i1 %tg_has, label %bi_tg_ret, label %bi_tg_zero

bi_tg_ret:
  ret ptr %tg_val

bi_tg_zero:
  %r_tgz = call ptr @val_make_int(ptr %arena, i64 0)
  ret ptr %r_tgz

chk_tlcset:
  %s_tset = load i32, ptr @g_sym_TLCSet, align 4
  %is_tset = icmp eq i32 %sym_id, %s_tset
  br i1 %is_tset, label %bi_tlcset, label %chk_rand

bi_tlcset:
  store i32 1, ptr %out_handled, align 4
  %a0_tset = load ptr, ptr %args, align 8
  %a1_tset_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_tset = load ptr, ptr %a1_tset_p, align 8
  %v0_tset = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_tset)
  %v1_tset = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_tset)
  %tset_ok = icmp ne ptr %v0_tset, null
  br i1 %tset_ok, label %bi_tset_do, label %ret_null

bi_tset_do:
  %p_tsi2 = getelementptr inbounds %Val, ptr %v0_tset, i32 0, i32 3
  %tsi2 = load i64, ptr %p_tsi2, align 8
  %ts_ok1 = icmp sge i64 %tsi2, 0
  %ts_ok2 = icmp slt i64 %tsi2, 64
  %ts_in = and i1 %ts_ok1, %ts_ok2
  br i1 %ts_in, label %bi_tset_st, label %bi_tset_ret

bi_tset_st:
  %ts_slot = getelementptr inbounds [64 x ptr], ptr @g_tlc_regs, i64 0, i64 %tsi2
  store ptr %v1_tset, ptr %ts_slot, align 8
  br label %bi_tset_ret

bi_tset_ret:
  %r_tset = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %r_tset

  ; --- TLC: RandomElement(S) / TLCEval(v) ---
chk_rand:
  %s_re = load i32, ptr @g_sym_RandomElement, align 4
  %is_re = icmp eq i32 %sym_id, %s_re
  br i1 %is_re, label %bi_rand, label %chk_tlceval

bi_rand:
  store i32 1, ptr %out_handled, align 4
  %a0_re = load ptr, ptr %args, align 8
  %v0_re = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_re)
  %re_null = icmp eq ptr %v0_re, null
  br i1 %re_null, label %ret_null, label %bi_re_do

bi_re_do:
  %re_len_p = alloca i64, align 8
  %re_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_re, ptr %re_len_p)
  %re_len = load i64, ptr %re_len_p, align 8
  %re_empty = icmp sle i64 %re_len, 0
  br i1 %re_empty, label %ret_null, label %bi_re_ok

bi_re_ok:
  %re_0 = load ptr, ptr %re_arr, align 8
  ret ptr %re_0

chk_tlceval:
  %s_te = load i32, ptr @g_sym_TLCEval, align 4
  %is_te = icmp eq i32 %sym_id, %s_te
  br i1 %is_te, label %bi_tlceval, label %chk_bags

bi_tlceval:
  store i32 1, ptr %out_handled, align 4
  %a0_te = load ptr, ptr %args, align 8
  %v0_te = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_te)
  ret ptr %v0_te

  ; --- Bags Module Built-ins ---
chk_bags:
  %s_isbag = load i32, ptr @g_sym_IsABag, align 4
  %is_isbag = icmp eq i32 %sym_id, %s_isbag
  br i1 %is_isbag, label %bi_isabag, label %chk_bagtoset

bi_isabag:
  store i32 1, ptr %out_handled, align 4
  %a0_ib = load ptr, ptr %args, align 8
  %v0_ib = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ib)
  %ib_null = icmp eq ptr %v0_ib, null
  br i1 %ib_null, label %ret_null, label %bi_ib_chk

bi_ib_chk:
  %ib_tag = load i32, ptr %v0_ib, align 4
  %ib_f = icmp eq i32 %ib_tag, 7
  %ib_r = icmp eq i32 %ib_tag, 6
  %ib_s = icmp eq i32 %ib_tag, 5
  %ib_fr = or i1 %ib_f, %ib_r
  %ib_any = or i1 %ib_fr, %ib_s
  br i1 %ib_any, label %bi_ib_dom, label %bi_ib_false

bi_ib_dom:
  %ib_dom = call ptr @val_func_domain(ptr %arena, ptr %v0_ib)
  %ib_lp = alloca i64, align 8
  %ib_arr = call ptr @val_set_to_array(ptr %arena, ptr %ib_dom, ptr %ib_lp)
  %ib_len = load i64, ptr %ib_lp, align 8
  br label %bi_ib_loop

bi_ib_loop:
  %ibi = phi i64 [ 0, %bi_ib_dom ], [ %ibni, %bi_ib_next ]
  %ibdone = icmp sge i64 %ibi, %ib_len
  br i1 %ibdone, label %bi_ib_true, label %bi_ib_body

bi_ib_body:
  %ib_ks = getelementptr inbounds ptr, ptr %ib_arr, i64 %ibi
  %ib_k = load ptr, ptr %ib_ks, align 8
  %ib_v = call ptr @val_func_apply(ptr %v0_ib, ptr %ib_k)
  %ib_vt = load i32, ptr %ib_v, align 4
  %ib_vi = icmp eq i32 %ib_vt, 1
  br i1 %ib_vi, label %bi_ib_pos, label %bi_ib_false

bi_ib_pos:
  %p_ibva = getelementptr inbounds %Val, ptr %ib_v, i32 0, i32 3
  %ibva = load i64, ptr %p_ibva, align 8
  %ib_gt0 = icmp sgt i64 %ibva, 0
  br i1 %ib_gt0, label %bi_ib_next, label %bi_ib_false

bi_ib_next:
  %ibni = add i64 %ibi, 1
  br label %bi_ib_loop

bi_ib_true:
  %r_ibt = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %r_ibt

bi_ib_false:
  %r_ibf = call ptr @val_make_bool(ptr %arena, i64 0)
  ret ptr %r_ibf

chk_bagtoset:
  %s_bts = load i32, ptr @g_sym_BagToSet, align 4
  %is_bts = icmp eq i32 %sym_id, %s_bts
  br i1 %is_bts, label %bi_bagtoset, label %chk_settobag

bi_bagtoset:
  store i32 1, ptr %out_handled, align 4
  %a0_bts = load ptr, ptr %args, align 8
  %v0_bts = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bts)
  %bts_null = icmp eq ptr %v0_bts, null
  br i1 %bts_null, label %ret_null, label %bi_bts_do

bi_bts_do:
  %r_bts = call ptr @val_func_domain(ptr %arena, ptr %v0_bts)
  ret ptr %r_bts

chk_settobag:
  %s_stb = load i32, ptr @g_sym_SetToBag, align 4
  %is_stb = icmp eq i32 %sym_id, %s_stb
  br i1 %is_stb, label %bi_settobag, label %chk_bagin

bi_settobag:
  store i32 1, ptr %out_handled, align 4
  %a0_stb = load ptr, ptr %args, align 8
  %v0_stb = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_stb)
  %stb_null = icmp eq ptr %v0_stb, null
  br i1 %stb_null, label %ret_null, label %bi_stb_do

bi_stb_do:
  %stb_lp = alloca i64, align 8
  %stb_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_stb, ptr %stb_lp)
  %stb_len = load i64, ptr %stb_lp, align 8
  %stb_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %stb_kv, i8 0, i64 24)
  %one_v = call ptr @val_make_int(ptr %arena, i64 1)
  br label %bi_stb_loop

bi_stb_loop:
  %stbi = phi i64 [ 0, %bi_stb_do ], [ %stbni, %bi_stb_body ]
  %stbdone = icmp sge i64 %stbi, %stb_len
  br i1 %stbdone, label %bi_stb_done, label %bi_stb_body

bi_stb_body:
  %stbs = getelementptr inbounds ptr, ptr %stb_arr, i64 %stbi
  %stbe = load ptr, ptr %stbs, align 8
  call void @kvvec_push(ptr %arena, ptr %stb_kv, ptr %stbe, ptr %one_v)
  %stbni = add i64 %stbi, 1
  br label %bi_stb_loop

bi_stb_done:
  %stb_items = load ptr, ptr %stb_kv, align 8
  %p_stbc = getelementptr inbounds %KVVec, ptr %stb_kv, i32 0, i32 1
  %stbc = load i64, ptr %p_stbc, align 8
  %r_stb = call ptr @val_make_func(ptr %arena, ptr %stb_items, i64 %stbc)
  ret ptr %r_stb

chk_bagin:
  %s_bin = load i32, ptr @g_sym_BagIn, align 4
  %is_bin = icmp eq i32 %sym_id, %s_bin
  br i1 %is_bin, label %bi_bagin, label %chk_copiesin

bi_bagin:
  store i32 1, ptr %out_handled, align 4
  %a0_bin = load ptr, ptr %args, align 8
  %a1_bin_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bin = load ptr, ptr %a1_bin_p, align 8
  %v0_bin = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bin)
  %v1_bin = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bin)
  %bin_ok = icmp ne ptr %v0_bin, null
  %bin_ok2 = icmp ne ptr %v1_bin, null
  %bin_both = and i1 %bin_ok, %bin_ok2
  br i1 %bin_both, label %bi_bin_do, label %ret_null

bi_bin_do:
  %bin_v = call ptr @val_func_apply(ptr %v1_bin, ptr %v0_bin)
  %bin_found = icmp ne ptr %bin_v, null
  %bin_b = zext i1 %bin_found to i64
  %r_bin = call ptr @val_make_bool(ptr %arena, i64 %bin_b)
  ret ptr %r_bin

chk_copiesin:
  %s_cin = load i32, ptr @g_sym_CopiesIn, align 4
  %is_cin = icmp eq i32 %sym_id, %s_cin
  br i1 %is_cin, label %bi_copiesin, label %chk_bagcard

bi_copiesin:
  store i32 1, ptr %out_handled, align 4
  %a0_cin = load ptr, ptr %args, align 8
  %a1_cin_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_cin = load ptr, ptr %a1_cin_p, align 8
  %v0_cin = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_cin)
  %v1_cin = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_cin)
  %cin_ok = icmp ne ptr %v0_cin, null
  %cin_ok2 = icmp ne ptr %v1_cin, null
  %cin_both = and i1 %cin_ok, %cin_ok2
  br i1 %cin_both, label %bi_cin_do, label %ret_null

bi_cin_do:
  %cin_v = call ptr @val_func_apply(ptr %v1_cin, ptr %v0_cin)
  %cin_found = icmp ne ptr %cin_v, null
  br i1 %cin_found, label %bi_cin_ret, label %bi_cin_zero

bi_cin_ret:
  ret ptr %cin_v

bi_cin_zero:
  %r_cinz = call ptr @val_make_int(ptr %arena, i64 0)
  ret ptr %r_cinz

chk_bagcard:
  %s_bc = load i32, ptr @g_sym_BagCardinality, align 4
  %is_bc = icmp eq i32 %sym_id, %s_bc
  br i1 %is_bc, label %bi_bagcard, label %chk_sqsub

bi_bagcard:
  store i32 1, ptr %out_handled, align 4
  %a0_bc = load ptr, ptr %args, align 8
  %v0_bc = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bc)
  %bc_null = icmp eq ptr %v0_bc, null
  br i1 %bc_null, label %ret_null, label %bi_bc_do

bi_bc_do:
  %bc_dom = call ptr @val_func_domain(ptr %arena, ptr %v0_bc)
  %bc_lp = alloca i64, align 8
  %bc_arr = call ptr @val_set_to_array(ptr %arena, ptr %bc_dom, ptr %bc_lp)
  %bc_len = load i64, ptr %bc_lp, align 8
  br label %bi_bc_loop

bi_bc_loop:
  %bci = phi i64 [ 0, %bi_bc_do ], [ %bcni, %bi_bc_body ]
  %bcsum = phi i64 [ 0, %bi_bc_do ], [ %nbcsum, %bi_bc_body ]
  %bcdone = icmp sge i64 %bci, %bc_len
  br i1 %bcdone, label %bi_bc_done, label %bi_bc_body

bi_bc_body:
  %bcs = getelementptr inbounds ptr, ptr %bc_arr, i64 %bci
  %bck = load ptr, ptr %bcs, align 8
  %bcv = call ptr @val_func_apply(ptr %v0_bc, ptr %bck)
  %p_bcva = getelementptr inbounds %Val, ptr %bcv, i32 0, i32 3
  %bcva = load i64, ptr %p_bcva, align 8
  %nbcsum = add i64 %bcsum, %bcva
  %bcni = add i64 %bci, 1
  br label %bi_bc_loop

bi_bc_done:
  %r_bc = call ptr @val_make_int(ptr %arena, i64 %bcsum)
  ret ptr %r_bc

chk_sqsub:
  %s_sqb = load i32, ptr @g_sym_SqSubseteq, align 4
  %is_sqb = icmp eq i32 %sym_id, %s_sqb
  br i1 %is_sqb, label %bi_sqsub, label %not_builtin

bi_sqsub:
  store i32 1, ptr %out_handled, align 4
  %a0_sb = load ptr, ptr %args, align 8
  %a1_sb_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_sb = load ptr, ptr %a1_sb_p, align 8
  %v0_sb = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sb)
  %v1_sb = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_sb)
  %sb_ok1 = icmp ne ptr %v0_sb, null
  %sb_ok2 = icmp ne ptr %v1_sb, null
  %sb_ok = and i1 %sb_ok1, %sb_ok2
  br i1 %sb_ok, label %bi_sb_do, label %ret_null

bi_sb_do:
  %sb_dom = call ptr @val_func_domain(ptr %arena, ptr %v0_sb)
  %sb_lp = alloca i64, align 8
  %sb_arr = call ptr @val_set_to_array(ptr %arena, ptr %sb_dom, ptr %sb_lp)
  %sb_len = load i64, ptr %sb_lp, align 8
  br label %bi_sb_loop

bi_sb_loop:
  %sbi = phi i64 [ 0, %bi_sb_do ], [ %sbni, %bi_sb_next ]
  %sbdone = icmp sge i64 %sbi, %sb_len
  br i1 %sbdone, label %bi_sb_true, label %bi_sb_body

bi_sb_body:
  %sbs = getelementptr inbounds ptr, ptr %sb_arr, i64 %sbi
  %sbk = load ptr, ptr %sbs, align 8
  %sbv1 = call ptr @val_func_apply(ptr %v0_sb, ptr %sbk)
  %sbv2 = call ptr @val_func_apply(ptr %v1_sb, ptr %sbk)
  %sb_miss = icmp eq ptr %sbv2, null
  br i1 %sb_miss, label %bi_sb_false, label %bi_sb_cmp

bi_sb_cmp:
  %p_sb1 = getelementptr inbounds %Val, ptr %sbv1, i32 0, i32 3
  %c1 = load i64, ptr %p_sb1, align 8
  %p_sb2 = getelementptr inbounds %Val, ptr %sbv2, i32 0, i32 3
  %c2 = load i64, ptr %p_sb2, align 8
  %le = icmp sle i64 %c1, %c2
  br i1 %le, label %bi_sb_next, label %bi_sb_false

bi_sb_next:
  %sbni = add i64 %sbi, 1
  br label %bi_sb_loop

bi_sb_true:
  %r_sbt = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %r_sbt

bi_sb_false:
  %r_sbf = call ptr @val_make_bool(ptr %arena, i64 0)
  ret ptr %r_sbf

not_builtin:
  ret ptr null

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Helper: push LET local definitions onto stack %Env and evaluate body
; -----------------------------------------------------------------------------
define internal ptr @eval_let_rec(ptr %arena, ptr %env, ptr %defs, i64 %ndefs, i64 %idx, ptr %body) {
entry:
  %done = icmp sge i64 %idx, %ndefs
  br i1 %done, label %run_body, label %push_one

run_body:
  %res = call ptr @eval_expr(ptr %arena, ptr %env, ptr %body)
  ret ptr %res

push_one:
  %slot = getelementptr inbounds ptr, ptr %defs, i64 %idx
  %def = load ptr, ptr %slot, align 8
  %p_sym = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %p_dfl = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 3
  %dfl = load i32, ptr %p_dfl, align 4
  %is_rec = and i32 %dfl, 2
  %rec_b = icmp ne i32 %is_rec, 0
  %p_db = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %db_ok = icmp ne ptr %db, null
  %chk_fn = and i1 %rec_b, %db_ok
  br i1 %chk_fn, label %chk_fdef, label %push_norm

chk_fdef:
  %dbk = load i32, ptr %db, align 4
  %is_fdef = icmp eq i32 %dbk, 34
  br i1 %is_fdef, label %push_recfn, label %push_norm

push_recfn:
  %rfb = call ptr @arena_alloc(ptr %arena, i64 24)
  %memo = call ptr @arena_alloc(ptr %arena, i64 1024)
  store ptr %def, ptr %rfb, align 8
  %p_rm = getelementptr inbounds %RecFuncBinding, ptr %rfb, i32 0, i32 1
  store ptr %memo, ptr %p_rm, align 8
  %p_rc = getelementptr inbounds %RecFuncBinding, ptr %rfb, i32 0, i32 2
  store i64 0, ptr %p_rc, align 8
  %nenv_r = alloca %Env, align 8
  call void @env_push(ptr %nenv_r, ptr %env, i32 %sym, ptr %rfb, i32 8)
  %nidx_r = add i64 %idx, 1
  %rr = call ptr @eval_let_rec(ptr %arena, ptr %nenv_r, ptr %defs, i64 %ndefs, i64 %nidx_r, ptr %body)
  ret ptr %rr

push_norm:
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %sym, ptr %def, i32 2)
  %nidx = add i64 %idx, 1
  %r = call ptr @eval_let_rec(ptr %arena, ptr %nenv, ptr %defs, i64 %ndefs, i64 %nidx, ptr %body)
  ret ptr %r
}

; -----------------------------------------------------------------------------
; Helper: push INSTANCE WITH substitutions onto stack %Env and invoke op_def
; -----------------------------------------------------------------------------
define internal ptr @eval_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %cur_env, ptr %substs, i64 %nsubst, i64 %idx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, i32 %line) {
entry:
  %done = icmp sge i64 %idx, %nsubst
  br i1 %done, label %invoke, label %push_one

invoke:
  ; Set module to target_mod on a fresh frame (preserving cur_state, next_state, parent = cur_env)
  %menv = alloca %Env, align 8
  call void @env_push(ptr %menv, ptr %cur_env, i32 0, ptr null, i32 0)
  store ptr %target_mod, ptr %menv, align 8
  %p_psyms = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 8
  %psyms = load ptr, ptr %p_psyms, align 8
  %p_np = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %p_body = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %res = call ptr @eval_call_op_bind(ptr %arena, ptr %outer_env, ptr %menv, ptr %psyms, i64 %np, i64 0, ptr %arg_nodes, i64 %argc, ptr %body)
  ret ptr %res

push_one:
  %slot = getelementptr inbounds ptr, ptr %substs, i64 %idx
  %snode = load ptr, ptr %slot, align 8
  %p_lsym = getelementptr inbounds %AstNode, ptr %snode, i32 0, i32 1
  %lsym = load i32, ptr %p_lsym, align 4
  %p_rhs = getelementptr inbounds %AstNode, ptr %snode, i32 0, i32 5
  %rhs = load ptr, ptr %p_rhs, align 8
  %sb = alloca %SubstBinding, align 8
  store ptr %rhs, ptr %sb, align 8
  %p_oe = getelementptr inbounds %SubstBinding, ptr %sb, i32 0, i32 1
  store ptr %outer_env, ptr %p_oe, align 8
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %cur_env, i32 %lsym, ptr %sb, i32 4)
  %nidx = add i64 %idx, 1
  %r = call ptr @eval_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %nenv, ptr %substs, i64 %nsubst, i64 %nidx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, i32 %line)
  ret ptr %r
}

; Check if sym is one of the 6 standard modules
define internal i32 @is_std_module(i32 %sym) {
entry:
  %s1 = load i32, ptr @g_sym_Naturals, align 4
  %c1 = icmp eq i32 %sym, %s1
  %s2 = load i32, ptr @g_sym_Integers, align 4
  %c2 = icmp eq i32 %sym, %s2
  %s3 = load i32, ptr @g_sym_Sequences, align 4
  %c3 = icmp eq i32 %sym, %s3
  %s4 = load i32, ptr @g_sym_FiniteSets, align 4
  %c4 = icmp eq i32 %sym, %s4
  %s5 = load i32, ptr @g_sym_TLC, align 4
  %c5 = icmp eq i32 %sym, %s5
  %s6 = load i32, ptr @g_sym_Bags, align 4
  %c6 = icmp eq i32 %sym, %s6
  %a1 = or i1 %c1, %c2
  %a2 = or i1 %c3, %c4
  %a3 = or i1 %c5, %c6
  %b1 = or i1 %a1, %a2
  %b2 = or i1 %b1, %a3
  %res = zext i1 %b2 to i32
  ret i32 %res
}

; Apply a lazy recursive function definition (op_def with child0 = AST_FUNC_DEF) to key_v,
; using optional %RecFuncBinding* memo table (may be null).
define internal ptr @eval_apply_rec_func(ptr %arena, ptr %env, ptr %op_def, ptr %rfb, ptr %key_v, i32 %line) {
entry:
  %has_memo = icmp ne ptr %rfb, null
  br i1 %has_memo, label %memo_scan_init, label %do_eval

memo_scan_init:
  %p_me = getelementptr inbounds %RecFuncBinding, ptr %rfb, i32 0, i32 1
  %me = load ptr, ptr %p_me, align 8
  %p_mc = getelementptr inbounds %RecFuncBinding, ptr %rfb, i32 0, i32 2
  %mc = load i64, ptr %p_mc, align 8
  br label %memo_loop

memo_loop:
  %mi = phi i64 [ 0, %memo_scan_init ], [ %mni, %memo_next ]
  %mdone = icmp sge i64 %mi, %mc
  br i1 %mdone, label %do_eval, label %memo_body

memo_body:
  %mslot = getelementptr inbounds %KVEntry, ptr %me, i64 %mi
  %mk = load ptr, ptr %mslot, align 8
  %meq = call i32 @val_eq(ptr %mk, ptr %key_v)
  %mhit = icmp ne i32 %meq, 0
  br i1 %mhit, label %memo_ret, label %memo_next

memo_ret:
  %p_mv = getelementptr inbounds %KVEntry, ptr %mslot, i32 0, i32 1
  %mv = load ptr, ptr %p_mv, align 8
  ret ptr %mv

memo_next:
  %mni = add i64 %mi, 1
  br label %memo_loop

do_eval:
  %p_fdef = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 5
  %fdef = load ptr, ptr %p_fdef, align 8
  %p_fbody = getelementptr inbounds %AstNode, ptr %fdef, i32 0, i32 5
  %fbody = load ptr, ptr %p_fbody, align 8
  %p_bounds = getelementptr inbounds %AstNode, ptr %fdef, i32 0, i32 8
  %bounds = load ptr, ptr %p_bounds, align 8
  %b0 = load ptr, ptr %bounds, align 8
  %p_bsym = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 1
  %bsym = load i32, ptr %p_bsym, align 4
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %bsym, ptr %key_v, i32 0)
  %res = call ptr @eval_expr(ptr %arena, ptr %nenv, ptr %fbody)
  %r_err = icmp eq ptr %res, null
  br i1 %r_err, label %ret_null, label %maybe_save

maybe_save:
  br i1 %has_memo, label %chk_cap, label %ret_res

chk_cap:
  %p_mc2 = getelementptr inbounds %RecFuncBinding, ptr %rfb, i32 0, i32 2
  %mc2 = load i64, ptr %p_mc2, align 8
  %has_room = icmp slt i64 %mc2, 64
  br i1 %has_room, label %do_save, label %ret_res

do_save:
  %p_me2 = getelementptr inbounds %RecFuncBinding, ptr %rfb, i32 0, i32 1
  %me2 = load ptr, ptr %p_me2, align 8
  %sslot = getelementptr inbounds %KVEntry, ptr %me2, i64 %mc2
  store ptr %key_v, ptr %sslot, align 8
  %sslot_v = getelementptr inbounds %KVEntry, ptr %sslot, i32 0, i32 1
  store ptr %res, ptr %sslot_v, align 8
  %nmc = add i64 %mc2, 1
  store i64 %nmc, ptr %p_mc2, align 8
  br label %ret_res

ret_res:
  ret ptr %res

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; @eval_bool(ptr %arena, ptr %env, ptr %node) -> i32
; Returns 1 (TRUE), 0 (FALSE), or -1 (runtime error).
; -----------------------------------------------------------------------------
define i32 @eval_bool(ptr %arena, ptr %env, ptr %node) {
entry:
  %v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %node)
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_err, label %chk_tag

chk_tag:
  %tag = load i32, ptr %v, align 4
  %is_bool = icmp eq i32 %tag, 0
  br i1 %is_bool, label %get_b, label %type_err

type_err:
  %p_ln = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %ln = load i32, ptr %p_ln, align 4
  call ptr @eval_err(ptr @.str_err_type, i32 %ln)
  ret i32 -1

get_b:
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %a = load i64, ptr %p_a, align 8
  %b = icmp ne i64 %a, 0
  %res = zext i1 %b to i32
  ret i32 %res

ret_err:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; @eval_expr(ptr %arena, ptr %env, ptr %node) -> ptr (%Val* or null on error)
; -----------------------------------------------------------------------------
define ptr @eval_expr(ptr %arena, ptr %env, ptr %node) {
entry:
  call void @eval_init_syms()
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_null, label %dispatch

dispatch:
  %kind = load i32, ptr %node, align 4
  %p_line = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %line = load i32, ptr %p_line, align 4
  switch i32 %kind, label %err_ast [
    i32 1,  label %k_int
    i32 2,  label %k_bool
    i32 3,  label %k_str
    i32 4,  label %k_ident
    i32 5,  label %k_prime
    i32 6,  label %k_at
    i32 7,  label %k_model
    i32 10, label %k_unary
    i32 11, label %k_binary
    i32 12, label %k_and_list
    i32 13, label %k_or_list
    i32 14, label %k_if
    i32 15, label %k_case
    i32 17, label %k_let
    i32 18, label %k_unchanged
    i32 20, label %k_quant
    i32 21, label %k_choose
    i32 23, label %k_set_enum
    i32 24, label %k_set_filter
    i32 25, label %k_set_map
    i32 26, label %k_tuple
    i32 30, label %k_record
    i32 31, label %k_record_set
    i32 33, label %k_field_access
    i32 34, label %k_func_def
    i32 35, label %k_func_set
    i32 36, label %k_func_app
    i32 37, label %k_except
    i32 40, label %k_call
    i32 41, label %k_mod_ref
  ]

err_ast:
  %ea = call ptr @eval_err(ptr @.str_err_ast, i32 %line)
  ret ptr %ea

; --- Literals ---
k_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  %rv_int = call ptr @val_make_int(ptr %arena, i64 %iv)
  ret ptr %rv_int

k_bool:
  %p_bv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %p_bv, align 8
  %rv_bool = call ptr @val_make_bool(ptr %arena, i64 %bv)
  ret ptr %rv_bool

k_str:
  %p_ssym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ssym = load i32, ptr %p_ssym, align 4
  %rv_str = call ptr @val_make_str(ptr %arena, i32 %ssym)
  ret ptr %rv_str

k_model:
  %p_msym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %msym = load i32, ptr %p_msym, align 4
  %rv_mod = call ptr @val_make_model(ptr %arena, i32 %msym)
  ret ptr %rv_mod

k_at:
  %atv = call ptr @env_lookup_at(ptr %env)
  %at_null = icmp eq ptr %atv, null
  br i1 %at_null, label %err_at, label %ret_atv

err_at:
  %eat = call ptr @eval_err(ptr @.str_err_at, i32 %line)
  ret ptr %eat

ret_atv:
  ret ptr %atv

k_prime:
  %p_pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0 = load ptr, ptr %p_pc0, align 8
  %penv = alloca %Env, align 8
  call void @env_push(ptr %penv, ptr %env, i32 0, ptr null, i32 1)
  %rv_pr = call ptr @eval_expr(ptr %arena, ptr %penv, ptr %pc0)
  ret ptr %rv_pr

; --- Identifier Resolution ---
k_ident:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %lkind_p = alloca i32, align 4
  %loc_p = call ptr @env_lookup_local(ptr %env, i32 %isym, ptr %lkind_p)
  %lkind = load i32, ptr %lkind_p, align 4
  switch i32 %lkind, label %id_chk_builtin [
    i32 1, label %id_ret_loc_val
    i32 2, label %id_call_loc_op
    i32 4, label %id_eval_subst
  ]

id_ret_loc_val:
  ret ptr %loc_p

id_call_loc_op:
  %p_lob = getelementptr inbounds %AstNode, ptr %loc_p, i32 0, i32 5
  %lob = load ptr, ptr %p_lob, align 8
  %rv_lo = call ptr @eval_expr(ptr %arena, ptr %env, ptr %lob)
  ret ptr %rv_lo

id_eval_subst:
  ; Evaluate rhs in outer_env, preserving current cur_state, next_state, and primed bit
  %sb_rhs = load ptr, ptr %loc_p, align 8
  %p_sb_oe = getelementptr inbounds %SubstBinding, ptr %loc_p, i32 0, i32 1
  %sb_oe = load ptr, ptr %p_sb_oe, align 8
  %senv = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %senv, ptr %sb_oe, i64 48)
  %p_ecur = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %ecur = load ptr, ptr %p_ecur, align 8
  %p_enxt = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %enxt = load ptr, ptr %p_enxt, align 8
  %p_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %efl = load i32, ptr %p_efl, align 4
  %p_scur = getelementptr inbounds %Env, ptr %senv, i32 0, i32 1
  store ptr %ecur, ptr %p_scur, align 8
  %p_snxt = getelementptr inbounds %Env, ptr %senv, i32 0, i32 2
  store ptr %enxt, ptr %p_snxt, align 8
  %p_sfl = getelementptr inbounds %Env, ptr %senv, i32 0, i32 6
  %sfl0 = load i32, ptr %p_sfl, align 4
  %pbit = and i32 %efl, 1
  %sfl1 = or i32 %sfl0, %pbit
  store i32 %sfl1, ptr %p_sfl, align 4
  %rv_sb = call ptr @eval_expr(ptr %arena, ptr %senv, ptr %sb_rhs)
  ret ptr %rv_sb

id_chk_builtin:
  %s_bln = load i32, ptr @g_sym_BOOLEAN, align 4
  %is_bln = icmp eq i32 %isym, %s_bln
  br i1 %is_bln, label %id_ret_BOOLEAN, label %id_chk_ebag

id_ret_BOOLEAN:
  %bpair = alloca [2 x ptr], align 8
  %bf_v = call ptr @val_make_bool(ptr %arena, i64 0)
  %bt_v = call ptr @val_make_bool(ptr %arena, i64 1)
  store ptr %bf_v, ptr %bpair, align 8
  %bp1 = getelementptr inbounds [2 x ptr], ptr %bpair, i64 0, i64 1
  store ptr %bt_v, ptr %bp1, align 8
  %rv_bln = call ptr @val_make_set(ptr %arena, ptr %bpair, i64 2)
  ret ptr %rv_bln

id_chk_ebag:
  %s_ebag = load i32, ptr @g_sym_EmptyBag, align 4
  %is_ebag = icmp eq i32 %isym, %s_ebag
  br i1 %is_ebag, label %id_ret_ebag, label %id_chk_jt

id_ret_ebag:
  %rv_eb = call ptr @val_make_func(ptr %arena, ptr null, i64 0)
  ret ptr %rv_eb

id_chk_jt:
  %s_jt = load i32, ptr @g_sym_JavaTime, align 4
  %is_jt = icmp eq i32 %isym, %s_jt
  br i1 %is_jt, label %id_ret_jt, label %id_chk_var

id_ret_jt:
  %rv_jt = call ptr @val_make_int(ptr %arena, i64 0)
  ret ptr %rv_jt

id_chk_var:
  %rmod = call ptr @env_root_module(ptr %env)
  %vidx = call i32 @module_find_var(ptr %rmod, i32 %isym)
  %is_var = icmp sge i32 %vidx, 0
  br i1 %is_var, label %id_read_var, label %id_chk_const

id_read_var:
  %p_vfl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %vfl = load i32, ptr %p_vfl, align 4
  %vprimed = and i32 %vfl, 1
  %is_vpr = icmp ne i32 %vprimed, 0
  br i1 %is_vpr, label %id_read_next, label %id_read_cur

id_read_next:
  %p_nst = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %nst = load ptr, ptr %p_nst, align 8
  %nst_null = icmp eq ptr %nst, null
  br i1 %nst_null, label %err_unpr, label %id_load_slot

id_read_cur:
  %p_cst = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %cst = load ptr, ptr %p_cst, align 8
  %cst_null = icmp eq ptr %cst, null
  br i1 %cst_null, label %err_unpr, label %id_load_slot

id_load_slot:
  %st_p = phi ptr [ %nst, %id_read_next ], [ %cst, %id_read_cur ]
  %st_vals = load ptr, ptr %st_p, align 8
  %vidx64 = sext i32 %vidx to i64
  %vslot = getelementptr inbounds ptr, ptr %st_vals, i64 %vidx64
  %vval = load ptr, ptr %vslot, align 8
  %vv_null = icmp eq ptr %vval, null
  br i1 %vv_null, label %err_unpr, label %ret_vval

err_unpr:
  %eup = call ptr @eval_err(ptr @.str_err_unprimed, i32 %line)
  ret ptr %eup

ret_vval:
  ret ptr %vval

id_chk_const:
  %ovr_v = call ptr @eval_lookup_cfg_ovr(i32 %isym)
  %has_ovr = icmp ne ptr %ovr_v, null
  br i1 %has_ovr, label %ret_ovr, label %id_chk_mod_const

ret_ovr:
  ret ptr %ovr_v

id_chk_mod_const:
  %cmod = load ptr, ptr %env, align 8
  %cidx = call i32 @module_find_const(ptr %cmod, i32 %isym)
  %is_c = icmp sge i32 %cidx, 0
  br i1 %is_c, label %id_read_const_c, label %id_chk_rconst

id_read_const_c:
  %p_cvc = getelementptr inbounds %Module, ptr %cmod, i32 0, i32 6
  %cvc = load ptr, ptr %p_cvc, align 8
  %cvc_ok = icmp ne ptr %cvc, null
  br i1 %cvc_ok, label %id_load_cc, label %id_chk_rconst

id_load_cc:
  %cidx64 = sext i32 %cidx to i64
  %ccslot = getelementptr inbounds ptr, ptr %cvc, i64 %cidx64
  %ccval = load ptr, ptr %ccslot, align 8
  %cc_ok = icmp ne ptr %ccval, null
  br i1 %cc_ok, label %ret_ccval, label %id_chk_rconst

ret_ccval:
  ret ptr %ccval

id_chk_rconst:
  %rcidx = call i32 @module_find_const(ptr %rmod, i32 %isym)
  %is_rc = icmp sge i32 %rcidx, 0
  br i1 %is_rc, label %id_read_rconst, label %id_chk_op

id_read_rconst:
  %p_cvr = getelementptr inbounds %Module, ptr %rmod, i32 0, i32 6
  %cvr = load ptr, ptr %p_cvr, align 8
  %cvr_ok = icmp ne ptr %cvr, null
  br i1 %cvr_ok, label %id_load_rc, label %id_chk_op

id_load_rc:
  %rcidx64 = sext i32 %rcidx to i64
  %rcslot = getelementptr inbounds ptr, ptr %cvr, i64 %rcidx64
  %rcval = load ptr, ptr %rcslot, align 8
  %rc_ok = icmp ne ptr %rcval, null
  br i1 %rc_ok, label %ret_rcval, label %id_chk_op

ret_rcval:
  ret ptr %rcval

id_chk_op:
  %mop = call ptr @module_find_op(ptr %cmod, i32 %isym)
  %has_mop = icmp ne ptr %mop, null
  br i1 %has_mop, label %id_eval_op, label %id_chk_unnamed_inst

id_eval_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %rv_mop = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ob)
  ret ptr %rv_mop

id_chk_unnamed_inst:
  ; Search unnamed INSTANCEs (int_val == 0) in cmod
  %p_insts = getelementptr inbounds %Module, ptr %cmod, i32 0, i32 10
  %insts = load ptr, ptr %p_insts, align 8
  %p_ni = getelementptr inbounds %Module, ptr %cmod, i32 0, i32 11
  %ni = load i64, ptr %p_ni, align 8
  br label %uinst_loop

uinst_loop:
  %ui = phi i64 [ 0, %id_chk_unnamed_inst ], [ %uni, %uinst_next ]
  %udone = icmp sge i64 %ui, %ni
  br i1 %udone, label %id_err_undef, label %uinst_body

uinst_body:
  %uslot = getelementptr inbounds ptr, ptr %insts, i64 %ui
  %uinst = load ptr, ptr %uslot, align 8
  %p_ualias = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 4
  %ualias = load i64, ptr %p_ualias, align 8
  %is_un = icmp eq i64 %ualias, 0
  br i1 %is_un, label %uinst_chk_mod, label %uinst_next

uinst_chk_mod:
  %p_ums = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 1
  %ums = load i32, ptr %p_ums, align 4
  %umod = call ptr @mod_find_submod(ptr %rmod, i32 %ums)
  %um_ok = icmp ne ptr %umod, null
  br i1 %um_ok, label %uinst_find_op, label %uinst_next

uinst_find_op:
  %uop = call ptr @module_find_op(ptr %umod, i32 %isym)
  %uop_ok = icmp ne ptr %uop, null
  br i1 %uop_ok, label %uinst_run, label %uinst_next

uinst_run:
  %p_usub = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 8
  %usub = load ptr, ptr %p_usub, align 8
  %p_uscnt = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 9
  %uscnt = load i64, ptr %p_uscnt, align 8
  %rv_u = call ptr @eval_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr %usub, i64 %uscnt, i64 0, ptr %umod, ptr %uop, ptr null, i64 0, i32 %line)
  ret ptr %rv_u

uinst_next:
  %uni = add i64 %ui, 1
  br label %uinst_loop

id_err_undef:
  %eu = call ptr @eval_err(ptr @.str_err_undef, i32 %line)
  ret ptr %eu

; --- Unary Operators ---
k_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %un_op = load i32, ptr %p_uop, align 4
  %p_uc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %is_enab = icmp eq i32 %un_op, 6
  br i1 %is_enab, label %u_enabled, label %u_eval_arg

u_enabled:
  %en_rmod = call ptr @env_root_module(ptr %env)
  %p_env_nv = getelementptr inbounds %Module, ptr %en_rmod, i32 0, i32 1
  %en_nv = load i32, ptr %p_env_nv, align 4
  %en_nxt0 = call ptr @state_new(ptr %arena, i32 %en_nv)
  %en_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %en_env, ptr %env, i64 48)
  %p_en_nxt = getelementptr inbounds %Env, ptr %en_env, i32 0, i32 2
  store ptr %en_nxt0, ptr %p_en_nxt, align 8
  %en_list = alloca %StateList, align 8
  call ptr @rt_memset(ptr %en_list, i8 0, i64 24)
  %en_r = call i32 @eval_action(ptr %arena, ptr %en_env, ptr %uc0, ptr %en_nxt0, i32 0, ptr %en_list)
  %en_err = icmp slt i32 %en_r, 0
  br i1 %en_err, label %ret_null, label %u_en_chk

u_en_chk:
  %p_en_len = getelementptr inbounds %StateList, ptr %en_list, i32 0, i32 1
  %en_len = load i64, ptr %p_en_len, align 8
  %en_has = icmp sgt i64 %en_len, 0
  %en_b = zext i1 %en_has to i64
  %rv_en = call ptr @val_make_bool(ptr %arena, i64 %en_b)
  ret ptr %rv_en

u_eval_arg:
  %uv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %uc0)
  %uv_null = icmp eq ptr %uv, null
  br i1 %uv_null, label %ret_null, label %uop_sw

uop_sw:
  switch i32 %un_op, label %err_ast [
    i32 1, label %u_not
    i32 2, label %u_neg
    i32 3, label %u_subset
    i32 4, label %u_union
    i32 5, label %u_domain
  ]

u_not:
  %p_un = getelementptr inbounds %Val, ptr %uv, i32 0, i32 3
  %un = load i64, ptr %p_un, align 8
  %un_z = icmp eq i64 %un, 0
  %un_r = zext i1 %un_z to i64
  %rv_not = call ptr @val_make_bool(ptr %arena, i64 %un_r)
  ret ptr %rv_not

u_neg:
  %p_ug = getelementptr inbounds %Val, ptr %uv, i32 0, i32 3
  %ug = load i64, ptr %p_ug, align 8
  %ug_r = sub i64 0, %ug
  %rv_neg = call ptr @val_make_int(ptr %arena, i64 %ug_r)
  ret ptr %rv_neg

u_subset:
  %rv_sub = call ptr @eval_set_powerset(ptr %arena, ptr %uv)
  ret ptr %rv_sub

u_union:
  %rv_uni = call ptr @eval_set_union(ptr %arena, ptr %uv)
  ret ptr %rv_uni

u_domain:
  %rv_dom = call ptr @val_func_domain(ptr %arena, ptr %uv)
  ret ptr %rv_dom

; --- Binary Operators ---
k_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  ; Short-circuit boolean ops and lazy \in / \notin / \subseteq first
  switch i32 %bop, label %bin_eval_both [
    i32 1,  label %b_and
    i32 2,  label %b_or
    i32 3,  label %b_implies
    i32 18, label %b_in
    i32 19, label %b_notin
    i32 20, label %b_subseteq_lazy
  ]

b_and:
  %ba0 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc0)
  %ba0_err = icmp slt i32 %ba0, 0
  br i1 %ba0_err, label %ret_null, label %b_and_chk

b_and_chk:
  %ba0_f = icmp eq i32 %ba0, 0
  br i1 %ba0_f, label %ret_false_val, label %b_and_rhs

b_and_rhs:
  %ba1 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc1)
  %ba1_err = icmp slt i32 %ba1, 0
  br i1 %ba1_err, label %ret_null, label %b_and_ret

b_and_ret:
  %ba1_64 = sext i32 %ba1 to i64
  %rv_and = call ptr @val_make_bool(ptr %arena, i64 %ba1_64)
  ret ptr %rv_and

b_or:
  %bo0 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc0)
  %bo0_err = icmp slt i32 %bo0, 0
  br i1 %bo0_err, label %ret_null, label %b_or_chk

b_or_chk:
  %bo0_t = icmp ne i32 %bo0, 0
  br i1 %bo0_t, label %ret_true_val, label %b_or_rhs

b_or_rhs:
  %bo1 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc1)
  %bo1_err = icmp slt i32 %bo1, 0
  br i1 %bo1_err, label %ret_null, label %b_or_ret

b_or_ret:
  %bo1_64 = sext i32 %bo1 to i64
  %rv_or = call ptr @val_make_bool(ptr %arena, i64 %bo1_64)
  ret ptr %rv_or

b_implies:
  %bi0 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc0)
  %bi0_err = icmp slt i32 %bi0, 0
  br i1 %bi0_err, label %ret_null, label %b_imp_chk

b_imp_chk:
  %bi0_f = icmp eq i32 %bi0, 0
  br i1 %bi0_f, label %ret_true_val, label %b_imp_rhs

b_imp_rhs:
  %bi1 = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc1)
  %bi1_err = icmp slt i32 %bi1, 0
  br i1 %bi1_err, label %ret_null, label %b_imp_ret

b_imp_ret:
  %bi1_64 = sext i32 %bi1 to i64
  %rv_imp = call ptr @val_make_bool(ptr %arena, i64 %bi1_64)
  ret ptr %rv_imp

b_in:
  %el_in = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0)
  %ein_err = icmp eq ptr %el_in, null
  br i1 %ein_err, label %ret_null, label %b_in_do

b_in_do:
  %in_r = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %el_in, ptr %bc1)
  %in_err = icmp slt i32 %in_r, 0
  br i1 %in_err, label %ret_null, label %b_in_ret

b_in_ret:
  %in_64 = sext i32 %in_r to i64
  %rv_in = call ptr @val_make_bool(ptr %arena, i64 %in_64)
  ret ptr %rv_in

b_notin:
  %el_ni = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0)
  %eni_err = icmp eq ptr %el_ni, null
  br i1 %eni_err, label %ret_null, label %b_ni_do

b_ni_do:
  %ni_r = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %el_ni, ptr %bc1)
  %ni_err = icmp slt i32 %ni_r, 0
  br i1 %ni_err, label %ret_null, label %b_ni_ret

b_ni_ret:
  %ni_inv = icmp eq i32 %ni_r, 0
  %ni_64 = zext i1 %ni_inv to i64
  %rv_ni = call ptr @val_make_bool(ptr %arena, i64 %ni_64)
  ret ptr %rv_ni

b_subseteq_lazy:
  %sl_lhs = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0)
  %sll_err = icmp eq ptr %sl_lhs, null
  br i1 %sll_err, label %ret_null, label %b_sub_loop_init

b_sub_loop_init:
  %sl_len_p = alloca i64, align 8
  %sl_arr = call ptr @val_set_to_array(ptr %arena, ptr %sl_lhs, ptr %sl_len_p)
  %sl_len = load i64, ptr %sl_len_p, align 8
  br label %b_sub_loop

b_sub_loop:
  %sli = phi i64 [ 0, %b_sub_loop_init ], [ %slni, %b_sub_next ]
  %sldone = icmp sge i64 %sli, %sl_len
  br i1 %sldone, label %ret_true_val, label %b_sub_body

b_sub_body:
  %slslot = getelementptr inbounds ptr, ptr %sl_arr, i64 %sli
  %slel = load ptr, ptr %slslot, align 8
  %slm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %slel, ptr %bc1)
  %slm_err = icmp slt i32 %slm, 0
  br i1 %slm_err, label %ret_null, label %b_sub_chk

b_sub_chk:
  %slm_ok = icmp ne i32 %slm, 0
  br i1 %slm_ok, label %b_sub_next, label %ret_false_val

b_sub_next:
  %slni = add i64 %sli, 1
  br label %b_sub_loop

bin_eval_both:
  %lv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0)
  %lv_null = icmp eq ptr %lv, null
  br i1 %lv_null, label %ret_null, label %bin_eval_r

bin_eval_r:
  %rv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc1)
  %rv_null = icmp eq ptr %rv, null
  br i1 %rv_null, label %ret_null, label %bin_sw

bin_sw:
  switch i32 %bop, label %err_ast [
    i32 4,  label %b_iff
    i32 5,  label %b_eq
    i32 6,  label %b_neq
    i32 7,  label %b_lt
    i32 8,  label %b_le
    i32 9,  label %b_gt
    i32 10, label %b_ge
    i32 11, label %b_add
    i32 12, label %b_sub
    i32 13, label %b_mul
    i32 14, label %b_div
    i32 15, label %b_mod
    i32 16, label %b_pow
    i32 17, label %b_dotdot
    i32 20, label %b_subseteq
    i32 21, label %b_cup
    i32 22, label %b_cap
    i32 23, label %b_setminus
    i32 24, label %b_cross
    i32 25, label %b_concat
    i32 26, label %b_colongt
    i32 27, label %b_atat
  ]

b_iff:
  %p_la = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %la = load i64, ptr %p_la, align 8
  %p_ra = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %ra = load i64, ptr %p_ra, align 8
  %lb = icmp ne i64 %la, 0
  %rb = icmp ne i64 %ra, 0
  %iff_b = icmp eq i1 %lb, %rb
  %iff_64 = zext i1 %iff_b to i64
  %rv_iff = call ptr @val_make_bool(ptr %arena, i64 %iff_64)
  ret ptr %rv_iff

b_eq:
  %eq_i = call i32 @val_eq(ptr %lv, ptr %rv)
  %eq_64 = sext i32 %eq_i to i64
  %rv_eq = call ptr @val_make_bool(ptr %arena, i64 %eq_64)
  ret ptr %rv_eq

b_neq:
  %neq_i = call i32 @val_eq(ptr %lv, ptr %rv)
  %neq_b = icmp eq i32 %neq_i, 0
  %neq_64 = zext i1 %neq_b to i64
  %rv_neq = call ptr @val_make_bool(ptr %arena, i64 %neq_64)
  ret ptr %rv_neq

b_lt:
  %p_lt1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %lt1 = load i64, ptr %p_lt1, align 8
  %p_lt2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %lt2 = load i64, ptr %p_lt2, align 8
  %lt_b = icmp slt i64 %lt1, %lt2
  %lt_64 = zext i1 %lt_b to i64
  %rv_lt = call ptr @val_make_bool(ptr %arena, i64 %lt_64)
  ret ptr %rv_lt

b_le:
  %p_le1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %le1 = load i64, ptr %p_le1, align 8
  %p_le2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %le2 = load i64, ptr %p_le2, align 8
  %le_b = icmp sle i64 %le1, %le2
  %le_64 = zext i1 %le_b to i64
  %rv_le = call ptr @val_make_bool(ptr %arena, i64 %le_64)
  ret ptr %rv_le

b_gt:
  %p_gt1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %gt1 = load i64, ptr %p_gt1, align 8
  %p_gt2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %gt2 = load i64, ptr %p_gt2, align 8
  %gt_b = icmp sgt i64 %gt1, %gt2
  %gt_64 = zext i1 %gt_b to i64
  %rv_gt = call ptr @val_make_bool(ptr %arena, i64 %gt_64)
  ret ptr %rv_gt

b_ge:
  %p_ge1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %ge1 = load i64, ptr %p_ge1, align 8
  %p_ge2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %ge2 = load i64, ptr %p_ge2, align 8
  %ge_b = icmp sge i64 %ge1, %ge2
  %ge_64 = zext i1 %ge_b to i64
  %rv_ge = call ptr @val_make_bool(ptr %arena, i64 %ge_64)
  ret ptr %rv_ge

b_add:
  %p_a1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %a1 = load i64, ptr %p_a1, align 8
  %p_a2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %a2 = load i64, ptr %p_a2, align 8
  %sum = add i64 %a1, %a2
  %rv_add = call ptr @val_make_int(ptr %arena, i64 %sum)
  ret ptr %rv_add

b_sub:
  %p_s1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %s1 = load i64, ptr %p_s1, align 8
  %p_s2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %s2 = load i64, ptr %p_s2, align 8
  %dif = sub i64 %s1, %s2
  %rv_bsub = call ptr @val_make_int(ptr %arena, i64 %dif)
  ret ptr %rv_bsub

b_mul:
  %p_m1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %m1 = load i64, ptr %p_m1, align 8
  %p_m2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %m2 = load i64, ptr %p_m2, align 8
  %prd = mul i64 %m1, %m2
  %rv_mul = call ptr @val_make_int(ptr %arena, i64 %prd)
  ret ptr %rv_mul

b_div:
  %p_d1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %d1 = load i64, ptr %p_d1, align 8
  %p_d2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %d2 = load i64, ptr %p_d2, align 8
  %d2_z = icmp eq i64 %d2, 0
  br i1 %d2_z, label %err_div0, label %do_div

do_div:
  %q = call i64 @tla_div(i64 %d1, i64 %d2)
  %rv_div = call ptr @val_make_int(ptr %arena, i64 %q)
  ret ptr %rv_div

b_mod:
  %p_md1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %md1 = load i64, ptr %p_md1, align 8
  %p_md2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %md2 = load i64, ptr %p_md2, align 8
  %md2_le0 = icmp sle i64 %md2, 0
  br i1 %md2_le0, label %err_div0, label %do_mod

do_mod:
  %rm = call i64 @tla_mod(i64 %md1, i64 %md2)
  %rv_bmod = call ptr @val_make_int(ptr %arena, i64 %rm)
  ret ptr %rv_bmod

err_div0:
  %ed0 = call ptr @eval_err(ptr @.str_err_div0, i32 %line)
  ret ptr %ed0

b_pow:
  %p_pw1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %pw1 = load i64, ptr %p_pw1, align 8
  %p_pw2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %pw2 = load i64, ptr %p_pw2, align 8
  %pw = call i64 @tla_pow(i64 %pw1, i64 %pw2)
  %rv_pw = call ptr @val_make_int(ptr %arena, i64 %pw)
  ret ptr %rv_pw

b_dotdot:
  %p_lo = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %p_hi = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %hi = load i64, ptr %p_hi, align 8
  %rv_iv = call ptr @val_make_interval(ptr %arena, i64 %lo, i64 %hi)
  ret ptr %rv_iv

b_subseteq:
  %ss_i = call i32 @eval_set_subset(ptr %arena, ptr %lv, ptr %rv)
  %ss_64 = sext i32 %ss_i to i64
  %rv_ss = call ptr @val_make_bool(ptr %arena, i64 %ss_64)
  ret ptr %rv_ss

b_cup:
  %rv_cup = call ptr @eval_set_cup(ptr %arena, ptr %lv, ptr %rv)
  ret ptr %rv_cup

b_cap:
  %rv_cap = call ptr @eval_set_cap(ptr %arena, ptr %lv, ptr %rv)
  ret ptr %rv_cap

b_setminus:
  %rv_sm = call ptr @eval_set_diff(ptr %arena, ptr %lv, ptr %rv)
  ret ptr %rv_sm

b_cross:
  %rv_cr = call ptr @eval_set_cross(ptr %arena, ptr %lv, ptr %rv)
  ret ptr %rv_cr

b_concat:
  %rv_cc = call ptr @eval_seq_concat(ptr %arena, ptr %lv, ptr %rv, i32 %line)
  ret ptr %rv_cc

b_colongt:
  %kv1 = alloca %KVEntry, align 8
  store ptr %lv, ptr %kv1, align 8
  %kv1_v = getelementptr inbounds %KVEntry, ptr %kv1, i32 0, i32 1
  store ptr %rv, ptr %kv1_v, align 8
  %rv_cg = call ptr @val_make_func(ptr %arena, ptr %kv1, i64 1)
  ret ptr %rv_cg

b_atat:
  %rv_at = call ptr @eval_func_merge(ptr %arena, ptr %lv, ptr %rv)
  ret ptr %rv_at

; --- Bulleted Junction Lists (short-circuiting) ---
k_and_list:
  %p_ali = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ali = load ptr, ptr %p_ali, align 8
  %p_alc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %alc = load i64, ptr %p_alc, align 8
  br label %andl_loop

andl_loop:
  %ai = phi i64 [ 0, %k_and_list ], [ %ani, %andl_next ]
  %adone = icmp sge i64 %ai, %alc
  br i1 %adone, label %ret_true_val, label %andl_body

andl_body:
  %aslot = getelementptr inbounds ptr, ptr %ali, i64 %ai
  %aitem = load ptr, ptr %aslot, align 8
  %ab = call i32 @eval_bool(ptr %arena, ptr %env, ptr %aitem)
  %aerr = icmp slt i32 %ab, 0
  br i1 %aerr, label %ret_null, label %andl_chk

andl_chk:
  %af = icmp eq i32 %ab, 0
  br i1 %af, label %ret_false_val, label %andl_next

andl_next:
  %ani = add i64 %ai, 1
  br label %andl_loop

k_or_list:
  %p_oli = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oli = load ptr, ptr %p_oli, align 8
  %p_olc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %olc = load i64, ptr %p_olc, align 8
  br label %orl_loop

orl_loop:
  %oi = phi i64 [ 0, %k_or_list ], [ %oni, %orl_next ]
  %odone = icmp sge i64 %oi, %olc
  br i1 %odone, label %ret_false_val, label %orl_body

orl_body:
  %oslot = getelementptr inbounds ptr, ptr %oli, i64 %oi
  %oitem = load ptr, ptr %oslot, align 8
  %orl_b = call i32 @eval_bool(ptr %arena, ptr %env, ptr %oitem)
  %oerr = icmp slt i32 %orl_b, 0
  br i1 %oerr, label %ret_null, label %orl_chk

orl_chk:
  %ot = icmp ne i32 %orl_b, 0
  br i1 %ot, label %ret_true_val, label %orl_next

orl_next:
  %oni = add i64 %oi, 1
  br label %orl_loop

; --- IF / THEN / ELSE ---
k_if:
  %p_ifc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ifc = load ptr, ptr %p_ifc, align 8
  %ifb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %ifc)
  %iferr = icmp slt i32 %ifb, 0
  br i1 %iferr, label %ret_null, label %if_br

if_br:
  %ift = icmp ne i32 %ifb, 0
  br i1 %ift, label %if_then, label %if_else

if_then:
  %p_th = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %th = load ptr, ptr %p_th, align 8
  %rv_th = call ptr @eval_expr(ptr %arena, ptr %env, ptr %th)
  ret ptr %rv_th

if_else:
  %p_el = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %el = load ptr, ptr %p_el, align 8
  %rv_el = call ptr @eval_expr(ptr %arena, ptr %env, ptr %el)
  ret ptr %rv_el

; --- CASE ... [] OTHER -> ... ---
k_case:
  %p_carms = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %carms = load ptr, ptr %p_carms, align 8
  %p_ccnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ccnt = load i64, ptr %p_ccnt, align 8
  br label %case_loop

case_loop:
  %ci = phi i64 [ 0, %k_case ], [ %cni, %case_next ]
  %cdone = icmp sge i64 %ci, %ccnt
  br i1 %cdone, label %case_other, label %case_body

case_body:
  %cslot = getelementptr inbounds ptr, ptr %carms, i64 %ci
  %arm = load ptr, ptr %cslot, align 8
  %p_ag = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 5
  %ag = load ptr, ptr %p_ag, align 8
  %cb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %ag)
  %cerr = icmp slt i32 %cb, 0
  br i1 %cerr, label %ret_null, label %case_chk

case_chk:
  %ct = icmp ne i32 %cb, 0
  br i1 %ct, label %case_hit, label %case_next

case_hit:
  %p_ae = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ae = load ptr, ptr %p_ae, align 8
  %rv_ca = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ae)
  ret ptr %rv_ca

case_next:
  %cni = add i64 %ci, 1
  br label %case_loop

case_other:
  %p_oth = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %oth = load ptr, ptr %p_oth, align 8
  %has_oth = icmp ne ptr %oth, null
  br i1 %has_oth, label %case_eval_oth, label %err_case

case_eval_oth:
  %rv_oth = call ptr @eval_expr(ptr %arena, ptr %env, ptr %oth)
  ret ptr %rv_oth

err_case:
  %ec = call ptr @eval_err(ptr @.str_err_case, i32 %line)
  ret ptr %ec

; --- LET ... IN ... ---
k_let:
  %p_ldefs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ldefs = load ptr, ptr %p_ldefs, align 8
  %p_lcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lcnt = load i64, ptr %p_lcnt, align 8
  %p_lbody = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lbody = load ptr, ptr %p_lbody, align 8
  %rv_let = call ptr @eval_let_rec(ptr %arena, ptr %env, ptr %ldefs, i64 %lcnt, i64 0, ptr %lbody)
  ret ptr %rv_let

; --- UNCHANGED in expression context (checks v' = v) ---
k_unchanged:
  %p_unc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %unc0 = load ptr, ptr %p_unc0, align 8
  %u_cur = call ptr @eval_expr(ptr %arena, ptr %env, ptr %unc0)
  %uc_null = icmp eq ptr %u_cur, null
  br i1 %uc_null, label %ret_null, label %unc_prime

unc_prime:
  %uenv = alloca %Env, align 8
  call void @env_push(ptr %uenv, ptr %env, i32 0, ptr null, i32 1)
  %u_nxt = call ptr @eval_expr(ptr %arena, ptr %uenv, ptr %unc0)
  %un_null = icmp eq ptr %u_nxt, null
  br i1 %un_null, label %ret_null, label %unc_cmp

unc_cmp:
  %ueq = call i32 @val_eq(ptr %u_cur, ptr %u_nxt)
  %ueq64 = sext i32 %ueq to i64
  %rv_unc = call ptr @val_make_bool(ptr %arena, i64 %ueq64)
  ret ptr %rv_unc

; --- Quantifiers (\A, \E) ---
k_quant:
  %p_qop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qop = load i32, ptr %p_qop, align 4
  %p_qb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qb = load ptr, ptr %p_qb, align 8
  %p_qcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qcnt = load i64, ptr %p_qcnt, align 8
  %p_qbody = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbody = load ptr, ptr %p_qbody, align 8
  %qkbuf = alloca [32 x ptr], align 8
  %is_fa = icmp eq i32 %qop, 1
  %qmode = select i1 %is_fa, i32 0, i32 1
  %qr = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %qb, i64 0, i64 %qcnt, i64 0, i32 %qmode, ptr %qbody, ptr null, ptr %qkbuf, i64 0)
  %qerr = icmp slt i32 %qr, 0
  br i1 %qerr, label %ret_null, label %q_res

q_res:
  br i1 %is_fa, label %q_fa_res, label %q_ex_res

q_fa_res:
  ; For \A: returns 2 if any was false, 0 if all true
  %fa_t = icmp eq i32 %qr, 0
  %fa_64 = zext i1 %fa_t to i64
  %rv_fa = call ptr @val_make_bool(ptr %arena, i64 %fa_64)
  ret ptr %rv_fa

q_ex_res:
  ; For \E: returns 3 if any was true, 0 if all false
  %ex_t = icmp eq i32 %qr, 3
  %ex_64 = zext i1 %ex_t to i64
  %rv_ex = call ptr @val_make_bool(ptr %arena, i64 %ex_64)
  ret ptr %rv_ex

; --- CHOOSE x \in S : P ---
k_choose:
  %p_chb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %chb = load ptr, ptr %p_chb, align 8
  %p_chp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %chp = load ptr, ptr %p_chp, align 8
  %ch_barr = alloca [1 x ptr], align 8
  store ptr %chb, ptr %ch_barr, align 8
  %ch_out = alloca ptr, align 8
  store ptr null, ptr %ch_out, align 8
  %chkbuf = alloca [4 x ptr], align 8
  %chr = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %ch_barr, i64 0, i64 1, i64 0, i32 5, ptr %chp, ptr %ch_out, ptr %chkbuf, i64 0)
  %cherr = icmp slt i32 %chr, 0
  br i1 %cherr, label %ret_null, label %ch_chk

ch_chk:
  %ch_found = icmp eq i32 %chr, 3
  br i1 %ch_found, label %ch_ret, label %err_choose

ch_ret:
  %chv = load ptr, ptr %ch_out, align 8
  ret ptr %chv

err_choose:
  %ech = call ptr @eval_err(ptr @.str_err_choose, i32 %line)
  ret ptr %ech

; --- Set Enumeration {e1, e2, ...} ---
k_set_enum:
  %p_sei = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %sei = load ptr, ptr %p_sei, align 8
  %p_sec = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %sec = load i64, ptr %p_sec, align 8
  %se_empty = icmp sle i64 %sec, 0
  br i1 %se_empty, label %se_ret_empty, label %se_alloc

se_ret_empty:
  %rv_es = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %rv_es

se_alloc:
  %se_b = shl i64 %sec, 3
  %se_arr = call ptr @arena_alloc(ptr %arena, i64 %se_b)
  br label %se_loop

se_loop:
  %sei_i = phi i64 [ 0, %se_alloc ], [ %sei_ni, %se_ok ]
  %sedone = icmp sge i64 %sei_i, %sec
  br i1 %sedone, label %se_done, label %se_body

se_body:
  %ses = getelementptr inbounds ptr, ptr %sei, i64 %sei_i
  %sen = load ptr, ptr %ses, align 8
  %sev = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sen)
  %se_err = icmp eq ptr %sev, null
  br i1 %se_err, label %ret_null, label %se_ok

se_ok:
  %sedst = getelementptr inbounds ptr, ptr %se_arr, i64 %sei_i
  store ptr %sev, ptr %sedst, align 8
  %sei_ni = add i64 %sei_i, 1
  br label %se_loop

se_done:
  %rv_se = call ptr @val_make_set(ptr %arena, ptr %se_arr, i64 %sec)
  ret ptr %rv_se

; --- Set Filter {x \in S : P} ---
k_set_filter:
  %p_sfb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sfb = load ptr, ptr %p_sfb, align 8
  %p_sfp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %sfp = load ptr, ptr %p_sfp, align 8
  %sf_barr = alloca [1 x ptr], align 8
  store ptr %sfb, ptr %sf_barr, align 8
  %sf_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %sf_vec, i8 0, i64 24)
  %sfkbuf = alloca [4 x ptr], align 8
  %sfr = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %sf_barr, i64 0, i64 1, i64 0, i32 6, ptr %sfp, ptr %sf_vec, ptr %sfkbuf, i64 0)
  %sferr = icmp slt i32 %sfr, 0
  br i1 %sferr, label %ret_null, label %sf_done

sf_done:
  %sf_items = load ptr, ptr %sf_vec, align 8
  %p_sflen = getelementptr inbounds %PtrVec, ptr %sf_vec, i32 0, i32 1
  %sflen = load i64, ptr %p_sflen, align 8
  %rv_sf = call ptr @val_make_set(ptr %arena, ptr %sf_items, i64 %sflen)
  ret ptr %rv_sf

; --- Set Map {e : x \in S, ...} ---
k_set_map:
  %p_sme = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sme = load ptr, ptr %p_sme, align 8
  %p_smb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %smb = load ptr, ptr %p_smb, align 8
  %p_smc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %smc = load i64, ptr %p_smc, align 8
  %sm_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %sm_vec, i8 0, i64 24)
  %smkbuf = alloca [32 x ptr], align 8
  %smr = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %smb, i64 0, i64 %smc, i64 0, i32 2, ptr %sme, ptr %sm_vec, ptr %smkbuf, i64 0)
  %smerr = icmp slt i32 %smr, 0
  br i1 %smerr, label %ret_null, label %sm_done

sm_done:
  %sm_items = load ptr, ptr %sm_vec, align 8
  %p_sml = getelementptr inbounds %PtrVec, ptr %sm_vec, i32 0, i32 1
  %sml = load i64, ptr %p_sml, align 8
  %rv_smap = call ptr @val_make_set(ptr %arena, ptr %sm_items, i64 %sml)
  ret ptr %rv_smap

; --- Tuple / Sequence <<e1, ..., en>> ---
k_tuple:
  %p_ti = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ti = load ptr, ptr %p_ti, align 8
  %p_tc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %tc = load i64, ptr %p_tc, align 8
  %t_empty = icmp sle i64 %tc, 0
  br i1 %t_empty, label %t_ret_empty, label %t_alloc

t_ret_empty:
  %rv_et = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %rv_et

t_alloc:
  %t_b = shl i64 %tc, 3
  %t_arr = call ptr @arena_alloc(ptr %arena, i64 %t_b)
  br label %t_loop

t_loop:
  %ti_i = phi i64 [ 0, %t_alloc ], [ %ti_ni, %t_ok ]
  %tdone = icmp sge i64 %ti_i, %tc
  br i1 %tdone, label %t_done, label %t_body

t_body:
  %ts = getelementptr inbounds ptr, ptr %ti, i64 %ti_i
  %tn = load ptr, ptr %ts, align 8
  %tv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %tn)
  %t_err = icmp eq ptr %tv, null
  br i1 %t_err, label %ret_null, label %t_ok

t_ok:
  %tdst = getelementptr inbounds ptr, ptr %t_arr, i64 %ti_i
  store ptr %tv, ptr %tdst, align 8
  %ti_ni = add i64 %ti_i, 1
  br label %t_loop

t_done:
  %rv_t = call ptr @val_make_seq(ptr %arena, ptr %t_arr, i64 %tc)
  ret ptr %rv_t

; --- Record [a |-> e1, b |-> e2] ---
k_record:
  %p_ri = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ri = load ptr, ptr %p_ri, align 8
  %p_rc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rc = load i64, ptr %p_rc, align 8
  %r_b = shl i64 %rc, 4
  %r_arr = call ptr @arena_alloc(ptr %arena, i64 %r_b)
  br label %r_loop

r_loop:
  %ri_i = phi i64 [ 0, %k_record ], [ %ri_ni, %r_ok ]
  %rdone = icmp sge i64 %ri_i, %rc
  br i1 %rdone, label %r_done, label %r_body

r_body:
  %rs = getelementptr inbounds ptr, ptr %ri, i64 %ri_i
  %rf = load ptr, ptr %rs, align 8
  %p_rfs = getelementptr inbounds %AstNode, ptr %rf, i32 0, i32 1
  %rfs = load i32, ptr %p_rfs, align 4
  %p_rfv = getelementptr inbounds %AstNode, ptr %rf, i32 0, i32 5
  %rfv = load ptr, ptr %p_rfv, align 8
  %rk = call ptr @val_make_str(ptr %arena, i32 %rfs)
  %rv_f = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rfv)
  %rf_err = icmp eq ptr %rv_f, null
  br i1 %rf_err, label %ret_null, label %r_ok

r_ok:
  %rslot = getelementptr inbounds %KVEntry, ptr %r_arr, i64 %ri_i
  store ptr %rk, ptr %rslot, align 8
  %rslot_v = getelementptr inbounds %KVEntry, ptr %rslot, i32 0, i32 1
  store ptr %rv_f, ptr %rslot_v, align 8
  %ri_ni = add i64 %ri_i, 1
  br label %r_loop

r_done:
  %rv_rec = call ptr @val_make_record(ptr %arena, ptr %r_arr, i64 %rc)
  ret ptr %rv_rec

; --- Record Set [a : S1, b : S2] ---
k_record_set:
  %p_rsi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %rsi = load ptr, ptr %p_rsi, align 8
  %p_rsc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %rsc = load i64, ptr %p_rsc, align 8
  %rv_rs = call ptr @eval_record_set(ptr %arena, ptr %env, ptr %rsi, i64 %rsc)
  ret ptr %rv_rs

; --- Record Field Access r.f ---
k_field_access:
  %p_fac0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fac0 = load ptr, ptr %p_fac0, align 8
  %p_fas = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %fas = load i32, ptr %p_fas, align 4
  %fa_rec = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fac0)
  %fa_null = icmp eq ptr %fa_rec, null
  br i1 %fa_null, label %ret_null, label %fa_apply

fa_apply:
  %fa_key = call ptr @val_make_str(ptr %arena, i32 %fas)
  %fa_val = call ptr @val_func_apply(ptr %fa_rec, ptr %fa_key)
  %fa_miss = icmp eq ptr %fa_val, null
  br i1 %fa_miss, label %err_dom, label %ret_faval

ret_faval:
  ret ptr %fa_val

; --- Function Construction [x \in S, ... |-> body] ---
k_func_def:
  %p_fdb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fdb = load ptr, ptr %p_fdb, align 8
  %p_fdi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fdi = load ptr, ptr %p_fdi, align 8
  %p_fdc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %fdc = load i64, ptr %p_fdc, align 8
  %fd_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %fd_kv, i8 0, i64 24)
  %fdkbuf = alloca [32 x ptr], align 8
  %fdr = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %fdi, i64 0, i64 %fdc, i64 0, i32 3, ptr %fdb, ptr %fd_kv, ptr %fdkbuf, i64 0)
  %fderr = icmp slt i32 %fdr, 0
  br i1 %fderr, label %ret_null, label %fd_done

fd_done:
  %fd_items = load ptr, ptr %fd_kv, align 8
  %p_fdl = getelementptr inbounds %KVVec, ptr %fd_kv, i32 0, i32 1
  %fdl = load i64, ptr %p_fdl, align 8
  %rv_fd = call ptr @val_make_func(ptr %arena, ptr %fd_items, i64 %fdl)
  ret ptr %rv_fd

; --- Function Set [S -> T] ---
k_func_set:
  %p_fsd = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fsd = load ptr, ptr %p_fsd, align 8
  %p_fsc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %fsc = load ptr, ptr %p_fsc, align 8
  %fsdv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fsd)
  %fsd_err = icmp eq ptr %fsdv, null
  br i1 %fsd_err, label %ret_null, label %fs_cod

fs_cod:
  %fscv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fsc)
  %fsc_err = icmp eq ptr %fscv, null
  br i1 %fsc_err, label %ret_null, label %fs_do

fs_do:
  %rv_fs = call ptr @eval_func_set(ptr %arena, ptr %fsdv, ptr %fscv)
  ret ptr %rv_fs

; --- Function Application f[a1, ..., ak] ---
k_func_app:
  %p_faf = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %faf = load ptr, ptr %p_faf, align 8
  %p_fai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fai = load ptr, ptr %p_fai, align 8
  %p_fac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %fac = load i64, ptr %p_fac, align 8
  ; Check if faf is a lazy recursive function (LET or module-level f[x \in S] == ...)
  %faf_k = load i32, ptr %faf, align 4
  %faf_is_id = icmp eq i32 %faf_k, 4
  br i1 %faf_is_id, label %fa_chk_rec, label %fa_eval_normal

fa_chk_rec:
  %p_faf_s = getelementptr inbounds %AstNode, ptr %faf, i32 0, i32 1
  %faf_s = load i32, ptr %p_faf_s, align 4
  %falk_p = alloca i32, align 4
  %faloc = call ptr @env_lookup_local(ptr %env, i32 %faf_s, ptr %falk_p)
  %falk = load i32, ptr %falk_p, align 4
  %is_rfb = icmp eq i32 %falk, 8
  br i1 %is_rfb, label %fa_rec_from_rfb, label %fa_chk_mod_rec

fa_rec_from_rfb:
  %rfb_op = load ptr, ptr %faloc, align 8
  br label %fa_rec_eval_arg

fa_chk_mod_rec:
  %falk_z = icmp eq i32 %falk, 0
  br i1 %falk_z, label %fa_chk_mod_rec2, label %fa_eval_normal

fa_chk_mod_rec2:
  %fa_mod = load ptr, ptr %env, align 8
  %fa_mop = call ptr @module_find_op(ptr %fa_mod, i32 %faf_s)
  %has_famop = icmp ne ptr %fa_mop, null
  br i1 %has_famop, label %fa_chk_mod_rec3, label %fa_eval_normal

fa_chk_mod_rec3:
  %p_fmfl = getelementptr inbounds %AstNode, ptr %fa_mop, i32 0, i32 3
  %fmfl = load i32, ptr %p_fmfl, align 4
  %fm_rec = and i32 %fmfl, 2
  %fm_is_r = icmp ne i32 %fm_rec, 0
  %p_fmb = getelementptr inbounds %AstNode, ptr %fa_mop, i32 0, i32 5
  %fmb = load ptr, ptr %p_fmb, align 8
  %fmb_ok = icmp ne ptr %fmb, null
  %fm_both = and i1 %fm_is_r, %fmb_ok
  br i1 %fm_both, label %fa_chk_mod_rec4, label %fa_eval_normal

fa_chk_mod_rec4:
  %fmbk = load i32, ptr %fmb, align 4
  %fmb_fd = icmp eq i32 %fmbk, 34
  br i1 %fmb_fd, label %fa_rec_eval_arg, label %fa_eval_normal

fa_rec_eval_arg:
  %rec_op_p = phi ptr [ %rfb_op, %fa_rec_from_rfb ], [ %fa_mop, %fa_chk_mod_rec4 ]
  %rec_rfb_p = phi ptr [ %faloc, %fa_rec_from_rfb ], [ null, %fa_chk_mod_rec4 ]
  %r_a0 = load ptr, ptr %fai, align 8
  %r_k1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %r_a0)
  %rk1_err = icmp eq ptr %r_k1, null
  br i1 %rk1_err, label %ret_null, label %fa_rec_call

fa_rec_call:
  %rv_recfn = call ptr @eval_apply_rec_func(ptr %arena, ptr %env, ptr %rec_op_p, ptr %rec_rfb_p, ptr %r_k1, i32 %line)
  ret ptr %rv_recfn

fa_eval_normal:
  %fn_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %faf)
  %fn_err = icmp eq ptr %fn_v, null
  br i1 %fn_err, label %ret_null, label %fa_args

fa_args:
  %fa_one = icmp eq i64 %fac, 1
  br i1 %fa_one, label %fa_1arg, label %fa_narg

fa_1arg:
  %fa_a0 = load ptr, ptr %fai, align 8
  %fa_k1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fa_a0)
  %fak1_err = icmp eq ptr %fa_k1, null
  br i1 %fak1_err, label %ret_null, label %fa_do_apply

fa_narg:
  %fan_b = shl i64 %fac, 3
  %fan_arr = call ptr @arena_alloc(ptr %arena, i64 %fan_b)
  br label %fan_loop

fan_loop:
  %fni = phi i64 [ 0, %fa_narg ], [ %fnni, %fan_ok ]
  %fndone = icmp sge i64 %fni, %fac
  br i1 %fndone, label %fan_mk, label %fan_body

fan_body:
  %fans = getelementptr inbounds ptr, ptr %fai, i64 %fni
  %fann = load ptr, ptr %fans, align 8
  %fanv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fann)
  %fan_err = icmp eq ptr %fanv, null
  br i1 %fan_err, label %ret_null, label %fan_ok

fan_ok:
  %fand = getelementptr inbounds ptr, ptr %fan_arr, i64 %fni
  store ptr %fanv, ptr %fand, align 8
  %fnni = add i64 %fni, 1
  br label %fan_loop

fan_mk:
  %fa_kn = call ptr @val_make_seq(ptr %arena, ptr %fan_arr, i64 %fac)
  br label %fa_do_apply

fa_do_apply:
  %fa_k = phi ptr [ %fa_k1, %fa_1arg ], [ %fa_kn, %fan_mk ]
  %fa_res = call ptr @val_func_apply(ptr %fn_v, ptr %fa_k)
  %far_null = icmp eq ptr %fa_res, null
  br i1 %far_null, label %err_dom, label %ret_fares

err_dom:
  %edom = call ptr @eval_err(ptr @.str_err_domain, i32 %line)
  ret ptr %edom

ret_fares:
  ret ptr %fa_res

; --- EXCEPT [f EXCEPT ![p1] = v1, ...] ---
k_except:
  %p_exf = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %exf = load ptr, ptr %p_exf, align 8
  %ex_base = call ptr @eval_expr(ptr %arena, ptr %env, ptr %exf)
  %exb_err = icmp eq ptr %ex_base, null
  br i1 %exb_err, label %ret_null, label %ex_loop_init

ex_loop_init:
  %p_exi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %exi = load ptr, ptr %p_exi, align 8
  %p_exc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %exc = load i64, ptr %p_exc, align 8
  br label %ex_loop

ex_loop:
  %ei = phi i64 [ 0, %ex_loop_init ], [ %eni, %ex_ok ]
  %cur_f = phi ptr [ %ex_base, %ex_loop_init ], [ %next_f, %ex_ok ]
  %edone = icmp sge i64 %ei, %exc
  br i1 %edone, label %ex_done, label %ex_body

ex_body:
  %eslot = getelementptr inbounds ptr, ptr %exi, i64 %ei
  %spec = load ptr, ptr %eslot, align 8
  %p_sp_val = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 5
  %sp_val = load ptr, ptr %p_sp_val, align 8
  %p_sp_pi = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 8
  %sp_pi = load ptr, ptr %p_sp_pi, align 8
  %p_sp_pc = getelementptr inbounds %AstNode, ptr %spec, i32 0, i32 9
  %sp_pc = load i64, ptr %p_sp_pc, align 8
  %next_f = call ptr @eval_except_path(ptr %arena, ptr %env, ptr %cur_f, ptr %sp_pi, i64 0, i64 %sp_pc, ptr %sp_val, i32 %line)
  %ex_err = icmp eq ptr %next_f, null
  br i1 %ex_err, label %ret_null, label %ex_ok

ex_ok:
  %eni = add i64 %ei, 1
  br label %ex_loop

ex_done:
  ret ptr %cur_f

; --- Operator Call Op(a1, ..., ak) ---
k_call:
  %p_csym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %p_cargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cargs = load ptr, ptr %p_cargs, align 8
  %p_cargc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cargc = load i64, ptr %p_cargc, align 8
  ; 1. Check local operator binding (LET or higher-order param)
  %clk_p = alloca i32, align 4
  %cloc = call ptr @env_lookup_local(ptr %env, i32 %csym, ptr %clk_p)
  %clk = load i32, ptr %clk_p, align 4
  %cl_is_op = icmp eq i32 %clk, 2
  br i1 %cl_is_op, label %call_found_op, label %call_chk_mod

call_chk_mod:
  %ccmod = load ptr, ptr %env, align 8
  %cmop = call ptr @module_find_op(ptr %ccmod, i32 %csym)
  %has_cmop = icmp ne ptr %cmop, null
  br i1 %has_cmop, label %call_found_op, label %call_chk_builtin

call_found_op:
  %target_op = phi ptr [ %cloc, %k_call ], [ %cmop, %call_chk_mod ]
  %p_opsyms = getelementptr inbounds %AstNode, ptr %target_op, i32 0, i32 8
  %opsyms = load ptr, ptr %p_opsyms, align 8
  %p_opnp = getelementptr inbounds %AstNode, ptr %target_op, i32 0, i32 9
  %opnp = load i64, ptr %p_opnp, align 8
  %p_opbody = getelementptr inbounds %AstNode, ptr %target_op, i32 0, i32 5
  %opbody = load ptr, ptr %p_opbody, align 8
  %rv_op = call ptr @eval_call_op_bind(ptr %arena, ptr %env, ptr %env, ptr %opsyms, i64 %opnp, i64 0, ptr %cargs, i64 %cargc, ptr %opbody)
  ret ptr %rv_op

call_chk_builtin:
  %bi_hand = alloca i32, align 4
  %bi_res = call ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %csym, ptr %cargs, i64 %cargc, i32 %line, ptr %bi_hand)
  %was_bi = load i32, ptr %bi_hand, align 4
  %is_bi = icmp ne i32 %was_bi, 0
  br i1 %is_bi, label %ret_bi, label %call_chk_uinst

ret_bi:
  ret ptr %bi_res

call_chk_uinst:
  ; Search unnamed INSTANCEs in ccmod
  %crmod = call ptr @env_root_module(ptr %env)
  %p_cinsts = getelementptr inbounds %Module, ptr %ccmod, i32 0, i32 10
  %cinsts = load ptr, ptr %p_cinsts, align 8
  %p_cni = getelementptr inbounds %Module, ptr %ccmod, i32 0, i32 11
  %cu_ni = load i64, ptr %p_cni, align 8
  br label %cu_loop

cu_loop:
  %cui = phi i64 [ 0, %call_chk_uinst ], [ %cuni, %cu_next ]
  %cudone = icmp sge i64 %cui, %cu_ni
  br i1 %cudone, label %err_op, label %cu_body

cu_body:
  %cuslot = getelementptr inbounds ptr, ptr %cinsts, i64 %cui
  %cuinst = load ptr, ptr %cuslot, align 8
  %p_cua = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 4
  %cua = load i64, ptr %p_cua, align 8
  %cu_is_un = icmp eq i64 %cua, 0
  br i1 %cu_is_un, label %cu_mod, label %cu_next

cu_mod:
  %p_cums = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 1
  %cums = load i32, ptr %p_cums, align 4
  %cumod = call ptr @mod_find_submod(ptr %crmod, i32 %cums)
  %cum_ok = icmp ne ptr %cumod, null
  br i1 %cum_ok, label %cu_op, label %cu_next

cu_op:
  %cuop = call ptr @module_find_op(ptr %cumod, i32 %csym)
  %cuop_ok = icmp ne ptr %cuop, null
  br i1 %cuop_ok, label %cu_run, label %cu_next

cu_run:
  %p_cusub = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 8
  %cusub = load ptr, ptr %p_cusub, align 8
  %p_cusc = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 9
  %cusc = load i64, ptr %p_cusc, align 8
  %rv_cu = call ptr @eval_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr %cusub, i64 %cusc, i64 0, ptr %cumod, ptr %cuop, ptr %cargs, i64 %cargc, i32 %line)
  ret ptr %rv_cu

cu_next:
  %cuni = add i64 %cui, 1
  br label %cu_loop

err_op:
  %eop = call ptr @eval_err(ptr @.str_err_op, i32 %line)
  ret ptr %eop

; --- Module / Instance Reference: M!Op(a1, ..., ak) ---
k_mod_ref:
  %p_mrs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %mrs = load i32, ptr %p_mrs, align 4
  %p_mrop64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mrop64 = load i64, ptr %p_mrop64, align 8
  %mrop = trunc i64 %mrop64 to i32
  %p_mrargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %mrargs = load ptr, ptr %p_mrargs, align 8
  %p_mrargc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %mrargc = load i64, ptr %p_mrargc, align 8
  ; Check if standard module (e.g. FiniteSets!Cardinality)
  %is_std = call i32 @is_std_module(i32 %mrs)
  %std_b = icmp ne i32 %is_std, 0
  br i1 %std_b, label %mr_std, label %mr_find_inst

mr_std:
  %mr_hand = alloca i32, align 4
  %mr_res = call ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %mrop, ptr %mrargs, i64 %mrargc, i32 %line, ptr %mr_hand)
  ret ptr %mr_res

mr_find_inst:
  %mrmod = load ptr, ptr %env, align 8
  %mrroot = call ptr @env_root_module(ptr %env)
  %inst_n = call ptr @mod_find_instance(ptr %mrmod, i32 %mrs)
  %has_inst = icmp ne ptr %inst_n, null
  br i1 %has_inst, label %mr_use_inst, label %mr_direct_submod

mr_use_inst:
  %p_im = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 1
  %im_sym = load i32, ptr %p_im, align 4
  %tmod = call ptr @mod_find_submod(ptr %mrroot, i32 %im_sym)
  %tm_ok = icmp ne ptr %tmod, null
  br i1 %tm_ok, label %mr_inst_op, label %err_inst

mr_inst_op:
  %iop = call ptr @module_find_op(ptr %tmod, i32 %mrop)
  %iop_ok = icmp ne ptr %iop, null
  br i1 %iop_ok, label %mr_inst_run, label %err_op

mr_inst_run:
  %p_isub = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 8
  %isub = load ptr, ptr %p_isub, align 8
  %p_isc = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 9
  %isc = load i64, ptr %p_isc, align 8
  %rv_mr = call ptr @eval_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr %isub, i64 %isc, i64 0, ptr %tmod, ptr %iop, ptr %mrargs, i64 %mrargc, i32 %line)
  ret ptr %rv_mr

mr_direct_submod:
  %dmod = call ptr @mod_find_submod(ptr %mrroot, i32 %mrs)
  %dm_ok = icmp ne ptr %dmod, null
  br i1 %dm_ok, label %mr_dir_op, label %err_inst

mr_dir_op:
  %dop = call ptr @module_find_op(ptr %dmod, i32 %mrop)
  %dop_ok = icmp ne ptr %dop, null
  br i1 %dop_ok, label %mr_dir_run, label %err_op

mr_dir_run:
  %rv_dmr = call ptr @eval_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr null, i64 0, i64 0, ptr %dmod, ptr %dop, ptr %mrargs, i64 %mrargc, i32 %line)
  ret ptr %rv_dmr

err_inst:
  %ei_err = call ptr @eval_err(ptr @.str_err_inst, i32 %line)
  ret ptr %ei_err

ret_true_val:
  %rtv = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %rtv

ret_false_val:
  %rfv_b = call ptr @val_make_bool(ptr %arena, i64 0)
  ret ptr %rfv_b

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Nondeterministic Action & Initial State Evaluation Engine
; -----------------------------------------------------------------------------

; Returns state variable slot index (0..num_vars-1) if `lhs` is an assignable
; target variable in the current mode (`is_init` or primed), else -1.
define internal i32 @eval_target_var_idx(ptr %env, ptr %lhs, i32 %is_init) {
entry:
  %p_fl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %fl = load i32, ptr %p_fl, align 4
  %primed_bit = and i32 %fl, 1
  %in_primed = icmp ne i32 %primed_bit, 0
  %init_b = icmp ne i32 %is_init, 0
  %direct_ok = or i1 %init_b, %in_primed
  %k = load i32, ptr %lhs, align 4
  %is_id = icmp eq i32 %k, 4
  %do_direct = and i1 %direct_ok, %is_id
  br i1 %do_direct, label %resolve_id, label %chk_prime

resolve_id:
  %p_s1 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 1
  %s1 = load i32, ptr %p_s1, align 4
  %idx1 = call i32 @env_resolve_var_idx(ptr %env, i32 %s1)
  ret i32 %idx1

chk_prime:
  %is_pr = icmp eq i32 %k, 5
  %not_init = icmp eq i32 %is_init, 0
  %do_pr = and i1 %is_pr, %not_init
  br i1 %do_pr, label %resolve_pr, label %ret_neg1

resolve_pr:
  %p_c0 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %ck = load i32, ptr %c0, align 4
  %c_is_id = icmp eq i32 %ck, 4
  br i1 %c_is_id, label %resolve_pr_id, label %ret_neg1

resolve_pr_id:
  %p_s2 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %s2 = load i32, ptr %p_s2, align 4
  %idx2 = call i32 @env_resolve_var_idx(ptr %env, i32 %s2)
  ret i32 %idx2

ret_neg1:
  ret i32 -1
}

; Recursively assign UNCHANGED target (single var, tuple <<v1, v2>>, or 0-arg op like `vars`).
; Returns 1 on success, 0 on conflict (prune), -1 on error.
define internal i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %target, ptr %cur_partial) {
entry:
  %k = load i32, ptr %target, align 4
  %is_tup = icmp eq i32 %k, 26
  br i1 %is_tup, label %do_tuple, label %chk_id

do_tuple:
  %p_items = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 8
  %items = load ptr, ptr %p_items, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  br label %tup_loop

tup_loop:
  %i = phi i64 [ 0, %do_tuple ], [ %ni, %tup_next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_ok, label %tup_body

tup_body:
  %slot = getelementptr inbounds ptr, ptr %items, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %r = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %sub, ptr %cur_partial)
  %ok = icmp eq i32 %r, 1
  br i1 %ok, label %tup_next, label %ret_r

ret_r:
  ret i32 %r

tup_next:
  %ni = add i64 %i, 1
  br label %tup_loop

chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %ret_err

do_id:
  %p_sym = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %vidx = call i32 @env_resolve_var_idx(ptr %env, i32 %sym)
  %is_var = icmp sge i32 %vidx, 0
  br i1 %is_var, label %assign_var, label %chk_op

assign_var:
  %p_cur_st = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %cur_st = load ptr, ptr %p_cur_st, align 8
  %cur_vals = load ptr, ptr %cur_st, align 8
  %vidx64 = sext i32 %vidx to i64
  %cslot = getelementptr inbounds ptr, ptr %cur_vals, i64 %vidx64
  %cval = load ptr, ptr %cslot, align 8
  %p_vals = load ptr, ptr %cur_partial, align 8
  %pslot = getelementptr inbounds ptr, ptr %p_vals, i64 %vidx64
  %existing = load ptr, ptr %pslot, align 8
  %is_un = icmp eq ptr %existing, null
  br i1 %is_un, label %do_store, label %do_cmp

do_store:
  store ptr %cval, ptr %pslot, align 8
  ret i32 1

do_cmp:
  %eq = call i32 @val_eq(ptr %existing, ptr %cval)
  ret i32 %eq

chk_op:
  ; Maybe `vars == <<x, y>>` (0-arg operator or local op)
  %lk_p = alloca i32, align 4
  %loc = call ptr @env_lookup_local(ptr %env, i32 %sym, ptr %lk_p)
  %lk = load i32, ptr %lk_p, align 4
  %is_lop = icmp eq i32 %lk, 2
  br i1 %is_lop, label %expand_op, label %chk_mod_op

chk_mod_op:
  %mod = load ptr, ptr %env, align 8
  %mop = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has_mop = icmp ne ptr %mop, null
  br i1 %has_mop, label %expand_op, label %ret_err

expand_op:
  %op = phi ptr [ %loc, %chk_op ], [ %mop, %chk_mod_op ]
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %r2 = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %ob, ptr %cur_partial)
  ret i32 %r2

ret_ok:
  ret i32 1

ret_err:
  ret i32 -1
}

; Action-mode LET helper
define internal i32 @eval_action_let_rec(ptr %arena, ptr %env, ptr %defs, i64 %ndefs, i64 %idx, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %done = icmp sge i64 %idx, %ndefs
  br i1 %done, label %run_body, label %push_one

run_body:
  %res = call i32 @eval_action(ptr %arena, ptr %env, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %res

push_one:
  %slot = getelementptr inbounds ptr, ptr %defs, i64 %idx
  %def = load ptr, ptr %slot, align 8
  %p_sym = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %sym, ptr %def, i32 2)
  %nidx = add i64 %idx, 1
  %r = call i32 @eval_action_let_rec(ptr %arena, ptr %nenv, ptr %defs, i64 %ndefs, i64 %nidx, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r
}

; Action-mode operator call binder
define internal i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %body_env, ptr %param_syms, i64 %nparams, i64 %idx, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %done = icmp sge i64 %idx, %nparams
  br i1 %done, label %run_body, label %bind_one

run_body:
  %res = call i32 @eval_action(ptr %arena, ptr %body_env, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %res

bind_one:
  %ps_p = getelementptr inbounds i32, ptr %param_syms, i64 %idx
  %psym = load i32, ptr %ps_p, align 4
  %aslot = getelementptr inbounds ptr, ptr %arg_nodes, i64 %idx
  %anode = load ptr, ptr %aslot, align 8
  %ak = load i32, ptr %anode, align 4
  %is_lam = icmp eq i32 %ak, 42
  br i1 %is_lam, label %push_lam, label %eval_arg_a

push_lam:
  %nenv_l = alloca %Env, align 8
  call void @env_push(ptr %nenv_l, ptr %body_env, i32 %psym, ptr %anode, i32 2)
  %nidx_l = add i64 %idx, 1
  %rl = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_l, ptr %param_syms, i64 %nparams, i64 %nidx_l, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rl

eval_arg_a:
  %aval = call ptr @eval_expr(ptr %arena, ptr %call_env, ptr %anode)
  %aerr = icmp eq ptr %aval, null
  br i1 %aerr, label %ret_err, label %push_arg

push_arg:
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %body_env, i32 %psym, ptr %aval, i32 0)
  %nidx = add i64 %idx, 1
  %r = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv, ptr %param_syms, i64 %nparams, i64 %nidx, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r

ret_err:
  ret i32 -1
}

; Action-mode INSTANCE WITH substitution binder
define internal i32 @eval_action_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %cur_env, ptr %substs, i64 %nsubst, i64 %idx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %done = icmp sge i64 %idx, %nsubst
  br i1 %done, label %invoke, label %push_one

invoke:
  %menv = alloca %Env, align 8
  call void @env_push(ptr %menv, ptr %cur_env, i32 0, ptr null, i32 0)
  store ptr %target_mod, ptr %menv, align 8
  %p_psyms = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 8
  %psyms = load ptr, ptr %p_psyms, align 8
  %p_np = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %p_body = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %res = call i32 @eval_action_call_bind(ptr %arena, ptr %outer_env, ptr %menv, ptr %psyms, i64 %np, i64 0, ptr %arg_nodes, i64 %argc, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %res

push_one:
  %slot = getelementptr inbounds ptr, ptr %substs, i64 %idx
  %snode = load ptr, ptr %slot, align 8
  %p_lsym = getelementptr inbounds %AstNode, ptr %snode, i32 0, i32 1
  %lsym = load i32, ptr %p_lsym, align 4
  %p_rhs = getelementptr inbounds %AstNode, ptr %snode, i32 0, i32 5
  %rhs = load ptr, ptr %p_rhs, align 8
  %sb = alloca %SubstBinding, align 8
  store ptr %rhs, ptr %sb, align 8
  %p_oe = getelementptr inbounds %SubstBinding, ptr %sb, i32 0, i32 1
  store ptr %outer_env, ptr %p_oe, align 8
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %cur_env, i32 %lsym, ptr %sb, i32 4)
  %nidx = add i64 %idx, 1
  %r = call i32 @eval_action_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %nenv, ptr %substs, i64 %nsubst, i64 %nidx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r
}

; Action-mode conjunction chaining over an array of conjuncts
define internal i32 @eval_action_and_array(ptr %arena, ptr %env, ptr %items, i64 %count, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %work = alloca %StateList, align 8
  %next = alloca %StateList, align 8
  %wenv = alloca %Env, align 8
  call ptr @rt_memset(ptr %work, i8 0, i64 24)
  call void @state_list_push(ptr %arena, ptr %work, ptr %cur_partial)
  %init_b = icmp ne i32 %is_init, 0
  br label %conj_loop

conj_loop:
  %ci = phi i64 [ 0, %entry ], [ %cni, %conj_swap ]
  %cdone = icmp sge i64 %ci, %count
  br i1 %cdone, label %emit_all, label %conj_body

conj_body:
  %p_wlen = getelementptr inbounds %StateList, ptr %work, i32 0, i32 1
  %wlen = load i64, ptr %p_wlen, align 8
  %w_empty = icmp sle i64 %wlen, 0
  br i1 %w_empty, label %ret_ok, label %conj_run

conj_run:
  call ptr @rt_memset(ptr %next, i8 0, i64 24)
  %cslot = getelementptr inbounds ptr, ptr %items, i64 %ci
  %cnode = load ptr, ptr %cslot, align 8
  %witems = load ptr, ptr %work, align 8
  br label %st_loop

st_loop:
  %si = phi i64 [ 0, %conj_run ], [ %sni, %st_next ]
  %sdone = icmp sge i64 %si, %wlen
  br i1 %sdone, label %conj_swap, label %st_body

st_body:
  %sslot = getelementptr inbounds ptr, ptr %witems, i64 %si
  %ps = load ptr, ptr %sslot, align 8
  call ptr @rt_memcpy(ptr %wenv, ptr %env, i64 48)
  br i1 %init_b, label %st_set_init, label %st_set_next

st_set_init:
  %p_wc = getelementptr inbounds %Env, ptr %wenv, i32 0, i32 1
  store ptr %ps, ptr %p_wc, align 8
  br label %st_call

st_set_next:
  %p_wn = getelementptr inbounds %Env, ptr %wenv, i32 0, i32 2
  store ptr %ps, ptr %p_wn, align 8
  br label %st_call

st_call:
  %ar = call i32 @eval_action(ptr %arena, ptr %wenv, ptr %cnode, ptr %ps, i32 %is_init, ptr %next)
  %aerr = icmp slt i32 %ar, 0
  br i1 %aerr, label %ret_err, label %st_next

st_next:
  %sni = add i64 %si, 1
  br label %st_loop

conj_swap:
  call ptr @rt_memcpy(ptr %work, ptr %next, i64 24)
  %cni = add i64 %ci, 1
  br label %conj_loop

emit_all:
  %p_flen = getelementptr inbounds %StateList, ptr %work, i32 0, i32 1
  %flen = load i64, ptr %p_flen, align 8
  %fitems = load ptr, ptr %work, align 8
  br label %emit_loop

emit_loop:
  %ei = phi i64 [ 0, %emit_all ], [ %eni, %emit_body ]
  %edone = icmp sge i64 %ei, %flen
  br i1 %edone, label %ret_ok, label %emit_body

emit_body:
  %eslot = getelementptr inbounds ptr, ptr %fitems, i64 %ei
  %es = load ptr, ptr %eslot, align 8
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %es)
  %eni = add i64 %ei, 1
  br label %emit_loop

ret_ok:
  ret i32 0

ret_err:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; Core Nondeterministic Action / Init Evaluator:
; @eval_action(arena, env, node, cur_partial, is_init, out_list) -> i32 (0=ok, -1=err)
; -----------------------------------------------------------------------------
define internal i32 @eval_action(ptr %arena, ptr %env, ptr %node, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %kind = load i32, ptr %node, align 4
  %p_line = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 2
  %line = load i32, ptr %p_line, align 4
  switch i32 %kind, label %fallback_guard [
    i32 4,  label %act_ident
    i32 5,  label %act_prime
    i32 11, label %act_binary
    i32 12, label %act_and_list
    i32 13, label %act_or_list
    i32 14, label %act_if
    i32 15, label %act_case
    i32 17, label %act_let
    i32 18, label %act_unchanged
    i32 20, label %act_quant
    i32 40, label %act_call
    i32 41, label %act_mod_ref
  ]

; --- Conjunction List ---
act_and_list:
  %p_ali = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ali = load ptr, ptr %p_ali, align 8
  %p_alc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %alc = load i64, ptr %p_alc, align 8
  %r_al = call i32 @eval_action_and_array(ptr %arena, ptr %env, ptr %ali, i64 %alc, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_al

; --- Disjunction List ---
act_or_list:
  %p_oli = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oli = load ptr, ptr %p_oli, align 8
  %p_olc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %olc = load i64, ptr %p_olc, align 8
  %oenv = alloca %Env, align 8
  %oinit_b = icmp ne i32 %is_init, 0
  br label %orl_loop

orl_loop:
  %oi = phi i64 [ 0, %act_or_list ], [ %oni, %orl_next ]
  %odone = icmp sge i64 %oi, %olc
  br i1 %odone, label %ret_ok, label %orl_body

orl_body:
  %oslot = getelementptr inbounds ptr, ptr %oli, i64 %oi
  %onode = load ptr, ptr %oslot, align 8
  %oclone = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  call ptr @rt_memcpy(ptr %oenv, ptr %env, i64 48)
  br i1 %oinit_b, label %orl_set_i, label %orl_set_n

orl_set_i:
  %p_oc = getelementptr inbounds %Env, ptr %oenv, i32 0, i32 1
  store ptr %oclone, ptr %p_oc, align 8
  br label %orl_call

orl_set_n:
  %p_on = getelementptr inbounds %Env, ptr %oenv, i32 0, i32 2
  store ptr %oclone, ptr %p_on, align 8
  br label %orl_call

orl_call:
  %or_r = call i32 @eval_action(ptr %arena, ptr %oenv, ptr %onode, ptr %oclone, i32 %is_init, ptr %out_list)
  %or_err = icmp slt i32 %or_r, 0
  br i1 %or_err, label %ret_err, label %orl_next

orl_next:
  %oni = add i64 %oi, 1
  br label %orl_loop

; --- Binary Action Ops (/\, \/, =, \in) ---
act_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  switch i32 %bop, label %fallback_guard [
    i32 1,  label %ab_and
    i32 2,  label %ab_or
    i32 5,  label %ab_eq
    i32 18, label %ab_in
  ]

ab_and:
  %pair_and = alloca [2 x ptr], align 8
  store ptr %bc0, ptr %pair_and, align 8
  %pa1 = getelementptr inbounds [2 x ptr], ptr %pair_and, i64 0, i64 1
  store ptr %bc1, ptr %pa1, align 8
  %r_ba = call i32 @eval_action_and_array(ptr %arena, ptr %env, ptr %pair_and, i64 2, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_ba

ab_or:
  %boenv = alloca %Env, align 8
  %bo_init = icmp ne i32 %is_init, 0
  %cl1 = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  call ptr @rt_memcpy(ptr %boenv, ptr %env, i64 48)
  br i1 %bo_init, label %bo_si1, label %bo_sn1

bo_si1:
  %p_boc1 = getelementptr inbounds %Env, ptr %boenv, i32 0, i32 1
  store ptr %cl1, ptr %p_boc1, align 8
  br label %bo_c1

bo_sn1:
  %p_bon1 = getelementptr inbounds %Env, ptr %boenv, i32 0, i32 2
  store ptr %cl1, ptr %p_bon1, align 8
  br label %bo_c1

bo_c1:
  %bor1 = call i32 @eval_action(ptr %arena, ptr %boenv, ptr %bc0, ptr %cl1, i32 %is_init, ptr %out_list)
  %boe1 = icmp slt i32 %bor1, 0
  br i1 %boe1, label %ret_err, label %bo_branch2

bo_branch2:
  %cl2 = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  call ptr @rt_memcpy(ptr %boenv, ptr %env, i64 48)
  br i1 %bo_init, label %bo_si2, label %bo_sn2

bo_si2:
  %p_boc2 = getelementptr inbounds %Env, ptr %boenv, i32 0, i32 1
  store ptr %cl2, ptr %p_boc2, align 8
  br label %bo_c2

bo_sn2:
  %p_bon2 = getelementptr inbounds %Env, ptr %boenv, i32 0, i32 2
  store ptr %cl2, ptr %p_bon2, align 8
  br label %bo_c2

bo_c2:
  %bor2 = call i32 @eval_action(ptr %arena, ptr %boenv, ptr %bc1, ptr %cl2, i32 %is_init, ptr %out_list)
  ret i32 %bor2

ab_eq:
  %lv_idx = call i32 @eval_target_var_idx(ptr %env, ptr %bc0, i32 %is_init)
  %lhs_is_v = icmp sge i32 %lv_idx, 0
  br i1 %lhs_is_v, label %ab_eq_lhs, label %ab_eq_chk_rhs

ab_eq_lhs:
  %p_vals1 = load ptr, ptr %cur_partial, align 8
  %lv64 = sext i32 %lv_idx to i64
  %lslot = getelementptr inbounds ptr, ptr %p_vals1, i64 %lv64
  %lexist = load ptr, ptr %lslot, align 8
  %rval1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc1)
  %rv1_err = icmp eq ptr %rval1, null
  br i1 %rv1_err, label %ret_err, label %ab_eq_lchk

ab_eq_lchk:
  %l_un = icmp eq ptr %lexist, null
  br i1 %l_un, label %ab_eq_lstore, label %ab_eq_lcmp

ab_eq_lstore:
  store ptr %rval1, ptr %lslot, align 8
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %cur_partial)
  ret i32 0

ab_eq_lcmp:
  %leq = call i32 @val_eq(ptr %lexist, ptr %rval1)
  %lok = icmp ne i32 %leq, 0
  br i1 %lok, label %push_cur, label %ret_ok

ab_eq_chk_rhs:
  ; Also handle reversed `expr = x'` (or `expr = x` in Init) if RHS is unassigned
  %rv_idx = call i32 @eval_target_var_idx(ptr %env, ptr %bc1, i32 %is_init)
  %rhs_is_v = icmp sge i32 %rv_idx, 0
  br i1 %rhs_is_v, label %ab_eq_rhs, label %fallback_guard

ab_eq_rhs:
  %p_vals2 = load ptr, ptr %cur_partial, align 8
  %rv64 = sext i32 %rv_idx to i64
  %rslot = getelementptr inbounds ptr, ptr %p_vals2, i64 %rv64
  %rexist = load ptr, ptr %rslot, align 8
  %r_un = icmp eq ptr %rexist, null
  br i1 %r_un, label %ab_eq_reval, label %fallback_guard

ab_eq_reval:
  %lval2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0)
  %lv2_err = icmp eq ptr %lval2, null
  br i1 %lv2_err, label %ret_err, label %ab_eq_rstore

ab_eq_rstore:
  store ptr %lval2, ptr %rslot, align 8
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %cur_partial)
  ret i32 0

ab_in:
  %iv_idx = call i32 @eval_target_var_idx(ptr %env, ptr %bc0, i32 %is_init)
  %in_is_v = icmp sge i32 %iv_idx, 0
  br i1 %in_is_v, label %ab_in_var, label %fallback_guard

ab_in_var:
  %p_ivals = load ptr, ptr %cur_partial, align 8
  %iv64 = sext i32 %iv_idx to i64
  %islot = getelementptr inbounds ptr, ptr %p_ivals, i64 %iv64
  %iexist = load ptr, ptr %islot, align 8
  %i_un = icmp eq ptr %iexist, null
  br i1 %i_un, label %ab_in_enum, label %fallback_guard

ab_in_enum:
  %set_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc1)
  %sv_err = icmp eq ptr %set_v, null
  br i1 %sv_err, label %ret_err, label %ab_in_loop_init

ab_in_loop_init:
  %slen_p = alloca i64, align 8
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %set_v, ptr %slen_p)
  %slen = load i64, ptr %slen_p, align 8
  br label %ab_in_loop

ab_in_loop:
  %ini = phi i64 [ 0, %ab_in_loop_init ], [ %inni, %ab_in_body ]
  %indone = icmp sge i64 %ini, %slen
  br i1 %indone, label %ret_ok, label %ab_in_body

ab_in_body:
  %eslot = getelementptr inbounds ptr, ptr %sarr, i64 %ini
  %el = load ptr, ptr %eslot, align 8
  %icl = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  %icl_vals = load ptr, ptr %icl, align 8
  %icl_slot = getelementptr inbounds ptr, ptr %icl_vals, i64 %iv64
  store ptr %el, ptr %icl_slot, align 8
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %icl)
  %inni = add i64 %ini, 1
  br label %ab_in_loop

; --- IF / THEN / ELSE in Action Mode ---
act_if:
  %p_ifc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ifc = load ptr, ptr %p_ifc, align 8
  %ifb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %ifc)
  %iferr = icmp slt i32 %ifb, 0
  br i1 %iferr, label %ret_err, label %aif_br

aif_br:
  %ift = icmp ne i32 %ifb, 0
  br i1 %ift, label %aif_then, label %aif_else

aif_then:
  %p_th = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %th = load ptr, ptr %p_th, align 8
  %r_th = call i32 @eval_action(ptr %arena, ptr %env, ptr %th, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_th

aif_else:
  %p_el = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %aif_el = load ptr, ptr %p_el, align 8
  %r_el = call i32 @eval_action(ptr %arena, ptr %env, ptr %aif_el, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_el

; --- CASE in Action Mode ---
act_case:
  %p_carms = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %carms = load ptr, ptr %p_carms, align 8
  %p_ccnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ccnt = load i64, ptr %p_ccnt, align 8
  br label %acase_loop

acase_loop:
  %ci = phi i64 [ 0, %act_case ], [ %cni, %acase_next ]
  %cdone = icmp sge i64 %ci, %ccnt
  br i1 %cdone, label %acase_other, label %acase_body

acase_body:
  %cslot = getelementptr inbounds ptr, ptr %carms, i64 %ci
  %arm = load ptr, ptr %cslot, align 8
  %p_ag = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 5
  %ag = load ptr, ptr %p_ag, align 8
  %cb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %ag)
  %cerr = icmp slt i32 %cb, 0
  br i1 %cerr, label %ret_err, label %acase_chk

acase_chk:
  %ct = icmp ne i32 %cb, 0
  br i1 %ct, label %acase_hit, label %acase_next

acase_hit:
  %p_ae = getelementptr inbounds %AstNode, ptr %arm, i32 0, i32 6
  %ae = load ptr, ptr %p_ae, align 8
  %r_ca = call i32 @eval_action(ptr %arena, ptr %env, ptr %ae, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_ca

acase_next:
  %cni = add i64 %ci, 1
  br label %acase_loop

acase_other:
  %p_oth = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %oth = load ptr, ptr %p_oth, align 8
  %has_oth = icmp ne ptr %oth, null
  br i1 %has_oth, label %acase_eval_oth, label %ret_ok

acase_eval_oth:
  %r_oth = call i32 @eval_action(ptr %arena, ptr %env, ptr %oth, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_oth

; --- LET in Action Mode ---
act_let:
  %p_ldefs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ldefs = load ptr, ptr %p_ldefs, align 8
  %p_lcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %lcnt = load i64, ptr %p_lcnt, align 8
  %p_lbody = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lbody = load ptr, ptr %p_lbody, align 8
  %r_let = call i32 @eval_action_let_rec(ptr %arena, ptr %env, ptr %ldefs, i64 %lcnt, i64 0, ptr %lbody, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_let

; --- UNCHANGED in Action Mode ---
act_unchanged:
  %p_ut = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ut = load ptr, ptr %p_ut, align 8
  %ur = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %ut, ptr %cur_partial)
  %uerr = icmp slt i32 %ur, 0
  br i1 %uerr, label %ret_err, label %u_chk

u_chk:
  %uok = icmp ne i32 %ur, 0
  br i1 %uok, label %push_cur, label %ret_ok

; --- Existential Quantifier \E in Action Mode ---
act_quant:
  %p_qop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qop = load i32, ptr %p_qop, align 4
  %is_ex = icmp eq i32 %qop, 2
  br i1 %is_ex, label %act_exists, label %fallback_guard

act_exists:
  %p_qb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qb = load ptr, ptr %p_qb, align 8
  %p_qcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qcnt = load i64, ptr %p_qcnt, align 8
  %p_qbody = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbody = load ptr, ptr %p_qbody, align 8
  %ctx = alloca %ActionExistsCtx, align 8
  store ptr %cur_partial, ptr %ctx, align 8
  %p_c_init = getelementptr inbounds %ActionExistsCtx, ptr %ctx, i32 0, i32 1
  store i32 %is_init, ptr %p_c_init, align 4
  %p_c_ol = getelementptr inbounds %ActionExistsCtx, ptr %ctx, i32 0, i32 2
  store ptr %out_list, ptr %p_c_ol, align 8
  %aqkbuf = alloca [32 x ptr], align 8
  %aqr = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %qb, i64 0, i64 %qcnt, i64 0, i32 4, ptr %qbody, ptr %ctx, ptr %aqkbuf, i64 0)
  %aqerr = icmp slt i32 %aqr, 0
  br i1 %aqerr, label %ret_err, label %ret_ok

; --- Primed Action Expression (e.g., (TypeOK)') ---
act_prime:
  %p_pc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %pc0 = load ptr, ptr %p_pc0, align 8
  %penv = alloca %Env, align 8
  call void @env_push(ptr %penv, ptr %env, i32 0, ptr null, i32 1)
  %r_pr = call i32 @eval_action(ptr %arena, ptr %penv, ptr %pc0, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_pr

; --- 0-arg Operator Identifier in Action Mode ---
act_ident:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %ilk_p = alloca i32, align 4
  %iloc = call ptr @env_lookup_local(ptr %env, i32 %isym, ptr %ilk_p)
  %ilk = load i32, ptr %ilk_p, align 4
  %il_is_op = icmp eq i32 %ilk, 2
  br i1 %il_is_op, label %aid_run_op, label %aid_chk_mod

aid_chk_mod:
  %il_is_val = icmp ne i32 %ilk, 0
  br i1 %il_is_val, label %fallback_guard, label %aid_chk_var

aid_chk_var:
  %iv_i = call i32 @env_resolve_var_idx(ptr %env, i32 %isym)
  %is_v = icmp sge i32 %iv_i, 0
  br i1 %is_v, label %fallback_guard, label %aid_find_op

aid_find_op:
  %amod = load ptr, ptr %env, align 8
  %amop = call ptr @module_find_op(ptr %amod, i32 %isym)
  %has_amop = icmp ne ptr %amop, null
  br i1 %has_amop, label %aid_run_op, label %aid_chk_uinst

aid_run_op:
  %aop = phi ptr [ %iloc, %act_ident ], [ %amop, %aid_find_op ]
  %p_aob = getelementptr inbounds %AstNode, ptr %aop, i32 0, i32 5
  %aob = load ptr, ptr %p_aob, align 8
  %r_aop = call i32 @eval_action(ptr %arena, ptr %env, ptr %aob, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_aop

aid_chk_uinst:
  %armod = call ptr @env_root_module(ptr %env)
  %p_ainsts = getelementptr inbounds %Module, ptr %amod, i32 0, i32 10
  %ainsts = load ptr, ptr %p_ainsts, align 8
  %p_ani = getelementptr inbounds %Module, ptr %amod, i32 0, i32 11
  %ani = load i64, ptr %p_ani, align 8
  br label %au_loop

au_loop:
  %aui = phi i64 [ 0, %aid_chk_uinst ], [ %auni, %au_next ]
  %audone = icmp sge i64 %aui, %ani
  br i1 %audone, label %fallback_guard, label %au_body

au_body:
  %auslot = getelementptr inbounds ptr, ptr %ainsts, i64 %aui
  %auinst = load ptr, ptr %auslot, align 8
  %p_aua = getelementptr inbounds %AstNode, ptr %auinst, i32 0, i32 4
  %aua = load i64, ptr %p_aua, align 8
  %au_un = icmp eq i64 %aua, 0
  br i1 %au_un, label %au_mod, label %au_next

au_mod:
  %p_aums = getelementptr inbounds %AstNode, ptr %auinst, i32 0, i32 1
  %aums = load i32, ptr %p_aums, align 4
  %aumod = call ptr @mod_find_submod(ptr %armod, i32 %aums)
  %aum_ok = icmp ne ptr %aumod, null
  br i1 %aum_ok, label %au_op, label %au_next

au_op:
  %auop = call ptr @module_find_op(ptr %aumod, i32 %isym)
  %auop_ok = icmp ne ptr %auop, null
  br i1 %auop_ok, label %au_run, label %au_next

au_run:
  %p_ausub = getelementptr inbounds %AstNode, ptr %auinst, i32 0, i32 8
  %ausub = load ptr, ptr %p_ausub, align 8
  %p_ausc = getelementptr inbounds %AstNode, ptr %auinst, i32 0, i32 9
  %ausc = load i64, ptr %p_ausc, align 8
  %r_au = call i32 @eval_action_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr %ausub, i64 %ausc, i64 0, ptr %aumod, ptr %auop, ptr null, i64 0, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_au

au_next:
  %auni = add i64 %aui, 1
  br label %au_loop

; --- Parameterized Operator Call in Action Mode ---
act_call:
  %p_csym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %p_cargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %cargs = load ptr, ptr %p_cargs, align 8
  %p_cargc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cargc = load i64, ptr %p_cargc, align 8
  %aclk_p = alloca i32, align 4
  %acloc = call ptr @env_lookup_local(ptr %env, i32 %csym, ptr %aclk_p)
  %aclk = load i32, ptr %aclk_p, align 4
  %acl_op = icmp eq i32 %aclk, 2
  br i1 %acl_op, label %ac_run, label %ac_mod

ac_mod:
  %acmod = load ptr, ptr %env, align 8
  %acmop = call ptr @module_find_op(ptr %acmod, i32 %csym)
  %has_acmop = icmp ne ptr %acmop, null
  br i1 %has_acmop, label %ac_run, label %fallback_guard

ac_run:
  %acop = phi ptr [ %acloc, %act_call ], [ %acmop, %ac_mod ]
  %p_acps = getelementptr inbounds %AstNode, ptr %acop, i32 0, i32 8
  %acps = load ptr, ptr %p_acps, align 8
  %p_acnp = getelementptr inbounds %AstNode, ptr %acop, i32 0, i32 9
  %acnp = load i64, ptr %p_acnp, align 8
  %p_acob = getelementptr inbounds %AstNode, ptr %acop, i32 0, i32 5
  %acob = load ptr, ptr %p_acob, align 8
  %r_ac = call i32 @eval_action_call_bind(ptr %arena, ptr %env, ptr %env, ptr %acps, i64 %acnp, i64 0, ptr %cargs, i64 %cargc, ptr %acob, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_ac

; --- Module / Instance Action Reference: M!Action(...) ---
act_mod_ref:
  %p_mrs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %mrs = load i32, ptr %p_mrs, align 4
  %p_mrop64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mrop64 = load i64, ptr %p_mrop64, align 8
  %mrop = trunc i64 %mrop64 to i32
  %p_mrargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %mrargs = load ptr, ptr %p_mrargs, align 8
  %p_mrargc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %mrargc = load i64, ptr %p_mrargc, align 8
  %amrmod = load ptr, ptr %env, align 8
  %amrroot = call ptr @env_root_module(ptr %env)
  %ainst = call ptr @mod_find_instance(ptr %amrmod, i32 %mrs)
  %has_ainst = icmp ne ptr %ainst, null
  br i1 %has_ainst, label %amr_use_inst, label %amr_direct

amr_use_inst:
  %p_aim = getelementptr inbounds %AstNode, ptr %ainst, i32 0, i32 1
  %aim = load i32, ptr %p_aim, align 4
  %atmod = call ptr @mod_find_submod(ptr %amrroot, i32 %aim)
  %atm_ok = icmp ne ptr %atmod, null
  br i1 %atm_ok, label %amr_inst_op, label %fallback_guard

amr_inst_op:
  %aiop = call ptr @module_find_op(ptr %atmod, i32 %mrop)
  %aiop_ok = icmp ne ptr %aiop, null
  br i1 %aiop_ok, label %amr_inst_run, label %fallback_guard

amr_inst_run:
  %p_aisub = getelementptr inbounds %AstNode, ptr %ainst, i32 0, i32 8
  %aisub = load ptr, ptr %p_aisub, align 8
  %p_aisc = getelementptr inbounds %AstNode, ptr %ainst, i32 0, i32 9
  %aisc = load i64, ptr %p_aisc, align 8
  %r_amr = call i32 @eval_action_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr %aisub, i64 %aisc, i64 0, ptr %atmod, ptr %aiop, ptr %mrargs, i64 %mrargc, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_amr

amr_direct:
  %admod = call ptr @mod_find_submod(ptr %amrroot, i32 %mrs)
  %adm_ok = icmp ne ptr %admod, null
  br i1 %adm_ok, label %amr_dir_op, label %fallback_guard

amr_dir_op:
  %adop = call ptr @module_find_op(ptr %admod, i32 %mrop)
  %adop_ok = icmp ne ptr %adop, null
  br i1 %adop_ok, label %amr_dir_run, label %fallback_guard

amr_dir_run:
  %r_admr = call i32 @eval_action_inst_subst_rec(ptr %arena, ptr %env, ptr %env, ptr null, i64 0, i64 0, ptr %admod, ptr %adop, ptr %mrargs, i64 %mrargc, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_admr

; --- Fallback: Pure Boolean Guard ---
fallback_guard:
  %gb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %node)
  %gerr = icmp slt i32 %gb, 0
  br i1 %gerr, label %ret_err, label %g_chk

g_chk:
  %gt = icmp ne i32 %gb, 0
  br i1 %gt, label %push_cur, label %ret_ok

push_cur:
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %cur_partial)
  ret i32 0

ret_ok:
  ret i32 0

ret_err:
  ret i32 -1
}

; Verify all state variables are assigned, compute @state_fp, and push to out_list.
define internal i32 @eval_finalize_states(ptr %arena, ptr %raw_list, ptr %out_list, i32 %line) {
entry:
  %items = load ptr, ptr %raw_list, align 8
  %p_len = getelementptr inbounds %StateList, ptr %raw_list, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  br label %st_loop

st_loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %st_ok ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %ret_ok, label %st_body

st_body:
  %slot = getelementptr inbounds ptr, ptr %items, i64 %i
  %st = load ptr, ptr %slot, align 8
  %vals = load ptr, ptr %st, align 8
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %v_loop

v_loop:
  %j = phi i64 [ 0, %st_body ], [ %nj, %v_next ]
  %vdone = icmp sge i64 %j, %nv64
  br i1 %vdone, label %st_ok, label %v_body

v_body:
  %vslot = getelementptr inbounds ptr, ptr %vals, i64 %j
  %vv = load ptr, ptr %vslot, align 8
  %unass = icmp eq ptr %vv, null
  br i1 %unass, label %err_unass, label %v_next

v_next:
  %nj = add i64 %j, 1
  br label %v_loop

st_ok:
  %fp = call i64 @state_fp(ptr %st)
  %p_fp = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  store i64 %fp, ptr %p_fp, align 8
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %st)
  %ni = add i64 %i, 1
  br label %st_loop

err_unass:
  call ptr @eval_err(ptr @.str_err_unassgn, i32 %line)
  ret i32 75

ret_ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Exported: @eval_init(ptr %arena, ptr %mod, ptr %init_node, ptr %out_list) -> i32
; -----------------------------------------------------------------------------
define i32 @eval_init(ptr %arena, ptr %mod, ptr %init_node, ptr %out_list) {
entry:
  call void @eval_init_syms()
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %st0 = call ptr @state_new(ptr %arena, i32 %nv)
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %mod, ptr %st0, ptr null)
  %raw = alloca %StateList, align 8
  call ptr @rt_memset(ptr %raw, i8 0, i64 24)
  %ar = call i32 @eval_action(ptr %arena, ptr %env, ptr %init_node, ptr %st0, i32 1, ptr %raw)
  %aerr = icmp slt i32 %ar, 0
  br i1 %aerr, label %ret_err, label %finalize

finalize:
  %p_ln = getelementptr inbounds %AstNode, ptr %init_node, i32 0, i32 2
  %ln = load i32, ptr %p_ln, align 4
  %fr = call i32 @eval_finalize_states(ptr %arena, ptr %raw, ptr %out_list, i32 %ln)
  ret i32 %fr

ret_err:
  ret i32 10
}

; -----------------------------------------------------------------------------
; Exported: @eval_next(ptr %arena, ptr %mod, ptr %cur_state, ptr %next_node, ptr %out_list) -> i32
; -----------------------------------------------------------------------------
define i32 @eval_next(ptr %arena, ptr %mod, ptr %cur_state, ptr %next_node, ptr %out_list) {
entry:
  call void @eval_init_syms()
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %nxt0 = call ptr @state_new(ptr %arena, i32 %nv)
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %mod, ptr %cur_state, ptr %nxt0)
  %raw = alloca %StateList, align 8
  call ptr @rt_memset(ptr %raw, i8 0, i64 24)
  %ar = call i32 @eval_action(ptr %arena, ptr %env, ptr %next_node, ptr %nxt0, i32 0, ptr %raw)
  %aerr = icmp slt i32 %ar, 0
  br i1 %aerr, label %ret_err, label %finalize

finalize:
  %p_ln = getelementptr inbounds %AstNode, ptr %next_node, i32 0, i32 2
  %ln = load i32, ptr %p_ln, align 4
  %fr = call i32 @eval_finalize_states(ptr %arena, ptr %raw, ptr %out_list, i32 %ln)
  ret i32 %fr

ret_err:
  ret i32 10
}

; -----------------------------------------------------------------------------
; Exported: @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %out_init_node, ptr %out_next_node) -> i32
; Extracts Init and Next from SPECIFICATION Spec == Init /\ [][Next]_vars /\ ...
; Also handles wrappers like `TestSpec == PrintT(R) /\ Spec`.
; -----------------------------------------------------------------------------
define internal void @eval_resolve_spec_walk(ptr %mod, ptr %node, ptr %out_init, ptr %out_next) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_blk, label %chk_kind

chk_kind:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %maybe_init [
    i32 12, label %walk_and_list
    i32 11, label %walk_binary
    i32 46, label %walk_temporal
    i32 45, label %walk_stutter
    i32 4,  label %walk_ident
    i32 40, label %walk_call
  ]

walk_and_list:
  %p_ali = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ali = load ptr, ptr %p_ali, align 8
  %p_alc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %alc = load i64, ptr %p_alc, align 8
  br label %al_loop

al_loop:
  %i = phi i64 [ 0, %walk_and_list ], [ %ni, %al_body ]
  %done = icmp sge i64 %i, %alc
  br i1 %done, label %ret_blk, label %al_body

al_body:
  %slot = getelementptr inbounds ptr, ptr %ali, i64 %i
  %sub = load ptr, ptr %slot, align 8
  call void @eval_resolve_spec_walk(ptr %mod, ptr %sub, ptr %out_init, ptr %out_next)
  %ni = add i64 %i, 1
  br label %al_loop

walk_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %is_and = icmp eq i32 %bop, 1
  br i1 %is_and, label %wb_and, label %maybe_init

wb_and:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  call void @eval_resolve_spec_walk(ptr %mod, ptr %c0, ptr %out_init, ptr %out_next)
  call void @eval_resolve_spec_walk(ptr %mod, ptr %c1, ptr %out_init, ptr %out_next)
  ret void

walk_temporal:
  ; UOP_BOX = 8: check if child0 is AST_STUTTER (45)
  %p_top = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %top = load i32, ptr %p_top, align 4
  %is_box = icmp eq i32 %top, 8
  br i1 %is_box, label %wt_box, label %ret_blk

wt_box:
  %p_tc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %tc0 = load ptr, ptr %p_tc0, align 8
  %tc0_null = icmp eq ptr %tc0, null
  br i1 %tc0_null, label %ret_blk, label %wt_chk_stut

wt_chk_stut:
  %tk = load i32, ptr %tc0, align 4
  %is_st = icmp eq i32 %tk, 45
  br i1 %is_st, label %wt_set_next, label %ret_blk

wt_set_next:
  %p_na = getelementptr inbounds %AstNode, ptr %tc0, i32 0, i32 5
  %na = load ptr, ptr %p_na, align 8
  store ptr %na, ptr %out_next, align 8
  ret void

walk_stutter:
  %p_sa = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sa = load ptr, ptr %p_sa, align 8
  store ptr %sa, ptr %out_next, align 8
  ret void

walk_ident:
  ; If this ident is a 0-arg operator whose body contains a temporal/stutter, expand it;
  ; otherwise record it as Init!
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %wi_chk, label %maybe_init

wi_chk:
  %cur_nxt = load ptr, ptr %out_next, align 8
  %need_nxt = icmp eq ptr %cur_nxt, null
  br i1 %need_nxt, label %wi_probe, label %maybe_init

wi_probe:
  ; Probe into op->child0; if it sets out_next, then this ident was a Spec wrapper (like `Spec` in `TestSpec`)
  %tmp_init = alloca ptr, align 8
  %tmp_next = alloca ptr, align 8
  store ptr null, ptr %tmp_init, align 8
  store ptr null, ptr %tmp_next, align 8
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  call void @eval_resolve_spec_walk(ptr %mod, ptr %ob, ptr %tmp_init, ptr %tmp_next)
  %found_nxt = load ptr, ptr %tmp_next, align 8
  %has_fnxt = icmp ne ptr %found_nxt, null
  br i1 %has_fnxt, label %wi_adopt, label %maybe_init

wi_adopt:
  store ptr %found_nxt, ptr %out_next, align 8
  %found_ini = load ptr, ptr %tmp_init, align 8
  %has_fini = icmp ne ptr %found_ini, null
  br i1 %has_fini, label %wi_adopt_ini, label %ret_blk

wi_adopt_ini:
  store ptr %found_ini, ptr %out_init, align 8
  ret void

walk_call:
  ; Skip PrintT(...) / Assert(...) side-effect conjuncts in Spec (like `PrintT(R) /\ Spec`)
  %p_csym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %s_pt = load i32, ptr @g_sym_PrintT, align 4
  %is_pt = icmp eq i32 %csym, %s_pt
  br i1 %is_pt, label %ret_blk, label %maybe_init

maybe_init:
  %cur_ini = load ptr, ptr %out_init, align 8
  %ini_empty = icmp eq ptr %cur_ini, null
  br i1 %ini_empty, label %set_init, label %ret_blk

set_init:
  store ptr %node, ptr %out_init, align 8
  ret void

ret_blk:
  ret void
}

define i32 @eval_resolve_spec(ptr %mod, i32 %spec_sym, ptr %out_init_node, ptr %out_next_node) {
entry:
  call void @eval_init_syms()
  store ptr null, ptr %out_init_node, align 8
  store ptr null, ptr %out_next_node, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %spec_sym)
  %is_null = icmp eq ptr %op, null
  br i1 %is_null, label %err_spec, label %do_walk

do_walk:
  %p_body = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  call void @eval_resolve_spec_walk(ptr %mod, ptr %body, ptr %out_init_node, ptr %out_next_node)
  %ini = load ptr, ptr %out_init_node, align 8
  %nxt = load ptr, ptr %out_next_node, align 8
  %ok1 = icmp ne ptr %ini, null
  %ok2 = icmp ne ptr %nxt, null
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %ret_ok, label %err_spec

err_spec:
  call ptr @eval_err(ptr @.str_err_spec, i32 0)
  ret i32 150

ret_ok:
  ret i32 0
}

; -----------------------------------------------------------------------------
; Exported: @eval_bind_constants(ptr %arena, ptr %mod, ptr %cfg) -> i32
; Evaluates %Config.const_assigns and populates %Module.const_vals across %mod
; and all its sub_modules.
; -----------------------------------------------------------------------------
define internal void @eval_set_const_in_mod(ptr %arena, ptr %mod, i32 %sym, ptr %val) {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %ret_blk, label %chk_self

chk_self:
  %cidx = call i32 @module_find_const(ptr %mod, i32 %sym)
  %found = icmp sge i32 %cidx, 0
  br i1 %found, label %ensure_arr, label %do_subs

ensure_arr:
  %p_cv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 6
  %cv0 = load ptr, ptr %p_cv, align 8
  %need_alloc = icmp eq ptr %cv0, null
  br i1 %need_alloc, label %alloc_cv, label %store_cv

alloc_cv:
  %p_nc = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %nc = load i32, ptr %p_nc, align 4
  %nc64 = sext i32 %nc to i64
  %bytes = shl i64 %nc64, 3
  %cv1 = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  store ptr %cv1, ptr %p_cv, align 8
  br label %store_cv

store_cv:
  %cv = phi ptr [ %cv0, %ensure_arr ], [ %cv1, %alloc_cv ]
  %cidx64 = sext i32 %cidx to i64
  %slot = getelementptr inbounds ptr, ptr %cv, i64 %cidx64
  store ptr %val, ptr %slot, align 8
  br label %do_subs

do_subs:
  %p_subs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %subs = load ptr, ptr %p_subs, align 8
  %p_nsub = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %nsub = load i64, ptr %p_nsub, align 8
  br label %sub_loop

sub_loop:
  %i = phi i64 [ 0, %do_subs ], [ %ni, %sub_body ]
  %done = icmp sge i64 %i, %nsub
  br i1 %done, label %ret_blk, label %sub_body

sub_body:
  %ss = getelementptr inbounds ptr, ptr %subs, i64 %i
  %sub = load ptr, ptr %ss, align 8
  call void @eval_set_const_in_mod(ptr %arena, ptr %sub, i32 %sym, ptr %val)
  %ni = add i64 %i, 1
  br label %sub_loop

ret_blk:
  ret void
}

define i32 @eval_bind_constants(ptr %arena, ptr %mod, ptr %cfg) {
entry:
  call void @eval_init_syms()
  store i64 0, ptr @g_cfg_ovr_cnt, align 8
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %mod, ptr null, ptr null)
  %p_ca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_nc = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 9
  %nc = load i64, ptr %p_nc, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next_const ]
  %done = icmp sge i64 %i, %nc
  br i1 %done, label %ret_ok, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %ca, i64 %i
  %subst = load ptr, ptr %slot, align 8
  %p_csym = getelementptr inbounds %AstNode, ptr %subst, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %p_fl = getelementptr inbounds %AstNode, ptr %subst, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %p_rhs = getelementptr inbounds %AstNode, ptr %subst, i32 0, i32 5
  %rhs = load ptr, ptr %p_rhs, align 8
  ; Check if `C = Id` (non-override) where rhs is a bare AST_IDENT -> model value
  %is_ovr = and i32 %fl, 4
  %not_ovr = icmp eq i32 %is_ovr, 0
  %rk = load i32, ptr %rhs, align 4
  %r_is_id = icmp eq i32 %rk, 4
  %mk_model = and i1 %not_ovr, %r_is_id
  br i1 %mk_model, label %do_model, label %do_eval

do_model:
  %p_msym = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %msym = load i32, ptr %p_msym, align 4
  %mval = call ptr @val_make_model(ptr %arena, i32 %msym)
  br label %store_val

do_eval:
  %eval_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rhs)
  %err = icmp eq ptr %eval_v, null
  br i1 %err, label %ret_err, label %store_val

store_val:
  %val = phi ptr [ %mval, %do_model ], [ %eval_v, %do_eval ]
  call void @eval_set_const_in_mod(ptr %arena, ptr %mod, i32 %csym, ptr %val)
  %ocnt = load i64, ptr @g_cfg_ovr_cnt, align 8
  %has_room = icmp slt i64 %ocnt, 64
  br i1 %has_room, label %save_ovr, label %next_const

save_ovr:
  %osp = getelementptr inbounds [64 x i32], ptr @g_cfg_ovr_syms, i64 0, i64 %ocnt
  store i32 %csym, ptr %osp, align 4
  %ovp = getelementptr inbounds [64 x ptr], ptr @g_cfg_ovr_vals, i64 0, i64 %ocnt
  store ptr %val, ptr %ovp, align 8
  %nocnt = add i64 %ocnt, 1
  store i64 %nocnt, ptr @g_cfg_ovr_cnt, align 8
  br label %next_const

next_const:
  %ni = add i64 %i, 1
  br label %loop

ret_ok:
  ret i32 0

ret_err:
  ret i32 10
}
