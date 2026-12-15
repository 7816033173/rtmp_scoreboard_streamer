package com.rtmpscoreboard.rtmp_scoreboard_streamer

import android.content.Context
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.TextureView
import com.pedro.common.ConnectChecker
import com.pedro.encoder.input.gl.render.filters.`object`.ImageObjectFilterRender
import com.pedro.encoder.input.sources.audio.MicrophoneSource
import com.pedro.encoder.input.sources.video.Camera2Source
import com.pedro.encoder.input.video.CameraHelper
import com.pedro.encoder.utils.gl.AspectRatioMode
import com.pedro.library.base.recording.RecordController
import com.pedro.library.generic.GenericStream
import com.pedro.library.util.BitrateAdapter
import java.io.File
import java.util.concurrent.Executors
import io.flutter.plugin.common.EventChannel

/**
 * Camera -> GL overlay filter -> encoder -> RTMP. One scoreboard image is composited onto every
 * frame before encoding, so it is part of the video every viewer receives.
 *
 * Broadcast is landscape-only: filter coordinates then equal frame coordinates, no rotation math.
 */
class StreamManager(private val context: Context) : ConnectChecker {

    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private val pending = mutableListOf<Map<String, Any?>>()

    private val stream: GenericStream by lazy { GenericStream(context, this) }

    private var prepared = false
    private var previewView: TextureView? = null
    private var encW = 1280
    private var encH = 720

    /**
     * One named overlay. Holds bytes, not a Bitmap: RootEncoder recycles the bitmap it is given,
     * so each setImage needs a fresh decode. Insertion order is z-order (later = on top).
     */
    private class Layer(
        var png: ByteArray,
        var widthPct: Float,
        var anchor: String,
        var xPct: Float,
        var yPct: Float,
        var filter: ImageObjectFilterRender? = null,
    )

    private val layers = LinkedHashMap<String, Layer>()

    // Camera state kept so a new camera after an instant replay comes back the same.
    private var wantFront = false
    private var zoomLevel = 1f

    // Adaptive bitrate: on a weak network the video quality drops instead of the stream stalling.
    private var maxBitrate = 2_500_000
    @Volatile private var currentBitrate = 2_500_000
    private val bitrateAdapter = BitrateAdapter(BitrateAdapter.Listener { b ->
        currentBitrate = b
        main.post { runCatching { stream.setVideoBitrateOnFly(b) } }
    })

    // Instant replay: the outgoing video (with its overlays) is recorded into short rolling
    // files; a replay swaps the camera for a player of the last seconds, then the camera returns.
    private val replayDir by lazy { File(context.cacheDir, "replay").apply { mkdirs() } }
    private var replayBuffer = false
    private var replaying = false
    private var segIndex = 0
    private var segFile: File? = null
    private val finished = ArrayDeque<File>()
    private val rotate = Runnable { rotateSegment() }
    // Recording start/stop block until the file is written: they run here, never on the main thread.
    private val recIo = Executors.newSingleThreadExecutor { r -> Thread(r, "replay-record").apply { isDaemon = true } }
    private val recordListener = object : RecordController.Listener {
        override fun onStatusChange(status: RecordController.Status) {}
    }

    fun setSink(s: EventChannel.EventSink?) {
        sink = s
        if (s != null) {
            val drained = pending.toList()
            pending.clear()
            drained.forEach { e -> main.post { s.success(e) } }
        }
    }

    private fun emit(event: Map<String, Any?>) {
        val s = sink
        if (s == null) {
            if (pending.size < 32) pending.add(event)
            return
        }
        main.post { s.success(event) }
    }

    private fun emitError(code: String, message: String?) =
        emit(mapOf("type" to "error", "code" to code, "message" to (message ?: code)))

