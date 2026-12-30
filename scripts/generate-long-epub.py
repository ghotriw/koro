#!/usr/bin/env python3
"""Rebuild the reader UI test book with deterministic, original paragraphs."""

from pathlib import Path
from random import Random
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

book = Path(__file__).resolve().parents[1] / "apple/UITests/Long.epub"
chapters = range(1, 101)
choose = Random(923).choice
places = "bridge harbor orchard meadow mill garden station lighthouse market quarry marsh square".split()
colors = "blue green silver red brown yellow white orange violet grey".split()
objects = "lantern basket notebook compass scarf flag kettle umbrella map ladder".split()
weather = ["a light rain", "the morning mist", "a cold breeze", "the midday sun", "the evening shadows"]
actions = ["drew a sketch of", "wrote a note about", "took a photograph of", "stopped to examine"]


def paragraph(day, number):
    return (
        f"<p>Day {day}, stop {number}. Near the {choose(places)} we found a {choose(colors)} {choose(objects)}. "
        f"Despite {choose(weather)}, we {choose(actions)} the {choose(places)} "
        f"and followed the path towards the {choose(places)}.</p>"
    )


with ZipFile(book, "w") as archive:
    def add(name, content, compression=ZIP_DEFLATED):
        archive.writestr(ZipInfo(name), content.encode(), compress_type=compression)

    add("mimetype", "application/epub+zip", compression=0)
    add("META-INF/container.xml", """<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
<rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>""")
    items = "".join(f'<item id="c{i}" href="{i}.xhtml" media-type="application/xhtml+xml"/>' for i in chapters)
    spine = "".join(f'<itemref idref="c{i}"/>' for i in chapters)
    add("book.opf", f"""<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="id">urn:uuid:47326f7f-9bb9-4cf6-a8aa-57092b0ad7ad</dc:identifier>
<dc:title>A Hundred Days on Foot</dc:title><dc:language>en</dc:language>
<meta property="dcterms:modified">2026-12-30T00:00:00Z</meta></metadata>
<manifest><item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>{items}</manifest>
<spine>{spine}</spine></package>""")
    links = "".join(f'<li><a href="{i}.xhtml">Day {i}</a></li>' for i in chapters)
    add("nav.xhtml", f"""<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<head><title>Contents</title></head><body><nav epub:type="toc"><ol>{links}</ol></nav></body></html>""")
    for i in chapters:
        text = "\n".join(paragraph(i, n) for n in range(1, 81))
        add(f"{i}.xhtml", f"""<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Day {i}</title></head>
<body><h1>Day {i}</h1>{text}</body></html>""")
