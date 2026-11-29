#!/bin/sh
# tools/have_header.sh HEADER [CFLAGS...]: exit 0 when the C compiler finds
# HEADER (used by the Makefile for optional libraries).
h="$1"; shift
tmp=$(mktemp -d 2>/dev/null || echo /tmp/cannoli-have-h.$$)
mkdir -p "$tmp"
printf '#include <%s>\nint main(void){return 0;}\n' "$h" > "$tmp/t.c"
${CC:-cc} "$@" -c "$tmp/t.c" -o "$tmp/t.o" >/dev/null 2>&1
rc=$?
rm -f "$tmp/t.c" "$tmp/t.o"
rmdir "$tmp" 2>/dev/null
exit $rc
