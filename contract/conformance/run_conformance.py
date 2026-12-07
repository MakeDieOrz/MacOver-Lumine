#!/usr/bin/env python3
"""MacOver-Lumine Wire Contract v1 & IPC Conformance Suite (Python 3.9 stdlib only).

Governing ADRs: ML-ADR-0001, ML-ADR-0002, ML-ADR-0003, ML-ADR-0004, ML-ADR-0006.

Modes:
  1. --validate-schemas-only
       Offline validation of OpenAPI 3.1 spec, JSON Schemas, exit-codes.json,
       CC0 fixtures integrity (SHA-256 manifest), positive/negative schema tests,
       and action grammar checks.
  2. --server-bin <path> [--fixtures-dir <path>]
       Full subprocess IPC + HTTP Wire v1 conformance:
       - Unknown flag -> exit code 2
       - TCP 127.0.0.1:0 (Instant mode): stdin Bearer token, single-line stdout
         handshake JSON, 401 auth rejection, /health, /reset, 2-message image-only
         turns, action_only, invalid SASH 400 rejections, system_prompt_changed
         reset, stdin EOF -> exit code 0, stderr JSONL + zero token leakage.
       - Unix Domain Socket (Reasoning mode, short /tmp/ml-sock-*/s.sock path):
         handshake JSON, 401 auth, /health reasoning fields, reasoning_context.history
         with image_ref placeholders, system_prompt_changed history wipe,
         action_only after /reset, concurrent 409 Conflict slot lock, stdin EOF ->
         exit code 0, stderr JSONL + zero token leakage.
  3. --base-url <url> [--token <bearer>] [--fixtures-dir <path>]
       HTTP Wire v1 conformance against an already-running local or remote server.
"""

import argparse
import hashlib
import http.client
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlparse


STOP_IDS = (248078, 248046)
FORBIDDEN_NATIVE_THINK = ("<think>", "</think>")
ACTION_START = "<|action_start|>"
ACTION_END = "<|action_end|>"
ACTION_SEP = "<|action_sep|>"
THOUGHT_START = "<|thought_start|>"
THOUGHT_END = "<|thought_end|>"
MAX_MOUSE_DELTA = 10000
MAX_WHEEL_DELTA = 120

VALID_KEYS = frozenset({
    "lb", "rb", "mb", "lmb", "rmb", "mmb",
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
    "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
    "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    "caps", "capslock", "esc", "escape",
    "alt", "ctrl", "shift", "lalt", "lctrl", "lshift",
    "ralt", "rctrl", "rshift", "altright", "ctrlright", "shiftright",
    "space", "tab", "backspace", "enter", "printscreen", "insert", "delete",
    "pageup", "pagedown", "end", "home", "left", "up", "right", "down",
    ";", "=", ",", "-", ".", "/", "`", "[", "\\", "]", "'",
})

INTEGER_RE = re.compile(r"^[+-]?[0-9]+$")


# ── Minimal Draft 2020-12 JSON Schema Validator (pure stdlib) ──────────────────


def _is_type(value: Any, expected: str) -> bool:
    if expected == "null":
        return value is None
    if expected == "boolean":
        return type(value) is bool
    if expected == "integer":
        return type(value) is int
    if expected == "number":
        return type(value) in (int, float)
    if expected == "string":
        return isinstance(value, str)
    if expected == "array":
        return isinstance(value, list)
    if expected == "object":
        return isinstance(value, dict)
    return False


def _resolve_ref(ref: str, root_schema: Dict[str, Any]) -> Dict[str, Any]:
    if not ref.startswith("#/"):
        raise ValueError("Unsupported external $ref: %s" % ref)
    node: Any = root_schema
    for part in ref[2:].split("/"):
        part = part.replace("~1", "/").replace("~0", "~")
        node = node[part]
    if not isinstance(node, dict):
        raise ValueError("Resolved $ref is not a schema object: %s" % ref)
    return node


def validate_schema(
    instance: Any,
    schema: Dict[str, Any],
    root_schema: Optional[Dict[str, Any]] = None,
    path: str = "$",
) -> List[str]:
    """Validate `instance` against Draft 2020-12 `schema`. Returns list of errors."""
    if root_schema is None:
        root_schema = schema
    errors: List[str] = []

    if "$ref" in schema:
        target = _resolve_ref(schema["$ref"], root_schema)
        errors.extend(validate_schema(instance, target, root_schema, path))
        return errors

    if "type" in schema:
        expected_types = schema["type"]
        if isinstance(expected_types, str):
            expected_types = [expected_types]
        if not any(_is_type(instance, t) for t in expected_types):
            errors.append(
                "%s: expected type %s, got %s (%r)"
                % (path, expected_types, type(instance).__name__, instance)
            )
            return errors

    if "const" in schema:
        expected_const = schema["const"]
        if type(instance) is not type(expected_const) or instance != expected_const:
            errors.append("%s: expected const %r, got %r" % (path, expected_const, instance))

    if "enum" in schema:
        matched = False
        for opt in schema["enum"]:
            if type(instance) is type(opt) and instance == opt:
                matched = True
                break
        if not matched:
            errors.append("%s: value %r not in enum %r" % (path, instance, schema["enum"]))

    if isinstance(instance, str):
        if "minLength" in schema and len(instance) < schema["minLength"]:
            errors.append("%s: string length %d < minLength %d" % (path, len(instance), schema["minLength"]))
        if "maxLength" in schema and len(instance) > schema["maxLength"]:
            errors.append("%s: string length %d > maxLength %d" % (path, len(instance), schema["maxLength"]))
        if "pattern" in schema and re.search(schema["pattern"], instance) is None:
            errors.append("%s: string %r does not match pattern %r" % (path, instance, schema["pattern"]))

    if type(instance) in (int, float):
        if "minimum" in schema and instance < schema["minimum"]:
            errors.append("%s: %r < minimum %r" % (path, instance, schema["minimum"]))
        if "maximum" in schema and instance > schema["maximum"]:
            errors.append("%s: %r > maximum %r" % (path, instance, schema["maximum"]))
        if "exclusiveMinimum" in schema and instance <= schema["exclusiveMinimum"]:
            errors.append("%s: %r <= exclusiveMinimum %r" % (path, instance, schema["exclusiveMinimum"]))
        if "exclusiveMaximum" in schema and instance >= schema["exclusiveMaximum"]:
            errors.append("%s: %r >= exclusiveMaximum %r" % (path, instance, schema["exclusiveMaximum"]))

    if isinstance(instance, list):
        if "minItems" in schema and len(instance) < schema["minItems"]:
            errors.append("%s: array length %d < minItems %d" % (path, len(instance), schema["minItems"]))
        if "maxItems" in schema and len(instance) > schema["maxItems"]:
            errors.append("%s: array length %d > maxItems %d" % (path, len(instance), schema["maxItems"]))

        prefix_items = schema.get("prefixItems")
        prefix_len = 0
        if isinstance(prefix_items, list):
            prefix_len = len(prefix_items)
            for idx, subschema in enumerate(prefix_items):
                if idx < len(instance):
                    errors.extend(validate_schema(instance[idx], subschema, root_schema, "%s[%d]" % (path, idx)))

        if "items" in schema:
            items_schema = schema["items"]
            if items_schema is False:
                if len(instance) > prefix_len:
                    errors.append("%s: unexpected extra array items beyond index %d" % (path, prefix_len - 1))
            elif isinstance(items_schema, dict):
                for idx in range(prefix_len, len(instance)):
                    errors.extend(validate_schema(instance[idx], items_schema, root_schema, "%s[%d]" % (path, idx)))

    if isinstance(instance, dict):
        for req_key in schema.get("required", []):
            if req_key not in instance:
                errors.append("%s: missing required property %r" % (path, req_key))

        props = schema.get("properties", {})
        addl = schema.get("additionalProperties", True)
        for key, val in instance.items():
            child_path = "%s.%s" % (path, key)
            if key in props:
                errors.extend(validate_schema(val, props[key], root_schema, child_path))
            elif addl is False:
                errors.append("%s: additional property %r is not allowed" % (path, key))
            elif isinstance(addl, dict):
                errors.extend(validate_schema(val, addl, root_schema, child_path))

    if "anyOf" in schema:
        sub_results = [validate_schema(instance, sub, root_schema, path) for sub in schema["anyOf"]]
        if not any(len(r) == 0 for r in sub_results):
            errors.append("%s: value failed all anyOf branches" % path)

    if "oneOf" in schema:
        sub_results = [validate_schema(instance, sub, root_schema, path) for sub in schema["oneOf"]]
        valid_count = sum(1 for r in sub_results if len(r) == 0)
        if valid_count != 1:
            errors.append("%s: expected exactly 1 matching oneOf branch, got %d" % (path, valid_count))

    if "if" in schema:
        cond_ok = len(validate_schema(instance, schema["if"], root_schema, path)) == 0
        if cond_ok and "then" in schema:
            errors.extend(validate_schema(instance, schema["then"], root_schema, path))
        elif (not cond_ok) and "else" in schema:
            errors.extend(validate_schema(instance, schema["else"], root_schema, path))

    return errors


