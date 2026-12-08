# Offline Weight Conversion, ActionDFA Export & Golden Reference Tools

> [!IMPORTANT]
> Per **ML-ADR-0008 (Swift-First Mainline)**, Python is strictly confined to this directory
> (`tools/offline-convert/`) for cloud/≥36 GB Mac offline use only. Never invoke these scripts
> inside GitHub Actions CI, `scripts/`, or the 8 GB daily development loop, and never commit
> weight outputs (`*.safetensors`, `*.npz`, `models/`) to Git or GitHub Releases.

## Scripts

1. **`export_action_dfa.py`** *(stdlib-only)*
   Compiles `action_dfa.bin` (`MLDFA001` binary format) directly from `tokenizer.json`,
   producing byte-for-byte identical output to Swift `CompiledActionDFA.serialize()`.

2. **`convert_awq_mixed_4_6.py`** *(cloud / ≥36 GB Mac)*
   Converts upstream `LumineResearch/Lumine2` (`64536d01`) or `LumineResearch/Lumine2-EN`
   (`6bad6ea5`) into `<modelSlug>-<shortRevision8>-mixed_4_6/`, keeping `vision_tower` in BF16,
   preserving 6-bit precision for `lm_head` and GDN key projections (`in_proj_qkv`, `in_proj_z`,
   `out_proj`), quantizing remaining language linear projections to 4-bit (with optional AWQ
   calibration scales from gameplay frames), emitting `action_dfa.bin`, `weights.sha256`, and a
   ready-to-merge `index-weights-entry.json` snippet for `index.json.weights[]`.

   *For users converting raw HF weights directly on a 24 GB Mac without Python/cloud GPU,
   `macover-lumine-server --convert-weights --src <hf-dir> --dst <out-dir> --quant mixed_4_6`
   provides pure-Swift shard-by-shard RTN streaming conversion.*

3. **`generate_golden_refs.py`** *(cloud / ≥36 GB Mac, one-time)*
   Generates PyTorch/HuggingFace `AutoProcessor` + BF16 reference outputs (`uint8` resized
   frame bytes, normalized patch tensors, first-token probabilities/logits, multi-step spinBack
   reference logits) for offline consumption by the pure-Swift `eval/` parity suite.
