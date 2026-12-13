package dev.bimsina.localjam_audio

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * Talk playout placement: frames land at the output frame their native time
 * maps to, bursts stay contiguous through mapping jitter, late frames are
 * dropped whole, gaps are silence and streams mix.
 */
internal class VoicePlayoutMixerTest {
    private val sr = 16_000

    /** Output frame 0 is presented at native time [t0Ns]; 1 frame = 62.5 µs. */
    private fun mapping(t0Ns: Long, offsetFrames: Double = 0.0): (Long) -> Double =
        { ns -> (ns - t0Ns) * sr / 1e9 + offsetFrames }

    private fun nsOfFrame(f: Long, t0Ns: Long = 0L) = t0Ns + f * 1_000_000_000L / sr

    private fun frame(value: Int, n: Int = 320) = ShortArray(n) { value.toShort() }

    /** Mixes [blocks] consecutive blocks of [n] from [start] into one array. */
    private fun VoicePlayoutMixer.render(
        start: Long,
        n: Int,
        blocks: Int,
        map: (Long) -> Double,
    ): ShortArray {
        val out = ShortArray(n * blocks)
        val block = ShortArray(n)
        for (b in 0 until blocks) {
            mix(start + b.toLong() * n, n, block, map)
            block.copyInto(out, b * n)
        }
        return out
    }

    @Test
    fun aFrameLandsExactlyAtItsMappedOutputFrame() {
        val m = VoicePlayoutMixer(sr)
        m.schedule(1, nsOfFrame(1000), frame(100))
        val out = m.render(0, 160, 12, mapping(0))
        assertEquals(0, out[999].toInt())
        assertEquals(100, out[1000].toInt())
        assertEquals(100, out[1319].toInt())
        assertEquals(0, out[1320].toInt())
        assertEquals(1L, m.placed)
        assertEquals(0L, m.lateDropped)
    }

    @Test
    fun aBurstStaysContiguousThroughSubMillisecondMappingJitter() {
        val m = VoicePlayoutMixer(sr)
        // Frame k is due at 20 ms × k, but each time is off by up to ±1.5 ms
        // (the mapping is refined between frames): no gap, no overlap.
        val jitterUs = longArrayOf(0, 900, -1400, 1500, -700, 300)
        for (k in 0 until 6) {
            m.schedule(7, 100_000_000L + k * 20_000_000L + jitterUs[k] * 1000, frame(k + 1))
        }
        val out = m.render(0, 160, 40, mapping(0))
        val first = 1600 // 100 ms
        for (k in 0 until 6) {
            for (i in 0 until 320) {
                assertEquals(k + 1, out[first + k * 320 + i].toInt(), "frame $k sample $i")
            }
        }
        assertEquals(0, out[first - 1].toInt())
        assertEquals(0, out[first + 6 * 320].toInt())
    }

    @Test
    fun aLateFrameIsDroppedWhole_notTruncated() {
        val m = VoicePlayoutMixer(sr)
        val block = ShortArray(160)
        m.mix(0, 160, block, mapping(0)) // the writer is at frame 160 now
        // Due at frame 100 (6 ms in the past for the next block): too late.
        m.schedule(1, nsOfFrame(100), frame(5))
        assertFalse(m.mix(160, 160, block, mapping(0)))
        assertTrue(block.all { it.toInt() == 0 })
        assertEquals(1L, m.lateDropped)
        assertTrue(m.isIdle)
    }

    @Test
    fun aHairLateFrame_isShiftedToTheBlockStart_andPlayedWhole() {
        val m = VoicePlayoutMixer(sr)
        val block = ShortArray(160)
        m.mix(0, 160, block, mapping(0))
        m.schedule(1, nsOfFrame(150), frame(9)) // 10 frames (0.6 ms) late
        val out = m.render(160, 160, 3, mapping(0))
        assertEquals(9, out[0].toInt())
        assertEquals(9, out[319].toInt())
        assertEquals(0, out[320].toInt())
        assertEquals(0L, m.lateDropped)
    }

