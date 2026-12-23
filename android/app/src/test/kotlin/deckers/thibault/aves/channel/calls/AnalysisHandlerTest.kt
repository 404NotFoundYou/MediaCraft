package deckers.thibault.aves.channel.calls

import androidx.work.WorkInfo
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class AnalysisHandlerTest {
    @Test
    fun racingRequestCannotReplaceTheSelectionBeforeTheFirstWorkerReadsIt() {
        val executor = Executors.newFixedThreadPool(2)
        val staged = CountDownLatch(1)
        val release = CountDownLatch(1)
        val competing = CountDownLatch(1)
        var busy = false
        var selection: Pair<List<Int>, Boolean>? = null
        try {
            val first = executor.submit<Boolean> {
                AnalysisQueue.enqueueIfIdle({ busy }) {
                    selection = listOf(1, 2) to true
                    staged.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    busy = true
                    true
                }
            }
            assertTrue(staged.await(5, TimeUnit.SECONDS))
            val second = executor.submit<Boolean> {
                competing.countDown()
                AnalysisQueue.enqueueIfIdle({ busy }) {
                    selection = listOf(3) to false
                    true
                }
            }
            assertTrue(competing.await(5, TimeUnit.SECONDS))
            release.countDown()
            assertTrue(first.get(5, TimeUnit.SECONDS))
            assertFalse(second.get(5, TimeUnit.SECONDS))
            assertEquals(listOf(1, 2) to true, selection)
            assertFalse(AnalysisQueue.enqueueIfIdle({ false }) { false }, "KEEP rejection must reach the caller")
        } finally {
            release.countDown()
            executor.shutdownNow()
        }
    }

    @Test
    fun onlySuccessfulWorkNotifiesOnceEvenAfterObserverReactivation() {
        val completion = AnalysisCompletion()
        val id = UUID.randomUUID()
        assertFalse(completion.shouldNotify(UUID.randomUUID(), WorkInfo.State.FAILED))
        assertFalse(completion.shouldNotify(UUID.randomUUID(), WorkInfo.State.CANCELLED))
        assertFalse(completion.shouldNotify(id, WorkInfo.State.RUNNING))
        assertTrue(completion.shouldNotify(id, WorkInfo.State.SUCCEEDED))
        assertFalse(completion.shouldNotify(id, WorkInfo.State.SUCCEEDED))
        assertTrue(completion.shouldNotify(UUID.randomUUID(), WorkInfo.State.SUCCEEDED))
    }
}
