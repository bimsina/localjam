package dev.bimsina.localjam_audio

import android.media.AudioAttributes
import android.media.MediaDataSource
import android.media.MediaPlayer
import android.util.Log

private const val TAG = "LocaljamVoice"

/**
 * Voice-message playback over the music: a second, unscheduled player — a
 * [MediaPlayer] with the media usage ([VoiceAudioPolicy.PLAYBACK_USAGE], so
 * it follows the music's route) and NO audio-focus request (MediaPlayer
 * never asks by itself; asking would put the music's focus at risk, see
 * [VoiceAudioPolicy]). One clip at a time: a new one replaces the current.
 *
 * Every clip that started ends exactly once with `voiceClipEnded {clipId,
 * reason}`: `completed`, `stopped` ([stop]), `replaced` (another clip),
 * `interrupted` (a call took the audio), `output_lost` (the output device
 * went away) or `error`.
 *
 * Must be used from one thread with a Looper (the voice handler thread):
 * MediaPlayer delivers its callbacks on the creating thread's Looper.
 */
internal class VoiceClipPlayer(private val emit: (Map<String, Any>) -> Unit) {
    private var player: MediaPlayer? = null
    private var clipId: String? = null

    /** Starts [clipId] from [path] or [bytes]; throws [VoiceError] `clip_failed`. */
    fun play(clipId: String, path: String?, bytes: ByteArray?) {
        stop(REASON_REPLACED)
        val mp = MediaPlayer()
        try {
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(VoiceAudioPolicy.PLAYBACK_USAGE)
                    .setContentType(VoiceAudioPolicy.PLAYBACK_CONTENT_TYPE)
                    .build()
            )
            if (path != null) mp.setDataSource(path) else mp.setDataSource(BytesSource(bytes!!))
            mp.setOnCompletionListener { if (player === mp) end(REASON_COMPLETED) }
            mp.setOnErrorListener { _, what, extra ->
                Log.w(TAG, "voice clip error $what/$extra")
                if (player === mp) end(REASON_ERROR)
                true
            }
            mp.prepare() // a voice note is small and local: synchronous on this thread
            mp.start()
        } catch (e: Throwable) {
            try {
                mp.release()
            } catch (_: Throwable) {
            }
            throw VoiceError("clip_failed", "cannot play voice clip $clipId: $e")
        }
        player = mp
        this.clipId = clipId
        emit(AudioEvents.voiceClipStarted(clipId))
    }

    /** Stops the current clip (if any), reporting [reason]. */
    fun stop(reason: String = REASON_STOPPED) {
        if (player == null) return
        end(reason)
    }

    val isPlaying: Boolean get() = player != null

    private fun end(reason: String) {
        val mp = player ?: return
        val id = clipId ?: ""
        player = null
        clipId = null
        try {
            mp.stop()
        } catch (_: Throwable) {
        }
        try {
            mp.release()
        } catch (_: Throwable) {
        }
        emit(AudioEvents.voiceClipEnded(id, reason))
    }

    /** In-memory M4A bytes as a MediaPlayer source. */
    private class BytesSource(private val data: ByteArray) : MediaDataSource() {
        override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
            if (position >= data.size) return -1
            val n = minOf(size.toLong(), data.size - position).toInt()
            System.arraycopy(data, position.toInt(), buffer, offset, n)
            return n
        }

        override fun getSize(): Long = data.size.toLong()

        override fun close() {}
    }

    companion object {
        const val REASON_COMPLETED = "completed"
        const val REASON_STOPPED = "stopped"
        const val REASON_REPLACED = "replaced"
        const val REASON_INTERRUPTED = "interrupted"
        const val REASON_ERROR = "error"
        const val REASON_OUTPUT_LOST = "output_lost"
    }
}
