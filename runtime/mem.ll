; IronTLA no_std Runtime - Arena Allocator, Growable Buffer & Memory Routines

%Arena = type { ptr, i64, i64 }
%Buf   = type { ptr, i64, i64 }

declare ptr @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset)
declare i32 @sys_munmap(ptr %addr, i64 %len)
declare ptr @sys_get_envp()
declare i32 @llvm.cttz.i32(i32, i1 immarg)

; ---------------------------------------------------------------------------
; no_std Memory & String Routines (AVX2 256-bit <32 x i8> vectorized; #0 nobuiltin)
; ---------------------------------------------------------------------------

define ptr @rt_memcpy(ptr %dst, ptr %src, i64 %n) #0 {
entry:
  %cmp0 = icmp sle i64 %n, 0
  br i1 %cmp0, label %done, label %v64_chk

v64_chk:
  %i64 = phi i64 [ 0, %entry ], [ %i64_n, %v64_body ]
  %e64 = add i64 %i64, 64
  %ok64 = icmp sle i64 %e64, %n
  br i1 %ok64, label %v64_body, label %v32_chk

v64_body:
  %s0 = getelementptr inbounds i8, ptr %src, i64 %i64
  %d0 = getelementptr inbounds i8, ptr %dst, i64 %i64
  %i32o = add i64 %i64, 32
  %s1 = getelementptr inbounds i8, ptr %src, i64 %i32o
  %d1 = getelementptr inbounds i8, ptr %dst, i64 %i32o
  %w0 = load <32 x i8>, ptr %s0, align 1
  %w1 = load <32 x i8>, ptr %s1, align 1
  store <32 x i8> %w0, ptr %d0, align 1
  store <32 x i8> %w1, ptr %d1, align 1
  %i64_n = add nuw nsw i64 %i64, 64
  br label %v64_chk

v32_chk:
  %e32 = add i64 %i64, 32
  %ok32 = icmp sle i64 %e32, %n
  br i1 %ok32, label %v32_body, label %w8_loop

v32_body:
  %s32 = getelementptr inbounds i8, ptr %src, i64 %i64
  %d32 = getelementptr inbounds i8, ptr %dst, i64 %i64
  %v32 = load <32 x i8>, ptr %s32, align 1
  store <32 x i8> %v32, ptr %d32, align 1
  br label %w8_loop

w8_loop:
  %i8 = phi i64 [ %i64, %v32_chk ], [ %e32, %v32_body ], [ %i8_n, %w8_body ]
  %e8 = add i64 %i8, 8
  %ok8 = icmp sle i64 %e8, %n
  br i1 %ok8, label %w8_body, label %tail_chk

w8_body:
  %s8 = getelementptr inbounds i8, ptr %src, i64 %i8
  %d8 = getelementptr inbounds i8, ptr %dst, i64 %i8
  %q8 = load i64, ptr %s8, align 1
  store i64 %q8, ptr %d8, align 1
  %i8_n = add nuw nsw i64 %i8, 8
  br label %w8_loop

tail_chk:
  %has_tail = icmp slt i64 %i8, %n
  br i1 %has_tail, label %loop, label %done

loop:
  %i = phi i64 [ %i8, %tail_chk ], [ %next, %loop ]
  %sp = getelementptr inbounds i8, ptr %src, i64 %i
  %b = load i8, ptr %sp, align 1
  %dp = getelementptr inbounds i8, ptr %dst, i64 %i
  store i8 %b, ptr %dp, align 1
  %next = add nuw nsw i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %done

done:
  ret ptr %dst
}

define ptr @rt_memset(ptr %dst, i8 %val, i64 %n) #0 {
entry:
  %cmp0 = icmp sle i64 %n, 0
  br i1 %cmp0, label %done, label %prep_vec

prep_vec:
  %ins = insertelement <32 x i8> poison, i8 %val, i32 0
  %vec = shufflevector <32 x i8> %ins, <32 x i8> poison, <32 x i32> zeroinitializer
  br label %v64_chk

v64_chk:
  %i64 = phi i64 [ 0, %prep_vec ], [ %i64_n, %v64_body ]
  %e64 = add i64 %i64, 64
  %ok64 = icmp sle i64 %e64, %n
  br i1 %ok64, label %v64_body, label %v32_chk

