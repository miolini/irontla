; =============================================================================
; IronTLA CLI Entrypoint & Module Loader (src/main.ll)
; =============================================================================
; Pure no_std LLVM IR implementation of:
;   - @irontla_main(i32 %argc, ptr %argv) -> i32
;   - TLC-compatible CLI flag parsing (-config, -deadlock, -workers, -nowarning,
;     -terse, -depth, -cleanup, -metadir, -h/-help, -version, etc.)
;   - Auto-discovery of <Spec>.cfg and .tla suffix stripping
;   - Recursive EXTENDS / INSTANCE sub-module resolution & EXTENDS var/const merge
;   - Constant binding and invoking @checker_run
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

; -----------------------------------------------------------------------------
; External Runtime & Cross-Module Declarations
; -----------------------------------------------------------------------------
@g_gpu_runner_len  = external constant i64
@g_gpu_runner_data = external constant [0 x i8]
declare i32  @sys_ncpu()
declare i32  @sys_open(ptr, i32, i32)
declare i64  @sys_write(i32, ptr, i64)
declare i32  @sys_close(i32)
declare ptr  @sys_getenv(ptr)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare i32  @sys_unlink(ptr)
declare i32  @sys_rename(ptr, ptr)
declare i64  @fnv1a_64(ptr, i64)
declare i64  @sys_execve(ptr, ptr, ptr)
declare ptr  @sys_get_envp()
declare void @sys_exit(i32) noreturn
declare i32  @gpu_mlir_emit_file(ptr, ptr, ptr)
declare i32  @gpu_vk_available()
declare i32  @gpu_runner_main(i32, ptr)
declare ptr  @sys_temp_dir(ptr, i64)
declare i64  @sys_time_us()
declare i32  @checker_aot_gpu_emit_mlir(ptr, ptr, ptr, ptr)
declare ptr  @gpu_mlir_last_reason()
declare i64  @gpu_mlir_last_bitset()
declare i32  @aot_cpu_get_mode()
declare i64  @aot_gpu_last_state_bytes()
declare i32  @aot_cpu_has_explicit_mem_cfg()
declare ptr  @gpu_mlir_last_summary()
declare void @gpu_mlir_set_report_mode(i32)
declare void @gpu_mlir_print_report(i32, i32)

declare i32  @arena_init(ptr, i64)
declare ptr  @arena_alloc(ptr, i64)
declare void @arena_destroy(ptr)

declare i32  @buf_init(ptr, i64)
declare i32  @buf_push_ptr(ptr, ptr)
declare void @buf_free(ptr)

declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i32  @rt_memcmp(ptr, ptr, i64)
declare i64  @rt_strlen(ptr)
declare i1   @rt_streq(ptr, i64, ptr, i64)
declare i1   @rt_cstreq(ptr, ptr)

declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_write_str(i32, ptr, i64)
declare void @io_write_nl(i32)
declare void @io_flush_all()
declare ptr  @io_read_file(ptr, ptr, ptr)
declare i64  @str_to_i64(ptr, i64, ptr)

declare ptr  @intern_get_str(i32, ptr)
declare i32  @intern_str(ptr, i64)
declare i32  @smt_run_bmc(ptr, ptr, i64, ptr, i32)

declare ptr  @lex_tla(ptr, ptr, i64, ptr)
declare ptr  @lex_cfg(ptr, ptr, i64, ptr)
declare ptr  @parse_module(ptr, ptr, i64)
declare i32  @parse_cfg(ptr, ptr, i64, ptr)
declare i32  @eval_bind_constants(ptr, ptr, ptr)
declare void @eval_set_seed(i64)
declare i32  @eval_repl(ptr, ptr, ptr)
declare i32  @sany_check_module(ptr)
declare i32  @sany_check_recursive(ptr)
declare i32  @sany_check_invariants(ptr, ptr)
declare i32  @pcal_transpile(ptr, ptr, i64, ptr)
declare void @checker_set_workers(i32)
declare void @checker_set_no_trace(i32)
declare void @checker_set_simulate(i32, i64)
declare void @checker_set_seed(i64)
declare void @checker_set_difftrace(i32)
declare void @checker_set_continue(i32)
declare void @checker_set_tool(i32)
declare void @checker_set_dump_dot(ptr)
declare void @checker_set_dump_json(ptr)
declare void @checker_set_diskfp(ptr)
declare void @checker_set_diskpool(ptr)
declare void @checker_set_checkpoint(ptr)
declare void @checker_set_recover(ptr)
declare void @checker_set_coverage(i64)
declare void @checker_set_dfid(i64)
declare void @checker_set_gen_spec_te(i32)
declare void @checker_set_disktrace(ptr)
declare i32  @tlatex_render(ptr, ptr, i64, ptr)
declare i32  @checker_run(ptr, ptr, ptr, ptr)
declare i32  @checker_run_prechecks(ptr)
declare i32  @checker_run_gpu_liveness(ptr, ptr, ptr, ptr)
declare i32  @codegen_emit_ll(ptr, ptr, ptr, ptr)
declare void @aot_cpu_set_mode(i32)
declare void @aot_cpu_set_compact(i32)
declare void @aot_cpu_set_compact_bits(i32)
declare void @aot_cpu_set_no_dense(i32)
declare void @aot_cpu_set_fp_bits(i32)
declare void @aot_cpu_set_shards(i32)
declare void @aot_cpu_set_cache_mb(i32)
declare void @aot_cpu_set_max_ram_mb(i64)
declare void @aot_cpu_set_compress_fr(i32)
declare void @aot_cpu_set_workers_explicit(i32)
declare void @aot_cpu_set_spill_dir(ptr)
declare void @aot_cpu_set_disk_dedup(ptr)
declare void @aot_cpu_set_ckpt_dir(ptr)
declare void @aot_cpu_set_recover_dir(ptr)
declare void @aot_cpu_set_gpu_expand(ptr)
declare i32  @gpu_get_device_idx()
declare i32  @gpu_get_ooc_mode()
declare void @gpu_set_device_idx(i32)
declare void @gpu_set_ooc_mode(i32)

; -----------------------------------------------------------------------------
; String Constants
; -----------------------------------------------------------------------------
@.str_version      = private unnamed_addr constant [46 x i8] c"IronTLA 1.5.0 (TLC2 Version 2.19 compatible)\0A\00"
@.str_usage        = private unnamed_addr constant [149 x i8] c"Usage: irontla [OPTIONS] SPEC[.tla]\0AOptions: -config <file> -deadlock -workers <N> -nowarning -terse -depth <N> -cleanup -metadir <dir> -h -version\0A\00"
@.str_parsing      = private unnamed_addr constant [14 x i8] c"Parsing file \00"
@.str_ext_tla      = private unnamed_addr constant [5 x i8] c".tla\00"
@.str_ext_cfg      = private unnamed_addr constant [5 x i8] c".cfg\00"
@.str_empty        = private unnamed_addr constant [1 x i8] c"\00"

; CLI flags
@.fl_h             = private unnamed_addr constant [3 x i8] c"-h\00"
@.fl_help          = private unnamed_addr constant [6 x i8] c"-help\00"
@.fl_help2         = private unnamed_addr constant [7 x i8] c"--help\00"
@.fl_version       = private unnamed_addr constant [9 x i8] c"-version\00"
@.fl_version2      = private unnamed_addr constant [10 x i8] c"--version\00"
@.fl_config        = private unnamed_addr constant [8 x i8] c"-config\00"
@.fl_deadlock      = private unnamed_addr constant [10 x i8] c"-deadlock\00"
@.fl_workers       = private unnamed_addr constant [9 x i8] c"-workers\00"
@.fl_noTrace       = private unnamed_addr constant [9 x i8] c"-noTrace\00"
@.fl_aot           = private unnamed_addr constant [6 x i8] c"--aot\00"
@.fl_aot_cpu       = private unnamed_addr constant [10 x i8] c"--aot-cpu\00"
@.fl_no_aot        = private unnamed_addr constant [9 x i8] c"--no-aot\00"
@.fl_compact       = private unnamed_addr constant [10 x i8] c"--compact\00"
@.fl_compact_bits  = private unnamed_addr constant [15 x i8] c"--compact-bits\00"
@.fl_fp128         = private unnamed_addr constant [8 x i8]  c"--fp128\00"
@.fl_no_dense      = private unnamed_addr constant [18 x i8] c"--no-dense-bitmap\00"
@.fl_fp_bits       = private unnamed_addr constant [10 x i8] c"--fp-bits\00"
@.fl_shards        = private unnamed_addr constant [9 x i8] c"--shards\00"
@.fl_cache_mb      = private unnamed_addr constant [11 x i8] c"--cache-mb\00"
@.fl_max_ram       = private unnamed_addr constant [10 x i8] c"--max-ram\00"
@.fl_compress_fr   = private unnamed_addr constant [20 x i8] c"--compress-frontier\00"
@.fl_spill         = private unnamed_addr constant [8 x i8] c"--spill\00"
@.fl_disk_dedup    = private unnamed_addr constant [13 x i8] c"--disk-dedup\00"
@.fl_gpu_device    = private unnamed_addr constant [13 x i8] c"--gpu-device\00"
@.fl_gpu_ooc       = private unnamed_addr constant [10 x i8] c"--gpu-ooc\00"
@.fl_gpu_expand    = private unnamed_addr constant [13 x i8] c"--gpu-expand\00"
@.fl_gpu           = private unnamed_addr constant [6 x i8] c"--gpu\00"
@.fl_no_gpu        = private unnamed_addr constant [9 x i8] c"--no-gpu\00"
@.fl_gpu_report    = private unnamed_addr constant [13 x i8] c"--gpu-report\00"
@.fl_gpu_report_json = private unnamed_addr constant [18 x i8] c"--gpu-report=json\00"
@.fl_json          = private unnamed_addr constant [6 x i8] c"-json\00"
@.fl_json2         = private unnamed_addr constant [7 x i8] c"--json\00"
@g_quiet_stdout    = internal global i32 0, align 4
@.msg_gpurep_ok1   = private unnamed_addr constant [23 x i8] c"GPU Report: ELIGIBLE (\00"
@.msg_gpurep_no1   = private unnamed_addr constant [25 x i8] c"GPU Report: INELIGIBLE (\00"
@.msg_gpurep_end   = private unnamed_addr constant [3 x i8]  c")\0A\00"
@.fl_emit_mlir     = private unnamed_addr constant [12 x i8] c"--emit-mlir\00"
@.fl_gpu_backend   = private unnamed_addr constant [14 x i8] c"--gpu-backend\00"
@.fl_gpu_backend_eq = private unnamed_addr constant [15 x i8] c"--gpu-backend=\00"
@.fl_smt           = private unnamed_addr constant [6 x i8] c"--smt\00"
@.fl_apalache      = private unnamed_addr constant [11 x i8] c"--apalache\00"
@.fl_emit_smt      = private unnamed_addr constant [11 x i8] c"--emit-smt\00"
@.fl_length        = private unnamed_addr constant [9 x i8] c"--length\00"
@.fl_length1       = private unnamed_addr constant [8 x i8] c"-length\00"
@.fl_length_eq     = private unnamed_addr constant [10 x i8] c"--length=\00"
@.fl_init          = private unnamed_addr constant [7 x i8] c"--init\00"
@.fl_init_eq       = private unnamed_addr constant [8 x i8] c"--init=\00"
@.fl_next          = private unnamed_addr constant [7 x i8] c"--next\00"
@.fl_next_eq       = private unnamed_addr constant [8 x i8] c"--next=\00"
@.fl_inv           = private unnamed_addr constant [6 x i8] c"--inv\00"
@.fl_inv_eq        = private unnamed_addr constant [7 x i8] c"--inv=\00"
@.fl_config_eq     = private unnamed_addr constant [10 x i8] c"--config=\00"
@.fl_no_deadlock   = private unnamed_addr constant [14 x i8] c"--no-deadlock\00"
@.fl_rundir_eq     = private unnamed_addr constant [11 x i8] c"--run-dir=\00"
@.fl_outdir_eq     = private unnamed_addr constant [11 x i8] c"--out-dir=\00"
@.fl_cinit_eq      = private unnamed_addr constant [9 x i8] c"--cinit=\00"
@.fl_smtenc_eq     = private unnamed_addr constant [16 x i8] c"--smt-encoding=\00"
@.fl_maxerr_eq     = private unnamed_addr constant [13 x i8] c"--max-error=\00"
@.sub_apalache_mc  = private unnamed_addr constant [12 x i8] c"apalache-mc\00"
@.sub_apalache     = private unnamed_addr constant [9 x i8] c"apalache\00"
@.sub_check        = private unnamed_addr constant [6 x i8] c"check\00"
@.sub_typecheck    = private unnamed_addr constant [10 x i8] c"typecheck\00"
@.str_def_init     = private unnamed_addr constant [5 x i8] c"Init\00"
@.str_def_next     = private unnamed_addr constant [5 x i8] c"Next\00"
@.str_gpu_def_be   = private unnamed_addr constant [7 x i8] c"vulkan\00"
@.str_gpu_pfx      = private unnamed_addr constant [13 x i8] c"irontla_gpu_\00"
@.str_vis_pfx      = private unnamed_addr constant [13 x i8] c"irontla_vis_\00"
@.str_ext_mlir     = private unnamed_addr constant [6 x i8]  c".mlir\00"
@.str_ext_bin      = private unnamed_addr constant [5 x i8]  c".bin\00"
@.s_gr_aot_json1   = private unnamed_addr constant [55 x i8] c"{\22eligible\22:true,\22backend\22:\22aot_packed\22,\22state_bytes\22:\00"
@.s_gr_aot_json2   = private unnamed_addr constant [44 x i8] c",\22dedup\22:\22hash64\22,\22ooc_hybrid_ready\22:true}\0A\00"
@.s_gr_aot_txt1    = private unnamed_addr constant [59 x i8] c"GPU eligible: YES (packed-state AOT-MLIR GPU, state_bytes=\00"
@.s_gr_aot_txt2    = private unnamed_addr constant [35 x i8] c", exact 64-bit hash + OOC hybrid)\0A\00"
@.str_arg_expv     = private unnamed_addr constant [17 x i8] c"--export-visited\00"
@.str_arg_dev      = private unnamed_addr constant [9 x i8]  c"--device\00"
@.str_arg_ooc      = private unnamed_addr constant [6 x i8]  c"--ooc\00"
@.str_gpu_runner   = private unnamed_addr constant [19 x i8] c"irontla-gpu-runner\00"
@.str_gpu_runner_fb = private unnamed_addr constant [27 x i8] c"./build/irontla-gpu-runner\00"
@.str_gr_tmp       = private unnamed_addr constant [6 x i8]  c".tmp.\00"
@.str_gr_hex       = private unnamed_addr constant [17 x i8] c"0123456789abcdef\00"
@g_main_tmp_seq    = internal global i64 0, align 8
@.str_arg_backend  = private unnamed_addr constant [10 x i8] c"--backend\00"
@.msg_mlir_ok      = private unnamed_addr constant [28 x i8] c"Emitted MLIR GPU module to \00"
@.err_mlir_unsup   = private unnamed_addr constant [72 x i8] c"Error: Spec cannot be lowered to MLIR GPU kernel (unsupported syntax).\0A\00"
@.msg_gpu_fb       = private unnamed_addr constant [45 x i8] c"Error: Spec not eligible for GPU execution (\00"
@.msg_gpu_fb2      = private unnamed_addr constant [4 x i8]  c").\0A\00"
@.msg_gpu_norun    = private unnamed_addr constant [76 x i8] c"Error: Vulkan GPU runtime not available (install Vulkan/MoltenVK drivers).\0A\00"

define internal i64 @main_next_nonce(ptr %salt_ptr) {
entry:
  %us = call i64 @sys_time_us()
  %seq = atomicrmw add ptr @g_main_tmp_seq, i64 1 monotonic, align 8
  %pi = ptrtoint ptr %salt_ptr to i64
  %h0 = xor i64 %us, -3750763034362895579
  %h1 = mul i64 %h0, 1099511628211
  %h2 = xor i64 %h1, %seq
  %h3 = mul i64 %h2, 1099511628211
  %h4 = xor i64 %h3, %pi
  %h5 = mul i64 %h4, 1099511628211
  %s1 = lshr i64 %h5, 30
  %h6 = xor i64 %h5, %s1
  %h7 = mul i64 %h6, -4658895280553007687
  %s2 = lshr i64 %h7, 27
  %h8 = xor i64 %h7, %s2
  ret i64 %h8
}

