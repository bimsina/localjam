package dev.bimsina.localjam_audio

import android.Manifest
import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File

private const val TAG = "LocaljamVoice"

/**
 * The voice layer of the Android plugin: voice-message recording, clip
 * playback over the music, live capture and scheduled playout for Talk.
 * Everything here obeys [VoiceAudioPolicy] — no audio focus, built-in mic,
 * normal mode, media usage — so the synced music never stops, moves or
 * changes route because of voice. The music duck (`setMusicDucked`) is the
 * plugin's ([MusicDuck]), not this class's: it is a volume on the music track.
 *
 * Method calls run serialized on their own thread (`localjam_audio-voice`),
 * never on the music's handler thread, so a voice call can never delay a
 * `playAt` or a `positionUs`, and vice versa. Capture frames go out on the
 * `localjam_audio/voice_capture` event channel (this class is its handler):
 * `{session, seq, t, pcm}` per 20 ms frame, `{session, end: true, reason?}`
 * once when a capture ends.
 *
 * RECORD_AUDIO belongs in the embedding APP's manifest (the plugin's merged
 * manifest does not declare it, so other embedders do not inherit a mic
 * permission); without it recording and capture fail with
 * `permission_denied`.
 */
internal class VoiceEngine(
    private val context: Context,
    private val audioManager: AudioManager?,
    private val mainHandler: Handler,
    private val emit: (Map<String, Any>) -> Unit,
) : EventChannel.StreamHandler {
    companion object {
        /** Channel methods this class answers. */
        val METHODS = setOf(
            "canRecordVoice",
            "canPlayVoice",
            "startVoiceRecording",
            "stopVoiceRecording",
            "cancelVoiceRecording",
            "playVoiceClip",
            "stopVoiceClip",
            "startVoiceCapture",
            "stopVoiceCapture",
            "scheduleVoiceFrames",
            "stopVoiceStream",
            "debugSetVoiceCaptureSource",
        )

        const val PERMISSION_MESSAGE =
            "RECORD_AUDIO is not granted. The app (not the plugin) must declare " +
                "<uses-permission android:name=\"android.permission.RECORD_AUDIO\"/> " +
                "in its AndroidManifest.xml and request it at runtime before recording."

        private val RECORD_RATES = intArrayOf(VoicePcm.RECORD_RATE, 48_000, 44_100, 16_000)
        private val CAPTURE_RATES = intArrayOf(VoicePcm.CAPTURE_RATE, 48_000, 44_100)
    }

    private val thread = HandlerThread("localjam_audio-voice").also { it.start() }
    private val handler = Handler(thread.looper)

    // ---- voice-thread state
    private var recorder: VoiceRecorder? = null
    private var capture: VoiceCapture? = null
    private var captureSession = 0
    private val clips = VoiceClipPlayer(emit)
    private val playout = VoicePlayout()
    private var injected: WavPcm? = null
    private var injectedPath: String? = null
    private var recordingCallback: AudioManager.AudioRecordingCallback? = null

    /** The last finished capture's / recording's stats (debug: measured after stop). */
    @Volatile private var lastCaptureStats: Map<String, Any> = emptyMap()
    @Volatile private var lastRecordingStats: Map<String, Any> = emptyMap()

    /**
     * Until when (ns) voice output is held back for output loss — the
     * music's own hold ([RouteChangeTracker.outputHoldUntilNs]), published
     * by the plugin; Long.MIN_VALUE = not held. Any thread.
     */
    @Volatile private var outputHoldUntilNs = Long.MIN_VALUE

    /** Sessions of the open mic sources (silencing detection); voice thread. */
    private val micSessions = HashMap<Int, (String) -> Unit>()

    // ---- main-thread state
    private var frameSink: EventChannel.EventSink? = null

    // ------------------------------------------------------------- dispatch

    fun handle(call: MethodCall, result: Result) {
        handler.post {
            try {
                val value: Any? = when (call.method) {
                    "canRecordVoice" -> canRecord()
                    "canPlayVoice" -> true
                    "startVoiceRecording" -> startRecording(call)
                    "stopVoiceRecording" -> stopRecording()
                    "cancelVoiceRecording" -> cancelRecording()
                    "playVoiceClip" -> playClip(call)
                    "stopVoiceClip" -> clips.stop()
                    "startVoiceCapture" -> startCapture()
                    "stopVoiceCapture" -> stopCapture(call.argument<Number>("session")?.toInt())
                    "scheduleVoiceFrames" -> scheduleFrames(call)
                    "stopVoiceStream" -> stopStream(call)
                    "debugSetVoiceCaptureSource" -> setDebugSource(call)
                    else -> throw VoiceError("internal", "not a voice method: ${call.method}")
                }
                val reply = if (value == Unit) null else value
                mainHandler.post { result.success(reply) }
            } catch (e: VoiceError) {
                mainHandler.post { result.error(e.code, e.message, null) }
            } catch (e: Throwable) {
                Log.e(TAG, "voice call '${call.method}' failed", e)
                mainHandler.post { result.error("internal", "${call.method} failed: $e", null) }
            }
        }
    }

    /** Debug numbers for measurement (`debugVoiceStats`); any thread. */
    fun stats(): Map<String, Any> {
        val out = HashMap<String, Any>()
        out.putAll(playout.stats())
        out.putAll(recorder?.stats() ?: lastRecordingStats)
        out.putAll(capture?.stats() ?: lastCaptureStats)
        out["clipPlaying"] = clips.isPlaying
        out["injectedSource"] = injectedPath ?: ""
        return out
    }

    // -------------------------------------------------------------- helpers

    private fun canRecord(): Boolean =
        context.packageManager.hasSystemFeature(PackageManager.FEATURE_MICROPHONE)

    private fun hasMicPermission(): Boolean =
        context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun mode(): Int = try {
        audioManager?.mode ?: AudioManager.MODE_NORMAL
    } catch (_: Throwable) {
        AudioManager.MODE_NORMAL
    }

    /** The mic, or the debug WAV when one is set. */
    private fun openSource(rates: IntArray, preferredRate: Int?): VoicePcmSource {
        injected?.let { return WavSource(it, preferredRate ?: rates[0]) }
        if (!hasMicPermission()) throw VoiceError("permission_denied", PERMISSION_MESSAGE)
        val ordered = if (preferredRate == null) rates else intArrayOf(preferredRate) + rates.filter { it != preferredRate }
        return MicSource.open(audioManager, ordered)
    }

    private fun mayPlay(): Boolean =
        VoiceAudioPolicy.mayPlayVoice(mode(), System.nanoTime(), outputHoldUntilNs)

    private fun requireNoCall() {
        if (!VoiceAudioPolicy.mayUseVoice(mode())) {
            throw VoiceError("in_call", "a call owns the audio path (mode ${mode()})")
        }
    }

    private fun micBusy(): Boolean =
        recorder?.finished == false || capture != null

    // ------------------------------------------------------------- recording

    private fun startRecording(call: MethodCall) {
        val path = call.argument<String>("path")
        val maxMs = call.argument<Number>("maxDurationMs")?.toLong() ?: 120_000L
        if (path.isNullOrEmpty() || maxMs <= 0) {
            throw VoiceError("bad_args", "startVoiceRecording requires {path, maxDurationMs > 0}")
        }
        if (micBusy()) throw VoiceError("busy", "the microphone is already recording or capturing")
        requireNoCall()
        // A finished recording nobody collected: its file stays where it is.
        recorder = null
        lateinit var rec: VoiceRecorder
        rec = VoiceRecorder(
            path = path,
            openSource = { rate -> openSource(RECORD_RATES, rate).also { watchMic(it) { r -> rec.interrupt(r) } } },
            maxDurationUs = maxMs * 1000,
            onLevel = { level -> emit(AudioEvents.voiceRecordingLevel(level)) },
            onLimit = { emit(AudioEvents.voiceRecordingLimitReached()) },
            onInterrupted = { reason -> emit(AudioEvents.voiceCaptureInterrupted(reason, recording = true)) },
        )
        rec.start()
        recorder = rec
    }

    private fun stopRecording(): Map<String, Any>? {
        val rec = recorder ?: return null
        recorder = null
        val result = rec.stop()
        lastRecordingStats = rec.stats()
        unwatchAllMicsIfIdle()
        return result?.toMap()
    }

    private fun cancelRecording() {
        val rec = recorder ?: return
        recorder = null
        rec.cancel()
        unwatchAllMicsIfIdle()
    }

    // ---------------------------------------------------------------- clips

    private fun playClip(call: MethodCall) {
        val clipId = call.argument<String>("clipId")
        val path = call.argument<String>("path")
        val bytes = call.argument<ByteArray>("bytes")
        if (clipId == null || (path == null) == (bytes == null)) {
            throw VoiceError("bad_args", "playVoiceClip requires {clipId} and exactly one of {path, bytes}")
        }
        if (path != null && !File(path).isFile) throw VoiceError("clip_failed", "no file at $path")
        requireNoCall()
        if (!mayPlay()) {
            throw VoiceError("output_lost", "the output device is going away; voice waits for the reroute")
        }
        clips.play(clipId, path, bytes)
    }

    // -------------------------------------------------------------- capture

    private fun startCapture(): Int {
        if (micBusy()) throw VoiceError("busy", "the microphone is already recording or capturing")
        requireNoCall()
        val session = ++captureSession
        val source = openSource(CAPTURE_RATES, null)
        lateinit var cap: VoiceCapture
        cap = VoiceCapture(
            source,
            onFrame = { seq, us, pcm ->
                val frame = mapOf("session" to session, "seq" to seq, "t" to us, "pcm" to pcm)
                mainHandler.post { frameSink?.success(frame) }
            },
            onEnded = { reason -> captureEnded(session, cap, reason) },
        )
        watchMic(source) { r -> cap.interrupt(r) }
        cap.start()
        capture = cap
        return session
    }

    /** Stops the capture ([session] null = whichever runs). */
    private fun stopCapture(session: Int?) {
        val cap = capture ?: return
        if (session != null && session != captureSession) return
        capture = null
        cap.stop() // joins; captureEnded sends the end marker
        lastCaptureStats = cap.stats()
        unwatchAllMicsIfIdle()
    }

    /** Capture thread: tell Dart the session is over (and why, if the OS ended it). */
    private fun captureEnded(session: Int, cap: VoiceCapture, reason: String?) {
        val end = HashMap<String, Any>()
        end["session"] = session
        end["end"] = true
        if (reason != null) end["reason"] = reason
        mainHandler.post { frameSink?.success(end) }
        if (reason != null) emit(AudioEvents.voiceCaptureInterrupted(reason, recording = false))
        handler.post {
            lastCaptureStats = cap.stats()
            if (capture === cap) capture = null
            unwatchAllMicsIfIdle()
        }
    }

    // --------------------------------------------------------------- playout

    private fun scheduleFrames(call: MethodCall) {
        val streamId = call.argument<Number>("streamId")?.toInt()
        val times = call.argument<Any>("playAtUs")
        val pcm = call.argument<List<*>>("pcm")
        val timesUs: LongArray = when (times) {
            is LongArray -> times
            is IntArray -> LongArray(times.size) { times[it].toLong() }
            is List<*> -> LongArray(times.size) { (times[it] as Number).toLong() }
            else -> throw VoiceError("bad_args", "scheduleVoiceFrames requires {streamId, playAtUs, pcm}")
        }
        if (streamId == null || pcm == null || pcm.size != timesUs.size) {
            throw VoiceError("bad_args", "scheduleVoiceFrames requires {streamId, playAtUs, pcm} of equal length")
        }
        // A call owns the audio, or the output is going away: Talk playout
        // stays silent (no error per frame batch).
        if (!mayPlay()) return
        if (timesUs.isEmpty()) {
            playout.warmUp() // no frames: start the track ahead of a burst
            return
        }
        val samples = pcm.map {
            val bytes = it as? ByteArray ?: throw VoiceError("bad_args", "pcm entries must be bytes")
            VoicePcm.samplesOf(bytes)
        }
        playout.schedule(streamId, LongArray(timesUs.size) { timesUs[it] * 1000 }, samples)
    }

    private fun stopStream(call: MethodCall) {
        val streamId = call.argument<Number>("streamId")?.toInt()
            ?: throw VoiceError("bad_args", "stopVoiceStream requires {streamId}")
        playout.stopStream(streamId)
    }

    // ----------------------------------------------------------------- debug

    private fun setDebugSource(call: MethodCall) {
        if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) {
            throw VoiceError("debug_only", "debugSetVoiceCaptureSource works in debug builds only")
        }
        val path = call.argument<String>("path")
        if (path == null) {
            injected = null
            injectedPath = null
            return
        }
        val wav = try {
            WavPcm.parse(File(path).readBytes())
        } catch (e: Throwable) {
            throw VoiceError("bad_args", "cannot use $path as a capture source: ${e.message}")
        }
        injected = wav
        injectedPath = path
        Log.i(TAG, "debug capture source: $path (${wav.sampleRate} Hz, ${wav.durationUs} us)")
    }

    // -------------------------------------------------- silencing detection

    /**
     * API 29+: the OS silences an app's capture when another app (a call,
     * the assistant) takes the mic or the app loses the foreground; the
     * AudioRecord keeps returning zeros. Watch our sessions and end the
     * consumer with `silenced` instead of recording silence.
     */
    private fun watchMic(source: VoicePcmSource, onSilenced: (String) -> Unit) {
        val session = source.audioSessionId ?: return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val am = audioManager ?: return
        micSessions[session] = onSilenced
        if (recordingCallback != null) return
        val cb = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
                runGuarded({ checkSilenced(configs) }) { t -> Log.w(TAG, "recording callback failed", t) }
            }
        }
        try {
            am.registerAudioRecordingCallback(cb, handler)
            recordingCallback = cb
        } catch (e: Throwable) {
            Log.w(TAG, "recording callback unavailable", e)
        }
    }

    private fun checkSilenced(configs: List<AudioRecordingConfiguration>) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        for (config in configs) {
            val onSilenced = micSessions[config.clientAudioSessionId] ?: continue
            if (config.isClientSilenced) {
                Log.i(TAG, "capture silenced by the OS (session ${config.clientAudioSessionId})")
                micSessions.remove(config.clientAudioSessionId)
                onSilenced("silenced")
            }
        }
    }

    private fun unwatchAllMicsIfIdle() {
        if (micBusy()) return
        micSessions.clear()
        val cb = recordingCallback ?: return
        recordingCallback = null
        try {
            audioManager?.unregisterAudioRecordingCallback(cb)
        } catch (_: Throwable) {
        }
    }

    // ------------------------------------------------------------ lifecycle

    /**
     * The audio mode changed (the plugin's mode listener, API 31+). A call
     * ends every voice consumer: mic users with `call`, the clip with
     * `interrupted`, Talk playout silently.
     */
    fun onAudioModeChanged(mode: Int) {
        if (VoiceAudioPolicy.mayUseVoice(mode)) return
        handler.post {
            recorder?.interrupt("call")
            capture?.interrupt("call")
            clips.stop(VoiceClipPlayer.REASON_INTERRUPTED)
            playout.stopAll()
        }
    }

    /**
     * The plugin stopped the music because its output went away
     * ([VoiceAudioPolicy.endsVoiceOutput]): at the same moment, Talk playout
     * is flushed (on the caller's thread, not queued behind a voice call) and the
     * clip ends with `output_lost`; until [holdUntilNs] nothing voice plays.
     */
    fun onOutputLost(holdUntilNs: Long) {
        outputHoldUntilNs = holdUntilNs
        playout.stopAllNow()
        handler.postAtFrontOfQueue {
            clips.stop(VoiceClipPlayer.REASON_OUTPUT_LOST)
            playout.stopAll()
        }
    }

    /** The music's output-loss hold changed (the reroute arrived and ended it). */
    fun setOutputHold(holdUntilNs: Long) {
        outputHoldUntilNs = holdUntilNs
    }

    /**
     * `dispose`: every voice consumer stops — the recording is cancelled
     * (its file deleted), capture ends, the clip stops, Talk streams drop.
     * The debug source stays (it is a test fixture, like the latency override).
     */
    fun release() {
        handler.post { releaseNow() }
    }

    private fun releaseNow() {
        recorder?.cancel()
        recorder = null
        val cap = capture
        capture = null
        cap?.stop()
        clips.stop(VoiceClipPlayer.REASON_STOPPED)
        playout.stopAll()
        playout.resetStats()
        lastCaptureStats = emptyMap()
        lastRecordingStats = emptyMap()
        unwatchAllMicsIfIdle()
    }

    /** Engine detached: release, then end the thread. */
    fun detach() {
        handler.post {
            releaseNow()
            thread.quitSafely()
        }
        mainHandler.post { frameSink = null }
    }

    // --------------------------------------------------- frames event channel

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        frameSink = events
    }

    override fun onCancel(arguments: Any?) {
        frameSink = null
        // Nobody consumes frames any more: stop the mic.
        handler.post { stopCapture(null) }
    }
}
