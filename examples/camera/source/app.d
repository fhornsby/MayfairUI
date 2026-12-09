/*
    A camera, as a photo booth is: what it sees, filling the window, mirrored as a mirror shows
    you; a shutter that saves a photo of it to Pictures; and the last photo beside it, to open.
    With more than one camera, the title bar has a menu of them.

    resources/views/main.xml is the window below its title bar, and resources/views/camera.css its
    look over Candle's. The view's CameraView starts its camera once the window's up -- so nothing
    asks for the camera before there's a window to show it in -- and this says what's wrong when
    there's no picture: no camera, one that's been refused, or one that isn't working.
*/
module app;

import mayfair;
import mayfair.camera;
import mayfair.log : logWarning;

import core.thread : Thread;
import core.time : msecs;

/// What the window does: resources/views/main.xml says what it is.
@View("main.xml")
class CameraWindow
{
public:
    @xml CameraView preview;
    @xml Column placeholder;
    @xml Label problem;
    @xml Label detail;
    @xml Widget flash;
    @xml Switch mirror;
    @xml Button shutter;
    @xml Button lastPhoto;

    /// The cameras there are, for the title bar, when there's more than one.
    ComboBox cameras;

    // Called once the view's built: finds the cameras, and gives the preview the first
    void initialise()
    {
        mirror.selectedProperty.addListener((bool was, bool now) { preview.setMirrored(now); });

        cameras = new ComboBox();
        cameras.selectedIndexProperty.addListener((int was, int now) {
            if (now >= 0 && now < devices.length && camera && camera.device.id != devices[now].id)
                use(devices[now], true);
        });
        findCameras(false);
    }

    /// Lets go of the camera, so its light goes off with the window.
    void close()
    {
        if (camera)
            camera.dispose();
    }

private:
    CameraDevice[] devices;
    Camera camera;
    string lastPath;

    // Looks for cameras, and shows the first, starting it now if the window's up already
    void findCameras(bool start)
    {
        devices = Camera.devices();
        string[] names;
        foreach (d; devices)
            names ~= d.name.length ? d.name : "Camera";
        cameras.setItems(names);
        cameras.setVisible(devices.length > 1);
        if (!devices.length)
        {
            if (camera)
                camera.dispose();
            camera = null;
            preview.setAutoStart(false); // or it would make a camera of its own, to fail in the same way
            showProblem("No Camera", "There's no camera connected. Plug one in, then try again.");
            return;
        }
        cameras.setSelectedIndex(0);
        use(devices[0], start);
    }

    // Shows `device`, in place of whichever camera was shown
    void use(CameraDevice device, bool start)
    {
        if (camera)
            camera.dispose();
        camera = new Camera(device);
        camera.statusProperty.addListener((CameraStatus was, CameraStatus now) { showStatus(now); });
        preview.setCamera(camera);
        // One that faces away -- the back of a tablet -- shows what's in front as it is
        mirror.setSelected(device.position != CameraPosition.back);
        preview.setMirrored(mirror.selected);
        showStatus(camera.status);
        if (start)
            camera.start(); // otherwise the preview starts it, once the window's up
    }

    void showStatus(CameraStatus status)
    {
        shutter.setDisable(status != CameraStatus.running);
        final switch (status)
        {
            case CameraStatus.stopped:
            case CameraStatus.starting:
            case CameraStatus.running:
            case CameraStatus.disposed:
                placeholder.setVisible(false);
                break;
            case CameraStatus.denied:
                showProblem("Camera Access Is Off",
                            "This app isn't allowed to use the camera. Allow it in your privacy settings, then try again.");
                break;
            case CameraStatus.failed:
                showProblem("The Camera Isn't Working", camera ? camera.error : null);
                break;
        }
    }

    void showProblem(string what, string why)
    {
        problem.setText(what);
        detail.setText(why);
        placeholder.setVisible(true);
        shutter.setDisable(true);
    }

    // The placeholder's Try Again: looks for cameras afresh, as one may have been plugged in
    void retry()
    {
        findCameras(true);
    }