define internal void @main_fmt_hex64(ptr %dst, i64 %h) {
entry:
  br label %loop
loop:
  %hi = phi i64 [ 0, %entry ], [ %hi1, %loop ]
  %h_sub = sub i64 15, %hi
  %sh = shl i64 %h_sub, 2
  %nib0 = lshr i64 %h, %sh
  %nib = and i64 %nib0, 15
  %hp = getelementptr inbounds [17 x i8], ptr @.str_gr_hex, i64 0, i64 %nib
  %hc = load i8, ptr %hp, align 1
  %dp = getelementptr inbounds i8, ptr %dst, i64 %hi
  store i8 %hc, ptr %dp, align 1
  %hi1 = add i64 %hi, 1
  %more = icmp slt i64 %hi1, 16
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal void @main_fmt_tmp_path(ptr %buf, ptr %prefix, i64 %plen, ptr %ext, i64 %elen) {
entry:
  %tdir = alloca [256 x i8], align 1
  %td = call ptr @sys_temp_dir(ptr %tdir, i64 256)
  %tdlen = call i64 @rt_strlen(ptr %td)
  call ptr @rt_memcpy(ptr %buf, ptr %td, i64 %tdlen)
  %slp = getelementptr inbounds i8, ptr %buf, i64 %tdlen
  store i8 47, ptr %slp, align 1
  %o1 = add i64 %tdlen, 1
  %pp = getelementptr inbounds i8, ptr %buf, i64 %o1
  call ptr @rt_memcpy(ptr %pp, ptr %prefix, i64 %plen)
  %o2 = add i64 %o1, %plen
  %nonce = call i64 @main_next_nonce(ptr %buf)
  %hp = getelementptr inbounds i8, ptr %buf, i64 %o2
  call void @main_fmt_hex64(ptr %hp, i64 %nonce)
  %o3 = add i64 %o2, 16
  %ep = getelementptr inbounds i8, ptr %buf, i64 %o3
  call ptr @rt_memcpy(ptr %ep, ptr %ext, i64 %elen)
  %o4 = add i64 %o3, %elen
  %np = getelementptr inbounds i8, ptr %buf, i64 %o4
  store i8 0, ptr %np, align 1
  ret void
}

define internal ptr @ensure_embedded_gpu_runner(ptr %buf) {
entry:
  %len = load i64, ptr @g_gpu_runner_len, align 8
  %has = icmp sgt i64 %len, 0
  br i1 %has, label %fmt, label %none
fmt:
  %h = call i64 @fnv1a_64(ptr @g_gpu_runner_data, i64 %len)
  %tdir = alloca [256 x i8], align 1
  %td = call ptr @sys_temp_dir(ptr %tdir, i64 256)
  %tdlen = call i64 @rt_strlen(ptr %td)
  call ptr @rt_memcpy(ptr %buf, ptr %td, i64 %tdlen)
  %slp = getelementptr inbounds i8, ptr %buf, i64 %tdlen
  store i8 47, ptr %slp, align 1
  %o1 = add i64 %tdlen, 1
  %pp = getelementptr inbounds i8, ptr %buf, i64 %o1
  call ptr @rt_memcpy(ptr %pp, ptr @.str_gpu_pfx, i64 12)
  %o2 = add i64 %o1, 12
  %hp = getelementptr inbounds i8, ptr %buf, i64 %o2
  call void @main_fmt_hex64(ptr %hp, i64 %h)
  %o3 = add i64 %o2, 16
  %nul_p = getelementptr inbounds i8, ptr %buf, i64 %o3
  store i8 0, ptr %nul_p, align 1
  %cfd = call i32 @sys_open(ptr %buf, i32 0, i32 0)
  %hit = icmp sge i32 %cfd, 0
  br i1 %hit, label %cache_hit, label %write_tmp
cache_hit:
  call i32 @sys_close(i32 %cfd)
  ret ptr %buf
write_tmp:
  %tbuf = alloca [512 x i8], align 1
  call ptr @rt_memcpy(ptr %tbuf, ptr %buf, i64 %o3)
  %tp_ext = getelementptr inbounds i8, ptr %tbuf, i64 %o3
  call ptr @rt_memcpy(ptr %tp_ext, ptr @.str_gr_tmp, i64 5)
  %nonce = call i64 @main_next_nonce(ptr %tbuf)
  %o4 = add i64 %o3, 5
  %thp = getelementptr inbounds i8, ptr %tbuf, i64 %o4
  call void @main_fmt_hex64(ptr %thp, i64 %nonce)
  %o5 = add i64 %o4, 16
  %tnul = getelementptr inbounds i8, ptr %tbuf, i64 %o5
  store i8 0, ptr %tnul, align 1
  ; O_WRONLY|O_CREAT|O_TRUNC = 1537, mode 0755 = 493
  %wfd = call i32 @sys_open(ptr %tbuf, i32 1537, i32 493)
  %wok = icmp sge i32 %wfd, 0
  br i1 %wok, label %wloop, label %none
wloop:
  %off = phi i64 [ 0, %write_tmp ], [ %off1, %wcont ]
  %rem = sub i64 %len, %off
  %wdone = icmp sle i64 %rem, 0
  br i1 %wdone, label %wclose, label %wstep
wstep:
  %src = getelementptr inbounds i8, ptr @g_gpu_runner_data, i64 %off
  %nw = call i64 @sys_write(i32 %wfd, ptr %src, i64 %rem)
  %good = icmp sgt i64 %nw, 0
  br i1 %good, label %wcont, label %wclose
wcont:
  %off1 = add i64 %off, %nw
  br label %wloop
wclose:
  call i32 @sys_close(i32 %wfd)
  %full = icmp eq i64 %off, %len
  br i1 %full, label %do_ren, label %fail_unlk
do_ren:
  %rr = call i32 @sys_rename(ptr %tbuf, ptr %buf)
  %rok = icmp eq i32 %rr, 0
  br i1 %rok, label %ret_ok, label %race_chk
race_chk:
  call i32 @sys_unlink(ptr %tbuf)
  %rfd = call i32 @sys_open(ptr %buf, i32 0, i32 0)
  %r_hit = icmp sge i32 %rfd, 0
  br i1 %r_hit, label %race_hit, label %none
race_hit:
  call i32 @sys_close(i32 %rfd)
  ret ptr %buf
fail_unlk:
  call i32 @sys_unlink(ptr %tbuf)
  br label %none
ret_ok:
  ret ptr %buf
none:
  ret ptr null
}
@.msg_gpu_ooc_fb   = private unnamed_addr constant [76 x i8] c"[IronTLA] Handing off to Hybrid GPU-Expand + CPU + disk-dedup out-of-core.\0A\00"
@.fl_simulate      = private unnamed_addr constant [10 x i8] c"-simulate\00"
@.fl_generate      = private unnamed_addr constant [10 x i8] c"-generate\00"
@.fl_num           = private unnamed_addr constant [5 x i8] c"-num\00"
@.fl_dump          = private unnamed_addr constant [6 x i8] c"-dump\00"
@.fl_diskfp        = private unnamed_addr constant [8 x i8] c"-diskfp\00"
@.fl_diskpool      = private unnamed_addr constant [10 x i8] c"-diskpool\00"
@.str_dot          = private unnamed_addr constant [4 x i8] c"dot\00"
@.str_json         = private unnamed_addr constant [5 x i8] c"json\00"
@.str_auto         = private unnamed_addr constant [5 x i8] c"auto\00"
@.sub_tlc          = private unnamed_addr constant [9 x i8] c"tlc2.TLC\00"
@.sub_sany1        = private unnamed_addr constant [5 x i8] c"sany\00"
@.sub_sany2        = private unnamed_addr constant [14 x i8] c"tla2sany.SANY\00"
@.sub_pcal1        = private unnamed_addr constant [5 x i8] c"pcal\00"
@.sub_pcal2        = private unnamed_addr constant [11 x i8] c"pcal.trans\00"
@.sub_repl1        = private unnamed_addr constant [5 x i8] c"repl\00"
@.sub_repl2        = private unnamed_addr constant [10 x i8] c"tlc2.REPL\00"
@.fl_nowarning     = private unnamed_addr constant [11 x i8] c"-nowarning\00"
@.fl_terse         = private unnamed_addr constant [7 x i8] c"-terse\00"
@.fl_depth         = private unnamed_addr constant [7 x i8] c"-depth\00"
@.fl_cleanup       = private unnamed_addr constant [9 x i8] c"-cleanup\00"
@.fl_metadir       = private unnamed_addr constant [9 x i8] c"-metadir\00"
@.fl_modelcheck    = private unnamed_addr constant [12 x i8] c"-modelcheck\00"
@.fl_difftrace     = private unnamed_addr constant [11 x i8] c"-difftrace\00"
@.fl_continue      = private unnamed_addr constant [10 x i8] c"-continue\00"
@.fl_tool          = private unnamed_addr constant [6 x i8] c"-tool\00"
@.fl_debug         = private unnamed_addr constant [7 x i8] c"-debug\00"
@.fl_gzip          = private unnamed_addr constant [6 x i8] c"-gzip\00"
@.fl_view          = private unnamed_addr constant [6 x i8] c"-view\00"
@.fl_seed          = private unnamed_addr constant [6 x i8] c"-seed\00"
@.fl_aril          = private unnamed_addr constant [6 x i8] c"-aril\00"
@.fl_fp            = private unnamed_addr constant [4 x i8] c"-fp\00"
@.fl_fpmem         = private unnamed_addr constant [7 x i8] c"-fpmem\00"
@.fl_fpbits        = private unnamed_addr constant [8 x i8] c"-fpbits\00"
@.fl_checkpoint    = private unnamed_addr constant [12 x i8] c"-checkpoint\00"
@.fl_coverage      = private unnamed_addr constant [10 x i8] c"-coverage\00"
@.fl_maxSetSize    = private unnamed_addr constant [12 x i8] c"-maxSetSize\00"
@.fl_dfid          = private unnamed_addr constant [6 x i8] c"-dfid\00"
@.fl_lncheck       = private unnamed_addr constant [9 x i8] c"-lncheck\00"
@.fl_userFile      = private unnamed_addr constant [10 x i8] c"-userFile\00"
@.fl_recover       = private unnamed_addr constant [9 x i8] c"-recover\00"
@.fl_postCondition = private unnamed_addr constant [15 x i8] c"-postCondition\00"

; Built-in standard TLA+ module names
@.std_Naturals      = private unnamed_addr constant [9 x i8] c"Naturals\00"
@.std_Integers      = private unnamed_addr constant [9 x i8] c"Integers\00"
@.std_Sequences     = private unnamed_addr constant [10 x i8] c"Sequences\00"
@.std_FiniteSets    = private unnamed_addr constant [11 x i8] c"FiniteSets\00"
@.std_TLC           = private unnamed_addr constant [4 x i8] c"TLC\00"
@.std_Bags          = private unnamed_addr constant [5 x i8] c"Bags\00"
@.std_Reals         = private unnamed_addr constant [6 x i8] c"Reals\00"
@.std_TLAPS         = private unnamed_addr constant [6 x i8] c"TLAPS\00"
@.std_Toolbox       = private unnamed_addr constant [8 x i8] c"Toolbox\00"
@.std_Randomization = private unnamed_addr constant [14 x i8] c"Randomization\00"
@.std_SequencesExt  = private unnamed_addr constant [13 x i8] c"SequencesExt\00"
@.std_FiniteSetsExt = private unnamed_addr constant [14 x i8] c"FiniteSetsExt\00"
@.std_Functions     = private unnamed_addr constant [10 x i8] c"Functions\00"
@.std_BagsExt       = private unnamed_addr constant [8 x i8] c"BagsExt\00"
@.std_Graphs        = private unnamed_addr constant [7 x i8] c"Graphs\00"
@.std_Relations     = private unnamed_addr constant [10 x i8] c"Relations\00"
@.std_Bitwise       = private unnamed_addr constant [8 x i8] c"Bitwise\00"
@.std_Json          = private unnamed_addr constant [5 x i8] c"Json\00"
@.std_CSV           = private unnamed_addr constant [4 x i8] c"CSV\00"
@.std_TLCExt        = private unnamed_addr constant [7 x i8] c"TLCExt\00"
@.std_IOUtils       = private unnamed_addr constant [8 x i8] c"IOUtils\00"
@.std_SVG           = private unnamed_addr constant [4 x i8] c"SVG\00"
@.std_Statistics    = private unnamed_addr constant [11 x i8] c"Statistics\00"
@.std_VectorClocks  = private unnamed_addr constant [13 x i8] c"VectorClocks\00"
@.std_DyadicRat     = private unnamed_addr constant [16 x i8] c"DyadicRationals\00"
@.std_UndirGraphs   = private unnamed_addr constant [17 x i8] c"UndirectedGraphs\00"
@.std_Relation      = private unnamed_addr constant [9 x i8]  c"Relation\00"
@.std_Apalache      = private unnamed_addr constant [9 x i8]  c"Apalache\00"
@.std_FinSetThm     = private unnamed_addr constant [18 x i8] c"FiniteSetTheorems\00"
@.std_NatInd        = private unnamed_addr constant [18 x i8] c"NaturalsInduction\00"
@.std_WFInd         = private unnamed_addr constant [21 x i8] c"WellFoundedInduction\00"
@.std_SeqThm        = private unnamed_addr constant [17 x i8] c"SequenceTheorems\00"
@.std_FuncThm       = private unnamed_addr constant [17 x i8] c"FunctionTheorems\00"
@.std_GraphThm      = private unnamed_addr constant [14 x i8] c"GraphTheorems\00"
@.std_FinSetExtThm  = private unnamed_addr constant [22 x i8] c"FiniteSetsExtTheorems\00"
@.std_Pigeonhole    = private unnamed_addr constant [11 x i8] c"Pigeonhole\00"
@.fl_tla_lib        = private unnamed_addr constant [13 x i8] c"-TLA-Library\00"
@.env_tla_lib       = private unnamed_addr constant [12 x i8] c"TLA_LIBRARY\00"
@.str_slash         = private unnamed_addr constant [2 x i8] c"/\00"
@g_tla_lib_cli      = internal global ptr null, align 8
@g_tla_lib_env      = internal global ptr null, align 8
@g_spec_dir         = internal global ptr null, align 8
@g_max_set_size     = internal global i64 1000000, align 8

define ptr @main_get_spec_dir() {
entry:
  %d = load ptr, ptr @g_spec_dir, align 8
  ret ptr %d
}

define i64 @main_get_max_set_size() {
entry:
  %m = load i64, ptr @g_max_set_size, align 8
  ret i64 %m
}
@.fl_gen_spec_te    = private unnamed_addr constant [16 x i8] c"-generateSpecTE\00"
@.fl_disktrace      = private unnamed_addr constant [11 x i8] c"-disktrace\00"
@.sub_tex1          = private unnamed_addr constant [7 x i8] c"tlatex\00"
@.sub_tex2          = private unnamed_addr constant [12 x i8] c"tla2tex.TLA\00"
@.str_ext_tex       = private unnamed_addr constant [5 x i8] c".tex\00"

; Error messages
@.err_unknown_opt  = private unnamed_addr constant [29 x i8] c"Error: Unrecognized option: \00"
@.err_missing_arg  = private unnamed_addr constant [37 x i8] c"Error: Missing argument for option: \00"
@.err_bad_int      = private unnamed_addr constant [37 x i8] c"Error: Invalid integer for option:  \00"
@.err_multi_spec   = private unnamed_addr constant [38 x i8] c"Error: Multiple spec files provided.\0A\00"
@.err_no_spec      = private unnamed_addr constant [32 x i8] c"Error: No spec file specified.\0A\00"
@.err_bad_depth    = private unnamed_addr constant [33 x i8] c"Error: Invalid -depth argument.\0A\00"
@.err_read_spec    = private unnamed_addr constant [31 x i8] c"Error: Cannot read spec file: \00"
@.err_read_cfg     = private unnamed_addr constant [33 x i8] c"Error: Cannot read config file: \00"
@.err_lex_spec     = private unnamed_addr constant [31 x i8] c"Error: Lexical error in spec: \00"
@.err_parse_spec   = private unnamed_addr constant [29 x i8] c"Error: Parse error in spec: \00"
@.err_module_name  = private unnamed_addr constant [46 x i8] c"Error: Module name does not match file name.\0A\00"
@.err_lex_cfg      = private unnamed_addr constant [33 x i8] c"Error: Lexical error in config: \00"
@.err_parse_cfg    = private unnamed_addr constant [31 x i8] c"Error: Parse error in config: \00"
@.err_bind_consts  = private unnamed_addr constant [34 x i8] c"Error: Failed to bind constants.\0A\00"
@.err_oom          = private unnamed_addr constant [33 x i8] c"Error: Failed to allocate arena\0A\00"

; -----------------------------------------------------------------------------
; Helper: @str_ends_with(ptr %s, i64 %slen, ptr %suf, i64 %suflen) -> i1
; -----------------------------------------------------------------------------
define internal i1 @str_ends_with(ptr %s, i64 %slen, ptr %suf, i64 %suflen) {
entry:
  %short = icmp slt i64 %slen, %suflen
  br i1 %short, label %ret_false, label %cmp

cmp:
  %off = sub i64 %slen, %suflen
  %tail = getelementptr inbounds i8, ptr %s, i64 %off
  %c = call i32 @rt_memcmp(ptr %tail, ptr %suf, i64 %suflen)
  %eq = icmp eq i32 %c, 0
  ret i1 %eq

ret_false:
  ret i1 false
}

; -----------------------------------------------------------------------------
; Helper: @str_concat2(ptr %arena, ptr %a, i64 %alen, ptr %b, i64 %blen) -> ptr
; -----------------------------------------------------------------------------
define internal ptr @str_concat2(ptr %arena, ptr %a, i64 %alen, ptr %b, i64 %blen) {
entry:
  %tot = add i64 %alen, %blen
  %alloc_sz = add i64 %tot, 1
  %buf = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  %is_null = icmp eq ptr %buf, null
  br i1 %is_null, label %ret_null, label %copy

copy:
  %has_a = icmp sgt i64 %alen, 0
  br i1 %has_a, label %copy_a, label %chk_b

copy_a:
  call ptr @rt_memcpy(ptr %buf, ptr %a, i64 %alen)
  br label %chk_b

chk_b:
  %has_b = icmp sgt i64 %blen, 0
  br i1 %has_b, label %copy_b, label %finish

copy_b:
  %dst_b = getelementptr inbounds i8, ptr %buf, i64 %alen
  call ptr @rt_memcpy(ptr %dst_b, ptr %b, i64 %blen)
  br label %finish

finish:
  %nul_p = getelementptr inbounds i8, ptr %buf, i64 %tot
  store i8 0, ptr %nul_p, align 1
  ret ptr %buf

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Helper: @str_concat3(ptr %arena, ptr %a, i64 %alen, ptr %b, i64 %blen,
;                      ptr %c, i64 %clen) -> ptr
; -----------------------------------------------------------------------------
define internal ptr @str_concat3(ptr %arena, ptr %a, i64 %alen, ptr %b, i64 %blen, ptr %c, i64 %clen) {
entry:
  %ab = add i64 %alen, %blen
  %tot = add i64 %ab, %clen
  %alloc_sz = add i64 %tot, 1
  %buf = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  %is_null = icmp eq ptr %buf, null
  br i1 %is_null, label %ret_null, label %chk_a

chk_a:
  %has_a = icmp sgt i64 %alen, 0
  br i1 %has_a, label %copy_a, label %chk_b

copy_a:
  call ptr @rt_memcpy(ptr %buf, ptr %a, i64 %alen)
  br label %chk_b

chk_b:
  %has_b = icmp sgt i64 %blen, 0
  br i1 %has_b, label %copy_b, label %chk_c

copy_b:
  %dst_b = getelementptr inbounds i8, ptr %buf, i64 %alen
  call ptr @rt_memcpy(ptr %dst_b, ptr %b, i64 %blen)
  br label %chk_c

chk_c:
  %has_c = icmp sgt i64 %clen, 0
  br i1 %has_c, label %copy_c, label %finish

copy_c:
  %dst_c = getelementptr inbounds i8, ptr %buf, i64 %ab
  call ptr @rt_memcpy(ptr %dst_c, ptr %c, i64 %clen)
  br label %finish

finish:
  %nul_p = getelementptr inbounds i8, ptr %buf, i64 %tot
  store i8 0, ptr %nul_p, align 1
  ret ptr %buf

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Helper: @extract_dir(ptr %arena, ptr %path, i64 %path_len, ptr %out_dir_len) -> ptr
; Extracts directory prefix including trailing '/', or "" if no '/'.
; -----------------------------------------------------------------------------
define internal ptr @extract_dir(ptr %arena, ptr %path, i64 %path_len, ptr %out_dir_len) #0 {
entry:
  %empty = icmp sle i64 %path_len, 0
  br i1 %empty, label %no_dir, label %scan_init

scan_init:
  %start = sub i64 %path_len, 1
  br label %scan_loop

scan_loop:
  %i = phi i64 [ %start, %scan_init ], [ %i_prev, %scan_cont ]
  %p = getelementptr inbounds i8, ptr %path, i64 %i
  %ch = load i8, ptr %p, align 1
  %is_slash = icmp eq i8 %ch, 47
  br i1 %is_slash, label %found, label %scan_cont

scan_cont:
  %i_prev = sub i64 %i, 1
  %more = icmp sge i64 %i_prev, 0
  br i1 %more, label %scan_loop, label %no_dir

found:
  %dlen = add i64 %i, 1
  store i64 %dlen, ptr %out_dir_len, align 8
  %alloc_sz = add i64 %dlen, 1
  %buf = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  %is_null = icmp eq ptr %buf, null
  br i1 %is_null, label %no_dir, label %copy_dir

copy_dir:
  call ptr @rt_memcpy(ptr %buf, ptr %path, i64 %dlen)
  %nul = getelementptr inbounds i8, ptr %buf, i64 %dlen
  store i8 0, ptr %nul, align 1
  ret ptr %buf

no_dir:
  store i64 0, ptr %out_dir_len, align 8
  ret ptr @.str_empty
}

; -----------------------------------------------------------------------------
; Helper: @is_stdlib_module(ptr %name, i64 %len) -> i1
; -----------------------------------------------------------------------------
; A TLA+ module's top-level name must equal its .tla file's basename.
define internal i1 @module_name_matches_path(ptr %mod, ptr %path, i64 %path_len) {
entry:
  %short_path = icmp slt i64 %path_len, 4
  br i1 %short_path, label %ret_false, label %module_name

module_name:
  %module_sym_p = getelementptr inbounds %Module, ptr %mod, i32 0, i32 0
  %module_sym = load i32, ptr %module_sym_p, align 4
  %module_len_p = alloca i64, align 8
  store i64 0, ptr %module_len_p, align 8
  %module_text = call ptr @intern_get_str(i32 %module_sym, ptr %module_len_p)
  %module_null = icmp eq ptr %module_text, null
  br i1 %module_null, label %ret_false, label %scan_init

scan_init:
  %last = sub i64 %path_len, 1
  br label %scan

scan:
  %i = phi i64 [ %last, %scan_init ], [ %prev, %scan_continue ]
  %ch_p = getelementptr inbounds i8, ptr %path, i64 %i
  %ch = load i8, ptr %ch_p, align 1
  %is_slash = icmp eq i8 %ch, 47
  %is_backslash = icmp eq i8 %ch, 92
  %is_separator = or i1 %is_slash, %is_backslash
  br i1 %is_separator, label %scan_found, label %scan_continue

scan_continue:
  %prev = sub i64 %i, 1
  %has_prev = icmp sge i64 %prev, 0
  br i1 %has_prev, label %scan, label %scan_no_separator

scan_found:
  %base_start_sep = add i64 %i, 1
  br label %compare

scan_no_separator:
  br label %compare

compare:
  %base_start = phi i64 [ %base_start_sep, %scan_found ], [ 0, %scan_no_separator ]
  %base_len_with_ext = sub i64 %path_len, %base_start
  %base_len = sub i64 %base_len_with_ext, 4
  %module_len = load i64, ptr %module_len_p, align 8
  %same_len = icmp eq i64 %module_len, %base_len
  br i1 %same_len, label %compare_bytes, label %ret_false

compare_bytes:
  %base_ptr = getelementptr inbounds i8, ptr %path, i64 %base_start
  %cmp = call i32 @rt_memcmp(ptr %module_text, ptr %base_ptr, i64 %module_len)
  %same = icmp eq i32 %cmp, 0
  ret i1 %same

ret_false:
  ret i1 false
}

; -----------------------------------------------------------------------------
; Helper: @is_stdlib_module(ptr %name, i64 %len) -> i1
; -----------------------------------------------------------------------------
define internal i1 @is_stdlib_module(ptr %name, i64 %len) {
entry:
  %c1 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Naturals, i64 8)
  br i1 %c1, label %yes, label %t2
t2:
  %c2 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Integers, i64 8)
  br i1 %c2, label %yes, label %t3
t3:
  %c3 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Sequences, i64 9)
  br i1 %c3, label %yes, label %t4
t4:
  %c4 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_FiniteSets, i64 10)
  br i1 %c4, label %yes, label %t5
t5:
  %c5 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_TLC, i64 3)
  br i1 %c5, label %yes, label %t6
t6:
  %c6 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Bags, i64 4)
  br i1 %c6, label %yes, label %t7
t7:
  %c7 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Reals, i64 5)
  br i1 %c7, label %yes, label %t8
t8:
  %c8 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_TLAPS, i64 5)
  br i1 %c8, label %yes, label %t9
t9:
  %c9 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Toolbox, i64 7)
  br i1 %c9, label %yes, label %t10
t10:
  %c10 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Randomization, i64 13)
  br i1 %c10, label %yes, label %t11
t11:
  %c11 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_SequencesExt, i64 12)
  br i1 %c11, label %yes, label %t12
t12:
  %c12 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_FiniteSetsExt, i64 13)
  br i1 %c12, label %yes, label %t13
t13:
  %c13 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Functions, i64 9)
  br i1 %c13, label %yes, label %t14
t14:
  %c14 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_BagsExt, i64 7)
  br i1 %c14, label %yes, label %t15
t15:
  %c15 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Graphs, i64 6)
  br i1 %c15, label %yes, label %t16
t16:
  %c16 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Relations, i64 9)
  br i1 %c16, label %yes, label %t17
t17:
  %c17 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Bitwise, i64 7)
  br i1 %c17, label %yes, label %t18
t18:
  %c18 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Json, i64 4)
  br i1 %c18, label %yes, label %t19
t19:
  %c19 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_CSV, i64 3)
  br i1 %c19, label %yes, label %t20
t20:
  %c20 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_TLCExt, i64 6)
  br i1 %c20, label %yes, label %t21
t21:
  %c21 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_IOUtils, i64 7)
  br i1 %c21, label %yes, label %t22
t22:
  %c22 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_SVG, i64 3)
  br i1 %c22, label %yes, label %t23
t23:
  %c23 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Statistics, i64 10)
  br i1 %c23, label %yes, label %t24
t24:
  %c24 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_VectorClocks, i64 12)
  br i1 %c24, label %yes, label %t25
t25:
  %c25 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_DyadicRat, i64 15)
  br i1 %c25, label %yes, label %t26
t26:
  %c26 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_UndirGraphs, i64 16)
  br i1 %c26, label %yes, label %t27
t27:
  %c27 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Relation, i64 8)
  br i1 %c27, label %yes, label %t28
t28:
  %c28 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Apalache, i64 8)
  br i1 %c28, label %yes, label %t29
t29:
  %c29 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_FinSetThm, i64 17)
  br i1 %c29, label %yes, label %t30
t30:
  %c30 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_NatInd, i64 17)
  br i1 %c30, label %yes, label %t31
t31:
  %c31 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_WFInd, i64 20)
  br i1 %c31, label %yes, label %t32
t32:
  %c32 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_SeqThm, i64 16)
  br i1 %c32, label %yes, label %t33
t33:
  %c33 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_FuncThm, i64 16)
  br i1 %c33, label %yes, label %t34
t34:
  %c34 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_GraphThm, i64 13)
  br i1 %c34, label %yes, label %t35
t35:
  %c35 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_FinSetExtThm, i64 21)
  br i1 %c35, label %yes, label %t36
t36:
  %c36 = call i1 @rt_streq(ptr %name, i64 %len, ptr @.std_Pigeonhole, i64 10)
  ret i1 %c36
yes:
  ret i1 true
}

; -----------------------------------------------------------------------------
; Helper: @subs_buf_find(ptr %subs_buf, i32 %sym_id) -> ptr
; Returns %Module* with name_sym == sym_id if already in subs_buf, else null.
; -----------------------------------------------------------------------------
define internal ptr @subs_buf_find(ptr %subs_buf, i32 %sym_id) {
entry:
  %p_data = getelementptr inbounds %Buf, ptr %subs_buf, i32 0, i32 0
  %p_len  = getelementptr inbounds %Buf, ptr %subs_buf, i32 0, i32 1
  %data = load ptr, ptr %p_data, align 8
  %bytes = load i64, ptr %p_len, align 8
  %cnt = ashr i64 %bytes, 3
  %has_any = icmp sgt i64 %cnt, 0
  br i1 %has_any, label %loop, label %not_found

loop:
  %i = phi i64 [ 0, %entry ], [ %i_next, %cont ]
  %slot = getelementptr inbounds ptr, ptr %data, i64 %i
  %sub = load ptr, ptr %slot, align 8
  %p_name = getelementptr inbounds %Module, ptr %sub, i32 0, i32 0
  %sname = load i32, ptr %p_name, align 4
  %eq = icmp eq i32 %sname, %sym_id
  br i1 %eq, label %found, label %cont

cont:
  %i_next = add i64 %i, 1
  %more = icmp slt i64 %i_next, %cnt
  br i1 %more, label %loop, label %not_found

found:
  ret ptr %sub

not_found:
  ret ptr null
}

