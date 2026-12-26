"""Offline regression check for the packaged Swift worker, OCR plugin and model files."""

from io import BytesIO
from pathlib import Path
import subprocess

from PIL import Image, ImageDraw, ImageFont
import img2pdf
import pikepdf

work = Path("/work")
source = work / "source.pdf"
result = work / "result.pdf"
font = ImageFont.truetype("/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf", 44)


def sheet(value=252):
    return Image.new("L", (2480, 3508), value)


def jpeg(page):
    data = BytesIO()
    page.save(data, format="JPEG", dpi=(300, 300), quality=90)
    return data.getvalue()


def process(pages, engine=None):
    source.write_bytes(img2pdf.convert([jpeg(page) for page in pages]))
    result.unlink(missing_ok=True)
    subprocess.run([
        "scannerserver-worker", "process-job", "--remove-blank-pages", "--",
        *(["--ocr-engine", engine] if engine else []),
        "-l", "deu+eng", "--rotate-pages",
        "--rotate-pages-threshold", "2.0", "--deskew", "--jobs", "1",
        "--optimize", "1", str(source), str(result),
    ], check=True)
    subprocess.run(["qpdf", "--check", str(result)], check=True)
    with pikepdf.open(result) as pdf:
        return len(pdf.pages)


def text(page):
    value = subprocess.check_output([
        "pdftotext", "-f", str(page), "-l", str(page), str(result), "-"
    ], text=True)
    return "".join(value.lower().split())


note = sheet()
ImageDraw.Draw(note).text((250, 560), "Bezahlt am 26.12.2026", fill=50, font=font)
tick = sheet(245)
ImageDraw.Draw(tick).line([(480, 620), (518, 656), (580, 561)], width=4, fill=219)
turns = [note.rotate(-angle, expand=True) for angle in (0, 90, 180, 270)]
# Nearby dust crosses tile boundaries and can acquire a halo during PDF optimization.
dust = sheet()
for x, y in [(1233, 2442), (1227, 2454)]:
    ImageDraw.Draw(dust).ellipse((x, y, x + 2, y + 2), fill=90)
assert process([sheet(), *turns, sheet(245), dust, tick]) == 5
for number in range(1, 5):
    assert "bezahlt" in text(number), f"unreadable payment note on page {number}"
    # The PDF text layer alone cannot verify the orientation of the visible scan.
    raster = subprocess.check_output([
        "pdftoppm", "-singlefile", "-f", str(number), "-scale-to", "800", "-gray", str(result)
    ])
    with Image.open(BytesIO(raster)) as page:
        assert page.width < page.height
        assert page.crop((40, 100, 220, 180)).getextrema()[0] < 160, f"misoriented page {number}"
# The last output page must actually contain the faint pen stroke.
raster = subprocess.check_output([
    "pdftoppm", "-singlefile", "-f", "5", "-r", "300", "-gray", "-x", "460", "-y", "540",
    "-W", "150", "-H", "150", str(result)
])
with Image.open(BytesIO(raster)) as tick_region:
    assert tick_region.getextrema()[0] < 230
print("All four payment notes and the faint check mark survived. All three blanks were removed.")

# Streaming jobs process a single side. The document assembler owns keep-one.
assert process([sheet(245)]) == 0

invoice = sheet()
draw = ImageDraw.Draw(invoice)
for row, line in enumerate([
    "Rechnung 00129478", "Lieferdatum 24.12.2026",
    "Artikel und Menge", "01  Büroklammern  2", "02  Ölfilter  1",
    "Rechnungsbetrag 64,91 EUR", "Vielen Dank für Ihren Einkauf.",
]):
    draw.text((260, 350 + 100 * row), line, fill=40, font=font)
assert process([invoice.rotate(-90, expand=True)], "rapidocr") == 1
assert "rechnung" in text(1)
print("RapidOCR produced a searchable invoice offline.")
