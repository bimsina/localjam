package dev.bimsina.localjam_audio

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.util.Log
import java.io.File
import java.nio.ByteOrder
import kotlin.math.min
import kotlin.math.sqrt

private const val TAG = "LocaljamVoice"

/** A finished voice message: what `stopVoiceRecording` answers. */
internal class VoiceRecordingResult(val path: String, val durationUs: Long, val sizeBytes: Long) {
    fun toMap(): Map<String, Any> =
        mapOf("path" to path, "durationUs" to durationUs, "sizeBytes" to sizeBytes)
}

/**
 * One voice-message recording: [VoicePcmSource] (mic or injected WAV) →
 * [Resampler] → AAC-LC encoder (mono, [VoicePcm.RECORD_RATE] 24 kHz, falling
 * back to 44.1 kHz where the encoder refuses 24 kHz, 32 kb/s) → MP4 muxer
 * (M4A). One path for the mic and the debug source, so a test of the
 * injected WAV exercises the real encoder and container.
 *
 * Runs on its own thread from [start] until [stop]/[cancel], the source
 * failing ([onInterrupted]) or [maxDurationUs] of audio ([onLimit]); the
 * source (the mic) is released the moment recording ends. Levels go to
 * [onLevel] every [VoicePcm.LEVEL_INTERVAL_US] of audio (~10/s).
 *
 * [start] configures the encoder and creates the file synchronously, so a
 * broken path or encoder fails the `startVoiceRecording` call itself.
 */
