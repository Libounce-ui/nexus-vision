#!/usr/bin/env python3
"""SAM 2.1 tiny (Core ML d'Apple) : téléchargement, description exacte des E/S et prédictions réelles sur macOS.

1. Télécharge les 3 paquets FLOAT16 de `apple/coreml-sam2.1-tiny` (révision figée) et les copie dans --out-sam2.
2. Écrit docs/models/sam2_spec.txt : entrées/sorties (noms, types, formes) de chaque modèle + résultats de
   prédictions réelles (image COCO val2017, point positif, boîte…) comparées au masque de vérité LVIS (IoU), avec
   plusieurs conventions de coordonnées : la bonne convention est celle qui donne une IoU élevée.
3. Écrit docs/models/siglip2_spec.txt (E/S de SigLIP2Image.mlpackage + rappel du contrat) si --siglip est donné.

Usage :
  python -I scripts/probe_sam2.py --lvis build/cache/lvis/lvis_v1_val.json.zip --out-sam2 out/SAM2 \
      --siglip out/SigLIP2Image.mlpackage --siglip-report out/siglip2_conversion.json --docs docs/models
"""
from __future__ import annotations

import argparse
import json
import platform
import shutil
import statistics
import sys
import time
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
from coreml_spec import describe  # noqa: E402
from models_v2_common import (SAM2_ID, SAM2_PACKAGES, SAM2_REVISION, SIGLIP_ID, SIGLIP_REVISION,  # noqa: E402
                              download, fail, load_lvis, load_rgb, log, polygons_to_mask)

WHITELIST = ["cat", "dog", "teddy_bear", "bus_(vehicle)", "pizza", "laptop_computer", "toilet", "umbrella",
             "bear", "giraffe", "elephant", "clock", "banana", "suitcase", "fire_hydrant"]
N_PROBES = 5


# --------------------------------------------------------------------------------------------------
def fetch_sam2(workdir: Path, out: Path) -> list[Path]:
    from huggingface_hub import snapshot_download

    snap = Path(snapshot_download(repo_id=SAM2_ID, revision=SAM2_REVISION,
                                  allow_patterns=[f"{p}/*" for p in SAM2_PACKAGES] + ["README.md"]))
    log(f"SAM 2.1 tiny : {SAM2_ID}@{SAM2_REVISION} -> {snap}")
    out.mkdir(parents=True, exist_ok=True)
    paths = []
    for name in SAM2_PACKAGES:
        src = snap / name
        if not (src / "Manifest.json").exists():
            fail(f"paquet {name} incomplet")
        dst = out / name
        if dst.exists():
            shutil.rmtree(dst)
        shutil.copytree(src, dst, symlinks=False)   # le cache HF contient des liens : on copie les fichiers
        paths.append(dst)
    readme = (snap / "README.md").read_text(encoding="utf-8", errors="replace")
    lic = "apache-2.0" if "license: apache-2.0" in readme else "INCONNUE"
    log(f"Licence déclarée dans la fiche du modèle : {lic}")
    if lic != "apache-2.0":
        fail("licence de la fiche SAM 2.1 tiny différente d'Apache-2.0")
    return paths


def spec_io(mlmodel):
    from coremltools.proto import FeatureTypes_pb2 as ft

    spec = mlmodel.get_spec()
    def arr(f):
        t = f.type
        if t.WhichOneof("Type") == "multiArrayType":
            return {"kind": "array", "shape": list(t.multiArrayType.shape),
                    "dtype": ft.ArrayFeatureType.ArrayDataType.Name(t.multiArrayType.dataType)}
        if t.WhichOneof("Type") == "imageType":
            return {"kind": "image", "w": t.imageType.width, "h": t.imageType.height}
        return {"kind": t.WhichOneof("Type")}
    return ({f.name: arr(f) for f in spec.description.input}, {f.name: arr(f) for f in spec.description.output})


NP_DTYPES = {"FLOAT32": np.float32, "FLOAT16": np.float16, "INT32": np.int32, "DOUBLE": np.float64}


