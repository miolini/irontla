; IronTLA no_std Runtime - 64-bit Hashing, Fingerprint Hash Set & String Interner
; Target-independent 64-bit LLVM IR (inherits triple/datalayout from runtime/sys_*.ll).

%Arena = type { ptr, i64, i64 }
%FpSet = type { ptr, i64, i64, i1 }
%InternEntry = type { ptr, i64, i64 }

declare ptr  @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset)
declare ptr  @sys_mmap_shared(i64 %len)
declare ptr  @sys_mmap_file(i32 %fd, i64 %len)
declare i32  @sys_munmap(ptr %addr, i64 %len)
declare i32  @sys_open(ptr %path, i32 %flags, i32 %mode)
declare i32  @sys_close(i32 %fd)
declare i32  @sys_ftruncate(i32 %fd, i64 %len)
declare i32  @arena_init(ptr %arena, i64 %cap)
declare ptr  @arena_alloc(ptr %arena, i64 %size)
declare ptr  @rt_memcpy(ptr %dst, ptr %src, i64 %n)
declare i1   @rt_streq(ptr %a, i64 %alen, ptr %b, i64 %blen)
declare void @llvm.prefetch.p0(ptr nocapture readonly, i32 immarg, i32 immarg, i32 immarg)
declare i32  @llvm.cttz.i32(i32, i1 immarg)
declare i64  @llvm.fshl.i64(i64, i64, i64)

; ---------------------------------------------------------------------------
; 64-bit Hashing: FNV-1a, SplitMix64 Finalizer, Combined Byte Hash
; ---------------------------------------------------------------------------

define i64 @fnv1a_64(ptr %data, i64 %len) {
entry:
  ; FNV-1a 64-bit offset basis: 0xcbf29ce484222325 = -3750763034362895579
  %empty = icmp sle i64 %len, 0
  br i1 %empty, label %done_empty, label %loop

done_empty:
  ret i64 -3750763034362895579

loop:
  %i = phi i64 [ 0, %entry ], [ %next_i, %loop ]
  %h = phi i64 [ -3750763034362895579, %entry ], [ %h2, %loop ]
  %p = getelementptr inbounds i8, ptr %data, i64 %i
  %b = load i8, ptr %p, align 1
  %b64 = zext i8 %b to i64
  %h1 = xor i64 %h, %b64
  ; FNV-1a 64-bit prime: 0x100000001b3 = 1099511628211
  %h2 = mul i64 %h1, 1099511628211
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %len
  br i1 %more, label %loop, label %done

done:
  ret i64 %h2
}

define i64 @hash_mix64(i64 %x) {
entry:
  %s1 = lshr i64 %x, 30
  %x1 = xor i64 %x, %s1
  ; 0xbf58476d1ce4e5b9 = -4658895280553007687
  %x2 = mul i64 %x1, -4658895280553007687
  %s2 = lshr i64 %x2, 27
  %x3 = xor i64 %x2, %s2
  ; 0x94d049bb133111eb = -7723592293110705685
  %x4 = mul i64 %x3, -7723592293110705685
  %s3 = lshr i64 %x4, 31
  %x5 = xor i64 %x4, %s3
  ret i64 %x5
}

; Word-at-a-time 64-bit hash_bytes using hardware rotate (@llvm.fshl.i64 -> x86_64 rorx/rolq)
define i64 @hash_bytes(ptr %data, i64 %len) {
entry:
  %h0 = xor i64 %len, -3750763034362895579
  br label %w8_loop

w8_loop:
  %i = phi i64 [ 0, %entry ], [ %i_n, %w8_body ]
  %h = phi i64 [ %h0, %entry ], [ %h_n, %w8_body ]
  %e8 = add i64 %i, 8
  %ok8 = icmp sle i64 %e8, %len
  br i1 %ok8, label %w8_body, label %tail_loop

w8_body:
  %wp = getelementptr inbounds i8, ptr %data, i64 %i
  %w = load i64, ptr %wp, align 1
  %wm = mul i64 %w, -7046029254386353131
  %wr = call i64 @llvm.fshl.i64(i64 %wm, i64 %wm, i64 31)
  %hx = xor i64 %h, %wr
  %hr = call i64 @llvm.fshl.i64(i64 %hx, i64 %hx, i64 27)
  %h_n = mul i64 %hr, -4658895280553007687
  %i_n = add nuw nsw i64 %i, 8
  br label %w8_loop

tail_loop:
  %ti = phi i64 [ %i, %w8_loop ], [ %ti_n, %tail_body ]
  %th = phi i64 [ %h, %w8_loop ], [ %th_n, %tail_body ]
  %tok = icmp slt i64 %ti, %len
  br i1 %tok, label %tail_body, label %done

tail_body:
  %tp = getelementptr inbounds i8, ptr %data, i64 %ti
  %tb = load i8, ptr %tp, align 1
  %tb64 = zext i8 %tb to i64
  %th1 = xor i64 %th, %tb64
  %th_n = mul i64 %th1, 1099511628211
  %ti_n = add nuw nsw i64 %ti, 1
  br label %tail_loop

done:
  %m = call i64 @hash_mix64(i64 %th)
  ret i64 %m
}

define i64 @hash_combine(i64 %h1, i64 %h2) {
entry:
  ; Hardware rotate (@llvm.fshl.i64 -> x86_64 BMI2 rorx / rolq) + golden ratio mixer
  %r1 = call i64 @llvm.fshl.i64(i64 %h1, i64 %h1, i64 27)
  %t1 = add i64 %h2, -7046029254386353131
  %x = xor i64 %r1, %t1
  %m = call i64 @hash_mix64(i64 %x)
  ret i64 %m
}

; ---------------------------------------------------------------------------
; AVX2 32-way SwissTable 64-bit Fingerprint Hash Set (%FpSet, 87.5% load)
; Layout of mmap'd table: [cap x i64 keys] followed by [cap x i8 ctrl tags].
; Control tag: 0x80 (-128) = empty; 0x00..0x7F = 7-bit H2 hash tag (h >> 57).
; Offset 25 of %FpSet (tail padding) stores i8 is_swiss: 1=SwissTable, 0=atomic.
; ---------------------------------------------------------------------------

define internal void @swiss_ctrl_fill_empty(ptr %ctrl, i64 %cap) #0 {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next_i, %loop ]
  %p = getelementptr inbounds i8, ptr %ctrl, i64 %i
  store <32 x i8> <i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128, i8 -128>, ptr %p, align 32
  %next_i = add nuw nsw i64 %i, 32
  %more = icmp slt i64 %next_i, %cap
  br i1 %more, label %loop, label %done

done:
  ret void
}

