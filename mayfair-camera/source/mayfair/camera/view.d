module mayfair.camera.view;

import mayfair.camera.camera;
import mayfair.media.view;
import mayfair.properties;

/*
    What a camera sees: a MediaView of a Camera, mirrored as a mirror shows you, the way a video
    call's preview is. The quickest way to put a camera in a window:

        auto view = new CameraView();          // the first camera there is
        view.camera.start();

        auto view = new CameraView(camera);    // one of the app's own

    and in a view, where nothing's opened as it's built:

        <?import mayfair.camera?>
        <CameraView id="preview" autoStart="true" scaling="cover"/>

    With autoStart, it starts its camera once it's in a window, after the window's up -- never as
    it's made -- so a view built from XML, or before the app's running, doesn't open a camera, or
    ask the person, until it's on screen. Taken out of the window, the camera goes on: it's
    stopped by stop() or dispose(), like any other. A camera it made itself, it disposes of when
    its camera's changed; one it was given is the app's.

    It's mirrored unless the camera's one that faces away -- the back of a phone or tablet --
    where it shows what's in front, as it is. Its style class is "camera-view" as well as
    "media-view".
*/
class CameraView : MediaView
{
public:
    /// A view of `camera`, or of a camera of the first device there is, made when it's first
    /// needed.
    this(Camera camera = null)
    {
        super(camera);
        styleClass.add("camera-view");
        setMirrored(true);
        if (camera)
            setCamera(camera);
    }

    /// The camera it shows: the one it was given, or one it made of the first device there is.
    final Camera camera()
    {
        if (!_camera)
        {
            _camera = new Camera();
            _ownCamera = true;
            show(_camera);
        }
        return _camera;
    }

    /// Shows `camera` from now on.
    final void setCamera(Camera camera)
    {
        if (camera is _camera)
            return;
        if (_ownCamera && _camera)
            _camera.dispose();
        _ownCamera = false;
        _camera = camera;
        show(camera);
    }

    /// Whether it starts its camera once it's in a window.
    mixin(declareProperty!(bool, "autoStart", "false", q{ if (_autoStart && scene) startSoon(); }));

protected:
    override void mounted() nothrow
    {
        super.mounted();
        if (_autoStart)
            startSoon();
    }

private:
    Camera _camera;
    bool _ownCamera;

    void show(Camera camera)
    {
        setSource(camera);
        // Facing away: what's in front, as it is, not as a mirror would show it
        if (camera && camera.device.position == CameraPosition.back)
            setMirrored(false);
    }

    // After the window's up and the frame's drawn, not while it's being built
    void startSoon() nothrow
    {
        import mayfair.windowing.platform : Platform;
        try
            Platform.runLater({
                if (_autoStart && scene)
                {
                    auto c = camera;
                    if (c.status == CameraStatus.stopped)
                        c.start();
                }
            });
        catch (Exception) {}
    }
}
