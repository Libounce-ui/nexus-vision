#!/usr/bin/env python3
"""SigLIP 2 B/16-224 (tour image) -> Core ML `SigLIP2Image.mlpackage` pour Nexus Vision, puis vérification.

Contrat (docs/ARCHITECTURE.md, « v0.3 » -> « Modèles ») :
  - entrée  `image`     : ImageType RGB 224x224 ; le modèle normalise lui-même : x/127,5 - 1 (moyenne = écart-type
                          = 0,5 du processeur SigLIP), redimensionnement bilinéaire sans recadrage fait par l'app ;
  - sortie  `embedding` : Float32 [1, 768], L2-normalisé dans le graphe (sortie `get_image_features` = tête MAP).
  - mlprogram, iOS 17 minimum, calcul FP16 ; poids quantifiés 8 bits (linéaire symétrique par canal) si la
    similarité cosinus PyTorch/Core ML reste >= 0,99 sur toutes les images de vérification, sinon FP16.

La conversion et `predict` exigent macOS (coremltools). Avec --skip-coreml, seule la partie PyTorch tourne.

Usage :
  python -I scripts/convert_siglip2.py --workdir build/siglip2 --out out/SigLIP2Image.mlpackage --report out/siglip2.json
"""
from __future__ import annotations

import argparse
import json
import platform
import shutil
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))  # modules du dépôt seulement (python -I)
from models_v2_common import (SIGLIP_DIM, SIGLIP_ID, SIGLIP_REVISION, SIGLIP_SIZE, cosine,  # noqa: E402
                              fail, fetch_check_images, load_rgb, log, to_minus1_1)

MIN_COSINE = 0.99


def load_siglip():
    import torch
    from transformers import AutoModel, AutoProcessor

    model = AutoModel.from_pretrained(SIGLIP_ID, revision=SIGLIP_REVISION, attn_implementation="eager",
                                      torch_dtype=torch.float32).eval()
    processor = AutoProcessor.from_pretrained(SIGLIP_ID, revision=SIGLIP_REVISION, use_fast=False)
    return model, processor


def check_preprocessing(model, processor) -> dict:
    """Vérifie dans la configuration réelle les hypothèses de normalisation du contrat."""
    ip = processor.image_processor
    info = {
        "model_type": model.config.model_type,
        "image_processor": type(ip).__name__,
        "image_mean": list(ip.image_mean), "image_std": list(ip.image_std),
        "rescale_factor": ip.rescale_factor, "size": dict(ip.size), "resample": int(ip.resample),
        "do_resize": ip.do_resize, "do_rescale": ip.do_rescale, "do_normalize": ip.do_normalize,
        "do_center_crop": getattr(ip, "do_center_crop", None),
        "vision_hidden_size": model.config.vision_config.hidden_size,
        "image_size": model.config.vision_config.image_size,
        "patch_size": model.config.vision_config.patch_size,
    }
    log(f"Prétraitement SigLIP 2 : {json.dumps(info)}")
    if info["model_type"] != "siglip":
        fail(f"model_type {info['model_type']!r}, 'siglip' attendu (variante à résolution fixe)")
    if info["image_mean"] != [0.5] * 3 or info["image_std"] != [0.5] * 3:
        fail("moyenne/écart-type différents de 0,5 : le contrat x/127,5 - 1 serait faux")
    if abs(info["rescale_factor"] - 1 / 255) > 1e-9 or not (info["do_rescale"] and info["do_normalize"]):
        fail("rescale 1/255 + normalisation attendus")
    if info["size"] != {"height": SIGLIP_SIZE, "width": SIGLIP_SIZE} or not info["do_resize"]:
        fail(f"redimensionnement {info['size']} inattendu")
    if info["do_center_crop"]:
        fail("recadrage central inattendu")
    if info["resample"] != 2:   # PIL.Image.BILINEAR
        fail(f"rééchantillonnage {info['resample']} (bilinéaire = 2 attendu)")
    if info["vision_hidden_size"] != SIGLIP_DIM or info["image_size"] != SIGLIP_SIZE:
        fail("dimensions du modèle inattendues")
    return info


def make_embedder(model):
    """Module tracé : pixels [-1, 1] -> embedding L2-normalisé (sans débordement FP16)."""
    import torch

    class ImageEmbedder(torch.nn.Module):
        def __init__(self, m):
            super().__init__()
            self.m = m

        def forward(self, pixel_values):
            f = self.m.get_image_features(pixel_values=pixel_values)
            if not isinstance(f, torch.Tensor):   # selon la version de transformers
                f = f.pooler_output
            # Normalisation L2 stable en FP16 : on divise d'abord par max|f| pour que la somme des carrés
            # reste <= 768 (pas de débordement), puis par la norme.
            m = f.abs().amax(dim=-1, keepdim=True) + 1e-6
            g = f / m
            return g / torch.sqrt((g * g).sum(dim=-1, keepdim=True) + 1e-12)

    return ImageEmbedder(model).eval()