define internal i64 @next_pow2(i64 %n, i64 %min_cap) {
entry:
  %gt_min = icmp sgt i64 %n, %min_cap
  %target = select i1 %gt_min, i64 %n, i64 %min_cap
  br label %loop

loop:
  %p = phi i64 [ %min_cap, %entry ], [ %p2, %step ]
  %done = icmp sge i64 %p, %target
  br i1 %done, label %ret_p, label %step

step:
  %p2 = shl i64 %p, 1
  br label %loop

ret_p:
  ret i64 %p
}

define i32 @fp_set_init(ptr %set, i64 %init_cap) {
entry:
  %cap = call i64 @next_pow2(i64 %init_cap, i64 1024)
  %keys_bytes = shl i64 %cap, 3
  %total_bytes = add i64 %keys_bytes, %cap
  %tbl = call ptr @sys_mmap(ptr null, i64 %total_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %tbl, null
  br i1 %is_null, label %fail, label %ok

ok:
  %ctrl = getelementptr inbounds i8, ptr %tbl, i64 %keys_bytes
  call void @swiss_ctrl_fill_empty(ptr %ctrl, i64 %cap)
  %p_tbl   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %p_swiss = getelementptr inbounds i8, ptr %set, i64 25
  store ptr %tbl, ptr %p_tbl, align 8
  store i64 %cap, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_zero, align 1
  store i8 1, ptr %p_swiss, align 1
  ret i32 0

fail:
  ret i32 -1
}

; Disk-backed SwissTable %FpSet (mmap'd file for multi-GB fingerprint sets).
; Opens/creates %path_cstr (O_RDWR|O_CREAT|O_TRUNC = 1538, mode 0644 = 420),
; ftruncates to 16KB-aligned SwissTable size, mmaps via @sys_mmap_file,
; and initializes empty 0x80 control bytes.
define i32 @fp_set_init_file(ptr %set, ptr %path_cstr, i64 %cap_pow2) {
entry:
  %cap = call i64 @next_pow2(i64 %cap_pow2, i64 1024)
  %keys_bytes = shl i64 %cap, 3
  %raw_bytes = add i64 %keys_bytes, %cap
  %tmp = add i64 %raw_bytes, 16383
  %total_bytes = and i64 %tmp, -16384
  %fd = call i32 @sys_open(ptr %path_cstr, i32 1538, i32 420)
  %open_bad = icmp slt i32 %fd, 0
  br i1 %open_bad, label %fail, label %do_trunc

do_trunc:
  %trc = call i32 @sys_ftruncate(i32 %fd, i64 %total_bytes)
  %trunc_bad = icmp slt i32 %trc, 0
  br i1 %trunc_bad, label %fail_close, label %do_mmap

do_mmap:
  %tbl = call ptr @sys_mmap_file(i32 %fd, i64 %total_bytes)
  %crc = call i32 @sys_close(i32 %fd)
  %is_null = icmp eq ptr %tbl, null
  br i1 %is_null, label %fail, label %ok

ok:
  %ctrl = getelementptr inbounds i8, ptr %tbl, i64 %keys_bytes
  call void @swiss_ctrl_fill_empty(ptr %ctrl, i64 %cap)
  %p_tbl   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %p_swiss = getelementptr inbounds i8, ptr %set, i64 25
  store ptr %tbl, ptr %p_tbl, align 8
  store i64 %cap, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_zero, align 1
  store i8 1, ptr %p_swiss, align 1
  ret i32 0

fail_close:
  %crc2 = call i32 @sys_close(i32 %fd)
  br label %fail

fail:
  ret i32 -1
}

define internal i32 @fp_set_grow(ptr %set) {
entry:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %old_tbl = load ptr, ptr %p_tbl, align 8
  %old_cap = load i64, ptr %p_cap, align 8
  %old_keys_bytes = shl i64 %old_cap, 3
  %old_ctrl = getelementptr inbounds i8, ptr %old_tbl, i64 %old_keys_bytes
  %new_cap = shl i64 %old_cap, 1
  %new_keys_bytes = shl i64 %new_cap, 3
  %new_total_bytes = add i64 %new_keys_bytes, %new_cap
  %new_tbl = call ptr @sys_mmap(ptr null, i64 %new_total_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %new_tbl, null
  br i1 %is_null, label %fail, label %rehash_init

rehash_init:
  %new_ctrl = getelementptr inbounds i8, ptr %new_tbl, i64 %new_keys_bytes
  call void @swiss_ctrl_fill_empty(ptr %new_ctrl, i64 %new_cap)
  %num_groups = lshr i64 %new_cap, 5
  %gmask = sub i64 %num_groups, 1
  br label %outer

outer:
  %i = phi i64 [ 0, %rehash_init ], [ %next_i, %outer_next ]
  %old_cp = getelementptr inbounds i8, ptr %old_ctrl, i64 %i
  %old_tag = load i8, ptr %old_cp, align 1
  %is_empty = icmp slt i8 %old_tag, 0
  br i1 %is_empty, label %outer_next, label %probe_init

probe_init:
  %slot_p = getelementptr inbounds i64, ptr %old_tbl, i64 %i
  %val = load i64, ptr %slot_p, align 8
  %h = call i64 @hash_mix64(i64 %val)
  %h2_64 = lshr i64 %h, 57
  %h2 = trunc i64 %h2_64 to i8
  %g0 = and i64 %h, %gmask
  br label %probe_group

probe_group:
  %g = phi i64 [ %g0, %probe_init ], [ %g_next, %next_group ]
  %step = phi i64 [ 0, %probe_init ], [ %step_next, %next_group ]
  %base = shl i64 %g, 5
  %gp = getelementptr inbounds i8, ptr %new_ctrl, i64 %base
  %cvec = load <32 x i8>, ptr %gp, align 32
  %empty_vec = icmp slt <32 x i8> %cvec, zeroinitializer
  %emask = bitcast <32 x i1> %empty_vec to i32
  %has_empty = icmp ne i32 %emask, 0
  br i1 %has_empty, label %place, label %next_group

next_group:
  %step_next = add nuw nsw i64 %step, 1
  %g_add = add i64 %g, %step_next
  %g_next = and i64 %g_add, %gmask
  br label %probe_group

place:
  %ez = call i32 @llvm.cttz.i32(i32 %emask, i1 true)
  %ez64 = zext i32 %ez to i64
  %eslot = or i64 %base, %ez64
  %nkp = getelementptr inbounds i64, ptr %new_tbl, i64 %eslot
  %ncp = getelementptr inbounds i8, ptr %new_ctrl, i64 %eslot
  store i64 %val, ptr %nkp, align 8
  store i8 %h2, ptr %ncp, align 1
  br label %outer_next

outer_next:
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %old_cap
  br i1 %more, label %outer, label %commit

commit:
  %old_total_bytes = add i64 %old_keys_bytes, %old_cap
  %rc = call i32 @sys_munmap(ptr %old_tbl, i64 %old_total_bytes)
  store ptr %new_tbl, ptr %p_tbl, align 8
  store i64 %new_cap, ptr %p_cap, align 8
  ret i32 0

fail:
  ret i32 -1
}

; Returns 1 if newly inserted, 0 if already present (or -1 on OOM grow failure).
define i32 @fp_set_insert(ptr %set, i64 %fp) {
entry:
  %is_zero = icmp eq i64 %fp, 0
  br i1 %is_zero, label %handle_zero, label %check_load

handle_zero:
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %hz = load i1, ptr %p_zero, align 1
  br i1 %hz, label %ret_dup, label %set_zero

set_zero:
  store i1 true, ptr %p_zero, align 1
  %p_cnt0 = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %c0 = load i64, ptr %p_cnt0, align 8
  %c1 = add i64 %c0, 1
  store i64 %c1, ptr %p_cnt0, align 8
  ret i32 1

check_load:
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %cap0 = load i64, ptr %p_cap, align 8
  %cnt0 = load i64, ptr %p_cnt, align 8
  ; 87.5% load factor (7/8)
  %eighth = lshr i64 %cap0, 3
  %max_load = sub i64 %cap0, %eighth
  %need_grow = icmp sge i64 %cnt0, %max_load
  br i1 %need_grow, label %do_grow, label %probe_start

do_grow:
  %grc = call i32 @fp_set_grow(ptr %set)
  %gfail = icmp slt i32 %grc, 0
  br i1 %gfail, label %ret_err, label %probe_start

probe_start:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %keys_bytes = shl i64 %cap, 3
  %ctrl = getelementptr inbounds i8, ptr %tbl, i64 %keys_bytes
  %num_groups = lshr i64 %cap, 5
  %gmask = sub i64 %num_groups, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %h2_64 = lshr i64 %h, 57
  %h2 = trunc i64 %h2_64 to i8
  %h2_ins = insertelement <32 x i8> poison, i8 %h2, i32 0
  %h2_vec = shufflevector <32 x i8> %h2_ins, <32 x i8> poison, <32 x i32> zeroinitializer
  %g0 = and i64 %h, %gmask
  br label %probe_group

probe_group:
  %g = phi i64 [ %g0, %probe_start ], [ %g_next, %next_group ]
  %step = phi i64 [ 0, %probe_start ], [ %step_next, %next_group ]
  %base = shl i64 %g, 5
  %gp = getelementptr inbounds i8, ptr %ctrl, i64 %base
  %cvec = load <32 x i8>, ptr %gp, align 32
  %eq_vec = icmp eq <32 x i8> %cvec, %h2_vec
  %mmask0 = bitcast <32 x i1> %eq_vec to i32
  %has_match = icmp ne i32 %mmask0, 0
  br i1 %has_match, label %match_loop, label %check_empty

match_loop:
  %mmask = phi i32 [ %mmask0, %probe_group ], [ %mmask_next, %match_next ]
  %tz = call i32 @llvm.cttz.i32(i32 %mmask, i1 true)
  %tz64 = zext i32 %tz to i64
  %slot = or i64 %base, %tz64
  %kp = getelementptr inbounds i64, ptr %tbl, i64 %slot
  %cur = load i64, ptr %kp, align 8
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %ret_dup, label %match_next

match_next:
  %mm1 = sub i32 %mmask, 1
  %mmask_next = and i32 %mmask, %mm1
  %more_m = icmp ne i32 %mmask_next, 0
  br i1 %more_m, label %match_loop, label %check_empty

check_empty:
  %empty_vec = icmp slt <32 x i8> %cvec, zeroinitializer
  %emask = bitcast <32 x i1> %empty_vec to i32
  %has_empty = icmp ne i32 %emask, 0
  br i1 %has_empty, label %insert_new, label %next_group

next_group:
  %step_next = add nuw nsw i64 %step, 1
  %g_add = add i64 %g, %step_next
  %g_next = and i64 %g_add, %gmask
  br label %probe_group

insert_new:
  %ez = call i32 @llvm.cttz.i32(i32 %emask, i1 true)
  %ez64 = zext i32 %ez to i64
  %eslot = or i64 %base, %ez64
  %ekp = getelementptr inbounds i64, ptr %tbl, i64 %eslot
  %ecp = getelementptr inbounds i8, ptr %ctrl, i64 %eslot
  store i64 %fp, ptr %ekp, align 8
  store i8 %h2, ptr %ecp, align 1
  %cnt_cur = load i64, ptr %p_cnt, align 8
  %cnt_new = add i64 %cnt_cur, 1
  store i64 %cnt_new, ptr %p_cnt, align 8
  ret i32 1

ret_dup:
  ret i32 0

ret_err:
  ret i32 -1
}

; Returns 1 if present, 0 if not.
define i32 @fp_set_contains(ptr %set, i64 %fp) {
entry:
  %is_zero = icmp eq i64 %fp, 0
  br i1 %is_zero, label %check_zero, label %probe_start

check_zero:
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %hz = load i1, ptr %p_zero, align 1
  %rz = zext i1 %hz to i32
  ret i32 %rz

probe_start:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %keys_bytes = shl i64 %cap, 3
  %ctrl = getelementptr inbounds i8, ptr %tbl, i64 %keys_bytes
  %num_groups = lshr i64 %cap, 5
  %gmask = sub i64 %num_groups, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %h2_64 = lshr i64 %h, 57
  %h2 = trunc i64 %h2_64 to i8
  %h2_ins = insertelement <32 x i8> poison, i8 %h2, i32 0
  %h2_vec = shufflevector <32 x i8> %h2_ins, <32 x i8> poison, <32 x i32> zeroinitializer
  %g0 = and i64 %h, %gmask
  br label %probe_group

probe_group:
  %g = phi i64 [ %g0, %probe_start ], [ %g_next, %next_group ]
  %step = phi i64 [ 0, %probe_start ], [ %step_next, %next_group ]
  %base = shl i64 %g, 5
  %gp = getelementptr inbounds i8, ptr %ctrl, i64 %base
  %cvec = load <32 x i8>, ptr %gp, align 32
  %eq_vec = icmp eq <32 x i8> %cvec, %h2_vec
  %mmask0 = bitcast <32 x i1> %eq_vec to i32
  %has_match = icmp ne i32 %mmask0, 0
  br i1 %has_match, label %match_loop, label %check_empty

match_loop:
  %mmask = phi i32 [ %mmask0, %probe_group ], [ %mmask_next, %match_next ]
  %tz = call i32 @llvm.cttz.i32(i32 %mmask, i1 true)
  %tz64 = zext i32 %tz to i64
  %slot = or i64 %base, %tz64
  %kp = getelementptr inbounds i64, ptr %tbl, i64 %slot
  %cur = load i64, ptr %kp, align 8
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %found, label %match_next

match_next:
  %mm1 = sub i32 %mmask, 1
  %mmask_next = and i32 %mmask, %mm1
  %more_m = icmp ne i32 %mmask_next, 0
  br i1 %more_m, label %match_loop, label %check_empty

check_empty:
  %empty_vec = icmp slt <32 x i8> %cvec, zeroinitializer
  %emask = bitcast <32 x i1> %empty_vec to i32
  %has_empty = icmp ne i32 %emask, 0
  br i1 %has_empty, label %not_found, label %next_group

next_group:
  %step_next = add nuw nsw i64 %step, 1
  %g_add = add i64 %g, %step_next
  %g_next = and i64 %g_add, %gmask
  br label %probe_group

found:
  ret i32 1

not_found:
  ret i32 0
}

define i64 @fp_set_count(ptr %set) {
entry:
  %p_cnt = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %cnt = load i64, ptr %p_cnt, align 8
  ret i64 %cnt
}

define void @fp_set_free(ptr %set) {
entry:
  %p_tbl   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %p_swiss = getelementptr inbounds i8, ptr %set, i64 25
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %has_tbl = icmp ne ptr %tbl, null
  %has_cap = icmp sgt i64 %cap, 0
  %do_unmap = and i1 %has_tbl, %has_cap
  br i1 %do_unmap, label %unmap, label %clear

unmap:
  %keys_bytes = shl i64 %cap, 3
  %is_sw = load i8, ptr %p_swiss, align 1
  %sw_flag = icmp ne i8 %is_sw, 0
  %sw_bytes = add i64 %keys_bytes, %cap
  %bytes = select i1 %sw_flag, i64 %sw_bytes, i64 %keys_bytes
  %rc = call i32 @sys_munmap(ptr %tbl, i64 %bytes)
  br label %clear

clear:
  store ptr null, ptr %p_tbl, align 8
  store i64 0, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_zero, align 1
  store i8 0, ptr %p_swiss, align 1
  ret void
}

; ---------------------------------------------------------------------------
; Lock-Free Atomic Fingerprint Hash Set (for multiprocess MAP_SHARED BFS)
; ---------------------------------------------------------------------------

define i32 @fp_set_init_shared(ptr %set, i64 %cap_pow2) {
entry:
  %cap = call i64 @next_pow2(i64 %cap_pow2, i64 1024)
  %bytes = shl i64 %cap, 3
  %tbl = call ptr @sys_mmap_shared(i64 %bytes)
  %is_null = icmp eq ptr %tbl, null
  br i1 %is_null, label %fail, label %ok

ok:
  %p_tbl   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %p_swiss = getelementptr inbounds i8, ptr %set, i64 25
  store ptr %tbl, ptr %p_tbl, align 8
  store i64 %cap, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_zero, align 1
  store i8 0, ptr %p_swiss, align 1
  ret i32 0

fail:
  ret i32 -1
}

; Barrier-grown shared %FpSet: called by parent at BFS level barrier when count*10 >= cap*7.
; Allocates 2*cap MAP_SHARED table, rehashes all non-zero entries, unmaps old table, updates %set.
; Returns 0 on success, -1 on OOM (leaving old table intact).
define i32 @fp_set_grow_shared(ptr %set) {
entry:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %old_tbl = load ptr, ptr %p_tbl, align 8
  %old_cap = load i64, ptr %p_cap, align 8
  %tbl_bad = icmp eq ptr %old_tbl, null
  %cap_bad = icmp sle i64 %old_cap, 0
  %bad = or i1 %tbl_bad, %cap_bad
  br i1 %bad, label %fail, label %alloc_new

alloc_new:
  %new_cap = shl i64 %old_cap, 1
  %ovf = icmp sle i64 %new_cap, %old_cap
  br i1 %ovf, label %fail, label %do_mmap

do_mmap:
  %new_bytes = shl i64 %new_cap, 3
  %new_tbl = call ptr @sys_mmap_shared(i64 %new_bytes)
  %is_null = icmp eq ptr %new_tbl, null
  br i1 %is_null, label %fail, label %rehash_init

rehash_init:
  %new_mask = sub i64 %new_cap, 1
  br label %outer

outer:
  %i = phi i64 [ 0, %rehash_init ], [ %next_i, %outer_next ]
  %sp = getelementptr inbounds i64, ptr %old_tbl, i64 %i
  %val = load i64, ptr %sp, align 8
  %is_empty = icmp eq i64 %val, 0
  br i1 %is_empty, label %outer_next, label %probe_init

probe_init:
  %h = call i64 @hash_mix64(i64 %val)
  %idx0 = and i64 %h, %new_mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_init ], [ %idx_next, %probe_adv ]
  %np = getelementptr inbounds i64, ptr %new_tbl, i64 %idx
  %cur = load i64, ptr %np, align 8
  %slot_empty = icmp eq i64 %cur, 0
  br i1 %slot_empty, label %place, label %probe_adv

probe_adv:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %new_mask
  br label %probe

place:
  store i64 %val, ptr %np, align 8
  br label %outer_next

outer_next:
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %old_cap
  br i1 %more, label %outer, label %commit

commit:
  %old_bytes = shl i64 %old_cap, 3
  %urc = call i32 @sys_munmap(ptr %old_tbl, i64 %old_bytes)
  store ptr %new_tbl, ptr %p_tbl, align 8
  store i64 %new_cap, ptr %p_cap, align 8
  ret i32 0

fail:
  ret i32 -1
}

; Barrier-grown reset of shared %FpSet: doubles cap into a fresh zeroed MAP_SHARED table,
; unmaps the old table, and resets cnt=0, has_zero=false so the caller can rebuild from
; states_buf without preserving orphaned partial-orbit fingerprints.
; Returns 0 on success, -1 on OOM (leaving old table intact).
define i32 @fp_set_reset_grow_shared(ptr %set) {
entry:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_hz  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %old_tbl = load ptr, ptr %p_tbl, align 8
  %old_cap = load i64, ptr %p_cap, align 8
  %tbl_bad = icmp eq ptr %old_tbl, null
  %cap_bad = icmp sle i64 %old_cap, 0
  %bad = or i1 %tbl_bad, %cap_bad
  br i1 %bad, label %fail, label %alloc_new

alloc_new:
  %new_cap = shl i64 %old_cap, 1
  %ovf = icmp sle i64 %new_cap, %old_cap
  br i1 %ovf, label %fail, label %do_mmap

do_mmap:
  %new_bytes = shl i64 %new_cap, 3
  %new_tbl = call ptr @sys_mmap_shared(i64 %new_bytes)
  %is_null = icmp eq ptr %new_tbl, null
  br i1 %is_null, label %fail, label %commit

commit:
  %old_bytes = shl i64 %old_cap, 3
  %urc = call i32 @sys_munmap(ptr %old_tbl, i64 %old_bytes)
  store ptr %new_tbl, ptr %p_tbl, align 8
  store i64 %new_cap, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_hz, align 1
  ret i32 0

fail:
  ret i32 -1
}

; Lock-free atomic insert (fixed-capacity table).
; Returns 1 if newly inserted, 0 if already present, -1 if table is full.
define i32 @fp_set_insert_atomic(ptr %set, i64 %fp) {
entry:
  %is_zero = icmp eq i64 %fp, 0
  br i1 %is_zero, label %handle_zero, label %probe_start

handle_zero:
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %old_z = atomicrmw xchg ptr %p_zero, i8 1 acq_rel, align 1
  %was_zero = icmp eq i8 %old_z, 0
  br i1 %was_zero, label %inc_zero, label %ret_dup

inc_zero:
  %p_cnt0 = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %oc0 = atomicrmw add ptr %p_cnt0, i64 1 monotonic, align 8
  ret i32 1

probe_start:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %tbl_bad = icmp eq ptr %tbl, null
  %cap_bad = icmp sle i64 %cap, 0
  %bad = or i1 %tbl_bad, %cap_bad
  br i1 %bad, label %ret_full, label %probe_init

probe_init:
  %mask = sub i64 %cap, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_init ], [ %idx_next, %advance ]
  %probes = phi i64 [ 0, %probe_init ], [ %probes_next, %advance ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %idx
  %cur = load atomic i64, ptr %sp acquire, align 8
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %ret_dup, label %check_empty

check_empty:
  %is_empty = icmp eq i64 %cur, 0
  br i1 %is_empty, label %try_cas, label %probe_step

try_cas:
  %cas = cmpxchg ptr %sp, i64 0, i64 %fp acq_rel acquire, align 8
  %ok = extractvalue { i64, i1 } %cas, 1
  br i1 %ok, label %inserted, label %cas_failed

cas_failed:
  %actual = extractvalue { i64, i1 } %cas, 0
  %same = icmp eq i64 %actual, %fp
  br i1 %same, label %ret_dup, label %probe_step

inserted:
  %p_cnt = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %oc = atomicrmw add ptr %p_cnt, i64 1 monotonic, align 8
  ret i32 1

probe_step:
  %probes_next = add nuw nsw i64 %probes, 1
  %full = icmp sge i64 %probes_next, %cap
  br i1 %full, label %ret_full, label %advance

advance:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

ret_dup:
  ret i32 0

ret_full:
  ret i32 -1
}

; Lock-free atomic insert without per-insert fpset->count cache-line contention.
; Caller accumulates returned count (1) per worker and flushes once per level.
; Returns 1 if newly inserted, 0 if already present, -1 if table is full.
define i32 @fp_set_insert_atomic_nocnt(ptr %set, i64 %fp) {
entry:
  %is_zero = icmp eq i64 %fp, 0
  br i1 %is_zero, label %handle_zero, label %probe_start

handle_zero:
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %old_z = atomicrmw xchg ptr %p_zero, i8 1 monotonic, align 1
  %was_zero = icmp eq i8 %old_z, 0
  %rz = zext i1 %was_zero to i32
  ret i32 %rz

probe_start:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %tbl_bad = icmp eq ptr %tbl, null
  %cap_bad = icmp sle i64 %cap, 0
  %bad = or i1 %tbl_bad, %cap_bad
  br i1 %bad, label %ret_full, label %probe_init

probe_init:
  %mask = sub i64 %cap, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_init ], [ %idx_next, %advance ]
  %probes = phi i64 [ 0, %probe_init ], [ %probes_next, %advance ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %idx
  %cur = load atomic i64, ptr %sp monotonic, align 8
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %ret_dup, label %check_empty

check_empty:
  %is_empty = icmp eq i64 %cur, 0
  br i1 %is_empty, label %try_cas, label %probe_step

try_cas:
  %cas = cmpxchg ptr %sp, i64 0, i64 %fp monotonic monotonic, align 8
  %ok = extractvalue { i64, i1 } %cas, 1
  br i1 %ok, label %inserted, label %cas_failed

cas_failed:
  %actual = extractvalue { i64, i1 } %cas, 0
  %same = icmp eq i64 %actual, %fp
  br i1 %same, label %ret_dup, label %probe_step

inserted:
  ret i32 1

probe_step:
  %probes_next = add nuw nsw i64 %probes, 1
  %full = icmp sge i64 %probes_next, %cap
  br i1 %full, label %ret_full, label %advance

advance:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

ret_dup:
  ret i32 0

ret_full:
  ret i32 -1
}

; Lock-free atomic lookup. Returns 1 if present, 0 if not.
define i32 @fp_set_contains_atomic(ptr %set, i64 %fp) {
entry:
  %is_zero = icmp eq i64 %fp, 0
  br i1 %is_zero, label %check_zero, label %probe_start

check_zero:
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %z = load atomic i8, ptr %p_zero monotonic, align 1
  %hz = icmp ne i8 %z, 0
  %rz = zext i1 %hz to i32
  ret i32 %rz

probe_start:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %tbl_bad = icmp eq ptr %tbl, null
  %cap_bad = icmp sle i64 %cap, 0
  %bad = or i1 %tbl_bad, %cap_bad
  br i1 %bad, label %not_found, label %probe_init

probe_init:
  %mask = sub i64 %cap, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_init ], [ %idx_next, %advance ]
  %probes = phi i64 [ 0, %probe_init ], [ %probes_next, %advance ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %idx
  %cur = load atomic i64, ptr %sp monotonic, align 8
  %empty = icmp eq i64 %cur, 0
  br i1 %empty, label %not_found, label %check_eq

check_eq:
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %found, label %probe_step

probe_step:
  %probes_next = add nuw nsw i64 %probes, 1
  %full = icmp sge i64 %probes_next, %cap
  br i1 %full, label %not_found, label %advance

advance:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

found:
  ret i32 1

not_found:
  ret i32 0
}

; ---------------------------------------------------------------------------
; Prefetch-Pipelined Batch Fingerprint Insert (Single-Process & Atomic)
; ---------------------------------------------------------------------------

define i32 @fp_set_insert_batch(ptr %set, ptr %fps, i64 %n) {
entry:
  %empty = icmp sle i64 %n, 0
  br i1 %empty, label %done, label %pre_grow_check

pre_grow_check:
  %p_tbl  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  br label %grow_loop

grow_loop:
  %cap0 = load i64, ptr %p_cap, align 8
  %cnt0 = load i64, ptr %p_cnt, align 8
  %proj = add i64 %cnt0, %n
  %eighth = lshr i64 %cap0, 3
  %max_load = sub i64 %cap0, %eighth
  %need = icmp sge i64 %proj, %max_load
  br i1 %need, label %do_grow, label %loop_init

do_grow:
  %grc = call i32 @fp_set_grow(ptr %set)
  %gbad = icmp slt i32 %grc, 0
  br i1 %gbad, label %ret_oom, label %grow_loop

loop_init:
  %tbl        = load ptr, ptr %p_tbl, align 8
  %cap        = load i64, ptr %p_cap, align 8
  %keys_bytes = shl i64 %cap, 3
  %ctrl       = getelementptr inbounds i8, ptr %tbl, i64 %keys_bytes
  %num_groups = lshr i64 %cap, 5
  %gmask      = sub i64 %num_groups, 1
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %next_i, %loop_next ]
  %ahead_i = add nuw nsw i64 %i, 8
  %has_ahead = icmp slt i64 %ahead_i, %n
  br i1 %has_ahead, label %do_prefetch, label %do_insert

do_prefetch:
  %ap = getelementptr inbounds i64, ptr %fps, i64 %ahead_i
  %afp = load i64, ptr %ap, align 8
  %ah = call i64 @hash_mix64(i64 %afp)
  %ag = and i64 %ah, %gmask
  %abase = shl i64 %ag, 5
  %actrl = getelementptr inbounds i8, ptr %ctrl, i64 %abase
  %aslot = getelementptr inbounds i64, ptr %tbl, i64 %abase
  call void @llvm.prefetch.p0(ptr %actrl, i32 1, i32 3, i32 1)
  call void @llvm.prefetch.p0(ptr %aslot, i32 1, i32 3, i32 1)
  br label %do_insert

do_insert:
  %fp_p = getelementptr inbounds i64, ptr %fps, i64 %i
  %fp = load i64, ptr %fp_p, align 8
  %is_zero = icmp eq i64 %fp, 0
  br i1 %is_zero, label %handle_zero, label %probe_start

handle_zero:
  %hz = load i1, ptr %p_zero, align 1
  br i1 %hz, label %loop_next, label %set_zero

set_zero:
  store i1 true, ptr %p_zero, align 1
  %zc0 = load i64, ptr %p_cnt, align 8
  %zc1 = add i64 %zc0, 1
  store i64 %zc1, ptr %p_cnt, align 8
  br label %loop_next

probe_start:
  %h = call i64 @hash_mix64(i64 %fp)
  %h2_64 = lshr i64 %h, 57
  %h2 = trunc i64 %h2_64 to i8
  %h2_ins = insertelement <32 x i8> poison, i8 %h2, i32 0
  %h2_vec = shufflevector <32 x i8> %h2_ins, <32 x i8> poison, <32 x i32> zeroinitializer
  %g0 = and i64 %h, %gmask
  br label %probe_group

probe_group:
  %g = phi i64 [ %g0, %probe_start ], [ %g_next, %next_group_go ]
  %step = phi i64 [ 0, %probe_start ], [ %step_next, %next_group_go ]
  %base = shl i64 %g, 5
  %gp = getelementptr inbounds i8, ptr %ctrl, i64 %base
  %cvec = load <32 x i8>, ptr %gp, align 32
  %eq_vec = icmp eq <32 x i8> %cvec, %h2_vec
  %mmask0 = bitcast <32 x i1> %eq_vec to i32
  %has_match = icmp ne i32 %mmask0, 0
  br i1 %has_match, label %match_loop, label %check_empty

match_loop:
  %mmask = phi i32 [ %mmask0, %probe_group ], [ %mmask_next, %match_next ]
  %tz = call i32 @llvm.cttz.i32(i32 %mmask, i1 true)
  %tz64 = zext i32 %tz to i64
  %slot = or i64 %base, %tz64
  %kp = getelementptr inbounds i64, ptr %tbl, i64 %slot
  %cur = load i64, ptr %kp, align 8
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %loop_next, label %match_next

match_next:
  %mm1 = sub i32 %mmask, 1
  %mmask_next = and i32 %mmask, %mm1
  %more_m = icmp ne i32 %mmask_next, 0
  br i1 %more_m, label %match_loop, label %check_empty

check_empty:
  %empty_vec = icmp slt <32 x i8> %cvec, zeroinitializer
  %emask = bitcast <32 x i1> %empty_vec to i32
  %has_empty = icmp ne i32 %emask, 0
  br i1 %has_empty, label %insert_new, label %next_group

next_group:
  %step_next = add nuw nsw i64 %step, 1
  %step_ovf = icmp uge i64 %step_next, %num_groups
  br i1 %step_ovf, label %ret_oom, label %next_group_go
next_group_go:
  %g_add = add i64 %g, %step_next
  %g_next = and i64 %g_add, %gmask
  br label %probe_group

insert_new:
  %ez = call i32 @llvm.cttz.i32(i32 %emask, i1 true)
  %ez64 = zext i32 %ez to i64
  %eslot = or i64 %base, %ez64
  %ekp = getelementptr inbounds i64, ptr %tbl, i64 %eslot
  %ecp = getelementptr inbounds i8, ptr %ctrl, i64 %eslot
  store i64 %fp, ptr %ekp, align 8
  store i8 %h2, ptr %ecp, align 1
  %c0 = load i64, ptr %p_cnt, align 8
  %c1 = add i64 %c0, 1
  store i64 %c1, ptr %p_cnt, align 8
  br label %loop_next

loop_next:
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %n
  br i1 %more, label %loop, label %done

done:
  ret i32 0

ret_oom:
  ret i32 -1
}

define i32 @fp_set_insert_batch_atomic(ptr %set, ptr %fps, i64 %n) {
entry:
  %empty = icmp sle i64 %n, 0
  br i1 %empty, label %done, label %loop_init

loop_init:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %tbl   = load ptr, ptr %p_tbl, align 8
  %cap   = load i64, ptr %p_cap, align 8
  %mask  = sub i64 %cap, 1
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %next_i, %do_cont ]
  %ahead_i = add nuw nsw i64 %i, 8
  %has_ahead = icmp slt i64 %ahead_i, %n
  br i1 %has_ahead, label %do_prefetch, label %do_insert

do_prefetch:
  %ap = getelementptr inbounds i64, ptr %fps, i64 %ahead_i
  %afp = load i64, ptr %ap, align 8
  %ah = call i64 @hash_mix64(i64 %afp)
  %aidx = and i64 %ah, %mask
  %aslot = getelementptr inbounds i64, ptr %tbl, i64 %aidx
  call void @llvm.prefetch.p0(ptr %aslot, i32 1, i32 3, i32 1)
  br label %do_insert

do_insert:
  %fp_p = getelementptr inbounds i64, ptr %fps, i64 %i
  %fp = load i64, ptr %fp_p, align 8
  %rc = call i32 @fp_set_insert_atomic(ptr %set, i64 %fp)
  %is_full = icmp slt i32 %rc, 0
  br i1 %is_full, label %ret_full, label %do_cont

do_cont:
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %n
  br i1 %more, label %loop, label %done

done:
  ret i32 0

ret_full:
  ret i32 -1
}

