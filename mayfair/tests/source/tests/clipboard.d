module tests.clipboard;

import std.format : format;
import harness;
import mayfair;

/// The clipboard in formats: text, HTML, files, a picture and an app's own, all at once, read
/// back by format; text as other apps ask for it; and a picture made from pixels shown again.
void formats()
{
    ImageView view;
    run("clipboard: formats", {
        view = new ImageView();
        return cast(Widget) new Column().padding(16).fillWidth(false).add(view);
    }, (Driver d) {
        d.preserveClipboard();
        enum fruit = DataFormat("application/x-fruit");
        ubyte[] pixels;
        foreach (i; 0 .. 4 * 3)
            pixels ~= [cast(ubyte) 255, 0, 0, 255];
        d.ui({
            Clipboard.content = new ClipboardContent()
                .putText("plain")
                .putHtml("<b>rich</b>")
                .putFiles(["/tmp/a b.txt", "/etc/hosts"])
                .putImage(Image.fromPixels(4, 3, pixels))
                .put(fruit, "apple");
            d.expect(Clipboard.text, "plain", "text, as text's always read");
            d.check(Clipboard.hasText && Clipboard.hasHtml && Clipboard.hasFiles && Clipboard.hasImage, "every kind there");
            d.expect(Clipboard.html, "<b>rich</b>");
            d.expect(Clipboard.files, ["/tmp/a b.txt", "/etc/hosts"]);
            d.expect(cast(string) Clipboard.get(fruit), "apple", "an app's own format");
            d.expect(cast(string) Clipboard.get(DataFormat("UTF8_STRING")), "plain", "text under X11's name too");
            d.check(Clipboard.has(DataFormat("x-special/gnome-copied-files")), "files as GNOME's file managers paste them");
            d.check(!Clipboard.has(DataFormat("application/x-vegetable")), "not what isn't there");
            auto image = Clipboard.image;
            d.check(image && image.format == ImageFormat.png, "the picture, as a PNG");
            view.setImage(image);
        });
        d.settle();
        d.ui({
            d.expect(view.image.width, 4.0f, "decoded again: as wide");
            d.expect(view.image.height, 3.0f, "and as tall");
            // Plain text put on it the plain way replaces the lot
            Clipboard.text = "only this";
            d.check(!Clipboard.hasHtml && !Clipboard.has(fruit), "replaced");
            d.expect(Clipboard.text, "only this");
        });
    });
}
