#!/bin/sh
set -eu

if [ "${1:-}" = --install-deps ]; then
    sudo apt update
    sudo apt install --no-install-recommends \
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
        gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-gl \
        gstreamer1.0-plugins-bad gstreamer1.0-libav \
        libclang-dev
    # Video needs GStreamer's plugins as well as its libraries: the parsers in -bad and the
    # decoders in -libav are what sites like YouTube play through, which stop partway without them.
    # Mayfair's wgpu-native is built from source, patched to import WebKit's GPU buffers; Ubuntu's
    # own Rust can be older than wgpu needs, so it comes from rustup
    command -v cargo >/dev/null 2>&1 || printf '\nInstall Rust with rustup (https://rustup.rs) to build wgpu-native.\n'
    exit 0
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

mkdir -p "$build_dir"
(
    flock 9
    # WebKit's WPEPlatform API, which hands Mayfair each frame as a buffer it shows itself, rather
    # than the legacy one through libwpe and WPEBackend-fdo. Mayfair is the platform, so WebKit's own
    # DRM and Wayland ones aren't built. (A build of the legacy API, stamped .installed, is redone.)
    release=wpewebkit-2.54.4
    if [ ! -f "$build_dir/$release.platform-installed" ]; then
        [ -d "$build_dir/$release" ] || fetch_release "$release" \
            1c26f099933666c14a87424907a67b0cb08263e8ea7c7065af644817c05051f7
        cmake -S "$build_dir/$release" -B "$build_dir/$release-build" -G Ninja \
            -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
            -DPORT=WPE -DENABLE_WPE_LEGACY_API=OFF -DENABLE_WPE_PLATFORM=ON \
            -DENABLE_WPE_PLATFORM_DRM=OFF -DENABLE_WPE_PLATFORM_WAYLAND=OFF \
            -DUSE_GBM=ON -DUSE_LIBDRM=ON \
            -DENABLE_DOCUMENTATION=OFF -DENABLE_INTROSPECTION=OFF \
            -DENABLE_BUBBLEWRAP_SANDBOX=ON -DUSE_SYSPROF_CAPTURE=OFF \
            -DTRY_USE_LD_LLD=ON -DUSE_LD_LLD=ON
        printf 'Building WPE WebKit with %s jobs. The first build takes time.\n' "$jobs"
        cmake --build "$build_dir/$release-build" --parallel "$jobs"
        cmake --install "$build_dir/$release-build"
        touch "$build_dir/$release.platform-installed"
    fi
) 9>"$build_dir/build.lock"

if [ "${1:-}" = --build-only ]; then
    printf 'WPE WebKit installed in %s\n' "$prefix"
    exit 0
fi

# Mayfair's wgpu-native from source, with the DMA-BUF import pages are shown with, no copy
export MAYFAIR_RUST_FROM_SOURCE="${MAYFAIR_RUST_FROM_SOURCE:-1}"
cd "$native_dir/../example"
exec dub run --compiler=ldc2 -- "$@"