def pick_probes(lvis: dict, n: int) -> list[dict]:
    cats = {c["id"]: c["name"] for c in lvis["categories"]}
    imgs = {i["id"]: i for i in lvis["images"] if "/val2017/" in i["coco_url"]}
    picks, used_cats = [], set()
    for a in sorted(lvis["annotations"], key=lambda a: (a["image_id"], a["id"])):
        name = cats[a["category_id"]]
        im = imgs.get(a["image_id"])
        if im is None or name not in WHITELIST or name in used_cats:
            continue
        frac = a["area"] / (im["width"] * im["height"])
        x, y, w, h = a["bbox"]
        if not (0.06 <= frac <= 0.5) or min(w, h) < 80 or len(a["segmentation"]) != 1:
            continue
        picks.append({"ann": a, "image": im, "category": name})
        used_cats.add(name)
        if len(picks) >= n:
            break
    return picks


def interior_point(mask: np.ndarray) -> tuple[float, float]:
    ys, xs = np.nonzero(mask)
    cy, cx = ys.mean(), xs.mean()
    k = int(np.argmin((ys - cy) ** 2 + (xs - cx) ** 2))
    return float(xs[k]) + 0.5, float(ys[k]) + 0.5


def iou(a: np.ndarray, b: np.ndarray) -> float:
    u = np.logical_or(a, b).sum()
    return float(np.logical_and(a, b).sum() / u) if u else 0.0


def upsample_logits(logits: np.ndarray, w: int, h: int) -> np.ndarray:
    im = Image.fromarray(np.asarray(logits, dtype=np.float32))
    return np.asarray(im.resize((w, h), Image.BILINEAR), dtype=np.float32)


class SAM2:
    def __init__(self, paths: list[Path], compute_units):
        import coremltools as ct

        self.enc, self.prm, self.dec = (ct.models.MLModel(str(p), compute_units=compute_units) for p in paths)
        self.enc_in, self.enc_out = spec_io(self.enc)
        self.prm_in, self.prm_out = spec_io(self.prm)
        self.dec_in, self.dec_out = spec_io(self.dec)
        img_inputs = [k for k, v in self.enc_in.items() if v["kind"] == "image"]
        if len(img_inputs) != 1:
            fail(f"entrée image de l'encodeur introuvable : {self.enc_in}")
        self.img_name = img_inputs[0]
        self.size = (self.enc_in[self.img_name]["w"], self.enc_in[self.img_name]["h"])

    def encode(self, img: Image.Image) -> dict:
        return self.enc.predict({self.img_name: img.resize(self.size, Image.BILINEAR)})

    def prompt(self, points, labels) -> dict:
        names = list(self.prm_in)
        pt_name = next(n for n in names if "point" in n)
        lb_name = next(n for n in names if "label" in n)
        pts = np.asarray(points, dtype=NP_DTYPES[self.prm_in[pt_name]["dtype"]]).reshape(1, -1, 2)
        lbs = np.asarray(labels, dtype=NP_DTYPES[self.prm_in[lb_name]["dtype"]]).reshape(1, -1)
        return self.prm.predict({pt_name: pts, lb_name: lbs})

    def decode(self, enc: dict, prm: dict) -> dict:
        pool = {**enc, **prm}
        feed = {}
        for name, info in self.dec_in.items():
            src = name if name in pool else (name + "s" if name + "s" in pool else None)
            if src is None:
                fail(f"entrée du décodeur {name!r} sans source parmi {list(pool)}")
            feed[name] = np.asarray(pool[src]).astype(NP_DTYPES.get(info.get("dtype"), np.float32))
        return self.dec.predict(feed)

    def mask_and_scores(self, out: dict):
        masks = next(np.asarray(v) for k, v in out.items() if np.asarray(v).ndim == 4)
        scores = next(np.asarray(v) for k, v in out.items() if np.asarray(v).ndim == 2)
        return masks, scores


def timed(fn, n: int) -> list[float]:
    ts = []
    for _ in range(n):
        t0 = time.perf_counter()
        fn()
        ts.append((time.perf_counter() - t0) * 1000)
    return ts


