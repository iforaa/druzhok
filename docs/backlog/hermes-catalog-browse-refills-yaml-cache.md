---
worth: later
added: 2026-12-11
---
# plugin/connector catalog browsing refills the ~14 MB YAML cache until restart

Fork PR #24 clears `hermes_cli/plugin_catalog._YAML_CACHE` (2,971 catalog YAMLs, ~14 MB) when the last startup catalog
pass ends. Two later callers load the catalog outside a pass and leave the cache full until the bot restarts:
`hermes_cli/plugins_cmd_catalog.py` (`catalog_pins` / `catalog_titles` / `catalog_versions` / `catalog_rows_maps`,
~1005-1040, via `load_catalog_live()`) and `tools/connectors/catalog_tool.py:~177` (the connector search tool bots
can call). Fix: wrap them in `catalog_pass()`.

Unknown that settles it: how often bots call connector search. Bots sleep after 5 min idle, which already frees it.
