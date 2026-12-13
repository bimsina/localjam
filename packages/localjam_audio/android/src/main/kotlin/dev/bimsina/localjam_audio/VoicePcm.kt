package dev.bimsina.localjam_audio

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Pure PCM helpers of the voice layer (no Android types, unit-tested):
 * WAV parsing for the debug capture source, a streaming resampler, the
 * recording level meter and little-endian PCM16 conversions.
 */
internal object VoicePcm {
    /** Live capture (Talk) format: 16 kHz mono PCM16, 20 ms frames. */
    const val CAPTURE_RATE = 16_000
    const val CAPTURE_FRAME_SAMPLES = 320
    const val CAPTURE_FRAME_BYTES = CAPTURE_FRAME_SAMPLES * 2
    const val CAPTURE_FRAME_US = 20_000L

    /** Voice messages: AAC-LC mono at 24 kHz (44.1 kHz fallback), 32 kb/s. */
    const val RECORD_RATE = 24_000
    const val RECORD_FALLBACK_RATE = 44_100
    const val RECORD_BITRATE = 32_000

    /** A recording shorter than this is discarded (stop answers null). */
    const val MIN_RECORDING_US = 500_000L

    /** Level events while recording: one per this many µs of audio (~10/s). */
    const val LEVEL_INTERVAL_US = 100_000L

    /** Little-endian PCM16 bytes → samples. A trailing odd byte is ignored. */
    fun samplesOf(bytes: ByteArray, offset: Int = 0, length: Int = bytes.size - offset): ShortArray {
        val n = length / 2
        val out = ShortArray(n)
        var o = offset
        for (i in 0 until n) {
            out[i] = ((bytes[o].toInt() and 0xff) or (bytes[o + 1].toInt() shl 8)).toShort()
            o += 2
        }
        return out
    }

    /** Samples → little-endian PCM16 bytes. */
    fun bytesOf(samples: ShortArray, offset: Int = 0, count: Int = samples.size - offset): ByteArray {
        val out = ByteArray(count * 2)
        var o = 0
        for (i in offset until offset + count) {
            val v = samples[i].toInt()
            out[o++] = (v and 0xff).toByte()
            out[o++] = ((v shr 8) and 0xff).toByte()
        }
        return out
    }

    /** RMS of [count] samples from [offset], in sample units (0..32768). */
    fun rms(samples: ShortArray, offset: Int = 0, count: Int = samples.size - offset): Double {
        if (count <= 0) return 0.0
        var sum = 0.0
        for (i in offset until offset + count) {
            val v = samples[i].toDouble()
            sum += v * v
        }
        return sqrt(sum / count)
    }

    /**
     * Recording level 0..1 for an RMS (sample units): dBFS mapped linearly
     * from −50 dB (0) to 0 dB (1), which tracks speech loudness the way a
     * meter should (a linear RMS would sit near 0 for normal speech).
     */
    fun levelOf(rms: Double): Double {
        if (!(rms > 0)) return 0.0
        val db = 20 * log10(rms / 32768.0)
        return ((db + 50.0) / 50.0).coerceIn(0.0, 1.0)
    }
}

/** A parsed 16-bit PCM WAV, downmixed to mono. */
internal class WavPcm(val sampleRate: Int, val channels: Int, val samples: ShortArray) {
    val durationUs: Long get() = samples.size * 1_000_000L / sampleRate

