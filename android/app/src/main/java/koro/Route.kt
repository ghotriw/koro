package koro

import java.io.Serializable
import uniffi.koro.Entry
import uniffi.koro.EntryNote
import uniffi.koro.TextIdentity

/** Where the user can go from the library. It outlives the process. */
sealed interface Route : Serializable

data object SettingsRoute : Route { private fun readResolve(): Any = SettingsRoute }

data class FolderRoute(val id: String, val isBook: Boolean) : Route

/** The audio of a book. */
data class AudioRoute(val book: String) : Route

/** A text to read, a whole book or one entry, and where it opens. */
data class Opening(val id: String, val isBook: Boolean, val place: Place = Place.Saved) : Route {
    sealed interface Place : Serializable {
        /** Where the user left it. */
        data object Saved : Place { private fun readResolve(): Any = Saved }

        /** The start of a chapter, or the section in it that the contents name. It is saved only once the user reads on. */
        data class Chapter(val entry: String, val anchor: String?) : Place

        /** Where a link of another text leads. It is saved only once the user reads on. */
        data class Link(val entry: String, val offset: Int) : Place

        /** The place of a note in the text it was read in (`version` and `hash`). The user chose it, so it is saved. In another
         * text it means nothing any more, and leads to the start of the chapter. */
        data class Chosen(val entry: String, val offset: Int, val version: Int, val hash: String) : Place {
            constructor(note: EntryNote, offset: Int) : this(note.entry, offset, note.text.version.toInt(), note.text.hash)
            fun isIn(text: TextIdentity?) = text != null && text.version.toInt() == version && text.hash == hash
        }
    }

    companion object {
        /** The reader of an entry: of its whole book, when it is a part of it. */
        fun of(entry: Entry, place: Place) = Opening(if (entry.readsInBook) entry.folder else entry.id, entry.readsInBook, place)
    }
}
