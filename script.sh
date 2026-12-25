#!/bin/bash

# ==============================================================================
#  web-watcher
#  Watch APIs & Websites for changes — Get notified instantly from your terminal
# ==============================================================================

set -euo pipefail

# --- Configuration & Defaults ---
VERSION="1.5.6"
DEFAULT_INTERVAL=30
DEFAULT_THRESHOLD=0
DEFAULT_METHOD="GET"
DEFAULT_TIMEOUT=15
DEFAULT_RETRIES=3
# POST and other non-idempotent requests: sending one again can repeat its effect
DEFAULT_RETRIES_NON_IDEMPOTENT=1
DEFAULT_RETRY_DELAY=5
# Seconds between two connection probes while the server cannot be reached
RECONNECT_INTERVAL=10
DEFAULT_MODE="auto"
DEFAULT_USER_AGENT="web-watcher/$VERSION"

# --- Runtime State ---
INTERVAL="$DEFAULT_INTERVAL"
THRESHOLD="$DEFAULT_THRESHOLD"
METHOD="$DEFAULT_METHOD"
TIMEOUT="$DEFAULT_TIMEOUT"
RETRIES=""  # set after parsing: the default depends on --method
RETRY_DELAY="$DEFAULT_RETRY_DELAY"
MODE="$DEFAULT_MODE"
USER_AGENT="$DEFAULT_USER_AGENT"
URL=""
# The URL as shown and sent to notification channels: credentials redacted
DISPLAY_URL=""
# true when the request carries credentials: what it fetches is kept private
PRIVATE=false
BODY=""
JQ_FILTER=""
SELECTOR=""
HEADERS=()
IGNORE_PATTERNS=()
COOKIES=""
AUTH=""
LOG_FILE=""
SNAPSHOT_DIR=""
VERBOSE=false
QUIET=false
SOUND=true
# --no-color, or a non-empty NO_COLOR in the environment (https://no-color.org)
COLOR_OFF=false
[ -n "${NO_COLOR:-}" ] && COLOR_OFF=true
FOLLOW_REDIRECTS=true
INSECURE=false
SHOW_DIFF=false
ONCE=false
MAX_RUNS=0
STRIP_HTML=false
FULL_PAGE=false
HAS_DIFF=false
ALLOW_EMPTY=false
BASELINE_FILE=""
# Webhook secrets can come from the environment, out of argv and shell
# history; the command-line options take precedence.
SLACK_WEBHOOK="${WW_SLACK_WEBHOOK:-}"
DISCORD_WEBHOOK="${WW_DISCORD_WEBHOOK:-}"
TELEGRAM_TOKEN="${WW_TELEGRAM_TOKEN:-}"
TELEGRAM_CHAT_ID="${WW_TELEGRAM_CHAT_ID:-}"
SLEEP_PID=""
WORK_DIR=""
IS_TTY=false
[ -t 1 ] && IS_TTY=true

# --- Colors ---
setup_colors() {
    if [ -t 1 ] && [ "$COLOR_OFF" = false ]; then
        RED='\033[0;31m'
        GREEN='\033[0;32m'
        BLUE='\033[0;34m'
        YELLOW='\033[1;33m'
        MAGENTA='\033[0;35m'
        CYAN='\033[0;36m'
        BOLD='\033[1m'
        DIM='\033[2m'
        NC='\033[0m'
    else
        RED='' GREEN='' BLUE='' YELLOW='' MAGENTA='' CYAN='' BOLD='' DIM='' NC=''
    fi
}

# --- Helper Functions ---

log_info() {
    # "return 0", not a bare "return": called from a trap handler, a bare
    # return reports the status from before the trap (143 after an
    # interrupted wait on bash 5.2), and set -e would abort the handler.
    [ "$QUIET" = true ] && return 0
    printf "${BLUE}[INFO]${NC} %s\n" "$1"
}

log_success() {
    printf "${GREEN}[OK]${NC} %s\n" "$1"
}

log_warn() {
    printf "${YELLOW}[WARN]${NC} %s\n" "$1" >&2
}

log_error() {
    printf "${RED}[ERROR]${NC} %s\n" "$1" >&2
}

log_change() {
    printf "${MAGENTA}[CHANGE]${NC} %s\n" "$1"
}

log_verbose() {
    if [ "$VERBOSE" = true ]; then
        printf "${DIM}[DEBUG] %s${NC}\n" "$1" >&2
    fi
}

# byte_length <string> — length in bytes, not characters, whatever the locale
byte_length() {
    local LC_ALL=C
    printf '%s' "${#1}"
}

# is_secret_name <name> — does a query parameter or a header with this name
# usually hold a credential? Redacting one too many is harmless.
is_secret_name() {
    local LC_ALL=C name="$1" rc=0
    local re='token|secret|passw|passphrase|pwd|signature|credential|session|sessid|jwt|bearer|cookie|authorization|api[-_.]?key|(key|pass|sig)$|^appid$|(^|[^a-z0-9])(key|pass|sig|sid|auth|oauth|code|otp|hmac)([^a-z0-9]|$)'
    # Percent-encoded names are compared decoded: api%5Fkey is api_key.
    case "$name" in
        *%*) name=${name//\\/}; name=$(printf '%b' "${name//%/\\x}") ;;
    esac
    shopt -s nocasematch
    [[ "$name" =~ $re ]] || rc=1
    shopt -u nocasematch
    return "$rc"
}

# redact_url <url> — print the URL with its userinfo and the values of the
# parameters that look like credentials replaced by "***".
redact_url() {
    local LC_ALL=C rest="$1" out="" authority piece
    if [[ "$rest" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]]; then
        out="${BASH_REMATCH[0]}"
        rest="${rest#*://}"
    fi
    authority="${rest%%[/?#]*}"
    rest="${rest#"$authority"}"
    case "$authority" in
        *@*) authority="***@${authority##*@}" ;;
    esac
    out="$out$authority"

    while [ -n "$rest" ]; do
        piece="${rest%%[?&;#]*}"
        if [[ "$piece" == *=* ]] && is_secret_name "${piece%%=*}"; then
            out="$out${piece%%=*}=***"
            # The value may itself contain "?" or ";": drop it up to "&" or "#".
            piece="${rest%%[&#]*}"
        else
            out="$out$piece"
        fi
        rest="${rest#"$piece"}"
        out="$out${rest:0:1}"
        rest="${rest:1}"
    done
    printf '%s' "$out"
}

