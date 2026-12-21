# Book data model

Accepted 2026-12-18. Target data architecture for [the book plan](books-plan.md).
The plan decides the order of work and the MVP boundary. This document describes
the model the MVP implements part of, so later phases add behavior without
another change of the fundamental model.

**Keep the structured document produced at import.** An imported chapter is
stored as a versioned document tree. Its text, ranges and anchors are derived
from that tree in one pass. Book text never passes through Markdown. A future
reader can then display a table, follow a footnote or change the presentation
of a quotation without importing the book again, provided the importer captured
that information.

## Compatibility before release

Until the first public release with book support, no compatibility with older
libraries, backups or peers is kept. The rules are in [AGENTS.md](../AGENTS.md).

| Requirement | Before the release |
|---|---|
| Migrating an existing SwiftData store | Not required; the developer deletes the store when a change needs it |
| Raising format versions for a change | Not done before the release |
| Restoring older backups, sync with older builds | Not required |
| Keeping data across development builds | Not required |
| Correct sync between devices running the current build | Required |
| Restoring a backup made by the current build | Required |

A failure to open the store or a file never deletes data automatically. Older
data gets no backfill, fallback or default for a missing value.

## Versions

Each format has its own version. Changing one does not change the others.
Before the first public release the versions are not raised: a change to a
format changes it in place (see [Compatibility before release](#compatibility-before-release)).

| Version | Covers | Carried by | On mismatch |
|---|---|---|---|
| Sync protocol | Framing, handshake and manifest of peer exchange | `PeerConnection.protocolVersion` | Connection refused |
| Backup format | Backup layout and item keys | The backup header (today its `version`) | Restore refused |
| Document schema | Node kinds and fields of a chapter document | Every document; declared in the sync handshake and the backup header | Sync or restore refused |
| Projection | Rules that turn content into text and ranges | Every stored text identity; declared in the sync handshake and the backup header | Sync or restore refused |
| Importer | Conversion from a source format to documents | The source descriptor of each book | None: informational |

Nested formats are versioned independently. A container's version says nothing
about what it carries: a backup of the current format can hold documents of
another schema, and a peer with the same protocol can project text differently.
Incompatibility is always a refusal, never a partial exchange or a fallback.

- The sync handshake declares the protocol, document schema and projection
  versions. Peers proceed only when all of them match. Otherwise the connection
  is refused with a message that names the format, and nothing is exchanged.
- The backup header lists the backup format, document schema and projection
  versions. Restore checks all of them before changing anything and refuses the
  whole backup on any mismatch.
- Every document stores its schema version, and every text identity its
  projection version. A local document or identity of an unsupported version is
  reported as an error for that chapter; it is never reinterpreted.
- After the release, raising the document schema or projection version is an
  incompatible change that needs a conversion. Before the release the versions
  are not raised.
- The importer version is informational and never refuses anything. Books from an older importer stay valid
  documents of their schema. A new importer version affects only books imported
  afterwards, until re-conversion exists.

## Ownership

| Owner | Durable data | Can be rebuilt locally |
|---|---|---|
| Folder | Shared metadata, cover, membership, playback preference, resume entry | Library summaries, thumbnails |
| Book extension of Folder | Contents, shared resources, source descriptor and importer version, retained original on the importing device | Resolved navigation index |
| Entry | Title, order, content, source references | Text projection, presentation, sentence boundaries |
| Reader | Reading position, notes and bookmarks scoped to an entry | Current page, scroll coordinates |
| Audio version | Audio files, their identity, coverage and associated word timings when available | Playback queue, buffered audio |

An imported recording is user data. Generated audio can also be worth keeping
and transferring. Neither is required to open the document.

Ownership here describes the logical format. It does not imply a SwiftData row
for every paragraph, word or sentence. Keep chapter payloads out of library
list queries. Fetch one chapter at a time.

## Entry content

An entry states the kind of its content explicitly. The kind never follows from
the folder. A book is always an imported document; there is no conversion
between a folder and a book (decided 2026-12-19).

```swift
enum EntryContent {
    case markdown(String)
    case document(Document)
    case none
}
```

This illustrates the logical model, not a SwiftData property.

| Case | Content | Audio |
|---|---|---|
| Ordinary text entry | Markdown | No |
| Spoken text entry | Markdown | Yes |
| Imported EPUB chapter | Document | No |
| Spoken EPUB chapter | Document | Yes |
| Podcast episode without transcript | None | Yes |
| Podcast episode with transcript | Markdown or Document | Yes |

Markdown remains the format of editable entries, export, copying and a possible
`.md` import. An imported document is read-only in the MVP; see
[Content identity and changes](#content-identity-and-changes).

## Folders, books and standalone entries

Keep the two folder kinds from the plan. A podcast series fits the ordinary
`collection` kind. A `book` adds the relationships needed to read several
documents as one work. A standalone entry needs no folder or manifest.

| Property | Collection, e.g. a podcast | Book |
|---|---|---|
| Shared description | Show title, producer, cover, language | Book title, author, cover, language |
| Members | Independent episodes | Preface, chapters, appendices, notes |
| Membership and order | User can add, move, reorder and remove entries | Import establishes order and protects individual members |
| Navigation | Ordered entry list | Ordered entry list plus hierarchical contents and internal links |
| Continuous playback by default | On | On |
| Resume | Last episode and its own position | The book's one reading place: a chapter and an offset in it ([plan](books-plan.md#a-books-reading-place)) |

Store the common title in the existing Folder.name and reuse the folder cover.
Allow an optional description, default language and credits. Each credit pairs
a name with a role such as author, editor or producer.

For example, a show credits Studio A as producer and supplies its cover once.
Episode 12 has its own recording, transcript and guest credit. The player
shows the episode artwork when present, otherwise the show cover. Display
the producer as a show credit alongside the guest. Never copy the producer
into the transcript's author field. A change of show cover updates the fallback
without rewriting any episodes. Moving an episode preserves its own metadata,
audio, transcript and position. Ignore a resume entry that has left the folder.

An Entry owns the identity and playback state of an item. Its content holds
the text, whether a chapter, episode transcript or standalone text. An episode
can exist before a transcript is available. Adding one preserves the recording
and entry ID. A podcast feed, subscriptions, automatic downloads and podcast
specific screens are outside the book MVP.

## Book manifest and document identity

Use one logical `BookManifest` per book and one independently loadable
`Document` per imported entry. Opening the contents requires only the manifest
and entry summaries. Opening a chapter loads its document and referenced
resources. A chapter does not store its neighbours or a copy of the contents.

The manifest combines the shared folder metadata, ordered entry references
and book-specific fields. In the library, membership comes from Folder.entries
and order from the existing (sortOrder, createdAt, id) comparison. Derive
`readingOrder` from those values when serializing a manifest. On import, use
that sequence to assign entry order. Never maintain a second editable order.

For example, this excerpt shows three entries and four navigation targets.
The short IDs stand for stable Entry IDs.

```json
{
  "readingOrder": ["intro", "ch1", "notes"],
  "contents": [
    { "label": "Preface", "target": { "entry": "intro" } },
    { "label": "Part I", "children": [
      { "label": "Morning", "target": { "entry": "ch1", "anchor": "opening" } },
      { "label": "Evening", "target": { "entry": "ch1", "anchor": "evening" } }
    ] },
    { "label": "Notes", "target": { "entry": "notes" } }
  ]
}
```

The reader plays ch1 once. Selecting Evening jumps inside it. An omitted
anchor means the start of the entry. Resolve an anchor to a UTF-16 offset
through the target's projection. Use the same target shape for links between
documents. If an anchor disappears, offer the entry start. If an entry is
missing, skip its broken target and keep valid children accessible. The entry
list remains usable even when the entire contents tree is unreadable.

Keep the existing Folder and Entry IDs. Two imports of the same EPUB are
independent library items. A content hash cannot identify a user's copy.

- A book has a title, optional credits, default language, cover resource,
  source descriptor and ordered tree of contents.
- A source descriptor records the format, source file hash, importer version
  and a reference to the retained original when available.
- Each chapter belongs to one book. Existing library ordering defines reading
  order. The importer follows the EPUB spine, including text outside the TOC.
- A contents item has a label, optional target and ordered children. A target
  points to an entry and an anchor within it. Several items can target one
  chapter. A group can have children without its own target.
- A source reference associates a source path and optional fragment with a
  chapter range or anchor. One file may span chapters and vice versa. Resolve
  internal links after all chapters have identities.
- Resources have book-local IDs, media types and content hashes. Nodes refer
  to IDs. Device paths and extracted archive paths stay out of the document.
  Missing images retain their alt text and captions.

## Chapter document v1

The document is an ordered tree. Containers own blocks, text blocks own
inline content, and text runs carry marks. Child order defines reading order.
Use explicit node kinds and versioned fields. The JSON below illustrates the
logical format; it is also the starting codec (see [Storage](#storage)).

```json
{
  "version": 1,
  "language": "en",
  "blocks": [
    {
      "kind": "heading",
      "level": 1,
      "anchor": "opening",
      "inlines": [{ "text": "Dawn" }]
    },
    {
      "kind": "paragraph",
      "inlines": [
        { "text": "🌅 " },
        { "text": "Bonjour", "language": "fr", "marks": ["emphasis"] },
        { "text": "!" },
        { "kind": "noteRef", "label": "¹", "target": "n1" }
      ]
    }
  ],
  "notes": {
    "n1": [
      { "kind": "paragraph", "inlines": [{ "text": "A greeting." }] }
    ]
  }
}
```

| Family | Examples | Meaning to preserve |
|---|---|---|
| Containers | Section, quotation, list, list item | Nesting, list kind and start number |
| Text blocks | Heading, paragraph, verse, code, caption | Heading level, intentional breaks, preserved whitespace |
| Inline content | Text, link, note reference, hard break, anchor | Literal text, target, label, language and anchor ID |
| Marks | Emphasis, strong, superscript, subscript | Independent traits on a run |
| Figures | Image, caption | Resource ID, alternative description, caption blocks |
| Tables | Row, cell | Header role, row and column spans, cell blocks |
| Breaks | Scene break | A semantic boundary even if it has no printable text |

These are extension points. The first importer implements heading, paragraph,
quotation, list and list item with numbering style, emphasis and strong, link,
note reference and detached note, inline anchor, image (anchor and alternative
text) and scene break. For other
structures, retain readable descendants in order and report losses during
import. The original is needed to recover discarded information.

A list stores its kind, numbering style and start number, not generated labels.
`style` is `decimal` (the default and omitted), `lowerAlpha`, `upperAlpha`,
`lowerRoman` or `upperRoman`; the importer reads it from the source `type`.
A number a style cannot show, such as 0 in roman, uses decimal.

```json
{ "kind": "list", "ordered": true, "start": 3, "style": "lowerAlpha", "items": [ … ] }
```

An inline anchor, `{ "kind": "anchor", "id": "a17" }`, marks a place inside a
text block without text of its own. Contents entries and note targets in the
source often point at an `<a id>` or `<span id>` inside a paragraph; the importer
turns each into an inline anchor.

Anchor and note IDs are short ASCII IDs issued by the importer (`a17`, `n3`),
not copied from the source. Swift compares canonically equivalent strings as
equal, so non-ASCII IDs could merge. The source fragment of each ID is kept in
the source references. After import a duplicate anchor means a bug; the
projection still keeps the first in reading order as a safeguard.

Language and writing direction inherit from the nearest ancestor. Split runs
where marks change. Overlapping marks are represented by their combined set on
the shared run. Containers nest and siblings never cross. Links cannot nest.
Anchors are unique within their chapter. Use qualified targets for cross-chapter
references. A note body is stored once even when several references use it.

Preserve semantics independently of the reader theme. Font size, colors,
margins, pagination and the current line wrapping are presentation choices.
Exact reproduction of publisher CSS is outside this proposal.

### Detached notes

A note is detached into `notes` only when the source marks it explicitly:
EPUB 3 `epub:type` footnote, endnote or rearnote, or the ARIA roles
`doc-footnote` and `doc-endnote`, and a note reference in the same chapter
points to it. `<aside>` alone is not enough: many books use it for sidebars,
boxes and pull quotes. A marked note without a reference stays in the main flow.

Notes in another file than their reference stay in that file's chapter. A
separate "Notes" chapter remains an ordinary chapter. A reference to it stays a
note reference with a qualified target, an entry and an anchor, when the source
marks it as one (`epub:type="noteref"` or role `doc-noteref`). An unmarked link
stays an ordinary link. Moving such notes into the referring chapters needs
re-conversion and is decided later.

## BookDocument

What an importer produces, whatever the source format. It lives in `Packages/BookImport` and has no SwiftData or UI
dependency. The app turns it into a `Folder`, its entries and the manifest, all or nothing.

| Part | Content |
|---|---|
| Metadata | Title, credits (name and role), default language |
| Cover | A resource ID, when the source has one that can be read |
| Contents | A tree of items: label, optional target (chapter and optional anchor), ordered children |
| Chapters | In reading order: ID, title, whether it is primary, and a chapter document |
| Resources | ID, media type, SHA-256 of the bytes, and the path of the file in the source archive (never the bytes) |
| Source references | Source path and optional fragment → chapter and anchor, or chapter and detached note |
| Source descriptor | Format, SHA-256 of the source file, importer version |

- **IDs are temporary.** Chapter IDs (`c1`, `c2`, …) and resource IDs (`r1`, …) are valid inside one `BookDocument`
  only. Links between chapters, contents targets and source references use them; the app replaces them with entry IDs
  and book-local resource IDs when it saves the book. Anchor and note IDs (`a17`, `n3`) are issued per chapter and
  stay as they are.
- **A chapter is a document of the reading order, or a part of one.** For EPUB, one chapter per spine item, unless the
  contents split it (see [Order and content](#epub-import)). Several contents items can target one chapter, each with
  its own anchor. A source document the format calls auxiliary (`linear="no"`) keeps its place and has `isPrimary == false`. It stays visible in the
  chapter list; continuous playback and generating ahead skip it (see
  [books-playback.md](books-playback.md#next-entry)).
- **A chapter's title** is the label of the first contents item that targets its start, else the first item that
  targets it, else its first heading, else a first block that is a paragraph set entirely in bold (`<b>` or `<strong>`), at
  most 60 characters and not ending in a full stop, else none. It is a convenience: the contents tree stays the truth.
- **Resources are stored once per source path.** Only files a chapter or the cover uses are imported (images);
  fonts, styles and scripts are not. An image whose file is missing or unreadable keeps its node, its resource ID
  and its alternative text; the ID names no resource and the import report says so.
- **Source references** let a later feature (re-conversion, search results, links from outside) find a source
  location again. Several fragments can lead to one anchor, because the importer issues one anchor per position. A
  fragment that names a detached note leads to its note ID. A reference without an anchor means the start of the
  chapter.
- **The source descriptor** has the format, the hash of the whole file and the importer version. The version is
  informational.
- `BookDocument.issues()` checks the structure: unique chapter IDs, every link, note reference, contents target and
  source reference pointing at an existing chapter and anchor, every resource matching its hash, and each chapter
  document's own issues. A finished import has none.

An import returns the book together with an `ImportReport`: per chapter its ID, source path, title, text length,
notes length and block count, and a list of issues. An issue is a **loss** (information the book had is not in the
result or is reduced to readable text), a **warning** (the source was inconsistent and was repaired) or a **note**
(nothing lost). Equal issues of one file are merged with a count. Nothing in the report stops an import.

## EPUB import

The rules of the importer in `Packages/BookImport`. Version 1.

**Reading.** `container.xml` → package document → spine documents, through ZIPFoundation. XHTML is parsed by
`XMLParser` alone. A document that does not parse is an error naming the file, the line and the column; the importer
repairs nothing by guessing.

Named entities of XHTML 1.0 (the lat1, symbol and special sets: `&nbsp;`, `&mdash;`, `&eacute;`, …) work with any
DOCTYPE or none. `XMLParser` drops a reference to an entity declared in a DOCTYPE without substituting it, and
substituting it needs `shouldResolveExternalEntities`, which also loads external DTDs and entities from an untrusted
file. So before parsing the importer rewrites each such reference in the content as a numeric character reference
(`&nbsp;` → `&#160;`), outside comments, CDATA and processing instructions, and leaves the DOCTYPE as written. Any
other named reference, except the five XML entities, is an error with the file's path, line and column. The importer
checks this itself: under a DOCTYPE, `XMLParser` drops an undeclared reference without reporting an error. A DOCTYPE
that declares entities of its own is an error too (the parser would lose their text silently). A document in UTF-16
is not rewritten: any named reference in it except the five XML ones is an error.
Whether a tolerant parser is needed beyond this is decided on real books.

**Order and content.**

- The spine defines the order and the content. The contents (EPUB 3 navigation document, else NCX) define navigation
  and where one file is split into chapters. Text outside the contents is never dropped. A damaged contents file is
  reported and the other form is tried; without contents the chapter list stays. Contents are damaged when three or more items with different labels
  lead to the start of one file without a fragment (two are common: "Part One" and "Chapter One").
- A spine document is split into chapters where two or more contents items lead to different top-level blocks of it. An
  item that leads into the document is a chapter, and the items nested under it are sections that split nothing. An
  item without a place in the document (a group without a link, a missing fragment, a link to another file) leaves
  the split to its children. Text before the first such item is a chapter of its own. The parts share the
  document's `linear` value. A detached note goes to every part that references it; its source reference leads to
  the first.
- A spine document listed twice is kept once. A spine item that is an image becomes a chapter with one image block.
  A spine item of another media type becomes an empty chapter and a loss.
- A contents item that targets a file outside the spine keeps its label and children and has no target. A missing
  fragment targets the start of the chapter and is a warning.

**Text.**

- The XML parser decodes character references once. `&amp;amp;` becomes the five characters `&amp;`. Text is stored as
  decoded.
- Source white space is resolved before runs are created, as HTML does: a run of ASCII white space (space, tab, LF,
  CR, FF) is one space; none at the start of a text block, before a line break or at its end. A no-break space is an ordinary
  character and stays as written. A soft hyphen (U+00AD) is a hyphenation hint, not text: it is removed (it would split
  words for search and speech), and the report notes how many were removed. A line break at the end of a block is dropped; `pre`
  keeps its spaces and its line breaks become hard breaks.
- Text directly inside a container, between blocks, becomes a paragraph. A block without text is dropped; its
  anchors move to the next block.
- Hidden text is omitted and counted as a loss: an element with `hidden`, or with `display:none` or
  `visibility:hidden` in its `style`. Style sheets are not evaluated.
- Marks: `em`, `i`, `cite`, `dfn`, `var` → emphasis; `b`, `strong` → strong. A link contains runs only. An image
  inside a text block ends that block and becomes a block of its own.
- Language comes from `xml:lang` and `lang`. A block or run carries a language only where it differs from what the
  tree already implies.

**Anchors.**

- Every element with an `id` gets an anchor, and its fragment is recorded in the source references. IDs are ASCII,
  issued per chapter in the order the nodes are finished (`a1`, `a2`, …; notes `n1`, `n2`, …).
- `<a id>`, `<span id>` and any other inline element with an `id` become inline anchors where they stand. An `id` on
  a block element, a list item or a container becomes the anchor of that block or item; an `id` on a container
  without a node of its own, or on something that was dropped, leads to the next block. Ids left at the end of a
  chapter lead to its last block. `id`s on `html` and `body` lead to the start of the chapter.
- A repeated `id` keeps the first and is a warning.

**Lists and blocks.** `ol` reads `type` (`1`, `a`, `A`, `i`, `I`) as the numbering style and `start` as the first
number. `reversed` and `li value` are not kept and are losses. `blockquote` becomes a quotation, `hr` a scene break,
`h1`–`h6` headings, an `img` or an SVG `image` an image block. Other structures keep their readable descendants in
order and are losses: tables (cells become blocks), definition lists, `sup`, `sub`, `code`, `pre` and similar
formatting, objects and unknown elements. Style sheets and fonts are ignored.

**Notes and links.**

- A note is detached only when its element has `epub:type` footnote, endnote or rearnote, or the role `doc-footnote`
  or `doc-endnote`, has an `id`, and a link with visible text elsewhere in the same document points to it. `<aside>`
  alone is not a mark. A marked note nobody links to stays in the main flow. A note nested in another note stays in
  that note.
- A link to a detached note of the same chapter is a note reference, with the link's visible text as its label,
  whether or not the link is marked `noteref`. Its label is emitted once.
- A note in another file stays in that file's chapter. A link marked `noteref` that points to it is a note reference
  with a qualified target; an unmarked link is an ordinary link.
- Links inside the book are resolved after every chapter has its IDs. A link to the same chapter is an anchor target;
  to another chapter, an entry and anchor, or only the entry when the link has no fragment. A link whose fragment is
  missing targets the start of the chapter (warning). A link to a detached note of another chapter targets the
  chapter's start (loss). A link to a file outside the reading order, a path that leaves the archive or an
  unsupported scheme keeps its text and is dropped as a link (loss or warning). `http`, `https`, `mailto`, `tel` and
  `ftp` links are external.
- An unresolvable qualified note reference degrades to a link to the start of the chapter, and its label stays.

**Untrusted input.**

- An archive entry whose path is absolute, contains `..` that leaves the archive, a backslash path with the same
  effect or a NUL refuses the whole import. So does a manifest path that leaves the archive. A reference inside a
  document that leaves the archive (an image source, a link) is a warning and is skipped.
- `ImportLimits` bounds the unpacked size: the sum of the declared sizes, one entry's declared size, the entry count
  and the nesting of a document are checked up front or while parsing; the bytes actually read are counted as they
  arrive, so a declared size that lies cannot defeat the limit. Defaults: 512 MiB in total, 128 MiB for an entry,
  20,000 entries, 256 levels of nesting. Nothing is written to disk.
- `META-INF/encryption.xml` with only font obfuscation (IDPF and Adobe algorithms) does not stop the import. DRM is
  reported only for a document of the reading order that is listed as encrypted and does not parse, because its text
  cannot be read. A listed document that parses is imported with a note. An encrypted image is a missing resource.

## One text coordinate system

Every text scope has a single canonical character sequence. The reader, notes,
selection, search and speech alignment use its UTF-16 coordinates. The main
flow is the default scope. Each detached note has its own scope.

### TextProjection

One pass over the content produces the text and every range in it, so they
cannot diverge through different text processing:

```swift
struct TextProjection {
    let text: String
    let blocks: [BlockRange]
    let inlines: [InlineRange]
    let anchors: [AnchorID: Int]
    let textHash: String
}
```

It is built from either content kind. A Markdown entry projects
`MarkdownTextHelper.cleanText(body)` with the inline ranges of its formatting.
A document entry projects its tree by the rules below. The reader, search,
notes, position and speech read the projection, never `body` directly.

Projections are derived data. Each scope is projected and cached separately,
keyed by content kind, scope, `contentHash` and projection version.
`contentHash` is `bodyHash` for Markdown content and `documentHash` for a
document; the content kind keeps the two from colliding. Rebuild on a miss. A long chapter must not be projected again on
every access, as `displayedText` does today.

The reader builds its attributed string from the projection, the document's
marks and block kinds. Its string equals the projection exactly:
`attributedString.string.utf16.elementsEqual(projection.text.utf16)`. Styling
never inserts or removes characters.

An address consists of entry ID, scope, projection version, text hash and a
UTF-16 offset. A range adds a length and excludes its end. Shared fields can be
stored once per collection of ranges.

### Text identity

Stored coordinates are portable only between equal texts. The text identity of
a scope is its projection version and `renderedTextHash`. The entry stores the
identity of its current main flow; positions, notes and timings record the
identity they were made in. Sync and backup carry it with them.

| Coordinate | Recorded identity | On mismatch with the entry's current identity |
|---|---|---|
| `textOffset` | Sent with the position | Not applied; the plan's rules for changed text apply |
| A book's reading place | Of its chapter, stored and sent with the place | A peer's or a backup's is not taken; a local one opens its chapter's start ([plan](books-plan.md#a-books-reading-place)) |
| `Note` range | When the note was created or last re-anchored | Re-anchored by its quote and nearby text; kept unresolved without a verified match |
| `WordToken` ranges | Of the text the audio was generated or aligned for, together with the audio identity | Timings are stale: see below |
| Contents and link anchors | None: resolved through the current projection | Fall back to the entry start |

The same check serves Markdown and document entries. A change of formatting that
keeps the text keeps every coordinate; a different text never receives one.
Neither `bodyHash` nor `documentHash` decides it. Until `renderedTextHash` is
stored, the Phase 1 code compares `bodyHash`, which is stricter.

Word timings are current only when both their audio identity (`audioHash`) and
their text identity match the entry's. Only current timings are used to
highlight words, to find the time of a text position and to convert seconds to
`textOffset` or back. Stale timings count as absent for all three: highlighting
is off, and seconds and text positions are kept apart until current timings
arrive. The seconds still play the audio they were measured in. This happens,
for example, when an imported recording is kept through an edit of its text, or
when new audio arrives before its timings.

### Projection v1 rules

1. Visit the scope's text blocks in reading order. Join consecutive text blocks
   with one LF, including empty blocks. Containers add no extra separators.
   Visit table cells in row order, once per originating cell.
2. Concatenate runs literally. A hard break emits LF. Do not trim, collapse
   whitespace or normalize Unicode during projection. Importers resolve source
   whitespace before creating runs.
3. An ordered list item emits its number and delimiter followed by one space,
   for example `3. `, at the start of its first text block. The number follows
   the list's style (`3.`, `c.`, `III.`) and starts at its `start` (default 1).
   The label is part of the text and of that block's range: copying includes
   it, and speech may skip or read it through the speech plan. It also has its
   own inline range of kind `listLabel`, under the item's path, so the reader
   can style it and speech can skip it without recomputing. Unordered bullets
   emit nothing. If the first text block of an item lies in a nested ordered
   list, the labels follow each other (`5. 1. x`). An item without any text
   block emits no label but still takes its number.
4. Emit visible link and note labels once. Project detached notes in their own
   scopes. Exclude image descriptions and decorative content. Captions are
   ordinary text blocks. Anchor non-text objects at the current offset and
   distinguish coincident objects by node identity. An object without text
   (image, scene break, empty container) sits at the end of the text so far,
   before the separator of the next text block, so it belongs to no block. An
   inline anchor records its offset and an empty inline range.
5. Record block and inline ranges during the same traversal. The separator
   between blocks belongs to neither leaf. A container spans its descendants.
   Wraps, font changes and hiding a note popup never shift coordinates.

The example yields `Dawn\n🌅 Bonjour!¹` in the main flow and `A greeting.` in
scope n1.

| Content | UTF-16 range |
|---|---|
| Heading | [0, 4) |
| Paragraph | [5, 17) |
| Bonjour | [8, 15) |
| Note reference | [16, 17) |

The emoji occupies two UTF-16 units. Validate bounds and Unicode boundaries
before using ranges. Snap user selections to grapheme boundaries. An image-only
chapter can have length zero and still be navigable by entry and anchor.

### Scopes in the MVP

The document stores detached notes from the first import. The MVP uses only
the main flow in every subsystem except a simple note view.

| Subsystem | MVP | Later |
|---|---|---|
| Document storage | Main flow and detached notes | — |
| Reading position, `textOffset` | Main flow | — |
| Speech and `WordToken` | Main flow | Reading notes aloud |
| User notes and selection | Main flow | Inside detached notes |
| Search | Main flow | Inside detached notes |
| Note references | Tapping one shows the note in a read-only sheet | Popups with selection and links |
| Ordinary internal links | Stored with resolved targets, not followed | Followed, with a way back |

The note sheet shows, for a reference within the chapter, the detached note's
scope. For a qualified reference to another chapter, it shows the block or
container that carries the target anchor, taken from that chapter's main-flow
projection; for an EPUB note this is usually its `aside` or list item. The
reader does not navigate and the reading position does not move. A reference
whose target cannot be resolved is shown as plain text and does nothing. Back
links from a notes chapter are ordinary links.

Existing `textOffset`, `Note` ranges and `WordToken.nsRange` have no scope
field: they always mean the main flow. A field for the scope is added when a
subsystem first supports notes.

## Content identity and changes

| Identity | What it protects |
|---|---|
| bodyHash | Exact Markdown of a Markdown entry |
| documentHash | Versioned tree including marks, links and resource references |
| contentHash | `bodyHash` or `documentHash`, by content kind |
| renderedTextHash | Exact projected text in a scope; with the projection version, the text identity |
| speechInputHash | Effective spoken content, relevant semantics and synthesis settings |
| audioHash | Exact audio bytes to which seconds and timings belong |

Define deterministic field ordering and encoding before exchanging document
hashes. The codec writes compact JSON with sorted keys. `documentHash` is the
hash of the stored bytes, never of a fresh serialization: the encoder's output
for the same tree may differ between OS versions, and the bytes are what travel
by sync and backup. `renderedTextHash` is SHA-256 of the UTF-8 text in lowercase
hex, the same as `bodyHash`; the projection version is stored beside it. A
change of emphasis can leave all text ranges valid. Changing the language can
invalidate speech while preserving those same ranges.

An imported document is immutable in the MVP. Its chapters cannot be edited,
and no merge of two edited trees is needed. Re-conversion or a fix of a
conversion error later creates a new document revision with its own hash,
and positions and notes move to it only by a verified match.

Keep the existing text-first [position rules](books-plan.md#position-and-progress),
with the main-flow projection as the rendered text. A note view does not move
the main reading position. On a changed projection, remap annotations only with
a verified match, using source anchors and nearby text where available.
Preserve unresolved notes and their original references. Never carry a numeric
offset blindly across a new conversion.

Markdown entries stay editable. An edit changes `bodyHash` and its projection,
and the plan's rules for changed text apply.

## Storage

Encode documents and the manifest as versioned JSON through `Codable`. JSON is
easy to debug, compare in fixtures and export. Compression can come later under
a new document version.

A chapter's document lives in a SwiftData model of its own, reached from the
entry through a to-one relationship with a cascade delete. The entry keeps the
small fields: title, order, `renderedTextLength`, `documentHash`. An import is
one save, so the store and the documents cannot disagree.

Lists, the book screen, progress and the sync manifest never touch that
relationship: touching it loads the document. Word timings follow the same rule
and move from `Entry.tokens` into the same kind of model.

Measured on two real books of 300 and 382 chapters ([measurements](../experiments/books/MEASUREMENTS.md#storage-of-chapter-documents)):

| Option | Listing all chapters | Verdict |
|---|---|---|
| `Data` on the entry | Loads every document (24 MB for 5.7 MB of JSON) | Rejected |
| `Data` with `.externalStorage` | The same: chapters stay below the size threshold (128–256 KiB) and are stored inline | Rejected |
| A file per chapter | About 3 MB | Works, but needs its own code for atomic import, sync, backup and orphans |
| A model of its own | About 3 MB, also with 256 KiB documents; faster to write than files | Chosen |

Opening a chapter takes about 8 ms in every option.

## Sync categories

| Category | Examples | Mechanism |
|---|---|---|
| Immutable content | Chapter documents, images | Transfer by hash; no merge |
| Retained original | Source EPUB | Not synced in the MVP; kept on the importing device and in its backups |
| Mutable user data | Position, notes, title, settings, resume entry | Merge as today: version and date, dated fields by their own date |
| Derived data | Projections, indexes, caches, temporary audio parts | Rebuilt locally; never synced or backed up |

A device that received a book by sync has no original. Deleting a book removes
the original wherever it exists. Whether originals sync is decided together with
re-conversion, which is the first feature that needs them on every device.

## Backup of document entries

- A backup holds every document entry's document, the book's resources and
  manifest, with content kind and `documentHash`, and the original when the
  device has it.
- Restore verifies every document and resource against its hash before changing
  anything. A missing or mismatched document refuses the restore, like a version
  mismatch. A book is restored whole or not at all.
- A local document with the same `documentHash` is not rewritten.
- A backup without the original never removes a local original. A backup with
  the original restores it only when the device has none.
- Positions are saved with their text identity, not `bodyHash`, and restored
  only onto the same identity, merged by date as other positions are.
- Notes are saved with their text identity and re-anchored on restore when it
  differs.
- Word timings travel with their audio and their text identity. A chapter's
  audio, generated or the user's, is saved whenever the device has its file.
  Projections and other derived data are never saved.

Markdown entries keep the Phase 1 backup rule (`bodyHash` with `textOffset`)
until `renderedTextHash` is stored; then both kinds use the text identity.

Dropping older peers does not remove conflicts between two current devices.
Positions and notes still merge, and a deletion stays distinguishable from a
file that is missing on one device.

## Attaching speech and audio

A book can be imported, searched, annotated and synced before anyone chooses
a voice. Keep three kinds of boundary independent.

| Boundary | Stored with | Lifetime |
|---|---|---|
| Paragraph, heading, inline language | Chapter document | Until the document changes |
| Sentence or group selected for reading | Optional local index or speech plan | Rebuild when text, rules or language change |
| Internal synthesis batch | Engine | One generation request |

A speech plan is an ordered list of spoken spans and pauses. Each span maps
spoken text back to one or more source ranges or an object anchor. Expansion,
omission and inserted pauses make a single constant offset insufficient.
For the example, skipping the note marker leaves the range of Bonjour intact.
Reading an image description can highlight the image by anchor.

### Target model: audio versions and parts

```
Entry
├── Content
├── Reading position
├── Notes
└── Audio versions
    ├── Original recording
    ├── Kokoro, voice A
    └── Phonon, voice B
          └── Parts
```

An audio version belongs to an entry. It records its origin (imported or
generated), text revision when known and synthesis settings when applicable.
A version may contain a single complete file or independently available parts.
One book, one chapter, one set of notes and one text position serve every
version.

Each part records source coverage, file identity, duration, and optional word
timings with source ranges and times relative to that file. Generated parts
also record their effective speech input hash, including context that affects
their sound. Keep coverage explicit even when timings are absent. An unaligned
imported recording can have unknown coverage and still play by time.

For example, a listener starts halfway through a chapter. Only the middle
part exists. The position is still a chapter text offset. A second device
can resume from that text without having the part. No chapter-wide timestamp
can be inferred from the middle part alone.

- Save exact seconds only with the matching file identity. Keep partial-file
  seconds local until the sync format can identify the part unambiguously.
- When assembling a complete file, derive timings from actual output boundaries,
  verify them, then publish file and timings together through AudioLibrary.
- A changed voice or reading rule leaves the document, notes and reading
  position intact.
- Keeping older versions is a storage policy, not automatic: old generations
  are not all kept forever.
- File availability is local. Eviction never deletes a peer's copy. Temporary
  parts and indexes stay out of backup and sync. Preserve the existing
  [data policy](books-plan.md#data-policy) for complete recordings.

Whether parts become SwiftData rows or persistent files is decided when
partial audio is designed.

### MVP

- One active audio version per entry, stored in the existing fields
  (`audioFileURL`, `audioHash`, `tokens`). No `AudioVersion` entity yet.
- Generation produces whole chapters only. Starting from a chosen place
  generates the whole chapter, then plays from that place.
- Sync exchanges whole files, as today. Partial audio is neither published as
  an entry's file nor its timings as chapter-wide tokens.

## Adoption and verification

1. Verify that a standalone entry, a podcast folder and a book can coexist.
   Change the show cover, move an episode and follow two TOC links into one
   chapter. Verify playback visits that chapter once in reading order.
2. Specify the projection and fixtures before writing the importer.
   Include combining marks, surrogate pairs, RTL, whitespace, ordered lists
   with a start number, repeated note references, marked and unmarked
   `<aside>`, nested lists and image-only chapters.
3. Round-trip documents through the codec and regenerate identical text,
   ranges and targets. The reader's attributed string equals the projection.
4. Sync and restore each check the versions listed for them in
   [Versions](#versions) and refuse with a message before anything changes. A
   store that fails to open is reported, not deleted.
5. Test sync and restore with missing resources, missing audio, local eviction
   and different voices on two devices. An unchanged document is not sent again.
   A position, note or timing for another text identity is not applied as is.

## Decisions still open

- Should completed partial recordings eventually transfer between devices?
  That requires a versioned manifest and conflict rules for overlapping parts.
- Should original source files sync? Not in the MVP; decided with re-conversion.
- Should a separate notes chapter be split into detached notes of the
  referring chapters on re-conversion?
