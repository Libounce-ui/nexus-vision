#!/usr/bin/env python3
"""Conversion YOLOX-S (PyTorch) -> Core ML (mlprogram) pour Nexus Vision, puis vérification.

Contrat (voir docs/ARCHITECTURE.md, « Modèle de détection ») :
  - entrée  `image`  : ImageType 640x640, BGR, scale 1, bias 0 (pixels 0-255 bruts, sans normalisation) ;
                       letterbox YOLOX : r = min(640/w, 640/h), image placée en haut à gauche, reste gris 114.
  - sortie  `output` : Float32 [1, 8400, 85] décodée : cx, cy, w, h (pixels de l'entrée 640),
                       objectness (sigmoïde), 80 probabilités de classe (sigmoïdes).

Le code YOLOX est cloné à un tag figé (sans `pip install -e`) et ajouté au sys.path.
Dépendances nécessaires à l'import de `yolox.models` : torch, torchvision, loguru, opencv-python-headless, thop
(yolox/models/yolo_head.py importe yolox.utils, dont __init__ importe loguru, cv2 et thop).

La conversion Core ML et `model.predict` exigent macOS (coremltools n'a pas de roue Windows et la prédiction
n'existe que sur macOS). Avec --skip-coreml, seule la partie PyTorch (construction, poids, décodage de
référence sur les images de test) est exécutée : utile pour tester le script ailleurs.

Usage :
  python scripts/convert_yolox.py --out build/model/YOLOXs.mlpackage
  python scripts/convert_yolox.py --skip-coreml          # partie PyTorch seule
"""
from __future__ import annotations

import argparse
import ast
import hashlib
import json
import platform
import subprocess
import sys
import urllib.request
from pathlib import Path

import numpy as np
from PIL import Image

# --------------------------------------------------------------------------------------------------
# Provenance figée
# --------------------------------------------------------------------------------------------------
YOLOX_REPO = "https://github.com/Megvii-BaseDetection/YOLOX.git"
YOLOX_TAG = "0.3.0"
YOLOX_COMMIT = "419778480ab6ec0590e5d3831b3afb3b46ab2aa3"  # commit pointé par le tag 0.3.0
WEIGHTS_URL = "https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_s.pth"
WEIGHTS_SHA256 = "f55ded7181e1b0c13285c56e7790b8f0e8f8db590fe4edb37f0b7f345c913a30"

