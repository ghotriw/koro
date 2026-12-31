package koro

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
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
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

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
fun StylePicker(
    style: ReaderStyle, text: String, place: () -> Int, fonts: List<ReaderFont> = ReaderFont.available,
    set: (ReaderStyle) -> Unit,
) {
    val sample = rememberSaveable { styleSample(text, place()) }
    var draft by rememberSaveable(stateSaver = styleSaver) { mutableStateOf(style) }
    val dark = LocalDark.current
    val colors = draft.colors(dark)
    val defaults = ReaderStyle().colors(dark)
    val paint = colors.palette(dark)
    fun update(value: ReaderColors) { draft = draft.withColors(dark, value) }
    val close = { set(draft) }
    ModalBottomSheet(
        onDismissRequest = close,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
    ) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val previewHeight = minOf(maxHeight * 0.33f, 220.dp)
            val margin = draft.margin(maxWidth)
            Column {
                Row(Modifier.padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    TextButton({ set(style) }) { Text("Cancel") }
                    Text("Reading style", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium,
                        textAlign = TextAlign.Center)
                    TextButton(onClick = close) { Text("Done") }
                }
                Text(
                    remember(sample, draft.characters, draft.words, draft.size) { draft.spaced(AnnotatedString(sample)) },
                    Modifier.fillMaxWidth().height(previewHeight).background(paint.page).drawWithCache {
                        val fade = Brush.verticalGradient(listOf(paint.page.copy(alpha = 0f), paint.page), size.height * 0.72f)
                        onDrawWithContent { drawContent(); drawRect(fade) }
                    }.padding(horizontal = margin).padding(top = 12.dp),
                    color = paint.ink, style = draft.textStyle(), overflow = TextOverflow.Clip,
                )
                HorizontalDivider()
                Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 12.dp)) {
                    Choice("Font", draft.family, fonts, { it.name }, { it.font }) {
                        draft = draft.copy(family = it, weight = draft.weight.takeIf(it.weights::contains) ?: Weight.Regular)
                    }
                    Choice("Weight", draft.weight, draft.family.weights, { it.label }) { draft = draft.copy(weight = it) }
                    Adjustment("Font size", draft.size, 12..40, display = draft.size.toString()) { draft = draft.copy(size = it) }
                    Adjustment("Line spacing", draft.spacing, 80..250, 5, "%.2f".format(draft.spacing / 100.0)) {
                        draft = draft.copy(spacing = it)
                    }
                    Adjustment("Character spacing", draft.characters, -10..10) { draft = draft.copy(characters = it) }
                    Adjustment("Word spacing", draft.words, -20..20) { draft = draft.copy(words = it) }
                    Adjustment("Margins", draft.margins, -10..10) { draft = draft.copy(margins = it) }
                    Reset("typography", draft != draft.resetTypography()) { draft = draft.resetTypography() }
                    HorizontalDivider()
                    Text("Colors", Modifier.padding(vertical = 16.dp), MaterialTheme.colorScheme.primary,
                        style = MaterialTheme.typography.titleMedium)
                    Adjustment("Text contrast", colors.contrast, 0..100) { update(colors.copy(contrast = it)) }
                    Adjustment("Background brightness", colors.brightness, 0..100) { update(colors.copy(brightness = it)) }
                    Adjustment("Warmth", colors.warmth, -100..100) { update(colors.copy(warmth = it)) }
                    Reset("colors", colors != defaults) { update(defaults) }
                }
            }
        }
    }
}

@Composable
private fun <T> Choice(
    label: String, current: T, options: List<T>, name: (T) -> String,
    font: (T) -> FontFamily? = { null }, choose: (T) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        Box {
            OutlinedButton({ expanded = true }, enabled = options.size > 1) {
                Text(name(current), Modifier.weight(1f, fill = false), fontFamily = font(current),
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                ExposedDropdownMenuDefaults.TrailingIcon(expanded = expanded)
            }
            DropdownMenu(expanded, { expanded = false }) {
                for (option in options) DropdownMenuItem(
                    text = { Text(name(option), fontFamily = font(option)) },
                    onClick = { choose(option); expanded = false },
                )
            }
        }
    }
}

@Composable
private fun Adjustment(
    label: String, value: Int, range: IntRange, step: Int = 1, display: String = "$value%", change: (Int) -> Unit,
) {
    Row(Modifier.padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        Text(display, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"))
    }
    Slider(value.toFloat(), { change(it.roundToInt()) }, Modifier.semantics { contentDescription = label },
        valueRange = range.first.toFloat()..range.last.toFloat(), steps = (range.last - range.first) / step - 1,
        colors = koroSliderColors())
}

@Composable
private fun Reset(subject: String, enabled: Boolean, reset: () -> Unit) {
    var confirming by rememberSaveable { mutableStateOf(false) }
    val error = MaterialTheme.colorScheme.error
    TextButton({ confirming = true }, Modifier.fillMaxWidth(), enabled = enabled) {
        Text("Reset $subject", color = if (enabled) error else Color.Unspecified)
    }
    if (confirming) AlertDialog(
        onDismissRequest = { confirming = false },
        title = { Text("Reset $subject?") },
        dismissButton = { TextButton({ confirming = false }) { Text("Cancel") } },
        confirmButton = { TextButton({ confirming = false; reset() }) { Text("Reset", color = error) } },
    )
}
