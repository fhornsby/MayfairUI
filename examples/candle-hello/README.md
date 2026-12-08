# Candle App (Mayfair)

A hello world for the [Candle](https://github.com/fhornsby/Lindos) desktop, written in Mayfair:
the Mayfair twin of the Laurel app template (LaurelAvaloniaTemplate). It has the look of
Dossier and Candle Settings: a sidebar, traffic lights at the top right, and light and dark
following the desktop.

On Candle the sidebar is frosted glass, as a macOS one is: the desktop shows through it blurred,
all the way up behind the title bar, while the page beside it stays opaque. The blur is the compositor's, asked for over
`ext-background-effect-v1`, the standard Wayland protocol for it. Where nothing blurs
(Translucency off in Candle Settings, or a desktop without the protocol, or X11) the window is
opaque, and it switches between the two while it runs. The Appearance page says which it is now.

```sh
cd examples/candle-hello && dub run
```

## What's where

* `source/app.d`: the window. It gives the scene its own title bar, which follows the sidebar,
  adds Mayfair's Candle stylesheet (`mayfair.theme.candle`) and its own, and asks for translucency
  with `app.setTranslucent(true)`.
* `resources/views/main.xml`: what's below the title bar, the sidebar and the first page.
* `resources/views/appearance.xml`, `source/appearance.d`: the second page, which follows
  `scene.translucentProperty`.
* `resources/strings.xml`: its text, each string in UK English, French, German and Chinese.
  It's shown in the desktop's language; try another with `LANGUAGE=fr dub run`, or build for one alone with
  `dub build --d-version=MayfairLanguage_fr`.
* `resources/views/candle.css`: what's this app's own: the sidebar's width, and the hello. The
  Candle palette (the template's colours), the frosted sidebar, the title bar and the traffic
  lights are in Mayfair's `themes/candle.css`. Give a part of the window `backdrop-blur: true`
  and a translucent background to make it glass too.
