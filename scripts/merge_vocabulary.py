#!/usr/bin/env python3
"""Fusionne data/vocabulary/part*.json en data/vocabulary/vocabulary.json.

Règles : doublons fusionnés par `id` (la première occurrence garde nom/usage, on complète `lvis`/`coco`/`en`
manquants) ; contrôle du schéma (docs/ARCHITECTURE.md, « Format du vocabulaire ») ; tri : classes COCO d'abord
(ordre YOLOX), puis par catégorie et nom français. Usage : python scripts/merge_vocabulary.py
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DIR = ROOT / "data" / "vocabulary"

COCO = ["person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
        "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
        "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
        "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
        "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
        "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
        "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard",
        "cell phone", "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors",
        "teddy bear", "hair drier", "toothbrush"]
CATEGORIES = {"Cuisine et vaisselle", "Nourriture et boissons", "Mobilier", "Électronique", "Bureau et papeterie",
              "Vêtements et accessoires", "Salle de bain et hygiène", "Outils et bricolage", "Maison et décoration",
              "Sport et loisirs", "Jouets et jeux", "Musique", "Véhicules et transport", "Animaux",
              "Plantes et nature", "Santé", "Extérieur et ville", "Divers"}
REQUIRED = ["id", "fr", "frArticle", "en", "category", "usage"]


def main() -> int:
    parts = sorted(DIR.glob("part*.json"))
    if not parts:
        print("aucun fichier part*.json")
        return 1
    merged: dict[str, dict] = {}
    errors = []
    for part in parts:
        entries = json.loads(part.read_text(encoding="utf-8"))["entries"]
        print(f"{part.name}: {len(entries)} entrées")
        for e in entries:
            missing = [k for k in REQUIRED if not e.get(k)]
            if missing:
                errors.append(f"{part.name}:{e.get('id')}: champs manquants {missing}")
                continue
            if e["category"] not in CATEGORIES:
                errors.append(f"{e['id']}: catégorie inconnue {e['category']!r}")
            if e.get("coco") and e["coco"] not in COCO[1:]:
                errors.append(f"{e['id']}: coco inconnu {e['coco']!r}")
            if len(e["usage"]) > 140:
                errors.append(f"{e['id']}: usage trop long ({len(e['usage'])})")
            lvis_owner = next((m["id"] for m in merged.values() if e.get("lvis") and m.get("lvis") == e["lvis"]), None)
            if lvis_owner and lvis_owner != e["id"]:
                print(f"  doublon LVIS ignoré : {e['id']} (déjà {lvis_owner})")
                continue
            if e["id"] in merged:
                old = merged[e["id"]]
                for k in ("lvis", "coco"):
                    if not old.get(k) and e.get(k):
                        old[k] = e[k]
                old["en"] = list(dict.fromkeys(old["en"] + e["en"]))[:4]
            else:
                merged[e["id"]] = {k: e[k] for k in ("id", "fr", "frArticle", "en", "category", "usage", "coco", "lvis")
                                   if e.get(k)}
    coco_ids = {c.replace(" ", "_"): c for c in COCO[1:]}
    for cid, label in coco_ids.items():
        if cid not in merged:
            errors.append(f"classe COCO sans entrée : {cid}")
        elif merged[cid].get("coco") != label:
            merged[cid]["coco"] = label
    if errors:
        print("\n".join(errors))
        return 1
    order = {cid: i for i, cid in enumerate(coco_ids)}
    entries = sorted(merged.values(), key=lambda e: (order.get(e["id"], 10_000), e["category"], e["fr"]))
    out = DIR / "vocabulary.json"
    out.write_text(json.dumps({"version": 1, "entries": entries}, ensure_ascii=False, indent=1) + "\n",
                   encoding="utf-8")
    print(f"{out}: {len(entries)} entrées")
    return 0


if __name__ == "__main__":
    sys.exit(main())
