; IronTLA no_std Runtime - Arena Allocator, Growable Buffer & Memory Routines

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

%Arena = type { ptr, i64, i64 }
%Buf   = type { ptr, i64, i64 }

declare ptr @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset)
declare i32 @sys_munmap(ptr %addr, i64 %len)

; ---------------------------------------------------------------------------
; no_std Memory & String Routines (marked nobuiltin so -O2 never emits libc)
; ---------------------------------------------------------------------------

define ptr @rt_memcpy(ptr %dst, ptr %src, i64 %n) #0 {
entry:
  %cmp0 = icmp sle i64 %n, 0
  br i1 %cmp0, label %done, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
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
  br i1 %cmp0, label %done, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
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
  br i1 %cmp0, label %eq, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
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
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop_cont ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %c = load i8, ptr %p, align 1
  %is_nul = icmp eq i8 %c, 0
  br i1 %is_nul, label %done, label %loop_cont

loop_cont:
  %next = add nuw nsw i64 %i, 1
  br label %loop

done:
  ret i64 %i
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
  br i1 %bad, label %fail, label %ok

ok:
  store i64 %new_used, ptr %p_used, align 8
  %res = getelementptr inbounds i8, ptr %base, i64 %used
  %z = call ptr @rt_memset(ptr %res, i8 0, i64 %aligned)
  ret ptr %res

fail:
  ret ptr null
}

define void @arena_reset(ptr %arena) {
entry:
  %p_used = getelementptr inbounds %Arena, ptr %arena, i32 0, i32 1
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
  br i1 %do_unmap, label %unmap, label %clear

unmap:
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
  br label %calc_loop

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

attributes #0 = { "no-builtins" }
