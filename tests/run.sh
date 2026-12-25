#!/bin/bash
# ==============================================================================
#  web-watcher — local test suite
#
#  Runs script.sh against a local HTTP server (tests/server.py) so the tests
#  need no network access. Requires python3 and curl.
#
#  Usage: tests/run.sh [test_name ...]
#
#  Every test runs under each shell in $WW_TEST_SHELLS (default: bash from
#  PATH plus /bin/bash when it is a different binary) and each locale in
#  $WW_TEST_LOCALES (default: C fr_FR.UTF-8; missing fr_FR.UTF-8 is fatal).
#  Set WW_TEST_LOCALES=C to explicitly run without the decimal-comma locale.
# ==============================================================================

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/script.sh"
FIXTURES="$ROOT/tests/fixtures"

TMP=$(mktemp -d)
SERVE="$TMP/www"
HOOKS="$TMP/hooks"
mkdir -p "$SERVE" "$HOOKS"

# Every reported change also sends a desktop notification: swallow them, so
# running the suite does not flood the developer's screen.
mkdir -p "$TMP/desktop"
for tool in osascript notify-send; do
    printf '#!/bin/sh\nexit 0\n' > "$TMP/desktop/$tool"
    chmod +x "$TMP/desktop/$tool"
done
PATH="$TMP/desktop:$PATH"

SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null
        wait "$SERVER_PID" 2>/dev/null
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

# --- Local server -------------------------------------------------------------

PYTHON="${WW_TEST_PYTHON:-}"
if [ -z "$PYTHON" ]; then
    for candidate in python3 python; do
        if command -v "$candidate" > /dev/null 2>&1; then
            PYTHON="$candidate"
            break
        fi
    done
fi
if [ -z "$PYTHON" ]; then
    echo "FATAL: python3 is required to run the test suite" >&2
    exit 1
fi

"$PYTHON" "$ROOT/tests/server.py" "$SERVE" "$HOOKS" > "$TMP/port" 2> "$TMP/server.err" &
SERVER_PID=$!

# Wait for the server to print its port. A cold interpreter on a CI runner can
# take several seconds, so allow 30s, but give up at once if the process dies.
waited=0
while [ ! -s "$TMP/port" ]; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "FATAL: test server exited before printing its port" >&2
        echo "  interpreter: $PYTHON ($("$PYTHON" --version 2>&1))" >&2
        sed 's/^/  stderr: /' "$TMP/server.err" >&2
        exit 1
    fi
    if [ "$waited" -ge 300 ]; then
        echo "FATAL: test server did not print its port within 30s" >&2
        echo "  interpreter: $PYTHON ($("$PYTHON" --version 2>&1))" >&2
        sed 's/^/  stderr: /' "$TMP/server.err" >&2
        exit 1
    fi
    sleep 0.1
    waited=$((waited + 1))
done
PORT=$(cat "$TMP/port")
BASE="http://127.0.0.1:$PORT"

# --- Matrix -------------------------------------------------------------------

if [ -z "${WW_TEST_SHELLS:-}" ]; then
    WW_TEST_SHELLS="bash"
    if [ -x /bin/bash ] && [ "$(command -v bash)" != "/bin/bash" ]; then
        WW_TEST_SHELLS="bash /bin/bash"
    fi
fi
if [ -z "${WW_TEST_LOCALES:-}" ]; then
    # A locale with a decimal comma catches number-formatting bugs (awk/printf).
    if locale -a 2>/dev/null | grep -qi '^fr_FR\.utf-\{0,1\}8$'; then
        WW_TEST_LOCALES="C fr_FR.UTF-8"
    else
        echo "FATAL: locale fr_FR.UTF-8 not installed; set WW_TEST_LOCALES=C to explicitly skip decimal-comma tests" >&2
        exit 1
    fi
fi

# --- Assertions ---------------------------------------------------------------

PASS=0
FAIL=0
SKIP=0
RUN=0
CURRENT=""
OUT=""
RC=0

pass() { PASS=$((PASS + 1)); }

fail() {
    FAIL=$((FAIL + 1))
    printf '  FAIL [%s | %s] %s: %s\n' "$SH" "$LOC" "$CURRENT" "$1"
    if [ -n "$OUT" ]; then
        printf '%s\n' "$OUT" | head -30 | sed 's/^/      | /'
    fi
}

# skip <reason> — the test cannot run here; the caller then returns.
skip() {
    SKIP=$((SKIP + 1))
    printf '  SKIP %s (%s)\n' "$CURRENT" "$1"
}

assert_rc() {
    if [ "$RC" -eq "$1" ]; then pass; else fail "expected exit code $1, got $RC"; fi
}

assert_eq() {
    if [ "$1" = "$2" ]; then pass; else fail "expected '$2', got '$1'"; fi
}

assert_contains() {
    case "$1" in
        *"$2"*) pass ;;
        *) fail "expected to contain: $2" ;;
    esac
}

assert_not_contains() {
    case "$1" in
        *"$2"*) fail "expected NOT to contain: $2" ;;
        *) pass ;;
    esac
}

# --- Helpers ------------------------------------------------------------------

# Extract and call a pure script.sh function without HTTP, in a subshell under
# the current shell/locale so unit tests exercise the same matrix as ww.
# Functions it calls are listed in $WW_FN_DEPS (space-separated).
ww_fn() {
    local fn="$1" body dep
    shift
    # A plain assignment on purpose: bash 3.2 (the harness shell on macOS
    # runners) mis-parses a $( ) containing "()" when it is itself nested
    # inside a double-quoted argument, and brace-expands "{" there too.
    body=$(sed -n "/^$fn() [{]/,/^[}]/p" "$SCRIPT")
    for dep in ${WW_FN_DEPS:-}; do
        body="$body"$'\n'$(sed -n "/^$dep() [{]/,/^[}]/p" "$SCRIPT")
    done
    LC_ALL="$LOC" "$SH" -c 'set -euo pipefail; eval "$1"; shift; "$@"' ww_fn "$body" "$fn" "$@"
}

# Run script.sh under the current shell/locale; sets OUT (stdout+stderr) and RC.
# Killed after $WW_TEST_TIMEOUT seconds (RC=124) so a runaway loop fails
# instead of hanging the suite.
ww() {
    run_bg "$@"
    wait_bg "${WW_TEST_TIMEOUT:-20}"
}

# Run script.sh in the background; wait_bg collects OUT/RC (RC=124 on timeout).
BG_PID=""
run_bg() {
    LC_ALL="$LOC" "$SH" "$SCRIPT" --no-color --no-sound "$@" > "$TMP/bg.out" 2>&1 < /dev/null &
    BG_PID=$!
}

wait_bg() {
    local max_seconds="$1" i=0
    while kill -0 "$BG_PID" 2>/dev/null; do
        if [ "$i" -ge $((max_seconds * 10)) ]; then
            # SIGKILL: a script stuck in a foreground sleep defers SIGTERM.
            kill -KILL "$BG_PID" 2>/dev/null
            wait "$BG_PID" 2>/dev/null
            RC=124
            OUT=$(cat "$TMP/bg.out")
            return
        fi
        sleep 0.1
        i=$((i + 1))
    done
    wait "$BG_PID"
    RC=$?
    OUT=$(cat "$TMP/bg.out")
}

# Like run_bg, but with SIGINT restored to its default: a background job of a
# non-interactive shell starts with SIGINT ignored, and bash cannot trap a
# signal that was ignored on entry.
run_bg_int() {
    LC_ALL="$LOC" perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or die "exec: $!"' \
        "$SH" "$SCRIPT" --no-color --no-sound "$@" > "$TMP/bg.out" 2>&1 < /dev/null &
    BG_PID=$!
}

# Run script.sh with stdout on a pseudo-terminal (script(1): BSD/macOS or
# util-linux syntax), without the --no-color ww adds; sets OUT and RC.
ww_tty() {
    local cmd q arg
    if script --version 2>/dev/null | grep -q util-linux; then
        cmd="LC_ALL=$(printf '%q' "$LOC") $(printf '%q' "$SH") $(printf '%q' "$SCRIPT") --no-sound"
        for arg in "$@"; do
            printf -v q '%q' "$arg"
            cmd="$cmd $q"
        done
        OUT=$(script -qec "$cmd" /dev/null < /dev/null 2>&1)
        RC=$?
    else
        OUT=$(LC_ALL="$LOC" script -q /dev/null "$SH" "$SCRIPT" --no-sound "$@" < /dev/null 2>&1)
        RC=$?
    fi
}

# Wait (up to N seconds) for the background run's output to contain a string.
wait_for_output() {
    local text="$1" max_seconds="$2" i=0
    until grep -qF -- "$text" "$TMP/bg.out" 2>/dev/null; do
        if [ "$i" -ge $((max_seconds * 10)) ]; then return 1; fi
        sleep 0.1
        i=$((i + 1))
    done
    return 0
}

# Wait (up to N seconds) for a file to exist and be non-empty.
wait_for_file() {
    local file="$1" max_seconds="$2" i=0
    while [ ! -s "$file" ]; do
        if [ "$i" -ge $((max_seconds * 10)) ]; then return 1; fi
        sleep 0.1
        i=$((i + 1))
    done
    return 0
}

# Number of webhook requests recorded by the server.
hook_count() {
    find "$HOOKS" -name '*.json' | wc -l | tr -d ' '
}

