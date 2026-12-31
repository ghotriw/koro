package koro

import android.content.SharedPreferences
import androidx.compose.runtime.saveable.mapSaver
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

enum class Weight(val font: FontWeight, private val title: String? = null) {
    Thin(FontWeight.Thin), ExtraLight(FontWeight.ExtraLight, "Extra Light"), Light(FontWeight.Light),
    Regular(FontWeight.Normal), Medium(FontWeight.Medium);

    val label get() = title ?: name
}

private const val DefaultSize = 20
private const val DefaultSpacing = 155

data class ReaderStyle(
    val family: ReaderFont = ReaderFont.default,
    val size: Int = DefaultSize,
    val spacing: Int = DefaultSpacing,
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

    fun textStyle(level: Int? = null): TextStyle {
        val scale = when (level) {
            1 -> 1.6f
            2 -> 1.4f
            3 -> 1.2f
            4 -> 1.1f
            else -> 1f
        }
        val points = size * scale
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
            val family = ReaderFont.available.find { it.name == values["font"] } ?: ReaderFont.default
            return ReaderStyle(
                family,
                number("size", DefaultSize, 12..40), number("spacing", DefaultSpacing, 80..250),
                family.weights.find { it.name == values["weight"] } ?: Weight.Regular,
                number("characters", 0, -10..10), number("words", 0, -20..20), number("margins", 0, -10..10),
                colors("light", ReaderColors.Light), colors("dark", ReaderColors.Dark),
            )
        }
    }
}

internal val styleSaver = mapSaver(save = { it: ReaderStyle -> it.values() }, restore = { ReaderStyle.from(it) })
