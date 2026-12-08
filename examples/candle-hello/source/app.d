/*
    A hello world for the Candle desktop, the Mayfair twin of the Laurel app template
    (LaurelAvaloniaTemplate): the look of Dossier and Candle Settings, with the traffic lights at
    the top right and light and dark following the desktop, and a sidebar of frosted glass where
    Candle blurs what's behind the window, running up behind the title bar as macOS's do. Where nothing blurs -- Translucency off in Candle Settings, or a
    desktop that doesn't offer blur over ext-background-effect-v1 -- it's an ordinary opaque
    window, and it goes from one to the other as it runs.

    resources/views/main.xml is the window below its title bar, and resources/views/candle.css its
    look. Its text is in resources/strings.xml, each string in UK English and in French, German
    and Chinese: it's shown in the language the desktop's set to, or try one with
    `LANGUAGE=fr dub run`, or build it in one alone with `dub build --d-version=MayfairLanguage_fr`.
*/
module app;

import mayfair;
import appearance;

/// What the window's content does: resources/views/main.xml says what it is.
@View("main.xml")
class MainWindow
{
public:
    @xml Dock dock;
    @xml NavigationList nav;
    @xml Column welcome;
    @xml Label greeting;
    AppearancePage appearance;

    // Called once the view's built. The sidebar's entries each show their page beside it
    void initialise()
    {
        appearance = new AppearancePage;
        nav.selectedIndexProperty.addListener((int was, int now) {
            dock.setCentre(now == 0 ? cast(Widget) welcome : appearance);
        });
    }

private:
    void sayHello()
    {
        greeting.setVisible(true);
    }
}

void main()
{
    auto app = new App("Candle App");
    app.setSize(640, 400);
    auto window = new MainWindow;
    auto scene = new Scene(View.load(window));
    // A title bar of its own, as the Candle apps have: the traffic lights, and the sidebar's glass
    // over the sidebar, following it
    scene.titleBar(new TitleBar().sidebar(window.nav));
    // The Candle look, then this app's own (resources/views/candle.css): on the scene rather than
    // the root, so the title bar's styled by them too
    scene.stylesheets.add(candleStylesheet);
    scene.stylesheets.add(stylesheet!(resource!"candle.css"));
    window.appearance.follow(scene);
    app.setTranslucent(true); // where the compositor blurs what's behind it, which Candle does
    app.scene = scene;
    app.run();
}