    /**
     * [fill] only changes the on-screen preview: true crops the camera image to fill the whole preview
     * view, false letterboxes it. The video that is sent is always the full frame.
     */
    fun prepare(width: Int, height: Int, fps: Int, bitrate: Int, front: Boolean, fill: Boolean = false) {
        encW = width
        encH = height
        maxBitrate = bitrate
        currentBitrate = bitrate
        bitrateAdapter.setMaxBitrate(bitrate)
        wantFront = front
        stream.getGlInterface().setAspectRatioMode(if (fill) AspectRatioMode.Fill else AspectRatioMode.Adjust)
        if (prepared) {
            // prepareVideo throws while previewing; only re-select the camera.
            selectCamera(front)
            return
        }
        val videoOk = stream.prepareVideo(width, height, bitrate, fps, 2, 0)
        val audioOk = stream.prepareAudio(44100, true, 128 * 1000)
        if (!videoOk || !audioOk) {
            throw IllegalStateException("PREPARE_FAILED: video=$videoOk audio=$audioOk")
        }
        val gl = stream.getGlInterface()
        gl.autoHandleOrientation = false
        gl.setStreamIsPortrait(false)
        gl.setPreviewIsPortrait(false)
        gl.setStreamRotation(0)
        gl.setPreviewRotation(0)
        stream.setOrientation(CAMERA_ORIENTATION)
        prepared = true
        selectCamera(front)
    }

    private fun selectCamera(front: Boolean) {
        val src = stream.videoSource as? Camera2Source ?: return
        val isFront = src.getCameraFacing() == CameraHelper.Facing.FRONT
        if (isFront != front) src.switchCamera()
    }

    fun switchCamera() {
        val src = stream.videoSource as? Camera2Source ?: return
        src.switchCamera()
        wantFront = src.getCameraFacing() == CameraHelper.Facing.FRONT
        zoomLevel = 1f
    }

    /** Pinch zoom: clamps [level] to the camera's range and returns the zoom applied. */
    fun setZoom(level: Float): Float {
        val src = stream.videoSource as? Camera2Source ?: return 1f
        val range = src.getZoomRange()
        val z = level.coerceIn(range.lower, range.upper)
        src.setZoom(z)
        zoomLevel = z
        return z
    }

    fun zoomRange(): Map<String, Double> {
        val src = stream.videoSource as? Camera2Source
            ?: return mapOf("min" to 1.0, "max" to 1.0, "current" to 1.0)
        val range = src.getZoomRange()
        return mapOf("min" to range.lower.toDouble(), "max" to range.upper.toDouble(),
            "current" to src.getZoom().toDouble())
    }

    fun setMuted(muted: Boolean) {
        val mic = stream.audioSource as? MicrophoneSource ?: return
        if (muted) mic.mute() else mic.unMute()
    }

    fun bindPreview(view: TextureView) {
        previewView = view
        if (prepared) attachPreview(view)
    }

    /**
     * The preview view changed size (for example the screen rotated after it was created).
     * RootEncoder keeps drawing into the size it was started with, which shows as a black preview,
     * so the new size has to be passed on.
     */
    fun previewResized(view: TextureView, width: Int, height: Int) {
        if (previewView !== view || width <= 0 || height <= 0) return
        stream.getGlInterface().setPreviewResolution(width, height)
    }

    private fun attachPreview(view: TextureView) {
        if (!prepared) return
        try {
            if (stream.isOnPreview) stream.stopPreview()
            stream.startPreview(view)
            rebuildLayers()
            emit(mapOf("type" to "previewBound"))
        } catch (t: Throwable) {
            Log.e(TAG, "bindPreview failed", t)
            emitError("PREVIEW_BIND_FAILED", t.message)
        }
    }

    /** Ignores stale views: a disposed old view must not stop the preview of a newer one. */
    fun unbindPreview(view: TextureView) {
        if (previewView !== view) return
        previewView = null
        try {
            if (stream.isOnPreview) stream.stopPreview()
        } catch (t: Throwable) {
            Log.w(TAG, "stopPreview failed", t)
        }
        emit(mapOf("type" to "previewUnbound"))
    }

