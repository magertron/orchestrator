#!/bin/bash
# Magertron MCP Orchestrator — install / upgrade helper.
#
# Replaces the dev-era install.sh and reinstall.sh. Same script handles both
# fresh install and upgrade-in-place; the data-preservation behavior is
# controlled by --mode.
#
# Usage:
#   ./install.sh [--license <path>] [options]
#
# Quick examples:
#   # Free tier evaluation (no license required):
#   ./install.sh
#
#   # First-time install with license, NodePort, interactive node prompt:
#   ./install.sh --license ~/Downloads/license.json
#
#   # Upgrade in place, preserve data, pin chart:
#   ./install.sh --license ./license.json --mode upgrade --chart-version 2.5.3
#
#   # Fresh slate (destroys data!), LoadBalancer service:
#   ./install.sh --license ./license.json --mode reinstall --service-type loadbalancer
#
#   # CI / automation (no prompts):
#   ./install.sh --non-interactive
#
#   # Multi-node production with postgres pinning (opt-in):
#   ./install.sh --label-nodes --node-name worker-stateful-1 --non-interactive
#
# Two modes:
#
#   --mode upgrade   (default) — preserves data
#     - helm uninstall + orchestrator-resource cleanup is still done (required
#       for the orchestrator's NetworkPolicies, which live outside helm's
#       ownership; the chart's resource-policy: keep annotation on the
#       inventory PVC keeps the data through this dance)
#     - Keeps the mcp-system namespace (so PVCs stay bound)
#     - Keeps customer namespaces (so deployed MCP servers continue running)
#     - Keeps the license secret
#
#   --mode reinstall — destroys data, fresh slate
#     - Full teardown including mcp-system + customer namespaces
#     - Explicitly deletes the inventory PVC (resource-policy: keep means
#       we have to remove it manually if a clean start is wanted)
#     - Recreates the license secret from --license
#
# Both modes run helm uninstall, then `helm upgrade --install` (2026-12-19; it
# was `helm install`). Re-running the same command is safe: if the uninstall
# left the release behind, the install step upgrades it instead of failing.
# The data-preservation delta is purely about what we leave alone during teardown.
#
# NetworkPolicy mcp-server-isolation: one owner per policy. The orchestrator
# makes it in the namespaces it creates (labelled managed-by=mcp-orchestrator);
# the chart renders it only where it is absent or already the release's, so
# Helm never tries to adopt one of the orchestrator's (templates/networkpolicy.yaml).
# Before that, a re-run failed at "Helm install" with "invalid ownership metadata".

set -euo pipefail

# ─── Polish: colors, glyphs, box drawing, spinners ──────────────────────────
# Pure-bash terminal polish with graceful degradation. Honors NO_COLOR env
# var (standard convention). Falls back to ASCII glyphs if the locale isn't
# UTF-8. Spinners and in-place updates disabled when stdout isn't a TTY
# (CI logs, piped output) or when --non-interactive is set.

# Detect TTY (stdout connected to terminal)
if [ -t 1 ]; then
    IS_TTY=1
else
    IS_TTY=0
fi

# Detect color support. NO_COLOR=anything disables. Otherwise enable if TTY.
if [ -n "${NO_COLOR:-}" ] || [ "$IS_TTY" = "0" ]; then
    C_RESET="" C_BOLD="" C_DIM=""
    C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN="" C_MAGENTA=""
else
    C_RESET=$'\033[0m'      C_BOLD=$'\033[1m'      C_DIM=$'\033[2m'
    C_RED=$'\033[31m'       C_GREEN=$'\033[32m'    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'      C_CYAN=$'\033[36m'     C_MAGENTA=$'\033[35m'
fi

# Detect Unicode support — if the locale claims UTF-8, use fancy glyphs;
# else fall back to ASCII so old terminals don't render boxes as `?` chars.
case "${LANG:-}${LC_ALL:-}" in
    *UTF-8*|*utf8*|*UTF8*)
        G_CHECK="✓" G_CROSS="✗" G_WARN="⚠" G_ARROW="→" G_BULLET="•"
        BX_TL="┌" BX_TR="┐" BX_BL="└" BX_BR="┘" BX_H="─" BX_V="│" BX_X="├" BX_Y="┤"
        ;;
    *)
        G_CHECK="OK" G_CROSS="X" G_WARN="!" G_ARROW=">" G_BULLET="*"
        BX_TL="+" BX_TR="+" BX_BL="+" BX_BR="+" BX_H="-" BX_V="|" BX_X="+" BX_Y="+"
        ;;
esac

# Progress step tracking — we update STEP_CURRENT as we go through the
# major install phases. STEP_TOTAL is the count of phases the user sees.
STEP_CURRENT=0
STEP_TOTAL=14   # default; recomputed after arg parsing based on flags

# ─── Output helpers ──────────────────────────────────────────────────────────

# Print a styled section header. Numbered if step tracking is on.
section() {
    STEP_CURRENT=$((STEP_CURRENT + 1))
    local label="$1"
    echo ""
    printf "${C_CYAN}${C_BOLD}[%d/%d] %s${C_RESET}\n" "$STEP_CURRENT" "$STEP_TOTAL" "$label"
    printf "${C_DIM}%s${C_RESET}\n" "$(printf '%.0s─' $(seq 1 60))"
}

# Status indicators — used inside a section for individual line items.
ok()   { printf "  ${C_GREEN}${G_CHECK}${C_RESET} %s\n" "$*"; }
warn() { printf "  ${C_YELLOW}${G_WARN}${C_RESET} %s\n" "$*"; }
err()  { printf "  ${C_RED}${G_CROSS}${C_RESET} %s\n" "$*" >&2; }
info() { printf "  ${C_DIM}%s${C_RESET}\n" "$*"; }
note() { printf "  ${C_DIM}%s${C_RESET} %s\n" "$G_ARROW" "$*"; }

# ─── Spinner helper ─────────────────────────────────────────────────────────
# Runs a background spinner with a label until killed. Used to indicate
# progress during slow operations whose own output may scroll past or
# arrive in bursts (e.g., helm uninstall).
#
# Usage:
#   spinner_start "Doing slow thing"
#   ... your slow commands ...
#   spinner_stop
#
# The spinner runs in a child shell, redrawing the same line via \r.
# Output from concurrent commands MAY interleave with the spinner — we
# don't try to capture it. Worst case the spinner's frame gets bumped to
# a new line, which still reads cleanly because the spinner is just a
# visual hint, not authoritative state.
SPINNER_PID=""
spinner_start() {
    local label="$1"
    # Skip if not a TTY (CI/non-interactive) — printing \r to a file is noise.
    if ! [ -t 1 ]; then
        info "$label"
        return
    fi
    local frames=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    (
        local i=0
        while :; do
            printf "\r  ${C_CYAN}%s${C_RESET} %s" "${frames[$((i % 10))]}" "$label"
            i=$((i + 1))
            sleep 0.1
        done
    ) &
    SPINNER_PID=$!
    # Disown so the kill doesn't print "[1] Terminated" noise later.
    disown "$SPINNER_PID" 2>/dev/null || true
}

spinner_stop() {
    if [ -n "$SPINNER_PID" ]; then
        kill "$SPINNER_PID" 2>/dev/null || true
        wait "$SPINNER_PID" 2>/dev/null || true
        SPINNER_PID=""
        # Clear the spinner line so trailing output renders cleanly.
        printf "\r%*s\r" "$(tput cols 2>/dev/null || echo 80)" ""
    fi
}

# A simple spinner that runs while a command executes. Disabled when not
# on a TTY (so CI logs aren't filled with \r noise) or in --non-interactive.
# Usage:  spinner "Waiting for rollout..." kubectl rollout status ...
spinner() {
    local msg="$1"; shift
    if [ "$IS_TTY" = "0" ] || [ "${NON_INTERACTIVE:-0}" = "1" ]; then
        printf "  %s\n" "$msg"
        "$@"
        return $?
    fi
    local frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    case "${LANG:-}${LC_ALL:-}" in
        *UTF-8*|*utf8*|*UTF8*) ;;
        *) frames='|/-\\' ;;
    esac
    "$@" &
    local pid=$!
    local i=0
    while kill -0 "$pid" 2>/dev/null; do
        local frame="${frames:$((i % ${#frames})):1}"
        printf "\r  ${C_CYAN}%s${C_RESET} %s" "$frame" "$msg"
        i=$((i + 1))
        sleep 0.1
    done
    wait "$pid"
    local rc=$?
    # Clear the spinner line. Then print outcome.
    printf "\r%-$(($(tput cols 2>/dev/null || echo 80)))s\r" ""
    if [ "$rc" = "0" ]; then
        ok "$msg"
    else
        err "$msg (exit $rc)"
    fi
    return $rc
}

# Live rollout progress bar — polls all pods in the namespace whose name
# starts with the given prefix and counts how many are Ready. Truthful
# (not decorative) — reflects platform-wide readiness, not just one
# deployment.
#
# Usage:  rollout_progress <namespace> <pod-name-prefix> <timeout-seconds>
# Returns 0 if all pods become Ready, 1 on timeout.
#
# Falls back to a plain wait when stdout isn't a TTY (CI logs).
# ─── Controller kind (3.9.35) ────────────────────────────────────────────
# The orchestrator installs as a Deployment normally and as a StatefulSet when
# the journal is enabled (each replica needs its own volume, and a Deployment
# cannot give it one). Anything that addresses the controller by kind has to
# ask rather than assume: `kubectl rollout status deploy/mcp-orchestrator`
# against a StatefulSet returns NotFound, which read as a failed install even
# though helm had just succeeded.
orchestrator_kind() {
    local ns="$1" name="$2"
    if kubectl get statefulset "$name" -n "$ns" >/dev/null 2>&1; then
        echo "statefulset"
    else
        echo "deploy"
    fi
}
rollout_progress() {
    local ns="$1" prefix="$2" timeout="$3"
    local bar_width=24
    # 3.9.35: desired replica count, resolved once and cached.
    local want=""

    if [ "$IS_TTY" = "0" ] || [ "${NON_INTERACTIVE:-0}" = "1" ]; then
        # No fancy rendering in CI — wait for the main orchestrator
        # deployment via the canonical kubectl rollout status call.
        kubectl rollout status -n "$ns" \
            "$(orchestrator_kind "$ns" "$prefix")/${prefix}" \
            --timeout="${timeout}s"   # 3.9.35: was hardcoded deploy/
        return $?
    fi

    # Pick bar glyphs based on Unicode support.
    local g_full g_empty
    case "${LANG:-}${LC_ALL:-}" in
        *UTF-8*|*utf8*|*UTF8*) g_full="█" g_empty="░" ;;
        *)                     g_full="#" g_empty="-" ;;
    esac

    local start_ts=$(date +%s)
    while :; do
        local now=$(date +%s)
        local elapsed=$((now - start_ts))

        # Timeout?
        if [ "$elapsed" -ge "$timeout" ]; then
            printf "\r%-$(($(tput cols 2>/dev/null || echo 80)))s\r" ""
            return 1
        fi

        # Query all matching pods. For each, capture:
        #  - name (for prefix match)
        #  - Ready condition status (True / False)
        #  - deletionTimestamp (set when pod is terminating)
        # Terminating pods report Ready=True until they exit but are not
        # serving traffic — count them as NOT ready so the bar reflects
        # what the customer actually has up.
        local counts
        counts=$(kubectl get pods -n "$ns" \
            -o jsonpath='{range .items[?(@.metadata.name)]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\t"}{.metadata.deletionTimestamp}{"\n"}{end}' \
            2>/dev/null \
            | awk -v p="^${prefix}" '
                $1 ~ p {
                    total++
                    # $2 = Ready status, $3 = deletionTimestamp (empty if not terminating)
                    if ($2 == "True" && $3 == "") ready++
                }
                END { printf "%d %d\n", (ready ? ready : 0), (total ? total : 0) }
            ')
        local ready="${counts%% *}"
        local total="${counts##* }"
        ready="${ready:-0}"
        total="${total:-0}"
        # 3.9.35: ⚠ compare against DESIRED replicas, not against the
        # pods we happen to see. With podManagementPolicy: Parallel a
        # StatefulSet's pods appear over a few hundred milliseconds, so a poll
        # landing on the first one alone would read 1/1 and report the rollout
        # complete while two replicas were still being created.
        if [ -z "$want" ]; then
            want=$(kubectl get "$(orchestrator_kind "$ns" "$prefix")" "$prefix" \
                   -n "$ns" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
            case "$want" in ''|*[!0-9]*) want="" ;; esac
        fi
        # if/then, never `[ ... ] && ...` -- this script runs under set -e, and
        # a short-circuited && is a failing command at the end of a block.
        if [ -n "$want" ]; then
            if [ "$total" -lt "$want" ]; then
                total="$want"
            fi
        fi

        # If no pods yet (deployment still being created), render an
        # empty bar with placeholder total so user sees something happening.
        local display_total=$total
        [ "$total" = "0" ] && display_total=1

        # Compute filled width.
        local filled=$((ready * bar_width / display_total))
        [ "$filled" -gt "$bar_width" ] && filled=$bar_width
        local empty=$((bar_width - filled))

        # Build the bar string.
        local bar=""
        local i=0
        while [ "$i" -lt "$filled" ]; do bar="${bar}${g_full}";  i=$((i + 1)); done
        while [ "$i" -lt "$bar_width" ]; do bar="${bar}${g_empty}"; i=$((i + 1)); done

        # Render. \r at start, no newline — overwrites previous line.
        local total_display="$total"
        [ "$total" = "0" ] && total_display="?"
        printf "\r  ${C_CYAN}[%s]${C_RESET} ${C_BOLD}%d/%s${C_RESET} pods ready ${C_DIM}· %ds elapsed${C_RESET}   " \
            "$bar" "$ready" "$total_display" "$elapsed"

        # Done? Only "done" if we found at least one pod AND all matching
        # pods are Ready. Avoid the false-positive of "0/0 done" before
        # any pods have been scheduled.
        if [ "$total" -gt 0 ] && [ "$ready" = "$total" ]; then
            # Clear, then print final OK line.
            printf "\r%-$(($(tput cols 2>/dev/null || echo 80)))s\r" ""
            ok "Rollout complete · ${total}/${total} pods ready (${elapsed}s)"
            return 0
        fi

        sleep 1
    done
}

