; =============================================================================
; IronTLA Native AOT Parallel Lock-Free BFS Runtime (runtime/aot_bfs_runtime.ll)
; =============================================================================
; 100% pure no_std LLVM IR. Linked with runtime/sys_<target>.ll, mem.ll, io.ll
; and the spec-compiled LLVM IR module via llvm-link + opt -O3 + llc -O3.
;
; Spec module provides:
;   @AOT_STATE_BYTES    = constant i64 <bytes>   (multiple of 8)
;   @AOT_CHECK_DEADLOCK = constant i32 <0|1>
;   define void @aot_emit_init(ptr %ctx)
;   define void @aot_expand_state(ptr %cur, ptr %ctx)
;   define i64  @aot_hash_state(ptr %st)
;   define i32  @aot_check_invariants(ptr %st)
;   define ptr  @aot_inv_name(i32 %idx)          (1-based)
; =============================================================================

; Spec-provided externals
@AOT_STATE_BYTES    = external constant i64
@AOT_CHECK_DEADLOCK = external constant i32
declare void @aot_emit_init(ptr %ctx)
declare void @aot_expand_state(ptr %cur, ptr %ctx)
declare i64  @aot_hash_state(ptr %st)
declare i32  @aot_check_invariants(ptr %st)
declare i32  @aot_check_invariants_mask(ptr %st, i64 %dmask)
declare ptr  @aot_inv_name(i32 %idx)

; LLVM intrinsics
declare void @llvm.prefetch.p0(ptr nocapture readonly, i32 immarg, i32 immarg, i32 immarg)
declare void @llvm.memcpy.p0.p0.i64(ptr noalias nocapture writeonly, ptr noalias nocapture readonly, i64, i1 immarg)
declare void @llvm.memset.p0.i64(ptr nocapture writeonly, i8, i64, i1 immarg)

; Runtime syscalls & helpers
declare ptr  @sys_mmap_shared(i64)
declare i32  @sys_munmap(ptr, i64)
declare i32  @sys_madvise_dontneed(ptr, i64)
declare i32  @sys_madvise_hugepage(ptr, i64)
declare i32  @sys_open(ptr, i32, i32)
declare i32  @sys_close(i32)
declare i64  @sys_read(i32, ptr, i64)
declare i64  @sys_write(i32, ptr, i64)
declare i64  @sys_lseek(i32, i64, i32)
declare i32  @sys_ftruncate(i32, i64)
declare i32  @sys_punch_hole(i32, i64, i64)
declare void @sys_sched_yield()
declare ptr  @sys_mmap_file(i32, i64)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare i64  @sys_execve(ptr, ptr, ptr)
declare ptr  @sys_get_envp()
declare i32  @sys_ulock_wait(ptr, i32)
declare i32  @sys_ulock_wake_all(ptr)
declare i32  @sys_ncpu()
declare i64  @sys_total_ram()
declare i64  @sys_free_disk(ptr)
declare i64  @sys_time_ms()
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
declare void @io_flush_all()
declare void @io_write_nl(i32)
declare ptr  @rt_memcpy(ptr, ptr, i64)
declare i1   @rt_cstreq(ptr, ptr)
declare i64  @rt_strlen(ptr)
declare i64  @str_to_i64(ptr, i64, ptr)

; Shared BFS control block (allocated in MAP_SHARED, 4096 bytes)
;  0: i64 fp_cap         (current hash table capacity, power of 2)
;  1: i64 fp_mask        (fp_cap - 1)
;  2: i32 active_fp      (0 = fp_slab_a, 1 = fp_slab_b)
;  3: i32 active_front   (0 = front_a -> front_b, 1 = front_b -> front_a)
;  4: i64 cur_len        (states in current frontier)
;  5: i64 next_len       (atomic append cursor in next frontier)
;  6: i64 work_cursor    (atomic chunk stealing cursor in current frontier)
;  7: i64 total_gen      (atomic total generated states)
;  8: i64 total_dist     (atomic total distinct states)
;  9: i32 epoch          (barrier generation; odd/even or monotonic counter)
; 10: i32 cmd            (0 = wait, 1 = expand_level, 2 = rehash_fp, 3 = exit)
; 11: i32 done_cnt       (atomic workers completed current epoch)
; 12: i32 num_workers    (total workers including parent)
; 13: i32 err_code       (0 = ok, 11 = deadlock, 12 = invariant)
; 14: i32 err_inv        (1-based violated invariant index)
; 15: i64 rehash_old_cap (old capacity during cmd=2 rehash)
; 16: i64 rehash_cursor  (atomic chunk cursor during cmd=2 rehash)
; 17: i32 check_deadlock (0 or 1)
; 18: i32 fp_mode        (0=64b dyn, 1=32b compact, 2=16b compact, 3=24b bucket, 4=100B+ disk-dedup)
; 19: i32 shard_mask     (num_shards - 1; 0 for single slab)
; 20: i64 max_dyn_cap    (auto-adapted dynamic growth ceiling)
; 21: i64 dd_cache_mask  (RAM hot-cache mask in fp_mode=4)
; 22: i64 chunk_size     (dynamic work-stealing chunk size: 256..8192)
; 23: i32 fr_comp        (0=raw mmap frontier, 1=XOR-delta + zero-run RLE compressed blocks)
; 24: i64 cur_blks       (number of compressed blocks in cur_front when fr_comp=1)
; 25: i64 next_blks      (atomic compressed block count in next_front)
; 26: i64 next_bytes     (atomic compressed byte offset in next_front)
; 27: i64 cand_bytes     (atomic bytes written to cand_p*.bin in current micro-batch)
; 28: i64 cand_cap       (max bytes per mid-level cand_p*.bin micro-batch; 0=unlimited)
; 29: i32 fr_push_lock   (4-instruction spinlock keeping compressed block offsets strictly monotonic)
; 30: i32 gpu_ing_slot   (0 or 1: double-buffered GPU IPC slot for 12-core parallel epoch=7 ingest)
%AotCtrl = type {
  i64, i64, i32, i32,
  i64, i64, i64, i64, i64,
  i32, i32, i32, i32, i32, i32,
  i64, i64, i32, i32,
  i32, i64, i64, i64,
  i32, i64, i64, i64,
  i64, i64, i32, i32
}
%FrBlk = type { i64, i32, i32 } ; { byte_off, comp_bytes, state_cnt }

; Per-worker stack-allocated context passed to @aot_expand_state / @aot_bfs_emit
;  0: ptr ctrl           (%AotCtrl*)
;  1: ptr fp_tbl         (active fingerprint table or RAM hot-cache in disk-dedup)
;  2: i64 fp_mask        (per-shard slot mask or bucket mask)
;  3: ptr next_front     (active next frontier base)
;  4: ptr local_buf      (256 * state_bytes stack buffer)
;  5: i64 local_cnt      (0..256)
;  6: i64 local_gen      (generated count this level)
;  7: i64 local_dist     (distinct count this level)
;  8: i64 state_bytes    (@AOT_STATE_BYTES)
;  9: i32 cur_has_succ   (1 if current expanded state emitted >= 1 successor)
; 10: i32 fp_mode        (0=64b, 1=32b, 2=16b, 3=24b, 4=disk-dedup)
; 11: ptr cand_fps       ([64 x i64] L1 prefetch batch fingerprints)
; 12: ptr cand_dmasks    ([64 x i64] L1 prefetch batch dirty masks)
; 13: ptr cand_sts       (64 * state_bytes L1 prefetch batch states)
; 14: i64 cand_cnt       (0..64)
; 15: i64 cur_dmask      (current action disjunct static write-set bitmask)
; 16: i32 shard_mask     (num_shards - 1)
; 17: i32 _pad
; 18: ptr dd_wbuf        (64 * 1024 B worker-local partition write buffers)
; 19: ptr dd_wlen        ([64 x i32] bytes buffered per partition)
%AotCtx = type { ptr, ptr, i64, ptr, ptr, i64, i64, i64, i64, i32, i32, ptr, ptr, ptr, i64, i64, i32, i32, ptr, ptr }

; Global pointers set before fork() so all children inherit identical addresses
@g_ctrl       = internal global ptr null, align 8
@g_fp_a       = internal global ptr null, align 8
@g_fp_b       = internal global ptr null, align 8
@g_fp_shards  = internal global [64 x ptr] zeroinitializer, align 8
@g_front_a    = internal global ptr null, align 8
@g_front_b    = internal global ptr null, align 8
@g_fr_idx_a   = internal global ptr null, align 8 ; [16777216 x %FrBlk] (256 MiB lazy MAP_SHARED, up to 4.29B states/level)
@g_fr_idx_b   = internal global ptr null, align 8 ; [16777216 x %FrBlk] (256 MiB lazy MAP_SHARED, up to 4.29B states/level)
@g_dd_locks   = internal global ptr null, align 8 ; [64 x i32] in MAP_SHARED
@g_dd_ccnt    = internal global ptr null, align 8 ; [64 x i64] in MAP_SHARED
@g_dd_fcnt    = internal global ptr null, align 8 ; [64 x i64] in MAP_SHARED (shared across parallel merge workers!)
@g_dd_cfds    = internal global [64 x i32] zeroinitializer, align 4
@g_dd_ffds    = internal global [64 x i32] zeroinitializer, align 4
@g_dd_ffds_b  = internal global [64 x i32] zeroinitializer, align 4 ; ping-pong fpB_pXX.bin for O(1)-RAM streaming merge
@g_dd_factive = internal global ptr null, align 8                   ; [64 x i32] in MAP_SHARED (0=ffds, 1=ffds_b)
@g_dd_opened  = internal global i32 0, align 4
@g_dd_wbuf_p  = internal global ptr null, align 8 ; lazy per-process 64 KB write buffer (fp_mode=4 only)
@g_dd_wlen_p  = internal global [64 x i32] zeroinitializer, align 16
@g_dd_sbuf_p  = internal global ptr null, align 8 ; persistent per-process merge scratch buffer (zero per-epoch mmap!)
@g_dd_cbuf_p  = internal global ptr null, align 8 ; persistent per-process candidate read buffer (zero per-part mmap!)
@g_dd_cbuf_cap = internal global i64 0, align 8
@g_dd_rtmp_p  = internal global ptr null, align 8 ; persistent per-process radix scatter buffer (zero copy-back!)
@g_dd_rtmp_cap = internal global i64 0, align 8
@g_dd_ibuf_p  = internal global ptr null, align 8 ; persistent per-process 16B {fp, off} indirect sort buffer (8x smaller!)
@g_dd_ibuf_cap = internal global i64 0, align 8
@g_dd_lbytes  = internal global i64 0, align 8 ; per-process batched cand_bytes accumulator (64x fewer atomics!)
@g_gpu_ipc    = internal global ptr null, align 8 ; 512 MiB (2x256 MiB) double-buffered MAP_SHARED IPC for GPU-Expand daemon
@g_gpu_ipc_fd = internal global i32 -1, align 4
@g_gpu_pid    = internal global i32 0, align 4
@g_gpu_seq    = internal global i64 1, align 8
@g_gpu_seq1   = internal global i64 1, align 8
@g_gpu_mlir   = internal global ptr null, align 8

@.fl_gpu_exp  = private unnamed_addr constant [13 x i8] c"--gpu-expand\00"
@.sp_gpu_ipc  = private unnamed_addr constant [25 x i8] c"/tmp/irontla_gpu_ipc.bin\00"
@.s_gpu_run1  = private unnamed_addr constant [27 x i8] c"./build/irontla-gpu-runner\00"
@.s_gpu_run2  = private unnamed_addr constant [19 x i8] c"irontla-gpu-runner\00"
@.s_gpu_ed    = private unnamed_addr constant [16 x i8] c"--expand-daemon\00"
@.msg_gpu_exp = private unnamed_addr constant [77 x i8] c"[IronTLA] Hybrid GPU-Expand + 64-partition exact-64b SSD disk-dedup active.\0A\00"

; CLI flag strings
@.fl_workers  = private unnamed_addr constant [9 x i8]  c"-workers\00"
@.fl_auto     = private unnamed_addr constant [5 x i8]  c"auto\00"
@.fl_deadlock = private unnamed_addr constant [10 x i8] c"-deadlock\00"
@.fl_depth    = private unnamed_addr constant [7 x i8]  c"-depth\00"
@.fl_compact  = private unnamed_addr constant [10 x i8] c"--compact\00"
@.fl_cbits    = private unnamed_addr constant [15 x i8] c"--compact-bits\00"
@.fl_fpbits   = private unnamed_addr constant [10 x i8] c"--fp-bits\00"
@.fl_shards   = private unnamed_addr constant [9 x i8]  c"--shards\00"
@.fl_cachemb  = private unnamed_addr constant [11 x i8] c"--cache-mb\00"
@.fl_mram     = private unnamed_addr constant [10 x i8] c"--max-ram\00"
@.fl_cfr      = private unnamed_addr constant [20 x i8] c"--compress-frontier\00"
@.fl_spill    = private unnamed_addr constant [8 x i8]  c"--spill\00"
@.fl_dd       = private unnamed_addr constant [13 x i8] c"--disk-dedup\00"
@.fl_ckp      = private unnamed_addr constant [17 x i8] c"--checkpoint-dir\00"
@.fl_rcv      = private unnamed_addr constant [14 x i8] c"--recover-dir\00"
@.sp_fpa      = private unnamed_addr constant [18 x i8] c"/irontla_fp_a.bin\00"
@.sp_fpb      = private unnamed_addr constant [18 x i8] c"/irontla_fp_b.bin\00"
@.sp_fra      = private unnamed_addr constant [18 x i8] c"/irontla_fr_a.bin\00"
@.sp_frb      = private unnamed_addr constant [18 x i8] c"/irontla_fr_b.bin\00"
@.sp_ckpt     = private unnamed_addr constant [22 x i8] c"/irontla_aot_ckpt.bin\00"
@.sp_cand     = private unnamed_addr constant [9 x i8]  c"/cand_p0\00"
@.sp_fp_p     = private unnamed_addr constant [7 x i8]  c"/fp_p0\00"
@.sp_fp_pb    = private unnamed_addr constant [8 x i8]  c"/fpB_p0\00"
@.sp_bin      = private unnamed_addr constant [5 x i8]  c".bin\00"
@.dir_vartmp  = private unnamed_addr constant [9 x i8]  c"/var/tmp\00"
@.dir_dot     = private unnamed_addr constant [2 x i8]  c".\00"
@.msg_auto_sp  = private unnamed_addr constant [71 x i8] c"[IronTLA] Auto-spilling BFS frontiers to disk to stay within RAM cap.\0A\00"
@.msg_auto_dd  = private unnamed_addr constant [80 x i8] c"[IronTLA] Auto-escalated to 64-partition external disk-dedup (exact 64b hash).\0A\00"
@.msg_auto_cmp = private unnamed_addr constant [72 x i8] c"[IronTLA] Auto-compacting fingerprint table (8B -> 4B) within RAM cap.\0A\00"
@.msg_auto_cfr = private unnamed_addr constant [84 x i8] c"[IronTLA] Auto-enabled column-bitpacked compressed frontiers (saving 8x-15x disk).\0A\00"

; TLC-compatible output messages
@.msg_ok      = private unnamed_addr constant [52 x i8] c"Model checking completed. No error has been found.\0A\00"
@.msg_dl      = private unnamed_addr constant [26 x i8] c"Error: Deadlock reached.\0A\00"
@.msg_inv1    = private unnamed_addr constant [18 x i8] c"Error: Invariant \00"
@.msg_inv2    = private unnamed_addr constant [15 x i8] c" is violated.\0A\00"
@.msg_ovf     = private unnamed_addr constant [68 x i8] c"Error: State space overflow (use --compact, --fp-bits, or --spill)\0A\00"
@.msg_st1     = private unnamed_addr constant [20 x i8] c" states generated, \00"
@.msg_st2     = private unnamed_addr constant [25 x i8] c" distinct states found, \00"
@.msg_st3     = private unnamed_addr constant [24 x i8] c" states left on queue.\0A\00"
@.msg_dep1    = private unnamed_addr constant [49 x i8] c"The depth of the complete state graph search is \00"
@.msg_dep2    = private unnamed_addr constant [3 x i8]  c".\0A\00"
@.msg_fin1    = private unnamed_addr constant [13 x i8] c"Finished in \00"
@.msg_fin2    = private unnamed_addr constant [4 x i8]  c"ms\0A\00"
@.msg_oom     = private unnamed_addr constant [38 x i8] c"Error: AOT runtime mmap OOM failure.\0A\00"
@.msg_prog1   = private unnamed_addr constant [10 x i8] c"Progress(\00"
@.msg_prog2   = private unnamed_addr constant [6 x i8]  c") at \00"
@.msg_prog3   = private unnamed_addr constant [4 x i8]  c"s: \00"

; Helper: open + (optional ftruncate) + mmap_file for spill dir, or anonymous MAP_SHARED if dir == null
define internal ptr @aot_alloc_slab(ptr %spill_dir, ptr %suffix, i64 %bytes, i32 %keep_existing, ptr %out_fd) {
entry:
  store i32 -1, ptr %out_fd, align 4
  %has_sp = icmp ne ptr %spill_dir, null
  br i1 %has_sp, label %do_file, label %do_anon

do_anon:
  %pa = call ptr @sys_mmap_shared(i64 %bytes)
  %pa_ok = icmp ne ptr %pa, null
  br i1 %pa_ok, label %hint_hp, label %ret_pa
hint_hp:
  call i32 @sys_madvise_hugepage(ptr %pa, i64 %bytes)
  br label %ret_pa
ret_pa:
  ret ptr %pa

do_file:
  %pbuf = alloca [512 x i8], align 1
  %dlen = call i64 @rt_strlen(ptr %spill_dir)
  %slen = call i64 @rt_strlen(ptr %suffix)
  %tot = add i64 %dlen, %slen
  %too = icmp sge i64 %tot, 510
  br i1 %too, label %ret_null, label %build_p

build_p:
  call ptr @rt_memcpy(ptr %pbuf, ptr %spill_dir, i64 %dlen)
  %p2 = getelementptr inbounds i8, ptr %pbuf, i64 %dlen
  %slen1 = add i64 %slen, 1
  call ptr @rt_memcpy(ptr %p2, ptr %suffix, i64 %slen1)
  ; keep_existing=1 -> O_RDWR (2) for checkpoint recovery; else O_RDWR|O_CREAT|O_TRUNC (1538)
  %is_keep = icmp ne i32 %keep_existing, 0
  %oflags = select i1 %is_keep, i32 2, i32 1538
  %fd = call i32 @sys_open(ptr %pbuf, i32 %oflags, i32 420)
  %fbad = icmp slt i32 %fd, 0
  br i1 %fbad, label %ret_null, label %chk_trunc

chk_trunc:
  br i1 %is_keep, label %do_map, label %do_trunc

do_trunc:
  %trc = call i32 @sys_ftruncate(i32 %fd, i64 %bytes)
  %tbad = icmp slt i32 %trc, 0
  br i1 %tbad, label %fail_c, label %do_map

do_map:
  %pm = call ptr @sys_mmap_file(i32 %fd, i64 %bytes)
  %mbad = icmp eq ptr %pm, null
  br i1 %mbad, label %fail_c, label %ok_map

ok_map:
  store i32 %fd, ptr %out_fd, align 4
  ret ptr %pm

fail_c:
  call i32 @sys_close(i32 %fd)
  br label %ret_null

ret_null:
  ret ptr null
}

; -----------------------------------------------------------------------------
; @aot_set_dirty_mask(ptr %ctx, i64 %mask): set static write-set bitmask for
; incremental invariant checking on the current action disjunct.
; -----------------------------------------------------------------------------
define void @aot_set_dirty_mask(ptr %ctx, i64 %mask) alwaysinline {
entry:
  %p_dm = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 15
  store i64 %mask, ptr %p_dm, align 8
  ret void
}

; -----------------------------------------------------------------------------
; @aot_probe_24bit(ptr %tbl, i64 %bmask, i64 %fp) -> i32 (0=dup, 1=new, 2=ovf)
; 64-byte cache-line bucketed 24-bit compact tags:
;   bytes 0..3: i32 lock_cnt (bit 31 = spinlock, bits 0..4 = count 0..20)
;   bytes 4..63: 20 x 3-byte (24-bit) non-zero tags (3.2 bytes/slot)
; Read-first lock-free scan hits duplicates with zero atomic RMWs!
; -----------------------------------------------------------------------------
define internal i32 @aot_probe_24bit(ptr %tbl, i64 %bmask, i64 %fp) {
entry:
  %t0 = lshr i64 %fp, 40
  %t1 = and i64 %t0, 16777215
  %tz = icmp eq i64 %t1, 0
  %tag = select i1 %tz, i64 1, i64 %t1
  %b0 = trunc i64 %tag to i8
  %t_s8 = lshr i64 %tag, 8
  %b1 = trunc i64 %t_s8 to i8
  %t_s16 = lshr i64 %tag, 16
  %b2 = trunc i64 %t_s16 to i8
  %bk0 = and i64 %fp, %bmask
  br label %bk_loop

bk_loop:
  %bk = phi i64 [ %bk0, %entry ], [ %bk_next, %bk_step ]
  %pr = phi i32 [ 0, %entry ], [ %pr1, %bk_step ]
  %bk_off = shl i64 %bk, 6
  %bp = getelementptr inbounds i8, ptr %tbl, i64 %bk_off
  ; Lock-free read-first scan of existing entries
  %lc0 = load atomic i32, ptr %bp acquire, align 4
  %cnt0 = and i32 %lc0, 31
  br label %rf_loop

rf_loop:
  %ri = phi i32 [ 0, %bk_loop ], [ %ri1, %rf_next ]
  %rdone = icmp sge i32 %ri, %cnt0
  br i1 %rdone, label %chk_full_rf, label %rf_chk

rf_chk:
  %ri64 = zext i32 %ri to i64
  %r3 = mul i64 %ri64, 3
  %ro = add i64 %r3, 4
  %rp0 = getelementptr inbounds i8, ptr %bp, i64 %ro
  %ro1 = add i64 %ro, 1
  %rp1 = getelementptr inbounds i8, ptr %bp, i64 %ro1
  %ro2 = add i64 %ro, 2
  %rp2 = getelementptr inbounds i8, ptr %bp, i64 %ro2
  %v0 = load i8, ptr %rp0, align 1
  %v1 = load i8, ptr %rp1, align 1
  %v2 = load i8, ptr %rp2, align 1
  %m0 = icmp eq i8 %v0, %b0
  %m1 = icmp eq i8 %v1, %b1
  %m2 = icmp eq i8 %v2, %b2
  %m01 = and i1 %m0, %m1
  %hit = and i1 %m01, %m2
  br i1 %hit, label %ret_dup, label %rf_next

rf_next:
  %ri1 = add i32 %ri, 1
  br label %rf_loop

chk_full_rf:
  %full_rf = icmp sge i32 %cnt0, 20
  br i1 %full_rf, label %bk_next_chk, label %lock_spin

lock_spin:
  %lc_cur = load atomic i32, ptr %bp monotonic, align 4
  %locked = icmp slt i32 %lc_cur, 0
  br i1 %locked, label %lock_spin, label %try_lock

try_lock:
  %lc_want = or i32 %lc_cur, -2147483648
  %lcas = cmpxchg ptr %bp, i32 %lc_cur, i32 %lc_want acquire monotonic, align 4
  %lok = extractvalue { i32, i1 } %lcas, 1
  br i1 %lok, label %locked_scan, label %lock_spin

locked_scan:
  %cnt_l = and i32 %lc_cur, 31
  br label %ls_loop

ls_loop:
  %li = phi i32 [ %cnt0, %locked_scan ], [ %li1, %ls_next ]
  %ldone = icmp sge i32 %li, %cnt_l
  br i1 %ldone, label %chk_full_l, label %ls_chk

ls_chk:
  %li64 = zext i32 %li to i64
  %l3 = mul i64 %li64, 3
  %lo = add i64 %l3, 4
  %lp0 = getelementptr inbounds i8, ptr %bp, i64 %lo
  %lo1 = add i64 %lo, 1
  %lp1 = getelementptr inbounds i8, ptr %bp, i64 %lo1
  %lo2 = add i64 %lo, 2
  %lp2 = getelementptr inbounds i8, ptr %bp, i64 %lo2
  %lv0 = load i8, ptr %lp0, align 1
  %lv1 = load i8, ptr %lp1, align 1
  %lv2 = load i8, ptr %lp2, align 1
  %lm0 = icmp eq i8 %lv0, %b0
  %lm1 = icmp eq i8 %lv1, %b1
  %lm2 = icmp eq i8 %lv2, %b2
  %lm01 = and i1 %lm0, %lm1
  %lhit = and i1 %lm01, %lm2
  br i1 %lhit, label %unlock_dup, label %ls_next

ls_next:
  %li1 = add i32 %li, 1
  br label %ls_loop

chk_full_l:
  %full_l = icmp sge i32 %cnt_l, 20
  br i1 %full_l, label %unlock_next, label %do_ins

do_ins:
  %ins64 = zext i32 %cnt_l to i64
  %i3 = mul i64 %ins64, 3
  %io = add i64 %i3, 4
  %ip0 = getelementptr inbounds i8, ptr %bp, i64 %io
  %io1 = add i64 %io, 1
  %ip1 = getelementptr inbounds i8, ptr %bp, i64 %io1
  %io2 = add i64 %io, 2
  %ip2 = getelementptr inbounds i8, ptr %bp, i64 %io2
  store i8 %b0, ptr %ip0, align 1
  store i8 %b1, ptr %ip1, align 1
  store i8 %b2, ptr %ip2, align 1
  %cnt_new = add i32 %cnt_l, 1
  store atomic i32 %cnt_new, ptr %bp release, align 4
  ret i32 1

unlock_dup:
  store atomic i32 %cnt_l, ptr %bp release, align 4
  br label %ret_dup

unlock_next:
  store atomic i32 %cnt_l, ptr %bp release, align 4
  br label %bk_next_chk

bk_next_chk:
  %pr1 = add i32 %pr, 1
  %ovf = icmp uge i32 %pr1, 4096
  br i1 %ovf, label %ret_ovf, label %bk_step

bk_step:
  %bks1 = add i64 %bk, 1
  %bk_next = and i64 %bks1, %bmask
  br label %bk_loop

ret_dup:
  ret i32 0

ret_ovf:
  ret i32 2
}

; -----------------------------------------------------------------------------
; @aot_read_all / @aot_write_all: loop sys_read/sys_write in <=1 GiB chunks
; so 100B+ disk-dedup partitions > 2 GiB never suffer POSIX short read/write!
; -----------------------------------------------------------------------------
define internal void @aot_read_all(i32 %fd, ptr %buf, i64 %len) noinline {
entry:
  br label %loop
loop:
  %off = phi i64 [ 0, %entry ], [ %off1, %cont ]
  %rem = sub i64 %len, %off
  %done = icmp sle i64 %rem, 0
  br i1 %done, label %ret_end, label %step
step:
  %big = icmp sgt i64 %rem, 1073741824
  %chk = select i1 %big, i64 1073741824, i64 %rem
  %p = getelementptr inbounds i8, ptr %buf, i64 %off
  %n = call i64 @sys_read(i32 %fd, ptr %p, i64 %chk)
  %eof = icmp sle i64 %n, 0
  br i1 %eof, label %ret_end, label %cont
cont:
  %off1 = add i64 %off, %n
  br label %loop
ret_end:
  ret void
}

define internal void @aot_write_all(i32 %fd, ptr %buf, i64 %len) noinline {
entry:
  br label %loop
loop:
  %off = phi i64 [ 0, %entry ], [ %off1, %cont ]
  %rem = sub i64 %len, %off
  %done = icmp sle i64 %rem, 0
  br i1 %done, label %ret_end, label %step
step:
  %big = icmp sgt i64 %rem, 1073741824
  %chk = select i1 %big, i64 1073741824, i64 %rem
  %p = getelementptr inbounds i8, ptr %buf, i64 %off
  %n = call i64 @sys_write(i32 %fd, ptr %p, i64 %chk)
  %err = icmp sle i64 %n, 0
  br i1 %err, label %ret_end, label %cont
cont:
  %off1 = add i64 %off, %n
  br label %loop
ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_dd_flush_part(ptr %ctx, i64 %part): flush one partition's worker-local
; 1 KB write buffer to cand_pXX.bin in a single sys_write() under partition lock.
; -----------------------------------------------------------------------------
define internal void @aot_dd_flush_part(ptr %ctx, i64 %part) noinline {
entry:
  %p_wl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 19
  %wlen_arr = load ptr, ptr %p_wl, align 8
  %lp = getelementptr inbounds i32, ptr %wlen_arr, i64 %part
  %blen32 = load i32, ptr %lp, align 4
  %empty = icmp sle i32 %blen32, 0
  br i1 %empty, label %ret_end, label %do_fl

do_fl:
  %p_wb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 18
  %wbuf = load ptr, ptr %p_wb, align 8
  %boff = shl i64 %part, 12
  %bptr = getelementptr inbounds i8, ptr %wbuf, i64 %boff
  %blen = sext i32 %blen32 to i64
  %p_sb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %sb = load i64, ptr %p_sb, align 8
  %rec_sz = add i64 %sb, 8
  %nrecs = sdiv i64 %blen, %rec_sz

  %locks = load ptr, ptr @g_dd_locks, align 8
  %lptr = getelementptr inbounds i32, ptr %locks, i64 %part
  br label %spin_l

spin_l:
  %lcas = cmpxchg ptr %lptr, i32 0, i32 1 acquire monotonic, align 4
  %lok = extractvalue { i32, i1 } %lcas, 1
  br i1 %lok, label %do_write, label %spin_l

do_write:
  %fdp = getelementptr inbounds [64 x i32], ptr @g_dd_cfds, i64 0, i64 %part
  %fd = load i32, ptr %fdp, align 4
  call i64 @sys_write(i32 %fd, ptr %bptr, i64 %blen)
  %ccnts = load ptr, ptr @g_dd_ccnt, align 8
  %cp = getelementptr inbounds i64, ptr %ccnts, i64 %part
  %c0 = load i64, ptr %cp, align 8
  %c1 = add i64 %c0, %nrecs
  store i64 %c1, ptr %cp, align 8
  store atomic i32 0, ptr %lptr release, align 4
  %lb0 = load i64, ptr @g_dd_lbytes, align 8
  %lb1 = add i64 %lb0, %blen
  %lb_fl = icmp sge i64 %lb1, 262144
  br i1 %lb_fl, label %fl_cbytes, label %st_lbytes
fl_cbytes:
  %p_ctrl_fl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl_fl = load ptr, ptr %p_ctrl_fl, align 8
  %p_cb_fl = getelementptr inbounds %AotCtrl, ptr %ctrl_fl, i32 0, i32 27
  atomicrmw add ptr %p_cb_fl, i64 %lb1 monotonic, align 8
  store i64 0, ptr @g_dd_lbytes, align 8
  br label %done_cbytes
st_lbytes:
  store i64 %lb1, ptr @g_dd_lbytes, align 8
  br label %done_cbytes
done_cbytes:
  store i32 0, ptr %lp, align 4
  br label %ret_end

ret_end:
  ret void
}

define internal void @aot_dd_flush_all_wbufs(ptr %ctx) noinline {
entry:
  %p_wb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 18
  %wbuf = load ptr, ptr %p_wb, align 8
  %has = icmp ne ptr %wbuf, null
  br i1 %has, label %loop, label %ret_end
loop:
  %p = phi i64 [ 0, %entry ], [ %p1, %body ]
  %done = icmp sge i64 %p, 64
  br i1 %done, label %ret_end, label %body
body:
  call void @aot_dd_flush_part(ptr %ctx, i64 %p)
  %p1 = add i64 %p, 1
  br label %loop
ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_dd_emit_cand(ptr %ctx, i64 %fp, ptr %st):
; 100B+ external-memory disk dedup front-end:
;   1) Check lock-free RAM hot-cache (drops ~80% of duplicates in ~15ns!)
;   2) On miss: update hot-cache + buffer (fp64, state) into worker-local
;      1 KB partition buffer (0 locks, 0 syscalls until full!).
; -----------------------------------------------------------------------------
define internal void @aot_dd_emit_cand(ptr %ctx, i64 %fp, ptr %st) alwaysinline {
entry:
  ; 8-way set-associative RAM hot-cache in ONE single 64-byte cache line (base = (fp & hcm) & ~7):
  ; 0 extra RAM, 0 extra DRAM fetches, ~2x fewer conflict misses than 4-way!
  %p_hc = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 1
  %hc = load ptr, ptr %p_hc, align 8
  %p_hcm = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 2
  %hcm = load i64, ptr %p_hcm, align 8
  %hslot_r = and i64 %fp, %hcm
  %hslot0 = and i64 %hslot_r, -8
  %hslot1 = or i64 %hslot0, 1
  %hslot2 = or i64 %hslot0, 2
  %hslot3 = or i64 %hslot0, 3
  %hslot4 = or i64 %hslot0, 4
  %hslot5 = or i64 %hslot0, 5
  %hslot6 = or i64 %hslot0, 6
  %hslot7 = or i64 %hslot0, 7
  %hptr0 = getelementptr inbounds i64, ptr %hc, i64 %hslot0
  %hptr1 = getelementptr inbounds i64, ptr %hc, i64 %hslot1
  %hptr2 = getelementptr inbounds i64, ptr %hc, i64 %hslot2
  %hptr3 = getelementptr inbounds i64, ptr %hc, i64 %hslot3
  %hptr4 = getelementptr inbounds i64, ptr %hc, i64 %hslot4
  %hptr5 = getelementptr inbounds i64, ptr %hc, i64 %hslot5
  %hptr6 = getelementptr inbounds i64, ptr %hc, i64 %hslot6
  %hptr7 = getelementptr inbounds i64, ptr %hc, i64 %hslot7
  %hcur0 = load i64, ptr %hptr0, align 8
  %hcur1 = load i64, ptr %hptr1, align 8
  %hcur2 = load i64, ptr %hptr2, align 8
  %hcur3 = load i64, ptr %hptr3, align 8
  %hcur4 = load i64, ptr %hptr4, align 8
  %hcur5 = load i64, ptr %hptr5, align 8
  %hcur6 = load i64, ptr %hptr6, align 8
  %hcur7 = load i64, ptr %hptr7, align 8
  %hhit0 = icmp eq i64 %hcur0, %fp
  %hhit1 = icmp eq i64 %hcur1, %fp
  %hhit2 = icmp eq i64 %hcur2, %fp
  %hhit3 = icmp eq i64 %hcur3, %fp
  %hhit4 = icmp eq i64 %hcur4, %fp
  %hhit5 = icmp eq i64 %hcur5, %fp
  %hhit6 = icmp eq i64 %hcur6, %fp
  %hhit7 = icmp eq i64 %hcur7, %fp
  %hh01 = or i1 %hhit0, %hhit1
  %hh23 = or i1 %hhit2, %hhit3
  %hh45 = or i1 %hhit4, %hhit5
  %hh67 = or i1 %hhit6, %hhit7
  %hh03 = or i1 %hh01, %hh23
  %hh47 = or i1 %hh45, %hh67
  %hhit = or i1 %hh03, %hh47
  br i1 %hhit, label %ret_done, label %hc_miss

hc_miss:
  ; Fill first empty slot if available, else pseudo-random victim within the 8-way set
  %z0 = icmp eq i64 %hcur0, 0
  %z1 = icmp eq i64 %hcur1, 0
  %z2 = icmp eq i64 %hcur2, 0
  %z3 = icmp eq i64 %hcur3, 0
  %z4 = icmp eq i64 %hcur4, 0
  %z5 = icmp eq i64 %hcur5, 0
  %z6 = icmp eq i64 %hcur6, 0
  %z7 = icmp eq i64 %hcur7, 0
  %rbit = lshr i64 %fp, 48
  %rv = and i64 %rbit, 7
  %w_r1 = select i1 %z7, i64 7, i64 %rv
  %w_r2 = select i1 %z6, i64 6, i64 %w_r1
  %w_r3 = select i1 %z5, i64 5, i64 %w_r2
  %w_r4 = select i1 %z4, i64 4, i64 %w_r3
  %w_r5 = select i1 %z3, i64 3, i64 %w_r4
  %w_r6 = select i1 %z2, i64 2, i64 %w_r5
  %w_r7 = select i1 %z1, i64 1, i64 %w_r6
  %w_way = select i1 %z0, i64 0, i64 %w_r7
  %hslot_w = or i64 %hslot0, %w_way
  %hptr_w = getelementptr inbounds i64, ptr %hc, i64 %hslot_w
  store i64 %fp, ptr %hptr_w, align 8
  call void @aot_dd_emit_cand_miss(ptr %ctx, i64 %fp, ptr %st)
  ret void

ret_done:
  ret void
}

