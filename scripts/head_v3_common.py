"""Outils communs du pipeline « tête v3 » (docs/models/head_v3.md) : recadrage identique à l'app, LVIS allégé,
licences des images COCO, sélection des annotations.

numpy + Pillow + bibliothèque standard seulement (importable et testable partout, y compris sous Windows).
Les fichiers téléchargés (JSON LVIS, images COCO) sont des données non fiables : jamais sur sys.path, jamais exécutés.
"""
from __future__ import annotations

import collections
import json
import random
import re
import time
import urllib.request
import zipfile
from io import BytesIO
from pathlib import Path

import numpy as np
from PIL import Image

LVIS_TRAIN_URL = "https://dl.fbaipublicfiles.com/LVIS/lvis_v1_train.json.zip"
LVIS_VAL_URL = "https://dl.fbaipublicfiles.com/LVIS/lvis_v1_val.json.zip"

# Recadrage de l'app (NexusVision/Perception/EmbeddingEncoder.swift, `PixelSquare.around(box:grow:minSide:maxSide:)`).
APP_GROW = 1.15          # EmbeddingEncoder.boxGrow
APP_MIN_SIDE = 8.0       # EmbeddingEncoder.minCropSide (pixels)
APP_GREY = (128, 128, 128)  # SquareCropRenderer(grey: 0.5) rendu en 8 bits
SIZE = 224
# Recadrage « large » demandé par l'app pour lever l'ambiguïté (NexusCore EmbeddingScheduler.wideScale).
WIDE_SCALE = 1.4

# Licences des images COCO (champ `license` des images COCO / LVIS ; table `licenses` de COCO 2017).
COCO_LICENSES = {
    1: "CC BY-NC-SA 2.0",
    2: "CC BY-NC 2.0",
    3: "CC BY-NC-ND 2.0",
    4: "CC BY 2.0",
    5: "CC BY-SA 2.0",
    6: "CC BY-ND 2.0",
    7: "No known copyright restrictions (Flickr Commons)",
    8: "United States Government Work",
}
# Par défaut, seules les images sans clause « non commercial », sans « share-alike » ni « no derivatives » servent
# à dériver des poids publiés : CC BY 2.0, sans restriction connue, œuvre du gouvernement américain.
STRICT_LICENSES = (4, 7, 8)

COCO_URL_RE = re.compile(r"^https?://images\.cocodataset\.org/(train2017|val2017)/\d{12}\.jpg$")


def log(msg: str = "") -> None:
    print(msg, flush=True)


# --------------------------------------------------------------------------------------------------
# Recadrage identique à l'app
# --------------------------------------------------------------------------------------------------

def _clamp_position(value: float, side: float, extent: float) -> float:
    """`PixelSquare.clampPosition` : dans [0, extent − side] si le carré tient, sinon dans [extent − side, 0]."""
    lower = min(0.0, extent - side)
    upper = max(0.0, extent - side)
    v = value if np.isfinite(value) else 0.0
    return min(max(v, lower), upper)


def app_square(box_xywh, width: int, height: int, grow: float = APP_GROW,
               min_side: float = APP_MIN_SIDE) -> tuple[float, float, float] | None:
    """Carré (x, y, côté) en pixels haut-gauche, exactement comme `PixelSquare.around(box:grow:…)`.

    La boîte (pixels, x, y, l, h) est d'abord normalisée et bornée à [0,1] (`NRect.clampedToUnit`), comme la
    boîte demandée par l'app ; le carré est ensuite DÉCALÉ pour rester dans l'image quand c'est possible
    (ce n'est pas un simple recadrage centré).
    """
    W, H = float(max(width, 1)), float(max(height, 1))
    x, y, w, h = (float(v) for v in box_xywh)
    x0, y0 = min(max(x / W, 0.0), 1.0), min(max(y / H, 0.0), 1.0)
    x1, y1 = min(max((x + w) / W, 0.0), 1.0), min(max((y + h) / H, 0.0), 1.0)
    if x1 <= x0 or y1 <= y0:
        return None
    bw, bh = (x1 - x0) * W, (y1 - y0) * H
    side = max(bw, bh) * grow
    max_side = max(W, H)
    side = min(max(side, min_side), max(min_side, max_side))
    s = max(side, 1.0)
    cx, cy = (x0 + x1) / 2 * W, (y0 + y1) / 2 * H
    return _clamp_position(cx - s / 2, s, W), _clamp_position(cy - s / 2, s, H), s


