---
worth: later
where: hermes-agent/hermes_cli/model_catalog.py:36
added: 2026-11-29
---
# hermes keeps fetching its model catalog from the blocked internet

Bots have no internet, but hermes fetches its model catalog from hermes-agent.nousresearch.com and
raw.githubusercontent.com (both behind Cloudflare). Each try times out after 8 s (`DEFAULT_FETCH_TIMEOUT`).
igorhermes logged it in pairs around turns (`model catalog fetch failed ... timed out`, 204 lines since
2026-11-28), before and after its move into its own netns; the SYNs show as drops in `bot_fwd`/`bot_egress`.

The fix is probably `model_catalog: {enabled: false}` in the config druzhok writes for every bot. What would
settle `worth`: whether the fetch runs on the reply path (adding up to 16-32 s to a turn) or only in the
background; check the timestamps against turn latency in `agent.log`.
