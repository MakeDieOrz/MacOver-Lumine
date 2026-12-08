#!/usr/bin/env python3
# Copyright (c) 2026 MakeDieOrz Contributors
# Licensed under the Apache License, Version 2.0.
"""Offline AWQ mixed_4_6 weight converter for cloud / >=36 GB Mac use (ML-ADR-0005 / ML-ADR-0006).

Keeps `vision_tower` in BF16, quantizes `lm_head` and GDN key projections (`in_proj_qkv`,
`in_proj_z`, `out_proj`) at 6-bit (group_size=64), and remaining linear layers at 4-bit AWQ
(with optional activation-aware saliency scales collected from real game frames).
Produces canonical layout: `<output-root>/<modelSlug>-<shortRevision8>-mixed_4_6/`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
from typing import Dict, List

import torch
from safetensors.torch import load_file, save_file

from export_action_dfa import compile_action_dfa_binary

HIGH_PRECISION_SUFFIXES = (
    "lm_head",
    "linear_attn.in_proj_qkv",
    "linear_attn.in_proj_z",
    "linear_attn.out_proj",
)
NORM_SUFFIXES = (
    ".input_layernorm.weight",
    ".post_attention_layernorm.weight",
    "model.norm.weight",
    ".q_norm.weight",
    ".k_norm.weight",
)


def affine_quantize_groupwise(
    weight: torch.Tensor,
    bits: int,
    group_size: int = 64,
    salience_scales: torch.Tensor | None = None,
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor]:
    """Group-wise asymmetric affine quantization compatible with MLX `QuantizedLinear` packing."""
    out_features, in_features = weight.shape
    assert in_features % group_size == 0
    w = weight.to(torch.float32)
    if salience_scales is not None:
        w = w * salience_scales.to(torch.float32).unsqueeze(0)

    grouped = w.view(out_features, in_features // group_size, group_size)
    w_min = grouped.amin(dim=-1, keepdim=True)
    w_max = grouped.amax(dim=-1, keepdim=True)

    n_levels = float((1 << bits) - 1)
    scale = (w_max - w_min).clamp(min=1e-8) / n_levels
    zero_point = (-w_min / scale).round().clamp(0, n_levels)
    q_int = ((grouped / scale) + zero_point).round().clamp(0, n_levels).to(torch.int32)
    biases = -zero_point * scale

    # Pack groups into uint32 words matching MLX packed layout (8x 4-bit or 16x 2-bit; 6-bit via bits=6).
    vals_per_u32 = 32 // bits if (32 % bits == 0) else 0
    if vals_per_u32 > 0:
        flat_q = q_int.view(out_features, in_features)
        packed = torch.zeros((out_features, in_features // vals_per_u32), dtype=torch.int32)
        for k in range(vals_per_u32):
            packed |= flat_q[:, k::vals_per_u32] << (k * bits)
    else:
        # 6-bit packing: pack across bits cleanly at bit offsets
        flat_bits = q_int.view(out_features, in_features).to(torch.uint8)
        total_words = (in_features * bits + 31) // 32
        packed = torch.zeros((out_features, total_words), dtype=torch.int32)
        bit_pos = 0
        for col in range(in_features):
            word_idx = bit_pos >> 5
            bit_off = bit_pos & 31
            val = flat_bits[:, col].to(torch.int32)
            packed[:, word_idx] |= val << bit_off
            if bit_off + bits > 32:
                packed[:, word_idx + 1] |= val >> (32 - bit_off)
            bit_pos += bits

    return (
        packed.view(torch.uint32),
        scale.squeeze(-1).to(torch.bfloat16),
        biases.squeeze(-1).to(torch.bfloat16),
    )


def remap_key(raw_key: str, tied_embeddings: bool) -> str | None:
    if raw_key.startswith(("mtp.", "language_model.mtp.")) or "position_ids" in raw_key:
        return None
    if raw_key.startswith("model.visual."):
        k = "vision_tower." + raw_key[len("model.visual."):]
    elif raw_key.startswith("visual."):
        k = "vision_tower." + raw_key[len("visual."):]
    elif raw_key.startswith("model.language_model."):
        k = "language_model.model." + raw_key[len("model.language_model."):]
    elif raw_key.startswith("model."):
        k = "language_model." + raw_key
    elif raw_key.startswith("lm_head."):
        if tied_embeddings:
            return None
        k = "language_model." + raw_key
    else:
        k = raw_key
    return k


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--src", type=Path, required=True, help="Local HF snapshot directory")
    parser.add_argument("--output-root", type=Path, required=True, help="Parent ModelRoot directory")
    parser.add_argument("--model-id", default="LumineResearch/Lumine2")
    parser.add_argument("--revision", required=True, help="Full 40-char HF commit SHA")
    parser.add_argument("--group-size", type=int, default=64)
    parser.add_argument("--calibration-scales", type=Path, default=None, help="Optional AWQ activation saliency safetensors")
    args = parser.parse_args()

    slug = args.model_id.split("/")[-1]
    dir_name = f"{slug}-{args.revision[:8]}-mixed_4_6"
    dst = args.output_root / dir_name
    dst.mkdir(parents=True, exist_ok=True)

    cfg = json.loads((args.src / "config.json").read_text(encoding="utf-8"))
    tied = bool(cfg.get("tie_word_embeddings") or cfg.get("text_config", {}).get("tie_word_embeddings", False))
    vis_channels = int(cfg.get("vision_config", {}).get("in_channels", 3))
    awq_scales = load_file(str(args.calibration_scales)) if args.calibration_scales else {}

    shards = sorted(args.src.glob("*.safetensors"))
    if not shards:
        raise FileNotFoundError(f"No .safetensors found in {args.src}")

    has_unsanitized_conv1d = any(
        k.endswith("conv1d.weight") and t.shape[-1] != 1
        for s in shards
        for k, t in load_file(str(s)).items()
    )

    quant_overrides: Dict[str, object] = {"group_size": args.group_size, "bits": 4}
    weight_map: Dict[str, str] = {}
    shard_entries: List[dict] = []

    for shard_path in shards:
        raw = load_file(str(shard_path))
        converted: Dict[str, torch.Tensor] = {}
        for rk, tensor in raw.items():
            mk = remap_key(rk, tied)
            if mk is None:
                continue
            if has_unsanitized_conv1d:
                if "conv1d.weight" in mk and tensor.ndim == 3 and tensor.shape[-1] != 1:
                    tensor = tensor.movedim(2, 1).contiguous()
                if any(mk.endswith(s) for s in NORM_SUFFIXES) and tensor.ndim == 1:
                    tensor = tensor + 1
                if "patch_embed.proj.weight" in mk and tensor.ndim == 5 and tensor.shape[-1] != vis_channels:
                    tensor = tensor.permute(0, 2, 3, 4, 1).contiguous()

            if mk.startswith("vision_tower."):
                if tensor.ndim == 2 and mk.endswith(".weight"):
                    quant_overrides[mk[:-len(".weight")]] = False
                converted[mk] = tensor.to(torch.bfloat16) if tensor.is_floating_point() else tensor
                weight_map[mk] = shard_path.name
                continue

            if mk.endswith(".weight") and tensor.ndim == 2 and not any(mk.endswith(s) for s in NORM_SUFFIXES):
                mod_path = mk[:-len(".weight")]
                if tensor.shape[-1] >= args.group_size and tensor.shape[-1] % args.group_size == 0:
                    bits = 6 if any(mod_path.endswith(s) for s in HIGH_PRECISION_SUFFIXES) else 4
                    q_w, scales, biases = affine_quantize_groupwise(
                        tensor,
                        bits=bits,
                        group_size=args.group_size,
                        salience_scales=awq_scales.get(mod_path),
                    )
                    converted[f"{mod_path}.weight"] = q_w
                    converted[f"{mod_path}.scales"] = scales
                    converted[f"{mod_path}.biases"] = biases
                    for suffix in ("weight", "scales", "biases"):
                        weight_map[f"{mod_path}.{suffix}"] = shard_path.name
                    if bits != 4:
                        quant_overrides[mod_path] = {"group_size": args.group_size, "bits": bits}
                    continue
                quant_overrides[mod_path] = False

            converted[mk] = tensor.to(torch.bfloat16) if tensor.dtype == torch.float32 else tensor
            weight_map[mk] = shard_path.name

        out_shard = dst / shard_path.name
        save_file(converted, str(out_shard), metadata={"format": "mlx"})
        shard_entries.append({
            "path": shard_path.name,
            "sha256": sha256_file(out_shard),
            "size": out_shard.stat().st_size,
        })

    for sidecar in ("tokenizer.json", "tokenizer_config.json", "preprocessor_config.json", "generation_config.json"):
        src_file = args.src / sidecar
        if src_file.exists():
            shutil.copy2(src_file, dst / sidecar)

    cfg["quantization"] = quant_overrides
    cfg["lumine_quant_profile"] = "mixed_4_6"
    (dst / "config.json").write_text(json.dumps(cfg, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    if len(shards) > 1:
        (dst / "model.safetensors.index.json").write_text(
            json.dumps({"weight_map": weight_map}, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )

    vocab_size = int(cfg.get("text_config", {}).get("vocab_size") or cfg.get("vocab_size"))
    dfa_bytes, dfa_meta = compile_action_dfa_binary(dst / "tokenizer.json", vocab_size=vocab_size)
    (dst / "action_dfa.bin").write_bytes(dfa_bytes)

    files_for_manifest = sorted(
        p for p in dst.iterdir() if p.is_file() and p.name != "weights.sha256"
    )
    sha_lines = [f"{sha256_file(p)}  {p.name}" for p in files_for_manifest]
    weights_sha_path = dst / "weights.sha256"
    weights_sha_path.write_text("\n".join(sha_lines) + "\n", encoding="utf-8")

    all_shards = [
        {"path": p.name, "sha256": sha256_file(p), "size": p.stat().st_size}
        for p in files_for_manifest
    ]
    index_entry = {
        "modelId": args.model_id,
        "revision": args.revision,
        "quant": "mixed_4_6",
        "dirName": dir_name,
        "minMemoryGB": 24,
        "actionDfaSha256": dfa_meta["sha256"],
        "weightsSha256": sha256_file(weights_sha_path),
        "shards": all_shards,
    }
    (dst / "index-weights-entry.json").write_text(
        json.dumps(index_entry, indent=2) + "\n",
        encoding="utf-8",
    )
    print(json.dumps({"dirName": dir_name, "actionDfaSha256": dfa_meta["sha256"], "shards": len(all_shards)}, indent=2))


if __name__ == "__main__":
    main()
