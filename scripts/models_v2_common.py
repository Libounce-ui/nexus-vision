"""Outils communs du pipeline models-v2 (SigLIP 2, vocabulaire, SAM 2.1) — voir docs/ARCHITECTURE.md, « v0.3 ».

Aucune dépendance lourde ici (numpy, Pillow, bibliothèque standard) : importable partout, y compris sous Windows.
Les fichiers téléchargés sont des données non fiables : chacun va dans son propre dossier, jamais sur sys.path.
"""
from __future__ import annotations

import hashlib
import json
import sys
import time
import urllib.request
from pathlib import Path

import numpy as np
from PIL import Image

# --------------------------------------------------------------------------------------------------
# Provenance figée
# --------------------------------------------------------------------------------------------------
SIGLIP_ID = "google/siglip2-base-patch16-224"
SIGLIP_REVISION = "75de2d55ec2d0b4efc50b3e9ad70dba96a7b2fa2"  # commit Hugging Face vérifié le 2026-12-20
SIGLIP_SIZE = 224
SIGLIP_DIM = 768
TEXT_MAX_LENGTH = 64

SAM2_ID = "apple/coreml-sam2.1-tiny"
SAM2_REVISION = "39ae0a8a83e5e6cd196e804bf7cccc5f8171f306"   # commit Hugging Face vérifié le 2026-12-20
SAM2_PACKAGES = (
    "SAM2_1TinyImageEncoderFLOAT16.mlpackage",
    "SAM2_1TinyPromptEncoderFLOAT16.mlpackage",
    "SAM2_1TinyMaskDecoderFLOAT16.mlpackage",
)

LVIS_VAL_URL = "https://dl.fbaipublicfiles.com/LVIS/lvis_v1_val.json.zip"
LVIS_VAL_SHA256 = "5cae9a3c79aadb667550c2b5dcf7f4d86e059a41ec91ef690225b667e28e9ba5"

# Recadrage SigLIP de l'app (docs/ARCHITECTURE.md, « Perception v0.3 ») : carré centré sur la boîte, côté =
# max(l, h) x 1,15, borné à l'image, le reste complété en gris, redimensionné en 224x224 RGB (bilinéaire).
CROP_ENLARGE = 1.15
CROP_GREY = (128, 128, 128)   # 128/127,5 - 1 ≈ 0 : gris neutre une fois normalisé en [-1, 1]

# Images de vérification « réelles » (COCO val2017, annotations CC BY 4.0, images soumises aux conditions Flickr).
CHECK_IMAGES = [
    "http://images.cocodataset.org/val2017/000000039769.jpg",   # deux chats, télécommandes, canapé
    "http://images.cocodataset.org/val2017/000000001503.jpg",   # bureau : portable, souris, clavier
    "http://images.cocodataset.org/val2017/000000013923.jpg",   # salon
    "http://images.cocodataset.org/val2017/000000000139.jpg",   # salon, bouteilles
    "http://images.cocodataset.org/val2017/000000163611.jpg",   # pizza, tasse, fourchette
    "http://images.cocodataset.org/val2017/000000000285.jpg",   # ours
    "http://images.cocodataset.org/val2017/000000000632.jpg",   # chambre
    "http://images.cocodataset.org/val2017/000000000724.jpg",   # panneau stop
]


def log(msg: str = "") -> None:
    print(msg, flush=True)


def fail(msg: str) -> None:
    log(f"ÉCHEC : {msg}")
    sys.exit(1)


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path, sha256: str | None = None, retries: int = 3) -> Path:
    """Télécharge `url` dans `dest` (réutilise un fichier déjà présent), vérifie l'empreinte si fournie."""
    if not (dest.exists() and dest.stat().st_size > 0):
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_suffix(dest.suffix + ".part")
        for attempt in range(1, retries + 1):
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "nexus-vision-model-build"})
                with urllib.request.urlopen(req, timeout=120) as r, tmp.open("wb") as f:
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                tmp.replace(dest)
                break
            except Exception as e:  # réseau instable sur les exécuteurs : on réessaie
                if attempt == retries:
                    raise
                log(f"  nouvel essai {url} ({e})")
                time.sleep(2 * attempt)
    if sha256 is not None:
        got = sha256_of(dest)
        if got != sha256:
            fail(f"empreinte inattendue pour {dest.name} : {got} (attendu {sha256})")
    return dest