# Draw a box around content. Pass content as multiple args, each becomes
# a line. Auto-sizes width to longest line.
box() {
    # Find the widest line (without ANSI codes — strip them for measurement)
    local lines=("$@")
    local max_w=0
    for line in "${lines[@]}"; do
        # Strip ANSI escape sequences for accurate width.
        local stripped
        stripped=$(printf '%s' "$line" | sed -E 's/\x1B\[[0-9;]*[mK]//g')
        local w=${#stripped}
        [ "$w" -gt "$max_w" ] && max_w=$w
    done
    local total_w=$((max_w + 4))
    local hline=""
    local i=0
    while [ "$i" -lt "$total_w" ]; do
        hline="${hline}${BX_H}"
        i=$((i + 1))
    done
    printf "  ${C_CYAN}${BX_TL}%s${BX_TR}${C_RESET}\n" "$hline"
    for line in "${lines[@]}"; do
        local stripped
        stripped=$(printf '%s' "$line" | sed -E 's/\x1B\[[0-9;]*[mK]//g')
        local pad=$((max_w - ${#stripped}))
        printf "  ${C_CYAN}${BX_V}${C_RESET}  %s%*s  ${C_CYAN}${BX_V}${C_RESET}\n" "$line" "$pad" ""
    done
    printf "  ${C_CYAN}${BX_BL}%s${BX_BR}${C_RESET}\n" "$hline"
}

# Print the Magertron banner.
# At a UTF-8 terminal: the braille Magertron(TM) mark - the same one the mcpctl and czartup CLIs
# show at login - with the ▸ in Magertron blue (plain when NO_COLOR is set). Elsewhere (CI logs,
# piped output, non-UTF-8 terminals): the one-line text banner, as before.
banner() {
    local utf8=0
    case "${LANG:-}${LC_ALL:-}" in *UTF-8*|*utf8*|*UTF8*) utf8=1 ;; esac
    if [ "$IS_TTY" = "1" ] && [ "$utf8" = "1" ]; then
        local blue="" reset="" line
        if [ -z "${NO_COLOR:-}" ]; then blue=$'\033[38;5;75m' reset=$'\033[0m'; fi
        local mark=(
        '⢰⣄⡀'
        '⢸⣿⣿⣶⣄⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢰⣶'
        '⢸⣿⣿⣿⣿⣿⣶⣄⡀⠀⠀⠀⠈⣿⡗⠉⣿⡖⠉⣿⡆⠀⢞⣉⣹⣶⠀⣴⡏⠑⣿⡏⠀⣴⡏⠉⣷⡄⠈⣿⡗⠉⠃⢹⣿⠉⠀⢹⣿⠊⠙⣴⡏⠉⣷⡄⠀⢹⣿⠊⢹⣷'
        '⢸⣿⣿⣿⣿⣿⠿⠋⠁⠀⠀⠀⠀⣿⡇⠀⣿⡇⠀⣿⡇⢸⣿⠀⢸⣿⠀⢿⡇⠀⣿⡇⠀⢿⣏⠉⢉⠅⠀⣿⡇⠀⠀⢸⣿⠀⡀⢸⣿⠀⠀⢿⡇⠀⣿⠇⠀⢸⣿⠀⢸⣿'
        '⢸⣿⣿⠿⠋⠁⠀⠀⠀⠀⠀⠀⠈⠉⠉⠈⠉⠉⠈⠉⠉⠀⠉⠉⠉⠉⠁⢠⡉⢉⣿⠇⠀⠀⠉⠉⠁⠀⠈⠉⠉⠀⠀⠀⠉⠉⠀⠉⠉⠁⠀⠀⠉⠉⠁⠀⠀⠉⠉⠁⠉⠉⠁'
        '⠸⠋⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠉⠉⠁'
        )
        echo ""
        for line in "${mark[@]}"; do
            printf "  %s%s%s%s\n" "$blue" "${line:0:9}" "$reset" "${line:9}"
        done
        printf "  ${C_DIM}AI Orchestrator Installer${C_RESET}\n"
        echo ""
    elif [ -n "${NO_COLOR:-}" ]; then
        echo ""
        echo "  | MAGERTRON  AI Orchestrator Installer"
        echo ""
    else
        echo ""
        printf "  ${C_CYAN}${C_BOLD}▌${C_RESET} ${C_BOLD}MAGERTRON${C_RESET}  ${C_DIM}AI Orchestrator Installer${C_RESET}\n"
        echo ""
    fi
}

# ─── Defaults ───────────────────────────────────────────────────────────────
LICENSE_FILE="${LICENSE_FILE:-}"
MODE="${MODE:-upgrade}"
SERVICE_TYPE="${SERVICE_TYPE:-nodeport}"
NODE_PORT="${NODE_PORT:-30444}"
INVENTORY_NODE_PORT="${INVENTORY_NODE_PORT:-30348}"
CHART_VERSION="${CHART_VERSION:-}"
# How long to wait for the orchestrator (and Keycloak) to roll out. 600s: on a
# small box a fresh install took ~4 minutes, longer than the old 180s (2026-12-19).
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-600}"
NAMESPACE="${NAMESPACE:-mcp-system}"
SKIP_NODE_LABEL="${SKIP_NODE_LABEL:-0}"
PG_TLS_MODE="${PG_TLS_MODE:-}"     # --postgres-tls; empty = decide from the install (see "Postgres TLS")
PG_TLS_SANS=(); PG_REPL_PEERS=(); PG_HBA_LINES=(); VALUES_FILES=()
LABEL_NODES="${LABEL_NODES:-0}"   # Session 2.13: opt-IN to labeling. Chart's default
                                  # values.yaml no longer sets nodeSelector on postgres
                                  # pods, so labeling isn't required for the pods to
                                  # schedule. Customers running multi-node production
                                  # with local-path PVs should pass --label-nodes
                                  # AND add the matching nodeSelector overrides in
                                  # their values file. SKIP_NODE_LABEL is kept as a
                                  # no-op for backward compat (was an opt-OUT flag).
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
NODE_NAME="${NODE_NAME:-}"
# External HTTPS URL where users' browsers reach this orchestrator
# (e.g. https://magertron.customer.com). Injected as
# orchestrator.env.apiPublicUrl -> MCP_API_PUBLIC_URL, which drives the
# delegated-OAuth callback redirect_uri. Empty = chart default (request-
# relative / localhost dev fallback). Prompted interactively if unset and
# not --non-interactive.
API_PUBLIC_URL="${API_PUBLIC_URL:-}"
# Opt-IN to the Probo GRC subsystem (probod + its Postgres + headless Chrome,
# registered as a type:internal MCP server). Off by default so existing installs
# are unaffected; pass --enable-probo (or ENABLE_PROBO=1) to deploy it.
# NOTE: enabling Probo requires an S3-compatible object store endpoint
# (probo.objectStore.endpoint) and credentials, plus a bootstrap admin token for
# MCP registration — see --help. Without those, probod will not become ready.
ENABLE_PROBO="${ENABLE_PROBO:-0}"
# Opt-IN to pgaudit on the platform Postgres (2026-12-16): data reach "observed"
# for data databases on it. Off by default; --enable-pgaudit (or ENABLE_PGAUDIT=1)
# sets postgresql.pgaudit.enabled=true, which RESTARTS Postgres (preloaded
# library). Which databases are audited is chosen in the console (Settings ->
# Data Reach) or with postgresql.pgaudit.databases; never all of them.
ENABLE_PGAUDIT="${ENABLE_PGAUDIT:-0}"
# --allow-billing-purge (removed 2026-12-13): it set billing.allowPurgeOnDelete /
# MCP_BILLING_ALLOW_PURGE, which the orchestrator never read - purging is decided by
# DELETE ...?purge_billing=true alone. Still accepted so old command lines work; it warns.
ALLOW_BILLING_PURGE="${ALLOW_BILLING_PURGE:-0}"
# Opt-IN to the bundled Ollama local LLM — the "brain" of the advisory
# assistant. Off by default because it is the heaviest optional component:
# a ~3.3 GB image pull, and 4–5 GB of RAM while a model is loaded for
# inference (see Operators Guide §16.4). Pass --enable-ollama (or
# ENABLE_OLLAMA=1) to deploy it. Enabling it also points the assistant
# provider at the bundled Ollama service (assistant.provider=ollama), so
# the pod actually gets used rather than deployed and ignored. If you'd
# rather use the Anthropic-backed assistant, leave this off and configure
# the Anthropic provider + key instead.
ENABLE_OLLAMA="${ENABLE_OLLAMA:-0}"

# ── Unity Catalog enforcement ───────────────────────────────────────────────
# ON by default, and that is the safe default rather than the aggressive one.
#
# The data-object check only runs for a tool that has a DECLARED BINDING —
# a row in uc_tool_securable saying "this tool reaches that table". A fresh
# install has none, so nothing is checked and nothing can be denied. Declaring
# a binding is therefore the opt-in, and it is a deliberate administrative act.
#
# Defaulting to observe would mean that act quietly does nothing: an operator
# maps a tool to a table, expects it governed, and it is not — with no error to
# tell them. That is a worse failure than a denial, because it is silent.
#
# UC_OBSERVE=1 or --uc-observe resolves verdicts and records them to
# audit_events WITHOUT blocking, which is the right setting while mapping an
# existing estate: it shows exactly what would be refused before anything is.
UC_OBSERVE="${UC_OBSERVE:-0}"
HELM_REPO_NAME="${HELM_REPO_NAME:-magertron}"
RELEASE_NAME="${RELEASE_NAME:-mcp}"

# ── adopt_orchestrator_netpols ───────────────────────────────────────────────
# ⚠ The orchestrator creates mcp-server-isolation at runtime so namespaces made
# after install are covered. The chart creates the same policy. When the
# orchestrator got there first, Helm refuses to adopt it and the whole install
# fails on ownership metadata — which is what happens on every REinstall over a
# cluster that has been running.
#
# ⚠ We stamp Helm's metadata onto the EXISTING object rather than changing what
# the orchestrator writes: that label is also the policy's podSelector, so
# altering it would change which pods are isolated. This touches ownership only.
adopt_orchestrator_netpols() {
  local ns
  for ns in $(kubectl get networkpolicy -A \
                -o jsonpath='{range .items[?(@.metadata.name=="mcp-server-isolation")]}{.metadata.namespace}{"\n"}{end}' \
                2>/dev/null); do
    kubectl label   networkpolicy mcp-server-isolation -n "$ns" \
      "app.kubernetes.io/managed-by=Helm" --overwrite >/dev/null 2>&1 || true
    kubectl annotate networkpolicy mcp-server-isolation -n "$ns" \
      "meta.helm.sh/release-name=${RELEASE_NAME:-mcp}" \
      "meta.helm.sh/release-namespace=${NAMESPACE:-mcp-system}" \
      --overwrite >/dev/null 2>&1 || true
  done
}
adopt_orchestrator_netpols

usage() {
    cat <<'EOF'
Usage:
  ./install.sh [--license <path>] [options]

License (optional):
  --license <path>            Path to license.json (or set LICENSE_FILE env var).
                              Omit to run in Free tier — all core platform
                              features work; paid features (SSO, SCIM, governance,
                              webhooks, audit export) remain gated until a
                              license is later applied.

Common options:
  --mode <upgrade|reinstall>  upgrade preserves data (default).
                              reinstall destroys data for a fresh start.
  --service-type <type>       nodeport (default), loadbalancer, clusterip
  --node-port <number>        NodePort for the v3 Envoy (default 30444). Give each
                              Magertron sharing a cluster its own (trial tenants).
  --inventory-node-port <n>   NodePort for the v3 Envoy's inventory port (default
                              30348). Unique per Magertron sharing a cluster.
  --chart-version <version>   Pin chart version (default: latest --devel)
  --rollout-timeout <seconds> How long to wait for the orchestrator to start
                              (default 600). If pods are still starting when it
                              runs out, the install says so and carries on.
  --skip-disk-check            Install even if the disk is below the minimum (not recommended)
  --namespace <name>          Install namespace (default mcp-system)
  --node-name <node>          Node to label workload=stateful and
                              workload-inventory=true. Only used with
                              --label-nodes. If --label-nodes is set
                              and --node-name is unset and the shell
                              is interactive, you'll be prompted.
  --label-nodes               Opt in to labeling a node for postgres
                              pinning. Required ONLY for multi-node
                              production clusters where you want
                              postgres pinned to a specific node (and
                              you've added matching nodeSelector
                              overrides in your values file). Default
                              behavior (no flag) is no labeling, which
                              works out of the box on single-node
                              clusters (Docker Desktop, kind, k3d,
                              minikube) and on multi-node clusters
                              with a default StorageClass.
  --skip-node-label           Deprecated no-op. Labeling is off by
                              default. Flag retained for backward
                              compat with existing scripts.
  --api-public-url <url>      External HTTPS URL where users' browsers
                              reach this orchestrator (e.g.
                              https://magertron.example.com). Sets the
                              delegated-OAuth callback redirect target.
                              If unset and the shell is interactive,
                              you'll be prompted (empty answer = use the
                              chart's request-relative/localhost default).
  --non-interactive           Fail on any prompt instead of asking. Use
                              for CI / automation.
  --allow-billing-purge       (Removed: it never changed anything. Accepted and
                              ignored, with a warning.)
  --enable-probo              Deploy the Probo GRC subsystem (probod +
                              its Postgres + headless Chrome), registered
                              as a type:internal MCP server. Off by
                              default. Requires an S3-compatible object
                              store (probo.objectStore.endpoint + creds)
                              and a bootstrap admin token for MCP
                              registration; without them probod will not
                              become ready.
  --enable-pgaudit            Load pgaudit in the platform Postgres, so data
                              databases on it can be observed (Data Reach).
                              Off by default. Restarts Postgres. Nothing is
                              audited until a database is switched on in
                              Settings -> Data Reach (or listed in
                              postgresql.pgaudit.databases). Pass it on every
                              upgrade to keep it on.
  --uc-observe                Run Unity Catalog data-object checks in
                              OBSERVE mode: every verdict is resolved and
                              written to audit_events with the rule that
                              decided it, but no call is blocked. Off by
                              default — i.e. enforcement is ON.
                              Nothing is checked until a tool is bound to a
                              data object, so a fresh install denies
                              nothing either way. Use this while mapping an
                              existing estate, to see what WOULD be refused
                              before anything is.
  --enable-ollama             Deploy the bundled Ollama local LLM (the
                              advisory assistant's local "brain") and point
                              the assistant provider at it. Off by default.
                              HEAVY: pulls a ~3.3 GB image and needs 4-5 GB
                              of RAM while a model is loaded for inference
                              (see Operators Guide 16.4). Size the node
                              accordingly. Leave off to use the Anthropic-
                              backed assistant instead.
  --journal                   Enable the durable audit/meter journal. The
                              orchestrator installs as a StatefulSet with a
                              per-pod PersistentVolumeClaim, events are
                              appended to local disk and drained to Postgres
                              asynchronously, and a request is answered as
                              soon as its events are durable on that disk
                              rather than committed in the database.
                              ⚠ A BUFFER, NOT CAPACITY. Postgres writes the
                              same rows at the same rate; the journal stops
                              that rate being the caller's problem. Sustained
                              arrivals above the drain rate fill the volume,
                              and a full journal refuses requests.
                              Off by default — it changes the pod controller.
  --region <name>             Name this region (e.g. east, west). Optional on
                              the primary; required with --replica-of.
  --replica-of <host:port>    Install as a READ-REPLICA region. Reads stay on
                              the local Postgres replica; writes, LISTEN and the
                              control plane go to the primary at host:port.
                              Console writes here answer 421. The JWT, evidence
                              key and DB password must match the primary's.
                              e.g. --region west --replica-of 10.0.0.5:30432
  --region-bundle <file>      With --replica-of: import the primary's platform
                              keys (JWT, evidence, DB passwords, secret
                              encryption key) AND its external PDP settings
                              (bundled OPA policy, or its PDP URL; namespaces;
                              fail mode) from a bundle made on the primary
                              with ./region-bundle.sh export <file>, before
                              installing. PDP options on this command line win.
                              Prompts once for the bundle passphrase
                              (or set REGION_BUNDLE_PASSPHRASE).
  --values <file>             A Helm values file with this cluster's own settings,
                              kept with your install command so every upgrade
                              applies them again (an upgrade reinstalls from the
                              chart, so settings made with a hand-run
                              `helm upgrade --set` are lost). Repeatable; later
                              files win. This script's own options win over a
                              file, so don't set the same thing in both.
  --by <name>                 Who is running this install or upgrade, for the audit
                              log's PlatformUpgraded row. Default: this machine's
                              signed-in user (with sudo, the user who ran sudo).
                              A script can set MAGERTRON_DEPLOY_BY instead.
  --postgres-tls <mode>       Encrypt every database connection (TLS 1.3):
                                off      no TLS
                                prefer   TLS on; clients use it when offered
                                verify   clients check the server certificate
                                enforce  verify, and anything without TLS is
                                         refused; DR replication needs the
                                         replication certificate
                              Default: enforce for a new database; on an
                              upgrade, whatever the previous release had
                              (off if it had none). Raise it one step at a
                              time on a live install: see "Postgres TLS" in
                              the operators guide.
  --postgres-tls-san <addr>   Add a host name or IP to the database
                              certificates: each address the OTHER region
                              dials (DR NodePort node addresses, the
                              --replica-of host). Repeatable. Give both
                              regions the same list.
  --postgres-repl-peer <cidr> With enforce: addresses allowed to replicate
                              (default any, still needing the certificate
                              and password). Repeatable.
  --postgres-hba-line "<line>" With enforce: an extra pg_hba.conf line, e.g.
                              for a reporting tool. Repeatable.
  --enable-opa                Deploy the bundled OPA policy decision point and
                              point Magertron's external-PDP gate at it. Starts
                              with an allow-all policy.
  --opa-policy <file.rego>    Your policy for the bundled OPA (implies
                              --enable-opa). Package magertron, rule
                              decision := {"allow": bool, "reason": string}.
  --opa-data <file.json>      Data for the bundled OPA (implies --enable-opa),
                              loaded at the root of `data`: a top-level key
                              "allowances" is data.allowances in your policy.
                              Swap the file to change caps without editing Rego.
  --app-policies <file|dir>   Apps' own OPA policies (Czartup: one ConfigMap per
                              app, e.g. policies/apps/). Applied after the install
                              (needs the bundled OPA); only ConfigMaps labelled
                              magertron.io/czarter. Apps' policies live now are
                              kept on their own; --region-bundle carries the
                              primary's.
  --enable-czartup            Serve Czartup(TM) at <your address>/czartup/: declare a
                              governed agent or app, configure it, hand it to a coding
                              assistant. Runs as whoever is signed in to the console.
                              Its Vault: --czartup-vault-k8s-role (preferred), else
                              the Secret czartup-vault (key "token") in the install
                              namespace, mounted as a file.
  --czartup-vault <url>       Vault Czartup uses (implies --enable-czartup).
  --czartup-vault-ca <cm>     ConfigMap holding Vault's CA (key vault-ca.crt):
                              Czartup verifies Vault's certificate with it.
  --czartup-vault-k8s-role <role>  Czartup logs in to Vault's Kubernetes auth as
                              this role with its ServiceAccount token (no stored token).
  --czartup-vault-skip-verify Deprecated: use --czartup-vault-ca.
  --czartup-gitea <url>       Gitea for Czartup's "Push to Gitea".
  --czartup-tag <tag>         Czartup image tag (default: the chart's).
  --no-samples                Leave out the standard demo's MCP servers (Tidewater
                              Marina's three, in namespace tidewater). On by default
                              with Czartup.
  --enable-presidio           Deploy Microsoft Presidio in the cluster and use it
                              as the PII detector: names, places and ID numbers on
                              LLM prompts and replies. Needs ~2 GB of memory. Can
                              also be deployed later from Governance -> PII.
  --enable-keycloak           Deploy Keycloak as a sign-in for people (trials, demos,
                              installs with no IdP). Needs --keycloak-url.
  --keycloak-url <url>        Where people's browsers reach Keycloak (implies
                              --enable-keycloak). Also its token issuer: keep it stable.
  --keycloak-node-port <n>    NodePort for Keycloak (default 30880).
  --keycloak-demo-user <name> One person to try it with (password in the Secret).
  --otel-endpoint <host:port> Send gateway traces to your OpenTelemetry collector
                              (OTLP/gRPC, e.g. otel-collector.observability:4317).
                              Off unless given.
  --otel-sampling <percent>   Share of requests traced, 0-100 (default 100).
  --pdp-url <url>             Use YOUR OWN PDP instead (OPA, Styra, ...), e.g.
                              http://opa.opa.svc:8181/v1/data/magertron/decision
                              Wins over --enable-opa.
  --pdp-namespaces <list>     Namespaces the PDP applies to: "*" (default) or
                              "ns1,ns2".
  --pdp-fail <open|closed>    PDP unreachable: closed (default) denies the call.
  --journal-size <size>       Size of each replica's journal volume, as a
                              Kubernetes quantity (default 50Gi). Requires
                              --journal. Size it against your measured drain
                              rate: the volume holds arrivals-minus-drained,
                              so 12,000 events/s of surplus is roughly
                              17 GB/hour.
  --journal-storage-class <c> StorageClass for the journal volumes. Requires
                              --journal. Empty uses the cluster default.
                              ⚠ With a node-local provisioner (local-path)
                              the volume is pinned to a node, so a replica can
                              only restart where its journal already is.
  --discard-journal           Delete every journal volume in the namespace.
                              ⚠ DESTROYS any audit and meter events that have
                              not yet been drained to Postgres. Meter events
                              are what invoices are built from.
                              Required by --mode reinstall when journal
                              volumes exist, because deleting the namespace
                              would destroy them regardless. Use it for a
                              clean test install; never to clear a warning on
                              a customer's cluster.
  --require-drained           Upgrade only: refuse while ANY journal volume
                             holds undrained bytes. Use it when a release
                             changes the meter-key or billing-group format:
                             the new build cannot match entries the old one
                             wrote. Stop ingress and let the drain reach zero.
 --allow-undrained-orphans   Upgrade only: proceed past journal volumes no
                             running pod drains. Only after draining each with
                             orchestrator --drain-only (POD_NAME = the volume's
                             pod) and seeing 'Safe to delete the volume'.
 -h, --help                  Show this message

Environment variables (override defaults; CLI flags override env):
  LICENSE_FILE, MODE, SERVICE_TYPE, NODE_PORT, CHART_VERSION, ROLLOUT_TIMEOUT,
  NAMESPACE, NODE_NAME, LABEL_NODES, SKIP_NODE_LABEL, NON_INTERACTIVE,
  API_PUBLIC_URL, ENABLE_PROBO, ENABLE_PGAUDIT, ENABLE_OLLAMA,
  HELM_REPO_NAME, RELEASE_NAME, JOURNAL, JOURNAL_SIZE,
  JOURNAL_STORAGE_CLASS, DISCARD_JOURNAL, REQUIRE_DRAINED,
 ALLOW_UNDRAINED_ORPHANS

EOF
}

# ─── Journal defaults (3.9.35) ───────────────────────────────────────────
# JOURNAL=1 installs the orchestrator as a StatefulSet with a per-pod PVC and
# turns on the durable audit/meter journal. Off by default: it changes the pod
# controller, and that is not a default anyone should get by surprise.
JOURNAL="${JOURNAL:-0}"
JOURNAL_SIZE="${JOURNAL_SIZE:-}"
JOURNAL_STORAGE_CLASS="${JOURNAL_STORAGE_CLASS:-}"
# DISCARD_JOURNAL=1 deletes every journal PVC in the namespace. Required in
# reinstall mode when journal volumes exist, because the namespace delete
# would destroy them regardless and an undrained journal holds meter events
# that have never been invoiced.
DISCARD_JOURNAL="${DISCARD_JOURNAL:-0}"
# REQUIRE_DRAINED=1 refuses an upgrade while ANY journal holds undrained bytes.
# Use it when a release changes the meter-key or billing-group format: the new
# build cannot match entries the old one wrote (2026-09-29).
REQUIRE_DRAINED="${REQUIRE_DRAINED:-0}"
# ALLOW_UNDRAINED_ORPHANS=1 lets an upgrade proceed past journal volumes that no
# running pod drains. Only after draining them with orchestrator --drain-only.
ALLOW_UNDRAINED_ORPHANS="${ALLOW_UNDRAINED_ORPHANS:-0}"
# Undrained bytes in one journal directory ($1 = pod name), run INSIDE that pod:
# every segment above the checkpoint's, plus the tail of the checkpoint's own.
# POSIX sh only -- the orchestrator image has no bash.
JOURNAL_MEASURE_SH='d=/var/lib/mcp/journal/$1; cs=0; co=0
if [ -f "$d/checkpoint.json" ]; then
  cs=$(grep -o "\"segment\":[0-9]*" "$d/checkpoint.json" | grep -o "[0-9]*$"); cs=$(expr "${cs:-0}" + 0)
  co=$(grep -o "\"offset\":[0-9]*" "$d/checkpoint.json" | grep -o "[0-9]*$"); co=$(expr "${co:-0}" + 0)
fi
t=0
for f in "$d"/[0-9]*.jsonl; do
  [ -f "$f" ] || continue
  n=${f##*/}; n=$(expr "${n%.jsonl}" + 0); z=$(wc -c < "$f")
  if [ "$n" -gt "$cs" ]; then t=$((t + z)); elif [ "$n" -eq "$cs" ]; then t=$((t + z - co)); fi
done
echo "$t"'
# ─── Parse args ──────────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
    case "$1" in
        --license)         LICENSE_FILE="$2"; shift 2 ;;
        --mode)            MODE="$2"; shift 2 ;;
        --service-type)    SERVICE_TYPE="$2"; shift 2 ;;
        --node-port)       NODE_PORT="$2"; shift 2 ;;
        --inventory-node-port) INVENTORY_NODE_PORT="$2"; shift 2 ;;
        --chart-version)   CHART_VERSION="$2"; shift 2 ;;
        --rollout-timeout) ROLLOUT_TIMEOUT="$2"; shift 2 ;;
        --namespace)       NAMESPACE="$2"; shift 2 ;;
        --node-name)       NODE_NAME="$2"; shift 2 ;;
        --api-public-url)  API_PUBLIC_URL="$2"; shift 2 ;;
        --skip-node-label)
            # Deprecated as of Session 2.13 (chart defaults no longer
            # require labels). Accept silently for backward compat.
            SKIP_NODE_LABEL=1; shift ;;
        --label-nodes)     LABEL_NODES=1; shift ;;
        --enable-probo)    ENABLE_PROBO=1; shift ;;
        --enable-pgaudit)  ENABLE_PGAUDIT=1; shift ;;
        --allow-billing-purge) ALLOW_BILLING_PURGE=1; shift ;;
        --enable-ollama)   ENABLE_OLLAMA=1; shift ;;
        --uc-observe)      UC_OBSERVE=1; shift ;;
        --journal)             JOURNAL=1; shift ;;
        --journal-size)        JOURNAL_SIZE="$2"; shift 2 ;;
        --enable-opa)          ENABLE_OPA=1; shift ;;
        --opa-policy)          OPA_POLICY="$2"; ENABLE_OPA=1; shift 2 ;;
        --opa-data)            OPA_DATA="$2"; ENABLE_OPA=1; shift 2 ;;
        --app-policies)        APP_POLICIES="$2"; shift 2 ;;
        --enable-presidio)     ENABLE_PRESIDIO=1; shift ;;
        --enable-keycloak)     ENABLE_KEYCLOAK=1; shift ;;
        --keycloak-url)        KEYCLOAK_URL="$2"; ENABLE_KEYCLOAK=1; shift 2 ;;
        --keycloak-node-port)  KEYCLOAK_NODE_PORT="$2"; shift 2 ;;
        --keycloak-demo-user)  KEYCLOAK_DEMO_USER="$2"; shift 2 ;;
        --enable-czartup)      ENABLE_CZARTUP=1; shift ;;
        --czartup-vault)       CZARTUP_VAULT="$2"; ENABLE_CZARTUP=1; shift 2 ;;
        --czartup-vault-skip-verify) CZARTUP_VAULT_SKIP_VERIFY=1; shift ;;
        --czartup-vault-ca)    CZARTUP_VAULT_CA="$2"; shift 2 ;;
        --czartup-vault-k8s-role) CZARTUP_VAULT_K8S_ROLE="$2"; shift 2 ;;
        --czartup-gitea)       CZARTUP_GITEA="$2"; shift 2 ;;
        --czartup-tag)         CZARTUP_TAG="$2"; shift 2 ;;
        --no-samples)          NO_SAMPLES=1; shift ;;
        --otel-endpoint)       OTEL_ENDPOINT="$2"; shift 2 ;;
        --otel-sampling)       OTEL_SAMPLING="$2"; shift 2 ;;
        --pdp-url)             PDP_URL="$2"; PDP_URL_FLAG="$2"; shift 2 ;;
        --pdp-namespaces)      PDP_NAMESPACES="$2"; PDP_NAMESPACES_FLAG="$2"; shift 2 ;;
        --pdp-fail)            PDP_FAIL="$2"; PDP_FAIL_FLAG="$2"; shift 2 ;;
        --region)              REGION="$2"; shift 2 ;;
        --replica-of)          REPLICA_OF="$2"; shift 2 ;;
        --region-bundle)       REGION_BUNDLE="$2"; shift 2 ;;
        --postgres-tls)        PG_TLS_MODE="$2"; shift 2 ;;
        --values)              VALUES_FILES+=("$2"); shift 2 ;;
        --postgres-tls-san)    PG_TLS_SANS+=("$2"); shift 2 ;;
        --postgres-repl-peer)  PG_REPL_PEERS+=("$2"); shift 2 ;;
        --postgres-hba-line)   PG_HBA_LINES+=("$2"); shift 2 ;;
        --journal-storage-class) JOURNAL_STORAGE_CLASS="$2"; shift 2 ;;
        --discard-journal)     DISCARD_JOURNAL=1; shift ;;
        --require-drained)     REQUIRE_DRAINED=1; shift ;;
        --allow-undrained-orphans) ALLOW_UNDRAINED_ORPHANS=1; shift ;;
        --skip-disk-check) SKIP_DISK_CHECK=1; shift ;;
        --non-interactive) NON_INTERACTIVE=1; shift ;;
        --by)              INSTALLED_BY="$2"; shift 2 ;;
        -h|--help)         usage; exit 0 ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            echo "" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# ─── Validate args ───────────────────────────────────────────────────────────