# ── Action Output Grammar Validator (ML-ADR-0002) ──────────────────────────────


def parse_and_validate_action_content(
    content: str,
    require_exact_six_slices: bool = True,
    forbid_thought: bool = False,
) -> Tuple[Optional[str], Tuple[int, int, int], List[List[str]]]:
    """Validate Lumine 2 action/thought output string per ML-ADR-0002."""
    if not isinstance(content, str) or not content:
        raise ValueError("Assistant content must be a non-empty string")
    for bad in FORBIDDEN_NATIVE_THINK:
        if bad in content:
            raise ValueError("Forbidden Qwen3.5 native thinking marker %r found in output" % bad)

    if content.count(ACTION_START) != 1 or content.count(ACTION_END) != 1:
        raise ValueError("Output must contain exactly one <|action_start|>...<|action_end|> block")

    prefix, _, rest = content.partition(ACTION_START)
    action_body, end_marker, trailing = rest.partition(ACTION_END)
    if not end_marker or trailing.strip():
        raise ValueError("Output must end with <|action_end|> and no trailing text")

    thought: Optional[str] = None
    if prefix:
        if forbid_thought:
            raise ValueError("Thought block forbidden in action_only / instant mode")
        if not (prefix.startswith(THOUGHT_START) and prefix.endswith(THOUGHT_END)):
            raise ValueError("Prefix before <|action_start|> must be enclosed in <|thought_start|>...<|thought_end|>")
        if prefix.count(THOUGHT_START) != 1 or prefix.count(THOUGHT_END) != 1:
            raise ValueError("Malformed nested thought markers")
        thought = prefix[len(THOUGHT_START):-len(THOUGHT_END)]
    elif THOUGHT_START in content or THOUGHT_END in content:
        raise ValueError("Thought markers may not appear inside action block")

    parts = action_body.split(ACTION_SEP)
    mouse_tokens = parts[0].split()
    if len(mouse_tokens) != 3 or any(INTEGER_RE.match(t) is None for t in mouse_tokens):
        raise ValueError("Mouse block must have 3 integers (dx dy wheel), got %r" % parts[0])
    dx, dy, wheel = int(mouse_tokens[0]), int(mouse_tokens[1]), int(mouse_tokens[2])
    if abs(dx) > MAX_MOUSE_DELTA or abs(dy) > MAX_MOUSE_DELTA or abs(wheel) > MAX_WHEEL_DELTA:
        raise ValueError("Mouse/wheel values out of protocol bounds: (%d, %d, %d)" % (dx, dy, wheel))

    raw_slices = parts[1:]
    if require_exact_six_slices:
        if len(raw_slices) != 6:
            raise ValueError("Expected exactly 6 action slices (30 Hz / 200 ms), got %d" % len(raw_slices))
    else:
        if not (1 <= len(raw_slices) <= 6):
            raise ValueError("Expected 1..6 action slices, got %d" % len(raw_slices))

    key_slices: List[List[str]] = []
    for idx, sl in enumerate(raw_slices):
        keys = sl.split()
        for k in keys:
            if k.casefold() not in VALID_KEYS:
                raise ValueError("Unsupported key %r in slice %d" % (k, idx))
        key_slices.append(keys)

    return thought, (dx, dy, wheel), key_slices


# ── HTTP Client over TCP or Unix Domain Socket (pure stdlib) ───────────────────


class UnixHTTPConnection(http.client.HTTPConnection):
    """HTTP/1.1 connection over a local Unix Domain Socket."""

    def __init__(self, socket_path: str, timeout: float = 15.0):
        super().__init__("localhost", timeout=timeout)
        self._socket_path = socket_path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._socket_path)
        self.sock = sock


class WireClient:
    """Minimal HTTP/1.1 client supporting TCP, HTTPS, and Unix Domain Sockets."""

    def __init__(
        self,
        base_url: Optional[str] = None,
        unix_socket: Optional[str] = None,
        token: Optional[str] = None,
        timeout: float = 15.0,
    ):
        self.base_url = base_url
        self.unix_socket = unix_socket
        self.token = token
        self.timeout = timeout
        self._base_path = ""
        self._scheme = "http"
        self._host = "127.0.0.1"
        self._port = 80
        if base_url:
            parsed = urlparse(base_url)
            self._scheme = parsed.scheme or "http"
            self._host = parsed.hostname or "127.0.0.1"
            self._port = parsed.port or (443 if self._scheme == "https" else 80)
            self._base_path = parsed.path.rstrip("/")

    def request(
        self,
        method: str,
        path: str,
        body: Optional[Dict[str, Any]] = None,
        auth_header: Optional[str] = "__DEFAULT__",
    ) -> Tuple[int, Dict[str, str], Any, bytes]:
        if self.unix_socket:
            conn: http.client.HTTPConnection = UnixHTTPConnection(self.unix_socket, timeout=self.timeout)
            full_path = path
        elif self._scheme == "https":
            conn = http.client.HTTPSConnection(self._host, self._port, timeout=self.timeout)
            full_path = self._base_path + path
        else:
            conn = http.client.HTTPConnection(self._host, self._port, timeout=self.timeout)
            full_path = self._base_path + path

        headers: Dict[str, str] = {"Accept": "application/json"}
        payload_bytes: Optional[bytes] = None
        if body is not None:
            payload_bytes = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = str(len(payload_bytes))
        elif method in ("POST", "PUT", "PATCH"):
            headers["Content-Length"] = "0"

        if auth_header == "__DEFAULT__":
            if self.token is not None:
                headers["Authorization"] = "Bearer %s" % self.token
        elif auth_header is not None:
            headers["Authorization"] = auth_header

        try:
            conn.request(method, full_path, body=payload_bytes, headers=headers)
            resp = conn.getresponse()
            raw = resp.read()
            resp_headers = {k.lower(): v for k, v in resp.getheaders()}
            parsed_json: Any = None
            if raw:
                try:
                    parsed_json = json.loads(raw.decode("utf-8"))
                except Exception:
                    parsed_json = None
            return resp.status, resp_headers, parsed_json, raw
        finally:
            conn.close()


