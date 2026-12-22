# ADR-008: Trivy Severity Policy — Option C (Full Scan, All Severities, CRITICAL = Actionable)

**Status:** Accepted
**Date:** 2026-05-07

## Context

Phase B (PR #329, Apr 2026) shipped the trust-strip data pipeline including Trivy scan history.
The pipeline was wired with `vulnerability_severity: CRITICAL` — scanning only CRITICAL findings,
uploading only CRITICAL findings to SARIF, and writing a side-channel file that set only
`counts.critical` from `alert_count`.

Meanwhile, the dashboard detail page (`docs/site/_layouts/container-detail.html`) renders a
**5-cell severity grid** (CRITICAL / HIGH / MEDIUM / LOW / INFO), a design decision established
in ADR-007 (Phase C trust-strip identity) to serve persona Camille (AppSec engineer — primary
persona, screenshots the trust-strip into Confluence to justify org-wide image adoption).

The structural mismatch: the CRITICAL-only pipeline made the 4 non-critical cells permanently
zero. The docs (`docs/site/verify-images.md` and `docs/GITHUB_ACTIONS.md`) stated the
CRITICAL-only policy explicitly, but the UI implied full-severity coverage. Neither the docs nor
the UI told the truth about the other.

## Decision

Adopt **Option C**: scan all severities, upload all severities to SARIF, surface all severities
in the dashboard. CRITICAL remains the primary **actionable** threshold — it gets the strongest visual
emphasis (red ring, `.nonzero` class). HIGH also receives a warning emphasis. MEDIUM,
LOW, and INFO render as advisory context with neutral styling. (Trivy `UNKNOWN` advisories are bucketed
into INFO — Trivy SARIF lacks an UNKNOWN field in the 5-cell grid contract; we keep the grid stable
rather than adding a 6th column for upstream-unclassified entries.)

Blocking semantics are **unchanged**: `continue-on-error: true` on Trivy steps is permanent
policy; no severity level blocks the build or the push. This is not a change to build policy —
it is a change to what evidence the trust-strip surface presents.

Specific changes (PR implementing this ADR):

- `vulnerability_severity` input default changed from `CRITICAL` to `UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL`.
- SARIF generation step wired to the same input (no longer hardcoded to `CRITICAL`).
- Scan-history file format extended: `counts` object (all 5 severities) + `scanned_severities`
  array replace the old `scanned_severity: "CRITICAL"` scalar.
- `helpers/trivy-utils.sh` side-channel merge rewritten as **overlay-not-replace**: the API
  result is the base; side-channel overlays `last_scan` and `counts` (authoritative for
  pipeline-fresh data). Legacy files without `counts` fall back to the `alert_count` → critical
  back-compat path with no migration required.
  **Superseded by `docs/adr/ADR-017-trivy-evidence-channels.md`**, which replaced the overlay with two
  independent observations and a named display source. The legacy `alert_count` → critical path
  survived that change, inside the scan-record channel.

## Consequences

**Positive:**
- The 5-cell severity grid shows real numbers — the Phase B trust-strip investment is fully
  utilised for persona Camille's evidence-led triage workflow.
- Docs, CI configuration, and dashboard UI are now consistent.
- Non-CRITICAL findings become queryable from the dashboard surface, not just via `gh api`.

**Field semantics:**
- `alert_count` in scan-history files now represents total findings across all surfaced
  severities, not the CRITICAL count it represented in the pre-Option-C era. The
  `helpers/trivy-utils.sh` legacy back-compat branch detects pre-Option-C files via the
  absence of the new `counts` field and treats `alert_count` as `counts.critical` (which
  it was, by definition, in that era).

**Negative (accepted trade-offs):**
- GitHub Code Scanning Security tab fills with HIGH/MEDIUM/LOW alerts that are not actionable
  by the maintainer (upstream base-image advisories). Accepted: transparency-first is the
  project's stated brand value.
  **Narrowed on 2026-12-22:** both scan jobs leave out vulnerabilities without a published fix. The
  composite action and `SECURITY.md` already did; the bake job did not, and 6,512 of 9,132 open
  alerts had no fix. GitHub marks those alerts as fixed at the image's next scan, although the
  package is unchanged; an alert opens again once a fix is published.
- SARIF uploads are approximately 30% larger (more rules + results). Accepted: the upload step
  already runs `continue-on-error: true`; size increase has no operational impact on builds.
- Code Scanning indexing lag for non-CRITICAL alerts is longer. **The mitigation described here — a
  timestamp comparison between the side-channel record and the Code Scanning result, with the record
  overlaid whenever the API held no entry — was replaced by
  `docs/adr/ADR-017-trivy-evidence-channels.md`**, which reports the two sources as independent
  observations rather than merging them, makes no comparison between them, and gives the display to a
  successful fetch whether or not it found alerts. Whether a record describes the image currently
  published stays unanswered either way, and is tracked in oorabona/docker-containers#1716.

## Alternatives Rejected

| Option | Reason rejected |
|--------|----------------|
| **A. Docs-aligned CRITICAL-only** — keep pipeline as-is, remove the 4 non-critical cells from the UI | UI becomes deceptive UX: the 5-cell grid is Phase B's trust-strip identity per ADR-007; removing cells discards the design investment and misleads Camille about scan depth. |
| **B. UI-aligned, hide non-zero cells** — keep CRITICAL scan, conditionally render only the CRITICAL cell | Same problem as A: wastes Phase B's pipeline investment in scan data and contradicts the evidence-led brand voice ("no marketing fluff → show what was scanned"). |

## References

- `docs/adr/ADR-007-phase-c-redesign.md` — trust-strip identity, persona Camille, Phase B pipeline
- `helpers/trivy-utils.sh` — Trivy summary and evidence-channel helpers
- `.github/actions/build-container/action.yaml` — `vulnerability_severity` input, scan-history writer
- `docs/site/verify-images.md` — public-facing severity policy documentation
