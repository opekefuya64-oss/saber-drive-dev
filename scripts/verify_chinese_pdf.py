"""Independently verify only the generated files of phase6_chinese_probe.dart.

Python 3.10+, pypdf, Pillow, PyMuPDF and Poppler's pdftoppm. Does not write
anything to the supplied directory. Redirect stdout to keep the JSON results.
"""
from hashlib import sha256
from pathlib import Path
import io
import json
import subprocess
import sys
import tempfile

import pymupdf
from PIL import Image, ImageChops
from pypdf import PdfReader, PdfWriter
from pypdf.generic import NameObject

titles = ["向量加法", "向量的差", "数乘与方向", "正交投影"]
phrases = ["平行四边形法则", "从一个终点到另一个终点", "负数使向量反向", "沿垂线投到水平轴上"]
cases = {"ordered": [0, 1, 2, 3], "repeated": [3, 0, 0, 1, None, 2, 3]}


def raster(source, doc, i, engine):
    if engine == "MuPDF":
        pix = doc[i].get_pixmap(matrix=pymupdf.Matrix(2, 2), alpha=False)
        return Image.frombytes("RGB", (pix.width, pix.height), pix.samples)
    with tempfile.TemporaryDirectory(prefix="saber-zh-") as root:
        stem = Path(root) / "sheet"
        cmd = ["pdftoppm", "-cropbox", "-r", "144", "-png", "-singlefile",
               "-f", str(i+1), "-l", str(i+1), str(source), str(stem)]
        subprocess.run(cmd, check=True)
        with Image.open(stem.with_suffix(".png")) as img:
            return img.convert("RGB")


def control_bytes(old, new):
    """Build a one-page control that only declares the graphics states.

    Keep every drawing operator at the original value. No pen or marker
    path, no application of the declared graphics states, no pixel editing.
    """
    assert "/ExtGState" not in old["/Resources"]
    writer = PdfWriter()
    page = writer.add_page(old)
    states = new["/Resources"].get("/ExtGState")
    if states:
        page["/Resources"][NameObject("/ExtGState")] = states.clone(writer)
    stream = io.BytesIO()
    writer.write(stream)
    stream.seek(0)
    rendered = PdfReader(stream).pages[0]
    assert old.get_contents().get_data() == rendered.get_contents().get_data()
    assert old.extract_text() == rendered.extract_text()
    return stream.getvalue()


def pixel_diff(before, after, pen, highlight):
    """Count every changed RGB triplet. Limit the two areas to the actual strokes."""
    assert before.size == after.size
    w, h = before.size
    a, b, c = ImageChops.difference(before, after).split()
    mask = ImageChops.lighter(a, ImageChops.lighter(b, c))

    def changed(im):
        return im.width*im.height-im.histogram()[0]

    def area(y, margin):
        return (int(.055*w), round(y*h)-margin, int(.60*w), round(y*h)+margin+1)

    red, yellow = area(.15, 13), area(.35, 26)
    lines = [changed(mask.crop(box)) for box in [red, yellow]]
    outside = changed(mask)-sum(lines)
    mask.paste(0, red)
    mask.paste(0, yellow)
    assert changed(mask) == outside
    assert (lines[0] > 0, lines[1] > 0) == (pen, highlight)
    if pen:
        r, g, b = after.getpixel((round(.53*w), round(.15*h)))
        assert r > 245 and max(g, b) < 10
    if highlight:
        r, g, b = after.getpixel((round(.53*w), round(.35*h)))
        assert r > 223 and g > 223 and 130 <= b <= 175
    return dict(red=lines[0], highlight=lines[1], outside=outside,
                outside_max=mask.getextrema()[1], exact_outside=(outside == 0))


