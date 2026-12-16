#!/usr/bin/env bash
# Altertable entrypoint. Hosted DuckDB + Tantivy full-text (TNVYX).
set -euo pipefail
cd "$(dirname "$0")"

export ENGINE_NAME="Altertable"
export ENGINE_TAGS='["DuckDB","Altertable","Tantivy","BM25"]'
export SEARCHBENCH_QUERIES="${SEARCHBENCH_QUERIES:-queries.sql}"

exec ../lib/benchmark.sh "$@"