    /**
     * Add or update the overlay [id]. width/x/y are percent (0-100) of the frame; height follows the
     * image's aspect ratio. [anchor] picks the reference point (topLeft, topCenter, topRight,
     * centerLeft, center, centerRight, bottomLeft, bottomCenter, bottomRight); x/y are then the
     * margin from that edge. With anchor "custom", x/y are the top-left corner.
     * Layers stack in the order they were first added.
     */
    fun setOverlay(id: String, png: ByteArray, widthPct: Float, anchor: String, xPct: Float, yPct: Float) {
        val layer = layers[id]
        if (layer != null) {
            layer.png = png
            layer.widthPct = widthPct
            layer.anchor = anchor
            layer.xPct = xPct
            layer.yPct = yPct
            val live = layer.filter
            if (live != null) {
                applyTransform(live, layer)
                return
            }
        } else {
            layers[id] = Layer(png, widthPct, anchor, xPct, yPct)
        }
        // During a replay only the replay badge is drawn; other layers wait for the camera.
        if (replaying) { if (id == REPLAY_LAYER) showOnlyLayer(REPLAY_LAYER); return }
        rebuildLayers()
    }

    fun removeOverlay(id: String) {
        val layer = layers.remove(id) ?: return
        layer.filter?.let { runCatching { stream.getGlInterface().removeFilter(it) } }
    }

    fun clearOverlays() {
        layers.values.forEach { l -> l.filter?.let { runCatching { stream.getGlInterface().removeFilter(it) } } }
        layers.clear()
    }

    private fun applyTransform(filter: ImageObjectFilterRender, layer: Layer) {
        val bmp = BitmapFactory.decodeByteArray(layer.png, 0, layer.png.size)
            ?: throw IllegalArgumentException("OVERLAY_DECODE_FAILED: bytes=${layer.png.size}")
        val aspect = bmp.width.toFloat() / bmp.height.toFloat()
        filter.setImage(bmp)
        // Scale is percent of the frame per axis; derive height from the image and frame aspects.
        val frameAspect = encW.toFloat() / encH.toFloat()
        val w = layer.widthPct
        val h = w * frameAspect / aspect
        val (px, py) = position(layer.anchor, w, h, layer.xPct, layer.yPct)
        filter.setScale(w, h)
        filter.setPosition(px, py)
    }

    /** Top-left corner (percent) for an overlay of size w x h placed at [anchor] with margins mx, my. */
    private fun position(anchor: String, w: Float, h: Float, mx: Float, my: Float): Pair<Float, Float> {
        val x = when {
            anchor.endsWith("Left") -> mx
            anchor.endsWith("Right") -> 100f - w - mx
            anchor == "custom" -> mx
            else -> (100f - w) / 2f // center, topCenter, bottomCenter
        }
        val y = when {
            anchor.startsWith("top") -> my
            anchor.startsWith("bottom") -> 100f - h - my
            anchor == "custom" -> my
            else -> (100f - h) / 2f // center, centerLeft, centerRight
        }
        return x to y
    }

    /**
     * RootEncoder's GL pipeline drops filters attached before a preview/stream transition, so every
     * layer is rebuilt from its cached PNG after startPreview and again before startStream.
     */
    private fun rebuildLayers() {
        layers.values.forEach { l -> l.filter?.let { runCatching { stream.getGlInterface().removeFilter(it) } } }
        layers.values.forEachIndexed { index, layer ->
            val filter = ImageObjectFilterRender()
            stream.getGlInterface().addFilter(index, filter)
            applyTransform(filter, layer)
            layer.filter = filter
        }
    }

    fun startStream(url: String) {
        if (!prepared) throw IllegalStateException("PREVIEW_NOT_READY: call initPreview first")
        if (!stream.isOnPreview) throw IllegalStateException("PREVIEW_NOT_BOUND: preview surface not attached")
        rebuildLayers()
        bitrateAdapter.reset()
        currentBitrate = maxBitrate
        runCatching { stream.setVideoBitrateOnFly(maxBitrate) }
        stream.startStream(url)
    }

