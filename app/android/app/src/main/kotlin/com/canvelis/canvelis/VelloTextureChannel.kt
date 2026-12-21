package com.canvelis.canvelis

import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Surface
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class VelloTextureChannel(flutterEngine: FlutterEngine) : MethodChannel.MethodCallHandler {
    private val renderer = flutterEngine.renderer
    private val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "canvelis/vello_texture")
    private val mainHandler = Handler(Looper.getMainLooper())
    private val presenter = Executors.newSingleThreadExecutor()
    private val targets = HashMap<Long, Target>()

    private data class SlotBinding(
        var generation: Long = 0,
        var acquired: Boolean = false,
    )

    private data class SlotSurface(
        val producer: TextureRegistry.SurfaceProducer,
        var width: Int = 0,
        var height: Int = 0,
        var available: Boolean = true,
    )

    private data class Stats(
        var presented: Long = 0,
        var acquired: Long = 0,
        var imported: Long = 0,
        var released: Long = 0,
        var discarded: Long = 0,
    )

    private class Target(
        val id: Long,
        val surfaces: List<SlotSurface>,
    ) {
        val lock = Any()
        val bindings = Array(surfaces.size) { SlotBinding() }
        var closed: Boolean = false
        var failure: String = ""
        val stats = Stats()
    }

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        if (args == null) {
            result.error("invalid", "arguments must be a map", null)
            return
        }
        when (call.method) {
            "open" -> openTarget(args, result)
            "present" -> present(args, result)
            "dropUnused" -> dropUnused(args, result)
            "close" -> {
                closeTarget(readLong(args, "target", 0L))
                result.success(null)
            }
            "stats" -> result.success(statsOf(readLong(args, "target", 0L)))
            else -> result.notImplemented()
        }
    }

    private fun openTarget(args: Map<*, *>, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.error("unsupported", "Android API 29+ is required for direct Vulkan SurfaceProducer textures", null)
            return
        }
        if (!ensureNativeLoaded()) {
            result.error("unsupported", "canvelis_core native JNI entry is unavailable", null)
            return
        }
        val id = readLong(args, "target", 0L)
        val entry = readLong(args, "entry", 0L)
        val slots = readLong(args, "slots", 0L).toInt()
        val deviceUuid = args["deviceUuid"] as? ByteArray
        val driverUuid = args["driverUuid"] as? ByteArray
        if (id <= 0L || entry == 0L || slots <= 0 || slots > MAX_SLOTS ||
            targets.containsKey(id) ||
            deviceUuid == null || deviceUuid.size != UUID_SIZE ||
            driverUuid == null || driverUuid.size != UUID_SIZE
        ) {
            result.error("invalid", "bad open arguments", null)
            return
        }
        val slotSurfaces = ArrayList<SlotSurface>(slots)
        try {
            for (i in 0 until slots) {
                slotSurfaces.add(SlotSurface(producer = renderer.createSurfaceProducer()))
            }
        } catch (error: Throwable) {
            for (s in slotSurfaces) {
                s.producer.release()
            }
            result.error("unsupported", "Flutter could not create SurfaceProducers: ${error.message}", null)
            return
        }
        val target = Target(id = id, surfaces = slotSurfaces)
        for (slot in 0 until slots) {
            val slotSurface = slotSurfaces[slot]
            slotSurface.producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    synchronized(target.lock) {
                        slotSurface.available = true
                    }
                }

                override fun onSurfaceCleanup() {
                    handleSurfaceLost(target, slot, "Android SurfaceProducer cleaned up")
                }

                override fun onSurfaceDestroyed() {
                    handleSurfaceLost(target, slot, "Android SurfaceProducer destroyed")
                }
            })
        }
        targets[id] = target
        result.success(slotSurfaces.map { it.producer.id() })
    }

    private fun handleSurfaceLost(target: Target, slot: Int, reason: String) {
        val shouldFail: Boolean
        synchronized(target.lock) {
            target.surfaces[slot].available = false
            shouldFail = !target.closed && target.failure.isEmpty()
            if (shouldFail) {
                target.failure = reason
            }
        }
        val detached = CountDownLatch(1)
        try {
            presenter.execute {
                try {
                    nativeDetachSlot(target.id, slot)
                } finally {
                    detached.countDown()
                }
            }
            detached.await(2, TimeUnit.SECONDS)
        } catch (_: Throwable) {
            nativeDetachSlot(target.id, slot)
        }
        if (shouldFail) {
            reportFailure(target.id, reason)
        }
    }

    private fun present(args: Map<*, *>, result: MethodChannel.Result) {
        val id = readLong(args, "target", 0L)
        val slot = readLong(args, "slot", -1L).toInt()
        val generation = readLong(args, "generation", 0L)
        val width = readLong(args, "width", 0L).toInt()
        val height = readLong(args, "height", 0L).toInt()
        val retire = readPairs(args, "retire")
        val drop = readPairs(args, "drop")
        val target = targets[id]
        if (target == null || generation <= 0L || retire == null || drop == null || width <= 0 || height <= 0) {
            result.error("invalid", "bad present arguments", null)
            return
        }
        val surface: Surface
        val toDrop = ArrayList<Triple<Int, Long, Boolean>>()
        val toRetire = ArrayList<Triple<Int, Long, Boolean>>()
        synchronized(target.lock) {
            if (target.closed || target.failure.isNotEmpty()) {
                result.error("failed", target.failure.ifEmpty { "the Vello target is closed" }, null)
                return
            }
            if (slot < 0 || slot >= target.bindings.size) {
                result.error("invalid", "no such slot", null)
                return
            }
            var i = 0
            while (i + 1 < drop.size) {
                val ds = drop[i].toInt()
                val dg = drop[i + 1]
                if (ds in target.bindings.indices) {
                    val b = target.bindings[ds]
                    if (b.generation == dg) {
                        toDrop.add(Triple(ds, dg, b.acquired))
                        target.bindings[ds] = SlotBinding()
                    }
                }
                i += 2
            }
            if (target.bindings[slot].generation != 0L) {
                result.error("invalid", "slot is not free", null)
                return
            }
            val slotSurface = target.surfaces[slot]
            if (!slotSurface.available) {
                result.error("failed", "Android SurfaceProducer surface is unavailable", null)
                return
            }
            if (slotSurface.width != width || slotSurface.height != height) {
                slotSurface.producer.setSize(width, height)
                slotSurface.width = width
                slotSurface.height = height
            }
            surface = try {
                slotSurface.producer.surface
            } catch (error: Throwable) {
                val why = "Android SurfaceProducer returned no surface: ${error.message}"
                target.failure = why
                reportFailure(target.id, why)
                result.error("failed", why, null)
                return
            }
            target.bindings[slot] = SlotBinding(generation = generation, acquired = false)
            i = 0
            while (i + 1 < retire.size) {
                val rs = retire[i].toInt()
                val rg = retire[i + 1]
                if (rs in target.bindings.indices) {
                    val b = target.bindings[rs]
                    if (b.generation == rg) {
                        toRetire.add(Triple(rs, rg, b.acquired))
                        target.bindings[rs] = SlotBinding()
                    }
                }
                i += 2
            }
            target.stats.presented += 1
        }

        presenter.execute {
            var droppedReleased = 0L
            var droppedDiscarded = 0L
            for ((ds, dg, wasAcquired) in toDrop) {
                if (wasAcquired) {
                    if (nativeRelease(id, ds, dg) == 0) droppedReleased += 1
                } else {
                    if (nativeDiscard(id, ds, dg) == 0) droppedDiscarded += 1
                }
            }

            val code = nativePresentSurface(id, slot, generation, surface)
            var retiredReleased = 0L
            var retiredDiscarded = 0L
            if (code >= 0) {
                for ((rs, rg, wasAcquired) in toRetire) {
                    if (wasAcquired) {
                        if (nativeRelease(id, rs, rg) == 0) retiredReleased += 1
                    } else {
                        if (nativeDiscard(id, rs, rg) == 0) retiredDiscarded += 1
                    }
                }
            }

            var failureReason: String? = null
            synchronized(target.lock) {
                target.stats.released += droppedReleased + retiredReleased
                target.stats.discarded += droppedDiscarded + retiredDiscarded
                if (code >= 0) {
                    if (target.bindings[slot].generation == generation) {
                        target.bindings[slot].acquired = true
                    }
                    target.stats.acquired += 1
                    if (code > 0) {
                        target.stats.imported += 1
                    }
                } else {
                    if (target.bindings[slot].generation == generation) {
                        target.bindings[slot] = SlotBinding()
                    }
                    val status = -code
                    val why = when (status) {
                        STATUS_LOST, STATUS_GONE -> "the Vulkan renderer is gone"
                        STATUS_STALE -> "the frame is stale"
                        else -> "Vulkan surface presentation failed ($status)"
                    }
                    if ((status == STATUS_LOST || status == STATUS_GONE) && target.failure.isEmpty()) {
                        target.failure = why
                    }
                    failureReason = why
                }
            }
            mainHandler.post {
                val why = failureReason
                if (why != null) {
                    if (code == -STATUS_LOST || code == -STATUS_GONE) {
                        reportFailure(id, why)
                    }
                    result.error("failed", why, null)
                } else {
                    synchronized(target.lock) {
                        if (!target.closed) {
                            target.surfaces[slot].producer.scheduleFrame()
                        }
                    }
                    result.success(null)
                }
            }
        }
    }

    private fun dropUnused(args: Map<*, *>, result: MethodChannel.Result) {
        val id = readLong(args, "target", 0L)
        val slot = readLong(args, "slot", -1L).toInt()
        val generation = readLong(args, "generation", 0L)
        val target = targets[id]
        if (target == null || slot < 0 || slot >= target.bindings.size || generation <= 0L) {
            result.error("invalid", "bad drop arguments", null)
            return
        }
        val wasAcquired: Boolean
        synchronized(target.lock) {
            val binding = target.bindings[slot]
            if (binding.generation != generation) {
                result.error("failed", "the image could not be dropped unused", null)
                return
            }
            wasAcquired = binding.acquired
            target.bindings[slot] = SlotBinding()
        }
        presenter.execute {
            val code = if (wasAcquired) {
                nativeRelease(id, slot, generation)
            } else {
                nativeDiscard(id, slot, generation)
            }
            synchronized(target.lock) {
                if (code == 0) {
                    if (wasAcquired) target.stats.released += 1 else target.stats.discarded += 1
                }
            }
            mainHandler.post {
                if (code == 0) {
                    result.success(null)
                } else {
                    result.error("failed", "the image could not be dropped unused", null)
                }
            }
        }
    }

    private fun closeTarget(id: Long) {
        val target = targets.remove(id) ?: return
        val remaining = ArrayList<Triple<Int, Long, Boolean>>()
        synchronized(target.lock) {
            target.closed = true
            for (slot in target.bindings.indices) {
                target.surfaces[slot].available = false
                val b = target.bindings[slot]
                if (b.generation != 0L) {
                    remaining.add(Triple(slot, b.generation, b.acquired))
                    target.bindings[slot] = SlotBinding()
                }
            }
        }
        presenter.execute {
            for ((slot, gen, wasAcquired) in remaining) {
                if (wasAcquired) {
                    nativeRelease(id, slot, gen)
                } else {
                    nativeDiscard(id, slot, gen)
                }
            }
            nativeDetachSurface(id)
            mainHandler.post {
                for (s in target.surfaces) {
                    s.producer.setCallback(null)
                    s.producer.release()
                }
            }
        }
    }

    private fun statsOf(id: Long): Map<String, Any?> {
        val map = HashMap<String, Any?>()
        map["retiredImports"] = 0L
        map["collectedImports"] = 0L
        map["pendingImports"] = 0L
        map["activeTargets"] = targets.size.toLong()
        val target = targets[id] ?: return map
        synchronized(target.lock) {
            map["presented"] = target.stats.presented
            map["acquired"] = target.stats.acquired
            map["imported"] = target.stats.imported
            map["released"] = target.stats.released
            map["discarded"] = target.stats.discarded
            map["failure"] = target.failure
        }
        return map
    }

    private fun reportFailure(id: Long, reason: String) {
        mainHandler.post {
            channel.invokeMethod("failed", mapOf("target" to id, "reason" to reason))
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        val ids = targets.keys.toList()
        for (id in ids) {
            closeTarget(id)
        }
        presenter.shutdown()
    }

    private external fun nativePresentSurface(target: Long, slot: Int, generation: Long, surface: Surface): Int
    private external fun nativeDetachSlot(target: Long, slot: Int)
    private external fun nativeDetachSurface(target: Long)
    private external fun nativeRelease(target: Long, slot: Int, generation: Long): Int
    private external fun nativeDiscard(target: Long, slot: Int, generation: Long): Int

    companion object {
        private const val MAX_SLOTS = 8
        private const val UUID_SIZE = 16
        private const val STATUS_LOST = 2
        private const val STATUS_GONE = 3
        private const val STATUS_STALE = 4

        @Volatile
        private var nativeLoaded = false

        private fun ensureNativeLoaded(): Boolean {
            if (nativeLoaded) return true
            return try {
                System.loadLibrary("canvelis_core")
                nativeLoaded = true
                true
            } catch (_: UnsatisfiedLinkError) {
                false
            }
        }

        private fun readLong(args: Map<*, *>, key: String, fallback: Long): Long {
            val value = args[key] ?: return fallback
            return (value as? Number)?.toLong() ?: fallback
        }

        private fun readPairs(args: Map<*, *>, key: String): LongArray? {
            val value = args[key] ?: return null
            val list = when (value) {
                is LongArray -> value
                is IntArray -> LongArray(value.size) { value[it].toLong() }
                else -> return null
            }
            return if (list.size % 2 == 0) list else null
        }
    }
}
