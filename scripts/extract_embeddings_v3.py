#!/usr/bin/env python3
"""Embeddings image SigLIP 2 (PyTorch, CPU) de recadrages d'objets réels, pour la tête v3 (docs/models/head_v3.md).

Trois jeux :
  train / dev : annotations LVIS v1 train (images COCO train2017/val2017), réparties PAR IMAGE (dev = ~10 % des
                images, hachage déterministe de l'id). Par défaut seules les images sous licence CC BY 2.0, sans
                restriction connue ou du gouvernement américain servent (head_v3_common.STRICT_LICENSES).
  val         : annotations LVIS v1 val sur les images val2017 tirées comme scripts/eval_lvis.py (graine 0) ;
                évaluation seulement (toutes licences : rien n'en est dérivé ni redistribué).

Recadrage EXACTEMENT comme l'app (EmbeddingEncoder.swift / PixelSquare : carré côté max(l,h) x 1,15, décalé pour
rester dans l'image, gris ailleurs, échantillonnage bilinéaire sans anti-crénelage, 224x224), normalisation x/127,5 − 1,
`get_image_features` puis normalisation L2. Vues : `tight` (recadrage de l'app), `wide` (boîte agrandie x1,4 comme la
demande « large » de l'app), `jitter` (boîte bruitée comme un suivi imparfait + miroir horizontal).

Les images sont téléchargées une par une depuis images.cocodataset.org, en mémoire seulement (jamais écrites sur
disque, jamais redistribuées). Point de reprise : le .npz est réécrit régulièrement ; une relance saute les
annotations déjà faites. `--max-minutes` arrête proprement l'extraction (le jeu partiel reste utilisable).

Usage :
  python -I scripts/extract_embeddings_v3.py --split train --lvis-train build/cache/lvis/lvis_v1_train.json.zip \
      --vocabulary data/vocabulary/vocabulary.json --out build/cache/head-v3/train.npz
"""
from __future__ import annotations

import argparse
import collections
import concurrent.futures as cf
import hashlib
import json
import os
import random
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
from head_v3_common import (STRICT_LICENSES, WIDE_SCALE, app_crop, enlarge_box, fetch_image,  # noqa: E402
                            image_hash_pct, jitter_box, load_lvis_light, log, select_annotations,
                            select_val_images, to_minus1_1_batch, vocabulary_lvis_map)
from models_v2_common import SIGLIP_DIM, SIGLIP_ID, SIGLIP_REVISION, read_vocabulary  # noqa: E402

VIEW_CODES = {"tight": 0, "wide": 1, "jitter": 2}
FREQ_CODES = {"f": 0, "c": 1, "r": 2}


def parse_licenses(text: str):
    if text.strip().lower() == "all":
        return None
    if text.strip().lower() == "strict":
        return set(STRICT_LICENSES)
    return {int(x) for x in text.split(",") if x.strip()}


def load_model(threads: int):
    import torch
    from transformers import AutoModel

    torch.set_num_threads(threads)
    model = AutoModel.from_pretrained(SIGLIP_ID, revision=SIGLIP_REVISION, attn_implementation="sdpa",
                                      torch_dtype=torch.float32).eval()
    return model


def embed_batch(model, crops: list[np.ndarray]) -> np.ndarray:
    import torch

    pv = torch.from_numpy(to_minus1_1_batch(crops))
    with torch.inference_mode():
        f = model.get_image_features(pixel_values=pv)
        if not isinstance(f, torch.Tensor):
            f = f.pooler_output
        f = torch.nn.functional.normalize(f.float(), dim=-1)
    return f.numpy()


