#!/usr/bin/env python3
"""Mesure de la reconnaissance SigLIP 2 + vocabulaire sur LVIS v1 val (boîtes de vérité, recadrage de l'app).

Pour ~300 images COCO val2017 (sélection fixe, graine 0) annotées dans LVIS v1 val : chaque annotation dont la
catégorie correspond à une entrée du vocabulaire (champ `lvis`) est recadrée comme dans l'app (carré x1,15, borné,
gris), passée dans le modèle **Core ML** (SigLIP2Image.mlpackage, poids retenus par la conversion) et classée
contre Vocabulary/text_embeddings.f16. Rapporte top-1 / top-5 (global, boîtes >= 64 px, par fréquence LVIS),
un échantillon de confusions et les temps Core ML sur l'exécuteur (informatifs). Écrit docs/models/eval_siglip2.md.

Usage :
  python -I scripts/eval_lvis.py --lvis build/cache/lvis/lvis_v1_val.json.zip --model out/SigLIP2Image.mlpackage \
      --vocab out/Vocabulary --out docs/models/eval_siglip2.md
"""
from __future__ import annotations

import argparse
import collections
import concurrent.futures as cf
import json
import platform
import random
import statistics
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
from models_v2_common import (CROP_ENLARGE, CROP_GREY, SIGLIP_DIM, download, fail, load_lvis,  # noqa: E402
                              load_rgb, log, square_crop)

MAX_ANNS_PER_IMAGE = 15
MIN_BOX = 8          # côté max minimal (px) pour évaluer une boîte
BIG_BOX = 64


def load_vocab_dir(d: Path):
    meta = json.loads((d / "meta.json").read_text(encoding="utf-8"))
    vocab = json.loads((d / "vocabulary.json").read_text(encoding="utf-8"))
    entries = vocab["entries"]
    T = np.frombuffer((d / "text_embeddings.f16").read_bytes(), dtype="<f2").astype(np.float32)
    T = T.reshape(meta["count"], meta["dim"])
    if meta["count"] != len(entries) or meta["dim"] != SIGLIP_DIM:
        fail("meta.json incohérent avec vocabulary.json")
    return meta, vocab, entries, T


def select_images(lvis: dict, n: int, seed: int) -> list[dict]:
    """Sélection indépendante du vocabulaire (images en cache stables) : n images val2017 annotées, graine fixe."""
    annotated = {a["image_id"] for a in lvis["annotations"]}
    imgs = sorted((i for i in lvis["images"] if "/val2017/" in i["coco_url"] and i["id"] in annotated),
                  key=lambda i: i["id"])
    random.Random(seed).shuffle(imgs)
    return imgs[:n]


def fetch_all(images: list[dict], cache: Path) -> dict[int, Path]:
    def one(im):
        url = im["coco_url"]
        return im["id"], download(url, cache / url.rsplit("/", 1)[-1])
    out = {}
    with cf.ThreadPoolExecutor(8) as ex:
        for iid, p in ex.map(one, images):
            out[iid] = p
    return out


def latency(model_path: Path, units: dict, img224, n: int = 30) -> dict:
    import coremltools as ct

    res = {}
    for label, cu in units.items():
        try:
            t0 = time.perf_counter()
            m = ct.models.MLModel(str(model_path), compute_units=cu)
            load_ms = (time.perf_counter() - t0) * 1000
            for _ in range(5):
                m.predict({"image": img224})
            ts = []
            for _ in range(n):
                t0 = time.perf_counter()
                m.predict({"image": img224})
                ts.append((time.perf_counter() - t0) * 1000)
            res[label] = {"load_ms": load_ms, "median_ms": statistics.median(ts),
                          "p90_ms": float(np.percentile(ts, 90)), "min_ms": min(ts)}
        except Exception as e:
            res[label] = {"error": f"{type(e).__name__}: {e}"[:200]}
    return res


