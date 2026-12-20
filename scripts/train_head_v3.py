#!/usr/bin/env python3
"""Tête v3 : apprend des lignes de classes sur des embeddings d'images réelles, choisit α (WiSE-FT) et le biais des
classes vues sur un jeu dev, calibre la température, évalue sur LVIS v1 val et exporte un dossier `Vocabulary/`
au MÊME format que models-v2 (vocabulary.json identique, text_embeddings.f16 N x 768 float16 L2-normalisé,
meta.json enrichi). Méthode et limites : docs/models/head_v3.md.

Entrées : embeddings de scripts/extract_embeddings_v3.py (train, dev, val) ; vecteurs texte de référence (models-v2)
et vecteurs texte d'initialisation (scripts/embed_vocabulary.py --template-set v3).

Usage :
  python -I scripts/train_head_v3.py --vocabulary data/vocabulary/vocabulary.json \
      --text-baseline build/v2/Vocabulary --text-init build/text-v3/Vocabulary \
      --train build/cache/head-v3/train.npz --dev build/cache/head-v3/dev.npz --val build/cache/head-v3/val.npz \
      --lvis-val build/cache/lvis/lvis_v1_val.json.zip --out out/Vocabulary --report build/reports/eval_head_v3.md
"""
from __future__ import annotations

import argparse
import collections
import json
import math
import shutil
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
import head_v3_lib as H  # noqa: E402
from head_v3_common import load_lvis_light, log, select_val_images  # noqa: E402
from models_v2_common import SIGLIP_DIM, SIGLIP_ID, SIGLIP_REVISION, read_vocabulary, sha256_of  # noqa: E402

SIZE_BINS = [(0, 32, "< 32 px"), (32, 64, "32–64 px"), (64, 128, "64–128 px"), (128, 1e9, ">= 128 px")]
FREQ_NAMES = {0: "fréquentes (f)", 1: "courantes (c)", 2: "rares (r)"}
WIDE_WEIGHT = 0.7   # poids de la vue large dans la fusion (NexusCore ViewQuality.wideCropFactor)


def pct(x: float) -> str:
    return "—" if x != x else f"{100 * x:.1f} %"


def load_vocab_dir(d: Path, n_expected: int):
    meta = json.loads((d / "meta.json").read_text(encoding="utf-8"))
    T = np.frombuffer((d / "text_embeddings.f16").read_bytes(), dtype="<f2").astype(np.float32)
    T = T.reshape(-1, SIGLIP_DIM)
    if T.shape[0] != n_expected:
        raise SystemExit(f"{d} : {T.shape[0]} lignes, {n_expected} entrées attendues")
    bias = np.asarray(meta["rowBias"], dtype=np.float32) if meta.get("rowBias") else None
    return meta, H.l2n(T), bias


def load_set(p: Path) -> dict:
    with np.load(p, allow_pickle=False) as z:
        d = {k: z[k] for k in ("emb", "entry", "category", "freq", "size", "view", "ann", "image")}
        d["partial"] = bool(z["partial"]) if "partial" in z else False
    d["emb"] = H.l2n(d["emb"].astype(np.float32))
    return d


def subset(d: dict, sel: np.ndarray) -> dict:
    out = {k: (v[sel] if isinstance(v, np.ndarray) and v.shape[:1] == sel.shape[:1] else v) for k, v in d.items()}
    return out


