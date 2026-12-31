package koro

import android.content.SharedPreferences
import androidx.compose.runtime.saveable.mapSaver
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

enum class Typeface(val font: FontFamily) {
    Serif(FontFamily.Serif), Sans(FontFamily.SansSerif), Monospace(FontFamily.Monospace), Cursive(FontFamily.Cursive)
}

enum class Weight(val font: FontWeight) {
    Light(FontWeight.Light), Regular(FontWeight.Normal), Medium(FontWeight.Medium)
}

data class ReaderStyle(
    val family: Typeface = Typeface.Serif,
    val size: Int = 18,
    val spacing: Int = 140,
    val weight: Weight = Weight.Regular,
    val characters: Int = 0,
    val words: Int = 0,
    val margins: Int = 0,
    val light: ReaderColors = ReaderColors.Light,
    val dark: ReaderColors = ReaderColors.Dark,
) {
    fun colors(isDark: Boolean) = if (isDark) dark else light
    fun withColors(isDark: Boolean, colors: ReaderColors) = if (isDark) copy(dark = colors) else copy(light = colors)
    fun resetTypography() = ReaderStyle(light = light, dark = dark)
    fun margin(width: Dp) = if (margins < 0) (20 + 2 * margins).dp else 20.dp + width * (margins / 100f)
    fun size(level: Int?) = size + if (level == null) 0 else (12 - 2 * level).coerceAtLeast(0)

    fun textStyle(level: Int? = null): TextStyle {
        val points = size(level)
        val scale = points.toFloat() / size
        val lines = if (level == null) spacing / 100f else maxOf(1.1f, 1 + (spacing / 100f - 1) / (scale * scale))
        return TextStyle(
            fontFamily = family.font, fontSize = points.sp, lineHeight = (points * lines).sp,
            fontWeight = if (level == null) weight.font else if (weight == Weight.Light) FontWeight.SemiBold else FontWeight.Bold,
            letterSpacing = (size * characters / 100f).sp,
        )
    }

    // Preserve every UTF-16 offset, including inside links and selections.
    fun spaced(text: AnnotatedString): AnnotatedString {
        if (words == 0) return text
        val result = AnnotatedString.Builder(text)
        val space = SpanStyle(letterSpacing = (size * (characters + words) / 100f).sp)
        text.forEachIndexed { i, c -> if (c == ' ' || c == '\u00a0') result.addStyle(space, i, i + 1) }
        return result.toAnnotatedString()
    }

    fun values(): Map<String, Any> = buildMap {
        put("font", family.name)
        put("size", this@ReaderStyle.size)
        put("spacing", spacing)
        put("weight", weight.name)
        put("characters", characters)
        put("words", words)
        put("margins", margins)
        for ((key, colors) in listOf("light" to light, "dark" to dark)) {
            put("$key.contrast", colors.contrast)
            put("$key.brightness", colors.brightness)
            put("$key.warmth", colors.warmth)
        }
    }

    fun save(prefs: SharedPreferences) {
        val editor = prefs.edit()
        for ((key, value) in values()) {
            if (value is Int) editor.putInt(key, value) else editor.putString(key, value as String)
        }
        editor.apply()
    }

    companion object {
        fun from(values: Map<String, *>): ReaderStyle {
            fun number(key: String, fallback: Int, range: IntRange) =
                (values[key] as? Int)?.takeIf { it in range } ?: fallback
            fun colors(key: String, defaults: ReaderColors) = ReaderColors(
                number("$key.contrast", defaults.contrast, 0..100),
                number("$key.brightness", defaults.brightness, 0..100),
                number("$key.warmth", defaults.warmth, -100..100),
            )
            return ReaderStyle(
                Typeface.entries.find { it.name == values["font"] } ?: Typeface.Serif,
                number("size", 18, 12..40), number("spacing", 140, 80..250),
                Weight.entries.find { it.name == values["weight"] } ?: Weight.Regular,
                number("characters", 0, -10..10), number("words", 0, -20..20), number("margins", 0, -10..10),
                colors("light", ReaderColors.Light), colors("dark", ReaderColors.Dark),
            )
        }
    }
}

internal val styleSaver = mapSaver(save = { it: ReaderStyle -> it.values() }, restore = { ReaderStyle.from(it) })
