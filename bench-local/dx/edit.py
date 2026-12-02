#!/usr/bin/env python3
"""Apply the temporary DX response-header edit and print its write timestamp."""

from __future__ import annotations

import os
from pathlib import Path
import sys
import time


def replace_once(text: str, old: str, new: str) -> str:
    if text.count(old) != 1:
        raise SystemExit(f"expected exactly one edit anchor, found {text.count(old)}")
    return text.replace(old, new)


def rust_edit(text: str, nonce: str) -> str:
    text = replace_once(
        text,
        "pub async fn index() -> laravel::Result<Json<Paginator<Chirp>>> {",
        "pub async fn index() -> laravel::Result<impl IntoResponse> {",
    )
    return replace_once(
        text,
        "    Ok(Json(chirps))",
        f'    Ok(([("x-dx", "{nonce}")], Json(chirps)))',
    )


def php_edit(text: str, nonce: str) -> str:
    old = """    public function index(): LengthAwarePaginator
    {
        return Chirp::with('author')->orderByDesc('id')->paginate(50);
    }"""
    new = f"""    public function index(): \\Illuminate\\Http\\JsonResponse
    {{
        return response()
            ->json(Chirp::with('author')->orderByDesc('id')->paginate(50))
            ->header('x-dx', '{nonce}');
    }}"""
    return replace_once(text, old, new)


def ts_edit(text: str, nonce: str) -> str:
    return replace_once(
        text,
        "  return json(chirps);",
        f'  const response = json(chirps);\n  response.headers.set("x-dx", "{nonce}");\n  return response;',
    )


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("usage: edit.py rust|php|ts FILE NONCE")
    kind, name, nonce = sys.argv[1:]
    path = Path(name)
    original = path.read_text()
    edited = {"rust": rust_edit, "php": php_edit, "ts": ts_edit}[kind](original, nonce)
    temporary = path.with_name(f".{path.name}.dx-{os.getpid()}")
    temporary.write_text(edited)
    temporary.chmod(path.stat().st_mode)
    os.replace(temporary, path)
    print(time.time_ns(), flush=True)


if __name__ == "__main__":
    main()