; -----------------------------------------------------------------------------
; Helper: @merge_i32_syms(ptr %arena, ptr %dst_arr, i32 %dst_n,
;                         ptr %src_arr, i32 %src_n, ptr %out_new_n) -> ptr
; Merges src_arr into dst_arr without duplicates.
; -----------------------------------------------------------------------------
define internal ptr @merge_i32_syms(ptr %arena, ptr %dst_arr, i32 %dst_n, ptr %src_arr, i32 %src_n, ptr %out_new_n) {
entry:
  %no_src = icmp sle i32 %src_n, 0
  br i1 %no_src, label %keep_dst, label %alloc_new

keep_dst:
  store i32 %dst_n, ptr %out_new_n, align 4
  ret ptr %dst_arr

alloc_new:
  %dst64 = sext i32 %dst_n to i64
  %src64 = sext i32 %src_n to i64
  %max_n = add i64 %dst64, %src64
  %bytes = shl i64 %max_n, 2
  %new_arr = call ptr @arena_alloc(ptr %arena, i64 %bytes)
  %is_null = icmp eq ptr %new_arr, null
  br i1 %is_null, label %keep_dst, label %copy_dst

copy_dst:
  %has_dst = icmp sgt i64 %dst64, 0
  br i1 %has_dst, label %do_copy_dst, label %merge_init

do_copy_dst:
  %dst_bytes = shl i64 %dst64, 2
  call ptr @rt_memcpy(ptr %new_arr, ptr %dst_arr, i64 %dst_bytes)
  br label %merge_init

merge_init:
  %cur_n_p = alloca i64, align 8
  store i64 %dst64, ptr %cur_n_p, align 8
  br label %outer

outer:
  %si = phi i64 [ 0, %merge_init ], [ %si_next, %outer_cont ]
  %sp = getelementptr inbounds i32, ptr %src_arr, i64 %si
  %sym = load i32, ptr %sp, align 4
  %cur_n = load i64, ptr %cur_n_p, align 8
  %has_cur = icmp sgt i64 %cur_n, 0
  br i1 %has_cur, label %inner, label %append

inner:
  %di = phi i64 [ 0, %outer ], [ %di_next, %inner_cont ]
  %dp = getelementptr inbounds i32, ptr %new_arr, i64 %di
  %dsym = load i32, ptr %dp, align 4
  %dup = icmp eq i32 %dsym, %sym
  br i1 %dup, label %outer_cont, label %inner_cont

inner_cont:
  %di_next = add i64 %di, 1
  %inner_more = icmp slt i64 %di_next, %cur_n
  br i1 %inner_more, label %inner, label %append

append:
  %ap = getelementptr inbounds i32, ptr %new_arr, i64 %cur_n
  store i32 %sym, ptr %ap, align 4
  %new_cur_n = add i64 %cur_n, 1
  store i64 %new_cur_n, ptr %cur_n_p, align 8
  br label %outer_cont

outer_cont:
  %si_next = add i64 %si, 1
  %outer_more = icmp slt i64 %si_next, %src64
  br i1 %outer_more, label %outer, label %done

done:
  %final_n64 = load i64, ptr %cur_n_p, align 8
  %final_n32 = trunc i64 %final_n64 to i32
  store i32 %final_n32, ptr %out_new_n, align 4
  ret ptr %new_arr
}

; -----------------------------------------------------------------------------
; Helper: @load_sub_file(ptr %arena, ptr %dir, i64 %dir_len, ptr %name,
;                        i64 %name_len, i32 %depth, ptr %out_mod) -> i32
; Loads, lexes, parses, and recursively resolves a sub-module .tla file.
; Returns 0 on success, 150 on error.
; -----------------------------------------------------------------------------

; Searches colon-separated directory list %lib_str for <dir>/<name>.tla
define internal ptr @try_read_from_lib(ptr %arena, ptr %lib_str, ptr %name, i64 %name_len, ptr %out_path, ptr %out_len) {
entry:
  %is_null = icmp eq ptr %lib_str, null
  br i1 %is_null, label %not_found, label %dir_loop

dir_loop:
  %cur = phi ptr [ %lib_str, %entry ], [ %next_start, %adv_col ]
  %ch0 = load i8, ptr %cur, align 1
  %at_end = icmp eq i8 %ch0, 0
  br i1 %at_end, label %not_found, label %find_sep

find_sep:
  %dlen = phi i64 [ 0, %dir_loop ], [ %dlen1, %find_sep_step ]
  %cp = getelementptr inbounds i8, ptr %cur, i64 %dlen
  %c = load i8, ptr %cp, align 1
  %is_col = icmp eq i8 %c, 58 ; ':'
  %is_nul = icmp eq i8 %c, 0
  %stop = or i1 %is_col, %is_nul
  br i1 %stop, label %chk_nonempty, label %find_sep_step

find_sep_step:
  %dlen1 = add i64 %dlen, 1
  br label %find_sep

chk_nonempty:
  %has_d = icmp sgt i64 %dlen, 0
  br i1 %has_d, label %build_dir, label %next_dir

build_dir:
  %last_i = sub i64 %dlen, 1
  %last_p = getelementptr inbounds i8, ptr %cur, i64 %last_i
  %last_c = load i8, ptr %last_p, align 1
  %has_sl = icmp eq i8 %last_c, 47 ; '/'
  br i1 %has_sl, label %build_no_sl, label %build_add_sl

build_add_sl:
  %dir_sl = call ptr @str_concat2(ptr %arena, ptr %cur, i64 %dlen, ptr @.str_slash, i64 1)
  %dlen_sl = add i64 %dlen, 1
  br label %build_full

build_no_sl:
  br label %build_full

build_full:
  %d_ptr = phi ptr [ %dir_sl, %build_add_sl ], [ %cur, %build_no_sl ]
  %d_len = phi i64 [ %dlen_sl, %build_add_sl ], [ %dlen, %build_no_sl ]
  %cand = call ptr @str_concat3(ptr %arena, ptr %d_ptr, i64 %d_len, ptr %name, i64 %name_len, ptr @.str_ext_tla, i64 4)
  %c_null = icmp eq ptr %cand, null
  br i1 %c_null, label %next_dir, label %try_open

try_open:
  store i64 0, ptr %out_len, align 8
  %src = call ptr @io_read_file(ptr %arena, ptr %cand, ptr %out_len)
  %ok = icmp ne ptr %src, null
  br i1 %ok, label %found, label %next_dir

found:
  store ptr %cand, ptr %out_path, align 8
  ret ptr %src

next_dir:
  br i1 %is_nul, label %not_found, label %adv_col

adv_col:
  %adv = add i64 %dlen, 1
  %next_start = getelementptr inbounds i8, ptr %cur, i64 %adv
  br label %dir_loop

not_found:
  ret ptr null
}

define internal i32 @load_sub_file(ptr %arena, ptr %dir, i64 %dir_len, ptr %name, i64 %name_len, i32 %depth, ptr %out_mod) {
entry:
  %sub_len_p = alloca i64, align 8
  %sub_ntok_p = alloca i64, align 8
  store i64 0, ptr %sub_len_p, align 8
  store i64 0, ptr %sub_ntok_p, align 8

  %path = call ptr @str_concat3(ptr %arena, ptr %dir, i64 %dir_len, ptr %name, i64 %name_len, ptr @.str_ext_tla, i64 4)
  %p_null = icmp eq ptr %path, null
  br i1 %p_null, label %fail, label %do_read

do_read:
  %found_path_p = alloca ptr, align 8
  store ptr %path, ptr %found_path_p, align 8
  %src0 = call ptr @io_read_file(ptr %arena, ptr %path, ptr %sub_len_p)
  %s0_ok = icmp ne ptr %src0, null
  br i1 %s0_ok, label %have_src, label %try_cli_lib

try_cli_lib:
  %cli_lib = load ptr, ptr @g_tla_lib_cli, align 8
  %src1 = call ptr @try_read_from_lib(ptr %arena, ptr %cli_lib, ptr %name, i64 %name_len, ptr %found_path_p, ptr %sub_len_p)
  %s1_ok = icmp ne ptr %src1, null
  br i1 %s1_ok, label %have_src, label %try_env_lib

try_env_lib:
  %env_lib = load ptr, ptr @g_tla_lib_env, align 8
  %src2 = call ptr @try_read_from_lib(ptr %arena, ptr %env_lib, ptr %name, i64 %name_len, ptr %found_path_p, ptr %sub_len_p)
  %s2_ok = icmp ne ptr %src2, null
  br i1 %s2_ok, label %have_src, label %chk_std_fallback

chk_std_fallback:
  %is_std_fb = call i1 @is_stdlib_module(ptr %name, i64 %name_len)
  br i1 %is_std_fb, label %ret_std_ok, label %err_read

ret_std_ok:
  store ptr null, ptr %out_mod, align 8
  ret i32 0

have_src:
  %src = phi ptr [ %src0, %do_read ], [ %src1, %try_cli_lib ], [ %src2, %try_env_lib ]
  %f_path = load ptr, ptr %found_path_p, align 8
  %qs_ext = load i32, ptr @g_quiet_stdout, align 4
  %qs_ext_b = icmp eq i32 %qs_ext, 0
  br i1 %qs_ext_b, label %have_src_p, label %do_lex
have_src_p:
  call void @io_write_cstr(i32 1, ptr @.str_parsing)
  call void @io_write_cstr(i32 1, ptr %f_path)
  call void @io_write_nl(i32 1)
  br label %do_lex

err_read:
  call void @io_write_cstr(i32 2, ptr @.err_read_spec)
  call void @io_write_cstr(i32 2, ptr %path)
  call void @io_write_nl(i32 2)
  ret i32 150

do_lex:
  %slen = load i64, ptr %sub_len_p, align 8
  %toks = call ptr @lex_tla(ptr %arena, ptr %src, i64 %slen, ptr %sub_ntok_p)
  %t_null = icmp eq ptr %toks, null
  br i1 %t_null, label %err_lex, label %do_parse

err_lex:
  call void @io_write_cstr(i32 2, ptr @.err_lex_spec)
  call void @io_write_cstr(i32 2, ptr %path)
  call void @io_write_nl(i32 2)
  ret i32 150

do_parse:
  %ntoks = load i64, ptr %sub_ntok_p, align 8
  %sub_mod = call ptr @parse_module(ptr %arena, ptr %toks, i64 %ntoks)
  %m_null = icmp eq ptr %sub_mod, null
  br i1 %m_null, label %err_parse, label %check_sub_name

check_sub_name:
  %path_len = call i64 @rt_strlen(ptr %path)
  %sub_name_ok = call i1 @module_name_matches_path(ptr %sub_mod, ptr %path, i64 %path_len)
  br i1 %sub_name_ok, label %check_sub_recursive, label %err_module_name

err_module_name:
  call void @io_write_cstr(i32 2, ptr @.err_module_name)
  call void @io_write_cstr(i32 2, ptr %path)
  call void @io_write_nl(i32 2)
  ret i32 150

check_sub_recursive:
  %sub_rec_rc = call i32 @sany_check_recursive(ptr %sub_mod)
  %sub_rec_bad = icmp ne i32 %sub_rec_rc, 0
  br i1 %sub_rec_bad, label %fail, label %do_recurse

err_parse:
  call void @io_write_cstr(i32 2, ptr @.err_parse_spec)
  call void @io_write_cstr(i32 2, ptr %path)
  call void @io_write_nl(i32 2)
  ret i32 150

do_recurse:
  %next_d = add i32 %depth, 1
  %rrc = call i32 @load_module_recursive(ptr %arena, ptr %dir, i64 %dir_len, ptr %sub_mod, i32 %next_d)
  %rerr = icmp ne i32 %rrc, 0
  br i1 %rerr, label %ret_rrc, label %ok

ret_rrc:
  ret i32 %rrc

ok:
  store ptr %sub_mod, ptr %out_mod, align 8
  ret i32 0

fail:
  ret i32 150
}

; -----------------------------------------------------------------------------
; Helper: @load_module_recursive(ptr %arena, ptr %dir, i64 %dir_len,
;                                ptr %mod, i32 %depth) -> i32
; Resolves EXTENDS and INSTANCE sub-modules into mod->sub_modules, and merges
; EXTENDS variables/constants into mod.
; -----------------------------------------------------------------------------
define internal i32 @load_module_recursive(ptr %arena, ptr %dir, i64 %dir_len, ptr %mod, i32 %depth) {
entry:
  %too_deep = icmp sgt i32 %depth, 16
  br i1 %too_deep, label %ok_early, label %setup

ok_early:
  ret i32 0

setup:
  %subs_buf = alloca %Buf, align 8
  %name_len_p = alloca i64, align 8
  %sub_mod_p = alloca ptr, align 8
  %new_cnt_p = alloca i32, align 4
  %brc = call i32 @buf_init(ptr %subs_buf, i64 256)
  %berr = icmp slt i32 %brc, 0
  br i1 %berr, label %fail_no_free, label %seed_inline_subs

seed_inline_subs:
  ; Preserve inline submodules parsed inside this module (e.g. ---- MODULE Inner ----)
  %p_pre_arr = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %p_pre_cnt = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  %pre_arr = load ptr, ptr %p_pre_arr, align 8
  %pre_cnt = load i64, ptr %p_pre_cnt, align 8
  %has_pre = icmp sgt i64 %pre_cnt, 0
  br i1 %has_pre, label %pre_loop, label %ext_init

pre_loop:
  %pi = phi i64 [ 0, %seed_inline_subs ], [ %pi_next, %pre_cont ]
  %pp = getelementptr inbounds ptr, ptr %pre_arr, i64 %pi
  %pmod = load ptr, ptr %pp, align 8
  %pm_null = icmp eq ptr %pmod, null
  br i1 %pm_null, label %pre_cont, label %pre_push

pre_push:
  call i32 @buf_push_ptr(ptr %subs_buf, ptr %pmod)
  br label %pre_cont

pre_cont:
  %pi_next = add i64 %pi, 1
  %pre_more = icmp slt i64 %pi_next, %pre_cnt
  br i1 %pre_more, label %pre_loop, label %ext_init

fail_no_free:
  ret i32 150

; --- Pass 1: EXTENDS ---
ext_init:
  %p_num_ext = getelementptr inbounds %Module, ptr %mod, i32 0, i32 4
  %p_ext_arr = getelementptr inbounds %Module, ptr %mod, i32 0, i32 7
  %num_ext32 = load i32, ptr %p_num_ext, align 4
  %num_ext = sext i32 %num_ext32 to i64
  %ext_arr = load ptr, ptr %p_ext_arr, align 8
  %has_ext = icmp sgt i64 %num_ext, 0
  br i1 %has_ext, label %ext_loop, label %inst_init

ext_loop:
  %ei = phi i64 [ 0, %ext_init ], [ %ei_next, %ext_cont ]
  %ep = getelementptr inbounds i32, ptr %ext_arr, i64 %ei
  %esym = load i32, ptr %ep, align 4
  store i64 0, ptr %name_len_p, align 8
  %ename = call ptr @intern_get_str(i32 %esym, ptr %name_len_p)
  %en_null = icmp eq ptr %ename, null
  br i1 %en_null, label %ext_cont, label %ext_chk_std

ext_chk_std:
  %elen = load i64, ptr %name_len_p, align 8
  br label %ext_chk_dup

ext_chk_dup:
  %existing_ext = call ptr @subs_buf_find(ptr %subs_buf, i32 %esym)
  %already = icmp ne ptr %existing_ext, null
  br i1 %already, label %ext_merge, label %ext_load

ext_load:
  store ptr null, ptr %sub_mod_p, align 8
  %lrc = call i32 @load_sub_file(ptr %arena, ptr %dir, i64 %dir_len, ptr %ename, i64 %elen, i32 %depth, ptr %sub_mod_p)
  %lerr = icmp ne i32 %lrc, 0
  br i1 %lerr, label %fail_free, label %ext_add

ext_add:
  %smod0 = load ptr, ptr %sub_mod_p, align 8
  %smod_null = icmp eq ptr %smod0, null
  br i1 %smod_null, label %ext_cont, label %ext_add_do

ext_add_do:
  call i32 @buf_push_ptr(ptr %subs_buf, ptr %smod0)
  br label %ext_merge

ext_merge:
  %smod = phi ptr [ %existing_ext, %ext_chk_dup ], [ %smod0, %ext_add_do ]

  ; Merge sub-module's VARIABLES into mod
  %p_m_nv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 1
  %p_m_vs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 2
  %p_s_nv = getelementptr inbounds %Module, ptr %smod, i32 0, i32 1
  %p_s_vs = getelementptr inbounds %Module, ptr %smod, i32 0, i32 2
  %m_nv = load i32, ptr %p_m_nv, align 4
  %m_vs = load ptr, ptr %p_m_vs, align 8
  %s_nv = load i32, ptr %p_s_nv, align 4
  %s_vs = load ptr, ptr %p_s_vs, align 8
  %merged_vs = call ptr @merge_i32_syms(ptr %arena, ptr %m_vs, i32 %m_nv, ptr %s_vs, i32 %s_nv, ptr %new_cnt_p)
  %new_nv = load i32, ptr %new_cnt_p, align 4
  store i32 %new_nv, ptr %p_m_nv, align 4
  store ptr %merged_vs, ptr %p_m_vs, align 8

  ; Merge sub-module's CONSTANTS into mod
  %p_m_nc = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %p_m_cs = getelementptr inbounds %Module, ptr %mod, i32 0, i32 5
  %p_s_nc = getelementptr inbounds %Module, ptr %smod, i32 0, i32 3
  %p_s_cs = getelementptr inbounds %Module, ptr %smod, i32 0, i32 5
  %m_nc = load i32, ptr %p_m_nc, align 4
  %m_cs = load ptr, ptr %p_m_cs, align 8
  %s_nc = load i32, ptr %p_s_nc, align 4
  %s_cs = load ptr, ptr %p_s_cs, align 8
  %merged_cs = call ptr @merge_i32_syms(ptr %arena, ptr %m_cs, i32 %m_nc, ptr %s_cs, i32 %s_nc, ptr %new_cnt_p)
  %new_nc = load i32, ptr %new_cnt_p, align 4
  store i32 %new_nc, ptr %p_m_nc, align 4
  store ptr %merged_cs, ptr %p_m_cs, align 8
  br label %ext_cont

ext_cont:
  %ei_next = add i64 %ei, 1
  %ext_more = icmp slt i64 %ei_next, %num_ext
  br i1 %ext_more, label %ext_loop, label %inst_init

; --- Pass 2: INSTANCE ---
inst_init:
  %p_inst_arr = getelementptr inbounds %Module, ptr %mod, i32 0, i32 10
  %p_num_inst = getelementptr inbounds %Module, ptr %mod, i32 0, i32 11
  %inst_arr = load ptr, ptr %p_inst_arr, align 8
  %num_inst = load i64, ptr %p_num_inst, align 8
  %has_inst = icmp sgt i64 %num_inst, 0
  br i1 %has_inst, label %inst_loop, label %commit_subs

inst_loop:
  %ii = phi i64 [ 0, %inst_init ], [ %ii_next, %inst_cont ]
  %ip = getelementptr inbounds ptr, ptr %inst_arr, i64 %ii
  %inode = load ptr, ptr %ip, align 8
  %in_null = icmp eq ptr %inode, null
  br i1 %in_null, label %inst_cont, label %inst_get_sym

inst_get_sym:
  %p_isym = getelementptr inbounds %AstNode, ptr %inode, i32 0, i32 1
  %isym = load i32, ptr %p_isym, align 4
  store i64 0, ptr %name_len_p, align 8
  %iname = call ptr @intern_get_str(i32 %isym, ptr %name_len_p)
  %inm_null = icmp eq ptr %iname, null
  br i1 %inm_null, label %inst_cont, label %inst_chk_std

inst_chk_std:
  %ilen = load i64, ptr %name_len_p, align 8
  br label %inst_chk_dup

inst_chk_dup:
  %existing_inst = call ptr @subs_buf_find(ptr %subs_buf, i32 %isym)
  %i_dup = icmp ne ptr %existing_inst, null
  br i1 %i_dup, label %inst_cont, label %inst_load

inst_load:
  store ptr null, ptr %sub_mod_p, align 8
  %ilrc = call i32 @load_sub_file(ptr %arena, ptr %dir, i64 %dir_len, ptr %iname, i64 %ilen, i32 %depth, ptr %sub_mod_p)
  %ilerr = icmp ne i32 %ilrc, 0
  br i1 %ilerr, label %fail_free, label %inst_add

inst_add:
  %ismod = load ptr, ptr %sub_mod_p, align 8
  %ismod_null = icmp eq ptr %ismod, null
  br i1 %ismod_null, label %inst_chk_fn_stdlib, label %inst_add_do

inst_chk_fn_stdlib:
  %inst_is_fn = call i1 @rt_streq(ptr %iname, i64 %ilen, ptr @.std_Functions, i64 9)
  br i1 %inst_is_fn, label %inst_err_fn, label %inst_cont

inst_err_fn:
  call void @io_write_cstr(i32 2, ptr @.err_read_spec)
  call void @io_write_cstr(i32 2, ptr @.std_Functions)
  call void @io_write_cstr(i32 2, ptr @.str_ext_tla)
  call void @io_write_nl(i32 2)
  br label %fail_free

inst_add_do:
  call i32 @buf_push_ptr(ptr %subs_buf, ptr %ismod)
  br label %inst_cont

inst_cont:
  %ii_next = add i64 %ii, 1
  %inst_more = icmp slt i64 %ii_next, %num_inst
  br i1 %inst_more, label %inst_loop, label %commit_subs

; --- Commit sub_modules array into %Module ---
commit_subs:
  %p_sb_data = getelementptr inbounds %Buf, ptr %subs_buf, i32 0, i32 0
  %p_sb_len  = getelementptr inbounds %Buf, ptr %subs_buf, i32 0, i32 1
  %sb_data  = load ptr, ptr %p_sb_data, align 8
  %sb_bytes = load i64, ptr %p_sb_len, align 8
  %sb_cnt   = ashr i64 %sb_bytes, 3
  %has_subs = icmp sgt i64 %sb_cnt, 0
  br i1 %has_subs, label %copy_subs, label %done_ok

copy_subs:
  %arr = call ptr @arena_alloc(ptr %arena, i64 %sb_bytes)
  %a_null = icmp eq ptr %arr, null
  br i1 %a_null, label %fail_free, label %store_subs

store_subs:
  call ptr @rt_memcpy(ptr %arr, ptr %sb_data, i64 %sb_bytes)
  %p_sub_arr = getelementptr inbounds %Module, ptr %mod, i32 0, i32 12
  %p_sub_cnt = getelementptr inbounds %Module, ptr %mod, i32 0, i32 13
  store ptr %arr, ptr %p_sub_arr, align 8
  store i64 %sb_cnt, ptr %p_sub_cnt, align 8
  br label %done_ok

done_ok:
  call void @buf_free(ptr %subs_buf)
  ret i32 0

fail_free:
  call void @buf_free(ptr %subs_buf)
  ret i32 150
}

