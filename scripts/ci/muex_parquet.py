#!/usr/bin/env python3
"""Convert Muex JSON reports to ZSTD Parquet and merge sharded Parquets."""

import argparse
import csv
import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections import defaultdict


def _sql_quote(path: str) -> str:
    return path.replace("'", "''")


def _run_duckdb_cli(sql: str) -> str:
    cli = shutil.which("duckdb")
    if not cli:
        raise SystemExit("Neither python 'duckdb' package nor 'duckdb' CLI is available")
    res = subprocess.run([cli, ":memory:", "-noheader", "-list", "-c", sql], capture_output=True, text=True)
    if res.returncode != 0:
        raise SystemExit(f"duckdb CLI failed: {res.stderr.strip()}")
    return res.stdout


def load_muex_json(input_json: str) -> dict:
    with open(input_json, encoding="utf-8") as f:
        raw = f.read()

    decoder = json.JSONDecoder()
    pos = 0
    while True:
        start = raw.find("{", pos)
        if start == -1:
            raise SystemExit(f"No valid Muex JSON report found in {input_json}")
        try:
            data, end = decoder.raw_decode(raw, start)
        except json.JSONDecodeError:
            pos = start + 1
            continue
        if isinstance(data, dict) and isinstance(data.get("mutations"), list):
            return data
        pos = end


def to_parquet(input_json: str, output_parquet: str, output_summary: str) -> None:
    try:
        import duckdb
    except ImportError:
        duckdb = None

    data = load_muex_json(input_json)

    mutations = data.get("mutations", [])
    rows = []
    by_file = defaultdict(lambda: defaultdict(int))

    for m in mutations:
        loc = m.get("location") or {}
        file_path = loc.get("file") or "unknown"
        line = int(loc.get("line") or 0)
        status = m.get("status") or "unknown"
        patch = m.get("patch") or {}
        rows.append(
            (
                file_path,
                line,
                status,
                m.get("mutator") or "",
                m.get("description") or "",
                patch.get("before") or "",
                patch.get("after") or "",
                int(m.get("duration_ms") or 0),
                m.get("error") or "",
            )
        )
        by_file[file_path][status] += 1

    os.makedirs(os.path.dirname(output_parquet) or ".", exist_ok=True)
    if duckdb is not None:
        con = duckdb.connect(":memory:")
        con.execute(
            """
            CREATE TABLE mutations (
                file VARCHAR,
                line INTEGER,
                status VARCHAR,
                mutator VARCHAR,
                description VARCHAR,
                before_code VARCHAR,
                after_code VARCHAR,
                duration_ms INTEGER,
                error VARCHAR
            )
            """
        )
        if rows:
            con.executemany("INSERT INTO mutations VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", rows)
        con.execute(f"COPY mutations TO '{_sql_quote(output_parquet)}' (FORMAT PARQUET, COMPRESSION ZSTD)")
        con.close()
    else:
        with tempfile.NamedTemporaryFile("w", suffix=".ndjson", delete=False, encoding="utf-8") as tf:
            ndjson_path = tf.name
            for r in rows:
                tf.write(
                    json.dumps(
                        {
                            "file": r[0],
                            "line": r[1],
                            "status": r[2],
                            "mutator": r[3],
                            "description": r[4],
                            "before_code": r[5],
                            "after_code": r[6],
                            "duration_ms": r[7],
                            "error": r[8],
                        }
                    )
                    + "\n"
                )
        try:
            if rows:
                sql = (
                    f"CREATE TABLE mutations AS SELECT "
                    f"CAST(file AS VARCHAR) AS file, CAST(line AS INTEGER) AS line, "
                    f"CAST(status AS VARCHAR) AS status, CAST(mutator AS VARCHAR) AS mutator, "
                    f"CAST(description AS VARCHAR) AS description, CAST(before_code AS VARCHAR) AS before_code, "
                    f"CAST(after_code AS VARCHAR) AS after_code, CAST(duration_ms AS INTEGER) AS duration_ms, "
                    f"CAST(error AS VARCHAR) AS error "
                    f"FROM read_json_auto('{_sql_quote(ndjson_path)}'); "
                    f"COPY mutations TO '{_sql_quote(output_parquet)}' (FORMAT PARQUET, COMPRESSION ZSTD);"
                )
            else:
                sql = (
                    "CREATE TABLE mutations (file VARCHAR, line INTEGER, status VARCHAR, mutator VARCHAR, "
                    "description VARCHAR, before_code VARCHAR, after_code VARCHAR, duration_ms INTEGER, error VARCHAR); "
                    f"COPY mutations TO '{_sql_quote(output_parquet)}' (FORMAT PARQUET, COMPRESSION ZSTD);"
                )
            _run_duckdb_cli(sql)
        finally:
            os.unlink(ndjson_path)

    write_summary_tsv(by_file, output_summary)


