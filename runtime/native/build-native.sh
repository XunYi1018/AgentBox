#!/usr/bin/env bash
# build-native.sh — 在 Linux / WSL2 / GitHub Actions 上交叉编译 AgentBox ARM64 原生助手组件
set -euo pipefail

HERE="$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(CDPATH= cd "$HERE/../.." && pwd)"
OUT_JNI="$REPO/runtime/out-native/jniLibs/arm64-v8a"
OUT_GUEST="$REPO/runtime/out-native/guest-bin/arm64-v8a"
mkdir -p "$OUT_JNI" "$OUT_GUEST"

NDK_ROOT="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [[ -z "$NDK_ROOT" && -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME/ndk" ]]; then
  NDK_ROOT="$(ls -1d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)"
fi
[[ -n "$NDK_ROOT" && -d "$NDK_ROOT" ]] || { echo "ANDROID_NDK_HOME not found" >&2; exit 1; }

BIN_DIR="$NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin"
CLANG="$BIN_DIR/aarch64-linux-android29-clang"
STRIP="$BIN_DIR/llvm-strip"
[[ -x "$CLANG" ]] || { echo "NDK clang not found: $CLANG" >&2; exit 1; }

FLAGS=(-O2 -Wall -Wextra -Wl,-z,max-page-size=16384 -Wl,-z,noexecstack)

echo "[native] Building librootlaunch.so ..."
"$CLANG" "${FLAGS[@]}" -fPIE -pie "$HERE/rootlaunch.c" -o "$OUT_JNI/librootlaunch.so"
"$STRIP" "$OUT_JNI/librootlaunch.so"

echo "[native] Building libhostbridge.so (host daemon) ..."
"$CLANG" "${FLAGS[@]}" -fPIE -pie "$HERE/hostbridge.c" -o "$OUT_JNI/libhostbridge.so"
"$STRIP" "$OUT_JNI/libhostbridge.so"

echo "[native] Building host-exec (static guest client) ..."
"$CLANG" "${FLAGS[@]}" -static "$HERE/hostbridge.c" -o "$OUT_GUEST/host-exec"
"$STRIP" "$OUT_GUEST/host-exec"

echo "[native] Building pty-helper (static guest PTY) ..."
"$CLANG" "${FLAGS[@]}" -static "$HERE/ptyhelper.c" -o "$OUT_GUEST/pty-helper"
"$STRIP" "$OUT_GUEST/pty-helper"

ls -lh "$OUT_JNI" "$OUT_GUEST"