def pct(x: float) -> str:
    return f"{100 * x:.1f} %"


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lvis", type=Path, required=True)
    ap.add_argument("--model", type=Path, required=True, help="SigLIP2Image.mlpackage évalué")
    ap.add_argument("--fp16-model", type=Path, default=None, help="optionnel : variante FP16 pour les temps")
    ap.add_argument("--vocab", type=Path, required=True, help="dossier Vocabulary/")
    ap.add_argument("--conversion-report", type=Path, default=None)
    ap.add_argument("--images", type=int, default=300)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--cache", type=Path, default=root / "build" / "cache" / "coco")
    ap.add_argument("--out", type=Path, default=root / "docs" / "models" / "eval_siglip2.md")
    ap.add_argument("--json", type=Path, default=None)
    args = ap.parse_args()

    import coremltools as ct

    meta, vocab, entries, T = load_vocab_dir(args.vocab)
    lvis = load_lvis(args.lvis)
    cats = {c["id"]: c for c in lvis["categories"]}
    lvis_to_entries = collections.defaultdict(set)
    for i, e in enumerate(entries):
        if e.get("lvis"):
            lvis_to_entries[e["lvis"]].add(i)
    unknown = sorted(set(lvis_to_entries) - {c["name"] for c in cats.values()})
    if unknown:
        log(f"ATTENTION : {len(unknown)} valeurs `lvis` du vocabulaire absentes de LVIS v1 : {unknown[:20]}")
    mapped_cat_ids = {cid for cid, c in cats.items() if c["name"] in lvis_to_entries}
    log(f"Vocabulaire : {len(entries)} entrées, {len(lvis_to_entries)} catégories LVIS couvertes "
        f"(sur {len(cats)})")

    images = select_images(lvis, args.images, args.seed)
    by_img = collections.defaultdict(list)
    for a in lvis["annotations"]:
        by_img[a["image_id"]].append(a)
    log(f"Téléchargement de {len(images)} images COCO val2017 (cache {args.cache})")
    t0 = time.time()
    paths = fetch_all(images, args.cache)
    log(f"  fait en {time.time() - t0:.0f} s")

    model = ct.models.MLModel(str(args.model), compute_units=ct.ComputeUnit.ALL)
    rng = random.Random(args.seed)
    rows = []
    n_total_anns = n_unmapped = n_small = 0
    t_pred = []
    for im in images:
        anns = by_img[im["id"]]
        n_total_anns += len(anns)
        ok = []
        for a in anns:
            if a["category_id"] not in mapped_cat_ids:
                n_unmapped += 1
            elif max(a["bbox"][2], a["bbox"][3]) < MIN_BOX:
                n_small += 1
            else:
                ok.append(a)
        if len(ok) > MAX_ANNS_PER_IMAGE:
            ok = rng.sample(ok, MAX_ANNS_PER_IMAGE)
        if not ok:
            continue
        img = load_rgb(paths[im["id"]])
        for a in ok:
            crop = square_crop(img, a["bbox"])
            if crop is None:
                continue
            t1 = time.perf_counter()
            e = np.asarray(model.predict({"image": crop})["embedding"], dtype=np.float32).reshape(-1)
            t_pred.append((time.perf_counter() - t1) * 1000)
            sims = T @ e
            top = np.argsort(-sims)[:5]
            gt_name = cats[a["category_id"]]["name"]
            good = lvis_to_entries[gt_name]
            rank = next((k for k, j in enumerate(top) if j in good), None)
            soft = {}
            for tname, temp in (("ls", meta["logitScale"]), ("t100", 100.0)):
                z = temp * (sims - sims[top[0]])
                soft[tname] = float(1.0 / np.exp(z).sum())          # probabilité softmax du top-1
            rows.append({"p1_ls": soft["ls"], "p1_t100": soft["t100"], "image": im["id"], "gt": gt_name, "freq": cats[a["category_id"]]["frequency"],
                         "size": max(a["bbox"][2], a["bbox"][3]), "top": [int(j) for j in top],
                         "rank": rank, "cos1": float(sims[top[0]]),
                         "cos_gt": float(max(sims[j] for j in good))})
    if len(rows) < 200:
        fail(f"seulement {len(rows)} annotations évaluées")
    log(f"{len(rows)} annotations évaluées ; prédiction Core ML médiane {statistics.median(t_pred):.1f} ms")

    def acc(sel):
        sel = list(sel)
        if not sel:
            return (0, float("nan"), float("nan"))
        t1 = sum(r["rank"] == 0 for r in sel) / len(sel)
        t5 = sum(r["rank"] is not None for r in sel) / len(sel)
        return (len(sel), t1, t5)

    groups = {
        "Toutes les boîtes": rows,
        f"Boîtes >= {BIG_BOX} px (côté max)": [r for r in rows if r["size"] >= BIG_BOX],
        f"Boîtes < {BIG_BOX} px": [r for r in rows if r["size"] < BIG_BOX],
        "Catégories LVIS fréquentes (f)": [r for r in rows if r["freq"] == "f"],
        "Catégories LVIS courantes (c)": [r for r in rows if r["freq"] == "c"],
        "Catégories LVIS rares (r)": [r for r in rows if r["freq"] == "r"],
    }
    stats = {k: acc(v) for k, v in groups.items()}
    for k, (n, t1, t5) in stats.items():
        log(f"  {k:36s} n={n:5d}  top-1 {pct(t1):>8s}  top-5 {pct(t5):>8s}")

    def label(i):
        return entries[i]["id"]

    confusions = collections.Counter()
    for r in rows:
        if r["rank"] != 0:
            confusions[(r["gt"], label(r["top"][0]))] += 1
    per_cat = collections.defaultdict(list)
    for r in rows:
        per_cat[r["gt"]].append(r["rank"] == 0)
    worst = sorted(((c, sum(v) / len(v), len(v)) for c, v in per_cat.items() if len(v) >= 8), key=lambda x: x[1])
    best = sorted(((c, sum(v) / len(v), len(v)) for c, v in per_cat.items() if len(v) >= 8), key=lambda x: -x[1])
    errors = [r for r in rows if r["rank"] != 0]
    sample = random.Random(1).sample(errors, min(15, len(errors)))
    cos1 = np.array([r["cos1"] for r in rows])
    right = np.array([r["rank"] == 0 for r in rows])

    # temps Core ML (informatif)
    probe_img = square_crop(load_rgb(paths[images[0]["id"]]), [0, 0, 200, 200])
    units = {"ALL": ct.ComputeUnit.ALL, "CPU_AND_GPU": ct.ComputeUnit.CPU_AND_GPU,
             "CPU_AND_NE": ct.ComputeUnit.CPU_AND_NE, "CPU_ONLY": ct.ComputeUnit.CPU_ONLY}
    lat = {"retenu": latency(args.model, units, probe_img)}
    if args.fp16_model and args.fp16_model.exists():
        lat["fp16"] = latency(args.fp16_model, {"ALL": ct.ComputeUnit.ALL, "CPU_ONLY": ct.ComputeUnit.CPU_ONLY},
                              probe_img)
    conv = json.loads(args.conversion_report.read_text(encoding="utf-8")) if args.conversion_report else {}

    M = []
    M.append("# Évaluation SigLIP 2 + vocabulaire sur LVIS v1 val (Core ML)")
    M.append("")
    M.append("> Généré par `scripts/eval_lvis.py` (workflow `.github/workflows/models-v2.yml`). Mesure sur boîtes de "
             "**vérité terrain** : la qualité du détecteur (boîtes YOLOX, propositions) n'est pas incluse. "
             "Ce n'est ni un essai sur l'appareil ni une validation produit.")
    M.append("")
    M.append("## Protocole")
    M.append("")
    M.append(f"- Modèle évalué : `{args.model.name}` (poids **{conv.get('chosen', '?')}**), prédiction Core ML "
             f"(coremltools {ct.__version__}, `computeUnits = ALL`) sur {platform.platform()}.")
    voc_note = " — **vocabulaire TEMPORAIRE** (catégories LVIS + COCO, anglais seulement)" \
        if meta.get("temporaryVocabulary") else ""
    M.append(f"- Vocabulaire : {meta['count']} entrées{voc_note}, SHA-256 `{meta['vocabularySHA256'][:16]}…` ; "
             f"{len(lvis_to_entries)} catégories LVIS couvertes sur {len(cats)}. Gabarits : "
             + ", ".join(f"« {t} »" for t in meta["templates"]) + ".")
    M.append(f"- Données : annotations LVIS v1 val (CC BY 4.0), {len(images)} images COCO val2017 tirées au hasard "
             f"(graine {args.seed}) ; au plus {MAX_ANNS_PER_IMAGE} annotations par image, boîtes de côté max "
             f">= {MIN_BOX} px.")
    M.append(f"- Annotations parcourues : {n_total_anns} ; hors vocabulaire : {n_unmapped} ; trop petites : {n_small} ; "
             f"**évaluées : {len(rows)}**.")
    M.append(f"- Recadrage identique à l'app : carré centré sur la boîte, côté = max(l, h) x {CROP_ENLARGE}, borné à "
             f"l'image, reste gris {CROP_GREY}, 224x224 bilinéaire.")
    M.append("- Classement : cosinus avec chaque ligne de `text_embeddings.f16` ; bonne réponse = une entrée dont "
             "`lvis` est la catégorie de l'annotation. Sans fusion détecteur, sans objets appris, sans bonus COCO.")
    M.append("")
    M.append("## Résultats")
    M.append("")
    M.append("| Sous-ensemble | Annotations | Top-1 | Top-5 |")
    M.append("|---|---:|---:|---:|")
    for k, (n, t1, t5) in stats.items():
        M.append(f"| {k} | {n} | {pct(t1)} | {pct(t5)} |")
    M.append("")
    M.append("Remarque : les annotations LVIS ne sont pas exhaustives et certaines entrées du vocabulaire sont "
             "quasi synonymes (ex. mug / cup) ; une partie des « erreurs » top-1 sont des réponses acceptables. "
             "Le top-5 mesure ce que l'interface peut proposer en alternatives.")
    M.append("")
    if len(cos1):
        M.append("Cosinus de la meilleure réponse (calibrage du seuil `minConfidence`) :")
        M.append("")
        M.append("| | médiane | 10e centile | 90e centile |")
        M.append("|---|---:|---:|---:|")
        for name, sel in (("top-1 juste", cos1[right]), ("top-1 faux", cos1[~right])):
            if len(sel):
                M.append(f"| {name} | {np.median(sel):.3f} | {np.percentile(sel, 10):.3f} | "
                         f"{np.percentile(sel, 90):.3f} |")
        ls, lb = meta["logitScale"], meta["logitBias"]
        M.append("")
        M.append(f"SigLIP : probabilité = sigmoïde({ls:.2f} x cos + ({lb:.2f})) — `logitScale`/`logitBias` de `meta.json`.")
        M.append("")
    M.append("## Calibrage du seuil de confiance (softmax sur tout le vocabulaire)")
    M.append("")
    M.append("Les cosinus SigLIP sont petits (≈ 0,1) : la sigmoïde SigLIP donne presque toujours < 0,3. Pour un seuil "
             "`minConfidence`, utiliser la probabilité softmax du top-1 sur les N entrées, p1 = softmax(T x cos). "
             "Couverture = part des boîtes au-dessus du seuil ; précision = top-1 juste parmi elles.")
    M.append("")
    M.append("| T | Seuil p1 | Couverture (toutes) | Précision (toutes) | Couverture (>= 64 px) | Précision (>= 64 px) |")
    M.append("|---|---:|---:|---:|---:|---:|")
    big_rows = [r for r in rows if r["size"] >= BIG_BOX]
    for tname, tlabel in (("p1_ls", f"{meta['logitScale']:.1f} (logitScale)"), ("p1_t100", "100")):
        for th in (0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7):
            cells = []
            for sel in (rows, big_rows):
                kept = [r for r in sel if r[tname] >= th]
                cov = len(kept) / len(sel) if sel else float("nan")
                prec = sum(r["rank"] == 0 for r in kept) / len(kept) if kept else float("nan")
                cells += [pct(cov), pct(prec)]
            M.append(f"| {tlabel} | {th:.1f} | " + " | ".join(cells) + " |")
    M.append("")
    M.append("## Confusions les plus fréquentes (vérité -> réponse top-1)")
    M.append("")
    M.append("| Vérité (LVIS) | Réponse | Nombre |")
    M.append("|---|---|---:|")
    for (g, p), c in confusions.most_common(25):
        M.append(f"| {g} | {p} | {c} |")
    M.append("")
    M.append("## Catégories (>= 8 annotations)")
    M.append("")
    M.append("Les moins bien reconnues : " + ", ".join(f"{c} {pct(a)} (n={n})" for c, a, n in worst[:15]) + ".")
    M.append("")
    M.append("Les mieux reconnues : " + ", ".join(f"{c} {pct(a)} (n={n})" for c, a, n in best[:15]) + ".")
    M.append("")
    M.append("## Échantillon d'erreurs (tirage aléatoire)")
    M.append("")
    M.append("| Image | Vérité | Taille (px) | Top-5 proposé | Rang de la vérité |")
    M.append("|---|---|---:|---|---|")
    for r in sample:
        rk = "> 5" if r["rank"] is None else str(r["rank"] + 1)
        M.append(f"| {r['image']:012d} | {r['gt']} | {r['size']:.0f} | "
                 + ", ".join(label(j) for j in r["top"]) + f" | {rk} |")
    M.append("")
    M.append("## Temps Core ML sur l'exécuteur CI (informatif)")
    M.append("")
    M.append("Machine virtuelle macOS de GitHub Actions : pas représentative d'un iPhone/iPad (Neural Engine et GPU "
             "virtualisés ou absents). Pendant l'évaluation : médiane "
             f"{statistics.median(t_pred):.1f} ms par recadrage (`ALL`, prétraitement Python inclus dans l'appel).")
    M.append("")
    M.append("| Poids | computeUnits | Chargement (ms) | Médiane (ms) | 90e centile (ms) |")
    M.append("|---|---|---:|---:|---:|")
    for w, res in lat.items():
        for u, v in res.items():
            if "error" in v:
                M.append(f"| {w} | {u} | erreur : {v['error']} | | |")
            else:
                M.append(f"| {w} | {u} | {v['load_ms']:.0f} | {v['median_ms']:.1f} | {v['p90_ms']:.1f} |")
    M.append("")
    if conv:
        M.append("## Conversion (rappel de `scripts/convert_siglip2.py`)")
        M.append("")
        M.append(f"- Variante retenue : **{conv['chosen']}** (première variante de cosinus min >= "
                 f"{conv['min_cosine_required']} contre PyTorch FP32, 8 images COCO, CPU_ONLY).")
        M.append(f"- Poids gardés en float dans les variantes « +int8 » (analyse de sensibilité) : "
                 + ", ".join(f"`{n}`" for n in conv["int8_sensitivity"]["keep_float"]) + ".")
        M.append("")
        M.append("| Variante | Taille (Mo) | cos min | cos moyen |")
        M.append("|---|---:|---:|---:|")
        for k, v in conv.get("variants", {}).items():
            M.append(f"| {k}{' (retenue)' if k == conv['chosen'] else ''} | {v['size_bytes'] / 1e6:.1f} | "
                     f"{v['min']:.5f} | {v['mean']:.5f} |")
        M.append("")
        M.append(f"- Versions : torch {conv.get('torch')}, transformers {conv.get('transformers')}, "
                 f"coremltools {conv.get('coremltools')}.")
        M.append("")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(M) + "\n", encoding="utf-8")
    log(f"Écrit {args.out}")
    if args.json:
        args.json.write_text(json.dumps({"stats": {k: list(v) for k, v in stats.items()}, "latency": lat,
                                         "n_rows": len(rows)}, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
