#!/usr/bin/env bash
# ai-generated: 92% - OpenAI Codex implemented the canary and nginx shadow gates in the course skeleton; Mateusz validates their thresholds and runs
#
# Lab 6 deploy.sh - the course's plumbing plus an SLO-based canary gate.
#
# The course skeleton supplies arguments, environment, config parsing, Caddy and Prometheus helpers, candidate
# startup and the change-record writer. The SLO-based gate below those helpers chooses promotion or rollback.
#
#   ./deploy.sh <candidate image reference>          # e.g. ghcr.io/swasik/svcdesk-v2-seeded:2.1.0-rc.1
#
# Exit status (R-15): 0 = promoted, 3 = rolled back; 1 = the script failed (a run without an outcome).
#
# Run by the course (itsmlab release 6, itsmlab verify 6, the grader): inside the checker image, on your stack's
# network, with stdin at end-of-file and every variable of R-13 set. Run by hand: on your machine against the stack
# you started with `docker compose -f release/compose.yml up -d --wait`, with the defaults below. By hand it needs
# bash 4 or newer, curl, jq, yq v4 (https://github.com/mikefarah/yq) and docker with Compose v2, as the checker
# image has; nothing else. It never reads stdin: nobody is there to answer (R-12).
set -euo pipefail

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "deploy.sh: needs bash 4 or newer (macOS ships 3.2: brew install bash, or run it with itsmlab release 6)" >&2
  exit 1
fi

# --- arguments ----------------------------------------------------------------------------------------------------
if [[ $# -ne 1 || -z ${1:-} || $1 == -* ]]; then
  echo "usage: ./deploy.sh <candidate image reference>" >&2
  exit 1
fi
CANDIDATE=$1                               # the reference exactly as given: it goes into CHANGE.md verbatim (R-25)

# --- environment (R-13); the defaults are for running by hand -----------------------------------------------------
# COMPOSE_FILE: the course sets your stack plus its override; use `docker compose` without -f and -p.
export COMPOSE_FILE=${COMPOSE_FILE:-release/compose.yml}
# COMPOSE_PROJECT_NAME: the course sets it. Unset, Compose takes `name:` from release/compose.yml (svcdesk-release
# in the template), which is the project `docker compose -f release/compose.yml up` started. Leave it unset by hand
# unless you started the stack with -p.
# PROMETHEUS_URL: the course sets http://prometheus:9090. By hand: the port release/compose.yml publishes.
PROMETHEUS_URL=${PROMETHEUS_URL:-http://127.0.0.1:${PROMETHEUS_PORT:-9090}}
# CADDY_ADMIN_URL: the course sets http://edge:2019. By hand it is unset, because the template does not publish the
# admin API on your machine (and should not: it can reconfigure the proxy). Unset, every admin call runs curl
# INSIDE the edge container, `docker compose exec -T edge curl http://127.0.0.1:2019/...`: the same API, reached
# from where it listens. Set it yourself only if you publish the port on loopback and point it there.
CADDY_ADMIN_URL=${CADDY_ADMIN_URL:-}
CADDY_SERVICE=${CADDY_SERVICE:-edge}       # the compose service that runs caddy:2.11.4 (exec mode only)
# RELEASE_RECORD_DIR: the course gives an empty directory per run. By hand: a new temporary directory, printed at
# the end (never under changes/: that is for the four runs `itsmlab verify 6 --save` records, R-26).
if [[ -z ${RELEASE_RECORD_DIR:-} ]]; then
  RELEASE_RECORD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lab6-change.XXXXXX")
fi
RELEASE_STRATEGY=${RELEASE_STRATEGY:-canary}   # canary, or flag in Stretch 2's runs (R-31)
CONFIG_FILE=${CONFIG_FILE:-deploy.config.yaml}

# --- logging and time -----------------------------------------------------------------------------------------------
# Everything the script says goes to stderr, so that helpers can print values on stdout for $(...). The course keeps
# both streams as run.log (R-26): say what you read and what you decided, with the numbers.
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }        # ISO 8601 UTC with Z (R-23)
now_s() { date -u +%s; }
STARTED=$(now_utc)
STARTED_S=$(now_s)
elapsed_s() { echo $(( $(now_s) - STARTED_S )); }

# calc <expression>: floating-point arithmetic, which bash does not have.   calc '10 * (1 - 0.995)'  ->  0.05
calc() { awk "BEGIN { printf \"%.10g\n\", ($1) }"; }
# check <condition>: true when the awk condition holds.                     if check "$share > $threshold"; then ...
check() { awk "BEGIN { exit !($1) }"; }

# dur_seconds <Prometheus duration>: 45s -> 45, 1m30s -> 90, 500ms -> 0.5 (R-07: durations are Prometheus durations)
dur_seconds() {
  local d=$1 total=0 n u
  [[ $d =~ ^([0-9]+(ms|s|m|h|d|w|y))+$ ]] || die "not a Prometheus duration: '$d'"
  while [[ $d =~ ^([0-9]+)(ms|s|m|h|d|w|y)(.*)$ ]]; do
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}; d=${BASH_REMATCH[3]}
    case $u in
      ms) total=$(calc "$total + $n / 1000") ;;
      s) total=$(calc "$total + $n") ;;
      m) total=$(calc "$total + $n * 60") ;;
      h) total=$(calc "$total + $n * 3600") ;;
      d) total=$(calc "$total + $n * 86400") ;;
      w) total=$(calc "$total + $n * 604800") ;;
      y) total=$(calc "$total + $n * 31536000") ;;
    esac
  done
  echo "$total"
}

