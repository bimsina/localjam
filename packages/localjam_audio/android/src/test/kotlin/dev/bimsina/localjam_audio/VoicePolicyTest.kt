package dev.bimsina.localjam_audio

import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaRecorder
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * THE HARD RULE of the voice layer: the synced music never stops, moves,
 * re-anchors or changes route because of voice. These tests pin the policy
 * values, the duck contract, and — by reading the sources — that no voice
 * code path requests audio focus, changes the audio mode, starts Bluetooth
 * SCO or sets a communication device.
 */
internal class VoicePolicyTest {
    // --------------------------------------------------------------- policy

    @Test
    fun capture_isTheBuiltInMicSource_neverTheCallPath() {
        assertEquals(MediaRecorder.AudioSource.MIC, VoiceAudioPolicy.CAPTURE_SOURCE)
        assertTrue(VoiceAudioPolicy.CAPTURE_SOURCE != MediaRecorder.AudioSource.VOICE_COMMUNICATION)
        assertTrue(VoiceAudioPolicy.CAPTURE_SOURCE != MediaRecorder.AudioSource.VOICE_CALL)
        assertTrue(VoiceAudioPolicy.isBuiltInMic(AudioDeviceInfo.TYPE_BUILTIN_MIC))
        assertFalse(VoiceAudioPolicy.isBuiltInMic(AudioDeviceInfo.TYPE_BLUETOOTH_SCO))
        assertFalse(VoiceAudioPolicy.isBuiltInMic(AudioDeviceInfo.TYPE_WIRED_HEADSET))
        assertFalse(VoiceAudioPolicy.isBuiltInMic(AudioDeviceInfo.TYPE_BLE_HEADSET))
    }

    @Test
    fun playback_usesTheMediaUsage_soItFollowsTheMusicsRoute() {
        assertEquals(AudioAttributes.USAGE_MEDIA, VoiceAudioPolicy.PLAYBACK_USAGE)
        assertEquals(AudioAttributes.CONTENT_TYPE_SPEECH, VoiceAudioPolicy.PLAYBACK_CONTENT_TYPE)
    }

    @Test
    fun voice_neverRequestsAudioFocus() {
        assertFalse(VoiceAudioPolicy.REQUESTS_AUDIO_FOCUS)
    }

    @Test
    fun voice_isRefusedWhileACallOwnsAudio_andAllowedInNormalMode() {
        assertTrue(VoiceAudioPolicy.mayUseVoice(AudioManager.MODE_NORMAL))
        for (mode in listOf(
            AudioManager.MODE_RINGTONE,
            AudioManager.MODE_IN_CALL,
            AudioManager.MODE_IN_COMMUNICATION,
            AudioManager.MODE_CALL_SCREENING,
        )) {
            assertFalse(VoiceAudioPolicy.mayUseVoice(mode), "mode $mode")
        }
    }

    // ---------------------------------------------------------- output loss