v64_body:
  %d0 = getelementptr inbounds i8, ptr %dst, i64 %i64
  %i32o = add i64 %i64, 32
  %d1 = getelementptr inbounds i8, ptr %dst, i64 %i32o
  store <32 x i8> %vec, ptr %d0, align 1
  store <32 x i8> %vec, ptr %d1, align 1
  %i64_n = add nuw nsw i64 %i64, 64
  br label %v64_chk

v32_chk:
  %e32 = add i64 %i64, 32
  %ok32 = icmp sle i64 %e32, %n
  br i1 %ok32, label %v32_body, label %w8_prep

v32_body:
  %d32 = getelementptr inbounds i8, ptr %dst, i64 %i64
  store <32 x i8> %vec, ptr %d32, align 1
  br label %w8_prep

w8_prep:
  %i8_0 = phi i64 [ %i64, %v32_chk ], [ %e32, %v32_body ]
  %vz = zext i8 %val to i64
  %vrep = mul i64 %vz, 72340172838076673
  br label %w8_loop

w8_loop:
  %i8 = phi i64 [ %i8_0, %w8_prep ], [ %i8_n, %w8_body ]
  %e8 = add i64 %i8, 8
  %ok8 = icmp sle i64 %e8, %n
  br i1 %ok8, label %w8_body, label %tail_chk

w8_body:
  %d8 = getelementptr inbounds i8, ptr %dst, i64 %i8
  store i64 %vrep, ptr %d8, align 1
  %i8_n = add nuw nsw i64 %i8, 8
  br label %w8_loop

tail_chk:
  %has_tail = icmp slt i64 %i8, %n
  br i1 %has_tail, label %loop, label %done

loop:
  %i = phi i64 [ %i8, %tail_chk ], [ %next, %loop ]
  %dp = getelementptr inbounds i8, ptr %dst, i64 %i
  store i8 %val, ptr %dp, align 1
  %next = add nuw nsw i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %done

done:
  ret ptr %dst
}

define i32 @rt_memcmp(ptr %a, ptr %b, i64 %n) #0 {
entry:
  %cmp0 = icmp sle i64 %n, 0
  br i1 %cmp0, label %eq, label %v32_loop

v32_loop:
  %vi = phi i64 [ 0, %entry ], [ %vi_n, %v32_cont ]
  %ve = add i64 %vi, 32
  %vok = icmp sle i64 %ve, %n
  br i1 %vok, label %v32_body, label %tail_chk

v32_body:
  %vap = getelementptr inbounds i8, ptr %a, i64 %vi
  %vbp = getelementptr inbounds i8, ptr %b, i64 %vi
  %va = load <32 x i8>, ptr %vap, align 1
  %vb = load <32 x i8>, ptr %vbp, align 1
  %veq = icmp eq <32 x i8> %va, %vb
  %vmask = bitcast <32 x i1> %veq to i32
  %vdiff = xor i32 %vmask, -1
  %has_diff = icmp ne i32 %vdiff, 0
  br i1 %has_diff, label %v32_diff, label %v32_cont

v32_diff:
  %tz = call i32 @llvm.cttz.i32(i32 %vdiff, i1 true)
  %tz64 = zext i32 %tz to i64
  %di = add i64 %vi, %tz64
  %dap = getelementptr inbounds i8, ptr %a, i64 %di
  %dbp = getelementptr inbounds i8, ptr %b, i64 %di
  %dav = load i8, ptr %dap, align 1
  %dbv = load i8, ptr %dbp, align 1
  %daz = zext i8 %dav to i32
  %dbz = zext i8 %dbv to i32
  %dd = sub nsw i32 %daz, %dbz
  ret i32 %dd

v32_cont:
  %vi_n = add nuw nsw i64 %vi, 32
  br label %v32_loop

tail_chk:
  %has_tail = icmp slt i64 %vi, %n
  br i1 %has_tail, label %loop, label %eq

loop:
  %i = phi i64 [ %vi, %tail_chk ], [ %next, %cont ]
  %ap = getelementptr inbounds i8, ptr %a, i64 %i
  %bp = getelementptr inbounds i8, ptr %b, i64 %i
  %av = load i8, ptr %ap, align 1
  %bv = load i8, ptr %bp, align 1
  %same = icmp eq i8 %av, %bv
  br i1 %same, label %cont, label %diff

