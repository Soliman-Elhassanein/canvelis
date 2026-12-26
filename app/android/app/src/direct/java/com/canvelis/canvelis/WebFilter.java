package com.canvelis.canvelis;

final class WebFilter {
    static {
        System.loadLibrary("web_filter");
    }

    static native boolean blocked(int mask, String url, String source, String top, String kind, String method);
    static native byte[] sheet(int mask, String url);
}
