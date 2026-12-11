---
worth: later
added: 2026-12-11
---
# models.dev may still be parsed during a bot's reply

Fork PR #24 (1.0.0-2) stopped `custom` providers from loading the models.dev catalog (4.5 MB JSON, ~17 MB parsed) at
gateway start (`hermes_cli/providers.py` `_models_dev_info`). Other callers were not traced through a reply: in the
fork, `agent/models_dev.py` `fetch_models_dev` (~214, ~554) and `providers/__init__.py:~328`. If a turn reaches one
of them, every bot pays the ~17 MB again after its first message.

Unknown that settles it: a trace of one real turn on a gateway-routed custom provider (the memory-diet `measure/who.py`
recipe, with a stub model server since the offline copy has no network). Found during the memory-diet work.
