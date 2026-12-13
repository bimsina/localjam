package dev.bimsina.localjam_audio

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * The Talk writer's lifecycle. In JVM unit tests `AudioTrack.getMinBufferSize`
 * answers 0, so the writer's track creation throws at once: a writer that
 * dies as fast as a thread can start.
 */
internal class VoicePlayoutTest {
    private fun VoicePlayout.awaitStopped(timeoutMs: Long = 1_000): Boolean {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000L
        while (stats()["playoutRunning"] == true) {
            if (System.nanoTime() > deadline) return false
            Thread.sleep(0, 200_000)
        }
        return true
    }

    @Test
    fun aWriterThatDiesAtOnce_isNeverLeftRunning_soTheNextFramesRestartIt() {
        // A writer that crashed before its starter recorded it as THE writer
        // used to leave `running` set with no thread: every later schedule
        // then saw "running" and Talk playout was dead for good.
        repeat(300) { i ->
            val p = VoicePlayout()
            p.schedule(1, longArrayOf(1_000_000_000L), listOf(ShortArray(320)))
            assertEquals(true, p.awaitStopped(), "iteration $i: writer gone but still 'running'")
        }
    }
}
