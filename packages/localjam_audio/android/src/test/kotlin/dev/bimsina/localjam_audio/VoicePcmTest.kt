package dev.bimsina.localjam_audio

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/** WAV parsing (debug capture source), resampling, level metering, framing. */
internal class VoicePcmTest {
    private fun sine(freq: Double, rate: Int, n: Int, amp: Double = 16000.0): ShortArray =
        ShortArray(n) { i -> (amp * sin(2 * PI * freq * i / rate)).roundToInt().toShort() }

    /** A RIFF/WAVE file; [extraChunk] goes between fmt and data (e.g. LIST). */
    private fun wav(
        rate: Int,
        channels: Int,
        interleaved: ShortArray,
        bits: Int = 16,
        format: Int = 1,
        extraChunk: Pair<String, ByteArray>? = null,
        extensible: Boolean = false,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        fun le32(v: Int) = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(v).array()
        fun le16(v: Int) = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(v.toShort()).array()
        val data = VoicePcm.bytesOf(interleaved)
        val fmt = ByteArrayOutputStream().apply {
            write(le16(if (extensible) 0xFFFE else format))
            write(le16(channels))
            write(le32(rate))
            write(le32(rate * channels * bits / 8))
            write(le16(channels * bits / 8))
            write(le16(bits))
            if (extensible) {
                write(le16(22))
                write(le16(bits))
                write(le32(0))
                write(le16(format)) // sub-format GUID starts with the format tag
                write(ByteArray(14))
            }
        }.toByteArray()
        out.write("RIFF".toByteArray())
        out.write(le32(0)) // size unchecked by the parser
        out.write("WAVE".toByteArray())
        out.write("fmt ".toByteArray()); out.write(le32(fmt.size)); out.write(fmt)
        extraChunk?.let { (id, body) ->
            out.write(id.toByteArray()); out.write(le32(body.size)); out.write(body)
            if (body.size % 2 == 1) out.write(0)
        }
        out.write("data".toByteArray()); out.write(le32(data.size)); out.write(data)
        return out.toByteArray()
    }

    /** Dominant frequency by zero crossings (clean sines only). */
    private fun frequencyOf(s: ShortArray, rate: Int, skip: Int = 200): Double {
        var crossings = 0
        for (i in skip + 1 until s.size - skip) {
            if ((s[i - 1] < 0) != (s[i] < 0)) crossings++
        }
        return crossings / 2.0 * rate / (s.size - 2 * skip)
    }

    private fun peak(s: ShortArray, skip: Int = 200): Int {
        var p = 0
        for (i in skip until s.size - skip) p = maxOf(p, abs(s[i].toInt()))
        return p
    }

    // ------------------------------------------------------------------ WAV

    @Test
    fun wav_mono16_parses_rateAndSamples() {
        val pcm = sine(440.0, 22050, 2205)
        val w = WavPcm.parse(wav(22050, 1, pcm))
        assertEquals(22050, w.sampleRate)
        assertEquals(1, w.channels)
        assertContentEquals(pcm, w.samples)
        assertEquals(100_000L, w.durationUs)
    }

    @Test
    fun wav_stereo_isAveragedToMono() {
        val inter = shortArrayOf(1000, 3000, -2000, -4000, 32767, 32767)
        val w = WavPcm.parse(wav(48000, 2, inter))
        assertContentEquals(shortArrayOf(2000, -3000, 32767), w.samples)
    }

    @Test
    fun wav_skipsUnknownChunks_includingOddSizedOnes() {
        val pcm = shortArrayOf(1, 2, 3, 4)
        val w = WavPcm.parse(wav(16000, 1, pcm, extraChunk = "LIST" to ByteArray(7) { 9 }))
        assertContentEquals(pcm, w.samples)
    }

    @Test
    fun wav_extensiblePcm_isAccepted() {
        val pcm = shortArrayOf(5, -5)
        assertContentEquals(pcm, WavPcm.parse(wav(44100, 1, pcm, extensible = true)).samples)
    }

    @Test
    fun wav_refusesWhatIsNot16BitIntegerPcm() {
        assertFailsWith<IllegalArgumentException> { WavPcm.parse(ByteArray(40)) }
        assertFailsWith<IllegalArgumentException> {
            WavPcm.parse(wav(16000, 1, shortArrayOf(1, 2), format = 3)) // float
        }
        assertFailsWith<IllegalArgumentException> {
            WavPcm.parse(wav(16000, 1, shortArrayOf(1, 2), bits = 24))
        }
        assertFailsWith<IllegalArgumentException> {
            WavPcm.parse(wav(1000, 1, shortArrayOf(1, 2))) // 1 kHz: outside 4–384 kHz
        }
        assertFailsWith<IllegalArgumentException> { WavPcm.parse("RIFF0000WAVE".toByteArray()) }
    }

    // ------------------------------------------------------------ resampler