case "$ROLLOUT_TIMEOUT" in ''|*[!0-9]*) err "--rollout-timeout must be a number of seconds, not '$ROLLOUT_TIMEOUT'"; exit 1 ;; esac
for _i in ${VALUES_FILES[@]+"${!VALUES_FILES[@]}"}; do
    _vf="${VALUES_FILES[$_i]}"
    [ -f "$_vf" ] && [ -r "$_vf" ] || { echo "ERROR: --values file not found or not readable: $_vf" >&2; exit 1; }
    VALUES_FILES[$_i]="$(cd "$(dirname "$_vf")" && pwd)/$(basename "$_vf")"
done
case "$MODE" in
    upgrade|reinstall) ;;
    *) echo "ERROR: --mode must be 'upgrade' or 'reinstall' (got: $MODE)" >&2; exit 1 ;;
esac

case "$SERVICE_TYPE" in
    nodeport|loadbalancer|clusterip) ;;
    *) echo "ERROR: --service-type must be nodeport|loadbalancer|clusterip (got: $SERVICE_TYPE)" >&2; exit 1 ;;
esac


if [ -n "${APP_POLICIES:-}" ] && [ ! -e "$APP_POLICIES" ]; then
    echo "ERROR: --app-policies not found: $APP_POLICIES" >&2
    exit 1
fi

# ─── Preflight: disk (2026-10-05) ─────────────────────────────────────────────
# A design partner's 10 GB VM lost its control plane mid-deploy: kubelet evicts
# pods — Postgres included — once the node's disk passes ~85-90%. Refuse a disk
# too small to run on; warn on one that will fill quickly.
DISK_MIN_GB="${MAG_DISK_MIN_GB:-15}"
DISK_REC_GB="${MAG_DISK_REC_GB:-30}"
DISK_FREE_REC_GB=10
disk_path=/
if [ -d /var/lib/rancher ]; then disk_path=/var/lib/rancher; fi
read -r disk_total_kb disk_avail_kb < <(df -Pk "$disk_path" | awk 'NR==2 {print $2, $4}')
disk_total_gb=$(( disk_total_kb / 1048576 ))
disk_avail_gb=$(( disk_avail_kb / 1048576 ))
if [ "$disk_total_gb" -lt "$DISK_MIN_GB" ]; then
    if [ "${SKIP_DISK_CHECK:-0}" = "1" ]; then
        warn "Disk at ${disk_path} is ${disk_total_gb} GB, below the ${DISK_MIN_GB} GB minimum. Continuing (--skip-disk-check)."
    else
        err "Disk at ${disk_path} is ${disk_total_gb} GB. Magertron™ needs at least ${DISK_MIN_GB} GB (${DISK_REC_GB} GB recommended)."
        err "On a disk this small, Kubernetes evicts pods (Postgres included) as images and data grow,"
        err "which takes the control plane down. Grow the disk, or pass --skip-disk-check to install anyway."
        exit 1
    fi
elif [ "$disk_total_gb" -lt "$DISK_REC_GB" ] || [ "$disk_avail_gb" -lt "$DISK_FREE_REC_GB" ]; then
    warn "Disk at ${disk_path}: ${disk_total_gb} GB total, ${disk_avail_gb} GB free. ${DISK_REC_GB} GB total and ${DISK_FREE_REC_GB} GB free are recommended."
fi

# ─── Validate journal args (3.9.35) ──────────────────────────────────────
if [ -n "$JOURNAL_SIZE" ]; then
    # Both suffix families are legal Kubernetes quantities: binary (Mi/Gi/Ti)
    # and decimal (M/G/T). 50G is 50x10^9 bytes and 50Gi is 50x2^30, about 7%
    # more. Accepting both and rejecting "50GB" is the point of the check.
    if ! printf '%s' "$JOURNAL_SIZE" | grep -qE '^[0-9]+(Mi|Gi|Ti|M|G|T)$'; then
        echo "ERROR: --journal-size must be a Kubernetes quantity." >&2
        echo "       Accepted suffixes: Mi Gi Ti (binary) or M G T (decimal)." >&2
        echo "       e.g. 50Gi, 100Gi, 50G.  Got: $JOURNAL_SIZE" >&2
        exit 1
    fi
fi
if [ "$JOURNAL" != "1" ]; then
    if [ -n "$JOURNAL_SIZE" ] || [ -n "$JOURNAL_STORAGE_CLASS" ]; then
        echo "ERROR: --journal-size / --journal-storage-class were passed without" >&2
        echo "       --journal, so they would have no effect. Add --journal, or" >&2
        echo "       drop them." >&2
        exit 1
    fi
fi
if [ -n "$LICENSE_FILE" ]; then
    if [ ! -f "$LICENSE_FILE" ]; then
        echo "ERROR: license file not found at: $LICENSE_FILE" >&2
        exit 1
    fi
    # License-file shape check. Magertron license files are JWTs (despite the
    # `.json` extension on disk) — three dot-separated base64url segments.
    # We don't verify the signature here; the orchestrator does that at
    # startup with its embedded public key. This catches the common "wrong
    # file" mistake (pointed at an empty file, a different doc, an HTML
    # download error page, etc.) before we waste time installing.
    LICENSE_FIRST_BYTES=$(head -c 2048 "$LICENSE_FILE" | tr -d '[:space:]')
    if [ -z "$LICENSE_FIRST_BYTES" ]; then
        echo "ERROR: license file is empty: $LICENSE_FILE" >&2
        exit 1
    fi
    # A JWT has exactly two dots in its first 2KB and only base64url chars
    # (A-Z, a-z, 0-9, -, _) plus the dots. Quick character-class check:
    if ! printf '%s' "$LICENSE_FIRST_BYTES" | grep -qE '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+'; then
        echo "ERROR: license file doesn't look like a JWT: $LICENSE_FILE" >&2
        echo "       Expected three dot-separated base64url segments." >&2
        echo "       First 80 chars of file: ${LICENSE_FIRST_BYTES:0:80}" >&2
        exit 1
    fi