define internal void @aot_dd_emit_cand_miss(ptr %ctx, i64 %fp, ptr %st) noinline {
entry:
  %p_sb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %sb = load i64, ptr %p_sb, align 8
  %rec_sz = add i64 %sb, 8
  %p_raw = lshr i64 %fp, 58
  %part = and i64 %p_raw, 63

  %p_wb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 18
  %wbuf = load ptr, ptr %p_wb, align 8
  %p_wl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 19
  %wlen_arr = load ptr, ptr %p_wl, align 8
  ; If rec_sz > 4096 (very large state_bytes), write directly under partition lock
  %oversize = icmp sgt i64 %rec_sz, 4096
  br i1 %oversize, label %direct_rec, label %buf_rec

direct_rec:
  call void @aot_dd_flush_part(ptr %ctx, i64 %part)
  %fp_tmp = alloca i64, align 8
  store i64 %fp, ptr %fp_tmp, align 8
  %dlks = load ptr, ptr @g_dd_locks, align 8
  %dlptr = getelementptr inbounds i32, ptr %dlks, i64 %part
  br label %d_spin
d_spin:
  %dcas = cmpxchg ptr %dlptr, i32 0, i32 1 acquire monotonic, align 4
  %dlok = extractvalue { i32, i1 } %dcas, 1
  br i1 %dlok, label %d_write, label %d_spin
d_write:
  %dfdp = getelementptr inbounds [64 x i32], ptr @g_dd_cfds, i64 0, i64 %part
  %dfd = load i32, ptr %dfdp, align 4
  call void @aot_write_all(i32 %dfd, ptr %fp_tmp, i64 8)
  call void @aot_write_all(i32 %dfd, ptr %st, i64 %sb)
  %dcc = load ptr, ptr @g_dd_ccnt, align 8
  %dcp = getelementptr inbounds i64, ptr %dcc, i64 %part
  %dc0 = load i64, ptr %dcp, align 8
  %dc1 = add i64 %dc0, 1
  store i64 %dc1, ptr %dcp, align 8
  store atomic i32 0, ptr %dlptr release, align 4
  %p_ctrl_dr = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl_dr = load ptr, ptr %p_ctrl_dr, align 8
  %p_cb_dr = getelementptr inbounds %AotCtrl, ptr %ctrl_dr, i32 0, i32 27
  atomicrmw add ptr %p_cb_dr, i64 %rec_sz monotonic, align 8
  br label %ret_done

buf_rec:
  %lp = getelementptr inbounds i32, ptr %wlen_arr, i64 %part
  %cur32 = load i32, ptr %lp, align 4
  %cur64 = sext i32 %cur32 to i64
  %next64 = add i64 %cur64, %rec_sz
  %need_fl = icmp sgt i64 %next64, 4096
  br i1 %need_fl, label %fl_first, label %append_rec

fl_first:
  call void @aot_dd_flush_part(ptr %ctx, i64 %part)
  br label %append_rec

append_rec:
  %off_in = phi i64 [ %cur64, %buf_rec ], [ 0, %fl_first ]
  %pbase = shl i64 %part, 12
  %tot_off = add i64 %pbase, %off_in
  %dst = getelementptr inbounds i8, ptr %wbuf, i64 %tot_off
  store i64 %fp, ptr %dst, align 1
  %dst_st = getelementptr inbounds i8, ptr %dst, i64 8
  call void @llvm.memcpy.p0.p0.i64(ptr %dst_st, ptr %st, i64 %sb, i1 false)
  %new64 = add i64 %off_in, %rec_sz
  %new32 = trunc i64 %new64 to i32
  store i32 %new32, ptr %lp, align 4
  br label %ret_done

ret_done:
  ret void
}

; -----------------------------------------------------------------------------
; Column-Plane Bit-Packed Frontier Block Codec (8x-15x smaller disk frontiers!)
; Transposes each block of %cnt states by byte column j in 0..sb-1 and selects
; the tightest lossless bit-width per column:
;   Mode 0 (range == 0): constant byte (2 bytes total for entire block!)
;   Mode 1 (range == 1): 1-bit packed  (0.125 B/state)
;   Mode 2 (range <= 3): 2-bit packed  (0.25  B/state)
;   Mode 3 (range <= 15): 4-bit packed (0.50  B/state)
;   Mode 4 (range > 15): 8-bit raw     (1.00  B/state)
; -----------------------------------------------------------------------------
define internal i64 @aot_rle_encode_states(ptr %src, i64 %cnt, i64 %sb, ptr %dst) noinline {
entry:
  %zero_in = icmp sle i64 %cnt, 0
  %zero_sb = icmp sle i64 %sb, 0
  %bad_in = or i1 %zero_in, %zero_sb
  br i1 %bad_in, label %ret_zero, label %chk_one
ret_zero:
  ret i64 0
chk_one:
  %only1 = icmp eq i64 %cnt, 1
  br i1 %only1, label %ret_one, label %col_loop
ret_one:
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 %sb, i1 false)
  ret i64 %sb

col_loop:
  %col = phi i64 [ 0, %chk_one ], [ %col_next, %col_done ]
  %o = phi i64 [ 0, %chk_one ], [ %o_next, %col_done ]
  %c_end = icmp sge i64 %col, %sb
  br i1 %c_end, label %ret_o, label %scan_init

scan_init:
  %p0 = getelementptr inbounds i8, ptr %src, i64 %col
  %b0 = load i8, ptr %p0, align 1
  %v0 = zext i8 %b0 to i32
  br label %scan_loop

scan_loop:
  %si = phi i64 [ 1, %scan_init ], [ %si1, %scan_body ]
  %soff = phi i64 [ %sb, %scan_init ], [ %soff1, %scan_body ]
  %mn = phi i32 [ %v0, %scan_init ], [ %mn1, %scan_body ]
  %mx = phi i32 [ %v0, %scan_init ], [ %mx1, %scan_body ]
  %sdone = icmp sge i64 %si, %cnt
  br i1 %sdone, label %pick_mode, label %scan_body

scan_body:
  %sidx = add i64 %soff, %col
  %sp = getelementptr inbounds i8, ptr %src, i64 %sidx
  %sbv = load i8, ptr %sp, align 1
  %sv = zext i8 %sbv to i32
  %lt_mn = icmp slt i32 %sv, %mn
  %mn1 = select i1 %lt_mn, i32 %sv, i32 %mn
  %gt_mx = icmp sgt i32 %sv, %mx
  %mx1 = select i1 %gt_mx, i32 %sv, i32 %mx
  %si1 = add i64 %si, 1
  %soff1 = add i64 %soff, %sb
  br label %scan_loop

pick_mode:
  %rng = sub i32 %mx, %mn
  %mn8 = trunc i32 %mn to i8
  %is_m0 = icmp eq i32 %rng, 0
  br i1 %is_m0, label %emit_m0, label %chk_m1

emit_m0:
  %dp0_0 = getelementptr inbounds i8, ptr %dst, i64 %o
  store i8 0, ptr %dp0_0, align 1
  %o0_1 = add i64 %o, 1
  %dp0_1 = getelementptr inbounds i8, ptr %dst, i64 %o0_1
  store i8 %mn8, ptr %dp0_1, align 1
  %o0_end = add i64 %o, 2
  br label %col_done

chk_m1:
  %is_m1 = icmp eq i32 %rng, 1
  br i1 %is_m1, label %emit_m1, label %chk_m2

emit_m1:
  %dp1_0 = getelementptr inbounds i8, ptr %dst, i64 %o
  store i8 1, ptr %dp1_0, align 1
  %o1_1 = add i64 %o, 1
  %dp1_1 = getelementptr inbounds i8, ptr %dst, i64 %o1_1
  store i8 %mn8, ptr %dp1_1, align 1
  %o1_start = add i64 %o, 2
  br label %m1_outer

m1_outer:
  %m1_i = phi i64 [ 0, %emit_m1 ], [ %m1_i_n, %m1_store ]
  %m1_o = phi i64 [ %o1_start, %emit_m1 ], [ %m1_o_n, %m1_store ]
  %m1_done = icmp sge i64 %m1_i, %cnt
  br i1 %m1_done, label %col_done, label %m1_inner

m1_inner:
  %m1_k = phi i64 [ 0, %m1_outer ], [ %m1_k1, %m1_step ]
  %m1_acc = phi i32 [ 0, %m1_outer ], [ %m1_acc1, %m1_step ]
  %m1_k_end = icmp sge i64 %m1_k, 8
  %m1_idx = add i64 %m1_i, %m1_k
  %m1_oob = icmp sge i64 %m1_idx, %cnt
  %m1_stop = or i1 %m1_k_end, %m1_oob
  br i1 %m1_stop, label %m1_store, label %m1_step

m1_step:
  %m1_off = mul i64 %m1_idx, %sb
  %m1_pos = add i64 %m1_off, %col
  %m1_p = getelementptr inbounds i8, ptr %src, i64 %m1_pos
  %m1_b = load i8, ptr %m1_p, align 1
  %m1_v = zext i8 %m1_b to i32
  %m1_d = sub i32 %m1_v, %mn
  %m1_sh = trunc i64 %m1_k to i32
  %m1_bit = shl i32 %m1_d, %m1_sh
  %m1_acc1 = or i32 %m1_acc, %m1_bit
  %m1_k1 = add i64 %m1_k, 1
  br label %m1_inner

m1_store:
  %m1_a8 = trunc i32 %m1_acc to i8
  %m1_dp = getelementptr inbounds i8, ptr %dst, i64 %m1_o
  store i8 %m1_a8, ptr %m1_dp, align 1
  %m1_i_n = add i64 %m1_i, 8
  %m1_o_n = add i64 %m1_o, 1
  br label %m1_outer

chk_m2:
  %is_m2 = icmp sle i32 %rng, 3
  br i1 %is_m2, label %emit_m2, label %chk_m3

emit_m2:
  %dp2_0 = getelementptr inbounds i8, ptr %dst, i64 %o
  store i8 2, ptr %dp2_0, align 1
  %o2_1 = add i64 %o, 1
  %dp2_1 = getelementptr inbounds i8, ptr %dst, i64 %o2_1
  store i8 %mn8, ptr %dp2_1, align 1
  %o2_start = add i64 %o, 2
  br label %m2_outer

m2_outer:
  %m2_i = phi i64 [ 0, %emit_m2 ], [ %m2_i_n, %m2_store ]
  %m2_o = phi i64 [ %o2_start, %emit_m2 ], [ %m2_o_n, %m2_store ]
  %m2_done = icmp sge i64 %m2_i, %cnt
  br i1 %m2_done, label %col_done, label %m2_inner

m2_inner:
  %m2_k = phi i64 [ 0, %m2_outer ], [ %m2_k1, %m2_step ]
  %m2_acc = phi i32 [ 0, %m2_outer ], [ %m2_acc1, %m2_step ]
  %m2_k_end = icmp sge i64 %m2_k, 4
  %m2_idx = add i64 %m2_i, %m2_k
  %m2_oob = icmp sge i64 %m2_idx, %cnt
  %m2_stop = or i1 %m2_k_end, %m2_oob
  br i1 %m2_stop, label %m2_store, label %m2_step

m2_step:
  %m2_off = mul i64 %m2_idx, %sb
  %m2_pos = add i64 %m2_off, %col
  %m2_p = getelementptr inbounds i8, ptr %src, i64 %m2_pos
  %m2_b = load i8, ptr %m2_p, align 1
  %m2_v = zext i8 %m2_b to i32
  %m2_d = sub i32 %m2_v, %mn
  %m2_k32 = trunc i64 %m2_k to i32
  %m2_sh = shl i32 %m2_k32, 1
  %m2_bits = shl i32 %m2_d, %m2_sh
  %m2_acc1 = or i32 %m2_acc, %m2_bits
  %m2_k1 = add i64 %m2_k, 1
  br label %m2_inner

m2_store:
  %m2_a8 = trunc i32 %m2_acc to i8
  %m2_dp = getelementptr inbounds i8, ptr %dst, i64 %m2_o
  store i8 %m2_a8, ptr %m2_dp, align 1
  %m2_i_n = add i64 %m2_i, 4
  %m2_o_n = add i64 %m2_o, 1
  br label %m2_outer

chk_m3:
  %is_m3 = icmp sle i32 %rng, 15
  br i1 %is_m3, label %emit_m3, label %emit_m4

emit_m3:
  %dp3_0 = getelementptr inbounds i8, ptr %dst, i64 %o
  store i8 3, ptr %dp3_0, align 1
  %o3_1 = add i64 %o, 1
  %dp3_1 = getelementptr inbounds i8, ptr %dst, i64 %o3_1
  store i8 %mn8, ptr %dp3_1, align 1
  %o3_start = add i64 %o, 2
  br label %m3_loop

m3_loop:
  %m3_i = phi i64 [ 0, %emit_m3 ], [ %m3_i_n, %m3_store ]
  %m3_o = phi i64 [ %o3_start, %emit_m3 ], [ %m3_o_n, %m3_store ]
  %m3_done = icmp sge i64 %m3_i, %cnt
  br i1 %m3_done, label %col_done, label %m3_body

m3_body:
  %m3_off0 = mul i64 %m3_i, %sb
  %m3_pos0 = add i64 %m3_off0, %col
  %m3_p0 = getelementptr inbounds i8, ptr %src, i64 %m3_pos0
  %m3_b0 = load i8, ptr %m3_p0, align 1
  %m3_v0 = zext i8 %m3_b0 to i32
  %m3_d0 = sub i32 %m3_v0, %mn
  %m3_i1 = add i64 %m3_i, 1
  %m3_has1 = icmp slt i64 %m3_i1, %cnt
  br i1 %m3_has1, label %m3_load1, label %m3_store

m3_load1:
  %m3_off1 = add i64 %m3_off0, %sb
  %m3_pos1 = add i64 %m3_off1, %col
  %m3_p1 = getelementptr inbounds i8, ptr %src, i64 %m3_pos1
  %m3_b1 = load i8, ptr %m3_p1, align 1
  %m3_v1 = zext i8 %m3_b1 to i32
  %m3_d1 = sub i32 %m3_v1, %mn
  %m3_hi = shl i32 %m3_d1, 4
  %m3_comb = or i32 %m3_d0, %m3_hi
  br label %m3_store

m3_store:
  %m3_pack = phi i32 [ %m3_d0, %m3_body ], [ %m3_comb, %m3_load1 ]
  %m3_a8 = trunc i32 %m3_pack to i8
  %m3_dp = getelementptr inbounds i8, ptr %dst, i64 %m3_o
  store i8 %m3_a8, ptr %m3_dp, align 1
  %m3_i_n = add i64 %m3_i, 2
  %m3_o_n = add i64 %m3_o, 1
  br label %m3_loop

emit_m4:
  %dp4_0 = getelementptr inbounds i8, ptr %dst, i64 %o
  store i8 4, ptr %dp4_0, align 1
  %o4_start = add i64 %o, 1
  br label %m4_loop

m4_loop:
  %m4_i = phi i64 [ 0, %emit_m4 ], [ %m4_i_n, %m4_body ]
  %m4_off = phi i64 [ 0, %emit_m4 ], [ %m4_off_n, %m4_body ]
  %m4_o = phi i64 [ %o4_start, %emit_m4 ], [ %m4_o_n, %m4_body ]
  %m4_done = icmp sge i64 %m4_i, %cnt
  br i1 %m4_done, label %col_done, label %m4_body

m4_body:
  %m4_pos = add i64 %m4_off, %col
  %m4_p = getelementptr inbounds i8, ptr %src, i64 %m4_pos
  %m4_b = load i8, ptr %m4_p, align 1
  %m4_dp = getelementptr inbounds i8, ptr %dst, i64 %m4_o
  store i8 %m4_b, ptr %m4_dp, align 1
  %m4_i_n = add i64 %m4_i, 1
  %m4_off_n = add i64 %m4_off, %sb
  %m4_o_n = add i64 %m4_o, 1
  br label %m4_loop

col_done:
  %o_next = phi i64 [ %o0_end, %emit_m0 ], [ %m1_o, %m1_outer ], [ %m2_o, %m2_outer ], [ %m3_o, %m3_loop ], [ %m4_o, %m4_loop ]
  %col_next = add i64 %col, 1
  br label %col_loop

ret_o:
  ret i64 %o
}

define internal void @aot_rle_decode_states(ptr %src, i64 %clen, i64 %cnt, i64 %sb, ptr %dst) noinline {
entry:
  %zero_in = icmp sle i64 %cnt, 0
  %zero_sb = icmp sle i64 %sb, 0
  %bad_in = or i1 %zero_in, %zero_sb
  br i1 %bad_in, label %ret_end, label %chk_one
chk_one:
  %only1 = icmp eq i64 %cnt, 1
  br i1 %only1, label %dec_one, label %col_loop
dec_one:
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 %sb, i1 false)
  ret void

col_loop:
  %col = phi i64 [ 0, %chk_one ], [ %col_next, %col_done ]
  %si = phi i64 [ 0, %chk_one ], [ %si_next, %col_done ]
  %c_end = icmp sge i64 %col, %sb
  %s_end = icmp sge i64 %si, %clen
  %stop = or i1 %c_end, %s_end
  br i1 %stop, label %ret_end, label %read_mode

read_mode:
  %mp = getelementptr inbounds i8, ptr %src, i64 %si
  %mode = load i8, ptr %mp, align 1
  %si1 = add i64 %si, 1
  switch i8 %mode, label %dec_m4 [
    i8 0, label %dec_m0
    i8 1, label %dec_m1
    i8 2, label %dec_m2
    i8 3, label %dec_m3
  ]

dec_m0:
  %p0_mn = getelementptr inbounds i8, ptr %src, i64 %si1
  %m0_val = load i8, ptr %p0_mn, align 1
  %si_m0 = add i64 %si1, 1
  %sb2 = shl i64 %sb, 1
  %sb3 = add i64 %sb2, %sb
  %sb4 = shl i64 %sb, 2
  br label %m0_unroll4

m0_unroll4:
  %u0_i = phi i64 [ 0, %dec_m0 ], [ %u0_i4, %m0_u4_body ]
  %u0_off = phi i64 [ 0, %dec_m0 ], [ %u0_off4, %m0_u4_body ]
  %u0_end = add i64 %u0_i, 4
  %u0_ok = icmp sle i64 %u0_end, %cnt
  br i1 %u0_ok, label %m0_u4_body, label %m0_loop

m0_u4_body:
  %u0_p0 = add i64 %u0_off, %col
  %u0_p1 = add i64 %u0_p0, %sb
  %u0_p2 = add i64 %u0_p0, %sb2
  %u0_p3 = add i64 %u0_p0, %sb3
  %u0_g0 = getelementptr inbounds i8, ptr %dst, i64 %u0_p0
  %u0_g1 = getelementptr inbounds i8, ptr %dst, i64 %u0_p1
  %u0_g2 = getelementptr inbounds i8, ptr %dst, i64 %u0_p2
  %u0_g3 = getelementptr inbounds i8, ptr %dst, i64 %u0_p3
  store i8 %m0_val, ptr %u0_g0, align 1
  store i8 %m0_val, ptr %u0_g1, align 1
  store i8 %m0_val, ptr %u0_g2, align 1
  store i8 %m0_val, ptr %u0_g3, align 1
  %u0_i4 = add i64 %u0_i, 4
  %u0_off4 = add i64 %u0_off, %sb4
  br label %m0_unroll4

m0_loop:
  %d0_i = phi i64 [ %u0_i, %m0_unroll4 ], [ %d0_i1, %m0_body ]
  %d0_off = phi i64 [ %u0_off, %m0_unroll4 ], [ %d0_off1, %m0_body ]
  %d0_done = icmp sge i64 %d0_i, %cnt
  br i1 %d0_done, label %col_done, label %m0_body

m0_body:
  %d0_pos = add i64 %d0_off, %col
  %d0_p = getelementptr inbounds i8, ptr %dst, i64 %d0_pos
  store i8 %m0_val, ptr %d0_p, align 1
  %d0_i1 = add i64 %d0_i, 1
  %d0_off1 = add i64 %d0_off, %sb
  br label %m0_loop

dec_m1:
  %p1_mn = getelementptr inbounds i8, ptr %src, i64 %si1
  %m1_mn8 = load i8, ptr %p1_mn, align 1
  %m1_mn = zext i8 %m1_mn8 to i32
  %si_m1_0 = add i64 %si1, 1
  br label %m1_outer

m1_outer:
  %d1_i = phi i64 [ 0, %dec_m1 ], [ %d1_i_n, %m1_next ]
  %d1_si = phi i64 [ %si_m1_0, %dec_m1 ], [ %d1_si_n, %m1_next ]
  %d1_done = icmp sge i64 %d1_i, %cnt
  br i1 %d1_done, label %col_done, label %m1_load

m1_load:
  %d1_sp = getelementptr inbounds i8, ptr %src, i64 %d1_si
  %d1_b8 = load i8, ptr %d1_sp, align 1
  %d1_b32 = zext i8 %d1_b8 to i32
  br label %m1_inner

m1_inner:
  %d1_k = phi i64 [ 0, %m1_load ], [ %d1_k1, %m1_step ]
  %d1_kend = icmp sge i64 %d1_k, 8
  %d1_idx = add i64 %d1_i, %d1_k
  %d1_oob = icmp sge i64 %d1_idx, %cnt
  %d1_stop = or i1 %d1_kend, %d1_oob
  br i1 %d1_stop, label %m1_next, label %m1_step

m1_step:
  %d1_sh = trunc i64 %d1_k to i32
  %d1_shr = lshr i32 %d1_b32, %d1_sh
  %d1_bit = and i32 %d1_shr, 1
  %d1_val = add i32 %m1_mn, %d1_bit
  %d1_v8 = trunc i32 %d1_val to i8
  %d1_off = mul i64 %d1_idx, %sb
  %d1_pos = add i64 %d1_off, %col
  %d1_dp = getelementptr inbounds i8, ptr %dst, i64 %d1_pos
  store i8 %d1_v8, ptr %d1_dp, align 1
  %d1_k1 = add i64 %d1_k, 1
  br label %m1_inner

m1_next:
  %d1_i_n = add i64 %d1_i, 8
  %d1_si_n = add i64 %d1_si, 1
  br label %m1_outer

dec_m2:
  %p2_mn = getelementptr inbounds i8, ptr %src, i64 %si1
  %m2_mn8 = load i8, ptr %p2_mn, align 1
  %m2_mn = zext i8 %m2_mn8 to i32
  %si_m2_0 = add i64 %si1, 1
  br label %m2_outer

m2_outer:
  %d2_i = phi i64 [ 0, %dec_m2 ], [ %d2_i_n, %m2_next ]
  %d2_si = phi i64 [ %si_m2_0, %dec_m2 ], [ %d2_si_n, %m2_next ]
  %d2_done = icmp sge i64 %d2_i, %cnt
  br i1 %d2_done, label %col_done, label %m2_load

m2_load:
  %d2_sp = getelementptr inbounds i8, ptr %src, i64 %d2_si
  %d2_b8 = load i8, ptr %d2_sp, align 1
  %d2_b32 = zext i8 %d2_b8 to i32
  br label %m2_inner

m2_inner:
  %d2_k = phi i64 [ 0, %m2_load ], [ %d2_k1, %m2_step ]
  %d2_kend = icmp sge i64 %d2_k, 4
  %d2_idx = add i64 %d2_i, %d2_k
  %d2_oob = icmp sge i64 %d2_idx, %cnt
  %d2_stop = or i1 %d2_kend, %d2_oob
  br i1 %d2_stop, label %m2_next, label %m2_step

m2_step:
  %d2_k32 = trunc i64 %d2_k to i32
  %d2_sh = shl i32 %d2_k32, 1
  %d2_shr = lshr i32 %d2_b32, %d2_sh
  %d2_bits = and i32 %d2_shr, 3
  %d2_val = add i32 %m2_mn, %d2_bits
  %d2_v8 = trunc i32 %d2_val to i8
  %d2_off = mul i64 %d2_idx, %sb
  %d2_pos = add i64 %d2_off, %col
  %d2_dp = getelementptr inbounds i8, ptr %dst, i64 %d2_pos
  store i8 %d2_v8, ptr %d2_dp, align 1
  %d2_k1 = add i64 %d2_k, 1
  br label %m2_inner

m2_next:
  %d2_i_n = add i64 %d2_i, 4
  %d2_si_n = add i64 %d2_si, 1
  br label %m2_outer

dec_m3:
  %p3_mn = getelementptr inbounds i8, ptr %src, i64 %si1
  %m3_mn8 = load i8, ptr %p3_mn, align 1
  %m3_mn = zext i8 %m3_mn8 to i32
  %si_m3_0 = add i64 %si1, 1
  br label %m3_loop

m3_loop:
  %d3_i = phi i64 [ 0, %dec_m3 ], [ %d3_i_n, %m3_next ]
  %d3_si = phi i64 [ %si_m3_0, %dec_m3 ], [ %d3_si_n, %m3_next ]
  %d3_done = icmp sge i64 %d3_i, %cnt
  br i1 %d3_done, label %col_done, label %m3_body

m3_body:
  %d3_sp = getelementptr inbounds i8, ptr %src, i64 %d3_si
  %d3_b8 = load i8, ptr %d3_sp, align 1
  %d3_b32 = zext i8 %d3_b8 to i32
  %d3_lo = and i32 %d3_b32, 15
  %d3_v0 = add i32 %m3_mn, %d3_lo
  %d3_v08 = trunc i32 %d3_v0 to i8
  %d3_off0 = mul i64 %d3_i, %sb
  %d3_pos0 = add i64 %d3_off0, %col
  %d3_dp0 = getelementptr inbounds i8, ptr %dst, i64 %d3_pos0
  store i8 %d3_v08, ptr %d3_dp0, align 1
  %d3_i1 = add i64 %d3_i, 1
  %d3_has1 = icmp slt i64 %d3_i1, %cnt
  br i1 %d3_has1, label %m3_hi, label %m3_next

m3_hi:
  %d3_hi_n = lshr i32 %d3_b32, 4
  %d3_v1 = add i32 %m3_mn, %d3_hi_n
  %d3_v18 = trunc i32 %d3_v1 to i8
  %d3_off1 = add i64 %d3_off0, %sb
  %d3_pos1 = add i64 %d3_off1, %col
  %d3_dp1 = getelementptr inbounds i8, ptr %dst, i64 %d3_pos1
  store i8 %d3_v18, ptr %d3_dp1, align 1
  br label %m3_next

m3_next:
  %d3_i_n = add i64 %d3_i, 2
  %d3_si_n = add i64 %d3_si, 1
  br label %m3_loop

dec_m4:
  br label %m4_loop

m4_loop:
  %d4_i = phi i64 [ 0, %dec_m4 ], [ %d4_i1, %m4_body ]
  %d4_off = phi i64 [ 0, %dec_m4 ], [ %d4_off1, %m4_body ]
  %d4_si = phi i64 [ %si1, %dec_m4 ], [ %d4_si1, %m4_body ]
  %d4_done = icmp sge i64 %d4_i, %cnt
  br i1 %d4_done, label %col_done, label %m4_body

m4_body:
  %d4_sp = getelementptr inbounds i8, ptr %src, i64 %d4_si
  %d4_b = load i8, ptr %d4_sp, align 1
  %d4_pos = add i64 %d4_off, %col
  %d4_dp = getelementptr inbounds i8, ptr %dst, i64 %d4_pos
  store i8 %d4_b, ptr %d4_dp, align 1
  %d4_i1 = add i64 %d4_i, 1
  %d4_off1 = add i64 %d4_off, %sb
  %d4_si1 = add i64 %d4_si, 1
  br label %m4_loop

col_done:
  %si_next = phi i64 [ %si_m0, %m0_loop ], [ %d1_si, %m1_outer ], [ %d2_si, %m2_outer ], [ %d3_si, %m3_loop ], [ %d4_si, %m4_loop ]
  %col_next = add i64 %col, 1
  br label %col_loop

ret_end:
  ret void
}

; Compress and append %cnt states (<=256) to next_front + next_idx when fr_comp=1
define internal void @aot_fr_push_comp_block(ptr %ctrl, ptr %nf, ptr %src, i64 %cnt, i64 %sb) noinline {
entry:
  %raw_b = mul i64 %cnt, %sb
  %max_b = shl i64 %raw_b, 1
  %sbuf = alloca [65536 x i8], align 8
  %big_cb = icmp ugt i64 %max_b, 65536
  br i1 %big_cb, label %alloc_cb, label %use_sbuf

alloc_cb:
  %hbuf = call ptr @sys_mmap_shared(i64 %max_b)
  %h_null = icmp eq ptr %hbuf, null
  br i1 %h_null, label %set_ovf_no_unmap, label %use_hbuf

use_sbuf:
  br label %do_enc
use_hbuf:
  br label %do_enc

do_enc:
  %cbuf = phi ptr [ %sbuf, %use_sbuf ], [ %hbuf, %use_hbuf ]
  %is_heap = phi i1 [ false, %use_sbuf ], [ true, %use_hbuf ]
  %clen = call i64 @aot_rle_encode_states(ptr %src, i64 %cnt, i64 %sb, ptr %cbuf)

  ; Strictly monotonic (boff, bid) reservation so live prefix hole-punching is 100% race-free!
  %p_flock = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 29
  br label %fl_acq
fl_acq:
  %fl_cmpx = cmpxchg weak ptr %p_flock, i32 0, i32 1 acquire monotonic, align 4
  %fl_ok = extractvalue { i32, i1 } %fl_cmpx, 1
  br i1 %fl_ok, label %fl_held, label %fl_spin
fl_spin:
  call void @sys_sched_yield()
  br label %fl_acq
fl_held:
  %p_nb = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 26
  %boff = load i64, ptr %p_nb, align 8
  %bend = add i64 %boff, %clen
  store i64 %bend, ptr %p_nb, align 8
  %p_nblk = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 25
  %bid = load i64, ptr %p_nblk, align 8
  %bid1 = add i64 %bid, 1
  store i64 %bid1, ptr %p_nblk, align 8
  store atomic i32 0, ptr %p_flock release, align 4
  %ovf1 = icmp ugt i64 %bend, 274877906944
  %ovf2 = icmp sge i64 %bid, 16777216
  %ovf = or i1 %ovf1, %ovf2
  br i1 %ovf, label %set_ovf, label %do_store

set_ovf_no_unmap:
  %p_ec0 = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  cmpxchg ptr %p_ec0, i32 0, i32 152 acq_rel monotonic, align 4
  ret void

set_ovf:
  %p_ec = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  cmpxchg ptr %p_ec, i32 0, i32 152 acq_rel monotonic, align 4
  br label %cleanup

do_store:
  %dst = getelementptr inbounds i8, ptr %nf, i64 %boff
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %cbuf, i64 %clen, i1 false)
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  %afr = load i32, ptr %p_afr, align 4
  %is_a = icmp eq i32 %afr, 0
  %ia = load ptr, ptr @g_fr_idx_a, align 8
  %ib = load ptr, ptr @g_fr_idx_b, align 8
  %nidx = select i1 %is_a, ptr %ib, ptr %ia
  %bp0 = getelementptr inbounds %FrBlk, ptr %nidx, i64 %bid, i32 0
  %bp1 = getelementptr inbounds %FrBlk, ptr %nidx, i64 %bid, i32 1
  %bp2 = getelementptr inbounds %FrBlk, ptr %nidx, i64 %bid, i32 2
  %cl32 = trunc i64 %clen to i32
  %cn32 = trunc i64 %cnt to i32
  store i64 %boff, ptr %bp0, align 8
  store i32 %cl32, ptr %bp1, align 4
  store i32 %cn32, ptr %bp2, align 4
  br label %cleanup

cleanup:
  br i1 %is_heap, label %do_unmap, label %ret_done
do_unmap:
  call i32 @sys_munmap(ptr %cbuf, i64 %max_b)
  br label %ret_done
ret_done:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_bfs_flush_front(ptr %ctx): flush worker-local frontier batch to shared next_front
; -----------------------------------------------------------------------------
define internal void @aot_bfs_flush_front(ptr %ctx) noinline {
entry:
  %p_cnt = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 5
  %cnt = load i64, ptr %p_cnt, align 8
  %empty = icmp sle i64 %cnt, 0
  br i1 %empty, label %done, label %do_flush

do_flush:
  %p_ctrl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl = load ptr, ptr %p_ctrl, align 8
  %p_nlen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 5
  %base_idx = atomicrmw add ptr %p_nlen, i64 %cnt monotonic, align 8

  %p_sb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %sb = load i64, ptr %p_sb, align 8
  %p_nf = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 3
  %nf = load ptr, ptr %p_nf, align 8
  %p_lbuf = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 4
  %lbuf = load ptr, ptr %p_lbuf, align 8
  %p_fc = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  %fc = load i32, ptr %p_fc, align 4
  %is_comp = icmp ne i32 %fc, 0
  br i1 %is_comp, label %flush_comp, label %flush_raw

flush_comp:
  call void @aot_fr_push_comp_block(ptr %ctrl, ptr %nf, ptr %lbuf, i64 %cnt, i64 %sb)
  store i64 0, ptr %p_cnt, align 8
  br label %done

flush_raw:
  %dst_off = mul i64 %base_idx, %sb
  %nbytes = mul i64 %cnt, %sb
  %end_off = add i64 %dst_off, %nbytes
  ; Guard against 256 GiB frontier overflow
  %fr_ovf = icmp ugt i64 %end_off, 274877906944
  br i1 %fr_ovf, label %flush_ovf, label %flush_copy

flush_ovf:
  %p_ec_f = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  cmpxchg ptr %p_ec_f, i32 0, i32 152 acq_rel monotonic, align 4
  store i64 0, ptr %p_cnt, align 8
  br label %done

flush_copy:
  %dst = getelementptr inbounds i8, ptr %nf, i64 %dst_off
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %lbuf, i64 %nbytes, i1 false)
  store i64 0, ptr %p_cnt, align 8
  br label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_bfs_drain_cands(ptr %ctx):
