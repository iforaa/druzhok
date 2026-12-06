---
worth: yes
where: apps/druzhok/lib/druzhok/host/systemd.ex:397
added: 2026-12-06
---
# druzhok-ctl calls from Host.Systemd have no timeout

`ctl/2` runs `System.cmd` with no timeout. A hung `druzhok-ctl disk` stalls `Druzhok.StorageReservations`, the one
GenServer every bot's file reservations go through (bots then fail open after 2 s, so incoming files lose the
guard while it hangs). Other callers block the same way. The size listing and `storage-gc` have their own timeouts;
`disk` does not. Found by the bot storage D1 worker.
