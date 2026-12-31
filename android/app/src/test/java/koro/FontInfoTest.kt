package koro

import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FontInfoTest {
    @Test fun collectionFacesShareDataButNotIdentity() {
        assertNotEquals(FaceId(42, 0), FaceId(42, 1))
        assertNotEquals(FaceId(42, 0), FaceId(43, 0))
    }

    @Test fun serifFallbackUsesClassificationBeforeTheName() {
        val data = ByteBuffer.allocate(96)
        val info = FontInfo(data, 0)
        assertTrue(info.isSerif("Noto Serif"))
        assertFalse(info.isSerif("Sans Serif"))
        data.putShort(4, 1).putInt(12, 0x4f532f32).putInt(20, 28) // OS/2
        data.putShort(60, 0x0206) // Latin text, bracketed serif
        assertTrue(info.isSerif("Book"))
        data.putShort(60, 0x020b) // Latin text, normal sans
        assertFalse(info.isSerif("Book"))
        data.putShort(58, 0x0500) // Slab serif
        assertTrue(info.isSerif("Book"))
    }

    @Test fun staticWidthClassesUsePercentages() {
        val data = ByteBuffer.allocate(64)
        val info = FontInfo(data, 0)
        assertEquals(100f, info.width())
        data.putShort(4, 1).putInt(12, 0x4f532f32).putInt(20, 28) // OS/2
        val widths = (1..9).map { width ->
            data.putShort(34, width.toShort())
            info.width()
        }
        assertEquals(listOf(50f, 62.5f, 75f, 87.5f, 100f, 112.5f, 125f, 150f, 200f), widths)
    }

    @Test fun namedWeightsUseTheFontsOwnScale() {
        // MiSans C declares Regular at 330, although Android labels several other instances 400.
        checkScale(listOf("Extralight", "Light", "Normal", "Regular", "Medium", "Bold"))
    }

    @Test fun slantedWeightsUseTheFontsOwnScale() {
        for (suffix in listOf("Italic", "Oblique")) {
            checkScale(listOf("Extra Light $suffix", "Light-$suffix", "Normal", suffix, "Medium$suffix", "Bold $suffix"),
                italic = true)
        }
    }

    private fun checkScale(names: List<String>, italic: Boolean = false) {
        val coordinates = listOf(200, 250, 305, 330, 430, 660)
        val data = ByteBuffer.allocate(512)
        data.putShort(4, 2)
        data.putInt(12, 0x66766172).putInt(20, 44) // fvar
        data.putInt(28, 0x6e616d65).putInt(36, 128) // name
        data.putShort(48, 16).putShort(52, 1).putShort(54, 20)
        data.putShort(56, names.size.toShort()).putShort(58, 8)
        data.putInt(60, 0x77676874).putInt(64, 150 shl 16).putInt(68, 150 shl 16).putInt(72, 700 shl 16)
        val strings = 6 + names.size * 12
        data.putShort(130, names.size.toShort()).putShort(132, strings.toShort())
        var offset = 0
        names.forEachIndexed { i, name ->
            val id = (256 + i).toShort()
            data.putShort(80 + 8 * i, id).putInt(84 + 8 * i, coordinates[i] shl 16)
            val row = 134 + 12 * i
            val bytes = name.toByteArray(Charsets.UTF_16BE)
            data.putShort(row, 3).putShort(row + 4, 0x409).putShort(row + 6, id)
            data.putShort(row + 8, bytes.size.toShort()).putShort(row + 10, offset.toShort())
            data.position(128 + strings + offset)
            data.put(bytes)
            offset += bytes.size
        }
        assertEquals(mapOf(200 to 200f, 300 to 250f, 400 to 330f, 500 to 430f, 700 to 660f),
            FontInfo(data, 0).weights(italic))
    }
}
