#!/bin/sh
# Everything bench.py needs, in DIR: the two APIs as static programs, their
# container images, their Nanos disk images, Unikraft's loader, Firecracker and
# a Linux kernel.
#   sh setup.sh DIR          needs limen, zig, docker, curl, cpio; kraft for Unikraft
# NO_FC=1 leaves out Firecracker and the Linux kernel.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$1"; cd "$1"; D=$PWD
NANOS=0.1.54     # 0.1.55 and 0.1.56 lose what a program prints (writev to the console)
FC=${FC:-1.11.0}  # 1.19.0 does not start Nanos: it shuts down at once
# the grants are built in, so the only argument is the address
grants() { echo "--grant listen=0.0.0.0:8080"; [ "$1" = hello ] || echo "--grant fs=."; }
for app in hello reads; do
  limen build --target linux-x86_64 $(grants $app) "$here/$app.lmn" -o "$app"
done
# the one that is its own kernel
limen build --target vm-x86_64 $(grants hello) "$here/hello.lmn" -o vm-hello
# the same for Unikraft, position-independent; its own cache, so that SQLite is
# built that way too
mkdir -p pie
for app in hello reads; do
  ZIG=$(command -v zig) XDG_CACHE_HOME="$D/pie/cache" PATH="$here/pie:$PATH" limen build --target linux-x86_64 $(grants $app) "$here/$app.lmn" -o "pie/$app"
  mkdir -p root-uk-$app; cp pie/$app root-uk-$app/api
  (cd root-uk-$app; find . | cpio -o -H newc --quiet) > initrd-uk-$app
done
if command -v kraft > /dev/null; then for p in qemu fc; do
  kraft pkg pull -w uk-$p --plat $p --arch x86_64 unikraft.org/base:latest
done; fi
[ -x ops ] || { curl -fsSL -o ops https://storage.googleapis.com/cli/linux/ops; chmod +x ops; }
mkdir -p nanos; curl -fsSL "https://storage.googleapis.com/nanos/release/$NANOS/nanos-release-linux-$NANOS.tar.gz" | tar xz -C nanos
export HOME="$D/home"; mkdir -p "$HOME"
for app in hello reads; do
  echo "{\"BaseVolumeSz\":\"32m\",\"Args\":[\"0.0.0.0:8080\"],\"RunConfig\":{\"IPAddress\":\"10.77.0.2\",\"Gateway\":\"10.77.0.1\",\"NetMask\":\"255.255.255.0\"}}" > $app.json
  ./ops image create $app -c $app.json -i nanos-$app --nanos-version $NANOS > ops-$app.log 2>&1 || { cat ops-$app.log; exit 1; }
  cp "$HOME/.ops/images/nanos-$app" nanos-$app.img
  mkdir -p img-$app; cp $app img-$app/api; mkdir -p img-$app/data
  printf 'FROM scratch\nCOPY api /api\nWORKDIR /data\nENTRYPOINT ["/api"]\n' > img-$app/Dockerfile
  docker build -q -t uni-$app img-$app
  mkdir -p root-$app/dev root-$app/proc; cp $app root-$app/api
  (cd root-$app; find . | cpio -o -H newc --quiet) > initrd-$app
done
[ -n "${NO_FC:-}" ] || {
  curl -fsSL "https://github.com/firecracker-microvm/firecracker/releases/download/v$FC/firecracker-v$FC-x86_64.tgz" | tar xz
  cp release-v$FC-x86_64/firecracker-v$FC-x86_64 firecracker
  # the kernel Firecracker's own tests use
  S3=https://s3.amazonaws.com/spec.ccfc.min
  v=${FC%.*}; key=
  while [ -z "$key" ]; do
    key=$(curl -fsSL "$S3/?prefix=firecracker-ci/v$v/x86_64/vmlinux-6.1&list-type=2" | grep -oE 'firecracker-ci/v[0-9.]+/x86_64/vmlinux-6\.1\.[0-9]+' | sort -V | tail -1)
    [ -n "$key" ] || v=1.$((${v#1.} - 1))
  done
  echo "kernel $key"; curl -fsSL -o vmlinux "$S3/$key"
}
ls -la