fi
# When --license is omitted, the orchestrator boots in Free tier (the
# default). All core deployment / health / RBAC features work; SSO,
# SCIM, governance, audit export, webhooks remain gated until a license
# is later added via 'kubectl create secret generic mcp-license ...'.

# ─── Banner ──────────────────────────────────────────────────────────────────
# Compute STEP_TOTAL based on which conditional sections will fire.
# Baseline (always run): preflight tools, preflight cluster, preflight helm,
#   node labeling, chart version, teardown release, license secret, helm
#   install, rollout wait, self-mint verify, final state, access info = 12
#   unconditional sections ("cleaning leftovers" went 2026-12-19).
STEP_TOTAL=12
case "$MODE" in
    upgrade)
        STEP_TOTAL=$((STEP_TOTAL + 1))  # "Preserving namespaces"
        ;;
    reinstall)
        STEP_TOTAL=$((STEP_TOTAL + 3))  # tear down ns, clean slate, defensive PVC
        ;;
esac
[ "$SERVICE_TYPE" = "nodeport" ] && STEP_TOTAL=$((STEP_TOTAL + 1))  # NodePort pin
[ "${ENABLE_KEYCLOAK:-0}" = "1" ] && STEP_TOTAL=$((STEP_TOTAL + 1))  # Keycloak

banner

# Configuration summary in a box.
SVC_DISPLAY="$SERVICE_TYPE"
[ "$SERVICE_TYPE" = "nodeport" ] && SVC_DISPLAY="$SERVICE_TYPE (port $NODE_PORT)"
box \
    "${C_BOLD}Installation plan${C_RESET}" \
    "" \
    "  mode             $C_BOLD$MODE$C_RESET" \
    "  namespace        $NAMESPACE" \
    "  service type     $SVC_DISPLAY" \
    "  license          ${LICENSE_FILE:-${C_DIM}<none — Free tier>${C_RESET}}" \
    "  chart version    ${CHART_VERSION:-${C_DIM}<auto-detect latest>${C_RESET}}" \
    "  helm repo        $HELM_REPO_NAME" \
    "  release name     $RELEASE_NAME"

if [ "$MODE" = "reinstall" ]; then
    echo ""
    warn "${C_BOLD}${C_YELLOW}--mode reinstall will DESTROY all data in $NAMESPACE${C_RESET}"
    info "including all service accounts, audit history, and"
    info "deployed MCP servers in customer namespaces."
    if [ "$NON_INTERACTIVE" != "1" ]; then
        echo ""
        read -r -p "  Type ${C_BOLD}destroy${C_RESET} to confirm: " confirm
        if [ "$confirm" != "destroy" ]; then
            err "Aborted."
            exit 1
        fi
    fi
fi

# ─── Preflight: required tools ───────────────────────────────────────────────
section "Preflight: tools"
for tool in kubectl helm python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: $tool is not installed or not on PATH." >&2
        exit 1
    fi
    echo "  $tool: $(command -v "$tool")"
done

# ─── Preflight: cluster reachable ────────────────────────────────────────────
section "Preflight: cluster"
if ! kubectl cluster-info >/dev/null 2>&1; then
    echo "ERROR: cannot reach Kubernetes cluster." >&2
    echo "       Check that kubectl is configured and your context is correct." >&2
    echo "       Run: kubectl config current-context" >&2
    exit 1
fi
echo "  context:    $(kubectl config current-context)"
echo "  server:     $(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"

# Permissions check — we need broad admin rights.
if ! kubectl auth can-i create namespace >/dev/null 2>&1; then
    echo "ERROR: current kubectl context cannot create namespaces." >&2
    echo "       The installer needs cluster-admin or equivalent." >&2
    exit 1
fi
echo "  perms:      ok (can create namespaces)"

# k3s ships Traefik, and its ServiceLB (svclb) pods take ports 80 AND 443 on
# EVERY node. Nothing in Magertron routes through it: https://<node-ip> answers
# with Traefik's 404, and on a workstation that is also a node, a local
# port-forward to :80 is silently captured. Report only — this installer runs
# on clusters it does not own.
if kubectl get svc -n kube-system traefik >/dev/null 2>&1; then
    warn "Traefik (bundled with k3s) is installed and holds ports 80 and 443 on every node."
    note "Magertron does not use it. Reach the UI on the Envoy NodePort (default ${NODE_PORT:-30444})."
    note "To remove it on k3s (run on the server node):"
    note "  echo 'disable: [traefik]' | sudo tee -a /etc/rancher/k3s/config.yaml && sudo systemctl restart k3s"
    note "k3s then uninstalls Traefik and its svclb pods on its own."
fi

# ─── Preflight: helm repo ────────────────────────────────────────────────────
section "Preflight: helm repo"
if ! helm repo list 2>/dev/null | grep -q "^${HELM_REPO_NAME}\b"; then
    echo "ERROR: helm repo '$HELM_REPO_NAME' is not configured." >&2
    echo "       Add it first:" >&2
    echo "         helm repo add $HELM_REPO_NAME https://magertron.com/charts" >&2
    echo "         helm repo update" >&2
    exit 1
fi
echo "  repo $HELM_REPO_NAME is configured"
# Reading the repo index can be slow (GitHub Pages; a 23 MB dev index once took
# 112 s), and helm's default is 2 m: allow 5 m and try 3 times before giving up.
HELM_REPO_TIMEOUT="${HELM_REPO_TIMEOUT:-5m}"
for try in 1 2 3; do
    if helm repo update "$HELM_REPO_NAME" --timeout "$HELM_REPO_TIMEOUT" >/dev/null 2>helm-repo-update.err; then
        break
    fi
    if [ "$try" = 3 ]; then
        echo "ERROR: helm repo update $HELM_REPO_NAME failed 3 times:" >&2
        tail -3 helm-repo-update.err | sed 's/^/    /' >&2
        exit 1
    fi
    echo "  repo update failed (try $try of 3): $(tail -1 helm-repo-update.err) - retrying in $((try * 10)) s"
    sleep $((try * 10))
done
rm -f helm-repo-update.err
echo "  repo cache updated"

# ─── Node labeling (opt-in via --label-nodes) ────────────────────────────────
# Session 2.13 inversion: the chart's default values.yaml no longer sets
# nodeSelector on postgres pods, so node labeling isn't needed for pods to
# schedule. Default behavior: skip this section.
#
# Customers running multi-node production who want postgres pinned to a
# specific node (e.g. for local-path PV affinity) must do TWO things:
#   1. Add the nodeSelector to their values.yaml override:
#        postgresql:
#          nodeSelector:
#            workload: stateful
#        inventory:
#          postgresql:
#            nodeSelector:
#              workload-inventory: "true"
#   2. Pass --label-nodes to this installer (or pre-label the node manually).
#
# The two labels are deliberately distinct keys (workload=stateful AND
# workload-inventory=true) so they can later live on different nodes if
# a customer wants to separate them.
section "Node labeling"
if [ "$LABEL_NODES" != "1" ]; then
    echo "  Skipping node labeling (default behavior)."
    echo "  Postgres pods will schedule on any node via your cluster's"
    echo "  default StorageClass. For multi-node production with local-path"
    echo "  PV pinning, see --label-nodes in the help text."
    if [ "$SKIP_NODE_LABEL" = "1" ]; then
        echo ""
        echo "  Note: --skip-node-label is now a no-op (labeling is off by"
        echo "  default). The flag is retained for backward compatibility."
    fi
else
    # User opted IN to labeling via --label-nodes.
    # Determine which node to label.
    if [ -z "$NODE_NAME" ]; then
        if [ "$NON_INTERACTIVE" = "1" ]; then
            echo "ERROR: --label-nodes was set but --node-name was not, and" >&2
            echo "       --non-interactive prevents prompting. Either pass" >&2
            echo "       --node-name <node>, or drop --label-nodes." >&2
            exit 1
        fi
        # Interactive prompt
        echo "  Choose a node to label for stateful workloads (Postgres):"
        echo ""
        # List nodes with a 1-indexed picker.
        # Use a portable read-loop instead of `mapfile` so this works on
        # macOS bash 3.2 (which doesn't have mapfile) as well as Linux.
        NODES=()
        while IFS= read -r line; do
            [ -n "$line" ] && NODES+=("$line")
        done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
        if [ ${#NODES[@]} -eq 0 ]; then
            echo "ERROR: no nodes found in the cluster." >&2
            exit 1
        fi
        i=1
        for n in "${NODES[@]}"; do
            EXISTING=$(kubectl get node "$n" -L workload -L workload-inventory --no-headers 2>/dev/null \
                | awk '{print "workload="$(NF-1)" workload-inventory="$NF}' \
                | sed 's/<none>//g')
            printf "    %d) %s   %s\n" "$i" "$n" "$EXISTING"
            i=$((i+1))
        done
        echo "    s) skip labeling"
        echo ""
        read -r -p "  Select node [1-${#NODES[@]}, or s]: " choice
        case "$choice" in
            s|S|skip)
                LABEL_NODES=0
                echo "  Skipping node labeling."
                ;;
            *[!0-9]*|"")
                echo "ERROR: invalid choice." >&2
                exit 1
                ;;
            *)
                if [ "$choice" -lt 1 ] || [ "$choice" -gt ${#NODES[@]} ]; then
                    echo "ERROR: choice out of range." >&2
                    exit 1
                fi
                NODE_NAME="${NODES[$((choice-1))]}"
                ;;
        esac
    fi

    if [ "$LABEL_NODES" = "1" ]; then
        echo "  Labeling '$NODE_NAME' workload=stateful and workload-inventory=true"
        kubectl label node "$NODE_NAME" workload=stateful --overwrite >/dev/null
        kubectl label node "$NODE_NAME" workload-inventory=true --overwrite >/dev/null
        echo "  Labels applied."
        echo ""
        echo "  REMINDER: --label-nodes only adds the labels to the node."
        echo "  For postgres pods to actually use them, your values.yaml"
        echo "  must set the matching nodeSelector. See --help for the"
        echo "  exact YAML."
    fi
fi

# ─── Chart version resolution ────────────────────────────────────────────────
section "Chart version"
if [ -z "$CHART_VERSION" ]; then
    CHART_VERSION=$(helm search repo "${HELM_REPO_NAME}/mcp-orchestrator" --devel -o json 2>/dev/null \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[0]["version"] if d else "")')
fi
if [ -z "$CHART_VERSION" ]; then
    echo "ERROR: could not determine chart version. Pass explicitly:" >&2
    echo "  --chart-version <version>" >&2
    exit 1
fi
echo "  target version: $CHART_VERSION"

# A --values file that doesn't render would fail the install AFTER the old release
# is uninstalled. Render the chart with it now, while nothing has been touched.
if [ ${#VALUES_FILES[@]} -gt 0 ]; then
    _vargs=(); for _vf in "${VALUES_FILES[@]}"; do _vargs+=( -f "$_vf" ); done
    if ! _verr="$(helm template "$RELEASE_NAME" "${HELM_REPO_NAME}/mcp-orchestrator" \
            --version "$CHART_VERSION" --devel --namespace "$NAMESPACE" "${_vargs[@]}" 2>&1 >/dev/null)"; then
        echo "ERROR: the chart doesn't render with your --values file(s); nothing was changed:" >&2
        echo "$_verr" | tail -5 | sed 's/^/    /' >&2
        exit 1
    fi
    echo "  values file(s) render with this chart: ${VALUES_FILES[*]}"
fi

# ⚠ The bundled OPA's policy as it is live now, or nothing (fresh install).
# helm upgrade sets opa.policy from THIS run only, so without this an upgrade
# that forgets --opa-policy - or passes an older file - silently drops rules.
# 2026-10-25: the netops Kafka topic rule vanished that way in the .81 install.
live_opa_policy() {
    local ns
    ns="$(kubectl get configmap -A --field-selector metadata.name=mcp-orchestrator-opa-policy \
          -o jsonpath='{.items[*].metadata.namespace}' 2>/dev/null || true)"
    # None (fresh install), or more than one install on this cluster: don't guess.
    [ -n "$ns" ] && [ "$(echo "$ns" | wc -w)" -eq 1 ] || return 1
    kubectl get configmap mcp-orchestrator-opa-policy -n "$ns" \
        -o jsonpath='{.data.magertron\.rego}' 2>/dev/null | sed -e '$a\'   # jsonpath drops the final newline
}

# ─── Snapshot the OPA policies BEFORE teardown (2026-11-17) ──────────────────
# helm uninstall (below) deletes the chart's policy ConfigMap, and --mode
# reinstall deletes the namespace - with every app's own policy ConfigMap
# (Czartup, label magertron.io/czarter) in it. Read both NOW: the PDP section
# keeps the base policy from OPA_POLICY_SNAPSHOT, and "App policies" (after the
# rollout) re-applies the apps' from APP_POLICIES_SNAPSHOT.
OPA_POLICY_SNAPSHOT="$(mktemp)"
live_opa_policy > "$OPA_POLICY_SNAPSHOT" 2>/dev/null || : > "$OPA_POLICY_SNAPSHOT"
APP_POLICIES_SNAPSHOT=""
if kubectl get configmap -n "$NAMESPACE" -l magertron.io/czarter -o name 2>/dev/null | grep -q .; then
    APP_POLICIES_SNAPSHOT="$(pwd)/app-policies-$(date +%Y%m%d-%H%M%S).json"
    # Name, labels and data only: no uid / resourceVersion, so it applies to a new namespace too.
    kubectl get configmap -n "$NAMESPACE" -l magertron.io/czarter -o json \
        | python3 -c 'import json,sys
d = json.load(sys.stdin)
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [
    {"apiVersion": "v1", "kind": "ConfigMap",
     "metadata": {"name": i["metadata"]["name"], "labels": i["metadata"].get("labels", {})},
     "data": i.get("data", {})} for i in d.get("items", [])]}, indent=1))' > "$APP_POLICIES_SNAPSHOT"
    note "App policies live now: $(grep -c '"kind": "ConfigMap"' "$APP_POLICIES_SNAPSHOT") (saved to $APP_POLICIES_SNAPSHOT)"
fi

# ─── Snapshot Postgres TLS settings BEFORE teardown (2026-12-06) ─────────────
# The release's values go with `helm uninstall`. An upgrade without
# --postgres-tls keeps what the previous release had, so read it now. A
# database volume that already exists means this is not a new database.
PG_TLS_PREV="$(helm get values "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null \
    | python3 -c 'import json,sys
d = json.load(sys.stdin) or {}
print(json.dumps((d.get("postgresql") or {}).get("tls") or {}))' 2>/dev/null || echo '{}')"
# pgaudit: off when the flag is absent; say so when that turns it OFF.
PGAUDIT_PREV="$(helm get values "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null \
    | python3 -c 'import json,sys
d = json.load(sys.stdin) or {}
print("1" if ((d.get("postgresql") or {}).get("pgaudit") or {}).get("enabled") else "0")' 2>/dev/null || echo 0)"
PG_DB_EXISTS=0
if [ "$MODE" != "reinstall" ] && \
   kubectl get pvc -n "$NAMESPACE" -l component=postgresql -o name 2>/dev/null | grep -q .; then
    PG_DB_EXISTS=1
fi

# ─── Teardown (both modes) ───────────────────────────────────────────────────
# Helm uninstall is REQUIRED even in upgrade mode. Data preservation
# comes from the chart's resource-policy: keep annotation on the
# inventory PVC, which causes helm uninstall to leave that one resource
# alone, plus from not deleting the namespaces holding the PVCs and
# customer deployments.

# ─── Journal volumes (3.9.35) ────────────────────────────────────────────
# Read BEFORE teardown, while the release still exists.
#
# A StatefulSet's volumeClaimTemplate PVCs are created by the StatefulSet
# controller, not by Helm. `helm uninstall` therefore leaves them alone, and
# pod -N re-attaches to journal-<sts>-N on the way back up — which is exactly
# what makes an upgrade safe for a customer whose journal has a backlog.
#
# Two things destroy them anyway:
#   --mode reinstall   deletes the namespace, cascade-deleting the PVCs
#   --discard-journal  deletes them on purpose
#
# An undrained journal holds audit and meter events that never reached
# Postgres. Meter events are what invoices are built from, so discarding them
# discards revenue and leaves nothing behind to notice it by. Hence the guard.
#
# ⚠ This keys on whether journal PVCs EXIST, not on the mode. A cluster that
# never ran the journal has none, and sees nothing below.
JOURNAL_PVCS=""
if kubectl get ns "$NAMESPACE" >/dev/null 2>&1; then
    JOURNAL_PVCS=$(kubectl get pvc -n "$NAMESPACE" -l component=orchestrator-journal \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
fi

if [ -n "$JOURNAL_PVCS" ]; then
    echo ""
    echo "  Journal volumes present:"
    # Printed one per line rather than counted: an ordinal above your replica
    # count (journal-mcp-orchestrator-4 on a 2-replica install) is an ORPHAN,
    # holding events that nothing will ever drain until the stand-alone drain
    # job exists. Seeing the names is how you catch that.
    printf '%s\n' "$JOURNAL_PVCS" | while IFS= read -r _p; do
        if [ -n "$_p" ]; then
            info "    $_p"
        fi
    done

    if [ "$DISCARD_JOURNAL" = "1" ]; then
        warn "--discard-journal: these will be DELETED after teardown."
        note "Audit and meter events not yet drained to Postgres are lost."
    elif [ "$MODE" = "reinstall" ]; then
        if [ "$NON_INTERACTIVE" = "1" ]; then
            echo "" >&2
            err "--mode reinstall deletes the namespace, and these journal volumes"
            err "with it. They may hold audit and meter events that never reached"
            err "Postgres; meter events are what invoices are built from."
            echo "" >&2
            echo "  Pass --discard-journal to delete them deliberately, or use" >&2
            echo "  --mode upgrade to keep them (pods re-attach on restart)." >&2
            exit 1
        fi
        echo ""
        warn "--mode reinstall deletes the namespace, and these volumes with it."
        note "Undrained audit and meter events would be lost."
        printf "  Delete the journal volumes and continue? [y/N] "
        read -r _ans || _ans=""
        case "$_ans" in
            y|Y|yes|YES) DISCARD_JOURNAL=1 ;;
            *)
                err "Aborted. Use --mode upgrade to preserve the journal."
                exit 1
                ;;
        esac
    else
        # ── undrained-journal guard (2026-09-29) ───────────────────────────
        # Preserving a volume is not the same as it being safe. An orphan (no
        # running pod) holds events nothing will drain. A live one drains on
        # restart -- but with the NEW build, which cannot match entries written
        # in an older meter-key format. Found on peppy: orphans 2 and 3 held 331
        # undrained true-ups from a scale-down, invisible to everything.
        _orphans=""; _live=""
        while IFS= read -r _p; do
            [ -n "$_p" ] || continue
            _pod="${_p#journal-}"
            if [ "$(kubectl get pod -n "$NAMESPACE" "$_pod" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Running" ]; then
                _b=$(kubectl exec -n "$NAMESPACE" "$_pod" -c orchestrator -- sh -c "$JOURNAL_MEASURE_SH" _ "$_pod" 2>/dev/null || true)
                [ -n "$_b" ] || _b="?"
                [ "$_b" = "0" ] || _live="${_live}${_pod}=${_b}B "
            else
                _orphans="${_orphans}${_p} "
            fi
        done <<< "$JOURNAL_PVCS"

        if [ -n "$_orphans" ] && [ "$ALLOW_UNDRAINED_ORPHANS" != "1" ]; then
            echo "" >&2
            err "Journal volumes with NO running pod: $_orphans"
            err "Nothing drains these. They may hold audit and meter events that never"
            err "reached Postgres; meter events are what invoices are built from."
            echo "" >&2
            echo "  For each: run orchestrator --drain-only as a Job with that volume mounted" >&2
            echo "  and POD_NAME set to the volume's pod, wait for 'Safe to delete the volume'," >&2
            echo "  delete the PVC, and re-run. --allow-undrained-orphans overrides this." >&2
            exit 1
        fi
        if [ -n "$_live" ]; then
            if [ "$REQUIRE_DRAINED" = "1" ]; then
                echo "" >&2
                err "--require-drained: journals still hold undrained bytes: $_live"
                echo "  Stop ingress, wait for journal.drainer.oldest_undrained_age_s = 0 in" >&2
                echo "  /debug/stats on every pod, then re-run." >&2
                exit 1
            fi
            warn "Undrained journal bytes: $_live"
            note "The upgraded pods drain these on start. If this release changes the meter"
            note "key or billing-group format, stop and re-run with --require-drained."
        fi
        ok "Journal volumes preserved (mode=upgrade); pods re-attach on restart."
    fi
