#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$(uname -s)" != Linux ]; then
    echo 'mayfair-web requires Linux and WPE WebKit.' >&2
    exit 1
fi

if ! pkg-config --exists 'wpe-webkit-2.0 >= 2.40' 'wpebackend-fdo-1.0 >= 1.10' wayland-server sdl3; then
    echo 'mayfair-web needs the WPE WebKit 2.0, WPEBackend-fdo, Wayland and SDL3 development packages. See mayfair-web/README.md.' >&2
    exit 1
fi

mkdir -p build
scratch=$(mktemp -d build/compile.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
# pkg-config emits a list of compiler arguments.
"${CC:-cc}" -std=c11 -O2 -fPIC $(pkg-config --cflags wpe-webkit-2.0 wpebackend-fdo-1.0 wayland-server sdl3) \
    -c web.c -o "$scratch/web.o"
"${AR:-ar}" rcs "$scratch/libmayfair_web.a" "$scratch/web.o"
mv "$scratch/libmayfair_web.a" build/
