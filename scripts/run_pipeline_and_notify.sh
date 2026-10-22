#!/usr/bin/env bash
# Run EOD pipeline and send any new alerts to Telegram.
# Designed to run from cron — sources bashrc to pick up PATH and telegram-send config.

set -euo pipefail

# Load user environment so telegram-send config (~/.config/telegram-send.conf) is available
# shellcheck source=/dev/null
if [[ -f "$HOME/.bashrc" ]]; then
    source "$HOME/.bashrc"
fi

REPO="/home/fabien/Documents/OptionTrader"
VENV="$REPO/.venv"
TELEGRAM_SEND="$VENV/bin/telegram-send"
PYTHON="$VENV/bin/python"
LOG="$REPO/logs/pipeline_cron.log"
RUN_OUT="$REPO/logs/.pipeline_last_run.log"
TG_CONF="$HOME/.config/telegram-send.conf"

notify() {
    "$TELEGRAM_SEND" --config "$TG_CONF" "$1" || echo "WARN: telegram-send failed" >> "$LOG"
}

cd "$REPO"

echo "=== $(date) ===" >> "$LOG"

# Run the pipeline. Output goes to a side file first so the failure alert can
# quote the actual cause instead of only pointing at a log.
if ! OPTIONTRADER_CONFIG=config/config-v1.yaml "$PYTHON" scripts/run_pipeline.py > "$RUN_OUT" 2>&1; then
    cat "$RUN_OUT" >> "$LOG"
    REASON=$(grep -E '[A-Za-z_.]*(Error|Exception):' "$RUN_OUT" | tail -1 || true)
    if [[ -z "$REASON" ]]; then
        REASON=$(grep -v '^[[:space:]]*$' "$RUN_OUT" | tail -1 || true)
    fi
    notify "❌ OptionTrader pipeline FAILED

${REASON:-no error line found}

log: $LOG"
    exit 1
fi
cat "$RUN_OUT" >> "$LOG"
rm -f "$RUN_OUT"

# Fetch alerts from the latest snapshot using the configured storage backend.
# This previously hard-coded duckdb while config-v1 runs on postgres, so the
# query errored on every successful run and set -e killed the notification.
ALERTS=$("$PYTHON" - <<'EOF'
import os
import sys

sys.path.insert(0, os.getcwd())
os.environ.setdefault("OPTIONTRADER_CONFIG", "config/config-v1.yaml")

from src.db.connection import connect


def fmt(value, spec):
    return "n/a" if value is None else format(value, spec)


con = connect()
try:
    rows = con.execute("""
        SELECT a.alert_type, a.expiry_bucket, a.severity, a.zscore_mid,
               a.confidence_tier, a.regime_label, a.tradability_score
        FROM alerts a
        JOIN snapshots s ON s.snapshot_id = a.snapshot_id
        WHERE s.snapshot_id = (SELECT MAX(snapshot_id) FROM snapshots)
        ORDER BY a.severity DESC
    """).fetchall()
finally:
    con.close()

for r in rows:
    print(
        f"{r[0]} | {r[1]} | sev={fmt(r[2], '.1f')} z={fmt(r[3], '.2f')} | "
        f"{r[4]} | {r[5]} | trad={fmt(r[6], '.2f')}"
    )
EOF
) || {
    notify "⚠️ OptionTrader pipeline OK but the alert summary query FAILED — see $LOG"
    exit 1
}

if [[ -z "$ALERTS" ]]; then
    echo "No alerts on latest snapshot — no Telegram message sent." >> "$LOG"
    exit 0
fi

SNAPSHOT_DATE=$(date +"%Y-%m-%d")
MESSAGE="📊 OptionTrader — $SNAPSHOT_DATE

Alerts fired:
$ALERTS"

notify "$MESSAGE"
echo "Telegram notification sent." >> "$LOG"