def verify(folder):
    source = folder / "zh-original.pdf"
    before = PdfReader(source)
    assert len(before.pages) == 4
    summary = {"original": sha256(source.read_bytes()).hexdigest()}
    with pymupdf.open(source) as src:
        assert src.get_toc() == [[1, t, i+1] for i, t in enumerate(titles)]
        for name, order in cases.items():
            target = folder / ("zh-"+name+".pdf")
            after = PdfReader(target)
            results = []
            with pymupdf.open(target) as dst:
                assert len(after.pages) == len(dst) == len(order)
                toc = dst.get_toc()
                if name == "ordered":
                    assert toc == src.get_toc()
                # Imported pages do not carry the old document-level outline.
                # Record, but do not require, this current limitation.
                summary[name] = dict(sha256=sha256(target.read_bytes()).hexdigest(),
                                     size=target.stat().st_size, outline=toc, pages=results)
                for i, n in enumerate(order):
                    new = after.pages[i]
                    text = new.extract_text()
                    ops = new.get_contents().get_data()
                    # ProcSet can declare image support without drawing any images.
                    assert b" Do" not in ops and len(new.images) == 0
                    if n is None:
                        assert not text.strip() and not dst[i].get_text().strip()
                        assert b" c" in ops and b" gs" in ops
                        dims = [float(new.mediabox.width), float(new.mediabox.height)]
                        assert new.cropbox == new.mediabox
                        assert dst[i].rect == pymupdf.Rect(0, 0, 440, 300)
                        assert dims == [440, 300]
                        results.append({"source": None, "added_sheet": True,
                                        "points": dims})
                        continue
                    old = before.pages[n]
                    assert text == old.extract_text()
                    assert new.mediabox == old.mediabox and new.cropbox == old.cropbox
                    assert new.rotation == old.rotation == 90*n
                    assert src[n].get_text() == dst[i].get_text()
                    assert old.get_contents().get_data() in ops
                    assert not dst[i].get_images(full=True)
                    fonts = [row for row in dst[i].get_fonts() if "Droid" in row[3]]
                    assert len(fonts) == 1
                    font = dst.extract_font(fonts[0][0])[-1]
                    assert len(font) > 0
                    for s in ("线性代数", titles[n], phrases[n]):
                        assert s in text
                        assert len(src[n].search_for(s)) > 0
                        assert dst[i].search_for(s) == src[n].search_for(s), (name, i, s)
                    pen = name == "ordered" or i not in [2, 6]
                    highlight = name == "ordered" or i not in [1, 6]
                    result = dict(source=n+1, title=titles[n], rotation=new.rotation,
                                  font=sha256(font).hexdigest(),
                                  text=sha256(text.encode("utf8")).hexdigest())
                    with tempfile.TemporaryDirectory(prefix="saber-zh-control-") as temp:
                        ctl = Path(temp) / "control.pdf"
                        ctl.write_bytes(control_bytes(old, new))
                        with pymupdf.open(ctl) as control:
                            for engine in ("MuPDF", "Poppler"):
                                try:
                                    base = raster(source, src, n, engine)
                                    annotated = raster(target, dst, i, engine)
                                    neutral = raster(ctl, control, 0, engine)
                                    raw = pixel_diff(base, annotated, pen, highlight)
                                    result[engine] = dict(raw=raw, control=pixel_diff(
                                        neutral, annotated, pen, highlight))
                                    assert result[engine]["control"]["exact_outside"]
                                    if not highlight:
                                        assert raw["exact_outside"]
                                except AssertionError as error:
                                    raise AssertionError((engine, name, i+1, error)) from error
                    results.append(result)
    return summary


if __name__ == "__main__":
    if not __debug__:
        raise ValueError("Enable Python assertions")
    records = verify(Path(sys.argv[1]))
    failures = [
        [name, i+1, engine]
        for name in cases
        for i, row in enumerate(records[name]["pages"])
        if row["source"] is not None
        for engine in ("MuPDF", "Poppler")
        if not row[engine]["raw"]["exact_outside"]
    ]
    records["nonidentical_outside_ink"] = failures
    print(json.dumps(records, indent=2, ensure_ascii=True))
    if failures:
        print("Raw pixel equality failed outside the ink regions. See JSON.", file=sys.stderr)
        sys.exit(2)
