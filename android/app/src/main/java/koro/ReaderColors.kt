package koro

import androidx.compose.ui.graphics.Color

data class ReaderColors(val contrast: Int, val brightness: Int, val warmth: Int) {
    companion object {
        val Light = ReaderColors(60, 68, 10)
        val Dark = ReaderColors(85, 67, 0)
    }

    fun palette(dark: Boolean): ReaderPalette {
        val level = if (dark) brightness * 0.64f else 214 + brightness * 0.41f
        val tint = warmth / 100f * if (dark) level / 100f else 1f
        fun channel(cool: Int, warm: Int) =
            ((level + tint * (if (warmth < 0) cool else warm)) / 255f).coerceIn(0f, 1f)
        val page = Color(channel(6, 8), channel(0, -2), channel(-8, -28))
        val target = if (dark) Color.White else Color.Black
        val green = if (dark) Color(0xFF42CDA8) else Color(0xFF00755C)
        return ReaderPalette(
            page, mix(page, target, 0.58f + contrast * 0.0042f),
            mix(green, target, 0.25f), mix(page, green, 0.1f + contrast * 0.003f),
        )
    }
}

// Mix opaque sRGB channels as in the Apple reader.
private fun mix(a: Color, b: Color, t: Float) = Color(
    a.red + (b.red - a.red) * t, a.green + (b.green - a.green) * t, a.blue + (b.blue - a.blue) * t,
)

data class ReaderPalette(val page: Color, val ink: Color, val link: Color, val spoken: Color)
