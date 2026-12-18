#!/bin/sh
set -eu

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "Usage: $0 <input.bin> <output.ll> [symbol_prefix]" >&2
    exit 1
fi

IN="$1"
OUT="$2"
PFX="${3:-g_aot_rt}"
LEN=$(wc -c < "$IN" | tr -d ' ')

if [ "$LEN" -eq 0 ]; then
    cat > "$OUT" <<EOF
; Auto-generated embedded binary (${PFX}, empty).
@${PFX}_len = constant i64 0, align 8
@${PFX}_data = constant [1 x i8] zeroinitializer, align 16
EOF
    exit 0
fi

{
    printf '; Auto-generated embedded binary (%s, %s bytes).\n' "$PFX" "$LEN"
    printf '@%s_len = constant i64 %s, align 8\n' "$PFX" "$LEN"
    printf '@%s_data = constant [%s x i8] c"' "$PFX" "$LEN"
    od -An -tx1 -v "$IN" | awk '{ for (i=1; i<=NF; i++) printf "\\%s", $i }'
    printf '", align 16\n'
} > "$OUT"
