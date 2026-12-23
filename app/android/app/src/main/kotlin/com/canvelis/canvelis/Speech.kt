package com.canvelis.canvelis

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

class Speech(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "canvelis/speech")
    private val main = Handler(Looper.getMainLooper())
    private var engine: TextToSpeech? = null
    private var ready = false
    private var waiting: (() -> Unit)? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "speak" -> whenReady { result.success(ready && speak(call)) }
                "stop" -> {
                    waiting?.invoke()
                    waiting = null
                    if (ready) engine?.stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun whenReady(work: () -> Unit) {
        if (ready) return work()
        waiting?.invoke()
        waiting = work
        if (engine != null) return
        engine = TextToSpeech(context) { status -> main.post { opened(status) } }
    }

    private fun opened(status: Int) {
        if (engine == null) return
        ready = status == TextToSpeech.SUCCESS
        if (ready) {
            engine?.setOnUtteranceProgressListener(Progress())
        } else {
            engine?.shutdown()
            engine = null
        }
        waiting?.invoke()
        waiting = null
    }

    private fun speak(call: MethodCall): Boolean {
        val engine = engine ?: return false
        val language = call.argument<String>("language")
        val locale = language?.let(Locale::forLanguageTag) ?: engine.defaultVoice?.locale ?: Locale.getDefault()
        if (engine.setLanguage(locale) < TextToSpeech.LANG_AVAILABLE) return false
        return engine.speak(call.argument<String>("text"), TextToSpeech.QUEUE_FLUSH, null,
            call.argument<Int>("id").toString()) == TextToSpeech.SUCCESS
    }

    private fun ended(utterance: String?, finished: Boolean) {
        val id = utterance?.toIntOrNull() ?: return
        main.post { channel.invokeMethod("ended", listOf(id, finished)) }
    }

    private inner class Progress : UtteranceProgressListener() {
        override fun onStart(utterance: String?) = Unit

        override fun onDone(utterance: String?) = ended(utterance, true)

        @Deprecated("Deprecated in Java")
        override fun onError(utterance: String?) = ended(utterance, false)

        override fun onError(utterance: String?, code: Int) = ended(utterance, false)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        main.removeCallbacksAndMessages(null)
        engine?.shutdown()
        engine = null
    }
}