diff:
  %az = zext i8 %av to i32
  %bz = zext i8 %bv to i32
  %d = sub nsw i32 %az, %bz
  ret i32 %d

cont:
  %next = add nuw nsw i64 %i, 1
  %more = icmp slt i64 %next, %n
  br i1 %more, label %loop, label %eq

eq:
  ret i32 0
}

define i64 @rt_strlen(ptr %s) #0 {
entry:
  br label %align_loop

align_loop:
  %ai = phi i64 [ 0, %entry ], [ %ai_n, %align_step ]
  %ap = getelementptr inbounds i8, ptr %s, i64 %ai
  %addr = ptrtoint ptr %ap to i64
  %mis = and i64 %addr, 31
  %aligned = icmp eq i64 %mis, 0
  br i1 %aligned, label %v32_loop, label %align_chk

align_chk:
  %ac = load i8, ptr %ap, align 1
  %a_nul = icmp eq i8 %ac, 0
  br i1 %a_nul, label %ret_align, label %align_step

align_step:
  %ai_n = add nuw nsw i64 %ai, 1
  br label %align_loop

ret_align:
  ret i64 %ai

v32_loop:
  %vi = phi i64 [ %ai, %align_loop ], [ %vi_n, %v32_next ]
  %vp = getelementptr inbounds i8, ptr %s, i64 %vi
  %vv = load <32 x i8>, ptr %vp, align 32
  %vz = icmp eq <32 x i8> %vv, zeroinitializer
  %zm = bitcast <32 x i1> %vz to i32
  %found = icmp ne i32 %zm, 0
  br i1 %found, label %v32_done, label %v32_next

v32_next:
  %vi_n = add nuw nsw i64 %vi, 32
  br label %v32_loop

v32_done:
  %tz = call i32 @llvm.cttz.i32(i32 %zm, i1 true)
  %tz64 = zext i32 %tz to i64
  %res = add i64 %vi, %tz64
  ret i64 %res
}

define i1 @rt_streq(ptr %a, i64 %alen, ptr %b, i64 %blen) #0 {
entry:
  %len_eq = icmp eq i64 %alen, %blen
  br i1 %len_eq, label %cmp_bytes, label %ret_false

cmp_bytes:
  %c = call i32 @rt_memcmp(ptr %a, ptr %b, i64 %alen)
  %is_zero = icmp eq i32 %c, 0
  ret i1 %is_zero

ret_false:
  ret i1 false
}

define i32 @rt_strcmp(ptr %a, i64 %alen, ptr %b, i64 %blen) #0 {
entry:
  %a_lt_b = icmp slt i64 %alen, %blen
  %min_len = select i1 %a_lt_b, i64 %alen, i64 %blen
  %c = call i32 @rt_memcmp(ptr %a, ptr %b, i64 %min_len)
  %nz = icmp ne i32 %c, 0
  br i1 %nz, label %ret_c, label %cmp_len

ret_c:
  ret i32 %c

cmp_len:
  %eq = icmp eq i64 %alen, %blen
  br i1 %eq, label %ret_zero, label %ret_diff

ret_zero:
  ret i32 0

ret_diff:
  %res = select i1 %a_lt_b, i32 -1, i32 1
  ret i32 %res
}

define i32 @rt_cstrcmp(ptr %a, ptr %b) #0 {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %ap = getelementptr inbounds i8, ptr %a, i64 %i
  %bp = getelementptr inbounds i8, ptr %b, i64 %i
  %av = load i8, ptr %ap, align 1
  %bv = load i8, ptr %bp, align 1
  %same = icmp eq i8 %av, %bv
  br i1 %same, label %check_end, label %diff

check_end:
  %is_nul = icmp eq i8 %av, 0
  br i1 %is_nul, label %eq, label %cont

cont:
  %next = add nuw nsw i64 %i, 1
  br label %loop

diff:
  %az = zext i8 %av to i32
  %bz = zext i8 %bv to i32
  %d = sub nsw i32 %az, %bz
  ret i32 %d

eq:
  ret i32 0
}

