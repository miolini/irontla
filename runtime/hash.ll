; IronTLA no_std Runtime - 64-bit Hashing, Fingerprint Hash Set & String Interner

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

%Arena = type { ptr, i64, i64 }
%FpSet = type { ptr, i64, i64, i1 }
%InternEntry = type { ptr, i64, i64 }

declare ptr  @sys_mmap(ptr %addr, i64 %len, i32 %prot, i32 %flags, i32 %fd, i64 %offset)
declare i32  @sys_munmap(ptr %addr, i64 %len)
declare i32  @arena_init(ptr %arena, i64 %cap)
declare ptr  @arena_alloc(ptr %arena, i64 %size)
declare ptr  @rt_memcpy(ptr %dst, ptr %src, i64 %n)
declare i1   @rt_streq(ptr %a, i64 %alen, ptr %b, i64 %blen)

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

define i64 @hash_bytes(ptr %data, i64 %len) {
entry:
  %h = call i64 @fnv1a_64(ptr %data, i64 %len)
  %m = call i64 @hash_mix64(i64 %h)
  ret i64 %m
}

define i64 @hash_combine(i64 %h1, i64 %h2) {
entry:
  ; golden ratio constant 0x9e3779b97f4a7c15 = -7046029254386353131
  %t1 = add i64 %h2, -7046029254386353131
  %shl = shl i64 %h1, 6
  %shr = lshr i64 %h1, 2
  %t2 = add i64 %t1, %shl
  %t3 = add i64 %t2, %shr
  %x = xor i64 %h1, %t3
  %m = call i64 @hash_mix64(i64 %x)
  ret i64 %m
}

; ---------------------------------------------------------------------------
; Open-Addressing 64-bit Fingerprint Hash Set (%FpSet)
; ---------------------------------------------------------------------------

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
  %bytes = shl i64 %cap, 3
  %tbl = call ptr @sys_mmap(ptr null, i64 %bytes, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %tbl, null
  br i1 %is_null, label %fail, label %ok

ok:
  %p_tbl   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt   = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  store ptr %tbl, ptr %p_tbl, align 8
  store i64 %cap, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_zero, align 1
  ret i32 0

fail:
  ret i32 -1
}

define internal i32 @fp_set_grow(ptr %set) {
entry:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %old_tbl = load ptr, ptr %p_tbl, align 8
  %old_cap = load i64, ptr %p_cap, align 8
  %new_cap = shl i64 %old_cap, 1
  %new_bytes = shl i64 %new_cap, 3
  %new_tbl = call ptr @sys_mmap(ptr null, i64 %new_bytes, i32 3, i32 4098, i32 -1, i64 0)
  %is_null = icmp eq ptr %new_tbl, null
  br i1 %is_null, label %fail, label %rehash_init

rehash_init:
  %mask = sub i64 %new_cap, 1
  br label %outer

outer:
  %i = phi i64 [ 0, %rehash_init ], [ %next_i, %outer_next ]
  %slot_p = getelementptr inbounds i64, ptr %old_tbl, i64 %i
  %val = load i64, ptr %slot_p, align 8
  %is_empty = icmp eq i64 %val, 0
  br i1 %is_empty, label %outer_next, label %probe_init

probe_init:
  %h = call i64 @hash_mix64(i64 %val)
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_init ], [ %idx_next, %probe_step ]
  %np = getelementptr inbounds i64, ptr %new_tbl, i64 %idx
  %cur = load i64, ptr %np, align 8
  %free = icmp eq i64 %cur, 0
  br i1 %free, label %place, label %probe_step

probe_step:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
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
  %rc = call i32 @sys_munmap(ptr %old_tbl, i64 %old_bytes)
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
  %lhs = mul i64 %cnt0, 10
  %rhs = mul i64 %cap0, 7
  %need_grow = icmp sge i64 %lhs, %rhs
  br i1 %need_grow, label %do_grow, label %probe_start

do_grow:
  %grc = call i32 @fp_set_grow(ptr %set)
  %gfail = icmp slt i32 %grc, 0
  br i1 %gfail, label %ret_err, label %probe_start

probe_start:
  %p_tbl = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %mask = sub i64 %cap, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_start ], [ %idx_next, %probe_step ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %idx
  %cur = load i64, ptr %sp, align 8
  %empty = icmp eq i64 %cur, 0
  br i1 %empty, label %insert_new, label %check_eq

check_eq:
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %ret_dup, label %probe_step

probe_step:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

insert_new:
  store i64 %fp, ptr %sp, align 8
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
  %mask = sub i64 %cap, 1
  %h = call i64 @hash_mix64(i64 %fp)
  %idx0 = and i64 %h, %mask
  br label %probe

probe:
  %idx = phi i64 [ %idx0, %probe_start ], [ %idx_next, %probe_step ]
  %sp = getelementptr inbounds i64, ptr %tbl, i64 %idx
  %cur = load i64, ptr %sp, align 8
  %empty = icmp eq i64 %cur, 0
  br i1 %empty, label %not_found, label %check_eq

check_eq:
  %eq = icmp eq i64 %cur, %fp
  br i1 %eq, label %found, label %probe_step

probe_step:
  %idx1 = add i64 %idx, 1
  %idx_next = and i64 %idx1, %mask
  br label %probe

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
  %p_tbl  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 0
  %p_cap  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 1
  %p_cnt  = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 2
  %p_zero = getelementptr inbounds %FpSet, ptr %set, i32 0, i32 3
  %tbl = load ptr, ptr %p_tbl, align 8
  %cap = load i64, ptr %p_cap, align 8
  %has_tbl = icmp ne ptr %tbl, null
  %has_cap = icmp sgt i64 %cap, 0
  %do_unmap = and i1 %has_tbl, %has_cap
  br i1 %do_unmap, label %unmap, label %clear

unmap:
  %bytes = shl i64 %cap, 3
  %rc = call i32 @sys_munmap(ptr %tbl, i64 %bytes)
  br label %clear

clear:
  store ptr null, ptr %p_tbl, align 8
  store i64 0, ptr %p_cap, align 8
  store i64 0, ptr %p_cnt, align 8
  store i1 false, ptr %p_zero, align 1
  ret void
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
  %cp = call ptr @rt_memcpy(ptr %new_ents, ptr %old_ents, i64 %old_bytes)
  %rc = call i32 @sys_munmap(ptr %old_ents, i64 %old_bytes)
  store ptr %new_ents, ptr @.intern_entries, align 8
  store i64 %new_cap, ptr @.intern_ent_cap, align 8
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
  %ents = load ptr, ptr @.intern_entries, align 8
  %mask = sub i64 %new_cap, 1
  br label %outer

outer:
  %i = phi i64 [ 0, %entry ], [ %next_i, %outer_next ]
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
