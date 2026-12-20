import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))

from prepare_kynea_cado import load_and_validate, write_poly


COFACTOR = (
    "882457611771156401621752370271867793943987952674667462700487721311764385406168787855621204495402500528752334525047"
)
FACTORS = [
    {"base": "7", "digits": 1, "exponent": 2, "status": "P"},
    {"base": "23", "digits": 2, "exponent": 1, "status": "P"},
    {"base": "41", "digits": 2, "exponent": 1, "status": "P"},
    {"base": "1399", "digits": 4, "exponent": 1, "status": "P"},
    {
        "base": "14009367989982149894024497",
        "digits": 26,
        "exponent": 1,
        "status": "P",
    },
    {
        "base": COFACTOR,
        "digits": 114,
        "exponent": 1,
        "fid": 1100000015978582081,
        "status": "C",
    },
]


def make_document() -> dict:
    return {
        "schema_version": 1,
        "expression": "(2^n+1)^2-2",
        "response": {
            "members": [
                {
                    "x": 244,
                    "member": {
                        "digits": 147,
                        "status": "CF",
                        "id": {"fid": 1100000000000000000},
                    },
                    "factors": FACTORS,
                }
            ]
        },
    }


class KyneaCadoPreparationTests(unittest.TestCase):
    def test_exact_product_and_resultant_relation(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "family.json"
            source.write_text(json.dumps(make_document()), encoding="utf-8")
            record = load_and_validate(source)

            self.assertEqual(record["member_digits"], 147)
            self.assertEqual(record["cofactor_digits"], 114)
            self.assertEqual(record["root_exponent"], 122)
            self.assertEqual(record["algebraic_polynomial"], "x^4+2*x^2-1")
            self.assertEqual(record["cofactor_mod_8"], 7)
            self.assertTrue(record["product_verified"])
            self.assertTrue(record["quartic_relation_verified"])

    def test_cado_poly_file_format(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "family.json"
            output = Path(tmp) / "kynea244.poly"
            source.write_text(json.dumps(make_document()), encoding="utf-8")
            record = load_and_validate(source)
            write_poly(record, output)
            content = output.read_text(encoding="ascii")

            self.assertIn(f"n: {COFACTOR}", content)
            self.assertIn("skew: 1.0", content)
            self.assertIn("c0: -1", content)
            self.assertIn("c2: 2", content)
            self.assertIn("c4: 1", content)
            self.assertIn("Y0: 5316911983139663491615228241121378304", content)
            self.assertIn("Y1: -1", content)

    def test_rejects_wrong_factor_product(self):
        document = make_document()
        document["response"]["members"][0]["factors"][0]["base"] = "9"
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "family.json"
            source.write_text(json.dumps(document), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "exact product"):
                load_and_validate(source)

    def test_rejects_odd_index(self):
        document = make_document()
        document["response"]["members"][0]["x"] = 243
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "family.json"
            source.write_text(json.dumps(document), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "even index"):
                load_and_validate(source)


if __name__ == "__main__":
    unittest.main()
