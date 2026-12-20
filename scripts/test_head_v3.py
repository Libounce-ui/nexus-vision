#!/usr/bin/env python3
"""Tests rapides (numpy + Pillow, sans réseau ni PyTorch) du pipeline tête v3 : recadrage identique à l'app,
gradients, apprentissage, WiSE-FT, calibrage, règle d'abstention, export. Lancé en CI avant les étapes lourdes.

Usage : python -I scripts/test_head_v3.py
"""
from __future__ import annotations

import math
import random
import sys
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
import head_v3_lib as H  # noqa: E402
from head_v3_common import (APP_GREY, app_crop, app_square, enlarge_box, image_hash_pct, jitter_box,  # noqa: E402
                            render_square, select_annotations)

FAILED = []


def check(cond: bool, msg: str) -> None:
    print(("ok   " if cond else "ÉCHEC ") + msg)
    if not cond:
        FAILED.append(msg)


def test_app_square() -> None:
    # Boîte dans le coin : le carré est DÉCALÉ dans l'image (PixelSquare), pas centré avec du gris.
    x, y, s = app_square([0, 0, 50, 50], 640, 480)
    check(abs(s - 57.5) < 1e-9 and x == 0 and y == 0, f"coin : carré décalé dans l'image ({x}, {y}, {s})")
    # Boîte pleine image : côté borné au plus grand côté (640), bandes grises haut et bas (y = −80).
    x, y, s = app_square([0, 0, 640, 480], 640, 480)
    check(s == 640 and x == 0 and abs(y + 80) < 1e-9, f"pleine image : côté 640, y −80 ({x}, {y}, {s})")
    # Très petite boîte : côté minimal 8 px.
    x, y, s = app_square([100, 100, 2, 2], 640, 480)
    check(s == 8 and abs(x - 97) < 1e-9, f"petite boîte : côté minimal 8 ({x}, {y}, {s})")
    # Boîte qui déborde : bornée à l'image avant le calcul (clampedToUnit).
    # Boîte qui déborde : bornée à l'image avant le calcul (clampedToUnit) -> 40 x 80, côté 92, carré recalé.
    x, y, s = app_square([600, 400, 100, 100], 640, 480)
    check(abs(s - 92) < 1e-9 and abs(x - 548) < 1e-9 and abs(y - 388) < 1e-9, f"débordement borné ({x}, {y}, {s})")
    check(app_square([700, 10, 5, 5], 640, 480) is None, "boîte hors image -> None")


def test_render() -> None:
    rng = np.random.default_rng(0)
    arr = rng.integers(0, 256, size=(224, 224, 3), dtype=np.uint8)
    img = Image.fromarray(arr)
    out = np.asarray(render_square(img, (0.0, 0.0, 224.0)), dtype=np.int16)
    check(int(np.abs(out - arr).max()) <= 1, "rendu identité (échelle 1) = image d'origine")
    small = Image.new("RGB", (100, 50), (255, 0, 0))
    crop = np.asarray(app_crop(small, [0, 0, 100, 50]))
    check(tuple(crop[2, 112]) == APP_GREY and tuple(crop[112, 112]) == (255, 0, 0),
          "gris hors image, image au centre")
    wide = enlarge_box([10, 10, 20, 20], 1.4, 100, 100)
    check(abs(wide[2] - 28) < 1e-9 and abs(wide[0] - 6) < 1e-9, f"boîte large x1,4 ({wide})")
    j = jitter_box([10, 10, 20, 20], random.Random(1), 100, 100)
    check(all(v >= 0 for v in j) and j[0] + j[2] <= 100, f"boîte bruitée bornée ({[round(v, 2) for v in j]})")


