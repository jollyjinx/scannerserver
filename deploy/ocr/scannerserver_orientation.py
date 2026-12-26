"""OCRmyPDF hook for the pinned worker image. Only the orientation preview is cropped."""

import logging
import os
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageFilter

from ocrmypdf import hookimpl
from ocrmypdf.builtin_plugins.rapidocr_ocr import RapidOcrEngine
from ocrmypdf.builtin_plugins.tesseract_ocr import TesseractOcrEngine
from ocrmypdf.pluginspec import OrientationConfidence

log = logging.getLogger(__name__)


@lru_cache(maxsize=1)
def _model():
    # Keep ONNX out of the usual Tesseract path. Never download weights at scan time.
    from ocrmypdf.rapidocr.models import find_orientation_model
    from ocrmypdf.rapidocr.orientation import DocOrientationModel

    directory = os.environ.get("OCRMYPDF_RAPIDOCR_MODEL_DIR")
    path = find_orientation_model(Path(directory) if directory else None)
    if path is None:
        raise FileNotFoundError("Missing or damaged PP-LCNet orientation model")
    return DocOrientationModel(path)


def _content(preview):
    with Image.open(preview) as page:
        # OCRmyPDF supplies a preview of up to 300 dpi. Bound the median filter on
        # unusually large pages and suppress isolated dirt and the scanner frame.
        page.thumbnail((3600, 3600))
        gray = page.convert("L")
    width, height = gray.size
    margin = min(width, height) // 50
    mask = gray.crop((margin, margin, width - margin, height - margin))
    mask = mask.filter(ImageFilter.MedianFilter(3)).point(lambda p: 255 if p < 210 else 0)
    box = mask.getbbox()
    if not box:
        return None
    left, top, right, bottom = (v + margin for v in box)
    # A full-frame photo, line artifact or isolated speck gives no useful crop.
    if min(right - left, bottom - top) < 10 or max(right - left, bottom - top) < 60:
        return None
    if (right - left) * (bottom - top) > width * height * 0.6:
        return None
    pad = max(10, max(width, height) // 58)
    return gray.crop((max(0, left - pad), max(0, top - pad),
                      min(width, right + pad), min(height, bottom + pad)))


def _orientation(input_file, options):
    osd = TesseractOcrEngine.get_orientation(input_file, options)
    # A higher user threshold should never cause a confident OSD result to be
    # overridden. OCRmyPDF still applies the configured threshold to our answer.
    if osd.confidence >= min(2.0, options.rotate_pages_threshold):
        return osd
    try:
        crop = _content(input_file)
        if crop is not None:
            prediction = _model()(crop)
            if prediction.probability >= 0.85:
                log.debug("PP-LCNet orientation %d (%.3f)", prediction.angle, prediction.probability)
                return OrientationConfidence(prediction.angle, 30 * prediction.probability)
    except Exception as error:
        log.warning("Orientation fallback unavailable, retaining Tesseract result: %s", error)
    return osd


class _Tesseract(TesseractOcrEngine):
    get_orientation = staticmethod(_orientation)


class _RapidOCR(RapidOcrEngine):
    get_orientation = staticmethod(_orientation)


@hookimpl
def get_ocr_engine(options):
    if options is None or os.environ.get("SCAN_OCR_ORIENTATION") == "builtin":
        return None
    if options.ocr_engine in ("auto", "tesseract"):
        return _Tesseract()
    if options.ocr_engine == "rapidocr":
        return _RapidOCR()
    return None
