package dev.bimsina.localjam_audio

import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.util.Log
import java.io.Closeable
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

private const val TAG = "LocaljamVoice"

/** A voice failure with the `PlatformException.code` Dart receives. */
internal class VoiceError(val code: String, message: String) : Exception(message)

/**
 * Where recording and live capture read mono PCM16 from: the built-in mic
 * ([MicSource]) or, in debug builds, an injected WAV ([WavSource]). Both
 * deliver audio in real time, so everything downstream — the AAC encoder,
 * the level meter, capture timestamps — runs the same path either way.
 */
internal interface VoicePcmSource : Closeable {
    val sampleRate: Int

    /**
     * Blocks until [count] samples (fewer only at a hiccup) are available
     * and copies them into [dst]. Returns the count, or a negative value
     * when the source failed or was closed.
     */
    fun read(dst: ShortArray, count: Int): Int

    /**
     * Native-clock time (ns, `System.nanoTime`, the clock of `nowUs` and
     * `playAt`) at which sample [index] (counted from the first sample read)
     * entered the microphone — the best estimate after the latest [read].
     */
    fun captureTimeNs(index: Long): Long

    /** How [captureTimeNs] is derived: `timestamp`, `readTime` or `injected`. */
    val timeSource: String

    /** The AudioRecord session (silencing detection); null for an injected source. */
    val audioSessionId: Int?

    /** Debug measurements (µs): how the timestamp estimate differs from the read-time one. */
    fun stats(): Map<String, Any> = emptyMap()
}

/**
 * The built-in microphone through [AudioRecord] — source
 * [VoiceAudioPolicy.CAPTURE_SOURCE] (MIC), the audio mode left alone, the
 * record pinned to the built-in mic when the device lists one (so a
 * Bluetooth or LE Audio headset mic is never opened and the music's A2DP
 * route stays put).
 *
 * Capture times: AudioRecord.getTimestamp(TIMEBASE_MONOTONIC) gives "frame
 * F entered the ADC at T" on CLOCK_MONOTONIC, the plugin's native clock, so
 * sample k was captured at T + (k − F)/rate. Where the platform gives no
 * timestamp (or one more than 0.5 s from the read-time estimate), the
 * estimate is the read time: the last sample a blocking read returned is
 * taken as captured when the read returned, which is late by the input
 * pipeline latency (unknown to the app; typically 5–20 ms on phones) plus
 * the reader thread's wake-up jitter.
 */