def evaluate(S: np.ndarray, y: np.ndarray) -> tuple[int, float, float]:
    r = H.ranks(S, y)
    return len(y), H.topk_acc(r, 1), H.topk_acc(r, 5)


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--vocabulary", type=Path, default=root / "data" / "vocabulary" / "vocabulary.json")
    ap.add_argument("--text-baseline", type=Path, required=True, help="Vocabulary/ de models-v2 (référence)")
    ap.add_argument("--text-init", type=Path, required=True, help="Vocabulary/ texte v3 (gabarits étendus)")
    ap.add_argument("--train", type=Path, required=True)
    ap.add_argument("--dev", type=Path, required=True)
    ap.add_argument("--val", type=Path, required=True)
    ap.add_argument("--lvis-val", type=Path, default=None, help="pour isoler les 300 images de eval_siglip2.md")
    ap.add_argument("--credits", type=Path, default=None, help="CSV des images d'entraînement (copié à l'export)")
    ap.add_argument("--out", type=Path, required=True, help="dossier Vocabulary/ v3")
    ap.add_argument("--report", type=Path, required=True)
    ap.add_argument("--json", type=Path, default=None)
    ap.add_argument("--holdout-frac", type=float, default=0.2, help="part des classes cachées pour choisir α")
    ap.add_argument("--alphas", default="0,0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8,0.9,1")
    ap.add_argument("--gammas", default="0,0.0025,0.005,0.01,0.02,0.03")
    ap.add_argument("--objective", choices=["hmean", "mean"], default="hmean")
    ap.add_argument("--epochs", type=int, default=40)
    ap.add_argument("--lr", type=float, default=3e-4)
    ap.add_argument("--reg", type=float, default=0.5)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--licenses-note", default="", help="texte : licences des images d'entraînement")
    args = ap.parse_args()
    t0 = time.time()

    vocab = read_vocabulary(args.vocabulary)
    entries = vocab["entries"]
    N = len(entries)
    ids = [e["id"] for e in entries]
    meta_b, Tb, bias_b = load_vocab_dir(args.text_baseline, N)
    meta_i, Ti, _ = load_vocab_dir(args.text_init, N)
    if meta_b.get("vocabularySHA256") != sha256_of(args.vocabulary):
        log("::warning::le vocabulaire de référence (models-v2) diffère du vocabulaire courant")
    parents = [(e.get("coco") or "").strip().lower().replace(" ", "_").replace("-", "_") or None for e in entries]
    Mf, fam_names = H.group_matrix(parents)
    fam_index = {n: j for j, n in enumerate(fam_names)}
    parent_idx = np.array([fam_index[p] if p else -1 for p in parents])
    cat_keys = [e.get("category") or "Divers" for e in entries]
    Mc, cat_names = H.group_matrix(cat_keys)
    cat_idx = np.array([cat_names.index(c) for c in cat_keys])

    tr, dv, va = load_set(args.train), load_set(args.dev), load_set(args.val)
    log(f"train {len(tr['entry'])} vecteurs ({len(set(tr['entry'].tolist()))} classes){' PARTIEL' if tr['partial'] else ''} ; "
        f"dev {len(dv['entry'])} ; val {len(va['entry'])}")
    if len(tr["entry"]) < 500 or len(dv["entry"]) < 100 or len(va["entry"]) < 200:
        raise SystemExit("jeux trop petits pour une mesure fiable")

    # ---------------------------------------------------------------- 1. initialisation texte
    dev_y = dv["entry"]
    zs = {}
    for name, T in (("v2", Tb), ("v3", Ti)):
        zs[name] = evaluate(H.scores(dv["emb"], T), dev_y)
        log(f"Zéro-shot dev, texte {name} : top-1 {pct(zs[name][1])}, top-5 {pct(zs[name][2])}")
    init_name = "v3" if zs["v3"][1] >= zs["v2"][1] else "v2"
    W0 = Ti if init_name == "v3" else Tb
    log(f"Initialisation retenue : texte {init_name}")

    cfg = H.TrainConfig(epochs=args.epochs, lr=args.lr, reg=args.reg, seed=args.seed)
    with_data = np.zeros(N, dtype=bool)
    with_data[np.unique(tr["entry"])] = True

    # ---------------------------------------------------------------- 2. choix de α et γ (classes cachées)
    rng = np.random.default_rng(args.seed)
    data_classes = np.flatnonzero(with_data)
    hidden = rng.choice(data_classes, size=max(1, int(round(args.holdout_frac * len(data_classes)))), replace=False)
    seen_split = with_data.copy()
    seen_split[hidden] = False
    sel = seen_split[tr["entry"]]
    log(f"Choix de α : entraînement sur {int(seen_split.sum())} classes, {len(hidden)} classes cachées")
    Wft_split, s_split, _ = H.train_head(tr["emb"][sel], tr["entry"][sel], W0, seen_split, cfg, log=log)
    dev_seen = seen_split[dev_y]
    alphas = [float(a) for a in args.alphas.split(",")]
    gammas = [float(g) for g in args.gammas.split(",")]
    grid = []
    for a in alphas:
        Wa = H.wise(W0, Wft_split, a)
        for g in gammas:
            b = -g * seen_split.astype(np.float32)
            r = H.ranks(H.scores(dv["emb"], Wa, b), dev_y)
            s_acc = H.topk_acc(r[dev_seen], 1)
            u_acc = H.topk_acc(r[~dev_seen], 1)
            obj = H.harmonic(s_acc, u_acc) if args.objective == "hmean" else 0.5 * (s_acc + u_acc)
            grid.append((a, g, s_acc, u_acc, H.topk_acc(r, 1), obj))
    best = max(grid, key=lambda t: (round(t[5], 6), -t[0], -t[1]))
    alpha, gamma = best[0], best[1]
    log(f"α = {alpha}, γ = {gamma} (vues {pct(best[2])}, cachées {pct(best[3])}, objectif {best[5]:.4f})")

    # ---------------------------------------------------------------- 3. modèle final
    log("Entraînement final (toutes les classes avec données)")
    Wft, s_final, losses = H.train_head(tr["emb"], tr["entry"], W0, with_data, cfg, log=log)
    Wf = H.wise(W0, Wft, alpha)
    bf = (-gamma * with_data.astype(np.float32)) if gamma > 0 else None
    drift = float(np.mean(np.sum(Wf[with_data] * W0[with_data], axis=1)))
    log(f"cos moyen (ligne finale, ligne texte) des classes entraînées : {drift:.3f}")

    # ---------------------------------------------------------------- 4. calibrage (dev)
    S_dev = H.scores(dv["emb"], Wf, bf)
    T_star = H.fit_temperature(S_dev, dev_y)
    P_dev = H.probs(S_dev, T_star)
    conf_dev = P_dev.max(axis=1)
    corr_dev = P_dev.argmax(axis=1) == dev_y
    th_precise = H.threshold_for_precision(conf_dev, corr_dev, 0.70) or 0.40
    th_confirm = H.threshold_for_precision(conf_dev, corr_dev, 0.80) or 0.60
    F_dev = P_dev @ Mf
    fam_ok = (F_dev.argmax(axis=1) == parent_idx[dev_y]) & (parent_idx[dev_y] >= 0)
    th_family = H.threshold_for_precision(F_dev.max(axis=1), fam_ok, 0.75) or 0.50
    C_dev = P_dev @ Mc
    th_category = H.threshold_for_precision(C_dev.max(axis=1), C_dev.argmax(axis=1) == cat_idx[dev_y], 0.75) or 0.55
    log(f"Température {T_star:.2f} ; seuils précis {th_precise}, confirmé {th_confirm}, famille {th_family}, "
        f"catégorie {th_category}")

    # ---------------------------------------------------------------- 5. évaluation (val)
    ls_b = float(meta_b.get("logitScale", 100.0))
    models = {
        "Référence v2 (texte, 4 gabarits)": (Tb, bias_b, ls_b),
        f"Texte {init_name} seul (zéro-shot)": (W0, None, H.fit_temperature(H.scores(dv["emb"], W0), dev_y)),
        "Tête v3 (finale)": (Wf, bf, T_star),
    }
    tight = va["view"] == 0
    vt = subset(va, tight)
    y = vt["entry"]
    first300 = None
    if args.lvis_val:
        lv = load_lvis_light(args.lvis_val)
        first300 = {im["id"] for im in select_val_images(lv, 300, 0)}
        del lv
    groups = {"Toutes les boîtes": np.ones(len(y), bool)}
    if first300:
        groups["300 images de eval_siglip2.md"] = np.isin(vt["image"], list(first300))
    for lo, hi, name in SIZE_BINS:
        groups[f"Boîtes {name}"] = (vt["size"] >= lo) & (vt["size"] < hi)
    for code, name in FREQ_NAMES.items():
        groups[f"Catégories {name}"] = vt["freq"] == code
    groups["Classes avec données d'entraînement"] = with_data[y]
    groups["Classes SANS données d'entraînement"] = ~with_data[y]

    results = {}
    S_by_model = {}
    for mname, (W, b, T) in models.items():
        S = H.scores(vt["emb"], W, b)
        S_by_model[mname] = S
        r = H.ranks(S, y)
        results[mname] = {g: (int(m.sum()), H.topk_acc(r[m], 1), H.topk_acc(r[m], 5)) for g, m in groups.items()}
    base_name, head_name = list(models)[0], list(models)[2]

    # vues : serré, large, fusion (probabilités moyennées, vue large pondérée 0,7)
    view_rows = []
    by_ann = {}
    for i, (a, v) in enumerate(zip(va["ann"].tolist(), va["view"].tolist())):
        by_ann.setdefault(a, {})[v] = i
    pairs = [(d[0], d[1]) for d in by_ann.values() if 0 in d and 1 in d]
    if pairs:
        it, iw = np.array([p[0] for p in pairs]), np.array([p[1] for p in pairs])
        yy = va["entry"][it]
        for mname, (W, b, T) in models.items():
            Pt = H.probs(H.scores(va["emb"][it], W, b), T)
            Pw = H.probs(H.scores(va["emb"][iw], W, b), T)
            Pf = (Pt + WIDE_WEIGHT * Pw) / (1 + WIDE_WEIGHT)
            row = [mname]
            for P in (Pt, Pw, Pf):
                row.append(float((P.argmax(axis=1) == yy).mean()))
            view_rows.append(row)

    # calibrage (val, vue serrée)
    calib = {}
    for mname, (W, b, T) in models.items():
        P = H.probs(S_by_model[mname], T)
        conf = P.max(axis=1)
        corr = P.argmax(axis=1) == y
        ece, rel = H.reliability(conf, corr)
        calib[mname] = {"T": T, "ece": ece, "rel": rel, "cov": H.coverage_table(conf, corr)}

    # décision hiérarchique simulée (tête v3, une vue)
    P_head = H.probs(S_by_model[head_name], T_star)
    lvl, ch, sc = H.hierarchical_decision(P_head, parent_idx, Mf, Mc, th_precise, th_family, th_category)
    dec_rows = []
    for code, name in ((0, "nom précis"), (1, "famille (classe COCO parente)"), (2, "catégorie générale"),
                       (3, "« objet » (abstention)")):
        m = lvl == code
        if code == 0:
            ok = ch[m] == y[m]
        elif code == 1:
            ok = ch[m] == parent_idx[y[m]]
        elif code == 2:
            ok = ch[m] == cat_idx[y[m]]
        else:
            ok = np.zeros(int(m.sum()), bool)
        dec_rows.append((name, float(m.mean()), float(ok.mean()) if m.any() else float("nan")))

    # confusions de la tête
    confusions = collections.Counter()
    top_head = S_by_model[head_name].argmax(axis=1)
    for t_, p_ in zip(y.tolist(), top_head.tolist()):
        if t_ != p_:
            confusions[(ids[t_], ids[p_])] += 1

    head_all, base_all = results[head_name]["Toutes les boîtes"], results[base_name]["Toutes les boîtes"]
    head_un = results[head_name]["Classes SANS données d'entraînement"]
    base_un = results[base_name]["Classes SANS données d'entraînement"]
    unseen_ok = head_un[0] < 50 or head_un[1] >= base_un[1] - 0.05
    improved = bool(head_all[1] > base_all[1] and unseen_ok)

    # ---------------------------------------------------------------- 6. export
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "text_embeddings.f16").write_bytes(H.encode_f16_rows(Wf))
    shutil.copyfile(args.vocabulary, args.out / "vocabulary.json")
    sha = sha256_of(args.out / "vocabulary.json")
    meta = {
        "dim": SIGLIP_DIM, "count": N,
        # `logitScale` = température softmax CALIBRÉE (lue par l'app v0.3 comme v0.4) ; valeurs SigLIP d'origine à part.
        "logitScale": round(T_star, 4), "logitBias": 0.0,
        "siglipLogitScale": meta_b.get("logitScale"), "siglipLogitBias": meta_b.get("logitBias"),
        "model": SIGLIP_ID, "revision": SIGLIP_REVISION,
        "templates": meta_i.get("templates") if init_name == "v3" else meta_b.get("templates"),
        "maxLength": meta_b.get("maxLength", 64), "lowercase": True,
        "dtype": "float16-le", "layout": "row-major [count, dim], row i = entries[i], L2-normalized",
        "vocabularySHA256": sha,
        "temporaryVocabulary": bool(vocab.get("temporary", False)),
        "calibration": {
            "temperature": round(T_star, 4), "method": "temperature-scaling (NLL, dev LVIS train)",
            "preciseThreshold": th_precise, "confirmScore": th_confirm,
            "familyThreshold": th_family, "categoryThreshold": th_category,
            "eceVal": round(calib[head_name]["ece"], 4),
        },
        "head": {
            "version": 3, "method": "cosine-linear head, text-initialized, WiSE-FT interpolation",
            "alpha": alpha, "gamma": gamma, "textInit": init_name, "trainScale": round(s_final, 3),
            "trainVectors": int(len(tr["entry"])), "classesWithData": int(with_data.sum()),
            "data": "LVIS v1 train annotations (CC BY 4.0) on COCO images; " + (args.licenses_note or ""),
            "imageCredits": "HEAD_V3_IMAGE_CREDITS.csv",
        },
    }
    if bf is not None:
        # Ajouté au cosinus avant la température : logit_i = T · (cos_i + rowBias_i). Absent = 0.
        meta["rowBias"] = [round(float(v), 6) for v in bf]
    (args.out / "meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    if args.credits and args.credits.exists():
        shutil.copyfile(args.credits, args.out.parent / "HEAD_V3_IMAGE_CREDITS.csv")
    size = (args.out / "text_embeddings.f16").stat().st_size
    if size != N * SIGLIP_DIM * 2:
        raise SystemExit(f"taille de text_embeddings.f16 inattendue : {size}")

    # ---------------------------------------------------------------- 7. rapport
    M = ["# Tête v3 : évaluation sur LVIS v1 val", "",
         "> Généré par `scripts/train_head_v3.py` (workflow `.github/workflows/head-v3.yml`). Embeddings image "
         "**PyTorch FP32** (pas Core ML 8 bits), boîtes de **vérité terrain**, recadrage identique à l'app. "
         "Ce n'est ni un essai sur l'appareil ni une validation produit.", "",
         "## Données", "",
         f"- Entraînement : {len(tr['entry'])} vecteurs, {int(with_data.sum())} entrées du vocabulaire avec données"
         f"{' (extraction PARTIELLE : délai atteint)' if tr['partial'] else ''}. {args.licenses_note}",
         f"- Dev (images LVIS train mises à part) : {len(dv['entry'])} vecteurs — choix de α/γ, température, seuils.",
         f"- Val (LVIS v1 val, images val2017) : {len(y)} annotations (vue serrée){' PARTIEL' if va['partial'] else ''}.",
         f"- Initialisation texte : **{init_name}** (dev zéro-shot top-1 : v2 {pct(zs['v2'][1])}, v3 {pct(zs['v3'][1])}).",
         f"- WiSE-FT : **α = {alpha}** ; **γ = {gamma}** retranché au cosinus des classes entraînées (`rowBias`), "
         f"objectif {args.objective} (classes vues / cachées) ; cos moyen ligne finale / ligne texte {drift:.3f}.",
         f"- Température calibrée **{T_star:.2f}** (v2 : logitScale {ls_b:.2f}).", "",
         "## Résultats (vue serrée = recadrage de l'app)", "",
         "| Sous-ensemble | n | " + " | ".join(f"{m} top-1 | top-5" for m in models) + " |",
         "|---|---:|" + "---:|---:|" * len(models)]
    for g in groups:
        n = results[base_name][g][0]
        cells = []
        for m in models:
            _, t1, t5 = results[m][g]
            cells += [pct(t1), pct(t5)]
        M.append(f"| {g} | {n} | " + " | ".join(cells) + " |")
    M += ["", f"**Amélioration retenue : {'OUI' if improved else 'NON'}** (top-1 global meilleur que la référence et "
          "classes sans données pas dégradées de plus de 5 points). Une publication `models-v3` exige OUI.", ""]
    if view_rows:
        M += ["## Plusieurs recadrages (serré, large x1,4, fusion des probabilités)", "",
              "| Modèle | serré | large | fusion (large pondéré 0,7) |", "|---|---:|---:|---:|"]
        for r in view_rows:
            M.append(f"| {r[0]} | {pct(r[1])} | {pct(r[2])} | {pct(r[3])} |")
        M.append("")
    M += ["## Calibrage (vue serrée, val)", "",
          "| Modèle | Température | ECE (10 bacs) |", "|---|---:|---:|"]
    for m, c in calib.items():
        M.append(f"| {m} | {c['T']:.2f} | {c['ece']:.3f} |")
    M += ["", "Courbe de fiabilité de la tête v3 (confiance du top-1 → exactitude observée) :", "",
          "| Bac | n | confiance moyenne | exactitude |", "|---|---:|---:|---:|"]
    for lo, hi, k, c, a in calib[head_name]["rel"]:
        M.append(f"| {lo:.1f}–{hi:.1f} | {k} | {pct(c)} | {pct(a)} |")
    M += ["", "Couverture / précision selon le seuil de confiance (tête v3) :", "",
          "| Seuil | Couverture | Précision |", "|---:|---:|---:|"]
    for t, cov, prec in calib[head_name]["cov"]:
        M.append(f"| {t:.1f} | {pct(cov)} | {pct(prec)} |")
    M += ["", f"## Règle d'abstention hiérarchique simulée (une vue ; seuils dev : précis {th_precise}, "
          f"famille {th_family}, catégorie {th_category})", "",
          "| Niveau affiché | Part des objets | Exact à ce niveau |", "|---|---:|---:|"]
    for name, share, acc in dec_rows:
        M.append(f"| {name} | {pct(share)} | {pct(acc)} |")
    M += ["", "Dans l'app, plusieurs vues s'accumulent avant de confirmer (NexusCore `RecognitionEvidence`) : "
          "ces chiffres d'une seule vue sont un minimum.", "",
          "## Choix de α et γ (dev, classes cachées pendant l'entraînement)", "",
          "| α | γ | top-1 classes vues | top-1 classes cachées | top-1 dev | objectif |", "|---:|---:|---:|---:|---:|---:|"]
    for a, g, s_acc, u_acc, all_acc, obj in grid:
        mark = " **←**" if (a, g) == (alpha, gamma) else ""
        M.append(f"| {a} | {g} | {pct(s_acc)} | {pct(u_acc)} | {pct(all_acc)} | {obj:.4f}{mark} |")
    M += ["", "## Confusions les plus fréquentes de la tête v3 (vérité -> réponse)", "",
          "| Vérité | Réponse | n |", "|---|---|---:|"]
    for (g_, p_), c in confusions.most_common(20):
        M.append(f"| {g_} | {p_} | {c} |")
    M += ["", f"Durée de l'entraînement et de l'évaluation : {(time.time() - t0) / 60:.1f} min.", ""]
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text("\n".join(M) + "\n", encoding="utf-8")
    log(f"Écrit {args.report} et {args.out}")
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps({
            "improved": improved, "alpha": alpha, "gamma": gamma, "temperature": T_star, "textInit": init_name,
            "results": {m: {g: list(v) for g, v in r.items()} for m, r in results.items()},
            "views": view_rows, "ece": {m: c["ece"] for m, c in calib.items()},
            "thresholds": {"precise": th_precise, "confirm": th_confirm, "family": th_family,
                           "category": th_category},
            "partial": {"train": tr["partial"], "dev": dv["partial"], "val": va["partial"]},
        }, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    if not math.isfinite(T_star):
        raise SystemExit("température non finie")


if __name__ == "__main__":
    main()
