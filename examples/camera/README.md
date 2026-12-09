# Camera

A camera app built with Mayfair, as a photo booth is: what the camera sees fills the window,
mirrored as a mirror shows you, and the shutter below saves a photo of it. It's built with
[mayfair-camera](../../mayfair-camera), which captures with SDL3, so it needs nothing SDL doesn't
already: V4L2 or PipeWire on Linux, AVFoundation on macOS, Media Foundation on Windows.

```sh
dub run
```

## What it does

- **Preview:** the camera's picture, as big as the window lets it be, on black.
- **Cameras:** with more than one, a menu of them at the end of the title bar.
- **Mirror:** on for a camera facing you, off for one facing away. A photo's saved as it's shown.
- **Shutter:** saves a PNG to Pictures (as `~/.config/user-dirs.dirs` names it), named for when
  it was taken, with a flash. Enter takes one too.
- **Last photo:** a thumbnail beside the shutter. A click opens it in the app that opens pictures.
- **When there's no picture,** it says why: no camera, access refused, or a camera that isn't
  working. Try Again looks for cameras afresh, for one just plugged in.

## How it's made

- [`resources/views/main.xml`](resources/views/main.xml) is the window below its title bar. The
  preview is a `CameraView` with `autoStart`, so the camera isn't opened, and nothing asks for
  it, until the window's up. The controls are a `ConstraintLayout`: the shutter stays in the
  middle whatever's either side of it.
- [`source/app.d`](source/app.d) finds the cameras and gives the preview one of its own, which it
  disposes of when it's swapped and when the app ends. It follows the camera's `status` to say
  what's wrong. A photo's pixels are copied from the camera's current frame on the UI thread, and
  encoded and written on a thread of their own.
- [`resources/views/camera.css`](resources/views/camera.css) is its look, over the Candle theme.