def render_square(img: Image.Image, square, size: int = SIZE, grey=APP_GREY) -> Image.Image:
    """Rend le carré en size×size : échantillonnage bilinéaire SANS anti-crénelage (comme la transformation affine
    CoreImage de `SquareCropRenderer`), gris hors de l'image."""
    sx, sy, side = square
    scale = side / float(size)
    # Image.transform (AFFINE) : point de sortie (u, v) -> entrée (a u + b v + c, d u + e v + f), centres de pixels.
    return img.transform((size, size), Image.AFFINE, (scale, 0.0, sx, 0.0, scale, sy),
                         resample=Image.BILINEAR, fillcolor=grey)


def app_crop(img: Image.Image, box_xywh, grow: float = APP_GROW, size: int = SIZE) -> Image.Image | None:
    sq = app_square(box_xywh, img.size[0], img.size[1], grow=grow)
    return None if sq is None else render_square(img, sq, size=size)


def enlarge_box(box_xywh, factor: float, width: int, height: int):
    """Boîte agrandie autour de son centre puis bornée à l'image (demande « large » de l'app : la boîte normalisée
    est agrandie de `factor` puis bornée par `clampedToUnit` dans VisionProcessor)."""
    x, y, w, h = (float(v) for v in box_xywh)
    cx, cy = x + w / 2, y + h / 2
    nw, nh = w * factor, h * factor
    x0, y0 = max(0.0, cx - nw / 2), max(0.0, cy - nh / 2)
    x1, y1 = min(float(width), cx + nw / 2), min(float(height), cy + nh / 2)
    return [x0, y0, max(0.0, x1 - x0), max(0.0, y1 - y0)]


def jitter_box(box_xywh, rng: random.Random, width: int, height: int):
    """Bruit de boîte de détecteur/suivi : taille ×[0,9 ; 1,15], centre décalé ~5 % de la taille."""
    x, y, w, h = (float(v) for v in box_xywh)
    sw, sh = rng.uniform(0.9, 1.15), rng.uniform(0.9, 1.15)
    cx = x + w / 2 + rng.gauss(0, 0.05) * w
    cy = y + h / 2 + rng.gauss(0, 0.05) * h
    nw, nh = w * sw, h * sh
    x0, y0 = max(0.0, cx - nw / 2), max(0.0, cy - nh / 2)
    x1, y1 = min(float(width), cx + nw / 2), min(float(height), cy + nh / 2)
    return [x0, y0, max(1.0, x1 - x0), max(1.0, y1 - y0)]


def to_minus1_1_batch(crops: list[np.ndarray]) -> np.ndarray:
    """uint8 HxWx3 -> float32 NCHW dans [-1, 1] (x/127,5 − 1, même normalisation que le modèle Core ML)."""
    a = np.stack(crops).astype(np.float32) / 127.5 - 1.0
    return a.transpose(0, 3, 1, 2)


# --------------------------------------------------------------------------------------------------
# LVIS allégé
# --------------------------------------------------------------------------------------------------

def _drop_segmentation(d: dict) -> dict:
    # Appelé pour chaque objet JSON : on jette les polygones aussitôt (le JSON d'entraînement fait ~1 Go).
    if "segmentation" in d:
        d.pop("segmentation", None)
    return d


def load_lvis_light(path: Path) -> dict:
    """lvis_v1_{train,val}.json(.zip) -> dict sans polygones (simple JSON, aucun code exécuté)."""
    t0 = time.time()
    if path.suffix == ".zip":
        with zipfile.ZipFile(path) as z:
            names = [n for n in z.namelist() if n.endswith(".json")]
            if len(names) != 1:
                raise ValueError(f"{path} : un seul .json attendu, trouvé {names}")
            raw = z.read(names[0])
    else:
        raw = path.read_bytes()
    data = json.loads(raw, object_hook=_drop_segmentation)
    del raw
    log(f"LVIS {path.name} : {len(data['images'])} images, {len(data['annotations'])} annotations, "
        f"{len(data['categories'])} catégories ({time.time() - t0:.0f} s)")
    return data


