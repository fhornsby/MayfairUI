module tests.textview;

import core.time : MonoTime, msecs;
import std.array : join, replicate;
import std.conv : to;
import std.format : format;
import harness;
import mayfair;

/// Editing by the keys a code editor has: typing, indenting as it goes, undoing in runs, moving
/// by words and lines, selecting, the clipboard, indenting and moving lines, commenting.
void editing()
{
    TextView view;
    TextBuffer buffer;
    run("text view: editing", {
        buffer = new TextBuffer("int main()\n{\n    return 0;\n}");
        view = new TextView(buffer).showLineNumbers(true).prefSize(600, 400);
        view.setLineComment("//");
        return cast(Widget) view;
    }, (Driver d) {
        d.preserveClipboard();
        d.ui({ view.requestFocus(); view.placeCaret(TextPosition(2, 13)); });
        d.settle();
        // Typing after the last line's text, then Enter: indented as that line
        d.type(" // done");
        d.key(SDL_Keycode.SDLK_RETURN);
        d.type("x");
        d.ui({
            d.expect(buffer.line(2), "    return 0; // done");
            d.expect(buffer.line(3), "    x", "the new line, indented as the last");
            d.expect(view.caretPosition, TextPosition(3, 5));
        });
        // Undo: the typing as a run, then the new line
        d.key(SDL_Keycode.SDLK_Z, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(buffer.line(3), "    ", "the run of typing undone"); });
        d.key(SDL_Keycode.SDLK_Z, SDL_Keymod.KMOD_LCTRL);
        d.key(SDL_Keycode.SDLK_Z, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(buffer.text, "int main()\n{\n    return 0;\n}", "and the rest, back as it was"); });
        d.key(SDL_Keycode.SDLK_Z, cast(SDL_Keymod) (SDL_Keymod.KMOD_LCTRL | SDL_Keymod.KMOD_LSHIFT));
        d.ui({ d.expect(buffer.line(2), "    return 0; // done", "redone"); });

        // After an opening brace: a level further, and the closer on a line of its own
        d.ui({ buffer.setText("void f() {}"); view.placeCaret(TextPosition(0, 10)); });
        d.key(SDL_Keycode.SDLK_RETURN);
        d.ui({
            d.expect(buffer.text, "void f() {\n\t\n}", "the closer below, the caret indented between");
            d.expect(view.caretPosition, TextPosition(1, 1));
        });

        // Home: to the first non-blank, then the start; words with Ctrl, selecting with Shift
        d.ui({ buffer.setText("    alpha beta.gamma"); view.placeCaret(TextPosition(0, 20)); });
        d.key(SDL_Keycode.SDLK_HOME);
        d.ui({ d.expect(view.caretPosition.column, 4, "Home: the first non-blank"); });
        d.key(SDL_Keycode.SDLK_HOME);
        d.ui({ d.expect(view.caretPosition.column, 0, "again: the line's start"); });
        d.key(SDL_Keycode.SDLK_RIGHT, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(view.caretPosition.column, 9, "Ctrl+Right: past the next word"); });
        d.key(SDL_Keycode.SDLK_RIGHT, cast(SDL_Keymod) (SDL_Keymod.KMOD_LCTRL | SDL_Keymod.KMOD_LSHIFT));
        d.ui({ d.expect(view.selectedText, " beta", "selecting a word to the right"); });
        d.key(SDL_Keycode.SDLK_C, SDL_Keymod.KMOD_LCTRL);
        d.key(SDL_Keycode.SDLK_END);
        d.key(SDL_Keycode.SDLK_V, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(buffer.line(0), "    alpha beta.gamma beta", "copied, and pasted at the end"); });
        d.key(SDL_Keycode.SDLK_BACKSPACE, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(buffer.line(0), "    alpha beta.gamma ", "Ctrl+Backspace: a word"); });

        // Indenting and outdenting lines, moving them, deleting them, commenting them out
        d.ui({ buffer.setText("a\nb\nc"); view.select(TextPosition(0, 0), TextPosition(1, 1)); });
        d.key(SDL_Keycode.SDLK_TAB);
        d.ui({ d.expect(buffer.text, "\ta\n\tb\nc", "Tab: the lines selected indented"); });
        d.key(SDL_Keycode.SDLK_TAB, SDL_Keymod.KMOD_LSHIFT);
        d.ui({ d.expect(buffer.text, "a\nb\nc", "Shift+Tab: back"); view.placeCaret(TextPosition(0, 0)); });
        d.key(SDL_Keycode.SDLK_DOWN, SDL_Keymod.KMOD_LALT);
        d.ui({ d.expect(buffer.text, "b\na\nc", "Alt+Down: the line moved down"); d.expect(view.caretPosition.line, 1, "with the caret"); });
        d.key(SDL_Keycode.SDLK_SLASH, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(buffer.line(1), "// a", "Ctrl+/: commented out"); });
        d.key(SDL_Keycode.SDLK_SLASH, SDL_Keymod.KMOD_LCTRL);
        d.ui({ d.expect(buffer.line(1), "a", "and back in"); });
        d.key(SDL_Keycode.SDLK_K, cast(SDL_Keymod) (SDL_Keymod.KMOD_LCTRL | SDL_Keymod.KMOD_LSHIFT));
        d.ui({ d.expect(buffer.text, "b\nc", "Ctrl+Shift+K: the line deleted"); });

        // Spaces for tabs, to the next stop; Backspace a level
        d.ui({ view.setInsertSpaces(true); buffer.setText("ab"); view.placeCaret(TextPosition(0, 2)); });
        d.key(SDL_Keycode.SDLK_TAB);
        d.ui({ d.expect(buffer.line(0), "ab  ", "spaces to the next stop"); buffer.setText("        x"); view.placeCaret(TextPosition(0, 8)); });
        d.key(SDL_Keycode.SDLK_BACKSPACE);
        d.ui({ d.expect(buffer.line(0), "    x", "Backspace in indentation: a level"); });
    });
}

