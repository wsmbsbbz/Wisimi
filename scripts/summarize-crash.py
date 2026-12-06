#!/usr/bin/env python3
"""Summarize an Apple JSON crash report (.ips)."""

from __future__ import annotations

import json
import sys


def parse_ips(path: str) -> tuple[dict, dict]:
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read().lstrip()
    decoder = json.JSONDecoder()
    first_obj, idx = decoder.raw_decode(raw)
    rest = raw[idx:].lstrip()
    if rest:
        second_obj, _ = decoder.raw_decode(rest)
        if isinstance(first_obj, dict) and isinstance(second_obj, dict):
            return first_obj, second_obj
    if isinstance(first_obj, dict):
        return {}, first_obj
    raise ValueError(f"Unsupported .ips JSON structure in {path}")


def summarize_ips(path: str) -> str:
    header, payload = parse_ips(path)
    bundle_info = payload.get("bundleInfo") or {}
    os_info = payload.get("osVersion") or {}
    exc = payload.get("exception") or {}
    term = payload.get("termination") or {}
    proc = header.get("app_name") or payload.get("procName") or "Unknown"
    version = header.get("app_version") or bundle_info.get("CFBundleShortVersionString") or "?"
    os_ver = header.get("os_version") or os_info.get("train") or "?"
    exc_type = exc.get("type") or "?"
    exc_signal = exc.get("signal") or term.get("indicator") or "?"
    exc_codes = exc.get("codes") or term.get("code") or ""
    fault_idx = payload.get("faultingThread")
    threads = payload.get("threads") or []

    out = [
        f"Process:   {proc} ({version})",
        f"OS:        {os_ver}",
        f"Exception: {exc_type} / {exc_signal} ({exc_codes})",
    ]
    if isinstance(fault_idx, int) and 0 <= fault_idx < len(threads):
        frames = ((threads[fault_idx] or {}).get("frames") or [])[:8]
        images = payload.get("usedImages") or []
        out.append(f"Crashed Thread #{fault_idx}:")
        for idx, frame in enumerate(frames):
            img_idx = frame.get("imageIndex")
            img_name = (
                (images[img_idx] or {}).get("name", "?")
                if isinstance(img_idx, int) and 0 <= img_idx < len(images)
                else "?"
            )
            sym = frame.get("symbol") or hex(frame.get("imageOffset", 0))
            out.append(f"  {idx:2d}  {img_name}  {sym}")
    return "\n".join(out)


def main(argv: list[str] | None = None) -> int:
    args = argv if argv is not None else sys.argv[1:]
    if len(args) != 1:
        print("Usage: summarize-crash.py <path-to-ips>", file=sys.stderr)
        return 2
    print(summarize_ips(args[0]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
