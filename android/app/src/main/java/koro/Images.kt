package koro

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Rect
import android.util.LruCache
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** The image no larger than a width needs: a book can have one of 100 MB, which Android refuses to draw. */
fun decodeImage(path: String, width: Int): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(path, bounds)
    val (wide, high) = bounds.outWidth to bounds.outHeight
    if (wide <= 0 || high <= 0) return null
    var step = 1
    while (wide / (step * 2) >= width || maxOf(wide, high) / step > 4096 || wide.toLong() * high / step / step > 4_000_000) step *= 2
    return BitmapFactory.decodeFile(path, sampled(step))
}

/** Covers that were read, so that a tile that scrolls back has its own at once. The name of a file is never given to another cover. */
object Covers {
    private val images = object : LruCache<String, ImageBitmap>((Runtime.getRuntime().maxMemory() / 8 / 1024).toInt()) {
        override fun sizeOf(key: String, value: ImageBitmap) = value.width * value.height * 4 / 1024 + 1
    }

    fun known(path: String, width: Int): ImageBitmap? = images["$width $path"]

    suspend fun read(path: String, width: Int): ImageBitmap? = known(path, width)
        ?: withContext(Dispatchers.IO) { decodeImage(path, width)?.asImageBitmap() }?.also { images.put("$width $path", it) }
}

/** Keep the whole book jacket. Only thumbnails crop it to a square. */
fun makeBookCover(path: String): ByteArray? {
    val image = decodeImage(path, COVER) ?: return null
    val scale = minOf(1f, COVER.toFloat() / image.width, 900f / image.height)
    val width = (image.width * scale).roundToInt().coerceAtLeast(1)
    val height = (image.height * scale).roundToInt().coerceAtLeast(1)
    val bytes = ByteArrayOutputStream()
    if (!Bitmap.createScaledBitmap(image, width, height, true).compress(Bitmap.CompressFormat.JPEG, 85, bytes)) return null
    return bytes.toByteArray()
}

/** A cover of the library: a square of 600 pixels from the middle of the image, as a JPEG. */
fun makeCover(path: String): ByteArray? {
    val square = decodeMiddle(path) ?: return null
    val bytes = ByteArrayOutputStream()
    Bitmap.createScaledBitmap(square, COVER, COVER, true).compress(Bitmap.CompressFormat.JPEG, 70, bytes)
    return bytes.toByteArray()
}

/** Only the square is decoded, however wide or high the rest is. */
private fun decodeMiddle(path: String): Bitmap? {
    try {
        val decoder = BitmapRegionDecoder.newInstance(path)
        try {
            val area = middle(decoder.width, decoder.height)
            var step = 1
            while (area.width() / (step * 2) >= COVER) step *= 2
            decoder.decodeRegion(area, sampled(step))?.let { return it }
        } finally {
            decoder.recycle()
        }
    } catch (_: IOException) {
        // A format without regions, such as GIF.
    }
    val whole = decodeImage(path, COVER) ?: return null
    val area = middle(whole.width, whole.height)
    return Bitmap.createBitmap(whole, area.left, area.top, area.width(), area.height())
}

private fun middle(width: Int, height: Int): Rect {
    val side = minOf(width, height)
    val (left, top) = (width - side) / 2 to (height - side) / 2
    return Rect(left, top, left + side, top + side)
}

private fun sampled(step: Int) = BitmapFactory.Options().apply { inSampleSize = step }

private const val COVER = 600
