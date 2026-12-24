/// Markdown that exercises the offsets: surrogate pairs, combining marks, right-to-left text, emoji sequences and
/// nested or unusual formatting.
nonisolated let markdownFixtures = [
    "",
    "plain text",
    "**bold** and *italic* and ***both***",
    "**bold *nested* more**",
    "📖 **мир**",
    "𝄞 **clef** 😀 *smile*",
    "e\u{301} *e\u{301}* **a\u{308}**",
    "**مرحبا** بالعالم\nשלום *עולם*",
    "👨‍👩‍👧 *family* 🇺🇦 **flag**",
    "line one\n\nline *two*\n  indented",
    "\\*escaped\\* and `code` and [link](https://example.com)",
    "**unclosed and [broken",
    "   leading and trailing   ",
    "~~struck~~ ^super^ _under_",
]
