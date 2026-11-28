<!-- ai-generated: 85% - OpenAI Codex structured the runbook from Mateusz's verified Lab 6 queries and measured shadow releases; Mateusz ran and reviewed the evidence -->

# Svcdesk release-gate runbook

## Purpose and scope

This runbook implements Lab 4 action item `ITSM-404`: “Add the verified incident PromQL queries and expected labels to the on-call runbook.” It is limited to the Lab 6 release stack and its `/kb/search` gate. The stable service remains available throughout a release, nginx mirrors live searches to the candidate before direct exposure, and Caddy changes the stable, canary and shadow weights atomically.

The gate uses the declared Lab 3 checkpoint SLO: availability `0.995` and latency `0.99` within `0.3` seconds. With burn rate `10`, rollback limits are a 5xx share above `0.05` or a slower-than-0.3-second share above `0.10`. These thresholds come from `deploy.config.yaml`; do not change only the queries or only the script.

## Expected metric labels

All queries use the OpenTelemetry HTTP server histogram exported by the course service. Before diagnosing a verdict, confirm these labels:

| Label | Expected value or purpose |
|---|---|
| `job` | `svcdesk` for both release tracks |
| `track` | `stable` or `canary`; never infer the track from `instance` |
| `http_route` | `/kb/search` |
| `http_response_status_code` | HTTP response status; `5..` selects availability failures |
| `le` | histogram boundary; `0.3` is the selected latency threshold |

The relevant metric names are `http_server_request_duration_seconds_count` and `http_server_request_duration_seconds_bucket`. A missing label, different route, or absent `le="0.3"` bucket makes the measurement unsuitable for a release decision.

## Verified PromQL

Candidate completions since container start:

```promql
sum(http_server_request_duration_seconds_count{job="svcdesk",track="canary",http_route="/kb/search"}) or vector(0)
```

Candidate completions in the current 15-second decision window:

```promql
sum(increase(http_server_request_duration_seconds_count{job="svcdesk",track="canary",http_route="/kb/search"}[15s])) or vector(0)
```

Candidate 5xx responses in the same window:

```promql
sum(increase(http_server_request_duration_seconds_count{job="svcdesk",track="canary",http_route="/kb/search",http_response_status_code=~"5.."}[15s])) or vector(0)
```

Candidate responses completed within 0.3 seconds:

```promql
sum(increase(http_server_request_duration_seconds_bucket{job="svcdesk",track="canary",http_route="/kb/search",le="0.3"}[15s])) or vector(0)
```

Stable completions used as the live throughput reference:

```promql
sum(increase(http_server_request_duration_seconds_count{job="svcdesk",track="stable",http_route="/kb/search"}[15s])) or vector(0)
```

Evaluate all values at the same timestamp. The slow count is `candidate completions - candidate le="0.3" completions`. The script waits for at least 30 recent completions and eight bad completions before testing an error or latency share, which prevents isolated dependency noise from deciding a release.

## Empty data and a hanging candidate

Zero or missing bad-event data is not proof that the candidate is healthy. A hanging request does not finish and therefore does not increment the error, latency or total counters. After the 15-second window is fully inside the phase, compare the candidate completion rate with the stable rate. During shadow they should be comparable because every live search is mirrored. During a weighted canary step, scale the expected rate by `canary weight / stable weight`. A materially lower candidate rate while stable traffic is live is a rollback signal.

The shadow phase must observe more than 120 candidate searches before an honest candidate may reach users. This exceeds the practice hang ceiling. The final verified runs observed 40 searches before detecting the hang, while the honest, slow and error candidates accumulated sufficient shadow evidence for an explicit decision; no bad candidate answered a user request.

## Operator procedure

1. Confirm that Prometheus scrapes both `track="stable"` and `track="canary"` targets and that the `le="0.3"` bucket exists.
2. Start the candidate only at Caddy weights `100 0 0` (stable, canary, shadow).
3. Switch to `0 0 100`: users receive the stable response through nginx while the candidate receives mirrored searches whose answers are discarded.
4. Review the five queries above at one evaluation timestamp. Roll back on excessive 5xx, excessive slow responses, missing candidate throughput, three unusable measurements, or the release deadline.
5. Only after the shadow phase passes, continue through the configured `90 10 0` and `50 50 0` canary steps.
6. Promote with `0 100 0`. On any failure restore `100 0 0`; never load all-zero weights because Caddy 2.11.4 then stops answering.
7. Preserve `CHANGE.md`, `run.log` and `run.json`. The log must contain the observed counts, shares, route weight and exact reason for promotion or rollback.

## Evidence from the practice release

The final saved practice set produced the expected four outcomes. The hanging, slow and error candidates were rolled back during shadow with blast radius zero. The honest candidate passed shadow, then the 10% and 50% weighted steps, and was promoted with blast radius zero. The checker also confirmed a valid change record for every run and at least 20 canary-track searches before any candidate could answer a user.