; -----------------------------------------------------------------------------
; Helper: @flag_takes_value(ptr %arg) -> i1
; Returns true for TLC flags that consume a single following argument (no-op).
; -----------------------------------------------------------------------------
define internal i1 @flag_takes_value(ptr %arg) {
entry:
  %c2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_metadir)
  br i1 %c2, label %yes, label %t4
t4:
  %c4 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_aril)
  br i1 %c4, label %yes, label %t5
t5:
  %c5 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_fp)
  br i1 %c5, label %yes, label %t6
t6:
  %c6 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_fpmem)
  br i1 %c6, label %yes, label %t7
t7:
  %c7 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_fpbits)
  br i1 %c7, label %yes, label %t8
t8:
  %c8 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_checkpoint)
  br i1 %c8, label %yes, label %t9
t9:
  %c9 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_coverage)
  br i1 %c9, label %yes, label %t10
t10:
  br label %t11
t11:
  %c11 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_dfid)
  br i1 %c11, label %yes, label %t12
t12:
  %c12 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_lncheck)
  br i1 %c12, label %yes, label %t13
t13:
  %c13 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_userFile)
  br i1 %c13, label %yes, label %t14
t14:
  %c14 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_recover)
  br i1 %c14, label %yes, label %t15
t15:
  %c15 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_postCondition)
  ret i1 %c15
yes:
  ret i1 true
}

; -----------------------------------------------------------------------------
; Helper: @flag_is_noop(ptr %arg) -> i1
; Returns true for TLC boolean flags accepted as no-ops.
; -----------------------------------------------------------------------------
define internal i1 @flag_is_noop(ptr %arg) {
entry:
  %c1 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_cleanup)
  br i1 %c1, label %yes, label %t2
t2:
  %c2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_modelcheck)
  br i1 %c2, label %yes, label %t6
t6:
  %c6 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_debug)
  br i1 %c6, label %yes, label %t7
t7:
  %c7 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gzip)
  br i1 %c7, label %yes, label %t8
t8:
  %c8 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_view)
  ret i1 %c8
yes:
  ret i1 true
}

; -----------------------------------------------------------------------------
; Exported Entrypoint: @irontla_main(i32 %argc, ptr %argv) -> i32
; -----------------------------------------------------------------------------
define i32 @irontla_main(i32 %argc, ptr %argv) {
entry:
  %perm_arena   = alloca %Arena, align 8
  %state_arena  = alloca %Arena, align 8

  %spec_arg_p   = alloca ptr, align 8
  %cfg_arg_p    = alloca ptr, align 8
  %deadlock_off_p = alloca i32, align 4
  %workers_p    = alloca i32, align 4
  %no_trace_p   = alloca i32, align 4
  %aot_path_p   = alloca ptr, align 8
  %emit_mlir_p  = alloca ptr, align 8
  %gpu_mode_p   = alloca i32, align 4
  %gpu_tmp_mlir = alloca [512 x i8], align 1
  %gpu_tmp_vis  = alloca [512 x i8], align 1
  %gpu_mlir_active = alloca i32, align 4
  store i32 0, ptr %gpu_mlir_active, align 4
  %gpu_rep_p    = alloca i32, align 4
  %gpu_rep_json_p = alloca i32, align 4
  %gpu_be_p     = alloca ptr, align 8
  %subcmd_p     = alloca i32, align 4 ; 0=tlc, 1=sany, 2=pcal, 3=repl
  %simulate_p   = alloca i32, align 4
  %sim_num_p    = alloca i64, align 8
  %seed_p       = alloca i64, align 8
  %has_seed_p   = alloca i32, align 4
  %difftrace_p  = alloca i32, align 4
  %continue_p   = alloca i32, align 4
  %tool_p       = alloca i32, align 4
  %dump_dot_p   = alloca ptr, align 8
  %dump_json_p  = alloca ptr, align 8
  %diskfp_p     = alloca ptr, align 8
  %diskpool_p   = alloca ptr, align 8
  %max_depth_p  = alloca i64, align 8
  %cli_flags_p  = alloca i32, align 4
  %arg_idx_p    = alloca i32, align 4
  %ok_p         = alloca i1, align 1
  %tex_out_p    = alloca ptr, align 8
  %ckpt_p       = alloca ptr, align 8
  %recover_p    = alloca ptr, align 8
  %coverage_p   = alloca i64, align 8
  %dfid_p       = alloca i64, align 8
  %gen_te_p     = alloca i32, align 4
  %disktr_p     = alloca ptr, align 8
  %smt_mode_p   = alloca i32, align 4
  %smt_len_p    = alloca i64, align 8
  %emit_smt_p   = alloca ptr, align 8
  %apa_init_p   = alloca ptr, align 8
  %apa_next_p   = alloca ptr, align 8
  %apa_inv_p    = alloca ptr, align 8

  %src_len_p    = alloca i64, align 8
  %ntok_p       = alloca i64, align 8
  %cfg_len_p    = alloca i64, align 8
  %cfg_ntok_p   = alloca i64, align 8
  %dir_len_p    = alloca i64, align 8

  store ptr null, ptr %spec_arg_p, align 8
  store ptr null, ptr %cfg_arg_p, align 8
  store i32 0, ptr %deadlock_off_p, align 4
  store i32 1, ptr %workers_p, align 4
  store i32 0, ptr %no_trace_p, align 4
  store ptr null, ptr %aot_path_p, align 8
  store ptr null, ptr %emit_mlir_p, align 8
  store i32 0, ptr %gpu_mode_p, align 4
  store i32 0, ptr %gpu_rep_p, align 4
  store i32 0, ptr %gpu_rep_json_p, align 4
  store ptr @.str_gpu_def_be, ptr %gpu_be_p, align 8
  store i32 0, ptr %subcmd_p, align 4
  store i32 0, ptr %simulate_p, align 4
  store i64 100, ptr %sim_num_p, align 8
  store i64 42, ptr %seed_p, align 8
  store i32 0, ptr %has_seed_p, align 4
  store i32 0, ptr %difftrace_p, align 4
  store i32 0, ptr %continue_p, align 4
  store i32 0, ptr %tool_p, align 4
  store ptr null, ptr %dump_dot_p, align 8
  store ptr null, ptr %dump_json_p, align 8
  store i64 1000000, ptr @g_max_set_size, align 8
  store ptr null, ptr %diskfp_p, align 8
  store ptr null, ptr %diskpool_p, align 8
  store i64 0, ptr %max_depth_p, align 8
  store i32 0, ptr %cli_flags_p, align 4
  store i32 1, ptr %arg_idx_p, align 4
  store ptr null, ptr %tex_out_p, align 8
  store ptr null, ptr %ckpt_p, align 8
  store ptr null, ptr %recover_p, align 8
  store i64 0, ptr %coverage_p, align 8
  store i64 0, ptr %dfid_p, align 8
  store i32 0, ptr %gen_te_p, align 4
  store ptr null, ptr %disktr_p, align 8
  store i32 0, ptr %smt_mode_p, align 4
  store i64 10, ptr %smt_len_p, align 8
  store ptr null, ptr %emit_smt_p, align 8
  store ptr null, ptr %apa_init_p, align 8
  store ptr null, ptr %apa_next_p, align 8
  store ptr null, ptr %apa_inv_p, align 8
  store ptr null, ptr @g_tla_lib_cli, align 8
  %env_tl = call ptr @sys_getenv(ptr @.env_tla_lib)
  store ptr %env_tl, ptr @g_tla_lib_env, align 8

  ; --- Check companion subcommand in argv[1] ---
  %has_a1 = icmp sgt i32 %argc, 1
  br i1 %has_a1, label %chk_subcmd, label %arg_loop

chk_subcmd:
  %a1_slot = getelementptr inbounds ptr, ptr %argv, i64 1
  %a1 = load ptr, ptr %a1_slot, align 8
  %is_sub_tlc = call i1 @rt_cstreq(ptr %a1, ptr @.sub_tlc)
  br i1 %is_sub_tlc, label %sub_strip_tlc, label %chk_sub_sany

sub_strip_tlc:
  store i32 2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_sub_sany:
  %is_sany1 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_sany1)
  %is_sany2 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_sany2)
  %is_sany = or i1 %is_sany1, %is_sany2
  br i1 %is_sany, label %set_sub_sany, label %chk_sub_pcal

set_sub_sany:
  store i32 1, ptr %subcmd_p, align 4
  store i32 2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_sub_pcal:
  %is_pcal1 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_pcal1)
  %is_pcal2 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_pcal2)
  %is_pcal = or i1 %is_pcal1, %is_pcal2
  br i1 %is_pcal, label %set_sub_pcal, label %chk_sub_repl

set_sub_pcal:
  store i32 2, ptr %subcmd_p, align 4
  store i32 2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_sub_repl:
  %is_repl1 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_repl1)
  %is_repl2 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_repl2)
  %is_repl = or i1 %is_repl1, %is_repl2
  br i1 %is_repl, label %set_sub_repl, label %chk_sub_tex

set_sub_repl:
  store i32 3, ptr %subcmd_p, align 4
  store i32 2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_sub_tex:
  %is_tex1 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_tex1)
  %is_tex2 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_tex2)
  %is_tex = or i1 %is_tex1, %is_tex2
  br i1 %is_tex, label %set_sub_tex, label %chk_sub_apa

set_sub_tex:
  store i32 4, ptr %subcmd_p, align 4
  store i32 2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_sub_apa:
  %is_apa1 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_apalache_mc)
  %is_apa2 = call i1 @rt_cstreq(ptr %a1, ptr @.sub_apalache)
  %is_apa = or i1 %is_apa1, %is_apa2
  br i1 %is_apa, label %set_sub_apa, label %arg_loop

set_sub_apa:
  store i32 1, ptr %smt_mode_p, align 4
  store i32 2, ptr %arg_idx_p, align 4
  %has_a2 = icmp sgt i32 %argc, 2
  br i1 %has_a2, label %chk_apa_sub2, label %arg_loop

chk_apa_sub2:
  %a2_slot = getelementptr inbounds ptr, ptr %argv, i64 2
  %a2 = load ptr, ptr %a2_slot, align 8
  %is_chk = call i1 @rt_cstreq(ptr %a2, ptr @.sub_check)
  %is_tc  = call i1 @rt_cstreq(ptr %a2, ptr @.sub_typecheck)
  %is_a2_cmd = or i1 %is_chk, %is_tc
  br i1 %is_a2_cmd, label %skip_apa_sub2, label %arg_loop

skip_apa_sub2:
  store i32 3, ptr %arg_idx_p, align 4
  br label %arg_loop

arg_loop:
  %idx = load i32, ptr %arg_idx_p, align 4
  %has_more = icmp slt i32 %idx, %argc
  br i1 %has_more, label %arg_body, label %args_done

arg_body:
  %idx64 = sext i32 %idx to i64
  %arg_slot = getelementptr inbounds ptr, ptr %argv, i64 %idx64
  %arg = load ptr, ptr %arg_slot, align 8
  %ch0 = load i8, ptr %arg, align 1
  %is_dash = icmp eq i8 %ch0, 45
  br i1 %is_dash, label %parse_flag, label %parse_pos

parse_pos:
  %cur_spec = load ptr, ptr %spec_arg_p, align 8
  %has_spec = icmp ne ptr %cur_spec, null
  br i1 %has_spec, label %pos_second, label %set_spec

pos_second:
  %pos_sc = load i32, ptr %subcmd_p, align 4
  %pos_is_tex = icmp eq i32 %pos_sc, 4
  br i1 %pos_is_tex, label %set_tex_out, label %err_multi_spec

set_tex_out:
  store ptr %arg, ptr %tex_out_p, align 8
  %idx_tx1 = add i32 %idx, 1
  store i32 %idx_tx1, ptr %arg_idx_p, align 4
  br label %arg_loop

err_multi_spec:
  call void @io_write_cstr(i32 2, ptr @.err_multi_spec)
  call void @io_flush_all()
  ret i32 1

set_spec:
  store ptr %arg, ptr %spec_arg_p, align 8
  %idx_p1 = add i32 %idx, 1
  store i32 %idx_p1, ptr %arg_idx_p, align 4
  br label %arg_loop

parse_flag:
  ; -h / -help / --help
  %is_h1 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_h)
  %is_h2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_help)
  %is_h3 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_help2)
  %is_h12 = or i1 %is_h1, %is_h2
  %is_help = or i1 %is_h12, %is_h3
  br i1 %is_help, label %do_help, label %chk_ver

do_help:
  call void @io_write_cstr(i32 1, ptr @.str_usage)
  call void @io_flush_all()
  ret i32 1

chk_ver:
  %is_v1 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_version)
  %is_v2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_version2)
  %is_ver = or i1 %is_v1, %is_v2
  br i1 %is_ver, label %do_version, label %chk_config

do_version:
  call void @io_write_cstr(i32 1, ptr @.str_version)
  call void @io_flush_all()
  ret i32 0

chk_config:
  %is_cfg = call i1 @rt_cstreq(ptr %arg, ptr @.fl_config)
  br i1 %is_cfg, label %do_config, label %chk_deadlock

do_config:
  %cfg_next = add i32 %idx, 1
  %cfg_oob = icmp sge i32 %cfg_next, %argc
  br i1 %cfg_oob, label %err_missing_arg, label %read_cfg_arg

read_cfg_arg:
  %cn64 = sext i32 %cfg_next to i64
  %cn_slot = getelementptr inbounds ptr, ptr %argv, i64 %cn64
  %cn_val = load ptr, ptr %cn_slot, align 8
  store ptr %cn_val, ptr %cfg_arg_p, align 8
  %idx_cfg2 = add i32 %idx, 2
  store i32 %idx_cfg2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_deadlock:
  %is_dl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_deadlock)
  br i1 %is_dl, label %do_deadlock, label %chk_nowarn

do_deadlock:
  store i32 1, ptr %deadlock_off_p, align 4
  %idx_dl1 = add i32 %idx, 1
  store i32 %idx_dl1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_nowarn:
  %is_nw = call i1 @rt_cstreq(ptr %arg, ptr @.fl_nowarning)
  br i1 %is_nw, label %do_nowarn, label %chk_terse

do_nowarn:
  %f0 = load i32, ptr %cli_flags_p, align 4
  %f1 = or i32 %f0, 2
  store i32 %f1, ptr %cli_flags_p, align 4
  %idx_nw1 = add i32 %idx, 1
  store i32 %idx_nw1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_terse:
  %is_te = call i1 @rt_cstreq(ptr %arg, ptr @.fl_terse)
  br i1 %is_te, label %do_terse, label %chk_depth

do_terse:
  %ft0 = load i32, ptr %cli_flags_p, align 4
  %ft1 = or i32 %ft0, 1
  store i32 %ft1, ptr %cli_flags_p, align 4
  %idx_te1 = add i32 %idx, 1
  store i32 %idx_te1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_depth:
  %is_dp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_depth)
  br i1 %is_dp, label %do_depth, label %chk_workers

chk_workers:
  %is_wk = call i1 @rt_cstreq(ptr %arg, ptr @.fl_workers)
  br i1 %is_wk, label %do_workers, label %chk_no_trace

chk_no_trace:
  %is_nt = call i1 @rt_cstreq(ptr %arg, ptr @.fl_noTrace)
  br i1 %is_nt, label %do_no_trace, label %chk_aot

do_no_trace:
  store i32 1, ptr %no_trace_p, align 4
  %idx_nt1 = add i32 %idx, 1
  store i32 %idx_nt1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_aot:
  %is_aot = call i1 @rt_cstreq(ptr %arg, ptr @.fl_aot)
  br i1 %is_aot, label %do_aot, label %chk_aot_cpu

chk_aot_cpu:
  %is_acpu = call i1 @rt_cstreq(ptr %arg, ptr @.fl_aot_cpu)
  br i1 %is_acpu, label %do_aot_cpu, label %chk_no_aot

do_aot_cpu:
  call void @aot_cpu_set_mode(i32 1)
  %idx_ac1 = add i32 %idx, 1
  store i32 %idx_ac1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_no_aot:
  %is_naot = call i1 @rt_cstreq(ptr %arg, ptr @.fl_no_aot)
  br i1 %is_naot, label %do_no_aot, label %chk_compact

do_no_aot:
  call void @aot_cpu_set_mode(i32 -1)
  %idx_na1 = add i32 %idx, 1
  store i32 %idx_na1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_compact:
  %is_cmp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_compact)
  br i1 %is_cmp, label %do_compact, label %chk_fp128

do_compact:
  call void @aot_cpu_set_compact(i32 1)
  %idx_cm1 = add i32 %idx, 1
  store i32 %idx_cm1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_fp128:
  %is_f128 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_fp128)
  br i1 %is_f128, label %do_fp128, label %chk_no_dense

do_fp128:
  call void @aot_cpu_set_compact_bits(i32 128)
  %idx_f128 = add i32 %idx, 1
  store i32 %idx_f128, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_no_dense:
  %is_ndb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_no_dense)
  br i1 %is_ndb, label %do_no_dense, label %chk_fp_bits

do_no_dense:
  call void @aot_cpu_set_no_dense(i32 1)
  %idx_ndb = add i32 %idx, 1
  store i32 %idx_ndb, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_fp_bits:
  %is_fpb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_fp_bits)
  br i1 %is_fpb, label %do_fp_bits, label %chk_spill

do_fp_bits:
  %fb_next = add i32 %idx, 1
  %fb_oob = icmp sge i32 %fb_next, %argc
  br i1 %fb_oob, label %err_missing_arg, label %parse_fp_bits

parse_fp_bits:
  %fb64 = sext i32 %fb_next to i64
  %fb_slot = getelementptr inbounds ptr, ptr %argv, i64 %fb64
  %fb_str = load ptr, ptr %fb_slot, align 8
  %fb_len = call i64 @rt_strlen(ptr %fb_str)
  %fb_v64 = call i64 @str_to_i64(ptr %fb_str, i64 %fb_len, ptr %ok_p)
  %fb_ok = load i1, ptr %ok_p, align 1
  br i1 %fb_ok, label %parse_fp_bits_ok, label %err_bad_int
parse_fp_bits_ok:
  %fb_v32 = trunc i64 %fb_v64 to i32
  call void @aot_cpu_set_fp_bits(i32 %fb_v32)
  %idx_fb2 = add i32 %idx, 2
  store i32 %idx_fb2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_spill:
  %is_spl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_spill)
  br i1 %is_spl, label %do_spill, label %chk_cbits

do_spill:
  %sp_next = add i32 %idx, 1
  %sp_oob = icmp sge i32 %sp_next, %argc
  br i1 %sp_oob, label %err_missing_arg, label %parse_spill

parse_spill:
  %sp64 = sext i32 %sp_next to i64
  %sp_slot = getelementptr inbounds ptr, ptr %argv, i64 %sp64
  %sp_str = load ptr, ptr %sp_slot, align 8
  call void @aot_cpu_set_spill_dir(ptr %sp_str)
  %idx_sp2 = add i32 %idx, 2
  store i32 %idx_sp2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_cbits:
  %is_cb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_compact_bits)
  br i1 %is_cb, label %do_cbits, label %chk_shards

do_cbits:
  %cb_next = add i32 %idx, 1
  %cb_oob = icmp sge i32 %cb_next, %argc
  br i1 %cb_oob, label %err_missing_arg, label %parse_cbits

parse_cbits:
  %cb64 = sext i32 %cb_next to i64
  %cb_slot = getelementptr inbounds ptr, ptr %argv, i64 %cb64
  %cb_str = load ptr, ptr %cb_slot, align 8
  %cb_len = call i64 @rt_strlen(ptr %cb_str)
  %cb_v64 = call i64 @str_to_i64(ptr %cb_str, i64 %cb_len, ptr %ok_p)
  %cb_ok = load i1, ptr %ok_p, align 1
  br i1 %cb_ok, label %parse_cbits_ok, label %err_bad_int
parse_cbits_ok:
  %cb_v32 = trunc i64 %cb_v64 to i32
  call void @aot_cpu_set_compact_bits(i32 %cb_v32)
  %idx_cb2 = add i32 %idx, 2
  store i32 %idx_cb2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_shards:
  %is_sh = call i1 @rt_cstreq(ptr %arg, ptr @.fl_shards)
  br i1 %is_sh, label %do_shards, label %chk_cache_mb

do_shards:
  %sh_next = add i32 %idx, 1
  %sh_oob = icmp sge i32 %sh_next, %argc
  br i1 %sh_oob, label %err_missing_arg, label %parse_shards

parse_shards:
  %sh64 = sext i32 %sh_next to i64
  %sh_slot = getelementptr inbounds ptr, ptr %argv, i64 %sh64
  %sh_str = load ptr, ptr %sh_slot, align 8
  %sh_len = call i64 @rt_strlen(ptr %sh_str)
  %sh_v64 = call i64 @str_to_i64(ptr %sh_str, i64 %sh_len, ptr %ok_p)
  %sh_ok = load i1, ptr %ok_p, align 1
  br i1 %sh_ok, label %parse_shards_ok, label %err_bad_int
parse_shards_ok:
  %sh_v32 = trunc i64 %sh_v64 to i32
  call void @aot_cpu_set_shards(i32 %sh_v32)
  %idx_sh2 = add i32 %idx, 2
  store i32 %idx_sh2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_cache_mb:
  %is_cmb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_cache_mb)
  br i1 %is_cmb, label %do_cache_mb, label %chk_max_ram

do_cache_mb:
  %cm_next = add i32 %idx, 1
  %cm_oob = icmp sge i32 %cm_next, %argc
  br i1 %cm_oob, label %err_missing_arg, label %parse_cache_mb

parse_cache_mb:
  %cm64 = sext i32 %cm_next to i64
  %cm_slot = getelementptr inbounds ptr, ptr %argv, i64 %cm64
  %cm_str = load ptr, ptr %cm_slot, align 8
  %cm_len = call i64 @rt_strlen(ptr %cm_str)
  %cm_v64 = call i64 @str_to_i64(ptr %cm_str, i64 %cm_len, ptr %ok_p)
  %cm_ok = load i1, ptr %ok_p, align 1
  br i1 %cm_ok, label %parse_cache_mb_ok, label %err_bad_int
parse_cache_mb_ok:
  %cm_v32 = trunc i64 %cm_v64 to i32
  call void @aot_cpu_set_cache_mb(i32 %cm_v32)
  %idx_cm2 = add i32 %idx, 2
  store i32 %idx_cm2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_max_ram:
  %is_mram = call i1 @rt_cstreq(ptr %arg, ptr @.fl_max_ram)
  br i1 %is_mram, label %do_max_ram, label %chk_cfr