; Batch lock-free atomic insert without per-insert fpset->count contention.
; Returns number of newly inserted entries, or -1 if table is full.
define i64 @fp_set_insert_batch_atomic_nocnt(ptr %set, ptr %fps, i64 %n) {
entry:
  %empty = icmp sle i64 %n, 0
  br i1 %empty, label %ret_zero, label %loop_init

ret_zero:
  ret i64 0

loop_init:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %tbl   = load ptr, ptr %p_tbl, align 8
  %cap   = load i64, ptr %p_cap, align 8
  %mask  = sub i64 %cap, 1
  br label %loop

loop:
  %i = phi i64 [ 0, %loop_init ], [ %next_i, %do_cont ]
  %added = phi i64 [ 0, %loop_init ], [ %added_n, %do_cont ]
  %ahead_i = add nuw nsw i64 %i, 8
  %has_ahead = icmp slt i64 %ahead_i, %n
  br i1 %has_ahead, label %do_prefetch, label %do_insert

do_prefetch:
  %ap = getelementptr inbounds i64, ptr %fps, i64 %ahead_i
  %afp = load i64, ptr %ap, align 8
  %ah = call i64 @hash_mix64(i64 %afp)
  %aidx = and i64 %ah, %mask
  %aslot = getelementptr inbounds i64, ptr %tbl, i64 %aidx
  call void @llvm.prefetch.p0(ptr %aslot, i32 1, i32 3, i32 1)
  br label %do_insert

do_insert:
  %fp_p = getelementptr inbounds i64, ptr %fps, i64 %i
  %fp = load i64, ptr %fp_p, align 8
  %rc = call i32 @fp_set_insert_atomic_nocnt(ptr %set, i64 %fp)
  %is_full = icmp slt i32 %rc, 0
  br i1 %is_full, label %ret_full, label %do_cont

do_cont:
  %rc64 = sext i32 %rc to i64
  %added_n = add i64 %added, %rc64
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %n
  br i1 %more, label %loop, label %done

done:
  ret i64 %added_n

ret_full:
  ret i64 -1
}

