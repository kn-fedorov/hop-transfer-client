#!/usr/bin/env bash
# Runs every test: the engine, the command line, and the Mac app.
# Usage: scripts/test.sh [engine|servers|app|speed|all]   (default all; without speed)
# Real Wi-Fi loss has its own script, scripts/test-wifi.sh, as it turns Wi-Fi off.
#   engine   fast: no network, no servers
#   servers  against real SFTP, FTP, WebDAV and S3 servers started on this computer,
#            also over lines that blink, freeze and go silent
#   app      the Swift app
#   speed    how fast folders go over a slow line (prints a table)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WHAT="${1:-all}"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
cd "$ROOT"

if [[ "$WHAT" == engine || "$WHAT" == all ]]; then
    echo "==> Engine and command line"
    cargo test --no-fail-fast
fi

if [[ "$WHAT" == servers || "$WHAT" == speed || "$WHAT" == all ]]; then
    VENV="$ROOT/target/test-servers"
    LIST="$ROOT/tests/servers/requirements.txt"
    if ! cmp -s "$LIST" "$VENV/installed.txt"; then
        echo "==> Setting up the test servers (first run, or when their list changed)"
        PYTHON=""
        for p in python3 python3.14 python3.13 python3.12 python3.11 python3.10; do
            if "$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null; then PYTHON="$p"; break; fi
        done
        if [[ -z "$PYTHON" ]]; then
            echo "The test servers need Python 3.10 or later. macOS brings 3.9, so install a newer one first." >&2
            exit 1
        fi
        "$PYTHON" -m venv --clear "$VENV"
        "$VENV/bin/pip" install --quiet --disable-pip-version-check -r "$LIST"
        cp "$LIST" "$VENV/installed.txt"
    fi
    export HOP_TEST_PYTHON="$VENV/bin/python"
    if [[ "$WHAT" == speed ]]; then
        cargo test --release --test speed -- --ignored --nocapture
    else
        echo "==> Against real servers"
        cargo test --no-run --test servers --test cli --test protocols --test trouble
        # These mostly wait, so they go side by side.
        cargo test --test trouble -- --ignored & TROUBLE=$!
        cargo test --test cli -- --ignored & CLI=$!
        FAILED=0
        cargo test --no-fail-fast --test servers --test protocols -- --ignored || FAILED=1
        wait $TROUBLE || FAILED=1
        wait $CLI || FAILED=1
        [[ $FAILED == 0 ]]
    fi
fi

if [[ "$WHAT" == app || "$WHAT" == all ]]; then
    echo "==> Mac app"
    scripts/build-macos.sh debug >/dev/null
    # With the test servers set up, the app also tries its connection test on them.
    [[ -x "$ROOT/target/test-servers/bin/python" ]] && export HOP_TEST_PYTHON="$ROOT/target/test-servers/bin/python"
    scripts/test-app.sh
fi
