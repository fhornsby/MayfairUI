import core.stdc.stdlib : exit;
import std.stdio : writefln;
import harness;
import mayfair;
import mayfair.camera;
import mayfair.media;

/*
    Tests for Camera and CameraView. What a camera does without one -- which is every machine
    these run on in CI -- is checked everywhere; on a machine with a camera, it's started too,
    and a frame looked for.

        cd tests && dub run
*/
void main()
{
    devicesAndStarting();
    viewStartsOnlyOnScreen();
    xmlView();
    writefln("%s passed, %s failed checks", passedCount, failedChecks);
    exit(failedChecks ? 1 : 0);
}

/// Making a camera opens nothing; starting one says how it went, with no camera or with one.
void devicesAndStarting()
{
    Camera camera;
    CameraDevice[] devices;
    string heard;
    run("camera: devices and starting", { return cast(Widget) new Label("Camera"); }, (Driver d) {
        d.ui({
            devices = Camera.devices();
            camera = new Camera().onError((string why) { heard = why; });
            d.expect(camera.status, CameraStatus.stopped, "made, and nothing opened");
            camera.start();
        });
        if (!devices.length)
        {
            d.ui({
                d.expect(camera.status, CameraStatus.failed, "no camera: it says so");
                d.expect(camera.error, "There's no camera");
                d.expect(heard, "There's no camera", "and onError hears it");
                camera.dispose();
                d.expect(camera.status, CameraStatus.disposed);
                camera.start();
                d.expect(camera.status, CameraStatus.disposed, "disposed of, it can't start again");
            });
            return;
        }
        // A camera here: wait for a frame
        import core.thread : Thread;
        import core.time : msecs;
        bool framed;
        foreach (i; 0 .. 50)
        {
            Thread.sleep(100.msecs);
            d.ui({ framed = camera.currentFrame !is null; });
            if (framed)
                break;
        }
        d.ui({
            d.check(framed, "a frame within five seconds, from " ~ camera.device.name);
            d.expect(camera.status, CameraStatus.running);
            d.check(camera.format.width > 0, "and its format");
            camera.stop();
            d.expect(camera.status, CameraStatus.stopped);
            d.check(camera.currentFrame !is null, "stopped, the last frame's kept");
            camera.dispose();
            d.check(camera.currentFrame is null, "disposed of, it's let go of");
        });
    });
}

/// A CameraView with autoStart starts its camera once it's in a window, not as it's made; it's
/// mirrored; and taken out of the window, its camera's left as it was.
void viewStartsOnlyOnScreen()
{
    CameraView view;
    Column root;
    run("camera view: starts on screen", {
        root = new Column().padding(10);
        return cast(Widget) root;
    }, (Driver d) {
        d.ui({
            view = new CameraView().autoStart(true);
            d.expect(view.camera.status, CameraStatus.stopped, "made with autoStart, nothing's opened");
            d.check(view.mirrored, "mirrored, as a mirror shows you");
            d.check(view.source is view.camera, "it shows the camera it made");
            root.add(view);
        });
        d.settle();
        d.ui({
            d.check(view.camera.status != CameraStatus.stopped, "in the window, it's started");
            root.remove(view);
        });
        d.settle();
        d.ui({
            d.check(view.camera.status != CameraStatus.stopped, "taken out, the camera's left as it was");
            auto other = new Camera();
            auto made = view.camera;
            view.setCamera(other);
            d.expect(made.status, CameraStatus.disposed, "a camera it made, it disposes of when it's given another");
            d.check(view.source is other, "and shows the one it was given");
            other.dispose();
            d.expect(view.camera.status, CameraStatus.disposed, "one it was given, the app disposes of");
        });
    });
}

@View("preview.xml")
final class Preview
{
    @xml CameraView preview;
}

/// From XML: built without opening the camera, which starts once it's on screen.
void xmlView()
{
    Preview controller;
    Widget built;
    run("camera view: from XML", {
        controller = new Preview;
        built = View.load(controller);
        return built;
    }, (Driver d) {
        d.settle();
        d.ui({
            auto v = controller.preview;
            d.expect(v.scaling, VideoScaling.cover);
            d.check(v.autoStart, "autoStart from the XML");
            d.check(v.camera.status != CameraStatus.stopped, "started once it's on screen");
            v.camera.dispose();
        });
    });
}