/// The pointer: a click puts the caret there, a drag selects, a double click a word, a triple a line.
void pointer()
{
    TextView view;
    TextBuffer buffer;
    run("text view: the pointer", {
        buffer = new TextBuffer("first line here\nsecond line\nthird");
        view = new TextView(buffer).prefSize(500, 300);
        return cast(Widget) view;
    }, (Driver d) {
        d.settle();
        Bounds second, here;
        d.ui({
            second = view.rectInScene(TextPosition(1, 0));
            here = view.rectInScene(TextPosition(0, 11));
        });
        d.click(second.minX + 1, second.centreY);
        d.ui({ d.expect(view.caretPosition, TextPosition(1, 0), "a click, the caret there"); });
        d.press(second.minX + 1, second.centreY);
        d.move(here.minX + 30, here.centreY);
        d.release(here.minX + 1, here.centreY);
        d.ui({ d.expect(view.selectedText, "here\n", "dragged back up: selected"); });
        Bounds word;
        d.ui({ word = view.rectInScene(TextPosition(1, 8)); });
        d.click(word.centreX, word.centreY, 2);
        d.ui({ d.expect(view.selectedText, "line", "a double click: the word"); });
        d.click(word.centreX, word.centreY, 3);
        d.ui({ d.expect(view.selectedText, "second line\n", "a triple click: the line"); });
    });
}

/// Finding: every match highlighted and counted, the next selected, replaced one at a time and all at once.
void finding()
{
    TextView view;
    TextBuffer buffer;
    run("text view: finding and replacing", {
        buffer = new TextBuffer("let foo = 1;\nfoo += food;\nprint(foo);");
        view = new TextView(buffer).prefSize(500, 300);
        return cast(Widget) view;
    }, (Driver d) {
        d.ui({
            view.find("foo", false, true);
            d.expect(view.matchCount, 3, "whole words: food isn't one");
            d.expect(view.selectionStart, TextPosition(0, 4), "the first selected");
            view.findNext();
            d.expect(view.selectionStart, TextPosition(1, 0));
            view.replaceNext("bar");
            d.expect(buffer.line(1), "bar += food;", "replaced");
            d.expect(view.selectionStart, TextPosition(2, 6), "and on to the next");
            d.expect(view.replaceAll("baz"), 2, "the rest, all at once");
            d.expect(buffer.text, "let baz = 1;\nbar += food;\nprint(baz);");
            view.undo();
            d.expect(buffer.text, "let foo = 1;\nbar += food;\nprint(foo);", "replacing all, undone as one");
        });
    });
}

/// A big file: a hundred thousand lines, opened, scrolled to the end and typed into, at a speed
/// that doesn't depend on its size, since only what's near the view is drawn.
void bigFile()
{
    TextView view;
    TextBuffer buffer;
    run("text view: a big file", {
        string[] lines;
        foreach (i; 0 .. 100_000)
            lines ~= format!"line %s: the quick brown fox jumps over the lazy dog"(i);
        buffer = new TextBuffer(lines.join("\n"));
        view = new TextView(buffer).showLineNumbers(true).prefSize(700, 500);
        return cast(Widget) view;
    }, (Driver d) {
        d.ui({ view.requestFocus(); });
        d.settle();
        d.key(SDL_Keycode.SDLK_END, SDL_Keymod.KMOD_LCTRL);
        d.settle();
        const start = MonoTime.currTime;
        d.type("typed at the end");
        d.settle();
        const took = MonoTime.currTime - start;
        d.ui({
            d.expect(buffer.line(99_999), "line 99999: the quick brown fox jumps over the lazy dog" ~ "typed at the end");
            d.check(view.caretPosition.line == 99_999, "at the end");
            Bounds caret = view.rectInScene(view.caretPosition);
            Bounds b = view.boundsInScene;
            d.check(caret.minY >= b.minY && caret.maxY <= b.maxY, format!"the caret in view: %s in %s"(caret, b));
        });
        d.check(took < 3000.msecs, format!"typing at the end of 100,000 lines, quickly: %s"(took));
    });
}