; ---------------------------------------------------------------------------
; Global String Interning Table (IDs start at 1; 0 = invalid/empty)
; ---------------------------------------------------------------------------

@.intern_inited   = internal global i1 false, align 1
@.intern_arena    = internal global %Arena zeroinitializer, align 8
@.intern_entries  = internal global ptr null, align 8
@.intern_ent_cap  = internal global i64 0, align 8
@.intern_count    = internal global i64 0, align 8
@.intern_buckets  = internal global ptr null, align 8
@.intern_bkt_cap  = internal global i64 0, align 8

define internal void @intern_ensure_init() {
entry:
  %done = load i1, ptr @.intern_inited, align 1
  br i1 %done, label %ret_ok, label %init

init:
  ; 16 MB virtual reservation for interned string bytes
  %rc = call i32 @arena_init(ptr @.intern_arena, i64 16777216)
  ; Initial entries array: 1024 entries * 24 bytes = 24576 -> mmap 32768
  %ent_bytes = mul i64 1024, 24
  %ents = call ptr @sys_mmap(ptr null, i64 %ent_bytes, i32 3, i32 4098, i32 -1, i64 0)
  store ptr %ents, ptr @.intern_entries, align 8
  store i64 1024, ptr @.intern_ent_cap, align 8
  store i64 0, ptr @.intern_count, align 8
  ; Initial bucket table: 2048 i32 slots = 8192 bytes
  %bkt_bytes = shl i64 2048, 2
  %bkts = call ptr @sys_mmap(ptr null, i64 %bkt_bytes, i32 3, i32 4098, i32 -1, i64 0)
  store ptr %bkts, ptr @.intern_buckets, align 8
  store i64 2048, ptr @.intern_bkt_cap, align 8
  store i1 true, ptr @.intern_inited, align 1
  br label %ret_ok

ret_ok:
  ret void
}

