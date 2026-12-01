#!/usr/bin/env python3
"""Unit tests for scripts/ci/muex_parquet.py."""

import csv
import importlib.util
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

import muex_parquet

HAS_DUCKDB_PY = importlib.util.find_spec("duckdb") is not None
HAS_DUCKDB_CLI = shutil.which("duckdb") is not None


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

    def test_strips_leading_braces_and_unrelated_json_before_report(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            noisy = (
                "warning: {:error, :enoent} in %{path: :foo}\n"
                '{"event": "boot", "ok": true}\n'
                '{"mutations": [{"status": "killed"}]}\n'
                "Done in 1.2s\n"
            )
            p = self._write(tmp, "noisy_braces.json", noisy)
            data = muex_parquet.load_muex_json(p)
            self.assertEqual(data["mutations"], [{"status": "killed"}])

    def test_missing_json_object_exits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = self._write(tmp, "empty.log", "Mix failed before emitting JSON\n")
            with self.assertRaises(SystemExit):
                muex_parquet.load_muex_json(p)

    def test_json_without_mutations_list_exits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = self._write(tmp, "no_mutations.json", '{"error": "boom"}\n')
            with self.assertRaises(SystemExit):
                muex_parquet.load_muex_json(p)

    def test_sql_quote_escapes_single_quotes(self) -> None:
        self.assertEqual(muex_parquet._sql_quote("a'b'c.parquet"), "a''b''c.parquet")


class _RoundTripMixin:
    def _read_tsv(self, path: str) -> list[list[str]]:
        with open(path, encoding="utf-8", newline="") as f:
            return list(csv.reader(f, delimiter="\t"))

    def _run_round_trip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            j1 = os.path.join(tmp, "s1.json")
            with open(j1, "w", encoding="utf-8") as f:
                f.write(
                    "Mix log {:ok, :ready}\n"
                    + json.dumps(
                        {
                            "mutations": [
                                {
                                    "location": {"file": "lib/a.ex", "line": 10},
                                    "status": "killed",
                                    "mutator": "Arithmetic",
                                    "patch": {"before": "a + b", "after": "a - b"},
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

            j2 = os.path.join(tmp, "s2.json")
            with open(j2, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "mutations": [
                            {
                                "location": {"file": "lib/b.ex", "line": 5},
                                "status": "killed",
                                "mutator": "Conditional",
                                "duration_ms": 9,
                            },
                            {
                                "location": {"file": "lib/c.ex", "line": 3},
                                "status": "no_coverage",
                                "mutator": "Literal",
                                "duration_ms": 0,
                            },
                        ]
                    },
                    f,
                )

            p1 = os.path.join(tmp, "nested'dir", "s1.parquet")
            s1 = os.path.join(tmp, "nested'dir", "s1.tsv")
            p2 = os.path.join(tmp, "nested'dir", "s2.parquet")
            s2 = os.path.join(tmp, "nested'dir", "s2.tsv")
            muex_parquet.to_parquet(j1, p1, s1)
            muex_parquet.to_parquet(j2, p2, s2)

            self.assertEqual(
                self._read_tsv(s1),
                [
                    ["file", "total", "killed", "survived", "timeout", "invalid", "equiv", "no_cov", "score%"],
                    ["lib/a.ex", "2", "1", "1", "0", "0", "0", "0", "50.0"],
                ],
            )
            self.assertEqual(
                self._read_tsv(s2),
                [
                    ["file", "total", "killed", "survived", "timeout", "invalid", "equiv", "no_cov", "score%"],
                    ["lib/b.ex", "1", "1", "0", "0", "0", "0", "0", "100.0"],
                    ["lib/c.ex", "1", "0", "0", "0", "0", "0", "1", "0.0"],
                ],
            )

            merged_p = os.path.join(tmp, "out'dir", "merged.parquet")
            merged_s = os.path.join(tmp, "out'dir", "merged.tsv")
            # 2 killed / (2 killed + 1 survived) = 66.67% < 75.0%
            with self.assertRaises(SystemExit) as ctx:
                muex_parquet.merge_parquets([p1, p2], merged_p, merged_s, fail_at=75.0)
            self.assertEqual(ctx.exception.code, 1)

            self.assertEqual(
                self._read_tsv(merged_s),
                [
                    ["file", "total", "killed", "survived", "timeout", "invalid", "equiv", "no_cov", "score%"],
                    ["lib/a.ex", "2", "1", "1", "0", "0", "0", "0", "50.0"],
                    ["lib/b.ex", "1", "1", "0", "0", "0", "0", "0", "100.0"],
                    ["lib/c.ex", "1", "0", "0", "0", "0", "0", "1", "0.0"],
                ],
            )

            # Should pass when threshold <= 66.66
            muex_parquet.merge_parquets([p1, p2], merged_p, merged_s, fail_at=66.0)

            expected_rows = [
                ("lib/a.ex", 10, "killed", "a + b", "a - b"),
                ("lib/a.ex", 20, "survived", "", ""),
                ("lib/b.ex", 5, "killed", "", ""),
                ("lib/c.ex", 3, "no_coverage", "", ""),
            ]
            query = (
                "SELECT file, line, status, before_code, after_code "
                f"FROM read_parquet('{muex_parquet._sql_quote(merged_p)}') ORDER BY file, line"
            )
            try:
                import duckdb

                con = duckdb.connect(":memory:")
                rows = con.execute(query).fetchall()
                con.close()
                self.assertEqual(rows, expected_rows)
            except ImportError:
                out = muex_parquet._run_duckdb_cli(query + ";")
                rows = [
                    (parts[0], int(parts[1]), parts[2], parts[3], parts[4])
                    for line in out.splitlines()
                    if line.strip()
                    for parts in [line.split("|")]
                ]
                self.assertEqual(rows, expected_rows)

    def _run_zero_denominator_fails_gate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            j = os.path.join(tmp, "nocov.json")
            with open(j, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "mutations": [
                            {"location": {"file": "lib/u.ex", "line": 1}, "status": "no_coverage"},
                        ]
                    },
                    f,
                )
            p = os.path.join(tmp, "nocov.parquet")
            s = os.path.join(tmp, "nocov.tsv")
            muex_parquet.to_parquet(j, p, s)
            self.assertEqual(self._read_tsv(s)[1][-1], "0.0")

            with self.assertRaises(SystemExit) as ctx:
                muex_parquet.merge_parquets([p], os.path.join(tmp, "m.parquet"), os.path.join(tmp, "m.tsv"), fail_at=75.0)
            self.assertEqual(ctx.exception.code, 1)


@unittest.skipUnless(HAS_DUCKDB_PY, "duckdb python package not installed")
class TestParquetRoundTripPython(_RoundTripMixin, unittest.TestCase):
    def test_multi_shard_round_trip(self) -> None:
        self._run_round_trip()

    def test_zero_denominator_fails_gate(self) -> None:
        self._run_zero_denominator_fails_gate()


@unittest.skipUnless(HAS_DUCKDB_CLI, "duckdb CLI not installed")
class TestParquetRoundTripCli(_RoundTripMixin, unittest.TestCase):
    def test_multi_shard_round_trip_via_cli(self) -> None:
        with mock.patch.dict(sys.modules, {"duckdb": None}):
            self._run_round_trip()

    def test_zero_denominator_fails_gate_via_cli(self) -> None:
        with mock.patch.dict(sys.modules, {"duckdb": None}):
            self._run_zero_denominator_fails_gate()


if __name__ == "__main__":
    unittest.main()
