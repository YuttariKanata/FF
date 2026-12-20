#!/usr/bin/env python3
"""Discover and walk FactorDB sequence frontiers using Python and YAFU."""

from __future__ import annotations

import argparse
import base64
import ctypes
import getpass
import http.client
import json
import math
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


ENDPOINT = "https://factordb.com/rpc"
USER_AGENT = "FF-SequenceFrontier-Python/0.1 (+https://github.com/YuttariKanata/FF)"
REQUEST_INTERVAL = 0.65


class FactorDbError(RuntimeError):
    pass


class RateLimitError(FactorDbError):
    pass


def stamp() -> str:
    return datetime.now().strftime("%Y%m%d-%H%M%S")


def preview(value: str) -> str:
    return value if len(value) <= 28 else f"{value[:16]}...{value[-8:]}"


def wire_target(value: str) -> dict[str, Any]:
    value = value.strip()
    if value.startswith("id:") and value[3:].isdigit():
        return {"id": int(value[3:])}
    return {"expr": value}


def parse_sequence_skip(value: str) -> tuple[int, str]:
    type_text, separator, start = value.strip().partition(":")
    if not separator or not type_text.isdecimal() or not start.strip():
        raise ValueError(
            f"Invalid --skip-sequence {value!r}; expected TYPE:START, e.g. 1:5926335182."
        )
    return int(type_text), start.strip()


def token_path() -> Path:
    explicit = os.environ.get("FF_FACTORDB_TOKEN_FILE")
    if explicit:
        return Path(explicit).expanduser()
    if os.name == "nt" and os.environ.get("LOCALAPPDATA"):
        return Path(os.environ["LOCALAPPDATA"]) / "FF" / "factordb-token-python.dpapi"
    return Path.home() / ".config" / "ff" / "factordb-token-python.dpapi"


class _DataBlob(ctypes.Structure):
    _fields_ = [("cbData", ctypes.c_uint32), ("pbData", ctypes.POINTER(ctypes.c_ubyte))]


def dpapi(data: bytes, protect: bool) -> bytes:
    if os.name != "nt":
        raise RuntimeError("Windows DPAPI is available only on Windows.")
    crypt32 = ctypes.WinDLL("Crypt32.dll", use_last_error=True)
    kernel32 = ctypes.WinDLL("Kernel32.dll", use_last_error=True)
    crypt32.CryptProtectData.argtypes = [
        ctypes.POINTER(_DataBlob), ctypes.c_wchar_p, ctypes.POINTER(_DataBlob),
        ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(_DataBlob)
    ]
    crypt32.CryptProtectData.restype = ctypes.c_int
    crypt32.CryptUnprotectData.argtypes = [
        ctypes.POINTER(_DataBlob), ctypes.POINTER(ctypes.c_wchar_p),
        ctypes.POINTER(_DataBlob), ctypes.c_void_p, ctypes.c_void_p,
        ctypes.c_uint32, ctypes.POINTER(_DataBlob)
    ]
    crypt32.CryptUnprotectData.restype = ctypes.c_int
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]
    kernel32.LocalFree.restype = ctypes.c_void_p

    source_buffer = ctypes.create_string_buffer(data)
    source = _DataBlob(len(data), ctypes.cast(source_buffer, ctypes.POINTER(ctypes.c_ubyte)))
    result = _DataBlob()
    flags = 1
    if protect:
        ok = crypt32.CryptProtectData(
            ctypes.byref(source), "FF FactorDB API token", None, None, None,
            flags, ctypes.byref(result)
        )
    else:
        ok = crypt32.CryptUnprotectData(
            ctypes.byref(source), None, None, None, None, flags, ctypes.byref(result)
        )
    if not ok:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        return ctypes.string_at(result.pbData, result.cbData)
    finally:
        kernel32.LocalFree(result.pbData)


def save_token(token: str) -> Path:
    path = token_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    encrypted = dpapi(token.encode("utf-8"), True)
    path.write_text("FFDPAPI1:" + base64.b64encode(encrypted).decode("ascii"), encoding="ascii")
    return path


def load_token() -> str | None:
    token = os.environ.get("FF_FACTORDB_API_TOKEN")
    if token:
        return token.strip()
    path = token_path()
    if not path.is_file():
        return None
    raw = path.read_text(encoding="ascii").strip()
    if not raw.startswith("FFDPAPI1:"):
        raise RuntimeError(
            f"Unsupported token file: {path}. Run the Python login command once "
            "or set FF_FACTORDB_API_TOKEN; the PowerShell token file is separate."
        )
    encrypted = base64.b64decode(raw.removeprefix("FFDPAPI1:"), validate=True)
    return dpapi(encrypted, False).decode("utf-8")