    private fun resampleAll(r: Resampler, input: ShortArray, chunk: Int): ShortArray {
        val parts = ArrayList<ShortArray>()
        var at = 0
        while (at < input.size) {
            val n = minOf(chunk, input.size - at)
            parts += r.process(input, at, n)
            at += n
        }
        parts += r.flush()
        val out = ShortArray(parts.sumOf { it.size })
        var o = 0
        for (p in parts) {
            p.copyInto(out, o); o += p.size
        }
        return out
    }

    @Test
    fun resampler_downsample48to16_keepsLengthFrequencyAndLevel() {
        val input = sine(1000.0, 48000, 48000)
        val out = resampleAll(Resampler(48000, 16000), input, 960)
        assertTrue(abs(out.size - 16000) <= 1, "length ${out.size}")
        assertEquals(1000.0, frequencyOf(out, 16000), 2.0)
        assertTrue(abs(peak(out) - 16000) < 400, "peak ${peak(out)}")
    }

    @Test
    fun resampler_downsample_rejectsAliasingContent() {
        // 12 kHz is above the 8 kHz output Nyquist: it must not fold back to 4 kHz.
        val out = resampleAll(Resampler(48000, 16000), sine(12000.0, 48000, 48000), 1000)
        assertTrue(peak(out) < 400, "aliased energy, peak ${peak(out)}")
    }

    @Test
    fun resampler_upsample16to24_and_44100to24000() {
        val up = resampleAll(Resampler(16000, 24000), sine(500.0, 16000, 16000), 320)
        assertTrue(abs(up.size - 24000) <= 1, "length ${up.size}")
        assertEquals(500.0, frequencyOf(up, 24000), 2.0)
        assertTrue(abs(peak(up) - 16000) < 400)
        val down = resampleAll(Resampler(44100, 24000), sine(2000.0, 44100, 44100), 4410)
        assertTrue(abs(down.size - 24000) <= 1, "length ${down.size}")
        assertEquals(2000.0, frequencyOf(down, 24000), 3.0)
    }

    @Test
    fun resampler_chunkingDoesNotChangeTheOutput() {
        val input = sine(700.0, 44100, 9000)
        val a = resampleAll(Resampler(44100, 16000), input, 9000)
        val b = resampleAll(Resampler(44100, 16000), input, 37)
        assertContentEquals(a, b)
    }

    @Test
    fun resampler_addsNoDelay_outputSampleJIsInputPositionJTimesRatio() {
        // An impulse at input 3000 (48 kHz) lands at output 1000 (16 kHz).
        val input = ShortArray(6000).also { it[3000] = 30000 }
        val out = resampleAll(Resampler(48000, 16000), input, 512)
        val at = out.indices.maxByOrNull { abs(out[it].toInt()) }
        assertEquals(1000, at)
    }

    @Test
    fun resampler_equalRates_passThrough() {
        val input = shortArrayOf(1, -2, 3)
        val r = Resampler(16000, 16000)
        assertContentEquals(input, r.process(input))
        assertEquals(0, r.flush().size)
    }

    // ---------------------------------------------------------------- level

    @Test
    fun level_mapsSilenceToZero_fullScaleToOne_minus25dBToHalf() {
        assertEquals(0.0, VoicePcm.levelOf(0.0))
        assertEquals(0.0, VoicePcm.levelOf(VoicePcm.rms(ShortArray(100))))
        assertEquals(1.0, VoicePcm.levelOf(32768.0), 1e-9)
        assertEquals(0.5, VoicePcm.levelOf(32768.0 * Math.pow(10.0, -25.0 / 20)), 1e-9)
        assertEquals(0.0, VoicePcm.levelOf(32768.0 * Math.pow(10.0, -70.0 / 20)))
        // A −6 dBFS sine (RMS ≈ −9 dBFS) reads near the top of the meter.
        val level = VoicePcm.levelOf(VoicePcm.rms(sine(440.0, 16000, 1600)))
        assertTrue(level in 0.75..0.9, "level $level")
    }

    // ----------------------------------------------------------- conversions

    @Test
    fun pcm16_bytesRoundTrip_littleEndian() {
        val s = shortArrayOf(0, 1, -1, 32767, -32768, 0x1234)
        val b = VoicePcm.bytesOf(s)
        assertEquals(0x34.toByte(), b[10])
        assertEquals(0x12.toByte(), b[11])
        assertContentEquals(s, VoicePcm.samplesOf(b))
    }

    @Test
    fun frameAssembler_emitsExactFrames_withFirstSampleIndices() {
        val fa = FrameAssembler(320)
        val got = ArrayList<Pair<Long, Int>>()
        fa.add(ShortArray(500) { it.toShort() }) { at, f -> got += at to f[0].toInt() }
        fa.add(ShortArray(500) { (500 + it).toShort() }) { at, f -> got += at to f[0].toInt() }
        assertEquals(listOf(0L to 0, 320L to 320, 640L to 640), got)
        assertEquals(960L, fa.emittedSamples)
    }
}
