#!/usr/bin/env bash
# build-slim-runtime.sh — 构建 AgentBox 极简 Debian Slim (glibc) arm64-v8a 容器底座与独立 agent-host 引擎层
#
# 与原版 runtime/build-runtime.sh 的本质区别：
#   1. 底座改为极简 Debian Bookworm arm64 (minbase)，彻底移除预装 @deepseek-ai/dsh、100+ 补丁、CPython 3.12 与冗余文档；
#   2. 严格双层分离（manifest schema=3）：
#      - base-arm64-v8a.tar.xz (~45-55 MB): 极简 Debian + Node 24 + pnpm + 静态 pty-helper + 静态 host-exec + 宿主命令垫片
#      - host-arm64-v8a.tar.xz (~0.5 MB): 独立 runtime/agent-host，App 升级时仅原子替换 /opt/agent-host，零破坏保留用户数据与全部自装 Agent
#   3. 同时整合免 Root 引擎 (libtawcroot.so + Termux proot) 与 Root 引擎 (librootlaunch.so + libhostbridge.so)。
#
# 用法（在 WSL2 / Linux x86_64 上运行，需 root 权限以执行 debootstrap）：
#   bash runtime/build-slim-runtime.sh            # 全量构建 base + host + jniLibs + manifest
#   bash runtime/build-slim-runtime.sh --host-only # 仅极速重打 host-arm64-v8a.tar.xz + manifest (<1s)
set -euo pipefail

HERE="$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(CDPATH= cd "$HERE/.." && pwd)"
CACHE="${SLIM_CACHE:-/root/agentbox-slim-cache}"
WORK="${SLIM_WORK:-/root/agentbox-slim-work}"
OUT="${SLIM_OUT:-$HERE/out-slim}"
ABI="arm64-v8a"

NODE_VERSION="${NODE_VERSION:-24.22.3}"
PNPM_VERSION="${PNPM_VERSION:-11.28.5}"
DEBIAN_SUITE="${DEBIAN_SUITE:-bookworm}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://mirrors.ustc.edu.cn/debian}"
APT_TARGET_MIRROR="${APT_TARGET_MIRROR:-http://mirrors.ustc.edu.cn/debian}"
NODE_MIRROR="${NODE_MIRROR:-https://npmmirror.com/mirrors/node}"
NPM_REGISTRY="${NPM_REGISTRY:-https://registry.npmmirror.com}"
TERMUX_REPO="${TERMUX_REPO:-https://packages.termux.dev/apt/termux-main}"

PROOT_VERSION="5.1.107.105"
TALLOC_VERSION="2.6.0"
SHMEM_VERSION="0.7"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1767225600}"
XZ_PRESET="${XZ_PRESET:-6}"
XZ_THREADS="${XZ_THREADS:-0}"

HOST_ONLY=0
if [[ "${1:-}" == "--host-only" ]]; then
  HOST_ONLY=1
fi