fi
section "Tearing down existing release"
spinner_start "Tearing down existing release (this can take 30-60s)"
# Suppress BOTH stdout and stderr of teardown commands. Their chatter
# (release "mcp" uninstalled / secret "..." deleted / crd "..." deleted) prints
# to STDOUT and was interleaving with the spinner's \r line, garbling it
# (stderr was already silenced; stdout was the real clobber). The spinner is the
# progress indicator here; the command output is noise. Anything that matters is
# surfaced after spinner_stop.
helm uninstall "$RELEASE_NAME" -n "$NAMESPACE" >/dev/null 2>&1 || true
kubectl delete secret -n "$NAMESPACE" -l "name=${RELEASE_NAME},owner=helm" >/dev/null 2>&1 || true
kubectl delete crd mcproutes.mcp.io >/dev/null 2>&1 || true
spinner_stop
ok "Existing release torn down"

# ─── Orchestrator-managed NetworkPolicies: left alone (2026-12-19) ───────────
# This step used to delete them (`-l managed-by=mcp-orchestrator`) so the next
# helm install could create its own. The orchestrator's label is
# app.kubernetes.io/managed-by, so it never matched anything, and a re-run
# failed at "Helm install" on mcp-prod's. Deleting them would be wrong anyway:
# the orchestrator re-applies one only when it next deploys into that namespace
# (not at startup), so a namespace the chart does not list would be left with no
# isolation. The chart now leaves the orchestrator's alone instead (see the top).

# ─── Journal PVC delete (3.9.35) ─────────────────────────────────────────
# After teardown, so the pods that mount these volumes are gone — a PVC with a
# live consumer sits in Terminating behind the pvc-protection finalizer and the
# delete appears to hang.
#
# Runs in BOTH modes when asked. In reinstall mode the namespace delete below
# would remove them anyway; doing it explicitly here means the log says so.
if [ "$DISCARD_JOURNAL" = "1" ] && [ -n "${JOURNAL_PVCS:-}" ]; then
    echo ""
    journal_pvc_gone=0
    kubectl delete pvc -n "$NAMESPACE" -l component=orchestrator-journal \
        --ignore-not-found=true --timeout=60s >/dev/null 2>&1 || true
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -z "$(kubectl get pvc -n "$NAMESPACE" -l component=orchestrator-journal \
                   -o name 2>/dev/null || true)" ]; then
            ok "Journal volumes deleted"
            journal_pvc_gone=1
            break
        fi
        echo "  waiting for journal volume release... ($i/10)"
        sleep 2
    done
    if [ "$journal_pvc_gone" != "1" ]; then
        # ⚠ Not fatal, but say it plainly: in upgrade mode a surviving PVC is
        # re-attached by the new pod, so --discard-journal did not do what it
        # said. In reinstall mode the namespace delete still catches it.
        warn "Journal volumes still present after 20s."
        note "In upgrade mode the new pods will re-attach to them."
    fi
fi

# ─── Tear down namespaces (reinstall mode only) ──────────────────────────────
if [ "$MODE" = "reinstall" ]; then
    echo ""
    section "Tearing down namespaces (mode=reinstall)"
    # Discover orchestrator-managed namespaces dynamically. The chart
    # labels namespaces it creates with managed-by=mcp-orchestrator;
    # this covers any namespaces auto-created for MCP server deployments
    # without us hardcoding a list.
    MANAGED_NS=$(kubectl get ns -l managed-by=mcp-orchestrator -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
    if [ -n "$MANAGED_NS" ]; then
        echo "  Deleting managed namespaces: $MANAGED_NS"
        for ns in $MANAGED_NS; do
            kubectl delete namespace "$ns" --ignore-not-found 2>/dev/null || true
        done
    fi
    kubectl delete namespace "$NAMESPACE" --ignore-not-found 2>/dev/null || true

    echo "  Waiting for namespace deletion to finish..."
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if ! kubectl get ns 2>/dev/null | grep -E "(^| )${NAMESPACE}\b" | grep -q Terminating; then
            if ! kubectl get ns -l managed-by=mcp-orchestrator 2>/dev/null | grep -q Terminating; then
                break
            fi
        fi
        sleep 3
    done

    echo ""
    section "Clean slate check"
    remaining_ns=$(kubectl get ns -l managed-by=mcp-orchestrator -o name 2>/dev/null || true)
    remaining_np=$(kubectl get networkpolicies -A -l managed-by=mcp-orchestrator 2>/dev/null | grep -v "^NAMESPACE" || true)
    remaining_crd=$(kubectl get crd 2>/dev/null | grep mcp || true)
    [ -n "${remaining_ns}" ]  && echo "  ns:        ${remaining_ns}"  || echo "  ns:        clean"
    [ -n "${remaining_np}" ]  && echo "  netpol:    ${remaining_np}"  || echo "  netpol:    clean"
    [ -n "${remaining_crd}" ] && echo "  crds:      ${remaining_crd}" || echo "  crds:      clean"
else
    echo ""
    section "Preserving namespaces (mode=upgrade)"
    echo "  $NAMESPACE + customer namespaces stay."
    echo "  Inventory PVC + license secret + customer deployments preserved."
fi

# ─── Inventory PVC delete (reinstall mode only) ──────────────────────────────
# Defensive: in reinstall mode the namespace delete above cascade-deletes
# the PVC. This block catches the edge case where the namespace was
# already gone (or PVC outlived it for some reason).
if [ "$MODE" = "reinstall" ]; then
    echo ""
    section "Defensive PVC cleanup"
    kubectl create namespace "$NAMESPACE" 2>/dev/null || true
    kubectl delete pod -n "$NAMESPACE" -l component=inventory-postgresql --ignore-not-found=true >/dev/null
    kubectl delete pvc -n "$NAMESPACE" -l component=inventory-postgresql --ignore-not-found=true >/dev/null

    for i in 1 2 3 4 5; do
        if ! kubectl get pvc -n "$NAMESPACE" -l component=inventory-postgresql 2>/dev/null | grep -q inventory; then
            echo "  inventory PVC cleared."
            break
        fi
        echo "  waiting for PVC release... ($i/5)"
        sleep 2
    done
fi

# ─── License Secret ──────────────────────────────────────────────────────────
section "License Secret"
kubectl create namespace "$NAMESPACE" 2>/dev/null || true
if [ -z "$LICENSE_FILE" ]; then
    # No license provided — Free tier. If an existing license secret is
    # present from a prior install (upgrade mode), leave it; otherwise
    # skip secret creation entirely. The orchestrator boots in Free tier
    # when no license secret is mounted.
    if kubectl get secret -n "$NAMESPACE" mcp-license >/dev/null 2>&1; then
        echo "  Existing license secret present (preserved)."
    else
        echo "  No license provided — running in Free tier."
        echo "  To add a license later:"
        echo "    kubectl create secret generic mcp-license \\"
        echo "      --from-file=license.json=/path/to/license.json -n $NAMESPACE"
        echo "    kubectl rollout restart deployment/mcp-orchestrator -n $NAMESPACE"
    fi
else
    kubectl delete secret -n "$NAMESPACE" mcp-license --ignore-not-found 2>/dev/null || true
    kubectl create secret generic mcp-license \
        --from-file=license.json="$LICENSE_FILE" \
        --namespace "$NAMESPACE" >/dev/null
    echo "  License secret created from: $LICENSE_FILE"
fi

# ─── Helm install ────────────────────────────────────────────────────────────
section "Helm install"

# ── External public URL (delegated-OAuth callback target) ────────────────────
# This is the one value the chart genuinely cannot infer: the externally-
# reachable URL a customer's browser uses to hit the orchestrator. It drives
# the delegated-OAuth callback redirect_uri. If a customer forgets to set it,
# delegated callbacks redirect to a localhost dev default the browser can't
# reach — a silent dead-redirect. So prompt for it interactively when unset.
#
# Validation (when a value IS provided): must have an http(s):// scheme and no
# trailing slash, because the redirect_uri is built by string concatenation
# ({public_url}/api/v1/oauth/callback) and a trailing slash or missing scheme
# produces a redirect_uri the AS will reject at consent time, not at install.
validate_public_url() {
    # $1 = candidate URL. Echoes a normalized URL on success; returns non-zero
    # with a message on stderr on failure. Empty input is allowed (caller maps
    # empty -> chart default).
    local u="$1"
    [ -z "$u" ] && { printf '%s' ""; return 0; }
    case "$u" in
        http://*|https://*) ;;
        *) echo "    must start with http:// or https:// (got: $u)" >&2; return 1 ;;
    esac
    # Strip a single trailing slash so concat doesn't double it.
    u="${u%/}"
    # Reject obvious garbage: needs a host after the scheme.
    case "$u" in
        http://|https://) echo "    missing host after scheme" >&2; return 1 ;;
    esac
    printf '%s' "$u"
    return 0
}

if [ -z "$API_PUBLIC_URL" ]; then
    if [ "$NON_INTERACTIVE" = "1" ]; then
        # Non-interactive + unset is allowed: fall through to the chart's
        # request-relative default. Note it so CI logs are explicit.
        info "API_PUBLIC_URL unset (non-interactive) — using chart default (request-relative URLs)."
    elif [ "$IS_TTY" = "0" ]; then
        info "API_PUBLIC_URL unset (no TTY) — using chart default (request-relative URLs)."
    else
        printf "\n"
        printf "  ${C_YELLOW}${C_BOLD}┌────────────────────────────────────────────────────────────┐${C_RESET}\n"
        printf "  ${C_YELLOW}${C_BOLD}│  IMPORTANT: Public URL for OAuth & DCR callbacks           │${C_RESET}\n"
        printf "  ${C_YELLOW}${C_BOLD}└────────────────────────────────────────────────────────────┘${C_RESET}\n"
        printf "\n"
        printf "  Magertron needs the ${C_BOLD}externally-reachable HTTPS URL${C_RESET} that an\n"
        printf "  end-user's browser uses to reach this orchestrator. It builds the\n"
        printf "  delegated-OAuth / DCR callback target from it:\n"
        printf "      ${C_CYAN}<your-url>/api/v1/oauth/callback${C_RESET}\n"
        printf "\n"
        printf "  ${C_BOLD}Why this matters:${C_RESET} OAuth providers redirect the user's browser\n"
        printf "  back to this exact URL after they sign in. If it's wrong or unset,\n"
        printf "  the browser is sent to a localhost/internal address it cannot reach\n"
        printf "  — and ${C_BOLD}every delegated-OAuth and DCR login fails${C_RESET} with a dead\n"
        printf "  redirect. This is the one value the installer cannot infer for you.\n"
        printf "\n"
        printf "  ${C_DIM}Examples:${C_RESET}\n"
        printf "      ${C_DIM}Production:${C_RESET}  https://magertron.example.com\n"
        printf "      ${C_DIM}Dev/tunnel:${C_RESET}  https://your-name.ngrok-free.dev\n"
        printf "\n"
        printf "  ${C_DIM}(No scheme guess, no trailing slash — paste the full https:// URL.)${C_RESET}\n"
        printf "\n"
        # Read the URL back before using it: it becomes the token issuer, and a
        # typo makes every token fail ("claim value does not match").
        confirm_public_url() {
            local u="$1" host _ok
            host="${u#*://}"; host="${host%%/*}"; host="${host%%:*}"
            if [[ "$host" != *.* ]] && [ "$host" != "localhost" ]; then
                warn "Host ${C_BOLD}${host}${C_RESET} has no dot - not a full domain name (e.g. app.example.com)."
            elif command -v getent >/dev/null 2>&1 && ! getent hosts "$host" >/dev/null 2>&1; then
                warn "Host ${C_BOLD}${host}${C_RESET} does not resolve from this machine - check the spelling (missing .com?)."
            fi
            printf "  Public URL will be ${C_BOLD}%s${C_RESET}\n" "$u"
            read -r -p "  Correct? [y/N] " _ok
            case "$_ok" in
                y|Y|yes|YES|Yes) return 0 ;;
                *) echo "  (OK - enter it again.)" >&2; return 1 ;;
            esac
        }
        while :; do
            read -r -p "  $(printf "${C_BOLD}Public HTTPS URL${C_RESET}"): " _apu
            if [ -n "$_apu" ] && ! confirm_public_url "$_apu"; then continue; fi
            # Guard against a stray RETURN silently skipping this critical value.
            if [ -z "$_apu" ]; then
                printf "\n"
                warn "${C_BOLD}No public URL entered.${C_RESET}"
                printf "  ${C_YELLOW}Delegated OAuth and DCR onboarding will NOT work${C_RESET} without it\n"
                printf "  (callbacks will redirect to an unreachable localhost default).\n"
                printf "  You can re-run the installer later with ${C_BOLD}--api-public-url <url>${C_RESET}.\n"
                printf "\n"
                read -r -p "  Skip anyway? Type ${C_BOLD}skip${C_RESET} to confirm, or paste a URL: " _confirm
                case "$_confirm" in
                    skip|SKIP|Skip)
                        API_PUBLIC_URL=""
                        break
                        ;;
                    "")
                        # Bare RETURN again — loop, don't silently skip.
                        echo "  (No input — let's try once more.)" >&2
                        continue
                        ;;
                    *)
                        # They pasted a URL at the confirm prompt — validate it.
                        if normalized=$(validate_public_url "$_confirm") && confirm_public_url "$normalized"; then
                            API_PUBLIC_URL="$normalized"
                            break
                        fi
                        echo "  Invalid URL. Try again, or type 'skip' to proceed without one." >&2
                        continue
                        ;;
                esac
            fi
            if normalized=$(validate_public_url "$_apu"); then
                API_PUBLIC_URL="$normalized"
                break
            fi
            echo "  Invalid URL — must be a full https:// URL with no trailing slash. Try again." >&2
        done
        if [ -n "$API_PUBLIC_URL" ]; then
            ok "Public URL set: ${C_BOLD}$API_PUBLIC_URL${C_RESET}"
            note "OAuth/DCR callback will be: ${C_CYAN}${API_PUBLIC_URL}/api/v1/oauth/callback${C_RESET}"
        else
            warn "Proceeding with no public URL — delegated OAuth/DCR disabled until set."
        fi
        printf "\n"
    fi