def run_probes(sam: SAM2, picks: list[dict], cache: Path, art: Path) -> tuple[list[dict], dict]:
    S = sam.size[0]
    results = []
    art.mkdir(parents=True, exist_ok=True)
    for pk in picks:
        im = pk["image"]
        path = download(im["coco_url"], cache / im["coco_url"].rsplit("/", 1)[-1])
        img = load_rgb(path)
        W, H = img.size
        gt = polygons_to_mask(pk["ann"]["segmentation"], W, H)
        px, py = interior_point(gt)
        x, y, w, h = pk["ann"]["bbox"]
        sx, sy = S / W, S / H
        p1024 = (px * sx, py * sy)
        b0, b1 = (x * sx, y * sy), ((x + w) * sx, (y + h) * sy)
        neg = (max(0.0, x - 0.05 * w) * sx, max(0.0, y - 0.05 * h) * sy)   # coin hors de l'objet
        variants = {
            "point (x,y en 1024, label 1)": ([p1024], [1]),
            "point + remplissage (0,0, label -1)": ([p1024, (0, 0)], [1, -1]),
            "point + point négatif (label 0)": ([p1024, neg], [1, 0]),
            "boîte seule (coins labels 2,3)": ([b0, b1], [2, 3]),
            "boîte + point positif (2,3,1)": ([b0, b1, p1024], [2, 3, 1]),
            "TÉMOIN boîte x/y inversés": ([(b0[1], b0[0]), (b1[1], b1[0])], [2, 3]),
            "TÉMOIN boîte normalisée 0-1 (sans x1024)": ([(x / W, y / H), ((x + w) / W, (y + h) / H)], [2, 3]),
            "TÉMOIN point x/y inversés": ([(p1024[1], p1024[0])], [1]),
            "TÉMOIN point normalisé 0-1 (sans x1024)": ([(px / W, py / H)], [1]),
        }
        enc = sam.encode(img)
        entry = {"image": path.name, "size": [W, H], "category": pk["category"], "point_px": [px, py],
                 "bbox": [x, y, w, h], "variants": {}}
        for vname, (pts, lbs) in variants.items():
            try:
                prm = sam.prompt(pts, lbs)
                out = sam.decode(enc, prm)
                masks, scores = sam.mask_and_scores(out)
                best = int(np.argmax(scores[0]))
                ious = [iou(upsample_logits(masks[0, k], W, H) > 0, gt) for k in range(masks.shape[1])]
                entry["variants"][vname] = {
                    "iou_best_score": ious[best], "best_index": best, "ious": ious,
                    "scores": [float(s) for s in scores[0]],
                    "logit_range": [float(masks.min()), float(masks.max())],
                    "mask_shape": list(masks.shape), "scores_shape": list(scores.shape),
                    "n_points": len(pts), "sparse_shape": list(np.asarray(prm[next(k for k in prm if "sparse" in k)]).shape),
                }
                if vname.startswith("point (x,y"):
                    m = upsample_logits(masks[0, best], W, H) > 0
                    ov = np.asarray(img, dtype=np.float32)
                    ov[m] = ov[m] * 0.45 + np.array([30, 144, 255]) * 0.55
                    o = Image.fromarray(ov.astype(np.uint8))
                    d = ImageDraw.Draw(o)
                    d.ellipse([px - 6, py - 6, px + 6, py + 6], fill=(255, 40, 40), outline=(255, 255, 255))
                    o.save(art / f"sam2_{path.stem}_{pk['category']}.jpg", quality=85)
            except Exception as e:  # une convention refusée par le modèle est un résultat en soi
                entry["variants"][vname] = {"error": f"{type(e).__name__}: {e}"[:300]}
        results.append(entry)
        log(f"  {path.name} {pk['category']:16s} " + " | ".join(
            f"{k[:18]}: {v.get('iou_best_score', float('nan')):.3f}" for k, v in entry["variants"].items()))
    # temps (informatifs)
    img = load_rgb(cache / picks[0]["image"]["coco_url"].rsplit("/", 1)[-1])
    enc = sam.encode(img)
    prm = sam.prompt([(512.0, 512.0)], [1])
    sam.decode(enc, prm)
    timing = {
        "image_encoder_ms": timed(lambda: sam.encode(img), 5),
        "prompt_encoder_ms": timed(lambda: sam.prompt([(512.0, 512.0)], [1]), 10),
        "mask_decoder_ms": timed(lambda: sam.decode(enc, prm), 10),
    }
    return results, timing


def summarize(results: list[dict]) -> dict:
    names = list(results[0]["variants"])
    out = {}
    for n in names:
        vals = [r["variants"][n].get("iou_best_score") for r in results]
        ok = [v for v in vals if v is not None]
        oracle = [max(r["variants"][n]["ious"]) for r in results if "ious" in r["variants"][n]]
        out[n] = {"mean_iou": float(np.mean(ok)) if ok else None, "n": len(ok),
                  "mean_iou_best_of_3": float(np.mean(oracle)) if oracle else None,
                  "errors": len(vals) - len(ok)}
    return out


