package koro

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CheckboxDefaults
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.graphics.Color

val koroAccent = Color(0xFF009D7B)

private fun palette(dark: Boolean): ColorScheme {
    val base = if (dark) darkColorScheme() else lightColorScheme()
    val page = if (dark) Color(0xFF2B2B2B) else Color(0xFFF2F2EF)
    val card = if (dark) Color(0xFF373737) else Color.White
    val ink = if (dark) Color(0xFFF1EFE9) else Color(0xFF2B2B2B)
    val link = if (dark) Color(0xFF42CDA8) else Color(0xFF00755C)
    val fill = if (dark) Color(0xFF00755C) else Color(0xFF008568)
    val spoken = if (dark) Color(0xFF236F5A) else Color(0xFF9ADBC6)
    val quiet = if (dark) Color(0xFFC8C8C3) else Color(0xFF575854)
    val track = if (dark) Color(0xFF50524F) else Color(0xFFDDDFDA)
    return base.copy(
        primary = link, onPrimary = if (dark) page else Color.White,
        primaryContainer = fill, onPrimaryContainer = Color.White,
        secondary = link, onSecondary = if (dark) page else Color.White,
        secondaryContainer = spoken, onSecondaryContainer = ink,
        tertiary = if (dark) Color(0xFFFFC078) else Color(0xFF884A00),
        background = page, onBackground = ink, surface = card, onSurface = ink,
        surfaceVariant = track, onSurfaceVariant = quiet, surfaceTint = Color.Transparent,
        surfaceContainerLowest = page, surfaceContainerLow = card, surfaceContainer = card,
        surfaceContainerHigh = if (dark) Color(0xFF414141) else Color(0xFFE9E9E6),
        surfaceContainerHighest = track, outlineVariant = track,
        outline = if (dark) Color(0xFF989995) else Color(0xFF73746F),
        inversePrimary = if (dark) Color(0xFF00755C) else Color(0xFF42CDA8),
    )
}

private val darkPalette = palette(true)
private val lightPalette = palette(false)

enum class Appearance { System, Light, Dark }

val LocalDark = compositionLocalOf { false }

@Composable
fun KoroTheme(appearance: Appearance, content: @Composable () -> Unit) {
    val dark = when (appearance) {
        Appearance.System -> isSystemInDarkTheme()
        Appearance.Dark -> true
        Appearance.Light -> false
    }
    CompositionLocalProvider(LocalDark provides dark) {
        MaterialTheme(if (dark) darkPalette else lightPalette, content = content)
    }
}

@Composable
fun koroButtonColors() = ButtonDefaults.buttonColors(
    containerColor = MaterialTheme.colorScheme.primaryContainer,
    contentColor = Color.White,
)

@Composable
fun koroSliderColors() = SliderDefaults.colors(
    thumbColor = koroAccent, activeTrackColor = koroAccent, inactiveTrackColor = MaterialTheme.colorScheme.surfaceVariant,
)

@Composable
fun koroCheckboxColors() = CheckboxDefaults.colors(checkedColor = koroAccent, checkmarkColor = Color.White)

@Composable
fun koroSwitchColors() = SwitchDefaults.colors(checkedTrackColor = koroAccent, checkedThumbColor = Color.White)
