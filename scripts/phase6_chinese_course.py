"""Make a non-personal four-page Chinese PDF for phase6_chinese_probe.dart.

Run only in a new test directory. Requires reportlab, pypdf and PyMuPDF.
Uses a subset of the Droid Sans Fallback typeface included with MuPDF.
"""
import io
from math import atan2, cos, sin
from pathlib import Path
import sys

import pymupdf
from pypdf import PdfReader, PdfWriter
from reportlab.lib.colors import HexColor
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen import canvas

lessons = [
    ("向量加法", "平行四边形法则", "a + b = (3, 2)", (2, 0.5), (1, 1.5)),
    ("向量的差", "从一个终点到另一个终点", "a - b = (2, 1)", (2.5, 2), (0.5, 1)),
    ("数乘与方向", "负数使向量反向", "-2a = (-2, -1)", (1, 0.5), None),
    ("正交投影", "沿垂线投到水平轴上", "proj x (a) = (2, 0)", (2, 1.5), None),
]
navy, teal, orange = "#183350", "#006D66", "#AC4814"


def draw_lesson(c, i):
    # Work in the final visible coordinate system despite the page's /Rotate.
    w, h = (300, 440) if i % 2 else (440, 300)
    c.translate(35, 45)
    c.translate(*[(0, 0), (440, 0), (440, 300), (0, 300)][i])
    c.rotate(i * 90)
    title, sub, equation, a, b = lessons[i]
    left, right = w * 0.1, w * 0.9

    def label(x, y, s, font, size, color=navy):
        c.setFont(font, size)
        c.setFillColor(HexColor(color))
        c.drawString(x, y, s)

    # The Saber fixture adds red ink at 15% and a highlighter at 35% of height.
    label(left, h * .90, "线性代数", "Han", 11, teal)
    label(left + 57, h * .90, "/   VECTORS", "Helvetica-Bold", 8, teal)
    label(right - 33, h * .90, f"0{i+1} / 04", "Helvetica", 10)
    label(left, h * .74, title, "Han", 21)
    label(left, h * .65 - 4, sub, "Han", 11)
    c.setFillColor(HexColor("#F0F6F7"))
    c.roundRect(left, h * .10, right - left, h * .48, 7, stroke=0, fill=1)
    label(left + 14, h * .58 - 21, equation, "Helvetica-Bold", 12)
    scale = min(w * .125, (h * .48 - 48) / 3.5)
    x0 = w * .5 - (0 if i == 2 else 1.25) * scale
    y0 = h * .10 + (h * .48 - 24) / 2 - (0 if i == 2 else .97) * scale

    def point(pt):
        return (pt[0] * scale + x0, pt[1] * scale + y0)

    def line(p, q, color, pen=1.2, dotted=False):
        c.setLineWidth(pen)
        c.setStrokeColor(HexColor(color))
        c.setDash([2, 2] if dotted else [])
        c.line(*point(p), *point(q))

    def arrow(p, q, name, color, dx=4, dy=1):
        line(p, q, color, 1.9)
        angle = atan2(q[1]-p[1], q[0]-p[0])
        for side in (-.42, .42):
            tip = (q[0]-6*cos(angle+side)/scale, q[1]-6*sin(angle+side)/scale)
            line(q, tip, color, 1.9)
        x, y = point(q)
        label(x+dx, y+dy, name, "Helvetica-Bold", 9, color)

    z = (0, 0)
    line((-2.45 if i == 2 else -.5, 0), (3.5, 0), "#95ABBB", .65)
    line((0, -1.32 if i == 2 else -.42), (0, 2.45), "#95ABBB", .65)
    arrow(z, a, "a", navy, 5, 1)
    if i == 0:
        arrow(z, b, "b", teal, -10, 3)
        line(a, (3, 2), teal, dotted=True)
        line(b, (3, 2), navy, dotted=True)
        arrow(z, (3, 2), "a+b", orange)
    elif i == 1:
        arrow(z, b, "b", teal, -6, 6)
        arrow(b, a, "a-b", orange, -31, 1)
    elif i == 2:
        arrow(z, (-2, -1), "-2a", orange, -17, 0)
    else:
        line(a, (2, 0), teal, dotted=True)
        line((1.8, 0), (1.8, .2), teal)
        line((1.8, .2), (2, .2), teal)
        arrow(z, (2, 0), "p", orange, 5, -6)
    c.showPage()


def build(folder):
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / "zh-original.pdf"
    # ReportLab embeds just the used TrueType subset with a ToUnicode map.
    font = pymupdf.Font("cjk")
    if not all(font.has_glyph(ord(g)) for title, sub, *_ in lessons for g in title+sub+"线性代数"):
        raise ValueError("Missing CJK glyphs")
    pdfmetrics.registerFont(TTFont("Han", io.BytesIO(font.buffer)))
    data = io.BytesIO()
    c = canvas.Canvas(data, pagesize=(520, 380), invariant=1, pageCompression=1)
    for i in range(4):
        draw_lesson(c, i)
    c.save()
    data.seek(0)
    reader = PdfReader(data)
    writer = PdfWriter()
    for i, src in enumerate(reader.pages):
        page = writer.add_page(src)
        page.cropbox.lower_left = (35, 45)
        page.cropbox.upper_right = (475, 345)
        page.rotate(i * 90)
        writer.add_outline_item(title=lessons[i][0], page_number=i)
    writer.add_metadata({"/Title": "线性代数练习", "/Author": "Saber Drive Dev"})
    with target.open("xb") as f:
        writer.write(f)
    print("Generated four pages with embedded Chinese, vector graphics and bookmarks")


if __name__ == "__main__":
    build(Path(sys.argv[1]))
