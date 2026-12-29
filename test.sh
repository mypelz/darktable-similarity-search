#!/bin/sh
# Self-check of the helper: the same picture in two sizes must match, another picture must not.
set -e
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
swiftc -O similarity_search.swift -o "$T/helper"
P=/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources
sips -s format jpeg -z 1024 1024 "$P/GenericFolderIcon.icns" --out "$T/a.jpg" >/dev/null
sips -s format jpeg -z 700 700 "$P/GenericFolderIcon.icns" --out "$T/b.jpg" >/dev/null
sips -s format jpeg -z 1024 1024 "$P/TrashIcon.icns" --out "$T/c.jpg" >/dev/null
printf "$T/a.jpg\t100\n$T/b.jpg\t101\n$T/c.jpg\t102\n$T/missing.jpg\t103\n" > "$T/in.tsv"
check() { [ "$1" = "$2" ] || { echo "FAILED $3: got '$1', expected '$2'"; exit 1; }; }

check "$("$T/helper" "$T/in.tsv" "$T/out" 0.3 600 "$T/store")" "...." "progress"
check "$(cat "$T/out")" "1 2" "groups"
size=$(stat -f %z "$T/store")
"$T/helper" "$T/in.tsv" "$T/out" 0.3 600 "$T/store" "$T/a.jpg" >/dev/null
check "$(cut -f1 "$T/out")" "2" "more like this"
check "$(stat -f %z "$T/store")" "$size" "stored prints are reused"
"$T/helper" "$T/in.tsv" "$T/out" 0.3 0.5 "$T/store" >/dev/null
check "$(cat "$T/out")" "" "time window"
printf 'cut off' >> "$T/store"
"$T/helper" "$T/in.tsv" "$T/out" 0.3 600 "$T/store" >/dev/null
check "$(stat -f %z "$T/store")" "$size" "store repaired after a crash"
rc=0; "$T/helper" "$T/in.tsv" "$T/out" 0.3 600 "$T/store" "$T/missing.jpg" >/dev/null || rc=$?
check "$rc" 5 "unreadable photo"
echo "all checks passed"