    companion object {
        private const val FORMAT_PCM = 1
        private const val FORMAT_EXTENSIBLE = 0xFFFE

        /**
         * Parses a RIFF/WAVE file of 16-bit integer PCM (format 1, or
         * WAVE_FORMAT_EXTENSIBLE with the PCM sub-format), any rate and
         * channel count; channels are averaged to mono. Throws
         * [IllegalArgumentException] with the reason for anything else (the
         * debug source must say why a file was refused, not play noise).
         */
        fun parse(bytes: ByteArray): WavPcm {
            fun u16(at: Int) = (bytes[at].toInt() and 0xff) or ((bytes[at + 1].toInt() and 0xff) shl 8)
            fun u32(at: Int): Long = u16(at).toLong() or (u16(at + 2).toLong() shl 16)
            fun tag(at: Int) = String(bytes, at, 4, Charsets.US_ASCII)
            require(bytes.size >= 12 && tag(0) == "RIFF" && tag(8) == "WAVE") { "not a RIFF/WAVE file" }
            var pos = 12
            var format = -1
            var channels = 0
            var rate = 0
            var bits = 0
            var dataAt = -1
            var dataLen = 0
            while (pos + 8 <= bytes.size) {
                val id = tag(pos)
                val len = u32(pos + 4)
                val body = pos + 8
                when (id) {
                    "fmt " -> {
                        require(len >= 16 && body + 16 <= bytes.size) { "truncated fmt chunk" }
                        format = u16(body)
                        channels = u16(body + 2)
                        rate = u32(body + 4).toInt()
                        bits = u16(body + 14)
                        if (format == FORMAT_EXTENSIBLE && len >= 26 && body + 26 <= bytes.size) {
                            format = u16(body + 24) // sub-format GUID's first two bytes
                        }
                    }
                    "data" -> {
                        dataAt = body
                        // A streamed WAV may carry a 0 or oversized length: take what is there.
                        dataLen = if (len <= 0 || body + len > bytes.size) bytes.size - body else len.toInt()
                    }
                }
                if (dataAt >= 0 && format != -1) break
                // Chunks are word-aligned (a pad byte follows an odd length).
                val next = body.toLong() + len + (len and 1)
                if (next > bytes.size) break
                pos = next.toInt()
            }
            require(format != -1) { "no fmt chunk" }
            require(dataAt >= 0) { "no data chunk" }
            require(format == FORMAT_PCM) { "not integer PCM (format $format)" }
            require(bits == 16) { "not 16-bit PCM ($bits bits)" }
            require(channels in 1..8) { "unsupported channel count $channels" }
            require(rate in 4_000..384_000) { "sample rate $rate outside 4–384 kHz" }
            val frames = dataLen / (2 * channels)
            val out = ShortArray(frames)
            var o = dataAt
            for (f in 0 until frames) {
                var sum = 0
                for (c in 0 until channels) {
                    sum += ((bytes[o].toInt() and 0xff) or (bytes[o + 1].toInt() shl 8)).toShort().toInt()
                    o += 2
                }
                out[f] = (sum / channels).toShort()
            }
            return WavPcm(rate, channels, out)
        }
    }
}

/**
 * Streaming mono resampler: windowed-sinc interpolation (Blackman window,
 * [halfTaps] zero crossings each side) with the cutoff lowered to the
 * output Nyquist when downsampling, so a 48 kHz mic feeding the 16 kHz
 * capture does not alias. Output sample j sits at input position
 * j × inRate / outRate exactly — no delay is added, so a capture timestamp
 * of input sample k maps to output sample k × outRate / inRate.
 *
 * [process] may be called with any chunk size; [flush] emits the tail (as
 * if the input were followed by silence). Equal rates pass through.
 */
internal class Resampler(val inRate: Int, val outRate: Int, private val halfTaps: Int = 16) {
    init {
        require(inRate > 0 && outRate > 0) { "rates must be positive" }
    }

    private val passthrough = inRate == outRate
    private val step = inRate.toDouble() / outRate
    private val cutoff = min(1.0, outRate.toDouble() / inRate) * 0.95

    /** Kernel table: OVERSAMPLE points per input sample over [0, halfTaps]. */
    private val table: FloatArray = FloatArray(halfTaps * OVERSAMPLE + 2).also { t ->
        for (i in t.indices) {
            val x = i.toDouble() / OVERSAMPLE
            t[i] = kernel(x).toFloat()
        }
    }

    /** Pending input: history needed by the kernel plus unconsumed samples. */
    private var buf = FloatArray(halfTaps) // leading silence: output 0 is at input 0
    private var bufLen = halfTaps

    /** Position of the next output sample, in [buf] coordinates. */
    private var pos = halfTaps.toDouble()

