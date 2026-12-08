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
declare ptr  @aot_inv_name(i32 %idx)

; Runtime syscalls & helpers
declare ptr  @sys_mmap_shared(i64)
declare i32  @sys_munmap(ptr, i64)
declare i32  @sys_madvise_dontneed(ptr, i64)
declare i32  @sys_open(ptr, i32, i32)
declare i32  @sys_close(i32)
declare i32  @sys_ftruncate(i32, i64)
declare ptr  @sys_mmap_file(i32, i64)
declare i32  @sys_fork()
declare i32  @sys_wait4(i32, ptr)
declare i32  @sys_ulock_wait(ptr, i32)
declare i32  @sys_ulock_wake_all(ptr)
declare i32  @sys_ncpu()
declare i64  @sys_time_ms()
declare void @io_write_cstr(i32, ptr)
declare void @io_write_i64(i32, i64)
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
; 18: i32 compact_fp     (0 = 8B/slot 64-bit fp, 1 = 4B/slot 32-bit compact tag)
%AotCtrl = type {
  i64, i64, i32, i32,
  i64, i64, i64, i64, i64,
  i32, i32, i32, i32, i32, i32,
  i64, i64, i32, i32
}

; Per-worker stack-allocated context passed to @aot_expand_state / @aot_bfs_emit
;  0: ptr ctrl           (%AotCtrl*)
;  1: ptr fp_tbl         (active fingerprint table)
;  2: i64 fp_mask        (fp_cap - 1)
;  3: ptr next_front     (active next frontier base)
;  4: ptr local_buf      (256 * state_bytes stack buffer)
;  5: i64 local_cnt      (0..256)
;  6: i64 local_gen      (generated count this level)
;  7: i64 local_dist     (distinct count this level)
;  8: i64 state_bytes    (@AOT_STATE_BYTES)
;  9: i32 cur_has_succ   (1 if current expanded state emitted >= 1 successor)
; 10: i32 compact_fp     (0 = 8B/slot, 1 = 4B/slot compact tag)
%AotCtx = type { ptr, ptr, i64, ptr, ptr, i64, i64, i64, i64, i32, i32 }

; Global pointers set before fork() so all children inherit identical addresses
@g_ctrl    = internal global ptr null, align 8
@g_fp_a    = internal global ptr null, align 8
@g_fp_b    = internal global ptr null, align 8
@g_front_a = internal global ptr null, align 8
@g_front_b = internal global ptr null, align 8

; CLI flag strings
@.fl_workers  = private unnamed_addr constant [9 x i8]  c"-workers\00"
@.fl_auto     = private unnamed_addr constant [5 x i8]  c"auto\00"
@.fl_deadlock = private unnamed_addr constant [10 x i8] c"-deadlock\00"
@.fl_depth    = private unnamed_addr constant [7 x i8]  c"-depth\00"
@.fl_compact  = private unnamed_addr constant [10 x i8] c"--compact\00"
@.fl_fpbits   = private unnamed_addr constant [10 x i8] c"--fp-bits\00"
@.fl_spill    = private unnamed_addr constant [8 x i8]  c"--spill\00"
@.sp_fpa      = private unnamed_addr constant [18 x i8] c"/irontla_fp_a.bin\00"
@.sp_fpb      = private unnamed_addr constant [18 x i8] c"/irontla_fp_b.bin\00"
@.sp_fra      = private unnamed_addr constant [18 x i8] c"/irontla_fr_a.bin\00"
@.sp_frb      = private unnamed_addr constant [18 x i8] c"/irontla_fr_b.bin\00"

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

