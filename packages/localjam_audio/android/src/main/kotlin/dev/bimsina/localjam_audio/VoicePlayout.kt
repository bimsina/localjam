package dev.bimsina.localjam_audio

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTimestamp
import android.media.AudioTrack
import android.util.Log
import kotlin.math.abs
import kotlin.math.max

private const val TAG = "LocaljamVoice"

/**
 * Live playout for Talk: one 16 kHz mono [AudioTrack] (USAGE_MEDIA, no audio
 * focus, never low-latency) beside the music's, fed by a writer thread that
 * mixes every active stream ([VoicePlayoutMixer]) and places frames on the
 * native clock with the SAME model as the music: a mature
 * AudioTimestamp ("frame F was presented at T", pipeline latency included)
 * maps a frame's `playAtNativeUs` to the output frame presented at that
 * instant — so a voice frame is heard at its `playAtNativeUs`, as a music
 * anchor is heard at its `nativeTimeUs` (Android `outputLatencyUs` is 0).
 *
 * The track's buffer is small (the platform minimum, at least [MIN_BUFFER_NS])
 * and the writer blocks on it, so it runs one buffer ahead of the output: a
 * frame is on time if it is scheduled at least that plus the output pipeline
 * latency ahead of its `playAtNativeUs`; anything later is dropped whole by
 * the mixer. (A streaming track does not start until its buffer is full, so
 * pacing the writer below the buffer size would never start it.) Before the first mature timestamp (track warm-up,
 * ~100–300 ms) frames wait by time; ones whose time passes meanwhile are
 * late — so [warmUp] (an empty `scheduleVoiceFrames`) starts the track ahead
 * of a burst. The track starts on the first scheduled frame (or warm-up) and
 * is released after [IDLE_STOP_NS] with nothing to play.
 */
internal class VoicePlayout {
    @Suppress("PLATFORM_CLASS_MAPPED_TO_KOTLIN")
    private val lock = Object()
    private val mixer = VoicePlayoutMixer(SAMPLE_RATE)

    /** The live writer; a writer that is no longer it exits (see [writerLoop]). */
    @Volatile private var thread: Thread? = null

    @Volatile private var running = false

    // Scheduling-error measurement (debug): placements waiting to be presented.
    private val pendingPlacements = ArrayDeque<VoicePlayoutMixer.Placement>()
    private var errCount = 0L
    private var errSumUs = 0.0
    private var errAbsSumUs = 0.0
    private var errMaxAbsUs = 0L
    private var mappingSource = "none"
    private var bufferFrames = 0
    private var warmupMs = -1L

    init {
        mixer.onPlaced = { p ->
            if (pendingPlacements.size < 4096) pendingPlacements.addLast(p)
        }
    }

    /**
     * Queues frames ([timesNs] native, PCM16 mono 16 kHz) for [streamId];
     * with none, only starts the track ([warmUp]).
     */
    fun schedule(streamId: Int, timesNs: LongArray, pcms: List<ShortArray>) {
        synchronized(lock) {
            for (i in timesNs.indices) mixer.schedule(streamId, timesNs[i], pcms[i])
            if (!running) restartLocked()
        }
    }

    /**
     * Starts the track now (it then idles [IDLE_STOP_NS]), so frames of a
     * coming burst find a mature clock mapping: a cold track takes
     * `playoutWarmupMs` to map (emulator ~250 ms), and frames due before
     * that are late.
     */
    fun warmUp() = schedule(0, LongArray(0), emptyList())

    /** Zeroes the debug counters (dispose). */
    fun resetStats() {
        synchronized(lock) {
            mixer.resetCounters()
            pendingPlacements.clear()
            errCount = 0
            errSumUs = 0.0
            errAbsSumUs = 0.0
            errMaxAbsUs = 0
            warmupMs = -1
        }
    }

    fun stopStream(streamId: Int) {
        synchronized(lock) { mixer.stopStream(streamId) }
    }

    /**
     * [stopAll] without waiting: callable from the platform thread. The
     * writer leaves at its next block and pauses, flushes and releases its
     * track itself (it is no longer [thread]).
     */
    fun stopAllNow() {
        synchronized(lock) {
            mixer.stopAll()
            running = false
            thread = null
        }
    }

    /** Drops everything waiting and releases the track. */
    fun stopAll() {
        val t: Thread?
        synchronized(lock) {
            mixer.stopAll()
            running = false
            t = thread
            thread = null
        }
        t?.join(1_000)
    }

    fun stats(): Map<String, Any> = synchronized(lock) {
        buildMap {
            put("playoutPlaced", mixer.placed)
            put("playoutLateDropped", mixer.lateDropped)
            put("playoutOverflowDropped", mixer.overflowDropped)
            put("playoutMapping", mappingSource)
            put("playoutRunning", running)
            if (bufferFrames > 0) put("playoutBufferMs", bufferFrames * 1000L / SAMPLE_RATE)
            if (warmupMs >= 0) put("playoutWarmupMs", warmupMs)
            if (errCount > 0) {
                put("playoutErrorUsMean", errSumUs / errCount)
                put("playoutErrorUsMeanAbs", errAbsSumUs / errCount)
                put("playoutErrorUsMaxAbs", errMaxAbsUs)
                put("playoutErrorSamples", errCount)
            }
        }
    }