# JSON field of the last recorded webhook request.
last_hook() {
    local latest
    latest=$(ls "$HOOKS"/*.json 2>/dev/null | tail -1)
    [ -n "$latest" ] || return 1
    "$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$latest" "$1"
}

# 0 if the last recorded webhook body is valid JSON.
last_hook_body_is_json() {
    local latest
    latest=$(ls "$HOOKS"/*.json 2>/dev/null | tail -1)
    [ -n "$latest" ] || return 1
    "$PYTHON" -c 'import json,sys; json.loads(json.load(open(sys.argv[1]))["body"])' "$latest" 2>/dev/null
}

# script.sh normalizes JSON with `jq .` only when jq keeps number literals
# (1.7+, see setup_json_normalize); with an older jq, JSON is compared as
# served. Same probe here, so expectations follow the installed jq.
JQ_NORMALIZES=false
if [ "$(printf '1234567890123456789\n' | jq . 2>/dev/null)" = 1234567890123456789 ]; then
    JQ_NORMALIZES=true
fi

# The text script.sh compares for a served JSON file.
as_compared_json() {
    if [ "$JQ_NORMALIZES" = true ]; then jq . "$1"; else cat "$1"; fi
}

# Change percentage of the price edit in a.json: 1 line of 14 once
# normalized, 1 of 11 as served.
if [ "$JQ_NORMALIZES" = true ]; then A_JSON_PCT="7.14"; else A_JSON_PCT="9.09"; fi

reset_fixtures() {
    rm -f "${SERVE:?}"/* "${HOOKS:?}"/* "$TMP/baseline"
    cp "$FIXTURES"/* "$SERVE/"
}

# --- Tests --------------------------------------------------------------------

t_help_shows_usage() {
    ww --help
    assert_rc 0
    assert_contains "$OUT" "Usage:"
    assert_contains "$OUT" "--once"
    assert_contains "$OUT" "--baseline-file"
    assert_contains "$OUT" "--ignore"
    assert_contains "$OUT" "--full-page"
}

t_missing_url_fails() {
    ww
    assert_rc 1
    assert_contains "$OUT" "No URL provided"
}

t_invalid_url_scheme_rejected() {
    ww ftp://example.com
    assert_rc 1
    assert_contains "$OUT" "must start with http"
}

t_unknown_option_rejected() {
    ww --bogus "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "Unknown option"
}

t_invalid_interval_rejected() {
    ww -i 0 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--interval must be an integer >= 1"
}

t_invalid_mode_rejected() {
    ww -m invalid "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "must be one of"
}

t_once_captures_baseline() {
    ww --once "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
}

t_once_says_whether_the_baseline_is_saved() {
    ww --once "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline not saved: add --baseline-file"
    assert_not_contains "$OUT" "Baseline saved"
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline saved. Next --once run will compare against it."
    assert_not_contains "$OUT" "not saved"
}

t_once_with_jq_filter() {
    ww --once -f '.price' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "10"
}

t_once_detects_change_and_updates_baseline() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    [ -s "$TMP/baseline" ] || fail "baseline file not written"

    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 2
    assert_contains "$OUT" "CHANGE DETECTED"
    assert_not_contains "$OUT" "syntax error"
    assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$SERVE/a.json")"
}

t_once_with_max_runs_keeps_exit_code() {
    ww --once -n 1 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0

    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    ww --once -n 1 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 2
    assert_contains "$OUT" "CHANGE DETECTED"
    assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$SERVE/a.json")"
}

t_once_no_change_exits_zero() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "No change"
}

t_diff_shows_removed_and_added_lines() {
    printf 'Price: 10 EUR\n' > "$SERVE/price.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/price.txt"
    assert_rc 0

    printf 'Price: 12 EUR\n' > "$SERVE/price.txt"
    ww --once --diff --baseline-file "$TMP/baseline" "$BASE/price.txt"
    assert_rc 2
    assert_contains "$OUT" "--- previous"
    assert_contains "$OUT" "+++ current"
    assert_contains "$OUT" "@@ -1 +1 @@"
    assert_contains "$OUT" "-Price: 10 EUR"
    assert_contains "$OUT" "+Price: 12 EUR"
    assert_eq "$(cat "$TMP/baseline")" "Price: 12 EUR"

    printf 'Price: 12 EUR\nIn stock\n' > "$SERVE/price.txt"
    ww --once --diff --baseline-file "$TMP/baseline" "$BASE/price.txt"
    assert_rc 2
    assert_contains "$OUT" "+In stock"

    printf 'Price: 12 EUR\n' > "$SERVE/price.txt"
    ww --once --diff --baseline-file "$TMP/baseline" "$BASE/price.txt"
    assert_rc 2
    assert_contains "$OUT" "-In stock"
}

t_webindex_detects_main_content_changes() {
    if ! command -v webindex >/dev/null 2>&1; then
        skip "webindex not installed"
        return
    fi
    printf '<html><body><nav>Menu A</nav><main><h1>Product</h1><p>Price: 10 EUR</p></main></body></html>\n' > "$SERVE/product.html"
    ww --once --baseline-file "$TMP/baseline" "$BASE/product.html"
    assert_rc 0
    assert_contains "$OUT" "Stripper:   webindex"
    local original
    original=$(cat "$TMP/baseline")

    sed 's/Menu A/Menu B/' "$SERVE/product.html" > "$SERVE/updated.html"
    mv "$SERVE/updated.html" "$SERVE/product.html"
    ww --once --baseline-file "$TMP/baseline" "$BASE/product.html"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "$original"

    sed 's/10 EUR/12 EUR/' "$SERVE/product.html" > "$SERVE/updated.html"
    mv "$SERVE/updated.html" "$SERVE/product.html"
    ww --once --diff --baseline-file "$TMP/baseline" "$BASE/product.html"
    assert_rc 2
    assert_contains "$OUT" "-Price: 10 EUR"
    assert_contains "$OUT" "+Price: 12 EUR"
    assert_contains "$(cat "$TMP/baseline")" "Price: 12 EUR"
    assert_not_contains "$(cat "$TMP/baseline")" "Menu B"

    ww --once --baseline-file "$TMP/baseline" "$BASE/product.html"
    assert_rc 0
}

t_change_percent_uses_decimal_point() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 2
    assert_contains "$OUT" "Change of ${A_JSON_PCT}% detected"
}

t_threshold_minor_change_not_notified() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    ww --once -p 50 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Minor change (${A_JSON_PCT}% < 50% threshold)"
    assert_not_contains "$OUT" "CHANGE DETECTED"
}

t_once_threshold_keeps_baseline_until_notified() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0

    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    ww --once -p 50 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Minor change"
    assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$FIXTURES/a.json")"

    ww --once -p 50 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Minor change"

    printf '{"totally": "different"}\n' > "$SERVE/a.json"
    ww --once -p 50 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 2
    assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$SERVE/a.json")"
}

t_threshold_major_change_notified() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    printf '{"totally": "different"}\n' > "$SERVE/a.json"
    ww --once -p 50 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 2
    assert_contains "$OUT" "CHANGE DETECTED"
}

t_continuous_mode_survives_a_change() {
    run_bg -i 1 -n 3 "$BASE/a.json"
    sleep 1.5
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    wait_bg 10
    assert_rc 0
    assert_contains "$OUT" "CHANGE DETECTED"
    assert_contains "$OUT" "Reached max runs (3)"
}

t_max_runs_stops_after_n_checks() {
    ww -i 1 -n 2 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Reached max runs (2)"
}

t_max_runs_counts_failed_fetches() {
    # Port 1 refuses connections: every fetch fails, -n must still stop the loop.
    run_bg -i 1 -n 2 --retries 1 --retry-delay 0 http://127.0.0.1:1/
    wait_bg 8
    assert_rc 1
    assert_contains "$OUT" "Reached max runs (2)"
    assert_contains "$OUT" "No successful fetch in 2 runs"
}

t_retries_zero_rejected() {
    ww --retries 0 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--retries must be an integer >= 1"
}

t_huge_integer_option_rejected() {
    ww -i 99999999999999999999 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--interval must be an integer >= 1"
    assert_not_contains "$OUT" "integer expression expected"

    ww -n 99999999999999999999 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--max-runs must be an integer >= 0"
    assert_not_contains "$OUT" "integer expression expected"

    ww --once -i 999999999 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
}

t_non_integer_options_rejected() {
    ww --retries abc "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--retries must be an integer >= 1"
    ww -n abc "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--max-runs must be an integer >= 0"
    ww --timeout 0 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--timeout must be an integer >= 1"
    ww --retry-delay -1 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--retry-delay must be an integer >= 0"
}

# Assertions shared by the HTML stripper tests: $1 is the extracted text.
check_stripped_page() {
    assert_contains "$1" "Hello"
    assert_contains "$1" "Product"
    assert_contains "$1" "€"
    assert_contains "$1" "'quoted'"
    assert_not_contains "$1" "<"
    assert_not_contains "$1" "var"
    assert_not_contains "$1" "Date.now"
    assert_not_contains "$1" "nonce"
    assert_not_contains "$1" "href"
    assert_not_contains "$1" "color:"
    assert_not_contains "$1" "comment"
    assert_not_contains "$1" "&euro;"
    assert_not_contains "$1" "&#x27;"
}

t_webindex_backend() {
    if ! command -v webindex >/dev/null 2>&1; then
        skip "webindex not installed"
        return
    fi
    ww --once -m website --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "Stripper:   webindex"
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Title"
    assert_contains "$text" "Item A"
    assert_contains "$text" "Chocolate cookies: 10 EUR"
    assert_contains "$text" "The General Data Privacy Regulation (GDPR) in the European Union"
    assert_not_contains "$text" "NavWord"
    assert_not_contains "$text" "Accept all cookies"

    rm -f "$TMP/baseline"
    ww --once -m website --full-page --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$(cat "$TMP/baseline")" "NavWord"
    assert_contains "$(cat "$TMP/baseline")" "Accept all cookies"
}

t_webindex_fallback_when_missing() {
    mkdir -p "$TMP/shim" "$TMP/extract-tmp"
    cat > "$TMP/shim/webindex" <<'EOF'
#!/bin/sh
echo 'partial failed extraction'
echo 'unknown flag' >&2
exit 2
EOF
    chmod +x "$TMP/shim/webindex"
    local before after text
    before=$(find "$TMP/extract-tmp" -name 'ww.*' | wc -l)
    WW_HTML_STRIPPER=webindex PATH="$TMP/shim:$PATH" TMPDIR="$TMP/extract-tmp" \
        ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    assert_contains "$OUT" "[WARN] webindex extract failed (exit 2), falling back to perl"
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Hello"
    assert_contains "$text" "Product"
    assert_not_contains "$text" "partial failed extraction"
    after=$(find "$TMP/extract-tmp" -name 'ww.*' | wc -l)
    assert_eq "$after" "$before"

    rm -f "$TMP/baseline"
    WW_HTML_STRIPPER=webindex PATH="$TMP/shim:$PATH" TMPDIR="$TMP/extract-tmp" \
        ww --once -m website --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_not_contains "$(cat "$TMP/baseline")" "Accept all cookies"

    rm -f "$TMP/baseline"
    WW_HTML_STRIPPER=webindex PATH="$TMP/shim:$PATH" TMPDIR="$TMP/extract-tmp" \
        ww --once -m website --full-page --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "[WARN] webindex extract failed"
    assert_contains "$(cat "$TMP/baseline")" "NavWord"
    assert_contains "$(cat "$TMP/baseline")" "Accept all cookies"
    after=$(find "$TMP/extract-tmp" -name 'ww.*' | wc -l)
    assert_eq "$after" "$before"
    rm -f "$TMP/shim/webindex"
}

t_webindex_forced_when_present() {
    if ! command -v webindex >/dev/null 2>&1; then
        skip "webindex not installed"
        return
    fi
    WW_HTML_STRIPPER=webindex ww --once -m website --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "Stripper:   webindex"
    assert_contains "$(cat "$TMP/baseline")" "# Title"
}

t_webindex_fallback_without_perl() {
    mkdir -p "$TMP/nopath" "$TMP/extract-tmp"
    local tool text
    # Exercise a genuinely missing webindex and perl, keeping only the
    # commands needed by the CLI (and the shell used by the test matrix).
    for tool in bash curl sed grep awk tr cat mktemp rm mv date sleep diff wc mkdir jq; do
        ln -sf "$(command -v "$tool")" "$TMP/nopath/$tool"
    done
    WW_HTML_STRIPPER=webindex PATH="$TMP/nopath" TMPDIR="$TMP/extract-tmp" \
        ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    assert_contains "$OUT" "[WARN] webindex extract failed (exit 127), falling back to sed"
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Hello"
    assert_contains "$text" "Product"
    assert_eq "$(find "$TMP/extract-tmp" -name 'ww.*' | wc -l | tr -d ' ')" "0"
}

t_verbose_does_not_pollute_baseline() {
    ww --once -v -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_not_contains "$text" "[DEBUG]"
    assert_not_contains "$text" "stripper"
    assert_contains "$OUT" "[DEBUG] HTML stripper"
}

t_ignore_drops_lines_in_website_mode() {
    ww --once -m website --ignore 'ago|points' --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_not_contains "$text" "minutes ago"
    assert_contains "$text" "Item A"
}

t_ignore_applies_in_api_mode() {
    ww --once --ignore '"rating"' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_not_contains "$text" "rating"
    assert_contains "$text" '"price": 10'
}

t_filter_selecting_nothing_warns() {
    local filter
    printf '{"items":[{"id":1,"price":null},{"id":0,"name":"null value"}]}\n' > "$SERVE/items.json"
    for filter in '.nope' '.items[].nope' '.items[] | select(.id == 9)' '.items[0].price'; do
        ww --once -m api -f "$filter" "$BASE/items.json"
        assert_rc 0
        assert_contains "$OUT" "jq filter selected nothing"
    done
    for filter in '.items[].id' '.items[1].name' '.items[1].id' '.items[] | .price, .id'; do
        ww --once -m api -f "$filter" "$BASE/items.json"
        assert_rc 0
        assert_not_contains "$OUT" "jq filter selected nothing"
    done
    # Selected values disappearing is still a change.
    printf '1\n' > "$TMP/baseline"
    ww --once -m api -f '.nope' --baseline-file "$TMP/baseline" "$BASE/items.json"
    assert_rc 2
    assert_contains "$OUT" "jq filter selected nothing"
}

t_ignore_applies_after_jq_filter() {
    ww --once -f '{price, rating}' --ignore '"rating"' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_not_contains "$text" "rating"
    assert_contains "$text" '"price": 10'
    assert_not_contains "$text" "vendor"
}

t_ignore_changes_not_notified() {
    ww --once -m website --ignore 'ago' --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    sed 's/posted 3 minutes ago/posted 9 minutes ago/' "$FIXTURES/blocks.html" > "$SERVE/blocks.html"
    ww --once -m website --ignore 'ago' --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "No change"

    sed -e 's/posted 3 minutes ago/posted 9 minutes ago/' -e 's/Item A/Item Z/' "$FIXTURES/blocks.html" > "$SERVE/blocks.html"
    ww --once -m website --ignore 'ago' --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 2
}

t_ignore_shown_in_config() {
    ww --once --ignore a --ignore b "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Ignore:     2 pattern(s)"
}

t_ignore_applies_when_selector_not_found() {
    # No match is an empty selection, still stripped and filtered as usual;
    # the full page is never compared in its place.
    ww --once -m website -s 'missing-selector' --ignore 'ago' --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "Selector pattern not found"
    local text
    text=$(cat "$TMP/baseline")
    assert_eq "$text" ""
    assert_not_contains "$text" "<html>"

    ww --once -m website -s 'missing-selector' --ignore 'ago' --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "No change"
}

t_ignore_multiple_patterns_keep_non_utf8_content() {
    printf 'abc\377\376def\ndrop one\n-drop two\nKeep\n' > "$SERVE/bin.dat"
    ww --once --ignore '^drop' --ignore '-drop' --baseline-file "$TMP/baseline" "$BASE/bin.dat"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "$(printf 'abc\377\376def\nKeep')"
}

t_ignore_invalid_regex_rejected() {
    printf 'Existing baseline\n' > "$TMP/baseline"
    cp "$TMP/baseline" "$TMP/baseline.before"
    ww --once --ignore '[' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "invalid regular expression"
    if cmp -s "$TMP/baseline.before" "$TMP/baseline"; then pass; else fail "baseline changed"; fi
}

t_ignore_filter_failure_preserves_baseline() {
    mkdir -p "$TMP/shim"
    local real_grep
    real_grep=$(command -v grep)
    cat > "$TMP/shim/grep" <<'EOF'
#!/bin/sh
if [ "$1" = -avE ]; then exit 2; fi
exec "$WW_REAL_GREP" "$@"
EOF
    chmod +x "$TMP/shim/grep"
    printf 'Existing baseline\n' > "$TMP/baseline"
    cp "$TMP/baseline" "$TMP/baseline.before"
    WW_REAL_GREP="$real_grep" PATH="$TMP/shim:$PATH" \
        ww --once --ignore 'rating' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "ignore filter failed (grep exit 2)"
    if cmp -s "$TMP/baseline.before" "$TMP/baseline"; then pass; else fail "baseline changed"; fi
    rm -f "$TMP/shim/grep"
}

t_ignore_can_drop_all_lines() {
    ww --once --ignore '.*' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" ""
    ww --once --ignore '.*' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "No change"
}

t_website_mode_one_line_per_block() {
    # This exact plain-heading format belongs to the legacy stripper.
    WW_HTML_STRIPPER=perl ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    local expected
    expected=$(cat <<'EOF'
Hello
Price: 10 € © 'quoted'
Product
Visible
EOF
)
    assert_eq "$(cat "$TMP/baseline")" "$expected"
}

t_consent_filter_keeps_prose_mentioning_cookies() {
    local stripper text
    for stripper in perl sed; do
        rm -f "$TMP/baseline"
        WW_HTML_STRIPPER="$stripper" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/blocks.html"
        assert_rc 0
        text=$(cat "$TMP/baseline")
        assert_contains "$text" "Chocolate cookies: 10 EUR"
        assert_contains "$text" "The General Data Privacy Regulation (GDPR) in the European Union"
        assert_not_contains "$text" "Accept all cookies"
    done
}

t_chrome_blocks_removed_by_default() {
    # Legacy stripping removes every header/aside; webindex isolates main
    # content using its own policy (covered by t_webindex_backend).
    WW_HTML_STRIPPER="${WW_HTML_STRIPPER:-perl}" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "Page:       main content (use --full-page to keep chrome)"
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Title"
    assert_contains "$text" "Item A"
    assert_not_contains "$text" "NavWord"
    assert_not_contains "$text" "HeaderWord"
    assert_not_contains "$text" "FooterWord"
    assert_not_contains "$text" "AsideWord"
    assert_contains "$text" "Chocolate cookies: 10 EUR"
    assert_contains "$text" "The General Data Privacy Regulation (GDPR) in the European Union"
    assert_not_contains "$text" "Accept all cookies"
}

t_full_page_keeps_chrome() {
    ww --once -m website --full-page --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    assert_contains "$OUT" "Page:       full page"
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Title"
    assert_contains "$text" "Item A"
    assert_contains "$text" "NavWord"
    assert_contains "$text" "HeaderWord"
    assert_contains "$text" "FooterWord"
    assert_contains "$text" "AsideWord"
    assert_contains "$text" "Accept all cookies"
}

t_sed_fallback_chrome_blocks_removed_by_default() {
    WW_HTML_STRIPPER="sed" t_chrome_blocks_removed_by_default
}

t_sed_fallback_full_page_keeps_chrome() {
    WW_HTML_STRIPPER="sed" t_full_page_keeps_chrome
}

t_website_mode_blocks_fixture() {
    # Shared legacy expectation; the sed wrapper can still select sed.
    WW_HTML_STRIPPER="${WW_HTML_STRIPPER:-perl}" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/blocks.html"
    assert_rc 0
    local expected
    expected=$(cat <<'EOF'
Title
Paragraph one continues here and ends.
Item A
Item B
second line
Row 1 Cell A
Row 1 Cell B
Row 2 Cell A
Row 2 Cell B
posted 3 minutes ago
See the link now
Chocolate cookies: 10 EUR
The General Data Privacy Regulation (GDPR) in the European Union
EOF
)
    assert_eq "$(cat "$TMP/baseline")" "$expected"
    assert_eq "$(LC_ALL=C grep -c "$(printf '\t')" "$TMP/baseline")" "0"
    assert_eq "$(LC_ALL=C grep -c '^ \| $' "$TMP/baseline")" "0"
}

t_website_mode_strips_scripts_styles_and_tags() {
    ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    check_stripped_page "$text"
    assert_contains "$text" "©"          # numeric entity &#169;
    assert_not_contains "$text" "&#"
}

t_website_mode_strips_tags_with_quoted_angle_brackets() {
    # A ">" inside a quoted attribute value must not end the tag early,
    # otherwise the rest of the attribute leaks into the compared text.
    ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Visible"
    assert_not_contains "$text" "parts"
    assert_not_contains "$text" "template"
    assert_not_contains "$text" "meta"
}

t_markup_in_an_attribute_opens_no_block() {
    local stripper
    printf '%s\n' '<div data-template="<nav>">Price 10</div><nav>menu</nav>' \
        "<div data-note='<!-- '>Stock 5</div><p title=it's>Open</p>" > "$SERVE/template.html"
    for stripper in perl sed; do
        rm -f "$TMP/baseline"
        WW_HTML_STRIPPER="$stripper" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/template.html"
        assert_rc 0
        assert_eq "$(cat "$TMP/baseline")" "$(printf 'Price 10\nStock 5\nOpen')"
    done
}

t_perl_stripper_script_containing_comment_opener() {
    WW_HTML_STRIPPER=perl ww --once -m website --baseline-file "$TMP/baseline" "$BASE/tricky.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Price"
    assert_contains "$text" "Important"
    assert_contains "$text" "Tail"
    assert_not_contains "$text" "x()"
    assert_not_contains "$text" "<!--"
    assert_not_contains "$(tr '\n' ' ' < "$TMP/baseline")" "1 < 2"
}

t_entities_decoded_once() {
    # Perl preserves invalid numeric entities; webindex replaces them.
    WW_HTML_STRIPPER=perl ww --once -m website --baseline-file "$TMP/baseline" "$BASE/tricky.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "&lt;"
    assert_contains "$(tr '\n' ' ' < "$TMP/baseline")" "Price: 5 &lt; 10"
    assert_not_contains "$(tr '\n' ' ' < "$TMP/baseline")" "Price: 5 < 10"
    assert_contains "$text" "$(printf '\360\237\230\200')"
    assert_contains "$text" "&#1114112;"
    assert_contains "$text" "&#xD800;"
    assert_contains "$text" "&#57343;"
}

t_website_mode_sed_fallback_strips_scripts_styles_and_tags() {
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    check_stripped_page "$(cat "$TMP/baseline")"
}

t_sed_fallback_one_line_per_block() {
    # The fallback decoder supports &copy;, but not arbitrary numeric entities.
    sed 's/&#169;/\&copy;/g' "$FIXTURES/page.html" > "$SERVE/page.html"
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    local expected
    expected=$(cat <<'EOF'
Hello
Price: 10 € © 'quoted'
Product
Visible
EOF
)
    assert_eq "$(cat "$TMP/baseline")" "$expected"
}

t_sed_fallback_unclosed_comment_keeps_text() {
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/tricky.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Tail"
    assert_not_contains "$text" "<!--"
}

t_sed_fallback_self_closing_svg_keeps_content() {
    printf '%s\n' '<p>Before</p><svg viewBox="0 0 10 10"/><p>Stock: 4</p>' > "$SERVE/svg.html"
    local stripper text
    for stripper in sed perl; do
        rm -f "$TMP/baseline"
        WW_HTML_STRIPPER="$stripper" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/svg.html"
        assert_rc 0
        text=$(cat "$TMP/baseline")
        assert_contains "$text" "Before"
        assert_contains "$text" "Stock: 4"
    done
}

# assert_stripped_to <html> <text> [strippers] — text extracted from a page
# given as one line of HTML, by both legacy strippers unless told otherwise.
assert_stripped_to() {
    local html="$1" expected="$2" strippers="${3:-perl sed}" stripper
    printf '%s\n' "$html" > "$SERVE/names.html"
    for stripper in $strippers; do
        rm -f "$TMP/baseline"
        WW_HTML_STRIPPER="$stripper" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/names.html"
        assert_rc 0
        assert_eq "$stripper: $(cat "$TMP/baseline")" "$stripper: $expected"
    done
}

t_custom_elements_are_not_chrome() {
    assert_stripped_to '<body><nav-bar>x</nav-bar><main><p>Price 10</p></main><nav>menu</nav></body>' \
        "$(printf 'x\nPrice 10')"
    assert_stripped_to '<body><header-menu>x</header-menu><p>Price 10</p><header>h</header></body>' \
        "$(printf 'x\nPrice 10')"
    assert_stripped_to '<head-line>x</head-line><p>Price 10</p><head><title>t</title></head>' \
        "$(printf 'x\nPrice 10')"
    # perl skips the head as a block, which <body-text> does not end.
    assert_stripped_to '<head><body-text>x</body-text></head><body><p>Price 10</p></body>' "Price 10" perl
}

t_custom_closing_tag_does_not_close_chrome() {
    assert_stripped_to '<header><header-menu>x</header-menu><b>chrome</b></header><p>Price 10</p>' "Price 10"
}

t_self_closing_svg_opens_no_block() {
    assert_stripped_to '<p><svg class="a"/>Price 10 <svg><path/></svg></p>' "Price 10"
    assert_stripped_to '<p><svg data-a="1>2" />Price 10 <svg data-a="/>">drawing</svg></p>' "Price 10"
    # "/" means nothing on other tags: the code goes on until </script>.
    assert_stripped_to '<p>Price 10</p><script src="x"/>code</script>' "Price 10"
}

t_self_closing_script_or_style_leaks_nothing() {
    assert_stripped_to '<head><title>t</title><script src="x"/>code</script><style/>css</style></head><body><p>Price 10</p></body>' \
        "Price 10"
    assert_stripped_to '<body><script src="x"/>code</script><p>Price 10</p><style/>css</style></body>' "Price 10"
}

t_unbalanced_quote_in_a_tag_keeps_page() {
    # An inch mark: this quote opens no value, so it must not hide the next ">".
    assert_stripped_to '<head><meta name="description" content="15.6" laptop"><title>t</title></head><body><p class="a">Price 10</p><p class="b">Stock 4</p></body>' \
        "$(printf 'Price 10\nStock 4')"
    assert_stripped_to '<body><img alt="15.6" laptop"><p class="a">Price 10</p><p class="b">Stock 4</p></body>' \
        "$(printf 'Price 10\nStock 4')"
}

t_quoted_values_protect_angle_brackets() {
    assert_stripped_to '<p><a title = "a > b">Price</a> <a title=  '"'c > d'"' href=x>10</a></p>' "Price 10"
    assert_stripped_to "$(printf '<p><a title=\n"a > b">Price</a> <a title\n=\n'"'c > d'"'>10</a></p>')" "Price 10"
}

t_omitted_head_end_tag_keeps_body() {
    printf '%s\n' '<!doctype html><html><head><title>Store</title><body><p>Stock: 4</p></body></html>' > "$SERVE/head.html"
    local stripper text
    for stripper in perl sed; do
        rm -f "$TMP/baseline"
        WW_HTML_STRIPPER="$stripper" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/head.html"
        assert_rc 0
        text=$(cat "$TMP/baseline")
        assert_contains "$text" "Stock: 4"
        assert_not_contains "$text" "Store"
    done
}

t_omitted_head_and_body_tags_keep_text() {
    # Both </head> and <body> may be omitted.
    assert_stripped_to '<!doctype html><head><title>t</title><p>Price 10</p>' "Price 10"
    assert_stripped_to '<!doctype html><head><title>t</title><header>menu</header><p>Price 10</p>' "Price 10"
}

t_sed_fallback_blocks_fixture() {
    WW_HTML_STRIPPER="sed" t_website_mode_blocks_fixture
}

t_sed_fallback_record_and_window_boundaries() {
    # Move each delimiter through a window edge; quoted tags, comments and
    # raw closing tags must also keep their state across input records.
    "$PYTHON" - "$SERVE/boundaries.html" <<'PY'
import sys
with open(sys.argv[1], "wb") as page:
    for padding in range(4070, 4100):
        page.write(b' ' * padding + b'<p>1 < 2 <a\n title="a > b">Caf\xe9</a>\n'
                   b'continues</p><!--' + b'x' * padding + b'-->\n'
                   b'<ScRiPt>' + b'x' * padding + b'</sCrIpT\n>\n'
                   b'<div data-note=\'' + b'x' * padding + b'>\nquoted\'>Tail</div>\n')
PY
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/boundaries.html"
    assert_rc 0
    local expected i
    expected=$(
        i=0
        while [ "$i" -lt 30 ]; do
            printf '1 < 2 Caf\351 continues\nTail\n'
            i=$((i + 1))
        done
    )
    assert_eq "$(cat "$TMP/baseline")" "$expected"
}

t_sed_fallback_custom_closing_tag_across_window_edge() {
    # Move </header-menu>, then the real </header>, through a window edge. A
    # record may also end right after the name.
    "$PYTHON" - "$SERVE/edges.html" <<'PY'
import sys
with open(sys.argv[1], "wb") as page:
    for padding in range(4060, 4100):
        pad = b'x' * padding
        page.write(b'<header>' + pad + b'</header-menu>chrome' + pad + b'</header><p>Price</p>\n'
                   b'<header>' + pad + b'</header\n><p>Stock</p>\n')
PY
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/edges.html"
    assert_rc 0
    local expected i
    expected=$(
        i=0
        while [ "$i" -lt 40 ]; do
            printf 'Price\nStock\n'
            i=$((i + 1))
        done
    )
    assert_eq "$(cat "$TMP/baseline")" "$expected"
}

t_sed_fallback_quoted_value_across_window_edge() {
    # Move the "=" and the quote after it to each side of a window edge. The
    # long name is there because a tag is only split 16 bytes after its start.
    "$PYTHON" - "$SERVE/quotes.html" <<'PY'
import sys
name = b'data-' + b'n' * 30
with open(sys.argv[1], "wb") as page:
    for padding in range(4040, 4100):
        for value in (b'="a > b"', b' = "a > b"', b"='a > b'", b'=\n"a > b"'):
            page.write(b'<p>' + b' ' * padding + b'<a ' + name + value + b'>Price</a></p>\n')
PY
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/quotes.html"
    assert_rc 0
    assert_eq "$(grep -cx 'Price' "$TMP/baseline")" "240"
    assert_eq "$(sort -u "$TMP/baseline")" "Price"
}

t_sed_fallback_script_with_comment_opener() {
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/tricky.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Price"
    assert_contains "$text" "Important"
    assert_not_contains "$text" "x()"
    assert_not_contains "$(tr '\n' ' ' < "$TMP/baseline")" "1 < 2"
}

t_sed_fallback_is_linear_on_large_page() {
    # One long record also catches repeated copying/scanning of its suffix.
    "$PYTHON" - "$SERVE/big.html" <<'PY'
import sys
with open(sys.argv[1], "w") as page:
    for n in range(20000):
        page.write('<div class="row"><a href="/i/{0}">Item {0}</a> '
                   '<script>var x = {0};</script><p>Text {0} &amp; more</p></div>'.format(n))
    page.write('\n')
PY
    local start elapsed text
    start=$(date +%s)
    WW_HTML_STRIPPER="sed" WW_TEST_TIMEOUT=60 ww --once -m website --baseline-file "$TMP/baseline" "$BASE/big.html"
    elapsed=$(($(date +%s) - start))
    assert_rc 0
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Item 19999"
    assert_not_contains "$text" "var x"
    printf '  Large sed page [%s | %s]: %s s\n' "$SH" "$LOC" "$elapsed"
    if [ "$elapsed" -lt 15 ]; then pass; else fail "large sed page took ${elapsed}s (expected < 15s)"; fi
}

t_website_mode_ignores_script_only_changes() {
    ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    sed 's/abc123/zzz999/' "$FIXTURES/page.html" > "$SERVE/page.html"
    ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_rc 0
    assert_contains "$OUT" "No change"
}

# Run a --once baseline then a changed --once with the given extra options,
# so a notification is sent on the second run.
trigger_change() {
    ww --once --baseline-file "$TMP/baseline" "$@"
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    ww --once --baseline-file "$TMP/baseline" "$@"
}

t_json_escape_control_chars() {
    local input escaped
    input=$(printf 'a\033b\010c\001d\ttab\nnl"q\\bs')
    escaped=$(ww_fn json_escape "$input")
    if printf '%s' "$escaped" | "$PYTHON" -c '
import json,sys
v = json.loads(sys.stdin.read())
assert v == sys.argv[1], repr(v)
' "$input"; then pass; else fail "control characters did not round-trip through JSON"; fi
    assert_contains "$escaped" '\u001b'
    assert_contains "$escaped" '\u0008'

    # Include every non-NUL C0 character, with a suffix to preserve newlines.
    input=$(printf '\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037end')
    escaped=$(ww_fn json_escape "$input")
    if printf '%s' "$escaped" | "$PYTHON" -c '
import json,sys
v = json.loads(sys.stdin.read())
assert v == sys.argv[1], repr(v)
' "$input"; then pass; else fail "full C0 range did not round-trip through JSON"; fi

    # High bytes must remain untouched, even when invalid in the active locale.
    input=$(printf '\200\303\251\377')
    assert_eq "$(ww_fn json_escape "$input")" "\"$input\""
}

t_slack_webhook_sends_valid_json() {
    # A URL with quotes and a backslash must not break the JSON payload.
    trigger_change --slack "$BASE/hook/slack" "$BASE/a.json?q=\"x\"\\y"
    assert_rc 2
    assert_eq "$(hook_count)" "1"
    assert_contains "$(last_hook path)" "/hook/slack"
    assert_contains "$(last_hook content_type)" "application/json"
    if last_hook_body_is_json; then pass; else fail "Slack body is not valid JSON: $(last_hook body)"; fi
    assert_contains "$(last_hook body)" "Change Detected"
    assert_contains "$(last_hook body)" "a.json?q="
    assert_not_contains "$OUT" "[WARN]"
}

t_discord_webhook_sends_valid_json() {
    trigger_change --discord "$BASE/hook/discord" "$BASE/a.json?q=\"x\"\\y"
    assert_rc 2
    assert_eq "$(hook_count)" "1"
    assert_contains "$(last_hook path)" "/hook/discord"
    if last_hook_body_is_json; then pass; else fail "Discord body is not valid JSON: $(last_hook body)"; fi
    assert_contains "$(last_hook body)" "Change Detected"
    assert_not_contains "$OUT" "[WARN]"
}

t_webhook_http_error_is_reported() {
    trigger_change --slack "$BASE/hook/fail-slack" --discord "$BASE/hook/fail-discord" "$BASE/a.json"
    assert_rc 2
    assert_eq "$(hook_count)" "2"
    assert_contains "$OUT" "[WARN] Slack notification failed"
    assert_contains "$OUT" "[WARN] Discord notification failed"
}

t_telegram_sends_full_message_urlencoded() {
    # "&" in the URL must stay inside the text field, "_" must not need escaping.
    WW_TELEGRAM_API="$BASE" trigger_change --telegram-token "123:abc" --telegram-chat "42" \
        "$BASE/a.json?x=1&y=my_value"
    assert_rc 2
    assert_eq "$(hook_count)" "1"
    assert_contains "$(last_hook path)" "/bot123:abc/sendMessage"
    local text
    text=$("$PYTHON" -c 'import sys,urllib.parse; q=urllib.parse.parse_qs(sys.stdin.read()); print(q["chat_id"][0]); print(q["text"][0])' <<< "$(last_hook body)")
    assert_contains "$text" "42"
    assert_contains "$text" "Change Detected"
    assert_contains "$text" "a.json?x=1&y=my_value"
    assert_not_contains "$OUT" "[WARN]"
}

t_telegram_http_error_is_reported() {
    WW_TELEGRAM_API="$BASE" trigger_change --telegram-token "fail" --telegram-chat "42" "$BASE/a.json"
    assert_rc 2
    assert_contains "$OUT" "[WARN] Telegram notification failed"
}

# Build an ISO-8859-1 page (bytes that are invalid in a UTF-8 locale).
write_latin1_page() {
    printf '<html><body><h1>Caf\351 du Commerce</h1>\n<p>Pr\350s de la gare \340 c\364t\351 &euro;</p>\n<script>var x = 1 < 2;</script>\n</body></html>\n' > "$SERVE/latin1.html"
}

t_website_mode_keeps_non_utf8_content() {
    write_latin1_page
    ww --once -m website --baseline-file "$TMP/baseline" "$BASE/latin1.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Commerce"
    assert_contains "$text" "gare"
    assert_contains "$text" "Caf"
    assert_not_contains "$text" "var"
    assert_not_contains "$text" "<"
}

t_website_mode_sed_fallback_keeps_non_utf8_content() {
    write_latin1_page
    WW_HTML_STRIPPER="sed" ww --once -m website --baseline-file "$TMP/baseline" "$BASE/latin1.html"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "Commerce"
    assert_contains "$text" "gare"
    assert_not_contains "$text" "var"
    assert_not_contains "$text" "<"
}

t_non_utf8_content_is_kept() {
    # Invalid UTF-8 bytes must not make grep treat the response as binary.
    printf 'abc\377\376def\nghi\n' > "$SERVE/bin.dat"
    ww --once --baseline-file "$TMP/baseline" "$BASE/bin.dat"
    assert_rc 0
    local text
    text=$(cat "$TMP/baseline")
    assert_contains "$text" "abc"
    assert_contains "$text" "def"
    assert_contains "$text" "ghi"
    assert_not_contains "$text" "Binary file"
}

t_continuous_mode_updates_baseline_file_on_change() {
    run_bg -i 1 -n 3 --baseline-file "$TMP/baseline" "$BASE/a.json"
    wait_for_file "$TMP/baseline" 5 || fail "baseline file not written on first run"
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    wait_bg 10
    assert_rc 0
    assert_contains "$OUT" "CHANGE DETECTED"
    assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$SERVE/a.json")"
}

t_notify_channels_listed_with_separator() {
    ww --once --slack "$BASE/hook/slack" --discord "$BASE/hook/discord" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Notify:     Slack, Discord"
}

t_content_looking_like_echo_option_is_kept() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/dash.txt"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "-n"
}

t_retry_delay_zero_accepted() {
    ww --once --retry-delay 0 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
}

t_sigterm_stops_quiet_watch_promptly() {
    run_bg -q -i 60 "$BASE/a.json"
    wait_for_output "Baseline captured" 5 || fail "baseline not captured"
    sleep 0.3
    kill -TERM "$BG_PID"
    wait_bg 2
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
}

# script.sh with a connection probe every second instead of every ten.
fast_probe_script() {
    sed 's/^RECONNECT_INTERVAL=.*/RECONNECT_INTERVAL=1/' "$ROOT/script.sh" > "$TMP/fast.sh"
    printf '%s' "$TMP/fast.sh"
}

t_check_resumes_when_the_connection_is_back() {
    local port pid SCRIPT
    SCRIPT=$(fast_probe_script)
    mkdir -p "$TMP/late"
    printf 'stock 5\n' > "$TMP/late/page.txt"
    printf 'stock 0\n' > "$TMP/baseline"
    port=$("$PYTHON" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    run_bg -i 60 -n 2 --retries 1 --log "$TMP/net.log" --baseline-file "$TMP/baseline" \
        "http://user:pw@127.0.0.1:$port/page.txt"
    if wait_for_output "Connection lost" 5; then pass; else fail "loss not reported"; fi
    # Not http.server: like server.py, without the reverse-DNS lookup that
    # delays it for up to a minute on macOS runners.
    (cd "$TMP/late" && exec "$PYTHON" -c 'import sys, http.server, socketserver
socketserver.TCPServer.allow_reuse_address = True
address = ("127.0.0.1", int(sys.argv[1]))
socketserver.TCPServer(address, http.server.SimpleHTTPRequestHandler).serve_forever()' "$port") \
        > "$TMP/late.log" 2>&1 &
    pid=$!
    wait_bg 20
    kill "$pid"
    wait "$pid" 2>/dev/null
    assert_rc 0
    assert_contains "$OUT" "Connection is back"
    assert_contains "$OUT" "CHANGE DETECTED"
    assert_contains "$(cat "$TMP/net.log")" "OFFLINE"
    assert_contains "$(cat "$TMP/net.log")" "ONLINE"
    assert_contains "$(cat "$TMP/late.log")" "HEAD / "
    rm -rf "$TMP/late" "$TMP/net.log"
}

t_connection_probes_keep_the_interval_and_max_runs() {
    # Still down after 3 s: two checks, not one per probe.
    local SCRIPT started=$SECONDS
    SCRIPT=$(fast_probe_script)
    ww -i 3 -n 2 --retries 1 http://127.0.0.1:1/
    if [ $((SECONDS - started)) -ge 2 ]; then pass; else fail "the interval was cut short"; fi
    assert_rc 1
    assert_contains "$OUT" "Connection lost"
    assert_contains "$OUT" "No successful fetch in 2 runs"
    assert_eq "$(printf '%s\n' "$OUT" | grep -c 'All 1 attempts failed')" 2
}

t_http_error_is_no_connection_loss() {
    local SCRIPT
    SCRIPT=$(fast_probe_script)
    run_bg -i 60 --retries 1 "$BASE/missing.json"
    wait_for_output "All 1 attempts failed" 5 || fail "failure not reported"
    sleep 2.5
    kill -TERM "$BG_PID"
    wait_bg 2
    assert_rc 0
    assert_not_contains "$OUT" "Connection"
    assert_eq "$(printf '%s\n' "$OUT" | grep -c 'All 1 attempts failed')" 1
}

t_sigterm_during_connection_loss() {
    run_bg -i 60 --retries 1 http://127.0.0.1:1/
    wait_for_output "Connection lost" 5 || fail "loss not reported"
    sleep 0.3
    kill -TERM "$BG_PID"
    wait_bg 2
    assert_rc 0
    assert_contains "$OUT" "Stopped watching"
}

t_sigterm_during_retry_delay() {
    # Port 1 refuses connections; the watcher sits in a 30s retry delay.
    run_bg -i 60 --retries 3 --retry-delay 30 http://127.0.0.1:1/
    wait_for_output "Request failed (attempt 1/3)" 5 || fail "first attempt not reported"
    sleep 0.3
    kill -TERM "$BG_PID"
    wait_bg 2
    assert_rc 0
    assert_contains "$OUT" "Stopped watching"
}

t_once_interrupted_exit_code() {
    # A cron job or an agent must not read an interrupted check as "no change".
    run_bg --once --retries 2 --retry-delay 30 http://127.0.0.1:1/
    wait_for_output "Request failed (attempt 1/2)" 5 || fail "first attempt not reported"
    sleep 0.3
    kill -TERM "$BG_PID"
    wait_bg 2
    assert_rc 143

    run_bg_int --once --retries 2 --retry-delay 30 http://127.0.0.1:1/
    wait_for_output "Request failed (attempt 1/2)" 5 || fail "first attempt not reported"
    sleep 0.3
    kill -INT "$BG_PID"
    wait_bg 2
    assert_rc 130

    # Continuous mode: Ctrl+C is the normal way to stop, so it exits 0.
    run_bg_int -i 60 "$BASE/a.json"
    wait_for_output "Baseline captured" 5 || fail "baseline not captured"
    sleep 0.3
    kill -INT "$BG_PID"
    wait_bg 2
    assert_rc 0
}

t_interrupt_leaves_no_temp_files() {
    if ! command -v webindex >/dev/null 2>&1; then
        skip "webindex not installed"
        return
    fi
    mkdir -p "$TMP/extract-tmp"
    TMPDIR="$TMP/extract-tmp" run_bg -i 60 -m website "$BASE/page.html"
    wait_for_output "Baseline captured" 10 || fail "baseline not captured"
    kill -TERM "$BG_PID"
    wait_bg 2
    assert_rc 0
    assert_eq "$(find "$TMP/extract-tmp" -mindepth 1 | wc -l | tr -d ' ')" "0"
}

t_removed_scratch_dir_is_recreated() {
    # Temp cleaners remove what looks old, under a watch that runs for weeks.
    rm -rf "$TMP/scratch"
    mkdir -p "$TMP/scratch"
    TMPDIR="$TMP/scratch" run_bg -i 2 -n 3 --retries 1 "$BASE/a.json"
    wait_for_output "Baseline captured" 10 || fail "baseline not captured"
    rm -rf "$TMP/scratch"/ww.*
    wait_bg 20
    assert_rc 0
    assert_contains "$OUT" "Check #2 — No change"
    assert_contains "$OUT" "Check #3 — No change"
    assert_not_contains "$OUT" "Request failed"
    assert_eq "$(find "$TMP/scratch" -mindepth 1 | wc -l | tr -d ' ')" "0"
    rm -rf "$TMP/scratch"
}

t_no_countdown_when_not_a_tty() {
    # Cron, agents and "> file" capture stdout: no countdown, no carriage return.
    ww -i 1 -n 2 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "No change"
    assert_not_contains "$OUT" "Next check"
    assert_not_contains "$OUT" "$(printf '\r')"
}

t_backslashes_in_user_input_printed_verbatim() {
    ww --once -s 'price\b' "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" 'Selector:   price\b'
    assert_not_contains "$OUT" "$(printf '\b')"

    trigger_change "$BASE/a.json?q=a\tb"
    assert_rc 2
    assert_contains "$OUT" 'URL:        '"$BASE"'/a.json?q=a\tb'
    assert_contains "$OUT" 'detected on '"$BASE"'/a.json?q=a\tb'
    assert_not_contains "$OUT" "$(printf '\t')"
}

t_change_box_is_aligned() {
    trigger_change "$BASE/a.json"
    assert_rc 2
    local widths
    widths=$(printf '%s\n' "$OUT" | "$PYTHON" -c '
import sys, unicodedata
for line in sys.stdin.buffer.read().decode("utf-8").splitlines():
    if line[:1] in ("╔", "║", "╚"):
        print(sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in line))
' | sort -u)
    assert_eq "$widths" "64"
}

t_telegram_requires_token_and_chat() {
    ww --once --telegram-token "123:abc" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "Telegram needs both a bot token and a chat ID"
    assert_not_contains "$OUT" "Starting watch"

    ww --once --telegram-chat 42 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "Telegram needs both a bot token and a chat ID"
}

t_threshold_above_100_rejected() {
    ww --once -p 150 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "between 0 and 100"
    ww --once -p 100.5 "$BASE/a.json"
    assert_rc 1
    ww --once -p 100 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Threshold:  100%"
}

t_uppercase_scheme_accepted() {
    ww --once "HTTP://127.0.0.1:$PORT/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
    ww --once "Ftp://127.0.0.1:$PORT/a.json"
    assert_rc 1
    assert_contains "$OUT" "must start with http"
}

t_invalid_selector_rejected() {
    printf 'Existing baseline\n' > "$TMP/baseline"
    ww --once -s '[' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--selector: invalid pattern"
    assert_not_contains "$OUT" "Starting watch"
    assert_eq "$(cat "$TMP/baseline")" "Existing baseline"
}

t_invalid_jq_filter_rejected_at_startup() {
    printf 'Existing baseline\n' > "$TMP/baseline"
    ww --once -f '.[' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--filter: invalid jq expression"
    assert_not_contains "$OUT" "Starting watch"
    assert_eq "$(cat "$TMP/baseline")" "Existing baseline"

    # A valid filter that fails only at run time is not rejected up front.
    ww --once -f '.price | error' "$BASE/a.json"
    assert_not_contains "$OUT" "invalid jq expression"
}

t_missing_jq_install_hint() {
    mkdir -p "$TMP/nojq"
    local tool
    for tool in bash curl sed grep awk tr cat mktemp rm mv date sleep diff wc mkdir perl; do
        ln -sf "$(command -v "$tool")" "$TMP/nojq/$tool"
    done
    PATH="$TMP/nojq" ww --once -f '.price' "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "Missing required dependencies: jq (required for --filter)"
    assert_not_contains "$OUT" "install jq ("
    if [[ "$OSTYPE" == darwin* ]]; then
        if printf '%s\n' "$OUT" | grep -qx '  brew install jq'; then pass; else fail "expected '  brew install jq'"; fi
    fi
}

t_log_in_missing_dir_created() {
    ww --once -l "$TMP/new/logs/ww.log" --baseline-file "$TMP/new/state/base.txt" \
        --snapshot-dir "$TMP/new/snaps" "$BASE/a.json"
    assert_rc 0
    assert_not_contains "$OUT" "No such file"
    [ -s "$TMP/new/logs/ww.log" ] && pass || fail "log file not written"
    [ -s "$TMP/new/state/base.txt" ] && pass || fail "baseline file not written"
    [ -d "$TMP/new/snaps" ] && pass || fail "snapshot dir not created"
    rm -rf "$TMP/new"
}

t_unwritable_log_fails_before_fetch() {
    # The parent "directory" is a regular file: mkdir -p fails even as root.
    printf 'x\n' > "$TMP/notadir"
    ww --once -l "$TMP/notadir/ww.log" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--log: cannot write"
    assert_not_contains "$OUT" "Starting watch"
    assert_not_contains "$OUT" "Baseline captured"

    ww --once --baseline-file "$TMP/notadir/base.txt" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--baseline-file: cannot write"
    assert_not_contains "$OUT" "Baseline captured"

    ww --once --snapshot-dir "$TMP/notadir/snaps" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--snapshot-dir: cannot write"
    rm -f "$TMP/notadir"
}

t_empty_baseline_file_treated_as_absent() {
    # mktemp or touch pre-creates an empty file: that is no baseline yet.
    : > "$TMP/baseline"
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
    assert_not_contains "$OUT" "CHANGE DETECTED"
    [ -s "$TMP/baseline" ] && pass || fail "baseline not written"
}

t_baseline_write_leaves_no_temp_file() {
    mkdir -p "$TMP/state"
    ww --once --baseline-file "$TMP/state/base.txt" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(ls -A "$TMP/state")" "base.txt"
    rm -rf "$TMP/state"
}

t_jq_failure_on_error_page_keeps_baseline() {
    # An API that answers 200 with an HTML error page must not be compared
    # raw: no false alert, no baseline overwritten, no second alert after.
    local error_page='<html><body><h1>502 Bad Gateway</h1></body></html>'
    ww --once -f '.price' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "10"

    printf '%s\n' "$error_page" > "$SERVE/a.json"
    ww --once -f '.price' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "jq filter failed"
    assert_not_contains "$OUT" "CHANGE DETECTED"
    assert_eq "$(cat "$TMP/baseline")" "10"

    cp "$FIXTURES/a.json" "$SERVE/a.json"
    ww --once -f '.price' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "No change"

    # A failing first run captures no baseline at all.
    rm -f "$TMP/baseline"
    printf '%s\n' "$error_page" > "$SERVE/a.json"
    ww --once -f '.price' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    assert_not_contains "$OUT" "Baseline captured"
    [ -e "$TMP/baseline" ] && fail "baseline written from an error page" || pass
}

t_jq_failure_in_continuous_mode_not_notified() {
    run_bg -i 1 -n 3 -f '.price' --slack "$BASE/hook/slack" -l "$TMP/ww.log" \
        --baseline-file "$TMP/baseline" "$BASE/a.json"
    wait_for_file "$TMP/baseline" 5 || fail "baseline file not written on first run"
    printf '<html><body>Maintenance</body></html>\n' > "$SERVE/a.json"
    wait_bg 10
    assert_rc 0
    assert_contains "$OUT" "jq filter failed"
    assert_contains "$OUT" "Reached max runs (3)"
    assert_not_contains "$OUT" "CHANGE DETECTED"
    assert_eq "$(hook_count)" "0"
    assert_eq "$(cat "$TMP/baseline")" "10"
    assert_contains "$(cat "$TMP/ww.log")" "FILTER_FAILED"
    rm -f "$TMP/ww.log"
}

t_selector_disappearing_is_a_change() {
    printf 'Widget\nSold out\nFooter\n' > "$SERVE/stock.txt"
    ww --once -s 'Sold out' --baseline-file "$TMP/baseline" "$BASE/stock.txt"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "Sold out"

    printf 'Widget\nIn stock\nFooter\n' > "$SERVE/stock.txt"
    ww --once -s 'Sold out' --baseline-file "$TMP/baseline" "$BASE/stock.txt"
    assert_rc 2
    assert_contains "$OUT" "Selector pattern not found"
    assert_contains "$OUT" "CHANGE DETECTED"

    ww --once -s 'Sold out' --baseline-file "$TMP/baseline" "$BASE/stock.txt"
    assert_rc 0
    assert_contains "$OUT" "No change"
}

t_selector_matches_non_utf8_page() {
    printf 'caf\351 price 10\nother\n' > "$SERVE/page.latin1"
    ww --once -s price --baseline-file "$TMP/baseline" "$BASE/page.latin1"
    assert_rc 0
    assert_not_contains "$OUT" "Selector pattern not found"
    assert_eq "$(cat "$TMP/baseline")" "$(printf 'caf\351 price 10')"

    printf 'caf\351 price 12\nother\n' > "$SERVE/page.latin1"
    ww --once -s price --baseline-file "$TMP/baseline" "$BASE/page.latin1"
    assert_rc 2

    # A bad byte before thousands of good lines: nothing stops reading early.
    { printf 'caf\351\n'; seq 200000; echo "price 10"; } > "$SERVE/page.latin1"
    rm -f "$TMP/baseline"
    ww --once -s PRICE --baseline-file "$TMP/baseline" "$BASE/page.latin1"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "price 10"
}

t_selector_folds_accented_letters() {
    # Case folding beyond ASCII needs a UTF-8 locale, on a page that is UTF-8.
    printf 'Widget \303\211PUIS\303\211\nFooter\n' > "$SERVE/stock.txt"
    ww --once -s "$(printf '\303\251puis\303\251')" --baseline-file "$TMP/baseline" "$BASE/stock.txt"
    assert_rc 0
    case "$LOC" in
        *UTF-8) assert_eq "$(cat "$TMP/baseline")" "$(printf 'Widget \303\211PUIS\303\211')" ;;
        *) assert_contains "$OUT" "Selector pattern not found" ;;
    esac

    # One stray byte in the page: its own line is matched, the others still
    # fold, in page order and without duplicates.
    printf '%s\n' "$(printf '\303\211PUIS\303\211 1')" other "$(printf '\351 \303\251puis\303\251 2')" \
        "$(printf '\303\251puis\303\251 3')" > "$SERVE/stock.txt"
    rm -f "$TMP/baseline"
    ww --once -s "$(printf '\303\251puis\303\251')" --baseline-file "$TMP/baseline" "$BASE/stock.txt"
    assert_rc 0
    case "$LOC" in
        *UTF-8) assert_eq "$(cat "$TMP/baseline")" \
            "$(printf '\303\211PUIS\303\211 1\n\351 \303\251puis\303\251 2\n\303\251puis\303\251 3')" ;;
        *) assert_eq "$(cat "$TMP/baseline")" \
            "$(printf '\351 \303\251puis\303\251 2\n\303\251puis\303\251 3')" ;;
    esac
}