define internal void @intern_grow_entries() {
entry:
  %old_ents = load ptr, ptr @.intern_entries, align 8
  %old_cap  = load i64, ptr @.intern_ent_cap, align 8
  %new_cap  = shl i64 %old_cap, 1
  %old_bytes = mul i64 %old_cap, 24
  %new_bytes = mul i64 %new_cap, 24
  %new_ents = call ptr @sys_mmap(ptr null, i64 %new_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %new_ents, null
  br i1 %is_null, label %oom, label %ok
ok:
  %cp = call ptr @rt_memcpy(ptr %new_ents, ptr %old_ents, i64 %old_bytes)
  %rc = call i32 @sys_munmap(ptr %old_ents, i64 %old_bytes)
  store ptr %new_ents, ptr @.intern_entries, align 8
  store i64 %new_cap, ptr @.intern_ent_cap, align 8
  ret void
oom:
  ret void
}

define internal void @intern_grow_buckets() {
entry:
  %old_bkts = load ptr, ptr @.intern_buckets, align 8
  %old_cap  = load i64, ptr @.intern_bkt_cap, align 8
  %new_cap  = shl i64 %old_cap, 1
  %old_bytes = shl i64 %old_cap, 2
  %new_bytes = shl i64 %new_cap, 2
  %new_bkts = call ptr @sys_mmap(ptr null, i64 %new_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %new_bkts, null
  br i1 %is_null, label %oom, label %init_rehash
oom:
  ret void
init_rehash:
  %ents = load ptr, ptr @.intern_entries, align 8
  %mask = sub i64 %new_cap, 1
  br label %outer

outer:
  %i = phi i64 [ 0, %init_rehash ], [ %next_i, %outer_next ]
  %bp = getelementptr inbounds i32, ptr %old_bkts, i64 %i
  %id = load i32, ptr %bp, align 4
  %is_empty = icmp eq i32 %id, 0
  br i1 %is_empty, label %outer_next, label %reinsert

reinsert:
  %id64 = sext i32 %id to i64
  %ep = getelementptr inbounds %InternEntry, ptr %ents, i64 %id64
  %p_hash = getelementptr inbounds %InternEntry, ptr %ep, i32 0, i32 2
  %h = load i64, ptr %p_hash, align 8
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %reinsert ], [ %idx_next, %probe_step ]
  %np = getelementptr inbounds i32, ptr %new_bkts, i64 %idx
  %cur = load i32, ptr %np, align 4
  %free = icmp eq i32 %cur, 0
  br i1 %free, label %place, label %probe_step

probe_step:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

place:
  store i32 %id, ptr %np, align 4
  br label %outer_next

outer_next:
  %next_i = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next_i, %old_cap
  br i1 %more, label %outer, label %commit

commit:
  %rc = call i32 @sys_munmap(ptr %old_bkts, i64 %old_bytes)
  store ptr %new_bkts, ptr @.intern_buckets, align 8
  store i64 %new_cap, ptr @.intern_bkt_cap, align 8
  ret void
}

; Intern string slice -> unique i32 symbol ID >= 1.
define i32 @intern_str(ptr %buf, i64 %len) {
entry:
  call void @intern_ensure_init()
  %h = call i64 @hash_bytes(ptr %buf, i64 %len)

  ; Check load factor on buckets before probing
  %cnt0 = load i64, ptr @.intern_count, align 8
  %bcap0 = load i64, ptr @.intern_bkt_cap, align 8
  %lhs = mul i64 %cnt0, 10
  %rhs = mul i64 %bcap0, 7
  %need_bgrow = icmp sge i64 %lhs, %rhs
  br i1 %need_bgrow, label %do_bgrow, label %probe_start

do_bgrow:
  call void @intern_grow_buckets()
  br label %probe_start

probe_start:
  %bkts = load ptr, ptr @.intern_buckets, align 8
  %bcap = load i64, ptr @.intern_bkt_cap, align 8
  %ents = load ptr, ptr @.intern_entries, align 8
  %mask = sub i64 %bcap, 1
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_start ], [ %idx_next, %probe_step ]
  %bp = getelementptr inbounds i32, ptr %bkts, i64 %idx
  %id = load i32, ptr %bp, align 4
  %empty = icmp eq i32 %id, 0
  br i1 %empty, label %insert_new, label %check_match

check_match:
  %id64 = sext i32 %id to i64
  %ep = getelementptr inbounds %InternEntry, ptr %ents, i64 %id64
  %p_ehash = getelementptr inbounds %InternEntry, ptr %ep, i32 0, i32 2
  %ehash = load i64, ptr %p_ehash, align 8
  %h_eq = icmp eq i64 %ehash, %h
  br i1 %h_eq, label %check_bytes, label %probe_step

check_bytes:
  %p_edata = getelementptr inbounds %InternEntry, ptr %ep, i32 0, i32 0
  %p_elen  = getelementptr inbounds %InternEntry, ptr %ep, i32 0, i32 1
  %edata = load ptr, ptr %p_edata, align 8
  %elen  = load i64, ptr %p_elen, align 8
  %eq = call i1 @rt_streq(ptr %edata, i64 %elen, ptr %buf, i64 %len)
  br i1 %eq, label %found, label %probe_step

probe_step:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

found:
  ret i32 %id

insert_new:
  %cur_cnt = load i64, ptr @.intern_count, align 8
  %new_id64 = add i64 %cur_cnt, 1
  %ecap = load i64, ptr @.intern_ent_cap, align 8
  %need_egrow = icmp sge i64 %new_id64, %ecap
  br i1 %need_egrow, label %do_egrow, label %store_entry

do_egrow:
  call void @intern_grow_entries()
  br label %store_entry

store_entry:
  %ents2 = load ptr, ptr @.intern_entries, align 8
  ; Copy string bytes into intern arena with trailing NUL byte
  %alloc_sz = add i64 %len, 1
  %copy = call ptr @arena_alloc(ptr @.intern_arena, i64 %alloc_sz)
  %cp = call ptr @rt_memcpy(ptr %copy, ptr %buf, i64 %len)
  %nul_p = getelementptr inbounds i8, ptr %copy, i64 %len
  store i8 0, ptr %nul_p, align 1

  %nep = getelementptr inbounds %InternEntry, ptr %ents2, i64 %new_id64
  %np_data = getelementptr inbounds %InternEntry, ptr %nep, i32 0, i32 0
  %np_len  = getelementptr inbounds %InternEntry, ptr %nep, i32 0, i32 1
  %np_hash = getelementptr inbounds %InternEntry, ptr %nep, i32 0, i32 2
  store ptr %copy, ptr %np_data, align 8
  store i64 %len, ptr %np_len, align 8
  store i64 %h, ptr %np_hash, align 8

  %new_id = trunc i64 %new_id64 to i32
  store i32 %new_id, ptr %bp, align 4
  store i64 %new_id64, ptr @.intern_count, align 8
  ret i32 %new_id
}

