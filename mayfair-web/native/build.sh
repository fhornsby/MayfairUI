#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$(uname -s)" != Linux ]; then
    echo 'mayfair-web requires Linux and WPE WebKit.' >&2
    exit 1
fi

if ! pkg-config --print-errors --exists 'wpe-webkit-2.0 >= 2.50' 'wpe-platform-2.0 >= 2.50' libsoup-3.0 libdrm sdl3; then
    echo 'See mayfair-web/README.md for the development dependencies and distribution support.' >&2
    exit 1
fi

# Mayfair's own native build makes wgpu-native's headers, which say whether it can import DMA-BUFs:
# only a build from source, with Mayfair's patches, can. It's quick once it's up to date.
../../mayfair/vendor/build.sh
wgpu_include=../../mayfair/vendor/wgpu-native/include/webgpu
dmabuf=
if grep -q wgpuDeviceImportDmaBuf "$wgpu_include/wgpu.h" 2>/dev/null; then
    dmabuf="-DMW_DMABUF -I$wgpu_include"
else
    echo 'mayfair-web: wgpu-native has no DMA-BUF import, so pages are copied through shared memory.' >&2
    echo 'Build Mayfair with MAYFAIR_RUST_FROM_SOURCE=1 to show them with no copy.' >&2
fi

mkdir -p build
scratch=$(mktemp -d build/compile.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
# pkg-config emits a list of compiler arguments.
# shellcheck disable=SC2086
"${CC:-cc}" -std=c11 -O2 -fPIC $dmabuf $(pkg-config --cflags wpe-webkit-2.0 wpe-platform-2.0 libdrm sdl3) \
    -c web.c -o "$scratch/web.o"
"${AR:-ar}" rcs "$scratch/libmayfair_web.a" "$scratch/web.o"
mv "$scratch/libmayfair_web.a" build/