t_selector_reads_characters_beside_a_stray_byte() {
    # Two characters in UTF-8, three bytes: only the malformed line is matched on bytes.
    printf 'ID:\303\251\nID:ab\ncaf\351\nID:\351b\n' > "$SERVE/stock.txt"
    ww --once -s '^ID:..$' --baseline-file "$TMP/baseline" "$BASE/stock.txt"
    assert_rc 0
    case "$LOC" in
        *UTF-8) assert_eq "$(cat "$TMP/baseline")" "$(printf 'ID:ab\nID:\351b')" ;;
        *) assert_contains "$(cat "$TMP/baseline")" "ID:ab" ;;
    esac
}

t_minified_json_change_percent_is_per_field() {
    if [ "$JQ_NORMALIZES" = false ]; then
        skip "jq < 1.7: no JSON normalization"
        return
    fi
    # Minified JSON is one line: without normalization any change is 100%.
    printf '{"a":1,"b":2,"c":3,"d":4}\n' > "$SERVE/m.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/m.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "$(printf '{\n  "a": 1,\n  "b": 2,\n  "c": 3,\n  "d": 4\n}')"

    printf '{"a":1,"b":2,"c":3,"d":5}\n' > "$SERVE/m.json"
    ww --once -p 50 --baseline-file "$TMP/baseline" "$BASE/m.json"
    assert_rc 0
    assert_contains "$OUT" "Minor change (16.67% < 50% threshold)"

    ww --once --diff --baseline-file "$TMP/baseline" "$BASE/m.json"
    assert_rc 2
    assert_contains "$OUT" '-  "d": 4'
    assert_contains "$OUT" '+  "d": 5'
}