else
    # Value came from --api-public-url or the env var: validate it too, so a
    # bad scripted value fails fast at install rather than at consent time.
    if normalized=$(validate_public_url "$API_PUBLIC_URL"); then
        API_PUBLIC_URL="$normalized"
    else
        echo "ERROR: invalid --api-public-url / API_PUBLIC_URL value." >&2
        exit 1
    fi
fi

# Map our service-type to the chart's loadBalancer.provider value.
# The chart accepts: nodeport, loadbalancer, clusterip.
HELM_VALUES=(
    --version "$CHART_VERSION" --devel
    --namespace "$NAMESPACE"
    --set "envoy.v3.enabled=true"
    --set "loadBalancer.provider=$SERVICE_TYPE"
)
# The v3 Envoy Service is a NodePort whatever --service-type says, so its two ports are always
# pinned. Defaults (30444, 30348) render the same Service as before; a Magertron sharing a
# cluster with another (a trial tenant) passes its own pair.
HELM_VALUES+=( --set "envoy.v3.nodePort=$NODE_PORT" --set "envoy.v3.inventoryNodePort=$INVENTORY_NODE_PORT" )

# Who ran this, for the audit row the orchestrator writes when its version changes
# (PlatformUpgraded). The time says which run the name belongs to: values kept by a later
# hand-run `helm upgrade --reuse-values` carry the old time, and the name is then not used.
INSTALLED_BY="${INSTALLED_BY:-${MAGERTRON_DEPLOY_BY:-${SUDO_USER:-$(id -un 2>/dev/null || true)}}}"
if [[ "$INSTALLED_BY" =~ ^[A-Za-z0-9._@+-]{1,128}$ ]]; then
    HELM_VALUES+=( --set-string "orchestrator.install.by=$INSTALLED_BY"
                   --set-string "orchestrator.install.at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" )
else
    warn "Who ran this isn't recorded: --by takes letters, digits and . _ @ + -"
fi

# Only inject apiPublicUrl when set — otherwise let the chart's own default
# (values.yaml) stand, rather than forcing an empty override.
if [ -n "$API_PUBLIC_URL" ]; then
    HELM_VALUES+=( --set "orchestrator.env.apiPublicUrl=$API_PUBLIC_URL" )
fi
# Inventory reconcile cadence (ticks of 60 s). Dev/test clusters export
# MCP_RECONCILE_EVERY_TICKS=1 so reconcile-gated regression tests run in a
# minute; customers leave it unset and get the chart default (5).
if [ -n "${MCP_RECONCILE_EVERY_TICKS:-}" ]; then
    HELM_VALUES+=( --set "orchestrator.env.reconcileEveryTicks=$MCP_RECONCILE_EVERY_TICKS" )
fi

# Unity Catalog enforcement. Passed EXPLICITLY in both directions rather than
# relying on the chart default, so the rendered deployment always states which
# mode it is in — an operator reading `kubectl get deploy -o yaml` should never
# have to infer it from an absent variable.
#
# This also closes a real trap: setting UC_ENFORCE with `kubectl set env` does
# not survive `helm upgrade`, which rewrites the pod spec from values. Every
# upgrade silently reverted enforcement to observe, and the only symptom was a
# call succeeding that should not have.
if [ "$UC_OBSERVE" = "1" ]; then
    HELM_VALUES+=( --set "orchestrator.env.ucEnforce=0" )
    note "Unity Catalog: OBSERVE mode — verdicts recorded, nothing blocked."
else
    HELM_VALUES+=( --set "orchestrator.env.ucEnforce=1" )
fi

# Opt-in: deploy the Probo GRC subsystem. Chart default is probo.enabled=false,
# so this --set is the only thing that turns it on. The S3 endpoint/creds and
# bootstrap admin token still come from values (or a later --set); without them
# probod stays NotReady, but the pods will deploy.
if [ "$ALLOW_BILLING_PURGE" = "1" ]; then
    echo "WARNING: --allow-billing-purge is ignored: it never changed anything (DELETE ...?purge_billing=true is the only switch)." >&2
fi
if [ "$ENABLE_PROBO" = "1" ]; then
    HELM_VALUES+=( --set "probo.enabled=true" )
fi

# Opt-in: pgaudit in the platform Postgres (postgresql.pgaudit.enabled; chart
# default false). Changing it restarts Postgres. Databases are chosen later.
if [ "$ENABLE_PGAUDIT" = "1" ]; then
    HELM_VALUES+=( --set "postgresql.pgaudit.enabled=true" )
    [ "$PGAUDIT_PREV" = "1" ] || echo "NOTE: --enable-pgaudit restarts Postgres to load pgaudit. Turn databases on in Settings -> Data Reach." >&2
elif [ "$PGAUDIT_PREV" = "1" ]; then
    echo "WARNING: pgaudit was ON in the previous release; without --enable-pgaudit this upgrade turns it OFF and restarts Postgres." >&2
fi

# Opt-in: deploy the bundled Ollama local LLM. Chart default is
# ollama.enabled=false. We set two things together: the pod itself
# (ollama.enabled=true) AND the assistant provider (assistant.provider=ollama)
# so the assistant actually talks to the bundled brain. Enabling the pod
# without repointing the provider would deploy a ~3.3 GB image nobody uses.
# The deployment auto-wires OLLAMA_BASE_URL to the bundled service, so no
# URL needs to be supplied here. The model is pulled on first boot (needs
# egress at deploy time) per the chart default.
if [ "$ENABLE_OLLAMA" = "1" ]; then
    HELM_VALUES+=( --set "ollama.enabled=true" )
    HELM_VALUES+=( --set "assistant.provider=ollama" )
    warn "Ollama enabled: ~3.3 GB image pull, and 4-5 GB RAM once a model loads."
    note "Ensure this node has headroom for the model (Operators Guide 16.4)."
fi


# Durable journal (3.9.35). Passed EXPLICITLY in both directions, exactly
# like ucEnforce above and for the same reason: the rendered pod spec should
# state which mode it is in, and MCP_JOURNAL left unrendered falls back to the
# binary's compiled default rather than to the chart's.
#
# journal.enabled=true also switches the orchestrator from a Deployment to a
# StatefulSet. That is free here — this script uninstalls and reinstalls rather
# than running `helm upgrade`, so there is no in-place kind change to fail on.
if [ "$JOURNAL" = "1" ]; then
    HELM_VALUES+=( --set "journal.enabled=true" )
    if [ -n "$JOURNAL_SIZE" ]; then
        HELM_VALUES+=( --set "journal.persistence.size=$JOURNAL_SIZE" )
    fi
    if [ -n "$JOURNAL_STORAGE_CLASS" ]; then
        HELM_VALUES+=( --set "journal.persistence.storageClass=$JOURNAL_STORAGE_CLASS" )
    fi
    note "Journal ON — orchestrator installs as a StatefulSet with a per-pod PVC."
    note "⚠ The journal is a buffer, not extra capacity: sustained arrivals above"
    note "  the drain rate fill the volume, and a full journal refuses requests."
else
    HELM_VALUES+=( --set "journal.enabled=false" )
fi
# ── Two-region (--region / --replica-of) ─────────────────────────────────────
# Maps to orchestrator.twoRegion.* in the chart. Neither flag = single region,
# and the chart renders nothing for it.
if [ -n "${REPLICA_OF:-}" ]; then
    if [ -z "${REGION:-}" ]; then
        echo "ERROR: --replica-of needs --region (e.g. --region west)." >&2
        exit 1
    fi
    PRIMARY_HOST="${REPLICA_OF%:*}"
    PRIMARY_PORT="${REPLICA_OF##*:}"
    if [ "$PRIMARY_HOST" = "$REPLICA_OF" ] || [ -z "$PRIMARY_HOST" ] || \
       ! [[ "$PRIMARY_PORT" =~ ^[0-9]+$ ]]; then
        echo "ERROR: --replica-of must be host:port (e.g. 10.0.0.5:30432). Got: $REPLICA_OF" >&2
        exit 1
    fi
    HELM_VALUES+=( --set "orchestrator.twoRegion.region=$REGION" )
    HELM_VALUES+=( --set "orchestrator.twoRegion.regionRole=replica" )
    HELM_VALUES+=( --set "orchestrator.twoRegion.dbPrimaryHost=$PRIMARY_HOST" )
    HELM_VALUES+=( --set-string "orchestrator.twoRegion.dbPrimaryPort=$PRIMARY_PORT" )
    note "Region '$REGION' — READ REPLICA of $PRIMARY_HOST:$PRIMARY_PORT."
    note "  Reads stay local; writes and the control plane go to the primary."
    note "  ⚠ JWT key, evidence key and DB password must match the primary's."
elif [ -n "${REGION:-}" ]; then
    HELM_VALUES+=( --set "orchestrator.twoRegion.region=$REGION" )
    note "Region '$REGION' — primary."
fi
# ── Region bundle: the primary's platform keys, imported BEFORE Helm runs so
# the chart's lookup reuses them (fresh install and reinstall alike).
if [ -n "${REGION_BUNDLE:-}" ]; then
    if [ -z "${REPLICA_OF:-}" ]; then
        echo "ERROR: --region-bundle is for a replica region; add --replica-of host:port." >&2
        exit 1
    fi
    RB_SCRIPT="$(cd "$(dirname "$0")" && pwd)/region-bundle.sh"
    if [ ! -x "$RB_SCRIPT" ]; then
        echo "ERROR: region-bundle.sh not found (or not executable) next to install.sh." >&2
        exit 1
    fi
    # One passphrase prompt for the whole install (import + PDP settings).
    if [ -z "${REGION_BUNDLE_PASSPHRASE:-}" ]; then
        read -r -s -p "Region bundle passphrase: " REGION_BUNDLE_PASSPHRASE; echo
        export REGION_BUNDLE_PASSPHRASE
    fi
    note "Importing the primary's platform keys from $REGION_BUNDLE ..."
    if ! "$RB_SCRIPT" import "$REGION_BUNDLE"; then
        echo "ERROR: region bundle import failed — nothing was installed." >&2
        exit 1
    fi
    # The primary's external PDP, so both regions enforce the same rules.
    # Anything given on this command line wins.
    RB_PDP_DIR="$(mktemp -d)"
    if ! "$RB_SCRIPT" pdp "$REGION_BUNDLE" "$RB_PDP_DIR"; then
        echo "ERROR: could not read the PDP settings from the bundle — nothing was installed." >&2
        exit 1
    fi
    if [ -f "$RB_PDP_DIR/pdp.env" ]; then
        # shellcheck disable=SC1091
        . "$RB_PDP_DIR/pdp.env"
        if [ "${ENABLE_OPA:-0}" = "1" ] || [ -n "${PDP_URL_FLAG:-}" ]; then
            PDP_URL="${PDP_URL_FLAG:-}"
            note "  external PDP: using the options on this command line (bundle's settings ignored)"
        elif [ "$PDP_MODE" = "bundled" ] && [ -f "$RB_PDP_DIR/opa-policy.rego" ]; then
            ENABLE_OPA=1
            OPA_POLICY="$RB_PDP_DIR/opa-policy.rego"
            # The primary's --opa-data caps, unless --opa-data was given here.
            if [ -z "${OPA_DATA:-}" ] && [ -f "$RB_PDP_DIR/opa-data.json" ]; then
                OPA_DATA="$RB_PDP_DIR/opa-data.json"
                note "  external PDP: with the primary's data file"
            fi
            if [ -s "$RB_PDP_DIR/app-policies.json" ]; then
                BUNDLE_APP_POLICIES="$RB_PDP_DIR/app-policies.json"
                note "  external PDP: with the primary's app policies"
            fi
            PDP_URL=""
            note "  external PDP: bundled OPA with the primary's policy"
        elif [ "$PDP_MODE" = "external" ] && [ -n "$PDP_URL" ]; then
            note "  external PDP: the primary's own PDP at $PDP_URL"
            note "  ⚠ make sure this region can reach it (or give --pdp-url for a local one)"
        fi
        PDP_NAMESPACES="${PDP_NAMESPACES_FLAG:-$PDP_NAMESPACES}"
        PDP_FAIL="${PDP_FAIL_FLAG:-$PDP_FAIL}"
    else
        note "  (the bundle carries no external PDP settings)"
    fi
    unset REGION_BUNDLE_PASSPHRASE
fi

# ── Postgres TLS (postgresql.tls) ────────────────────────────────────────────
# Default: enforce on a new database; on an existing one, the previous
# release's settings (off when it had none), so an upgrade never changes how
# a running database is reached. --postgres-tls overrides either.
if [ -z "$PG_TLS_MODE" ]; then
    if [ "$PG_DB_EXISTS" = "0" ]; then
        PG_TLS_MODE=enforce
    elif [ "$(printf '%s' "$PG_TLS_PREV" | python3 -c 'import json,sys; print(bool(json.load(sys.stdin).get("enabled")))' 2>/dev/null)" = "True" ]; then
        PG_TLS_MODE=keep
    else
        PG_TLS_MODE=off
    fi
fi
pg_json_list() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@"; }
case "$PG_TLS_MODE" in
    off)
        if [ "$PG_DB_EXISTS" = "1" ] && [ "$PG_TLS_PREV" != "{}" ] && \
           [ "$(printf '%s' "$PG_TLS_PREV" | python3 -c 'import json,sys; print(bool(json.load(sys.stdin).get("enabled")))')" = "True" ]; then
            warn "Postgres TLS was ON in the previous release; --postgres-tls off turns it OFF."
        fi
        note "Postgres TLS: off" ;;
    keep)
        HELM_VALUES+=( --set-json "postgresql.tls=$PG_TLS_PREV" )
        note "Postgres TLS: as before ($(printf '%s' "$PG_TLS_PREV" | python3 -c 'import json,sys
t = json.load(sys.stdin); h = t.get("hba") or {}
print("clients " + t.get("clientSslMode", "verify-full") + (", enforced" if h.get("managed") and h.get("enforce") else ""))'))" ;;
    prefer|verify|enforce)
        HELM_VALUES+=( --set "postgresql.tls.enabled=true" )
        case "$PG_TLS_MODE" in
            prefer)  HELM_VALUES+=( --set "postgresql.tls.clientSslMode=prefer" ) ;;
            *)       HELM_VALUES+=( --set "postgresql.tls.clientSslMode=verify-full" ) ;;
        esac
        if [ "$PG_TLS_MODE" = "enforce" ]; then
            HELM_VALUES+=( --set "postgresql.tls.hba.managed=true" --set "postgresql.tls.hba.enforce=true" )
        fi
        note "Postgres TLS: $PG_TLS_MODE" ;;
    *)
        echo "ERROR: --postgres-tls must be off, prefer, verify or enforce (got: $PG_TLS_MODE)" >&2
        exit 1 ;;
esac
if [ "$PG_TLS_MODE" != "off" ]; then
    # Not given here: keep the previous release's lists. A dropped SAN would
    # re-issue the certificates without the other region's address.
    for k in extraSANs hba.replicationPeers hba.extraLines; do
        v="$(printf '%s' "$PG_TLS_PREV" | python3 -c 'import json,sys