; Helper: open + ftruncate + mmap_file for spill dir, or anonymous MAP_SHARED if dir == null
define internal ptr @aot_alloc_slab(ptr %spill_dir, ptr %suffix, i64 %bytes, ptr %out_fd) {
entry:
  store i32 -1, ptr %out_fd, align 4
  %has_sp = icmp ne ptr %spill_dir, null
  br i1 %has_sp, label %do_file, label %do_anon

do_anon:
  %pa = call ptr @sys_mmap_shared(i64 %bytes)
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
  ; O_RDWR|O_CREAT|O_TRUNC = 1538, mode 0644 = 420
  %fd = call i32 @sys_open(ptr %pbuf, i32 1538, i32 420)
  %fbad = icmp slt i32 %fd, 0
  br i1 %fbad, label %ret_null, label %do_trunc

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
; @aot_bfs_flush(ptr %ctx): flush worker-local batch buffer to shared next_front
; -----------------------------------------------------------------------------
define void @aot_bfs_flush(ptr %ctx) noinline {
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
  %p_lbuf = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 4
  %lbuf = load ptr, ptr %p_lbuf, align 8
  call ptr @rt_memcpy(ptr %dst, ptr %lbuf, i64 %nbytes)
  store i64 0, ptr %p_cnt, align 8
  br label %done

done:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_bfs_emit(ptr %ctx, ptr %nxt_st):
; Hot-path successor emission: hash -> lock-free read-first probe -> CAS ->
; invariant check -> local batch buffer push.
; -----------------------------------------------------------------------------
define void @aot_bfs_emit(ptr %ctx, ptr %nxt_st) alwaysinline {
entry:
  ; Mark successor found for deadlock detection + bump local_gen
  %p_hs = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 9
  store i32 1, ptr %p_hs, align 4
  %p_gen = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 6
  %gen0 = load i64, ptr %p_gen, align 8
  %gen1 = add i64 %gen0, 1
  store i64 %gen1, ptr %p_gen, align 8

  ; Compute canonical fingerprint (never 0)
  %raw_fp = call i64 @aot_hash_state(ptr %nxt_st)
  %is_z = icmp eq i64 %raw_fp, 0
  %fp = select i1 %is_z, i64 1, i64 %raw_fp

  %p_tbl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 1
  %tbl = load ptr, ptr %p_tbl, align 8
  %p_mask = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 2
  %mask = load i64, ptr %p_mask, align 8
  %slot0 = and i64 %fp, %mask
  %p_cmp = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 10
  %is_cmp_i = load i32, ptr %p_cmp, align 4
  %is_cmp = icmp ne i32 %is_cmp_i, 0
  br i1 %is_cmp, label %cprobe_init, label %probe

cprobe_init:
  %fp_hi = lshr i64 %fp, 32
  %tag0 = trunc i64 %fp_hi to i32
  %tag_z = icmp eq i32 %tag0, 0
  %tag = select i1 %tag_z, i32 1, i32 %tag0
  br label %cprobe

cprobe:
  %cslot = phi i64 [ %slot0, %cprobe_init ], [ %cslot_next, %cprobe_step ]
  %cpr = phi i32 [ 0, %cprobe_init ], [ %cpr1, %cprobe_step ]
  %csp = getelementptr inbounds i32, ptr %tbl, i64 %cslot
  %ccur = load i32, ptr %csp, align 4
  %cis_dup = icmp eq i32 %ccur, %tag
  br i1 %cis_dup, label %ret_dup, label %cchk_empty

cchk_empty:
  %cis_empty = icmp eq i32 %ccur, 0
  br i1 %cis_empty, label %ctry_cas, label %cprobe_next

ctry_cas:
  %ccas = cmpxchg ptr %csp, i32 0, i32 %tag monotonic monotonic, align 4
  %cok = extractvalue { i32, i1 } %ccas, 1
  br i1 %cok, label %is_new, label %ccas_fail

ccas_fail:
  %cold = extractvalue { i32, i1 } %ccas, 0
  %crace_dup = icmp eq i32 %cold, %tag
  br i1 %crace_dup, label %ret_dup, label %cprobe_next

cprobe_next:
  %cpr1 = add i32 %cpr, 1
  %covf = icmp uge i32 %cpr1, 65536
  br i1 %covf, label %fp_ovf, label %cprobe_step

cprobe_step:
  %cs1 = add i64 %cslot, 1
  %cslot_next = and i64 %cs1, %mask
  br label %cprobe

probe:
  %slot = phi i64 [ %slot0, %entry ], [ %slot_next, %probe_step ]
  %pr = phi i32 [ 0, %entry ], [ %pr1, %probe_step ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %slot
  ; Plain non-atomic load first: 78%+ duplicates hit here with zero cache-line dirtying!
  %cur = load i64, ptr %sp, align 8
  %is_dup = icmp eq i64 %cur, %fp
  br i1 %is_dup, label %ret_dup, label %chk_empty

chk_empty:
  %is_empty = icmp eq i64 %cur, 0
  br i1 %is_empty, label %try_cas, label %probe_next

try_cas:
  %cas = cmpxchg ptr %sp, i64 0, i64 %fp monotonic monotonic, align 8
  %ok = extractvalue { i64, i1 } %cas, 1
  br i1 %ok, label %is_new, label %cas_fail

cas_fail:
  %old = extractvalue { i64, i1 } %cas, 0
  %race_dup = icmp eq i64 %old, %fp
  br i1 %race_dup, label %ret_dup, label %probe_next

probe_next:
  %pr1 = add i32 %pr, 1
  %povf = icmp uge i32 %pr1, 65536
  br i1 %povf, label %fp_ovf, label %probe_step

probe_step:
  %s1 = add i64 %slot, 1
  %slot_next = and i64 %s1, %mask
  br label %probe

fp_ovf:
  %p_ctrl_o = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl_o = load ptr, ptr %p_ctrl_o, align 8
  %p_ec_o = getelementptr inbounds %AotCtrl, ptr %ctrl_o, i32 0, i32 13
  cmpxchg ptr %p_ec_o, i32 0, i32 152 acq_rel monotonic, align 4
  br label %ret_dup

is_new:
  %p_dist = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 7
  %d0 = load i64, ptr %p_dist, align 8
  %d1 = add i64 %d0, 1
  store i64 %d1, ptr %p_dist, align 8

  ; Check invariants on newly discovered distinct state
  %inv_rc = call i32 @aot_check_invariants(ptr %nxt_st)
  %inv_ok = icmp eq i32 %inv_rc, 0
  br i1 %inv_ok, label %push_buf, label %inv_viol

inv_viol:
  %p_ctrl = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 0
  %ctrl = load ptr, ptr %p_ctrl, align 8
  %p_ec = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %ecas = cmpxchg ptr %p_ec, i32 0, i32 12 acq_rel monotonic, align 4
  %ewon = extractvalue { i32, i1 } %ecas, 1
  br i1 %ewon, label %store_inv, label %ret_dup

store_inv:
  %p_ei = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 14
  store atomic i32 %inv_rc, ptr %p_ei release, align 4
  br label %ret_dup

push_buf:
  %p_cnt = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 5
  %cnt = load i64, ptr %p_cnt, align 8
  %p_sb = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 8
  %sb = load i64, ptr %p_sb, align 8
  %p_lbuf = getelementptr inbounds %AotCtx, ptr %ctx, i32 0, i32 4
  %lbuf = load ptr, ptr %p_lbuf, align 8
  %off = mul i64 %cnt, %sb
  %dst = getelementptr inbounds i8, ptr %lbuf, i64 %off
  call ptr @rt_memcpy(ptr %dst, ptr %nxt_st, i64 %sb)
  %cnt1 = add i64 %cnt, 1
  store i64 %cnt1, ptr %p_cnt, align 8
  %full = icmp sge i64 %cnt1, 256
  br i1 %full, label %do_flush, label %ret_dup

do_flush:
  call void @aot_bfs_flush(ptr %ctx)
  br label %ret_dup

ret_dup:
  ret void
}

; -----------------------------------------------------------------------------
; @aot_worker_expand(ptr %ctrl, ptr %lbuf): expand chunks of current frontier
; -----------------------------------------------------------------------------
define internal void @aot_worker_expand(ptr %ctrl, ptr %lbuf) {
entry:
  %ctx = alloca %AotCtx, align 8
  %sb = load i64, ptr @AOT_STATE_BYTES, align 8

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
  br label %steal_chunk

steal_chunk:
  %ec = load atomic i32, ptr %p_ec monotonic, align 4
  %has_err = icmp ne i32 %ec, 0
  br i1 %has_err, label %finish, label %do_steal

do_steal:
  %start = atomicrmw add ptr %p_wcur, i64 256 monotonic, align 8
  %done_all = icmp sge i64 %start, %cur_len
  br i1 %done_all, label %finish, label %calc_end

calc_end:
  %end_raw = add i64 %start, 256
  %ovf = icmp sgt i64 %end_raw, %cur_len
  %end = select i1 %ovf, i64 %cur_len, i64 %end_raw
  br label %state_loop

state_loop:
  %idx = phi i64 [ %start, %calc_end ], [ %idx_next, %state_next ]
  %loop_done = icmp sge i64 %idx, %end
  br i1 %loop_done, label %steal_chunk, label %expand_one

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
  br i1 %is_reh, label %run_reh, label %do_exit

run_reh:
  call void @aot_worker_rehash(ptr %ctrl)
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
  %is_exp = icmp eq i32 %cmd, 1
  br i1 %is_exp, label %s_exp, label %s_reh
s_exp:
  call void @aot_worker_expand(ptr %ctrl, ptr %lbuf)
  ret void
s_reh:
  call void @aot_worker_rehash(ptr %ctrl)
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
  %p_is_exp = icmp eq i32 %cmd, 1
  br i1 %p_is_exp, label %p_exp, label %p_reh
p_exp:
  call void @aot_worker_expand(ptr %ctrl, ptr %lbuf)
  br label %p_barrier
p_reh:
  call void @aot_worker_rehash(ptr %ctrl)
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
  %fpb_p = alloca i32, align 4
  %spl_p = alloca ptr, align 8
  %ok_p = alloca i1, align 1
  store i32 1, ptr %nw_p, align 4
  store i32 %def_dl, ptr %dl_p, align 4
  store i64 0, ptr %md_p, align 8
  store i32 0, ptr %cmp_p, align 4
  store i32 0, ptr %fpb_p, align 4
  store ptr null, ptr %spl_p, align 8

  ; Parse CLI args: -workers <N|auto>, -deadlock, -depth <N>, --compact, --fp-bits <N>, --spill <dir>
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
  br i1 %is_spl, label %do_spl, label %arg_skip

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

arg_skip:
  %ai_sk = add i32 %ai, 1
  br label %arg_cont

arg_cont:
  %ai_next = phi i32 [ %ai_w1, %w_auto ], [ %ai_w2, %w_num ], [ %ai_dl, %do_dl ], [ %ai_d, %read_d ], [ %ai_cmp, %do_cmp ], [ %ai_fpb, %read_fpb ], [ %ai_spl, %read_spl ], [ %ai_sk, %arg_skip ]
  br label %arg_loop

args_done:
  %nw = load i32, ptr %nw_p, align 4
  %chk_dl_v = load i32, ptr %dl_p, align 4
  %max_depth = load i64, ptr %md_p, align 8
  %is_cmp_v = load i32, ptr %cmp_p, align 4
  %fpb_raw = load i32, ptr %fpb_p, align 4
  %spill_dir = load ptr, ptr %spl_p, align 8

  ; Determine fixed vs dynamic fingerprint table sizing
  %cmp_on = icmp ne i32 %is_cmp_v, 0
  %fpb_set = icmp sgt i32 %fpb_raw, 0
  %fixed_fp = or i1 %cmp_on, %fpb_set
  %fpb_def = select i1 %fpb_set, i32 %fpb_raw, i32 31
  %fpb_lo = icmp slt i32 %fpb_def, 20
  %fpb_c1 = select i1 %fpb_lo, i32 20, i32 %fpb_def
  %fpb_hi = icmp sgt i32 %fpb_c1, 35
  %fpb_use = select i1 %fpb_hi, i32 35, i32 %fpb_c1
  %fpb_u64 = zext i32 %fpb_use to i64

  %fd_fpa = alloca i32, align 4
  %fd_fpb = alloca i32, align 4
  %fd_fra = alloca i32, align 4
  %fd_frb = alloca i32, align 4
  store i32 -1, ptr %fd_fpa, align 4
  store i32 -1, ptr %fd_fpb, align 4
  store i32 -1, ptr %fd_fra, align 4
  store i32 -1, ptr %fd_frb, align 4

  ; Allocate shared control block + fp slab(s) + double-buffered 256 GiB virtual frontiers.
  ; Physical pages are only faulted in as touched, and reclaimed via madvise(DONTNEED).
  %ctrl = call ptr @sys_mmap_shared(i64 4096)
  br i1 %fixed_fp, label %alloc_fixed_fp, label %alloc_dyn_fp

alloc_fixed_fp:
  %fcap_fix = shl i64 1, %fpb_u64
  %slot_sz = select i1 %cmp_on, i64 4, i64 8
  %fp_bytes_fix = mul i64 %fcap_fix, %slot_sz
  %fpa_fix = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_fpa, i64 %fp_bytes_fix, ptr %fd_fpa)
  br label %alloc_frontiers

alloc_dyn_fp:
  ; Dynamic 64-bit mode: double-buffered 128 GiB virtual slabs (up to 2^34 = 17.18B slots)
  %fpa_dyn = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_fpa, i64 137438953472, ptr %fd_fpa)
  %fpb_dyn = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_fpb, i64 137438953472, ptr %fd_fpb)
  br label %alloc_frontiers

alloc_frontiers:
  %init_cap = phi i64 [ %fcap_fix, %alloc_fixed_fp ], [ 1048576, %alloc_dyn_fp ]
  %fpa = phi ptr [ %fpa_fix, %alloc_fixed_fp ], [ %fpa_dyn, %alloc_dyn_fp ]
  %fpb = phi ptr [ null, %alloc_fixed_fp ], [ %fpb_dyn, %alloc_dyn_fp ]
  %ok2_fpb = phi i1 [ true, %alloc_fixed_fp ], [ true, %alloc_dyn_fp ]
  %fpb_nn = icmp ne ptr %fpb, null
  %ok2 = select i1 %fixed_fp, i1 %ok2_fpb, i1 %fpb_nn

  %fra = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_fra, i64 274877906944, ptr %fd_fra)
  %frb = call ptr @aot_alloc_slab(ptr %spill_dir, ptr @.sp_frb, i64 274877906944, ptr %fd_frb)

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
  store i32 %is_cmp_v, ptr %p_cfp_c, align 4

  ; Worker-local 256-state batch buffer (allocated once; inherited as private pages by children)
  %lbuf_bytes = mul i64 256, %sb
  %lbuf = alloca i8, i64 %lbuf_bytes, align 16

  ; Emit initial states into front_a (active_front=0 -> next_front is front_b, so point ctx.next_front = front_a)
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
  store i32 %is_cmp_v, ptr %ic10, align 4

  call void @aot_emit_init(ptr %init_ctx)
  call void @aot_bfs_flush(ptr %init_ctx)

  %init_gen = load i64, ptr %ic6, align 8
  %init_dist = load i64, ptr %ic7, align 8
  %p_tgen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 7
  %p_tdist = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 8
  store i64 %init_gen, ptr %p_tgen, align 8
  store i64 %init_dist, ptr %p_tdist, align 8
  %p_nlen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 5
  %init_nlen = load i64, ptr %p_nlen, align 8
  %p_clen = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 4
  store i64 %init_nlen, ptr %p_clen, align 8
  store i64 0, ptr %p_nlen, align 8

  ; Check if initial state violated invariant
  %p_ec = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 13
  %ec0 = load i32, ptr %p_ec, align 4
  %err0 = icmp ne i32 %ec0, 0
  br i1 %err0, label %report_only, label %spawn_workers