    @Test
    fun outputLoss_endsVoiceWhenTheMusicStops_andHoldsItExactlyAsLongAsPlayAt() {
        val speaker = RouteDevice(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, "Phone", "")
        val wired = RouteDevice(AudioDeviceInfo.TYPE_WIRED_HEADPHONES, "", "")
        val buds = RouteDevice(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, "Buds", "AA:BB:CC:DD:EE:01")
        val normal = AudioManager.MODE_NORMAL
        val t = RouteChangeTracker()

        /** Voice may play exactly when a playAt would not be held back. */
        fun assertVoiceHeldAsMusic(nowNs: Long) {
            assertEquals(
                t.playbackHold(nowNs) == null,
                VoiceAudioPolicy.mayPlayVoice(normal, nowNs, t.outputHoldUntilNs()),
                "at $nowNs ns",
            )
        }

        // Headphones on: voice plays.
        t.observe(wired)
        assertVoiceHeldAsMusic(0)
        // Unplugged: becoming-noisy stops the music, so voice ends with it...
        val noisy = t.onBecomingNoisy(1_000_000_000L, wired.id, speaker.id)
        assertTrue(noisy.stopOutput)
        assertTrue(VoiceAudioPolicy.endsVoiceOutput(noisy))
        // ...and stays off while playAt is held (nothing on the speaker)...
        for (ms in listOf(1_000L, 1_500L, 2_999L, 3_000L, 3_500L)) assertVoiceHeldAsMusic(ms * 1_000_000L)
        assertFalse(VoiceAudioPolicy.mayPlayVoice(normal, 1_500_000_000L, t.outputHoldUntilNs()))
        // ...until the reroute (the removal) ends the hold: then frames may play.
        val removed = t.onDevicesRemoved(1_800_000_000L, listOf(wired), speaker)
        assertFalse(VoiceAudioPolicy.endsVoiceOutput(removed)) // already ended
        assertVoiceHeldAsMusic(1_800_000_000L)
        assertTrue(VoiceAudioPolicy.mayPlayVoice(normal, 1_800_000_000L, t.outputHoldUntilNs()))

        // Bluetooth gone without a noisy: the removal itself ends voice.
        t.observe(buds)
        val gone = t.onDevicesRemoved(10_000_000_000L, listOf(buds), speaker)
        assertTrue(gone.stopOutput)
        assertTrue(VoiceAudioPolicy.endsVoiceOutput(gone))
        assertVoiceHeldAsMusic(10_000_000_000L)

        // Earbuds leaving while media is on the phone's speaker: nothing ends.
        t.observe(speaker)
        val quiet = t.onDevicesRemoved(20_000_000_000L, listOf(buds), speaker)
        assertFalse(VoiceAudioPolicy.endsVoiceOutput(quiet))
        // A device arriving never ends voice.
        assertFalse(VoiceAudioPolicy.endsVoiceOutput(t.onDevicesAdded(buds)))

        // A call still wins over everything.
        assertFalse(VoiceAudioPolicy.mayPlayVoice(AudioManager.MODE_IN_CALL, 0, Long.MIN_VALUE))
    }

    @Test
    fun outputLoss_endsTheClipWithItsOwnReason() {
        assertEquals("output_lost", VoiceClipPlayer.REASON_OUTPUT_LOST)
        assertEquals(
            mapOf("type" to "voiceClipEnded", "clipId" to "c1", "reason" to "output_lost"),
            AudioEvents.voiceClipEnded("c1", VoiceClipPlayer.REASON_OUTPUT_LOST),
        )
    }

    // ----------------------------------------------------------------- duck

    @Test
    fun duck_rampsTo25PercentIn150ms_andBack() {
        val d = MusicDuck()
        val t0 = 1_000_000_000L
        assertEquals(1f, d.gainAt(t0))
        d.setDucked(true, t0)
        assertEquals(1f, d.gainAt(t0))
        assertEquals(0.625f, d.gainAt(t0 + 75_000_000L), 1e-4f)
        assertTrue(d.isRamping(t0 + 149_000_000L))
        assertEquals(0.25f, d.gainAt(t0 + 150_000_000L))
        assertFalse(d.isRamping(t0 + 150_000_000L))
        assertEquals(0.25f, d.gainAt(t0 + 10_000_000_000L))
        d.setDucked(false, t0 + 1_000_000_000L)
        assertEquals(0.625f, d.gainAt(t0 + 1_075_000_000L), 1e-4f)
        assertEquals(1f, d.gainAt(t0 + 1_150_000_000L))
    }

    @Test
    fun duck_neverReachesSilence_soItIsNeverAPause() {
        val d = MusicDuck()
        d.setDucked(true, 0)
        for (t in 0L..300_000_000L step 1_000_000L) assertTrue(d.gainAt(t) >= 0.25f)
    }

    @Test
    fun duck_toggledMidRamp_continuesFromWhereItWas() {
        val d = MusicDuck()
        d.setDucked(true, 0)
        val mid = d.gainAt(50_000_000L) // 0.75
        d.setDucked(false, 50_000_000L)
        assertEquals(mid, d.gainAt(50_000_000L))
        assertEquals((mid + 1f) / 2, d.gainAt(125_000_000L), 1e-4f)
        assertEquals(1f, d.gainAt(200_000_000L))
    }

    @Test
    fun duck_isIdempotent_aRepeatedCallDoesNotRestartTheRamp() {
        val d = MusicDuck()
        d.setDucked(true, 0)
        d.setDucked(true, 140_000_000L)
        assertEquals(0.25f, d.gainAt(150_000_000L))
    }

