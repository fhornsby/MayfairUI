module mayfair.renderers.thorvg;

// ThorVG's C API, generated from its header by ImportC (bindings/thorvg_c.c)
public import thorvg_c;

/*
    A GPU texture drawn as a picture: ThorVG's, as Mayfair patches it (vendor/patches/thorvg/
    0006-wg-picture-from-texture.patch), so not in the submodule's header that thorvg_c reads. For
    a WebGPU canvas only: a WGPUTexture on its device, in straight RGBA8Unorm (ABGR8888S)
    or premultiplied BGRA8Unorm (ARGB8888), drawn as it is each time the canvas is.
*/
extern (C) Tvg_Result tvg_picture_load_texture(Tvg_Paint picture, void* texture, uint w, uint h, Tvg_Colorspace cs) nothrow @nogc;

/*
    What the last tvg_canvas_draw changed, after tvg_canvas_sync: up to `max` rectangles of four
    numbers in `xywh`, x, y, width, height, in the target's pixels. `count` is how many: 0 if
    nothing changed, -1 if it may have been anything -- the first draw to a target, a cleared one,
    or an engine that doesn't track it. Mayfair's patch (vendor/patches/thorvg/0008-partial-rendering.patch).
*/
extern (C) Tvg_Result tvg_canvas_get_damage(Tvg_Canvas canvas, int* xywh, uint max, int* count) nothrow @nogc;