class Store:
    """Accumulateur avec point de reprise .npz (écriture atomique)."""

    FIELDS = ("emb", "entry", "category", "freq", "size", "view", "ann", "image")

    def __init__(self, path: Path, config_hash: str):
        self.path = path
        self.hash = config_hash
        self.cols = {k: [] for k in self.FIELDS}
        self.done_anns: set[int] = set()
        if path.exists():
            with np.load(path, allow_pickle=False) as z:
                if str(z["config_hash"]) == config_hash:
                    for k in self.FIELDS:
                        self.cols[k] = [z[k]]
                    self.done_anns = set(int(a) for a in z["ann"])
                    log(f"Reprise : {len(self.done_anns)} annotations déjà calculées dans {path}")
                else:
                    log(f"{path} : configuration différente, recalcul complet")

    def add(self, rows: list[dict], embs: np.ndarray) -> None:
        self.cols["emb"].append(embs.astype(np.float16))
        self.cols["entry"].append(np.array([r["entry"] for r in rows], dtype=np.int32))
        self.cols["category"].append(np.array([r["category"] for r in rows], dtype=np.int32))
        self.cols["freq"].append(np.array([r["freq"] for r in rows], dtype=np.uint8))
        self.cols["size"].append(np.array([r["size"] for r in rows], dtype=np.float32))
        self.cols["view"].append(np.array([r["view"] for r in rows], dtype=np.uint8))
        self.cols["ann"].append(np.array([r["ann"] for r in rows], dtype=np.int64))
        self.cols["image"].append(np.array([r["image"] for r in rows], dtype=np.int64))
        self.done_anns.update(r["ann"] for r in rows)

    def arrays(self) -> dict:
        out = {}
        for k in self.FIELDS:
            parts = [p for p in self.cols[k] if len(p)]
            if k == "emb":
                out[k] = np.concatenate(parts) if parts else np.zeros((0, SIGLIP_DIM), np.float16)
            else:
                out[k] = np.concatenate(parts) if parts else np.zeros((0,), np.int64)
        return out

    def save(self, extra: dict) -> int:
        a = self.arrays()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_suffix(".tmp.npz")
        np.savez(tmp, config_hash=np.array(self.hash), **a, **extra)
        os.replace(tmp, self.path)
        return len(a["entry"])


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--split", choices=["train", "dev", "val"], required=True)
    ap.add_argument("--lvis-train", type=Path, help="lvis_v1_train.json.zip (train, dev)")
    ap.add_argument("--lvis-val", type=Path, help="lvis_v1_val.json.zip (val)")
    ap.add_argument("--vocabulary", type=Path, default=root / "data" / "vocabulary" / "vocabulary.json")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--credits", type=Path, default=None, help="CSV des images utilisées (attribution)")
    ap.add_argument("--licenses", default="strict", help="strict | all | liste d'ids COCO (ex. 4,7,8)")
    ap.add_argument("--max-per-class", type=int, default=20)
    ap.add_argument("--max-per-image", type=int, default=8)
    ap.add_argument("--min-side", type=float, default=32, help="côté max minimal de la boîte (px)")
    ap.add_argument("--dev-pct", type=int, default=10, help="pourcentage d'images LVIS train réservées au dev")
    ap.add_argument("--views", default="", help="vues par annotation, ex. tight,wide ; vide = défaut du jeu")
    ap.add_argument("--val-images", type=int, default=500)
    ap.add_argument("--val-max-anns", type=int, default=15)
    ap.add_argument("--val-min-side", type=float, default=8)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--batch", type=int, default=32)
    ap.add_argument("--threads", type=int, default=os.cpu_count() or 4)
    ap.add_argument("--download-workers", type=int, default=8)
    ap.add_argument("--max-minutes", type=float, default=60)
    ap.add_argument("--dry-run", action="store_true", help="sélection seulement (aucun téléchargement d'image)")
    args = ap.parse_args()

    t_start = time.time()
    deadline = t_start + args.max_minutes * 60
    vocab = read_vocabulary(args.vocabulary)
    entries = vocab["entries"]

    if args.split in ("train", "dev"):
        if not args.lvis_train:
            sys.exit("--lvis-train requis")
        lvis = load_lvis_light(args.lvis_train)
        licenses = parse_licenses(args.licenses)
        dev = args.split == "dev"
        cat_to_entry, unknown = vocabulary_lvis_map(entries, lvis)
        if unknown:
            log(f"ATTENTION : {len(unknown)} noms `lvis` du vocabulaire absents de LVIS : {unknown[:15]}")
        anns = select_annotations(
            lvis, cat_to_entry, licenses=licenses,
            max_per_class=(max(2, args.max_per_class // 3) if dev else args.max_per_class),
            min_side=args.min_side, max_per_image=args.max_per_image, seed=args.seed + (1 if dev else 0),
            image_filter=(lambda im: (image_hash_pct(im["id"]) < args.dev_pct) == dev))
        views = [v for v in (args.views or "mixed").split(",") if v]
    else:
        if not args.lvis_val:
            sys.exit("--lvis-val requis")
        lvis = load_lvis_light(args.lvis_val)
        licenses = None
        cat_to_entry, unknown = vocabulary_lvis_map(entries, lvis)
        images = select_val_images(lvis, args.val_images, args.seed)
        wanted = {im["id"] for im in images}
        by_img = collections.defaultdict(list)
        for a in lvis["annotations"]:
            if a["image_id"] in wanted:
                by_img[a["image_id"]].append(a)
        rng = random.Random(args.seed)
        anns = []
        for im in images:   # même filtrage et même tirage que eval_lvis.py
            ok = [a for a in by_img[im["id"]]
                  if a["category_id"] in cat_to_entry and max(a["bbox"][2], a["bbox"][3]) >= args.val_min_side]
            if len(ok) > args.val_max_anns:
                ok = rng.sample(ok, args.val_max_anns)
            anns.extend(ok)
        views = [v for v in (args.views or "tight,wide").split(",") if v]
    for v in views:
        if v not in VIEW_CODES and v != "mixed":
            sys.exit(f"vue inconnue : {v}")

    cats = {c["id"]: c for c in lvis["categories"]}
    images = {im["id"]: im for im in lvis["images"]}
    by_image = collections.defaultdict(list)
    for a in anns:
        by_image[a["image_id"]].append(a)
    n_classes = len({a["category_id"] for a in anns})
    lic_count = collections.Counter(images[i].get("license") for i in by_image)
    log(f"[{args.split}] {len(anns)} annotations, {n_classes} classes, {len(by_image)} images ; vues {views} ; "
        f"licences des images : {dict(sorted(lic_count.items(), key=lambda kv: str(kv[0])))}")

    config = {k: v for k, v in vars(args).items() if k not in ("out", "credits", "max_minutes", "threads",
                                                                 "download_workers", "dry_run", "batch")}
    config["vocabularySHA"] = hashlib.sha256(args.vocabulary.read_bytes()).hexdigest()
    config_hash = hashlib.sha256(json.dumps(config, sort_keys=True, default=str).encode()).hexdigest()[:16]

    if args.credits:
        args.credits.parent.mkdir(parents=True, exist_ok=True)
        with args.credits.open("w", encoding="utf-8") as f:
            f.write("image_id,license_id,coco_url,flickr_url\n")
            for iid in sorted(by_image):
                im = images[iid]
                f.write(f"{iid},{im.get('license', '')},{im.get('coco_url', '')},{im.get('flickr_url', '')}\n")
    if args.dry_run:
        log("Dry run : rien téléchargé.")
        return

    store = Store(args.out, config_hash)
    todo = [(iid, [a for a in lst if a["id"] not in store.done_anns]) for iid, lst in sorted(by_image.items())]
    todo = [(iid, lst) for iid, lst in todo if lst]
    random.Random(args.seed).shuffle(todo)   # un arrêt anticipé garde un échantillon représentatif
    log(f"{len(todo)} images à traiter")

    def prepare(item):
        iid, lst = item
        im = images[iid]
        try:
            img = fetch_image(im["coco_url"])
        except Exception as e:
            return iid, [], str(e)
        W, H = img.size
        rng = random.Random(args.seed * 1_000_003 + iid)
        out = []
        for a in lst:
            for v in views:
                view = v
                if v == "mixed":   # une vue par annotation : moitié recadrage exact, moitié bruité
                    view = "tight" if rng.random() < 0.5 else "jitter"
                box = a["bbox"]
                flip = False
                if view == "wide":
                    box = enlarge_box(box, WIDE_SCALE, W, H)
                elif view == "jitter":
                    box = jitter_box(box, rng, W, H)
                    flip = rng.random() < 0.5
                crop = app_crop(img, box)
                if crop is None:
                    continue
                arr = np.asarray(crop, dtype=np.uint8)
                if flip:
                    arr = arr[:, ::-1, :]
                out.append(({"entry": cat_to_entry[a["category_id"]], "category": a["category_id"],
                             "freq": FREQ_CODES.get(cats[a["category_id"]].get("frequency", "f"), 0),
                             "size": float(max(a["bbox"][2], a["bbox"][3])), "view": VIEW_CODES[view],
                             "ann": int(a["id"]), "image": int(iid)}, np.ascontiguousarray(arr)))
        return iid, out, None

    model = load_model(args.threads)
    log(f"Modèle chargé ({time.time() - t_start:.0f} s depuis le début)")
    chunk = 64
    failures = 0
    done_imgs = 0
    pending_rows, pending_crops = [], []
    t_embed = 0.0
    n_embedded = 0
    last_save = time.time()
    stopped = False
    with cf.ThreadPoolExecutor(args.download_workers) as ex:
        chunks = [todo[i:i + chunk] for i in range(0, len(todo), chunk)]
        future = ex.map(prepare, chunks[0]) if chunks else None
        for ci in range(len(chunks)):
            results = list(future)
            if ci + 1 < len(chunks) and time.time() < deadline:
                future = ex.map(prepare, chunks[ci + 1])   # téléchargement de la tranche suivante pendant le calcul
            for iid, items, err in results:
                done_imgs += 1
                if err:
                    failures += 1
                    if failures <= 10:
                        log(f"  image {iid} ignorée : {err}")
                    continue
                for row, arr in items:
                    pending_rows.append(row)
                    pending_crops.append(arr)
            while len(pending_crops) >= args.batch or (pending_crops and ci == len(chunks) - 1):
                rows, crops = pending_rows[:args.batch], pending_crops[:args.batch]
                del pending_rows[:args.batch], pending_crops[:args.batch]
                t0 = time.time()
                embs = embed_batch(model, crops)
                t_embed += time.time() - t0
                n_embedded += len(crops)
                store.add(rows, embs)
            if time.time() - last_save > 300:
                store.save({"partial": np.array(True)})
                last_save = time.time()
            if ci % 10 == 0 or ci == len(chunks) - 1:
                rate = n_embedded / t_embed if t_embed > 0 else 0
                log(f"  {done_imgs}/{len(todo)} images, {n_embedded} recadrages ({rate:.1f}/s), "
                    f"{(time.time() - t_start) / 60:.1f} min")
            if time.time() >= deadline:
                stopped = ci < len(chunks) - 1
                if stopped:
                    log(f"::warning::{args.split} : délai de {args.max_minutes} min atteint, extraction partielle")
                break
        if pending_crops:   # reste éventuel après un arrêt anticipé
            embs = embed_batch(model, pending_crops)
            store.add(pending_rows, embs)
    n = store.save({"partial": np.array(stopped), "failures": np.array(failures)})
    a = store.arrays()
    log(f"[{args.split}] écrit {args.out} : {n} vecteurs, {len(set(a['ann'].tolist()))} annotations, "
        f"{len(set(a['entry'].tolist()))} entrées ; échecs de téléchargement {failures} ; "
        f"{'PARTIEL' if stopped else 'complet'} ; {(time.time() - t_start) / 60:.1f} min")


if __name__ == "__main__":
    main()