def test_gradients() -> None:
    rng = np.random.default_rng(1)
    N, D, B = 5, 7, 6
    W0 = H.l2n(rng.normal(size=(N, D)))
    W = W0 + 0.1 * rng.normal(size=(N, D))
    X = H.l2n(rng.normal(size=(B, D)))
    y = rng.integers(0, N, size=B)
    mask = np.array([True, True, False, True, True])
    log_s = math.log(7.0)
    _, dW, gs = H.loss_and_grads(W.copy(), log_s, X, y, W0, mask, 0.3)
    eps = 1e-6
    num = np.zeros_like(W)
    for i in range(N):
        for k in range(D):
            Wp, Wm = W.copy(), W.copy()
            Wp[i, k] += eps
            Wm[i, k] -= eps
            num[i, k] = (H.loss_and_grads(Wp, log_s, X, y, W0, mask, 0.3)[0]
                         - H.loss_and_grads(Wm, log_s, X, y, W0, mask, 0.3)[0]) / (2 * eps)
    num[~mask] = 0
    check(float(np.abs(num - dW).max()) < 1e-6, f"gradient W (écart {float(np.abs(num - dW).max()):.2e})")
    ns = (H.loss_and_grads(W.copy(), log_s + eps, X, y, W0, mask, 0.3)[0]
          - H.loss_and_grads(W.copy(), log_s - eps, X, y, W0, mask, 0.3)[0]) / (2 * eps)
    check(abs(ns - gs) < 1e-6, f"gradient log s (écart {abs(ns - gs):.2e})")


def synthetic(seed: int = 0, N: int = 40, D: int = 64, per_class: int = 30):
    """Classes : centre image c_k ; texte = c_k mélangé à un décalage de modalité commun + bruit (comme SigLIP)."""
    rng = np.random.default_rng(seed)
    C = H.l2n(rng.normal(size=(N, D)))
    gap = H.l2n(rng.normal(size=(1, D)))
    T = H.l2n(0.35 * C + 0.9 * gap + 0.35 * H.l2n(rng.normal(size=(N, D))))

    def sample(n):
        y = np.repeat(np.arange(N), n)
        X = H.l2n(C[y] + 2.5 * H.l2n(rng.normal(size=(len(y), D))))
        return X.astype(np.float32), y
    return T, sample