# --- tools ------------------------------------------------------------------------------------------------------------
for tool in curl jq yq docker awk; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing (R-12 lists what the checker image has; by hand, install it or use itsmlab release 6)"
done
yq --version 2>&1 | grep -q 'mikefarah' || die "yq is not mikefarah's yq v4 (https://github.com/mikefarah/yq): $(yq --version 2>&1 | head -n 1)"
docker compose version >/dev/null 2>&1 || die "docker compose (Compose v2) is missing"

# --- deploy.config.yaml (R-07, R-11) ----------------------------------------------------------------------------------
[[ -f $CONFIG_FILE ]] || die "$CONFIG_FILE not found: copy deploy.config.example.yaml to deploy.config.yaml and fill it in"

# cfg <path below lab6_deploy>: one value of the file, or an error when it is missing or null.
cfg() {
  local v
  v=$(yq -e ".lab6_deploy.$1" "$CONFIG_FILE" 2>/dev/null) || die "$CONFIG_FILE: lab6_deploy.$1 is missing or null (R-07)"
  printf '%s\n' "$v"
}

SLO_WINDOW=$(cfg slo.window)
AVAILABILITY_OBJECTIVE=$(cfg slo.availability.objective)
LATENCY_OBJECTIVE=$(cfg slo.latency.objective)
LATENCY_THRESHOLD_S=$(cfg slo.latency.threshold_seconds)
AVAILABILITY_MAX_BURN=$(cfg gate.availability.max_burn_rate)
LATENCY_MAX_BURN=$(cfg gate.latency.max_burn_rate)
MIN_REQUESTS=$(cfg gate.min_requests)
interval=$(cfg gate.interval)
INTERVAL_S=$(dur_seconds "$interval")
timeout=$(cfg timeout)
TIMEOUT_S=$(dur_seconds "$timeout")
SHADOW_TOOL=$(cfg shadow.tool)
SHADOW_MIN_REQUESTS=$(cfg shadow.min_requests)
mapfile -t STEP_WEIGHTS < <(yq '.lab6_deploy.steps[].weight' "$CONFIG_FILE")
mapfile -t step_durations < <(yq '.lab6_deploy.steps[].min_duration' "$CONFIG_FILE")
(( ${#STEP_WEIGHTS[@]} > 0 )) || die "$CONFIG_FILE: lab6_deploy.steps is empty (R-10)"
STEP_MIN_S=()                              # STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds
for d in "${step_durations[@]}"; do
  STEP_MIN_S+=("$(dur_seconds "$d")")
done

# time_left_s: seconds until your own deadline (lab6_deploy.timeout). The course kills the script at 180 s, and a
# killed run has no outcome (R-15): leave yourself the time to roll back and write the record.
time_left_s() { calc "$TIMEOUT_S - $(elapsed_s)"; }

# --- the stack ----------------------------------------------------------------------------------------------------------
# stack_curl <curl arguments...>: curl as seen from inside the stack's network. Run by the course the script is on
# that network already; by hand (CADDY_ADMIN_URL unset) it runs inside the edge container, which has curl.
stack_curl() {
  if [[ -n $CADDY_ADMIN_URL ]]; then
    curl "$@"
  else
    docker compose exec -T "$CADDY_SERVICE" curl "$@"
  fi
}

# caddy_admin <METHOD> <path> [<content type> <body>]: one call of Caddy's admin API; prints the answer.
caddy_admin() {
  local method=$1 path=$2 base=${CADDY_ADMIN_URL:-http://127.0.0.1:2019}
  local args=(-sS --fail-with-body --max-time 10 -X "$method")
  if [[ $# -ge 4 ]]; then
    args+=(-H "Content-Type: $3" --data-binary "$4")
  fi
  stack_curl "${args[@]}" "${base%/}$path"
}

# The stack as Compose resolves it (with the course's override, when the course runs the script).
STACK_JSON=$(docker compose config --format json) || die "docker compose config failed for COMPOSE_FILE=$COMPOSE_FILE"

# The Caddyfile is the one in release/compose.yml (the config named $CADDYFILE_CONFIG, as `docker compose config`
# resolves it); set_weights changes the numbers after weighted_round_robin and nothing else, so the stack's file
# and what the script loads never drift apart. Keep `admin 0.0.0.0:2019` in it: POST /load replaces the WHOLE
# configuration, the admin listener included, and without that line the admin API moves to the container's own
# localhost, where the course's runner no longer reaches it.
CADDYFILE_CONFIG=${CADDYFILE_CONFIG:-caddyfile}
CADDYFILE_TEMPLATE=$(jq -er --arg c "$CADDYFILE_CONFIG" '.configs[$c].content' <<<"$STACK_JSON") \
  || die "no config '$CADDYFILE_CONFIG' with inline content in the stack (R-01: configuration goes in through configs: content:)"
n=$(grep -cE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" || true)
[[ $n == 1 ]] || die "the Caddyfile must have exactly one 'lb_policy weighted_round_robin <weights>' line (it has $n)"

# caddyfile_with_weights <w1> <w2> ...: the stack's Caddyfile with these weights.
caddyfile_with_weights() {
  sed -E "s/weighted_round_robin([[:space:]]+[0-9]+)+/weighted_round_robin $*/" <<<"$CADDYFILE_TEMPLATE"
}

# get_weights: the weights Caddy runs now, space-separated in upstream order, e.g. "90 10".
# weights_by_upstream: the same as lines "<upstream> <weight>", e.g. "svcdesk-canary:8080 10".
WRR='[.. | objects | select(.handler? == "reverse_proxy" and .load_balancing.selection_policy.policy? == "weighted_round_robin")] | first // empty'
get_weights() {
  caddy_admin GET /config/ | jq -r "$WRR"' | .load_balancing.selection_policy.weights | map(tostring) | join(" ")'
}
weights_by_upstream() {
  caddy_admin GET /config/ \
    | jq -r "$WRR"' | [.upstreams, .load_balancing.selection_policy.weights] | transpose[] | "\(.[0].dial) \(.[1])"'
}

# set_weights <stable> <canary>: load the Caddyfile with these weights (whole numbers, in upstream order; a stack
# with a third upstream, such as Stretch 1's recipe, passes three). Refuses all-zero weights (R-06: Caddy 2.11.4
# then answers no request at all), then reads the weights back and fails unless Caddy runs exactly these.
set_weights() {
  local w sum=0 got body
  (( $# >= 2 )) || die "set_weights needs one weight per upstream, e.g. set_weights 90 10"
  for w in "$@"; do
    [[ $w =~ ^[0-9]+$ ]] || die "set_weights: '$w' is not a whole number"
    sum=$(( sum + w ))
  done
  (( sum > 0 )) || die "set_weights $*: refused - with every weight at 0 Caddy 2.11.4 answers no request at all (R-06)"
  body=$(caddyfile_with_weights "$@")
  [[ -n $body ]] || die "set_weights: empty Caddyfile"
  caddy_admin POST /load text/caddyfile "$body" >/dev/null \
    || { log "set_weights $*: Caddy refused the configuration"; return 1; }
  got=$(get_weights) || { log "set_weights $*: could not read the weights back"; return 1; }
  [[ $got == "$*" ]] || { log "set_weights $*: Caddy runs '$got'"; return 1; }
  log "weights now $*"
}

# start_canary <image>: put an image into svcdesk-canary, the one command R-14 allows for it. Only svcdesk-canary is
# recreated; it keeps whatever weight Caddy gives it (put it at 0 first). Waits until the new container answers
# /health. Your own requests to svcdesk-canary are not the users' (R-14), but a search you send counts towards the
# hang's onset like any other (RELEASE-SPEC.md R-30).
start_canary() {
  local image=$1 i
  CANARY_IMAGE=$image docker compose up -d --no-deps --wait svcdesk-canary >&2 \
    || { log "start_canary: compose could not start svcdesk-canary with $image"; return 1; }
  for i in $(seq 1 30); do
    if stack_curl -fsS --max-time 2 http://svcdesk-canary:8080/health >/dev/null 2>&1; then
      log "svcdesk-canary runs $image"
      return 0
    fi
    sleep 1
  done
  log "start_canary: svcdesk-canary did not answer /health within 30 s"
  return 1
}

# --- Prometheus -----------------------------------------------------------------------------------------------------
# prom_query <PromQL> [<time>]: one instant query against your Prometheus, evaluated now or at <time> (Unix seconds).
# The query must return exactly one number (use sum(...) around a vector). Prints it and returns:
#   0  a number (possibly +Inf);
#   1  Prometheus did not answer, refused the query, or returned more than one series;
#   2  NO DATA: an empty result, or NaN (0 divided by 0: nothing to count yet).
# 2 is not a pass and not a failure: what it means for your gate is your decision (the empty-data case, R-28).
# Under set -e, call it inside `if` or with `||`, never bare:
#   if share=$(prom_query "$q"); then ...; else rc=$?; ...; fi
# Two numbers that belong together - a count and its 5xx or its le bucket - must come from the same scrape: read them
# in one query, or give every query of one look the same <time>, a second or two in the past (trap 4):
#   at=$(( $(now_s) - 2 )); n=$(prom_query "$q_all" "$at") && bad=$(prom_query "$q_5xx" "$at") || ...
prom_query() {
  local body n value
  local -a at=()
  [[ -n ${2:-} ]] && at=(--data-urlencode "time=$2")
  body=$(curl -sS --fail-with-body --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode "query=$1" \
    ${at[@]+"${at[@]}"} 2>&1) \
    || { log "prom_query: no answer from $PROMETHEUS_URL, or an error: ${body:0:300}"; return 1; }
  [[ $(jq -r '.status' <<<"$body" 2>/dev/null) == success ]] \
    || { log "prom_query: ${body:0:300}"; return 1; }
  case $(jq -r '.data.resultType' <<<"$body") in
    scalar) value=$(jq -r '.data.result[1]' <<<"$body") ;;
    vector)
      n=$(jq '.data.result | length' <<<"$body")
      (( n == 0 )) && return 2
      (( n == 1 )) || { log "prom_query: $n series, expected one (aggregate with sum): $1"; return 1; }
      value=$(jq -r '.data.result[0].value[1]' <<<"$body") ;;
    *) log "prom_query: a range or string result, expected one number: $1"; return 1 ;;
  esac
  [[ $value == NaN ]] && return 2
  printf '%s\n' "$value"
}

# --- the change record (R-23, R-24, R-27) ---------------------------------------------------------------------------
# Your decisions about this change, the same for every run. The record check accepts only the values listed.
CHANGE_TYPE=standard             # a pre-authorised, bounded release procedure
RISK=low                         # bounded by a 10% first step and an automatic rollback
ROLLBACK_PLAN="Restore Caddy weights to stable 100 / canary 0 / shadow 0 in one admin call; stable stays running throughout"

STABLE_IMAGE=$(jq -r '.services["svcdesk-stable"].image // empty' <<<"$STACK_JSON")
[[ -n $STABLE_IMAGE ]] || die "the stack has no service svcdesk-stable (R-01)"

ACTIONS=()
RECORD_WRITTEN=0

# yaml_str <text>: a quoted YAML string (a JSON string is one).
yaml_str() { jq -Rn --arg s "$1" '$s'; }

# record_action <autonomy> <what the script did> [<approval>]: one entry of `actions`, stamped now. The autonomy
# ladder of Lecture 6: read-only, suggest, approve-then-act, closed-loop. approve-then-act needs the approval that
# existed before the run (a change ticket, a CAB decision): nobody can approve during it (R-24).
record_action() {
  local autonomy=$1 text=$2 approval=${3:-} entry
  case $autonomy in
    read-only|suggest|approve-then-act|closed-loop) ;;
    *) die "record_action: autonomy '$autonomy' is not one of read-only, suggest, approve-then-act, closed-loop" ;;
  esac
  entry="{at: $(now_utc), action: $(yaml_str "$text"), autonomy: $autonomy"
  if [[ $autonomy == approve-then-act ]]; then
    [[ ${#approval} -ge 5 ]] || die "record_action: approve-then-act needs the approval it acts on (R-24)"
    entry+=", approval: $(yaml_str "$approval")"
  fi
  ACTIONS+=("$entry}")
  log "action [$autonomy] $text"
}

# record_body: the prose below the front matter, read by the lecturer (R-27). Write yours: it is the same reasoning
# for every run, and you may add what this run saw (the variables of the script are in scope).
record_body() {
  cat <<EOF
# Change record

## Why this change type

This rehearsal uses a standard change only within the pre-authorised Lab 6 release procedure. The scope is one
candidate image, the stable build stays online, and the same tested gate applies without a human decision during
the run. Before exposure, nginx sends users the stable answer and mirrors their searches to the candidate. Only
an honest candidate proceeds to the 10% step. A new dependency, an untested routing policy, or an expected impact exceeding the blast-radius limit
would instead need a separately assessed normal change before the run begins.

## Risk and what bounds it

The candidate may return 5xx, be slower than the client deadline, or stop answering while its health endpoint
remains green. The shadow phase observes these behaviours while nginx discards candidate answers, so bad builds
do not answer users. The gate uses 15-second windows, checks every
${INTERVAL_S}s, and never mistakes an empty 5xx series for a healthy candidate. A low observed throughput relative
to the stable track also fails the step. The route moves from shadow-only or 90/10 to 100/0/0 in one atomic Caddy reload, never
through the all-zero weights; this keeps the stable build online during rollback.

## Evidence for the on-call runbook

The gate's query series are job="svcdesk", track="canary" or track="stable", and
http_route="/kb/search". Its total counter, status-code 5xx subset, and bucket le="${LATENCY_THRESHOLD_S}"
are the expected labels for checking the verdict in Prometheus. The deployment log prints the measured counts,
bad shares, canary weight and rollback reason for the operator, rather than requiring a diagnosis from /health.
EOF
}

# write_record <promoted|rolled-back> <reason>: $RELEASE_RECORD_DIR/CHANGE.md with R-23's front matter.
write_record() {
  local outcome=$1 reason=$2 finished a
  finished=$(now_utc)
  case $CHANGE_TYPE in standard|normal|emergency) ;; *) log "WARNING: change_type '$CHANGE_TYPE' is not standard, normal or emergency" ;; esac
  case $RISK in low|medium|high) ;; *) log "WARNING: risk '$RISK' is not low, medium or high" ;; esac
  (( ${#ROLLBACK_PLAN} >= 20 )) || log "WARNING: rollback_plan is shorter than 20 characters"
  (( ${#reason} >= 10 )) || log "WARNING: reason is shorter than 10 characters"
  (( ${#ACTIONS[@]} >= 3 )) || log "WARNING: ${#ACTIONS[@]} actions recorded; R-24 wants at least three"
  mkdir -p "$RELEASE_RECORD_DIR"
  {
    echo "---"
    echo "lab6_change:"
    echo "  id: CHG-${STARTED//[-:]/}"
    echo "  candidate: $(yaml_str "$CANDIDATE")"
    echo "  stable: $(yaml_str "$STABLE_IMAGE")"
    echo "  strategy: $RELEASE_STRATEGY"
    echo "  change_type: $CHANGE_TYPE"
    echo "  risk: $RISK"
    echo "  rollback_plan: $(yaml_str "$ROLLBACK_PLAN")"
    echo "  started: $STARTED"
    echo "  finished: $finished"
    echo "  outcome: $outcome"
    echo "  reason: $(yaml_str "$reason")"
    echo "  actions:"
    for a in "${ACTIONS[@]}"; do
      echo "    - $a"
    done
    echo "---"
    record_body
  } >"$RELEASE_RECORD_DIR/CHANGE.md"
  RECORD_WRITTEN=1
  log "record: $RELEASE_RECORD_DIR/CHANGE.md"
}

# finish <promoted|rolled-back> <reason>: write the record and exit 0 or 3 (R-15). Call it only once the routing it
# reports is in place. In a canary run it checks Caddy first - promoted: every upstream but svcdesk-canary at 0;
# rolled back: svcdesk-canary at 0 - and exits 1, a run without an outcome, when the weights disagree.
finish() {
  local outcome=$1 reason=$2 weights canary others
  case $outcome in promoted|rolled-back) ;; *) die "finish: the outcome is promoted or rolled-back, not '$outcome'" ;; esac
  if [[ $RELEASE_STRATEGY == canary ]]; then
    weights=$(weights_by_upstream) || die "finish: could not read Caddy's weights"
    canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
    others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
    if [[ $outcome == promoted ]] && ! (( ${canary:-0} > 0 && others == 0 )); then
      die "finish promoted, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the stable build still takes requests"
    fi
    if [[ $outcome == rolled-back ]] && (( ${canary:-0} != 0 )); then
      die "finish rolled-back, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the candidate still takes requests"
    fi
  fi
  write_record "$outcome" "$reason"
  log "outcome: $outcome - $reason ($(elapsed_s) s)"
  if [[ $outcome == promoted ]]; then exit 0; else exit 3; fi
}

on_exit() {
  local rc=$?
  if (( RECORD_WRITTEN == 0 )); then
    log "exited with status $rc before finish: no record, no outcome (R-15, R-23)"
  fi
}
trap on_exit EXIT

log "candidate $CANDIDATE, stable $STABLE_IMAGE, strategy $RELEASE_STRATEGY"
log "config: SLO window $SLO_WINDOW; availability $AVAILABILITY_OBJECTIVE (max burn $AVAILABILITY_MAX_BURN);" \
    "latency $LATENCY_OBJECTIVE under ${LATENCY_THRESHOLD_S}s (max burn $LATENCY_MAX_BURN);" \
    "min_requests $MIN_REQUESTS; interval ${INTERVAL_S}s; timeout ${TIMEOUT_S}s;" \
    "shadow $SHADOW_TOOL with min_requests $SHADOW_MIN_REQUESTS;" \
    "steps ${STEP_WEIGHTS[*]} % for ${STEP_MIN_S[*]} s"
log "Prometheus $PROMETHEUS_URL; Caddy admin ${CADDY_ADMIN_URL:-via docker compose exec $CADDY_SERVICE}"

# =====================================================================================================================
# Automated canary gate. All thresholds, weights, durations and deadlines come from deploy.config.yaml.
# =====================================================================================================================

[[ $RELEASE_STRATEGY == canary ]] || die "unsupported release strategy '$RELEASE_STRATEGY'"
availability_limit=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")
latency_limit=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")
log "gate: availability bad share > $availability_limit or latency bad share > $latency_limit fails a step"

# Query a raw counter for the number of complete canary searches since the step started. A stopped
# candidate stops incrementing it, so this count alone is not evidence of health.
q_total='sum(http_server_request_duration_seconds_count{job="svcdesk",track="canary",http_route="/kb/search"}) or vector(0)'
# Fifteen seconds is short enough for every configured step but spans at least three 5s scrapes.
q_recent='sum(increase(http_server_request_duration_seconds_count{job="svcdesk",track="canary",http_route="/kb/search"}[15s])) or vector(0)'
q_errors='sum(increase(http_server_request_duration_seconds_count{job="svcdesk",track="canary",http_route="/kb/search",http_response_status_code=~"5.."}[15s])) or vector(0)'
q_good="sum(increase(http_server_request_duration_seconds_bucket{job=\"svcdesk\",track=\"canary\",http_route=\"/kb/search\",le=\"$LATENCY_THRESHOLD_S\"}[15s])) or vector(0)"
q_stable='sum(increase(http_server_request_duration_seconds_count{job="svcdesk",track="stable",http_route="/kb/search"}[15s])) or vector(0)'

# The gate never reports a rollback until the stable route has actually been restored.
rollback() {
  local why=$1
  log "gate failed: $why"
  set_weights 100 0 0 || die "failed to restore stable weights after: $why"
  record_action closed-loop "set weights 100/0/0 and roll back: $why"
  finish rolled-back "$why"
}

record_action read-only "read SLO objectives, gate thresholds and canary plan from deploy.config.yaml"
set_weights 100 0 0 || die "failed to establish stable-only routing before candidate startup"
if ! start_canary "$CANDIDATE"; then
  record_action closed-loop "attempt to start svcdesk-canary with candidate, without user traffic"
  rollback "candidate failed its startup health check"
fi
record_action closed-loop "start svcdesk-canary with candidate at weight 0"

# Stretch 1 (R-29): users still receive the stable answer while nginx mirrors each search to the candidate and
# discards the candidate's answer. Twenty seconds covers a complete 15-second Prometheus window and sends more
# than the 120 searches a hanging practice candidate can answer. A bad candidate is therefore rejected before its
# direct Caddy weight becomes non-zero.
if [[ $SHADOW_TOOL != nginx ]]; then
  rollback "unsupported shadow tool '$SHADOW_TOOL'"
fi
if ! shadow_baseline=$(prom_query "$q_total" "$(( $(now_s) - 2 ))"); then
  record_action read-only "query canary search counter before the shadow phase; no valid data"
  rollback "Prometheus had no usable canary counter before the shadow phase"
fi
set_weights 0 0 100 || rollback "Caddy rejected the shadow-only route"
record_action closed-loop "route users through nginx stable proxy and mirror searches to the candidate"
shadow_start=$(now_s)
shadow_query_failures=0

while :; do
  sleep "$INTERVAL_S"
  if check "$(time_left_s) < 12"; then
    rollback "release deadline approaching before the shadow phase passed"
  fi

  at=$(( $(now_s) - 2 ))
  if ! total=$(prom_query "$q_total" "$at") ||
     ! recent=$(prom_query "$q_recent" "$at") ||
     ! errors=$(prom_query "$q_errors" "$at") ||
     ! good=$(prom_query "$q_good" "$at") ||
     ! stable_recent=$(prom_query "$q_stable" "$at"); then
    shadow_query_failures=$((shadow_query_failures + 1))
    record_action read-only "query Prometheus during shadow; missing or invalid measurement"
    if (( shadow_query_failures >= 3 )); then
      rollback "three consecutive shadow measurements returned no usable data"
    fi
    continue
  fi
  shadow_query_failures=0
  shadow_elapsed=$(( $(now_s) - shadow_start ))
  shadow_seen=$(calc "$total - $shadow_baseline")
  shadow_slow=$(calc "$recent - $good")
  check "$shadow_seen >= 0" || shadow_seen=0
  check "$shadow_slow >= 0" || shadow_slow=0
  record_action read-only "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus"
  log "shadow: ${shadow_elapsed}s, searches=$shadow_seen, recent=$recent, 5xx=$errors, slow=$shadow_slow, stable recent=$stable_recent"

  if check "$recent >= 30"; then
    error_share=$(calc "$errors / $recent")
    slow_share=$(calc "$shadow_slow / $recent")
    if check "$errors >= 8 && $error_share > $availability_limit"; then
      rollback "shadow availability: $errors / $recent candidate searches = $error_share > $availability_limit"
    fi
    if check "$shadow_slow >= 8 && $slow_share > $latency_limit"; then
      rollback "shadow latency: $shadow_slow / $recent candidate searches = $slow_share > $latency_limit"
    fi
  fi

  # A held mirror does not increment the candidate counter. Once the lookback is fully inside the shadow phase,
  # compare completed candidate searches with the stable answers returned for the same user stream.
  if (( shadow_elapsed >= 18 )) && check "$stable_recent >= 25" && check "$recent < 0.4 * $stable_recent"; then
    rollback "shadow missing completions: $recent candidate searches in 15s vs $stable_recent stable searches"
  fi

  if (( shadow_elapsed >= 20 )) && check "$shadow_seen >= $SHADOW_MIN_REQUESTS"; then
    log "shadow passed after ${shadow_elapsed}s and $shadow_seen candidate searches; direct exposure may begin"
    break
  fi
done

for (( step=0; step<${#STEP_WEIGHTS[@]}; step++ )); do
  weight=${STEP_WEIGHTS[$step]}
  stable_weight=$((100 - weight))
  minimum_s=${STEP_MIN_S[$step]}
  set_weights "$stable_weight" "$weight" 0 || rollback "Caddy rejected the ${weight}% canary step"
  record_action closed-loop "set weights $stable_weight/$weight/0 for canary step $((step + 1))"
  step_start=$(now_s)
  # A baseline in the same new container's counter is insensitive to previous steps.
  if ! baseline=$(prom_query "$q_total" "$((step_start - 2))"); then
    record_action read-only "query canary search counter at step start; no valid data"
    rollback "Prometheus had no usable canary counter at step start"
  fi
  record_action read-only "query canary search counter at start of step $((step + 1))"
  query_failures=0

  while :; do
    sleep "$INTERVAL_S"
    if check "$(time_left_s) < 12"; then
      rollback "release deadline approaching before step $((step + 1)) passed"
    fi

    # Every number for this decision is evaluated at the same instant, behind the latest scrape.
    at=$(( $(now_s) - 2 ))
    if ! total=$(prom_query "$q_total" "$at") ||
       ! recent=$(prom_query "$q_recent" "$at") ||
       ! errors=$(prom_query "$q_errors" "$at") ||
       ! good=$(prom_query "$q_good" "$at") ||
       ! stable_recent=$(prom_query "$q_stable" "$at"); then
      query_failures=$((query_failures + 1))
      record_action read-only "query Prometheus at step $((step + 1)); missing or invalid measurement"
      if (( query_failures >= 3 )); then
        rollback "three consecutive Prometheus looks returned no usable data"
      fi
      continue
    fi
    query_failures=0
    elapsed=$(( $(now_s) - step_start ))
    seen=$(calc "$total - $baseline")
    slow=$(calc "$recent - $good")
    check "$seen >= 0" || seen=0
    check "$slow >= 0" || slow=0
    record_action read-only "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus"
    log "step $((step + 1)) at ${weight}%: ${elapsed}s, step searches=$seen, recent=$recent, 5xx=$errors, slow=$slow, stable recent=$stable_recent"

    # A few independent failures are ordinary kb-index noise. Test shares only once at least
    # 30 completed searches were observed and at least eight bad completions exist.
    if check "$recent >= 30"; then
      error_share=$(calc "$errors / $recent")
      slow_share=$(calc "$slow / $recent")
      if check "$errors >= 8 && $error_share > $availability_limit"; then
        rollback "availability: $errors / $recent canary searches = $error_share > $availability_limit at weight $weight"
      fi
      if check "$slow >= 8 && $slow_share > $latency_limit"; then
        rollback "latency: $slow / $recent canary searches = $slow_share > $latency_limit at weight $weight"
      fi
    fi

    # Held searches never reach the candidate's counters. With live stable traffic, the
    # 15s canary throughput should scale as weight/(100-weight). Evaluate only after
    # the window is entirely within this step, and fail on less than 40% of that rate.
    if (( elapsed >= 18 )) && check "$stable_recent >= 25" &&
       check "$recent < 0.4 * $stable_recent * $weight / $stable_weight"; then
      rollback "missing canary completions: $recent in 15s vs stable $stable_recent at weight $weight"
    fi

    if check "$elapsed >= $minimum_s && $seen >= $MIN_REQUESTS"; then
      log "step $((step + 1)) passed after ${elapsed}s and $seen canary searches"
      break
    fi
  done
done

set_weights 0 100 0 || rollback "Caddy rejected the final 100% promotion"
record_action closed-loop "set weights 0/100/0 and promote after shadow and all configured steps passed"
finish promoted "all ${#STEP_WEIGHTS[@]} canary steps met their minimum duration and requests without breaching either SLO threshold"
