#!/usr/bin/env python3
"""Validate a FactorDB Kynea family snapshot and write a CADO-NFS SNFS .poly file."""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path


EXPECTED_EXPRESSION = "(2^n+1)^2-2"


def load_and_validate(path: Path) -> dict:
    document = json.loads(path.read_text(encoding="utf-8-sig"))
    expression = re.sub(r"\s+", "", str(document.get("expression", "")))
    if expression != EXPECTED_EXPRESSION:
        raise ValueError(
            f"Expected family expression {EXPECTED_EXPRESSION!r}, got {expression!r}"
        )

    members = document.get("response", {}).get("members", [])
    if len(members) != 1:
        raise ValueError(f"Expected exactly one family member, got {len(members)}")

    item = members[0]
    index_text = str(item.get("x", ""))
    if not index_text.isdecimal():
        raise ValueError(f"Invalid Kynea index: {index_text!r}")
    index = int(index_text)
    if index < 2 or index % 2:
        raise ValueError("The current SNFS construction requires an even index")

    member = item.get("member", {})
    factors = item.get("factors", [])
    if not factors:
        raise ValueError("The snapshot contains no factors; fetch it with -IncludeFactors")

    cofactor_rows = [factor for factor in factors if factor.get("status") == "C"]
    if len(cofactor_rows) != 1:
        raise ValueError(f"Expected exactly one C cofactor, got {len(cofactor_rows)}")

    product = 1
    known_prime_factors: list[dict] = []
    for factor in factors:
        base_text = str(factor.get("base", ""))
        if not base_text.isdecimal():
            raise ValueError(f"Invalid factor base: {base_text!r}")
        base = int(base_text)
        exponent = int(factor.get("exponent", 1))
        if base <= 1 or exponent < 1:
            raise ValueError(f"Invalid factor base/exponent: {base_text}^{exponent}")
        product *= base**exponent

        if factor.get("status") == "P":
            if base % 8 not in (1, 7):
                raise ValueError(
                    f"Known prime {base_text} violates the Kynea p = ±1 (mod 8) condition"
                )
            known_prime_factors.append(
                {"base": base_text, "exponent": exponent, "digits": len(base_text)}
            )

    m = 1 << (index // 2)
    m2 = m * m
    kynea = m2 * m2 + 2 * m2 - 1
    direct_kynea = ((1 << index) + 1) ** 2 - 2
    if kynea != direct_kynea:
        raise AssertionError("Internal quartic identity check failed")
    if product != kynea:
        raise ValueError("The exact product of FactorDB factors does not reconstruct K_n")

    cofactor_row = cofactor_rows[0]
    cofactor_text = str(cofactor_row.get("base", ""))
    cofactor = int(cofactor_text)
    exponent = int(cofactor_row.get("exponent", 1))
    if exponent != 1:
        raise ValueError("The C cofactor must have exponent 1")
    if len(cofactor_text) != int(cofactor_row.get("digits", -1)):
        raise ValueError("Cofactor decimal length does not match its digits field")
    if len(str(kynea)) != int(member.get("digits", -1)):
        raise ValueError("Recomputed Kynea digit count does not match FactorDB")

    if cofactor % 8 not in (1, 7):
        raise ValueError("The cofactor violates the necessary ±1 mod 8 condition")
    if kynea % cofactor != 0:
        raise ValueError("The cofactor does not divide the Kynea term")
    if (m2 * m2 + 2 * m2 - 1) % cofactor != 0:
        raise ValueError("The quartic common-root relation does not hold modulo C")

    cofactor_fid = cofactor_row.get("fid")
    if cofactor_fid is None:
        raise ValueError("The C cofactor has no FactorDB ID; refresh the family snapshot")

    return {
        "expression": EXPECTED_EXPRESSION.replace("n", str(index)),
        "index": index,
        "member_fid": str(member.get("id", {}).get("fid", "")),
        "member_digits": len(str(kynea)),
        "member_decimal": str(kynea),
        "cofactor_fid": str(cofactor_fid),
        "cofactor_digits": len(cofactor_text),
        "cofactor_decimal": cofactor_text,
        "known_prime_factors": known_prime_factors,
        "known_prime_factor_count": len(known_prime_factors),
        "product_verified": True,
        "quartic_relation_verified": True,
        "root": str(m),
        "root_exponent": index // 2,
        "algebraic_polynomial": "x^4+2*x^2-1",
        "algebraic_coefficients_low_to_high": [-1, 0, 2, 0, 1],
        "rational_polynomial": f"-x+{m}",
        "cofactor_mod_8": cofactor % 8,
        "polynomial_file_format": "CADO-NFS legacy c_i/Y_i format",
        "skew": 1.0,
    }


def write_poly(record: dict, path: Path) -> None:
    # CADO-NFS legacy format: c_i define side 1; Y0,Y1 define side 0.
    # Res(x^4+2*x^2-1, -x+m) = (2^n+1)^2-2, divisible by the target cofactor.
    lines = [
        f"n: {record['cofactor_decimal']}",
        "skew: 1.0",
        "c0: -1",
        "c2: 2",
        "c4: 1",
        f"Y0: {record['root']}",
        "Y1: -1",
        "",
    ]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines), encoding="ascii")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--family-json", required=True, type=Path)
    parser.add_argument("--poly-out", required=True, type=Path)
    parser.add_argument("--manifest-out", required=True, type=Path)
    args = parser.parse_args()

    record = load_and_validate(args.family_json)
    write_poly(record, args.poly_out)
    args.manifest_out.parent.mkdir(parents=True, exist_ok=True)
    args.manifest_out.write_text(
        json.dumps(record, indent=2) + "\n", encoding="utf-8"
    )

    print(f"Kynea K_{record['index']}: {record['member_digits']} digits")
    print(f"Known prime factors: {record['known_prime_factor_count']}")
    print(f"Remaining cofactor: {record['cofactor_digits']} digits")
    print(f"FactorDB cofactor ID: {record['cofactor_fid']}")
    print(f"SNFS polynomial: {record['algebraic_polynomial']}")
    print(f"Common root: 2^{record['root_exponent']} = {record['root']}")
    print(f"C mod 8: {record['cofactor_mod_8']}")
    print("Exact product and resultant divisibility checks passed.")
    print(f"Polynomial file: {args.poly_out}")
    print(f"Manifest: {args.manifest_out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