INPUT_SIZE = 640
NUM_CLASSES = 80
NUM_ANCHORS = (640 // 8) ** 2 + (640 // 16) ** 2 + (640 // 32) ** 2  # 6400 + 1600 + 400 = 8400
PAD_VALUE = 114

# Décodage de référence (identique aux valeurs par défaut de YOLOXDecoder côté app)
SCORE_THRESHOLD = 0.30
NMS_THRESHOLD = 0.45

# Seuils d'écart Core ML (FP16) / PyTorch (FP32) sur les lignes à fort score
MAX_P95_BOX_REL_ERR = 0.05     # écart relatif des coordonnées cx, cy, w, h (95e centile)
MAX_P95_SCORE_ABS_ERR = 0.08   # écart absolu du score obj x cls (95e centile)
MAX_MEDIAN_BOX_REL_ERR = 0.02
MAX_MEDIAN_SCORE_ABS_ERR = 0.03

# 80 classes COCO dans l'ordre YOLOX (yolox/data/datasets/coco_classes.py) ; vérifié contre le source cloné.
COCO_CLASSES = [
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
    "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
    "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear",
    "hair drier", "toothbrush",
]


def log(msg: str = "") -> None:
    print(msg, flush=True)


def fail(msg: str) -> None:
    log(f"ÉCHEC : {msg}")
    sys.exit(1)


# --------------------------------------------------------------------------------------------------
# Récupération du code et des poids
# --------------------------------------------------------------------------------------------------
def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path) -> Path:
    if dest.exists() and dest.stat().st_size > 0:
        return dest
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    log(f"Téléchargement {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "nexus-vision-model-build"})
    with urllib.request.urlopen(req, timeout=120) as r, tmp.open("wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
    tmp.replace(dest)
    return dest


def fetch_yolox(workdir: Path) -> Path:
    src = workdir / "YOLOX"
    if not (src / ".git").exists():
        subprocess.run(
            ["git", "clone", "--quiet", "--depth", "1", "--branch", YOLOX_TAG, YOLOX_REPO, str(src)],
            check=True,
        )
    head = subprocess.run(["git", "-C", str(src), "rev-parse", "HEAD"], check=True,
                          capture_output=True, text=True).stdout.strip()
    if head != YOLOX_COMMIT:
        fail(f"YOLOX au commit {head}, attendu {YOLOX_COMMIT} (tag {YOLOX_TAG})")
    log(f"YOLOX : tag {YOLOX_TAG}, commit {head}")
    return src


def check_yolox_source(src: Path) -> None:
    """Vérifie dans le source cloné les hypothèses du contrat (classes, prétraitement, décodage)."""
    # Classes : même ordre que COCO_CLASSES
    tree = ast.parse((src / "yolox/data/datasets/coco_classes.py").read_text(encoding="utf-8"))
    names = None
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(getattr(t, "id", None) == "COCO_CLASSES" for t in node.targets):
            names = list(ast.literal_eval(node.value))
    if names != COCO_CLASSES:
        fail("la liste des classes COCO du source YOLOX diffère de COCO_CLASSES")

    # Prétraitement moderne (legacy=False) : pas d'inversion BGR->RGB ni de normalisation, gris 114, haut-gauche.
    aug = (src / "yolox/data/data_augment.py").read_text(encoding="utf-8")
    for needle in (
        "padded_img = np.ones((input_size[0], input_size[1], 3), dtype=np.uint8) * 114",
        "padded_img[: int(img.shape[0] * r), : int(img.shape[1] * r)] = resized_img",
        "def __init__(self, swap=(2, 0, 1), legacy=False):",
        "if self.legacy:",
    ):
        if needle not in aug:
            fail(f"prétraitement YOLOX inattendu (motif absent : {needle!r})")

    head = (src / "yolox/models/yolo_head.py").read_text(encoding="utf-8")
    for needle in (
        "outputs[..., :2] = (outputs[..., :2] + grids) * strides",
        "outputs[..., 2:4] = torch.exp(outputs[..., 2:4]) * strides",
        "[reg_output, obj_output.sigmoid(), cls_output.sigmoid()], 1",
    ):
        if needle not in head:
            fail(f"tête YOLOX inattendue (motif absent : {needle!r})")
    log("Source YOLOX vérifié : classes, prétraitement BGR 0-255 (legacy=False), décodage cx,cy,w,h + sigmoïdes")


# --------------------------------------------------------------------------------------------------
# Modèle PyTorch
# --------------------------------------------------------------------------------------------------
def build_model(src: Path, weights: Path):
    import torch
    from torch import nn

    sys.path.insert(0, str(src))
    from yolox.models import YOLOX, YOLOPAFPN, YOLOXHead  # noqa: E402

    # Identique à yolox/exp/yolox_base.py:get_model avec exps/default/yolox_s.py (depth 0.33, width 0.50).
    in_channels = [256, 512, 1024]
    backbone = YOLOPAFPN(0.33, 0.50, in_channels=in_channels, act="silu")
    head = YOLOXHead(NUM_CLASSES, 0.50, in_channels=in_channels, act="silu")
    model = YOLOX(backbone, head)
    for m in model.modules():  # init_yolo : eps des BatchNorm utilisé à l'inférence
        if isinstance(m, nn.BatchNorm2d):
            m.eps = 1e-3
            m.momentum = 0.03

    try:
        ckpt = torch.load(str(weights), map_location="cpu", weights_only=True)
    except Exception as e:  # anciens pickles : poids officiels Megvii, somme SHA-256 vérifiée
        log(f"torch.load(weights_only=True) impossible ({type(e).__name__}), rechargement complet")
        ckpt = torch.load(str(weights), map_location="cpu", weights_only=False)
    state = ckpt["model"] if isinstance(ckpt, dict) and "model" in ckpt else ckpt
    model.load_state_dict(state, strict=True)
    model.eval()
    model.head.decode_in_inference = True

    # Décodage sans affectation en place sur des tranches (même calcul que YOLOXHead.decode_outputs),
    # plus robuste pour la conversion Core ML.
    def decode_outputs(self, outputs, dtype):
        grids, strides = [], []
        for (hsize, wsize), stride in zip(self.hw, self.strides):
            yv, xv = torch.meshgrid(torch.arange(hsize), torch.arange(wsize), indexing="ij")
            grid = torch.stack((xv, yv), 2).view(1, -1, 2)
            grids.append(grid)
            strides.append(torch.full((1, grid.shape[1], 1), stride))
        grids = torch.cat(grids, dim=1).to(outputs.dtype)
        strides = torch.cat(strides, dim=1).to(outputs.dtype)
        xy = (outputs[..., 0:2] + grids) * strides
        wh = torch.exp(outputs[..., 2:4]) * strides
        return torch.cat([xy, wh, outputs[..., 4:]], dim=-1)

    original = type(model.head).decode_outputs
    x = torch.rand(1, 3, INPUT_SIZE, INPUT_SIZE) * 255.0
    with torch.no_grad():
        ref = model(x)
        model.head.decode_outputs = decode_outputs.__get__(model.head)
        new = model(x)
    diff = (ref - new).abs().max().item()
    if diff > 1e-3:
        fail(f"le décodage réécrit diffère de l'original YOLOX (écart {diff})")
    log(f"Décodage réécrit = original YOLOX (écart max {diff:.2e}) ; {original.__qualname__} remplacé")
    if tuple(new.shape) != (1, NUM_ANCHORS, 5 + NUM_CLASSES):
        fail(f"forme de sortie PyTorch {tuple(new.shape)} inattendue")
    return model


# --------------------------------------------------------------------------------------------------
# Prétraitement / décodage de référence
# --------------------------------------------------------------------------------------------------
def letterbox(img: Image.Image) -> tuple[Image.Image, float]:
    """Letterbox YOLOX : redimension par r, en haut à gauche, fond gris 114. Renvoie une image RGB 640x640."""
    img = img.convert("RGB")
    w, h = img.size
    r = min(INPUT_SIZE / w, INPUT_SIZE / h)
    nw, nh = int(w * r), int(h * r)
    canvas = Image.new("RGB", (INPUT_SIZE, INPUT_SIZE), (PAD_VALUE, PAD_VALUE, PAD_VALUE))
    canvas.paste(img.resize((nw, nh), Image.BILINEAR), (0, 0))
    return canvas, r


def to_torch_bgr(img640: Image.Image):
    import torch

    arr = np.asarray(img640, dtype=np.uint8)[:, :, ::-1]  # RGB -> BGR (ordre attendu par YOLOX)
    chw = np.ascontiguousarray(arr.transpose(2, 0, 1), dtype=np.float32)  # 0-255, non normalisé
    return torch.from_numpy(chw)[None]


def iou_one_to_many(box: np.ndarray, boxes: np.ndarray) -> np.ndarray:
    x1 = np.maximum(box[0], boxes[:, 0]); y1 = np.maximum(box[1], boxes[:, 1])
    x2 = np.minimum(box[2], boxes[:, 2]); y2 = np.minimum(box[3], boxes[:, 3])
    inter = np.clip(x2 - x1, 0, None) * np.clip(y2 - y1, 0, None)
    a = (box[2] - box[0]) * (box[3] - box[1])
    b = (boxes[:, 2] - boxes[:, 0]) * (boxes[:, 3] - boxes[:, 1])
    return inter / np.maximum(a + b - inter, 1e-9)


def decode(output: np.ndarray, r: float, size: tuple[int, int]) -> list[dict]:
    """Décodage de référence : score = obj x cls, seuil 0.3, NMS par classe 0.45, boîtes / r (pixels d'origine)."""
    out = output.reshape(-1, 5 + NUM_CLASSES).astype(np.float64)
    scores = out[:, 4:5] * out[:, 5:]
    rows, classes = np.nonzero(scores >= SCORE_THRESHOLD)
    dets = []
    for c in np.unique(classes):
        idx = rows[classes == c]
        s = scores[idx, c]
        cx, cy, w, h = out[idx, 0], out[idx, 1], out[idx, 2], out[idx, 3]
        boxes = np.stack([cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2], 1) / r
        order = np.argsort(-s)
        boxes, s = boxes[order], s[order]
        while len(s):
            dets.append({"classe": COCO_CLASSES[c], "score": float(s[0]), "boite": boxes[0]})
            keep = iou_one_to_many(boxes[0], boxes[1:]) <= NMS_THRESHOLD
            boxes, s = boxes[1:][keep], s[1:][keep]
    W, H = size
    for d in dets:
        b = d["boite"]
        d["boite"] = [float(np.clip(b[0], 0, W)), float(np.clip(b[1], 0, H)),
                      float(np.clip(b[2], 0, W)), float(np.clip(b[3], 0, H))]
    return sorted(dets, key=lambda d: -d["score"])


def print_dets(tag: str, dets: list[dict]) -> None:
    log(f"  {tag} : {len(dets)} détection(s)")
    for d in dets:
        b = d["boite"]
        log(f"    {d['classe']:<14} {d['score']:.3f}  [{b[0]:7.1f} {b[1]:7.1f} {b[2]:7.1f} {b[3]:7.1f}]")


def read_test_images(path: Path) -> list[tuple[str, list[str]]]:
    items = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        url, _, expected = line.partition("\t")
        items.append((url.strip(), [e.strip() for e in expected.split(",") if e.strip()]))
    for _, exp in items:
        for e in exp:
            if e not in COCO_CLASSES:
                fail(f"classe attendue inconnue dans test_images.txt : {e!r}")
    return items


# --------------------------------------------------------------------------------------------------
# Conversion Core ML
# --------------------------------------------------------------------------------------------------
def convert(model, out: Path):
    import coremltools as ct
    import torch

    example = torch.rand(1, 3, INPUT_SIZE, INPUT_SIZE) * 255.0
    with torch.no_grad():
        traced = torch.jit.trace(model, example, check_trace=False)
        d = (traced(example) - model(example)).abs().max().item()
    log(f"torch.jit.trace OK (écart trace/eager {d:.2e})")

    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.ImageType(name="image", shape=(1, 3, INPUT_SIZE, INPUT_SIZE),
                             color_layout=ct.colorlayout.BGR, scale=1.0, bias=[0.0, 0.0, 0.0])],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )

    mlmodel.author = "Megvii (YOLOX, Apache-2.0) — conversion Core ML : Nexus Vision"
    mlmodel.license = "Apache-2.0 (YOLOX, https://github.com/Megvii-BaseDetection/YOLOX)"
    mlmodel.short_description = (
        "YOLOX-S, détection d'objets 80 classes COCO. Entrée : image 640x640 letterboxée (haut-gauche, gris 114), "
        "BGR 0-255. Sortie : [1,8400,85] Float32 décodée (cx,cy,w,h en pixels 640, objectness et 80 classes "
        "sigmoïdes ; score = obj x cls)."
    )
    mlmodel.version = f"yolox-{YOLOX_TAG}"
    meta = mlmodel.user_defined_metadata
    meta["classes"] = ",".join(COCO_CLASSES)
    meta["classes_json"] = json.dumps(COCO_CLASSES)
    meta["num_classes"] = str(NUM_CLASSES)
    meta["num_anchors"] = str(NUM_ANCHORS)
    meta["input_size"] = str(INPUT_SIZE)
    meta["strides"] = "8,16,32"
    meta["letterbox"] = "top-left, pad 114, r=min(640/w,640/h)"
    meta["yolox_tag"] = YOLOX_TAG
    meta["yolox_commit"] = YOLOX_COMMIT
    meta["weights_url"] = WEIGHTS_URL
    meta["weights_sha256"] = WEIGHTS_SHA256
    mlmodel.input_description["image"] = "Image 640x640 letterboxée (haut-gauche, gris 114), BGR, pixels 0-255"
    mlmodel.output_description["output"] = (
        "[1,8400,85] Float32 : cx,cy,w,h (pixels 640), objectness (sigmoïde), 80 probabilités de classe (sigmoïdes)"
    )

    out.parent.mkdir(parents=True, exist_ok=True)
    if out.exists():
        import shutil
        shutil.rmtree(out)
    mlmodel.save(str(out))
    log(f"Enregistré : {out}")

    spec = mlmodel.get_spec()
    for o in spec.description.output:
        arr = o.type.multiArrayType
        log(f"Sortie Core ML : {o.name} type={arr.dataType} forme={list(arr.shape)}")
    for i in spec.description.input:
        log(f"Entrée Core ML : {i.name} {i.type.WhichOneof('Type')}")
    return mlmodel


