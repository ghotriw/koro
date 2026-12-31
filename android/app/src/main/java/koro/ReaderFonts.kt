package koro

import android.content.Context
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.fonts.Font
import android.graphics.fonts.FontFamily as NativeFamily
import android.graphics.fonts.FontStyle as NativeStyle
import android.graphics.fonts.FontVariationAxis
import android.graphics.fonts.SystemFonts
import android.graphics.text.TextRunShaper
import androidx.compose.ui.text.font.AndroidFont
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontLoadingStrategy
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import java.nio.ByteBuffer

class ReaderFont(val name: String, val font: FontFamily, val weights: List<Weight>) {
    companion object {
        val available by lazy {
            discover(runCatching { SystemFonts.getAvailableFonts().toList() }.getOrDefault(emptyList()))
        }

        internal fun discover(fonts: List<Font>): List<ReaderFont> =
            fonts.mapNotNull { font -> runCatching { face(font) }.getOrNull() }
                .groupBy({ it.first }, { it.second })
                .mapNotNull { (name, faces) -> runCatching { family(name, faces) }.getOrNull() }
                .sortedBy { it.name }
                .ifEmpty { listOf(ReaderFont("Serif", FontFamily.Serif, listOf(Weight.Regular))) }

        val default get() = available.firstOrNull { it.name == "Noto Serif" }
            ?: available.firstOrNull { it.name == "Roboto" } ?: available.first()
    }
}

// Android exposes the faces, but their family names and variable weight ranges are in OpenType tables.
internal class FontInfo(private val data: ByteBuffer, index: Int) {
    private fun u16(at: Int) = data.getShort(at).toInt() and 0xffff
    private val start = if (data.getInt(0) == 0x74746366) data.getInt(12 + 4 * index) else 0

    private fun table(tag: Int): Int? {
        repeat(u16(start + 4)) {
            val record = start + 12 + it * 16
            if (data.getInt(record) == tag) return data.getInt(record + 8)
        }
        return null
    }

    fun name(id: Int = 16): String? {
        val base = table(0x6e616d65) ?: return null // name
        var best = 0
        var result: String? = null
        repeat(u16(base + 2)) {
            val row = base + 6 + 12 * it
            if (u16(row) != 0 && u16(row) != 3) return@repeat
            val rank = when (u16(row + 6)) {
                id -> 3
                1 -> if (id == 16) 1 else return@repeat
                else -> return@repeat
            } + if (u16(row + 4) == 0x409) 1 else 0
            if (rank > best) {
                val bytes = ByteArray(u16(row + 8))
                data.position(base + u16(base + 4) + u16(row + 10))
                data.get(bytes)
                result = String(bytes, Charsets.UTF_16BE).trim()
                best = rank
            }
        }
        return result?.takeIf { it.isNotBlank() }
    }

    fun isSerif(name: String): Boolean {
        val base = table(0x4f532f32) // OS/2
        if (base != null) {
            when (u16(base + 30) shr 8) { // sFamilyClass
                in 1..5, 7 -> return true
                8 -> return false
            }
            val panose = u16(base + 32)
            if (panose shr 8 == 2) { // Latin text, followed by the serif style
                when (panose and 0xff) {
                    in 2..10, 14, 15 -> return true
                    in 11..13 -> return false
                }
            }
        }
        return "serif" in name.lowercase() && "sans" !in name.lowercase()
    }

    // OS/2.usWidthClass expressed in the same percentages as the wdth axis.
    fun width(): Float {
        val base = table(0x4f532f32) ?: return 100f
        return when (u16(base + 6)) {
            1 -> 50f
            2 -> 62.5f
            3 -> 75f
            4 -> 87.5f
            6 -> 112.5f
            7 -> 125f
            8 -> 150f
            9 -> 200f
            else -> 100f
        }
    }

    private fun fixed(at: Int) = data.getInt(at) / 65536f

    // Android's style weight and the font's wght coordinate need not use the same scale.
    fun weights(italic: Boolean = false): Map<Int, Float>? {
        val base = table(0x66766172) ?: return null // fvar
        val axes = base + u16(base + 4)
        val count = u16(base + 8)
        val stride = u16(base + 10)
        val index = (0 until count).firstOrNull { data.getInt(axes + it * stride) == 0x77676874 } ?: return null
        val axis = axes + index * stride
        val range = fixed(axis + 4)..fixed(axis + 12)
        val named = mutableMapOf<Int, Float>()
        repeat(u16(base + 12)) {
            val row = axes + count * stride + it * u16(base + 14)
            val label = name(u16(row))?.lowercase()?.replace(" ", "")?.replace("-", "") ?: return@repeat
            val stem = label.removeSuffix("italic").removeSuffix("oblique")
            val slanted = stem != label
            val weight = when (stem) {
                "thin" -> 100
                "extralight", "ultralight" -> 200
                "light" -> 300
                "regular" -> 400
                "" -> if (slanted) 400 else return@repeat
                "medium" -> 500
                "semibold", "demibold" -> 600
                "bold" -> 700
                "extrabold", "ultrabold" -> 800
                "black", "heavy" -> 900
                else -> return@repeat
            }
            val value = fixed(row + 4 + index * 4)
            // A variable font can name both upright and italic instances.
            if (value in range && (slanted == italic || weight !in named)) named[weight] = value
        }
        if (400 in named && named.any { (weight, value) -> weight.toFloat() != value }) return named
        return (100..900 step 100).filter { it.toFloat() in range }.associateWith { it.toFloat() }
    }
}