    @Test
    fun gapsBetweenBurstsAreSilence_andANewBurstIsPlacedFresh() {
        val m = VoicePlayoutMixer(sr)
        m.schedule(1, nsOfFrame(0), frame(1))
        // 10 ms after the first frame ends: a real gap (> 2 ms snap), kept.
        m.schedule(1, nsOfFrame(320 + 160), frame(2))
        val out = m.render(0, 160, 8, mapping(0))
        assertEquals(1, out[319].toInt())
        for (i in 320 until 480) assertEquals(0, out[i].toInt(), "gap sample $i")
        assertEquals(2, out[480].toInt())
    }

    @Test
    fun streamsAreSummed_andTheSumSaturates() {
        val m = VoicePlayoutMixer(sr)
        m.schedule(1, nsOfFrame(0), frame(1000))
        m.schedule(2, nsOfFrame(0), frame(2000))
        m.schedule(3, nsOfFrame(160), frame(30000))
        m.schedule(4, nsOfFrame(160), frame(30000))
        val out = m.render(0, 160, 4, mapping(0))
        assertEquals(3000, out[0].toInt())
        assertEquals(32767, out[200].toInt())
    }

    @Test
    fun framesWaitByTime_soAMappingThatMovesBeforePlacementIsHonoured() {
        val m = VoicePlayoutMixer(sr)
        m.schedule(1, nsOfFrame(800), frame(4))
        val block = ShortArray(160)
        // Before the frame is reached the mapping moves by 32 frames (2 ms):
        // the frame follows the newer mapping.
        m.mix(0, 160, block, mapping(0))
        val out = m.render(160, 160, 8, mapping(0, offsetFrames = 32.0))
        assertEquals(0, out[800 + 32 - 160 - 1].toInt())
        assertEquals(4, out[800 + 32 - 160].toInt())
    }

    @Test
    fun outOfOrderArrival_isPlayedInTimeOrder() {
        val m = VoicePlayoutMixer(sr)
        m.schedule(1, nsOfFrame(320), frame(2))
        m.schedule(1, nsOfFrame(0), frame(1))
        val out = m.render(0, 160, 4, mapping(0))
        assertEquals(1, out[0].toInt())
        assertEquals(2, out[320].toInt())
    }

    @Test
    fun stopStream_dropsOnlyThatStreamsWaitingFrames() {
        val m = VoicePlayoutMixer(sr)
        m.schedule(1, nsOfFrame(0), frame(1))
        m.schedule(2, nsOfFrame(0), frame(2))
        m.stopStream(1)
        assertEquals(setOf(2), m.activeStreams)
        val out = m.render(0, 160, 2, mapping(0))
        assertEquals(2, out[0].toInt())
        m.stopAll()
        assertTrue(m.isIdle)
    }

    @Test
    fun aStreamCannotQueueWithoutBound() {
        val m = VoicePlayoutMixer(sr, maxQueuedFrames = 10)
        for (k in 0 until 15) m.schedule(1, nsOfFrame(k * 320L), frame(1))
        assertEquals(5L, m.overflowDropped)
    }

    @Test
    fun everyPlacementIsReported_withItsIntendedTime() {
        val m = VoicePlayoutMixer(sr)
        val placements = ArrayList<VoicePlayoutMixer.Placement>()
        m.onPlaced = { placements += it }
        m.schedule(3, nsOfFrame(400), frame(1))
        m.render(0, 160, 6, mapping(0))
        assertEquals(1, placements.size)
        assertEquals(400L, placements[0].outputFrame)
        assertEquals(nsOfFrame(400), placements[0].atNs)
        assertEquals(3, placements[0].streamId)
    }

    @Test
    fun silenceWhenNothingIsScheduled() {
        val m = VoicePlayoutMixer(sr)
        val block = ShortArray(160) { 7 }
        assertFalse(m.mix(0, 160, block, mapping(0)))
        assertContentEquals(ShortArray(160), block)
    }
}