; 2-Pass Software-Prefetched Batched Probing (Item #5 MLP) over up to 32 L1
; candidates across all 5 modes (64b/32b/16b/24b-bucket/100B+ disk-dedup) +
; sharded table routing (Item #6) + incremental invariant checks (Item #7b).
; -----------------------------------------------------------------------------
define internal void @aot_bfs_drain_cands(ptr %ctx) noinline {
entry:
  %p_cc = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 14
  %cc = load i64, ptr %p_cc, align 8
  %empty = icmp sle i64 %cc, 0
  br i1 %empty, label %ret_done, label %prep

prep:
  %p_fps = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 11
  %cfps = load ptr, ptr %p_fps, align 8
  %p_dms = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 12
  %cdms = load ptr, ptr %p_dms, align 8
  %p_sts = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 13
  %csts = load ptr, ptr %p_sts, align 8
  %p_tbl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 1
  %base_tbl = load ptr, ptr %p_tbl, align 8
  %p_mask = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 2
  %mask = load i64, ptr %p_mask, align 8
  %p_sb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %sb = load i64, ptr %p_sb, align 8
  %p_fm = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 10
  %fm = load i32, ptr %p_fm, align 4
  %is_dd_fast = icmp eq i32 %fm, 4
  br i1 %is_dd_fast, label %dd_pf_loop, label %prep_other

dd_pf_loop:
  ; Dedicated tight 2-pass prefetch + 8-way hot-cache loop for Mode 4 (zero switch/shard/dmask overhead!)
  %dpi = phi i64 [ 0, %prep ], [ %dpi1, %dd_pf_body ]
  %dpd = icmp sge i64 %dpi, %cc
  br i1 %dpd, label %dd_cand_loop, label %dd_pf_body
dd_pf_body:
  %dpfp_p = getelementptr inbounds i64, ptr %cfps, i64 %dpi
  %dpfp = load i64, ptr %dpfp_p, align 8
  %dpslot = and i64 %dpfp, %mask
  %dpa = getelementptr inbounds i64, ptr %base_tbl, i64 %dpslot
  call void @llvm.prefetch.p0(ptr %dpa, i32 0, i32 1, i32 1)
  %dpi1 = add i64 %dpi, 1
  br label %dd_pf_loop

dd_cand_loop:
  %dci = phi i64 [ 0, %dd_pf_loop ], [ %dci1, %dd_cand_body ]
  %dcd = icmp sge i64 %dci, %cc
  br i1 %dcd, label %drain_done, label %dd_cand_body
dd_cand_body:
  %dcfp_p = getelementptr inbounds i64, ptr %cfps, i64 %dci
  %dfp = load i64, ptr %dcfp_p, align 8
  %dcst_off = mul i64 %dci, %sb
  %dnxt_st = getelementptr inbounds i8, ptr %csts, i64 %dcst_off
  call void @aot_dd_emit_cand(ptr %ctx, i64 %dfp, ptr %dnxt_st)
  %dci1 = add i64 %dci, 1
  br label %dd_cand_loop

prep_other:
  %p_sm = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 16
  %sm32 = load i32, ptr %p_sm, align 4
  %sm64 = zext i32 %sm32 to i64
  %has_sh = icmp ne i32 %sm32, 0

  ; Pass 1: Issue @llvm.prefetch.p0 for every candidate's target cache line!
  br label %pf_loop

pf_loop:
  %pi = phi i64 [ 0, %prep_other ], [ %pi1, %pf_next ]
  %pd = icmp sge i64 %pi, %cc
  br i1 %pd, label %probe_init, label %pf_body

pf_body:
  %pfp_p = getelementptr inbounds i64, ptr %cfps, i64 %pi
  %pfp = load i64, ptr %pfp_p, align 8
  %pslot = and i64 %pfp, %mask
  br i1 %has_sh, label %pf_sh, label %pf_nosh
pf_sh:
  %psh_r = lshr i64 %pfp, 58
  %psh_i = and i64 %psh_r, %sm64
  %psh_p = getelementptr inbounds [64 x ptr], ptr @g_fp_shards, i64 0, i64 %psh_i
  %ptbl_s = load ptr, ptr %psh_p, align 8
  br label %pf_addr
pf_nosh:
  br label %pf_addr
pf_addr:
  %ptbl = phi ptr [ %ptbl_s, %pf_sh ], [ %base_tbl, %pf_nosh ]
  switch i32 %fm, label %pf_8 [
    i32 1, label %pf_4
    i32 2, label %pf_2
    i32 3, label %pf_64
  ]
pf_8:
  %pa8 = getelementptr inbounds i64, ptr %ptbl, i64 %pslot
  call void @llvm.prefetch.p0(ptr %pa8, i32 0, i32 1, i32 1)
  br label %pf_next
pf_4:
  %pa4 = getelementptr inbounds i32, ptr %ptbl, i64 %pslot
  call void @llvm.prefetch.p0(ptr %pa4, i32 0, i32 1, i32 1)
  br label %pf_next
pf_2:
  %pa2 = getelementptr inbounds i16, ptr %ptbl, i64 %pslot
  call void @llvm.prefetch.p0(ptr %pa2, i32 0, i32 1, i32 1)
  br label %pf_next
pf_64:
  %po64 = shl i64 %pslot, 6
  %pa64 = getelementptr inbounds i8, ptr %ptbl, i64 %po64
  call void @llvm.prefetch.p0(ptr %pa64, i32 0, i32 1, i32 1)
  br label %pf_next

pf_next:
  %pi1 = add i64 %pi, 1
  br label %pf_loop

  ; Pass 2: Probe all prefetched candidates (DRAM latency hidden by Pass 1!)
probe_init:
  br label %cand_loop

cand_loop:
  %ci = phi i64 [ 0, %probe_init ], [ %ci1, %cand_next ]
  %cd = icmp sge i64 %ci, %cc
  br i1 %cd, label %drain_done, label %cand_body

cand_body:
  %cfp_p = getelementptr inbounds i64, ptr %cfps, i64 %ci
  %fp = load i64, ptr %cfp_p, align 8
  %cdm_p = getelementptr inbounds i64, ptr %cdms, i64 %ci
  %dmask = load i64, ptr %cdm_p, align 8
  %cst_off = mul i64 %ci, %sb
  %nxt_st = getelementptr inbounds i8, ptr %csts, i64 %cst_off
  %slot0 = and i64 %fp, %mask

  ; Mode 4: 100B+ partitioned external disk dedup + RAM hot cache
  %is_dd = icmp eq i32 %fm, 4
  br i1 %is_dd, label %do_dd_cand, label %sel_tbl

do_dd_cand:
  call void @aot_dd_emit_cand(ptr %ctx, i64 %fp, ptr %nxt_st)
  br label %cand_next

sel_tbl:
  br i1 %has_sh, label %st_sh, label %st_nosh
st_sh:
  %sh_r = lshr i64 %fp, 58
  %sh_i = and i64 %sh_r, %sm64
  %sh_p = getelementptr inbounds [64 x ptr], ptr @g_fp_shards, i64 0, i64 %sh_i
  %tbl_s = load ptr, ptr %sh_p, align 8
  br label %mode_disp
st_nosh:
  br label %mode_disp

mode_disp:
  %tbl = phi ptr [ %tbl_s, %st_sh ], [ %base_tbl, %st_nosh ]
  switch i32 %fm, label %probe64 [
    i32 1, label %cprobe32_init
    i32 2, label %cprobe16_init
    i32 3, label %cprobe24_call
  ]

cprobe24_call:
  %rc24 = call i32 @aot_probe_24bit(ptr %tbl, i64 %mask, i64 %fp)
  %new24 = icmp eq i32 %rc24, 1
  br i1 %new24, label %is_new, label %chk_ovf24
chk_ovf24:
  %ovf24 = icmp eq i32 %rc24, 2
  br i1 %ovf24, label %fp_ovf, label %cand_next

cprobe16_init:
  %fp_h16 = lshr i64 %fp, 48
  %t16_0 = trunc i64 %fp_h16 to i16
  %t16_z = icmp eq i16 %t16_0, 0
  %tag16 = select i1 %t16_z, i16 1, i16 %t16_0
  br label %cprobe16

cprobe16:
  %s16 = phi i64 [ %slot0, %cprobe16_init ], [ %s16_next, %cprobe16_step ]
  %pr16 = phi i32 [ 0, %cprobe16_init ], [ %pr16_1, %cprobe16_step ]
  %sp16 = getelementptr inbounds i16, ptr %tbl, i64 %s16
  %cur16 = load i16, ptr %sp16, align 2
  %dup16 = icmp eq i16 %cur16, %tag16
  br i1 %dup16, label %cand_next, label %emp16
emp16:
  %is_e16 = icmp eq i16 %cur16, 0
  br i1 %is_e16, label %cas16, label %cprobe16_next
cas16:
  %r16 = cmpxchg ptr %sp16, i16 0, i16 %tag16 monotonic monotonic, align 2
  %ok16 = extractvalue { i16, i1 } %r16, 1
  br i1 %ok16, label %is_new, label %cfail16
cfail16:
  %old16 = extractvalue { i16, i1 } %r16, 0
  %rdup16 = icmp eq i16 %old16, %tag16
  br i1 %rdup16, label %cand_next, label %cprobe16_next
cprobe16_next:
  %pr16_1 = add i32 %pr16, 1
  %ovf16 = icmp uge i32 %pr16_1, 65536
  br i1 %ovf16, label %fp_ovf, label %cprobe16_step
cprobe16_step:
  %s16_a = add i64 %s16, 1
  %s16_next = and i64 %s16_a, %mask
  br label %cprobe16

cprobe32_init:
  %fp_hi = lshr i64 %fp, 32
  %tag0 = trunc i64 %fp_hi to i32
  %tag_z = icmp eq i32 %tag0, 0
  %tag = select i1 %tag_z, i32 1, i32 %tag0
  br label %cprobe32

cprobe32:
  %cslot = phi i64 [ %slot0, %cprobe32_init ], [ %cslot_next, %cprobe32_step ]
  %cpr = phi i32 [ 0, %cprobe32_init ], [ %cpr1, %cprobe32_step ]
  %csp = getelementptr inbounds i32, ptr %tbl, i64 %cslot
  %ccur = load i32, ptr %csp, align 4
  %cis_dup = icmp eq i32 %ccur, %tag
  br i1 %cis_dup, label %cand_next, label %cchk_empty
cchk_empty:
  %cis_empty = icmp eq i32 %ccur, 0
  br i1 %cis_empty, label %ctry_cas, label %cprobe32_next
ctry_cas:
  %ccas = cmpxchg ptr %csp, i32 0, i32 %tag monotonic monotonic, align 4
  %cok = extractvalue { i32, i1 } %ccas, 1
  br i1 %cok, label %is_new, label %ccas_fail
ccas_fail:
  %cold = extractvalue { i32, i1 } %ccas, 0
  %crace_dup = icmp eq i32 %cold, %tag
  br i1 %crace_dup, label %cand_next, label %cprobe32_next
cprobe32_next:
  %cpr1 = add i32 %cpr, 1
  %covf = icmp uge i32 %cpr1, 65536
  br i1 %covf, label %fp_ovf, label %cprobe32_step
cprobe32_step:
  %cs1 = add i64 %cslot, 1
  %cslot_next = and i64 %cs1, %mask
  br label %cprobe32

probe64:
  %slot = phi i64 [ %slot0, %mode_disp ], [ %slot_next, %probe64_step ]
  %pr64 = phi i32 [ 0, %mode_disp ], [ %pr64_1, %probe64_step ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %slot
  %cur = load i64, ptr %sp, align 8
  %is_dup = icmp eq i64 %cur, %fp
  br i1 %is_dup, label %cand_next, label %chk_empty
chk_empty:
  %is_empty = icmp eq i64 %cur, 0
  br i1 %is_empty, label %try_cas, label %probe64_next
try_cas:
  %cas = cmpxchg ptr %sp, i64 0, i64 %fp monotonic monotonic, align 8
  %ok = extractvalue { i64, i1 } %cas, 1
  br i1 %ok, label %is_new, label %cas_fail
cas_fail:
  %old = extractvalue { i64, i1 } %cas, 0
  %race_dup = icmp eq i64 %old, %fp
  br i1 %race_dup, label %cand_next, label %probe64_next
probe64_next:
  %pr64_1 = add i32 %pr64, 1
  %povf = icmp uge i32 %pr64_1, 65536
  br i1 %povf, label %fp_ovf, label %probe64_step
probe64_step:
  %s1 = add i64 %slot, 1
  %slot_next = and i64 %s1, %mask
  br label %probe64

fp_ovf:
  %p_ctrl_o = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl_o = load ptr, ptr %p_ctrl_o, align 8
  %p_ec_o = getelementptr inbounds %AotCtrl, ptr %ctrl_o, i32 0, i32 13
  cmpxchg ptr %p_ec_o, i32 0, i32 152 acq_rel monotonic, align 4
  br label %cand_next

is_new:
  %p_dist = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 7
  %d0 = load i64, ptr %p_dist, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %p_dist, align 8

  ; Static incremental invariant checking on newly discovered distinct state
  %inv_rc = call i32 @aot_check_invariants_mask(ptr %nxt_st, i64 %dmask)
  %inv_ok = icmp eq i32 %inv_rc, 0
  br i1 %inv_ok, label %push_buf, label %inv_viol

inv_viol:
  %p_ctrl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl = load ptr, ptr %p_ctrl, align 8
  %p_ec = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %ecas = cmpxchg ptr %p_ec, i32 0, i32 12 acq_rel monotonic, align 4
  %ewon = extractvalue { i32, i1 } %ecas, 1
  br i1 %ewon, label %store_inv, label %cand_next

store_inv:
  %p_ei = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 14
  store atomic i32 %inv_rc, ptr %p_ei release, align 4
  br label %cand_next

push_buf:
  %p_cnt = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 5
  %cnt = load i64, ptr %p_cnt, align 8
  %p_lbuf = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 4
  %lbuf = load ptr, ptr %p_lbuf, align 8
  %off = mul i64 %cnt, %sb
  %dst = getelementptr inbounds i8, ptr %lbuf, i64 %off
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %nxt_st, i64 %sb, i1 false)
  %cnt1 = add i64 %cnt, 1
  store i64 %cnt1, ptr %p_cnt, align 8
  %full = icmp sge i64 %cnt1, 256
  br i1 %full, label %do_flush, label %cand_next

do_flush:
  call void @aot_bfs_flush_front(ptr %ctx)
  br label %cand_next

cand_next:
  %ci1 = add i64 %ci, 1
  br label %cand_loop

drain_done:
  store i64 0, ptr %p_cc, align 8
  br label %ret_done

ret_done:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_bfs_flush(ptr %ctx): drain pending L1 candidates, then flush frontier
; -----------------------------------------------------------------------------
define void @aot_bfs_flush(ptr %ctx) noinline {
entry:
  call void @aot_bfs_drain_cands(ptr %ctx)
  call void @aot_dd_flush_all_wbufs(ptr %ctx)
  call void @aot_bfs_flush_front(ptr %ctx)
  ret void
}

; -----------------------------------------------------------------------------
; @aot_bfs_emit(ptr %ctx, ptr %nxt_st):
; Hot-path successor emission: hash -> append to 64-entry L1 prefetch batch ->
; drain with @llvm.prefetch MLP when batch reaches 64.
; -----------------------------------------------------------------------------
define void @aot_bfs_emit(ptr %ctx, ptr %nxt_st) alwaysinline {
entry:
  %p_hs = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 9
  store i32 1, ptr %p_hs, align 4
  %p_gen = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 6
  %gen0 = load i64, ptr %p_gen, align 8
  %gen1 = add i64 %gen0, 1
  store i64 %gen1, ptr %p_gen, align 8

  %raw_fp = call i64 @aot_hash_state(ptr %nxt_st)
  %is_z = icmp eq i64 %raw_fp, 0
  %fp = select i1 %is_z, i64 1, i64 %raw_fp

  %p_cc = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 14
  %cc = load i64, ptr %p_cc, align 8
  %p_fps = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 11
  %cfps = load ptr, ptr %p_fps, align 8
  %fp_slot = getelementptr inbounds i64, ptr %cfps, i64 %cc
  store i64 %fp, ptr %fp_slot, align 8

  %p_cdm = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 15
  %cur_dm = load i64, ptr %p_cdm, align 8
  %p_dms = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 12
  %cdms = load ptr, ptr %p_dms, align 8
  %dm_slot = getelementptr inbounds i64, ptr %cdms, i64 %cc
  store i64 %cur_dm, ptr %dm_slot, align 8

  %p_sb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %sb = load i64, ptr %p_sb, align 8
  %p_sts = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 13
  %csts = load ptr, ptr %p_sts, align 8
  %soff = mul i64 %cc, %sb
  %sdst = getelementptr inbounds i8, ptr %csts, i64 %soff
  call void @llvm.memcpy.p0.p0.i64(ptr %sdst, ptr %nxt_st, i64 %sb, i1 false)

  %cc1 = add i64 %cc, 1
  store i64 %cc1, ptr %p_cc, align 8
  %full = icmp sge i64 %cc1, 64
  br i1 %full, label %do_drain, label %ret_end

do_drain:
  call void @aot_bfs_drain_cands(ptr %ctx)
  br label %ret_end

ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; Helper: build "<dir><prefix><2-digit p>.bin" into %out
; -----------------------------------------------------------------------------
define internal void @aot_dd_fmt_path(ptr %out, ptr %dir, ptr %pfx, i64 %p) {
entry:
  %dlen = call i64 @rt_strlen(ptr %dir)
  %plen = call i64 @rt_strlen(ptr %pfx)
  call ptr @rt_memcpy(ptr %out, ptr %dir, i64 %dlen)
  %p1 = getelementptr inbounds i8, ptr %out, i64 %dlen
  call ptr @rt_memcpy(ptr %p1, ptr %pfx, i64 %plen)
  %off2 = add i64 %dlen, %plen
  %d0 = sdiv i64 %p, 10
  %d1 = srem i64 %p, 10
  %c0 = add i64 %d0, 48
  %c1 = add i64 %d1, 48
  %b0 = trunc i64 %c0 to i8
  %b1 = trunc i64 %c1 to i8
  %q0 = getelementptr inbounds i8, ptr %out, i64 %off2
  store i8 %b0, ptr %q0, align 1
  %off3 = add i64 %off2, 1
  %q1 = getelementptr inbounds i8, ptr %out, i64 %off3
  store i8 %b1, ptr %q1, align 1
  %off4 = add i64 %off3, 1
  %q2 = getelementptr inbounds i8, ptr %out, i64 %off4
  call ptr @rt_memcpy(ptr %q2, ptr @.sp_bin, i64 5)
  ret void
}

; -----------------------------------------------------------------------------
; Smart persistent spill-volume selector using @sys_free_disk()
; Picks explicit --spill dir if provided; else compares /var/tmp vs "." and
; chooses whichever persistent filesystem has more free space.
; -----------------------------------------------------------------------------
define internal ptr @aot_pick_spill_dir(ptr %explicit_dir) noinline {
entry:
  %has_ex = icmp ne ptr %explicit_dir, null
  br i1 %has_ex, label %ret_ex, label %probe
ret_ex:
  ret ptr %explicit_dir
probe:
  %f_vt = call i64 @sys_free_disk(ptr @.dir_vartmp)
  %f_dt = call i64 @sys_free_disk(ptr @.dir_dot)
  %vt_ok = icmp sge i64 %f_vt, %f_dt
  %best = select i1 %vt_ok, ptr @.dir_vartmp, ptr @.dir_dot
  ret ptr %best
}

; -----------------------------------------------------------------------------
; Lossless Prefix-31 Little-Endian Delta Codec for Sorted 64-Bit Partitions
;   bit0 == 0        : 4 bytes (31-bit delta < 2^31)  -> 2-instruction decode!
;   bit0==1, bit1==0 : 5 bytes (38-bit delta < 2^38)  -> 4-instruction decode!
;   bit0==1, bit1==1 : 9 bytes (full 64-bit delta)
; Shrinks 13B sorted 64-bit hashes from ~65 GiB (LEB128) -> ~51 GiB (~4.2 B/st)
; while staying 100% byte-aligned (zero-decode raw tail-copy compatible) & 4x faster!
; -----------------------------------------------------------------------------
define internal void @aot_dd_put_uvarint(i32 %fd, ptr %obuf, ptr %opos_p, i64 %val) alwaysinline {
entry:
  %pos0 = load i64, ptr %opos_p, align 8
  %need_fl = icmp sge i64 %pos0, 262135
  br i1 %need_fl, label %do_fl, label %enc_init
do_fl:
  call void @aot_write_all(i32 %fd, ptr %obuf, i64 %pos0)
  br label %enc_init
enc_init:
  %p = phi i64 [ %pos0, %entry ], [ 0, %do_fl ]
  %is_4b = icmp ult i64 %val, 2147483648
  br i1 %is_4b, label %put_4b, label %chk_5b
put_4b:
  %sh1 = shl i64 %val, 1
  %w32 = trunc i64 %sh1 to i32
  %dst4 = getelementptr inbounds i8, ptr %obuf, i64 %p
  store i32 %w32, ptr %dst4, align 1
  %p4 = add i64 %p, 4
  store i64 %p4, ptr %opos_p, align 8
  ret void
chk_5b:
  %is_5b = icmp ult i64 %val, 274877906944
  br i1 %is_5b, label %put_5b, label %put_9b
put_5b:
  %lo6 = and i64 %val, 63
  %lo6s = shl i64 %lo6, 2
  %tag5 = or i64 %lo6s, 1
  %tag5_8 = trunc i64 %tag5 to i8
  %dst5_0 = getelementptr inbounds i8, ptr %obuf, i64 %p
  store i8 %tag5_8, ptr %dst5_0, align 1
  %hi32_64 = lshr i64 %val, 6
  %hi32 = trunc i64 %hi32_64 to i32
  %p5_1 = add i64 %p, 1
  %dst5_1 = getelementptr inbounds i8, ptr %obuf, i64 %p5_1
  store i32 %hi32, ptr %dst5_1, align 1
  %p5 = add i64 %p, 5
  store i64 %p5, ptr %opos_p, align 8
  ret void
put_9b:
  %dst9_0 = getelementptr inbounds i8, ptr %obuf, i64 %p
  store i8 3, ptr %dst9_0, align 1
  %p9_1 = add i64 %p, 1
  %dst9_1 = getelementptr inbounds i8, ptr %obuf, i64 %p9_1
  store i64 %val, ptr %dst9_1, align 1
  %p9 = add i64 %p, 9
  store i64 %p9, ptr %opos_p, align 8
  ret void
}

define internal i64 @aot_dd_get_uvarint(i32 %fd, ptr %ibuf, ptr %ipos_p, ptr %ilen_p) alwaysinline {
entry:
  %p0 = load i64, ptr %ipos_p, align 8
  %l0 = load i64, ptr %ilen_p, align 8
  %rem0 = sub i64 %l0, %p0
  %fast_ok = icmp sge i64 %rem0, 9
  br i1 %fast_ok, label %decode, label %refill_shift

refill_shift:
  %has_rem = icmp sgt i64 %rem0, 0
  br i1 %has_rem, label %shift_loop, label %refill_loop

shift_loop:
  %si = phi i64 [ 0, %refill_shift ], [ %si1, %shift_body ]
  %sd = icmp sge i64 %si, %rem0
  br i1 %sd, label %refill_loop, label %shift_body
shift_body:
  %s_off = add i64 %p0, %si
  %s_src = getelementptr inbounds i8, ptr %ibuf, i64 %s_off
  %s_b = load i8, ptr %s_src, align 1
  %s_dst = getelementptr inbounds i8, ptr %ibuf, i64 %si
  store i8 %s_b, ptr %s_dst, align 1
  %si1 = add i64 %si, 1
  br label %shift_loop

refill_loop:
  %clen = phi i64 [ 0, %refill_shift ], [ %rem0, %shift_loop ], [ %clen1, %refill_ok ]
  %need_more = icmp slt i64 %clen, 9
  br i1 %need_more, label %do_read, label %refill_done
do_read:
  %r_dst = getelementptr inbounds i8, ptr %ibuf, i64 %clen
  %r_cap = sub i64 262144, %clen
  %nr = call i64 @sys_read(i32 %fd, ptr %r_dst, i64 %r_cap)
  %eof = icmp sle i64 %nr, 0
  br i1 %eof, label %refill_done, label %refill_ok
refill_ok:
  %clen1 = add i64 %clen, %nr
  br label %refill_loop

refill_done:
  store i64 0, ptr %ipos_p, align 8
  store i64 %clen, ptr %ilen_p, align 8
  %empty_eof = icmp sle i64 %clen, 0
  br i1 %empty_eof, label %ret_zero, label %decode
ret_zero:
  ret i64 0

decode:
  %p = phi i64 [ %p0, %entry ], [ 0, %refill_done ]
  %bp = getelementptr inbounds i8, ptr %ibuf, i64 %p
  %b0 = load i8, ptr %bp, align 1
  %t0 = and i8 %b0, 1
  %is_4b = icmp eq i8 %t0, 0
  br i1 %is_4b, label %get_4b, label %chk_5b

get_4b:
  %w32 = load i32, ptr %bp, align 1
  %v31 = lshr i32 %w32, 1
  %v4 = zext i32 %v31 to i64
  %p4 = add i64 %p, 4
  store i64 %p4, ptr %ipos_p, align 8
  ret i64 %v4

chk_5b:
  %t1 = and i8 %b0, 2
  %is_5b = icmp eq i8 %t1, 0
  br i1 %is_5b, label %get_5b, label %get_9b

get_5b:
  %lo6_8 = lshr i8 %b0, 2
  %lo6 = zext i8 %lo6_8 to i64
  %p5_1 = add i64 %p, 1
  %bp5 = getelementptr inbounds i8, ptr %ibuf, i64 %p5_1
  %hi32 = load i32, ptr %bp5, align 1
  %hi64 = zext i32 %hi32 to i64
  %hi_sh = shl i64 %hi64, 6
  %v5 = or i64 %hi_sh, %lo6
  %p5 = add i64 %p, 5
  store i64 %p5, ptr %ipos_p, align 8
  ret i64 %v5

get_9b:
  %p9_1 = add i64 %p, 1
  %bp9 = getelementptr inbounds i8, ptr %ibuf, i64 %p9_1
  %v9 = load i64, ptr %bp9, align 1
  %p9 = add i64 %p, 9
  store i64 %p9, ptr %ipos_p, align 8
  ret i64 %v9
}

; Open 64 sequential partition triples (cand_pXX.bin, fp_pXX.bin, fpB_pXX.bin) under %dir
define internal i1 @aot_dd_open_parts(ptr %dir) {
entry:
  %pbuf = alloca [512 x i8], align 1
  br label %loop
loop:
  %p = phi i64 [ 0, %entry ], [ %p1, %next ]
  %done = icmp sge i64 %p, 64
  br i1 %done, label %ok, label %body
body:
  call void @aot_dd_fmt_path(ptr %pbuf, ptr %dir, ptr @.sp_cand, i64 %p)
  %cfd = call i32 @sys_open(ptr %pbuf, i32 1538, i32 420)
  %cbad = icmp slt i32 %cfd, 0
  br i1 %cbad, label %fail, label %open_fp
open_fp:
  call void @aot_dd_fmt_path(ptr %pbuf, ptr %dir, ptr @.sp_fp_p, i64 %p)
  %ffd = call i32 @sys_open(ptr %pbuf, i32 1538, i32 420)
  %fbad = icmp slt i32 %ffd, 0
  br i1 %fbad, label %fail, label %open_fpb
open_fpb:
  call void @aot_dd_fmt_path(ptr %pbuf, ptr %dir, ptr @.sp_fp_pb, i64 %p)
  %ffdb = call i32 @sys_open(ptr %pbuf, i32 1538, i32 420)
  %fbbad = icmp slt i32 %ffdb, 0
  br i1 %fbbad, label %fail, label %store_fds
store_fds:
  %cp = getelementptr inbounds [64 x i32], ptr @g_dd_cfds, i64 0, i64 %p
  store i32 %cfd, ptr %cp, align 4
  %fp = getelementptr inbounds [64 x i32], ptr @g_dd_ffds, i64 0, i64 %p
  store i32 %ffd, ptr %fp, align 4
  %fpb = getelementptr inbounds [64 x i32], ptr @g_dd_ffds_b, i64 0, i64 %p
  store i32 %ffdb, ptr %fpb, align 4
  br label %next
next:
  %p1 = add i64 %p, 1
  br label %loop
ok:
  store i32 1, ptr @g_dd_opened, align 4
  ret i1 true
fail:
  ret i1 false
}

; Truncate and close all 64*3 disk-dedup partition files cleanly on exit
define internal void @aot_dd_close_all() noinline {
entry:
  %op = load i32, ptr @g_dd_opened, align 4
  %has = icmp ne i32 %op, 0
  br i1 %has, label %loop, label %ret_end
loop:
  %p = phi i64 [ 0, %entry ], [ %p1, %body ]
  %done = icmp sge i64 %p, 64
  br i1 %done, label %done_cl, label %body
body:
  %cp = getelementptr inbounds [64 x i32], ptr @g_dd_cfds, i64 0, i64 %p
  %cfd = load i32, ptr %cp, align 4
  call i32 @sys_ftruncate(i32 %cfd, i64 0)
  call i32 @sys_close(i32 %cfd)
  %fp = getelementptr inbounds [64 x i32], ptr @g_dd_ffds, i64 0, i64 %p
  %ffd = load i32, ptr %fp, align 4
  call i32 @sys_ftruncate(i32 %ffd, i64 0)
  call i32 @sys_close(i32 %ffd)
  %fpb = getelementptr inbounds [64 x i32], ptr @g_dd_ffds_b, i64 0, i64 %p
  %ffdb = load i32, ptr %fpb, align 4
  call i32 @sys_ftruncate(i32 %ffdb, i64 0)
  call i32 @sys_close(i32 %ffdb)
  %p1 = add i64 %p, 1
  br label %loop
done_cl:
  store i32 0, ptr @g_dd_opened, align 4
  br label %ret_end
ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_dd_bootstrap_from_fp64(ptr %old_tbl, i64 %old_cap):
; Seamless mid-BFS escalation: partition all exact 64-bit hashes from RAM table
; into 64 sorted fp_pXX.bin files using only 256 KB temporary buffer!
; -----------------------------------------------------------------------------
define internal void @aot_dd_bootstrap_from_fp64(ptr %old_tbl, i64 %old_cap) noinline {
entry:
  %vpos_p = alloca i64, align 8
  %bbuf = call ptr @sys_mmap_shared(i64 262144) ; 64 * 4096 B (512 i64s per partition)
  %blen = alloca [64 x i64], align 8
  call void @llvm.memset.p0.i64(ptr %blen, i8 0, i64 512, i1 false)
  %fcnts = load ptr, ptr @g_dd_fcnt, align 8
  br label %scan_loop

scan_loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %scan_next ]
  %sdone = icmp sge i64 %i, %old_cap
  br i1 %sdone, label %flush_init, label %scan_body

scan_body:
  %op = getelementptr inbounds i64, ptr %old_tbl, i64 %i
  %fp = load i64, ptr %op, align 8
  %iz = icmp eq i64 %fp, 0
  br i1 %iz, label %scan_next, label %put_fp

put_fp:
  %pr = lshr i64 %fp, 58
  %part = and i64 %pr, 63
  %lp = getelementptr inbounds [64 x i64], ptr %blen, i64 0, i64 %part
  %cnt = load i64, ptr %lp, align 8
  %pbase = shl i64 %part, 9 ; part * 512 i64s
  %slot = add i64 %pbase, %cnt
  %dp = getelementptr inbounds i64, ptr %bbuf, i64 %slot
  store i64 %fp, ptr %dp, align 8
  %cnt1 = add i64 %cnt, 1
  %bfull = icmp sge i64 %cnt1, 512
  br i1 %bfull, label %flush_one, label %store_cnt

flush_one:
  %ffdp = getelementptr inbounds [64 x i32], ptr @g_dd_ffds, i64 0, i64 %part
  %ffd = load i32, ptr %ffdp, align 4
  %fbase = getelementptr inbounds i64, ptr %bbuf, i64 %pbase
  call void @aot_write_all(i32 %ffd, ptr %fbase, i64 4096)
  %fcp = getelementptr inbounds i64, ptr %fcnts, i64 %part
  %fc0 = load i64, ptr %fcp, align 8
  %fc1 = add i64 %fc0, 512
  store i64 %fc1, ptr %fcp, align 8
  store i64 0, ptr %lp, align 8
  br label %scan_next

store_cnt:
  store i64 %cnt1, ptr %lp, align 8
  br label %scan_next

scan_next:
  %i1 = add i64 %i, 1
  br label %scan_loop

flush_init:
  br label %fl_loop

fl_loop:
  %p = phi i64 [ 0, %flush_init ], [ %p1, %fl_next ]
  %fdone = icmp sge i64 %p, 64
  br i1 %fdone, label %sort_init, label %fl_body

fl_body:
  %lp2 = getelementptr inbounds [64 x i64], ptr %blen, i64 0, i64 %p
  %c2 = load i64, ptr %lp2, align 8
  %has2 = icmp sgt i64 %c2, 0
  br i1 %has2, label %fl_w, label %fl_next

fl_w:
  %ffdp2 = getelementptr inbounds [64 x i32], ptr @g_dd_ffds, i64 0, i64 %p
  %ffd2 = load i32, ptr %ffdp2, align 4
  %pb2 = shl i64 %p, 9
  %fb2 = getelementptr inbounds i64, ptr %bbuf, i64 %pb2
  %wb2 = shl i64 %c2, 3
  call void @aot_write_all(i32 %ffd2, ptr %fb2, i64 %wb2)
  %fcp2 = getelementptr inbounds i64, ptr %fcnts, i64 %p
  %fc20 = load i64, ptr %fcp2, align 8
  %fc21 = add i64 %fc20, %c2
  store i64 %fc21, ptr %fcp2, align 8
  br label %fl_next

fl_next:
  %p1 = add i64 %p, 1
  br label %fl_loop

sort_init:
  call i32 @sys_munmap(ptr %bbuf, i64 262144)
  ret void
}

; Parallel worker-stealing bootstrap sort & varint-delta encode across 64 partitions (epoch = 6)
define internal void @aot_worker_dd_bsort(ptr %ctrl) noinline {
entry:
  %vpos_p = alloca i64, align 8
  %fcnts = load ptr, ptr @g_dd_fcnt, align 8
  %hc_tbl = load ptr, ptr @g_fp_a, align 8
  %p_hcm = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 21
  %hc_mask = load i64, ptr %p_hcm, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  %vbuf = call ptr @sys_mmap_shared(i64 262144)
  %vb_null = icmp eq ptr %vbuf, null
  br i1 %vb_null, label %ret_end, label %sort_loop

sort_loop:
  %sp = atomicrmw add ptr %p_rcur, i64 1 monotonic, align 8
  %sd = icmp sge i64 %sp, 64
  br i1 %sd, label %ret_clean, label %sort_body

sort_body:
  %sfcp = getelementptr inbounds i64, ptr %fcnts, i64 %sp
  %scnt = load i64, ptr %sfcp, align 8
  %shas = icmp sgt i64 %scnt, 0
  br i1 %shas, label %do_sort, label %sort_loop

do_sort:
  %sbytes = shl i64 %scnt, 3
  %sbuf = call ptr @sys_mmap_shared(i64 %sbytes)
  %sb_null = icmp eq ptr %sbuf, null
  br i1 %sb_null, label %ret_clean, label %do_sort_ok
do_sort_ok:
  %sffdp = getelementptr inbounds [64 x i32], ptr @g_dd_ffds, i64 0, i64 %sp
  %sffd = load i32, ptr %sffdp, align 4
  call i64 @sys_lseek(i32 %sffd, i64 0, i32 0)
  call void @aot_read_all(i32 %sffd, ptr %sbuf, i64 %sbytes)
  %sbuf_sorted = call ptr @aot_dd_radix_sort_into(ptr %sbuf, i64 %scnt, i64 8)
  ; Re-encode sorted 64-bit hashes as lossless LEB128 delta-varint stream!
  store i64 0, ptr %vpos_p, align 8
  call i32 @sys_ftruncate(i32 %sffd, i64 0)
  call i64 @sys_lseek(i32 %sffd, i64 0, i32 0)
  br label %venc_loop
venc_loop:
  %vi = phi i64 [ 0, %do_sort_ok ], [ %vi1, %venc_body ]
  %vprev = phi i64 [ 0, %do_sort_ok ], [ %vfp, %venc_body ]
  %vd = icmp sge i64 %vi, %scnt
  br i1 %vd, label %venc_done, label %venc_body
venc_body:
  %vfp_p = getelementptr inbounds i64, ptr %sbuf_sorted, i64 %vi
  %vfp = load i64, ptr %vfp_p, align 8
  ; Pre-warm the Full-RAM hot-cache in parallel across all 12 cores (after old slabs were freed!)
  %hc_sl_b = and i64 %vfp, %hc_mask
  %hc_p_b = getelementptr inbounds i64, ptr %hc_tbl, i64 %hc_sl_b
  store i64 %vfp, ptr %hc_p_b, align 8
  %vdel = sub i64 %vfp, %vprev
  call void @aot_dd_put_uvarint(i32 %sffd, ptr %vbuf, ptr %vpos_p, i64 %vdel)
  %vi1 = add i64 %vi, 1
  br label %venc_loop
venc_done:
  %vrem = load i64, ptr %vpos_p, align 8
  %vhas = icmp sgt i64 %vrem, 0
  br i1 %vhas, label %venc_fl, label %venc_cl
venc_fl:
  call void @aot_write_all(i32 %sffd, ptr %vbuf, i64 %vrem)
  br label %venc_cl
venc_cl:
  call i32 @sys_munmap(ptr %sbuf, i64 %sbytes)
  br label %sort_loop

ret_clean:
  call i32 @sys_munmap(ptr %vbuf, i64 262144)
  br label %ret_end

ret_end:
  ret void
}

; In-place SIMD Floyd hole-sift heapsort of %n records (each %rec_sz bytes, leading i64 key)
; Specialized register-only fast path for rec_sz == 8 (bootstrap sort) + SIMD @llvm.memcpy hole-sift for records!
define internal void @aot_dd_sift(ptr %buf, i64 %start, i64 %end, i64 %rec_sz, ptr %tmp) alwaysinline {
entry:
  %is8 = icmp eq i64 %rec_sz, 8
  br i1 %is8, label %s8_init, label %sg_init

s8_init:
  %p_st8 = getelementptr inbounds i64, ptr %buf, i64 %start
  %val8 = load i64, ptr %p_st8, align 8
  br label %s8_loop
s8_loop:
  %r8 = phi i64 [ %start, %s8_init ], [ %c8_best, %s8_move ]
  %r8_2 = shl i64 %r8, 1
  %c8 = add i64 %r8_2, 1
  %oob8 = icmp sgt i64 %c8, %end
  br i1 %oob8, label %s8_done, label %s8_chk
s8_chk:
  %cp8 = getelementptr inbounds i64, ptr %buf, i64 %c8
  %ck8 = load i64, ptr %cp8, align 8
  %rc8 = add i64 %c8, 1
  %has_r8 = icmp sle i64 %rc8, %end
  br i1 %has_r8, label %s8_chkr, label %s8_cmp
s8_chkr:
  %rcp8 = getelementptr inbounds i64, ptr %buf, i64 %rc8
  %rck8 = load i64, ptr %rcp8, align 8
  %rgt8 = icmp ugt i64 %rck8, %ck8
  %c8_sel = select i1 %rgt8, i64 %rc8, i64 %c8
  %k8_sel = select i1 %rgt8, i64 %rck8, i64 %ck8
  br label %s8_cmp
s8_cmp:
  %c8_best = phi i64 [ %c8, %s8_chk ], [ %c8_sel, %s8_chkr ]
  %k8_best = phi i64 [ %ck8, %s8_chk ], [ %k8_sel, %s8_chkr ]
  %gt_v8 = icmp ugt i64 %k8_best, %val8
  br i1 %gt_v8, label %s8_move, label %s8_done
s8_move:
  %rp8 = getelementptr inbounds i64, ptr %buf, i64 %r8
  store i64 %k8_best, ptr %rp8, align 8
  br label %s8_loop
s8_done:
  %end_p8 = getelementptr inbounds i64, ptr %buf, i64 %r8
  store i64 %val8, ptr %end_p8, align 8
  ret void

sg_init:
  %st_off = mul i64 %start, %rec_sz
  %st_ptr = getelementptr inbounds i8, ptr %buf, i64 %st_off
  %val_k = load i64, ptr %st_ptr, align 8
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %st_ptr, i64 %rec_sz, i1 false)
  br label %loop
loop:
  %root = phi i64 [ %start, %sg_init ], [ %c_best, %do_move ]
  %r2 = shl i64 %root, 1
  %child = add i64 %r2, 1
  %oob = icmp sgt i64 %child, %end
  br i1 %oob, label %sg_done, label %chk_l
chk_l:
  %coff = mul i64 %child, %rec_sz
  %cp = getelementptr inbounds i8, ptr %buf, i64 %coff
  %ck = load i64, ptr %cp, align 8
  %rchild = add i64 %child, 1
  %has_r = icmp sle i64 %rchild, %end
  br i1 %has_r, label %chk_r, label %chk_cmp
chk_r:
  %rcoff = mul i64 %rchild, %rec_sz
  %rcp = getelementptr inbounds i8, ptr %buf, i64 %rcoff
  %rck = load i64, ptr %rcp, align 8
  %r_gt = icmp ugt i64 %rck, %ck
  %c_sel = select i1 %r_gt, i64 %rchild, i64 %child
  %k_sel = select i1 %r_gt, i64 %rck, i64 %ck
  %p_sel = select i1 %r_gt, ptr %rcp, ptr %cp
  br label %chk_cmp
chk_cmp:
  %c_best = phi i64 [ %child, %chk_l ], [ %c_sel, %chk_r ]
  %k_best = phi i64 [ %ck, %chk_l ], [ %k_sel, %chk_r ]
  %p_best = phi ptr [ %cp, %chk_l ], [ %p_sel, %chk_r ]
  %gt_val = icmp ugt i64 %k_best, %val_k
  br i1 %gt_val, label %do_move, label %sg_done
do_move:
  %roff = mul i64 %root, %rec_sz
  %rp = getelementptr inbounds i8, ptr %buf, i64 %roff
  call void @llvm.memcpy.p0.p0.i64(ptr %rp, ptr %p_best, i64 %rec_sz, i1 false)
  br label %loop
sg_done:
  %f_off = mul i64 %root, %rec_sz
  %fp_dst = getelementptr inbounds i8, ptr %buf, i64 %f_off
  call void @llvm.memcpy.p0.p0.i64(ptr %fp_dst, ptr %tmp, i64 %rec_sz, i1 false)
  ret void
}

define internal void @aot_dd_heapsort(ptr %buf, i64 %n, i64 %rec_sz) noinline {
entry:
  %small = icmp sle i64 %n, 1
  br i1 %small, label %ret_end, label %init
init:
  %tmp = alloca i8, i64 %rec_sz, align 8
  %n2 = sub i64 %n, 2
  %s0 = sdiv i64 %n2, 2
  br label %heapify
heapify:
  %hi = phi i64 [ %s0, %init ], [ %hi1, %heap_next ]
  %hdone = icmp slt i64 %hi, 0
  br i1 %hdone, label %sort_init, label %heap_next
heap_next:
  %n1 = sub i64 %n, 1
  call void @aot_dd_sift(ptr %buf, i64 %hi, i64 %n1, i64 %rec_sz, ptr %tmp)
  %hi1 = sub i64 %hi, 1
  br label %heapify
sort_init:
  %e0 = sub i64 %n, 1
  br label %sort_loop
sort_loop:
  %end = phi i64 [ %e0, %sort_init ], [ %end1, %sort_body ]
  %sdone = icmp sle i64 %end, 0
  br i1 %sdone, label %ret_end, label %sort_body
sort_body:
  %eoff = mul i64 %end, %rec_sz
  %ep = getelementptr inbounds i8, ptr %buf, i64 %eoff
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %buf, i64 %rec_sz, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %buf, ptr %ep, i64 %rec_sz, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %ep, ptr %tmp, i64 %rec_sz, i1 false)
  %end1 = sub i64 %end, 1
  call void @aot_dd_sift(ptr %buf, i64 0, i64 %end1, i64 %rec_sz, ptr %tmp)
  br label %sort_loop
ret_end:
  ret void
}

; Fast in-place insertion sort for small radix sub-buckets (<= 32 elements)
define internal void @aot_dd_inssort(ptr %buf, i64 %n, i64 %rec_sz) alwaysinline {
entry:
  %tmp = alloca i8, i64 %rec_sz, align 8
  br label %outer
outer:
  %i = phi i64 [ 1, %entry ], [ %i1, %outer_next ]
  %odone = icmp sge i64 %i, %n
  br i1 %odone, label %ret_end, label %outer_body
outer_body:
  %ioff = mul i64 %i, %rec_sz
  %ip = getelementptr inbounds i8, ptr %buf, i64 %ioff
  %ik = load i64, ptr %ip, align 8
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %ip, i64 %rec_sz, i1 false)
  br label %inner
inner:
  %j = phi i64 [ %i, %outer_body ], [ %jm1, %shift ]
  %j0 = icmp sle i64 %j, 0
  br i1 %j0, label %place, label %chk_prev
chk_prev:
  %jm1 = sub i64 %j, 1
  %joff = mul i64 %jm1, %rec_sz
  %jp = getelementptr inbounds i8, ptr %buf, i64 %joff
  %jk = load i64, ptr %jp, align 8
  %gt = icmp ugt i64 %jk, %ik
  br i1 %gt, label %shift, label %place
shift:
  %jcur_off = mul i64 %j, %rec_sz
  %jcur_p = getelementptr inbounds i8, ptr %buf, i64 %jcur_off
  call void @llvm.memcpy.p0.p0.i64(ptr %jcur_p, ptr %jp, i64 %rec_sz, i1 false)
  br label %inner
place:
  %poff = mul i64 %j, %rec_sz
  %pp = getelementptr inbounds i8, ptr %buf, i64 %poff
  call void @llvm.memcpy.p0.p0.i64(ptr %pp, ptr %tmp, i64 %rec_sz, i1 false)
  br label %outer_next
outer_next:
  %i1 = add i64 %i, 1
  br label %outer
ret_end:
  ret void
}

; Zero-Copy 2-Pass O(M) 256x256-bucket L2/L1-Resident MSB Radix Sort (bits 57..50, then 49..42) + Insertion Sort
; Uses persistent per-worker @g_dd_rtmp_p (zero per-partition mmap/munmap, zero copy-back!) and returns sorted ptr!
define internal ptr @aot_dd_radix_sort_into(ptr %buf, i64 %n, i64 %rec_sz) noinline {
entry:
  %cnts = alloca [256 x i64], align 16
  %offs = alloca [256 x i64], align 16
  %cnts2 = alloca [256 x i64], align 16
  %offs2 = alloca [256 x i64], align 16
  %small = icmp slt i64 %n, 1024
  br i1 %small, label %fallback, label %do_radix
fallback:
  %very_sm = icmp sle i64 %n, 32
  br i1 %very_sm, label %fb_ins, label %fb_heap
fb_ins:
  call void @aot_dd_inssort(ptr %buf, i64 %n, i64 %rec_sz)
  ret ptr %buf
fb_heap:
  call void @aot_dd_heapsort(ptr %buf, i64 %n, i64 %rec_sz)
  ret ptr %buf
do_radix:
  %tot_b = mul i64 %n, %rec_sz
  %rtmp0 = load ptr, ptr @g_dd_rtmp_p, align 8
  %rcap0 = load i64, ptr @g_dd_rtmp_cap, align 8
  %r_ok1 = icmp ne ptr %rtmp0, null
  %r_ok2 = icmp uge i64 %rcap0, %tot_b
  %r_fit = and i1 %r_ok1, %r_ok2
  br i1 %r_fit, label %cnt_init, label %grow_rtmp
grow_rtmp:
  br i1 %r_ok1, label %unmap_old_rt, label %alloc_new_rt
unmap_old_rt:
  call i32 @sys_munmap(ptr %rtmp0, i64 %rcap0)
  br label %alloc_new_rt
alloc_new_rt:
  %r_new = call ptr @sys_mmap_shared(i64 %tot_b)
  %t_null = icmp eq ptr %r_new, null
  br i1 %t_null, label %fallback, label %save_rt
save_rt:
  store ptr %r_new, ptr @g_dd_rtmp_p, align 8
  store i64 %tot_b, ptr @g_dd_rtmp_cap, align 8
  br label %cnt_init
cnt_init:
  %tmp = phi ptr [ %rtmp0, %do_radix ], [ %r_new, %save_rt ]
  call void @llvm.memset.p0.i64(ptr %cnts, i8 0, i64 2048, i1 false)
  br label %cnt_loop
cnt_loop:
  %ci = phi i64 [ 0, %cnt_init ], [ %ci1, %cnt_body ]
  %cd = icmp sge i64 %ci, %n
  br i1 %cd, label %pfx_init, label %cnt_body
cnt_body:
  %coff = mul i64 %ci, %rec_sz
  %cp = getelementptr inbounds i8, ptr %buf, i64 %coff
  %ck = load i64, ptr %cp, align 8
  %cb_s = lshr i64 %ck, 50
  %cb = and i64 %cb_s, 255
  %cbp = getelementptr inbounds [256 x i64], ptr %cnts, i64 0, i64 %cb
  %cv = load i64, ptr %cbp, align 8
  %cv1 = add i64 %cv, 1
  store i64 %cv1, ptr %cbp, align 8
  %ci1 = add i64 %ci, 1
  br label %cnt_loop
pfx_init:
  br label %pfx_loop
pfx_loop:
  %pi = phi i64 [ 0, %pfx_init ], [ %pi1, %pfx_body ]
  %ps = phi i64 [ 0, %pfx_init ], [ %ps1, %pfx_body ]
  %pd = icmp sge i64 %pi, 256
  br i1 %pd, label %scat_init, label %pfx_body
pfx_body:
  %op = getelementptr inbounds [256 x i64], ptr %offs, i64 0, i64 %pi
  store i64 %ps, ptr %op, align 8
  %pcp = getelementptr inbounds [256 x i64], ptr %cnts, i64 0, i64 %pi
  %pcv = load i64, ptr %pcp, align 8
  %ps1 = add i64 %ps, %pcv
  %pi1 = add i64 %pi, 1
  br label %pfx_loop
scat_init:
  br label %scat_loop
scat_loop:
  %si = phi i64 [ 0, %scat_init ], [ %si1, %scat_body ]
  %sd = icmp sge i64 %si, %n
  br i1 %sd, label %chk_pass2, label %scat_body
scat_body:
  %soff = mul i64 %si, %rec_sz
  %sp = getelementptr inbounds i8, ptr %buf, i64 %soff
  %sk = load i64, ptr %sp, align 8
  %sb_s = lshr i64 %sk, 50
  %sb = and i64 %sb_s, 255
  %sop = getelementptr inbounds [256 x i64], ptr %offs, i64 0, i64 %sb
  %sidx = load i64, ptr %sop, align 8
  %sidx1 = add i64 %sidx, 1
  store i64 %sidx1, ptr %sop, align 8
  %doff = mul i64 %sidx, %rec_sz
  %dp = getelementptr inbounds i8, ptr %tmp, i64 %doff
  call void @llvm.memcpy.p0.p0.i64(ptr %dp, ptr %sp, i64 %rec_sz, i1 false)
  %si1 = add i64 %si, 1
  br label %scat_loop
chk_pass2:
  %use_p2 = icmp sge i64 %n, 4096
  br i1 %use_p2, label %p2_loop, label %sub_loop_entry

; Pass 2 (n >= 4096): L2-resident 256-bucket MSB radix (bits 49..42) scattering tmp -> buf (zero extra alloc, zero heapsort!)
p2_loop:
  %bi2 = phi i64 [ 0, %chk_pass2 ], [ %bi2_1, %p2_next ]
  %bpos2 = phi i64 [ 0, %chk_pass2 ], [ %bpos2_1, %p2_next ]
  %bd2 = icmp sge i64 %bi2, 256
  br i1 %bd2, label %done_p2, label %p2_body
p2_body:
  %bcp2 = getelementptr inbounds [256 x i64], ptr %cnts, i64 0, i64 %bi2
  %bcnt2 = load i64, ptr %bcp2, align 8
  %bzero2 = icmp sle i64 %bcnt2, 0
  br i1 %bzero2, label %p2_next, label %p2_nonempty
p2_nonempty:
  %boff2 = mul i64 %bpos2, %rec_sz
  %tsrc2 = getelementptr inbounds i8, ptr %tmp, i64 %boff2
  %bdst2 = getelementptr inbounds i8, ptr %buf, i64 %boff2
  %b_le32 = icmp sle i64 %bcnt2, 32
  br i1 %b_le32, label %p2_small_copy, label %p2_radix
p2_small_copy:
  %sc_bytes = mul i64 %bcnt2, %rec_sz
  call void @llvm.memcpy.p0.p0.i64(ptr %bdst2, ptr %tsrc2, i64 %sc_bytes, i1 false)
  %b_gt1 = icmp sgt i64 %bcnt2, 1
  br i1 %b_gt1, label %p2_small_ins, label %p2_next
p2_small_ins:
  call void @aot_dd_inssort(ptr %bdst2, i64 %bcnt2, i64 %rec_sz)
  br label %p2_next
p2_radix:
  call void @llvm.memset.p0.i64(ptr %cnts2, i8 0, i64 2048, i1 false)
  br label %p2_cnt
p2_cnt:
  %ci2 = phi i64 [ 0, %p2_radix ], [ %ci2_1, %p2_cnt_b ]
  %cd2 = icmp sge i64 %ci2, %bcnt2
  br i1 %cd2, label %p2_pfx, label %p2_cnt_b
p2_cnt_b:
  %coff2 = mul i64 %ci2, %rec_sz
  %cp2 = getelementptr inbounds i8, ptr %tsrc2, i64 %coff2
  %ck2 = load i64, ptr %cp2, align 8
  %cb2_s = lshr i64 %ck2, 42
  %cb2 = and i64 %cb2_s, 255
  %cbp2 = getelementptr inbounds [256 x i64], ptr %cnts2, i64 0, i64 %cb2
  %cv2 = load i64, ptr %cbp2, align 8
  %cv2_1 = add i64 %cv2, 1
  store i64 %cv2_1, ptr %cbp2, align 8
  %ci2_1 = add i64 %ci2, 1
  br label %p2_cnt
p2_pfx:
  br label %p2_pfx_l
p2_pfx_l:
  %pi2 = phi i64 [ 0, %p2_pfx ], [ %pi2_1, %p2_pfx_b ]
  %ps2 = phi i64 [ 0, %p2_pfx ], [ %ps2_1, %p2_pfx_b ]
  %pd2 = icmp sge i64 %pi2, 256
  br i1 %pd2, label %p2_scat, label %p2_pfx_b
p2_pfx_b:
  %op2 = getelementptr inbounds [256 x i64], ptr %offs2, i64 0, i64 %pi2
  store i64 %ps2, ptr %op2, align 8
  %pcp2 = getelementptr inbounds [256 x i64], ptr %cnts2, i64 0, i64 %pi2
  %pcv2 = load i64, ptr %pcp2, align 8
  %ps2_1 = add i64 %ps2, %pcv2
  %pi2_1 = add i64 %pi2, 1
  br label %p2_pfx_l
p2_scat:
  br label %p2_scat_l
p2_scat_l:
  %si2 = phi i64 [ 0, %p2_scat ], [ %si2_1, %p2_scat_b ]
  %sd2 = icmp sge i64 %si2, %bcnt2
  br i1 %sd2, label %p2_sub, label %p2_scat_b
p2_scat_b:
  %soff2 = mul i64 %si2, %rec_sz
  %sp2 = getelementptr inbounds i8, ptr %tsrc2, i64 %soff2
  %sk2 = load i64, ptr %sp2, align 8
  %sb2_s = lshr i64 %sk2, 42
  %sb2 = and i64 %sb2_s, 255
  %sop2 = getelementptr inbounds [256 x i64], ptr %offs2, i64 0, i64 %sb2
  %sidx2 = load i64, ptr %sop2, align 8
  %sidx2_1 = add i64 %sidx2, 1
  store i64 %sidx2_1, ptr %sop2, align 8
  %doff2 = mul i64 %sidx2, %rec_sz
  %dp2 = getelementptr inbounds i8, ptr %bdst2, i64 %doff2
  call void @llvm.memcpy.p0.p0.i64(ptr %dp2, ptr %sp2, i64 %rec_sz, i1 false)
  %si2_1 = add i64 %si2, 1
  br label %p2_scat_l
p2_sub:
  br label %p2_sub_l
p2_sub_l:
  %bj = phi i64 [ 0, %p2_sub ], [ %bj1, %p2_sub_next ]
  %spos = phi i64 [ 0, %p2_sub ], [ %spos1, %p2_sub_next ]
  %sbd = icmp sge i64 %bj, 256
  br i1 %sbd, label %p2_next, label %p2_sub_b
p2_sub_b:
  %sbcp = getelementptr inbounds [256 x i64], ptr %cnts2, i64 0, i64 %bj
  %sbcnt = load i64, ptr %sbcp, align 8
  %sbneed = icmp sgt i64 %sbcnt, 1
  br i1 %sbneed, label %p2_sub_sort, label %p2_sub_next
p2_sub_sort:
  %sboff = mul i64 %spos, %rec_sz
  %sbptr = getelementptr inbounds i8, ptr %bdst2, i64 %sboff
  %sb_tiny = icmp sle i64 %sbcnt, 32
  br i1 %sb_tiny, label %p2_sub_ins, label %p2_sub_heap
p2_sub_ins:
  call void @aot_dd_inssort(ptr %sbptr, i64 %sbcnt, i64 %rec_sz)
  br label %p2_sub_next
p2_sub_heap:
  call void @aot_dd_heapsort(ptr %sbptr, i64 %sbcnt, i64 %rec_sz)
  br label %p2_sub_next
p2_sub_next:
  %spos1 = add i64 %spos, %sbcnt
  %bj1 = add i64 %bj, 1
  br label %p2_sub_l
p2_next:
  %bpos2_1 = add i64 %bpos2, %bcnt2
  %bi2_1 = add i64 %bi2, 1
  br label %p2_loop
done_p2:
  ret ptr %buf

sub_loop_entry:
  br label %sub_loop
sub_loop:
  %bi = phi i64 [ 0, %sub_loop_entry ], [ %bi1, %sub_next ]
  %bpos = phi i64 [ 0, %sub_loop_entry ], [ %bpos1, %sub_next ]
  %bd = icmp sge i64 %bi, 256
  br i1 %bd, label %done, label %sub_body
sub_body:
  %bcp = getelementptr inbounds [256 x i64], ptr %cnts, i64 0, i64 %bi
  %bcnt = load i64, ptr %bcp, align 8
  %bneed = icmp sgt i64 %bcnt, 1
  br i1 %bneed, label %sub_sort, label %sub_next
sub_sort:
  %boff = mul i64 %bpos, %rec_sz
  %bptr = getelementptr inbounds i8, ptr %tmp, i64 %boff
  %b_tiny = icmp sle i64 %bcnt, 32
  br i1 %b_tiny, label %sub_ins, label %sub_heap
sub_ins:
  call void @aot_dd_inssort(ptr %bptr, i64 %bcnt, i64 %rec_sz)
  br label %sub_next
sub_heap:
  call void @aot_dd_heapsort(ptr %bptr, i64 %bcnt, i64 %rec_sz)
  br label %sub_next
sub_next:
  %bpos1 = add i64 %bpos, %bcnt
  %bi1 = add i64 %bi, 1
  br label %sub_loop
done:
  ret ptr %tmp
}

; Parallel worker-stealing level-end O(N + M) external-memory streaming merge across 64 partitions
; Uses constant 128 KB RAM (64 KB read buf + 64 KB write buf) per worker via ping-pong fp_pXX <-> fpB_pXX!
define internal void @aot_worker_dd_merge(ptr %ctrl) {
entry:
  %sb = load i64, ptr @AOT_STATE_BYTES, align 8
  %rec_sz = add i64 %sb, 8
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  %afr = load i32, ptr %p_afr, align 4
  %fra = load ptr, ptr @g_front_a, align 8
  %frb = load ptr, ptr @g_front_b, align 8
  %is_fra = icmp eq i32 %afr, 0
  %next_front = select i1 %is_fra, ptr %frb, ptr %fra

  %ccnts = load ptr, ptr @g_dd_ccnt, align 8
  %fcnts = load ptr, ptr @g_dd_fcnt, align 8
  %facts = load ptr, ptr @g_dd_factive, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  %p_nlen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 5
  %p_tdist = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 8
  %p_ec = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %p_ei = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 14

  ; Persistent per-worker streaming buffers (256 KB read + 256 KB write) + 1024-state merge batch buffer
  ; Allocated ONCE per worker (zero per-epoch mmap/munmap, 4x fewer compressed blocks & atomics!)
  %mbuf_sz = mul i64 1024, %sb
  %sbuf_tot = add i64 524288, %mbuf_sz
  %sbuf0 = load ptr, ptr @g_dd_sbuf_p, align 8
  %has_sbuf = icmp ne ptr %sbuf0, null
  br i1 %has_sbuf, label %sbuf_ok, label %alloc_sbuf
alloc_sbuf:
  %sbuf_new = call ptr @sys_mmap_shared(i64 %sbuf_tot)
  %sb_null = icmp eq ptr %sbuf_new, null
  br i1 %sb_null, label %dd_oom_early, label %store_sbuf
store_sbuf:
  store ptr %sbuf_new, ptr @g_dd_sbuf_p, align 8
  br label %sbuf_ok
dd_oom_early:
  cmpxchg ptr %p_ec, i32 0, i32 152 acq_rel monotonic, align 4
  ret void
sbuf_ok:
  %sbuf = phi ptr [ %sbuf0, %entry ], [ %sbuf_new, %store_sbuf ]
  %ibuf = getelementptr inbounds i8, ptr %sbuf, i64 0
  %obuf = getelementptr inbounds i8, ptr %sbuf, i64 262144
  %mbuf = getelementptr inbounds i8, ptr %sbuf, i64 524288
  %mcnt_p = alloca i64, align 8
  %ldist_p = alloca i64, align 8
  %lnlen_p = alloca i64, align 8
  %ib_pos_p = alloca i64, align 8
  %ib_len_p = alloca i64, align 8
  %ob_pos_p = alloca i64, align 8
  %p_fc_m = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  %fc_m = load i32, ptr %p_fc_m, align 4
  %is_fc_m = icmp ne i32 %fc_m, 0
  br label %ploop

ploop:
  %p = atomicrmw add ptr %p_rcur, i64 1 monotonic, align 8
  %pdone = icmp sge i64 %p, 64
  br i1 %pdone, label %ret_clean, label %pbody

pbody:
  %ec_now = load atomic i32, ptr %p_ec monotonic, align 4
  %has_err = icmp ne i32 %ec_now, 0
  br i1 %has_err, label %ret_clean, label %chk_ccnt

chk_ccnt:
  %cp = getelementptr inbounds i64, ptr %ccnts, i64 %p
  %m = load i64, ptr %cp, align 8
  %no_c = icmp sle i64 %m, 0
  br i1 %no_c, label %ploop, label %do_part

do_part:
  %cfdp = getelementptr inbounds [64 x i32], ptr @g_dd_cfds, i64 0, i64 %p
  %cfd = load i32, ptr %cfdp, align 4
  %ffdp_a = getelementptr inbounds [64 x i32], ptr @g_dd_ffds, i64 0, i64 %p
  %ffd_a = load i32, ptr %ffdp_a, align 4
  %ffdp_b = getelementptr inbounds [64 x i32], ptr @g_dd_ffds_b, i64 0, i64 %p
  %ffd_b = load i32, ptr %ffdp_b, align 4
  %fact_p = getelementptr inbounds i32, ptr %facts, i64 %p
  %fact = load i32, ptr %fact_p, align 4
  %act_is_a = icmp eq i32 %fact, 0
  %old_fd = select i1 %act_is_a, i32 %ffd_a, i32 %ffd_b
  %new_fd = select i1 %act_is_a, i32 %ffd_b, i32 %ffd_a
  %fcp = getelementptr inbounds i64, ptr %fcnts, i64 %p
  %n_old = load i64, ptr %fcp, align 8

  %cbytes = mul i64 %m, %rec_sz
  %cbuf0 = load ptr, ptr @g_dd_cbuf_p, align 8
  %ccap0 = load i64, ptr @g_dd_cbuf_cap, align 8
  %c_ok1 = icmp ne ptr %cbuf0, null
  %c_ok2 = icmp uge i64 %ccap0, %cbytes
  %c_fit = and i1 %c_ok1, %c_ok2
  br i1 %c_fit, label %dd_read_c, label %grow_cbuf
grow_cbuf:
  br i1 %c_ok1, label %unmap_old_cb, label %alloc_new_cb
unmap_old_cb:
  call i32 @sys_munmap(ptr %cbuf0, i64 %ccap0)
  br label %alloc_new_cb
alloc_new_cb:
  %cbuf_new = call ptr @sys_mmap_shared(i64 %cbytes)
  %cb_null = icmp eq ptr %cbuf_new, null
  br i1 %cb_null, label %dd_oom, label %save_cb
save_cb:
  store ptr %cbuf_new, ptr @g_dd_cbuf_p, align 8
  store i64 %cbytes, ptr @g_dd_cbuf_cap, align 8
  br label %dd_read_c
dd_oom:
  cmpxchg ptr %p_ec, i32 0, i32 152 acq_rel monotonic, align 4
  br label %ret_clean
dd_read_c:
  %cbuf = phi ptr [ %cbuf0, %do_part ], [ %cbuf_new, %save_cb ]
  call i64 @sys_lseek(i32 %cfd, i64 0, i32 0)
  call void @aot_read_all(i32 %cfd, ptr %cbuf, i64 %cbytes)
  ; Indirect 16-byte {fp64, byte_off} radix sort (8x smaller than 128B records, zero state-copy for duplicates!)
  %ibytes = shl i64 %m, 4
  %ibuf0 = load ptr, ptr @g_dd_ibuf_p, align 8
  %icap0 = load i64, ptr @g_dd_ibuf_cap, align 8
  %i_ok1 = icmp ne ptr %ibuf0, null
  %i_ok2 = icmp uge i64 %icap0, %ibytes
  %i_fit = and i1 %i_ok1, %i_ok2
  br i1 %i_fit, label %fill_idx_init, label %grow_ibuf
grow_ibuf:
  br i1 %i_ok1, label %unmap_old_ib, label %alloc_new_ib
unmap_old_ib:
  call i32 @sys_munmap(ptr %ibuf0, i64 %icap0)
  br label %alloc_new_ib
alloc_new_ib:
  %ibuf_new = call ptr @sys_mmap_shared(i64 %ibytes)
  %ib_null = icmp eq ptr %ibuf_new, null
  br i1 %ib_null, label %dd_oom, label %save_ib
save_ib:
  store ptr %ibuf_new, ptr @g_dd_ibuf_p, align 8
  store i64 %ibytes, ptr @g_dd_ibuf_cap, align 8
  br label %fill_idx_init
fill_idx_init:
  %ibuf_idx = phi ptr [ %ibuf0, %dd_read_c ], [ %ibuf_new, %save_ib ]
  br label %fill_idx_loop
fill_idx_loop:
  %fi_i = phi i64 [ 0, %fill_idx_init ], [ %fi_i1, %fill_idx_body ]
  %fi_off = phi i64 [ 0, %fill_idx_init ], [ %fi_off1, %fill_idx_body ]
  %fi_d = icmp sge i64 %fi_i, %m
  br i1 %fi_d, label %do_idx_sort, label %fill_idx_body
fill_idx_body:
  %fi_src = getelementptr inbounds i8, ptr %cbuf, i64 %fi_off
  %fi_fp = load i64, ptr %fi_src, align 8
  %fi_ioff = shl i64 %fi_i, 4
  %fi_dp0 = getelementptr inbounds i8, ptr %ibuf_idx, i64 %fi_ioff
  store i64 %fi_fp, ptr %fi_dp0, align 8
  %fi_ioff8 = or i64 %fi_ioff, 8
  %fi_dp1 = getelementptr inbounds i8, ptr %ibuf_idx, i64 %fi_ioff8
  store i64 %fi_off, ptr %fi_dp1, align 8
  %fi_i1 = add i64 %fi_i, 1
  %fi_off1 = add i64 %fi_off, %rec_sz
  br label %fill_idx_loop
do_idx_sort:
  %cbuf_s = call ptr @aot_dd_radix_sort_into(ptr %ibuf_idx, i64 %m, i64 16)

  call i64 @sys_lseek(i32 %old_fd, i64 0, i32 0)
  call i64 @sys_lseek(i32 %new_fd, i64 0, i32 0)
  store i64 0, ptr %ib_pos_p, align 8
  store i64 0, ptr %ib_len_p, align 8
  store i64 0, ptr %ob_pos_p, align 8
  store i64 0, ptr %mcnt_p, align 8
  store i64 0, ptr %ldist_p, align 8
  store i64 0, ptr %lnlen_p, align 8
  %has_old0 = icmp sgt i64 %n_old, 0
  br i1 %has_old0, label %prime_old, label %mloop_entry
prime_old:
  %ofp0 = call i64 @aot_dd_get_uvarint(i32 %old_fd, ptr %ibuf, ptr %ib_pos_p, ptr %ib_len_p)
  br label %mloop_entry
mloop_entry:
  %ofp_init = phi i64 [ %ofp0, %prime_old ], [ 0, %do_idx_sort ]
  %cfp0 = load i64, ptr %cbuf_s, align 8
  br label %mloop

mloop:
  %oi = phi i64 [ 0, %mloop_entry ], [ %oi_n, %m_cont ]
  %cur_ofp = phi i64 [ %ofp_init, %mloop_entry ], [ %cur_ofp_n, %m_cont ]
  %ci = phi i64 [ 0, %mloop_entry ], [ %ci_n, %m_cont ]
  %cur_cfp = phi i64 [ %cfp0, %mloop_entry ], [ %cur_cfp_n, %m_cont ]
  %cur_crec = phi ptr [ %cbuf_s, %mloop_entry ], [ %cur_crec_n, %m_cont ]
  %wi = phi i64 [ 0, %mloop_entry ], [ %wi_n, %m_cont ]
  %prev_out = phi i64 [ 0, %mloop_entry ], [ %prev_out_n, %m_cont ]
  %prev_c = phi i64 [ 0, %mloop_entry ], [ %prev_cn, %m_cont ]
  %o_left = icmp slt i64 %oi, %n_old
  %c_left = icmp slt i64 %ci, %m
  br i1 %c_left, label %m_chk_c, label %m_no_c

m_no_c:
  br i1 %o_left, label %m_tail_old, label %m_done

; Zero-decode raw varint stream tail-copy once all candidates are merged (100% bit-exact!)
m_tail_old:
  %del_tail = sub i64 %cur_ofp, %prev_out
  call void @aot_dd_put_uvarint(i32 %new_fd, ptr %obuf, ptr %ob_pos_p, i64 %del_tail)
  %oi_t1 = add i64 %oi, 1
  %has_more_tail = icmp slt i64 %oi_t1, %n_old
  br i1 %has_more_tail, label %m_tail_copy, label %m_tail_fin
m_tail_copy:
  %ob_tpos = load i64, ptr %ob_pos_p, align 8
  %ob_thas = icmp sgt i64 %ob_tpos, 0
  br i1 %ob_thas, label %m_tail_fl_ob, label %m_tail_ib
m_tail_fl_ob:
  call void @aot_write_all(i32 %new_fd, ptr %obuf, i64 %ob_tpos)
  store i64 0, ptr %ob_pos_p, align 8
  br label %m_tail_ib
m_tail_ib:
  %ib_tp = load i64, ptr %ib_pos_p, align 8
  %ib_tl = load i64, ptr %ib_len_p, align 8
  %ib_trem = sub i64 %ib_tl, %ib_tp
  %ib_thas = icmp sgt i64 %ib_trem, 0
  br i1 %ib_thas, label %m_tail_w_ib, label %m_tail_rd
m_tail_w_ib:
  %ib_tptr = getelementptr inbounds i8, ptr %ibuf, i64 %ib_tp
  call void @aot_write_all(i32 %new_fd, ptr %ib_tptr, i64 %ib_trem)
  br label %m_tail_rd
m_tail_rd:
  %t_nr = call i64 @sys_read(i32 %old_fd, ptr %ibuf, i64 262144)
  %t_eof = icmp sle i64 %t_nr, 0
  br i1 %t_eof, label %m_tail_fin, label %m_tail_wr
m_tail_wr:
  call void @aot_write_all(i32 %new_fd, ptr %ibuf, i64 %t_nr)
  br label %m_tail_rd
m_tail_fin:
  %rem_old_t = sub i64 %n_old, %oi
  %wi_tail = add i64 %wi, %rem_old_t
  br label %m_done

m_chk_c:
  %dup_in_c = icmp eq i64 %cur_cfp, %prev_c
  br i1 %dup_in_c, label %m_skip_c, label %m_cmp_old

m_skip_c:
  %ci_sk = add i64 %ci, 1
  %sk_more = icmp slt i64 %ci_sk, %m
  br i1 %sk_more, label %m_skip_ld, label %m_cont
m_skip_ld:
  %crec_sk = getelementptr inbounds i8, ptr %cur_crec, i64 16
  %cfp_sk = load i64, ptr %crec_sk, align 8
  br label %m_cont

m_cmp_old:
  br i1 %o_left, label %m_both, label %m_take_new

m_both:
  %o_lt = icmp ult i64 %cur_ofp, %cur_cfp
  br i1 %o_lt, label %m_take_old, label %m_chk_eq

m_chk_eq:
  %o_eq = icmp eq i64 %cur_ofp, %cur_cfp
  br i1 %o_eq, label %m_skip_c, label %m_take_new

m_take_old:
  %del_old = sub i64 %cur_ofp, %prev_out
  call void @aot_dd_put_uvarint(i32 %new_fd, ptr %obuf, ptr %ob_pos_p, i64 %del_old)
  %oi_t = add i64 %oi, 1
  %wi_t = add i64 %wi, 1
  %more_old = icmp slt i64 %oi_t, %n_old
  br i1 %more_old, label %next_old_v, label %old_done
next_old_v:
  %d_nxt = call i64 @aot_dd_get_uvarint(i32 %old_fd, ptr %ibuf, ptr %ib_pos_p, ptr %ib_len_p)
  %ofp_nxt = add i64 %cur_ofp, %d_nxt
  br label %old_done
old_done:
  %cur_ofp_t = phi i64 [ %ofp_nxt, %next_old_v ], [ %cur_ofp, %m_take_old ]
  br label %m_cont

m_take_new:
  %del_new = sub i64 %cur_cfp, %prev_out
  call void @aot_dd_put_uvarint(i32 %new_fd, ptr %obuf, ptr %ob_pos_p, i64 %del_new)
  %p_roff_n = getelementptr inbounds i8, ptr %cur_crec, i64 8
  %roff_n = load i64, ptr %p_roff_n, align 8
  %st_off_n = add i64 %roff_n, 8
  %cst = getelementptr inbounds i8, ptr %cbuf, i64 %st_off_n
  %ld0 = load i64, ptr %ldist_p, align 8
  %ld1 = add i64 %ld0, 1
  store i64 %ld1, ptr %ldist_p, align 8
  %inv_rc = call i32 @aot_check_invariants(ptr %cst)
  %inv_ok = icmp eq i32 %inv_rc, 0
  br i1 %inv_ok, label %m_push_fr, label %m_inv_fail

m_inv_fail:
  %ecas = cmpxchg ptr %p_ec, i32 0, i32 12 acq_rel monotonic, align 4
  %ewon = extractvalue { i32, i1 } %ecas, 1
  br i1 %ewon, label %m_st_inv, label %m_done
m_st_inv:
  store atomic i32 %inv_rc, ptr %p_ei release, align 4
  br label %m_done

m_push_fr:
  br i1 %is_fc_m, label %m_fr_comp, label %m_fr_raw
m_fr_comp:
  %ln0 = load i64, ptr %lnlen_p, align 8
  %ln1 = add i64 %ln0, 1
  store i64 %ln1, ptr %lnlen_p, align 8
  %mc0 = load i64, ptr %mcnt_p, align 8
  %mcoff = mul i64 %mc0, %sb
  %mcdst = getelementptr inbounds i8, ptr %mbuf, i64 %mcoff
  call void @llvm.memcpy.p0.p0.i64(ptr %mcdst, ptr %cst, i64 %sb, i1 false)
  %mc1 = add i64 %mc0, 1
  %mfull = icmp sge i64 %mc1, 1024
  br i1 %mfull, label %m_fl_comp, label %m_st_mc
m_fl_comp:
  call void @aot_fr_push_comp_block(ptr %ctrl, ptr %next_front, ptr %mbuf, i64 %mc1, i64 %sb)
  store i64 0, ptr %mcnt_p, align 8
  br label %m_fr_done_step
m_st_mc:
  store i64 %mc1, ptr %mcnt_p, align 8
  br label %m_fr_done_step
m_fr_raw:
  %nl0 = atomicrmw add ptr %p_nlen, i64 1 monotonic, align 8
  %foff = mul i64 %nl0, %sb
  %fend = add i64 %foff, %sb
  %dd_fovf = icmp ugt i64 %fend, 274877906944
  br i1 %dd_fovf, label %m_fr_ovf, label %m_fr_ok
m_fr_ovf:
  cmpxchg ptr %p_ec, i32 0, i32 152 acq_rel monotonic, align 4
  br label %m_done
m_fr_ok:
  %fdst = getelementptr inbounds i8, ptr %next_front, i64 %foff
  call void @llvm.memcpy.p0.p0.i64(ptr %fdst, ptr %cst, i64 %sb, i1 false)
  br label %m_fr_done_step
m_fr_done_step:
  %ci_t = add i64 %ci, 1
  %wi_n2 = add i64 %wi, 1
  %tn_more = icmp slt i64 %ci_t, %m
  br i1 %tn_more, label %m_new_ld, label %m_cont
m_new_ld:
  %crec_t = getelementptr inbounds i8, ptr %cur_crec, i64 16
  %cfp_t = load i64, ptr %crec_t, align 8
  br label %m_cont

m_cont:
  %oi_n = phi i64 [ %oi, %m_skip_c ], [ %oi, %m_skip_ld ], [ %oi_t, %old_done ], [ %oi, %m_fr_done_step ], [ %oi, %m_new_ld ]
  %cur_ofp_n = phi i64 [ %cur_ofp, %m_skip_c ], [ %cur_ofp, %m_skip_ld ], [ %cur_ofp_t, %old_done ], [ %cur_ofp, %m_fr_done_step ], [ %cur_ofp, %m_new_ld ]
  %ci_n = phi i64 [ %ci_sk, %m_skip_c ], [ %ci_sk, %m_skip_ld ], [ %ci, %old_done ], [ %ci_t, %m_fr_done_step ], [ %ci_t, %m_new_ld ]
  %cur_cfp_n = phi i64 [ 0, %m_skip_c ], [ %cfp_sk, %m_skip_ld ], [ %cur_cfp, %old_done ], [ 0, %m_fr_done_step ], [ %cfp_t, %m_new_ld ]
  %cur_crec_n = phi ptr [ %cur_crec, %m_skip_c ], [ %crec_sk, %m_skip_ld ], [ %cur_crec, %old_done ], [ %cur_crec, %m_fr_done_step ], [ %crec_t, %m_new_ld ]
  %wi_n = phi i64 [ %wi, %m_skip_c ], [ %wi, %m_skip_ld ], [ %wi_t, %old_done ], [ %wi_n2, %m_fr_done_step ], [ %wi_n2, %m_new_ld ]
  %prev_out_n = phi i64 [ %prev_out, %m_skip_c ], [ %prev_out, %m_skip_ld ], [ %cur_ofp, %old_done ], [ %cur_cfp, %m_fr_done_step ], [ %cur_cfp, %m_new_ld ]
  %prev_cn = phi i64 [ %prev_c, %m_skip_c ], [ %prev_c, %m_skip_ld ], [ %prev_c, %old_done ], [ %cur_cfp, %m_fr_done_step ], [ %cur_cfp, %m_new_ld ]
  br label %mloop

m_done:
  %final_wi = phi i64 [ %wi, %m_no_c ], [ %wi_tail, %m_tail_fin ], [ %wi, %m_inv_fail ], [ %wi, %m_st_inv ], [ %wi, %m_fr_ovf ]
  %ld_tot = load i64, ptr %ldist_p, align 8
  %has_ldt = icmp sgt i64 %ld_tot, 0
  br i1 %has_ldt, label %fl_ldist, label %chk_lnlen
fl_ldist:
  atomicrmw add ptr %p_tdist, i64 %ld_tot monotonic, align 8
  br label %chk_lnlen
chk_lnlen:
  %ln_tot = load i64, ptr %lnlen_p, align 8
  %has_lnt = icmp sgt i64 %ln_tot, 0
  br i1 %has_lnt, label %fl_lnlen, label %chk_mc_rem
fl_lnlen:
  atomicrmw add ptr %p_nlen, i64 %ln_tot monotonic, align 8
  br label %chk_mc_rem
chk_mc_rem:
  %mc_rem = load i64, ptr %mcnt_p, align 8
  %has_mc_rem = icmp sgt i64 %mc_rem, 0
  br i1 %has_mc_rem, label %m_fl_rem, label %m_chk_ob
m_fl_rem:
  call void @aot_fr_push_comp_block(ptr %ctrl, ptr %next_front, ptr %mbuf, i64 %mc_rem, i64 %sb)
  store i64 0, ptr %mcnt_p, align 8
  br label %m_chk_ob
m_chk_ob:
  %rem_ob = load i64, ptr %ob_pos_p, align 8
  %has_rem_ob = icmp sgt i64 %rem_ob, 0
  br i1 %has_rem_ob, label %fl_ob_rem, label %fin_part
fl_ob_rem:
  call void @aot_write_all(i32 %new_fd, ptr %obuf, i64 %rem_ob)
  br label %fin_part

fin_part:
  store i64 %final_wi, ptr %fcp, align 8
  %fact_new = xor i32 %fact, 1
  store i32 %fact_new, ptr %fact_p, align 4
  %had_old_f = icmp sgt i64 %n_old, 0
  br i1 %had_old_f, label %trunc_old_f, label %trunc_cfd_f
trunc_old_f:
  call i32 @sys_ftruncate(i32 %old_fd, i64 0)
  br label %trunc_cfd_f
trunc_cfd_f:
  call i32 @sys_ftruncate(i32 %cfd, i64 0)
  call i64 @sys_lseek(i32 %cfd, i64 0, i32 0)
  store i64 0, ptr %cp, align 8
  br label %ploop

ret_clean:
  br label %ret_end

ret_end:
  ret void
}

; Wrapper for single-threaded init merge (active_front=0 -> merge into front_a)
define internal void @aot_dd_merge_init_only(ptr %ctrl) {
entry:
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  store i32 1, ptr %p_afr, align 4
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  store i64 0, ptr %p_rcur, align 8
  call void @aot_worker_dd_merge(ptr %ctrl)
  store i32 0, ptr %p_afr, align 4
  ret void
}

; -----------------------------------------------------------------------------
; AOT Checkpoint Save / Load (Item #8): <dir>/irontla_aot_ckpt.bin (80 bytes)
; Layout: [0]=magic(0x49544C41434B5054), [1]=depth, [2]=fp_cap, [3]=fp_mode,
;         [4]=active_fp, [5]=active_front, [6]=cur_len, [7]=total_gen,
;         [8]=total_dist, [9]=state_bytes
; -----------------------------------------------------------------------------
define internal void @aot_ckpt_save(ptr %dir, ptr %ctrl, i64 %depth, i64 %sb) {
entry:
  %pbuf = alloca [512 x i8], align 1
  %dlen = call i64 @rt_strlen(ptr %dir)
  call ptr @rt_memcpy(ptr %pbuf, ptr %dir, i64 %dlen)
  %p2 = getelementptr inbounds i8, ptr %pbuf, i64 %dlen
  call ptr @rt_memcpy(ptr %p2, ptr @.sp_ckpt, i64 22)
  %fd = call i32 @sys_open(ptr %pbuf, i32 1538, i32 420)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %ret_end, label %do_w
do_w:
  %meta = alloca [10 x i64], align 8
  %m0 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 0
  store i64 5283933721912791124, ptr %m0, align 8
  %m1 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 1
  store i64 %depth, ptr %m1, align 8
  %p_fc = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 0
  %fc = load i64, ptr %p_fc, align 8
  %m2 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 2
  store i64 %fc, ptr %m2, align 8
  %p_fm = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 18
  %fm32 = load i32, ptr %p_fm, align 4
  %fm64 = sext i32 %fm32 to i64
  %m3 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 3
  store i64 %fm64, ptr %m3, align 8
  %p_afp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 2
  %afp32 = load i32, ptr %p_afp, align 4
  %afp64 = sext i32 %afp32 to i64
  %m4 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 4
  store i64 %afp64, ptr %m4, align 8
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  %afr32 = load i32, ptr %p_afr, align 4
  %afr64 = sext i32 %afr32 to i64
  %m5 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 5
  store i64 %afr64, ptr %m5, align 8
  %p_cl = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 4
  %cl = load i64, ptr %p_cl, align 8
  %m6 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 6
  store i64 %cl, ptr %m6, align 8
  %p_tg = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 7
  %tg = load i64, ptr %p_tg, align 8
  %m7 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 7
  store i64 %tg, ptr %m7, align 8
  %p_td = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 8
  %td = load i64, ptr %p_td, align 8
  %m8 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 8
  store i64 %td, ptr %m8, align 8
  %m9 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 9
  store i64 %sb, ptr %m9, align 8
  call i64 @sys_write(i32 %fd, ptr %meta, i64 80)
  call i32 @sys_close(i32 %fd)
  br label %ret_end
ret_end:
  ret void
}

define internal i1 @aot_ckpt_load(ptr %dir, ptr %ctrl, ptr %out_depth, i64 %sb) {
entry:
  %pbuf = alloca [512 x i8], align 1
  %dlen = call i64 @rt_strlen(ptr %dir)
  call ptr @rt_memcpy(ptr %pbuf, ptr %dir, i64 %dlen)
  %p2 = getelementptr inbounds i8, ptr %pbuf, i64 %dlen
  call ptr @rt_memcpy(ptr %p2, ptr @.sp_ckpt, i64 22)
  %fd = call i32 @sys_open(ptr %pbuf, i32 0, i32 0)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %ret_f, label %do_r
do_r:
  %meta = alloca [10 x i64], align 8
  %nr = call i64 @sys_read(i32 %fd, ptr %meta, i64 80)
  call i32 @sys_close(i32 %fd)
  %ok_n = icmp eq i64 %nr, 80
  br i1 %ok_n, label %chk_m, label %ret_f
chk_m:
  %m0 = load i64, ptr %meta, align 8
  %ok_m = icmp eq i64 %m0, 5283933721912791124
  %p_m9 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 9
  %m9 = load i64, ptr %p_m9, align 8
  %ok_sb = icmp eq i64 %m9, %sb
  %ok = and i1 %ok_m, %ok_sb
  br i1 %ok, label %restore, label %ret_f
restore:
  %p_m1 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 1
  %dep = load i64, ptr %p_m1, align 8
  store i64 %dep, ptr %out_depth, align 8
  %p_m2 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 2
  %fc = load i64, ptr %p_m2, align 8
  %fmsk = sub i64 %fc, 1
  %p_fc = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 0
  store i64 %fc, ptr %p_fc, align 8
  %p_fm = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 1
  store i64 %fmsk, ptr %p_fm, align 8
  %p_m4 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 4
  %afp64 = load i64, ptr %p_m4, align 8
  %afp32 = trunc i64 %afp64 to i32
  %p_afp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 2
  store i32 %afp32, ptr %p_afp, align 4
  %p_m5 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 5
  %afr64 = load i64, ptr %p_m5, align 8
  %afr32 = trunc i64 %afr64 to i32
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  store i32 %afr32, ptr %p_afr, align 4
  %p_m6 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 6
  %cl = load i64, ptr %p_m6, align 8
  %p_cl = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 4
  store i64 %cl, ptr %p_cl, align 8
  %p_m7 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 7
  %tg = load i64, ptr %p_m7, align 8
  %p_tg = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 7
  store i64 %tg, ptr %p_tg, align 8
  %p_m8 = getelementptr inbounds [10 x i64], ptr %meta, i64 0, i64 8
  %td = load i64, ptr %p_m8, align 8
  %p_td = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 8
  store i64 %td, ptr %p_td, align 8
  ret i1 true
ret_f:
  ret i1 false
}

; -----------------------------------------------------------------------------
; @aot_worker_expand(ptr %ctrl, ptr %lbuf): expand chunks of current frontier
; -----------------------------------------------------------------------------
define internal void @aot_worker_expand(ptr %ctrl, ptr %lbuf) {
entry:
  %ctx = alloca %AotCtx, align 8
  %sb = load i64, ptr @AOT_STATE_BYTES, align 8
  %cfps = alloca [64 x i64], align 16
  %cdms = alloca [64 x i64], align 16
  %csts_bytes = mul i64 64, %sb
  %csts = alloca i8, i64 %csts_bytes, align 16

  %p_afp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 2
  %afp = load i32, ptr %p_afp, align 4
  %fpa = load ptr, ptr @g_fp_a, align 8
  %fpb = load ptr, ptr @g_fp_b, align 8
  %is_fpa = icmp eq i32 %afp, 0
  %fp_tbl = select i1 %is_fpa, ptr %fpa, ptr %fpb

  %p_mask = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 1
  %fp_mask = load i64, ptr %p_mask, align 8

  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  %afr = load i32, ptr %p_afr, align 4
  %fra = load ptr, ptr @g_front_a, align 8
  %frb = load ptr, ptr @g_front_b, align 8
  %is_fra = icmp eq i32 %afr, 0
  %cur_front = select i1 %is_fra, ptr %fra, ptr %frb
  %nxt_front = select i1 %is_fra, ptr %frb, ptr %fra

  %p_clen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 4
  %cur_len = load i64, ptr %p_clen, align 8
  %p_wcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 6
  %p_ec   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %p_cdl  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 17
  %chk_dl = load i32, ptr %p_cdl, align 4

  ; Initialize %ctx
  %c0 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  store ptr %ctrl, ptr %c0, align 8
  %c1 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 1
  store ptr %fp_tbl, ptr %c1, align 8
  %c2 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 2
  store i64 %fp_mask, ptr %c2, align 8
  %c3 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 3
  store ptr %nxt_front, ptr %c3, align 8
  %c4 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 4
  store ptr %lbuf, ptr %c4, align 8
  %c5 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 5
  store i64 0, ptr %c5, align 8
  %c6 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 6
  store i64 0, ptr %c6, align 8
  %c7 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 7
  store i64 0, ptr %c7, align 8
  %c8 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  store i64 %sb, ptr %c8, align 8
  %c9 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 9
  %p_cfp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 18
  %cfp = load i32, ptr %p_cfp, align 4
  %c10 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 10
  store i32 %cfp, ptr %c10, align 4
  %c11 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 11
  store ptr %cfps, ptr %c11, align 8
  %c12 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 12
  store ptr %cdms, ptr %c12, align 8
  %c13 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 13
  store ptr %csts, ptr %c13, align 8
  %c14 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 14
  store i64 0, ptr %c14, align 8
  %c15 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 15
  store i64 -1, ptr %c15, align 8
  %p_shm = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 19
  %shm = load i32, ptr %p_shm, align 4
  %c16 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 16
  store i32 %shm, ptr %c16, align 4
  %is_dd_w = icmp eq i32 %cfp, 4
  %c18 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 18
  %c19 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 19
  br i1 %is_dd_w, label %init_dd_wb, label %no_dd_wb
init_dd_wb:
  %wb0 = load ptr, ptr @g_dd_wbuf_p, align 8
  %has_wb = icmp ne ptr %wb0, null
  br i1 %has_wb, label %use_dd_wb, label %alloc_dd_wb
alloc_dd_wb:
  %wb_new = call ptr @sys_mmap_shared(i64 262144)
  store ptr %wb_new, ptr @g_dd_wbuf_p, align 8
  br label %use_dd_wb
use_dd_wb:
  %wb_use = phi ptr [ %wb0, %init_dd_wb ], [ %wb_new, %alloc_dd_wb ]
  call void @llvm.memset.p0.i64(ptr @g_dd_wlen_p, i8 0, i64 256, i1 false)
  store ptr %wb_use, ptr %c18, align 8
  store ptr @g_dd_wlen_p, ptr %c19, align 8
  br label %load_chunk
no_dd_wb:
  store ptr null, ptr %c18, align 8
  store ptr null, ptr %c19, align 8
  br label %load_chunk
load_chunk:
  %p_chk = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 22
  %chk_sz0 = load i64, ptr %p_chk, align 8
  %chk_ok = icmp sgt i64 %chk_sz0, 0
  %chunk_sz = select i1 %chk_ok, i64 %chk_sz0, i64 256
  %p_cby_w = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 27
  %p_ccap_w = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 28
  %cand_cap_w = load i64, ptr %p_ccap_w, align 8
  %has_ccap_w = icmp sgt i64 %cand_cap_w, 0
  %chk_ccap_w = and i1 %is_dd_w, %has_ccap_w
  %dec_heap_p = alloca ptr, align 8
  store ptr null, ptr %dec_heap_p, align 8
  %dec_hsz_p = alloca i64, align 8
  store i64 0, ptr %dec_hsz_p, align 8
  %p_fc_w = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  %fc_w = load i32, ptr %p_fc_w, align 4
  %is_fc_w = icmp ne i32 %fc_w, 0
  br i1 %is_fc_w, label %comp_init, label %steal_chunk

comp_init:
  %p_cblks = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 24
  %cur_blks = load i64, ptr %p_cblks, align 8
  %ia_w = load ptr, ptr @g_fr_idx_a, align 8
  %ib_w = load ptr, ptr @g_fr_idx_b, align 8
  %cidx_w = select i1 %is_fra, ptr %ia_w, ptr %ib_w
  %dec_sz = mul i64 1024, %sb
  %dec_sbuf = alloca [65536 x i8], align 16
  %dec_big = icmp ugt i64 %dec_sz, 65536
  br i1 %dec_big, label %dec_alloc_h, label %dec_use_s
dec_alloc_h:
  %dec_hp = call ptr @sys_mmap_shared(i64 %dec_sz)
  store ptr %dec_hp, ptr %dec_heap_p, align 8
  store i64 %dec_sz, ptr %dec_hsz_p, align 8
  %dec_hnull = icmp eq ptr %dec_hp, null
  br i1 %dec_hnull, label %dec_oom, label %dec_ready
dec_oom:
  cmpxchg ptr %p_ec, i32 0, i32 152 acq_rel monotonic, align 4
  br label %finish
dec_use_s:
  br label %dec_ready
dec_ready:
  %dec_buf = phi ptr [ %dec_sbuf, %dec_use_s ], [ %dec_hp, %dec_alloc_h ]
  br label %steal_comp

steal_comp:
  %ec_c = load atomic i32, ptr %p_ec monotonic, align 4
  %err_c = icmp ne i32 %ec_c, 0
  br i1 %err_c, label %finish, label %chk_ccap_c
chk_ccap_c:
  br i1 %chk_ccap_w, label %test_ccap_c, label %do_steal_c
test_ccap_c:
  %cby_c = load atomic i64, ptr %p_cby_w monotonic, align 8
  %chit_c = icmp sge i64 %cby_c, %cand_cap_w
  br i1 %chit_c, label %finish, label %do_steal_c
do_steal_c:
  %bid_w = atomicrmw add ptr %p_wcur, i64 1 monotonic, align 8
  %cdone = icmp sge i64 %bid_w, %cur_blks
  br i1 %cdone, label %finish, label %dec_blk
dec_blk:
  %bp_w0 = getelementptr inbounds %FrBlk, ptr %cidx_w, i64 %bid_w, i32 0
  %bp_w1 = getelementptr inbounds %FrBlk, ptr %cidx_w, i64 %bid_w, i32 1
  %bp_w2 = getelementptr inbounds %FrBlk, ptr %cidx_w, i64 %bid_w, i32 2
  %cboff = load i64, ptr %bp_w0, align 8
  %cblen32 = load i32, ptr %bp_w1, align 4
  %cbcnt32 = load i32, ptr %bp_w2, align 4
  %cblen = zext i32 %cblen32 to i64
  %cbcnt = zext i32 %cbcnt32 to i64
  %cbsrc = getelementptr inbounds i8, ptr %cur_front, i64 %cboff
  call void @aot_rle_decode_states(ptr %cbsrc, i64 %cblen, i64 %cbcnt, i64 %sb, ptr %dec_buf)
  br label %cloop
cloop:
  %ci_w = phi i64 [ 0, %dec_blk ], [ %ci_w1, %cnext ]
  %cld = icmp sge i64 %ci_w, %cbcnt
  br i1 %cld, label %steal_comp, label %cexp
cexp:
  store i32 0, ptr %c9, align 4
  %coff_w = mul i64 %ci_w, %sb
  %cst_w = getelementptr inbounds i8, ptr %dec_buf, i64 %coff_w
  call void @aot_expand_state(ptr %cst_w, ptr %ctx)
  %dl_en_c = icmp ne i32 %chk_dl, 0
  br i1 %dl_en_c, label %chk_dl_c, label %cnext
chk_dl_c:
  %hs_c = load i32, ptr %c9, align 4
  %is_dl_c = icmp eq i32 %hs_c, 0
  br i1 %is_dl_c, label %set_dl, label %cnext
cnext:
  %ci_w1 = add i64 %ci_w, 1
  br label %cloop

steal_chunk:
  %ec = load atomic i32, ptr %p_ec monotonic, align 4
  %has_err = icmp ne i32 %ec, 0
  br i1 %has_err, label %finish, label %chk_ccap_r
chk_ccap_r:
  br i1 %chk_ccap_w, label %test_ccap_r, label %do_steal
test_ccap_r:
  %cby_r = load atomic i64, ptr %p_cby_w monotonic, align 8
  %chit_r = icmp sge i64 %cby_r, %cand_cap_w
  br i1 %chit_r, label %finish, label %do_steal

do_steal:
  %start = atomicrmw add ptr %p_wcur, i64 %chunk_sz monotonic, align 8
  %done_all = icmp sge i64 %start, %cur_len
  br i1 %done_all, label %finish, label %calc_end

calc_end:
  %end_raw = add i64 %start, %chunk_sz
  %ovf = icmp sgt i64 %end_raw, %cur_len
  %end = select i1 %ovf, i64 %cur_len, i64 %end_raw
  br label %state_loop

state_loop:
  %idx = phi i64 [ %start, %calc_end ], [ %idx_next, %state_next ]
  %loop_done = icmp sge i64 %idx, %end
  br i1 %loop_done, label %chunk_reclaim, label %expand_one

chunk_reclaim:
  ; Progressive per-chunk madvise(MADV_DONTNEED) on completed interior 4KB pages of cur_front
  ; Cuts simultaneous frontier RAM by ~50% during wide BFS levels (13B+ specs)!
  %b_lo0 = mul i64 %start, %sb
  %b_lo1 = add i64 %b_lo0, 4095
  %p_lo  = and i64 %b_lo1, -4096
  %b_hi0 = mul i64 %end, %sb
  %p_hi  = and i64 %b_hi0, -4096
  %p_len = sub i64 %p_hi, %p_lo
  %do_rc = icmp sge i64 %p_len, 65536
  br i1 %do_rc, label %do_chunk_madv, label %steal_chunk
do_chunk_madv:
  %rc_ptr = getelementptr inbounds i8, ptr %cur_front, i64 %p_lo
  call i32 @sys_madvise_dontneed(ptr %rc_ptr, i64 %p_len)
  br label %steal_chunk

expand_one:
  store i32 0, ptr %c9, align 4
  %off = mul i64 %idx, %sb
  %cur_st = getelementptr inbounds i8, ptr %cur_front, i64 %off
  call void @aot_expand_state(ptr %cur_st, ptr %ctx)
  %dl_en = icmp ne i32 %chk_dl, 0
  br i1 %dl_en, label %chk_dl_hit, label %state_next

chk_dl_hit:
  %hs = load i32, ptr %c9, align 4
  %is_dl = icmp eq i32 %hs, 0
  br i1 %is_dl, label %set_dl, label %state_next

set_dl:
  %dcas = cmpxchg ptr %p_ec, i32 0, i32 11 acq_rel monotonic, align 4
  br label %finish

state_next:
  %idx_next = add i64 %idx, 1
  br label %state_loop

finish:
  call void @aot_bfs_flush(ptr %ctx)
  %lgen = load i64, ptr %c6, align 8
  %ldist = load i64, ptr %c7, align 8
  %p_tgen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 7
  %p_tdist = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 8
  %nz_g = icmp sgt i64 %lgen, 0
  br i1 %nz_g, label %add_g, label %chk_d

add_g:
  atomicrmw add ptr %p_tgen, i64 %lgen monotonic, align 8
  br label %chk_d

chk_d:
  %nz_d = icmp sgt i64 %ldist, 0
  br i1 %nz_d, label %add_d, label %ret_end

add_d:
  atomicrmw add ptr %p_tdist, i64 %ldist monotonic, align 8
  br label %ret_end

ret_end:
  %dhp = load ptr, ptr %dec_heap_p, align 8
  %has_dhp = icmp ne ptr %dhp, null
  br i1 %has_dhp, label %free_dhp, label %real_ret
free_dhp:
  %dhsz = load i64, ptr %dec_hsz_p, align 8
  call i32 @sys_munmap(ptr %dhp, i64 %dhsz)
  br label %real_ret
real_ret:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_worker_rehash(ptr %ctrl): parallel rehash from old fp slab to new fp slab
; -----------------------------------------------------------------------------
define internal void @aot_worker_rehash(ptr %ctrl) {
entry:
  %p_afp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 2
  %afp = load i32, ptr %p_afp, align 4
  %fpa = load ptr, ptr @g_fp_a, align 8
  %fpb = load ptr, ptr @g_fp_b, align 8
  %is_fpa = icmp eq i32 %afp, 0
  ; active_fp has ALREADY been flipped to the NEW table; old is the other slab
  %new_tbl = select i1 %is_fpa, ptr %fpa, ptr %fpb
  %old_tbl = select i1 %is_fpa, ptr %fpb, ptr %fpa

  %p_ocap = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 15
  %old_cap = load i64, ptr %p_ocap, align 8
  %p_mask = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 1
  %new_mask = load i64, ptr %p_mask, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  br label %steal

steal:
  %start = atomicrmw add ptr %p_rcur, i64 4096 monotonic, align 8
  %done = icmp sge i64 %start, %old_cap
  br i1 %done, label %ret_end, label %calc_end

calc_end:
  %end_raw = add i64 %start, 4096
  %ovf = icmp sgt i64 %end_raw, %old_cap
  %end = select i1 %ovf, i64 %old_cap, i64 %end_raw
  br label %loop

loop:
  %i = phi i64 [ %start, %calc_end ], [ %i1, %next_i ]
  %ldone = icmp sge i64 %i, %end
  br i1 %ldone, label %steal, label %body

body:
  %op = getelementptr inbounds i64, ptr %old_tbl, i64 %i
  %fp = load i64, ptr %op, align 8
  %is_z = icmp eq i64 %fp, 0
  br i1 %is_z, label %next_i, label %ins_start

ins_start:
  ; Clear old slot so old_tbl is already zeroed for future reuse!
  store i64 0, ptr %op, align 8
  %s0 = and i64 %fp, %new_mask
  br label %ins_probe

ins_probe:
  %s = phi i64 [ %s0, %ins_start ], [ %sn, %ins_next ]
  %np = getelementptr inbounds i64, ptr %new_tbl, i64 %s
  %nv = load i64, ptr %np, align 8
  %emp = icmp eq i64 %nv, 0
  br i1 %emp, label %ins_cas, label %ins_next

ins_cas:
  %cas = cmpxchg ptr %np, i64 0, i64 %fp monotonic monotonic, align 8
  %ok = extractvalue { i64, i1 } %cas, 1
  br i1 %ok, label %next_i, label %ins_next

ins_next:
  %s1 = add i64 %s, 1
  %sn = and i64 %s1, %new_mask
  br label %ins_probe

next_i:
  %i1 = add i64 %i, 1
  br label %loop

ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_worker_compact_rehash(ptr %ctrl): parallel in-place 8B -> 4B compact
; rehash (cmd=5) when dynamic 64-bit table approaches 50% of host physical RAM!
; -----------------------------------------------------------------------------
define internal void @aot_worker_compact_rehash(ptr %ctrl) {
entry:
  %p_afp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 2
  %afp = load i32, ptr %p_afp, align 4
  %fpa = load ptr, ptr @g_fp_a, align 8
  %fpb = load ptr, ptr @g_fp_b, align 8
  %is_fpa = icmp eq i32 %afp, 0
  %new_tbl = select i1 %is_fpa, ptr %fpa, ptr %fpb
  %old_tbl = select i1 %is_fpa, ptr %fpb, ptr %fpa
  %p_ocap = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 15
  %old_cap = load i64, ptr %p_ocap, align 8
  %p_mask = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 1
  %new_mask = load i64, ptr %p_mask, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  br label %steal
steal:
  %start = atomicrmw add ptr %p_rcur, i64 4096 monotonic, align 8
  %done = icmp sge i64 %start, %old_cap
  br i1 %done, label %ret_end, label %calc_end
calc_end:
  %end_raw = add i64 %start, 4096
  %ovf = icmp sgt i64 %end_raw, %old_cap
  %end = select i1 %ovf, i64 %old_cap, i64 %end_raw
  br label %loop
loop:
  %i = phi i64 [ %start, %calc_end ], [ %i1, %next_i ]
  %ldone = icmp sge i64 %i, %end
  br i1 %ldone, label %steal, label %body
body:
  %op = getelementptr inbounds i64, ptr %old_tbl, i64 %i
  %fp = load i64, ptr %op, align 8
  %is_z = icmp eq i64 %fp, 0
  br i1 %is_z, label %next_i, label %ins_start
ins_start:
  store i64 0, ptr %op, align 8
  %s0 = and i64 %fp, %new_mask
  %hi = lshr i64 %fp, 32
  %t0 = trunc i64 %hi to i32
  %tz = icmp eq i32 %t0, 0
  %tag = select i1 %tz, i32 1, i32 %t0
  br label %ins_probe
ins_probe:
  %s = phi i64 [ %s0, %ins_start ], [ %sn, %ins_next ]
  %pr = phi i32 [ 0, %ins_start ], [ %pr1, %ins_next ]
  %np = getelementptr inbounds i32, ptr %new_tbl, i64 %s
  %nv = load i32, ptr %np, align 4
  %emp = icmp eq i32 %nv, 0
  br i1 %emp, label %ins_cas, label %ins_next_chk
ins_cas:
  %cas = cmpxchg ptr %np, i32 0, i32 %tag monotonic monotonic, align 4
  %ok = extractvalue { i32, i1 } %cas, 1
  br i1 %ok, label %next_i, label %ins_next_chk
ins_next_chk:
  %pr1 = add i32 %pr, 1
  %pr_ovf = icmp uge i32 %pr1, 65536
  br i1 %pr_ovf, label %ins_ovf, label %ins_next
ins_ovf:
  %p_ec_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  cmpxchg ptr %p_ec_c, i32 0, i32 152 acq_rel monotonic, align 4
  br label %ret_end
ins_next:
  %s1 = add i64 %s, 1
  %sn = and i64 %s1, %new_mask
  br label %ins_probe
next_i:
  %i1 = add i64 %i, 1
  br label %loop
ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_child_loop(ptr %ctrl, ptr %lbuf): persistent forked worker loop
; -----------------------------------------------------------------------------
define internal void @aot_child_loop(ptr %ctrl, ptr %lbuf) noreturn {
entry:
  %p_ep   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 9
  %p_cmd  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 10
  %p_done = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 11
  %p_nw   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 12
  %nw     = load i32, ptr %p_nw, align 4
  br label %wait_ep

wait_ep:
  %seen = phi i32 [ 0, %entry ], [ %ep, %signal_done ], [ %ep, %wake_parent ]
  br label %spin_wait

spin_wait:
  %ep = load atomic i32, ptr %p_ep acquire, align 4
  %changed = icmp ne i32 %ep, %seen
  br i1 %changed, label %dispatch, label %do_sleep

do_sleep:
  call i32 @sys_ulock_wait(ptr %p_ep, i32 %seen)
  br label %spin_wait

dispatch:
  %cmd = load atomic i32, ptr %p_cmd acquire, align 4
  %is_exp = icmp eq i32 %cmd, 1
  br i1 %is_exp, label %run_exp, label %chk_reh

run_exp:
  call void @aot_worker_expand(ptr %ctrl, ptr %lbuf)
  br label %signal_done

chk_reh:
  %is_reh = icmp eq i32 %cmd, 2
  br i1 %is_reh, label %run_reh, label %chk_ddm

run_reh:
  call void @aot_worker_rehash(ptr %ctrl)
  br label %signal_done

chk_ddm:
  %is_ddm = icmp eq i32 %cmd, 4
  br i1 %is_ddm, label %run_ddm, label %chk_creh

run_ddm:
  call void @aot_worker_dd_merge(ptr %ctrl)
  br label %signal_done

chk_creh:
  %is_creh = icmp eq i32 %cmd, 5
  br i1 %is_creh, label %run_creh, label %chk_bsort

run_creh:
  call void @aot_worker_compact_rehash(ptr %ctrl)
  br label %signal_done

chk_bsort:
  %is_bsort = icmp eq i32 %cmd, 6
  br i1 %is_bsort, label %run_bsort, label %chk_ging

run_bsort:
  call void @aot_worker_dd_bsort(ptr %ctrl)
  br label %signal_done

chk_ging:
  %is_ging = icmp eq i32 %cmd, 7
  br i1 %is_ging, label %run_ging, label %do_exit

run_ging:
  call void @aot_worker_gpu_ingest(ptr %ctrl)
  br label %signal_done

signal_done:
  %prev = atomicrmw add ptr %p_done, i32 1 acq_rel, align 4
  %now = add i32 %prev, 1
  %all = icmp sge i32 %now, %nw
  br i1 %all, label %wake_parent, label %wait_ep

wake_parent:
  call i32 @sys_ulock_wake_all(ptr %p_done)
  br label %wait_ep

do_exit:
  call void @sys_exit(i32 0)
  unreachable
}

declare void @sys_exit(i32) noreturn

; -----------------------------------------------------------------------------
; @aot_dispatch_epoch(ptr %ctrl, i32 %cmd, ptr %lbuf):
; Parent triggers all workers, runs its own share, waits for barrier.
; -----------------------------------------------------------------------------
define internal void @aot_dispatch_epoch(ptr %ctrl, i32 %cmd, ptr %lbuf) {
entry:
  %p_nw = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 12
  %nw = load i32, ptr %p_nw, align 4
  %is_single = icmp sle i32 %nw, 1
  br i1 %is_single, label %single_run, label %par_start

single_run:
  switch i32 %cmd, label %s_reh [
    i32 1, label %s_exp
    i32 4, label %s_ddm
    i32 5, label %s_creh
    i32 6, label %s_bsort
    i32 7, label %s_ging
  ]
s_exp:
  call void @aot_worker_expand(ptr %ctrl, ptr %lbuf)
  ret void
s_reh:
  call void @aot_worker_rehash(ptr %ctrl)
  ret void
s_ddm:
  call void @aot_worker_dd_merge(ptr %ctrl)
  ret void
s_creh:
  call void @aot_worker_compact_rehash(ptr %ctrl)
  ret void
s_bsort:
  call void @aot_worker_dd_bsort(ptr %ctrl)
  ret void
s_ging:
  call void @aot_worker_gpu_ingest(ptr %ctrl)
  ret void

par_start:
  %p_ep   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 9
  %p_cmd  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 10
  %p_done = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 11
  store atomic i32 0, ptr %p_done release, align 4
  store atomic i32 %cmd, ptr %p_cmd release, align 4
  %ep0 = load i32, ptr %p_ep, align 4
  %ep1 = add i32 %ep0, 1
  store atomic i32 %ep1, ptr %p_ep release, align 4
  call i32 @sys_ulock_wake_all(ptr %p_ep)

  ; Parent participates as worker 0
  switch i32 %cmd, label %p_reh [
    i32 1, label %p_exp
    i32 4, label %p_ddm
    i32 5, label %p_creh
    i32 6, label %p_bsort
    i32 7, label %p_ging
  ]
p_exp:
  call void @aot_worker_expand(ptr %ctrl, ptr %lbuf)
  br label %p_barrier
p_reh:
  call void @aot_worker_rehash(ptr %ctrl)
  br label %p_barrier
p_ddm:
  call void @aot_worker_dd_merge(ptr %ctrl)
  br label %p_barrier
p_creh:
  call void @aot_worker_compact_rehash(ptr %ctrl)
  br label %p_barrier
p_bsort:
  call void @aot_worker_dd_bsort(ptr %ctrl)
  br label %p_barrier
p_ging:
  call void @aot_worker_gpu_ingest(ptr %ctrl)
  br label %p_barrier

p_barrier:
  %prev = atomicrmw add ptr %p_done, i32 1 acq_rel, align 4
  %now = add i32 %prev, 1
  br label %wait_done

wait_done:
  %cur_d = load atomic i32, ptr %p_done acquire, align 4
  %all_done = icmp sge i32 %cur_d, %nw
  br i1 %all_done, label %ret_done, label %sleep_done

sleep_done:
  call i32 @sys_ulock_wait(ptr %p_done, i32 %cur_d)
  br label %wait_done

ret_done:
  ret void
}

; -----------------------------------------------------------------------------
; Hybrid GPU-Expand Co-Processor Client (100% Exact 64-Bit TLA+ on 13B-100B+)
; -----------------------------------------------------------------------------
define internal void @aot_gpu_daemon_start(ptr %mlir_path) noinline {
entry:
  %has_p = icmp ne ptr %mlir_path, null
  br i1 %has_p, label %chk_already, label %ret_end
chk_already:
  %cur_ipc = load ptr, ptr @g_gpu_ipc, align 8
  %already = icmp ne ptr %cur_ipc, null
  br i1 %already, label %ret_end, label %open_ipc
open_ipc:
  %fd = call i32 @sys_open(ptr @.sp_gpu_ipc, i32 1538, i32 420)
  %fbad = icmp slt i32 %fd, 0
  br i1 %fbad, label %ret_end, label %tr_ipc
tr_ipc:
  call i32 @sys_ftruncate(i32 %fd, i64 536870912)
  %ipc = call ptr @sys_mmap_file(i32 %fd, i64 536870912)
  %ibad = icmp eq ptr %ipc, null
  br i1 %ibad, label %fail_close, label %init_hdr
init_hdr:
  call void @llvm.memset.p0.i64(ptr %ipc, i8 0, i64 128, i1 false)
  %ipc_s1_i = getelementptr inbounds i8, ptr %ipc, i64 268435456
  call void @llvm.memset.p0.i64(ptr %ipc_s1_i, i8 0, i64 128, i1 false)
  %pid = call i32 @sys_fork()
  %is_ch = icmp eq i32 %pid, 0
  br i1 %is_ch, label %do_exec, label %do_wait_ready
do_exec:
  %av = alloca [5 x ptr], align 8
  %av0 = getelementptr inbounds [5 x ptr], ptr %av, i64 0, i64 0
  %av1 = getelementptr inbounds [5 x ptr], ptr %av, i64 0, i64 1
  %av2 = getelementptr inbounds [5 x ptr], ptr %av, i64 0, i64 2
  %av3 = getelementptr inbounds [5 x ptr], ptr %av, i64 0, i64 3
  %av4 = getelementptr inbounds [5 x ptr], ptr %av, i64 0, i64 4
  store ptr @.s_gpu_run1, ptr %av0, align 8
  store ptr @.s_gpu_ed, ptr %av1, align 8
  store ptr %mlir_path, ptr %av2, align 8
  store ptr @.sp_gpu_ipc, ptr %av3, align 8
  store ptr null, ptr %av4, align 8
  %envp = call ptr @sys_get_envp()
  call i64 @sys_execve(ptr @.s_gpu_run1, ptr %av, ptr %envp)
  store ptr @.s_gpu_run2, ptr %av0, align 8
  call i64 @sys_execve(ptr @.s_gpu_run2, ptr %av, ptr %envp)
  %h_ack_c = getelementptr inbounds i64, ptr %ipc, i64 9
  store atomic i64 -1, ptr %h_ack_c release, align 8
  call void @sys_exit(i32 127)
  unreachable
do_wait_ready:
  %pbad = icmp slt i32 %pid, 0
  br i1 %pbad, label %fail_unmap, label %wait_loop
wait_loop:
  %h_ack = getelementptr inbounds i64, ptr %ipc, i64 9
  br label %wl
wl:
  %av_r = load atomic i64, ptr %h_ack acquire, align 8
  %is_ok = icmp eq i64 %av_r, 1
  br i1 %is_ok, label %ready_ok, label %wl_chk_f
wl_chk_f:
  %is_fl = icmp slt i64 %av_r, 0
  br i1 %is_fl, label %fail_reap, label %wl
ready_ok:
  store ptr %ipc, ptr @g_gpu_ipc, align 8
  store i32 %fd, ptr @g_gpu_ipc_fd, align 4
  store i32 %pid, ptr @g_gpu_pid, align 4
  store i64 1, ptr @g_gpu_seq, align 8
  store i64 1, ptr @g_gpu_seq1, align 8
  call void @io_write_cstr(i32 2, ptr @.msg_gpu_exp)
  call void @io_flush_all()
  ret void
fail_reap:
  %wst = alloca i32, align 4
  call i32 @sys_wait4(i32 %pid, ptr %wst)
  br label %fail_unmap
fail_unmap:
  call i32 @sys_munmap(ptr %ipc, i64 536870912)
  br label %fail_close
fail_close:
  call i32 @sys_ftruncate(i32 %fd, i64 0)
  call i32 @sys_close(i32 %fd)
  br label %ret_end
ret_end:
  ret void
}

define internal void @aot_gpu_daemon_stop() noinline {
entry:
  %ipc = load ptr, ptr @g_gpu_ipc, align 8
  %has = icmp ne ptr %ipc, null
  br i1 %has, label %do_stop, label %ret_end
do_stop:
  %h_req = getelementptr inbounds i64, ptr %ipc, i64 8
  store atomic i64 -1, ptr %h_req release, align 8
  %pid = load i32, ptr @g_gpu_pid, align 4
  %has_p = icmp sgt i32 %pid, 0
  br i1 %has_p, label %do_wait, label %do_cl
do_wait:
  %wst = alloca i32, align 4
  call i32 @sys_wait4(i32 %pid, ptr %wst)
  br label %do_cl
do_cl:
  call i32 @sys_munmap(ptr %ipc, i64 536870912)
  %fd = load i32, ptr @g_gpu_ipc_fd, align 4
  %has_fd = icmp sge i32 %fd, 0
  br i1 %has_fd, label %cl_fd, label %clr_g
cl_fd:
  call i32 @sys_ftruncate(i32 %fd, i64 0)
  call i32 @sys_close(i32 %fd)
  br label %clr_g
clr_g:
  store ptr null, ptr @g_gpu_ipc, align 8
  store i32 -1, ptr @g_gpu_ipc_fd, align 4
  store i32 0, ptr @g_gpu_pid, align 4
  br label %ret_end
ret_end:
  ret void
}

; 12-core parallel GPU candidate ingestion (epoch = 7):
; Routes GPU-emitted (fp64, state[sb]) records through 8-way RAM hot-cache -> 64-partition cand_p*.bin!
define internal void @aot_worker_gpu_ingest(ptr %ctrl) noinline {
entry:
  %ipc = load ptr, ptr @g_gpu_ipc, align 8
  %has = icmp ne ptr %ipc, null
  br i1 %has, label %prep, label %ret_end
prep:
  %p_gsl = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 30
  %gsl = load i32, ptr %p_gsl, align 4
  %use_s1 = icmp ne i32 %gsl, 0
  %ipc_s1 = getelementptr inbounds i8, ptr %ipc, i64 268435456
  %sbase = select i1 %use_s1, ptr %ipc_s1, ptr %ipc
  %h_outn = getelementptr inbounds i64, ptr %sbase, i64 1
  %out_n = load i64, ptr %h_outn, align 8
  %has_n = icmp sgt i64 %out_n, 0
  br i1 %has_n, label %init_ctx, label %ret_end
init_ctx:
  %sb = load i64, ptr @AOT_STATE_BYTES, align 8
  %rec_sz = add i64 %sb, 8
  %ipc_out = getelementptr inbounds i8, ptr %sbase, i64 67108864
  %fpa = load ptr, ptr @g_fp_a, align 8
  %p_mask = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 21
  %fp_mask = load i64, ptr %p_mask, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16

  %ctx = alloca %AotCtx, align 8
  %c0 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %c1 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 1
  %c2 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 2
  %c8 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %c10 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 10
  %c18 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 18
  %c19 = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 19
  store ptr %ctrl, ptr %c0, align 8
  store ptr %fpa, ptr %c1, align 8
  store i64 %fp_mask, ptr %c2, align 8
  store i64 %sb, ptr %c8, align 8
  store i32 4, ptr %c10, align 4

  %wb0 = load ptr, ptr @g_dd_wbuf_p, align 8
  %has_wb = icmp ne ptr %wb0, null
  br i1 %has_wb, label %use_wb, label %alloc_wb
alloc_wb:
  %wb_new = call ptr @sys_mmap_shared(i64 262144)
  store ptr %wb_new, ptr @g_dd_wbuf_p, align 8
  br label %use_wb
use_wb:
  %wb = phi ptr [ %wb0, %init_ctx ], [ %wb_new, %alloc_wb ]
  call void @llvm.memset.p0.i64(ptr @g_dd_wlen_p, i8 0, i64 256, i1 false)
  store ptr %wb, ptr %c18, align 8
  store ptr @g_dd_wlen_p, ptr %c19, align 8
  br label %steal

steal:
  %st = atomicrmw add ptr %p_rcur, i64 4096 monotonic, align 8
  %sdone = icmp sge i64 %st, %out_n
  br i1 %sdone, label %fl_done, label %calc_e
calc_e:
  %er = add i64 %st, 4096
  %ov = icmp sgt i64 %er, %out_n
  %en = select i1 %ov, i64 %out_n, i64 %er
  br label %iloop
iloop:
  %i = phi i64 [ %st, %calc_e ], [ %i1, %do_emit ]
  %id = icmp sge i64 %i, %en
  br i1 %id, label %steal, label %ibody
ibody:
  ; Software prefetch 16 candidates ahead into 8-way RAM hot-cache
  %ipf = add i64 %i, 16
  %pf_ok = icmp slt i64 %ipf, %en
  br i1 %pf_ok, label %do_pf, label %do_emit
do_pf:
  %pfoff = mul i64 %ipf, %rec_sz
  %pfrec = getelementptr inbounds i8, ptr %ipc_out, i64 %pfoff
  %pffp = load i64, ptr %pfrec, align 8
  %pfsl = and i64 %pffp, %fp_mask
  %pfa = getelementptr inbounds i64, ptr %fpa, i64 %pfsl
  call void @llvm.prefetch.p0(ptr %pfa, i32 0, i32 1, i32 1)
  br label %do_emit
do_emit:
  %roff = mul i64 %i, %rec_sz
  %rec = getelementptr inbounds i8, ptr %ipc_out, i64 %roff
  %fp = load i64, ptr %rec, align 8
  %stptr = getelementptr inbounds i8, ptr %rec, i64 8
  call void @aot_dd_emit_cand(ptr %ctx, i64 %fp, ptr %stptr)
  %i1 = add i64 %i, 1
  br label %iloop
fl_done:
  call void @aot_dd_flush_all_wbufs(ptr %ctx)
  br label %ret_end
ret_end:
  ret void
}

; All-GPU Double-Buffered 131K Async Expand + 12-Core Parallel Ingest!
; Submits next 131,072-state batch to the Metal/Vulkan GPU into nxt_slot, then dispatches
; epoch = 7 across ALL 12 CPU cores to ingest inf_slot's ~1.1M output candidates concurrently!
define internal void @aot_worker_gpu_feeder(ptr %ctrl, ptr %lbuf) noinline {
entry:
  %ipc = load ptr, ptr @g_gpu_ipc, align 8
  %sb = load i64, ptr @AOT_STATE_BYTES, align 8
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  %afr = load i32, ptr %p_afr, align 4
  %fra = load ptr, ptr @g_front_a, align 8
  %frb = load ptr, ptr @g_front_b, align 8
  %is_fra = icmp eq i32 %afr, 0
  %cur_front = select i1 %is_fra, ptr %fra, ptr %frb
  %ia = load ptr, ptr @g_fr_idx_a, align 8
  %ib = load ptr, ptr @g_fr_idx_b, align 8
  %cidx = select i1 %is_fra, ptr %ia, ptr %ib

  %p_clen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 4
  %clen = load i64, ptr %p_clen, align 8
  %p_wcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 6
  %p_tgen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 7
  %p_ec   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %p_ei   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 14
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  %p_fc   = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  %p_cblk = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 24
  %p_cby  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 27
  %p_ccap = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 28
  %p_gsl  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 30
  %fc = load i32, ptr %p_fc, align 4
  %is_fc = icmp ne i32 %fc, 0
  %cblks = load i64, ptr %p_cblk, align 8
  %lim = select i1 %is_fc, i64 %cblks, i64 %clen
  %ccap = load i64, ptr %p_ccap, align 8

  %ipc_s1 = getelementptr inbounds i8, ptr %ipc, i64 268435456
  ; Safe dynamic batch limit: up to 131,072 raw states / 128 compressed blocks, clamped to 64 MiB input slot!
  %max_in_sb = udiv i64 67104768, %sb
  %cap_131k = icmp ugt i64 %max_in_sb, 131072
  %raw_batch = select i1 %cap_131k, i64 131072, i64 %max_in_sb
  %cb_raw0 = lshr i64 %raw_batch, 10
  %cb_z = icmp sle i64 %cb_raw0, 0
  %comp_blks = select i1 %cb_z, i64 1, i64 %cb_raw0
  br label %floop

floop:
  %inf_slot = phi i32 [ -1, %entry ], [ %inf_slot_n, %next_iter ]
  %inf_seq  = phi i64 [ 0,  %entry ], [ %inf_seq_n,  %next_iter ]
  %nxt_slot = phi i32 [ 0,  %entry ], [ %nxt_slot_n, %next_iter ]

  ; Step 1: Fill & submit the next 131K batch into nxt_slot (immediately overlapping with GPU!)
  %ec0 = load atomic i32, ptr %p_ec monotonic, align 4
  %has_e = icmp ne i32 %ec0, 0
  br i1 %has_e, label %no_submit, label %chk_cap
chk_cap:
  %cby = load atomic i64, ptr %p_cby monotonic, align 8
  %has_cap = icmp sgt i64 %ccap, 0
  %cap_hit = icmp sge i64 %cby, %ccap
  %stop_cap = and i1 %has_cap, %cap_hit
  br i1 %stop_cap, label %no_submit, label %steal_batch

steal_batch:
  %use_ns1 = icmp ne i32 %nxt_slot, 0
  %ns_base = select i1 %use_ns1, ptr %ipc_s1, ptr %ipc
  %ns_in   = getelementptr inbounds i8, ptr %ns_base, i64 4096
  br i1 %is_fc, label %steal_comp, label %steal_raw

steal_raw:
  %sr0 = atomicrmw add ptr %p_wcur, i64 %raw_batch monotonic, align 8
  %sr_d = icmp sge i64 %sr0, %lim
  br i1 %sr_d, label %no_submit, label %cp_raw
cp_raw:
  %sr_e0 = add i64 %sr0, %raw_batch
  %sr_ov = icmp sgt i64 %sr_e0, %lim
  %sr_e = select i1 %sr_ov, i64 %lim, i64 %sr_e0
  %bn_r = sub i64 %sr_e, %sr0
  %soff = mul i64 %sr0, %sb
  %sp = getelementptr inbounds i8, ptr %cur_front, i64 %soff
  %cpb = mul i64 %bn_r, %sb
  call void @llvm.memcpy.p0.p0.i64(ptr %ns_in, ptr %sp, i64 %cpb, i1 false)
  br label %submit_gpu

steal_comp:
  %sb0 = atomicrmw add ptr %p_wcur, i64 %comp_blks monotonic, align 8
  %sb_d = icmp sge i64 %sb0, %lim
  br i1 %sb_d, label %no_submit, label %dec_comp
dec_comp:
  %sb_e0 = add i64 %sb0, %comp_blks
  %sb_ov = icmp sgt i64 %sb_e0, %lim
  %sb_e = select i1 %sb_ov, i64 %lim, i64 %sb_e0
  br label %dc_loop
dc_loop:
  %bid = phi i64 [ %sb0, %dec_comp ], [ %bid1, %dc_body ]
  %bc = phi i64 [ 0, %dec_comp ], [ %bc1, %dc_body ]
  %dc_d = icmp sge i64 %bid, %sb_e
  br i1 %dc_d, label %submit_gpu, label %dc_body
dc_body:
  %bp0 = getelementptr inbounds %FrBlk, ptr %cidx, i64 %bid, i32 0
  %bp1 = getelementptr inbounds %FrBlk, ptr %cidx, i64 %bid, i32 1
  %bp2 = getelementptr inbounds %FrBlk, ptr %cidx, i64 %bid, i32 2
  %cboff = load i64, ptr %bp0, align 8
  %cblen32 = load i32, ptr %bp1, align 4
  %cbcnt32 = load i32, ptr %bp2, align 4
  %cblen = zext i32 %cblen32 to i64
  %cbcnt = zext i32 %cbcnt32 to i64
  %cbsrc = getelementptr inbounds i8, ptr %cur_front, i64 %cboff
  %doff = mul i64 %bc, %sb
  %ddst = getelementptr inbounds i8, ptr %ns_in, i64 %doff
  call void @aot_rle_decode_states(ptr %cbsrc, i64 %cblen, i64 %cbcnt, i64 %sb, ptr %ddst)
  %bc1 = add i64 %bc, %cbcnt
  %bid1 = add i64 %bid, 1
  br label %dc_loop

submit_gpu:
  %bn = phi i64 [ %bn_r, %cp_raw ], [ %bc, %dc_loop ]
  %bn_pos = icmp sgt i64 %bn, 0
  br i1 %bn_pos, label %do_disp, label %no_submit
do_disp:
  %ns_nin = getelementptr inbounds i64, ptr %ns_base, i64 0
  %ns_req = getelementptr inbounds i64, ptr %ns_base, i64 8
  store i64 %bn, ptr %ns_nin, align 8
  %seq_p = select i1 %use_ns1, ptr @g_gpu_seq1, ptr @g_gpu_seq
  %seq0 = load i64, ptr %seq_p, align 8
  %seq1 = add i64 %seq0, 1
  store i64 %seq1, ptr %seq_p, align 8
  store atomic i64 %seq1, ptr %ns_req release, align 8
  br label %chk_inflight

no_submit:
  br label %chk_inflight

chk_inflight:
  %did_sub = phi i1  [ true,  %do_disp ], [ false, %no_submit ]
  %sub_seq = phi i64 [ %seq1, %do_disp ], [ 0,     %no_submit ]
  %has_inf = icmp sge i32 %inf_slot, 0
  br i1 %has_inf, label %wait_inf, label %after_ingest

wait_inf:
  %use_is1 = icmp ne i32 %inf_slot, 0
  %is_base = select i1 %use_is1, ptr %ipc_s1, ptr %ipc
  %is_ogen = getelementptr inbounds i64, ptr %is_base, i64 2
  %is_oerr = getelementptr inbounds i64, ptr %is_base, i64 3
  %is_oinv = getelementptr inbounds i64, ptr %is_base, i64 4
  %is_ack  = getelementptr inbounds i64, ptr %is_base, i64 9
  br label %wait_ack
wait_ack:
  %ack = load atomic i64, ptr %is_ack acquire, align 8
  %got = icmp eq i64 %ack, %inf_seq
  br i1 %got, label %got_ack, label %wait_ack
got_ack:
  %oerr = load i64, ptr %is_oerr, align 8
  %has_oe = icmp ne i64 %oerr, 0
  br i1 %has_oe, label %set_oe, label %ing_par
set_oe:
  %oe32 = trunc i64 %oerr to i32
  %oinv = load i64, ptr %is_oinv, align 8
  %oi32 = trunc i64 %oinv to i32
  cmpxchg ptr %p_ec, i32 0, i32 %oe32 acq_rel monotonic, align 4
  store atomic i32 %oi32, ptr %p_ei release, align 4
  br label %after_ingest
ing_par:
  %ogen = load i64, ptr %is_ogen, align 8
  atomicrmw add ptr %p_tgen, i64 %ogen monotonic, align 8
  ; Dispatch ALL 12 CPU cores to ingest inf_slot in parallel (~8 ms) WHILE GPU executes nxt_slot (~14 ms)!
  store i32 %inf_slot, ptr %p_gsl, align 4
  store i64 0, ptr %p_rcur, align 8
  call void @aot_dispatch_epoch(ptr %ctrl, i32 7, ptr %lbuf)
  br label %after_ingest

after_ingest:
  br i1 %did_sub, label %next_iter, label %done_fl

next_iter:
  %inf_slot_n = add i32 %nxt_slot, 0
  %inf_seq_n  = add i64 %sub_seq, 0
  %nxt_slot_n = xor i32 %nxt_slot, 1
  br label %floop

done_fl:
  ret void
}

; -----------------------------------------------------------------------------
; Worker lifecycle helpers (used on startup + rare mid-BFS tier escalations)
; -----------------------------------------------------------------------------
define internal void @aot_spawn_workers(ptr %ctrl, ptr %lbuf, ptr %pids, i32 %nw) noinline {
entry:
  %need_fork = icmp sgt i32 %nw, 1
  br i1 %need_fork, label %fork_loop, label %ret_end
fork_loop:
  %fi = phi i32 [ 1, %entry ], [ %fi1, %fork_parent ]
  %fdone = icmp sge i32 %fi, %nw
  br i1 %fdone, label %ret_end, label %do_fork
do_fork:
  %pid = call i32 @sys_fork()
  %is_child = icmp eq i32 %pid, 0
  br i1 %is_child, label %child_entry, label %fork_parent
child_entry:
  ; Reset per-process lazy scratch pointers so children never alias parent's MAP_SHARED buffers!
  store ptr null, ptr @g_dd_wbuf_p, align 8
  store ptr null, ptr @g_dd_sbuf_p, align 8
  store ptr null, ptr @g_dd_cbuf_p, align 8
  store i64 0, ptr @g_dd_cbuf_cap, align 8
  store ptr null, ptr @g_dd_rtmp_p, align 8
  store i64 0, ptr @g_dd_rtmp_cap, align 8
  store ptr null, ptr @g_dd_ibuf_p, align 8
  store i64 0, ptr @g_dd_ibuf_cap, align 8
  store i64 0, ptr @g_dd_lbytes, align 8
  call void @aot_child_loop(ptr %ctrl, ptr %lbuf)
  unreachable
fork_parent:
  %fi64 = sext i32 %fi to i64
  %pp = getelementptr inbounds [128 x i32], ptr %pids, i64 0, i64 %fi64
  store i32 %pid, ptr %pp, align 4
  %fi1 = add i32 %fi, 1
  br label %fork_loop
ret_end:
  ret void
}

define internal void @aot_stop_workers(ptr %ctrl, ptr %pids, i32 %nw) noinline {
entry:
  %had_fork = icmp sgt i32 %nw, 1
  br i1 %had_fork, label %do_stop, label %ret_end
do_stop:
  %wstat = alloca i32, align 4
  %p_ep  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 9
  %p_cmd = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 10
  store atomic i32 3, ptr %p_cmd release, align 4
  %ep_s = load i32, ptr %p_ep, align 4
  %ep_s1 = add i32 %ep_s, 1
  store atomic i32 %ep_s1, ptr %p_ep release, align 4
  call i32 @sys_ulock_wake_all(ptr %p_ep)
  br label %wait_loop
wait_loop:
  %wi_s = phi i32 [ 1, %do_stop ], [ %wi_s1, %wait_next ]
  %wdone = icmp sge i32 %wi_s, %nw
  br i1 %wdone, label %reset_ep, label %wait_next
wait_next:
  %wi_s64 = sext i32 %wi_s to i64
  %wpp = getelementptr inbounds [128 x i32], ptr %pids, i64 0, i64 %wi_s64
  %wpid = load i32, ptr %wpp, align 4
  call i32 @sys_wait4(i32 %wpid, ptr %wstat)
  %wi_s1 = add i32 %wi_s, 1
  br label %wait_loop
reset_ep:
  store atomic i32 0, ptr %p_ep release, align 4
  br label %ret_end
ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_auto_spill_frontiers(ptr %ctrl, ptr %dir, i64 %clen, i64 %sb, ptr %fd_fra, ptr %fd_frb):
; Migrates anonymous MAP_SHARED frontiers to sparse disk-backed files mid-BFS
; (called while workers are stopped!). Preserves live cur_front[0..clen*sb).
; -----------------------------------------------------------------------------
define internal void @aot_auto_spill_frontiers(ptr %ctrl, ptr %dir, i64 %clen, i64 %sb, ptr %fd_fra, ptr %fd_frb) noinline {
entry:
  %f0 = load i32, ptr %fd_fra, align 4
  %already = icmp sge i32 %f0, 0
  br i1 %already, label %ret_end, label %do_mig

do_mig:
  %old_fra = load ptr, ptr @g_front_a, align 8
  %old_frb = load ptr, ptr @g_front_b, align 8
  %new_fra = call ptr @aot_alloc_slab(ptr %dir, ptr @.sp_fra, i64 274877906944, i32 0, ptr %fd_fra)
  %new_frb = call ptr @aot_alloc_slab(ptr %dir, ptr @.sp_frb, i64 274877906944, i32 0, ptr %fd_frb)
  %ba = icmp eq ptr %new_fra, null
  %bb = icmp eq ptr %new_frb, null
  %bad = or i1 %ba, %bb
  br i1 %bad, label %fail_mig, label %copy_live

fail_mig:
  %fa_ok = icmp ne ptr %new_fra, null
  br i1 %fa_ok, label %clean_fa, label %chk_clean_fb
clean_fa:
  call i32 @sys_munmap(ptr %new_fra, i64 274877906944)
  %fda_c = load i32, ptr %fd_fra, align 4
  call i32 @sys_ftruncate(i32 %fda_c, i64 0)
  call i32 @sys_close(i32 %fda_c)
  store i32 -1, ptr %fd_fra, align 4
  br label %chk_clean_fb
chk_clean_fb:
  %fb_ok = icmp ne ptr %new_frb, null
  br i1 %fb_ok, label %clean_fb, label %ret_end
clean_fb:
  call i32 @sys_munmap(ptr %new_frb, i64 274877906944)
  %fdb_c = load i32, ptr %fd_frb, align 4
  call i32 @sys_ftruncate(i32 %fdb_c, i64 0)
  call i32 @sys_close(i32 %fdb_c)
  store i32 -1, ptr %fd_frb, align 4
  br label %ret_end

copy_live:
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  %afr = load i32, ptr %p_afr, align 4
  %is_a = icmp eq i32 %afr, 0
  %src = select i1 %is_a, ptr %old_fra, ptr %old_frb
  %dst_fdp = select i1 %is_a, ptr %fd_fra, ptr %fd_frb
  %dst_fd = load i32, ptr %dst_fdp, align 4
  %dst_ptr = select i1 %is_a, ptr %new_fra, ptr %new_frb
  %live_bytes = mul i64 %clen, %sb
  ; Auto-enable XOR-RLE compressed frontiers when free disk < 200 GiB (saves 4x-6x disk!)
  %free_d = call i64 @sys_free_disk(ptr %dir)
  %tight_d = icmp slt i64 %free_d, 214748364800
  br i1 %tight_d, label %do_comp_mig, label %do_raw_mig

do_comp_mig:
  %ia_m = call ptr @sys_mmap_shared(i64 268435456)
  %ib_m = call ptr @sys_mmap_shared(i64 268435456)
  %i_bad1 = icmp eq ptr %ia_m, null
  %i_bad2 = icmp eq ptr %ib_m, null
  %i_bad = or i1 %i_bad1, %i_bad2
  br i1 %i_bad, label %do_raw_mig, label %do_comp_mig_ok

do_comp_mig_ok:
  store ptr %ia_m, ptr @g_fr_idx_a, align 8
  store ptr %ib_m, ptr @g_fr_idx_b, align 8
  %p_fc_m2 = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  store i32 1, ptr %p_fc_m2, align 4
  %p_nb_m2 = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 25
  %p_nby_m2 = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 26
  store i64 0, ptr %p_nb_m2, align 8
  store i64 0, ptr %p_nby_m2, align 8
  ; Temporarily flip active_front so aot_fr_push_comp_block writes into cur_idx & dst_ptr!
  %afr_flp = xor i32 %afr, 1
  store i32 %afr_flp, ptr %p_afr, align 4
  br label %cm_loop
cm_loop:
  %cmi = phi i64 [ 0, %do_comp_mig_ok ], [ %cmi_next, %cm_body ]
  %cmd = icmp sge i64 %cmi, %clen
  br i1 %cmd, label %cm_done, label %cm_body
cm_body:
  %cm_rem = sub i64 %clen, %cmi
  %cm_big = icmp sgt i64 %cm_rem, 256
  %cm_cnt = select i1 %cm_big, i64 256, i64 %cm_rem
  %cm_off = mul i64 %cmi, %sb
  %cm_src = getelementptr inbounds i8, ptr %src, i64 %cm_off
  call void @aot_fr_push_comp_block(ptr %ctrl, ptr %dst_ptr, ptr %cm_src, i64 %cm_cnt, i64 %sb)
  %cmi_next = add i64 %cmi, %cm_cnt
  br label %cm_loop
cm_done:
  store i32 %afr, ptr %p_afr, align 4
  %nblks_m = load i64, ptr %p_nb_m2, align 8
  %p_cb_m2 = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 24
  store i64 %nblks_m, ptr %p_cb_m2, align 8
  store i64 0, ptr %p_nb_m2, align 8
  store i64 0, ptr %p_nby_m2, align 8
  call void @io_write_cstr(i32 2, ptr @.msg_auto_cfr)
  br label %swap_ptrs

do_raw_mig:
  %has_live = icmp sgt i64 %live_bytes, 0
  br i1 %has_live, label %do_cp, label %swap_ptrs

do_cp:
  call i64 @sys_lseek(i32 %dst_fd, i64 0, i32 0)
  call void @aot_write_all(i32 %dst_fd, ptr %src, i64 %live_bytes)
  br label %swap_ptrs

swap_ptrs:
  call i32 @sys_munmap(ptr %old_fra, i64 274877906944)
  call i32 @sys_munmap(ptr %old_frb, i64 274877906944)
  store ptr %new_fra, ptr @g_front_a, align 8
  store ptr %new_frb, ptr @g_front_b, align 8
  call void @io_write_cstr(i32 2, ptr @.msg_auto_sp)
  br label %ret_end

ret_end:
  ret void
}

; -----------------------------------------------------------------------------
; @irontla_main(i32 %argc, ptr %argv) -> i32
; -----------------------------------------------------------------------------
define i32 @irontla_main(i32 %argc, ptr %argv) {
entry:
  %t0 = call i64 @sys_time_ms()
  %sb = load i64, ptr @AOT_STATE_BYTES, align 8
  %def_dl = load i32, ptr @AOT_CHECK_DEADLOCK, align 4

  %nw_p = alloca i32, align 4
  %dl_p = alloca i32, align 4
  %md_p = alloca i64, align 8
  %cmp_p = alloca i32, align 4
  %cb_p = alloca i32, align 4
  %fpb_p = alloca i32, align 4
  %shd_p = alloca i32, align 4
  %cmb_p = alloca i32, align 4
  %mram_p = alloca i64, align 8
  %spl_p = alloca ptr, align 8
  %dd_p = alloca ptr, align 8
  %ckp_p = alloca ptr, align 8
  %rcv_p = alloca ptr, align 8
  %ok_p = alloca i1, align 1
  ; Default workers = auto (host CPU count, 1..128) for optimal performance out of the box
  %def_ncpu = call i32 @sys_ncpu()
  %dn1 = icmp slt i32 %def_ncpu, 1
  %dn2 = select i1 %dn1, i32 1, i32 %def_ncpu
  %dn3 = icmp sgt i32 %dn2, 128
  %dn4 = select i1 %dn3, i32 128, i32 %dn2
  store i32 %dn4, ptr %nw_p, align 4
  store i32 %def_dl, ptr %dl_p, align 4
  store i64 0, ptr %md_p, align 8
  store i32 0, ptr %cmp_p, align 4
  store i32 0, ptr %cb_p, align 4
  store i32 0, ptr %fpb_p, align 4
  store i32 0, ptr %shd_p, align 4
  store i32 0, ptr %cmb_p, align 4
  %cfr_p = alloca i32, align 4
  store i32 0, ptr %cfr_p, align 4
  store i64 0, ptr %mram_p, align 8
  store ptr null, ptr %spl_p, align 8
  store ptr null, ptr %dd_p, align 8
  store ptr null, ptr %ckp_p, align 8
  store ptr null, ptr %rcv_p, align 8

  br label %arg_loop

arg_loop:
  %ai = phi i32 [ 1, %entry ], [ %ai_next, %arg_cont ]
  %adone = icmp sge i32 %ai, %argc
  br i1 %adone, label %args_done, label %arg_body

arg_body:
  %ai64 = sext i32 %ai to i64
  %ap = getelementptr inbounds ptr, ptr %argv, i64 %ai64
  %arg = load ptr, ptr %ap, align 8

  %is_w = call i1 @rt_cstreq(ptr %arg, ptr @.fl_workers)
  br i1 %is_w, label %do_w, label %chk_dl

do_w:
  %wi = add i32 %ai, 1
  %w_oob = icmp sge i32 %wi, %argc
  br i1 %w_oob, label %args_done, label %read_w

read_w:
  %wi64 = sext i32 %wi to i64
  %wp = getelementptr inbounds ptr, ptr %argv, i64 %wi64
  %wstr = load ptr, ptr %wp, align 8
  %is_auto = call i1 @rt_cstreq(ptr %wstr, ptr @.fl_auto)
  br i1 %is_auto, label %w_auto, label %w_num

w_auto:
  %ncpu = call i32 @sys_ncpu()
  %c1 = icmp slt i32 %ncpu, 1
  %nc1 = select i1 %c1, i32 1, i32 %ncpu
  %c2 = icmp sgt i32 %nc1, 128
  %nc2 = select i1 %c2, i32 128, i32 %nc1
  store i32 %nc2, ptr %nw_p, align 4
  %ai_w1 = add i32 %ai, 2
  br label %arg_cont

w_num:
  %wlen = call i64 @rt_strlen(ptr %wstr)
  %wn64 = call i64 @str_to_i64(ptr %wstr, i64 %wlen, ptr %ok_p)
  %wn32 = trunc i64 %wn64 to i32
  %wc1 = icmp slt i32 %wn32, 1
  %wn1 = select i1 %wc1, i32 1, i32 %wn32
  %wc2 = icmp sgt i32 %wn1, 128
  %wn2 = select i1 %wc2, i32 128, i32 %wn1
  store i32 %wn2, ptr %nw_p, align 4
  %ai_w2 = add i32 %ai, 2
  br label %arg_cont

chk_dl:
  %is_dl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_deadlock)
  br i1 %is_dl, label %do_dl, label %chk_dep

do_dl:
  store i32 0, ptr %dl_p, align 4
  %ai_dl = add i32 %ai, 1
  br label %arg_cont

chk_dep:
  %is_dep = call i1 @rt_cstreq(ptr %arg, ptr @.fl_depth)
  br i1 %is_dep, label %do_dep, label %chk_cmp

do_dep:
  %di = add i32 %ai, 1
  %d_oob = icmp sge i32 %di, %argc
  br i1 %d_oob, label %args_done, label %read_d

read_d:
  %di64 = sext i32 %di to i64
  %dp = getelementptr inbounds ptr, ptr %argv, i64 %di64
  %dstr = load ptr, ptr %dp, align 8
  %dlen = call i64 @rt_strlen(ptr %dstr)
  %dn = call i64 @str_to_i64(ptr %dstr, i64 %dlen, ptr %ok_p)
  store i64 %dn, ptr %md_p, align 8
  %ai_d = add i32 %ai, 2
  br label %arg_cont

chk_cmp:
  %is_cmp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_compact)
  br i1 %is_cmp, label %do_cmp, label %chk_fpb

do_cmp:
  store i32 1, ptr %cmp_p, align 4
  %ai_cmp = add i32 %ai, 1
  br label %arg_cont

chk_fpb:
  %is_fpb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_fpbits)
  br i1 %is_fpb, label %do_fpb, label %chk_spl

do_fpb:
  %fbi = add i32 %ai, 1
  %fb_oob = icmp sge i32 %fbi, %argc
  br i1 %fb_oob, label %args_done, label %read_fpb

read_fpb:
  %fbi64 = sext i32 %fbi to i64
  %fbp = getelementptr inbounds ptr, ptr %argv, i64 %fbi64
  %fbstr = load ptr, ptr %fbp, align 8
  %fblen = call i64 @rt_strlen(ptr %fbstr)
  %fbn64 = call i64 @str_to_i64(ptr %fbstr, i64 %fblen, ptr %ok_p)
  %fbn32 = trunc i64 %fbn64 to i32
  store i32 %fbn32, ptr %fpb_p, align 4
  %ai_fpb = add i32 %ai, 2
  br label %arg_cont

chk_spl:
  %is_spl = call i1 @rt_cstreq(ptr %arg, ptr @.fl_spill)
  br i1 %is_spl, label %do_spl, label %chk_cbits

do_spl:
  %spi = add i32 %ai, 1
  %sp_oob = icmp sge i32 %spi, %argc
  br i1 %sp_oob, label %args_done, label %read_spl

read_spl:
  %spi64 = sext i32 %spi to i64
  %spp = getelementptr inbounds ptr, ptr %argv, i64 %spi64
  %spstr = load ptr, ptr %spp, align 8
  store ptr %spstr, ptr %spl_p, align 8
  %ai_spl = add i32 %ai, 2
  br label %arg_cont

chk_cbits:
  %is_cb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_cbits)
  br i1 %is_cb, label %do_cb, label %chk_shd

do_cb:
  %cbi = add i32 %ai, 1
  %cb_oob = icmp sge i32 %cbi, %argc
  br i1 %cb_oob, label %args_done, label %read_cb

read_cb:
  %cbi64 = sext i32 %cbi to i64
  %cbp = getelementptr inbounds ptr, ptr %argv, i64 %cbi64
  %cbstr = load ptr, ptr %cbp, align 8
  %cblen = call i64 @rt_strlen(ptr %cbstr)
  %cbn64 = call i64 @str_to_i64(ptr %cbstr, i64 %cblen, ptr %ok_p)
  %cbn32 = trunc i64 %cbn64 to i32
  store i32 %cbn32, ptr %cb_p, align 4
  %ai_cb = add i32 %ai, 2
  br label %arg_cont

chk_shd:
  %is_shd = call i1 @rt_cstreq(ptr %arg, ptr @.fl_shards)
  br i1 %is_shd, label %do_shd, label %chk_cmb

do_shd:
  %shi = add i32 %ai, 1
  %sh_oob = icmp sge i32 %shi, %argc
  br i1 %sh_oob, label %args_done, label %read_shd

read_shd:
  %shi64 = sext i32 %shi to i64
  %shp = getelementptr inbounds ptr, ptr %argv, i64 %shi64
  %shstr = load ptr, ptr %shp, align 8
  %shlen = call i64 @rt_strlen(ptr %shstr)
  %shn64 = call i64 @str_to_i64(ptr %shstr, i64 %shlen, ptr %ok_p)
  %shn32 = trunc i64 %shn64 to i32
  store i32 %shn32, ptr %shd_p, align 4
  %ai_shd = add i32 %ai, 2
  br label %arg_cont

chk_cmb:
  %is_cmb = call i1 @rt_cstreq(ptr %arg, ptr @.fl_cachemb)
  br i1 %is_cmb, label %do_cmb, label %chk_dd

do_cmb:
  %cmi = add i32 %ai, 1
  %cm_oob = icmp sge i32 %cmi, %argc
  br i1 %cm_oob, label %args_done, label %read_cmb

read_cmb:
  %cmi64 = sext i32 %cmi to i64
  %cmp_ptr = getelementptr inbounds ptr, ptr %argv, i64 %cmi64
  %cmstr = load ptr, ptr %cmp_ptr, align 8
  %cmlen = call i64 @rt_strlen(ptr %cmstr)
  %cmn64 = call i64 @str_to_i64(ptr %cmstr, i64 %cmlen, ptr %ok_p)
  %cmn32 = trunc i64 %cmn64 to i32
  store i32 %cmn32, ptr %cmb_p, align 4
  %ai_cmb = add i32 %ai, 2
  br label %arg_cont

chk_dd:
  %is_dd = call i1 @rt_cstreq(ptr %arg, ptr @.fl_dd)
  br i1 %is_dd, label %do_dd, label %chk_ckp

do_dd:
  %ddi = add i32 %ai, 1
  %dd_oob = icmp sge i32 %ddi, %argc
  br i1 %dd_oob, label %args_done, label %read_dd

read_dd:
  %ddi64 = sext i32 %ddi to i64
  %ddp = getelementptr inbounds ptr, ptr %argv, i64 %ddi64
  %ddstr = load ptr, ptr %ddp, align 8
  store ptr %ddstr, ptr %dd_p, align 8
  %ai_dd = add i32 %ai, 2
  br label %arg_cont

chk_ckp:
  %is_ckp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_ckp)
  br i1 %is_ckp, label %do_ckp, label %chk_rcv

do_ckp:
  %cki = add i32 %ai, 1
  %ck_oob = icmp sge i32 %cki, %argc
  br i1 %ck_oob, label %args_done, label %read_ckp

read_ckp:
  %cki64 = sext i32 %cki to i64
  %ckp = getelementptr inbounds ptr, ptr %argv, i64 %cki64
  %ckstr = load ptr, ptr %ckp, align 8
  store ptr %ckstr, ptr %ckp_p, align 8
  %ai_ckp = add i32 %ai, 2
  br label %arg_cont

chk_rcv:
  %is_rcv = call i1 @rt_cstreq(ptr %arg, ptr @.fl_rcv)
  br i1 %is_rcv, label %do_rcv, label %chk_mram

do_rcv:
  %rci = add i32 %ai, 1
  %rc_oob = icmp sge i32 %rci, %argc
  br i1 %rc_oob, label %args_done, label %read_rcv

read_rcv:
  %rci64 = sext i32 %rci to i64
  %rcp = getelementptr inbounds ptr, ptr %argv, i64 %rci64
  %rcstr = load ptr, ptr %rcp, align 8
  store ptr %rcstr, ptr %rcv_p, align 8
  %ai_rcv = add i32 %ai, 2
  br label %arg_cont

chk_mram:
  %is_mram = call i1 @rt_cstreq(ptr %arg, ptr @.fl_mram)
  br i1 %is_mram, label %do_mram, label %chk_cfr

chk_cfr:
  %is_cfr = call i1 @rt_cstreq(ptr %arg, ptr @.fl_cfr)
  br i1 %is_cfr, label %do_cfr, label %chk_gexp

chk_gexp:
  %is_gexp = call i1 @rt_cstreq(ptr %arg, ptr @.fl_gpu_exp)
  br i1 %is_gexp, label %do_gexp, label %arg_skip

do_gexp:
  %gei = add i32 %ai, 1
  %ge_oob = icmp sge i32 %gei, %argc
  br i1 %ge_oob, label %args_done, label %read_gexp
read_gexp:
  %gei64 = sext i32 %gei to i64
  %gep = getelementptr inbounds ptr, ptr %argv, i64 %gei64
  %gestr = load ptr, ptr %gep, align 8
  store ptr %gestr, ptr @g_gpu_mlir, align 8
  %ai_gexp = add i32 %ai, 2
  br label %arg_cont

do_cfr:
  store i32 1, ptr %cfr_p, align 4
  %ai_cfr = add i32 %ai, 1
  br label %arg_cont

do_mram:
  %mri = add i32 %ai, 1
  %mr_oob = icmp sge i32 %mri, %argc
  br i1 %mr_oob, label %args_done, label %read_mram

read_mram:
  %mri64 = sext i32 %mri to i64
  %mrp = getelementptr inbounds ptr, ptr %argv, i64 %mri64
  %mrstr = load ptr, ptr %mrp, align 8
  %mrlen = call i64 @rt_strlen(ptr %mrstr)
  %mrv64 = call i64 @str_to_i64(ptr %mrstr, i64 %mrlen, ptr %ok_p)
  store i64 %mrv64, ptr %mram_p, align 8
  %ai_mram = add i32 %ai, 2
  br label %arg_cont

arg_skip:
  %ai_sk = add i32 %ai, 1
  br label %arg_cont

arg_cont:
  %ai_next = phi i32 [ %ai_w1, %w_auto ], [ %ai_w2, %w_num ], [ %ai_dl, %do_dl ], [ %ai_d, %read_d ], [ %ai_cmp, %do_cmp ], [ %ai_fpb, %read_fpb ], [ %ai_spl, %read_spl ], [ %ai_cb, %read_cb ], [ %ai_shd, %read_shd ], [ %ai_cmb, %read_cmb ], [ %ai_dd, %read_dd ], [ %ai_ckp, %read_ckp ], [ %ai_rcv, %read_rcv ], [ %ai_mram, %read_mram ], [ %ai_cfr, %do_cfr ], [ %ai_gexp, %read_gexp ], [ %ai_sk, %arg_skip ]
  br label %arg_loop

args_done:
  %nw = load i32, ptr %nw_p, align 4
  %chk_dl_v = load i32, ptr %dl_p, align 4
  %max_depth = load i64, ptr %md_p, align 8
  %is_cmp_v = load i32, ptr %cmp_p, align 4
  %cb_raw = load i32, ptr %cb_p, align 4
  %fpb_raw = load i32, ptr %fpb_p, align 4
  %shd_raw = load i32, ptr %shd_p, align 4
  %cmb_raw = load i32, ptr %cmb_p, align 4
  %mram_mb = load i64, ptr %mram_p, align 8
  %spill_raw = load ptr, ptr %spl_p, align 8
  %dd_dir = load ptr, ptr %dd_p, align 8
  %ckpt_dir = load ptr, ptr %ckp_p, align 8
  %rcv_dir = load ptr, ptr %rcv_p, align 8

  ; Auto-adaptive OS-safe RAM budget (reserves 25% of host RAM for OS/GNOME unless --max-ram is set!)
  %total_ram_hw = call i64 @sys_total_ram()
  %has_mram = icmp sgt i64 %mram_mb, 0
  %mram_bytes = shl i64 %mram_mb, 20
  %hw_3 = mul i64 %total_ram_hw, 3
  %hw_75 = lshr i64 %hw_3, 2
  %ram_budget = select i1 %has_mram, i64 %mram_bytes, i64 %hw_75
  %ram_half = lshr i64 %ram_budget, 1
  %front_ram_cap = lshr i64 %ram_budget, 2

  ; If checkpoint/recover dir is given without explicit --spill, use it as spill_dir!
  %has_rcv = icmp ne ptr %rcv_dir, null
  %has_ckp = icmp ne ptr %ckpt_dir, null
  %has_spl0 = icmp ne ptr %spill_raw, null
  %sp_c1 = select i1 %has_spl0, ptr %spill_raw, ptr %ckpt_dir
  %has_spc1 = icmp ne ptr %sp_c1, null
  %spill_dir = select i1 %has_spc1, ptr %sp_c1, ptr %rcv_dir
  %keep_ex = zext i1 %has_rcv to i32

  ; Resolve fp_mode: 4=disk-dedup, 3=24-bit bucket, 2=16-bit, 1=32-bit, 0=64-bit
  %is_dd_mode = icmp ne ptr %dd_dir, null
  %is_24 = icmp eq i32 %cb_raw, 24
  %is_16 = icmp eq i32 %cb_raw, 16
  %is_32 = icmp eq i32 %cb_raw, 32
  %cmp_on = icmp ne i32 %is_cmp_v, 0
  %fm_a = select i1 %cmp_on, i32 1, i32 0
  %fm_b = select i1 %is_32, i32 1, i32 %fm_a
  %fm_c = select i1 %is_16, i32 2, i32 %fm_b
  %fm_d = select i1 %is_24, i32 3, i32 %fm_c
  %fp_mode = select i1 %is_dd_mode, i32 4, i32 %fm_d

  ; Determine slot size in bytes for auto-adaptive fp_bits calculation
  %ssz_a = select i1 %is_16, i64 2, i64 8
  %ssz_b = select i1 %is_24, i64 4, i64 %ssz_a
  %is_fm1 = icmp eq i32 %fp_mode, 1
  %slot_sz_est = select i1 %is_fm1, i64 4, i64 %ssz_b

  ; Auto-compute largest fp_bits (20..35) fitting within 50% of host RAM when --fp-bits omitted
  %fpb_set = icmp sgt i32 %fpb_raw, 0
  br label %auto_fb_loop
auto_fb_loop:
  %afb = phi i32 [ 20, %args_done ], [ %afb1, %auto_fb_step ]
  %afb_done = icmp sge i32 %afb, 35
  br i1 %afb_done, label %auto_fb_end, label %auto_fb_chk
auto_fb_chk:
  %afb1_t = add i32 %afb, 1
  %afb1_64 = zext i32 %afb1_t to i64
  %t_slots = shl i64 1, %afb1_64
  %t_bytes = mul i64 %t_slots, %slot_sz_est
  %fits = icmp ule i64 %t_bytes, %ram_half
  br i1 %fits, label %auto_fb_step, label %auto_fb_end
auto_fb_step:
  %afb1 = add i32 %afb, 1
  br label %auto_fb_loop
auto_fb_end:
  %fpb_auto = phi i32 [ %afb, %auto_fb_loop ], [ %afb, %auto_fb_chk ]
  %fpb_def = select i1 %fpb_set, i32 %fpb_raw, i32 %fpb_auto
  %fpb_lo = icmp slt i32 %fpb_def, 20
  %fpb_c1 = select i1 %fpb_lo, i32 20, i32 %fpb_def
  %fpb_hi = icmp sgt i32 %fpb_c1, 36
  %fpb_use = select i1 %fpb_hi, i32 36, i32 %fpb_c1
  %fpb_u64 = zext i32 %fpb_use to i64

  %is_fixed_mode = icmp ne i32 %fp_mode, 0
  %fixed_fp = or i1 %is_fixed_mode, %fpb_set

  ; Auto-adaptive sharding (Item #10): when fixed/compact on multi-core (nw >= 8) and
  ; --shards omitted (shd_raw == 0), automatically pick min(16, pow2(nw)) shards!
  %sh_can = xor i1 %is_dd_mode, true
  %sh_allow = and i1 %fixed_fp, %sh_can
  %sh_not_set = icmp sle i32 %shd_raw, 0
  %nw_multi = icmp sge i32 %nw, 8
  %auto_sh = and i1 %sh_not_set, %nw_multi
  %sh_cap16 = icmp sgt i32 %nw, 16
  %nw_c16 = select i1 %sh_cap16, i32 16, i32 %nw
  %shd_target = select i1 %auto_sh, i32 %nw_c16, i32 %shd_raw
  %sh_g1 = icmp sgt i32 %shd_target, 1
  %use_sh = and i1 %sh_allow, %sh_g1
  br label %sh_pow_loop
sh_pow_loop:
  %sp_v = phi i32 [ 1, %auto_fb_end ], [ %sp_v2, %sh_pow_step ]
  %sp_n = shl i32 %sp_v, 1
  %sp_ok1 = icmp sle i32 %sp_n, %shd_target
  %sp_ok2 = icmp sle i32 %sp_n, 64
  %sp_go = and i1 %sp_ok1, %sp_ok2
  br i1 %sp_go, label %sh_pow_step, label %sh_pow_done
sh_pow_step:
  %sp_v2 = shl i32 %sp_v, 1
  br label %sh_pow_loop
sh_pow_done:
  %num_shards = select i1 %use_sh, i32 %sp_v, i32 1
  %shard_mask = sub i32 %num_shards, 1
  %nsh64 = zext i32 %num_shards to i64

  %fd_fpa = alloca i32, align 4
  %fd_fpb = alloca i32, align 4
  %fd_fra = alloca i32, align 4
  %fd_frb = alloca i32, align 4
  store i32 -1, ptr %fd_fpa, align 4
  store i32 -1, ptr %fd_fpb, align 4
  store i32 -1, ptr %fd_fra, align 4
  store i32 -1, ptr %fd_frb, align 4

  %ctrl = call ptr @sys_mmap_shared(i64 4096)
  br i1 %is_dd_mode, label %alloc_dd_fp, label %chk_alloc_fixed

alloc_dd_fp:
  ; 100B+ external disk dedup: open 64 sequential partition files + allocate RAM hot cache
  %dd_ok = call i1 @aot_dd_open_parts(ptr %dd_dir)
  br i1 %dd_ok, label %alloc_dd_hc, label %oom_err
alloc_dd_hc:
  %dd_lks = call ptr @sys_mmap_shared(i64 4096)
  %dd_ccs = call ptr @sys_mmap_shared(i64 4096)
  %dd_fcs = call ptr @sys_mmap_shared(i64 4096)
  %dd_fac = call ptr @sys_mmap_shared(i64 4096)
  store ptr %dd_lks, ptr @g_dd_locks, align 8
  store ptr %dd_ccs, ptr @g_dd_ccnt, align 8
  store ptr %dd_fcs, ptr @g_dd_fcnt, align 8
  store ptr %dd_fac, ptr @g_dd_factive, align 8
  ; Hot cache size: --cache-mb or auto clamp(ram_budget/8, 8MB, 256MB)
  %hc_mb_set = icmp sgt i32 %cmb_raw, 0
  %rb_mb = lshr i64 %ram_budget, 20
  %rb_hc0 = lshr i64 %rb_mb, 3
  %rb_hc1 = icmp slt i64 %rb_hc0, 8
  %rb_hc2 = select i1 %rb_hc1, i64 8, i64 %rb_hc0
  %rb_hc3 = icmp sgt i64 %rb_hc2, 256
  %rb_hc4 = select i1 %rb_hc3, i64 256, i64 %rb_hc2
  %auto_hc_mb = trunc i64 %rb_hc4 to i32
  %hc_mb = select i1 %hc_mb_set, i32 %cmb_raw, i32 %auto_hc_mb
  %hc_mb64 = zext i32 %hc_mb to i64
  %hc_bytes_raw = shl i64 %hc_mb64, 20
  %hc_ents_raw = lshr i64 %hc_bytes_raw, 3
  br label %hc_pow_loop
hc_pow_loop:
  %hc_cap = phi i64 [ 1048576, %alloc_dd_hc ], [ %hc_cap2, %hc_pow_step ]
  %hc_next = shl i64 %hc_cap, 1
  %hc_ok = icmp ule i64 %hc_next, %hc_ents_raw
  br i1 %hc_ok, label %hc_pow_step, label %hc_pow_done
hc_pow_step:
  %hc_cap2 = shl i64 %hc_cap, 1
  br label %hc_pow_loop
hc_pow_done:
  %hc_bytes = shl i64 %hc_cap, 3
  %fpa_dd = call ptr @sys_mmap_shared(i64 %hc_bytes)
  br label %alloc_frontiers

chk_alloc_fixed:
  br i1 %fixed_fp, label %alloc_fixed_fp, label %alloc_dyn_fp

alloc_fixed_fp:
  %fcap_tot = shl i64 1, %fpb_u64
  ; For 24-bit cache-line bucketed mode (fp_mode=3): 20 slots per 64B bucket -> num_buckets = fcap_tot / 16 (power of 2!)
  %is_m3 = icmp eq i32 %fp_mode, 3
  %is_m2 = icmp eq i32 %fp_mode, 2
  %is_m1 = icmp eq i32 %fp_mode, 1
  %nbk_tot = lshr i64 %fcap_tot, 4
  %eff_cap_tot = select i1 %is_m3, i64 %nbk_tot, i64 %fcap_tot
  %eff_cap_sh = udiv i64 %eff_cap_tot, %nsh64
  %es1 = select i1 %is_m1, i64 4, i64 8
  %es2 = select i1 %is_m2, i64 2, i64 %es1
  %entry_bytes = select i1 %is_m3, i64 64, i64 %es2
  %shard_bytes = mul i64 %eff_cap_sh, %entry_bytes
  %is_multi_sh = icmp sgt i32 %num_shards, 1
  br i1 %is_multi_sh, label %alloc_shards, label %alloc_single_fix

alloc_shards:
  br label %ash_loop
ash_loop:
  %asi = phi i64 [ 0, %alloc_shards ], [ %asi1, %ash_ok ]
  %asd = icmp sge i64 %asi, %nsh64
  br i1 %asd, label %ash_done, label %ash_body
ash_body:
  %sh_ptr = call ptr @sys_mmap_shared(i64 %shard_bytes)
  %sh_bad = icmp eq ptr %sh_ptr, null
  br i1 %sh_bad, label %oom_err, label %ash_ok
ash_ok:
  call i32 @sys_madvise_hugepage(ptr %sh_ptr, i64 %shard_bytes)
  %sh_slot = getelementptr inbounds [64 x ptr], ptr @g_fp_shards, i64 0, i64 %asi
  store ptr %sh_ptr, ptr %sh_slot, align 8
  %asi1 = add i64 %asi, 1
  br label %ash_loop
ash_done:
  %fpa_sh0 = load ptr, ptr @g_fp_shards, align 8
  br label %alloc_frontiers

alloc_single_fix:
  ; Keep fp_a in RAM when it fits under ram_half (and not checkpoint/recover) for 100% RAM probe speed!
  %fp_fits_ram = icmp ule i64 %shard_bytes, %ram_half
  %no_ckp_rcv = or i1 %has_ckp, %has_rcv
  %fp_sp_dir = select i1 %no_ckp_rcv, ptr %spill_dir, ptr null
  %fp_sp_use = select i1 %fp_fits_ram, ptr %fp_sp_dir, ptr %spill_dir
  %fpa_fix = call ptr @aot_alloc_slab(ptr %fp_sp_use, ptr @.sp_fpa, i64 %shard_bytes, i32 %keep_ex, ptr %fd_fpa)
  br label %alloc_frontiers

alloc_dyn_fp:
  ; Dynamic 64-bit mode: keep fp_a/fp_b in anonymous RAM (unless checkpoint/recover) for 100% RAM probe speed!
  ; (--spill backs the sequential frontiers fr_a/fr_b on NVMe!)
  %dyn_ckp_rcv = or i1 %has_ckp, %has_rcv
  %dyn_fp_dir = select i1 %dyn_ckp_rcv, ptr %spill_dir, ptr null
  %fpa_dyn = call ptr @aot_alloc_slab(ptr %dyn_fp_dir, ptr @.sp_fpa, i64 137438953472, i32 %keep_ex, ptr %fd_fpa)
  %fpb_dyn = call ptr @aot_alloc_slab(ptr %dyn_fp_dir, ptr @.sp_fpb, i64 137438953472, i32 %keep_ex, ptr %fd_fpb)
  br label %alloc_frontiers

alloc_frontiers:
  %init_cap = phi i64 [ %hc_cap, %hc_pow_done ], [ %eff_cap_sh, %ash_done ], [ %eff_cap_sh, %alloc_single_fix ], [ 1048576, %alloc_dyn_fp ]
  %fpa = phi ptr [ %fpa_dd, %hc_pow_done ], [ %fpa_sh0, %ash_done ], [ %fpa_fix, %alloc_single_fix ], [ %fpa_dyn, %alloc_dyn_fp ]
  %fpb = phi ptr [ null, %hc_pow_done ], [ null, %ash_done ], [ null, %alloc_single_fix ], [ %fpb_dyn, %alloc_dyn_fp ]
  %fpb_nn = icmp ne ptr %fpb, null
  %ok2 = select i1 %fixed_fp, i1 true, i1 %fpb_nn

  %fra = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_fra, i64 274877906944, i32 %keep_ex, ptr %fd_fra)
  %frb = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_frb, i64 274877906944, i32 %keep_ex, ptr %fd_frb)

  %ok0 = icmp ne ptr %ctrl, null
  %ok1 = icmp ne ptr %fpa, null
  %ok3 = icmp ne ptr %fra, null
  %ok4 = icmp ne ptr %frb, null
  %a01 = and i1 %ok0, %ok1
  %a23 = and i1 %ok2, %ok3
  %a03 = and i1 %a01, %a23
  %all_ok = and i1 %a03, %ok4
  br i1 %all_ok, label %init_ctrl, label %oom_err

oom_err:
  call void @io_write_cstr(i32 2, ptr @.msg_oom)
  ret i32 10

init_ctrl:
  store ptr %ctrl, ptr @g_ctrl, align 8
  store ptr %fpa, ptr @g_fp_a, align 8
  store ptr %fpb, ptr @g_fp_b, align 8
  store ptr %fra, ptr @g_front_a, align 8
  store ptr %frb, ptr @g_front_b, align 8

  %init_mask = sub i64 %init_cap, 1
  %p_fcap = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 0
  store i64 %init_cap, ptr %p_fcap, align 8
  %p_fmsk = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 1
  store i64 %init_mask, ptr %p_fmsk, align 8
  %p_afp = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 2
  store i32 0, ptr %p_afp, align 4
  %p_afr = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 3
  store i32 0, ptr %p_afr, align 4
  %p_nw_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 12
  store i32 %nw, ptr %p_nw_c, align 4
  %p_cdl_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 17
  store i32 %chk_dl_v, ptr %p_cdl_c, align 4
  %p_cfp_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 18
  store i32 %fp_mode, ptr %p_cfp_c, align 4
  %p_shm_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 19
  store i32 %shard_mask, ptr %p_shm_c, align 4
  %cfr_req = load i32, ptr %cfr_p, align 4
  %want_cfr0 = icmp ne i32 %cfr_req, 0
  %no_rcv0 = xor i1 %has_rcv, true
  %want_cfr = and i1 %want_cfr0, %no_rcv0
  br i1 %want_cfr, label %init_cfr_alloc, label %after_cfr_init

init_cfr_alloc:
  %ia_st = call ptr @sys_mmap_shared(i64 268435456)
  %ib_st = call ptr @sys_mmap_shared(i64 268435456)
  %ia_b = icmp eq ptr %ia_st, null
  %ib_b = icmp eq ptr %ib_st, null
  %iab_b = or i1 %ia_b, %ib_b
  br i1 %iab_b, label %after_cfr_init, label %init_cfr_ok

init_cfr_ok:
  store ptr %ia_st, ptr @g_fr_idx_a, align 8
  store ptr %ib_st, ptr @g_fr_idx_b, align 8
  %p_fc_st = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  store i32 1, ptr %p_fc_st, align 4
  br label %after_cfr_init

after_cfr_init:

  ; Worker-local 256-state batch buffer (allocated once; inherited as private pages by children)
  %lbuf_bytes = mul i64 256, %sb
  %lbuf = alloca i8, i64 %lbuf_bytes, align 16
  %p_tgen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 7
  %p_tdist = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 8
  %p_nlen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 5
  %p_clen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 4
  %p_ec = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %start_depth_p = alloca i64, align 8
  store i64 1, ptr %start_depth_p, align 8

  ; If --recover-dir is set, try restoring checkpoint metadata & skip @aot_emit_init!
  br i1 %has_rcv, label %try_recover, label %do_init_states

try_recover:
  %rcv_ok = call i1 @aot_ckpt_load(ptr %rcv_dir, ptr %ctrl, ptr %start_depth_p, i64 %sb)
  br i1 %rcv_ok, label %spawn_workers, label %do_init_states

do_init_states:
  %icfps = alloca [64 x i64], align 16
  %icdms = alloca [64 x i64], align 16
  %icsts_b = mul i64 64, %sb
  %icsts = alloca i8, i64 %icsts_b, align 16
  %idd_wb = call ptr @sys_mmap_shared(i64 262144)
  %idd_wl = alloca [64 x i32], align 16
  call void @llvm.memset.p0.i64(ptr %idd_wl, i8 0, i64 256, i1 false)
  %init_ctx = alloca %AotCtx, align 8
  %ic0 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 0
  store ptr %ctrl, ptr %ic0, align 8
  %ic1 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 1
  store ptr %fpa, ptr %ic1, align 8
  %ic2 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 2
  store i64 %init_mask, ptr %ic2, align 8
  %ic3 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 3
  store ptr %fra, ptr %ic3, align 8
  %ic4 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 4
  store ptr %lbuf, ptr %ic4, align 8
  %ic5 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 5
  store i64 0, ptr %ic5, align 8
  %ic6 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 6
  store i64 0, ptr %ic6, align 8
  %ic7 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 7
  store i64 0, ptr %ic7, align 8
  %ic8 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 8
  store i64 %sb, ptr %ic8, align 8
  %ic10 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 10
  store i32 %fp_mode, ptr %ic10, align 4
  %ic11 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 11
  store ptr %icfps, ptr %ic11, align 8
  %ic12 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 12
  store ptr %icdms, ptr %ic12, align 8
  %ic13 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 13
  store ptr %icsts, ptr %ic13, align 8
  %ic14 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 14
  store i64 0, ptr %ic14, align 8
  %ic15 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 15
  store i64 -1, ptr %ic15, align 8
  %ic16 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 16
  store i32 %shard_mask, ptr %ic16, align 4
  %ic18_v = select i1 %is_dd_mode, ptr %idd_wb, ptr null
  %ic19_v = select i1 %is_dd_mode, ptr %idd_wl, ptr null
  %ic18 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 18
  store ptr %ic18_v, ptr %ic18, align 8
  %ic19 = getelementptr inbounds %AotCtx, ptr %init_ctx, i32 0, i32 19
  store ptr %ic19_v, ptr %ic19, align 8

  ; If fr_comp=1 (and not dd_mode), flip active_front=1 during init_ctx so block index writes to g_fr_idx_a!
  %p_fc_in = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  %fc_in = load i32, ptr %p_fc_in, align 4
  %fc_in_on = icmp ne i32 %fc_in, 0
  %not_dd_in = xor i1 %is_dd_mode, true
  %flip_in = and i1 %fc_in_on, %not_dd_in
  br i1 %flip_in, label %set_afr_init1, label %run_emit_init
set_afr_init1:
  store i32 1, ptr %p_afr, align 4
  br label %run_emit_init
run_emit_init:
  call void @aot_emit_init(ptr %init_ctx)
  call void @aot_bfs_flush(ptr %init_ctx)
  call i32 @sys_munmap(ptr %idd_wb, i64 262144)
  store i32 0, ptr %p_afr, align 4

  %init_gen = load i64, ptr %ic6, align 8
  %init_dist = load i64, ptr %ic7, align 8
  store i64 %init_gen, ptr %p_tgen, align 8
  store i64 %init_dist, ptr %p_tdist, align 8
  br i1 %is_dd_mode, label %dd_merge_init, label %init_finish

dd_merge_init:
  call void @aot_dd_merge_init_only(ptr %ctrl)
  br label %init_finish

init_finish:
  %init_nlen = load i64, ptr %p_nlen, align 8
  store i64 %init_nlen, ptr %p_clen, align 8
  store i64 0, ptr %p_nlen, align 8
  %p_cblk_in = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 24
  %p_nblk_in = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 25
  %p_nby_in  = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 26
  %nblk_in = load i64, ptr %p_nblk_in, align 8
  store i64 %nblk_in, ptr %p_cblk_in, align 8
  store i64 0, ptr %p_nblk_in, align 8
  store i64 0, ptr %p_nby_in, align 8

  ; Check if initial state violated invariant
  %ec0 = load i32, ptr %p_ec, align 4
  %err0 = icmp ne i32 %ec0, 0
  br i1 %err0, label %report_only, label %spawn_workers

spawn_workers:
  br i1 %is_dd_mode, label %start_gexp_init, label %do_spawn_w
start_gexp_init:
  %gm_init = load ptr, ptr @g_gpu_mlir, align 8
  call void @aot_gpu_daemon_start(ptr %gm_init)
  br label %do_spawn_w
do_spawn_w:
  %pids = alloca [128 x i32], align 4
  call void @aot_spawn_workers(ptr %ctrl, ptr %lbuf, ptr %pids, i32 %nw)
  br label %bfs_start

bfs_start:
  %last_prog_p = alloca i64, align 8
  %punched_p = alloca i64, align 8
  store i64 %t0, ptr %last_prog_p, align 8
  store i64 0, ptr %punched_p, align 8
  %sdep = load i64, ptr %start_depth_p, align 8
  br label %bfs_level

bfs_level:
  %depth = phi i64 [ %sdep, %bfs_start ], [ %depth_next, %level_done_prog ]
  %clen = load i64, ptr %p_clen, align 8
  %empty_q = icmp sle i64 %clen, 0
  br i1 %empty_q, label %bfs_done, label %chk_depth

chk_depth:
  %has_md = icmp sgt i64 %max_depth, 0
  %hit_md = icmp sge i64 %depth, %max_depth
  %stop_md = and i1 %has_md, %hit_md
  br i1 %stop_md, label %bfs_done, label %chk_auto_spill_fr

chk_auto_spill_fr:
  ; Auto-spill BFS frontiers to disk if anonymous frontier estimate exceeds front_ram_cap (25% of RAM budget)
  %fr_fd_now = load i32, ptr %fd_fra, align 4
  %fr_is_anon = icmp slt i32 %fr_fd_now, 0
  %est_fr_b = mul i64 %clen, %sb
  %est_fr_4 = shl i64 %est_fr_b, 2
  %fr_over = icmp ugt i64 %est_fr_4, %front_ram_cap
  %do_auto_sp = and i1 %fr_is_anon, %fr_over
  br i1 %do_auto_sp, label %do_auto_spill_fr, label %chk_grow_fp

do_auto_spill_fr:
  call void @aot_stop_workers(ptr %ctrl, ptr %pids, i32 %nw)
  %as_dir = call ptr @aot_pick_spill_dir(ptr %spill_dir)
  call void @aot_auto_spill_frontiers(ptr %ctrl, ptr %as_dir, i64 %clen, i64 %sb, ptr %fd_fra, ptr %fd_frb)
  call void @aot_spawn_workers(ptr %ctrl, ptr %lbuf, ptr %pids, i32 %nw)
  br label %chk_grow_fp

chk_grow_fp:
  ; Fixed pre-sized or already-compacted/disk-dedup fp table never rehashes
  %cur_fm = load i32, ptr %p_cfp_c, align 4
  %not_dyn = icmp ne i32 %cur_fm, 0
  %no_rehash = or i1 %fixed_fp, %not_dyn
  br i1 %no_rehash, label %run_level, label %chk_grow_dyn

chk_grow_dyn:
  ; Grow fp table if distinct + clen*4 > fp_cap * 5 / 8 (up to 2^34 = 17.18B slots = 128 GiB)
  %tdist_now = load i64, ptr %p_tdist, align 8
  %fcap_now = load i64, ptr %p_fcap, align 8
  %can_grow = icmp slt i64 %fcap_now, 17179869184
  br i1 %can_grow, label %chk_thresh, label %run_level

chk_thresh:
  %f5 = mul i64 %fcap_now, 5
  %thresh = lshr i64 %f5, 3
  %clen4 = shl i64 %clen, 2
  %est = add i64 %tdist_now, %clen4
  %need_grow = icmp sgt i64 %est, %thresh
  br i1 %need_grow, label %do_grow, label %run_level

do_grow:
  %new_cap = shl i64 %fcap_now, 1
  %new_mask = sub i64 %new_cap, 1
  %new_bytes8 = shl i64 %new_cap, 3
  ; Trigger auto-escalation when new 8B table >= ram_half (50% of safe RAM budget)!
  %over_ram = icmp uge i64 %new_bytes8, %ram_half
  %no_spill_g = icmp eq ptr %spill_dir, null
  ; On low-RAM hosts (<32 GiB budget, e.g. 1 GB VM or laptop), escalate directly to exact 64-partition disk-dedup!
  ; On high-RAM hosts (>=32 GiB budget, e.g. 256 GB server), compact 8B -> 4B in RAM for 180M+ st/s!
  %is_low_ram = icmp ult i64 %ram_budget, 34359738368
  %do_auto_dd = and i1 %over_ram, %is_low_ram
  br i1 %do_auto_dd, label %do_grow_auto_dd, label %chk_auto_cmp

do_grow_auto_dd:
  call void @aot_stop_workers(ptr %ctrl, ptr %pids, i32 %nw)
  %add_dir = call ptr @aot_pick_spill_dir(ptr %spill_dir)
  %add_ok = call i1 @aot_dd_open_parts(ptr %add_dir)
  br i1 %add_ok, label %add_init_shm, label %do_grow_auto_dd_fail
do_grow_auto_dd_fail:
  call void @aot_spawn_workers(ptr %ctrl, ptr %lbuf, ptr %pids, i32 %nw)
  br label %chk_auto_cmp
add_init_shm:
  %adl = call ptr @sys_mmap_shared(i64 4096)
  %adc = call ptr @sys_mmap_shared(i64 4096)
  %adf = call ptr @sys_mmap_shared(i64 4096)
  %ada = call ptr @sys_mmap_shared(i64 4096)
  store ptr %adl, ptr @g_dd_locks, align 8
  store ptr %adc, ptr @g_dd_ccnt, align 8
  store ptr %adf, ptr @g_dd_fcnt, align 8
  store ptr %ada, ptr @g_dd_factive, align 8
  ; 1) Scatter exact 64-bit hashes from current RAM fp table into 64 partition files (256 KB buffer, 0 extra RAM)
  %afp_cur_dd = load i32, ptr %p_afp, align 4
  %cur_is_a_dd = icmp eq i32 %afp_cur_dd, 0
  %cur_fpa_dd = load ptr, ptr @g_fp_a, align 8
  %cur_fpb_dd = load ptr, ptr @g_fp_b, align 8
  %cur_tbl_dd = select i1 %cur_is_a_dd, ptr %cur_fpa_dd, ptr %cur_fpb_dd
  call void @aot_dd_bootstrap_from_fp64(ptr %cur_tbl_dd, i64 %fcap_now)
  ; 2) Immediately reclaim old 64-bit fp slabs BEFORE allocating the Full-RAM hot-cache (zero swap!)
  call i32 @sys_munmap(ptr %cur_fpa_dd, i64 137438953472)
  call i32 @sys_munmap(ptr %cur_fpb_dd, i64 137438953472)
  ; 3) Allocate Full-RAM hot-cache (pow2 <= ram_budget*2/3, up to 64 GiB -> 16 GiB / 2.15B slots on 32 GiB host!)
  %ahc_2x = shl i64 %ram_budget, 1
  %ahc_b0 = udiv i64 %ahc_2x, 3
  %ahc_lo = icmp ult i64 %ahc_b0, 8388608
  %ahc_b1 = select i1 %ahc_lo, i64 8388608, i64 %ahc_b0
  %ahc_hi = icmp ugt i64 %ahc_b1, 68719476736
  %ahc_b2 = select i1 %ahc_hi, i64 68719476736, i64 %ahc_b1
  %ahc_ents = lshr i64 %ahc_b2, 3
  br label %ahc_pow
