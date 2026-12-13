#!/bin/sh
set -eu

if [ "${1:-}" = --install-deps ]; then
    sudo apt update
    exec sudo apt install --no-install-recommends \
        build-essential cmake ninja-build meson pkg-config curl ca-certificates xz-utils \
        python3 perl ruby bison flex gperf unifdef lld \
        bubblewrap xdg-dbus-proxy libseccomp-dev \
        libsdl3-dev libwayland-dev libegl-dev libepoxy-dev libxkbcommon-dev \
        libglib2.0-dev libharfbuzz-dev libfontconfig-dev libexpat1-dev \
        libicu-dev libjpeg-dev libgcrypt20-dev \
        libsoup-3.0-dev libtasn1-6-dev libxml2-dev libpng-dev libsqlite3-dev \
        libwebp-dev zlib1g-dev libatk1.0-dev libatk-bridge2.0-dev flite1-dev \
        libjxl-dev libhyphen-dev libwoff-dev libxslt1-dev libavif-dev \
        libsystemd-dev liblcms2-dev libenchant-2-dev libdrm-dev libgbm-dev libbacktrace-dev \
        libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libgstreamer-plugins-bad1.0-dev \
        gstreamer1.0-plugins-good gstreamer1.0-gl
fi

native_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
build_dir="$native_dir/build/ubuntu-wpe"
prefix="$build_dir/prefix"
jobs=${CMAKE_BUILD_PARALLEL_LEVEL:-2}
export PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LIBRARY_PATH="$prefix/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
export LD_LIBRARY_PATH="$prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

fetch_release() (
    release=$1
    checksum=$2
    scratch=$(mktemp -d "$build_dir/download.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    cd "$scratch"
    curl -fL --retry 3 -o "$release.tar.xz" "https://wpewebkit.org/releases/$release.tar.xz"
    printf '%s  %s\n' "$checksum" "$release.tar.xz" | sha256sum -c
    tar -xf "$release.tar.xz"
    mv "$release" "$build_dir/"
)

build_backend() (
    release=$1
    if [ -f "$build_dir/$release.installed" ]; then
        exit 0
    fi
    [ -d "$build_dir/$release" ] || fetch_release "$release" "$2"
    meson setup --reconfigure --prefix "$prefix" --libdir lib --buildtype release \
        "$build_dir/$release-build" "$build_dir/$release"
    meson compile -C "$build_dir/$release-build" -j "$jobs"
    meson install -C "$build_dir/$release-build" --no-rebuild
    touch "$build_dir/$release.installed"
)

mkdir -p "$build_dir"
(
    flock 9
    build_backend libwpe-1.16.3 c880fa8d607b2aa6eadde7d6d6302b1396ebc38368fe2332fa20e193c7ee1420
    build_backend wpebackend-fdo-1.16.1 544ae14012f8e7e426b8cb522eb0aaaac831ad7c35601d1cf31d37670e0ebb3b

    release=wpewebkit-2.54.4
    if [ ! -f "$build_dir/$release.installed" ]; then
        [ -d "$build_dir/$release" ] || fetch_release "$release" \
            1c26f099933666c14a87424907a67b0cb08263e8ea7c7065af644817c05051f7
        cmake -S "$build_dir/$release" -B "$build_dir/$release-build" -G Ninja \
            -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
            -DPORT=WPE -DENABLE_WPE_LEGACY_API=ON -DENABLE_WPE_PLATFORM=OFF \
            -DENABLE_DOCUMENTATION=OFF -DENABLE_INTROSPECTION=OFF \
            -DENABLE_BUBBLEWRAP_SANDBOX=ON -DUSE_SYSPROF_CAPTURE=OFF \
            -DTRY_USE_LD_LLD=ON -DUSE_LD_LLD=ON
        printf 'Building WPE WebKit with %s jobs. The first build takes time.\n' "$jobs"
        cmake --build "$build_dir/$release-build" --parallel "$jobs"
        cmake --install "$build_dir/$release-build"
        touch "$build_dir/$release.installed"
    fi
) 9>"$build_dir/build.lock"

if [ "${1:-}" = --build-only ]; then
    printf 'WPE WebKit installed in %s\n' "$prefix"
    exit 0
fi

cd "$native_dir/../example"
exec dub run --compiler=ldc2 -- "$@"