spawn_workers:
  %pids = alloca [128 x i32], align 4
  %need_fork = icmp sgt i32 %nw, 1
  br i1 %need_fork, label %fork_loop, label %bfs_start

fork_loop:
  %fi = phi i32 [ 1, %spawn_workers ], [ %fi1, %fork_parent ]
  %fdone = icmp sge i32 %fi, %nw
  br i1 %fdone, label %bfs_start, label %do_fork

do_fork:
  %pid = call i32 @sys_fork()
  %is_child = icmp eq i32 %pid, 0
  br i1 %is_child, label %child_entry, label %fork_parent

child_entry:
  call void @aot_child_loop(ptr %ctrl, ptr %lbuf)
  unreachable

fork_parent:
  %fi64 = sext i32 %fi to i64
  %pp = getelementptr inbounds [128 x i32], ptr %pids, i64 0, i64 %fi64
  store i32 %pid, ptr %pp, align 4
  %fi1 = add i32 %fi, 1
  br label %fork_loop

bfs_start:
  %last_prog_p = alloca i64, align 8
  store i64 %t0, ptr %last_prog_p, align 8
  br label %bfs_level

bfs_level:
  %depth = phi i64 [ 1, %bfs_start ], [ %depth_next, %level_done_prog ]
  %clen = load i64, ptr %p_clen, align 8
  %empty_q = icmp sle i64 %clen, 0
  br i1 %empty_q, label %bfs_done, label %chk_depth