def test_training() -> None:
    T, sample = synthetic()
    N = T.shape[0]
    Xtr, ytr = sample(20)
    Xte, yte = sample(20)
    seen = np.zeros(N, bool)
    seen[: N * 3 // 4] = True
    sel = seen[ytr]
    cfg = H.TrainConfig(epochs=60, batch=256, lr=3e-3, reg=0.1, scale_init=30)
    Wft, s, losses = H.train_head(Xtr[sel], ytr[sel], T, seen, cfg)
    check(losses[-1] < losses[0], f"la perte baisse ({losses[0]:.3f} -> {losses[-1]:.3f})")
    check(np.allclose(np.linalg.norm(Wft, axis=1), 1, atol=1e-5), "lignes normalisées")
    check(np.allclose(Wft[~seen], T[~seen], atol=1e-6), "lignes sans données inchangées")
    acc0 = H.topk_acc(H.ranks(H.scores(Xte, T), yte)[seen[yte]], 1)
    acc1 = H.topk_acc(H.ranks(H.scores(Xte, Wft), yte)[seen[yte]], 1)
    check(acc1 > acc0 + 0.05, f"classes vues : top-1 {acc0:.2f} -> {acc1:.2f}")
    # WiSE : α = 0 redonne le texte ; α intermédiaire garde mieux les classes cachées qu'α = 1 (avec biais γ).
    check(np.allclose(H.wise(T, Wft, 0.0), T, atol=1e-6), "WiSE α = 0 = texte")
    un = ~seen[yte]
    res = {}
    for a in (0.0, 0.5, 1.0):
        for g in (0.0, 0.05, 0.1):
            r = H.ranks(H.scores(Xte, H.wise(T, Wft, a), -g * seen.astype(np.float32)), yte)
            res[(a, g)] = (H.topk_acc(r[~un], 1), H.topk_acc(r[un], 1))
    best = max(res, key=lambda k: H.harmonic(*res[k]))
    check(res[(1.0, 0.0)][1] < res[(0.0, 0.0)][1], "sans précaution, l'ajustement dégrade les classes cachées")
    print("     grille (vues, cachées) :", {k: tuple(round(v, 2) for v in res[k]) for k in res})
    check(H.harmonic(*res[best]) >= H.harmonic(*res[(0.0, 0.0)]), f"le meilleur réglage {best} bat le texte seul")


def test_calibration() -> None:
    rng = np.random.default_rng(3)
    n, N, T_true = 4000, 30, 12.0
    S = rng.normal(size=(n, N)).astype(np.float32) * 0.3
    P = H.softmax(T_true * S.astype(np.float64), axis=1)
    y = np.array([rng.choice(N, p=p) for p in P])
    T = H.fit_temperature(S, y)
    check(abs(T - T_true) / T_true < 0.15, f"température retrouvée ({T:.2f} pour {T_true})")
    conf = H.probs(S, T).max(axis=1)
    corr = H.probs(S, T).argmax(axis=1) == y
    ece, _ = H.reliability(conf, corr)
    ece_bad, _ = H.reliability(H.probs(S, T * 4).max(axis=1), corr)
    check(ece < 0.04 and ece_bad > ece, f"ECE calibré {ece:.3f} < ECE trop confiant {ece_bad:.3f}")
    t = H.threshold_for_precision(conf, corr, 0.5, min_count=20)
    check(t is None or 0 <= t <= 1, f"seuil pour 50 % de précision : {t}")


def test_decision() -> None:
    parents = ["cup", "cup", "bottle", None]          # tasse, verre à shot, bouteille, agrafeuse
    cats = ["Cuisine", "Cuisine", "Cuisine", "Bureau"]
    Mf, fam = H.group_matrix(parents)
    pidx = np.array([fam.index(p) if p else -1 for p in parents])
    Mc, catn = H.group_matrix(cats)
    P = np.array([[0.1, 0.8, 0.05, 0.05],     # précis : verre à shot
                  [0.35, 0.3, 0.05, 0.3],     # famille « cup » (0,65)
                  [0.3, 0.05, 0.3, 0.35],     # catégorie Cuisine (0,65)
                  [0.25, 0.25, 0.25, 0.25]])  # catégorie Cuisine 0,75 -> catégorie
    lvl, ch, sc = H.hierarchical_decision(P, pidx, Mf, Mc, 0.6, 0.6, 0.6)
    check(lvl.tolist() == [0, 1, 2, 2], f"niveaux {lvl.tolist()}")
    check(ch[0] == 1 and fam[ch[1]] == "cup" and catn[ch[2]] == "Cuisine", "choix précis / famille / catégorie")
    lvl2, _, _ = H.hierarchical_decision(P[3:], pidx, Mf, Mc, 0.6, 0.6, 0.9)
    check(lvl2.tolist() == [3], "abstention « objet »")


def test_export_and_split() -> None:
    W = np.random.default_rng(4).normal(size=(3, 768))
    b = H.encode_f16_rows(W)
    back = np.frombuffer(b, dtype="<f2").astype(np.float32).reshape(3, 768)
    check(len(b) == 3 * 768 * 2 and np.allclose(np.linalg.norm(back, axis=1), 1, atol=2e-3), "export float16 normalisé")
    pcts = [image_hash_pct(i) for i in range(10000)]
    share = sum(p < 10 for p in pcts) / len(pcts)
    check(0.07 < share < 0.13, f"répartition dev ≈ 10 % des images ({share:.3f})")
    # Sélection gloutonne : plafond par classe, 2 par image et par classe, licences filtrées.
    lvis = {"images": [{"id": i, "license": 4 if i % 2 else 1,
                        "coco_url": f"http://images.cocodataset.org/train2017/{i:012d}.jpg"} for i in range(50)],
            "annotations": [{"id": k, "image_id": k % 50, "category_id": 1 + k % 3, "bbox": [0, 0, 40, 40]}
                            for k in range(600)]}
    chosen = select_annotations(lvis, {1: 0, 2: 1}, licenses={4}, max_per_class=10, min_side=32,
                                max_per_image=8, seed=0)
    per_cls = {c: sum(1 for a in chosen if a["category_id"] == c) for c in (1, 2, 3)}
    lic_ok = all(a["image_id"] % 2 == 1 for a in chosen)
    check(per_cls[1] <= 10 and per_cls[2] <= 10 and per_cls[3] == 0 and lic_ok,
          f"sélection : {per_cls}, licences respectées {lic_ok}")


def main() -> None:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")   # consoles Windows
    for t in (test_app_square, test_render, test_gradients, test_training, test_calibration, test_decision,
              test_export_and_split):
        print(f"--- {t.__name__}")
        t()
    if FAILED:
        print(f"\n{len(FAILED)} échec(s)")
        sys.exit(1)
    print("\nTous les tests passent.")


if __name__ == "__main__":
    main()