    fun stopStream() {
        stopReplayBuffer()
        if (stream.isStreaming) stream.stopStream()
    }

    // ── Instant replay ──

    /** Starts keeping the last seconds of the outgoing video. Call once the stream is connected. */
    fun startReplayBuffer(): Boolean {
        if (!prepared || !stream.isStreaming) return false
        replayBuffer = true
        if (segFile == null && !replaying) startSegment()
        return true
    }

    fun stopReplayBuffer() {
        replayBuffer = false
        main.removeCallbacks(rotate)
        if (replaying) endReplay(notify = true)
        segFile = null
        finished.clear()
        recIo.execute {
            runCatching { if (stream.isRecording) stream.stopRecord() }
            replayDir.listFiles()?.forEach { it.delete() }
        }
    }

    private fun startSegment() {
        if (!replayBuffer || replaying || !stream.isStreaming) return
        // Three file names in turn: the one being written and the two newest finished ones.
        val f = File(replayDir, "seg${segIndex++ % 4}.mp4")
        finished.remove(f)
        segFile = f
        recIo.execute {
            try {
                f.delete()
                if (stream.isStreaming) stream.startRecord(f.absolutePath, listener = recordListener)
            } catch (t: Throwable) {
                Log.w(TAG, "replay record failed", t)
                main.post { if (segFile == f) segFile = null }
            }
        }
        main.removeCallbacks(rotate)
        main.postDelayed(rotate, SEGMENT_MS)
    }

    /** Closes the file being written; [after] runs on the main thread once it is saved. */
    private fun finishSegment(after: (() -> Unit)? = null) {
        main.removeCallbacks(rotate)
        val f = segFile
        segFile = null
        if (f != null) {
            finished.addLast(f)
            while (finished.size > 3) finished.removeFirst()
        }
        recIo.execute {
            runCatching { if (stream.isRecording) stream.stopRecord() }
            if (after != null) main.post(after)
        }
    }

    private fun rotateSegment() {
        finishSegment()
        startSegment()
    }

    /**
     * Plays the last [seconds] of the stream into the stream itself, at [speed] (1.0 = normal,
     * 0.5 = slow motion). Only the overlay named "replay" stays on top during the replay.
     * Returns false when nothing is recorded yet. Ends with a "replayEnded" event.
     */
    fun playReplay(seconds: Int, speed: Float, skipEndMs: Long = 0): Boolean {
        if (replaying || !replayBuffer || !stream.isStreaming) return false
        if (segFile == null && finished.isEmpty()) return false
        replaying = true
        // Starts once the current file is saved (plus a moment for the muxer to close it).
        finishSegment { main.postDelayed({ beginReplay(seconds, speed, skipEndMs) }, 200) }
        return true
    }

    private fun durationMs(f: File): Long {
        if (!f.exists() || f.length() < 1024) return 0
        val r = MediaMetadataRetriever()
        return try {
            r.setDataSource(f.absolutePath)
            r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0
        } catch (_: Throwable) { 0 } finally { runCatching { r.release() } }
    }

    /** [skipEndMs] leaves out the newest part (e.g. the graphic shown just before the replay). */
    private fun beginReplay(seconds: Int, speed: Float, skipEndMs: Long) {
        if (!replaying) return
        var remaining = seconds * 1000L
        var skip = skipEndMs.coerceAtLeast(0)
        val clips = ArrayDeque<ReplaySource.Clip>()
        for (f in finished.reversed()) {
            if (remaining <= 0) break
            val d = durationMs(f)
            if (d <= 0) continue
            var end = d
            if (skip > 0) {
                if (skip >= d) { skip -= d; continue }
                end = d - skip
                skip = 0
            }
            if (end <= remaining) { clips.addFirst(ReplaySource.Clip(f, 0, if (end < d) end else -1)); remaining -= end }
            else { clips.addFirst(ReplaySource.Clip(f, end - remaining, if (end < d) end else -1)); remaining = 0 }
        }
        if (clips.isEmpty()) {
            replaying = false
            emit(mapOf("type" to "replayEnded", "reason" to "empty"))
            startSegment()
            return
        }
        showOnlyLayer(REPLAY_LAYER)
        try {
            // ReplaySource reports 0° itself (changeVideoSource applies the source's orientation).
            stream.changeVideoSource(ReplaySource(clips.toList(), speed) { main.post { endReplay(notify = true) } })
            emit(mapOf("type" to "replayStarted", "ms" to (seconds * 1000L - remaining)))
        } catch (t: Throwable) {
            Log.w(TAG, "replay start failed", t)
            endReplay(notify = true)
        }
    }