internal class VoiceRecorder(
    private val path: String,
    /** Opens the PCM source, preferring the encoder's rate (no resampling then). */
    private val openSource: (preferredRate: Int) -> VoicePcmSource,
    private val maxDurationUs: Long,
    private val onLevel: (Double) -> Unit,
    private val onLimit: () -> Unit,
    private val onInterrupted: (String) -> Unit,
) {
    private lateinit var codec: MediaCodec
    private lateinit var muxer: MediaMuxer
    private lateinit var source: VoicePcmSource
    private var encRate = VoicePcm.RECORD_RATE
    private var thread: Thread? = null

    @Volatile private var stopRequested = false
    @Volatile private var interruptedBy: String? = null

    /** Set by the recording thread when it is done; read after join. */
    @Volatile private var result: VoiceRecordingResult? = null
    @Volatile var finished = false
        private set

    /** Debug: the encoder rate and the source's measurements. */
    fun stats(): Map<String, Any> =
        (if (::source.isInitialized) source.stats() else emptyMap()) +
            mapOf("recordEncoderRate" to encRate.toLong(), "recordSamplesEncoded" to samplesFed)

    fun start() {
        codec = openEncoder()
        try {
            File(path).parentFile?.let { require(it.isDirectory) { "directory ${it.path} does not exist" } }
            muxer = MediaMuxer(path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        } catch (e: Throwable) {
            releaseCodec()
            throw VoiceError("record_failed", "cannot create $path: $e")
        }
        try {
            source = openSource(encRate)
        } catch (e: Throwable) {
            releaseCodec()
            try {
                muxer.release()
            } catch (_: Throwable) {
            }
            File(path).delete()
            throw e
        }
        thread = Thread({ runGuarded({ run() }) { t -> fail(t) } }, "localjam_audio-voice-record")
            .also { it.start() }
    }

    /** Ends the recording and answers it (null when shorter than 0.5 s or failed). */
    fun stop(): VoiceRecordingResult? {
        stopRequested = true
        thread?.join(JOIN_MS)
        return result
    }

    /** Ends the recording and deletes the file. */
    fun cancel() {
        stopRequested = true
        thread?.join(JOIN_MS)
        result = null
        File(path).delete()
    }

    /** The OS took the mic ([reason]): finish the file, keep it for [stop]. */
    fun interrupt(reason: String) {
        if (finished || stopRequested) return
        interruptedBy = reason
        stopRequested = true
    }

    private fun openEncoder(): MediaCodec {
        var lastError: Throwable? = null
        for (rate in intArrayOf(VoicePcm.RECORD_RATE, VoicePcm.RECORD_FALLBACK_RATE)) {
            var c: MediaCodec? = null
            try {
                val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, rate, 1)
                format.setInteger(
                    MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC
                )
                format.setInteger(MediaFormat.KEY_BIT_RATE, VoicePcm.RECORD_BITRATE)
                format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16 * 1024)
                c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                c.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                c.start()
                encRate = rate
                return c
            } catch (e: Throwable) {
                lastError = e
                try {
                    c?.release()
                } catch (_: Throwable) {
                }
                Log.w(TAG, "AAC encoder refused $rate Hz: $e")
            }
        }
        throw VoiceError("record_failed", "no AAC-LC encoder for 24/44.1 kHz mono: $lastError")
    }

    private var trackIndex = -1
    private var muxerStarted = false
    private var samplesFed = 0L
    private var bytesWritten = 0L

    private fun run() {
        val sr = source.sampleRate
        val chunk = sr / 50 // 20 ms reads
        val buf = ShortArray(chunk)
        val resampler = Resampler(sr, encRate)
        val maxSamples = maxDurationUs * encRate / 1_000_000L
        val levelEvery = (sr * VoicePcm.LEVEL_INTERVAL_US / 1_000_000L).toInt()
        var levelSum = 0.0
        var levelCount = 0
        var limitReached = false
        try {
            while (!stopRequested) {
                val n = source.read(buf, chunk)
                if (n < 0) {
                    if (!stopRequested) interruptedBy = "error"
                    break
                }
                if (n == 0) continue
                for (i in 0 until n) {
                    val v = buf[i].toDouble()
                    levelSum += v * v
                }
                levelCount += n
                if (levelCount >= levelEvery) {
                    onLevel(VoicePcm.levelOf(sqrt(levelSum / levelCount)))
                    levelSum = 0.0
                    levelCount = 0
                }
                val pcm = resampler.process(buf, 0, n)
                val take = min(pcm.size.toLong(), maxSamples - samplesFed).toInt()
                feed(pcm, take)
                drain(endOfStream = false)
                if (samplesFed >= maxSamples) {
                    limitReached = true
                    break
                }
            }
        } finally {
            // The mic is released before the encoder drains: nothing more is captured.
            try {
                source.close()
            } catch (_: Throwable) {
            }
        }
        finish()
        finished = true
        interruptedBy?.let(onInterrupted)
        if (limitReached) onLimit()
    }

    /** Queues [count] samples of [pcm] into the encoder (blocking for input buffers). */
    private fun feed(pcm: ShortArray, count: Int) {
        var off = 0
        while (off < count) {
            val idx = codec.dequeueInputBuffer(10_000)
            if (idx < 0) {
                drain(endOfStream = false)
                continue
            }
            val inBuf = codec.getInputBuffer(idx)!!
            inBuf.clear()
            val shorts = inBuf.order(ByteOrder.nativeOrder()).asShortBuffer()
            val k = min(count - off, shorts.remaining())
            shorts.put(pcm, off, k)
            codec.queueInputBuffer(idx, 0, k * 2, samplesFed * 1_000_000L / encRate, 0)
            samplesFed += k
            off += k
        }
    }

    private fun drain(endOfStream: Boolean) {
        val info = MediaCodec.BufferInfo()
        val deadline = System.nanoTime() + 2_000_000_000L
        while (true) {
            val idx = codec.dequeueOutputBuffer(info, if (endOfStream) 10_000 else 0)
            when {
                idx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    if (!endOfStream || System.nanoTime() > deadline) return
                }
                idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    if (!muxerStarted) {
                        trackIndex = muxer.addTrack(codec.outputFormat)
                        muxer.start()
                        muxerStarted = true
                    }
                }
                idx >= 0 -> {
                    val out = codec.getOutputBuffer(idx)!!
                    val config = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
                    if (!config && info.size > 0 && muxerStarted) {
                        out.position(info.offset)
                        out.limit(info.offset + info.size)
                        muxer.writeSampleData(trackIndex, out, info)
                        bytesWritten += info.size
                    }
                    codec.releaseOutputBuffer(idx, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        }
    }

    /** Drains the encoder, closes the file, decides the result. */
    private fun finish() {
        var ok = false
        try {
            val idx = codec.dequeueInputBuffer(100_000)
            if (idx >= 0) {
                codec.queueInputBuffer(
                    idx, 0, 0, samplesFed * 1_000_000L / encRate, MediaCodec.BUFFER_FLAG_END_OF_STREAM
                )
            }
            drain(endOfStream = true)
            ok = true
        } catch (e: Throwable) {
            Log.w(TAG, "encoder drain failed", e)
        }
        releaseCodec()
        try {
            if (muxerStarted && bytesWritten > 0) muxer.stop() else ok = false
        } catch (e: Throwable) {
            Log.w(TAG, "muxer stop failed", e)
            ok = false
        }
        try {
            muxer.release()
        } catch (_: Throwable) {
        }
        val durationUs = samplesFed * 1_000_000L / encRate
        val file = File(path)
        if (!ok || durationUs < VoicePcm.MIN_RECORDING_US) {
            file.delete()
            result = null
            return
        }
        result = VoiceRecordingResult(path, durationUs, file.length())
        Log.d(TAG, "recorded $path: $durationUs us, ${file.length()} bytes @ $encRate Hz")
    }

    private fun releaseCodec() {
        try {
            codec.stop()
        } catch (_: Throwable) {
        }
        try {
            codec.release()
        } catch (_: Throwable) {
        }
    }

    private fun fail(t: Throwable) {
        Log.e(TAG, "recording failed", t)
        try {
            source.close()
        } catch (_: Throwable) {
        }
        try {
            finish()
        } catch (_: Throwable) {
        }
        finished = true
        onInterrupted("error")
    }

    private companion object {
        const val JOIN_MS = 3_000L
    }
}
