module tests.constraints;

import harness;
import mayfair;

private bool near(float a, float b) { return a - b < 1 && b - a < 1; }

/// A ConstraintLayout: two buttons tied to the bottom right corner, a label that wraps between
/// the left and right edges, a box half the layout's width; then constraints said in D, one that
/// can't be met, and a child taken out that others name.
void layout()
{
    ConstraintLayout layout;
    Button ok, cancel;
    Label notes;
    Widget half;
    run("constraints: layout", {
        layout = new ConstraintLayout().constraints("width >= 400; height >= 240");
        ok = new Button("OK");
        ok.id = "ok";
        cancel = new Button("Cancel");
        notes = new Label("A label long enough that, held between the layout's left and right edges, "
                          ~ "it has to wrap onto more than one line to fit, however wide the window it's "
                          ~ "in starts out: a sentence or two more than fits on one line.").wrapText(true);
        notes.id = "notes";
        half = new Stack();
        layout.add(ok, "right == parent.right - 12; bottom == parent.bottom - 12");
        layout.add(cancel, "right == ok.left - 8; centreY == ok.centreY");
        layout.add(notes, "left == 12; top == 12; right == parent.right - 12");
        layout.add(half, "left == 0; top == notes.bottom + 8; width == parent.width / 2; height == 10");
        return cast(Widget) layout;
    }, (Driver d) {
        d.ui({
            const all = layout.boundsInScene, o = ok.boundsInScene, c = cancel.boundsInScene, n = notes.boundsInScene;
            d.check(all.width >= 400 && all.height >= 240, "the layout's own constraints size it");
            d.check(near(o.maxX, all.maxX - 12) && near(o.maxY, all.maxY - 12), "OK is in the bottom right corner");
            d.check(near(c.maxX, o.minX - 8), "Cancel is just left of it");
            d.check(near(c.centreY, o.centreY), "and level with it");
            const f = layout.frameOf(notes);
            d.check(near(f[0], 12) && near(f[0] + f[2], all.width - 12), "the label stretches between the edges");
            d.check(near(n.minX, all.minX + 12), "from the left");
            d.check(n.height > 30, "and wraps onto more than one line");
            const h = layout.frameOf(half);
            d.check(near(h[2], all.width / 2), "half is half as wide");
            d.check(near(h[1], n.maxY - all.minY + 8), "below the label, however tall it's wrapped");
        });

        d.ui({ layout.constrain(layout[ok].width.equals(layout[cancel].width)); });
        d.settle();
        d.ui({
            d.check(near(layout.frameOf(ok)[2], layout.frameOf(cancel)[2]), "a constraint said in D: OK's as wide as Cancel");
            d.check(ok.boundsInScene.width < cancel.boundsInScene.width, "and holds the button to its own size in it");
        });

        d.ui({ layout.constrain("ok.width == 10; ok.width == 20"); });
        d.settle();
        d.ui({ d.check(near(layout.frameOf(ok)[2], 10), "of two that can't both be met, the first holds"); });

        d.ui({ layout.remove(ok); });
        d.settle();
        d.ui({
            const all = layout.boundsInScene, c = cancel.boundsInScene;
            d.check(c.minX >= all.minX && c.maxX <= all.maxX, "Cancel, naming what's gone, is kept inside");
        });
        d.ui({ layout.add(ok, "left == 20; top == 100"); });
        d.settle();
        d.ui({
            d.check(near(layout.frameOf(ok)[0], 20), "OK's back, with new constraints, and none of its old ones");
            const c = layout.frameOf(cancel);
            d.check(near(c[0] + c[2], 20 - 8), "and Cancel's placed by it again, squeezed into what's left of it");
        });

        d.ui({ layout.clearConstraints(); });
        d.settle();
        d.ui({
            d.check(layout.boundsInScene.width >= 400, "clearing leaves the constraints property's");
            d.check(near(layout.frameOf(ok)[0], 0) && near(layout.frameOf(cancel)[0], 0), "and what nothing places is at the top left");
        });
    });
}

/// The same in a view: constraints on the layout, and on each child as it's added.
void view()
{
    Widget root;
    run("constraints: view", {
        root = View.parse!(`
            <ConstraintLayout constraints="width >= 300; height >= 100; ok.width == cancel.width @strong">
                <Button id="ok" text="OK" ConstraintLayout.constraints="right == parent.right - 10; bottom == parent.bottom - 10"/>
                <Button id="cancel" text="Cancel" ConstraintLayout.constraints="right == ok.left - 6; top == ok.top"/>
            </ConstraintLayout>`)();
        return root;
    }, (Driver d) {
        d.ui({
            auto layout = cast(ConstraintLayout) root;
            const all = layout.boundsInScene;
            const ok = layout.frameOf(layout.children[0]), cancel = layout.frameOf(layout.children[1]);
            d.check(near(ok[0] + ok[2], all.width - 10) && near(ok[1] + ok[3], all.height - 10), "OK in the corner");
            d.check(near(cancel[0] + cancel[2], ok[0] - 6) && near(cancel[1], ok[1]), "Cancel beside it");
            d.check(near(ok[2], cancel[2]), "as wide as each other");
        });
    });
}
