#!/usr/bin/env python3
"""Compute aliquot sequences locally; FactorDB is used only for factor reports."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import sys
import time
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from ff_sequence import (
    FactorDbClient, FactorDbError, RateLimitError, parse_yafu_output,
    run_yafu, save_attempt,
)


def preview(value: str, width: int = 36) -> str:
    return value if len(value) <= width else f"{value[:20]}...{value[-10:]}"


def jacobi_symbol(a: int, n: int) -> int:
    if n <= 0 or n % 2 == 0:
        raise ValueError("Jacobi denominator must be a positive odd integer")
    a %= n
    result = 1
    while a:
        while a % 2 == 0:
            a //= 2
            if n % 8 in (3, 5):
                result = -result
        a, n = n, a
        if a % 4 == 3 and n % 4 == 3:
            result = -result
        a %= n
    return result if n == 1 else 0


def _half_mod(value: int, modulus: int) -> int:
    value %= modulus
    if value & 1:
        value += modulus
    return value // 2


def lucas_uvq_mod(n: int, p: int, q: int, k: int) -> tuple[int, int, int]:
    """Return U_k, V_k, Q^k (mod n) for the Lucas sequence (P, Q)."""
    if k == 0:
        return 0, 2 % n, 1
    d = p * p - 4 * q
    u, v, qk = 1, p % n, q % n
    for bit in bin(k)[3:]:
        u = (u * v) % n
        v = (v * v - 2 * qk) % n
        qk = (qk * qk) % n
        if bit == "1":
            old_u, old_v = u, v
            u = _half_mod(p * old_u + old_v, n)
            v = _half_mod(d * old_u + p * old_v, n)
            qk = (qk * q) % n
    return u, v, qk


def strong_lucas_prp(n: int) -> bool:
    """Strong Lucas-Selfridge probable-prime test used by Baillie-PSW."""
    if n < 2 or n % 2 == 0:
        return n == 2
    d_param = 5
    for _ in range(10_000):
        g = math.gcd(abs(d_param), n)
        if 1 < g < n:
            return False
        symbol = jacobi_symbol(d_param, n)
        if symbol == -1:
            break
        d_param = -(d_param + 2) if d_param > 0 else -d_param + 2
    else:
        return False

    p = 1
    q = (1 - d_param) // 4
    d = n + 1
    s = 0
    while d % 2 == 0:
        d //= 2
        s += 1

    u, v, qk = lucas_uvq_mod(n, p, q, d)
    if u == 0 or v == 0:
        return True
    for _ in range(1, s):
        v = (v * v - 2 * qk) % n
        qk = (qk * qk) % n
        if v == 0:
            return True
    return False


def is_probable_prime(n: int) -> bool:
    """Baillie-PSW plus extra Miller-Rabin rounds; this is a PRP test, not a proof."""
    if n < 2:
        return False
    small_primes = (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47)
    for p in small_primes:
        if n % p == 0:
            return n == p

    d = n - 1
    s = 0
    while d % 2 == 0:
        d //= 2
        s += 1

    if n < (1 << 64):
        bases = (2, 325, 9375, 28178, 450775, 9780504, 1795265022)
    else:
        bases = small_primes + (53, 59, 61, 67, 71, 73, 79, 83, 89, 97, 101, 103, 107, 109, 113, 127, 131)
    for base in bases:
        a = base % n
        if a in (0, 1):
            continue
        x = pow(a, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(s - 1):
            x = (x * x) % n
            if x == n - 1:
                break
        else:
            return False

    return strong_lucas_prp(n)


def aliquot_sum(n: int, prime_factors: list[int]) -> int:
    """Compute s(n)=sigma(n)-n from a complete prime factorization, with multiplicity."""
    if n < 1:
        raise ValueError("aliquot_sum is defined here only for positive integers")
    if n == 1:
        if prime_factors:
            raise ValueError("1 must have an empty factorization")
        return 0
    if not prime_factors:
        raise ValueError("a complete factorization is required for n > 1")
    product = math.prod(prime_factors)
    if product != n:
        raise ValueError(
            f"factorization product mismatch: product has {len(str(product))} digits, "
            f"n has {len(str(n))}"
        )

    sigma = 1
    for p, exponent in Counter(prime_factors).items():
        if p < 2 or not is_probable_prime(p):
            raise ValueError(f"factor is not a probable prime: {p}")
        sigma *= (pow(p, exponent + 1) - 1) // (p - 1)
    return sigma - n


def trial_factor_small(n: int, limit: int = 10**12) -> list[int] | None:
    """Trial-divide small terms exactly; return None above the configured limit."""
    if n < 1:
        raise ValueError("trial_factor_small expects a positive integer")
    if n > limit:
        return None
    factors: list[int] = []
    value = n
    divisor = 2
    while divisor * divisor <= value:
        while value % divisor == 0:
            factors.append(divisor)
            value //= divisor
        divisor = 3 if divisor == 2 else divisor + 2
    if value > 1:
        factors.append(value)
    return factors


def format_factorization(factors: list[int]) -> str:
    if not factors:
        return "1"
    powers = Counter(factors)
    return " × ".join(
        str(p) if exponent == 1 else f"{p}^{exponent}"
        for p, exponent in sorted(powers.items())
    )


class FactorizationStalled(RuntimeError):
    pass


def recover_previous_yafu_output(number: int, results_root: Path) -> dict[str, Any] | None:
    """Reuse a matching output file from a prior interrupted/failed parser run."""
    text = str(number)
    directory = results_root / "factorization" / f"{len(text)}d-{text[:16]}"
    if not directory.is_dir():
        return None

    for path in sorted(
        directory.glob("*/factors.txt"),
        key=lambda item: item.stat().st_mtime,
        reverse=True,
    ):
        try:
            parsed = parse_yafu_output(path, text)
        except (OSError, ValueError):
            continue
        if parsed is None:
            continue

        work = path.parent
        print(f"  Reusing verified YAFU output from {work}", flush=True)
        return {
            "factors": parsed[0],
            "remaining_cofactor": parsed[1],
            # Preserve recovered work until the user can inspect it; the previous
            # process's exit status was not recorded when parsing failed.
            "completed_normally": False,
            "exit_code": None,
            "elapsed_seconds": 0.0,
            "work_directory": str(work),
            "stdout": str(work / "stdout.log"),
            "stderr": str(work / "stderr.log"),
            "factor_output": str(path),
            "yafu_log": str(work / "yafu.log"),
            "recovered_from_previous_output": True,
        }
    return None


def factor_completely(
    n: int,
    *,
    index: int,
    repo_root: Path,
    results_root: Path,
    threads: int,
    xover_digits: int,
    nfs_seconds: int,
    max_seconds: int,
    max_factor_runs: int,
) -> tuple[list[int], int]:
    """Factor n completely with YAFU, recursively factoring every composite leaf."""
    if n == 1:
        return [], 0
    small_factors = trial_factor_small(n)
    if small_factors is not None:
        return small_factors, 0
    if is_probable_prime(n):
        return [n], 0

    pending = [n]
    prime_factors: list[int] = []
    runs = 0
    while pending:
        value = pending.pop()
        if value == 1:
            continue
        small_factors = trial_factor_small(value)
        if small_factors is not None:
            prime_factors.extend(small_factors)
            continue
        if is_probable_prime(value):
            prime_factors.append(value)
            continue
        if max_factor_runs > 0 and runs >= max_factor_runs:
            raise FactorizationStalled(
                f"term #{index}: reached --max-factor-runs={max_factor_runs}; "
                f"unfactored cofactor={preview(str(value))}"
            )

        recovered = recover_previous_yafu_output(value, results_root)
        if recovered is not None:
            runs += 1
            yafu = recovered
        else:
            runs += 1
            print(
                f"  YAFU run {runs}: {len(str(value))}-digit cofactor {preview(str(value))}",
                flush=True,
            )
            yafu = run_yafu(
                str(value), repo_root, results_root, threads,
                xover_digits, nfs_seconds, max_seconds,
            )
        raw_factors = [int(item) for item in (yafu.get("factors") or [])]
        remainder_text = yafu.get("remaining_cofactor")
        remainder = int(remainder_text) if remainder_text not in (None, "") else value
        if math.prod(raw_factors) * remainder != value:
            raise FactorizationStalled(
                f"YAFU decomposition failed exact product verification for {preview(str(value))}"
            )
        if not raw_factors or (
            remainder == value
            and not any(1 < factor < value for factor in raw_factors)
        ):
            attempt = {
                "kind": "aliquot-local-factorization",
                "sequence_index": index,
                "digits": len(str(value)),
                "number": str(value),
                "state": "stalled",
                "yafu": yafu,
                "created_at": datetime.now(timezone.utc).isoformat(),
            }
            save_attempt(results_root, attempt)
            reason = "timeout" if not yafu.get("completed_normally") else "no nontrivial factor output"
            raise FactorizationStalled(
                f"YAFU stalled on {len(str(value))}-digit cofactor ({reason}); "
                "no next aliquot term was computed"
            )

        attempt = {
            "kind": "aliquot-local-factorization",
            "sequence_index": index,
            "digits": len(str(value)),
            "number": str(value),
            "factors": [str(x) for x in raw_factors],
            "remaining_cofactor": str(remainder),
            "state": "split",
            "yafu": yafu,
            "created_at": datetime.now(timezone.utc).isoformat(),
        }
        save_attempt(results_root, attempt)

        pending.extend(raw_factors)
        if remainder > 1:
            pending.append(remainder)

    prime_factors.sort()
    if math.prod(prime_factors) != n:
        raise FactorizationStalled(f"internal factorization product check failed for term #{index}")
    if any(not is_probable_prime(p) for p in prime_factors):
        raise FactorizationStalled(f"a non-PRP leaf remained in the factorization of term #{index}")
    return prime_factors, runs


def write_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temp.replace(path)


def load_state(path: Path, start: int) -> dict[str, Any]:
    if not path.exists():
        return {
            "schema_version": 1,
            "start": str(start),
            "current": str(start),
            "index": 0,
            "seen": {str(start): 0},
            "created_at": datetime.now(timezone.utc).isoformat(),
        }
    state = json.loads(path.read_text(encoding="utf-8-sig"))
    if state.get("schema_version") != 1 or state.get("start") != str(start):
        raise ValueError(
            f"state file does not match --start={start}: {path}; use --fresh to replace it"
        )
    if not isinstance(state.get("seen"), dict) or "current" not in state or "index" not in state:
        raise ValueError(f"invalid aliquot state file: {path}")
    return state


def run_hunt(args: argparse.Namespace) -> int:
    start = int(args.start)
    if start < 1:
        raise ValueError("--start must be a positive integer")
    if args.credit and not args.submit:
        raise ValueError("--credit requires --submit")

    repo_root = Path(__file__).resolve().parents[2]
    output_root = Path(args.output_dir).expanduser().resolve() if args.output_dir else (
        repo_root / "results" / "aliquot-hunt"
    )
    output_root.mkdir(parents=True, exist_ok=True)
    start_text = str(start)
    if len(start_text) <= 48:
        start_tag = start_text
    else:
        digest = hashlib.sha256(start_text.encode("ascii")).hexdigest()[:16]
        start_tag = f"{len(start_text)}d-{digest}"
    state_path = output_root / f"aliquot-{start_tag}-state.json"
    history_path = output_root / f"aliquot-{start_tag}-terms.jsonl"
    if args.fresh:
        state_path.unlink(missing_ok=True)
        history_path.unlink(missing_ok=True)
    state = load_state(state_path, start)
    if state.get("stopped"):
        print(f"This aliquot run is already terminal: {state['stopped']}. Use --fresh to restart.")
        return 0
    client = FactorDbClient() if args.submit else None
    if args.submit and not client.token:
        raise FactorDbError("No FactorDB token is loaded. Run the existing Python login command first.")

    print("Aliquot local hunt: FactorDB sequence/list/read APIs are not used.")
    print(f"Start={start}; current={state['current']}; next index={state['index']}")
    print(f"FactorDB submit={'on' if args.submit else 'off'}; credit={'on' if args.credit else 'off'}")
    print(f"State: {state_path}")
    print(f"History: {history_path}")

    processed = 0
    started = time.monotonic()
    try:
        while args.max_terms <= 0 or processed < args.max_terms:
            pending_record = state.get("pending_term")
            if pending_record is not None:
                record = pending_record
                n = int(record["n"])
                index = int(record["index"])
                prime_factors = [int(p) for p in record["prime_factors"]]
                next_n = int(record["aliquot_sum"])
                print(
                    f"\n[{index}] resuming completed local factorization for {preview(str(n))}",
                    flush=True,
                )
            else:
                n = int(state["current"])
                index = int(state["index"])
                digits = len(str(n))
                if n == 0:
                    print("Reached 0; stopping (the next aliquot sum is not defined at 0).")
                    state["stopped"] = "reached zero"
                    write_json_atomic(state_path, state)
                    break
                if args.max_digits > 0 and digits > args.max_digits:
                    print(f"Reached {digits}-digit term, above --max-digits={args.max_digits}; stopping.")
                    break
                print(f"\n[{index}] n={preview(str(n))} ({digits} digits)", flush=True)

                if n == 1:
                    prime_factors = []
                    runs = 0
                    next_n = 0
                else:
                    prime_factors, runs = factor_completely(
                        n,
                        index=index,
                        repo_root=repo_root,
                        results_root=output_root,
                        threads=args.threads,
                        xover_digits=args.xover_digits,
                        nfs_seconds=args.nfs_runtime_seconds,
                        max_seconds=args.max_factor_runtime_seconds,
                        max_factor_runs=args.max_factor_runs,
                    )
                    next_n = aliquot_sum(n, prime_factors)

                record = {
                    "index": index,
                    "n": str(n),
                    "digits": digits,
                    "prime_factors": [str(p) for p in prime_factors],
                    "factorization": format_factorization(prime_factors),
                    "yafu_runs": runs,
                    "aliquot_sum": str(next_n),
                    "next_digits": len(str(next_n)),
                    "computed_at": datetime.now(timezone.utc).isoformat(),
                }
                state["pending_term"] = record
                write_json_atomic(state_path, state)
                print(f"  factorization: {format_factorization(prime_factors)}")
                print(f"  s(n)={preview(str(next_n))} ({len(str(next_n))} digits)")

            report = record.get("factor_report")
            if len(prime_factors) > 1 and report is None:
                if args.submit:
                    assert client is not None
                    report = client.report_factors(
                        str(n), [str(p) for p in prime_factors], args.credit
                    )
                    record["factor_report"] = report
                    write_json_atomic(state_path, state)
                    print(
                        f"  FactorDB report: status={report.get('status', '?')}; "
                        f"credited={report.get('credited', 0)}",
                        flush=True,
                    )
                else:
                    record["factor_report"] = {"skipped": "submit disabled"}
            elif len(prime_factors) == 1 and report is None:
                record["factor_report"] = {"skipped": "prime term has no nontrivial factor"}
                print("  Prime term: no nontrivial factor to report; no FactorDB request.")
            elif len(prime_factors) > 1 and report is not None and "skipped" not in report:
                print(
                    f"  FactorDB report already recorded: status={report.get('status', '?')}; "
                    f"credited={report.get('credited', 0)}",
                    flush=True,
                )
            if record.get("factor_report", {}).get("skipped") == "submit disabled":
                print("  Dry run: factorization was not sent to FactorDB.")
            write_json_atomic(state_path, state)

            seen = state["seen"]
            if next_n == 0:
                state["stopped"] = "reached zero"
            elif str(next_n) in seen:
                cycle_start = int(seen[str(next_n)])
                period = index + 1 - cycle_start
                state["stopped"] = f"cycle: starts at index {cycle_start}, period {period}"
                record["cycle"] = {"start_index": cycle_start, "period": period}
                print(f"  Cycle detected: start index={cycle_start}, period={period}.")
            else:
                seen[str(next_n)] = index + 1

            with history_path.open("a", encoding="utf-8") as stream:
                stream.write(json.dumps(record, ensure_ascii=False) + "\n")

            state["current"] = str(next_n)
            state["index"] = index + 1
            state.pop("pending_term", None)
            state["updated_at"] = datetime.now(timezone.utc).isoformat()
            processed += 1
            write_json_atomic(state_path, state)

            if state.get("stopped"):
                print(f"Stopping: {state['stopped']}")
                break
            if args.max_runtime_seconds > 0 and time.monotonic() - started >= args.max_runtime_seconds:
                print("Reached --max-runtime-seconds; checkpoint saved.")
                break

    except KeyboardInterrupt:
        print(
            "\nInterrupted; the last completed term is checkpointed. "
            "Current unfinished term will be retried."
        )
        return 130
    except (FactorDbError, RateLimitError, OSError, ValueError, FactorizationStalled) as exc:
        print(f"\nHunt stopped: {exc}", file=sys.stderr)
        print(f"Current term remains {state['current']} in {state_path}", file=sys.stderr)
        return 2

    print(f"\nCompleted terms this run: {processed}; current checkpoint={state['current']}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Compute aliquot terms locally with YAFU; submit only factor reports to FactorDB"
    )
    parser.add_argument("--start", required=True, help="positive starting integer in decimal")
    parser.add_argument(
        "--max-terms", type=int, default=0,
        help="terms to compute this run; 0 means unlimited",
    )
    parser.add_argument(
        "--max-digits", type=int, default=0,
        help="stop before factoring a term larger than this; 0 means unlimited",
    )
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--xover-digits", type=int, default=89)
    parser.add_argument("--nfs-runtime-seconds", type=int, default=900)
    parser.add_argument(
        "--max-factor-runtime-seconds", type=int, default=1800,
        help="per YAFU subprocess; partial factors are recursively continued",
    )
    parser.add_argument(
        "--max-factor-runs", type=int, default=0,
        help="maximum YAFU runs per term; 0 means unlimited",
    )
    parser.add_argument(
        "--max-runtime-seconds", type=int, default=0,
        help="wall-clock limit for this run; 0 means unlimited",
    )
    parser.add_argument("--output-dir")
    parser.add_argument(
        "--fresh", action="store_true",
        help="discard this start's local checkpoint/history and restart",
    )
    parser.add_argument("--submit", action="store_true", help="send complete factorizations to FactorDB")
    parser.add_argument("--credit", action="store_true", help="request FactorDB factor credit; requires --submit")
    parser.set_defaults(run=run_hunt)
    return parser


def main() -> int:
    if hasattr(sys, "set_int_max_str_digits"):
        sys.set_int_max_str_digits(0)
    args = build_parser().parse_args()
    try:
        return args.run(args)
    except (FactorDbError, OSError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
