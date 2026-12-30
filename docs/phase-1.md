# Phase 1: books

`crates/koro-book` imports EPUB, Markdown and plain text into chapter documents and gives their text with every range in
it. `koro-cli import FILE` shows the result. The rules are those of koro-swift's `docs/books-data-model.md`; what differs is
below.

## Compared with koro-swift

`scripts/compare-import.sh FOLDER` imports every EPUB of a folder with both and compares everything: metadata, contents,
documents, texts, ranges, anchors, source references, resources and reports.

| Checked on 27 December 2026 | Result |
|---|---|
| 60 EPUB files: novels and technical books | 52 equal to the byte; 7 differ only where koro-swift was wrong, see below; 1 is malformed XHTML, which both refuse. The words of every chapter are the same |
| 55 text files of real entries, the old inline Markdown against the new | Equal but for the marks of headings, quotations and lists, which are blocks now |

The largest book, 4.8 million characters, takes 0.07 s and 24 MB on the Mac.

## What differs on purpose

- **Encodings.** A document can be in any encoding it declares. Named characters such as `&nbsp;` work in UTF-16 too, where
  koro-swift refused the file.
- **Unicode forms.** Swift takes `é` as one letter and as a letter with an accent for equal, Rust does not. Paths and
  fragments are brought to one form (NFC) when they are read. Text is never changed.
- **Titles.** A line break in a heading is a space in the chapter's title: koro-swift joins the words.
- **Description.** `dc:description` is kept as plain text with its paragraphs. Many files have HTML in it, often not well
  formed. koro-swift does not read it.
- **Notes.** An id inside a detached note leads to the note. koro-swift gives an anchor that the main flow does not have.
- **Pictures.** Text beside an image in SVG stays. An image in a note reference is reported as lost, and so is an encrypted
  image in the reading order.
- **Breaks.** A break at the start of a text is a blank line, except after an image, where it ends the image's line. A
  `br` can have an id. koro-swift loses both.
- **Language.** That of `body` counts, and the first words of a paragraph do not give theirs to all of it.
- **Large notes.** Every chapter of a split file gets a copy of the notes it references. A file whose copies would take
  more than 32 MB of memory stays one chapter.
- **Stack.** A deep document needs more stack than a thread of a phone has. The import, the projection and the codec take
  what they need themselves.
- **Markdown** gives headings, lists, quotations and scene breaks. Nothing that was written may vanish:
  - A single line break stays. HTML, tables and code are shown as written.
  - `[Anna]: Yes` is text. To Markdown it defines a link and is not shown. Only one with the address of a page
    that a link uses is a definition.
  - A line with only `*` is a scene break, not an empty list.
  - A line with only `1.` or `#` stays.
  - The numbers of a list go up by one from the first, as in every Markdown: `1.` and then `5.` shows 1 and 2.
- **Unspoken parts** of a transcript are ranges of the projected text. The words in them are found in phase 4, with sound.

## Text identity

`TextProjection::identity` is the version of the projection and the SHA-256 of the text. `TextEdit` maps ranges across an
edit; several changes in one save count as one. What becomes of positions, notes and audio after an edit belongs to the library: phase 2.

The Markdown parser is pinned to one version. `known_texts_keep_their_hashes` fails when another one reads a text
differently: that is a change of the projection.
