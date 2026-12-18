#!/bin/sh
# Rebuilds TestBook.epub and the three short audio files. Run from anywhere; needs macOS `say` and python3.
# The audio says the text of its chapter; word timings are not stored (see docs/books-library.md, "Test book with audio").
set -eu
cd "$(dirname "$0")"

python3 -I - <<'PY'
import zipfile

chapters = {
    "one.xhtml": ("The First Chapter", ["Rain fell on the harbor all night.", "By morning the boats were quiet."]),
    "aside.xhtml": ("A Side Note", ["This auxiliary chapter is skipped by continuous playback."]),
    "two.xhtml": ("The Second Chapter", ["The tide came in slowly.", "Nobody on the pier said a word."]),
    "three.xhtml": ("The Third Chapter", ["A new voice arrives after the wait.", "Then the story ends."]),
}

def page(title, paragraphs):
    body = "".join(f"<p>{p}</p>" for p in paragraphs)
    return (f'<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" '
            f'xmlns:epub="http://www.idpf.org/2007/ops"><head><title>{title}</title></head>'
            f'<body><h1 id="top">{title}</h1>{body}</body></html>')

with zipfile.ZipFile("TestBook.epub", "w") as z:
    z.writestr(zipfile.ZipInfo("mimetype", (2020, 1, 1, 0, 0, 0)), "application/epub+zip", zipfile.ZIP_STORED)
    def add(name, data):
        z.writestr(zipfile.ZipInfo(name, (2020, 1, 1, 0, 0, 0)), data, zipfile.ZIP_DEFLATED)
    add("META-INF/container.xml",
        '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
        '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
    items = "".join(f'<item id="{n[:-6]}" href="{n}" media-type="application/xhtml+xml"/>' for n in chapters)
    items += '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
    spine = "".join(f'<itemref idref="{n[:-6]}"{" linear=\"no\"" if n == "aside.xhtml" else ""}/>' for n in chapters)
    add("OEBPS/content.opf",
        '<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">'
        '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">urn:uuid:koro-test-book</dc:identifier>'
        '<dc:title>Test Book With Audio</dc:title><dc:language>en</dc:language><dc:creator>Koro Fixtures</dc:creator></metadata>'
        f'<manifest>{items}</manifest><spine>{spine}</spine></package>')
    toc = "".join(f'<li><a href="{n}">{t}</a></li>' for n, (t, _) in chapters.items())
    add("OEBPS/nav.xhtml",
        '<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
        f'<head><title>Contents</title></head><body><nav epub:type="toc"><ol>{toc}</ol></nav></body></html>')
    for name, (title, paragraphs) in chapters.items():
        add(f"OEBPS/{name}", page(title, paragraphs))

# The text each audio file speaks: the chapter's projected text (heading, then paragraphs).
for name, (title, paragraphs) in chapters.items():
    open(f"/tmp/koro-fixture-{name[:-6]}.txt", "w").write("\n\n".join([title] + paragraphs))
PY

for chapter in one two three; do
    say -v Samantha -o "$chapter.m4a" --data-format=aac -f "/tmp/koro-fixture-$chapter.txt"
    rm "/tmp/koro-fixture-$chapter.txt"
done
rm -f /tmp/koro-fixture-aside.txt