do_max_ram:
  %mr_next = add i32 %idx, 1
  %mr_oob = icmp sge i32 %mr_next, %argc
  br i1 %mr_oob, label %err_missing_arg, label %parse_max_ram

parse_max_ram:
  %mr64 = sext i32 %mr_next to i64
  %mr_slot = getelementptr inbounds ptr, ptr %argv, i64 %mr64
  %mr_str = load ptr, ptr %mr_slot, align 8
  %mr_len = call i64 @rt_strlen(ptr %mr_str)
  %mr_empty = icmp sle i64 %mr_len, 0
  br i1 %mr_empty, label %err_bad_int, label %parse_mr_suf

parse_mr_suf:
  %mr_last_i = sub i64 %mr_len, 1
  %mr_last_p = getelementptr inbounds i8, ptr %mr_str, i64 %mr_last_i
  %mr_last = load i8, ptr %mr_last_p, align 1
  %mr_is_G = icmp eq i8 %mr_last, 71
  %mr_is_g = icmp eq i8 %mr_last, 103
  %mr_g = or i1 %mr_is_G, %mr_is_g
  %mr_is_M = icmp eq i8 %mr_last, 77
  %mr_is_m = icmp eq i8 %mr_last, 109
  %mr_m = or i1 %mr_is_M, %mr_is_m
  %mr_has_s = or i1 %mr_g, %mr_m
  %mr_nlen = select i1 %mr_has_s, i64 %mr_last_i, i64 %mr_len
  %mr_v64 = call i64 @str_to_i64(ptr %mr_str, i64 %mr_nlen, ptr %ok_p)
  %mr_ok = load i1, ptr %ok_p, align 1
  br i1 %mr_ok, label %parse_mr_ok, label %err_bad_int

parse_mr_ok:
  %mr_pos = icmp sgt i64 %mr_v64, 0
  br i1 %mr_pos, label %parse_mr_store, label %err_bad_int
parse_mr_store:
  %mr_mb_g = shl i64 %mr_v64, 10
  %mr_mb = select i1 %mr_g, i64 %mr_mb_g, i64 %mr_v64
  call void @aot_cpu_set_max_ram_mb(i64 %mr_mb)
  %idx_mr2 = add i32 %idx, 2
  store i32 %idx_mr2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_cfr:
  %is_cfr = call i1 @rt_cstreq(ptr %arg, ptr @.fl_compress_fr)
  br i1 %is_cfr, label %do_cfr, label %chk_disk_dedup

do_cfr:
  call void @aot_cpu_set_compress_fr(i32 1)
  %idx_cfr1 = add i32 %idx, 1
  store i32 %idx_cfr1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_disk_dedup:
  %is_dd = call i1 @rt_cstreq(ptr %arg, ptr @.fl_disk_dedup)
  br i1 %is_dd, label %do_disk_dedup, label %chk_gpu_dev

do_disk_dedup:
  %dd_next = add i32 %idx, 1
  %dd_oob = icmp sge i32 %dd_next, %argc
  br i1 %dd_oob, label %err_missing_arg, label %parse_disk_dedup

parse_disk_dedup:
  %dd64 = sext i32 %dd_next to i64
  %dd_slot = getelementptr inbounds ptr, ptr %argv, i64 %dd64
  %dd_str = load ptr, ptr %dd_slot, align 8
  call void @aot_cpu_set_disk_dedup(ptr %dd_str)
  %idx_dd2 = add i32 %idx, 2
  store i32 %idx_dd2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu_dev:
  %is_gd = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_device)
  br i1 %is_gd, label %do_gpu_dev, label %chk_gpu_ooc

do_gpu_dev:
  %gd_next = add i32 %idx, 1
  %gd_oob = icmp sge i32 %gd_next, %argc
  br i1 %gd_oob, label %err_missing_arg, label %parse_gpu_dev

parse_gpu_dev:
  %gd64 = sext i32 %gd_next to i64
  %gd_slot = getelementptr inbounds ptr, ptr %argv, i64 %gd64
  %gd_str = load ptr, ptr %gd_slot, align 8
  %gd_len = call i64 @rt_strlen(ptr %gd_str)
  %gd_v64 = call i64 @str_to_i64(ptr %gd_str, i64 %gd_len, ptr %ok_p)
  %gd_ok = load i1, ptr %ok_p, align 1
  br i1 %gd_ok, label %parse_gpu_dev_ok, label %err_bad_int
parse_gpu_dev_ok:
  %gd_v32 = trunc i64 %gd_v64 to i32
  call void @gpu_set_device_idx(i32 %gd_v32)
  %idx_gd2 = add i32 %idx, 2
  store i32 %idx_gd2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu_ooc:
  %is_gooc = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_ooc)
  br i1 %is_gooc, label %do_gpu_ooc, label %chk_gpu_exp

do_gpu_ooc:
  call void @gpu_set_ooc_mode(i32 1)
  %idx_go1 = add i32 %idx, 1
  store i32 %idx_go1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu_exp:
  %is_gexp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_expand)
  br i1 %is_gexp, label %do_gpu_exp, label %chk_gpu

do_gpu_exp:
  store i32 3, ptr %gpu_mode_p, align 4
  %idx_ge1 = add i32 %idx, 1
  store i32 %idx_ge1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu:
  %is_gpu = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu)
  br i1 %is_gpu, label %do_gpu, label %chk_no_gpu

chk_no_gpu:
  %is_ngpu = call i1 @rt_cstreq(ptr %arg, ptr @.fl_no_gpu)
  br i1 %is_ngpu, label %do_no_gpu, label %chk_gpu_rep

do_no_gpu:
  store i32 -1, ptr %gpu_mode_p, align 4
  %idx_ng1 = add i32 %idx, 1
  store i32 %idx_ng1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu_rep:
  %is_grep = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_report)
  br i1 %is_grep, label %do_gpu_rep_flag, label %chk_gpu_rep_json

chk_gpu_rep_json:
  %is_grepj = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_report_json)
  br i1 %is_grepj, label %do_gpu_rep_json_flag, label %chk_json_flag

do_gpu_rep_json_flag:
  store i32 1, ptr %gpu_rep_p, align 4
  store i32 1, ptr %gpu_rep_json_p, align 4
  %idx_grj1 = add i32 %idx, 1
  store i32 %idx_grj1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_json_flag:
  %is_jf1 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_json)
  %is_jf2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_json2)
  %is_jf = or i1 %is_jf1, %is_jf2
  br i1 %is_jf, label %do_json_flag, label %chk_emit_mlir

do_json_flag:
  store i32 1, ptr %gpu_rep_json_p, align 4
  %idx_jf1 = add i32 %idx, 1
  store i32 %idx_jf1, ptr %arg_idx_p, align 4
  br label %arg_loop

do_gpu_rep_flag:
  store i32 1, ptr %gpu_rep_p, align 4
  %idx_gr1 = add i32 %idx, 1
  store i32 %idx_gr1, ptr %arg_idx_p, align 4
  br label %arg_loop

do_gpu:
  store i32 1, ptr %gpu_mode_p, align 4
  %idx_gpu1 = add i32 %idx, 1
  store i32 %idx_gpu1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_emit_mlir:
  %is_em = call i1 @rt_cstreq(ptr %arg, ptr @.fl_emit_mlir)
  br i1 %is_em, label %do_emit_mlir, label %chk_gpu_be

do_emit_mlir:
  %em_next = add i32 %idx, 1
  %em_oob = icmp sge i32 %em_next, %argc
  br i1 %em_oob, label %err_missing_arg, label %parse_emit_mlir

parse_emit_mlir:
  %em64 = sext i32 %em_next to i64
  %em_slot = getelementptr inbounds ptr, ptr %argv, i64 %em64
  %em_str = load ptr, ptr %em_slot, align 8
  store ptr %em_str, ptr %emit_mlir_p, align 8
  %idx_em2 = add i32 %idx, 2
  store i32 %idx_em2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu_be:
  %is_gbe = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_backend)
  br i1 %is_gbe, label %do_gpu_be, label %chk_gpu_be_eq

do_gpu_be:
  %gb_next = add i32 %idx, 1
  %gb_oob = icmp sge i32 %gb_next, %argc
  br i1 %gb_oob, label %err_missing_arg, label %parse_gpu_be

parse_gpu_be:
  %gb64 = sext i32 %gb_next to i64
  %gb_slot = getelementptr inbounds ptr, ptr %argv, i64 %gb64
  %gb_str = load ptr, ptr %gb_slot, align 8
  store ptr %gb_str, ptr %gpu_be_p, align 8
  %idx_gb2 = add i32 %idx, 2
  store i32 %idx_gb2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_gpu_be_eq:
  %gbe_len = call i64 @rt_strlen(ptr %arg)
  %gbe_ge = icmp sge i64 %gbe_len, 14
  br i1 %gbe_ge, label %chk_gpu_be_pfx, label %chk_smt_flags

chk_gpu_be_pfx:
  %gbe_cmp = call i32 @rt_memcmp(ptr %arg, ptr @.fl_gpu_backend_eq, i64 14)
  %gbe_hit = icmp eq i32 %gbe_cmp, 0
  br i1 %gbe_hit, label %do_gpu_be_eq, label %chk_smt_flags

do_gpu_be_eq:
  %gbe_val = getelementptr inbounds i8, ptr %arg, i64 14
  store ptr %gbe_val, ptr %gpu_be_p, align 8
  %idx_gbe1 = add i32 %idx, 1
  store i32 %idx_gbe1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_smt_flags:
  %is_smt1 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_smt)
  %is_smt2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_apalache)
  %is_smt_f = or i1 %is_smt1, %is_smt2
  br i1 %is_smt_f, label %do_smt_f, label %chk_emit_smt_f

do_smt_f:
  store i32 1, ptr %smt_mode_p, align 4
  %idx_smt1 = add i32 %idx, 1
  store i32 %idx_smt1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_emit_smt_f:
  %is_esmt = call i1 @rt_cstreq(ptr %arg, ptr @.fl_emit_smt)
  br i1 %is_esmt, label %do_emit_smt_f, label %chk_len_f

do_emit_smt_f:
  %es_next = add i32 %idx, 1
  %es_oob = icmp sge i32 %es_next, %argc
  br i1 %es_oob, label %err_missing_arg, label %parse_emit_smt_f

parse_emit_smt_f:
  %es64 = sext i32 %es_next to i64
  %es_slot = getelementptr inbounds ptr, ptr %argv, i64 %es64
  %es_str = load ptr, ptr %es_slot, align 8
  store ptr %es_str, ptr %emit_smt_p, align 8
  store i32 1, ptr %smt_mode_p, align 4
  %idx_es2 = add i32 %idx, 2
  store i32 %idx_es2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_len_f:
  %is_l1 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_length)
  %is_l2 = call i1 @rt_cstreq(ptr %arg, ptr @.fl_length1)
  %is_lf = or i1 %is_l1, %is_l2
  br i1 %is_lf, label %do_len_f, label %chk_len_eq

do_len_f:
  %lf_next = add i32 %idx, 1
  %lf_oob = icmp sge i32 %lf_next, %argc
  br i1 %lf_oob, label %err_missing_arg, label %parse_len_f

parse_len_f:
  %lf64 = sext i32 %lf_next to i64
  %lf_slot = getelementptr inbounds ptr, ptr %argv, i64 %lf64
  %lf_str = load ptr, ptr %lf_slot, align 8
  %lf_sl = call i64 @rt_strlen(ptr %lf_str)
  %lf_v = call i64 @str_to_i64(ptr %lf_str, i64 %lf_sl, ptr %ok_p)
  store i64 %lf_v, ptr %smt_len_p, align 8
  %idx_lf2 = add i32 %idx, 2
  store i32 %idx_lf2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_len_eq:
  %ge9 = icmp sge i64 %gbe_len, 9
  br i1 %ge9, label %chk_len_eq_p, label %chk_init_f

chk_len_eq_p:
  %lc = call i32 @rt_memcmp(ptr %arg, ptr @.fl_length_eq, i64 9)
  %lh = icmp eq i32 %lc, 0
  br i1 %lh, label %do_len_eq, label %chk_init_f

do_len_eq:
  %lv_p = getelementptr inbounds i8, ptr %arg, i64 9
  %lv_l = sub i64 %gbe_len, 9
  %lv_v = call i64 @str_to_i64(ptr %lv_p, i64 %lv_l, ptr %ok_p)
  store i64 %lv_v, ptr %smt_len_p, align 8
  %idx_le1 = add i32 %idx, 1
  store i32 %idx_le1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_init_f:
  %is_if = call i1 @rt_cstreq(ptr %arg, ptr @.fl_init)
  br i1 %is_if, label %do_init_f, label %chk_init_eq

do_init_f:
  %if_next = add i32 %idx, 1
  %if_oob = icmp sge i32 %if_next, %argc
  br i1 %if_oob, label %err_missing_arg, label %parse_init_f

parse_init_f:
  %if64 = sext i32 %if_next to i64
  %if_slot = getelementptr inbounds ptr, ptr %argv, i64 %if64
  %if_str = load ptr, ptr %if_slot, align 8
  store ptr %if_str, ptr %apa_init_p, align 8
  %idx_if2 = add i32 %idx, 2
  store i32 %idx_if2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_init_eq:
  %ge7 = icmp sge i64 %gbe_len, 7
  br i1 %ge7, label %chk_init_eq_p, label %chk_next_f

chk_init_eq_p:
  %ic = call i32 @rt_memcmp(ptr %arg, ptr @.fl_init_eq, i64 7)
  %ih = icmp eq i32 %ic, 0
  br i1 %ih, label %do_init_eq, label %chk_next_f

do_init_eq:
  %iv_p = getelementptr inbounds i8, ptr %arg, i64 7
  store ptr %iv_p, ptr %apa_init_p, align 8
  %idx_ie1 = add i32 %idx, 1
  store i32 %idx_ie1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_next_f:
  %is_nf = call i1 @rt_cstreq(ptr %arg, ptr @.fl_next)
  br i1 %is_nf, label %do_next_f, label %chk_next_eq

do_next_f:
  %nf_next = add i32 %idx, 1
  %nf_oob = icmp sge i32 %nf_next, %argc
  br i1 %nf_oob, label %err_missing_arg, label %parse_next_f

parse_next_f:
  %nf64 = sext i32 %nf_next to i64
  %nf_slot = getelementptr inbounds ptr, ptr %argv, i64 %nf64
  %nf_str = load ptr, ptr %nf_slot, align 8
  store ptr %nf_str, ptr %apa_next_p, align 8
  %idx_nf2 = add i32 %idx, 2
  store i32 %idx_nf2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_next_eq:
  %ge7n = icmp sge i64 %gbe_len, 7
  br i1 %ge7n, label %chk_next_eq_p, label %chk_inv_f

chk_next_eq_p:
  %nc = call i32 @rt_memcmp(ptr %arg, ptr @.fl_next_eq, i64 7)
  %nh = icmp eq i32 %nc, 0
  br i1 %nh, label %do_next_eq, label %chk_inv_f

do_next_eq:
  %nv_p = getelementptr inbounds i8, ptr %arg, i64 7
  store ptr %nv_p, ptr %apa_next_p, align 8
  %idx_ne1 = add i32 %idx, 1
  store i32 %idx_ne1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_inv_f:
  %is_invf = call i1 @rt_cstreq(ptr %arg, ptr @.fl_inv)
  br i1 %is_invf, label %do_inv_f, label %chk_inv_eq

do_inv_f:
  %inv_next = add i32 %idx, 1
  %inv_oob = icmp sge i32 %inv_next, %argc
  br i1 %inv_oob, label %err_missing_arg, label %parse_inv_f

parse_inv_f:
  %inv64 = sext i32 %inv_next to i64
  %inv_slot = getelementptr inbounds ptr, ptr %argv, i64 %inv64
  %inv_str = load ptr, ptr %inv_slot, align 8
  store ptr %inv_str, ptr %apa_inv_p, align 8
  %idx_inv2 = add i32 %idx, 2
  store i32 %idx_inv2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_inv_eq:
  %ge6 = icmp sge i64 %gbe_len, 6
  br i1 %ge6, label %chk_inv_eq_p, label %chk_cfg_eq

chk_inv_eq_p:
  %invc = call i32 @rt_memcmp(ptr %arg, ptr @.fl_inv_eq, i64 6)
  %invh = icmp eq i32 %invc, 0
  br i1 %invh, label %do_inv_eq, label %chk_cfg_eq

do_inv_eq:
  %invv_p = getelementptr inbounds i8, ptr %arg, i64 6
  store ptr %invv_p, ptr %apa_inv_p, align 8
  %idx_inve1 = add i32 %idx, 1
  store i32 %idx_inve1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_cfg_eq:
  %ge9c = icmp sge i64 %gbe_len, 9
  br i1 %ge9c, label %chk_cfg_eq_p, label %chk_apa_misc

chk_cfg_eq_p:
  %cfgc = call i32 @rt_memcmp(ptr %arg, ptr @.fl_config_eq, i64 9)
  %cfgh = icmp eq i32 %cfgc, 0
  br i1 %cfgh, label %do_cfg_eq, label %chk_apa_misc

do_cfg_eq:
  %cfgv_p = getelementptr inbounds i8, ptr %arg, i64 9
  store ptr %cfgv_p, ptr %cfg_arg_p, align 8
  %idx_cfge1 = add i32 %idx, 1
  store i32 %idx_cfge1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_apa_misc:
  %is_nodl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_no_deadlock)
  br i1 %is_nodl, label %do_apa_nodl, label %chk_apa_ign_eq

do_apa_nodl:
  store i32 1, ptr %deadlock_off_p, align 4
  %idx_ndl1 = add i32 %idx, 1
  store i32 %idx_ndl1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_apa_ign_eq:
  %ge10 = icmp sge i64 %gbe_len, 10
  br i1 %ge10, label %chk_apa_rd, label %chk_apa_ci

chk_apa_rd:
  %rdc = call i32 @rt_memcmp(ptr %arg, ptr @.fl_rundir_eq, i64 10)
  %odc = call i32 @rt_memcmp(ptr %arg, ptr @.fl_outdir_eq, i64 10)
  %rd_h = icmp eq i32 %rdc, 0
  %od_h = icmp eq i32 %odc, 0
  %rod = or i1 %rd_h, %od_h
  br i1 %rod, label %skip_apa_1, label %chk_apa_se

chk_apa_se:
  %ge15 = icmp sge i64 %gbe_len, 15
  br i1 %ge15, label %chk_apa_se2, label %chk_apa_me

chk_apa_se2:
  %sec = call i32 @rt_memcmp(ptr %arg, ptr @.fl_smtenc_eq, i64 15)
  %seh = icmp eq i32 %sec, 0
  br i1 %seh, label %skip_apa_1, label %chk_apa_me

chk_apa_me:
  %ge12 = icmp sge i64 %gbe_len, 12
  br i1 %ge12, label %chk_apa_me2, label %chk_apa_ci

chk_apa_me2:
  %mec = call i32 @rt_memcmp(ptr %arg, ptr @.fl_maxerr_eq, i64 12)
  %meh = icmp eq i32 %mec, 0
  br i1 %meh, label %skip_apa_1, label %chk_apa_ci

chk_apa_ci:
  %ge8 = icmp sge i64 %gbe_len, 8
  br i1 %ge8, label %chk_apa_ci2, label %chk_simulate

chk_apa_ci2:
  %cic = call i32 @rt_memcmp(ptr %arg, ptr @.fl_cinit_eq, i64 8)
  %cih = icmp eq i32 %cic, 0
  br i1 %cih, label %skip_apa_1, label %chk_simulate

skip_apa_1:
  %idx_sk1 = add i32 %idx, 1
  store i32 %idx_sk1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_simulate:
  %is_sim = call i1 @rt_cstreq(ptr %arg, ptr @.fl_simulate)
  br i1 %is_sim, label %do_simulate, label %chk_generate

chk_generate:
  %is_gen = call i1 @rt_cstreq(ptr %arg, ptr @.fl_generate)
  br i1 %is_gen, label %do_generate, label %chk_num

do_generate:
  store i32 2, ptr %simulate_p, align 4
  br label %sim_after_store

do_simulate:
  store i32 1, ptr %simulate_p, align 4
  br label %sim_after_store

sim_after_store:
  %idx_sim1 = add i32 %idx, 1
  %sim_has_nxt = icmp slt i32 %idx_sim1, %argc
  br i1 %sim_has_nxt, label %sim_peek_opt, label %sim_done_1

sim_peek_opt:
  ; TLC accepts optional comma-separated key=val arg after -simulate (e.g. -simulate num=100)
  %sn64 = sext i32 %idx_sim1 to i64
  %sn_slot = getelementptr inbounds ptr, ptr %argv, i64 %sn64
  %sn_str = load ptr, ptr %sn_slot, align 8
  br label %sim_eq_scan

sim_eq_scan:
  %sq_i = phi i64 [ 0, %sim_peek_opt ], [ %sq_ni, %sim_eq_next ]
  %sq_p = getelementptr inbounds i8, ptr %sn_str, i64 %sq_i
  %sq_c = load i8, ptr %sq_p, align 1
  %sq_nul = icmp eq i8 %sq_c, 0
  br i1 %sq_nul, label %sim_done_1, label %sim_eq_chk

sim_eq_chk:
  %sq_eq = icmp eq i8 %sq_c, 61 ; '='
  br i1 %sq_eq, label %sim_opt_parse, label %sim_eq_next

sim_eq_next:
  %sq_ni = add i64 %sq_i, 1
  br label %sim_eq_scan

sim_opt_parse:
  ; Check if it starts with "num=" (4 bytes)
  %sp_c0 = load i8, ptr %sn_str, align 1
  %sp_p1 = getelementptr inbounds i8, ptr %sn_str, i64 1
  %sp_c1 = load i8, ptr %sp_p1, align 1
  %sp_p2 = getelementptr inbounds i8, ptr %sn_str, i64 2
  %sp_c2 = load i8, ptr %sp_p2, align 1
  %sp_p3 = getelementptr inbounds i8, ptr %sn_str, i64 3
  %sp_c3 = load i8, ptr %sp_p3, align 1
  %sm0 = icmp eq i8 %sp_c0, 110 ; 'n'
  %sm1 = icmp eq i8 %sp_c1, 117 ; 'u'
  %sm2 = icmp eq i8 %sp_c2, 109 ; 'm'
  %sm3 = icmp eq i8 %sp_c3, 61  ; '='
  %sm01 = and i1 %sm0, %sm1
  %sm23 = and i1 %sm2, %sm3
  %is_num_eq = and i1 %sm01, %sm23
  br i1 %is_num_eq, label %sim_parse_num, label %sim_done_2

sim_parse_num:
  %sp_val = getelementptr inbounds i8, ptr %sn_str, i64 4
  %sp_vlen = call i64 @rt_strlen(ptr %sp_val)
  store i1 false, ptr %ok_p, align 1
  %sp_n = call i64 @str_to_i64(ptr %sp_val, i64 %sp_vlen, ptr %ok_p)
  %sp_pos = icmp sgt i64 %sp_n, 0
  br i1 %sp_pos, label %sim_store_num, label %sim_done_2

