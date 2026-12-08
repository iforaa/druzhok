---
worth: yes
where: .gitignore:37
added: 2026-12-08
---
# the dev fetch-venv symlink shows as untracked

`/.fetch-venv/` matches directories only, so the dev symlink `.fetch-venv` shows as untracked and a broad
`git add` would commit it. Drop the trailing slash.