    private fun kernel(x: Double): Double {
        val ax = abs(x)
        if (ax >= halfTaps) return 0.0
        val sinc = if (ax < 1e-9) 1.0 else sin(PI * cutoff * ax) / (PI * cutoff * ax)
        // Blackman window over [-halfTaps, halfTaps].
        val w = 0.42 + 0.5 * cos(PI * ax / halfTaps) + 0.08 * cos(2 * PI * ax / halfTaps)
        return cutoff * sinc * w
    }

    private fun tap(x: Double): Float {
        val p = abs(x) * OVERSAMPLE
        val i = p.toInt()
        if (i >= table.size - 1) return 0f
        val frac = (p - i).toFloat()
        return table[i] + (table[i + 1] - table[i]) * frac
    }

    fun process(input: ShortArray, offset: Int = 0, count: Int = input.size - offset): ShortArray {
        if (passthrough) return input.copyOfRange(offset, offset + count)
        append(input, offset, count)
        return drain(Double.MAX_VALUE)
    }

    /** Emits what remains, as if silence followed; the resampler is spent after. */
    fun flush(): ShortArray {
        if (passthrough) return ShortArray(0)
        // Only output positions that correspond to real input are emitted.
        val endPos = bufLen.toDouble()
        append(ShortArray(halfTaps + 1), 0, halfTaps + 1)
        return drain(endPos)
    }

    private fun append(input: ShortArray, offset: Int, count: Int) {
        if (bufLen + count > buf.size) buf = buf.copyOf(max(buf.size * 2, bufLen + count))
        for (i in 0 until count) buf[bufLen + i] = input[offset + i].toFloat()
        bufLen += count
    }

    /**
     * Emits every output sample whose kernel is fully inside [buf] (position
     * < bufLen − halfTaps) and before [endPos], then drops consumed input.
     */
    private fun drain(endPos: Double): ShortArray {
        val limit = min(endPos, (bufLen - halfTaps).toDouble())
        val capacity = if (pos < limit) ((limit - pos) / step).toInt() + 2 else 0
        val out = ShortArray(capacity)
        var n = 0
        while (pos < limit && n < capacity) {
            val center = floor(pos).toInt()
            var acc = 0.0
            for (i in center - halfTaps + 1..center + halfTaps) acc += buf[i] * tap(pos - i)
            out[n++] = acc.roundToInt().coerceIn(-32768, 32767).toShort()
            pos += step
        }
        // Keep the history the next output needs; drop the rest.
        val keepFrom = (floor(pos).toInt() - halfTaps + 1).coerceIn(0, bufLen)
        if (keepFrom > 0) {
            System.arraycopy(buf, keepFrom, buf, 0, bufLen - keepFrom)
            bufLen -= keepFrom
            pos -= keepFrom
        }
        return if (n == capacity) out else out.copyOf(n)
    }

    private companion object {
        const val OVERSAMPLE = 256
    }
}

/**
 * Collects resampled PCM and hands it out in fixed-size frames, remembering
 * the output-sample index of each frame's first sample (what its capture
 * timestamp is computed from).
 */
internal class FrameAssembler(private val frameSamples: Int) {
    private var pending = ShortArray(frameSamples * 4)
    private var pendingLen = 0

    /** Output samples handed out so far (index of the next frame's first sample). */
    var emittedSamples = 0L
        private set

    /** Adds [samples]; calls [onFrame] with (first-sample index, frame) for each complete frame. */
    fun add(samples: ShortArray, onFrame: (Long, ShortArray) -> Unit) {
        if (pendingLen + samples.size > pending.size) {
            pending = pending.copyOf(max(pending.size * 2, pendingLen + samples.size))
        }
        System.arraycopy(samples, 0, pending, pendingLen, samples.size)
        pendingLen += samples.size
        var at = 0
        while (pendingLen - at >= frameSamples) {
            val frame = pending.copyOfRange(at, at + frameSamples)
            onFrame(emittedSamples, frame)
            emittedSamples += frameSamples
            at += frameSamples
        }
        if (at > 0) {
            System.arraycopy(pending, at, pending, 0, pendingLen - at)
            pendingLen -= at
        }
    }
}