sim_store_num:
  store i64 %sp_n, ptr %sim_num_p, align 8
  br label %sim_done_2

sim_done_2:
  %idx_sim2 = add i32 %idx, 2
  store i32 %idx_sim2, ptr %arg_idx_p, align 4
  br label %arg_loop

sim_done_1:
  store i32 %idx_sim1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_num:
  %is_num = call i1 @rt_cstreq(ptr %arg, ptr @.fl_num)
  br i1 %is_num, label %do_num, label %chk_seed

do_num:
  %num_next = add i32 %idx, 1
  %num_oob = icmp sge i32 %num_next, %argc
  br i1 %num_oob, label %err_missing_arg, label %parse_num

parse_num:
  %nn64 = sext i32 %num_next to i64
  %nn_slot = getelementptr inbounds ptr, ptr %argv, i64 %nn64
  %nn_str = load ptr, ptr %nn_slot, align 8
  %nn_len = call i64 @rt_strlen(ptr %nn_str)
  store i1 false, ptr %ok_p, align 1
  %nval = call i64 @str_to_i64(ptr %nn_str, i64 %nn_len, ptr %ok_p)
  %n_pos = icmp sgt i64 %nval, 0
  %n_use = select i1 %n_pos, i64 %nval, i64 100
  store i64 %n_use, ptr %sim_num_p, align 8
  %idx_num2 = add i32 %idx, 2
  store i32 %idx_num2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_seed:
  %is_seed = call i1 @rt_cstreq(ptr %arg, ptr @.fl_seed)
  br i1 %is_seed, label %do_seed, label %chk_difftrace

do_seed:
  %sd_next = add i32 %idx, 1
  %sd_oob = icmp sge i32 %sd_next, %argc
  br i1 %sd_oob, label %err_missing_arg, label %parse_seed

parse_seed:
  %sd64 = sext i32 %sd_next to i64
  %sd_slot = getelementptr inbounds ptr, ptr %argv, i64 %sd64
  %sd_str = load ptr, ptr %sd_slot, align 8
  %sd_len = call i64 @rt_strlen(ptr %sd_str)
  store i1 false, ptr %ok_p, align 1
  %sval = call i64 @str_to_i64(ptr %sd_str, i64 %sd_len, ptr %ok_p)
  store i64 %sval, ptr %seed_p, align 8
  store i32 1, ptr %has_seed_p, align 4
  %idx_sd2 = add i32 %idx, 2
  store i32 %idx_sd2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_difftrace:
  %is_dt = call i1 @rt_cstreq(ptr %arg, ptr @.fl_difftrace)
  br i1 %is_dt, label %do_difftrace, label %chk_continue

do_difftrace:
  store i32 1, ptr %difftrace_p, align 4
  %idx_dt1 = add i32 %idx, 1
  store i32 %idx_dt1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_continue:
  %is_ct = call i1 @rt_cstreq(ptr %arg, ptr @.fl_continue)
  br i1 %is_ct, label %do_continue, label %chk_tool

do_continue:
  store i32 1, ptr %continue_p, align 4
  %idx_ct1 = add i32 %idx, 1
  store i32 %idx_ct1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_tool:
  %is_tl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_tool)
  br i1 %is_tl, label %do_tool, label %chk_dump

do_tool:
  store i32 1, ptr %tool_p, align 4
  %idx_tl1 = add i32 %idx, 1
  store i32 %idx_tl1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_dump:
  %is_dmp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_dump)
  br i1 %is_dmp, label %do_dump, label %chk_diskfp

do_dump:
  %dmp_n1 = add i32 %idx, 1
  %dmp_oob1 = icmp sge i32 %dmp_n1, %argc
  br i1 %dmp_oob1, label %err_missing_arg, label %chk_dump_dot

chk_dump_dot:
  %dn1_64 = sext i32 %dmp_n1 to i64
  %dn1_slot = getelementptr inbounds ptr, ptr %argv, i64 %dn1_64
  %dn1_str = load ptr, ptr %dn1_slot, align 8
  %is_dot_kw = call i1 @rt_cstreq(ptr %dn1_str, ptr @.str_dot)
  br i1 %is_dot_kw, label %dump_take_2, label %chk_dump_json

chk_dump_json:
  %is_json_kw = call i1 @rt_cstreq(ptr %dn1_str, ptr @.str_json)
  br i1 %is_json_kw, label %dump_json_take_2, label %dump_take_1

dump_json_take_2:
  %dmp_jn2 = add i32 %idx, 2
  %dmp_joob2 = icmp sge i32 %dmp_jn2, %argc
  br i1 %dmp_joob2, label %err_missing_arg, label %dump_json_store_2

dump_json_store_2:
  %djn2_64 = sext i32 %dmp_jn2 to i64
  %djn2_slot = getelementptr inbounds ptr, ptr %argv, i64 %djn2_64
  %djn2_str = load ptr, ptr %djn2_slot, align 8
  store ptr %djn2_str, ptr %dump_json_p, align 8
  %idx_djmp3 = add i32 %idx, 3
  store i32 %idx_djmp3, ptr %arg_idx_p, align 4
  br label %arg_loop

dump_take_2:
  %dmp_n2 = add i32 %idx, 2
  %dmp_oob2 = icmp sge i32 %dmp_n2, %argc
  br i1 %dmp_oob2, label %err_missing_arg, label %dump_store_2

dump_store_2:
  %dn2_64 = sext i32 %dmp_n2 to i64
  %dn2_slot = getelementptr inbounds ptr, ptr %argv, i64 %dn2_64
  %dn2_str = load ptr, ptr %dn2_slot, align 8
  store ptr %dn2_str, ptr %dump_dot_p, align 8
  %idx_dmp3 = add i32 %idx, 3
  store i32 %idx_dmp3, ptr %arg_idx_p, align 4
  br label %arg_loop

dump_take_1:
  store ptr %dn1_str, ptr %dump_dot_p, align 8
  %idx_dmp2 = add i32 %idx, 2
  store i32 %idx_dmp2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_diskfp:
  %is_mss = call i1 @rt_cstreq(ptr %arg, ptr @.fl_maxSetSize)
  br i1 %is_mss, label %do_max_set_size, label %chk_diskfp_real

do_max_set_size:
  %mss_n = add i32 %idx, 1
  %mss_oob = icmp sge i32 %mss_n, %argc
  br i1 %mss_oob, label %err_missing_arg, label %read_max_set_size

read_max_set_size:
  %mss64 = sext i32 %mss_n to i64
  %mss_slot = getelementptr inbounds ptr, ptr %argv, i64 %mss64
  %mss_str = load ptr, ptr %mss_slot, align 8
  %mss_len = call i64 @rt_strlen(ptr %mss_str)
  store i1 false, ptr %ok_p, align 1
  %mss_val = call i64 @str_to_i64(ptr %mss_str, i64 %mss_len, ptr %ok_p)
  %mss_ok = load i1, ptr %ok_p, align 1
  %mss_pos = icmp sgt i64 %mss_val, 0
  %mss_valid = and i1 %mss_ok, %mss_pos
  br i1 %mss_valid, label %store_mss, label %mss_adv

store_mss:
  store i64 %mss_val, ptr @g_max_set_size, align 8
  br label %mss_adv

mss_adv:
  %idx_mss2 = add i32 %idx, 2
  store i32 %idx_mss2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_diskfp_real:
  %is_dfp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_diskfp)
  br i1 %is_dfp, label %do_diskfp, label %chk_diskpool

do_diskfp:
  %dfp_n = add i32 %idx, 1
  %dfp_oob = icmp sge i32 %dfp_n, %argc
  br i1 %dfp_oob, label %err_missing_arg, label %read_diskfp

read_diskfp:
  %df64 = sext i32 %dfp_n to i64
  %df_slot = getelementptr inbounds ptr, ptr %argv, i64 %df64
  %df_val = load ptr, ptr %df_slot, align 8
  store ptr %df_val, ptr %diskfp_p, align 8
  %idx_df2 = add i32 %idx, 2
  store i32 %idx_df2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_diskpool:
  %is_dpl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_diskpool)
  br i1 %is_dpl, label %do_diskpool, label %chk_ckpt

do_diskpool:
  %dpl_n = add i32 %idx, 1
  %dpl_oob = icmp sge i32 %dpl_n, %argc
  br i1 %dpl_oob, label %err_missing_arg, label %read_diskpool

read_diskpool:
  %dpl64 = sext i32 %dpl_n to i64
  %dpl_slot = getelementptr inbounds ptr, ptr %argv, i64 %dpl64
  %dpl_val = load ptr, ptr %dpl_slot, align 8
  store ptr %dpl_val, ptr %diskpool_p, align 8
  %idx_dpl2 = add i32 %idx, 2
  store i32 %idx_dpl2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_ckpt:
  %is_ckp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_checkpoint)
  br i1 %is_ckp, label %do_ckpt, label %chk_recover

do_ckpt:
  %ck_n = add i32 %idx, 1
  %ck_oob = icmp sge i32 %ck_n, %argc
  br i1 %ck_oob, label %err_missing_arg, label %read_ckpt

read_ckpt:
  %ck64 = sext i32 %ck_n to i64
  %ck_slot = getelementptr inbounds ptr, ptr %argv, i64 %ck64
  %ck_val = load ptr, ptr %ck_slot, align 8
  store ptr %ck_val, ptr %ckpt_p, align 8
  call void @aot_cpu_set_ckpt_dir(ptr %ck_val)
  %idx_ck2 = add i32 %idx, 2
  store i32 %idx_ck2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_recover:
  %is_rcv = call i1 @rt_cstreq(ptr %arg, ptr @.fl_recover)
  br i1 %is_rcv, label %do_recover, label %chk_coverage

do_recover:
  %rc_n = add i32 %idx, 1
  %rc_oob = icmp sge i32 %rc_n, %argc
  br i1 %rc_oob, label %err_missing_arg, label %read_recover

read_recover:
  %rc64 = sext i32 %rc_n to i64
  %rc_slot = getelementptr inbounds ptr, ptr %argv, i64 %rc64
  %rc_val = load ptr, ptr %rc_slot, align 8
  store ptr %rc_val, ptr %recover_p, align 8
  call void @aot_cpu_set_recover_dir(ptr %rc_val)
  %idx_rc2 = add i32 %idx, 2
  store i32 %idx_rc2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_coverage:
  %is_cov = call i1 @rt_cstreq(ptr %arg, ptr @.fl_coverage)
  br i1 %is_cov, label %do_coverage, label %chk_dfid

do_coverage:
  %cv_n = add i32 %idx, 1
  %cv_oob = icmp sge i32 %cv_n, %argc
  br i1 %cv_oob, label %err_missing_arg, label %read_coverage

read_coverage:
  %cv64 = sext i32 %cv_n to i64
  %cv_slot = getelementptr inbounds ptr, ptr %argv, i64 %cv64
  %cv_str = load ptr, ptr %cv_slot, align 8
  %cv_len = call i64 @rt_strlen(ptr %cv_str)
  store i1 false, ptr %ok_p, align 1
  %cv_val = call i64 @str_to_i64(ptr %cv_str, i64 %cv_len, ptr %ok_p)
  %cv_ok = load i1, ptr %ok_p, align 1
  %cv_pos = icmp sge i64 %cv_val, 0
  %cv_valid = and i1 %cv_ok, %cv_pos
  %cv_m = select i1 %cv_valid, i64 %cv_val, i64 0
  %cv_enc = add i64 %cv_m, 1
  store i64 %cv_enc, ptr %coverage_p, align 8
  %idx_cv2 = add i32 %idx, 2
  store i32 %idx_cv2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_dfid:
  %is_dfi = call i1 @rt_cstreq(ptr %arg, ptr @.fl_dfid)
  br i1 %is_dfi, label %do_dfid, label %chk_gen_te

chk_gen_te:
  %is_gte = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gen_spec_te)
  br i1 %is_gte, label %do_gen_te, label %chk_disktr

do_gen_te:
  store i32 1, ptr %gen_te_p, align 4
  %idx_gte1 = add i32 %idx, 1
  store i32 %idx_gte1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_disktr:
  %is_dtr = call i1 @rt_cstreq(ptr %arg, ptr @.fl_disktrace)
  br i1 %is_dtr, label %do_disktr, label %chk_tla_lib

chk_tla_lib:
  %is_tlib = call i1 @rt_cstreq(ptr %arg, ptr @.fl_tla_lib)
  br i1 %is_tlib, label %do_tla_lib, label %chk_noop_flag

do_tla_lib:
  %tl_n = add i32 %idx, 1
  %tl_oob = icmp sge i32 %tl_n, %argc
  br i1 %tl_oob, label %err_missing_arg, label %read_tla_lib

read_tla_lib:
  %tl64 = sext i32 %tl_n to i64
  %tl_slot = getelementptr inbounds ptr, ptr %argv, i64 %tl64
  %tl_val = load ptr, ptr %tl_slot, align 8
  store ptr %tl_val, ptr @g_tla_lib_cli, align 8
  %idx_tl2 = add i32 %idx, 2
  store i32 %idx_tl2, ptr %arg_idx_p, align 4
  br label %arg_loop

do_disktr:
  %dtr_n = add i32 %idx, 1
  %dtr_oob = icmp sge i32 %dtr_n, %argc
  br i1 %dtr_oob, label %err_missing_arg, label %read_disktr

read_disktr:
  %dtr64 = sext i32 %dtr_n to i64
  %dtr_slot = getelementptr inbounds ptr, ptr %argv, i64 %dtr64
  %dtr_val = load ptr, ptr %dtr_slot, align 8
  store ptr %dtr_val, ptr %disktr_p, align 8
  %idx_dtr2 = add i32 %idx, 2
  store i32 %idx_dtr2, ptr %arg_idx_p, align 4
  br label %arg_loop

do_dfid:
  %df_n = add i32 %idx, 1
  %df_oob = icmp sge i32 %df_n, %argc
  br i1 %df_oob, label %err_missing_arg, label %read_dfid

read_dfid:
  %dfi64 = sext i32 %df_n to i64
  %dfi_slot = getelementptr inbounds ptr, ptr %argv, i64 %dfi64
  %dfi_str = load ptr, ptr %dfi_slot, align 8
  %dfi_len = call i64 @rt_strlen(ptr %dfi_str)
  store i1 false, ptr %ok_p, align 1
  %dfi_val = call i64 @str_to_i64(ptr %dfi_str, i64 %dfi_len, ptr %ok_p)
  %dfi_ok = load i1, ptr %ok_p, align 1
  %dfi_pos = icmp sge i64 %dfi_val, 1
  %dfi_valid = and i1 %dfi_ok, %dfi_pos
  %dfi_m = select i1 %dfi_valid, i64 %dfi_val, i64 100
  store i64 %dfi_m, ptr %dfid_p, align 8
  %idx_dfi2 = add i32 %idx, 2
  store i32 %idx_dfi2, ptr %arg_idx_p, align 4
  br label %arg_loop

do_aot:
  %aot_next = add i32 %idx, 1
  %aot_oob = icmp sge i32 %aot_next, %argc
  br i1 %aot_oob, label %err_missing_arg, label %read_aot_arg

read_aot_arg:
  %an64 = sext i32 %aot_next to i64
  %an_slot = getelementptr inbounds ptr, ptr %argv, i64 %an64
  %an_val = load ptr, ptr %an_slot, align 8
  store ptr %an_val, ptr %aot_path_p, align 8
  %idx_aot2 = add i32 %idx, 2
  store i32 %idx_aot2, ptr %arg_idx_p, align 4
  br label %arg_loop

do_workers:
  call void @aot_cpu_set_workers_explicit(i32 1)
  %wk_next = add i32 %idx, 1
  %wk_oob = icmp sge i32 %wk_next, %argc
  br i1 %wk_oob, label %err_missing_arg, label %parse_workers_val

parse_workers_val:
  %wn64 = sext i32 %wk_next to i64
  %wn_slot = getelementptr inbounds ptr, ptr %argv, i64 %wn64
  %wn_str = load ptr, ptr %wn_slot, align 8
  %is_auto = call i1 @rt_cstreq(ptr %wn_str, ptr @.str_auto)
  br i1 %is_auto, label %set_workers_auto, label %parse_workers_num

set_workers_auto:
  %ncpu0 = call i32 @sys_ncpu()
  %ncpu_lo = icmp slt i32 %ncpu0, 1
  %ncpu1 = select i1 %ncpu_lo, i32 1, i32 %ncpu0
  %ncpu_hi = icmp sgt i32 %ncpu1, 128
  %ncpu2 = select i1 %ncpu_hi, i32 128, i32 %ncpu1
  store i32 %ncpu2, ptr %workers_p, align 4
  %idx_wk_a = add i32 %idx, 2
  store i32 %idx_wk_a, ptr %arg_idx_p, align 4
  br label %arg_loop

parse_workers_num:
  %wn_len = call i64 @rt_strlen(ptr %wn_str)
  store i1 false, ptr %ok_p, align 1
  %wval = call i64 @str_to_i64(ptr %wn_str, i64 %wn_len, ptr %ok_p)
  %wok = load i1, ptr %ok_p, align 1
  %wpos = icmp sge i64 %wval, 1
  %wvalid = and i1 %wok, %wpos
  %wclamped1 = select i1 %wvalid, i64 %wval, i64 1
  %wtoo_hi = icmp sgt i64 %wclamped1, 128
  %wclamped2 = select i1 %wtoo_hi, i64 128, i64 %wclamped1
  %w32 = trunc i64 %wclamped2 to i32
  store i32 %w32, ptr %workers_p, align 4
  %idx_wk2 = add i32 %idx, 2
  store i32 %idx_wk2, ptr %arg_idx_p, align 4
  br label %arg_loop

do_depth:
  %dp_next = add i32 %idx, 1
  %dp_oob = icmp sge i32 %dp_next, %argc
  br i1 %dp_oob, label %err_missing_arg, label %parse_depth_val

parse_depth_val:
  %dn64 = sext i32 %dp_next to i64
  %dn_slot = getelementptr inbounds ptr, ptr %argv, i64 %dn64
  %dn_str = load ptr, ptr %dn_slot, align 8
  %dn_len = call i64 @rt_strlen(ptr %dn_str)
  store i1 false, ptr %ok_p, align 1
  %dval = call i64 @str_to_i64(ptr %dn_str, i64 %dn_len, ptr %ok_p)
  %dok = load i1, ptr %ok_p, align 1
  %dpos = icmp sge i64 %dval, 0
  %dvalid = and i1 %dok, %dpos
  br i1 %dvalid, label %store_depth, label %err_bad_depth

err_bad_depth:
  call void @io_write_cstr(i32 2, ptr @.err_bad_depth)
  call void @io_flush_all()
  ret i32 1

store_depth:
  store i64 %dval, ptr %max_depth_p, align 8
  %idx_dp2 = add i32 %idx, 2
  store i32 %idx_dp2, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_noop_flag:
  %is_np = call i1 @flag_is_noop(ptr %arg)
  br i1 %is_np, label %skip_one, label %chk_val_flag

skip_one:
  %idx_s1 = add i32 %idx, 1
  store i32 %idx_s1, ptr %arg_idx_p, align 4
  br label %arg_loop

chk_val_flag:
  %takes_v = call i1 @flag_takes_value(ptr %arg)
  br i1 %takes_v, label %skip_two_chk, label %err_unknown_opt

skip_two_chk:
  %v_next = add i32 %idx, 1
  %v_oob = icmp sge i32 %v_next, %argc
  br i1 %v_oob, label %err_missing_arg, label %skip_two

skip_two:
  %idx_s2 = add i32 %idx, 2
  store i32 %idx_s2, ptr %arg_idx_p, align 4
  br label %arg_loop

err_missing_arg:
  call void @io_write_cstr(i32 2, ptr @.err_missing_arg)
  call void @io_write_cstr(i32 2, ptr %arg)
  call void @io_write_nl(i32 2)
  call void @io_flush_all()
  ret i32 1

err_bad_int:
  call void @io_write_cstr(i32 2, ptr @.err_bad_int)
  call void @io_write_cstr(i32 2, ptr %arg)
  call void @io_write_nl(i32 2)
  call void @io_flush_all()
  ret i32 1

err_unknown_opt:
  call void @io_write_cstr(i32 2, ptr @.err_unknown_opt)
  call void @io_write_cstr(i32 2, ptr %arg)
  call void @io_write_nl(i32 2)
  call void @io_flush_all()
  ret i32 1

; --- Validate spec argument & initialize arenas ---
args_done:
  %subcmd = load i32, ptr %subcmd_p, align 4
  %spec_raw = load ptr, ptr %spec_arg_p, align 8
  %no_spec = icmp eq ptr %spec_raw, null
  %is_repl_cmd = icmp eq i32 %subcmd, 3
  %need_spec_err = and i1 %no_spec, %is_repl_cmd
  ; Allow repl with zero spec files!
  %not_repl = xor i1 %is_repl_cmd, true
  %missing_spec = and i1 %no_spec, %not_repl
  br i1 %missing_spec, label %err_no_spec, label %init_arenas

err_no_spec:
  call void @io_write_cstr(i32 2, ptr @.err_no_spec)
  call void @io_write_cstr(i32 2, ptr @.str_usage)
  call void @io_flush_all()
  ret i32 1

init_arenas:
  ; 64 MB permanent arena, 512 MB state arena (lazily mapped via mmap)
  %pa_rc = call i32 @arena_init(ptr %perm_arena, i64 67108864)
  %pa_err = icmp slt i32 %pa_rc, 0
  br i1 %pa_err, label %err_oom, label %init_state_arena

init_state_arena:
  ; 4 GB state arena (lazily demand-paged via mmap)
  %sa_rc = call i32 @arena_init(ptr %state_arena, i64 1073741824)
  %sa_err = icmp slt i32 %sa_rc, 0
  br i1 %sa_err, label %err_oom_pa, label %chk_bare_repl

chk_bare_repl:
  %bare_repl = and i1 %no_spec, %is_repl_cmd
  br i1 %bare_repl, label %do_bare_repl, label %resolve_paths

do_bare_repl:
  %repl_rc0 = call i32 @eval_repl(ptr %state_arena, ptr null, ptr null)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %repl_rc0

err_oom:
  call void @io_write_cstr(i32 2, ptr @.err_oom)
  call void @io_flush_all()
  ret i32 153

err_oom_pa:
  call void @arena_destroy(ptr %perm_arena)
  call void @io_write_cstr(i32 2, ptr @.err_oom)
  call void @io_flush_all()
  ret i32 153

; --- Resolve .tla path, base path, spec_dir, and .cfg path ---
resolve_paths:
  %raw_len = call i64 @rt_strlen(ptr %spec_raw)
  %has_tla = call i1 @str_ends_with(ptr %spec_raw, i64 %raw_len, ptr @.str_ext_tla, i64 4)
  br i1 %has_tla, label %path_has_tla, label %path_add_tla

path_has_tla:
  %base_len1 = sub i64 %raw_len, 4
  br label %paths_merged

