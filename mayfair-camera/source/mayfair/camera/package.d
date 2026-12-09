module mayfair.camera;

/*
    Cameras for Mayfair: a Camera, captured with SDL3, which is a VideoSource -- shown by a
    MediaView, or watched by whatever else wants its frames -- and a CameraView, a MediaView of a
    camera that makes one for you.

        import mayfair.camera;

        auto view = new CameraView();
        view.camera.start();

    No computer vision, and no library of its own: SDL, which Mayfair has already, does the
    capturing. What an app does with the frames is its own. See mayfair-camera's README.
*/

public import mayfair.camera.camera;
public import mayfair.camera.view;
public import mayfair.media.source;
