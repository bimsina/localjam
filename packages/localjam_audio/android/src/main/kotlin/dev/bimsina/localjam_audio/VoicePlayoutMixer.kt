package dev.bimsina.localjam_audio

import kotlin.math.abs
import kotlin.math.roundToLong

/**
 * The placement and mixing rules of Talk playout ([VoicePlayout]), free of
 * Android types so every rule is unit-tested.
 *
 * Frames arrive as (stream id, native time of their first sample, PCM16
 * mono at [sampleRate]) and wait here, keyed by TIME, not by output frame:
 * the time → output-frame mapping comes from the voice track's
 * AudioTimestamp and is refined while frames wait, so a frame is placed
 * (its output frame fixed) only when the writer is about to write the block
 * that reaches it — with the freshest mapping.
 *
 * Rules (per stream):
 *  * **On time**: a frame starts at the output frame its time maps to.
 *  * **Contiguous**: a frame mapping within [snapFrames] (2 ms) of the end
 *    of the stream's previous frame, while that end has not been written
 *    yet, starts exactly there — rounding and mapping refinement never
 *    open a one-sample gap or overlap (a click) inside a talk burst.
 *  * **A hair late** (start before the block, by ≤ [snapFrames]): moved to
 *    the block start, played whole.
 *  * **Late** (start before the block by more): dropped whole, counted in
 *    [lateDropped]. Playing its tail would put the burst out of step.
 *  * **Gaps** between frames are silence. Overlapping frames (several
 *    streams, or one stream's duplicates) are summed; the sum saturates.
 *  * A stream holds at most [maxQueuedFrames] frames (oldest dropped,
 *    [overflowDropped]): a sender scheduling far ahead cannot grow memory.
 *
 * Not thread-safe: [VoicePlayout] guards it.
 */
internal class VoicePlayoutMixer(
    val sampleRate: Int = VoicePcm.CAPTURE_RATE,
    val snapFrames: Int = sampleRate / 500,
    private val maxQueuedFrames: Int = 500,
) {
    /** One scheduled frame. [start] is its output frame once placed. */
    private class Pending(val atNs: Long, val pcm: ShortArray) {
        var start = UNPLACED
    }

    private class Stream {
        val queue = ArrayDeque<Pending>()

        /** Output frame where the last PLACED frame ends; null before any. */
        var lastEnd: Long? = null
    }

    /** A placement, for scheduling-error measurement: output frame ↔ intended time. */
    class Placement(val streamId: Int, val outputFrame: Long, val atNs: Long)

    private val streams = HashMap<Int, Stream>()

    var lateDropped = 0L
        private set
    var overflowDropped = 0L
        private set
    var placed = 0L
        private set

    /** Zeroes the counters (dispose). */
    fun resetCounters() {
        lateDropped = 0
        overflowDropped = 0
        placed = 0
    }

    /** Called for every frame placed (debug measurement), or null. */
    var onPlaced: ((Placement) -> Unit)? = null

    /** Whether no frame is waiting on any stream. */
    val isIdle: Boolean get() = streams.values.all { it.queue.isEmpty() }

    val activeStreams: Set<Int> get() = streams.filterValues { it.queue.isNotEmpty() }.keys

    /** Queues one frame; frames of a stream may arrive out of order. */
    fun schedule(streamId: Int, atNs: Long, pcm: ShortArray) {
        if (pcm.isEmpty()) return
        val stream = streams.getOrPut(streamId) { Stream() }
        val q = stream.queue
        // Usually appended; walk back for the rare out-of-order frame.
        var i = q.size
        while (i > 0 && q[i - 1].atNs > atNs) i--
        q.add(i, Pending(atNs, pcm))
        while (q.size > maxQueuedFrames) {
            q.removeFirst()
            overflowDropped++
        }
    }

    /** Drops [streamId]'s waiting frames (already-written audio still plays). */
    fun stopStream(streamId: Int) {
        streams.remove(streamId)
    }

    fun stopAll() {
        streams.clear()
    }

    /**
     * Mixes output frames [blockStart, blockStart + n) into [dst] (silence
     * where nothing plays). [frameOf] maps a native time (ns) to its output
     * frame (fractional). Returns whether any frame contributed.
     */
    fun mix(blockStart: Long, n: Int, dst: ShortArray, frameOf: (Long) -> Double): Boolean {
        val acc = IntArray(n)
        var any = false
        val blockEnd = blockStart + n
        val emptied = ArrayList<Int>()
        for ((id, stream) in streams) {
            val q = stream.queue
            var i = 0
            while (i < q.size) {
                val p = q[i]
                if (p.start == UNPLACED) {
                    var s = frameOf(p.atNs).roundToLong()
                    val le = stream.lastEnd
                    if (le != null && le >= blockStart && abs(s - le) <= snapFrames) {
                        s = le // contiguous with the previous frame
                    } else if (s < blockStart) {
                        if (s + snapFrames >= blockStart) {
                            s = blockStart // a hair late: shift, play whole
                        } else {
                            q.removeAt(i)
                            lateDropped++
                            continue
                        }
                    }
                    // Not reached yet: stay unplaced, so a fresher mapping
                    // places it (frames are time-ordered: none after it is
                    // due either).
                    if (s >= blockEnd) break
                    p.start = s
                    stream.lastEnd = s + p.pcm.size
                    placed++
                    onPlaced?.invoke(Placement(id, s, p.atNs))
                }
                if (p.start >= blockEnd) break
                val end = p.start + p.pcm.size
                val from = maxOf(p.start, blockStart)
                val to = minOf(end, blockEnd)
                for (f in from until to) {
                    acc[(f - blockStart).toInt()] += p.pcm[(f - p.start).toInt()].toInt()
                }
                if (to > from) any = true
                if (end <= blockEnd) {
                    q.removeAt(i)
                } else {
                    i++
                }
            }
            if (q.isEmpty() && (stream.lastEnd ?: Long.MIN_VALUE) < blockStart) emptied += id
        }
        // A stream with nothing waiting and nothing still sounding is
        // forgotten, so its next burst is placed fresh (no stale snap).
        for (id in emptied) streams.remove(id)
        for (k in 0 until n) dst[k] = acc[k].coerceIn(-32768, 32767).toShort()
        return any
    }

    private companion object {
        const val UNPLACED = Long.MIN_VALUE
    }
}
