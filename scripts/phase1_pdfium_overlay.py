"""Prove PDFium can append vector objects without rasterizing source pages."""

import argparse
import ctypes as c
from pathlib import Path


def generate(target):
    from pypdf import PdfReader, PdfWriter
    from pypdf.generic import RectangleObject
    from reportlab.pdfgen.canvas import Canvas

    intermediate = target / "uncropped.pdf"
    canvas = Canvas(str(intermediate), pagesize=(612, 792))
    for label in ("normal", "rotated 90", "rotated 270"):
        canvas.setFont("Helvetica", 18)
        canvas.drawString(105, 570, f"Searchable source text: {label}")
        canvas.setStrokeColorRGB(0.1, 0.25, 0.55)
        canvas.setLineWidth(2)
        canvas.rect(102, 430, 310, 100)
        canvas.bezier(115, 450, 210, 530, 320, 430, 390, 510)
        canvas.showPage()
    canvas.save()
    writer = PdfWriter()
    with intermediate.open("rb") as stream:
        for index, page in enumerate(PdfReader(stream).pages):
            page.cropbox = RectangleObject((48, 78, 568, 738)) if index else page.mediabox
            page.rotate((0, 90, 270)[index])
            writer.add_page(page)
        writer.write(target / "source.pdf")
    intermediate.unlink()


def overlay(target, library):
    pdf = c.CDLL(str(library))
    ptr, integer, flt, dbl = c.c_void_p, c.c_int, c.c_float, c.c_double

    def bind(name, result, *arguments):
        fn = getattr(pdf, name)
        fn.restype, fn.argtypes = result, arguments
        return fn

    class PdfWriter(c.Structure):
        pass

    callback = c.CFUNCTYPE(integer, c.POINTER(PdfWriter), ptr, c.c_ulong)
    PdfWriter._fields_ = [("version", integer), ("write", callback)]

    init = bind("FPDF_InitLibrary", None)
    destroy = bind("FPDF_DestroyLibrary", None)
    load = bind("FPDF_LoadDocument", ptr, c.c_char_p, c.c_char_p)
    close = bind("FPDF_CloseDocument", None, ptr)
    page_count = bind("FPDF_GetPageCount", integer, ptr)
    load_page = bind("FPDF_LoadPage", ptr, ptr, integer)
    close_page = bind("FPDF_ClosePage", None, ptr)
    width = bind("FPDF_GetPageWidthF", flt, ptr)
    height = bind("FPDF_GetPageHeightF", flt, ptr)
    point = bind(
        "FPDF_DeviceToPage", integer, ptr, *([integer] * 7),
        c.POINTER(dbl), c.POINTER(dbl),
    )
    create_path = bind("FPDFPageObj_CreateNewPath", ptr, flt, flt)
    line_to = bind("FPDFPath_LineTo", integer, ptr, flt, flt)
    curve_to = bind("FPDFPath_BezierTo", integer, ptr, *([flt] * 6))
    path_close = bind("FPDFPath_Close", integer, ptr)
    fill = bind("FPDFPageObj_SetFillColor", integer, ptr, *([c.c_uint] * 4))
    stroke = bind("FPDFPageObj_SetStrokeColor", integer, ptr, *([c.c_uint] * 4))
    stroke_width = bind("FPDFPageObj_SetStrokeWidth", integer, ptr, flt)
    draw_mode = bind("FPDFPath_SetDrawMode", integer, ptr, integer, integer)
    append = bind("FPDFPage_InsertObject", None, ptr, ptr)
    generate_content = bind("FPDFPage_GenerateContent", integer, ptr)
    save = bind("FPDF_SaveAsCopy", integer, ptr, c.POINTER(PdfWriter), c.c_ulong)
    init()
    doc = load(bytes(target / "source.pdf"), None)
    assert doc, "Could not open synthetic source"
    try:
        for index in range(page_count(doc)):
            page = load_page(doc, index)
            assert page

            def position(x, y):
                px, py = dbl(), dbl()
                assert point(
                    page, 0, 0, round(width(page)), round(height(page)), 0,
                    x, y, c.byref(px), c.byref(py),
                )
                return px.value, py.value

            try:
                ink = create_path(*position(74, 78))
                assert ink
                append(page, ink)
                assert curve_to(ink, *position(86, 122), *position(102, 124), *position(145, 65))
                assert stroke(ink, 198, 36, 49, 255)
                assert stroke_width(ink, 3.5)
                assert draw_mode(ink, 0, 1)
                highlight = create_path(*position(69, 137))
                assert highlight
                append(page, highlight)
                for x, y in [(202, 137), (202, 151), (69, 151)]:
                    assert line_to(highlight, *position(x, y))
                assert path_close(highlight)
                assert fill(highlight, 255, 194, 22, 100)
                assert draw_mode(highlight, 2, 0)
                assert generate_content(page)
            finally:
                close_page(page)

        with (target / "overlay.pdf").open("wb") as stream:
            @callback
            def write(_writer, data, length):
                return int(stream.write(c.string_at(data, length)) == length)

            assert save(doc, c.byref(PdfWriter(1, write)), 2)
    finally:
        close(doc)
        destroy()


def verify(target):
    from pypdf import PdfReader

    source = PdfReader(target / "source.pdf")
    result = PdfReader(target / "overlay.pdf")
    assert len(source.pages) == len(result.pages) == 3
    for original, page in zip(source.pages, result.pages, strict=True):
        text = original.extract_text().strip()
        assert text.startswith("Searchable source text:")
        assert page.extract_text().strip() == text
        assert tuple(original.mediabox) == tuple(page.mediabox)
        assert tuple(original.cropbox) == tuple(page.cropbox)
        assert original.rotation == page.rotation
        operators = [operation for _, operation in page.get_contents().operations]
        assert operators.count(b"c") >= 2, "Original and overlay curves must remain vector"
        assert not page.images, "This synthetic document requires no raster images"
        states = page["/Resources"]["/ExtGState"]
        assert any(0 < float(state.get_object().get("/ca", 1)) < 1 for state in states.values())
        print(f"{text!r}, rotation {page.rotation}, CropBox {tuple(page.cropbox)}, vector curves {operators.count(b'c')}")
    for file in ("source.pdf", "overlay.pdf"):
        print(f"{file}: {(target / file).stat().st_size} bytes")


def verify_rendering(rendered):
    from PIL import Image, ImageChops

    # The fixture places both marks in this rectangle at 96 DPI.
    mark_area = (80, 70, 280, 210)
    for index in range(1, 4):
        with Image.open(rendered / f"source-{index}.png") as original, Image.open(
            rendered / f"overlay-{index}.png"
        ) as page:
            assert original.size == page.size
            delta = ImageChops.difference(original.convert("RGB"), page.convert("RGB"))
        assert delta.crop(mark_area).getbbox() is not None
        delta.paste((0, 0, 0), mark_area)
        largest = max(high for _, high in delta.getextrema())
        assert largest <= 1, f"Source pixels changed outside the overlay on page {index}"
        print(f"Page {index}: maximum channel difference outside marks {largest}/255")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("step", choices=("generate", "overlay", "verify", "verify-render"))
    parser.add_argument("output", type=Path)
    parser.add_argument("--library", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    if args.step == "generate":
        generate(args.output)
    elif args.step == "overlay":
        if args.library is None:
            parser.error("overlay requires --library pointing to PDFium")
        overlay(args.output, args.library)
    elif args.step == "verify":
        verify(args.output)
    else:
        verify_rendering(args.output)
