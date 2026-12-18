#!/bin/bash
# Runs before every job on the host runners. A non-zero exit fails the job.
set -euo pipefail

min_free_gb=20

# Each runner handles one job at a time, so its own DerivedData is idle here.
case "${CI_DERIVED_DATA:-}" in
  */runners/*/derived-data)
    rm -rf "${CI_DERIVED_DATA:?}"
    mkdir -p "$CI_DERIVED_DATA"
    ;;
  *)
    echo "Unexpected CI_DERIVED_DATA: '${CI_DERIVED_DATA:-}'" >&2
    exit 1
    ;;
esac

# Sandboxed runners have their own TMPDIR. Old files are removed; recent ones may belong to the runner.
case "${TMPDIR:-}" in
  */runners/*/tmp/)
    mkdir -p "$TMPDIR"
    find "$TMPDIR" -mindepth 1 -maxdepth 1 -mtime +0 -exec rm -rf {} +
    ;;
esac

free_gb=$(df -g "$CI_DERIVED_DATA" | awk 'NR == 2 { print $4 }')
if [ "$free_gb" -lt "$min_free_gb" ]; then
  echo "Only ${free_gb} GB free on this Mac, need ${min_free_gb} GB." >&2
  exit 1
fi