chk_depth:
  %has_md = icmp sgt i64 %max_depth, 0
  %hit_md = icmp sge i64 %depth, %max_depth
  %stop_md = and i1 %has_md, %hit_md
  br i1 %stop_md, label %bfs_done, label %chk_grow_fp

chk_grow_fp:
  ; Fixed pre-sized fp table (--compact or --fp-bits) never rehashes
  br i1 %fixed_fp, label %run_level, label %chk_grow_dyn

chk_grow_dyn:
  ; Grow fp table if distinct + clen*4 > fp_cap * 5 / 8 (up to 2^34 = 17.18B slots = 128 GiB)
  %tdist_now = load i64, ptr %p_tdist, align 8
  %fcap_now = load i64, ptr %p_fcap, align 8
  %can_grow = icmp slt i64 %fcap_now, 17179869184
  br i1 %can_grow, label %chk_thresh, label %run_level

chk_thresh:
  ; threshold = fcap_now * 5 / 8; assume up to 4x branching per level
  %f5 = mul i64 %fcap_now, 5
  %thresh = lshr i64 %f5, 3
  %clen4 = shl i64 %clen, 2
  %est = add i64 %tdist_now, %clen4
  %need_grow = icmp sgt i64 %est, %thresh
  br i1 %need_grow, label %do_grow, label %run_level

