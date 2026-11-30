#!/usr/bin/env python3
"""Unit tests for scripts/ci/muex_parquet.py."""

import importlib.util
import json
import os
import tempfile
import unittest

import muex_parquet

HAS_DUCKDB = importlib.util.find_spec("duckdb") is not None


class TestLoadMuexJson(unittest.TestCase):
    def _write(self, tmpdir: str, name: str, content: str) -> str:
        path = os.path.join(tmpdir, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(content)
        return path

    def test_clean_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = self._write(tmp, "clean.json", json.dumps({"mutations": []}))
            self.assertEqual(muex_parquet.load_muex_json(p), {"mutations": []})

    def test_strips_leading_and_trailing_mix_stdout_noise(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            noisy = (
                "Compiling 2 files (.ex)\n"
                "warning: unused variable x\n"
                '{"mutations": [{"status": "killed"}]}\n'
                "Done in 1.2s\n"
            )
            p = self._write(tmp, "noisy.json", noisy)
            data = muex_parquet.load_muex_json(p)
            self.assertEqual(data["mutations"], [{"status": "killed"}])

    def test_missing_json_object_exits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = self._write(tmp, "empty.log", "Mix failed before emitting JSON\n")
            with self.assertRaises(SystemExit):
                muex_parquet.load_muex_json(p)

    def test_sql_quote_escapes_single_quotes(self) -> None:
        self.assertEqual(muex_parquet._sql_quote("a'b'c.parquet"), "a''b''c.parquet")


@unittest.skipUnless(HAS_DUCKDB, "duckdb python package not installed")
class TestParquetRoundTrip(unittest.TestCase):
    def test_to_parquet_and_merge_create_parent_dirs_and_escape_quotes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            j1 = os.path.join(tmp, "s1.json")
            with open(j1, "w", encoding="utf-8") as f:
                f.write(
                    "Mix log line\n"
                    + json.dumps(
                        {
                            "mutations": [
                                {
                                    "location": {"file": "lib/a.ex", "line": 10},
                                    "status": "killed",
                                    "mutator": "Arithmetic",
                                    "duration_ms": 12,
                                },
                                {
                                    "location": {"file": "lib/a.ex", "line": 20},
                                    "status": "survived",
                                    "mutator": "Boolean",
                                    "duration_ms": 15,
                                },
                            ]
                        }
                    )
                )

            p1 = os.path.join(tmp, "nested'dir", "s1.parquet")
            s1 = os.path.join(tmp, "nested'dir", "s1.tsv")
            muex_parquet.to_parquet(j1, p1, s1)
            self.assertTrue(os.path.isfile(p1))
            self.assertTrue(os.path.isfile(s1))

            merged_p = os.path.join(tmp, "out'dir", "merged.parquet")
            merged_s = os.path.join(tmp, "out'dir", "merged.tsv")
            with self.assertRaises(SystemExit) as ctx:
                muex_parquet.merge_parquets([p1], merged_p, merged_s, fail_at=75.0)
            self.assertEqual(ctx.exception.code, 1)
            self.assertTrue(os.path.isfile(merged_p))
            self.assertTrue(os.path.isfile(merged_s))

            # Should pass when threshold <= 50.0
            muex_parquet.merge_parquets([p1], merged_p, merged_s, fail_at=50.0)


if __name__ == "__main__":
    unittest.main()