def write_summary_tsv(by_file: dict, path: str) -> None:
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, delimiter="\t")
        w.writerow(["file", "total", "killed", "survived", "timeout", "invalid", "equiv", "no_cov", "score%"])
        for file_path in sorted(by_file):
            c = by_file[file_path]
            k = c.get("killed", 0)
            s = c.get("survived", 0)
            t = c.get("timeout", 0) + c.get("timed_out", 0)
            inv = c.get("invalid", 0)
            eq = c.get("equivalent", 0)
            nc = c.get("no_coverage", 0)
            tot = k + s + t + inv + eq + nc
            denom = k + s + t
            score = round((k / denom) * 100, 2) if denom else 0.0
            w.writerow([file_path, tot, k, s, t, inv, eq, nc, score])


def merge_parquets(inputs: list[str], output_parquet: str, output_summary: str, fail_at: float) -> None:
    try:
        import duckdb
    except ImportError:
        duckdb = None

    if not inputs:
        raise SystemExit("No input parquet files provided")

    quoted = ", ".join(f"'{_sql_quote(p)}'" for p in inputs)
    os.makedirs(os.path.dirname(output_parquet) or ".", exist_ok=True)

    if duckdb is not None:
        con = duckdb.connect(":memory:")
        con.execute(f"CREATE TABLE merged AS SELECT * FROM read_parquet([{quoted}])")
        con.execute(f"COPY merged TO '{_sql_quote(output_parquet)}' (FORMAT PARQUET, COMPRESSION ZSTD)")
        rows = con.execute(
            """
            SELECT file, status, count(*) AS cnt
            FROM merged
            GROUP BY file, status
            """
        ).fetchall()
        con.close()
    else:
        sql = (
            f"CREATE TABLE merged AS SELECT * FROM read_parquet([{quoted}]); "
            f"COPY merged TO '{_sql_quote(output_parquet)}' (FORMAT PARQUET, COMPRESSION ZSTD); "
            "SELECT file, status, count(*) AS cnt FROM merged GROUP BY file, status;"
        )
        out = _run_duckdb_cli(sql)
        rows = []
        for line in out.splitlines():
            if not line.strip():
                continue
            parts = line.split("|")
            if len(parts) == 3:
                rows.append((parts[0], parts[1], int(parts[2])))

    by_file = defaultdict(lambda: defaultdict(int))
    totals = defaultdict(int)
    for file_path, status, cnt in rows:
        by_file[file_path][status] += cnt
        totals[status] += cnt

    write_summary_tsv(by_file, output_summary)

    k = totals.get("killed", 0)
    s = totals.get("survived", 0)
    t = totals.get("timeout", 0) + totals.get("timed_out", 0)
    nc = totals.get("no_coverage", 0)
    inv = totals.get("invalid", 0)
    eq = totals.get("equivalent", 0)
    denom = k + s + t
    score_low = (k / denom) * 100 if denom else 0.0
    score_high = ((k + t) / denom) * 100 if denom else 0.0

    print(
        f"Merged {len(inputs)} shards -> {output_parquet} | "
        f"Score: {score_low:.2f}%..{score_high:.2f}% "
        f"(killed={k}, survived={s}, timeout={t}, no_cov={nc}, invalid={inv}, equiv={eq})"
    )

    if score_low < fail_at:
        print(f"FAIL: Mutation score {score_low:.2f}% is below threshold {fail_at:.2f}%", file=sys.stderr)
        sys.exit(1)


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_to = sub.add_parser("to-parquet")
    p_to.add_argument("--input", required=True)
    p_to.add_argument("--parquet", required=True)
    p_to.add_argument("--summary", required=True)

    p_merge = sub.add_parser("merge")
    p_merge.add_argument("--inputs", nargs="+", required=True)
    p_merge.add_argument("--parquet", required=True)
    p_merge.add_argument("--summary", required=True)
    p_merge.add_argument("--fail-at", type=float, default=75.0)

    args = parser.parse_args()
    if args.cmd == "to-parquet":
        to_parquet(args.input, args.parquet, args.summary)
    elif args.cmd == "merge":
        merge_parquets(args.inputs, args.parquet, args.summary, args.fail_at)


if __name__ == "__main__":
    main()