t_json_key_order_kept() {
    if [ "$JQ_NORMALIZES" = false ]; then
        skip "jq < 1.7: no JSON normalization"
        return
    fi
    printf '{"z":1,"a":2}\n' > "$SERVE/order.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/order.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "$(printf '{\n  "z": 1,\n  "a": 2\n}')"
}

t_json_with_html_body_kept_raw() {
    # A JSON Content-Type on a body that is not JSON: compare it raw.
    printf '<html><body>Oops</body></html>\n' > "$SERVE/a.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "<html><body>Oops</body></html>"

    # Not normalized outside a JSON Content-Type either.
    printf '{"a":1}\n' > "$SERVE/raw.txt"
    rm -f "$TMP/baseline"
    ww --once --baseline-file "$TMP/baseline" "$BASE/raw.txt"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" '{"a":1}'
}

t_json_large_integer_change_detected() {
    # Normalization must never hide a change: jq 1.6 prints numbers as
    # doubles, turning both IDs below into 1234567890123456800.
    printf '{"id":1234567890123456789}\n' > "$SERVE/big.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/big.json"
    assert_rc 0
    assert_contains "$(cat "$TMP/baseline")" "1234567890123456789"
    printf '{"id":1234567890123456790}\n' > "$SERVE/big.json"
    ww --once --baseline-file "$TMP/baseline" "$BASE/big.json"
    assert_rc 2
    assert_contains "$OUT" "CHANGE DETECTED"
}

