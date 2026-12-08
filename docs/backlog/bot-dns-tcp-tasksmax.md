---
worth: later
where: ops/bot-net/bot-dns.service:25
added: 2026-12-08
---
# seven idle TCP DNS connections block TCP DNS for every bot

`TasksMax=8` caps dnsmasq's per-connection TCP children at about 7, so seven idle TCP connections from bots
block TCP DNS for all of them. Bots resolve over UDP today (answers are small, AAAA is filtered), and
revmux judged it immaterial. Worth fixing only if a bot is seen using TCP DNS, which the `bot_in` counters
would show.
