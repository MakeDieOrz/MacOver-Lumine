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

2. **`convert_awq_mixed_4_6.py`** *(optional research / parity only)*
   Optional PyTorch experimental script for evaluating AWQ activation-calibrated `mixed_4_6` vs
   RTN quantization. **Not required for production distribution:** `MacOver-Lumine` does not
   host or redistribute derivative quantized weights; signed manifests only pin official upstream
   HF repositories (`packaging/upstream-weights.json`) and end-user machines convert locally via
   `macover-lumine-server --convert-weights --quant auto` (selecting `q8` on 48GB+, `q6` on
   30GB+, and `mixed_4_6` on 24GB Macs with zero Python).

3. **`generate_golden_refs.py`** *(cloud / ≥36 GB Mac, one-time)*
   Generates PyTorch/HuggingFace `AutoProcessor` + BF16 reference outputs (`uint8` resized
   frame bytes, normalized patch tensors, first-token probabilities/logits, multi-step spinBack
   reference logits) for offline consumption by the pure-Swift `eval/` parity suite.