/// Wrapping: long lines in rows at the view's width, broken between words, indented as the line
/// is; Up and Down by rows; a click on a row after the first; the view no wider than it is.
void wrapping()
{
    TextView view;
    TextBuffer buffer;
    enum long_ = "    the quick brown fox jumps over the lazy dog and keeps on running far past the end of the view";
    run("text view: wrapping", {
        buffer = new TextBuffer("short\n" ~ long_ ~ "\nlast");
        view = new TextView(buffer).wrapText(true).showLineNumbers(true).prefSize(300, 300);
        return cast(Widget) new Column().fillWidth(false).add(view);
    }, (Driver d) {
        d.ui({ view.requestFocus(); view.placeCaret(TextPosition(1, 4)); });
        d.settle();
        Bounds first, second, last, start, b;
        d.ui({
            b = view.boundsInScene;
            first = view.rectInScene(TextPosition(1, 4));
            start = view.rectInScene(TextPosition(0, 0));
            last = view.rectInScene(TextPosition(2, 0));
            second = view.rectInScene(TextPosition(1, long_.length));
            const lh = view.lineHeight;
            d.check(last.minY - first.minY >= 3 * lh - 0.5f, format!"the long line in rows: from %s to %s"(first.minY, last.minY));
            d.check(second.maxX <= b.maxX, format!"its end in the view across: %s in %s"(second, b));
            // Every place on the line within the view, across
            foreach (c; 0 .. long_.length + 1)
            {
                const r = view.rectInScene(TextPosition(1, c));
                if (r.minX > b.maxX - 4)
                {
                    d.fail(format!"column %s past the view's edge: %s"(c, r));
                    break;
                }
            }
            // Rows after the first indented as the line is
            d.check(second.minX >= first.minX - 1, format!"a later row indented as the line: %s, the line's at %s"(second.minX, first.minX));
        });
        // Down: a row at a time, through the long line, then on to the next
        float y = first.minY;
        int rows;
        foreach (i; 0 .. 10)
        {
            d.key(SDL_Keycode.SDLK_DOWN);
            TextPosition at;
            Bounds r;
            d.ui({ at = view.caretPosition; r = view.rectInScene(at); });
            if (at.line != 1)
            {
                d.expect(at.line, 2, "past the long line's rows, the next line");
                break;
            }
            d.check(r.minY > y, format!"Down: a row down, %s after %s"(r.minY, y));
            y = r.minY;
            rows++;
        }
        d.check(rows >= 2, format!"Down took %s rows to cross the long line"(rows));
        d.key(SDL_Keycode.SDLK_UP);
        d.ui({ d.expect(view.caretPosition.line, 1, "Up: back onto the long line's last row"); });

        // A click on the long line's second row: a place on it, not the first's
        Bounds row1;
        d.ui({ row1 = view.rectInScene(TextPosition(1, 4)); });
        float h;
        d.ui({ h = view.lineHeight; });
        d.click(row1.minX + 20, row1.centreY + h);
        d.ui({
            const at = view.caretPosition;
            d.expect(at.line, 1, "a click on the second row: the long line");
            d.check(at.column > 20, format!"and a place on its second row: column %s"(at.column));
            const r = view.rectInScene(at);
            d.check(r.minY > row1.minY + h / 2, "drawn on the second row");
        });

        // Narrower: more rows; off, back to one
        int narrow;
        d.ui({ view.prefWidth(200); });
        d.settle();
        d.ui({
            const lh = view.lineHeight;
            const r1 = view.rectInScene(TextPosition(1, 0)), r2 = view.rectInScene(TextPosition(2, 0));
            narrow = cast(int) ((r2.minY - r1.minY) / lh + 0.5f);
            d.check(narrow >= 4, format!"narrower, more rows: %s"(narrow));
            view.setWrapText(false);
        });
        d.settle();
        d.ui({
            const r1 = view.rectInScene(TextPosition(1, 0)), r2 = view.rectInScene(TextPosition(2, 0));
            d.check(r2.minY - r1.minY < view.lineHeight * 1.5f, "unwrapped: a line a row");
        });
    });
}

