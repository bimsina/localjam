package dev.bimsina.localjam_audio

import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.MediaRecorder

/**
 * The rules that keep voice from disturbing the synced music — the HARD RULE
 * of the voice layer (docs/design/VOICE_RESEARCH.md A.1, A.5, B.2) — in one
 * place, pinned by `VoicePolicyTest`:
 *
 *  * **No audio focus, ever.** Not for recording, capture, clips or Talk
 *    playout. The music's [AudioFocusPolicy] reads AUDIOFOCUS_LOSS as "the
 *    user started another player" and stops the music for good; a voice
 *    focus request from this app would at best reshuffle the focus stack
 *    under it. Voice players live in the app's own uid, which already
 *    holds focus for the music.
 *  * **Built-in mic, normal mode.** [CAPTURE_SOURCE] is `MIC` (not
 *    `VOICE_COMMUNICATION`, whose call path and pre-processing can pull a
 *    Bluetooth headset into SCO and reroute the music), and the capture is
 *    pinned to the built-in microphone ([isBuiltInMic]) when the device
 *    lists one, so a headset mic (HFP/SCO, LE Audio) is never opened. The
 *    audio mode is never changed (the plugin treats call modes as "a call
 *    owns the audio path" and stops the music), Bluetooth SCO is never
 *    started and no communication device is ever set.
 *  * **Media usage.** Clips and Talk playout use [PLAYBACK_USAGE] (media),
 *    so they follow the music's route (A2DP stays A2DP) and volume stream.
 *  * **No voice while a call owns audio** ([mayUseVoice]): the mic belongs
 *    to the call and output would play into it.
 *  * **Duck by gain only** ([MusicDuck]).
 */
internal object VoiceAudioPolicy {
    /** The built-in microphone source: no call path, no SCO. */
    const val CAPTURE_SOURCE = MediaRecorder.AudioSource.MIC

    /** Clips and Talk playout: the media stream and route, like the music. */
    const val PLAYBACK_USAGE = AudioAttributes.USAGE_MEDIA
    const val PLAYBACK_CONTENT_TYPE = AudioAttributes.CONTENT_TYPE_SPEECH

    /** Voice never asks for audio focus (see the object doc). */
    const val REQUESTS_AUDIO_FOCUS = false

    /** Whether voice may start (record, capture, play) in audio mode [mode]. */
    fun mayUseVoice(mode: Int): Boolean = !isCallAudioMode(mode)

    /**
     * Output loss (headphones unplugged, Bluetooth gone, becoming-noisy):
     * voice output ends exactly when the music is stopped for it — the
     * playing clip (`voiceClipEnded {reason: output_lost}`) and every Talk
     * stream, queued frames flushed — so no voice jumps to the loudspeaker.
     */
    fun endsVoiceOutput(decision: RouteChangeTracker.Decision): Boolean = decision.stopOutput

    /**
     * Whether a clip may start or Talk frames be queued: not in a call, and
     * not while the music is held back for output loss ([outputHoldUntilNs]
     * from [RouteChangeTracker.outputHoldUntilNs]; frames are dropped and a
     * clip refused with `output_lost` meanwhile).
     */
    fun mayPlayVoice(mode: Int, nowNs: Long, outputHoldUntilNs: Long): Boolean =
        mayUseVoice(mode) && nowNs > outputHoldUntilNs

    /** Whether an input device of [type] is the phone's own microphone. */
    fun isBuiltInMic(type: Int): Boolean = type == AudioDeviceInfo.TYPE_BUILTIN_MIC

    /**
     * Platform calls voice code must never make (checked against the voice
     * sources by `VoicePolicyTest`): each would reroute or stop the music.
     */
    val FORBIDDEN_CALLS = listOf(
        "requestAudioFocus",
        "abandonAudioFocus",
        "startBluetoothSco",
        "setBluetoothScoOn",
        "setCommunicationDevice",
        "setSpeakerphoneOn",
        "setMode(",
        ".mode =",
        "MODE_IN_COMMUNICATION",
        "MODE_IN_CALL",
        "VOICE_COMMUNICATION",
        "AcousticEchoCanceler",
        "AUDIOFOCUS_GAIN",
    )
}
