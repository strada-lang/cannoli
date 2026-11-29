#!/bin/sh
# tools/have_lib.sh NAME: print -lNAME when the C compiler can link it,
# nothing otherwise (used by the Makefile for optional libraries).
tmp=$(mktemp -d 2>/dev/null || echo /tmp/cannoli-have-lib.$$)
mkdir -p "$tmp"
printf 'int main(void){return 0;}\n' > "$tmp/t.c"
if ${CC:-cc} "$tmp/t.c" -l"$1" -o "$tmp/t" >/dev/null 2>&1; then
    echo "-l$1"
fi
rm -f "$tmp/t.c" "$tmp/t"
rmdir "$tmp" 2>/dev/null
exit 0