class FactorDbClient:
    def __init__(self, token: str | None = None):
        self.token = load_token() if token is None else token
        self.last_call = 0.0
        self.request_id = 0

    def call(self, method: str, params: dict[str, Any] | None = None, retries: int = 3) -> Any:
        headers = {"Content-Type": "application/json", "User-Agent": USER_AGENT}
        if self.token:
            headers["X-Fdb-User-Token"] = self.token
        for attempt in range(retries):
            delay = REQUEST_INTERVAL - (time.monotonic() - self.last_call)
            if delay > 0:
                time.sleep(delay)
            self.last_call = time.monotonic()
            self.request_id += 1
            body = json.dumps({
                "jsonrpc": "2.0", "id": self.request_id,
                "method": method, "params": params or {},
            }).encode("utf-8")
            request = urllib.request.Request(ENDPOINT, data=body, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(request, timeout=60) as response:
                    payload = json.loads(response.read().decode("utf-8"))
            except urllib.error.HTTPError as exc:
                if exc.code == 429:
                    raise RateLimitError("FactorDB returned HTTP 429; stop and wait before retrying.") from exc
                if 500 <= exc.code < 600 and attempt + 1 < retries:
                    time.sleep(2 ** attempt)
                    continue
                detail = exc.read().decode("utf-8", errors="replace")
                raise FactorDbError(f"FactorDB HTTP {exc.code}: {detail}") from exc
            except (urllib.error.URLError, TimeoutError, http.client.RemoteDisconnected, ConnectionError) as exc:
                if attempt + 1 < retries:
                    time.sleep(2 ** attempt)
                    continue
                raise FactorDbError(f"FactorDB transport error: {exc}") from exc
            if payload.get("error"):
                error = payload["error"]
                raise FactorDbError(f"FactorDB RPC error ({error.get('code')}): {error.get('message')}")
            if "result" not in payload:
                raise FactorDbError(f"FactorDB returned no result for {method}.")
            return payload["result"]
        raise FactorDbError(f"FactorDB request failed: {method}")

    def list_sequences(self, sequence_type: int, limit: int, after: str | None = None) -> dict[str, Any]:
        params: dict[str, Any] = {
            "type": sequence_type, "limit": limit, "end_kind": "open",
            "sort": "composite", "dir": "asc", "all": True,
        }
        if after:
            params["after"] = after
        return self.call("list_sequences", params)

    def sequence_status(self, sequence_type: int, start: str) -> dict[str, Any]:
        return self.call("sequence_status", {"type": sequence_type, "start": wire_target(start)})

    def sequence_view(self, sequence_type: int, start: str) -> dict[str, Any]:
        return self.call("sequence_view", {
            "type": sequence_type, "start": wire_target(start), "part": "last", "extend": False,
        })

    def number_details(self, number: str) -> dict[str, Any]:
        return self.call("get_number", {"target": {"expr": number}, "detail": 0, "decimal": True})

    def report_factors(self, number: str, factors: list[str], credit: bool) -> dict[str, Any]:
        return self.call("report_factors", {
            "target": {"expr": number}, "factors": factors, "credit": credit,
        })


def factor_product_digits(factors: list[dict[str, Any]]) -> int | None:
    """Return the decimal digit count of a term represented by its known factors."""
    if not factors:
        return None

    parsed: list[tuple[str, int, int]] = []
    upper_digits = 0
    exact = True
    for factor in factors:
        base = str(factor.get("base") or "")
        if not base.isdecimal():
            return None
        digits = int(factor.get("digits") or len(base))
        exponent = int(factor.get("exponent") or 1)
        if digits < 1 or len(base) > digits or exponent < 1:
            return None
        exact = exact and len(base) == digits
        upper_digits += digits * exponent
        parsed.append((base, digits, exponent))

    # Exact multiplication avoids rounding when the product is close to a power of ten.
    if exact and upper_digits <= 4000:
        product = 1
        for base, _, exponent in parsed:
            product *= int(base) ** exponent
        return len(str(product))

    # For an abbreviated factor, FactorDB supplies its leading digits and total size.
    log10_value = 0.0
    for base, digits, exponent in parsed:
        prefix = base[:16]
        log10_value += exponent * (digits - len(prefix) + math.log10(int(prefix)))
    return max(1, math.floor(log10_value + 1e-10) + 1)


def factor_leaderboard_points(digits: int) -> float:
    """Points for one factor that has been counted by FactorDB."""
    if digits < 30:
        return 0.0
    if digits <= 60:
        return 2.0 ** ((digits - 30) / 5)
    if digits < 200:
        return 64.0 * 2.0 ** ((digits - 60) / 20)
    return 8192.0


def factor_leaderboard_point_ceiling(parent_digits: int) -> float:
    """Upper bound if a split gives the largest possible smaller prime factor."""
    if parent_digits < 59:
        return 0.0
    smaller_digits = (parent_digits + 1) // 2
    return factor_leaderboard_points(smaller_digits)


def parse_walk_listing(
    response: dict[str, Any], sequence_type: int, min_digits: int, max_digits: int
) -> list[dict[str, Any]]:
    rows = []
    for sequence in response.get("sequences") or []:
        if (sequence.get("end") or {}).get("kind") != "open":
            continue
        sequence_factors = sequence.get("factors") or []
        blockers = []
        for factor in sequence_factors:
            if factor.get("status") != "C":
                continue
            base = str(factor.get("base") or "")
            digits = int(factor["digits"]) if factor.get("digits") is not None else (
                len(base) if base.isdecimal() else 0
            )
            # FactorDB can abbreviate huge bases. Filter by reported size first.
            if digits < min_digits or digits > max_digits:
                continue
            if not base.isdecimal() or len(base) != digits:
                raise ValueError(
                    f"Sequence listing factor digit mismatch for type {sequence_type} "
                    f"(reported={digits}, base_length={len(base)})."
                )
            blockers.append({
                "number": base, "digits": digits,
                "exponent": int(factor.get("exponent", 1)),
                "factor_id": str(factor.get("fid") or ""), "status": "C",
            })
        if not blockers:
            continue

        start = sequence.get("start")
        start_id = sequence.get("start_id")
        start_exp = int(sequence.get("start_exp") or 1)
        if start not in (None, ""):
            start_arg = str(start)
        elif start_id not in (None, ""):
            start_arg = f"#{start_id}^{start_exp}" if start_exp > 1 else f"id:{start_id}"
        else:
            continue
        sizes = [item["digits"] for item in blockers]
        sequence_length = int(sequence["length"]) if sequence.get("length") is not None else None
        sequence_start_digits = start_value_digits(start)
        if sequence_start_digits is None and sequence.get("digits") is not None:
            sequence_start_digits = int(sequence["digits"])
        terminal_digits = factor_product_digits(sequence_factors)
        growth_delta = (
            terminal_digits - sequence_start_digits
            if terminal_digits is not None and sequence_start_digits is not None else None
        )
        growth_per_term = (
            growth_delta / (sequence_length - 1)
            if growth_delta is not None and sequence_length is not None and sequence_length > 1
            else None
        )
        rows.append({
            "sequence_type": sequence_type,
            "sequence_start": str(start if start not in (None, "") else start_id),
            "sequence_start_arg": start_arg,
            "sequence_start_id": str(start_id or ""),
            "sequence_start_exponent": start_exp,
            "sequence_start_digits": sequence_start_digits,
            "sequence_length": sequence_length,
            "terminal_digits": terminal_digits,
            "growth_delta_digits": growth_delta,
            "growth_per_term": growth_per_term,
            "sequence_tracked": bool(sequence.get("tracked", False)),
            "last_id": str(sequence.get("last_id") or ""),
            "last_exponent": int(sequence.get("last_exp") or 1),
            "c_factor_count": len(blockers),
            "min_c_digits": min(sizes),
            "max_c_digits": max(sizes),
            "creditable_blocker_count": sum(item["digits"] >= 59 for item in blockers),
            "credit_point_ceiling": factor_leaderboard_point_ceiling(max(sizes)),
            "blockers": blockers,
        })
    return rows


def start_value_digits(value: Any) -> int | None:
    text = str(value or "").strip()
    if not text.isascii() or not text.isdigit():
        return None
    return len(text.lstrip("0") or "0")


def rank_candidates(candidates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    counts: dict[int, int] = {}
    limited: dict[int, bool] = {}
    for row in candidates:
        kind = int(row["sequence_type"])
        counts[kind] = counts.get(kind, 0) + 1
        limited[kind] = limited.get(kind, False) or bool(row.get("type_count_is_lower_bound"))
    ranked = []
    for row in candidates:
        item = dict(row)
        kind = int(item["sequence_type"])
        item["type_sequence_count"] = counts[kind]
        item["type_count_is_lower_bound"] = limited[kind]
        item["start_digits"] = start_value_digits(item.get("sequence_start"))
        ranked.append(item)
    ranked.sort(key=lambda row: (
        int(row["min_c_digits"]), bool(row["type_count_is_lower_bound"]),
        int(row["type_sequence_count"]), int(row["sequence_type"]),
        int(row.get("sequence_length") or 0),
    ))
    return ranked


def rank_candidates_by_start_digits(candidates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    ranked = rank_candidates(candidates)
    ranked.sort(key=lambda row: (
        row["start_digits"] if row["start_digits"] is not None else 10**9,
        int(row["sequence_start"]) if row["start_digits"] is not None else 0,
        int(row["min_c_digits"]),
        bool(row["type_count_is_lower_bound"]),
        int(row["type_sequence_count"]),
        int(row["sequence_type"]),
        int(row.get("sequence_length") or 0),
    ))
    return ranked


def rank_candidates_by_growth(candidates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Prefer a small current terminal N, then a low average digit growth per term."""
    ranked = rank_candidates(candidates)
    for row in ranked:
        start_digits = row.get("sequence_start_digits")
        if start_digits is None:
            start_digits = row.get("start_digits")
        terminal_digits = row.get("terminal_digits")
        length = row.get("sequence_length")
        if row.get("growth_per_term") is None and (
            start_digits is not None and terminal_digits is not None
            and length is not None and int(length) > 1
        ):
            row["growth_delta_digits"] = int(terminal_digits) - int(start_digits)
            row["growth_per_term"] = row["growth_delta_digits"] / (int(length) - 1)
    ranked.sort(key=lambda row: (
        int(row["terminal_digits"]) if row.get("terminal_digits") is not None else 10**9,
        float(row["growth_per_term"]) if row.get("growth_per_term") is not None else float("inf"),
        int(row.get("min_c_digits") or 10**9),
        bool(row["type_count_is_lower_bound"]),
        int(row["type_sequence_count"]),
        int(row["sequence_type"]),
        -int(row.get("sequence_length") or 0),
    ))
    return ranked


def discover_candidates(
    client: FactorDbClient, max_sequence_type: int, min_digits: int,
    max_digits: int, page_size: int, max_pages: int,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    candidates: list[dict[str, Any]] = []
    type_stats = []
    unsupported = []
    limited_by_rate = False
    error_text = None
    last_type = 0
    started = time.monotonic()

    for kind in range(1, max_sequence_type + 1):
        last_type = kind
        after = None
        kind_rows = []
        has_more = False
        pages = 0
        while pages < max_pages:
            try:
                response = client.list_sequences(kind, page_size, after)
            except RateLimitError as exc:
                limited_by_rate, error_text = True, str(exc)
                break
            except FactorDbError as exc:
                message = str(exc).lower()
                if "unknown sequence type" in message or "unsupported sequence type" in message:
                    unsupported.append(kind)
                    break
                raise
            sequences = response.get("sequences") or []
            if not sequences:
                has_more = False
                break
            kind_rows.extend(parse_walk_listing(response, kind, min_digits, max_digits))
            pages += 1
            after = response.get("next")
            has_more = bool(after)
            if not has_more:
                break

        if kind_rows:
            for row in kind_rows:
                row["type_count_is_lower_bound"] = has_more
            type_stats.append({
                "type": kind, "sequences_with_C": len(kind_rows),
                "pages_read": pages, "count_is_lower_bound": has_more,
            })
            candidates.extend(kind_rows)

        if kind % 5 == 0 or kind == max_sequence_type:
            elapsed = time.monotonic() - started
            print(f"  [{kind:3}/{max_sequence_type}] candidates={len(candidates)}; "
                  f"type {kind} C-sequences={len(kind_rows)}; elapsed={elapsed:.0f}s", flush=True)
        if limited_by_rate:
            break

    ranked = rank_candidates(candidates)
    metadata = {
        "schema_version": 1,
        "source": "FactorDB list_sequences all=true sort=composite",
        "fetched_at": datetime.now(timezone.utc).isoformat(),
        "filters": {
            "type_min": 1, "type_max": max_sequence_type,
            "min_C_digits": min_digits, "max_C_digits": max_digits,
            "page_size": page_size, "max_pages_per_type": max_pages,
        },
        "scan": {
            "scan_complete": not limited_by_rate, "rate_limited": limited_by_rate,
            "scan_error": error_text, "types_scanned_through": last_type,
            "unsupported_type_ids": unsupported, "types_with_walkable_sequences": len(type_stats),
            "walkable_sequence_count": len(ranked),
            "elapsed_seconds": round(time.monotonic() - started, 2),
            "type_statistics": type_stats,
        },
        "candidates": ranked,
    }
    return ranked, metadata


def save_discovery(
    candidates: list[dict[str, Any]], metadata: dict[str, Any], output_dir: Path
) -> tuple[Path, Path]:
    output_dir.mkdir(parents=True, exist_ok=True)
    tag = stamp()
    json_path = output_dir / f"walk-candidates-{tag}.json"
    csv_path = output_dir / f"walk-candidates-{tag}.csv"
    json_path.write_text(json.dumps(metadata, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    columns = [
        "candidate_index", "sequence_type", "sequence_start", "start_digits",
        "sequence_start_digits", "sequence_start_arg", "sequence_length",
        "terminal_digits", "growth_delta_digits", "growth_per_term",
        "sequence_tracked", "type_sequence_count", "type_count_is_lower_bound",
        "c_factor_count", "min_c_digits", "max_c_digits", "blocking_C",
    ]
    with csv_path.open("w", newline="", encoding="utf-8-sig") as stream:
        writer = __import__("csv").DictWriter(stream, fieldnames=columns, extrasaction="ignore")
        writer.writeheader()
        for i, candidate in enumerate(candidates, 1):
            summary = "; ".join(
                f'{x["digits"]}d:{preview(x["number"])}'
                for x in sorted(candidate["blockers"], key=lambda x: (x["digits"], x["number"]))
            )
            writer.writerow({**candidate, "candidate_index": i, "blocking_C": summary})
    return csv_path, json_path


def load_discovery(
    path: Path, expected_filters: dict[str, Any]
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Load a complete discovery snapshot and verify its scan filters."""
    path = path.expanduser().resolve()
    try:
        metadata = json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"Cannot read discovery snapshot {path}: {exc}") from exc
    if not isinstance(metadata, dict):
        raise ValueError(f"Invalid discovery snapshot (expected an object): {path}")
    scan = metadata.get("scan")
    if not isinstance(scan, dict) or scan.get("scan_complete") is not True:
        raise ValueError(
            f"Discovery snapshot is incomplete or lacks scan metadata: {path}"
        )
    filters = metadata.get("filters")
    if not isinstance(filters, dict):
        raise ValueError(f"Discovery snapshot has no filters metadata: {path}")
    for key, expected in expected_filters.items():
        actual = filters.get(key)
        if actual != expected:
            raise ValueError(
                f"Discovery snapshot filter mismatch for {key}: "
                f"snapshot={actual!r}, hunt={expected!r}. "
                "Use a snapshot created with the same hunt scan settings."
            )
    candidates = metadata.get("candidates")
    if not isinstance(candidates, list):
        raise ValueError(f"Discovery snapshot has no candidates array: {path}")
    for index, row in enumerate(candidates, 1):
        if not isinstance(row, dict) or not {
            "sequence_type", "sequence_start_arg", "blockers", "min_c_digits"
        }.issubset(row):
            raise ValueError(f"Invalid candidate #{index} in discovery snapshot: {path}")
        if not isinstance(row["blockers"], list):
            raise ValueError(f"Invalid blockers for candidate #{index}: {path}")
    return candidates, metadata


def print_candidates(candidates: list[dict[str, Any]], limit: int) -> None:
    print("\n #   Type    EndN  Growth/term  Start              Len Track  MinC  MaxPts  C sizes")
    for i, row in enumerate(candidates[:limit], 1):
        sizes = ",".join(str(x["digits"]) for x in sorted(row["blockers"], key=lambda x: x["digits"]))
        terminal = str(row.get("terminal_digits") or "?")
        growth = row.get("growth_per_term")
        growth_text = f"{float(growth):.3f}" if growth is not None else "?"
        max_points = float(row.get("credit_point_ceiling") or 0.0)
        print(f"{i:3} {row['sequence_type']:5} {terminal:>7} {growth_text:>12} "
              f"{row['sequence_start'][:18]:>18} {str(row.get('sequence_length') or ''):>5} "
              f"{str(row['sequence_tracked']):>5} {row['min_c_digits']:5} "
              f"{max_points:7.1f}  {sizes}")


def latest_terms(view: dict[str, Any]) -> list[dict[str, Any]]:
    data = view.get("get") or view
    return [term for term in (data.get("terms") or []) if isinstance(term, dict)]


def frontier_has_c(view: dict[str, Any]) -> bool:
    terms = latest_terms(view)
    if not terms:
        return False
    return any(
        factor.get("status") == "C"
        for factor in (terms[-1].get("factors") or [])
    )


def extract_frontier_blockers(view: dict[str, Any], min_digits: int, max_digits: int) -> list[dict[str, Any]]:
    terms = latest_terms(view)
    if not terms:
        return []
    blockers = []
    for factor in terms[-1].get("factors") or []:
        if factor.get("status") != "C":
            continue
        base = str(factor.get("base") or "")
        digits = int(factor.get("digits") or (len(base) if base.isdecimal() else 0))
        if digits < min_digits or digits > max_digits:
            continue
        if not base.isdecimal() or len(base) != digits:
            raise ValueError("The current sequence view contains an abbreviated C factor in the requested digit range.")
        blockers.append({
            "number": base, "digits": digits, "exponent": int(factor.get("exponent", 1)),
            "factor_id": str(factor.get("fid") or ""),
        })
    # Smallest first is intentional: the primary goal is to clear the frontier
    # and advance the sequence; larger C targets still earn credit when eligible.
    return sorted(blockers, key=lambda row: (row["digits"], row["number"]))


def validate_factor_list(number: str, factors: list[str]) -> str:
    remaining = int(number)
    if not factors:
        raise ValueError("YAFU returned no nontrivial factors.")
    first_factor = True
    for text in factors:
        if not text.isdecimal():
            raise ValueError(f"YAFU returned a non-decimal factor: {text!r}")
        factor = int(text)
        if factor <= 1 or factor > remaining or (first_factor and factor == remaining):
            raise ValueError(f"YAFU factor is not nontrivial: {text}")
        if remaining % factor:
            raise ValueError(f"YAFU factor does not divide the remaining cofactor: {text}")
        remaining //= factor
        first_factor = False
    return str(remaining)


def parse_yafu_output(path: Path, number: str) -> tuple[list[str], str] | None:
    if not path.is_file():
        return None
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = [part.strip() for part in line.strip().split("/")]
        if len(parts) >= 2 and parts[0] == number:
            factors: list[str] = []
            for token in parts[1:]:
                base, separator, exponent_text = token.partition("^")
                if not base.isdecimal():
                    raise ValueError(
                        f"Malformed YAFU factor-output row for {preview(number)}: {line.strip()!r}"
                    )
                if separator:
                    if not exponent_text.isdecimal() or "^" in exponent_text:
                        raise ValueError(
                            f"Malformed YAFU factor exponent for {preview(number)}: {line.strip()!r}"
                        )
                    exponent = int(exponent_text)
                    # Since every factor is >= 2, its multiplicity cannot exceed
                    # the bit length of the input. This also prevents pathological expansion.
                    if exponent < 1 or exponent > int(number).bit_length():
                        raise ValueError(
                            f"Invalid YAFU factor multiplicity in row: {line.strip()!r}"
                        )
                else:
                    exponent = 1
                factors.extend([base] * exponent)
            return factors, validate_factor_list(number, factors)
    return None


def run_yafu(
    number: str, repo_root: Path, results_root: Path, threads: int,
    xover_digits: int, nfs_seconds: int, max_seconds: int,
) -> dict[str, Any]:
    yafu = Path(os.environ.get("FF_YAFU_EXE", repo_root / "tools" / "yafu" / "yafu-windows-avx2.exe"))
    gnfs = Path(os.environ.get("FF_GNFS_DIR", repo_root / "tools" / "yafu" / "gnfs"))
    ini = Path(os.environ.get("FF_YAFU_INI", repo_root / "yafu.ini"))
    for path in (yafu, gnfs / "gnfs-lasieve4I11e.exe", ini):
        if not path.exists():
            raise FileNotFoundError(f"Required YAFU/GNFS file not found: {path}")

    work = results_root / "factorization" / f"{len(number)}d-{number[:16]}" / stamp()
    work.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ini, work / "yafu.ini")
    stdout_path, stderr_path = work / "stdout.log", work / "stderr.log"
    factor_path, log_path = work / "factors.txt", work / "yafu.log"
    args = [
        str(yafu), f"factor({number})", "-threads", str(threads),
        "-ggnfs_dir", str(gnfs).rstrip("\\/") + "/", "-ggnfsT", str(nfs_seconds),
        "-logfile", str(log_path), "-session", "session.log",
        "-of", str(factor_path), "-ou", str(work / "unfactored.txt"),
        "-no_expr", "-xover", str(xover_digits), "-gnfs", "-v",
    ]
    (work / "job.json").write_text(json.dumps({
        "digits": len(number), "threads": threads, "xover_digits": xover_digits,
        "nfs_runtime_seconds": nfs_seconds, "max_runtime_seconds": max_seconds,
        "arguments": args[1:], "started_at": datetime.now(timezone.utc).isoformat(),
    }, indent=2), encoding="utf-8")

    started = time.monotonic()
    completed_normally = False
    exit_code = None
    try:
        result = subprocess.run(
            args, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace",
            timeout=max_seconds, check=False,
        )
        stdout_path.write_text(result.stdout, encoding="utf-8")
        stderr_path.write_text(result.stderr, encoding="utf-8")
        completed_normally, exit_code = True, result.returncode
    except subprocess.TimeoutExpired as exc:
        stdout = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        stderr = exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        stdout_path.write_text(stdout, encoding="utf-8")
        stderr_path.write_text(stderr, encoding="utf-8")

    parsed = parse_yafu_output(factor_path, number)
    return {
        "factors": parsed[0] if parsed else None,
        "remaining_cofactor": parsed[1] if parsed else None,
        "completed_normally": completed_normally, "exit_code": exit_code,
        "elapsed_seconds": round(time.monotonic() - started, 3),
        "work_directory": str(work), "stdout": str(stdout_path),
        "stderr": str(stderr_path), "factor_output": str(factor_path), "yafu_log": str(log_path),
    }


def get_length(status: dict[str, Any], view: dict[str, Any]) -> int:
    data = view.get("get") or view
    value = status.get("length", data.get("length"))
    return int(value) if value is not None else len(latest_terms(view))


def save_attempt(results_root: Path, data: dict[str, Any]) -> None:
    directory = results_root / "attempts"
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"attempt-{stamp()}-{data['digits']}d.json"
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # Keep YAFU artifacts only when its process was interrupted or timed out.
    yafu = data.get("yafu")
    if isinstance(yafu, dict) and yafu.get("completed_normally") is True:
        factorization_root = (results_root / "factorization").resolve()
        work_text = yafu.get("work_directory")
        work = Path(work_text).resolve() if work_text else None
        try:
            if work is not None and work.exists():
                if not work.is_relative_to(factorization_root) or work == factorization_root:
                    raise ValueError(f"Refusing to remove work directory outside factorization/: {work}")
                shutil.rmtree(work)
                parent = work.parent
                while parent != factorization_root and parent.is_relative_to(factorization_root):
                    try:
                        parent.rmdir()
                    except OSError:
                        break
                    parent = parent.parent
            yafu["artifacts_retained"] = False
            for key in ("work_directory", "stdout", "stderr", "factor_output", "yafu_log"):
                yafu.pop(key, None)
        except (OSError, ValueError) as exc:
            yafu["artifacts_retained"] = True
            yafu["cleanup_error"] = str(exc)
        path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Attempt record: {path}")


def prune_discovery_snapshots(directory: Path, keep: int = 1, apply: bool = True) -> list[Path]:
    """Remove old candidate CSV/JSON pairs, retaining the newest JSON snapshots."""
    if keep < 0:
        raise ValueError("keep must be non-negative")
    if not directory.is_dir():
        return []
    snapshots = sorted(
        directory.glob("walk-candidates-*.json"),
        key=lambda item: item.stat().st_mtime,
        reverse=True,
    )
    retained = {item.stem for item in snapshots[:keep]}
    obsolete = [
        item for pattern in ("walk-candidates-*.json", "walk-candidates-*.csv")
        for item in directory.glob(pattern)
        if item.stem not in retained
    ]
    if apply:
        for item in obsolete:
            item.unlink(missing_ok=True)
    return obsolete


def directory_size(path: Path) -> int:
    if path.is_file():
        return path.stat().st_size
    if not path.is_dir():
        return 0
    total = 0
    for item in path.rglob("*"):
        try:
            if item.is_file():
                total += item.stat().st_size
        except OSError:
            continue
    return total


def cleanup_results(
    results_root: Path, keep_discovery_snapshots: int = 1, apply: bool = False
) -> dict[str, Any]:
    """Plan or apply cleanup while preserving interrupted and unrecorded YAFU jobs."""
    results_root = results_root.expanduser().resolve()
    factorization_root = results_root / "factorization"
    attempts_root = results_root / "attempts"
    completed_work: set[Path] = set()
    preserved_incomplete = 0

    if attempts_root.is_dir():
        for record_path in attempts_root.glob("attempt-*.json"):
            try:
                record = json.loads(record_path.read_text(encoding="utf-8-sig"))
            except (OSError, json.JSONDecodeError):
                continue
            yafu = record.get("yafu") if isinstance(record, dict) else None
            if not isinstance(yafu, dict):
                continue
            work_text = yafu.get("work_directory")
            if not work_text:
                continue
            work = Path(work_text).expanduser().resolve()
            if not work.is_relative_to(factorization_root) or work == factorization_root:
                continue
            if yafu.get("completed_normally") is True:
                completed_work.add(work)
            else:
                preserved_incomplete += 1

    work_to_remove = sorted(
        (work for work in completed_work if work.exists()),
        key=lambda item: str(item),
    )
    discovery_dir = results_root / "walk-discovery"
    old_snapshots = prune_discovery_snapshots(
        discovery_dir, keep=keep_discovery_snapshots, apply=False
    )
    work_bytes = sum(directory_size(work) for work in work_to_remove)
    snapshot_bytes = sum(directory_size(item) for item in old_snapshots)

    if apply:
        for work in work_to_remove:
            shutil.rmtree(work)
            parent = work.parent
            while parent != factorization_root and parent.is_relative_to(factorization_root):
                try:
                    parent.rmdir()
                except OSError:
                    break
                parent = parent.parent
        prune_discovery_snapshots(
            discovery_dir, keep=keep_discovery_snapshots, apply=True
        )

    return {
        "work_directories": len(work_to_remove),
        "work_bytes": work_bytes,
        "snapshots": len(old_snapshots),
        "snapshot_bytes": snapshot_bytes,
        "preserved_incomplete": preserved_incomplete,
        "applied": apply,
    }


def cmd_cleanup(args: argparse.Namespace) -> int:
    root = Path(__file__).resolve().parents[2]
    results_root = (
        Path(args.results_dir).expanduser()
        if args.results_dir else root / "results" / "sequence-frontier-python"
    )
    result = cleanup_results(
        results_root, args.keep_discovery_snapshots, apply=args.apply
    )
    action = "Removed" if args.apply else "Would remove"
    print(
        f"{action}: {result['work_directories']} completed YAFU work directories "
        f"({result['work_bytes'] / (1024 ** 2):.1f} MiB), "
        f"{result['snapshots']} old discovery files "
        f"({result['snapshot_bytes'] / (1024 ** 2):.1f} MiB)."
    )
    print(
        f"Preserved interrupted/unrecorded YAFU jobs; "
        f"attempt records with incomplete YAFU runs={result['preserved_incomplete']}."
    )
    if not args.apply:
        print("Dry run only. Add --apply to delete the listed data.")
    return 0


def walk_sequence(
    client: FactorDbClient, sequence_type: int, start: str, repo_root: Path,
    results_root: Path, min_digits: int, max_digits: int, threads: int,
    xover_digits: int, nfs_seconds: int, max_seconds: int, max_terms: int,
    max_attempts: int, submit: bool, credit: bool, extend_untracked: bool,
    poll_seconds: float, wait_seconds: int, skip_numbers: set[str] | None = None,
    yield_on_stalled_factorization: bool = False,
) -> set[str]:
    status = client.sequence_status(sequence_type, start)
    view = client.sequence_view(sequence_type, start)
    current_length = get_length(status, view)
    tracked = bool(status.get("tracked", (view.get("get") or {}).get("tracked", False)))
    initial_length = current_length
    attempts = 0
    seen: set[str] = set()
    attempted_numbers: set[str] = set()
    skip_numbers = skip_numbers or set()
    print(f"Walking type={sequence_type}, start={start}, length={current_length}, tracked={tracked}")

    while max_attempts <= 0 or attempts < max_attempts:
        status = client.sequence_status(sequence_type, start)
        view = client.sequence_view(sequence_type, start)
        current_length = get_length(status, view)
        if max_terms > 0 and current_length - initial_length >= max_terms:
            break
        blockers = extract_frontier_blockers(view, min_digits, max_digits)
        eligible_blockers = [
            item for item in blockers
            if item["number"] not in skip_numbers and item["number"] not in seen
        ]
        if blockers and not eligible_blockers:
            print("All current blockers were already attempted or are in cooldown; yielding this sequence.")
            break
        if not blockers and frontier_has_c(view):
            factors = (latest_terms(view)[-1].get("factors") or [])
            sizes = [str(factor.get("digits", "?")) for factor in factors if factor.get("status") == "C"]
            print(
                "The frontier still has C factor(s), but none are inside the configured "
                f"{min_digits}..{max_digits}-digit window (reported sizes: {', '.join(sizes)}). "
                "Stopping without extending the sequence."
            )
            break
        if eligible_blockers:
            blocker = eligible_blockers[0]
            number = blocker["number"]
            if number in seen:
                continue
            current = client.number_details(number)
            if current.get("status") != "C":
                seen.add(number)
                continue

            attempts += 1
            seen.add(number)
            attempted_numbers.add(number)
            print(f"\n[{attempts}] YAFU: {len(number)}-digit C factor {preview(number)}")
            yafu = run_yafu(
                number, repo_root, results_root, threads, xover_digits, nfs_seconds, max_seconds
            )
            record = {
                "sequence_type": sequence_type, "sequence_start": start,
                "digits": len(number), "number_preview": preview(number),
                "credit_point_ceiling": factor_leaderboard_point_ceiling(len(number)),
                "max_smaller_prime_digits": (len(number) + 1) // 2,
                "yafu": yafu, "submitted": False,
                "created_at": datetime.now(timezone.utc).isoformat(),
            }
            factors = yafu["factors"]
            if (
                not yafu["completed_normally"]
                and yafu["remaining_cofactor"] not in (None, "1")
            ):
                attempted_numbers.add(yafu["remaining_cofactor"])
            if not factors:
                record["state"] = "no-factor-output" if yafu["completed_normally"] else "runtime-limit"
                save_attempt(results_root, record)
                print("No verified factor output; this factorization is stalled.")
                if yield_on_stalled_factorization:
                    print("Yielding this sequence so hunt can try another one.")
                    break
                continue
            record["factors"] = factors
            record["remaining_cofactor"] = yafu["remaining_cofactor"]
            print(f"Locally verified {len(factors)} factor(s); residual={len(yafu['remaining_cofactor'])} digits.")
            if not submit:
                record["state"] = "dry-run-factorization-verified"
                save_attempt(results_root, record)
                print("Dry run: no FactorDB write. Use --submit to report factors.")
                break
            latest = client.number_details(number)
            if latest.get("status") in {"C", "CF", "U"}:
                report = client.report_factors(number, factors, credit)
                record["factor_report"] = report
                record["submitted"] = True
                record["state"] = "submitted"
                print(f"FactorDB status: {report.get('status', '<not returned>')}")
                print(f"Credited response: {report.get('credited', '<not returned>')}")
            else:
                record["state"] = "skipped-status-changed"
                record["current_status"] = latest.get("status")
                print(f"Submission skipped: FactorDB status changed to {latest.get('status')!r}.")
            save_attempt(results_root, record)
            time.sleep(1.0)
            if yield_on_stalled_factorization and not yafu["completed_normally"]:
                print("YAFU reached its runtime limit; yielding this sequence after reporting available factors.")
                break
            continue

        old_length = current_length
        status = client.sequence_status(sequence_type, start)
        view = client.sequence_view(sequence_type, start)
        new_length = get_length(status, view)
        if new_length > old_length:
            current_length = new_length
            if max_terms > 0 and current_length - initial_length >= max_terms:
                break
            continue

        if tracked:
            deadline = time.monotonic() + wait_seconds
            print(f"No C blocker remains; waiting up to {wait_seconds}s for the tracked sequence.")
            while time.monotonic() < deadline:
                time.sleep(poll_seconds)
                status = client.sequence_status(sequence_type, start)
                view = client.sequence_view(sequence_type, start)
                new_length = get_length(status, view)
                if new_length > old_length:
                    current_length = new_length
                    break
            if current_length == old_length:
                print("No new term appeared during the wait window.")
                break
            if max_terms > 0 and current_length - initial_length >= max_terms:
                break
            continue

        if extend_untracked and status.get("can_extend", False):
            client.call("extend_sequence", {
                "type": sequence_type, "start": wire_target(start), "steps": 1,
            })
            view = client.sequence_view(sequence_type, start)
            current_length = get_length(client.sequence_status(sequence_type, start), view)
            if current_length <= old_length:
                print("Explicit extension did not append a term; stopping.")
                break
            if max_terms > 0 and current_length - initial_length >= max_terms:
                break
            continue

        print("Sequence is untracked; leaving it unchanged.")
        break

    print(f"\nWalk finished: attempts={attempts}, sequence length={current_length}.")
    return attempted_numbers


def print_account_leaderboard(client: FactorDbClient, contribution_limit: int = 1000) -> None:
    """Display counted-factor counts/points separately from submitted credits."""
    identity = client.call("whoami", {"session": client.token or ""})
    if not identity.get("found") or identity.get("uid") is None:
        raise FactorDbError("FactorDB whoami did not identify the saved API token.")

    uid = int(identity["uid"])
    label = identity.get("fullname") or identity.get("login") or str(uid)
    print(f"FactorDB account: {label} (uid={uid})")
    try:
        account = client.call("factor_account", {"uid": uid})
    except FactorDbError as exc:
        print(f"Factor leaderboard: no counted factors yet, or account summary unavailable ({exc}).")
    else:
        all_time = account.get("all") or {}
        counts = [int(x) for x in all_time.get("n", [])]
        points = [float(x) for x in all_time.get("p", [])]
        bands = ("P30-39", "P40-49", "P50-59", "P60-79", "P80+")
        print(
            f"All-time factor leaderboard: rank={all_time.get('rank', '?')}, "
            f"counts={sum(counts)}, points={sum(points):.1f}, "
            f"largest={all_time.get('largest', '?')} digits"
        )
        for i, band in enumerate(bands):
            n = counts[i] if i < len(counts) else 0
            p = points[i] if i < len(points) else 0.0
            print(f"  {band:7} count={n:5} points={p:10.1f}")
        recent = account.get("recent")
        if isinstance(recent, dict):
            recent_n = sum(int(x) for x in recent.get("n", []))
            recent_p = sum(float(x) for x in recent.get("p", []))
            print(
                f"Last 4 weeks: rank={recent.get('rank', '?')}, "
                f"counts={recent_n}, points={recent_p:.1f}"
            )
        print(f"Leaderboard snapshot: {account.get('built', '?')}")

    ledger = client.call(
        "contributions",
        {"limit": max(1, min(int(contribution_limit), 1000))}
    )
    rows = ledger.get("rows") or []
    counted = sum(row.get("counted") is True for row in rows)
    excluded = sum(row.get("counted") is False for row in rows)
    pending = sum(row.get("counted") is None for row in rows)
    print(
        f"Credit ledger: total={ledger.get('total', '?')}, loaded={len(rows)}, "
        f"counted={counted}, pending={pending}, excluded={excluded}"
    )


def cmd_leaderboard(args: argparse.Namespace) -> int:
    client = FactorDbClient()
    if not client.token:
        raise FactorDbError("No FactorDB token is loaded. Run the login command first.")
    print_account_leaderboard(client, args.contribution_limit)
    return 0


def cmd_hunt(args: argparse.Namespace) -> int:
    """Continuously prioritize sequence growth while requesting factor credits."""
    if not args.submit or not args.credit:
        raise ValueError("hunt requires both --submit and --credit.")
    client = FactorDbClient()
    if not client.token:
        raise FactorDbError("No FactorDB token is loaded. Run the login command first.")

    snapshot_path = (
        Path(args.reuse_discovery).expanduser().resolve()
        if args.reuse_discovery else None
    )
    if args.no_refresh and snapshot_path is None:
        raise ValueError("--no-refresh requires --reuse-discovery PATH.")
    snapshot_candidates = None
    snapshot_metadata = None
    if snapshot_path is not None:
        expected_filters = {
            "type_min": 1,
            "type_max": args.max_sequence_type,
            "min_C_digits": args.min_factor_digits,
            "max_C_digits": args.max_factor_digits,
            "page_size": args.page_size,
            "max_pages_per_type": args.max_pages_per_type,
        }
        snapshot_candidates, snapshot_metadata = load_discovery(
            snapshot_path, expected_filters
        )
        print(
            f"Loaded {len(snapshot_candidates)} candidates from saved discovery: "
            f"{snapshot_path}"
        )
        if args.no_refresh:
            print("Periodic discovery refresh is disabled; live sequence checks remain enabled.")

    print_account_leaderboard(client, 1000)

    root = Path(__file__).resolve().parents[2]
    results_root = root / "results" / "sequence-frontier-python"
    output = Path(args.output_dir) if args.output_dir else results_root / "walk-discovery"
    last_attempted: dict[str, float] = {}
    skip_sequences = {parse_sequence_skip(value) for value in args.skip_sequence}
    cycle = 0

    try:
        while True:
            cycle += 1
            use_snapshot = (
                snapshot_candidates is not None
                and (cycle == 1 or args.no_refresh)
            )
            if use_snapshot:
                candidates = [dict(row) for row in snapshot_candidates]
                metadata = dict(snapshot_metadata)
                print(
                    f"\n=== HUNT CYCLE {cycle}: reusing saved discovery "
                    f"({len(candidates)} candidates) ===",
                    flush=True,
                )
            else:
                print(f"\n=== HUNT CYCLE {cycle}: refreshing FactorDB sequences ===", flush=True)
                try:
                    candidates, metadata = discover_candidates(
                        client, args.max_sequence_type, args.min_factor_digits,
                        args.max_factor_digits, args.page_size, args.max_pages_per_type,
                    )
                except (FactorDbError, OSError) as exc:
                    print(f"Discovery transport/API error: {exc}", flush=True)
                    print(f"Retrying discovery in {args.rate_limit_wait_seconds}s.", flush=True)
                    time.sleep(args.rate_limit_wait_seconds)
                    continue

                if metadata["scan"]["rate_limited"]:
                    print("FactorDB rate limit reached; no candidates from this partial scan will be walked.")
                    print(f"Waiting {args.rate_limit_wait_seconds}s before a fresh scan.", flush=True)
                    time.sleep(args.rate_limit_wait_seconds)
                    continue

            if not args.extend_untracked:
                before = len(candidates)
                candidates = [row for row in candidates if row.get("sequence_tracked")]
                print(f"Tracked-only filter: {len(candidates)} of {before} candidates.")
            if skip_sequences:
                before = len(candidates)
                candidates = [
                    row for row in candidates
                    if (
                        int(row["sequence_type"]),
                        str(row["sequence_start_arg"]),
                    ) not in skip_sequences
                ]
                print(
                    f"Explicit sequence skips: removed {before - len(candidates)} "
                    f"candidate(s); remaining={len(candidates)}."
                )
            ranked = rank_candidates_by_growth(candidates)
            metadata["ranking"] = "sequence-first: terminal-digits, average-growth-per-term; yield after a verified factor output or stalled factorization"

            if use_snapshot:
                print(f"Candidates: {len(ranked)}; source={snapshot_path.name}")
            else:
                csv_path, json_path = save_discovery(ranked, metadata, output)
                removed = prune_discovery_snapshots(
                    output, keep=args.keep_discovery_snapshots, apply=True
                )
                print(f"Candidates: {len(ranked)}; saved {csv_path.name} and {json_path.name}")
                if removed:
                    print(f"Pruned {len(removed)} older discovery snapshot file(s).")
            print_candidates(ranked, args.max_shown_candidates)

            processed = 0
            skipped = 0
            for row in ranked:
                now = time.monotonic()
                cooldown = {
                    number for number, timestamp in last_attempted.items()
                    if now - timestamp < args.failed_cooldown_seconds
                }
                blockers = [item["number"] for item in row.get("blockers", [])]
                if not any(number not in cooldown for number in blockers):
                    skipped += 1
                    continue
                if args.max_candidates_per_cycle > 0 and processed >= args.max_candidates_per_cycle:
                    break

                sequence_type = int(row["sequence_type"])
                start = str(row["sequence_start_arg"])
                print(
                    f"\n[HUNT {processed + 1}] type={sequence_type}, start={start}, "
                    f"N={row.get('terminal_digits', '?')} digits, "
                    f"growth={row.get('growth_per_term', '?')} digits/term",
                    flush=True,
                )
                try:
                    attempted = walk_sequence(
                        client, sequence_type, start, root, results_root,
                        args.min_factor_digits, args.max_factor_digits, args.threads,
                        args.xover_digits, args.nfs_runtime_seconds, args.max_runtime_seconds,
                        0, 0, True, True,
                        args.extend_untracked, args.poll_seconds, args.wait_for_next_seconds,
                        skip_numbers=cooldown, yield_on_stalled_factorization=True,
                    )
                except (FactorDbError, OSError, ValueError, RuntimeError) as exc:
                    print(f"Sequence walk error: {exc}", flush=True)
                    if isinstance(exc, RateLimitError):
                        print(f"Rate-limited; pausing for {args.rate_limit_wait_seconds}s.", flush=True)
                        time.sleep(args.rate_limit_wait_seconds)
                        break
                    continue

                attempted_at = time.monotonic()
                for number in attempted:
                    last_attempted[number] = attempted_at
                processed += 1

            print(
                f"Cycle {cycle} finished: walked={processed}, skipped_in_cooldown={skipped}, "
                f"next_refresh={args.refresh_seconds}s.",
                flush=True,
            )
            try:
                print_account_leaderboard(client, 1000)
            except FactorDbError as exc:
                print(f"Leaderboard refresh failed: {exc}", flush=True)
            if args.max_cycles > 0 and cycle >= args.max_cycles:
                return 0
            time.sleep(args.refresh_seconds)
    except KeyboardInterrupt:
        print("\nHunt interrupted by Ctrl+C; all completed attempt records were preserved.")
        return 130


def cmd_login(_: argparse.Namespace) -> int:
    user = input("FactorDB username: ").strip()
    password = getpass.getpass("FactorDB password: ")
    result = FactorDbClient(token="").call("login", {"user": user, "pass": password})
    if not result.get("ok") or not result.get("token"):
        raise FactorDbError(f"FactorDB login failed: {result.get('error', result)}")
    print(f"Token saved: {save_token(str(result['token']))}")
    return 0


def add_walk_args(
    parser: argparse.ArgumentParser, include_limits: bool = True,
    min_factor_digits: int = 30,
) -> None:
    parser.add_argument("--min-factor-digits", type=int, default=min_factor_digits)
    parser.add_argument("--max-factor-digits", type=int, default=200)
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--xover-digits", type=int, default=89)
    parser.add_argument("--nfs-runtime-seconds", type=int, default=900)
    parser.add_argument("--max-runtime-seconds", type=int, default=1800)
    if include_limits:
        parser.add_argument("--max-terms", type=int, default=10)
        parser.add_argument("--max-factor-attempts", type=int, default=100)
    parser.add_argument("--poll-seconds", type=float, default=3.0)
    parser.add_argument("--wait-for-next-seconds", type=int, default=180)
    parser.add_argument("--submit", action="store_true", help="report verified factors to FactorDB")
    parser.add_argument("--credit", action="store_true", help="request factor credit; requires --submit")
    parser.add_argument("--extend-untracked", action="store_true")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="FactorDB sequence frontier discovery and walker")
    sub = parser.add_subparsers(dest="command", required=True)
    login = sub.add_parser("login", help="log in and save the API token with Windows DPAPI")
    login.set_defaults(run=cmd_login)

    discover = sub.add_parser("discover", help="discover and rank sequences by terminal size and growth")
    discover.add_argument("--max-sequence-type", type=int, default=144)
    discover.add_argument("--priority", choices=("blocker-size", "start-digits", "easy-growth"), default="easy-growth")
    discover.add_argument("--page-size", type=int, default=500)
    discover.add_argument("--max-pages-per-type", type=int, default=2)
    discover.add_argument("--max-shown-candidates", type=int, default=40)
    discover.add_argument("--candidate-index", type=int)
    discover.add_argument("--no-walk", action="store_true")
    discover.add_argument("--output-dir")
    add_walk_args(discover)
    discover.set_defaults(run=cmd_discover)

    rank = sub.add_parser("rank", help="re-rank a saved discovery JSON by its growth profile")
    rank.add_argument("--input-json", required=True)
    rank.add_argument("--output-dir")
    rank.add_argument("--max-shown-candidates", type=int, default=60)
    rank.add_argument("--priority", choices=("easy-growth", "start-digits", "blocker-size"), default="easy-growth")
    rank.add_argument("--walk", action="store_true", help="select and walk a candidate after ranking")
    rank.add_argument("--candidate-index", type=int, help="walk this ranked candidate without prompting")
    add_walk_args(rank)
    rank.set_defaults(run=cmd_rank)

    walk = sub.add_parser("walk", help="walk a known sequence type/start pair")
    walk.add_argument("--type", type=int, required=True)
    walk.add_argument("--start", required=True)
    add_walk_args(walk)
    walk.set_defaults(run=cmd_walk)

    hunt = sub.add_parser("hunt", help="continuously discover and walk easy-growth sequences")
    hunt.add_argument("--max-sequence-type", type=int, default=144)
    hunt.add_argument("--page-size", type=int, default=500)
    hunt.add_argument("--max-pages-per-type", type=int, default=2)
    hunt.add_argument("--max-shown-candidates", type=int, default=40)
    hunt.add_argument("--max-candidates-per-cycle", type=int, default=100,
                      help="0 means all ranked candidates")
    hunt.add_argument(
        "--skip-sequence", action="append", default=[], metavar="TYPE:START",
        help="exclude this exact sequence for every hunt cycle; may be repeated",
    )
    hunt.add_argument(
        "--reuse-discovery", metavar="JSON",
        help="use a saved walk-candidates JSON for the first cycle instead of scanning FactorDB",
    )
    hunt.add_argument(
        "--no-refresh", action="store_true",
        help="reuse --reuse-discovery for every cycle; live per-sequence checks still run",
    )
    hunt.add_argument("--keep-discovery-snapshots", type=int, default=1,
                      help="retain this many newest JSON/CSV snapshot pairs after each refresh")
    hunt.add_argument("--refresh-seconds", type=int, default=600)
    hunt.add_argument("--failed-cooldown-seconds", type=int, default=21600)
    hunt.add_argument("--rate-limit-wait-seconds", type=int, default=900)
    hunt.add_argument("--max-cycles", type=int, default=0, help="0 means run forever")
    hunt.add_argument("--output-dir")
    add_walk_args(hunt, include_limits=False, min_factor_digits=80)
    hunt.set_defaults(run=cmd_hunt)

    cleanup = sub.add_parser(
        "cleanup", help="remove completed YAFU artifacts and old discovery snapshots"
    )
    cleanup.add_argument("--results-dir")
    cleanup.add_argument("--keep-discovery-snapshots", type=int, default=1)
    cleanup.add_argument("--apply", action="store_true", help="perform deletions; default is dry-run")
    cleanup.set_defaults(run=cmd_cleanup)

    leaderboard = sub.add_parser(
        "leaderboard", help="show FactorDB factor counts, points, and pending credits"
    )
    leaderboard.add_argument("--contribution-limit", type=int, default=1000)
    leaderboard.set_defaults(run=cmd_leaderboard)
    return parser


def run_walk_from_args(args: argparse.Namespace, kind: int, start: str) -> None:
    root = Path(__file__).resolve().parents[2]
    walk_sequence(
        FactorDbClient(), kind, start, root, root / "results" / "sequence-frontier-python",
        args.min_factor_digits, args.max_factor_digits, args.threads, args.xover_digits,
        args.nfs_runtime_seconds, args.max_runtime_seconds, args.max_terms,
        args.max_factor_attempts, args.submit, args.credit, args.extend_untracked,
        args.poll_seconds, args.wait_for_next_seconds,
    )


def cmd_discover(args: argparse.Namespace) -> int:
    client = FactorDbClient()
    root = Path(__file__).resolve().parents[2]
    output = Path(args.output_dir) if args.output_dir else (
        root / "results" / "sequence-frontier-python" / "walk-discovery"
    )
    print(f"Types 1..{args.max_sequence_type}; C factor digits {args.min_factor_digits}..{args.max_factor_digits}")
    candidates, metadata = discover_candidates(
        client, args.max_sequence_type, args.min_factor_digits, args.max_factor_digits,
        args.page_size, args.max_pages_per_type,
    )
    if args.priority == "start-digits":
        candidates = rank_candidates_by_start_digits(candidates)
    elif args.priority == "easy-growth":
        candidates = rank_candidates_by_growth(candidates)
    metadata["ranking"] = args.priority
    csv_path, json_path = save_discovery(candidates, metadata, output)
    print(f"\nWalkable sequences: {len(candidates)}\nCSV: {csv_path}\nJSON: {json_path}")
    if not candidates:
        return 0
    if metadata["scan"]["rate_limited"]:
        print("Rate-limited partial scan saved; no walk will start.")
        return 2
    print_candidates(candidates, args.max_shown_candidates)
    if args.no_walk:
        return 0
    selected = args.candidate_index
    if selected is None:
        entered = input("\nEnter candidate_index to walk (blank to stop): ").strip()
        if not entered:
            return 0
        if not entered.isdecimal():
            raise ValueError("candidate_index must be a positive integer.")
        selected = int(entered)
    if selected < 1 or selected > len(candidates):
        raise ValueError(f"candidate_index must be in 1..{len(candidates)}.")
    row = candidates[selected - 1]
    print(f"Selected type {row['sequence_type']}, start {row['sequence_start_arg']}.")
    run_walk_from_args(args, int(row["sequence_type"]), str(row["sequence_start_arg"]))
    return 0


def cmd_rank(args: argparse.Namespace) -> int:
    input_path = Path(args.input_json).expanduser().resolve()
    metadata = json.loads(input_path.read_text(encoding="utf-8-sig"))
    candidates = metadata.get("candidates")
    if not isinstance(candidates, list):
        raise ValueError(f"No candidates array in discovery snapshot: {input_path}")
    if args.priority == "start-digits":
        ranked = rank_candidates_by_start_digits(candidates)
    elif args.priority == "blocker-size":
        ranked = rank_candidates(candidates)
    else:
        if candidates and all(row.get("terminal_digits") is None for row in candidates):
            raise ValueError(
                "This discovery predates easy-growth metrics. Run discover --priority easy-growth "
                "to refresh terminal N sizes before ranking."
            )
        ranked = rank_candidates_by_growth(candidates)
    ranked_metadata = dict(metadata)
    ranked_metadata["ranking"] = args.priority
    ranked_metadata["ranked_from"] = str(input_path)
    output_dir = Path(args.output_dir).expanduser() if args.output_dir else input_path.parent
    csv_path, json_path = save_discovery(ranked, ranked_metadata, output_dir)
    print(f"Ranked {len(ranked)} saved candidates by {args.priority}.")
    print_candidates(ranked, args.max_shown_candidates)
    print(f"\nCSV:  {csv_path}\nJSON: {json_path}")
    if not args.walk:
        return 0
    selected = args.candidate_index
    if selected is None:
        entered = input("\nEnter candidate_index to walk (blank to stop): ").strip()
        if not entered:
            return 0
        if not entered.isdecimal():
            raise ValueError("candidate_index must be a positive integer.")
        selected = int(entered)
    if selected < 1 or selected > len(ranked):
        raise ValueError(f"candidate_index must be in 1..{len(ranked)}.")
    row = ranked[selected - 1]
    print(f"Selected type {row['sequence_type']}, start {row['sequence_start_arg']}, "
          f"terminal N={row.get('terminal_digits', '?')} digits, "
          f"growth={row.get('growth_per_term', '?')} digits/term, "
          f"blocker C={row['min_c_digits']} digits.")
    run_walk_from_args(args, int(row["sequence_type"]), str(row["sequence_start_arg"]))
    return 0


def cmd_walk(args: argparse.Namespace) -> int:
    run_walk_from_args(args, args.type, args.start)
    return 0


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if getattr(args, "credit", False) and not getattr(args, "submit", False):
        raise SystemExit("--credit requires --submit.")
    try:
        return int(args.run(args))
    except (FactorDbError, OSError, ValueError, RuntimeError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())