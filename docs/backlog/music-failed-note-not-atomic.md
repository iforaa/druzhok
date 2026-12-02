---
worth: yes
where: apps/druzhok/lib/druzhok/music.ex:940
added: 2026-12-02
---
# a failed song's status change and its bot note are two separate writes

`mark/4` sets the job's status with one `update_all` and writes the `failed` note (`Notes.write`) as a second,
separate statement. A druzhok crash between the two leaves the job `failed` with no note, so the bot never reacts
to the failure. A submit that lands late between them can also leave the note stale. The owner still gets the
direct Telegram message, so only the bot's own reaction is lost.

The fix is probably to run the update and the note in one `Repo.transaction`. `Notes.write` wakes the waiting poll
through a Registry dispatch, so that wake should move after the commit. Deferred in the pay-flow work (druzhok #71); revmux judged it
immaterial at today's volume.