internal class MicSource private constructor(
    private val record: AudioRecord,
    override val sampleRate: Int,
) : VoicePcmSource {
    companion object {
        /**
         * Opens the mic at the first of [rates] it accepts. Throws
         * [VoiceError] `mic_unavailable` when none works (the mic is held by
         * another app, or the device has none). The caller has already
         * checked RECORD_AUDIO.
         */
        fun open(am: AudioManager?, rates: IntArray): MicSource {
            var lastError: Throwable? = null
            for (rate in rates) {
                val minBuf = AudioRecord.getMinBufferSize(
                    rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT
                )
                if (minBuf <= 0) continue
                var record: AudioRecord? = null
                try {
                    record = AudioRecord.Builder()
                        .setAudioSource(VoiceAudioPolicy.CAPTURE_SOURCE)
                        .setAudioFormat(
                            AudioFormat.Builder()
                                .setSampleRate(rate)
                                .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                .build()
                        )
                        // ≥ 200 ms: the reader may be late a few periods.
                        .setBufferSizeInBytes(max(minBuf * 2, rate / 5 * 2))
                        .build()
                    if (record.state != AudioRecord.STATE_INITIALIZED) {
                        record.release()
                        continue
                    }
                    builtInMic(am)?.let { record.setPreferredDevice(it) }
                    record.startRecording()
                    if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                        record.release()
                        throw VoiceError("mic_unavailable", "the microphone did not start (in use?)")
                    }
                    return MicSource(record, rate)
                } catch (e: VoiceError) {
                    throw e
                } catch (e: SecurityException) {
                    record?.release()
                    throw VoiceError("permission_denied", "RECORD_AUDIO denied: ${e.message}")
                } catch (e: Throwable) {
                    record?.release()
                    lastError = e
                }
            }
            throw VoiceError(
                "mic_unavailable",
                "no microphone format worked (${rates.joinToString()} Hz)" +
                    (lastError?.let { ": $it" } ?: "")
            )
        }

        private fun builtInMic(am: AudioManager?): AudioDeviceInfo? = try {
            am?.getDevices(AudioManager.GET_DEVICES_INPUTS)
                ?.firstOrNull { VoiceAudioPolicy.isBuiltInMic(it.type) }
        } catch (_: Throwable) {
            null
        }

        /** A timestamp this far from the read-time estimate is not believed. */
        private const val MAX_TIMESTAMP_DISAGREEMENT_NS = 500_000_000L
    }

    private val ts = AudioTimestamp()
    private var tsFrame = 0L
    private var tsNs = 0L
    private var tsValid = false
    private var framesRead = 0L
    private var lastReadEndNs = 0L

    // Timestamp − read-time estimate of the last sample read, µs.
    private var deltaCount = 0L
    private var deltaSum = 0.0
    private var deltaMin = Long.MAX_VALUE
    private var deltaMax = Long.MIN_VALUE

    @Volatile private var closed = false

    override val audioSessionId: Int get() = record.audioSessionId

    override val timeSource: String get() = if (tsValid) "timestamp" else "readTime"

    override fun read(dst: ShortArray, count: Int): Int {
        if (closed) return -1
        val n = try {
            record.read(dst, 0, count)
        } catch (e: Throwable) {
            Log.w(TAG, "mic read failed", e)
            return -1
        }
        if (n <= 0) return if (n == 0) 0 else n
        val now = System.nanoTime()
        framesRead += n
        lastReadEndNs = now
        refreshTimestamp()
        return n
    }

    private fun refreshTimestamp() {
        val ok = try {
            record.getTimestamp(ts, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS
        } catch (_: Throwable) {
            false
        }
        if (!ok || ts.nanoTime <= 0) return
        val last = framesRead - 1
        val byTimestamp = ts.nanoTime + ((last - ts.framePosition) * 1e9 / sampleRate).toLong()
        val deltaNs = byTimestamp - readTimeNs(last)
        if (abs(deltaNs) > MAX_TIMESTAMP_DISAGREEMENT_NS) {
            if (tsValid) Log.w(TAG, "mic timestamp off by ${deltaNs / 1000} us; using read time")
            tsValid = false
            return
        }
        tsFrame = ts.framePosition
        tsNs = ts.nanoTime
        tsValid = true
        val us = deltaNs / 1000
        deltaCount++
        deltaSum += us
        deltaMin = min(deltaMin, us)
        deltaMax = max(deltaMax, us)
    }

    private fun readTimeNs(index: Long): Long =
        lastReadEndNs - ((framesRead - 1 - index) * 1e9 / sampleRate).toLong()

    override fun captureTimeNs(index: Long): Long =
        if (tsValid) {
            tsNs + ((index - tsFrame) * 1e9 / sampleRate).toLong()
        } else {
            readTimeNs(index)
        }

    override fun stats(): Map<String, Any> = buildMap {
        put("micRate", sampleRate.toLong())
        put("captureTimeSource", timeSource)
        if (deltaCount > 0) {
            put("timestampMinusReadTimeUsMean", (deltaSum / deltaCount))
            put("timestampMinusReadTimeUsMin", deltaMin)
            put("timestampMinusReadTimeUsMax", deltaMax)
            put("timestampSamples", deltaCount)
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        try {
            record.stop()
        } catch (_: Throwable) {
        }
        try {
            record.release()
        } catch (_: Throwable) {
        }
    }
}

/**
 * Debug builds only (`debugSetVoiceCaptureSource`): a 16-bit PCM WAV played
 * as if it were the microphone — resampled to [sampleRate], delivered in
 * real time (a read of n samples returns when the last of them "was
 * captured"), followed by silence once the file ends. Capture times are
 * exact by construction: sample k was captured at start + k/rate.
 */
internal class WavSource(wav: WavPcm, override val sampleRate: Int) : VoicePcmSource {
    private val pcm: ShortArray = if (wav.sampleRate == sampleRate) {
        wav.samples
    } else {
        Resampler(wav.sampleRate, sampleRate).let { r ->
            val head = r.process(wav.samples)
            val tail = r.flush()
            head + tail
        }
    }
    private val startNs = System.nanoTime()
    private var pos = 0L

    @Volatile private var closed = false

    override val timeSource: String get() = "injected"
    override val audioSessionId: Int? get() = null

    override fun read(dst: ShortArray, count: Int): Int {
        val dueNs = captureTimeNs(pos + count)
        while (true) {
            if (closed) return -1
            val wait = dueNs - System.nanoTime()
            if (wait <= 0) break
            try {
                Thread.sleep(min(wait / 1_000_000L, 20L), (min(wait, 20_000_000L) % 1_000_000L).toInt())
            } catch (_: InterruptedException) {
            }
        }
        for (i in 0 until count) {
            val at = pos + i
            dst[i] = if (at < pcm.size) pcm[at.toInt()] else 0
        }
        pos += count
        return count
    }

    override fun captureTimeNs(index: Long): Long = startNs + (index * 1e9 / sampleRate).toLong()

    override fun stats(): Map<String, Any> = mapOf(
        "captureTimeSource" to timeSource,
        "injectedSamples" to pcm.size.toLong(),
    )

    override fun close() {
        closed = true
    }
}
