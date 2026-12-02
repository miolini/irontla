; IronTLA no_std Runtime - Buffered I/O, File Reading & Integer Formatting/Parsing

target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"
target triple = "arm64-apple-macosx14.0.0"

declare i64 @sys_write(i32 %fd, ptr %buf, i64 %len)
declare i64 @sys_read(i32 %fd, ptr %buf, i64 %len)
declare i32 @sys_open(ptr %path, i32 %flags, i32 %mode)
declare i32 @sys_close(i32 %fd)
declare i64 @sys_file_size(i32 %fd)

declare ptr @arena_alloc(ptr %arena, i64 %size)
declare ptr @rt_memcpy(ptr %dst, ptr %src, i64 %n)
declare i64 @rt_strlen(ptr %s)

@.stdout_buf = internal global [4096 x i8] zeroinitializer, align 16
@.stdout_pos = internal global i64 0, align 8
@.stderr_buf = internal global [4096 x i8] zeroinitializer, align 16
@.stderr_pos = internal global i64 0, align 8

; Internal helper: write all bytes via sys_write loop
define internal void @write_all_raw(i32 %fd, ptr %buf, i64 %len) {
entry:
  %empty = icmp sle i64 %len, 0
  br i1 %empty, label %done, label %loop

loop:
  %off = phi i64 [ 0, %entry ], [ %new_off, %cont ]
  %rem = sub i64 %len, %off
  %ptr = getelementptr inbounds i8, ptr %buf, i64 %off
  %w = call i64 @sys_write(i32 %fd, ptr %ptr, i64 %rem)
  %ok = icmp sgt i64 %w, 0
  br i1 %ok, label %cont, label %done

cont:
  %new_off = add i64 %off, %w
  %more = icmp slt i64 %new_off, %len
  br i1 %more, label %loop, label %done

done:
  ret void
}

define void @io_flush(i32 %fd) {
entry:
  %is_out = icmp eq i32 %fd, 1
  br i1 %is_out, label %flush_out, label %check_err

flush_out:
  %opos = load i64, ptr @.stdout_pos, align 8
  %ohas = icmp sgt i64 %opos, 0
  br i1 %ohas, label %do_out, label %done

do_out:
  call void @write_all_raw(i32 1, ptr @.stdout_buf, i64 %opos)
  store i64 0, ptr @.stdout_pos, align 8
  ret void

check_err:
  %is_err = icmp eq i32 %fd, 2
  br i1 %is_err, label %flush_err, label %done

flush_err:
  %epos = load i64, ptr @.stderr_pos, align 8
  %ehas = icmp sgt i64 %epos, 0
  br i1 %ehas, label %do_err, label %done

do_err:
  call void @write_all_raw(i32 2, ptr @.stderr_buf, i64 %epos)
  store i64 0, ptr @.stderr_pos, align 8
  ret void

done:
  ret void
}

define void @io_flush_all() {
entry:
  call void @io_flush(i32 1)
  call void @io_flush(i32 2)
  ret void
}

define void @io_write_str(i32 %fd, ptr %buf, i64 %len) {
entry:
  %empty = icmp sle i64 %len, 0
  br i1 %empty, label %done, label %check_fd

check_fd:
  %is_out = icmp eq i32 %fd, 1
  %is_err = icmp eq i32 %fd, 2
  %is_buf = or i1 %is_out, %is_err
  br i1 %is_buf, label %buffered, label %unbuffered

unbuffered:
  call void @write_all_raw(i32 %fd, ptr %buf, i64 %len)
  ret void

buffered:
  %gbuf = select i1 %is_out, ptr @.stdout_buf, ptr @.stderr_buf
  %gpos = select i1 %is_out, ptr @.stdout_pos, ptr @.stderr_pos
  %pos = load i64, ptr %gpos, align 8
  %end = add i64 %pos, %len
  %need_flush = icmp sgt i64 %end, 4096
  br i1 %need_flush, label %do_flush, label %copy_in

do_flush:
  call void @io_flush(i32 %fd)
  %big = icmp sge i64 %len, 4096
  br i1 %big, label %write_big, label %copy_in_zero

write_big:
  call void @write_all_raw(i32 %fd, ptr %buf, i64 %len)
  ret void

copy_in_zero:
  %cp0 = call ptr @rt_memcpy(ptr %gbuf, ptr %buf, i64 %len)
  store i64 %len, ptr %gpos, align 8
  ret void

copy_in:
  %dst = getelementptr inbounds i8, ptr %gbuf, i64 %pos
  %cp1 = call ptr @rt_memcpy(ptr %dst, ptr %buf, i64 %len)
  store i64 %end, ptr %gpos, align 8
  ret void

done:
  ret void
}

