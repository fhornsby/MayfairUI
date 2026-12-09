module mayfair.media.source;

import core.sync.mutex : Mutex;
import mayfair.media.backend : VideoFrame, PixelFrame;

/*
    Video, wherever it comes from: what a MediaView shows, and what anything else that wants the
    frames reads. A MediaPlayer is one, decoding a file; mayfair-camera's Camera is one, capturing;
    a VideoFeed is one, of frames an app makes itself -- a computer-vision pipeline's output, a
    remote desktop's stream, a picture drawn frame by frame. MediaView doesn't know which.

        auto view = new MediaView(player);       // a MediaPlayer
        auto view = new MediaView(camera);       // a Camera
        auto view = new MediaView(feed);         // a VideoFeed

    A source has one frame at a time, its newest, and tells whoever's watching when there's
    another, on the UI thread. As many can watch at once as like: a preview, a thumbnail and a
    recorder can all read one camera. The frame is the source's, until the next replaces it, and
    is released then: a watcher that wants to keep one copies its pixels.

    A source outlives what's watching it: a view taken out of the window stops watching, and the
    source goes on as it was.
*/
interface VideoSource
{
    /// The newest frame, if there is one: the source's own, not to be kept.
    VideoFrame currentFrame() nothrow @nogc;

    /// Tells `watcher` of each new frame, on the UI thread, until unwatch().
    void watch(FrameWatcher watcher);
    void unwatch(FrameWatcher watcher); /// ditto
}

/// What a source tells of each new frame -- or of its frame going, as there's none now.
interface FrameWatcher
{
    void frameChanged();
}

/*
    Watchers, for a VideoSource to keep: watched, unwatched, and told, each once, in the order they
    started watching. Telling them goes through a copy, so one can stop watching as it's told.
*/
struct Watchers
{
    void add(FrameWatcher w)
    {
        foreach (x; list)
            if (x is w)
                return;
        list ~= w;
    }

    void remove(FrameWatcher w)
    {
        foreach (i, x; list)
            if (x is w)
            {
                list = list[0 .. i] ~ list[i + 1 .. $];
                return;
            }
    }

    void tell()
    {
        foreach (w; list.dup)
            w.frameChanged();
    }

    size_t length() const nothrow @nogc { return list.length; }

private:
    FrameWatcher[] list;
}

/*
    Frames an app makes itself, as a VideoSource: what came out of OpenCV, a stream it's decoding
    its own way, a picture it draws frame by frame.

        auto feed = new VideoFeed();
        auto view = new MediaView(feed);
        ...
        feed.submit(new PixelFrame(pixels, width, height));   // or submit(pixels, width, height)

    submit() can be called from any thread the D runtime knows, and the frame's the feed's from
    then on: it releases it when the next replaces it. Frames submitted faster than the UI thread
    takes them replace each other -- the older released unseen -- so a slow window never queues
    video up behind it. On the UI thread, watchers hear at once; from another, as soon as the UI
    thread gets to it.

    A frame's pixels are 32-bit 0xAARRGGBB, premultiplied by their alpha (see VideoFrame), with
    whatever stride its map() says; its timestamp is whatever the app gives it.
*/
final class VideoFeed : VideoSource
{
public:
    this()
    {
        lock = new Mutex;
    }

    VideoFrame currentFrame() nothrow @nogc { return frame; }

    void watch(FrameWatcher watcher) { watchers.add(watcher); }
    void unwatch(FrameWatcher watcher) { watchers.remove(watcher); }

    /// Shows `next` from now on, in place of the frame before: from any thread.
    void submit(VideoFrame next)
    {
        import mayfair.windowing.platform : Platform;
        VideoFrame dropped;
        bool schedule;
        lock.lock_nothrow();
        dropped = pending;
        pending = next;
        schedule = !scheduled;
        scheduled = true;
        lock.unlock_nothrow();
        if (dropped)
            dropped.release(); // never seen: a newer one came first
        if (schedule)
            Platform.runLater(&take);
    }

    /// A copy of `pixels`, `width` 0xAARRGGBB words a row (or `stride` bytes), `height` rows,
    /// shown from now on: from any thread.
    void submit(const(uint)[] pixels, uint width, uint height, size_t stride = 0)
    {
        const rowWords = stride ? stride / 4 : width;
        auto copy = new uint[width * height];
        foreach (y; 0 .. height)
            copy[y * width .. (y + 1) * width] = pixels[y * rowWords .. y * rowWords + width];
        submit(new PixelFrame(copy, width, height));
    }

    /// Shows nothing, from now on. On the UI thread.
    void clear()
    {
        lock.lock_nothrow();
        auto dropped = pending;
        pending = null;
        lock.unlock_nothrow();
        if (dropped)
            dropped.release();
        if (frame)
        {
            frame.release();
            frame = null;
            watchers.tell();
        }
    }

private:
    Mutex lock;
    VideoFrame pending, frame;
    bool scheduled;
    Watchers watchers;

    // On the UI thread: the newest submitted, shown
    void take()
    {
        lock.lock_nothrow();
        auto next = pending;
        pending = null;
        scheduled = false;
        lock.unlock_nothrow();
        if (!next)
            return;
        if (frame)
            frame.release();
        frame = next;
        watchers.tell();
    }
}

unittest
{
    import mayfair.windowing.platform : Platform;
    static final class Counter : FrameWatcher
    {
        int heard;
        void frameChanged() { heard++; }
    }
    auto feed = new VideoFeed;
    auto a = new Counter, b = new Counter;
    feed.watch(a);
    feed.watch(b);
    feed.watch(a); // once each, however often it's asked
    auto first = new PixelFrame([0xFF000000u], 1, 1);
    feed.submit(first);
    feed.submit([0xFFFF0000u, 0xFF00FF00u, 0, 0xFF0000FFu, 0xFFFFFFFFu, 0], 2, 2, 12);
    assert(feed.currentFrame is null, "nothing shown until the UI thread takes it");
    foreach (task; Platform.take())
        task();
    assert(a.heard == 1 && b.heard == 1, "both told, once, of the newest only");
    size_t stride;
    auto px = cast(const(uint)[]) feed.currentFrame.map(stride);
    assert(feed.currentFrame.width == 2 && stride == 8 && px == [0xFFFF0000u, 0xFF00FF00u, 0xFF0000FFu, 0xFFFFFFFFu],
           "copied without the stride's padding");
    assert(first.map(stride) is null, "the one replaced unseen was released");
    feed.unwatch(b);
    feed.clear();
    assert(feed.currentFrame is null && a.heard == 2 && b.heard == 1);
}
