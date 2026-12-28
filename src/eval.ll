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
%OperatorClosure = type { ptr, ptr }
%SubstBinding   = type { ptr, ptr }         ; { rhs_ast_node, outer_env }
%RecFuncBinding = type { ptr, ptr, i64 }    ; { op_def, %KVEntry* memo_entries, count }
%ThunkBinding   = type { ptr, ptr, ptr }    ; { op_def, cached_val, def_env }
%ArgThunk       = type { ptr, ptr, ptr }    ; { expr_node, call_env, cached_val }
%LazyFuncObj    = type { ptr, ptr, ptr, i64, ptr, i32, i32 } ; 48B: { ast, env, dom_vals, ndoms, mat_cache, is_inf, line }
%LazySetObj     = type { i32, i32, ptr, ptr, ptr, ptr, i64 } ; 48B: { subkind, flags, p0, p1, p2, p3, count }
%BcInst         = type { i32, i32, i64 }    ; 16B: { op, aux, imm }
%PtrVec         = type { ptr, i64, i64 }    ; { items (ptr[]), len, cap }
%KVVec          = type { ptr, i64, i64 }    ; { items (%KVEntry[]), len, cap }
%JsonCursor     = type { ptr, i64, i64 }    ; { data, pos, len }

; -----------------------------------------------------------------------------
; External Runtime, ABI, Parser, and Value Declarations
; -----------------------------------------------------------------------------
declare ptr  @arena_alloc(ptr, i64)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare ptr  @rt_memset(ptr, i8, i64)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_bytes(ptr, ptr, i64)
declare void @buf_free(ptr)
declare ptr  @io_read_file(ptr, ptr, ptr)
declare void @io_write_cstr(i32, ptr)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_i64(i32, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()
declare i32  @intern_str(ptr, i64)
declare ptr  @intern_get_str(i32, ptr)
declare void @sys_exit(i32) noreturn
declare i64  @sys_read(i32, ptr, i64)

declare ptr  @lex_tla(ptr, ptr, i64, ptr)
declare ptr  @parse_module(ptr, ptr, i64)
declare i64  @checker_get_stat(i32)
declare i32  @checker_is_simulate()
declare i32  @checker_get_mode()
declare ptr  @main_get_spec_dir()

declare ptr  @ast_new(ptr, i32, i32, i32)
declare ptr  @state_new(ptr, i32)
declare ptr  @state_clone(ptr, ptr)
declare void @state_list_push(ptr, ptr, ptr)

declare ptr  @module_find_op(ptr, i32)
declare i32  @module_find_var(ptr, i32)
declare i32  @module_find_const(ptr, i32)

declare ptr  @val_make_bool(ptr, i64)
declare ptr  @val_make_int(ptr, i64)
declare ptr  @sys_get_envp()
declare i64  @rt_strlen(ptr)
declare ptr  @val_make_str(ptr, i32)
declare ptr  @val_make_model(ptr, i32)
declare ptr  @val_make_interval(ptr, i64, i64)
declare ptr  @val_make_infinite_interval(ptr, i64, i64)
declare ptr  @val_make_set(ptr, ptr, i64)
declare ptr  @val_make_set_unnorm(ptr, ptr, i64)
declare ptr  @val_make_set_presorted(ptr, ptr, i64)
declare ptr  @val_make_seq(ptr, ptr, i64)
declare ptr  @val_as_seq(ptr, ptr)
declare ptr  @val_make_record(ptr, ptr, i64)
declare ptr  @val_make_func(ptr, ptr, i64)
declare ptr  @val_make_lazy_func(ptr, ptr, ptr, ptr, i64, i32, i32)
declare ptr  @val_make_lazy_set(ptr, i32, ptr, ptr, ptr, ptr, i64)

declare i64  @val_set_card(ptr)
declare i32  @val_set_contains(ptr, ptr)
declare ptr  @val_set_to_array(ptr, ptr, ptr)
declare ptr  @val_set_insert_one(ptr, ptr, ptr)
declare ptr  @val_record_get_sym(ptr, i32)
declare ptr  @val_func_apply(ptr, ptr)
declare ptr  @val_func_except(ptr, ptr, ptr, ptr)
declare ptr  @val_func_domain(ptr, ptr)
declare i32  @val_cmp(ptr, ptr)
declare i32  @val_eq(ptr, ptr)
declare i32  @val_take_cmp_err()
declare void @val_clear_cmp_err()
declare i64  @val_hash(ptr)
declare i64  @state_fp(ptr)
declare void @val_print(ptr)
declare i64  @main_get_max_set_size()
declare {i64, i1} @llvm.smul.with.overflow.i64(i64, i64)

; -----------------------------------------------------------------------------
; Diagnostic & Built-in Symbol String Constants
; -----------------------------------------------------------------------------
@.str_err_pfx      = private unnamed_addr constant [8 x i8]  c"Error: \00"
@.str_err_line     = private unnamed_addr constant [8 x i8]  c" (line \00"
@.str_err_rparen   = private unnamed_addr constant [3 x i8]  c")\0A\00"
@.str_err_except_type = private unnamed_addr constant [33 x i8] c"EXCEPT applied to a non-function\00"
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
@.str_err_cmp      = private unnamed_addr constant [41 x i8] c"Attempted to compare incomparable values\00"
@.str_err_maxset   = private unnamed_addr constant [58 x i8] c"Attempted to enumerate a set of size exceeding maxSetSize\00"
@.str_err_emptyseq = private unnamed_addr constant [25 x i8] c"Head/Tail on empty seq\00\00\00"
@.str_err_spec     = private unnamed_addr constant [32 x i8] c"Cannot resolve SPECIFICATION\00\00\00\00"
@.str_err_at       = private unnamed_addr constant [24 x i8] c"@ used outside EXCEPT\00\00\00"
@.str_err_ast      = private unnamed_addr constant [21 x i8] c"Unsupported AST node\00"
@.str_err_op       = private unnamed_addr constant [20 x i8] c"Undefined operator\00\00"
@.str_err_inst     = private unnamed_addr constant [28 x i8] c"Undefined module/instance\00\00\00"
@.str_err_0pow0    = private unnamed_addr constant [18 x i8] c"0^0 is undefined.\00"
@.str_err_negpow   = private unnamed_addr constant [52 x i8] c"The second argument of ^ should be a natural number\00"
@.str_err_pow_ovf  = private unnamed_addr constant [26 x i8] c"Overflow when computing ^\00"
@.str_err_int_ovf  = private unnamed_addr constant [28 x i8] c"Integer arithmetic overflow\00"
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
@.s_Front          = private unnamed_addr constant [5 x i8]  c"Front"
@.s_Last           = private unnamed_addr constant [4 x i8]  c"Last"
@.s_Reverse        = private unnamed_addr constant [7 x i8]  c"Reverse"
@.s_ToSet          = private unnamed_addr constant [5 x i8]  c"ToSet"
@.s_Sum            = private unnamed_addr constant [3 x i8]  c"Sum"
@.s_Ksubsets       = private unnamed_addr constant [8 x i8]  c"Ksubsets"
@.s_Range          = private unnamed_addr constant [5 x i8]  c"Range"
@.s_level          = private unnamed_addr constant [5 x i8]  c"level"
@.s_distinct       = private unnamed_addr constant [8 x i8]  c"distinct"
@.s_generated      = private unnamed_addr constant [9 x i8]  c"generated"
@.s_diameter       = private unnamed_addr constant [8 x i8]  c"diameter"
@.s_stats          = private unnamed_addr constant [5 x i8]  c"stats"
@.s_queue          = private unnamed_addr constant [5 x i8]  c"queue"
@.s_Any            = private unnamed_addr constant [3 x i8]  c"Any"
@.s_node           = private unnamed_addr constant [4 x i8]  c"node"
@.s_edge           = private unnamed_addr constant [4 x i8]  c"edge"
@.s_RandomSubset   = private unnamed_addr constant [12 x i8] c"RandomSubset"
@.s_RandomSetOfSubsets = private unnamed_addr constant [18 x i8] c"RandomSetOfSubsets"
@.s_BagAdd         = private unnamed_addr constant [6 x i8]  c"BagAdd"
@.s_BagRemove      = private unnamed_addr constant [9 x i8]  c"BagRemove"
@.s_Snoc           = private unnamed_addr constant [4 x i8]  c"Snoc"
@.s_Cons           = private unnamed_addr constant [4 x i8]  c"Cons"
@.s_FoldSet        = private unnamed_addr constant [7 x i8]  c"FoldSet"
@.s_Quantify       = private unnamed_addr constant [8 x i8]  c"Quantify"
@.s_Max            = private unnamed_addr constant [3 x i8]  c"Max"
@.s_Min            = private unnamed_addr constant [3 x i8]  c"Min"
@.s_Restrict       = private unnamed_addr constant [8 x i8]  c"Restrict"
@.s_Inverse        = private unnamed_addr constant [7 x i8]  c"Inverse"
@.s_IsDirectedGraph = private unnamed_addr constant [15 x i8] c"IsDirectedGraph"
@.s_SuccessorsOf   = private unnamed_addr constant [12 x i8] c"SuccessorsOf"
@.s_IsReflexive    = private unnamed_addr constant [11 x i8] c"IsReflexive"
@.s_IsSymmetric    = private unnamed_addr constant [11 x i8] c"IsSymmetric"
@.s_IsTransitive   = private unnamed_addr constant [12 x i8] c"IsTransitive"
@.s_repl_pfx       = private unnamed_addr constant [29 x i8] c"---- MODULE _REPL ----\0A_R == "
@.s_repl_sfx       = private unnamed_addr constant [6 x i8]  c"\0A====\0A"
@.s_repl_exit      = private unnamed_addr constant [4 x i8]  c"exit"
@.s_repl_quit      = private unnamed_addr constant [4 x i8]  c"quit"
@.s_repl_r         = private unnamed_addr constant [2 x i8]  c"_R"
@.str_err_rec      = private unnamed_addr constant [28 x i8] c"Max recursion depth reached\00"

; Wave-3 Trace-Validation & Community Module symbol strings
@.s_BitwiseAnd        = private unnamed_addr constant [10 x i8] c"BitwiseAnd"
@.s_BitwiseOr         = private unnamed_addr constant [9 x i8]  c"BitwiseOr"
@.s_BitwiseXor        = private unnamed_addr constant [10 x i8] c"BitwiseXor"
@.s_ShiftLeft         = private unnamed_addr constant [9 x i8]  c"ShiftLeft"
@.s_ShiftRight        = private unnamed_addr constant [10 x i8] c"ShiftRight"
@.s_amp               = private unnamed_addr constant [1 x i8]  c"&"
@.s_pipe              = private unnamed_addr constant [1 x i8]  c"|"
@.s_caret2            = private unnamed_addr constant [2 x i8]  c"^^"
@.s_JsonSerialize     = private unnamed_addr constant [13 x i8] c"JsonSerialize"
@.s_JsonDeserialize   = private unnamed_addr constant [15 x i8] c"JsonDeserialize"
@.s_ndJsonDeserialize = private unnamed_addr constant [17 x i8] c"ndJsonDeserialize"
@.s_CSVRead           = private unnamed_addr constant [7 x i8]  c"CSVRead"
@.s_TLCDefer          = private unnamed_addr constant [8 x i8]  c"TLCDefer"
@.s_AssertError       = private unnamed_addr constant [11 x i8] c"AssertError"
@.s_PickSuccessor     = private unnamed_addr constant [13 x i8] c"PickSuccessor"
@.s_Trace             = private unnamed_addr constant [5 x i8]  c"Trace"
@.s_IOEnv             = private unnamed_addr constant [5 x i8]  c"IOEnv"
@.s_Real              = private unnamed_addr constant [4 x i8]  c"Real"
@.s_Bitwise           = private unnamed_addr constant [7 x i8]  c"Bitwise"
@.s_Json              = private unnamed_addr constant [4 x i8]  c"Json"
@.s_CSV               = private unnamed_addr constant [3 x i8]  c"CSV"
@.s_TLCExt            = private unnamed_addr constant [6 x i8]  c"TLCExt"
@.s_IOUtils           = private unnamed_addr constant [7 x i8]  c"IOUtils"
@.s_Reals             = private unnamed_addr constant [5 x i8]  c"Reals"
@.s_json_true         = private unnamed_addr constant [4 x i8]  c"true"
@.s_json_false        = private unnamed_addr constant [5 x i8]  c"false"
@.s_json_null         = private unnamed_addr constant [4 x i8]  c"null"
@.s_json_esc_q        = private unnamed_addr constant [2 x i8]  c"\5C\22"
@.s_json_esc_bs       = private unnamed_addr constant [2 x i8]  c"\5C\5C"
@.s_json_esc_n        = private unnamed_addr constant [2 x i8]  c"\5Cn"
@.s_json_esc_r        = private unnamed_addr constant [2 x i8]  c"\5Cr"
@.s_json_esc_t        = private unnamed_addr constant [2 x i8]  c"\5Ct"
@.s_bag_plus          = private unnamed_addr constant [3 x i8]  c"(+)"
@.s_bag_minus         = private unnamed_addr constant [3 x i8]  c"(-)"
; Final-wave CommunityModules symbol strings
@.s_SVG               = private unnamed_addr constant [3 x i8]  c"SVG"
@.s_Statistics        = private unnamed_addr constant [10 x i8] c"Statistics"
@.s_VectorClocks      = private unnamed_addr constant [12 x i8] c"VectorClocks"
@.s_DyadicRationals   = private unnamed_addr constant [15 x i8] c"DyadicRationals"
@.s_SVGElem           = private unnamed_addr constant [7 x i8]  c"SVGElem"
@.s_SVGElemToString   = private unnamed_addr constant [15 x i8] c"SVGElemToString"
@.s_Rect              = private unnamed_addr constant [4 x i8]  c"Rect"
@.s_Circle            = private unnamed_addr constant [6 x i8]  c"Circle"
@.s_Line              = private unnamed_addr constant [4 x i8]  c"Line"
@.s_Text              = private unnamed_addr constant [4 x i8]  c"Text"
@.s_Group             = private unnamed_addr constant [5 x i8]  c"Group"
@.s_Mean              = private unnamed_addr constant [4 x i8]  c"Mean"
@.s_Variance          = private unnamed_addr constant [8 x i8]  c"Variance"
@.s_IsHappensBefore   = private unnamed_addr constant [15 x i8] c"IsHappensBefore"
@.s_ClockUpdate       = private unnamed_addr constant [11 x i8] c"ClockUpdate"
@.s_Zero              = private unnamed_addr constant [4 x i8]  c"Zero"
@.s_One               = private unnamed_addr constant [3 x i8]  c"One"
@.s_Add               = private unnamed_addr constant [3 x i8]  c"Add"
@.s_Half              = private unnamed_addr constant [4 x i8]  c"Half"
@.s_IsDyadicRational  = private unnamed_addr constant [16 x i8] c"IsDyadicRational"
@.s_f_name            = private unnamed_addr constant [4 x i8]  c"name"
@.s_f_attrs           = private unnamed_addr constant [5 x i8]  c"attrs"
@.s_f_children        = private unnamed_addr constant [8 x i8]  c"children"
@.s_f_innerText       = private unnamed_addr constant [9 x i8]  c"innerText"
@.s_f_rect            = private unnamed_addr constant [4 x i8]  c"rect"
@.s_f_circle          = private unnamed_addr constant [6 x i8]  c"circle"
@.s_f_line            = private unnamed_addr constant [4 x i8]  c"line"
@.s_f_text            = private unnamed_addr constant [4 x i8]  c"text"
@.s_f_g               = private unnamed_addr constant [1 x i8]  c"g"
@.s_f_x               = private unnamed_addr constant [1 x i8]  c"x"
@.s_f_y               = private unnamed_addr constant [1 x i8]  c"y"
@.s_f_width           = private unnamed_addr constant [5 x i8]  c"width"
@.s_f_height          = private unnamed_addr constant [6 x i8]  c"height"
@.s_f_cx              = private unnamed_addr constant [2 x i8]  c"cx"
@.s_f_cy              = private unnamed_addr constant [2 x i8]  c"cy"
@.s_f_r               = private unnamed_addr constant [1 x i8]  c"r"
@.s_f_x1              = private unnamed_addr constant [2 x i8]  c"x1"
@.s_f_y1              = private unnamed_addr constant [2 x i8]  c"y1"
@.s_f_x2              = private unnamed_addr constant [2 x i8]  c"x2"
@.s_f_y2              = private unnamed_addr constant [2 x i8]  c"y2"
@.s_f_num             = private unnamed_addr constant [3 x i8]  c"num"
@.s_f_den             = private unnamed_addr constant [3 x i8]  c"den"
@.s_empty_str         = private unnamed_addr constant [1 x i8]  c"\00"
@.s_FoldFunction      = private unnamed_addr constant [12 x i8] c"FoldFunction"
@.s_FoldFunctionOnSet = private unnamed_addr constant [17 x i8] c"FoldFunctionOnSet"
@.s_ReduceSet         = private unnamed_addr constant [9 x i8]  c"ReduceSet"
@.s_RemoveAt          = private unnamed_addr constant [8 x i8]  c"RemoveAt"
@.s_LongestCommonPrefix = private unnamed_addr constant [19 x i8] c"LongestCommonPrefix"
@.s_CSVWrite          = private unnamed_addr constant [8 x i8]  c"CSVWrite"
@.s_CSVRecords        = private unnamed_addr constant [10 x i8] c"CSVRecords"
@.s_IOExec            = private unnamed_addr constant [6 x i8]  c"IOExec"
@.s_IOEnvExec         = private unnamed_addr constant [9 x i8]  c"IOEnvExec"
@.s_f_config          = private unnamed_addr constant [6 x i8]  c"config"
@.s_f_mode            = private unnamed_addr constant [4 x i8]  c"mode"
@.s_f_bfs             = private unnamed_addr constant [3 x i8]  c"bfs"
@.s_f_simulate        = private unnamed_addr constant [8 x i8]  c"simulate"
@.s_f_generate        = private unnamed_addr constant [8 x i8]  c"generate"
@.s_f_install         = private unnamed_addr constant [7 x i8]  c"install"
@.s_f_irontla         = private unnamed_addr constant [7 x i8]  c"irontla"
@.s_f_exitValue       = private unnamed_addr constant [9 x i8]  c"exitValue"
@.s_f_stdout          = private unnamed_addr constant [6 x i8]  c"stdout"
@.s_f_stderr          = private unnamed_addr constant [6 x i8]  c"stderr"
@.s_f_traces          = private unnamed_addr constant [6 x i8]  c"traces"
@.s_cdot_prop         = private unnamed_addr constant [26 x i8] c"-Dtlc2.tool.impl.Tool.cdot"
@.s_true_lc           = private unnamed_addr constant [4 x i8]  c"true"
@.s_BoundedSeq        = private unnamed_addr constant [10 x i8] c"BoundedSeq"
@.s_SetToDistSeqs     = private unnamed_addr constant [13 x i8] c"SetToDistSeqs"
@.s_SetToSeqs         = private unnamed_addr constant [9 x i8]  c"SetToSeqs"
@.s_atoi              = private unnamed_addr constant [4 x i8]  c"atoi"
@.s_IsPrefix          = private unnamed_addr constant [8 x i8]  c"IsPrefix"
@.s_IsStrictPrefix    = private unnamed_addr constant [14 x i8] c"IsStrictPrefix"
@.s_cdot              = private unnamed_addr constant [5 x i8]  c"\5Ccdot"
@.s_IsInjective       = private unnamed_addr constant [11 x i8] c"IsInjective"
@.s_AntiFunction      = private unnamed_addr constant [12 x i8] c"AntiFunction"
@.s_IsStronglyConn    = private unnamed_addr constant [19 x i8] c"IsStronglyConnected"
@.s_Transpose         = private unnamed_addr constant [9 x i8]  c"Transpose"
@.s_IsTreeWithRoot    = private unnamed_addr constant [14 x i8] c"IsTreeWithRoot"
@.s_FunAsSeq          = private unnamed_addr constant [8 x i8]  c"FunAsSeq"
@.s_Gen               = private unnamed_addr constant [3 x i8]  c"Gen"
@.s_Skolem            = private unnamed_addr constant [6 x i8]  c"Skolem"
@.s_Expand            = private unnamed_addr constant [6 x i8]  c"Expand"
@.s_ConstCardinality  = private unnamed_addr constant [16 x i8] c"ConstCardinality"
@.s_Guess             = private unnamed_addr constant [5 x i8]  c"Guess"
@.s_ApaFoldSet        = private unnamed_addr constant [10 x i8] c"ApaFoldSet"
@.s_ApaFoldSeqLeft    = private unnamed_addr constant [14 x i8] c"ApaFoldSeqLeft"
@.s_MkSeq             = private unnamed_addr constant [5 x i8]  c"MkSeq"
@.s_SetAsFun          = private unnamed_addr constant [8 x i8]  c"SetAsFun"
@.s_f_node            = private unnamed_addr constant [4 x i8]  c"node"
@.s_f_edge            = private unnamed_addr constant [4 x i8]  c"edge"
@.s_CausalOrder       = private unnamed_addr constant [11 x i8] c"CausalOrder"
@.s_f_depth           = private unnamed_addr constant [5 x i8]  c"depth"
@.s_f_deadlock        = private unnamed_addr constant [8 x i8]  c"deadlock"
@.s_f_revision        = private unnamed_addr constant [8 x i8]  c"revision"
@.s_f_timestamp       = private unnamed_addr constant [9 x i8]  c"timestamp"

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
@g_sym_Front       = internal global i32 0
@g_sym_Last        = internal global i32 0
@g_sym_Reverse     = internal global i32 0
@g_sym_ToSet       = internal global i32 0
@g_sym_Sum         = internal global i32 0
@g_sym_Ksubsets    = internal global i32 0
@g_sym_Range       = internal global i32 0
@g_sym_level       = internal global i32 0
@g_sym_distinct    = internal global i32 0
@g_sym_generated   = internal global i32 0
@g_sym_diameter    = internal global i32 0
@g_sym_stats       = internal global i32 0
@g_sym_queue       = internal global i32 0
@g_sym_Any         = internal global i32 0
@g_sym_node        = internal global i32 0
@g_sym_edge        = internal global i32 0
@g_sym_RandomSubset = internal global i32 0
@g_sym_RandomSetOfSubsets = internal global i32 0
@g_sym_BagAdd      = internal global i32 0
@g_sym_BagRemove   = internal global i32 0
@g_sym_Snoc        = internal global i32 0
@g_sym_Cons        = internal global i32 0
@g_sym_FoldSet     = internal global i32 0
@g_sym_Quantify    = internal global i32 0
@g_sym_Max         = internal global i32 0
@g_sym_Min         = internal global i32 0
@g_sym_Restrict    = internal global i32 0
@g_sym_Inverse     = internal global i32 0
@g_sym_IsDirectedGraph = internal global i32 0
@g_sym_SuccessorsOf = internal global i32 0
@g_sym_IsReflexive = internal global i32 0
@g_sym_IsSymmetric = internal global i32 0
@g_sym_IsTransitive = internal global i32 0
@g_sym_BitwiseAnd        = internal global i32 0
@g_sym_BitwiseOr         = internal global i32 0
@g_sym_BitwiseXor        = internal global i32 0
@g_sym_ShiftLeft         = internal global i32 0
@g_sym_ShiftRight        = internal global i32 0
@g_sym_amp               = internal global i32 0
@g_sym_pipe              = internal global i32 0
@g_sym_caret2            = internal global i32 0
@g_sym_JsonSerialize     = internal global i32 0
@g_sym_JsonDeserialize   = internal global i32 0
@g_sym_ndJsonDeserialize = internal global i32 0
@g_sym_CSVRead           = internal global i32 0
@g_sym_TLCDefer          = internal global i32 0
@g_sym_AssertError       = internal global i32 0
@g_sym_PickSuccessor     = internal global i32 0
@g_sym_Trace             = internal global i32 0
@g_sym_IOEnv             = internal global i32 0
@g_sym_Real              = internal global i32 0
@g_sym_Bitwise           = internal global i32 0
@g_sym_Json              = internal global i32 0
@g_sym_CSV               = internal global i32 0
@g_sym_TLCExt            = internal global i32 0
@g_sym_IOUtils           = internal global i32 0
@g_sym_Reals             = internal global i32 0
@g_sym_json_null         = internal global i32 0
@g_sym_bag_plus          = internal global i32 0
@g_sym_bag_minus         = internal global i32 0
@g_sym_SVG               = internal global i32 0
@g_sym_Statistics        = internal global i32 0
@g_sym_VectorClocks      = internal global i32 0
@g_sym_DyadicRationals   = internal global i32 0
@g_sym_SVGElem           = internal global i32 0
@g_sym_SVGElemToString   = internal global i32 0
@g_sym_Rect              = internal global i32 0
@g_sym_Circle            = internal global i32 0
@g_sym_Line              = internal global i32 0
@g_sym_Text              = internal global i32 0
@g_sym_Group             = internal global i32 0
@g_sym_Mean              = internal global i32 0
@g_sym_Variance          = internal global i32 0
@g_sym_IsHappensBefore   = internal global i32 0
@g_sym_ClockUpdate       = internal global i32 0
@g_sym_Zero              = internal global i32 0
@g_sym_One               = internal global i32 0
@g_sym_Add               = internal global i32 0
@g_sym_Half              = internal global i32 0
@g_sym_IsDyadicRational  = internal global i32 0
@g_sym_f_name            = internal global i32 0
@g_sym_f_attrs           = internal global i32 0
@g_sym_f_children        = internal global i32 0
@g_sym_f_innerText       = internal global i32 0
@g_sym_f_rect            = internal global i32 0
@g_sym_f_circle          = internal global i32 0
@g_sym_f_line            = internal global i32 0
@g_sym_f_text            = internal global i32 0
@g_sym_f_g               = internal global i32 0
@g_sym_f_x               = internal global i32 0
@g_sym_f_y               = internal global i32 0
@g_sym_f_width           = internal global i32 0
@g_sym_f_height          = internal global i32 0
@g_sym_f_cx              = internal global i32 0
@g_sym_f_cy              = internal global i32 0
@g_sym_f_r               = internal global i32 0
@g_sym_f_x1              = internal global i32 0
@g_sym_f_y1              = internal global i32 0
@g_sym_f_x2              = internal global i32 0
@g_sym_f_y2              = internal global i32 0
@g_sym_f_num             = internal global i32 0
@g_sym_f_den             = internal global i32 0
@g_sym_empty_str         = internal global i32 0
@g_sym_FoldFunction      = internal global i32 0
@g_sym_FoldFunctionOnSet = internal global i32 0
@g_sym_ReduceSet         = internal global i32 0
@g_sym_RemoveAt          = internal global i32 0
@g_sym_LongestCommonPrefix = internal global i32 0
@g_sym_CSVWrite          = internal global i32 0
@g_sym_CSVRecords        = internal global i32 0
@g_sym_IOExec            = internal global i32 0
@g_sym_IOEnvExec         = internal global i32 0
@g_sym_f_config          = internal global i32 0
@g_sym_f_mode            = internal global i32 0
@g_sym_f_bfs             = internal global i32 0
@g_sym_f_simulate        = internal global i32 0
@g_sym_f_generate        = internal global i32 0
@g_sym_f_install         = internal global i32 0
@g_sym_f_irontla         = internal global i32 0
@g_sym_f_exitValue       = internal global i32 0
@g_sym_f_stdout          = internal global i32 0
@g_sym_f_stderr          = internal global i32 0
@g_sym_f_traces          = internal global i32 0
@g_sym_cdot_prop         = internal global i32 0
@g_sym_true_lc           = internal global i32 0
@g_sym_BoundedSeq        = internal global i32 0
@g_sym_SetToDistSeqs     = internal global i32 0
@g_sym_SetToSeqs         = internal global i32 0
@g_sym_atoi              = internal global i32 0
@g_sym_IsPrefix          = internal global i32 0
@g_sym_IsStrictPrefix    = internal global i32 0
@g_sym_cdot              = internal global i32 0
@g_sym_IsInjective       = internal global i32 0
@g_sym_AntiFunction      = internal global i32 0
@g_sym_IsStronglyConn    = internal global i32 0
@g_sym_Transpose         = internal global i32 0
@g_sym_IsTreeWithRoot    = internal global i32 0
@g_sym_FunAsSeq          = internal global i32 0
@g_sym_Gen               = internal global i32 0
@g_sym_Skolem            = internal global i32 0
@g_sym_Expand            = internal global i32 0
@g_sym_ConstCardinality  = internal global i32 0
@g_sym_Guess             = internal global i32 0
@g_sym_ApaFoldSet        = internal global i32 0
@g_sym_ApaFoldSeqLeft    = internal global i32 0
@g_sym_MkSeq             = internal global i32 0
@g_sym_SetAsFun          = internal global i32 0
@g_sym_f_node            = internal global i32 0
@g_sym_f_edge            = internal global i32 0
@g_sym_CausalOrder       = internal global i32 0
@g_sym_f_depth           = internal global i32 0
@g_sym_f_deadlock        = internal global i32 0
@g_sym_f_revision        = internal global i32 0
@g_sym_f_timestamp       = internal global i32 0
@g_suppress_err          = internal global i32 0
@g_in_arena_reclaim     = internal global i32 0
@g_allow_unassigned     = internal global i32 0

define i32 @eval_set_allow_unassigned(i32 %v) {
entry:
  %old = load i32, ptr @g_allow_unassigned, align 4
  store i32 %v, ptr @g_allow_unassigned, align 4
  ret i32 %old
}

; PRNG state (xorshift64*) and recursion depth guard
@g_rng_state       = internal global i64 88172645463325252
@g_call_depth      = internal global i32 0

define void @eval_set_seed(i64 %seed) {
entry:
  %is_z = icmp eq i64 %seed, 0
  %s = select i1 %is_z, i64 88172645463325252, i64 %seed
  store i64 %s, ptr @g_rng_state, align 8
  ret void
}

; TLCGet/TLCSet register array (64 slots)
@g_tlc_regs        = internal global [64 x ptr] zeroinitializer

; .cfg CONSTANT override table (supports overriding operator defs like NoNode == ...)
@g_cfg_ovr_syms    = internal global [64 x i32] zeroinitializer
@g_cfg_ovr_vals    = internal global [64 x ptr] zeroinitializer
@g_cfg_ovr_cnt     = internal global i64 0
@g_op_ovr_syms     = internal global [64 x i32] zeroinitializer
@g_op_ovr_defs     = internal global [64 x ptr] zeroinitializer
@g_op_ovr_cnt      = internal global i64 0

; Persistent perm_arena pointer (saved in @eval_bind_constants) & pure 0-arg op cache
@g_perm_arena       = internal global ptr null
@g_pure_cache_ops   = internal global [256 x ptr] zeroinitializer
@g_pure_cache_mods  = internal global [256 x ptr] zeroinitializer
@g_pure_cache_vals  = internal global [256 x ptr] zeroinitializer
@g_pure_cache_state = internal global [256 x i8]  zeroinitializer ; 1=pure const, 2=state-cacheable, 3=impure
@g_pure_cache_cnt   = internal global i64 0

; Per-state 0-arg operator cache (cleared on cur_state change or @eval_clear_state_cache)
@g_st_cache_state   = internal global ptr null
@g_st_cache_ops     = internal global [64 x ptr] zeroinitializer
@g_st_cache_vals    = internal global [64 x ptr] zeroinitializer
@g_st_cache_cnt     = internal global i64 0

; Flat sym_id-indexed local variable register file (private per forked process)
@g_loc_vals         = internal global [1024 x ptr] zeroinitializer

; Bytecode side-table: %AstNode* -> %BcInst* (1024-slot open-addressed table)
@g_bc_keys          = internal global [1024 x ptr] zeroinitializer
@g_bc_chunks        = internal global [1024 x ptr] zeroinitializer

; Zero-copy streaming @eval_next_cb state (private per forked worker process)
@g_stream_cb        = internal global ptr null
@g_stream_ctx       = internal global ptr null
@g_stream_count     = internal global i64 0
@g_stream_stop      = internal global i32 0
@g_stream_err       = internal global i32 0
@g_ec_mod           = internal global ptr null, align 8
@g_ec_cnt           = internal global i64 0, align 8
@g_ec_nodes         = internal global [16 x ptr] zeroinitializer, align 8
@g_ec_masks         = internal global [16 x i64] zeroinitializer, align 8
declare i64 @llvm.cttz.i64(i64, i1)

define internal ptr @loc_swap(i32 %sym, ptr %new_val) alwaysinline {
entry:
  %ok1 = icmp sgt i32 %sym, 0
  %ok2 = icmp slt i32 %sym, 1024
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %do_swap, label %ret_null

do_swap:
  %idx = zext i32 %sym to i64
  %slot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %idx
  %old = load ptr, ptr %slot, align 8
  store ptr %new_val, ptr %slot, align 8
  ret ptr %old

ret_null:
  ret ptr null
}

define internal void @loc_restore(i32 %sym, ptr %old_val) alwaysinline {
entry:
  %ok1 = icmp sgt i32 %sym, 0
  %ok2 = icmp slt i32 %sym, 1024
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %do_st, label %ret_blk

do_st:
  %idx = zext i32 %sym to i64
  %slot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %idx
  store ptr %old_val, ptr %slot, align 8
  br label %ret_blk

ret_blk:
  ret void
}

define void @eval_clear_state_cache() {
entry:
  store ptr null, ptr @g_st_cache_state, align 8
  store i64 0, ptr @g_st_cache_cnt, align 8
  ret void
}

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

define internal ptr @eval_lookup_op_ovr(i32 %sym_id) {
entry:
  %cnt = load i64, ptr @g_op_ovr_cnt, align 8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %not_found, label %body
body:
  %sp = getelementptr inbounds [64 x i32], ptr @g_op_ovr_syms, i64 0, i64 %i
  %s = load i32, ptr %sp, align 4
  %eq = icmp eq i32 %s, %sym_id
  br i1 %eq, label %hit, label %next
hit:
  %dp = getelementptr inbounds [64 x ptr], ptr @g_op_ovr_defs, i64 0, i64 %i
  %d = load ptr, ptr %dp, align 8
  ret ptr %d
next:
  %ni = add i64 %i, 1
  br label %loop
not_found:
  ret ptr null
}

; -----------------------------------------------------------------------------
; @eval_init_syms() -> void
; -----------------------------------------------------------------------------
@g_has_act_node = internal global [4096 x ptr] zeroinitializer, align 8
@g_has_act_res  = internal global [4096 x i8] zeroinitializer, align 1

define internal void @eval_init_syms() alwaysinline {
entry:
  %done = load i32, ptr @g_syms_inited, align 4
  %is_done = icmp ne i32 %done, 0
  br i1 %is_done, label %ret_blk, label %do_init
do_init:
  call void @eval_init_syms_slow()
  br label %ret_blk
ret_blk:
  ret void
}

define internal void @eval_init_syms_slow() noinline {
entry:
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
  %s44 = call i32 @intern_str(ptr @.s_Front, i64 5)
  store i32 %s44, ptr @g_sym_Front, align 4
  %s45 = call i32 @intern_str(ptr @.s_Last, i64 4)
  store i32 %s45, ptr @g_sym_Last, align 4
  %s46 = call i32 @intern_str(ptr @.s_Reverse, i64 7)
  store i32 %s46, ptr @g_sym_Reverse, align 4
  %s47 = call i32 @intern_str(ptr @.s_ToSet, i64 5)
  store i32 %s47, ptr @g_sym_ToSet, align 4
  %s48 = call i32 @intern_str(ptr @.s_Sum, i64 3)
  store i32 %s48, ptr @g_sym_Sum, align 4
  %s49 = call i32 @intern_str(ptr @.s_Ksubsets, i64 8)
  store i32 %s49, ptr @g_sym_Ksubsets, align 4
  %s50 = call i32 @intern_str(ptr @.s_Range, i64 5)
  store i32 %s50, ptr @g_sym_Range, align 4
  %s51 = call i32 @intern_str(ptr @.s_level, i64 5)
  store i32 %s51, ptr @g_sym_level, align 4
  %s52 = call i32 @intern_str(ptr @.s_distinct, i64 8)
  store i32 %s52, ptr @g_sym_distinct, align 4
  %s53 = call i32 @intern_str(ptr @.s_generated, i64 9)
  store i32 %s53, ptr @g_sym_generated, align 4
  %s54 = call i32 @intern_str(ptr @.s_diameter, i64 8)
  store i32 %s54, ptr @g_sym_diameter, align 4
  %s55 = call i32 @intern_str(ptr @.s_stats, i64 5)
  store i32 %s55, ptr @g_sym_stats, align 4
  %s56 = call i32 @intern_str(ptr @.s_queue, i64 5)
  store i32 %s56, ptr @g_sym_queue, align 4
  %s57 = call i32 @intern_str(ptr @.s_Any, i64 3)
  store i32 %s57, ptr @g_sym_Any, align 4
  %s58 = call i32 @intern_str(ptr @.s_node, i64 4)
  store i32 %s58, ptr @g_sym_node, align 4
  %s59 = call i32 @intern_str(ptr @.s_edge, i64 4)
  store i32 %s59, ptr @g_sym_edge, align 4
  %s60 = call i32 @intern_str(ptr @.s_RandomSubset, i64 12)
  store i32 %s60, ptr @g_sym_RandomSubset, align 4
  %s61 = call i32 @intern_str(ptr @.s_RandomSetOfSubsets, i64 18)
  store i32 %s61, ptr @g_sym_RandomSetOfSubsets, align 4
  %s62 = call i32 @intern_str(ptr @.s_BagAdd, i64 6)
  store i32 %s62, ptr @g_sym_BagAdd, align 4
  %s63 = call i32 @intern_str(ptr @.s_BagRemove, i64 9)
  store i32 %s63, ptr @g_sym_BagRemove, align 4
  %s64 = call i32 @intern_str(ptr @.s_Snoc, i64 4)
  store i32 %s64, ptr @g_sym_Snoc, align 4
  %s65 = call i32 @intern_str(ptr @.s_Cons, i64 4)
  store i32 %s65, ptr @g_sym_Cons, align 4
  %s66 = call i32 @intern_str(ptr @.s_FoldSet, i64 7)
  store i32 %s66, ptr @g_sym_FoldSet, align 4
  %s_qtf = call i32 @intern_str(ptr @.s_Quantify, i64 8)
  store i32 %s_qtf, ptr @g_sym_Quantify, align 4
  %s67 = call i32 @intern_str(ptr @.s_Max, i64 3)
  store i32 %s67, ptr @g_sym_Max, align 4
  %s68 = call i32 @intern_str(ptr @.s_Min, i64 3)
  store i32 %s68, ptr @g_sym_Min, align 4
  %s69 = call i32 @intern_str(ptr @.s_Restrict, i64 8)
  store i32 %s69, ptr @g_sym_Restrict, align 4
  %s70 = call i32 @intern_str(ptr @.s_Inverse, i64 7)
  store i32 %s70, ptr @g_sym_Inverse, align 4
  %s71 = call i32 @intern_str(ptr @.s_IsDirectedGraph, i64 15)
  store i32 %s71, ptr @g_sym_IsDirectedGraph, align 4
  %s72 = call i32 @intern_str(ptr @.s_SuccessorsOf, i64 12)
  store i32 %s72, ptr @g_sym_SuccessorsOf, align 4
  %s73 = call i32 @intern_str(ptr @.s_IsReflexive, i64 11)
  store i32 %s73, ptr @g_sym_IsReflexive, align 4
  %s74 = call i32 @intern_str(ptr @.s_IsSymmetric, i64 11)
  store i32 %s74, ptr @g_sym_IsSymmetric, align 4
  %s75 = call i32 @intern_str(ptr @.s_IsTransitive, i64 12)
  store i32 %s75, ptr @g_sym_IsTransitive, align 4
  %s76 = call i32 @intern_str(ptr @.s_BitwiseAnd, i64 10)
  store i32 %s76, ptr @g_sym_BitwiseAnd, align 4
  %s77 = call i32 @intern_str(ptr @.s_BitwiseOr, i64 9)
  store i32 %s77, ptr @g_sym_BitwiseOr, align 4
  %s78 = call i32 @intern_str(ptr @.s_BitwiseXor, i64 10)
  store i32 %s78, ptr @g_sym_BitwiseXor, align 4
  %s79 = call i32 @intern_str(ptr @.s_ShiftLeft, i64 9)
  store i32 %s79, ptr @g_sym_ShiftLeft, align 4
  %s80 = call i32 @intern_str(ptr @.s_ShiftRight, i64 10)
  store i32 %s80, ptr @g_sym_ShiftRight, align 4
  %s81 = call i32 @intern_str(ptr @.s_amp, i64 1)
  store i32 %s81, ptr @g_sym_amp, align 4
  %s82 = call i32 @intern_str(ptr @.s_pipe, i64 1)
  store i32 %s82, ptr @g_sym_pipe, align 4
  %s83 = call i32 @intern_str(ptr @.s_caret2, i64 2)
  store i32 %s83, ptr @g_sym_caret2, align 4
  %s84 = call i32 @intern_str(ptr @.s_JsonSerialize, i64 13)
  store i32 %s84, ptr @g_sym_JsonSerialize, align 4
  %s85 = call i32 @intern_str(ptr @.s_JsonDeserialize, i64 15)
  store i32 %s85, ptr @g_sym_JsonDeserialize, align 4
  %s86 = call i32 @intern_str(ptr @.s_ndJsonDeserialize, i64 17)
  store i32 %s86, ptr @g_sym_ndJsonDeserialize, align 4
  %s87 = call i32 @intern_str(ptr @.s_CSVRead, i64 7)
  store i32 %s87, ptr @g_sym_CSVRead, align 4
  %s88 = call i32 @intern_str(ptr @.s_TLCDefer, i64 8)
  store i32 %s88, ptr @g_sym_TLCDefer, align 4
  %s89 = call i32 @intern_str(ptr @.s_AssertError, i64 11)
  store i32 %s89, ptr @g_sym_AssertError, align 4
  %s90 = call i32 @intern_str(ptr @.s_PickSuccessor, i64 13)
  store i32 %s90, ptr @g_sym_PickSuccessor, align 4
  %s91 = call i32 @intern_str(ptr @.s_Trace, i64 5)
  store i32 %s91, ptr @g_sym_Trace, align 4
  %s92 = call i32 @intern_str(ptr @.s_IOEnv, i64 5)
  store i32 %s92, ptr @g_sym_IOEnv, align 4
  %s93 = call i32 @intern_str(ptr @.s_Real, i64 4)
  store i32 %s93, ptr @g_sym_Real, align 4
  %s94 = call i32 @intern_str(ptr @.s_Bitwise, i64 7)
  store i32 %s94, ptr @g_sym_Bitwise, align 4
  %s95 = call i32 @intern_str(ptr @.s_Json, i64 4)
  store i32 %s95, ptr @g_sym_Json, align 4
  %s96 = call i32 @intern_str(ptr @.s_CSV, i64 3)
  store i32 %s96, ptr @g_sym_CSV, align 4
  %s97 = call i32 @intern_str(ptr @.s_TLCExt, i64 6)
  store i32 %s97, ptr @g_sym_TLCExt, align 4
  %s98 = call i32 @intern_str(ptr @.s_IOUtils, i64 7)
  store i32 %s98, ptr @g_sym_IOUtils, align 4
  %s99 = call i32 @intern_str(ptr @.s_Reals, i64 5)
  store i32 %s99, ptr @g_sym_Reals, align 4
  %s100 = call i32 @intern_str(ptr @.s_json_null, i64 4)
  store i32 %s100, ptr @g_sym_json_null, align 4
  %s101 = call i32 @intern_str(ptr @.s_bag_plus, i64 3)
  store i32 %s101, ptr @g_sym_bag_plus, align 4
  %s102 = call i32 @intern_str(ptr @.s_bag_minus, i64 3)
  store i32 %s102, ptr @g_sym_bag_minus, align 4
  %s103 = call i32 @intern_str(ptr @.s_SVG, i64 3)
  store i32 %s103, ptr @g_sym_SVG, align 4
  %s104 = call i32 @intern_str(ptr @.s_Statistics, i64 10)
  store i32 %s104, ptr @g_sym_Statistics, align 4
  %s105 = call i32 @intern_str(ptr @.s_VectorClocks, i64 12)
  store i32 %s105, ptr @g_sym_VectorClocks, align 4
  %s106 = call i32 @intern_str(ptr @.s_DyadicRationals, i64 15)
  store i32 %s106, ptr @g_sym_DyadicRationals, align 4
  %s107 = call i32 @intern_str(ptr @.s_SVGElem, i64 7)
  store i32 %s107, ptr @g_sym_SVGElem, align 4
  %s108 = call i32 @intern_str(ptr @.s_SVGElemToString, i64 15)
  store i32 %s108, ptr @g_sym_SVGElemToString, align 4
  %s109 = call i32 @intern_str(ptr @.s_Rect, i64 4)
  store i32 %s109, ptr @g_sym_Rect, align 4
  %s110 = call i32 @intern_str(ptr @.s_Circle, i64 6)
  store i32 %s110, ptr @g_sym_Circle, align 4
  %s111 = call i32 @intern_str(ptr @.s_Line, i64 4)
  store i32 %s111, ptr @g_sym_Line, align 4
  %s112 = call i32 @intern_str(ptr @.s_Text, i64 4)
  store i32 %s112, ptr @g_sym_Text, align 4
  %s113 = call i32 @intern_str(ptr @.s_Group, i64 5)
  store i32 %s113, ptr @g_sym_Group, align 4
  %s114 = call i32 @intern_str(ptr @.s_Mean, i64 4)
  store i32 %s114, ptr @g_sym_Mean, align 4
  %s115 = call i32 @intern_str(ptr @.s_Variance, i64 8)
  store i32 %s115, ptr @g_sym_Variance, align 4
  %s116 = call i32 @intern_str(ptr @.s_IsHappensBefore, i64 15)
  store i32 %s116, ptr @g_sym_IsHappensBefore, align 4
  %s117 = call i32 @intern_str(ptr @.s_ClockUpdate, i64 11)
  store i32 %s117, ptr @g_sym_ClockUpdate, align 4
  %s118 = call i32 @intern_str(ptr @.s_Zero, i64 4)
  store i32 %s118, ptr @g_sym_Zero, align 4
  %s119 = call i32 @intern_str(ptr @.s_One, i64 3)
  store i32 %s119, ptr @g_sym_One, align 4
  %s120 = call i32 @intern_str(ptr @.s_Add, i64 3)
  store i32 %s120, ptr @g_sym_Add, align 4
  %s121 = call i32 @intern_str(ptr @.s_Half, i64 4)
  store i32 %s121, ptr @g_sym_Half, align 4
  %s122 = call i32 @intern_str(ptr @.s_IsDyadicRational, i64 16)
  store i32 %s122, ptr @g_sym_IsDyadicRational, align 4
  %s123 = call i32 @intern_str(ptr @.s_f_name, i64 4)
  store i32 %s123, ptr @g_sym_f_name, align 4
  %s124 = call i32 @intern_str(ptr @.s_f_attrs, i64 5)
  store i32 %s124, ptr @g_sym_f_attrs, align 4
  %s125 = call i32 @intern_str(ptr @.s_f_children, i64 8)
  store i32 %s125, ptr @g_sym_f_children, align 4
  %s126 = call i32 @intern_str(ptr @.s_f_innerText, i64 9)
  store i32 %s126, ptr @g_sym_f_innerText, align 4
  %s127 = call i32 @intern_str(ptr @.s_f_rect, i64 4)
  store i32 %s127, ptr @g_sym_f_rect, align 4
  %s128 = call i32 @intern_str(ptr @.s_f_circle, i64 6)
  store i32 %s128, ptr @g_sym_f_circle, align 4
  %s129 = call i32 @intern_str(ptr @.s_f_line, i64 4)
  store i32 %s129, ptr @g_sym_f_line, align 4
  %s130 = call i32 @intern_str(ptr @.s_f_text, i64 4)
  store i32 %s130, ptr @g_sym_f_text, align 4
  %s131 = call i32 @intern_str(ptr @.s_f_g, i64 1)
  store i32 %s131, ptr @g_sym_f_g, align 4
  %s132 = call i32 @intern_str(ptr @.s_f_x, i64 1)
  store i32 %s132, ptr @g_sym_f_x, align 4
  %s133 = call i32 @intern_str(ptr @.s_f_y, i64 1)
  store i32 %s133, ptr @g_sym_f_y, align 4
  %s134 = call i32 @intern_str(ptr @.s_f_width, i64 5)
  store i32 %s134, ptr @g_sym_f_width, align 4
  %s135 = call i32 @intern_str(ptr @.s_f_height, i64 6)
  store i32 %s135, ptr @g_sym_f_height, align 4
  %s136 = call i32 @intern_str(ptr @.s_f_cx, i64 2)
  store i32 %s136, ptr @g_sym_f_cx, align 4
  %s137 = call i32 @intern_str(ptr @.s_f_cy, i64 2)
  store i32 %s137, ptr @g_sym_f_cy, align 4
  %s138 = call i32 @intern_str(ptr @.s_f_r, i64 1)
  store i32 %s138, ptr @g_sym_f_r, align 4
  %s139 = call i32 @intern_str(ptr @.s_f_x1, i64 2)
  store i32 %s139, ptr @g_sym_f_x1, align 4
  %s140 = call i32 @intern_str(ptr @.s_f_y1, i64 2)
  store i32 %s140, ptr @g_sym_f_y1, align 4
  %s141 = call i32 @intern_str(ptr @.s_f_x2, i64 2)
  store i32 %s141, ptr @g_sym_f_x2, align 4
  %s142 = call i32 @intern_str(ptr @.s_f_y2, i64 2)
  store i32 %s142, ptr @g_sym_f_y2, align 4
  %s143 = call i32 @intern_str(ptr @.s_f_num, i64 3)
  store i32 %s143, ptr @g_sym_f_num, align 4
  %s144 = call i32 @intern_str(ptr @.s_f_den, i64 3)
  store i32 %s144, ptr @g_sym_f_den, align 4
  %s145 = call i32 @intern_str(ptr @.s_empty_str, i64 0)
  store i32 %s145, ptr @g_sym_empty_str, align 4
  %s146 = call i32 @intern_str(ptr @.s_FoldFunction, i64 12)
  store i32 %s146, ptr @g_sym_FoldFunction, align 4
  %s147 = call i32 @intern_str(ptr @.s_FoldFunctionOnSet, i64 17)
  store i32 %s147, ptr @g_sym_FoldFunctionOnSet, align 4
  %s148 = call i32 @intern_str(ptr @.s_ReduceSet, i64 9)
  store i32 %s148, ptr @g_sym_ReduceSet, align 4
  %s149 = call i32 @intern_str(ptr @.s_RemoveAt, i64 8)
  store i32 %s149, ptr @g_sym_RemoveAt, align 4
  %s150 = call i32 @intern_str(ptr @.s_LongestCommonPrefix, i64 19)
  store i32 %s150, ptr @g_sym_LongestCommonPrefix, align 4
  %s151 = call i32 @intern_str(ptr @.s_CSVWrite, i64 8)
  store i32 %s151, ptr @g_sym_CSVWrite, align 4
  %s152 = call i32 @intern_str(ptr @.s_CSVRecords, i64 10)
  store i32 %s152, ptr @g_sym_CSVRecords, align 4
  %s153 = call i32 @intern_str(ptr @.s_IOExec, i64 6)
  store i32 %s153, ptr @g_sym_IOExec, align 4
  %s154 = call i32 @intern_str(ptr @.s_IOEnvExec, i64 9)
  store i32 %s154, ptr @g_sym_IOEnvExec, align 4
  %s155 = call i32 @intern_str(ptr @.s_f_config, i64 6)
  store i32 %s155, ptr @g_sym_f_config, align 4
  %s156 = call i32 @intern_str(ptr @.s_f_mode, i64 4)
  store i32 %s156, ptr @g_sym_f_mode, align 4
  %s157 = call i32 @intern_str(ptr @.s_f_bfs, i64 3)
  store i32 %s157, ptr @g_sym_f_bfs, align 4
  %s157b = call i32 @intern_str(ptr @.s_f_simulate, i64 8)
  store i32 %s157b, ptr @g_sym_f_simulate, align 4
  %s157c = call i32 @intern_str(ptr @.s_f_generate, i64 8)
  store i32 %s157c, ptr @g_sym_f_generate, align 4
  %s158 = call i32 @intern_str(ptr @.s_f_install, i64 7)
  store i32 %s158, ptr @g_sym_f_install, align 4
  %s159 = call i32 @intern_str(ptr @.s_f_irontla, i64 7)
  store i32 %s159, ptr @g_sym_f_irontla, align 4
  %s160 = call i32 @intern_str(ptr @.s_f_exitValue, i64 9)
  store i32 %s160, ptr @g_sym_f_exitValue, align 4
  %s161 = call i32 @intern_str(ptr @.s_f_stdout, i64 6)
  store i32 %s161, ptr @g_sym_f_stdout, align 4
  %s162 = call i32 @intern_str(ptr @.s_f_stderr, i64 6)
  store i32 %s162, ptr @g_sym_f_stderr, align 4
  %s163 = call i32 @intern_str(ptr @.s_f_traces, i64 6)
  store i32 %s163, ptr @g_sym_f_traces, align 4
  %s164 = call i32 @intern_str(ptr @.s_cdot_prop, i64 26)
  store i32 %s164, ptr @g_sym_cdot_prop, align 4
  %s165 = call i32 @intern_str(ptr @.s_true_lc, i64 4)
  store i32 %s165, ptr @g_sym_true_lc, align 4
  %s166 = call i32 @intern_str(ptr @.s_BoundedSeq, i64 10)
  store i32 %s166, ptr @g_sym_BoundedSeq, align 4
  %s167 = call i32 @intern_str(ptr @.s_SetToDistSeqs, i64 13)
  store i32 %s167, ptr @g_sym_SetToDistSeqs, align 4
  %s168 = call i32 @intern_str(ptr @.s_SetToSeqs, i64 9)
  store i32 %s168, ptr @g_sym_SetToSeqs, align 4
  %s169 = call i32 @intern_str(ptr @.s_atoi, i64 4)
  store i32 %s169, ptr @g_sym_atoi, align 4
  %s170 = call i32 @intern_str(ptr @.s_IsPrefix, i64 8)
  store i32 %s170, ptr @g_sym_IsPrefix, align 4
  %s171 = call i32 @intern_str(ptr @.s_IsStrictPrefix, i64 14)
  store i32 %s171, ptr @g_sym_IsStrictPrefix, align 4
  %s172 = call i32 @intern_str(ptr @.s_cdot, i64 5)
  store i32 %s172, ptr @g_sym_cdot, align 4
  %s173 = call i32 @intern_str(ptr @.s_IsInjective, i64 11)
  store i32 %s173, ptr @g_sym_IsInjective, align 4
  %s174 = call i32 @intern_str(ptr @.s_AntiFunction, i64 12)
  store i32 %s174, ptr @g_sym_AntiFunction, align 4
  %s175 = call i32 @intern_str(ptr @.s_IsStronglyConn, i64 19)
  store i32 %s175, ptr @g_sym_IsStronglyConn, align 4
  %s176 = call i32 @intern_str(ptr @.s_Transpose, i64 9)
  store i32 %s176, ptr @g_sym_Transpose, align 4
  %s177 = call i32 @intern_str(ptr @.s_IsTreeWithRoot, i64 14)
  store i32 %s177, ptr @g_sym_IsTreeWithRoot, align 4
  %s178 = call i32 @intern_str(ptr @.s_FunAsSeq, i64 8)
  store i32 %s178, ptr @g_sym_FunAsSeq, align 4
  %s179 = call i32 @intern_str(ptr @.s_Gen, i64 3)
  store i32 %s179, ptr @g_sym_Gen, align 4
  %s_ap1 = call i32 @intern_str(ptr @.s_Skolem, i64 6)
  store i32 %s_ap1, ptr @g_sym_Skolem, align 4
  %s_ap2 = call i32 @intern_str(ptr @.s_Expand, i64 6)
  store i32 %s_ap2, ptr @g_sym_Expand, align 4
  %s_ap3 = call i32 @intern_str(ptr @.s_ConstCardinality, i64 16)
  store i32 %s_ap3, ptr @g_sym_ConstCardinality, align 4
  %s_ap4 = call i32 @intern_str(ptr @.s_Guess, i64 5)
  store i32 %s_ap4, ptr @g_sym_Guess, align 4
  %s_ap5 = call i32 @intern_str(ptr @.s_ApaFoldSet, i64 10)
  store i32 %s_ap5, ptr @g_sym_ApaFoldSet, align 4
  %s_ap6 = call i32 @intern_str(ptr @.s_ApaFoldSeqLeft, i64 14)
  store i32 %s_ap6, ptr @g_sym_ApaFoldSeqLeft, align 4
  %s_ap7 = call i32 @intern_str(ptr @.s_MkSeq, i64 5)
  store i32 %s_ap7, ptr @g_sym_MkSeq, align 4
  %s_ap8 = call i32 @intern_str(ptr @.s_SetAsFun, i64 8)
  store i32 %s_ap8, ptr @g_sym_SetAsFun, align 4
  %s180 = call i32 @intern_str(ptr @.s_f_node, i64 4)
  store i32 %s180, ptr @g_sym_f_node, align 4
  %s181 = call i32 @intern_str(ptr @.s_f_edge, i64 4)
  store i32 %s181, ptr @g_sym_f_edge, align 4
  %s182 = call i32 @intern_str(ptr @.s_CausalOrder, i64 11)
  store i32 %s182, ptr @g_sym_CausalOrder, align 4
  %s183 = call i32 @intern_str(ptr @.s_f_depth, i64 5)
  store i32 %s183, ptr @g_sym_f_depth, align 4
  %s184 = call i32 @intern_str(ptr @.s_f_deadlock, i64 8)
  store i32 %s184, ptr @g_sym_f_deadlock, align 4
  %s185 = call i32 @intern_str(ptr @.s_f_revision, i64 8)
  store i32 %s185, ptr @g_sym_f_revision, align 4
  %s186 = call i32 @intern_str(ptr @.s_f_timestamp, i64 9)
  store i32 %s186, ptr @g_sym_f_timestamp, align 4
  br label %ret_blk

ret_blk:
  ret void
}

; -----------------------------------------------------------------------------
; @eval_err(ptr %msg, i32 %line) -> ptr (always returns null)
; -----------------------------------------------------------------------------
define i32 @eval_set_suppress_err(i32 %v) {
entry:
  %old = load i32, ptr @g_suppress_err, align 4
  store i32 %v, ptr @g_suppress_err, align 4
  ret i32 %old
}

define internal ptr @eval_err(ptr %msg, i32 %line) {
entry:
  %sup = load i32, ptr @g_suppress_err, align 4
  %is_sup = icmp ne i32 %sup, 0
  br i1 %is_sup, label %sup_ret, label %do_print

sup_ret:
  ret ptr null

do_print:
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
  %narr_null = icmp eq ptr %narr, null
  br i1 %narr_null, label %oom_ret, label %chk_old

oom_ret:
  ret void

chk_old:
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
  %narr_null = icmp eq ptr %narr, null
  br i1 %narr_null, label %oom_ret, label %chk_old

oom_ret:
  ret void

chk_old:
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
  %inh_bits = and i32 %pf, 801
  %flags0 = or i32 %inh_bits, %extra_flags
  %is_sb_push = and i32 %extra_flags, 4
  %sb_bit = shl i32 %is_sb_push, 3
  %flags = or i32 %flags0, %sb_bit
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

define internal ptr @env_clone_arena(ptr %arena, ptr %env, i32 %depth) {
entry:
  %is_null = icmp eq ptr %env, null
  %too_deep = icmp sge i32 %depth, 64
  %stop = or i1 %is_null, %too_deep
  br i1 %stop, label %ret_null, label %do_clone

ret_null:
  ret ptr null

do_clone:
  %dst = call ptr @arena_alloc(ptr %arena, i64 48)
  call ptr @rt_memcpy(ptr %dst, ptr %env, i64 48)
  %p_fl = getelementptr inbounds %Env, ptr %dst, i32 0, i32 6
  %fl0 = load i32, ptr %p_fl, align 4
  %fl1 = and i32 %fl0, -513
  %fl2 = or i32 %fl1, 256
  store i32 %fl2, ptr %p_fl, align 4
  %is_at = and i32 %fl2, 128
  %has_at = icmp ne i32 %is_at, 0
  br i1 %has_at, label %clone_argthunk, label %chk_clone_tb

clone_argthunk:
  %p_val = getelementptr inbounds %Env, ptr %dst, i32 0, i32 4
  %old_at = load ptr, ptr %p_val, align 8
  %at_nn = icmp ne ptr %old_at, null
  br i1 %at_nn, label %do_clone_at, label %chk_clone_tb

do_clone_at:
  %new_at = call ptr @arena_alloc(ptr %arena, i64 24)
  call ptr @rt_memcpy(ptr %new_at, ptr %old_at, i64 24)
  %p_at_env = getelementptr inbounds %ArgThunk, ptr %new_at, i32 0, i32 1
  %old_at_env = load ptr, ptr %p_at_env, align 8
  %nd1 = add i32 %depth, 1
  %cloned_at_env = call ptr @env_clone_arena(ptr %arena, ptr %old_at_env, i32 %nd1)
  store ptr %cloned_at_env, ptr %p_at_env, align 8
  store ptr %new_at, ptr %p_val, align 8
  br label %clone_parent

chk_clone_tb:
  %is_tb = and i32 %fl2, 16
  %has_tb = icmp ne i32 %is_tb, 0
  br i1 %has_tb, label %clone_tb, label %chk_clone_oc

clone_tb:
  %p_val_tb = getelementptr inbounds %Env, ptr %dst, i32 0, i32 4
  %old_tb = load ptr, ptr %p_val_tb, align 8
  %tb_nn = icmp ne ptr %old_tb, null
  br i1 %tb_nn, label %do_clone_tb, label %chk_clone_oc

do_clone_tb:
  %new_tb = call ptr @arena_alloc(ptr %arena, i64 24)
  call ptr @rt_memcpy(ptr %new_tb, ptr %old_tb, i64 24)
  %p_tb_env = getelementptr inbounds %ThunkBinding, ptr %new_tb, i32 0, i32 2
  %old_tb_env = load ptr, ptr %p_tb_env, align 8
  %nd_tb = add i32 %depth, 1
  %cloned_tb_env = call ptr @env_clone_arena(ptr %arena, ptr %old_tb_env, i32 %nd_tb)
  store ptr %cloned_tb_env, ptr %p_tb_env, align 8
  store ptr %new_tb, ptr %p_val_tb, align 8
  br label %clone_parent

chk_clone_oc:
  %is_oc = and i32 %fl2, 64
  %has_oc = icmp ne i32 %is_oc, 0
  br i1 %has_oc, label %clone_oc, label %chk_clone_sb

clone_oc:
  %p_val_oc = getelementptr inbounds %Env, ptr %dst, i32 0, i32 4
  %old_oc = load ptr, ptr %p_val_oc, align 8
  %oc_nn = icmp ne ptr %old_oc, null
  br i1 %oc_nn, label %do_clone_oc, label %chk_clone_sb

do_clone_oc:
  %new_oc = call ptr @arena_alloc(ptr %arena, i64 16)
  call ptr @rt_memcpy(ptr %new_oc, ptr %old_oc, i64 16)
  %p_oc_env = getelementptr inbounds %OperatorClosure, ptr %new_oc, i32 0, i32 1
  %old_oc_env = load ptr, ptr %p_oc_env, align 8
  %nd_oc = add i32 %depth, 1
  %cloned_oc_env = call ptr @env_clone_arena(ptr %arena, ptr %old_oc_env, i32 %nd_oc)
  store ptr %cloned_oc_env, ptr %p_oc_env, align 8
  store ptr %new_oc, ptr %p_val_oc, align 8
  br label %clone_parent

chk_clone_sb:
  %is_sb = and i32 %fl2, 4
  %has_sb = icmp ne i32 %is_sb, 0
  br i1 %has_sb, label %clone_sb, label %clone_parent

clone_sb:
  %p_val_sb = getelementptr inbounds %Env, ptr %dst, i32 0, i32 4
  %old_sb = load ptr, ptr %p_val_sb, align 8
  %sb_nn = icmp ne ptr %old_sb, null
  br i1 %sb_nn, label %do_clone_sb, label %clone_parent

do_clone_sb:
  %new_sb = call ptr @arena_alloc(ptr %arena, i64 16)
  call ptr @rt_memcpy(ptr %new_sb, ptr %old_sb, i64 16)
  %p_sb_env = getelementptr inbounds %SubstBinding, ptr %new_sb, i32 0, i32 1
  %old_sb_env = load ptr, ptr %p_sb_env, align 8
  %nd_sb = add i32 %depth, 1
  %cloned_sb_env = call ptr @env_clone_arena(ptr %arena, ptr %old_sb_env, i32 %nd_sb)
  store ptr %cloned_sb_env, ptr %p_sb_env, align 8
  store ptr %new_sb, ptr %p_val_sb, align 8
  br label %clone_parent

clone_parent:
  %p_par = getelementptr inbounds %Env, ptr %dst, i32 0, i32 3
  %par = load ptr, ptr %p_par, align 8
  %nd = add i32 %depth, 1
  %cpar = call ptr @env_clone_arena(ptr %arena, ptr %par, i32 %nd)
  store ptr %cpar, ptr %p_par, align 8
  ret ptr %dst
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
  %is_thunk = and i32 %fl, 16
  %b_thunk = icmp ne i32 %is_thunk, 0
  br i1 %b_thunk, label %ret_thunk, label %chk_athunk_fl

ret_thunk:
  store i32 16, ptr %out_kind, align 4
  ret ptr %v

chk_athunk_fl:
  %is_athunk = and i32 %fl, 128
  %b_athunk = icmp ne i32 %is_athunk, 0
  br i1 %b_athunk, label %ret_athunk, label %chk_recfn_fl

ret_athunk:
  store i32 128, ptr %out_kind, align 4
  ret ptr %v

chk_recfn_fl:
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
  %closure_flag = and i32 %fl, 64
  %is_closure = icmp ne i32 %closure_flag, 0
  br i1 %is_closure, label %ret_closure, label %chk_plain_op

ret_closure:
  store i32 64, ptr %out_kind, align 4
  ret ptr %v

chk_plain_op:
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

; Find named AST_INSTANCE in mod (or sub_modules recursively) matching alias int_val == alias_sym.
define internal ptr @mod_find_instance(ptr %mod, i32 %alias_sym) {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %not_found, label %scan_self

scan_self:
  %p_insts = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %insts = load ptr, ptr %p_insts, align 8
  %p_ni = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %ni = load i64, ptr %p_ni, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %scan_self ], [ %next_i, %next ]
  %done = icmp sge i64 %i, %ni
  br i1 %done, label %scan_subs, label %body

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

scan_subs:
  %p_subs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %subs = load ptr, ptr %p_subs, align 8
  %p_nsub = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %nsub = load i64, ptr %p_nsub, align 8
  br label %sub_loop

sub_loop:
  %si = phi i64 [ 0, %scan_subs ], [ %sni, %sub_next ]
  %sdone = icmp sge i64 %si, %nsub
  br i1 %sdone, label %not_found, label %sub_body

sub_body:
  %sslot = getelementptr inbounds ptr, ptr %subs, i64 %si
  %sub = load ptr, ptr %sslot, align 8
  %sres = call ptr @mod_find_instance(ptr %sub, i32 %alias_sym)
  %shas = icmp ne ptr %sres, null
  br i1 %shas, label %ret_sub, label %sub_next

ret_sub:
  ret ptr %sres

sub_next:
  %sni = add i64 %si, 1
  br label %sub_loop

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
; Lazy Set Validator: @eval_validate_set_ast(arena, env, set_node) -> i32
; Returns 0 if set_node evaluates to a valid set, -1 on runtime/type error.
; Validates set operands without materializing infinite/large sets.
; -----------------------------------------------------------------------------
define internal i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %set_node) {
entry:
  %isnull = icmp eq ptr %set_node, null
  br i1 %isnull, label %ret_ok, label %chk_kind

chk_kind:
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
  %s_int = load i32, ptr @g_sym_Int, align 4
  %s_bool = load i32, ptr @g_sym_BOOLEAN, align 4
  %s_str = load i32, ptr @g_sym_STRING, align 4
  %s_any = load i32, ptr @g_sym_Any, align 4
  %s_real = load i32, ptr @g_sym_Real, align 4
  %b0 = icmp eq i32 %sym, %s_nat
  %b1 = icmp eq i32 %sym, %s_int
  %b2 = icmp eq i32 %sym, %s_bool
  %b3 = icmp eq i32 %sym, %s_str
  %b4 = icmp eq i32 %sym, %s_any
  %b5 = icmp eq i32 %sym, %s_real
  %b01 = or i1 %b0, %b1
  %b23 = or i1 %b2, %b3
  %b45 = or i1 %b4, %b5
  %b0123 = or i1 %b01, %b23
  %is_bi_set = or i1 %b0123, %b45
  br i1 %is_bi_set, label %ret_ok, label %chk_op_unw

chk_op_unw:
  %p_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %efl = load i32, ptr %p_efl, align 4
  %has_sub = and i32 %efl, 32
  %no_sub = icmp eq i32 %has_sub, 0
  br i1 %no_sub, label %chk_op_res, label %fallback

chk_op_res:
  %p_fl = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %fop = and i32 %fl, 256
  %is_fop = icmp ne i32 %fop, 0
  br i1 %is_fop, label %op_fast, label %op_slow

op_fast:
  %p_c2 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 7
  %op_f = load ptr, ptr %p_c2, align 8
  br label %op_chk_body

op_slow:
  %cmod = load ptr, ptr %env, align 8
  %op_s = call ptr @module_find_op(ptr %cmod, i32 %sym)
  %has_ops = icmp ne ptr %op_s, null
  br i1 %has_ops, label %op_slow_np, label %fallback

op_slow_np:
  %p_np = getelementptr inbounds %AstNode, ptr %op_s, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is_np0 = icmp eq i64 %np, 0
  br i1 %is_np0, label %op_chk_body, label %fallback

op_chk_body:
  %op_n = phi ptr [ %op_f, %op_fast ], [ %op_s, %op_slow_np ]
  %p_ob = getelementptr inbounds %AstNode, ptr %op_n, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ob_nn = icmp ne ptr %ob, null
  br i1 %ob_nn, label %op_chk_lazy, label %fallback

op_chk_lazy:
  %obk = load i32, ptr %ob, align 4
  %ol1 = icmp eq i32 %obk, 31
  %ol2 = icmp eq i32 %obk, 35
  %ol3 = icmp eq i32 %obk, 24
  %ol12 = or i1 %ol1, %ol2
  %ol123 = or i1 %ol12, %ol3
  br i1 %ol123, label %op_rec, label %op_chk_u

op_chk_u:
  %ou = icmp eq i32 %obk, 10
  br i1 %ou, label %op_chk_uop, label %op_chk_b

op_chk_uop:
  %p_ouop = getelementptr inbounds %AstNode, ptr %ob, i32 0, i32 1
  %ouop = load i32, ptr %p_ouop, align 4
  %ois_sub = icmp eq i32 %ouop, 3
  br i1 %ois_sub, label %op_rec, label %fallback

op_chk_b:
  %ob_bin = icmp eq i32 %obk, 11
  br i1 %ob_bin, label %op_chk_bop, label %op_chk_c

op_chk_bop:
  %p_obop = getelementptr inbounds %AstNode, ptr %ob, i32 0, i32 1
  %obop = load i32, ptr %p_obop, align 4
  %ob1 = icmp uge i32 %obop, 21
  %ob2 = icmp ule i32 %obop, 24
  %ois_setb = and i1 %ob1, %ob2
  br i1 %ois_setb, label %op_rec, label %fallback

op_chk_c:
  %oc = icmp eq i32 %obk, 40
  br i1 %oc, label %op_chk_seq, label %fallback

op_chk_seq:
  %p_ocs = getelementptr inbounds %AstNode, ptr %ob, i32 0, i32 1
  %ocs = load i32, ptr %p_ocs, align 4
  %s_seq0 = load i32, ptr @g_sym_Seq, align 4
  %ois_seq = icmp eq i32 %ocs, %s_seq0
  br i1 %ois_seq, label %op_rec, label %fallback

op_rec:
  %r_op = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %ob)
  ret i32 %r_op

chk_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_sub = icmp eq i32 %uop, 3
  br i1 %is_sub, label %do_sub, label %chk_union

do_sub:
  %p_sc0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %sc0 = load ptr, ptr %p_sc0, align 8
  %r_sub = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %sc0)
  ret i32 %r_sub

chk_union:
  %is_un = icmp eq i32 %uop, 4
  br i1 %is_un, label %un_c0, label %fallback

un_c0:
  %p_uc0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %uc0_nn = icmp ne ptr %uc0, null
  br i1 %uc0_nn, label %un_enum_chk, label %fallback

un_enum_chk:
  %uc0k = load i32, ptr %uc0, align 4
  %is_enum = icmp eq i32 %uc0k, 23
  br i1 %is_enum, label %un_enum_go, label %fallback

un_enum_go:
  %p_ui = getelementptr inbounds %AstNode, ptr %uc0, i32 0, i32 8
  %ui = load ptr, ptr %p_ui, align 8
  %p_uc = getelementptr inbounds %AstNode, ptr %uc0, i32 0, i32 9
  %uc = load i64, ptr %p_uc, align 8
  br label %un_val_loop_init

un_val_loop_init:
  br label %un_val_loop

un_val_loop:
  %uvi = phi i64 [ 0, %un_val_loop_init ], [ %uvni, %un_val_next ]
  %uvdone = icmp sge i64 %uvi, %uc
  br i1 %uvdone, label %ret_ok, label %un_val_body

un_val_body:
  %uvsl = getelementptr inbounds ptr, ptr %ui, i64 %uvi
  %uvset = load ptr, ptr %uvsl, align 8
  %uvr = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %uvset)
  %uverr = icmp slt i32 %uvr, 0
  br i1 %uverr, label %ret_err, label %un_val_next

un_val_next:
  %uvni = add i64 %uvi, 1
  br label %un_val_loop

chk_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %b_lo = icmp uge i32 %bop, 21
  %b_hi = icmp ule i32 %bop, 24
  %b_set = and i1 %b_lo, %b_hi
  br i1 %b_set, label %do_bin, label %fallback

do_bin:
  %p_bc0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %rb0 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %bc0)
  %rb0e = icmp slt i32 %rb0, 0
  br i1 %rb0e, label %ret_err, label %do_bin_rhs

do_bin_rhs:
  %p_bc1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  %rb1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %bc1)
  ret i32 %rb1

chk_rec_set:
  %p_ri = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %ri_arr = load ptr, ptr %p_ri, align 8
  %p_rc = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %rc = load i64, ptr %p_rc, align 8
  br label %rs_val_loop

rs_val_loop:
  %rvi = phi i64 [ 0, %chk_rec_set ], [ %rvni, %rs_val_next ]
  %rvdone = icmp sge i64 %rvi, %rc
  br i1 %rvdone, label %ret_ok, label %rs_val_body

rs_val_body:
  %rvsl = getelementptr inbounds ptr, ptr %ri_arr, i64 %rvi
  %rvn = load ptr, ptr %rvsl, align 8
  %p_rvs = getelementptr inbounds %AstNode, ptr %rvn, i32 0, i32 5
  %rvs = load ptr, ptr %p_rvs, align 8
  %rvr = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %rvs)
  %rverr = icmp slt i32 %rvr, 0
  br i1 %rverr, label %ret_err, label %rs_val_next

rs_val_next:
  %rvni = add i64 %rvi, 1
  br label %rs_val_loop

chk_func_set:
  %p_fc0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %fc0 = load ptr, ptr %p_fc0, align 8
  %rf0 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %fc0)
  %rf0e = icmp slt i32 %rf0, 0
  br i1 %rf0e, label %ret_err, label %fs_val_rhs

fs_val_rhs:
  %p_fc1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %fc1 = load ptr, ptr %p_fc1, align 8
  %rf1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %fc1)
  ret i32 %rf1

chk_call:
  %p_csym = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %s_seq = load i32, ptr @g_sym_Seq, align 4
  %is_seq = icmp eq i32 %csym, %s_seq
  %p_cc = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %cc = load i64, ptr %p_cc, align 8
  %is_c1 = icmp eq i64 %cc, 1
  %is_seq1 = and i1 %is_seq, %is_c1
  br i1 %is_seq1, label %do_seq_val, label %fallback

do_seq_val:
  %p_ca = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %ca0 = load ptr, ptr %ca, align 8
  %rseq = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %ca0)
  ret i32 %rseq

fallback:
  %v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %set_node)
  %v_n = icmp eq ptr %v, null
  br i1 %v_n, label %ret_err, label %chk_v_tag

chk_v_tag:
  %vt = load i32, ptr %v, align 4
  %vt4 = icmp eq i32 %vt, 4
  %vt8 = icmp eq i32 %vt, 8
  %vt10 = icmp eq i32 %vt, 10
  %vt48 = or i1 %vt4, %vt8
  %vt_ok = or i1 %vt48, %vt10
  br i1 %vt_ok, label %ret_ok, label %err_type

err_type:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret i32 -1

ret_ok:
  ret i32 0

ret_err:
  ret i32 -1
}

; -----------------------------------------------------------------------------
; Lazy Set Membership Checker: @eval_set_member_ast(arena, env, elem_v, set_node)
; Returns 1 (TRUE), 0 (FALSE), or -1 (error).
; Avoids materializing Nat, Int, BOOLEAN, STRING, Seq(S), SUBSET S, [D -> C],
; [f1: S1, ...], and S1 \X S2.
; -----------------------------------------------------------------------------
define internal i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %set_node) {
entry:
  %em_t = load i32, ptr %elem_v, align 4
  %em_p_fl = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 1
  %em_fl = load i32, ptr %em_p_fl, align 4
  %em_t9 = icmp eq i32 %em_t, 9
  %em_t10 = icmp eq i32 %em_t, 10
  %em_b16 = and i32 %em_fl, 16
  %em_hb = icmp ne i32 %em_b16, 0
  %em_lz0 = or i1 %em_t9, %em_t10
  %em_lz = or i1 %em_lz0, %em_hb
  br i1 %em_lz, label %fallback, label %entry_ast

entry_ast:
  %kind = load i32, ptr %set_node, align 4
  switch i32 %kind, label %fallback [
    i32 4,  label %chk_ident
    i32 10, label %chk_unary
    i32 11, label %chk_binary
    i32 31, label %chk_rec_set
    i32 35, label %chk_func_set
    i32 40, label %chk_call
    i32 41, label %chk_modref_mem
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
  br i1 %is_str, label %do_str, label %chk_any

do_str:
  %etag4 = load i32, ptr %elem_v, align 4
  %is_s4 = icmp eq i32 %etag4, 2
  %r4 = zext i1 %is_s4 to i32
  ret i32 %r4

chk_any:
  %s_any = load i32, ptr @g_sym_Any, align 4
  %is_any = icmp eq i32 %sym, %s_any
  br i1 %is_any, label %ret_true, label %chk_real

chk_real:
  %s_real = load i32, ptr @g_sym_Real, align 4
  %is_real = icmp eq i32 %sym, %s_real
  br i1 %is_real, label %do_int, label %chk_subst_mem

chk_subst_mem:
  %p_smef = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %smef = load i32, ptr %p_smef, align 4
  %sm_hs = and i32 %smef, 32
  %sm_has = icmp ne i32 %sm_hs, 0
  br i1 %sm_has, label %do_subst_mem, label %chk_res_op_mem

do_subst_mem:
  %smlk_p = alloca i32, align 4
  %smlv = call ptr @env_lookup_local(ptr %env, i32 %sym, ptr %smlk_p)
  %smlk = load i32, ptr %smlk_p, align 4
  %sm_is_sb = icmp eq i32 %smlk, 4
  br i1 %sm_is_sb, label %unw_subst_mem, label %chk_res_op_mem

unw_subst_mem:
  %smsb_ast = load ptr, ptr %smlv, align 8
  %smsb_ep = getelementptr inbounds %SubstBinding, ptr %smlv, i32 0, i32 1
  %smsb_env = load ptr, ptr %smsb_ep, align 8
  %sm_r = call i32 @eval_set_member_ast(ptr %arena, ptr %smsb_env, ptr %elem_v, ptr %smsb_ast)
  ret i32 %sm_r

chk_res_op_mem:
  ; Unwrap 0-arg op whose body is lazy-checkable (AST_RECORD_SET, AST_FUNC_SET, BOP_CUP/CAP/SETMINUS/CROSS, UOP_SUBSET/UNION, Seq)
  %p_mefl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %mefl = load i32, ptr %p_mefl, align 4
  %m_hsub = and i32 %mefl, 32
  %m_nsub = icmp eq i32 %m_hsub, 0
  %p_mnfl = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 3
  %mnfl = load i32, ptr %p_mnfl, align 4
  %m_fop = and i32 %mnfl, 256
  %m_is_op = icmp ne i32 %m_fop, 0
  %m_try_unw = and i1 %m_nsub, %m_is_op
  br i1 %m_try_unw, label %unw_op_fast, label %unw_op_slow

unw_op_fast:
  %p_mc2 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 7
  %m_op_f = load ptr, ptr %p_mc2, align 8
  br label %unw_op_mem

unw_op_slow:
  %m_cmod = load ptr, ptr %env, align 8
  %m_op_s = call ptr @module_find_op(ptr %m_cmod, i32 %sym)
  %m_has_s = icmp ne ptr %m_op_s, null
  br i1 %m_has_s, label %unw_op_chk0, label %unw_op_rmod

unw_op_rmod:
  %m_rmod = call ptr @env_root_module(ptr %env)
  %m_rm_diff = icmp ne ptr %m_rmod, %m_cmod
  %m_rm_nn = icmp ne ptr %m_rmod, null
  %m_rm_ok = and i1 %m_rm_diff, %m_rm_nn
  br i1 %m_rm_ok, label %unw_op_rmod2, label %fallback

unw_op_rmod2:
  %m_op_r = call ptr @module_find_op(ptr %m_rmod, i32 %sym)
  %m_has_r = icmp ne ptr %m_op_r, null
  br i1 %m_has_r, label %unw_op_rmod_env, label %fallback

unw_op_rmod_env:
  %m_renv = alloca %Env, align 8
  call void @env_push(ptr %m_renv, ptr %env, i32 0, ptr null, i32 0)
  store ptr %m_rmod, ptr %m_renv, align 8
  br label %unw_op_chk0

unw_op_chk0:
  %m_op_c = phi ptr [ %m_op_s, %unw_op_slow ], [ %m_op_r, %unw_op_rmod_env ]
  %m_env_c = phi ptr [ %env, %unw_op_slow ], [ %m_renv, %unw_op_rmod_env ]
  %p_mnp = getelementptr inbounds %AstNode, ptr %m_op_c, i32 0, i32 9
  %mnp = load i64, ptr %p_mnp, align 8
  %m_is0 = icmp eq i64 %mnp, 0
  br i1 %m_is0, label %unw_op_mem, label %fallback

unw_op_mem:
  %m_op = phi ptr [ %m_op_f, %unw_op_fast ], [ %m_op_c, %unw_op_chk0 ]
  %m_env = phi ptr [ %env, %unw_op_fast ], [ %m_env_c, %unw_op_chk0 ]
  %p_mob = getelementptr inbounds %AstNode, ptr %m_op, i32 0, i32 5
  %m_ob = load ptr, ptr %p_mob, align 8
  %mob_null = icmp eq ptr %m_ob, null
  br i1 %mob_null, label %fallback, label %chk_mob_k

chk_mob_k:
  %mob_k = load i32, ptr %m_ob, align 4
  %mob_rs = icmp eq i32 %mob_k, 31
  %mob_fs = icmp eq i32 %mob_k, 35
  %mob_sf = icmp eq i32 %mob_k, 24
  %mob_rf0 = or i1 %mob_rs, %mob_fs
  %mob_rf = or i1 %mob_rf0, %mob_sf
  br i1 %mob_rf, label %do_unw_mem, label %chk_mob_bin

chk_mob_bin:
  %mob_bin = icmp eq i32 %mob_k, 11
  br i1 %mob_bin, label %chk_mob_bin2, label %chk_mob_un

chk_mob_bin2:
  %p_mbop = getelementptr inbounds %AstNode, ptr %m_ob, i32 0, i32 1
  %mbop = load i32, ptr %p_mbop, align 4
  %mb1 = icmp uge i32 %mbop, 21
  %mb2 = icmp ule i32 %mbop, 24
  %is_mbin = and i1 %mb1, %mb2
  br i1 %is_mbin, label %do_unw_mem, label %fallback

chk_mob_un:
  %mob_un = icmp eq i32 %mob_k, 10
  br i1 %mob_un, label %chk_mob_un2, label %chk_mob_app

chk_mob_app:
  %mob_app = icmp eq i32 %mob_k, 40
  br i1 %mob_app, label %chk_mob_app2, label %fallback

chk_mob_app2:
  %p_mapp_s = getelementptr inbounds %AstNode, ptr %m_ob, i32 0, i32 1
  %mapp_s = load i32, ptr %p_mapp_s, align 4
  %s_mseq = load i32, ptr @g_sym_Seq, align 4
  %is_mseq = icmp eq i32 %mapp_s, %s_mseq
  br i1 %is_mseq, label %do_unw_mem, label %fallback

chk_mob_un2:
  %p_muop = getelementptr inbounds %AstNode, ptr %m_ob, i32 0, i32 1
  %muop = load i32, ptr %p_muop, align 4
  %mu1 = icmp eq i32 %muop, 3
  br i1 %mu1, label %do_unw_mem, label %chk_mob_un_enum

chk_mob_un_enum:
  %mu2 = icmp eq i32 %muop, 4
  br i1 %mu2, label %chk_mob_un_c0, label %fallback

chk_mob_un_c0:
  %p_muc0 = getelementptr inbounds %AstNode, ptr %m_ob, i32 0, i32 5
  %muc0 = load ptr, ptr %p_muc0, align 8
  %muc0_ok = icmp ne ptr %muc0, null
  br i1 %muc0_ok, label %chk_mob_un_c0k, label %fallback

chk_mob_un_c0k:
  %muc0k = load i32, ptr %muc0, align 4
  %muc0_is_enum = icmp eq i32 %muc0k, 23
  br i1 %muc0_is_enum, label %do_unw_mem, label %fallback

do_unw_mem:
  %unw_r = call i32 @eval_set_member_ast(ptr %arena, ptr %m_env, ptr %elem_v, ptr %m_ob)
  ret i32 %unw_r

chk_modref_mem:
  %mm_cmod = load ptr, ptr %env, align 8
  %mm_rmod = call ptr @env_root_module(ptr %env)
  %p_mm_s = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %mm_s = load i32, ptr %p_mm_s, align 4
  %p_mm_op64 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 4
  %mm_op64 = load i64, ptr %p_mm_op64, align 8
  %mm_op = trunc i64 %mm_op64 to i32
  %p_mm_ac = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %mm_ac = load i64, ptr %p_mm_ac, align 8
  %mm_is0 = icmp eq i64 %mm_ac, 0
  br i1 %mm_is0, label %mm_find_inst, label %fallback

mm_find_inst:
  %mm_in0 = call ptr @mod_find_instance(ptr %mm_cmod, i32 %mm_s)
  %mm_has0 = icmp ne ptr %mm_in0, null
  br i1 %mm_has0, label %mm_use_inst, label %mm_find_inst_r

mm_find_inst_r:
  %mm_inr = call ptr @mod_find_instance(ptr %mm_rmod, i32 %mm_s)
  %mm_hasr = icmp ne ptr %mm_inr, null
  br i1 %mm_hasr, label %mm_use_inst, label %fallback

mm_use_inst:
  %mm_inst = phi ptr [ %mm_in0, %mm_find_inst ], [ %mm_inr, %mm_find_inst_r ]
  %p_mm_sc = getelementptr inbounds %AstNode, ptr %mm_inst, i32 0, i32 9
  %mm_sc = load i64, ptr %p_mm_sc, align 8
  %mm_no_sub = icmp eq i64 %mm_sc, 0
  br i1 %mm_no_sub, label %mm_load_mod, label %fallback

mm_load_mod:
  %p_mm_ms = getelementptr inbounds %AstNode, ptr %mm_inst, i32 0, i32 1
  %mm_ms = load i32, ptr %p_mm_ms, align 4
  %mm_tmod = call ptr @mod_find_submod(ptr %mm_rmod, i32 %mm_ms)
  %mm_tm_ok = icmp ne ptr %mm_tmod, null
  br i1 %mm_tm_ok, label %mm_load_op, label %fallback

mm_load_op:
  %mm_opn = call ptr @module_find_op(ptr %mm_tmod, i32 %mm_op)
  %mm_op_ok = icmp ne ptr %mm_opn, null
  br i1 %mm_op_ok, label %mm_run, label %fallback

mm_run:
  %p_mm_ob = getelementptr inbounds %AstNode, ptr %mm_opn, i32 0, i32 5
  %mm_ob = load ptr, ptr %p_mm_ob, align 8
  %mm_ob_ok = icmp ne ptr %mm_ob, null
  br i1 %mm_ob_ok, label %mm_exec, label %fallback

mm_exec:
  %mm_env = alloca %Env, align 8
  call void @env_push(ptr %mm_env, ptr %env, i32 0, ptr null, i32 0)
  store ptr %mm_tmod, ptr %mm_env, align 8
  %mm_res = call i32 @eval_set_member_ast(ptr %arena, ptr %mm_env, ptr %elem_v, ptr %mm_ob)
  ret i32 %mm_res

chk_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_sub = icmp eq i32 %uop, 3
  br i1 %is_sub, label %do_subset_mem, label %chk_union_mem

chk_union_mem:
  %is_un = icmp eq i32 %uop, 4
  br i1 %is_un, label %chk_union_c0, label %fallback

chk_union_c0:
  %p_un_c0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %un_c0 = load ptr, ptr %p_un_c0, align 8
  %un_c0n = icmp eq ptr %un_c0, null
  br i1 %un_c0n, label %fallback, label %chk_union_enum

chk_union_enum:
  %un_k = load i32, ptr %un_c0, align 4
  %un_is_enum = icmp eq i32 %un_k, 23
  br i1 %un_is_enum, label %do_union_enum, label %fallback

do_union_enum:
  %p_uni = getelementptr inbounds %AstNode, ptr %un_c0, i32 0, i32 8
  %uni = load ptr, ptr %p_uni, align 8
  %p_unc = getelementptr inbounds %AstNode, ptr %un_c0, i32 0, i32 9
  %unc = load i64, ptr %p_unc, align 8
  %unc_gt1 = icmp sgt i64 %unc, 1
  br i1 %unc_gt1, label %un_inf_chk_init, label %un_enum_loop_go

un_inf_chk_init:
  %un_nat = load i32, ptr @g_sym_Nat, align 4
  %un_int = load i32, ptr @g_sym_Int, align 4
  %un_str = load i32, ptr @g_sym_STRING, align 4
  %un_real = load i32, ptr @g_sym_Real, align 4
  br label %un_inf_chk

un_inf_chk:
  %uis = phi i64 [ 0, %un_inf_chk_init ], [ %uis_n, %un_inf_next ]
  %uis_done = icmp sge i64 %uis, %unc
  br i1 %uis_done, label %un_enum_loop_go, label %un_inf_body

un_inf_body:
  %uisl = getelementptr inbounds ptr, ptr %uni, i64 %uis
  %uiel = load ptr, ptr %uisl, align 8
  %uielk = load i32, ptr %uiel, align 4
  %uiel_id = icmp eq i32 %uielk, 4
  br i1 %uiel_id, label %un_inf_sym, label %un_inf_next

un_inf_sym:
  %p_uis = getelementptr inbounds %AstNode, ptr %uiel, i32 0, i32 1
  %uis_s = load i32, ptr %p_uis, align 4
  %um0 = icmp eq i32 %uis_s, %un_nat
  %um1 = icmp eq i32 %uis_s, %un_int
  %um2 = icmp eq i32 %uis_s, %un_str
  %um3 = icmp eq i32 %uis_s, %un_real
  %um01 = or i1 %um0, %um1
  %um23 = or i1 %um2, %um3
  %um_inf = or i1 %um01, %um23
  br i1 %um_inf, label %fallback, label %un_inf_next

un_inf_next:
  %uis_n = add i64 %uis, 1
  br label %un_inf_chk

un_enum_loop_go:
  br label %un_enum_loop

un_enum_loop:
  %ui = phi i64 [ 0, %un_enum_loop_go ], [ %uni_next, %un_enum_next ]
  %un_found = phi i1 [ false, %un_enum_loop_go ], [ %un_found_n, %un_enum_next ]
  %udone = icmp sge i64 %ui, %unc
  br i1 %udone, label %un_enum_done, label %un_enum_body

un_enum_done:
  %un_res = zext i1 %un_found to i32
  ret i32 %un_res

un_enum_body:
  %uslot = getelementptr inbounds ptr, ptr %uni, i64 %ui
  %uset = load ptr, ptr %uslot, align 8
  %um = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %uset)
  %uerr = icmp slt i32 %um, 0
  br i1 %uerr, label %ret_err, label %un_enum_chk

un_enum_chk:
  %uhit = icmp ne i32 %um, 0
  %un_found_n = or i1 %un_found, %uhit
  br label %un_enum_next

un_enum_next:
  %uni_next = add i64 %ui, 1
  br label %un_enum_loop

do_subset_mem:
  ; elem_v \in SUBSET S  <=>  elem_v is a set and every x in elem_v satisfies x \in S
  %p_sub_c0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %sub_c0 = load ptr, ptr %p_sub_c0, align 8
  %etag5 = load i32, ptr %elem_v, align 4
  %is_s5 = icmp eq i32 %etag5, 4
  %is_iv5 = icmp eq i32 %etag5, 8
  %is_set5 = or i1 %is_s5, %is_iv5
  br i1 %is_set5, label %subset_loop_init, label %subset_val_false

subset_val_false:
  %svf_r = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %sub_c0)
  %svf_e = icmp slt i32 %svf_r, 0
  br i1 %svf_e, label %ret_err, label %ret_false

subset_loop_init:
  %elen_p = alloca i64, align 8
  %earr = call ptr @val_set_to_array(ptr %arena, ptr %elem_v, ptr %elen_p)
  %elen = load i64, ptr %elen_p, align 8
  %elen_inf = icmp slt i64 %elen, 0
  br i1 %elen_inf, label %subset_val_false, label %subset_chk_empty

subset_chk_empty:
  %elen_zero = icmp eq i64 %elen, 0
  br i1 %elen_zero, label %subset_val_true, label %subset_loop

subset_val_true:
  %svt_r = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %sub_c0)
  %svt_e = icmp slt i32 %svt_r, 0
  br i1 %svt_e, label %ret_err, label %ret_true

subset_loop:
  %si = phi i64 [ 0, %subset_chk_empty ], [ %sni, %subset_next ]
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
  %p_cup1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %cup1 = load ptr, ptr %p_cup1, align 8
  %mc0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cup0)
  %mc0_err = icmp slt i32 %mc0, 0
  br i1 %mc0_err, label %ret_err, label %cup_chk0

cup_chk0:
  %mc0_t = icmp ne i32 %mc0, 0
  br i1 %mc0_t, label %cup_val_rhs, label %cup_rhs

cup_val_rhs:
  %vc1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %cup1)
  %vc1_e = icmp slt i32 %vc1, 0
  br i1 %vc1_e, label %ret_err, label %ret_true

cup_rhs:
  %mc1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cup1)
  ret i32 %mc1

do_cap_mem:
  ; elem_v \in (A \cap B)  <=>  (elem_v \in A) && (elem_v \in B)
  %p_cap0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %cap0 = load ptr, ptr %p_cap0, align 8
  %p_cap1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %cap1 = load ptr, ptr %p_cap1, align 8
  %mk0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cap0)
  %mk0_err = icmp slt i32 %mk0, 0
  br i1 %mk0_err, label %ret_err, label %cap_chk0

cap_chk0:
  %mk0_f = icmp eq i32 %mk0, 0
  br i1 %mk0_f, label %cap_val_rhs, label %cap_rhs

cap_val_rhs:
  %vk1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %cap1)
  %vk1_e = icmp slt i32 %vk1, 0
  br i1 %vk1_e, label %ret_err, label %ret_false

cap_rhs:
  %mk1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %cap1)
  ret i32 %mk1

do_diff_mem:
  ; elem_v \in (A \ B)  <=>  (elem_v \in A) && !(elem_v \in B)
  %p_dif0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %dif0 = load ptr, ptr %p_dif0, align 8
  %p_dif1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %dif1 = load ptr, ptr %p_dif1, align 8
  %md0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %dif0)
  %md0_err = icmp slt i32 %md0, 0
  br i1 %md0_err, label %ret_err, label %diff_chk0

diff_chk0:
  %md0_f = icmp eq i32 %md0, 0
  br i1 %md0_f, label %diff_val_rhs, label %diff_rhs

diff_val_rhs:
  %vd1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %dif1)
  %vd1_e = icmp slt i32 %vd1, 0
  br i1 %vd1_e, label %ret_err, label %ret_false

diff_rhs:
  %md1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %dif1)
  %md1_err = icmp slt i32 %md1, 0
  br i1 %md1_err, label %ret_err, label %diff_inv

diff_inv:
  %md1_z = icmp eq i32 %md1, 0
  %md1_r = zext i1 %md1_z to i32
  ret i32 %md1_r

do_cross_mem:
  %cm_left_p = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %cm_left = load ptr, ptr %cm_left_p, align 8
  %cm_kind = load i32, ptr %cm_left, align 4
  %cm_bin = icmp eq i32 %cm_kind, 11
  %cm_op_p = getelementptr inbounds %AstNode, ptr %cm_left, i32 0, i32 1
  %cm_op = load i32, ptr %cm_op_p, align 4
  %cm_cross = icmp eq i32 %cm_op, 24
  %cm_flag_p = getelementptr inbounds %AstNode, ptr %cm_left, i32 0, i32 3
  %cm_flag = load i32, ptr %cm_flag_p, align 4
  %cm_group_bit = and i32 %cm_flag, 65536
  %cm_ungrouped = icmp eq i32 %cm_group_bit, 0
  %cm_nested = and i1 %cm_bin, %cm_cross
  %cm_flat = and i1 %cm_nested, %cm_ungrouped
  br i1 %cm_flat, label %fallback, label %cross_binary_mem
cross_binary_mem:
  ; elem_v \in A \X B: elem_v must be a 2-tuple (VAL_SEQ len 2) with elem[0] \in A and elem[1] \in B
  %p_c0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %p_c1 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %etag6 = load i32, ptr %elem_v, align 4
  %is_seq6 = icmp eq i32 %etag6, 5
  br i1 %is_seq6, label %cross_len, label %cross_val_both_false

cross_val_both_false:
  %cvb0 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %c0)
  %cvb0e = icmp slt i32 %cvb0, 0
  br i1 %cvb0e, label %ret_err, label %cross_val_c1_false

cross_val_c1_false:
  %cvb1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %c1)
  %cvb1e = icmp slt i32 %cvb1, 0
  br i1 %cvb1e, label %ret_err, label %ret_false

cross_len:
  %p_len6 = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %len6 = load i64, ptr %p_len6, align 8
  %eq2 = icmp eq i64 %len6, 2
  br i1 %eq2, label %cross_chk, label %cross_val_both_false

cross_chk:
  %p_dat6 = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %dat6 = load ptr, ptr %p_dat6, align 8
  %e0 = load ptr, ptr %dat6, align 8
  %p_e1 = getelementptr inbounds ptr, ptr %dat6, i64 1
  %e1 = load ptr, ptr %p_e1, align 8
  %m0 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %e0, ptr %c0)
  %err0 = icmp slt i32 %m0, 0
  br i1 %err0, label %ret_err, label %cross_chk1

cross_chk1:
  %ok0 = icmp ne i32 %m0, 0
  br i1 %ok0, label %cross_rhs, label %cross_val_c1_false

cross_rhs:
  %m1 = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %e1, ptr %c1)
  ret i32 %m1

chk_rec_set:
  ; elem_v \in [f1 : S1, ..., fk : Sk]
  %p_fitems = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %fitems = load ptr, ptr %p_fitems, align 8
  %p_fcnt = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %fcnt = load i64, ptr %p_fcnt, align 8
  %etag7 = load i32, ptr %elem_v, align 4
  %is_r7 = icmp eq i32 %etag7, 6
  %is_f7 = icmp eq i32 %etag7, 7
  %is_rf7 = or i1 %is_r7, %is_f7
  br i1 %is_rf7, label %rs_len, label %rs_val_all_false

rs_val_all_false:
  br label %rsv_loop

rsv_loop:
  %rsvi = phi i64 [ 0, %rs_val_all_false ], [ %rsvni, %rsv_next ]
  %rsv_done = icmp sge i64 %rsvi, %fcnt
  br i1 %rsv_done, label %ret_false, label %rsv_body

rsv_body:
  %rsv_sl = getelementptr inbounds ptr, ptr %fitems, i64 %rsvi
  %rsv_fn = load ptr, ptr %rsv_sl, align 8
  %p_rsv_fs = getelementptr inbounds %AstNode, ptr %rsv_fn, i32 0, i32 5
  %rsv_fs = load ptr, ptr %p_rsv_fs, align 8
  %rsv_r = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %rsv_fs)
  %rsv_e = icmp slt i32 %rsv_r, 0
  br i1 %rsv_e, label %ret_err, label %rsv_next

rsv_next:
  %rsvni = add i64 %rsvi, 1
  br label %rsv_loop

rs_len:
  %p_rlen = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %rlen = load i64, ptr %p_rlen, align 8
  %eq_len = icmp eq i64 %rlen, %fcnt
  br i1 %eq_len, label %rs_loop_init, label %rs_val_all_false

rs_loop_init:
  br label %rs_loop

rs_loop:
  %ri = phi i64 [ 0, %rs_loop_init ], [ %rni, %rs_next ]
  %rs_all_ok = phi i1 [ true, %rs_loop_init ], [ %rs_all_ok_n, %rs_next ]
  %rdone = icmp sge i64 %ri, %fcnt
  br i1 %rdone, label %rs_done_ret, label %rs_body

rs_done_ret:
  %rs_rv = zext i1 %rs_all_ok to i32
  ret i32 %rs_rv

rs_body:
  %fslot = getelementptr inbounds ptr, ptr %fitems, i64 %ri
  %fnode = load ptr, ptr %fslot, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %p_fset = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %fset = load ptr, ptr %p_fset, align 8
  %fval = call ptr @val_record_get_sym(ptr %elem_v, i32 %fsym)
  %fmissing = icmp eq ptr %fval, null
  br i1 %fmissing, label %rs_val_only, label %rs_chk_val

rs_val_only:
  %rmv = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %fset)
  %rmve = icmp slt i32 %rmv, 0
  br i1 %rmve, label %ret_err, label %rs_miss_next

rs_miss_next:
  br label %rs_next

rs_chk_val:
  %rm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %fval, ptr %fset)
  %rerr = icmp slt i32 %rm, 0
  br i1 %rerr, label %ret_err, label %rs_ok

rs_ok:
  %rb = icmp ne i32 %rm, 0
  %rs_ok_and = and i1 %rs_all_ok, %rb
  br label %rs_next

rs_next:
  %rs_all_ok_n = phi i1 [ false, %rs_miss_next ], [ %rs_ok_and, %rs_ok ]
  %rni = add i64 %ri, 1
  br label %rs_loop

chk_func_set:
  ; elem_v \in [D -> C]
  %p_dom_ast = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 5
  %dom_ast = load ptr, ptr %p_dom_ast, align 8
  %p_fcod_ast0 = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %fcod_ast0 = load ptr, ptr %p_fcod_ast0, align 8
  %etag8 = load i32, ptr %elem_v, align 4
  %is_sq8 = icmp eq i32 %etag8, 5
  %is_rc8 = icmp eq i32 %etag8, 6
  %is_fn8 = icmp eq i32 %etag8, 7
  %is_f1 = or i1 %is_sq8, %is_rc8
  %is_any_fn = or i1 %is_f1, %is_fn8
  br i1 %is_any_fn, label %fs_dom, label %fs_val_both_false

fs_val_both_false:
  %fvb0 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %dom_ast)
  %fvb0e = icmp slt i32 %fvb0, 0
  br i1 %fvb0e, label %ret_err, label %fs_val_cod_false

fs_val_cod_false:
  %fvb1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %fcod_ast0)
  %fvb1e = icmp slt i32 %fvb1, 0
  br i1 %fvb1e, label %ret_err, label %ret_false

fs_dom:
  %dom_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %dom_ast)
  %dom_err = icmp eq ptr %dom_v, null
  br i1 %dom_err, label %ret_err, label %fs_chk_dom

fs_chk_dom:
  ; Fast O(k) sorted-domain linear check when elem_v is VAL_FUNC (7) and dom_v is VAL_SET (4)
  %dv_tag = load i32, ptr %dom_v, align 4
  %dv_is_set = icmp eq i32 %dv_tag, 4
  %fast_fs = and i1 %is_fn8, %dv_is_set
  br i1 %fast_fs, label %fs_fast_len, label %fs_slow_dom

fs_fast_len:
  %p_flen_e = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %flen_e = load i64, ptr %p_flen_e, align 8
  %p_flen_d = getelementptr inbounds %Val, ptr %dom_v, i32 0, i32 3
  %flen_d = load i64, ptr %p_flen_d, align 8
  %flen_eq = icmp eq i64 %flen_e, %flen_d
  br i1 %flen_eq, label %fs_fast_chk_zero, label %fs_val_cod_false

fs_fast_chk_zero:
  %flen_z = icmp eq i64 %flen_e, 0
  br i1 %flen_z, label %fs_val_cod_true, label %fs_fast_init

fs_val_cod_true:
  %fvt1 = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %fcod_ast0)
  %fvt1e = icmp slt i32 %fvt1, 0
  br i1 %fvt1e, label %ret_err, label %ret_true

fs_fast_init:
  %p_fdat_e = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %fdat_e = load ptr, ptr %p_fdat_e, align 8
  %p_fdat_d = getelementptr inbounds %Val, ptr %dom_v, i32 0, i32 5
  %fdat_d = load ptr, ptr %p_fdat_d, align 8
  %p_fcod_ast = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %fcod_ast = load ptr, ptr %p_fcod_ast, align 8
  br label %fs_fast_loop

fs_fast_loop:
  %ffi = phi i64 [ 0, %fs_fast_init ], [ %ffni, %fs_fast_next ]
  %ffdone = icmp sge i64 %ffi, %flen_e
  br i1 %ffdone, label %ret_true, label %fs_fast_body

fs_fast_body:
  %ff_ent = getelementptr inbounds %KVEntry, ptr %fdat_e, i64 %ffi
  %ff_ek = load ptr, ptr %ff_ent, align 8
  %ff_dslot = getelementptr inbounds ptr, ptr %fdat_d, i64 %ffi
  %ff_dk = load ptr, ptr %ff_dslot, align 8
  %ff_keq = call i32 @val_eq(ptr %ff_ek, ptr %ff_dk)
  %ff_kok = icmp ne i32 %ff_keq, 0
  br i1 %ff_kok, label %fs_fast_val, label %fs_val_cod_false

fs_fast_val:
  %p_ff_ev = getelementptr inbounds %KVEntry, ptr %ff_ent, i32 0, i32 1
  %ff_ev = load ptr, ptr %p_ff_ev, align 8
  %ff_cm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %ff_ev, ptr %fcod_ast)
  %ff_cerr = icmp slt i32 %ff_cm, 0
  br i1 %ff_cerr, label %ret_err, label %fs_fast_vok

fs_fast_vok:
  %ff_cb = icmp ne i32 %ff_cm, 0
  br i1 %ff_cb, label %fs_fast_next, label %ret_false

fs_fast_next:
  %ffni = add i64 %ffi, 1
  br label %fs_fast_loop

fs_slow_dom:
  %actual_dom = call ptr @val_func_domain(ptr %arena, ptr %elem_v)
  %dom_eq = call i32 @val_eq(ptr %actual_dom, ptr %dom_v)
  %dom_ok = icmp ne i32 %dom_eq, 0
  br i1 %dom_ok, label %fs_cod_loop_init, label %fs_val_cod_false

fs_cod_loop_init:
  %dlen_p = alloca i64, align 8
  %darr = call ptr @val_set_to_array(ptr %arena, ptr %dom_v, ptr %dlen_p)
  %dlen = load i64, ptr %dlen_p, align 8
  %dlen_inf = icmp slt i64 %dlen, 0
  br i1 %dlen_inf, label %fs_err_inf, label %fs_cod_chk_zero

fs_cod_chk_zero:
  %dlen_z = icmp eq i64 %dlen, 0
  br i1 %dlen_z, label %fs_val_cod_true, label %fs_cod_loop_go

fs_err_inf:
  call ptr @eval_err(ptr @.str_err_infset, i32 0)
  ret i32 -1

fs_cod_loop_go:
  %p_cod_ast = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 6
  %cod_ast = load ptr, ptr %p_cod_ast, align 8
  br label %fs_loop

fs_loop:
  %fi = phi i64 [ 0, %fs_cod_loop_go ], [ %fni, %fs_next ]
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
  br i1 %is_seq_call, label %do_seq_mem, label %chk_call_user

chk_call_user:
  %p_cuc = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %cuc = load i64, ptr %p_cuc, align 8
  %cu_is1 = icmp eq i64 %cuc, 1
  br i1 %cu_is1, label %chk_call_user2, label %fallback

chk_call_user2:
  %cu_mod = load ptr, ptr %env, align 8
  %cu_op = call ptr @module_find_op(ptr %cu_mod, i32 %csym)
  %cu_has = icmp ne ptr %cu_op, null
  br i1 %cu_has, label %chk_call_user3, label %fallback

chk_call_user3:
  %p_cunp = getelementptr inbounds %AstNode, ptr %cu_op, i32 0, i32 9
  %cunp = load i64, ptr %p_cunp, align 8
  %cu_np1 = icmp eq i64 %cunp, 1
  %p_cub = getelementptr inbounds %AstNode, ptr %cu_op, i32 0, i32 5
  %cub = load ptr, ptr %p_cub, align 8
  %cu_bnn = icmp ne ptr %cub, null
  %cu_ok3 = and i1 %cu_np1, %cu_bnn
  br i1 %cu_ok3, label %chk_call_user4, label %fallback

chk_call_user4:
  %cubk = load i32, ptr %cub, align 4
  %cub_rs = icmp eq i32 %cubk, 31
  %cub_fs = icmp eq i32 %cubk, 35
  %cub_ap = icmp eq i32 %cubk, 40
  %cub_12 = or i1 %cub_rs, %cub_fs
  %cub_lazy = or i1 %cub_12, %cub_ap
  br i1 %cub_lazy, label %do_call_user_mem, label %fallback

do_call_user_mem:
  %p_cups = getelementptr inbounds %AstNode, ptr %cu_op, i32 0, i32 8
  %cups = load ptr, ptr %p_cups, align 8
  %cu_ps0 = load i32, ptr %cups, align 4
  %p_cua = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %cua = load ptr, ptr %p_cua, align 8
  %cu_a0 = load ptr, ptr %cua, align 8
  %cu_sb = alloca %SubstBinding, align 8
  store ptr %cu_a0, ptr %cu_sb, align 8
  %p_cusbe = getelementptr inbounds %SubstBinding, ptr %cu_sb, i32 0, i32 1
  store ptr %env, ptr %p_cusbe, align 8
  %cu_env = alloca %Env, align 8
  call void @env_push(ptr %cu_env, ptr %env, i32 %cu_ps0, ptr %cu_sb, i32 36)
  %cu_r = call i32 @eval_set_member_ast(ptr %arena, ptr %cu_env, ptr %elem_v, ptr %cub)
  ret i32 %cu_r

do_seq_mem:
  %p_ccnt = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 9
  %ccnt = load i64, ptr %p_ccnt, align 8
  %one_arg = icmp eq i64 %ccnt, 1
  br i1 %one_arg, label %seq_chk_tag, label %fallback

seq_chk_tag:
  %p_seq_citems = getelementptr inbounds %AstNode, ptr %set_node, i32 0, i32 8
  %seq_citems = load ptr, ptr %p_seq_citems, align 8
  %seq_elem_ast = load ptr, ptr %seq_citems, align 8
  %etag9 = load i32, ptr %elem_v, align 4
  %is_sq9 = icmp eq i32 %etag9, 5
  br i1 %is_sq9, label %seq_loop_init, label %seq_chk_empty_fn

seq_val_false:
  %sv9_r = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %seq_elem_ast)
  %sv9_e = icmp slt i32 %sv9_r, 0
  br i1 %sv9_e, label %ret_err, label %ret_false

seq_val_true:
  %sv9t_r = call i32 @eval_validate_set_ast(ptr %arena, ptr %env, ptr %seq_elem_ast)
  %sv9t_e = icmp slt i32 %sv9t_r, 0
  br i1 %sv9t_e, label %ret_err, label %ret_true

seq_chk_empty_fn:
  ; Empty VAL_FUNC or VAL_RECORD is equal to << >>
  %is_fn9 = icmp eq i32 %etag9, 7
  %is_rc9 = icmp eq i32 %etag9, 6
  %is_fr9 = or i1 %is_fn9, %is_rc9
  br i1 %is_fr9, label %seq_chk_zero, label %seq_val_false

seq_chk_zero:
  %p_zlen = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %zlen = load i64, ptr %p_zlen, align 8
  %is_z = icmp eq i64 %zlen, 0
  br i1 %is_z, label %seq_val_true, label %seq_chk_fn1n

seq_chk_fn1n:
  ; TLA+ sequence equivalence: VAL_FUNC with domain 1..zlen is a valid sequence
  br i1 %is_fn9, label %seq_fn_init, label %seq_val_false

seq_fn_init:
  %p_fndat = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %fndat = load ptr, ptr %p_fndat, align 8
  br label %seq_fn_loop

seq_fn_loop:
  %qfi = phi i64 [ 0, %seq_fn_init ], [ %qfni, %seq_fn_next ]
  %qfdone = icmp sge i64 %qfi, %zlen
  br i1 %qfdone, label %ret_true, label %seq_fn_body

seq_fn_body:
  %qfe = getelementptr inbounds %KVEntry, ptr %fndat, i64 %qfi
  %qfk = load ptr, ptr %qfe, align 8
  %qfkt = load i32, ptr %qfk, align 4
  %qfk_int = icmp eq i32 %qfkt, 1
  br i1 %qfk_int, label %seq_fn_idx, label %seq_val_false

seq_fn_idx:
  %p_qfka = getelementptr inbounds %Val, ptr %qfk, i32 0, i32 3
  %qfka = load i64, ptr %p_qfka, align 8
  %qf_exp = add i64 %qfi, 1
  %qf_ok = icmp eq i64 %qfka, %qf_exp
  br i1 %qf_ok, label %seq_fn_val, label %seq_val_false

seq_fn_val:
  %qfvp = getelementptr inbounds %KVEntry, ptr %qfe, i32 0, i32 1
  %qfv = load ptr, ptr %qfvp, align 8
  %qfm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %qfv, ptr %seq_elem_ast)
  %qfm_err = icmp slt i32 %qfm, 0
  br i1 %qfm_err, label %ret_err, label %seq_fn_chk

seq_fn_chk:
  %qfm_ok = icmp ne i32 %qfm, 0
  br i1 %qfm_ok, label %seq_fn_next, label %ret_false

seq_fn_next:
  %qfni = add i64 %qfi, 1
  br label %seq_fn_loop

seq_loop_init:
  %p_slen = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %slen = load i64, ptr %p_slen, align 8
  %slen_z = icmp eq i64 %slen, 0
  br i1 %slen_z, label %seq_val_true, label %seq_loop_go

seq_loop_go:
  %p_sdat = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %sdat = load ptr, ptr %p_sdat, align 8
  br label %seq_loop

seq_loop:
  %qi = phi i64 [ 0, %seq_loop_go ], [ %qni, %seq_next ]
  %qdone = icmp sge i64 %qi, %slen
  br i1 %qdone, label %ret_true, label %seq_body

seq_body:
  %qslot = getelementptr inbounds ptr, ptr %sdat, i64 %qi
  %qel = load ptr, ptr %qslot, align 8
  %qm = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %qel, ptr %seq_elem_ast)
  %qerr = icmp slt i32 %qm, 0
  br i1 %qerr, label %ret_err, label %seq_ok

seq_ok:
  %qb = icmp ne i32 %qm, 0
  br i1 %qb, label %seq_next, label %ret_false

seq_next:
  %qni = add i64 %qi, 1
  br label %seq_loop

chk_set_filter:
  %sf_n = call ptr @eval_unwrap_filter_ast(ptr %env, ptr %set_node)
  %sf_is_null = icmp eq ptr %sf_n, null
  br i1 %sf_is_null, label %fallback, label %sf_check_dom

sf_check_dom:
  %p_sf_bnd = getelementptr inbounds %AstNode, ptr %sf_n, i32 0, i32 5
  %sf_bnd = load ptr, ptr %p_sf_bnd, align 8
  %p_sf_pred = getelementptr inbounds %AstNode, ptr %sf_n, i32 0, i32 6
  %sf_pred = load ptr, ptr %p_sf_pred, align 8
  %p_sf_dom = getelementptr inbounds %AstNode, ptr %sf_bnd, i32 0, i32 5
  %sf_dom = load ptr, ptr %p_sf_dom, align 8
  %sf_in = call i32 @eval_set_member_ast(ptr %arena, ptr %env, ptr %elem_v, ptr %sf_dom)
  %sf_in_err = icmp slt i32 %sf_in, 0
  br i1 %sf_in_err, label %ret_err, label %sf_in_ok

sf_in_ok:
  %sf_in_b = icmp ne i32 %sf_in, 0
  br i1 %sf_in_b, label %sf_check_pred, label %ret_false

sf_check_pred:
  %p_sf_sym = getelementptr inbounds %AstNode, ptr %sf_bnd, i32 0, i32 1
  %sf_sym = load i32, ptr %p_sf_sym, align 4
  %sf_env = alloca %Env, align 8
  call void @env_push(ptr %sf_env, ptr %env, i32 %sf_sym, ptr %elem_v, i32 0)
  %sf_old = call ptr @loc_swap(i32 %sf_sym, ptr %elem_v)
  %sf_pv = call ptr @eval_expr(ptr %arena, ptr %sf_env, ptr %sf_pred)
  call void @loc_restore(i32 %sf_sym, ptr %sf_old)
  %sf_pv_null = icmp eq ptr %sf_pv, null
  br i1 %sf_pv_null, label %ret_err, label %sf_pv_bool

sf_pv_bool:
  %sf_ptag = load i32, ptr %sf_pv, align 4
  %sf_is_bool = icmp eq i32 %sf_ptag, 0
  br i1 %sf_is_bool, label %sf_pv_val, label %ret_err

sf_pv_val:
  %p_sf_pa = getelementptr inbounds %Val, ptr %sf_pv, i32 0, i32 3
  %sf_pa = load i64, ptr %p_sf_pa, align 8
  %sf_pt = icmp ne i64 %sf_pa, 0
  %sf_res = zext i1 %sf_pt to i32
  ret i32 %sf_res

fallback:
  %set_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %set_node)
  %sv_null = icmp eq ptr %set_v, null
  br i1 %sv_null, label %ret_err, label %do_contains

do_contains:
  %in_res = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %set_v, i32 0)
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
  %ss_rt = load i32, ptr %rhs, align 4
  %ss_ris4 = icmp eq i32 %ss_rt, 4
  %ss_ris8 = icmp eq i32 %ss_rt, 8
  %ss_rok = or i1 %ss_ris4, %ss_ris8
  br i1 %ss_rok, label %ss_lhs, label %ret_type_err

ss_lhs:
  %len_p = alloca i64, align 8
  %arr = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %len_p)
  %len = load i64, ptr %len_p, align 8
  %len_inf = icmp slt i64 %len, 0
  br i1 %len_inf, label %ret_neg_err, label %loop

ret_neg_err:
  %is_t = icmp eq i64 %len, -1
  %msg = select i1 %is_t, ptr @.str_err_type, ptr @.str_err_infset
  call ptr @eval_err(ptr %msg, i32 0)
  ret i32 -1

ret_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret i32 -1

loop:
  %i = phi i64 [ 0, %ss_lhs ], [ %ni, %next ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %ret_true, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %arr, i64 %i
  %el = load ptr, ptr %slot, align 8
  %in = call i32 @val_set_contains(ptr %rhs, ptr %el)
  %ss_ce = call i32 @val_take_cmp_err()
  %ss_has_ce = icmp ne i32 %ss_ce, 0
  br i1 %ss_has_ce, label %ret_cmp_err, label %chk_in

chk_in:
  %ok = icmp ne i32 %in, 0
  br i1 %ok, label %next, label %ret_false

ret_cmp_err:
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret i32 -1

next:
  %ni = add i64 %i, 1
  br label %loop

ret_true:
  ret i32 1

ret_false:
  ret i32 0
}

; =============================================================================
; Lazy Function & Lazy Set Helpers
; =============================================================================

define internal ptr @eval_lazy_func_domain(ptr %arena, ptr %lf) {
entry:
  %p_ndoms = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 3
  %ndoms = load i64, ptr %p_ndoms, align 8
  %p_dvals = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 2
  %dvals = load ptr, ptr %p_dvals, align 8
  %is_z = icmp sle i64 %ndoms, 0
  br i1 %is_z, label %ret_empty, label %chk_one

ret_empty:
  %es = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %es

chk_one:
  %is_1 = icmp eq i64 %ndoms, 1
  br i1 %is_1, label %chk_b0_single, label %multi_dom

chk_b0_single:
  %p_ast = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 0
  %ast = load ptr, ptr %p_ast, align 8
  %p_bs = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 8
  %bs = load ptr, ptr %p_bs, align 8
  %b0 = load ptr, ptr %bs, align 8
  %p_bfl = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 3
  %bfl = load i32, ptr %p_bfl, align 4
  %p_bvc = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 9
  %bvc = load i64, ptr %p_bvc, align 8
  %is_single_var = icmp sle i64 %bvc, 1
  %bfl_z = icmp eq i32 %bfl, 0
  %d0 = load ptr, ptr %dvals, align 8
  %ret_d0 = icmp ne i32 %bfl, 0
  %use_d0 = or i1 %ret_d0, %is_single_var
  br i1 %use_d0, label %ret_dom0, label %multi_dom

ret_dom0:
  ret ptr %d0

multi_dom:
  %p_astm = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 0
  %astm = load ptr, ptr %p_astm, align 8
  %p_bsm = getelementptr inbounds %AstNode, ptr %astm, i32 0, i32 8
  %bsm = load ptr, ptr %p_bsm, align 8
  ; Build flattened product across all domain factors
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  br label %md_loop

md_loop:
  %bi = phi i64 [ 0, %multi_dom ], [ %bni, %md_next ]
  %bdone = icmp sge i64 %bi, %ndoms
  br i1 %bdone, label %md_done, label %md_body

md_body:
  %bnode_p = getelementptr inbounds ptr, ptr %bsm, i64 %bi
  %bnode = load ptr, ptr %bnode_p, align 8
  %dv_p = getelementptr inbounds ptr, ptr %dvals, i64 %bi
  %dv = load ptr, ptr %dv_p, align 8
  %p_fl = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %is_tup = icmp ne i32 %fl, 0
  br i1 %is_tup, label %md_push1, label %md_chk_cnt

md_push1:
  call void @ptrvec_push(ptr %arena, ptr %vec, ptr %dv)
  br label %md_next

md_chk_cnt:
  %p_vc = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %vc_raw = load i64, ptr %p_vc, align 8
  %vc_pos = icmp sgt i64 %vc_raw, 0
  %vc = select i1 %vc_pos, i64 %vc_raw, i64 1
  br label %md_vloop

md_vloop:
  %vi = phi i64 [ 0, %md_chk_cnt ], [ %vni, %md_vnext ]
  %vdone = icmp sge i64 %vi, %vc
  br i1 %vdone, label %md_next, label %md_vnext

md_vnext:
  call void @ptrvec_push(ptr %arena, ptr %vec, ptr %dv)
  %vni = add i64 %vi, 1
  br label %md_vloop

md_next:
  %bni = add i64 %bi, 1
  br label %md_loop

md_done:
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %nfac = load i64, ptr %p_len, align 8
  %f0 = load ptr, ptr %items, align 8
  br label %fold_loop

fold_loop:
  %fi = phi i64 [ 1, %md_done ], [ %fni, %fold_next ]
  %acc = phi ptr [ %f0, %md_done ], [ %nacc, %fold_next ]
  %fdone = icmp sge i64 %fi, %nfac
  br i1 %fdone, label %fold_ret, label %fold_step

fold_step:
  %fp_i = getelementptr inbounds ptr, ptr %items, i64 %fi
  %f_i = load ptr, ptr %fp_i, align 8
  %is_gt1 = icmp sgt i64 %fi, 1
  %nacc = call ptr @eval_set_cross(ptr %arena, ptr %acc, ptr %f_i, i1 %is_gt1)
  %nacc_n = icmp eq ptr %nacc, null
  br i1 %nacc_n, label %ret_null, label %fold_next

fold_next:
  %fni = add i64 %fi, 1
  br label %fold_loop

fold_ret:
  ret ptr %acc

ret_null:
  ret ptr null
}

define internal ptr @eval_materialize_func_node(ptr %arena, ptr %env, ptr %node, i32 %line) {
entry:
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

ret_null:
  ret ptr null

fd_done:
  %fd_items = load ptr, ptr %fd_kv, align 8
  %p_fdl = getelementptr inbounds %KVVec, ptr %fd_kv, i32 0, i32 1
  %fdl = load i64, ptr %p_fdl, align 8
  %fd_pos = icmp sgt i64 %fdl, 0
  br i1 %fd_pos, label %fd_chk_seq, label %fd_mk_func

fd_chk_seq:
  %fdi_s = phi i64 [ 0, %fd_done ], [ %fdi_sn, %fd_chk_seq_next ]
  %fds_done = icmp sge i64 %fdi_s, %fdl
  br i1 %fds_done, label %fd_mk_seq, label %fd_chk_seq_body

fd_chk_seq_body:
  %fdkv = getelementptr inbounds %KVEntry, ptr %fd_items, i64 %fdi_s
  %fdk = load ptr, ptr %fdkv, align 8
  %fdkt = load i32, ptr %fdk, align 4
  %fdk_int = icmp eq i32 %fdkt, 1
  br i1 %fdk_int, label %fd_chk_seq_idx, label %fd_mk_func

fd_chk_seq_idx:
  %p_fdka = getelementptr inbounds %Val, ptr %fdk, i32 0, i32 3
  %fdka = load i64, ptr %p_fdka, align 8
  %fd_exp = add i64 %fdi_s, 1
  %fd_ok = icmp eq i64 %fdka, %fd_exp
  br i1 %fd_ok, label %fd_chk_seq_next, label %fd_mk_func

fd_chk_seq_next:
  %fdi_sn = add i64 %fdi_s, 1
  br label %fd_chk_seq

fd_mk_seq:
  %fds_bytes = shl i64 %fdl, 3
  %fds_arr = call ptr @arena_alloc(ptr %arena, i64 %fds_bytes)
  br label %fd_copy_seq

fd_copy_seq:
  %fci = phi i64 [ 0, %fd_mk_seq ], [ %fcni, %fd_copy_seq_body ]
  %fcdone = icmp sge i64 %fci, %fdl
  br i1 %fcdone, label %fd_ret_seq, label %fd_copy_seq_body

fd_copy_seq_body:
  %fckv = getelementptr inbounds %KVEntry, ptr %fd_items, i64 %fci
  %fcvp = getelementptr inbounds %KVEntry, ptr %fckv, i32 0, i32 1
  %fcv = load ptr, ptr %fcvp, align 8
  %fcsp = getelementptr inbounds ptr, ptr %fds_arr, i64 %fci
  store ptr %fcv, ptr %fcsp, align 8
  %fcni = add i64 %fci, 1
  br label %fd_copy_seq

fd_ret_seq:
  %rv_fds = call ptr @val_make_seq(ptr %arena, ptr %fds_arr, i64 %fdl)
  ret ptr %rv_fds

fd_mk_func:
  %rv_fd = call ptr @val_make_func(ptr %arena, ptr %fd_items, i64 %fdl)
  %fd_null = icmp eq ptr %rv_fd, null
  br i1 %fd_null, label %fd_cmp_err, label %fd_ret_ok

fd_cmp_err:
  %fd_ce = call i32 @val_take_cmp_err()
  %fdc_e = call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret ptr %fdc_e

fd_ret_ok:
  ret ptr %rv_fd
}

define internal i32 @eval_val_has_lazy_func(ptr %v) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_0, label %chk_tag

chk_tag:
  %tag = load i32, ptr %v, align 4
  %is_lf = icmp eq i32 %tag, 9
  br i1 %is_lf, label %ret_1, label %chk_fl

chk_fl:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %has_lzy = and i32 %fl, 16
  %hl_b = icmp ne i32 %has_lzy, 0
  br i1 %hl_b, label %dispatch, label %ret_0

dispatch:
  switch i32 %tag, label %ret_0 [
    i32 4, label %scan_arr
    i32 5, label %scan_arr
    i32 6, label %scan_kv
    i32 7, label %scan_kv
  ]

scan_arr:
  %p_alen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %alen = load i64, ptr %p_alen, align 8
  %p_adat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %adat = load ptr, ptr %p_adat, align 8
  br label %sa_loop

sa_loop:
  %ai = phi i64 [ 0, %scan_arr ], [ %ani, %sa_next ]
  %adone = icmp sge i64 %ai, %alen
  br i1 %adone, label %ret_0, label %sa_body

sa_body:
  %aslot = getelementptr inbounds ptr, ptr %adat, i64 %ai
  %ael = load ptr, ptr %aslot, align 8
  %ar = call i32 @eval_val_has_lazy_func(ptr %ael)
  %ah = icmp ne i32 %ar, 0
  br i1 %ah, label %ret_1, label %sa_next

sa_next:
  %ani = add i64 %ai, 1
  br label %sa_loop

scan_kv:
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %p_kdat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %kdat = load ptr, ptr %p_kdat, align 8
  br label %sk_loop

sk_loop:
  %ki = phi i64 [ 0, %scan_kv ], [ %kni, %sk_next ]
  %kdone = icmp sge i64 %ki, %klen
  br i1 %kdone, label %ret_0, label %sk_body

sk_body:
  %skv = getelementptr inbounds %KVEntry, ptr %kdat, i64 %ki
  %sk_p = getelementptr inbounds %KVEntry, ptr %skv, i32 0, i32 0
  %sv_p = getelementptr inbounds %KVEntry, ptr %skv, i32 0, i32 1
  %sk = load ptr, ptr %sk_p, align 8
  %sv = load ptr, ptr %sv_p, align 8
  %kr = call i32 @eval_val_has_lazy_func(ptr %sk)
  %kh = icmp ne i32 %kr, 0
  br i1 %kh, label %ret_1, label %sk_val

sk_val:
  %vr = call i32 @eval_val_has_lazy_func(ptr %sv)
  %vh = icmp ne i32 %vr, 0
  br i1 %vh, label %ret_1, label %sk_next

sk_next:
  %kni = add i64 %ki, 1
  br label %sk_loop

ret_1:
  ret i32 1

ret_0:
  ret i32 0
}

define internal ptr @eval_force_val(ptr %arena, ptr %v, i32 %line) {
entry:
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_null, label %chk_fast

ret_null:
  ret ptr null

chk_fast:
  %tag = load i32, ptr %v, align 4
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %fl_bits = and i32 %fl, 56
  %has_bits = icmp ne i32 %fl_bits, 0
  %is_9 = icmp eq i32 %tag, 9
  %is_10 = icmp eq i32 %tag, 10
  %is_lzy_t = or i1 %is_9, %is_10
  %need_work = or i1 %has_bits, %is_lzy_t
  br i1 %need_work, label %dispatch, label %ret_v

ret_v:
  ret ptr %v

dispatch:
  switch i32 %tag, label %chk_inf_iv [
    i32 9,  label %force_lf
    i32 10, label %err_inf
    i32 4,  label %force_arr
    i32 5,  label %force_arr
    i32 6,  label %force_kv
    i32 7,  label %force_kv
  ]

chk_inf_iv:
  %is_iv = icmp eq i32 %tag, 8
  %is_inf_bit = and i32 %fl, 8
  %inf_nz = icmp ne i32 %is_inf_bit, 0
  %both_inf = and i1 %is_iv, %inf_nz
  br i1 %both_inf, label %err_inf, label %ret_v

err_inf:
  call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret ptr null

force_lf:
  %p_lfp = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %lf = load ptr, ptr %p_lfp, align 8
  %p_mc = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 4
  %mc = load ptr, ptr %p_mc, align 8
  %has_mc = icmp ne ptr %mc, null
  br i1 %has_mc, label %ret_mc, label %force_lf_chk_inf

ret_mc:
  ret ptr %mc

force_lf_chk_inf:
  %p_inf = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 5
  %is_inf = load i32, ptr %p_inf, align 4
  %inf_b = icmp ne i32 %is_inf, 0
  br i1 %inf_b, label %err_inf, label %force_lf_mat

force_lf_mat:
  %p_ast = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 0
  %ast = load ptr, ptr %p_ast, align 8
  %p_cenv = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 1
  %cenv = load ptr, ptr %p_cenv, align 8
  %p_ln = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 6
  %lfln = load i32, ptr %p_ln, align 4
  %has_ln = icmp ne i32 %line, 0
  %use_ln = select i1 %has_ln, i32 %line, i32 %lfln
  %mat = call ptr @eval_materialize_func_node(ptr %arena, ptr %cenv, ptr %ast, i32 %use_ln)
  %mat_null = icmp eq ptr %mat, null
  br i1 %mat_null, label %ret_null, label %save_mc

save_mc:
  store ptr %mat, ptr %p_mc, align 8
  ret ptr %mat

force_arr:
  %p_alen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %alen = load i64, ptr %p_alen, align 8
  %a_empty = icmp sle i64 %alen, 0
  br i1 %a_empty, label %ret_v, label %force_arr_alloc

force_arr_alloc:
  %p_adat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %adat = load ptr, ptr %p_adat, align 8
  %abytes = shl i64 %alen, 3
  %nbuf = call ptr @arena_alloc(ptr %arena, i64 %abytes)
  br label %fa_loop

fa_loop:
  %ai = phi i64 [ 0, %force_arr_alloc ], [ %ani, %fa_next ]
  %adone = icmp sge i64 %ai, %alen
  br i1 %adone, label %fa_done, label %fa_body

fa_body:
  %aslot = getelementptr inbounds ptr, ptr %adat, i64 %ai
  %ael = load ptr, ptr %aslot, align 8
  %afel = call ptr @eval_force_val(ptr %arena, ptr %ael, i32 %line)
  %af_null = icmp eq ptr %afel, null
  br i1 %af_null, label %ret_null, label %fa_next

fa_next:
  %dslot = getelementptr inbounds ptr, ptr %nbuf, i64 %ai
  store ptr %afel, ptr %dslot, align 8
  %ani = add i64 %ai, 1
  br label %fa_loop

fa_done:
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %fa_mk_set, label %fa_mk_seq

fa_mk_set:
  %ns = call ptr @val_make_set(ptr %arena, ptr %nbuf, i64 %alen)
  %ns_n = icmp eq ptr %ns, null
  br i1 %ns_n, label %fa_cmp_err, label %fa_ret_ns

fa_cmp_err:
  %fce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret ptr null

fa_ret_ns:
  ret ptr %ns

fa_mk_seq:
  %nq = call ptr @val_make_seq(ptr %arena, ptr %nbuf, i64 %alen)
  ret ptr %nq

force_kv:
  %p_klen = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %k_empty = icmp sle i64 %klen, 0
  br i1 %k_empty, label %ret_v, label %force_kv_alloc

force_kv_alloc:
  %p_kdat = getelementptr inbounds %Val, ptr %v, i32 0, i32 5
  %kdat = load ptr, ptr %p_kdat, align 8
  %kbytes = shl i64 %klen, 4
  %nkbuf = call ptr @arena_alloc(ptr %arena, i64 %kbytes)
  br label %fk_loop

fk_loop:
  %ki = phi i64 [ 0, %force_kv_alloc ], [ %kni, %fk_next ]
  %kdone = icmp sge i64 %ki, %klen
  br i1 %kdone, label %fk_done, label %fk_body

fk_body:
  %skv = getelementptr inbounds %KVEntry, ptr %kdat, i64 %ki
  %sk_p = getelementptr inbounds %KVEntry, ptr %skv, i32 0, i32 0
  %sv_p = getelementptr inbounds %KVEntry, ptr %skv, i32 0, i32 1
  %sk = load ptr, ptr %sk_p, align 8
  %sv = load ptr, ptr %sv_p, align 8
  %fsk = call ptr @eval_force_val(ptr %arena, ptr %sk, i32 %line)
  %fsk_n = icmp eq ptr %fsk, null
  br i1 %fsk_n, label %ret_null, label %fk_val

fk_val:
  %fsv = call ptr @eval_force_val(ptr %arena, ptr %sv, i32 %line)
  %fsv_n = icmp eq ptr %fsv, null
  br i1 %fsv_n, label %ret_null, label %fk_next

fk_next:
  %dkv = getelementptr inbounds %KVEntry, ptr %nkbuf, i64 %ki
  %dk_p = getelementptr inbounds %KVEntry, ptr %dkv, i32 0, i32 0
  %dv_p = getelementptr inbounds %KVEntry, ptr %dkv, i32 0, i32 1
  store ptr %fsk, ptr %dk_p, align 8
  store ptr %fsv, ptr %dv_p, align 8
  %kni = add i64 %ki, 1
  br label %fk_loop

fk_done:
  %is_rec = icmp eq i32 %tag, 6
  br i1 %is_rec, label %fk_mk_rec, label %fk_mk_func

fk_mk_rec:
  %nr = call ptr @val_make_record(ptr %arena, ptr %nkbuf, i64 %klen)
  ret ptr %nr

fk_mk_func:
  %nf = call ptr @val_make_func(ptr %arena, ptr %nkbuf, i64 %klen)
  %nf_n = icmp eq ptr %nf, null
  br i1 %nf_n, label %fa_cmp_err, label %fk_ret_nf

fk_ret_nf:
  ret ptr %nf
}

define internal ptr @eval_lazy_func_apply(ptr %arena, ptr %fn_v, ptr %key_v, i32 %line, i32 %keep_lazy) {
entry:
  %cenv_kl = alloca %Env, align 8
  %p_lfp = getelementptr inbounds %Val, ptr %fn_v, i32 0, i32 5
  %lf = load ptr, ptr %p_lfp, align 8
  %p_ast = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 0
  %ast = load ptr, ptr %p_ast, align 8
  %p_cenv = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 1
  %cenv_raw = load ptr, ptr %p_cenv, align 8
  %has_kl = icmp ne i32 %keep_lazy, 0
  br i1 %has_kl, label %kl_copy_cenv, label %kl_cenv_done

kl_copy_cenv:
  call ptr @rt_memcpy(ptr %cenv_kl, ptr %cenv_raw, i64 48)
  %p_ckl_fl = getelementptr inbounds %Env, ptr %cenv_kl, i32 0, i32 6
  %ckl_fl0 = load i32, ptr %p_ckl_fl, align 4
  %ckl_fl1 = or i32 %ckl_fl0, 512
  store i32 %ckl_fl1, ptr %p_ckl_fl, align 4
  br label %kl_cenv_done

kl_cenv_done:
  %cenv = phi ptr [ %cenv_raw, %entry ], [ %cenv_kl, %kl_copy_cenv ]
  %p_dvals = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 2
  %dvals = load ptr, ptr %p_dvals, align 8
  %p_ndoms = getelementptr inbounds %LazyFuncObj, ptr %lf, i32 0, i32 3
  %ndoms = load i64, ptr %p_ndoms, align 8
  %p_body = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %p_bs = getelementptr inbounds %AstNode, ptr %ast, i32 0, i32 8
  %bs = load ptr, ptr %p_bs, align 8
  %is_1b = icmp eq i64 %ndoms, 1
  br i1 %is_1b, label %chk_single_b, label %multi_init

chk_single_b:
  %b0 = load ptr, ptr %bs, align 8
  %p_b0fl = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 3
  %b0fl = load i32, ptr %p_b0fl, align 4
  %p_b0vc = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 9
  %b0vc = load i64, ptr %p_b0vc, align 8
  %b0fl_t = and i32 %b0fl, 8
  %b0_nt = icmp eq i32 %b0fl_t, 0
  %b0_1v = icmp sle i64 %b0vc, 1
  %b0_fast = and i1 %b0_nt, %b0_1v
  br i1 %b0_fast, label %fast_1v, label %multi_init

fast_1v:
  %dom0 = load ptr, ptr %dvals, align 8
  %in0 = call i32 @eval_val_in(ptr %arena, ptr %key_v, ptr %dom0, i32 %line)
  %in0_err = icmp slt i32 %in0, 0
  br i1 %in0_err, label %ret_null, label %fast_1v_chk

fast_1v_chk:
  %in0_ok = icmp eq i32 %in0, 1
  br i1 %in0_ok, label %fast_1v_bind, label %off_dom

fast_1v_bind:
  %p_sym0 = getelementptr inbounds %AstNode, ptr %b0, i32 0, i32 1
  %sym0 = load i32, ptr %p_sym0, align 4
  %nenv0 = alloca %Env, align 8
  call void @env_push(ptr %nenv0, ptr %cenv, i32 %sym0, ptr %key_v, i32 0)
  %res0 = call ptr @eval_expr(ptr %arena, ptr %nenv0, ptr %body)
  ret ptr %res0

multi_init:
  ; If ndoms == 1 and tuple destructuring (b0fl != 0), key_v is the tuple element itself
  br i1 %is_1b, label %chk_1tup, label %multi_seq

chk_1tup:
  %b0m = load ptr, ptr %bs, align 8
  %p_b0mfl = getelementptr inbounds %AstNode, ptr %b0m, i32 0, i32 3
  %b0mfl = load i32, ptr %p_b0mfl, align 4
  %b0mfl_t = and i32 %b0mfl, 8
  %is_tup_pat = icmp ne i32 %b0mfl_t, 0
  br i1 %is_tup_pat, label %do_1tup, label %multi_seq

do_1tup:
  %dom0t = load ptr, ptr %dvals, align 8
  %in0t = call i32 @eval_val_in(ptr %arena, ptr %key_v, ptr %dom0t, i32 %line)
  %in0t_err = icmp slt i32 %in0t, 0
  br i1 %in0t_err, label %ret_null, label %do_1tup_chk

do_1tup_chk:
  %in0t_ok = icmp eq i32 %in0t, 1
  br i1 %in0t_ok, label %do_1tup_sq, label %off_dom

do_1tup_sq:
  %ksq = call ptr @val_as_seq(ptr %arena, ptr %key_v)
  %ksq_n = icmp eq ptr %ksq, null
  br i1 %ksq_n, label %off_dom, label %do_1tup_bind

do_1tup_bind:
  %p_klen = getelementptr inbounds %Val, ptr %ksq, i32 0, i32 3
  %klen = load i64, ptr %p_klen, align 8
  %p_b0mvc = getelementptr inbounds %AstNode, ptr %b0m, i32 0, i32 9
  %b0mvc = load i64, ptr %p_b0mvc, align 8
  %len_eq = icmp eq i64 %klen, %b0mvc
  br i1 %len_eq, label %do_1tup_loop_init, label %off_dom

do_1tup_loop_init:
  %p_kdat = getelementptr inbounds %Val, ptr %ksq, i32 0, i32 5
  %kdat = load ptr, ptr %p_kdat, align 8
  %p_tids = getelementptr inbounds %AstNode, ptr %b0m, i32 0, i32 8
  %tids = load ptr, ptr %p_tids, align 8
  br label %do_1tup_loop

do_1tup_loop:
  %ti = phi i64 [ 0, %do_1tup_loop_init ], [ %tni, %do_1tup_step ]
  %tenv = phi ptr [ %cenv, %do_1tup_loop_init ], [ %ntenv, %do_1tup_step ]
  %tdone = icmp sge i64 %ti, %b0mvc
  br i1 %tdone, label %do_1tup_eval, label %do_1tup_step

do_1tup_step:
  %tid_p = getelementptr inbounds i32, ptr %tids, i64 %ti
  %tsym = load i32, ptr %tid_p, align 4
  %kel_p = getelementptr inbounds ptr, ptr %kdat, i64 %ti
  %kel = load ptr, ptr %kel_p, align 8
  %ntenv = call ptr @arena_alloc(ptr %arena, i64 48)
  call void @env_push(ptr %ntenv, ptr %tenv, i32 %tsym, ptr %kel, i32 0)
  %tni = add i64 %ti, 1
  br label %do_1tup_loop

do_1tup_eval:
  %res_t = call ptr @eval_expr(ptr %arena, ptr %tenv, ptr %body)
  ret ptr %res_t

multi_seq:
  %msq = call ptr @val_as_seq(ptr %arena, ptr %key_v)
  %msq_n = icmp eq ptr %msq, null
  br i1 %msq_n, label %off_dom, label %ms_init

ms_init:
  %p_mlen = getelementptr inbounds %Val, ptr %msq, i32 0, i32 3
  %mlen = load i64, ptr %p_mlen, align 8
  %p_mdat = getelementptr inbounds %Val, ptr %msq, i32 0, i32 5
  %mdat = load ptr, ptr %p_mdat, align 8
  br label %ms_bloop

ms_bloop:
  %mbi = phi i64 [ 0, %ms_init ], [ %mbni, %ms_bnext ]
  %mki = phi i64 [ 0, %ms_init ], [ %mkni, %ms_bnext ]
  %menv = phi ptr [ %cenv, %ms_init ], [ %nmenv, %ms_bnext ]
  %mdone = icmp sge i64 %mbi, %ndoms
  br i1 %mdone, label %ms_chk_len, label %ms_bbody

ms_chk_len:
  %all_used = icmp eq i64 %mki, %mlen
  br i1 %all_used, label %ms_eval, label %off_dom

ms_eval:
  %mres = call ptr @eval_expr(ptr %arena, ptr %menv, ptr %body)
  ret ptr %mres

ms_bbody:
  %mb_p = getelementptr inbounds ptr, ptr %bs, i64 %mbi
  %mb = load ptr, ptr %mb_p, align 8
  %mdom_p = getelementptr inbounds ptr, ptr %dvals, i64 %mbi
  %mdom = load ptr, ptr %mdom_p, align 8
  %p_mbfl = getelementptr inbounds %AstNode, ptr %mb, i32 0, i32 3
  %mbfl = load i32, ptr %p_mbfl, align 4
  %mbfl_t = and i32 %mbfl, 8
  %mb_istup = icmp ne i32 %mbfl_t, 0
  br i1 %mb_istup, label %ms_tup_b, label %ms_var_b

ms_tup_b:
  %has_k = icmp slt i64 %mki, %mlen
  br i1 %has_k, label %ms_tup_in, label %off_dom

ms_tup_in:
  %mtel_p = getelementptr inbounds ptr, ptr %mdat, i64 %mki
  %mtel = load ptr, ptr %mtel_p, align 8
  %mt_in = call i32 @eval_val_in(ptr %arena, ptr %mtel, ptr %mdom, i32 %line)
  %mt_err = icmp slt i32 %mt_in, 0
  br i1 %mt_err, label %ret_null, label %ms_tup_ok

ms_tup_ok:
  %mt_hit = icmp eq i32 %mt_in, 1
  br i1 %mt_hit, label %ms_tup_ds, label %off_dom

ms_tup_ds:
  %mtsq = call ptr @val_as_seq(ptr %arena, ptr %mtel)
  %mtsq_n = icmp eq ptr %mtsq, null
  br i1 %mtsq_n, label %off_dom, label %ms_tup_ds2

ms_tup_ds2:
  %p_mtsql = getelementptr inbounds %Val, ptr %mtsq, i32 0, i32 3
  %mtsql = load i64, ptr %p_mtsql, align 8
  %p_mbvc_t = getelementptr inbounds %AstNode, ptr %mb, i32 0, i32 9
  %mbvc_t = load i64, ptr %p_mbvc_t, align 8
  %mt_leq = icmp eq i64 %mtsql, %mbvc_t
  br i1 %mt_leq, label %ms_tup_loop_init, label %off_dom

ms_tup_loop_init:
  %p_mtids = getelementptr inbounds %AstNode, ptr %mb, i32 0, i32 8
  %mtids = load ptr, ptr %p_mtids, align 8
  %p_mtsqd = getelementptr inbounds %Val, ptr %mtsq, i32 0, i32 5
  %mtsqd = load ptr, ptr %p_mtsqd, align 8
  br label %ms_tup_loop

ms_tup_loop:
  %mti = phi i64 [ 0, %ms_tup_loop_init ], [ %mtni, %ms_tup_step ]
  %mtenv = phi ptr [ %menv, %ms_tup_loop_init ], [ %nmtenv, %ms_tup_step ]
  %mtdone = icmp sge i64 %mti, %mbvc_t
  br i1 %mtdone, label %ms_tup_finish, label %ms_tup_step

ms_tup_step:
  %mtid_p = getelementptr inbounds i32, ptr %mtids, i64 %mti
  %mtsym = load i32, ptr %mtid_p, align 4
  %mtel_i_p = getelementptr inbounds ptr, ptr %mtsqd, i64 %mti
  %mtel_i = load ptr, ptr %mtel_i_p, align 8
  %nmtenv = call ptr @arena_alloc(ptr %arena, i64 48)
  call void @env_push(ptr %nmtenv, ptr %mtenv, i32 %mtsym, ptr %mtel_i, i32 0)
  %mtni = add i64 %mti, 1
  br label %ms_tup_loop

ms_tup_finish:
  %mkni_t = add i64 %mki, 1
  br label %ms_bnext

ms_var_b:
  %p_mbvc = getelementptr inbounds %AstNode, ptr %mb, i32 0, i32 9
  %mbvc_raw = load i64, ptr %p_mbvc, align 8
  %mbvc_pos = icmp sgt i64 %mbvc_raw, 0
  %mbvc = select i1 %mbvc_pos, i64 %mbvc_raw, i64 1
  %p_mids = getelementptr inbounds %AstNode, ptr %mb, i32 0, i32 8
  %mids = load ptr, ptr %p_mids, align 8
  br label %ms_vloop

ms_vloop:
  %mvi = phi i64 [ 0, %ms_var_b ], [ %mvni, %ms_vnext ]
  %mvki = phi i64 [ %mki, %ms_var_b ], [ %mvkni, %ms_vnext ]
  %mvenv = phi ptr [ %menv, %ms_var_b ], [ %nmvenv, %ms_vnext ]
  %mvdone = icmp sge i64 %mvi, %mbvc
  br i1 %mvdone, label %ms_bnext, label %ms_vbody

ms_vbody:
  %mv_hask = icmp slt i64 %mvki, %mlen
  br i1 %mv_hask, label %ms_v_in, label %off_dom

ms_v_in:
  %mvel_p = getelementptr inbounds ptr, ptr %mdat, i64 %mvki
  %mvel = load ptr, ptr %mvel_p, align 8
  %mv_in = call i32 @eval_val_in(ptr %arena, ptr %mvel, ptr %mdom, i32 %line)
  %mv_err = icmp slt i32 %mv_in, 0
  br i1 %mv_err, label %ret_null, label %ms_v_ok

ms_v_ok:
  %mv_hit = icmp eq i32 %mv_in, 1
  br i1 %mv_hit, label %ms_v_sym, label %off_dom

ms_v_sym:
  %mv_1 = icmp sle i64 %mbvc_raw, 1
  br i1 %mv_1, label %ms_v_sym0, label %ms_v_symi

ms_v_sym0:
  %p_mbsym0 = getelementptr inbounds %AstNode, ptr %mb, i32 0, i32 1
  %mbsym0 = load i32, ptr %p_mbsym0, align 4
  br label %ms_vnext

ms_v_symi:
  %mvid_p = getelementptr inbounds i32, ptr %mids, i64 %mvi
  %mvsym = load i32, ptr %mvid_p, align 4
  br label %ms_vnext

ms_vnext:
  %vsym = phi i32 [ %mbsym0, %ms_v_sym0 ], [ %mvsym, %ms_v_symi ]
  %nmvenv = call ptr @arena_alloc(ptr %arena, i64 48)
  call void @env_push(ptr %nmvenv, ptr %mvenv, i32 %vsym, ptr %mvel, i32 0)
  %mvni = add i64 %mvi, 1
  %mvkni = add i64 %mvki, 1
  br label %ms_vloop

ms_bnext:
  %mkni = phi i64 [ %mkni_t, %ms_tup_finish ], [ %mvki, %ms_vloop ]
  %nmenv = phi ptr [ %mtenv, %ms_tup_finish ], [ %mvenv, %ms_vloop ]
  %mbni = add i64 %mbi, 1
  br label %ms_bloop

off_dom:
  call ptr @eval_err(ptr @.str_err_domain, i32 %line)
  ret ptr null

ret_null:
  ret ptr null
}

define internal i32 @eval_val_eq_force(ptr %arena, ptr %lv, ptr %rv, i32 %line) {
entry:
  %lt = load i32, ptr %lv, align 4
  %rt = load i32, ptr %rv, align 4
  %p_lfl = getelementptr inbounds %Val, ptr %lv, i32 0, i32 1
  %lfl = load i32, ptr %p_lfl, align 4
  %p_rfl = getelementptr inbounds %Val, ptr %rv, i32 0, i32 1
  %rfl = load i32, ptr %p_rfl, align 4
  ; Quick length/cardinality mismatch check without forcing lazy elements
  %l_s4 = icmp eq i32 %lt, 4
  %r_s4 = icmp eq i32 %rt, 4
  %both_4 = and i1 %l_s4, %r_s4
  br i1 %both_4, label %chk_len, label %chk_5

chk_5:
  %l_f5 = icmp eq i32 %lt, 5
  %l_f6 = icmp eq i32 %lt, 6
  %l_f7 = icmp eq i32 %lt, 7
  %l_f56 = or i1 %l_f5, %l_f6
  %l_fn = or i1 %l_f56, %l_f7
  %r_f5 = icmp eq i32 %rt, 5
  %r_f6 = icmp eq i32 %rt, 6
  %r_f7 = icmp eq i32 %rt, 7
  %r_f56 = or i1 %r_f5, %r_f6
  %r_fn = or i1 %r_f56, %r_f7
  %both_fn = and i1 %l_fn, %r_fn
  br i1 %both_fn, label %chk_len, label %chk_force

chk_len:
  %p_la = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %la = load i64, ptr %p_la, align 8
  %p_ra = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %ra = load i64, ptr %p_ra, align 8
  %len_ne = icmp ne i64 %la, %ra
  br i1 %len_ne, label %ret_0, label %chk_force

chk_force:
  %l_10 = icmp eq i32 %lt, 10
  %r_10 = icmp eq i32 %rt, 10
  %any_10 = or i1 %l_10, %r_10
  %l_8 = icmp eq i32 %lt, 8
  %r_8 = icmp eq i32 %rt, 8
  %l_inf8 = and i32 %lfl, 8
  %r_inf8 = and i32 %rfl, 8
  %l_inf8_b = icmp ne i32 %l_inf8, 0
  %r_inf8_b = icmp ne i32 %r_inf8, 0
  %li8 = and i1 %l_8, %l_inf8_b
  %ri8 = and i1 %r_8, %r_inf8_b
  %any_inf8 = or i1 %li8, %ri8
  %is_inf_set = or i1 %any_10, %any_inf8
  br i1 %is_inf_set, label %do_cmp, label %chk_need_force

chk_need_force:
  %l_hlf = call i32 @eval_val_has_lazy_func(ptr %lv)
  %r_hlf = call i32 @eval_val_has_lazy_func(ptr %rv)
  %l_hlf_b = icmp ne i32 %l_hlf, 0
  %r_hlf_b = icmp ne i32 %r_hlf, 0
  %l_32 = and i32 %lfl, 32
  %r_32 = and i32 %rfl, 32
  %l_32b = icmp ne i32 %l_32, 0
  %r_32b = icmp ne i32 %r_32, 0
  %need_l = or i1 %l_hlf_b, %l_32b
  %need_r = or i1 %r_hlf_b, %r_32b
  %need_any = or i1 %need_l, %need_r
  br i1 %need_any, label %do_force_l, label %do_cmp

do_force_l:
  %lv_f = call ptr @eval_force_val(ptr %arena, ptr %lv, i32 %line)
  %lv_fn = icmp eq ptr %lv_f, null
  br i1 %lv_fn, label %ret_err, label %do_force_r

do_force_r:
  %rv_f = call ptr @eval_force_val(ptr %arena, ptr %rv, i32 %line)
  %rv_fn = icmp eq ptr %rv_f, null
  br i1 %rv_fn, label %ret_err, label %do_cmp

do_cmp:
  %cl = phi ptr [ %lv, %chk_force ], [ %lv, %chk_need_force ], [ %lv_f, %do_force_r ]
  %cr = phi ptr [ %rv, %chk_force ], [ %rv, %chk_need_force ], [ %rv_f, %do_force_r ]
  %eq_i = call i32 @val_eq(ptr %cl, ptr %cr)
  %ce = call i32 @val_take_cmp_err()
  %has_ce = icmp ne i32 %ce, 0
  br i1 %has_ce, label %cmp_err, label %ret_eq

cmp_err:
  call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret i32 -1

ret_eq:
  ret i32 %eq_i

ret_0:
  ret i32 0

ret_err:
  ret i32 -1
}

; Evaluate elem_v \in set_v on %Val*s (including VAL_LAZY_SET tag 10).
; Returns 1 if member, 0 if not member, -1 on runtime error.
define internal i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %set_v, i32 %line) {
entry:
  %st = load i32, ptr %set_v, align 4
  switch i32 %st, label %err_type [
    i32 4,  label %in_concrete
    i32 8,  label %in_concrete
    i32 10, label %in_lazy
  ]

err_type:
  call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret i32 -1

in_concrete:
  %et = load i32, ptr %elem_v, align 4
  %p_efl = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 1
  %efl = load i32, ptr %p_efl, align 4
  %e_9 = icmp eq i32 %et, 9
  %e_16 = and i32 %efl, 16
  %e_16b = icmp ne i32 %e_16, 0
  %e_lazy = or i1 %e_9, %e_16b
  %is_s4 = icmp eq i32 %st, 4
  %force_it = and i1 %e_lazy, %is_s4
  br i1 %force_it, label %in_chk_s4_empty, label %in_conc_go

in_chk_s4_empty:
  %p_s4len = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %s4len = load i64, ptr %p_s4len, align 8
  %s4_empty = icmp sle i64 %s4len, 0
  br i1 %s4_empty, label %ret_0, label %in_chk_has_lf

in_chk_has_lf:
  %e_has_lf = call i32 @eval_val_has_lazy_func(ptr %elem_v)
  %e_hlf_b = icmp ne i32 %e_has_lf, 0
  br i1 %e_hlf_b, label %in_force_e, label %in_conc_go

in_force_e:
  %ef = call ptr @eval_force_val(ptr %arena, ptr %elem_v, i32 %line)
  %ef_n = icmp eq ptr %ef, null
  br i1 %ef_n, label %ret_err, label %in_conc_go

in_conc_go:
  %ec = phi ptr [ %elem_v, %in_concrete ], [ %elem_v, %in_chk_has_lf ], [ %ef, %in_force_e ]
  br i1 %is_s4, label %in_chk_unnorm, label %in_conc_binsearch

in_chk_unnorm:
  %p_s4fl = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 1
  %s4fl = load i32, ptr %p_s4fl, align 4
  %s4_un = and i32 %s4fl, 32
  %s4_is_un = icmp ne i32 %s4_un, 0
  br i1 %s4_is_un, label %in_unnorm_init, label %in_conc_binsearch

in_unnorm_init:
  %p_un_len = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 3
  %un_len = load i64, ptr %p_un_len, align 8
  %p_un_dat = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 5
  %un_dat = load ptr, ptr %p_un_dat, align 8
  br label %in_unnorm_loop

in_unnorm_loop:
  %un_i = phi i64 [ 0, %in_unnorm_init ], [ %un_ni, %in_unnorm_next ]
  %un_done = icmp sge i64 %un_i, %un_len
  br i1 %un_done, label %ret_0, label %in_unnorm_body

in_unnorm_body:
  %un_sl = getelementptr inbounds ptr, ptr %un_dat, i64 %un_i
  %un_el = load ptr, ptr %un_sl, align 8
  %un_eq = call i32 @eval_val_eq_force(ptr %arena, ptr %ec, ptr %un_el, i32 %line)
  %un_err = icmp slt i32 %un_eq, 0
  br i1 %un_err, label %ret_err, label %in_unnorm_chk

in_unnorm_chk:
  %un_hit = icmp ne i32 %un_eq, 0
  br i1 %un_hit, label %ret_1, label %in_unnorm_next

in_unnorm_next:
  %un_ni = add i64 %un_i, 1
  br label %in_unnorm_loop

in_conc_binsearch:
  %c_in = call i32 @val_set_contains(ptr %set_v, ptr %ec)
  %c_ce = call i32 @val_take_cmp_err()
  %c_has_ce = icmp ne i32 %c_ce, 0
  br i1 %c_has_ce, label %err_cmp, label %ret_c_in

err_cmp:
  call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret i32 -1

ret_c_in:
  ret i32 %c_in

in_lazy:
  %p_ls = getelementptr inbounds %Val, ptr %set_v, i32 0, i32 5
  %ls = load ptr, ptr %p_ls, align 8
  %sk = load i32, ptr %ls, align 4
  switch i32 %sk, label %err_type [
    i32 1,  label %ls_filter
    i32 2,  label %ls_cross
    i32 3,  label %ls_recset
    i32 4,  label %ls_funcset
    i32 5,  label %ls_subset
    i32 6,  label %err_inf
    i32 7,  label %ls_cup
    i32 8,  label %ls_cap
    i32 9,  label %ls_diff
    i32 10, label %ls_seq
    i32 11, label %ls_str
    i32 12, label %ret_1
    i32 13, label %ls_real
  ]

ls_str:
  %lss_t = load i32, ptr %elem_v, align 4
  %lss_ok = icmp eq i32 %lss_t, 2
  %lss_r = zext i1 %lss_ok to i32
  ret i32 %lss_r

ls_real:
  %lsr_t = load i32, ptr %elem_v, align 4
  %lsr_ok = icmp eq i32 %lsr_t, 1
  %lsr_r = zext i1 %lsr_ok to i32
  ret i32 %lsr_r

err_inf:
  call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret i32 -1

ls_filter:
  %p_fbase = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %p_fsfb  = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 3
  %p_fsfp  = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 4
  %p_fenv  = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 5
  %fbase = load ptr, ptr %p_fbase, align 8
  %fsfb  = load ptr, ptr %p_fsfb, align 8
  %fsfp  = load ptr, ptr %p_fsfp, align 8
  %fenv  = load ptr, ptr %p_fenv, align 8
  %f_in_base = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %fbase, i32 %line)
  %f_le0 = icmp sle i32 %f_in_base, 0
  br i1 %f_le0, label %ret_f_base, label %ls_filter_bind

ret_f_base:
  ret i32 %f_in_base

ls_filter_bind:
  %p_fbfl = getelementptr inbounds %AstNode, ptr %fsfb, i32 0, i32 3
  %fbfl = load i32, ptr %p_fbfl, align 4
  %fbfl_t = and i32 %fbfl, 8
  %fb_istup = icmp ne i32 %fbfl_t, 0
  br i1 %fb_istup, label %ls_filter_tup, label %ls_filter_var

ls_filter_var:
  %p_fsym = getelementptr inbounds %AstNode, ptr %fsfb, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %fnenv = alloca %Env, align 8
  call void @env_push(ptr %fnenv, ptr %fenv, i32 %fsym, ptr %elem_v, i32 0)
  %fb_res = call i32 @eval_bool(ptr %arena, ptr %fnenv, ptr %fsfp)
  ret i32 %fb_res

ls_filter_tup:
  %fsq = call ptr @val_as_seq(ptr %arena, ptr %elem_v)
  %fsq_n = icmp eq ptr %fsq, null
  br i1 %fsq_n, label %ret_0, label %ls_ftup_len

ls_ftup_len:
  %p_fsql = getelementptr inbounds %Val, ptr %fsq, i32 0, i32 3
  %fsql = load i64, ptr %p_fsql, align 8
  %p_fbvc = getelementptr inbounds %AstNode, ptr %fsfb, i32 0, i32 9
  %fbvc = load i64, ptr %p_fbvc, align 8
  %ft_eq = icmp eq i64 %fsql, %fbvc
  br i1 %ft_eq, label %ls_ftup_init, label %ret_0

ls_ftup_init:
  %p_fids = getelementptr inbounds %AstNode, ptr %fsfb, i32 0, i32 8
  %fids = load ptr, ptr %p_fids, align 8
  %p_fsqd = getelementptr inbounds %Val, ptr %fsq, i32 0, i32 5
  %fsqd = load ptr, ptr %p_fsqd, align 8
  br label %ls_ftup_loop

ls_ftup_loop:
  %fti = phi i64 [ 0, %ls_ftup_init ], [ %ftni, %ls_ftup_step ]
  %ftenv = phi ptr [ %fenv, %ls_ftup_init ], [ %nftenv, %ls_ftup_step ]
  %ftdone = icmp sge i64 %fti, %fbvc
  br i1 %ftdone, label %ls_ftup_eval, label %ls_ftup_step

ls_ftup_step:
  %ftid_p = getelementptr inbounds i32, ptr %fids, i64 %fti
  %ftsym = load i32, ptr %ftid_p, align 4
  %ftel_p = getelementptr inbounds ptr, ptr %fsqd, i64 %fti
  %ftel = load ptr, ptr %ftel_p, align 8
  %nftenv = call ptr @arena_alloc(ptr %arena, i64 48)
  call void @env_push(ptr %nftenv, ptr %ftenv, i32 %ftsym, ptr %ftel, i32 0)
  %ftni = add i64 %fti, 1
  br label %ls_ftup_loop

ls_ftup_eval:
  %ft_res = call i32 @eval_bool(ptr %arena, ptr %ftenv, ptr %fsfp)
  ret i32 %ft_res

ls_cross:
  %cr_e0 = load i32, ptr %elem_v, align 4
  %cr_e9 = icmp eq i32 %cr_e0, 9
  br i1 %cr_e9, label %ls_cross_force, label %ls_cross_seq

ls_cross_force:
  %cr_ef = call ptr @eval_force_val(ptr %arena, ptr %elem_v, i32 %line)
  %cr_efn = icmp eq ptr %cr_ef, null
  br i1 %cr_efn, label %ret_err, label %ls_cross_seq

ls_cross_seq:
  %cr_ev = phi ptr [ %elem_v, %ls_cross ], [ %cr_ef, %ls_cross_force ]
  %cr_sq = call ptr @val_as_seq(ptr %arena, ptr %cr_ev)
  %cr_sqn = icmp eq ptr %cr_sq, null
  br i1 %cr_sqn, label %ret_0, label %ls_cross_len

ls_cross_len:
  %p_cr_n = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 6
  %cr_n = load i64, ptr %p_cr_n, align 8
  %p_cr_sl = getelementptr inbounds %Val, ptr %cr_sq, i32 0, i32 3
  %cr_sl = load i64, ptr %p_cr_sl, align 8
  %cr_leq = icmp eq i64 %cr_sl, %cr_n
  br i1 %cr_leq, label %ls_cross_init, label %ret_0

ls_cross_init:
  %p_cr_fac = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %cr_fac = load ptr, ptr %p_cr_fac, align 8
  %p_cr_sd = getelementptr inbounds %Val, ptr %cr_sq, i32 0, i32 5
  %cr_sd = load ptr, ptr %p_cr_sd, align 8
  br label %ls_cross_loop

ls_cross_loop:
  %cri = phi i64 [ 0, %ls_cross_init ], [ %crni, %ls_cross_next ]
  %crdone = icmp sge i64 %cri, %cr_n
  br i1 %crdone, label %ret_1, label %ls_cross_body

ls_cross_body:
  %crel_p = getelementptr inbounds ptr, ptr %cr_sd, i64 %cri
  %crfac_p = getelementptr inbounds ptr, ptr %cr_fac, i64 %cri
  %crel = load ptr, ptr %crel_p, align 8
  %crfac = load ptr, ptr %crfac_p, align 8
  %cr_in = call i32 @eval_val_in(ptr %arena, ptr %crel, ptr %crfac, i32 %line)
  %cr_bad = icmp sle i32 %cr_in, 0
  br i1 %cr_bad, label %ret_cr_in, label %ls_cross_next

ret_cr_in:
  ret i32 %cr_in

ls_cross_next:
  %crni = add i64 %cri, 1
  br label %ls_cross_loop

ls_recset:
  %p_rs_n = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 6
  %rs_n = load i64, ptr %p_rs_n, align 8
  %rs_et = load i32, ptr %elem_v, align 4
  %rs_is_rec = icmp eq i32 %rs_et, 6
  %rs_is_fn  = icmp eq i32 %rs_et, 7
  %rs_is_sq  = icmp eq i32 %rs_et, 5
  %rs_is_rf = or i1 %rs_is_rec, %rs_is_fn
  br i1 %rs_is_rf, label %ls_recset_len, label %ls_recset_chk_empty_sq

ls_recset_chk_empty_sq:
  %rs_nz = icmp eq i64 %rs_n, 0
  %rs_esq = and i1 %rs_is_sq, %rs_nz
  br i1 %rs_esq, label %ls_recset_len, label %ret_0

ls_recset_len:
  %p_rs_el = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 3
  %rs_el = load i64, ptr %p_rs_el, align 8
  %rs_leq = icmp eq i64 %rs_el, %rs_n
  br i1 %rs_leq, label %ls_recset_init, label %ret_0

ls_recset_init:
  %p_rs_syms = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %p_rs_sets = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 3
  %rs_syms = load ptr, ptr %p_rs_syms, align 8
  %rs_sets = load ptr, ptr %p_rs_sets, align 8
  br label %ls_recset_loop

ls_recset_loop:
  %rsi = phi i64 [ 0, %ls_recset_init ], [ %rsni, %ls_recset_next ]
  %rsdone = icmp sge i64 %rsi, %rs_n
  br i1 %rsdone, label %ret_1, label %ls_recset_body

ls_recset_body:
  %rsym_p = getelementptr inbounds i32, ptr %rs_syms, i64 %rsi
  %rsym = load i32, ptr %rsym_p, align 4
  %rfv = call ptr @val_record_get_sym(ptr %elem_v, i32 %rsym)
  %rfv_n = icmp eq ptr %rfv, null
  br i1 %rfv_n, label %ret_0, label %ls_recset_in

ls_recset_in:
  %rset_p = getelementptr inbounds ptr, ptr %rs_sets, i64 %rsi
  %rset = load ptr, ptr %rset_p, align 8
  %rs_in = call i32 @eval_val_in(ptr %arena, ptr %rfv, ptr %rset, i32 %line)
  %rs_bad = icmp sle i32 %rs_in, 0
  br i1 %rs_bad, label %ret_rs_in, label %ls_recset_next

ret_rs_in:
  ret i32 %rs_in

ls_recset_next:
  %rsni = add i64 %rsi, 1
  br label %ls_recset_loop

ls_funcset:
  %fs_et = load i32, ptr %elem_v, align 4
  %fs_t5 = icmp eq i32 %fs_et, 5
  %fs_t6 = icmp eq i32 %fs_et, 6
  %fs_t7 = icmp eq i32 %fs_et, 7
  %fs_t9 = icmp eq i32 %fs_et, 9
  %fs_56 = or i1 %fs_t5, %fs_t6
  %fs_79 = or i1 %fs_t7, %fs_t9
  %fs_isfn = or i1 %fs_56, %fs_79
  br i1 %fs_isfn, label %ls_fs_dom, label %ret_0

ls_fs_dom:
  %p_fs_dom = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %p_fs_cod = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 3
  %fs_dom = load ptr, ptr %p_fs_dom, align 8
  %fs_cod = load ptr, ptr %p_fs_cod, align 8
  br i1 %fs_t9, label %ls_fs_dom9, label %ls_fs_dom_std

ls_fs_dom9:
  %fs_lfp = getelementptr inbounds %Val, ptr %elem_v, i32 0, i32 5
  %fs_lf = load ptr, ptr %fs_lfp, align 8
  %fs_edom9 = call ptr @eval_lazy_func_domain(ptr %arena, ptr %fs_lf)
  br label %ls_fs_cmp_dom

ls_fs_dom_std:
  %fs_edom_std = call ptr @val_func_domain(ptr %arena, ptr %elem_v)
  br label %ls_fs_cmp_dom

ls_fs_cmp_dom:
  %fs_edom = phi ptr [ %fs_edom9, %ls_fs_dom9 ], [ %fs_edom_std, %ls_fs_dom_std ]
  %fs_edom_n = icmp eq ptr %fs_edom, null
  br i1 %fs_edom_n, label %ret_err, label %ls_fs_cmp_do

ls_fs_cmp_do:
  %fs_deq = call i32 @eval_val_eq_force(ptr %arena, ptr %fs_edom, ptr %fs_dom, i32 %line)
  %fs_derr = icmp slt i32 %fs_deq, 0
  br i1 %fs_derr, label %ret_err, label %ls_fs_dchk

ls_fs_dchk:
  %fs_dok = icmp eq i32 %fs_deq, 1
  br i1 %fs_dok, label %ls_fs_force, label %ret_0

ls_fs_force:
  %fs_ef = call ptr @eval_force_val(ptr %arena, ptr %elem_v, i32 %line)
  %fs_efn = icmp eq ptr %fs_ef, null
  br i1 %fs_efn, label %ret_err, label %ls_fs_rng

ls_fs_rng:
  %fs_ft = load i32, ptr %fs_ef, align 4
  %p_fs_len = getelementptr inbounds %Val, ptr %fs_ef, i32 0, i32 3
  %fs_len = load i64, ptr %p_fs_len, align 8
  %p_fs_dat = getelementptr inbounds %Val, ptr %fs_ef, i32 0, i32 5
  %fs_dat = load ptr, ptr %p_fs_dat, align 8
  %fs_is_seq = icmp eq i32 %fs_ft, 5
  br label %ls_fs_loop

ls_fs_loop:
  %fsi = phi i64 [ 0, %ls_fs_rng ], [ %fsni, %ls_fs_next ]
  %fsdone = icmp sge i64 %fsi, %fs_len
  br i1 %fsdone, label %ret_1, label %ls_fs_body

ls_fs_body:
  br i1 %fs_is_seq, label %ls_fs_seq_el, label %ls_fs_kv_el

ls_fs_seq_el:
  %fs_sp = getelementptr inbounds ptr, ptr %fs_dat, i64 %fsi
  %fs_sv = load ptr, ptr %fs_sp, align 8
  br label %ls_fs_chk_el

ls_fs_kv_el:
  %fs_kvp = getelementptr inbounds %KVEntry, ptr %fs_dat, i64 %fsi, i32 1
  %fs_kvv = load ptr, ptr %fs_kvp, align 8
  br label %ls_fs_chk_el

ls_fs_chk_el:
  %fs_vel = phi ptr [ %fs_sv, %ls_fs_seq_el ], [ %fs_kvv, %ls_fs_kv_el ]
  %fs_vin = call i32 @eval_val_in(ptr %arena, ptr %fs_vel, ptr %fs_cod, i32 %line)
  %fs_vbad = icmp sle i32 %fs_vin, 0
  br i1 %fs_vbad, label %ret_fs_vin, label %ls_fs_next

ret_fs_vin:
  ret i32 %fs_vin

ls_fs_next:
  %fsni = add i64 %fsi, 1
  br label %ls_fs_loop

ls_subset:
  %p_sub_base = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %sub_base = load ptr, ptr %p_sub_base, align 8
  %sub_et = load i32, ptr %elem_v, align 4
  %sub_s4 = icmp eq i32 %sub_et, 4
  %sub_s8 = icmp eq i32 %sub_et, 8
  %sub_s10 = icmp eq i32 %sub_et, 10
  %sub_48 = or i1 %sub_s4, %sub_s8
  %sub_is_set = or i1 %sub_48, %sub_s10
  br i1 %sub_is_set, label %ls_subset_arr, label %ret_0

ls_subset_arr:
  %sub_len_p = alloca i64, align 8
  %sub_arr = call ptr @val_set_to_array(ptr %arena, ptr %elem_v, ptr %sub_len_p)
  %sub_len = load i64, ptr %sub_len_p, align 8
  %sub_inf = icmp slt i64 %sub_len, 0
  br i1 %sub_inf, label %ls_subset_inf, label %ls_subset_loop

ls_subset_inf:
  %sub_eq = call i32 @eval_val_eq_force(ptr %arena, ptr %elem_v, ptr %sub_base, i32 %line)
  %sub_eq_ok = icmp eq i32 %sub_eq, 1
  br i1 %sub_eq_ok, label %ret_1, label %err_inf

ls_subset_loop:
  %sbi = phi i64 [ 0, %ls_subset_arr ], [ %sbni, %ls_subset_next ]
  %sbdone = icmp sge i64 %sbi, %sub_len
  br i1 %sbdone, label %ret_1, label %ls_subset_body

ls_subset_body:
  %sbel_p = getelementptr inbounds ptr, ptr %sub_arr, i64 %sbi
  %sbel = load ptr, ptr %sbel_p, align 8
  %sb_in = call i32 @eval_val_in(ptr %arena, ptr %sbel, ptr %sub_base, i32 %line)
  %sb_bad = icmp sle i32 %sb_in, 0
  br i1 %sb_bad, label %ret_sb_in, label %ls_subset_next

ret_sb_in:
  ret i32 %sb_in

ls_subset_next:
  %sbni = add i64 %sbi, 1
  br label %ls_subset_loop

ls_cup:
  %p_cup0 = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %p_cup1 = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 3
  %cup0 = load ptr, ptr %p_cup0, align 8
  %cup1 = load ptr, ptr %p_cup1, align 8
  %cup_r0 = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %cup0, i32 %line)
  %cup_nz = icmp ne i32 %cup_r0, 0
  br i1 %cup_nz, label %ret_cup_r0, label %ls_cup_rhs

ret_cup_r0:
  ret i32 %cup_r0

ls_cup_rhs:
  %cup_r1 = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %cup1, i32 %line)
  ret i32 %cup_r1

ls_cap:
  %p_cap0 = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %p_cap1 = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 3
  %cap0 = load ptr, ptr %p_cap0, align 8
  %cap1 = load ptr, ptr %p_cap1, align 8
  %cap_r0 = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %cap0, i32 %line)
  %cap_le0 = icmp sle i32 %cap_r0, 0
  br i1 %cap_le0, label %ret_cap_r0, label %ls_cap_rhs

ret_cap_r0:
  ret i32 %cap_r0

ls_cap_rhs:
  %cap_r1 = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %cap1, i32 %line)
  ret i32 %cap_r1

ls_diff:
  %p_dif0 = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %p_dif1 = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 3
  %dif0 = load ptr, ptr %p_dif0, align 8
  %dif1 = load ptr, ptr %p_dif1, align 8
  %dif_r0 = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %dif0, i32 %line)
  %dif_le0 = icmp sle i32 %dif_r0, 0
  br i1 %dif_le0, label %ret_dif_r0, label %ls_diff_rhs

ret_dif_r0:
  ret i32 %dif_r0

ls_diff_rhs:
  %dif_r1 = call i32 @eval_val_in(ptr %arena, ptr %elem_v, ptr %dif1, i32 %line)
  %dif_err = icmp slt i32 %dif_r1, 0
  br i1 %dif_err, label %ret_err, label %ls_diff_inv

ls_diff_inv:
  %dif_res = sub i32 1, %dif_r1
  ret i32 %dif_res

ls_seq:
  %p_seq_base = getelementptr inbounds %LazySetObj, ptr %ls, i32 0, i32 2
  %seq_base = load ptr, ptr %p_seq_base, align 8
  %sq_et = load i32, ptr %elem_v, align 4
  %sq_e9 = icmp eq i32 %sq_et, 9
  br i1 %sq_e9, label %ls_seq_force, label %ls_seq_as

ls_seq_force:
  %sq_ef = call ptr @eval_force_val(ptr %arena, ptr %elem_v, i32 %line)
  %sq_efn = icmp eq ptr %sq_ef, null
  br i1 %sq_efn, label %ret_err, label %ls_seq_as

ls_seq_as:
  %sq_ev = phi ptr [ %elem_v, %ls_seq ], [ %sq_ef, %ls_seq_force ]
  %sq_v = call ptr @val_as_seq(ptr %arena, ptr %sq_ev)
  %sq_vn = icmp eq ptr %sq_v, null
  br i1 %sq_vn, label %ret_0, label %ls_seq_init

ls_seq_init:
  %p_sq_len = getelementptr inbounds %Val, ptr %sq_v, i32 0, i32 3
  %sq_len = load i64, ptr %p_sq_len, align 8
  %p_sq_dat = getelementptr inbounds %Val, ptr %sq_v, i32 0, i32 5
  %sq_dat = load ptr, ptr %p_sq_dat, align 8
  br label %ls_seq_loop

ls_seq_loop:
  %sqi = phi i64 [ 0, %ls_seq_init ], [ %sqni, %ls_seq_next ]
  %sqdone = icmp sge i64 %sqi, %sq_len
  br i1 %sqdone, label %ret_1, label %ls_seq_body

ls_seq_body:
  %sqel_p = getelementptr inbounds ptr, ptr %sq_dat, i64 %sqi
  %sqel = load ptr, ptr %sqel_p, align 8
  %sq_in = call i32 @eval_val_in(ptr %arena, ptr %sqel, ptr %seq_base, i32 %line)
  %sq_bad = icmp sle i32 %sq_in, 0
  br i1 %sq_bad, label %ret_sq_in, label %ls_seq_next

ret_sq_in:
  ret i32 %sq_in

ls_seq_next:
  %sqni = add i64 %sqi, 1
  br label %ls_seq_loop

ret_1:
  ret i32 1

ret_0:
  ret i32 0

ret_err:
  ret i32 -1
}

define internal ptr @eval_set_cup(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %l1_p = alloca i64, align 8
  %l2_p = alloca i64, align 8
  %a1 = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %l1_p)
  %a2 = call ptr @val_set_to_array(ptr %arena, ptr %rhs, ptr %l2_p)
  %l1 = load i64, ptr %l1_p, align 8
  %l2 = load i64, ptr %l2_p, align 8
  %l1_inf = icmp slt i64 %l1, 0
  %l2_inf = icmp slt i64 %l2, 0
  %any_inf = or i1 %l1_inf, %l2_inf
  br i1 %any_inf, label %ret_inf_err, label %chk_tot

ret_inf_err:
  %c_t1 = icmp eq i64 %l1, -1
  %c_t2 = icmp eq i64 %l2, -1
  %c_is_t = or i1 %c_t1, %c_t2
  br i1 %c_is_t, label %cup_type_err, label %cup_ret_lazy

cup_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

cup_ret_lazy:
  %rv_cup_ls = call ptr @val_make_lazy_set(ptr %arena, i32 7, ptr %lhs, ptr %rhs, ptr null, ptr null, i64 0)
  ret ptr %rv_cup_ls

chk_tot:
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
  %cup_null = icmp eq ptr %res, null
  br i1 %cup_null, label %cup_cmp_err, label %cup_ok

cup_cmp_err:
  %cup_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

cup_ok:
  ret ptr %res
}

define internal ptr @eval_set_cap(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %l1_p = alloca i64, align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %cap_lt = load i32, ptr %lhs, align 4
  %cap_rt = load i32, ptr %rhs, align 4
  %cap_ls4 = icmp eq i32 %cap_lt, 4
  %cap_ls8 = icmp eq i32 %cap_lt, 8
  %cap_ls10 = icmp eq i32 %cap_lt, 10
  %cap_l48 = or i1 %cap_ls4, %cap_ls8
  %cap_lok = or i1 %cap_l48, %cap_ls10
  %cap_rs4 = icmp eq i32 %cap_rt, 4
  %cap_rs8 = icmp eq i32 %cap_rt, 8
  %cap_rs10 = icmp eq i32 %cap_rt, 10
  %cap_r48 = or i1 %cap_rs4, %cap_rs8
  %cap_rok = or i1 %cap_r48, %cap_rs10
  %cap_both = and i1 %cap_lok, %cap_rok
  br i1 %cap_both, label %cap_prep, label %cap_type_err

cap_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

cap_prep:
  %cap_l_iv = icmp eq i32 %cap_lt, 8
  %cap_r_niv = icmp ne i32 %cap_rt, 8
  %cap_swap = and i1 %cap_l_iv, %cap_r_niv
  %cap_iter = select i1 %cap_swap, ptr %rhs, ptr %lhs
  %cap_oth  = select i1 %cap_swap, ptr %lhs, ptr %rhs
  %a1_0 = call ptr @val_set_to_array(ptr %arena, ptr %cap_iter, ptr %l1_p)
  %l1_0 = load i64, ptr %l1_p, align 8
  %l1_inf = icmp slt i64 %l1_0, 0
  br i1 %l1_inf, label %try_swap_oth, label %go_cap

try_swap_oth:
  %a1_s = call ptr @val_set_to_array(ptr %arena, ptr %cap_oth, ptr %l1_p)
  %l1_s = load i64, ptr %l1_p, align 8
  %l1_s_inf = icmp slt i64 %l1_s, 0
  br i1 %l1_s_inf, label %cap_inf_err, label %go_cap_swapped

cap_inf_err:
  %rv_cap_ls = call ptr @val_make_lazy_set(ptr %arena, i32 8, ptr %lhs, ptr %rhs, ptr null, ptr null, i64 0)
  ret ptr %rv_cap_ls

go_cap_swapped:
  br label %go_cap

go_cap:
  %a1 = phi ptr [ %a1_0, %cap_prep ], [ %a1_s, %go_cap_swapped ]
  %l1 = phi i64 [ %l1_0, %cap_prep ], [ %l1_s, %go_cap_swapped ]
  %cap_chk = phi ptr [ %cap_oth, %cap_prep ], [ %cap_iter, %go_cap_swapped ]
  br label %loop

loop:
  %i = phi i64 [ 0, %go_cap ], [ %ni, %next ]
  %done = icmp sge i64 %i, %l1
  br i1 %done, label %finish, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %a1, i64 %i
  %el = load ptr, ptr %slot, align 8
  %in = call i32 @eval_val_in(ptr %arena, ptr %el, ptr %cap_chk, i32 0)
  %cap_err = icmp slt i32 %in, 0
  br i1 %cap_err, label %cap_ret_null, label %cap_chk_ok

cap_ret_null:
  ret ptr null

cap_chk_ok:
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
  %fs_res_null = icmp eq ptr %res, null
  br i1 %fs_res_null, label %fs_cmp_err, label %fs_res_ok

fs_cmp_err:
  %fs_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

fs_res_ok:
  ret ptr %res
}

define internal ptr @eval_set_diff(ptr %arena, ptr %lhs, ptr %rhs) {
entry:
  %df_rt = load i32, ptr %rhs, align 4
  %df_r4 = icmp eq i32 %df_rt, 4
  %df_r8 = icmp eq i32 %df_rt, 8
  %df_r10 = icmp eq i32 %df_rt, 10
  %df_r48 = or i1 %df_r4, %df_r8
  %df_rok = or i1 %df_r48, %df_r10
  br i1 %df_rok, label %diff_prep, label %diff_type_err

diff_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

diff_prep:
  %l1_p = alloca i64, align 8
  %vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %vec, i8 0, i64 24)
  %a1 = call ptr @val_set_to_array(ptr %arena, ptr %lhs, ptr %l1_p)
  %l1 = load i64, ptr %l1_p, align 8
  %l1_inf = icmp slt i64 %l1, 0
  br i1 %l1_inf, label %diff_inf_err, label %loop

diff_inf_err:
  %df_ist = icmp eq i64 %l1, -1
  br i1 %df_ist, label %diff_type_err, label %diff_ret_lazy

diff_ret_lazy:
  %rv_df_ls = call ptr @val_make_lazy_set(ptr %arena, i32 9, ptr %lhs, ptr %rhs, ptr null, ptr null, i64 0)
  ret ptr %rv_df_ls

loop:
  %i = phi i64 [ 0, %diff_prep ], [ %ni, %next ]
  %done = icmp sge i64 %i, %l1
  br i1 %done, label %finish, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %a1, i64 %i
  %el = load ptr, ptr %slot, align 8
  %in = call i32 @eval_val_in(ptr %arena, ptr %el, ptr %rhs, i32 0)
  %diff_err = icmp slt i32 %in, 0
  br i1 %diff_err, label %diff_ret_null, label %diff_chk_ok

diff_ret_null:
  ret ptr null

diff_chk_ok:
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
  %fs_res_null = icmp eq ptr %res, null
  br i1 %fs_res_null, label %fs_cmp_err, label %fs_res_ok

fs_cmp_err:
  %fs_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

fs_res_ok:
  ret ptr %res
}

define internal i32 @eval_check_max_set(i64 %sz) {
entry:
  %lim = call i64 @main_get_max_set_size()
  %lim_ok = icmp sgt i64 %lim, 0
  br i1 %lim_ok, label %chk, label %ok
chk:
  %over = icmp sgt i64 %sz, %lim
  br i1 %over, label %fail, label %ok
fail:
  call ptr @eval_err(ptr @.str_err_maxset, i32 0)
  ret i32 1
ok:
  ret i32 0
}

define internal ptr @eval_set_powerset(ptr %arena, ptr %s) {
entry:
  %n_p = alloca i64, align 8
  %arr = call ptr @val_set_to_array(ptr %arena, ptr %s, ptr %n_p)
  %n = load i64, ptr %n_p, align 8
  %n_inf = icmp slt i64 %n, 0
  br i1 %n_inf, label %ps_inf, label %ps_chk_big

ps_inf:
  %ps_ist = icmp eq i64 %n, -1
  br i1 %ps_ist, label %ps_type_err, label %ps_ret_lazy

ps_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

ps_chk_big:
  %n_big = icmp sge i64 %n, 62
  br i1 %n_big, label %ps_ret_lazy_fin, label %ps_chk
ps_chk:
  %tot = shl i64 1, %n
  %ps_lim = call i64 @main_get_max_set_size()
  %ps_lok = icmp sgt i64 %ps_lim, 0
  %ps_ov = icmp sgt i64 %tot, %ps_lim
  %is_ov = and i1 %ps_lok, %ps_ov
  br i1 %is_ov, label %ps_ret_lazy_fin, label %ps_alloc
ps_ret_lazy_fin:
  %rv_ps_lsf = call ptr @val_make_lazy_set(ptr %arena, i32 5, ptr %s, ptr null, ptr null, ptr null, i64 0)
  %ps_lso_p = getelementptr inbounds %Val, ptr %rv_ps_lsf, i32 0, i32 5
  %ps_lso = load ptr, ptr %ps_lso_p, align 8
  %ps_lf_p = getelementptr inbounds %LazySetObj, ptr %ps_lso, i32 0, i32 1
  store i32 1, ptr %ps_lf_p, align 4
  ret ptr %rv_ps_lsf
ps_ret_lazy:
  %rv_ps_ls = call ptr @val_make_lazy_set(ptr %arena, i32 5, ptr %s, ptr null, ptr null, ptr null, i64 0)
  ret ptr %rv_ps_ls
ps_alloc:
  %out_bytes = shl i64 %tot, 3
  %out = call ptr @arena_alloc(ptr %arena, i64 %out_bytes)
  %tmp_bytes = shl i64 %n, 3
  %tmp_sz = select i1 true, i64 %tmp_bytes, i64 8
  %has_n = icmp sgt i64 %n, 0
  %alloc_sz = select i1 %has_n, i64 %tmp_sz, i64 8
  %tmp = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  br label %mask_loop

mask_loop:
  %mask = phi i64 [ 0, %ps_alloc ], [ %nmask, %mask_next ]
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
  %n_t = icmp eq i64 %n, -1
  br i1 %n_t, label %u_type_err, label %u_chk_ninf
u_chk_ninf:
  %n_inf = icmp slt i64 %n, 0
  br i1 %n_inf, label %u_inf_err, label %outer

u_inf_err:
  %rv_uni_ls = call ptr @val_make_lazy_set(ptr %arena, i32 6, ptr %s, ptr null, ptr null, ptr null, i64 0)
  ret ptr %rv_uni_ls

u_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

outer:
  %i = phi i64 [ 0, %u_chk_ninf ], [ %ni, %outer_next ]
  %odone = icmp sge i64 %i, %n
  br i1 %odone, label %finish, label %outer_body

outer_body:
  %oslot = getelementptr inbounds ptr, ptr %arr, i64 %i
  %sub = load ptr, ptr %oslot, align 8
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %sub, ptr %m_p)
  %m = load i64, ptr %m_p, align 8
  %m_t = icmp eq i64 %m, -1
  br i1 %m_t, label %u_type_err, label %u_chk_minf
u_chk_minf:
  %m_inf = icmp slt i64 %m, 0
  br i1 %m_inf, label %u_inf_err, label %inner

inner:
  %j = phi i64 [ 0, %u_chk_minf ], [ %nj, %inner_body ]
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
  %fs_res_null = icmp eq ptr %res, null
  br i1 %fs_res_null, label %fs_cmp_err, label %fs_res_ok

fs_cmp_err:
  %fs_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

fs_res_ok:
  ret ptr %res
}

define internal ptr @eval_set_cross(ptr %arena, ptr %lhs, ptr %rhs, i1 %flatten) {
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
  %n1_inf = icmp slt i64 %n1, 0
  %n2_inf = icmp slt i64 %n2, 0
  %cr_inf = or i1 %n1_inf, %n2_inf
  br i1 %cr_inf, label %cr_inf_err, label %cr_chk_pos

cr_inf_err:
  %cr_t1 = icmp eq i64 %n1, -1
  %cr_t2 = icmp eq i64 %n2, -1
  %cr_ist = or i1 %cr_t1, %cr_t2
  br i1 %cr_ist, label %cr_type_err, label %cr_chk_zero_first

cr_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

cr_chk_zero_first:
  %cr_z1 = icmp eq i64 %n1, 0
  %cr_z2 = icmp eq i64 %n2, 0
  %cr_any_z = or i1 %cr_z1, %cr_z2
  br i1 %cr_any_z, label %cr_ret_empty, label %cr_mk_lazy

cr_ret_empty:
  %rv_cr_empty = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %rv_cr_empty

cr_mk_lazy:
  %cr_fin1 = icmp sge i64 %n1, 0
  %cr_fin2 = icmp sge i64 %n2, 0
  %cr_both_fin = and i1 %cr_fin1, %cr_fin2
  br i1 %flatten, label %cr_chk_flat, label %cr_mk_pair

cr_chk_flat:
  %cr_lt = load i32, ptr %lhs, align 4
  %cr_l10 = icmp eq i32 %cr_lt, 10
  br i1 %cr_l10, label %cr_chk_lsk, label %cr_mk_pair

cr_chk_lsk:
  %cr_lp_p = getelementptr inbounds %Val, ptr %lhs, i32 0, i32 5
  %cr_lp = load ptr, ptr %cr_lp_p, align 8
  %cr_lsk = load i32, ptr %cr_lp, align 4
  %cr_is_lcr = icmp eq i32 %cr_lsk, 2
  br i1 %cr_is_lcr, label %cr_do_flat, label %cr_mk_pair

cr_do_flat:
  %cr_lcnt_p = getelementptr inbounds %LazySetObj, ptr %cr_lp, i32 0, i32 6
  %cr_lcnt = load i64, ptr %cr_lcnt_p, align 8
  %cr_lfac_p = getelementptr inbounds %LazySetObj, ptr %cr_lp, i32 0, i32 2
  %cr_lfac = load ptr, ptr %cr_lfac_p, align 8
  %cr_ncnt = add i64 %cr_lcnt, 1
  %cr_fbytes = shl i64 %cr_ncnt, 3
  %cr_nfac = call ptr @arena_alloc(ptr %arena, i64 %cr_fbytes)
  %cr_cbytes = shl i64 %cr_lcnt, 3
  call ptr @rt_memcpy(ptr %cr_nfac, ptr %cr_lfac, i64 %cr_cbytes)
  %cr_last = getelementptr inbounds ptr, ptr %cr_nfac, i64 %cr_lcnt
  store ptr %rhs, ptr %cr_last, align 8
  %rv_cr_flat = call ptr @val_make_lazy_set(ptr %arena, i32 2, ptr %cr_nfac, ptr null, ptr null, ptr null, i64 %cr_ncnt)
  br i1 %cr_both_fin, label %cr_flat_fin, label %cr_flat_ret
cr_flat_fin:
  %cr_flso_p = getelementptr inbounds %Val, ptr %rv_cr_flat, i32 0, i32 5
  %cr_flso = load ptr, ptr %cr_flso_p, align 8
  %cr_flf_p = getelementptr inbounds %LazySetObj, ptr %cr_flso, i32 0, i32 1
  store i32 1, ptr %cr_flf_p, align 4
  br label %cr_flat_ret
cr_flat_ret:
  ret ptr %rv_cr_flat

cr_mk_pair:
  %cr_pfac = call ptr @arena_alloc(ptr %arena, i64 16)
  store ptr %lhs, ptr %cr_pfac, align 8
  %cr_pfac1 = getelementptr inbounds ptr, ptr %cr_pfac, i64 1
  store ptr %rhs, ptr %cr_pfac1, align 8
  %rv_cr_pair = call ptr @val_make_lazy_set(ptr %arena, i32 2, ptr %cr_pfac, ptr null, ptr null, ptr null, i64 2)
  br i1 %cr_both_fin, label %cr_pair_fin, label %cr_pair_ret
cr_pair_fin:
  %cr_plso_p = getelementptr inbounds %Val, ptr %rv_cr_pair, i32 0, i32 5
  %cr_plso = load ptr, ptr %cr_plso_p, align 8
  %cr_plf_p = getelementptr inbounds %LazySetObj, ptr %cr_plso, i32 0, i32 1
  store i32 1, ptr %cr_plf_p, align 4
  br label %cr_pair_ret
cr_pair_ret:
  ret ptr %rv_cr_pair

cr_chk_pos:
  %c_pos1 = icmp sgt i64 %n1, 0
  %c_pos2 = icmp sgt i64 %n2, 0
  %c_both = and i1 %c_pos1, %c_pos2
  br i1 %c_both, label %c_chk_lim, label %cr_ret_empty
c_chk_lim:
  %c_lim = call i64 @main_get_max_set_size()
  %c_lok = icmp sgt i64 %c_lim, 0
  br i1 %c_lok, label %c_div, label %outer
c_div:
  %c_q = sdiv i64 %c_lim, %n2
  %c_ov = icmp sgt i64 %n1, %c_q
  br i1 %c_ov, label %cr_mk_lazy, label %outer

outer:
  %i = phi i64 [ 0, %c_chk_lim ], [ 0, %c_div ], [ %ni, %outer_next ]
  %odone = icmp sge i64 %i, %n1
  br i1 %odone, label %finish, label %outer_body

outer_body:
  %s1 = getelementptr inbounds ptr, ptr %a1, i64 %i
  %e1 = load ptr, ptr %s1, align 8
  store ptr %e1, ptr %pair, align 8
  br label %inner

inner:
  %j = phi i64 [ 0, %outer_body ], [ %nj, %cross_push_tuple ]
  %idone = icmp sge i64 %j, %n2
  br i1 %idone, label %outer_next, label %inner_body

inner_body:
  %s2 = getelementptr inbounds ptr, ptr %a2, i64 %j
  %e2 = load ptr, ptr %s2, align 8
  %p1 = getelementptr inbounds [2 x ptr], ptr %pair, i64 0, i64 1
  store ptr %e2, ptr %p1, align 8
  br i1 %flatten, label %cross_flat_tuple, label %cross_pair_tuple
cross_pair_tuple:
  %pair_tup = call ptr @val_make_seq(ptr %arena, ptr %pair, i64 2)
  br label %cross_push_tuple
cross_flat_tuple:
  %oldlen_p = getelementptr inbounds %Val, ptr %e1, i32 0, i32 3
  %oldlen = load i64, ptr %oldlen_p, align 8
  %olddata_p = getelementptr inbounds %Val, ptr %e1, i32 0, i32 5
  %olddata = load ptr, ptr %olddata_p, align 8
  %newlen = add i64 %oldlen, 1
  %newbytes = shl i64 %newlen, 3
  %tupledata = call ptr @arena_alloc(ptr %arena, i64 %newbytes)
  %oldbytes = shl i64 %oldlen, 3
  call ptr @rt_memcpy(ptr %tupledata, ptr %olddata, i64 %oldbytes)
  %newslot = getelementptr inbounds ptr, ptr %tupledata, i64 %oldlen
  store ptr %e2, ptr %newslot, align 8
  %flat_tup = call ptr @val_make_seq(ptr %arena, ptr %tupledata, i64 %newlen)
  br label %cross_push_tuple
cross_push_tuple:
  %tup = phi ptr [ %pair_tup, %cross_pair_tuple ], [ %flat_tup, %cross_flat_tuple ]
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
  %fs_res_null = icmp eq ptr %res, null
  br i1 %fs_res_null, label %fs_cmp_err, label %fs_res_ok

fs_cmp_err:
  %fs_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

fs_res_ok:
  ret ptr %res
}

; f @@ g: function merge (f takes precedence on overlapping keys)
define internal ptr @eval_func_merge(ptr %arena, ptr %f, ptr %g) {
entry:
  %kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %kv, i8 0, i64 24)
  %df = call ptr @val_func_domain(ptr %arena, ptr %f)
  %dg = call ptr @val_func_domain(ptr %arena, ptr %g)
  %df_null = icmp eq ptr %df, null
  %dg_null = icmp eq ptr %dg, null
  %d_bad = or i1 %df_null, %dg_null
  br i1 %d_bad, label %ret_err, label %do_arr

ret_err:
  ret ptr null

do_arr:
  %nf_p = alloca i64, align 8
  %ng_p = alloca i64, align 8
  %af = call ptr @val_set_to_array(ptr %arena, ptr %df, ptr %nf_p)
  %ag = call ptr @val_set_to_array(ptr %arena, ptr %dg, ptr %ng_p)
  %nf = load i64, ptr %nf_p, align 8
  %ng = load i64, ptr %ng_p, align 8
  br label %loop_f

loop_f:
  %i = phi i64 [ 0, %do_arr ], [ %ni, %body_f ]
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
  ; Sequences are functions with domain 1..n, including functions produced
  ; by function constructors. Normalize both operands via @val_as_seq.
  %asq = call ptr @val_as_seq(ptr %arena, ptr %a)
  %bsq = call ptr @val_as_seq(ptr %arena, ptr %b)
  %a_ok = icmp ne ptr %asq, null
  %b_ok = icmp ne ptr %bsq, null
  %both_seq = and i1 %a_ok, %b_ok
  br i1 %both_seq, label %concat_lengths, label %concat_error
concat_lengths:
  %p_lena = getelementptr inbounds %Val, ptr %asq, i32 0, i32 3
  %lena = load i64, ptr %p_lena, align 8
  %p_lenb = getelementptr inbounds %Val, ptr %bsq, i32 0, i32 3
  %lenb = load i64, ptr %p_lenb, align 8
  %p_da = getelementptr inbounds %Val, ptr %asq, i32 0, i32 5
  %da = load ptr, ptr %p_da, align 8
  %p_db = getelementptr inbounds %Val, ptr %bsq, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %tot = add i64 %lena, %lenb
  %bytes = shl i64 %tot, 3
  %arr = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %ha = icmp sgt i64 %lena, 0
  br i1 %ha, label %concat_cpa, label %concat_chk_b
concat_cpa:
  %ba = shl i64 %lena, 3
  call ptr @rt_memcpy(ptr %arr, ptr %da, i64 %ba)
  br label %concat_chk_b
concat_chk_b:
  %hb = icmp sgt i64 %lenb, 0
  br i1 %hb, label %concat_cpb, label %concat_done
concat_cpb:
  %bb = shl i64 %lenb, 3
  %dst_b = getelementptr inbounds ptr, ptr %arr, i64 %lena
  call ptr @rt_memcpy(ptr %dst_b, ptr %db, i64 %bb)
  br label %concat_done
concat_done:
  %qres = call ptr @val_make_seq(ptr %arena, ptr %arr, i64 %tot)
  ret ptr %qres
concat_error:
  %err = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %err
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
  %fset_vals = call ptr @arena_alloc(ptr %arena, i64 %fkeys_b)
  %fsym_b = shl i64 %count, 2
  %fsyms = call ptr @arena_alloc(ptr %arena, i64 %fsym_b)
  %flens = call ptr @arena_alloc(ptr %arena, i64 %fkeys_b)
  %kv_b = shl i64 %count, 4
  %cur_kvs = call ptr @arena_alloc(ptr %arena, i64 %kv_b)
  %tmp_len = alloca i64, align 8
  br label %prep_loop

prep_loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %prep_ok_store ]
  %rs_has_empty = phi i1 [ false, %entry ], [ %rs_he1, %prep_ok_store ]
  %rs_has_inf = phi i1 [ false, %entry ], [ %rs_hi1, %prep_ok_store ]
  %pdone = icmp sge i64 %i, %count
  br i1 %pdone, label %do_rec, label %prep_body

prep_body:
  %fslot = getelementptr inbounds ptr, ptr %fields, i64 %i
  %fnode = load ptr, ptr %fslot, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %fsym_s = getelementptr inbounds i32, ptr %fsyms, i64 %i
  store i32 %fsym, ptr %fsym_s, align 4
  %kval = call ptr @val_make_str(ptr %arena, i32 %fsym)
  %ks = getelementptr inbounds ptr, ptr %fkeys, i64 %i
  store ptr %kval, ptr %ks, align 8
  %p_c0 = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %sval = call ptr @eval_expr(ptr %arena, ptr %env, ptr %c0)
  %err = icmp eq ptr %sval, null
  br i1 %err, label %ret_null, label %prep_ok

prep_ok:
  %fvs = getelementptr inbounds ptr, ptr %fset_vals, i64 %i
  store ptr %sval, ptr %fvs, align 8
  %sarr = call ptr @val_set_to_array(ptr %arena, ptr %sval, ptr %tmp_len)
  %slen = load i64, ptr %tmp_len, align 8
  %slen_t = icmp eq i64 %slen, -1
  br i1 %slen_t, label %rs_type_err, label %prep_ok_store

rs_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

prep_ok_store:
  %rs_e0 = icmp eq i64 %slen, 0
  %rs_i0 = icmp slt i64 %slen, 0
  %rs_he1 = or i1 %rs_has_empty, %rs_e0
  %rs_hi1 = or i1 %rs_has_inf, %rs_i0
  %ss = getelementptr inbounds ptr, ptr %fsets, i64 %i
  store ptr %sarr, ptr %ss, align 8
  %ls = getelementptr inbounds i64, ptr %flens, i64 %i
  store i64 %slen, ptr %ls, align 8
  %ni = add i64 %i, 1
  br label %prep_loop

do_rec:
  br i1 %rs_has_empty, label %rs_ret_empty, label %do_rec_chk_inf

rs_ret_empty:
  %rv_rs_e = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %rv_rs_e

do_rec_chk_inf:
  br i1 %rs_has_inf, label %rs_mk_lazy, label %do_rec_lim

do_rec_lim:
  %rs_lim = call i64 @main_get_max_set_size()
  %rs_lok = icmp sgt i64 %rs_lim, 0
  br i1 %rs_lok, label %rs_chk_loop, label %do_rec_go

rs_chk_loop:
  %rs_ci = phi i64 [ 0, %do_rec_lim ], [ %rs_cni, %rs_chk_step ]
  %rs_prod = phi i64 [ 1, %do_rec_lim ], [ %rs_nprod, %rs_chk_step ]
  %rs_cdone = icmp sge i64 %rs_ci, %count
  br i1 %rs_cdone, label %do_rec_go, label %rs_chk_body

rs_chk_body:
  %rs_lp = getelementptr inbounds i64, ptr %flens, i64 %rs_ci
  %rs_lv = load i64, ptr %rs_lp, align 8
  %rs_lz = icmp sle i64 %rs_lv, 0
  br i1 %rs_lz, label %do_rec_go, label %rs_chk_mul

rs_chk_mul:
  %rs_q = sdiv i64 %rs_lim, %rs_lv
  %rs_ov = icmp sgt i64 %rs_prod, %rs_q
  br i1 %rs_ov, label %rs_mk_lazy, label %rs_chk_step

rs_chk_step:
  %rs_nprod = mul i64 %rs_prod, %rs_lv
  %rs_cni = add i64 %rs_ci, 1
  br label %rs_chk_loop

rs_mk_lazy:
  ; Insertion sort (fsyms, fset_vals) ascending by sym_id for canonical val_cmp
  br label %rs_sort_outer

rs_sort_outer:
  %si = phi i64 [ 1, %rs_mk_lazy ], [ %sni, %rs_sort_outer_next ]
  %sdone = icmp sge i64 %si, %count
  br i1 %sdone, label %rs_sort_done, label %rs_sort_body

rs_sort_body:
  %sk_p = getelementptr inbounds i32, ptr %fsyms, i64 %si
  %sv_p = getelementptr inbounds ptr, ptr %fset_vals, i64 %si
  %skey = load i32, ptr %sk_p, align 4
  %sval_i = load ptr, ptr %sv_p, align 8
  br label %rs_sort_inner

rs_sort_inner:
  %sj = phi i64 [ %si, %rs_sort_body ], [ %sj_m1, %rs_sort_shift ]
  %sj_pos = icmp sgt i64 %sj, 0
  br i1 %sj_pos, label %rs_sort_cmp, label %rs_sort_outer_next

rs_sort_cmp:
  %sj_m1 = sub i64 %sj, 1
  %sjk_p = getelementptr inbounds i32, ptr %fsyms, i64 %sj_m1
  %sjk = load i32, ptr %sjk_p, align 4
  %need_sh = icmp sgt i32 %sjk, %skey
  br i1 %need_sh, label %rs_sort_shift, label %rs_sort_outer_next

rs_sort_shift:
  %sjv_p = getelementptr inbounds ptr, ptr %fset_vals, i64 %sj_m1
  %sjv = load ptr, ptr %sjv_p, align 8
  %djk_p = getelementptr inbounds i32, ptr %fsyms, i64 %sj
  %djv_p = getelementptr inbounds ptr, ptr %fset_vals, i64 %sj
  store i32 %sjk, ptr %djk_p, align 4
  store ptr %sjv, ptr %djv_p, align 8
  br label %rs_sort_inner

rs_sort_outer_next:
  %dfk_p = getelementptr inbounds i32, ptr %fsyms, i64 %sj
  %dfv_p = getelementptr inbounds ptr, ptr %fset_vals, i64 %sj
  store i32 %skey, ptr %dfk_p, align 4
  store ptr %sval_i, ptr %dfv_p, align 8
  %sni = add i64 %si, 1
  br label %rs_sort_outer

rs_sort_done:
  %rv_rs_ls = call ptr @val_make_lazy_set(ptr %arena, i32 3, ptr %fsyms, ptr %fset_vals, ptr null, ptr null, i64 %count)
  br i1 %rs_has_inf, label %rs_lazy_ret, label %rs_lazy_fin
rs_lazy_fin:
  %rs_lso_p = getelementptr inbounds %Val, ptr %rv_rs_ls, i32 0, i32 5
  %rs_lso = load ptr, ptr %rs_lso_p, align 8
  %rs_lf_p = getelementptr inbounds %LazySetObj, ptr %rs_lso, i32 0, i32 1
  store i32 1, ptr %rs_lf_p, align 4
  br label %rs_lazy_ret
rs_lazy_ret:
  ret ptr %rv_rs_ls

do_rec_go:
  call i32 @eval_rec_set_rec(ptr %arena, ptr %fkeys, ptr %fsets, ptr %flens, i64 %count, i64 0, ptr %cur_kvs, ptr %vec)
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  %fs_res_null = icmp eq ptr %res, null
  br i1 %fs_res_null, label %fs_cmp_err, label %fs_res_ok

fs_cmp_err:
  %fs_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

fs_res_ok:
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
  %em_pos = icmp sgt i64 %dlen, 0
  br i1 %em_pos, label %emit_chk_seq, label %emit_fn

emit_chk_seq:
  %em_k0 = load ptr, ptr %cur_kvs, align 8
  %em_t0 = load i32, ptr %em_k0, align 4
  %em_i0 = icmp eq i32 %em_t0, 1
  br i1 %em_i0, label %emit_chk_seq2, label %emit_fn

emit_chk_seq2:
  %p_emv0 = getelementptr inbounds %Val, ptr %em_k0, i32 0, i32 3
  %emv0 = load i64, ptr %p_emv0, align 8
  %em_eq1 = icmp eq i64 %emv0, 1
  %em_last = sub i64 %dlen, 1
  %em_klp = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %em_last, i32 0
  %em_kl = load ptr, ptr %em_klp, align 8
  %em_tl = load i32, ptr %em_kl, align 4
  %em_il = icmp eq i32 %em_tl, 1
  %em_c1 = and i1 %em_eq1, %em_il
  br i1 %em_c1, label %emit_chk_seq3, label %emit_fn

emit_chk_seq3:
  %p_emvl = getelementptr inbounds %Val, ptr %em_kl, i32 0, i32 3
  %emvl = load i64, ptr %p_emvl, align 8
  %em_eqn = icmp eq i64 %emvl, %dlen
  br i1 %em_eqn, label %emit_seq, label %emit_fn

emit_seq:
  %em_sb = shl i64 %dlen, 3
  %em_sarr = call ptr @arena_alloc(ptr %arena, i64 %em_sb)
  br label %emit_seq_loop

emit_seq_loop:
  %em_si = phi i64 [ 0, %emit_seq ], [ %em_sni, %emit_seq_step ]
  %em_sd = icmp sge i64 %em_si, %dlen
  br i1 %em_sd, label %emit_seq_done, label %emit_seq_step

emit_seq_step:
  %em_vp = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %em_si, i32 1
  %em_vv = load ptr, ptr %em_vp, align 8
  %em_dp = getelementptr inbounds ptr, ptr %em_sarr, i64 %em_si
  store ptr %em_vv, ptr %em_dp, align 8
  %em_sni = add i64 %em_si, 1
  br label %emit_seq_loop

emit_seq_done:
  %sq_fn = call ptr @val_make_seq(ptr %arena, ptr %em_sarr, i64 %dlen)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %sq_fn)
  ret void

emit_fn:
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
  %fs_d_inf = icmp slt i64 %dlen, 0
  %fs_c_inf = icmp slt i64 %clen, 0
  %fs_any_inf = or i1 %fs_d_inf, %fs_c_inf
  br i1 %fs_any_inf, label %fs_inf_err, label %fs_chk_lim

fs_inf_err:
  %fs_t1 = icmp eq i64 %dlen, -1
  %fs_t2 = icmp eq i64 %clen, -1
  %fs_ist = or i1 %fs_t1, %fs_t2
  br i1 %fs_ist, label %fs_type_err, label %fs_chk_empty_over_inf

fs_type_err:
  call ptr @eval_err(ptr @.str_err_type, i32 0)
  ret ptr null

fs_chk_empty_over_inf:
  %fs_dz = icmp eq i64 %dlen, 0
  br i1 %fs_dz, label %fs_ret_empty_fn_set, label %fs_chk_cz

fs_chk_cz:
  %fs_cz = icmp eq i64 %clen, 0
  br i1 %fs_cz, label %fs_ret_empty_set, label %fs_mk_lazy

fs_ret_empty_fn_set:
  %fs_ef = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %fs_efa = call ptr @arena_alloc(ptr %arena, i64 8)
  store ptr %fs_ef, ptr %fs_efa, align 8
  %rv_fs_efs = call ptr @val_make_set(ptr %arena, ptr %fs_efa, i64 1)
  ret ptr %rv_fs_efs

fs_ret_empty_set:
  %rv_fs_es = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %rv_fs_es

fs_mk_lazy:
  %rv_fs_ls = call ptr @val_make_lazy_set(ptr %arena, i32 4, ptr %dom_v, ptr %cod_v, ptr null, ptr null, i64 0)
  br i1 %fs_any_inf, label %fs_lazy_ret, label %fs_lazy_fin
fs_lazy_fin:
  %fs_lso_p = getelementptr inbounds %Val, ptr %rv_fs_ls, i32 0, i32 5
  %fs_lso = load ptr, ptr %fs_lso_p, align 8
  %fs_lf_p = getelementptr inbounds %LazySetObj, ptr %fs_lso, i32 0, i32 1
  store i32 1, ptr %fs_lf_p, align 4
  br label %fs_lazy_ret
fs_lazy_ret:
  ret ptr %rv_fs_ls

fs_chk_lim:
  %fs_dz2 = icmp eq i64 %dlen, 0
  br i1 %fs_dz2, label %fs_ret_empty_fn_set, label %fs_chk_cz2

fs_chk_cz2:
  %fs_cz2 = icmp eq i64 %clen, 0
  br i1 %fs_cz2, label %fs_ret_empty_set, label %fs_chk_lim2

fs_chk_lim2:
  %fs_lim = call i64 @main_get_max_set_size()
  %fs_lok = icmp sgt i64 %fs_lim, 0
  %fs_dpos = icmp sgt i64 %dlen, 0
  %fs_cpos = icmp sgt i64 %clen, 1
  %fs_dochk1 = and i1 %fs_lok, %fs_dpos
  %fs_dochk = and i1 %fs_dochk1, %fs_cpos
  br i1 %fs_dochk, label %fs_chk_loop, label %fs_alloc

fs_chk_loop:
  %fs_ci = phi i64 [ 0, %fs_chk_lim2 ], [ %fs_cni, %fs_chk_step ]
  %fs_prod = phi i64 [ 1, %fs_chk_lim2 ], [ %fs_nprod, %fs_chk_step ]
  %fs_cdone = icmp sge i64 %fs_ci, %dlen
  br i1 %fs_cdone, label %fs_alloc, label %fs_chk_body

fs_chk_body:
  %fs_q = sdiv i64 %fs_lim, %clen
  %fs_ov = icmp sgt i64 %fs_prod, %fs_q
  br i1 %fs_ov, label %fs_mk_lazy, label %fs_chk_step

fs_chk_step:
  %fs_nprod = mul i64 %fs_prod, %clen
  %fs_cni = add i64 %fs_ci, 1
  br label %fs_chk_loop

fs_fail:
  call ptr @eval_err(ptr @.str_err_maxset, i32 0)
  ret ptr null

fs_alloc:
  %has_d = icmp sgt i64 %dlen, 0
  %kv_b = shl i64 %dlen, 4
  %alloc_b = select i1 %has_d, i64 %kv_b, i64 16
  %cur_kvs = call ptr @arena_alloc(ptr %arena, i64 %alloc_b)
  call void @eval_func_set_rec(ptr %arena, ptr %darr, i64 %dlen, ptr %carr, i64 %clen, i64 0, ptr %cur_kvs, ptr %vec)
  %items = load ptr, ptr %vec, align 8
  %p_len = getelementptr inbounds %PtrVec, ptr %vec, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %res = call ptr @val_make_set(ptr %arena, ptr %items, i64 %len)
  %fs_res_null = icmp eq ptr %res, null
  br i1 %fs_res_null, label %fs_cmp_err, label %fs_res_ok

fs_cmp_err:
  %fs_ce = call i32 @val_take_cmp_err()
  call ptr @eval_err(ptr @.str_err_cmp, i32 0)
  ret ptr null

fs_res_ok:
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
  %old_t = call ptr @loc_swap(i32 %vsym, ptr %vel)
  %nvi = add i64 %vi, 1
  %r2 = call i32 @eval_tuple_bind_rec(ptr %arena, ptr %nenv, ptr %var_syms, i64 %nvars, i64 %nvi, ptr %tup_elems, ptr %bounds, i64 %next_b_idx, i64 %b_cnt, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len)
  call void @loc_restore(i32 %vsym, ptr %old_t)
  ret i32 %r2
}

; Lazy streaming over SUBSET S for action \E (mode=4) — avoids O(2^|S|) materialization.
define internal i32 @eval_subset_stream_rec(ptr %arena, ptr %env, ptr %sarr, i64 %slen, i64 %idx, ptr %cur_elems, i64 %cur_len, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v) {
entry:
  %st = load i32, ptr @g_stream_stop, align 4
  %is_st = icmp ne i32 %st, 0
  br i1 %is_st, label %ret_0, label %chk_done

chk_done:
  %done = icmp sge i64 %idx, %slen
  br i1 %done, label %emit, label %branch

emit:
  %sub_p_u = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %sub_su = load i64, ptr %sub_p_u, align 8
  %sub_is_m4 = icmp eq i32 %mode, 4
  br i1 %sub_is_m4, label %emit_chk_ol, label %emit_run

emit_chk_ol:
  %sub_ol_p = getelementptr inbounds %ActionExistsCtx, ptr %acc, i32 0, i32 2
  %sub_ol = load ptr, ptr %sub_ol_p, align 8
  %sub_is_str = icmp eq ptr %sub_ol, null
  %sub_big = icmp sgt i64 %slen, 10
  %sub_rec_ok = and i1 %sub_is_str, %sub_big
  br label %emit_run

emit_run:
  %sub_can_reclaim = phi i1 [ false, %emit ], [ %sub_rec_ok, %emit_chk_ol ]
  %sub_v = call ptr @val_make_set_presorted(ptr %arena, ptr %cur_elems, i64 %cur_len)
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %cur_sym, ptr %sub_v, i32 0)
  call void @loc_restore(i32 %cur_sym, ptr %sub_v)
  %kslot = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %sub_v, ptr %kslot, align 8
  br i1 %sub_can_reclaim, label %emit_rec_enter, label %emit_no_rec

emit_rec_enter:
  %sub_rc0 = load i32, ptr @g_in_arena_reclaim, align 4
  %sub_rc1 = add i32 %sub_rc0, 1
  store i32 %sub_rc1, ptr @g_in_arena_reclaim, align 4
  %er_rec = call i32 @eval_bounds_iter(ptr %arena, ptr %nenv, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_v)
  store i32 %sub_rc0, ptr @g_in_arena_reclaim, align 4
  call void @eval_clear_state_cache()
  store i64 %sub_su, ptr %sub_p_u, align 8
  ret i32 %er_rec

emit_no_rec:
  %er = call i32 @eval_bounds_iter(ptr %arena, ptr %nenv, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_v)
  ret i32 %er

branch:
  %idx1 = add i64 %idx, 1
  %r0 = call i32 @eval_subset_stream_rec(ptr %arena, ptr %env, ptr %sarr, i64 %slen, i64 %idx1, ptr %cur_elems, i64 %cur_len, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v)
  %r0_stop = icmp ne i32 %r0, 0
  br i1 %r0_stop, label %ret_r0, label %incl

ret_r0:
  ret i32 %r0

incl:
  %st2 = load i32, ptr @g_stream_stop, align 4
  %is_st2 = icmp ne i32 %st2, 0
  br i1 %is_st2, label %ret_0, label %incl_go

incl_go:
  %sp = getelementptr inbounds ptr, ptr %sarr, i64 %idx
  %sv = load ptr, ptr %sp, align 8
  %dp = getelementptr inbounds ptr, ptr %cur_elems, i64 %cur_len
  store ptr %sv, ptr %dp, align 8
  %cl1 = add i64 %cur_len, 1
  %r1 = call i32 @eval_subset_stream_rec(ptr %arena, ptr %env, ptr %sarr, i64 %slen, i64 %idx1, ptr %cur_elems, i64 %cl1, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v)
  ret i32 %r1

ret_0:
  ret i32 0
}

define internal i32 @eval_recset_stream_rec(ptr %arena, ptr %env, ptr %fkeys, ptr %fsets, ptr %flens, i64 %fcount, i64 %fidx, ptr %cur_kvs, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v) {
entry:
  %st = load i32, ptr @g_stream_stop, align 4
  %is_st = icmp ne i32 %st, 0
  br i1 %is_st, label %ret_0, label %chk_done

chk_done:
  %done = icmp sge i64 %fidx, %fcount
  br i1 %done, label %emit, label %loop_prep

emit:
  %rec_v = call ptr @val_make_record(ptr %arena, ptr %cur_kvs, i64 %fcount)
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %cur_sym, ptr %rec_v, i32 0)
  call void @loc_restore(i32 %cur_sym, ptr %rec_v)
  %kslot = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %rec_v, ptr %kslot, align 8
  %er = call i32 @eval_bounds_iter(ptr %arena, ptr %nenv, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_v)
  ret i32 %er

loop_prep:
  %fkp = getelementptr inbounds ptr, ptr %fkeys, i64 %fidx
  %fk = load ptr, ptr %fkp, align 8
  %fsp = getelementptr inbounds ptr, ptr %fsets, i64 %fidx
  %fs = load ptr, ptr %fsp, align 8
  %flp = getelementptr inbounds i64, ptr %flens, i64 %fidx
  %fl = load i64, ptr %flp, align 8
  %nfidx = add i64 %fidx, 1
  %kv_slot = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %fidx
  %kv_vp = getelementptr inbounds %KVEntry, ptr %kv_slot, i32 0, i32 1
  store ptr %fk, ptr %kv_slot, align 8
  br label %loop

loop:
  %fi = phi i64 [ 0, %loop_prep ], [ %nfi, %next ]
  %fdone = icmp sge i64 %fi, %fl
  br i1 %fdone, label %ret_0, label %body_lbl

body_lbl:
  %st2 = load i32, ptr @g_stream_stop, align 4
  %is_st2 = icmp ne i32 %st2, 0
  br i1 %is_st2, label %ret_0, label %step

step:
  %fvp = getelementptr inbounds ptr, ptr %fs, i64 %fi
  %fv = load ptr, ptr %fvp, align 8
  store ptr %fv, ptr %kv_vp, align 8
  %rr = call i32 @eval_recset_stream_rec(ptr %arena, ptr %env, ptr %fkeys, ptr %fsets, ptr %flens, i64 %fcount, i64 %nfidx, ptr %cur_kvs, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v)
  %rr_stop = icmp ne i32 %rr, 0
  br i1 %rr_stop, label %ret_rr, label %next

ret_rr:
  ret i32 %rr

next:
  %nfi = add i64 %fi, 1
  br label %loop

ret_0:
  ret i32 0
}

; Return codes: 0 = continue, 2 = short-circuit FALSE (\A), 3 = short-circuit TRUE (\E/CHOOSE), -1 = error
; Lazy streaming over [D -> C] for \A (mode=0), \E (mode=1), CHOOSE (mode=5) — avoids O(|C|^|D|) materialization
define internal i32 @eval_func_set_stream_rec(ptr %arena, ptr %env, ptr %darr, i64 %dlen, ptr %carr, i64 %clen, i64 %idx, ptr %cur_kvs, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v) {
entry:
  %done = icmp sge i64 %idx, %dlen
  br i1 %done, label %emit, label %loop_init

emit:
  %em_pos = icmp sgt i64 %dlen, 0
  br i1 %em_pos, label %emit_chk_seq, label %emit_fn

emit_chk_seq:
  %em_k0 = load ptr, ptr %cur_kvs, align 8
  %em_t0 = load i32, ptr %em_k0, align 4
  %em_i0 = icmp eq i32 %em_t0, 1
  br i1 %em_i0, label %emit_chk_seq2, label %emit_fn

emit_chk_seq2:
  %p_emv0 = getelementptr inbounds %Val, ptr %em_k0, i32 0, i32 3
  %emv0 = load i64, ptr %p_emv0, align 8
  %em_eq1 = icmp eq i64 %emv0, 1
  %em_last = sub i64 %dlen, 1
  %em_klp = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %em_last, i32 0
  %em_kl = load ptr, ptr %em_klp, align 8
  %em_tl = load i32, ptr %em_kl, align 4
  %em_il = icmp eq i32 %em_tl, 1
  %em_c1 = and i1 %em_eq1, %em_il
  br i1 %em_c1, label %emit_chk_seq3, label %emit_fn

emit_chk_seq3:
  %p_emvl = getelementptr inbounds %Val, ptr %em_kl, i32 0, i32 3
  %emvl = load i64, ptr %p_emvl, align 8
  %em_eqn = icmp eq i64 %emvl, %dlen
  br i1 %em_eqn, label %emit_seq, label %emit_fn

emit_seq:
  %em_sb = shl i64 %dlen, 3
  %em_sarr = call ptr @arena_alloc(ptr %arena, i64 %em_sb)
  br label %emit_seq_loop

emit_seq_loop:
  %em_si = phi i64 [ 0, %emit_seq ], [ %em_sni, %emit_seq_step ]
  %em_sd = icmp sge i64 %em_si, %dlen
  br i1 %em_sd, label %emit_seq_done, label %emit_seq_step

emit_seq_step:
  %em_vp = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %em_si, i32 1
  %em_vv = load ptr, ptr %em_vp, align 8
  %em_dp = getelementptr inbounds ptr, ptr %em_sarr, i64 %em_si
  store ptr %em_vv, ptr %em_dp, align 8
  %em_sni = add i64 %em_si, 1
  br label %emit_seq_loop

emit_seq_done:
  %sq_fn = call ptr @val_make_seq(ptr %arena, ptr %em_sarr, i64 %dlen)
  br label %do_call

emit_fn:
  %fn = call ptr @val_make_func(ptr %arena, ptr %cur_kvs, i64 %dlen)
  br label %do_call

do_call:
  %el = phi ptr [ %sq_fn, %emit_seq_done ], [ %fn, %emit_fn ]
  %kslot_v = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %el, ptr %kslot_v, align 8
  %nenv_v = alloca %Env, align 8
  call void @env_push(ptr %nenv_v, ptr %env, i32 %cur_sym, ptr %el, i32 0)
  call void @loc_restore(i32 %cur_sym, ptr %el)
  %vr = call i32 @eval_bounds_iter(ptr %arena, ptr %nenv_v, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_v)
  ret i32 %vr

loop_init:
  %dslot = getelementptr inbounds ptr, ptr %darr, i64 %idx
  %dk = load ptr, ptr %dslot, align 8
  %kv_slot = getelementptr inbounds %KVEntry, ptr %cur_kvs, i64 %idx
  store ptr %dk, ptr %kv_slot, align 8
  %kv_vp = getelementptr inbounds %KVEntry, ptr %kv_slot, i32 0, i32 1
  %nidx = add i64 %idx, 1
  br label %loop

loop:
  %ci = phi i64 [ 0, %loop_init ], [ %nci, %next ]
  %ldone = icmp sge i64 %ci, %clen
  br i1 %ldone, label %ret_0, label %loop_body

loop_body:
  ; For CHOOSE (mode==5), rotate starting codomain index by (idx+1)%clen (bijective, deterministic, hits cycles/bijections on iter #1!)
  %is_ch5 = icmp eq i32 %mode, 5
  %ci_rot0 = add i64 %ci, %idx
  %ci_rot1 = add i64 %ci_rot0, 1
  %ci_mod = srem i64 %ci_rot1, %clen
  %ci_eff = select i1 %is_ch5, i64 %ci_mod, i64 %ci
  %cslot = getelementptr inbounds ptr, ptr %carr, i64 %ci_eff
  %cv = load ptr, ptr %cslot, align 8
  store ptr %cv, ptr %kv_vp, align 8
  %rr = call i32 @eval_func_set_stream_rec(ptr %arena, ptr %env, ptr %darr, i64 %dlen, ptr %carr, i64 %clen, i64 %nidx, ptr %cur_kvs, i32 %cur_sym, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %nkl_v)
  %stop = icmp ne i32 %rr, 0
  br i1 %stop, label %ret_rr, label %next

ret_rr:
  ret i32 %rr

next:
  %nci = add i64 %ci, 1
  br label %loop

ret_0:
  ret i32 0
}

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
  %ar = call i32 @eval_action_branch_undo(ptr %arena, ptr %env, ptr %body, ptr %act_ps, i32 %is_init, ptr %olist)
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
  ; Lazy [D -> C] streaming for \A (0), \E (1), CHOOSE (5) on single non-tuple bound
  %dom_k = load i32, ptr %dom_ast, align 4
  %is_fset = icmp eq i32 %dom_k, 35
  %m_is0 = icmp eq i32 %mode, 0
  %m_is1 = icmp eq i32 %mode, 1
  %m_is5 = icmp eq i32 %mode, 5
  %m_01 = or i1 %m_is0, %m_is1
  %m_ok = or i1 %m_01, %m_is5
  %try_fs = and i1 %is_fset, %m_ok
  br i1 %try_fs, label %fs_stream_chk, label %sub_stream_pre

sub_stream_pre:
  %is_un10 = icmp eq i32 %dom_k, 10
  %m_is4 = icmp eq i32 %mode, 4
  %m_sub_ok = or i1 %m_is4, %m_ok
  %try_sub = and i1 %is_un10, %m_sub_ok
  br i1 %try_sub, label %sub_stream_chk, label %recset_stream_pre

sub_stream_chk:
  %p_sub_op = getelementptr inbounds %AstNode, ptr %dom_ast, i32 0, i32 1
  %sub_op = load i32, ptr %p_sub_op, align 4
  %is_sub3 = icmp eq i32 %sub_op, 3
  %p_sub_fl = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 3
  %sub_fl = load i32, ptr %p_sub_fl, align 4
  %sub_nt = icmp eq i32 %sub_fl, 0
  %p_sub_vc = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %sub_vc = load i64, ptr %p_sub_vc, align 8
  %sub_1v = icmp sle i64 %sub_vc, 1
  %sub_ok1 = and i1 %is_sub3, %sub_nt
  %sub_go = and i1 %sub_ok1, %sub_1v
  br i1 %sub_go, label %sub_stream_do, label %recset_stream_pre

sub_stream_do:
  %p_sub_base = getelementptr inbounds %AstNode, ptr %dom_ast, i32 0, i32 5
  %sub_base_ast = load ptr, ptr %p_sub_base, align 8
  %sub_bv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sub_base_ast)
  %sub_bn = icmp eq ptr %sub_bv, null
  br i1 %sub_bn, label %ret_err, label %sub_stream_run

sub_stream_run:
  %sub_slp = alloca i64, align 8
  %sub_sarr = call ptr @val_set_to_array(ptr %arena, ptr %sub_bv, ptr %sub_slp)
  %sub_slen = load i64, ptr %sub_slp, align 8
  %sub_inf = icmp slt i64 %sub_slen, 0
  br i1 %sub_inf, label %err_inf, label %sub_stream_go

sub_stream_go:
  %p_sub_sym = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %sub_sym = load i32, ptr %p_sub_sym, align 4
  %sub_nb = add i64 %b_idx, 1
  %sub_nkl = add i64 %key_len, 1
  ; Fast-path: \E s \in SUBSET S : (s = E /\ ...) where E is independent of s and primes
  %sub_is_m4 = icmp eq i32 %mode, 4
  %sub_is_last = icmp sge i64 %sub_nb, %b_cnt
  %sub_try_eq = and i1 %sub_is_m4, %sub_is_last
  br i1 %sub_try_eq, label %sub_chk_eq_match, label %sub_stream_alloc

sub_chk_eq_match:
  %sub_eq_rhs = call ptr @eval_find_sym_eq_target(ptr %body, i32 %sub_sym)
  %sub_has_eq = icmp ne ptr %sub_eq_rhs, null
  br i1 %sub_has_eq, label %sub_eq_eval, label %sub_stream_alloc

sub_eq_eval:
  %sub_tv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sub_eq_rhs)
  %sub_tv_n = icmp eq ptr %sub_tv, null
  br i1 %sub_tv_n, label %ret_err, label %sub_eq_chk_set

sub_eq_chk_set:
  %sub_tv_t = load i32, ptr %sub_tv, align 4
  %sub_tv_s = icmp eq i32 %sub_tv_t, 4
  %sub_tv_iv = icmp eq i32 %sub_tv_t, 8
  %sub_tv_is_set = or i1 %sub_tv_s, %sub_tv_iv
  br i1 %sub_tv_is_set, label %sub_eq_chk_sub, label %sub_stream_alloc

sub_eq_chk_sub:
  %sub_is_sub = call i32 @eval_set_subset(ptr %arena, ptr %sub_tv, ptr %sub_bv)
  %sub_sub_err = icmp slt i32 %sub_is_sub, 0
  br i1 %sub_sub_err, label %ret_err, label %sub_eq_chk_hit

sub_eq_chk_hit:
  %sub_sub_ok = icmp ne i32 %sub_is_sub, 0
  br i1 %sub_sub_ok, label %sub_eq_bind, label %ret_cont

sub_eq_bind:
  %sub_eq_old = call ptr @loc_swap(i32 %sub_sym, ptr %sub_tv)
  %sub_eq_nenv = alloca %Env, align 8
  call void @env_push(ptr %sub_eq_nenv, ptr %env, i32 %sub_sym, ptr %sub_tv, i32 0)
  %sub_eq_kslot = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %sub_tv, ptr %sub_eq_kslot, align 8
  %sub_eq_res = call i32 @eval_bounds_iter(ptr %arena, ptr %sub_eq_nenv, ptr %bounds, i64 %sub_nb, i64 %b_cnt, i64 0, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %sub_nkl)
  call void @loc_restore(i32 %sub_sym, ptr %sub_eq_old)
  ret i32 %sub_eq_res

sub_stream_alloc:
  %sub_eb0 = shl i64 %sub_slen, 3
  %sub_eb_nz = icmp sgt i64 %sub_eb0, 0
  %sub_eb = select i1 %sub_eb_nz, i64 %sub_eb0, i64 8
  %sub_elems = call ptr @arena_alloc(ptr %arena, i64 %sub_eb)
  %sub_old = call ptr @loc_swap(i32 %sub_sym, ptr null)
  %sub_res = call i32 @eval_subset_stream_rec(ptr %arena, ptr %env, ptr %sub_sarr, i64 %sub_slen, i64 0, ptr %sub_elems, i64 0, i32 %sub_sym, ptr %bounds, i64 %sub_nb, i64 %b_cnt, i64 0, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %sub_nkl)
  call void @loc_restore(i32 %sub_sym, ptr %sub_old)
  ret i32 %sub_res

fs_stream_chk:
  %p_fs_fl = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 3
  %fs_fl = load i32, ptr %p_fs_fl, align 4
  %fs_nt = icmp eq i32 %fs_fl, 0
  %p_fs_vc = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %fs_vc = load i64, ptr %p_fs_vc, align 8
  %fs_1v = icmp sle i64 %fs_vc, 1
  %fs_go = and i1 %fs_nt, %fs_1v
  br i1 %fs_go, label %fs_stream_do, label %eval_dom_mat

recset_stream_pre:
  %p_rs_fl = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 3
  %rs_fl = load i32, ptr %p_rs_fl, align 4
  %rs_nt = icmp eq i32 %rs_fl, 0
  %p_rs_vc = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %rs_vc = load i64, ptr %p_rs_vc, align 8
  %rs_1v = icmp sle i64 %rs_vc, 1
  %rs_bnd_ok = and i1 %rs_nt, %rs_1v
  br i1 %rs_bnd_ok, label %recset_chk_ast, label %eval_dom_mat

recset_chk_ast:
  %rs_is_direct = icmp eq i32 %dom_k, 31
  br i1 %rs_is_direct, label %recset_prepare, label %recset_chk_ident

recset_chk_ident:
  %rs_is_id = icmp eq i32 %dom_k, 4
  br i1 %rs_is_id, label %recset_chk_resop, label %eval_dom_mat

recset_chk_resop:
  %p_rs_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %rs_efl = load i32, ptr %p_rs_efl, align 4
  %rs_hsub = and i32 %rs_efl, 32
  %rs_nsub = icmp eq i32 %rs_hsub, 0
  %p_rs_nfl = getelementptr inbounds %AstNode, ptr %dom_ast, i32 0, i32 3
  %rs_nfl = load i32, ptr %p_rs_nfl, align 4
  %rs_fop = and i32 %rs_nfl, 256
  %rs_is_fop = icmp ne i32 %rs_fop, 0
  %rs_try_unw = and i1 %rs_nsub, %rs_is_fop
  br i1 %rs_try_unw, label %recset_unw, label %eval_dom_mat

recset_unw:
  %p_rs_c2 = getelementptr inbounds %AstNode, ptr %dom_ast, i32 0, i32 7
  %rs_op = load ptr, ptr %p_rs_c2, align 8
  %p_rs_ob = getelementptr inbounds %AstNode, ptr %rs_op, i32 0, i32 5
  %rs_ob = load ptr, ptr %p_rs_ob, align 8
  %rs_ob_nn = icmp ne ptr %rs_ob, null
  br i1 %rs_ob_nn, label %recset_unw_k, label %eval_dom_mat

recset_unw_k:
  %rs_ob_k = load i32, ptr %rs_ob, align 4
  %rs_ob_31 = icmp eq i32 %rs_ob_k, 31
  br i1 %rs_ob_31, label %recset_prepare, label %eval_dom_mat

recset_prepare:
  %rs_ast = phi ptr [ %dom_ast, %recset_chk_ast ], [ %rs_ob, %recset_unw_k ]
  %p_rs_flds = getelementptr inbounds %AstNode, ptr %rs_ast, i32 0, i32 8
  %rs_flds = load ptr, ptr %p_rs_flds, align 8
  %p_rs_fcnt = getelementptr inbounds %AstNode, ptr %rs_ast, i32 0, i32 9
  %rs_fcnt = load i64, ptr %p_rs_fcnt, align 8
  %rs_has_f = icmp sgt i64 %rs_fcnt, 0
  br i1 %rs_has_f, label %recset_alloc, label %eval_dom_mat

recset_alloc:
  %rs_kb = shl i64 %rs_fcnt, 3
  %rs_fkeys = call ptr @arena_alloc(ptr %arena, i64 %rs_kb)
  %rs_fsets = call ptr @arena_alloc(ptr %arena, i64 %rs_kb)
  %rs_flens = call ptr @arena_alloc(ptr %arena, i64 %rs_kb)
  %rs_kvb = shl i64 %rs_fcnt, 4
  %rs_cur_kvs = call ptr @arena_alloc(ptr %arena, i64 %rs_kvb)
  %rs_tmplen = alloca i64, align 8
  br label %recset_prep_loop

recset_prep_loop:
  %rsi = phi i64 [ 0, %recset_alloc ], [ %rsni, %recset_prep_store ]
  %rs_has_empty = phi i1 [ false, %recset_alloc ], [ %rs_next_empty, %recset_prep_store ]
  %rs_pdone = icmp sge i64 %rsi, %rs_fcnt
  br i1 %rs_pdone, label %recset_go_chk, label %recset_prep_body

recset_prep_body:
  %rs_fslot = getelementptr inbounds ptr, ptr %rs_flds, i64 %rsi
  %rs_fnode = load ptr, ptr %rs_fslot, align 8
  %p_rs_fsym = getelementptr inbounds %AstNode, ptr %rs_fnode, i32 0, i32 1
  %rs_fsym = load i32, ptr %p_rs_fsym, align 4
  %rs_kval = call ptr @val_make_str(ptr %arena, i32 %rs_fsym)
  %rs_ks = getelementptr inbounds ptr, ptr %rs_fkeys, i64 %rsi
  store ptr %rs_kval, ptr %rs_ks, align 8
  %p_rs_c0 = getelementptr inbounds %AstNode, ptr %rs_fnode, i32 0, i32 5
  %rs_c0 = load ptr, ptr %p_rs_c0, align 8
  %rs_sval = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rs_c0)
  %rs_serr = icmp eq ptr %rs_sval, null
  br i1 %rs_serr, label %ret_err, label %recset_prep_arr

recset_prep_arr:
  %rs_sarr = call ptr @val_set_to_array(ptr %arena, ptr %rs_sval, ptr %rs_tmplen)
  %rs_slen = load i64, ptr %rs_tmplen, align 8
  %rs_sl_neg = icmp slt i64 %rs_slen, 0
  br i1 %rs_sl_neg, label %recset_prep_err, label %recset_prep_store

recset_prep_err:
  %rs_ist = icmp eq i64 %rs_slen, -1
  %rs_msg = select i1 %rs_ist, ptr @.str_err_type, ptr @.str_err_infset
  call ptr @eval_err(ptr %rs_msg, i32 0)
  ret i32 -1

recset_prep_store:
  %rs_ss = getelementptr inbounds ptr, ptr %rs_fsets, i64 %rsi
  store ptr %rs_sarr, ptr %rs_ss, align 8
  %rs_ls = getelementptr inbounds i64, ptr %rs_flens, i64 %rsi
  store i64 %rs_slen, ptr %rs_ls, align 8
  %rs_is_z = icmp sle i64 %rs_slen, 0
  %rs_next_empty = or i1 %rs_has_empty, %rs_is_z
  %rsni = add i64 %rsi, 1
  br label %recset_prep_loop

recset_go_chk:
  br i1 %rs_has_empty, label %ret_cont, label %recset_run

recset_run:
  %p_rs_sym = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %rs_sym = load i32, ptr %p_rs_sym, align 4
  %rs_old = call ptr @loc_swap(i32 %rs_sym, ptr null)
  %rs_nb = add i64 %b_idx, 1
  %rs_nkl = add i64 %key_len, 1
  %rs_res = call i32 @eval_recset_stream_rec(ptr %arena, ptr %env, ptr %rs_fkeys, ptr %rs_fsets, ptr %rs_flens, i64 %rs_fcnt, i64 0, ptr %rs_cur_kvs, i32 %rs_sym, ptr %bounds, i64 %rs_nb, i64 %b_cnt, i64 0, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %rs_nkl)
  call void @loc_restore(i32 %rs_sym, ptr %rs_old)
  ret i32 %rs_res

fs_stream_do:
  %p_fs_d = getelementptr inbounds %AstNode, ptr %dom_ast, i32 0, i32 5
  %fs_d_ast = load ptr, ptr %p_fs_d, align 8
  %p_fs_c = getelementptr inbounds %AstNode, ptr %dom_ast, i32 0, i32 6
  %fs_c_ast = load ptr, ptr %p_fs_c, align 8
  %fs_dv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fs_d_ast)
  %fs_dn = icmp eq ptr %fs_dv, null
  br i1 %fs_dn, label %ret_err, label %fs_stream_c

fs_stream_c:
  %fs_cv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fs_c_ast)
  %fs_cn = icmp eq ptr %fs_cv, null
  br i1 %fs_cn, label %ret_err, label %fs_stream_run

fs_stream_run:
  %fs_dlp = alloca i64, align 8
  %fs_darr = call ptr @val_set_to_array(ptr %arena, ptr %fs_dv, ptr %fs_dlp)
  %fs_dlen = load i64, ptr %fs_dlp, align 8
  %fs_clp = alloca i64, align 8
  %fs_carr = call ptr @val_set_to_array(ptr %arena, ptr %fs_cv, ptr %fs_clp)
  %fs_clen = load i64, ptr %fs_clp, align 8
  %fs_dt1 = icmp eq i64 %fs_dlen, -1
  %fs_ct1 = icmp eq i64 %fs_clen, -1
  %fs_ist = or i1 %fs_dt1, %fs_ct1
  br i1 %fs_ist, label %fs_type_err, label %fs_chk_empty_inf

fs_type_err:
  %p_fsln = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 2
  %fsln = load i32, ptr %p_fsln, align 4
  call ptr @eval_err(ptr @.str_err_type, i32 %fsln)
  ret i32 -1

fs_chk_empty_inf:
  %fs_dnz = icmp ne i64 %fs_dlen, 0
  %fs_cz = icmp eq i64 %fs_clen, 0
  %fs_empty_fn = and i1 %fs_dnz, %fs_cz
  br i1 %fs_empty_fn, label %fs_ret_empty, label %fs_chk_inf

fs_ret_empty:
  ret i32 0

fs_chk_inf:
  %fs_d_inf = icmp slt i64 %fs_dlen, 0
  %fs_c_inf = icmp slt i64 %fs_clen, 0
  %fs_sc_inf = or i1 %fs_d_inf, %fs_c_inf
  br i1 %fs_sc_inf, label %err_inf, label %fs_stream_go

fs_stream_go:
  %fs_kb = shl i64 %fs_dlen, 4
  %fs_kb_nz = icmp sgt i64 %fs_kb, 0
  %fs_kb_use = select i1 %fs_kb_nz, i64 %fs_kb, i64 16
  %fs_kvs = call ptr @arena_alloc(ptr %arena, i64 %fs_kb_use)
  %p_fs_sym = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %fs_sym = load i32, ptr %p_fs_sym, align 4
  %fs_old = call ptr @loc_swap(i32 %fs_sym, ptr null)
  %fs_nb = add i64 %b_idx, 1
  %fs_nkl = add i64 %key_len, 1
  %fs_res = call i32 @eval_func_set_stream_rec(ptr %arena, ptr %env, ptr %fs_darr, i64 %fs_dlen, ptr %fs_carr, i64 %fs_clen, i64 0, ptr %fs_kvs, i32 %fs_sym, ptr %bounds, i64 %fs_nb, i64 %b_cnt, i64 0, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %key_len, i64 %fs_nkl)
  call void @loc_restore(i32 %fs_sym, ptr %fs_old)
  ret i32 %fs_res

eval_dom_mat:
  %dom_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %dom_ast)
  %dv_null = icmp eq ptr %dom_v, null
  br i1 %dv_null, label %ret_err, label %mat_dom

mat_dom:
  ; Stream finite VAL_INTERVAL (tag=8, (flags & 8)==0) for single non-tuple bound in modes 0,1,4,5
  %iv_tag = load i32, ptr %dom_v, align 4
  %iv_is8 = icmp eq i32 %iv_tag, 8
  %iv_flp = getelementptr inbounds %Val, ptr %dom_v, i32 0, i32 1
  %iv_fl = load i32, ptr %iv_flp, align 4
  %iv_inf_b = and i32 %iv_fl, 8
  %iv_fin = icmp eq i32 %iv_inf_b, 0
  %iv_ok1 = and i1 %iv_is8, %iv_fin
  br i1 %iv_ok1, label %iv_stream_chk, label %mat_dom_arr

iv_stream_chk:
  %iv_m0 = icmp eq i32 %mode, 0
  %iv_m1 = icmp eq i32 %mode, 1
  %iv_m4 = icmp eq i32 %mode, 4
  %iv_m5 = icmp eq i32 %mode, 5
  %iv_m01 = or i1 %iv_m0, %iv_m1
  %iv_m45 = or i1 %iv_m4, %iv_m5
  %iv_mok = or i1 %iv_m01, %iv_m45
  %iv_bfp = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 3
  %iv_bf = load i32, ptr %iv_bfp, align 4
  %iv_tb = and i32 %iv_bf, 8
  %iv_nt = icmp eq i32 %iv_tb, 0
  %iv_vcp = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %iv_vc = load i64, ptr %iv_vcp, align 8
  %iv_v1 = icmp sle i64 %iv_vc, 1
  %iv_ok2 = and i1 %iv_mok, %iv_nt
  %iv_go = and i1 %iv_ok2, %iv_v1
  br i1 %iv_go, label %iv_stream_prep, label %mat_dom_arr

iv_stream_prep:
  %iv_lop = getelementptr inbounds %Val, ptr %dom_v, i32 0, i32 3
  %iv_hip = getelementptr inbounds %Val, ptr %dom_v, i32 0, i32 4
  %iv_lo = load i64, ptr %iv_lop, align 8
  %iv_hi = load i64, ptr %iv_hip, align 8
  %iv_emp = icmp sgt i64 %iv_lo, %iv_hi
  br i1 %iv_emp, label %mat_dom_chk_e, label %iv_stream_sym

iv_stream_sym:
  %iv_vsp = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 8
  %iv_vsyms = load ptr, ptr %iv_vsp, align 8
  %iv_s0p = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %iv_sym0 = load i32, ptr %iv_s0p, align 4
  %iv_has_vs = icmp ne ptr %iv_vsyms, null
  %iv_has_vc = icmp sgt i64 %iv_vc, 0
  %iv_use_a = and i1 %iv_has_vs, %iv_has_vc
  br i1 %iv_use_a, label %iv_lsym, label %iv_sym_ok

iv_lsym:
  %iv_vs0 = load i32, ptr %iv_vsyms, align 4
  br label %iv_sym_ok

iv_sym_ok:
  %iv_sym = phi i32 [ %iv_vs0, %iv_lsym ], [ %iv_sym0, %iv_stream_sym ]
  %iv_nb = add i64 %b_idx, 1
  %iv_nkl = add i64 %key_len, 1
  %iv_nenv = alloca %Env, align 8
  %iv_sval = alloca %Val, align 8
  call ptr @rt_memset(ptr %iv_sval, i8 0, i64 40)
  store i32 1, ptr %iv_sval, align 4
  %iv_sval_a = getelementptr inbounds %Val, ptr %iv_sval, i32 0, i32 3
  %iv_old_v = call ptr @loc_swap(i32 %iv_sym, ptr null)
  br label %iv_loop

iv_loop:
  %iv_cur = phi i64 [ %iv_lo, %iv_sym_ok ], [ %iv_nxt, %iv_next ]
  %iv_done = icmp sgt i64 %iv_cur, %iv_hi
  br i1 %iv_done, label %iv_done_lbl, label %iv_body

iv_body:
  br i1 %iv_m4, label %iv_mk_arena, label %iv_mk_stack

iv_mk_arena:
  %iv_av = call ptr @val_make_int(ptr %arena, i64 %iv_cur)
  br label %iv_step

iv_mk_stack:
  store i64 %iv_cur, ptr %iv_sval_a, align 8
  br label %iv_step

iv_step:
  %iv_el = phi ptr [ %iv_av, %iv_mk_arena ], [ %iv_sval, %iv_mk_stack ]
  %iv_kslot = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %iv_el, ptr %iv_kslot, align 8
  call void @env_push(ptr %iv_nenv, ptr %env, i32 %iv_sym, ptr %iv_el, i32 0)
  call void @loc_restore(i32 %iv_sym, ptr %iv_el)
  %iv_vr = call i32 @eval_bounds_iter(ptr %arena, ptr %iv_nenv, ptr %bounds, i64 %iv_nb, i64 %b_cnt, i64 0, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %iv_nkl)
  %iv_stop = icmp ne i32 %iv_vr, 0
  br i1 %iv_stop, label %iv_ret_vr, label %iv_next

iv_ret_vr:
  %iv_is_ch_hit = icmp eq i32 %iv_vr, 3
  %iv_clone_ch = and i1 %iv_m5, %iv_is_ch_hit
  br i1 %iv_clone_ch, label %iv_chk_acc, label %iv_ret_rst

iv_chk_acc:
  %iv_accv = load ptr, ptr %acc, align 8
  %iv_is_stk = icmp eq ptr %iv_accv, %iv_sval
  br i1 %iv_is_stk, label %iv_do_clone, label %iv_ret_rst

iv_do_clone:
  %iv_cv = call ptr @val_make_int(ptr %arena, i64 %iv_cur)
  store ptr %iv_cv, ptr %acc, align 8
  br label %iv_ret_rst

iv_ret_rst:
  call void @loc_restore(i32 %iv_sym, ptr %iv_old_v)
  ret i32 %iv_vr

iv_next:
  %iv_nxt = add i64 %iv_cur, 1
  br label %iv_loop

iv_done_lbl:
  call void @loc_restore(i32 %iv_sym, ptr %iv_old_v)
  ret i32 0

mat_dom_arr:
  %dlen_p = alloca i64, align 8
  %darr0 = call ptr @val_set_to_array(ptr %arena, ptr %dom_v, ptr %dlen_p)
  %dlen0 = load i64, ptr %dlen_p, align 8
  %dlen_inf = icmp slt i64 %dlen0, 0
  br i1 %dlen_inf, label %err_inf, label %mat_dom_chk_e

mat_dom_chk_e:
  %darr = phi ptr [ %darr0, %mat_dom_arr ], [ null, %iv_stream_prep ]
  %dlen = phi i64 [ %dlen0, %mat_dom_arr ], [ 0, %iv_stream_prep ]
  %is_empty_d = icmp eq i64 %dlen, 0
  %eb_start = add i64 %b_idx, 1
  %has_more_b = icmp slt i64 %eb_start, %b_cnt
  %chk_rem_b = and i1 %is_empty_d, %has_more_b
  br i1 %chk_rem_b, label %empty_chk_loop, label %mat_dom_go

empty_chk_loop:
  %eb_i = phi i64 [ %eb_start, %mat_dom_chk_e ], [ %eb_ni, %empty_chk_ok ]
  %eb_done = icmp sge i64 %eb_i, %b_cnt
  br i1 %eb_done, label %ret_cont, label %empty_chk_body

empty_chk_body:
  %eb_slot = getelementptr inbounds ptr, ptr %bounds, i64 %eb_i
  %eb_node = load ptr, ptr %eb_slot, align 8
  %eb_dp = getelementptr inbounds %AstNode, ptr %eb_node, i32 0, i32 5
  %eb_dom = load ptr, ptr %eb_dp, align 8
  %eb_dnull = icmp eq ptr %eb_dom, null
  br i1 %eb_dnull, label %err_inf, label %empty_chk_eval

empty_chk_eval:
  %eb_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %eb_dom)
  %eb_verr = icmp eq ptr %eb_v, null
  br i1 %eb_verr, label %ret_err, label %empty_chk_enum

empty_chk_enum:
  %eb_lnp = getelementptr inbounds %AstNode, ptr %eb_node, i32 0, i32 2
  %eb_ln = load i32, ptr %eb_lnp, align 4
  %eb_ec = call i32 @eval_check_enumerable_set(ptr %eb_v, i32 %eb_ln)
  %eb_eerr = icmp slt i32 %eb_ec, 0
  br i1 %eb_eerr, label %ret_err, label %empty_chk_ok

empty_chk_ok:
  %eb_ni = add i64 %eb_i, 1
  br label %empty_chk_loop

mat_dom_go:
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
  %ti = phi i64 [ 0, %mat_dom_go ], [ %nti, %tup_next ]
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
  %old_v = call ptr @loc_swap(i32 %cur_sym, ptr null)
  br label %var_loop

var_loop:
  %i = phi i64 [ 0, %have_sym ], [ %ni, %var_next ]
  %vdone = icmp sge i64 %i, %dlen
  br i1 %vdone, label %var_loop_done, label %var_body

var_body:
  %eslot = getelementptr inbounds ptr, ptr %darr, i64 %i
  %el = load ptr, ptr %eslot, align 8
  %kslot_v = getelementptr inbounds ptr, ptr %key_buf, i64 %key_len
  store ptr %el, ptr %kslot_v, align 8
  call void @env_push(ptr %nenv_v, ptr %env, i32 %cur_sym, ptr %el, i32 0)
  call void @loc_restore(i32 %cur_sym, ptr %el)
  %vr = call i32 @eval_bounds_iter(ptr %arena, ptr %nenv_v, ptr %bounds, i64 %next_b, i64 %b_cnt, i64 %next_v, i32 %mode, ptr %body, ptr %acc, ptr %key_buf, i64 %nkl_v)
  %v_stop = icmp ne i32 %vr, 0
  br i1 %v_stop, label %ret_vr, label %var_next

ret_vr:
  call void @loc_restore(i32 %cur_sym, ptr %old_v)
  ret i32 %vr

var_next:
  %ni = add i64 %i, 1
  br label %var_loop

var_loop_done:
  call void @loc_restore(i32 %cur_sym, ptr %old_v)
  ret i32 0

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
  ; A missing key is ignored only for a function, record, or sequence.
  ; Applying EXCEPT to any other value is an evaluation error.
  %type_p = getelementptr inbounds %Val, ptr %cur_func, i32 0, i32 0
  %type_tag = load i32, ptr %type_p, align 4
  %is_seq = icmp eq i32 %type_tag, 5
  %is_rec = icmp eq i32 %type_tag, 6
  %is_func = icmp eq i32 %type_tag, 7
  %is_seq_or_rec = or i1 %is_seq, %is_rec
  %is_function = or i1 %is_seq_or_rec, %is_func
  br i1 %is_function, label %eval_path, label %err_except_type

err_except_type:
  %type_err = call ptr @eval_err(ptr @.str_err_except_type, i32 %line)
  ret ptr %type_err

eval_path:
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
  %res = call ptr @val_func_except(ptr %arena, ptr %cur_func, ptr %key_v, ptr %upd_v)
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
  %d0 = load i32, ptr @g_call_depth, align 4
  %too_deep = icmp sge i32 %d0, 2048
  br i1 %too_deep, label %err_rec, label %do_body

err_rec:
  %er = call ptr @eval_err(ptr @.str_err_rec, i32 0)
  ret ptr %er

do_body:
  %d1 = add i32 %d0, 1
  store i32 %d1, ptr @g_call_depth, align 4
  ; Apply loc_swap for all bound params AFTER all args have been evaluated (prevents shadowing bug)
  %sw_syms = alloca [16 x i32], align 4
  %sw_vals = alloca [16 x ptr], align 8
  %sw_olds = alloca [16 x ptr], align 8
  %sw_cap_ok = icmp sle i64 %nparams, 16
  %sw_cnt = select i1 %sw_cap_ok, i64 %nparams, i64 0
  br label %sw_collect

sw_collect:
  %sw_i = phi i64 [ 0, %do_body ], [ %sw_ni, %sw_col_step ]
  %sw_cur = phi ptr [ %body_env, %do_body ], [ %sw_par, %sw_col_step ]
  %sw_cdone = icmp sge i64 %sw_i, %sw_cnt
  br i1 %sw_cdone, label %sw_apply_init, label %sw_col_step

sw_col_step:
  %p_swv = getelementptr inbounds %Env, ptr %sw_cur, i32 0, i32 4
  %swv = load ptr, ptr %p_swv, align 8
  %p_sws = getelementptr inbounds %Env, ptr %sw_cur, i32 0, i32 5
  %sws = load i32, ptr %p_sws, align 4
  %p_swf = getelementptr inbounds %Env, ptr %sw_cur, i32 0, i32 6
  %swf = load i32, ptr %p_swf, align 4
  %swf_loc = and i32 %swf, 206
  %swf_is_val = icmp eq i32 %swf_loc, 0
  %swv_use = select i1 %swf_is_val, ptr %swv, ptr null
  %sw_sp = getelementptr inbounds [16 x i32], ptr %sw_syms, i64 0, i64 %sw_i
  store i32 %sws, ptr %sw_sp, align 4
  %sw_vp = getelementptr inbounds [16 x ptr], ptr %sw_vals, i64 0, i64 %sw_i
  store ptr %swv_use, ptr %sw_vp, align 8
  %p_swpar = getelementptr inbounds %Env, ptr %sw_cur, i32 0, i32 3
  %sw_par = load ptr, ptr %p_swpar, align 8
  %sw_ni = add i64 %sw_i, 1
  br label %sw_collect

sw_apply_init:
  %sw_j0 = sub i64 %sw_cnt, 1
  br label %sw_apply

sw_apply:
  %sw_j = phi i64 [ %sw_j0, %sw_apply_init ], [ %sw_nj, %sw_app_step ]
  %sw_adone = icmp slt i64 %sw_j, 0
  br i1 %sw_adone, label %sw_eval, label %sw_app_step

sw_app_step:
  %sw_asp = getelementptr inbounds [16 x i32], ptr %sw_syms, i64 0, i64 %sw_j
  %sw_as = load i32, ptr %sw_asp, align 4
  %sw_avp = getelementptr inbounds [16 x ptr], ptr %sw_vals, i64 0, i64 %sw_j
  %sw_av = load ptr, ptr %sw_avp, align 8
  %sw_old = call ptr @loc_swap(i32 %sw_as, ptr %sw_av)
  %sw_op = getelementptr inbounds [16 x ptr], ptr %sw_olds, i64 0, i64 %sw_j
  store ptr %sw_old, ptr %sw_op, align 8
  %sw_nj = sub i64 %sw_j, 1
  br label %sw_apply

sw_eval:
  %res = call ptr @eval_expr(ptr %arena, ptr %body_env, ptr %op_body)
  br label %sw_restore

sw_restore:
  %sw_k = phi i64 [ 0, %sw_eval ], [ %sw_nk, %sw_res_step ]
  %sw_rdone = icmp sge i64 %sw_k, %sw_cnt
  br i1 %sw_rdone, label %sw_done, label %sw_res_step

sw_res_step:
  %sw_rsp = getelementptr inbounds [16 x i32], ptr %sw_syms, i64 0, i64 %sw_k
  %sw_rs = load i32, ptr %sw_rsp, align 4
  %sw_rop = getelementptr inbounds [16 x ptr], ptr %sw_olds, i64 0, i64 %sw_k
  %sw_ro = load ptr, ptr %sw_rop, align 8
  call void @loc_restore(i32 %sw_rs, ptr %sw_ro)
  %sw_nk = add i64 %sw_k, 1
  br label %sw_restore

sw_done:
  store i32 %d0, ptr @g_call_depth, align 4
  ret ptr %res

bind_param:
  %ps_p = getelementptr inbounds i32, ptr %param_syms, i64 %idx
  %psym = load i32, ptr %ps_p, align 4
  %aslot = getelementptr inbounds ptr, ptr %arg_nodes, i64 %idx
  %anode = load ptr, ptr %aslot, align 8
  ; Check if anode is a LAMBDA (AST_OP_DEF = 42) or bare AST_IDENT naming an operator (higher-order arg)
  %ak = load i32, ptr %anode, align 4
  %is_lam = icmp eq i32 %ak, 42
  br i1 %is_lam, label %bind_lambda, label %chk_is_id

chk_is_id:
  %is_id = icmp eq i32 %ak, 4
  br i1 %is_id, label %chk_ho, label %eval_arg

chk_ho:
  %p_asym = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 1
  %asym = load i32, ptr %p_asym, align 4
  %lk_p = alloca i32, align 4
  %loc = call ptr @env_lookup_local(ptr %call_env, i32 %asym, ptr %lk_p)
  %lk = load i32, ptr %lk_p, align 4
  %loc_is_closure = icmp eq i32 %lk, 64
  br i1 %loc_is_closure, label %forward_closure, label %chk_plain_ho

chk_plain_ho:
  %loc_is_op = icmp eq i32 %lk, 2
  br i1 %loc_is_op, label %chk_loc_op_arity, label %chk_ho_mod

chk_loc_op_arity:
  %p_lcnt = getelementptr inbounds %AstNode, ptr %loc, i32 0, i32 9
  %lcnt = load i64, ptr %p_lcnt, align 8
  %loc_paramed = icmp sgt i64 %lcnt, 0
  br i1 %loc_paramed, label %bind_local_closure, label %eval_arg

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

bind_local_closure:
  %loc_closure = alloca %OperatorClosure, align 8
  store ptr %loc, ptr %loc_closure, align 8
  %loc_cl_envp = getelementptr inbounds %OperatorClosure, ptr %loc_closure, i32 0, i32 1
  store ptr %call_env, ptr %loc_cl_envp, align 8
  br label %bind_closure

bind_lambda:
  %closure = alloca %OperatorClosure, align 8
  store ptr %anode, ptr %closure, align 8
  %closure_envp = getelementptr inbounds %OperatorClosure, ptr %closure, i32 0, i32 1
  store ptr %call_env, ptr %closure_envp, align 8
  br label %bind_closure

forward_closure:
  br label %bind_closure

bind_closure:
  %bound_closure = phi ptr [ %closure, %bind_lambda ], [ %loc, %forward_closure ], [ %loc_closure, %bind_local_closure ]
  %nenv_closure = alloca %Env, align 8
  call void @env_push(ptr %nenv_closure, ptr %body_env, i32 %psym, ptr %bound_closure, i32 64)
  %next_closure = add i64 %idx, 1
  %result_closure = call ptr @eval_call_op_bind(ptr %arena, ptr %call_env, ptr %nenv_closure, ptr %param_syms, i64 %nparams, i64 %next_closure, ptr %arg_nodes, i64 %argc, ptr %op_body)
  ret ptr %result_closure

bind_ho_op:
  %ho_op = phi ptr [ %mop, %chk_ho_arity ]
  %nenv_ho = alloca %Env, align 8
  call void @env_push(ptr %nenv_ho, ptr %body_env, i32 %psym, ptr %ho_op, i32 2)
  %nidx_ho = add i64 %idx, 1
  %r_ho = call ptr @eval_call_op_bind(ptr %arena, ptr %call_env, ptr %nenv_ho, ptr %param_syms, i64 %nparams, i64 %nidx_ho, ptr %arg_nodes, i64 %argc, ptr %op_body)
  ret ptr %r_ho

eval_arg:
  ; Lazy call-by-need for non-literal operator arguments (mch#508)
  %ak_lit1 = icmp eq i32 %ak, 1
  %ak_lit2 = icmp eq i32 %ak, 2
  %ak_lit3 = icmp eq i32 %ak, 3
  %ak_lit12 = or i1 %ak_lit1, %ak_lit2
  %ak_is_lit = or i1 %ak_lit12, %ak_lit3
  br i1 %ak_is_lit, label %eval_arg_eager, label %eval_arg_lazy

eval_arg_lazy:
  %ath = alloca %ArgThunk, align 8
  store ptr %anode, ptr %ath, align 8
  %ath_envp = getelementptr inbounds %ArgThunk, ptr %ath, i32 0, i32 1
  store ptr %call_env, ptr %ath_envp, align 8
  %ath_cvp = getelementptr inbounds %ArgThunk, ptr %ath, i32 0, i32 2
  store ptr null, ptr %ath_cvp, align 8
  %nenv_at = alloca %Env, align 8
  call void @env_push(ptr %nenv_at, ptr %body_env, i32 %psym, ptr %ath, i32 128)
  %nidx_at = add i64 %idx, 1
  %r_at = call ptr @eval_call_op_bind(ptr %arena, ptr %call_env, ptr %nenv_at, ptr %param_syms, i64 %nparams, i64 %nidx_at, ptr %arg_nodes, i64 %argc, ptr %op_body)
  ret ptr %r_at

eval_arg_eager:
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
  %is_ho_closure = icmp eq i32 %lk, 64
  br i1 %is_ho_closure, label %lookup_closure, label %lookup_plain

lookup_closure:
  %ho_closure_op = load ptr, ptr %loc, align 8
  %ho_closure_ep = getelementptr inbounds %OperatorClosure, ptr %loc, i32 0, i32 1
  %ho_closure_outer = load ptr, ptr %ho_closure_ep, align 8
  %ho_closure_env = alloca %Env, align 8
  call void @env_push(ptr %ho_closure_env, ptr %ho_closure_outer, i32 0, ptr null, i32 32)
  br label %have_op

lookup_plain:
  %is_loc_op = icmp eq i32 %lk, 2
  br i1 %is_loc_op, label %have_op, label %lookup_mod

lookup_mod:
  %mod = load ptr, ptr %env, align 8
  %mop = call ptr @module_find_op(ptr %mod, i32 %sym)
  %found = icmp ne ptr %mop, null
  br i1 %found, label %have_op, label %lookup_bi

lookup_bi:
  %bi_id = call i32 @eval_builtin_id(i32 %sym)
  %is_bi = icmp ne i32 %bi_id, 0
  br i1 %is_bi, label %run_bi, label %err_op

run_bi:
  %bi_s0 = load i32, ptr @g_sym_f_x1, align 4
  %bi_s1 = load i32, ptr @g_sym_f_y1, align 4
  %bi_e1 = alloca %Env, align 8
  call void @env_push(ptr %bi_e1, ptr %env, i32 %bi_s0, ptr %v0, i32 0)
  %bi_o0 = call ptr @loc_swap(i32 %bi_s0, ptr %v0)
  %bi_e2 = alloca %Env, align 8
  call void @env_push(ptr %bi_e2, ptr %bi_e1, i32 %bi_s1, ptr %v1, i32 0)
  %bi_o1 = call ptr @loc_swap(i32 %bi_s1, ptr %v1)
  %bi_n0 = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %bi_n0, i8 0, i64 64)
  store i32 4, ptr %bi_n0, align 4
  %p_bn0s = getelementptr inbounds %AstNode, ptr %bi_n0, i32 0, i32 1
  store i32 %bi_s0, ptr %p_bn0s, align 4
  %bi_n1 = alloca %AstNode, align 8
  call ptr @rt_memset(ptr %bi_n1, i8 0, i64 64)
  store i32 4, ptr %bi_n1, align 4
  %p_bn1s = getelementptr inbounds %AstNode, ptr %bi_n1, i32 0, i32 1
  store i32 %bi_s1, ptr %p_bn1s, align 4
  %bi_args = alloca [2 x ptr], align 8
  store ptr %bi_n0, ptr %bi_args, align 8
  %p_ba1 = getelementptr inbounds [2 x ptr], ptr %bi_args, i64 0, i64 1
  store ptr %bi_n1, ptr %p_ba1, align 8
  %bi_hdl = alloca i32, align 4
  store i32 0, ptr %bi_hdl, align 4
  %bi_res = call ptr @eval_builtin_call(ptr %arena, ptr %bi_e2, i32 %sym, ptr %bi_args, i64 %nvals, i32 %line, ptr %bi_hdl)
  call void @loc_restore(i32 %bi_s1, ptr %bi_o1)
  call void @loc_restore(i32 %bi_s0, ptr %bi_o0)
  ret ptr %bi_res

err_op:
  %e = call ptr @eval_err(ptr @.str_err_op, i32 %line)
  ret ptr %e

have_op:
  %op_def = phi ptr [ %op_arg_node, %entry ], [ %loc, %lookup_plain ], [ %mop, %lookup_mod ], [ %ho_closure_op, %lookup_closure ]
  %op_env = phi ptr [ %env, %entry ], [ %env, %lookup_plain ], [ %env, %lookup_mod ], [ %ho_closure_env, %lookup_closure ]
  %p_psyms = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 8
  %psyms = load ptr, ptr %p_psyms, align 8
  %p_body = getelementptr inbounds %AstNode, ptr %op_def, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %s0 = load i32, ptr %psyms, align 4
  %e1 = alloca %Env, align 8
  call void @env_push(ptr %e1, ptr %op_env, i32 %s0, ptr %v0, i32 0)
  %old_h0 = call ptr @loc_swap(i32 %s0, ptr %v0)
  %has2 = icmp sge i64 %nvals, 2
  br i1 %has2, label %push2, label %run1

push2:
  %p_s1 = getelementptr inbounds i32, ptr %psyms, i64 1
  %s1 = load i32, ptr %p_s1, align 4
  %e2 = alloca %Env, align 8
  call void @env_push(ptr %e2, ptr %e1, i32 %s1, ptr %v1, i32 0)
  %old_h1 = call ptr @loc_swap(i32 %s1, ptr %v1)
  %r2 = call ptr @eval_expr(ptr %arena, ptr %e2, ptr %body)
  call void @loc_restore(i32 %s1, ptr %old_h1)
  call void @loc_restore(i32 %s0, ptr %old_h0)
  ret ptr %r2

run1:
  %r1 = call ptr @eval_expr(ptr %arena, ptr %e1, ptr %body)
  call void @loc_restore(i32 %s0, ptr %old_h0)
  ret ptr %r1
}

; -----------------------------------------------------------------------------
; Graph BFS reachability count from nodes[start_idx] (supports directed <<u,v>> and undirected {u,v})
; -----------------------------------------------------------------------------
define internal i64 @eval_graph_bfs_count(ptr %arena, ptr %nodes, i64 %nn, ptr %edges, i64 %ne, i64 %start_idx, i32 %is_undir) {
entry:
  %vis = call ptr @arena_alloc(ptr %arena, i64 %nn)
  call ptr @rt_memset(ptr %vis, i8 0, i64 %nn)
  %qbytes = shl i64 %nn, 3
  %queue = call ptr @arena_alloc(ptr %arena, i64 %qbytes)
  %vp0 = getelementptr inbounds i8, ptr %vis, i64 %start_idx
  store i8 1, ptr %vp0, align 1
  store i64 %start_idx, ptr %queue, align 8
  br label %bfs_loop

bfs_loop:
  %head = phi i64 [ 0, %entry ], [ %nhead, %bfs_pop_done ]
  %tail = phi i64 [ 1, %entry ], [ %ntail_out, %bfs_pop_done ]
  %empty = icmp sge i64 %head, %tail
  br i1 %empty, label %ret_cnt, label %bfs_pop

bfs_pop:
  %qp = getelementptr inbounds i64, ptr %queue, i64 %head
  %u_idx = load i64, ptr %qp, align 8
  %up = getelementptr inbounds ptr, ptr %nodes, i64 %u_idx
  %u_val = load ptr, ptr %up, align 8
  br label %edge_loop

edge_loop:
  %ei = phi i64 [ 0, %bfs_pop ], [ %nei, %edge_next ]
  %cur_t = phi i64 [ %tail, %bfs_pop ], [ %cur_t2, %edge_next ]
  %edone = icmp sge i64 %ei, %ne
  br i1 %edone, label %bfs_pop_done, label %edge_body

edge_body:
  %ep = getelementptr inbounds ptr, ptr %edges, i64 %ei
  %eval = load ptr, ptr %ep, align 8
  %p_el = getelementptr inbounds %Val, ptr %eval, i32 0, i32 3
  %elen = load i64, ptr %p_el, align 8
  %ok2 = icmp eq i64 %elen, 2
  br i1 %ok2, label %edge_chk, label %edge_skip

edge_chk:
  %p_ed = getelementptr inbounds %Val, ptr %eval, i32 0, i32 5
  %ed = load ptr, ptr %p_ed, align 8
  %e0 = load ptr, ptr %ed, align 8
  %p_e1 = getelementptr inbounds ptr, ptr %ed, i64 1
  %e1 = load ptr, ptr %p_e1, align 8
  %is_rev_only = icmp eq i32 %is_undir, 2
  br i1 %is_rev_only, label %edge_chk_rev2, label %edge_chk_fwd

edge_chk_fwd:
  %eq0 = call i32 @val_eq(ptr %e0, ptr %u_val)
  %m0 = icmp ne i32 %eq0, 0
  br i1 %m0, label %have_nbr, label %edge_chk_rev

edge_chk_rev:
  %undir_b = icmp eq i32 %is_undir, 1
  br i1 %undir_b, label %edge_chk_rev2, label %edge_skip

edge_chk_rev2:
  %eq1 = call i32 @val_eq(ptr %e1, ptr %u_val)
  %m1 = icmp ne i32 %eq1, 0
  br i1 %m1, label %have_nbr, label %edge_skip

have_nbr:
  %nbr = phi ptr [ %e1, %edge_chk_fwd ], [ %e0, %edge_chk_rev2 ]
  br label %find_nbr

find_nbr:
  %ni = phi i64 [ 0, %have_nbr ], [ %nni, %find_nbr_next ]
  %ndone = icmp sge i64 %ni, %nn
  br i1 %ndone, label %edge_skip, label %find_nbr_body

find_nbr_body:
  %np = getelementptr inbounds ptr, ptr %nodes, i64 %ni
  %nv = load ptr, ptr %np, align 8
  %neq = call i32 @val_eq(ptr %nv, ptr %nbr)
  %nmatch = icmp ne i32 %neq, 0
  br i1 %nmatch, label %chk_vis, label %find_nbr_next

find_nbr_next:
  %nni = add i64 %ni, 1
  br label %find_nbr

chk_vis:
  %nvp = getelementptr inbounds i8, ptr %vis, i64 %ni
  %vflag = load i8, ptr %nvp, align 1
  %already = icmp ne i8 %vflag, 0
  br i1 %already, label %edge_skip, label %enq

enq:
  store i8 1, ptr %nvp, align 1
  %qtp = getelementptr inbounds i64, ptr %queue, i64 %cur_t
  store i64 %ni, ptr %qtp, align 8
  %cur_t_inc = add i64 %cur_t, 1
  br label %edge_next

edge_skip:
  br label %edge_next

edge_next:
  %cur_t2 = phi i64 [ %cur_t_inc, %enq ], [ %cur_t, %edge_skip ]
  %nei = add i64 %ei, 1
  br label %edge_loop

bfs_pop_done:
  %ntail_out = phi i64 [ %cur_t, %edge_loop ]
  %nhead = add i64 %head, 1
  br label %bfs_loop

ret_cnt:
  ret i64 %tail
}

; -----------------------------------------------------------------------------
; Flatten top-level /\ or \/ tree to pick 1-indexed subexpression (Op!1, Op!2, ...)
; -----------------------------------------------------------------------------
define internal ptr @eval_subexpr_walk(ptr %expr, i32 %op_kind, i64 %target, ptr %io_idx) {
entry:
  %n_null = icmp eq ptr %expr, null
  br i1 %n_null, label %ret_null, label %chk_bin
chk_bin:
  %k = load i32, ptr %expr, align 4
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %chk_op, label %leaf
chk_op:
  %p_op = getelementptr inbounds %AstNode, ptr %expr, i32 0, i32 1
  %op = load i32, ptr %p_op, align 4
  %match = icmp eq i32 %op, %op_kind
  br i1 %match, label %recurse, label %leaf
recurse:
  %p_l = getelementptr inbounds %AstNode, ptr %expr, i32 0, i32 5
  %l = load ptr, ptr %p_l, align 8
  %rl = call ptr @eval_subexpr_walk(ptr %l, i32 %op_kind, i64 %target, ptr %io_idx)
  %found_l = icmp ne ptr %rl, null
  br i1 %found_l, label %ret_l, label %try_r
ret_l:
  ret ptr %rl
try_r:
  %p_r = getelementptr inbounds %AstNode, ptr %expr, i32 0, i32 6
  %r = load ptr, ptr %p_r, align 8
  %rr = call ptr @eval_subexpr_walk(ptr %r, i32 %op_kind, i64 %target, ptr %io_idx)
  ret ptr %rr
leaf:
  %cur = load i64, ptr %io_idx, align 8
  %nxt = add i64 %cur, 1
  store i64 %nxt, ptr %io_idx, align 8
  %hit = icmp eq i64 %nxt, %target
  br i1 %hit, label %ret_self, label %ret_null
ret_self:
  ret ptr %expr
ret_null:
  ret ptr null
}

define internal ptr @eval_subexpr_nth(ptr %body, i64 %target) {
entry:
  %b_null = icmp eq ptr %body, null
  br i1 %b_null, label %ret_null, label %chk
chk:
  %k = load i32, ptr %body, align 4
  %is_conj = icmp eq i32 %k, 12
  %is_disj = icmp eq i32 %k, 13
  %is_list = or i1 %is_conj, %is_disj
  br i1 %is_list, label %chk_list, label %chk_bin
chk_list:
  %p_cnt = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %ge1 = icmp sge i64 %target, 1
  %le_cnt = icmp sle i64 %target, %cnt
  %in_rng = and i1 %ge1, %le_cnt
  br i1 %in_rng, label %get_item, label %ret_null
get_item:
  %p_items = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 8
  %items = load ptr, ptr %p_items, align 8
  %idx0 = sub i64 %target, 1
  %slot = getelementptr inbounds ptr, ptr %items, i64 %idx0
  %item = load ptr, ptr %slot, align 8
  ret ptr %item
chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %chk_op, label %ret_self
chk_op:
  %p_op = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 1
  %op = load i32, ptr %p_op, align 4
  %is_and = icmp eq i32 %op, 0
  %is_or = icmp eq i32 %op, 1
  %is_ao = or i1 %is_and, %is_or
  br i1 %is_ao, label %walk, label %ret_self
walk:
  %idx_p = alloca i64, align 8
  store i64 0, ptr %idx_p, align 8
  %res = call ptr @eval_subexpr_walk(ptr %body, i32 %op, i64 %target, ptr %idx_p)
  ret ptr %res
ret_self:
  %is1 = icmp eq i64 %target, 1
  %r = select i1 %is1, ptr %body, ptr null
  ret ptr %r
ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; BoundedSeq(S, n) helper: all sequences of elements from S with length <= n
; -----------------------------------------------------------------------------
define internal void @eval_bseq_rec(ptr %arena, ptr %elems, i64 %nelems, i64 %max_len, i64 %cur_len, ptr %cur_buf, ptr %out_vec) {
entry:
  %sq = call ptr @val_make_seq(ptr %arena, ptr %cur_buf, i64 %cur_len)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %sq)
  %done = icmp sge i64 %cur_len, %max_len
  br i1 %done, label %ret_blk, label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %body ]
  %ldone = icmp sge i64 %i, %nelems
  br i1 %ldone, label %ret_blk, label %body
body:
  %ep = getelementptr inbounds ptr, ptr %elems, i64 %i
  %el = load ptr, ptr %ep, align 8
  %dp = getelementptr inbounds ptr, ptr %cur_buf, i64 %cur_len
  store ptr %el, ptr %dp, align 8
  %nlen = add i64 %cur_len, 1
  call void @eval_bseq_rec(ptr %arena, ptr %elems, i64 %nelems, i64 %max_len, i64 %nlen, ptr %cur_buf, ptr %out_vec)
  %ni = add i64 %i, 1
  br label %loop
ret_blk:
  ret void
}

; -----------------------------------------------------------------------------
; SetToDistSeqs(S) / SetToSeqs(S) helper: all permutations of S as sequences
; -----------------------------------------------------------------------------
define internal void @eval_distseqs_rec(ptr %arena, ptr %elems, i64 %n, i64 %idx, ptr %used, ptr %cur_buf, ptr %out_vec) {
entry:
  %done = icmp sge i64 %idx, %n
  br i1 %done, label %emit, label %loop
emit:
  %sq = call ptr @val_make_seq(ptr %arena, ptr %cur_buf, i64 %n)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %sq)
  ret void
loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %ldone = icmp sge i64 %i, %n
  br i1 %ldone, label %ret_blk, label %chk
chk:
  %up = getelementptr inbounds i8, ptr %used, i64 %i
  %u = load i8, ptr %up, align 1
  %is_u = icmp ne i8 %u, 0
  br i1 %is_u, label %next, label %take
take:
  store i8 1, ptr %up, align 1
  %ep = getelementptr inbounds ptr, ptr %elems, i64 %i
  %el = load ptr, ptr %ep, align 8
  %dp = getelementptr inbounds ptr, ptr %cur_buf, i64 %idx
  store ptr %el, ptr %dp, align 8
  %nidx = add i64 %idx, 1
  call void @eval_distseqs_rec(ptr %arena, ptr %elems, i64 %n, i64 %nidx, ptr %used, ptr %cur_buf, ptr %out_vec)
  store i8 0, ptr %up, align 1
  br label %next
next:
  %ni = add i64 %i, 1
  br label %loop
ret_blk:
  ret void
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

; Helper: if `node` is a single non-tuple AST_SET_FILTER (or a resolved 0-arg AST_IDENT
; pointing to one, when no INSTANCE WITH subst is active), return that AST_SET_FILTER*; else null.
define internal ptr @eval_unwrap_filter_ast(ptr %env, ptr %node) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_null, label %chk_k

chk_k:
  %k = load i32, ptr %node, align 4
  %is_sf = icmp eq i32 %k, 24
  br i1 %is_sf, label %chk_bound, label %chk_op_ident

chk_op_ident:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %chk_res_op, label %ret_null

chk_res_op:
  %p_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %efl = load i32, ptr %p_efl, align 4
  %hsub = and i32 %efl, 32
  %nsub = icmp eq i32 %hsub, 0
  %p_nfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %nfl = load i32, ptr %p_nfl, align 4
  %fop = and i32 %nfl, 256
  %is_fop = icmp ne i32 %fop, 0
  %ok_op = and i1 %nsub, %is_fop
  br i1 %ok_op, label %unwrap_op, label %ret_null

unwrap_op:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %op = load ptr, ptr %p_c2, align 8
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ob_null = icmp eq ptr %ob, null
  br i1 %ob_null, label %ret_null, label %chk_ob_sf

chk_ob_sf:
  %obk = load i32, ptr %ob, align 4
  %ob_is_sf = icmp eq i32 %obk, 24
  br i1 %ob_is_sf, label %chk_bound, label %ret_null

chk_bound:
  %fnode = phi ptr [ %node, %chk_k ], [ %ob, %chk_ob_sf ]
  %p_fb = getelementptr inbounds %AstNode, ptr %fnode, i32 0, i32 5
  %fb = load ptr, ptr %p_fb, align 8
  %fb_null = icmp eq ptr %fb, null
  br i1 %fb_null, label %ret_null, label %chk_b_simple

chk_b_simple:
  %p_bfl = getelementptr inbounds %AstNode, ptr %fb, i32 0, i32 3
  %bfl = load i32, ptr %p_bfl, align 4
  %btup = and i32 %bfl, 8
  %not_tup = icmp eq i32 %btup, 0
  %p_bcnt = getelementptr inbounds %AstNode, ptr %fb, i32 0, i32 9
  %bcnt = load i64, ptr %p_bcnt, align 8
  %le1 = icmp sle i64 %bcnt, 1
  %p_bdom = getelementptr inbounds %AstNode, ptr %fb, i32 0, i32 5
  %bdom = load ptr, ptr %p_bdom, align 8
  %has_dom = icmp ne ptr %bdom, null
  %ok1 = and i1 %not_tup, %le1
  %ok2 = and i1 %ok1, %has_dom
  br i1 %ok2, label %ret_fnode, label %ret_null

ret_fnode:
  ret ptr %fnode

ret_null:
  ret ptr null
}

; Map interned sym_id to built-in ID (1..25), or 0 if not a built-in.
define internal i32 @eval_builtin_id(i32 %sym_id) {
entry:
  %s1  = load i32, ptr @g_sym_Len, align 4
  %c1  = icmp eq i32 %sym_id, %s1
  br i1 %c1, label %r1, label %t2
r1:  ret i32 1
t2:  %s2  = load i32, ptr @g_sym_Head, align 4
  %c2  = icmp eq i32 %sym_id, %s2
  br i1 %c2, label %r2, label %t3
r2:  ret i32 2
t3:  %s3  = load i32, ptr @g_sym_Tail, align 4
  %c3  = icmp eq i32 %sym_id, %s3
  br i1 %c3, label %r3, label %t4
r3:  ret i32 3
t4:  %s4  = load i32, ptr @g_sym_Append, align 4
  %c4  = icmp eq i32 %sym_id, %s4
  br i1 %c4, label %r4, label %t5
r4:  ret i32 4
t5:  %s5  = load i32, ptr @g_sym_SubSeq, align 4
  %c5  = icmp eq i32 %sym_id, %s5
  br i1 %c5, label %r5, label %t6
r5:  ret i32 5
t6:  %s6  = load i32, ptr @g_sym_SelectSeq, align 4
  %c6  = icmp eq i32 %sym_id, %s6
  br i1 %c6, label %r6, label %t7
r6:  ret i32 6
t7:  %s7  = load i32, ptr @g_sym_Cardinality, align 4
  %c7  = icmp eq i32 %sym_id, %s7
  br i1 %c7, label %r7, label %t8
r7:  ret i32 7
t8:  %s8  = load i32, ptr @g_sym_IsFiniteSet, align 4
  %c8  = icmp eq i32 %sym_id, %s8
  br i1 %c8, label %r8, label %t9
r8:  ret i32 8
t9:  %s9  = load i32, ptr @g_sym_Assert, align 4
  %c9  = icmp eq i32 %sym_id, %s9
  br i1 %c9, label %r9, label %t10
r9:  ret i32 9
t10: %s10 = load i32, ptr @g_sym_Print, align 4
  %c10 = icmp eq i32 %sym_id, %s10
  br i1 %c10, label %r10, label %t11
r10: ret i32 10
t11: %s11 = load i32, ptr @g_sym_PrintT, align 4
  %c11 = icmp eq i32 %sym_id, %s11
  br i1 %c11, label %r11, label %t12
r11: ret i32 11
t12: %s12 = load i32, ptr @g_sym_ToString, align 4
  %c12 = icmp eq i32 %sym_id, %s12
  br i1 %c12, label %r12, label %t13
r12: ret i32 12
t13: %s13 = load i32, ptr @g_sym_Permutations, align 4
  %c13 = icmp eq i32 %sym_id, %s13
  br i1 %c13, label %r13, label %t14
r13: ret i32 13
t14: %s14 = load i32, ptr @g_sym_SortSeq, align 4
  %c14 = icmp eq i32 %sym_id, %s14
  br i1 %c14, label %r14, label %t15
r14: ret i32 14
t15: %s15 = load i32, ptr @g_sym_TLCGet, align 4
  %c15 = icmp eq i32 %sym_id, %s15
  br i1 %c15, label %r15, label %t16
r15: ret i32 15
t16: %s16 = load i32, ptr @g_sym_TLCSet, align 4
  %c16 = icmp eq i32 %sym_id, %s16
  br i1 %c16, label %r16, label %t17
r16: ret i32 16
t17: %s17 = load i32, ptr @g_sym_RandomElement, align 4
  %c17 = icmp eq i32 %sym_id, %s17
  br i1 %c17, label %r17, label %t18
r17: ret i32 17
t18: %s18 = load i32, ptr @g_sym_TLCEval, align 4
  %c18 = icmp eq i32 %sym_id, %s18
  br i1 %c18, label %r18, label %t19
r18: ret i32 18
t19: %s19 = load i32, ptr @g_sym_IsABag, align 4
  %c19 = icmp eq i32 %sym_id, %s19
  br i1 %c19, label %r19, label %t20
r19: ret i32 19
t20: %s20 = load i32, ptr @g_sym_BagToSet, align 4
  %c20 = icmp eq i32 %sym_id, %s20
  br i1 %c20, label %r20, label %t21
r20: ret i32 20
t21: %s21 = load i32, ptr @g_sym_SetToBag, align 4
  %c21 = icmp eq i32 %sym_id, %s21
  br i1 %c21, label %r21, label %t22
r21: ret i32 21
t22: %s22 = load i32, ptr @g_sym_BagIn, align 4
  %c22 = icmp eq i32 %sym_id, %s22
  br i1 %c22, label %r22, label %t23
r22: ret i32 22
t23: %s23 = load i32, ptr @g_sym_CopiesIn, align 4
  %c23 = icmp eq i32 %sym_id, %s23
  br i1 %c23, label %r23, label %t24
r23: ret i32 23
t24: %s24 = load i32, ptr @g_sym_BagCardinality, align 4
  %c24 = icmp eq i32 %sym_id, %s24
  br i1 %c24, label %r24, label %t25
r24: ret i32 24
t25: %s25 = load i32, ptr @g_sym_SqSubseteq, align 4
  %c25 = icmp eq i32 %sym_id, %s25
  br i1 %c25, label %r25, label %t26
r25: ret i32 25
t26: %s26 = load i32, ptr @g_sym_Front, align 4
  %c26 = icmp eq i32 %sym_id, %s26
  br i1 %c26, label %r26, label %t27
r26: ret i32 26
t27: %s27 = load i32, ptr @g_sym_Last, align 4
  %c27 = icmp eq i32 %sym_id, %s27
  br i1 %c27, label %r27, label %t28
r27: ret i32 27
t28: %s28 = load i32, ptr @g_sym_Reverse, align 4
  %c28 = icmp eq i32 %sym_id, %s28
  br i1 %c28, label %r28, label %t29
r28: ret i32 28
t29: %s29 = load i32, ptr @g_sym_ToSet, align 4
  %c29 = icmp eq i32 %sym_id, %s29
  br i1 %c29, label %r29, label %t30
r29: ret i32 29
t30: %s30 = load i32, ptr @g_sym_Sum, align 4
  %c30 = icmp eq i32 %sym_id, %s30
  br i1 %c30, label %r30, label %t31
r30: ret i32 30
t31: %s31 = load i32, ptr @g_sym_Ksubsets, align 4
  %c31 = icmp eq i32 %sym_id, %s31
  br i1 %c31, label %r31, label %t32
r31: ret i32 31
t32: %s32 = load i32, ptr @g_sym_Range, align 4
  %c32 = icmp eq i32 %sym_id, %s32
  br i1 %c32, label %r32, label %t33
r32: ret i32 32
t33: %s33 = load i32, ptr @g_sym_RandomSubset, align 4
  %c33 = icmp eq i32 %sym_id, %s33
  br i1 %c33, label %r33, label %t34
r33: ret i32 33
t34: %s34 = load i32, ptr @g_sym_RandomSetOfSubsets, align 4
  %c34 = icmp eq i32 %sym_id, %s34
  br i1 %c34, label %r34, label %t35
r34: ret i32 34
t35: %s35 = load i32, ptr @g_sym_BagAdd, align 4
  %c35 = icmp eq i32 %sym_id, %s35
  br i1 %c35, label %r35, label %t36
r35: ret i32 35
t36: %s36 = load i32, ptr @g_sym_BagRemove, align 4
  %c36 = icmp eq i32 %sym_id, %s36
  br i1 %c36, label %r36, label %t37
r36: ret i32 36
t37: %s37 = load i32, ptr @g_sym_Snoc, align 4
  %c37 = icmp eq i32 %sym_id, %s37
  br i1 %c37, label %r37, label %t38
r37: ret i32 37
t38: %s38 = load i32, ptr @g_sym_Cons, align 4
  %c38 = icmp eq i32 %sym_id, %s38
  br i1 %c38, label %r38, label %t39
r38: ret i32 38
t39: %s39 = load i32, ptr @g_sym_FoldSet, align 4
  %c39 = icmp eq i32 %sym_id, %s39
  br i1 %c39, label %r39, label %t40
r39: ret i32 39
t40: %s40 = load i32, ptr @g_sym_Max, align 4
  %c40 = icmp eq i32 %sym_id, %s40
  br i1 %c40, label %r40, label %t41
r40: ret i32 40
t41: %s41 = load i32, ptr @g_sym_Min, align 4
  %c41 = icmp eq i32 %sym_id, %s41
  br i1 %c41, label %r41, label %t42
r41: ret i32 41
t42: %s42 = load i32, ptr @g_sym_Restrict, align 4
  %c42 = icmp eq i32 %sym_id, %s42
  br i1 %c42, label %r42, label %t43
r42: ret i32 42
t43: %s43 = load i32, ptr @g_sym_Inverse, align 4
  %c43 = icmp eq i32 %sym_id, %s43
  br i1 %c43, label %r43, label %t44
r43: ret i32 43
t44: %s44 = load i32, ptr @g_sym_IsDirectedGraph, align 4
  %c44 = icmp eq i32 %sym_id, %s44
  br i1 %c44, label %r44, label %t45
r44: ret i32 44
t45: %s45 = load i32, ptr @g_sym_SuccessorsOf, align 4
  %c45 = icmp eq i32 %sym_id, %s45
  br i1 %c45, label %r45, label %t46
r45: ret i32 45
t46: %s46 = load i32, ptr @g_sym_IsReflexive, align 4
  %c46 = icmp eq i32 %sym_id, %s46
  br i1 %c46, label %r46, label %t47
r46: ret i32 46
t47: %s47 = load i32, ptr @g_sym_IsSymmetric, align 4
  %c47 = icmp eq i32 %sym_id, %s47
  br i1 %c47, label %r47, label %t48
r47: ret i32 47
t48: %s48 = load i32, ptr @g_sym_IsTransitive, align 4
  %c48 = icmp eq i32 %sym_id, %s48
  br i1 %c48, label %r48, label %t49
r48: ret i32 48
t49: %s49 = load i32, ptr @g_sym_BitwiseAnd, align 4
  %c49 = icmp eq i32 %sym_id, %s49
  br i1 %c49, label %r49, label %t50
r49: ret i32 49
t50: %s50 = load i32, ptr @g_sym_amp, align 4
  %c50 = icmp eq i32 %sym_id, %s50
  br i1 %c50, label %r50, label %t51
r50: ret i32 50
t51: %s51 = load i32, ptr @g_sym_BitwiseOr, align 4
  %c51 = icmp eq i32 %sym_id, %s51
  br i1 %c51, label %r51, label %t52
r51: ret i32 51
t52: %s52 = load i32, ptr @g_sym_pipe, align 4
  %c52 = icmp eq i32 %sym_id, %s52
  br i1 %c52, label %r52, label %t53
r52: ret i32 52
t53: %s53 = load i32, ptr @g_sym_BitwiseXor, align 4
  %c53 = icmp eq i32 %sym_id, %s53
  br i1 %c53, label %r53, label %t54
r53: ret i32 53
t54: %s54 = load i32, ptr @g_sym_caret2, align 4
  %c54 = icmp eq i32 %sym_id, %s54
  br i1 %c54, label %r54, label %t55
r54: ret i32 54
t55: %s55 = load i32, ptr @g_sym_ShiftLeft, align 4
  %c55 = icmp eq i32 %sym_id, %s55
  br i1 %c55, label %r55, label %t56
r55: ret i32 55
t56: %s56 = load i32, ptr @g_sym_ShiftRight, align 4
  %c56 = icmp eq i32 %sym_id, %s56
  br i1 %c56, label %r56, label %t57
r56: ret i32 56
t57: %s57 = load i32, ptr @g_sym_JsonSerialize, align 4
  %c57 = icmp eq i32 %sym_id, %s57
  br i1 %c57, label %r57, label %t58
r57: ret i32 57
t58: %s58 = load i32, ptr @g_sym_JsonDeserialize, align 4
  %c58 = icmp eq i32 %sym_id, %s58
  br i1 %c58, label %r58, label %t59
r58: ret i32 58
t59: %s59 = load i32, ptr @g_sym_ndJsonDeserialize, align 4
  %c59 = icmp eq i32 %sym_id, %s59
  br i1 %c59, label %r59, label %t60
r59: ret i32 59
t60: %s60 = load i32, ptr @g_sym_CSVRead, align 4
  %c60 = icmp eq i32 %sym_id, %s60
  br i1 %c60, label %r60, label %t61
r60: ret i32 60
t61: %s61 = load i32, ptr @g_sym_TLCDefer, align 4
  %c61 = icmp eq i32 %sym_id, %s61
  br i1 %c61, label %r61, label %t62
r61: ret i32 61
t62: %s62 = load i32, ptr @g_sym_AssertError, align 4
  %c62 = icmp eq i32 %sym_id, %s62
  br i1 %c62, label %r62, label %t63
r62: ret i32 62
t63: %s63 = load i32, ptr @g_sym_PickSuccessor, align 4
  %c63 = icmp eq i32 %sym_id, %s63
  br i1 %c63, label %r63, label %t64
r63: ret i32 63
t64: %s64 = load i32, ptr @g_sym_bag_plus, align 4
  %c64 = icmp eq i32 %sym_id, %s64
  br i1 %c64, label %r64, label %t65
r64: ret i32 64
t65: %s65 = load i32, ptr @g_sym_bag_minus, align 4
  %c65 = icmp eq i32 %sym_id, %s65
  br i1 %c65, label %r65, label %t66
r65: ret i32 65
t66: %s66 = load i32, ptr @g_sym_SVGElem, align 4
  %c66 = icmp eq i32 %sym_id, %s66
  br i1 %c66, label %r66, label %t67
r66: ret i32 66
t67: %s67 = load i32, ptr @g_sym_SVGElemToString, align 4
  %c67 = icmp eq i32 %sym_id, %s67
  br i1 %c67, label %r67, label %t68
r67: ret i32 67
t68: %s68 = load i32, ptr @g_sym_Rect, align 4
  %c68 = icmp eq i32 %sym_id, %s68
  br i1 %c68, label %r68, label %t69
r68: ret i32 68
t69: %s69 = load i32, ptr @g_sym_Circle, align 4
  %c69 = icmp eq i32 %sym_id, %s69
  br i1 %c69, label %r69, label %t70
r69: ret i32 69
t70: %s70 = load i32, ptr @g_sym_Line, align 4
  %c70 = icmp eq i32 %sym_id, %s70
  br i1 %c70, label %r70, label %t71
r70: ret i32 70
t71: %s71 = load i32, ptr @g_sym_Text, align 4
  %c71 = icmp eq i32 %sym_id, %s71
  br i1 %c71, label %r71, label %t72
r71: ret i32 71
t72: %s72 = load i32, ptr @g_sym_Group, align 4
  %c72 = icmp eq i32 %sym_id, %s72
  br i1 %c72, label %r72, label %t73
r72: ret i32 72
t73: %s73 = load i32, ptr @g_sym_Mean, align 4
  %c73 = icmp eq i32 %sym_id, %s73
  br i1 %c73, label %r73, label %t74
r73: ret i32 73
t74: %s74 = load i32, ptr @g_sym_Variance, align 4
  %c74 = icmp eq i32 %sym_id, %s74
  br i1 %c74, label %r74, label %t75
r74: ret i32 74
t75: %s75 = load i32, ptr @g_sym_IsHappensBefore, align 4
  %c75 = icmp eq i32 %sym_id, %s75
  br i1 %c75, label %r75, label %t76
r75: ret i32 75
t76: %s76 = load i32, ptr @g_sym_ClockUpdate, align 4
  %c76 = icmp eq i32 %sym_id, %s76
  br i1 %c76, label %r76, label %t77
r76: ret i32 76
t77: %s77 = load i32, ptr @g_sym_Add, align 4
  %c77 = icmp eq i32 %sym_id, %s77
  br i1 %c77, label %r77, label %t78
r77: ret i32 77
t78: %s78 = load i32, ptr @g_sym_Half, align 4
  %c78 = icmp eq i32 %sym_id, %s78
  br i1 %c78, label %r78, label %t79
r78: ret i32 78
t79: %s79 = load i32, ptr @g_sym_IsDyadicRational, align 4
  %c79 = icmp eq i32 %sym_id, %s79
  br i1 %c79, label %r79, label %t80
r79: ret i32 79
t80: %s80 = load i32, ptr @g_sym_FoldFunction, align 4
  %c80 = icmp eq i32 %sym_id, %s80
  br i1 %c80, label %r80, label %t81
r80: ret i32 80
t81: %s81 = load i32, ptr @g_sym_FoldFunctionOnSet, align 4
  %c81 = icmp eq i32 %sym_id, %s81
  br i1 %c81, label %r81, label %t82
r81: ret i32 81
t82: %s82 = load i32, ptr @g_sym_ReduceSet, align 4
  %c82 = icmp eq i32 %sym_id, %s82
  br i1 %c82, label %r82, label %t83
r82: ret i32 82
t83: %s83 = load i32, ptr @g_sym_RemoveAt, align 4
  %c83 = icmp eq i32 %sym_id, %s83
  br i1 %c83, label %r83, label %t84
r83: ret i32 83
t84: %s84 = load i32, ptr @g_sym_LongestCommonPrefix, align 4
  %c84 = icmp eq i32 %sym_id, %s84
  br i1 %c84, label %r84, label %t85
r84: ret i32 84
t85: %s85 = load i32, ptr @g_sym_CSVWrite, align 4
  %c85 = icmp eq i32 %sym_id, %s85
  br i1 %c85, label %r85, label %t86
r85: ret i32 85
t86: %s86 = load i32, ptr @g_sym_CSVRecords, align 4
  %c86 = icmp eq i32 %sym_id, %s86
  br i1 %c86, label %r86, label %t87
r86: ret i32 86
t87: %s87 = load i32, ptr @g_sym_IOExec, align 4
  %c87 = icmp eq i32 %sym_id, %s87
  br i1 %c87, label %r87, label %t88
r87: ret i32 87
t88: %s88 = load i32, ptr @g_sym_IOEnvExec, align 4
  %c88 = icmp eq i32 %sym_id, %s88
  br i1 %c88, label %r88, label %t89
r88: ret i32 88
t89: %s89 = load i32, ptr @g_sym_BoundedSeq, align 4
  %c89 = icmp eq i32 %sym_id, %s89
  br i1 %c89, label %r89, label %t90
r89: ret i32 89
t90: %s90 = load i32, ptr @g_sym_SetToDistSeqs, align 4
  %c90 = icmp eq i32 %sym_id, %s90
  br i1 %c90, label %r90, label %t90b
t90b: %s90b = load i32, ptr @g_sym_SetToSeqs, align 4
  %c90b = icmp eq i32 %sym_id, %s90b
  br i1 %c90b, label %r90, label %t91
r90: ret i32 90
t91: %s91 = load i32, ptr @g_sym_atoi, align 4
  %c91 = icmp eq i32 %sym_id, %s91
  br i1 %c91, label %r91, label %t92
r91: ret i32 91
t92: %s92 = load i32, ptr @g_sym_IsPrefix, align 4
  %c92 = icmp eq i32 %sym_id, %s92
  br i1 %c92, label %r92, label %t93
r92: ret i32 92
t93: %s93 = load i32, ptr @g_sym_IsStrictPrefix, align 4
  %c93 = icmp eq i32 %sym_id, %s93
  br i1 %c93, label %r93, label %t94
r93: ret i32 93
t94: %s94 = load i32, ptr @g_sym_IsInjective, align 4
  %c94 = icmp eq i32 %sym_id, %s94
  br i1 %c94, label %r94, label %t95
r94: ret i32 94
t95: %s95 = load i32, ptr @g_sym_AntiFunction, align 4
  %c95 = icmp eq i32 %sym_id, %s95
  br i1 %c95, label %r95, label %t96
r95: ret i32 95
t96: %s96 = load i32, ptr @g_sym_IsStronglyConn, align 4
  %c96 = icmp eq i32 %sym_id, %s96
  br i1 %c96, label %r96, label %t97
r96: ret i32 96
t97: %s97 = load i32, ptr @g_sym_Transpose, align 4
  %c97 = icmp eq i32 %sym_id, %s97
  br i1 %c97, label %r97, label %t98
r97: ret i32 97
t98: %s98 = load i32, ptr @g_sym_IsTreeWithRoot, align 4
  %c98 = icmp eq i32 %sym_id, %s98
  br i1 %c98, label %r98, label %t99
r98: ret i32 98
t99: %s99 = load i32, ptr @g_sym_FunAsSeq, align 4
  %c99 = icmp eq i32 %sym_id, %s99
  br i1 %c99, label %r99, label %t100
r99: ret i32 99
t100: %s100 = load i32, ptr @g_sym_Gen, align 4
  %c100 = icmp eq i32 %sym_id, %s100
  br i1 %c100, label %r100, label %t101
r100: ret i32 100
t101: %s101 = load i32, ptr @g_sym_CausalOrder, align 4
  %c101 = icmp eq i32 %sym_id, %s101
  br i1 %c101, label %r101, label %t102
r101: ret i32 101
t102: %s102 = load i32, ptr @g_sym_Skolem, align 4
  %c102 = icmp eq i32 %sym_id, %s102
  br i1 %c102, label %r102, label %t103
r102: ret i32 102
t103: %s103 = load i32, ptr @g_sym_Expand, align 4
  %c103 = icmp eq i32 %sym_id, %s103
  br i1 %c103, label %r102, label %t104
t104: %s104 = load i32, ptr @g_sym_ConstCardinality, align 4
  %c104 = icmp eq i32 %sym_id, %s104
  br i1 %c104, label %r102, label %t105
t105: %s105 = load i32, ptr @g_sym_Guess, align 4
  %c105 = icmp eq i32 %sym_id, %s105
  br i1 %c105, label %r105, label %t106
r105: ret i32 105
t106: %s106 = load i32, ptr @g_sym_ApaFoldSet, align 4
  %c106 = icmp eq i32 %sym_id, %s106
  br i1 %c106, label %r106, label %t107
r106: ret i32 39
t107: %s107 = load i32, ptr @g_sym_ApaFoldSeqLeft, align 4
  %c107 = icmp eq i32 %sym_id, %s107
  br i1 %c107, label %r107, label %t108
r107: ret i32 107
t108: %s108 = load i32, ptr @g_sym_MkSeq, align 4
  %c108 = icmp eq i32 %sym_id, %s108
  br i1 %c108, label %r108, label %t109
r108: ret i32 108
t109: %s109 = load i32, ptr @g_sym_SetAsFun, align 4
  %c109 = icmp eq i32 %sym_id, %s109
  br i1 %c109, label %r109, label %t110
r109: ret i32 109
t110: %s110 = load i32, ptr @g_sym_Quantify, align 4
  %c110 = icmp eq i32 %sym_id, %s110
  br i1 %c110, label %r110, label %t111
r110: ret i32 110
t111: %s111 = load i32, ptr @g_sym_Seq, align 4
  %c111 = icmp eq i32 %sym_id, %s111
  br i1 %c111, label %r111, label %r0
r111: ret i32 111
r0:  ret i32 0
}

define internal i64 @eval_rng_next() {
entry:
  %r0 = load i64, ptr @g_rng_state, align 8
  %r1 = lshr i64 %r0, 12
  %r2 = xor i64 %r0, %r1
  %r3 = shl i64 %r2, 25
  %r4 = xor i64 %r2, %r3
  %r5 = lshr i64 %r4, 27
  %r6 = xor i64 %r4, %r5
  store i64 %r6, ptr @g_rng_state, align 8
  %r7 = mul i64 %r6, 2685821657736338717
  ret i64 %r7
}

; Check if relation R holds on (x, y): supports both function R[<<x, y>>] = TRUE and set <<x, y>> \in R
define internal i32 @eval_rel_holds(ptr %arena, ptr %rel, ptr %x, ptr %y) {
entry:
  %pair = alloca [2 x ptr], align 8
  store ptr %x, ptr %pair, align 8
  %p1 = getelementptr inbounds [2 x ptr], ptr %pair, i64 0, i64 1
  store ptr %y, ptr %p1, align 8
  %tup = call ptr @val_make_seq(ptr %arena, ptr %pair, i64 2)
  %rt = load i32, ptr %rel, align 4
  %is_set = icmp eq i32 %rt, 4
  br i1 %is_set, label %chk_set, label %chk_fn

chk_set:
  %in = call i32 @val_set_contains(ptr %rel, ptr %tup)
  ret i32 %in

chk_fn:
  %v = call ptr @val_func_apply(ptr %rel, ptr %tup)
  %miss = icmp eq ptr %v, null
  br i1 %miss, label %ret_0, label %chk_b

chk_b:
  %p_a = getelementptr inbounds %Val, ptr %v, i32 0, i32 3
  %a = load i64, ptr %p_a, align 8
  %b = icmp ne i64 %a, 0
  %r = zext i1 %b to i32
  ret i32 %r

ret_0:
  ret i32 0
}

; Recursive helper for Ksubsets(S, k)
define internal void @eval_ksubsets_rec(ptr %arena, ptr %arr, i64 %n, i64 %start, i64 %k, ptr %cur, i64 %cur_len, ptr %out_vec) {
entry:
  %done = icmp eq i64 %cur_len, %k
  br i1 %done, label %emit, label %loop_init

emit:
  %sub = call ptr @val_make_set_presorted(ptr %arena, ptr %cur, i64 %k)
  call void @ptrvec_push(ptr %arena, ptr %out_vec, ptr %sub)
  ret void

loop_init:
  %need = sub i64 %k, %cur_len
  %max_i = sub i64 %n, %need
  %ncl = add i64 %cur_len, 1
  br label %loop

loop:
  %i = phi i64 [ %start, %loop_init ], [ %ni, %body ]
  %ldone = icmp sgt i64 %i, %max_i
  br i1 %ldone, label %ret_blk, label %body

body:
  %s = getelementptr inbounds ptr, ptr %arr, i64 %i
  %el = load ptr, ptr %s, align 8
  %d = getelementptr inbounds ptr, ptr %cur, i64 %cur_len
  store ptr %el, ptr %d, align 8
  %ni = add i64 %i, 1
  call void @eval_ksubsets_rec(ptr %arena, ptr %arr, i64 %n, i64 %ni, i64 %k, ptr %cur, i64 %ncl, ptr %out_vec)
  br label %loop

ret_blk:
  ret void
}

; -----------------------------------------------------------------------------
; Standard Library Built-in Dispatcher:
; @eval_builtin_call(arena, env, sym_id, args, argc, line, out_handled, hint_id) -> ptr
; Sets *out_handled = 1 if sym_id was a built-in (even if error/null returned).
; -----------------------------------------------------------------------------
; -----------------------------------------------------------------------------
; Wave-3 JSON & CSV Pure no_std Helpers
; -----------------------------------------------------------------------------
define internal void @json_buf_push_ch(ptr %buf, i8 %ch) {
entry:
  %slot = alloca i8, align 1
  store i8 %ch, ptr %slot, align 1
  call i32 @buf_push_bytes(ptr %buf, ptr %slot, i64 1)
  ret void
}

define internal void @json_buf_push_i64(ptr %buf, i64 %n) {
entry:
  %tmp = alloca [32 x i8], align 1
  %is_neg = icmp slt i64 %n, 0
  br i1 %is_neg, label %do_neg, label %do_pos

do_neg:
  call void @json_buf_push_ch(ptr %buf, i8 45)
  %neg_u = sub i64 0, %n
  br label %conv

do_pos:
  br label %conv

conv:
  %u0 = phi i64 [ %neg_u, %do_neg ], [ %n, %do_pos ]
  %is_z = icmp eq i64 %u0, 0
  br i1 %is_z, label %push_zero, label %digit_loop

push_zero:
  call void @json_buf_push_ch(ptr %buf, i8 48)
  ret void

digit_loop:
  %u = phi i64 [ %u0, %conv ], [ %unext, %digit_step ]
  %idx = phi i64 [ 32, %conv ], [ %idx_next, %digit_step ]
  %done = icmp eq i64 %u, 0
  br i1 %done, label %emit, label %digit_step

digit_step:
  %rem = urem i64 %u, 10
  %unext = udiv i64 %u, 10
  %d8 = trunc i64 %rem to i8
  %ch = add i8 %d8, 48
  %idx_next = sub i64 %idx, 1
  %dp = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx_next
  store i8 %ch, ptr %dp, align 1
  br label %digit_loop

emit:
  %start_p = getelementptr inbounds [32 x i8], ptr %tmp, i64 0, i64 %idx
  %dlen = sub i64 32, %idx
  call i32 @buf_push_bytes(ptr %buf, ptr %start_p, i64 %dlen)
  ret void
}

define internal void @json_buf_push_escaped_str(ptr %buf, ptr %s, i64 %len) {
entry:
  call void @json_buf_push_ch(ptr %buf, i8 34)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %len
  br i1 %done, label %finish, label %body

body:
  %cp = getelementptr inbounds i8, ptr %s, i64 %i
  %ch = load i8, ptr %cp, align 1
  switch i8 %ch, label %raw [
    i8 34, label %esc_q
    i8 92, label %esc_bs
    i8 10, label %esc_n
    i8 13, label %esc_r
    i8 9,  label %esc_t
  ]

esc_q:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_esc_q, i64 2)
  br label %next
esc_bs:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_esc_bs, i64 2)
  br label %next
esc_n:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_esc_n, i64 2)
  br label %next
esc_r:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_esc_r, i64 2)
  br label %next
esc_t:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_esc_t, i64 2)
  br label %next
raw:
  call void @json_buf_push_ch(ptr %buf, i8 %ch)
  br label %next

next:
  %ni = add i64 %i, 1
  br label %loop

finish:
  call void @json_buf_push_ch(ptr %buf, i8 34)
  ret void
}

define internal void @json_write_val(ptr %buf, ptr %val) {
entry:
  %is_null = icmp eq ptr %val, null
  br i1 %is_null, label %w_null, label %chk_tag

w_null:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_null, i64 4)
  ret void

chk_tag:
  %tag = load i32, ptr %val, align 4
  switch i32 %tag, label %w_null [
    i32 0, label %w_bool
    i32 1, label %w_int
    i32 2, label %w_str
    i32 3, label %w_str
    i32 4, label %w_arr
    i32 5, label %w_arr
    i32 6, label %w_obj
    i32 7, label %w_obj
    i32 8, label %w_iv
  ]

w_bool:
  %p_ba = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %ba = load i64, ptr %p_ba, align 8
  %bt = icmp ne i64 %ba, 0
  br i1 %bt, label %w_true, label %w_false
w_true:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_true, i64 4)
  ret void
w_false:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_false, i64 5)
  ret void

w_int:
  %p_ia = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  call void @json_buf_push_i64(ptr %buf, i64 %ia)
  ret void

w_str:
  %p_sa = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %sa = load i64, ptr %p_sa, align 8
  %ssym = trunc i64 %sa to i32
  %slp = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %ssym, ptr %slp)
  %slen = load i64, ptr %slp, align 8
  call void @json_buf_push_escaped_str(ptr %buf, ptr %sptr, i64 %slen)
  ret void

w_arr:
  call void @json_buf_push_ch(ptr %buf, i8 91)
  %p_al = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %al = load i64, ptr %p_al, align 8
  %p_ad = getelementptr inbounds %Val, ptr %val, i32 0, i32 5
  %ad = load ptr, ptr %p_ad, align 8
  br label %w_arr_loop

w_arr_loop:
  %ai = phi i64 [ 0, %w_arr ], [ %ani, %w_arr_step ]
  %adone = icmp sge i64 %ai, %al
  br i1 %adone, label %w_arr_end, label %w_arr_body

w_arr_body:
  %a_need_c = icmp sgt i64 %ai, 0
  br i1 %a_need_c, label %w_arr_comma, label %w_arr_step
w_arr_comma:
  call void @json_buf_push_ch(ptr %buf, i8 44)
  br label %w_arr_step
w_arr_step:
  %aslot = getelementptr inbounds ptr, ptr %ad, i64 %ai
  %aelem = load ptr, ptr %aslot, align 8
  call void @json_write_val(ptr %buf, ptr %aelem)
  %ani = add i64 %ai, 1
  br label %w_arr_loop

w_arr_end:
  call void @json_buf_push_ch(ptr %buf, i8 93)
  ret void

w_iv:
  call void @json_buf_push_ch(ptr %buf, i8 91)
  %p_ilo = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %ilo = load i64, ptr %p_ilo, align 8
  %p_ihi = getelementptr inbounds %Val, ptr %val, i32 0, i32 4
  %ihi = load i64, ptr %p_ihi, align 8
  br label %w_iv_loop

w_iv_loop:
  %iv_x = phi i64 [ %ilo, %w_iv ], [ %iv_nx, %w_iv_step ]
  %iv_done = icmp sgt i64 %iv_x, %ihi
  br i1 %iv_done, label %w_iv_end, label %w_iv_body

w_iv_body:
  %iv_c = icmp sgt i64 %iv_x, %ilo
  br i1 %iv_c, label %w_iv_comma, label %w_iv_step
w_iv_comma:
  call void @json_buf_push_ch(ptr %buf, i8 44)
  br label %w_iv_step
w_iv_step:
  call void @json_buf_push_i64(ptr %buf, i64 %iv_x)
  %iv_nx = add i64 %iv_x, 1
  br label %w_iv_loop

w_iv_end:
  call void @json_buf_push_ch(ptr %buf, i8 93)
  ret void

w_obj:
  call void @json_buf_push_ch(ptr %buf, i8 123)
  %p_ol = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %ol = load i64, ptr %p_ol, align 8
  %p_od = getelementptr inbounds %Val, ptr %val, i32 0, i32 5
  %od = load ptr, ptr %p_od, align 8
  br label %w_obj_loop

w_obj_loop:
  %oi = phi i64 [ 0, %w_obj ], [ %oni, %w_obj_next ]
  %odone = icmp sge i64 %oi, %ol
  br i1 %odone, label %w_obj_end, label %w_obj_body

w_obj_body:
  %o_need_c = icmp sgt i64 %oi, 0
  br i1 %o_need_c, label %w_obj_comma, label %w_obj_kv
w_obj_comma:
  call void @json_buf_push_ch(ptr %buf, i8 44)
  br label %w_obj_kv
w_obj_kv:
  %kvp = getelementptr inbounds %KVEntry, ptr %od, i64 %oi
  %kp = getelementptr inbounds %KVEntry, ptr %kvp, i32 0, i32 0
  %kv = load ptr, ptr %kp, align 8
  %vp = getelementptr inbounds %KVEntry, ptr %kvp, i32 0, i32 1
  %vv = load ptr, ptr %vp, align 8
  %ktag = load i32, ptr %kv, align 4
  %k_is_str = icmp eq i32 %ktag, 2
  %k_is_mod = icmp eq i32 %ktag, 3
  %k_sm = or i1 %k_is_str, %k_is_mod
  br i1 %k_sm, label %w_ok_str, label %w_ok_chk_int

w_ok_str:
  %p_ksa = getelementptr inbounds %Val, ptr %kv, i32 0, i32 3
  %ksa = load i64, ptr %p_ksa, align 8
  %ksym = trunc i64 %ksa to i32
  %kslp = alloca i64, align 8
  %ksptr = call ptr @intern_get_str(i32 %ksym, ptr %kslp)
  %kslen = load i64, ptr %kslp, align 8
  call void @json_buf_push_escaped_str(ptr %buf, ptr %ksptr, i64 %kslen)
  br label %w_obj_val

w_ok_chk_int:
  %k_is_int = icmp eq i32 %ktag, 1
  br i1 %k_is_int, label %w_ok_int, label %w_ok_other

w_ok_int:
  call void @json_buf_push_ch(ptr %buf, i8 34)
  %p_kia = getelementptr inbounds %Val, ptr %kv, i32 0, i32 3
  %kia = load i64, ptr %p_kia, align 8
  call void @json_buf_push_i64(ptr %buf, i64 %kia)
  call void @json_buf_push_ch(ptr %buf, i8 34)
  br label %w_obj_val

w_ok_other:
  call void @json_buf_push_ch(ptr %buf, i8 34)
  call void @json_buf_push_ch(ptr %buf, i8 34)
  br label %w_obj_val

w_obj_val:
  call void @json_buf_push_ch(ptr %buf, i8 58)
  call void @json_write_val(ptr %buf, ptr %vv)
  br label %w_obj_next

w_obj_next:
  %oni = add i64 %oi, 1
  br label %w_obj_loop

w_obj_end:
  call void @json_buf_push_ch(ptr %buf, i8 125)
  ret void
}

define internal ptr @eval_json_serialize(ptr %arena, ptr %val) {
entry:
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 128)
  call void @json_write_val(ptr %buf, ptr %val)
  %p_d = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_l = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %d = load ptr, ptr %p_d, align 8
  %l = load i64, ptr %p_l, align 8
  %sym = call i32 @intern_str(ptr %d, i64 %l)
  call void @buf_free(ptr %buf)
  %rv = call ptr @val_make_str(ptr %arena, i32 %sym)
  ret ptr %rv
}

define internal void @json_skip_ws(ptr %cur) {
entry:
  %p_d = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 0
  %p_p = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 1
  %p_l = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 2
  %d = load ptr, ptr %p_d, align 8
  %l = load i64, ptr %p_l, align 8
  br label %loop

loop:
  %pos = load i64, ptr %p_p, align 8
  %done = icmp sge i64 %pos, %l
  br i1 %done, label %ret_blk, label %chk

chk:
  %cp = getelementptr inbounds i8, ptr %d, i64 %pos
  %ch = load i8, ptr %cp, align 1
  %w1 = icmp eq i8 %ch, 32
  %w2 = icmp eq i8 %ch, 9
  %w3 = icmp eq i8 %ch, 10
  %w4 = icmp eq i8 %ch, 13
  %w12 = or i1 %w1, %w2
  %w34 = or i1 %w3, %w4
  %ws = or i1 %w12, %w34
  br i1 %ws, label %adv, label %ret_blk

adv:
  %npos = add i64 %pos, 1
  store i64 %npos, ptr %p_p, align 8
  br label %loop

ret_blk:
  ret void
}

define internal i32 @json_parse_str_sym(ptr %arena, ptr %cur) {
entry:
  %p_d = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 0
  %p_p = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 1
  %p_l = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 2
  %d = load ptr, ptr %p_d, align 8
  %l = load i64, ptr %p_l, align 8
  %pos0 = load i64, ptr %p_p, align 8
  %oob = icmp sge i64 %pos0, %l
  br i1 %oob, label %fail, label %chk_q

chk_q:
  %qp = getelementptr inbounds i8, ptr %d, i64 %pos0
  %qch = load i8, ptr %qp, align 1
  %is_q = icmp eq i8 %qch, 34
  br i1 %is_q, label %start, label %fail

start:
  %pos1 = add i64 %pos0, 1
  store i64 %pos1, ptr %p_p, align 8
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 64)
  br label %loop

loop:
  %pos = load i64, ptr %p_p, align 8
  %end = icmp sge i64 %pos, %l
  br i1 %end, label %finish, label %read_ch

read_ch:
  %cp = getelementptr inbounds i8, ptr %d, i64 %pos
  %ch = load i8, ptr %cp, align 1
  %npos = add i64 %pos, 1
  store i64 %npos, ptr %p_p, align 8
  %is_endq = icmp eq i8 %ch, 34
  br i1 %is_endq, label %finish, label %chk_esc

chk_esc:
  %is_bs = icmp eq i8 %ch, 92
  br i1 %is_bs, label %do_esc, label %push_raw

do_esc:
  %e_oob = icmp sge i64 %npos, %l
  br i1 %e_oob, label %finish, label %esc_ch

esc_ch:
  %ep = getelementptr inbounds i8, ptr %d, i64 %npos
  %ech = load i8, ptr %ep, align 1
  %epos2 = add i64 %npos, 1
  store i64 %epos2, ptr %p_p, align 8
  switch i8 %ech, label %esc_lit [
    i8 110, label %esc_nl
    i8 114, label %esc_cr
    i8 116, label %esc_tab
  ]
esc_nl:
  call void @json_buf_push_ch(ptr %buf, i8 10)
  br label %loop
esc_cr:
  call void @json_buf_push_ch(ptr %buf, i8 13)
  br label %loop
esc_tab:
  call void @json_buf_push_ch(ptr %buf, i8 9)
  br label %loop
esc_lit:
  call void @json_buf_push_ch(ptr %buf, i8 %ech)
  br label %loop

push_raw:
  call void @json_buf_push_ch(ptr %buf, i8 %ch)
  br label %loop

finish:
  %p_bd = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_bl = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %bd = load ptr, ptr %p_bd, align 8
  %bl = load i64, ptr %p_bl, align 8
  %sym = call i32 @intern_str(ptr %bd, i64 %bl)
  call void @buf_free(ptr %buf)
  ret i32 %sym

fail:
  ret i32 -1
}

define internal ptr @json_parse_val(ptr %arena, ptr %cur) {
entry:
  call void @json_skip_ws(ptr %cur)
  %p_d = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 0
  %p_p = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 1
  %p_l = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 2
  %d = load ptr, ptr %p_d, align 8
  %pos = load i64, ptr %p_p, align 8
  %l = load i64, ptr %p_l, align 8
  %eof = icmp sge i64 %pos, %l
  br i1 %eof, label %ret_null, label %dispatch

dispatch:
  %cp = getelementptr inbounds i8, ptr %d, i64 %pos
  %ch = load i8, ptr %cp, align 1
  switch i8 %ch, label %chk_num [
    i8 123, label %p_obj
    i8 91,  label %p_arr
    i8 34,  label %p_str
    i8 116, label %p_true
    i8 102, label %p_false
    i8 110, label %p_null
  ]

p_str:
  %ssym = call i32 @json_parse_str_sym(ptr %arena, ptr %cur)
  %sbad = icmp slt i32 %ssym, 0
  br i1 %sbad, label %ret_null, label %p_str_ok
p_str_ok:
  %sv = call ptr @val_make_str(ptr %arena, i32 %ssym)
  ret ptr %sv

p_true:
  %tp = add i64 %pos, 4
  %tp_c = icmp sgt i64 %tp, %l
  %tp_f = select i1 %tp_c, i64 %l, i64 %tp
  store i64 %tp_f, ptr %p_p, align 8
  %tv = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %tv

p_false:
  %fp = add i64 %pos, 5
  %fp_c = icmp sgt i64 %fp, %l
  %fp_f = select i1 %fp_c, i64 %l, i64 %fp
  store i64 %fp_f, ptr %p_p, align 8
  %fv = call ptr @val_make_bool(ptr %arena, i64 0)
  ret ptr %fv

p_null:
  %np = add i64 %pos, 4
  %np_c = icmp sgt i64 %np, %l
  %np_f = select i1 %np_c, i64 %l, i64 %np
  store i64 %np_f, ptr %p_p, align 8
  %nsym = load i32, ptr @g_sym_json_null, align 4
  %nv = call ptr @val_make_str(ptr %arena, i32 %nsym)
  ret ptr %nv

p_arr:
  %ap0 = add i64 %pos, 1
  store i64 %ap0, ptr %p_p, align 8
  %pvec = alloca %PtrVec, align 8
  store ptr null, ptr %pvec, align 8
  %pv_l = getelementptr inbounds %PtrVec, ptr %pvec, i32 0, i32 1
  store i64 0, ptr %pv_l, align 8
  %pv_c = getelementptr inbounds %PtrVec, ptr %pvec, i32 0, i32 2
  store i64 0, ptr %pv_c, align 8
  call void @json_skip_ws(ptr %cur)
  %ap1 = load i64, ptr %p_p, align 8
  %a_eof = icmp sge i64 %ap1, %l
  br i1 %a_eof, label %p_arr_done, label %p_arr_chk_empty

p_arr_chk_empty:
  %acp = getelementptr inbounds i8, ptr %d, i64 %ap1
  %ach = load i8, ptr %acp, align 1
  %a_is_r = icmp eq i8 %ach, 93
  br i1 %a_is_r, label %p_arr_close, label %p_arr_loop

p_arr_loop:
  %ae = call ptr @json_parse_val(ptr %arena, ptr %cur)
  %ae_n = icmp eq ptr %ae, null
  br i1 %ae_n, label %p_arr_done, label %p_arr_push

p_arr_push:
  call void @ptrvec_push(ptr %arena, ptr %pvec, ptr %ae)
  call void @json_skip_ws(ptr %cur)
  %ap2 = load i64, ptr %p_p, align 8
  %a_eof2 = icmp sge i64 %ap2, %l
  br i1 %a_eof2, label %p_arr_done, label %p_arr_sep

p_arr_sep:
  %asp = getelementptr inbounds i8, ptr %d, i64 %ap2
  %asch = load i8, ptr %asp, align 1
  %a_is_c = icmp eq i8 %asch, 44
  br i1 %a_is_c, label %p_arr_comma, label %p_arr_chk_r

p_arr_comma:
  %ap3 = add i64 %ap2, 1
  store i64 %ap3, ptr %p_p, align 8
  br label %p_arr_loop

p_arr_chk_r:
  %a_is_r2 = icmp eq i8 %asch, 93
  br i1 %a_is_r2, label %p_arr_close, label %p_arr_done

p_arr_close:
  %ap4 = load i64, ptr %p_p, align 8
  %ap5 = add i64 %ap4, 1
  store i64 %ap5, ptr %p_p, align 8
  br label %p_arr_done

p_arr_done:
  %aitems = load ptr, ptr %pvec, align 8
  %alen = load i64, ptr %pv_l, align 8
  %arv = call ptr @val_make_seq(ptr %arena, ptr %aitems, i64 %alen)
  ret ptr %arv

p_obj:
  %op0 = add i64 %pos, 1
  store i64 %op0, ptr %p_p, align 8
  %kvvec = alloca %KVVec, align 8
  store ptr null, ptr %kvvec, align 8
  %kv_l = getelementptr inbounds %KVVec, ptr %kvvec, i32 0, i32 1
  store i64 0, ptr %kv_l, align 8
  %kv_c = getelementptr inbounds %KVVec, ptr %kvvec, i32 0, i32 2
  store i64 0, ptr %kv_c, align 8
  call void @json_skip_ws(ptr %cur)
  %op1 = load i64, ptr %p_p, align 8
  %o_eof = icmp sge i64 %op1, %l
  br i1 %o_eof, label %p_obj_done, label %p_obj_chk_empty

p_obj_chk_empty:
  %ocp = getelementptr inbounds i8, ptr %d, i64 %op1
  %och = load i8, ptr %ocp, align 1
  %o_is_r = icmp eq i8 %och, 125
  br i1 %o_is_r, label %p_obj_close, label %p_obj_loop

p_obj_loop:
  call void @json_skip_ws(ptr %cur)
  %ksym = call i32 @json_parse_str_sym(ptr %arena, ptr %cur)
  %kbad = icmp slt i32 %ksym, 0
  br i1 %kbad, label %p_obj_done, label %p_obj_colon

p_obj_colon:
  call void @json_skip_ws(ptr %cur)
  %op_c = load i64, ptr %p_p, align 8
  %o_eof_c = icmp sge i64 %op_c, %l
  br i1 %o_eof_c, label %p_obj_done, label %p_obj_colon2

p_obj_colon2:
  %oclp = getelementptr inbounds i8, ptr %d, i64 %op_c
  %oclch = load i8, ptr %oclp, align 1
  %is_col = icmp eq i8 %oclch, 58
  br i1 %is_col, label %p_obj_adv_c, label %p_obj_done

p_obj_adv_c:
  %op_v = add i64 %op_c, 1
  store i64 %op_v, ptr %p_p, align 8
  %ov = call ptr @json_parse_val(ptr %arena, ptr %cur)
  %ov_n = icmp eq ptr %ov, null
  br i1 %ov_n, label %p_obj_done, label %p_obj_push

p_obj_push:
  %kval = call ptr @val_make_str(ptr %arena, i32 %ksym)
  call void @kvvec_push(ptr %arena, ptr %kvvec, ptr %kval, ptr %ov)
  call void @json_skip_ws(ptr %cur)
  %op2 = load i64, ptr %p_p, align 8
  %o_eof2 = icmp sge i64 %op2, %l
  br i1 %o_eof2, label %p_obj_done, label %p_obj_sep

p_obj_sep:
  %osp = getelementptr inbounds i8, ptr %d, i64 %op2
  %osch = load i8, ptr %osp, align 1
  %o_is_c = icmp eq i8 %osch, 44
  br i1 %o_is_c, label %p_obj_comma, label %p_obj_chk_r

p_obj_comma:
  %op3 = add i64 %op2, 1
  store i64 %op3, ptr %p_p, align 8
  br label %p_obj_loop

p_obj_chk_r:
  %o_is_r2 = icmp eq i8 %osch, 125
  br i1 %o_is_r2, label %p_obj_close, label %p_obj_done

p_obj_close:
  %op4 = load i64, ptr %p_p, align 8
  %op5 = add i64 %op4, 1
  store i64 %op5, ptr %p_p, align 8
  br label %p_obj_done

p_obj_done:
  %oitems = load ptr, ptr %kvvec, align 8
  %olen = load i64, ptr %kv_l, align 8
  %orv = call ptr @val_make_record(ptr %arena, ptr %oitems, i64 %olen)
  ret ptr %orv

chk_num:
  %is_minus = icmp eq i8 %ch, 45
  %ge0 = icmp uge i8 %ch, 48
  %le9 = icmp ule i8 %ch, 57
  %is_dig = and i1 %ge0, %le9
  %is_num = or i1 %is_minus, %is_dig
  br i1 %is_num, label %p_num, label %ret_null

p_num:
  %num_p0 = select i1 %is_minus, i64 1, i64 0
  %num_p1 = add i64 %pos, %num_p0
  store i64 %num_p1, ptr %p_p, align 8
  br label %num_loop

num_loop:
  %nacc = phi i64 [ 0, %p_num ], [ %nacc_next, %num_step ]
  %npos = load i64, ptr %p_p, align 8
  %neof = icmp sge i64 %npos, %l
  br i1 %neof, label %num_done, label %num_chk

num_chk:
  %ncp = getelementptr inbounds i8, ptr %d, i64 %npos
  %nch = load i8, ptr %ncp, align 1
  %nd0 = icmp uge i8 %nch, 48
  %nd9 = icmp ule i8 %nch, 57
  %nd = and i1 %nd0, %nd9
  br i1 %nd, label %num_step, label %num_skip_frac

num_step:
  %n10 = mul i64 %nacc, 10
  %ndig = sub i8 %nch, 48
  %ndig64 = zext i8 %ndig to i64
  %nacc_next = add i64 %n10, %ndig64
  %npos2 = add i64 %npos, 1
  store i64 %npos2, ptr %p_p, align 8
  br label %num_loop

num_skip_frac:
  %is_dot = icmp eq i8 %nch, 46
  %is_e1  = icmp eq i8 %nch, 101
  %is_e2  = icmp eq i8 %nch, 69
  %is_fe  = or i1 %is_dot, %is_e1
  %is_fe2 = or i1 %is_fe, %is_e2
  br i1 %is_fe2, label %frac_loop, label %num_done

frac_loop:
  %fpos = load i64, ptr %p_p, align 8
  %feof = icmp sge i64 %fpos, %l
  br i1 %feof, label %num_done, label %frac_chk

frac_chk:
  %fcp = getelementptr inbounds i8, ptr %d, i64 %fpos
  %fch = load i8, ptr %fcp, align 1
  %fd0 = icmp uge i8 %fch, 48
  %fd9 = icmp ule i8 %fch, 57
  %fd  = and i1 %fd0, %fd9
  %f1  = icmp eq i8 %fch, 46
  %f2  = icmp eq i8 %fch, 101
  %f3  = icmp eq i8 %fch, 69
  %f4  = icmp eq i8 %fch, 43
  %f5  = icmp eq i8 %fch, 45
  %fa  = or i1 %fd, %f1
  %fb  = or i1 %f2, %f3
  %fc  = or i1 %f4, %f5
  %fab = or i1 %fa, %fb
  %fok = or i1 %fab, %fc
  br i1 %fok, label %frac_adv, label %num_done

frac_adv:
  %fpos2 = add i64 %fpos, 1
  store i64 %fpos2, ptr %p_p, align 8
  br label %frac_loop

num_done:
  %neg_acc = sub i64 0, %nacc
  %final_n = select i1 %is_minus, i64 %neg_acc, i64 %nacc
  %nrv = call ptr @val_make_int(ptr %arena, i64 %final_n)
  ret ptr %nrv

ret_null:
  ret ptr null
}

define internal ptr @eval_read_file_val(ptr %arena, ptr %path_val, ptr %out_len) {
entry:
  %is_n = icmp eq ptr %path_val, null
  br i1 %is_n, label %fail, label %chk_t
chk_t:
  %t = load i32, ptr %path_val, align 4
  %is_s = icmp eq i32 %t, 2
  br i1 %is_s, label %do_read, label %fail
do_read:
  %p_a = getelementptr inbounds %Val, ptr %path_val, i32 0, i32 3
  %a = load i64, ptr %p_a, align 8
  %sym = trunc i64 %a to i32
  %slp = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %sym, ptr %slp)
  %slen = load i64, ptr %slp, align 8
  %sz = add i64 %slen, 1
  %cstr = call ptr @arena_alloc(ptr %arena, i64 %sz)
  call ptr @rt_memcpy(ptr %cstr, ptr %sptr, i64 %slen)
  %endp = getelementptr inbounds i8, ptr %cstr, i64 %slen
  store i8 0, ptr %endp, align 1
  %data = call ptr @io_read_file(ptr %arena, ptr %cstr, ptr %out_len)
  %got_data = icmp ne ptr %data, null
  br i1 %got_data, label %ret_ok, label %try_spec_dir

ret_ok:
  ret ptr %data

try_spec_dir:
  %sdir = call ptr @main_get_spec_dir()
  %sdir_null = icmp eq ptr %sdir, null
  br i1 %sdir_null, label %fail, label %sdir_len_done

sdir_len_done:
  %di = call i64 @rt_strlen(ptr %sdir)
  %has_dir = icmp sgt i64 %di, 0
  br i1 %has_dir, label %find_slash, label %fail

find_slash:
  %si = phi i64 [ 0, %sdir_len_done ], [ %nsi, %find_slash_step ]
  %last_sl = phi i64 [ -1, %sdir_len_done ], [ %nlast_sl, %find_slash_step ]
  %sdone = icmp sge i64 %si, %slen
  br i1 %sdone, label %build_alt, label %find_slash_step

find_slash_step:
  %sp_c = getelementptr inbounds i8, ptr %sptr, i64 %si
  %sc = load i8, ptr %sp_c, align 1
  %is_sl = icmp eq i8 %sc, 47
  %nlast_sl = select i1 %is_sl, i64 %si, i64 %last_sl
  %nsi = add i64 %si, 1
  br label %find_slash

build_alt:
  %bstart = add i64 %last_sl, 1
  %blen = sub i64 %slen, %bstart
  %bptr = getelementptr inbounds i8, ptr %sptr, i64 %bstart
  %tot = add i64 %di, %blen
  %tot1 = add i64 %tot, 1
  %alt = call ptr @arena_alloc(ptr %arena, i64 %tot1)
  call ptr @rt_memcpy(ptr %alt, ptr %sdir, i64 %di)
  %alt_b = getelementptr inbounds i8, ptr %alt, i64 %di
  call ptr @rt_memcpy(ptr %alt_b, ptr %bptr, i64 %blen)
  %alt_e = getelementptr inbounds i8, ptr %alt, i64 %tot
  store i8 0, ptr %alt_e, align 1
  %data2 = call ptr @io_read_file(ptr %arena, ptr %alt, ptr %out_len)
  ret ptr %data2
fail:
  store i64 0, ptr %out_len, align 8
  ret ptr null
}

define internal ptr @eval_json_deserialize(ptr %arena, ptr %arg_val) {
entry:
  %is_n = icmp eq ptr %arg_val, null
  br i1 %is_n, label %ret_null, label %chk_t
chk_t:
  %t = load i32, ptr %arg_val, align 4
  %is_s = icmp eq i32 %t, 2
  br i1 %is_s, label %inspect, label %ret_null

inspect:
  %p_a = getelementptr inbounds %Val, ptr %arg_val, i32 0, i32 3
  %a = load i64, ptr %p_a, align 8
  %sym = trunc i64 %a to i32
  %slp = alloca i64, align 8
  %sptr = call ptr @intern_get_str(i32 %sym, ptr %slp)
  %slen = load i64, ptr %slp, align 8
  %cur = alloca %JsonCursor, align 8
  %p_cd = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 0
  %p_cp = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 1
  %p_cl = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 2
  store ptr %sptr, ptr %p_cd, align 8
  store i64 0, ptr %p_cp, align 8
  store i64 %slen, ptr %p_cl, align 8
  call void @json_skip_ws(ptr %cur)
  %pos = load i64, ptr %p_cp, align 8
  %empty = icmp sge i64 %pos, %slen
  br i1 %empty, label %ret_null, label %chk_inline

chk_inline:
  %fp = getelementptr inbounds i8, ptr %sptr, i64 %pos
  %fch = load i8, ptr %fp, align 1
  %c_obj = icmp eq i8 %fch, 123
  %c_arr = icmp eq i8 %fch, 91
  %c_str = icmp eq i8 %fch, 34
  %c_neg = icmp eq i8 %fch, 45
  %c_d0  = icmp uge i8 %fch, 48
  %c_d9  = icmp ule i8 %fch, 57
  %c_dig = and i1 %c_d0, %c_d9
  %m1 = or i1 %c_obj, %c_arr
  %m2 = or i1 %c_str, %c_neg
  %m3 = or i1 %m1, %m2
  %m4 = or i1 %m3, %c_dig
  br i1 %m4, label %parse_inline, label %try_file

try_file:
  %flp = alloca i64, align 8
  %fdata = call ptr @eval_read_file_val(ptr %arena, ptr %arg_val, ptr %flp)
  %f_null = icmp eq ptr %fdata, null
  br i1 %f_null, label %parse_inline, label %parse_file

parse_file:
  %flen = load i64, ptr %flp, align 8
  store ptr %fdata, ptr %p_cd, align 8
  store i64 0, ptr %p_cp, align 8
  store i64 %flen, ptr %p_cl, align 8
  %frv = call ptr @json_parse_val(ptr %arena, ptr %cur)
  ret ptr %frv

parse_inline:
  %irv = call ptr @json_parse_val(ptr %arena, ptr %cur)
  ret ptr %irv

ret_null:
  ret ptr null
}

define internal ptr @eval_ndjson_deserialize(ptr %arena, ptr %path_val) {
entry:
  %flp = alloca i64, align 8
  %fdata = call ptr @eval_read_file_val(ptr %arena, ptr %path_val, ptr %flp)
  %f_null = icmp eq ptr %fdata, null
  br i1 %f_null, label %ret_empty, label %parse

ret_empty:
  %emp = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %emp

parse:
  %flen = load i64, ptr %flp, align 8
  %cur = alloca %JsonCursor, align 8
  %p_cd = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 0
  %p_cp = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 1
  %p_cl = getelementptr inbounds %JsonCursor, ptr %cur, i32 0, i32 2
  store ptr %fdata, ptr %p_cd, align 8
  store i64 0, ptr %p_cp, align 8
  store i64 %flen, ptr %p_cl, align 8
  %pvec = alloca %PtrVec, align 8
  store ptr null, ptr %pvec, align 8
  %pv_l = getelementptr inbounds %PtrVec, ptr %pvec, i32 0, i32 1
  store i64 0, ptr %pv_l, align 8
  %pv_c = getelementptr inbounds %PtrVec, ptr %pvec, i32 0, i32 2
  store i64 0, ptr %pv_c, align 8
  br label %loop

loop:
  call void @json_skip_ws(ptr %cur)
  %pos = load i64, ptr %p_cp, align 8
  %done = icmp sge i64 %pos, %flen
  br i1 %done, label %finish, label %step

step:
  %v = call ptr @json_parse_val(ptr %arena, ptr %cur)
  %vn = icmp eq ptr %v, null
  br i1 %vn, label %finish, label %push

push:
  call void @ptrvec_push(ptr %arena, ptr %pvec, ptr %v)
  br label %loop

finish:
  %items = load ptr, ptr %pvec, align 8
  %len = load i64, ptr %pv_l, align 8
  %rv = call ptr @val_make_seq(ptr %arena, ptr %items, i64 %len)
  ret ptr %rv
}

define internal ptr @eval_csv_read(ptr %arena, ptr %hdrs_val, ptr %delim_val, ptr %path_val) {
entry:
  %flp = alloca i64, align 8
  %fdata = call ptr @eval_read_file_val(ptr %arena, ptr %path_val, ptr %flp)
  %f_null = icmp eq ptr %fdata, null
  br i1 %f_null, label %ret_empty, label %setup

ret_empty:
  %emp = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %emp

setup:
  %flen = load i64, ptr %flp, align 8
  %p_hl = getelementptr inbounds %Val, ptr %hdrs_val, i32 0, i32 3
  %nhdr = load i64, ptr %p_hl, align 8
  %p_hd = getelementptr inbounds %Val, ptr %hdrs_val, i32 0, i32 5
  %harr = load ptr, ptr %p_hd, align 8
  %p_da = getelementptr inbounds %Val, ptr %delim_val, i32 0, i32 3
  %da = load i64, ptr %p_da, align 8
  %dsym = trunc i64 %da to i32
  %dlp = alloca i64, align 8
  %dptr = call ptr @intern_get_str(i32 %dsym, ptr %dlp)
  %dlen = load i64, ptr %dlp, align 8
  %has_d = icmp sgt i64 %dlen, 0
  br i1 %has_d, label %ld_delim, label %def_delim

ld_delim:
  %dch_ld = load i8, ptr %dptr, align 1
  br label %start_rows

def_delim:
  br label %start_rows

start_rows:
  %delim = phi i8 [ %dch_ld, %ld_delim ], [ 44, %def_delim ]
  %pvec = alloca %PtrVec, align 8
  store ptr null, ptr %pvec, align 8
  %pv_l = getelementptr inbounds %PtrVec, ptr %pvec, i32 0, i32 1
  store i64 0, ptr %pv_l, align 8
  %pv_c = getelementptr inbounds %PtrVec, ptr %pvec, i32 0, i32 2
  store i64 0, ptr %pv_c, align 8
  br label %row_loop

row_loop:
  %pos = phi i64 [ 0, %start_rows ], [ %pos_skip, %skip_nl ], [ %next_row_pos, %row_advance ]
  %row_idx = phi i64 [ 0, %start_rows ], [ %row_idx, %skip_nl ], [ %next_row_idx, %row_advance ]
  %eof = icmp sge i64 %pos, %flen
  br i1 %eof, label %finish, label %chk_nl

chk_nl:
  %cp0 = getelementptr inbounds i8, ptr %fdata, i64 %pos
  %ch0 = load i8, ptr %cp0, align 1
  %is_lf = icmp eq i8 %ch0, 10
  %is_cr = icmp eq i8 %ch0, 13
  %is_nl = or i1 %is_lf, %is_cr
  br i1 %is_nl, label %skip_nl, label %find_eol

skip_nl:
  %pos_skip = add i64 %pos, 1
  br label %row_loop

find_eol:
  %ep = phi i64 [ %pos, %chk_nl ], [ %ep_next, %eol_step ]
  %ep_eof = icmp sge i64 %ep, %flen
  br i1 %ep_eof, label %eol_found, label %eol_chk

eol_chk:
  %ecp = getelementptr inbounds i8, ptr %fdata, i64 %ep
  %ech = load i8, ptr %ecp, align 1
  %e_lf = icmp eq i8 %ech, 10
  br i1 %e_lf, label %eol_found, label %eol_step

eol_step:
  %ep_next = add i64 %ep, 1
  br label %find_eol

eol_found:
  %has_cr_chk = icmp sgt i64 %ep, %pos
  br i1 %has_cr_chk, label %chk_trail_cr, label %no_trail_cr

chk_trail_cr:
  %ep_m1 = sub i64 %ep, 1
  %crp = getelementptr inbounds i8, ptr %fdata, i64 %ep_m1
  %crch = load i8, ptr %crp, align 1
  %is_tcr = icmp eq i8 %crch, 13
  %line_end = select i1 %is_tcr, i64 %ep_m1, i64 %ep
  br label %parse_cols

no_trail_cr:
  br label %parse_cols

parse_cols:
  %lend = phi i64 [ %line_end, %chk_trail_cr ], [ %ep, %no_trail_cr ]
  %kv_bytes = shl i64 %nhdr, 4
  %kvs = call ptr @arena_alloc(ptr %arena, i64 %kv_bytes)
  br label %col_loop

col_loop:
  %ci = phi i64 [ 0, %parse_cols ], [ %cni, %col_store ]
  %cpos = phi i64 [ %pos, %parse_cols ], [ %cpos_after, %col_store ]
  %cdone = icmp sge i64 %ci, %nhdr
  br i1 %cdone, label %row_done, label %col_body

col_body:
  %c_at_end = icmp sge i64 %cpos, %lend
  br i1 %c_at_end, label %col_empty, label %col_chk_quote

col_empty:
  %esym = call i32 @intern_str(ptr %fdata, i64 0)
  br label %col_store

col_chk_quote:
  %fqp = getelementptr inbounds i8, ptr %fdata, i64 %cpos
  %fqch = load i8, ptr %fqp, align 1
  %is_q = icmp eq i8 %fqch, 34
  br i1 %is_q, label %col_quoted, label %col_unquoted

col_quoted:
  %qs = add i64 %cpos, 1
  br label %q_scan

q_scan:
  %qp = phi i64 [ %qs, %col_quoted ], [ %qp_next, %q_step ]
  %q_eof = icmp sge i64 %qp, %lend
  br i1 %q_eof, label %q_end, label %q_chk

q_chk:
  %qcp = getelementptr inbounds i8, ptr %fdata, i64 %qp
  %qch = load i8, ptr %qcp, align 1
  %q_eq = icmp eq i8 %qch, 34
  br i1 %q_eq, label %q_end, label %q_step

q_step:
  %qp_next = add i64 %qp, 1
  br label %q_scan

q_end:
  %qlen = sub i64 %qp, %qs
  %qstart_p = getelementptr inbounds i8, ptr %fdata, i64 %qs
  %qsym = call i32 @intern_str(ptr %qstart_p, i64 %qlen)
  %q_after1 = add i64 %qp, 1
  %q_in = icmp slt i64 %q_after1, %lend
  br i1 %q_in, label %q_chk_d, label %col_store

q_chk_d:
  %qdp = getelementptr inbounds i8, ptr %fdata, i64 %q_after1
  %qdch = load i8, ptr %qdp, align 1
  %q_is_d = icmp eq i8 %qdch, %delim
  %q_after2 = add i64 %q_after1, 1
  %q_after_f = select i1 %q_is_d, i64 %q_after2, i64 %q_after1
  br label %col_store

col_unquoted:
  br label %u_scan

u_scan:
  %up = phi i64 [ %cpos, %col_unquoted ], [ %up_next, %u_step ]
  %u_eof = icmp sge i64 %up, %lend
  br i1 %u_eof, label %u_end, label %u_chk

u_chk:
  %ucp = getelementptr inbounds i8, ptr %fdata, i64 %up
  %uch = load i8, ptr %ucp, align 1
  %u_eq = icmp eq i8 %uch, %delim
  br i1 %u_eq, label %u_end, label %u_step

u_step:
  %up_next = add i64 %up, 1
  br label %u_scan

u_end:
  %ulen = sub i64 %up, %cpos
  %ustart_p = getelementptr inbounds i8, ptr %fdata, i64 %cpos
  %usym = call i32 @intern_str(ptr %ustart_p, i64 %ulen)
  %u_has_d = icmp slt i64 %up, %lend
  %u_after1 = add i64 %up, 1
  %u_after = select i1 %u_has_d, i64 %u_after1, i64 %up
  br label %col_store

col_store:
  %fsym = phi i32 [ %esym, %col_empty ], [ %qsym, %q_end ], [ %qsym, %q_chk_d ], [ %usym, %u_end ]
  %cpos_after = phi i64 [ %cpos, %col_empty ], [ %q_after1, %q_end ], [ %q_after_f, %q_chk_d ], [ %u_after, %u_end ]
  %hslot = getelementptr inbounds ptr, ptr %harr, i64 %ci
  %hk = load ptr, ptr %hslot, align 8
  %fv = call ptr @val_make_str(ptr %arena, i32 %fsym)
  %kv_ent = getelementptr inbounds %KVEntry, ptr %kvs, i64 %ci
  %kv_kp = getelementptr inbounds %KVEntry, ptr %kv_ent, i32 0, i32 0
  store ptr %hk, ptr %kv_kp, align 8
  %kv_vp = getelementptr inbounds %KVEntry, ptr %kv_ent, i32 0, i32 1
  store ptr %fv, ptr %kv_vp, align 8
  %cni = add i64 %ci, 1
  br label %col_loop

row_done:
  %is_first_row = icmp eq i64 %row_idx, 0
  %has_hdrs_chk = icmp sgt i64 %nhdr, 0
  %chk_hdr_row = and i1 %is_first_row, %has_hdrs_chk
  br i1 %chk_hdr_row, label %hdr_cmp_loop, label %row_push

hdr_cmp_loop:
  %hci = phi i64 [ 0, %row_done ], [ %hcni, %hdr_cmp_next ]
  %hcdone = icmp sge i64 %hci, %nhdr
  br i1 %hcdone, label %row_advance, label %hdr_cmp_step

hdr_cmp_step:
  %hc_ent = getelementptr inbounds %KVEntry, ptr %kvs, i64 %hci
  %hc_kp = getelementptr inbounds %KVEntry, ptr %hc_ent, i32 0, i32 0
  %hc_k = load ptr, ptr %hc_kp, align 8
  %hc_vp = getelementptr inbounds %KVEntry, ptr %hc_ent, i32 0, i32 1
  %hc_v = load ptr, ptr %hc_vp, align 8
  %hc_eq = call i32 @val_eq(ptr %hc_k, ptr %hc_v)
  %hc_match = icmp ne i32 %hc_eq, 0
  br i1 %hc_match, label %hdr_cmp_next, label %row_push

hdr_cmp_next:
  %hcni = add i64 %hci, 1
  br label %hdr_cmp_loop

row_push:
  %rec = call ptr @val_make_record(ptr %arena, ptr %kvs, i64 %nhdr)
  call void @ptrvec_push(ptr %arena, ptr %pvec, ptr %rec)
  br label %row_advance

row_advance:
  %next_row_pos = add i64 %ep, 1
  %next_row_idx = add i64 %row_idx, 1
  br label %row_loop

finish:
  %items = load ptr, ptr %pvec, align 8
  %len = load i64, ptr %pv_l, align 8
  %rv = call ptr @val_make_seq(ptr %arena, ptr %items, i64 %len)
  ret ptr %rv
}

; -----------------------------------------------------------------------------
; Final-Wave CommunityModules Helpers (SVG & DyadicRationals)
; -----------------------------------------------------------------------------
define internal ptr @eval_svg_make_elem(ptr %arena, ptr %name_v, ptr %attrs_v, ptr %children_v, ptr %text_v) {
entry:
  %kvs = alloca [4 x %KVEntry], align 8
  %s0 = load i32, ptr @g_sym_f_name, align 4
  %s1 = load i32, ptr @g_sym_f_attrs, align 4
  %s2 = load i32, ptr @g_sym_f_children, align 4
  %s3 = load i32, ptr @g_sym_f_innerText, align 4
  %k0 = call ptr @val_make_str(ptr %arena, i32 %s0)
  %k1 = call ptr @val_make_str(ptr %arena, i32 %s1)
  %k2 = call ptr @val_make_str(ptr %arena, i32 %s2)
  %k3 = call ptr @val_make_str(ptr %arena, i32 %s3)
  %e0 = getelementptr inbounds [4 x %KVEntry], ptr %kvs, i64 0, i64 0
  store ptr %k0, ptr %e0, align 8
  %e0v = getelementptr inbounds %KVEntry, ptr %e0, i32 0, i32 1
  store ptr %name_v, ptr %e0v, align 8
  %e1 = getelementptr inbounds [4 x %KVEntry], ptr %kvs, i64 0, i64 1
  store ptr %k1, ptr %e1, align 8
  %e1v = getelementptr inbounds %KVEntry, ptr %e1, i32 0, i32 1
  store ptr %attrs_v, ptr %e1v, align 8
  %e2 = getelementptr inbounds [4 x %KVEntry], ptr %kvs, i64 0, i64 2
  store ptr %k2, ptr %e2, align 8
  %e2v = getelementptr inbounds %KVEntry, ptr %e2, i32 0, i32 1
  store ptr %children_v, ptr %e2v, align 8
  %e3 = getelementptr inbounds [4 x %KVEntry], ptr %kvs, i64 0, i64 3
  store ptr %k3, ptr %e3, align 8
  %e3v = getelementptr inbounds %KVEntry, ptr %e3, i32 0, i32 1
  store ptr %text_v, ptr %e3v, align 8
  %rv = call ptr @val_make_record(ptr %arena, ptr %kvs, i64 4)
  ret ptr %rv
}

define internal void @svg_write_val_text(ptr %buf, ptr %val) {
entry:
  %is_n = icmp eq ptr %val, null
  br i1 %is_n, label %ret_blk, label %sw
sw:
  %tag = load i32, ptr %val, align 4
  switch i32 %tag, label %ret_blk [
    i32 0, label %w_bool
    i32 1, label %w_int
    i32 2, label %w_str
    i32 3, label %w_str
  ]
w_bool:
  %p_ba = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %ba = load i64, ptr %p_ba, align 8
  %bt = icmp ne i64 %ba, 0
  br i1 %bt, label %w_t, label %w_f
w_t:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_true, i64 4)
  ret void
w_f:
  call i32 @buf_push_bytes(ptr %buf, ptr @.s_json_false, i64 5)
  ret void
w_int:
  %p_ia = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %ia = load i64, ptr %p_ia, align 8
  call void @json_buf_push_i64(ptr %buf, i64 %ia)
  ret void
w_str:
  %p_sa = getelementptr inbounds %Val, ptr %val, i32 0, i32 3
  %sa = load i64, ptr %p_sa, align 8
  %sym = trunc i64 %sa to i32
  %slp = alloca i64, align 8
  %sp = call ptr @intern_get_str(i32 %sym, ptr %slp)
  %sl = load i64, ptr %slp, align 8
  call i32 @buf_push_bytes(ptr %buf, ptr %sp, i64 %sl)
  ret void
ret_blk:
  ret void
}

define internal void @svg_write_elem(ptr %buf, ptr %elem) {
entry:
  %is_n = icmp eq ptr %elem, null
  br i1 %is_n, label %ret_blk, label %go
go:
  %s_name = load i32, ptr @g_sym_f_name, align 4
  %s_attrs = load i32, ptr @g_sym_f_attrs, align 4
  %s_ch = load i32, ptr @g_sym_f_children, align 4
  %s_txt = load i32, ptr @g_sym_f_innerText, align 4
  %v_name = call ptr @val_record_get_sym(ptr %elem, i32 %s_name)
  %v_attrs = call ptr @val_record_get_sym(ptr %elem, i32 %s_attrs)
  %v_ch = call ptr @val_record_get_sym(ptr %elem, i32 %s_ch)
  %v_txt = call ptr @val_record_get_sym(ptr %elem, i32 %s_txt)
  call void @json_buf_push_ch(ptr %buf, i8 60) ; '<'
  call void @svg_write_val_text(ptr %buf, ptr %v_name)
  %has_a = icmp ne ptr %v_attrs, null
  br i1 %has_a, label %chk_attrs, label %close_open

chk_attrs:
  %atag = load i32, ptr %v_attrs, align 4
  %a_rec = icmp eq i32 %atag, 6
  %a_fn = icmp eq i32 %atag, 7
  %a_ok = or i1 %a_rec, %a_fn
  br i1 %a_ok, label %attrs_init, label %close_open

attrs_init:
  %p_al = getelementptr inbounds %Val, ptr %v_attrs, i32 0, i32 3
  %al = load i64, ptr %p_al, align 8
  %p_ad = getelementptr inbounds %Val, ptr %v_attrs, i32 0, i32 5
  %ad = load ptr, ptr %p_ad, align 8
  br label %attrs_loop

attrs_loop:
  %ai = phi i64 [ 0, %attrs_init ], [ %ani, %attrs_body ]
  %adone = icmp sge i64 %ai, %al
  br i1 %adone, label %close_open, label %attrs_body

attrs_body:
  %akv = getelementptr inbounds %KVEntry, ptr %ad, i64 %ai
  %ak = load ptr, ptr %akv, align 8
  %avp = getelementptr inbounds %KVEntry, ptr %akv, i32 0, i32 1
  %av = load ptr, ptr %avp, align 8
  call void @json_buf_push_ch(ptr %buf, i8 32) ; ' '
  call void @svg_write_val_text(ptr %buf, ptr %ak)
  call void @json_buf_push_ch(ptr %buf, i8 61) ; '='
  call void @json_buf_push_ch(ptr %buf, i8 34) ; '"'
  call void @svg_write_val_text(ptr %buf, ptr %av)
  call void @json_buf_push_ch(ptr %buf, i8 34) ; '"'
  %ani = add i64 %ai, 1
  br label %attrs_loop

close_open:
  call void @json_buf_push_ch(ptr %buf, i8 62) ; '>'
  call void @svg_write_val_text(ptr %buf, ptr %v_txt)
  %has_c = icmp ne ptr %v_ch, null
  br i1 %has_c, label %chk_ch, label %close_tag

chk_ch:
  %ctag = load i32, ptr %v_ch, align 4
  %c_seq = icmp eq i32 %ctag, 5
  br i1 %c_seq, label %ch_init, label %close_tag

ch_init:
  %p_cl = getelementptr inbounds %Val, ptr %v_ch, i32 0, i32 3
  %cl = load i64, ptr %p_cl, align 8
  %p_cd = getelementptr inbounds %Val, ptr %v_ch, i32 0, i32 5
  %cd = load ptr, ptr %p_cd, align 8
  br label %ch_loop

ch_loop:
  %ci = phi i64 [ 0, %ch_init ], [ %cni, %ch_body ]
  %cdone = icmp sge i64 %ci, %cl
  br i1 %cdone, label %close_tag, label %ch_body

ch_body:
  %cslot = getelementptr inbounds ptr, ptr %cd, i64 %ci
  %cel = load ptr, ptr %cslot, align 8
  call void @svg_write_elem(ptr %buf, ptr %cel)
  %cni = add i64 %ci, 1
  br label %ch_loop

close_tag:
  call void @json_buf_push_ch(ptr %buf, i8 60) ; '<'
  call void @json_buf_push_ch(ptr %buf, i8 47) ; '/'
  call void @svg_write_val_text(ptr %buf, ptr %v_name)
  call void @json_buf_push_ch(ptr %buf, i8 62) ; '>'
  br label %ret_blk

ret_blk:
  ret void
}

define internal ptr @eval_svg_to_string(ptr %arena, ptr %elem) {
entry:
  %buf = alloca %Buf, align 8
  call i32 @buf_init(ptr %buf, i64 128)
  call void @svg_write_elem(ptr %buf, ptr %elem)
  %p_d = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_l = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %d = load ptr, ptr %p_d, align 8
  %l = load i64, ptr %p_l, align 8
  %sym = call i32 @intern_str(ptr %d, i64 %l)
  call void @buf_free(ptr %buf)
  %rv = call ptr @val_make_str(ptr %arena, i32 %sym)
  ret ptr %rv
}

define internal ptr @eval_dyadic_reduce(ptr %arena, i64 %num0, i64 %den0) {
entry:
  %is_z = icmp eq i64 %num0, 0
  br i1 %is_z, label %make_rec, label %red_loop

red_loop:
  %n = phi i64 [ %num0, %entry ], [ %nn, %red_step ]
  %d = phi i64 [ %den0, %entry ], [ %nd, %red_step ]
  %even = and i64 %n, 1
  %is_ev = icmp eq i64 %even, 0
  %d_gt1 = icmp sgt i64 %d, 1
  %cont = and i1 %is_ev, %d_gt1
  br i1 %cont, label %red_step, label %make_rec

red_step:
  %nn = ashr i64 %n, 1
  %nd = ashr i64 %d, 1
  br label %red_loop

make_rec:
  %fn = phi i64 [ 0, %entry ], [ %n, %red_loop ]
  %fd = phi i64 [ 1, %entry ], [ %d, %red_loop ]
  %kvs = alloca [2 x %KVEntry], align 8
  %sn = load i32, ptr @g_sym_f_num, align 4
  %sd = load i32, ptr @g_sym_f_den, align 4
  %kn = call ptr @val_make_str(ptr %arena, i32 %sn)
  %kd = call ptr @val_make_str(ptr %arena, i32 %sd)
  %vn = call ptr @val_make_int(ptr %arena, i64 %fn)
  %vd = call ptr @val_make_int(ptr %arena, i64 %fd)
  %e0 = getelementptr inbounds [2 x %KVEntry], ptr %kvs, i64 0, i64 0
  store ptr %kn, ptr %e0, align 8
  %e0v = getelementptr inbounds %KVEntry, ptr %e0, i32 0, i32 1
  store ptr %vn, ptr %e0v, align 8
  %e1 = getelementptr inbounds [2 x %KVEntry], ptr %kvs, i64 0, i64 1
  store ptr %kd, ptr %e1, align 8
  %e1v = getelementptr inbounds %KVEntry, ptr %e1, i32 0, i32 1
  store ptr %vd, ptr %e1v, align 8
  %rv = call ptr @val_make_record(ptr %arena, ptr %kvs, i64 2)
  ret ptr %rv
}

define internal ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %sym_id, ptr %args, i64 %argc, i32 %line, ptr %out_handled, i32 %hint_id) {
entry:
  store i32 0, ptr %out_handled, align 4
  %has_hint = icmp sgt i32 %hint_id, 0
  br i1 %has_hint, label %fast_sw, label %resolve_id

resolve_id:
  %rid = call i32 @eval_builtin_id(i32 %sym_id)
  br label %fast_sw

fast_sw:
  %bid = phi i32 [ %hint_id, %entry ], [ %rid, %resolve_id ]
  switch i32 %bid, label %not_builtin [
    i32 1,  label %bi_len
    i32 2,  label %bi_head
    i32 3,  label %bi_tail
    i32 4,  label %bi_append
    i32 5,  label %bi_subseq
    i32 6,  label %bi_selectseq
    i32 7,  label %bi_card
    i32 8,  label %bi_isfin
    i32 9,  label %bi_assert
    i32 10, label %bi_print
    i32 11, label %bi_printt
    i32 12, label %bi_tostring
    i32 13, label %bi_perms
    i32 14, label %bi_sortseq
    i32 15, label %bi_tlcget
    i32 16, label %bi_tlcset
    i32 17, label %bi_rand
    i32 18, label %bi_tlceval
    i32 19, label %bi_isabag
    i32 20, label %bi_bagtoset
    i32 21, label %bi_settobag
    i32 22, label %bi_bagin
    i32 23, label %bi_copiesin
    i32 24, label %bi_bagcard
    i32 25, label %bi_sqsub
    i32 26, label %bi_front
    i32 27, label %bi_last
    i32 28, label %bi_reverse
    i32 29, label %bi_toset
    i32 30, label %bi_sum
    i32 31, label %bi_ksubsets
    i32 32, label %bi_range
    i32 33, label %bi_rand_sub
    i32 34, label %bi_rand_set_subs
    i32 35, label %bi_bag_add
    i32 36, label %bi_bag_rem
    i32 37, label %bi_append
    i32 38, label %bi_cons
    i32 39, label %bi_foldset
    i32 40, label %bi_max
    i32 41, label %bi_min
    i32 42, label %bi_restrict
    i32 43, label %bi_inverse
    i32 44, label %bi_is_digraph
    i32 45, label %bi_succs
    i32 46, label %bi_is_refl
    i32 47, label %bi_is_sym
    i32 48, label %bi_is_trans
    i32 49, label %bi_band
    i32 50, label %bi_band
    i32 51, label %bi_bor
    i32 52, label %bi_bor
    i32 53, label %bi_bxor
    i32 54, label %bi_bxor
    i32 55, label %bi_shl
    i32 56, label %bi_shr
    i32 57, label %bi_jser
    i32 58, label %bi_jdeser
    i32 59, label %bi_ndjdeser
    i32 60, label %bi_csvread
    i32 61, label %bi_tlcdefer
    i32 62, label %bi_asserterr
    i32 63, label %bi_picksucc
    i32 64, label %bi_bag_plus
    i32 65, label %bi_bag_minus
    i32 66, label %bi_svg_elem
    i32 67, label %bi_svg_tostr
    i32 68, label %bi_svg_rect
    i32 69, label %bi_svg_circle
    i32 70, label %bi_svg_line
    i32 71, label %bi_svg_text
    i32 72, label %bi_svg_group
    i32 73, label %bi_mean
    i32 74, label %bi_variance
    i32 75, label %bi_vc_hb
    i32 76, label %bi_vc_upd
    i32 77, label %bi_dy_add
    i32 78, label %bi_dy_half
    i32 79, label %bi_dy_is
    i32 80, label %bi_foldfn
    i32 81, label %bi_foldfn_set
    i32 82, label %bi_reduceset
    i32 83, label %bi_removeat
    i32 84, label %bi_lcp
    i32 85, label %bi_csv_write
    i32 86, label %bi_csv_records
    i32 87, label %bi_io_exec
    i32 88, label %bi_io_exec
    i32 89, label %bi_bseq
    i32 90, label %bi_distseqs
    i32 91, label %bi_atoi
    i32 92, label %bi_isprefix
    i32 93, label %bi_isstrictprefix
    i32 94, label %bi_isinj
    i32 95, label %bi_antifn
    i32 96, label %bi_issc
    i32 97, label %bi_transpose
    i32 98, label %bi_istree
    i32 99, label %bi_funasseq
    i32 100, label %bi_gen
    i32 101, label %bi_causal_order
    i32 102, label %bi_apa_id
    i32 105, label %bi_apa_guess
    i32 107, label %bi_apa_foldseq
    i32 108, label %bi_apa_mkseq
    i32 109, label %bi_apa_setasfun
    i32 110, label %bi_quantify
    i32 111, label %bi_seq_set
  ]

  ; --- Sequences: Len(s) ---
bi_len:
  store i32 1, ptr %out_handled, align 4
  %a0_len = load ptr, ptr %args, align 8
  %v0_len = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_len)
  %e_len = icmp eq ptr %v0_len, null
  br i1 %e_len, label %ret_null, label %bi_len_ok

bi_len_ok:
  %v0_len_f = call ptr @eval_force_val(ptr %arena, ptr %v0_len, i32 %line)
  %v0_len_fn = icmp eq ptr %v0_len_f, null
  br i1 %v0_len_fn, label %ret_null, label %bi_len_fok

bi_len_fok:
  %len_tag = load i32, ptr %v0_len_f, align 4
  %len_is_seq = icmp eq i32 %len_tag, 5
  br i1 %len_is_seq, label %bi_len_seq, label %bi_len_chk_str

bi_len_seq:
  %p_l = getelementptr inbounds %Val, ptr %v0_len_f, i32 0, i32 3
  %lv = load i64, ptr %p_l, align 8
  %r_len = call ptr @val_make_int(ptr %arena, i64 %lv)
  ret ptr %r_len

bi_len_chk_str:
  %len_is_str = icmp eq i32 %len_tag, 2
  br i1 %len_is_str, label %bi_len_str, label %bi_len_chk_fn

bi_len_chk_fn:
  %len_sq = call ptr @val_as_seq(ptr %arena, ptr %v0_len_f)
  %len_sq_ok = icmp ne ptr %len_sq, null
  br i1 %len_sq_ok, label %bi_len_fn_ok, label %bi_len_type_err

bi_len_fn_ok:
  %p_lfn = getelementptr inbounds %Val, ptr %len_sq, i32 0, i32 3
  %lfnv = load i64, ptr %p_lfn, align 8
  %r_len_fn = call ptr @val_make_int(ptr %arena, i64 %lfnv)
  ret ptr %r_len_fn

bi_len_str:
  %p_lsym = getelementptr inbounds %Val, ptr %v0_len, i32 0, i32 3
  %lsym64 = load i64, ptr %p_lsym, align 8
  %lsym32 = trunc i64 %lsym64 to i32
  %str_len_p = alloca i64, align 8
  call ptr @intern_get_str(i32 %lsym32, ptr %str_len_p)
  %str_len = load i64, ptr %str_len_p, align 8
  %r_slen = call ptr @val_make_int(ptr %arena, i64 %str_len)
  ret ptr %r_slen

bi_len_type_err:
  %len_terr = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %len_terr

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
  %h_tag = load i32, ptr %v0_h, align 4
  %h_is_str = icmp eq i32 %h_tag, 2
  br i1 %h_is_str, label %bi_head_str, label %bi_head_chk_seq

bi_head_str:
  %h_sp = getelementptr inbounds %Val, ptr %v0_h, i32 0, i32 3
  %h_sym64 = load i64, ptr %h_sp, align 8
  %h_sym32 = trunc i64 %h_sym64 to i32
  %h_slen_p = alloca i64, align 8
  store i64 0, ptr %h_slen_p, align 8
  %h_sptr = call ptr @intern_get_str(i32 %h_sym32, ptr %h_slen_p)
  %h_slen = load i64, ptr %h_slen_p, align 8
  %h_semp = icmp sle i64 %h_slen, 0
  br i1 %h_semp, label %err_emptyseq, label %bi_head_str_ok

bi_head_str_ok:
  %h_csym = call i32 @intern_str(ptr %h_sptr, i64 1)
  %h_cval = call ptr @val_make_str(ptr %arena, i32 %h_csym)
  ret ptr %h_cval

bi_head_chk_seq:
  %h_is_seq = icmp eq i32 %h_tag, 5
  %h_is_fn = icmp eq i32 %h_tag, 7
  %h_is_seqlike = or i1 %h_is_seq, %h_is_fn
  br i1 %h_is_seqlike, label %bi_head_len, label %seq_type_error

bi_head_len:
  %p_hl = getelementptr inbounds %Val, ptr %v0_h, i32 0, i32 3
  %hl = load i64, ptr %p_hl, align 8
  %h_empty = icmp sle i64 %hl, 0
  br i1 %h_empty, label %err_emptyseq, label %bi_head_ok

bi_head_ok:
  %head_key = call ptr @val_make_int(ptr %arena, i64 1)
  %h0 = call ptr @val_func_apply(ptr %v0_h, ptr %head_key)
  %head_missing = icmp eq ptr %h0, null
  br i1 %head_missing, label %seq_type_error, label %head_return
head_return:
  ret ptr %h0
seq_type_error:
  %seq_err = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %seq_err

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
  %t_tag = load i32, ptr %v0_t, align 4
  %t_is_str = icmp eq i32 %t_tag, 2
  br i1 %t_is_str, label %bi_tail_str, label %bi_tail_chk_seq

bi_tail_str:
  %t_sp = getelementptr inbounds %Val, ptr %v0_t, i32 0, i32 3
  %t_sym64 = load i64, ptr %t_sp, align 8
  %t_sym32 = trunc i64 %t_sym64 to i32
  %t_slen_p = alloca i64, align 8
  store i64 0, ptr %t_slen_p, align 8
  %t_sptr = call ptr @intern_get_str(i32 %t_sym32, ptr %t_slen_p)
  %t_slen = load i64, ptr %t_slen_p, align 8
  %t_semp = icmp sle i64 %t_slen, 0
  br i1 %t_semp, label %err_emptyseq, label %bi_tail_str_ok

bi_tail_str_ok:
  %t_subptr = getelementptr inbounds i8, ptr %t_sptr, i64 1
  %t_sublen = sub i64 %t_slen, 1
  %t_csym = call i32 @intern_str(ptr %t_subptr, i64 %t_sublen)
  %t_cval = call ptr @val_make_str(ptr %arena, i32 %t_csym)
  ret ptr %t_cval

bi_tail_chk_seq:
  %t_is_seq = icmp eq i32 %t_tag, 5
  %t_is_fn = icmp eq i32 %t_tag, 7
  %t_is_seqlike = or i1 %t_is_seq, %t_is_fn
  br i1 %t_is_seqlike, label %bi_tail_len, label %seq_type_error

bi_tail_len:
  %p_tl = getelementptr inbounds %Val, ptr %v0_t, i32 0, i32 3
  %tl = load i64, ptr %p_tl, align 8
  %t_empty = icmp sle i64 %tl, 0
  br i1 %t_empty, label %err_emptyseq, label %bi_tail_ok

bi_tail_ok:
  br i1 %t_is_seq, label %bi_tail_fast, label %bi_tail_norm_slow

bi_tail_fast:
  %p_tfd = getelementptr inbounds %Val, ptr %v0_t, i32 0, i32 5
  %tfd = load ptr, ptr %p_tfd, align 8
  %tf_next = getelementptr inbounds ptr, ptr %tfd, i64 1
  %tf_nl = sub i64 %tl, 1
  %r_tf = call ptr @val_make_seq(ptr %arena, ptr %tf_next, i64 %tf_nl)
  ret ptr %r_tf

bi_tail_norm_slow:
  %tail_empty = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %tail_seq = call ptr @eval_seq_concat(ptr %arena, ptr %tail_empty, ptr %v0_t, i32 %line)
  %tail_invalid = icmp eq ptr %tail_seq, null
  br i1 %tail_invalid, label %ret_null, label %bi_tail_normalized
bi_tail_normalized:
  %p_td = getelementptr inbounds %Val, ptr %tail_seq, i32 0, i32 5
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
  %v0_ap_sq = call ptr @val_as_seq(ptr %arena, ptr %v0_ap)
  %ap_is_seq = icmp ne ptr %v0_ap_sq, null
  br i1 %ap_is_seq, label %bi_app_seq, label %bi_app_type_err

bi_app_type_err:
  %ap_terr = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %ap_terr

bi_app_seq:
  %p_apl = getelementptr inbounds %Val, ptr %v0_ap_sq, i32 0, i32 3
  %apl = load i64, ptr %p_apl, align 8
  %p_apd = getelementptr inbounds %Val, ptr %v0_ap_sq, i32 0, i32 5
  %apd = load ptr, ptr %p_apd, align 8
  %n_apl = add i64 %apl, 1
  %ap_bytes = shl i64 %n_apl, 3
  %ap_arr = call ptr @arena_alloc(ptr %arena, i64 %ap_bytes)
  %ap_oom = icmp eq ptr %ap_arr, null
  br i1 %ap_oom, label %ret_null, label %bi_app_has_chk

bi_app_has_chk:
  %ap_has0 = icmp sgt i64 %apl, 0
  %ap_has1 = icmp ne ptr %apd, null
  %ap_has = and i1 %ap_has0, %ap_has1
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
  %ss_stag = load i32, ptr %vs_ss, align 4
  %ss_is_str = icmp eq i32 %ss_stag, 2
  br i1 %ss_is_str, label %bi_ss_str, label %bi_ss_seq_do

bi_ss_str:
  %ss_sm_tag = load i32, ptr %vm_ss, align 4
  %ss_sn_tag = load i32, ptr %vn_ss, align 4
  %ss_sm_ok = icmp eq i32 %ss_sm_tag, 1
  %ss_sn_ok = icmp eq i32 %ss_sn_tag, 1
  %ss_smn_ok = and i1 %ss_sm_ok, %ss_sn_ok
  br i1 %ss_smn_ok, label %bi_ss_str_vals, label %seq_type_error

bi_ss_str_vals:
  %p_sm_s = getelementptr inbounds %Val, ptr %vm_ss, i32 0, i32 3
  %sm_s = load i64, ptr %p_sm_s, align 8
  %p_sn_s = getelementptr inbounds %Val, ptr %vn_ss, i32 0, i32 3
  %sn_s = load i64, ptr %p_sn_s, align 8
  %ss_str_emp = icmp sgt i64 %sm_s, %sn_s
  br i1 %ss_str_emp, label %bi_ss_str_empty, label %bi_ss_str_slice

bi_ss_str_empty:
  %ss_esym = call i32 @intern_str(ptr @.str_err_emptyseq, i64 0)
  %ss_eval = call ptr @val_make_str(ptr %arena, i32 %ss_esym)
  ret ptr %ss_eval

bi_ss_str_slice:
  %ss_str_p = getelementptr inbounds %Val, ptr %vs_ss, i32 0, i32 3
  %ss_sym64 = load i64, ptr %ss_str_p, align 8
  %ss_sym32 = trunc i64 %ss_sym64 to i32
  %ss_slen_p = alloca i64, align 8
  store i64 0, ptr %ss_slen_p, align 8
  %ss_sptr = call ptr @intern_get_str(i32 %ss_sym32, ptr %ss_slen_p)
  %ss_slen = load i64, ptr %ss_slen_p, align 8
  %ss_sm_bad = icmp slt i64 %sm_s, 1
  %ss_sn_bad = icmp sgt i64 %sn_s, %ss_slen
  %ss_str_oob = or i1 %ss_sm_bad, %ss_sn_bad
  br i1 %ss_str_oob, label %bi_ss_oob, label %bi_ss_str_ok

bi_ss_str_ok:
  %sm_s0 = sub i64 %sm_s, 1
  %sn_s1 = add i64 %sn_s, 1
  %ss_sublen = sub i64 %sn_s1, %sm_s
  %ss_subptr = getelementptr inbounds i8, ptr %ss_sptr, i64 %sm_s0
  %ss_csym = call i32 @intern_str(ptr %ss_subptr, i64 %ss_sublen)
  %ss_cval = call ptr @val_make_str(ptr %arena, i32 %ss_csym)
  ret ptr %ss_cval

bi_ss_seq_do:
  %vs_ss_sq = call ptr @val_as_seq(ptr %arena, ptr %vs_ss)
  %ss_mtag = load i32, ptr %vm_ss, align 4
  %ss_ntag = load i32, ptr %vn_ss, align 4
  %ss_s_ok = icmp ne ptr %vs_ss_sq, null
  %ss_m_ok = icmp eq i32 %ss_mtag, 1
  %ss_n_ok = icmp eq i32 %ss_ntag, 1
  %ss_sm = and i1 %ss_s_ok, %ss_m_ok
  %ss_all = and i1 %ss_sm, %ss_n_ok
  br i1 %ss_all, label %bi_ss_vals, label %seq_type_error

bi_ss_vals:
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
  %p_sslen = getelementptr inbounds %Val, ptr %vs_ss_sq, i32 0, i32 3
  %ss_orig_len = load i64, ptr %p_sslen, align 8
  %m_bad = icmp slt i64 %m, 1
  %n_bad = icmp sgt i64 %n, %ss_orig_len
  %ss_oob = or i1 %m_bad, %n_bad
  br i1 %ss_oob, label %bi_ss_oob, label %bi_ss_slice_ok

bi_ss_oob:
  %e_ss_oob = call ptr @eval_err(ptr @.str_err_domain, i32 %line)
  ret ptr %e_ss_oob

bi_ss_slice_ok:
  %p_ssd = getelementptr inbounds %Val, ptr %vs_ss_sq, i32 0, i32 5
  %ssd = load ptr, ptr %p_ssd, align 8
  %m0 = sub i64 %m, 1
  %slen = add i64 %n, 1
  %slen2 = sub i64 %slen, %m
  %ss_start = getelementptr inbounds ptr, ptr %ssd, i64 %m0
  %r_ss = call ptr @val_make_seq(ptr %arena, ptr %ss_start, i64 %slen2)
  ret ptr %r_ss

  ; --- Sequences: SelectSeq(s, Test) ---
chk_selectseq:
  %s_seq_bi = load i32, ptr @g_sym_Seq, align 4
  %is_seq_bi = icmp eq i32 %sym_id, %s_seq_bi
  br i1 %is_seq_bi, label %bi_seq_set, label %chk_selectseq_real

bi_seq_set:
  store i32 1, ptr %out_handled, align 4
  %a0_sqb = load ptr, ptr %args, align 8
  %v0_sqb = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sqb)
  %sqb_null = icmp eq ptr %v0_sqb, null
  br i1 %sqb_null, label %ret_null, label %bi_seq_set_chk

bi_seq_set_chk:
  %sqb_card = call i64 @val_set_card(ptr %v0_sqb)
  %sqb_ist = icmp eq i64 %sqb_card, -1
  br i1 %sqb_ist, label %seq_type_error, label %bi_seq_set_empty

bi_seq_set_empty:
  %sqb_z = icmp eq i64 %sqb_card, 0
  br i1 %sqb_z, label %bi_seq_set_e, label %bi_seq_set_lazy

bi_seq_set_e:
  %sqb_es = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %sqb_earr = call ptr @arena_alloc(ptr %arena, i64 8)
  store ptr %sqb_es, ptr %sqb_earr, align 8
  %sqb_eset = call ptr @val_make_set(ptr %arena, ptr %sqb_earr, i64 1)
  ret ptr %sqb_eset

bi_seq_set_lazy:
  %sqb_ls = call ptr @val_make_lazy_set(ptr %arena, i32 10, ptr %v0_sqb, ptr null, ptr null, ptr null, i64 0)
  ret ptr %sqb_ls

chk_selectseq_real:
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
  %vs_sl_sq = call ptr @val_as_seq(ptr %arena, ptr %vs_sl)
  %sl_is_seq = icmp ne ptr %vs_sl_sq, null
  br i1 %sl_is_seq, label %bi_sl_seq_go, label %seq_type_error

bi_sl_seq_go:
  %sl_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %sl_vec, i8 0, i64 24)
  %p_sll = getelementptr inbounds %Val, ptr %vs_sl_sq, i32 0, i32 3
  %sll = load i64, ptr %p_sll, align 8
  %p_sld = getelementptr inbounds %Val, ptr %vs_sl_sq, i32 0, i32 5
  %sld = load ptr, ptr %p_sld, align 8
  br label %bi_sl_loop

bi_sl_loop:
  %sli = phi i64 [ 0, %bi_sl_seq_go ], [ %slni, %bi_sl_next ]
  %sldone = icmp sge i64 %sli, %sll
  br i1 %sldone, label %bi_sl_done, label %bi_sl_body

bi_sl_body:
  %sl_slot = getelementptr inbounds ptr, ptr %sld, i64 %sli
  %sl_el = load ptr, ptr %sl_slot, align 8
  %sl_res = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %a1_sl, ptr %sl_el, ptr null, i64 1, i32 %line)
  %sl_err = icmp eq ptr %sl_res, null
  br i1 %sl_err, label %ret_null, label %bi_sl_chk

bi_sl_chk:
  %sl_rtag = load i32, ptr %sl_res, align 4
  %sl_is_b = icmp eq i32 %sl_rtag, 0
  br i1 %sl_is_b, label %bi_sl_chk_b, label %seq_type_error

bi_sl_chk_b:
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
  ; Check fused Cardinality({y \in Base : P(y)}) (or 0-arg resolved op returning AST_SET_FILTER)
  %c_fnode = call ptr @eval_unwrap_filter_ast(ptr %env, ptr %a0_c)
  %c_is_flt = icmp ne ptr %c_fnode, null
  br i1 %c_is_flt, label %bi_card_fused, label %bi_card_norm

bi_card_fused:
  %p_cfb = getelementptr inbounds %AstNode, ptr %c_fnode, i32 0, i32 5
  %cfb = load ptr, ptr %p_cfb, align 8
  %p_cfp = getelementptr inbounds %AstNode, ptr %c_fnode, i32 0, i32 6
  %cfp = load ptr, ptr %p_cfp, align 8
  %p_cfdom = getelementptr inbounds %AstNode, ptr %cfb, i32 0, i32 5
  %cfdom = load ptr, ptr %p_cfdom, align 8
  %cf_base = call ptr @eval_expr(ptr %arena, ptr %env, ptr %cfdom)
  %cfb_err = icmp eq ptr %cf_base, null
  br i1 %cfb_err, label %ret_null, label %bi_cf_loop_init

bi_cf_loop_init:
  %cf_lp = alloca i64, align 8
  %cf_arr = call ptr @val_set_to_array(ptr %arena, ptr %cf_base, ptr %cf_lp)
  %cf_len = load i64, ptr %cf_lp, align 8
  %cf_inf = icmp slt i64 %cf_len, 0
  br i1 %cf_inf, label %bi_cf_inf_err, label %bi_cf_loop_go

bi_cf_inf_err:
  %cf_ierr = call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret ptr %cf_ierr

bi_cf_loop_go:
  %p_cfsym = getelementptr inbounds %AstNode, ptr %cfb, i32 0, i32 1
  %cfsym = load i32, ptr %p_cfsym, align 4
  %cf_env = alloca %Env, align 8
  %cf_old = call ptr @loc_swap(i32 %cfsym, ptr null)
  br label %bi_cf_loop

bi_cf_loop:
  %cfi = phi i64 [ 0, %bi_cf_loop_go ], [ %cfni, %bi_cf_next ]
  %cfcnt = phi i64 [ 0, %bi_cf_loop_go ], [ %ncfcnt, %bi_cf_next ]
  %cfdone = icmp sge i64 %cfi, %cf_len
  br i1 %cfdone, label %bi_cf_done, label %bi_cf_body

bi_cf_body:
  %cfslot = getelementptr inbounds ptr, ptr %cf_arr, i64 %cfi
  %cfel = load ptr, ptr %cfslot, align 8
  call void @env_push(ptr %cf_env, ptr %env, i32 %cfsym, ptr %cfel, i32 0)
  call void @loc_restore(i32 %cfsym, ptr %cfel)
  %cfok = call i32 @eval_bool(ptr %arena, ptr %cf_env, ptr %cfp)
  %cferr = icmp slt i32 %cfok, 0
  br i1 %cferr, label %bi_cf_err, label %bi_cf_next

bi_cf_err:
  call void @loc_restore(i32 %cfsym, ptr %cf_old)
  ret ptr null

bi_cf_next:
  %cf_inc = icmp ne i32 %cfok, 0
  %cf_d = zext i1 %cf_inc to i64
  %ncfcnt = add i64 %cfcnt, %cf_d
  %cfni = add i64 %cfi, 1
  br label %bi_cf_loop

bi_cf_done:
  call void @loc_restore(i32 %cfsym, ptr %cf_old)
  %r_cf = call ptr @val_make_int(ptr %arena, i64 %cfcnt)
  ret ptr %r_cf

bi_card_norm:
  %v0_c = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_c)
  %e_c = icmp eq ptr %v0_c, null
  br i1 %e_c, label %ret_null, label %bi_card_ok

bi_card_ok:
  %c_hlf = call i32 @eval_val_has_lazy_func(ptr %v0_c)
  %c_has_lf = icmp ne i32 %c_hlf, 0
  br i1 %c_has_lf, label %bi_card_force, label %bi_card_cnt

bi_card_force:
  %v0_cf = call ptr @eval_force_val(ptr %arena, ptr %v0_c, i32 %line)
  %v0_cfn = icmp eq ptr %v0_cf, null
  br i1 %v0_cfn, label %ret_null, label %bi_card_cnt

bi_card_cnt:
  %v0_use = phi ptr [ %v0_c, %bi_card_ok ], [ %v0_cf, %bi_card_force ]
  %cn = call i64 @val_set_card(ptr %v0_use)
  %card_inf = icmp eq i64 %cn, -2
  br i1 %card_inf, label %bi_card_inf_error, label %bi_card_chk_type

bi_card_inf_error:
  %card_ierr = call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret ptr %card_ierr

bi_card_chk_type:
  %card_invalid = icmp slt i64 %cn, 0
  br i1 %card_invalid, label %bi_card_type_error, label %bi_card_return
bi_card_type_error:
  %card_err = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %card_err
bi_card_return:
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
  %isf_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %isf_env, ptr %env, i64 48)
  %p_isf_fl = getelementptr inbounds %Env, ptr %isf_env, i32 0, i32 6
  %isf_fl0 = load i32, ptr %p_isf_fl, align 4
  %isf_fl1 = or i32 %isf_fl0, 512
  store i32 %isf_fl1, ptr %p_isf_fl, align 4
  %v0_f = call ptr @eval_expr(ptr %arena, ptr %isf_env, ptr %a0_f)
  %e_f = icmp eq ptr %v0_f, null
  br i1 %e_f, label %ret_null, label %bi_isfin_ok

bi_isfin_ok:
  %isf_card = call i64 @val_set_card(ptr %v0_f)
  %isf_nset = icmp eq i64 %isf_card, -1
  br i1 %isf_nset, label %bi_card_type_error, label %bi_isfin_ret
bi_isfin_ret:
  %isf_fin = icmp sge i64 %isf_card, 0
  %isf_b = zext i1 %isf_fin to i64
  %r_isf = call ptr @val_make_bool(ptr %arena, i64 %isf_b)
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
  %pm_bad = icmp slt i64 %pm_n, 0
  br i1 %pm_bad, label %bi_pm_err, label %bi_pm_chk_lim
bi_pm_err:
  %pm_ist = icmp eq i64 %pm_n, -1
  br i1 %pm_ist, label %bi_type_err, label %bi_inf_err
bi_pm_chk_lim:
  %pm_lim = call i64 @main_get_max_set_size()
  %pm_lok = icmp sgt i64 %pm_lim, 0
  %pm_gt1 = icmp sgt i64 %pm_n, 1
  %pm_dochk = and i1 %pm_lok, %pm_gt1
  br i1 %pm_dochk, label %pm_chk_loop, label %pm_go

pm_chk_loop:
  %pm_ci = phi i64 [ 2, %bi_pm_chk_lim ], [ %pm_cni, %pm_chk_step ]
  %pm_prod = phi i64 [ 1, %bi_pm_chk_lim ], [ %pm_nprod, %pm_chk_step ]
  %pm_cdone = icmp sgt i64 %pm_ci, %pm_n
  br i1 %pm_cdone, label %pm_go, label %pm_chk_body

pm_chk_body:
  %pm_q = sdiv i64 %pm_lim, %pm_ci
  %pm_ov = icmp sgt i64 %pm_prod, %pm_q
  br i1 %pm_ov, label %pm_fail, label %pm_chk_step

pm_chk_step:
  %pm_nprod = mul i64 %pm_prod, %pm_ci
  %pm_cni = add i64 %pm_ci, 1
  br label %pm_chk_loop

pm_fail:
  call ptr @eval_err(ptr @.str_err_maxset, i32 0)
  ret ptr null

pm_go:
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
  %vs_sq_n = call ptr @val_as_seq(ptr %arena, ptr %vs_sq)
  %sq_ok = icmp ne ptr %vs_sq_n, null
  br i1 %sq_ok, label %bi_sq_len, label %bi_type_err

bi_sq_len:
  %p_sql = getelementptr inbounds %Val, ptr %vs_sq_n, i32 0, i32 3
  %sql = load i64, ptr %p_sql, align 8
  %sq_le1 = icmp sle i64 %sql, 1
  br i1 %sq_le1, label %bi_sq_ret_orig, label %bi_sq_copy

bi_sq_ret_orig:
  ret ptr %vs_sq_n

bi_sq_copy:
  %p_sqd = getelementptr inbounds %Val, ptr %vs_sq_n, i32 0, i32 5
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
  br i1 %tg_int, label %bi_tg_idx, label %bi_tg_chk_str

bi_tg_chk_str:
  %tg_str = icmp eq i32 %tg_tag, 2
  br i1 %tg_str, label %bi_tg_str, label %bi_tg_zero

bi_tg_str:
  %p_tgs = getelementptr inbounds %Val, ptr %v0_tg, i32 0, i32 3
  %tgs64 = load i64, ptr %p_tgs, align 8
  %tgs = trunc i64 %tgs64 to i32
  %slv = load i32, ptr @g_sym_level, align 4
  %is_lv = icmp eq i32 %tgs, %slv
  br i1 %is_lv, label %tg_st0, label %tg_chk1

tg_st0:
  %st0 = call i64 @checker_get_stat(i32 0)
  %rv_st0 = call ptr @val_make_int(ptr %arena, i64 %st0)
  ret ptr %rv_st0

tg_chk1:
  %sdi = load i32, ptr @g_sym_distinct, align 4
  %is_di = icmp eq i32 %tgs, %sdi
  br i1 %is_di, label %tg_st1, label %tg_chk2

tg_st1:
  %st1 = call i64 @checker_get_stat(i32 1)
  %rv_st1 = call ptr @val_make_int(ptr %arena, i64 %st1)
  ret ptr %rv_st1

tg_chk2:
  %sge = load i32, ptr @g_sym_generated, align 4
  %is_ge = icmp eq i32 %tgs, %sge
  br i1 %is_ge, label %tg_st2, label %tg_chk3

tg_st2:
  %st2 = call i64 @checker_get_stat(i32 2)
  %rv_st2 = call ptr @val_make_int(ptr %arena, i64 %st2)
  ret ptr %rv_st2

tg_chk3:
  %sdm = load i32, ptr @g_sym_diameter, align 4
  %is_dm = icmp eq i32 %tgs, %sdm
  br i1 %is_dm, label %tg_st3, label %tg_chk4

tg_st3:
  %st3 = call i64 @checker_get_stat(i32 3)
  %rv_st3 = call ptr @val_make_int(ptr %arena, i64 %st3)
  ret ptr %rv_st3

tg_chk4:
  %sst = load i32, ptr @g_sym_stats, align 4
  %is_st = icmp eq i32 %tgs, %sst
  br i1 %is_st, label %tg_stats, label %tg_chk5

tg_chk5:
  %scfg = load i32, ptr @g_sym_f_config, align 4
  %is_cfg = icmp eq i32 %tgs, %scfg
  br i1 %is_cfg, label %tg_config, label %tg_chk6

tg_config:
  %cfg_kvs = alloca [4 x %KVEntry], align 8
  %cfg_sm = load i32, ptr @g_sym_f_mode, align 4
  %cfg_mode = call i32 @checker_get_mode()
  %cfg_is_sim = icmp eq i32 %cfg_mode, 1
  %cfg_is_gen = icmp eq i32 %cfg_mode, 2
  %cfg_sbfs = load i32, ptr @g_sym_f_bfs, align 4
  %cfg_ssim = load i32, ptr @g_sym_f_simulate, align 4
  %cfg_sgen = load i32, ptr @g_sym_f_generate, align 4
  %cfg_sb0 = select i1 %cfg_is_sim, i32 %cfg_ssim, i32 %cfg_sbfs
  %cfg_sb = select i1 %cfg_is_gen, i32 %cfg_sgen, i32 %cfg_sb0
  %cfg_si = load i32, ptr @g_sym_f_install, align 4
  %cfg_sr = load i32, ptr @g_sym_f_irontla, align 4
  %cfg_sd = load i32, ptr @g_sym_f_depth, align 4
  %cfg_sdl = load i32, ptr @g_sym_f_deadlock, align 4
  %cfg_k0 = call ptr @val_make_str(ptr %arena, i32 %cfg_sm)
  %cfg_v0 = call ptr @val_make_str(ptr %arena, i32 %cfg_sb)
  %cfg_k1 = call ptr @val_make_str(ptr %arena, i32 %cfg_si)
  %cfg_v1 = call ptr @val_make_str(ptr %arena, i32 %cfg_sr)
  %cfg_k2 = call ptr @val_make_str(ptr %arena, i32 %cfg_sd)
  %cfg_v2 = call ptr @val_make_int(ptr %arena, i64 -1)
  %cfg_k3 = call ptr @val_make_str(ptr %arena, i32 %cfg_sdl)
  %cfg_v3 = call ptr @val_make_bool(ptr %arena, i64 0)
  store ptr %cfg_k0, ptr %cfg_kvs, align 8
  %cfg_e0v = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 0, i32 1
  store ptr %cfg_v0, ptr %cfg_e0v, align 8
  %cfg_e1k = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 1, i32 0
  store ptr %cfg_k1, ptr %cfg_e1k, align 8
  %cfg_e1v = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 1, i32 1
  store ptr %cfg_v1, ptr %cfg_e1v, align 8
  %cfg_e2k = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 2, i32 0
  store ptr %cfg_k2, ptr %cfg_e2k, align 8
  %cfg_e2v = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 2, i32 1
  store ptr %cfg_v2, ptr %cfg_e2v, align 8
  %cfg_e3k = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 3, i32 0
  store ptr %cfg_k3, ptr %cfg_e3k, align 8
  %cfg_e3v = getelementptr inbounds %KVEntry, ptr %cfg_kvs, i64 3, i32 1
  store ptr %cfg_v3, ptr %cfg_e3v, align 8
  %rv_tgcfg = call ptr @val_make_record(ptr %arena, ptr %cfg_kvs, i64 4)
  ret ptr %rv_tgcfg

tg_chk6:
  %scdp = load i32, ptr @g_sym_cdot_prop, align 4
  %is_cdp = icmp eq i32 %tgs, %scdp
  br i1 %is_cdp, label %tg_cdot, label %tg_chk7

tg_chk7:
  %srev = load i32, ptr @g_sym_f_revision, align 4
  %is_rev = icmp eq i32 %tgs, %srev
  br i1 %is_rev, label %tg_revision, label %bi_tg_zero

tg_revision:
  %rev_kvs = alloca [1 x %KVEntry], align 8
  %rev_st = load i32, ptr @g_sym_f_timestamp, align 4
  %rev_k0 = call ptr @val_make_str(ptr %arena, i32 %rev_st)
  %rev_v0 = call ptr @val_make_int(ptr %arena, i64 1700000000)
  store ptr %rev_k0, ptr %rev_kvs, align 8
  %rev_e0v = getelementptr inbounds %KVEntry, ptr %rev_kvs, i64 0, i32 1
  store ptr %rev_v0, ptr %rev_e0v, align 8
  %rv_tgrev = call ptr @val_make_record(ptr %arena, ptr %rev_kvs, i64 1)
  ret ptr %rv_tgrev

tg_cdot:
  %s_tlc = load i32, ptr @g_sym_true_lc, align 4
  %rv_tgcd = call ptr @val_make_str(ptr %arena, i32 %s_tlc)
  ret ptr %rv_tgcd

tg_stats:
  %st_kvs = alloca [5 x %KVEntry], align 8
  %k_dm = call ptr @val_make_str(ptr %arena, i32 %sdm)
  %v_dm0 = call i64 @checker_get_stat(i32 3)
  %v_dm = call ptr @val_make_int(ptr %arena, i64 %v_dm0)
  %k_di = call ptr @val_make_str(ptr %arena, i32 %sdi)
  %v_di0 = call i64 @checker_get_stat(i32 1)
  %v_di = call ptr @val_make_int(ptr %arena, i64 %v_di0)
  %s_qu = load i32, ptr @g_sym_queue, align 4
  %k_qu = call ptr @val_make_str(ptr %arena, i32 %s_qu)
  %v_qu = call ptr @val_make_int(ptr %arena, i64 0)
  %k_ge = call ptr @val_make_str(ptr %arena, i32 %sge)
  %v_ge0 = call i64 @checker_get_stat(i32 2)
  %v_ge = call ptr @val_make_int(ptr %arena, i64 %v_ge0)
  %s_trc = load i32, ptr @g_sym_f_traces, align 4
  %k_trc = call ptr @val_make_str(ptr %arena, i32 %s_trc)
  %v_trc = call ptr @val_make_int(ptr %arena, i64 1)
  store ptr %k_dm, ptr %st_kvs, align 8
  %st_v0 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 0, i32 1
  store ptr %v_dm, ptr %st_v0, align 8
  %st_k1 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 1, i32 0
  store ptr %k_di, ptr %st_k1, align 8
  %st_v1 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 1, i32 1
  store ptr %v_di, ptr %st_v1, align 8
  %st_k2 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 2, i32 0
  store ptr %k_qu, ptr %st_k2, align 8
  %st_v2 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 2, i32 1
  store ptr %v_qu, ptr %st_v2, align 8
  %st_k3 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 3, i32 0
  store ptr %k_ge, ptr %st_k3, align 8
  %st_v3 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 3, i32 1
  store ptr %v_ge, ptr %st_v3, align 8
  %st_k4 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 4, i32 0
  store ptr %k_trc, ptr %st_k4, align 8
  %st_v4 = getelementptr inbounds %KVEntry, ptr %st_kvs, i64 4, i32 1
  store ptr %v_trc, ptr %st_v4, align 8
  %rv_stats = call ptr @val_make_record(ptr %arena, ptr %st_kvs, i64 5)
  ret ptr %rv_stats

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
  %re_bad = icmp slt i64 %re_len, 0
  br i1 %re_bad, label %bi_re_err, label %bi_re_chk_e
bi_re_err:
  %re_ist = icmp eq i64 %re_len, -1
  br i1 %re_ist, label %bi_type_err, label %bi_inf_err
bi_re_chk_e:
  %re_empty = icmp sle i64 %re_len, 0
  br i1 %re_empty, label %ret_null, label %bi_re_ok

bi_re_ok:
  ; xorshift64* PRNG seeded via @eval_set_seed
  %rng0 = load i64, ptr @g_rng_state, align 8
  %rng1 = lshr i64 %rng0, 12
  %rng2 = xor i64 %rng0, %rng1
  %rng3 = shl i64 %rng2, 25
  %rng4 = xor i64 %rng2, %rng3
  %rng5 = lshr i64 %rng4, 27
  %rng6 = xor i64 %rng4, %rng5
  store i64 %rng6, ptr @g_rng_state, align 8
  %rng7 = mul i64 %rng6, 2685821657736338717
  %re_idx = urem i64 %rng7, %re_len
  %re_slot = getelementptr inbounds ptr, ptr %re_arr, i64 %re_idx
  %re_0 = load ptr, ptr %re_slot, align 8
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
  %bts_err = icmp eq ptr %r_bts, null
  br i1 %bts_err, label %bi_type_err, label %bi_bts_ret
bi_bts_ret:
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
  %stb_bad = icmp slt i64 %stb_len, 0
  br i1 %stb_bad, label %bi_stb_err, label %bi_stb_go
bi_stb_err:
  %stb_ist = icmp eq i64 %stb_len, -1
  br i1 %stb_ist, label %bi_type_err, label %bi_inf_err
bi_stb_go:
  %stb_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %stb_kv, i8 0, i64 24)
  %one_v = call ptr @val_make_int(ptr %arena, i64 1)
  br label %bi_stb_loop

bi_stb_loop:
  %stbi = phi i64 [ 0, %bi_stb_go ], [ %stbni, %bi_stb_body ]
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
  %bin_tag = load i32, ptr %v1_bin, align 4
  %bin_lo = icmp sge i32 %bin_tag, 5
  %bin_hi = icmp sle i32 %bin_tag, 7
  %bin_fn = and i1 %bin_lo, %bin_hi
  br i1 %bin_fn, label %bi_bin_go, label %bi_type_err
bi_bin_go:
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
  %cin_tag = load i32, ptr %v1_cin, align 4
  %cin_lo = icmp sge i32 %cin_tag, 5
  %cin_hi = icmp sle i32 %cin_tag, 7
  %cin_fn = and i1 %cin_lo, %cin_hi
  br i1 %cin_fn, label %bi_cin_go, label %bi_type_err
bi_cin_go:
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
  %bc_bad = icmp slt i64 %bc_len, 0
  br i1 %bc_bad, label %bi_type_err, label %bi_bc_loop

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
  %sb_t2 = load i32, ptr %v1_sb, align 4
  %sb_lo2 = icmp sge i32 %sb_t2, 5
  %sb_hi2 = icmp sle i32 %sb_t2, 7
  %sb_fn2 = and i1 %sb_lo2, %sb_hi2
  br i1 %sb_fn2, label %bi_sb_dom_go, label %bi_type_err
bi_sb_dom_go:
  %sb_dom = call ptr @val_func_domain(ptr %arena, ptr %v0_sb)
  %sb_lp = alloca i64, align 8
  %sb_arr = call ptr @val_set_to_array(ptr %arena, ptr %sb_dom, ptr %sb_lp)
  %sb_len = load i64, ptr %sb_lp, align 8
  %sb_bad = icmp slt i64 %sb_len, 0
  br i1 %sb_bad, label %bi_type_err, label %bi_sb_loop

bi_sb_loop:
  %sbi = phi i64 [ 0, %bi_sb_dom_go ], [ %sbni, %bi_sb_next ]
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

  ; --- SequencesExt: Front(s) ---
bi_front:
  store i32 1, ptr %out_handled, align 4
  %a0_fr = load ptr, ptr %args, align 8
  %v0_fr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_fr)
  %fr_null = icmp eq ptr %v0_fr, null
  br i1 %fr_null, label %ret_null, label %bi_fr_do

bi_fr_do:
  %v0_fr_sq = call ptr @val_as_seq(ptr %arena, ptr %v0_fr)
  %fr_sq_ok = icmp ne ptr %v0_fr_sq, null
  br i1 %fr_sq_ok, label %bi_fr_len, label %bi_type_err

bi_fr_len:
  %p_frl = getelementptr inbounds %Val, ptr %v0_fr_sq, i32 0, i32 3
  %frl = load i64, ptr %p_frl, align 8
  %fr_emp = icmp sle i64 %frl, 0
  br i1 %fr_emp, label %err_emptyseq, label %bi_fr_ok

bi_fr_ok:
  %p_frd = getelementptr inbounds %Val, ptr %v0_fr_sq, i32 0, i32 5
  %frd = load ptr, ptr %p_frd, align 8
  %fr_nl = sub i64 %frl, 1
  %r_fr = call ptr @val_make_seq(ptr %arena, ptr %frd, i64 %fr_nl)
  ret ptr %r_fr

  ; --- SequencesExt: Last(s) ---
bi_last:
  store i32 1, ptr %out_handled, align 4
  %a0_la = load ptr, ptr %args, align 8
  %v0_la = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_la)
  %la_null = icmp eq ptr %v0_la, null
  br i1 %la_null, label %ret_null, label %bi_la_do

bi_la_do:
  %v0_la_sq = call ptr @val_as_seq(ptr %arena, ptr %v0_la)
  %la_sq_ok = icmp ne ptr %v0_la_sq, null
  br i1 %la_sq_ok, label %bi_la_len, label %bi_type_err

bi_la_len:
  %p_lal = getelementptr inbounds %Val, ptr %v0_la_sq, i32 0, i32 3
  %lal = load i64, ptr %p_lal, align 8
  %la_emp = icmp sle i64 %lal, 0
  br i1 %la_emp, label %err_emptyseq, label %bi_la_ok

bi_la_ok:
  %p_lad = getelementptr inbounds %Val, ptr %v0_la_sq, i32 0, i32 5
  %lad = load ptr, ptr %p_lad, align 8
  %la_idx = sub i64 %lal, 1
  %la_s = getelementptr inbounds ptr, ptr %lad, i64 %la_idx
  %r_la = load ptr, ptr %la_s, align 8
  ret ptr %r_la

  ; --- SequencesExt: Reverse(s) ---
bi_reverse:
  store i32 1, ptr %out_handled, align 4
  %a0_rv = load ptr, ptr %args, align 8
  %v0_rv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_rv)
  %rv_null = icmp eq ptr %v0_rv, null
  br i1 %rv_null, label %ret_null, label %bi_rv_do

bi_rv_do:
  %v0_rv_sq = call ptr @val_as_seq(ptr %arena, ptr %v0_rv)
  %rv_sq_ok = icmp ne ptr %v0_rv_sq, null
  br i1 %rv_sq_ok, label %bi_rv_len, label %bi_type_err

bi_rv_len:
  %p_rvl = getelementptr inbounds %Val, ptr %v0_rv_sq, i32 0, i32 3
  %rvl = load i64, ptr %p_rvl, align 8
  %rv_le1 = icmp sle i64 %rvl, 1
  br i1 %rv_le1, label %bi_rv_orig, label %bi_rv_alloc

bi_rv_orig:
  ret ptr %v0_rv_sq

bi_rv_alloc:
  %p_rvd = getelementptr inbounds %Val, ptr %v0_rv_sq, i32 0, i32 5
  %rvd = load ptr, ptr %p_rvd, align 8
  %rv_b = shl i64 %rvl, 3
  %rv_arr = call ptr @arena_alloc(ptr %arena, i64 %rv_b)
  br label %bi_rv_loop

bi_rv_loop:
  %rvi = phi i64 [ 0, %bi_rv_alloc ], [ %rvni, %bi_rv_body ]
  %rvdone = icmp sge i64 %rvi, %rvl
  br i1 %rvdone, label %bi_rv_done, label %bi_rv_body

bi_rv_body:
  %rv_s = getelementptr inbounds ptr, ptr %rvd, i64 %rvi
  %rv_el = load ptr, ptr %rv_s, align 8
  %rv_j0 = sub i64 %rvl, 1
  %rv_j = sub i64 %rv_j0, %rvi
  %rv_d = getelementptr inbounds ptr, ptr %rv_arr, i64 %rv_j
  store ptr %rv_el, ptr %rv_d, align 8
  %rvni = add i64 %rvi, 1
  br label %bi_rv_loop

bi_rv_done:
  %r_rv = call ptr @val_make_seq(ptr %arena, ptr %rv_arr, i64 %rvl)
  ret ptr %r_rv

  ; --- SequencesExt: ToSet(s) ---
bi_toset:
  store i32 1, ptr %out_handled, align 4
  %a0_tset2 = load ptr, ptr %args, align 8
  %v0_tset2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_tset2)
  %ts2_null = icmp eq ptr %v0_tset2, null
  br i1 %ts2_null, label %ret_null, label %bi_ts2_do

bi_ts2_do:
  %v0_ts2_sq = call ptr @val_as_seq(ptr %arena, ptr %v0_tset2)
  %ts2_sq_ok = icmp ne ptr %v0_ts2_sq, null
  br i1 %ts2_sq_ok, label %bi_ts2_go, label %bi_type_err
bi_ts2_go:
  %p_ts2l = getelementptr inbounds %Val, ptr %v0_ts2_sq, i32 0, i32 3
  %ts2l = load i64, ptr %p_ts2l, align 8
  %p_ts2d = getelementptr inbounds %Val, ptr %v0_ts2_sq, i32 0, i32 5
  %ts2d = load ptr, ptr %p_ts2d, align 8
  %r_ts2 = call ptr @val_make_set(ptr %arena, ptr %ts2d, i64 %ts2l)
  ret ptr %r_ts2

  ; --- FiniteSetsExt: Sum(S) ---
bi_sum:
  store i32 1, ptr %out_handled, align 4
  %a0_sm = load ptr, ptr %args, align 8
  %v0_sm = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sm)
  %sm_null = icmp eq ptr %v0_sm, null
  br i1 %sm_null, label %ret_null, label %bi_sm_do

bi_sm_do:
  %sm_lp = alloca i64, align 8
  %sm_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_sm, ptr %sm_lp)
  %sm_len = load i64, ptr %sm_lp, align 8
  %sm_bad = icmp slt i64 %sm_len, 0
  br i1 %sm_bad, label %bi_sm_err, label %bi_sm_loop
bi_sm_err:
  %sm_ist = icmp eq i64 %sm_len, -1
  br i1 %sm_ist, label %bi_type_err, label %bi_inf_err

bi_sm_loop:
  %smi = phi i64 [ 0, %bi_sm_do ], [ %smni, %bi_sm_body ]
  %smacc = phi i64 [ 0, %bi_sm_do ], [ %nsmacc, %bi_sm_body ]
  %smdone = icmp sge i64 %smi, %sm_len
  br i1 %smdone, label %bi_sm_done, label %bi_sm_body

bi_sm_body:
  %sms = getelementptr inbounds ptr, ptr %sm_arr, i64 %smi
  %sme = load ptr, ptr %sms, align 8
  %p_smea = getelementptr inbounds %Val, ptr %sme, i32 0, i32 3
  %smea = load i64, ptr %p_smea, align 8
  %nsmacc = add i64 %smacc, %smea
  %smni = add i64 %smi, 1
  br label %bi_sm_loop

bi_sm_done:
  %r_sm = call ptr @val_make_int(ptr %arena, i64 %smacc)
  ret ptr %r_sm

  ; --- FiniteSetsExt: Ksubsets(S, k) ---
bi_ksubsets:
  store i32 1, ptr %out_handled, align 4
  %a0_ks = load ptr, ptr %args, align 8
  %a1_ks_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_ks = load ptr, ptr %a1_ks_p, align 8
  %v0_ks = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ks)
  %v1_ks = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_ks)
  %ks_ok1 = icmp ne ptr %v0_ks, null
  %ks_ok2 = icmp ne ptr %v1_ks, null
  %ks_ok = and i1 %ks_ok1, %ks_ok2
  br i1 %ks_ok, label %bi_ks_do, label %ret_null

bi_ks_do:
  %ks_kt = load i32, ptr %v1_ks, align 4
  %ks_ki = icmp eq i32 %ks_kt, 1
  br i1 %ks_ki, label %bi_ks_set, label %bi_type_err
bi_ks_set:
  %p_ksk = getelementptr inbounds %Val, ptr %v1_ks, i32 0, i32 3
  %ksk = load i64, ptr %p_ksk, align 8
  %ks_lp = alloca i64, align 8
  %ks_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_ks, ptr %ks_lp)
  %ks_n = load i64, ptr %ks_lp, align 8
  %ks_sbad = icmp slt i64 %ks_n, 0
  br i1 %ks_sbad, label %bi_ks_err, label %bi_ks_chk_k
bi_ks_err:
  %ks_ist = icmp eq i64 %ks_n, -1
  br i1 %ks_ist, label %bi_type_err, label %bi_inf_err
bi_ks_chk_k:
  %ks_bad1 = icmp slt i64 %ksk, 0
  %ks_bad2 = icmp sgt i64 %ksk, %ks_n
  %ks_bad = or i1 %ks_bad1, %ks_bad2
  br i1 %ks_bad, label %bi_ks_empty, label %bi_ks_run

bi_ks_empty:
  %r_kse = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %r_kse

bi_ks_run:
  %ks_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %ks_vec, i8 0, i64 24)
  %ks_pos = icmp sgt i64 %ksk, 0
  %ks_cb = shl i64 %ksk, 3
  %ks_ab = select i1 %ks_pos, i64 %ks_cb, i64 8
  %ks_cur = call ptr @arena_alloc(ptr %arena, i64 %ks_ab)
  call void @eval_ksubsets_rec(ptr %arena, ptr %ks_arr, i64 %ks_n, i64 0, i64 %ksk, ptr %ks_cur, i64 0, ptr %ks_vec)
  %ks_items = load ptr, ptr %ks_vec, align 8
  %p_ks_l = getelementptr inbounds %PtrVec, ptr %ks_vec, i32 0, i32 1
  %ks_l = load i64, ptr %p_ks_l, align 8
  %r_ks = call ptr @val_make_set(ptr %arena, ptr %ks_items, i64 %ks_l)
  ret ptr %r_ks

  ; --- Functions: Range(f) ---
bi_range:
  store i32 1, ptr %out_handled, align 4
  %a0_rg = load ptr, ptr %args, align 8
  %v0_rg = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_rg)
  %rg_null = icmp eq ptr %v0_rg, null
  br i1 %rg_null, label %ret_null, label %bi_rg_do

bi_rg_do:
  %rg_tag = load i32, ptr %v0_rg, align 4
  %rg_lo = icmp sge i32 %rg_tag, 5
  %rg_hi = icmp sle i32 %rg_tag, 7
  %rg_fn = and i1 %rg_lo, %rg_hi
  br i1 %rg_fn, label %bi_rg_go, label %bi_type_err
bi_rg_go:
  %p_rgl = getelementptr inbounds %Val, ptr %v0_rg, i32 0, i32 3
  %rgl = load i64, ptr %p_rgl, align 8
  %p_rgd = getelementptr inbounds %Val, ptr %v0_rg, i32 0, i32 5
  %rgd = load ptr, ptr %p_rgd, align 8
  %rg_is_seq = icmp eq i32 %rg_tag, 5
  br i1 %rg_is_seq, label %bi_rg_seq, label %bi_rg_kv

bi_rg_seq:
  %r_rgs = call ptr @val_make_set(ptr %arena, ptr %rgd, i64 %rgl)
  ret ptr %r_rgs

bi_rg_kv:
  %rg_z = icmp sle i64 %rgl, 0
  br i1 %rg_z, label %bi_ks_empty, label %bi_rg_kv_alloc

bi_rg_kv_alloc:
  %rg_b = shl i64 %rgl, 3
  %rg_arr = call ptr @arena_alloc(ptr %arena, i64 %rg_b)
  br label %bi_rg_loop

bi_rg_loop:
  %rgi = phi i64 [ 0, %bi_rg_kv_alloc ], [ %rgni, %bi_rg_body ]
  %rgdone = icmp sge i64 %rgi, %rgl
  br i1 %rgdone, label %bi_rg_done, label %bi_rg_body

bi_rg_body:
  %rg_ent = getelementptr inbounds %KVEntry, ptr %rgd, i64 %rgi
  %p_rgv = getelementptr inbounds %KVEntry, ptr %rg_ent, i32 0, i32 1
  %rgv = load ptr, ptr %p_rgv, align 8
  %rg_dst = getelementptr inbounds ptr, ptr %rg_arr, i64 %rgi
  store ptr %rgv, ptr %rg_dst, align 8
  %rgni = add i64 %rgi, 1
  br label %bi_rg_loop

bi_rg_done:
  %r_rg = call ptr @val_make_set(ptr %arena, ptr %rg_arr, i64 %rgl)
  ret ptr %r_rg

  ; --- Randomization: RandomSubset(k, S) ---
bi_rand_sub:
  store i32 1, ptr %out_handled, align 4
  %a0_rs = load ptr, ptr %args, align 8
  %a1_rs_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_rs = load ptr, ptr %a1_rs_p, align 8
  %v0_rs = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_rs)
  %v1_rs = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_rs)
  %rs_ok1 = icmp ne ptr %v0_rs, null
  %rs_ok2 = icmp ne ptr %v1_rs, null
  %rs_ok = and i1 %rs_ok1, %rs_ok2
  br i1 %rs_ok, label %bi_rs_do, label %ret_null

bi_rs_do:
  %rs_kt = load i32, ptr %v0_rs, align 4
  %rs_ki = icmp eq i32 %rs_kt, 1
  br i1 %rs_ki, label %bi_rs_set, label %bi_type_err
bi_rs_set:
  %p_rsk = getelementptr inbounds %Val, ptr %v0_rs, i32 0, i32 3
  %rsk = load i64, ptr %p_rsk, align 8
  %rs_lp = alloca i64, align 8
  %rs_arr0 = call ptr @val_set_to_array(ptr %arena, ptr %v1_rs, ptr %rs_lp)
  %rs_n = load i64, ptr %rs_lp, align 8
  %rs_sbad = icmp slt i64 %rs_n, 0
  br i1 %rs_sbad, label %bi_rs_err, label %bi_rs_chk_k
bi_rs_err:
  %rs_ist = icmp eq i64 %rs_n, -1
  br i1 %rs_ist, label %bi_type_err, label %bi_inf_err
bi_rs_chk_k:
  %rs_le0 = icmp sle i64 %rsk, 0
  br i1 %rs_le0, label %bi_ks_empty, label %bi_rs_chk_n

bi_rs_chk_n:
  %rs_gen = icmp sge i64 %rsk, %rs_n
  br i1 %rs_gen, label %bi_rs_all, label %bi_rs_shuf

bi_rs_all:
  ret ptr %v1_rs

bi_rs_shuf:
  %rs_b = shl i64 %rs_n, 3
  %rs_cp = call ptr @arena_alloc(ptr %arena, i64 %rs_b)
  call ptr @rt_memcpy(ptr %rs_cp, ptr %rs_arr0, i64 %rs_b)
  br label %bi_rs_loop

bi_rs_loop:
  %rsi = phi i64 [ 0, %bi_rs_shuf ], [ %rsni, %bi_rs_body ]
  %rsdone = icmp sge i64 %rsi, %rsk
  br i1 %rsdone, label %bi_rs_done, label %bi_rs_body

bi_rs_body:
  %rs_rem = sub i64 %rs_n, %rsi
  %rs_rv = call i64 @eval_rng_next()
  %rs_off = urem i64 %rs_rv, %rs_rem
  %rs_j = add i64 %rsi, %rs_off
  %rs_pi = getelementptr inbounds ptr, ptr %rs_cp, i64 %rsi
  %rs_pj = getelementptr inbounds ptr, ptr %rs_cp, i64 %rs_j
  %rs_vi = load ptr, ptr %rs_pi, align 8
  %rs_vj = load ptr, ptr %rs_pj, align 8
  store ptr %rs_vj, ptr %rs_pi, align 8
  store ptr %rs_vi, ptr %rs_pj, align 8
  %rsni = add i64 %rsi, 1
  br label %bi_rs_loop

bi_rs_done:
  %r_rs = call ptr @val_make_set(ptr %arena, ptr %rs_cp, i64 %rsk)
  ret ptr %r_rs

  ; --- Randomization: RandomSetOfSubsets(k, n, S) ---
bi_rand_set_subs:
  store i32 1, ptr %out_handled, align 4
  %a0_rss = load ptr, ptr %args, align 8
  %a1_rss_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_rss = load ptr, ptr %a1_rss_p, align 8
  %a2_rss_p = getelementptr inbounds ptr, ptr %args, i64 2
  %a2_rss = load ptr, ptr %a2_rss_p, align 8
  %v0_rss = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_rss)
  %v1_rss = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_rss)
  %v2_rss = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a2_rss)
  %rss_ok1 = icmp ne ptr %v0_rss, null
  %rss_ok2 = icmp ne ptr %v1_rss, null
  %rss_ok3 = icmp ne ptr %v2_rss, null
  %rss_ok12 = and i1 %rss_ok1, %rss_ok2
  %rss_ok = and i1 %rss_ok12, %rss_ok3
  br i1 %rss_ok, label %bi_rss_do, label %ret_null

bi_rss_do:
  %rss_kt0 = load i32, ptr %v0_rss, align 4
  %rss_kt1 = load i32, ptr %v1_rss, align 4
  %rss_ki0 = icmp eq i32 %rss_kt0, 1
  %rss_ki1 = icmp eq i32 %rss_kt1, 1
  %rss_ki = and i1 %rss_ki0, %rss_ki1
  br i1 %rss_ki, label %bi_rss_set, label %bi_type_err
bi_rss_set:
  %p_rssk = getelementptr inbounds %Val, ptr %v0_rss, i32 0, i32 3
  %rssk = load i64, ptr %p_rssk, align 8
  %rss_lp = alloca i64, align 8
  %rss_arr = call ptr @val_set_to_array(ptr %arena, ptr %v2_rss, ptr %rss_lp)
  %rss_n = load i64, ptr %rss_lp, align 8
  %rss_sbad = icmp slt i64 %rss_n, 0
  br i1 %rss_sbad, label %bi_rss_err, label %bi_rss_go
bi_rss_err:
  %rss_ist = icmp eq i64 %rss_n, -1
  br i1 %rss_ist, label %bi_type_err, label %bi_inf_err
bi_rss_go:
  %rss_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %rss_vec, i8 0, i64 24)
  %rss_sub = alloca %PtrVec, align 8
  br label %bi_rss_outer

bi_rss_outer:
  %rssi = phi i64 [ 0, %bi_rss_go ], [ %rssni, %bi_rss_onext ]
  %rssdone = icmp sge i64 %rssi, %rssk
  br i1 %rssdone, label %bi_rss_done, label %bi_rss_obody

bi_rss_obody:
  call ptr @rt_memset(ptr %rss_sub, i8 0, i64 24)
  br label %bi_rss_inner

bi_rss_inner:
  %rssj = phi i64 [ 0, %bi_rss_obody ], [ %rssnj, %bi_rss_inext ]
  %rssidone = icmp sge i64 %rssj, %rss_n
  br i1 %rssidone, label %bi_rss_onext, label %bi_rss_ibody

bi_rss_ibody:
  %rss_rv = call i64 @eval_rng_next()
  %rss_bit = and i64 %rss_rv, 1
  %rss_take = icmp ne i64 %rss_bit, 0
  br i1 %rss_take, label %bi_rss_push, label %bi_rss_inext

bi_rss_push:
  %rss_es = getelementptr inbounds ptr, ptr %rss_arr, i64 %rssj
  %rss_el = load ptr, ptr %rss_es, align 8
  call void @ptrvec_push(ptr %arena, ptr %rss_sub, ptr %rss_el)
  br label %bi_rss_inext

bi_rss_inext:
  %rssnj = add i64 %rssj, 1
  br label %bi_rss_inner

bi_rss_onext:
  %rss_si = load ptr, ptr %rss_sub, align 8
  %p_rss_sl = getelementptr inbounds %PtrVec, ptr %rss_sub, i32 0, i32 1
  %rss_sl = load i64, ptr %p_rss_sl, align 8
  %rss_sval = call ptr @val_make_set(ptr %arena, ptr %rss_si, i64 %rss_sl)
  call void @ptrvec_push(ptr %arena, ptr %rss_vec, ptr %rss_sval)
  %rssni = add i64 %rssi, 1
  br label %bi_rss_outer

bi_rss_done:
  %rss_items = load ptr, ptr %rss_vec, align 8
  %p_rss_l = getelementptr inbounds %PtrVec, ptr %rss_vec, i32 0, i32 1
  %rss_l = load i64, ptr %p_rss_l, align 8
  %r_rss = call ptr @val_make_set(ptr %arena, ptr %rss_items, i64 %rss_l)
  ret ptr %r_rss

  ; --- BagsExt: BagAdd(B, e) ---
bi_bag_add:
  store i32 1, ptr %out_handled, align 4
  %a0_ba = load ptr, ptr %args, align 8
  %a1_ba_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_ba = load ptr, ptr %a1_ba_p, align 8
  %v0_ba = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ba)
  %v1_ba = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_ba)
  %ba_ok1 = icmp ne ptr %v0_ba, null
  %ba_ok2 = icmp ne ptr %v1_ba, null
  %ba_ok = and i1 %ba_ok1, %ba_ok2
  br i1 %ba_ok, label %bi_ba_do, label %ret_null

bi_ba_do:
  %ba_tag = load i32, ptr %v0_ba, align 4
  %ba_lo = icmp sge i32 %ba_tag, 5
  %ba_hi = icmp sle i32 %ba_tag, 7
  %ba_fn = and i1 %ba_lo, %ba_hi
  br i1 %ba_fn, label %bi_ba_go, label %bi_type_err
bi_ba_go:
  %ba_cur = call ptr @val_func_apply(ptr %v0_ba, ptr %v1_ba)
  %ba_has = icmp ne ptr %ba_cur, null
  br i1 %ba_has, label %bi_ba_inc, label %bi_ba_new

bi_ba_inc:
  %p_baa = getelementptr inbounds %Val, ptr %ba_cur, i32 0, i32 3
  %baa = load i64, ptr %p_baa, align 8
  %baa1 = add i64 %baa, 1
  %ba_nv = call ptr @val_make_int(ptr %arena, i64 %baa1)
  %r_ba1 = call ptr @val_func_except(ptr %arena, ptr %v0_ba, ptr %v1_ba, ptr %ba_nv)
  ret ptr %r_ba1

bi_ba_new:
  %ba_kv = alloca %KVEntry, align 8
  %ba_one = call ptr @val_make_int(ptr %arena, i64 1)
  store ptr %v1_ba, ptr %ba_kv, align 8
  %ba_kv_v = getelementptr inbounds %KVEntry, ptr %ba_kv, i32 0, i32 1
  store ptr %ba_one, ptr %ba_kv_v, align 8
  %ba_sgl = call ptr @val_make_func(ptr %arena, ptr %ba_kv, i64 1)
  %r_ba2 = call ptr @eval_func_merge(ptr %arena, ptr %v0_ba, ptr %ba_sgl)
  ret ptr %r_ba2

  ; --- BagsExt: BagRemove(B, e) ---
bi_bag_rem:
  store i32 1, ptr %out_handled, align 4
  %a0_br = load ptr, ptr %args, align 8
  %a1_br_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_br = load ptr, ptr %a1_br_p, align 8
  %v0_br = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_br)
  %v1_br = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_br)
  %br_ok1 = icmp ne ptr %v0_br, null
  %br_ok2 = icmp ne ptr %v1_br, null
  %br_ok = and i1 %br_ok1, %br_ok2
  br i1 %br_ok, label %bi_br_do, label %ret_null

bi_br_do:
  %br_tag = load i32, ptr %v0_br, align 4
  %br_lo = icmp sge i32 %br_tag, 5
  %br_hi = icmp sle i32 %br_tag, 7
  %br_fn = and i1 %br_lo, %br_hi
  br i1 %br_fn, label %bi_br_go, label %bi_type_err
bi_br_go:
  %br_cur = call ptr @val_func_apply(ptr %v0_br, ptr %v1_br)
  %br_miss = icmp eq ptr %br_cur, null
  br i1 %br_miss, label %bi_br_orig, label %bi_br_chk

bi_br_orig:
  ret ptr %v0_br

bi_br_chk:
  %p_bra = getelementptr inbounds %Val, ptr %br_cur, i32 0, i32 3
  %bra = load i64, ptr %p_bra, align 8
  %br_gt1 = icmp sgt i64 %bra, 1
  br i1 %br_gt1, label %bi_br_dec, label %bi_br_drop

bi_br_dec:
  %bra1 = sub i64 %bra, 1
  %br_nv = call ptr @val_make_int(ptr %arena, i64 %bra1)
  %r_br1 = call ptr @val_func_except(ptr %arena, ptr %v0_br, ptr %v1_br, ptr %br_nv)
  ret ptr %r_br1

bi_br_drop:
  %br_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %br_kv, i8 0, i64 24)
  %br_dom = call ptr @val_func_domain(ptr %arena, ptr %v0_br)
  %br_lp = alloca i64, align 8
  %br_arr = call ptr @val_set_to_array(ptr %arena, ptr %br_dom, ptr %br_lp)
  %br_len = load i64, ptr %br_lp, align 8
  br label %bi_br_loop

bi_br_loop:
  %bri = phi i64 [ 0, %bi_br_drop ], [ %brni, %bi_br_next ]
  %brdone = icmp sge i64 %bri, %br_len
  br i1 %brdone, label %bi_br_done, label %bi_br_body

bi_br_body:
  %brs = getelementptr inbounds ptr, ptr %br_arr, i64 %bri
  %brk = load ptr, ptr %brs, align 8
  %breq = call i32 @val_eq(ptr %brk, ptr %v1_br)
  %br_skip = icmp ne i32 %breq, 0
  br i1 %br_skip, label %bi_br_next, label %bi_br_keep

bi_br_keep:
  %brv = call ptr @val_func_apply(ptr %v0_br, ptr %brk)
  call void @kvvec_push(ptr %arena, ptr %br_kv, ptr %brk, ptr %brv)
  br label %bi_br_next

bi_br_next:
  %brni = add i64 %bri, 1
  br label %bi_br_loop

bi_br_done:
  %br_items = load ptr, ptr %br_kv, align 8
  %p_br_l = getelementptr inbounds %KVVec, ptr %br_kv, i32 0, i32 1
  %br_l = load i64, ptr %p_br_l, align 8
  %r_br2 = call ptr @val_make_func(ptr %arena, ptr %br_items, i64 %br_l)
  ret ptr %r_br2

  ; --- SequencesExt: Cons(e, s) ---
bi_cons:
  store i32 1, ptr %out_handled, align 4
  %a0_co = load ptr, ptr %args, align 8
  %a1_co_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_co = load ptr, ptr %a1_co_p, align 8
  %v0_co = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_co)
  %v1_co = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_co)
  %co_ok1 = icmp ne ptr %v0_co, null
  %co_ok2 = icmp ne ptr %v1_co, null
  %co_ok = and i1 %co_ok1, %co_ok2
  br i1 %co_ok, label %bi_co_do, label %ret_null

bi_co_do:
  %v1_co_sq = call ptr @val_as_seq(ptr %arena, ptr %v1_co)
  %co_sq_ok = icmp ne ptr %v1_co_sq, null
  br i1 %co_sq_ok, label %bi_co_go, label %bi_type_err
bi_co_go:
  %p_col = getelementptr inbounds %Val, ptr %v1_co_sq, i32 0, i32 3
  %col = load i64, ptr %p_col, align 8
  %p_cod = getelementptr inbounds %Val, ptr %v1_co_sq, i32 0, i32 5
  %cod = load ptr, ptr %p_cod, align 8
  %co_nl = add i64 %col, 1
  %co_b = shl i64 %co_nl, 3
  %co_arr = call ptr @arena_alloc(ptr %arena, i64 %co_b)
  store ptr %v0_co, ptr %co_arr, align 8
  %co_has = icmp sgt i64 %col, 0
  br i1 %co_has, label %bi_co_cp, label %bi_co_end

bi_co_cp:
  %co_dst = getelementptr inbounds ptr, ptr %co_arr, i64 1
  %co_ob = shl i64 %col, 3
  call ptr @rt_memcpy(ptr %co_dst, ptr %cod, i64 %co_ob)
  br label %bi_co_end

bi_co_end:
  %r_co = call ptr @val_make_seq(ptr %arena, ptr %co_arr, i64 %co_nl)
  ret ptr %r_co

  ; --- FiniteSetsExt: FoldSet(Op, base, S) ---
bi_foldset:
  store i32 1, ptr %out_handled, align 4
  %a0_fs = load ptr, ptr %args, align 8
  %a1_fs_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_fs = load ptr, ptr %a1_fs_p, align 8
  %a2_fs_p = getelementptr inbounds ptr, ptr %args, i64 2
  %a2_fs = load ptr, ptr %a2_fs_p, align 8
  %v1_fs = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_fs)
  %v2_fs = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a2_fs)
  %fs_ok1 = icmp ne ptr %v1_fs, null
  %fs_ok2 = icmp ne ptr %v2_fs, null
  %fs_ok = and i1 %fs_ok1, %fs_ok2
  br i1 %fs_ok, label %bi_fs_do, label %ret_null

bi_fs_do:
  %fs_lp = alloca i64, align 8
  %fs_arr = call ptr @val_set_to_array(ptr %arena, ptr %v2_fs, ptr %fs_lp)
  %fs_len = load i64, ptr %fs_lp, align 8
  %fs_sbad = icmp slt i64 %fs_len, 0
  br i1 %fs_sbad, label %bi_fs_err, label %bi_fs_loop
bi_fs_err:
  %fs_ist = icmp eq i64 %fs_len, -1
  br i1 %fs_ist, label %bi_type_err, label %bi_inf_err

bi_fs_loop:
  %fsi = phi i64 [ 0, %bi_fs_do ], [ %fsni, %bi_fs_ok ]
  %fsacc = phi ptr [ %v1_fs, %bi_fs_do ], [ %nfsacc, %bi_fs_ok ]
  %fsdone = icmp sge i64 %fsi, %fs_len
  br i1 %fsdone, label %bi_fs_done, label %bi_fs_body

bi_fs_body:
  %fss = getelementptr inbounds ptr, ptr %fs_arr, i64 %fsi
  %fse = load ptr, ptr %fss, align 8
  %nfsacc = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %a0_fs, ptr %fse, ptr %fsacc, i64 2, i32 %line)
  %fs_err = icmp eq ptr %nfsacc, null
  br i1 %fs_err, label %ret_null, label %bi_fs_ok

bi_fs_ok:
  %fsni = add i64 %fsi, 1
  br label %bi_fs_loop

bi_fs_done:
  ret ptr %fsacc

  ; --- FiniteSetsExt: Quantify(S, P(_)) == Cardinality({x \in S : P(x)}) ---
bi_quantify:
  store i32 1, ptr %out_handled, align 4
  %a0_qf = load ptr, ptr %args, align 8
  %a1_qf_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_qf = load ptr, ptr %a1_qf_p, align 8
  %v0_qf = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_qf)
  %qf_null = icmp eq ptr %v0_qf, null
  br i1 %qf_null, label %ret_null, label %bi_qf_do

bi_qf_do:
  %qf_lp = alloca i64, align 8
  %qf_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_qf, ptr %qf_lp)
  %qf_len = load i64, ptr %qf_lp, align 8
  %qf_sbad = icmp slt i64 %qf_len, 0
  br i1 %qf_sbad, label %bi_qf_err, label %bi_qf_loop
bi_qf_err:
  %qf_ist = icmp eq i64 %qf_len, -1
  br i1 %qf_ist, label %bi_type_err, label %bi_inf_err

bi_qf_loop:
  %qfi = phi i64 [ 0, %bi_qf_do ], [ %qfni, %bi_qf_next ]
  %qfcnt = phi i64 [ 0, %bi_qf_do ], [ %nqfcnt, %bi_qf_next ]
  %qfdone = icmp sge i64 %qfi, %qf_len
  br i1 %qfdone, label %bi_qf_done, label %bi_qf_body

bi_qf_body:
  %qfs = getelementptr inbounds ptr, ptr %qf_arr, i64 %qfi
  %qfe = load ptr, ptr %qfs, align 8
  %qfr = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %a1_qf, ptr %qfe, ptr null, i64 1, i32 %line)
  %qf_err = icmp eq ptr %qfr, null
  br i1 %qf_err, label %ret_null, label %bi_qf_chk

bi_qf_chk:
  %qf_bp = getelementptr inbounds %Val, ptr %qfr, i32 0, i32 3
  %qf_bv = load i64, ptr %qf_bp, align 8
  %qf_t = icmp ne i64 %qf_bv, 0
  %qf_inc = zext i1 %qf_t to i64
  %nqfcnt = add i64 %qfcnt, %qf_inc
  br label %bi_qf_next

bi_qf_next:
  %qfni = add i64 %qfi, 1
  br label %bi_qf_loop

bi_qf_done:
  %qf_res = call ptr @val_make_int(ptr %arena, i64 %qfcnt)
  ret ptr %qf_res

  ; --- FiniteSetsExt: Max(S) / Min(S) ---
bi_max:
  store i32 1, ptr %out_handled, align 4
  %a0_mx = load ptr, ptr %args, align 8
  %v0_mx = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_mx)
  %mx_null = icmp eq ptr %v0_mx, null
  br i1 %mx_null, label %ret_null, label %bi_mx_do

bi_mx_do:
  %mx_lp = alloca i64, align 8
  %mx_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_mx, ptr %mx_lp)
  %mx_len = load i64, ptr %mx_lp, align 8
  %mx_sbad = icmp slt i64 %mx_len, 0
  br i1 %mx_sbad, label %bi_mx_serr, label %bi_mx_chk_e
bi_mx_serr:
  %mx_ist = icmp eq i64 %mx_len, -1
  br i1 %mx_ist, label %bi_type_err, label %bi_inf_err
bi_mx_chk_e:
  %mx_emp1 = icmp sle i64 %mx_len, 0
  %mx_emp2 = icmp eq ptr %mx_arr, null
  %mx_emp = or i1 %mx_emp1, %mx_emp2
  br i1 %mx_emp, label %bi_mx_err, label %bi_mx_ok

bi_mx_err:
  %e_mx = call ptr @eval_err(ptr @.str_err_choose, i32 %line)
  ret ptr %e_mx

bi_mx_ok:
  ; val_set_to_array is sorted ascending! Max is last element, Min is first!
  %mx_idx = sub i64 %mx_len, 1
  %mx_s = getelementptr inbounds ptr, ptr %mx_arr, i64 %mx_idx
  %r_mx = load ptr, ptr %mx_s, align 8
  ret ptr %r_mx

bi_min:
  store i32 1, ptr %out_handled, align 4
  %a0_mn = load ptr, ptr %args, align 8
  %v0_mn = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_mn)
  %mn_null = icmp eq ptr %v0_mn, null
  br i1 %mn_null, label %ret_null, label %bi_mn_do

bi_mn_do:
  %mn_lp = alloca i64, align 8
  %mn_arr = call ptr @val_set_to_array(ptr %arena, ptr %v0_mn, ptr %mn_lp)
  %mn_len = load i64, ptr %mn_lp, align 8
  %mn_sbad = icmp slt i64 %mn_len, 0
  br i1 %mn_sbad, label %bi_mn_serr, label %bi_mn_chk_e
bi_mn_serr:
  %mn_ist = icmp eq i64 %mn_len, -1
  br i1 %mn_ist, label %bi_type_err, label %bi_inf_err
bi_mn_chk_e:
  %mn_emp1 = icmp sle i64 %mn_len, 0
  %mn_emp2 = icmp eq ptr %mn_arr, null
  %mn_emp = or i1 %mn_emp1, %mn_emp2
  br i1 %mn_emp, label %bi_mx_err, label %bi_mn_ok

bi_mn_ok:
  %r_mn = load ptr, ptr %mn_arr, align 8
  ret ptr %r_mn

  ; --- Functions: Restrict(f, S) ---
bi_restrict:
  store i32 1, ptr %out_handled, align 4
  %a0_rt = load ptr, ptr %args, align 8
  %a1_rt_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_rt = load ptr, ptr %a1_rt_p, align 8
  %v0_rt = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_rt)
  %v1_rt = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_rt)
  %rt_ok1 = icmp ne ptr %v0_rt, null
  %rt_ok2 = icmp ne ptr %v1_rt, null
  %rt_ok = and i1 %rt_ok1, %rt_ok2
  br i1 %rt_ok, label %bi_rt_do, label %ret_null

bi_rt_do:
  %rt_tag = load i32, ptr %v0_rt, align 4
  %rt_lo = icmp sge i32 %rt_tag, 5
  %rt_hi = icmp sle i32 %rt_tag, 7
  %rt_fn = and i1 %rt_lo, %rt_hi
  br i1 %rt_fn, label %bi_rt_set, label %bi_type_err
bi_rt_set:
  %rt_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %rt_kv, i8 0, i64 24)
  %rt_lp = alloca i64, align 8
  %rt_arr = call ptr @val_set_to_array(ptr %arena, ptr %v1_rt, ptr %rt_lp)
  %rt_len = load i64, ptr %rt_lp, align 8
  %rt_sbad = icmp slt i64 %rt_len, 0
  br i1 %rt_sbad, label %bi_rt_serr, label %bi_rt_loop
bi_rt_serr:
  %rt_ist = icmp eq i64 %rt_len, -1
  br i1 %rt_ist, label %bi_type_err, label %bi_inf_err

bi_rt_loop:
  %rti = phi i64 [ 0, %bi_rt_set ], [ %rtni, %bi_rt_next ]
  %rtdone = icmp sge i64 %rti, %rt_len
  br i1 %rtdone, label %bi_rt_done, label %bi_rt_body

bi_rt_body:
  %rts = getelementptr inbounds ptr, ptr %rt_arr, i64 %rti
  %rtk = load ptr, ptr %rts, align 8
  %rtv = call ptr @val_func_apply(ptr %v0_rt, ptr %rtk)
  %rt_has = icmp ne ptr %rtv, null
  br i1 %rt_has, label %bi_rt_push, label %bi_rt_next

bi_rt_push:
  call void @kvvec_push(ptr %arena, ptr %rt_kv, ptr %rtk, ptr %rtv)
  br label %bi_rt_next

bi_rt_next:
  %rtni = add i64 %rti, 1
  br label %bi_rt_loop

bi_rt_done:
  %rt_items = load ptr, ptr %rt_kv, align 8
  %p_rt_l = getelementptr inbounds %KVVec, ptr %rt_kv, i32 0, i32 1
  %rt_l = load i64, ptr %p_rt_l, align 8
  %r_rt = call ptr @val_make_func(ptr %arena, ptr %rt_items, i64 %rt_l)
  ret ptr %r_rt

  ; --- Functions: Inverse(f, S, T) ---
bi_inverse:
  store i32 1, ptr %out_handled, align 4
  %a0_iv = load ptr, ptr %args, align 8
  %a1_iv_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_iv = load ptr, ptr %a1_iv_p, align 8
  %a2_iv_p = getelementptr inbounds ptr, ptr %args, i64 2
  %a2_iv = load ptr, ptr %a2_iv_p, align 8
  %v0_iv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_iv)
  %v1_iv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_iv)
  %v2_iv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a2_iv)
  %iv_ok1 = icmp ne ptr %v0_iv, null
  %iv_ok2 = icmp ne ptr %v1_iv, null
  %iv_ok3 = icmp ne ptr %v2_iv, null
  %iv_ok12 = and i1 %iv_ok1, %iv_ok2
  %iv_ok = and i1 %iv_ok12, %iv_ok3
  br i1 %iv_ok, label %bi_iv_do, label %ret_null

bi_iv_do:
  %iv_tag = load i32, ptr %v0_iv, align 4
  %iv_lo = icmp sge i32 %iv_tag, 5
  %iv_hi = icmp sle i32 %iv_tag, 7
  %iv_fn = and i1 %iv_lo, %iv_hi
  br i1 %iv_fn, label %bi_iv_sets, label %bi_type_err
bi_iv_sets:
  %iv_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %iv_kv, i8 0, i64 24)
  %iv_sp = alloca i64, align 8
  %iv_tp = alloca i64, align 8
  %iv_sarr = call ptr @val_set_to_array(ptr %arena, ptr %v1_iv, ptr %iv_sp)
  %iv_tarr = call ptr @val_set_to_array(ptr %arena, ptr %v2_iv, ptr %iv_tp)
  %iv_slen = load i64, ptr %iv_sp, align 8
  %iv_tlen = load i64, ptr %iv_tp, align 8
  %iv_sb = icmp slt i64 %iv_slen, 0
  %iv_tb = icmp slt i64 %iv_tlen, 0
  %iv_eb = or i1 %iv_sb, %iv_tb
  br i1 %iv_eb, label %bi_iv_serr, label %bi_iv_outer
bi_iv_serr:
  %iv_is_t1 = icmp eq i64 %iv_slen, -1
  %iv_is_t2 = icmp eq i64 %iv_tlen, -1
  %iv_is_t = or i1 %iv_is_t1, %iv_is_t2
  br i1 %iv_is_t, label %bi_type_err, label %bi_inf_err

bi_iv_outer:
  %ivi = phi i64 [ 0, %bi_iv_sets ], [ %ivni, %bi_iv_onext ]
  %ivdone = icmp sge i64 %ivi, %iv_tlen
  br i1 %ivdone, label %bi_iv_done, label %bi_iv_obody

bi_iv_obody:
  %iv_ts = getelementptr inbounds ptr, ptr %iv_tarr, i64 %ivi
  %iv_t = load ptr, ptr %iv_ts, align 8
  br label %bi_iv_inner

bi_iv_inner:
  %ivj = phi i64 [ 0, %bi_iv_obody ], [ %ivnj, %bi_iv_inext ]
  %ividone = icmp sge i64 %ivj, %iv_slen
  br i1 %ividone, label %bi_iv_onext, label %bi_iv_ibody

bi_iv_ibody:
  %iv_ss = getelementptr inbounds ptr, ptr %iv_sarr, i64 %ivj
  %iv_s = load ptr, ptr %iv_ss, align 8
  %iv_fs = call ptr @val_func_apply(ptr %v0_iv, ptr %iv_s)
  %iv_fh = icmp ne ptr %iv_fs, null
  br i1 %iv_fh, label %bi_iv_cmp, label %bi_iv_inext

bi_iv_cmp:
  %iv_eq = call i32 @val_eq(ptr %iv_fs, ptr %iv_t)
  %iv_hit = icmp ne i32 %iv_eq, 0
  br i1 %iv_hit, label %bi_iv_push, label %bi_iv_inext

bi_iv_push:
  call void @kvvec_push(ptr %arena, ptr %iv_kv, ptr %iv_t, ptr %iv_s)
  br label %bi_iv_onext

bi_iv_inext:
  %ivnj = add i64 %ivj, 1
  br label %bi_iv_inner

bi_iv_onext:
  %ivni = add i64 %ivi, 1
  br label %bi_iv_outer

bi_iv_done:
  %iv_items = load ptr, ptr %iv_kv, align 8
  %p_iv_l = getelementptr inbounds %KVVec, ptr %iv_kv, i32 0, i32 1
  %iv_l = load i64, ptr %p_iv_l, align 8
  %r_iv = call ptr @val_make_func(ptr %arena, ptr %iv_items, i64 %iv_l)
  ret ptr %r_iv

  ; --- Graphs: IsDirectedGraph(G) ---
bi_is_digraph:
  store i32 1, ptr %out_handled, align 4
  %a0_dg = load ptr, ptr %args, align 8
  %v0_dg = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_dg)
  %dg_null = icmp eq ptr %v0_dg, null
  br i1 %dg_null, label %ret_null, label %bi_dg_do

bi_dg_do:
  %s_nd = load i32, ptr @g_sym_node, align 4
  %s_ed = load i32, ptr @g_sym_edge, align 4
  %dg_n = call ptr @val_record_get_sym(ptr %v0_dg, i32 %s_nd)
  %dg_e = call ptr @val_record_get_sym(ptr %v0_dg, i32 %s_ed)
  %dg_ok1 = icmp ne ptr %dg_n, null
  %dg_ok2 = icmp ne ptr %dg_e, null
  %dg_ok = and i1 %dg_ok1, %dg_ok2
  br i1 %dg_ok, label %bi_dg_loop_init, label %bi_sb_false

bi_dg_loop_init:
  %dg_lp = alloca i64, align 8
  %dg_arr = call ptr @val_set_to_array(ptr %arena, ptr %dg_e, ptr %dg_lp)
  %dg_len = load i64, ptr %dg_lp, align 8
  br label %bi_dg_loop

bi_dg_loop:
  %dgi = phi i64 [ 0, %bi_dg_loop_init ], [ %dgni, %bi_dg_next ]
  %dgdone = icmp sge i64 %dgi, %dg_len
  br i1 %dgdone, label %bi_sb_true, label %bi_dg_body

bi_dg_body:
  %dgs = getelementptr inbounds ptr, ptr %dg_arr, i64 %dgi
  %dge = load ptr, ptr %dgs, align 8
  %dgt = load i32, ptr %dge, align 4
  %dg_sq = icmp eq i32 %dgt, 5
  br i1 %dg_sq, label %bi_dg_len2, label %bi_sb_false

bi_dg_len2:
  %p_dgl = getelementptr inbounds %Val, ptr %dge, i32 0, i32 3
  %dgl = load i64, ptr %p_dgl, align 8
  %dg_is2 = icmp eq i64 %dgl, 2
  br i1 %dg_is2, label %bi_dg_chk, label %bi_sb_false

bi_dg_chk:
  %p_dgd = getelementptr inbounds %Val, ptr %dge, i32 0, i32 5
  %dgd = load ptr, ptr %p_dgd, align 8
  %dgu = load ptr, ptr %dgd, align 8
  %p_dgv = getelementptr inbounds ptr, ptr %dgd, i64 1
  %dgv = load ptr, ptr %p_dgv, align 8
  %in_u = call i32 @val_set_contains(ptr %dg_n, ptr %dgu)
  %in_v = call i32 @val_set_contains(ptr %dg_n, ptr %dgv)
  %both_in = and i32 %in_u, %in_v
  %b_in = icmp ne i32 %both_in, 0
  br i1 %b_in, label %bi_dg_next, label %bi_sb_false

bi_dg_next:
  %dgni = add i64 %dgi, 1
  br label %bi_dg_loop

  ; --- Graphs: SuccessorsOf(n, G) ---
bi_succs:
  store i32 1, ptr %out_handled, align 4
  %a0_sc = load ptr, ptr %args, align 8
  %a1_sc_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_sc = load ptr, ptr %a1_sc_p, align 8
  %v0_sc = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sc)
  %v1_sc = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_sc)
  %sc_ok1 = icmp ne ptr %v0_sc, null
  %sc_ok2 = icmp ne ptr %v1_sc, null
  %sc_ok = and i1 %sc_ok1, %sc_ok2
  br i1 %sc_ok, label %bi_sc_do, label %ret_null

bi_sc_do:
  %s_ed2 = load i32, ptr @g_sym_edge, align 4
  %sc_e = call ptr @val_record_get_sym(ptr %v1_sc, i32 %s_ed2)
  %sc_miss = icmp eq ptr %sc_e, null
  br i1 %sc_miss, label %bi_ks_empty, label %bi_sc_loop_init

bi_sc_loop_init:
  %sc_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %sc_vec, i8 0, i64 24)
  %sc_lp = alloca i64, align 8
  %sc_arr = call ptr @val_set_to_array(ptr %arena, ptr %sc_e, ptr %sc_lp)
  %sc_len = load i64, ptr %sc_lp, align 8
  br label %bi_sc_loop

bi_sc_loop:
  %sci = phi i64 [ 0, %bi_sc_loop_init ], [ %scni, %bi_sc_next ]
  %scdone = icmp sge i64 %sci, %sc_len
  br i1 %scdone, label %bi_sc_done, label %bi_sc_body

bi_sc_body:
  %scs = getelementptr inbounds ptr, ptr %sc_arr, i64 %sci
  %sce = load ptr, ptr %scs, align 8
  %p_scd = getelementptr inbounds %Val, ptr %sce, i32 0, i32 5
  %scd = load ptr, ptr %p_scd, align 8
  %scu = load ptr, ptr %scd, align 8
  %sc_eq = call i32 @val_eq(ptr %scu, ptr %v0_sc)
  %sc_hit = icmp ne i32 %sc_eq, 0
  br i1 %sc_hit, label %bi_sc_push, label %bi_sc_next

bi_sc_push:
  %p_scv = getelementptr inbounds ptr, ptr %scd, i64 1
  %scv = load ptr, ptr %p_scv, align 8
  call void @ptrvec_push(ptr %arena, ptr %sc_vec, ptr %scv)
  br label %bi_sc_next

bi_sc_next:
  %scni = add i64 %sci, 1
  br label %bi_sc_loop

bi_sc_done:
  %sc_items = load ptr, ptr %sc_vec, align 8
  %p_sc_l = getelementptr inbounds %PtrVec, ptr %sc_vec, i32 0, i32 1
  %sc_l = load i64, ptr %p_sc_l, align 8
  %r_sc = call ptr @val_make_set(ptr %arena, ptr %sc_items, i64 %sc_l)
  ret ptr %r_sc

  ; --- Relations: IsReflexive(R, S) ---
bi_is_refl:
  store i32 1, ptr %out_handled, align 4
  %a0_rf = load ptr, ptr %args, align 8
  %a1_rf_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_rf = load ptr, ptr %a1_rf_p, align 8
  %v0_rf = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_rf)
  %v1_rf = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_rf)
  %rf_ok1 = icmp ne ptr %v0_rf, null
  %rf_ok2 = icmp ne ptr %v1_rf, null
  %rf_ok = and i1 %rf_ok1, %rf_ok2
  br i1 %rf_ok, label %bi_rf_do, label %ret_null

bi_rf_do:
  %rf_lp = alloca i64, align 8
  %rf_arr = call ptr @val_set_to_array(ptr %arena, ptr %v1_rf, ptr %rf_lp)
  %rf_len = load i64, ptr %rf_lp, align 8
  br label %bi_rf_loop

bi_rf_loop:
  %rfi = phi i64 [ 0, %bi_rf_do ], [ %rfni, %bi_rf_next ]
  %rfdone = icmp sge i64 %rfi, %rf_len
  br i1 %rfdone, label %bi_sb_true, label %bi_rf_body

bi_rf_body:
  %rfs = getelementptr inbounds ptr, ptr %rf_arr, i64 %rfi
  %rfx = load ptr, ptr %rfs, align 8
  %rfh = call i32 @eval_rel_holds(ptr %arena, ptr %v0_rf, ptr %rfx, ptr %rfx)
  %rf_b = icmp ne i32 %rfh, 0
  br i1 %rf_b, label %bi_rf_next, label %bi_sb_false

bi_rf_next:
  %rfni = add i64 %rfi, 1
  br label %bi_rf_loop

  ; --- Relations: IsSymmetric(R, S) ---
bi_is_sym:
  store i32 1, ptr %out_handled, align 4
  %a0_sy = load ptr, ptr %args, align 8
  %a1_sy_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_sy = load ptr, ptr %a1_sy_p, align 8
  %v0_sy = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_sy)
  %v1_sy = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_sy)
  %sy_ok1 = icmp ne ptr %v0_sy, null
  %sy_ok2 = icmp ne ptr %v1_sy, null
  %sy_ok = and i1 %sy_ok1, %sy_ok2
  br i1 %sy_ok, label %bi_sy_do, label %ret_null

bi_sy_do:
  %sy_lp = alloca i64, align 8
  %sy_arr = call ptr @val_set_to_array(ptr %arena, ptr %v1_sy, ptr %sy_lp)
  %sy_len = load i64, ptr %sy_lp, align 8
  br label %bi_sy_outer

bi_sy_outer:
  %syi = phi i64 [ 0, %bi_sy_do ], [ %syni, %bi_sy_onext ]
  %sydone = icmp sge i64 %syi, %sy_len
  br i1 %sydone, label %bi_sb_true, label %bi_sy_obody

bi_sy_obody:
  %sys1 = getelementptr inbounds ptr, ptr %sy_arr, i64 %syi
  %syx = load ptr, ptr %sys1, align 8
  br label %bi_sy_inner

bi_sy_inner:
  %syj = phi i64 [ 0, %bi_sy_obody ], [ %synj, %bi_sy_inext ]
  %syidone = icmp sge i64 %syj, %sy_len
  br i1 %syidone, label %bi_sy_onext, label %bi_sy_ibody

bi_sy_ibody:
  %sys2 = getelementptr inbounds ptr, ptr %sy_arr, i64 %syj
  %syy = load ptr, ptr %sys2, align 8
  %syh1 = call i32 @eval_rel_holds(ptr %arena, ptr %v0_sy, ptr %syx, ptr %syy)
  %sy_b1 = icmp ne i32 %syh1, 0
  br i1 %sy_b1, label %bi_sy_chk2, label %bi_sy_inext

bi_sy_chk2:
  %syh2 = call i32 @eval_rel_holds(ptr %arena, ptr %v0_sy, ptr %syy, ptr %syx)
  %sy_b2 = icmp ne i32 %syh2, 0
  br i1 %sy_b2, label %bi_sy_inext, label %bi_sb_false

bi_sy_inext:
  %synj = add i64 %syj, 1
  br label %bi_sy_inner

bi_sy_onext:
  %syni = add i64 %syi, 1
  br label %bi_sy_outer

  ; --- Relations: IsTransitive(R, S) ---
bi_is_trans:
  store i32 1, ptr %out_handled, align 4
  %a0_tr = load ptr, ptr %args, align 8
  %a1_tr_p = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_tr = load ptr, ptr %a1_tr_p, align 8
  %v0_tr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_tr)
  %v1_tr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_tr)
  %tr_ok1 = icmp ne ptr %v0_tr, null
  %tr_ok2 = icmp ne ptr %v1_tr, null
  %tr_ok = and i1 %tr_ok1, %tr_ok2
  br i1 %tr_ok, label %bi_tr_do, label %ret_null

bi_tr_do:
  %tr_lp = alloca i64, align 8
  %tr_arr = call ptr @val_set_to_array(ptr %arena, ptr %v1_tr, ptr %tr_lp)
  %tr_len = load i64, ptr %tr_lp, align 8
  br label %bi_tr_i

bi_tr_i:
  %tri = phi i64 [ 0, %bi_tr_do ], [ %trni, %bi_tr_inext ]
  %trdi = icmp sge i64 %tri, %tr_len
  br i1 %trdi, label %bi_sb_true, label %bi_tr_ibody

bi_tr_ibody:
  %trs1 = getelementptr inbounds ptr, ptr %tr_arr, i64 %tri
  %trx = load ptr, ptr %trs1, align 8
  br label %bi_tr_j

bi_tr_j:
  %trj = phi i64 [ 0, %bi_tr_ibody ], [ %trnj, %bi_tr_jnext ]
  %trdj = icmp sge i64 %trj, %tr_len
  br i1 %trdj, label %bi_tr_inext, label %bi_tr_jbody

bi_tr_jbody:
  %trs2 = getelementptr inbounds ptr, ptr %tr_arr, i64 %trj
  %try = load ptr, ptr %trs2, align 8
  %trh1 = call i32 @eval_rel_holds(ptr %arena, ptr %v0_tr, ptr %trx, ptr %try)
  %tr_b1 = icmp ne i32 %trh1, 0
  br i1 %tr_b1, label %bi_tr_k, label %bi_tr_jnext

bi_tr_k:
  %trk = phi i64 [ 0, %bi_tr_jbody ], [ %trnk, %bi_tr_knext ]
  %trdk = icmp sge i64 %trk, %tr_len
  br i1 %trdk, label %bi_tr_jnext, label %bi_tr_kbody

bi_tr_kbody:
  %trs3 = getelementptr inbounds ptr, ptr %tr_arr, i64 %trk
  %trz = load ptr, ptr %trs3, align 8
  %trh2 = call i32 @eval_rel_holds(ptr %arena, ptr %v0_tr, ptr %try, ptr %trz)
  %tr_b2 = icmp ne i32 %trh2, 0
  br i1 %tr_b2, label %bi_tr_chk3, label %bi_tr_knext

bi_tr_chk3:
  %trh3 = call i32 @eval_rel_holds(ptr %arena, ptr %v0_tr, ptr %trx, ptr %trz)
  %tr_b3 = icmp ne i32 %trh3, 0
  br i1 %tr_b3, label %bi_tr_knext, label %bi_sb_false

bi_tr_knext:
  %trnk = add i64 %trk, 1
  br label %bi_tr_k

bi_tr_jnext:
  %trnj = add i64 %trj, 1
  br label %bi_tr_j

bi_tr_inext:
  %trni = add i64 %tri, 1
  br label %bi_tr_i

  ; --- Bitwise: BitwiseAnd(a, b) / a & b ---
bi_band:
  store i32 1, ptr %out_handled, align 4
  %a0_bwa = load ptr, ptr %args, align 8
  %v0_bwa = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bwa)
  %e0_bwa = icmp eq ptr %v0_bwa, null
  br i1 %e0_bwa, label %ret_null, label %bi_bwa_1
bi_bwa_1:
  %ap1_bwa = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bwa = load ptr, ptr %ap1_bwa, align 8
  %v1_bwa = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bwa)
  %e1_bwa = icmp eq ptr %v1_bwa, null
  br i1 %e1_bwa, label %ret_null, label %bi_bwa_do
bi_bwa_do:
  %p0_bwa = getelementptr inbounds %Val, ptr %v0_bwa, i32 0, i32 3
  %i0_bwa = load i64, ptr %p0_bwa, align 8
  %p1_bwa = getelementptr inbounds %Val, ptr %v1_bwa, i32 0, i32 3
  %i1_bwa = load i64, ptr %p1_bwa, align 8
  %res_bwa = and i64 %i0_bwa, %i1_bwa
  %rv_bwa = call ptr @val_make_int(ptr %arena, i64 %res_bwa)
  ret ptr %rv_bwa

  ; --- Bitwise: BitwiseOr(a, b) / a | b ---
bi_bor:
  store i32 1, ptr %out_handled, align 4
  %a0_bo = load ptr, ptr %args, align 8
  %v0_bo = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bo)
  %e0_bo = icmp eq ptr %v0_bo, null
  br i1 %e0_bo, label %ret_null, label %bi_bo_1
bi_bo_1:
  %ap1_bo = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bo = load ptr, ptr %ap1_bo, align 8
  %v1_bo = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bo)
  %e1_bo = icmp eq ptr %v1_bo, null
  br i1 %e1_bo, label %ret_null, label %bi_bo_do
bi_bo_do:
  %p0_bo = getelementptr inbounds %Val, ptr %v0_bo, i32 0, i32 3
  %i0_bo = load i64, ptr %p0_bo, align 8
  %p1_bo = getelementptr inbounds %Val, ptr %v1_bo, i32 0, i32 3
  %i1_bo = load i64, ptr %p1_bo, align 8
  %res_bo = or i64 %i0_bo, %i1_bo
  %rv_bo = call ptr @val_make_int(ptr %arena, i64 %res_bo)
  ret ptr %rv_bo

  ; --- Bitwise: BitwiseXor(a, b) / a ^^ b ---
bi_bxor:
  store i32 1, ptr %out_handled, align 4
  %a0_bx = load ptr, ptr %args, align 8
  %v0_bx = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bx)
  %e0_bx = icmp eq ptr %v0_bx, null
  br i1 %e0_bx, label %ret_null, label %bi_bx_1
bi_bx_1:
  %ap1_bx = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bx = load ptr, ptr %ap1_bx, align 8
  %v1_bx = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bx)
  %e1_bx = icmp eq ptr %v1_bx, null
  br i1 %e1_bx, label %ret_null, label %bi_bx_do
bi_bx_do:
  %p0_bx = getelementptr inbounds %Val, ptr %v0_bx, i32 0, i32 3
  %i0_bx = load i64, ptr %p0_bx, align 8
  %p1_bx = getelementptr inbounds %Val, ptr %v1_bx, i32 0, i32 3
  %i1_bx = load i64, ptr %p1_bx, align 8
  %res_bx = xor i64 %i0_bx, %i1_bx
  %rv_bx = call ptr @val_make_int(ptr %arena, i64 %res_bx)
  ret ptr %rv_bx

  ; --- Bitwise: ShiftLeft(a, b) ---
bi_shl:
  store i32 1, ptr %out_handled, align 4
  %a0_bshl = load ptr, ptr %args, align 8
  %v0_bshl = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bshl)
  %e0_bshl = icmp eq ptr %v0_bshl, null
  br i1 %e0_bshl, label %ret_null, label %bi_bshl_1
bi_bshl_1:
  %ap1_bshl = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bshl = load ptr, ptr %ap1_bshl, align 8
  %v1_bshl = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bshl)
  %e1_bshl = icmp eq ptr %v1_bshl, null
  br i1 %e1_bshl, label %ret_null, label %bi_bshl_do
bi_bshl_do:
  %p0_bshl = getelementptr inbounds %Val, ptr %v0_bshl, i32 0, i32 3
  %i0_bshl = load i64, ptr %p0_bshl, align 8
  %p1_bshl = getelementptr inbounds %Val, ptr %v1_bshl, i32 0, i32 3
  %i1_bshl = load i64, ptr %p1_bshl, align 8
  %bshl_ok1 = icmp sge i64 %i1_bshl, 0
  %bshl_ok2 = icmp slt i64 %i1_bshl, 64
  %bshl_ok  = and i1 %bshl_ok1, %bshl_ok2
  %bshl_amt = select i1 %bshl_ok, i64 %i1_bshl, i64 0
  %bshl_raw = shl i64 %i0_bshl, %bshl_amt
  %res_bshl = select i1 %bshl_ok, i64 %bshl_raw, i64 0
  %rv_bshl = call ptr @val_make_int(ptr %arena, i64 %res_bshl)
  ret ptr %rv_bshl

  ; --- Bitwise: ShiftRight(a, b) ---
bi_shr:
  store i32 1, ptr %out_handled, align 4
  %a0_bshr = load ptr, ptr %args, align 8
  %v0_bshr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bshr)
  %e0_bshr = icmp eq ptr %v0_bshr, null
  br i1 %e0_bshr, label %ret_null, label %bi_bshr_1
bi_bshr_1:
  %ap1_bshr = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bshr = load ptr, ptr %ap1_bshr, align 8
  %v1_bshr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bshr)
  %e1_bshr = icmp eq ptr %v1_bshr, null
  br i1 %e1_bshr, label %ret_null, label %bi_bshr_do
bi_bshr_do:
  %p0_bshr = getelementptr inbounds %Val, ptr %v0_bshr, i32 0, i32 3
  %i0_bshr = load i64, ptr %p0_bshr, align 8
  %p1_bshr = getelementptr inbounds %Val, ptr %v1_bshr, i32 0, i32 3
  %i1_bshr = load i64, ptr %p1_bshr, align 8
  %bshr_ok1 = icmp sge i64 %i1_bshr, 0
  %bshr_ok2 = icmp slt i64 %i1_bshr, 64
  %bshr_ok  = and i1 %bshr_ok1, %bshr_ok2
  %bshr_amt = select i1 %bshr_ok, i64 %i1_bshr, i64 0
  %bshr_raw = ashr i64 %i0_bshr, %bshr_amt
  %bshr_hi  = ashr i64 %i0_bshr, 63
  %bshr_oob = select i1 %bshr_ok1, i64 %bshr_hi, i64 0
  %res_bshr = select i1 %bshr_ok, i64 %bshr_raw, i64 %bshr_oob
  %rv_bshr = call ptr @val_make_int(ptr %arena, i64 %res_bshr)
  ret ptr %rv_bshr

  ; --- Json: JsonSerialize(v) ---
bi_jser:
  store i32 1, ptr %out_handled, align 4
  %a0_js = load ptr, ptr %args, align 8
  %v0_js = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_js)
  %e0_js = icmp eq ptr %v0_js, null
  br i1 %e0_js, label %ret_null, label %bi_js_do
bi_js_do:
  %rv_js = call ptr @eval_json_serialize(ptr %arena, ptr %v0_js)
  ret ptr %rv_js

  ; --- Json: JsonDeserialize(s_or_path) ---
bi_jdeser:
  store i32 1, ptr %out_handled, align 4
  %a0_jd = load ptr, ptr %args, align 8
  %v0_jd = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_jd)
  %e0_jd = icmp eq ptr %v0_jd, null
  br i1 %e0_jd, label %ret_null, label %bi_jd_do
bi_jd_do:
  %rv_jd = call ptr @eval_json_deserialize(ptr %arena, ptr %v0_jd)
  ret ptr %rv_jd

  ; --- Json: ndJsonDeserialize(path) ---
bi_ndjdeser:
  store i32 1, ptr %out_handled, align 4
  %a0_nd = load ptr, ptr %args, align 8
  %v0_nd = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_nd)
  %e0_nd = icmp eq ptr %v0_nd, null
  br i1 %e0_nd, label %ret_null, label %bi_nd_do
bi_nd_do:
  %rv_nd = call ptr @eval_ndjson_deserialize(ptr %arena, ptr %v0_nd)
  ret ptr %rv_nd

  ; --- CSV: CSVRead(headers, delim, path) ---
bi_csvread:
  store i32 1, ptr %out_handled, align 4
  %a0_cr = load ptr, ptr %args, align 8
  %v0_cr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_cr)
  %e0_cr = icmp eq ptr %v0_cr, null
  br i1 %e0_cr, label %ret_null, label %bi_cr_1
bi_cr_1:
  %ap1_cr = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_cr = load ptr, ptr %ap1_cr, align 8
  %v1_cr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_cr)
  %e1_cr = icmp eq ptr %v1_cr, null
  br i1 %e1_cr, label %ret_null, label %bi_cr_2
bi_cr_2:
  %ap2_cr = getelementptr inbounds ptr, ptr %args, i64 2
  %a2_cr = load ptr, ptr %ap2_cr, align 8
  %v2_cr = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a2_cr)
  %e2_cr = icmp eq ptr %v2_cr, null
  br i1 %e2_cr, label %ret_null, label %bi_cr_do
bi_cr_do:
  %rv_cr = call ptr @eval_csv_read(ptr %arena, ptr %v0_cr, ptr %v1_cr, ptr %v2_cr)
  ret ptr %rv_cr

  ; --- TLCExt: TLCDefer(x) ---
bi_tlcdefer:
  store i32 1, ptr %out_handled, align 4
  %a0_td = load ptr, ptr %args, align 8
  %v0_td = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_td)
  ret ptr %v0_td

  ; --- TLCExt: AssertError(msg, expr) ---
bi_asserterr:
  store i32 1, ptr %out_handled, align 4
  %a0_ae = load ptr, ptr %args, align 8
  %v0_ae = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ae)
  %e0_ae = icmp eq ptr %v0_ae, null
  br i1 %e0_ae, label %ret_null, label %bi_ae_run
bi_ae_run:
  %ap1_ae = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_ae = load ptr, ptr %ap1_ae, align 8
  %old_sup = load i32, ptr @g_suppress_err, align 4
  %new_sup = add i32 %old_sup, 1
  store i32 %new_sup, ptr @g_suppress_err, align 4
  %v1_ae = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_ae)
  store i32 %old_sup, ptr @g_suppress_err, align 4
  %did_err = icmp eq ptr %v1_ae, null
  %ae_b = zext i1 %did_err to i64
  %rv_ae = call ptr @val_make_bool(ptr %arena, i64 %ae_b)
  ret ptr %rv_ae

  ; --- TLCExt: PickSuccessor(expr) ---
bi_picksucc:
  store i32 1, ptr %out_handled, align 4
  %a0_ps = load ptr, ptr %args, align 8
  %v0_ps = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_ps)
  ret ptr %v0_ps

  ; --- Bags: B1 (+) B2 ---
bi_bag_plus:
  store i32 1, ptr %out_handled, align 4
  %a0_bp = load ptr, ptr %args, align 8
  %v0_bp = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bp)
  %e0_bp = icmp eq ptr %v0_bp, null
  br i1 %e0_bp, label %ret_null, label %bi_bp_1
bi_bp_1:
  %ap1_bp = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bp = load ptr, ptr %ap1_bp, align 8
  %v1_bp = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bp)
  %e1_bp = icmp eq ptr %v1_bp, null
  br i1 %e1_bp, label %ret_null, label %bi_bp_do
bi_bp_do:
  %bp_t0 = load i32, ptr %v0_bp, align 4
  %bp_t1 = load i32, ptr %v1_bp, align 4
  %bp_lo0 = icmp sge i32 %bp_t0, 5
  %bp_hi0 = icmp sle i32 %bp_t0, 7
  %bp_lo1 = icmp sge i32 %bp_t1, 5
  %bp_hi1 = icmp sle i32 %bp_t1, 7
  %bp_f0 = and i1 %bp_lo0, %bp_hi0
  %bp_f1 = and i1 %bp_lo1, %bp_hi1
  %bp_fn = and i1 %bp_f0, %bp_f1
  br i1 %bp_fn, label %bi_bp_go, label %bi_type_err
bi_bp_go:
  %bp_kv = alloca %KVVec, align 8
  store ptr null, ptr %bp_kv, align 8
  %bp_kvl = getelementptr inbounds %KVVec, ptr %bp_kv, i32 0, i32 1
  store i64 0, ptr %bp_kvl, align 8
  %bp_kvc = getelementptr inbounds %KVVec, ptr %bp_kv, i32 0, i32 2
  store i64 0, ptr %bp_kvc, align 8
  %p_bp1l = getelementptr inbounds %Val, ptr %v0_bp, i32 0, i32 3
  %bp1l = load i64, ptr %p_bp1l, align 8
  %p_bp1d = getelementptr inbounds %Val, ptr %v0_bp, i32 0, i32 5
  %bp1d = load ptr, ptr %p_bp1d, align 8
  br label %bi_bp_l1
bi_bp_l1:
  %bpi = phi i64 [ 0, %bi_bp_go ], [ %bpni, %bi_bp_l1n ]
  %bpd1 = icmp sge i64 %bpi, %bp1l
  br i1 %bpd1, label %bi_bp_l2_init, label %bi_bp_l1b
bi_bp_l1b:
  %bpe1 = getelementptr inbounds %KVEntry, ptr %bp1d, i64 %bpi
  %bpk1 = load ptr, ptr %bpe1, align 8
  %bpvp1 = getelementptr inbounds %KVEntry, ptr %bpe1, i32 0, i32 1
  %bpv1 = load ptr, ptr %bpvp1, align 8
  %p_bpc1 = getelementptr inbounds %Val, ptr %bpv1, i32 0, i32 3
  %bpc1 = load i64, ptr %p_bpc1, align 8
  %bp_o = call ptr @val_func_apply(ptr %v1_bp, ptr %bpk1)
  %bp_has = icmp ne ptr %bp_o, null
  br i1 %bp_has, label %bi_bp_add, label %bi_bp_keep1
bi_bp_add:
  %p_bpc2 = getelementptr inbounds %Val, ptr %bp_o, i32 0, i32 3
  %bpc2 = load i64, ptr %p_bpc2, align 8
  %bpsum = add i64 %bpc1, %bpc2
  %bpnv = call ptr @val_make_int(ptr %arena, i64 %bpsum)
  call void @kvvec_push(ptr %arena, ptr %bp_kv, ptr %bpk1, ptr %bpnv)
  br label %bi_bp_l1n
bi_bp_keep1:
  call void @kvvec_push(ptr %arena, ptr %bp_kv, ptr %bpk1, ptr %bpv1)
  br label %bi_bp_l1n
bi_bp_l1n:
  %bpni = add i64 %bpi, 1
  br label %bi_bp_l1
bi_bp_l2_init:
  %p_bp2l = getelementptr inbounds %Val, ptr %v1_bp, i32 0, i32 3
  %bp2l = load i64, ptr %p_bp2l, align 8
  %p_bp2d = getelementptr inbounds %Val, ptr %v1_bp, i32 0, i32 5
  %bp2d = load ptr, ptr %p_bp2d, align 8
  br label %bi_bp_l2
bi_bp_l2:
  %bpj = phi i64 [ 0, %bi_bp_l2_init ], [ %bpnj, %bi_bp_l2n ]
  %bpd2 = icmp sge i64 %bpj, %bp2l
  br i1 %bpd2, label %bi_bp_done, label %bi_bp_l2b
bi_bp_l2b:
  %bpe2 = getelementptr inbounds %KVEntry, ptr %bp2d, i64 %bpj
  %bpk2 = load ptr, ptr %bpe2, align 8
  %bp_in1 = call ptr @val_func_apply(ptr %v0_bp, ptr %bpk2)
  %bp_miss1 = icmp eq ptr %bp_in1, null
  br i1 %bp_miss1, label %bi_bp_push2, label %bi_bp_l2n
bi_bp_push2:
  %bpvp2 = getelementptr inbounds %KVEntry, ptr %bpe2, i32 0, i32 1
  %bpv2 = load ptr, ptr %bpvp2, align 8
  call void @kvvec_push(ptr %arena, ptr %bp_kv, ptr %bpk2, ptr %bpv2)
  br label %bi_bp_l2n
bi_bp_l2n:
  %bpnj = add i64 %bpj, 1
  br label %bi_bp_l2
bi_bp_done:
  %bp_items = load ptr, ptr %bp_kv, align 8
  %bp_len = load i64, ptr %bp_kvl, align 8
  %rv_bp = call ptr @val_make_func(ptr %arena, ptr %bp_items, i64 %bp_len)
  ret ptr %rv_bp

  ; --- Bags: B1 (-) B2 ---
bi_bag_minus:
  store i32 1, ptr %out_handled, align 4
  %a0_bm = load ptr, ptr %args, align 8
  %v0_bm = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a0_bm)
  %e0_bm = icmp eq ptr %v0_bm, null
  br i1 %e0_bm, label %ret_null, label %bi_bm_1
bi_bm_1:
  %ap1_bm = getelementptr inbounds ptr, ptr %args, i64 1
  %a1_bm = load ptr, ptr %ap1_bm, align 8
  %v1_bm = call ptr @eval_expr(ptr %arena, ptr %env, ptr %a1_bm)
  %e1_bm = icmp eq ptr %v1_bm, null
  br i1 %e1_bm, label %ret_null, label %bi_bm_do
bi_bm_do:
  %bm_t0 = load i32, ptr %v0_bm, align 4
  %bm_t1 = load i32, ptr %v1_bm, align 4
  %bm_lo0 = icmp sge i32 %bm_t0, 5
  %bm_hi0 = icmp sle i32 %bm_t0, 7
  %bm_lo1 = icmp sge i32 %bm_t1, 5
  %bm_hi1 = icmp sle i32 %bm_t1, 7
  %bm_f0 = and i1 %bm_lo0, %bm_hi0
  %bm_f1 = and i1 %bm_lo1, %bm_hi1
  %bm_fn = and i1 %bm_f0, %bm_f1
  br i1 %bm_fn, label %bi_bm_go, label %bi_type_err
bi_bm_go:
  %bm_kv = alloca %KVVec, align 8
  store ptr null, ptr %bm_kv, align 8
  %bm_kvl = getelementptr inbounds %KVVec, ptr %bm_kv, i32 0, i32 1
  store i64 0, ptr %bm_kvl, align 8
  %bm_kvc = getelementptr inbounds %KVVec, ptr %bm_kv, i32 0, i32 2
  store i64 0, ptr %bm_kvc, align 8
  %p_bm1l = getelementptr inbounds %Val, ptr %v0_bm, i32 0, i32 3
  %bm1l = load i64, ptr %p_bm1l, align 8
  %p_bm1d = getelementptr inbounds %Val, ptr %v0_bm, i32 0, i32 5
  %bm1d = load ptr, ptr %p_bm1d, align 8
  br label %bi_bm_loop
bi_bm_loop:
  %bmi = phi i64 [ 0, %bi_bm_go ], [ %bmni, %bi_bm_next ]
  %bmd = icmp sge i64 %bmi, %bm1l
  br i1 %bmd, label %bi_bm_done, label %bi_bm_body
bi_bm_body:
  %bme1 = getelementptr inbounds %KVEntry, ptr %bm1d, i64 %bmi
  %bmk1 = load ptr, ptr %bme1, align 8
  %bmvp1 = getelementptr inbounds %KVEntry, ptr %bme1, i32 0, i32 1
  %bmv1 = load ptr, ptr %bmvp1, align 8
  %p_bmc1 = getelementptr inbounds %Val, ptr %bmv1, i32 0, i32 3
  %bmc1 = load i64, ptr %p_bmc1, align 8
  %bm_o = call ptr @val_func_apply(ptr %v1_bm, ptr %bmk1)
  %bm_has = icmp ne ptr %bm_o, null
  br i1 %bm_has, label %bi_bm_sub, label %bi_bm_keep
bi_bm_sub:
  %p_bmc2 = getelementptr inbounds %Val, ptr %bm_o, i32 0, i32 3
  %bmc2 = load i64, ptr %p_bmc2, align 8
  %bmdiff = sub i64 %bmc1, %bmc2
  %bm_pos = icmp sgt i64 %bmdiff, 0
  br i1 %bm_pos, label %bi_bm_pushd, label %bi_bm_next
bi_bm_pushd:
  %bmnv = call ptr @val_make_int(ptr %arena, i64 %bmdiff)
  call void @kvvec_push(ptr %arena, ptr %bm_kv, ptr %bmk1, ptr %bmnv)
  br label %bi_bm_next
bi_bm_keep:
  call void @kvvec_push(ptr %arena, ptr %bm_kv, ptr %bmk1, ptr %bmv1)
  br label %bi_bm_next
bi_bm_next:
  %bmni = add i64 %bmi, 1
  br label %bi_bm_loop
bi_bm_done:
  %bm_items = load ptr, ptr %bm_kv, align 8
  %bm_len = load i64, ptr %bm_kvl, align 8
  %rv_bm = call ptr @val_make_func(ptr %arena, ptr %bm_items, i64 %bm_len)
  ret ptr %rv_bm

  ; --- SVG: SVGElem(name, attrs, children, innerText) ---
bi_svg_elem:
  store i32 1, ptr %out_handled, align 4
  %se_a0 = load ptr, ptr %args, align 8
  %se_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %se_a1 = load ptr, ptr %se_p1, align 8
  %se_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %se_a2 = load ptr, ptr %se_p2, align 8
  %se_p3 = getelementptr inbounds ptr, ptr %args, i64 3
  %se_a3 = load ptr, ptr %se_p3, align 8
  %se_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %se_a0)
  %se_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %se_a1)
  %se_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %se_a2)
  %se_v3 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %se_a3)
  %se_ok0 = icmp ne ptr %se_v0, null
  %se_ok1 = icmp ne ptr %se_v1, null
  %se_ok2 = icmp ne ptr %se_v2, null
  %se_ok3 = icmp ne ptr %se_v3, null
  %se_ok01 = and i1 %se_ok0, %se_ok1
  %se_ok23 = and i1 %se_ok2, %se_ok3
  %se_ok = and i1 %se_ok01, %se_ok23
  br i1 %se_ok, label %bi_se_do, label %ret_null
bi_se_do:
  %rv_se = call ptr @eval_svg_make_elem(ptr %arena, ptr %se_v0, ptr %se_v1, ptr %se_v2, ptr %se_v3)
  ret ptr %rv_se

  ; --- SVG: SVGElemToString(elem) ---
bi_svg_tostr:
  store i32 1, ptr %out_handled, align 4
  %sts_a0 = load ptr, ptr %args, align 8
  %sts_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sts_a0)
  %sts_n = icmp eq ptr %sts_v0, null
  br i1 %sts_n, label %ret_null, label %bi_sts_do
bi_sts_do:
  %rv_sts = call ptr @eval_svg_to_string(ptr %arena, ptr %sts_v0)
  ret ptr %rv_sts

  ; --- SVG: Rect(x, y, w, h, attrs) ---
bi_svg_rect:
  store i32 1, ptr %out_handled, align 4
  %sr_a0 = load ptr, ptr %args, align 8
  %sr_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %sr_a1 = load ptr, ptr %sr_p1, align 8
  %sr_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %sr_a2 = load ptr, ptr %sr_p2, align 8
  %sr_p3 = getelementptr inbounds ptr, ptr %args, i64 3
  %sr_a3 = load ptr, ptr %sr_p3, align 8
  %sr_p4 = getelementptr inbounds ptr, ptr %args, i64 4
  %sr_a4 = load ptr, ptr %sr_p4, align 8
  %sr_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sr_a0)
  %sr_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sr_a1)
  %sr_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sr_a2)
  %sr_v3 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sr_a3)
  %sr_v4 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sr_a4)
  %sr_ok0 = icmp ne ptr %sr_v0, null
  %sr_ok1 = icmp ne ptr %sr_v1, null
  %sr_ok2 = icmp ne ptr %sr_v2, null
  %sr_ok3 = icmp ne ptr %sr_v3, null
  %sr_ok4 = icmp ne ptr %sr_v4, null
  %sr_a = and i1 %sr_ok0, %sr_ok1
  %sr_b = and i1 %sr_ok2, %sr_ok3
  %sr_ab = and i1 %sr_a, %sr_b
  %sr_ok = and i1 %sr_ab, %sr_ok4
  br i1 %sr_ok, label %bi_sr_do, label %ret_null
bi_sr_do:
  %sr_kvs = alloca [4 x %KVEntry], align 8
  %sr_sx = load i32, ptr @g_sym_f_x, align 4
  %sr_sy = load i32, ptr @g_sym_f_y, align 4
  %sr_sw = load i32, ptr @g_sym_f_width, align 4
  %sr_sh = load i32, ptr @g_sym_f_height, align 4
  %sr_kx = call ptr @val_make_str(ptr %arena, i32 %sr_sx)
  %sr_ky = call ptr @val_make_str(ptr %arena, i32 %sr_sy)
  %sr_kw = call ptr @val_make_str(ptr %arena, i32 %sr_sw)
  %sr_kh = call ptr @val_make_str(ptr %arena, i32 %sr_sh)
  %sr_e0 = getelementptr inbounds [4 x %KVEntry], ptr %sr_kvs, i64 0, i64 0
  store ptr %sr_kx, ptr %sr_e0, align 8
  %sr_e0v = getelementptr inbounds %KVEntry, ptr %sr_e0, i32 0, i32 1
  store ptr %sr_v0, ptr %sr_e0v, align 8
  %sr_e1 = getelementptr inbounds [4 x %KVEntry], ptr %sr_kvs, i64 0, i64 1
  store ptr %sr_ky, ptr %sr_e1, align 8
  %sr_e1v = getelementptr inbounds %KVEntry, ptr %sr_e1, i32 0, i32 1
  store ptr %sr_v1, ptr %sr_e1v, align 8
  %sr_e2 = getelementptr inbounds [4 x %KVEntry], ptr %sr_kvs, i64 0, i64 2
  store ptr %sr_kw, ptr %sr_e2, align 8
  %sr_e2v = getelementptr inbounds %KVEntry, ptr %sr_e2, i32 0, i32 1
  store ptr %sr_v2, ptr %sr_e2v, align 8
  %sr_e3 = getelementptr inbounds [4 x %KVEntry], ptr %sr_kvs, i64 0, i64 3
  store ptr %sr_kh, ptr %sr_e3, align 8
  %sr_e3v = getelementptr inbounds %KVEntry, ptr %sr_e3, i32 0, i32 1
  store ptr %sr_v3, ptr %sr_e3v, align 8
  %sr_base = call ptr @val_make_record(ptr %arena, ptr %sr_kvs, i64 4)
  %sr_attrs = call ptr @eval_func_merge(ptr %arena, ptr %sr_base, ptr %sr_v4)
  %sr_ns = load i32, ptr @g_sym_f_rect, align 4
  %sr_nv = call ptr @val_make_str(ptr %arena, i32 %sr_ns)
  %sr_ch = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %sr_es = load i32, ptr @g_sym_empty_str, align 4
  %sr_tv = call ptr @val_make_str(ptr %arena, i32 %sr_es)
  %rv_srect = call ptr @eval_svg_make_elem(ptr %arena, ptr %sr_nv, ptr %sr_attrs, ptr %sr_ch, ptr %sr_tv)
  ret ptr %rv_srect

  ; --- SVG: Circle(cx, cy, r, attrs) ---
bi_svg_circle:
  store i32 1, ptr %out_handled, align 4
  %scir_a0 = load ptr, ptr %args, align 8
  %scir_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %scir_a1 = load ptr, ptr %scir_p1, align 8
  %scir_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %scir_a2 = load ptr, ptr %scir_p2, align 8
  %scir_p3 = getelementptr inbounds ptr, ptr %args, i64 3
  %scir_a3 = load ptr, ptr %scir_p3, align 8
  %scir_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %scir_a0)
  %scir_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %scir_a1)
  %scir_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %scir_a2)
  %scir_v3 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %scir_a3)
  %scir_ok0 = icmp ne ptr %scir_v0, null
  %scir_ok1 = icmp ne ptr %scir_v1, null
  %scir_ok2 = icmp ne ptr %scir_v2, null
  %scir_ok3 = icmp ne ptr %scir_v3, null
  %scir_a = and i1 %scir_ok0, %scir_ok1
  %scir_b = and i1 %scir_ok2, %scir_ok3
  %scir_ok = and i1 %scir_a, %scir_b
  br i1 %scir_ok, label %bi_scir_do, label %ret_null
bi_scir_do:
  %scir_kvs = alloca [3 x %KVEntry], align 8
  %scir_s0 = load i32, ptr @g_sym_f_cx, align 4
  %scir_s1 = load i32, ptr @g_sym_f_cy, align 4
  %scir_s2 = load i32, ptr @g_sym_f_r, align 4
  %scir_k0 = call ptr @val_make_str(ptr %arena, i32 %scir_s0)
  %scir_k1 = call ptr @val_make_str(ptr %arena, i32 %scir_s1)
  %scir_k2 = call ptr @val_make_str(ptr %arena, i32 %scir_s2)
  %scir_e0 = getelementptr inbounds [3 x %KVEntry], ptr %scir_kvs, i64 0, i64 0
  store ptr %scir_k0, ptr %scir_e0, align 8
  %scir_e0v = getelementptr inbounds %KVEntry, ptr %scir_e0, i32 0, i32 1
  store ptr %scir_v0, ptr %scir_e0v, align 8
  %scir_e1 = getelementptr inbounds [3 x %KVEntry], ptr %scir_kvs, i64 0, i64 1
  store ptr %scir_k1, ptr %scir_e1, align 8
  %scir_e1v = getelementptr inbounds %KVEntry, ptr %scir_e1, i32 0, i32 1
  store ptr %scir_v1, ptr %scir_e1v, align 8
  %scir_e2 = getelementptr inbounds [3 x %KVEntry], ptr %scir_kvs, i64 0, i64 2
  store ptr %scir_k2, ptr %scir_e2, align 8
  %scir_e2v = getelementptr inbounds %KVEntry, ptr %scir_e2, i32 0, i32 1
  store ptr %scir_v2, ptr %scir_e2v, align 8
  %scir_base = call ptr @val_make_record(ptr %arena, ptr %scir_kvs, i64 3)
  %scir_attrs = call ptr @eval_func_merge(ptr %arena, ptr %scir_base, ptr %scir_v3)
  %scir_ns = load i32, ptr @g_sym_f_circle, align 4
  %scir_nv = call ptr @val_make_str(ptr %arena, i32 %scir_ns)
  %scir_ch = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %scir_es = load i32, ptr @g_sym_empty_str, align 4
  %scir_tv = call ptr @val_make_str(ptr %arena, i32 %scir_es)
  %rv_scirc = call ptr @eval_svg_make_elem(ptr %arena, ptr %scir_nv, ptr %scir_attrs, ptr %scir_ch, ptr %scir_tv)
  ret ptr %rv_scirc

  ; --- SVG: Line(x1, y1, x2, y2, attrs) ---
bi_svg_line:
  store i32 1, ptr %out_handled, align 4
  %sli_a0 = load ptr, ptr %args, align 8
  %sli_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %sli_a1 = load ptr, ptr %sli_p1, align 8
  %sli_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %sli_a2 = load ptr, ptr %sli_p2, align 8
  %sli_p3 = getelementptr inbounds ptr, ptr %args, i64 3
  %sli_a3 = load ptr, ptr %sli_p3, align 8
  %sli_p4 = getelementptr inbounds ptr, ptr %args, i64 4
  %sli_a4 = load ptr, ptr %sli_p4, align 8
  %sli_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sli_a0)
  %sli_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sli_a1)
  %sli_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sli_a2)
  %sli_v3 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sli_a3)
  %sli_v4 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sli_a4)
  %sli_ok0 = icmp ne ptr %sli_v0, null
  %sli_ok1 = icmp ne ptr %sli_v1, null
  %sli_ok2 = icmp ne ptr %sli_v2, null
  %sli_ok3 = icmp ne ptr %sli_v3, null
  %sli_ok4 = icmp ne ptr %sli_v4, null
  %sli_a = and i1 %sli_ok0, %sli_ok1
  %sli_b = and i1 %sli_ok2, %sli_ok3
  %sli_ab = and i1 %sli_a, %sli_b
  %sli_ok = and i1 %sli_ab, %sli_ok4
  br i1 %sli_ok, label %bi_sli_do, label %ret_null
bi_sli_do:
  %sli_kvs = alloca [4 x %KVEntry], align 8
  %sli_s0 = load i32, ptr @g_sym_f_x1, align 4
  %sli_s1 = load i32, ptr @g_sym_f_y1, align 4
  %sli_s2 = load i32, ptr @g_sym_f_x2, align 4
  %sli_s3 = load i32, ptr @g_sym_f_y2, align 4
  %sli_k0 = call ptr @val_make_str(ptr %arena, i32 %sli_s0)
  %sli_k1 = call ptr @val_make_str(ptr %arena, i32 %sli_s1)
  %sli_k2 = call ptr @val_make_str(ptr %arena, i32 %sli_s2)
  %sli_k3 = call ptr @val_make_str(ptr %arena, i32 %sli_s3)
  %sli_e0 = getelementptr inbounds [4 x %KVEntry], ptr %sli_kvs, i64 0, i64 0
  store ptr %sli_k0, ptr %sli_e0, align 8
  %sli_e0v = getelementptr inbounds %KVEntry, ptr %sli_e0, i32 0, i32 1
  store ptr %sli_v0, ptr %sli_e0v, align 8
  %sli_e1 = getelementptr inbounds [4 x %KVEntry], ptr %sli_kvs, i64 0, i64 1
  store ptr %sli_k1, ptr %sli_e1, align 8
  %sli_e1v = getelementptr inbounds %KVEntry, ptr %sli_e1, i32 0, i32 1
  store ptr %sli_v1, ptr %sli_e1v, align 8
  %sli_e2 = getelementptr inbounds [4 x %KVEntry], ptr %sli_kvs, i64 0, i64 2
  store ptr %sli_k2, ptr %sli_e2, align 8
  %sli_e2v = getelementptr inbounds %KVEntry, ptr %sli_e2, i32 0, i32 1
  store ptr %sli_v2, ptr %sli_e2v, align 8
  %sli_e3 = getelementptr inbounds [4 x %KVEntry], ptr %sli_kvs, i64 0, i64 3
  store ptr %sli_k3, ptr %sli_e3, align 8
  %sli_e3v = getelementptr inbounds %KVEntry, ptr %sli_e3, i32 0, i32 1
  store ptr %sli_v3, ptr %sli_e3v, align 8
  %sli_base = call ptr @val_make_record(ptr %arena, ptr %sli_kvs, i64 4)
  %sli_attrs = call ptr @eval_func_merge(ptr %arena, ptr %sli_base, ptr %sli_v4)
  %sli_ns = load i32, ptr @g_sym_f_line, align 4
  %sli_nv = call ptr @val_make_str(ptr %arena, i32 %sli_ns)
  %sli_ch = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %sli_es = load i32, ptr @g_sym_empty_str, align 4
  %sli_tv = call ptr @val_make_str(ptr %arena, i32 %sli_es)
  %rv_sline = call ptr @eval_svg_make_elem(ptr %arena, ptr %sli_nv, ptr %sli_attrs, ptr %sli_ch, ptr %sli_tv)
  ret ptr %rv_sline

  ; --- SVG: Text(x, y, text, attrs) ---
bi_svg_text:
  store i32 1, ptr %out_handled, align 4
  %stx_a0 = load ptr, ptr %args, align 8
  %stx_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %stx_a1 = load ptr, ptr %stx_p1, align 8
  %stx_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %stx_a2 = load ptr, ptr %stx_p2, align 8
  %stx_p3 = getelementptr inbounds ptr, ptr %args, i64 3
  %stx_a3 = load ptr, ptr %stx_p3, align 8
  %stx_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %stx_a0)
  %stx_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %stx_a1)
  %stx_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %stx_a2)
  %stx_v3 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %stx_a3)
  %stx_ok0 = icmp ne ptr %stx_v0, null
  %stx_ok1 = icmp ne ptr %stx_v1, null
  %stx_ok2 = icmp ne ptr %stx_v2, null
  %stx_ok3 = icmp ne ptr %stx_v3, null
  %stx_a = and i1 %stx_ok0, %stx_ok1
  %stx_b = and i1 %stx_ok2, %stx_ok3
  %stx_ok = and i1 %stx_a, %stx_b
  br i1 %stx_ok, label %bi_stx_do, label %ret_null
bi_stx_do:
  %stx_kvs = alloca [2 x %KVEntry], align 8
  %stx_s0 = load i32, ptr @g_sym_f_x, align 4
  %stx_s1 = load i32, ptr @g_sym_f_y, align 4
  %stx_k0 = call ptr @val_make_str(ptr %arena, i32 %stx_s0)
  %stx_k1 = call ptr @val_make_str(ptr %arena, i32 %stx_s1)
  %stx_e0 = getelementptr inbounds [2 x %KVEntry], ptr %stx_kvs, i64 0, i64 0
  store ptr %stx_k0, ptr %stx_e0, align 8
  %stx_e0v = getelementptr inbounds %KVEntry, ptr %stx_e0, i32 0, i32 1
  store ptr %stx_v0, ptr %stx_e0v, align 8
  %stx_e1 = getelementptr inbounds [2 x %KVEntry], ptr %stx_kvs, i64 0, i64 1
  store ptr %stx_k1, ptr %stx_e1, align 8
  %stx_e1v = getelementptr inbounds %KVEntry, ptr %stx_e1, i32 0, i32 1
  store ptr %stx_v1, ptr %stx_e1v, align 8
  %stx_base = call ptr @val_make_record(ptr %arena, ptr %stx_kvs, i64 2)
  %stx_attrs = call ptr @eval_func_merge(ptr %arena, ptr %stx_base, ptr %stx_v3)
  %stx_ns = load i32, ptr @g_sym_f_text, align 4
  %stx_nv = call ptr @val_make_str(ptr %arena, i32 %stx_ns)
  %stx_ch = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  %rv_stext = call ptr @eval_svg_make_elem(ptr %arena, ptr %stx_nv, ptr %stx_attrs, ptr %stx_ch, ptr %stx_v2)
  ret ptr %rv_stext

  ; --- SVG: Group(children, attrs) ---
bi_svg_group:
  store i32 1, ptr %out_handled, align 4
  %sg_a0 = load ptr, ptr %args, align 8
  %sg_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %sg_a1 = load ptr, ptr %sg_p1, align 8
  %sg_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sg_a0)
  %sg_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sg_a1)
  %sg_ok0 = icmp ne ptr %sg_v0, null
  %sg_ok1 = icmp ne ptr %sg_v1, null
  %sg_ok = and i1 %sg_ok0, %sg_ok1
  br i1 %sg_ok, label %bi_sg_do, label %ret_null
bi_sg_do:
  %sg_ns = load i32, ptr @g_sym_f_g, align 4
  %sg_nv = call ptr @val_make_str(ptr %arena, i32 %sg_ns)
  %sg_es = load i32, ptr @g_sym_empty_str, align 4
  %sg_tv = call ptr @val_make_str(ptr %arena, i32 %sg_es)
  %rv_sgrp = call ptr @eval_svg_make_elem(ptr %arena, ptr %sg_nv, ptr %sg_v1, ptr %sg_v0, ptr %sg_tv)
  ret ptr %rv_sgrp

  ; --- Statistics: Mean(s) ---
bi_mean:
  store i32 1, ptr %out_handled, align 4
  %mean_a0 = load ptr, ptr %args, align 8
  %mean_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %mean_a0)
  %mean_n = icmp eq ptr %mean_v0, null
  br i1 %mean_n, label %ret_null, label %bi_mean_prep
bi_mean_prep:
  %mean_sq = call ptr @val_as_seq(ptr %arena, ptr %mean_v0)
  %mean_is_seq = icmp ne ptr %mean_sq, null
  br i1 %mean_is_seq, label %bi_mean_seq, label %bi_mean_set
bi_mean_seq:
  %p_mnsl = getelementptr inbounds %Val, ptr %mean_sq, i32 0, i32 3
  %mnsl = load i64, ptr %p_mnsl, align 8
  %p_mnsd = getelementptr inbounds %Val, ptr %mean_sq, i32 0, i32 5
  %mnsd = load ptr, ptr %p_mnsd, align 8
  br label %bi_mean_go
bi_mean_set:
  %mean_slp = alloca i64, align 8
  %mean_sarr = call ptr @val_set_to_array(ptr %arena, ptr %mean_v0, ptr %mean_slp)
  %mean_slen = load i64, ptr %mean_slp, align 8
  %mean_sbad = icmp slt i64 %mean_slen, 0
  br i1 %mean_sbad, label %bi_mean_err, label %bi_mean_go
bi_mean_err:
  %mean_ist = icmp eq i64 %mean_slen, -1
  br i1 %mean_ist, label %bi_type_err, label %bi_inf_err
bi_mean_go:
  %mean_arr = phi ptr [ %mnsd, %bi_mean_seq ], [ %mean_sarr, %bi_mean_set ]
  %mean_cnt = phi i64 [ %mnsl, %bi_mean_seq ], [ %mean_slen, %bi_mean_set ]
  %mean_emp = icmp sle i64 %mean_cnt, 0
  br i1 %mean_emp, label %bi_mean_zero, label %bi_mean_loop
bi_mean_zero:
  %rv_mnz = call ptr @val_make_int(ptr %arena, i64 0)
  ret ptr %rv_mnz
bi_mean_loop:
  %mni = phi i64 [ 0, %bi_mean_go ], [ %mnni, %bi_mean_step ]
  %mnsum = phi i64 [ 0, %bi_mean_go ], [ %mnsum2, %bi_mean_step ]
  %mndone = icmp sge i64 %mni, %mean_cnt
  br i1 %mndone, label %bi_mean_ret, label %bi_mean_step
bi_mean_step:
  %mnslot = getelementptr inbounds ptr, ptr %mean_arr, i64 %mni
  %mnel = load ptr, ptr %mnslot, align 8
  %p_mna = getelementptr inbounds %Val, ptr %mnel, i32 0, i32 3
  %mna = load i64, ptr %p_mna, align 8
  %mnsum2 = add i64 %mnsum, %mna
  %mnni = add i64 %mni, 1
  br label %bi_mean_loop
bi_mean_ret:
  %mean_q = call i64 @tla_div(i64 %mnsum, i64 %mean_cnt)
  %rv_mean = call ptr @val_make_int(ptr %arena, i64 %mean_q)
  ret ptr %rv_mean

  ; --- Statistics: Variance(s) ---
bi_variance:
  store i32 1, ptr %out_handled, align 4
  %vr_a0 = load ptr, ptr %args, align 8
  %vr_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %vr_a0)
  %vr_n = icmp eq ptr %vr_v0, null
  br i1 %vr_n, label %ret_null, label %bi_vr_prep
bi_vr_prep:
  %vr_sq = call ptr @val_as_seq(ptr %arena, ptr %vr_v0)
  %vr_is_seq = icmp ne ptr %vr_sq, null
  br i1 %vr_is_seq, label %bi_vr_seq, label %bi_vr_set
bi_vr_seq:
  %p_vrsl = getelementptr inbounds %Val, ptr %vr_sq, i32 0, i32 3
  %vrsl = load i64, ptr %p_vrsl, align 8
  %p_vrsd = getelementptr inbounds %Val, ptr %vr_sq, i32 0, i32 5
  %vrsd = load ptr, ptr %p_vrsd, align 8
  br label %bi_vr_go
bi_vr_set:
  %vr_slp = alloca i64, align 8
  %vr_sarr = call ptr @val_set_to_array(ptr %arena, ptr %vr_v0, ptr %vr_slp)
  %vr_slen = load i64, ptr %vr_slp, align 8
  %vr_sbad = icmp slt i64 %vr_slen, 0
  br i1 %vr_sbad, label %bi_vr_err, label %bi_vr_go
bi_vr_err:
  %vr_ist = icmp eq i64 %vr_slen, -1
  br i1 %vr_ist, label %bi_type_err, label %bi_inf_err
bi_vr_go:
  %vr_arr = phi ptr [ %vrsd, %bi_vr_seq ], [ %vr_sarr, %bi_vr_set ]
  %vr_cnt = phi i64 [ %vrsl, %bi_vr_seq ], [ %vr_slen, %bi_vr_set ]
  %vr_emp = icmp sle i64 %vr_cnt, 0
  br i1 %vr_emp, label %bi_mean_zero, label %bi_vr_l1
bi_vr_l1:
  %vri = phi i64 [ 0, %bi_vr_go ], [ %vrni, %bi_vr_s1 ]
  %vrsum = phi i64 [ 0, %bi_vr_go ], [ %vrsum2, %bi_vr_s1 ]
  %vrd1 = icmp sge i64 %vri, %vr_cnt
  br i1 %vrd1, label %bi_vr_mean, label %bi_vr_s1
bi_vr_s1:
  %vrsl1 = getelementptr inbounds ptr, ptr %vr_arr, i64 %vri
  %vrel1 = load ptr, ptr %vrsl1, align 8
  %p_vra1 = getelementptr inbounds %Val, ptr %vrel1, i32 0, i32 3
  %vra1 = load i64, ptr %p_vra1, align 8
  %vrsum2 = add i64 %vrsum, %vra1
  %vrni = add i64 %vri, 1
  br label %bi_vr_l1
bi_vr_mean:
  %vr_mu = call i64 @tla_div(i64 %vrsum, i64 %vr_cnt)
  br label %bi_vr_l2
bi_vr_l2:
  %vrj = phi i64 [ 0, %bi_vr_mean ], [ %vrnj, %bi_vr_s2 ]
  %vrsq = phi i64 [ 0, %bi_vr_mean ], [ %vrsq2, %bi_vr_s2 ]
  %vrd2 = icmp sge i64 %vrj, %vr_cnt
  br i1 %vrd2, label %bi_vr_ret, label %bi_vr_s2
bi_vr_s2:
  %vrsl2 = getelementptr inbounds ptr, ptr %vr_arr, i64 %vrj
  %vrel2 = load ptr, ptr %vrsl2, align 8
  %p_vra2 = getelementptr inbounds %Val, ptr %vrel2, i32 0, i32 3
  %vra2 = load i64, ptr %p_vra2, align 8
  %vrdiff = sub i64 %vra2, %vr_mu
  %vrdd = mul i64 %vrdiff, %vrdiff
  %vrsq2 = add i64 %vrsq, %vrdd
  %vrnj = add i64 %vrj, 1
  br label %bi_vr_l2
bi_vr_ret:
  %vr_q = call i64 @tla_div(i64 %vrsq, i64 %vr_cnt)
  %rv_var = call ptr @val_make_int(ptr %arena, i64 %vr_q)
  ret ptr %rv_var

  ; --- VectorClocks: IsHappensBefore(vc1, vc2) ---
bi_vc_hb:
  store i32 1, ptr %out_handled, align 4
  %hb_a0 = load ptr, ptr %args, align 8
  %hb_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %hb_a1 = load ptr, ptr %hb_p1, align 8
  %hb_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %hb_a0)
  %hb_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %hb_a1)
  %hb_ok0 = icmp ne ptr %hb_v0, null
  %hb_ok1 = icmp ne ptr %hb_v1, null
  %hb_ok = and i1 %hb_ok0, %hb_ok1
  br i1 %hb_ok, label %bi_hb_do, label %ret_null
bi_hb_do:
  %hb_t0 = load i32, ptr %hb_v0, align 4
  %hb_t1 = load i32, ptr %hb_v1, align 4
  %hb_lo0 = icmp sge i32 %hb_t0, 6
  %hb_hi0 = icmp sle i32 %hb_t0, 7
  %hb_lo1 = icmp sge i32 %hb_t1, 6
  %hb_hi1 = icmp sle i32 %hb_t1, 7
  %hb_f0 = and i1 %hb_lo0, %hb_hi0
  %hb_f1 = and i1 %hb_lo1, %hb_hi1
  %hb_fn = and i1 %hb_f0, %hb_f1
  br i1 %hb_fn, label %bi_hb_go, label %bi_type_err
bi_hb_go:
  %p_hbl = getelementptr inbounds %Val, ptr %hb_v0, i32 0, i32 3
  %hbl = load i64, ptr %p_hbl, align 8
  %p_hbd = getelementptr inbounds %Val, ptr %hb_v0, i32 0, i32 5
  %hbd = load ptr, ptr %p_hbd, align 8
  br label %bi_hb_loop
bi_hb_loop:
  %hbi = phi i64 [ 0, %bi_hb_go ], [ %hbni, %bi_hb_next ]
  %hb_str = phi i1 [ false, %bi_hb_go ], [ %hb_str2, %bi_hb_next ]
  %hbdone = icmp sge i64 %hbi, %hbl
  br i1 %hbdone, label %bi_hb_ret, label %bi_hb_body
bi_hb_body:
  %hbkv = getelementptr inbounds %KVEntry, ptr %hbd, i64 %hbi
  %hbk = load ptr, ptr %hbkv, align 8
  %hbvp1 = getelementptr inbounds %KVEntry, ptr %hbkv, i32 0, i32 1
  %hbval1 = load ptr, ptr %hbvp1, align 8
  %hbval2 = call ptr @val_func_apply(ptr %hb_v1, ptr %hbk)
  %hb2_n = icmp eq ptr %hbval2, null
  br i1 %hb2_n, label %bi_sb_false, label %bi_hb_cmp
bi_hb_cmp:
  %p_hba1 = getelementptr inbounds %Val, ptr %hbval1, i32 0, i32 3
  %hba1 = load i64, ptr %p_hba1, align 8
  %p_hba2 = getelementptr inbounds %Val, ptr %hbval2, i32 0, i32 3
  %hba2 = load i64, ptr %p_hba2, align 8
  %hb_gt = icmp sgt i64 %hba1, %hba2
  br i1 %hb_gt, label %bi_sb_false, label %bi_hb_next
bi_hb_next:
  %hb_lt = icmp slt i64 %hba1, %hba2
  %hb_str2 = or i1 %hb_str, %hb_lt
  %hbni = add i64 %hbi, 1
  br label %bi_hb_loop
bi_hb_ret:
  %hb_b = zext i1 %hb_str to i64
  %rv_hb = call ptr @val_make_bool(ptr %arena, i64 %hb_b)
  ret ptr %rv_hb

  ; --- VectorClocks: ClockUpdate(vc1, vc2, node) or ClockUpdate(vc, node) ---
bi_vc_upd:
  store i32 1, ptr %out_handled, align 4
  %cu_a0 = load ptr, ptr %args, align 8
  %cu_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %cu_a1 = load ptr, ptr %cu_p1, align 8
  %cu_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %cu_a0)
  %cu_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %cu_a1)
  %cu_ok0 = icmp ne ptr %cu_v0, null
  %cu_ok1 = icmp ne ptr %cu_v1, null
  %cu_ok = and i1 %cu_ok0, %cu_ok1
  br i1 %cu_ok, label %bi_cu_arity, label %ret_null
bi_cu_arity:
  %cu_t0 = load i32, ptr %cu_v0, align 4
  %cu_lo0 = icmp sge i32 %cu_t0, 6
  %cu_hi0 = icmp sle i32 %cu_t0, 7
  %cu_fn0 = and i1 %cu_lo0, %cu_hi0
  br i1 %cu_fn0, label %bi_cu_chk_ar, label %bi_type_err
bi_cu_chk_ar:
  %cu_is2 = icmp eq i64 %argc, 2
  br i1 %cu_is2, label %bi_cu_2arg, label %bi_cu_3arg
bi_cu_2arg:
  %cu_cur = call ptr @val_func_apply(ptr %cu_v0, ptr %cu_v1)
  %cu_cn = icmp eq ptr %cu_cur, null
  br i1 %cu_cn, label %bi_cu_2ret0, label %bi_cu_2inc
bi_cu_2ret0:
  ret ptr %cu_v0
bi_cu_2inc:
  %p_cua = getelementptr inbounds %Val, ptr %cu_cur, i32 0, i32 3
  %cua = load i64, ptr %p_cua, align 8
  %cua1 = add i64 %cua, 1
  %cu_nv = call ptr @val_make_int(ptr %arena, i64 %cua1)
  %rv_cu2 = call ptr @val_func_except(ptr %arena, ptr %cu_v0, ptr %cu_v1, ptr %cu_nv)
  ret ptr %rv_cu2
bi_cu_3arg:
  %cu_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %cu_a2 = load ptr, ptr %cu_p2, align 8
  %cu_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %cu_a2)
  %cu_n2 = icmp eq ptr %cu_v2, null
  br i1 %cu_n2, label %ret_null, label %bi_cu_3do
bi_cu_3do:
  %cu_kv = alloca %KVVec, align 8
  store ptr null, ptr %cu_kv, align 8
  %cu_kvl = getelementptr inbounds %KVVec, ptr %cu_kv, i32 0, i32 1
  store i64 0, ptr %cu_kvl, align 8
  %cu_kvc = getelementptr inbounds %KVVec, ptr %cu_kv, i32 0, i32 2
  store i64 0, ptr %cu_kvc, align 8
  %p_cul = getelementptr inbounds %Val, ptr %cu_v0, i32 0, i32 3
  %cul = load i64, ptr %p_cul, align 8
  %p_cud = getelementptr inbounds %Val, ptr %cu_v0, i32 0, i32 5
  %cud = load ptr, ptr %p_cud, align 8
  %cu_tag = load i32, ptr %cu_v0, align 4
  br label %bi_cu_loop
bi_cu_loop:
  %cui = phi i64 [ 0, %bi_cu_3do ], [ %cuni, %bi_cu_next ]
  %cudone = icmp sge i64 %cui, %cul
  br i1 %cudone, label %bi_cu_done, label %bi_cu_body
bi_cu_body:
  %cukv = getelementptr inbounds %KVEntry, ptr %cud, i64 %cui
  %cuk = load ptr, ptr %cukv, align 8
  %cuvp1 = getelementptr inbounds %KVEntry, ptr %cukv, i32 0, i32 1
  %cuval1 = load ptr, ptr %cuvp1, align 8
  %p_cua1 = getelementptr inbounds %Val, ptr %cuval1, i32 0, i32 3
  %cua_1 = load i64, ptr %p_cua1, align 8
  %cuval2 = call ptr @val_func_apply(ptr %cu_v1, ptr %cuk)
  %cu2_ok = icmp ne ptr %cuval2, null
  br i1 %cu2_ok, label %bi_cu_max, label %bi_cu_chk_node
bi_cu_max:
  %p_cua2 = getelementptr inbounds %Val, ptr %cuval2, i32 0, i32 3
  %cua_2 = load i64, ptr %p_cua2, align 8
  %cu_gt = icmp sgt i64 %cua_2, %cua_1
  %cu_mx = select i1 %cu_gt, i64 %cua_2, i64 %cua_1
  br label %bi_cu_chk_node
bi_cu_chk_node:
  %cu_m = phi i64 [ %cua_1, %bi_cu_body ], [ %cu_mx, %bi_cu_max ]
  %cu_eq = call i32 @val_eq(ptr %cuk, ptr %cu_v2)
  %cu_is_nd = icmp ne i32 %cu_eq, 0
  %cu_inc = add i64 %cu_m, 1
  %cu_fin = select i1 %cu_is_nd, i64 %cu_inc, i64 %cu_m
  %cu_fv = call ptr @val_make_int(ptr %arena, i64 %cu_fin)
  call void @kvvec_push(ptr %arena, ptr %cu_kv, ptr %cuk, ptr %cu_fv)
  br label %bi_cu_next
bi_cu_next:
  %cuni = add i64 %cui, 1
  br label %bi_cu_loop
bi_cu_done:
  %cu_items = load ptr, ptr %cu_kv, align 8
  %cu_len = load i64, ptr %cu_kvl, align 8
  %cu_is_rec = icmp eq i32 %cu_tag, 6
  br i1 %cu_is_rec, label %bi_cu_mk_rec, label %bi_cu_mk_fn
bi_cu_mk_rec:
  %rv_cur = call ptr @val_make_record(ptr %arena, ptr %cu_items, i64 %cu_len)
  ret ptr %rv_cur
bi_cu_mk_fn:
  %rv_cuf = call ptr @val_make_func(ptr %arena, ptr %cu_items, i64 %cu_len)
  ret ptr %rv_cuf

  ; --- DyadicRationals: Add(p, q) ---
bi_dy_add:
  store i32 1, ptr %out_handled, align 4
  %da_a0 = load ptr, ptr %args, align 8
  %da_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %da_a1 = load ptr, ptr %da_p1, align 8
  %da_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %da_a0)
  %da_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %da_a1)
  %da_ok0 = icmp ne ptr %da_v0, null
  %da_ok1 = icmp ne ptr %da_v1, null
  %da_ok = and i1 %da_ok0, %da_ok1
  br i1 %da_ok, label %bi_da_do, label %ret_null
bi_da_do:
  %da_sn = load i32, ptr @g_sym_f_num, align 4
  %da_sd = load i32, ptr @g_sym_f_den, align 4
  %da_pn = call ptr @val_record_get_sym(ptr %da_v0, i32 %da_sn)
  %da_pd = call ptr @val_record_get_sym(ptr %da_v0, i32 %da_sd)
  %da_qn = call ptr @val_record_get_sym(ptr %da_v1, i32 %da_sn)
  %da_qd = call ptr @val_record_get_sym(ptr %da_v1, i32 %da_sd)
  %da_vok1 = icmp ne ptr %da_pn, null
  %da_vok2 = icmp ne ptr %da_pd, null
  %da_vok3 = icmp ne ptr %da_qn, null
  %da_vok4 = icmp ne ptr %da_qd, null
  %da_va = and i1 %da_vok1, %da_vok2
  %da_vb = and i1 %da_vok3, %da_vok4
  %da_vok = and i1 %da_va, %da_vb
  br i1 %da_vok, label %bi_da_calc, label %ret_null
bi_da_calc:
  %p_dpn = getelementptr inbounds %Val, ptr %da_pn, i32 0, i32 3
  %dpn = load i64, ptr %p_dpn, align 8
  %p_dpd = getelementptr inbounds %Val, ptr %da_pd, i32 0, i32 3
  %dpd = load i64, ptr %p_dpd, align 8
  %p_dqn = getelementptr inbounds %Val, ptr %da_qn, i32 0, i32 3
  %dqn = load i64, ptr %p_dqn, align 8
  %p_dqd = getelementptr inbounds %Val, ptr %da_qd, i32 0, i32 3
  %dqd = load i64, ptr %p_dqd, align 8
  %da_t1 = mul i64 %dpn, %dqd
  %da_t2 = mul i64 %dqn, %dpd
  %da_num = add i64 %da_t1, %da_t2
  %da_den = mul i64 %dpd, %dqd
  %rv_da = call ptr @eval_dyadic_reduce(ptr %arena, i64 %da_num, i64 %da_den)
  ret ptr %rv_da

  ; --- DyadicRationals: Half(p) ---
bi_dy_half:
  store i32 1, ptr %out_handled, align 4
  %dh_a0 = load ptr, ptr %args, align 8
  %dh_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %dh_a0)
  %dh_n = icmp eq ptr %dh_v0, null
  br i1 %dh_n, label %ret_null, label %bi_dh_do
bi_dh_do:
  %dh_sn = load i32, ptr @g_sym_f_num, align 4
  %dh_sd = load i32, ptr @g_sym_f_den, align 4
  %dh_pn = call ptr @val_record_get_sym(ptr %dh_v0, i32 %dh_sn)
  %dh_pd = call ptr @val_record_get_sym(ptr %dh_v0, i32 %dh_sd)
  %dh_ok1 = icmp ne ptr %dh_pn, null
  %dh_ok2 = icmp ne ptr %dh_pd, null
  %dh_ok = and i1 %dh_ok1, %dh_ok2
  br i1 %dh_ok, label %bi_dh_calc, label %ret_null
bi_dh_calc:
  %p_dhn = getelementptr inbounds %Val, ptr %dh_pn, i32 0, i32 3
  %dhn = load i64, ptr %p_dhn, align 8
  %p_dhd = getelementptr inbounds %Val, ptr %dh_pd, i32 0, i32 3
  %dhd = load i64, ptr %p_dhd, align 8
  %dhd2 = shl i64 %dhd, 1
  %rv_dh = call ptr @eval_dyadic_reduce(ptr %arena, i64 %dhn, i64 %dhd2)
  ret ptr %rv_dh

  ; --- DyadicRationals: IsDyadicRational(p) ---
bi_dy_is:
  store i32 1, ptr %out_handled, align 4
  %di_a0 = load ptr, ptr %args, align 8
  %di_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %di_a0)
  %di_n = icmp eq ptr %di_v0, null
  br i1 %di_n, label %ret_null, label %bi_di_do
bi_di_do:
  %di_tag = load i32, ptr %di_v0, align 4
  %di_rec = icmp eq i32 %di_tag, 6
  br i1 %di_rec, label %bi_di_flds, label %bi_sb_false
bi_di_flds:
  %di_sn = load i32, ptr @g_sym_f_num, align 4
  %di_sd = load i32, ptr @g_sym_f_den, align 4
  %di_pn = call ptr @val_record_get_sym(ptr %di_v0, i32 %di_sn)
  %di_pd = call ptr @val_record_get_sym(ptr %di_v0, i32 %di_sd)
  %di_ok1 = icmp ne ptr %di_pn, null
  %di_ok2 = icmp ne ptr %di_pd, null
  %di_ok = and i1 %di_ok1, %di_ok2
  br i1 %di_ok, label %bi_di_chk, label %bi_sb_false
bi_di_chk:
  %di_nt = load i32, ptr %di_pn, align 4
  %di_dt = load i32, ptr %di_pd, align 4
  %di_ni = icmp eq i32 %di_nt, 1
  %di_di = icmp eq i32 %di_dt, 1
  %di_bi = and i1 %di_ni, %di_di
  br i1 %di_bi, label %bi_di_pow2, label %bi_sb_false
bi_di_pow2:
  %p_did = getelementptr inbounds %Val, ptr %di_pd, i32 0, i32 3
  %did = load i64, ptr %p_did, align 8
  %di_pos = icmp sgt i64 %did, 0
  %did_m1 = sub i64 %did, 1
  %di_and = and i64 %did, %did_m1
  %di_p2 = icmp eq i64 %di_and, 0
  %di_res = and i1 %di_pos, %di_p2
  %di_b = zext i1 %di_res to i64
  %rv_di = call ptr @val_make_bool(ptr %arena, i64 %di_b)
  ret ptr %rv_di

  ; --- Functions: FoldFunction(Op, base, f) ---
bi_foldfn:
  store i32 1, ptr %out_handled, align 4
  %ff_a0 = load ptr, ptr %args, align 8
  %ff_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %ff_a1 = load ptr, ptr %ff_p1, align 8
  %ff_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %ff_a2 = load ptr, ptr %ff_p2, align 8
  %ff_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ff_a1)
  %ff_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ff_a2)
  %ff_ok1 = icmp ne ptr %ff_v1, null
  %ff_ok2 = icmp ne ptr %ff_v2, null
  %ff_ok = and i1 %ff_ok1, %ff_ok2
  br i1 %ff_ok, label %bi_ff_prep, label %ret_null
bi_ff_prep:
  %ff_tag = load i32, ptr %ff_v2, align 4
  %ff_lo = icmp sge i32 %ff_tag, 5
  %ff_hi = icmp sle i32 %ff_tag, 7
  %ff_fn = and i1 %ff_lo, %ff_hi
  br i1 %ff_fn, label %bi_ff_go, label %bi_type_err
bi_ff_go:
  %p_ffl = getelementptr inbounds %Val, ptr %ff_v2, i32 0, i32 3
  %ff_len = load i64, ptr %p_ffl, align 8
  %p_ffd = getelementptr inbounds %Val, ptr %ff_v2, i32 0, i32 5
  %ff_data = load ptr, ptr %p_ffd, align 8
  %ff_is_seq = icmp eq i32 %ff_tag, 5
  br label %bi_ff_loop
bi_ff_loop:
  %ffi = phi i64 [ 0, %bi_ff_go ], [ %ffni, %bi_ff_step_ok ]
  %ffacc = phi ptr [ %ff_v1, %bi_ff_go ], [ %nffacc, %bi_ff_step_ok ]
  %ffdone = icmp sge i64 %ffi, %ff_len
  br i1 %ffdone, label %bi_ff_done, label %bi_ff_body
bi_ff_body:
  br i1 %ff_is_seq, label %bi_ff_get_seq, label %bi_ff_get_kv
bi_ff_get_seq:
  %ff_sp = getelementptr inbounds ptr, ptr %ff_data, i64 %ffi
  %ff_sv = load ptr, ptr %ff_sp, align 8
  br label %bi_ff_call
bi_ff_get_kv:
  %ff_kvp = getelementptr inbounds %KVEntry, ptr %ff_data, i64 %ffi, i32 1
  %ff_kvv = load ptr, ptr %ff_kvp, align 8
  br label %bi_ff_call
bi_ff_call:
  %ff_val = phi ptr [ %ff_sv, %bi_ff_get_seq ], [ %ff_kvv, %bi_ff_get_kv ]
  %nffacc = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %ff_a0, ptr %ff_val, ptr %ffacc, i64 2, i32 %line)
  %ff_err = icmp eq ptr %nffacc, null
  br i1 %ff_err, label %ret_null, label %bi_ff_step_ok
bi_ff_step_ok:
  %ffni = add i64 %ffi, 1
  br label %bi_ff_loop
bi_ff_done:
  ret ptr %ffacc

  ; --- Functions: FoldFunctionOnSet(Op, base, f, S) ---
bi_foldfn_set:
  store i32 1, ptr %out_handled, align 4
  %ffs_a0 = load ptr, ptr %args, align 8
  %ffs_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %ffs_a1 = load ptr, ptr %ffs_p1, align 8
  %ffs_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %ffs_a2 = load ptr, ptr %ffs_p2, align 8
  %ffs_p3 = getelementptr inbounds ptr, ptr %args, i64 3
  %ffs_a3 = load ptr, ptr %ffs_p3, align 8
  %ffs_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ffs_a1)
  %ffs_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ffs_a2)
  %ffs_v3 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ffs_a3)
  %ffs_ok1 = icmp ne ptr %ffs_v1, null
  %ffs_ok2 = icmp ne ptr %ffs_v2, null
  %ffs_ok3 = icmp ne ptr %ffs_v3, null
  %ffs_ok12 = and i1 %ffs_ok1, %ffs_ok2
  %ffs_ok = and i1 %ffs_ok12, %ffs_ok3
  br i1 %ffs_ok, label %bi_ffs_do, label %ret_null
bi_ffs_do:
  %ffs_t2 = load i32, ptr %ffs_v2, align 4
  %ffs_lo2 = icmp sge i32 %ffs_t2, 5
  %ffs_hi2 = icmp sle i32 %ffs_t2, 7
  %ffs_fn2 = and i1 %ffs_lo2, %ffs_hi2
  br i1 %ffs_fn2, label %bi_ffs_set, label %bi_type_err
bi_ffs_set:
  %ffs_lp = alloca i64, align 8
  %ffs_arr = call ptr @val_set_to_array(ptr %arena, ptr %ffs_v3, ptr %ffs_lp)
  %ffs_len = load i64, ptr %ffs_lp, align 8
  %ffs_sbad = icmp slt i64 %ffs_len, 0
  br i1 %ffs_sbad, label %bi_ffs_err, label %bi_ffs_loop
bi_ffs_err:
  %ffs_ist = icmp eq i64 %ffs_len, -1
  br i1 %ffs_ist, label %bi_type_err, label %bi_inf_err
bi_ffs_loop:
  %ffsi = phi i64 [ 0, %bi_ffs_set ], [ %ffsni, %bi_ffs_step_ok ]
  %ffsacc = phi ptr [ %ffs_v1, %bi_ffs_set ], [ %nffsacc, %bi_ffs_step_ok ]
  %ffsdone = icmp sge i64 %ffsi, %ffs_len
  br i1 %ffsdone, label %bi_ffs_done, label %bi_ffs_body
bi_ffs_body:
  %ffs_ks = getelementptr inbounds ptr, ptr %ffs_arr, i64 %ffsi
  %ffs_k = load ptr, ptr %ffs_ks, align 8
  %ffs_fv = call ptr @val_func_apply(ptr %ffs_v2, ptr %ffs_k)
  %ffs_miss = icmp eq ptr %ffs_fv, null
  br i1 %ffs_miss, label %bi_ffs_step_ok_skip, label %bi_ffs_call
bi_ffs_step_ok_skip:
  br label %bi_ffs_step_ok
bi_ffs_call:
  %nffsacc0 = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %ffs_a0, ptr %ffs_fv, ptr %ffsacc, i64 2, i32 %line)
  %ffs_err = icmp eq ptr %nffsacc0, null
  br i1 %ffs_err, label %ret_null, label %bi_ffs_step_ok
bi_ffs_step_ok:
  %nffsacc = phi ptr [ %ffsacc, %bi_ffs_step_ok_skip ], [ %nffsacc0, %bi_ffs_call ]
  %ffsni = add i64 %ffsi, 1
  br label %bi_ffs_loop
bi_ffs_done:
  ret ptr %ffsacc

  ; --- FiniteSetsExt: ReduceSet(Op, S, base) ---
bi_reduceset:
  store i32 1, ptr %out_handled, align 4
  %rset_a0 = load ptr, ptr %args, align 8
  %rset_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %rset_a1 = load ptr, ptr %rset_p1, align 8
  %rset_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %rset_a2 = load ptr, ptr %rset_p2, align 8
  %rset_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rset_a1)
  %rset_v2 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rset_a2)
  %rset_ok1 = icmp ne ptr %rset_v1, null
  %rset_ok2 = icmp ne ptr %rset_v2, null
  %rset_ok = and i1 %rset_ok1, %rset_ok2
  br i1 %rset_ok, label %bi_rset_do, label %ret_null
bi_rset_do:
  %rset_lp = alloca i64, align 8
  %rset_arr = call ptr @val_set_to_array(ptr %arena, ptr %rset_v1, ptr %rset_lp)
  %rset_len = load i64, ptr %rset_lp, align 8
  %rset_sbad = icmp slt i64 %rset_len, 0
  br i1 %rset_sbad, label %bi_rset_serr, label %bi_rset_loop
bi_rset_serr:
  %rset_ist = icmp eq i64 %rset_len, -1
  br i1 %rset_ist, label %bi_type_err, label %bi_inf_err
bi_rset_loop:
  %rseti = phi i64 [ 0, %bi_rset_do ], [ %rsetni, %bi_rset_ok ]
  %rsetacc = phi ptr [ %rset_v2, %bi_rset_do ], [ %nrsetacc, %bi_rset_ok ]
  %rsetdone = icmp sge i64 %rseti, %rset_len
  br i1 %rsetdone, label %bi_rset_done, label %bi_rset_body
bi_rset_body:
  %rsets = getelementptr inbounds ptr, ptr %rset_arr, i64 %rseti
  %rsete = load ptr, ptr %rsets, align 8
  %nrsetacc = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %rset_a0, ptr %rsete, ptr %rsetacc, i64 2, i32 %line)
  %rset_err = icmp eq ptr %nrsetacc, null
  br i1 %rset_err, label %ret_null, label %bi_rset_ok
bi_rset_ok:
  %rsetni = add i64 %rseti, 1
  br label %bi_rset_loop
bi_rset_done:
  ret ptr %rsetacc

  ; --- SequencesExt: RemoveAt(seq, idx) ---
bi_removeat:
  store i32 1, ptr %out_handled, align 4
  %ra_a0 = load ptr, ptr %args, align 8
  %ra_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %ra_a1 = load ptr, ptr %ra_p1, align 8
  %ra_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ra_a0)
  %ra_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ra_a1)
  %ra_ok0 = icmp ne ptr %ra_v0, null
  %ra_ok1 = icmp ne ptr %ra_v1, null
  %ra_ok = and i1 %ra_ok0, %ra_ok1
  br i1 %ra_ok, label %bi_ra_do, label %ret_null
bi_ra_do:
  %ra_v0_sq = call ptr @val_as_seq(ptr %arena, ptr %ra_v0)
  %ra_v1_t = load i32, ptr %ra_v1, align 4
  %ra_s_ok = icmp ne ptr %ra_v0_sq, null
  %ra_i_ok = icmp eq i32 %ra_v1_t, 1
  %ra_args_ok = and i1 %ra_s_ok, %ra_i_ok
  br i1 %ra_args_ok, label %bi_ra_len, label %bi_type_err
bi_ra_len:
  %p_ral = getelementptr inbounds %Val, ptr %ra_v0_sq, i32 0, i32 3
  %ra_len = load i64, ptr %p_ral, align 8
  %p_rai = getelementptr inbounds %Val, ptr %ra_v1, i32 0, i32 3
  %ra_idx = load i64, ptr %p_rai, align 8
  %ra_in1 = icmp sge i64 %ra_idx, 1
  %ra_in2 = icmp sle i64 %ra_idx, %ra_len
  %ra_in = and i1 %ra_in1, %ra_in2
  br i1 %ra_in, label %bi_ra_build, label %bi_ra_ret_orig
bi_ra_ret_orig:
  ret ptr %ra_v0_sq
bi_ra_build:
  %ra_nlen = sub i64 %ra_len, 1
  %ra_emp = icmp sle i64 %ra_nlen, 0
  br i1 %ra_emp, label %bi_ra_empty, label %bi_ra_alloc
bi_ra_empty:
  %rv_raemp = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %rv_raemp
bi_ra_alloc:
  %ra_bytes = shl i64 %ra_nlen, 3
  %ra_buf = call ptr @arena_alloc(ptr %arena, i64 %ra_bytes)
  %ra_bn = icmp eq ptr %ra_buf, null
  br i1 %ra_bn, label %ret_null, label %bi_ra_copy
bi_ra_copy:
  %p_rad = getelementptr inbounds %Val, ptr %ra_v0_sq, i32 0, i32 5
  %ra_src = load ptr, ptr %p_rad, align 8
  %ra_idx0 = sub i64 %ra_idx, 1
  br label %bi_ra_loop
bi_ra_loop:
  %ra_j = phi i64 [ 0, %bi_ra_copy ], [ %ra_nj, %bi_ra_next ]
  %ra_w = phi i64 [ 0, %bi_ra_copy ], [ %ra_nw, %bi_ra_next ]
  %ra_done = icmp sge i64 %ra_j, %ra_len
  br i1 %ra_done, label %bi_ra_fin, label %bi_ra_step
bi_ra_step:
  %ra_skip = icmp eq i64 %ra_j, %ra_idx0
  br i1 %ra_skip, label %bi_ra_skip_b, label %bi_ra_copy_el
bi_ra_skip_b:
  br label %bi_ra_next
bi_ra_copy_el:
  %ra_sp = getelementptr inbounds ptr, ptr %ra_src, i64 %ra_j
  %ra_el = load ptr, ptr %ra_sp, align 8
  %ra_dp = getelementptr inbounds ptr, ptr %ra_buf, i64 %ra_w
  store ptr %ra_el, ptr %ra_dp, align 8
  %ra_w1 = add i64 %ra_w, 1
  br label %bi_ra_next
bi_ra_next:
  %ra_nw = phi i64 [ %ra_w, %bi_ra_skip_b ], [ %ra_w1, %bi_ra_copy_el ]
  %ra_nj = add i64 %ra_j, 1
  br label %bi_ra_loop
bi_ra_fin:
  %rv_ra = call ptr @val_make_seq(ptr %arena, ptr %ra_buf, i64 %ra_nlen)
  ret ptr %rv_ra

  ; --- SequencesExt: LongestCommonPrefix(S) ---
bi_lcp:
  store i32 1, ptr %out_handled, align 4
  %lcp_a0 = load ptr, ptr %args, align 8
  %lcp_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %lcp_a0)
  %lcp_n = icmp eq ptr %lcp_v0, null
  br i1 %lcp_n, label %ret_null, label %bi_lcp_prep
bi_lcp_prep:
  %lcp_lp = alloca i64, align 8
  %lcp_arr = call ptr @val_set_to_array(ptr %arena, ptr %lcp_v0, ptr %lcp_lp)
  %lcp_cnt = load i64, ptr %lcp_lp, align 8
  %lcp_sbad = icmp slt i64 %lcp_cnt, 0
  br i1 %lcp_sbad, label %bi_lcp_serr, label %bi_lcp_chk_e
bi_lcp_serr:
  %lcp_ist = icmp eq i64 %lcp_cnt, -1
  br i1 %lcp_ist, label %bi_type_err, label %bi_inf_err
bi_lcp_chk_e:
  %lcp_emp = icmp sle i64 %lcp_cnt, 0
  br i1 %lcp_emp, label %bi_ra_empty, label %bi_lcp_init
bi_lcp_init:
  %lcp_s0 = load ptr, ptr %lcp_arr, align 8
  %p_lcp0l = getelementptr inbounds %Val, ptr %lcp_s0, i32 0, i32 3
  %lcp0l = load i64, ptr %p_lcp0l, align 8
  %p_lcp0d = getelementptr inbounds %Val, ptr %lcp_s0, i32 0, i32 5
  %lcp0d = load ptr, ptr %p_lcp0d, align 8
  br label %bi_lcp_pos
bi_lcp_pos:
  %lcp_k = phi i64 [ 0, %bi_lcp_init ], [ %lcp_nk, %bi_lcp_match_all ]
  %lcp_kd = icmp sge i64 %lcp_k, %lcp0l
  br i1 %lcp_kd, label %bi_lcp_done, label %bi_lcp_chk_init
bi_lcp_chk_init:
  %lcp_p0 = getelementptr inbounds ptr, ptr %lcp0d, i64 %lcp_k
  %lcp_ref = load ptr, ptr %lcp_p0, align 8
  br label %bi_lcp_sloop
bi_lcp_sloop:
  %lcp_j = phi i64 [ 1, %bi_lcp_chk_init ], [ %lcp_nj, %bi_lcp_snext ]
  %lcp_jd = icmp sge i64 %lcp_j, %lcp_cnt
  br i1 %lcp_jd, label %bi_lcp_match_all, label %bi_lcp_sbody
bi_lcp_sbody:
  %lcp_sjp = getelementptr inbounds ptr, ptr %lcp_arr, i64 %lcp_j
  %lcp_sj = load ptr, ptr %lcp_sjp, align 8
  %p_lcpsjl = getelementptr inbounds %Val, ptr %lcp_sj, i32 0, i32 3
  %lcpsjl = load i64, ptr %p_lcpsjl, align 8
  %lcp_short = icmp sge i64 %lcp_k, %lcpsjl
  br i1 %lcp_short, label %bi_lcp_done, label %bi_lcp_cmp
bi_lcp_cmp:
  %p_lcpsjd = getelementptr inbounds %Val, ptr %lcp_sj, i32 0, i32 5
  %lcpsjd = load ptr, ptr %p_lcpsjd, align 8
  %lcp_ejp = getelementptr inbounds ptr, ptr %lcpsjd, i64 %lcp_k
  %lcp_ej = load ptr, ptr %lcp_ejp, align 8
  %lcp_eq = call i32 @val_eq(ptr %lcp_ref, ptr %lcp_ej)
  %lcp_same = icmp ne i32 %lcp_eq, 0
  br i1 %lcp_same, label %bi_lcp_snext, label %bi_lcp_done
bi_lcp_snext:
  %lcp_nj = add i64 %lcp_j, 1
  br label %bi_lcp_sloop
bi_lcp_match_all:
  %lcp_nk = add i64 %lcp_k, 1
  br label %bi_lcp_pos
bi_lcp_done:
  %rv_lcp = call ptr @val_make_seq(ptr %arena, ptr %lcp0d, i64 %lcp_k)
  ret ptr %rv_lcp

  ; --- CSV: CSVWrite(fmt, args, file) -> TRUE ---
bi_csv_write:
  store i32 1, ptr %out_handled, align 4
  %rv_csvw = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %rv_csvw

  ; --- CSV: CSVRecords(file) -> 0 ---
bi_csv_records:
  store i32 1, ptr %out_handled, align 4
  %rv_csvr = call ptr @val_make_int(ptr %arena, i64 0)
  ret ptr %rv_csvr

  ; --- IOUtils: IOExec(cmd) / IOEnvExec(env, cmd) -> [exitValue |-> 0, stdout |-> "", stderr |-> ""] ---
bi_io_exec:
  store i32 1, ptr %out_handled, align 4
  %iox_kvs = alloca [3 x %KVEntry], align 8
  %iox_s0 = load i32, ptr @g_sym_f_exitValue, align 4
  %iox_s1 = load i32, ptr @g_sym_f_stdout, align 4
  %iox_s2 = load i32, ptr @g_sym_f_stderr, align 4
  %iox_es = load i32, ptr @g_sym_empty_str, align 4
  %iox_k0 = call ptr @val_make_str(ptr %arena, i32 %iox_s0)
  %iox_v0 = call ptr @val_make_int(ptr %arena, i64 0)
  %iox_k1 = call ptr @val_make_str(ptr %arena, i32 %iox_s1)
  %iox_v1 = call ptr @val_make_str(ptr %arena, i32 %iox_es)
  %iox_k2 = call ptr @val_make_str(ptr %arena, i32 %iox_s2)
  %iox_v2 = call ptr @val_make_str(ptr %arena, i32 %iox_es)
  store ptr %iox_k0, ptr %iox_kvs, align 8
  %iox_e0v = getelementptr inbounds %KVEntry, ptr %iox_kvs, i64 0, i32 1
  store ptr %iox_v0, ptr %iox_e0v, align 8
  %iox_e1k = getelementptr inbounds %KVEntry, ptr %iox_kvs, i64 1, i32 0
  store ptr %iox_k1, ptr %iox_e1k, align 8
  %iox_e1v = getelementptr inbounds %KVEntry, ptr %iox_kvs, i64 1, i32 1
  store ptr %iox_v1, ptr %iox_e1v, align 8
  %iox_e2k = getelementptr inbounds %KVEntry, ptr %iox_kvs, i64 2, i32 0
  store ptr %iox_k2, ptr %iox_e2k, align 8
  %iox_e2v = getelementptr inbounds %KVEntry, ptr %iox_kvs, i64 2, i32 1
  store ptr %iox_v2, ptr %iox_e2v, align 8
  %rv_iox = call ptr @val_make_record(ptr %arena, ptr %iox_kvs, i64 3)
  ret ptr %rv_iox

  ; --- SequencesExt: BoundedSeq(S, n) ---
bi_bseq:
  store i32 1, ptr %out_handled, align 4
  %bs_a0 = load ptr, ptr %args, align 8
  %bs_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %bs_a1 = load ptr, ptr %bs_p1, align 8
  %bs_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bs_a0)
  %bs_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bs_a1)
  %bs_ok0 = icmp ne ptr %bs_v0, null
  %bs_ok1 = icmp ne ptr %bs_v1, null
  %bs_ok = and i1 %bs_ok0, %bs_ok1
  br i1 %bs_ok, label %bi_bseq_do, label %ret_null
bi_bseq_do:
  %bs_nt = load i32, ptr %bs_v1, align 4
  %bs_ni = icmp eq i32 %bs_nt, 1
  br i1 %bs_ni, label %bi_bseq_set, label %bi_type_err
bi_bseq_set:
  %bs_lp = alloca i64, align 8
  %bs_arr = call ptr @val_set_to_array(ptr %arena, ptr %bs_v0, ptr %bs_lp)
  %bs_ne = load i64, ptr %bs_lp, align 8
  %bs_sbad = icmp slt i64 %bs_ne, 0
  br i1 %bs_sbad, label %bi_bseq_err, label %bi_bseq_chk_n
bi_bseq_err:
  %bs_ist = icmp eq i64 %bs_ne, -1
  br i1 %bs_ist, label %bi_type_err, label %bi_inf_err
bi_bseq_chk_n:
  %p_bsn = getelementptr inbounds %Val, ptr %bs_v1, i32 0, i32 3
  %bs_n = load i64, ptr %p_bsn, align 8
  %bs_neg = icmp slt i64 %bs_n, 0
  br i1 %bs_neg, label %bi_bseq_empty, label %bi_bseq_run
bi_bseq_empty:
  %rv_bsemp = call ptr @val_make_set(ptr %arena, ptr null, i64 0)
  ret ptr %rv_bsemp
bi_bseq_run:
  %bs_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %bs_vec, i8 0, i64 24)
  %bs_cap = add i64 %bs_n, 1
  %bs_cbytes = shl i64 %bs_cap, 3
  %bs_cur = call ptr @arena_alloc(ptr %arena, i64 %bs_cbytes)
  call void @eval_bseq_rec(ptr %arena, ptr %bs_arr, i64 %bs_ne, i64 %bs_n, i64 0, ptr %bs_cur, ptr %bs_vec)
  %bs_items = load ptr, ptr %bs_vec, align 8
  %p_bsvl = getelementptr inbounds %PtrVec, ptr %bs_vec, i32 0, i32 1
  %bs_vlen = load i64, ptr %p_bsvl, align 8
  %rv_bseq = call ptr @val_make_set(ptr %arena, ptr %bs_items, i64 %bs_vlen)
  ret ptr %rv_bseq

  ; --- SequencesExt: SetToDistSeqs(S) / SetToSeqs(S) ---
bi_distseqs:
  store i32 1, ptr %out_handled, align 4
  %ds_a0 = load ptr, ptr %args, align 8
  %ds_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ds_a0)
  %ds_n = icmp eq ptr %ds_v0, null
  br i1 %ds_n, label %ret_null, label %bi_ds_do
bi_ds_do:
  %ds_lp = alloca i64, align 8
  %ds_arr = call ptr @val_set_to_array(ptr %arena, ptr %ds_v0, ptr %ds_lp)
  %ds_ne = load i64, ptr %ds_lp, align 8
  %ds_sbad = icmp slt i64 %ds_ne, 0
  br i1 %ds_sbad, label %bi_ds_err, label %bi_ds_go
bi_ds_err:
  %ds_ist = icmp eq i64 %ds_ne, -1
  br i1 %ds_ist, label %bi_type_err, label %bi_inf_err
bi_ds_go:
  %ds_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %ds_vec, i8 0, i64 24)
  %ds_cap = add i64 %ds_ne, 1
  %ds_used = call ptr @arena_alloc(ptr %arena, i64 %ds_cap)
  call ptr @rt_memset(ptr %ds_used, i8 0, i64 %ds_cap)
  %ds_cbytes = shl i64 %ds_cap, 3
  %ds_cur = call ptr @arena_alloc(ptr %arena, i64 %ds_cbytes)
  call void @eval_distseqs_rec(ptr %arena, ptr %ds_arr, i64 %ds_ne, i64 0, ptr %ds_used, ptr %ds_cur, ptr %ds_vec)
  %ds_items = load ptr, ptr %ds_vec, align 8
  %p_dsvl = getelementptr inbounds %PtrVec, ptr %ds_vec, i32 0, i32 1
  %ds_vlen = load i64, ptr %p_dsvl, align 8
  %rv_ds = call ptr @val_make_set(ptr %arena, ptr %ds_items, i64 %ds_vlen)
  ret ptr %rv_ds

  ; --- IOUtils: atoi(str) ---
bi_atoi:
  store i32 1, ptr %out_handled, align 4
  %at_a0 = load ptr, ptr %args, align 8
  %at_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %at_a0)
  %at_n = icmp eq ptr %at_v0, null
  br i1 %at_n, label %ret_null, label %bi_atoi_do
bi_atoi_do:
  %at_tag = load i32, ptr %at_v0, align 4
  %at_is_s = icmp eq i32 %at_tag, 2
  br i1 %at_is_s, label %bi_atoi_go, label %bi_type_err
bi_atoi_go:
  %p_ats = getelementptr inbounds %Val, ptr %at_v0, i32 0, i32 3
  %ats64 = load i64, ptr %p_ats, align 8
  %ats = trunc i64 %ats64 to i32
  %at_lp = alloca i64, align 8
  %at_ptr = call ptr @intern_get_str(i32 %ats, ptr %at_lp)
  %at_len = load i64, ptr %at_lp, align 8
  br label %bi_atoi_loop
bi_atoi_loop:
  %at_i = phi i64 [ 0, %bi_atoi_go ], [ %at_ni, %bi_atoi_step ]
  %at_acc = phi i64 [ 0, %bi_atoi_go ], [ %at_nacc, %bi_atoi_step ]
  %at_neg = phi i1 [ false, %bi_atoi_go ], [ %at_nneg, %bi_atoi_step ]
  %at_done = icmp sge i64 %at_i, %at_len
  br i1 %at_done, label %bi_atoi_fin, label %bi_atoi_step
bi_atoi_step:
  %at_cp = getelementptr inbounds i8, ptr %at_ptr, i64 %at_i
  %at_c = load i8, ptr %at_cp, align 1
  %at_is_m = icmp eq i8 %at_c, 45
  %at_i0 = icmp eq i64 %at_i, 0
  %at_set_neg = and i1 %at_is_m, %at_i0
  %at_nneg = or i1 %at_neg, %at_set_neg
  %at_ge0 = icmp uge i8 %at_c, 48
  %at_le9 = icmp ule i8 %at_c, 57
  %at_dig = and i1 %at_ge0, %at_le9
  %at_d8 = sub i8 %at_c, 48
  %at_d64 = zext i8 %at_d8 to i64
  %at_mul = mul i64 %at_acc, 10
  %at_add = add i64 %at_mul, %at_d64
  %at_nacc = select i1 %at_dig, i64 %at_add, i64 %at_acc
  %at_ni = add i64 %at_i, 1
  br label %bi_atoi_loop
bi_atoi_fin:
  %at_negv = sub i64 0, %at_acc
  %at_res = select i1 %at_neg, i64 %at_negv, i64 %at_acc
  %rv_atoi = call ptr @val_make_int(ptr %arena, i64 %at_res)
  ret ptr %rv_atoi

  ; --- SequencesExt: IsPrefix(s, t) / IsStrictPrefix(s, t) ---
bi_isprefix:
  br label %bi_pfx_common
bi_isstrictprefix:
  br label %bi_pfx_common
bi_pfx_common:
  %pfx_strict = phi i1 [ false, %bi_isprefix ], [ true, %bi_isstrictprefix ]
  store i32 1, ptr %out_handled, align 4
  %px_a0 = load ptr, ptr %args, align 8
  %px_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %px_a1 = load ptr, ptr %px_p1, align 8
  %px_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %px_a0)
  %px_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %px_a1)
  %px_ok0 = icmp ne ptr %px_v0, null
  %px_ok1 = icmp ne ptr %px_v1, null
  %px_ok = and i1 %px_ok0, %px_ok1
  br i1 %px_ok, label %bi_pfx_chk, label %ret_null
bi_pfx_chk:
  %px_v0_sq = call ptr @val_as_seq(ptr %arena, ptr %px_v0)
  %px_v1_sq = call ptr @val_as_seq(ptr %arena, ptr %px_v1)
  %px_s0 = icmp ne ptr %px_v0_sq, null
  %px_s1 = icmp ne ptr %px_v1_sq, null
  %px_sok = and i1 %px_s0, %px_s1
  br i1 %px_sok, label %bi_pfx_len, label %bi_type_err
bi_pfx_len:
  %p_pxl0 = getelementptr inbounds %Val, ptr %px_v0_sq, i32 0, i32 3
  %pxl0 = load i64, ptr %p_pxl0, align 8
  %p_pxl1 = getelementptr inbounds %Val, ptr %px_v1_sq, i32 0, i32 3
  %pxl1 = load i64, ptr %p_pxl1, align 8
  %px_lt = icmp slt i64 %pxl0, %pxl1
  %px_le = icmp sle i64 %pxl0, %pxl1
  %px_len_ok = select i1 %pfx_strict, i1 %px_lt, i1 %px_le
  br i1 %px_len_ok, label %bi_pfx_prep, label %bi_sb_false
bi_pfx_prep:
  %p_pxd0 = getelementptr inbounds %Val, ptr %px_v0_sq, i32 0, i32 5
  %pxd0 = load ptr, ptr %p_pxd0, align 8
  %p_pxd1 = getelementptr inbounds %Val, ptr %px_v1_sq, i32 0, i32 5
  %pxd1 = load ptr, ptr %p_pxd1, align 8
  br label %bi_pfx_loop
bi_pfx_loop:
  %px_i = phi i64 [ 0, %bi_pfx_prep ], [ %px_ni, %bi_pfx_next ]
  %px_done = icmp sge i64 %px_i, %pxl0
  br i1 %px_done, label %bi_sb_true, label %bi_pfx_body
bi_pfx_body:
  %px_p0 = getelementptr inbounds ptr, ptr %pxd0, i64 %px_i
  %px_e0 = load ptr, ptr %px_p0, align 8
  %px_p1b = getelementptr inbounds ptr, ptr %pxd1, i64 %px_i
  %px_e1 = load ptr, ptr %px_p1b, align 8
  %px_eq = call i32 @val_eq(ptr %px_e0, ptr %px_e1)
  %px_same = icmp ne i32 %px_eq, 0
  br i1 %px_same, label %bi_pfx_next, label %bi_sb_false
bi_pfx_next:
  %px_ni = add i64 %px_i, 1
  br label %bi_pfx_loop

  ; --- Functions: IsInjective(f) ---
bi_isinj:
  store i32 1, ptr %out_handled, align 4
  %ij_a0 = load ptr, ptr %args, align 8
  %ij_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ij_a0)
  %ij_n = icmp eq ptr %ij_v0, null
  br i1 %ij_n, label %ret_null, label %bi_ij_prep
bi_ij_prep:
  %ij_tag = load i32, ptr %ij_v0, align 4
  %ij_lo = icmp sge i32 %ij_tag, 5
  %ij_hi = icmp sle i32 %ij_tag, 7
  %ij_fn = and i1 %ij_lo, %ij_hi
  br i1 %ij_fn, label %bi_ij_go, label %bi_type_err
bi_ij_go:
  %p_ijl = getelementptr inbounds %Val, ptr %ij_v0, i32 0, i32 3
  %ij_len = load i64, ptr %p_ijl, align 8
  %p_ijd = getelementptr inbounds %Val, ptr %ij_v0, i32 0, i32 5
  %ij_data = load ptr, ptr %p_ijd, align 8
  %ij_is_seq = icmp eq i32 %ij_tag, 5
  br label %bi_ij_outer
bi_ij_outer:
  %ij_i = phi i64 [ 0, %bi_ij_go ], [ %ij_ni, %bi_ij_onext ]
  %ij_od = icmp sge i64 %ij_i, %ij_len
  br i1 %ij_od, label %bi_sb_true, label %bi_ij_get_i
bi_ij_get_i:
  br i1 %ij_is_seq, label %bi_ij_si, label %bi_ij_ki
bi_ij_si:
  %ij_sip = getelementptr inbounds ptr, ptr %ij_data, i64 %ij_i
  %ij_siv = load ptr, ptr %ij_sip, align 8
  br label %bi_ij_inner_init
bi_ij_ki:
  %ij_kip = getelementptr inbounds %KVEntry, ptr %ij_data, i64 %ij_i, i32 1
  %ij_kiv = load ptr, ptr %ij_kip, align 8
  br label %bi_ij_inner_init
bi_ij_inner_init:
  %ij_vi = phi ptr [ %ij_siv, %bi_ij_si ], [ %ij_kiv, %bi_ij_ki ]
  %ij_j0 = add i64 %ij_i, 1
  br label %bi_ij_inner
bi_ij_inner:
  %ij_j = phi i64 [ %ij_j0, %bi_ij_inner_init ], [ %ij_nj, %bi_ij_inext ]
  %ij_id = icmp sge i64 %ij_j, %ij_len
  br i1 %ij_id, label %bi_ij_onext, label %bi_ij_get_j
bi_ij_get_j:
  br i1 %ij_is_seq, label %bi_ij_sj, label %bi_ij_kj
bi_ij_sj:
  %ij_sjp = getelementptr inbounds ptr, ptr %ij_data, i64 %ij_j
  %ij_sjv = load ptr, ptr %ij_sjp, align 8
  br label %bi_ij_cmp
bi_ij_kj:
  %ij_kjp = getelementptr inbounds %KVEntry, ptr %ij_data, i64 %ij_j, i32 1
  %ij_kjv = load ptr, ptr %ij_kjp, align 8
  br label %bi_ij_cmp
bi_ij_cmp:
  %ij_vj = phi ptr [ %ij_sjv, %bi_ij_sj ], [ %ij_kjv, %bi_ij_kj ]
  %ij_eq = call i32 @val_eq(ptr %ij_vi, ptr %ij_vj)
  %ij_dup = icmp ne i32 %ij_eq, 0
  br i1 %ij_dup, label %bi_sb_false, label %bi_ij_inext
bi_ij_inext:
  %ij_nj = add i64 %ij_j, 1
  br label %bi_ij_inner
bi_ij_onext:
  %ij_ni = add i64 %ij_i, 1
  br label %bi_ij_outer

  ; --- Functions: AntiFunction(f) ---
bi_antifn:
  store i32 1, ptr %out_handled, align 4
  %af_a0 = load ptr, ptr %args, align 8
  %af_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %af_a0)
  %af_n = icmp eq ptr %af_v0, null
  br i1 %af_n, label %ret_null, label %bi_af_prep
bi_af_prep:
  %af_tag = load i32, ptr %af_v0, align 4
  %af_lo = icmp sge i32 %af_tag, 5
  %af_hi = icmp sle i32 %af_tag, 7
  %af_fn = and i1 %af_lo, %af_hi
  br i1 %af_fn, label %bi_af_go, label %bi_type_err
bi_af_go:
  %p_afl = getelementptr inbounds %Val, ptr %af_v0, i32 0, i32 3
  %af_len = load i64, ptr %p_afl, align 8
  %p_afd = getelementptr inbounds %Val, ptr %af_v0, i32 0, i32 5
  %af_data = load ptr, ptr %p_afd, align 8
  %af_kv = alloca %KVVec, align 8
  call ptr @rt_memset(ptr %af_kv, i8 0, i64 24)
  %af_is_seq = icmp eq i32 %af_tag, 5
  br label %bi_af_loop
bi_af_loop:
  %af_i = phi i64 [ 0, %bi_af_go ], [ %af_ni, %bi_af_next ]
  %af_done = icmp sge i64 %af_i, %af_len
  br i1 %af_done, label %bi_af_fin, label %bi_af_body
bi_af_body:
  br i1 %af_is_seq, label %bi_af_seq, label %bi_af_kv
bi_af_seq:
  %af_sp = getelementptr inbounds ptr, ptr %af_data, i64 %af_i
  %af_sv = load ptr, ptr %af_sp, align 8
  %af_i1 = add i64 %af_i, 1
  %af_sk = call ptr @val_make_int(ptr %arena, i64 %af_i1)
  call void @kvvec_push(ptr %arena, ptr %af_kv, ptr %af_sv, ptr %af_sk)
  br label %bi_af_next
bi_af_kv:
  %af_kp = getelementptr inbounds %KVEntry, ptr %af_data, i64 %af_i, i32 0
  %af_k = load ptr, ptr %af_kp, align 8
  %af_vp = getelementptr inbounds %KVEntry, ptr %af_data, i64 %af_i, i32 1
  %af_v = load ptr, ptr %af_vp, align 8
  call void @kvvec_push(ptr %arena, ptr %af_kv, ptr %af_v, ptr %af_k)
  br label %bi_af_next
bi_af_next:
  %af_ni = add i64 %af_i, 1
  br label %bi_af_loop
bi_af_fin:
  %af_items = load ptr, ptr %af_kv, align 8
  %p_afvl = getelementptr inbounds %KVVec, ptr %af_kv, i32 0, i32 1
  %af_vlen = load i64, ptr %p_afvl, align 8
  %rv_af = call ptr @val_make_func(ptr %arena, ptr %af_items, i64 %af_vlen)
  ret ptr %rv_af

  ; --- UndirectedGraphs / Graphs: IsStronglyConnected(G) ---
bi_issc:
  store i32 1, ptr %out_handled, align 4
  %sc_ga0 = load ptr, ptr %args, align 8
  %sc_gv0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sc_ga0)
  %sc_gn = icmp eq ptr %sc_gv0, null
  br i1 %sc_gn, label %ret_null, label %bi_issc_do
bi_issc_do:
  %sc_sn = load i32, ptr @g_sym_f_node, align 4
  %sc_se = load i32, ptr @g_sym_f_edge, align 4
  %sc_vn = call ptr @val_record_get_sym(ptr %sc_gv0, i32 %sc_sn)
  %sc_ve = call ptr @val_record_get_sym(ptr %sc_gv0, i32 %sc_se)
  %sc_okn = icmp ne ptr %sc_vn, null
  %sc_oke = icmp ne ptr %sc_ve, null
  %sc_okne = and i1 %sc_okn, %sc_oke
  br i1 %sc_okne, label %bi_issc_arr, label %bi_sb_false
bi_issc_arr:
  %sc_nlp = alloca i64, align 8
  %sc_narr = call ptr @val_set_to_array(ptr %arena, ptr %sc_vn, ptr %sc_nlp)
  %sc_nn = load i64, ptr %sc_nlp, align 8
  %sc_triv = icmp sle i64 %sc_nn, 1
  br i1 %sc_triv, label %bi_sb_true, label %bi_issc_edges
bi_issc_edges:
  %sc_elp = alloca i64, align 8
  %sc_earr = call ptr @val_set_to_array(ptr %arena, ptr %sc_ve, ptr %sc_elp)
  %sc_ne = load i64, ptr %sc_elp, align 8
  %sc_no_e = icmp sle i64 %sc_ne, 0
  br i1 %sc_no_e, label %bi_sb_false, label %bi_issc_kind
bi_issc_kind:
  %sc_e0 = load ptr, ptr %sc_earr, align 8
  %sc_e0t = load i32, ptr %sc_e0, align 4
  %sc_undir_b = icmp eq i32 %sc_e0t, 4
  %sc_undir = zext i1 %sc_undir_b to i32
  %sc_limit = select i1 %sc_undir_b, i64 1, i64 %sc_nn
  br label %bi_issc_loop
bi_issc_loop:
  %sc_i = phi i64 [ 0, %bi_issc_kind ], [ %sc_ni, %bi_issc_next ]
  %sc_done = icmp sge i64 %sc_i, %sc_limit
  br i1 %sc_done, label %bi_sb_true, label %bi_issc_bfs
bi_issc_bfs:
  %sc_reach = call i64 @eval_graph_bfs_count(ptr %arena, ptr %sc_narr, i64 %sc_nn, ptr %sc_earr, i64 %sc_ne, i64 %sc_i, i32 %sc_undir)
  %sc_all = icmp eq i64 %sc_reach, %sc_nn
  br i1 %sc_all, label %bi_issc_next, label %bi_sb_false
bi_issc_next:
  %sc_ni = add i64 %sc_i, 1
  br label %bi_issc_loop

  ; --- Graphs: Transpose(G) ---
bi_transpose:
  store i32 1, ptr %out_handled, align 4
  %trp_a0 = load ptr, ptr %args, align 8
  %trp_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %trp_a0)
  %trp_n = icmp eq ptr %trp_v0, null
  br i1 %trp_n, label %ret_null, label %bi_trp_do
bi_trp_do:
  %trp_sn = load i32, ptr @g_sym_f_node, align 4
  %trp_se = load i32, ptr @g_sym_f_edge, align 4
  %trp_vn = call ptr @val_record_get_sym(ptr %trp_v0, i32 %trp_sn)
  %trp_ve = call ptr @val_record_get_sym(ptr %trp_v0, i32 %trp_se)
  %trp_ok1 = icmp ne ptr %trp_vn, null
  %trp_ok2 = icmp ne ptr %trp_ve, null
  %trp_ok = and i1 %trp_ok1, %trp_ok2
  br i1 %trp_ok, label %bi_trp_edges, label %ret_null
bi_trp_edges:
  %trp_elp = alloca i64, align 8
  %trp_earr = call ptr @val_set_to_array(ptr %arena, ptr %trp_ve, ptr %trp_elp)
  %trp_ne = load i64, ptr %trp_elp, align 8
  %trp_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %trp_vec, i8 0, i64 24)
  br label %bi_trp_loop
bi_trp_loop:
  %trp_i = phi i64 [ 0, %bi_trp_edges ], [ %trp_ni, %bi_trp_next ]
  %trp_done = icmp sge i64 %trp_i, %trp_ne
  br i1 %trp_done, label %bi_trp_fin, label %bi_trp_step
bi_trp_step:
  %trp_ep = getelementptr inbounds ptr, ptr %trp_earr, i64 %trp_i
  %trp_e = load ptr, ptr %trp_ep, align 8
  %p_trped = getelementptr inbounds %Val, ptr %trp_e, i32 0, i32 5
  %trped = load ptr, ptr %p_trped, align 8
  %trp_e0 = load ptr, ptr %trped, align 8
  %p_trpe1 = getelementptr inbounds ptr, ptr %trped, i64 1
  %trp_e1 = load ptr, ptr %p_trpe1, align 8
  %trp_pair = alloca [2 x ptr], align 8
  store ptr %trp_e1, ptr %trp_pair, align 8
  %trp_p1 = getelementptr inbounds [2 x ptr], ptr %trp_pair, i64 0, i64 1
  store ptr %trp_e0, ptr %trp_p1, align 8
  %trp_rev = call ptr @val_make_seq(ptr %arena, ptr %trp_pair, i64 2)
  call void @ptrvec_push(ptr %arena, ptr %trp_vec, ptr %trp_rev)
  br label %bi_trp_next
bi_trp_next:
  %trp_ni = add i64 %trp_i, 1
  br label %bi_trp_loop
bi_trp_fin:
  %trp_eitems = load ptr, ptr %trp_vec, align 8
  %p_trpvl = getelementptr inbounds %PtrVec, ptr %trp_vec, i32 0, i32 1
  %trp_vlen = load i64, ptr %p_trpvl, align 8
  %trp_new_e = call ptr @val_make_set(ptr %arena, ptr %trp_eitems, i64 %trp_vlen)
  %trp_kvs = alloca [2 x %KVEntry], align 8
  %trp_kn = call ptr @val_make_str(ptr %arena, i32 %trp_sn)
  %trp_ke = call ptr @val_make_str(ptr %arena, i32 %trp_se)
  store ptr %trp_kn, ptr %trp_kvs, align 8
  %trp_kv0 = getelementptr inbounds %KVEntry, ptr %trp_kvs, i64 0, i32 1
  store ptr %trp_vn, ptr %trp_kv0, align 8
  %trp_kk1 = getelementptr inbounds %KVEntry, ptr %trp_kvs, i64 1, i32 0
  store ptr %trp_ke, ptr %trp_kk1, align 8
  %trp_kv1 = getelementptr inbounds %KVEntry, ptr %trp_kvs, i64 1, i32 1
  store ptr %trp_new_e, ptr %trp_kv1, align 8
  %rv_trp = call ptr @val_make_record(ptr %arena, ptr %trp_kvs, i64 2)
  ret ptr %rv_trp

  ; --- Graphs: IsTreeWithRoot(G, r) ---
bi_istree:
  store i32 1, ptr %out_handled, align 4
  %tw_a0 = load ptr, ptr %args, align 8
  %tw_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %tw_a1 = load ptr, ptr %tw_p1, align 8
  %tw_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %tw_a0)
  %tw_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %tw_a1)
  %tw_ok0 = icmp ne ptr %tw_v0, null
  %tw_ok1 = icmp ne ptr %tw_v1, null
  %tw_ok = and i1 %tw_ok0, %tw_ok1
  br i1 %tw_ok, label %bi_tw_do, label %ret_null
bi_tw_do:
  %tw_sn = load i32, ptr @g_sym_f_node, align 4
  %tw_se = load i32, ptr @g_sym_f_edge, align 4
  %tw_vn = call ptr @val_record_get_sym(ptr %tw_v0, i32 %tw_sn)
  %tw_ve = call ptr @val_record_get_sym(ptr %tw_v0, i32 %tw_se)
  %tw_okn = icmp ne ptr %tw_vn, null
  %tw_oke = icmp ne ptr %tw_ve, null
  %tw_okne = and i1 %tw_okn, %tw_oke
  br i1 %tw_okne, label %bi_tw_chk, label %bi_sb_false
bi_tw_chk:
  %tw_nlp = alloca i64, align 8
  %tw_narr = call ptr @val_set_to_array(ptr %arena, ptr %tw_vn, ptr %tw_nlp)
  %tw_nn = load i64, ptr %tw_nlp, align 8
  %tw_elp = alloca i64, align 8
  %tw_earr = call ptr @val_set_to_array(ptr %arena, ptr %tw_ve, ptr %tw_elp)
  %tw_ne = load i64, ptr %tw_elp, align 8
  %tw_nn1 = sub i64 %tw_nn, 1
  %tw_ecnt_ok = icmp eq i64 %tw_ne, %tw_nn1
  br i1 %tw_ecnt_ok, label %bi_tw_find_r, label %bi_sb_false
bi_tw_find_r:
  %tw_ri = phi i64 [ 0, %bi_tw_chk ], [ %tw_nri, %bi_tw_rnext ]
  %tw_rdone = icmp sge i64 %tw_ri, %tw_nn
  br i1 %tw_rdone, label %bi_sb_false, label %bi_tw_rcmp
bi_tw_rcmp:
  %tw_rp = getelementptr inbounds ptr, ptr %tw_narr, i64 %tw_ri
  %tw_rv = load ptr, ptr %tw_rp, align 8
  %tw_req = call i32 @val_eq(ptr %tw_rv, ptr %tw_v1)
  %tw_rmatch = icmp ne i32 %tw_req, 0
  br i1 %tw_rmatch, label %bi_tw_bfs, label %bi_tw_rnext
bi_tw_rnext:
  %tw_nri = add i64 %tw_ri, 1
  br label %bi_tw_find_r
bi_tw_bfs:
  %tw_reach = call i64 @eval_graph_bfs_count(ptr %arena, ptr %tw_narr, i64 %tw_nn, ptr %tw_earr, i64 %tw_ne, i64 %tw_ri, i32 2)
  %tw_all = icmp eq i64 %tw_reach, %tw_nn
  %tw_b = zext i1 %tw_all to i64
  %rv_tw = call ptr @val_make_bool(ptr %arena, i64 %tw_b)
  ret ptr %rv_tw

  ; --- Apalache: FunAsSeq(f, len, maxLen) ---
bi_funasseq:
  store i32 1, ptr %out_handled, align 4
  %fas_a0 = load ptr, ptr %args, align 8
  %fas_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %fas_a1 = load ptr, ptr %fas_p1, align 8
  %fas_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fas_a0)
  %fas_v1 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fas_a1)
  %fas_ok0 = icmp ne ptr %fas_v0, null
  %fas_ok1 = icmp ne ptr %fas_v1, null
  %fas_ok = and i1 %fas_ok0, %fas_ok1
  br i1 %fas_ok, label %bi_fas_do, label %ret_null
bi_fas_do:
  %fas_t0 = load i32, ptr %fas_v0, align 4
  %fas_t1 = load i32, ptr %fas_v1, align 4
  %fas_lo = icmp sge i32 %fas_t0, 5
  %fas_hi = icmp sle i32 %fas_t0, 7
  %fas_fn = and i1 %fas_lo, %fas_hi
  %fas_i1t = icmp eq i32 %fas_t1, 1
  %fas_valid = and i1 %fas_fn, %fas_i1t
  br i1 %fas_valid, label %bi_fas_go, label %bi_type_err
bi_fas_go:
  %p_fasl = getelementptr inbounds %Val, ptr %fas_v1, i32 0, i32 3
  %fas_len = load i64, ptr %p_fasl, align 8
  %fas_emp = icmp sle i64 %fas_len, 0
  br i1 %fas_emp, label %bi_ra_empty, label %bi_fas_alloc
bi_fas_alloc:
  %fas_bytes = shl i64 %fas_len, 3
  %fas_buf = call ptr @arena_alloc(ptr %arena, i64 %fas_bytes)
  br label %bi_fas_loop
bi_fas_loop:
  %fas_i = phi i64 [ 0, %bi_fas_alloc ], [ %fas_ni, %bi_fas_store ]
  %fas_done = icmp sge i64 %fas_i, %fas_len
  br i1 %fas_done, label %bi_fas_fin, label %bi_fas_step
bi_fas_step:
  %fas_i1 = add i64 %fas_i, 1
  %fas_k1 = call ptr @val_make_int(ptr %arena, i64 %fas_i1)
  %fas_val = call ptr @val_func_apply(ptr %fas_v0, ptr %fas_k1)
  %fas_miss = icmp eq ptr %fas_val, null
  br i1 %fas_miss, label %ret_null, label %bi_fas_store
bi_fas_store:
  %fas_dp = getelementptr inbounds ptr, ptr %fas_buf, i64 %fas_i
  store ptr %fas_val, ptr %fas_dp, align 8
  %fas_ni = add i64 %fas_i, 1
  br label %bi_fas_loop
bi_fas_fin:
  %rv_fas = call ptr @val_make_seq(ptr %arena, ptr %fas_buf, i64 %fas_len)
  ret ptr %rv_fas

  ; --- Apalache: Gen(n) stub ---
bi_gen:
  store i32 1, ptr %out_handled, align 4
  %rv_gen = call ptr @val_make_int(ptr %arena, i64 0)
  ret ptr %rv_gen

  ; --- Apalache: Skolem(e) / Expand(S) / ConstCardinality(e) ---
bi_apa_id:
  store i32 1, ptr %out_handled, align 4
  %aid_a0 = load ptr, ptr %args, align 8
  %aid_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %aid_a0)
  ret ptr %aid_v0

  ; --- Apalache: Guess(S) ---
bi_apa_guess:
  store i32 1, ptr %out_handled, align 4
  %ag_a0 = load ptr, ptr %args, align 8
  %ag_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ag_a0)
  %ag_null = icmp eq ptr %ag_v0, null
  br i1 %ag_null, label %ret_null, label %bi_ag_arr
bi_ag_arr:
  %ag_lp = alloca i64, align 8
  %ag_arr = call ptr @val_set_to_array(ptr %arena, ptr %ag_v0, ptr %ag_lp)
  %ag_len = load i64, ptr %ag_lp, align 8
  %ag_emp = icmp sle i64 %ag_len, 0
  br i1 %ag_emp, label %ret_null, label %bi_ag_ok
bi_ag_ok:
  %ag_res = load ptr, ptr %ag_arr, align 8
  ret ptr %ag_res

  ; --- Apalache: ApaFoldSeqLeft(Op, base, seq) ---
bi_apa_foldseq:
  store i32 1, ptr %out_handled, align 4
  %afs_a0 = load ptr, ptr %args, align 8
  %afs_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %afs_a1 = load ptr, ptr %afs_p1, align 8
  %afs_p2 = getelementptr inbounds ptr, ptr %args, i64 2
  %afs_a2 = load ptr, ptr %afs_p2, align 8
  %afs_base = call ptr @eval_expr(ptr %arena, ptr %env, ptr %afs_a1)
  %afs_seq = call ptr @eval_expr(ptr %arena, ptr %env, ptr %afs_a2)
  %afs_ok0 = icmp ne ptr %afs_base, null
  %afs_ok1 = icmp ne ptr %afs_seq, null
  %afs_ok = and i1 %afs_ok0, %afs_ok1
  br i1 %afs_ok, label %bi_afs_init, label %ret_null
bi_afs_init:
  %afs_sq = call ptr @val_as_seq(ptr %arena, ptr %afs_seq)
  %afs_sq_ok = icmp ne ptr %afs_sq, null
  br i1 %afs_sq_ok, label %bi_afs_go, label %bi_type_err
bi_afs_go:
  %p_afsl = getelementptr inbounds %Val, ptr %afs_sq, i32 0, i32 3
  %afs_len = load i64, ptr %p_afsl, align 8
  %p_afsd = getelementptr inbounds %Val, ptr %afs_sq, i32 0, i32 5
  %afs_dat = load ptr, ptr %p_afsd, align 8
  br label %bi_afs_loop
bi_afs_loop:
  %afs_i = phi i64 [ 0, %bi_afs_go ], [ %afs_ni, %bi_afs_next ]
  %afs_acc = phi ptr [ %afs_base, %bi_afs_go ], [ %afs_nacc, %bi_afs_next ]
  %afs_done = icmp sge i64 %afs_i, %afs_len
  br i1 %afs_done, label %bi_afs_ret, label %bi_afs_step
bi_afs_step:
  %afs_ep = getelementptr inbounds ptr, ptr %afs_dat, i64 %afs_i
  %afs_el = load ptr, ptr %afs_ep, align 8
  %afs_nacc = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %afs_a0, ptr %afs_acc, ptr %afs_el, i64 2, i32 %line)
  %afs_err = icmp eq ptr %afs_nacc, null
  br i1 %afs_err, label %ret_null, label %bi_afs_next
bi_afs_next:
  %afs_ni = add i64 %afs_i, 1
  br label %bi_afs_loop
bi_afs_ret:
  ret ptr %afs_acc

  ; --- Apalache: MkSeq(n, F) ---
bi_apa_mkseq:
  store i32 1, ptr %out_handled, align 4
  %amk_a0 = load ptr, ptr %args, align 8
  %amk_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %amk_a1 = load ptr, ptr %amk_p1, align 8
  %amk_vn = call ptr @eval_expr(ptr %arena, ptr %env, ptr %amk_a0)
  %amk_nn = icmp eq ptr %amk_vn, null
  br i1 %amk_nn, label %ret_null, label %bi_amk_prep
bi_amk_prep:
  %amk_nt = load i32, ptr %amk_vn, align 4
  %amk_ni0 = icmp eq i32 %amk_nt, 1
  br i1 %amk_ni0, label %bi_amk_go, label %bi_type_err
bi_amk_go:
  %p_amkn = getelementptr inbounds %Val, ptr %amk_vn, i32 0, i32 3
  %amk_n = load i64, ptr %p_amkn, align 8
  %amk_emp = icmp sle i64 %amk_n, 0
  br i1 %amk_emp, label %bi_ra_empty, label %bi_amk_alloc
bi_amk_alloc:
  %amk_b = shl i64 %amk_n, 3
  %amk_buf = call ptr @arena_alloc(ptr %arena, i64 %amk_b)
  br label %bi_amk_loop
bi_amk_loop:
  %amk_i = phi i64 [ 0, %bi_amk_alloc ], [ %amk_ni, %bi_amk_store ]
  %amk_done = icmp sge i64 %amk_i, %amk_n
  br i1 %amk_done, label %bi_amk_fin, label %bi_amk_step
bi_amk_step:
  %amk_i1 = add i64 %amk_i, 1
  %amk_iv = call ptr @val_make_int(ptr %arena, i64 %amk_i1)
  %amk_rv = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %amk_a1, ptr %amk_iv, ptr null, i64 1, i32 %line)
  %amk_err = icmp eq ptr %amk_rv, null
  br i1 %amk_err, label %ret_null, label %bi_amk_store
bi_amk_store:
  %amk_dp = getelementptr inbounds ptr, ptr %amk_buf, i64 %amk_i
  store ptr %amk_rv, ptr %amk_dp, align 8
  %amk_ni = add i64 %amk_i, 1
  br label %bi_amk_loop
bi_amk_fin:
  %rv_amk = call ptr @val_make_seq(ptr %arena, ptr %amk_buf, i64 %amk_n)
  ret ptr %rv_amk

  ; --- Apalache: SetAsFun(S) ---
bi_apa_setasfun:
  store i32 1, ptr %out_handled, align 4
  %asf_a0 = load ptr, ptr %args, align 8
  %asf_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %asf_a0)
  %asf_nn = icmp eq ptr %asf_v0, null
  br i1 %asf_nn, label %ret_null, label %bi_asf_prep
bi_asf_prep:
  %asf_lp = alloca i64, align 8
  %asf_arr = call ptr @val_set_to_array(ptr %arena, ptr %asf_v0, ptr %asf_lp)
  %asf_len = load i64, ptr %asf_lp, align 8
  %asf_sbad = icmp slt i64 %asf_len, 0
  br i1 %asf_sbad, label %bi_asf_err, label %bi_asf_chk_e
bi_asf_err:
  %asf_ist = icmp eq i64 %asf_len, -1
  br i1 %asf_ist, label %bi_type_err, label %bi_inf_err
bi_asf_chk_e:
  %asf_emp = icmp sle i64 %asf_len, 0
  br i1 %asf_emp, label %bi_asf_empty, label %bi_asf_alloc
bi_asf_empty:
  %rv_asfe = call ptr @val_make_func(ptr %arena, ptr null, i64 0)
  ret ptr %rv_asfe
bi_asf_alloc:
  %asf_b = shl i64 %asf_len, 4
  %asf_kvs = call ptr @arena_alloc(ptr %arena, i64 %asf_b)
  br label %bi_asf_loop
bi_asf_loop:
  %asf_i = phi i64 [ 0, %bi_asf_alloc ], [ %asf_ni, %bi_asf_next ]
  %asf_done = icmp sge i64 %asf_i, %asf_len
  br i1 %asf_done, label %bi_asf_fin, label %bi_asf_step
bi_asf_step:
  %asf_ep = getelementptr inbounds ptr, ptr %asf_arr, i64 %asf_i
  %asf_pair = load ptr, ptr %asf_ep, align 8
  %p_asfd = getelementptr inbounds %Val, ptr %asf_pair, i32 0, i32 5
  %asf_pd = load ptr, ptr %p_asfd, align 8
  %asf_k = load ptr, ptr %asf_pd, align 8
  %asf_vp = getelementptr inbounds ptr, ptr %asf_pd, i64 1
  %asf_v = load ptr, ptr %asf_vp, align 8
  %asf_kv = getelementptr inbounds %KVEntry, ptr %asf_kvs, i64 %asf_i
  store ptr %asf_k, ptr %asf_kv, align 8
  %asf_kv_v = getelementptr inbounds %KVEntry, ptr %asf_kv, i32 0, i32 1
  store ptr %asf_v, ptr %asf_kv_v, align 8
  br label %bi_asf_next
bi_asf_next:
  %asf_ni = add i64 %asf_i, 1
  br label %bi_asf_loop
bi_asf_fin:
  %rv_asf = call ptr @val_make_func(ptr %arena, ptr %asf_kvs, i64 %asf_len)
  ret ptr %rv_asf

  ; --- VectorClocks: CausalOrder(seq, clockOp, ...) ---
bi_causal_order:
  store i32 1, ptr %out_handled, align 4
  %co_a0 = load ptr, ptr %args, align 8
  %co_p1 = getelementptr inbounds ptr, ptr %args, i64 1
  %co_a1 = load ptr, ptr %co_p1, align 8
  %co_v0 = call ptr @eval_expr(ptr %arena, ptr %env, ptr %co_a0)
  %co_n = icmp eq ptr %co_v0, null
  br i1 %co_n, label %ret_null, label %bi_co_prep
bi_co_prep:
  %co_v0_sq = call ptr @val_as_seq(ptr %arena, ptr %co_v0)
  %co_v0_ok = icmp ne ptr %co_v0_sq, null
  br i1 %co_v0_ok, label %bi_co_len, label %bi_type_err
bi_co_len:
  %p_co_l = getelementptr inbounds %Val, ptr %co_v0_sq, i32 0, i32 3
  %co_len = load i64, ptr %p_co_l, align 8
  %co_triv = icmp sle i64 %co_len, 1
  br i1 %co_triv, label %bi_co_ret_orig, label %bi_co_alloc
bi_co_ret_orig:
  ret ptr %co_v0_sq
bi_co_alloc:
  %p_co_d = getelementptr inbounds %Val, ptr %co_v0_sq, i32 0, i32 5
  %co_src = load ptr, ptr %p_co_d, align 8
  %co_bytes = shl i64 %co_len, 3
  %co_out = call ptr @arena_alloc(ptr %arena, i64 %co_bytes)
  %co_keys = call ptr @arena_alloc(ptr %arena, i64 %co_bytes)
  call ptr @rt_memcpy(ptr %co_out, ptr %co_src, i64 %co_bytes)
  br label %bi_co_kloop
bi_co_kloop:
  %co_i = phi i64 [ 0, %bi_co_alloc ], [ %co_ni, %bi_co_kstore ]
  %co_kdone = icmp sge i64 %co_i, %co_len
  br i1 %co_kdone, label %bi_co_sort_outer, label %bi_co_kbody
bi_co_kbody:
  %co_ep = getelementptr inbounds ptr, ptr %co_out, i64 %co_i
  %co_el = load ptr, ptr %co_ep, align 8
  %co_vc = call ptr @eval_apply_ho_op(ptr %arena, ptr %env, ptr %co_a1, ptr %co_el, ptr null, i64 1, i32 %line)
  %co_vcn = icmp eq ptr %co_vc, null
  br i1 %co_vcn, label %bi_co_kzero, label %bi_co_vsum_init
bi_co_kzero:
  br label %bi_co_kstore
bi_co_vsum_init:
  %p_vcl = getelementptr inbounds %Val, ptr %co_vc, i32 0, i32 3
  %co_vcl = load i64, ptr %p_vcl, align 8
  %p_vcd = getelementptr inbounds %Val, ptr %co_vc, i32 0, i32 5
  %co_vcd = load ptr, ptr %p_vcd, align 8
  br label %bi_co_vsum
bi_co_vsum:
  %co_vi = phi i64 [ 0, %bi_co_vsum_init ], [ %co_nvi, %bi_co_vstep ]
  %co_vs = phi i64 [ 0, %bi_co_vsum_init ], [ %co_nvs, %bi_co_vstep ]
  %co_vd = icmp sge i64 %co_vi, %co_vcl
  br i1 %co_vd, label %bi_co_kstore, label %bi_co_vstep
bi_co_vstep:
  %co_vvp = getelementptr inbounds %KVEntry, ptr %co_vcd, i64 %co_vi, i32 1
  %co_vv = load ptr, ptr %co_vvp, align 8
  %p_vva = getelementptr inbounds %Val, ptr %co_vv, i32 0, i32 3
  %co_vva = load i64, ptr %p_vva, align 8
  %co_nvs = add i64 %co_vs, %co_vva
  %co_nvi = add i64 %co_vi, 1
  br label %bi_co_vsum
bi_co_kstore:
  %co_kv = phi i64 [ 0, %bi_co_kzero ], [ %co_vs, %bi_co_vsum ]
  %co_kp = getelementptr inbounds i64, ptr %co_keys, i64 %co_i
  store i64 %co_kv, ptr %co_kp, align 8
  %co_ni = add i64 %co_i, 1
  br label %bi_co_kloop
bi_co_sort_outer:
  %co_si = phi i64 [ 1, %bi_co_kloop ], [ %co_nsi, %bi_co_sort_place ]
  %co_sd = icmp sge i64 %co_si, %co_len
  br i1 %co_sd, label %bi_co_fin, label %bi_co_sort_pick
bi_co_sort_pick:
  %co_skp = getelementptr inbounds i64, ptr %co_keys, i64 %co_si
  %co_sk = load i64, ptr %co_skp, align 8
  %co_svp = getelementptr inbounds ptr, ptr %co_out, i64 %co_si
  %co_sv = load ptr, ptr %co_svp, align 8
  %co_sj0 = sub i64 %co_si, 1
  br label %bi_co_sort_inner
bi_co_sort_inner:
  %co_sj = phi i64 [ %co_sj0, %bi_co_sort_pick ], [ %co_nsj, %bi_co_sort_shift ]
  %co_sneg = icmp slt i64 %co_sj, 0
  br i1 %co_sneg, label %bi_co_sort_place, label %bi_co_sort_cmp
bi_co_sort_cmp:
  %co_cjp = getelementptr inbounds i64, ptr %co_keys, i64 %co_sj
  %co_cj = load i64, ptr %co_cjp, align 8
  %co_gt = icmp sgt i64 %co_cj, %co_sk
  br i1 %co_gt, label %bi_co_sort_shift, label %bi_co_sort_place
bi_co_sort_shift:
  %co_sj1 = add i64 %co_sj, 1
  %co_dkp = getelementptr inbounds i64, ptr %co_keys, i64 %co_sj1
  store i64 %co_cj, ptr %co_dkp, align 8
  %co_svp_j = getelementptr inbounds ptr, ptr %co_out, i64 %co_sj
  %co_sv_j = load ptr, ptr %co_svp_j, align 8
  %co_dvp = getelementptr inbounds ptr, ptr %co_out, i64 %co_sj1
  store ptr %co_sv_j, ptr %co_dvp, align 8
  %co_nsj = sub i64 %co_sj, 1
  br label %bi_co_sort_inner
bi_co_sort_place:
  %co_pj = add i64 %co_sj, 1
  %co_pkp = getelementptr inbounds i64, ptr %co_keys, i64 %co_pj
  store i64 %co_sk, ptr %co_pkp, align 8
  %co_pvp = getelementptr inbounds ptr, ptr %co_out, i64 %co_pj
  store ptr %co_sv, ptr %co_pvp, align 8
  %co_nsi = add i64 %co_si, 1
  br label %bi_co_sort_outer
bi_co_fin:
  %rv_co = call ptr @val_make_seq(ptr %arena, ptr %co_out, i64 %co_len)
  ret ptr %rv_co

not_builtin:
  ret ptr null

ret_null:
  ret ptr null

bi_type_err:
  %bt_e = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %bt_e

bi_inf_err:
  %bi_e = call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret ptr %bi_e
}

; -----------------------------------------------------------------------------
; Pure 0-arg Operator Analysis & Memoization Helpers
; -----------------------------------------------------------------------------
define internal i32 @env_has_subst(ptr %env) {
entry:
  %p_fl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %fl = load i32, ptr %p_fl, align 4
  %sbit = and i32 %fl, 32
  %is_s = icmp ne i32 %sbit, 0
  %res = zext i1 %is_s to i32
  ret i32 %res
}

; Returns 1 if node contains AST_PRIME, AST_UNCHANGED, UOP_ENABLED, or temporal ops.
define internal i32 @ast_has_prime_or_action(ptr %node) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_0_nc, label %chk_hc

chk_hc:
  %np_i = ptrtoint ptr %node to i64
  %np_sh = lshr i64 %np_i, 4
  %hc_idx = and i64 %np_sh, 4095
  %hc_np = getelementptr inbounds [4096 x ptr], ptr @g_has_act_node, i64 0, i64 %hc_idx
  %hc_n = load ptr, ptr %hc_np, align 8
  %hc_hit = icmp eq ptr %hc_n, %node
  br i1 %hc_hit, label %hc_ret, label %sw

hc_ret:
  %hc_rp = getelementptr inbounds [4096 x i8], ptr @g_has_act_res, i64 0, i64 %hc_idx
  %hc_r8 = load i8, ptr %hc_rp, align 1
  %hc_r32 = zext i8 %hc_r8 to i32
  ret i32 %hc_r32

ret_0_nc:
  ret i32 0

sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %chk_children [
    i32 1,  label %ret_0
    i32 2,  label %ret_0
    i32 3,  label %ret_0
    i32 4,  label %chk_id_jt
    i32 7,  label %ret_0
    i32 5,  label %ret_1
    i32 18, label %ret_1
    i32 41, label %ret_1
    i32 45, label %ret_1
    i32 46, label %ret_1
    i32 10, label %chk_unary
    i32 40, label %chk_call_se
  ]

chk_id_jt:
  %p_jts = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %jts = load i32, ptr %p_jts, align 4
  %s_jt = load i32, ptr @g_sym_JavaTime, align 4
  %is_jt = icmp eq i32 %jts, %s_jt
  %s_tr = load i32, ptr @g_sym_Trace, align 4
  %is_tr = icmp eq i32 %jts, %s_tr
  %is_jtr = or i1 %is_jt, %is_tr
  br i1 %is_jtr, label %ret_1, label %ret_0

chk_call_se:
  %p_cs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %cs = load i32, ptr %p_cs, align 4
  %s_pr = load i32, ptr @g_sym_Print, align 4
  %s_pt = load i32, ptr @g_sym_PrintT, align 4
  %s_as = load i32, ptr @g_sym_Assert, align 4
  %s_tg = load i32, ptr @g_sym_TLCGet, align 4
  %s_ts = load i32, ptr @g_sym_TLCSet, align 4
  %s_re = load i32, ptr @g_sym_RandomElement, align 4
  %se1 = icmp eq i32 %cs, %s_pr
  %se2 = icmp eq i32 %cs, %s_pt
  %se3 = icmp eq i32 %cs, %s_as
  %se4 = icmp eq i32 %cs, %s_tg
  %se5 = icmp eq i32 %cs, %s_ts
  %se6 = icmp eq i32 %cs, %s_re
  %so1 = or i1 %se1, %se2
  %so2 = or i1 %se3, %se4
  %so3 = or i1 %se5, %se6
  %so12 = or i1 %so1, %so2
  %has_se = or i1 %so12, %so3
  br i1 %has_se, label %ret_1, label %chk_items

chk_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_en = icmp eq i32 %uop, 6
  %is_un = icmp eq i32 %uop, 7
  %bad_u = or i1 %is_en, %is_un
  br i1 %bad_u, label %ret_1, label %chk_children

chk_children:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call i32 @ast_has_prime_or_action(ptr %c0)
  %b0 = icmp ne i32 %r0, 0
  br i1 %b0, label %ret_1, label %chk_c1

chk_c1:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %r1 = call i32 @ast_has_prime_or_action(ptr %c1)
  %b1 = icmp ne i32 %r1, 0
  br i1 %b1, label %ret_1, label %chk_c2

chk_c2:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  %r2 = call i32 @ast_has_prime_or_action(ptr %c2)
  %b2 = icmp ne i32 %r2, 0
  br i1 %b2, label %ret_1, label %chk_items

chk_items:
  ; Skip items for AST_BOUND (22) and AST_OP_DEF (42) whose items are i32[] sym_ids!
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_i = or i1 %is_bnd, %is_opd
  br i1 %skip_i, label %ret_0, label %loop_init

loop_init:
  %p_items = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %items = load ptr, ptr %p_items, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_i = icmp ne ptr %items, null
  br i1 %has_i, label %loop, label %ret_0

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_0, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %items, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %rs = call i32 @ast_has_prime_or_action(ptr %sub)
  %bs = icmp ne i32 %rs, 0
  br i1 %bs, label %ret_1, label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_1:
  store ptr %node, ptr %hc_np, align 8
  %hc_r1p = getelementptr inbounds [4096 x i8], ptr @g_has_act_res, i64 0, i64 %hc_idx
  store i8 1, ptr %hc_r1p, align 1
  ret i32 1

ret_0:
  store ptr %node, ptr %hc_np, align 8
  %hc_r0p = getelementptr inbounds [4096 x i8], ptr @g_has_act_res, i64 0, i64 %hc_idx
  store i8 0, ptr %hc_r0p, align 1
  ret i32 0
}

; Conservative purity check: returns 1 iff `node` does not depend on any state variable,
; prime, ENABLED, UNCHANGED, INSTANCE/module ref, or side-effecting TLC operator.
; Helper: returns 1 if %node (recursively) mentions AST_IDENT with op_or_sym == %sym (depth-capped)
define internal i32 @ast_uses_sym(ptr %node, i32 %sym, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 32
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret_0, label %chk

chk:
  %nd = add i32 %depth, 1
  %p_k = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 0
  %k = load i32, ptr %p_k, align 4
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %chk_id, label %chk_c0

chk_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %eq = icmp eq i32 %s, %sym
  %r_id = zext i1 %eq to i32
  ret i32 %r_id

chk_c0:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call i32 @ast_uses_sym(ptr %c0, i32 %sym, i32 %nd)
  %b0 = icmp ne i32 %r0, 0
  br i1 %b0, label %ret_1, label %chk_c1

chk_c1:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %r1 = call i32 @ast_uses_sym(ptr %c1, i32 %sym, i32 %nd)
  %b1 = icmp ne i32 %r1, 0
  br i1 %b1, label %ret_1, label %chk_c2

chk_c2:
  %is_call = icmp eq i32 %k, 40
  br i1 %is_call, label %chk_items, label %do_c2

do_c2:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  %r2 = call i32 @ast_uses_sym(ptr %c2, i32 %sym, i32 %nd)
  %b2 = icmp ne i32 %r2, 0
  br i1 %b2, label %ret_1, label %chk_items

chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip = or i1 %is_bnd, %is_opd
  br i1 %skip, label %ret_0, label %loop_init

loop_init:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_it = icmp ne ptr %it, null
  br i1 %has_it, label %loop, label %ret_0

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_0, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %it, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %rs = call i32 @ast_uses_sym(ptr %sub, i32 %sym, i32 %nd)
  %bs = icmp ne i32 %rs, 0
  br i1 %bs, label %ret_1, label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_1:
  ret i32 1

ret_0:
  ret i32 0
}

@g_pc_shadow_syms = internal global [64 x i32] zeroinitializer
@g_pc_shadow_cnt  = internal global i32 0

define internal void @pc_shadow_push_bound(ptr %bnd) {
entry:
  %is_n = icmp eq ptr %bnd, null
  br i1 %is_n, label %done, label %chk

chk:
  %p_cnt = getelementptr inbounds %AstNode, ptr %bnd, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %p_it = getelementptr inbounds %AstNode, ptr %bnd, i32 0, i32 8
  %it = load ptr, ptr %p_it, align 8
  %has_it = icmp ne ptr %it, null
  %has_cnt = icmp sgt i64 %cnt, 0
  %use_arr = and i1 %has_it, %has_cnt
  br i1 %use_arr, label %loop, label %single

single:
  %p_s = getelementptr inbounds %AstNode, ptr %bnd, i32 0, i32 1
  %s = load i32, ptr %p_s, align 4
  %cur = load i32, ptr @g_pc_shadow_cnt, align 4
  %ok = icmp slt i32 %cur, 64
  br i1 %ok, label %st1, label %done

st1:
  %cur64 = sext i32 %cur to i64
  %slot = getelementptr inbounds [64 x i32], ptr @g_pc_shadow_syms, i64 0, i64 %cur64
  store i32 %s, ptr %slot, align 4
  %nc = add i32 %cur, 1
  store i32 %nc, ptr @g_pc_shadow_cnt, align 4
  ret void

loop:
  %i = phi i64 [ 0, %chk ], [ %ni, %next ]
  %ldone = icmp sge i64 %i, %cnt
  br i1 %ldone, label %done, label %lbody

lbody:
  %ps = getelementptr inbounds i32, ptr %it, i64 %i
  %sv = load i32, ptr %ps, align 4
  %c2 = load i32, ptr @g_pc_shadow_cnt, align 4
  %ok2 = icmp slt i32 %c2, 64
  br i1 %ok2, label %st2, label %next

st2:
  %c2_64 = sext i32 %c2 to i64
  %sl2 = getelementptr inbounds [64 x i32], ptr @g_pc_shadow_syms, i64 0, i64 %c2_64
  store i32 %sv, ptr %sl2, align 4
  %nc2 = add i32 %c2, 1
  store i32 %nc2, ptr @g_pc_shadow_cnt, align 4
  br label %next

next:
  %ni = add i64 %i, 1
  br label %loop

done:
  ret void
}

define internal i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %node, i32 %depth) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_1, label %chk_depth

chk_depth:
  %too_deep = icmp sgt i32 %depth, 24
  br i1 %too_deep, label %ret_0, label %sw

sw:
  %k = load i32, ptr %node, align 4
  %nd = add i32 %depth, 1
  switch i32 %k, label %chk_children [
    i32 1,  label %ret_1
    i32 2,  label %ret_1
    i32 3,  label %ret_1
    i32 7,  label %ret_1
    i32 5,  label %ret_0
    i32 6,  label %ret_0
    i32 18, label %ret_0
    i32 41, label %ret_0
    i32 45, label %ret_0
    i32 46, label %ret_0
    i32 4,  label %chk_ident
    i32 10, label %chk_unary
    i32 20, label %chk_multi_bnd
    i32 21, label %chk_single_bnd
    i32 24, label %chk_single_bnd
    i32 25, label %chk_multi_bnd
    i32 34, label %chk_multi_bnd
    i32 40, label %chk_call
  ]

chk_single_bnd:
  %p_sb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sb = load ptr, ptr %p_sb, align 8
  %p_sb_d = getelementptr inbounds %AstNode, ptr %sb, i32 0, i32 5
  %sb_d = load ptr, ptr %p_sb_d, align 8
  %rsbd = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %sb_d, i32 %nd)
  %sbd_ok = icmp ne i32 %rsbd, 0
  br i1 %sbd_ok, label %sb_body, label %ret_0

sb_body:
  %sb_old = load i32, ptr @g_pc_shadow_cnt, align 4
  call void @pc_shadow_push_bound(ptr %sb)
  %p_sbp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %sbp = load ptr, ptr %p_sbp, align 8
  %rsbp = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %sbp, i32 %nd)
  store i32 %sb_old, ptr @g_pc_shadow_cnt, align 4
  ret i32 %rsbp

chk_multi_bnd:
  %p_mbi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %mbi = load ptr, ptr %p_mbi, align 8
  %p_mbc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %mbc = load i64, ptr %p_mbc, align 8
  %mb_old = load i32, ptr @g_pc_shadow_cnt, align 4
  br label %mb_loop

mb_loop:
  %mbi_i = phi i64 [ 0, %chk_multi_bnd ], [ %mbi_ni, %mb_next ]
  %mb_done = icmp sge i64 %mbi_i, %mbc
  br i1 %mb_done, label %mb_body, label %mb_dom

mb_dom:
  %mb_sl = getelementptr inbounds ptr, ptr %mbi, i64 %mbi_i
  %mb_b = load ptr, ptr %mb_sl, align 8
  %p_mbd = getelementptr inbounds %AstNode, ptr %mb_b, i32 0, i32 5
  %mbd = load ptr, ptr %p_mbd, align 8
  %rmbd = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %mbd, i32 %nd)
  %mbd_ok = icmp ne i32 %rmbd, 0
  br i1 %mbd_ok, label %mb_push, label %mb_fail

mb_push:
  call void @pc_shadow_push_bound(ptr %mb_b)
  br label %mb_next

mb_next:
  %mbi_ni = add i64 %mbi_i, 1
  br label %mb_loop

mb_body:
  %p_mbe = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %mbe = load ptr, ptr %p_mbe, align 8
  %rmbe = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %mbe, i32 %nd)
  store i32 %mb_old, ptr @g_pc_shadow_cnt, align 4
  ret i32 %rmbe

mb_fail:
  store i32 %mb_old, ptr @g_pc_shadow_cnt, align 4
  ret i32 0

chk_ident:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %sh_cnt = load i32, ptr @g_pc_shadow_cnt, align 4
  br label %sh_scan

sh_scan:
  %shi = phi i32 [ 0, %chk_ident ], [ %shni, %sh_next ]
  %sh_done = icmp sge i32 %shi, %sh_cnt
  br i1 %sh_done, label %sh_miss, label %sh_body

sh_body:
  %shi64 = sext i32 %shi to i64
  %sh_sl = getelementptr inbounds [64 x i32], ptr @g_pc_shadow_syms, i64 0, i64 %shi64
  %sh_v = load i32, ptr %sh_sl, align 4
  %sh_eq = icmp eq i32 %sh_v, %isym
  br i1 %sh_eq, label %ret_1, label %sh_next

sh_next:
  %shni = add i32 %shi, 1
  br label %sh_scan

sh_miss:
  %vidx = call i32 @module_find_var(ptr %rmod, i32 %isym)
  %is_var = icmp sge i32 %vidx, 0
  br i1 %is_var, label %ret_0, label %id_chk_jt

id_chk_jt:
  %s_jt = load i32, ptr @g_sym_JavaTime, align 4
  %is_jt = icmp eq i32 %isym, %s_jt
  br i1 %is_jt, label %ret_0, label %id_chk_op

id_chk_op:
  %sub_op = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_sop = icmp ne ptr %sub_op, null
  br i1 %has_sop, label %id_rec_op, label %id_chk_inst

id_rec_op:
  %p_sbody = getelementptr inbounds %AstNode, ptr %sub_op, i32 0, i32 5
  %sbody = load ptr, ptr %p_sbody, align 8
  %rop = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %sbody, i32 %nd)
  ret i32 %rop

id_chk_inst:
  ; If mod has unnamed instances, be conservative for unknown idents that aren't consts/overrides
  %c1 = call i32 @module_find_const(ptr %mod, i32 %isym)
  %c2 = call i32 @module_find_const(ptr %rmod, i32 %isym)
  %is_c1 = icmp sge i32 %c1, 0
  %is_c2 = icmp sge i32 %c2, 0
  %is_c = or i1 %is_c1, %is_c2
  br i1 %is_c, label %ret_1, label %id_chk_ovr

id_chk_ovr:
  %ov = call ptr @eval_lookup_cfg_ovr(i32 %isym)
  %has_ov = icmp ne ptr %ov, null
  br i1 %has_ov, label %ret_1, label %id_chk_ni

id_chk_ni:
  %p_ni = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %ni = load i64, ptr %p_ni, align 8
  %no_inst = icmp eq i64 %ni, 0
  br i1 %no_inst, label %ret_1, label %id_inst_scan_init

id_inst_scan_init:
  ; Only be conservative if mod has an unnamed INSTANCE with WITH substs or a stateful sub-module
  %p_inarr = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %inarr = load ptr, ptr %p_inarr, align 8
  br label %id_inst_scan

id_inst_scan:
  %ii = phi i64 [ 0, %id_inst_scan_init ], [ %ini, %id_inst_next ]
  %idone = icmp sge i64 %ii, %ni
  br i1 %idone, label %ret_1, label %id_inst_body

id_inst_body:
  %islot = getelementptr inbounds ptr, ptr %inarr, i64 %ii
  %inode = load ptr, ptr %islot, align 8
  %p_ialias = getelementptr inbounds %AstNode, ptr %inode, i32 0, i32 4
  %ialias = load i64, ptr %p_ialias, align 8
  %is_un_i = icmp eq i64 %ialias, 0
  br i1 %is_un_i, label %id_inst_chk_sub, label %id_inst_next

id_inst_chk_sub:
  %p_iscnt = getelementptr inbounds %AstNode, ptr %inode, i32 0, i32 9
  %iscnt = load i64, ptr %p_iscnt, align 8
  %has_sub_i = icmp sgt i64 %iscnt, 0
  br i1 %has_sub_i, label %ret_0, label %id_inst_chk_mod

id_inst_chk_mod:
  %p_im_sym = getelementptr inbounds %AstNode, ptr %inode, i32 0, i32 1
  %im_sym = load i32, ptr %p_im_sym, align 4
  %im_sub = call ptr @mod_find_submod(ptr %mod, i32 %im_sym)
  %has_im_sub = icmp ne ptr %im_sub, null
  br i1 %has_im_sub, label %id_inst_chk_vars, label %id_inst_next

id_inst_chk_vars:
  %p_im_nv = getelementptr inbounds %Module, ptr %im_sub, i32 0, i32 1
  %im_nv = load i32, ptr %p_im_nv, align 4
  %im_has_v = icmp sgt i32 %im_nv, 0
  br i1 %im_has_v, label %ret_0, label %id_inst_next

id_inst_next:
  %ini = add i64 %ii, 1
  br label %id_inst_scan

chk_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_en = icmp eq i32 %uop, 6
  %is_un = icmp eq i32 %uop, 7
  %bad_u = or i1 %is_en, %is_un
  br i1 %bad_u, label %ret_0, label %chk_children

chk_call:
  %p_csym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %s_pr = load i32, ptr @g_sym_Print, align 4
  %s_pt = load i32, ptr @g_sym_PrintT, align 4
  %s_as = load i32, ptr @g_sym_Assert, align 4
  %s_tg = load i32, ptr @g_sym_TLCGet, align 4
  %s_ts = load i32, ptr @g_sym_TLCSet, align 4
  %s_re = load i32, ptr @g_sym_RandomElement, align 4
  %b1 = icmp eq i32 %csym, %s_pr
  %b2 = icmp eq i32 %csym, %s_pt
  %b3 = icmp eq i32 %csym, %s_as
  %b4 = icmp eq i32 %csym, %s_tg
  %b5 = icmp eq i32 %csym, %s_ts
  %o1 = or i1 %b1, %b2
  %o2 = or i1 %b3, %b4
  %o12 = or i1 %o1, %o2
  %impure_call = or i1 %o12, %b5
  br i1 %impure_call, label %ret_0, label %call_chk_op

call_chk_op:
  %cop = call ptr @module_find_op(ptr %mod, i32 %csym)
  %has_cop = icmp ne ptr %cop, null
  br i1 %has_cop, label %call_rec_op, label %chk_children

call_rec_op:
  %cp_old = load i32, ptr @g_pc_shadow_cnt, align 4
  call void @pc_shadow_push_bound(ptr %cop)
  %p_cbody = getelementptr inbounds %AstNode, ptr %cop, i32 0, i32 5
  %cbody = load ptr, ptr %p_cbody, align 8
  %rcop = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %cbody, i32 %nd)
  store i32 %cp_old, ptr @g_pc_shadow_cnt, align 4
  %cop_ok = icmp ne i32 %rcop, 0
  br i1 %cop_ok, label %chk_children, label %ret_0

chk_children:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %c0, i32 %nd)
  %ok0 = icmp ne i32 %r0, 0
  br i1 %ok0, label %chk_c1, label %ret_0

chk_c1:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %ch1 = load ptr, ptr %p_c1, align 8
  %r1 = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %ch1, i32 %nd)
  %ok1 = icmp ne i32 %r1, 0
  br i1 %ok1, label %chk_c2, label %ret_0

chk_c2:
  ; Skip child2 on AST_CALL (40) where child2 stores the resolved target AST_OP_DEF
  %is_call_c2 = icmp eq i32 %k, 40
  br i1 %is_call_c2, label %chk_items, label %do_chk_c2

do_chk_c2:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %ch2 = load ptr, ptr %p_c2, align 8
  %r2 = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %ch2, i32 %nd)
  %ok2 = icmp ne i32 %r2, 0
  br i1 %ok2, label %chk_items, label %ret_0

chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_i = or i1 %is_bnd, %is_opd
  br i1 %skip_i, label %ret_1, label %loop_init

loop_init:
  %p_items = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %items = load ptr, ptr %p_items, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_i = icmp ne ptr %items, null
  br i1 %has_i, label %loop, label %ret_1

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni_l, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_1, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %items, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %rs = call i32 @ast_is_pure_const(ptr %mod, ptr %rmod, ptr %sub, i32 %nd)
  %oks = icmp ne i32 %rs, 0
  br i1 %oks, label %next, label %ret_0

next:
  %ni_l = add i64 %i, 1
  br label %loop

ret_1:
  ret i32 1

ret_0:
  ret i32 0
}

; Lookup (op_def, mod) in pure cache. Writes state (0=miss, 1=pure hit, 2=impure) to *out_state.
define internal ptr @pure_cache_lookup(ptr %op_def, ptr %mod, ptr %out_state) {
entry:
  %cnt = load i64, ptr @g_pure_cache_cnt, align 8
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %miss, label %body

body:
  %op_p = getelementptr inbounds [256 x ptr], ptr @g_pure_cache_ops, i64 0, i64 %i
  %o = load ptr, ptr %op_p, align 8
  %eq_o = icmp eq ptr %o, %op_def
  br i1 %eq_o, label %chk_mod, label %next

chk_mod:
  %mp = getelementptr inbounds [256 x ptr], ptr @g_pure_cache_mods, i64 0, i64 %i
  %m = load ptr, ptr %mp, align 8
  %eq_m = icmp eq ptr %m, %mod
  br i1 %eq_m, label %hit, label %next

hit:
  %sp = getelementptr inbounds [256 x i8], ptr @g_pure_cache_state, i64 0, i64 %i
  %st = load i8, ptr %sp, align 1
  %st32 = zext i8 %st to i32
  store i32 %st32, ptr %out_state, align 4
  %vp = getelementptr inbounds [256 x ptr], ptr @g_pure_cache_vals, i64 0, i64 %i
  %v = load ptr, ptr %vp, align 8
  ret ptr %v

next:
  %ni = add i64 %i, 1
  br label %loop

miss:
  store i32 0, ptr %out_state, align 4
  ret ptr null
}

define internal void @pure_cache_store(ptr %op_def, ptr %mod, ptr %val, i8 %state) {
entry:
  %cnt = load i64, ptr @g_pure_cache_cnt, align 8
  %has_room = icmp slt i64 %cnt, 256
  br i1 %has_room, label %do_store, label %ret_blk

do_store:
  %op_p = getelementptr inbounds [256 x ptr], ptr @g_pure_cache_ops, i64 0, i64 %cnt
  store ptr %op_def, ptr %op_p, align 8
  %mp = getelementptr inbounds [256 x ptr], ptr @g_pure_cache_mods, i64 0, i64 %cnt
  store ptr %mod, ptr %mp, align 8
  %vp = getelementptr inbounds [256 x ptr], ptr @g_pure_cache_vals, i64 0, i64 %cnt
  store ptr %val, ptr %vp, align 8
  %sp = getelementptr inbounds [256 x i8], ptr @g_pure_cache_state, i64 0, i64 %cnt
  store i8 %state, ptr %sp, align 1
  %ncnt = add i64 %cnt, 1
  store i64 %ncnt, ptr @g_pure_cache_cnt, align 8
  br label %ret_blk

ret_blk:
  ret void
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
  %dk = load i32, ptr %def, align 4
  %is_linst = icmp eq i32 %dk, 43
  br i1 %is_linst, label %push_linst, label %push_one_op

push_linst:
  %p_lial = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 4
  %lial64 = load i64, ptr %p_lial, align 8
  %lial = trunc i64 %lial64 to i32
  %nenv_li = alloca %Env, align 8
  call void @env_push(ptr %nenv_li, ptr %env, i32 %lial, ptr %def, i32 2)
  %nidx_li = add i64 %idx, 1
  %rli = call ptr @eval_let_rec(ptr %arena, ptr %nenv_li, ptr %defs, i64 %ndefs, i64 %nidx_li, ptr %body)
  ret ptr %rli

push_one_op:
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
  %old_lr = call ptr @loc_swap(i32 %sym, ptr null)
  %nidx_r = add i64 %idx, 1
  %rr = call ptr @eval_let_rec(ptr %arena, ptr %nenv_r, ptr %defs, i64 %ndefs, i64 %nidx_r, ptr %body)
  call void @loc_restore(i32 %sym, ptr %old_lr)
  ret ptr %rr

push_norm:
  %p_dnp = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 9
  %dnp = load i64, ptr %p_dnp, align 8
  %is_0arg = icmp eq i64 %dnp, 0
  %not_rec = icmp eq i32 %is_rec, 0
  %can_thunk = and i1 %is_0arg, %not_rec
  br i1 %can_thunk, label %chk_thunk_pure, label %push_op_def

chk_thunk_pure:
  %has_pr = call i32 @ast_has_prime_or_action(ptr %db)
  %is_pure_l = icmp eq i32 %has_pr, 0
  br i1 %is_pure_l, label %push_thunk, label %push_op_def

push_thunk:
  %tb = alloca %ThunkBinding, align 8
  store ptr %def, ptr %tb, align 8
  %p_tcv = getelementptr inbounds %ThunkBinding, ptr %tb, i32 0, i32 1
  store ptr null, ptr %p_tcv, align 8
  %p_tde = getelementptr inbounds %ThunkBinding, ptr %tb, i32 0, i32 2
  store ptr %env, ptr %p_tde, align 8
  %nenv_t = alloca %Env, align 8
  call void @env_push(ptr %nenv_t, ptr %env, i32 %sym, ptr %tb, i32 16)
  %old_lt = call ptr @loc_swap(i32 %sym, ptr null)
  %nidx_t = add i64 %idx, 1
  %rt = call ptr @eval_let_rec(ptr %arena, ptr %nenv_t, ptr %defs, i64 %ndefs, i64 %nidx_t, ptr %body)
  call void @loc_restore(i32 %sym, ptr %old_lt)
  ret ptr %rt

push_op_def:
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %sym, ptr %def, i32 2)
  %old_lo = call ptr @loc_swap(i32 %sym, ptr null)
  %nidx = add i64 %idx, 1
  %r = call ptr @eval_let_rec(ptr %arena, ptr %nenv, ptr %defs, i64 %ndefs, i64 %nidx, ptr %body)
  call void @loc_restore(i32 %sym, ptr %old_lo)
  ret ptr %r
}

; -----------------------------------------------------------------------------
; Helper: push INSTANCE WITH substitutions onto stack %Env and invoke op_def
; -----------------------------------------------------------------------------
; Recursive helper for multi-level chained INSTANCE refs: A!B!C!Op(args)
; Walks links[idx..nlinks-1], pushing each INSTANCE's WITH substitutions and switching module.
define internal ptr @eval_mod_ref_chain_subst(ptr %arena, ptr %outer_env, ptr %cur_env, ptr %substs, i64 %nsubst, i64 %sidx, ptr %next_mod, ptr %links, i64 %lidx, i64 %nlinks, i32 %leaf_op, ptr %arg_nodes, i64 %argc, i32 %line) {
entry:
  %done = icmp sge i64 %sidx, %nsubst
  br i1 %done, label %advance, label %push_s

advance:
  %menv = alloca %Env, align 8
  call void @env_push(ptr %menv, ptr %cur_env, i32 0, ptr null, i32 32)
  store ptr %next_mod, ptr %menv, align 8
  %nlidx = add i64 %lidx, 1
  %res = call ptr @eval_mod_ref_chain_step(ptr %arena, ptr %menv, ptr %links, i64 %nlidx, i64 %nlinks, i32 %leaf_op, ptr %arg_nodes, i64 %argc, i32 %line)
  ret ptr %res

push_s:
  %slot = getelementptr inbounds ptr, ptr %substs, i64 %sidx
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
  call void @env_push(ptr %nenv, ptr %cur_env, i32 %lsym, ptr %sb, i32 36)
  %nsidx = add i64 %sidx, 1
  %r = call ptr @eval_mod_ref_chain_subst(ptr %arena, ptr %outer_env, ptr %nenv, ptr %substs, i64 %nsubst, i64 %nsidx, ptr %next_mod, ptr %links, i64 %lidx, i64 %nlinks, i32 %leaf_op, ptr %arg_nodes, i64 %argc, i32 %line)
  ret ptr %r
}

define internal ptr @eval_mod_ref_chain_step(ptr %arena, ptr %env, ptr %links, i64 %lidx, i64 %nlinks, i32 %leaf_op, ptr %arg_nodes, i64 %argc, i32 %line) {
entry:
  %cmod = load ptr, ptr %env, align 8
  %rmod = call ptr @env_root_module(ptr %env)
  %at_leaf = icmp sge i64 %lidx, %nlinks
  br i1 %at_leaf, label %eval_leaf, label %step_inst

step_inst:
  %lsp = getelementptr inbounds i32, ptr %links, i64 %lidx
  %lsym = load i32, ptr %lsp, align 4
  %in0 = call ptr @mod_find_instance(ptr %cmod, i32 %lsym)
  %h0 = icmp ne ptr %in0, null
  br i1 %h0, label %use_inst, label %try_root_inst
try_root_inst:
  %in1 = call ptr @mod_find_instance(ptr %rmod, i32 %lsym)
  %h1 = icmp ne ptr %in1, null
  br i1 %h1, label %use_inst, label %err_inst
use_inst:
  %inst_n = phi ptr [ %in0, %step_inst ], [ %in1, %try_root_inst ]
  %p_im = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 1
  %im_sym = load i32, ptr %p_im, align 4
  %tmod = call ptr @mod_find_submod(ptr %rmod, i32 %im_sym)
  %tm_ok = icmp ne ptr %tmod, null
  br i1 %tm_ok, label %push_substs, label %err_inst
push_substs:
  %p_isub = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 8
  %isub = load ptr, ptr %p_isub, align 8
  %p_isc = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 9
  %isc = load i64, ptr %p_isc, align 8
  %res = call ptr @eval_mod_ref_chain_subst(ptr %arena, ptr %env, ptr %env, ptr %isub, i64 %isc, i64 0, ptr %tmod, ptr %links, i64 %lidx, i64 %nlinks, i32 %leaf_op, ptr %arg_nodes, i64 %argc, i32 %line)
  ret ptr %res

eval_leaf:
  %iop = call ptr @module_find_op(ptr %cmod, i32 %leaf_op)
  %iop_ok = icmp ne ptr %iop, null
  br i1 %iop_ok, label %do_call, label %err_op
do_call:
  %p_psyms = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 8
  %psyms = load ptr, ptr %p_psyms, align 8
  %p_np = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %p_body = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %body = load ptr, ptr %p_body, align 8
  %rv = call ptr @eval_call_op_bind(ptr %arena, ptr %env, ptr %env, ptr %psyms, i64 %np, i64 0, ptr %arg_nodes, i64 %argc, ptr %body)
  ret ptr %rv

err_inst:
  %ei = call ptr @eval_err(ptr @.str_err_inst, i32 %line)
  ret ptr %ei
err_op:
  %eo = call ptr @eval_err(ptr @.str_err_op, i32 %line)
  ret ptr %eo
}

define internal ptr @eval_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %cur_env, ptr %substs, i64 %nsubst, i64 %idx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, i32 %line) {
entry:
  %done = icmp sge i64 %idx, %nsubst
  br i1 %done, label %invoke, label %push_one

invoke:
  ; Set module to target_mod on a fresh frame (setting ENV_FLAG_SUBST=32 so implicit INSTANCE vars resolve via outer/root module)
  %menv = alloca %Env, align 8
  call void @env_push(ptr %menv, ptr %cur_env, i32 0, ptr null, i32 32)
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
  call void @env_push(ptr %nenv, ptr %cur_env, i32 %lsym, ptr %sb, i32 36)
  %nidx = add i64 %idx, 1
  %r = call ptr @eval_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %nenv, ptr %substs, i64 %nsubst, i64 %nidx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, i32 %line)
  ret ptr %r
}

; Check if sym is one of the standard/community modules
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
  %s7 = load i32, ptr @g_sym_Bitwise, align 4
  %c7 = icmp eq i32 %sym, %s7
  %s8 = load i32, ptr @g_sym_Json, align 4
  %c8 = icmp eq i32 %sym, %s8
  %s9 = load i32, ptr @g_sym_CSV, align 4
  %c9 = icmp eq i32 %sym, %s9
  %s10 = load i32, ptr @g_sym_TLCExt, align 4
  %c10 = icmp eq i32 %sym, %s10
  %s11 = load i32, ptr @g_sym_IOUtils, align 4
  %c11 = icmp eq i32 %sym, %s11
  %s12 = load i32, ptr @g_sym_Reals, align 4
  %c12 = icmp eq i32 %sym, %s12
  %s13 = load i32, ptr @g_sym_SVG, align 4
  %c13 = icmp eq i32 %sym, %s13
  %s14 = load i32, ptr @g_sym_Statistics, align 4
  %c14 = icmp eq i32 %sym, %s14
  %s15 = load i32, ptr @g_sym_VectorClocks, align 4
  %c15 = icmp eq i32 %sym, %s15
  %s16 = load i32, ptr @g_sym_DyadicRationals, align 4
  %c16 = icmp eq i32 %sym, %s16
  %a1 = or i1 %c1, %c2
  %a2 = or i1 %c3, %c4
  %a3 = or i1 %c5, %c6
  %a4 = or i1 %c7, %c8
  %a5 = or i1 %c9, %c10
  %a6 = or i1 %c11, %c12
  %a7 = or i1 %c13, %c14
  %a8 = or i1 %c15, %c16
  %b1 = or i1 %a1, %a2
  %b2 = or i1 %a3, %a4
  %b3 = or i1 %a5, %a6
  %b4 = or i1 %a7, %a8
  %b12 = or i1 %b1, %b2
  %b34 = or i1 %b3, %b4
  %b1234 = or i1 %b12, %b34
  %res = zext i1 %b1234 to i32
  ret i32 %res
}

; Apply a lazy recursive function definition (op_def with child0 = AST_FUNC_DEF) to key_v,
; using optional %RecFuncBinding* memo table (may be null).
define internal ptr @eval_apply_rec_func(ptr %arena, ptr %env, ptr %op_def, ptr %rfb, ptr %key_v, i32 %line) {
entry:
  %rf_cd0 = load i32, ptr @g_call_depth, align 4
  %rf_too = icmp sge i32 %rf_cd0, 2048
  br i1 %rf_too, label %rf_rec_err, label %rf_enter

rf_rec_err:
  %rf_re = call ptr @eval_err(ptr @.str_err_rec, i32 %line)
  ret ptr %rf_re

rf_enter:
  %rf_cd1 = add i32 %rf_cd0, 1
  store i32 %rf_cd1, ptr @g_call_depth, align 4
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
  store i32 %rf_cd0, ptr @g_call_depth, align 4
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
  %p_bcnt = getelementptr inbounds %AstNode, ptr %fdef, i32 0, i32 9
  %bcnt = load i64, ptr %p_bcnt, align 8
  ; Collect parameter sym_ids across all bounds (supports f[x \in S], f[x, y \in S], f[x \in S, y \in T], f[<<x, y>> \in S])
  %psym_arr = alloca [16 x i32], align 4
  %pold_arr = alloca [16 x ptr], align 8
  %penv_arr = alloca [16 x %Env], align 8
  br label %collect_b

collect_b:
  %bi = phi i64 [ 0, %do_eval ], [ %bni, %collect_b_next ]
  %np = phi i64 [ 0, %do_eval ], [ %np_after, %collect_b_next ]
  %bdone = icmp sge i64 %bi, %bcnt
  br i1 %bdone, label %bind_params, label %collect_b_body

collect_b_body:
  %bslot = getelementptr inbounds ptr, ptr %bounds, i64 %bi
  %bnode = load ptr, ptr %bslot, align 8
  %p_bvc = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %bvc = load i64, ptr %p_bvc, align 8
  %has_multi = icmp sgt i64 %bvc, 0
  br i1 %has_multi, label %collect_mv_init, label %collect_single

collect_single:
  %p_bs1 = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %bs1 = load i32, ptr %p_bs1, align 4
  %ok_np1 = icmp slt i64 %np, 16
  br i1 %ok_np1, label %store_s1, label %collect_b_next

store_s1:
  %sp1 = getelementptr inbounds [16 x i32], ptr %psym_arr, i64 0, i64 %np
  store i32 %bs1, ptr %sp1, align 4
  %np_s1 = add i64 %np, 1
  br label %collect_b_next

collect_mv_init:
  %p_bvi = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 8
  %bvi = load ptr, ptr %p_bvi, align 8
  br label %collect_mv_loop

collect_mv_loop:
  %vi = phi i64 [ 0, %collect_mv_init ], [ %vni, %collect_mv_step ]
  %np_mv = phi i64 [ %np, %collect_mv_init ], [ %np_mv_next, %collect_mv_step ]
  %vdone = icmp sge i64 %vi, %bvc
  br i1 %vdone, label %collect_b_next, label %collect_mv_body

collect_mv_body:
  %vsp = getelementptr inbounds i32, ptr %bvi, i64 %vi
  %vsym = load i32, ptr %vsp, align 4
  %ok_np2 = icmp slt i64 %np_mv, 16
  br i1 %ok_np2, label %store_mv, label %collect_mv_step

store_mv:
  %sp2 = getelementptr inbounds [16 x i32], ptr %psym_arr, i64 0, i64 %np_mv
  store i32 %vsym, ptr %sp2, align 4
  %np_mv2 = add i64 %np_mv, 1
  br label %collect_mv_step

collect_mv_step:
  %np_mv_next = phi i64 [ %np_mv, %collect_mv_body ], [ %np_mv2, %store_mv ]
  %vni = add i64 %vi, 1
  br label %collect_mv_loop

collect_b_next:
  %np_after = phi i64 [ %np, %collect_single ], [ %np_s1, %store_s1 ], [ %np_mv, %collect_mv_loop ]
  %bni = add i64 %bi, 1
  br label %collect_b

bind_params:
  %is_single_p = icmp eq i64 %np, 1
  br i1 %is_single_p, label %bind_one_fast, label %bind_multi_prep

bind_one_fast:
  %bsym = load i32, ptr %psym_arr, align 4
  call void @env_push(ptr %penv_arr, ptr %env, i32 %bsym, ptr %key_v, i32 0)
  %old_rf = call ptr @loc_swap(i32 %bsym, ptr %key_v)
  %res1 = call ptr @eval_expr(ptr %arena, ptr %penv_arr, ptr %fbody)
  call void @loc_restore(i32 %bsym, ptr %old_rf)
  br label %after_eval

bind_multi_prep:
  %p_kd = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 5
  %kd = load ptr, ptr %p_kd, align 8
  %p_kl = getelementptr inbounds %Val, ptr %key_v, i32 0, i32 3
  %kl = load i64, ptr %p_kl, align 8
  br label %bind_multi_loop

bind_multi_loop:
  %pi = phi i64 [ 0, %bind_multi_prep ], [ %pni, %do_push_p ]
  %cur_e = phi ptr [ %env, %bind_multi_prep ], [ %e_slot, %do_push_p ]
  %pdone = icmp sge i64 %pi, %np
  br i1 %pdone, label %eval_multi, label %bind_multi_step

bind_multi_step:
  %psp = getelementptr inbounds [16 x i32], ptr %psym_arr, i64 0, i64 %pi
  %psym_i = load i32, ptr %psp, align 4
  %in_k = icmp slt i64 %pi, %kl
  br i1 %in_k, label %ld_ke, label %use_kv

ld_ke:
  %kep = getelementptr inbounds ptr, ptr %kd, i64 %pi
  %ke = load ptr, ptr %kep, align 8
  br label %do_push_p

use_kv:
  br label %do_push_p

do_push_p:
  %pval_i = phi ptr [ %ke, %ld_ke ], [ %key_v, %use_kv ]
  %e_slot = getelementptr inbounds [16 x %Env], ptr %penv_arr, i64 0, i64 %pi
  call void @env_push(ptr %e_slot, ptr %cur_e, i32 %psym_i, ptr %pval_i, i32 0)
  %old_i = call ptr @loc_swap(i32 %psym_i, ptr %pval_i)
  %old_slot = getelementptr inbounds [16 x ptr], ptr %pold_arr, i64 0, i64 %pi
  store ptr %old_i, ptr %old_slot, align 8
  %pni = add i64 %pi, 1
  br label %bind_multi_loop

eval_multi:
  %res_m = call ptr @eval_expr(ptr %arena, ptr %cur_e, ptr %fbody)
  br label %restore_loop

restore_loop:
  %ri = phi i64 [ %np, %eval_multi ], [ %rdec, %restore_step ]
  %rdone = icmp sle i64 %ri, 0
  br i1 %rdone, label %after_eval, label %restore_step

restore_step:
  %rdec = sub i64 %ri, 1
  %rsp = getelementptr inbounds [16 x i32], ptr %psym_arr, i64 0, i64 %rdec
  %rsym = load i32, ptr %rsp, align 4
  %rold_p = getelementptr inbounds [16 x ptr], ptr %pold_arr, i64 0, i64 %rdec
  %rold = load ptr, ptr %rold_p, align 8
  call void @loc_restore(i32 %rsym, ptr %rold)
  br label %restore_loop

after_eval:
  %res = phi ptr [ %res1, %bind_one_fast ], [ %res_m, %restore_loop ]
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
  store i32 %rf_cd0, ptr @g_call_depth, align 4
  ret ptr %res

ret_null:
  store i32 %rf_cd0, ptr @g_call_depth, align 4
  ret ptr null
}

; Inline hot leaf evaluator for binary comparisons (avoids recursive @eval_expr call)
define internal ptr @eval_leaf_fast(ptr %arena, ptr %env, ptr %node) alwaysinline {
entry:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %fallback [
    i32 1,  label %lf_int
    i32 3,  label %lf_str
    i32 4,  label %lf_ident
    i32 33, label %lf_field
  ]

lf_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  %iv_lo = icmp slt i64 %iv, -2147483648
  %iv_hi = icmp sgt i64 %iv, 2147483647
  %iv_ovf = or i1 %iv_lo, %iv_hi
  br i1 %iv_ovf, label %fallback, label %lf_int_ok

lf_int_ok:
  %ri = call ptr @val_make_int(ptr %arena, i64 %iv)
  ret ptr %ri

lf_str:
  %p_ss = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ss = load i32, ptr %p_ss, align 4
  %rs = call ptr @val_make_str(ptr %arena, i32 %ss)
  ret ptr %rs

lf_ident:
  %p_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %efl = load i32, ptr %p_efl, align 4
  %hsub = and i32 %efl, 288
  %nsub = icmp eq i32 %hsub, 0
  br i1 %nsub, label %lfi_chk, label %fallback

lfi_chk:
  %p_nfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %nfl = load i32, ptr %p_nfl, align 4
  %is_l = and i32 %nfl, 2048
  %lb = icmp ne i32 %is_l, 0
  br i1 %lb, label %lfi_loc, label %lfi_chk_c

lfi_loc:
  %p_ls = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ls = load i32, ptr %p_ls, align 4
  %ok1 = icmp sgt i32 %ls, 0
  %ok2 = icmp slt i32 %ls, 1024
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %lfi_loc_load, label %fallback

lfi_loc_load:
  %lidx = zext i32 %ls to i64
  %lslot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %lidx
  %lv = load ptr, ptr %lslot, align 8
  %lv_ok = icmp ne ptr %lv, null
  br i1 %lv_ok, label %ret_lv, label %fallback

ret_lv:
  ret ptr %lv

lfi_chk_c:
  %is_c = and i32 %nfl, 128
  %cb = icmp ne i32 %is_c, 0
  br i1 %cb, label %lfi_const, label %fallback

lfi_const:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %cv = load ptr, ptr %p_c2, align 8
  ret ptr %cv

lf_field:
  %p_lff_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %lff_efl = load i32, ptr %p_lff_efl, align 4
  %lff_bad = and i32 %lff_efl, 288
  %lff_ok = icmp eq i32 %lff_bad, 0
  br i1 %lff_ok, label %lf_field_go, label %fallback

lf_field_go:
  %p_fc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fc0 = load ptr, ptr %p_fc0, align 8
  %fc0k = load i32, ptr %fc0, align 4
  %fc0_id = icmp eq i32 %fc0k, 4
  br i1 %fc0_id, label %lff_chk, label %fallback

lff_chk:
  %p_fc0fl = getelementptr inbounds %AstNode, ptr %fc0, i32 0, i32 3
  %fc0fl = load i32, ptr %p_fc0fl, align 4
  %fc0_loc = and i32 %fc0fl, 2048
  %fc0_lb = icmp ne i32 %fc0_loc, 0
  br i1 %fc0_lb, label %lff_sym, label %fallback

lff_sym:
  %p_fc0s = getelementptr inbounds %AstNode, ptr %fc0, i32 0, i32 1
  %fc0s = load i32, ptr %p_fc0s, align 4
  %fok1 = icmp sgt i32 %fc0s, 0
  %fok2 = icmp slt i32 %fc0s, 1024
  %fok = and i1 %fok1, %fok2
  br i1 %fok, label %lff_load, label %fallback

lff_load:
  %fidx = zext i32 %fc0s to i64
  %fslot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %fidx
  %frec = load ptr, ptr %fslot, align 8
  %frec_ok = icmp ne ptr %frec, null
  br i1 %frec_ok, label %lff_get, label %fallback

lff_get:
  %p_fsym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  %fval = call ptr @val_record_get_sym(ptr %frec, i32 %fsym)
  %fv_ok = icmp ne ptr %fval, null
  br i1 %fv_ok, label %ret_fval, label %fallback

ret_fval:
  ret ptr %fval

fallback:
  %res = call ptr @eval_expr(ptr %arena, ptr %env, ptr %node)
  ret ptr %res
}

; -----------------------------------------------------------------------------
; @eval_bool(ptr %arena, ptr %env, ptr %node) -> i32
define internal i32 @eval_enabled_cb(ptr %ctx, ptr %st) {
entry:
  store i32 1, ptr %ctx, align 4
  ret i32 1
}

; Returns 1 (TRUE), 0 (FALSE), or -1 (runtime error).
; -----------------------------------------------------------------------------
define i32 @eval_bool(ptr %arena, ptr %env, ptr %node) {
entry:
  call void @val_clear_cmp_err()
  ; Bytecode VM fast-path when AST_FLAG_HAS_BC (4096) is set, unprimed, no WITH subst, cur_state != null
  %p_bfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %bfl = load i32, ptr %p_bfl, align 4
  %has_bc = and i32 %bfl, 4096
  %is_bc = icmp ne i32 %has_bc, 0
  br i1 %is_bc, label %try_bc, label %eval_slow

try_bc:
  %p_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %efl = load i32, ptr %p_efl, align 4
  %bad_e = and i32 %efl, 289
  %e_ok = icmp eq i32 %bad_e, 0
  %p_cst = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %cst = load ptr, ptr %p_cst, align 8
  %c_ok = icmp ne ptr %cst, null
  %bc_ok = and i1 %e_ok, %c_ok
  br i1 %bc_ok, label %run_bc, label %eval_slow

run_bc:
  %chunk = call ptr @bc_table_get(ptr %node)
  %ch_ok = icmp ne ptr %chunk, null
  br i1 %ch_ok, label %exec_bc, label %eval_slow

exec_bc:
  %bcr = call i32 @bc_eval_bool(ptr %arena, ptr %cst, ptr %chunk)
  %bc_valid = icmp sge i32 %bcr, 0
  br i1 %bc_valid, label %ret_bc, label %eval_slow

ret_bc:
  ret i32 %bcr

eval_slow:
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
; @eval_is_lazy_set_ast(ptr %env, ptr %node, i32 %depth) -> i1
; True if %node syntactically denotes a set without needing to materialize it.
; -----------------------------------------------------------------------------
define internal i1 @eval_is_lazy_set_ast(ptr %env, ptr %node, i32 %depth) {
entry:
  %is_null = icmp eq ptr %node, null
  %too_deep = icmp sgt i32 %depth, 8
  %stop = or i1 %is_null, %too_deep
  br i1 %stop, label %ret_false, label %chk_kind

chk_kind:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret_false [
    i32 23, label %ret_true
    i32 24, label %ret_true
    i32 25, label %ret_true
    i32 31, label %ret_true
    i32 35, label %ret_true
    i32 10, label %chk_unary
    i32 11, label %chk_binary
    i32 40, label %chk_call
    i32 4,  label %chk_ident
  ]

chk_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_sub = icmp eq i32 %uop, 6
  %is_uni = icmp eq i32 %uop, 7
  %uok = or i1 %is_sub, %is_uni
  ret i1 %uok

chk_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  switch i32 %bop, label %ret_false [
    i32 17, label %ret_true
    i32 21, label %ret_true
    i32 22, label %ret_true
    i32 23, label %ret_true
    i32 24, label %ret_true
  ]

chk_call:
  %p_cal = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %cal = load ptr, ptr %p_cal, align 8
  %cal_n = icmp eq ptr %cal, null
  br i1 %cal_n, label %ret_false, label %chk_call_k

chk_call_k:
  %ck = load i32, ptr %cal, align 4
  %ck_id = icmp eq i32 %ck, 4
  br i1 %ck_id, label %chk_call_sym, label %ret_false

chk_call_sym:
  %p_csym = getelementptr inbounds %AstNode, ptr %cal, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %s_seq = load i32, ptr @g_sym_Seq, align 4
  %s_bseq = load i32, ptr @g_sym_BoundedSeq, align 4
  %s_ks = load i32, ptr @g_sym_Ksubsets, align 4
  %s_pm = load i32, ptr @g_sym_Permutations, align 4
  %s_rss = load i32, ptr @g_sym_RandomSetOfSubsets, align 4
  %c0 = icmp eq i32 %csym, %s_seq
  %c1 = icmp eq i32 %csym, %s_bseq
  %c2 = icmp eq i32 %csym, %s_ks
  %c3 = icmp eq i32 %csym, %s_pm
  %c4 = icmp eq i32 %csym, %s_rss
  %c01 = or i1 %c0, %c1
  %c23 = or i1 %c2, %c3
  %c0123 = or i1 %c01, %c23
  %cok = or i1 %c0123, %c4
  ret i1 %cok

chk_ident:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %s_nat = load i32, ptr @g_sym_Nat, align 4
  %s_int = load i32, ptr @g_sym_Int, align 4
  %s_bool = load i32, ptr @g_sym_BOOLEAN, align 4
  %s_str = load i32, ptr @g_sym_STRING, align 4
  %s_any = load i32, ptr @g_sym_Any, align 4
  %s_real = load i32, ptr @g_sym_Real, align 4
  %b0 = icmp eq i32 %isym, %s_nat
  %b1 = icmp eq i32 %isym, %s_int
  %b2 = icmp eq i32 %isym, %s_bool
  %b3 = icmp eq i32 %isym, %s_str
  %b4 = icmp eq i32 %isym, %s_any
  %b5 = icmp eq i32 %isym, %s_real
  %b01 = or i1 %b0, %b1
  %b23 = or i1 %b2, %b3
  %b45 = or i1 %b4, %b5
  %b0123 = or i1 %b01, %b23
  %bok = or i1 %b0123, %b45
  br i1 %bok, label %ret_true, label %chk_id_env

chk_id_env:
  %lk_p = alloca i32, align 4
  %lv = call ptr @env_lookup_local(ptr %env, i32 %isym, ptr %lk_p)
  %lk = load i32, ptr %lk_p, align 4
  %is_sb = icmp eq i32 %lk, 4
  %nd = add i32 %depth, 1
  br i1 %is_sb, label %rec_sb, label %chk_id_op

rec_sb:
  %sb_ast = load ptr, ptr %lv, align 8
  %sb_ep = getelementptr inbounds %SubstBinding, ptr %lv, i32 0, i32 1
  %sb_env = load ptr, ptr %sb_ep, align 8
  %sb_r = call i1 @eval_is_lazy_set_ast(ptr %sb_env, ptr %sb_ast, i32 %nd)
  ret i1 %sb_r

chk_id_op:
  br label %walk_env

walk_env:
  %cur_e = phi ptr [ %env, %chk_id_op ], [ %next_e, %walk_next ]
  %ce_n = icmp eq ptr %cur_e, null
  br i1 %ce_n, label %ret_false, label %walk_mod

walk_mod:
  %cmod = load ptr, ptr %cur_e, align 8
  %cm_n = icmp eq ptr %cmod, null
  br i1 %cm_n, label %walk_next, label %find_op

find_op:
  %opd = call ptr @module_find_op(ptr %cmod, i32 %isym)
  %opd_n = icmp eq ptr %opd, null
  br i1 %opd_n, label %walk_next, label %chk_op0

walk_next:
  %p_ne = getelementptr inbounds %Env, ptr %cur_e, i32 0, i32 3
  %next_e = load ptr, ptr %p_ne, align 8
  br label %walk_env

chk_op0:
  %p_np = getelementptr inbounds %AstNode, ptr %opd, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %rec_op, label %ret_false

rec_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %opd, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %ob_r = call i1 @eval_is_lazy_set_ast(ptr %cur_e, ptr %ob, i32 %nd)
  ret i1 %ob_r

ret_true:
  ret i1 true

ret_false:
  ret i1 false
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
    i32 45, label %k_stutter
  ]

err_ast:
  %ea = call ptr @eval_err(ptr @.str_err_ast, i32 %line)
  ret ptr %ea

; --- Literals ---
k_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  %iv_lo = icmp slt i64 %iv, -2147483648
  %iv_hi = icmp sgt i64 %iv, 2147483647
  %iv_ovf = or i1 %iv_lo, %iv_hi
  br i1 %iv_ovf, label %err_int_ovf, label %k_int_ok

k_int_ok:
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
  ; Load-time resolved fast-path (when no INSTANCE WITH substitution is active)
  %p_kefl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %kefl = load i32, ptr %p_kefl, align 4
  %k_has_sub = and i32 %kefl, 32
  %k_no_sub = icmp eq i32 %k_has_sub, 0
  br i1 %k_no_sub, label %id_fast_chk, label %id_slow

id_fast_chk:
  %p_nfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %nfl = load i32, ptr %p_nfl, align 4
  %f_loc = and i32 %nfl, 2048
  %is_floc = icmp ne i32 %f_loc, 0
  br i1 %is_floc, label %id_fast_local_init, label %id_fast_chk_const

id_fast_local_init:
  %p_flsym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %flsym = load i32, ptr %p_flsym, align 4
  %fl_no_reg = and i32 %kefl, 256
  %fl_use_reg = icmp eq i32 %fl_no_reg, 0
  %fl_ok1 = icmp sgt i32 %flsym, 0
  %fl_ok2 = icmp slt i32 %flsym, 1024
  %fl_ok12 = and i1 %fl_ok1, %fl_ok2
  %fl_ok = and i1 %fl_ok12, %fl_use_reg
  br i1 %fl_ok, label %id_fl_reg, label %id_fl_loop

id_fl_reg:
  %fl_ridx = zext i32 %flsym to i64
  %fl_rslot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %fl_ridx
  %fl_rval = load ptr, ptr %fl_rslot, align 8
  %fl_rhit = icmp ne ptr %fl_rval, null
  br i1 %fl_rhit, label %id_fl_rret, label %id_fl_loop

id_fl_rret:
  ret ptr %fl_rval

id_fl_loop:
  %fl_cur = phi ptr [ %env, %id_fast_local_init ], [ %env, %id_fl_reg ], [ %fl_par, %id_fl_next ]
  %fl_null = icmp eq ptr %fl_cur, null
  br i1 %fl_null, label %id_slow, label %id_fl_chk

id_fl_chk:
  %p_fls = getelementptr inbounds %Env, ptr %fl_cur, i32 0, i32 5
  %fls = load i32, ptr %p_fls, align 4
  %fl_eq = icmp eq i32 %fls, %flsym
  br i1 %fl_eq, label %id_fl_hit, label %id_fl_next

id_fl_hit:
  %p_flf = getelementptr inbounds %Env, ptr %fl_cur, i32 0, i32 6
  %flf = load i32, ptr %p_flf, align 4
  %fl_special = and i32 %flf, 222
  %fl_plain = icmp eq i32 %fl_special, 0
  br i1 %fl_plain, label %id_fl_ret, label %id_slow

id_fl_ret:
  %p_flv = getelementptr inbounds %Env, ptr %fl_cur, i32 0, i32 4
  %flv = load ptr, ptr %p_flv, align 8
  ret ptr %flv

id_fl_next:
  %p_flp = getelementptr inbounds %Env, ptr %fl_cur, i32 0, i32 3
  %fl_par = load ptr, ptr %p_flp, align 8
  br label %id_fl_loop

id_fast_chk_const:
  %f_const = and i32 %nfl, 128
  %is_fc = icmp ne i32 %f_const, 0
  br i1 %is_fc, label %id_fast_const, label %id_fast_chk_var

id_fast_const:
  %p_fc2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %fc_val = load ptr, ptr %p_fc2, align 8
  ret ptr %fc_val

id_fast_chk_var:
  %f_var = and i32 %nfl, 64
  %is_fv = icmp ne i32 %f_var, 0
  br i1 %is_fv, label %id_fast_var, label %id_fast_chk_op

id_fast_var:
  %p_fvi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %fvi64 = load i64, ptr %p_fvi, align 8
  %fv_pr = and i32 %kefl, 1
  %fv_is_pr = icmp ne i32 %fv_pr, 0
  br i1 %fv_is_pr, label %id_fv_next, label %id_fv_cur

id_fv_next:
  %p_fnst = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %fnst = load ptr, ptr %p_fnst, align 8
  %fnst_null = icmp eq ptr %fnst, null
  br i1 %fnst_null, label %err_unpr, label %id_fv_load

id_fv_cur:
  %p_fcst = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %fcst = load ptr, ptr %p_fcst, align 8
  %fcst_null = icmp eq ptr %fcst, null
  br i1 %fcst_null, label %err_unpr, label %id_fv_load

id_fv_load:
  %fst_p = phi ptr [ %fnst, %id_fv_next ], [ %fcst, %id_fv_cur ]
  %fst_vals = load ptr, ptr %fst_p, align 8
  %fvslot = getelementptr inbounds ptr, ptr %fst_vals, i64 %fvi64
  %fvval = load ptr, ptr %fvslot, align 8
  %fvv_null = icmp eq ptr %fvval, null
  br i1 %fvv_null, label %err_unpr, label %ret_fvval

ret_fvval:
  ret ptr %fvval

id_fast_chk_op:
  %id_ovrc = load i64, ptr @g_op_ovr_cnt, align 8
  %id_no_ovr = icmp eq i64 %id_ovrc, 0
  %f_op = and i32 %nfl, 256
  %is_fo0 = icmp ne i32 %f_op, 0
  %is_fo = and i1 %is_fo0, %id_no_ovr
  br i1 %is_fo, label %id_fast_op, label %id_slow

id_fast_op:
  %p_fo2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %fo_op = load ptr, ptr %p_fo2, align 8
  %fo_cmod = load ptr, ptr %env, align 8
  %fo_rmod = call ptr @env_root_module(ptr %env)
  br label %id_eval_op

id_slow:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %lkind_p = alloca i32, align 4
  %loc_p = call ptr @env_lookup_local(ptr %env, i32 %isym, ptr %lkind_p)
  %lkind = load i32, ptr %lkind_p, align 4
  switch i32 %lkind, label %id_chk_builtin [
    i32 1,   label %id_ret_loc_val
    i32 2,   label %id_call_loc_op
    i32 4,   label %id_eval_subst
    i32 8,   label %id_eval_recfn
    i32 16,  label %id_eval_thunk
    i32 128, label %id_eval_argthunk
  ]

id_eval_argthunk:
  %at_pbit = and i32 %kefl, 1
  %at_cvp = getelementptr inbounds %ArgThunk, ptr %loc_p, i32 0, i32 2
  %at_cv = load ptr, ptr %at_cvp, align 8
  %at_has_cv = icmp ne ptr %at_cv, null
  %at_unpr = icmp eq i32 %at_pbit, 0
  %at_hit = and i1 %at_has_cv, %at_unpr
  br i1 %at_hit, label %id_ret_atcv, label %id_eval_atcv

id_ret_atcv:
  ret ptr %at_cv

id_eval_atcv:
  %at_expr = load ptr, ptr %loc_p, align 8
  %at_oep = getelementptr inbounds %ArgThunk, ptr %loc_p, i32 0, i32 1
  %at_oe = load ptr, ptr %at_oep, align 8
  %at_env = alloca %Env, align 8
  %p_at_caller_fl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %at_caller_fl = load i32, ptr %p_at_caller_fl, align 4
  %at_kl_bit = and i32 %at_caller_fl, 512
  %at_fl0 = or i32 %at_pbit, 256
  %at_fl = or i32 %at_fl0, %at_kl_bit
  call void @env_push(ptr %at_env, ptr %at_oe, i32 0, ptr null, i32 %at_fl)
  %p_at_ec = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %at_ec = load ptr, ptr %p_at_ec, align 8
  %p_at_en = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %at_en = load ptr, ptr %p_at_en, align 8
  %p_at_sc = getelementptr inbounds %Env, ptr %at_env, i32 0, i32 1
  store ptr %at_ec, ptr %p_at_sc, align 8
  %p_at_sn = getelementptr inbounds %Env, ptr %at_env, i32 0, i32 2
  store ptr %at_en, ptr %p_at_sn, align 8
  %at_res = call ptr @eval_expr(ptr %arena, ptr %at_env, ptr %at_expr)
  %at_ok = icmp ne ptr %at_res, null
  br i1 %at_ok, label %id_save_atcv, label %ret_null

id_save_atcv:
  %at_rec_c = load i32, ptr @g_in_arena_reclaim, align 4
  %at_no_rec = icmp eq i32 %at_rec_c, 0
  %at_has_p = call i32 @ast_has_prime_or_action(ptr %at_expr)
  %at_pure = icmp eq i32 %at_has_p, 0
  %at_no_kl = icmp eq i32 %at_kl_bit, 0
  %p_at_vf = getelementptr inbounds %Val, ptr %at_res, i32 0, i32 1
  %at_vf = load i32, ptr %p_at_vf, align 4
  %at_vfl = and i32 %at_vf, 16
  %at_is_eager = icmp eq i32 %at_vfl, 0
  %at_kl_ok = or i1 %at_no_kl, %at_is_eager
  %at_can_save0 = and i1 %at_pure, %at_unpr
  %at_can_save1 = and i1 %at_can_save0, %at_kl_ok
  %at_can_save = and i1 %at_can_save1, %at_no_rec
  br i1 %at_can_save, label %id_store_atcv, label %id_ret_at_res

id_store_atcv:
  store ptr %at_res, ptr %at_cvp, align 8
  br label %id_ret_at_res

id_ret_at_res:
  ret ptr %at_res

id_eval_recfn:
  %rf_op = load ptr, ptr %loc_p, align 8
  %p_rf_bod = getelementptr inbounds %AstNode, ptr %rf_op, i32 0, i32 5
  %rf_bod = load ptr, ptr %p_rf_bod, align 8
  %rf_val = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rf_bod)
  ret ptr %rf_val

id_eval_thunk:
  %t_pbit = and i32 %kefl, 1
  %t_unpr = icmp eq i32 %t_pbit, 0
  %p_tcv_id = getelementptr inbounds %ThunkBinding, ptr %loc_p, i32 0, i32 1
  %tcv_id = load ptr, ptr %p_tcv_id, align 8
  %t_has_cv = icmp ne ptr %tcv_id, null
  %tcv_hit = and i1 %t_has_cv, %t_unpr
  br i1 %tcv_hit, label %id_ret_tcv, label %id_eval_tcv

id_ret_tcv:
  ret ptr %tcv_id

id_eval_tcv:
  %tdef_id = load ptr, ptr %loc_p, align 8
  %p_tde_id = getelementptr inbounds %ThunkBinding, ptr %loc_p, i32 0, i32 2
  %tde_id = load ptr, ptr %p_tde_id, align 8
  %t_env = alloca %Env, align 8
  %p_t_caller_fl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %t_caller_fl = load i32, ptr %p_t_caller_fl, align 4
  %t_kl_bit = and i32 %t_caller_fl, 512
  %t_fl0 = or i32 %t_pbit, 256
  %t_fl = or i32 %t_fl0, %t_kl_bit
  call void @env_push(ptr %t_env, ptr %tde_id, i32 0, ptr null, i32 %t_fl)
  %p_t_ec = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %t_ec = load ptr, ptr %p_t_ec, align 8
  %p_t_en = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %t_en = load ptr, ptr %p_t_en, align 8
  %p_t_sc = getelementptr inbounds %Env, ptr %t_env, i32 0, i32 1
  store ptr %t_ec, ptr %p_t_sc, align 8
  %p_t_sn = getelementptr inbounds %Env, ptr %t_env, i32 0, i32 2
  store ptr %t_en, ptr %p_t_sn, align 8
  %p_tbod = getelementptr inbounds %AstNode, ptr %tdef_id, i32 0, i32 5
  %tbod = load ptr, ptr %p_tbod, align 8
  %tv_res = call ptr @eval_expr(ptr %arena, ptr %t_env, ptr %tbod)
  %tv_ok = icmp ne ptr %tv_res, null
  br i1 %tv_ok, label %id_chk_save_tcv, label %id_ret_tv_res

id_chk_save_tcv:
  %tv_rec_c = load i32, ptr @g_in_arena_reclaim, align 4
  %tv_no_rec = icmp eq i32 %tv_rec_c, 0
  %tv_no_kl = icmp eq i32 %t_kl_bit, 0
  %p_tv_vf = getelementptr inbounds %Val, ptr %tv_res, i32 0, i32 1
  %tv_vf = load i32, ptr %p_tv_vf, align 4
  %tv_vfl = and i32 %tv_vf, 16
  %tv_is_eager = icmp eq i32 %tv_vfl, 0
  %tv_kl_ok = or i1 %tv_no_kl, %tv_is_eager
  %tv_save0 = and i1 %t_unpr, %tv_kl_ok
  %tv_save = and i1 %tv_save0, %tv_no_rec
  br i1 %tv_save, label %id_save_tcv, label %id_ret_tv_res

id_save_tcv:
  store ptr %tv_res, ptr %p_tcv_id, align 8
  br label %id_ret_tv_res

id_ret_tv_res:
  ret ptr %tv_res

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
  %sfl1a = or i32 %sfl0, %pbit
  %sfl1 = or i32 %sfl1a, 288
  store i32 %sfl1, ptr %p_sfl, align 4
  %rv_sb = call ptr @eval_expr(ptr %arena, ptr %senv, ptr %sb_rhs)
  ret ptr %rv_sb

id_chk_builtin:
  %s_nat_b = load i32, ptr @g_sym_Nat, align 4
  %is_nat_b = icmp eq i32 %isym, %s_nat_b
  br i1 %is_nat_b, label %id_ret_Nat, label %id_chk_int_b

id_ret_Nat:
  %rv_nat = call ptr @val_make_infinite_interval(ptr %arena, i64 0, i64 9223372036854775807)
  ret ptr %rv_nat

id_chk_int_b:
  %s_int_b = load i32, ptr @g_sym_Int, align 4
  %is_int_b = icmp eq i32 %isym, %s_int_b
  br i1 %is_int_b, label %id_ret_Int, label %id_chk_bln_b

id_ret_Int:
  %rv_int_b = call ptr @val_make_infinite_interval(ptr %arena, i64 -9223372036854775808, i64 9223372036854775807)
  ret ptr %rv_int_b

id_chk_bln_b:
  %s_bln = load i32, ptr @g_sym_BOOLEAN, align 4
  %is_bln = icmp eq i32 %isym, %s_bln
  br i1 %is_bln, label %id_ret_BOOLEAN, label %id_chk_str_b

id_ret_BOOLEAN:
  %bpair = alloca [2 x ptr], align 8
  %bf_v = call ptr @val_make_bool(ptr %arena, i64 0)
  %bt_v = call ptr @val_make_bool(ptr %arena, i64 1)
  store ptr %bf_v, ptr %bpair, align 8
  %bp1 = getelementptr inbounds [2 x ptr], ptr %bpair, i64 0, i64 1
  store ptr %bt_v, ptr %bp1, align 8
  %rv_bln = call ptr @val_make_set(ptr %arena, ptr %bpair, i64 2)
  ret ptr %rv_bln

id_chk_str_b:
  %s_str_b = load i32, ptr @g_sym_STRING, align 4
  %is_str_b = icmp eq i32 %isym, %s_str_b
  br i1 %is_str_b, label %id_ret_STRING, label %id_chk_any_b

id_ret_STRING:
  %rv_str_b = call ptr @val_make_lazy_set(ptr %arena, i32 11, ptr null, ptr null, ptr null, ptr null, i64 0)
  ret ptr %rv_str_b

id_chk_any_b:
  %s_any_b = load i32, ptr @g_sym_Any, align 4
  %is_any_b = icmp eq i32 %isym, %s_any_b
  br i1 %is_any_b, label %id_ret_Any, label %id_chk_real_b

id_ret_Any:
  %rv_any_b = call ptr @val_make_lazy_set(ptr %arena, i32 12, ptr null, ptr null, ptr null, ptr null, i64 0)
  ret ptr %rv_any_b

id_chk_real_b:
  %s_real_b = load i32, ptr @g_sym_Real, align 4
  %is_real_b = icmp eq i32 %isym, %s_real_b
  br i1 %is_real_b, label %id_ret_Real, label %id_chk_ebag

id_ret_Real:
  %rv_real_b = call ptr @val_make_lazy_set(ptr %arena, i32 13, ptr null, ptr null, ptr null, ptr null, i64 0)
  ret ptr %rv_real_b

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
  br i1 %is_jt, label %id_ret_jt, label %id_chk_ioenv

id_chk_ioenv:
  %s_ioenv = load i32, ptr @g_sym_IOEnv, align 4
  %is_ioenv = icmp eq i32 %isym, %s_ioenv
  br i1 %is_ioenv, label %id_ret_ioenv, label %id_chk_trace

id_ret_ioenv:
  %ioe_rv = call ptr @eval_build_ioenv(ptr %arena)
  ret ptr %ioe_rv

id_chk_trace:
  %s_trace = load i32, ptr @g_sym_Trace, align 4
  %is_trace = icmp eq i32 %isym, %s_trace
  br i1 %is_trace, label %id_ret_trace, label %id_chk_var

id_ret_trace:
  %p_tr_st = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %tr_st = load ptr, ptr %p_tr_st, align 8
  %tr_st_null = icmp eq ptr %tr_st, null
  br i1 %tr_st_null, label %id_trace_empty, label %id_trace_build

id_trace_empty:
  %rv_tr_emp = call ptr @val_make_seq(ptr %arena, ptr null, i64 0)
  ret ptr %rv_tr_emp

id_trace_build:
  %tr_rmod = call ptr @env_root_module(ptr %env)
  %p_tr_nv = getelementptr inbounds %Module, ptr %tr_rmod, i32 0, i32 1
  %tr_nv32 = load i32, ptr %p_tr_nv, align 4
  %tr_nv = sext i32 %tr_nv32 to i64
  %p_tr_vsyms = getelementptr inbounds %Module, ptr %tr_rmod, i32 0, i32 2
  %tr_vsyms = load ptr, ptr %p_tr_vsyms, align 8
  %p_tr_vals = getelementptr inbounds %State, ptr %tr_st, i32 0, i32 0
  %tr_vals = load ptr, ptr %p_tr_vals, align 8
  %tr_kv = alloca %KVVec, align 8
  store ptr null, ptr %tr_kv, align 8
  %tr_kvl = getelementptr inbounds %KVVec, ptr %tr_kv, i32 0, i32 1
  store i64 0, ptr %tr_kvl, align 8
  %tr_kvc = getelementptr inbounds %KVVec, ptr %tr_kv, i32 0, i32 2
  store i64 0, ptr %tr_kvc, align 8
  br label %id_trace_loop

id_trace_loop:
  %tr_i = phi i64 [ 0, %id_trace_build ], [ %tr_ni, %id_trace_next ]
  %tr_done = icmp sge i64 %tr_i, %tr_nv
  br i1 %tr_done, label %id_trace_done, label %id_trace_step

id_trace_step:
  %tr_vp = getelementptr inbounds ptr, ptr %tr_vals, i64 %tr_i
  %tr_val = load ptr, ptr %tr_vp, align 8
  %tr_vn = icmp eq ptr %tr_val, null
  br i1 %tr_vn, label %id_trace_next, label %id_trace_push

id_trace_push:
  %tr_sp = getelementptr inbounds i32, ptr %tr_vsyms, i64 %tr_i
  %tr_vsym = load i32, ptr %tr_sp, align 4
  %tr_kval = call ptr @val_make_str(ptr %arena, i32 %tr_vsym)
  call void @kvvec_push(ptr %arena, ptr %tr_kv, ptr %tr_kval, ptr %tr_val)
  br label %id_trace_next

id_trace_next:
  %tr_ni = add i64 %tr_i, 1
  br label %id_trace_loop

id_trace_done:
  %tr_items = load ptr, ptr %tr_kv, align 8
  %tr_len = load i64, ptr %tr_kvl, align 8
  %tr_rec = call ptr @val_make_record(ptr %arena, ptr %tr_items, i64 %tr_len)
  %tr_arr = alloca ptr, align 8
  store ptr %tr_rec, ptr %tr_arr, align 8
  %rv_trace = call ptr @val_make_seq(ptr %arena, ptr %tr_arr, i64 1)
  ret ptr %rv_trace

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
  %cmod = load ptr, ptr %env, align 8
  ; Explicit .cfg operator overrides (where isym is NOT a CONSTANT of rmod, e.g. NoHash = [Nano]NoHashVal)
  ; must take priority even inside sub-modules; whereas root CONSTANTs (e.g. EWD998ChanID CONSTANT Node)
  ; must be shadowed by sub-module operators (e.g. EWD998Chan!Node == 0..N-1).
  %in_submod = icmp ne ptr %cmod, %rmod
  br i1 %in_submod, label %id_submod_chk_ovr, label %id_chk_cfg_ovr

id_submod_chk_ovr:
  %rc_is_c = call i32 @module_find_const(ptr %rmod, i32 %isym)
  %is_rmod_const = icmp sge i32 %rc_is_c, 0
  br i1 %is_rmod_const, label %id_chk_submod_op, label %id_submod_try_ovr

id_submod_try_ovr:
  %sovr_v = call ptr @eval_lookup_cfg_ovr(i32 %isym)
  %has_sovr = icmp ne ptr %sovr_v, null
  br i1 %has_sovr, label %ret_sovr, label %id_submod_try_op_ovr

id_submod_try_op_ovr:
  %sop_ovr = call ptr @eval_lookup_op_ovr(i32 %isym)
  %has_sop = icmp ne ptr %sop_ovr, null
  br i1 %has_sop, label %id_submod_chk_op_np, label %id_chk_submod_op

id_submod_chk_op_np:
  %p_sop_np = getelementptr inbounds %AstNode, ptr %sop_ovr, i32 0, i32 9
  %sop_np = load i64, ptr %p_sop_np, align 8
  %sop_is0 = icmp eq i64 %sop_np, 0
  br i1 %sop_is0, label %id_submod_eval_op_ovr, label %id_chk_submod_op

id_submod_eval_op_ovr:
  %p_sop_b = getelementptr inbounds %AstNode, ptr %sop_ovr, i32 0, i32 5
  %sop_b = load ptr, ptr %p_sop_b, align 8
  %p_s_fl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %s_fl = load i32, ptr %p_s_fl, align 4
  %s_pr = and i32 %s_fl, 1
  %s_env = alloca %Env, align 8
  call void @env_push(ptr %s_env, ptr %env, i32 0, ptr null, i32 %s_pr)
  store ptr %rmod, ptr %s_env, align 8
  %rv_sop = call ptr @eval_expr(ptr %arena, ptr %s_env, ptr %sop_b)
  ret ptr %rv_sop

ret_sovr:
  ret ptr %sovr_v

id_chk_submod_op:
  %smop = call ptr @module_find_op(ptr %cmod, i32 %isym)
  %has_smop = icmp ne ptr %smop, null
  br i1 %has_smop, label %id_eval_op, label %id_walk_pmod

id_walk_pmod:
  ; Walk enclosing Env frames (for chained INSTANCE A!B!C!Op implicit substitutions):
  ; check each distinct enclosing module (e.g. EWD998!Node == 0..N-1 before root CONSTANT Node = {n1..n5}).
  %p_pe0 = getelementptr inbounds %Env, ptr %env, i32 0, i32 3
  %pe0 = load ptr, ptr %p_pe0, align 8
  br label %id_pmod_loop

id_pmod_loop:
  %pe_cur = phi ptr [ %pe0, %id_walk_pmod ], [ %pe_nxt, %id_pmod_next ]
  %pe_last_m = phi ptr [ %cmod, %id_walk_pmod ], [ %pe_m, %id_pmod_next ]
  %pe_null = icmp eq ptr %pe_cur, null
  br i1 %pe_null, label %id_chk_cfg_ovr, label %id_pmod_chk

id_pmod_chk:
  %pe_m = load ptr, ptr %pe_cur, align 8
  %pe_same = icmp eq ptr %pe_m, %pe_last_m
  %pe_is_r = icmp eq ptr %pe_m, %rmod
  %pe_skip = or i1 %pe_same, %pe_is_r
  br i1 %pe_skip, label %id_pmod_next, label %id_pmod_find

id_pmod_find:
  %pmop = call ptr @module_find_op(ptr %pe_m, i32 %isym)
  %has_pmop = icmp ne ptr %pmop, null
  br i1 %has_pmop, label %id_pmod_eval, label %id_pmod_next

id_pmod_eval:
  %p_pmob = getelementptr inbounds %AstNode, ptr %pmop, i32 0, i32 5
  %pmob = load ptr, ptr %p_pmob, align 8
  %p_cur_fl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %cur_fl = load i32, ptr %p_cur_fl, align 4
  %cur_pr = and i32 %cur_fl, 1
  %pm_env = alloca %Env, align 8
  call void @env_push(ptr %pm_env, ptr %pe_cur, i32 0, ptr null, i32 %cur_pr)
  %rv_pmop = call ptr @eval_expr(ptr %arena, ptr %pm_env, ptr %pmob)
  ret ptr %rv_pmop

id_pmod_next:
  %p_pen = getelementptr inbounds %Env, ptr %pe_cur, i32 0, i32 3
  %pe_nxt = load ptr, ptr %p_pen, align 8
  br label %id_pmod_loop

id_chk_cfg_ovr:
  %ovr_v = call ptr @eval_lookup_cfg_ovr(i32 %isym)
  %has_ovr = icmp ne ptr %ovr_v, null
  br i1 %has_ovr, label %ret_ovr, label %id_chk_mod_const

ret_ovr:
  ret ptr %ovr_v

id_chk_mod_const:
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
  %id_op_ovr = call ptr @eval_lookup_op_ovr(i32 %isym)
  %has_id_ovr = icmp ne ptr %id_op_ovr, null
  br i1 %has_id_ovr, label %id_eval_op, label %id_chk_op_mod

id_chk_op_mod:
  %mop = call ptr @module_find_op(ptr %cmod, i32 %isym)
  %has_mop = icmp ne ptr %mop, null
  br i1 %has_mop, label %id_eval_op, label %id_chk_rop

id_chk_rop:
  %diff_mod = icmp ne ptr %cmod, %rmod
  br i1 %diff_mod, label %id_chk_rop2, label %id_chk_unnamed_inst

id_chk_rop2:
  %rmop = call ptr @module_find_op(ptr %rmod, i32 %isym)
  %has_rmop = icmp ne ptr %rmop, null
  br i1 %has_rmop, label %id_eval_op, label %id_chk_unnamed_inst

id_eval_op:
  %mop_e = phi ptr [ %fo_op, %id_fast_op ], [ %smop, %id_chk_submod_op ], [ %id_op_ovr, %id_chk_op ], [ %mop, %id_chk_op_mod ], [ %rmop, %id_chk_rop2 ]
  %cmod_e = phi ptr [ %fo_cmod, %id_fast_op ], [ %cmod, %id_chk_submod_op ], [ %rmod, %id_chk_op ], [ %cmod, %id_chk_op_mod ], [ %rmod, %id_chk_rop2 ]
  %rmod_e = phi ptr [ %fo_rmod, %id_fast_op ], [ %rmod, %id_chk_submod_op ], [ %rmod, %id_chk_op ], [ %rmod, %id_chk_op_mod ], [ %rmod, %id_chk_rop2 ]
  %p_ob = getelementptr inbounds %AstNode, ptr %mop_e, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  ; Check pure 0-arg operator cache (allocated in persistent perm_arena)
  %pa_ptr = load ptr, ptr @g_perm_arena, align 8
  %has_pa = icmp ne ptr %pa_ptr, null
  br i1 %has_pa, label %id_op_chk_cache, label %id_op_eval_normal

id_op_chk_cache:
  %has_sub = call i32 @env_has_subst(ptr %env)
  %no_sub = icmp eq i32 %has_sub, 0
  %p_mofl = getelementptr inbounds %AstNode, ptr %mop_e, i32 0, i32 3
  %mofl = load i32, ptr %p_mofl, align 4
  %mo_rec = and i32 %mofl, 2
  %mo_not_rec = icmp eq i32 %mo_rec, 0
  %can_cache = and i1 %no_sub, %mo_not_rec
  br i1 %can_cache, label %id_op_lookup, label %id_op_eval_normal

id_op_lookup:
  %pc_st_p = alloca i32, align 4
  %pc_val = call ptr @pure_cache_lookup(ptr %mop_e, ptr %cmod_e, ptr %pc_st_p)
  %pc_st = load i32, ptr %pc_st_p, align 4
  %pc_hit = icmp eq i32 %pc_st, 1
  br i1 %pc_hit, label %id_op_ret_cached, label %id_op_chk_impure

id_op_ret_cached:
  ret ptr %pc_val

id_op_chk_impure:
  %pc_st_cache = icmp eq i32 %pc_st, 2
  br i1 %pc_st_cache, label %id_op_state_cache, label %id_op_chk_3

id_op_chk_3:
  %pc_imp = icmp eq i32 %pc_st, 3
  br i1 %pc_imp, label %id_op_eval_normal, label %id_op_analyze

id_op_analyze:
  %is_pure = call i32 @ast_is_pure_const(ptr %cmod_e, ptr %rmod_e, ptr %ob, i32 0)
  %pure_b = icmp ne i32 %is_pure, 0
  br i1 %pure_b, label %id_op_eval_perm, label %id_op_chk_st_pure

id_op_chk_st_pure:
  %has_pa_op = call i32 @ast_has_prime_or_action(ptr %ob)
  %is_st_pure = icmp eq i32 %has_pa_op, 0
  br i1 %is_st_pure, label %id_op_mark_st_cache, label %id_op_mark_impure

id_op_mark_st_cache:
  call void @pure_cache_store(ptr %mop_e, ptr %cmod_e, ptr null, i8 2)
  br label %id_op_state_cache

id_op_mark_impure:
  call void @pure_cache_store(ptr %mop_e, ptr %cmod_e, ptr null, i8 3)
  br label %id_op_eval_normal

id_op_state_cache:
  ; Only use per-state cache when unprimed, cur_state != null, and next_state == null
  %p_sc_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %sc_efl = load i32, ptr %p_sc_efl, align 4
  %sc_pr = and i32 %sc_efl, 1
  %sc_unpr = icmp eq i32 %sc_pr, 0
  %p_sc_cur = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %sc_cur = load ptr, ptr %p_sc_cur, align 8
  %sc_has_cur = icmp ne ptr %sc_cur, null
  %p_sc_nxt = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %sc_nxt = load ptr, ptr %p_sc_nxt, align 8
  %sc_no_nxt = icmp eq ptr %sc_nxt, null
  %sc_same_mod = icmp eq ptr %cmod_e, %rmod_e
  %sc_ok0 = and i1 %sc_unpr, %sc_has_cur
  %sc_ok1 = and i1 %sc_ok0, %sc_no_nxt
  %sc_ok = and i1 %sc_ok1, %sc_same_mod
  br i1 %sc_ok, label %sc_chk_state, label %id_op_eval_normal

sc_chk_state:
  %sc_prev = load ptr, ptr @g_st_cache_state, align 8
  %sc_same = icmp eq ptr %sc_prev, %sc_cur
  br i1 %sc_same, label %sc_lookup_init, label %sc_reset

sc_reset:
  store ptr %sc_cur, ptr @g_st_cache_state, align 8
  store i64 0, ptr @g_st_cache_cnt, align 8
  br label %sc_miss

sc_lookup_init:
  %sc_cnt = load i64, ptr @g_st_cache_cnt, align 8
  br label %sc_loop

sc_loop:
  %sci = phi i64 [ 0, %sc_lookup_init ], [ %scni, %sc_next ]
  %scdone = icmp sge i64 %sci, %sc_cnt
  br i1 %scdone, label %sc_miss, label %sc_body

sc_body:
  %sc_op_p = getelementptr inbounds [64 x ptr], ptr @g_st_cache_ops, i64 0, i64 %sci
  %sc_op = load ptr, ptr %sc_op_p, align 8
  %sc_eq = icmp eq ptr %sc_op, %mop_e
  br i1 %sc_eq, label %sc_hit, label %sc_next

sc_hit:
  %sc_val_p = getelementptr inbounds [64 x ptr], ptr @g_st_cache_vals, i64 0, i64 %sci
  %sc_val = load ptr, ptr %sc_val_p, align 8
  ret ptr %sc_val

sc_next:
  %scni = add i64 %sci, 1
  br label %sc_loop

sc_miss:
  %sc_env = alloca %Env, align 8
  call void @env_init_root(ptr %sc_env, ptr %cmod_e, ptr %sc_cur, ptr null)
  %sc_res = call ptr @eval_expr(ptr %arena, ptr %sc_env, ptr %ob)
  %sc_res_ok = icmp ne ptr %sc_res, null
  br i1 %sc_res_ok, label %sc_store, label %ret_null

sc_store:
  %sc_rec_c = load i32, ptr @g_in_arena_reclaim, align 4
  %sc_no_rec = icmp eq i32 %sc_rec_c, 0
  %sc_cnt2 = load i64, ptr @g_st_cache_cnt, align 8
  %sc_room0 = icmp slt i64 %sc_cnt2, 64
  %sc_room = and i1 %sc_room0, %sc_no_rec
  br i1 %sc_room, label %sc_do_store, label %sc_ret_res

sc_do_store:
  %sc_op_dst = getelementptr inbounds [64 x ptr], ptr @g_st_cache_ops, i64 0, i64 %sc_cnt2
  store ptr %mop_e, ptr %sc_op_dst, align 8
  %sc_val_dst = getelementptr inbounds [64 x ptr], ptr @g_st_cache_vals, i64 0, i64 %sc_cnt2
  store ptr %sc_res, ptr %sc_val_dst, align 8
  %sc_ncnt = add i64 %sc_cnt2, 1
  store i64 %sc_ncnt, ptr @g_st_cache_cnt, align 8
  br label %sc_ret_res

sc_ret_res:
  ret ptr %sc_res

id_op_eval_perm:
  %p_perm_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %perm_efl = load i32, ptr %p_perm_efl, align 4
  %perm_kl = and i32 %perm_efl, 512
  %perm_has_kl = icmp ne i32 %perm_kl, 0
  br i1 %perm_has_kl, label %id_op_eval_normal, label %id_op_eval_perm_go
id_op_eval_perm_go:
  %perm_env = alloca %Env, align 8
  call void @env_init_root(ptr %perm_env, ptr %cmod_e, ptr null, ptr null)
  %rv_perm = call ptr @eval_expr(ptr %pa_ptr, ptr %perm_env, ptr %ob)
  %perm_ok = icmp ne ptr %rv_perm, null
  br i1 %perm_ok, label %id_op_store_perm, label %ret_null

id_op_store_perm:
  call void @pure_cache_store(ptr %mop_e, ptr %cmod_e, ptr %rv_perm, i8 1)
  ret ptr %rv_perm

id_op_eval_normal:
  %id_cd0 = load i32, ptr @g_call_depth, align 4
  %id_too = icmp sge i32 %id_cd0, 256
  br i1 %id_too, label %id_op_rec_err, label %id_op_run_norm

id_op_rec_err:
  %id_re = call ptr @eval_err(ptr @.str_err_rec, i32 %line)
  ret ptr %id_re

id_op_run_norm:
  %id_cd1 = add i32 %id_cd0, 1
  store i32 %id_cd1, ptr @g_call_depth, align 4
  %cur_em = load ptr, ptr %env, align 8
  %need_m_sw = icmp ne ptr %cmod_e, %cur_em
  br i1 %need_m_sw, label %id_op_run_sw, label %id_op_run_same

id_op_run_sw:
  %sw_env = alloca %Env, align 8
  call void @env_push(ptr %sw_env, ptr %env, i32 0, ptr null, i32 0)
  store ptr %cmod_e, ptr %sw_env, align 8
  %rv_mop_sw = call ptr @eval_expr(ptr %arena, ptr %sw_env, ptr %ob)
  store i32 %id_cd0, ptr @g_call_depth, align 4
  ret ptr %rv_mop_sw

id_op_run_same:
  %rv_mop = call ptr @eval_expr(ptr %arena, ptr %env, ptr %ob)
  store i32 %id_cd0, ptr @g_call_depth, align 4
  ret ptr %rv_mop

id_chk_unnamed_inst:
  ; Search unnamed INSTANCEs (int_val == 0) in cmod, then rmod if different
  br label %uinst_mod_start

uinst_mod_start:
  %umod_cur = phi ptr [ %cmod, %id_chk_unnamed_inst ], [ %rmod, %uinst_try_rmod ]
  %umod_phase = phi i32 [ 0, %id_chk_unnamed_inst ], [ 1, %uinst_try_rmod ]
  %p_insts = getelementptr inbounds %Module, ptr %umod_cur, i32 0, i32 10
  %insts = load ptr, ptr %p_insts, align 8
  %p_ni = getelementptr inbounds %Module, ptr %umod_cur, i32 0, i32 11
  %ni = load i64, ptr %p_ni, align 8
  br label %uinst_loop

uinst_loop:
  %ui = phi i64 [ 0, %uinst_mod_start ], [ %uni, %uinst_next ]
  %udone = icmp sge i64 %ui, %ni
  br i1 %udone, label %uinst_mod_done, label %uinst_body

uinst_mod_done:
  %u_can_rmod0 = icmp eq i32 %umod_phase, 0
  %u_diff_rmod = icmp ne ptr %cmod, %rmod
  %u_do_rmod = and i1 %u_can_rmod0, %u_diff_rmod
  br i1 %u_do_rmod, label %uinst_try_rmod, label %id_err_undef

uinst_try_rmod:
  br label %uinst_mod_start

uinst_body:
  %uslot = getelementptr inbounds ptr, ptr %insts, i64 %ui
  %uinst = load ptr, ptr %uslot, align 8
  %p_ualias = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 4
  %ualias = load i64, ptr %p_ualias, align 8
  %is_un = icmp eq i64 %ualias, 0
  br i1 %is_un, label %uinst_chk_subst, label %uinst_next

uinst_chk_subst:
  %p_usub0 = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 8
  %usub0 = load ptr, ptr %p_usub0, align 8
  %p_uscnt0 = getelementptr inbounds %AstNode, ptr %uinst, i32 0, i32 9
  %uscnt0 = load i64, ptr %p_uscnt0, align 8
  br label %uinst_sloop

uinst_sloop:
  %usi = phi i64 [ 0, %uinst_chk_subst ], [ %usni, %uinst_snext ]
  %usdone = icmp sge i64 %usi, %uscnt0
  br i1 %usdone, label %uinst_chk_mod, label %uinst_sbody

uinst_sbody:
  %usslot = getelementptr inbounds ptr, ptr %usub0, i64 %usi
  %usnode = load ptr, ptr %usslot, align 8
  %p_usls = getelementptr inbounds %AstNode, ptr %usnode, i32 0, i32 1
  %usls = load i32, ptr %p_usls, align 4
  %usmatch = icmp eq i32 %usls, %isym
  br i1 %usmatch, label %uinst_sfound, label %uinst_snext

uinst_sfound:
  %p_usrhs = getelementptr inbounds %AstNode, ptr %usnode, i32 0, i32 5
  %usrhs = load ptr, ptr %p_usrhs, align 8
  %us_env = alloca %Env, align 8
  call void @env_push(ptr %us_env, ptr %env, i32 0, ptr null, i32 0)
  store ptr %rmod, ptr %us_env, align 8
  %rv_us = call ptr @eval_expr(ptr %arena, ptr %us_env, ptr %usrhs)
  ret ptr %rv_us

uinst_snext:
  %usni = add i64 %usi, 1
  br label %uinst_sloop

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
  ; DyadicRationals 0-arg built-in identifiers Zero / One (only if not defined by user spec)
  %s_zero_d = load i32, ptr @g_sym_Zero, align 4
  %is_zero_d = icmp eq i32 %isym, %s_zero_d
  br i1 %is_zero_d, label %id_ret_dy_zero, label %id_chk_dy_one

id_ret_dy_zero:
  %rv_dyz = call ptr @eval_dyadic_reduce(ptr %arena, i64 0, i64 1)
  ret ptr %rv_dyz

id_chk_dy_one:
  %s_one_d = load i32, ptr @g_sym_One, align 4
  %is_one_d = icmp eq i32 %isym, %s_one_d
  br i1 %is_one_d, label %id_ret_dy_one, label %id_real_undef

id_ret_dy_one:
  %rv_dyo = call ptr @eval_dyadic_reduce(ptr %arena, i64 1, i64 1)
  ret ptr %rv_dyo

id_real_undef:
  %eu = call ptr @eval_err(ptr @.str_err_undef, i32 %line)
  ret ptr %eu

; --- Unary Operators ---
k_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %un_op = load i32, ptr %p_uop, align 4
  %p_uc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %is_enab = icmp eq i32 %un_op, 6
  br i1 %is_enab, label %u_enabled, label %u_chk_dom

u_chk_dom:
  br label %u_eval_arg

u_enabled:
  %en_rmod = call ptr @env_root_module(ptr %env)
  %p_env_nv = getelementptr inbounds %Module, ptr %en_rmod, i32 0, i32 1
  %en_nv = load i32, ptr %p_env_nv, align 4
  %en_nxt0 = call ptr @state_new(ptr %arena, i32 %en_nv)
  %en_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %en_env, ptr %env, i64 48)
  %p_en_fl = getelementptr inbounds %Env, ptr %en_env, i32 0, i32 6
  %en_fl0 = load i32, ptr %p_en_fl, align 4
  %en_is_p = and i32 %en_fl0, 1
  %en_primed = icmp ne i32 %en_is_p, 0
  br i1 %en_primed, label %u_en_shift, label %u_en_go

u_en_shift:
  %p_en_src_nxt = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %en_src_nxt = load ptr, ptr %p_en_src_nxt, align 8
  %p_en_cur = getelementptr inbounds %Env, ptr %en_env, i32 0, i32 1
  store ptr %en_src_nxt, ptr %p_en_cur, align 8
  %en_fl1 = and i32 %en_fl0, -2
  store i32 %en_fl1, ptr %p_en_fl, align 4
  br label %u_en_go

u_en_go:
  %p_en_nxt = getelementptr inbounds %Env, ptr %en_env, i32 0, i32 2
  store ptr %en_nxt0, ptr %p_en_nxt, align 8
  ; Save outer streaming globals and use 1-shot short-circuiting callback
  %sv_scb = load ptr, ptr @g_stream_cb, align 8
  %sv_sctx = load ptr, ptr @g_stream_ctx, align 8
  %sv_scnt = load i64, ptr @g_stream_count, align 8
  %sv_sstop = load i32, ptr @g_stream_stop, align 4
  %sv_serr = load i32, ptr @g_stream_err, align 4
  %en_found = alloca i32, align 4
  store i32 0, ptr %en_found, align 4
  store ptr @eval_enabled_cb, ptr @g_stream_cb, align 8
  store ptr %en_found, ptr @g_stream_ctx, align 8
  store i64 0, ptr @g_stream_count, align 8
  store i32 0, ptr @g_stream_stop, align 4
  store i32 0, ptr @g_stream_err, align 4
  %en_r = call i32 @eval_action(ptr %arena, ptr %en_env, ptr %uc0, ptr %en_nxt0, i32 0, ptr null)
  %en_serr = load i32, ptr @g_stream_err, align 4
  store ptr %sv_scb, ptr @g_stream_cb, align 8
  store ptr %sv_sctx, ptr @g_stream_ctx, align 8
  store i64 %sv_scnt, ptr @g_stream_count, align 8
  store i32 %sv_sstop, ptr @g_stream_stop, align 4
  store i32 %sv_serr, ptr @g_stream_err, align 4
  %en_err1 = icmp slt i32 %en_r, 0
  %en_err2 = icmp ne i32 %en_serr, 0
  %en_err = or i1 %en_err1, %en_err2
  br i1 %en_err, label %ret_null, label %u_en_chk

u_en_chk:
  %en_f = load i32, ptr %en_found, align 4
  %en_has = icmp ne i32 %en_f, 0
  %en_b = zext i1 %en_has to i64
  %rv_en = call ptr @val_make_bool(ptr %arena, i64 %en_b)
  ret ptr %rv_en

u_eval_arg:
  %is_u_union = icmp eq i32 %un_op, 4
  br i1 %is_u_union, label %u_eval_union_arg, label %u_eval_arg_go

u_eval_union_arg:
  %u_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %u_env, ptr %env, i64 48)
  %p_u_efl = getelementptr inbounds %Env, ptr %u_env, i32 0, i32 6
  %u_efl0 = load i32, ptr %p_u_efl, align 4
  %u_efl1 = or i32 %u_efl0, 512
  store i32 %u_efl1, ptr %p_u_efl, align 4
  %uv_u = call ptr @eval_expr(ptr %arena, ptr %u_env, ptr %uc0)
  %uv_u_null = icmp eq ptr %uv_u, null
  br i1 %uv_u_null, label %ret_null, label %uop_sw

u_eval_arg_go:
  %uv_n = call ptr @eval_expr(ptr %arena, ptr %env, ptr %uc0)
  %uv_null = icmp eq ptr %uv_n, null
  br i1 %uv_null, label %ret_null, label %uop_sw

uop_sw:
  %uv = phi ptr [ %uv_u, %u_eval_union_arg ], [ %uv_n, %u_eval_arg_go ]
  switch i32 %un_op, label %err_ast [
    i32 1, label %u_not
    i32 2, label %u_neg
    i32 3, label %u_subset
    i32 4, label %u_union
    i32 5, label %u_domain
  ]

u_not:
  %uv_bt = load i32, ptr %uv, align 4
  %uv_is_b = icmp eq i32 %uv_bt, 0
  br i1 %uv_is_b, label %u_not_ok, label %err_type

u_not_ok:
  %p_un = getelementptr inbounds %Val, ptr %uv, i32 0, i32 3
  %un = load i64, ptr %p_un, align 8
  %un_z = icmp eq i64 %un, 0
  %un_r = zext i1 %un_z to i64
  %rv_not = call ptr @val_make_bool(ptr %arena, i64 %un_r)
  ret ptr %rv_not

u_neg:
  %uv_it = load i32, ptr %uv, align 4
  %uv_is_i = icmp eq i32 %uv_it, 1
  br i1 %uv_is_i, label %u_neg_ok, label %err_type

u_neg_ok:
  %p_ug = getelementptr inbounds %Val, ptr %uv, i32 0, i32 3
  %ug = load i64, ptr %p_ug, align 8
  %ug_r = sub i64 0, %ug
  %ug_lo = icmp slt i64 %ug_r, -2147483648
  %ug_hi = icmp sgt i64 %ug_r, 2147483647
  %ug_ovf = or i1 %ug_lo, %ug_hi
  br i1 %ug_ovf, label %err_int_ovf, label %u_neg_ret

u_neg_ret:
  %rv_neg = call ptr @val_make_int(ptr %arena, i64 %ug_r)
  ret ptr %rv_neg

u_subset:
  %rv_sub = call ptr @eval_set_powerset(ptr %arena, ptr %uv)
  ret ptr %rv_sub

u_union:
  %rv_uni = call ptr @eval_set_union(ptr %arena, ptr %uv)
  ret ptr %rv_uni

u_domain:
  %ud_tag = load i32, ptr %uv, align 4
  %ud_is_lf = icmp eq i32 %ud_tag, 9
  br i1 %ud_is_lf, label %u_dom_lf, label %u_dom_std
u_dom_lf:
  %ud_lfp = getelementptr inbounds %Val, ptr %uv, i32 0, i32 5
  %ud_lf = load ptr, ptr %ud_lfp, align 8
  %ud_rv = call ptr @eval_lazy_func_domain(ptr %arena, ptr %ud_lf)
  ret ptr %ud_rv
u_dom_std:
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
  ; Short-circuit boolean ops and lazy \in / \notin / \subseteq / incremental \cup first
  switch i32 %bop, label %bin_eval_both [
    i32 1,  label %b_and
    i32 2,  label %b_or
    i32 3,  label %b_implies
    i32 18, label %b_in
    i32 19, label %b_notin
    i32 20, label %b_subseteq_lazy
    i32 21, label %b_cup_fast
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
  br i1 %ein_err, label %ret_null, label %b_in_rhs

b_in_rhs:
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
  br i1 %eni_err, label %ret_null, label %b_ni_rhs

b_ni_rhs:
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
  br i1 %sll_err, label %ret_null, label %b_sub_rhs_eval

b_sub_rhs_eval:
  %sl_rhs = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc1)
  %slr_err = icmp eq ptr %sl_rhs, null
  br i1 %slr_err, label %ret_null, label %b_sub_rhs_type

b_sub_rhs_type:
  %sl_rt = load i32, ptr %sl_rhs, align 4
  %sl_r4 = icmp eq i32 %sl_rt, 4
  %sl_r8 = icmp eq i32 %sl_rt, 8
  %sl_r10 = icmp eq i32 %sl_rt, 10
  %sl_r48 = or i1 %sl_r4, %sl_r8
  %sl_rok = or i1 %sl_r48, %sl_r10
  br i1 %sl_rok, label %b_sub_loop_init, label %err_type

b_sub_loop_init:
  %sl_len_p = alloca i64, align 8
  %sl_arr = call ptr @val_set_to_array(ptr %arena, ptr %sl_lhs, ptr %sl_len_p)
  %sl_len = load i64, ptr %sl_len_p, align 8
  %sl_inf = icmp slt i64 %sl_len, 0
  br i1 %sl_inf, label %b_sub_inf, label %b_sub_loop

b_sub_inf:
  %sl_ist = icmp eq i64 %sl_len, -1
  br i1 %sl_ist, label %err_type, label %b_sub_inf_eq

b_sub_inf_eq:
  %sl_eq_inf = call i32 @eval_val_eq_force(ptr %arena, ptr %sl_lhs, ptr %sl_rhs, i32 %line)
  %sl_eq_ok = icmp eq i32 %sl_eq_inf, 1
  br i1 %sl_eq_ok, label %ret_true_val, label %b_sub_inf_err

b_sub_inf_err:
  %sl_ierr = call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret ptr %sl_ierr

b_sub_loop:
  %sli = phi i64 [ 0, %b_sub_loop_init ], [ %slni, %b_sub_next ]
  %sldone = icmp sge i64 %sli, %sl_len
  br i1 %sldone, label %ret_true_val, label %b_sub_body

b_sub_body:
  %slslot = getelementptr inbounds ptr, ptr %sl_arr, i64 %sli
  %slel = load ptr, ptr %slslot, align 8
  %slm = call i32 @eval_val_in(ptr %arena, ptr %slel, ptr %sl_rhs, i32 %line)
  %slm_err = icmp slt i32 %slm, 0
  br i1 %slm_err, label %ret_null, label %b_sub_chk

b_sub_chk:
  %slm_ok = icmp ne i32 %slm, 0
  br i1 %slm_ok, label %b_sub_next, label %ret_false_val

b_sub_next:
  %slni = add i64 %sli, 1
  br label %b_sub_loop

b_cup_fast:
  ; Incremental S \cup {e} or {e} \cup S fast-path via @val_set_insert_one
  %k_bc1 = load i32, ptr %bc1, align 4
  %bc1_enum = icmp eq i32 %k_bc1, 23
  br i1 %bc1_enum, label %cup_chk_r1, label %cup_chk_l

cup_chk_r1:
  %p_bc1c = getelementptr inbounds %AstNode, ptr %bc1, i32 0, i32 9
  %bc1c = load i64, ptr %p_bc1c, align 8
  %bc1_one = icmp eq i64 %bc1c, 1
  br i1 %bc1_one, label %cup_ins_r, label %cup_chk_l

cup_ins_r:
  %cs_r = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0)
  %csr_err = icmp eq ptr %cs_r, null
  br i1 %csr_err, label %ret_null, label %cup_ins_r2

cup_ins_r2:
  %p_bc1i = getelementptr inbounds %AstNode, ptr %bc1, i32 0, i32 8
  %bc1i = load ptr, ptr %p_bc1i, align 8
  %bc1_e0 = load ptr, ptr %bc1i, align 8
  %ce_r = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc1_e0)
  %cer_err = icmp eq ptr %ce_r, null
  br i1 %cer_err, label %ret_null, label %cup_ins_r_do

cup_ins_r_do:
  %csr_t = load i32, ptr %cs_r, align 4
  %csr_10 = icmp eq i32 %csr_t, 10
  br i1 %csr_10, label %cup_ins_r_lazy, label %cup_ins_r_chk48
cup_ins_r_lazy:
  %ce_r_arr = call ptr @arena_alloc(ptr %arena, i64 8)
  store ptr %ce_r, ptr %ce_r_arr, align 8
  %ce_r_set = call ptr @val_make_set(ptr %arena, ptr %ce_r_arr, i64 1)
  %rv_cir_l = call ptr @eval_set_cup(ptr %arena, ptr %cs_r, ptr %ce_r_set)
  ret ptr %rv_cir_l
cup_ins_r_chk48:
  %csr_4 = icmp eq i32 %csr_t, 4
  %csr_8 = icmp eq i32 %csr_t, 8
  %csr_ok = or i1 %csr_4, %csr_8
  br i1 %csr_ok, label %cup_ins_r_go, label %err_type

cup_ins_r_go:
  %rv_cir = call ptr @val_set_insert_one(ptr %arena, ptr %cs_r, ptr %ce_r)
  %cir_null = icmp eq ptr %rv_cir, null
  br i1 %cir_null, label %cup_ins_err, label %cup_ins_r_ok

cup_ins_r_ok:
  ret ptr %rv_cir

cup_ins_err:
  %ci_ce = call i32 @val_take_cmp_err()
  %ci_is_ce = icmp ne i32 %ci_ce, 0
  br i1 %ci_is_ce, label %err_cmp, label %cup_ins_r_lazy

cup_chk_l:
  %k_bc0 = load i32, ptr %bc0, align 4
  %bc0_enum = icmp eq i32 %k_bc0, 23
  br i1 %bc0_enum, label %cup_chk_l1, label %bin_eval_both

cup_chk_l1:
  %p_bc0c = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 9
  %bc0c = load i64, ptr %p_bc0c, align 8
  %bc0_one = icmp eq i64 %bc0c, 1
  br i1 %bc0_one, label %cup_ins_l, label %bin_eval_both

cup_ins_l:
  %p_bc0i = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 8
  %bc0i = load ptr, ptr %p_bc0i, align 8
  %bc0_e0 = load ptr, ptr %bc0i, align 8
  %ce_l = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc0_e0)
  %cel_err = icmp eq ptr %ce_l, null
  br i1 %cel_err, label %ret_null, label %cup_ins_l2

cup_ins_l2:
  %cs_l = call ptr @eval_expr(ptr %arena, ptr %env, ptr %bc1)
  %csl_err = icmp eq ptr %cs_l, null
  br i1 %csl_err, label %ret_null, label %cup_ins_l_do

cup_ins_l_do:
  %csl_t = load i32, ptr %cs_l, align 4
  %csl_10 = icmp eq i32 %csl_t, 10
  br i1 %csl_10, label %cup_ins_l_lazy, label %cup_ins_l_chk48
cup_ins_l_lazy:
  %ce_l_arr = call ptr @arena_alloc(ptr %arena, i64 8)
  store ptr %ce_l, ptr %ce_l_arr, align 8
  %ce_l_set = call ptr @val_make_set(ptr %arena, ptr %ce_l_arr, i64 1)
  %rv_cil_l = call ptr @eval_set_cup(ptr %arena, ptr %ce_l_set, ptr %cs_l)
  ret ptr %rv_cil_l
cup_ins_l_chk48:
  %csl_4 = icmp eq i32 %csl_t, 4
  %csl_8 = icmp eq i32 %csl_t, 8
  %csl_ok = or i1 %csl_4, %csl_8
  br i1 %csl_ok, label %cup_ins_l_go, label %err_type

cup_ins_l_go:
  %rv_cil = call ptr @val_set_insert_one(ptr %arena, ptr %cs_l, ptr %ce_l)
  %cil_null = icmp eq ptr %rv_cil, null
  br i1 %cil_null, label %cup_ins_l_err, label %cup_ins_l_ok

cup_ins_l_err:
  %cil_ce = call i32 @val_take_cmp_err()
  %cil_is_ce = icmp ne i32 %cil_ce, 0
  br i1 %cil_is_ce, label %err_cmp, label %cup_ins_l_lazy

cup_ins_l_ok:
  ret ptr %rv_cil

bin_eval_both:
  %lv = call ptr @eval_leaf_fast(ptr %arena, ptr %env, ptr %bc0)
  %lv_null = icmp eq ptr %lv, null
  br i1 %lv_null, label %ret_null, label %bin_eval_r

bin_eval_r:
  %rv = call ptr @eval_leaf_fast(ptr %arena, ptr %env, ptr %bc1)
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
  %iff_lt = load i32, ptr %lv, align 4
  %iff_rt = load i32, ptr %rv, align 4
  %iff_lb = icmp eq i32 %iff_lt, 0
  %iff_rb = icmp eq i32 %iff_rt, 0
  %iff_ok = and i1 %iff_lb, %iff_rb
  br i1 %iff_ok, label %b_iff_do, label %err_type

b_iff_do:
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
  %eq_i = call i32 @eval_val_eq_force(ptr %arena, ptr %lv, ptr %rv, i32 %line)
  %eq_err = icmp slt i32 %eq_i, 0
  br i1 %eq_err, label %ret_null, label %b_eq_ok

b_eq_ok:
  %eq_64 = sext i32 %eq_i to i64
  %rv_eq = call ptr @val_make_bool(ptr %arena, i64 %eq_64)
  ret ptr %rv_eq

b_neq:
  %neq_i = call i32 @eval_val_eq_force(ptr %arena, ptr %lv, ptr %rv, i32 %line)
  %neq_err = icmp slt i32 %neq_i, 0
  br i1 %neq_err, label %ret_null, label %b_neq_ok

b_neq_ok:
  %neq_b = icmp eq i32 %neq_i, 0
  %neq_64 = zext i1 %neq_b to i64
  %rv_neq = call ptr @val_make_bool(ptr %arena, i64 %neq_64)
  ret ptr %rv_neq

err_cmp:
  %ecm = call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret ptr %ecm

b_lt:
  %lt_lt = load i32, ptr %lv, align 4
  %lt_rt = load i32, ptr %rv, align 4
  %lt_li = icmp eq i32 %lt_lt, 1
  %lt_ri = icmp eq i32 %lt_rt, 1
  %lt_ok = and i1 %lt_li, %lt_ri
  br i1 %lt_ok, label %b_lt_do, label %err_type

b_lt_do:
  %p_lt1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %lt1 = load i64, ptr %p_lt1, align 8
  %p_lt2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %lt2 = load i64, ptr %p_lt2, align 8
  %lt_b = icmp slt i64 %lt1, %lt2
  %lt_64 = zext i1 %lt_b to i64
  %rv_lt = call ptr @val_make_bool(ptr %arena, i64 %lt_64)
  ret ptr %rv_lt

b_le:
  %le_lt = load i32, ptr %lv, align 4
  %le_rt = load i32, ptr %rv, align 4
  %le_li = icmp eq i32 %le_lt, 1
  %le_ri = icmp eq i32 %le_rt, 1
  %le_ok = and i1 %le_li, %le_ri
  br i1 %le_ok, label %b_le_do, label %err_type

b_le_do:
  %p_le1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %le1 = load i64, ptr %p_le1, align 8
  %p_le2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %le2 = load i64, ptr %p_le2, align 8
  %le_b = icmp sle i64 %le1, %le2
  %le_64 = zext i1 %le_b to i64
  %rv_le = call ptr @val_make_bool(ptr %arena, i64 %le_64)
  ret ptr %rv_le

b_gt:
  %gt_lt = load i32, ptr %lv, align 4
  %gt_rt = load i32, ptr %rv, align 4
  %gt_li = icmp eq i32 %gt_lt, 1
  %gt_ri = icmp eq i32 %gt_rt, 1
  %gt_ok = and i1 %gt_li, %gt_ri
  br i1 %gt_ok, label %b_gt_do, label %err_type

b_gt_do:
  %p_gt1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %gt1 = load i64, ptr %p_gt1, align 8
  %p_gt2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %gt2 = load i64, ptr %p_gt2, align 8
  %gt_b = icmp sgt i64 %gt1, %gt2
  %gt_64 = zext i1 %gt_b to i64
  %rv_gt = call ptr @val_make_bool(ptr %arena, i64 %gt_64)
  ret ptr %rv_gt

b_ge:
  %ge_lt = load i32, ptr %lv, align 4
  %ge_rt = load i32, ptr %rv, align 4
  %ge_li = icmp eq i32 %ge_lt, 1
  %ge_ri = icmp eq i32 %ge_rt, 1
  %ge_ok = and i1 %ge_li, %ge_ri
  br i1 %ge_ok, label %b_ge_do, label %err_type

b_ge_do:
  %p_ge1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %ge1 = load i64, ptr %p_ge1, align 8
  %p_ge2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %ge2 = load i64, ptr %p_ge2, align 8
  %ge_b = icmp sge i64 %ge1, %ge2
  %ge_64 = zext i1 %ge_b to i64
  %rv_ge = call ptr @val_make_bool(ptr %arena, i64 %ge_64)
  ret ptr %rv_ge

b_add:
  %ad_lt = load i32, ptr %lv, align 4
  %ad_rt = load i32, ptr %rv, align 4
  %ad_li = icmp eq i32 %ad_lt, 1
  %ad_ri = icmp eq i32 %ad_rt, 1
  %ad_ok = and i1 %ad_li, %ad_ri
  br i1 %ad_ok, label %b_add_do, label %err_type

b_add_do:
  %p_a1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %a1 = load i64, ptr %p_a1, align 8
  %p_a2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %a2 = load i64, ptr %p_a2, align 8
  %sum = add i64 %a1, %a2
  %sum_lo = icmp slt i64 %sum, -2147483648
  %sum_hi = icmp sgt i64 %sum, 2147483647
  %sum_ovf = or i1 %sum_lo, %sum_hi
  br i1 %sum_ovf, label %err_int_ovf, label %b_add_ret

b_add_ret:
  %rv_add = call ptr @val_make_int(ptr %arena, i64 %sum)
  ret ptr %rv_add

b_sub:
  %sb_lt = load i32, ptr %lv, align 4
  %sb_rt = load i32, ptr %rv, align 4
  %sb_li = icmp eq i32 %sb_lt, 1
  %sb_ri = icmp eq i32 %sb_rt, 1
  %sb_ok = and i1 %sb_li, %sb_ri
  br i1 %sb_ok, label %b_sub_do, label %err_type

b_sub_do:
  %p_s1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %s1 = load i64, ptr %p_s1, align 8
  %p_s2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %s2 = load i64, ptr %p_s2, align 8
  %dif = sub i64 %s1, %s2
  %dif_lo = icmp slt i64 %dif, -2147483648
  %dif_hi = icmp sgt i64 %dif, 2147483647
  %dif_ovf = or i1 %dif_lo, %dif_hi
  br i1 %dif_ovf, label %err_int_ovf, label %b_sub_ok

b_sub_ok:
  %rv_bsub = call ptr @val_make_int(ptr %arena, i64 %dif)
  ret ptr %rv_bsub

b_mul:
  %ml_lt = load i32, ptr %lv, align 4
  %ml_rt = load i32, ptr %rv, align 4
  %ml_li = icmp eq i32 %ml_lt, 1
  %ml_ri = icmp eq i32 %ml_rt, 1
  %ml_ok = and i1 %ml_li, %ml_ri
  br i1 %ml_ok, label %b_mul_do, label %err_type

b_mul_do:
  %p_m1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %m1 = load i64, ptr %p_m1, align 8
  %p_m2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %m2 = load i64, ptr %p_m2, align 8
  %prd_pair = call {i64, i1} @llvm.smul.with.overflow.i64(i64 %m1, i64 %m2)
  %prd = extractvalue {i64, i1} %prd_pair, 0
  %prd_ov64 = extractvalue {i64, i1} %prd_pair, 1
  %prd_lo = icmp slt i64 %prd, -2147483648
  %prd_hi = icmp sgt i64 %prd, 2147483647
  %prd_32 = or i1 %prd_lo, %prd_hi
  %prd_ovf = or i1 %prd_ov64, %prd_32
  br i1 %prd_ovf, label %err_int_ovf, label %b_mul_ret

b_mul_ret:
  %rv_mul = call ptr @val_make_int(ptr %arena, i64 %prd)
  ret ptr %rv_mul

b_div:
  %dv_lt = load i32, ptr %lv, align 4
  %dv_rt = load i32, ptr %rv, align 4
  %dv_li = icmp eq i32 %dv_lt, 1
  %dv_ri = icmp eq i32 %dv_rt, 1
  %dv_ok = and i1 %dv_li, %dv_ri
  br i1 %dv_ok, label %b_div_do, label %err_type

b_div_do:
  %p_d1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %d1 = load i64, ptr %p_d1, align 8
  %p_d2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %d2 = load i64, ptr %p_d2, align 8
  %d2_z = icmp eq i64 %d2, 0
  br i1 %d2_z, label %err_div0, label %do_div

do_div:
  %d1_min = icmp eq i64 %d1, -9223372036854775808
  %d2_m1 = icmp eq i64 %d2, -1
  %div_ovf = and i1 %d1_min, %d2_m1
  br i1 %div_ovf, label %err_div0, label %do_div_ok

do_div_ok:
  %q = call i64 @tla_div(i64 %d1, i64 %d2)
  %q_lo = icmp slt i64 %q, -2147483648
  %q_hi = icmp sgt i64 %q, 2147483647
  %q_ovf = or i1 %q_lo, %q_hi
  br i1 %q_ovf, label %err_int_ovf, label %do_div_ret

do_div_ret:
  %rv_div = call ptr @val_make_int(ptr %arena, i64 %q)
  ret ptr %rv_div

b_mod:
  %md_lt = load i32, ptr %lv, align 4
  %md_rt = load i32, ptr %rv, align 4
  %md_li = icmp eq i32 %md_lt, 1
  %md_ri = icmp eq i32 %md_rt, 1
  %md_ok = and i1 %md_li, %md_ri
  br i1 %md_ok, label %b_mod_do, label %err_type

b_mod_do:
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
  %pw_lt = load i32, ptr %lv, align 4
  %pw_rt = load i32, ptr %rv, align 4
  %pw_li = icmp eq i32 %pw_lt, 1
  %pw_ri = icmp eq i32 %pw_rt, 1
  %pw_ok = and i1 %pw_li, %pw_ri
  br i1 %pw_ok, label %b_pow_do, label %err_type

b_pow_do:
  %p_pw1 = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %pw1 = load i64, ptr %p_pw1, align 8
  %p_pw2 = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %pw2 = load i64, ptr %p_pw2, align 8
  %pw1_z = icmp eq i64 %pw1, 0
  %pw2_z = icmp eq i64 %pw2, 0
  %is_0p0 = and i1 %pw1_z, %pw2_z
  br i1 %is_0p0, label %err_0pow0, label %b_pow_chk_neg

err_0pow0:
  %e0p0 = call ptr @eval_err(ptr @.str_err_0pow0, i32 %line)
  ret ptr %e0p0

b_pow_chk_neg:
  %pw2_neg = icmp slt i64 %pw2, 0
  br i1 %pw2_neg, label %err_negpow, label %b_pow_chk_ovf

err_negpow:
  %enp = call ptr @eval_err(ptr @.str_err_negpow, i32 %line)
  ret ptr %enp

b_pow_chk_ovf:
  %pw = call i64 @tla_pow(i64 %pw1, i64 %pw2)
  %pw1_triv0 = icmp eq i64 %pw1, 0
  %pw1_triv1 = icmp eq i64 %pw1, 1
  %pw1_trivm = icmp eq i64 %pw1, -1
  %pw1_triv_a = or i1 %pw1_triv0, %pw1_triv1
  %pw1_triv = or i1 %pw1_triv_a, %pw1_trivm
  %pw2_huge = icmp sge i64 %pw2, 32
  %pw_hi = icmp sgt i64 %pw, 2147483647
  %pw_lo = icmp slt i64 %pw, -2147483648
  %pw_o1 = or i1 %pw_hi, %pw_lo
  %pw_o2 = or i1 %pw_o1, %pw2_huge
  %pw_ntriv = xor i1 %pw1_triv, true
  %pw_ovf = and i1 %pw_ntriv, %pw_o2
  br i1 %pw_ovf, label %err_pow_ovf, label %b_pow_ok

err_pow_ovf:
  %epov = call ptr @eval_err(ptr @.str_err_pow_ovf, i32 %line)
  ret ptr %epov

b_pow_ok:
  %rv_pw = call ptr @val_make_int(ptr %arena, i64 %pw)
  ret ptr %rv_pw

b_dotdot:
  %dd_lt = load i32, ptr %lv, align 4
  %dd_rt = load i32, ptr %rv, align 4
  %dd_li = icmp eq i32 %dd_lt, 1
  %dd_ri = icmp eq i32 %dd_rt, 1
  %dd_ok = and i1 %dd_li, %dd_ri
  br i1 %dd_ok, label %b_dotdot_do, label %err_type

b_dotdot_do:
  %p_lo = getelementptr inbounds %Val, ptr %lv, i32 0, i32 3
  %lo = load i64, ptr %p_lo, align 8
  %p_hi = getelementptr inbounds %Val, ptr %rv, i32 0, i32 3
  %hi = load i64, ptr %p_hi, align 8
  %rv_iv = call ptr @val_make_interval(ptr %arena, i64 %lo, i64 %hi)
  ret ptr %rv_iv

b_subseteq:
  %ss_i = call i32 @eval_set_subset(ptr %arena, ptr %lv, ptr %rv)
  %ss_err = icmp slt i32 %ss_i, 0
  br i1 %ss_err, label %ret_null, label %b_sub_ret

b_sub_ret:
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
  %cross_lkind = load i32, ptr %bc0, align 4
  %cross_is_bin = icmp eq i32 %cross_lkind, 11
  %cross_lop_p = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 1
  %cross_lop = load i32, ptr %cross_lop_p, align 4
  %cross_is_op = icmp eq i32 %cross_lop, 24
  %cross_flag_p = getelementptr inbounds %AstNode, ptr %bc0, i32 0, i32 3
  %cross_flag = load i32, ptr %cross_flag_p, align 4
  %cross_group_bit = and i32 %cross_flag, 65536
  %cross_ungrouped = icmp eq i32 %cross_group_bit, 0
  %cross_nested = and i1 %cross_is_bin, %cross_is_op
  %cross_flatten = and i1 %cross_nested, %cross_ungrouped
  %rv_cr = call ptr @eval_set_cross(ptr %arena, ptr %lv, ptr %rv, i1 %cross_flatten)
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
  %rv_at_n = icmp eq ptr %rv_at, null
  br i1 %rv_at_n, label %err_type, label %b_atat_ok
b_atat_ok:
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
  %ueq = call i32 @eval_val_eq_force(ptr %arena, ptr %u_cur, ptr %u_nxt, i32 %line)
  %u_err = icmp slt i32 %ueq, 0
  br i1 %u_err, label %ret_null, label %unc_cmp_ok

unc_cmp_ok:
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
  %is_fa = icmp eq i32 %qop, 1
  ; Check fused quantifier over single non-tuple AST_SET_FILTER (0 intermediate VAL_SET alloc!)
  %q_is_1 = icmp eq i64 %qcnt, 1
  br i1 %q_is_1, label %q_chk_fuse, label %q_normal

q_chk_fuse:
  %qb0 = load ptr, ptr %qb, align 8
  %p_qb0f = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 3
  %qb0f = load i32, ptr %p_qb0f, align 4
  %qb0_t = and i32 %qb0f, 8
  %qb0_nt = icmp eq i32 %qb0_t, 0
  %p_qb0c = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 9
  %qb0c = load i64, ptr %p_qb0c, align 8
  %qb0_s = icmp sle i64 %qb0c, 1
  %qb0_ok = and i1 %qb0_nt, %qb0_s
  br i1 %qb0_ok, label %q_chk_fuse2, label %q_normal

q_chk_fuse2:
  %p_qb0d = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %qb0d = load ptr, ptr %p_qb0d, align 8
  %qfnode = call ptr @eval_unwrap_filter_ast(ptr %env, ptr %qb0d)
  %q_can_fuse = icmp ne ptr %qfnode, null
  br i1 %q_can_fuse, label %q_fused, label %q_normal

q_fused:
  %p_qfb = getelementptr inbounds %AstNode, ptr %qfnode, i32 0, i32 5
  %qfb = load ptr, ptr %p_qfb, align 8
  %p_qfp = getelementptr inbounds %AstNode, ptr %qfnode, i32 0, i32 6
  %qfp = load ptr, ptr %p_qfp, align 8
  %p_qfdom = getelementptr inbounds %AstNode, ptr %qfb, i32 0, i32 5
  %qfdom = load ptr, ptr %p_qfdom, align 8
  %qf_base = call ptr @eval_expr(ptr %arena, ptr %env, ptr %qfdom)
  %qfb_err = icmp eq ptr %qf_base, null
  br i1 %qfb_err, label %ret_null, label %qf_loop_init

qf_loop_init:
  %qf_lp = alloca i64, align 8
  %qf_arr = call ptr @val_set_to_array(ptr %arena, ptr %qf_base, ptr %qf_lp)
  %qf_len = load i64, ptr %qf_lp, align 8
  %qf_inf = icmp slt i64 %qf_len, 0
  br i1 %qf_inf, label %qf_inf_err, label %qf_loop_go

qf_inf_err:
  %qf_ie = call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret ptr %qf_ie

qf_loop_go:
  %p_qfsym = getelementptr inbounds %AstNode, ptr %qfb, i32 0, i32 1
  %qfsym = load i32, ptr %p_qfsym, align 4
  %p_qosym = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 1
  %qosym = load i32, ptr %p_qosym, align 4
  %qf_env1 = alloca %Env, align 8
  %qf_env2 = alloca %Env, align 8
  %qf_old1 = call ptr @loc_swap(i32 %qfsym, ptr null)
  %qf_old2 = call ptr @loc_swap(i32 %qosym, ptr null)
  br label %qf_loop

qf_loop:
  %qfi = phi i64 [ 0, %qf_loop_go ], [ %qfni, %qf_next ]
  %qfdone = icmp sge i64 %qfi, %qf_len
  br i1 %qfdone, label %qf_finish, label %qf_body

qf_body:
  %qfslot = getelementptr inbounds ptr, ptr %qf_arr, i64 %qfi
  %qfel = load ptr, ptr %qfslot, align 8
  call void @env_push(ptr %qf_env1, ptr %env, i32 %qfsym, ptr %qfel, i32 0)
  call void @loc_restore(i32 %qfsym, ptr %qfel)
  %qf_in = call i32 @eval_bool(ptr %arena, ptr %qf_env1, ptr %qfp)
  %qf_in_err = icmp slt i32 %qf_in, 0
  br i1 %qf_in_err, label %qf_err_exit, label %qf_chk_in

qf_chk_in:
  %qf_match = icmp ne i32 %qf_in, 0
  br i1 %qf_match, label %qf_eval_outer, label %qf_next

qf_eval_outer:
  call void @loc_restore(i32 %qfsym, ptr %qf_old1)
  call void @env_push(ptr %qf_env2, ptr %env, i32 %qosym, ptr %qfel, i32 0)
  call void @loc_restore(i32 %qosym, ptr %qfel)
  %qf_out = call i32 @eval_bool(ptr %arena, ptr %qf_env2, ptr %qbody)
  %qf_out_err = icmp slt i32 %qf_out, 0
  br i1 %qf_out_err, label %qf_err_exit, label %qf_chk_sc

qf_chk_sc:
  br i1 %is_fa, label %qf_sc_fa, label %qf_sc_ex

qf_sc_fa:
  %qf_is_f = icmp eq i32 %qf_out, 0
  br i1 %qf_is_f, label %qf_ret_false, label %qf_next

qf_sc_ex:
  %qf_is_t = icmp ne i32 %qf_out, 0
  br i1 %qf_is_t, label %qf_ret_true, label %qf_next

qf_next:
  %qfni = add i64 %qfi, 1
  br label %qf_loop

qf_finish:
  call void @loc_restore(i32 %qosym, ptr %qf_old2)
  call void @loc_restore(i32 %qfsym, ptr %qf_old1)
  br i1 %is_fa, label %ret_true_val, label %ret_false_val

qf_ret_true:
  call void @loc_restore(i32 %qosym, ptr %qf_old2)
  call void @loc_restore(i32 %qfsym, ptr %qf_old1)
  br label %ret_true_val

qf_ret_false:
  call void @loc_restore(i32 %qosym, ptr %qf_old2)
  call void @loc_restore(i32 %qfsym, ptr %qf_old1)
  br label %ret_false_val

qf_err_exit:
  call void @loc_restore(i32 %qosym, ptr %qf_old2)
  call void @loc_restore(i32 %qfsym, ptr %qf_old1)
  ret ptr null

q_normal:
  %qkbuf = alloca [32 x ptr], align 8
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
  %se_res_null = icmp eq ptr %rv_se, null
  br i1 %se_res_null, label %se_cmp_err, label %se_ret_ok

se_cmp_err:
  %se_ce = call i32 @val_take_cmp_err()
  %p_se_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %se_efl = load i32, ptr %p_se_efl, align 4
  %se_kl = and i32 %se_efl, 512
  %se_is_kl = icmp ne i32 %se_kl, 0
  br i1 %se_is_kl, label %se_ret_unnorm, label %se_ret_cmp_err

se_ret_unnorm:
  %rv_seu = call ptr @val_make_set_unnorm(ptr %arena, ptr %se_arr, i64 %sec)
  ret ptr %rv_seu

se_ret_cmp_err:
  %sec_e = call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret ptr %sec_e

se_ret_ok:
  ret ptr %rv_se

; --- Set Filter {x \in S : P} ---
k_set_filter:
  %p_sfb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sfb = load ptr, ptr %p_sfb, align 8
  %p_sfp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %sfp = load ptr, ptr %p_sfp, align 8
  ; Fast exact algebraic rewrite: {E \in SUBSET S : \A e \in E : P(e)} == SUBSET {e \in S : P(e)}
  %p_sfb_fl = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 3
  %sfb_fl = load i32, ptr %p_sfb_fl, align 4
  %sfb_nontup = icmp eq i32 %sfb_fl, 0
  %p_sfb_cnt = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 9
  %sfb_cnt = load i64, ptr %p_sfb_cnt, align 8
  %sfb_one = icmp sle i64 %sfb_cnt, 1
  %sf_chk1 = and i1 %sfb_nontup, %sfb_one
  br i1 %sf_chk1, label %sf_chk_sub, label %sf_normal

sf_chk_sub:
  %p_sfb_dom = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 5
  %sfb_dom = load ptr, ptr %p_sfb_dom, align 8
  %sfb_dom_ok = icmp ne ptr %sfb_dom, null
  br i1 %sfb_dom_ok, label %sf_chk_sub2, label %sf_normal

sf_chk_sub2:
  %p_sd_k = getelementptr inbounds %AstNode, ptr %sfb_dom, i32 0, i32 0
  %sd_k = load i32, ptr %p_sd_k, align 4
  %p_sd_op = getelementptr inbounds %AstNode, ptr %sfb_dom, i32 0, i32 1
  %sd_op = load i32, ptr %p_sd_op, align 4
  %is_sub_u = icmp eq i32 %sd_k, 10
  %is_sub_op = icmp eq i32 %sd_op, 3
  %is_sub = and i1 %is_sub_u, %is_sub_op
  br i1 %is_sub, label %sf_chk_quant, label %sf_normal

sf_chk_quant:
  %p_qp_k = getelementptr inbounds %AstNode, ptr %sfp, i32 0, i32 0
  %qp_k = load i32, ptr %p_qp_k, align 4
  %p_qp_op = getelementptr inbounds %AstNode, ptr %sfp, i32 0, i32 1
  %qp_op = load i32, ptr %p_qp_op, align 4
  %p_qp_cnt = getelementptr inbounds %AstNode, ptr %sfp, i32 0, i32 9
  %qp_cnt = load i64, ptr %p_qp_cnt, align 8
  %is_fa_q = icmp eq i32 %qp_k, 20
  %is_fa_op = icmp eq i32 %qp_op, 1
  %is_fa_1 = icmp eq i64 %qp_cnt, 1
  %fa_12 = and i1 %is_fa_q, %is_fa_op
  %fa_ok = and i1 %fa_12, %is_fa_1
  br i1 %fa_ok, label %sf_chk_qdom, label %sf_normal

sf_chk_qdom:
  %p_qit = getelementptr inbounds %AstNode, ptr %sfp, i32 0, i32 8
  %qit = load ptr, ptr %p_qit, align 8
  %qb_in = load ptr, ptr %qit, align 8
  %p_qbf = getelementptr inbounds %AstNode, ptr %qb_in, i32 0, i32 3
  %qbf = load i32, ptr %p_qbf, align 4
  %p_qbc = getelementptr inbounds %AstNode, ptr %qb_in, i32 0, i32 9
  %qbc = load i64, ptr %p_qbc, align 8
  %qbf_z = icmp eq i32 %qbf, 0
  %qbc_1 = icmp sle i64 %qbc, 1
  %qb_simple = and i1 %qbf_z, %qbc_1
  br i1 %qb_simple, label %sf_chk_qdom2, label %sf_normal

sf_chk_qdom2:
  %p_qbd = getelementptr inbounds %AstNode, ptr %qb_in, i32 0, i32 5
  %qbd = load ptr, ptr %p_qbd, align 8
  %qbd_nn = icmp ne ptr %qbd, null
  br i1 %qbd_nn, label %sf_chk_qdom3, label %sf_normal

sf_chk_qdom3:
  %p_qbd_k = getelementptr inbounds %AstNode, ptr %qbd, i32 0, i32 0
  %qbd_k = load i32, ptr %p_qbd_k, align 4
  %p_qbd_s = getelementptr inbounds %AstNode, ptr %qbd, i32 0, i32 1
  %qbd_s = load i32, ptr %p_qbd_s, align 4
  %p_esym = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 1
  %esym = load i32, ptr %p_esym, align 4
  %qbd_is_id = icmp eq i32 %qbd_k, 4
  %qbd_is_e = icmp eq i32 %qbd_s, %esym
  %qbd_match = and i1 %qbd_is_id, %qbd_is_e
  br i1 %qbd_match, label %sf_chk_free, label %sf_normal

sf_chk_free:
  %p_qbody_in = getelementptr inbounds %AstNode, ptr %sfp, i32 0, i32 5
  %qbody_in = load ptr, ptr %p_qbody_in, align 8
  %uses_e = call i32 @ast_uses_sym(ptr %qbody_in, i32 %esym, i32 0)
  %no_e = icmp eq i32 %uses_e, 0
  br i1 %no_e, label %sf_do_subset_opt, label %sf_normal

sf_do_subset_opt:
  ; Build stack AST_BOUND: e \in S (S = sfb_dom->child0)
  %p_inner_S = getelementptr inbounds %AstNode, ptr %sfb_dom, i32 0, i32 5
  %inner_S = load ptr, ptr %p_inner_S, align 8
  %tmp_bnd = alloca %AstNode, align 8
  call ptr @rt_memcpy(ptr %tmp_bnd, ptr %qb_in, i64 64)
  %p_tb_dom = getelementptr inbounds %AstNode, ptr %tmp_bnd, i32 0, i32 5
  store ptr %inner_S, ptr %p_tb_dom, align 8
  %sf_opt_barr = alloca [1 x ptr], align 8
  store ptr %tmp_bnd, ptr %sf_opt_barr, align 8
  %sf_opt_vec = alloca %PtrVec, align 8
  call ptr @rt_memset(ptr %sf_opt_vec, i8 0, i64 24)
  %sf_opt_kbuf = alloca [4 x ptr], align 8
  %sf_opt_r = call i32 @eval_bounds_iter(ptr %arena, ptr %env, ptr %sf_opt_barr, i64 0, i64 1, i64 0, i32 6, ptr %qbody_in, ptr %sf_opt_vec, ptr %sf_opt_kbuf, i64 0)
  %sf_opt_err = icmp slt i32 %sf_opt_r, 0
  br i1 %sf_opt_err, label %ret_null, label %sf_opt_pow

sf_opt_pow:
  %sf_opt_items = load ptr, ptr %sf_opt_vec, align 8
  %p_sf_opt_len = getelementptr inbounds %PtrVec, ptr %sf_opt_vec, i32 0, i32 1
  %sf_opt_len = load i64, ptr %p_sf_opt_len, align 8
  %sf_filt = call ptr @val_make_set_presorted(ptr %arena, ptr %sf_opt_items, i64 %sf_opt_len)
  %sf_filt_null = icmp eq ptr %sf_filt, null
  br i1 %sf_filt_null, label %ret_null, label %sf_opt_ret

sf_opt_ret:
  %rv_sf_pow = call ptr @eval_set_powerset(ptr %arena, ptr %sf_filt)
  ret ptr %rv_sf_pow

sf_normal:
  %p_sf_dast = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 5
  %sf_dast = load ptr, ptr %p_sf_dast, align 8
  %sf_dn = icmp eq ptr %sf_dast, null
  br i1 %sf_dn, label %sf_unbounded, label %sf_eval_dom

sf_unbounded:
  %p_sf_bln = getelementptr inbounds %AstNode, ptr %sfb, i32 0, i32 2
  %sf_bln = load i32, ptr %p_sf_bln, align 4
  %sf_ue = call ptr @eval_err(ptr @.str_err_infset, i32 %sf_bln)
  ret ptr %sf_ue

sf_eval_dom:
  %sf_dv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %sf_dast)
  %sf_dv_n = icmp eq ptr %sf_dv, null
  br i1 %sf_dv_n, label %ret_null, label %sf_chk_card

sf_chk_card:
  %sf_dc = call i64 @val_set_card(ptr %sf_dv)
  %sf_dt = icmp eq i64 %sf_dc, -1
  br i1 %sf_dt, label %err_type, label %sf_chk_inf

sf_chk_inf:
  %sf_di = icmp eq i64 %sf_dc, -2
  br i1 %sf_di, label %sf_chk_fin_lazy, label %sf_finite

sf_chk_fin_lazy:
  %sf_dt10 = load i32, ptr %sf_dv, align 4
  %sf_is10 = icmp eq i32 %sf_dt10, 10
  br i1 %sf_is10, label %sf_chk_fin_flag, label %sf_ret_lazy

sf_chk_fin_flag:
  %sf_lso_p = getelementptr inbounds %Val, ptr %sf_dv, i32 0, i32 5
  %sf_lso = load ptr, ptr %sf_lso_p, align 8
  %sf_lfl_p = getelementptr inbounds %LazySetObj, ptr %sf_lso, i32 0, i32 1
  %sf_lfl = load i32, ptr %sf_lfl_p, align 4
  %sf_is_fl = icmp ne i32 %sf_lfl, 0
  br i1 %sf_is_fl, label %sf_finite, label %sf_ret_lazy

sf_ret_lazy:
  %sf_cap = call ptr @env_clone_arena(ptr %arena, ptr %env, i32 0)
  %sf_ln64 = zext i32 %line to i64
  %rv_sf_ls = call ptr @val_make_lazy_set(ptr %arena, i32 1, ptr %sf_dv, ptr %sfb, ptr %sfp, ptr %sf_cap, i64 %sf_ln64)
  ret ptr %rv_sf_ls

sf_finite:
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
  %rv_sf = call ptr @val_make_set_presorted(ptr %arena, ptr %sf_items, i64 %sflen)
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
  %sm_res_null = icmp eq ptr %rv_smap, null
  br i1 %sm_res_null, label %sm_cmp_err, label %sm_ret_ok

sm_cmp_err:
  %sm_ce = call i32 @val_take_cmp_err()
  %smc_e = call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret ptr %smc_e

sm_ret_ok:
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
  %tup_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %tup_env, ptr %env, i64 48)
  %p_tup_efl = getelementptr inbounds %Env, ptr %tup_env, i32 0, i32 6
  %tup_efl0 = load i32, ptr %p_tup_efl, align 4
  %tup_efl1 = or i32 %tup_efl0, 512
  store i32 %tup_efl1, ptr %p_tup_efl, align 4
  br label %t_loop

t_loop:
  %ti_i = phi i64 [ 0, %t_alloc ], [ %ti_ni, %t_ok ]
  %tdone = icmp sge i64 %ti_i, %tc
  br i1 %tdone, label %t_done, label %t_body

t_body:
  %ts = getelementptr inbounds ptr, ptr %ti, i64 %ti_i
  %tn = load ptr, ptr %ts, align 8
  %tv = call ptr @eval_expr(ptr %arena, ptr %tup_env, ptr %tn)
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
  %fa_rtag = load i32, ptr %fa_rec, align 4
  %fa_r_lf = icmp eq i32 %fa_rtag, 9
  br i1 %fa_r_lf, label %fa_apply_lf, label %fa_apply_rec
fa_apply_lf:
  %fa_fstr = call ptr @val_make_str(ptr %arena, i32 %fas)
  %fa_lf_res = call ptr @eval_lazy_func_apply(ptr %arena, ptr %fa_rec, ptr %fa_fstr, i32 %line, i32 0)
  ret ptr %fa_lf_res
fa_apply_rec:
  %fa_val = call ptr @val_record_get_sym(ptr %fa_rec, i32 %fas)
  %fa_miss = icmp eq ptr %fa_val, null
  br i1 %fa_miss, label %err_dom, label %ret_faval

ret_faval:
  ret ptr %fa_val

; --- Function Construction [x \in S, ... |-> body] ---
k_func_def:
  %p_fdi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fdi = load ptr, ptr %p_fdi, align 8
  %p_fdc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %fdc = load i64, ptr %p_fdc, align 8
  %fd_has_b = icmp sgt i64 %fdc, 0
  br i1 %fd_has_b, label %fd_eval_doms, label %fd_ret_empty_fn

fd_ret_empty_fn:
  %rv_efn = call ptr @val_make_func(ptr %arena, ptr null, i64 0)
  ret ptr %rv_efn

fd_eval_doms:
  %fd_dbytes = shl i64 %fdc, 3
  %fd_dvals = call ptr @arena_alloc(ptr %arena, i64 %fd_dbytes)
  br label %fd_dloop

fd_dloop:
  %fdi_d = phi i64 [ 0, %fd_eval_doms ], [ %fdi_dn, %fd_dnext ]
  %fd_has_e = phi i1 [ false, %fd_eval_doms ], [ %fd_has_e1, %fd_dnext ]
  %fd_has_inf = phi i1 [ false, %fd_eval_doms ], [ %fd_has_inf1, %fd_dnext ]
  %fd_ddone = icmp sge i64 %fdi_d, %fdc
  br i1 %fd_ddone, label %fd_doms_done, label %fd_dbody

fd_dbody:
  %fd_b_p = getelementptr inbounds ptr, ptr %fdi, i64 %fdi_d
  %fd_b = load ptr, ptr %fd_b_p, align 8
  %p_fd_da = getelementptr inbounds %AstNode, ptr %fd_b, i32 0, i32 5
  %fd_da = load ptr, ptr %p_fd_da, align 8
  %fd_da_n = icmp eq ptr %fd_da, null
  br i1 %fd_da_n, label %fd_d_unbounded, label %fd_d_eval

fd_d_unbounded:
  %p_fd_bln = getelementptr inbounds %AstNode, ptr %fd_b, i32 0, i32 2
  %fd_bln = load i32, ptr %p_fd_bln, align 4
  call ptr @eval_err(ptr @.str_err_infset, i32 %fd_bln)
  ret ptr null

fd_d_eval:
  %fd_dv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %fd_da)
  %fd_dv_n = icmp eq ptr %fd_dv, null
  br i1 %fd_dv_n, label %ret_null, label %fd_d_card

fd_d_card:
  %fd_ds = getelementptr inbounds ptr, ptr %fd_dvals, i64 %fdi_d
  store ptr %fd_dv, ptr %fd_ds, align 8
  %fd_dc = call i64 @val_set_card(ptr %fd_dv)
  %fd_dt = icmp eq i64 %fd_dc, -1
  br i1 %fd_dt, label %err_type, label %fd_dnext

fd_dnext:
  %fd_de = icmp eq i64 %fd_dc, 0
  %fd_di = icmp eq i64 %fd_dc, -2
  %fd_has_e1 = or i1 %fd_has_e, %fd_de
  %fd_has_inf1 = or i1 %fd_has_inf, %fd_di
  %fdi_dn = add i64 %fdi_d, 1
  br label %fd_dloop

fd_doms_done:
  br i1 %fd_has_e, label %fd_ret_empty_fn, label %fd_chk_lazy

fd_chk_lazy:
  %p_fd_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %fd_efl = load i32, ptr %p_fd_efl, align 4
  %fd_kl = and i32 %fd_efl, 512
  %fd_kl_b = icmp ne i32 %fd_kl, 0
  %fd_make_lazy = or i1 %fd_has_inf, %fd_kl_b
  br i1 %fd_make_lazy, label %fd_ret_lazy, label %fd_mat_eager

fd_ret_lazy:
  %fd_cap = call ptr @env_clone_arena(ptr %arena, ptr %env, i32 0)
  %fd_inf32 = zext i1 %fd_has_inf to i32
  %rv_lf = call ptr @val_make_lazy_func(ptr %arena, ptr %node, ptr %fd_cap, ptr %fd_dvals, i64 %fdc, i32 %fd_inf32, i32 %line)
  ret ptr %rv_lf

fd_mat_eager:
  %rv_mat = call ptr @eval_materialize_func_node(ptr %arena, ptr %env, ptr %node, i32 %line)
  ret ptr %rv_mat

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
  %r_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %r_env, ptr %env, i64 48)
  %p_r_efl = getelementptr inbounds %Env, ptr %r_env, i32 0, i32 6
  %r_efl0 = load i32, ptr %p_r_efl, align 4
  %r_efl1 = or i32 %r_efl0, 512
  store i32 %r_efl1, ptr %p_r_efl, align 4
  %r_is_1 = icmp eq i64 %fac, 1
  br i1 %r_is_1, label %fa_rec_1arg, label %fa_rec_narg

fa_rec_1arg:
  %r_a0 = load ptr, ptr %fai, align 8
  %r_k1 = call ptr @eval_expr(ptr %arena, ptr %r_env, ptr %r_a0)
  %rk1_err = icmp eq ptr %r_k1, null
  br i1 %rk1_err, label %ret_null, label %fa_rec_call

fa_rec_narg:
  %rn_bytes = shl i64 %fac, 3
  %rn_arr = call ptr @arena_alloc(ptr %arena, i64 %rn_bytes)
  br label %fa_rec_nloop

fa_rec_nloop:
  %rni = phi i64 [ 0, %fa_rec_narg ], [ %rnni, %fa_rec_nnext ]
  %rndone = icmp sge i64 %rni, %fac
  br i1 %rndone, label %fa_rec_nmk, label %fa_rec_nbody

fa_rec_nbody:
  %rn_ap = getelementptr inbounds ptr, ptr %fai, i64 %rni
  %rn_a = load ptr, ptr %rn_ap, align 8
  %rn_v = call ptr @eval_expr(ptr %arena, ptr %r_env, ptr %rn_a)
  %rn_err = icmp eq ptr %rn_v, null
  br i1 %rn_err, label %ret_null, label %fa_rec_nnext

fa_rec_nnext:
  %rn_dp = getelementptr inbounds ptr, ptr %rn_arr, i64 %rni
  store ptr %rn_v, ptr %rn_dp, align 8
  %rnni = add i64 %rni, 1
  br label %fa_rec_nloop

fa_rec_nmk:
  %r_kn = call ptr @val_make_seq(ptr %arena, ptr %rn_arr, i64 %fac)
  br label %fa_rec_call

fa_rec_call:
  %r_key = phi ptr [ %r_k1, %fa_rec_1arg ], [ %r_kn, %fa_rec_nmk ]
  %rv_recfn = call ptr @eval_apply_rec_func(ptr %arena, ptr %env, ptr %rec_op_p, ptr %rec_rfb_p, ptr %r_key, i32 %line)
  ret ptr %rv_recfn

fa_eval_normal:
  %fn_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %fn_env, ptr %env, i64 48)
  %p_fn_efl = getelementptr inbounds %Env, ptr %fn_env, i32 0, i32 6
  %fn_efl0 = load i32, ptr %p_fn_efl, align 4
  %fn_efl1 = or i32 %fn_efl0, 512
  store i32 %fn_efl1, ptr %p_fn_efl, align 4
  %fn_v = call ptr @eval_expr(ptr %arena, ptr %fn_env, ptr %faf)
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
  %fn_tag = load i32, ptr %fn_v, align 4
  %fn_is_lf = icmp eq i32 %fn_tag, 9
  br i1 %fn_is_lf, label %fa_apply_lazy, label %fa_apply_val
fa_apply_lazy:
  %p_fa_efl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %fa_efl = load i32, ptr %p_fa_efl, align 4
  %fa_kl = and i32 %fa_efl, 512
  %fapp_lf_res = call ptr @eval_lazy_func_apply(ptr %arena, ptr %fn_v, ptr %fa_k, i32 %line, i32 %fa_kl)
  ret ptr %fapp_lf_res
fa_apply_val:
  %fa_res = call ptr @val_func_apply(ptr %fn_v, ptr %fa_k)
  %far_null = icmp eq ptr %fa_res, null
  br i1 %far_null, label %err_dom, label %ret_fares

err_dom:
  %fa_ce = call i32 @val_take_cmp_err()
  %fa_is_ce = icmp ne i32 %fa_ce, 0
  %fa_msg = select i1 %fa_is_ce, ptr @.str_err_cmp, ptr @.str_err_domain
  %edom = call ptr @eval_err(ptr %fa_msg, i32 %line)
  ret ptr %edom

ret_fares:
  ret ptr %fa_res

; --- EXCEPT [f EXCEPT ![p1] = v1, ...] ---
k_except:
  %p_exf = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %exf = load ptr, ptr %p_exf, align 8
  %ex_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %ex_env, ptr %env, i64 48)
  %p_ex_efl = getelementptr inbounds %Env, ptr %ex_env, i32 0, i32 6
  %ex_efl0 = load i32, ptr %p_ex_efl, align 4
  %ex_efl1 = and i32 %ex_efl0, -513
  store i32 %ex_efl1, ptr %p_ex_efl, align 4
  %ex_base0 = call ptr @eval_expr(ptr %arena, ptr %ex_env, ptr %exf)
  %exb_err = icmp eq ptr %ex_base0, null
  br i1 %exb_err, label %ret_null, label %ex_chk_lf

ex_chk_lf:
  %exb_tag = load i32, ptr %ex_base0, align 4
  %exb_is_lf = icmp eq i32 %exb_tag, 9
  br i1 %exb_is_lf, label %ex_force_lf, label %ex_loop_init

ex_force_lf:
  %ex_base_f = call ptr @eval_force_val(ptr %arena, ptr %ex_base0, i32 %line)
  %exbf_err = icmp eq ptr %ex_base_f, null
  br i1 %exbf_err, label %ret_null, label %ex_loop_init

ex_loop_init:
  %ex_base = phi ptr [ %ex_base0, %ex_chk_lf ], [ %ex_base_f, %ex_force_lf ]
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
  ; Fast-path: load-time resolved operator or builtin (when no INSTANCE WITH subst active)
  %p_cefl = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %cefl = load i32, ptr %p_cefl, align 4
  %c_has_sub = and i32 %cefl, 32
  %c_no_sub = icmp eq i32 %c_has_sub, 0
  br i1 %c_no_sub, label %call_fast_chk, label %call_slow

call_fast_chk:
  %p_cfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %cfl = load i32, ptr %p_cfl, align 4
  %cf_op = and i32 %cfl, 512
  %is_cf_op = icmp ne i32 %cf_op, 0
  br i1 %is_cf_op, label %call_fast_op, label %call_fast_chk_bi

call_fast_op:
  %p_cf2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %cf_target = load ptr, ptr %p_cf2, align 8
  br label %call_found_op

call_fast_chk_bi:
  %cf_bi = and i32 %cfl, 1024
  %is_cf_bi = icmp ne i32 %cf_bi, 0
  br i1 %is_cf_bi, label %call_fast_bi, label %call_slow

call_fast_bi:
  %p_cf_bid = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %cf_bid64 = load i64, ptr %p_cf_bid, align 8
  %cf_bid = trunc i64 %cf_bid64 to i32
  %cf_hand = alloca i32, align 4
  %cf_res = call ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %csym, ptr %cargs, i64 %cargc, i32 %line, ptr %cf_hand, i32 %cf_bid)
  ret ptr %cf_res

call_slow:
  ; 1. Check local operator binding (LET or higher-order param)
  %clk_p = alloca i32, align 4
  %cloc = call ptr @env_lookup_local(ptr %env, i32 %csym, ptr %clk_p)
  %clk = load i32, ptr %clk_p, align 4
  %cl_is_closure = icmp eq i32 %clk, 64
  br i1 %cl_is_closure, label %call_closure, label %call_chk_local_op

call_chk_local_op:
  %cl_is_op = icmp eq i32 %clk, 2
  br i1 %cl_is_op, label %call_found_op, label %call_chk_mod

call_closure:
  %closure_op = load ptr, ptr %cloc, align 8
  %closure_ep = getelementptr inbounds %OperatorClosure, ptr %cloc, i32 0, i32 1
  %closure_outer = load ptr, ptr %closure_ep, align 8
  %closure_body_env = alloca %Env, align 8
  call void @env_push(ptr %closure_body_env, ptr %closure_outer, i32 0, ptr null, i32 32)
  br label %call_found_op

call_chk_mod:
  %covr_op = call ptr @eval_lookup_op_ovr(i32 %csym)
  %has_covr_op = icmp ne ptr %covr_op, null
  br i1 %has_covr_op, label %call_found_op, label %call_chk_mod2

call_chk_mod2:
  %ccmod = load ptr, ptr %env, align 8
  %cmop = call ptr @module_find_op(ptr %ccmod, i32 %csym)
  %has_cmop = icmp ne ptr %cmop, null
  br i1 %has_cmop, label %call_found_op, label %call_chk_rmod

call_chk_rmod:
  %ccrmod = call ptr @env_root_module(ptr %env)
  %cc_diff = icmp ne ptr %ccmod, %ccrmod
  br i1 %cc_diff, label %call_chk_rmod2, label %call_chk_builtin

call_chk_rmod2:
  %crmop = call ptr @module_find_op(ptr %ccrmod, i32 %csym)
  %has_crmop = icmp ne ptr %crmop, null
  br i1 %has_crmop, label %call_found_op, label %call_chk_builtin

call_found_op:
  %target_op = phi ptr [ %cf_target, %call_fast_op ], [ %cloc, %call_chk_local_op ], [ %covr_op, %call_chk_mod ], [ %cmop, %call_chk_mod2 ], [ %crmop, %call_chk_rmod2 ], [ %closure_op, %call_closure ]
  %target_env = phi ptr [ %env, %call_fast_op ], [ %env, %call_chk_local_op ], [ %env, %call_chk_mod ], [ %env, %call_chk_mod2 ], [ %env, %call_chk_rmod2 ], [ %closure_body_env, %call_closure ]
  %p_opsyms = getelementptr inbounds %AstNode, ptr %target_op, i32 0, i32 8
  %opsyms = load ptr, ptr %p_opsyms, align 8
  %p_opnp = getelementptr inbounds %AstNode, ptr %target_op, i32 0, i32 9
  %opnp = load i64, ptr %p_opnp, align 8
  %p_opbody = getelementptr inbounds %AstNode, ptr %target_op, i32 0, i32 5
  %opbody = load ptr, ptr %p_opbody, align 8
  %rv_op = call ptr @eval_call_op_bind(ptr %arena, ptr %env, ptr %target_env, ptr %opsyms, i64 %opnp, i64 0, ptr %cargs, i64 %cargc, ptr %opbody)
  ret ptr %rv_op

call_chk_builtin:
  %bi_hand = alloca i32, align 4
  %bi_res = call ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %csym, ptr %cargs, i64 %cargc, i32 %line, ptr %bi_hand, i32 0)
  %was_bi = load i32, ptr %bi_hand, align 4
  %is_bi = icmp ne i32 %was_bi, 0
  br i1 %is_bi, label %ret_bi, label %call_chk_uinst

ret_bi:
  ret ptr %bi_res

call_chk_uinst:
  ; Search unnamed INSTANCEs in ccmod first, then crmod if different
  %crmod = call ptr @env_root_module(ptr %env)
  br label %cu_mod_pass

cu_mod_pass:
  %cu_pass = phi i32 [ 0, %call_chk_uinst ], [ 1, %cu_try_rmod ]
  %cu_smod = phi ptr [ %ccmod, %call_chk_uinst ], [ %crmod, %cu_try_rmod ]
  %p_cinsts = getelementptr inbounds %Module, ptr %cu_smod, i32 0, i32 10
  %cinsts = load ptr, ptr %p_cinsts, align 8
  %p_cni = getelementptr inbounds %Module, ptr %cu_smod, i32 0, i32 11
  %cu_ni = load i64, ptr %p_cni, align 8
  br label %cu_loop

cu_loop:
  %cui = phi i64 [ 0, %cu_mod_pass ], [ %cuni, %cu_next ]
  %cudone = icmp sge i64 %cui, %cu_ni
  br i1 %cudone, label %cu_pass_done, label %cu_body

cu_pass_done:
  %cu_is_p0 = icmp eq i32 %cu_pass, 0
  %cu_diff = icmp ne ptr %ccmod, %crmod
  %cu_do_p1 = and i1 %cu_is_p0, %cu_diff
  br i1 %cu_do_p1, label %cu_try_rmod, label %err_op

cu_try_rmod:
  br label %cu_mod_pass

cu_body:
  %cuslot = getelementptr inbounds ptr, ptr %cinsts, i64 %cui
  %cuinst = load ptr, ptr %cuslot, align 8
  %p_cua = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 4
  %cua = load i64, ptr %p_cua, align 8
  %cu_is_un = icmp eq i64 %cua, 0
  br i1 %cu_is_un, label %cu_chk_subst, label %cu_next

cu_chk_subst:
  %p_cusub0 = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 8
  %cusub0 = load ptr, ptr %p_cusub0, align 8
  %p_cusc0 = getelementptr inbounds %AstNode, ptr %cuinst, i32 0, i32 9
  %cusc0 = load i64, ptr %p_cusc0, align 8
  br label %cu_sloop

cu_sloop:
  %cusi = phi i64 [ 0, %cu_chk_subst ], [ %cusni, %cu_snext ]
  %cusdone = icmp sge i64 %cusi, %cusc0
  br i1 %cusdone, label %cu_mod, label %cu_sbody

cu_sbody:
  %cusslot = getelementptr inbounds ptr, ptr %cusub0, i64 %cusi
  %cusnode = load ptr, ptr %cusslot, align 8
  %p_cusls = getelementptr inbounds %AstNode, ptr %cusnode, i32 0, i32 1
  %cusls = load i32, ptr %p_cusls, align 4
  %cusmatch = icmp eq i32 %cusls, %csym
  br i1 %cusmatch, label %cu_sfound, label %cu_snext

cu_sfound:
  %p_cusrhs = getelementptr inbounds %AstNode, ptr %cusnode, i32 0, i32 5
  %cusrhs = load ptr, ptr %p_cusrhs, align 8
  %cusrk = load i32, ptr %cusrhs, align 4
  %cus_is_def = icmp eq i32 %cusrk, 42
  br i1 %cus_is_def, label %cu_srun_def, label %cu_schk_id

cu_srun_def:
  %cus_env = alloca %Env, align 8
  call void @env_push(ptr %cus_env, ptr %env, i32 0, ptr null, i32 0)
  store ptr %crmod, ptr %cus_env, align 8
  %p_cusps = getelementptr inbounds %AstNode, ptr %cusrhs, i32 0, i32 8
  %cusps = load ptr, ptr %p_cusps, align 8
  %p_cusnp = getelementptr inbounds %AstNode, ptr %cusrhs, i32 0, i32 9
  %cusnp = load i64, ptr %p_cusnp, align 8
  %p_cusbd = getelementptr inbounds %AstNode, ptr %cusrhs, i32 0, i32 5
  %cusbd = load ptr, ptr %p_cusbd, align 8
  %rv_cus = call ptr @eval_call_op_bind(ptr %arena, ptr %env, ptr %cus_env, ptr %cusps, i64 %cusnp, i64 0, ptr %cargs, i64 %cargc, ptr %cusbd)
  ret ptr %rv_cus

cu_schk_id:
  %cus_is_id = icmp eq i32 %cusrk, 4
  br i1 %cus_is_id, label %cu_sfind_id, label %cu_snext

cu_sfind_id:
  %p_cusis = getelementptr inbounds %AstNode, ptr %cusrhs, i32 0, i32 1
  %cusis = load i32, ptr %p_cusis, align 4
  %cusop = call ptr @module_find_op(ptr %crmod, i32 %cusis)
  %cusop_ok = icmp ne ptr %cusop, null
  br i1 %cusop_ok, label %cu_srun_id, label %cu_snext

cu_srun_id:
  %cusi_env = alloca %Env, align 8
  call void @env_push(ptr %cusi_env, ptr %env, i32 0, ptr null, i32 0)
  store ptr %crmod, ptr %cusi_env, align 8
  %p_cusips = getelementptr inbounds %AstNode, ptr %cusop, i32 0, i32 8
  %cusips = load ptr, ptr %p_cusips, align 8
  %p_cusinp = getelementptr inbounds %AstNode, ptr %cusop, i32 0, i32 9
  %cusinp = load i64, ptr %p_cusinp, align 8
  %p_cusibd = getelementptr inbounds %AstNode, ptr %cusop, i32 0, i32 5
  %cusibd = load ptr, ptr %p_cusibd, align 8
  %rv_cusi = call ptr @eval_call_op_bind(ptr %arena, ptr %env, ptr %cusi_env, ptr %cusips, i64 %cusinp, i64 0, ptr %cargs, i64 %cargc, ptr %cusibd)
  ret ptr %rv_cusi

cu_snext:
  %cusni = add i64 %cusi, 1
  br label %cu_sloop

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
  %p_mrfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %mrfl = load i32, ptr %p_mrfl, align 4
  %p_mrop64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mrop64 = load i64, ptr %p_mrop64, align 8
  %mrop = trunc i64 %mrop64 to i32
  %p_mrargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %mrargs = load ptr, ptr %p_mrargs, align 8
  %p_mrargc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %mrargc = load i64, ptr %p_mrargc, align 8
  ; Check for subexpression reference Op!k (flags & 1) or Op!: (flags & 2)
  %mr_sub_bits = and i32 %mrfl, 3
  %mr_is_sub = icmp ne i32 %mr_sub_bits, 0
  br i1 %mr_is_sub, label %mr_subexpr, label %mr_chk_std

mr_subexpr:
  %mrs_mod = load ptr, ptr %env, align 8
  %mrs_op0 = call ptr @module_find_op(ptr %mrs_mod, i32 %mrs)
  %mrs_h0 = icmp ne ptr %mrs_op0, null
  br i1 %mrs_h0, label %mr_sub_go, label %mr_sub_rmod

mr_sub_rmod:
  %mrs_rmod = call ptr @env_root_module(ptr %env)
  %mrs_op1 = call ptr @module_find_op(ptr %mrs_rmod, i32 %mrs)
  %mrs_h1 = icmp ne ptr %mrs_op1, null
  br i1 %mrs_h1, label %mr_sub_go, label %err_op

mr_sub_go:
  %mrs_op = phi ptr [ %mrs_op0, %mr_subexpr ], [ %mrs_op1, %mr_sub_rmod ]
  %p_mrsb = getelementptr inbounds %AstNode, ptr %mrs_op, i32 0, i32 5
  %mrs_body = load ptr, ptr %p_mrsb, align 8
  %mr_is_colon = and i32 %mrfl, 2
  %mr_colon = icmp ne i32 %mr_is_colon, 0
  br i1 %mr_colon, label %mr_sub_eval_body, label %mr_sub_nth

mr_sub_eval_body:
  %rv_mrsc = call ptr @eval_expr(ptr %arena, ptr %env, ptr %mrs_body)
  ret ptr %rv_mrsc

mr_sub_nth:
  %mrs_nth = call ptr @eval_subexpr_nth(ptr %mrs_body, i64 %mrop64)
  %mrs_ok = icmp ne ptr %mrs_nth, null
  br i1 %mrs_ok, label %mr_sub_eval_nth, label %err_op

mr_sub_eval_nth:
  %rv_mrsn = call ptr @eval_expr(ptr %arena, ptr %env, ptr %mrs_nth)
  ret ptr %rv_mrsn

mr_chk_std:
  ; Check for multi-level chained INSTANCE ref: child0 is AST_MODULE_REF (41), e.g. A!B!C!Op
  %p_mrc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %mrc0 = load ptr, ptr %p_mrc0, align 8
  %has_mrc0 = icmp ne ptr %mrc0, null
  br i1 %has_mrc0, label %mr_chk_chain, label %mr_chk_std2

mr_chk_chain:
  %mrc0k = load i32, ptr %mrc0, align 4
  %is_chain = icmp eq i32 %mrc0k, 41
  br i1 %is_chain, label %mr_do_chain, label %mr_chk_std2

mr_do_chain:
  ; Collect chain links in reverse from child0 up to outermost AST_IDENT/AST_MODULE_REF
  %mrc_rev = alloca [16 x i32], align 4
  %mrc_fwd = alloca [16 x i32], align 4
  br label %mrc_collect
mrc_collect:
  %mrc_cur = phi ptr [ %mrc0, %mr_do_chain ], [ %mrc_nxt, %mrc_step_mr ]
  %mrc_cnt = phi i64 [ 0, %mr_do_chain ], [ %mrc_cnt1, %mrc_step_mr ]
  %mrc_fits = icmp slt i64 %mrc_cnt, 15
  br i1 %mrc_fits, label %mrc_chk, label %mrc_rev_start
mrc_chk:
  %mrck_k = load i32, ptr %mrc_cur, align 4
  %mrck_is_mr = icmp eq i32 %mrck_k, 41
  br i1 %mrck_is_mr, label %mrc_step_mr, label %mrc_leaf_id
mrc_step_mr:
  %p_mrc_op = getelementptr inbounds %AstNode, ptr %mrc_cur, i32 0, i32 4
  %mrc_op64 = load i64, ptr %p_mrc_op, align 8
  %mrc_op32 = trunc i64 %mrc_op64 to i32
  %mrc_rp = getelementptr inbounds [16 x i32], ptr %mrc_rev, i64 0, i64 %mrc_cnt
  store i32 %mrc_op32, ptr %mrc_rp, align 4
  %mrc_cnt1 = add i64 %mrc_cnt, 1
  %p_mrc_c0 = getelementptr inbounds %AstNode, ptr %mrc_cur, i32 0, i32 5
  %mrc_nxt = load ptr, ptr %p_mrc_c0, align 8
  %mrc_has_n = icmp ne ptr %mrc_nxt, null
  br i1 %mrc_has_n, label %mrc_collect, label %mrc_push_mrs
mrc_push_mrs:
  %p_mrc_ms = getelementptr inbounds %AstNode, ptr %mrc_cur, i32 0, i32 1
  %mrc_ms = load i32, ptr %p_mrc_ms, align 4
  %mrc_rp2 = getelementptr inbounds [16 x i32], ptr %mrc_rev, i64 0, i64 %mrc_cnt1
  store i32 %mrc_ms, ptr %mrc_rp2, align 4
  %mrc_cnt2 = add i64 %mrc_cnt1, 1
  br label %mrc_rev_start
mrc_leaf_id:
  %p_mrc_ls = getelementptr inbounds %AstNode, ptr %mrc_cur, i32 0, i32 1
  %mrc_ls = load i32, ptr %p_mrc_ls, align 4
  %mrc_rp3 = getelementptr inbounds [16 x i32], ptr %mrc_rev, i64 0, i64 %mrc_cnt
  store i32 %mrc_ls, ptr %mrc_rp3, align 4
  %mrc_cnt3 = add i64 %mrc_cnt, 1
  br label %mrc_rev_start
mrc_rev_start:
  %mrc_tot = phi i64 [ %mrc_cnt, %mrc_collect ], [ %mrc_cnt2, %mrc_push_mrs ], [ %mrc_cnt3, %mrc_leaf_id ]
  br label %mrc_rev_loop
mrc_rev_loop:
  %mrc_ri = phi i64 [ 0, %mrc_rev_start ], [ %mrc_rni, %mrc_rev_body ]
  %mrc_rd = icmp sge i64 %mrc_ri, %mrc_tot
  br i1 %mrc_rd, label %mrc_run, label %mrc_rev_body
mrc_rev_body:
  %mrc_src_i = sub i64 %mrc_tot, 1
  %mrc_src_i2 = sub i64 %mrc_src_i, %mrc_ri
  %mrc_sp = getelementptr inbounds [16 x i32], ptr %mrc_rev, i64 0, i64 %mrc_src_i2
  %mrc_sv = load i32, ptr %mrc_sp, align 4
  %mrc_dp = getelementptr inbounds [16 x i32], ptr %mrc_fwd, i64 0, i64 %mrc_ri
  store i32 %mrc_sv, ptr %mrc_dp, align 4
  %mrc_rni = add i64 %mrc_ri, 1
  br label %mrc_rev_loop
mrc_run:
  %rv_mrc = call ptr @eval_mod_ref_chain_step(ptr %arena, ptr %env, ptr %mrc_fwd, i64 0, i64 %mrc_tot, i32 %mrop, ptr %mrargs, i64 %mrargc, i32 %line)
  ret ptr %rv_mrc

mr_chk_std2:
  ; Check if standard module (e.g. FiniteSets!Cardinality)
  %is_std = call i32 @is_std_module(i32 %mrs)
  %std_b = icmp ne i32 %is_std, 0
  br i1 %std_b, label %mr_std, label %mr_find_inst

mr_std:
  %mr_hand = alloca i32, align 4
  %mr_res = call ptr @eval_builtin_call(ptr %arena, ptr %env, i32 %mrop, ptr %mrargs, i64 %mrargc, i32 %line, ptr %mr_hand, i32 0)
  ret ptr %mr_res

mr_find_inst:
  %mrmod = load ptr, ptr %env, align 8
  %mrroot = call ptr @env_root_module(ptr %env)
  ; Check local LET INSTANCE bindings first
  %mr_lkp = alloca i32, align 4
  %mr_loc = call ptr @env_lookup_local(ptr %env, i32 %mrs, ptr %mr_lkp)
  %mr_lk = load i32, ptr %mr_lkp, align 4
  %mr_is_li = icmp eq i32 %mr_lk, 2
  br i1 %mr_is_li, label %mr_chk_li_kind, label %mr_find_inst_mod

mr_chk_li_kind:
  %mr_lik = load i32, ptr %mr_loc, align 4
  %mr_li_inst = icmp eq i32 %mr_lik, 43
  br i1 %mr_li_inst, label %mr_use_inst, label %mr_find_inst_mod

mr_find_inst_mod:
  %inst_n0 = call ptr @mod_find_instance(ptr %mrmod, i32 %mrs)
  %has_inst0 = icmp ne ptr %inst_n0, null
  br i1 %has_inst0, label %mr_use_inst, label %mr_find_inst_root

mr_find_inst_root:
  %inst_nr = call ptr @mod_find_instance(ptr %mrroot, i32 %mrs)
  %has_instr = icmp ne ptr %inst_nr, null
  br i1 %has_instr, label %mr_use_inst, label %mr_direct_submod

mr_use_inst:
  %inst_n = phi ptr [ %mr_loc, %mr_chk_li_kind ], [ %inst_n0, %mr_find_inst_mod ], [ %inst_nr, %mr_find_inst_root ]
  %p_im = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 1
  %im_sym = load i32, ptr %p_im, align 4
  %tmod = call ptr @mod_find_submod(ptr %mrroot, i32 %im_sym)
  %tm_ok = icmp ne ptr %tmod, null
  br i1 %tm_ok, label %mr_inst_op, label %err_inst

mr_inst_op:
  %mr_is0 = icmp eq i64 %mrargc, 0
  br i1 %mr_is0, label %mr_chk_cfg_ovr, label %mr_find_op

mr_chk_cfg_ovr:
  %mr_ovr = call ptr @eval_lookup_cfg_ovr(i32 %mrop)
  %mr_has_ovr = icmp ne ptr %mr_ovr, null
  br i1 %mr_has_ovr, label %mr_ret_ovr, label %mr_find_op

mr_ret_ovr:
  ret ptr %mr_ovr

mr_find_op:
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
  br i1 %dm_ok, label %mr_dir_op, label %mr_chk_label_op

mr_chk_label_op:
  ; Subexpression label reference (e.g. Inv!P0 where Inv is an operator and P0 is a label)
  %mlop0 = call ptr @module_find_op(ptr %mrmod, i32 %mrs)
  %mlh0 = icmp ne ptr %mlop0, null
  br i1 %mlh0, label %mr_eval_label_op, label %mr_chk_label_rop

mr_chk_label_rop:
  %mlop1 = call ptr @module_find_op(ptr %mrroot, i32 %mrs)
  %mlh1 = icmp ne ptr %mlop1, null
  br i1 %mlh1, label %mr_eval_label_op, label %err_inst

mr_eval_label_op:
  %mlop = phi ptr [ %mlop0, %mr_chk_label_op ], [ %mlop1, %mr_chk_label_rop ]
  %p_mlob = getelementptr inbounds %AstNode, ptr %mlop, i32 0, i32 5
  %mlob = load ptr, ptr %p_mlob, align 8
  %rv_mlop = call ptr @eval_expr(ptr %arena, ptr %env, ptr %mlob)
  ret ptr %rv_mlop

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

; --- Stutter/Angle Action Expression: [A]_v (op=0) and <<A>>_v (op=1) ---
k_stutter:
  ; [A]_v == A \/ (v' = v), <<A>>_v == A /\ (v' /= v)
  ; For <<A>>_v, evaluate v and v' before A (irontla-043 / mch#511)
  %p_stop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %stop = load i32, ptr %p_stop, align 4
  %is_ang = icmp ne i32 %stop, 0
  %p_st_a = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %st_a = load ptr, ptr %p_st_a, align 8
  %p_st_v = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %st_v = load ptr, ptr %p_st_v, align 8
  br i1 %is_ang, label %ks_ang_v_first, label %ks_box_a_first

ks_ang_v_first:
  %sv_cur_a = call ptr @eval_expr(ptr %arena, ptr %env, ptr %st_v)
  %svca_err = icmp eq ptr %sv_cur_a, null
  br i1 %svca_err, label %ret_null, label %ks_ang_prime

ks_ang_prime:
  %ks_env_a = alloca %Env, align 8
  call void @env_push(ptr %ks_env_a, ptr %env, i32 0, ptr null, i32 1)
  %sv_nxt_a = call ptr @eval_expr(ptr %arena, ptr %ks_env_a, ptr %st_v)
  %svna_err = icmp eq ptr %sv_nxt_a, null
  br i1 %svna_err, label %ret_null, label %ks_ang_cmp

ks_ang_cmp:
  %sv_eq_a = call i32 @eval_val_eq_force(ptr %arena, ptr %sv_cur_a, ptr %sv_nxt_a, i32 %line)
  %sv_err_a = icmp slt i32 %sv_eq_a, 0
  br i1 %sv_err_a, label %ret_null, label %ks_ang_cmp_ok

ks_ang_cmp_ok:
  %is_same_a = icmp ne i32 %sv_eq_a, 0
  br i1 %is_same_a, label %ret_false_val, label %ks_ang_eval_a

ks_ang_eval_a:
  %rv_sta_a = call ptr @eval_expr(ptr %arena, ptr %env, ptr %st_a)
  %staa_err = icmp eq ptr %rv_sta_a, null
  br i1 %staa_err, label %ret_null, label %ks_ang_ret_a

ks_ang_ret_a:
  %p_staa_b = getelementptr inbounds %Val, ptr %rv_sta_a, i32 0, i32 3
  %staa_b = load i64, ptr %p_staa_b, align 8
  %staa_t = icmp ne i64 %staa_b, 0
  br i1 %staa_t, label %ret_true_val, label %ret_false_val

ks_box_a_first:
  %rv_sta = call ptr @eval_expr(ptr %arena, ptr %env, ptr %st_a)
  %sta_err = icmp eq ptr %rv_sta, null
  br i1 %sta_err, label %ret_null, label %ks_chk_a

ks_chk_a:
  %p_sta_b = getelementptr inbounds %Val, ptr %rv_sta, i32 0, i32 3
  %sta_b = load i64, ptr %p_sta_b, align 8
  %sta_t = icmp ne i64 %sta_b, 0
  br i1 %is_ang, label %ks_ang_a, label %ks_box_a

ks_box_a:
  br i1 %sta_t, label %ret_true_val, label %ks_eval_v

ks_ang_a:
  br i1 %sta_t, label %ks_eval_v, label %ret_false_val

ks_eval_v:
  %sv_cur = call ptr @eval_expr(ptr %arena, ptr %env, ptr %st_v)
  %svc_err = icmp eq ptr %sv_cur, null
  br i1 %svc_err, label %ret_null, label %ks_prime

ks_prime:
  %ks_env = alloca %Env, align 8
  call void @env_push(ptr %ks_env, ptr %env, i32 0, ptr null, i32 1)
  %sv_nxt = call ptr @eval_expr(ptr %arena, ptr %ks_env, ptr %st_v)
  %svn_err = icmp eq ptr %sv_nxt, null
  br i1 %svn_err, label %ret_null, label %ks_cmp

ks_cmp:
  %sv_eq = call i32 @eval_val_eq_force(ptr %arena, ptr %sv_cur, ptr %sv_nxt, i32 %line)
  %sv_err = icmp slt i32 %sv_eq, 0
  br i1 %sv_err, label %ret_null, label %ks_cmp_ok

ks_cmp_ok:
  %is_same = icmp ne i32 %sv_eq, 0
  br i1 %is_same, label %ks_stutter_step, label %ks_diff_step

ks_stutter_step:
  ; [A]_v is TRUE on stuttering step; <<A>>_v is FALSE on stuttering step
  br i1 %is_ang, label %ret_false_val, label %ret_true_val

ks_diff_step:
  ; A was TRUE for <<A>>_v and FALSE for [A]_v
  br i1 %is_ang, label %ret_true_val, label %ret_false_val

ret_true_val:
  %rtv = call ptr @val_make_bool(ptr %arena, i64 1)
  ret ptr %rtv

ret_false_val:
  %rfv_b = call ptr @val_make_bool(ptr %arena, i64 0)
  ret ptr %rfv_b

err_type:
  %et_e = call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret ptr %et_e

err_int_ovf:
  %eo_e = call ptr @eval_err(ptr @.str_err_int_ovf, i32 %line)
  ret ptr %eo_e

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Nondeterministic Action & Initial State Evaluation Engine
; -----------------------------------------------------------------------------

; Returns state variable slot index (0..num_vars-1) if `lhs` is an assignable
; target variable in the current mode (`is_init` or primed), else -1.
; Check that %v is an enumerable finite set (returns 0 if ok, -1 after calling @eval_err)
define internal i32 @eval_check_enumerable_set(ptr %v, i32 %line) {
entry:
  %tag = load i32, ptr %v, align 4
  %is_set = icmp eq i32 %tag, 4
  br i1 %is_set, label %ok, label %chk_iv

chk_iv:
  %is_iv = icmp eq i32 %tag, 8
  br i1 %is_iv, label %chk_iv_inf, label %chk_ls

chk_iv_inf:
  %p_fl = getelementptr inbounds %Val, ptr %v, i32 0, i32 1
  %fl = load i32, ptr %p_fl, align 4
  %inf = and i32 %fl, 8
  %is_inf = icmp ne i32 %inf, 0
  br i1 %is_inf, label %err_inf, label %ok

chk_ls:
  %is_ls = icmp eq i32 %tag, 10
  br i1 %is_ls, label %err_inf, label %err_type

err_inf:
  call ptr @eval_err(ptr @.str_err_infset, i32 %line)
  ret i32 -1

err_type:
  call ptr @eval_err(ptr @.str_err_type, i32 %line)
  ret i32 -1

ok:
  ret i32 0
}

; Find top-level conjunct `sym = E` or `E = sym` where E has no `sym` and no primes
define internal ptr @eval_find_sym_eq_target(ptr %node, i32 %sym) {
entry:
  %isn = icmp eq ptr %node, null
  br i1 %isn, label %ret_null, label %chk

chk:
  %k = load i32, ptr %node, align 4
  %is_andl = icmp eq i32 %k, 12
  br i1 %is_andl, label %do_andl, label %chk_bin

do_andl:
  %p_it = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %it = load ptr, ptr %p_it, align 8
  %cnt = load i64, ptr %p_cnt, align 8
  br label %al_loop

al_loop:
  %i = phi i64 [ 0, %do_andl ], [ %ni, %al_next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_null, label %al_body

al_body:
  %sp = getelementptr inbounds ptr, ptr %it, i64 %i
  %sub = load ptr, ptr %sp, align 8
  %r = call ptr @eval_find_sym_eq_target(ptr %sub, i32 %sym)
  %hit = icmp ne ptr %r, null
  br i1 %hit, label %ret_r, label %al_next

ret_r:
  ret ptr %r

al_next:
  %ni = add i64 %i, 1
  br label %al_loop

chk_bin:
  %is_bin = icmp eq i32 %k, 11
  br i1 %is_bin, label %bin_sw, label %ret_null

bin_sw:
  %p_op = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %op = load i32, ptr %p_op, align 4
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c0 = load ptr, ptr %p_c0, align 8
  %c1 = load ptr, ptr %p_c1, align 8
  %is_and = icmp eq i32 %op, 1
  br i1 %is_and, label %do_band, label %chk_eq

do_band:
  %r0 = call ptr @eval_find_sym_eq_target(ptr %c0, i32 %sym)
  %h0 = icmp ne ptr %r0, null
  br i1 %h0, label %ret_r0, label %do_band1

ret_r0:
  ret ptr %r0

do_band1:
  %r1 = call ptr @eval_find_sym_eq_target(ptr %c1, i32 %sym)
  ret ptr %r1

chk_eq:
  %is_eq = icmp eq i32 %op, 5
  br i1 %is_eq, label %chk_lhs, label %ret_null

chk_lhs:
  %k0 = load i32, ptr %c0, align 4
  %is_id0 = icmp eq i32 %k0, 4
  br i1 %is_id0, label %chk_id0, label %chk_rhs

chk_id0:
  %p_s0 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %s0 = load i32, ptr %p_s0, align 4
  %m0 = icmp eq i32 %s0, %sym
  br i1 %m0, label %chk_rhs_clean, label %chk_rhs

chk_rhs_clean:
  %u1 = call i32 @ast_uses_sym(ptr %c1, i32 %sym, i32 0)
  %p1 = call i32 @ast_has_prime_or_action(ptr %c1)
  %bad1 = or i32 %u1, %p1
  %ok1 = icmp eq i32 %bad1, 0
  br i1 %ok1, label %ret_c1, label %ret_null

ret_c1:
  ret ptr %c1

chk_rhs:
  %k1 = load i32, ptr %c1, align 4
  %is_id1 = icmp eq i32 %k1, 4
  br i1 %is_id1, label %chk_id1, label %ret_null

chk_id1:
  %p_s1 = getelementptr inbounds %AstNode, ptr %c1, i32 0, i32 1
  %s1 = load i32, ptr %p_s1, align 4
  %m1 = icmp eq i32 %s1, %sym
  br i1 %m1, label %chk_lhs_clean, label %ret_null

chk_lhs_clean:
  %u0 = call i32 @ast_uses_sym(ptr %c0, i32 %sym, i32 0)
  %p0 = call i32 @ast_has_prime_or_action(ptr %c0)
  %bad0 = or i32 %u0, %p0
  %ok0 = icmp eq i32 %bad0, 0
  br i1 %ok0, label %ret_c0, label %ret_null

ret_c0:
  ret ptr %c0

ret_null:
  ret ptr null
}

; True if all state variables in %st->vals[0..nv-1] are non-null
define internal i1 @state_all_assigned(ptr %st) {
entry:
  %vals = load ptr, ptr %st, align 8
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %nv64
  br i1 %done, label %ret_true, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %vals, i64 %i
  %v = load ptr, ptr %slot, align 8
  %is_null = icmp eq ptr %v, null
  br i1 %is_null, label %ret_false, label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_true:
  ret i1 true

ret_false:
  ret i1 false
}

define internal i32 @eval_resolve_let_target_var(ptr %env, ptr %defs, i64 %ndefs, i64 %idx, ptr %body) {
entry:
  %done = icmp sge i64 %idx, %ndefs
  br i1 %done, label %run_body, label %push_one

run_body:
  %r = call i32 @eval_resolve_primed_target_var(ptr %env, ptr %body, i32 1)
  ret i32 %r

push_one:
  %slot = getelementptr inbounds ptr, ptr %defs, i64 %idx
  %def = load ptr, ptr %slot, align 8
  %dk = load i32, ptr %def, align 4
  %is_inst = icmp eq i32 %dk, 43
  %ni = add i64 %idx, 1
  br i1 %is_inst, label %skip_one, label %chk_0arg

skip_one:
  %rs = call i32 @eval_resolve_let_target_var(ptr %env, ptr %defs, i64 %ndefs, i64 %ni, ptr %body)
  ret i32 %rs

chk_0arg:
  %p_sym = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %p_np = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 9
  %np = load i64, ptr %p_np, align 8
  %is0 = icmp eq i64 %np, 0
  br i1 %is0, label %push_sb, label %skip_one

push_sb:
  %p_db = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %sb = alloca %SubstBinding, align 8
  store ptr %db, ptr %sb, align 8
  %sb_ep = getelementptr inbounds %SubstBinding, ptr %sb, i32 0, i32 1
  store ptr %env, ptr %sb_ep, align 8
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %sym, ptr %sb, i32 4)
  %r_next = call i32 @eval_resolve_let_target_var(ptr %nenv, ptr %defs, i64 %ndefs, i64 %ni, ptr %body)
  ret i32 %r_next
}

define internal i32 @eval_resolve_primed_target_var(ptr %env, ptr %lhs, i32 %is_init) {
entry:
  %r0 = call i32 @eval_target_var_idx(ptr %env, ptr %lhs, i32 %is_init)
  %ok0 = icmp sge i32 %r0, 0
  br i1 %ok0, label %ret_r0, label %chk_prime_let

ret_r0:
  ret i32 %r0

chk_prime_let:
  %k = load i32, ptr %lhs, align 4
  %is_pr = icmp eq i32 %k, 5
  %not_init = icmp eq i32 %is_init, 0
  %do_pr = and i1 %is_pr, %not_init
  br i1 %do_pr, label %unwrap_pr, label %chk_let_node

unwrap_pr:
  %p_c0 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %ck = load i32, ptr %c0, align 4
  %c_is_let = icmp eq i32 %ck, 17
  br i1 %c_is_let, label %do_let, label %chk_pr_id

chk_pr_id:
  %c_is_id = icmp eq i32 %ck, 4
  br i1 %c_is_id, label %do_pr_id, label %ret_neg

do_pr_id:
  %p_csym = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %pr_mod = load ptr, ptr %env, align 8
  %pr_op = call ptr @module_find_op(ptr %pr_mod, i32 %csym)
  %pr_op_nn = icmp ne ptr %pr_op, null
  br i1 %pr_op_nn, label %do_pr_op_np, label %ret_neg

do_pr_op_np:
  %p_pr_np = getelementptr inbounds %AstNode, ptr %pr_op, i32 0, i32 9
  %pr_np = load i64, ptr %p_pr_np, align 8
  %pr_np0 = icmp eq i64 %pr_np, 0
  br i1 %pr_np0, label %do_pr_op_body, label %ret_neg

do_pr_op_body:
  %p_pr_ob = getelementptr inbounds %AstNode, ptr %pr_op, i32 0, i32 5
  %pr_ob = load ptr, ptr %p_pr_ob, align 8
  %pr_ob_nn = icmp ne ptr %pr_ob, null
  br i1 %pr_ob_nn, label %do_pr_op_rec, label %ret_neg

do_pr_op_rec:
  %pr_res = call i32 @eval_resolve_primed_target_var(ptr %env, ptr %pr_ob, i32 1)
  ret i32 %pr_res

chk_let_node:
  %is_let = icmp eq i32 %k, 17
  %init_b = icmp ne i32 %is_init, 0
  %do_let_i = and i1 %is_let, %init_b
  br i1 %do_let_i, label %do_let_self, label %ret_neg

do_let_self:
  br label %do_let

do_let:
  %lnode = phi ptr [ %c0, %unwrap_pr ], [ %lhs, %do_let_self ]
  %p_ldefs = getelementptr inbounds %AstNode, ptr %lnode, i32 0, i32 8
  %ldefs = load ptr, ptr %p_ldefs, align 8
  %p_lcnt = getelementptr inbounds %AstNode, ptr %lnode, i32 0, i32 9
  %lcnt = load i64, ptr %p_lcnt, align 8
  %p_lbody = getelementptr inbounds %AstNode, ptr %lnode, i32 0, i32 5
  %lbody = load ptr, ptr %p_lbody, align 8
  %rl = call i32 @eval_resolve_let_target_var(ptr %env, ptr %ldefs, i64 %lcnt, i64 0, ptr %lbody)
  ret i32 %rl

ret_neg:
  ret i32 -1
}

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
  %no_sub1 = and i32 %fl, 32
  %ns1 = icmp eq i32 %no_sub1, 0
  br i1 %ns1, label %chk_fast_v1, label %slow_v1

chk_fast_v1:
  %p_lfl1 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 3
  %lfl1 = load i32, ptr %p_lfl1, align 4
  %fv1 = and i32 %lfl1, 64
  %is_fv1 = icmp ne i32 %fv1, 0
  br i1 %is_fv1, label %ret_fv1, label %slow_v1

ret_fv1:
  %p_vi1 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 4
  %vi1_64 = load i64, ptr %p_vi1, align 8
  %vi1_32 = trunc i64 %vi1_64 to i32
  ret i32 %vi1_32

slow_v1:
  %p_s1 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 1
  %s1 = load i32, ptr %p_s1, align 4
  %idx1 = call i32 @env_resolve_var_idx(ptr %env, i32 %s1)
  %found1 = icmp sge i32 %idx1, 0
  br i1 %found1, label %ret_idx1, label %chk_id_subst

ret_idx1:
  ret i32 %idx1

chk_prime:
  %is_pr = icmp eq i32 %k, 5
  %not_init = icmp eq i32 %is_init, 0
  %do_pr = and i1 %is_pr, %not_init
  br i1 %do_pr, label %resolve_pr, label %chk_id_subst

chk_id_subst:
  %has_sub_fl = and i32 %fl, 32
  %has_sub_b = icmp ne i32 %has_sub_fl, 0
  %do_sub_id = and i1 %is_id, %has_sub_b
  br i1 %do_sub_id, label %resolve_id_subst, label %ret_neg1

resolve_id_subst:
  %p_ssym = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 1
  %ssym = load i32, ptr %p_ssym, align 4
  %slk_p = alloca i32, align 4
  %sval = call ptr @env_lookup_local(ptr %env, i32 %ssym, ptr %slk_p)
  %slk = load i32, ptr %slk_p, align 4
  %is_sb = icmp eq i32 %slk, 4
  br i1 %is_sb, label %unwrap_sb, label %ret_neg1

unwrap_sb:
  %sb_ast = load ptr, ptr %sval, align 8
  %sb_ep = getelementptr inbounds %SubstBinding, ptr %sval, i32 0, i32 1
  %sb_env = load ptr, ptr %sb_ep, align 8
  %sb_idx = call i32 @eval_target_var_idx(ptr %sb_env, ptr %sb_ast, i32 %is_init)
  ret i32 %sb_idx

resolve_pr:
  %p_c0 = getelementptr inbounds %AstNode, ptr %lhs, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %ck = load i32, ptr %c0, align 4
  %c_is_id = icmp eq i32 %ck, 4
  br i1 %c_is_id, label %resolve_pr_id, label %ret_neg1

resolve_pr_id:
  %no_sub2 = and i32 %fl, 32
  %ns2 = icmp eq i32 %no_sub2, 0
  br i1 %ns2, label %chk_fast_v2, label %slow_v2

chk_fast_v2:
  %p_lfl2 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 3
  %lfl2 = load i32, ptr %p_lfl2, align 4
  %fv2 = and i32 %lfl2, 64
  %is_fv2 = icmp ne i32 %fv2, 0
  br i1 %is_fv2, label %ret_fv2, label %slow_v2

ret_fv2:
  %p_vi2 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 4
  %vi2_64 = load i64, ptr %p_vi2, align 8
  %vi2_32 = trunc i64 %vi2_64 to i32
  ret i32 %vi2_32

slow_v2:
  %p_s2 = getelementptr inbounds %AstNode, ptr %c0, i32 0, i32 1
  %s2 = load i32, ptr %p_s2, align 4
  %idx2 = call i32 @env_resolve_var_idx(ptr %env, i32 %s2)
  ret i32 %idx2

ret_neg1:
  ret i32 -1
}

; Recursively assign UNCHANGED target (single var, tuple <<v1, v2>>, or 0-arg op like `vars`).
; Returns 1 on success, 0 on conflict (prune), -1 on error.
define internal i32 @eval_unchanged_let_rec(ptr %arena, ptr %env, ptr %defs, i64 %ndefs, i64 %idx, ptr %body, ptr %cur_partial) {
entry:
  %done = icmp sge i64 %idx, %ndefs
  br i1 %done, label %run_body, label %push_one

run_body:
  %r = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %body, ptr %cur_partial)
  ret i32 %r

push_one:
  %slot = getelementptr inbounds ptr, ptr %defs, i64 %idx
  %def = load ptr, ptr %slot, align 8
  %dk = load i32, ptr %def, align 4
  %is_inst = icmp eq i32 %dk, 43
  br i1 %is_inst, label %push_inst, label %push_op

push_inst:
  %p_al = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 4
  %al64 = load i64, ptr %p_al, align 8
  %al = trunc i64 %al64 to i32
  %nenv_i = alloca %Env, align 8
  call void @env_push(ptr %nenv_i, ptr %env, i32 %al, ptr %def, i32 2)
  %ni_i = add i64 %idx, 1
  %ri = call i32 @eval_unchanged_let_rec(ptr %arena, ptr %nenv_i, ptr %defs, i64 %ndefs, i64 %ni_i, ptr %body, ptr %cur_partial)
  ret i32 %ri

push_op:
  %p_sym = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %nenv_o = alloca %Env, align 8
  call void @env_push(ptr %nenv_o, ptr %env, i32 %sym, ptr %def, i32 2)
  %ni_o = add i64 %idx, 1
  %ro = call i32 @eval_unchanged_let_rec(ptr %arena, ptr %nenv_o, ptr %defs, i64 %ndefs, i64 %ni_o, ptr %body, ptr %cur_partial)
  ret i32 %ro
}

define internal i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %target, ptr %cur_partial) {
entry:
  %k = load i32, ptr %target, align 4
  %is_tup = icmp eq i32 %k, 26
  br i1 %is_tup, label %do_tuple, label %chk_let

chk_let:
  %is_let = icmp eq i32 %k, 17
  br i1 %is_let, label %do_let, label %chk_id

do_let:
  %p_ldefs = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 8
  %ldefs = load ptr, ptr %p_ldefs, align 8
  %p_lcnt = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 9
  %lcnt = load i64, ptr %p_lcnt, align 8
  %p_lbody = getelementptr inbounds %AstNode, ptr %target, i32 0, i32 5
  %lbody = load ptr, ptr %p_lbody, align 8
  %r_let = call i32 @eval_unchanged_let_rec(ptr %arena, ptr %env, ptr %ldefs, i64 %lcnt, i64 0, ptr %lbody, ptr %cur_partial)
  ret i32 %r_let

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
  br i1 %is_id, label %do_id, label %eval_const_target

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
  ; Maybe `vars == <<x, y>>` (0-arg operator or local op / SubstBinding / ThunkBinding / ArgThunk)
  %lk_p = alloca i32, align 4
  %loc = call ptr @env_lookup_local(ptr %env, i32 %sym, ptr %lk_p)
  %lk = load i32, ptr %lk_p, align 4
  %is_lop = icmp eq i32 %lk, 2
  br i1 %is_lop, label %expand_op, label %chk_loc_sb

chk_loc_sb:
  %is_lsb = icmp eq i32 %lk, 4
  br i1 %is_lsb, label %expand_sb, label %chk_loc_tb

expand_sb:
  %sb_ast = load ptr, ptr %loc, align 8
  %sb_ep = getelementptr inbounds %SubstBinding, ptr %loc, i32 0, i32 1
  %sb_env = load ptr, ptr %sb_ep, align 8
  %r_sb = call i32 @eval_unchanged_target(ptr %arena, ptr %sb_env, ptr %sb_ast, ptr %cur_partial)
  ret i32 %r_sb

chk_loc_tb:
  %is_ltb = icmp eq i32 %lk, 16
  br i1 %is_ltb, label %expand_tb, label %chk_loc_at

expand_tb:
  %tb_def = load ptr, ptr %loc, align 8
  %tb_ep = getelementptr inbounds %ThunkBinding, ptr %loc, i32 0, i32 2
  %tb_env = load ptr, ptr %tb_ep, align 8
  %tb_bp = getelementptr inbounds %AstNode, ptr %tb_def, i32 0, i32 5
  %tb_b = load ptr, ptr %tb_bp, align 8
  %r_tb = call i32 @eval_unchanged_target(ptr %arena, ptr %tb_env, ptr %tb_b, ptr %cur_partial)
  ret i32 %r_tb

chk_loc_at:
  %is_lat = icmp eq i32 %lk, 128
  br i1 %is_lat, label %expand_at, label %chk_mod_op

expand_at:
  %at_ast = load ptr, ptr %loc, align 8
  %at_ep = getelementptr inbounds %ArgThunk, ptr %loc, i32 0, i32 1
  %at_env = load ptr, ptr %at_ep, align 8
  %r_at = call i32 @eval_unchanged_target(ptr %arena, ptr %at_env, ptr %at_ast, ptr %cur_partial)
  ret i32 %r_at

chk_mod_op:
  %mod = load ptr, ptr %env, align 8
  %mop = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has_mop = icmp ne ptr %mop, null
  br i1 %has_mop, label %expand_op, label %eval_const_target

expand_op:
  %op = phi ptr [ %loc, %chk_op ], [ %mop, %chk_mod_op ]
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %r2 = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %ob, ptr %cur_partial)
  ret i32 %r2

eval_const_target:
  %cv = call ptr @eval_expr(ptr %arena, ptr %env, ptr %target)
  %cv_ok = icmp ne ptr %cv, null
  br i1 %cv_ok, label %eval_const_nxt, label %ret_err

eval_const_nxt:
  %u_penv = alloca %Env, align 8
  call void @env_push(ptr %u_penv, ptr %env, i32 0, ptr null, i32 1)
  %p_up_nxt = getelementptr inbounds %Env, ptr %u_penv, i32 0, i32 2
  store ptr %cur_partial, ptr %p_up_nxt, align 8
  %nv = call ptr @eval_expr(ptr %arena, ptr %u_penv, ptr %target)
  %nv_ok = icmp ne ptr %nv, null
  br i1 %nv_ok, label %eval_const_cmp, label %ret_err

eval_const_cmp:
  %uc_eq = call i32 @eval_val_eq_force(ptr %arena, ptr %cv, ptr %nv, i32 0)
  ret i32 %uc_eq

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
  %adk = load i32, ptr %def, align 4
  %is_alinst = icmp eq i32 %adk, 43
  br i1 %is_alinst, label %push_alinst, label %push_aone_op

push_alinst:
  %p_alial = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 4
  %alial64 = load i64, ptr %p_alial, align 8
  %alial = trunc i64 %alial64 to i32
  %nenv_ali = alloca %Env, align 8
  call void @env_push(ptr %nenv_ali, ptr %env, i32 %alial, ptr %def, i32 2)
  %nidx_ali = add i64 %idx, 1
  %rali = call i32 @eval_action_let_rec(ptr %arena, ptr %nenv_ali, ptr %defs, i64 %ndefs, i64 %nidx_ali, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rali

push_aone_op:
  %p_sym = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %p_dfl = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 3
  %dfl = load i32, ptr %p_dfl, align 4
  %is_rec = and i32 %dfl, 2
  %rec_b = icmp ne i32 %is_rec, 0
  %p_dba = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 5
  %dba = load ptr, ptr %p_dba, align 8
  %dba_ok = icmp ne ptr %dba, null
  %chk_afn = and i1 %rec_b, %dba_ok
  br i1 %chk_afn, label %chk_afdef, label %push_anorm

chk_afdef:
  %dbak = load i32, ptr %dba, align 4
  %is_afdef = icmp eq i32 %dbak, 34
  br i1 %is_afdef, label %push_arecfn, label %push_anorm

push_arecfn:
  %arfb = call ptr @arena_alloc(ptr %arena, i64 24)
  %amemo = call ptr @arena_alloc(ptr %arena, i64 1024)
  store ptr %def, ptr %arfb, align 8
  %p_arm = getelementptr inbounds %RecFuncBinding, ptr %arfb, i32 0, i32 1
  store ptr %amemo, ptr %p_arm, align 8
  %p_arc = getelementptr inbounds %RecFuncBinding, ptr %arfb, i32 0, i32 2
  store i64 0, ptr %p_arc, align 8
  %nenv_ar = alloca %Env, align 8
  call void @env_push(ptr %nenv_ar, ptr %env, i32 %sym, ptr %arfb, i32 8)
  %old_alr = call ptr @loc_swap(i32 %sym, ptr null)
  %nidx_ar = add i64 %idx, 1
  %rar = call i32 @eval_action_let_rec(ptr %arena, ptr %nenv_ar, ptr %defs, i64 %ndefs, i64 %nidx_ar, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  call void @loc_restore(i32 %sym, ptr %old_alr)
  ret i32 %rar

push_anorm:
  %p_dnp = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 9
  %dnp = load i64, ptr %p_dnp, align 8
  %is_0arg = icmp eq i64 %dnp, 0
  %not_rec = icmp eq i32 %is_rec, 0
  %can_thunk = and i1 %is_0arg, %not_rec
  br i1 %can_thunk, label %chk_athunk, label %push_aop

chk_athunk:
  %p_db = getelementptr inbounds %AstNode, ptr %def, i32 0, i32 5
  %db = load ptr, ptr %p_db, align 8
  %has_pr = call i32 @ast_has_prime_or_action(ptr %db)
  %is_pure_a = icmp eq i32 %has_pr, 0
  br i1 %is_pure_a, label %push_athunk, label %push_aop

push_athunk:
  %tb = alloca %ThunkBinding, align 8
  store ptr %def, ptr %tb, align 8
  %p_tcv = getelementptr inbounds %ThunkBinding, ptr %tb, i32 0, i32 1
  store ptr null, ptr %p_tcv, align 8
  %p_tde = getelementptr inbounds %ThunkBinding, ptr %tb, i32 0, i32 2
  store ptr %env, ptr %p_tde, align 8
  %nenv_t = alloca %Env, align 8
  call void @env_push(ptr %nenv_t, ptr %env, i32 %sym, ptr %tb, i32 16)
  %old_at = call ptr @loc_swap(i32 %sym, ptr null)
  %nidx_t = add i64 %idx, 1
  %rt = call i32 @eval_action_let_rec(ptr %arena, ptr %nenv_t, ptr %defs, i64 %ndefs, i64 %nidx_t, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  call void @loc_restore(i32 %sym, ptr %old_at)
  ret i32 %rt

push_aop:
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %sym, ptr %def, i32 2)
  %old_ao = call ptr @loc_swap(i32 %sym, ptr null)
  %nidx = add i64 %idx, 1
  %r = call i32 @eval_action_let_rec(ptr %arena, ptr %nenv, ptr %defs, i64 %ndefs, i64 %nidx, ptr %body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  call void @loc_restore(i32 %sym, ptr %old_ao)
  ret i32 %r
}

; Action-mode operator call binder
define internal i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %body_env, ptr %param_syms, i64 %nparams, i64 %idx, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %done = icmp sge i64 %idx, %nparams
  br i1 %done, label %run_body, label %bind_one

run_body:
  ; Apply loc_swap for all bound params AFTER all args have been evaluated (prevents shadowing bug)
  %asw_syms = alloca [16 x i32], align 4
  %asw_vals = alloca [16 x ptr], align 8
  %asw_olds = alloca [16 x ptr], align 8
  %asw_cap_ok = icmp sle i64 %nparams, 16
  %asw_cnt = select i1 %asw_cap_ok, i64 %nparams, i64 0
  br label %asw_collect

asw_collect:
  %asw_i = phi i64 [ 0, %run_body ], [ %asw_ni, %asw_col_step ]
  %asw_cur = phi ptr [ %body_env, %run_body ], [ %asw_par, %asw_col_step ]
  %asw_cdone = icmp sge i64 %asw_i, %asw_cnt
  br i1 %asw_cdone, label %asw_apply_init, label %asw_col_step

asw_col_step:
  %p_aswv = getelementptr inbounds %Env, ptr %asw_cur, i32 0, i32 4
  %aswv = load ptr, ptr %p_aswv, align 8
  %p_asws = getelementptr inbounds %Env, ptr %asw_cur, i32 0, i32 5
  %asws = load i32, ptr %p_asws, align 4
  %p_aswf = getelementptr inbounds %Env, ptr %asw_cur, i32 0, i32 6
  %aswf = load i32, ptr %p_aswf, align 4
  %aswf_loc = and i32 %aswf, 206
  %aswf_is_val = icmp eq i32 %aswf_loc, 0
  %aswv_use = select i1 %aswf_is_val, ptr %aswv, ptr null
  %asw_sp = getelementptr inbounds [16 x i32], ptr %asw_syms, i64 0, i64 %asw_i
  store i32 %asws, ptr %asw_sp, align 4
  %asw_vp = getelementptr inbounds [16 x ptr], ptr %asw_vals, i64 0, i64 %asw_i
  store ptr %aswv_use, ptr %asw_vp, align 8
  %p_aswpar = getelementptr inbounds %Env, ptr %asw_cur, i32 0, i32 3
  %asw_par = load ptr, ptr %p_aswpar, align 8
  %asw_ni = add i64 %asw_i, 1
  br label %asw_collect

asw_apply_init:
  %asw_j0 = sub i64 %asw_cnt, 1
  br label %asw_apply

asw_apply:
  %asw_j = phi i64 [ %asw_j0, %asw_apply_init ], [ %asw_nj, %asw_app_step ]
  %asw_adone = icmp slt i64 %asw_j, 0
  br i1 %asw_adone, label %asw_eval, label %asw_app_step

asw_app_step:
  %asw_asp = getelementptr inbounds [16 x i32], ptr %asw_syms, i64 0, i64 %asw_j
  %asw_as = load i32, ptr %asw_asp, align 4
  %asw_avp = getelementptr inbounds [16 x ptr], ptr %asw_vals, i64 0, i64 %asw_j
  %asw_av = load ptr, ptr %asw_avp, align 8
  %asw_old = call ptr @loc_swap(i32 %asw_as, ptr %asw_av)
  %asw_op = getelementptr inbounds [16 x ptr], ptr %asw_olds, i64 0, i64 %asw_j
  store ptr %asw_old, ptr %asw_op, align 8
  %asw_nj = sub i64 %asw_j, 1
  br label %asw_apply

asw_eval:
  %res = call i32 @eval_action(ptr %arena, ptr %body_env, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  br label %asw_restore

asw_restore:
  %asw_k = phi i64 [ 0, %asw_eval ], [ %asw_nk, %asw_res_step ]
  %asw_rdone = icmp sge i64 %asw_k, %asw_cnt
  br i1 %asw_rdone, label %asw_done, label %asw_res_step

asw_res_step:
  %asw_rsp = getelementptr inbounds [16 x i32], ptr %asw_syms, i64 0, i64 %asw_k
  %asw_rs = load i32, ptr %asw_rsp, align 4
  %asw_rop = getelementptr inbounds [16 x ptr], ptr %asw_olds, i64 0, i64 %asw_k
  %asw_ro = load ptr, ptr %asw_rop, align 8
  call void @loc_restore(i32 %asw_rs, ptr %asw_ro)
  %asw_nk = add i64 %asw_k, 1
  br label %asw_restore

asw_done:
  ret i32 %res

bind_one:
  %ps_p = getelementptr inbounds i32, ptr %param_syms, i64 %idx
  %psym = load i32, ptr %ps_p, align 4
  %aslot = getelementptr inbounds ptr, ptr %arg_nodes, i64 %idx
  %anode = load ptr, ptr %aslot, align 8
  %ak = load i32, ptr %anode, align 4
  %is_lam = icmp eq i32 %ak, 42
  br i1 %is_lam, label %push_lam, label %chk_prime_arg

chk_prime_arg:
  %is_pr_arg = icmp eq i32 %ak, 5
  br i1 %is_pr_arg, label %push_prime_subst, label %chk_act_expr_arg

chk_act_expr_arg:
  %has_act_pr = call i32 @ast_has_prime_or_action(ptr %anode)
  %is_act_pr = icmp ne i32 %has_act_pr, 0
  br i1 %is_act_pr, label %push_prime_subst, label %chk_act_call_arg

chk_act_call_arg:
  %is_call_arg = icmp eq i32 %ak, 40
  br i1 %is_call_arg, label %chk_act_call_arg2, label %chk_var_arg

chk_act_call_arg2:
  %p_acas = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 1
  %acas = load i32, ptr %p_acas, align 4
  %ac_cmod = load ptr, ptr %call_env, align 8
  %ac_op = call ptr @module_find_op(ptr %ac_cmod, i32 %acas)
  %ac_has = icmp ne ptr %ac_op, null
  br i1 %ac_has, label %chk_act_call_arg3, label %chk_var_arg

chk_act_call_arg3:
  %p_acob = getelementptr inbounds %AstNode, ptr %ac_op, i32 0, i32 5
  %ac_ob = load ptr, ptr %p_acob, align 8
  %ac_pr = call i32 @ast_has_prime_or_action(ptr %ac_ob)
  %ac_is_act = icmp ne i32 %ac_pr, 0
  br i1 %ac_is_act, label %push_prime_subst, label %chk_var_arg

chk_var_arg:
  %is_id_arg = icmp eq i32 %ak, 4
  br i1 %is_id_arg, label %chk_var_arg2, label %eval_arg_a

chk_var_arg2:
  %p_vas = getelementptr inbounds %AstNode, ptr %anode, i32 0, i32 1
  %vas = load i32, ptr %p_vas, align 4
  %vavi = call i32 @env_resolve_var_idx(ptr %call_env, i32 %vas)
  %is_va = icmp sge i32 %vavi, 0
  br i1 %is_va, label %push_prime_subst, label %chk_hop_loc

chk_hop_loc:
  %hlk_p = alloca i32, align 4
  %hloc = call ptr @env_lookup_local(ptr %call_env, i32 %vas, ptr %hlk_p)
  %hlk = load i32, ptr %hlk_p, align 4
  %is_hsubst = icmp eq i32 %hlk, 4
  br i1 %is_hsubst, label %push_hsubst, label %chk_hop_loc2

push_hsubst:
  %nenv_hs = alloca %Env, align 8
  call void @env_push(ptr %nenv_hs, ptr %body_env, i32 %psym, ptr %hloc, i32 4)
  %nidx_hs = add i64 %idx, 1
  %rhs = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_hs, ptr %param_syms, i64 %nparams, i64 %nidx_hs, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rhs

chk_hop_loc2:
  %is_hlv = icmp eq i32 %hlk, 1
  br i1 %is_hlv, label %push_hlv, label %chk_hop_loc2_op

push_hlv:
  %nenv_hlv = alloca %Env, align 8
  call void @env_push(ptr %nenv_hlv, ptr %body_env, i32 %psym, ptr %hloc, i32 0)
  %nidx_hlv = add i64 %idx, 1
  %rhlv = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_hlv, ptr %param_syms, i64 %nparams, i64 %nidx_hlv, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rhlv

chk_hop_loc2_op:
  %is_hlop = icmp eq i32 %hlk, 2
  br i1 %is_hlop, label %chk_hop_arity, label %chk_hop_mod

chk_hop_mod:
  %hmod = load ptr, ptr %call_env, align 8
  %hmop = call ptr @module_find_op(ptr %hmod, i32 %vas)
  %has_hmop = icmp ne ptr %hmop, null
  br i1 %has_hmop, label %chk_hop_arity, label %eval_arg_a

chk_hop_arity:
  %hop = phi ptr [ %hloc, %chk_hop_loc2_op ], [ %hmop, %chk_hop_mod ]
  %p_hop_np = getelementptr inbounds %AstNode, ptr %hop, i32 0, i32 9
  %hop_np = load i64, ptr %p_hop_np, align 8
  %is_hop = icmp sgt i64 %hop_np, 0
  br i1 %is_hop, label %push_hop, label %eval_arg_a

push_hop:
  %nenv_h = alloca %Env, align 8
  call void @env_push(ptr %nenv_h, ptr %body_env, i32 %psym, ptr %hop, i32 2)
  %nidx_h = add i64 %idx, 1
  %rh = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_h, ptr %param_syms, i64 %nparams, i64 %nidx_h, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rh

push_prime_subst:
  %sb_pr = alloca %SubstBinding, align 8
  store ptr %anode, ptr %sb_pr, align 8
  %sb_pr_env = getelementptr inbounds %SubstBinding, ptr %sb_pr, i32 0, i32 1
  store ptr %call_env, ptr %sb_pr_env, align 8
  %nenv_pr = alloca %Env, align 8
  call void @env_push(ptr %nenv_pr, ptr %body_env, i32 %psym, ptr %sb_pr, i32 4)
  %nidx_pr = add i64 %idx, 1
  %rpr = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_pr, ptr %param_syms, i64 %nparams, i64 %nidx_pr, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rpr

push_lam:
  %nenv_l = alloca %Env, align 8
  call void @env_push(ptr %nenv_l, ptr %body_env, i32 %psym, ptr %anode, i32 2)
  %nidx_l = add i64 %idx, 1
  %rl = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_l, ptr %param_syms, i64 %nparams, i64 %nidx_l, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %rl

eval_arg_a:
  ; Lazy call-by-need for non-literal operator arguments in action mode (mch#508)
  %ak_lit1 = icmp eq i32 %ak, 1
  %ak_lit2 = icmp eq i32 %ak, 2
  %ak_lit3 = icmp eq i32 %ak, 3
  %ak_lit12 = or i1 %ak_lit1, %ak_lit2
  %ak_is_lit = or i1 %ak_lit12, %ak_lit3
  br i1 %ak_is_lit, label %eval_arg_eager_a, label %eval_arg_lazy_a

eval_arg_lazy_a:
  %aath = alloca %ArgThunk, align 8
  store ptr %anode, ptr %aath, align 8
  %aath_ep = getelementptr inbounds %ArgThunk, ptr %aath, i32 0, i32 1
  store ptr %call_env, ptr %aath_ep, align 8
  %aath_cp = getelementptr inbounds %ArgThunk, ptr %aath, i32 0, i32 2
  store ptr null, ptr %aath_cp, align 8
  %nenv_aat = alloca %Env, align 8
  call void @env_push(ptr %nenv_aat, ptr %body_env, i32 %psym, ptr %aath, i32 128)
  %nidx_aat = add i64 %idx, 1
  %r_aat = call i32 @eval_action_call_bind(ptr %arena, ptr %call_env, ptr %nenv_aat, ptr %param_syms, i64 %nparams, i64 %nidx_aat, ptr %arg_nodes, i64 %argc, ptr %op_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_aat

eval_arg_eager_a:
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
  call void @env_push(ptr %nenv, ptr %cur_env, i32 %lsym, ptr %sb, i32 36)
  %nidx = add i64 %idx, 1
  %r = call i32 @eval_action_inst_subst_rec(ptr %arena, ptr %outer_env, ptr %nenv, ptr %substs, i64 %nsubst, i64 %nidx, ptr %target_mod, ptr %op_def, ptr %arg_nodes, i64 %argc, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r
}

; Returns 1 if `node` references any bound variable sym in bounds[start_idx..b_cnt-1].
define internal i32 @ast_refs_any_bound(ptr %node, ptr %bounds, i64 %start_idx, i64 %b_cnt) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_0, label %sw

sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %chk_children [
    i32 1,  label %ret_0
    i32 2,  label %ret_0
    i32 3,  label %ret_0
    i32 7,  label %ret_0
    i32 4,  label %chk_ident
    i32 40, label %chk_items
  ]

chk_ident:
  %p_sym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  br label %b_loop

b_loop:
  %bi = phi i64 [ %start_idx, %chk_ident ], [ %bni, %b_next ]
  %bdone = icmp sge i64 %bi, %b_cnt
  br i1 %bdone, label %ret_0, label %b_body

b_body:
  %bslot = getelementptr inbounds ptr, ptr %bounds, i64 %bi
  %bnod = load ptr, ptr %bslot, align 8
  %p_bs = getelementptr inbounds %AstNode, ptr %bnod, i32 0, i32 1
  %bs = load i32, ptr %p_bs, align 4
  %eq = icmp eq i32 %sym, %bs
  br i1 %eq, label %ret_1, label %b_next

b_next:
  %bni = add i64 %bi, 1
  br label %b_loop

chk_children:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %r0 = call i32 @ast_refs_any_bound(ptr %c0, ptr %bounds, i64 %start_idx, i64 %b_cnt)
  %b0 = icmp ne i32 %r0, 0
  br i1 %b0, label %ret_1, label %chk_c1

chk_c1:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %r1 = call i32 @ast_refs_any_bound(ptr %c1, ptr %bounds, i64 %start_idx, i64 %b_cnt)
  %b1 = icmp ne i32 %r1, 0
  br i1 %b1, label %ret_1, label %chk_c2

chk_c2:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  %r2 = call i32 @ast_refs_any_bound(ptr %c2, ptr %bounds, i64 %start_idx, i64 %b_cnt)
  %b2 = icmp ne i32 %r2, 0
  br i1 %b2, label %ret_1, label %chk_items

chk_items:
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_i = or i1 %is_bnd, %is_opd
  br i1 %skip_i, label %ret_0, label %loop_init

loop_init:
  %p_items = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %items = load ptr, ptr %p_items, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_i = icmp ne ptr %items, null
  br i1 %has_i, label %loop, label %ret_0

loop:
  %i = phi i64 [ 0, %loop_init ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_0, label %body

body:
  %slot = getelementptr inbounds ptr, ptr %items, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %rs = call i32 @ast_refs_any_bound(ptr %sub, ptr %bounds, i64 %start_idx, i64 %b_cnt)
  %bs_r = icmp ne i32 %rs, 0
  br i1 %bs_r, label %ret_1, label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_1:
  ret i32 1

ret_0:
  ret i32 0
}

; Multi-bound \E action evaluator with guard & LET hoisting.
; For each outer bound, hoists leading pure guards (in AST_AND_LIST / BOP_AND) and
; non-recursive 0-arg pure AST_LET defs that do not reference remaining unbound vars.
define internal i32 @eval_action_exists_hoisted(ptr %arena, ptr %env, ptr %bounds, i64 %b_idx, i64 %b_cnt, ptr %body, i64 %and_off, ptr %ctx) {
entry:
  %p_eh_ol = getelementptr inbounds %ActionExistsCtx, ptr %ctx, i32 0, i32 2
  %eh_ol = load ptr, ptr %p_eh_ol, align 8
  %eh_str = icmp eq ptr %eh_ol, null
  br i1 %eh_str, label %eh_chk_stop, label %eh_go

eh_chk_stop:
  %eh_st = load i32, ptr @g_stream_stop, align 4
  %eh_stopped = icmp ne i32 %eh_st, 0
  br i1 %eh_stopped, label %eh_ret0, label %eh_go

eh_ret0:
  ret i32 0

eh_go:
  %all_bound = icmp sge i64 %b_idx, %b_cnt
  br i1 %all_bound, label %run_leaf, label %maybe_hoist

run_leaf:
  %act_ps = load ptr, ptr %ctx, align 8
  %p_is_init = getelementptr inbounds %ActionExistsCtx, ptr %ctx, i32 0, i32 1
  %is_init = load i32, ptr %p_is_init, align 4
  %p_olist = getelementptr inbounds %ActionExistsCtx, ptr %ctx, i32 0, i32 2
  %olist = load ptr, ptr %p_olist, align 8
  %has_off = icmp sgt i64 %and_off, 0
  br i1 %has_off, label %lf_and_prep, label %lf_full

lf_full:
  %r_fl = call i32 @eval_action_branch_undo(ptr %arena, ptr %env, ptr %body, ptr %act_ps, i32 %is_init, ptr %olist)
  ret i32 %r_fl

lf_and_prep:
  %is_str_lf = icmp eq ptr %olist, null
  br i1 %is_str_lf, label %lf_and_stream, label %lf_and_clone

lf_and_stream:
  ; Zero-clone undo-save for hoisted AND slice in streaming mode!
  %p_lnv = getelementptr inbounds %State, ptr %act_ps, i32 0, i32 1
  %lnv = load i32, ptr %p_lnv, align 4
  %lnv_sm = icmp sle i32 %lnv, 32
  br i1 %lnv_sm, label %lf_as_fast, label %lf_and_clone

lf_as_fast:
  %lsaved = alloca [32 x ptr], align 8
  %las_env = alloca %Env, align 8
  %lnv64 = sext i32 %lnv to i64
  %lbytes = shl i64 %lnv64, 3
  %lvals = load ptr, ptr %act_ps, align 8
  %lhas_v = icmp sgt i64 %lnv64, 0
  br i1 %lhas_v, label %lf_as_save, label %lf_as_env

lf_as_save:
  call ptr @rt_memcpy(ptr %lsaved, ptr %lvals, i64 %lbytes)
  br label %lf_as_env

lf_as_env:
  call ptr @rt_memcpy(ptr %las_env, ptr %env, i64 48)
  %p_las_n = getelementptr inbounds %Env, ptr %las_env, i32 0, i32 2
  store ptr %act_ps, ptr %p_las_n, align 8
  %p_ali_s = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 8
  %ali_s = load ptr, ptr %p_ali_s, align 8
  %p_alc_s = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 9
  %alc_s = load i64, ptr %p_alc_s, align 8
  %rem_cnt_s = sub i64 %alc_s, %and_off
  %rem_items_s = getelementptr inbounds ptr, ptr %ali_s, i64 %and_off
  %r_sls = call i32 @eval_action_and_array(ptr %arena, ptr %las_env, ptr %rem_items_s, i64 %rem_cnt_s, ptr %act_ps, i32 %is_init, ptr null)
  br i1 %lhas_v, label %lf_as_rest, label %lf_as_ret

lf_as_rest:
  call ptr @rt_memcpy(ptr %lvals, ptr %lsaved, i64 %lbytes)
  br label %lf_as_ret

lf_as_ret:
  ret i32 %r_sls

lf_and_clone:
  %cloned = call ptr @state_clone(ptr %arena, ptr %act_ps)
  %aenv = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %aenv, ptr %env, i64 48)
  %init_b = icmp ne i32 %is_init, 0
  br i1 %init_b, label %lf_init, label %lf_next

lf_init:
  %p_acur = getelementptr inbounds %Env, ptr %aenv, i32 0, i32 1
  store ptr %cloned, ptr %p_acur, align 8
  br label %lf_and_slice

lf_next:
  %p_anxt = getelementptr inbounds %Env, ptr %aenv, i32 0, i32 2
  store ptr %cloned, ptr %p_anxt, align 8
  br label %lf_and_slice

lf_and_slice:
  %p_ali = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 8
  %ali = load ptr, ptr %p_ali, align 8
  %p_alc = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 9
  %alc = load i64, ptr %p_alc, align 8
  %rem_cnt = sub i64 %alc, %and_off
  %rem_items = getelementptr inbounds ptr, ptr %ali, i64 %and_off
  %r_sl = call i32 @eval_action_and_array(ptr %arena, ptr %aenv, ptr %rem_items, i64 %rem_cnt, ptr %cloned, i32 %is_init, ptr %olist)
  ret i32 %r_sl

maybe_hoist:
  %p_mh_init = getelementptr inbounds %ActionExistsCtx, ptr %ctx, i32 0, i32 1
  %mh_init = load i32, ptr %p_mh_init, align 4
  %mh_not_init = icmp eq i32 %mh_init, 0
  %mh_bgt0 = icmp sgt i64 %b_idx, 0
  %can_hoist = and i1 %mh_not_init, %mh_bgt0
  br i1 %can_hoist, label %hoist_sw, label %iter_bound

hoist_sw:
  %bk = load i32, ptr %body, align 4
  switch i32 %bk, label %iter_bound [
    i32 12, label %hoist_and_list
    i32 11, label %hoist_bop_and
    i32 17, label %hoist_let
  ]

hoist_and_list:
  %p_hi = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 8
  %hi = load ptr, ptr %p_hi, align 8
  %p_hc = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 9
  %hc = load i64, ptr %p_hc, align 8
  br label %hal_loop

hal_loop:
  %cur_off = phi i64 [ %and_off, %hoist_and_list ], [ %noff, %hal_next ]
  %hal_done = icmp sge i64 %cur_off, %hc
  br i1 %hal_done, label %iter_bound_off, label %hal_chk_last

hal_chk_last:
  %rem1 = sub i64 %hc, %cur_off
  %is_last1 = icmp eq i64 %rem1, 1
  br i1 %is_last1, label %hal_unwrap_last, label %hal_chk_item

hal_unwrap_last:
  ; Only 1 conjunct left — unwrap it so if it's AST_LET we can hoist it too!
  %last_s = getelementptr inbounds ptr, ptr %hi, i64 %cur_off
  %last_n = load ptr, ptr %last_s, align 8
  %r_ul = call i32 @eval_action_exists_hoisted(ptr %arena, ptr %env, ptr %bounds, i64 %b_idx, i64 %b_cnt, ptr %last_n, i64 0, ptr %ctx)
  ret i32 %r_ul

hal_chk_item:
  %cslot = getelementptr inbounds ptr, ptr %hi, i64 %cur_off
  %citem = load ptr, ptr %cslot, align 8
  %c_has_pa = call i32 @ast_has_prime_or_action(ptr %citem)
  %c_pure = icmp eq i32 %c_has_pa, 0
  br i1 %c_pure, label %hal_chk_refs, label %iter_bound_off

hal_chk_refs:
  %c_refs = call i32 @ast_refs_any_bound(ptr %citem, ptr %bounds, i64 %b_idx, i64 %b_cnt)
  %c_indep = icmp eq i32 %c_refs, 0
  br i1 %c_indep, label %hal_eval, label %iter_bound_off

hal_eval:
  %cb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %citem)
  %cerr = icmp slt i32 %cb, 0
  br i1 %cerr, label %ret_err, label %hal_chk_b

hal_chk_b:
  %c_false = icmp eq i32 %cb, 0
  br i1 %c_false, label %ret_ok, label %hal_next

hal_next:
  %noff = add i64 %cur_off, 1
  br label %hal_loop

hoist_bop_and:
  %p_hbop = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 1
  %hbop = load i32, ptr %p_hbop, align 4
  %is_band = icmp eq i32 %hbop, 1
  br i1 %is_band, label %hba_chk, label %iter_bound

hba_chk:
  %p_hbc0 = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 5
  %hbc0 = load ptr, ptr %p_hbc0, align 8
  %h0_pa = call i32 @ast_has_prime_or_action(ptr %hbc0)
  %h0_pure = icmp eq i32 %h0_pa, 0
  br i1 %h0_pure, label %hba_refs, label %iter_bound

hba_refs:
  %h0_refs = call i32 @ast_refs_any_bound(ptr %hbc0, ptr %bounds, i64 %b_idx, i64 %b_cnt)
  %h0_ind = icmp eq i32 %h0_refs, 0
  br i1 %h0_ind, label %hba_eval, label %iter_bound

hba_eval:
  %h0_b = call i32 @eval_bool(ptr %arena, ptr %env, ptr %hbc0)
  %h0_err = icmp slt i32 %h0_b, 0
  br i1 %h0_err, label %ret_err, label %hba_chk_b

hba_chk_b:
  %h0_f = icmp eq i32 %h0_b, 0
  br i1 %h0_f, label %ret_ok, label %hba_rhs

hba_rhs:
  %p_hbc1 = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 6
  %hbc1 = load ptr, ptr %p_hbc1, align 8
  %r_hr = call i32 @eval_action_exists_hoisted(ptr %arena, ptr %env, ptr %bounds, i64 %b_idx, i64 %b_cnt, ptr %hbc1, i64 0, ptr %ctx)
  ret i32 %r_hr

hoist_let:
  ; Hoist single-def non-recursive 0-arg pure LET if def body doesn't ref remaining bounds
  %p_ldc = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 9
  %ldc = load i64, ptr %p_ldc, align 8
  %let_is_1 = icmp eq i64 %ldc, 1
  br i1 %let_is_1, label %hl_chk1, label %iter_bound

hl_chk1:
  %p_ldi = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 8
  %ldi = load ptr, ptr %p_ldi, align 8
  %ldef = load ptr, ptr %ldi, align 8
  %p_ldfl = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 3
  %ldfl = load i32, ptr %p_ldfl, align 4
  %ld_rec = and i32 %ldfl, 2
  %ld_nrec = icmp eq i32 %ld_rec, 0
  %p_ldnp = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 9
  %ldnp = load i64, ptr %p_ldnp, align 8
  %ld_0 = icmp eq i64 %ldnp, 0
  %ld_ok = and i1 %ld_nrec, %ld_0
  br i1 %ld_ok, label %hl_chk2, label %iter_bound

hl_chk2:
  %p_ldb = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 5
  %ldb = load ptr, ptr %p_ldb, align 8
  %ld_pa = call i32 @ast_has_prime_or_action(ptr %ldb)
  %ld_pure = icmp eq i32 %ld_pa, 0
  br i1 %ld_pure, label %hl_chk3, label %iter_bound

hl_chk3:
  %ld_refs = call i32 @ast_refs_any_bound(ptr %ldb, ptr %bounds, i64 %b_idx, i64 %b_cnt)
  %ld_ind = icmp eq i32 %ld_refs, 0
  br i1 %ld_ind, label %hl_do, label %iter_bound

hl_do:
  %p_lsym = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 1
  %lsym = load i32, ptr %p_lsym, align 4
  %tb = alloca %ThunkBinding, align 8
  store ptr %ldef, ptr %tb, align 8
  %p_tcv = getelementptr inbounds %ThunkBinding, ptr %tb, i32 0, i32 1
  store ptr null, ptr %p_tcv, align 8
  %p_tde = getelementptr inbounds %ThunkBinding, ptr %tb, i32 0, i32 2
  store ptr %env, ptr %p_tde, align 8
  %lenv = alloca %Env, align 8
  call void @env_push(ptr %lenv, ptr %env, i32 %lsym, ptr %tb, i32 16)
  %old_hl = call ptr @loc_swap(i32 %lsym, ptr null)
  %p_lin = getelementptr inbounds %AstNode, ptr %body, i32 0, i32 5
  %lin = load ptr, ptr %p_lin, align 8
  %r_hl = call i32 @eval_action_exists_hoisted(ptr %arena, ptr %lenv, ptr %bounds, i64 %b_idx, i64 %b_cnt, ptr %lin, i64 0, ptr %ctx)
  call void @loc_restore(i32 %lsym, ptr %old_hl)
  ret i32 %r_hl

iter_bound_off:
  br label %iter_bound

iter_bound:
  %eff_off = phi i64 [ %and_off, %maybe_hoist ], [ %and_off, %hoist_sw ], [ %and_off, %hoist_bop_and ], [ %and_off, %hba_chk ], [ %and_off, %hba_refs ], [ %and_off, %hoist_let ], [ %and_off, %hl_chk1 ], [ %and_off, %hl_chk2 ], [ %and_off, %hl_chk3 ], [ %cur_off, %iter_bound_off ]
  %bslot = getelementptr inbounds ptr, ptr %bounds, i64 %b_idx
  %bnode = load ptr, ptr %bslot, align 8
  %p_dom = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 5
  %dom_ast = load ptr, ptr %p_dom, align 8
  %dom_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %dom_ast)
  %dv_err = icmp eq ptr %dom_v, null
  br i1 %dv_err, label %ret_err, label %ib_loop_init

ib_loop_init:
  %dlen_p = alloca i64, align 8
  %darr = call ptr @val_set_to_array(ptr %arena, ptr %dom_v, ptr %dlen_p)
  %dlen = load i64, ptr %dlen_p, align 8
  %dlen_inf = icmp slt i64 %dlen, 0
  br i1 %dlen_inf, label %ib_inf_err, label %ib_chk_empty

ib_inf_err:
  %ib_blnp = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 2
  %ib_bln = load i32, ptr %ib_blnp, align 4
  %ib_ec = call i32 @eval_check_enumerable_set(ptr %dom_v, i32 %ib_bln)
  ret i32 -1

ib_chk_empty:
  %nb_idx = add i64 %b_idx, 1
  %d_is_empty = icmp eq i64 %dlen, 0
  %has_more_b = icmp slt i64 %nb_idx, %b_cnt
  %chk_rem_b = and i1 %d_is_empty, %has_more_b
  br i1 %chk_rem_b, label %ib_empty_chk_loop, label %ib_loop_go

ib_empty_chk_loop:
  %eb_i = phi i64 [ %nb_idx, %ib_chk_empty ], [ %eb_ni, %ib_empty_chk_ok ]
  %eb_done = icmp sge i64 %eb_i, %b_cnt
  br i1 %eb_done, label %ret_ok, label %ib_empty_chk_body

ib_empty_chk_body:
  %eb_slot = getelementptr inbounds ptr, ptr %bounds, i64 %eb_i
  %eb_node = load ptr, ptr %eb_slot, align 8
  %eb_dp = getelementptr inbounds %AstNode, ptr %eb_node, i32 0, i32 5
  %eb_dom = load ptr, ptr %eb_dp, align 8
  %eb_lnp = getelementptr inbounds %AstNode, ptr %eb_node, i32 0, i32 2
  %eb_ln = load i32, ptr %eb_lnp, align 4
  %eb_dnull = icmp eq ptr %eb_dom, null
  br i1 %eb_dnull, label %ib_empty_inf, label %ib_empty_chk_eval

ib_empty_inf:
  call ptr @eval_err(ptr @.str_err_infset, i32 %eb_ln)
  ret i32 -1

ib_empty_chk_eval:
  %eb_v = call ptr @eval_expr(ptr %arena, ptr %env, ptr %eb_dom)
  %eb_verr = icmp eq ptr %eb_v, null
  br i1 %eb_verr, label %ret_err, label %ib_empty_chk_enum

ib_empty_chk_enum:
  %eb_ec = call i32 @eval_check_enumerable_set(ptr %eb_v, i32 %eb_ln)
  %eb_eerr = icmp slt i32 %eb_ec, 0
  br i1 %eb_eerr, label %ret_err, label %ib_empty_chk_ok

ib_empty_chk_ok:
  %eb_ni = add i64 %eb_i, 1
  br label %ib_empty_chk_loop

ib_loop_go:
  %p_sym0 = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %sym0 = load i32, ptr %p_sym0, align 4
  %nenv = alloca %Env, align 8
  %old_ib = call ptr @loc_swap(i32 %sym0, ptr null)
  br label %ib_loop

ib_loop:
  %i = phi i64 [ 0, %ib_loop_go ], [ %ni, %ib_next ]
  %done = icmp sge i64 %i, %dlen
  br i1 %done, label %ib_done, label %ib_body

ib_body:
  %eslot = getelementptr inbounds ptr, ptr %darr, i64 %i
  %el = load ptr, ptr %eslot, align 8
  call void @env_push(ptr %nenv, ptr %env, i32 %sym0, ptr %el, i32 0)
  call void @loc_restore(i32 %sym0, ptr %el)
  %r_rec = call i32 @eval_action_exists_hoisted(ptr %arena, ptr %nenv, ptr %bounds, i64 %nb_idx, i64 %b_cnt, ptr %body, i64 %eff_off, ptr %ctx)
  %r_err = icmp slt i32 %r_rec, 0
  br i1 %r_err, label %ib_err, label %ib_next

ib_err:
  call void @loc_restore(i32 %sym0, ptr %old_ib)
  ret i32 -1

ib_next:
  %ni = add i64 %i, 1
  br label %ib_loop

ib_done:
  call void @loc_restore(i32 %sym0, ptr %old_ib)
  ret i32 0

ret_ok:
  ret i32 0

ret_err:
  ret i32 -1
}

; Emit a candidate state in streaming mode (out_list == null) or push to out_list.
; Returns 0 on success, -1 on unassigned variable error.
define internal i32 @eval_emit_or_push(ptr %arena, ptr %out_list, ptr %st, i32 %line) {
entry:
  %is_stream = icmp eq ptr %out_list, null
  br i1 %is_stream, label %do_stream, label %do_push

do_push:
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %st)
  ret i32 0

do_stream:
  %stopped = load i32, ptr @g_stream_stop, align 4
  %is_stop = icmp ne i32 %stopped, 0
  br i1 %is_stop, label %ret_ok, label %chk_vars

chk_vars:
  ; In ENABLED A, unassigned variables are existentially free (mch#502)
  %cb_en_chk = load ptr, ptr @g_stream_cb, align 8
  %is_en_cb = icmp eq ptr %cb_en_chk, @eval_enabled_cb
  br i1 %is_en_cb, label %call_en_direct, label %chk_vars_full

call_en_direct:
  %en_ctx_d = load ptr, ptr @g_stream_ctx, align 8
  %en_rc_d = call i32 @eval_enabled_cb(ptr %en_ctx_d, ptr %st)
  store i32 1, ptr @g_stream_stop, align 4
  ret i32 0

chk_vars_full:
  %vals = load ptr, ptr %st, align 8
  %p_nv = getelementptr inbounds %State, ptr %st, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %nv64 = sext i32 %nv to i64
  br label %v_loop

v_loop:
  %j = phi i64 [ 0, %chk_vars_full ], [ %nj, %v_next ]
  %vdone = icmp sge i64 %j, %nv64
  br i1 %vdone, label %call_cb, label %v_body

v_body:
  %vslot = getelementptr inbounds ptr, ptr %vals, i64 %j
  %vv = load ptr, ptr %vslot, align 8
  %unass = icmp eq ptr %vv, null
  br i1 %unass, label %v_chk_allow_unass, label %v_chk_lazy

v_chk_allow_unass:
  %allow_un = load i32, ptr @g_allow_unassigned, align 4
  %allow_ok = icmp ne i32 %allow_un, 0
  br i1 %allow_ok, label %v_next, label %err_unass

v_chk_lazy:
  %vv_tag = load i32, ptr %vv, align 4
  %p_vv_fl = getelementptr inbounds %Val, ptr %vv, i32 0, i32 1
  %vv_fl = load i32, ptr %p_vv_fl, align 4
  %vv_b24 = and i32 %vv_fl, 24
  %vv_has_b = icmp ne i32 %vv_b24, 0
  %vv_t9 = icmp eq i32 %vv_tag, 9
  %vv_t10 = icmp eq i32 %vv_tag, 10
  %vv_t910 = or i1 %vv_t9, %vv_t10
  %vv_need_val = or i1 %vv_has_b, %vv_t910
  br i1 %vv_need_val, label %v_force, label %v_next

v_force:
  %vv_f = call ptr @eval_force_val(ptr %arena, ptr %vv, i32 %line)
  %vv_fn = icmp eq ptr %vv_f, null
  br i1 %vv_fn, label %v_force_err, label %v_store_f

v_store_f:
  store ptr %vv_f, ptr %vslot, align 8
  br label %v_next

v_force_err:
  store i32 1, ptr @g_stream_err, align 4
  ret i32 -1

v_next:
  %nj = add i64 %j, 1
  br label %v_loop

call_cb:
  %allow_cb = load i32, ptr @g_allow_unassigned, align 4
  %skip_fp = icmp ne i32 %allow_cb, 0
  br i1 %skip_fp, label %call_cb_go, label %call_cb_fp

call_cb_fp:
  %fp = call i64 @state_fp(ptr %st)
  %p_fp = getelementptr inbounds %State, ptr %st, i32 0, i32 3
  store i64 %fp, ptr %p_fp, align 8
  br label %call_cb_go

call_cb_go:
  %cnt = load i64, ptr @g_stream_count, align 8
  %ncnt = add i64 %cnt, 1
  store i64 %ncnt, ptr @g_stream_count, align 8
  %cb_fn = load ptr, ptr @g_stream_cb, align 8
  %cb_ctx = load ptr, ptr @g_stream_ctx, align 8
  %rc = call i32 %cb_fn(ptr %cb_ctx, ptr %st)
  %want_stop = icmp ne i32 %rc, 0
  br i1 %want_stop, label %set_stop, label %ret_ok

set_stop:
  store i32 1, ptr @g_stream_stop, align 4
  ret i32 0

err_unass:
  store i32 1, ptr @g_stream_err, align 4
  call ptr @eval_err(ptr @.str_err_unassgn, i32 %line)
  ret i32 -1

ret_ok:
  ret i32 0
}

; Zero-clone in-place undo-save action branch runner:
; Saves cur_partial->vals[0..nv-1] on stack (when nv <= 32), runs @eval_action in-place,
; clones only emitted successors that alias cur_partial, and restores cur_partial->vals.
define internal i32 @eval_action_branch_undo(ptr %arena, ptr %env, ptr %node, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %p_nv = getelementptr inbounds %State, ptr %cur_partial, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %small_nv = icmp sle i32 %nv, 32
  br i1 %small_nv, label %fast_undo, label %slow_clone

slow_clone:
  %cl = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  %senv = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %senv, ptr %env, i64 48)
  %init_b0 = icmp ne i32 %is_init, 0
  br i1 %init_b0, label %sc_init, label %sc_next

sc_init:
  %p_sc1 = getelementptr inbounds %Env, ptr %senv, i32 0, i32 1
  store ptr %cl, ptr %p_sc1, align 8
  br label %sc_run

sc_next:
  %p_sc2 = getelementptr inbounds %Env, ptr %senv, i32 0, i32 2
  store ptr %cl, ptr %p_sc2, align 8
  br label %sc_run

sc_run:
  %sr = call i32 @eval_action(ptr %arena, ptr %senv, ptr %node, ptr %cl, i32 %is_init, ptr %out_list)
  ret i32 %sr

fast_undo:
  %saved = alloca [32 x ptr], align 8
  %sub_out = alloca %StateList, align 8
  %uenv = alloca %Env, align 8
  call ptr @rt_memset(ptr %sub_out, i8 0, i64 24)
  %nv64 = sext i32 %nv to i64
  %bytes = shl i64 %nv64, 3
  %vals_p = load ptr, ptr %cur_partial, align 8
  %has_v = icmp sgt i64 %nv64, 0
  br i1 %has_v, label %do_save, label %prep_env

do_save:
  call ptr @rt_memcpy(ptr %saved, ptr %vals_p, i64 %bytes)
  br label %prep_env

prep_env:
  call ptr @rt_memcpy(ptr %uenv, ptr %env, i64 48)
  %init_b = icmp ne i32 %is_init, 0
  br i1 %init_b, label %fu_init, label %fu_next

fu_init:
  %p_uc = getelementptr inbounds %Env, ptr %uenv, i32 0, i32 1
  store ptr %cur_partial, ptr %p_uc, align 8
  br label %fu_run

fu_next:
  %p_un = getelementptr inbounds %Env, ptr %uenv, i32 0, i32 2
  store ptr %cur_partial, ptr %p_un, align 8
  br label %fu_run

fu_run:
  %is_stream_u = icmp eq ptr %out_list, null
  br i1 %is_stream_u, label %fu_run_stream, label %fu_run_list

fu_run_stream:
  %ars = call i32 @eval_action(ptr %arena, ptr %uenv, ptr %node, ptr %cur_partial, i32 %is_init, ptr null)
  %aserr = icmp slt i32 %ars, 0
  br i1 %aserr, label %restore_err, label %restore_ok

fu_run_list:
  %ar = call i32 @eval_action(ptr %arena, ptr %uenv, ptr %node, ptr %cur_partial, i32 %is_init, ptr %sub_out)
  %aerr = icmp slt i32 %ar, 0
  br i1 %aerr, label %restore_err, label %chk_emitted

chk_emitted:
  %p_slen = getelementptr inbounds %StateList, ptr %sub_out, i32 0, i32 1
  %slen = load i64, ptr %p_slen, align 8
  %any_em = icmp sgt i64 %slen, 0
  br i1 %any_em, label %emit_loop_init, label %restore_ok

emit_loop_init:
  %sitems = load ptr, ptr %sub_out, align 8
  br label %emit_loop

emit_loop:
  %i = phi i64 [ 0, %emit_loop_init ], [ %ni, %emit_next ]
  %done = icmp sge i64 %i, %slen
  br i1 %done, label %restore_ok, label %emit_body

emit_body:
  %slot = getelementptr inbounds ptr, ptr %sitems, i64 %i
  %st = load ptr, ptr %slot, align 8
  %is_alias = icmp eq ptr %st, %cur_partial
  br i1 %is_alias, label %emit_clone, label %emit_direct

emit_clone:
  %cl_st = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %cl_st)
  br label %emit_next

emit_direct:
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %st)
  br label %emit_next

emit_next:
  %ni = add i64 %i, 1
  br label %emit_loop

restore_ok:
  br i1 %has_v, label %do_rest_ok, label %ret_ok

do_rest_ok:
  call ptr @rt_memcpy(ptr %vals_p, ptr %saved, i64 %bytes)
  br label %ret_ok

ret_ok:
  ret i32 0

restore_err:
  br i1 %has_v, label %do_rest_err, label %ret_err

do_rest_err:
  call ptr @rt_memcpy(ptr %vals_p, ptr %saved, i64 %bytes)
  br label %ret_err

ret_err:
  ret i32 -1
}

; Action-mode conjunction chaining over an array of conjuncts
; Supports both list mode (out_list != null) and zero-copy streaming mode (out_list == null).
define internal i32 @eval_action_and_array(ptr %arena, ptr %env, ptr %items, i64 %count, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %is_stream = icmp eq ptr %out_list, null
  br i1 %is_stream, label %stream_conj, label %list_conj

stream_conj:
  %empty_c = icmp sle i64 %count, 0
  br i1 %empty_c, label %sc_emit_leaf, label %sc_chk_one

sc_emit_leaf:
  %er0 = call i32 @eval_emit_or_push(ptr %arena, ptr null, ptr %cur_partial, i32 0)
  ret i32 %er0

sc_chk_one:
  %is_one = icmp eq i64 %count, 1
  br i1 %is_one, label %sc_tail, label %sc_head

sc_tail:
  %t0 = load ptr, ptr %items, align 8
  %tr = call i32 @eval_action(ptr %arena, ptr %env, ptr %t0, ptr %cur_partial, i32 %is_init, ptr null)
  ret i32 %tr

sc_head:
  %h0 = load ptr, ptr %items, align 8
  %rem_items = getelementptr inbounds ptr, ptr %items, i64 1
  %rem_cnt = sub i64 %count, 1
  %hk = load i32, ptr %h0, align 4
  ; Fast in-place UNCHANGED when not init
  %h_is_unc = icmp eq i32 %hk, 18
  br i1 %h_is_unc, label %sc_unchanged, label %sc_chk_eq

sc_unchanged:
  %p_hut = getelementptr inbounds %AstNode, ptr %h0, i32 0, i32 5
  %hut = load ptr, ptr %p_hut, align 8
  %hur = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %hut, ptr %cur_partial)
  %huerr = icmp slt i32 %hur, 0
  br i1 %huerr, label %ret_err, label %sc_u_chk

sc_u_chk:
  %huok = icmp ne i32 %hur, 0
  br i1 %huok, label %sc_recurse_same, label %ret_ok

sc_chk_eq:
  %h_is_bin = icmp eq i32 %hk, 11
  br i1 %h_is_bin, label %sc_chk_eq2, label %sc_general

sc_chk_eq2:
  %p_hbop = getelementptr inbounds %AstNode, ptr %h0, i32 0, i32 1
  %hbop = load i32, ptr %p_hbop, align 4
  %h_is_eq = icmp eq i32 %hbop, 5
  br i1 %h_is_eq, label %sc_try_eq, label %sc_chk_pure_bin

sc_chk_pure_bin:
  ; Non-assignment binary ops (<, <=, >, >=, #, etc.) are pure guards (except BOP_AND=1, BOP_OR=2, BOP_IN=18)
  %is_band = icmp eq i32 %hbop, 1
  %is_bor = icmp eq i32 %hbop, 2
  %is_bin = icmp eq i32 %hbop, 18
  %b_a1 = or i1 %is_band, %is_bor
  %b_any = or i1 %b_a1, %is_bin
  br i1 %b_any, label %sc_general, label %sc_pure_guard

sc_pure_guard:
  %pgb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %h0)
  %pgerr = icmp slt i32 %pgb, 0
  br i1 %pgerr, label %ret_err, label %sc_pg_chk

sc_pg_chk:
  %pgok = icmp ne i32 %pgb, 0
  br i1 %pgok, label %sc_recurse_same, label %ret_ok

sc_try_eq:
  %p_hbc0 = getelementptr inbounds %AstNode, ptr %h0, i32 0, i32 5
  %hbc0 = load ptr, ptr %p_hbc0, align 8
  %h_vidx = call i32 @eval_target_var_idx(ptr %env, ptr %hbc0, i32 %is_init)
  %h_is_v = icmp sge i32 %h_vidx, 0
  br i1 %h_is_v, label %sc_do_eq, label %sc_general

sc_do_eq:
  %p_hbc1 = getelementptr inbounds %AstNode, ptr %h0, i32 0, i32 6
  %hbc1 = load ptr, ptr %p_hbc1, align 8
  %h_rval = call ptr @eval_expr(ptr %arena, ptr %env, ptr %hbc1)
  %hrv_err = icmp eq ptr %h_rval, null
  br i1 %hrv_err, label %ret_err, label %sc_eq_store

sc_eq_store:
  %p_hvals = load ptr, ptr %cur_partial, align 8
  %hv64 = sext i32 %h_vidx to i64
  %hslot = getelementptr inbounds ptr, ptr %p_hvals, i64 %hv64
  %hexist = load ptr, ptr %hslot, align 8
  %h_un = icmp eq ptr %hexist, null
  br i1 %h_un, label %sc_eq_st, label %sc_eq_cmp

sc_eq_st:
  store ptr %h_rval, ptr %hslot, align 8
  %sc_ec = call i32 @eval_check_early_constraints(ptr %arena, ptr %cur_partial, i32 %h_vidx)
  %sc_ec_ok = icmp ne i32 %sc_ec, 0
  br i1 %sc_ec_ok, label %sc_recurse_same, label %sc_eq_prune
sc_eq_prune:
  store ptr null, ptr %hslot, align 8
  ret i32 0

sc_eq_cmp:
  %heq = call i32 @val_eq(ptr %hexist, ptr %h_rval)
  %heq_ok = icmp ne i32 %heq, 0
  br i1 %heq_ok, label %sc_recurse_same, label %ret_ok

sc_recurse_same:
  %rs_r = call i32 @eval_action_and_array(ptr %arena, ptr %env, ptr %rem_items, i64 %rem_cnt, ptr %cur_partial, i32 %is_init, ptr null)
  ret i32 %rs_r

sc_general:
  %mid_list = alloca %StateList, align 8
  %senv = alloca %Env, align 8
  call ptr @rt_memset(ptr %mid_list, i8 0, i64 24)
  %hr = call i32 @eval_action(ptr %arena, ptr %env, ptr %h0, ptr %cur_partial, i32 %is_init, ptr %mid_list)
  %herr = icmp slt i32 %hr, 0
  br i1 %herr, label %ret_err, label %sc_mid_loop_init

sc_mid_loop_init:
  %p_mlen = getelementptr inbounds %StateList, ptr %mid_list, i32 0, i32 1
  %mlen = load i64, ptr %p_mlen, align 8
  %mitems = load ptr, ptr %mid_list, align 8
  %sc_init_b = icmp ne i32 %is_init, 0
  br label %sc_mid_loop

sc_mid_loop:
  %mi = phi i64 [ 0, %sc_mid_loop_init ], [ %mni, %sc_mid_next ]
  %mdone = icmp sge i64 %mi, %mlen
  br i1 %mdone, label %ret_ok, label %sc_mid_body

sc_mid_body:
  %mslot = getelementptr inbounds ptr, ptr %mitems, i64 %mi
  %mps = load ptr, ptr %mslot, align 8
  call ptr @rt_memcpy(ptr %senv, ptr %env, i64 48)
  br i1 %sc_init_b, label %scm_si, label %scm_sn

scm_si:
  %p_smc = getelementptr inbounds %Env, ptr %senv, i32 0, i32 1
  store ptr %mps, ptr %p_smc, align 8
  br label %scm_call

scm_sn:
  %p_smn = getelementptr inbounds %Env, ptr %senv, i32 0, i32 2
  store ptr %mps, ptr %p_smn, align 8
  br label %scm_call

scm_call:
  %mr = call i32 @eval_action_and_array(ptr %arena, ptr %senv, ptr %rem_items, i64 %rem_cnt, ptr %mps, i32 %is_init, ptr null)
  %merr = icmp slt i32 %mr, 0
  br i1 %merr, label %ret_err, label %sc_mid_next

sc_mid_next:
  %mni = add i64 %mi, 1
  br label %sc_mid_loop

list_conj:
  %work = alloca %StateList, align 8
  %next = alloca %StateList, align 8
  %wenv = alloca %Env, align 8
  call ptr @rt_memset(ptr %work, i8 0, i64 24)
  call void @state_list_push(ptr %arena, ptr %work, ptr %cur_partial)
  %init_b = icmp ne i32 %is_init, 0
  br label %conj_loop

conj_loop:
  %ci = phi i64 [ 0, %list_conj ], [ %cni, %conj_swap ]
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
; Collect 64-bit mask of state variables referenced by an expression AST.
; Returns -1 if any primed var or var_idx >= 63 is encountered.
define internal i64 @eval_collect_var_mask(ptr %mod, ptr %node, i32 %depth) {
entry:
  %is_n = icmp eq ptr %node, null
  %too_d = icmp sgt i32 %depth, 24
  %stop = or i1 %is_n, %too_d
  br i1 %stop, label %ret_0, label %sw
ret_0:
  ret i64 0
ret_bad:
  ret i64 -1
sw:
  %nd = add i32 %depth, 1
  %k = load i32, ptr %node, align 4
  %is_pr = icmp eq i32 %k, 5
  br i1 %is_pr, label %ret_bad, label %chk_id
chk_id:
  %is_id = icmp eq i32 %k, 4
  br i1 %is_id, label %do_id, label %walk_ch
do_id:
  %p_s = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_s, align 4
  %vi = call i32 @module_find_var(ptr %mod, i32 %sym)
  %is_v = icmp sge i32 %vi, 0
  br i1 %is_v, label %is_var, label %chk_op
is_var:
  %ok63 = icmp slt i32 %vi, 63
  br i1 %ok63, label %mk_bit, label %ret_bad
mk_bit:
  %vi64 = zext i32 %vi to i64
  %bit = shl i64 1, %vi64
  ret i64 %bit
chk_op:
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %rec_op, label %ret_0
rec_op:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %rm = call i64 @eval_collect_var_mask(ptr %mod, ptr %ob, i32 %nd)
  ret i64 %rm
walk_ch:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  %m0 = call i64 @eval_collect_var_mask(ptr %mod, ptr %c0, i32 %nd)
  %b0 = icmp slt i64 %m0, 0
  br i1 %b0, label %ret_bad, label %wc1
wc1:
  %m1 = call i64 @eval_collect_var_mask(ptr %mod, ptr %c1, i32 %nd)
  %b1 = icmp slt i64 %m1, 0
  br i1 %b1, label %ret_bad, label %wc2
wc2:
  %m2 = call i64 @eval_collect_var_mask(ptr %mod, ptr %c2, i32 %nd)
  %b2 = icmp slt i64 %m2, 0
  br i1 %b2, label %ret_bad, label %wc_items
wc_items:
  %m01 = or i64 %m0, %m1
  %m012 = or i64 %m01, %m2
  %is_22 = icmp eq i32 %k, 22
  %is_42 = icmp eq i32 %k, 42
  %skip_it = or i1 %is_22, %is_42
  br i1 %skip_it, label %ret_m, label %do_items
do_items:
  %p_its = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %its = load ptr, ptr %p_its, align 8
  %p_cnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cnt = load i64, ptr %p_cnt, align 8
  %has_it = icmp ne ptr %its, null
  %pos_c = icmp sgt i64 %cnt, 0
  %ok_it = and i1 %has_it, %pos_c
  br i1 %ok_it, label %it_loop, label %ret_m
it_loop:
  %i = phi i64 [ 0, %do_items ], [ %ni, %it_next ]
  %acc = phi i64 [ %m012, %do_items ], [ %nacc, %it_next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_acc, label %it_body
it_body:
  %ip = getelementptr inbounds ptr, ptr %its, i64 %i
  %sub = load ptr, ptr %ip, align 8
  %sm = call i64 @eval_collect_var_mask(ptr %mod, ptr %sub, i32 %nd)
  %sb = icmp slt i64 %sm, 0
  br i1 %sb, label %ret_bad, label %it_next
it_next:
  %nacc = or i64 %acc, %sm
  %ni = add i64 %i, 1
  br label %it_loop
ret_acc:
  ret i64 %acc
ret_m:
  ret i64 %m012
}

define void @eval_set_early_constraints(ptr %mod, ptr %cfg) {
entry:
  store ptr %mod, ptr @g_ec_mod, align 8
  store i64 0, ptr @g_ec_cnt, align 8
  ret void
}

define internal i32 @eval_check_early_constraints(ptr %arena, ptr %partial, i32 %var_idx) {
entry:
  %cnt = load i64, ptr @g_ec_cnt, align 8
  %has = icmp sgt i64 %cnt, 0
  %ok_v = icmp slt i32 %var_idx, 63
  %go = and i1 %has, %ok_v
  br i1 %go, label %prep, label %ret_1
prep:
  %v64 = zext i32 %var_idx to i64
  %vbit = shl i64 1, %v64
  %vals = load ptr, ptr %partial, align 8
  %mod = load ptr, ptr @g_ec_mod, align 8
  br label %loop
loop:
  %i = phi i64 [ 0, %prep ], [ %ni, %next ]
  %done = icmp sge i64 %i, %cnt
  br i1 %done, label %ret_1, label %body
body:
  %mp = getelementptr inbounds [16 x i64], ptr @g_ec_masks, i64 0, i64 %i
  %mask = load i64, ptr %mp, align 8
  %touches = and i64 %mask, %vbit
  %hit = icmp ne i64 %touches, 0
  br i1 %hit, label %chk_ready, label %next
chk_ready:
  br label %rloop
rloop:
  %rem = phi i64 [ %mask, %chk_ready ], [ %nrem, %rstep ]
  %rdone = icmp eq i64 %rem, 0
  br i1 %rdone, label %eval_c, label %rstep
rstep:
  %bit_idx = call i64 @llvm.cttz.i64(i64 %rem, i1 true)
  %vp = getelementptr inbounds ptr, ptr %vals, i64 %bit_idx
  %vv = load ptr, ptr %vp, align 8
  %is_ass = icmp ne ptr %vv, null
  %clr = sub i64 %rem, 1
  %nrem = and i64 %rem, %clr
  br i1 %is_ass, label %rloop, label %next
eval_c:
  %np = getelementptr inbounds [16 x ptr], ptr @g_ec_nodes, i64 0, i64 %i
  %cnode = load ptr, ptr %np, align 8
  %cenv = alloca %Env, align 8
  call ptr @rt_memset(ptr %cenv, i8 0, i64 48)
  store ptr %mod, ptr %cenv, align 8
  %p_cs = getelementptr inbounds %Env, ptr %cenv, i32 0, i32 1
  store ptr %partial, ptr %p_cs, align 8
  %ok = call i32 @eval_bool(ptr %arena, ptr %cenv, ptr %cnode)
  %is_f = icmp eq i32 %ok, 0
  br i1 %is_f, label %ret_0, label %next
next:
  %ni = add i64 %i, 1
  br label %loop
ret_1:
  ret i32 1
ret_0:
  ret i32 0
}

; Conservative state-level predicate check (follows 0-arg ops in %env's module).
; Returns 1 if %node definitely contains no prime/action/UNCHANGED/stutter.
define internal i32 @ast_is_state_only(ptr %env, ptr %node, i32 %depth) {
entry:
  %n_null = icmp eq ptr %node, null
  %too_d = icmp sge i32 %depth, 8
  %bail = or i1 %n_null, %too_d
  br i1 %bail, label %ret_no, label %chk

chk:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %chk_children [
    i32 1,  label %ret_yes
    i32 2,  label %ret_yes
    i32 3,  label %ret_yes
    i32 4,  label %chk_id
    i32 5,  label %ret_no
    i32 12, label %ret_no
    i32 13, label %ret_no
    i32 15, label %ret_no
    i32 17, label %ret_no
    i32 18, label %ret_no
    i32 45, label %ret_no
    i32 46, label %ret_no
    i32 40, label %chk_call
    i32 41, label %ret_no
  ]

chk_id:
  %p_sym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %sym = load i32, ptr %p_sym, align 4
  %mod = load ptr, ptr %env, align 8
  %op = call ptr @module_find_op(ptr %mod, i32 %sym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %chk_id_op, label %ret_yes

chk_id_op:
  %op_b_p = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %op_b = load ptr, ptr %op_b_p, align 8
  %d1 = add i32 %depth, 1
  %r_op = call i32 @ast_is_state_only(ptr %env, ptr %op_b, i32 %d1)
  ret i32 %r_op

chk_call:
  %p_csym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %cmod = load ptr, ptr %env, align 8
  %cop = call ptr @module_find_op(ptr %cmod, i32 %csym)
  %has_cop = icmp ne ptr %cop, null
  br i1 %has_cop, label %ret_no, label %chk_children

chk_children:
  %hp0 = call i32 @ast_has_prime_or_action(ptr %node)
  %is_p0 = icmp ne i32 %hp0, 0
  br i1 %is_p0, label %ret_no, label %chk_c0

chk_c0:
  %nd = add i32 %depth, 1
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  %c0_ok = icmp ne ptr %c0, null
  br i1 %c0_ok, label %do_c0, label %chk_c1

do_c0:
  %r0 = call i32 @ast_is_state_only(ptr %env, ptr %c0, i32 %nd)
  %r0_no = icmp eq i32 %r0, 0
  br i1 %r0_no, label %ret_no, label %chk_c1

chk_c1:
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  %c1_ok = icmp ne ptr %c1, null
  br i1 %c1_ok, label %do_c1, label %chk_c2

do_c1:
  %r1 = call i32 @ast_is_state_only(ptr %env, ptr %c1, i32 %nd)
  %r1_no = icmp eq i32 %r1, 0
  br i1 %r1_no, label %ret_no, label %chk_c2

chk_c2:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  %c2_ok = icmp ne ptr %c2, null
  br i1 %c2_ok, label %do_c2, label %ret_yes

do_c2:
  %r2 = call i32 @ast_is_state_only(ptr %env, ptr %c2, i32 %nd)
  ret i32 %r2

ret_yes:
  ret i32 1
ret_no:
  ret i32 0
}

define internal i32 @eval_action(ptr %arena, ptr %env, ptr %node, ptr %cur_partial, i32 %is_init, ptr %out_list) {
entry:
  %ea_is_str = icmp eq ptr %out_list, null
  br i1 %ea_is_str, label %ea_chk_stop, label %ea_go

ea_chk_stop:
  %ea_st = load i32, ptr @g_stream_stop, align 4
  %ea_stopped = icmp ne i32 %ea_st, 0
  br i1 %ea_stopped, label %ret_ok, label %ea_go

ea_go:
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
    i32 45, label %act_stutter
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
  %orl_all_ass = call i1 @state_all_assigned(ptr %cur_partial)
  br i1 %orl_all_ass, label %fallback_guard, label %orl_init

orl_init:
  %p_oli = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %oli = load ptr, ptr %p_oli, align 8
  %p_olc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %olc = load i64, ptr %p_olc, align 8
  br label %orl_loop

orl_loop:
  %oi = phi i64 [ 0, %orl_init ], [ %oni, %orl_next ]
  %odone = icmp sge i64 %oi, %olc
  br i1 %odone, label %ret_ok, label %orl_body

orl_body:
  %oslot = getelementptr inbounds ptr, ptr %oli, i64 %oi
  %onode = load ptr, ptr %oslot, align 8
  %or_r = call i32 @eval_action_branch_undo(ptr %arena, ptr %env, ptr %onode, ptr %cur_partial, i32 %is_init, ptr %out_list)
  %or_err = icmp slt i32 %or_r, 0
  br i1 %or_err, label %ret_err, label %orl_next

orl_next:
  %oni = add i64 %oi, 1
  br label %orl_loop

; --- Binary Action Ops (/\, \/, =>, =, \in) ---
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
    i32 3,  label %ab_implies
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
  %bo_all_ass = call i1 @state_all_assigned(ptr %cur_partial)
  br i1 %bo_all_ass, label %fallback_guard, label %bo_full

ab_implies:
  %bi_all_ass = call i1 @state_all_assigned(ptr %cur_partial)
  br i1 %bi_all_ass, label %fallback_guard, label %bi_eval_lhs

bi_eval_lhs:
  %bi_lhs = call i32 @eval_bool(ptr %arena, ptr %env, ptr %bc0)
  %bi_lerr = icmp slt i32 %bi_lhs, 0
  br i1 %bi_lerr, label %ret_err, label %bi_chk_lhs

bi_chk_lhs:
  %bi_lt = icmp ne i32 %bi_lhs, 0
  br i1 %bi_lt, label %bi_run_rhs, label %push_cur

bi_run_rhs:
  %bi_rr = call i32 @eval_action(ptr %arena, ptr %env, ptr %bc1, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %bi_rr

bo_full:
  %bor1 = call i32 @eval_action_branch_undo(ptr %arena, ptr %env, ptr %bc0, ptr %cur_partial, i32 %is_init, ptr %out_list)
  %boe1 = icmp slt i32 %bor1, 0
  br i1 %boe1, label %ret_err, label %bo_branch2

bo_branch2:
  %bor2 = call i32 @eval_action_branch_undo(ptr %arena, ptr %env, ptr %bc1, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %bor2

ab_eq:
  %lv_idx = call i32 @eval_resolve_primed_target_var(ptr %env, ptr %bc0, i32 %is_init)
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
  %ec_l = call i32 @eval_check_early_constraints(ptr %arena, ptr %cur_partial, i32 %lv_idx)
  %ec_lok = icmp ne i32 %ec_l, 0
  br i1 %ec_lok, label %ab_eq_lemit, label %ret_ok
ab_eq_lemit:
  %er_l = call i32 @eval_emit_or_push(ptr %arena, ptr %out_list, ptr %cur_partial, i32 %line)
  ret i32 %er_l

ab_eq_lcmp:
  %leq = call i32 @val_eq(ptr %lexist, ptr %rval1)
  %ab_ce = call i32 @val_take_cmp_err()
  %ab_has_ce = icmp ne i32 %ab_ce, 0
  br i1 %ab_has_ce, label %ab_cmp_err, label %ab_eq_lcmp_ok

ab_cmp_err:
  call ptr @eval_err(ptr @.str_err_cmp, i32 %line)
  ret i32 -1

ab_eq_lcmp_ok:
  %lok = icmp ne i32 %leq, 0
  br i1 %lok, label %push_cur, label %ret_ok

ab_eq_chk_rhs:
  ; Also handle reversed `expr = x'` (or `expr = x` in Init) if RHS is unassigned
  %rv_idx = call i32 @eval_resolve_primed_target_var(ptr %env, ptr %bc1, i32 %is_init)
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
  %ec_r = call i32 @eval_check_early_constraints(ptr %arena, ptr %cur_partial, i32 %rv_idx)
  %ec_rok = icmp ne i32 %ec_r, 0
  br i1 %ec_rok, label %ab_eq_remit, label %ret_ok
ab_eq_remit:
  %er_r = call i32 @eval_emit_or_push(ptr %arena, ptr %out_list, ptr %cur_partial, i32 %line)
  ret i32 %er_r

ab_in:
  %iv_idx = call i32 @eval_resolve_primed_target_var(ptr %env, ptr %bc0, i32 %is_init)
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
  %slen_neg = icmp slt i64 %slen, 0
  br i1 %slen_neg, label %ab_in_err, label %ab_in_loop

ab_in_err:
  %ab_in_ist = icmp eq i64 %slen, -1
  %ab_in_msg = select i1 %ab_in_ist, ptr @.str_err_type, ptr @.str_err_infset
  call ptr @eval_err(ptr %ab_in_msg, i32 %line)
  ret i32 -1

ab_in_loop:
  %ini = phi i64 [ 0, %ab_in_loop_init ], [ %inni, %ab_in_next ]
  %indone = icmp sge i64 %ini, %slen
  br i1 %indone, label %ret_ok, label %ab_in_body

ab_in_body:
  %eslot = getelementptr inbounds ptr, ptr %sarr, i64 %ini
  %el = load ptr, ptr %eslot, align 8
  %in_is_str = icmp eq ptr %out_list, null
  br i1 %in_is_str, label %ab_in_stream, label %ab_in_clone

ab_in_stream:
  store ptr %el, ptr %islot, align 8
  %er_in = call i32 @eval_emit_or_push(ptr %arena, ptr null, ptr %cur_partial, i32 %line)
  store ptr null, ptr %islot, align 8
  %in_err = icmp slt i32 %er_in, 0
  br i1 %in_err, label %ret_err, label %ab_in_next

ab_in_clone:
  %icl = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  %icl_vals = load ptr, ptr %icl, align 8
  %icl_slot = getelementptr inbounds ptr, ptr %icl_vals, i64 %iv64
  store ptr %el, ptr %icl_slot, align 8
  call void @state_list_push(ptr %arena, ptr %out_list, ptr %icl)
  br label %ab_in_next

ab_in_next:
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
  br i1 %has_oth, label %acase_eval_oth, label %acase_no_arm

acase_no_arm:
  %ec_na = call ptr @eval_err(ptr @.str_err_case, i32 %line)
  br label %ret_err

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
  br i1 %is_ex, label %act_quant_chk_ass, label %fallback_guard

act_quant_chk_ass:
  %aq_all_ass = call i1 @state_all_assigned(ptr %cur_partial)
  br i1 %aq_all_ass, label %fallback_guard, label %act_exists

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
  ; Use hoisted multi-bound \E fast-path when qcnt > 1 and all bounds are simple non-tuple single vars
  %q_gt1 = icmp sgt i64 %qcnt, 1
  br i1 %q_gt1, label %ae_chk_simple, label %ae_fallback

ae_chk_simple:
  %aei = phi i64 [ 0, %act_exists ], [ %aeni, %ae_chk_next ]
  %aedone = icmp sge i64 %aei, %qcnt
  br i1 %aedone, label %ae_use_hoist, label %ae_chk_body

ae_chk_body:
  %aes = getelementptr inbounds ptr, ptr %qb, i64 %aei
  %aeb = load ptr, ptr %aes, align 8
  %p_aebf = getelementptr inbounds %AstNode, ptr %aeb, i32 0, i32 3
  %aebf = load i32, ptr %p_aebf, align 4
  %aebt = and i32 %aebf, 8
  %aeb_nt = icmp eq i32 %aebt, 0
  %p_aebc = getelementptr inbounds %AstNode, ptr %aeb, i32 0, i32 9
  %aebc = load i64, ptr %p_aebc, align 8
  %aeb_s = icmp sle i64 %aebc, 1
  %p_aebd = getelementptr inbounds %AstNode, ptr %aeb, i32 0, i32 5
  %aebd = load ptr, ptr %p_aebd, align 8
  %aeb_hd = icmp ne ptr %aebd, null
  %aeb_dk = load i32, ptr %aebd, align 4
  %aeb_d35 = icmp eq i32 %aeb_dk, 35
  %aeb_d31 = icmp eq i32 %aeb_dk, 31
  %aeb_d10 = icmp eq i32 %aeb_dk, 10
  %aeb_lazy_d0 = or i1 %aeb_d35, %aeb_d31
  %aeb_lazy_d = or i1 %aeb_lazy_d0, %aeb_d10
  %aeb_not_lazy = xor i1 %aeb_lazy_d, true
  %ae_ok1 = and i1 %aeb_nt, %aeb_s
  %ae_ok2a = and i1 %ae_ok1, %aeb_hd
  %ae_ok2 = and i1 %ae_ok2a, %aeb_not_lazy
  br i1 %ae_ok2, label %ae_chk_next, label %ae_fallback

ae_chk_next:
  %aeni = add i64 %aei, 1
  br label %ae_chk_simple

ae_use_hoist:
  %ahr = call i32 @eval_action_exists_hoisted(ptr %arena, ptr %env, ptr %qb, i64 0, i64 %qcnt, ptr %qbody, i64 0, ptr %ctx)
  %aherr = icmp slt i32 %ahr, 0
  br i1 %aherr, label %ret_err, label %ret_ok

ae_fallback:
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
  %p_aief = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %aief = load i32, ptr %p_aief, align 4
  %ai_ns = and i32 %aief, 32
  %ai_no_sub = icmp eq i32 %ai_ns, 0
  br i1 %ai_no_sub, label %aid_fast_chk, label %aid_slow

aid_fast_chk:
  %a_ovrc = load i64, ptr @g_op_ovr_cnt, align 8
  %a_no_ovr = icmp eq i64 %a_ovrc, 0
  %p_anfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %anfl = load i32, ptr %p_anfl, align 4
  %af_op = and i32 %anfl, 256
  %is_af_op0 = icmp ne i32 %af_op, 0
  %is_af_op = and i1 %is_af_op0, %a_no_ovr
  br i1 %is_af_op, label %aid_fast_op, label %aid_slow

aid_fast_op:
  %p_af2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %af_target = load ptr, ptr %p_af2, align 8
  br label %aid_run_op

aid_slow:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %ilk_p = alloca i32, align 4
  %iloc = call ptr @env_lookup_local(ptr %env, i32 %isym, ptr %ilk_p)
  %ilk = load i32, ptr %ilk_p, align 4
  %il_is_op = icmp eq i32 %ilk, 2
  br i1 %il_is_op, label %aid_run_op, label %aid_chk_mod

aid_chk_mod:
  %il_is_sb = icmp eq i32 %ilk, 4
  br i1 %il_is_sb, label %aid_run_subst, label %aid_chk_val

aid_run_subst:
  %asb_rhs = load ptr, ptr %iloc, align 8
  %p_asbe = getelementptr inbounds %SubstBinding, ptr %iloc, i32 0, i32 1
  %asb_oe = load ptr, ptr %p_asbe, align 8
  %asb_env = alloca %Env, align 8
  call void @env_push(ptr %asb_env, ptr %asb_oe, i32 0, ptr null, i32 0)
  %p_asb_c = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %asb_c = load ptr, ptr %p_asb_c, align 8
  %p_asb_n = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %asb_n = load ptr, ptr %p_asb_n, align 8
  %p_asb_dc = getelementptr inbounds %Env, ptr %asb_env, i32 0, i32 1
  store ptr %asb_c, ptr %p_asb_dc, align 8
  %p_asb_dn = getelementptr inbounds %Env, ptr %asb_env, i32 0, i32 2
  store ptr %asb_n, ptr %p_asb_dn, align 8
  %r_asb = call i32 @eval_action(ptr %arena, ptr %asb_env, ptr %asb_rhs, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_asb

aid_chk_val:
  %il_is_at = icmp eq i32 %ilk, 128
  br i1 %il_is_at, label %aid_run_at, label %aid_chk_val2

aid_run_at:
  %aat_ast = load ptr, ptr %iloc, align 8
  %p_aate = getelementptr inbounds %ArgThunk, ptr %iloc, i32 0, i32 1
  %aat_oe = load ptr, ptr %p_aate, align 8
  %aat_env = alloca %Env, align 8
  call void @env_push(ptr %aat_env, ptr %aat_oe, i32 0, ptr null, i32 0)
  %p_aat_c = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %aat_c = load ptr, ptr %p_aat_c, align 8
  %p_aat_n = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %aat_n = load ptr, ptr %p_aat_n, align 8
  %p_aat_dc = getelementptr inbounds %Env, ptr %aat_env, i32 0, i32 1
  store ptr %aat_c, ptr %p_aat_dc, align 8
  %p_aat_dn = getelementptr inbounds %Env, ptr %aat_env, i32 0, i32 2
  store ptr %aat_n, ptr %p_aat_dn, align 8
  %r_aat_id = call i32 @eval_action(ptr %arena, ptr %aat_env, ptr %aat_ast, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_aat_id

aid_chk_val2:
  %il_is_tb = icmp eq i32 %ilk, 16
  br i1 %il_is_tb, label %aid_chk_tb_ass, label %aid_chk_val3

aid_chk_tb_ass:
  %atb_all_ass = call i1 @state_all_assigned(ptr %cur_partial)
  br i1 %atb_all_ass, label %fallback_guard, label %aid_run_tb

aid_run_tb:
  %tb_def = load ptr, ptr %iloc, align 8
  %p_tbe = getelementptr inbounds %ThunkBinding, ptr %iloc, i32 0, i32 2
  %tb_oe = load ptr, ptr %p_tbe, align 8
  %p_tbb = getelementptr inbounds %AstNode, ptr %tb_def, i32 0, i32 5
  %tb_body = load ptr, ptr %p_tbb, align 8
  %atb_env = alloca %Env, align 8
  call void @env_push(ptr %atb_env, ptr %tb_oe, i32 0, ptr null, i32 0)
  %p_atb_c = getelementptr inbounds %Env, ptr %env, i32 0, i32 1
  %atb_c = load ptr, ptr %p_atb_c, align 8
  %p_atb_n = getelementptr inbounds %Env, ptr %env, i32 0, i32 2
  %atb_n = load ptr, ptr %p_atb_n, align 8
  %p_atb_dc = getelementptr inbounds %Env, ptr %atb_env, i32 0, i32 1
  store ptr %atb_c, ptr %p_atb_dc, align 8
  %p_atb_dn = getelementptr inbounds %Env, ptr %atb_env, i32 0, i32 2
  store ptr %atb_n, ptr %p_atb_dn, align 8
  %r_atb = call i32 @eval_action(ptr %arena, ptr %atb_env, ptr %tb_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_atb

aid_chk_val3:
  %il_is_val = icmp ne i32 %ilk, 0
  br i1 %il_is_val, label %fallback_guard, label %aid_chk_var

aid_chk_var:
  %iv_i = call i32 @env_resolve_var_idx(ptr %env, i32 %isym)
  %is_v = icmp sge i32 %iv_i, 0
  br i1 %is_v, label %fallback_guard, label %aid_find_op

aid_find_op:
  %a_op_ovr = call ptr @eval_lookup_op_ovr(i32 %isym)
  %has_a_ovr = icmp ne ptr %a_op_ovr, null
  br i1 %has_a_ovr, label %aid_run_op, label %aid_find_op_mod

aid_find_op_mod:
  %amod = load ptr, ptr %env, align 8
  %amop = call ptr @module_find_op(ptr %amod, i32 %isym)
  %has_amop = icmp ne ptr %amop, null
  br i1 %has_amop, label %aid_run_op, label %aid_chk_uinst

aid_run_op:
  %aop = phi ptr [ %af_target, %aid_fast_op ], [ %iloc, %aid_slow ], [ %a_op_ovr, %aid_find_op ], [ %amop, %aid_find_op_mod ]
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
  %s_cdot_a = load i32, ptr @g_sym_cdot, align 4
  %is_cdot_s = icmp eq i32 %csym, %s_cdot_a
  %is_cdot_2 = icmp eq i64 %cargc, 2
  %is_cdot = and i1 %is_cdot_s, %is_cdot_2
  br i1 %is_cdot, label %act_cdot, label %act_call_cont

act_cdot:
  %cd_scb = load ptr, ptr @g_stream_cb, align 8
  store ptr null, ptr @g_stream_cb, align 8
  %cd_mid = alloca %StateList, align 8
  call ptr @rt_memset(ptr %cd_mid, i8 0, i64 24)
  %cd_a0 = load ptr, ptr %cargs, align 8
  %cd_p1 = getelementptr inbounds ptr, ptr %cargs, i64 1
  %cd_a1 = load ptr, ptr %cd_p1, align 8
  %cd_ra = call i32 @eval_action(ptr %arena, ptr %env, ptr %cd_a0, ptr %cur_partial, i32 0, ptr %cd_mid)
  store ptr %cd_scb, ptr @g_stream_cb, align 8
  %cd_aerr = icmp slt i32 %cd_ra, 0
  br i1 %cd_aerr, label %ret_err, label %act_cdot_loop_init

act_cdot_loop_init:
  %cd_sts = load ptr, ptr %cd_mid, align 8
  %p_cdcnt = getelementptr inbounds %StateList, ptr %cd_mid, i32 0, i32 1
  %cd_cnt = load i64, ptr %p_cdcnt, align 8
  br label %act_cdot_loop

act_cdot_loop:
  %cd_i = phi i64 [ 0, %act_cdot_loop_init ], [ %cd_ni, %act_cdot_next ]
  %cd_done = icmp sge i64 %cd_i, %cd_cnt
  br i1 %cd_done, label %ret_ok, label %act_cdot_step

act_cdot_step:
  %cd_sp = getelementptr inbounds ptr, ptr %cd_sts, i64 %cd_i
  %cd_mst = load ptr, ptr %cd_sp, align 8
  %cd_nxt = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  %cd_benv = alloca %Env, align 8
  call void @env_push(ptr %cd_benv, ptr %env, i32 0, ptr null, i32 0)
  %p_cdcur = getelementptr inbounds %Env, ptr %cd_benv, i32 0, i32 1
  store ptr %cd_mst, ptr %p_cdcur, align 8
  %p_cdnxt = getelementptr inbounds %Env, ptr %cd_benv, i32 0, i32 2
  store ptr %cd_nxt, ptr %p_cdnxt, align 8
  %cd_rb = call i32 @eval_action(ptr %arena, ptr %cd_benv, ptr %cd_a1, ptr %cd_nxt, i32 0, ptr %out_list)
  %cd_berr = icmp slt i32 %cd_rb, 0
  br i1 %cd_berr, label %ret_err, label %act_cdot_next

act_cdot_next:
  %cd_ni = add i64 %cd_i, 1
  br label %act_cdot_loop

act_call_cont:
  %p_acef = getelementptr inbounds %Env, ptr %env, i32 0, i32 6
  %acef = load i32, ptr %p_acef, align 4
  %ac_ns = and i32 %acef, 32
  %ac_no_sub = icmp eq i32 %ac_ns, 0
  br i1 %ac_no_sub, label %ac_fast_chk, label %ac_slow

ac_fast_chk:
  %p_acfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %acfl = load i32, ptr %p_acfl, align 4
  %acf_op = and i32 %acfl, 512
  %is_acf = icmp ne i32 %acf_op, 0
  br i1 %is_acf, label %ac_fast_op, label %ac_slow

ac_fast_op:
  %p_acf2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %acf_target = load ptr, ptr %p_acf2, align 8
  br label %ac_run

ac_slow:
  %aclk_p = alloca i32, align 4
  %acloc = call ptr @env_lookup_local(ptr %env, i32 %csym, ptr %aclk_p)
  %aclk = load i32, ptr %aclk_p, align 4
  %acl_op = icmp eq i32 %aclk, 2
  br i1 %acl_op, label %ac_run, label %ac_mod

ac_mod:
  %acovr = call ptr @eval_lookup_op_ovr(i32 %csym)
  %has_acovr = icmp ne ptr %acovr, null
  br i1 %has_acovr, label %ac_run, label %ac_mod2

ac_mod2:
  %acmod = load ptr, ptr %env, align 8
  %acmop = call ptr @module_find_op(ptr %acmod, i32 %csym)
  %has_acmop = icmp ne ptr %acmop, null
  br i1 %has_acmop, label %ac_run, label %ac_rmod

ac_rmod:
  %acrmod = call ptr @env_root_module(ptr %env)
  %ac_diff = icmp ne ptr %acmod, %acrmod
  br i1 %ac_diff, label %ac_rmod2, label %fallback_guard

ac_rmod2:
  %acrmop = call ptr @module_find_op(ptr %acrmod, i32 %csym)
  %has_acrmop = icmp ne ptr %acrmop, null
  br i1 %has_acrmop, label %ac_run, label %fallback_guard

ac_run:
  %acop = phi ptr [ %acf_target, %ac_fast_op ], [ %acloc, %ac_slow ], [ %acovr, %ac_mod ], [ %acmop, %ac_mod2 ], [ %acrmop, %ac_rmod2 ]
  %p_acfl_r = getelementptr inbounds %AstNode, ptr %acop, i32 0, i32 3
  %acfl_r = load i32, ptr %p_acfl_r, align 4
  %ac_is_rec0 = and i32 %acfl_r, 2
  %ac_is_rec = icmp ne i32 %ac_is_rec0, 0
  %ac_not_init = icmp eq i32 %is_init, 0
  %ac_chk_rstate = and i1 %ac_is_rec, %ac_not_init
  br i1 %ac_chk_rstate, label %ac_chk_no_prime, label %ac_run_go

ac_chk_no_prime:
  %p_acob_c = getelementptr inbounds %AstNode, ptr %acop, i32 0, i32 5
  %acob_c = load ptr, ptr %p_acob_c, align 8
  %ac_hp = call i32 @ast_has_prime_or_action(ptr %acob_c)
  %ac_pure = icmp eq i32 %ac_hp, 0
  br i1 %ac_pure, label %fallback_guard, label %ac_run_go

ac_run_go:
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
  %p_amrfl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %amrfl = load i32, ptr %p_amrfl, align 4
  %p_mrop64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mrop64 = load i64, ptr %p_mrop64, align 8
  %mrop = trunc i64 %mrop64 to i32
  %p_mrargs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %mrargs = load ptr, ptr %p_mrargs, align 8
  %p_mrargc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %mrargc = load i64, ptr %p_mrargc, align 8
  %amrmod = load ptr, ptr %env, align 8
  %amrroot = call ptr @env_root_module(ptr %env)
  %amr_sub_bits = and i32 %amrfl, 3
  %amr_is_sub = icmp ne i32 %amr_sub_bits, 0
  br i1 %amr_is_sub, label %amr_subexpr, label %amr_chk_inst

amr_subexpr:
  %amrs_op0 = call ptr @module_find_op(ptr %amrmod, i32 %mrs)
  %amrs_h0 = icmp ne ptr %amrs_op0, null
  br i1 %amrs_h0, label %amr_sub_go, label %amr_sub_rmod

amr_sub_rmod:
  %amrs_op1 = call ptr @module_find_op(ptr %amrroot, i32 %mrs)
  %amrs_h1 = icmp ne ptr %amrs_op1, null
  br i1 %amrs_h1, label %amr_sub_go, label %fallback_guard

amr_sub_go:
  %amrs_op = phi ptr [ %amrs_op0, %amr_subexpr ], [ %amrs_op1, %amr_sub_rmod ]
  %p_amrsb = getelementptr inbounds %AstNode, ptr %amrs_op, i32 0, i32 5
  %amrs_body = load ptr, ptr %p_amrsb, align 8
  %amr_is_col = and i32 %amrfl, 2
  %amr_col = icmp ne i32 %amr_is_col, 0
  br i1 %amr_col, label %amr_sub_run_body, label %amr_sub_nth

amr_sub_run_body:
  %r_amrsc = call i32 @eval_action(ptr %arena, ptr %env, ptr %amrs_body, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_amrsc

amr_sub_nth:
  %amrs_nth = call ptr @eval_subexpr_nth(ptr %amrs_body, i64 %mrop64)
  %amrs_ok = icmp ne ptr %amrs_nth, null
  br i1 %amrs_ok, label %amr_sub_run_nth, label %fallback_guard

amr_sub_run_nth:
  %r_amrsn = call i32 @eval_action(ptr %arena, ptr %env, ptr %amrs_nth, ptr %cur_partial, i32 %is_init, ptr %out_list)
  ret i32 %r_amrsn

amr_chk_inst:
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

; --- <<A>>_v / [A]_v in Action Mode (e.g., ENABLED <<A>>_v for WF/SF fairness) ---
act_stutter:
  %p_astop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %astop = load i32, ptr %p_astop, align 4
  %p_asta = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %asta = load ptr, ptr %p_asta, align 8
  %p_astv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %astv = load ptr, ptr %p_astv, align 8
  %as_list = alloca %StateList, align 8
  call ptr @rt_memset(ptr %as_list, i8 0, i64 24)
  %as_a_clone = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  %as_a_env = alloca %Env, align 8
  call ptr @rt_memcpy(ptr %as_a_env, ptr %env, i64 48)
  %p_as_anxt = getelementptr inbounds %Env, ptr %as_a_env, i32 0, i32 2
  store ptr %as_a_clone, ptr %p_as_anxt, align 8
  %as_r = call i32 @eval_action(ptr %arena, ptr %as_a_env, ptr %asta, ptr %as_a_clone, i32 %is_init, ptr %as_list)
  %as_err = icmp slt i32 %as_r, 0
  br i1 %as_err, label %ret_err, label %as_filter

as_filter:
  %as_is_ang = icmp ne i32 %astop, 0
  %p_aslen = getelementptr inbounds %StateList, ptr %as_list, i32 0, i32 1
  %aslen = load i64, ptr %p_aslen, align 8
  %as_ang_empty = icmp eq i64 %aslen, 0
  %as_skip_v = and i1 %as_is_ang, %as_ang_empty
  br i1 %as_skip_v, label %ret_ok, label %as_eval_v

as_eval_v:
  %asitems = load ptr, ptr %as_list, align 8
  %as_vcur = call ptr @eval_expr(ptr %arena, ptr %env, ptr %astv)
  %as_vc_null = icmp eq ptr %as_vcur, null
  br i1 %as_vc_null, label %ret_err, label %as_filter_ok

as_filter_ok:
  %as_env = alloca %Env, align 8
  br label %as_loop

as_loop:
  %asi = phi i64 [ 0, %as_filter_ok ], [ %asni, %as_next ]
  %asdone = icmp sge i64 %asi, %aslen
  br i1 %asdone, label %as_maybe_stutter, label %as_body

as_maybe_stutter:
  ; For [A]_v (astop == 0), also emit the stuttering branch UNCHANGED v
  br i1 %as_is_ang, label %ret_ok, label %as_do_stutter

as_do_stutter:
  %as_st_clone = call ptr @state_clone(ptr %arena, ptr %cur_partial)
  %as_st_rc = call i32 @eval_unchanged_target(ptr %arena, ptr %env, ptr %astv, ptr %as_st_clone)
  %as_st_err = icmp slt i32 %as_st_rc, 0
  br i1 %as_st_err, label %ret_err, label %as_st_chk_ok

as_st_chk_ok:
  %as_st_ok = icmp eq i32 %as_st_rc, 1
  br i1 %as_st_ok, label %as_emit_stut, label %ret_ok

as_emit_stut:
  %as_es_rc = call i32 @eval_emit_or_push(ptr %arena, ptr %out_list, ptr %as_st_clone, i32 %line)
  ret i32 %as_es_rc

as_body:
  %ass = getelementptr inbounds ptr, ptr %asitems, i64 %asi
  %asst = load ptr, ptr %ass, align 8
  br i1 %as_is_ang, label %as_chk_chg, label %as_emit

as_chk_chg:
  call ptr @rt_memcpy(ptr %as_env, ptr %env, i64 48)
  %p_asn = getelementptr inbounds %Env, ptr %as_env, i32 0, i32 2
  store ptr %asst, ptr %p_asn, align 8
  %as_penv = alloca %Env, align 8
  call void @env_push(ptr %as_penv, ptr %as_env, i32 0, ptr null, i32 1)
  %as_vnxt = call ptr @eval_expr(ptr %arena, ptr %as_penv, ptr %astv)
  %as_vn_null = icmp eq ptr %as_vnxt, null
  br i1 %as_vn_null, label %ret_err, label %as_cmp

as_cmp:
  %as_eq = call i32 @eval_val_eq_force(ptr %arena, ptr %as_vcur, ptr %as_vnxt, i32 %line)
  %as_cmp_err = icmp slt i32 %as_eq, 0
  br i1 %as_cmp_err, label %ret_err, label %as_cmp_ok

as_cmp_ok:
  %as_diff = icmp eq i32 %as_eq, 0
  br i1 %as_diff, label %as_emit, label %as_next

as_emit:
  %as_er = call i32 @eval_emit_or_push(ptr %arena, ptr %out_list, ptr %asst, i32 %line)
  %as_eerr = icmp slt i32 %as_er, 0
  br i1 %as_eerr, label %ret_err, label %as_next

as_next:
  %asni = add i64 %asi, 1
  br label %as_loop

; --- Fallback: Pure Boolean Guard ---
fallback_guard:
  %gb = call i32 @eval_bool(ptr %arena, ptr %env, ptr %node)
  %gerr = icmp slt i32 %gb, 0
  br i1 %gerr, label %ret_err, label %g_chk

g_chk:
  %gt = icmp ne i32 %gb, 0
  br i1 %gt, label %push_cur, label %ret_ok

push_cur:
  %er_pc = call i32 @eval_emit_or_push(ptr %arena, ptr %out_list, ptr %cur_partial, i32 %line)
  ret i32 %er_pc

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
  br i1 %unass, label %v_chk_allow_unass, label %v_chk_lazy

v_chk_allow_unass:
  %allow_un = load i32, ptr @g_allow_unassigned, align 4
  %allow_ok = icmp ne i32 %allow_un, 0
  br i1 %allow_ok, label %v_next, label %err_unass

v_chk_lazy:
  %vv_tag = load i32, ptr %vv, align 4
  %p_vv_fl = getelementptr inbounds %Val, ptr %vv, i32 0, i32 1
  %vv_fl = load i32, ptr %p_vv_fl, align 4
  %vv_b24 = and i32 %vv_fl, 24
  %vv_has_b = icmp ne i32 %vv_b24, 0
  %vv_t9 = icmp eq i32 %vv_tag, 9
  %vv_t10 = icmp eq i32 %vv_tag, 10
  %vv_t910 = or i1 %vv_t9, %vv_t10
  %vv_need_val = or i1 %vv_has_b, %vv_t910
  br i1 %vv_need_val, label %v_force, label %v_next

v_force:
  %vv_f = call ptr @eval_force_val(ptr %arena, ptr %vv, i32 %line)
  %vv_fn = icmp eq ptr %vv_f, null
  br i1 %vv_fn, label %v_force_err, label %v_store_f

v_store_f:
  store ptr %vv_f, ptr %vslot, align 8
  br label %v_next

v_force_err:
  store i32 1, ptr @g_stream_err, align 4
  ret i32 -1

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
  call void @val_clear_cmp_err()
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
  call void @val_clear_cmp_err()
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
; Exported: @eval_next_cb(ptr %arena, ptr %mod, ptr %next_op, ptr %cur_state, ptr %cb_fn, ptr %cb_ctx) -> i64
; Zero-copy streaming next-state enumerator: invokes %cb_fn(%cb_ctx, %cand_state)
; directly on the mutable working %State (0 %StateList alloc, 0 %State cloning).
; Returns >= 0 (number of candidate successors emitted), or < 0 on eval error.
; -----------------------------------------------------------------------------
define i64 @eval_next_cb(ptr %arena, ptr %mod, ptr %next_op, ptr %cur_state, ptr %cb_fn, ptr %cb_ctx) {
entry:
  call void @val_clear_cmp_err()
  call void @eval_init_syms()
  store ptr %cb_fn, ptr @g_stream_cb, align 8
  store ptr %cb_ctx, ptr @g_stream_ctx, align 8
  store i64 0, ptr @g_stream_count, align 8
  store i32 0, ptr @g_stream_stop, align 4
  store i32 0, ptr @g_stream_err, align 4
  %p_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %nv = load i32, ptr %p_nv, align 4
  %small = icmp sle i32 %nv, 32
  br i1 %small, label %stack_st, label %arena_st

stack_st:
  %st_buf = alloca %State, align 8
  %vals_buf = alloca [32 x ptr], align 8
  %nv64 = sext i32 %nv to i64
  %vbytes = shl i64 %nv64, 3
  %has_v = icmp sgt i64 %nv64, 0
  br i1 %has_v, label %zero_vals, label %init_st

zero_vals:
  call ptr @rt_memset(ptr %vals_buf, i8 0, i64 %vbytes)
  br label %init_st

init_st:
  store ptr %vals_buf, ptr %st_buf, align 8
  %p_snv = getelementptr inbounds %State, ptr %st_buf, i32 0, i32 1
  store i32 %nv, ptr %p_snv, align 4
  %p_sd = getelementptr inbounds %State, ptr %st_buf, i32 0, i32 2
  store i32 0, ptr %p_sd, align 4
  %p_sfp = getelementptr inbounds %State, ptr %st_buf, i32 0, i32 3
  store i64 0, ptr %p_sfp, align 8
  %p_sp = getelementptr inbounds %State, ptr %st_buf, i32 0, i32 4
  store i64 -1, ptr %p_sp, align 8
  br label %run_stream

arena_st:
  %st_a = call ptr @state_new(ptr %arena, i32 %nv)
  br label %run_stream

run_stream:
  %nxt0 = phi ptr [ %st_buf, %init_st ], [ %st_a, %arena_st ]
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %mod, ptr %cur_state, ptr %nxt0)
  %ar = call i32 @eval_action(ptr %arena, ptr %env, ptr %next_op, ptr %nxt0, i32 0, ptr null)
  store ptr null, ptr @g_stream_cb, align 8
  %aerr = icmp slt i32 %ar, 0
  %serr = load i32, ptr @g_stream_err, align 4
  %has_serr = icmp ne i32 %serr, 0
  %any_err = or i1 %aerr, %has_serr
  br i1 %any_err, label %ret_err, label %ret_cnt

ret_cnt:
  %cnt = load i64, ptr @g_stream_count, align 8
  ret i64 %cnt

ret_err:
  ret i64 -1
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
    i32 41, label %walk_mod_ref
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
  %p_ob0 = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob0 = load ptr, ptr %p_ob0, align 8
  %ob0_nn = icmp ne ptr %ob0, null
  br i1 %ob0_nn, label %wi_chk2, label %maybe_init
wi_chk2:
  %cur_nxt = load ptr, ptr %out_next, align 8
  %need_nxt = icmp eq ptr %cur_nxt, null
  br i1 %need_nxt, label %wi_probe, label %wi_chk_nontemp
wi_chk_nontemp:
  ; If op->body is AST_TEMPORAL (46) or AST_STUTTER (45), never treat it as Init!
  %ob0_k = load i32, ptr %ob0, align 4
  %ob0_t = icmp eq i32 %ob0_k, 46
  %ob0_s = icmp eq i32 %ob0_k, 45
  %ob0_ts = or i1 %ob0_t, %ob0_s
  br i1 %ob0_ts, label %ret_blk, label %maybe_init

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

walk_mod_ref:
  ; Resolve M!Spec in target sub-module or INSTANCE
  %p_mrs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %mrs = load i32, ptr %p_mrs, align 4
  %p_mrop64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mrop64 = load i64, ptr %p_mrop64, align 8
  %mrop = trunc i64 %mrop64 to i32
  %mr_inst = call ptr @mod_find_instance(ptr %mod, i32 %mrs)
  %mr_hi = icmp ne ptr %mr_inst, null
  br i1 %mr_hi, label %wmr_inst, label %wmr_dir

wmr_inst:
  %p_wmi = getelementptr inbounds %AstNode, ptr %mr_inst, i32 0, i32 1
  %wmi = load i32, ptr %p_wmi, align 4
  %wtm1 = call ptr @mod_find_submod(ptr %mod, i32 %wmi)
  br label %wmr_have_mod

wmr_dir:
  %wtm2 = call ptr @mod_find_submod(ptr %mod, i32 %mrs)
  br label %wmr_have_mod

wmr_have_mod:
  %wtm = phi ptr [ %wtm1, %wmr_inst ], [ %wtm2, %wmr_dir ]
  %wtm_ok = icmp ne ptr %wtm, null
  br i1 %wtm_ok, label %wmr_find_op, label %maybe_init

wmr_find_op:
  %wop = call ptr @module_find_op(ptr %wtm, i32 %mrop)
  %wop_ok = icmp ne ptr %wop, null
  br i1 %wop_ok, label %wmr_walk, label %maybe_init

wmr_walk:
  %p_wob = getelementptr inbounds %AstNode, ptr %wop, i32 0, i32 5
  %wob = load ptr, ptr %p_wob, align 8
  call void @eval_resolve_spec_walk(ptr %wtm, ptr %wob, ptr %out_init, ptr %out_next)
  ret void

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
  call void @val_clear_cmp_err()
  call void @eval_init_syms()
  store ptr %arena, ptr @g_perm_arena, align 8
  store i64 0, ptr @g_pure_cache_cnt, align 8
  store i64 0, ptr @g_cfg_ovr_cnt, align 8
  store i64 0, ptr @g_op_ovr_cnt, align 8
  call void @eval_clear_state_cache()
  call ptr @rt_memset(ptr @g_loc_vals, i8 0, i64 8192)
  call ptr @rt_memset(ptr @g_bc_keys, i8 0, i64 8192)
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %mod, ptr null, ptr null)
  %p_ca = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 8
  %ca = load ptr, ptr %p_ca, align 8
  %p_nc = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 9
  %nc = load i64, ptr %p_nc, align 8
  ; Two-pass binding: pass 0 binds '=' constants first, pass 1 binds '<-' overrides
  br label %pass_loop

pass_loop:
  %pass = phi i32 [ 0, %entry ], [ 1, %pass_next ]
  br label %loop

loop:
  %i = phi i64 [ 0, %pass_loop ], [ %ni, %next_const ]
  %done = icmp sge i64 %i, %nc
  br i1 %done, label %pass_done, label %body

pass_done:
  %is_p0 = icmp eq i32 %pass, 0
  br i1 %is_p0, label %pass_next, label %ret_ok

pass_next:
  br label %pass_loop

body:
  %slot = getelementptr inbounds ptr, ptr %ca, i64 %i
  %subst = load ptr, ptr %slot, align 8
  %p_csym = getelementptr inbounds %AstNode, ptr %subst, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %p_fl = getelementptr inbounds %AstNode, ptr %subst, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %p_rhs = getelementptr inbounds %AstNode, ptr %subst, i32 0, i32 5
  %rhs = load ptr, ptr %p_rhs, align 8
  %is_ovr = and i32 %fl, 4
  %not_ovr = icmp eq i32 %is_ovr, 0
  %want_eq = icmp eq i32 %pass, 0
  %match_pass = icmp eq i1 %not_ovr, %want_eq
  br i1 %match_pass, label %process_item, label %next_const

process_item:
  %rk = load i32, ptr %rhs, align 4
  %r_is_id = icmp eq i32 %rk, 4
  %mk_model = and i1 %not_ovr, %r_is_id
  br i1 %mk_model, label %do_model, label %chk_op_ovr

chk_op_ovr:
  %is_ovr_id = and i1 %r_is_id, %r_is_id
  %try_op_ovr = xor i1 %not_ovr, true
  %do_try_op = and i1 %try_op_ovr, %is_ovr_id
  br i1 %do_try_op, label %lookup_op_ovr, label %do_eval

lookup_op_ovr:
  %p_osym = getelementptr inbounds %AstNode, ptr %rhs, i32 0, i32 1
  %osym = load i32, ptr %p_osym, align 4
  %found_op = call ptr @module_find_op(ptr %mod, i32 %osym)
  %has_fop = icmp ne ptr %found_op, null
  br i1 %has_fop, label %chk_fop_arity, label %do_eval

chk_fop_arity:
  %p_fop_np = getelementptr inbounds %AstNode, ptr %found_op, i32 0, i32 9
  %fop_np = load i64, ptr %p_fop_np, align 8
  %fop_param = icmp sgt i64 %fop_np, 0
  br i1 %fop_param, label %save_op_ovr, label %chk_fop_pure

chk_fop_pure:
  %old_op = call ptr @module_find_op(ptr %mod, i32 %csym)
  %is_op_target = icmp ne ptr %old_op, null
  br i1 %is_op_target, label %save_op_ovr, label %chk_fop_pure2

chk_fop_pure2:
  %p_fop_b = getelementptr inbounds %AstNode, ptr %found_op, i32 0, i32 5
  %fop_b = load ptr, ptr %p_fop_b, align 8
  %fop_is_pure = call i32 @ast_is_pure_const(ptr %mod, ptr %fop_b)
  %fop_const = icmp ne i32 %fop_is_pure, 0
  br i1 %fop_const, label %do_eval, label %save_op_ovr

save_op_ovr:
  %op_cnt = load i64, ptr @g_op_ovr_cnt, align 8
  %op_room = icmp slt i64 %op_cnt, 64
  br i1 %op_room, label %do_save_op_ovr, label %next_const

do_save_op_ovr:
  %op_sp = getelementptr inbounds [64 x i32], ptr @g_op_ovr_syms, i64 0, i64 %op_cnt
  store i32 %csym, ptr %op_sp, align 4
  %op_dp = getelementptr inbounds [64 x ptr], ptr @g_op_ovr_defs, i64 0, i64 %op_cnt
  store ptr %found_op, ptr %op_dp, align 8
  %op_ncnt = add i64 %op_cnt, 1
  store i64 %op_ncnt, ptr @g_op_ovr_cnt, align 8
  br label %next_const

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
  call void @eval_resolve_module(ptr %mod, ptr %mod)
  ret i32 0

ret_err:
  ret i32 10
}

; -----------------------------------------------------------------------------
; Load-Time Symbol & Operator Binding Resolver
; Annotates unshadowed AST_IDENT and AST_CALL nodes with direct pointers/indices:
;   flags |= 64   (AST_FLAG_RES_VAR):     int_val = var_idx
;   flags |= 128  (AST_FLAG_RES_CONST):   child2  = %Val*
;   flags |= 256  (AST_FLAG_RES_OP):      child2  = %AstNode* (0-arg AST_OP_DEF)
;   flags |= 512  (AST_FLAG_RES_CALL):    child2  = %AstNode* (AST_OP_DEF)
;   flags |= 1024 (AST_FLAG_RES_BUILTIN): int_val = builtin_id (1..25)
; -----------------------------------------------------------------------------
define internal i32 @eval_resolve_shadow_has(ptr %shadows, i64 %n, i32 %sym) {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, %n
  br i1 %done, label %ret_no, label %body

body:
  %p = getelementptr inbounds i32, ptr %shadows, i64 %i
  %s = load i32, ptr %p, align 4
  %eq = icmp eq i32 %s, %sym
  br i1 %eq, label %ret_yes, label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_yes:
  ret i32 1

ret_no:
  ret i32 0
}

define internal i64 @eval_resolve_push_bound(ptr %bnode, ptr %shadows, i64 %n) {
entry:
  %is_null = icmp eq ptr %bnode, null
  br i1 %is_null, label %ret_n, label %chk

chk:
  %p_vsyms = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 8
  %vsyms = load ptr, ptr %p_vsyms, align 8
  %p_vcnt = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 9
  %vcnt = load i64, ptr %p_vcnt, align 8
  %has_arr = icmp ne ptr %vsyms, null
  %pos_cnt = icmp sgt i64 %vcnt, 0
  %use_arr = and i1 %has_arr, %pos_cnt
  br i1 %use_arr, label %loop, label %push_single

push_single:
  %room1 = icmp slt i64 %n, 128
  br i1 %room1, label %do_single, label %ret_n

do_single:
  %p_s0 = getelementptr inbounds %AstNode, ptr %bnode, i32 0, i32 1
  %s0 = load i32, ptr %p_s0, align 4
  %dst0 = getelementptr inbounds i32, ptr %shadows, i64 %n
  store i32 %s0, ptr %dst0, align 4
  %n1 = add i64 %n, 1
  ret i64 %n1

loop:
  %i = phi i64 [ 0, %chk ], [ %ni, %next ]
  %cur_n = phi i64 [ %n, %chk ], [ %ncur, %next ]
  %done = icmp sge i64 %i, %vcnt
  br i1 %done, label %ret_cur, label %body

body:
  %room = icmp slt i64 %cur_n, 128
  br i1 %room, label %do_push, label %ret_cur

do_push:
  %sp = getelementptr inbounds i32, ptr %vsyms, i64 %i
  %sv = load i32, ptr %sp, align 4
  %dp = getelementptr inbounds i32, ptr %shadows, i64 %cur_n
  store i32 %sv, ptr %dp, align 4
  %ncur = add i64 %cur_n, 1
  br label %next

next:
  %ni = add i64 %i, 1
  br label %loop

ret_cur:
  ret i64 %cur_n

ret_n:
  ret i64 %n
}

define internal void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %node, ptr %shadows, i64 %n_sh) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_blk, label %sw

sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %rec_generic [
    i32 4,  label %res_ident
    i32 17, label %res_let
    i32 20, label %res_bound_list
    i32 21, label %res_single_bound
    i32 24, label %res_single_bound
    i32 25, label %res_bound_list
    i32 34, label %res_bound_list
    i32 40, label %res_call
    i32 42, label %res_op_def
  ]

res_ident:
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %is_sh = call i32 @eval_resolve_shadow_has(ptr %shadows, i64 %n_sh, i32 %isym)
  %sh_b = icmp ne i32 %is_sh, 0
  br i1 %sh_b, label %ri_set_local, label %ri_chk_ovr

ri_set_local:
  %p_fl_l = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_l0 = load i32, ptr %p_fl_l, align 4
  %fl_l1 = or i32 %fl_l0, 2048
  store i32 %fl_l1, ptr %p_fl_l, align 4
  ret void

ri_chk_ovr:
  %ovr = call ptr @eval_lookup_cfg_ovr(i32 %isym)
  %has_ovr = icmp ne ptr %ovr, null
  br i1 %has_ovr, label %ri_set_const, label %ri_chk_const_m

ri_chk_const_m:
  %ci1 = call i32 @module_find_const(ptr %mod, i32 %isym)
  %is_c1 = icmp sge i32 %ci1, 0
  br i1 %is_c1, label %ri_load_c1, label %ri_chk_const_r

ri_load_c1:
  %p_cv1 = getelementptr inbounds %Module, ptr %mod, i32 0, i32 6
  %cv1 = load ptr, ptr %p_cv1, align 8
  %cv1_ok = icmp ne ptr %cv1, null
  br i1 %cv1_ok, label %ri_load_c1v, label %ri_chk_const_r

ri_load_c1v:
  %ci1_64 = sext i32 %ci1 to i64
  %cs1 = getelementptr inbounds ptr, ptr %cv1, i64 %ci1_64
  %c1v = load ptr, ptr %cs1, align 8
  %c1v_ok = icmp ne ptr %c1v, null
  br i1 %c1v_ok, label %ri_set_const, label %ri_chk_const_r

ri_chk_const_r:
  %ci2 = call i32 @module_find_const(ptr %rmod, i32 %isym)
  %is_c2 = icmp sge i32 %ci2, 0
  br i1 %is_c2, label %ri_load_c2, label %ri_chk_var

ri_load_c2:
  %p_cv2 = getelementptr inbounds %Module, ptr %rmod, i32 0, i32 6
  %cv2 = load ptr, ptr %p_cv2, align 8
  %cv2_ok = icmp ne ptr %cv2, null
  br i1 %cv2_ok, label %ri_load_c2v, label %ri_chk_var

ri_load_c2v:
  %ci2_64 = sext i32 %ci2 to i64
  %cs2 = getelementptr inbounds ptr, ptr %cv2, i64 %ci2_64
  %c2v = load ptr, ptr %cs2, align 8
  %c2v_ok = icmp ne ptr %c2v, null
  br i1 %c2v_ok, label %ri_set_const, label %ri_chk_var

ri_set_const:
  %cval = phi ptr [ %ovr, %ri_chk_ovr ], [ %c1v, %ri_load_c1v ], [ %c2v, %ri_load_c2v ]
  %p_fl_c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_c0 = load i32, ptr %p_fl_c, align 4
  %fl_c1 = or i32 %fl_c0, 128
  store i32 %fl_c1, ptr %p_fl_c, align 4
  %p_c2_c = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  store ptr %cval, ptr %p_c2_c, align 8
  ret void

ri_chk_var:
  %vidx = call i32 @module_find_var(ptr %rmod, i32 %isym)
  %is_v = icmp sge i32 %vidx, 0
  br i1 %is_v, label %ri_set_var, label %ri_chk_op

ri_set_var:
  %p_fl_v = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_v0 = load i32, ptr %p_fl_v, align 4
  %fl_v1 = or i32 %fl_v0, 64
  store i32 %fl_v1, ptr %p_fl_v, align 4
  %vidx64 = sext i32 %vidx to i64
  %p_iv_v = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  store i64 %vidx64, ptr %p_iv_v, align 8
  ret void

ri_chk_op:
  %mop = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_mop = icmp ne ptr %mop, null
  br i1 %has_mop, label %ri_chk_op0, label %ret_blk

ri_chk_op0:
  %p_mnp = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 9
  %mnp = load i64, ptr %p_mnp, align 8
  %is_0 = icmp eq i64 %mnp, 0
  %p_mfl = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 3
  %mfl = load i32, ptr %p_mfl, align 4
  %mrec = and i32 %mfl, 2
  %not_rec = icmp eq i32 %mrec, 0
  %ok_op = and i1 %is_0, %not_rec
  br i1 %ok_op, label %ri_set_op, label %ret_blk

ri_set_op:
  %p_fl_o = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_o0 = load i32, ptr %p_fl_o, align 4
  %fl_o1 = or i32 %fl_o0, 256
  store i32 %fl_o1, ptr %p_fl_o, align 4
  %p_c2_o = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  store ptr %mop, ptr %p_c2_o, align 8
  ret void

res_call:
  ; First resolve all argument ASTs
  %p_ci = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ci_arr = load ptr, ptr %p_ci, align 8
  %p_cc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %cc = load i64, ptr %p_cc, align 8
  br label %rc_arg_loop

rc_arg_loop:
  %cai = phi i64 [ 0, %res_call ], [ %cani, %rc_arg_body ]
  %cadone = icmp sge i64 %cai, %cc
  br i1 %cadone, label %rc_chk_sym, label %rc_arg_body

rc_arg_body:
  %caslot = getelementptr inbounds ptr, ptr %ci_arr, i64 %cai
  %canode = load ptr, ptr %caslot, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %canode, ptr %shadows, i64 %n_sh)
  %cani = add i64 %cai, 1
  br label %rc_arg_loop

rc_chk_sym:
  %p_csym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %csym = load i32, ptr %p_csym, align 4
  %csh = call i32 @eval_resolve_shadow_has(ptr %shadows, i64 %n_sh, i32 %csym)
  %csh_b = icmp ne i32 %csh, 0
  br i1 %csh_b, label %ret_blk, label %rc_chk_mod

rc_chk_mod:
  %covr = call ptr @eval_lookup_op_ovr(i32 %csym)
  %has_covr = icmp ne ptr %covr, null
  br i1 %has_covr, label %rc_set_ovr, label %rc_chk_mod2

rc_set_ovr:
  %p_fl_ov = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_ov0 = load i32, ptr %p_fl_ov, align 4
  %fl_ov1 = or i32 %fl_ov0, 512
  store i32 %fl_ov1, ptr %p_fl_ov, align 4
  %p_c2_ov = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  store ptr %covr, ptr %p_c2_ov, align 8
  ret void

rc_chk_mod2:
  %cmop = call ptr @module_find_op(ptr %mod, i32 %csym)
  %has_cmop = icmp ne ptr %cmop, null
  br i1 %has_cmop, label %rc_set_call, label %rc_chk_bi

rc_set_call:
  %p_fl_cl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_cl0 = load i32, ptr %p_fl_cl, align 4
  %fl_cl1 = or i32 %fl_cl0, 512
  store i32 %fl_cl1, ptr %p_fl_cl, align 4
  %p_c2_cl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  store ptr %cmop, ptr %p_c2_cl, align 8
  ret void

rc_chk_bi:
  %bid = call i32 @eval_builtin_id(i32 %csym)
  %is_bi = icmp sgt i32 %bid, 0
  br i1 %is_bi, label %rc_set_bi, label %ret_blk

rc_set_bi:
  %p_fl_bi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl_bi0 = load i32, ptr %p_fl_bi, align 4
  %fl_bi1 = or i32 %fl_bi0, 1024
  store i32 %fl_bi1, ptr %p_fl_bi, align 4
  %bid64 = sext i32 %bid to i64
  %p_iv_bi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  store i64 %bid64, ptr %p_iv_bi, align 8
  ret void

res_op_def:
  ; Push param syms onto shadows, resolve child0
  %p_ops = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ops = load ptr, ptr %p_ops, align 8
  %p_opc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %opc = load i64, ptr %p_opc, align 8
  br label %op_sh_loop

op_sh_loop:
  %oi = phi i64 [ 0, %res_op_def ], [ %oni, %op_sh_push ]
  %on = phi i64 [ %n_sh, %res_op_def ], [ %onn, %op_sh_push ]
  %odone = icmp sge i64 %oi, %opc
  br i1 %odone, label %op_rec, label %op_sh_chk

op_sh_chk:
  %oroom = icmp slt i64 %on, 128
  br i1 %oroom, label %op_sh_push, label %op_rec

op_sh_push:
  %osp = getelementptr inbounds i32, ptr %ops, i64 %oi
  %osv = load i32, ptr %osp, align 4
  %odp = getelementptr inbounds i32, ptr %shadows, i64 %on
  store i32 %osv, ptr %odp, align 4
  %onn = add i64 %on, 1
  %oni = add i64 %oi, 1
  br label %op_sh_loop

op_rec:
  %p_ob = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %ob, ptr %shadows, i64 %on)
  ret void

res_let:
  ; Push all LET def names onto shadows, then resolve each def and child0 (body)
  %p_ldi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ldi = load ptr, ptr %p_ldi, align 8
  %p_ldc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ldc = load i64, ptr %p_ldc, align 8
  br label %let_sh_loop

let_sh_loop:
  %li = phi i64 [ 0, %res_let ], [ %lni, %let_sh_push ]
  %ln = phi i64 [ %n_sh, %res_let ], [ %lnn, %let_sh_push ]
  %ldone = icmp sge i64 %li, %ldc
  br i1 %ldone, label %let_res_defs, label %let_sh_chk

let_sh_chk:
  %lroom = icmp slt i64 %ln, 128
  br i1 %lroom, label %let_sh_push, label %let_res_defs

let_sh_push:
  %ldslot = getelementptr inbounds ptr, ptr %ldi, i64 %li
  %ldef = load ptr, ptr %ldslot, align 8
  %p_lsym = getelementptr inbounds %AstNode, ptr %ldef, i32 0, i32 1
  %lsym = load i32, ptr %p_lsym, align 4
  %ldp = getelementptr inbounds i32, ptr %shadows, i64 %ln
  store i32 %lsym, ptr %ldp, align 4
  %lnn = add i64 %ln, 1
  %lni = add i64 %li, 1
  br label %let_sh_loop

let_res_defs:
  %lri = phi i64 [ 0, %let_sh_loop ], [ 0, %let_sh_chk ], [ %lrni, %let_res_body ]
  %lrdone = icmp sge i64 %lri, %ldc
  br i1 %lrdone, label %let_res_in, label %let_res_body

let_res_body:
  %lrslot = getelementptr inbounds ptr, ptr %ldi, i64 %lri
  %lrdef = load ptr, ptr %lrslot, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %lrdef, ptr %shadows, i64 %ln)
  %lrni = add i64 %lri, 1
  br label %let_res_defs

let_res_in:
  %p_lbod = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %lbod = load ptr, ptr %p_lbod, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %lbod, ptr %shadows, i64 %ln)
  ret void

res_single_bound:
  ; AST_CHOOSE (21) / AST_SET_FILTER (24): child0 = AST_BOUND, child1 = pred
  %p_sb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %sb = load ptr, ptr %p_sb, align 8
  %p_sbd = getelementptr inbounds %AstNode, ptr %sb, i32 0, i32 5
  %sbd = load ptr, ptr %p_sbd, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %sbd, ptr %shadows, i64 %n_sh)
  %n_sb = call i64 @eval_resolve_push_bound(ptr %sb, ptr %shadows, i64 %n_sh)
  %p_sbp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %sbp = load ptr, ptr %p_sbp, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %sbp, ptr %shadows, i64 %n_sb)
  ret void

res_bound_list:
  ; AST_QUANT (20) / AST_SET_MAP (25) / AST_FUNC_DEF (34): items = AST_BOUND*[], child0 = body
  %p_bli = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %bli = load ptr, ptr %p_bli, align 8
  %p_blc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %blc = load i64, ptr %p_blc, align 8
  br label %bl_loop

bl_loop:
  %bi = phi i64 [ 0, %res_bound_list ], [ %bni, %bl_body ]
  %bn = phi i64 [ %n_sh, %res_bound_list ], [ %bnn, %bl_body ]
  %bdone = icmp sge i64 %bi, %blc
  br i1 %bdone, label %bl_rec_body, label %bl_body

bl_body:
  %bslot = getelementptr inbounds ptr, ptr %bli, i64 %bi
  %bnod = load ptr, ptr %bslot, align 8
  %p_bdom = getelementptr inbounds %AstNode, ptr %bnod, i32 0, i32 5
  %bdom = load ptr, ptr %p_bdom, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %bdom, ptr %shadows, i64 %bn)
  %bnn = call i64 @eval_resolve_push_bound(ptr %bnod, ptr %shadows, i64 %bn)
  %bni = add i64 %bi, 1
  br label %bl_loop

bl_rec_body:
  %p_blb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %blb = load ptr, ptr %p_blb, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %blb, ptr %shadows, i64 %bn)
  ret void

rec_generic:
  %p_gc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %gc0 = load ptr, ptr %p_gc0, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %gc0, ptr %shadows, i64 %n_sh)
  %p_gc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %gc1 = load ptr, ptr %p_gc1, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %gc1, ptr %shadows, i64 %n_sh)
  %p_gc2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %gc2 = load ptr, ptr %p_gc2, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %gc2, ptr %shadows, i64 %n_sh)
  %is_bnd = icmp eq i32 %k, 22
  br i1 %is_bnd, label %ret_blk, label %gen_items

gen_items:
  %p_gi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %gi = load ptr, ptr %p_gi, align 8
  %p_gc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %gc = load i64, ptr %p_gc, align 8
  %has_gi = icmp ne ptr %gi, null
  br i1 %has_gi, label %gi_loop, label %ret_blk

gi_loop:
  %gii = phi i64 [ 0, %gen_items ], [ %gini, %gi_body ]
  %gidone = icmp sge i64 %gii, %gc
  br i1 %gidone, label %ret_blk, label %gi_body

gi_body:
  %gislot = getelementptr inbounds ptr, ptr %gi, i64 %gii
  %ginode = load ptr, ptr %gislot, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %ginode, ptr %shadows, i64 %n_sh)
  %gini = add i64 %gii, 1
  br label %gi_loop

ret_blk:
  ret void
}

define internal void @eval_resolve_module(ptr %mod, ptr %rmod) {
entry:
  %is_null = icmp eq ptr %mod, null
  br i1 %is_null, label %ret_blk, label %ops_init

ops_init:
  %shadows = alloca [128 x i32], align 4
  %p_ops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 8
  %ops = load ptr, ptr %p_ops, align 8
  %p_nops = getelementptr inbounds %Module, ptr %mod, i32 0, i32 9
  %nops = load i64, ptr %p_nops, align 8
  br label %op_loop

op_loop:
  %i = phi i64 [ 0, %ops_init ], [ %ni, %op_next ]
  %done = icmp sge i64 %i, %nops
  br i1 %done, label %subs_init, label %op_body

op_body:
  %slot = getelementptr inbounds ptr, ptr %ops, i64 %i
  %op = load ptr, ptr %slot, align 8
  call void @eval_resolve_ast(ptr %mod, ptr %rmod, ptr %op, ptr %shadows, i64 0)
  %pa = load ptr, ptr @g_perm_arena, align 8
  %has_pa = icmp ne ptr %pa, null
  br i1 %has_pa, label %op_bc, label %op_next

op_bc:
  call void @bc_compile_ast_walk(ptr %pa, ptr %op)
  br label %op_next

op_next:
  %ni = add i64 %i, 1
  br label %op_loop

subs_init:
  %p_subs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %subs = load ptr, ptr %p_subs, align 8
  %p_nsub = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %nsub = load i64, ptr %p_nsub, align 8
  br label %sub_loop

sub_loop:
  %si = phi i64 [ 0, %subs_init ], [ %sni, %sub_body ]
  %sdone = icmp sge i64 %si, %nsub
  br i1 %sdone, label %ret_blk, label %sub_body

sub_body:
  %sslot = getelementptr inbounds ptr, ptr %subs, i64 %si
  %sub = load ptr, ptr %sslot, align 8
  call void @eval_resolve_module(ptr %sub, ptr %rmod)
  %sni = add i64 %si, 1
  br label %sub_loop

ret_blk:
  ret void
}

; =============================================================================
; Load-Time Linear Expression Bytecode Compiler & Tight Stack VM
; =============================================================================
; Opcodes:
;   0  = BC_RET
;   1  = BC_PUSH_VAL         (imm = ptrtoint %Val*)
;   2  = BC_LOAD_LOCAL       (aux = sym_id -> @g_loc_vals[sym_id])
;   3  = BC_LOAD_VAR         (aux = var_idx -> cur_state->vals[var_idx])
;   4  = BC_GET_FIELD        (aux = field_sym -> @val_record_get_sym)
;   5  = BC_FUNC_APP1        (pop key, pop fn -> @val_func_apply)
;   6  = BC_NOT              (pop b -> !b)
;   7  = BC_EQ               (pop r, pop l -> @val_eq)
;   8  = BC_NEQ              (pop r, pop l -> !@val_eq)
;   9  = BC_LT               (pop r, pop l -> l->a < r->a)
;   10 = BC_LE               (pop r, pop l -> l->a <= r->a)
;   11 = BC_GT               (pop r, pop l -> l->a > r->a)
;   12 = BC_GE               (pop r, pop l -> l->a >= r->a)
;   13 = BC_ADD              (pop r, pop l -> l->a + r->a)
;   14 = BC_SUB              (pop r, pop l -> l->a - r->a)
;   15 = BC_MUL              (pop r, pop l -> l->a * r->a)
;   16 = BC_IN               (pop s, pop e -> @val_set_contains)
;   17 = BC_NOTIN            (pop s, pop e -> !@val_set_contains)
;   18 = BC_JMP_IF_FALSE     (aux = target_pc; peek: if FALSE jump, else pop)
;   19 = BC_JMP_IF_TRUE      (aux = target_pc; peek: if TRUE jump, else pop)
;   20 = BC_LOAD_LOCAL_FIELD (aux = local_sym, imm = field_sym -> 1-op r.f)
; =============================================================================

define internal ptr @bc_table_get(ptr %node) alwaysinline {
entry:
  %h0 = ptrtoint ptr %node to i64
  %h1 = lshr i64 %h0, 6
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, 8
  br i1 %done, label %miss, label %body

body:
  %idx0 = add i64 %h1, %i
  %idx = and i64 %idx0, 1023
  %kp = getelementptr inbounds [1024 x ptr], ptr @g_bc_keys, i64 0, i64 %idx
  %k = load ptr, ptr %kp, align 8
  %eq = icmp eq ptr %k, %node
  br i1 %eq, label %hit, label %chk_empty

chk_empty:
  %emp = icmp eq ptr %k, null
  br i1 %emp, label %miss, label %next

hit:
  %vp = getelementptr inbounds [1024 x ptr], ptr @g_bc_chunks, i64 0, i64 %idx
  %v = load ptr, ptr %vp, align 8
  ret ptr %v

next:
  %ni = add i64 %i, 1
  br label %loop

miss:
  ret ptr null
}

define internal i32 @bc_table_put(ptr %node, ptr %chunk) {
entry:
  %h0 = ptrtoint ptr %node to i64
  %h1 = lshr i64 %h0, 6
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %ni, %next ]
  %done = icmp sge i64 %i, 8
  br i1 %done, label %full, label %body

body:
  %idx0 = add i64 %h1, %i
  %idx = and i64 %idx0, 1023
  %kp = getelementptr inbounds [1024 x ptr], ptr @g_bc_keys, i64 0, i64 %idx
  %k = load ptr, ptr %kp, align 8
  %emp = icmp eq ptr %k, null
  %same = icmp eq ptr %k, %node
  %ok = or i1 %emp, %same
  br i1 %ok, label %put, label %next

put:
  store ptr %node, ptr %kp, align 8
  %vp = getelementptr inbounds [1024 x ptr], ptr @g_bc_chunks, i64 0, i64 %idx
  store ptr %chunk, ptr %vp, align 8
  ret i32 1

next:
  %ni = add i64 %i, 1
  br label %loop

full:
  ret i32 0
}

define internal i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 %op, i32 %aux, i64 %imm) {
entry:
  %len = load i64, ptr %len_p, align 8
  %ok = icmp slt i64 %len, %cap
  br i1 %ok, label %do_emit, label %fail

do_emit:
  %slot = getelementptr inbounds %BcInst, ptr %buf, i64 %len
  store i32 %op, ptr %slot, align 4
  %p_aux = getelementptr inbounds %BcInst, ptr %slot, i32 0, i32 1
  store i32 %aux, ptr %p_aux, align 4
  %p_imm = getelementptr inbounds %BcInst, ptr %slot, i32 0, i32 2
  store i64 %imm, ptr %p_imm, align 8
  %nlen = add i64 %len, 1
  store i64 %nlen, ptr %len_p, align 8
  ret i32 1

fail:
  ret i32 0
}

; Returns 1 if node compiled cleanly into buf[0..cap-1], else 0.
define internal i32 @bc_compile_expr(ptr %arena, ptr %node, ptr %buf, ptr %len_p, i64 %cap) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %fail, label %sw

sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %fail [
    i32 1,  label %c_int
    i32 2,  label %c_bool
    i32 3,  label %c_str
    i32 7,  label %c_model
    i32 4,  label %c_ident
    i32 33, label %c_field
    i32 36, label %c_func_app
    i32 10, label %c_unary
    i32 11, label %c_binary
    i32 12, label %c_and_list
    i32 13, label %c_or_list
    i32 20, label %c_quant
  ]

c_int:
  %p_iv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %iv = load i64, ptr %p_iv, align 8
  %iv_lo = icmp slt i64 %iv, -2147483648
  %iv_hi = icmp sgt i64 %iv, 2147483647
  %iv_ovf = or i1 %iv_lo, %iv_hi
  br i1 %iv_ovf, label %fail, label %c_int_ok

c_int_ok:
  %vi = call ptr @val_make_int(ptr %arena, i64 %iv)
  %vi_i = ptrtoint ptr %vi to i64
  %ri = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 1, i32 0, i64 %vi_i)
  ret i32 %ri

c_bool:
  %p_bv = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %bv = load i64, ptr %p_bv, align 8
  %vb = call ptr @val_make_bool(ptr %arena, i64 %bv)
  %vb_i = ptrtoint ptr %vb to i64
  %rb = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 1, i32 0, i64 %vb_i)
  ret i32 %rb

c_str:
  %p_ss = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ss = load i32, ptr %p_ss, align 4
  %vs = call ptr @val_make_str(ptr %arena, i32 %ss)
  %vs_i = ptrtoint ptr %vs to i64
  %rs = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 1, i32 0, i64 %vs_i)
  ret i32 %rs

c_model:
  %p_ms = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %ms = load i32, ptr %p_ms, align 4
  %vm = call ptr @val_make_model(ptr %arena, i32 %ms)
  %vm_i = ptrtoint ptr %vm to i64
  %rm = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 1, i32 0, i64 %vm_i)
  ret i32 %rm

c_ident:
  %p_fl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %is_c = and i32 %fl, 128
  %cb = icmp ne i32 %is_c, 0
  br i1 %cb, label %ci_const, label %ci_chk_var

ci_const:
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %cv = load ptr, ptr %p_c2, align 8
  %cv_i = ptrtoint ptr %cv to i64
  %rc = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 1, i32 0, i64 %cv_i)
  ret i32 %rc

ci_chk_var:
  %is_v = and i32 %fl, 64
  %vb2 = icmp ne i32 %is_v, 0
  br i1 %vb2, label %ci_var, label %ci_chk_loc

ci_var:
  %p_vidx = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %vidx64 = load i64, ptr %p_vidx, align 8
  %vidx32 = trunc i64 %vidx64 to i32
  %rv = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 3, i32 %vidx32, i64 0)
  ret i32 %rv

ci_chk_loc:
  %is_l = and i32 %fl, 2048
  %lb = icmp ne i32 %is_l, 0
  br i1 %lb, label %ci_loc, label %fail

ci_loc:
  %p_lsym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %lsym = load i32, ptr %p_lsym, align 4
  %l_ok1 = icmp sgt i32 %lsym, 0
  %l_ok2 = icmp slt i32 %lsym, 1024
  %l_ok = and i1 %l_ok1, %l_ok2
  br i1 %l_ok, label %ci_loc_emit, label %fail

ci_loc_emit:
  %rl = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 2, i32 %lsym, i64 0)
  ret i32 %rl

c_field:
  %p_fc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %fc0 = load ptr, ptr %p_fc0, align 8
  %p_fsym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %fsym = load i32, ptr %p_fsym, align 4
  ; Superinstruction BC_LOAD_LOCAL_FIELD (20) when fc0 is local AST_IDENT
  %fc0k = load i32, ptr %fc0, align 4
  %fc0_id = icmp eq i32 %fc0k, 4
  br i1 %fc0_id, label %cf_chk_super, label %cf_norm

cf_chk_super:
  %p_fc0fl = getelementptr inbounds %AstNode, ptr %fc0, i32 0, i32 3
  %fc0fl = load i32, ptr %p_fc0fl, align 4
  %fc0_l = and i32 %fc0fl, 2048
  %fc0_lb = icmp ne i32 %fc0_l, 0
  br i1 %fc0_lb, label %cf_super_sym, label %cf_norm

cf_super_sym:
  %p_fc0s = getelementptr inbounds %AstNode, ptr %fc0, i32 0, i32 1
  %fc0s = load i32, ptr %p_fc0s, align 4
  %fs_ok1 = icmp sgt i32 %fc0s, 0
  %fs_ok2 = icmp slt i32 %fc0s, 1024
  %fs_ok = and i1 %fs_ok1, %fs_ok2
  br i1 %fs_ok, label %cf_emit_super, label %cf_norm

cf_emit_super:
  %fsym64 = zext i32 %fsym to i64
  %rsup = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 20, i32 %fc0s, i64 %fsym64)
  ret i32 %rsup

cf_norm:
  %r_f0 = call i32 @bc_compile_expr(ptr %arena, ptr %fc0, ptr %buf, ptr %len_p, i64 %cap)
  %f0_ok = icmp ne i32 %r_f0, 0
  br i1 %f0_ok, label %cf_emit, label %fail

cf_emit:
  %r_fe = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 4, i32 %fsym, i64 0)
  ret i32 %r_fe

c_func_app:
  %p_fac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %fac = load i64, ptr %p_fac, align 8
  %is_1 = icmp eq i64 %fac, 1
  br i1 %is_1, label %cfa_1, label %fail

cfa_1:
  %p_faf = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %faf = load ptr, ptr %p_faf, align 8
  %r_fa0 = call i32 @bc_compile_expr(ptr %arena, ptr %faf, ptr %buf, ptr %len_p, i64 %cap)
  %fa0_ok = icmp ne i32 %r_fa0, 0
  br i1 %fa0_ok, label %cfa_arg, label %fail

cfa_arg:
  %p_fai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %fai = load ptr, ptr %p_fai, align 8
  %fa_a0 = load ptr, ptr %fai, align 8
  %r_fa1 = call i32 @bc_compile_expr(ptr %arena, ptr %fa_a0, ptr %buf, ptr %len_p, i64 %cap)
  %fa1_ok = icmp ne i32 %r_fa1, 0
  br i1 %fa1_ok, label %cfa_emit, label %fail

cfa_emit:
  %r_fae = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 5, i32 0, i64 0)
  ret i32 %r_fae

c_unary:
  %p_uop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %uop = load i32, ptr %p_uop, align 4
  %is_not = icmp eq i32 %uop, 1
  br i1 %is_not, label %cu_not, label %fail

cu_not:
  %p_uc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %uc0 = load ptr, ptr %p_uc0, align 8
  %r_u0 = call i32 @bc_compile_expr(ptr %arena, ptr %uc0, ptr %buf, ptr %len_p, i64 %cap)
  %u0_ok = icmp ne i32 %r_u0, 0
  br i1 %u0_ok, label %cu_emit, label %fail

cu_emit:
  %r_ue = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 6, i32 0, i64 0)
  ret i32 %r_ue

c_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  ; Short-circuit AND (1) / OR (2)
  %is_and = icmp eq i32 %bop, 1
  br i1 %is_and, label %cb_sc, label %cb_chk_or

cb_chk_or:
  %is_or = icmp eq i32 %bop, 2
  br i1 %is_or, label %cb_sc, label %cb_map_op

cb_sc:
  %sc_op = select i1 %is_and, i32 18, i32 19
  %r_sc0 = call i32 @bc_compile_expr(ptr %arena, ptr %bc0, ptr %buf, ptr %len_p, i64 %cap)
  %sc0_ok = icmp ne i32 %r_sc0, 0
  br i1 %sc0_ok, label %cb_sc_jmp, label %fail

cb_sc_jmp:
  %jpc = load i64, ptr %len_p, align 8
  %r_j = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 %sc_op, i32 0, i64 0)
  %j_ok = icmp ne i32 %r_j, 0
  br i1 %j_ok, label %cb_sc_rhs, label %fail

cb_sc_rhs:
  %r_sc1 = call i32 @bc_compile_expr(ptr %arena, ptr %bc1, ptr %buf, ptr %len_p, i64 %cap)
  %sc1_ok = icmp ne i32 %r_sc1, 0
  br i1 %sc1_ok, label %cb_sc_patch, label %fail

cb_sc_patch:
  %end_pc = load i64, ptr %len_p, align 8
  %end_pc32 = trunc i64 %end_pc to i32
  %jslot = getelementptr inbounds %BcInst, ptr %buf, i64 %jpc
  %p_jaux = getelementptr inbounds %BcInst, ptr %jslot, i32 0, i32 1
  store i32 %end_pc32, ptr %p_jaux, align 4
  ret i32 1

cb_map_op:
  switch i32 %bop, label %fail [
    i32 5,  label %m_eq
    i32 6,  label %m_neq
    i32 7,  label %m_lt
    i32 8,  label %m_le
    i32 9,  label %m_gt
    i32 10, label %m_ge
    i32 11, label %m_add
    i32 12, label %m_sub
    i32 13, label %m_mul
    i32 18, label %m_in
    i32 19, label %m_notin
  ]
m_eq:    br label %cb_emit_bin
m_neq:   br label %cb_emit_bin
m_lt:    br label %cb_emit_bin
m_le:    br label %cb_emit_bin
m_gt:    br label %cb_emit_bin
m_ge:    br label %cb_emit_bin
m_add:   br label %cb_emit_bin
m_sub:   br label %cb_emit_bin
m_mul:   br label %cb_emit_bin
m_in:    br label %cb_emit_bin
m_notin: br label %cb_emit_bin

cb_emit_bin:
  %bc_op = phi i32 [ 7, %m_eq ], [ 8, %m_neq ], [ 9, %m_lt ], [ 10, %m_le ], [ 11, %m_gt ], [ 12, %m_ge ], [ 13, %m_add ], [ 14, %m_sub ], [ 15, %m_mul ], [ 16, %m_in ], [ 17, %m_notin ]
  %r_b0 = call i32 @bc_compile_expr(ptr %arena, ptr %bc0, ptr %buf, ptr %len_p, i64 %cap)
  %b0_ok = icmp ne i32 %r_b0, 0
  br i1 %b0_ok, label %cb_rhs, label %fail

cb_rhs:
  %r_b1 = call i32 @bc_compile_expr(ptr %arena, ptr %bc1, ptr %buf, ptr %len_p, i64 %cap)
  %b1_ok = icmp ne i32 %r_b1, 0
  br i1 %b1_ok, label %cb_do_emit, label %fail

cb_do_emit:
  %r_be = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 %bc_op, i32 0, i64 0)
  ret i32 %r_be

c_and_list:
  br label %c_jlist

c_or_list:
  br label %c_jlist

c_jlist:
  %jl_op = phi i32 [ 18, %c_and_list ], [ 19, %c_or_list ]
  %p_jli = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %jli = load ptr, ptr %p_jli, align 8
  %p_jlc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %jlc = load i64, ptr %p_jlc, align 8
  %jl_ok1 = icmp sgt i64 %jlc, 0
  %jl_ok2 = icmp sle i64 %jlc, 16
  %jl_ok = and i1 %jl_ok1, %jl_ok2
  br i1 %jl_ok, label %jl_prep, label %fail

jl_prep:
  %jpcs = alloca [16 x i64], align 8
  %last_i = sub i64 %jlc, 1
  br label %jl_loop

jl_loop:
  %ji = phi i64 [ 0, %jl_prep ], [ %jni, %jl_next ]
  %jdone = icmp sge i64 %ji, %jlc
  br i1 %jdone, label %jl_patch_init, label %jl_body

jl_body:
  %jitem_s = getelementptr inbounds ptr, ptr %jli, i64 %ji
  %jitem = load ptr, ptr %jitem_s, align 8
  %r_ji = call i32 @bc_compile_expr(ptr %arena, ptr %jitem, ptr %buf, ptr %len_p, i64 %cap)
  %ji_ok = icmp ne i32 %r_ji, 0
  br i1 %ji_ok, label %jl_maybe_jmp, label %fail

jl_maybe_jmp:
  %is_last = icmp eq i64 %ji, %last_i
  br i1 %is_last, label %jl_next, label %jl_emit_jmp

jl_emit_jmp:
  %cur_jpc = load i64, ptr %len_p, align 8
  %jpc_slot = getelementptr inbounds [16 x i64], ptr %jpcs, i64 0, i64 %ji
  store i64 %cur_jpc, ptr %jpc_slot, align 8
  %r_jj = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 %jl_op, i32 0, i64 0)
  %jj_ok = icmp ne i32 %r_jj, 0
  br i1 %jj_ok, label %jl_next, label %fail

jl_next:
  %jni = add i64 %ji, 1
  br label %jl_loop

jl_patch_init:
  %jl_end = load i64, ptr %len_p, align 8
  %jl_end32 = trunc i64 %jl_end to i32
  br label %jl_patch_loop

jl_patch_loop:
  %pi = phi i64 [ 0, %jl_patch_init ], [ %pni, %jl_patch_body ]
  %pdone = icmp sge i64 %pi, %last_i
  br i1 %pdone, label %ret_ok, label %jl_patch_body

jl_patch_body:
  %pslot = getelementptr inbounds [16 x i64], ptr %jpcs, i64 0, i64 %pi
  %pc_val = load i64, ptr %pslot, align 8
  %inst_p = getelementptr inbounds %BcInst, ptr %buf, i64 %pc_val
  %p_iaux = getelementptr inbounds %BcInst, ptr %inst_p, i32 0, i32 1
  store i32 %jl_end32, ptr %p_iaux, align 4
  %pni = add i64 %pi, 1
  br label %jl_patch_loop

c_quant:
  ; Compile single non-tuple bound AST_QUANT (\A / \E) into domain + BC_FORALL(21)/BC_EXISTS(22) sub-chunk
  %p_qcnt = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %qcnt = load i64, ptr %p_qcnt, align 8
  %q_is_1 = icmp eq i64 %qcnt, 1
  br i1 %q_is_1, label %cq_chk_b, label %fail

cq_chk_b:
  %p_qb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %qb = load ptr, ptr %p_qb, align 8
  %qb0 = load ptr, ptr %qb, align 8
  %p_qbf = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 3
  %qbf = load i32, ptr %p_qbf, align 4
  %qb_t = and i32 %qbf, 8
  %qb_nt = icmp eq i32 %qb_t, 0
  %p_qbc = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 9
  %qbc = load i64, ptr %p_qbc, align 8
  %qb_s = icmp sle i64 %qbc, 1
  %p_qbs = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 1
  %qbs = load i32, ptr %p_qbs, align 4
  %qbs_ok1 = icmp sgt i32 %qbs, 0
  %qbs_ok2 = icmp slt i32 %qbs, 1024
  %qbs_ok = and i1 %qbs_ok1, %qbs_ok2
  %qb_ok1 = and i1 %qb_nt, %qb_s
  %qb_ok = and i1 %qb_ok1, %qbs_ok
  br i1 %qb_ok, label %cq_dom, label %fail

cq_dom:
  %p_qdom = getelementptr inbounds %AstNode, ptr %qb0, i32 0, i32 5
  %qdom = load ptr, ptr %p_qdom, align 8
  %r_qd = call i32 @bc_compile_expr(ptr %arena, ptr %qdom, ptr %buf, ptr %len_p, i64 %cap)
  %qd_ok = icmp ne i32 %r_qd, 0
  br i1 %qd_ok, label %cq_body, label %fail

cq_body:
  %p_qbody = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qbody = load ptr, ptr %p_qbody, align 8
  %sub_tmp = alloca [64 x %BcInst], align 8
  %sub_len_p = alloca i64, align 8
  store i64 0, ptr %sub_len_p, align 8
  %r_sb = call i32 @bc_compile_expr(ptr %arena, ptr %qbody, ptr %sub_tmp, ptr %sub_len_p, i64 63)
  %sb_ok = icmp ne i32 %r_sb, 0
  br i1 %sb_ok, label %cq_emit_sub, label %fail

cq_emit_sub:
  %r_sret = call i32 @bc_emit(ptr %sub_tmp, ptr %sub_len_p, i64 64, i32 0, i32 0, i64 0)
  %sr_ok = icmp ne i32 %r_sret, 0
  br i1 %sr_ok, label %cq_alloc_sub, label %fail

cq_alloc_sub:
  %slen = load i64, ptr %sub_len_p, align 8
  %sbytes = shl i64 %slen, 4
  %schunk = call ptr @arena_alloc(ptr %arena, i64 %sbytes)
  call ptr @rt_memcpy(ptr %schunk, ptr %sub_tmp, i64 %sbytes)
  %schunk_i = ptrtoint ptr %schunk to i64
  %p_qop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %qop = load i32, ptr %p_qop, align 4
  %q_is_fa = icmp eq i32 %qop, 1
  %q_bc_op = select i1 %q_is_fa, i32 21, i32 22
  %r_qe = call i32 @bc_emit(ptr %buf, ptr %len_p, i64 %cap, i32 %q_bc_op, i32 %qbs, i64 %schunk_i)
  ret i32 %r_qe

ret_ok:
  ret i32 1

fail:
  ret i32 0
}

define internal void @bc_try_compile_node(ptr %arena, ptr %node) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_blk, label %chk_already

chk_already:
  %p_fl = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 3
  %fl = load i32, ptr %p_fl, align 4
  %has = and i32 %fl, 4096
  %is_has = icmp ne i32 %has, 0
  br i1 %is_has, label %ret_blk, label %try_it

try_it:
  %tmp = alloca [64 x %BcInst], align 8
  %len_p = alloca i64, align 8
  store i64 0, ptr %len_p, align 8
  %ok = call i32 @bc_compile_expr(ptr %arena, ptr %node, ptr %tmp, ptr %len_p, i64 63)
  %is_ok = icmp ne i32 %ok, 0
  br i1 %is_ok, label %emit_ret, label %ret_blk

emit_ret:
  %r_ret = call i32 @bc_emit(ptr %tmp, ptr %len_p, i64 64, i32 0, i32 0, i64 0)
  %r_ok = icmp ne i32 %r_ret, 0
  br i1 %r_ok, label %alloc_chunk, label %ret_blk

alloc_chunk:
  %len = load i64, ptr %len_p, align 8
  %bytes = shl i64 %len, 4
  %chunk = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  call ptr @rt_memcpy(ptr %chunk, ptr %tmp, i64 %bytes)
  %put_ok = call i32 @bc_table_put(ptr %node, ptr %chunk)
  %p_ok = icmp ne i32 %put_ok, 0
  br i1 %p_ok, label %set_flag, label %ret_blk

set_flag:
  %fl1 = or i32 %fl, 4096
  store i32 %fl1, ptr %p_fl, align 4
  br label %ret_blk

ret_blk:
  ret void
}

define internal void @bc_compile_ast_walk(ptr %arena, ptr %node) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_blk, label %sw

sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %walk_children [
    i32 1,  label %ret_blk
    i32 2,  label %ret_blk
    i32 3,  label %ret_blk
    i32 4,  label %ret_blk
    i32 7,  label %ret_blk
    i32 14, label %w_if
    i32 20, label %w_quant
    i32 21, label %w_filter_choose
    i32 24, label %w_filter_choose
    i32 12, label %w_and_list
    i32 11, label %w_binary
    i32 40, label %w_items_only
  ]

w_if:
  %p_ifc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %ifc = load ptr, ptr %p_ifc, align 8
  call void @bc_try_compile_node(ptr %arena, ptr %ifc)
  br label %walk_children

w_quant:
  call void @bc_try_compile_node(ptr %arena, ptr %node)
  %p_qb = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %qb = load ptr, ptr %p_qb, align 8
  call void @bc_try_compile_node(ptr %arena, ptr %qb)
  br label %walk_children

w_filter_choose:
  %p_fp = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %fp = load ptr, ptr %p_fp, align 8
  call void @bc_try_compile_node(ptr %arena, ptr %fp)
  br label %walk_children

w_and_list:
  %p_ali = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ali = load ptr, ptr %p_ali, align 8
  %p_alc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %alc = load i64, ptr %p_alc, align 8
  br label %wal_loop

wal_loop:
  %ai = phi i64 [ 0, %w_and_list ], [ %ani, %wal_body ]
  %adone = icmp sge i64 %ai, %alc
  br i1 %adone, label %ret_blk, label %wal_body

wal_body:
  %aslot = getelementptr inbounds ptr, ptr %ali, i64 %ai
  %aitem = load ptr, ptr %aslot, align 8
  call void @bc_try_compile_node(ptr %arena, ptr %aitem)
  call void @bc_compile_ast_walk(ptr %arena, ptr %aitem)
  %ani = add i64 %ai, 1
  br label %wal_loop

w_binary:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %is_and = icmp eq i32 %bop, 1
  br i1 %is_and, label %wb_and, label %walk_children

wb_and:
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  call void @bc_try_compile_node(ptr %arena, ptr %bc0)
  br label %walk_children

walk_children:
  %p_c0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %c0 = load ptr, ptr %p_c0, align 8
  call void @bc_compile_ast_walk(ptr %arena, ptr %c0)
  %p_c1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %c1 = load ptr, ptr %p_c1, align 8
  call void @bc_compile_ast_walk(ptr %arena, ptr %c1)
  %p_c2 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 7
  %c2 = load ptr, ptr %p_c2, align 8
  call void @bc_compile_ast_walk(ptr %arena, ptr %c2)
  %is_bnd = icmp eq i32 %k, 22
  %is_opd = icmp eq i32 %k, 42
  %skip_i = or i1 %is_bnd, %is_opd
  br i1 %skip_i, label %ret_blk, label %w_items_only

w_items_only:
  %p_gi = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %gi = load ptr, ptr %p_gi, align 8
  %p_gc = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %gc = load i64, ptr %p_gc, align 8
  %has_gi = icmp ne ptr %gi, null
  br i1 %has_gi, label %wgi_loop, label %ret_blk

wgi_loop:
  %gi_i = phi i64 [ 0, %w_items_only ], [ %gi_ni, %wgi_body ]
  %gi_done = icmp sge i64 %gi_i, %gc
  br i1 %gi_done, label %ret_blk, label %wgi_body

wgi_body:
  %gi_s = getelementptr inbounds ptr, ptr %gi, i64 %gi_i
  %gi_n = load ptr, ptr %gi_s, align 8
  call void @bc_compile_ast_walk(ptr %arena, ptr %gi_n)
  %gi_ni = add i64 %gi_i, 1
  br label %wgi_loop

ret_blk:
  ret void
}

; Tight Stack VM for compiled boolean predicates.
; Returns 1 (TRUE), 0 (FALSE), or -2 (bail-out to @eval_expr).
define internal i32 @bc_eval_bool(ptr %arena, ptr %cur_state, ptr %chunk) {
entry:
  %stk = alloca [32 x ptr], align 8
  %st_vals = load ptr, ptr %cur_state, align 8
  br label %dispatch

dispatch:
  %pc = phi i64 [ 0, %entry ], [ %npc, %next_pc ], [ %tpc, %do_jmp ]
  %sp = phi i64 [ 0, %entry ], [ %nsp, %next_pc ], [ %sp, %do_jmp ]
  %inst = getelementptr inbounds %BcInst, ptr %chunk, i64 %pc
  %op = load i32, ptr %inst, align 4
  %p_aux = getelementptr inbounds %BcInst, ptr %inst, i32 0, i32 1
  %aux = load i32, ptr %p_aux, align 4
  %p_imm = getelementptr inbounds %BcInst, ptr %inst, i32 0, i32 2
  %imm = load i64, ptr %p_imm, align 8
  %pc1 = add i64 %pc, 1
  switch i32 %op, label %bail [
    i32 0,  label %op_ret
    i32 1,  label %op_push_val
    i32 2,  label %op_load_local
    i32 3,  label %op_load_var
    i32 4,  label %op_get_field
    i32 5,  label %op_func_app1
    i32 6,  label %op_not
    i32 7,  label %op_eq
    i32 8,  label %op_neq
    i32 9,  label %op_lt
    i32 10, label %op_le
    i32 11, label %op_gt
    i32 12, label %op_ge
    i32 13, label %op_add
    i32 14, label %op_sub
    i32 15, label %op_mul
    i32 16, label %op_in
    i32 17, label %op_notin
    i32 18, label %op_jmp_false
    i32 19, label %op_jmp_true
    i32 20, label %op_load_local_field
    i32 21, label %op_quant
    i32 22, label %op_quant
  ]

op_ret:
  %sp_m1 = sub i64 %sp, 1
  %top_s = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sp_m1
  %top_v = load ptr, ptr %top_s, align 8
  %top_t = load i32, ptr %top_v, align 4
  %top_is_b = icmp eq i32 %top_t, 0
  br i1 %top_is_b, label %ret_bool, label %bail

ret_bool:
  %p_ta = getelementptr inbounds %Val, ptr %top_v, i32 0, i32 3
  %ta = load i64, ptr %p_ta, align 8
  %tb = icmp ne i64 %ta, 0
  %tr = zext i1 %tb to i32
  ret i32 %tr

op_push_val:
  %pv = inttoptr i64 %imm to ptr
  %ps = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sp
  store ptr %pv, ptr %ps, align 8
  %sp_p1 = add i64 %sp, 1
  br label %next_pc

op_load_local:
  %ll_ok1 = icmp sgt i32 %aux, 0
  %ll_ok2 = icmp slt i32 %aux, 1024
  %ll_ok = and i1 %ll_ok1, %ll_ok2
  br i1 %ll_ok, label %op_ll_do, label %bail

op_ll_do:
  %lidx = zext i32 %aux to i64
  %lslot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %lidx
  %lv = load ptr, ptr %lslot, align 8
  %lv_null = icmp eq ptr %lv, null
  br i1 %lv_null, label %bail, label %ll_push

ll_push:
  %lls = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sp
  store ptr %lv, ptr %lls, align 8
  %sp_ll = add i64 %sp, 1
  br label %next_pc

op_load_local_field:
  %llf_ok1 = icmp sgt i32 %aux, 0
  %llf_ok2 = icmp slt i32 %aux, 1024
  %llf_ok = and i1 %llf_ok1, %llf_ok2
  br i1 %llf_ok, label %op_llf_do, label %bail

op_llf_do:
  %lfidx = zext i32 %aux to i64
  %lfslot = getelementptr inbounds [1024 x ptr], ptr @g_loc_vals, i64 0, i64 %lfidx
  %lfrec = load ptr, ptr %lfslot, align 8
  %lfr_null = icmp eq ptr %lfrec, null
  br i1 %lfr_null, label %bail, label %llf_get

llf_get:
  %lfsym = trunc i64 %imm to i32
  %lfv = call ptr @val_record_get_sym(ptr %lfrec, i32 %lfsym)
  %lfv_null = icmp eq ptr %lfv, null
  br i1 %lfv_null, label %bail, label %llf_push

llf_push:
  %llfs = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sp
  store ptr %lfv, ptr %llfs, align 8
  %sp_llf = add i64 %sp, 1
  br label %next_pc

op_load_var:
  %vidx = zext i32 %aux to i64
  %vslot = getelementptr inbounds ptr, ptr %st_vals, i64 %vidx
  %vv = load ptr, ptr %vslot, align 8
  %vv_null = icmp eq ptr %vv, null
  br i1 %vv_null, label %bail, label %lv_push

lv_push:
  %lvs = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sp
  store ptr %vv, ptr %lvs, align 8
  %sp_lv = add i64 %sp, 1
  br label %next_pc

op_get_field:
  %gf_i = sub i64 %sp, 1
  %gf_s = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %gf_i
  %gf_rec = load ptr, ptr %gf_s, align 8
  %gf_v = call ptr @val_record_get_sym(ptr %gf_rec, i32 %aux)
  %gf_null = icmp eq ptr %gf_v, null
  br i1 %gf_null, label %bail, label %gf_st

gf_st:
  store ptr %gf_v, ptr %gf_s, align 8
  br label %next_pc

op_func_app1:
  %fa_i1 = sub i64 %sp, 1
  %fa_i0 = sub i64 %sp, 2
  %fa_sk = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %fa_i1
  %fa_sf = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %fa_i0
  %fa_k = load ptr, ptr %fa_sk, align 8
  %fa_f = load ptr, ptr %fa_sf, align 8
  %fa_v = call ptr @val_func_apply(ptr %fa_f, ptr %fa_k)
  %fa_null = icmp eq ptr %fa_v, null
  br i1 %fa_null, label %bail, label %fa_st

fa_st:
  store ptr %fa_v, ptr %fa_sf, align 8
  br label %next_pc

op_not:
  %nt_i = sub i64 %sp, 1
  %nt_s = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %nt_i
  %nt_v = load ptr, ptr %nt_s, align 8
  %nt_t = load i32, ptr %nt_v, align 4
  %nt_is_b = icmp eq i32 %nt_t, 0
  br i1 %nt_is_b, label %nt_do, label %bail

nt_do:
  %p_nta = getelementptr inbounds %Val, ptr %nt_v, i32 0, i32 3
  %nta = load i64, ptr %p_nta, align 8
  %nt_z = icmp eq i64 %nta, 0
  %nt_r = zext i1 %nt_z to i64
  %nt_res = call ptr @val_make_bool(ptr %arena, i64 %nt_r)
  store ptr %nt_res, ptr %nt_s, align 8
  br label %next_pc

op_eq:
  %eq_i1 = sub i64 %sp, 1
  %eq_i0 = sub i64 %sp, 2
  %eq_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %eq_i1
  %eq_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %eq_i0
  %eq_r = load ptr, ptr %eq_sr, align 8
  %eq_l = load ptr, ptr %eq_sl, align 8
  %eq_v = call i32 @val_eq(ptr %eq_l, ptr %eq_r)
  %eq_ce = call i32 @val_take_cmp_err()
  %eq_bad = icmp ne i32 %eq_ce, 0
  br i1 %eq_bad, label %bail, label %op_eq_ok
op_eq_ok:
  %eq_64 = sext i32 %eq_v to i64
  %eq_res = call ptr @val_make_bool(ptr %arena, i64 %eq_64)
  store ptr %eq_res, ptr %eq_sl, align 8
  br label %next_pc

op_neq:
  %nq_i1 = sub i64 %sp, 1
  %nq_i0 = sub i64 %sp, 2
  %nq_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %nq_i1
  %nq_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %nq_i0
  %nq_r = load ptr, ptr %nq_sr, align 8
  %nq_l = load ptr, ptr %nq_sl, align 8
  %nq_v = call i32 @val_eq(ptr %nq_l, ptr %nq_r)
  %nq_ce = call i32 @val_take_cmp_err()
  %nq_bad = icmp ne i32 %nq_ce, 0
  br i1 %nq_bad, label %bail, label %op_neq_ok
op_neq_ok:
  %nq_b = icmp eq i32 %nq_v, 0
  %nq_64 = zext i1 %nq_b to i64
  %nq_res = call ptr @val_make_bool(ptr %arena, i64 %nq_64)
  store ptr %nq_res, ptr %nq_sl, align 8
  br label %next_pc

op_lt:
  %lt_i1 = sub i64 %sp, 1
  %lt_i0 = sub i64 %sp, 2
  %lt_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %lt_i1
  %lt_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %lt_i0
  %lt_r = load ptr, ptr %lt_sr, align 8
  %lt_l = load ptr, ptr %lt_sl, align 8
  %lt_tl = load i32, ptr %lt_l, align 4
  %lt_tr = load i32, ptr %lt_r, align 4
  %lt_il = icmp eq i32 %lt_tl, 1
  %lt_ir = icmp eq i32 %lt_tr, 1
  %lt_ok = and i1 %lt_il, %lt_ir
  br i1 %lt_ok, label %op_lt_go, label %bail
op_lt_go:
  %p_lta = getelementptr inbounds %Val, ptr %lt_l, i32 0, i32 3
  %lta = load i64, ptr %p_lta, align 8
  %p_ltb = getelementptr inbounds %Val, ptr %lt_r, i32 0, i32 3
  %ltb = load i64, ptr %p_ltb, align 8
  %lt_c = icmp slt i64 %lta, %ltb
  %lt_64 = zext i1 %lt_c to i64
  %lt_res = call ptr @val_make_bool(ptr %arena, i64 %lt_64)
  store ptr %lt_res, ptr %lt_sl, align 8
  br label %next_pc

op_le:
  %le_i1 = sub i64 %sp, 1
  %le_i0 = sub i64 %sp, 2
  %le_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %le_i1
  %le_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %le_i0
  %le_r = load ptr, ptr %le_sr, align 8
  %le_l = load ptr, ptr %le_sl, align 8
  %le_tl = load i32, ptr %le_l, align 4
  %le_tr = load i32, ptr %le_r, align 4
  %le_il = icmp eq i32 %le_tl, 1
  %le_ir = icmp eq i32 %le_tr, 1
  %le_ok = and i1 %le_il, %le_ir
  br i1 %le_ok, label %op_le_go, label %bail
op_le_go:
  %p_lea = getelementptr inbounds %Val, ptr %le_l, i32 0, i32 3
  %lea = load i64, ptr %p_lea, align 8
  %p_leb = getelementptr inbounds %Val, ptr %le_r, i32 0, i32 3
  %leb = load i64, ptr %p_leb, align 8
  %le_c = icmp sle i64 %lea, %leb
  %le_64 = zext i1 %le_c to i64
  %le_res = call ptr @val_make_bool(ptr %arena, i64 %le_64)
  store ptr %le_res, ptr %le_sl, align 8
  br label %next_pc

op_gt:
  %gt_i1 = sub i64 %sp, 1
  %gt_i0 = sub i64 %sp, 2
  %gt_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %gt_i1
  %gt_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %gt_i0
  %gt_r = load ptr, ptr %gt_sr, align 8
  %gt_l = load ptr, ptr %gt_sl, align 8
  %gt_tl = load i32, ptr %gt_l, align 4
  %gt_tr = load i32, ptr %gt_r, align 4
  %gt_il = icmp eq i32 %gt_tl, 1
  %gt_ir = icmp eq i32 %gt_tr, 1
  %gt_ok = and i1 %gt_il, %gt_ir
  br i1 %gt_ok, label %op_gt_go, label %bail
op_gt_go:
  %p_gta = getelementptr inbounds %Val, ptr %gt_l, i32 0, i32 3
  %gta = load i64, ptr %p_gta, align 8
  %p_gtb = getelementptr inbounds %Val, ptr %gt_r, i32 0, i32 3
  %gtb = load i64, ptr %p_gtb, align 8
  %gt_c = icmp sgt i64 %gta, %gtb
  %gt_64 = zext i1 %gt_c to i64
  %gt_res = call ptr @val_make_bool(ptr %arena, i64 %gt_64)
  store ptr %gt_res, ptr %gt_sl, align 8
  br label %next_pc

op_ge:
  %ge_i1 = sub i64 %sp, 1
  %ge_i0 = sub i64 %sp, 2
  %ge_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ge_i1
  %ge_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ge_i0
  %ge_r = load ptr, ptr %ge_sr, align 8
  %ge_l = load ptr, ptr %ge_sl, align 8
  %ge_tl = load i32, ptr %ge_l, align 4
  %ge_tr = load i32, ptr %ge_r, align 4
  %ge_il = icmp eq i32 %ge_tl, 1
  %ge_ir = icmp eq i32 %ge_tr, 1
  %ge_ok = and i1 %ge_il, %ge_ir
  br i1 %ge_ok, label %op_ge_go, label %bail
op_ge_go:
  %p_gea = getelementptr inbounds %Val, ptr %ge_l, i32 0, i32 3
  %gea = load i64, ptr %p_gea, align 8
  %p_geb = getelementptr inbounds %Val, ptr %ge_r, i32 0, i32 3
  %geb = load i64, ptr %p_geb, align 8
  %ge_c = icmp sge i64 %gea, %geb
  %ge_64 = zext i1 %ge_c to i64
  %ge_res = call ptr @val_make_bool(ptr %arena, i64 %ge_64)
  store ptr %ge_res, ptr %ge_sl, align 8
  br label %next_pc

op_add:
  %ad_i1 = sub i64 %sp, 1
  %ad_i0 = sub i64 %sp, 2
  %ad_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ad_i1
  %ad_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ad_i0
  %ad_r = load ptr, ptr %ad_sr, align 8
  %ad_l = load ptr, ptr %ad_sl, align 8
  %ad_tl = load i32, ptr %ad_l, align 4
  %ad_tr = load i32, ptr %ad_r, align 4
  %ad_il = icmp eq i32 %ad_tl, 1
  %ad_ir = icmp eq i32 %ad_tr, 1
  %ad_ok = and i1 %ad_il, %ad_ir
  br i1 %ad_ok, label %op_add_go, label %bail
op_add_go:
  %p_ada = getelementptr inbounds %Val, ptr %ad_l, i32 0, i32 3
  %ada = load i64, ptr %p_ada, align 8
  %p_adb = getelementptr inbounds %Val, ptr %ad_r, i32 0, i32 3
  %adb = load i64, ptr %p_adb, align 8
  %ad_sum = add i64 %ada, %adb
  %ad_lo = icmp slt i64 %ad_sum, -2147483648
  %ad_hi = icmp sgt i64 %ad_sum, 2147483647
  %ad_ov = or i1 %ad_lo, %ad_hi
  br i1 %ad_ov, label %bail, label %op_add_ret
op_add_ret:
  %ad_res = call ptr @val_make_int(ptr %arena, i64 %ad_sum)
  store ptr %ad_res, ptr %ad_sl, align 8
  br label %next_pc

op_sub:
  %sb_i1 = sub i64 %sp, 1
  %sb_i0 = sub i64 %sp, 2
  %sb_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sb_i1
  %sb_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %sb_i0
  %sb_r = load ptr, ptr %sb_sr, align 8
  %sb_l = load ptr, ptr %sb_sl, align 8
  %sb_tl = load i32, ptr %sb_l, align 4
  %sb_tr = load i32, ptr %sb_r, align 4
  %sb_il = icmp eq i32 %sb_tl, 1
  %sb_ir = icmp eq i32 %sb_tr, 1
  %sb_ok = and i1 %sb_il, %sb_ir
  br i1 %sb_ok, label %op_sub_go, label %bail
op_sub_go:
  %p_sba = getelementptr inbounds %Val, ptr %sb_l, i32 0, i32 3
  %sba = load i64, ptr %p_sba, align 8
  %p_sbb = getelementptr inbounds %Val, ptr %sb_r, i32 0, i32 3
  %sbb = load i64, ptr %p_sbb, align 8
  %sb_dif = sub i64 %sba, %sbb
  %sb_lo = icmp slt i64 %sb_dif, -2147483648
  %sb_hi = icmp sgt i64 %sb_dif, 2147483647
  %sb_ov = or i1 %sb_lo, %sb_hi
  br i1 %sb_ov, label %bail, label %op_sub_ret
op_sub_ret:
  %sb_res = call ptr @val_make_int(ptr %arena, i64 %sb_dif)
  store ptr %sb_res, ptr %sb_sl, align 8
  br label %next_pc

op_mul:
  %ml_i1 = sub i64 %sp, 1
  %ml_i0 = sub i64 %sp, 2
  %ml_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ml_i1
  %ml_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ml_i0
  %ml_r = load ptr, ptr %ml_sr, align 8
  %ml_l = load ptr, ptr %ml_sl, align 8
  %ml_tl = load i32, ptr %ml_l, align 4
  %ml_tr = load i32, ptr %ml_r, align 4
  %ml_il = icmp eq i32 %ml_tl, 1
  %ml_ir = icmp eq i32 %ml_tr, 1
  %ml_ok = and i1 %ml_il, %ml_ir
  br i1 %ml_ok, label %op_mul_go, label %bail
op_mul_go:
  %p_mla = getelementptr inbounds %Val, ptr %ml_l, i32 0, i32 3
  %mla = load i64, ptr %p_mla, align 8
  %p_mlb = getelementptr inbounds %Val, ptr %ml_r, i32 0, i32 3
  %mlb = load i64, ptr %p_mlb, align 8
  %ml_pair = call {i64, i1} @llvm.smul.with.overflow.i64(i64 %mla, i64 %mlb)
  %ml_prd = extractvalue {i64, i1} %ml_pair, 0
  %ml_ov64 = extractvalue {i64, i1} %ml_pair, 1
  %ml_lo = icmp slt i64 %ml_prd, -2147483648
  %ml_hi = icmp sgt i64 %ml_prd, 2147483647
  %ml_ov32 = or i1 %ml_lo, %ml_hi
  %ml_ov = or i1 %ml_ov64, %ml_ov32
  br i1 %ml_ov, label %bail, label %op_mul_ret
op_mul_ret:
  %ml_res = call ptr @val_make_int(ptr %arena, i64 %ml_prd)
  store ptr %ml_res, ptr %ml_sl, align 8
  br label %next_pc

op_in:
  %in_i1 = sub i64 %sp, 1
  %in_i0 = sub i64 %sp, 2
  %in_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %in_i1
  %in_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %in_i0
  %in_s = load ptr, ptr %in_sr, align 8
  %in_e = load ptr, ptr %in_sl, align 8
  %in_st = load i32, ptr %in_s, align 4
  %in_s4 = icmp eq i32 %in_st, 4
  %in_s8 = icmp eq i32 %in_st, 8
  %in_sok = or i1 %in_s4, %in_s8
  br i1 %in_sok, label %op_in_go, label %bail
op_in_go:
  %in_v = call i32 @val_set_contains(ptr %in_s, ptr %in_e)
  %in_ce = call i32 @val_take_cmp_err()
  %in_bad = icmp ne i32 %in_ce, 0
  br i1 %in_bad, label %bail, label %op_in_ret
op_in_ret:
  %in_64 = sext i32 %in_v to i64
  %in_res = call ptr @val_make_bool(ptr %arena, i64 %in_64)
  store ptr %in_res, ptr %in_sl, align 8
  br label %next_pc

op_notin:
  %ni_i1 = sub i64 %sp, 1
  %ni_i0 = sub i64 %sp, 2
  %ni_sr = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ni_i1
  %ni_sl = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %ni_i0
  %ni_s = load ptr, ptr %ni_sr, align 8
  %ni_e = load ptr, ptr %ni_sl, align 8
  %ni_st = load i32, ptr %ni_s, align 4
  %ni_s4 = icmp eq i32 %ni_st, 4
  %ni_s8 = icmp eq i32 %ni_st, 8
  %ni_sok = or i1 %ni_s4, %ni_s8
  br i1 %ni_sok, label %op_notin_go, label %bail
op_notin_go:
  %ni_v = call i32 @val_set_contains(ptr %ni_s, ptr %ni_e)
  %ni_ce = call i32 @val_take_cmp_err()
  %ni_bad = icmp ne i32 %ni_ce, 0
  br i1 %ni_bad, label %bail, label %op_notin_ret
op_notin_ret:
  %ni_b = icmp eq i32 %ni_v, 0
  %ni_64 = zext i1 %ni_b to i64
  %ni_res = call ptr @val_make_bool(ptr %arena, i64 %ni_64)
  store ptr %ni_res, ptr %ni_sl, align 8
  br label %next_pc

op_jmp_false:
  %jf_i = sub i64 %sp, 1
  %jf_s = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %jf_i
  %jf_v = load ptr, ptr %jf_s, align 8
  %jf_t = load i32, ptr %jf_v, align 4
  %jf_is_b = icmp eq i32 %jf_t, 0
  br i1 %jf_is_b, label %op_jf_go, label %bail
op_jf_go:
  %p_jfa = getelementptr inbounds %Val, ptr %jf_v, i32 0, i32 3
  %jfa = load i64, ptr %p_jfa, align 8
  %jf_take = icmp eq i64 %jfa, 0
  br i1 %jf_take, label %do_jmp, label %next_pc

op_jmp_true:
  %jt_i = sub i64 %sp, 1
  %jt_s = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %jt_i
  %jt_v = load ptr, ptr %jt_s, align 8
  %jt_t = load i32, ptr %jt_v, align 4
  %jt_is_b = icmp eq i32 %jt_t, 0
  br i1 %jt_is_b, label %op_jt_go, label %bail
op_jt_go:
  %p_jta = getelementptr inbounds %Val, ptr %jt_v, i32 0, i32 3
  %jta = load i64, ptr %p_jta, align 8
  %jt_take = icmp ne i64 %jta, 0
  br i1 %jt_take, label %do_jmp, label %next_pc

op_quant:
  ; BC_FORALL (21) / BC_EXISTS (22): top of stack = domain set, aux = var_sym, imm = sub_chunk
  %q_is_fa = icmp eq i32 %op, 21
  %q_sp = sub i64 %sp, 1
  %q_slot = getelementptr inbounds [32 x ptr], ptr %stk, i64 0, i64 %q_sp
  %q_dom = load ptr, ptr %q_slot, align 8
  %q_sub = inttoptr i64 %imm to ptr
  %q_dtag = load i32, ptr %q_dom, align 4
  %q_is_set = icmp eq i32 %q_dtag, 4
  br i1 %q_is_set, label %q_fast_arr, label %q_mat_arr

q_fast_arr:
  %p_qdl = getelementptr inbounds %Val, ptr %q_dom, i32 0, i32 3
  %qdl1 = load i64, ptr %p_qdl, align 8
  %p_qdd = getelementptr inbounds %Val, ptr %q_dom, i32 0, i32 5
  %qdd1 = load ptr, ptr %p_qdd, align 8
  br label %q_loop_init

q_mat_arr:
  %q_lp = alloca i64, align 8
  %qdd2 = call ptr @val_set_to_array(ptr %arena, ptr %q_dom, ptr %q_lp)
  %qdl2 = load i64, ptr %q_lp, align 8
  %q_bad = icmp slt i64 %qdl2, 0
  br i1 %q_bad, label %bail, label %q_loop_init

q_loop_init:
  %q_arr = phi ptr [ %qdd1, %q_fast_arr ], [ %qdd2, %q_mat_arr ]
  %q_len = phi i64 [ %qdl1, %q_fast_arr ], [ %qdl2, %q_mat_arr ]
  %q_old = call ptr @loc_swap(i32 %aux, ptr null)
  br label %q_loop

q_loop:
  %qi = phi i64 [ 0, %q_loop_init ], [ %qni, %q_next ]
  %qdone = icmp sge i64 %qi, %q_len
  br i1 %qdone, label %q_end, label %q_body

q_body:
  %qes = getelementptr inbounds ptr, ptr %q_arr, i64 %qi
  %qel = load ptr, ptr %qes, align 8
  call void @loc_restore(i32 %aux, ptr %qel)
  %qr = call i32 @bc_eval_bool(ptr %arena, ptr %cur_state, ptr %q_sub)
  %q_bail = icmp slt i32 %qr, 0
  br i1 %q_bail, label %q_do_bail, label %q_chk

q_chk:
  br i1 %q_is_fa, label %q_chk_fa, label %q_chk_ex

q_chk_fa:
  %q_f = icmp eq i32 %qr, 0
  br i1 %q_f, label %q_sc_false, label %q_next

q_chk_ex:
  %q_t = icmp ne i32 %qr, 0
  br i1 %q_t, label %q_sc_true, label %q_next

q_next:
  %qni = add i64 %qi, 1
  br label %q_loop

q_do_bail:
  call void @loc_restore(i32 %aux, ptr %q_old)
  br label %bail

q_sc_false:
  call void @loc_restore(i32 %aux, ptr %q_old)
  %q_fv = call ptr @val_make_bool(ptr %arena, i64 0)
  store ptr %q_fv, ptr %q_slot, align 8
  br label %next_pc

q_sc_true:
  call void @loc_restore(i32 %aux, ptr %q_old)
  %q_tv = call ptr @val_make_bool(ptr %arena, i64 1)
  store ptr %q_tv, ptr %q_slot, align 8
  br label %next_pc

q_end:
  call void @loc_restore(i32 %aux, ptr %q_old)
  %q_def_b = zext i1 %q_is_fa to i64
  %q_dv = call ptr @val_make_bool(ptr %arena, i64 %q_def_b)
  store ptr %q_dv, ptr %q_slot, align 8
  br label %next_pc

do_jmp:
  %tpc = zext i32 %aux to i64
  br label %dispatch

next_pc:
  %npc = phi i64 [ %pc1, %op_push_val ], [ %pc1, %ll_push ], [ %pc1, %llf_push ], [ %pc1, %lv_push ], [ %pc1, %gf_st ], [ %pc1, %fa_st ], [ %pc1, %nt_do ], [ %pc1, %op_eq_ok ], [ %pc1, %op_neq_ok ], [ %pc1, %op_lt_go ], [ %pc1, %op_le_go ], [ %pc1, %op_gt_go ], [ %pc1, %op_ge_go ], [ %pc1, %op_add_ret ], [ %pc1, %op_sub_ret ], [ %pc1, %op_mul_ret ], [ %pc1, %op_in_ret ], [ %pc1, %op_notin_ret ], [ %pc1, %op_jf_go ], [ %pc1, %op_jt_go ], [ %pc1, %q_sc_false ], [ %pc1, %q_sc_true ], [ %pc1, %q_end ]
  %nsp = phi i64 [ %sp_p1, %op_push_val ], [ %sp_ll, %ll_push ], [ %sp_llf, %llf_push ], [ %sp_lv, %lv_push ], [ %sp, %gf_st ], [ %fa_i1, %fa_st ], [ %sp, %nt_do ], [ %eq_i1, %op_eq_ok ], [ %nq_i1, %op_neq_ok ], [ %lt_i1, %op_lt_go ], [ %le_i1, %op_le_go ], [ %gt_i1, %op_gt_go ], [ %ge_i1, %op_ge_go ], [ %ad_i1, %op_add_ret ], [ %sb_i1, %op_sub_ret ], [ %ml_i1, %op_mul_ret ], [ %in_i1, %op_in_ret ], [ %ni_i1, %op_notin_ret ], [ %jf_i, %op_jf_go ], [ %jt_i, %op_jt_go ], [ %sp, %q_sc_false ], [ %sp, %q_sc_true ], [ %sp, %q_end ]
  br label %dispatch

bail:
  ret i32 -2
}

; =============================================================================
; Exported: @eval_action_prop(ptr %arena, ptr %mod, ptr %prop_ast, ptr %cur_state, ptr %next_state) -> i32
; Evaluates an action-level property ([][A]_v, [A]_v, <<A>>_v, or primed predicate)
; on a (cur_state, next_state) transition. Returns 1 (TRUE), 0 (FALSE), -1 (error).
; =============================================================================
; Helper: returns 1 if node contains a [][A]_v (AST_TEMPORAL(UOP_BOX) wrapping AST_STUTTER)
define internal i32 @ast_has_box_stutter(ptr %mod, ptr %node, i32 %depth) {
entry:
  %null_n = icmp eq ptr %node, null
  %too_deep = icmp sgt i32 %depth, 8
  %stop = or i1 %null_n, %too_deep
  br i1 %stop, label %ret0, label %sw

sw:
  %nd = add i32 %depth, 1
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %ret0 [
    i32 46, label %chk_temp
    i32 11, label %chk_bin
    i32 12, label %chk_and_list
    i32 4,  label %chk_id
  ]

chk_temp:
  %p_top = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %top = load i32, ptr %p_top, align 4
  %is_box = icmp eq i32 %top, 8
  br i1 %is_box, label %chk_box_c0, label %ret0

chk_box_c0:
  %p_tc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %tc0 = load ptr, ptr %p_tc0, align 8
  %tc0_n = icmp eq ptr %tc0, null
  br i1 %tc0_n, label %ret0, label %chk_tc0_k

chk_tc0_k:
  %tc0k = load i32, ptr %tc0, align 4
  %is_st = icmp eq i32 %tc0k, 45
  br i1 %is_st, label %ret1, label %ret0

chk_bin:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %is_and = icmp eq i32 %bop, 1
  br i1 %is_and, label %bin_and, label %ret0

bin_and:
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %r0 = call i32 @ast_has_box_stutter(ptr %mod, ptr %bc0, i32 %nd)
  %h0 = icmp ne i32 %r0, 0
  br i1 %h0, label %ret1, label %bin_and_r

bin_and_r:
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  %r1 = call i32 @ast_has_box_stutter(ptr %mod, ptr %bc1, i32 %nd)
  ret i32 %r1

chk_and_list:
  %p_ai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ai = load ptr, ptr %p_ai, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ac = load i64, ptr %p_ac, align 8
  br label %al_loop

al_loop:
  %i = phi i64 [ 0, %chk_and_list ], [ %ni, %al_next ]
  %done = icmp sge i64 %i, %ac
  br i1 %done, label %ret0, label %al_body

al_body:
  %slot = getelementptr inbounds ptr, ptr %ai, i64 %i
  %it = load ptr, ptr %slot, align 8
  %ri = call i32 @ast_has_box_stutter(ptr %mod, ptr %it, i32 %nd)
  %hi = icmp ne i32 %ri, 0
  br i1 %hi, label %ret1, label %al_next

al_next:
  %ni = add i64 %i, 1
  br label %al_loop

chk_id:
  %p_is = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_is, align 4
  %op = call ptr @module_find_op(ptr %mod, i32 %isym)
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %id_rec, label %ret0

id_rec:
  %p_ob = getelementptr inbounds %AstNode, ptr %op, i32 0, i32 5
  %ob = load ptr, ptr %p_ob, align 8
  %rid = call i32 @ast_has_box_stutter(ptr %mod, ptr %ob, i32 %nd)
  ret i32 %rid

ret1:
  ret i32 1

ret0:
  ret i32 0
}

; Recursive helper to push INSTANCE WITH substitutions and run @eval_action_prop_walk
define internal i32 @eval_action_prop_inst_subst(ptr %arena, ptr %outer_env, ptr %cur_env, ptr %substs, i64 %nsubst, i64 %idx, ptr %target_mod, ptr %body) {
entry:
  %done = icmp sge i64 %idx, %nsubst
  br i1 %done, label %invoke, label %push_one

invoke:
  %menv = alloca %Env, align 8
  call void @env_push(ptr %menv, ptr %cur_env, i32 0, ptr null, i32 32)
  store ptr %target_mod, ptr %menv, align 8
  %res = call i32 @eval_action_prop_walk(ptr %arena, ptr %menv, ptr %body)
  ret i32 %res

push_one:
  %slot = getelementptr inbounds ptr, ptr %substs, i64 %idx
  %snode = load ptr, ptr %slot, align 8
  %p_ssym = getelementptr inbounds %AstNode, ptr %snode, i32 0, i32 1
  %ssym = load i32, ptr %p_ssym, align 4
  %p_rhs = getelementptr inbounds %AstNode, ptr %snode, i32 0, i32 5
  %rhs = load ptr, ptr %p_rhs, align 8
  %sb = alloca %SubstBinding, align 8
  store ptr %rhs, ptr %sb, align 8
  %sb_env = getelementptr inbounds %SubstBinding, ptr %sb, i32 0, i32 1
  store ptr %outer_env, ptr %sb_env, align 8
  %nenv = alloca %Env, align 8
  call void @env_push(ptr %nenv, ptr %cur_env, i32 %ssym, ptr %sb, i32 4)
  %nidx = add i64 %idx, 1
  %r = call i32 @eval_action_prop_inst_subst(ptr %arena, ptr %outer_env, ptr %nenv, ptr %substs, i64 %nsubst, i64 %nidx, ptr %target_mod, ptr %body)
  ret i32 %r
}

; Action-property walker: unwraps [][Next]_v, skips Init/Fairness in spec conjunctions, resolves M!Spec and unnamed INSTANCEs
define internal i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %node) {
entry:
  %is_null = icmp eq ptr %node, null
  br i1 %is_null, label %ret_true, label %sw

sw:
  %k = load i32, ptr %node, align 4
  switch i32 %k, label %do_eval [
    i32 46, label %chk_temp
    i32 11, label %chk_bin
    i32 12, label %chk_and_list
    i32 4,  label %chk_ident
    i32 41, label %chk_modref
  ]

chk_temp:
  %p_top = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %top = load i32, ptr %p_top, align 4
  %is_box = icmp eq i32 %top, 8
  br i1 %is_box, label %unwrap_box, label %ret_true

unwrap_box:
  %p_tc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %tc0 = load ptr, ptr %p_tc0, align 8
  %rb = call i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %tc0)
  ret i32 %rb

chk_bin:
  %p_bop = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %bop = load i32, ptr %p_bop, align 4
  %is_and = icmp eq i32 %bop, 1
  br i1 %is_and, label %bin_and, label %do_eval

bin_and:
  %bmod = load ptr, ptr %env, align 8
  %p_bc0 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 5
  %bc0 = load ptr, ptr %p_bc0, align 8
  %p_bc1 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 6
  %bc1 = load ptr, ptr %p_bc1, align 8
  %hb0 = call i32 @ast_has_box_stutter(ptr %bmod, ptr %bc0, i32 0)
  %hb1 = call i32 @ast_has_box_stutter(ptr %bmod, ptr %bc1, i32 0)
  %any_hb = or i32 %hb0, %hb1
  %is_spec_and = icmp ne i32 %any_hb, 0
  br i1 %is_spec_and, label %spec_bin_l, label %do_eval

spec_bin_l:
  %do_l = icmp ne i32 %hb0, 0
  br i1 %do_l, label %eval_spec_l, label %spec_bin_r

eval_spec_l:
  %rl = call i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %bc0)
  %l_ok = icmp eq i32 %rl, 1
  br i1 %l_ok, label %spec_bin_r, label %ret_rl

ret_rl:
  ret i32 %rl

spec_bin_r:
  %do_r = icmp ne i32 %hb1, 0
  br i1 %do_r, label %eval_spec_r, label %ret_true

eval_spec_r:
  %rr = call i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %bc1)
  ret i32 %rr

chk_and_list:
  %amod = load ptr, ptr %env, align 8
  %p_ai = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 8
  %ai = load ptr, ptr %p_ai, align 8
  %p_ac = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 9
  %ac = load i64, ptr %p_ac, align 8
  %has_al_bs = call i32 @ast_has_box_stutter(ptr %amod, ptr %node, i32 0)
  %al_is_spec = icmp ne i32 %has_al_bs, 0
  br i1 %al_is_spec, label %al_spec_loop, label %do_eval

al_spec_loop:
  %ali = phi i64 [ 0, %chk_and_list ], [ %alni, %al_spec_next ]
  %aldone = icmp sge i64 %ali, %ac
  br i1 %aldone, label %ret_true, label %al_spec_body

al_spec_body:
  %alslot = getelementptr inbounds ptr, ptr %ai, i64 %ali
  %alit = load ptr, ptr %alslot, align 8
  %alhb = call i32 @ast_has_box_stutter(ptr %amod, ptr %alit, i32 0)
  %al_do = icmp ne i32 %alhb, 0
  br i1 %al_do, label %al_spec_eval, label %al_spec_next

al_spec_eval:
  %alr = call i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %alit)
  %al_ok = icmp eq i32 %alr, 1
  br i1 %al_ok, label %al_spec_next, label %ret_alr

ret_alr:
  ret i32 %alr

al_spec_next:
  %alni = add i64 %ali, 1
  br label %al_spec_loop

chk_ident:
  %imod = load ptr, ptr %env, align 8
  %p_isym = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  %iop = call ptr @module_find_op(ptr %imod, i32 %isym)
  %has_iop = icmp ne ptr %iop, null
  br i1 %has_iop, label %ident_op, label %ident_uinst

ident_op:
  %p_iob = getelementptr inbounds %AstNode, ptr %iop, i32 0, i32 5
  %iob = load ptr, ptr %p_iob, align 8
  %iob_ok = icmp ne ptr %iob, null
  br i1 %iob_ok, label %ident_rec, label %do_eval

ident_rec:
  %r_id = call i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %iob)
  ret i32 %r_id

ident_uinst:
  %irm = call ptr @env_root_module(ptr %env)
  %p_ii = getelementptr inbounds %Module, ptr %imod, i32 0, i32 10
  %iinsts = load ptr, ptr %p_ii, align 8
  %p_ini = getelementptr inbounds %Module, ptr %imod, i32 0, i32 11
  %ini = load i64, ptr %p_ini, align 8
  br label %iu_loop

iu_loop:
  %iui = phi i64 [ 0, %ident_uinst ], [ %iuni, %iu_next ]
  %iudone = icmp sge i64 %iui, %ini
  br i1 %iudone, label %do_eval, label %iu_body

iu_body:
  %iuslot = getelementptr inbounds ptr, ptr %iinsts, i64 %iui
  %iuinst = load ptr, ptr %iuslot, align 8
  %p_iua = getelementptr inbounds %AstNode, ptr %iuinst, i32 0, i32 4
  %iua = load i64, ptr %p_iua, align 8
  %iu_un = icmp eq i64 %iua, 0
  br i1 %iu_un, label %iu_mod, label %iu_next

iu_mod:
  %p_iums = getelementptr inbounds %AstNode, ptr %iuinst, i32 0, i32 1
  %iums = load i32, ptr %p_iums, align 4
  %iumod = call ptr @mod_find_submod(ptr %irm, i32 %iums)
  %ium_ok = icmp ne ptr %iumod, null
  br i1 %ium_ok, label %iu_op, label %iu_next

iu_op:
  %iuop = call ptr @module_find_op(ptr %iumod, i32 %isym)
  %iuop_ok = icmp ne ptr %iuop, null
  br i1 %iuop_ok, label %iu_run, label %iu_next

iu_run:
  %p_iuob = getelementptr inbounds %AstNode, ptr %iuop, i32 0, i32 5
  %iuob = load ptr, ptr %p_iuob, align 8
  %p_iusub = getelementptr inbounds %AstNode, ptr %iuinst, i32 0, i32 8
  %iusub = load ptr, ptr %p_iusub, align 8
  %p_iusc = getelementptr inbounds %AstNode, ptr %iuinst, i32 0, i32 9
  %iusc = load i64, ptr %p_iusc, align 8
  %r_iu = call i32 @eval_action_prop_inst_subst(ptr %arena, ptr %env, ptr %env, ptr %iusub, i64 %iusc, i64 0, ptr %iumod, ptr %iuob)
  ret i32 %r_iu

iu_next:
  %iuni = add i64 %iui, 1
  br label %iu_loop

chk_modref:
  %mrmod = load ptr, ptr %env, align 8
  %mrroot = call ptr @env_root_module(ptr %env)
  %p_mrs = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 1
  %mrs = load i32, ptr %p_mrs, align 4
  %p_mrop64 = getelementptr inbounds %AstNode, ptr %node, i32 0, i32 4
  %mrop64 = load i64, ptr %p_mrop64, align 8
  %mrop = trunc i64 %mrop64 to i32
  %inst_n = call ptr @mod_find_instance(ptr %mrmod, i32 %mrs)
  %has_inst = icmp ne ptr %inst_n, null
  br i1 %has_inst, label %mr_inst, label %do_eval

mr_inst:
  %p_im = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 1
  %im_sym = load i32, ptr %p_im, align 4
  %tmod = call ptr @mod_find_submod(ptr %mrroot, i32 %im_sym)
  %tm_ok = icmp ne ptr %tmod, null
  br i1 %tm_ok, label %mr_op, label %do_eval

mr_op:
  %mop = call ptr @module_find_op(ptr %tmod, i32 %mrop)
  %mop_ok = icmp ne ptr %mop, null
  br i1 %mop_ok, label %mr_run, label %do_eval

mr_run:
  %p_mob = getelementptr inbounds %AstNode, ptr %mop, i32 0, i32 5
  %mob = load ptr, ptr %p_mob, align 8
  %p_isub = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 8
  %isub = load ptr, ptr %p_isub, align 8
  %p_isc = getelementptr inbounds %AstNode, ptr %inst_n, i32 0, i32 9
  %isc = load i64, ptr %p_isc, align 8
  %r_mr = call i32 @eval_action_prop_inst_subst(ptr %arena, ptr %env, ptr %env, ptr %isub, i64 %isc, i64 0, ptr %tmod, ptr %mob)
  ret i32 %r_mr

do_eval:
  %res = call i32 @eval_bool(ptr %arena, ptr %env, ptr %node)
  ret i32 %res

ret_true:
  ret i32 1
}

define i32 @eval_action_prop(ptr %arena, ptr %mod, ptr %prop_ast, ptr %cur_state, ptr %next_state) {
entry:
  call void @eval_init_syms()
  %is_null = icmp eq ptr %prop_ast, null
  br i1 %is_null, label %ret_true, label %run

run:
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %mod, ptr %cur_state, ptr %next_state)
  %res = call i32 @eval_action_prop_walk(ptr %arena, ptr %env, ptr %prop_ast)
  ret i32 %res

ret_true:
  ret i32 1
}

; =============================================================================
; Exported: @eval_repl(ptr %arena, ptr %mod, ptr %cfg) -> i32
; Interactive TLA+ REPL reading expressions line-by-line from stdin (fd 0).
; =============================================================================
define i32 @eval_repl(ptr %arena, ptr %mod, ptr %cfg) {
entry:
  call void @eval_init_syms()
  %line_buf = alloca [4096 x i8], align 1
  %ch_buf = alloca i8, align 1
  %tok_cnt = alloca i64, align 8
  %empty_mod = alloca %Module, align 8
  call ptr @rt_memset(ptr %empty_mod, i8 0, i64 96)
  %has_mod = icmp ne ptr %mod, null
  %eff_mod = select i1 %has_mod, ptr %mod, ptr %empty_mod
  %r_sym = call i32 @intern_str(ptr @.s_repl_r, i64 2)
  %env = alloca %Env, align 8
  call void @env_init_root(ptr %env, ptr %eff_mod, ptr null, ptr null)
  br label %line_loop

line_loop:
  br label %read_loop

read_loop:
  %pos = phi i64 [ 0, %line_loop ], [ %npos, %read_store ]
  %nread = call i64 @sys_read(i32 0, ptr %ch_buf, i64 1)
  %eof = icmp sle i64 %nread, 0
  br i1 %eof, label %handle_eof, label %chk_ch

handle_eof:
  %has_pending = icmp sgt i64 %pos, 0
  br i1 %has_pending, label %process_line, label %ret_ok

chk_ch:
  %ch = load i8, ptr %ch_buf, align 1
  %is_nl = icmp eq i8 %ch, 10
  br i1 %is_nl, label %process_line, label %chk_cr

chk_cr:
  %is_cr = icmp eq i8 %ch, 13
  br i1 %is_cr, label %read_skip, label %chk_cap

read_skip:
  br label %read_store

chk_cap:
  %in_cap = icmp slt i64 %pos, 4000
  br i1 %in_cap, label %do_store_ch, label %read_store

do_store_ch:
  %dst = getelementptr inbounds [4096 x i8], ptr %line_buf, i64 0, i64 %pos
  store i8 %ch, ptr %dst, align 1
  %pos1 = add i64 %pos, 1
  br label %read_store

read_store:
  %npos = phi i64 [ %pos, %read_skip ], [ %pos, %chk_cap ], [ %pos1, %do_store_ch ]
  br label %read_loop

process_line:
  %was_eof = phi i1 [ true, %handle_eof ], [ false, %chk_ch ]
  %llen = phi i64 [ %pos, %handle_eof ], [ %pos, %chk_ch ]
  ; Trim leading spaces
  br label %trim_loop

trim_loop:
  %tstart = phi i64 [ 0, %process_line ], [ %ntstart, %trim_step ]
  %tdone = icmp sge i64 %tstart, %llen
  br i1 %tdone, label %empty_line, label %trim_chk

trim_chk:
  %tp = getelementptr inbounds [4096 x i8], ptr %line_buf, i64 0, i64 %tstart
  %tc = load i8, ptr %tp, align 1
  %is_sp = icmp eq i8 %tc, 32
  %is_tb = icmp eq i8 %tc, 9
  %is_ws = or i1 %is_sp, %is_tb
  br i1 %is_ws, label %trim_step, label %chk_exit

trim_step:
  %ntstart = add i64 %tstart, 1
  br label %trim_loop

empty_line:
  br i1 %was_eof, label %ret_ok, label %line_loop

chk_exit:
  %elen = sub i64 %llen, %tstart
  %eptr = getelementptr inbounds [4096 x i8], ptr %line_buf, i64 0, i64 %tstart
  %is_ex = call i1 @rt_streq(ptr %eptr, i64 %elen, ptr @.s_repl_exit, i64 4)
  %is_qt = call i1 @rt_streq(ptr %eptr, i64 %elen, ptr @.s_repl_quit, i64 4)
  %want_quit = or i1 %is_ex, %is_qt
  br i1 %want_quit, label %ret_ok, label %wrap_and_eval

wrap_and_eval:
  ; Build "---- MODULE _REPL ----\n_R == <expr>\n====\n"
  %tot_len0 = add i64 %elen, 35
  %src = call ptr @arena_alloc(ptr %arena, i64 %tot_len0)
  call ptr @rt_memcpy(ptr %src, ptr @.s_repl_pfx, i64 29)
  %mid_p = getelementptr inbounds i8, ptr %src, i64 29
  call ptr @rt_memcpy(ptr %mid_p, ptr %eptr, i64 %elen)
  %sfx_off = add i64 %elen, 29
  %sfx_p = getelementptr inbounds i8, ptr %src, i64 %sfx_off
  call ptr @rt_memcpy(ptr %sfx_p, ptr @.s_repl_sfx, i64 6)
  %toks = call ptr @lex_tla(ptr %arena, ptr %src, i64 %tot_len0, ptr %tok_cnt)
  %toks_ok = icmp ne ptr %toks, null
  br i1 %toks_ok, label %do_parse, label %next_line

do_parse:
  %ntoks = load i64, ptr %tok_cnt, align 8
  %rmod = call ptr @parse_module(ptr %arena, ptr %toks, i64 %ntoks)
  %rmod_ok = icmp ne ptr %rmod, null
  br i1 %rmod_ok, label %do_find_r, label %next_line

do_find_r:
  %rop = call ptr @module_find_op(ptr %rmod, i32 %r_sym)
  %rop_ok = icmp ne ptr %rop, null
  br i1 %rop_ok, label %do_eval_r, label %next_line

do_eval_r:
  %p_rbody = getelementptr inbounds %AstNode, ptr %rop, i32 0, i32 5
  %rbody = load ptr, ptr %p_rbody, align 8
  %rval = call ptr @eval_expr(ptr %arena, ptr %env, ptr %rbody)
  %rval_ok = icmp ne ptr %rval, null
  br i1 %rval_ok, label %do_print_r, label %next_line

do_print_r:
  call void @val_print(ptr %rval)
  call void @io_write_nl(i32 1)
  call void @io_flush_all()
  br label %next_line

next_line:
  br i1 %was_eof, label %ret_ok, label %line_loop

ret_ok:
  call void @io_flush_all()
  ret i32 0
}

; -----------------------------------------------------------------------------
; @eval_build_ioenv(ptr %arena): build TLA+ record [k |-> v] from @sys_get_envp()
; -----------------------------------------------------------------------------
define internal ptr @eval_build_ioenv(ptr %arena) {
entry:
  %envp = call ptr @sys_get_envp()
  %enull = icmp eq ptr %envp, null
  br i1 %enull, label %ret_empty, label %alloc_buf
ret_empty:
  %er = call ptr @val_make_record(ptr %arena, ptr null, i64 0)
  ret ptr %er
alloc_buf:
  %buf = call ptr @arena_alloc(ptr %arena, i64 16384) ; up to 1024 %KVEntry (16B each)
  %bnull = icmp eq ptr %buf, null
  br i1 %bnull, label %ret_empty, label %loop
loop:
  %i = phi i64 [ 0, %alloc_buf ], [ %i1, %next ]
  %cnt = phi i64 [ 0, %alloc_buf ], [ %cnt_n, %next ]
  %lim = icmp sge i64 %cnt, 1024
  br i1 %lim, label %done, label %load_ent
load_ent:
  %ep = getelementptr inbounds ptr, ptr %envp, i64 %i
  %s = load ptr, ptr %ep, align 8
  %snull = icmp eq ptr %s, null
  br i1 %snull, label %done, label %find_eq
find_eq:
  %j = phi i64 [ 0, %load_ent ], [ %j1, %find_eq_step ]
  %cp = getelementptr inbounds i8, ptr %s, i64 %j
  %ch = load i8, ptr %cp, align 1
  %is_z = icmp eq i8 %ch, 0
  br i1 %is_z, label %skip_ent, label %chk_eq
chk_eq:
  %is_eq = icmp eq i8 %ch, 61 ; '='
  br i1 %is_eq, label %found_eq, label %find_eq_step
find_eq_step:
  %j1 = add i64 %j, 1
  br label %find_eq
found_eq:
  %has_key = icmp sgt i64 %j, 0
  br i1 %has_key, label %make_kv, label %skip_ent
make_kv:
  %voff = add i64 %j, 1
  %vptr = getelementptr inbounds i8, ptr %s, i64 %voff
  %vlen = call i64 @rt_strlen(ptr %vptr)
  %ksym = call i32 @intern_str(ptr %s, i64 %j)
  %vsym = call i32 @intern_str(ptr %vptr, i64 %vlen)
  %kval = call ptr @val_make_str(ptr %arena, i32 %ksym)
  %vval = call ptr @val_make_str(ptr %arena, i32 %vsym)
  %slot = getelementptr inbounds %KVEntry, ptr %buf, i64 %cnt
  %sk = getelementptr inbounds %KVEntry, ptr %slot, i32 0, i32 0
  %sv = getelementptr inbounds %KVEntry, ptr %slot, i32 0, i32 1
  store ptr %kval, ptr %sk, align 8
  store ptr %vval, ptr %sv, align 8
  %cnt1 = add i64 %cnt, 1
  br label %next
skip_ent:
  br label %next
next:
  %cnt_n = phi i64 [ %cnt1, %make_kv ], [ %cnt, %skip_ent ]
  %i1 = add i64 %i, 1
  br label %loop
done:
  %rec = call ptr @val_make_record(ptr %arena, ptr %buf, i64 %cnt)
  ret ptr %rec
}