t_json_kept_raw_with_lossy_jq() {
    # A jq that rounds large integers (1.6 and older) is not used to normalize.
    mkdir -p "$TMP/lossy"
    cat > "$TMP/lossy/jq" <<'EOF'
#!/bin/sh
input=$(cat)
if [ "$input" = 1234567890123456789 ]; then echo 1234567890123456800; exit 0; fi
printf '%s\n' "$input" | exec "$WW_REAL_JQ" "$@"
EOF
    chmod +x "$TMP/lossy/jq"
    WW_REAL_JQ="$(command -v jq)" PATH="$TMP/lossy:$PATH" \
        ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "$(cat "$FIXTURES/a.json")"
    # --filter still works with such a jq.
    rm -f "$TMP/baseline"
    WW_REAL_JQ="$(command -v jq)" PATH="$TMP/lossy:$PATH" \
        ww --once -f .price --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "10"
    rm -rf "$TMP/lossy"
}

t_json_kept_raw_without_jq() {
    mkdir -p "$TMP/nojq"
    local tool
    for tool in bash curl sed grep awk tr cat mktemp rm mv date sleep diff wc mkdir perl; do
        ln -sf "$(command -v "$tool")" "$TMP/nojq/$tool"
    done
    PATH="$TMP/nojq" ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "$(cat "$FIXTURES/a.json")"
}

t_continuous_mode_resumes_baseline() {
    ww --once --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"

    # The change happened while no watcher ran: the first check reports it.
    ww -i 1 -n 1 --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Resumed baseline from $TMP/baseline"
    assert_contains "$OUT" "CHANGE DETECTED"
    assert_not_contains "$OUT" "Baseline captured"
    assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$SERVE/a.json")"
}

