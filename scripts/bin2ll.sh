#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <input.o> <output.ll>" >&2
    exit 1
fi

IN="$1"
OUT="$2"
LEN=$(wc -c < "$IN" | tr -d ' ')

if [ "$LEN" -eq 0 ]; then
    cat > "$OUT" <<'EOF'
; Auto-generated embedded AOT runtime object (empty).
@g_aot_rt_len = constant i64 0, align 8
@g_aot_rt_data = constant [1 x i8] zeroinitializer, align 16
EOF
    exit 0
fi

{
    printf '; Auto-generated embedded AOT runtime object (%s bytes).\n' "$LEN"
    printf '@g_aot_rt_len = constant i64 %s, align 8\n' "$LEN"
    printf '@g_aot_rt_data = constant [%s x i8] c"' "$LEN"
    od -An -tx1 -v "$IN" | awk '{ for (i=1; i<=NF; i++) printf "\\%s", $i }'
    printf '", align 16\n'
} > "$OUT"
