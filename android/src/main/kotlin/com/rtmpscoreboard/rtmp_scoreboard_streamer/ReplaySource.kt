package com.rtmpscoreboard.rtmp_scoreboard_streamer

import android.graphics.SurfaceTexture
import android.media.MediaPlayer
import android.media.PlaybackParams
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import com.pedro.encoder.input.sources.OrientationConfig
import com.pedro.encoder.input.sources.video.VideoSource
import java.io.File

/**
 * Video source that plays recorded clips one after another into the stream's surface.
 * Calls [onDone] once, when the last clip ends or playback fails.
 */
class ReplaySource(
    private val clips: List<Clip>,
    private val speed: Float,
    private val onDone: () -> Unit,
) : VideoSource() {

    /** A recorded file played from [startMs] to [endMs] (-1 = to the end). */
    data class Clip(val file: File, val startMs: Long, val endMs: Long)

    private val handler = Handler(Looper.getMainLooper())
    private var endWatch: Runnable? = null

    private var player: MediaPlayer? = null
    private var surface: Surface? = null
    private var index = 0
    private var running = false
    private var finished = false

    override fun create(width: Int, height: Int, fps: Int, rotation: Int): Boolean = true

    override fun start(surfaceTexture: SurfaceTexture) {
        this.surfaceTexture = surfaceTexture
        surfaceTexture.setDefaultBufferSize(width, height)
        surface = Surface(surfaceTexture)
        running = true
        index = 0
        playNext()
    }

    // Stays "running" until the stream stops this source: the stream only starts the next
    // source (the camera) when the current one still reports running.
    private fun done() {
        if (finished) return
        finished = true
        onDone()
    }

    private fun playNext() {
        if (!running || finished) return
        if (index >= clips.size) { done(); return }
        val clip = clips[index++]
        val file = clip.file
        val startMs = clip.startMs
        stopEndWatch()
        val p = player ?: MediaPlayer().also { player = it }
        try {
            p.reset()
            p.setSurface(surface)
            p.setDataSource(file.absolutePath)
            p.setVolume(0f, 0f)
            p.setOnPreparedListener { mp ->
                if (!running) return@setOnPreparedListener
                if (startMs > 0) mp.seekTo(startMs, MediaPlayer.SEEK_CLOSEST)
                if (speed != 1f) mp.playbackParams = PlaybackParams().setSpeed(speed) else mp.start()
                if (clip.endMs > 0) watchEnd(mp, clip.endMs)
            }
            p.setOnCompletionListener { playNext() }
            p.setOnErrorListener { _, what, extra ->
                Log.w("RtmpScoreboardStreamer", "replay clip error $what/$extra")
                playNext()
                true
            }
            p.prepareAsync()
        } catch (t: Throwable) {
            Log.w("RtmpScoreboardStreamer", "replay clip failed", t)
            playNext()
        }
    }

    // Moves on when the clip reaches its end point (MediaPlayer has no stop position of its own).
    private fun watchEnd(mp: MediaPlayer, endMs: Long) {
        val r = object : Runnable {
            override fun run() {
                if (!running || finished || player !== mp) return
                val pos = runCatching { mp.currentPosition.toLong() }.getOrDefault(0L)
                if (pos >= endMs) { runCatching { mp.pause() }; playNext() } else handler.postDelayed(this, 40)
            }
        }
        endWatch = r
        handler.postDelayed(r, 40)
    }

    private fun stopEndWatch() {
        endWatch?.let { handler.removeCallbacks(it) }
        endWatch = null
    }

    override fun stop() {
        stopEndWatch()
        running = false
        player?.let { runCatching { it.stop() }; runCatching { it.release() } }
        player = null
        surface?.release()
        surface = null
    }

    override fun release() = stop()

    override fun isRunning(): Boolean = running

    // The recorded clip is already upright: no camera sensor turn.
    override fun getOrientationConfig() = OrientationConfig(cameraOrientation = 0)
}