private fun face(font: Font): Pair<String, Face>? {
    val info = FontInfo(font.buffer.duplicate(), font.ttcIndex)
    val name = info.name() ?: return null
    if (name.endsWith(" UI") || name.contains("Symbols") || name.contains("Emoji")) return null
    return name to Face(font, info, name)
}

private class Face(val font: Font, info: FontInfo, name: String) {
    val fallback = if (info.isSerif(name)) "serif" else "sans-serif"
    private val weights = info.weights(font.style.slant == NativeStyle.FONT_SLANT_ITALIC)
    val axes = font.axes.orEmpty().filter { it.tag != "wght" }.sortedBy { it.tag }
    val width = axes.find { it.tag == "wdth" }?.styleValue ?: info.width()
    val key = axes.joinToString { "${it.tag}=${it.styleValue}" }

    fun supports(weight: Int) = weights?.containsKey(weight) ?: (font.style.weight == weight)

    fun at(weight: Int): Font {
        if (weights == null) return font
        val settings = axes + FontVariationAxis("wght", weights.getValue(weight))
        return Font.Builder(font).setFontVariationSettings(settings.toTypedArray()).setWeight(weight).build()
    }
}

private val faceOrder = compareBy<Face>({ it.font.style.slant }, { kotlin.math.abs(it.width - 100f) }, { it.axes.size },
    { it.key }, { it.font.file?.path }, { it.font.ttcIndex })
    .thenComparator { a, b ->
        if (a.font.file == null) a.font.buffer.compareTo(b.font.buffer) else 0
    }

internal data class FaceId(val source: Int, val index: Int)

private val Font.faceId get() = FaceId(sourceIdentifier, ttcIndex)

private fun family(name: String, candidates: List<Face>): ReaderFont? {
    val ordered = candidates.sortedWith(faceOrder)
    val base = ordered.firstOrNull { it.font.style.slant == NativeStyle.FONT_SLANT_UPRIGHT && it.supports(400) }
        ?: return null
    val faces = ordered.filter { it.width == base.width }
    val regular = base.at(400)
    // A fallback glyph does not count as coverage by this font.
    val paint = Paint().apply {
        typeface = Typeface.CustomFallbackBuilder(NativeFamily.Builder(regular).build())
            .setSystemFallback(base.fallback).build()
    }
    val sample = "AaBbZz09.,?"
    val glyphs = TextRunShaper.shapeTextRun(sample, 0, sample.length, 0, sample.length, 0f, 0f, false, paint)
    if (glyphs.glyphCount() == 0) return null
    val expected = regular.faceId
    for (i in 0 until glyphs.glyphCount()) {
        if (glyphs.getGlyphId(i) == 0 || glyphs.getFont(i).faceId != expected) return null
    }

    val styles = faces.groupBy { it.font.style.slant }.values.flatMap { variants ->
        // Keep heavier faces for headings and strong spans even though body weights stop at Medium.
        (100..900 step 100).mapNotNull { value ->
            variants.firstOrNull { it.supports(value) }?.at(value)
        }
    }
    val builder = NativeFamily.Builder(styles.first())
    styles.drop(1).forEach { builder.addFont(it) }
    val native = builder.build()
    val upright = styles.filter { it.style.slant == NativeStyle.FONT_SLANT_UPRIGHT }
    val weights = Weight.entries.filter { weight -> upright.any { it.style.weight == weight.font.weight } }
    return ReaderFont(name, FontFamily(styles.map { ReaderFace(native, it.style, base.fallback) }), weights)
}

// A single Compose wrapper around a Typeface ignores weight and italic requests.
private class ReaderFace(family: NativeFamily, face: NativeStyle, fallback: String) :
    AndroidFont(FontLoadingStrategy.Blocking, Loader, FontVariation.Settings()) {
    override val weight = FontWeight(face.weight)
    override val style = if (face.slant == NativeStyle.FONT_SLANT_UPRIGHT) FontStyle.Normal else FontStyle.Italic
    val native = Typeface.CustomFallbackBuilder(family).setSystemFallback(fallback).setStyle(face).build()

    private object Loader : TypefaceLoader {
        override fun loadBlocking(context: Context, font: AndroidFont) = (font as ReaderFace).native
        override suspend fun awaitLoad(context: Context, font: AndroidFont) = loadBlocking(context, font)
    }
}
