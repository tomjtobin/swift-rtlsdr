#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir="$PWD/.build/release"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
header=Sources/CRTLSDR/include
nm -gUj "$dir/libSwiftRTLSDRCompat.dylib" | grep -E '^_(swift_)?rtlsdr_' | grep -v '^_swift_rtlsdr_c_abi_version$' | sort > "$tmp/exported"
grep -Eo '(swift_)?rtlsdr_[a-z0-9_]+\(' "$header/rtl-sdr.h" | sed 's/^/_/;s/($//' | sort > "$tmp/header"
diff -u "$tmp/header" "$tmp/exported"
test "$(grep -c '^_rtlsdr_' "$tmp/exported")" -eq 39
test "$(grep -c '^_swift_rtlsdr_' "$tmp/exported")" -eq 4
for lang in c c++; do
    xcrun clang -x "$lang" -Wall -Wextra -Werror -I"$header" Tests/Compatibility/client.c \
        -L"$dir" -lSwiftRTLSDRCompat -Wl,-rpath,"$dir" -o "$tmp/client"
    "$tmp/client" "$@"
    echo "$lang client passed"
done