define i1 @rt_cstreq(ptr %a, ptr %b) #0 {
entry:
  %c = call i32 @rt_cstrcmp(ptr %a, ptr %b)
  %eq = icmp eq i32 %c, 0
  ret i1 %eq
}

; ---------------------------------------------------------------------------
; Arena Allocator (mmap-backed bump allocator, 8-byte aligned, zero-init)
; Arenas initialized with cap >= 1 MB auto-chain 256 MB mmap chunks on overflow
; using a 24-byte header { magic, prev_base, prev_cap } at chunk offset 0
; (zero %Arena ABI change; tiny/synthetic worker slabs remain fixed-cap).
; ---------------------------------------------------------------------------

define i32 @arena_init(ptr %arena, i64 %cap) {
entry:
  %valid = icmp sgt i64 %cap, 0
  %req = select i1 %valid, i64 %cap, i64 16384
  ; Round up to macOS arm64 16KB page boundary
  %tmp = add i64 %req, 16383
  %aligned = and i64 %tmp, -16384
  ; PROT_READ|PROT_WRITE = 3, MAP_PRIVATE|MAP_ANON = 4098
  %base = call ptr @sys_mmap(ptr null, i64 %aligned, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %base, null
  br i1 %is_null, label %fail, label %ok

ok:
  %p_base = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 0
  %p_used = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 2
  %chainable = icmp sge i64 %aligned, 1048576
  br i1 %chainable, label %init_chain, label %init_fixed

init_chain:
  ; Header: [0]=magic ("ARENACHN"=4706902966564560974), [8]=prev_base(null), [16]=prev_cap(0)
  store i64 4706902966564560974, ptr %base, align 8
  %pb_p = getelementptr inbounds i8, ptr %base, i64 8
  %pc_p = getelementptr inbounds i8, ptr %base, i64 16
  store ptr null, ptr %pb_p, align 8
  store i64 0, ptr %pc_p, align 8
  store ptr %base, ptr %p_base, align 8
  store i64 24, ptr %p_used, align 8
  store i64 %aligned, ptr %p_cap, align 8
  ret i32 0

init_fixed:
  store ptr %base, ptr %p_base, align 8
  store i64 0, ptr %p_used, align 8
  store i64 %aligned, ptr %p_cap, align 8
  ret i32 0

fail:
  %f_base = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 0
  %f_used = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %f_cap  = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 2
  store ptr null, ptr %f_base, align 8
  store i64 0, ptr %f_used, align 8
  store i64 0, ptr %f_cap, align 8
  ret i32 -1
}

define ptr @arena_alloc(ptr %arena, i64 %size) #0 {
entry:
  %pos = icmp sgt i64 %size, 0
  %sz1 = select i1 %pos, i64 %size, i64 8
  %sz_pad = add i64 %sz1, 7
  %aligned = and i64 %sz_pad, -8

  %p_base = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 0
  %p_used = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 2

  %base = load ptr, ptr %p_base, align 8
  %used = load i64, ptr %p_used, align 8
  %cap  = load i64, ptr %p_cap, align 8

  %new_used = add i64 %used, %aligned
  %ovf = icmp slt i64 %new_used, %used
  %oob = icmp sgt i64 %new_used, %cap
  %bad = or i1 %ovf, %oob
  br i1 %bad, label %try_chain, label %ok

ok:
  store i64 %new_used, ptr %p_used, align 8
  %res = getelementptr inbounds i8, ptr %base, i64 %used
  %z = call ptr @rt_memset(ptr %res, i8 0, i64 %aligned)
  ret ptr %res

try_chain:
  %has_base = icmp ne ptr %base, null
  %big_cap = icmp sge i64 %cap, 1048576
  %sz_ok = icmp sgt i64 %aligned, 0
  %c0 = and i1 %has_base, %big_cap
  %c1 = and i1 %c0, %sz_ok
  br i1 %c1, label %check_magic, label %fail

check_magic:
  %magic = load i64, ptr %base, align 8
  %is_chn = icmp eq i64 %magic, 4706902966564560974
  br i1 %is_chn, label %alloc_chunk, label %fail

alloc_chunk:
  %need_hdr = add i64 %aligned, 24
  %need_ovf = icmp slt i64 %need_hdr, %aligned
  br i1 %need_ovf, label %fail, label %calc_chunk

calc_chunk:
  %need_pad = add i64 %need_hdr, 16383
  %need_al = and i64 %need_pad, -16384
  %min_chunk = icmp sgt i64 %need_al, 268435456
  %chunk_cap = select i1 %min_chunk, i64 %need_al, i64 268435456
  %new_base = call ptr @sys_mmap(ptr null, i64 %chunk_cap, i32 3, i32 4098, i32 -1, i64 0)
  %nb_null = icmp eq ptr %new_base, null
  br i1 %nb_null, label %fail, label %link_chunk

link_chunk:
  store i64 4706902966564560974, ptr %new_base, align 8
  %npb = getelementptr inbounds i8, ptr %new_base, i64 8
  %npc = getelementptr inbounds i8, ptr %new_base, i64 16
  store ptr %base, ptr %npb, align 8
  store i64 %cap, ptr %npc, align 8
  store ptr %new_base, ptr %p_base, align 8
  store i64 %need_hdr, ptr %p_used, align 8
  store i64 %chunk_cap, ptr %p_cap, align 8
  %res_c = getelementptr inbounds i8, ptr %new_base, i64 24
  ret ptr %res_c

fail:
  ret ptr null
}