log() { printf '\033[1;36m[slim-rt %s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { printf '\033[1;31m[slim-rt] error:\033[0m %s\n' "$*" >&2; exit 1; }
sha256() { sha256sum "$1" | cut -d' ' -f1; }

fetch() {
  local url="$1" dest="$2" want="${3:-}"
  mkdir -p "$(dirname "$dest")"
  if [[ -f "$dest" ]]; then
    if [[ -z "$want" || "$(sha256 "$dest")" == "$want" ]]; then
      return 0
    fi
  fi
  log "download $url"
  curl -4 -fL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 180 -sS -o "$dest.part" "$url" || {
    rm -f "$dest.part"
    die "download failed: $url"
  }
  if [[ -n "$want" ]]; then
    local got; got="$(sha256 "$dest.part")"
    [[ "$got" == "$want" ]] || { rm -f "$dest.part"; die "sha256 mismatch for $dest: got $got want $want"; }
  fi
  mv "$dest.part" "$dest"
}

ASSETS="$OUT/$ABI/assets/runtime"
JNI="$OUT/$ABI/jniLibs/$ABI"
mkdir -p "$CACHE" "$WORK" "$ASSETS" "$JNI"

# ---------------------------------------------------------------------------
# 1. 原生 jniLibs (Termux proot + libtawcroot.so + librootlaunch.so + libhostbridge.so)
# ---------------------------------------------------------------------------
build_jnilibs() {
  log "preparing jniLibs for $ABI"
  local proot_deb="$CACHE/termux/proot_${PROOT_VERSION}_aarch64.deb"
  local talloc_deb="$CACHE/termux/libtalloc_${TALLOC_VERSION}_aarch64.deb"
  local shmem_deb="$CACHE/termux/libandroid-shmem_${SHMEM_VERSION}_aarch64.deb"

  fetch "$TERMUX_REPO/pool/main/p/proot/proot_${PROOT_VERSION}_aarch64.deb" "$proot_deb" \
    "da329490a50b9708d3be17357013cb3cd1c20b84c1849b51d437cb19ea2b1439"
  fetch "$TERMUX_REPO/pool/main/libt/libtalloc/libtalloc_${TALLOC_VERSION}_aarch64.deb" "$talloc_deb" \
    "9e1a28ccd53d96cf3f45ee51275f006f642cada4ee551dc38a1a96d4978d753d"
  fetch "$TERMUX_REPO/pool/main/liba/libandroid-shmem/libandroid-shmem_${SHMEM_VERSION}_aarch64.deb" "$shmem_deb" \
    "0da3a24d558b93c92bcf8d611e0826a99ff96e396b148e6cdf33b47c47c57ff6"

  local debx="$WORK/debs"
  rm -rf "$debx"; mkdir -p "$debx"
  for d in "$proot_deb" "$talloc_deb" "$shmem_deb"; do
    python3 -I "$HERE/lib/rtbuild.py" deb-extract "$d" "$debx"
  done
  local tprefix="$debx/data/data/com.termux/files/usr"
  cp "$tprefix/bin/proot" "$JNI/libproot.so"
  cp "$tprefix/libexec/proot/loader" "$JNI/libproot-loader.so"
  cp "$tprefix/lib/libtalloc.so.$TALLOC_VERSION" "$JNI/libtalloc.so"
  cp "$tprefix/lib/libandroid-shmem.so" "$JNI/libandroid-shmem.so"
  python3 -I "$HERE/lib/rtbuild.py" patch-dynstr "$JNI/libproot.so" libtalloc.so.2 libtalloc.so >&2
  python3 -I "$HERE/lib/rtbuild.py" patch-dynstr "$JNI/libtalloc.so" libtalloc.so.2 libtalloc.so >&2

  # tawcroot（免 Root 首选）
  local tawc="$HERE/out-tawcroot/jniLibs/$ABI/libtawcroot.so"
  [[ -f "$tawc" ]] && cp "$tawc" "$JNI/libtawcroot.so" || log "WARN: libtawcroot.so not found at $tawc"

  # 自研 Root 原生组件
  local native_jni="$HERE/out-native/jniLibs/$ABI"
  [[ -f "$native_jni/librootlaunch.so" ]] || die "missing $native_jni/librootlaunch.so (run build-native.ps1 first)"
  [[ -f "$native_jni/libhostbridge.so" ]] || die "missing $native_jni/libhostbridge.so (run build-native.ps1 first)"
  cp "$native_jni/librootlaunch.so" "$JNI/librootlaunch.so"
  cp "$native_jni/libhostbridge.so" "$JNI/libhostbridge.so"
  chmod 0755 "$JNI"/*.so
}

# ---------------------------------------------------------------------------
# 2. 极简 Debian Bookworm Slim (glibc) + Node 24 + pnpm + 静态助手
# ---------------------------------------------------------------------------
build_base() {
  [[ "$(id -u)" == "0" ]] || die "building Debian base requires root (run inside WSL2 as root)"
  local root="$WORK/base-rootfs"
  rm -rf "$root"; mkdir -p "$root"

  local cached_deb_tar="$CACHE/debian-${DEBIAN_SUITE}-arm64-minbase.tar"
  if [[ ! -f "$cached_deb_tar" ]]; then
    log "debootstrap Debian $DEBIAN_SUITE arm64 minbase (mirror: $DEBIAN_MIRROR)"
    local deboot_dir="$WORK/debootstrap-stage"
    rm -rf "$deboot_dir"
    # 强制 wget 走 IPv4 并设置超时，避免 WSL2 NAT 下 IPv6 黑洞导致单包下载卡死
    local wgetrc="$WORK/wgetrc"
    cat > "$wgetrc" <<'EOF'
inet4_only = on
timeout = 20
tries = 4
EOF
    # 仅保留最小 glibc + 证书 + curl + tzdata + 轻量基础工具（不装 perl/python/man）
    WGETRC="$wgetrc" debootstrap --arch=arm64 --variant=minbase --merged-usr \
      --include=ca-certificates,curl,tzdata,procps,openssh-client,iputils-ping,nano,less,xz-utils,bzip2,unzip,bash-completion \
      "$DEBIAN_SUITE" "$deboot_dir" "$DEBIAN_MIRROR"

    # 清理文档、man、locale、apt 列表以极限瘦身
    rm -rf \
      "$deboot_dir/usr/share/doc"/* \
      "$deboot_dir/usr/share/man"/* \
      "$deboot_dir/usr/share/info"/* \
      "$deboot_dir/usr/share/lintian"/* \
      "$deboot_dir/var/lib/apt/lists"/* \
      "$deboot_dir/var/cache/apt/archives"/*.deb \
      "$deboot_dir/var/cache/apt/archives/partial"/* \
      "$deboot_dir/var/log"/* \
      "$deboot_dir/tmp"/* || true
    # 仅保留英文/中文/UTF-8 常用 locale，其余删除
    if [[ -d "$deboot_dir/usr/share/locale" ]]; then
      find "$deboot_dir/usr/share/locale" -mindepth 1 -maxdepth 1 \
        ! -name 'zh_CN' ! -name 'en*' ! -name 'locale.alias' -exec rm -rf {} + || true
    fi
    # 写清华源配置，方便用户在容器内随时 apt install git/python3/build-essential 等
    cat > "$deboot_dir/etc/apt/sources.list" <<EOF
deb $APT_TARGET_MIRROR $DEBIAN_SUITE main contrib non-free non-free-firmware
deb $APT_TARGET_MIRROR $DEBIAN_SUITE-updates main contrib non-free non-free-firmware
deb $APT_TARGET_MIRROR-security $DEBIAN_SUITE-security main contrib non-free non-free-firmware
EOF
    # 确保 apt 不再装文档与推荐包，持续保持轻量
    mkdir -p "$deboot_dir/etc/apt/apt.conf.d" "$deboot_dir/etc/dpkg/dpkg.cfg.d"
    cat > "$deboot_dir/etc/apt/apt.conf.d/99-agentbox-slim" <<'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Languages "none";
EOF
    cat > "$deboot_dir/etc/dpkg/dpkg.cfg.d/01-nodoc" <<'EOF'
path-exclude=/usr/share/doc/*
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-include=/usr/share/doc/*/copyright
EOF
    tar -cf "$cached_deb_tar.part" -C "$deboot_dir" .
    mv "$cached_deb_tar.part" "$cached_deb_tar"
    rm -rf "$deboot_dir"
  fi

  log "unpacking cached Debian $DEBIAN_SUITE arm64 minbase"
  tar -xf "$cached_deb_tar" -C "$root"

  # 写入 Node.js 24 (linux-arm64)
  local node_tar="$CACHE/node-v${NODE_VERSION}-linux-arm64.tar.xz"
  fetch "$NODE_MIRROR/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-arm64.tar.xz" "$node_tar" \
    "6e51a2ada00f0011cc266f65d98922b403d7ad88f809ca2aa615a5fe1ce6e86c"
  log "installing Node v$NODE_VERSION (stripped headers/docs)"
  mkdir -p "$root/opt/node"
  tar -xJf "$node_tar" --strip-components=1 -C "$root/opt/node"
  rm -rf "$root/opt/node/include" "$root/opt/node/share/doc" "$root/opt/node/share/man" || true

  # 写入静态 pnpm (纯 JS，零原生依赖)
  local pnpm_tgz="$CACHE/pnpm-${PNPM_VERSION}.tgz"
  fetch "$NPM_REGISTRY/pnpm/-/pnpm-${PNPM_VERSION}.tgz" "$pnpm_tgz"
  mkdir -p "$root/opt/pnpm"
  tar -xzf "$pnpm_tgz" --strip-components=1 -C "$root/opt/pnpm"

  # 创建全局软链（放进 /usr/bin，保留 /usr/local 完全交给用户与自由安装的 Agent！）
  mkdir -p "$root/usr/bin" "$root/usr/local/bin" "$root/usr/local/lib/node_modules" \
    "$root/root/workspace" "$root/tmp" "$root/run/agentbox-host" "$root/sdcard" \
    "$root/var/lib/dsh-app/empty" "$root/var/lib/dsh-app/shm"
  for bin in node npm npx corepack; do
    ln -sf "/opt/node/bin/$bin" "$root/usr/bin/$bin"
  done
  ln -sf "/opt/pnpm/bin/pnpm.cjs" "$root/usr/bin/pnpm"
  ln -sf "/opt/pnpm/bin/pnpx.cjs" "$root/usr/bin/pnpx"
  chmod 0755 "$root/opt/pnpm/bin/pnpm.cjs" "$root/opt/pnpm/bin/pnpx.cjs"

  # 配置默认 npm 镜像与全局目录（指向用户可写的 /usr/local）
  mkdir -p "$root/opt/node/etc"
  cat > "$root/opt/node/etc/npmrc" <<EOF
registry=$NPM_REGISTRY
prefix=/usr/local
update-notifier=false
fund=false
audit=false
EOF

  # 写入容器内静态辅助二进制：pty-helper & host-exec + Android 宿主命令透明垫片
  local guest_bin="$HERE/out-native/guest-bin/$ABI"
  [[ -f "$guest_bin/host-exec" ]] || die "missing $guest_bin/host-exec"
  [[ -f "$guest_bin/pty-helper" ]] || die "missing $guest_bin/pty-helper"
  mkdir -p "$root/opt/agentbox/bin"
  cp "$guest_bin/host-exec" "$root/opt/agentbox/bin/host-exec"
  cp "$guest_bin/pty-helper" "$root/opt/agentbox/bin/pty-helper"
  chmod 0755 "$root/opt/agentbox/bin/host-exec" "$root/opt/agentbox/bin/pty-helper"

  # 在 /opt/agentbox/shims 中放置宿主命令垫片，按需加入 PATH（避免污染 /usr/local/bin）
  mkdir -p "$root/opt/agentbox/shims"
  ln -sf "/opt/agentbox/bin/host-exec" "$root/opt/agentbox/shims/host-exec"
  for cmd in host-sh am pm cmd dumpsys settings input svc getprop setprop logcat screencap wm content monkey; do
    ln -sf "/opt/agentbox/bin/host-exec" "$root/opt/agentbox/shims/$cmd"
  done
  # 特别提供 su 与 sudo 垫片：Root 模式经宿主桥提权，免 Root 模式下提示或透传
  cat > "$root/opt/agentbox/shims/su" <<'EOF'
#!/bin/sh
if [ -S "${AGENTBOX_HOST_SOCKET:-/run/agentbox-host/bridge.sock}" ]; then
  exec /opt/agentbox/bin/host-exec su "$@"
fi
echo "[agentbox] 当前处于免 Root 模式，无法使用 su 提权；请在设置中开启 Root 模式。" >&2
exit 126
EOF
  cat > "$root/opt/agentbox/shims/sudo" <<'EOF'
#!/bin/sh
if [ "$(id -u)" = "0" ]; then
  while [ $# -gt 0 ]; do
    case "$1" in
      --) shift; break ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  exec "$@"
fi
if [ -S "${AGENTBOX_HOST_SOCKET:-/run/agentbox-host/bridge.sock}" ]; then
  exec /opt/agentbox/bin/host-exec sudo "$@"
fi
echo "[agentbox] 当前无法提权：请开启 Root 模式与宿主直通服务。" >&2
exit 126
EOF
  chmod 0755 "$root/opt/agentbox/shims/su" "$root/opt/agentbox/shims/sudo"

  # 写入交互式 shell 环境配置
  mkdir -p "$root/etc/profile.d"
  cat > "$root/etc/profile.d/agentbox.sh" <<'EOF'
export HOME=/root
export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export TERM="${TERM:-xterm-256color}"
export PATH="/usr/local/bin:/opt/node/bin:/opt/agentbox/shims:/usr/sbin:/usr/bin:/sbin:/bin"
export SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"
export NODE_EXTRA_CA_CERTS="/etc/ssl/certs/ca-certificates.crt"
export AGENTBOX_HOST_SOCKET="/run/agentbox-host/bridge.sock"
export npm_config_registry="https://registry.npmmirror.com"
export npm_config_prefix="/usr/local"
EOF
  cat > "$root/root/.bashrc" <<'EOF'
[ -f /etc/profile.d/agentbox.sh ] && . /etc/profile.d/agentbox.sh
PS1='\[\033[1;36m\]agentbox\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]\$ '
alias ll='ls -la --color=auto'
EOF
  cat > "$root/root/.profile" <<'EOF'
[ -f /etc/profile.d/agentbox.sh ] && . /etc/profile.d/agentbox.sh
[ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"
EOF

  # DNS 占位（启动前由 Android GuestSetup 动态覆盖）
  cat > "$root/etc/resolv.conf" <<'EOF'
nameserver 223.5.5.5
nameserver 119.29.29.29
nameserver 8.8.8.8
EOF
  cat > "$root/etc/hosts" <<'EOF'
127.0.0.1 localhost
::1 localhost ip6-localhost ip6-loopback
EOF

  # 统一权限：保证非 root (App UID) 模式下可读写用户空间与 /usr/local
  chmod 01777 "$root/tmp"
  chmod 0755 "$root/root" "$root/root/workspace" "$root/usr/local" "$root/usr/local/bin" "$root/usr/local/lib" "$root/usr/local/lib/node_modules"

  # 打包 base-arm64-v8a.tar.xz（规整 mtime 与 uid/gid=0，去掉设备节点避免非特权解压失败）
  log "packing base-$ABI.tar.xz ..."
  local base_tar="$WORK/base-$ABI.tar"
  local base_xz="$ASSETS/base-$ABI.tar.xz"
  tar --numeric-owner --owner=0 --group=0 --sort=name --mtime="@$SOURCE_DATE_EPOCH" \
    --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' \
    -cf "$base_tar" -C "$root" .
  xz -c "-$XZ_PRESET" -T "$XZ_THREADS" "$base_tar" > "$base_xz.part"
  mv "$base_xz.part" "$base_xz"
  local uncomp_bytes; uncomp_bytes="$(stat -c%s "$base_tar")"
  local comp_bytes; comp_bytes="$(stat -c%s "$base_xz")"
  printf '{"asset":"base-%s.tar.xz","sha256":"%s","tarSha256":"%s","bytes":%s,"tarBytes":%s,"uncompressedBytes":%s}\n' \
    "$ABI" "$(sha256 "$base_xz")" "$(sha256 "$base_tar")" "$comp_bytes" "$uncomp_bytes" "$uncomp_bytes" \
    > "$WORK/base-meta.json"
  rm -f "$base_tar"
  log "base-$ABI.tar.xz done: $(du -h "$base_xz" | cut -f1) (uncompressed: $((uncomp_bytes / 1048576)) MB)"
}

# ---------------------------------------------------------------------------
# 3. 独立 agent-host 引擎层（仅 ~0.5 MB，App 升级热替换 /opt/agent-host，不动用户容器）
# ---------------------------------------------------------------------------
build_host_layer() {
  log "packing host-$ABI.tar.xz (from runtime/agent-host) ..."
  local stage="$WORK/host-stage"
  rm -rf "$stage"
  mkdir -p "$stage/opt/agent-host" "$stage/etc/agentbox"

  # 拷贝纯净 agent-host 代码（排除 pubspec.yaml 等非运行文件）
  cp -a "$HERE/agent-host/bin" "$HERE/agent-host/lib" "$HERE/agent-host/package.json" "$stage/opt/agent-host/"
  chmod 0755 "$stage/opt/agent-host/bin/dsh-go-agents.js"

  # 同时带入静态辅助二进制副本，保证 App 升级时也能同步刷新 pty-helper 与 host-exec
  local guest_bin="$HERE/out-native/guest-bin/$ABI"
  mkdir -p "$stage/opt/agentbox/bin"
  cp "$guest_bin/host-exec" "$stage/opt/agentbox/bin/host-exec"
  cp "$guest_bin/pty-helper" "$stage/opt/agentbox/bin/pty-helper"
  chmod 0755 "$stage/opt/agentbox/bin/host-exec" "$stage/opt/agentbox/bin/pty-helper"

  # 同步刷新自研原生 jniLibs（librootlaunch.so / libhostbridge.so），确保 --host-only 构建也携带最新安全补丁
  local native_jni="$HERE/out-native/jniLibs/$ABI"
  if [[ -f "$native_jni/librootlaunch.so" && -f "$native_jni/libhostbridge.so" ]]; then
    cp "$native_jni/librootlaunch.so" "$JNI/librootlaunch.so"
    cp "$native_jni/libhostbridge.so" "$JNI/libhostbridge.so"
    chmod 0755 "$JNI/librootlaunch.so" "$JNI/libhostbridge.so"
  fi

  # 启动引导脚本：记录 PID 并启动纯 agent-host 服务（默认 127.0.0.1，端口由参数传入）
  cat > "$stage/opt/agent-host/boot.sh" <<'EOF'
#!/bin/sh
set -e
[ -f /etc/profile.d/agentbox.sh ] && . /etc/profile.d/agentbox.sh
export npm_config_dangerously_allow_all_scripts="${npm_config_dangerously_allow_all_scripts:-true}"
PORT="${1:-3080}"
echo $$ > /tmp/agent-host.pid
exec /opt/node/bin/node /opt/agent-host/bin/dsh-go-agents.js serve --replace --host 127.0.0.1 --port "$PORT"
EOF
  chmod 0755 "$stage/opt/agent-host/boot.sh"

  local host_tar="$WORK/host-$ABI.tar"
  local host_xz="$ASSETS/host-$ABI.tar.xz"
  tar --numeric-owner --owner=0 --group=0 --sort=name --mtime="@$SOURCE_DATE_EPOCH" \
    -cf "$host_tar" -C "$stage" .
  xz -c "-$XZ_PRESET" -T "$XZ_THREADS" "$host_tar" > "$host_xz.part"
  mv "$host_xz.part" "$host_xz"
  local uncomp_bytes; uncomp_bytes="$(stat -c%s "$host_tar")"
  local comp_bytes; comp_bytes="$(stat -c%s "$host_xz")"
  printf '{"asset":"host-%s.tar.xz","sha256":"%s","tarSha256":"%s","bytes":%s,"tarBytes":%s,"uncompressedBytes":%s}\n' \
    "$ABI" "$(sha256 "$host_xz")" "$(sha256 "$host_tar")" "$comp_bytes" "$uncomp_bytes" "$uncomp_bytes" \
    > "$WORK/host-meta.json"
  rm -f "$host_tar"
  log "host-$ABI.tar.xz done: $(du -h "$host_xz" | cut -f1)"
}

# ---------------------------------------------------------------------------
# 4. 生成 manifest.json (schema=3: AgentBox 独立双层底座 + agent-host)
# ---------------------------------------------------------------------------
write_manifest() {
  python3 -I - "$WORK/base-meta.json" "$WORK/host-meta.json" "$JNI" "$ASSETS/manifest.json" "$NODE_VERSION" "$DEBIAN_SUITE" "$ABI" <<'PYEOF'
import hashlib, json, os, sys

base_meta = json.load(open(sys.argv[1]))
host_meta = json.load(open(sys.argv[2]))
jni_dir, out_path, node_ver, suite, abi = sys.argv[3:8]

jnilibs = {}
for name in sorted(os.listdir(jni_dir)):
    p = os.path.join(jni_dir, name)
    if os.path.isfile(p):
        data = open(p, "rb").read()
        jnilibs[name] = {"sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}

base_id = base_meta["tarSha256"]
host_id = host_meta["tarSha256"]
runtime_ver = f"slim1-debian-{suite}-node{node_ver}-{host_id[:12]}"

manifest = {
    "schema": 3,
    "runtimeVersion": runtime_ver,
    "baseVersion": f"debian-{suite}-node{node_ver}-{base_id[:12]}",
    "hostVersion": host_id[:12],
    "abi": abi,
    "distro": f"debian-{suite}-slim",
    "dshVersion": "unbundled",
    "nodeVersion": node_ver,
    "layers": {
        "base": base_meta,
        "engine": host_meta,
    },
    "upgrade": {
        "baseId": base_id,
        "enginePaths": [
            "opt/agent-host",
            "opt/agentbox/bin",
        ],
    },
    "launch": {
        "argv": [
            "{NATIVE_LIB_DIR}/libproot.so",
            "--kill-on-exit",
            "--link2symlink",
            "--sysvipc",
            "-L",
            "-0",
            "--rootfs={ROOTFS}",
            "--cwd=/root",
            "-b", "/dev",
            "-b", "/dev/urandom:/dev/random",
            "-b", "/proc",
            "-b", "/proc/self/fd:/dev/fd",
            "-b", "/proc/self/fd/0:/dev/stdin",
            "-b", "/proc/self/fd/1:/dev/stdout",
            "-b", "/proc/self/fd/2:/dev/stderr",
            "-b", "/sys",
            "-b", "{ROOTFS}/var/lib/dsh-app/empty:/sys/fs/selinux",
            "-b", "{ROOTFS}/var/lib/dsh-app/shm:/dev/shm",
            "-b", "/system",
            "-b", "/apex",
            "/usr/bin/env", "-i",
            "HOME=/root",
            "TERM=xterm-256color",
            "LANG=C.UTF-8",
            "PATH=/usr/local/bin:/opt/node/bin:/opt/agentbox/shims:/usr/sbin:/usr/bin:/sbin:/bin",
            "TMPDIR=/tmp",
            "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt",
            "NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt",
            "AGENTBOX_HOST_SOCKET=/run/agentbox-host/bridge.sock",
            "AGENTBOX_PTY_HELPER=/opt/agentbox/bin/pty-helper",
            "npm_config_registry=https://registry.npmmirror.com",
            "npm_config_prefix=/usr/local",
            "npm_config_dangerously_allow_all_scripts=true",
            "{GUEST_ENV}",
            "/bin/sh", "-c",
            "exec /opt/agent-host/boot.sh {PORT}",
        ],
        "env": {
            "LD_LIBRARY_PATH": "{NATIVE_LIB_DIR}",
            "PROOT_LOADER": "{NATIVE_LIB_DIR}/libproot-loader.so",
            "PROOT_L2S_DIR": "{ROOTFS}/root/.l2s",
        },
    },
    "jniLibs": jnilibs,
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
print(f"wrote {out_path} (runtimeVersion={runtime_ver})")

# 同步生成 assets-nobase 目录（仅含 host 层与不含 layers.base 的 manifest，供开发热构建 AGENTBOX_NO_BASE=1）
nobase_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(out_path))), "assets-nobase", "runtime")
os.makedirs(nobase_dir, exist_ok=True)
import shutil
shutil.copy2(os.path.join(os.path.dirname(out_path), host_meta["asset"]), os.path.join(nobase_dir, host_meta["asset"]))
nobase_manifest = dict(manifest)
nobase_manifest["layers"] = {"engine": host_meta}
with open(os.path.join(nobase_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(nobase_manifest, f, indent=2)
    f.write("\n")
PYEOF
}

if [[ "$HOST_ONLY" == 0 ]]; then
  build_jnilibs
  build_base
fi
build_host_layer
write_manifest
log "ALL DONE -> $OUT/$ABI"