ahc_pow:
  %ahc_c = phi i64 [ 1048576, %add_init_shm ], [ %ahc_c2, %ahc_step ]
  %ahc_n = shl i64 %ahc_c, 1
  %ahc_ok = icmp ule i64 %ahc_n, %ahc_ents
  br i1 %ahc_ok, label %ahc_step, label %ahc_done
ahc_step:
  %ahc_c2 = shl i64 %ahc_c, 1
  br label %ahc_pow
ahc_done:
  %ahc_bytes = shl i64 %ahc_c, 3
  %ahc_ptr = call ptr @sys_mmap_shared(i64 %ahc_bytes)
  %ahc_null = icmp eq ptr %ahc_ptr, null
  br i1 %ahc_null, label %oom_err, label %ahc_ok_store
ahc_ok_store:
  %ahc_mask = sub i64 %ahc_c, 1
  store ptr %ahc_ptr, ptr @g_fp_a, align 8
  store ptr null, ptr @g_fp_b, align 8
  store i32 0, ptr %p_afp, align 4
  store i64 %ahc_c, ptr %p_fcap, align 8
  store i64 %ahc_mask, ptr %p_fmsk, align 8
  %p_ddm_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 21
  store i64 %ahc_mask, ptr %p_ddm_c, align 8
  store i32 4, ptr %p_cfp_c, align 4
  ; Also spill BFS frontiers to disk so peak RAM stays strictly inside 1GB VM budget!
  call void @aot_auto_spill_frontiers(ptr %ctrl, ptr %add_dir, i64 %clen, i64 %sb, ptr %fd_fra, ptr %fd_frb)
  call void @io_write_cstr(i32 2, ptr @.msg_auto_dd)
  call void @io_flush_all()
  %gm_esc = load ptr, ptr @g_gpu_mlir, align 8
  call void @aot_gpu_daemon_start(ptr %gm_esc)
  call void @aot_spawn_workers(ptr %ctrl, ptr %lbuf, ptr %pids, i32 %nw)
  ; Parallel 12-core sort & varint-delta encode of all 64 bootstrapped partitions (epoch = 6)!
  %p_rcur_bs = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  store i64 0, ptr %p_rcur_bs, align 8
  call void @aot_dispatch_epoch(ptr %ctrl, i32 6, ptr %lbuf)
  br label %run_level

