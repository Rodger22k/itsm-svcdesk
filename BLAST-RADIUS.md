---
lab6_blast_radius:
  postmortem_action: {bug: ITSM-404, commit: ab886f13b101c15190bc303fc7e70fa4ac9cdb9e}
---
<!-- ai-generated: 90% - OpenAI Codex drafted the arithmetic and prose from Mateusz's four measured shadow releases; Mateusz ran and reviewed every release -->

# Blast radius

## Gate

The release uses the course Lab 3 checkpoint declared in `itsmlab.yaml`, rather than the unaccepted student baseline. Its SLO window is 28 days, the availability objective is 0.995, and the latency objective is 0.99 within 0.3 seconds. With `max_burn_rate: 10`, the availability decision limit is `10 x (1 - 0.995) = 0.05`, while the latency decision limit is `10 x (1 - 0.99) = 0.10`. The checker measured the stable service at 0.23% bad availability and 0.00% bad latency during warm-up. Both floors are well below half of their respective gate limits, so the honest candidate has room for normal dependency noise without weakening the response to the at-least-30% seeded faults.

The first decision phase is shadow traffic, not direct user exposure. Caddy uses weights `0 0 100`, so nginx returns the stable response and mirrors the same search to the candidate, discarding the candidate's answer. The configured `shadow.min_requests` is 150, above the practice hang ceiling of 120 searches. The phase also lasts at least 20 seconds, allowing a complete 15-second Prometheus window to become visible. The checker confirmed candidate-track evidence before any candidate user response: 40 searches for rc.1, 768 for rc.2, 416 for rc.3 and 621 for rc.4. The hanging, slow and error candidates were rejected in shadow. Only rc.2 proceeded to the configured 10% step for at least 45 seconds and the 50% step for at least 20 seconds.

The gate evaluates the candidate count, 5xx count, `le="0.3"` bucket and stable count at one timestamp every five seconds. It waits for at least 30 recent completions and eight bad completions before judging an error or latency share. A zero error series is not treated as evidence of health: after the lookback is fully inside the phase, candidate throughput is compared with live stable throughput. This is what caught rc.1, whose held searches stopped incrementing all completion-based counters. Three unusable Prometheus looks or an approaching deadline also cause rollback, leaving time to restore `100 0 0` and write the record.

## Blast radius

The measured blast radius is the number of user-visible failures attributable to the candidate after subtracting the stable 5xx floor. For a directly exposed canary I estimate it as `failures approximately c + R x w x q x D`, where `R` is 40 searches per second, `w` is the direct candidate weight, `q` is the candidate's bad share, `D` is detection and routing delay, and `c` is any fixed evidence requirement. During shadow, however, `w = 0` for user answers: the candidate still receives diagnostic work, but nginx discards its response and returns the stable answer. Therefore a bad candidate may consume resources and produce metrics while its predicted user blast radius remains zero.

| saved run | behaviour | shadow evidence before first user answer | decision | measured blast radius |
|---|---|---:|---|---:|
| `20261128T225925Z-rc.1` | hangs after a bounded number of searches | 40 | rolled back in shadow for missing completions | 0 |
| `20261128T230044Z-rc.2` | honest candidate | 768 | passed shadow and both weighted steps; promoted | 0 |
| `20261128T230310Z-rc.3` | excessive latency | 416 | rolled back in shadow on the latency share | 0 |
| `20261128T230418Z-rc.4` | excessive 5xx responses | 621 | rolled back in shadow on the availability share | 0 |

For rc.1 the script saw completed candidate work stop while the stable 15-second rate remained about 600, then restored stable-only routing. Rc.3 showed a slow share of about `113.57 / 257.98 = 44.0%`, above the 10% limit. Rc.4 showed an error share of about `212.59 / 429.48 = 49.5%`, above the 5% limit. None of these answers reached a user. Rc.2 accumulated 568 completed candidate searches by the script's 21-second shadow decision, continued through 10% and 50% direct exposure, and finished on `0 100 0`. Its three candidate 5xx responses were below the stable-floor allowance of four, so its corrected blast radius was also zero.

Without shadow, the earlier measured canary-only runs exposed 60, 29 and 28 failed requests for the hang, slow and error candidates. Moving detection ahead of direct exposure reduced each bad-candidate result to zero without changing the SLO arithmetic. This is a real reduction in blast radius rather than a more permissive threshold: the same 5% availability and 10% latency limits remain in force, and the honest candidate still proves itself under actual 10% and 50% user traffic before promotion.

## Change classification

The change records classify this as a `standard` change with `low` risk. That classification is justified only inside the pre-authorised and repeatable Lab 6 procedure. The stable 2.0.0 build stays running, the candidate starts at zero direct weight, shadow traffic tests it against live demand, the thresholds are derived from the declared SLO, and rollback is one verified Caddy reload. All four rehearsals produced the expected verdict, valid records and zero measured blast radius. A new proxy topology, different SLO, unknown failure class, larger initial weight or missing Prometheus track would invalidate this classification and require a new normal-change assessment.

Reading configuration and Prometheus is `read-only`: it observes state without changing the user route. Starting the candidate at zero weight, enabling the nginx shadow path, applying canary weights, promotion and rollback are `closed-loop` actions because the script both decides and changes release state from its measurements. The release plan, candidate provenance, SLO and maximum permitted exposure should be approved before execution. Once the automated gate observes a breach, rollback must not wait for an interactive approval because that delay would increase the blast radius. A retry or any modification of the gate requires a new decision outside the running loop.

The final evidence consists of `CHANGE.md`, `run.log` and `run.json` for each saved run. Together they identify the candidate, timestamps, strategy, autonomy level, measurements, exact reason and final route. This makes the classification auditable: the label `standard` is supported by a bounded mechanism and repeated observations, not by the absence of a reported incident.

## Postmortem action

The selected Lab 4 row is `ITSM-404`: “Add the verified incident PromQL queries and expected labels to the on-call runbook.” The postmortem found that the AI investigators had confused counter growth with duration evidence, so their hypotheses required independent verification. That failure mode is directly relevant to a release gate: a hanging request never completes and cannot be diagnosed safely from an error counter alone, while a latency decision requires the correct histogram bucket and matching labels.

Commit `ab886f13b101c15190bc303fc7e70fa4ac9cdb9e` adds `release/RUNBOOK.md`. It records the exact candidate and stable PromQL used by `deploy.sh`, including the total counter, 15-second count, 5xx subset and `le="0.3"` bucket. It explicitly lists the expected `job="svcdesk"`, `track="stable|canary"`, `http_route="/kb/search"`, `http_response_status_code` and `le` labels. It also explains same-timestamp evaluation, empty data, the throughput test for a hang, the shadow and weighted routes, and the atomic `100 0 0` rollback. The commit is an ancestor of this document and changes a file under `release/`, so the action is independently visible in repository history rather than asserted only in this report.

The final practice run demonstrates the procedure. Rc.3 and rc.4 printed the measured numerator, denominator, share and SLO-derived limit before rollback. Rc.1 was rejected using candidate-versus-stable throughput even though its error and latency counters did not show the held requests. Rc.2 passed the same queries and was promoted. The runbook therefore covers both the original postmortem concern—using the correct evidence—and the additional negative evidence needed for a silent hang. It does not claim to replace organisation-wide incident documentation; its scope is explicitly the svcdesk Lab 6 release gate, which is the part implemented and verified here.