do_grow:
  %new_cap = shl i64 %fcap_now, 1
  %new_mask = sub i64 %new_cap, 1
  %p_ocap = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 15
  store i64 %fcap_now, ptr %p_ocap, align 8
  %p_rcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 16
  store i64 0, ptr %p_rcur, align 8
  store i64 %new_cap, ptr %p_fcap, align 8
  store i64 %new_mask, ptr %p_fmsk, align 8
  %afp_old = load i32, ptr %p_afp, align 4
  %afp_new = xor i32 %afp_old, 1
  store i32 %afp_new, ptr %p_afp, align 4
  call void @aot_dispatch_epoch(ptr %ctrl, i32 2, ptr %lbuf)
  ; Immediately return old fp slab physical pages to OS
  %old_is_fpa = icmp eq i32 %afp_old, 0
  %old_fp_ptr = select i1 %old_is_fpa, ptr %fpa, ptr %fpb
  %old_fp_bytes = shl i64 %fcap_now, 3
  call i32 @sys_madvise_dontneed(ptr %old_fp_ptr, i64 %old_fp_bytes)
  br label %chk_grow_fp

run_level:
  %p_wcur = getelementptr inbounds %AotCtrl, ptr %ctrl, i32 0, i32 6
  store i64 0, ptr %p_wcur, align 8
  store i64 0, ptr %p_nlen, align 8
  call void @aot_dispatch_epoch(ptr %ctrl, i32 1, ptr %lbuf)

  %ec_lvl = load i32, ptr %p_ec, align 4
  %has_err_lvl = icmp ne i32 %ec_lvl, 0
  br i1 %has_err_lvl, label %bfs_done, label %advance_front