define void @io_write_cstr(i32 %fd, ptr %cstr) {
entry:
  %len = call i64 @rt_strlen(ptr %cstr)
  call void @io_write_str(i32 %fd, ptr %cstr, i64 %len)
  ret void
}

define void @io_write_char(i32 %fd, i8 %ch) {
entry:
  %tmp = alloca i8, align 1
  store i8 %ch, ptr %tmp, align 1
  call void @io_write_str(i32 %fd, ptr %tmp, i64 1)
  ret void
}

define void @io_write_nl(i32 %fd) {
entry:
  call void @io_write_char(i32 %fd, i8 10)
  ret void
}

define void @io_write_u64(i32 %fd, i64 %val) {
entry:
  %is_zero = icmp eq i64 %val, 0
  br i1 %is_zero, label %write_zero, label %format

write_zero:
  call void @io_write_char(i32 %fd, i8 48)
  ret void

format:
  %buf = alloca [24 x i8], align 1
  br label %loop

loop:
  %cur = phi i64 [ %val, %format ], [ %q, %loop ]
  %idx = phi i64 [ 24, %format ], [ %new_idx, %loop ]
  %q = udiv i64 %cur, 10
  %r = urem i64 %cur, 10
  %r8 = trunc i64 %r to i8
  %ch = add i8 %r8, 48
  %new_idx = sub i64 %idx, 1
  %p = getelementptr inbounds i8, ptr %buf, i64 %new_idx
  store i8 %ch, ptr %p, align 1
  %more = icmp ne i64 %q, 0
  br i1 %more, label %loop, label %emit

emit:
  %start = getelementptr inbounds i8, ptr %buf, i64 %new_idx
  %count = sub i64 24, %new_idx
  call void @io_write_str(i32 %fd, ptr %start, i64 %count)
  ret void
}

define void @io_write_i64(i32 %fd, i64 %val) {
entry:
  %neg = icmp slt i64 %val, 0
  br i1 %neg, label %handle_neg, label %handle_pos

handle_neg:
  call void @io_write_char(i32 %fd, i8 45)
  ; Two's complement negation: works even for INT64_MIN (0x8000000000000000)
  %uval = sub i64 0, %val
  call void @io_write_u64(i32 %fd, i64 %uval)
  ret void

handle_pos:
  call void @io_write_u64(i32 %fd, i64 %val)
  ret void
}