def pytorch_embeddings(model, processor, wrapper, images) -> tuple[list[np.ndarray], list[dict]]:
    import torch

    refs, notes = [], []
    for img in images:
        pv = processor(images=[img], return_tensors="pt")["pixel_values"]
        img224 = img.resize((SIGLIP_SIZE, SIGLIP_SIZE), resample=2)
        manual = torch.from_numpy(to_minus1_1(img224))
        with torch.no_grad():
            raw = model.get_image_features(pixel_values=pv)
            if not isinstance(raw, torch.Tensor):
                raw = raw.pooler_output
            ref = torch.nn.functional.normalize(raw, dim=-1)[0].numpy()
            via_wrapper = wrapper(manual)[0].numpy()
        notes.append({
            "preproc_max_abs_diff": float((pv - manual).abs().max()),   # processeur HF vs x/127,5 - 1 maison
            "raw_norm": float(raw.norm()), "raw_max_abs": float(raw.abs().max()),
            "cos_wrapper_vs_processor": cosine(via_wrapper, ref),
        })
        refs.append(ref)
    return refs, notes


def trace(wrapper):
    import torch

    # Tête MAP = nn.MultiheadAttention : pas de chemin rapide natif (op non convertible) pendant la trace.
    if hasattr(torch.backends, "mha"):
        torch.backends.mha.set_fastpath_enabled(False)
    example = torch.rand(1, 3, SIGLIP_SIZE, SIGLIP_SIZE) * 2 - 1
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, example, check_trace=False)
        d = (traced(example) - wrapper(example)).abs().max().item()
    log(f"torch.jit.trace OK (écart trace/eager {d:.2e})")
    if d > 1e-4:
        fail("la trace diffère du modèle eager")
    return traced


# Variantes de précision de calcul. SigLIP a de très grandes activations dans le flux résiduel : en FP16 pur, le
# cosinus avec PyTorch plafonne vers 0,98 (mesuré). « mixed_res » garde en FP32 normalisations, softmax,
# réductions et additions résiduelles ; « mixed_mm16 » ne garde en FP16 que les produits matriciels.
FP32_OPS = {"layer_norm", "softmax", "reduce_sum", "reduce_mean", "reduce_max", "reduce_l2_norm", "sqrt", "rsqrt",
            "real_div", "pow", "square", "add"}
FP16_MATMUL_OPS = {"linear", "matmul", "conv", "einsum"}
PRECISIONS = ("fp16", "mixed_res", "mixed_mm16", "fp32")


def convert(traced, precision: str):
    import coremltools as ct

    if precision == "fp16":
        cp = ct.precision.FLOAT16
    elif precision == "fp32":
        cp = ct.precision.FLOAT32
    elif precision == "mixed_res":
        cp = ct.transform.FP16ComputePrecision(op_selector=lambda op: op.op_type not in FP32_OPS)
    elif precision == "mixed_mm16":
        cp = ct.transform.FP16ComputePrecision(op_selector=lambda op: op.op_type in FP16_MATMUL_OPS)
    else:
        raise ValueError(precision)
    t0 = time.time()
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.ImageType(name="image", shape=(1, 3, SIGLIP_SIZE, SIGLIP_SIZE),
                             color_layout=ct.colorlayout.RGB, scale=1 / 127.5, bias=[-1.0, -1.0, -1.0])],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=cp,
    )
    log(f"Conversion Core ML {precision} : {time.time() - t0:.0f} s")
    return mlmodel


# --------------------------------------------------------------------------------------------------
# Quantification 8 bits avec analyse de sensibilité (PyTorch, quantification simulée)
# --------------------------------------------------------------------------------------------------
QUANT_MIN_NUMEL = 2048          # même seuil que coremltools (weight_threshold) : les petits tenseurs restent float
PT_TARGET_COSINE = 0.995        # cible en simulation PyTorch (marge avant la vérification Core ML >= 0,99)
MAX_FLOAT_WEIGHTS = 40


def fake_quant(w):
    """Quantification linéaire symétrique int8 par canal de sortie (axe 0), comme linear_symmetric/per_channel."""
    import torch

    dims = tuple(range(1, w.dim()))
    s = w.abs().amax(dim=dims, keepdim=True).clamp_min(1e-12) / 127.0
    return torch.round(w / s).clamp(-127, 127) * s


