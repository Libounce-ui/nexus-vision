#!/usr/bin/env python3
"""Vecteurs texte SigLIP 2 du vocabulaire Nexus Vision -> dossier `Vocabulary/`.

Pour chaque entrée : moyenne des embeddings texte (L2-normalisés) de ses noms anglais `en` x gabarits de phrase
(« prompt ensembling »), puis nouvelle normalisation L2. Texte en minuscules, jetons complétés à 64
(padding="max_length", comme à l'entraînement de SigLIP ; seul `input_ids` est passé, cf. tokenizer_config).

Sorties (docs/ARCHITECTURE.md, « v0.3 » -> « Modèles ») :
  Vocabulary/text_embeddings.f16 : N x 768 float16 petit-boutiste, ligne i = entries[i] ;
  Vocabulary/vocabulary.json     : copie octet pour octet du vocabulaire d'entrée ;
  Vocabulary/meta.json           : dim, count, logitScale (= exp(logit_scale)), logitBias, model, templates, …

Usage : python -I scripts/embed_vocabulary.py --vocabulary data/vocabulary/vocabulary.json --out out/Vocabulary
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
from models_v2_common import (SIGLIP_DIM, SIGLIP_ID, SIGLIP_REVISION, SIGLIP_SIZE, TEXT_MAX_LENGTH,  # noqa: E402
                              fail, fetch_check_images, load_rgb, log, read_vocabulary, sha256_of)

TEMPLATES = [
    "a photo of a {}.",
    "a photo of the {}.",
    "a close-up photo of a {}.",
    "a {} in a home.",
]
# Gabarits v3 (tête v3, docs/models/head_v3.md) : les 4 de v2 + variations de taille, de cadrage et de lumière
# proches des recadrages de caméra (flous, sombres, partiels). Coût texte ≈ 2x v2 avec les synonymes LVIS.
TEMPLATES_V3 = TEMPLATES + [
    "a cropped photo of a {}.",
    "a blurry photo of a {}.",
    "a dark photo of a {}.",
    "a photo of a small {}.",
]
TEMPLATE_SETS = {"v2": TEMPLATES, "v3": TEMPLATES_V3}
BATCH = 128


def lvis_synonyms(lvis_path: Path | None) -> dict[str, list[str]]:
    """Nom de catégorie LVIS -> synonymes lisibles (« _ » -> espace) ; {} sans fichier. Données CC BY 4.0."""
    if lvis_path is None:
        return {}
    import zipfile

    if lvis_path.suffix == ".zip":
        with zipfile.ZipFile(lvis_path) as z:
            name = next(n for n in z.namelist() if n.endswith(".json"))
            data = json.loads(z.read(name), object_hook=lambda d: (d.pop("segmentation", None), d)[1])
    else:
        data = json.loads(lvis_path.read_text(encoding="utf-8"))
    out = {}
    for c in data["categories"]:
        syn = [s.replace("_", " ").strip() for s in c.get("synonyms", []) if isinstance(s, str) and s.strip()]
        out[c["name"]] = syn
    return out


def entry_names(entry: dict, synonyms: dict[str, list[str]], max_names: int) -> list[str]:
    """Noms anglais de l'entrée (`en`, dans l'ordre) complétés par les synonymes LVIS, sans doublon, ≤ max_names."""
    names: list[str] = []
    seen = set()
    for n in list(entry["en"]) + synonyms.get(entry.get("lvis") or "", []):
        key = n.strip().lower()
        if key and key not in seen:
            seen.add(key)
            names.append(n.strip())
        if len(names) >= max_names:
            break
    return names


def render(template: str, name: str) -> str:
    """Gabarit + nom, en minuscules ; « a » devient « an » devant une voyelle (a apple -> an apple)."""
    text = template.format(name.strip()).lower()
    return re.sub(r"\ba (?=[aeiou])", "an ", text)


def text_features(model, tokenizer, texts: list[str]) -> np.ndarray:
    import torch

    feats = []
    for i in range(0, len(texts), BATCH):
        tok = tokenizer(texts[i:i + BATCH], padding="max_length", max_length=TEXT_MAX_LENGTH, truncation=True,
                        return_tensors="pt")
        with torch.no_grad():
            f = model.get_text_features(input_ids=tok["input_ids"])
            if not isinstance(f, torch.Tensor):
                f = f.pooler_output
        feats.append(torch.nn.functional.normalize(f.float(), dim=-1).numpy())
        if (i // BATCH) % 20 == 0:
            log(f"  {min(i + BATCH, len(texts))}/{len(texts)} phrases")
    return np.concatenate(feats, axis=0)


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--vocabulary", type=Path, default=root / "data" / "vocabulary" / "vocabulary.json")
    ap.add_argument("--out", type=Path, default=root / "build" / "models-v2" / "Vocabulary")
    ap.add_argument("--workdir", type=Path, default=root / "build" / "siglip2")
    ap.add_argument("--report", type=Path, default=None, help="JSON de contrôle (zéro-shot sur images de test)")
    ap.add_argument("--template-set", choices=sorted(TEMPLATE_SETS), default="v2",
                    help="v2 : 4 gabarits (models-v2) ; v3 : gabarits étendus (tête v3)")
    ap.add_argument("--lvis", type=Path, default=None, help="lvis_v1_*.json(.zip) : ajoute les synonymes LVIS")
    ap.add_argument("--max-names", type=int, default=4, help="noms par entrée (en + synonymes LVIS)")
    args = ap.parse_args()
    templates = TEMPLATE_SETS[args.template_set]
    synonyms = lvis_synonyms(args.lvis)

    import torch
    from transformers import AutoModel, AutoProcessor, AutoTokenizer

    vocab = read_vocabulary(args.vocabulary)
    entries = vocab["entries"]
    log(f"Vocabulaire {args.vocabulary} : {len(entries)} entrées"
        + (" (TEMPORAIRE)" if vocab.get("temporary") else ""))

    model = AutoModel.from_pretrained(SIGLIP_ID, revision=SIGLIP_REVISION, attn_implementation="eager",
                                      torch_dtype=torch.float32).eval()
    tokenizer = AutoTokenizer.from_pretrained(SIGLIP_ID, revision=SIGLIP_REVISION)
    log(f"Tokenizer {type(tokenizer).__name__} ; entrées du modèle : {tokenizer.model_input_names}")
    sample = tokenizer(["a photo of a mug."], padding="max_length", max_length=TEXT_MAX_LENGTH)["input_ids"][0]
    log(f"  exemple : {len(sample)} jetons, début {sample[:10]}, fin {sample[-3:]}")
    if len(sample) != TEXT_MAX_LENGTH:
        fail("le tokenizer ne complète pas à 64 jetons")

    texts, owner = [], []
    for i, e in enumerate(entries):
        names = entry_names(e, synonyms, max(1, args.max_names)) if synonyms else e["en"]
        for name in names:
            for t in templates:
                texts.append(render(t, name))
                owner.append(i)
    log(f"{len(texts)} phrases ({len(templates)} gabarits, jeu {args.template_set}"
        f"{', synonymes LVIS' if synonyms else ''}), ex. {texts[:2]}")
    t0 = time.time()
    feats = text_features(model, tokenizer, texts)
    log(f"Encodage texte : {time.time() - t0:.0f} s")

    owner_a = np.asarray(owner)
    emb = np.zeros((len(entries), SIGLIP_DIM), dtype=np.float64)
    np.add.at(emb, owner_a, feats.astype(np.float64))
    emb /= np.linalg.norm(emb, axis=1, keepdims=True)
    emb16 = emb.astype("<f2")
    if not np.all(np.isfinite(emb16)):
        fail("valeurs non finies dans les embeddings")

    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "text_embeddings.f16").write_bytes(emb16.tobytes(order="C"))
    shutil.copyfile(args.vocabulary, args.out / "vocabulary.json")
    sha = sha256_of(args.out / "vocabulary.json")
    if sha != sha256_of(args.vocabulary):
        fail("la copie du vocabulaire diffère de l'original")
    logit_scale = float(model.logit_scale.exp().item())
    logit_bias = float(model.logit_bias.item())
    meta = {
        "dim": SIGLIP_DIM, "count": len(entries),
        "logitScale": logit_scale, "logitBias": logit_bias,
        "model": SIGLIP_ID, "revision": SIGLIP_REVISION,
        "templates": templates, "maxLength": TEXT_MAX_LENGTH, "lowercase": True,
        "templateSet": args.template_set, "names": "en+lvis-synonyms" if synonyms else "en",
        "dtype": "float16-le", "layout": "row-major [count, dim], row i = entries[i], L2-normalized",
        "vocabularySHA256": sha,
        "temporaryVocabulary": bool(vocab.get("temporary", False)),
    }
    (args.out / "meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    size = (args.out / "text_embeddings.f16").stat().st_size
    if size != len(entries) * SIGLIP_DIM * 2:
        fail(f"taille de text_embeddings.f16 inattendue : {size}")
    log(f"Écrit {args.out} : {len(entries)} x {SIGLIP_DIM} float16 ({size / 1e6:.2f} Mo) ; "
        f"logitScale {logit_scale:.3f}, logitBias {logit_bias:.3f}")

    # Contrôle zéro-shot (PyTorch) : les 5 meilleures entrées pour chaque image de vérification.
    processor = AutoProcessor.from_pretrained(SIGLIP_ID, revision=SIGLIP_REVISION, use_fast=False)
    T = emb16.astype(np.float32)
    checks = []
    paths = fetch_check_images(args.workdir / "images")
    cat_top = []
    for p in paths:
        img = load_rgb(p)
        pv = processor(images=[img], return_tensors="pt")["pixel_values"]
        with torch.no_grad():
            f = model.get_image_features(pixel_values=pv)
            if not isinstance(f, torch.Tensor):
                f = f.pooler_output
            f = torch.nn.functional.normalize(f, dim=-1)[0].numpy()
        sims = T @ f
        top = np.argsort(-sims)[:5]
        probs = 1 / (1 + np.exp(-(logit_scale * sims[top] + logit_bias)))
        checks.append({"image": p.name, "top5": [
            {"id": entries[j]["id"], "cos": round(float(sims[j]), 4), "sigmoid": round(float(q), 4)}
            for j, q in zip(top, probs)]})
        log(f"  {p.name} ({SIGLIP_SIZE}px plein cadre) : "
            + ", ".join(f"{entries[j]['id']} {sims[j]:.3f}" for j in top))
        if p.name == "000000039769.jpg":
            cat_top = [entries[j] for j in top]
    if not any(e.get("coco") == "cat" or e.get("lvis") == "cat" for e in cat_top):
        fail("contrôle : « cat » absent du top-5 de l'image des deux chats (vecteurs texte suspects)")
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps({"meta": meta, "zero_shot_full_images": checks}, indent=2,
                                          ensure_ascii=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
