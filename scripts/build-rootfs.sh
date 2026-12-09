#!/usr/bin/env bash
# Build the guest root filesystem bundled into the DSH iOS app:
# Alpine aarch64 + Node.js 24 (musl) + @deepseek-ai/dsh.
# Output: build/root.tar.gz
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ISH_SRC="${ISH_SRC:-$ROOT/ish-arm64}"
ISH_BUILD="${ISH_BUILD:-$ISH_SRC/build-arm64-release}"
WORK="${WORK:-$ROOT/build/rootfs-work}"
OUT="${OUT:-$ROOT/build/root.tar.gz}"
NODE_VERSION="${NODE_VERSION:-24.22.3}"

ALPINE_VER=3.21
ALPINE_TARBALL="alpine-minirootfs-${ALPINE_VER}.0-aarch64.tar.gz"
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/releases/aarch64/${ALPINE_TARBALL}"
DSH_VERSION="${DSH_VERSION:-0.2.3-alpha.3}"

log() { printf '\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
filter() { sed '/expose_wasm/d'; }

ish() {
    "$ISH_BUILD/ish" -f "$WORK/fakefs" /bin/sh "$@" 2>&1 | filter
}

[ -x "$ISH_BUILD/ish" ] || die "iSH CLI not built. Run make emulator"
[ -x "$ISH_BUILD/tools/fakefsify" ] || die "fakefsify missing"
command -v npm >/dev/null || die "npm is required on the host"

mkdir -p "$WORK" "$(dirname "$OUT")"
cd "$WORK"

log "Alpine minirootfs"
[ -f "$ALPINE_TARBALL" ] || curl -fsSL -o "$ALPINE_TARBALL" "$ALPINE_URL"

# The guest's user-mode network stack reaches the Alpine CDN but not reliably
# unofficial-builds.nodejs.org (EHOSTUNREACH / truncated transfers), and a
# failed download used to slip past the guest shell, producing an image with
# no node at all. Fetch and verify the runtime on the host instead.
log "Fetch Node.js ${NODE_VERSION} (linux/arm64/musl) on the host"
NODE_ARCHIVE="node-v${NODE_VERSION}-linux-arm64-musl.tar.gz"
NODE_BASE="https://unofficial-builds.nodejs.org/download/release/v${NODE_VERSION}"
[ -s "$NODE_ARCHIVE" ] || curl -fsSL --retry 5 --retry-delay 3 -o "$NODE_ARCHIVE" "$NODE_BASE/$NODE_ARCHIVE"
[ -s SHASUMS256.txt ] || curl -fsSL --retry 5 --retry-delay 3 -o SHASUMS256.txt "$NODE_BASE/SHASUMS256.txt"
NODE_SHA="$(awk -v f="$NODE_ARCHIVE" '$2 == f { print $1; exit }' SHASUMS256.txt)"
[ -n "$NODE_SHA" ] || die "no checksum for $NODE_ARCHIVE in SHASUMS256.txt"
printf '%s  %s\n' "$NODE_SHA" "$NODE_ARCHIVE" | shasum -a 256 -c - || die "checksum mismatch for $NODE_ARCHIVE"

log "Create fakefs"
# fakefs only serves the files recorded in its meta.db, so the runtime has to
# be part of the imported image — dropping it into fakefs/data afterwards is
# invisible to the guest.
rm -rf fakefs seed seed.tar.gz
mkdir -p seed/usr/local
tar -xzf "$ALPINE_TARBALL" -C seed
tar -xzf "$NODE_ARCHIVE" -C seed/usr/local --strip-components=1
COPYFILE_DISABLE=1 tar -czf seed.tar.gz -C seed .
"$ISH_BUILD/tools/fakefsify" seed.tar.gz fakefs
rm -rf seed seed.tar.gz

log "Smoke-test guest uname before Alpine bootstrap"
uname_output="$(ish -c 'uname -a')"
printf '%s\n' "$uname_output"
printf '%s\n' "$uname_output" | grep -Eq '^Linux .+ aarch64' || die "guest uname smoke test failed"

log "Stage DeepSeek Harness ${DSH_VERSION} for linux/arm64/musl"
rm -rf stage && mkdir stage
cp "$ROOT/rootfs/staging/package.json" stage/
(
  cd stage
  npm install "@deepseek-ai/dsh@${DSH_VERSION}" --save-exact \
    --os=linux --cpu=arm64 --libc=musl --ignore-scripts --no-audit --no-fund
)
cp stage/package-lock.json "$ROOT/rootfs/staging/package-lock.json"

log "Guest phase 1: install build tools and verify the runtime"
ish <<'GUEST_EOF' || die "guest phase 1 failed"
set -e
echo "nameserver 8.8.8.8" > /etc/resolv.conf
echo "nameserver 1.1.1.1" >> /etc/resolv.conf
apk update >/dev/null
# libgcc/libstdc++ are what the musl Node build links against; the minirootfs
# does not ship them, so install before probing node.
apk add --no-progress libgcc libstdc++ ca-certificates tar xz 2>&1 | tail -1
export PATH="/usr/local/bin:/usr/sbin:/sbin:/usr/bin:/bin"
node --version
npm --version
test "$(node -p 'process.platform + "/" + process.arch')" = "linux/arm64"
apk add --no-progress python3 make g++ bash git curl openssh-client 2>&1 | tail -1
command -v apk >/dev/null && command -v g++ >/dev/null
GUEST_EOF
[ -f fakefs/data/usr/local/bin/node ] || die "node is missing from the guest image"
[ -f fakefs/data/usr/local/lib/node_modules/npm/bin/npm-cli.js ] || die "npm is missing from the guest image"

log "Guest phase 2: install node_modules + polyfills + overlay"
rm -rf payload && mkdir -p payload/usr/local/lib payload/lib
cp -R stage/node_modules payload/usr/local/lib/node_modules
rm -rf payload/usr/local/lib/node_modules/@img/sharp-linux-arm64 \
       payload/usr/local/lib/node_modules/@img/sharp-libvips-linux-arm64 \
       payload/usr/local/lib/node_modules/@img/sharp-wasm32
cp "$ISH_SRC"/app/RootfsPatch.bundle/files/lib/*.js payload/lib/
overlay_ver=$(/usr/libexec/PlistBuddy -c 'Print :version' "$ISH_SRC/app/RootfsPatch.bundle/manifest.plist")
mkdir -p payload/ish && printf '%s\n' "$overlay_ver" > payload/ish/overlay-version
cp -R "$ROOT/rootfs/overlay/." payload/
find payload -name '._*' -delete
COPYFILE_DISABLE=1 tar czf payload.tgz -C payload .
"$ISH_BUILD/ish" -f "$WORK/fakefs" /bin/sh -c 'cd / && tar xzf -' < payload.tgz 2>&1 | filter

log "Guest phase 3: build node-pty for Node.js ${NODE_VERSION}, profile and smoke tests"
ish <<EOF || die "guest phase 3 failed"
set -e
export HOME=/root
export PATH="/usr/local/bin:/usr/sbin:/sbin:/usr/bin:/bin"
chmod +x /usr/local/bin/* /usr/local/lib/node_modules/@deepseek-ai/dsh/lib/bin.js
ln -sf ../lib/node_modules/@deepseek-ai/dsh/lib/bin.js /usr/local/bin/dsh
cd /usr/local/lib/node_modules/node-pty
rm -rf build prebuilds
# npm ships its own node-gyp; calling it directly keeps the guest off the npm
# registry (npx would try to download node-gyp, which fails on this network).
node /usr/local/lib/node_modules/npm/node_modules/node-gyp/bin/node-gyp.js rebuild --nodedir=/usr/local 2>&1 | tail -1
test -f build/Release/pty.node
node --expose-internals /usr/local/lib/node_modules/@deepseek-ai/dsh/lib/bin.js --profile web --dump-config >/dev/null
install -m 0644 /usr/local/share/dsh/cordis.patch.yml /root/.dsh/profiles/web/cordis.patch.yml
install -m 0644 /usr/local/share/dsh/home.patch.yml /root/.dsh/cordis.patch.yml
mkdir -p /root/workspace
node --version
dsh --version
dsh web --help >/dev/null
apk del --no-progress python3 make g++ >/dev/null 2>&1 || true
rm -rf /root/.npm /root/.cache /var/cache/apk/* /tmp/* /usr/local/lib/node_modules/node-pty/build/Release/obj.target
echo "guest node: \$(node -v), dsh: \$(dsh --version)"
du -sh /usr/local/lib/node_modules
EOF
[ -f fakefs/data/usr/local/lib/node_modules/node-pty/build/Release/pty.node ] || die "node-pty did not build in the guest"
[ -f fakefs/data/root/.dsh/profiles/web/cordis.patch.yml ] || die "guest profile patch missing"

log "Export root.tar.gz"
rm -f "$OUT"
"$ISH_BUILD/tools/unfakefsify" fakefs "$OUT"
ls -lh "$OUT"
shasum -a 256 "$OUT" | tee "$OUT.sha256"

if [ "${1:-}" != "--keep-work" ]; then
    rm -rf stage payload payload.tgz
fi
log "Done: $OUT"
