package com.canvelis.canvelis;

import android.graphics.Bitmap;
import android.net.Uri;
import android.net.http.SslError;
import android.os.Message;
import android.view.KeyEvent;
import android.webkit.*;
import androidx.webkit.ScriptHandler;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.Collections;
import java.util.concurrent.Executors;
import java.util.concurrent.Executor;
import org.json.JSONObject;

final class PageClient extends WebViewClient {
    private static final Executor styles = Executors.newSingleThreadExecutor();
    private static final String bridge = "canvelisStyle";
    private final WebViewClient original;
    private volatile String top;
    private volatile Rules rules;
    private ScriptHandler script;

    private PageClient(WebViewClient original, String address) {
        this.original = original;
        top = address;
    }

    static void configure(WebView view, int mask, List<String> paused) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.GET_WEB_VIEW_CLIENT)) return;
        WebViewClient current = WebViewCompat.getWebViewClient(view);
        if (current == null) return;
        PageClient client = current instanceof PageClient previous ? previous : new PageClient(current, view.getUrl());
        Rules previousRules = client.rules;
        client.rules = new Rules(mask, paused);
        if (client.script != null) {
            client.script.remove();
            client.script = null;
            WebViewCompat.removeWebMessageListener(view, bridge);
        }
        if ((mask & 5) != 0 && WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
                && WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            client.install(view);
        }
        view.setWebViewClient(mask == 0 ? client.original : client);
        if (previousRules != null && previousRules.mask == mask
                && previousRules.active(client.top) != client.rules.active(client.top)) view.reload();
    }

    private void install(WebView view) {
        Set<String> origins = Collections.singleton("*");
        WebViewCompat.addWebMessageListener(view, bridge, origins, (page, message, origin, main, reply) -> {
            Rules snapshot = rules;
            String address = origin.toString();
            if (!snapshot.active(main ? address : top) || origin.getHost() == null) {
                reply.postMessage("");
                return;
            }
            styles.execute(() -> {
                String css = snapshot.css(address);
                page.post(() -> reply.postMessage(snapshot == rules ? css : ""));
            });
        });
        script = WebViewCompat.addDocumentStartJavaScript(view, START, origins);
    }

    @Override
    public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
        WebResourceResponse response = original.shouldInterceptRequest(view, request);
        if (response != null) return response;
        if (request.isForMainFrame()) {
            top = request.getUrl().toString();
            return null;
        }
        Rules snapshot = rules;
        String page = top;
        if ((snapshot.mask & 3) == 0 || !snapshot.active(page)) return null;
        String source = null;
        String kind = "other";
        for (Map.Entry<String, String> header : request.getRequestHeaders().entrySet()) {
            String key = header.getKey();
            if (key.equalsIgnoreCase("Referer")) source = header.getValue();
            if (key.equalsIgnoreCase("Sec-Fetch-Dest")) {
                kind = switch (header.getValue()) {
                    case "iframe", "frame" -> "subdocument";
                    case "style" -> "stylesheet";
                    case "worker", "sharedworker", "serviceworker", "script" -> "script";
                    case "image", "font", "object" -> header.getValue();
                    case "video", "audio" -> "media";
                    case "empty" -> "xmlhttprequest";
                    default -> "other";
                };
            }
        }
        if (kind.equals("other")) {
            String path = request.getUrl().getLastPathSegment();
            if (path != null && (path.endsWith(".js") || path.endsWith(".mjs"))) kind = "script";
            if (path != null && path.endsWith(".css")) kind = "stylesheet";
        }
        if (source == null || source.isEmpty()) source = page;
        return WebFilter.blocked(snapshot.mask, request.getUrl().toString(), source, page, kind, request.getMethod())
            ? new WebResourceResponse("text/plain", "UTF-8", null) : null;
    }

    private record Rules(int mask, List<String> paused) {
        boolean active(String url) {
            if (mask == 0 || url == null) return false;
            String host = Uri.parse(url).getHost();
            return host != null && !paused.contains(host);
        }

        String css(String url) {
            return new String(WebFilter.sheet(mask, url), StandardCharsets.UTF_8);
        }
    }

    @Override
    public void onPageStarted(WebView view, String url, Bitmap favicon) {
        top = url;
        original.onPageStarted(view, url, favicon);
    }

    @Override
    public void onPageFinished(WebView view, String url) {
        original.onPageFinished(view, url);
        Rules snapshot = rules;
        if (script == null && (snapshot.mask & 5) != 0 && snapshot.active(url)) {
            styles.execute(() -> {
                String css = snapshot.css(url);
                view.post(() -> {
                    if (snapshot == rules && url.equals(view.getUrl()) && !css.isEmpty()) {
                        view.evaluateJavascript(INSTALL + "(" + JSONObject.quote(css) + ")", null);
                    }
                });
            });
        }
    }

    @Override
    public void doUpdateVisitedHistory(WebView view, String url, boolean reload) {
        top = url;
        original.doUpdateVisitedHistory(view, url, reload);
    }

    @Override
    public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
        return original.shouldOverrideUrlLoading(view, request);
    }

    @Override
    public void onReceivedHttpError(WebView view, WebResourceRequest request, WebResourceResponse response) {
        original.onReceivedHttpError(view, request, response);
    }

    @Override
    public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
        original.onReceivedError(view, request, error);
    }

    @Override
    public void onReceivedHttpAuthRequest(WebView view, HttpAuthHandler handler, String host, String realm) {
        original.onReceivedHttpAuthRequest(view, handler, host, realm);
    }

    @Override
    public void onFormResubmission(WebView view, Message cancel, Message resend) {
        original.onFormResubmission(view, cancel, resend);
    }

    @Override
    public void onLoadResource(WebView view, String url) {
        original.onLoadResource(view, url);
    }

    @Override
    public void onPageCommitVisible(WebView view, String url) {
        original.onPageCommitVisible(view, url);
    }

    @Override
    public void onReceivedClientCertRequest(WebView view, ClientCertRequest request) {
        original.onReceivedClientCertRequest(view, request);
    }

    @Override
    public void onReceivedLoginRequest(WebView view, String realm, String account, String args) {
        original.onReceivedLoginRequest(view, realm, account, args);
    }

    @Override
    public void onReceivedSslError(WebView view, SslErrorHandler handler, SslError error) {
        original.onReceivedSslError(view, handler, error);
    }

    @Override
    public void onScaleChanged(WebView view, float oldScale, float newScale) {
        original.onScaleChanged(view, oldScale, newScale);
    }

    @Override
    public void onUnhandledKeyEvent(WebView view, KeyEvent event) {
        original.onUnhandledKeyEvent(view, event);
    }

    private static final String INSTALL = """
        ((rules) => {
          if (!rules) return;
          const text = [];
          const css = rules.replace(/^(.+):has-text\\(Shorts\\)\\{display:none!important\\}$/gm, (_, selector) => {
            text.push(selector);
            return '';
          });
          if ('adoptedStyleSheets' in document && 'replaceSync' in CSSStyleSheet.prototype) {
            const sheet = new CSSStyleSheet();
            sheet.replaceSync(css);
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
          } else {
            const style = document.createElement('style');
            style.textContent = css;
            (document.head || document.documentElement).appendChild(style);
          }
          if (!text.length) return;
          const selector = text.join(',');
          const update = () => {
            for (const node of document.querySelectorAll(selector)) {
              if (node.textContent.includes('Shorts')) node.style.setProperty('display', 'none', 'important');
            }
          };
          new MutationObserver(update).observe(document, {childList:true, characterData:true, subtree:true});
          update();
        })
        """;

    private static final String START = """
        (() => {
          if (!/^https?:$/.test(location.protocol)) return;
          const channel = window.canvelisStyle;
          delete window.canvelisStyle;
          const cover = new CSSStyleSheet();
          cover.replaceSync(':root{visibility:hidden!important}');
          const show = () => document.adoptedStyleSheets = document.adoptedStyleSheets.filter(s => s !== cover);
          const timer = setTimeout(show, 1000);
          document.adoptedStyleSheets = [...document.adoptedStyleSheets, cover];
          channel.onmessage = event => {
            try {
        """ + INSTALL + """
              (event.data);
            } finally {
              clearTimeout(timer);
              show();
            }
          };
          channel.postMessage('');
        })()
        """;
}