; Read entire file into arena (NUL-terminated). Writes byte length to *out_len if non-null.
; Returns null on open/stat/alloc error.
define ptr @io_read_file(ptr %arena, ptr %path, ptr %out_len) {
entry:
  ; O_RDONLY = 0
  %fd = call i32 @sys_open(ptr %path, i32 0, i32 0)
  %bad_fd = icmp slt i32 %fd, 0
  br i1 %bad_fd, label %fail_no_close, label %do_stat

do_stat:
  %sz = call i64 @sys_file_size(i32 %fd)
  %bad_sz = icmp slt i64 %sz, 0
  br i1 %bad_sz, label %fail_close, label %do_alloc

do_alloc:
  %alloc_sz = add i64 %sz, 1
  %buf = call ptr @arena_alloc(ptr %arena, i64 %alloc_sz)
  %bad_buf = icmp eq ptr %buf, null
  br i1 %bad_buf, label %fail_close, label %read_check

read_check:
  %zero_sz = icmp eq i64 %sz, 0
  br i1 %zero_sz, label %finish_read, label %read_loop

read_loop:
  %total = phi i64 [ 0, %read_check ], [ %new_total, %read_cont ]
  %rem = sub i64 %sz, %total
  %dst = getelementptr inbounds i8, ptr %buf, i64 %total
  %n = call i64 @sys_read(i32 %fd, ptr %dst, i64 %rem)
  %got = icmp sgt i64 %n, 0
  br i1 %got, label %read_cont, label %finish_read_phi

read_cont:
  %new_total = add i64 %total, %n
  %more = icmp slt i64 %new_total, %sz
  br i1 %more, label %read_loop, label %finish_read_phi

finish_read_phi:
  %final_len_loop = phi i64 [ %total, %read_loop ], [ %new_total, %read_cont ]
  br label %finish_read

finish_read:
  %final_len = phi i64 [ 0, %read_check ], [ %final_len_loop, %finish_read_phi ]
  %nul_p = getelementptr inbounds i8, ptr %buf, i64 %final_len
  store i8 0, ptr %nul_p, align 1
  %cl = call i32 @sys_close(i32 %fd)
  %has_out = icmp ne ptr %out_len, null
  br i1 %has_out, label %store_len, label %ret_buf

store_len:
  store i64 %final_len, ptr %out_len, align 8
  br label %ret_buf

ret_buf:
  ret ptr %buf

fail_close:
  %cl2 = call i32 @sys_close(i32 %fd)
  br label %fail_no_close

fail_no_close:
  %has_out_f = icmp ne ptr %out_len, null
  br i1 %has_out_f, label %store_zero, label %ret_null

store_zero:
  store i64 0, ptr %out_len, align 8
  br label %ret_null

ret_null:
  ret ptr null
}

; Parse decimal signed 64-bit integer from slice.
; Sets *out_ok = 1 on success, 0 on failure (if out_ok != null).
define i64 @str_to_i64(ptr %buf, i64 %len, ptr %out_ok) {
entry:
  %empty = icmp sle i64 %len, 0
  br i1 %empty, label %fail, label %check_sign

check_sign:
  %c0 = load i8, ptr %buf, align 1
  %is_minus = icmp eq i8 %c0, 45
  %is_plus  = icmp eq i8 %c0, 43
  %has_sign = or i1 %is_minus, %is_plus
  %start_idx = select i1 %has_sign, i64 1, i64 0
  %no_digits = icmp sge i64 %start_idx, %len
  br i1 %no_digits, label %fail, label %loop

loop:
  %i = phi i64 [ %start_idx, %check_sign ], [ %next_i, %step ]
  %acc = phi i64 [ 0, %check_sign ], [ %new_acc, %step ]
  %p = getelementptr inbounds i8, ptr %buf, i64 %i
  %ch = load i8, ptr %p, align 1
  %ge0 = icmp uge i8 %ch, 48
  %le9 = icmp ule i8 %ch, 57
  %is_dig = and i1 %ge0, %le9
  br i1 %is_dig, label %step, label %fail

step:
  %d8 = sub i8 %ch, 48
  %d64 = zext i8 %d8 to i64
  %acc10 = mul i64 %acc, 10
  %new_acc = add i64 %acc10, %d64
  %next_i = add i64 %i, 1
  %more = icmp slt i64 %next_i, %len
  br i1 %more, label %loop, label %done

done:
  %neg_val = sub i64 0, %new_acc
  %result = select i1 %is_minus, i64 %neg_val, i64 %new_acc
  %has_ok = icmp ne ptr %out_ok, null
  br i1 %has_ok, label %set_ok, label %ret_res

set_ok:
  store i8 1, ptr %out_ok, align 1
  br label %ret_res

ret_res:
  ret i64 %result

fail:
  %has_ok_f = icmp ne ptr %out_ok, null
  br i1 %has_ok_f, label %set_fail, label %ret_zero

set_fail:
  store i8 0, ptr %out_ok, align 1
  br label %ret_zero

ret_zero:
  ret i64 0
}
