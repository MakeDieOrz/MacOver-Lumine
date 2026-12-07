# Lumine 2 Game-Semantic Prompt Catalog (`prompts/`)

Clean-room, Apache-2.0-licensed system prompt schema and canonical templates for
[MakeDieOrz/MacOver-Lumine](../README.md), governed by **ML-ADR-0001** (clean-room & license
compliance) and **ML-ADR-0002** (Wire v1 & SASH invariants).

> [!NOTE]
> Host-side prompt management UI and runtime selection policy live in `MakeDieOrz/MacOver`
> (**MO-ADR-0006**). This directory defines only the portable schema and clean-room game-semantic
> prompt templates consumed via the out-of-process wire contract.

## Directory Layout

```text
prompts/
├── README.md                          # This guide and SASH prompt engineering rules
├── schema/
│   └── game-prompt.schema.json        # JSON Schema (Draft 2020-12) for prompt templates
└── templates/
    └── generic-action-rpg.json        # Clean-room reference template for 3D Action-RPG titles
```

## Non-Negotiable SASH Prompt Invariants (ML-ADR-0002)

Violating any rule below triggers `system_prompt_changed` (wiping the server's KV/GDN caches) or
causes catastrophic action-token probability collapse:

1. **Byte-level immutability per session:** Render keymap slot placeholders (`{{KEY_*}}`) and the
   `<instruction>...</instruction>` footer **once** when initializing a session, compute the exact
   UTF-8 SHA-256 digest of the rendered string, and send those exact bytes on every turn until an
   explicit `POST /reset`. Even a single trailing whitespace byte change triggers a full KV/GDN
   cache wipe.
2. **Exact two-message envelope (`[system, user]`):** Every `POST /v1/chat/completions` request
   contains `[system, user_image_only]`. The `user` message carries **one frame image and zero
   non-empty text**.
3. **Task `<instruction>` footer only:** Task objectives live exclusively inside the trailing
   `<instruction>...</instruction>` tag at the end of the `system` message — never in `user`
   content. Changing the `<instruction>` mid-run requires an intentional session reset.
4. **NEVER inject dynamic control state or OCR text:** Do **not** append camera-lock state,
   cursor-capture mode, HUD telemetry, or OCR transcripts into the `system` or `user` message.
   Control state reaches the model strictly through visual pixels (e.g. host-side virtual cursor
   compositing).
5. **Generation prompt & stop IDs:** Inference servers must apply `add_generation_prompt=False`
   and manually append `"<|im_start|>assistant\n"` (never Qwen3.5's native `"<think>\n"`), using
   `STOP_IDS = [248078, 248046]` (`<|action_end|>`, `<|im_end|>`).
6. **Timing contract:** `OBS_FPS = 5` (200 ms observation cadence), `ACTION_FPS = 30` (6 key
   slices of 33.333 ms per turn). Never instruct the model to stretch slice durations when local
   inference runs below 5 Hz.

## Rendering Workflow for Hosts

1. Load a template JSON file and validate it against
   [game-prompt.schema.json](schema/game-prompt.schema.json).
2. Verify `immutability.canonicalSystemPromptSha256` matches the lowercase hex SHA-256 of the
   exact UTF-8 bytes of `canonicalSystemPrompt`.
3. Substitute every `keymapSlots[*].placeholder` once using the active game profile's key
   bindings (or `defaultKey`), then append the session task via `instructionFooter.format`
   (e.g. `\n<instruction>{{TASK_INSTRUCTION}}</instruction>`).
4. Freeze the resulting UTF-8 byte sequence for the entire episode; only recompute it after
   calling `POST /reset`.

## Clean-Room & Licensing Policy (ML-ADR-0001)

- All templates in `prompts/templates/` are authored clean-room under **Apache-2.0**.
- Do not copy GPL/AGPL files from `MakeDieOrz/MacOver` or `PlayTools`.
- Before importing or adapting any upstream `LumineResearch/Lumine2` `client/prompts/games/`
  template, verify upstream audit clearance in `docs/compliance/` and update `NOTICE`.
