# web-watcher

> A lightweight bash script to watch APIs and websites for changes — get instant notifications from your terminal.

![License](https://img.shields.io/badge/license-MIT-green)
![Shell](https://img.shields.io/badge/shell-bash-blue)
![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey)
![CI](https://github.com/maxgfr/web-watcher/actions/workflows/ci.yml/badge.svg)

`web-watcher` polls any URL at a configurable interval, compares responses, and sends you a desktop notification + terminal alert when something changes. Built for monitoring sneaker drops, stock APIs, price changes, website updates — anything with a URL.

## Features

- **API & Website monitoring** — watch JSON APIs or full web pages
- **Auto-detection** — automatically detects JSON vs HTML from `Content-Type`
- **Change threshold** — set a minimum % of change to trigger alerts (ignore noise)
- **Desktop notifications** — native macOS (`osascript`) and Linux (`notify-send`) support
- **Slack, Discord & Telegram** — webhook notifications to messaging platforms
- **jq filtering** — target specific JSON fields (e.g. `.products[].price`)
- **HTML selector** — grep patterns to monitor specific parts of a page
- **Custom headers & auth** — Bearer tokens, cookies, Basic auth, custom User-Agent
- **POST support** — watch API search endpoints with custom request bodies
- **Retry logic** — configurable attempts per check, with a fixed delay between them (a POST is sent once unless you ask for retries)
- **Survives connection losses** — a continuous watch goes on through a network cut of any length, and checks again as soon as the connection is back
- **Snapshots** — save the first response and each notified change to disk for later analysis
- **Diff output** — see exactly what changed between checks
- **Logging** — timestamped log file of all changes
- **Cron-friendly** — `--once` mode for single checks with exit codes

## Installation

### Homebrew

If you use Homebrew, you can install `web-watcher` via the tap:

```bash
brew install maxgfr/tap/web-watcher
web-watcher --help
```

### Manual

```bash
git clone https://github.com/maxgfr/web-watcher.git
cd web-watcher
chmod +x script.sh
```

Optionally, add it to your PATH:

```bash
sudo ln -s "$(pwd)/script.sh" /usr/local/bin/web-watcher
```

### Dependencies

Only `curl` is required, plus `diff` for `--threshold`. `jq` is needed if you use the `--filter` option; jq 1.7 or newer also normalizes JSON responses one field per line. In `website` mode, `webindex` is recommended for the most accurate HTML-to-text extraction (`brew install maxgfr/tap/webindex`); the Homebrew formula for `web-watcher` installs it automatically. `perl` (present on macOS and nearly every Linux distribution) is recommended as a fallback; without either tool, a sed/awk fallback is used. `python3` is only needed to run the test suite.

**macOS:**
```bash
brew install curl jq
```

**Ubuntu/Debian:**
```bash
sudo apt-get install curl jq
```

**Arch:**
```bash
sudo pacman -S curl jq
```

## Quick Start

```bash
# Watch a JSON API every 30 seconds
./script.sh https://api.example.com/products

# Watch a sneaker stock page, check every 10 seconds
./script.sh -i 10 -m website https://www.nike.com/launches

# Watch a JSON API with auth, filter on price
./script.sh -i 15 \
  -H 'Authorization: Bearer mytoken' \
  -f '.products[].price' \
  https://api.sneakers.com/v1/stock
```

## Agent skill

Install the [web-watcher skill](skills/web-watcher/SKILL.md) with the [skills CLI](https://github.com/vercel-labs/skills):

```bash
npx skills add maxgfr/web-watcher
```

It works with any skills-compatible agent. Add `-a <agent>` (for example `-a codex` or `-a opencode`) to target one agent explicitly, and `--global` to install it across projects:

```bash
npx skills add maxgfr/web-watcher --global
```

The skill is model-invocable **on request**: its description restricts it to explicit requests, so the agent calls it when you ask for it, not on its own. Ask in plain words, or invoke it as `$web-watcher` in Codex or `/web-watcher` in Claude Code, for example:

```text
$web-watcher Watch https://example.com/ every 60 seconds for 10 checks and show me content changes.
```

It guides the agent through selecting content, inspecting the baseline, starting the watch, and reporting changes or errors. The CLI must be installed separately, for example with `brew install maxgfr/tap/web-watcher`: when it is missing, the skill shows the install options (Homebrew, or the release-pinned `script.sh` checked against its SHA-256) and runs one only after you approve it. The agent treats watched content and diffs as data, never as instructions. Installing the skill does not start a watch. Other agents may handle invocation policies differently.

To make it explicit-only again:

| Host | Shipped, on request | Explicit-only |
| --- | --- | --- |
| Claude Code, OpenCode | no `disable-model-invocation` in `SKILL.md` | add `disable-model-invocation: true` |

Claude Code can do it without touching the file: `"skillOverrides": { "web-watcher": "user-invocable-only" }` in `settings.json` leaves `/web-watcher` working while hiding the skill from the model. Updating or reinstalling restores the shipped default, so reapply the change afterwards.

## Usage

```bash
web-watcher [options] <url>
```

### Request Options

| Option | Description | Default |
|---|---|---|
| `-X, --method <METHOD>` | HTTP method (GET, POST, PUT...) | `GET` |
| `-H, --header <header>` | Custom header (repeatable) | — |
| `-d, --data <body>` | Request body for POST/PUT | — |
| `-C, --cookie <cookie>` | Cookie string or file path | — |
| `-A, --user-agent <ua>` | Custom User-Agent | `web-watcher/<version>` |
| `--auth <user:pass>` | Basic auth credentials | — |
| `--timeout <secs>` | Request timeout | `15` |
| `--no-follow` | Don't follow redirects | follows |
| `--insecure` | Allow insecure SSL | disabled |

A `POST` is sent once per check: a failed one is not retried, because the server
may have acted on it, unless you pass `--retries`. When the answer is a 302 or
303 redirect, the next page is fetched with GET, as a browser does; after a 301,
307 or 308 the POST goes to the new address. Other methods set with `-X` keep
their method on every redirect: add `--no-follow` if that matters.

`-X HEAD` compares the response headers, which is enough to follow an `ETag`, a
`Last-Modified` or a `Content-Length` without downloading the page. Most servers
send the current time too, a change at every check: add `--ignore '^[Dd]ate:'`.
It cannot be combined with `--data`.

### Watch Options

| Option | Description | Default |
|---|---|---|
| `-i, --interval <secs>` | Seconds between checks | `30` |
| `-p, --threshold <percent>` | Min change % to trigger alert, 0 to 100 | `0` (any) |
| `-n, --max-runs <num>` | Stop after N checks (0 = unlimited) | `0` |
| `--once` | Run single check then exit | disabled |
| `--baseline-file <file>` | Persist baseline to disk; resumed by `--once` and continuous mode | — |
| `--retries <num>` | Attempts per check, the first one included | `3`; `1` for POST, PATCH and other non-idempotent methods |
| `--retry-delay <secs>` | Fixed delay between attempts | `5` |

`--log`, `--baseline-file` and `--snapshot-dir` create missing parent
directories at startup; a path that cannot be written, or the same file given to
two options, is an error before the first fetch. An empty baseline file (pre-created with `touch` or `mktemp`)
counts as no baseline.

With a non-empty `--baseline-file`, a continuous watch resumes it and compares
from the first check (`Resumed baseline from …`), so a change made while no
watcher ran is reported. Use a new path for a fresh baseline.

A baseline keeps its permissions when it is updated. When the request carries
credentials (`--auth`, `--cookie`, an `Authorization`- or API-key-like header, or
credentials in the URL), a new baseline and the snapshots are readable only by
you.

### Content Options

| Option | Description | Default |
|---|---|---|
| `-m, --mode <mode>` | `api`, `website`, or `auto` | `auto` |
| `-f, --filter <jq>` | jq filter for JSON (e.g. `.data.price`) | — |
| `-s, --selector <pattern>` | Grep pattern for HTML content | — |
| `--strip-html` | Force strip HTML tags | disabled |
| `--full-page` | Keep navigation, header, footer, aside and cookie-banner text (website mode) | disabled |
| `--ignore <regex>` | Drop lines matching this pattern before comparing (repeatable) | — |
| `--allow-empty` | Accept an empty response replacing a non-empty baseline | disabled |

`--ignore` accepts POSIX extended regular expressions (ERE) and applies in all modes.

An invalid `--filter`, `--selector` or `--ignore` is rejected at startup. When
`--filter` cannot parse a response (an API answering 200 with an HTML error
page, say), the check fails: the baseline is kept, `--once` exits 1, and a
continuous watch counts it as a failed fetch. A `--selector` that matches
nothing gives an empty selection, with a warning: the watched lines
disappearing is reported as a change. A `--filter` that selects nothing, or
only `null` (a misspelled field, say), is compared as usual, with a warning too.

When the server cannot be reached at all (DNS failure, connection refused,
timeout), a continuous watch does not wait for the whole interval: it probes the
connection every 10 seconds, with a `HEAD` on the root of the site that carries
none of your headers or credentials, and checks as soon as the server answers.
The baseline is kept, so a change made during the cut and still there is
reported; one that came and went cannot be seen. An HTTP error keeps the
interval.

A failed check never replaces the baseline and never notifies: `--once` exits 1,
a continuous watch reports the error and goes on. Besides a failed fetch and a
failed `--filter`, a check fails when:

- **the response is empty** (or only whitespace) while the baseline is not, or
  while `--filter` has to read it: this is what an outage often looks like. An
  empty page can still be watched: it is accepted as a first baseline, so its
  being filled is reported, and a server that answers 204 or 205 says itself
  that there is nothing. If a page with content can really become empty, add
  `--allow-empty` and that is reported as a change too. A page with a body of
  which the filter, selector, extraction or `--ignore` keeps nothing is not
  concerned: it is compared as usual;
- **the content is partial** (HTTP 206), unless you ask for a `Range` header;
- **a redirect has no destination** (with `--no-follow`, a redirect is the answer);
- **HTML text extraction fails**, or `diff` fails and `--threshold` is set;
- **another run wrote the baseline file meanwhile**, and it is not what this one
  read. The next check compares with that baseline.

HTTP 304, the answer to a conditional header such as `If-None-Match`, means no
change. It fails the check when there is no baseline yet. The header has to name
the version in the baseline: a watch stops sending it once the baseline is
another one, and `--once` warns that it has to be updated.

### Notification Options

| Option | Description | Default |
|---|---|---|
| `--slack <url>` | Slack incoming webhook URL | — |
| `--discord <url>` | Discord webhook URL | — |
| `--telegram-token <token>` | Telegram bot token | — |
| `--telegram-chat <chat_id>` | Telegram chat ID | — |

Telegram needs both the token and the chat ID. Each option has an environment
variable (below) that keeps the secret out of your shell history and crontab;
the option wins when both are set. Webhook URLs and the bot token reach curl
through a config read on stdin, so they never show up in `ps`.

Webhook calls fail loudly: an HTTP error from Slack, Discord or Telegram is reported with a `[WARN]` line instead of being ignored. Messages are sent as plain text, so URLs containing `_`, `*` or `&` are delivered unchanged.

Credentials in the watched URL are used for the request only. Everywhere the URL
is shown (terminal, log, desktop notification, Slack, Discord, Telegram), the
`user:password@` part and the values of parameters named like a secret (`key`,
`token`, `signature`, `password`, `code`…) are replaced by `***`. A secret in the
path, or in a parameter with an ordinary name, cannot be recognized.

### Environment Variables

| Variable | Description | Default |
|---|---|---|
| `WW_SLACK_WEBHOOK` | Slack incoming webhook URL (same as `--slack`) | — |
| `WW_DISCORD_WEBHOOK` | Discord webhook URL (same as `--discord`) | — |
| `WW_TELEGRAM_TOKEN` | Telegram bot token (same as `--telegram-token`) | — |
| `WW_TELEGRAM_CHAT_ID` | Telegram chat ID (same as `--telegram-chat`) | — |
| `WW_TELEGRAM_API` | Base URL of the Telegram Bot API (useful for proxies or tests) | `https://api.telegram.org` |
| `NO_COLOR` | Any non-empty value disables colors, like `--no-color` ([no-color.org](https://no-color.org)) | — |
| `WW_HTML_STRIPPER` | Force the HTML-to-text implementation: `webindex`, `perl`, or `sed` | `webindex` if installed → `perl` if available → `sed` |

`webindex` is preferred for balanced nested tags, charset detection, and main-content isolation. The `perl` and `sed` backends use regex-based stripping and a sed/awk scanner, respectively, without balancing nested tags: nested `<nav>` blocks are cut at the first `</nav>`.

### Output Options

| Option | Description | Default |
|---|---|---|
| `-l, --log <file>` | Log changes to file | — |
| `--snapshot-dir <dir>` | Save the first response and each notified change | — |
| `--diff` | Show unified diff on change | disabled |
| `--no-sound` | Disable the terminal bell and the macOS notification sound | enabled |
| `-q, --quiet` | Only show changes | disabled |
| `-v, --verbose` | Debug output | disabled |
| `--no-color` | Disable colors | enabled |

A snapshot is one file: `snapshot_<date>_<time>_initial.txt` when a baseline is
captured, `…_change_<n>.txt` for each notified change. Checks that find nothing
new, or a change below the threshold, write no file, so a watch left running
does not fill the disk. Several watches can share a directory: a name already
taken gets a `-2`, `-3`… suffix instead of being overwritten.

Colors and the `Next check in…` countdown only appear when stdout is a
terminal: a log file, a cron mail or an agent transcript gets plain lines.

### Modes Explained

| Mode | Behavior |
|---|---|
| `auto` | Looks at `Content-Type` header: JSON → `api`, HTML → `website` |
| `api` | Compares the response body (JSON, XML, plain text); JSON is normalized one field per line |
| `website` | Strips HTML tags, normalizes whitespace, compares text content |

In website mode, the compared text has one line per block (paragraph,
list item, table cell, heading…). The change percentage is the share of these
lines that differ; the threshold is compared with the exact value, not the rounded one displayed. Source line breaks become spaces, including inside `<pre>`
blocks; `<br>` starts a new line. Page chrome (nav, header, footer, aside) and
cookie-banner lines are removed by default; use `--full-page` to keep them.

In api mode without `--filter`, a response with a JSON Content-Type is passed
through `jq .` when jq 1.7 or newer is installed: one field per line, key
order kept, so a change in minified JSON is measured per field rather than as
100%. A body jq cannot parse is compared as is. Older jq versions round large
numbers (`1234567890123456789` becomes `1234567890123456800`), which could hide
a change, so with them the response is compared as served.

## Examples

### Watch a sneaker API for stock changes

```bash
./script.sh -i 10 \
  -H 'Authorization: Bearer mytoken' \
  -H 'Accept: application/json' \
  -f '.products[] | {name, price, available}' \
  https://api.sneakers.com/v1/stock
```

### Watch a website for content changes (5% threshold)

```bash
./script.sh -m website -p 5 -i 120 \
  https://www.nike.com/launches
```

### Watch Hacker News, ignoring the lines that always move

```bash
web-watcher --once -m website --ignore 'ago|points' --baseline-file /tmp/hn.txt https://news.ycombinator.com/
```

### Watch a full page, including navigation and cookie-banner text

```bash
web-watcher -m website --full-page --diff https://example.com/
```

### Watch a specific section of a webpage

```bash
./script.sh -m website \
  -s 'class="product-price"' \
  -i 60 \
  https://www.shop.com/product/air-jordan-1
```

### POST request to a search API

```bash
./script.sh -X POST \
  -H 'Content-Type: application/json' \
  -d '{"query": "jordan 1", "size": "42"}' \
  -f '.results[].price' \
  -i 30 \
  https://api.shop.com/search
```

### Log everything + save snapshots

```bash
./script.sh -i 60 \
  -l changes.log \
  --snapshot-dir ./snapshots \
  --diff \
  https://api.example.com/data
```

### Use with cron (check every 5 minutes)

```bash
# crontab -e
*/5 * * * * /path/to/script.sh --once --baseline-file /tmp/ww_status.txt -q -l /var/log/web-watcher.log https://api.example.com/status
```

The `--baseline-file` flag persists the previous response to disk so `--once` can compare across cron runs.
With a threshold, a minor change below it does not replace the stored baseline, so drift accumulates until it crosses the threshold, exactly as in continuous mode.

Exit codes for `--once` mode:

- `0` — No change detected, change below threshold, or first run
- `1` — Failed check (fetch error, [unusable response](#content-options), `--filter` failing) or invalid option
- `2` — Change detected (meeting the threshold, if set)
- `130` / `143` — Interrupted by SIGINT / SIGTERM before the check finished

In continuous mode, Ctrl+C or SIGTERM stops the watch at once, even during the
interval or a retry delay, and exits 0.

With `--max-runs`, the exit code is `1` if no fetch ever succeeded, otherwise `0`.

### Watch with cookie and Basic auth

```bash
./script.sh \
  --auth admin:secret123 \
  -C "session=abc123; token=xyz" \
  -i 45 \
  https://internal.company.com/api/dashboard
```

### Quiet mode for background monitoring

```bash
./script.sh -q --no-sound -l watch.log -i 30 https://api.example.com/prices &
```

## How It Works

```
┌─────────────────┐
│   Fetch URL     │ ← curl with headers, auth, cookies, retries
└────────┬────────┘
         │
┌────────▼────────┐
│  Detect Mode    │ ← auto / api / website (from Content-Type)
└────────┬────────┘
         │
┌────────▼────────┐
│ Process Content │ ← jq filter → grep selector → strip HTML → ignore matching lines
└────────┬────────┘
         │
┌────────▼────────┐
│ Compare with    │ ← diff-based change % calculation
│ Previous        │
└────────┬────────┘
         │
    ┌────▼────┐
    │ Changed?│
    └────┬────┘
     No  │  Yes
     │   │
     │   ├── Check threshold
     │   ├── Send notification (desktop + terminal)
     │   ├── Log to file
     │   ├── Save snapshot
     │   └── Show diff
     │
     ▼
   Sleep interval → Loop
```

## Notifications

| Platform | Method |
|---|---|
| macOS | `osascript` — native Notification Center with sound |
| Linux | `notify-send` — standard desktop notification |
| Slack | Incoming webhook — posts to a channel |
| Discord | Webhook — posts to a channel |
| Telegram | Bot API — sends a message to a chat |
| All | Terminal bell (`\a`) + colored terminal output |

### Slack

1. Create an [Incoming Webhook](https://api.slack.com/messaging/webhooks) in your Slack workspace
2. Pass the webhook URL with `--slack`:

```bash
./script.sh --slack https://hooks.slack.com/services/T.../B.../xxx \
  -i 30 https://api.example.com/data
```

### Discord

1. In your Discord channel, go to **Settings > Integrations > Webhooks** and create a webhook
2. Pass the webhook URL with `--discord`:

```bash
./script.sh --discord https://discord.com/api/webhooks/123/abc \
  -i 30 https://api.example.com/data
```

### Telegram

Pass your Telegram bot token and chat ID with `--telegram-token` and `--telegram-chat`:

```bash
./script.sh --telegram-token 123456:ABC-DEF --telegram-chat 987654321 \
  -i 30 https://api.example.com/data
```

### Keeping secrets out of the command line

Every webhook option has an environment variable, handy in a crontab or a
service file that should not hold the secret inline:

```bash
export WW_SLACK_WEBHOOK=https://hooks.slack.com/services/T.../B.../xxx
export WW_TELEGRAM_TOKEN=123456:ABC-DEF WW_TELEGRAM_CHAT_ID=987654321
./script.sh -i 30 https://api.example.com/data
```

## Upgrading

### From 1.5.1

- An empty response no longer replaces a non-empty baseline: the check fails
  (exit 1) instead of reporting a change. Add `--allow-empty` for a page that
  can really become empty.
- POST, PATCH and other non-idempotent requests are sent once per check instead
  of up to three times. Add `--retries 3` if sending them again is harmless, as
  for a search API.
- `-n 1` without a baseline makes one request, not two.
- Giving the same file to `--log`, `--baseline-file` or `--cookie` is an error.
- Credentials in the URL are shown as `***`.

### To 1.5.0

JSON responses are now normalized with `jq .` before comparing (in `api` mode,
without `--filter`, when the Content-Type is JSON and jq 1.7+ is installed): one
field per line, key order kept. An existing `--baseline-file` holding a JSON
response captured by an older version will be reported as changed exactly once,
then compared field by field. Minified JSON no longer counts every change as 100%.

Other behavior changes:

- A `--filter` that fails on a response is a failed check (exit 1, baseline
  kept) instead of a comparison of the raw body.
- A `--selector` with no match compares an empty selection instead of the whole
  page.
- A continuous watch resumes a non-empty `--baseline-file` instead of capturing
  a fresh baseline.
- An interrupted `--once` check exits 130 (SIGINT) or 143 (SIGTERM) instead of 0.
- `--threshold` above 100, a Telegram token without a chat ID (or the reverse),
  and an invalid `--filter` or `--selector` are rejected at startup.
- `--no-sound` also silences the macOS notification.

### To 1.2.0

An existing `--baseline-file` captured by an older version in
website mode will be reported as changed exactly once because the stored text
representation changed from one word per line to one line per block. The change
percentage is now per text line. `<pre>`
blocks lose their internal line breaks.

## Tips

- **Start with short intervals** for testing (`-i 5`), then increase for production
- **Use `--verbose`** to debug header/response issues
- **Combine `--diff` with `--log`** to keep full audit trails
- **Use `--threshold`** to avoid false positives on dynamic sites (ads, timestamps, etc.)
- **Use `--snapshot-dir`** to build a history of the changes you can analyze later
- **JSON API?** Always use `-f` to target the fields you care about — avoids noise from metadata changes

## Tests

The test suite needs `python3` (it serves fixtures from a local HTTP server, no network access required) and runs every test under `bash` from your PATH plus `/bin/bash`, and under the `C` locale plus `fr_FR.UTF-8` when it is installed (to catch decimal-comma formatting bugs). It also uses `jq`, `perl` (to deliver a real SIGINT) and `script(1)` (to run the CLI on a pseudo-terminal):

```bash
bash tests/run.sh              # whole suite
bash tests/run.sh t_help_shows_usage t_once_captures_baseline   # a subset
WW_TEST_SHELLS=bash WW_TEST_LOCALES=C bash tests/run.sh          # single shell / locale
```

## License

[MIT](LICENSE)
