#!/usr/bin/env python3
"""Apply the temporary DX edit and print the write timestamp in nanoseconds.

The chirps index handlers have no response string literal, and the idiomatic
header helpers change types (Rust's ``Json::with_header`` returns ``Response``;
PHP's ``response()->json()->header()`` returns ``JsonResponse``). The edit
therefore changes the paginator ``path`` string that each handler already
serializes into the index JSON. The nonce is a single source literal, the
function signatures stay the same, and the query is unchanged.

Rust::

    Ok(Json(chirps.with_path("<nonce>")))

PHP::

    return Chirp::with('author')->orderByDesc('id')->paginate(50)->withPath('<nonce>');

TypeScript (Node, Bun, and Deno share this handler)::

    return json({ ...chirps.toJSON(), path: "<nonce>" });
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import sys
import time


def replace_once(text: str, old: str, new: str) -> str:
    if text.count(old) != 1:
        raise SystemExit(f"expected exactly one edit anchor, found {text.count(old)}")
    return text.replace(old, new, 1)


def rust_edit(text: str, nonce: str) -> str:
    return replace_once(
        text,
        "    Ok(Json(chirps))",
        f'    Ok(Json(chirps.with_path("{nonce}")))',
    )


def php_edit(text: str, nonce: str) -> str:
    return replace_once(
        text,
        "return Chirp::with('author')->orderByDesc('id')->paginate(50);",
        "return Chirp::with('author')->orderByDesc('id')->paginate(50)"
        f"->withPath('{nonce}');",
    )


def ts_edit(text: str, nonce: str) -> str:
    return replace_once(
        text,
        "  return json(chirps);",
        f'  return json({{ ...chirps.toJSON(), path: "{nonce}" }});',
    )


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("usage: edit.py rust|php|ts FILE NONCE")
    kind, name, nonce = sys.argv[1:]
    if not re.fullmatch(r"[A-Za-z0-9._-]+", nonce):
        raise SystemExit("nonce must be letters, digits, '.', '_' or '-'")
    path = Path(name)
    original = path.read_text()
    edited = {"rust": rust_edit, "php": php_edit, "ts": ts_edit}[kind](original, nonce)
    if edited.count(nonce) != 1:
        raise SystemExit("edit did not insert the nonce exactly once")
    temporary = path.with_name(f".{path.name}.dx-{os.getpid()}")
    temporary.write_text(edited)
    temporary.chmod(path.stat().st_mode)
    os.replace(temporary, path)
    print(time.time_ns(), flush=True)


if __name__ == "__main__":
    main()