def sensitivity(wrapper, batch, refs) -> dict:
    """Effet de la quantification int8 de chaque poids, puis choix glouton des poids à garder en float."""
    import torch

    params = [(n, p) for n, p in wrapper.named_parameters() if p.dim() >= 2 and p.numel() >= QUANT_MIN_NUMEL]
    orig = {n: p.detach().clone() for n, p in params}
    quant = {n: fake_quant(p.detach()) for n, p in params}

    def min_cos() -> float:
        with torch.no_grad():
            out = wrapper(batch).numpy()
        return min(cosine(a, b) for a, b in zip(out, refs))

    def set_all(float_names: set):
        with torch.no_grad():
            for n, p in params:
                p.copy_(orig[n] if n in float_names else quant[n])

    t0 = time.time()
    single = {}
    with torch.no_grad():
        for n, p in params:
            p.copy_(quant[n])
            single[n] = 1.0 - min_cos()
            p.copy_(orig[n])
    ranked = sorted(single, key=lambda n: -single[n])
    log(f"Sensibilité int8 ({len(params)} poids, {time.time() - t0:.0f} s) ; les plus sensibles :")
    for n in ranked[:12]:
        log(f"  {n:60s} perte de cosinus {single[n]:.5f}")
    keep: list[str] = []
    set_all(set())
    history = [(0, min_cos())]
    log(f"  tout en int8 (simulation PyTorch) : cos min {history[-1][1]:.5f}")
    while history[-1][1] < PT_TARGET_COSINE and len(keep) < MAX_FLOAT_WEIGHTS:
        keep.append(ranked[len(keep)])
        set_all(set(keep))
        history.append((len(keep), min_cos()))
        log(f"  + float {keep[-1]:58s} -> cos min {history[-1][1]:.5f}")
    set_all(set(params_name for params_name, _ in params))   # restaure tous les poids float
    n_float = sum(orig[n].numel() for n in keep)
    n_all = sum(orig[n].numel() for n, _ in params)
    return {"single_loss": single, "keep_float": keep, "history": history,
            "float_fraction": n_float / max(1, n_all), "n_weights": len(params)}


def coreml_weight_names(mlmodel, wrapper, torch_names: list[str]) -> list[str]:
    """Constantes Core ML correspondant à des paramètres PyTorch : par nom (« a.b.weight » -> « …a_b_weight… »),
    sinon par valeur (ex. la table de positions, repliée par la conversion en une constante anonyme « op_N »)."""
    import coremltools.optimize as cto

    meta = cto.coreml.get_weights_metadata(mlmodel, weight_threshold=QUANT_MIN_NUMEL)
    params = dict(wrapper.named_parameters())
    out = []
    for tn in torch_names:
        key = (tn[2:] if tn.startswith("m.") else tn).replace(".", "_")   # « m. » = module enveloppe
        hits = [n for n in meta if key in n]
        if not hits:
            ref = params[tn].detach().float().numpy()
            for n, m in meta.items():
                v = np.asarray(m.val, dtype=np.float32)
                if v.size == ref.size and np.allclose(v.reshape(ref.shape), ref, rtol=2e-3, atol=2e-3):
                    hits.append(n)
        if not hits:
            log("Constantes Core ML : " + ", ".join(list(meta)[:40]))
            fail(f"poids Core ML introuvable pour {tn}")
        log(f"  {tn} -> constantes Core ML {hits}")
        out += hits
    return out


def quantize_int8(mlmodel, skip: list[str]):
    import coremltools.optimize as cto

    op = cto.coreml.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", granularity="per_channel",
                                            weight_threshold=QUANT_MIN_NUMEL)
    cfg = cto.coreml.OptimizationConfig(global_config=op, op_name_configs={n: None for n in skip})
    return cto.coreml.linear_quantize_weights(mlmodel, config=cfg)