def load_rgb(path: Path) -> Image.Image:
    with Image.open(path) as im:
        return im.convert("RGB")


def square_crop(img: Image.Image, box_xywh, enlarge: float = CROP_ENLARGE, size: int = SIGLIP_SIZE,
                grey=CROP_GREY) -> Image.Image | None:
    """Recadrage de l'app : carré centré sur la boîte (côté max(w,h) x enlarge), borné à l'image, gris ailleurs."""
    x, y, w, h = (float(v) for v in box_xywh)
    side = max(w, h) * enlarge
    if side < 1:
        return None
    cx, cy = x + w / 2, y + h / 2
    x0, y0 = cx - side / 2, cy - side / 2
    s = max(1, int(round(side)))
    W, H = img.size
    ix0, iy0 = max(0, int(round(x0))), max(0, int(round(y0)))
    ix1, iy1 = min(W, int(round(x0 + side))), min(H, int(round(y0 + side)))
    if ix1 <= ix0 or iy1 <= iy0:
        return None
    canvas = Image.new("RGB", (s, s), grey)
    canvas.paste(img.crop((ix0, iy0, ix1, iy1)), (ix0 - int(round(x0)), iy0 - int(round(y0))))
    return canvas.resize((size, size), Image.BILINEAR)


def to_minus1_1(img224: Image.Image) -> np.ndarray:
    """Même normalisation que le modèle Core ML (x/127,5 - 1), format NCHW float32."""
    a = np.asarray(img224.convert("RGB"), dtype=np.float32) / 127.5 - 1.0
    return a.transpose(2, 0, 1)[None]


def cosine(a, b) -> float:
    a = np.asarray(a, dtype=np.float64).ravel()
    b = np.asarray(b, dtype=np.float64).ravel()
    return float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b) + 1e-12))


def read_vocabulary(path: Path) -> dict:
    """Lit et contrôle le vocabulaire (schéma de docs/ARCHITECTURE.md, « Format du vocabulaire »)."""
    data = json.loads(path.read_text(encoding="utf-8"))
    entries = data.get("entries")
    if not isinstance(entries, list) or not entries:
        fail(f"{path} : liste `entries` absente ou vide")
    seen = set()
    for i, e in enumerate(entries):
        eid = e.get("id")
        if not isinstance(eid, str) or not eid:
            fail(f"{path} : entrée {i} sans `id`")
        if eid in seen:
            fail(f"{path} : `id` en double : {eid}")
        seen.add(eid)
        en = e.get("en")
        if not isinstance(en, list) or not (1 <= len(en) <= 4) or not all(isinstance(s, str) and s.strip() for s in en):
            fail(f"{path} : entrée {eid} : `en` doit contenir 1 à 4 noms anglais")
    return data


def fetch_check_images(cache: Path) -> list[Path]:
    out = []
    for url in CHECK_IMAGES:
        out.append(download(url, cache / url.rsplit("/", 1)[-1]))
    return out


def load_lvis(path: Path) -> dict:
    """lvis_v1_val.json (zip officiel ou json) -> dict ; données CC BY 4.0, simple JSON (aucun code exécuté)."""
    import zipfile

    if path.suffix == ".zip":
        with zipfile.ZipFile(path) as z:
            return json.loads(z.read("lvis_v1_val.json"))
    return json.loads(path.read_text(encoding="utf-8"))


def polygons_to_mask(segmentation, width: int, height: int) -> np.ndarray:
    """Polygones LVIS/COCO [[x1,y1,x2,y2,…], …] -> masque booléen (H, W)."""
    from PIL import ImageDraw

    m = Image.new("L", (width, height), 0)
    d = ImageDraw.Draw(m)
    for poly in segmentation:
        if len(poly) >= 6:
            d.polygon([(poly[i], poly[i + 1]) for i in range(0, len(poly) - 1, 2)], fill=1)
    return np.asarray(m, dtype=bool)