# --------------------------------------------------------------------------------------------------
# Vérification
# --------------------------------------------------------------------------------------------------
def verify(model, mlmodel, images: list[tuple[str, list[str]]], cache: Path) -> dict:
    import torch

    report = {"images": [], "ok": True}
    all_box, all_score = [], []
    problems = []
    for url, expected in images:
        name = url.rsplit("/", 1)[-1]
        img = Image.open(download(url, cache / name))
        img.load()
        img640, r = letterbox(img)
        log("")
        log(f"Image {name} ({img.size[0]}x{img.size[1]}, r={r:.4f}) — attendu : {', '.join(expected)}")

        with torch.no_grad():
            pt = model(to_torch_bgr(img640)).numpy()
        pt_dets = decode(pt, r, img.size)
        print_dets("PyTorch FP32", pt_dets)
        entry = {"url": url, "attendu": expected,
                 "pytorch": [(d["classe"], round(d["score"], 3)) for d in pt_dets]}

        dets = pt_dets
        if mlmodel is not None:
            res = mlmodel.predict({"image": img640})
            cm = np.asarray(res["output"])
            if cm.dtype != np.float32:
                problems.append(f"{name} : sortie Core ML {cm.dtype}, attendu float32")
            if tuple(cm.shape) != (1, NUM_ANCHORS, 5 + NUM_CLASSES):
                fail(f"{name} : forme de sortie Core ML {tuple(cm.shape)}, attendu (1, {NUM_ANCHORS}, 85)")

            p = pt.reshape(-1, 85); c = cm.reshape(-1, 85).astype(np.float64)
            sp = p[:, 4] * p[:, 5:].max(1)
            sc = c[:, 4] * c[:, 5:].max(1)
            rows = np.nonzero(np.maximum(sp, sc) >= SCORE_THRESHOLD)[0]
            if len(rows) == 0:
                rows = np.argsort(-sp)[:20]
            box_rel = (np.abs(c[rows, :4] - p[rows, :4]) / np.maximum(np.abs(p[rows, :4]), 1.0)).max(1)
            score_abs = np.abs((c[rows, 4:5] * c[rows, 5:]) - (p[rows, 4:5] * p[rows, 5:])).max(1)
            all_box.append(box_rel); all_score.append(score_abs)
            log(f"  Écart Core ML/PyTorch sur {len(rows)} lignes à fort score : "
                f"boîte rel. médiane {np.median(box_rel):.4f} p95 {np.percentile(box_rel, 95):.4f} "
                f"max {box_rel.max():.4f} | score abs. médiane {np.median(score_abs):.4f} "
                f"p95 {np.percentile(score_abs, 95):.4f} max {score_abs.max():.4f}")
            dets = decode(cm, r, img.size)
            print_dets("Core ML FP16", dets)
            entry["coreml"] = [(d["classe"], round(d["score"], 3)) for d in dets]
            entry["ecart_boite_rel_p95"] = float(np.percentile(box_rel, 95))
            entry["ecart_score_abs_p95"] = float(np.percentile(score_abs, 95))

        # Détection plausible : au moins la moitié (arrondie au-dessus) des classes attendues est retrouvée.
        found = sorted({d["classe"] for d in dets} & set(expected))
        needed = (len(expected) + 1) // 2
        entry["attendu_trouve"] = found
        log(f"  Classes attendues trouvées : {len(found)}/{len(expected)} ({', '.join(found) or 'aucune'}), "
            f"minimum {needed}")
        if len(found) < needed:
            problems.append(f"{name} : seulement {len(found)}/{len(expected)} classes attendues détectées "
                            f"({', '.join(found) or 'aucune'} ; attendu {', '.join(expected)})")
        report["images"].append(entry)

    if all_box:
        box = np.concatenate(all_box); score = np.concatenate(all_score)
        summary = {
            "lignes": int(len(box)),
            "boite_rel_mediane": float(np.median(box)), "boite_rel_p95": float(np.percentile(box, 95)),
            "boite_rel_max": float(box.max()),
            "score_abs_median": float(np.median(score)), "score_abs_p95": float(np.percentile(score, 95)),
            "score_abs_max": float(score.max()),
        }
        report["ecarts"] = summary
        log("")
        log("Écarts globaux Core ML FP16 / PyTorch FP32 : " + json.dumps(summary))
        if summary["boite_rel_p95"] > MAX_P95_BOX_REL_ERR or summary["boite_rel_mediane"] > MAX_MEDIAN_BOX_REL_ERR:
            problems.append(f"écart de boîtes trop grand ({summary['boite_rel_mediane']:.4f} / p95 {summary['boite_rel_p95']:.4f})")
        if summary["score_abs_p95"] > MAX_P95_SCORE_ABS_ERR or summary["score_abs_median"] > MAX_MEDIAN_SCORE_ABS_ERR:
            problems.append(f"écart de scores trop grand ({summary['score_abs_median']:.4f} / p95 {summary['score_abs_p95']:.4f})")

    report["problemes"] = problems
    report["ok"] = not problems
    return report


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--workdir", type=Path, default=root / "build" / "yolox", help="dossier de travail (clone, poids, images)")
    ap.add_argument("--out", type=Path, default=root / "build" / "model" / "YOLOXs.mlpackage")
    ap.add_argument("--images", type=Path, default=root / "scripts" / "test_images.txt")
    ap.add_argument("--report", type=Path, default=None, help="rapport JSON de vérification (facultatif)")
    ap.add_argument("--skip-coreml", action="store_true", help="partie PyTorch seule (pas de conversion)")
    args = ap.parse_args()

    try:  # sorties lisibles même sur une console non UTF-8
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    import torch
    log(f"Python {platform.python_version()} ({platform.platform()}) ; torch {torch.__version__}")
    torch.set_grad_enabled(False)

    workdir = args.workdir.resolve()
    workdir.mkdir(parents=True, exist_ok=True)
    src = fetch_yolox(workdir)
    check_yolox_source(src)

    weights = download(WEIGHTS_URL, workdir / "yolox_s.pth")
    digest = sha256_of(weights)
    if digest != WEIGHTS_SHA256:
        fail(f"SHA-256 des poids {digest}, attendu {WEIGHTS_SHA256}")
    log(f"Poids : {WEIGHTS_URL} (SHA-256 vérifié)")

    model = build_model(src, weights)
    images = read_test_images(args.images)

    mlmodel = None
    if not args.skip_coreml:
        import coremltools as ct
        log(f"coremltools {ct.__version__}")
        mlmodel = convert(model, args.out.resolve())
        if platform.system() == "Darwin":
            mlmodel = ct.models.MLModel(str(args.out.resolve()))  # recharge le paquet enregistré
        else:
            log("Pas sous macOS : prédiction Core ML impossible, vérification PyTorch seule")
            mlmodel = None

    report = verify(model, mlmodel, images, workdir / "images")
    report.update({"yolox_tag": YOLOX_TAG, "yolox_commit": YOLOX_COMMIT, "torch": torch.__version__,
                   "coreml_verifie": mlmodel is not None})
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")

    log("")
    if report["problemes"]:
        for p in report["problemes"]:
            log(f"PROBLÈME : {p}")
        fail("vérification non concluante")
    if not args.skip_coreml and mlmodel is None:
        fail("conversion faite mais non vérifiée (macOS requis)")
    log("Vérification réussie.")


if __name__ == "__main__":
    main()