define void @arena_reset(ptr %arena) {
entry:
  %p_base = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 0
  %p_used = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 2
  %base = load ptr, ptr %p_base, align 8
  %cap  = load i64, ptr %p_cap, align 8
  %has_base = icmp ne ptr %base, null
  %big_cap = icmp sge i64 %cap, 1048576
  %chk = and i1 %has_base, %big_cap
  br i1 %chk, label %check_magic, label %reset_fixed

check_magic:
  %magic = load i64, ptr %base, align 8
  %is_chn = icmp eq i64 %magic, 4706902966564560974
  br i1 %is_chn, label %unwind_loop, label %reset_fixed

unwind_loop:
  %cur_b = phi ptr [ %base, %check_magic ], [ %prev_b, %unwind_unmap ]
  %cur_c = phi i64 [ %cap, %check_magic ], [ %prev_c, %unwind_unmap ]
  %pb_p = getelementptr inbounds i8, ptr %cur_b, i64 8
  %pc_p = getelementptr inbounds i8, ptr %cur_b, i64 16
  %prev_b = load ptr, ptr %pb_p, align 8
  %prev_c = load i64, ptr %pc_p, align 8
  %has_prev = icmp ne ptr %prev_b, null
  br i1 %has_prev, label %unwind_unmap, label %reset_chain_root

unwind_unmap:
  %urc = call i32 @sys_munmap(ptr %cur_b, i64 %cur_c)
  br label %unwind_loop

reset_chain_root:
  store ptr %cur_b, ptr %p_base, align 8
  store i64 24, ptr %p_used, align 8
  store i64 %cur_c, ptr %p_cap, align 8
  ret void

reset_fixed:
  store i64 0, ptr %p_used, align 8
  ret void
}

define void @arena_destroy(ptr %arena) {
entry:
  %p_base = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 0
  %p_used = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 2
  %base = load ptr, ptr %p_base, align 8
  %cap  = load i64, ptr %p_cap, align 8
  %has_base = icmp ne ptr %base, null
  %has_cap  = icmp sgt i64 %cap, 0
  %do_unmap = and i1 %has_base, %has_cap
  br i1 %do_unmap, label %check_chain, label %clear

check_chain:
  %big_cap = icmp sge i64 %cap, 1048576
  br i1 %big_cap, label %check_magic, label %unmap_single

check_magic:
  %magic = load i64, ptr %base, align 8
  %is_chn = icmp eq i64 %magic, 4706902966564560974
  br i1 %is_chn, label %free_loop, label %unmap_single

free_loop:
  %cur_b = phi ptr [ %base, %check_magic ], [ %prev_b, %free_loop ]
  %cur_c = phi i64 [ %cap, %check_magic ], [ %prev_c, %free_loop ]
  %pb_p = getelementptr inbounds i8, ptr %cur_b, i64 8
  %pc_p = getelementptr inbounds i8, ptr %cur_b, i64 16
  %prev_b = load ptr, ptr %pb_p, align 8
  %prev_c = load i64, ptr %pc_p, align 8
  %rc_c = call i32 @sys_munmap(ptr %cur_b, i64 %cur_c)
  %more = icmp ne ptr %prev_b, null
  br i1 %more, label %free_loop, label %clear

unmap_single:
  %rc = call i32 @sys_munmap(ptr %base, i64 %cap)
  br label %clear

clear:
  store ptr null, ptr %p_base, align 8
  store i64 0, ptr %p_used, align 8
  store i64 0, ptr %p_cap, align 8
  ret void
}

