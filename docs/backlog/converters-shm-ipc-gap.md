---
worth: yes
where: ops/docs-convert:120
added: 2026-12-08
---
# document and audio converters can leave files in the host's /dev/shm

`ops/docs-convert` and `ops/audio-convert` (line 165) set `PrivateDevices=yes`, which on systemd 255 still
bind-mounts the host's writable `/dev/shm`, and they have no `RemoveIPC=yes`. A hijacked LibreOffice or
ffmpeg can leave files and IPC objects behind on the host. They also lack `SystemCallArchitectures=native`
and the io_uring deny. The fix is the page reader's set (`ops/fetch-extract`, #83-#85):
`InaccessiblePaths=/dev/shm`, `RemoveIPC=yes`, `SystemCallArchitectures=native`,
`SystemCallFilter=~io_uring_setup io_uring_enter io_uring_register`. Test each property on the host with
`systemd-run --wait --collect -p X /bin/true` first: two settings that looked fine on paper failed on 255.
Found by the spec review (revmux round 4) of the fetch sandbox.
