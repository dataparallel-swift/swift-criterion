#!/bin/sh
set -eu

clang=$1
include=$2
source=$3
output=$4
directory=$(mktemp -d "${output%/*}/allocator.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
library="$directory/allocator.so"

# Emit the host architecture guard so cross-target builds cannot preload the wrong ELF.
case "$("$clang" -dumpmachine)" in
  aarch64-*) arch=arm64 ;;
  x86_64-*) arch=x86_64 ;;
  *)
    printf '%s\n' 'enum EmbeddedAllocator { static let base64: String? = nil }' > "$output"
    exit 0 ;;
esac
"$clang" -O2 -fPIC -shared -pthread -D_POSIX_C_SOURCE=200809L \
  -I "$include" "$source" -o "$library"
base64 "$library" > "$directory/allocator.base64"

{
  printf 'enum EmbeddedAllocator {\n#if arch(%s) && canImport(Glibc)\n' "$arch"
  printf '    static let base64: String? = """\n'
  cat "$directory/allocator.base64"
  printf '"""\n#else\n    static let base64: String? = nil\n#endif\n}\n'
} > "$directory/EmbeddedAllocator.swift"
mv "$directory/EmbeddedAllocator.swift" "$output"
