# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="scanner-guard-automatic-by-source"></a>

- **The scanner guard tells its own rules apart by their actor-set `source`, not by the "Automatic:" note (#3499).** The guard's automatic rules carry a fixed note, "Automatic: scanner 404s", and are created as the `:scanner_guard` system actor, which stamps `IpBlockRule.source` (`:scanner_guard`, added in v1.14.0 for #2810). `source` is `writable? false` and set from the actor, so it can't be typed; the note is just free text any admin can enter. Two places still classified a rule by that note, where an admin could copy the words and be mistaken for the guard:
  - **The rule cap.** `ScannerGuard.at_cap?/1` counted toward `max_auto_rules` every live rule whose note began "Automatic:". An admin's own rule noted "Automatic:" filled a slot and could, at the limit, stop the guard adding a real block. It now counts only rules with `source == :scanner_guard`, so an admin's rule — whatever its note — no longer consumes a cap slot.
  - **The console.** `/editor/ip-blocks` decided a rule was automatic by matching the guard's exact note. It now reads `source`. A scanner-guard rule carries an **Automatic** badge and the explanation that it was added after repeated 404s; an admin's rule with the same note gets neither. A guard rule whose note an admin later edits is still recognised as automatic.
  - **Operator-visible effect.** An admin rule noted "Automatic:" is no longer treated as automatic: it no longer counts against the cap and no longer shows the Automatic badge or explanation. Nothing migrates and the stored rules are unchanged — only how they're classified changed, and `source` has been authoritative since v1.14.0.
- **The `/editor/ip-blocks` console states that an automatic rule's refusals are logged but not alerted.** Next to the explanation, a scanner-guard rule's row now reads "Requests these automatic rules refuse are logged but raise no security alert", so an admin reading the list is not left wondering why a busy automatic block is quiet. This has been the behavior since #2810 ([Watching it](../ip-blocking.md#watching-it)); the line only surfaces it.

<a id="ip-block-refused-source-tag"></a>

- **The IP-block refusal counter is tagged by the matched rule's `source` (#3499).** `kiln_cms.ip_block.refused.count` carried a `surface` tag (`http` / `live` / `gql` / `collab` / `bridge`); it now also carries `source` (`admin` or `scanner_guard`), so a dashboard can tell operator refusals apart from automatic ones. The address is still deliberately neither a tag nor a log field. A dashboard that sums the counter across all tag values is unaffected; one that groups by tags now sees the extra dimension.
