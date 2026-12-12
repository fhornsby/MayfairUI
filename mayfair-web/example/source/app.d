import std.string : indexOf, strip;

import mayfair;
import mayfair.web;

void main(string[] args)
{
    auto app = new App("Mayfair WebView");
    auto browser = new WebView(args.length > 1 ? args[1] : "https://example.org/").grow(1);

    auto address = new TextField().accessibleText("Address").grow(1);
    auto back = new Button("Back").disable(true).onAction({ browser.goBack(); });
    auto forward = new Button("Forward").disable(true).onAction({ browser.goForward(); });
    auto loading = new Button("Reload");
    auto status = new Label().visible(false);

    void open()
    {
        const url = address.text.strip;
        if (url.length)
            browser.load(url.indexOf(':') < 0 ? "https://" ~ url : url);
    }

    address.onAction(&open);
    loading.onAction({
        if (browser.loading)
            browser.stop();
        else
            browser.reload();
    });
    browser.locationProperty.addListener((oldValue, newValue) { address.setText(newValue); });
    browser.canGoBackProperty.addListener((oldValue, newValue) { back.setDisable(!newValue); });
    browser.canGoForwardProperty.addListener((oldValue, newValue) { forward.setDisable(!newValue); });
    browser.loadErrorProperty.addListener((oldValue, newValue) {
        status.setText(newValue);
        status.setVisible(newValue.length != 0);
    });
    browser.loadingProperty.addListener((oldValue, newValue) { loading.setText(newValue ? "Stop" : "Reload"); });

    auto bar = new Row().spacing(8).padding(8);
    bar.add(back);
    bar.add(forward);
    bar.add(loading);
    bar.add(address);
    auto content = new Column();
    content.add(bar);
    content.add(browser);
    content.add(status);
    app.scene = new Scene(content);
    app.run();
    browser.close();
}