# ── Conformance Runner ─────────────────────────────────────────────────────────


class ConformanceSuite:
    def __init__(self, contract_dir: Path, fixtures_dir: Optional[Path] = None):
        self.contract_dir = contract_dir.resolve()
        self.schemas_dir = self.contract_dir / "schemas"
        self.fixtures_dir = (fixtures_dir or (self.contract_dir / "fixtures")).resolve()
        self.schemas: Dict[str, Dict[str, Any]] = {}
        self.passed = 0
        self.failed = 0
        self.failures: List[str] = []

    def check(self, name: str, fn) -> bool:
        try:
            fn()
            self.passed += 1
            print("  [PASS] %s" % name)
            return True
        except Exception as exc:
            self.failed += 1
            msg = "%s: %s" % (name, exc)
            self.failures.append(msg)
            print("  [FAIL] %s" % msg)
            return False

    def _assert(self, condition: bool, message: str) -> None:
        if not condition:
            raise AssertionError(message)

    def _assert_schema(self, instance: Any, schema_name: str, label: str = "") -> None:
        errs = validate_schema(instance, self.schemas[schema_name])
        if errs:
            prefix = "%s: " % label if label else ""
            raise AssertionError("%sschema %s failed:\n  - %s" % (prefix, schema_name, "\n  - ".join(errs)))

    def _load_schemas(self) -> None:
        expected_schemas = [
            "health-response.schema.json",
            "chat-completions-request.schema.json",
            "chat-completions-response.schema.json",
            "handshake-ready.schema.json",
            "stderr-event.schema.json",
            "manifest.schema.json",
            "index.schema.json",
        ]
        for fname in expected_schemas:
            p = self.schemas_dir / fname
            self._assert(p.is_file(), "Missing schema file: %s" % p)
            data = json.loads(p.read_text(encoding="utf-8"))
            self._assert(
                data.get("$schema") == "https://json-schema.org/draft/2020-12/schema",
                "%s missing Draft 2020-12 $schema" % fname,
            )
            self._assert(isinstance(data.get("$id"), str) and len(data["$id"]) > 0, "%s missing $id" % fname)
            self.schemas[fname] = data

    def _sample_image_uri(self) -> str:
        b64_file = self.fixtures_dir / "sample_frame_1x1.b64"
        if b64_file.is_file():
            return b64_file.read_text(encoding="utf-8").strip()
        return (
            "data:image/png;base64,"
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQcGgAAAFkAOHHE8n2AAAAAElFTkSuQmCC"
        )

    def _build_turn_request(
        self,
        system_prompt: str,
        image_uri: str,
        action_only: Optional[bool] = None,
        include_reasoning_context: Optional[bool] = None,
    ) -> Dict[str, Any]:
        req: Dict[str, Any] = {
            "messages": [
                {"role": "system", "content": system_prompt},
                {
                    "role": "user",
                    "content": [
                        {"type": "image_url", "image_url": {"url": image_uri}},
                    ],
                },
            ],
            "max_tokens": 512,
        }
        if action_only is not None:
            req["action_only"] = action_only
        if include_reasoning_context is not None:
            req["include_reasoning_context"] = include_reasoning_context
        return req

    # ── Stage 1: Offline Schema & Fixture Integrity Validation ────────────────

    def run_offline_validation(self) -> None:
        print("=== Offline Schema, OpenAPI & CC0 Fixture Validation ===")

        self.check("Load JSON Schemas (Draft 2020-12)", self._load_schemas)
        if not self.schemas:
            return

        def check_openapi() -> None:
            openapi_path = self.contract_dir / "openapi.yaml"
            self._assert(openapi_path.is_file(), "Missing contract/openapi.yaml")
            text = openapi_path.read_text(encoding="utf-8")
            for required_token in (
                "openapi: 3.1.0",
                "/health:",
                "/reset:",
                "/v1/chat/completions:",
                '"409":',
                "action_only:",
                "include_reasoning_context:",
                "reasoning_context:",
                "image_ref",
                "STOP_IDS = [248078",
                "bearerAuth:",
            ):
                self._assert(required_token in text, "openapi.yaml missing required token %r" % required_token)

        self.check("Validate contract/openapi.yaml coverage", check_openapi)

        def check_exit_codes() -> None:
            p = self.schemas_dir / "exit-codes.json"
            self._assert(p.is_file(), "Missing exit-codes.json")
            data = json.loads(p.read_text(encoding="utf-8"))
            codes = {item["code"]: item for item in data.get("codes", [])}
            self._assert(set(codes.keys()) == {0, 2, 3, 4, 5, 6}, "Unexpected exit codes: %r" % sorted(codes.keys()))
            for c, item in codes.items():
                self._assert(isinstance(item.get("name"), str) and item["name"], "Missing name for exit %d" % c)
                self._assert(isinstance(item.get("description"), str) and item["description"], "Missing description for exit %d" % c)

        self.check("Validate contract/schemas/exit-codes.json", check_exit_codes)

        def check_fixture_manifest() -> None:
            mpath = self.fixtures_dir / "manifest.json"
            self._assert(mpath.is_file(), "Missing fixture manifest: %s" % mpath)
            manifest = json.loads(mpath.read_text(encoding="utf-8"))
            self._assert(manifest.get("license") == "CC0-1.0", "Fixture manifest license must be CC0-1.0")
            files = manifest.get("files", [])
            self._assert(isinstance(files, list) and len(files) >= 10, "Fixture manifest has too few entries")
            indexed = set()
            for entry in files:
                rel = entry["path"]
                indexed.add(rel)
                fpath = self.fixtures_dir / rel
                self._assert(fpath.is_file() and not fpath.is_symlink(), "Missing fixture file %s" % rel)
                raw = fpath.read_bytes()
                actual_sha = hashlib.sha256(raw).hexdigest()
                self._assert(actual_sha == entry["sha256"], "SHA-256 mismatch on %s" % rel)
                self._assert(len(raw) == entry["size"], "Size mismatch on %s" % rel)
            self._assert("LICENSE-CC0" in indexed, "LICENSE-CC0 must be indexed in manifest.json")
            disk = {
                p.relative_to(self.fixtures_dir).as_posix()
                for p in self.fixtures_dir.rglob("*")
                if p.is_file() and p.name != "manifest.json"
            }
            extra = sorted(disk - indexed)
            self._assert(not extra, "Unindexed files in fixtures dir: %r" % extra)

        self.check("Verify CC0 fixture manifest SHA-256 integrity", check_fixture_manifest)

        def check_health_and_responses() -> None:
            hi = json.loads((self.fixtures_dir / "health_instant.json").read_text(encoding="utf-8"))
            self._assert_schema(hi, "health-response.schema.json", "health_instant.json")
            self._assert(hi["reasoning"] is False, "health_instant must have reasoning=false")

            hr = json.loads((self.fixtures_dir / "health_reasoning.json").read_text(encoding="utf-8"))
            self._assert_schema(hr, "health-response.schema.json", "health_reasoning.json")
            self._assert(hr["reasoning"] is True, "health_reasoning must have reasoning=true")
            self._assert("reasoning_history_rounds" in hr, "health_reasoning must include reasoning_history_rounds")

            # Verify conditional schema rejects reasoning=true without reasoning_history_rounds
            hr_bad = dict(hr)
            del hr_bad["reasoning_history_rounds"]
            self._assert(
                len(validate_schema(hr_bad, self.schemas["health-response.schema.json"])) > 0,
                "health-response.schema.json should reject reasoning=true without reasoning_history_rounds",
            )

            ir = json.loads((self.fixtures_dir / "instant_turn_response.json").read_text(encoding="utf-8"))
            self._assert_schema(ir, "chat-completions-response.schema.json", "instant_turn_response.json")
            parse_and_validate_action_content(ir["choices"][0]["message"]["content"], forbid_thought=True)

            rr = json.loads((self.fixtures_dir / "reasoning_turn_response.json").read_text(encoding="utf-8"))
            self._assert_schema(rr, "chat-completions-response.schema.json", "reasoning_turn_response.json")
            thought, _, _ = parse_and_validate_action_content(rr["choices"][0]["message"]["content"])
            self._assert(thought is not None and len(thought) > 0, "reasoning_turn_response must have thought")
            hist = rr["reasoning_context"]["history"]
            self._assert(len(hist) >= 1 and hist[0][0]["content"][0]["type"] == "image_ref", "missing image_ref in history")

        self.check("Validate health & completion response fixtures against schemas", check_health_and_responses)

        def check_replay_turn_scripts() -> None:
            for fname, expected_reasoning in (
                ("instant_turns.json", False),
                ("reasoning_turns.json", True),
            ):
                script = json.loads((self.fixtures_dir / fname).read_text(encoding="utf-8"))
                self._assert(script.get("reasoning") is expected_reasoning, "%s reasoning flag mismatch" % fname)
                self._assert(tuple(script.get("stop_ids", [])) == STOP_IDS, "%s stop_ids must be [248078, 248046]" % fname)
                self._assert(script.get("obs_fps") == 5 and script.get("action_fps") == 30, "%s FPS mismatch" % fname)
                self._assert(script.get("slices_per_turn") == 6, "%s slices_per_turn must be 6" % fname)
                turns = script.get("turns", [])
                self._assert(len(turns) >= 2, "%s must contain at least 2 turns" % fname)
                seen_stop_ids = set()
                has_any_thought = False
                for t in turns:
                    self._assert(t["stop_token_id"] in STOP_IDS, "%s invalid stop_token_id" % fname)
                    seen_stop_ids.add(t["stop_token_id"])
                    thought, mouse, keys = parse_and_validate_action_content(
                        t["content"], require_exact_six_slices=True, forbid_thought=(not expected_reasoning)
                    )
                    if expected_reasoning and t["has_thought"]:
                        self._assert(thought == t["thought"], "%s thought mismatch on turn %d" % (fname, t["turn_index"]))
                        has_any_thought = True
                    # Validate action_only_content has no thought
                    _, ao_mouse, ao_keys = parse_and_validate_action_content(
                        t["action_only_content"], require_exact_six_slices=True, forbid_thought=True
                    )
                    exp = t["expected_slices"]
                    self._assert(mouse == (exp["dx"], exp["dy"], exp["wheel"]), "%s mouse mismatch" % fname)
                    self._assert(keys == exp["keys"], "%s keys mismatch" % fname)
                    self._assert(ao_mouse == mouse and ao_keys == keys, "%s action_only_content mismatch" % fname)
                self._assert(seen_stop_ids == set(STOP_IDS), "%s should exercise both STOP_IDS" % fname)
                if expected_reasoning:
                    self._assert(has_any_thought, "reasoning_turns.json must include at least one thought turn")

        self.check("Validate instant_turns.json & reasoning_turns.json grammar + STOP_IDS", check_replay_turn_scripts)

        def check_sash_request_schema() -> None:
            valid_req = self._build_turn_request(
                "Synthetic SASH system prompt.\n<instruction>Walk forward</instruction>",
                self._sample_image_uri(),
                action_only=False,
                include_reasoning_context=True,
            )
            self._assert_schema(valid_req, "chat-completions-request.schema.json", "valid SASH request")

            inv = json.loads((self.fixtures_dir / "invalid_sash_requests.json").read_text(encoding="utf-8"))
            cases = inv.get("cases", [])
            self._assert(len(cases) >= 6, "Expected >= 6 invalid SASH cases")
            for case in cases:
                errs = validate_schema(case["request"], self.schemas["chat-completions-request.schema.json"])
                self._assert(
                    len(errs) > 0,
                    "Invalid SASH case %r unexpectedly passed request schema!" % case["name"],
                )

        self.check("Validate SASH request schema (positive + all negative cases)", check_sash_request_schema)

        def check_ipc_fixtures() -> None:
            for fname in ("handshake_tcp.json", "handshake_unix.json"):
                raw_lines = (self.fixtures_dir / fname).read_text(encoding="utf-8").splitlines()
                self._assert(len(raw_lines) == 1, "%s must be strictly single-line JSON" % fname)
                obj = json.loads(raw_lines[0])
                self._assert_schema(obj, "handshake-ready.schema.json", fname)

            # Negative handshake checks: both non-null or both null must fail
            for bad in (
                {"ready": True, "port": 8000, "unixSocket": "/tmp/a.sock", "protocolVersion": "1.0", "pid": 10},
                {"ready": True, "port": None, "unixSocket": None, "protocolVersion": "1.0", "pid": 10},
            ):
                self._assert(
                    len(validate_schema(bad, self.schemas["handshake-ready.schema.json"])) > 0,
                    "Handshake schema must reject %r" % (bad,),
                )

            jsonl_lines = [
                ln for ln in (self.fixtures_dir / "stderr_lifecycle.jsonl").read_text(encoding="utf-8").splitlines()
                if ln.strip()
            ]
            self._assert(len(jsonl_lines) >= 5, "stderr_lifecycle.jsonl should have >= 5 events")
            for idx, ln in enumerate(jsonl_lines):
                ev = json.loads(ln)
                self._assert_schema(ev, "stderr-event.schema.json", "stderr_lifecycle.jsonl:%d" % (idx + 1))

        self.check("Validate handshake & stderr JSONL IPC fixtures", check_ipc_fixtures)

        def check_manifest_and_index_schemas() -> None:
            sha_a = "a" * 64
            sha_b = "b" * 64
            sha_c = "c" * 64
            cdhash_a = "1" * 40
            rev_sha = "64536d015fde3c5b519b05b314ada4c64beb646f"

            sample_manifest = {
                "id": "lumine",
                "version": "0.2.0",
                "protocolVersion": "1.0",
                "minHostVersion": "1.2.2",
                "arch": "arm64",
                "keyId": "key-2026-01",
                "metallibSha256": sha_a,
                "executables": [{"path": "bin/macover-lumine-server", "cdhash": cdhash_a}],
                "files": [
                    {"path": "bin/macover-lumine-server", "sha256": sha_b, "size": 12345, "mode": "0755"}
                ],
                "weights": [
                    {
                        "modelId": "LumineResearch/Lumine2",
                        "revision": rev_sha,
                        "quant": "mixed_4_6",
                        "minMemoryGB": 24,
                        "actionDfaSha256": sha_c,
                        "shards": [
                            {"path": "config.json", "sha256": sha_a, "size": 2855},
                            {"path": "action_dfa.bin", "sha256": sha_c, "size": 65536},
                        ],
                    }
                ],
            }
            self._assert_schema(sample_manifest, "manifest.schema.json", "sample runtime+weights manifest")

            # Mock manifest with metallibSha256 = null
            mock_manifest = dict(sample_manifest)
            mock_manifest["id"] = "lumine-mock"
            mock_manifest["metallibSha256"] = None
            del mock_manifest["weights"]
            self._assert_schema(mock_manifest, "manifest.schema.json", "sample mock manifest")

            # Negative manifest checks: path traversal and wrong cdhash length
            bad_manifest = dict(mock_manifest)
            bad_manifest["executables"] = [{"path": "../escape", "cdhash": "deadbeef"}]
            self._assert(
                len(validate_schema(bad_manifest, self.schemas["manifest.schema.json"])) > 0,
                "manifest.schema.json must reject path traversal and short cdhash",
            )

            sample_index = {
                "schemaVersion": "1.0",
                "id": "lumine",
                "keyId": "key-2026-01",
                "generatedAt": "2026-12-07T08:00:00Z",
                "notAfter": "2027-06-07T08:00:00Z",
                "latest": "0.2.0",
                "versions": [
                    {
                        "version": "0.2.0",
                        "protocolVersion": "1.0",
                        "minHostVersion": "1.2.2",
                        "arch": "arm64",
                        "archiveUrl": "https://example.invalid/lumine-0.2.0-arm64.tar.gz",
                        "archiveSha256": sha_a,
                        "archiveSize": 1048576,
                        "manifestUrl": "https://example.invalid/manifest-0.2.0.json",
                        "manifestSigUrl": "https://example.invalid/manifest-0.2.0.json.sig",
                        "manifestSha256": sha_b,
                        "cdhashes": [cdhash_a],
                        "channel": "mock",
                    }
                ],
                "revoked": {
                    "versions": ["0.0.1"],
                    "cdhashes": ["0" * 40],
                    "keyIds": ["key-2025-old"],
                },
                "publicKeys": [
                    {
                        "keyId": "key-2026-01",
                        "algorithm": "Ed25519",
                        "role": "current",
                        "publicKeyBase64": "A" * 43 + "=",
                    },
                    {
                        "keyId": "key-2026-02",
                        "algorithm": "Ed25519",
                        "role": "next",
                        "publicKeyBase64": "B" * 43 + "=",
                    },
                ],
                "weights": sample_manifest["weights"],
            }
            self._assert_schema(sample_index, "index.schema.json", "sample release index")

            bad_index = dict(sample_index)
            del bad_index["notAfter"]
            self._assert(
                len(validate_schema(bad_index, self.schemas["index.schema.json"])) > 0,
                "index.schema.json must require notAfter",
            )

        self.check("Validate manifest.schema.json & index.schema.json (positive + negative)", check_manifest_and_index_schemas)

    # ── Stage 2: Live HTTP Wire v1 Suite ──────────────────────────────────────

    def run_http_wire_suite(
        self,
        client: WireClient,
        label: str,
        expect_auth: bool,
        expect_reasoning: Optional[bool],
        expect_concurrency_409: bool,
        strict_sash_400: bool = True,
    ) -> None:
        print("=== Wire v1 HTTP Conformance (%s) ===" % label)
        image_uri = self._sample_image_uri()
        sys_prompt_a = (
            "Synthetic MacOver-Lumine Conformance System Prompt.\n"
            "<instruction>Move toward target marker A</instruction>"
        )
        sys_prompt_b = (
            "Synthetic MacOver-Lumine Conformance System Prompt.\n"
            "<instruction>Move toward target marker B</instruction>"
        )

        if expect_auth:
            def check_auth_401() -> None:
                for method, path, body in (
                    ("GET", "/health", None),
                    ("POST", "/reset", None),
                    ("POST", "/v1/chat/completions", self._build_turn_request(sys_prompt_a, image_uri)),
                ):
                    st, _, _, _ = client.request(method, path, body=body, auth_header=None)
                    self._assert(st == 401, "%s %s without Authorization expected 401, got %d" % (method, path, st))
                st, _, _, _ = client.request("GET", "/health", auth_header="Bearer wrong-token-value")
                self._assert(st == 401, "GET /health with wrong Bearer expected 401, got %d" % st)

            self.check("[%s] Reject missing/wrong Bearer token with 401" % label, check_auth_401)

        server_reasoning = False

        def check_health() -> None:
            nonlocal server_reasoning
            st, _, data, raw = client.request("GET", "/health")
            self._assert(st == 200, "GET /health expected 200, got %d (%r)" % (st, raw[:200]))
            self._assert(isinstance(data, dict), "GET /health must return JSON object")
            self._assert_schema(data, "health-response.schema.json", "GET /health")
            server_reasoning = bool(data["reasoning"])
            if expect_reasoning is not None:
                self._assert(
                    server_reasoning is expect_reasoning,
                    "Expected reasoning=%r, got %r" % (expect_reasoning, server_reasoning),
                )
            if server_reasoning:
                self._assert(
                    "reasoning_history_rounds" in data and data["reasoning_history_rounds"] >= 0,
                    "Reasoning server must report reasoning_history_rounds",
                )

        self.check("[%s] GET /health schema & mode fields" % label, check_health)

        def check_reset() -> None:
            st, _, data, raw = client.request("POST", "/reset")
            self._assert(st == 200, "POST /reset expected 200, got %d (%r)" % (st, raw[:200]))
            self._assert(isinstance(data, dict) and data.get("status") == "ok", "Unexpected /reset body: %r" % (data,))

        self.check("[%s] POST /reset clears session" % label, check_reset)

        def check_valid_turns_and_reasoning() -> None:
            req0 = self._build_turn_request(
                sys_prompt_a,
                image_uri,
                include_reasoning_context=True if server_reasoning else None,
            )
            st0, _, resp0, raw0 = client.request("POST", "/v1/chat/completions", body=req0)
            self._assert(st0 == 200, "Turn 0 expected 200, got %d (%r)" % (st0, raw0[:250]))
            self._assert_schema(resp0, "chat-completions-response.schema.json", "turn 0")
            content0 = resp0["choices"][0]["message"]["content"]
            thought0, _, _ = parse_and_validate_action_content(
                content0, require_exact_six_slices=True, forbid_thought=(not server_reasoning)
            )
            if "stop_token_id" in resp0:
                self._assert(resp0["stop_token_id"] in STOP_IDS, "Unexpected stop_token_id: %r" % resp0["stop_token_id"])

            if server_reasoning:
                self._assert("reasoning_context" in resp0, "Reasoning turn 0 missing reasoning_context")
                self._assert(
                    isinstance(resp0["reasoning_context"]["history"], list),
                    "reasoning_context.history must be a list",
                )

            # Turn 1 with identical system prompt
            req1 = self._build_turn_request(
                sys_prompt_a,
                image_uri,
                include_reasoning_context=True if server_reasoning else None,
            )
            st1, _, resp1, raw1 = client.request("POST", "/v1/chat/completions", body=req1)
            self._assert(st1 == 200, "Turn 1 expected 200, got %d (%r)" % (st1, raw1[:250]))
            self._assert_schema(resp1, "chat-completions-response.schema.json", "turn 1")
            content1 = resp1["choices"][0]["message"]["content"]
            parse_and_validate_action_content(
                content1, require_exact_six_slices=True, forbid_thought=(not server_reasoning)
            )

            if server_reasoning:
                self._assert("reasoning_context" in resp1, "Reasoning turn 1 missing reasoning_context")
                hist1 = resp1["reasoning_context"]["history"]
                if thought0:
                    self._assert(len(hist1) >= 1, "Expected >=1 reasoning episode in history after thought turn 0")
                    user_msg, asst_msg = hist1[0]
                    self._assert(user_msg["role"] == "user", "history[0][0] must be user message")
                    parts = user_msg["content"]
                    self._assert(
                        any(isinstance(p, dict) and p.get("type") == "image_ref" for p in parts),
                        "Expected image_ref placeholder in reasoning_context.history, got %r" % (parts,),
                    )
                    self._assert(
                        not any(
                            isinstance(p, dict)
                            and p.get("type") == "image_url"
                            and "base64," in str(p.get("image_url", {}).get("url", ""))
                            for p in parts
                        ),
                        "Raw base64 image must not be echoed when include_reasoning_context_images is false",
                    )
                    self._assert(asst_msg["role"] == "assistant" and asst_msg["content"] == content0,
                                 "history[0][1] assistant content should match turn 0 reply")

        self.check("[%s] Valid 2-message turns (+ reasoning_context.history image_ref)" % label, check_valid_turns_and_reasoning)

        def check_system_prompt_changed() -> None:
            # Turn with changed system prompt MUST trigger session reset
            req_changed = self._build_turn_request(
                sys_prompt_b,
                image_uri,
                include_reasoning_context=True if server_reasoning else None,
            )
            st, _, resp, raw = client.request("POST", "/v1/chat/completions", body=req_changed)
            self._assert(st == 200, "Changed prompt turn expected 200, got %d (%r)" % (st, raw[:250]))
            self._assert_schema(resp, "chat-completions-response.schema.json", "changed prompt turn")
            if server_reasoning:
                self._assert("reasoning_context" in resp, "Missing reasoning_context after prompt change")
                self._assert(
                    resp["reasoning_context"]["history"] == [],
                    "Expected reasoning_context.history == [] after system_prompt_changed reset, got %r"
                    % (resp["reasoning_context"]["history"],),
                )
            st_h, _, health, _ = client.request("GET", "/health")
            self._assert(st_h == 200, "GET /health after prompt change failed")
            if isinstance(health, dict) and "episode_turns" in health:
                self._assert(
                    health["episode_turns"] == 1,
                    "Expected episode_turns==1 after system_prompt_changed reset, got %r" % health["episode_turns"],
                )
            if isinstance(health, dict) and "cached_turns" in health:
                self._assert(
                    health["cached_turns"] == 1,
                    "Expected cached_turns==1 after system_prompt_changed reset, got %r" % health["cached_turns"],
                )

        self.check("[%s] system_prompt_changed triggers session reset" % label, check_system_prompt_changed)

        def check_action_only() -> None:
            # Always reset before action_only so upstream ActionOnlyViolation (clean history) is satisfied
            st_r, _, _, _ = client.request("POST", "/reset")
            self._assert(st_r == 200, "POST /reset before action_only expected 200, got %d" % st_r)
            req = self._build_turn_request(sys_prompt_a, image_uri, action_only=True)
            st, _, resp, raw = client.request("POST", "/v1/chat/completions", body=req)
            self._assert(st == 200, "action_only turn expected 200, got %d (%r)" % (st, raw[:250]))
            self._assert_schema(resp, "chat-completions-response.schema.json", "action_only turn")
            content = resp["choices"][0]["message"]["content"]
            parse_and_validate_action_content(content, require_exact_six_slices=True, forbid_thought=True)
            if "decoder_policy" in resp:
                self._assert(resp["decoder_policy"]["action_only_effective"] is True, "decoder_policy not effective")

        self.check("[%s] action_only suppresses thoughts and validates grammar" % label, check_action_only)

        if strict_sash_400:
            def check_invalid_sash() -> None:
                inv = json.loads((self.fixtures_dir / "invalid_sash_requests.json").read_text(encoding="utf-8"))
                for case in inv["cases"]:
                    st, _, data, raw = client.request("POST", "/v1/chat/completions", body=case["request"])
                    self._assert(
                        st == case["expected_status"],
                        "Case %r expected HTTP %d, got %d (%r)"
                        % (case["name"], case["expected_status"], st, raw[:200]),
                    )
                    if isinstance(data, dict):
                        self._assert(
                            "detail" in data or "error" in data,
                            "Case %r error JSON should contain 'detail' or 'error': %r" % (case["name"], data),
                        )

            self.check("[%s] Reject invalid SASH requests with HTTP 400" % label, check_invalid_sash)

        if expect_concurrency_409:
            def check_409_slot() -> None:
                st_r, _, _, _ = client.request("POST", "/reset")
                self._assert(st_r == 200, "POST /reset before 409 test failed")
                req = self._build_turn_request(sys_prompt_a, image_uri)
                results: Dict[str, Tuple[int, Any, bytes]] = {}
                started_a = threading.Event()

                def call_a() -> None:
                    started_a.set()
                    st, _, data, raw = client.request("POST", "/v1/chat/completions", body=req)
                    results["a"] = (st, data, raw)

                t_a = threading.Thread(target=call_a)
                t_a.start()
                started_a.wait(timeout=2.0)
                time.sleep(0.08)

                st_b, _, data_b, raw_b = client.request("POST", "/v1/chat/completions", body=req)
                results["b"] = (st_b, data_b, raw_b)
                t_a.join(timeout=10.0)
                self._assert("a" in results, "Concurrent request A did not finish in time")

                statuses = sorted([results["a"][0], results["b"][0]])
                self._assert(
                    statuses == [200, 409],
                    "Expected one 200 and one 409 for concurrent requests, got A=%d B=%d"
                    % (results["a"][0], results["b"][0]),
                )
                err_data = results["b"][1] if results["b"][0] == 409 else results["a"][1]
                self._assert(
                    isinstance(err_data, dict) and ("detail" in err_data or "error" in err_data),
                    "409 response must be JSON with 'detail' or 'error', got %r" % (err_data,),
                )

            self.check("[%s] Single concurrency slot rejects parallel request with HTTP 409" % label, check_409_slot)

    # ── Stage 3: Subprocess IPC & Lifecycle Suite (--server-bin) ──────────────

    def _spawn_and_handshake(
        self,
        cmd: List[str],
        token: str,
        timeout_sec: float = 10.0,
    ) -> Tuple[subprocess.Popen, Dict[str, Any], List[str], List[str], threading.Thread, threading.Thread]:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None

        # Deliver Bearer token on stdin line 1 ONLY; keep stdin open!
        proc.stdin.write((token + "\n").encode("utf-8"))
        proc.stdin.flush()

        stdout_lines: List[str] = []
        stderr_lines: List[str] = []
        first_stdout = threading.Event()

        def read_stdout() -> None:
            assert proc.stdout is not None
            for raw_line in proc.stdout:
                line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                stdout_lines.append(line)
                if not first_stdout.is_set():
                    first_stdout.set()

        def read_stderr() -> None:
            assert proc.stderr is not None
            for raw_line in proc.stderr:
                line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                if line:
                    stderr_lines.append(line)

        t_out = threading.Thread(target=read_stdout, daemon=True)
        t_err = threading.Thread(target=read_stderr, daemon=True)
        t_out.start()
        t_err.start()

        if not first_stdout.wait(timeout=timeout_sec):
            proc.kill()
            proc.wait(timeout=5.0)
            raise AssertionError(
                "Timed out waiting for stdout ready handshake. stderr=%r" % stderr_lines[-10:]
            )

        if not stdout_lines:
            rc = proc.wait(timeout=5.0)
            raise AssertionError("Server exited (%d) without stdout handshake. stderr=%r" % (rc, stderr_lines))

        handshake = json.loads(stdout_lines[0])
        self._assert_schema(handshake, "handshake-ready.schema.json", "stdout ready handshake")
        self._assert(handshake["pid"] == proc.pid, "Handshake pid %d != proc.pid %d" % (handshake["pid"], proc.pid))
        major = handshake["protocolVersion"].split(".")[0]
        self._assert(major == "1", "Expected protocolVersion major 1, got %r" % handshake["protocolVersion"])
        return proc, handshake, stdout_lines, stderr_lines, t_out, t_err

    def _shutdown_and_verify_ipc(
        self,
        proc: subprocess.Popen,
        stdout_lines: List[str],
        stderr_lines: List[str],
        t_out: threading.Thread,
        t_err: threading.Thread,
        token: str,
        required_events: Tuple[str, ...],
    ) -> None:
        assert proc.stdin is not None
        # Close stdin -> primary orphan-prevention mechanism MUST trigger immediate exit 0
        proc.stdin.close()
        try:
            rc = proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=3.0)
            raise AssertionError("Server failed to exit within 5s after stdin EOF")

        t_out.join(timeout=2.0)
        t_err.join(timeout=2.0)

        self._assert(rc == 0, "Expected exit code 0 on stdin EOF, got %d (stderr=%r)" % (rc, stderr_lines[-10:]))
        self._assert(
            len(stdout_lines) == 1,
            "stdout must contain strictly 1 handshake line and nothing else, got %d lines: %r"
            % (len(stdout_lines), stdout_lines),
        )
        self._assert(len(stderr_lines) >= 1, "Expected structured JSONL events on stderr, got none")

        seen_events = set()
        for idx, line in enumerate(stderr_lines):
            self._assert(token not in line, "SECURITY VIOLATION: Bearer token leaked in stderr line %d!" % (idx + 1))
            try:
                ev = json.loads(line)
            except Exception as exc:
                raise AssertionError("stderr line %d is not valid JSON (%s): %r" % (idx + 1, exc, line))
            self._assert_schema(ev, "stderr-event.schema.json", "stderr line %d" % (idx + 1))
            seen_events.add(ev["event"])

        self._assert(token not in stdout_lines[0], "SECURITY VIOLATION: Bearer token leaked in stdout!")
        for req_ev in required_events:
            self._assert(
                req_ev in seen_events,
                "Expected stderr JSONL event %r not observed (seen=%r)" % (req_ev, sorted(seen_events)),
            )

    def run_server_binary_suite(self, server_bin: Path, concurrency_delay_ms: int = 350) -> None:
        print("=== Subprocess IPC & Lifecycle Conformance (%s) ===" % server_bin)
        self._assert(server_bin.is_file(), "Server binary not found: %s" % server_bin)

        # 1. Invalid CLI arguments -> exit code 2
        def check_invalid_args_exit_2() -> None:
            res = subprocess.run(
                [str(server_bin), "--nonexistent-conformance-flag-xyz"],
                input=b"",
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=5.0,
            )
            self._assert(
                res.returncode == 2,
                "Unknown CLI flag must exit with code 2 (ML-ADR-0003), got %d (stderr=%r)"
                % (res.returncode, res.stderr.decode("utf-8", errors="replace")),
            )
            self._assert(res.stdout == b"", "Invalid-args failure must not print to stdout: %r" % res.stdout)
            err_text = res.stderr.decode("utf-8", errors="replace").strip()
            if err_text:
                for idx, ln in enumerate(err_text.splitlines(), 1):
                    if ln.strip():
                        try:
                            ev = json.loads(ln)
                        except Exception as exc:
                            raise AssertionError(
                                "invalid-args stderr line %d is not valid JSON (%s): %r" % (idx, exc, ln)
                            )
                        self._assert_schema(ev, "stderr-event.schema.json", "invalid-args stderr:%d" % idx)

        self.check("[IPC] Unknown CLI flag exits with code 2", check_invalid_args_exit_2)

        # 2. TCP 127.0.0.1:0 — Instant mode
        token_tcp = "ml-tok-tcp-" + secrets.token_hex(16)
        tcp_cmd = [
            str(server_bin),
            "--port", "0",
            "--reasoning", "false",
            "--idle-reset-secs", "3600",
            "--fixtures-dir", str(self.fixtures_dir),
        ]
        proc_tcp: Optional[subprocess.Popen] = None
        try:
            tcp_state: Dict[str, Any] = {}

            def start_tcp() -> None:
                nonlocal proc_tcp
                proc_tcp, hs, out_l, err_l, t_o, t_e = self._spawn_and_handshake(tcp_cmd, token_tcp)
                self._assert(
                    isinstance(hs["port"], int) and hs["unixSocket"] is None,
                    "TCP mode handshake must have integer port and null unixSocket: %r" % (hs,),
                )
                tcp_state.update(hs=hs, out=out_l, err=err_l, t_o=t_o, t_e=t_e)

            if self.check("[IPC/TCP] Spawn, stdin Bearer token, single-line stdout handshake", start_tcp):
                port = tcp_state["hs"]["port"]
                tcp_client = WireClient(base_url="http://127.0.0.1:%d" % port, token=token_tcp)
                self.run_http_wire_suite(
                    tcp_client,
                    label="TCP Instant",
                    expect_auth=True,
                    expect_reasoning=False,
                    expect_concurrency_409=False,
                    strict_sash_400=True,
                )
                self.check(
                    "[IPC/TCP] stdin EOF -> exit 0, stderr JSONL valid, zero token leakage",
                    lambda: self._shutdown_and_verify_ipc(
                        proc_tcp,
                        tcp_state["out"],
                        tcp_state["err"],
                        tcp_state["t_o"],
                        tcp_state["t_e"],
                        token_tcp,
                        required_events=("ready", "system_prompt_changed", "reset", "shutdown"),
                    ),
                )
                proc_tcp = None
        finally:
            if proc_tcp is not None and proc_tcp.poll() is None:
                proc_tcp.kill()
                proc_tcp.wait(timeout=3.0)

        # 3. Unix Domain Socket (short /tmp/ml-sock-XXXX/s.sock) — Reasoning mode + 409 slot test
        sock_dir = tempfile.mkdtemp(prefix="ml-sock-", dir="/tmp")
        os.chmod(sock_dir, 0o700)
        sock_path = os.path.join(sock_dir, "s.sock")
        assert len(sock_path.encode("utf-8")) < 100, "Unix socket path too long for macOS sun_path: %s" % sock_path

        token_uds = "ml-tok-uds-" + secrets.token_hex(16)
        uds_cmd = [
            str(server_bin),
            "--unix-socket", sock_path,
            "--reasoning", "true",
            "--idle-reset-secs", "3600",
            "--fixtures-dir", str(self.fixtures_dir),
        ]
        if concurrency_delay_ms > 0:
            uds_cmd.extend(["--simulate-delay-ms", str(concurrency_delay_ms)])

        proc_uds: Optional[subprocess.Popen] = None
        try:
            uds_state: Dict[str, Any] = {}

            def start_uds() -> None:
                nonlocal proc_uds
                proc_uds, hs, out_l, err_l, t_o, t_e = self._spawn_and_handshake(uds_cmd, token_uds)
                self._assert(
                    hs["port"] is None and isinstance(hs["unixSocket"], str),
                    "UDS mode handshake must have null port and non-empty unixSocket: %r" % (hs,),
                )
                self._assert(
                    os.path.realpath(hs["unixSocket"]) == os.path.realpath(sock_path),
                    "Handshake unixSocket %r != requested %r" % (hs["unixSocket"], sock_path),
                )
                self._assert(os.path.exists(sock_path), "Unix socket file not created at %s" % sock_path)
                uds_state.update(hs=hs, out=out_l, err=err_l, t_o=t_o, t_e=t_e)

            if self.check("[IPC/UDS] Spawn on 0700 Unix Domain Socket + stdout handshake", start_uds):
                uds_client = WireClient(unix_socket=sock_path, token=token_uds)
                self.run_http_wire_suite(
                    uds_client,
                    label="UDS Reasoning",
                    expect_auth=True,
                    expect_reasoning=True,
                    expect_concurrency_409=(concurrency_delay_ms > 0),
                    strict_sash_400=True,
                )

                def shutdown_uds() -> None:
                    assert proc_uds is not None
                    self._shutdown_and_verify_ipc(
                        proc_uds,
                        uds_state["out"],
                        uds_state["err"],
                        uds_state["t_o"],
                        uds_state["t_e"],
                        token_uds,
                        required_events=("ready", "system_prompt_changed", "reset", "shutdown"),
                    )
                    self._assert(
                        not os.path.exists(sock_path),
                        "Unix Domain Socket file should be unlinked on clean exit: %s" % sock_path,
                    )

                self.check(
                    "[IPC/UDS] stdin EOF -> exit 0, socket cleanup, stderr JSONL valid, zero token leakage",
                    shutdown_uds,
                )
                proc_uds = None
        finally:
            if proc_uds is not None and proc_uds.poll() is None:
                proc_uds.kill()
                proc_uds.wait(timeout=3.0)
            shutil.rmtree(sock_dir, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="MacOver-Lumine Wire v1 & Subprocess IPC Conformance Suite (Python 3.9 stdlib only)."
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--validate-schemas-only",
        action="store_true",
        help="Run offline validation of OpenAPI, JSON Schemas, exit codes, and CC0 fixtures.",
    )
    mode.add_argument(
        "--server-bin",
        type=Path,
        help="Path to local runtime server binary (e.g., mock or macover-lumine-server).",
    )
    mode.add_argument(
        "--base-url",
        type=str,
        help="Base URL of an already-running HTTP server (e.g., http://127.0.0.1:8000).",
    )
    parser.add_argument(
        "--fixtures-dir",
        type=Path,
        default=None,
        help="Path to CC0 fixtures directory (default: contract/fixtures).",
    )
    parser.add_argument(
        "--token",
        type=str,
        default=None,
        help="Bearer token for --base-url mode (if server enforces authentication).",
    )
    parser.add_argument(
        "--concurrency-delay-ms",
        type=int,
        default=350,
        help="Delay passed via --simulate-delay-ms in --server-bin UDS mode to test 409 (0 disables).",
    )
    parser.add_argument(
        "--skip-strict-sash-400",
        action="store_true",
        help="Skip strict 400 checks in --base-url mode (useful for upstream servers that ignore extra messages).",
    )
    args = parser.parse_args()

    contract_dir = Path(__file__).resolve().parent.parent
    suite = ConformanceSuite(contract_dir=contract_dir, fixtures_dir=args.fixtures_dir)

    suite.run_offline_validation()

    if args.server_bin is not None:
        suite.run_server_binary_suite(
            args.server_bin.resolve(),
            concurrency_delay_ms=args.concurrency_delay_ms,
        )
    elif args.base_url is not None:
        client = WireClient(base_url=args.base_url, token=args.token)
        suite.run_http_wire_suite(
            client,
            label="Base URL (%s)" % args.base_url,
            expect_auth=(args.token is not None),
            expect_reasoning=None,
            expect_concurrency_409=False,
            strict_sash_400=(not args.skip_strict_sash_400),
        )

    print("\nSummary: %d passed, %d failed" % (suite.passed, suite.failed))
    if suite.failed > 0:
        print("Failures:")
        for item in suite.failures:
            print("  - %s" % item)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