    private fun createTrack(): AudioTrack {
        val minBuf = AudioTrack.getMinBufferSize(
            SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT
        )
        require(minBuf > 0) { "getMinBufferSize failed: $minBuf" }
        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(VoiceAudioPolicy.PLAYBACK_USAGE)
                    .setContentType(VoiceAudioPolicy.PLAYBACK_CONTENT_TYPE)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(SAMPLE_RATE)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(max(minBuf, (MIN_BUFFER_NS * SAMPLE_RATE / 1_000_000_000L).toInt() * 2))
            .build()
        if (track.state != AudioTrack.STATE_INITIALIZED) {
            track.release()
            throw IllegalStateException("voice AudioTrack failed to initialize")
        }
        return track
    }

    private fun writerLoop() {
        val createdNs = System.nanoTime()
        val track = createTrack()
        synchronized(lock) { bufferFrames = track.bufferSizeInFrames }
        try {
            track.play()
            val block = ShortArray(BLOCK)
            val ts = AudioTimestamp()
            var written = 0L
            var refFrame = 0.0
            var refNs = 0L
            var mapped = false
            val warmupDeadline = System.nanoTime() + 1_000_000_000L
            var idleSince = 0L
            // `running` alone is not enough: a writer that outlived
            // stopAll's join (a write blocked > 1 s) must not be revived by
            // the next writer setting it again — two writers would split
            // the frames between two tracks.
            val me = Thread.currentThread()
            while (running && thread === me) {
                // Mapping: a mature timestamp (framePosition > 0) — the frame
                // PRESENTED at an instant. Same rule as the music writer.
                if (track.getTimestamp(ts) && ts.framePosition > 0) {
                    if (!mapped || ts.nanoTime > refNs) {
                        val first = !mapped
                        refFrame = ts.framePosition.toDouble()
                        refNs = ts.nanoTime
                        mapped = true
                        synchronized(lock) {
                            if (first) warmupMs = (System.nanoTime() - createdNs) / 1_000_000L
                            mappingSource = "timestamp"
                            measure(ts.framePosition, ts.nanoTime)
                        }
                    }
                } else if (!mapped && System.nanoTime() >= warmupDeadline) {
                    // No timestamps on this output: the head position as
                    // "presented now" (pipeline latency unaccounted, as the music's fallback).
                    refFrame = (track.playbackHeadPosition.toLong() and 0xffffffffL).toDouble()
                    refNs = System.nanoTime()
                    mapped = true
                    synchronized(lock) { mappingSource = "playbackHead" }
                    Log.w(TAG, "voice track: no timestamps; using the playback head")
                }
                val any: Boolean
                val idle: Boolean
                synchronized(lock) {
                    any = if (mapped) {
                        val f0 = refFrame
                        val t0 = refNs
                        mixer.mix(written, BLOCK, block) { ns -> f0 + (ns - t0) * SAMPLE_RATE / 1e9 }
                    } else {
                        block.fill(0)
                        false
                    }
                    idle = mixer.isIdle
                }
                val n = track.write(block, 0, BLOCK, AudioTrack.WRITE_BLOCKING)
                if (n < 0) {
                    Log.w(TAG, "voice track write failed: $n")
                    break
                }
                written += n
                val now = System.nanoTime()
                if (idle && !any) {
                    if (idleSince == 0L) idleSince = now
                    if (now - idleSince > IDLE_STOP_NS) break
                } else {
                    idleSince = 0L
                }
            }
        } finally {
            try {
                track.pause()
                track.flush()
            } catch (_: Throwable) {
            }
            try {
                track.release()
            } catch (_: Throwable) {
            }
            synchronized(lock) {
                if (thread === Thread.currentThread()) {
                    running = false
                    thread = null
                    // Frames scheduled after the decision to stop restart a writer.
                    if (!mixer.isIdle) restartLocked()
                }
            }
        }
    }

    private fun restartLocked() {
        running = true
        // Assigned before it starts: the writer checks it is [thread].
        val writer = Thread({ runGuarded({ writerLoop() }) { t -> crashed(t) } }, "localjam_audio-voice-playout")
        thread = writer
        writer.start()
    }

    /** Must hold [lock]. Scores placements whose frame has been presented. */
    private fun measure(tsFrame: Long, tsNs: Long) {
        while (pendingPlacements.isNotEmpty() && pendingPlacements.first().outputFrame <= tsFrame) {
            val p = pendingPlacements.removeFirst()
            val presentedNs = tsNs + ((p.outputFrame - tsFrame) * 1e9 / SAMPLE_RATE).toLong()
            val errUs = (presentedNs - p.atNs) / 1000
            errCount++
            errSumUs += errUs
            errAbsSumUs += abs(errUs)
            errMaxAbsUs = max(errMaxAbsUs, abs(errUs))
        }
    }

    private fun crashed(t: Throwable) {
        Log.e(TAG, "voice playout failed", t)
        synchronized(lock) {
            if (thread === Thread.currentThread()) {
                running = false
                thread = null
                mixer.stopAll()
            }
        }
    }

    private companion object {
        const val SAMPLE_RATE = VoicePcm.CAPTURE_RATE
        const val BLOCK = SAMPLE_RATE / 100 // 10 ms
        const val MIN_BUFFER_NS = 40_000_000L
        const val IDLE_STOP_NS = 3_000_000_000L
    }
}
