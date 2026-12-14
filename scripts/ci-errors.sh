#!/bin/sh
# Fetches a run's build-log artifact and prints the Swift/Clang errors, so a failure can be read without the
# truncated `gh run view --log`. usage: scripts/ci-errors.sh <run-id>
set -e
RUN=${1:?run id}
DIR=/workspace/scratch/logs/$RUN
rm -rf "$DIR"
mkdir -p "$DIR"
gh run download "$RUN" -R Sideb0t/Sidebot-ios -n build-log -D "$DIR" 2>/dev/null || true
if [ -f "$DIR/build-log.txt" ]; then
  grep -E "error:" "$DIR/build-log.txt" | grep -v "warning" | sed 's#/Users/runner/work/Sidebot-ios/Sidebot-ios/##' | sort -u | head -60
  echo "---"
  grep -c "error:" "$DIR/build-log.txt"
else
  echo "no build-log artifact (run may still be going or passed)"
fi
