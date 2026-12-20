#!/usr/bin/env python3
"""Vocabulaire TEMPORAIRE (anglais seulement) pour tester models-v2 de bout en bout.

À n'utiliser que si `data/vocabulary/vocabulary.json` n'existe pas encore. Source : les 1 203 catégories de LVIS v1
(champ `categories` de lvis_v1_val.json, CC BY 4.0 — la même liste que detectron2 `lvis_v1_categories.py`,
Apache-2.0) + les 79 classes COCO hors « person ». `fr` = nom anglais (paramètre fictif), catégorie « Divers ».
Les classes COCO sont fusionnées avec leur catégorie LVIS quand elle existe (id = libellé COCO, champ `lvis`).
Exclu : la catégorie LVIS « person » (aucune entrée désignant une personne, cf. docs/ARCHITECTURE.md).

Usage : python -I scripts/make_temp_vocabulary.py --lvis build/cache/lvis/lvis_v1_val.json.zip --out build/vocab/temp.json
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
from models_v2_common import fail, log  # noqa: E402

COCO = ["person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
        "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
        "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
        "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
        "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
        "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
        "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard",
        "cell phone", "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors",
        "teddy bear", "hair drier", "toothbrush"]

# COCO -> LVIS quand les noms diffèrent (vérifié contre lvis_v1_val.json) ; les autres correspondent par synonyme.
COCO_TO_LVIS = {
    "car": "car_(automobile)", "bus": "bus_(vehicle)", "train": "train_(railroad_vehicle)", "tie": "necktie",
    "skis": "ski", "sports ball": "ball", "wine glass": "wineglass", "orange": "orange_(fruit)",
    "laptop": "laptop_computer", "mouse": "mouse_(computer_equipment)", "remote": "remote_control",
    "keyboard": "computer_keyboard", "cell phone": "cellular_telephone", "microwave": "microwave_oven",
    "hair drier": "hair_dryer",
}
EXCLUDED_LVIS = {"person"}


def lvis_text(name: str) -> str:
    """« mouse_(computer_equipment) » -> « mouse (computer equipment) »."""
    return re.sub(r"\s+", " ", name.replace("_", " ")).strip()


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lvis", type=Path, required=True, help="lvis_v1_val.json.zip (ou .json)")
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()

    if args.lvis.suffix == ".zip":
        with zipfile.ZipFile(args.lvis) as z:
            cats = json.loads(z.read("lvis_v1_val.json"))["categories"]
    else:
        cats = json.loads(args.lvis.read_text(encoding="utf-8"))["categories"]
    if len(cats) != 1203:
        fail(f"{len(cats)} catégories LVIS, 1203 attendues")
    by_name = {c["name"]: c for c in cats}
    synonym_to_name = {}
    for c in cats:
        for s in c["synonyms"]:
            synonym_to_name.setdefault(s, c["name"])

    coco_for_lvis: dict[str, str] = {}
    unmatched_coco = []
    for label in COCO[1:]:
        lv = COCO_TO_LVIS.get(label) or synonym_to_name.get(label.replace(" ", "_"))
        if lv is not None and lv not in by_name:
            fail(f"catégorie LVIS inconnue {lv!r} pour {label!r}")
        if lv is None:
            unmatched_coco.append(label)
        else:
            coco_for_lvis[lv] = label

    entries = []
    for c in sorted(cats, key=lambda c: c["id"]):
        name = c["name"]
        if name in EXCLUDED_LVIS:
            continue
        names = []
        for s in [name] + c["synonyms"]:
            t = lvis_text(s)
            if t not in names:
                names.append(t)
        coco = coco_for_lvis.get(name)
        if coco is not None and coco not in names:
            names.insert(0, coco)
        names = names[:4]
        eid = coco.replace(" ", "_") if coco else re.sub(r"[^a-z0-9]+", "_", name.lower()).strip("_")
        e = {"id": eid, "fr": names[0], "frArticle": names[0], "en": names, "category": "Divers",
             "usage": c.get("def", ""), "lvis": name}
        if coco:
            e["coco"] = coco
        entries.append(e)
    for label in unmatched_coco:
        entries.append({"id": label.replace(" ", "_"), "fr": label, "frArticle": label, "en": [label],
                        "category": "Divers", "usage": "", "coco": label})

    ids = [e["id"] for e in entries]
    dup = {i for i in ids if ids.count(i) > 1}
    for e in entries:   # identifiants LVIS rares en conflit : suffixe stable
        if e["id"] in dup and "coco" not in e:
            e["id"] = f"{e['id']}_lvis{by_name[e['lvis']]['id']}"
    if len(set(e["id"] for e in entries)) != len(entries):
        fail("identifiants en double dans le vocabulaire temporaire")

    out = {"version": 1, "temporary": True,
           "source": "LVIS v1 categories (CC BY 4.0) + COCO 2017 classes; fr = en placeholders",
           "entries": entries}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(out, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    n_coco = sum(1 for e in entries if "coco" in e)
    log(f"Vocabulaire temporaire : {len(entries)} entrées ({n_coco} classes COCO, "
        f"{len(unmatched_coco)} sans catégorie LVIS : {', '.join(unmatched_coco)}) -> {args.out}")


if __name__ == "__main__":
    main()