advance_front:
  %nlen = load i64, ptr %p_nlen, align 8
  %no_next = icmp sle i64 %nlen, 0
  br i1 %no_next, label %bfs_done, label %level_cont

level_cont:
  ; Reclaim completed frontier's physical RAM immediately
  %afr_old = load i32, ptr %p_afr, align 4
  %old_is_fra = icmp eq i32 %afr_old, 0
  %old_fr_ptr = select i1 %old_is_fra, ptr %fra, ptr %frb
  %old_fr_bytes = mul i64 %clen, %sb
  %has_fr_bytes = icmp sgt i64 %old_fr_bytes, 0
  br i1 %has_fr_bytes, label %do_madv_fr, label %swap_fr

do_madv_fr:
  call i32 @sys_madvise_dontneed(ptr %old_fr_ptr, i64 %old_fr_bytes)
  br label %swap_fr

swap_fr:
  store i64 %nlen, ptr %p_clen, align 8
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
  br label %level_done_prog

level_done_prog:
  br label %bfs_level

bfs_done:
  %final_depth = phi i64 [ %depth, %bfs_level ], [ %depth, %chk_depth ], [ %depth, %run_level ], [ %depth, %advance_front ]
  %qleft = phi i64 [ 0, %bfs_level ], [ %clen, %chk_depth ], [ 0, %run_level ], [ 0, %advance_front ]

  ; Shut down forked workers
  %had_fork = icmp sgt i32 %nw, 1
  br i1 %had_fork, label %shutdown_workers, label %report