/// A big file, wrapped: its lines' rows estimated but for those near the view, so opening it and
/// going to its end is quick; and what's at the end's drawn where the caret is.
void bigWrapped()
{
    TextView view;
    TextBuffer buffer;
    run("text view: a big file, wrapped", {
        string[] lines;
        foreach (i; 0 .. 100_000)
            lines ~= format!"line %s: the quick brown fox jumps over the lazy dog, and then over it again"(i);
        buffer = new TextBuffer(lines.join("\n"));
        view = new TextView(buffer).wrapText(true).showLineNumbers(true).prefSize(400, 400);
        return cast(Widget) new Column().fillWidth(false).add(view);
    }, (Driver d) {
        d.ui({ view.requestFocus(); });
        d.settle();
        const start = MonoTime.currTime;
        d.key(SDL_Keycode.SDLK_END, SDL_Keymod.KMOD_LCTRL);
        d.settle();
        d.type("!");
        d.settle();
        const took = MonoTime.currTime - start;
        d.ui({
            d.check(view.caretPosition.line == 99_999, "at the end");
            Bounds caret = view.rectInScene(view.caretPosition);
            Bounds b = view.boundsInScene;
            d.check(caret.minY >= b.minY && caret.maxY <= b.maxY + 1, format!"the caret in view: %s in %s"(caret, b));
            d.check(caret.maxX <= b.maxX, format!"and across: %s in %s"(caret, b));
        });
        d.check(took < 3000.msecs, format!"to the end of 100,000 wrapped lines, quickly: %s"(took));
        // Back to the start: the first line at the top
        d.key(SDL_Keycode.SDLK_HOME, SDL_Keymod.KMOD_LCTRL);
        d.settle();
        d.ui({
            Bounds caret = view.rectInScene(TextPosition(0, 0));
            Bounds b = view.boundsInScene;
            d.check(caret.minY >= b.minY && caret.minY < b.minY + 3 * view.lineHeight, format!"back at the top: %s in %s"(caret, b));
        });
    });
}

/// Text dragged: the selection, pressed and dragged, moved where it's let go -- in the view, as
/// one step to undo, or to another -- copied with Ctrl; and a press in it that doesn't move, a click.
void draggingText()
{
    TextView view, other;
    TextBuffer buffer, otherBuffer;
    run("text view: dragging text", {
        buffer = new TextBuffer("one two three");
        otherBuffer = new TextBuffer("other: ");
        view = new TextView(buffer).prefSize(400, 100);
        other = new TextView(otherBuffer).prefSize(400, 100);
        return cast(Widget) new Column().padding(16).spacing(16).fillWidth(false).add(view).add(other);
    }, (Driver d) {
        Bounds inIt, end;
        void drag(Bounds from, float toX, float toY)
        {
            d.press(from.centreX, from.centreY);
            d.move(from.centreX + 8, from.centreY);
            d.move(toX, toY);
            d.release(toX, toY);
        }
        d.ui({
            view.select(TextPosition(0, 4), TextPosition(0, 7));
            inIt = view.rectInScene(TextPosition(0, 5));
            end = view.rectInScene(TextPosition(0, 13));
        });
        drag(inIt, end.minX + 2, end.centreY);
        d.ui({
            d.expect(buffer.text, "one  threetwo", "moved to the end");
            d.expect(view.selectedText, "two", "and selected there");
            view.undo();
            d.expect(buffer.text, "one two three", "undone as one");
        });

        // With Ctrl: copied
        d.ui({ view.select(TextPosition(0, 4), TextPosition(0, 7)); inIt = view.rectInScene(TextPosition(0, 5)); });
        d.press(inIt.centreX, inIt.centreY);
        d.move(inIt.centreX + 8, inIt.centreY);
        d.hold(SDL_Keymod.KMOD_LCTRL);
        d.move(end.minX + 2, end.centreY);
        d.release(end.minX + 2, end.centreY);
        d.hold(SDL_Keymod.KMOD_NONE);
        d.ui({ d.expect(buffer.text, "one two threetwo", "Ctrl: copied"); view.undo(); });

        // Into the other view: moved out of this one
        Bounds there;
        d.ui({
            view.select(TextPosition(0, 4), TextPosition(0, 7));
            inIt = view.rectInScene(TextPosition(0, 5));
            there = other.rectInScene(TextPosition(0, 7));
        });
        drag(inIt, there.minX + 2, there.centreY);
        d.ui({
            d.expect(otherBuffer.text, "other: two", "dropped in the other");
            d.expect(buffer.text, "one  three", "and gone from here");
        });

        // A press in the selection that doesn't move: the caret there
        d.ui({ buffer.setText("one two three"); view.select(TextPosition(0, 4), TextPosition(0, 7)); inIt = view.rectInScene(TextPosition(0, 5)); });
        d.click(inIt.minX + 1, inIt.centreY);
        d.ui({
            d.check(!view.hasSelection, "a click in the selection: no selection");
            d.expect(view.caretPosition, TextPosition(0, 5));
        });
    });
}