; Lookup interned string by ID (>= 1). Writes length to *out_len if non-null.
define ptr @intern_get_str(i32 %id, ptr %out_len) {
entry:
  %done = load i1, ptr @.intern_inited, align 1
  br i1 %done, label %check_id, label %fail

check_id:
  %id64 = sext i32 %id to i64
  %cnt = load i64, ptr @.intern_count, align 8
  %gt0 = icmp sgt i64 %id64, 0
  %le_cnt = icmp sle i64 %id64, %cnt
  %valid = and i1 %gt0, %le_cnt
  br i1 %valid, label %lookup, label %fail

lookup:
  %ents = load ptr, ptr @.intern_entries, align 8
  %ep = getelementptr inbounds %InternEntry, ptr %ents, i64 %id64
  %p_data = getelementptr inbounds %InternEntry, ptr %ep, i32 0, i32 0
  %p_len  = getelementptr inbounds %InternEntry, ptr %ep, i32 0, i32 1
  %data = load ptr, ptr %p_data, align 8
  %len  = load i64, ptr %p_len, align 8
  %has_out = icmp ne ptr %out_len, null
  br i1 %has_out, label %store_len, label %ret_data

store_len:
  store i64 %len, ptr %out_len, align 8
  br label %ret_data

ret_data:
  ret ptr %data

fail:
  %has_out_f = icmp ne ptr %out_len, null
  br i1 %has_out_f, label %store_zero, label %ret_null

store_zero:
  store i64 0, ptr %out_len, align 8
  br label %ret_null

ret_null:
  ret ptr null
}

attributes #0 = { "no-builtins" }
