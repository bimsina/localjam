package dev.bimsina.localjam_audio

/**
 * The voice duck of the synced music (`setMusicDucked`): a gain ramp, and
 * how it composes with the audio-focus duck. Pure, so the contract is
 * unit-tested:
 *
 *  * **Gain only.** The duck is a volume on the music's AudioTrack — never
 *    a pause, a stop, a rate change or a re-anchor — so §5.4 sync is
 *    untouched: a gain change does not move the schedule.
 *  * **Ramp.** [rampNs] (150 ms) from the gain heard at the moment of the
 *    call to the target ([DUCKED_GAIN] or 1), linear in amplitude; a
 *    toggle mid-ramp starts from where the ramp was, so nothing jumps.
 *  * **Composition.** The focus duck (another app's "may duck" prompt,
 *    `AudioFocusPolicy.Effect.DUCK`, [focusDuckGain]) and the voice duck
 *    multiply: both at once is quieter than either, and ending one leaves
 *    the other in force. Neither ever writes the other's state.
 *
 * Not thread-safe: the plugin calls it under its lock.
 */
internal class MusicDuck(
    private val duckedGain: Float = DUCKED_GAIN,
    private val rampNs: Long = RAMP_NS,
) {
    private var fromGain = 1f
    private var toGain = 1f
    private var startNs = 0L

    /** Whether the voice duck is (going) on. */
    var ducked = false
        private set

    /** Starts the ramp toward ducked / full gain at [nowNs]. Idempotent. */
    fun setDucked(ducked: Boolean, nowNs: Long) {
        if (ducked == this.ducked) return
        fromGain = gainAt(nowNs)
        toGain = if (ducked) duckedGain else 1f
        startNs = nowNs
        this.ducked = ducked
    }

    /** The voice-duck gain at [nowNs] (1 when not ducked and not ramping). */
    fun gainAt(nowNs: Long): Float {
        if (fromGain == toGain) return toGain
        val elapsed = nowNs - startNs
        if (elapsed <= 0) return fromGain
        if (elapsed >= rampNs) return toGain
        val t = elapsed.toFloat() / rampNs
        return fromGain + (toGain - fromGain) * t
    }

    /** Whether a ramp is still in progress at [nowNs] (the driver keeps stepping). */
    fun isRamping(nowNs: Long): Boolean = fromGain != toGain && nowNs - startNs < rampNs

    /** Back to full gain at once (dispose / session end). */
    fun reset() {
        fromGain = 1f
        toGain = 1f
        ducked = false
    }

    companion object {
        /** ~−12 dB: speech on top stays intelligible, the music stays present. */
        const val DUCKED_GAIN = 0.25f
        const val RAMP_NS = 150_000_000L

        /** Steps of the ramp driver: AudioFlinger smooths each step itself. */
        const val STEP_NS = 10_000_000L

        /**
         * The music track's volume: the focus duck ([focusDuckGain] while
         * another app holds "may duck" focus) times the voice duck gain.
         */
        fun musicVolume(focusDucked: Boolean, focusDuckGain: Float, voiceGain: Float): Float =
            (if (focusDucked) focusDuckGain else 1f) * voiceGain
    }
}
