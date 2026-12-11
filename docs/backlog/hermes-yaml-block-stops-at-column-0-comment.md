---
worth: later
where: apps/druzhok/lib/druzhok/runtime/hermes.ex:838
added: 2026-12-11
---
# put_block can duplicate a key when a block holds a column-0 comment

`yaml_block/5` ends a block at the first line that is not blank and not indented deeper, so a comment at column 0
inside a block (`dashboard:` / `# note` / `  warm_on_start: true`) cuts the block short. `put_block` then does not see
the existing child and writes a second `warm_on_start:` (or any other host-policy key) — duplicate YAML keys, where
the last one wins in Hermes's loader. Shared by every `put_block` caller. Surfaced in the ram-cuts-2 review (druzhok
PR #88); left because treating column-0 comments as block content risks swallowing the next key's comment.

Unknown that settles it: whether any bot config carries that layout. Neither the seed nor Hermes's dumper writes it,
so only a hand edit can.
