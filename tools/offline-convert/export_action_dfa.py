#!/usr/bin/env python3
# Copyright (c) 2026 MakeDieOrz Contributors
# Licensed under the Apache License, Version 2.0.
"""Compile binary `action_dfa.bin` (MLDFA001) directly from HuggingFace `tokenizer.json`.

Produces output byte-for-byte compatible with Swift `CompiledActionDFA.serialize()`.
Uses only the Python standard library so it can cross-check tokenizer artifacts anywhere.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import struct
from typing import Dict, List, Set, Tuple

MAGIC = b"MLDFA001"
FORMAT_VERSION = 1

ACTION_START = "<|action_start|>"
ACTION_END = "<|action_end|>"
ACTION_SEP = "<|action_sep|>"
THOUGHT_START = "<|thought_start|>"
THOUGHT_END = "<|thought_end|>"
IM_END = "<|im_end|>"
MARKERS = (ACTION_START, ACTION_END, ACTION_SEP, THOUGHT_START, THOUGHT_END, IM_END)

ALLOWED_KEYS = (
    "LB", "RB", "MB",
    "Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine",
    "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
    "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
    "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
    "Caps", "Esc", "Alt", "Ctrl", "Shift", "RAlt", "RCtrl", "RShift",
    "Space", "Tab", "Backspace", "Enter",
    "PrintScreen", "Insert", "Delete",
    "Home", "End", "PageUp", "PageDown", "Left", "Up", "Right", "Down",
    ";", "=", ",", "-", ".", "/", "`", "[", "\\", "]", "'",
)


def bytelevel_decoder() -> Dict[str, int]:
    values = list(range(ord("!"), ord("~") + 1)) + list(range(161, 173)) + list(range(174, 256))
    characters = values.copy()
    extra = 0
    for b in range(256):
        if b not in values:
            values.append(b)
            characters.append(256 + extra)
            extra += 1
    return {chr(c): b for b, c in zip(values, characters)}


def load_tokenizer_token_bytes(tokenizer_json_path: Path, explicit_vocab_size: int | None = None):
    raw_bytes = tokenizer_json_path.read_bytes()
    digest_bytes = hashlib.sha256(raw_bytes).digest()
    root = json.loads(raw_bytes.decode("utf-8"))

    model = root.get("model", {})
    if model.get("type") != "BPE":
        raise ValueError("Only BPE tokenizer models are supported")
    decoder = root.get("decoder", {})
    if decoder and decoder.get("type") != "ByteLevel":
        raise ValueError(f"Only ByteLevel decoders are supported, got {decoder.get('type')!r}")

    rev = bytelevel_decoder()
    tokens: Dict[int, bytes] = {}
    max_id = -1
    for piece, tid in model["vocab"].items():
        tid_int = int(tid)
        max_id = max(max_id, tid_int)
        tokens[tid_int] = bytes(rev[ch] for ch in piece)

    reserved: Set[int] = set()
    special_map: Dict[str, int] = {}
    for entry in root.get("added_tokens", []):
        tid_int = int(entry["id"])
        content = entry["content"]
        max_id = max(max_id, tid_int)
        tokens[tid_int] = content.encode("utf-8")
        if entry.get("special", False):
            reserved.add(tid_int)
            special_map[content] = tid_int

    marker_ids: Dict[str, int] = {}
    for marker in MARKERS:
        if marker not in special_map:
            raise ValueError(f"Tokenizer is missing required special marker {marker!r}")
        marker_ids[marker] = special_map[marker]

    vocab_size = max(explicit_vocab_size or 0, max_id + 1)
    return tokens, reserved, marker_ids, vocab_size, digest_bytes


def compile_action_dfa_binary(
    tokenizer_json_path: Path,
    vocab_size: int | None = None,
) -> Tuple[bytes, dict]:
    tokens, reserved_ids, marker_ids, vocab_size, digest_bytes = load_tokenizer_token_bytes(
        tokenizer_json_path, explicit_vocab_size=vocab_size
    )

    sorted_keys = sorted(set(ALLOWED_KEYS))
    key_children: List[Dict[int, int]] = [{}]
    key_terminal: List[bool] = [False]
    alphabet: Set[int] = set(b"0123456789+- \r\n")
    for key in sorted_keys:
        node = 0
        for b in key.encode("ascii"):
            alphabet.add(b)
            if b not in key_children[node]:
                key_children[node][b] = len(key_children)
                key_children.append({})
                key_terminal.append(False)
            node = key_children[node][b]
        key_terminal[node] = True
    sorted_alphabet = sorted(alphabet)

    states: List[tuple] = []
    state_to_id: Dict[tuple, int] = {}

    def intern(st: tuple) -> int:
        if st not in state_to_id:
            state_to_id[st] = len(states)
            states.append(st)
        return state_to_id[st]

    def next_byte_state(st: tuple, b: int) -> tuple | None:
        kind = st[0]
        is_digit = 48 <= b <= 57
        if kind == "number_start":
            _, field, _ = st
            if is_digit:
                return ("number_digits", field, 0)
            if b in (43, 45):
                return ("number_sign", field)
            if b == 32:
                return ("number_start", field, 0)
        elif kind == "number_sign":
            if is_digit:
                return ("number_digits", st[1], 0)
        elif kind == "number_digits":
            _, field, _ = st
            if is_digit:
                return ("number_digits", field, 0)
            if b == 32:
                return ("number_start", field + 1, 0) if field < 2 else ("header_done", 0)
        elif kind == "header_done":
            if b == 32:
                return ("header_done", 0)
        elif kind == "slot":
            _, slot_idx, node, _ = st
            if b == 32 and (node == 0 or key_terminal[node]):
                return ("slot", slot_idx, 0, 0)
            child = key_children[node].get(b)
            if child is not None:
                return ("slot", slot_idx, child, 0)
        elif kind in ("done", "closed", "tail") and b in (10, 13):
            return ("tail", 0)
        return None

    def next_marker_states(st: tuple) -> Dict[int, tuple]:
        kind = st[0]
        as_id = marker_ids[ACTION_START]
        ae_id = marker_ids[ACTION_END]
        sep_id = marker_ids[ACTION_SEP]
        ts_id = marker_ids[THOUGHT_START]
        te_id = marker_ids[THOUGHT_END]
        im_end_id = marker_ids[IM_END]
        if kind == "initial":
            return {as_id: ("number_start", 0, 0), ts_id: ("thought",)}
        if kind == "thought":
            return {te_id: ("expect_action",)}
        if kind == "expect_action":
            return {as_id: ("number_start", 0, 0)}
        if kind == "header_done" or (kind == "number_digits" and st[1] == 2):
            return {sep_id: ("slot", 0, 0, 0)}
        if kind == "slot" and (st[2] == 0 or key_terminal[st[2]]):
            return {sep_id: ("slot", st[1] + 1, 0, 0)} if st[1] < 5 else {ae_id: ("done",)}
        if kind == "done":
            return {im_end_id: ("closed",)}
        return {}

    initial_idx = intern(("initial",))
    thought_idx = intern(("thought",))
    intern(("expect_action",))

    byte_edges: List[Dict[int, int]] = []
    marker_edges: List[Dict[int, int]] = []
    idx = 0
    while idx < len(states):
        st = states[idx]
        b_map = {}
        for b in sorted_alphabet:
            target = next_byte_state(st, b)
            if target is not None:
                b_map[b] = intern(target)
        m_map = {mid: intern(target) for mid, target in next_marker_states(st).items()}
        byte_edges.append(b_map)
        marker_edges.append(m_map)
        idx += 1

    state_count = len(states)
    reasoning_states = [st[0] == "thought" for st in states]
    action_states = [st[0] not in ("initial", "thought") for st in states]
    complete_states = [st[0] in ("done", "closed", "tail") for st in states]

    ordinary_mask = [False] * vocab_size
    trie_children: List[Dict[int, int]] = [{}]
    trie_leaves: List[List[int]] = [[]]

    for tid, piece in tokens.items():
        if not (0 <= tid < vocab_size) or tid in reserved_ids:
            continue
        ordinary_mask[tid] = True
        if not piece or any(b not in alphabet for b in piece):
            continue
        node = 0
        for b in piece:
            if b not in trie_children[node]:
                trie_children[node][b] = len(trie_children)
                trie_children.append({})
                trie_leaves.append([])
            node = trie_children[node][b]
        trie_leaves[node].append(tid)

    rows: List[Dict[int, int]] = []
    for origin in range(state_count):
        row = dict(marker_edges[origin])
        if origin != thought_idx:
            stack = [(0, origin)]
            while stack:
                node, st_id = stack.pop()
                for tid in trie_leaves[node]:
                    row[tid] = st_id
                for b, child in trie_children[node].items():
                    target = byte_edges[st_id].get(b)
                    if target is not None:
                        stack.append((child, target))
        rows.append(row)

    token_ids = sorted({tid for row in rows for tid in row})
    action_union_ids = sorted(
        {tid for s_idx, row in enumerate(rows) if action_states[s_idx] for tid in row}
    )
    column_count = len(token_ids)
    token_to_col = {tid: col for col, tid in enumerate(token_ids)}

    transitions = [-1] * (state_count * column_count)
    for s_idx, row in enumerate(rows):
        base = s_idx * column_count
        for tid, target in row.items():
            transitions[base + token_to_col[tid]] = target

    # Serialize MLDFA001 binary format matching CompiledActionDFA.serialize()
    out = bytearray()
    out.extend(MAGIC)
    out.extend(
        struct.pack(
            "<IIIIiiI",
            FORMAT_VERSION,
            state_count,
            column_count,
            vocab_size,
            initial_idx,
            thought_idx,
            len(action_union_ids),
        )
    )
    out.extend(digest_bytes)
    for m in MARKERS:
        out.extend(struct.pack("<i", marker_ids[m]))
    for tid in token_ids:
        out.extend(struct.pack("<i", tid))
    for tid in action_union_ids:
        out.extend(struct.pack("<i", tid))

    bitset = bytearray((vocab_size + 7) // 8)
    for i, is_ord in enumerate(ordinary_mask):
        if is_ord:
            bitset[i >> 3] |= 1 << (i & 7)
    out.extend(bitset)

    for s in range(state_count):
        flags = 0
        if reasoning_states[s]:
            flags |= 1 << 0
        if action_states[s]:
            flags |= 1 << 1
        if complete_states[s]:
            flags |= 1 << 2
        out.append(flags)

    out.extend(struct.pack(f"<{len(transitions)}h", *transitions))

    summary = {
        "format": "MLDFA001",
        "state_count": state_count,
        "column_count": column_count,
        "action_union_count": len(action_union_ids),
        "vocab_size": vocab_size,
        "bytes": len(out),
        "sha256": hashlib.sha256(out).hexdigest(),
    }
    return bytes(out), summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tokenizer", type=Path, required=True, help="Path to tokenizer.json or model dir")
    parser.add_argument("--output", type=Path, required=True, help="Output action_dfa.bin path")
    parser.add_argument("--vocab-size", type=int, default=None, help="Optional explicit vocab size override")
    args = parser.parse_args()

    tok_path = args.tokenizer / "tokenizer.json" if args.tokenizer.is_dir() else args.tokenizer
    payload, summary = compile_action_dfa_binary(tok_path, vocab_size=args.vocab_size)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
