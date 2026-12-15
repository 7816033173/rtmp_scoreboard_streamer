package com.rtmpscoreboard.rtmp_scoreboard_streamer

import android.graphics.SurfaceTexture
import android.media.MediaPlayer
import android.media.PlaybackParams
import android.util.Log
import android.view.Surface
import com.pedro.encoder.input.sources.video.VideoSource
import java.io.File

/**
 * Video source that plays recorded clips (file + start offset in ms) one after another into the
 * stream's surface. Calls [onDone] once, when the last clip ends or playback fails.
 */
class ReplaySource(
    private val clips: List<Pair<File, Long>>,
    private val speed: Float,
    private val onDone: () -> Unit,
) : VideoSource() {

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

    private fun done() {
        if (finished) return
        finished = true
        running = false
        onDone()
    }

    private fun playNext() {
        if (!running) return
        if (index >= clips.size) { done(); return }
        val (file, startMs) = clips[index++]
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

    override fun stop() {
        running = false
        player?.let { runCatching { it.stop() }; runCatching { it.release() } }
        player = null
        surface?.release()
        surface = null
    }

    override fun release() = stop()

    override fun isRunning(): Boolean = running
}