def med(ts: list[float]) -> str:
    return f"médiane {statistics.median(ts):.1f} ms (min {min(ts):.1f}, max {max(ts):.1f}, n={len(ts)})"


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--workdir", type=Path, default=root / "build" / "sam2")
    ap.add_argument("--lvis", type=Path, required=True)
    ap.add_argument("--images-cache", type=Path, default=root / "build" / "cache" / "coco")
    ap.add_argument("--out-sam2", type=Path, default=root / "build" / "models-v2" / "SAM2")
    ap.add_argument("--siglip", type=Path, default=None)
    ap.add_argument("--siglip-report", type=Path, default=None)
    ap.add_argument("--docs", type=Path, default=root / "docs" / "models")
    ap.add_argument("--artifacts", type=Path, default=root / "build" / "probe")
    ap.add_argument("--report", type=Path, default=None)
    args = ap.parse_args()

    import coremltools as ct

    paths = fetch_sam2(args.workdir, args.out_sam2)
    lvis = load_lvis(args.lvis)
    picks = pick_probes(lvis, N_PROBES)
    if len(picks) < 3:
        fail("pas assez d'annotations de test")
    del lvis

    log("SAM 2.1 tiny, computeUnits = ALL")
    sam = SAM2(paths, ct.ComputeUnit.ALL)
    results, timing_all = run_probes(sam, picks, args.images_cache, args.artifacts)
    summary = summarize(results)
    log("SAM 2.1 tiny, computeUnits = CPU_ONLY (temps seulement)")
    sam_cpu = SAM2(paths, ct.ComputeUnit.CPU_ONLY)
    _, timing_cpu = run_probes(sam_cpu, picks[:1], args.images_cache, args.artifacts / "cpu")

    ref = "boîte + point positif (2,3,1)"
    checks = {ref: (0.85, None), "boîte seule (coins labels 2,3)": (0.85, None),
              "TÉMOIN boîte x/y inversés": (None, 0.7), "TÉMOIN boîte normalisée 0-1 (sans x1024)": (None, 0.3),
              "TÉMOIN point normalisé 0-1 (sans x1024)": (None, 0.3)}
    for n, (lo, hi) in checks.items():
        v = summary[n]["mean_iou"]
        if v is None or (lo is not None and v < lo) or (hi is not None and v > hi):
            fail(f"IoU moyenne « {n} » = {v} hors des bornes attendues ({lo}, {hi}) : contrat SAM 2 non établi")
    first = results[0]["variants"][ref]

    L = []
    L.append("SAM 2.1 tiny — Core ML (Apple) — contrat d'entrée/sortie mesuré pour Nexus Vision")
    L.append("=" * 100)
    L.append(f"Source : https://huggingface.co/{SAM2_ID} @ {SAM2_REVISION}")
    L.append("Licence : Apache-2.0 (fiche du modèle Core ML ; modèle d'origine facebook/sam2.1-hiera-tiny, Apache-2.0).")
    L.append(f"Fichiers : {', '.join(SAM2_PACKAGES)} (copiés tels quels dans SAM2/).")
    L.append(f"Mesuré sur : {platform.platform()} ({platform.machine()}), coremltools {ct.__version__}.")
    L.append("Généré par scripts/probe_sam2.py (workflow .github/workflows/models-v2.yml) — ne pas éditer à la main.")
    L.append("")
    L.append("CONTRAT (vérifié par les prédictions ci-dessous)")
    L.append("-" * 100)
    S = sam.size[0]
    L.append(f"1. Encodeur d'image : entrée `{sam.img_name}` image {sam.size[0]}x{sam.size[1]} (voir le type de couleur et")
    L.append("   la normalisation insérée plus bas) ; l'image (ou le recadrage carré) est REDIMENSIONNÉE en carré sans")
    L.append("   conserver les proportions, comme SAM 2 d'origine (pas de bandes). Sorties : "
             + ", ".join(f"`{k}` {v.get('shape')}" for k, v in sam.enc_out.items()) + ".")
    L.append("   Calculer une fois par image (ou recadrage) ; réutiliser pour plusieurs invites.")
    pin = sam.prm_in
    L.append("2. Encodeur d'invite : " + ", ".join(f"`{k}` {v.get('dtype')} {v.get('shape')}" for k, v in pin.items())
             + " ; sorties " + ", ".join(f"`{k}` {v.get('shape')}" for k, v in sam.prm_out.items()) + ".")
    L.append(f"   Coordonnées en PIXELS de l'image d'entrée {S}x{S} : x{S} = x_px / largeur x {S}, "
             f"y{S} = y_px / hauteur x {S} (origine en haut à gauche, x vers la droite, y vers le bas).")
    L.append("   Étiquettes : 1 = point positif, 0 = point négatif, 2 = coin haut-gauche de boîte, 3 = coin bas-droite,")
    L.append("   -1 = point de remplissage (ignoré). Nombre de points N variable (voir « formes admises »).")
    sp = {v["n_points"]: v["sparse_shape"] for r in results for v in r["variants"].values() if "sparse_shape" in v}
    L.append("   Mesuré : N points -> `sparse_embeddings` " + ", ".join(f"N={n}: {sp[n]}" for n in sorted(sp))
             + " ; le décodeur n'accepte que les formes énumérées (voir plus bas) : respecter N maximal en conséquence.")
    L.append(f"   Types : `points` et `labels` sont des MultiArray {pin[next(k for k in pin if 'point' in k)]['dtype']} "
             "dans ce modèle (pas Int32 comme dans sam2-studio, écrit pour la variante Small) ; ici essayés en FLOAT16.")
    L.append("3. Décodeur de masque : entrées " + ", ".join(f"`{k}`" for k in sam.dec_in)
             + " (sorties des deux encodeurs, mêmes noms ; `sparse_embedding` <- `sparse_embeddings`, "
               "`dense_embedding` <- `dense_embeddings`).")
    L.append(f"   Sorties : masques {first['mask_shape']} = LOGITS (min/max observés {first['logit_range'][0]:.1f} / "
             f"{first['logit_range'][1]:.1f}) sur toute l'image d'entrée {S}x{S} à 1/4 de résolution ; "
             f"scores {first['scores_shape']} = IoU prédite de chaque masque.")
    L.append("   Masque retenu = argmax(scores) ; agrandir bilinéairement les logits à la taille de l'image d'origine")
    L.append("   (largeur x hauteur, donc sans proportions), puis seuil logit > 0 (= sigmoïde > 0,5).")
    L.append("")
    L.append("IoU MOYENNE avec le masque de vérité LVIS (masque = argmax des scores), par convention d'invite")
    L.append("-" * 100)
    for n, s in summary.items():
        mi = "erreur" if s["mean_iou"] is None else f"{s['mean_iou']:.3f}"
        mo = "" if s.get("mean_iou_best_of_3") is None else f"{s['mean_iou_best_of_3']:.3f}"
        L.append(f"  {n:45s} {mi:>8s}   meilleur des 3 : {mo:>6s}   (n={s['n']}, refus={s['errors']})")
    L.append("  -> Un point seul est ambigu (SAM choisit souvent une partie : fenêtre du bus, écran du portable) ;")
    L.append("     avec la boîte (+ points), l'IoU est élevée : l'app doit TOUJOURS donner une boîte quand elle en a une.")
    L.append("  -> les TÉMOINS (x/y inversés, coordonnées 0-1) doivent être nettement plus bas : ils prouvent l'unité")
    L.append("     et l'ordre des coordonnées.")
    L.append("")
    L.append("DÉTAIL PAR IMAGE (COCO val2017, annotation LVIS v1 val, CC BY 4.0)")
    L.append("-" * 100)
    for r in results:
        L.append(f"  {r['image']} {r['size'][0]}x{r['size'][1]} « {r['category']} » point ({r['point_px'][0]:.0f}, "
                 f"{r['point_px'][1]:.0f}) px, boîte {[round(v) for v in r['bbox']]}")
        for n, v in r["variants"].items():
            if "error" in v:
                L.append(f"      {n:45s} ERREUR {v['error']}")
            else:
                L.append(f"      {n:45s} IoU {v['iou_best_score']:.3f} (masque {v['best_index']}, IoU des 3 "
                         f"{[round(x, 3) for x in v['ious']]}, scores {[round(x, 3) for x in v['scores']]})")
    L.append("")
    L.append("TEMPS SUR L'EXÉCUTEUR CI (informatif ; machine virtuelle macOS, pas un iPhone/iPad)")
    L.append("-" * 100)
    for label, t in (("ALL", timing_all), ("CPU_ONLY", timing_cpu)):
        for k, v in t.items():
            L.append(f"  {label:9s} {k:18s} {med(v)}")
    L.append("")
    L.append("REMARQUE : au chargement avec computeUnits ALL, le journal E5RT signale « Could not infer a new output shape")
    L.append("for conv_transpose when output_shape is given as an input » (formes dynamiques du décodeur) ; les prédictions")
    L.append("restent correctes (IoU ci-dessus). À surveiller sur l'appareil (repli possible sur CPU pour ce modèle).")
    L.append("")
    L.append("SPÉCIFICATIONS CORE ML EXACTES")
    L.append("-" * 100)
    for p in paths:
        L.append(describe(p))
    args.docs.mkdir(parents=True, exist_ok=True)
    (args.docs / "sam2_spec.txt").write_text("\n".join(L) + "\n", encoding="utf-8")
    log(f"Écrit {args.docs / 'sam2_spec.txt'}")

    if args.siglip:
        rep = json.loads(args.siglip_report.read_text(encoding="utf-8")) if args.siglip_report else {}
        G = ["SigLIP2Image.mlpackage — contrat d'entrée/sortie pour Nexus Vision", "=" * 100,
             f"Source : https://huggingface.co/{SIGLIP_ID} @ {SIGLIP_REVISION} (Apache-2.0), tour image seule.",
             "Conversion : scripts/convert_siglip2.py (coremltools, mlprogram, iOS 17+ ; précision : voir VÉRIFICATION).",
             "Généré par scripts/probe_sam2.py — ne pas éditer à la main.", "",
             "CONTRAT", "-" * 100,
             "Entrée `image` : image RGB 224x224. Le modèle applique x/127,5 - 1 (moyenne = écart-type = 0,5, comme",
             "  SiglipImageProcessor : redimensionnement bilinéaire 224x224 SANS recadrage central).",
             "  Recadrage de l'app : carré centré sur la boîte, côté = max(l, h) x 1,15, borné à l'image, zones hors",
             "  image en gris (128,128,128), puis 224x224 bilinéaire (scripts/models_v2_common.py, square_crop).",
             "Sortie `embedding` : Float32 [1, 768], norme L2 = 1 (normalisé dans le graphe). Similarité = produit",
             "  scalaire avec les lignes de Vocabulary/text_embeddings.f16 (déjà normalisées). Probabilité SigLIP :",
             "  sigmoïde(logitScale x cos + logitBias) avec les valeurs de Vocabulary/meta.json.", ""]
        if rep:
            G += ["VÉRIFICATION (cosinus PyTorch FP32 vs Core ML, 8 images COCO réelles, CPU_ONLY)", "-" * 100]
            for k, v in rep["variants"].items():
                mark = "  <- RETENU" if k == rep["chosen"] else ""
                G.append(f"  {k:20s} {v['size_bytes'] / 1e6:6.1f} Mo   cos min {v['min']:.5f}   moyen {v['mean']:.5f}{mark}")
            G += ["  fp16 = calcul FP16 partout ; mixed_res = FP32 pour " + ", ".join(rep["fp32_ops_in_mixed_res"]) + " ;",
                  "  mixed_mm16 = FP16 seulement pour " + ", ".join(rep["fp16_ops_in_mixed_mm16"]) + ", le reste en FP32 ;",
                  "  fp32 = FP32 partout. +int8all = tous les poids >= 2048 valeurs en int8 linéaire symétrique par canal ;",
                  "  +int8 = idem sauf les poids gardés en float par l'analyse de sensibilité : "
                  + (", ".join(rep["int8_sensitivity"]["keep_float"]) or "aucun") + ".",
                  f"  Seuil : cos min >= {rep['min_cosine_required']} ; première variante acceptable dans l'ordre de "
                  "préférence (taille, FP16) retenue.",
                  "  Conséquence appareil : les opérations FP32 ne tournent pas sur le Neural Engine (GPU/CPU) ;",
                  "  la variante FP16 pure plafonne à cos ~0,98 (grandes activations de SigLIP) et n'a pas été retenue.",
                  f"  Versions : torch {rep.get('torch')}, transformers {rep.get('transformers')}, "
                  f"coremltools {rep.get('coremltools')}", ""]
        G += ["SPÉCIFICATION CORE ML EXACTE", "-" * 100, describe(args.siglip, "SigLIP2Image.mlpackage")]
        (args.docs / "siglip2_spec.txt").write_text("\n".join(G) + "\n", encoding="utf-8")
        log(f"Écrit {args.docs / 'siglip2_spec.txt'}")

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps({"summary": summary, "results": results, "timing_all": timing_all,
                                           "timing_cpu_only": timing_cpu}, indent=2, ensure_ascii=False) + "\n",
                               encoding="utf-8")


if __name__ == "__main__":
    main()