t = json.load(sys.stdin); k = sys.argv[1].split(".")
for p in k: t = (t or {}).get(p) if isinstance(t, dict) else None
print(json.dumps(t) if t else "")' "$k")"
        [ -n "$v" ] && HELM_VALUES+=( --set-json "postgresql.tls.$k=$v" )
    done
    [ ${#PG_TLS_SANS[@]} -gt 0 ]   && HELM_VALUES+=( --set-json "postgresql.tls.extraSANs=$(pg_json_list "${PG_TLS_SANS[@]}")" )
    [ ${#PG_REPL_PEERS[@]} -gt 0 ] && HELM_VALUES+=( --set-json "postgresql.tls.hba.replicationPeers=$(pg_json_list "${PG_REPL_PEERS[@]}")" )
    [ ${#PG_HBA_LINES[@]} -gt 0 ]  && HELM_VALUES+=( --set-json "postgresql.tls.hba.extraLines=$(pg_json_list "${PG_HBA_LINES[@]}")" )
fi
# A replica region writes to the primary over this TLS and checks its
# certificate: the --replica-of host must be on the certificate the bundle
# carried, or every write fails after the install. Stop here instead.
if [ -n "${REPLICA_OF:-}" ] && [ "$PG_TLS_MODE" != "off" ] && [ "$PG_TLS_MODE" != "prefer" ]; then
    PG_CRT="$(kubectl get secret "${PG_TLS_PLATFORM_SECRET:-mcp-orchestrator-postgres-tls}" -n "$NAMESPACE" \
        -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d 2>/dev/null)"
    if [ -n "$PG_CRT" ] && command -v openssl >/dev/null 2>&1; then
        if [[ "$PRIMARY_HOST" =~ ^[0-9.]+$|: ]]; then PG_CHK=(-checkip "$PRIMARY_HOST"); else PG_CHK=(-checkhost "$PRIMARY_HOST"); fi
        if ! printf '%s\n' "$PG_CRT" | openssl x509 -noout "${PG_CHK[@]}" 2>/dev/null | grep -q "does match"; then
            echo "ERROR: the primary's database certificate does not cover $PRIMARY_HOST (from --replica-of)." >&2
            echo "  Add it on the PRIMARY (install.sh ... --postgres-tls-san $PRIMARY_HOST), export a fresh" >&2
            echo "  region bundle, and run this again. Nothing was installed." >&2
            exit 1
        fi
        note "  the primary's database certificate covers $PRIMARY_HOST"
    fi
fi

# live_opa_policy() and the snapshot are above the teardown: by now helm
# uninstall has deleted the ConfigMap it reads.

# opa_moved_blocks LIVE NEW REST [app-policy sources...]
# Prints the apps whose Czarter block is in LIVE, not in NEW, and has its own app policy in one of
# the sources (files or folders of ConfigMaps labelled magertron.io/czarter). Writes LIVE minus
# those blocks to REST, so the drop check only sees what would really be lost.
opa_moved_blocks() {
    python3 - "$@" <<'PY'
import pathlib, re, sys
live, new, rest, *srcs = sys.argv[1:]
L, N = pathlib.Path(live).read_text(), pathlib.Path(new).read_text()
apps = set()
for s in filter(None, srcs):
    p = pathlib.Path(s)
    for f in ([p] if p.is_file() else sorted(p.glob("*.y*ml")) + sorted(p.glob("*.json")) if p.is_dir() else []):
        apps |= set(re.findall(r'magertron\.io/czarter"?\s*:\s*"?([a-z0-9][a-z0-9-]*)', f.read_text(errors="replace")))
def blocks(text, name):
    out = [m for m in re.finditer(rf"^# BEGIN czarter {re.escape(name)}[ \t]*\n.*?^# END czarter {re.escape(name)}[ \t]*\n?", text, re.S | re.M)]
    out += [m for m in re.finditer(rf"^# Generated by Czarter from '{re.escape(name)}'\..*?(?=^# Generated by Czarter from '|^# BEGIN czarter |\Z)", text, re.S | re.M)
            if not any(b.start() <= m.start() < b.end() for b in out)]
    return out
moved = []
for name in sorted(apps):
    if blocks(L, name) and not blocks(N, name):
        moved.append(name)
        for m in sorted(blocks(L, name), key=lambda m: -m.start()):
            L = L[:m.start()] + L[m.end():]
pathlib.Path(rest).write_text(L)
print(", ".join(moved))
PY
}

# ── Bundled Presidio (--enable-presidio) ─────────────────────────────────────
# ⚠ Like --enable-opa: an upgrade without the flag removes a chart-installed
# Presidio (a console-deployed one is not the chart's and stays).
if [ "${ENABLE_PRESIDIO:-0}" = "1" ]; then
    HELM_VALUES+=( --set "presidio.enabled=true" )
    note "Bundled Presidio: PII detection for names, places and ID numbers (~2 GB memory)"
fi

# ── Bundled Keycloak (--enable-keycloak, Agent IdP 2026-11-29) ───────────────
# A sign-in for people on installs with no IdP: trials and demos. ⚠ Like --enable-presidio: an
# upgrade without the flag removes it (its Secret and volume are kept, so turning it back on
# loses no one).
if [ "${ENABLE_KEYCLOAK:-0}" = "1" ]; then
    if [ -z "${KEYCLOAK_URL:-}" ]; then
        echo "ERROR: --enable-keycloak needs --keycloak-url <url>: where people's browsers reach it" >&2
        echo "       (e.g. https://id.example.com, or http://<node-ip>:${KEYCLOAK_NODE_PORT:-30880})." >&2
        exit 1
    fi
    if ! KEYCLOAK_URL=$(validate_public_url "$KEYCLOAK_URL"); then
        echo "ERROR: invalid --keycloak-url." >&2
        exit 1
    fi
    HELM_VALUES+=( --set "keycloak.enabled=true" --set-string "keycloak.publicUrl=$KEYCLOAK_URL" )
    [ -n "${KEYCLOAK_NODE_PORT:-}" ] && HELM_VALUES+=( --set "keycloak.nodePort=$KEYCLOAK_NODE_PORT" )
    [ -n "${KEYCLOAK_DEMO_USER:-}" ] && HELM_VALUES+=( --set-string "keycloak.demoUser.username=$KEYCLOAK_DEMO_USER" )
    note "Bundled Keycloak at $KEYCLOAK_URL (realm magertron)"
fi

# ── External PDP (--enable-opa / --opa-policy / --pdp-url) ───────────────────
# Maps to opa.* and orchestrator.pdp.* in the chart. No flag = PDP off.
if [ -n "${PDP_FAIL:-}" ] && [ "$PDP_FAIL" != "open" ] && [ "$PDP_FAIL" != "closed" ]; then
    echo "ERROR: --pdp-fail must be 'open' or 'closed'. Got: $PDP_FAIL" >&2
    exit 1
fi
if [ -n "${PDP_URL:-}" ]; then
    HELM_VALUES+=( --set-string "orchestrator.pdp.url=$PDP_URL" )
    note "External PDP: $PDP_URL"
    if [ "${ENABLE_OPA:-0}" = "1" ]; then
        note "  (--pdp-url given — the bundled OPA is NOT deployed)"
        ENABLE_OPA=0
    fi
fi
if [ "${ENABLE_OPA:-0}" = "1" ]; then
    HELM_VALUES+=( --set "opa.enabled=true" )
    if [ -n "${OPA_POLICY:-}" ]; then
        if [ ! -f "$OPA_POLICY" ]; then
            echo "ERROR: --opa-policy file not found: $OPA_POLICY" >&2
            exit 1
        fi
        HELM_VALUES+=( --set-file "opa.policy=$OPA_POLICY" )
        note "Bundled OPA with policy $OPA_POLICY"
        # Warn when the new file drops lines of the policy that is live now.
        LIVE_OPA_POLICY="$OPA_POLICY_SNAPSHOT"
        if [ -s "$LIVE_OPA_POLICY" ]; then
            # Czarter blocks whose app now has its own policy moved; they are not dropped rules.
            OPA_LIVE_REST="$(mktemp)"
            OPA_MOVED="$(opa_moved_blocks "$LIVE_OPA_POLICY" "$OPA_POLICY" "$OPA_LIVE_REST" \
                "${APP_POLICIES_SNAPSHOT:-}" "${BUNDLE_APP_POLICIES:-}" "${APP_POLICIES:-}" || true)"
            [ -n "$OPA_MOVED" ] && note "  App blocks moved to their own policies: $OPA_MOVED"
            OPA_DROPPED="$( (diff -B "$OPA_LIVE_REST" "$OPA_POLICY" || true) | grep -c '^< ' || true)"
            if [ "${OPA_DROPPED:-0}" -gt 0 ]; then
                note "  ⚠ $OPA_POLICY drops $OPA_DROPPED line(s) of the policy live now:"
                (diff -B "$OPA_LIVE_REST" "$OPA_POLICY" || true) | grep '^< ' | head -15 | sed 's/^/      /' || true
                note "  (fine if intended; otherwise stop and pass the current file)"
            fi
        fi
    else
        # ⚠ An upgrade with no --opa-policy keeps the live policy; only a
        # fresh install gets the starter allow-all.
        LIVE_OPA_POLICY="$OPA_POLICY_SNAPSHOT"
        if [ -s "$LIVE_OPA_POLICY" ]; then
            HELM_VALUES+=( --set-file "opa.policy=$LIVE_OPA_POLICY" )
            note "Bundled OPA: keeping the policy live now ($(wc -l < "$LIVE_OPA_POLICY" | tr -d ' ') lines; --opa-policy replaces it)"
        else
            note "Bundled OPA with the starter allow-all policy (add rules with --opa-policy)"
        fi
    fi
    if [ -n "${OPA_DATA:-}" ]; then
        if [ ! -f "$OPA_DATA" ]; then
            echo "ERROR: --opa-data file not found: $OPA_DATA" >&2
            exit 1
        fi
        # A malformed file would leave OPA crash-looping and every in-scope call
        # failing closed. Check it here when a JSON checker is available.
        if command -v python3 >/dev/null 2>&1; then
            if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$OPA_DATA" 2>/dev/null; then
                echo "ERROR: --opa-data is not valid JSON: $OPA_DATA" >&2
                exit 1
            fi
        elif command -v jq >/dev/null 2>&1; then
            if ! jq empty "$OPA_DATA" >/dev/null 2>&1; then
                echo "ERROR: --opa-data is not valid JSON: $OPA_DATA" >&2
                exit 1
            fi
        fi
        HELM_VALUES+=( --set-file "opa.data=$OPA_DATA" )
        note "  with data $OPA_DATA (data.<key> in the policy)"
    fi
fi

# ── Czartup(TM) at /czartup/ (--enable-czartup) ─────────────────────────────
# ⚠ Like --enable-opa: an upgrade without the flag turns it off. Its volume (the
# Czarters and run logs) is a PVC and is kept, so turning it back on loses nothing.
if [ "${ENABLE_CZARTUP:-0}" = "1" ]; then
    HELM_VALUES+=( --set "czartup.enabled=true" )
    if [ -n "${CZARTUP_VAULT:-}" ]; then
        HELM_VALUES+=( --set-string "czartup.vault.addr=$CZARTUP_VAULT" )
        if [ -n "${CZARTUP_VAULT_CA:-}" ]; then
            HELM_VALUES+=( --set-string "czartup.vault.caConfigMap=$CZARTUP_VAULT_CA" )
            kubectl get configmap "$CZARTUP_VAULT_CA" -n "$NAMESPACE" >/dev/null 2>&1 || \
                note "  ⚠ ConfigMap $CZARTUP_VAULT_CA not found in $NAMESPACE - create it from Vault's CA: kubectl create configmap $CZARTUP_VAULT_CA -n $NAMESPACE --from-file=vault-ca.crt=<Vault CA file>"
        elif [ "${CZARTUP_VAULT_SKIP_VERIFY:-0}" = "1" ]; then
            HELM_VALUES+=( --set "czartup.vault.skipVerify=true" )
        fi
        if [ -n "${CZARTUP_VAULT_K8S_ROLE:-}" ]; then
            HELM_VALUES+=( --set "czartup.vault.kubernetesAuth.enabled=true"
                           --set-string "czartup.vault.kubernetesAuth.role=$CZARTUP_VAULT_K8S_ROLE" )
        else
            HELM_VALUES+=( --set-string "czartup.vault.tokenSecret=czartup-vault" )
        fi
        if [ -z "${CZARTUP_VAULT_K8S_ROLE:-}" ] && ! kubectl get secret czartup-vault -n "$NAMESPACE" >/dev/null 2>&1; then
            note "  ⚠ Secret czartup-vault not found in $NAMESPACE - Czartup cannot read Vault until it exists:"
            note "      kubectl create secret generic czartup-vault -n $NAMESPACE --from-file=token=<file with a Vault token>"
        fi
    fi
    [ -n "${CZARTUP_GITEA:-}" ] && HELM_VALUES+=( --set-string "czartup.gitea.url=$CZARTUP_GITEA" )
    [ -n "${CZARTUP_TAG:-}" ]   && HELM_VALUES+=( --set-string "czartup.image.tag=$CZARTUP_TAG" )
    # The standard demo's MCP servers (chart samples.*), on unless --no-samples.
    [ "${NO_SAMPLES:-0}" = "1" ] && HELM_VALUES+=( --set samples.enabled=false )
    note "Czartup at /czartup/${CZARTUP_VAULT:+ · Vault $CZARTUP_VAULT}${CZARTUP_GITEA:+ · Gitea $CZARTUP_GITEA}${CZARTUP_TAG:+ · image $CZARTUP_TAG}"
fi

# ── OpenTelemetry (off unless --otel-endpoint) ───────────────────────────────
if [ -n "${OTEL_ENDPOINT:-}" ]; then
    # host:port, no scheme: Envoy dials it over gRPC.
    case "$OTEL_ENDPOINT" in
        *://*) echo "ERROR: --otel-endpoint takes host:port without a scheme (got $OTEL_ENDPOINT)" >&2; exit 1 ;;
        *:[0-9]*) ;;
        *) echo "ERROR: --otel-endpoint needs a port, e.g. otel-collector.observability:4317" >&2; exit 1 ;;
    esac
    HELM_VALUES+=( --set "otel.endpoint=$OTEL_ENDPOINT" )
    if [ -n "${OTEL_SAMPLING:-}" ]; then
        case "$OTEL_SAMPLING" in
            ''|*[!0-9]*) echo "ERROR: --otel-sampling is a whole percent, 0-100" >&2; exit 1 ;;
        esac
        if [ "$OTEL_SAMPLING" -gt 100 ]; then
            echo "ERROR: --otel-sampling is a whole percent, 0-100" >&2; exit 1
        fi
        HELM_VALUES+=( --set "otel.samplingPercent=$OTEL_SAMPLING" )
    fi
    note "OpenTelemetry: gateway traces to $OTEL_ENDPOINT (sampling ${OTEL_SAMPLING:-100}%)"
fi
if [ -n "${PDP_URL:-}" ] || [ "${ENABLE_OPA:-0}" = "1" ]; then
    # ⚠ helm splits --set-string on commas: "ns1,ns2" must be sent as "ns1\\,ns2".
    [ -n "${PDP_NAMESPACES:-}" ] && HELM_VALUES+=( --set-string "orchestrator.pdp.namespaces=${PDP_NAMESPACES//,/\\,}" )
    [ -n "${PDP_FAIL:-}" ]       && HELM_VALUES+=( --set-string "orchestrator.pdp.fail=$PDP_FAIL" )
    note "  PDP namespaces: ${PDP_NAMESPACES:-*} · when unreachable: ${PDP_FAIL:-closed}"
fi

# ── --values files: this cluster's own settings, applied on every install ────
# Helm applies -f files first and every --set above after them, so this script's
# options win over a file wherever both set the same value.
for _vf in ${VALUES_FILES[@]+"${VALUES_FILES[@]}"}; do
    HELM_VALUES+=( -f "$_vf" )
    note "Values file: $_vf"
done

# Wrapper function so we can pass it to spinner.
# upgrade --install (2026-12-19): a re-run, or a release the uninstall above left
# behind, is upgraded in place rather than failing with "cannot re-use a name".
# --reset-values: this run's options only, the same as a fresh install.
do_helm_install() {
    helm upgrade --install "$RELEASE_NAME" "${HELM_REPO_NAME}/mcp-orchestrator" \
        --reset-values \
        --timeout "${HELM_TIMEOUT:-10m}" \
        "${HELM_VALUES[@]}" \
        > install.out 2>&1
}

if spinner "Installing chart ${HELM_REPO_NAME}/mcp-orchestrator @ $CHART_VERSION" do_helm_install; then
    info "Output saved to install.out"
else
    err "Helm install failed. Last 20 lines of install.out:"
    tail -20 install.out | sed 's/^/    /' >&2
    exit 1
fi

# ─── Wait for orchestrator rollout ───────────────────────────────────────────
# ⚠ Running out of time is not, by itself, a failed install (2026-12-19): on a
# small box the orchestrators took ~4 minutes on a fresh database, and the old
# 180s limit stopped the install at this step with the platform coming up behind
# it. Now only a real failure stops it: no pods, a crash loop, an image that
# cannot be pulled, or a pod that cannot be scheduled. Otherwise the pods are
# still starting: say so, with the commands to watch them, and carry on. Steps
# after this one cope with a platform that is not ready yet (they warn).
#
# orchestrator_rollout_state <namespace> -> "ok", "starting" or "failed: <why>"
orchestrator_rollout_state() {
    local ns="$1" pods
    pods=$(kubectl get pods -n "$ns" -l app=mcp-orchestrator,component=orchestrator \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.status.conditions[?(@.type=="PodScheduled")].reason}{"\t"}{.status.containerStatuses[*].state.waiting.reason}{" "}{.status.initContainerStatuses[*].state.waiting.reason}{"\n"}{end}' \
        2>/dev/null || true)
    if [ -z "$pods" ]; then
        echo "failed: no orchestrator pods"
        return
    fi
    local bad
    bad=$(printf '%s\n' "$pods" | awk -F'\t' '
        $4 ~ /CrashLoopBackOff|ImagePullBackOff|ErrImagePull|InvalidImageName|CreateContainerConfigError|CreateContainerError/ {
            n = split($4, r, " "); for (i = 1; i <= n; i++) if (r[i] != "") { print $1 " " r[i]; next } }
        $3 == "Unschedulable" { print $1 " Unschedulable" }')
    if [ -n "$bad" ]; then
        echo "failed: $(printf '%s' "$bad" | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
    else
        echo "starting"
    fi
}

section "Waiting for orchestrator rollout"
if ! rollout_progress "$NAMESPACE" "mcp-orchestrator" "$ROLLOUT_TIMEOUT"; then
    ROLLOUT_STATE=$(orchestrator_rollout_state "$NAMESPACE")
    case "$ROLLOUT_STATE" in
        failed:*)
            err "Orchestrator rollout failed: ${ROLLOUT_STATE#failed: }"
            note "Check pod status:"
            info "    kubectl get pods -n $NAMESPACE"
            info "    kubectl describe pod -n $NAMESPACE -l app=mcp-orchestrator"
            info "    kubectl logs -n $NAMESPACE -l app=mcp-orchestrator,component=orchestrator -c orchestrator --tail=50"
            exit 1
            ;;
        *)
            warn "The orchestrator is still starting after ${ROLLOUT_TIMEOUT}s. That is not a failure: on a small box a first start can take several minutes."
            note "Watch it come up (all orchestrator pods READY, no restarts climbing):"
            info "    kubectl get pods -n $NAMESPACE -l app=mcp-orchestrator,component=orchestrator -w"
            info "    kubectl logs -n $NAMESPACE -l app=mcp-orchestrator,component=orchestrator -c orchestrator --tail=50"
            note "The rest of the install carries on now. If it stops before the end, run the same command again: it is safe to re-run."
            ;;
    esac
fi

# ─── App policies (Czartup: one ConfigMap per app) ───────────────────────────
# Not the chart's: kube-mgmt (beside OPA) loads every ConfigMap labelled
# openpolicyagent.org/policy=rego. In order, later wins: the region bundle's,
# then --app-policies, then what was LIVE before teardown (2026-11-18) - so an app
# already on this cluster keeps exactly what Czartup last wrote, and the files only
# add apps it does not have yet (a fresh cluster, DR). A stale copy in ~/apps once
# put back a policy without its approvers. Only ConfigMaps labelled
# magertron.io/czarter are applied, whatever else a file or folder holds.
APP_POLICY_SOURCES=()
[ -n "${BUNDLE_APP_POLICIES:-}" ]   && APP_POLICY_SOURCES+=( "$BUNDLE_APP_POLICIES" )
[ -n "${APP_POLICIES:-}" ]          && APP_POLICY_SOURCES+=( "$APP_POLICIES" )
[ -n "${APP_POLICIES_SNAPSHOT:-}" ] && APP_POLICY_SOURCES+=( "$APP_POLICIES_SNAPSHOT" )
if [ ${#APP_POLICY_SOURCES[@]} -gt 0 ]; then
    section "App policies"
    if [ "${ENABLE_OPA:-0}" != "1" ]; then
        warn "Not applied: the bundled OPA is off (add --enable-opa or --opa-policy)."
        [ -n "${APP_POLICIES_SNAPSHOT:-}" ] && info "    They were saved to $APP_POLICIES_SNAPSHOT"
    else
        for src in "${APP_POLICY_SOURCES[@]}"; do
            # Clean it first (2026-11-18): an export from a cluster carries resourceVersion/uid,
            # and a stale resourceVersion is refused with "Conflict". Keep what the snapshot keeps.
            clean="$(mktemp --suffix=.json)"
            if ! python3 - "$src" > "$clean" 2> app-policies.out <<'APPCLEAN'
import json, pathlib, subprocess, sys
src = pathlib.Path(sys.argv[1])
files = sorted(p for p in src.rglob("*") if p.suffix in (".yaml", ".yml", ".json")) if src.is_dir() else [src]


def docs(p):
    """Every document in a file - PyYAML when it is there, else kubectl reads it (no python3-yaml needed)."""
    try:
        import yaml
        return list(yaml.safe_load_all(p.read_text()))
    except ImportError:
        r = subprocess.run(["kubectl", "create", "--dry-run=client", "-o", "json", "-f", str(p)],
                           capture_output=True, text=True, check=True)
        return [json.loads(r.stdout)]


out = []
for p in files:
    for doc in docs(p):
        if not isinstance(doc, dict):
            continue
        for d in (doc.get("items") or []) if doc.get("kind") == "List" else [doc]:
            md = d.get("metadata") or {}
            if d.get("kind") != "ConfigMap" or "magertron.io/czarter" not in (md.get("labels") or {}):
                continue
            out.append({"apiVersion": "v1", "kind": "ConfigMap",
                        "metadata": {"name": md["name"], "labels": md["labels"]}, "data": d.get("data") or {}})
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": out}))
APPCLEAN
            then
                err "Could not read $src:"
                sed 's/^/    /' app-policies.out >&2
                rm -f "$clean"
                continue
            fi
            if kubectl apply -n "$NAMESPACE" -f "$clean" > app-policies.out 2>&1; then
                ok "$(grep -c . app-policies.out) from $src"
            else
                err "Could not apply $src:"
                sed 's/^/    /' app-policies.out >&2
            fi
            rm -f "$clean"
        done
        info "    kubectl get configmap -n $NAMESPACE -l magertron.io/czarter"
    fi
fi

# ─── Bundled Keycloak: how to connect it (Agent IdP, 2026-11-29) ─────────────
if [ "${ENABLE_KEYCLOAK:-0}" = "1" ]; then
    section "Keycloak"
    if kubectl rollout status -n "$NAMESPACE" deploy/mcp-orchestrator-keycloak --timeout="${ROLLOUT_TIMEOUT}s" >/dev/null 2>&1; then
        ok "Keycloak is up at ${KEYCLOAK_URL}"
    else
        warn "Keycloak is not ready yet (it can take a few minutes on first start)."
        info "    kubectl get pods -n $NAMESPACE -l app=mcp-orchestrator-keycloak"
    fi
    note "Add it in the console: Security -> Identity Providers -> OIDC"
    info "    Issuer         ${KEYCLOAK_URL}/realms/magertron"
    info "    Client ID      magertron-console"
    info "    Client secret  kubectl get secret -n $NAMESPACE mcp-orchestrator-keycloak -o jsonpath='{.data.console-client-secret}' | base64 -d"
    note "Agents sign people in through client magertron-agent (secret: key agent-client-secret)."
    note "Keycloak admin: ${KEYCLOAK_URL}/admin  (user admin, key admin-password in the same Secret)"
fi

# ─── Pin NodePort (only if service-type=nodeport) ────────────────────────────
# The chart picks a random NodePort by default. If the customer asked for a
# specific port (default 30444, the v3 Envoy NodePort), the chart pins it
# in here. Skip for loadbalancer / clusterip.
# NodePort is pinned by the chart itself (envoy-v3-service.yaml reads
# .Values.envoy.v3.nodePort), so there is nothing to patch here. The legacy
# service this used to patch no longer exists.

# ─── Verify orchestrator inventory admin bootstrap ───────────────────────────
# The orchestrator self-mints its own inventory admin bootstrap token at
# startup using MCP_JWT_PRIVATE_KEY. Grep startup logs to confirm. We
# COUNT matching lines rather than displaying them — the raw JSON log
# output is implementation detail customers don't need to read.
section "Verifying orchestrator self-mint"
sleep 3
INV_LOG=$(kubectl logs -n "$NAMESPACE" -l app.kubernetes.io/name=mcp-orchestrator \
    --tail=200 2>/dev/null || true)

# grep -c prints its own 0 when nothing matches (and exits 1): `|| echo 0` would add a second
# "0" and break the number tests below, so failure is just ignored.
SELFMINT_COUNT=$(echo "$INV_LOG" | grep -c "self-minted bootstrap" 2>/dev/null || true)
INVCLIENT_COUNT=$(echo "$INV_LOG" | grep -c "InventoryAdminClient configured" 2>/dev/null || true)
INVCLIENT_FAIL=$(echo "$INV_LOG" | grep -c "inventory client NOT configured" 2>/dev/null || true)
SELFMINT_COUNT=${SELFMINT_COUNT:-0}; INVCLIENT_COUNT=${INVCLIENT_COUNT:-0}; INVCLIENT_FAIL=${INVCLIENT_FAIL:-0}

if [ "$SELFMINT_COUNT" -gt 0 ] && [ "$INVCLIENT_COUNT" -gt 0 ] && [ "$INVCLIENT_FAIL" = "0" ]; then
    ok "Self-mint token issued (${SELFMINT_COUNT} orchestrator pod$([ "$SELFMINT_COUNT" -gt 1 ] && echo s))"
    ok "Inventory admin client configured (${INVCLIENT_COUNT} pod$([ "$INVCLIENT_COUNT" -gt 1 ] && echo s))"
elif [ "$INVCLIENT_FAIL" -gt 0 ]; then
    err "Inventory admin client failed to configure on ${INVCLIENT_FAIL} pod(s)"
    note "Service account creation will not work until this is resolved."
    info "    kubectl logs -n $NAMESPACE -l app.kubernetes.io/name=mcp-orchestrator | grep -i inventory"
elif [ "$SELFMINT_COUNT" = "0" ] && [ "$INVCLIENT_COUNT" = "0" ]; then
    warn "No inventory-admin log lines found yet (pods may still be starting)"
    info "    Re-check after a few seconds:"
    info "    kubectl logs -n $NAMESPACE -l app.kubernetes.io/name=mcp-orchestrator | grep -i bootstrap"
else
    # Partial state — some pods did one thing, not the other.
    warn "Self-mint partial: self-mint=${SELFMINT_COUNT}, client-config=${INVCLIENT_COUNT}"
fi

# ─── Final state ─────────────────────────────────────────────────────────────
section "Final cluster state"
kubectl get pods -n "$NAMESPACE"
echo ""
kubectl get svc -n "$NAMESPACE" mcp-orchestrator-envoy 2>/dev/null || true

# ─── Compute access URL for the user ─────────────────────────────────────────
# Best-effort: figure out how to reach the orchestrator UI/API based on
# service type. NodePort → http://<any-node-ip>:<NODE_PORT>.
# LoadBalancer → look for assigned external IP/hostname.
# ClusterIP → tell user to port-forward.
section "Access"
if [ -n "${API_PUBLIC_URL:-}" ]; then
    echo "  Public URL: ${API_PUBLIC_URL}"
fi
case "$SERVICE_TYPE" in
    nodeport)
        # Pick any node's external or internal IP.
        NODE_IP=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="ExternalIP")].address}{"\n"}{end}' 2>/dev/null | head -1 | awk '{print $1}')
        if [ -z "$NODE_IP" ]; then
            NODE_IP=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null | head -1 | awk '{print $1}')
        fi
        echo "  UI / API: https://${NODE_IP}:${NODE_PORT}"
        echo "  (TLS is self-signed; use -k with curl or accept the cert warning.)"
        ;;
    loadbalancer)
        LB=$(kubectl get svc -n "$NAMESPACE" mcp-orchestrator-envoy -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
        if [ -n "$LB" ]; then
            echo "  UI / API: https://${LB}"
        else
            echo "  LoadBalancer IP/hostname not yet assigned. Check:"
            echo "    kubectl get svc -n $NAMESPACE mcp-orchestrator-envoy"
        fi
        ;;
    clusterip)
        echo "  ClusterIP only. Port-forward to access:"
        echo "    kubectl port-forward -n $NAMESPACE svc/mcp-orchestrator-envoy 8443:443"
        echo "  Then: https://localhost:8443"
        ;;
