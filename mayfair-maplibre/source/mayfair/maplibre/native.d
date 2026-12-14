module mayfair.maplibre.native;

import core.sys.posix.dlfcn;
import std.file : thisExePath;
import std.path : buildPath, dirName;
import std.string : fromStringz;

import mayfair_maplibre_c;

package:

/// DUB copies the shim next to the executable, where installed apps can also ship it.
struct MapLibrary
{
    typeof(&mf_map_create) create;
    typeof(&mf_map_destroy) destroy;
    typeof(&mf_map_resize) resize;
    typeof(&mf_map_style) style;
    typeof(&mf_map_camera) camera;
    typeof(&mf_map_pan) pan;
    typeof(&mf_map_zoom) zoom;
    typeof(&mf_map_take) take;
    typeof(&mf_map_release) release;

    static MapLibrary load()
    {
        import std.string : toStringz;

        enum file = "libmayfair_maplibre.so";
        const path = buildPath(dirName(thisExePath), file);
        auto handle = dlopen(toStringz(path), RTLD_NOW | RTLD_LOCAL);
        if (!handle)
            throw new Exception("Could not load " ~ path ~ " (" ~ fromStringz(dlerror()).idup ~ ")");

        scope (failure) dlclose(handle);
        MapLibrary library;
        static foreach (symbol; ["create", "destroy", "resize", "style", "camera", "pan", "zoom", "take", "release"])
        {
            __traits(getMember, library, symbol) = cast(typeof(__traits(getMember, library, symbol)))
                dlsym(handle, "mf_map_" ~ symbol);
            if (!__traits(getMember, library, symbol))
                throw new Exception("The MapLibre library is missing mf_map_" ~ symbol);
        }
        return library;
    }
}

MapLibrary mapLibrary()
{
    if (!library.create)
        library = MapLibrary.load();
    return library;
}

private static MapLibrary library;
