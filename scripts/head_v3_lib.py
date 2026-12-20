"""Tête de classification « v3 » : apprentissage, interpolation WiSE-FT, calibrage, métriques — numpy seulement.

Modèle (docs/models/head_v3.md) : classifieur cosinus sur les embeddings image SigLIP 2 gelés,
    logit_c = s · cos(x, w_c)  (+ biais par classe à l'export : cos + b_c, puis × température)
avec w_c initialisé par l'embedding texte de la classe (ensemble de gabarits). Seules les lignes des classes qui ont
des données d'entraînement bougent ; régularisation L2 vers l'initialisation texte. Après l'entraînement, on
interpole (WiSE-FT, Wortsman et al. 2022) : w = normalise((1 − α) t + α w_ft), α choisi sur validation pour garder la
généralisation aux classes sans données. Les lignes restent L2-normalisées : même format que text_embeddings.f16.

Tout est déterministe (graine) et testable sur données synthétiques (scripts/test_head_v3.py).
"""
from __future__ import annotations

import math
from dataclasses import dataclass

import numpy as np


def l2n(a: np.ndarray, axis: int = -1) -> np.ndarray:
    n = np.linalg.norm(a, axis=axis, keepdims=True)
    return a / np.maximum(n, 1e-12)


def softmax(z: np.ndarray, axis: int = -1) -> np.ndarray:
    z = z - z.max(axis=axis, keepdims=True)
    e = np.exp(z)
    return e / e.sum(axis=axis, keepdims=True)


# --------------------------------------------------------------------------------------------------
# Apprentissage
# --------------------------------------------------------------------------------------------------

@dataclass
class TrainConfig:
    epochs: int = 40
    batch: int = 1024
    lr: float = 3e-4
    reg: float = 0.5           # λ/2 Σ_c ||w_c − w0_c||² sur les lignes entraînables
    scale_init: float = 100.0  # échelle de départ du cosinus (apprise), ≈ logitScale de SigLIP
    seed: int = 0


def loss_and_grads(W: np.ndarray, log_s: float, X: np.ndarray, y: np.ndarray, W0: np.ndarray,
                   mask: np.ndarray, reg: float, sample_w: np.ndarray | None = None):
    """Entropie croisée du classifieur cosinus + régularisation ; gradients par rapport à W et log s.

    X : (B, D) normalisés ; y : (B,) indices ; mask : (N,) bool, lignes entraînables (les autres ont un gradient nul).
    """
    B = X.shape[0]
    norms = np.maximum(np.linalg.norm(W, axis=1, keepdims=True), 1e-12)
    Wn = W / norms
    s = math.exp(log_s)
    cos = X @ Wn.T                                   # (B, N)
    P = softmax(s * cos, axis=1)
    sw = np.ones(B, dtype=W.dtype) if sample_w is None else sample_w.astype(W.dtype)
    sw_sum = float(sw.sum())
    nll = -np.log(np.maximum(P[np.arange(B), y], 1e-30))
    loss = float((sw * nll).sum() / sw_sum)
    G = P
    G[np.arange(B), y] -= 1.0
    G *= (sw / sw_sum)[:, None]                      # dL/dlogits
    g_log_s = float((G * cos).sum() * s)
    dWn = s * (G.T @ X)                              # (N, D)
    dW = (dWn - Wn * (dWn * Wn).sum(axis=1, keepdims=True)) / norms
    diff = W - W0
    loss += 0.5 * reg * float((diff[mask] ** 2).sum())
    dW += reg * diff
    dW[~mask] = 0.0
    return loss, dW, g_log_s