esac

# ─── Closing summary ────────────────────────────────────────────────────────
echo ""
# Capture access URL into a clean variable for the summary box.
ACCESS_URL="(see above)"
case "$SERVICE_TYPE" in
    nodeport)    [ -n "${NODE_IP:-}" ] && ACCESS_URL="https://${NODE_IP}:${NODE_PORT}" ;;
    loadbalancer) [ -n "${LB:-}" ] && ACCESS_URL="https://${LB}" ;;
    clusterip)   ACCESS_URL="https://localhost:8443 (via port-forward)" ;;
esac
# An install given --api-public-url is reached there (a trial tenant behind the router).
[ -n "${API_PUBLIC_URL:-}" ] && ACCESS_URL="$API_PUBLIC_URL"

if [ "$MODE" = "upgrade" ]; then
    box \
        "${C_GREEN}${C_BOLD}${G_CHECK} Upgrade complete${C_RESET}" \
        "" \
        "  URL                $C_BOLD$ACCESS_URL$C_RESET" \
        "  Data preserved     ${C_GREEN}${G_CHECK}${C_RESET} all PVCs intact" \
        "  JWT keypair        ${C_GREEN}${G_CHECK}${C_RESET} preserved across helm upgrade" \
        "" \
        "  ${C_DIM}Existing user sessions and service-account JWTs${C_RESET}" \
        "  ${C_DIM}continue to work without re-minting.${C_RESET}" \
        "" \
        "  ${C_YELLOW}${C_BOLD}! Two-phase MFA now enforced (admin/operator)${C_RESET}" \
        "    ${C_DIM}This release requires admin/operator accounts to complete an${C_RESET}" \
        "    ${C_DIM}SSO/IdP login (MFA) after their password. Existing admins that${C_RESET}" \
        "    ${C_DIM}previously logged in with password alone will now be redirected${C_RESET}" \
        "    ${C_DIM}to SSO. Ensure SSO is configured AND designate one break-glass${C_RESET}" \
        "    ${C_DIM}account before your next admin login, or you may be locked out.${C_RESET}" \
        "    ${C_DIM}See the Operators Guide -> Two-Phase MFA & Break-Glass Access.${C_RESET}"
else
    box \
        "${C_GREEN}${C_BOLD}${G_CHECK} Installation complete${C_RESET}" \
        "" \
        "  URL                $C_BOLD$ACCESS_URL$C_RESET" \
        "  Username           ${C_BOLD}admin${C_RESET}" \
        "  Password           ${C_DIM}kubectl get secret -n $NAMESPACE \\${C_RESET}" \
        "                     ${C_DIM}  mcp-orchestrator-secrets \\${C_RESET}" \
        "                     ${C_DIM}  -o jsonpath='{.data.MCP_SEED_ADMIN_PASSWORD}' | base64 -d${C_RESET}" \
        "" \
        "  ${C_BOLD}Next steps${C_RESET}" \
        "    ${G_BULLET} Log in and change the admin password" \
        "    ${G_BULLET} Set the admin user's email" \
        "    ${G_BULLET} Configure webhooks for expiry reminders" \
        "    ${G_BULLET} Deploy MCP servers from the UI" \
        "" \
        "  ${C_YELLOW}${C_BOLD}! Two-phase MFA (admin/operator)${C_RESET}" \
        "    ${C_DIM}Admin and operator accounts must complete an SSO/IdP login${C_RESET}" \
        "    ${C_DIM}(which enforces MFA) after their password. If your IdP becomes${C_RESET}" \
        "    ${C_DIM}unreachable, no admin can log in unless a break-glass account is${C_RESET}" \
        "    ${C_DIM}designated. No break-glass account is configured by default.${C_RESET}" \
        "    ${C_DIM}See the Operators Guide -> Two-Phase MFA & Break-Glass Access${C_RESET}" \
        "    ${C_DIM}to configure SSO and designate one break-glass account.${C_RESET}"
fi
echo ""
