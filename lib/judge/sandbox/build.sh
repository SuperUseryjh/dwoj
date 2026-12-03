#!/bin/sh
# 构建 dwoj-sandbox：依赖 nasm 与 binutils（ld、strip）
#   Debian/Ubuntu: apt install -y nasm binutils
#   Alpine:        apk add nasm binutils
# 产物：同目录下的 dwoj-sandbox（静态 ELF，几 KB，无任何运行时依赖）
set -e
cd "$(dirname "$0")"

command -v nasm >/dev/null 2>&1 || { echo "缺少 nasm" >&2; exit 1; }
command -v ld >/dev/null 2>&1 || { echo "缺少 ld（binutils）" >&2; exit 1; }

nasm -f elf64 -O2 sandbox.asm -o sandbox.o
ld -static -nostdlib -z noexecstack --build-id=none -o dwoj-sandbox sandbox.o
strip -s dwoj-sandbox 2>/dev/null || true
rm -f sandbox.o
chmod +x dwoj-sandbox

echo "已生成："
ls -l dwoj-sandbox