def vocabulary_lvis_map(entries: list[dict], lvis: dict) -> tuple[dict[int, int], list[str]]:
    """category_id LVIS -> indice d'entrée du vocabulaire (champ `lvis`) ; renvoie aussi les noms inconnus."""
    by_name = {c["name"]: c["id"] for c in lvis["categories"]}
    out, unknown = {}, []
    for i, e in enumerate(entries):
        name = e.get("lvis")
        if not name:
            continue
        cid = by_name.get(name)
        if cid is None:
            unknown.append(name)
        elif cid not in out:
            out[cid] = i
    return out, unknown


def image_hash_pct(image_id: int) -> int:
    """Répartition déterministe des images (0…99), indépendante de l'ordre du JSON."""
    return ((int(image_id) * 2654435761) & 0xFFFFFFFF) % 100


def select_annotations(lvis: dict, cat_to_entry: dict[int, int], *, licenses, max_per_class: int,
                       min_side: float, max_per_image: int, seed: int, image_filter=None) -> list[dict]:
    """Choix glouton des annotations : classes les plus rares d'abord, au plus `max_per_class` par classe,
    2 par image et par classe (diversité), `max_per_image` par image ; préfère les images déjà choisies pour
    limiter les téléchargements. `licenses` : ensemble d'ids de licence COCO admis (None = toutes)."""
    images = {im["id"]: im for im in lvis["images"]}
    eligible = collections.defaultdict(list)
    for a in lvis["annotations"]:
        cid = a["category_id"]
        if cid not in cat_to_entry:
            continue
        im = images.get(a["image_id"])
        if im is None or not COCO_URL_RE.match(im.get("coco_url", "")):
            continue
        if licenses is not None and im.get("license") not in licenses:
            continue
        if image_filter is not None and not image_filter(im):
            continue
        if max(a["bbox"][2], a["bbox"][3]) < min_side:
            continue
        eligible[cid].append(a)
    rng = random.Random(seed)
    img_count = collections.Counter()
    chosen = []
    for cid in sorted(eligible, key=lambda c: (len(eligible[c]), c)):
        anns = sorted(eligible[cid], key=lambda a: a["id"])
        rng.shuffle(anns)
        anns.sort(key=lambda a: 0 if img_count[a["image_id"]] > 0 else 1)   # tri stable
        per_img = collections.Counter()
        k = 0
        for a in anns:
            if k >= max_per_class:
                break
            iid = a["image_id"]
            if img_count[iid] >= max_per_image or per_img[iid] >= 2:
                continue
            chosen.append(a)
            img_count[iid] += 1
            per_img[iid] += 1
            k += 1
    return chosen


def select_val_images(lvis: dict, n: int, seed: int) -> list[dict]:
    """Même tirage que scripts/eval_lvis.py (images val2017 annotées, graine fixe) : les 300 premières sont les
    images de docs/models/eval_siglip2.md."""
    annotated = {a["image_id"] for a in lvis["annotations"]}
    imgs = sorted((i for i in lvis["images"] if "/val2017/" in i["coco_url"] and i["id"] in annotated),
                  key=lambda i: i["id"])
    random.Random(seed).shuffle(imgs)
    return imgs[:n]


# --------------------------------------------------------------------------------------------------
# Téléchargement en mémoire (aucune image écrite sur disque)
# --------------------------------------------------------------------------------------------------

def fetch_image(url: str, retries: int = 4, timeout: float = 60) -> Image.Image:
    if not COCO_URL_RE.match(url):
        raise ValueError(f"URL d'image refusée : {url}")
    last = None
    for attempt in range(1, retries + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "nexus-vision-head-v3"})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                data = r.read(30_000_000)
            with Image.open(BytesIO(data)) as im:
                return im.convert("RGB")
        except Exception as e:  # réseau instable : on réessaie
            last = e
            time.sleep(1.5 * attempt)
    raise RuntimeError(f"{url} : {last}")