path_add_tla:
  %tla_built = call ptr @str_concat2(ptr %perm_arena, ptr %spec_raw, i64 %raw_len, ptr @.str_ext_tla, i64 4)
  %tla_len2 = add i64 %raw_len, 4
  br label %paths_merged

paths_merged:
  %spec_tla = phi ptr [ %spec_raw, %path_has_tla ], [ %tla_built, %path_add_tla ]
  %spec_tla_len = phi i64 [ %raw_len, %path_has_tla ], [ %tla_len2, %path_add_tla ]
  %spec_base_len = phi i64 [ %base_len1, %path_has_tla ], [ %raw_len, %path_add_tla ]

  %spec_dir = call ptr @extract_dir(ptr %perm_arena, ptr %spec_tla, i64 %spec_tla_len, ptr %dir_len_p)
  store ptr %spec_dir, ptr @g_spec_dir, align 8
  %spec_dir_len = load i64, ptr %dir_len_p, align 8

  ; --- Print banner & load main .tla file (suppressed for --gpu-report=json) ---
  %gr_q1 = load i32, ptr %gpu_rep_p, align 4
  %gr_q2 = load i32, ptr %gpu_rep_json_p, align 4
  %gr_qb1 = icmp ne i32 %gr_q1, 0
  %gr_qb2 = icmp ne i32 %gr_q2, 0
  %gr_quiet = and i1 %gr_qb1, %gr_qb2
  %gr_q32 = zext i1 %gr_quiet to i32
  store i32 %gr_q32, ptr @g_quiet_stdout, align 4
  br i1 %gr_quiet, label %after_banner, label %print_banner
print_banner:
  call void @io_write_cstr(i32 1, ptr @.str_version)
  call void @io_write_cstr(i32 1, ptr @.str_parsing)
  call void @io_write_cstr(i32 1, ptr %spec_tla)
  call void @io_write_nl(i32 1)
  br label %after_banner
after_banner:

  store i64 0, ptr %src_len_p, align 8
  %src_buf = call ptr @io_read_file(ptr %perm_arena, ptr %spec_tla, ptr %src_len_p)
  %src_null = icmp eq ptr %src_buf, null
  br i1 %src_null, label %err_read_spec, label %chk_pcal_subcmd

chk_pcal_subcmd:
  %is_pcal_cmd = icmp eq i32 %subcmd, 2
  br i1 %is_pcal_cmd, label %do_pcal_subcmd, label %chk_tex_subcmd

chk_tex_subcmd:
  %is_tex_cmd = icmp eq i32 %subcmd, 4
  br i1 %is_tex_cmd, label %do_tex_subcmd, label %lex_main

do_tex_subcmd:
  %tex_slen = load i64, ptr %src_len_p, align 8
  %tex_out0 = load ptr, ptr %tex_out_p, align 8
  %tex_has_out = icmp ne ptr %tex_out0, null
  br i1 %tex_has_out, label %tex_run, label %tex_default_out

tex_default_out:
  %tex_dflt = call ptr @str_concat2(ptr %perm_arena, ptr %spec_raw, i64 %spec_base_len, ptr @.str_ext_tex, i64 4)
  br label %tex_run

tex_run:
  %tex_out = phi ptr [ %tex_out0, %do_tex_subcmd ], [ %tex_dflt, %tex_default_out ]
  %tex_rc = call i32 @tlatex_render(ptr %perm_arena, ptr %src_buf, i64 %tex_slen, ptr %tex_out)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %tex_rc

do_pcal_subcmd:
  %pcal_slen = load i64, ptr %src_len_p, align 8
  %pcal_rc = call i32 @pcal_transpile(ptr %perm_arena, ptr %src_buf, i64 %pcal_slen, ptr %spec_tla)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %pcal_rc

err_read_spec:
  call void @io_write_cstr(i32 2, ptr @.err_read_spec)
  call void @io_write_cstr(i32 2, ptr %spec_tla)
  call void @io_write_nl(i32 2)
  br label %cleanup_1

lex_main:
  %src_len = load i64, ptr %src_len_p, align 8
  store i64 0, ptr %ntok_p, align 8
  %toks = call ptr @lex_tla(ptr %perm_arena, ptr %src_buf, i64 %src_len, ptr %ntok_p)
  %toks_null = icmp eq ptr %toks, null
  br i1 %toks_null, label %err_lex_spec, label %parse_main

err_lex_spec:
  call void @io_write_cstr(i32 2, ptr @.err_lex_spec)
  call void @io_write_cstr(i32 2, ptr %spec_tla)
  call void @io_write_nl(i32 2)
  br label %cleanup_150

parse_main:
  %ntoks = load i64, ptr %ntok_p, align 8
  %mod = call ptr @parse_module(ptr %perm_arena, ptr %toks, i64 %ntoks)
  %mod_null = icmp eq ptr %mod, null
  br i1 %mod_null, label %err_parse_spec, label %check_main_name

check_main_name:
  %module_name_ok = call i1 @module_name_matches_path(ptr %mod, ptr %spec_tla, i64 %spec_tla_len)
  br i1 %module_name_ok, label %load_subs, label %err_main_module_name

err_main_module_name:
  call void @io_write_cstr(i32 2, ptr @.err_module_name)
  call void @io_write_cstr(i32 2, ptr %spec_tla)
  call void @io_write_nl(i32 2)
  br label %cleanup_150

err_parse_spec:
  call void @io_write_cstr(i32 2, ptr @.err_parse_spec)
  call void @io_write_cstr(i32 2, ptr %spec_tla)
  call void @io_write_nl(i32 2)
  br label %cleanup_150

; --- Recursively load EXTENDS & INSTANCE sub-modules ---
load_subs:
  %sub_rc = call i32 @load_module_recursive(ptr %perm_arena, ptr %spec_dir, i64 %spec_dir_len, ptr %mod, i32 0)
  %sub_err = icmp ne i32 %sub_rc, 0
  br i1 %sub_err, label %cleanup_150, label %alloc_const_vals

alloc_const_vals:
  %p_nc = getelementptr inbounds %Module, ptr %mod, i32 0, i32 3
  %nc32 = load i32, ptr %p_nc, align 4
  %has_consts = icmp sgt i32 %nc32, 0
  br i1 %has_consts, label %do_alloc_cvals, label %chk_sany_subcmd

do_alloc_cvals:
  %nc64 = sext i32 %nc32 to i64
  %cv_bytes = shl i64 %nc64, 3
  %cvals = call ptr @arena_alloc(ptr %perm_arena, i64 %cv_bytes)
  %cvals_null = icmp eq ptr %cvals, null
  br i1 %cvals_null, label %cleanup_oom, label %store_cvals

store_cvals:
  %p_cv = getelementptr inbounds %Module, ptr %mod, i32 0, i32 6
  store ptr %cvals, ptr %p_cv, align 8
  br label %chk_sany_subcmd

cleanup_oom:
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_write_cstr(i32 2, ptr @.err_oom)
  call void @io_flush_all()
  ret i32 153

chk_sany_subcmd:
  %is_sany_cmd = icmp eq i32 %subcmd, 1
  br i1 %is_sany_cmd, label %do_sany_subcmd, label %check_recursive_decls

do_sany_subcmd:
  %sany_rc = call i32 @sany_check_module(ptr %mod)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %sany_rc

; Reject recursive declaration arity errors before evaluating the model.
check_recursive_decls:
  %recursive_rc = call i32 @sany_check_recursive(ptr %mod)
  %recursive_err = icmp ne i32 %recursive_rc, 0
  br i1 %recursive_err, label %cleanup_150, label %load_cfg

; --- Discover & load .cfg file ---
load_cfg:
  %cfg_raw = load ptr, ptr %cfg_arg_p, align 8
  %has_cfg_arg = icmp ne ptr %cfg_raw, null
  br i1 %has_cfg_arg, label %use_cfg_arg, label %auto_cfg_path

auto_cfg_path:
  %auto_cfg = call ptr @str_concat2(ptr %perm_arena, ptr %spec_raw, i64 %spec_base_len, ptr @.str_ext_cfg, i64 4)
  br label %read_cfg

use_cfg_arg:
  br label %read_cfg

read_cfg:
  %cfg_path = phi ptr [ %auto_cfg, %auto_cfg_path ], [ %cfg_raw, %use_cfg_arg ]
  store i64 0, ptr %cfg_len_p, align 8
  %cfg_src0 = call ptr @io_read_file(ptr %perm_arena, ptr %cfg_path, ptr %cfg_len_p)
  %cfg_null0 = icmp eq ptr %cfg_src0, null
  br i1 %cfg_null0, label %try_cfg_ext, label %lex_cfg_bb

try_cfg_ext:
  ; If explicit -config was passed without .cfg suffix, retry with .cfg appended
  %cp_len = call i64 @rt_strlen(ptr %cfg_path)
  %already_cfg = call i1 @str_ends_with(ptr %cfg_path, i64 %cp_len, ptr @.str_ext_cfg, i64 4)
  br i1 %already_cfg, label %err_read_cfg, label %retry_cfg

retry_cfg:
  %cfg_path2 = call ptr @str_concat2(ptr %perm_arena, ptr %cfg_path, i64 %cp_len, ptr @.str_ext_cfg, i64 4)
  store i64 0, ptr %cfg_len_p, align 8
  %cfg_src1 = call ptr @io_read_file(ptr %perm_arena, ptr %cfg_path2, ptr %cfg_len_p)
  %cfg_null1 = icmp eq ptr %cfg_src1, null
  br i1 %cfg_null1, label %err_read_cfg, label %lex_cfg_bb

err_read_cfg:
  ; For repl with a spec but no .cfg, launch repl with null cfg!
  br i1 %is_repl_cmd, label %do_repl_no_cfg, label %chk_smt_no_cfg

chk_smt_no_cfg:
  %smt_nc = load i32, ptr %smt_mode_p, align 4
  %is_smt_nc = icmp ne i32 %smt_nc, 0
  br i1 %is_smt_nc, label %smt_alloc_empty_cfg, label %err_read_cfg_msg

smt_alloc_empty_cfg:
  %cfg_empty = call ptr @arena_alloc(ptr %perm_arena, i64 96)
  %p_ecfg_dl = getelementptr inbounds %Config, ptr %cfg_empty, i32 0, i32 3
  store i32 0, ptr %p_ecfg_dl, align 4
  br label %apply_cli_overrides

do_repl_no_cfg:
  %repl_rc1 = call i32 @eval_repl(ptr %state_arena, ptr %mod, ptr null)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %repl_rc1

err_read_cfg_msg:
  call void @io_write_cstr(i32 2, ptr @.err_read_cfg)
  call void @io_write_cstr(i32 2, ptr %cfg_path)
  call void @io_write_nl(i32 2)
  br label %cleanup_151

lex_cfg_bb:
  %cfg_src = phi ptr [ %cfg_src0, %read_cfg ], [ %cfg_src1, %retry_cfg ]
  %cfg_len = load i64, ptr %cfg_len_p, align 8
  store i64 0, ptr %cfg_ntok_p, align 8
  %cfg_toks = call ptr @lex_cfg(ptr %perm_arena, ptr %cfg_src, i64 %cfg_len, ptr %cfg_ntok_p)
  %ct_null = icmp eq ptr %cfg_toks, null
  br i1 %ct_null, label %err_lex_cfg, label %parse_cfg_bb

err_lex_cfg:
  call void @io_write_cstr(i32 2, ptr @.err_lex_cfg)
  call void @io_write_cstr(i32 2, ptr %cfg_path)
  call void @io_write_nl(i32 2)
  br label %cleanup_151

parse_cfg_bb:
  %cfg_parsed = call ptr @arena_alloc(ptr %perm_arena, i64 96)
  ; Default: check_deadlock = 1 (TLC default)
  %p_cfg_dl0 = getelementptr inbounds %Config, ptr %cfg_parsed, i32 0, i32 3
  store i32 1, ptr %p_cfg_dl0, align 4

  %cfg_ntoks = load i64, ptr %cfg_ntok_p, align 8
  %pc_rc = call i32 @parse_cfg(ptr %perm_arena, ptr %cfg_toks, i64 %cfg_ntoks, ptr %cfg_parsed)
  %pc_err = icmp ne i32 %pc_rc, 0
  br i1 %pc_err, label %err_parse_cfg, label %apply_cli_overrides

err_parse_cfg:
  call void @io_write_cstr(i32 2, ptr @.err_parse_cfg)
  call void @io_write_cstr(i32 2, ptr %cfg_path)
  call void @io_write_nl(i32 2)
  br label %cleanup_151

; --- Apply CLI overrides onto %Config ---
apply_cli_overrides:
  %cfg = phi ptr [ %cfg_parsed, %parse_cfg_bb ], [ %cfg_empty, %smt_alloc_empty_cfg ]
  %p_cfg_dl = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 3
  ; Apply Apalache CLI --init / --next / --inv overrides
  %ai_str = load ptr, ptr %apa_init_p, align 8
  %has_ai = icmp ne ptr %ai_str, null
  br i1 %has_ai, label %set_apa_init, label %chk_apa_next

set_apa_init:
  %ai_len = call i64 @rt_strlen(ptr %ai_str)
  %ai_sym = call i32 @intern_str(ptr %ai_str, i64 %ai_len)
  %p_cfg_sp0 = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  store i32 0, ptr %p_cfg_sp0, align 4
  store i32 %ai_sym, ptr %cfg, align 4
  br label %chk_apa_next

chk_apa_next:
  %an_str = load ptr, ptr %apa_next_p, align 8
  %has_an = icmp ne ptr %an_str, null
  br i1 %has_an, label %set_apa_next, label %chk_apa_inv

set_apa_next:
  %an_len = call i64 @rt_strlen(ptr %an_str)
  %an_sym = call i32 @intern_str(ptr %an_str, i64 %an_len)
  %p_cfg_sp1 = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  store i32 0, ptr %p_cfg_sp1, align 4
  %p_cfg_next = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  store i32 %an_sym, ptr %p_cfg_next, align 4
  br label %chk_apa_inv

chk_apa_inv:
  %av_str = load ptr, ptr %apa_inv_p, align 8
  %has_av = icmp ne ptr %av_str, null
  br i1 %has_av, label %set_apa_inv, label %chk_apa_defaults

set_apa_inv:
  %av_len = call i64 @rt_strlen(ptr %av_str)
  %av_sym = call i32 @intern_str(ptr %av_str, i64 %av_len)
  %inv_arr = call ptr @arena_alloc(ptr %perm_arena, i64 4)
  store i32 %av_sym, ptr %inv_arr, align 4
  %p_cfg_invs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 4
  %p_cfg_ninvs = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 5
  store ptr %inv_arr, ptr %p_cfg_invs, align 8
  store i64 1, ptr %p_cfg_ninvs, align 8
  br label %chk_apa_defaults

chk_apa_defaults:
  %smt_def = load i32, ptr %smt_mode_p, align 4
  %is_smt_def = icmp ne i32 %smt_def, 0
  br i1 %is_smt_def, label %apa_def_check, label %apply_dl_check

apa_def_check:
  %p_cs_def = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 2
  %cur_sp = load i32, ptr %p_cs_def, align 4
  %sp_z = icmp eq i32 %cur_sp, 0
  br i1 %sp_z, label %apa_set_def_in, label %apply_dl_check

apa_set_def_in:
  %cur_in = load i32, ptr %cfg, align 4
  %in_z = icmp eq i32 %cur_in, 0
  %def_i = call i32 @intern_str(ptr @.str_def_init, i64 4)
  %in_v = select i1 %in_z, i32 %def_i, i32 %cur_in
  store i32 %in_v, ptr %cfg, align 4
  %p_cn_def = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 1
  %cur_nx = load i32, ptr %p_cn_def, align 4
  %nx_z = icmp eq i32 %cur_nx, 0
  %def_n = call i32 @intern_str(ptr @.str_def_next, i64 4)
  %nx_v = select i1 %nx_z, i32 %def_n, i32 %cur_nx
  store i32 %nx_v, ptr %p_cn_def, align 4
  br label %apply_dl_check

apply_dl_check:
  %dl_off = load i32, ptr %deadlock_off_p, align 4
  %disable_dl = icmp ne i32 %dl_off, 0
  br i1 %disable_dl, label %force_no_dl, label %apply_depth

force_no_dl:
  store i32 0, ptr %p_cfg_dl, align 4
  br label %apply_depth

apply_depth:
  %md_cli = load i64, ptr %max_depth_p, align 8
  %has_md = icmp sgt i64 %md_cli, 0
  br i1 %has_md, label %store_md, label %apply_flags

store_md:
  %p_cfg_md = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  store i64 %md_cli, ptr %p_cfg_md, align 8
  br label %apply_flags

apply_flags:
  %cf_cli = load i32, ptr %cli_flags_p, align 4
  %p_cfg_fl = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 13
  %cf_old = load i32, ptr %p_cfg_fl, align 4
  %cf_new = or i32 %cf_old, %cf_cli
  store i32 %cf_new, ptr %p_cfg_fl, align 4
  br label %bind_consts

; --- Bind constants & run model checker ---
bind_consts:
  %sim_en0 = load i32, ptr %simulate_p, align 4
  %sim_n0  = load i64, ptr %sim_num_p, align 8
  call void @checker_set_simulate(i32 %sim_en0, i64 %sim_n0)
  %bc_rc = call i32 @eval_bind_constants(ptr %state_arena, ptr %mod, ptr %cfg)
  %bc_err = icmp ne i32 %bc_rc, 0
  br i1 %bc_err, label %err_bind_consts, label %run_checker

err_bind_consts:
  call void @io_write_cstr(i32 2, ptr @.err_bind_consts)
  br label %cleanup_151

run_checker:
  br i1 %is_repl_cmd, label %do_repl_with_cfg, label %chk_aot_emit

do_repl_with_cfg:
  %repl_rc2 = call i32 @eval_repl(ptr %state_arena, ptr %mod, ptr %cfg)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %repl_rc2

chk_aot_emit:
  %aot_out = load ptr, ptr %aot_path_p, align 8
  %is_aot_mode = icmp ne ptr %aot_out, null
  br i1 %is_aot_mode, label %do_aot_emit, label %chk_emit_mlir_run

chk_emit_mlir_run:
  %em_out = load ptr, ptr %emit_mlir_p, align 8
  %is_em_run = icmp ne ptr %em_out, null
  br i1 %is_em_run, label %do_emit_mlir_run, label %chk_gpu_run

do_emit_mlir_run:
  %em_rc = call i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %em_out)
  %em_ok = icmp eq i32 %em_rc, 0
  br i1 %em_ok, label %em_success, label %em_try_aot

em_try_aot:
  %em_arc = call i32 @checker_aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %em_out)
  %em_aok = icmp eq i32 %em_arc, 0
  br i1 %em_aok, label %em_success, label %em_fail

em_success:
  call void @io_write_cstr(i32 1, ptr @.msg_mlir_ok)
  call void @io_write_cstr(i32 1, ptr %em_out)
  call void @io_write_nl(i32 1)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 0

em_fail:
  call void @io_write_cstr(i32 2, ptr @.err_mlir_unsup)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 75

chk_gpu_run:
  %smt_m = load i32, ptr %smt_mode_p, align 4
  %is_smt_m = icmp ne i32 %smt_m, 0
  br i1 %is_smt_m, label %do_smt_run, label %chk_gpu_only

do_smt_run:
  %smt_len_v = load i64, ptr %smt_len_p, align 8
  %smt_em_v  = load ptr, ptr %emit_smt_p, align 8
  %smt_gpu_v = load i32, ptr %gpu_mode_p, align 4
  %smt_rc = call i32 @smt_run_bmc(ptr %mod, ptr %cfg, i64 %smt_len_v, ptr %smt_em_v, i32 %smt_gpu_v)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %smt_rc

chk_gpu_only:
  call void @main_fmt_tmp_path(ptr %gpu_tmp_mlir, ptr @.str_gpu_pfx, i64 12, ptr @.str_ext_mlir, i64 5)
  call void @main_fmt_tmp_path(ptr %gpu_tmp_vis, ptr @.str_vis_pfx, i64 12, ptr @.str_ext_bin, i64 4)
  %grep_v = load i32, ptr %gpu_rep_p, align 4
  %is_grep_m = icmp ne i32 %grep_v, 0
  br i1 %is_grep_m, label %do_gpu_report, label %chk_gpu_mode

do_gpu_report:
  call void @gpu_mlir_set_report_mode(i32 1)
  %gr_rc = call i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  call void @gpu_mlir_set_report_mode(i32 0)
  %gr_ok = icmp eq i32 %gr_rc, 0
  %gr_json = load i32, ptr %gpu_rep_json_p, align 4
  br i1 %gr_ok, label %do_gpu_report_flat, label %do_gpu_report_try_aot

do_gpu_report_try_aot:
  %gr_arc = call i32 @checker_aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  %gr_aok = icmp eq i32 %gr_arc, 0
  br i1 %gr_aok, label %do_gpu_report_aot, label %do_gpu_report_flat

do_gpu_report_aot:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  %gr_sb = call i64 @aot_gpu_last_state_bytes()
  %gr_isj = icmp ne i32 %gr_json, 0
  br i1 %gr_isj, label %gr_aot_j, label %gr_aot_t
gr_aot_j:
  call void @io_write_cstr(i32 1, ptr @.s_gr_aot_json1)
  call void @io_write_i64(i32 1, i64 %gr_sb)
  call void @io_write_cstr(i32 1, ptr @.s_gr_aot_json2)
  br label %gr_aot_done
gr_aot_t:
  call void @io_write_cstr(i32 1, ptr @.s_gr_aot_txt1)
  call void @io_write_i64(i32 1, i64 %gr_sb)
  call void @io_write_cstr(i32 1, ptr @.s_gr_aot_txt2)
  br label %gr_aot_done
gr_aot_done:
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 0

do_gpu_report_flat:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  %gr_elig = select i1 %gr_ok, i32 1, i32 0
  call void @gpu_mlir_print_report(i32 %gr_elig, i32 %gr_json)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  %gr_exit = select i1 %gr_ok, i32 0, i32 1
  ret i32 %gr_exit

chk_gpu_mode:
  %gm_v = load i32, ptr %gpu_mode_p, align 4
  %is_gm_exp = icmp eq i32 %gm_v, 3
  br i1 %is_gm_exp, label %do_gpu_expand_direct, label %chk_gm_normal

do_gpu_expand_direct:
  %ged_rc = call i32 @checker_aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  %ged_ok = icmp eq i32 %ged_rc, 0
  br i1 %ged_ok, label %do_gpu_expand_set, label %do_run_checker
do_gpu_expand_set:
  store i32 1, ptr %gpu_mlir_active, align 4
  call void @aot_cpu_set_gpu_expand(ptr %gpu_tmp_mlir)
  br label %do_run_checker

chk_gm_normal:
  %is_gm_on = icmp sgt i32 %gm_v, 0
  br i1 %is_gm_on, label %do_gpu_run, label %chk_auto_gpu

