#!/bin/bash
# Collect Anthropic Batch results, then retrain ML models and cache forecasts.
# Scheduled ~7 hours after daily_update.sh (cron: 05:05 UTC).
# If batch not done yet, retries every 30 min up to 3 times.
# Training and forecasting run even if collecting fails, so the Detail page
# keeps getting fresh price-based forecasts when the Claude step is down.

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
set -euo pipefail

export DATABASE_PATH="$ROOT/pokieticker.db"
export PYTHONUNBUFFERED=1
if [ -f "$ROOT/.env" ]; then
  set -a
  . "$ROOT/.env"
  set +a
fi
MAIN_PYTHON="$ROOT/.venv311/bin/python"
if [ ! -x "$MAIN_PYTHON" ]; then
  MAIN_PYTHON="$ROOT/.venv/bin/python"
fi

RUN_ID=""
mark_failed() {
  local line_no="${1:-unknown}"
  local exit_code="${2:-1}"
  if [ -n "${RUN_ID}" ]; then
    "$MAIN_PYTHON" -m backend.automation.status fail \
      --run-id "$RUN_ID" \
      --message "batch_collect failed at line ${line_no} (exit ${exit_code})" >/dev/null 2>&1 || true
  fi
}
trap 'mark_failed ${LINENO} $?' ERR

LOG_DIR="$ROOT/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/collect_$(date +%Y%m%d).log"

echo "=== $(date) ===" >> "$LOG_FILE"
RUN_ID=$("$MAIN_PYTHON" -m backend.automation.status start --pipeline batch_collect --step check_batch --message "Checking batch status")

COLLECT_ERROR=0
MAX_RETRIES=3
RETRY_INTERVAL=1800  # 30 minutes

for i in $(seq 1 $MAX_RETRIES); do
    echo "[attempt $i/$MAX_RETRIES] Checking batch status..." >> "$LOG_FILE"
    "$MAIN_PYTHON" -m backend.automation.status update --run-id "$RUN_ID" --step check_batch --message "Checking batch status (attempt $i/$MAX_RETRIES)" >/dev/null

    # Run batch_collect — exits cleanly if still in_progress. A failure here
    # (API outage, no credit) must not stop training below.
    OUTPUT=$("$MAIN_PYTHON" -m backend.batch_collect 2>&1) || COLLECT_ERROR=1
    echo "$OUTPUT" >> "$LOG_FILE"

    if echo "$OUTPUT" | grep -q "All batch jobs already collected\|Batch completed"; then
        break
    fi

    if echo "$OUTPUT" | grep -q "still processing"; then
        if [ $i -lt $MAX_RETRIES ]; then
            echo "Batch still processing. Retrying in 30 min..." >> "$LOG_FILE"
            sleep $RETRY_INTERVAL
        fi
    else
        break
    fi
done

# Did today's batch get collected? Only used for the status message.
if "$MAIN_PYTHON" -c "
from backend.database import get_conn
conn = get_conn()
job = conn.execute(\"SELECT status FROM batch_jobs ORDER BY created_at DESC LIMIT 1\").fetchone()
conn.close()
exit(0 if job and job['status'] == 'collected' else 1)
" 2>/dev/null && [ "$COLLECT_ERROR" -eq 0 ]; then
    COLLECT_NOTE="news labels collected"
else
    COLLECT_NOTE="news labels NOT collected (see log)"
    echo "[WARN] Batch not collected; training on existing labels." >> "$LOG_FILE"
fi

echo "[ML] Retraining detail models..." >> "$LOG_FILE"
"$MAIN_PYTHON" -m backend.automation.status update --run-id "$RUN_ID" --step train_detail --message "Training detail models" >/dev/null
"$MAIN_PYTHON" -m backend.ml.train >> "$LOG_FILE" 2>&1
echo "[ML] Training complete." >> "$LOG_FILE"

echo "[ML] Generating cached detail forecasts..." >> "$LOG_FILE"
"$MAIN_PYTHON" -m backend.automation.status update --run-id "$RUN_ID" --step cache_detail_forecast --message "Caching detail forecasts" >/dev/null
"$MAIN_PYTHON" -m backend.ml.daily_forecast >> "$LOG_FILE" 2>&1
echo "[ML] Detail forecast cache complete." >> "$LOG_FILE"

# Keep the RAG index (Analysis agent search) current. Optional: a failure here
# must not mark the night as failed.
RAG_PYTHON="$ROOT/backend_analysis/venv/bin/python"
if [ -x "$RAG_PYTHON" ]; then
    echo "[RAG] Refreshing vector index..." >> "$LOG_FILE"
    "$MAIN_PYTHON" -m backend.automation.status update --run-id "$RUN_ID" --step refresh_rag --message "Refreshing RAG index" >/dev/null
    if (cd "$ROOT/backend_analysis" && nice -n 15 "$RAG_PYTHON" build_rag.py --collection news --days-back 10 \
          && nice -n 15 "$RAG_PYTHON" build_rag.py --collection analysis --force \
          && nice -n 15 "$RAG_PYTHON" build_rag.py --collection reports --force) >> "$LOG_FILE" 2>&1; then
        echo "[RAG] Index refreshed." >> "$LOG_FILE"
    else
        echo "[WARN] RAG refresh failed; index left as it was." >> "$LOG_FILE"
    fi
fi

"$MAIN_PYTHON" -m backend.automation.status finish --run-id "$RUN_ID" --message "Models retrained and forecasts cached; ${COLLECT_NOTE}" >/dev/null

echo "=== Done $(date) ===" >> "$LOG_FILE"