def train_head(X: np.ndarray, y: np.ndarray, W0: np.ndarray, trainable: np.ndarray, cfg: TrainConfig,
               log=None, sample_w: np.ndarray | None = None) -> tuple[np.ndarray, float, list[float]]:
    """Adam sur W (N, D) et log s. Renvoie (W normalisé, s, pertes par époque)."""
    rng = np.random.default_rng(cfg.seed)
    X = X.astype(np.float32)
    W0 = l2n(W0.astype(np.float32))
    W = W0.copy()
    log_s = math.log(cfg.scale_init)
    mW = np.zeros_like(W)
    vW = np.zeros_like(W)
    ms = vs = 0.0
    b1, b2, eps = 0.9, 0.999, 1e-8
    t = 0
    n = X.shape[0]
    losses = []
    for ep in range(cfg.epochs):
        order = rng.permutation(n)
        tot = 0.0
        for i in range(0, n, cfg.batch):
            idx = order[i:i + cfg.batch]
            loss, dW, gs = loss_and_grads(W, log_s, X[idx], y[idx], W0, trainable, cfg.reg,
                                          None if sample_w is None else sample_w[idx])
            t += 1
            mW = b1 * mW + (1 - b1) * dW
            vW = b2 * vW + (1 - b2) * dW * dW
            W -= cfg.lr * (mW / (1 - b1 ** t)) / (np.sqrt(vW / (1 - b2 ** t)) + eps)
            ms = b1 * ms + (1 - b1) * gs
            vs = b2 * vs + (1 - b2) * gs * gs
            log_s -= cfg.lr * 10 * (ms / (1 - b1 ** t)) / (math.sqrt(vs / (1 - b2 ** t)) + eps)
            log_s = min(max(log_s, math.log(1.0)), math.log(500.0))
            tot += loss * len(idx)
        losses.append(tot / n)
        if log and (ep % 10 == 0 or ep == cfg.epochs - 1):
            log(f"    époque {ep + 1}/{cfg.epochs} : perte {losses[-1]:.4f}, échelle {math.exp(log_s):.1f}")
    return l2n(W), math.exp(log_s), losses


def wise(W0: np.ndarray, Wft: np.ndarray, alpha: float) -> np.ndarray:
    """Interpolation WiSE-FT des lignes normalisées."""
    return l2n((1 - alpha) * l2n(W0) + alpha * l2n(Wft)).astype(np.float32)


# --------------------------------------------------------------------------------------------------
# Évaluation
# --------------------------------------------------------------------------------------------------

def scores(X: np.ndarray, W: np.ndarray, bias: np.ndarray | None = None, chunk: int = 8192) -> np.ndarray:
    """cos(x, w_c) + b_c (unités de cosinus), float32 (n, N)."""
    out = np.empty((X.shape[0], W.shape[0]), dtype=np.float32)
    Wt = W.astype(np.float32).T
    for i in range(0, X.shape[0], chunk):
        out[i:i + chunk] = X[i:i + chunk].astype(np.float32) @ Wt
    if bias is not None:
        out += bias.astype(np.float32)[None, :]
    return out


def ranks(S: np.ndarray, y: np.ndarray) -> np.ndarray:
    """Rang (0 = premier) de la bonne classe ; égalités comptées défavorablement."""
    true = S[np.arange(S.shape[0]), y][:, None]
    return (S > true).sum(axis=1)


def topk_acc(r: np.ndarray, k: int) -> float:
    return float((r < k).mean()) if len(r) else float("nan")


def nll(S: np.ndarray, y: np.ndarray, T: float) -> float:
    z = T * S
    z = z - z.max(axis=1, keepdims=True)
    lse = np.log(np.exp(z).sum(axis=1))
    return float((lse - z[np.arange(len(y)), y]).mean())


def fit_temperature(S: np.ndarray, y: np.ndarray, lo: float = 1.0, hi: float = 1000.0, iters: int = 60) -> float:
    """Température minimisant la NLL (recherche par section dorée sur log T ; NLL convexe en T)."""
    a, b = math.log(lo), math.log(hi)
    g = (math.sqrt(5) - 1) / 2
    c, d = b - g * (b - a), a + g * (b - a)
    fc, fd = nll(S, y, math.exp(c)), nll(S, y, math.exp(d))
    for _ in range(iters):
        if fc < fd:
            b, d, fd = d, c, fc
            c = b - g * (b - a)
            fc = nll(S, y, math.exp(c))
        else:
            a, c, fc = c, d, fd
            d = a + g * (b - a)
            fd = nll(S, y, math.exp(d))
    return math.exp((a + b) / 2)


def probs(S: np.ndarray, T: float) -> np.ndarray:
    return softmax(T * S.astype(np.float64), axis=1)


