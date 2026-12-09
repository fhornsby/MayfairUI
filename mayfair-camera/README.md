# mayfair-camera

Cameras for Mayfair: a `Camera`, captured with SDL3, and a `CameraView` to show one. SDL is what
Mayfair runs on already, so this package brings no library of its own: it asks V4L2 or PipeWire
on Linux, AVFoundation on macOS and Media Foundation on Windows, through SDL.

It captures and shows. It does no computer vision: what an app does with the frames, with OpenCV
or anything else, is its own.

```d
import mayfair;
import mayfair.camera;

auto view = new CameraView();        // the first camera there is, mirrored
view.camera.start();
...
view.camera.dispose();
```

or, to choose the camera and keep it apart from what shows it:

```d
auto devices = Camera.devices();     // name, which way it faces, the sizes and rates it can do
auto camera = new Camera(devices[0], CameraFormat(1280, 720, 30));
auto preview = new MediaView(camera).mirrored(true);
camera.start();
```

and in a view:

```xml
<?import mayfair.camera?>
<CameraView id="preview" autoStart="true" scaling="cover"/>
```

[`examples/camera`](../examples/camera) is a whole app built with it: a photo booth, with a
menu of cameras, a mirror switch, and a shutter that saves photos.

## How it behaves

**Nothing opens as it's made.** `new Camera()` opens nothing; `start()` does, and returns at once.
A `CameraView` with `autoStart` starts its camera once it's in a window, after the window's up, so
a view built from XML, or before the app's running, doesn't open a camera -- or ask the person --
until it's on screen.

**It says how it's going.** `status` is `starting`, then `running` once there's a frame; `denied`
if the person or the system said no (some ask the first time, and the answer can take as long as
they like); `failed`, with `error` saying why -- no camera, one that wouldn't open, one that was
unplugged; `stopped`; or `disposed`. `onError` hears the last three.

**The camera outlives what shows it.** A `CameraView` taken out of the window leaves its camera
capturing; only `stop()` or `dispose()` stops it, and `dispose()` has to be called, as a camera
nothing refers to is still capturing, with its light on. A view disposes of a camera it made
itself when it's given another; one it was given is the app's.

**Frames never queue up.** The camera's opened and read on a thread of its own, and each frame's
converted to `0xAARRGGBB` by SDL and handed to the UI thread as it comes. One the UI thread was
too busy for is dropped for the newer, so a slow window never makes the video lag. Each carries the
camera's own timestamp.

**One camera, many watchers.** A `Camera` is a `VideoSource` (see
[mayfair-media](../mayfair-media)): a preview, a thumbnail and a recorder can all watch the same one.

## Tests

```sh
cd tests && dub run
```

They check what a camera does without one everywhere, and on a machine with one, start it and
wait for a frame.

## Licence

MIT, as Mayfair is. SDL, which captures, is zlib-licensed.