    /*
        Saves what's shown as a PNG in Pictures: as it's shown, so mirrored if the preview is, as
        a photo booth's are. The frame's pixels are copied here, where the frame's the camera's
        to replace at any moment; encoding and writing them take a while, so happen on a thread of
        their own, and the window hears when they're done.
    */
    void takePhoto()
    {
        auto frame = camera ? camera.currentFrame : null;
        if (!frame)
            return;
        size_t stride;
        auto bytes = frame.map(stride);
        if (!bytes.length)
            return;
        const w = frame.width, h = frame.height, mirrored = preview.mirrored;
        auto pixels = new uint[w * h];
        foreach (y; 0 .. h)
        {
            auto row = cast(const(uint)[]) bytes[y * stride .. y * stride + w * 4];
            auto into = pixels[y * w .. (y + 1) * w];
            if (mirrored)
                foreach (x; 0 .. w)
                    into[x] = row[w - 1 - x];
            else
                into[] = row[];
        }
        frame.unmap();
        flashScreen();

        const path = photoPath();
        new Thread({
            string failure;
            ubyte[] png;
            try
            {
                import std.file : mkdirRecurse, write;
                import std.path : dirName;
                png = encodePng(pixels, w, h);
                mkdirRecurse(path.dirName);
                write(path, png);
            }
            catch (Exception e)
                failure = e.msg;
            Platform.runLater({ saved(path, png, failure); });
        }).start();
    }

    void saved(string path, const(ubyte)[] png, string failure)
    {
        if (failure.length)
        {
            logWarning("The photo couldn't be saved: %.*s", cast(int) failure.length, failure.ptr);
            return;
        }
        lastPath = path;
        lastPhoto.setGraphic(new ImageView(Image.fromData(png, path)).fitHeight(44).preserveRatio(true));
        lastPhoto.setVisible(true);
    }

    // Opens the last photo in whatever opens pictures
    void openLastPhoto()
    {
        import sdl.misc : SDL_OpenURL;
        import std.string : toStringz;
        import std.uri : encode;
        if (lastPath.length)
            SDL_OpenURL(("file://" ~ encode(lastPath)).toStringz);
    }

    // A white flash over the picture, fading, as a camera's shutter has
    void flashScreen()
    {
        flash.setOpacity(1);
        flash.setVisible(true);
        new Transition(250.msecs, (t) { flash.setOpacity(1 - t); })
            .onFinished({ flash.setVisible(false); })
            .play();
    }
}

/// Where the next photo goes: Pictures, named for when it was taken.
string photoPath()
{
    import std.datetime.systime : Clock;
    import std.format : format;
    import std.path : buildPath;
    const t = Clock.currTime;
    return buildPath(picturesFolder(), format!"Photo %04d-%02d-%02d at %02d.%02d.%02d.png"(
        t.year, t.month, t.day, t.hour, t.minute, t.second));
}

/// The Pictures folder, as ~/.config/user-dirs.dirs names it, or ~/Pictures.
string picturesFolder()
{
    import std.algorithm : startsWith;
    import std.array : replace;
    import std.file : exists, readText;
    import std.path : buildPath, expandTilde;
    import std.process : environment;
    import std.string : lineSplitter, strip;

    const home = expandTilde("~");
    const config = environment.get("XDG_CONFIG_HOME", buildPath(home, ".config"));
    const dirs = buildPath(config, "user-dirs.dirs");
    if (exists(dirs))
    {
        try
            foreach (line; readText(dirs).lineSplitter)
            {
                line = line.strip;
                if (line.startsWith("XDG_PICTURES_DIR="))
                {
                    auto value = line["XDG_PICTURES_DIR=".length .. $].strip;
                    if (value.length >= 2 && value[0] == '"' && value[$ - 1] == '"')
                        value = value[1 .. $ - 1];
                    return value.replace("$HOME", home);
                }
            }
        catch (Exception) {}
    }
    return buildPath(home, "Pictures");
}

void main()
{
    auto app = new App("Camera");
    app.setSize(800, 600);
    auto window = new CameraWindow;
    auto scene = new Scene(View.load(window));
    scene.titleBar(new TitleBar("Camera").atEnd(window.cameras));
    scene.stylesheets.add(candleStylesheet);
    scene.stylesheets.add(stylesheet!(resource!"camera.css"));
    app.scene = scene;
    app.run();
    window.close();
}
