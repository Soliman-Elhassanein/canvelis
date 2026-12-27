package com.canvelis.canvelis

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

class RecorderAudio(context: Context, messenger: BinaryMessenger) {
    private val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val channel = MethodChannel(messenger, "canvelis/recorder")
    private var held = false
    private val listener = AudioManager.OnAudioFocusChangeListener { change ->
        if (held && change < 0) channel.invokeMethod("stop", null)
    }
    private val request = if (Build.VERSION.SDK_INT >= 26) {
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(AudioAttributes.Builder().setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setOnAudioFocusChangeListener(listener)
            .setWillPauseWhenDucked(true)
            .build()
    } else null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "acquire" -> {
                    if (!held) {
                        val status = if (Build.VERSION.SDK_INT >= 26) {
                            audio.requestAudioFocus(request!!)
                        } else {
                            audio.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                        }
                        held = status == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
                    }
                    result.success(held)
                }
                "release" -> {
                    release()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun release() {
        if (!held) return
        held = false
        if (Build.VERSION.SDK_INT >= 26) audio.abandonAudioFocusRequest(request!!) else audio.abandonAudioFocus(listener)
    }

    fun dispose() {
        release()
        channel.setMethodCallHandler(null)
    }
}
