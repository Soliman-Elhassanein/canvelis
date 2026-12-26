package com.canvelis.canvelis

import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

fun registerPageOptions(engine: FlutterEngine) {
    MethodChannel(engine.dartExecutor.binaryMessenger, "canvelis/web_blocking")
        .setMethodCallHandler { call, result ->
            val id = call.argument<Number>("id")!!.toLong()
            val view = WebViewFlutterAndroidExternalApi.getWebView(engine, id)
            if (view != null) {
                PageClient.configure(view, call.argument<Int>("mask")!!, call.argument<List<String>>("paused")!!)
            }
            result.success(null)
        }
}
