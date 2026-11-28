---
lab6_change:
  id: CHG-20261128T230418Z
  candidate: "itsmlab.local/lab6-candidate:fd02c7bd5815"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Restore Caddy weights to stable 100 / canary 0 / shadow 0 in one admin call; stable stays running throughout"
  started: 2026-11-28T23:04:18Z
  finished: 2026-11-28T23:04:35Z
  outcome: rolled-back
  reason: "shadow availability: 212.59260000000003 / 429.48 candidate searches = 0.495 > 0.05"
  actions:
    - {at: 2026-11-28T23:04:18Z, action: "read SLO objectives, gate thresholds and canary plan from deploy.config.yaml", autonomy: read-only}
    - {at: 2026-11-28T23:04:19Z, action: "start svcdesk-canary with candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-28T23:04:19Z, action: "route users through nginx stable proxy and mirror searches to the candidate", autonomy: closed-loop}
    - {at: 2026-11-28T23:04:24Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:04:30Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:04:35Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:04:35Z, action: "set weights 100/0/0 and roll back: shadow availability: 212.59260000000003 / 429.48 candidate searches = 0.495 > 0.05", autonomy: closed-loop}
---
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
5s, and never mistakes an empty 5xx series for a healthy candidate. A low observed throughput relative
to the stable track also fails the step. The route moves from shadow-only or 90/10 to 100/0/0 in one atomic Caddy reload, never
through the all-zero weights; this keeps the stable build online during rollback.

## Evidence for the on-call runbook

The gate's query series are job="svcdesk", track="canary" or track="stable", and
http_route="/kb/search". Its total counter, status-code 5xx subset, and bucket le="0.3"
are the expected labels for checking the verdict in Prometheus. The deployment log prints the measured counts,
bad shares, canary weight and rollback reason for the operator, rather than requiring a diagnosis from /health.
