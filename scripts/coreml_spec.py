"""Description textuelle exacte d'un modèle Core ML (entrées, sorties, types, formes, prétraitement MIL).

Utilisé par probe_sam2.py pour écrire docs/models/sam2_spec.txt et docs/models/siglip2_spec.txt.
"""
from __future__ import annotations

from pathlib import Path

import numpy as np


def _enum_name(enum, value) -> str:
    try:
        return enum.Name(value)
    except Exception:
        return str(value)


def feature_lines(f) -> list[str]:
    from coremltools.proto import FeatureTypes_pb2 as ft

    kind = f.type.WhichOneof("Type")
    opt = " (optionnelle)" if f.type.isOptional else ""
    lines = []
    if kind == "imageType":
        t = f.type.imageType
        lines.append(f"  {f.name}: Image {t.width}x{t.height} {_enum_name(ft.ImageFeatureType.ColorSpace, t.colorSpace)}{opt}")
        flex = t.WhichOneof("SizeFlexibility")
        if flex == "imageSizeRange":
            r = t.imageSizeRange
            lines.append(f"      tailles : largeur {r.widthRange.lowerBound}..{r.widthRange.upperBound}, "
                         f"hauteur {r.heightRange.lowerBound}..{r.heightRange.upperBound}")
        elif flex == "enumeratedSizes":
            lines.append("      tailles : " + ", ".join(f"{s.width}x{s.height}" for s in t.enumeratedSizes.sizes))
    elif kind == "multiArrayType":
        t = f.type.multiArrayType
        dt = _enum_name(ft.ArrayFeatureType.ArrayDataType, t.dataType)
        lines.append(f"  {f.name}: MultiArray {dt} forme {list(t.shape)}{opt}")
        flex = t.WhichOneof("ShapeFlexibility")
        if flex == "shapeRange":
            rng = [f"{r.lowerBound}..{'∞' if r.upperBound < 0 else r.upperBound}" for r in t.shapeRange.sizeRanges]
            lines.append(f"      formes admises : [{', '.join(rng)}]")
        elif flex == "enumeratedShapes":
            lines.append("      formes admises : " + ", ".join(str(list(s.shape)) for s in t.enumeratedShapes.shapes))
        dv = t.WhichOneof("defaultOptionalValue")
        if dv:
            lines.append(f"      valeur par défaut : {getattr(t, dv)}")
    else:
        lines.append(f"  {f.name}: {kind}{opt}")
    if f.shortDescription:
        lines.append(f"      description : {f.shortDescription}")
    return lines


def _tensor_values(val) -> np.ndarray | None:
    """Valeur d'une constante MIL (Value proto) si elle est petite, sinon None."""
    try:
        if val.WhichOneof("value") != "immediateValue":
            return None
        t = val.immediateValue.tensor
        for field in ("floats", "ints", "doubles", "longInts", "bools"):
            vs = getattr(t, field).values
            if len(vs):
                return np.asarray(list(vs))
        b = t.bytes.values
        if b:
            dt = val.type.tensorType.dataType
            from coremltools.proto import MIL_pb2
            if dt == MIL_pb2.FLOAT16:
                return np.frombuffer(b, dtype=np.float16).astype(np.float32)
            if dt == MIL_pb2.INT8:
                return np.frombuffer(b, dtype=np.int8)
            if dt == MIL_pb2.UINT8:
                return np.frombuffer(b, dtype=np.uint8)
    except Exception:
        return None
    return None


def preprocessing_lines(spec, input_name: str, depth: int = 3) -> list[str]:
    """Premières opérations MIL appliquées à une entrée (révèle la normalisation insérée par ImageType)."""
    if spec.WhichOneof("Type") != "mlProgram":
        return []
    fn = spec.mlProgram.functions["main"]
    block = fn.block_specializations[fn.opset]
    consts = {}
    for op in block.operations:
        if op.type == "const" and "val" in op.attributes:
            consts[op.outputs[0].name] = op.attributes["val"]

    def arg_text(arg) -> str:
        parts = []
        for b in arg.arguments:
            if b.WhichOneof("binding") == "name":
                v = consts.get(b.name)
                arr = _tensor_values(v) if v is not None else None
                if arr is not None and arr.size <= 8:
                    parts.append(np.array2string(arr.reshape(-1), precision=6, separator=","))
                else:
                    parts.append(b.name)
            else:
                arr = _tensor_values(b.value)
                parts.append(np.array2string(arr.reshape(-1), precision=6) if arr is not None and arr.size <= 8 else "<val>")
        return " ".join(parts)

    lines = [f"  opérations appliquées à `{input_name}` (opset {fn.opset}) :"]
    frontier = {input_name}
    seen = set()
    for level in range(depth):
        nxt = set()
        for op in block.operations:
            if op.type == "const" or id(op) in seen:
                continue
            names = {b.name for a in op.inputs.values() for b in a.arguments if b.WhichOneof("binding") == "name"}
            if names & frontier:
                seen.add(id(op))
                args = ", ".join(f"{k}={arg_text(v)}" for k, v in op.inputs.items())
                outs = ", ".join(o.name for o in op.outputs)
                lines.append(f"    [{level}] {op.type}({args}) -> {outs}")
                nxt.update(o.name for o in op.outputs)
        frontier = nxt
        if not frontier:
            break
    return lines


def describe(path: Path, title: str | None = None) -> str:
    import coremltools as ct

    spec = ct.utils.load_spec(str(path))
    d = spec.description
    lines = [f"== {title or path.name}"]
    lines.append(f"  type : {spec.WhichOneof('Type')} ; specificationVersion {spec.specificationVersion}")
    md = d.metadata
    if md.shortDescription:
        lines.append(f"  description : {md.shortDescription}")
    if md.author:
        lines.append(f"  auteur : {md.author}")
    if md.license:
        lines.append(f"  licence (métadonnée) : {md.license}")
    if md.versionString:
        lines.append(f"  version : {md.versionString}")
    for k in sorted(md.userDefined):
        v = md.userDefined[k]
        lines.append(f"  meta[{k}] = {v if len(v) < 200 else v[:200] + '…'}")
    lines.append("ENTRÉES")
    for f in d.input:
        lines += feature_lines(f)
    lines.append("SORTIES")
    for f in d.output:
        lines += feature_lines(f)
    for f in d.input:
        if f.type.WhichOneof("Type") == "imageType":
            lines += preprocessing_lines(spec, f.name)
    size = sum(p.stat().st_size for p in path.rglob("*") if p.is_file())
    lines.append(f"  taille du paquet : {size} octets ({size / 1e6:.1f} Mo)")
    return "\n".join(lines) + "\n"
