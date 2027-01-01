package koro

import android.icu.text.BreakIterator
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.text.modifiers.TextAutoSizeLayoutScope
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import uniffi.koro.Folder
import uniffi.koro.FolderKind

@Composable
fun FolderTile(folder: Folder, menu: () -> Unit, open: () -> Unit) {
    val book = folder.kind == FolderKind.BOOK
    val detail = if (book) folder.authors else if (folder.itemCount == 1u) "1 item" else "${folder.itemCount} items"
    FolderCover(
        folder.name, folder.cover, folder.icon, book, folder.authors, folder.itemCount,
        Modifier.padding(bottom = 16.dp).fillMaxWidth(),
        Modifier.combinedClickable(role = Role.Button, onLongClickLabel = "Actions for ${folder.name}", onLongClick = menu, onClick = open)
            .semantics { contentDescription = listOf(folder.name, detail).filter { it.isNotEmpty() }.joinToString(", ") },
    )
}

/** A folder or a book as the library shows it, with the cover from its file. [inner] is inside its round corners. */
@Composable
fun FolderCover(
    name: String, path: String?, icon: String, book: Boolean, authors: String, count: UInt,
    modifier: Modifier = Modifier, inner: Modifier = Modifier,
) {
    BoxWithConstraints(modifier) {
        // In steps, so that a window that is being resized does not read the file for every pixel.
        val width = (constraints.maxWidth + 199) / 200 * 200
        var image by remember(path) { mutableStateOf(path?.let { Covers.known(it, width) }) }
        var waiting by remember(path) { mutableStateOf(path != null && image == null) }
        LaunchedEffect(path, width) {
            if (path != null) image = Covers.read(path, width)
            waiting = false
        }
        FolderArt(name, image, icon, book, authors, count, waiting, inner)
    }
}

/** A book is its cover. Everything else has its name on it. While [waiting], a cover can still come. */
@Composable
fun FolderArt(
    name: String, image: ImageBitmap?, icon: String, book: Boolean, authors: String, count: UInt, waiting: Boolean, inner: Modifier = Modifier,
) {
    val page = MaterialTheme.colorScheme.background
    Box(Modifier.fillMaxWidth().aspectRatio(if (book) 2f / 3 else 1f).shadow(6.dp, RoundedCornerShape(if (book) 8.dp else 16.dp)).then(inner)) {
        if (image == null) {
            Box(Modifier.matchParentSize().background(remember(name, page) { coverBackground(name, page) }))
        } else if (book && image.height.toDouble() / image.width !in 1.3..1.75) {
            // Keep the title on unusually shaped jackets, filling the margins with the same picture.
            Image(image, null, Modifier.matchParentSize().blur(20.dp), contentScale = ContentScale.Crop)
            Image(image, null, Modifier.matchParentSize().background(Color.Black.copy(alpha = .2f)), contentScale = ContentScale.Fit)
        } else {
            Image(image, null, Modifier.matchParentSize(), contentScale = ContentScale.Crop)
        }
        if (!book || (image == null && !waiting)) CoverLabel(name, icon.takeIf { image == null && !waiting }, book, authors, count)
    }
}

/** Match the wrapping UTF-8 hash of DrawnCover on Apple. Opaque, or the shadow of the tile shows through it. */
private fun coverBackground(name: String, page: Color): Brush {
    val hash = name.encodeToByteArray().fold(0u) { sum, byte -> (sum + byte.toUByte().toUInt()) * 31u }
    val color = Color.hsv((hash % 360u).toFloat(), .4f, .8f)
    return Brush.linearGradient(listOf(color, color.copy(alpha = .6f).compositeOver(page)))
}

@Composable
private fun CoverLabel(name: String, icon: String?, book: Boolean, authors: String, count: UInt) {
    val shade = Brush.verticalGradient(listOf(Color.Black.copy(alpha = .1f), Color.Black.copy(alpha = .6f)))
    Column(Modifier.fillMaxSize().background(shade).padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row {
            if (icon != null) {
                Icon(painterResource(if (book) R.drawable.folder_book else folderIcon(icon).image), null, tint = Color.White.copy(alpha = .8f))
            }
            Spacer(Modifier.weight(1f))
            if (!book && count > 0u) {
                Text(count.toString(),
                    Modifier.background(Color.Black.copy(alpha = .35f), RoundedCornerShape(50)).padding(7.dp, 2.dp),
                    color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.Bold)
            }
        }
        Box(Modifier.weight(1f), contentAlignment = Alignment.BottomStart) {
            Text(name, color = Color.White, fontFamily = FontFamily.Serif, fontWeight = FontWeight.Bold,
                autoSize = WholeWords, lineHeight = 1.2.em, maxLines = if (book) 6 else 3, overflow = TextOverflow.Ellipsis)
        }
        if (book && authors.isNotEmpty()) {
            Text(authors, color = Color.White, fontSize = 12.sp, lineHeight = 16.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** The largest size that shows the whole text and breaks no word. `StepBased` sees only whether the text fits. */
private data object WholeWords : TextAutoSize {
    override fun TextAutoSizeLayoutScope.getFontSize(constraints: Constraints, text: AnnotatedString): TextUnit {
        // Some scripts have no spaces: where a line may end is for the system to say.
        val ends = BreakIterator.getLineInstance().apply { setText(text.text) }
        for (size in 20 downTo 11) {
            val layout = performLayout(constraints, text, size.sp)
            val last = layout.lineCount - 1
            val breaks = (0 until last).any { !ends.isBoundary(layout.getLineEnd(it)) }
            if (!breaks && !layout.didOverflowHeight && !layout.isLineEllipsized(last)) return size.sp
        }
        return 10.sp
    }
}

class FolderIcon(val name: String, val label: String, val image: Int)

/** The core keeps the names of SF Symbols. Here each has the Material Symbol that is closest to it. */
val folderIcons = listOf(
    FolderIcon("folder.fill", "Folder", R.drawable.folder_folder),
    FolderIcon("book.fill", "Book", R.drawable.folder_book),
    FolderIcon("books.vertical.fill", "Books", R.drawable.folder_library_books),
    FolderIcon("newspaper.fill", "Newspaper", R.drawable.folder_newspaper),
    FolderIcon("doc.text.fill", "Document", R.drawable.folder_description),
    FolderIcon("globe", "Globe", R.drawable.folder_language),
    FolderIcon("mic.fill", "Microphone", R.drawable.folder_mic),
    FolderIcon("antenna.radiowaves.left.and.right", "Broadcast", R.drawable.folder_cell_tower),
    FolderIcon("airpodspro", "Headphones", R.drawable.folder_headphones),
    FolderIcon("graduationcap.fill", "Graduation Cap", R.drawable.folder_school),
    FolderIcon("briefcase.fill", "Briefcase", R.drawable.folder_work),
    FolderIcon("heart.fill", "Heart", R.drawable.folder_favorite),
)

private fun folderIcon(name: String) = folderIcons.find { it.name == name } ?: folderIcons.first()