shutdown_workers:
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
  %wi_s = phi i32 [ 1, %shutdown_workers ], [ %wi_s1, %wait_next ]
  %wdone = icmp sge i32 %wi_s, %nw
  br i1 %wdone, label %report, label %wait_next

wait_next:
  %wi_s64 = sext i32 %wi_s to i64
  %wpp = getelementptr inbounds [128 x i32], ptr %pids, i64 0, i64 %wi_s64
  %wpid = load i32, ptr %wpp, align 4
  call i32 @sys_wait4(i32 %wpid, ptr %wstat)
  %wi_s1 = add i32 %wi_s, 1
  br label %wait_loop

report_only:
  br label %report

report:
  %rep_depth = phi i64 [ %final_depth, %bfs_done ], [ %final_depth, %wait_loop ], [ 1, %report_only ]
  %rep_qleft = phi i64 [ %qleft, %bfs_done ], [ %qleft, %wait_loop ], [ 0, %report_only ]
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

  ; Reclaim spill file disk blocks cleanly on exit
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
  br i1 %has_s3, label %cl_s3, label %ret_final
cl_s3:
  call i32 @sys_ftruncate(i32 %sfd3, i64 0)
  call i32 @sys_close(i32 %sfd3)
  br label %ret_final
ret_final:
  ret i32 %ec_fin
}
