"""Independent structural and raster checks of test/drive_pdf/silent_pdf_test.dart.

Run with Python 3, pypdf, Pillow and pdftoppm. Only reads generated fixtures.
"""
import json
from pathlib import Path
import subprocess
import sys

from PIL import Image
from pypdf import PdfReader

folder = Path(sys.argv[1])
original = PdfReader(folder / "original.pdf")
result = PdfReader(folder / "annotated.pdf")
order = [2, 0, None, 3, 1, 0]
assert len(result.pages) == len(order)
observed = []
for i, n in enumerate(order):
    output = result.pages[i]
    operators = output.get_contents().get_data()
    assert b" c" in operators and b" gs" in operators
    assert b" Do" not in operators
    if n is not None:
        source = original.pages[n]
        assert source.extract_text() == output.extract_text() == f"Topic {n+1} vector text"
        assert source.mediabox == output.mediabox
        assert source.cropbox == output.cropbox
        assert source.rotation == output.rotation
        assert source.get_contents().get_data() in operators
    else:
        assert output.rotation == 0 and output.mediabox == output.cropbox
        assert (output.mediabox.width, output.mediabox.height) == (440, 300)
    name = folder / f"page-{i+1}"
    subprocess.run(["pdftoppm", "-r", "110", "-cropbox", "-f", str(i+1), "-l",
                    str(i+1), "-singlefile", "-png", str(folder / "annotated.pdf"),
                    str(name)], check=True)
    with Image.open(name.with_suffix(".png")) as img:
        width, height = img.size
        red = img.getpixel((width//4, round(height*.15)))
        marker = img.getpixel((width//4, round(height*.35)))
        assert red[0] > 240 and max(red[1:]) < 20, (i, red)
        assert min(marker[:2]) > 210 and 120 < marker[2] < 185, (i, marker)
        observed.append(dict(page=i+1, source_index=n, rotation=output.rotation,
                             points=[float(output.cropbox.width), float(output.cropbox.height)],
                             text=output.extract_text(), ink=red, highlight=marker))
image = PdfReader(folder / "image-layer.pdf").pages[0]
assert image.extract_text().splitlines() == original.pages[1].extract_text().splitlines()
assert original.pages[1].get_contents().get_data() in image.get_contents().get_data()
assert b" Do" in image.get_contents().get_data()
summary = json.dumps(observed, indent=2)
(folder / "independent-checks.json").write_text(summary + "\n", encoding="utf-8")
print("PASS: 6 pages, 4 rotations, imported content, overlay, alpha and text")
