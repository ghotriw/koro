package koro

import java.io.Serializable
import uniffi.koro.ContentKind
import uniffi.koro.Entry
import uniffi.koro.Folder
import uniffi.koro.FolderKind

/** Where the user can go from the library. It outlives the process. */
sealed interface Route : Serializable

data class FolderRoute(val id: String) : Route

/** A text to read, a whole book or one entry, and where it opens. */
data class Opening(val id: String, val isBook: Boolean, val place: Place = Place.Saved) : Route {
    sealed interface Place : Serializable {
        /** Where the user left it. */
        data object Saved : Place { private fun readResolve(): Any = Saved }

        /** The start of a chapter, or the section in it that the contents name. It is saved only once the user reads on. */
        data class Chapter(val entry: String, val anchor: String?) : Place

        /** Where a link of another text leads. It is saved only once the user reads on. */
        data class Link(val entry: String, val offset: Int) : Place
    }

    companion object {
        /** The reader of an entry: of its whole book, when it is a part of it. */
        fun of(entry: Entry, folder: Folder?, place: Place): Opening {
            val isInBook = folder?.kind == FolderKind.BOOK && entry.isPrimary && entry.kind == ContentKind.DOCUMENT
            return Opening(if (isInBook) entry.folder else entry.id, isInBook, place)
        }
    }
}
