---
worth: later
where: apps/druzhok/lib/druzhok/runtime/hermes.ex:1068
added: 2026-12-11
---
# plugin list sync misreads a quoted entry followed by a comment

`list_items/2` reads `- "platforms/signal"  # off` through `unquote_scalar/1`, which trims quotes only at the ends, so
the name comes out as `platforms/signal"  # off`. `put_plugin_list` then thinks the entry is missing and appends a
second `platforms/signal`. Harmless to Hermes (a duplicate in `plugins.disabled`), but the list grows on every sync.
Surfaced in the memory-diet review (druzhok PR #87).

Unknown that settles it: whether any bot's `plugins.enabled`/`disabled` list carries quoted entries with trailing
comments; Hermes's dumper never writes them.
