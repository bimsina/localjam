package dev.bimsina.localjam_audio

import android.util.Log

private const val TAG = "LocaljamVoice"

/**
 * Live capture for Talk: [VoicePcmSource] → 16 kHz mono PCM16 in 20 ms frames
 * (640 bytes), each stamped with the native-clock time of its first sample
 * (see [VoicePcmSource.captureTimeNs] for how and how exactly). A source at
 * another rate (a mic that refuses 16 kHz, a WAV) is resampled with no added
 * delay, so output sample j carries the capture time of input sample
 * j × inRate / 16000.
 *
 * Frames go to [onFrame] (sequence number from 0, native µs, bytes) on the
 * capture thread; [onEnded] is called once, with null after [stop] or the
 * reason when the source failed / was [interrupt]ed.
 */
internal class VoiceCapture(
    private val source: VoicePcmSource,
    private val onFrame: (seq: Long, nativeTimeUs: Long, pcm: ByteArray) -> Unit,
    private val onEnded: (reason: String?) -> Unit,
) {
    @Volatile private var stopRequested = false
    @Volatile private var interruptedBy: String? = null
    private var thread: Thread? = null

    @Volatile var frames = 0L
        private set

    fun start() {
        thread = Thread({ runGuarded({ run() }) { t -> crashed(t) } }, "localjam_audio-voice-capture")
            .also { it.start() }
    }

    fun stop() {
        stopRequested = true
        thread?.join(1_000)
    }

    fun interrupt(reason: String) {
        if (stopRequested) return
        interruptedBy = reason
        stopRequested = true
    }

    fun stats(): Map<String, Any> = source.stats() + mapOf("captureFrames" to frames)

    private fun run() {
        val inRate = source.sampleRate
        val chunk = inRate / 50 // 20 ms
        val buf = ShortArray(chunk)
        val resampler = Resampler(inRate, VoicePcm.CAPTURE_RATE)
        val assembler = FrameAssembler(VoicePcm.CAPTURE_FRAME_SAMPLES)
        try {
            while (!stopRequested) {
                val n = source.read(buf, chunk)
                if (n < 0) {
                    if (!stopRequested) interruptedBy = "error"
                    break
                }
                if (n == 0) continue
                assembler.add(resampler.process(buf, 0, n)) { first, frame ->
                    val inputIndex = first * inRate / VoicePcm.CAPTURE_RATE
                    val us = source.captureTimeNs(inputIndex) / 1000
                    frames++
                    onFrame(first / VoicePcm.CAPTURE_FRAME_SAMPLES, us, VoicePcm.bytesOf(frame))
                }
            }
        } finally {
            try {
                source.close()
            } catch (_: Throwable) {
            }
        }
        onEnded(interruptedBy)
    }

    private fun crashed(t: Throwable) {
        Log.e(TAG, "capture failed", t)
        try {
            source.close()
        } catch (_: Throwable) {
        }
        onEnded("error")
    }
}
