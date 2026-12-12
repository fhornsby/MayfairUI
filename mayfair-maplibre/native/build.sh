#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$(uname -s)" != Linux ]; then
    echo 'mayfair-maplibre requires Linux and an OpenGL ES 3 EGL driver.' >&2
    exit 1
fi

# Let CMake check dependencies when a build already has its own tool or search paths.
if [ ! -f build/CMakeCache.txt ] &&
    [ -z "${PKG_CONFIG:-}${CMAKE_PREFIX_PATH:-}${CMAKE_TOOLCHAIN_FILE:-}" ]; then
    if ! command -v pkg-config >/dev/null 2>&1; then
        echo 'mayfair-maplibre needs pkg-config to find its native dependencies.' >&2
        exit 1
    fi

    missing=
    for module in libwebp libuv; do
        if ! pkg-config --exists "$module"; then
            missing="$missing $module"
        fi
    done
    if [ -n "$missing" ]; then
        echo "mayfair-maplibre is missing pkg-config modules:$missing" >&2
        echo 'On Debian or Ubuntu, run sudo apt install libwebp-dev libuv1-dev.' >&2
        exit 1
    fi
fi

mkdir -p build
exec 9>build/build.lock
flock 9

version=node-v6.4.1
revision=d4bde4c93eb15650d0ddb6822d24351f792ea649
source=build/maplibre-native
if [ ! -d "$source/.git" ]; then
    scratch=$(mktemp -d build/checkout.XXXXXX)
    trap 'rm -rf "$scratch"' EXIT
    git clone --depth 1 --branch "$version" https://github.com/maplibre/maplibre-native.git "$scratch/source"
    mv "$scratch/source" "$source"
fi

if [ "$(git -C "$source" rev-parse HEAD)" != "$revision" ]; then
    echo "mayfair-maplibre needs MapLibre Native $revision in native/$source." >&2
    exit 1
fi

if [ ! -f "$source/.mayfair-submodules-$revision" ]; then
    git -C "$source" submodule update --init --recursive --depth 1 --jobs 4
    touch "$source/.mayfair-submodules-$revision"
fi

source=$(cd "$source" && pwd -P)
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DMAPLIBRE_NATIVE_SOURCE="$source"
cmake --build build --target mayfair_maplibre
cp build/mbgl-core.license build/MapLibre-LICENSES.md
