---
lab6_change:
  id: CHG-20261128T230044Z
  candidate: "itsmlab.local/lab6-candidate:e8f1afcffd5c"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Restore Caddy weights to stable 100 / canary 0 / shadow 0 in one admin call; stable stays running throughout"
  started: 2026-11-28T23:00:44Z
  finished: 2026-11-28T23:02:13Z
  outcome: promoted
  reason: "all 2 canary steps met their minimum duration and requests without breaching either SLO threshold"
  actions:
    - {at: 2026-11-28T23:00:44Z, action: "read SLO objectives, gate thresholds and canary plan from deploy.config.yaml", autonomy: read-only}
    - {at: 2026-11-28T23:00:45Z, action: "start svcdesk-canary with candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-28T23:00:45Z, action: "route users through nginx stable proxy and mirror searches to the candidate", autonomy: closed-loop}
    - {at: 2026-11-28T23:00:50Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:00:56Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:01Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:06Z, action: "read shadowed canary searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:06Z, action: "set weights 90/10/0 for canary step 1", autonomy: closed-loop}
    - {at: 2026-11-28T23:01:06Z, action: "query canary search counter at start of step 1", autonomy: read-only}
    - {at: 2026-11-28T23:01:11Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:16Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:22Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:27Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:32Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:37Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:42Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:47Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:53Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:01:53Z, action: "set weights 50/50/0 for canary step 2", autonomy: closed-loop}
    - {at: 2026-11-28T23:01:53Z, action: "query canary search counter at start of step 2", autonomy: read-only}
    - {at: 2026-11-28T23:01:58Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:02:03Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:02:08Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:02:13Z, action: "read canary 15s searches, 5xx, fast bucket and stable searches from Prometheus", autonomy: read-only}
    - {at: 2026-11-28T23:02:13Z, action: "set weights 0/100/0 and promote after shadow and all configured steps passed", autonomy: closed-loop}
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
