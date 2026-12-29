package com.canvelis.canvelis

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.Settings
import android.system.ErrnoException
import android.system.OsConstants
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import java.io.File
import java.io.FileNotFoundException
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.PorterDuff
import android.os.Bundle
import android.view.MotionEvent
import android.view.PointerIcon
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.webkit.MimeTypeMap
import androidx.graphics.lowlatency.CanvasFrontBufferedRenderer
import androidx.graphics.surface.SurfaceControlCompat
import androidx.input.motionprediction.MotionEventPredictor
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi
import java.util.concurrent.Executor
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val REQUEST_CREATE_EXPORT = 4501
        private const val REQUEST_STORAGE_ACCESS = 4502
        private const val REQUEST_PICK_PDF = 4503
        private const val REQUEST_MICROPHONE = 4504
        private const val REQUEST_WEB_FILES = 4505
    }

    private data class Point(val x: Float, val y: Float, val pressure: Float)
    private data class Batch(
        val points: List<Point>,
        val predicted: List<Point>,
        val samples: List<Map<String, Any?>>,
    )

    private var statusBarWasVisible: Boolean? = null
    private lateinit var channel: MethodChannel
    private var cursorChannel: MethodChannel? = null
    private var exportChannel: MethodChannel? = null
    private var velloTextureChannel: VelloTextureChannel? = null
    private var speech: Speech? = null
    private var pendingCreateDocument: MethodChannel.Result? = null
    private var pendingStorageAccess: MethodChannel.Result? = null
    private var pendingWebFiles: MethodChannel.Result? = null
    private val pickedPdf = PickedPdf(this)
    private var pendingPdf: MethodChannel.Result? = null
    private var pendingMicrophone: MethodChannel.Result? = null
    private var recorderAudio: RecorderAudio? = null
    private val exportExecutor = Executors.newSingleThreadExecutor()
    private lateinit var surface: SurfaceView
    private var renderer: CanvasFrontBufferedRenderer<Batch>? = null
    private var predictor: MotionEventPredictor? = null
    private var enabled = false
    private var prediction = false
    private var activePointer: Int? = null
    private var gesture = false
    private var penMode = false
    private var canvasTop: Float? = null
    private var paletteBounds: List<Double>? = null
    private var compactControls = emptyList<android.graphics.RectF>()
    private var pdfPages = emptyList<android.graphics.RectF>()
    private val points = mutableListOf<Point>()
    private val renderedSamples = mutableListOf<Map<String, Any?>>()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0xFF202020.toInt()
        strokeCap = Paint.Cap.ROUND
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/status_bar")
            .setMethodCallHandler { call, result ->
                if (call.method != "setFocusMode") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val bars = WindowInsetsCompat.Type.statusBars()
                val decor = window.decorView
                val controller = WindowCompat.getInsetsController(window, decor)
                if (call.arguments == true) {
                    if (statusBarWasVisible == null) {
                        statusBarWasVisible = ViewCompat.getRootWindowInsets(decor)?.isVisible(bars) ?: true
                    }
                    controller.hide(bars)
                } else {
                    statusBarWasVisible?.let { visible ->
                        if (visible) controller.show(bars) else controller.hide(bars)
                    }
                    statusBarWasVisible = null
                }
                result.success(null)
            }
        speech = Speech(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/updates")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "installSource" -> {
                            val installer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                                packageManager.getInstallSourceInfo(packageName).installingPackageName
                            } else {
                                installerBeforeAndroid11()
                            }
                            result.success(installer)
                        }
                        "directories" -> result.success(mapOf(
                            "data" to filesDir.path,
                            "cache" to cacheDir.path,
                        ))
                        "canInstall" -> result.success(canInstallUpdates())
                        "openInstallSettings" -> {
                            startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.fromParts("package", packageName, null)))
                            result.success(null)
                        }
                        "installApk" -> {
                            check(canInstallUpdates())
                            val file = File(call.arguments as String).canonicalFile
                            require(file.parentFile == File(cacheDir, "updates").canonicalFile)
                            require(file.extension == "apk" && file.isFile)
                            val uri = FileProvider.getUriForFile(this, "$packageName.updates", file)
                            startActivity(Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            })
                            result.success(null)
                        }
                        "openUrl" -> {
                            val uri = Uri.parse(call.arguments as String)
                            val intent = Intent(Intent.ACTION_VIEW, uri)
                            when (uri.scheme) {
                                "market" -> intent.setPackage("com.android.vending")
                                "appmarket" -> intent.setPackage("com.huawei.appmarket")
                                "http", "https", "mailto" -> Unit
                                else -> error("Unsupported update link")
                            }
                            startActivity(intent)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("update_platform", error.message, null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/storage")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasAccess" -> result.success(hasStorageAccess())
                    "requestAccess" -> {
                        finishStorageAccess()
                        pendingStorageAccess = result
                        requestStorageAccess()
                    }
                    "pickWebFiles" -> {
                        if (pendingWebFiles != null) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        val types = webFileTypes(call.argument<List<String>>("types").orEmpty())
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = types.singleOrNull() ?: "*/*"
                            if (types.size > 1) putExtra(Intent.EXTRA_MIME_TYPES, types.toTypedArray())
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, call.argument<Boolean>("multiple") == true)
                        }
                        pendingWebFiles = result
                        try {
                            startActivityForResult(intent, REQUEST_WEB_FILES)
                        } catch (error: ActivityNotFoundException) {
                            pendingWebFiles = null
                            result.success(null)
                        }
                    }
                    "openPdf", "closePdf" -> {
                        exportExecutor.execute {
                            val path = runCatching {
                                val key = call.arguments as String
                                if (call.method == "openPdf") pickedPdf.reopen(Uri.parse(key))
                                else {
                                    pickedPdf.close(key)
                                    null
                                }
                            }.getOrNull()
                            runOnUiThread { result.success(path) }
                        }
                    }
                    "pickPdf" -> {
                        pendingPdf?.success(null)
                        pendingPdf = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/pdf"
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                        }
                        try {
                            startActivityForResult(intent, REQUEST_PICK_PDF)
                        } catch (error: ActivityNotFoundException) {
                            pendingPdf = null
                            result.error("picker_unavailable", error.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        recorderAudio = RecorderAudio(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/microphone")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "request" -> {
                        finishMicrophone()
                        pendingMicrophone = result
                        requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQUEST_MICROPHONE)
                    }
                    else -> result.notImplemented()
                }
            }
        registerPageOptions(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/web_page")
            .setMethodCallHandler { call, result ->
                val page = WebViewFlutterAndroidExternalApi.getWebView(flutterEngine, (call.arguments as Number).toLong())
                if (call.method == "rest") page?.onPause() else page?.onResume()
                result.success(null)
            }
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ink_layer")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setEnabled" -> {
                    enabled = call.arguments as Boolean
                    if (enabled && !::surface.isInitialized) createInkSurface()
                    clearInk(force = true)
                    result.success(null)
                }
                "setPrediction" -> {
                    prediction = call.arguments as Boolean
                    predictor = if (prediction && ::surface.isInitialized) MotionEventPredictor.newInstance(surface) else null
                    if (enabled && points.isNotEmpty()) render(emptyList(), emptyList())
                    result.success(null)
                }
                "setCanvasTop" -> {
                    canvasTop = (call.arguments as Number).toFloat()
                    result.success(null)
                }
                "setPdfPages", "setCompactControls" -> {
                    val bounds = call.arguments<List<Double>>().orEmpty().chunked(4).map { (l, t, r, b) ->
                        android.graphics.RectF(l.toFloat(), t.toFloat(), r.toFloat(), b.toFloat())
                    }
                    if (call.method == "setPdfPages") pdfPages = bounds else compactControls = bounds
                    result.success(null)
                }
                "setPaletteBounds" -> {
                    paletteBounds = call.arguments<List<Double>>()
                    result.success(null)
                }
                "clear" -> {
                    clearInk(force = false)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        cursorChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/cursor")
        velloTextureChannel = VelloTextureChannel(flutterEngine)
        cursorChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "setImageCursor" -> result.success(applyImageCursor(call.arguments))
                "resetCursor" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        findFlutterView(window?.decorView)?.pointerIcon = null
                        if (::surface.isInitialized) surface.pointerIcon = null
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        exportChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/export")
        exportChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "createDocument" -> {
                    val suggestedName = call.argument<String>("suggestedName") ?: "Canvas"
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    pendingCreateDocument?.success(null)
                    pendingCreateDocument = result
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = mimeType
                        putExtra(Intent.EXTRA_TITLE, suggestedName)
                    }
                    try {
                        startActivityForResult(intent, REQUEST_CREATE_EXPORT)
                    } catch (error: Exception) {
                        pendingCreateDocument = null
                        result.error("picker_unavailable", error.message, null)
                    }
                }
                "writeDocument" -> {
                    val uriString = call.argument<String>("uri")
                    val bytes = call.argument<ByteArray>("bytes")
                    if (uriString == null || bytes == null) {
                        result.success("other")
                        return@setMethodCallHandler
                    }
                    val uri = Uri.parse(uriString)
                    exportExecutor.execute {
                        val reason = writeContentDocument(uri, bytes)
                        runOnUiThread { result.success(reason) }
                    }
                }
                "deleteDocument" -> {
                    val uriString = call.argument<String>("uri")
                    if (uriString == null) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    val uri = Uri.parse(uriString)
                    exportExecutor.execute {
                        deleteContentDocument(uri)
                        runOnUiThread { result.success(null) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun hasStorageAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }

    private fun requestStorageAccess() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), REQUEST_STORAGE_ACCESS)
            return
        }
        try {
            startActivityForResult(
                Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.fromParts("package", packageName, null)),
                REQUEST_STORAGE_ACCESS)
        } catch (_: ActivityNotFoundException) {
            finishStorageAccess()
        }
    }

    private fun finishStorageAccess() {
        pendingStorageAccess?.success(hasStorageAccess())
        pendingStorageAccess = null
    }

    private fun finishMicrophone() {
        pendingMicrophone?.success(
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
        pendingMicrophone = null
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray,
    ) {
        if (requestCode == REQUEST_STORAGE_ACCESS) {
            finishStorageAccess()
            return
        }
        if (requestCode == REQUEST_MICROPHONE) {
            finishMicrophone()
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    private fun writeContentDocument(uri: Uri, bytes: ByteArray): String? {
        return try {
            val stream = contentResolver.openOutputStream(uri, "wt") ?: return "placeGone"
            stream.use {
                it.write(bytes)
                it.flush()
            }
            null
        } catch (error: Exception) {
            deleteContentDocument(uri)
            mapWriteError(error)
        }
    }

    private fun deleteContentDocument(uri: Uri) {
        try {
            DocumentsContract.deleteDocument(contentResolver, uri)
        } catch (_: Exception) {
        }
    }

    private fun mapWriteError(error: Throwable): String {
        var current: Throwable? = error
        while (current != null) {
            if (current is ErrnoException) {
                return when (current.errno) {
                    OsConstants.ENOSPC, OsConstants.EDQUOT -> "noSpace"
                    OsConstants.EACCES, OsConstants.EPERM, OsConstants.EROFS -> "noPermission"
                    OsConstants.ENOENT, OsConstants.EIO, OsConstants.ENODEV,
                    OsConstants.ENXIO, OsConstants.ENOTDIR -> "placeGone"
                    OsConstants.EFBIG -> "tooLarge"
                    else -> "other"
                }
            }
            if (current is SecurityException) return "noPermission"
            if (current is FileNotFoundException) return "placeGone"
            current = current.cause
        }
        return "other"
    }

    private fun webFileTypes(accepted: List<String>): List<String> = accepted.map { entry ->
        val type = entry.trim().lowercase()
        when {
            type.startsWith(".") -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(type.drop(1)) ?: return emptyList()
            '/' in type -> type
            else -> return emptyList()
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_STORAGE_ACCESS) {
            finishStorageAccess()
            return
        }
        if (requestCode == REQUEST_WEB_FILES) {
            val pending = pendingWebFiles ?: return
            pendingWebFiles = null
            val selection = data.takeIf { resultCode == Activity.RESULT_OK }
            val files = selection?.clipData?.let { clip ->
                List(clip.itemCount) { clip.getItemAt(it).uri }
            } ?: listOfNotNull(selection?.data)
            pending.success(files.filter { it?.scheme == "content" }.map { it.toString() })
            return
        }
        if (requestCode == REQUEST_PICK_PDF) {
            val pending = pendingPdf ?: return
            pendingPdf = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                pending.success(null)
                return
            }
            exportExecutor.execute {
                val picked = runCatching { pickedPdf.open(uri) }
                runOnUiThread {
                    picked.fold(pending::success) { pending.error("cannot_read", it.message, null) }
                }
            }
            return
        }
        if (requestCode == REQUEST_CREATE_EXPORT) {
            val pending = pendingCreateDocument
            pendingCreateDocument = null
            if (resultCode == Activity.RESULT_OK) {
                pending?.success(data?.data?.toString())
            } else {
                pending?.success(null)
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun findFlutterView(root: View?): FlutterView? {
        if (root is FlutterView) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) {
                findFlutterView(root.getChildAt(i))?.let { return it }
            }
        }
        return null
    }

    private fun applyImageCursor(arguments: Any?): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val map = arguments as? Map<*, *> ?: return false
        val bytes = map["bytes"] as? ByteArray ?: return false
        val width = (map["width"] as? Number)?.toInt() ?: return false
        val height = (map["height"] as? Number)?.toInt() ?: return false
        val hotX = (map["hotX"] as? Number)?.toDouble() ?: return false
        val hotY = (map["hotY"] as? Number)?.toDouble() ?: return false
        val scale = (map["scale"] as? Number)?.toDouble() ?: return false
        if (width !in 1..256 || height !in 1..256) return false
        val pixelCount = width * height
        if (bytes.size != pixelCount * 4) return false
        if (!hotX.isFinite() || !hotY.isFinite() || !scale.isFinite() || scale !in 1.0..8.0) {
            return false
        }

        val flutterView = findFlutterView(window?.decorView)
        if (flutterView == null && !::surface.isInitialized) return false

        val pixels = IntArray(pixelCount)
        for (i in 0 until pixelCount) {
            val base = i * 4
            val r = bytes[base].toInt() and 0xFF
            val g = bytes[base + 1].toInt() and 0xFF
            val b = bytes[base + 2].toInt() and 0xFF
            val a = bytes[base + 3].toInt() and 0xFF
            pixels[i] = (a shl 24) or (r shl 16) or (g shl 8) or b
        }
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        bitmap.setPixels(pixels, 0, width, 0, 0, width, height)
        val hotXPx = (hotX * scale).toFloat().coerceIn(0f, (width - 1).toFloat())
        val hotYPx = (hotY * scale).toFloat().coerceIn(0f, (height - 1).toFloat())
        val icon = PointerIcon.create(bitmap, hotXPx, hotYPx)
        flutterView?.pointerIcon = icon
        if (::surface.isInitialized) surface.pointerIcon = icon
        return true
    }

    @Suppress("DEPRECATION")
    private fun installerBeforeAndroid11(): String? =
        packageManager.getInstallerPackageName(packageName)

    private fun canInstallUpdates(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        findFlutterView(window.decorView)?.requestFocus()
    }

    private fun createInkSurface() {
        surface = SurfaceView(this).apply {
            setZOrderOnTop(true)
            holder.setFormat(PixelFormat.TRANSLUCENT)
            isClickable = false
            isFocusable = false
        }
        addContentView(surface, ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        renderer = CanvasFrontBufferedRenderer(surface,
            object : CanvasFrontBufferedRenderer.Callback<Batch> {
                override fun onDrawFrontBufferedLayer(
                    canvas: Canvas, width: Int, height: Int, param: Batch,
                ) {
                    canvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
                    drawLine(canvas, param.points)
                    drawLine(canvas, param.predicted)
                    renderedSamples.addAll(param.samples)
                }

                override fun onDrawMultiBufferedLayer(
                    canvas: Canvas, width: Int, height: Int, params: Collection<Batch>,
                ) {
                    canvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
                }

                override fun onFrontBufferedLayerRenderComplete(
                    frontBufferedLayerSurfaceControl: SurfaceControlCompat,
                    transaction: SurfaceControlCompat.Transaction,
                ) {
                    val samples = renderedSamples.toList()
                    renderedSamples.clear()
                    if (samples.isEmpty()) return
                    transaction.addTransactionCommittedListener(Executor { it.run() },
                        object : SurfaceControlCompat.TransactionCommittedListener {
                            override fun onTransactionCommitted() {
                                val commitUs = System.nanoTime() / 1000
                                val committed = samples.map { it + ("commit_us" to commitUs) }
                                runOnUiThread { channel.invokeMethod("samples", committed) }
                            }
                        })
                }
            })
    }

    private fun drawLine(canvas: Canvas, line: List<Point>) {
        for (index in line.indices) {
            val point = line[index]
            paint.strokeWidth = resources.displayMetrics.density *
                3f * point.pressure.coerceIn(0f, 1f)
            if (index == 0) {
                canvas.drawPoint(point.x, point.y, paint)
            } else {
                val previous = line[index - 1]
                canvas.drawLine(previous.x, previous.y, point.x, point.y, paint)
            }
        }
    }

    private fun render(samples: List<Map<String, Any?>>, predicted: List<Point>) {
        renderer?.renderFrontBufferedLayer(Batch(points.toList(), predicted, samples))
    }

    private fun clearInk(force: Boolean) {
        if (!force && activePointer != null) return
        points.clear()
        activePointer = null
        gesture = false
        renderer?.clear()
        predictor = if (prediction && ::surface.isInitialized)
            MotionEventPredictor.newInstance(surface) else null
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        val arrivalUs = System.nanoTime() / 1000
        if ((0 until event.pointerCount).any { event.getToolType(it) == MotionEvent.TOOL_TYPE_STYLUS }) {
            if (!penMode && activePointer != null) clearInk(force = true)
            penMode = true
        }
        if (enabled && ::surface.isInitialized) readSamples(event, arrivalUs)
        return super.dispatchTouchEvent(event)
    }

    private fun readSamples(event: MotionEvent, arrivalUs: Long) {
        val action = event.actionMasked
        val index = event.actionIndex
        val location = IntArray(2)
        surface.getLocationOnScreen(location)
        val offsetX = event.rawX - event.x - location[0]
        val offsetY = event.rawY - event.y - location[1]
        val density = resources.displayMetrics.density
        if (action == MotionEvent.ACTION_DOWN ||
            (action == MotionEvent.ACTION_POINTER_DOWN &&
                event.getToolType(index) == MotionEvent.TOOL_TYPE_STYLUS)) {
            gesture = false
            points.clear()
            val top = canvasTop?.let { it * density }
                ?: ((surface.rootWindowInsets?.systemWindowInsetTop ?: 0) + 48 * density)
            val x = event.getX(index) + offsetX
            val y = event.getY(index) + offsetY
            val overPalette = paletteBounds?.let { (cx, cy, rx, ry) ->
                val dx = (kotlin.math.abs((x / density - cx) / rx) - 0.7).coerceAtLeast(0.0)
                val dy = (kotlin.math.abs((y / density - cy) / ry) - 0.7).coerceAtLeast(0.0)
                dx * dx + dy * dy <= 0.3 * 0.3
            } ?: false
            val inCanvas = y >= top && !overPalette &&
                compactControls.none { it.contains(x / density, y / density) } &&
                pdfPages.none { it.contains(x / density, y / density) } &&
                event.buttonState and MotionEvent.BUTTON_TERTIARY == 0
            activePointer = if (inCanvas &&
                (!penMode || event.getToolType(index) == MotionEvent.TOOL_TYPE_STYLUS))
                event.getPointerId(index) else null
            predictor = if (prediction) MotionEventPredictor.newInstance(surface) else null
        } else if (action == MotionEvent.ACTION_POINTER_DOWN &&
            activePointer?.let { event.findPointerIndex(it) }?.let {
                it >= 0 && event.getToolType(it) == MotionEvent.TOOL_TYPE_FINGER
            } == true) {
            gesture = true
            clearInk(force = true)
            gesture = true
        }
        if (prediction) predictor?.record(event)
        val inkSamples = mutableListOf<Map<String, Any?>>()
        val otherSamples = mutableListOf<Map<String, Any?>>()
        fun sample(pointerIndex: Int, history: Int?, phase: String) {
            val pointer = event.getPointerId(pointerIndex)
            val x = (if (history == null) event.getX(pointerIndex)
                else event.getHistoricalX(pointerIndex, history)) + offsetX
            val y = (if (history == null) event.getY(pointerIndex)
                else event.getHistoricalY(pointerIndex, history)) + offsetY
            val pressure = if (event.getToolType(pointerIndex) != MotionEvent.TOOL_TYPE_STYLUS) 1f
                else if (history == null) event.getPressure(pointerIndex)
                else event.getHistoricalPressure(pointerIndex, history)
            val time = if (history == null) event.eventTime else event.getHistoricalEventTime(history)
            val record = mapOf<String, Any?>(
                "pointer" to pointer, "phase" to phase,
                "x" to x / density, "y" to y / density, "pressure" to pressure,
                "time_us" to time * 1000, "arrival_us" to arrivalUs, "commit_us" to null)
            if (!gesture && pointer == activePointer) {
                if (phase != "cancel") points.add(Point(x, y, pressure))
                inkSamples.add(record)
            } else {
                otherSamples.add(record)
            }
        }
        if (action == MotionEvent.ACTION_MOVE) {
            for (history in 0 until event.historySize) {
                for (pointer in 0 until event.pointerCount) sample(pointer, history, "move")
            }
            for (pointer in 0 until event.pointerCount) sample(pointer, null, "move")
        } else if (action == MotionEvent.ACTION_CANCEL) {
            for (pointer in 0 until event.pointerCount) sample(pointer, null, "cancel")
        } else if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN) {
            sample(index, null, "down")
        } else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP) {
            sample(index, null, "up")
        }
        val predicted = mutableListOf<Point>()
        if (prediction && activePointer != null && action == MotionEvent.ACTION_MOVE) {
            val future = predictor?.predict()
            if (future != null) {
                val pointer = future.findPointerIndex(activePointer!!)
                if (pointer >= 0) {
                    val pressure = points.lastOrNull()?.pressure ?: 1f
                    points.lastOrNull()?.let { predicted.add(it) }
                    for (history in 0 until future.historySize) {
                        predicted.add(Point(future.getHistoricalX(pointer, history) + offsetX,
                            future.getHistoricalY(pointer, history) + offsetY, pressure))
                    }
                    predicted.add(Point(future.getX(pointer) + offsetX,
                        future.getY(pointer) + offsetY, pressure))
                }
                future.recycle()
            }
        }
        if (inkSamples.isNotEmpty()) render(inkSamples, predicted)
        if (otherSamples.isNotEmpty()) channel.invokeMethod("samples", otherSamples)
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL ||
            (action == MotionEvent.ACTION_POINTER_UP && event.getPointerId(index) == activePointer)) {
            activePointer = null
        }
    }

    override fun onPause() {
        clearInk(force = true)
        super.onPause()
    }

    override fun onDestroy() {
        recorderAudio?.dispose()
        recorderAudio = null
        pendingStorageAccess = null
        pendingPdf = null
        pendingMicrophone = null
        pendingCreateDocument?.success(null)
        pendingCreateDocument = null
        exportChannel?.setMethodCallHandler(null)
        exportChannel = null
        exportExecutor.execute { pickedPdf.dispose() }
        exportExecutor.shutdown()
        renderer?.release(cancelPending = true)
        renderer = null
        speech?.dispose()
        speech = null
        velloTextureChannel?.dispose()
        velloTextureChannel = null
        cursorChannel?.setMethodCallHandler(null)
        cursorChannel = null
        channel.setMethodCallHandler(null)
        super.onDestroy()
    }
}