def reliability(conf: np.ndarray, correct: np.ndarray, bins: int = 10):
    """Courbe de fiabilité (bacs égaux sur [0,1]) et ECE (erreur de calibrage attendue)."""
    edges = np.linspace(0, 1, bins + 1)
    rows = []
    ece = 0.0
    n = len(conf)
    for i in range(bins):
        lo, hi = edges[i], edges[i + 1]
        sel = (conf >= lo) & ((conf < hi) if i < bins - 1 else (conf <= hi))
        k = int(sel.sum())
        if k == 0:
            rows.append((lo, hi, 0, float("nan"), float("nan")))
            continue
        c, a = float(conf[sel].mean()), float(correct[sel].mean())
        ece += k / n * abs(c - a)
        rows.append((lo, hi, k, c, a))
    return float(ece), rows


def threshold_for_precision(conf: np.ndarray, correct: np.ndarray, target: float, min_count: int = 30) -> float | None:
    """Plus petit seuil t (pas 0,01) tel que la précision des réponses de confiance ≥ t atteigne `target`."""
    for t in np.arange(0.0, 1.0001, 0.01):
        sel = conf >= t
        if int(sel.sum()) < min_count:
            return None
        if float(correct[sel].mean()) >= target:
            return float(round(t, 2))
    return None


def coverage_table(conf: np.ndarray, correct: np.ndarray, thresholds=(0.0, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9)):
    out = []
    for t in thresholds:
        sel = conf >= t
        cov = float(sel.mean()) if len(conf) else float("nan")
        prec = float(correct[sel].mean()) if sel.any() else float("nan")
        out.append((t, cov, prec))
    return out


def harmonic(a: float, b: float) -> float:
    if not (a > 0 and b > 0):
        return 0.0
    return 2 * a * b / (a + b)


# --------------------------------------------------------------------------------------------------
# Règle de décision hiérarchique (miroir de NexusCore RecognitionEvidence, une seule vue)
# --------------------------------------------------------------------------------------------------

def group_matrix(keys: list[str | None]) -> tuple[np.ndarray, list[str]]:
    """Matrice d'appartenance (N, G) des entrées à des groupes (parent COCO, catégorie) ; None = aucun groupe."""
    names = sorted({k for k in keys if k})
    index = {k: j for j, k in enumerate(names)}
    M = np.zeros((len(keys), len(names)), dtype=np.float32)
    for i, k in enumerate(keys):
        if k:
            M[i, index[k]] = 1.0
    return M, names


def hierarchical_decision(P: np.ndarray, parents: np.ndarray, Mf: np.ndarray, Mc: np.ndarray,
                          precise: float, family: float, category: float):
    """Pour chaque ligne de probabilités P (n, N) : niveau de décision et indice choisi.

    niveaux : 0 précis (entrée), 1 famille (parent COCO : indice de groupe), 2 catégorie, 3 « objet ».
    `parents` : (N,) indice de groupe famille de chaque entrée (−1 sans parent).
    """
    top = P.argmax(axis=1)
    ptop = P[np.arange(len(top)), top]
    F = P @ Mf if Mf.shape[1] else np.zeros((len(P), 0))
    C = P @ Mc if Mc.shape[1] else np.zeros((len(P), 0))
    level = np.full(len(P), 3, dtype=np.int8)
    choice = np.full(len(P), -1, dtype=np.int64)
    score = np.zeros(len(P))
    for i in range(len(P)):
        if ptop[i] >= precise:
            level[i], choice[i], score[i] = 0, top[i], ptop[i]
            continue
        if F.shape[1]:
            f = int(F[i].argmax())
            if F[i, f] >= family:
                level[i], choice[i], score[i] = 1, f, F[i, f]
                continue
        if C.shape[1]:
            c = int(C[i].argmax())
            if C[i, c] >= category:
                level[i], choice[i], score[i] = 2, c, C[i, c]
                continue
        score[i] = ptop[i]
    return level, choice, score


def encode_f16_rows(W: np.ndarray) -> bytes:
    W = l2n(W.astype(np.float64))
    w16 = W.astype("<f2")
    if not np.all(np.isfinite(w16)):
        raise ValueError("valeurs non finies dans la matrice exportée")
    return w16.tobytes(order="C")