def describe(mlmodel, quant: str) -> None:
    mlmodel.author = "Google (SigLIP 2, Apache-2.0) — conversion Core ML : Nexus Vision"
    mlmodel.license = f"Apache-2.0 ({SIGLIP_ID}, https://huggingface.co/{SIGLIP_ID})"
    mlmodel.short_description = (
        "SigLIP 2 B/16-224, tour image. Entrée : image RGB 224x224 (recadrage carré de l'objet). "
        "Sortie : embedding Float32 [1,768] L2-normalisé, à comparer par produit scalaire aux vecteurs texte "
        "de Vocabulary/text_embeddings.f16."
    )
    mlmodel.version = f"siglip2-base-patch16-224@{SIGLIP_REVISION[:12]}-{quant}"
    meta = mlmodel.user_defined_metadata
    meta["hf_model"] = SIGLIP_ID
    meta["hf_revision"] = SIGLIP_REVISION
    meta["normalization"] = "x/127.5 - 1 (mean 0.5, std 0.5), RGB"
    meta["embedding"] = "get_image_features (MAP head), L2-normalized"
    meta["weights"] = quant
    mlmodel.input_description["image"] = "Image RGB 224x224 (pixels 0-255 ; normalisés x/127,5 - 1 dans le modèle)"
    mlmodel.output_description["embedding"] = "Float32 [1,768] L2-normalisé"


def coreml_embeddings(mlmodel, images) -> tuple[list[np.ndarray], list[float]]:
    outs, times = [], []
    for img in images:
        img224 = img.resize((SIGLIP_SIZE, SIGLIP_SIZE), resample=2)
        t0 = time.perf_counter()
        y = mlmodel.predict({"image": img224})["embedding"]
        times.append((time.perf_counter() - t0) * 1000)
        y = np.asarray(y, dtype=np.float32).reshape(-1)
        if y.shape != (SIGLIP_DIM,):
            fail(f"forme de sortie {y.shape}")
        outs.append(y)
    return outs, times


def save(mlmodel, path: Path) -> None:
    if path.exists():
        shutil.rmtree(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(path))


