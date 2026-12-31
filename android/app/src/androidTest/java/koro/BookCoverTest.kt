package koro

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test

class BookCoverTest {
    @Test fun bookCoverKeepsItsAspectRatio() {
        val file = File.createTempFile("cover", ".png", InstrumentationRegistry.getInstrumentation().targetContext.cacheDir)
        try {
            val original = Bitmap.createBitmap(800, 1000, Bitmap.Config.ARGB_8888)
            file.outputStream().use { original.compress(Bitmap.CompressFormat.PNG, 100, it) }
            val bytes = checkNotNull(makeBookCover(file.path))
            val saved = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            assertEquals(600, saved.width)
            assertEquals(750, saved.height)
        } finally {
            file.delete()
        }
    }
}