chk_auto_cmp:
  %p_ocap = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 15
  store i64 %fcap_now, ptr %p_ocap, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  store i64 0, ptr %p_rcur, align 8
  store i64 %new_cap, ptr %p_fcap, align 8
  store i64 %new_mask, ptr %p_fmsk, align 8
  %afp_old = load i32, ptr %p_afp, align 4
  %afp_new = xor i32 %afp_old, 1
  store i32 %afp_new, ptr %p_afp, align 4
  ; Compact 8B -> 4B whenever over_ram (even when --spill is active, since frontiers spill to NVMe while fp stays in RAM!)
  br i1 %over_ram, label %do_grow_compact, label %do_grow_64

do_grow_compact:
  ; Size compacted 4-byte table to full ram_half budget (2x slots vs 8B), capped at 2^34
  %cmp_cap = shl i64 %new_cap, 1
  %cmp_bytes4 = shl i64 %cmp_cap, 2
  %cmp_fits1 = icmp ule i64 %cmp_bytes4, %ram_half
  %cmp_fits2 = icmp ule i64 %cmp_cap, 17179869184
  %cmp_2x = and i1 %cmp_fits1, %cmp_fits2
  %final_cmp_cap = select i1 %cmp_2x, i64 %cmp_cap, i64 %new_cap
  %final_cmp_mask = sub i64 %final_cmp_cap, 1
  store i64 %final_cmp_cap, ptr %p_fcap, align 8
  store i64 %final_cmp_mask, ptr %p_fmsk, align 8
  store i32 1, ptr %p_cfp_c, align 4
  call void @io_write_cstr(i32 2, ptr @.msg_auto_cmp)
  call void @aot_dispatch_epoch(ptr %ctrl, i32 5, ptr %lbuf)
  br label %do_grow_madv