def dir_size(path: Path) -> int:
    return sum(f.stat().st_size for f in path.rglob("*") if f.is_file())


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--workdir", type=Path, default=root / "build" / "siglip2")
    ap.add_argument("--out", type=Path, default=root / "build" / "models-v2" / "SigLIP2Image.mlpackage")
    ap.add_argument("--report", type=Path, default=root / "build" / "models-v2" / "siglip2_conversion.json")
    ap.add_argument("--skip-coreml", action="store_true")
    args = ap.parse_args()

    import torch
    import transformers

    report: dict = {"model": SIGLIP_ID, "revision": SIGLIP_REVISION, "python": platform.python_version(),
                    "platform": platform.platform(), "torch": torch.__version__,
                    "transformers": transformers.__version__}
    try:
        import coremltools as ct
        report["coremltools"] = ct.__version__
    except ImportError:
        ct = None

    images = [load_rgb(p) for p in fetch_check_images(args.workdir / "images")]
    model, processor = load_siglip()
    report["preprocessing"] = check_preprocessing(model, processor)
    wrapper = make_embedder(model)
    refs, notes = pytorch_embeddings(model, processor, wrapper, images)
    report["pytorch"] = notes
    worst_pre = max(n["preproc_max_abs_diff"] for n in notes)
    worst_wrap = min(n["cos_wrapper_vs_processor"] for n in notes)
    log(f"Processeur HF vs x/127,5-1 : écart max {worst_pre:.2e} ; cos(enveloppe, référence) min {worst_wrap:.6f}")
    log(f"Norme brute des embeddings : {min(n['raw_norm'] for n in notes):.2f}…{max(n['raw_norm'] for n in notes):.2f}")
    if worst_pre > 0.02 or worst_wrap < 0.9999:
        fail("le prétraitement maison ne reproduit pas le processeur Hugging Face")

    if args.skip_coreml or ct is None:
        log("Partie Core ML ignorée.")
        return

    traced = trace(wrapper)
    names = [p.name for p in fetch_check_images(args.workdir / "images")]
    batch = torch.cat([torch.from_numpy(to_minus1_1(im.resize((SIGLIP_SIZE, SIGLIP_SIZE), resample=2)))
                       for im in images])
    sens = sensitivity(wrapper, batch, refs)
    report["int8_sensitivity"] = {k: v for k, v in sens.items() if k != "single_loss"}
    report["int8_sensitivity"]["top_single_loss"] = dict(sorted(sens["single_loss"].items(),
                                                                key=lambda kv: -kv[1])[:20])

    def evaluate(path: Path, units=("CPU_ONLY",)) -> dict:
        res = {}
        for u in units:
            m = ct.models.MLModel(str(path), compute_units=getattr(ct.ComputeUnit, u))
            outs, ts = coreml_embeddings(m, images)
            if not all(abs(np.linalg.norm(v) - 1) < 0.01 for v in outs):
                fail(f"{path.name} : sortie Core ML non normalisée")
            res[u] = {"cos": [cosine(a, b) for a, b in zip(refs, outs)], "ms": ts}
        res["min"] = min(min(r["cos"]) for k, r in res.items() if k in units)
        res["mean"] = float(np.mean([c for k, r in res.items() if k in units for c in r["cos"]]))
        res["size_bytes"] = dir_size(path)
        return res

    # Variantes : précision de calcul x poids (float, int8 complet, int8 sauf poids sensibles). On retient la
    # première de PREFERENCE dont le cosinus minimal (8 images, CPU_ONLY) atteint MIN_COSINE.
    variants: dict[str, dict] = {}
    paths: dict[str, Path] = {}
    skip_names = None
    for prec in PRECISIONS:
        base = convert(traced, prec)
        describe(base, f"{prec}-weights-float")
        paths[prec] = args.workdir / f"SigLIP2Image_{prec}.mlpackage"
        save(base, paths[prec])
        variants[prec] = evaluate(paths[prec])
        loaded = ct.models.MLModel(str(paths[prec]), skip_model_load=True)
        skip_names = coreml_weight_names(loaded, wrapper, sens["keep_float"])
        for tag, skip in (("int8all", []), ("int8", skip_names)):
            t0 = time.time()
            q = quantize_int8(ct.models.MLModel(str(paths[prec]), skip_model_load=True), skip)
            name = f"{prec}+{tag}"
            describe(q, f"{prec}-compute+int8-per-channel" + (f"-except-{len(skip)}-sensitive" if skip else ""))
            paths[name] = args.workdir / f"SigLIP2Image_{prec}_{tag}.mlpackage"
            save(q, paths[name])
            variants[name] = evaluate(paths[name])
            log(f"Quantification {name} ({len(skip)} poids gardés en float) : {time.time() - t0:.0f} s")
        log(f"{'variante':20s} {'Mo':>6s} " + " ".join(f"{n[-10:-4]:>8s}" for n in names) + "   min")
        for k in [k for k in variants if k.split("+")[0] == prec]:
            v = variants[k]
            log(f"{k:20s} {v['size_bytes'] / 1e6:6.1f} " + " ".join(f"{c:8.5f}" for c in v["CPU_ONLY"]["cos"])
                + f"  {v['min']:.5f}")

    PREFERENCE = ["fp16+int8all", "fp16+int8", "mixed_res+int8all", "mixed_res+int8", "mixed_mm16+int8all",
                  "mixed_mm16+int8", "fp32+int8all", "fp32+int8", "fp16", "mixed_res", "mixed_mm16", "fp32"]
    chosen = next((k for k in PREFERENCE if variants[k]["min"] >= MIN_COSINE), None)
    if chosen is None:
        fail("aucune variante n'atteint le cosinus minimal " + str(MIN_COSINE))
    variants[chosen].update(evaluate(paths[chosen], ("CPU_ONLY", "ALL")))
    float_name = chosen.split("+")[0]
    int8_name = chosen if "+" in chosen else f"{float_name}+int8"
    if args.out.exists():
        shutil.rmtree(args.out)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(paths[chosen], args.out)
    c16 = variants[float_name]["CPU_ONLY"]["cos"]
    c8 = variants[int8_name]["CPU_ONLY"]["cos"]
    c_fp16 = variants["fp16"]["CPU_ONLY"]["cos"]
    report.update({
        "variants": variants, "chosen": chosen, "chosen_compute_precision": float_name,
        "chosen_weights": "int8" if "+int8" in chosen else ("float32" if float_name == "fp32" else "float16"),
        "fp32_ops_in_mixed_res": sorted(FP32_OPS), "fp16_ops_in_mixed_mm16": sorted(FP16_MATMUL_OPS),
        "float_weights_kept_in_int8": skip_names if chosen.endswith("+int8") else [],
        "cosine_fp16": c_fp16, "cosine_fp16_min": min(c_fp16), "cosine_fp16_mean": float(np.mean(c_fp16)),
        "cosine_float": c16, "cosine_float_min": min(c16), "cosine_float_mean": float(np.mean(c16)),
        "cosine_int8": c8, "cosine_int8_min": min(c8), "cosine_int8_mean": float(np.mean(c8)),
        "float_variant": float_name, "int8_variant": int8_name,
        "size_bytes_fp16": variants["fp16"]["size_bytes"], "size_bytes_float": variants[float_name]["size_bytes"],
        "size_bytes_int8": variants[int8_name]["size_bytes"],
        "min_cosine_required": MIN_COSINE, "check_images": names,
    })
    log(f"Retenu : {chosen} -> {args.out} ({dir_size(args.out) / 1e6:.1f} Mo)")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
