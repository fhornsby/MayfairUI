module mayfair.images.png;

/*
    Pixels as a PNG file: for an image made from pixels -- a region of a rendered page, copied --
    to go on the clipboard or a drag, where other apps expect a file format, or to be shown by an
    Image, which reads file formats. Rows of RGBA, straight (not premultiplied) alpha, top first.

    Compressed with zlib where Phobos has it; in the browser, stored uncompressed, which makes a
    bigger file that any PNG reader still reads.
*/
ubyte[] encodePng(uint width, uint height, const(ubyte)[] rgba)
in (rgba.length >= cast(size_t) width * height * 4, "fewer pixels than the size says")
{
    // Each row behind a filter byte: 0, none
    const stride = cast(size_t) width * 4;
    auto raw = new ubyte[(stride + 1) * height];
    foreach (y; 0 .. height)
    {
        raw[y * (stride + 1)] = 0;
        raw[y * (stride + 1) + 1 .. (y + 1) * (stride + 1)] = rgba[y * stride .. (y + 1) * stride];
    }

    ubyte[] png = cast(ubyte[]) "\x89PNG\r\n\x1a\n".dup;
    ubyte[13] header;
    put32(header[0 .. 4], width);
    put32(header[4 .. 8], height);
    header[8] = 8;  // bits a channel
    header[9] = 6;  // RGBA
    header[10] = 0; // deflate
    header[11] = 0; // the one filter method
    header[12] = 0; // not interlaced
    chunk(png, "IHDR", header[]);
    chunk(png, "IDAT", deflated(raw));
    chunk(png, "IEND", null);
    return png;
}

private:

void put32(ubyte[] to, uint v) pure nothrow @nogc @safe
{
    to[0] = cast(ubyte)(v >> 24);
    to[1] = cast(ubyte)(v >> 16);
    to[2] = cast(ubyte)(v >> 8);
    to[3] = cast(ubyte) v;
}

void chunk(ref ubyte[] png, string type, const(ubyte)[] data)
{
    import std.digest.crc : CRC32;
    ubyte[4] n;
    put32(n[], cast(uint) data.length);
    png ~= n[];
    CRC32 crc;
    crc.put(cast(const(ubyte)[]) type);
    crc.put(data);
    png ~= cast(const(ubyte)[]) type;
    png ~= data;
    // CRC32's finish() is little-endian; PNG's is big-endian
    const c = crc.finish();
    png ~= [c[3], c[2], c[1], c[0]];
}

version (WebAssembly)
{
    // A zlib stream of stored blocks: no compression, so no zlib
    ubyte[] deflated(const(ubyte)[] data)
    {
        ubyte[] z = [0x78, 0x01];
        size_t at;
        do
        {
            const n = data.length - at > 65_535 ? 65_535 : data.length - at;
            const last = at + n == data.length;
            z ~= cast(ubyte)(last ? 1 : 0);
            z ~= [cast(ubyte) n, cast(ubyte)(n >> 8), cast(ubyte) ~n, cast(ubyte)(~n >> 8)];
            z ~= data[at .. at + n];
            at += n;
        }
        while (at < data.length);
        uint a = 1, b = 0;
        foreach (v; data)
        {
            a = (a + v) % 65_521;
            b = (b + a) % 65_521;
        }
        ubyte[4] adler;
        put32(adler[], (b << 16) | a);
        return z ~ adler[];
    }
}
else
{
    ubyte[] deflated(const(ubyte)[] data)
    {
        import std.zlib : compress;
        return compress(data, 6);
    }
}

unittest
{
    const png = encodePng(2, 1, [255, 0, 0, 255, 0, 0, 255, 128]);
    assert(png[0 .. 8] == cast(const(ubyte)[]) "\x89PNG\r\n\x1a\n");
    assert(png[12 .. 16] == cast(const(ubyte)[]) "IHDR");
    assert(png[$ - 8 .. $ - 4] == cast(const(ubyte)[]) "IEND");
    // IEND's CRC is always the same
    assert(png[$ - 4 .. $] == [0xAE, 0x42, 0x60, 0x82]);
}
