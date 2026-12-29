package koro

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily

enum class Typeface(val font: FontFamily) {
    Serif(FontFamily.Serif), Sans(FontFamily.SansSerif), Monospace(FontFamily.Monospace), Cursive(FontFamily.Cursive)
}

data class ReaderStyle(val family: Typeface = Typeface.Serif, val size: Int = 18, val spacing: Int = 140) {
    fun size(level: Int?) = size + if (level == null) 0 else (12 - 2 * level).coerceAtLeast(0)
}

val LocalStyle = compositionLocalOf { ReaderStyle() }

@Composable
fun StylePicker(style: ReaderStyle, set: (ReaderStyle) -> Unit) {
    var shown by remember { mutableStateOf(false) }
    TextButton({ shown = true }) { Text("Aa") }
    if (shown) AlertDialog(onDismissRequest = { shown = false },
        confirmButton = { TextButton({ shown = false }) { Text("Done") } },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                for (face in Typeface.entries) TextButton({ set(style.copy(family = face)) }, enabled = face != style.family) {
                    Text(face.name, fontFamily = face.font)
                }
                Text("Size: ${style.size}")
                Slider(style.size.toFloat(), { set(style.copy(size = kotlin.math.round(it).toInt())) }, valueRange = 12f..40f, steps = 27)
                Text("Line spacing: ${style.spacing}%")
                Slider(style.spacing.toFloat(), { set(style.copy(spacing = kotlin.math.round(it).toInt())) }, valueRange = 100f..200f, steps = 19)
            }
        })
}