    /** Ends a running replay early (the camera comes back). */
    fun stopReplay() { if (replaying) endReplay(notify = true) }

    private fun endReplay(notify: Boolean) {
        if (!replaying) return
        replaying = false
        try {
            val cam = Camera2Source(context)
            stream.changeVideoSource(cam)
            // changeVideoSource resets the orientation; set the camera's turn again after it.
            stream.setOrientation(CAMERA_ORIENTATION)
            val front = wantFront
            val zoom = zoomLevel
            main.postDelayed({
                val src = stream.videoSource as? Camera2Source ?: return@postDelayed
                if (front && src.getCameraFacing() != CameraHelper.Facing.FRONT) src.switchCamera()
                if (zoom > 1f) runCatching { val r = src.getZoomRange(); src.setZoom(zoom.coerceIn(r.lower, r.upper)) }
            }, 600)
        } catch (t: Throwable) {
            Log.e(TAG, "camera return failed", t)
            emitError("CAMERA_RETURN_FAILED", t.message)
        }
        rebuildLayers()
        if (notify) emit(mapOf("type" to "replayEnded"))
        startSegment()
    }

    /** Detaches every overlay filter except [id] (the layers are kept and come back with rebuildLayers). */
    private fun showOnlyLayer(id: String) {
        layers.values.forEach { l -> l.filter?.let { runCatching { stream.getGlInterface().removeFilter(it) } }; l.filter = null }
        val keep = layers[id] ?: return
        val filter = ImageObjectFilterRender()
        stream.getGlInterface().addFilter(0, filter)
        applyTransform(filter, keep)
        keep.filter = filter
    }

    fun release() {
        runCatching { stopReplayBuffer() }
        runCatching { if (stream.isStreaming) stream.stopStream() }
        runCatching { if (stream.isOnPreview) stream.stopPreview() }
        runCatching { stream.release() }
        layers.clear()
        previewView = null
        prepared = false
    }

    // ConnectChecker
    override fun onConnectionStarted(url: String) {}
    override fun onConnectionSuccess() = emit(mapOf("type" to "connected"))
    override fun onConnectionFailed(reason: String) =
        emit(mapOf("type" to "disconnected", "reason" to reason))
    override fun onNewBitrate(bitrate: Long) {
        val congested = runCatching { stream.getStreamClient().hasCongestion() }.getOrDefault(false)
        runCatching { bitrateAdapter.adaptBitrate(bitrate, congested) }
        emit(mapOf("type" to "stats", "bitrate" to bitrate, "target" to currentBitrate.toLong(),
            "max" to maxBitrate.toLong(), "congested" to congested))
    }
    override fun onDisconnect() =
        emit(mapOf("type" to "disconnected", "reason" to "Server closed connection"))
    override fun onAuthError() = emitError("AUTH_ERROR", "Authentication failed")
    override fun onAuthSuccess() {}

    companion object {
        private const val TAG = "RtmpScoreboardStreamer"
        private const val SEGMENT_MS = 15_000L
        /** The overlay id that stays visible during a replay (the REPLAY badge). */
        const val REPLAY_LAYER = "replay"
        const val CAMERA_ORIENTATION = 270
    }
}