log_to_file() {
    if [ -n "$LOG_FILE" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
    fi
}

# --- Notification ---

send_notification() {
    local title="$1"
    local message="$2"

    # Terminal bell
    if [ "$SOUND" = true ]; then
        printf '\a'
    fi

    # Always print to terminal, first: a slow or failing webhook must not
    # delay the report. Colors go through %b, data through %s, so a
    # backslash in the URL or the message is printed as is.
    echo ""
    printf '%b%s%b\n' "${RED}${BOLD}" "╔══════════════════════════════════════════════════════════════╗" "$NC"
    printf '%b%s%b\n' "${RED}${BOLD}" "║  🔔  CHANGE DETECTED                                         ║" "$NC"
    printf '%b%s%b\n' "${RED}${BOLD}" "╚══════════════════════════════════════════════════════════════╝" "$NC"
    printf '  %bURL:%b  %s\n' "$BOLD" "$NC" "$DISPLAY_URL"
    printf '  %bTime:%b %s\n' "$BOLD" "$NC" "$(date '+%Y-%m-%d %H:%M:%S')"
    printf '  %bInfo:%b %s\n' "$BOLD" "$NC" "$message"
    echo ""

    # OS-level notification (--no-sound silences it too)
    if [[ "$OSTYPE" == "darwin"* ]]; then
        local script
        script="display notification \"$(applescript_escape "$message")\" with title \"$(applescript_escape "$title")\""
        if [ "$SOUND" = true ]; then
            script="$script sound name \"Glass\""
        fi
        osascript -e "$script" 2>/dev/null || true
    elif command -v notify-send &>/dev/null; then
        notify-send "$title" "$message" 2>/dev/null || true
    fi

    # Webhook notifications
    if [ -n "$SLACK_WEBHOOK" ]; then
        send_slack "$title" "$message"
    fi
    if [ -n "$DISCORD_WEBHOOK" ]; then
        send_discord "$title" "$message"
    fi
    if [ -n "$TELEGRAM_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        send_telegram "$title" "$message"
    fi
}

# --- Webhook Notifications ---

# Escape a string for use inside a double-quoted AppleScript literal.
applescript_escape() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

# Print $1 as a JSON string literal (quotes included).
json_escape() {
    local LC_ALL=C s="$1" i ch hex
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    # Escape the remaining C0 bytes; Bash strings cannot contain NUL.
    for ((i = 1; i <= 31; i++)); do
        case "$i" in 9|10|13) continue ;; esac
        printf -v ch '%03o' "$i"
        printf -v ch '%b' "\\$ch"
        printf -v hex '%02x' "$i"
        s=${s//"$ch"/\\u00$hex}
    done
    printf '"%s"' "$s"
}

# Print $1 as a double-quoted curl config value (curl -K syntax).
curl_config_quote() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '"%s"' "$s"
}

# curl_secret_url <url> [curl options...] — run curl on a URL that holds a
# secret (webhook, bot token). The URL goes through a config read on stdin,
# so it never shows up in the process list.
curl_secret_url() {
    local url="$1"
    shift
    printf 'url = %s\n' "$(curl_config_quote "$url")" | curl -K - "$@"
}

# POST a JSON document to a webhook. -f makes HTTP 4xx/5xx a failure so the
# caller can report it instead of silently losing the notification.
post_json() {
    local url="$1" payload="$2"
    curl_secret_url "$url" -fs -X POST -H 'Content-Type: application/json' --max-time "$TIMEOUT" \
        -d "$payload" >/dev/null 2>&1
}

send_slack() {
    local title="$1" message="$2" text
    text=$(json_escape "*${title}*"$'\n'"${message}"$'\n'"${DISPLAY_URL}")
    post_json "$SLACK_WEBHOOK" "{\"text\":${text}}" || log_warn "Slack notification failed"
}

send_discord() {
    local title="$1" message="$2" text
    text=$(json_escape "**${title}**"$'\n'"${message}"$'\n'"${DISPLAY_URL}")
    post_json "$DISCORD_WEBHOOK" "{\"content\":${text}}" || log_warn "Discord notification failed"
}

send_telegram() {
    local title="$1" message="$2"
    local api="${WW_TELEGRAM_API:-https://api.telegram.org}"
    # Fields are url-encoded (a "&" in the URL would otherwise start a new
    # parameter) and sent as plain text: no parse_mode, so "_" and "*" in URLs
    # need no escaping.
    curl_secret_url "${api}/bot${TELEGRAM_TOKEN}/sendMessage" -fs -X POST --max-time "$TIMEOUT" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=${title}"$'\n'"${message}"$'\n'"${DISPLAY_URL}" \
        >/dev/null 2>&1 || log_warn "Telegram notification failed"
}

# --- Banner ---

print_banner() {
    [ "$QUIET" = true ] && return 0
    echo -e "${CYAN}"
    echo " ██╗    ██╗███████╗██████╗       ██╗    ██╗ █████╗ ████████╗ ██████╗██╗  ██╗███████╗██████╗ "
    echo " ██║    ██║██╔════╝██╔══██╗      ██║    ██║██╔══██╗╚══██╔══╝██╔════╝██║  ██║██╔════╝██╔══██╗"
    echo " ██║ █╗ ██║█████╗  ██████╔╝█████╗██║ █╗ ██║███████║   ██║   ██║     ███████║█████╗  ██████╔╝"
    echo " ██║███╗██║██╔══╝  ██╔══██╗╚════╝██║███╗██║██╔══██║   ██║   ██║     ██╔══██║██╔══╝  ██╔══██╗"
    echo " ╚███╔███╔╝███████╗██████╔╝      ╚███╔███╔╝██║  ██║   ██║   ╚██████╗██║  ██║███████╗██║  ██║"
    echo "  ╚══╝╚══╝ ╚══════╝╚═════╝        ╚══╝╚══╝ ╚═╝  ╚═╝   ╚═╝    ╚═════╝╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝"
    echo -e "${NC}"
    echo -e "                     Watch APIs & Websites for changes  v$VERSION"
    echo ""
}

# --- Usage ---

print_usage() {
    echo "Usage: web-watcher [options] <url>"
    echo ""
    echo "Arguments:"
    echo "  url                         URL to watch (API endpoint or website)"
    echo ""
    echo "Request Options:"
    echo "  -X, --method <METHOD>       HTTP method: GET, POST, PUT, etc. (default: GET)"
    echo "                              HEAD compares the response headers"
    echo "  -H, --header <header>       Add a custom header (repeatable)"
    echo "                              Example: -H 'Authorization: Bearer token123'"
    echo "  -d, --data <body>           Request body for POST/PUT requests"
    echo "  -C, --cookie <cookie>       Cookie string or file path"
    echo "  -A, --user-agent <ua>       Custom User-Agent string"
    echo "  --auth <user:pass>          Basic authentication credentials"
    echo "  --timeout <secs>            Request timeout in seconds (default: 15)"
    echo "  --no-follow                 Do not follow redirects"
    echo "  --insecure                  Allow insecure SSL connections"
    echo ""
    echo "Watch Options:"
    echo "  -i, --interval <secs>       Seconds between checks (default: 30)"
    echo "  -p, --threshold <percent>   Min change % (0-100) to trigger notification (default: 0 = any change)"
    echo "  -n, --max-runs <num>        Stop after N checks (0 = unlimited, default: 0)"
    echo "  --once                      Run a single check then exit (useful for cron)"
    echo "                              Exit: 0 no change, 1 error, 2 change, 130/143 interrupted"
    echo "  --baseline-file <file>      Persist baseline to disk; resumed on the next run"
    echo "                              (required for --once to detect changes)"
    echo "  --retries <num>             Attempts per check, the first included (default: 3;"
    echo "                              1 for POST, PATCH... so a request is never sent twice)"
    echo "  --retry-delay <secs>        Fixed delay between attempts in seconds (default: 5)"
    echo ""
    echo "Content Options:"
    echo "  -m, --mode <mode>           Watch mode: api, website, auto (default: auto)"
    echo "                              api     = compare the body (JSON, XML, etc.; JSON one field per line with jq 1.7+)"
    echo "                              website = extract text content, strip HTML tags"
    echo "                              auto    = detect from Content-Type header"
    echo "  -f, --filter <jq_expr>      jq filter for JSON responses (e.g., '.data.price');"
    echo "                              a response it cannot parse fails the check"
    echo "  -s, --selector <pattern>    Grep pattern to extract specific content from HTML;"
    echo "                              no match compares an empty selection"
    echo "  --strip-html                Force HTML tag stripping (useful with --mode api)"
    echo "  --full-page                 Keep navigation, header, footer, aside and cookie-banner text (website mode)"
    echo "  --ignore <regex>            Drop lines matching this pattern before comparing (repeatable)"
    echo "  --allow-empty               Accept an empty response replacing a non-empty baseline"
    echo "                              (by default the check fails and the baseline is kept)"
    echo ""
    echo "Notification Options:"
    echo "  --slack <url>               Slack incoming webhook URL"
    echo "  --discord <url>             Discord webhook URL"
    echo "  --telegram-token <token>    Telegram bot token"
    echo "  --telegram-chat <chat_id>   Telegram chat ID (required with --telegram-token)"
    echo "                              Defaults from WW_SLACK_WEBHOOK, WW_DISCORD_WEBHOOK,"
    echo "                              WW_TELEGRAM_TOKEN, WW_TELEGRAM_CHAT_ID (keeps secrets out of argv)"
    echo ""
    echo "Output Options:"
    echo "  -l, --log <file>            Log changes to a file"
    echo "  --snapshot-dir <dir>        Save the first response and each notified change"
    echo "  --diff                      Show unified diff of changes"
    echo "  --no-sound                  Disable terminal bell and macOS notification sound"
    echo "  -q, --quiet                 Suppress info output (only show changes)"
    echo "  -v, --verbose               Verbose debug output"
    echo "  --no-color                  Disable colored output (or set NO_COLOR)"
    echo "  -h, --help                  Show this help message"
    echo "  --version                   Show version"
    echo ""
    echo "Examples:"
    echo "  # Watch a JSON API for any change, check every 60s"
    echo "  web-watcher -i 60 https://api.example.com/products"
    echo ""
    echo "  # Watch sneaker stock API with auth header, filter price field"
    echo "  web-watcher -i 10 -H 'Authorization: Bearer mytoken' \\"
    echo "    -f '.products[].price' https://api.sneakers.com/v1/stock"
    echo ""
    echo "  # Watch a website, notify if more than 5% content changes"
    echo "  web-watcher -m website -p 5 -i 120 https://www.nike.com/launches"
    echo ""
    echo "  # Watch with POST request and custom body"
    echo "  web-watcher -X POST -H 'Content-Type: application/json' \\"
    echo "    -d '{\"query\": \"jordan 1\"}' https://api.shop.com/search"
    echo ""
    echo "  # Watch and log changes, save snapshots"
    echo "  web-watcher -i 30 -l changes.log --snapshot-dir ./snapshots \\"
    echo "    https://api.example.com/data"
    echo ""
    echo "  # Watch specific part of a webpage"
    echo "  web-watcher -m website -s 'class=\"product-price\"' -i 60 \\"
    echo "    https://www.shop.com/product/123"
    echo ""
    echo "  # Single check with persistent baseline (for cron jobs)"
    echo "  web-watcher --once --baseline-file /tmp/ww_status.txt https://api.example.com/status"
    echo ""
    echo "  # Watch Hacker News, ignoring the lines that always move"
    echo "  web-watcher --once -m website --ignore 'ago|points' --baseline-file /tmp/hn.txt https://news.ycombinator.com/"
}

# --- Dependency Check ---

# threshold_is_zero — any change counts, its size is only informative
threshold_is_zero() {
    [[ "$THRESHOLD" =~ ^0*(\.0*)?$ ]]
}

check_dependencies() {
    # Package names (for the install command) and reasons (for the message)
    local missing=() reasons=()

    if ! command -v curl &>/dev/null; then
        missing+=("curl")
        reasons+=("curl")
    fi

    if [ -n "$JQ_FILTER" ] && ! command -v jq &>/dev/null; then
        missing+=("jq")
        reasons+=("jq (required for --filter)")
    fi

    if command -v diff &>/dev/null; then
        HAS_DIFF=true
    else
        HAS_DIFF=false
        # Without diff every change measures 0%: none would ever be reported.
        if ! threshold_is_zero; then
            missing+=("diffutils")
            reasons+=("diff (required for --threshold)")
        fi
    fi

    if [ ${#missing[@]} -gt 0 ]; then
        local joined="" r
        for r in "${reasons[@]}"; do
            joined="${joined:+$joined, }$r"
        done
        log_error "Missing required dependencies: $joined"
        echo ""
        echo "Install them with:"
        if [[ "$OSTYPE" == "darwin"* ]]; then
            echo "  brew install ${missing[*]}"
        elif command -v apt-get &>/dev/null; then
            echo "  sudo apt-get install ${missing[*]}"
        elif command -v dnf &>/dev/null; then
            echo "  sudo dnf install ${missing[*]}"
        elif command -v pacman &>/dev/null; then
            echo "  sudo pacman -S ${missing[*]}"
        fi
        exit 1
    fi
}

# --- Argument Parsing ---

# require_int <option> <variable> <min> — require the variable to hold an
# integer >= min, at most 9 digits, and rewrite it in base 10: bash arithmetic
# reads a leading zero as octal, so 010 would count as 8 and 08 is an error.
require_int() {
    local option="$1" value="${!2}" min="$3"
    if ! [[ "$value" =~ ^[0-9]{1,9}$ ]] || [ "$value" -lt "$min" ]; then
        log_error "$option must be an integer >= $min (at most 9 digits) (got '$value')"
        exit 1
    fi
    printf -v "$2" '%d' "$((10#$value))"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -X|--method)
                METHOD="${2:?'--method requires a value'}"
                shift 2
                ;;
            -H|--header)
                HEADERS+=("${2:?'--header requires a value'}")
                shift 2
                ;;
            -d|--data)
                BODY="${2:?'--data requires a value'}"
                shift 2
                ;;
            -C|--cookie)
                COOKIES="${2:?'--cookie requires a value'}"
                shift 2
                ;;
            -A|--user-agent)
                USER_AGENT="${2:?'--user-agent requires a value'}"
                shift 2
                ;;
            --auth)
                AUTH="${2:?'--auth requires a value'}"
                shift 2
                ;;
            --timeout)
                TIMEOUT="${2:?'--timeout requires a value'}"
                require_int "--timeout" TIMEOUT 1
                shift 2
                ;;
            --no-follow)
                FOLLOW_REDIRECTS=false
                shift
                ;;
            --insecure)
                INSECURE=true
                shift
                ;;
            -i|--interval)
                INTERVAL="${2:?'--interval requires a value'}"
                require_int "--interval" INTERVAL 1
                shift 2
                ;;
            -p|--threshold)
                THRESHOLD="${2:?'--threshold requires a value'}"
                # Above 100% no change could ever be notified.
                if ! [[ "$THRESHOLD" =~ ^[0-9]+(\.[0-9]+)?$ ]] ||
                    [ "$(LC_ALL=C awk -v t="$THRESHOLD" 'BEGIN { print (t > 100) ? 1 : 0 }')" = 1 ]; then
                    log_error "Threshold must be a number between 0 and 100 (got '$THRESHOLD')"
                    exit 1
                fi
                shift 2
                ;;
            -n|--max-runs)
                MAX_RUNS="${2:?'--max-runs requires a value'}"
                require_int "--max-runs" MAX_RUNS 0
                shift 2
                ;;
            --once)
                ONCE=true
                shift
                ;;
            --baseline-file)
                BASELINE_FILE="${2:?'--baseline-file requires a value'}"
                shift 2
                ;;
            --retries)
                RETRIES="${2:?'--retries requires a value'}"
                require_int "--retries" RETRIES 1
                shift 2
                ;;
            --retry-delay)
                RETRY_DELAY="${2:?'--retry-delay requires a value'}"
                require_int "--retry-delay" RETRY_DELAY 0
                shift 2
                ;;
            -m|--mode)
                MODE="${2:?'--mode requires a value'}"
                if [[ ! "$MODE" =~ ^(api|website|auto)$ ]]; then
                    log_error "Mode must be one of: api, website, auto"
                    exit 1
                fi
                shift 2
                ;;
            -f|--filter)
                JQ_FILTER="${2:?'--filter requires a value'}"
                shift 2
                ;;
            -s|--selector)
                SELECTOR="${2:?'--selector requires a value'}"
                local rc=0
                # Same grep flags as process_content: exit 2 means a bad pattern.
                printf '' | grep -ai -e "$SELECTOR" >/dev/null 2>&1 || rc=$?
                if [ "$rc" -gt 1 ]; then
                    log_error "--selector: invalid pattern '$SELECTOR'"
                    exit 1
                fi
                shift 2
                ;;
            --strip-html)
                STRIP_HTML=true
                shift
                ;;
            --full-page)
                FULL_PAGE=true
                shift
                ;;
            --ignore)
                local pattern="${2:?'--ignore requires a value'}" rc=0
                printf '' | LC_ALL=C grep -aE -e "$pattern" >/dev/null 2>&1 || rc=$?
                if [ "$rc" -gt 1 ]; then
                    log_error "--ignore: invalid regular expression '$pattern'"
                    exit 1
                fi
                IGNORE_PATTERNS+=("$pattern")
                shift 2
                ;;
            --allow-empty)
                ALLOW_EMPTY=true
                shift
                ;;
            --slack)
                SLACK_WEBHOOK="${2:?'--slack requires a value'}"
                shift 2
                ;;
            --discord)
                DISCORD_WEBHOOK="${2:?'--discord requires a value'}"
                shift 2
                ;;
            --telegram-token)
                TELEGRAM_TOKEN="${2:?'--telegram-token requires a value'}"
                shift 2
                ;;
            --telegram-chat)
                TELEGRAM_CHAT_ID="${2:?'--telegram-chat requires a value'}"
                shift 2
                ;;
            -l|--log)
                LOG_FILE="${2:?'--log requires a value'}"
                shift 2
                ;;
            --snapshot-dir)
                SNAPSHOT_DIR="${2:?'--snapshot-dir requires a value'}"
                shift 2
                ;;
            --diff)
                SHOW_DIFF=true
                shift
                ;;
            --no-sound)
                SOUND=false
                shift
                ;;
            -q|--quiet)
                QUIET=true
                shift
                ;;
            -v|--verbose)
                VERBOSE=true
                shift
                ;;
            --no-color)
                COLOR_OFF=true
                shift
                ;;
            -h|--help)
                print_banner
                print_usage
                exit 0
                ;;
            --version)
                echo "web-watcher v$VERSION"
                exit 0
                ;;
            -*)
                log_error "Unknown option: $1"
                echo "Use --help for usage information."
                exit 1
                ;;
            *)
                if [ -z "$URL" ]; then
                    URL="$1"
                else
                    log_error "Unexpected argument: $(redact_url "$1")"
                    exit 1
                fi
                shift
                ;;
        esac
    done

    if [ -z "$URL" ]; then
        log_error "No URL provided."
        echo "Use --help for usage information."
        exit 1
    fi

    # Validate URL scheme (case-insensitive, as curl treats it)
    if [[ ! "$URL" =~ ^[Hh][Tt][Tt][Pp]([Ss])?:// ]]; then
        # The scheme is missing or mistyped: drop all that precedes the last "@".
        case "$URL" in
            *@*) URL="@${URL##*@}" ;;
        esac
        log_error "Invalid URL: '$(redact_url "$URL")' — must start with http:// or https://"
        exit 1
    fi

    DISPLAY_URL=$(redact_url "$URL")
    if [ -n "$AUTH" ] || [ -n "$COOKIES" ] || [ "$DISPLAY_URL" != "$URL" ]; then
        PRIVATE=true
    elif [ ${#HEADERS[@]} -gt 0 ]; then
        local header
        for header in "${HEADERS[@]}"; do
            # "@file" makes curl read the headers from a file: assume secrets.
            if [[ "$header" == @* ]] || is_secret_name "${header%%[:;]*}"; then PRIVATE=true; fi
        done
    fi

    # Method names are case-sensitive: neither the server nor build_curl_cmd
    # takes "post" for POST. A custom method is sent as it is written.
    local method
    method=$(printf '%s' "$METHOD" | LC_ALL=C tr '[:lower:]' '[:upper:]')
    case "$method" in
        GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|TRACE) METHOD="$method" ;;
    esac

    if [ "$METHOD" = HEAD ]; then
        if [ -n "$BODY" ]; then
            log_error "--data cannot be used with --method HEAD: a HEAD request has no body"
            exit 1
        fi
        # The headers are compared, whatever type of body they announce.
        if [ "$MODE" = auto ]; then MODE="api"; fi
    fi

    if [ -z "$RETRIES" ]; then
        # RFC 9110: only these methods can be sent again without repeating
        # their effect. An explicit --retries is the user's own decision.
        case "$METHOD" in
            GET|HEAD|OPTIONS|TRACE|PUT|DELETE)
                RETRIES="$DEFAULT_RETRIES" ;;
            *)
                RETRIES="$DEFAULT_RETRIES_NON_IDEMPOTENT" ;;
        esac
    fi

    # Without "=", curl reads the value as a file name and says nothing when it
    # isn't there: the page would be watched signed out.
    if [ -n "$COOKIES" ] && [[ "$COOKIES" != *=* ]] && [ ! -r "$COOKIES" ]; then
        log_error "Cookie file not found: '$COOKIES' (a cookie string is written name=value)"
        exit 1
    fi

    # One Telegram setting without the other would be silently ignored.
    if { [ -n "$TELEGRAM_TOKEN" ] && [ -z "$TELEGRAM_CHAT_ID" ]; } ||
        { [ -z "$TELEGRAM_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; }; then
        log_error "Telegram needs both a bot token and a chat ID (--telegram-token and --telegram-chat)"
        exit 1
    fi
}

# validate_jq_filter — compile --filter without running it (needs jq, so it
# runs after check_dependencies). jq exits 3 on a compile error.
validate_jq_filter() {
    [ -n "$JQ_FILTER" ] || return 0
    local err rc=0
    err=$(jq -n "if false then ($JQ_FILTER) else empty end" 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_error "--filter: invalid jq expression '$JQ_FILTER'"
        [ -n "$err" ] && printf '%s\n' "$err" | head -3 >&2
        exit 1
    fi
}

# prepare_parent_dir <option> <file> — create the directory holding <file>
# and make sure it is writable, so a bad path fails before the first fetch
# instead of crashing the watcher later.
prepare_parent_dir() {
    local option="$1" file="$2" dir
    dir="${file%/*}"
    [ "$dir" = "$file" ] && dir="."
    [ -z "$dir" ] && dir="/"
    if ! mkdir -p -- "$dir" 2>/dev/null || [ ! -d "$dir" ] || [ ! -w "$dir" ] ||
        [ -d "$file" ] || { [ -e "$file" ] && [ ! -w "$file" ]; }; then
        log_error "$option: cannot write '$file'"
        exit 1
    fi
}

# check_path_conflicts — refuse to give one file two roles. "-ef" compares the
# files themselves, so "./x", a symlink, a hard link or another letter case on
# a case-insensitive disk are all recognized. It needs both files to exist:
# the log, created anyway by its first line, is created first.
check_path_conflicts() {
    local conflict="" created=false
    if [ -n "$LOG_FILE" ] && [ -n "$BASELINE_FILE" ]; then
        if [ ! -e "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ]; then created=true; fi
        if ! { : >> "$LOG_FILE"; } 2>/dev/null; then
            log_error "--log: cannot write '$LOG_FILE'"
            exit 1
        fi
        if [ "$LOG_FILE" -ef "$BASELINE_FILE" ]; then
            conflict="--log and --baseline-file"
        fi
        if [ "$created" = true ] && [ -n "$conflict" ]; then rm -f -- "$LOG_FILE"; fi
    fi
    # The files curl reads for the request. A cookie string is no file name, and
    # matches nothing here.
    local inputs=("--cookie:$COOKIES") input header
    case "$BODY" in @*) inputs+=("--data:${BODY#@}") ;; esac
    if [ ${#HEADERS[@]} -gt 0 ]; then
        for header in "${HEADERS[@]}"; do
            case "$header" in @*) inputs+=("--header:${header#@}") ;; esac
        done
    fi
    for input in "${inputs[@]}"; do
        if [ -n "$LOG_FILE" ] && [ "${input#*:}" -ef "$LOG_FILE" ]; then
            conflict="${input%%:*} and --log"
        elif [ -n "$BASELINE_FILE" ] && [ "${input#*:}" -ef "$BASELINE_FILE" ]; then
            conflict="${input%%:*} and --baseline-file"
        fi
    done
    if [ -n "$conflict" ]; then
        log_error "$conflict are the same file: use a different path for each"
        exit 1
    fi
}

prepare_output_paths() {
    # The directory first: a file option naming the same path is then refused.
    if [ -n "$SNAPSHOT_DIR" ]; then
        if ! mkdir -p -- "$SNAPSHOT_DIR" 2>/dev/null || [ ! -w "$SNAPSHOT_DIR" ]; then
            log_error "--snapshot-dir: cannot write '$SNAPSHOT_DIR'"
            exit 1
        fi
    fi
    if [ -n "$LOG_FILE" ]; then
        prepare_parent_dir "--log" "$LOG_FILE"
    fi
    if [ -n "$BASELINE_FILE" ]; then
        prepare_parent_dir "--baseline-file" "$BASELINE_FILE"
    fi
    check_path_conflicts
}

# --- Build curl command ---

# Response delimiter — unlikely to appear in real content
RESPONSE_DELIM="__WW_DELIM_7f3a9e__"

build_curl_cmd() {
    # -g: "[1]" or "{a,b}" in the URL is sent as it is. curl would otherwise
    # refuse it, or fetch several URLs and glue their bodies together.
    CURL_CMD=(curl -g -sS -w "\n${RESPONSE_DELIM}HTTP_CODE:%{http_code}\n${RESPONSE_DELIM}CONTENT_TYPE:%{content_type}" --max-time "$TIMEOUT")

    # Method. -X forces it on every request of a redirect chain, so a POST
    # answered with 302 or 303 would be posted a second time. -d alone lets curl
    # go on with GET there; after a 301 the POST moves to the new URL.
    # With -X HEAD curl would wait for a body that never comes: -I does not,
    # and prints the response headers.
    if [ "$METHOD" = POST ]; then
        CURL_CMD+=(--post301 -d "$BODY")
    elif [ "$METHOD" = HEAD ]; then
        CURL_CMD+=(-I)
    else
        CURL_CMD+=(-X "$METHOD")
    fi

    # Headers
    if [ ${#HEADERS[@]} -gt 0 ]; then
        for h in "${HEADERS[@]}"; do
            CURL_CMD+=(-H "$h")
        done
    fi

    # User-Agent
    CURL_CMD+=(-A "$USER_AGENT")

    # Body
    if [ -n "$BODY" ] && [ "$METHOD" != POST ]; then
        CURL_CMD+=(-d "$BODY")
    fi

    # Cookies
    if [ -n "$COOKIES" ]; then
        CURL_CMD+=(--cookie "$COOKIES")
    fi

    # Auth
    if [ -n "$AUTH" ]; then
        CURL_CMD+=(-u "$AUTH")
    fi

    # Follow redirects
    if [ "$FOLLOW_REDIRECTS" = true ]; then
        CURL_CMD+=(-L)
    fi

    # Insecure
    if [ "$INSECURE" = true ]; then
        CURL_CMD+=(-k)
    fi

    # -- separates options from URL (prevents URL starting with - being treated as flag)
    CURL_CMD+=(-- "$URL")
}

# --- Fetch URL ---

fetch_url() {
    local attempt=1

    build_curl_cmd
    ensure_work_dir

    while [ "$attempt" -le "$RETRIES" ]; do
        log_verbose "Attempt $attempt/$RETRIES — fetching $DISPLAY_URL"

        local raw_output reason
        raw_output=$("${CURL_CMD[@]}" 2> "$WORK_DIR/curl.err") || {
            reason=$(head -n 1 "$WORK_DIR/curl.err")
            log_warn "Request failed (attempt $attempt/$RETRIES)${reason:+: ${reason#curl: }}"
            if [ "$attempt" -lt "$RETRIES" ]; then
                log_verbose "Retrying in ${RETRY_DELAY}s..."
                wait_sleep "$RETRY_DELAY"
            fi
            attempt=$((attempt + 1))
            continue
        }

        # Parse the trailer curl appends after the body. Only its last
        # occurrence counts, so a body line that happens to start with the
        # delimiter is kept as content. Parameter expansion, no subprocess.
        local http_code content_type response meta
        meta="${raw_output##*"$RESPONSE_DELIM"HTTP_CODE:}"
        http_code="${meta%%$'\n'*}"
        content_type="${meta#*"$RESPONSE_DELIM"CONTENT_TYPE:}"
        response="${raw_output%$'\n'"$RESPONSE_DELIM"HTTP_CODE:*}"
        # Header lines end with CRLF: compare, log and match them without the CR.
        if [ "$METHOD" = HEAD ]; then response="${response//$'\r'/}"; fi

        # Check HTTP status
        if [[ "$http_code" =~ ^[45] ]]; then
            log_warn "HTTP $http_code received (attempt $attempt/$RETRIES)"
            if [ "$attempt" -lt "$RETRIES" ]; then
                wait_sleep "$RETRY_DELAY"
            fi
            attempt=$((attempt + 1))
            continue
        fi

        log_verbose "HTTP $http_code — Content-Type: $content_type"

        # Return results via global variables
        LAST_RESPONSE="$response"
        LAST_HTTP_CODE="$http_code"
        LAST_CONTENT_TYPE="$content_type"
        return 0
    done

    log_error "All $RETRIES attempts failed for $DISPLAY_URL"
    log_to_file "FETCH_FAILED — All $RETRIES attempts failed"
    return 1
}

# is_blank <text> — nothing but whitespace, tested on bytes
is_blank() {
    local LC_ALL=C
    case "$1" in
        *[![:space:]]*) return 1 ;;
    esac
}

# requests_range — did the user ask for a part of the document (-H 'Range: ...')?
requests_range() {
    local h
    [ ${#HEADERS[@]} -gt 0 ] || return 1
    for h in "${HEADERS[@]}"; do
        case "$h" in
            [Rr][Aa][Nn][Gg][Ee]:*) return 0 ;;
        esac
    done
    return 1
}

# end_conditional_headers — the baseline has just been taken from a full
# response, so it is not the version that If-None-Match or If-Modified-Since
# names: a later 304 would mean that version, and pass for "no change". A watch
# stops sending them. A single check cannot tell the next one: it warns.
end_conditional_headers() {
    local h kept=()
    [ ${#HEADERS[@]} -gt 0 ] || return 0
    for h in "${HEADERS[@]}"; do
        case "$h" in
            [Ii][Ff]-[Nn][Oo][Nn][Ee]-[Mm][Aa][Tt][Cc][Hh]:* | [Ii][Ff]-[Mm][Oo][Dd][Ii][Ff][Ii][Ee][Dd]-[Ss][Ii][Nn][Cc][Ee]:*) ;;
            *) kept+=("$h") ;;
        esac
    done
    [ ${#kept[@]} -lt ${#HEADERS[@]} ] || return 0
    if [ "$ONCE" = true ]; then
        if [ -n "$BASELINE_FILE" ]; then
            log_warn "The conditional header does not name the new baseline: update it, or the next check can take a return to the earlier version for no change"
        fi
        return 0
    fi
    log_info "The conditional header does not name the new baseline: no longer sent"
    HEADERS=()
    if [ ${#kept[@]} -gt 0 ]; then HEADERS=("${kept[@]}"); fi
}

# response_problem <has_baseline> <baseline> — print why the last response must
# not be compared, or nothing when it can be. An outage often looks like an
# empty page, so an empty body fails the check when there is something to lose:
# a non-empty baseline, or a --filter left with nothing to read. It is content
# when the server says so (204, 205, a redirect with --no-follow), when the
# baseline is empty too, or with --allow-empty.
response_problem() {
    local has_baseline="$1" baseline="$2"

    case "$LAST_HTTP_CODE" in
        206)
            if ! requests_range; then
                echo "partial content (HTTP 206) that was not asked for"
                return 0
            fi
            ;;
        204|205)
            return 0
            ;;
        3*)
            if [ "$FOLLOW_REDIRECTS" = true ]; then
                echo "redirect without a destination (HTTP $LAST_HTTP_CODE)"
            fi
            return 0
            ;;
    esac

    if [ "$ALLOW_EMPTY" = true ] || ! is_blank "$LAST_RESPONSE"; then
        return 0
    fi
    if [ -n "$JQ_FILTER" ]; then
        echo "empty response (HTTP $LAST_HTTP_CODE), nothing for --filter to read"
    elif [ "$has_baseline" = true ] && ! is_blank "$baseline"; then
        echo "empty response (HTTP $LAST_HTTP_CODE); if this page can really become empty, add --allow-empty"
    fi
}

# --- Content Processing ---

# content_type_is <json|html> <content_type> — case-insensitive Content-Type
# test, in-process (no echo | grep per check).
content_type_is() {
    local re rc=0
    case "$1" in
        json) re='(application|text)/json|application/[^;]*\+json' ;;
        html) re='text/html|application/xhtml' ;;
        *) return 1 ;;
    esac
    shopt -s nocasematch
    [[ "$2" =~ $re ]] || rc=1
    shopt -u nocasematch
    return "$rc"
}

detect_mode() {
    local content_type="$1"

    if [ "$MODE" != "auto" ]; then
        echo "$MODE"
        return
    fi

    if content_type_is json "$content_type"; then
        echo "api"
    elif content_type_is html "$content_type"; then
        echo "website"
    else
        echo "api"
    fi
}

# Decode the HTML entities that commonly appear in page text (byte-oriented,
# so it is safe on any input encoding). Used by the sed/awk fallback only.
decode_html_entities() {
    sed 's/&nbsp;/ /g; s/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g; s/&#39;/'"'"'/g; s/&#x27;/'"'"'/g; s/&apos;/'"'"'/g;
         s/&euro;/€/g; s/&copy;/©/g; s/&reg;/®/g; s/&amp;/\&/g'
}

# Perl stripper: remove comments and raw blocks in opening order (what looks
# like one inside a quoted attribute value is neither), then tags. Decode named
# and numeric entities once to UTF-8 bytes, preserving invalid code points and
# leaving the original page bytes untouched.
strip_html_tags_perl() {
    perl -0777 -MEncode -pe '
        my $raw = "script|style|noscript|svg|template|title";
        $raw .= "|nav|header|footer|aside" unless ($ENV{WW_FULL_PAGE} // "false") eq "true";
        # Raw blocks end at their first closing tag; nested nav blocks are
        # deliberately cut at the first </nav>, without balancing nesting.
        # A tag name ends at a space, "/" or ">": <nav-bar> is not a <nav>.
        # Only a self-closing svg is a block of its own: HTML ignores the "/"
        # of <script/>, whose code goes on until </script>.
        # The last alternative keeps any other tag whole, attributes included.
        s/<!--.*?(?:-->|\z)|<head(?=[\s\/>])[^>]*>.*?(?:<\/head\s*>|(?=<body[\s\/>]))|<svg(?=[\s\/>])[^>"'"'"']*(?:(?:"[^"]*"|'"'"'[^'"'"']*'"'"')[^>"'"'"']*)*\/>|<($raw)(?=[\s\/>])[^>]*>.*?<\/\1\s*>|(<[a-z](?:[^>=]++|=\s*+(?:"[^"]*+"|'"'"'[^'"'"']*+'"'"')|=)*+>)/$2 \/\/ " "/gise;
        s/[\r\n]+/ /g;
        # Tags, quote-aware: a ">" inside a quoted attribute value does not
        # end the tag, so the rest of the attribute cannot leak into the text.
        s/<[a-zA-Z!\/?][^>"'"'"']*(?:(?:"[^"]*"|'"'"'[^'"'"']*'"'"')[^>"'"'"']*)*>/
            $& =~ m{^<\/?(?:p|div|section|article|main|li|tr|td|th|ul|ol|dl|dt|dd|h[1-6]|pre|blockquote|table|br|hr|form|figure|option)(?=[\s\/>])}i
                ? "\n" : " ";
        /ge;
        # Anything left that still looks like a tag (unbalanced quotes).
        s/<[a-zA-Z!\/?][^>]*>/ /gs;
        my %named = (
            nbsp => 32, lt => 60, gt => 62, quot => 34, apos => 39,
            amp => 38, euro => 0x20AC, copy => 0xA9, reg => 0xAE
        );
        s/&(?:#(\d+)|#[xX]([0-9a-fA-F]+)|(nbsp|lt|gt|quot|apos|amp|euro|copy|reg));/
            my $n = defined($1) ? 0 + $1 : defined($2) ? hex($2) : $named{$3};
            $n == 0 || $n >= 0x110000 || ($n >= 0xD800 && $n <= 0xDFFF)
                ? $& : Encode::encode_utf8(chr($n));
        /ge;
    '
}

# Streaming, byte-oriented awk fallback: skip comments/raw blocks in opening
# order, scan quoted tags, and separate blocks. Use the limited sed entity
# decoder; the caller normalizes each output line. Search windows stay bounded
# so even a minified document does not repeatedly copy/lowercase its suffix.
# <head> is no raw block here: its end tag may be omitted, and the elements
# that hold text in it (title, script, style...) are raw blocks themselves.
strip_html_tags_sed() {
    awk -v full="$( [ "${WW_FULL_PAGE:-false}" = true ] && echo 1 || echo 0 )" '
        BEGIN { state = "TEXT" }
        {
            size = length($0)
            offset = 1
            while (offset <= size) {
                window = substr($0, offset, 4096)
                limit = length(window)
                # Keep lookahead for TEXT classification and skipped delimiters.
                if (offset + limit <= size) limit -= 16
                pos = 1
                while (pos <= limit) {
                    rest = substr(window, pos)
                    width = length(rest)
                    if (state == "TEXT") {
                        at = index(rest, "<")
                        if (!at) {
                            printf "%s", rest
                            pos += width
                            continue
                        }
                        if (pos + at - 1 > limit) {
                            printf "%s", substr(rest, 1, limit - pos + 1)
                            pos = limit + 1
                            continue
                        }
                        printf "%s", substr(rest, 1, at - 1)
                        pos += at - 1
                        # Look ahead in the record, including across a window edge.
                        if (substr(window, pos, 4) == "<!--") {
                            state = "COMMENT"
                            pos += 4
                            printf " "
                        } else if (substr(window, pos + 1, 1) ~ /^[a-zA-Z\/!?]$/) {
                            state = "TAG"
                            closing = (substr(window, pos + 1, 1) == "/")
                            pos += 1 + closing
                            name = quote = ""
                            naming = 1
                            selfclosing = valued = 0
                        } else {
                            printf "<"
                            pos++
                        }
                    } else if (state == "TAG") {
                        for (i = 1; i <= width; i++) {
                            c = substr(rest, i, 1)
                            opens = (quote == "" && valued && (c == "\"" || c == "'"'"'"))
                            if (quote == "" && c != ">" && c !~ /^[[:space:]]$/) {
                                selfclosing = (c == "/")
                                # A quote opens a value only after "=".
                                valued = (c == "=")
                            }
                            if (quote != "") {
                                if (c == quote) quote = ""
                            } else if (opens) {
                                quote = c
                                naming = 0
                            } else if (c == ">") {
                                state = "TEXT"
                                if (!closing && !(selfclosing && name == "svg") && (name ~ /^(script|style|noscript|svg|template|title)$/ ||
                                    (full != 1 && name ~ /^(nav|header|footer|aside)$/))) {
                                    state = "RAW"
                                    raw_close = "</" name
                                    raw_end = 0
                                    printf " "
                                } else if (name ~ /^(p|div|section|article|main|li|tr|td|th|ul|ol|dl|dt|dd|h[1-6]|pre|blockquote|table|br|hr|form|figure|option)$/) {
                                    printf "\n"
                                } else {
                                    printf " "
                                }
                                i++
                                break
                            } else if (c ~ /^[[:space:]\/]$/) {
                                naming = 0
                            } else if (naming && length(name) <= 10) {
                                # No recognized name exceeds ten bytes. Cap unknown
                                # names too, avoiding growing-string concatenation.
                                name = name tolower(c)
                            }
                        }
                        pos += i - 1
                    } else {
                        # COMMENT and RAW skip chunks with index(), never per byte.
                        needle = (state == "COMMENT" ? "-->" : (raw_end ? ">" : raw_close))
                        search = (state == "RAW" && !raw_end ? tolower(rest) : rest)
                        if (state == "RAW" && !raw_end) {
                            # </header-menu> does not close a <header>.
                            at = match(search, raw_close "([[:space:]/>]|$)")
                            # A window edge is not a tag-name boundary; a record end is.
                            if (at && at + length(needle) - 1 == width && offset + pos + width - 1 <= size) at = 0
                        } else {
                            at = index(search, needle)
                        }
                        if (at) {
                            pos += at - 1 + length(needle)
                            if (state == "RAW" && !raw_end) {
                                raw_end = 1
                            } else {
                                state = "TEXT"
                                printf " "
                            }
                        } else if (offset + pos + width - 1 <= size) {
                            # Retain enough overlap for a delimiter crossing windows,
                            # and for a whole name whose boundary is in the next one.
                            pos += width - length(needle)
                        } else {
                            pos += width
                        }
                    }
                }
                offset += pos - 1
            }
            if (state == "TEXT") printf " "
            # A record separator is whitespace, including inside an open tag.
            if (state == "TAG") naming = 0
        }
        END { printf "\n" }
    ' |
    decode_html_entities
}

drop_consent_lines() {
    awk '
        {
            line = tolower($0)
            hits = (line ~ /(^|[^a-z])cookies?([^a-z]|$)/)
            hits += (line ~ /consent/)
            hits += (line ~ /gdpr/)
            hits += (line ~ /ccpa/)
            hits += (line ~ /accept all/)
            hits += (line ~ /reject all/)
            hits += (line ~ /manage (preferences|choices|cookies|settings)/)
            hits += (line ~ /privacy (policy|preferences|choices)/)
            hits += (line ~ /tracking technolog/)
            hits += (line ~ /advertising partners/)
            hits += (line ~ /legitimate interest/)
            action = (line ~ /accept|reject|decline|agree|allow|manage|preferences|settings|choices|opt[ -]out|we use cookies|this (site|website) uses cookies|by continuing|learn more|privacy policy|cookie policy/)
            if (hits >= 2 || (hits == 1 && length($0) < 120 && action)) next
            print
        }
    '
}

resolve_html_stripper() {
    if [ -n "${WW_HTML_STRIPPER:-}" ]; then
        printf '%s\n' "$WW_HTML_STRIPPER"
    elif command -v webindex >/dev/null 2>&1; then
        echo webindex
    elif command -v perl >/dev/null 2>&1; then
        echo perl
    else
        echo sed
    fi
}

strip_html_tags_webindex() {
    # main creates WORK_DIR before stripping and the EXIT trap removes it, so
    # an interrupted extraction leaves no file behind.
    local tmp="${WORK_DIR:?}/page.html" output rc=0 fallback=perl
    cat > "$tmp" || return $?
    if [ "$FULL_PAGE" = true ]; then
        output=$(webindex extract "$tmp" --full-page) || rc=$?
    else
        output=$(webindex extract "$tmp") || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        if ! command -v perl >/dev/null 2>&1; then fallback="sed"; fi
        log_warn "webindex extract failed (exit $rc), falling back to $fallback"
        rc=0
        if [ "$fallback" = perl ]; then
            output=$(strip_html_tags_perl < "$tmp") || rc=$?
        else
            output=$(strip_html_tags_sed < "$tmp") || rc=$?
        fi
        # The outer filter is skipped for webindex, so apply the legacy
        # consent policy here only when a legacy backend actually ran.
        if [ "$FULL_PAGE" = false ]; then
            output=$(printf '%s\n' "$output" |
                sed -e 's/[[:space:]][[:space:]]*/ /g' \
                    -e 's/^ //' -e 's/ $//' -e '/^$/d' |
                drop_consent_lines) || rc=$?
        fi
    fi
    if [ "$rc" -eq 0 ]; then
        printf '%s\n' "$output" || rc=$?
    fi
    rm -f "$tmp"
    return "$rc"
}

strip_html_tags() {
    # Remove comments, raw blocks and tags, decode entities, then
    # normalize whitespace within each line. WW_HTML_STRIPPER=webindex|perl|sed
    # forces an implementation; auto prefers webindex, then perl, then sed.
    local stripper
    stripper=$(resolve_html_stripper)
    log_verbose "HTML stripper: $stripper"

    # Under LC_ALL=C every tool works on bytes, never rejecting or
    # reinterpreting multibyte sequences. webindex handles input decoding;
    # the other backends preserve input bytes and emit UTF-8 for entities.
    (
        export LC_ALL=C
        export WW_FULL_PAGE="$FULL_PAGE"
        if [ "$stripper" = webindex ]; then
            strip_html_tags_webindex
        elif [ "$stripper" = perl ]; then
            strip_html_tags_perl
        else
            strip_html_tags_sed
        fi |
        sed -e 's/[[:space:]][[:space:]]*/ /g' \
            -e 's/^ //' -e 's/ $//' -e '/^$/d' |
        if [ "$FULL_PAGE" = true ] || [ "$stripper" = webindex ]; then
            cat
        else
            drop_consent_lines
        fi
    )
}

apply_ignore_patterns() {
    if [ ${#IGNORE_PATTERNS[@]} -gt 0 ]; then
        local args=() pattern rc=0
        for pattern in "${IGNORE_PATTERNS[@]}"; do
            args+=(-e "$pattern")
        done
        LC_ALL=C grep -avE "${args[@]}" || rc=$?
        if [ "$rc" -gt 1 ]; then
            log_error "ignore filter failed (grep exit $rc)"
            return 1
        fi
    else
        cat
    fi
}

# setup_json_normalize — enable `jq .` normalization only with a jq that keeps
# number literals as written (1.7+). jq 1.6 prints numbers as doubles:
# 1234567890123456789 and ...790 both become ...800, which would hide a change.
JSON_NORMALIZE=false
setup_json_normalize() {
    command -v jq >/dev/null 2>&1 || return 0
    if [ "$(printf '1234567890123456789\n' | jq . 2>/dev/null)" = 1234567890123456789 ]; then
        JSON_NORMALIZE=true
    else
        log_verbose "jq rounds large numbers (jq < 1.7): JSON responses compared as is"
    fi
}

# invalid_line_count <text> — number of lines holding bytes that are no text in
# the current locale: "." matches no such byte. Counting reads the whole input,
# so printf is never cut short by a closed pipe.
invalid_line_count() {
    printf '%s\n' "$1" | grep -acxv '.*' || [ $? -eq 1 ]
}

# select_lines <text> — print the lines matching --selector, with the exit
# status of grep. The user's locale lets -i fold accented letters, but in UTF-8
# grep can miss a match on a line that is not UTF-8 (an ISO-8859-1 page, say):
# such lines, and only them, are matched on bytes too. The line numbers put the
# matches of both passes in order, each line once.
select_lines() {
    local text="$1" matches bytes invalid rc=0
    if [ "$(invalid_line_count "$text")" = 0 ]; then
        printf '%s\n' "$text" | grep -ai -e "$SELECTOR"
        return
    fi
    matches=$(printf '%s\n' "$text" | grep -ain -e "$SELECTOR") || rc=$?
    [ "$rc" -le 1 ] || return "$rc"
    rc=0
    bytes=$(printf '%s\n' "$text" | LC_ALL=C grep -ain -e "$SELECTOR") || rc=$?
    [ "$rc" -le 1 ] || return "$rc"
    invalid=$(printf '%s\n' "$text" | grep -anxv '.*')
    bytes=$(LC_ALL=C awk -F : 'NR == FNR { invalid[$1]; next } $1 in invalid' \
        <(printf '%s\n' "$invalid") <(printf '%s\n' "$bytes"))
    [ -n "$matches$bytes" ] || return 1
    printf '%s\n' "$matches" "$bytes" | LC_ALL=C sed '/^$/d' |
        LC_ALL=C sort -t : -k 1,1n -u | LC_ALL=C cut -d : -f 2-
}

# Exit status of process_content when --filter fails on a response.
FILTER_FAILED_RC=3

# process_content <content> <mode> — print the text to compare. Returns
# FILTER_FAILED_RC when jq fails (an HTML error page served with a 200, say):
# the check fails and the baseline is kept, rather than comparing raw bytes.
process_content() {
    local content="$1"
    local resolved_mode="$2"
    local content_type="${3:-}"

    # Apply jq filter for JSON
    # printf rather than echo throughout: a response consisting of "-n" or
    # "-e" would otherwise be swallowed as an echo option.
    if [ -n "$JQ_FILTER" ]; then
        local filtered
        if filtered=$(printf '%s\n' "$content" | jq -r "$JQ_FILTER" 2>/dev/null); then
            content="$filtered"
            # A misspelled or renamed field is no error for jq, which prints
            # null or nothing: without a word, the watch would never alert.
            local nothing='^([[:space:]]|null)*$'
            if [[ "$filtered" =~ $nothing ]]; then
                log_warn "jq filter selected nothing (empty or null): check it against the response"
            fi
        else
            log_error "jq filter failed on this response (not JSON?); baseline kept"
            return "$FILTER_FAILED_RC"
        fi
    elif [ "$JSON_NORMALIZE" = true ] && [ "$resolved_mode" = api ] && content_type_is json "$content_type"; then
        # One field per line (key order kept), so minified JSON yields a
        # meaningful change percentage. A body that is not JSON stays raw.
        local normalized
        if normalized=$(printf '%s\n' "$content" | jq . 2>/dev/null); then
            content="$normalized"
        fi
    fi

    # Apply grep selector. No match is an empty selection, compared as usual:
    # the watched lines disappearing is itself a change.
    if [ -n "$SELECTOR" ]; then
        local selected rc=0
        selected=$(select_lines "$content" 2>/dev/null) || rc=$?
        if [ "$rc" -gt 1 ]; then
            log_error "selector failed (grep exit $rc)"
            return 1
        fi
        if [ "$rc" -eq 1 ]; then
            log_warn "Selector pattern not found, comparing an empty selection"
        fi
        content="$selected"
    fi

    # Strip HTML if website mode or forced (nothing to strip in an empty selection)
    if [ -n "$content" ] && { [ "$resolved_mode" = "website" ] || [ "$STRIP_HTML" = true ]; }; then
        if ! content=$(printf '%s\n' "$content" | strip_html_tags); then
            log_error "HTML text extraction failed; baseline kept"
            return 1
        fi
    fi

    printf '%s\n' "$content" | apply_ignore_patterns
}

# --- Change Detection ---

# diff exits 1 when the texts differ: only above that did it fail.
diff_lines() {
    diff -a <(printf '%s\n' "$1") <(printf '%s\n' "$2") 2>/dev/null || [ $? -eq 1 ]
}

# calculate_change_percent <old> <new> — print the share of changed lines, not
# rounded for display: the threshold is compared with this value. Ten decimals
# absorb the binary error of the division (57 lines of 100 is exactly 57).
# Fails when diff does.
calculate_change_percent() {
    local old="$1"
    local new="$2"

    if [ -z "$old" ] && [ -z "$new" ]; then
        echo "0"
        return
    fi

    # Nothing in common, even with blank lines on the other side.
    if [ -z "$old" ] || [ -z "$new" ]; then
        echo "100"
        return
    fi

    # One awk pass reads both sides (line totals), then their diff (lines
    # removed "<" and added ">", counted separately to avoid double-counting).
    # The percentage is relative to the longer side. LC_ALL=C forces a
    # decimal point: under a locale with a decimal comma (fr_FR, de_DE, ...)
    # awk would print "9,09", which then breaks every numeric comparison.
    diff_lines "$old" "$new" | LC_ALL=C awk '
        FNR == 1 { file++ }
        file == 1 { old_lines++; next }
        file == 2 { new_lines++; next }
        /^</ { removed++ }
        /^>/ { added++ }
        END {
            changed = (removed > added) ? removed : added
            total = (old_lines > new_lines) ? old_lines : new_lines
            if (total == 0) total = 1
            printf "%.10f", (changed / total) * 100
        }
    ' <(printf '%s\n' "$old") <(printf '%s\n' "$new") -
}

# format_percent <percent> — print it with two decimals, or with as many more
# as it takes to stay above zero and on the right side of the threshold:
# "0.00%" or "5.00% < 5%" would contradict what is being reported.
format_percent() {
    LC_ALL=C awk -v p="$1" -v t="$THRESHOLD" 'BEGIN {
        p += 0; t += 0
        for (d = 2; d < 10; d++) {
            shown = sprintf("%." d "f", p) + 0
            if ((shown > 0) == (p > 0) && (shown >= t) == (p >= t)) break
        }
        printf "%." d "f", p
    }'
}

# 0 (true) if change percentage $1 reaches threshold $2.
# Anything that is not a number is treated as a change: never swallow one.
exceeds_threshold() {
    local pct="$1" threshold="$2"
    if ! [[ "$pct" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        log_warn "Unexpected change percentage '$pct', treating as a change"
        return 0
    fi
    [ "$(LC_ALL=C awk -v p="$pct" -v t="$threshold" 'BEGIN { print (p >= t) ? 1 : 0 }')" = "1" ]
}

show_diff() {
    local old="$1"
    local new="$2"

    if [ "$HAS_DIFF" = true ]; then
        echo -e "${DIM}--- previous${NC}"
        echo -e "${DIM}+++ current${NC}"
        # Only unified diffs have two file headers to replace with our labels.
        # Keep diff_lines in normal format for the change-percentage counters.
        diff -au <(printf '%s\n' "$old") <(printf '%s\n' "$new") 2>/dev/null | tail -n +3 ||
            [ $? -eq 1 ] || log_warn "diff failed, no details to show"
    else
        echo -e "${YELLOW}(diff not available — install diffutils)${NC}"
    fi
}

# create_file <file> — create it empty, failing if it exists (so a planted
# symlink is never followed). Content fetched with credentials is only
# readable by its owner; otherwise the umask decides.
create_file() {
    (
        set -C
        if [ "$PRIVATE" = true ]; then umask 077; fi
        : > "$1"
    ) 2>/dev/null
}

# --- Snapshot ---

save_snapshot() {
    local content="$1"
    local label="$2"

    if [ -z "$SNAPSHOT_DIR" ]; then
        return
    fi

    mkdir -p -- "$SNAPSHOT_DIR"

    local timestamp
    timestamp=$(date '+%Y%m%d_%H%M%S')
    local base="${SNAPSHOT_DIR}/snapshot_${timestamp}_${label}" n=1
    local filename="$base.txt"

    # Two watches can share the directory and the second: never overwrite, take
    # the next free name. create_file fails if another run took it meanwhile.
    until create_file "$filename"; do
        if [ ! -e "$filename" ] && [ ! -L "$filename" ]; then
            log_error "Cannot write snapshot $filename"
            exit 1
        fi
        n=$((n + 1))
        filename="${base}-${n}.txt"
    done
    printf '%s\n' "$content" > "$filename"
    log_verbose "Snapshot saved: $filename"
}

# --- Progress / Status ---

# config_line <label> <value> — the value is user data, printed with %s so
# its backslashes are not interpreted.
config_line() {
    printf '  %b%-12s%b%s\n' "$CYAN" "$1" "$NC" "$2"
}

print_watch_config() {
    [ "$QUIET" = true ] && return 0

    printf '%bConfiguration:%b\n' "$BOLD" "$NC"
    config_line "URL:" "$DISPLAY_URL"
    config_line "Method:" "$METHOD"
    config_line "Mode:" "$MODE"
    if [ "$MODE" = website ] || [ "$MODE" = auto ]; then
        config_line "Stripper:" "$(resolve_html_stripper)"
        if [ "$FULL_PAGE" = true ]; then
            config_line "Page:" "full page"
        else
            config_line "Page:" "main content (use --full-page to keep chrome)"
        fi
    fi
    config_line "Interval:" "${INTERVAL}s"
    if [ "$THRESHOLD" != "0" ]; then
        config_line "Threshold:" "${THRESHOLD}%"
    else
        config_line "Threshold:" "any change"
    fi
    if [ ${#HEADERS[@]} -gt 0 ]; then
        config_line "Headers:" "${#HEADERS[@]} custom header(s)"
    fi
    if [ -n "$JQ_FILTER" ]; then
        config_line "Filter:" "$JQ_FILTER"
    fi
    if [ -n "$SELECTOR" ]; then
        config_line "Selector:" "$SELECTOR"
    fi
    if [ ${#IGNORE_PATTERNS[@]} -gt 0 ]; then
        config_line "Ignore:" "${#IGNORE_PATTERNS[@]} pattern(s)"
    fi
    if [ -n "$BODY" ]; then
        config_line "Body:" "($(byte_length "$BODY") bytes)"
    fi
    if [ -n "$LOG_FILE" ]; then
        config_line "Log:" "$LOG_FILE"
    fi
    if [ -n "$SNAPSHOT_DIR" ]; then
        config_line "Snapshots:" "$SNAPSHOT_DIR"
    fi
    if [ -n "$BASELINE_FILE" ]; then
        config_line "Baseline:" "$BASELINE_FILE"
    fi
    if [ "$MAX_RUNS" -gt 0 ]; then
        config_line "Max runs:" "$MAX_RUNS"
    fi
    # Notification channels
    local channels=()
    [ -n "$SLACK_WEBHOOK" ] && channels+=("Slack")
    [ -n "$DISCORD_WEBHOOK" ] && channels+=("Discord")
    [ -n "$TELEGRAM_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ] && channels+=("Telegram")
    if [ ${#channels[@]} -gt 0 ]; then
        local joined="" c
        for c in "${channels[@]}"; do
            joined="${joined:+$joined, }$c"
        done
        config_line "Notify:" "$joined"
    fi
    echo ""
}

# wait_sleep <secs> — sleep in the background and wait for it: a trapped
# signal interrupts "wait" at once, where a foreground sleep would defer the
# trap until the sleep ends.
wait_sleep() {
    sleep "$1" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" || true
    SLEEP_PID=""
}

print_countdown() {
    local remaining="$1"
    # A countdown redrawn with "\r" only makes sense on a terminal; in a log
    # file, a cron mail or an agent transcript it is noise.
    if [ "$QUIET" = true ] || [ "$IS_TTY" = false ]; then
        wait_sleep "$remaining"
        return
    fi
    while [ "$remaining" -gt 0 ]; do
        printf "\r${DIM}  ⏳ Next check in %ds...  ${NC}" "$remaining"
        wait_sleep 1
        remaining=$((remaining - 1))
    done
    printf "\r                                        \r"
}

# --- Cleanup ---

# ensure_work_dir — create the private scratch directory once, in the main
# shell: an assignment made in a subshell would be lost and the dir leaked.
# A long watch can see it removed by a temp cleaner: make a new one then.
ensure_work_dir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ww.XXXXXX")
    fi
}

remove_work_dir() {
    if [ -n "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
}

# cleanup <exit_code> — signal handler. An interrupted --once check exits 130
# (INT) or 143 (TERM) so a cron job or an agent cannot read it as "no change";
# stopping a continuous watch is the normal way out and exits 0.
# is_unreachable — true when no connection to the server can be made (DNS,
# refused, timeout). The probe is a bare HEAD on the root of the site, without
# the headers, body or credentials of the watch: it repeats no effect. Any
# answer, an error included, means the server is back. It runs in the background
# so that a signal stops the watch at once.
is_unreachable() {
    local authority="${URL#*://}" rc=0
    authority="${authority%%[/?#]*}"
    curl -g -s -I -A "$USER_AGENT" --max-time "$TIMEOUT" \
        -- "${URL%%://*}://${authority##*@}/" >/dev/null 2>&1 &
    SLEEP_PID=$!
    wait "$SLEEP_PID" || rc=$?
    SLEEP_PID=""
    case "$rc" in
        5|6|7|28) return 0 ;;
        *) return 1 ;;
    esac
}

# wait_after_failed_fetch — wait for the interval, but not beyond the end of a
# connection loss: a network cut of a minute must not cost an hour of watch
# with -i 3600. An answer from the server (HTTP 500, say) keeps the interval.
wait_after_failed_fetch() {
    local started=$SECONDS left
    if [ "$INTERVAL" -le "$RECONNECT_INTERVAL" ] || ! is_unreachable; then
        print_countdown "$INTERVAL"
        return
    fi
    log_warn "Connection lost: trying again every ${RECONNECT_INTERVAL}s"
    log_to_file "OFFLINE — server unreachable"
    left=$((INTERVAL - (SECONDS - started)))
    while [ "$left" -gt "$RECONNECT_INTERVAL" ]; do
        print_countdown "$RECONNECT_INTERVAL"
        if ! is_unreachable; then
            log_info "Connection is back: checking now"
            log_to_file "ONLINE — server reachable again"
            return
        fi
        left=$((INTERVAL - (SECONDS - started)))
    done
    if [ "$left" -gt 0 ]; then print_countdown "$left"; fi
}

cleanup() {
    if [ -n "$SLEEP_PID" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
    fi
    echo ""
    log_info "Stopped watching. Goodbye!"
    if [ "$ONCE" = true ]; then
        exit "$1"
    fi
    exit 0
}

# --- Main Watch Loop ---

# persist_baseline <content> — write the current baseline to --baseline-file
# Written to a temporary file in the same directory, then renamed: a crash or
# a full disk mid-write cannot leave a truncated baseline behind. An existing
# baseline is copied first, for its permissions (and owner, when root runs).
persist_baseline() {
    if [ -n "$BASELINE_FILE" ]; then
        local tmp="${BASELINE_FILE}.tmp.$$"
        rm -f -- "$tmp"
        if ! { create_file "$tmp" &&
            { [ ! -e "$BASELINE_FILE" ] || cp -p -- "$BASELINE_FILE" "$tmp"; } &&
            printf '%s\n' "$1" > "$tmp" && mv -f -- "$tmp" "$BASELINE_FILE"; } 2>/dev/null; then
            rm -f -- "$tmp"
            log_error "Cannot write baseline file $BASELINE_FILE"
            exit 1
        fi
        log_verbose "Baseline saved to $BASELINE_FILE"
    fi
}

# check_max_runs <run_count> <change_count> <success_count> — stop at --max-runs;
# exit 1 if every fetch failed, otherwise exit 0
check_max_runs() {
    local run_count="$1" change_count="$2" success_count="$3"
    if [ "$MAX_RUNS" -gt 0 ] && [ "$run_count" -ge "$MAX_RUNS" ]; then
        echo ""
        log_info "Reached max runs ($MAX_RUNS). Stopping."
        log_info "Total changes detected: $change_count"
        log_to_file "STOP — Reached $MAX_RUNS runs, $change_count changes detected"
        if [ "$success_count" -eq 0 ]; then
            log_error "No successful fetch in $run_count runs"
            log_to_file "No successful fetch in $run_count runs"
            exit 1
        fi
        exit 0
    fi
}

# end_failed_check <reason> <run_count> <change_count> <success_count> — a check
# that failed compares nothing, notifies nothing and leaves the baseline alone:
# --once exits 1, a continuous watch waits for the next check.
end_failed_check() {
    if [ -n "$1" ]; then log_to_file "$1"; fi
    if [ "$ONCE" = true ]; then
        exit 1
    fi
    check_max_runs "$2" "$3" "$4"
    # Without a reason of its own, the check failed on the fetch.
    if [ -n "$1" ]; then
        print_countdown "$INTERVAL"
    else
        wait_after_failed_fetch
    fi
}

main() {
    setup_colors
    parse_args "$@"

    # Re-setup colors in case --no-color was set
    setup_colors

    print_banner
    check_dependencies
    validate_jq_filter
    setup_json_normalize
    prepare_output_paths
    print_watch_config

    # Setup cleanup traps
    trap 'cleanup 130' INT
    trap 'cleanup 143' TERM
    trap remove_work_dir EXIT

    local previous_content=""
    local run_count=0
    local change_count=0
    local success_count=0
    local has_baseline=false
    local resolved_mode=""
    local start_time
    start_time=$(date +%s)

    log_info "Starting watch on $DISPLAY_URL"
    log_info "Press Ctrl+C to stop"
    echo ""
    log_to_file "START — Watching $DISPLAY_URL (interval=${INTERVAL}s, threshold=${THRESHOLD}%)"

    # Load a previous baseline from file, in --once and continuous mode
    # alike, so a change made while no watcher ran is still reported.
    # An empty file (pre-created with touch or mktemp) is no baseline.
    if [ -n "$BASELINE_FILE" ] && [ -s "$BASELINE_FILE" ]; then
        previous_content=$(cat -- "$BASELINE_FILE")
        has_baseline=true
        log_verbose "Loaded baseline from $BASELINE_FILE ($(byte_length "$previous_content") bytes)"
        if [ "$ONCE" = false ]; then
            log_info "Resumed baseline from $BASELINE_FILE"
        fi
    fi

    while true; do
        run_count=$((run_count + 1))

        # Fetch
        if ! fetch_url; then
            end_failed_check "" "$run_count" "$change_count" "$success_count"
            continue
        fi

        # 304 answers a conditional request (-H 'If-None-Match: ...'): the
        # content is the one already known, if there is one.
        local not_modified=false problem=""
        if [ "$LAST_HTTP_CODE" = 304 ]; then
            not_modified=true
            if [ "$has_baseline" = false ]; then
                problem="not modified (HTTP 304), but there is no baseline to keep; capture one without the conditional header"
            fi
        else
            problem=$(response_problem "$has_baseline" "$previous_content")
        fi
        if [ -n "$problem" ]; then
            log_error "Check failed: $problem"
            end_failed_check "CHECK_FAILED — $problem" "$run_count" "$change_count" "$success_count"
            continue
        fi

        # Detect mode from the first response that processes successfully, so
        # an error page cannot lock in the wrong mode.
        local mode="$resolved_mode"
        if [ -z "$mode" ]; then
            mode=$(detect_mode "$LAST_CONTENT_TYPE")
        fi

        # webindex extraction needs a scratch file
        if [ "$mode" = website ] || [ "$STRIP_HTML" = true ]; then
            ensure_work_dir
        fi

        # Process content. A failed filter or extraction is a failed check,
        # like a failed fetch: the baseline is kept and nothing is notified.
        local current_content process_rc=0
        if [ "$not_modified" = true ]; then
            current_content="$previous_content"
        else
            current_content=$(process_content "$LAST_RESPONSE" "$mode" "$LAST_CONTENT_TYPE") || process_rc=$?
        fi
        if [ "$process_rc" -eq "$FILTER_FAILED_RC" ]; then
            end_failed_check "FILTER_FAILED — jq filter failed on the response (HTTP $LAST_HTTP_CODE)" \
                "$run_count" "$change_count" "$success_count"
            continue
        elif [ "$process_rc" -ne 0 ]; then
            end_failed_check "CHECK_FAILED — the text to compare could not be extracted (HTTP $LAST_HTTP_CODE)" \
                "$run_count" "$change_count" "$success_count"
            continue
        fi

        # The baseline is not the one this check began with: another run wrote it
        # meanwhile. What it recorded may be newer than this response, so it stays.
        if [ -n "$BASELINE_FILE" ] && [ -s "$BASELINE_FILE" ]; then
            local stored_content
            stored_content=$(cat -- "$BASELINE_FILE")
            if [ "$has_baseline" = false ] || [ "$stored_content" != "$previous_content" ]; then
                previous_content="$stored_content"
                has_baseline=true
                if [ "$not_modified" = true ]; then
                    current_content="$stored_content"
                elif [ "$current_content" != "$stored_content" ]; then
                    log_error "Check failed: another run replaced the baseline meanwhile; its baseline is kept"
                    end_failed_check "CHECK_FAILED — another run replaced the baseline meanwhile" \
                        "$run_count" "$change_count" "$success_count"
                    continue
                fi
            fi
        fi

        # Measure the change. Without a size a threshold cannot be applied: the
        # check fails. When any change counts, it is reported all the same.
        local change_pct="" shown_pct="" change_label="Change of unknown size"
        if [ "$has_baseline" = true ] && [ "$current_content" != "$previous_content" ]; then
            change_pct=$(calculate_change_percent "$previous_content" "$current_content") || change_pct=""
            if [ -n "$change_pct" ]; then
                shown_pct=$(format_percent "$change_pct")
                change_label="Change of ${shown_pct}%"
            elif ! threshold_is_zero; then
                log_error "Check failed: the change could not be measured (diff failed); baseline kept"
                end_failed_check "CHECK_FAILED — diff failed, change not measured" \
                    "$run_count" "$change_count" "$success_count"
                continue
            fi
        fi

        success_count=$((success_count + 1))
        # An empty response without a type (a 204) says nothing of the page to come.
        if [ -z "$resolved_mode" ] && [ "$not_modified" = false ] &&
            { [ -n "$LAST_CONTENT_TYPE" ] || ! is_blank "$LAST_RESPONSE"; }; then
            resolved_mode="$mode"
            log_verbose "Resolved mode: $resolved_mode"
        fi

        if [ "$has_baseline" = false ]; then
            has_baseline=true
            previous_content="$current_content"
            save_snapshot "$current_content" "initial"
            local size
            size=$(byte_length "$current_content")
            if is_blank "$LAST_RESPONSE"; then
                log_warn "The response is empty: any content will be reported as a change"
            fi
            log_success "Baseline captured (HTTP $LAST_HTTP_CODE, $size bytes, mode: $mode)"
            log_to_file "BASELINE — HTTP $LAST_HTTP_CODE, $size bytes"
            persist_baseline "$current_content"
            end_conditional_headers

            if [ "$ONCE" = true ]; then
                if [ -n "$BASELINE_FILE" ]; then
                    log_info "Baseline saved. Next --once run will compare against it."
                else
                    log_info "Baseline not saved: add --baseline-file <file> for the next --once run to compare against it."
                fi
                exit 0
            fi

            check_max_runs "$run_count" "$change_count" "$success_count"
            print_countdown "$INTERVAL"
            continue
        fi

        # Compare
        if [ "$current_content" = "$previous_content" ]; then
            local ts
            ts=$(date '+%H:%M:%S')
            local elapsed=$(( $(date +%s) - start_time ))
            local elapsed_fmt
            elapsed_fmt=$(printf '%02d:%02d:%02d' $((elapsed/3600)) $((elapsed%3600/60)) $((elapsed%60)))
            # "\r" overwrites the countdown, which is only drawn on a terminal.
            local cr=""
            [ "$IS_TTY" = true ] && cr=$'\r'
            [ "$QUIET" = false ] && printf "%s  ${DIM}[%s] Check #%d — No change (uptime: %s)${NC}\n" "$cr" "$ts" "$run_count" "$elapsed_fmt"
            if [ "$VERBOSE" = true ]; then
                log_verbose "No change ($(byte_length "$current_content") bytes)"
            fi
        else
            log_verbose "$change_label (threshold: ${THRESHOLD}%)"

            # Check threshold
            if threshold_is_zero || exceeds_threshold "$change_pct" "$THRESHOLD"; then
                change_count=$((change_count + 1))

                send_notification "Web Watcher — Change Detected" \
                    "${change_label} detected on ${DISPLAY_URL}"

                log_to_file "CHANGE #${change_count} — ${shown_pct:-?}% change (HTTP $LAST_HTTP_CODE)"

                # Show diff
                if [ "$SHOW_DIFF" = true ]; then
                    show_diff "$previous_content" "$current_content"
                fi

                # Save snapshot
                save_snapshot "$current_content" "change_${change_count}"

                # Update baseline to current
                previous_content="$current_content"
                persist_baseline "$current_content"
                end_conditional_headers
            else
                local ts
                ts=$(date '+%H:%M:%S')
                [ "$QUIET" = false ] && printf "  ${DIM}[%s] Check #%d — Minor change (%s%% < %s%% threshold)${NC}\n" \
                    "$ts" "$run_count" "$shown_pct" "$THRESHOLD"
            fi
        fi

        # Single run mode
        if [ "$ONCE" = true ]; then
            # Keep the baseline on minor changes so drift accumulates across runs.
            if [ "$change_count" -gt 0 ]; then
                exit 2  # Exit code 2 = change detected
            fi
            exit 0
        fi

        check_max_runs "$run_count" "$change_count" "$success_count"

        # Countdown
        print_countdown "$INTERVAL"
    done
}

# --- Entry Point ---
main "$@"
