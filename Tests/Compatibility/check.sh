#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(swift build -c release --show-bin-path)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
header=Sources/CRTLSDR/include
nm -gUj "$dir/libSwiftRTLSDRCompat.dylib" | grep '^_rtlsdr_' | sort > "$tmp/exported"
grep -Eo 'rtlsdr_[a-z0-9_]+\(' "$header/rtl-sdr.h" | sed 's/^/_/;s/($//' | sort > "$tmp/header"
diff -u "$tmp/header" "$tmp/exported"
test "$(wc -l < "$tmp/exported")" -eq 39
for lang in c c++; do
    xcrun clang -x "$lang" -Wall -Wextra -Werror -I"$header" Tests/Compatibility/client.c \
        -L"$dir" -lSwiftRTLSDRCompat -Wl,-rpath,"$dir" -o "$tmp/client"
    "$tmp/client" "$@"
    echo "$lang client passed"
done