do_grow_64:
  call void @aot_dispatch_epoch(ptr %ctrl, i32 2, ptr %lbuf)
  br label %do_grow_madv

do_grow_madv:
  %old_is_fpa = icmp eq i32 %afp_old, 0
  %cur_fpa_m = load ptr, ptr @g_fp_a, align 8
  %cur_fpb_m = load ptr, ptr @g_fp_b, align 8
  %old_fp_ptr = select i1 %old_is_fpa, ptr %cur_fpa_m, ptr %cur_fpb_m
  %old_fp_bytes = shl i64 %fcap_now, 3
  call i32 @sys_madvise_dontneed(ptr %old_fp_ptr, i64 %old_fp_bytes)
  br label %chk_grow_fp

run_level:
  ; Dynamic work-stealing chunk size (Item #8): clamp(clen / (nw * 64), 256, 2048)
  %nw64_c = zext i32 %nw to i64
  %nw64_s = shl i64 %nw64_c, 6
  %raw_chk = udiv i64 %clen, %nw64_s
  %chk_lo = icmp slt i64 %raw_chk, 256
  %chk_1 = select i1 %chk_lo, i64 256, i64 %raw_chk
  %chk_hi = icmp sgt i64 %chk_1, 2048
  %chk_use = select i1 %chk_hi, i64 2048, i64 %chk_1
  %p_chk_c = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 22
  store i64 %chk_use, ptr %p_chk_c, align 8

  %p_wcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 6
  store i64 0, ptr %p_wcur, align 8
  store i64 0, ptr %p_nlen, align 8
  %p_nblk_r = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 25
  %p_nby_r = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 26
  %p_cby_r = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 27
  %p_ccap_r = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 28
  store i64 0, ptr %p_nblk_r, align 8
  store i64 0, ptr %p_nby_r, align 8
  store i64 0, ptr %punched_p, align 8
  br label %expand_batch_loop

expand_batch_loop:
  ; Recompute adaptive disk-aware cand_cap before EVERY micro-batch so IronTLA adapts live to any storage size!
  ; Keeps safety headroom (2 GiB on >=8 GiB drives, 25% on smaller drives) and clamps to [64 MiB, 16 GiB].
  %cd_dir = call ptr @aot_pick_spill_dir(ptr %spill_dir)
  %cd_free = call i64 @sys_free_disk(ptr %cd_dir)
  %cd_valid = icmp sgt i64 %cd_free, 0
  %cd_fpos = select i1 %cd_valid, i64 %cd_free, i64 17179869184
  %cd_big8 = icmp ugt i64 %cd_fpos, 8589934592
  %cd_res_q = lshr i64 %cd_fpos, 2
  %cd_res = select i1 %cd_big8, i64 2147483648, i64 %cd_res_q
  %cd_has_u = icmp ugt i64 %cd_fpos, %cd_res
  %cd_usub = sub i64 %cd_fpos, %cd_res
  %cd_usable = select i1 %cd_has_u, i64 %cd_usub, i64 0
  %cd_q = udiv i64 %cd_usable, 3
  %cd_lo = icmp ult i64 %cd_q, 67108864
  %cd_c1 = select i1 %cd_lo, i64 67108864, i64 %cd_q
  %cd_hi = icmp ugt i64 %cd_c1, 17179869184
  %cd_c2 = select i1 %cd_hi, i64 17179869184, i64 %cd_c1
  %tiny_ram_cap = icmp ule i64 %ram_budget, 2147483648
  %micro_ram = icmp ult i64 %ram_budget, 268435456
  %tiny_cap_v = select i1 %micro_ram, i64 134217728, i64 536870912
  %use_tiny_c = and i1 %tiny_ram_cap, true
  %cd_lt_tiny = icmp ult i64 %cd_c2, %tiny_cap_v
  %cd_tiny_cl = select i1 %cd_lt_tiny, i64 %cd_c2, i64 %tiny_cap_v
  %cd_final = select i1 %use_tiny_c, i64 %cd_tiny_cl, i64 %cd_c2
  store i64 %cd_final, ptr %p_ccap_r, align 8
  store i64 0, ptr %p_cby_r, align 8
  %fm_run = load i32, ptr %p_cfp_c, align 4
  %is_dd_now = icmp eq i32 %fm_run, 4
  %gipc_eb = load ptr, ptr @g_gpu_ipc, align 8
  %has_gp_eb = icmp ne ptr %gipc_eb, null
  %big_eb = icmp sge i64 %clen, 16384
  %ug_e1 = and i1 %is_dd_now, %has_gp_eb
  %ug_e2 = and i1 %ug_e1, %big_eb
  br i1 %ug_e2, label %do_all_gpu_exp, label %do_cpu_exp
do_all_gpu_exp:
  call void @aot_worker_gpu_feeder(ptr %ctrl, ptr %lbuf)
  br label %after_exp_batch
do_cpu_exp:
  call void @aot_dispatch_epoch(ptr %ctrl, i32 1, ptr %lbuf)
  br label %after_exp_batch
after_exp_batch:
  br i1 %is_dd_now, label %dd_merge_lvl, label %chk_lvl_err

dd_merge_lvl:
  %p_rcur_dd = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  store i64 0, ptr %p_rcur_dd, align 8
  ; With zero-contention per-partition atomics & persistent buffers, 12-core parallel merge flies on >=256 MiB RAM!
  %tiny_ram_m = icmp ult i64 %ram_budget, 268435456
  br i1 %tiny_ram_m, label %dd_merge_seq, label %dd_merge_par
dd_merge_seq:
  call void @aot_worker_dd_merge(ptr %ctrl)
  br label %chk_batch_more
dd_merge_par:
  call void @aot_dispatch_epoch(ptr %ctrl, i32 4, ptr %lbuf)
  br label %chk_batch_more

chk_batch_more:
  %ec_b = load i32, ptr %p_ec, align 4
  %err_b = icmp ne i32 %ec_b, 0
  br i1 %err_b, label %bfs_done, label %chk_wcur_rem

chk_wcur_rem:
  %wcur_now = load i64, ptr %p_wcur, align 8
  %p_fc_bm = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 23
  %fc_bm = load i32, ptr %p_fc_bm, align 4
  %is_fc_bm = icmp ne i32 %fc_bm, 0
  %p_cblk_bm = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 24
  %cblk_bm = load i64, ptr %p_cblk_bm, align 8
  %lim_bm = select i1 %is_fc_bm, i64 %cblk_bm, i64 %clen
  %more_b = icmp slt i64 %wcur_now, %lim_bm
  br i1 %more_b, label %punch_consumed_fr, label %chk_lvl_err

punch_consumed_fr:
  ; Live prefix reclamation: punch sparse holes + MADV_DONTNEED in already-expanded cur_front prefix!
  ; Cuts peak frontier disk from 2x (fr_a + fr_b) down to ~1x (max(fr_a, fr_b))!
  %afr_p = load i32, ptr %p_afr, align 4
  %p_is_a = icmp eq i32 %afr_p, 0
  br i1 %is_fc_bm, label %punch_off_comp, label %punch_off_raw
punch_off_comp:
  %p_ia = load ptr, ptr @g_fr_idx_a, align 8
  %p_ib = load ptr, ptr @g_fr_idx_b, align 8
  %p_cidx = select i1 %p_is_a, ptr %p_ia, ptr %p_ib
  %p_bptr = getelementptr inbounds %FrBlk, ptr %p_cidx, i64 %wcur_now, i32 0
  %p_raw_c = load i64, ptr %p_bptr, align 8
  br label %punch_align
punch_off_raw:
  %p_raw_r = mul i64 %wcur_now, %sb
  br label %punch_align
punch_align:
  %p_raw_off = phi i64 [ %p_raw_c, %punch_off_comp ], [ %p_raw_r, %punch_off_raw ]
  %p_aligned = and i64 %p_raw_off, -16384
  %p_prev = load i64, ptr %punched_p, align 8
  %p_delta = sub i64 %p_aligned, %p_prev
  %p_enough = icmp sge i64 %p_delta, 16777216
  br i1 %p_enough, label %do_punch_now, label %batch_prog
do_punch_now:
  %p_fra = load ptr, ptr @g_front_a, align 8
  %p_frb = load ptr, ptr @g_front_b, align 8
  %p_cfr = select i1 %p_is_a, ptr %p_fra, ptr %p_frb
  %p_mptr = getelementptr inbounds i8, ptr %p_cfr, i64 %p_prev
  call i32 @sys_madvise_dontneed(ptr %p_mptr, i64 %p_delta)
  %p_fdp = select i1 %p_is_a, ptr %fd_fra, ptr %fd_frb
  %p_fd = load i32, ptr %p_fdp, align 4
  %p_has_fd = icmp sge i32 %p_fd, 0
  br i1 %p_has_fd, label %do_punch_fd, label %punch_save
do_punch_fd:
  call i32 @sys_punch_hole(i32 %p_fd, i64 %p_prev, i64 %p_delta)
  br label %punch_save
punch_save:
  store i64 %p_aligned, ptr %punched_p, align 8
  br label %batch_prog

batch_prog:
  %now_bm = call i64 @sys_time_ms()
  %last_bm = load i64, ptr %last_prog_p, align 8
  %elap_bm = sub i64 %now_bm, %last_bm
  %do_pbm = icmp sge i64 %elap_bm, 2000
  br i1 %do_pbm, label %emit_batch_prog, label %expand_batch_loop

emit_batch_prog:
  store i64 %now_bm, ptr %last_prog_p, align 8
  %tms_bm = sub i64 %now_bm, %t0
  %tsec_bm = sdiv i64 %tms_bm, 1000
  %pgen_bm = load i64, ptr %p_tgen, align 8
  %pdist_bm = load i64, ptr %p_tdist, align 8
  %nlen_bm = load i64, ptr %p_nlen, align 8
  call void @io_write_cstr(i32 1, ptr @.msg_prog1)
  call void @io_write_i64(i32 1, i64 %depth)
  call void @io_write_cstr(i32 1, ptr @.msg_prog2)
  call void @io_write_i64(i32 1, i64 %tsec_bm)
  call void @io_write_cstr(i32 1, ptr @.msg_prog3)
  call void @io_write_i64(i32 1, i64 %pgen_bm)
  call void @io_write_cstr(i32 1, ptr @.msg_st1)
  call void @io_write_i64(i32 1, i64 %pdist_bm)
  call void @io_write_cstr(i32 1, ptr @.msg_st2)
  call void @io_write_i64(i32 1, i64 %nlen_bm)
  call void @io_write_cstr(i32 1, ptr @.msg_st3)
  call void @io_flush_all()
  br label %expand_batch_loop

chk_lvl_err:
  %ec_lvl = load i32, ptr %p_ec, align 4
  %has_err_lvl = icmp ne i32 %ec_lvl, 0
  br i1 %has_err_lvl, label %bfs_done, label %advance_front

advance_front:
  %nlen = load i64, ptr %p_nlen, align 8
  %no_next = icmp sle i64 %nlen, 0
  br i1 %no_next, label %bfs_done, label %level_cont

level_cont:
  ; Reclaim completed frontier's physical RAM immediately (reload globals in case auto-spilled!)
  %afr_old = load i32, ptr %p_afr, align 4
  %old_is_fra = icmp eq i32 %afr_old, 0
  %cur_fra_lc = load ptr, ptr @g_front_a, align 8
  %cur_frb_lc = load ptr, ptr @g_front_b, align 8
  %old_fr_ptr = select i1 %old_is_fra, ptr %cur_fra_lc, ptr %cur_frb_lc
  %old_fr_bytes = mul i64 %clen, %sb
  %has_fr_bytes = icmp sgt i64 %old_fr_bytes, 0
  br i1 %has_fr_bytes, label %do_madv_fr, label %swap_fr

do_madv_fr:
  call i32 @sys_madvise_dontneed(ptr %old_fr_ptr, i64 %old_fr_bytes)
  ; If disk-spilled, immediately punch a sparse hole (ftruncate 0 -> 256 GiB) to free 100% of disk blocks!
  %old_fr_fdp = select i1 %old_is_fra, ptr %fd_fra, ptr %fd_frb
  %old_fr_fd = load i32, ptr %old_fr_fdp, align 4
  %has_fr_fd = icmp sge i32 %old_fr_fd, 0
  br i1 %has_fr_fd, label %do_trunc_fr_hole, label %swap_fr
do_trunc_fr_hole:
  call i32 @sys_ftruncate(i32 %old_fr_fd, i64 0)
  call i32 @sys_ftruncate(i32 %old_fr_fd, i64 274877906944)
  br label %swap_fr

swap_fr:
  store i64 %nlen, ptr %p_clen, align 8
  %p_cblk_s = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 24
  %p_nblk_s = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 25
  %nblk_v = load i64, ptr %p_nblk_s, align 8
  store i64 %nblk_v, ptr %p_cblk_s, align 8
  %afr_new = xor i32 %afr_old, 1
  store i32 %afr_new, ptr %p_afr, align 4
  %depth_next = add i64 %depth, 1

  ; Emit live TLC-style progress line every >= 2000ms
  %now_ms = call i64 @sys_time_ms()
  %last_p = load i64, ptr %last_prog_p, align 8
  %p_elapsed = sub i64 %now_ms, %last_p
  %do_prog = icmp sge i64 %p_elapsed, 2000
  br i1 %do_prog, label %emit_prog, label %level_done_prog

emit_prog:
  store i64 %now_ms, ptr %last_prog_p, align 8
  %tot_ms = sub i64 %now_ms, %t0
  %tot_sec = sdiv i64 %tot_ms, 1000
  %pgen = load i64, ptr %p_tgen, align 8
  %pdist = load i64, ptr %p_tdist, align 8
  call void @io_write_cstr(i32 1, ptr @.msg_prog1)
  call void @io_write_i64(i32 1, i64 %depth_next)
  call void @io_write_cstr(i32 1, ptr @.msg_prog2)
  call void @io_write_i64(i32 1, i64 %tot_sec)
  call void @io_write_cstr(i32 1, ptr @.msg_prog3)
  call void @io_write_i64(i32 1, i64 %pgen)
  call void @io_write_cstr(i32 1, ptr @.msg_st1)
  call void @io_write_i64(i32 1, i64 %pdist)
  call void @io_write_cstr(i32 1, ptr @.msg_st2)
  call void @io_write_i64(i32 1, i64 %nlen)
  call void @io_write_cstr(i32 1, ptr @.msg_st3)
  call void @io_flush_all()
  br label %level_done_prog

level_done_prog:
  br label %bfs_level

bfs_done:
  %final_depth = phi i64 [ %depth, %bfs_level ], [ %depth, %chk_depth ], [ %depth, %chk_batch_more ], [ %depth, %chk_lvl_err ], [ %depth, %advance_front ]
  %qleft = phi i64 [ 0, %bfs_level ], [ %clen, %chk_depth ], [ 0, %chk_batch_more ], [ 0, %chk_lvl_err ], [ 0, %advance_front ]
  ; Save checkpoint metadata if --checkpoint-dir was provided
  br i1 %has_ckp, label %do_save_ckpt, label %after_ckpt
do_save_ckpt:
  call void @aot_ckpt_save(ptr %ckpt_dir, ptr %ctrl, i64 %final_depth, i64 %sb)
  br label %after_ckpt
after_ckpt:
  ; Shut down forked workers
  call void @aot_stop_workers(ptr %ctrl, ptr %pids, i32 %nw)
  br label %report

report_only:
  br label %report

report:
  %rep_depth = phi i64 [ %final_depth, %after_ckpt ], [ 1, %report_only ]
  %rep_qleft = phi i64 [ %qleft, %after_ckpt ], [ 0, %report_only ]
  %ec_fin = load i32, ptr %p_ec, align 4
  %is_ok = icmp eq i32 %ec_fin, 0
  br i1 %is_ok, label %print_ok, label %chk_ec_dl

print_ok:
  call void @io_write_cstr(i32 1, ptr @.msg_ok)
  br label %print_stats

chk_ec_dl:
  %is_ec_dl = icmp eq i32 %ec_fin, 11
  br i1 %is_ec_dl, label %print_dl, label %chk_ec_ovf

print_dl:
  call void @io_write_cstr(i32 1, ptr @.msg_dl)
  br label %print_stats

chk_ec_ovf:
  %is_ec_ovf = icmp eq i32 %ec_fin, 152
  br i1 %is_ec_ovf, label %print_ovf, label %print_inv

print_ovf:
  call void @io_write_cstr(i32 1, ptr @.msg_ovf)
  br label %print_stats

print_inv:
  %p_ei = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 14
  %einv = load i32, ptr %p_ei, align 4
  %iname = call ptr @aot_inv_name(i32 %einv)
  call void @io_write_cstr(i32 1, ptr @.msg_inv1)
  call void @io_write_cstr(i32 1, ptr %iname)
  call void @io_write_cstr(i32 1, ptr @.msg_inv2)
  br label %print_stats

print_stats:
  %fgen = load i64, ptr %p_tgen, align 8
  %fdist = load i64, ptr %p_tdist, align 8
  call void @io_write_i64(i32 1, i64 %fgen)
  call void @io_write_cstr(i32 1, ptr @.msg_st1)
  call void @io_write_i64(i32 1, i64 %fdist)
  call void @io_write_cstr(i32 1, ptr @.msg_st2)
  call void @io_write_i64(i32 1, i64 %rep_qleft)
  call void @io_write_cstr(i32 1, ptr @.msg_st3)
  call void @io_write_cstr(i32 1, ptr @.msg_dep1)
  call void @io_write_i64(i32 1, i64 %rep_depth)
  call void @io_write_cstr(i32 1, ptr @.msg_dep2)

  %t1 = call i64 @sys_time_ms()
  %dt = sub i64 %t1, %t0
  call void @io_write_cstr(i32 1, ptr @.msg_fin1)
  call void @io_write_i64(i32 1, i64 %dt)
  call void @io_write_cstr(i32 1, ptr @.msg_fin2)

  ; Reclaim spill file disk blocks cleanly on exit (UNLESS --checkpoint-dir is active!)
  br i1 %has_ckp, label %ret_final, label %do_trunc_spill
do_trunc_spill:
  %sfd0 = load i32, ptr %fd_fpa, align 4
  %has_s0 = icmp sge i32 %sfd0, 0
  br i1 %has_s0, label %cl_s0, label %chk_s1
cl_s0:
  call i32 @sys_ftruncate(i32 %sfd0, i64 0)
  call i32 @sys_close(i32 %sfd0)
  br label %chk_s1
chk_s1:
  %sfd1 = load i32, ptr %fd_fpb, align 4
  %has_s1 = icmp sge i32 %sfd1, 0
  br i1 %has_s1, label %cl_s1, label %chk_s2
cl_s1:
  call i32 @sys_ftruncate(i32 %sfd1, i64 0)
  call i32 @sys_close(i32 %sfd1)
  br label %chk_s2
chk_s2:
  %sfd2 = load i32, ptr %fd_fra, align 4
  %has_s2 = icmp sge i32 %sfd2, 0
  br i1 %has_s2, label %cl_s2, label %chk_s3
cl_s2:
  call i32 @sys_ftruncate(i32 %sfd2, i64 0)
  call i32 @sys_close(i32 %sfd2)
  br label %chk_s3
chk_s3:
  %sfd3 = load i32, ptr %fd_frb, align 4
  %has_s3 = icmp sge i32 %sfd3, 0
  br i1 %has_s3, label %cl_s3, label %cl_dd
cl_s3:
  call i32 @sys_ftruncate(i32 %sfd3, i64 0)
  call i32 @sys_close(i32 %sfd3)
  br label %cl_dd
cl_dd:
  call void @aot_gpu_daemon_stop()
  call void @aot_dd_close_all()
  br label %ret_final
ret_final:
  ret i32 %ec_fin
}