t_webhooks_from_env_vars() {
    # Secrets can stay out of the command line (shell history, ps, crontab).
    WW_SLACK_WEBHOOK="$BASE/hook/slack-env" WW_DISCORD_WEBHOOK="$BASE/hook/discord-env" \
        WW_TELEGRAM_TOKEN="123:env" WW_TELEGRAM_CHAT_ID="42" WW_TELEGRAM_API="$BASE" \
        trigger_change "$BASE/a.json"
    assert_rc 2
    assert_contains "$OUT" "Notify:     Slack, Discord, Telegram"
    assert_eq "$(hook_count)" "3"
    local paths
    paths=$(cat "$HOOKS"/*.json)
    assert_contains "$paths" "/hook/slack-env"
    assert_contains "$paths" "/hook/discord-env"
    assert_contains "$paths" "/bot123:env/sendMessage"
    assert_not_contains "$OUT" "[WARN]"

    # Command-line options win over the environment.
    rm -f "${HOOKS:?}"/* "$TMP/baseline"
    cp "$FIXTURES/a.json" "$SERVE/a.json"
    WW_SLACK_WEBHOOK="$BASE/hook/slack-env" trigger_change --slack "$BASE/hook/slack-cli" "$BASE/a.json"
    assert_rc 2
    assert_eq "$(hook_count)" "1"
    assert_contains "$(last_hook path)" "/hook/slack-cli"

    # Telegram from the environment still needs both values.
    WW_TELEGRAM_TOKEN="123:env" ww --once "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "Telegram needs both a bot token and a chat ID"
}

t_webhook_url_not_in_curl_argv() {
    # Webhook URLs and the Telegram token are secrets: any local user can read
    # a process's argv with ps, so they must reach curl another way.
    mkdir -p "$TMP/shim"
    cat > "$TMP/shim/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$WW_CURL_ARGV_LOG"
exec "$WW_REAL_CURL" "$@"
EOF
    chmod +x "$TMP/shim/curl"
    : > "$TMP/curl-argv.log"
    WW_REAL_CURL="$(command -v curl)" WW_CURL_ARGV_LOG="$TMP/curl-argv.log" PATH="$TMP/shim:$PATH" \
        WW_TELEGRAM_API="$BASE" trigger_change --slack "$BASE/hook/slack-SECRET1" \
        --discord "$BASE/hook/discord-SECRET2" --telegram-token "123:SECRET3" --telegram-chat 42 \
        "$BASE/a.json"
    assert_rc 2
    assert_eq "$(hook_count)" "3"
    assert_not_contains "$OUT" "[WARN]"
    local argv
    argv=$(cat "$TMP/curl-argv.log")
    assert_contains "$argv" "a.json"
    assert_not_contains "$argv" "SECRET1"
    assert_not_contains "$argv" "SECRET2"
    assert_not_contains "$argv" "SECRET3"
    rm -f "$TMP/shim/curl" "$TMP/curl-argv.log"
}

t_curl_config_quote() {
    assert_eq "$(ww_fn curl_config_quote 'http://h/a"b\c')" '"http://h/a\"b\\c"'
}

t_change_box_printed_before_webhooks() {
    # A slow or failing webhook must not delay the terminal report.
    trigger_change --slack "$BASE/hook/fail-slack" "$BASE/a.json"
    assert_rc 2
    local box warn
    box=$(printf '%s\n' "$OUT" | grep -n 'CHANGE DETECTED' | head -1 | cut -d: -f1)
    warn=$(printf '%s\n' "$OUT" | grep -n 'Slack notification failed' | head -1 | cut -d: -f1)
    if [ -n "$box" ] && [ -n "$warn" ] && [ "$box" -lt "$warn" ]; then pass; else fail "box at line '$box', warning at line '$warn'"; fi
}

t_no_sound_silences_macos_notification() {
    if [[ "$OSTYPE" != darwin* ]]; then
        skip "macOS only"
        return
    fi
    mkdir -p "$TMP/shim"
    cat > "$TMP/shim/osascript" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$WW_OSASCRIPT_LOG"
EOF
    chmod +x "$TMP/shim/osascript"
    : > "$TMP/osascript.log"
    # ww always passes --no-sound.
    WW_OSASCRIPT_LOG="$TMP/osascript.log" PATH="$TMP/shim:$PATH" trigger_change "$BASE/a.json"
    assert_rc 2
    assert_contains "$(cat "$TMP/osascript.log")" "display notification"
    assert_not_contains "$(cat "$TMP/osascript.log")" "sound name"

    : > "$TMP/osascript.log"
    cp "$FIXTURES/a.json" "$SERVE/a.json"
    WW_OSASCRIPT_LOG="$TMP/osascript.log" PATH="$TMP/shim:$PATH" LC_ALL="$LOC" \
        "$SH" "$SCRIPT" --no-color --once --baseline-file "$TMP/baseline" "$BASE/a.json" > /dev/null 2>&1
    assert_contains "$(cat "$TMP/osascript.log")" 'sound name "Glass"'
    rm -f "$TMP/shim/osascript" "$TMP/osascript.log"
}

t_body_line_starting_with_delimiter_kept() {
    # The body is never mistaken for curl's status trailer.
    printf 'first\n__WW_DELIM_7f3a9e__HTTP_CODE:500\n__WW_DELIM_7f3a9e__CONTENT_TYPE:text/html\nlast\n' > "$SERVE/delim.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/delim.txt"
    assert_rc 0
    assert_contains "$OUT" "HTTP 200"
    assert_eq "$(cat "$TMP/baseline")" "$(cat "$SERVE/delim.txt")"
}

t_sizes_reported_in_bytes() {
    # Under fr_FR.UTF-8, ${#var} counts "é" as one character, not two bytes.
    printf 'caf\303\251\n' > "$SERVE/cafe.txt"
    ww --once "$BASE/cafe.txt"
    assert_rc 0
    assert_contains "$OUT" "HTTP 200, 5 bytes"

    ww --once -X POST -d "$(printf 'caf\303\251')" "$BASE/hook/body"
    assert_rc 0
    assert_contains "$OUT" "Body:       (5 bytes)"
}

t_change_percent_counts_lines() {
    printf 'a\nb\nc\nd\n' > "$SERVE/lines.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/lines.txt"
    # One line replaced, one added: 2 changed lines out of max(4, 5).
    printf 'a\nB\nc\nd\ne\n' > "$SERVE/lines.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/lines.txt"
    assert_rc 2
    assert_contains "$OUT" "Change of 40.00% detected"
    # Everything removed but one line: 4 of 5.
    printf 'a\n' > "$SERVE/lines.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/lines.txt"
    assert_rc 2
    assert_contains "$OUT" "Change of 80.00% detected"
}

t_content_type_detection_is_case_insensitive() {
    local MODE=auto
    export MODE
    assert_eq "$(WW_FN_DEPS=content_type_is ww_fn detect_mode 'Application/JSON; charset=UTF-8')" "api"
    assert_eq "$(WW_FN_DEPS=content_type_is ww_fn detect_mode 'TEXT/HTML')" "website"
    assert_eq "$(WW_FN_DEPS=content_type_is ww_fn detect_mode 'application/vnd.api+json')" "api"
    assert_eq "$(WW_FN_DEPS=content_type_is ww_fn detect_mode 'application/xhtml+xml')" "website"
    assert_eq "$(WW_FN_DEPS=content_type_is ww_fn detect_mode 'text/plain')" "api"
    MODE=website
    assert_eq "$(WW_FN_DEPS=content_type_is ww_fn detect_mode 'application/json')" "website"
    if ww_fn content_type_is json 'APPLICATION/JSON'; then pass; else fail "uppercase JSON type not detected"; fi
    if ww_fn content_type_is json 'text/html'; then fail "HTML detected as JSON"; else pass; fi
}

t_no_color_env_respected() {
    local esc
    esc=$(printf '\033[')
    # Control: on a terminal, colors are on by default.
    ww_tty --once "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
    assert_contains "$OUT" "$esc"

    # https://no-color.org: any non-empty NO_COLOR disables colors.
    NO_COLOR=1 ww_tty --once "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
    assert_not_contains "$OUT" "$esc"

    ww_tty --once --no-color "$BASE/a.json"
    assert_rc 0
    assert_not_contains "$OUT" "$esc"

    # An empty NO_COLOR does not.
    NO_COLOR='' ww_tty --once "$BASE/a.json"
    assert_contains "$OUT" "$esc"
}

t_countdown_shown_on_a_tty() {
    ww_tty -i 2 -n 2 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Next check in"
}

t_leading_zeros_are_decimal() {
    # The countdown, only drawn on a terminal, is where 08 was an error and 010
    # counted as 8. A sleep that returns at once makes it quick.
    mkdir -p "$TMP/shim"
    printf '#!/bin/sh\nexit 0\n' > "$TMP/shim/sleep"
    chmod +x "$TMP/shim/sleep"
    PATH="$TMP/shim:$PATH" ww_tty -i 08 -n 2 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Next check in 8s"
    assert_contains "$OUT" "Next check in 1s"
    PATH="$TMP/shim:$PATH" ww_tty -i 010 -n 2 "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Next check in 10s"
    rm -rf "$TMP/shim"
    ww -i 010 -n 01 --timeout 09 --retries 08 --retry-delay 00 -v "$BASE/a.json"
    assert_rc 0
    assert_contains "$OUT" "Interval:   10s"
    assert_contains "$OUT" "Attempt 1/8 "
    assert_contains "$OUT" "Reached max runs (1)"
    ww -i 00 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--interval must be an integer >= 1"
    ww --once --retries 02 --retry-delay 00 http://127.0.0.1:1/
    assert_rc 1
    assert_contains "$OUT" "attempt 2/2"
}

# --- Failures told apart from "no change" --------------------------------------

t_url_with_brackets_or_braces_is_literal() {
    cp "$FIXTURES/a.json" "$SERVE/a[1].json"
    ww --once --retries 1 "$BASE/a[1].json"
    assert_rc 0
    ww --once --retries 1 --baseline-file "$TMP/braces" "$BASE/a.json?ids={1,2}"
    assert_rc 0
    assert_eq "$(cat "$TMP/braces")" "$(ww --once --baseline-file "$TMP/plain" "$BASE/a.json"; cat "$TMP/plain")"
    rm -f "$SERVE/a[1].json" "$TMP/braces" "$TMP/plain"
}

t_failed_request_says_why() {
    ww --once --retries 1 http://127.0.0.1:1/
    assert_rc 1
    assert_contains "$OUT" "Request failed (attempt 1/1): (7)"
}

t_missing_cookie_file_is_refused() {
    ww --once --retries 1 --cookie "$TMP/no-such-cookies.txt" "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "Cookie file not found"
    ww --once --retries 1 --cookie "session=abc" "$BASE/a.json"
    assert_rc 0
}

t_threshold_without_diff_is_refused() {
    # Every change would measure 0% and be reported as minor.
    local c bin
    mkdir -p "$TMP/nodiff"
    for c in "$SH" sleep curl awk sed tr cat mktemp mv rm mkdir date wc head tail grep dirname; do
        bin=$(command -v "$c") && ln -sf "$bin" "$TMP/nodiff/"
    done
    PATH="$TMP/nodiff" ww --once --threshold 5 "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "diff (required for --threshold)"
    PATH="$TMP/nodiff" ww --once "$BASE/a.json"
    assert_rc 0
    rm -rf "$TMP/nodiff"
}

t_baseline_name_starting_with_a_dash() {
    local here="$PWD"
    cd "$TMP" || return
    ww --once --baseline-file -dash.txt "$BASE/a.json"
    ww --once --baseline-file -dash.txt "$BASE/a.json"
    rm -f -- -dash.txt
    cd "$here" || return
    assert_rc 0
    assert_contains "$OUT" "No change"
}

# --- Credentials are not shown -------------------------------------------------

redacted() {
    WW_FN_DEPS=is_secret_name ww_fn redact_url "$1"
}

t_redact_url() {
    assert_eq "$(redacted 'https://reader:pa@ss@h.test:8443/p?key=K&page=2#top')" 'https://***@h.test:8443/p?key=***&page=2#top'
    assert_eq "$(redacted 'https://TOKEN@h.test')" 'https://***@h.test'
    assert_eq "$(redacted 'https://h.test?API_KEY=K')" 'https://h.test?API_KEY=***'
    assert_eq "$(redacted 'https://h.test/?api%5Fkey=K&X-Amz-Signature=S&token[]=T&code=C')" \
        'https://h.test/?api%5Fkey=***&X-Amz-Signature=***&token[]=***&code=***'
    # A secret holding other delimiters goes whole; so does one elsewhere.
    assert_eq "$(redacted 'https://h.test/?token=a;b?c=d&x=1')" 'https://h.test/?token=***&x=1'
    assert_eq "$(redacted 'https://h.test/a;jsessionid=J')" 'https://h.test/a;jsessionid=***'
    assert_eq "$(redacted 'https://h.test/#access_token=T')" 'https://h.test/#access_token=***'
    # The rest is printed as it is.
    local url
    for url in 'https://h.test/@user/x?q=me@h.test' 'http://h.test/a[1].json?ids={1,2}&q=a\tb%20c' \
        'https://h.test/?keyword=shoes&author=bob&sort=asc&&empty=' "$(printf 'https://h.test/caf\351?q=\303\251')"; do
        assert_eq "$(redacted "$url")" "$url"
    done
}

t_credentials_in_url_are_redacted_everywhere() {
    local url="http://reader:FAKEPASS@127.0.0.1:$PORT/a.json?key=EXAMPLE&page=2"
    local shown="http://***@127.0.0.1:$PORT/a.json?key=***&page=2" hooks
    mkdir -p "$TMP/shim"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$TMP/desktop.log" | tee "$TMP/shim/osascript" > "$TMP/shim/notify-send"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$TMP/curl-argv.log" "$(command -v curl)" > "$TMP/shim/curl"
    chmod +x "$TMP/shim/osascript" "$TMP/shim/notify-send" "$TMP/shim/curl"
    PATH="$TMP/shim:$PATH" WW_TELEGRAM_API="$BASE" trigger_change -v -l "$TMP/ww.log" \
        --slack "$BASE/hook/slack" --discord "$BASE/hook/discord" \
        --telegram-token 123:abc --telegram-chat 42 "$url"
    assert_rc 2
    assert_eq "$(hook_count)" "3"
    hooks=$(cat "$HOOKS"/*.json)
    assert_contains "$OUT" "$shown"
    assert_contains "$(cat "$TMP/ww.log")" "$shown"
    assert_contains "$hooks" "$shown"
    assert_contains "$(cat "$TMP/desktop.log")" "$shown"
    # The request itself still carries them.
    assert_contains "$(cat "$TMP/curl-argv.log")" "$url"
    OUT="$OUT$hooks$(cat "$TMP/ww.log" "$TMP/desktop.log")"
    assert_not_contains "$OUT" "FAKEPASS"
    assert_not_contains "$OUT" "EXAMPLE"

    ww --once --retries 1 "http://reader:FAKEPASS@127.0.0.1:1/?key=EXAMPLE"
    assert_rc 1
    assert_contains "$OUT" "attempts failed for http://***@127.0.0.1:1/?key=***"
    assert_not_contains "$OUT" "FAKEPASS"
    # Rejected at startup, still not echoed.
    ww --once "reader:FAKEPASS@h.test/?key=EXAMPLE"
    assert_rc 1
    assert_contains "$OUT" "Invalid URL: '***@h.test/?key=***'"
    ww --once "$BASE/a.json" "http://reader:FAKEPASS@h.test/"
    assert_rc 1
    assert_contains "$OUT" "Unexpected argument: http://***@h.test/"
    rm -rf "$TMP/shim" "$TMP/ww.log" "$TMP/desktop.log" "$TMP/curl-argv.log"
}

# --- One request per check -----------------------------------------------------

t_max_runs_one_sends_one_request() {
    ww -n 1 -i 1 -X POST -d '{}' "$BASE/hook/order"
    assert_rc 0
    assert_contains "$OUT" "Baseline captured"
    assert_contains "$OUT" "Reached max runs (1)"
    assert_eq "$(hook_count)" "1"
    assert_eq "$(last_hook body)" "{}"
}

t_non_idempotent_request_is_not_retried() {
    local method
    for method in POST PATCH; do
        rm -f "${HOOKS:?}"/*
        ww --once --retry-delay 0 -X "$method" -d '{}' "$BASE/hook/outage"
        assert_rc 1
        assert_eq "$(last_hook method)" "$method"
        assert_eq "$(hook_count)" "1"
    done
    # Safe to repeat, or explicitly asked for.
    rm -f "${HOOKS:?}"/*
    ww --once --retry-delay 0 -X PUT -d '{}' "$BASE/hook/outage"
    assert_rc 1
    assert_eq "$(hook_count)" "3"
    rm -f "${HOOKS:?}"/*
    ww --once --retry-delay 0 --retries 2 -X POST -d '{}' "$BASE/hook/outage"
    assert_rc 1
    assert_eq "$(hook_count)" "2"
}

t_redirected_post_is_not_posted_again() {
    local status
    for status in 302 303; do
        rm -f "${HOOKS:?}"/* "$TMP/baseline"
        ww --once --baseline-file "$TMP/baseline" -X POST -d '{}' "$BASE/redirect/$status"
        assert_rc 0
        assert_eq "$(cat "$TMP/baseline")" "landed"
        assert_eq "$(hook_count)" "1"
    done
    # Moved: the POST has to reach the new address, with its body.
    for status in 301 307; do
        rm -f "${HOOKS:?}"/*
        ww --once -X POST -d '{"q":1}' "$BASE/redirect/$status"
        assert_rc 0
        assert_eq "$(last_hook path)" "/hook/landing"
        assert_eq "$(last_hook body)" '{"q":1}'
    done
}

t_standard_method_in_lower_case_is_upper_cased() {
    local method
    for method in post Patch pUT; do
        rm -f "${HOOKS:?}"/*
        ww --once -X "$method" -d '{}' "$BASE/hook/order"
        assert_rc 0
        assert_eq "$(last_hook method)" "$(printf '%s' "$method" | tr '[:lower:]' '[:upper:]')"
    done
    # As for POST: not posted again after a redirect, not retried.
    rm -f "${HOOKS:?}"/*
    ww --once --baseline-file "$TMP/baseline" -X post -d '{}' "$BASE/redirect/302"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "landed"
    assert_eq "$(hook_count)" "1"
    rm -f "${HOOKS:?}"/*
    ww --once --retry-delay 0 -X post -d '{}' "$BASE/hook/outage"
    assert_rc 1
    assert_eq "$(hook_count)" "1"
    # A custom method is sent as written.
    ww --once --retries 1 -X Purge "$BASE/a.json"
    assert_contains "$OUT" "Method:     Purge"
}

# --- HEAD ----------------------------------------------------------------------

t_head_compares_headers() {
    local method text
    for method in HEAD head; do
        printf '<p>Price 10</p>\n' > "$SERVE/page.html"
        rm -f "$TMP/baseline"
        ww --once --timeout 5 --retries 1 -X "$method" --ignore '^[Dd]ate:' \
            --baseline-file "$TMP/baseline" "$BASE/page.html"
        assert_rc 0
        text=$(cat "$TMP/baseline")
        assert_contains "$text" "200 OK"
        assert_contains "$text" "Content-Length: 16"
        # Headers, even those of an HTML page, are not stripped as HTML.
        assert_contains "$OUT" "mode: api"
        assert_contains "$text" "Link: </style.css>; rel=preload"
        assert_not_contains "$text" "Date:"
        assert_not_contains "$text" "Price"
        assert_not_contains "$text" "$(printf '\r')"

        ww --once --timeout 5 --retries 1 -X "$method" --ignore '^[Dd]ate:' \
            --baseline-file "$TMP/baseline" "$BASE/page.html"
        assert_rc 0
        assert_contains "$OUT" "No change"

        printf '<p>Price 1000</p>\n' > "$SERVE/page.html"
        ww --once --timeout 5 --retries 1 -X "$method" --ignore '^[Dd]ate:' --diff \
            --baseline-file "$TMP/baseline" "$BASE/page.html"
        assert_rc 2
        assert_contains "$OUT" "+Content-Length: 18"
    done
}

t_head_with_data_is_refused() {
    ww --once -X head -d '{}' "$BASE/a.json"
    assert_rc 1
    assert_contains "$OUT" "--data cannot be used with --method HEAD"
    assert_not_contains "$OUT" "Request failed"
}

# --- Files the watcher writes --------------------------------------------------

mode_of() {
    # ls rather than stat: its options differ between GNU and BSD.
    ls -ld "$1" | cut -c 1-10
}

t_baseline_permissions_are_kept() {
    local mode expected
    (umask 022; ww --once --baseline-file "$TMP/baseline" "$BASE/a.json")
    assert_eq "$(mode_of "$TMP/baseline")" "-rw-r--r--"
    for mode in 600:-rw------- 664:-rw-rw-r--; do
        expected=${mode#*:}
        printf 'old\n' > "$TMP/baseline"
        chmod "${mode%%:*}" "$TMP/baseline"
        (umask 022; ww --once --baseline-file "$TMP/baseline" "$BASE/a.json")
        assert_eq "$(cat "$TMP/baseline")" "$(as_compared_json "$SERVE/a.json")"
        assert_eq "$(mode_of "$TMP/baseline")" "$expected"
    done
}

t_authenticated_content_is_private() {
    local n=0 file
    check_private() {
        n=$((n + 1))
        (umask 022; ww --once --baseline-file "$TMP/private$n" --snapshot-dir "$TMP/snaps$n" "$@")
        for file in "$TMP/private$n" "$TMP/snaps$n"/*; do
            assert_eq "$(mode_of "$file")" "-rw-------"
        done
        rm -rf "$TMP/private$n" "$TMP/snaps$n"
    }
    check_private --auth user:pass "$BASE/a.json"
    check_private --cookie session=abc "$BASE/a.json"
    check_private -H 'authorization: Bearer x' "$BASE/a.json"
    check_private -H 'Accept: */*' -H 'X-Api-Key: x' "$BASE/a.json"
    check_private "$BASE/a.json?token=x"
    unset -f check_private
}

t_baseline_temp_name_symlink_not_followed() {
    # Another user of a shared /tmp could plant the temporary name.
    mkdir -p "$TMP/shared"
    printf 'precious\n' > "$TMP/victim"
    # exec keeps the PID the name is made of.
    # shellcheck disable=SC2016
    OUT=$(LC_ALL="$LOC" "$SH" -c 'ln -s "$1" "$2.tmp.$$"; exec "$3" "$4" --once --baseline-file "$2" "$5"' _ \
        "$TMP/victim" "$TMP/shared/b" "$SH" "$SCRIPT" "$BASE/a.json" 2>&1)
    RC=$?
    assert_rc 0
    assert_eq "$(cat "$TMP/victim")" "precious"
    if [ -L "$TMP/shared/b" ]; then fail "baseline is the planted symlink"; else pass; fi
    rm -rf "$TMP/shared" "$TMP/victim"
}

t_same_file_for_two_options_is_refused() {
    local dir="$TMP/same" here="$PWD" other
    mkdir -p "$dir/sub"
    printf 'session\n' > "$dir/cookies"
    printf '[log entry]\n' > "$dir/events"
    ln -s events "$dir/link"
    ln -s new "$dir/dangling"
    ln "$dir/events" "$dir/hard"
    cd "$dir" || return
    for other in events ./events "$dir/sub/../events" link hard; do
        ww --once --log events --baseline-file "$other" "$BASE/a.json"
        assert_rc 1
        assert_contains "$OUT" "--log and --baseline-file are the same file"
        assert_not_contains "$OUT" "Starting watch"
        assert_eq "$(cat events)" "[log entry]"
    done
    # Neither exists yet: nothing is left behind.
    for other in new ./new dangling; do
        ww --once --log new --baseline-file "$other" "$BASE/a.json"
        assert_rc 1
        assert_contains "$OUT" "--log and --baseline-file are the same file"
        if [ -e new ]; then fail "log created by a refused run"; else pass; fi
    done
    for other in --log --baseline-file; do
        ww --once --cookie cookies "$other" ./cookies "$BASE/a.json"
        assert_rc 1
        assert_contains "$OUT" "--cookie and $other are the same file"
        assert_eq "$(cat cookies)" "session"
        ww --once --snapshot-dir snaps "$other" ./snaps "$BASE/a.json"
        assert_rc 1
        assert_contains "$OUT" "$other: cannot write"
    done
    # Different files side by side are fine.
    ww --once --log snaps/log --baseline-file snaps/base --snapshot-dir snaps "$BASE/a.json"
    assert_rc 0
    cd "$here" || return
    rm -rf "$dir"
}

t_request_files_are_not_written_over() {
    local dir="$TMP/inputs" out
    mkdir -p "$dir"
    printf 'X-Api-Key: x\n' > "$dir/headers"
    printf '{"q":1}\n' > "$dir/body"
    for out in --log --baseline-file; do
        ww --once -H 'Accept: */*' -H "@$dir/headers" "$out" "$dir/./headers" "$BASE/a.json"
        assert_rc 1
        assert_contains "$OUT" "--header and $out are the same file"
        assert_eq "$(cat "$dir/headers")" "X-Api-Key: x"
        ww --once -X POST -d "@$dir/body" "$out" "$dir/./body" "$BASE/hook/page"
        assert_rc 1
        assert_contains "$OUT" "--data and $out are the same file"
        assert_eq "$(cat "$dir/body")" '{"q":1}'
    done
    ww --once -X POST -d "@$dir/body" -H "@$dir/headers" --baseline-file "$dir/base" "$BASE/hook/page"
    assert_rc 0
    rm -rf "$dir"
}

t_snapshots_of_two_runs_do_not_collide() {
    # Both runs within the same second.
    mkdir -p "$TMP/shim"
    printf '#!/bin/sh\necho 20260101_000000\n' > "$TMP/shim/date"
    chmod +x "$TMP/shim/date"
    local n
    for n in one two three; do
        printf '%s\n' "$n" > "$SERVE/n.txt"
        LC_ALL=C PATH="$TMP/shim:$PATH" "$SH" -c '
            eval "$1"; PRIVATE=false SNAPSHOT_DIR="$2"; log_verbose() { :; }
            save_snapshot "$3" initial' _ \
            "$(sed -n '/^create_file() [{]/,/^[}]/p;/^save_snapshot() [{]/,/^[}]/p' "$SCRIPT")" \
            "$TMP/snaps" "$(cat "$SERVE/n.txt")"
    done
    assert_eq "$(cd "$TMP/snaps" && echo *)" \
        "snapshot_20260101_000000_initial-2.txt snapshot_20260101_000000_initial-3.txt snapshot_20260101_000000_initial.txt"
    assert_eq "$(cat "$TMP/snaps"/*)" "$(printf 'two\nthree\none')"
    rm -rf "$TMP/shim" "$TMP/snaps"
}

t_snapshots_saved_for_first_response_and_changes() {
    # What the README and --help promise: unchanged checks write nothing.
    run_bg -i 1 -n 4 --snapshot-dir "$TMP/snaps" "$BASE/a.json"
    sleep 2.5
    sed 's/"price": 10/"price": 12/' "$FIXTURES/a.json" > "$SERVE/a.json"
    wait_bg 10
    assert_rc 0
    assert_eq "$(find "$TMP/snaps" -name '*_initial.txt' | wc -l | tr -d ' ')" "1"
    assert_eq "$(find "$TMP/snaps" -name '*_change_1.txt' | wc -l | tr -d ' ')" "1"
    assert_eq "$(find "$TMP/snaps" -type f | wc -l | tr -d ' ')" "2"
    rm -rf "$TMP/snaps"
}

# --- A failed check never replaces the baseline --------------------------------

assert_check_failed() {
    assert_rc 1
    assert_contains "$OUT" "$1"
    assert_not_contains "$OUT" "CHANGE DETECTED"
    assert_not_contains "$OUT" "No change"
    assert_eq "$(cat "$TMP/baseline")" "good"
}

t_empty_response_keeps_baseline() {
    printf 'good\n' > "$TMP/baseline"
    : > "$SERVE/page.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_check_failed "Check failed: empty response (HTTP 200)"
    printf ' \n\n' > "$SERVE/page.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_check_failed "add --allow-empty"
    # A continuous watch reports it, goes on, and sees the page come back.
    run_bg -i 1 -n 3 -l "$TMP/ww.log" --baseline-file "$TMP/baseline" "$BASE/page.txt"
    wait_for_output "Check failed" 5 || fail "failure not reported"
    printf 'good\n' > "$SERVE/page.txt"
    wait_bg 10
    assert_rc 0
    assert_contains "$OUT" "No change"
    assert_not_contains "$OUT" "CHANGE DETECTED"
    assert_contains "$(cat "$TMP/ww.log")" "CHECK_FAILED"
    rm -f "$TMP/ww.log"
}

t_empty_response_with_filter_fails() {
    : > "$SERVE/a.json"
    printf 'good\n' > "$TMP/baseline"
    ww --once -f .price --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_check_failed "nothing for --filter to read"
    # No first baseline from it either.
    rm -f "$TMP/baseline"
    ww --once -f .price --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 1
    if [ -e "$TMP/baseline" ]; then fail "baseline written from an empty response"; else pass; fi
    # A filter that selects nothing from a JSON response is a result.
    printf '{"items":[]}\n' > "$SERVE/a.json"
    printf 'good\n' > "$TMP/baseline"
    ww --once -f '.items[]' --baseline-file "$TMP/baseline" "$BASE/a.json"
    assert_rc 2
}

t_empty_page_can_be_watched() {
    # Waiting for an empty page to be filled needs no option.
    : > "$SERVE/page.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_contains "$OUT" "[WARN] The response is empty"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_contains "$OUT" "No change"
    printf 'content\n' > "$SERVE/page.txt"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    # Being emptied is a change with --allow-empty, or when the server says so.
    : > "$SERVE/page.txt"
    ww --once --allow-empty --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_eq "$(cat "$TMP/baseline")" ""
    printf 'content\n' > "$TMP/baseline"
    echo 204 > "$SERVE/page.txt.status"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
}

t_emptied_selection_is_a_whole_change() {
    printf '"a"\n\n"b"\n' > "$TMP/baseline"
    printf 'nothing\n' > "$SERVE/page.txt"
    ww --once -s '"' --threshold 90 --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_contains "$OUT" "Change of 100.00%"
}

t_empty_response_does_not_settle_the_mode() {
    # A 204 has no type: the page that follows still says what it is.
    : > "$SERVE/page.html"
    echo 204 > "$SERVE/page.html.status"
    run_bg -i 1 --max-runs 3 --baseline-file "$TMP/baseline" "$BASE/page.html"
    if wait_for_output "Baseline captured" 10; then pass; else fail "no baseline"; fi
    printf '<p class="x">Price 10</p>\n' > "$SERVE/page.html"
    rm "$SERVE/page.html.status"
    wait_bg 20
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "Price 10"
}

t_not_modified_is_no_change() {
    : > "$SERVE/page.txt"
    echo 304 > "$SERVE/page.txt.status"
    printf 'good\n' > "$TMP/baseline"
    ww --once -H 'If-None-Match: "x"' --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_contains "$OUT" "No change"
    assert_eq "$(cat "$TMP/baseline")" "good"
    # The filter has nothing to read, and nothing to do.
    ww --once -f .price -H 'If-None-Match: "x"' --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_eq "$(cat "$TMP/baseline")" "good"
    # Nothing to be unchanged from: not a baseline.
    rm -f "$TMP/baseline"
    ww --once -H 'If-None-Match: "x"' --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 1
    assert_contains "$OUT" "there is no baseline to keep"
    if [ -e "$TMP/baseline" ]; then fail "baseline written from a 304"; else pass; fi
}

t_two_runs_do_not_overwrite_each_other() {
    # Another run records its baseline while this one is fetching.
    mkdir -p "$TMP/shim"
    printf '#!/bin/sh\n"%s" "$@"; rc=$?\n[ -z "$WW_OTHER" ] || printf "%%s\\n" "$WW_OTHER" > "%s"\nexit $rc\n' \
        "$(command -v curl)" "$TMP/baseline" > "$TMP/shim/curl"
    chmod +x "$TMP/shim/curl"
    printf 'v2\n' > "$SERVE/page.txt"

    # The other one saw a later version: this one does not put back its own.
    printf 'v1\n' > "$TMP/baseline"
    WW_OTHER=v3 PATH="$TMP/shim:$PATH" ww --once --slack "$BASE/hook/slack" --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 1
    assert_contains "$OUT" "another run"
    assert_eq "$(cat "$TMP/baseline")" "v3"
    assert_eq "$(hook_count)" "0"

    # The other one saw the same change, and has reported it.
    printf 'v1\n' > "$TMP/baseline"
    WW_OTHER=v2 PATH="$TMP/shim:$PATH" ww --once --slack "$BASE/hook/slack" --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_contains "$OUT" "No change"
    assert_eq "$(hook_count)" "0"

    # The other one took the first baseline.
    : > "$TMP/baseline"
    WW_OTHER=v3 PATH="$TMP/shim:$PATH" ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 1
    assert_eq "$(cat "$TMP/baseline")" "v3"
    rm -rf "$TMP/shim"
}

t_conditional_header_goes_with_its_baseline() {
    # The header names the first version: once another one is the baseline, a
    # 304 would hide that the page went back.
    printf 'v1\n' > "$SERVE/page.txt"
    echo '"e1"' > "$SERVE/page.txt.etag"
    printf 'v1\n' > "$TMP/baseline"
    run_bg -i 1 --max-runs 15 --diff -H 'if-none-match: "e1"' -H 'X-Kept: 1' --baseline-file "$TMP/baseline" "$BASE/page.txt"
    if wait_for_output "Check #1 " 10; then pass; else fail "no first check"; fi
    printf 'v2\n' > "$SERVE/page.txt"
    echo '"e2"' > "$SERVE/page.txt.etag"
    if wait_for_output "+v2" 10; then pass; else fail "first change not reported"; fi
    printf 'v1\n' > "$SERVE/page.txt"
    echo '"e1"' > "$SERVE/page.txt.etag"
    if wait_for_output "+v1" 10; then pass; else fail "return not reported"; fi
    kill -TERM "$BG_PID" 2>/dev/null
    wait_bg 10

    # A single check cannot remember it: it says so.
    printf 'v1\n' > "$TMP/baseline"
    printf 'v2\n' > "$SERVE/page.txt"
    echo '"e2"' > "$SERVE/page.txt.etag"
    ww --once -H 'If-None-Match: "e1"' --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_contains "$OUT" "conditional header"
}

t_partial_content_keeps_baseline() {
    printf 'part\n' > "$SERVE/page.txt"
    echo 206 > "$SERVE/page.txt.status"
    printf 'good\n' > "$TMP/baseline"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_check_failed "partial content (HTTP 206)"
    # Watching a range on purpose still works.
    ww --once -H 'range: bytes=0-4' --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_eq "$(cat "$TMP/baseline")" "part"
}

t_unfollowed_redirect_keeps_baseline() {
    # A redirect without Location is not the page; with --no-follow it is.
    printf 'Moved\n' > "$SERVE/page.txt"
    echo 302 > "$SERVE/page.txt.status"
    printf 'good\n' > "$TMP/baseline"
    ww --once --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_check_failed "redirect without a destination (HTTP 302)"
    : > "$SERVE/page.txt"
    ww --once --no-follow --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
}

t_html_extraction_failure_keeps_baseline() {
    mkdir -p "$TMP/shim"
    printf '#!/bin/sh\necho partial\nexit 2\n' > "$TMP/shim/perl"
    # The same for the fallback of a failing webindex, and for the sed backend.
    cp "$TMP/shim/perl" "$TMP/shim/webindex"
    chmod +x "$TMP/shim/perl" "$TMP/shim/webindex"
    printf 'good\n' > "$TMP/baseline"
    local stripper
    for stripper in perl webindex; do
        WW_HTML_STRIPPER=$stripper PATH="$TMP/shim:$PATH" \
            ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
        assert_check_failed "HTML text extraction failed"
    done
    mv "$TMP/shim/perl" "$TMP/shim/awk"
    WW_HTML_STRIPPER=sed PATH="$TMP/shim:$PATH" \
        ww --once -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_check_failed "HTML text extraction failed"
    mv "$TMP/shim/awk" "$TMP/shim/perl"
    # Every check of a continuous watch failed: exit 1, after both.
    WW_HTML_STRIPPER=perl PATH="$TMP/shim:$PATH" \
        ww -i 1 -n 2 -m website --baseline-file "$TMP/baseline" "$BASE/page.html"
    assert_check_failed "Reached max runs (2)"
    rm -rf "$TMP/shim"
}

# --- Measuring the change ------------------------------------------------------

t_diff_failure_is_not_a_minor_change() {
    mkdir -p "$TMP/shim"
    printf '#!/bin/sh\nexit 2\n' > "$TMP/shim/diff"
    chmod +x "$TMP/shim/diff"
    printf 'good\n' > "$TMP/baseline"
    printf 'new\n' > "$SERVE/page.txt"
    PATH="$TMP/shim:$PATH" ww --once -p 5 --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_check_failed "the change could not be measured"
    # Without a threshold the size is only informative: report the change.
    PATH="$TMP/shim:$PATH" ww --once --diff --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_contains "$OUT" "Change of unknown size detected"
    assert_contains "$OUT" "[WARN] diff failed"
    rm -rf "$TMP/shim"
}

t_threshold_compared_before_rounding() {
    seq 22000 > "$TMP/baseline"
    { seq 22000; echo more; } > "$SERVE/page.txt"
    ww --once -p 0.005 --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_contains "$OUT" "Minor change (0.0045% < 0.005% threshold)"
    ww --once -p 0.001 --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_contains "$OUT" "Change of 0.005% detected"

    # 4.998% is not 5%, and exactly 57% is 57%.
    seq 10000 > "$TMP/baseline"
    seq 10526 > "$SERVE/page.txt"
    ww --once -p 5 --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 0
    assert_contains "$OUT" "Minor change (4.997% < 5% threshold)"
    seq 43 > "$TMP/baseline"
    seq 100 > "$SERVE/page.txt"
    ww --once -p 57 --baseline-file "$TMP/baseline" "$BASE/page.txt"
    assert_rc 2
    assert_contains "$OUT" "Change of 57.00% detected"
}

# --- Release: skill install pin -----------------------------------------------

sha256_of() {
    if command -v sha256sum > /dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    else
        shasum -a 256 "$1" | cut -d ' ' -f 1
    fi
}

t_skill_install_pin_matches_version() {
    local version
    version=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$SCRIPT")
    OUT=$(cat "$ROOT/skills/web-watcher/SKILL.md")
    assert_contains "$OUT" "ww_url='https://raw.githubusercontent.com/maxgfr/web-watcher/v$version/script.sh'"
    if printf '%s\n' "$OUT" | grep -Eq "^ *ww_sha256='[0-9a-f]{64}'$"; then pass; else fail "no SHA-256 pin in SKILL.md"; fi
}

t_version_hook_pins_skill_install() {
    local dir="$TMP/release" sha
    rm -rf "$dir"
    mkdir -p "$dir/skills/web-watcher"
    cp "$SCRIPT" "$ROOT/.version-hook.sh" "$dir/"
    cp "$ROOT/skills/web-watcher/SKILL.md" "$dir/skills/web-watcher/"

    OUT=$(cd "$dir" && "$SH" .version-hook.sh 9.9.9 2>&1); RC=$?
    assert_rc 0
    assert_contains "$(cat "$dir/script.sh")" 'VERSION="9.9.9"'
    sha=$(sha256_of "$dir/script.sh")
    OUT=$(cat "$dir/skills/web-watcher/SKILL.md")
    assert_contains "$OUT" "ww_url='https://raw.githubusercontent.com/maxgfr/web-watcher/v9.9.9/script.sh'"
    assert_contains "$OUT" "ww_sha256='$sha'"
    if [ -e "$dir/skills/web-watcher/SKILL.md.bak" ]; then fail "hook left SKILL.md.bak behind"; else pass; fi

    # A SKILL.md that lost its pin fails the release instead of drifting.
    grep -v "ww_sha256=" "$ROOT/skills/web-watcher/SKILL.md" > "$dir/skills/web-watcher/SKILL.md"
    OUT=$(cd "$dir" && "$SH" .version-hook.sh 9.9.10 2>&1); RC=$?
    assert_rc 1
    assert_contains "$OUT" "install pin not found"
}

t_version_hook_fails_when_a_step_does() {
    local dir="$TMP/release" tool
    rm -rf "$dir"
    mkdir -p "$dir/skills/web-watcher" "$dir/bin"
    cp "$ROOT/.version-hook.sh" "$dir/"
    for tool in sha256sum shasum; do
        printf '#!/bin/sh\nexit 2\n' > "$dir/bin/$tool"
        chmod +x "$dir/bin/$tool"
    done
    reset_release() {
        cp "$SCRIPT" "$dir/script.sh"
        cp "$ROOT/skills/web-watcher/SKILL.md" "$dir/skills/web-watcher/"
    }

    reset_release
    OUT=$(cd "$dir" && PATH="$dir/bin:$PATH" "$SH" .version-hook.sh 9.9.10 2>&1); RC=$?
    if [ "$RC" -ne 0 ]; then pass; else fail "released without a checksum"; fi
    assert_contains "$(cat "$dir/skills/web-watcher/SKILL.md")" \
        "$(grep "ww_sha256='" "$ROOT/skills/web-watcher/SKILL.md")"

    # A tool that succeeds and prints nothing is no better.
    printf '#!/bin/sh\n' > "$dir/bin/sha256sum"
    reset_release
    OUT=$(cd "$dir" && PATH="$dir/bin:$PATH" "$SH" .version-hook.sh 9.9.10 2>&1); RC=$?
    assert_rc 1
    assert_contains "$OUT" "could not compute the SHA-256"

    reset_release
    grep -v '^VERSION=' "$SCRIPT" > "$dir/script.sh"
    OUT=$(cd "$dir" && "$SH" .version-hook.sh 9.9.10 2>&1); RC=$?
    assert_rc 1
    assert_contains "$OUT" "VERSION not found"

    OUT=$(cd "$dir" && "$SH" .version-hook.sh 2>&1); RC=$?
    assert_rc 1
    unset -f reset_release
    rm -rf "$dir"
}

# --- The runner itself ---------------------------------------------------------

t_runner_fails_when_nothing_is_tested() {
    local dir="$TMP/suite"
    run_suite() {
        OUT=$(WW_TEST_SHELLS="${suite_shells:-$SH}" WW_TEST_LOCALES="$LOC" \
            "$SH" "$dir/tests/run.sh" "$@" 2>&1)
        RC=$?
    }
    rm -rf "$dir"
    mkdir -p "$dir"
    cp -R "$SCRIPT" "$ROOT/tests" "$dir/"
    # A test that returns before asserting anything, and one that only skips.
    sed 's/^# --- Runner -.*/t_hollow() { :; }\
t_skipped() { skip "always"; }/' "$ROOT/tests/run.sh" > "$dir/tests/run.sh"

    run_suite t_missing_url_fails
    assert_rc 0
    assert_contains "$OUT" "Tests: 1   Skipped: 0"
    run_suite t_missing_url_fails t_missing_url_fail
    assert_rc 1
    assert_contains "$OUT" "unknown test 't_missing_url_fail'"
    run_suite t_missing_url_fails t_hollow
    assert_rc 1
    assert_contains "$OUT" "no assertion ran"
    run_suite t_skipped
    assert_rc 1
    assert_contains "$OUT" "nothing was tested"
    suite_shells="$SH no-such-shell"
    run_suite t_missing_url_fails
    assert_rc 1
    assert_contains "$OUT" "shell no-such-shell not found"
    unset suite_shells
    unset -f run_suite
    rm -rf "$dir"
}

# --- Runner -------------------------------------------------------------------

ALL_TESTS=$(declare -F | awk '{print $3}' | grep '^t_')
if [ $# -gt 0 ]; then
    TESTS="$*"
else
    TESTS="$ALL_TESTS"
fi

# A misspelled test or a missing shell would run nothing and look green.
for name in $TESTS; do
    if ! printf '%s\n' "$ALL_TESTS" | grep -qxF -- "$name"; then
        echo "FATAL: unknown test '$name'" >&2
        exit 1
    fi
done
for SH in $WW_TEST_SHELLS; do
    if ! command -v "$SH" > /dev/null 2>&1; then
        echo "FATAL: shell $SH not found" >&2
        exit 1
    fi
done

for SH in $WW_TEST_SHELLS; do
    for LOC in $WW_TEST_LOCALES; do
        printf '== %s (%s) | LC_ALL=%s\n' "$SH" "$("$SH" -c 'echo "$BASH_VERSION"')" "$LOC"
        for CURRENT in $TESTS; do
            reset_fixtures
            OUT=""
            RUN=$((RUN + 1))
            before=$((PASS + FAIL + SKIP))
            "$CURRENT"
            if [ "$((PASS + FAIL + SKIP))" -eq "$before" ]; then
                fail "no assertion ran"
            fi
        done
    done
done

echo ""
echo "Tests: $RUN   Skipped: $SKIP"
echo "Passed: $PASS   Failed: $FAIL"
if [ "$PASS" -eq 0 ]; then
    echo "FATAL: nothing was tested" >&2
    exit 1
fi
[ "$FAIL" -eq 0 ]