    @Test
    fun duck_composesWithTheFocusDuck_byMultiplying() {
        val focus = 0.2f
        assertEquals(1f, MusicDuck.musicVolume(false, focus, 1f))
        assertEquals(0.2f, MusicDuck.musicVolume(true, focus, 1f))
        assertEquals(0.25f, MusicDuck.musicVolume(false, focus, 0.25f))
        assertEquals(0.05f, MusicDuck.musicVolume(true, focus, 0.25f), 1e-6f)
    }

    @Test
    fun duck_leavesTheFocusPolicyAlone() {
        // The voice duck has no path into AudioFocusPolicy: a focus duck that
        // is on stays on (and off stays off) whatever the voice duck does.
        val policy = AudioFocusPolicy()
        policy.onPlayRequested(policy.beginPlay(), false, FocusRequestResult.GRANTED)
        policy.onFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK, false)
        val d = MusicDuck()
        d.setDucked(true, 0)
        d.setDucked(false, 1_000_000_000L)
        d.reset()
        assertTrue(policy.ducked)
        assertTrue(policy.focusHeld)
        assertFalse(policy.isInterrupted)
    }

    // ---------------------------------------------------------- source scan

    private val sourceDir = File("src/main/kotlin/dev/bimsina/localjam_audio")

    /** The voice layer's sources: every file whose name starts with Voice or MusicDuck. */
    private fun voiceSources(): List<File> {
        val files = sourceDir.listFiles()!!.filter {
            it.name.endsWith(".kt") && (it.name.startsWith("Voice") || it.name.startsWith("MusicDuck"))
        }
        assertTrue(files.any { it.name == "VoiceEngine.kt" }, "voice sources not found in $sourceDir")
        return files.filter { it.name != "VoiceAudioPolicy.kt" } // it lists the forbidden names
    }

    /** Kotlin source with comments and string literals removed. */
    private fun code(file: File): String = file.readText()
        .replace(Regex("/\\*.*?\\*/", RegexOption.DOT_MATCHES_ALL), " ")
        .replace(Regex("//[^\n]*"), " ")
        .replace(Regex("\"(\\\\.|[^\"\\\\])*\""), "\"\"")

    @Test
    fun voiceSources_neverRequestFocus_changeTheMode_orStartSco() {
        for (file in voiceSources()) {
            val text = code(file)
            for (call in VoiceAudioPolicy.FORBIDDEN_CALLS) {
                assertFalse(text.contains(call), "${file.name} uses `$call`")
            }
        }
    }

    @Test
    fun voiceSources_neverTouchTheFocusPolicy_orTheMusicSchedule() {
        for (file in voiceSources()) {
            val text = code(file)
            for (name in listOf("AudioFocusPolicy", "PlaybackSupervisor", "playAt", "focusPolicy")) {
                assertFalse(text.contains(name), "${file.name} references `$name`")
            }
        }
    }

    @Test
    fun voiceSources_captureOnlyThroughThePolicySource() {
        for (file in voiceSources()) {
            val text = code(file)
            if (!text.contains("AudioRecord")) continue
            assertFalse(
                Regex("MediaRecorder\\.AudioSource\\.(?!MIC\\b)").containsMatchIn(text),
                "${file.name} opens an audio source other than MIC"
            )
        }
    }

    @Test
    fun thePlugin_requestsFocusInExactlyOnePlace_theMusicPlayAt() {
        val plugin = code(File(sourceDir, "LocaljamAudioPlugin.kt"))
        // The API 26+ and the legacy branch of the one music request...
        assertEquals(2, Regex("requestAudioFocus\\(").findAll(plugin).count())
        // ...inside requestFocus(), whose only caller is playAt's negotiation.
        assertEquals(2, Regex("\\brequestFocus\\(\\)").findAll(plugin).count())
        assertTrue(Regex("negotiateFocusForPlay\\(ticket\\)").containsMatchIn(plugin))
        for (call in listOf("startBluetoothSco", "setCommunicationDevice", "setMode(", "setSpeakerphoneOn")) {
            assertFalse(plugin.contains(call), "the plugin uses `$call`")
        }
    }
}
