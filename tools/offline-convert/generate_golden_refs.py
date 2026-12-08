#!/usr/bin/env python3
# Copyright (c) 2026 MakeDieOrz Contributors
# Licensed under the Apache License, Version 2.0.
"""One-time PyTorch AutoProcessor + BF16 golden reference exporter for eval/ (ML-ADR-0007 / 0011).

Run on a >=36 GB cloud machine holding private 200-frame evaluation captures; produces numeric
reference artifacts (no screenshots are committed to Git).
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
from typing import List

from PIL import Image
import numpy as np


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True, help="Upstream HF BF16 model directory")
    parser.add_argument("--frames-dir", type=Path, required=True, help="External private PNG frames directory")
    parser.add_argument("--out-dir", type=Path, required=True, help="Output golden-reference directory")
    parser.add_argument("--limit", type=int, default=200)
    args = parser.parse_args()

    from transformers import AutoProcessor, Qwen3_5ForConditionalGeneration
    import torch

    processor = AutoProcessor.from_pretrained(args.model, local_files_only=True)
    frame_paths = sorted(args.frames_dir.glob("*.png"))[: args.limit]
    if not frame_paths:
        raise FileNotFoundError(f"No PNG files found in {args.frames_dir}")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    index_records: List[dict] = []

    model = None
    if torch.cuda.is_available() or torch.backends.mps.is_available():
        device = "cuda" if torch.cuda.is_available() else "mps"
        model = Qwen3_5ForConditionalGeneration.from_pretrained(
            args.model, torch_dtype=torch.bfloat16, local_files_only=True
        ).to(device)
        model.eval()

    for idx, frame_path in enumerate(frame_paths):
        img = Image.open(frame_path).convert("RGB")
        # Canonical HF Qwen2VLImageProcessorFast uint8 anti-aliased Catmull-Rom resize.
        proc = processor.image_processor
        inputs = proc(images=img, return_tensors="pt")
        pixel_values = inputs["pixel_values"].cpu().numpy()
        grid_thw = inputs["image_grid_thw"].cpu().tolist()

        out_npz = args.out_dir / f"frame_{idx:04d}.npz"
        payload = {"pixel_values": pixel_values, "grid_thw": np.array(grid_thw, dtype=np.int32)}

        if model is not None:
            messages = [
                {"role": "system", "content": "Evaluate next frame.<instruction>Proceed</instruction>"},
                {"role": "user", "content": [{"type": "image", "image": img}]},
            ]
            text = processor.apply_chat_template(messages, tokenize=False, add_generation_prompt=False)
            text += "<|im_start|>assistant\n"
            model_inputs = processor(text=[text], images=[img], return_tensors="pt").to(model.device)
            with torch.no_grad():
                logits = model(**model_inputs).logits[0, -1, :].float().cpu()
                top_vals, top_ids = torch.topk(logits, k=256)
                payload["top256_ids"] = top_ids.numpy().astype(np.int32)
                payload["top256_logits"] = top_vals.numpy().astype(np.float32)

        np.savez_compressed(out_npz, **payload)
        index_records.append({
            "frame": frame_path.name,
            "frame_sha256": hashlib.sha256(frame_path.read_bytes()).hexdigest(),
            "grid_thw": grid_thw,
            "npz": out_npz.name,
        })

    (args.out_dir / "golden_index.json").write_text(json.dumps(index_records, indent=2) + "\n", encoding="utf-8")
    print(f"Exported {len(index_records)} golden references to {args.out_dir}")


if __name__ == "__main__":
    main()
