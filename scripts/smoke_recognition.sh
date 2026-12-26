#!/usr/bin/env bash
set -euo pipefail

image="${1:-scannerserver-swift:development}"
docker run --rm --network none --user 12345:12345 \
  --tmpfs /work:rw,mode=0700,uid=12345,gid=12345 --workdir /work \
  --env SCAN_OUTPUT_DIR=/work --env OMP_THREAD_LIMIT=1 \
  --interactive "$image" /opt/ocrmypdf/bin/python - < tests/ocr/recognition.py