; ---------------------------------------------------------------------------
; Growable Byte / Element Buffer (mmap-backed, doubles on growth)
; ---------------------------------------------------------------------------

define i32 @buf_init(ptr %buf, i64 %init_cap) {
entry:
  %valid = icmp sgt i64 %init_cap, 0
  %req = select i1 %valid, i64 %init_cap, i64 16384
  %tmp = add i64 %req, 16383
  %aligned = and i64 %tmp, -16384
  %data = call ptr @sys_mmap(ptr null, i64 %aligned, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %data, null
  br i1 %is_null, label %fail, label %ok

ok:
  %p_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_len  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 2
  store ptr %data, ptr %p_data, align 8
  store i64 0, ptr %p_len, align 8
  store i64 %aligned, ptr %p_cap, align 8
  ret i32 0

fail:
  %f_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %f_len  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %f_cap  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 2
  store ptr null, ptr %f_data, align 8
  store i64 0, ptr %f_len, align 8
  store i64 0, ptr %f_cap, align 8
  ret i32 -1
}

define i32 @buf_reserve(ptr %buf, i64 %needed) {
entry:
  %nonpos = icmp sle i64 %needed, 0
  br i1 %nonpos, label %ok_noop, label %chk_cap

chk_cap:
  %p_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_len  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 2

  %old_cap = load i64, ptr %p_cap, align 8
  %enough = icmp sle i64 %needed, %old_cap
  br i1 %enough, label %ok_noop, label %calc_start

ok_noop:
  ret i32 0

calc_start:
  %has_cap = icmp sgt i64 %old_cap, 0
  %start_cap = select i1 %has_cap, i64 %old_cap, i64 16384
  br label %calc_loop

calc_loop:
  %nc = phi i64 [ %start_cap, %calc_start ], [ %doubled, %calc_double ]
  %fits = icmp sge i64 %nc, %needed
  br i1 %fits, label %do_alloc, label %calc_double

calc_double:
  %doubled = shl i64 %nc, 1
  %ovf = icmp sle i64 %doubled, 0
  br i1 %ovf, label %fail, label %calc_loop

do_alloc:
  %new_data = call ptr @sys_mmap(ptr null, i64 %nc, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %new_data, null
  br i1 %is_null, label %fail, label %copy_check

copy_check:
  %old_data = load ptr, ptr %p_data, align 8
  %old_len  = load i64, ptr %p_len, align 8
  %has_old = icmp ne ptr %old_data, null
  %has_len = icmp sgt i64 %old_len, 0
  %do_copy = and i1 %has_old, %has_len
  br i1 %do_copy, label %do_copy_bb, label %unmap_check

do_copy_bb:
  %cp = call ptr @rt_memcpy(ptr %new_data, ptr %old_data, i64 %old_len)
  br label %unmap_check

unmap_check:
  %has_old_cap = icmp sgt i64 %old_cap, 0
  %do_unmap = and i1 %has_old, %has_old_cap
  br i1 %do_unmap, label %do_unmap_bb, label %commit

do_unmap_bb:
  %rc = call i32 @sys_munmap(ptr %old_data, i64 %old_cap)
  br label %commit

commit:
  store ptr %new_data, ptr %p_data, align 8
  store i64 %nc, ptr %p_cap, align 8
  ret i32 0

fail:
  ret i32 -1
}

define i32 @buf_push_bytes(ptr %buf, ptr %src, i64 %n) {
entry:
  %empty = icmp sle i64 %n, 0
  br i1 %empty, label %ok_noop, label %push

ok_noop:
  ret i32 0

push:
  %p_len = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %len = load i64, ptr %p_len, align 8
  %needed = add i64 %len, %n
  %ovf = icmp slt i64 %needed, %len
  br i1 %ovf, label %fail, label %do_res

do_res:
  %rc = call i32 @buf_reserve(ptr %buf, i64 %needed)
  %err = icmp slt i32 %rc, 0
  br i1 %err, label %fail, label %write

write:
  %p_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %data = load ptr, ptr %p_data, align 8
  %dst = getelementptr inbounds i8, ptr %data, i64 %len
  %cp = call ptr @rt_memcpy(ptr %dst, ptr %src, i64 %n)
  store i64 %needed, ptr %p_len, align 8
  ret i32 0

fail:
  ret i32 -1
}

define i32 @buf_push_i64(ptr %buf, i64 %val) {
entry:
  %tmp = alloca i64, align 8
  store i64 %val, ptr %tmp, align 8
  %rc = call i32 @buf_push_bytes(ptr %buf, ptr %tmp, i64 8)
  ret i32 %rc
}

define i32 @buf_push_ptr(ptr %buf, ptr %val) {
entry:
  %tmp = alloca ptr, align 8
  store ptr %val, ptr %tmp, align 8
  %rc = call i32 @buf_push_bytes(ptr %buf, ptr %tmp, i64 8)
  ret i32 %rc
}

define void @buf_free(ptr %buf) {
entry:
  %p_data = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 0
  %p_len  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 1
  %p_cap  = getelementptr inbounds %Buf, ptr %buf, i32 0, i32 2
  %data = load ptr, ptr %p_data, align 8
  %cap  = load i64, ptr %p_cap, align 8
  %has_data = icmp ne ptr %data, null
  %has_cap  = icmp sgt i64 %cap, 0
  %do_unmap = and i1 %has_data, %has_cap
  br i1 %do_unmap, label %unmap, label %clear

unmap:
  %rc = call i32 @sys_munmap(ptr %data, i64 %cap)
  br label %clear

clear:
  store ptr null, ptr %p_data, align 8
  store i64 0, ptr %p_len, align 8
  store i64 0, ptr %p_cap, align 8
  ret void
}

; Look up environment variable by NUL-terminated name; returns pointer to value after '=', or null.
define ptr @sys_getenv(ptr %name) #0 {
entry:
  %n_null = icmp eq ptr %name, null
  br i1 %n_null, label %ret_null, label %get_ep

get_ep:
  %envp = call ptr @sys_get_envp()
  %e_null = icmp eq ptr %envp, null
  br i1 %e_null, label %ret_null, label %calc_nlen

calc_nlen:
  %nlen = call i64 @rt_strlen(ptr %name)
  %n_empty = icmp sle i64 %nlen, 0
  br i1 %n_empty, label %ret_null, label %env_loop

env_loop:
  %i = phi i64 [ 0, %calc_nlen ], [ %i_next, %env_next ]
  %p_ent = getelementptr inbounds ptr, ptr %envp, i64 %i
  %ent = load ptr, ptr %p_ent, align 8
  %is_end = icmp eq ptr %ent, null
  br i1 %is_end, label %ret_null, label %cmp_prefix

cmp_prefix:
  %j = phi i64 [ 0, %env_loop ], [ %j_next, %cmp_step ]
  %p_nc = getelementptr inbounds i8, ptr %name, i64 %j
  %nc = load i8, ptr %p_nc, align 1
  %p_ec = getelementptr inbounds i8, ptr %ent, i64 %j
  %ec = load i8, ptr %p_ec, align 1
  %eq = icmp eq i8 %nc, %ec
  br i1 %eq, label %cmp_step, label %env_next

cmp_step:
  %j_next = add nuw nsw i64 %j, 1
  %done_pre = icmp eq i64 %j_next, %nlen
  br i1 %done_pre, label %check_eq_sign, label %cmp_prefix

check_eq_sign:
  %p_eq = getelementptr inbounds i8, ptr %ent, i64 %nlen
  %eqc = load i8, ptr %p_eq, align 1
  %is_eq = icmp eq i8 %eqc, 61
  br i1 %is_eq, label %found, label %env_next

found:
  %v_off = add nuw nsw i64 %nlen, 1
  %val = getelementptr inbounds i8, ptr %ent, i64 %v_off
  ret ptr %val

env_next:
  %i_next = add nuw nsw i64 %i, 1
  br label %env_loop

ret_null:
  ret ptr null
}

attributes #0 = { "no-builtins" }
