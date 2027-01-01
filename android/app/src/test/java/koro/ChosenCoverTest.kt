package koro

import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test

class ChosenCoverTest {
    @Test fun thePreviewAndSaveShareOnePicture() = runBlocking<Unit> {
        var count = 0
        val ready = CompletableDeferred<Unit>()
        val cover = ChosenCover { count++; ready.await(); byteArrayOf(1) }
        val preview = async { cover.bytes() }
        val save = async { cover.bytes() }
        yield()
        ready.complete(Unit)
        assertSame(preview.await(), save.await())
        assertEquals(1, count)
    }

    @Test fun saveGoesOnWhenThePreviewIsGone() = runBlocking<Unit> {
        var count = 0
        val never = CompletableDeferred<Unit>()
        val cover = ChosenCover { if (count++ == 0) never.await(); byteArrayOf(1) }
        val preview = async { cover.bytes() }
        yield()
        val save = async { cover.bytes() }
        yield()
        preview.cancelAndJoin()
        assertEquals(1, save.await().size)
    }

    @Test fun aFailureIsTriedAgain() = runBlocking<Unit> {
        var count = 0
        val cover = ChosenCover { if (count++ == 0) null else byteArrayOf(1) }
        assertThrows(IOException::class.java) { runBlocking { cover.bytes() } }
        assertEquals(1, cover.bytes().size)
    }
}