chk_auto_gpu:
  ; Autonomous GPU activation (zero flags!): when neither --gpu nor --no-gpu nor explicit CPU/memory/trace/sim
  ; flags were passed, if irontla-gpu-runner exists and the spec is a large GPU-eligible spec
  ; with no depth cap or temporal properties, automatically accelerate on Metal/Vulkan GPU!
  %is_gm_auto = icmp eq i32 %gm_v, 0
  %ag_aotm = call i32 @aot_cpu_get_mode()
  %ag_aot0 = icmp eq i32 %ag_aotm, 0
  %ag_emem = call i32 @aot_cpu_has_explicit_mem_cfg()
  %ag_no_em = icmp eq i32 %ag_emem, 0
  %p_ag_np = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %ag_np = load i64, ptr %p_ag_np, align 8
  %ag_no_prop = icmp eq i64 %ag_np, 0
  %p_ag_md = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 12
  %ag_md = load i64, ptr %p_ag_md, align 8
  %ag_no_md = icmp eq i64 %ag_md, 0
  ; Also skip auto-GPU if any CPU-only CLI mode was requested (-simulate, -dump, -dfid, -continue, -tool, etc.)
  %ag_sim = load i32, ptr %simulate_p, align 4
  %ag_dt  = load i32, ptr %difftrace_p, align 4
  %ag_ct  = load i32, ptr %continue_p, align 4
  %ag_tl  = load i32, ptr %tool_p, align 4
  %ag_gte = load i32, ptr %gen_te_p, align 4
  %ag_f0  = or i32 %ag_sim, %ag_dt
  %ag_f1  = or i32 %ag_ct, %ag_tl
  %ag_f2  = or i32 %ag_f0, %ag_f1
  %ag_f3  = or i32 %ag_f2, %ag_gte
  %ag_no_f = icmp eq i32 %ag_f3, 0
  %ag_dd  = load ptr, ptr %dump_dot_p, align 8
  %ag_dj  = load ptr, ptr %dump_json_p, align 8
  %ag_df  = load ptr, ptr %diskfp_p, align 8
  %ag_dpl = load ptr, ptr %diskpool_p, align 8
  %ag_ckp = load ptr, ptr %ckpt_p, align 8
  %ag_rcv = load ptr, ptr %recover_p, align 8
  %ag_dtr = load ptr, ptr %disktr_p, align 8
  %ag_cov = load i64, ptr %coverage_p, align 8
  %ag_dfi = load i64, ptr %dfid_p, align 8
  %ag_p0  = icmp eq ptr %ag_dd, null
  %ag_p1  = icmp eq ptr %ag_dj, null
  %ag_p2  = icmp eq ptr %ag_df, null
  %ag_p3  = icmp eq ptr %ag_dpl, null
  %ag_p4  = icmp eq ptr %ag_ckp, null
  %ag_p5  = icmp eq ptr %ag_rcv, null
  %ag_p6  = icmp eq ptr %ag_dtr, null
  %ag_p7  = icmp eq i64 %ag_cov, 0
  %ag_p8  = icmp eq i64 %ag_dfi, 0
  %ag_pa  = and i1 %ag_p0, %ag_p1
  %ag_pb  = and i1 %ag_p2, %ag_p3
  %ag_pc  = and i1 %ag_p4, %ag_p5
  %ag_pd  = and i1 %ag_p6, %ag_p7
  %ag_pe  = and i1 %ag_pa, %ag_pb
  %ag_pf  = and i1 %ag_pc, %ag_pd
  %ag_pg  = and i1 %ag_pe, %ag_pf
  %ag_ph  = and i1 %ag_pg, %ag_p8
  %ag_c1 = and i1 %is_gm_auto, %ag_aot0
  %ag_c2 = and i1 %ag_no_prop, %ag_no_md
  %ag_c3 = and i1 %ag_no_em, %ag_no_f
  %ag_c4 = and i1 %ag_c1, %ag_c2
  %ag_c5 = and i1 %ag_c3, %ag_ph
  %ag_c6 = and i1 %ag_c4, %ag_c5
  br i1 %ag_c6, label %probe_auto_gpu, label %do_run_checker

probe_auto_gpu:
  ; First check built-in dynamic Vulkan GPU runtime (macOS/Windows single-binary)
  %ag_inproc = call i32 @gpu_vk_available()
  %ag_has_inproc = icmp ne i32 %ag_inproc, 0
  br i1 %ag_has_inproc, label %probe_auto_gpu_elig, label %probe_auto_gpu_ext

probe_auto_gpu_ext:
  ; Check <exe_dir>/irontla-gpu-runner first, then fallback ./build/irontla-gpu-runner
  %ag_e0 = load ptr, ptr %argv, align 8
  %ag_e0l = call i64 @rt_strlen(ptr %ag_e0)
  %ag_edl_p = alloca i64, align 8
  store i64 0, ptr %ag_edl_p, align 8
  %ag_edir = call ptr @extract_dir(ptr %perm_arena, ptr %ag_e0, i64 %ag_e0l, ptr %ag_edl_p)
  %ag_edl = load i64, ptr %ag_edl_p, align 8
  %ag_rpath = call ptr @str_concat2(ptr %perm_arena, ptr %ag_edir, i64 %ag_edl, ptr @.str_gpu_runner, i64 18)
  %ag_fd0 = call i32 @sys_open(ptr %ag_rpath, i32 0, i32 0)
  %ag_has0 = icmp sge i32 %ag_fd0, 0
  br i1 %ag_has0, label %probe_auto_gpu_close0, label %probe_auto_gpu_fb

probe_auto_gpu_close0:
  call i32 @sys_close(i32 %ag_fd0)
  br label %probe_auto_gpu_elig

probe_auto_gpu_fb:
  %ag_fd = call i32 @sys_open(ptr @.str_gpu_runner_fb, i32 0, i32 0)
  %ag_has_bin = icmp sge i32 %ag_fd, 0
  br i1 %ag_has_bin, label %probe_auto_gpu_close1, label %probe_auto_gpu_emb

probe_auto_gpu_emb:
  %ag_elen = load i64, ptr @g_gpu_runner_len, align 8
  %ag_has_emb = icmp sgt i64 %ag_elen, 0
  br i1 %ag_has_emb, label %probe_auto_gpu_elig, label %do_run_checker

probe_auto_gpu_close1:
  call i32 @sys_close(i32 %ag_fd)
  br label %probe_auto_gpu_elig

probe_auto_gpu_elig:
  %ag_erc = call i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  %ag_eok = icmp eq i32 %ag_erc, 0
  br i1 %ag_eok, label %probe_auto_gpu_sz, label %probe_auto_gpu_aot_emit

probe_auto_gpu_sz:
  %ag_bs = call i64 @gpu_mlir_last_bitset()
  %ag_big = icmp sge i64 %ag_bs, 1048576
  br i1 %ag_big, label %gpu_exec_prep, label %probe_auto_gpu_unlk

probe_auto_gpu_aot_emit:
  %ag_arc = call i32 @checker_aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  %ag_aok = icmp eq i32 %ag_arc, 0
  br i1 %ag_aok, label %probe_auto_gpu_aot_sz, label %do_run_checker

probe_auto_gpu_aot_sz:
  %ag_sb = call i64 @aot_gpu_last_state_bytes()
  %ag_abig = icmp sge i64 %ag_sb, 48
  br i1 %ag_abig, label %gpu_exec_prep, label %probe_auto_gpu_unlk

probe_auto_gpu_unlk:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  br label %do_run_checker

do_gpu_run:
  %gm_erc = call i32 @gpu_mlir_emit_file(ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  %gm_eok = icmp eq i32 %gm_erc, 0
  br i1 %gm_eok, label %gpu_exec_prep, label %gpu_try_aot

gpu_try_aot:
  %gm_arc = call i32 @checker_aot_gpu_emit_mlir(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %gpu_tmp_mlir)
  %gm_aok = icmp eq i32 %gm_arc, 0
  br i1 %gm_aok, label %gpu_exec_prep, label %gpu_fallback_unsup

gpu_fallback_unsup:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  %gm_rsn = call ptr @gpu_mlir_last_reason()
  call void @io_write_cstr(i32 2, ptr @.msg_gpu_fb)
  call void @io_write_cstr(i32 2, ptr %gm_rsn)
  call void @io_write_cstr(i32 2, ptr @.msg_gpu_fb2)
  call void @io_flush_all()
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  ret i32 150

gpu_exec_prep:
  %gpu_pre_rc = call i32 @checker_run_prechecks(ptr %mod)
  %gpu_pre_fail = icmp ne i32 %gpu_pre_rc, 0
  br i1 %gpu_pre_fail, label %gpu_pre_err, label %gpu_exec_prep_go

gpu_pre_err:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  call void @io_flush_all()
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  ret i32 %gpu_pre_rc

gpu_exec_prep_go:
  ; Build runner path: <exe_dir>/irontla-gpu-runner (fallback ./build/irontla-gpu-runner)
  %exe0 = load ptr, ptr %argv, align 8
  %exe0_len = call i64 @rt_strlen(ptr %exe0)
  %exe_dlen_p = alloca i64, align 8
  store i64 0, ptr %exe_dlen_p, align 8
  %exe_dir = call ptr @extract_dir(ptr %perm_arena, ptr %exe0, i64 %exe0_len, ptr %exe_dlen_p)
  %exe_dlen = load i64, ptr %exe_dlen_p, align 8
  %runner_p = call ptr @str_concat2(ptr %perm_arena, ptr %exe_dir, i64 %exe_dlen, ptr @.str_gpu_runner, i64 18)
  %gpu_be = load ptr, ptr %gpu_be_p, align 8
  %p_g_nprops = getelementptr inbounds %Config, ptr %cfg, i32 0, i32 7
  %g_nprops = load i64, ptr %p_g_nprops, align 8
  %g_has_props = icmp sgt i64 %g_nprops, 0
  %c_argv = alloca [12 x ptr], align 8
  %ca0 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 0
  %ca1 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 1
  %ca2 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 2
  %ca3 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 3
  store ptr %runner_p, ptr %ca0, align 8
  store ptr %gpu_tmp_mlir, ptr %ca1, align 8
  store ptr @.str_arg_backend, ptr %ca2, align 8
  store ptr %gpu_be, ptr %ca3, align 8
  %g_idx_p = alloca i64, align 8
  store i64 4, ptr %g_idx_p, align 8
  br i1 %g_has_props, label %g_add_expv, label %g_chk_dev
g_add_expv:
  call i32 @sys_unlink(ptr %gpu_tmp_vis)
  %gi0 = load i64, ptr %g_idx_p, align 8
  %gp0 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 %gi0
  store ptr @.str_arg_expv, ptr %gp0, align 8
  %gi1 = add i64 %gi0, 1
  %gp1 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 %gi1
  store ptr %gpu_tmp_vis, ptr %gp1, align 8
  %gi2 = add i64 %gi1, 1
  store i64 %gi2, ptr %g_idx_p, align 8
  br label %g_chk_dev
g_chk_dev:
  %gdev = call i32 @gpu_get_device_idx()
  %has_gdev = icmp sge i32 %gdev, 0
  br i1 %has_gdev, label %g_add_dev, label %g_chk_ooc
g_add_dev:
  %gdbuf = alloca [16 x i8], align 1
  %gd_end = getelementptr inbounds i8, ptr %gdbuf, i64 15
  store i8 0, ptr %gd_end, align 1
  br label %gd_fmt_loop
gd_fmt_loop:
  %gd_val = phi i32 [ %gdev, %g_add_dev ], [ %gd_q, %gd_fmt_loop ]
  %gd_pos = phi i64 [ 15, %g_add_dev ], [ %gd_pos1, %gd_fmt_loop ]
  %gd_rem = srem i32 %gd_val, 10
  %gd_q = sdiv i32 %gd_val, 10
  %gd_ch32 = add i32 %gd_rem, 48
  %gd_ch = trunc i32 %gd_ch32 to i8
  %gd_pos1 = sub i64 %gd_pos, 1
  %gd_p = getelementptr inbounds i8, ptr %gdbuf, i64 %gd_pos1
  store i8 %gd_ch, ptr %gd_p, align 1
  %gd_more = icmp sgt i32 %gd_q, 0
  br i1 %gd_more, label %gd_fmt_loop, label %gd_fmt_done
gd_fmt_done:
  %gd_dev_str = getelementptr inbounds i8, ptr %gdbuf, i64 %gd_pos1
  %gd0 = load i64, ptr %g_idx_p, align 8
  %gdp0 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 %gd0
  store ptr @.str_arg_dev, ptr %gdp0, align 8
  %gd1 = add i64 %gd0, 1
  %gdp1 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 %gd1
  store ptr %gd_dev_str, ptr %gdp1, align 8
  %gd2 = add i64 %gd1, 1
  store i64 %gd2, ptr %g_idx_p, align 8
  br label %g_chk_ooc
g_chk_ooc:
  %gooc = call i32 @gpu_get_ooc_mode()
  %has_gooc = icmp ne i32 %gooc, 0
  br i1 %has_gooc, label %g_add_ooc, label %g_term_argv
g_add_ooc:
  %go0 = load i64, ptr %g_idx_p, align 8
  %gop0 = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 %go0
  store ptr @.str_arg_ooc, ptr %gop0, align 8
  %go1 = add i64 %go0, 1
  store i64 %go1, ptr %g_idx_p, align 8
  br label %g_term_argv
g_term_argv:
  %gend = load i64, ptr %g_idx_p, align 8
  %gpend = getelementptr inbounds [12 x ptr], ptr %c_argv, i64 0, i64 %gend
  store ptr null, ptr %gpend, align 8
  call void @io_flush_all()
  ; Prefer built-in in-process dynamic Vulkan runner when available (zero fork/exec)
  %g_avail = call i32 @gpu_vk_available()
  %g_use_inproc = icmp ne i32 %g_avail, 0
  br i1 %g_use_inproc, label %gpu_inproc, label %gpu_spawn

gpu_inproc:
  %g_argc32 = trunc i64 %gend to i32
  %g_inproc_ec = call i32 @gpu_runner_main(i32 %g_argc32, ptr %c_argv)
  call void @io_flush_all()
  br label %gpu_chk_ooc_fb

gpu_spawn:
  %emb_gr_buf = alloca [512 x i8], align 1
  %emb_gr_p = call ptr @ensure_embedded_gpu_runner(ptr %emb_gr_buf)
  %gpid = call i32 @sys_fork()
  %g_is_child = icmp eq i32 %gpid, 0
  br i1 %g_is_child, label %gpu_child, label %gpu_parent

gpu_child:
  %genvp = call ptr @sys_get_envp()
  call i64 @sys_execve(ptr %runner_p, ptr %c_argv, ptr %genvp)
  ; Fallback path ./build/irontla-gpu-runner
  store ptr @.str_gpu_runner_fb, ptr %ca0, align 8
  call i64 @sys_execve(ptr @.str_gpu_runner_fb, ptr %c_argv, ptr %genvp)
  %has_emb_gr = icmp ne ptr %emb_gr_p, null
  br i1 %has_emb_gr, label %gpu_child_emb, label %gpu_child_fail
gpu_child_emb:
  store ptr %emb_gr_p, ptr %ca0, align 8
  call i64 @sys_execve(ptr %emb_gr_p, ptr %c_argv, ptr %genvp)
  br label %gpu_child_fail
gpu_child_fail:
  call void @sys_exit(i32 127)
  unreachable

gpu_parent:
  %g_fork_err = icmp slt i32 %gpid, 0
  br i1 %g_fork_err, label %gpu_fallback_norun, label %gpu_wait

gpu_wait:
  %gwstat_p = alloca i32, align 4
  store i32 0, ptr %gwstat_p, align 4
  call i32 @sys_wait4(i32 %gpid, ptr %gwstat_p)
  %gwstat_w = load i32, ptr %gwstat_p, align 4
  %g_sh = lshr i32 %gwstat_w, 8
  %g_wait_ec0 = and i32 %g_sh, 255
  %g_wsig = and i32 %gwstat_w, 127
  %g_wsig_nz = icmp ne i32 %g_wsig, 0
  %g_sig_ec = add i32 %g_wsig, 128
  %g_wait_ec = select i1 %g_wsig_nz, i32 %g_sig_ec, i32 %g_wait_ec0
  %g_missing = icmp eq i32 %g_wait_ec, 127
  br i1 %g_missing, label %gpu_fallback_norun, label %gpu_chk_ooc_fb

gpu_chk_ooc_fb:
  %gwstat = phi i32 [ 0, %gpu_inproc ], [ %gwstat_w, %gpu_wait ]
  %g_ec = phi i32 [ %g_inproc_ec, %gpu_inproc ], [ %g_wait_ec, %gpu_wait ]
  %g_ovf = icmp eq i32 %g_ec, 152
  %g_ooc_on = icmp ne i32 %gooc, 0
  %g_ooc_fb = and i1 %g_ovf, %g_ooc_on
  br i1 %g_ooc_fb, label %gpu_ooc_handoff, label %gpu_chk_auto_fb

gpu_chk_auto_fb:
  ; If GPU was auto-selected (gm_v == 0) and runner crashed or failed Vulkan/Metal init
  ; (signaled, or exit code not in {0, 11, 12}), transparently fall back to CPU!
  %g_was_auto = icmp eq i32 %gm_v, 0
  %g_sig = and i32 %gwstat, 127
  %g_signaled = icmp ne i32 %g_sig, 0
  %g_ok0 = icmp eq i32 %g_ec, 0
  %g_ok11 = icmp eq i32 %g_ec, 11
  %g_ok12 = icmp eq i32 %g_ec, 12
  %g_ok01 = or i1 %g_ok0, %g_ok11
  %g_ok_any = or i1 %g_ok01, %g_ok12
  %g_bad_ec = xor i1 %g_ok_any, true
  %g_auto_err = or i1 %g_signaled, %g_bad_ec
  %g_auto_fb = and i1 %g_was_auto, %g_auto_err
  br i1 %g_auto_fb, label %gpu_auto_fb_unlk, label %gpu_done

gpu_auto_fb_unlk:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  call i32 @sys_unlink(ptr %gpu_tmp_vis)
  br label %do_run_checker

gpu_ooc_handoff:
  call void @io_write_cstr(i32 2, ptr @.msg_gpu_ooc_fb)
  call void @io_flush_all()
  store i32 1, ptr %gpu_mlir_active, align 4
  call void @aot_cpu_set_gpu_expand(ptr %gpu_tmp_mlir)
  br label %do_run_checker

gpu_fallback_norun:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  call i32 @sys_unlink(ptr %gpu_tmp_vis)
  call void @io_write_cstr(i32 2, ptr @.msg_gpu_norun)
  call void @io_flush_all()
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  ret i32 150

gpu_done:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  %g_ok_zero = icmp eq i32 %g_ec, 0
  %g_do_live = and i1 %g_ok_zero, %g_has_props
  br i1 %g_do_live, label %gpu_run_live, label %gpu_ret_ec

gpu_run_live:
  %gw_fin = load i32, ptr %workers_p, align 4
  call void @checker_set_workers(i32 %gw_fin)
  %gl_rc = call i32 @checker_run_gpu_liveness(ptr %state_arena, ptr %mod, ptr %cfg, ptr %gpu_tmp_vis)
  call i32 @sys_unlink(ptr %gpu_tmp_vis)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %gl_rc

gpu_ret_ec:
  call i32 @sys_unlink(ptr %gpu_tmp_vis)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %g_ec

do_aot_emit:
  %aot_rc = call i32 @codegen_emit_ll(ptr %perm_arena, ptr %mod, ptr %cfg, ptr %aot_out)
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %aot_rc

do_run_checker:
  %w_final = load i32, ptr %workers_p, align 4
  call void @checker_set_workers(i32 %w_final)
  %nt_final = load i32, ptr %no_trace_p, align 4
  call void @checker_set_no_trace(i32 %nt_final)
  %sim_en = load i32, ptr %simulate_p, align 4
  %sim_n  = load i64, ptr %sim_num_p, align 8
  call void @checker_set_simulate(i32 %sim_en, i64 %sim_n)
  %h_sd = load i32, ptr %has_seed_p, align 4
  %sd_v = load i64, ptr %seed_p, align 8
  %do_sd = icmp ne i32 %h_sd, 0
  br i1 %do_sd, label %apply_seed, label %after_seed

apply_seed:
  call void @checker_set_seed(i64 %sd_v)
  call void @eval_set_seed(i64 %sd_v)
  br label %after_seed

after_seed:
  %dt_v = load i32, ptr %difftrace_p, align 4
  call void @checker_set_difftrace(i32 %dt_v)
  %ct_v = load i32, ptr %continue_p, align 4
  call void @checker_set_continue(i32 %ct_v)
  %tl_v = load i32, ptr %tool_p, align 4
  call void @checker_set_tool(i32 %tl_v)
  %dd_v = load ptr, ptr %dump_dot_p, align 8
  call void @checker_set_dump_dot(ptr %dd_v)
  %dj_v = load ptr, ptr %dump_json_p, align 8
  call void @checker_set_dump_json(ptr %dj_v)
  %df_v = load ptr, ptr %diskfp_p, align 8
  call void @checker_set_diskfp(ptr %df_v)
  %dpl_v = load ptr, ptr %diskpool_p, align 8
  call void @checker_set_diskpool(ptr %dpl_v)
  %ckp_v = load ptr, ptr %ckpt_p, align 8
  call void @checker_set_checkpoint(ptr %ckp_v)
  %rcv_v = load ptr, ptr %recover_p, align 8
  call void @checker_set_recover(ptr %rcv_v)
  %cov_v = load i64, ptr %coverage_p, align 8
  call void @checker_set_coverage(i64 %cov_v)
  %dfi_v2 = load i64, ptr %dfid_p, align 8
  call void @checker_set_dfid(i64 %dfi_v2)
  %gte_v = load i32, ptr %gen_te_p, align 4
  call void @checker_set_gen_spec_te(i32 %gte_v)
  %dtr_v = load ptr, ptr %disktr_p, align 8
  call void @checker_set_disktrace(ptr %dtr_v)
  %sany_inv_rc = call i32 @sany_check_invariants(ptr %mod, ptr %cfg)
  %sany_inv_bad = icmp ne i32 %sany_inv_rc, 0
  br i1 %sany_inv_bad, label %cleanup_150, label %run_checker_bb

run_checker_bb:
  %chk_rc = call i32 @checker_run(ptr %perm_arena, ptr %state_arena, ptr %mod, ptr %cfg)
  %gma_v = load i32, ptr %gpu_mlir_active, align 4
  %gma_on = icmp ne i32 %gma_v, 0
  br i1 %gma_on, label %unlk_gpu_mlir, label %chk_ret_clean
unlk_gpu_mlir:
  call i32 @sys_unlink(ptr %gpu_tmp_mlir)
  br label %chk_ret_clean
chk_ret_clean:
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 %chk_rc

cleanup_1:
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 1

cleanup_150:
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 150

cleanup_151:
  call void @arena_destroy(ptr %state_arena)
  call void @arena_destroy(ptr %perm_arena)
  call void @io_flush_all()
  ret i32 151
}

attributes #0 = { "no-builtins" }
