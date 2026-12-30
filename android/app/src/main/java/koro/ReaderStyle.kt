package koro

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

enum class Typeface(val font: FontFamily) {
    Serif(FontFamily.Serif), Sans(FontFamily.SansSerif), Monospace(FontFamily.Monospace), Cursive(FontFamily.Cursive)
}

data class ReaderStyle(val family: Typeface = Typeface.Serif, val size: Int = 18, val spacing: Int = 140) {
    fun size(level: Int?) = size + if (level == null) 0 else (12 - 2 * level).coerceAtLeast(0)
}

private val styleSaver = listSaver<ReaderStyle, Any>(
    save = { listOf(it.family.name, it.size, it.spacing) },
    restore = { ReaderStyle(Typeface.valueOf(it[0] as String), it[1] as Int, it[2] as Int) },
)

val LocalStyle = compositionLocalOf { ReaderStyle() }

internal fun styleSample(text: String, place: Int): String {
    fun excerpt(from: Int): String {
        val start = if (from > 0 && text.getOrNull(from)?.isLowSurrogate() == true) from - 1 else from
        var end = start + minOf(1024, text.length - start)
        if (text.getOrNull(end)?.isLowSurrogate() == true) end--
        return text.substring(start, end).trim()
    }
    return excerpt(place.coerceIn(0, text.length)).ifEmpty {
        excerpt((text.length - 1023).coerceAtLeast(0))
    }.ifEmpty { "Aa" }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun StylePicker(style: ReaderStyle, text: String, place: () -> Int, set: (ReaderStyle) -> Unit) {
    var shown by rememberSaveable { mutableStateOf(false) }
    TextButton({ shown = true }) { Text("Aa") }
    if (!shown) return

    val sample = rememberSaveable { styleSample(text, place()) }
    var draft by rememberSaveable(stateSaver = styleSaver) { mutableStateOf(style) }
    var fonts by remember { mutableStateOf(false) }
    val close = { shown = false; set(draft) }
    val surface = MaterialTheme.colorScheme.surfaceContainerLow
    ModalBottomSheet(
        onDismissRequest = close,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = surface,
    ) {
        BoxWithConstraints(Modifier.fillMaxWidth().fillMaxHeight(0.9f).padding(horizontal = 24.dp)) {
            val previewHeight = minOf(maxHeight * 0.33f, 220.dp)
            Column {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Text style", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                    TextButton(onClick = close) { Text("Done") }
                }
                Text(
                    sample,
                    Modifier.fillMaxWidth().height(previewHeight).drawWithCache {
                        val fade = Brush.verticalGradient(listOf(surface.copy(alpha = 0f), surface), size.height * 0.72f)
                        onDrawWithContent { drawContent(); drawRect(fade) }
                    },
                    fontFamily = draft.family.font,
                    fontSize = draft.size.sp,
                    lineHeight = (draft.size * draft.spacing / 100f).sp,
                    overflow = TextOverflow.Clip,
                )
                HorizontalDivider()
                Column(Modifier.verticalScroll(rememberScrollState()).padding(vertical = 16.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Font", Modifier.weight(1f))
                        Box {
                            OutlinedButton({ fonts = true }) {
                                Text(draft.family.name, fontFamily = draft.family.font)
                                ExposedDropdownMenuDefaults.TrailingIcon(expanded = fonts)
                            }
                            DropdownMenu(expanded = fonts, onDismissRequest = { fonts = false }) {
                                for (face in Typeface.entries) DropdownMenuItem(
                                    text = { Text(face.name, fontFamily = face.font) },
                                    onClick = { draft = draft.copy(family = face); fonts = false },
                                )
                            }
                        }
                    }
                    Spacer(Modifier.height(16.dp))
                    Text("Font size: ${draft.size}")
                    Slider(draft.size.toFloat(), { draft = draft.copy(size = it.roundToInt()) },
                        valueRange = 12f..40f, steps = 27, colors = koroSliderColors())
                    Text("Line spacing: ${draft.spacing}%")
                    Slider(draft.spacing.toFloat(), { draft = draft.copy(spacing = it.roundToInt()) },
                        valueRange = 100f..200f, steps = 19, colors = koroSliderColors())
                }
            }
        }
    }
}
