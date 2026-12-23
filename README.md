# RST runner scripts

Published copies of the read-only scripts Rural Solutions runs on the Windows PCs it looks after.

- `list.signed` names each script, its SHA-256 and the options it takes. Line 1 is the signature. The list has an end date.
- `scripts/` holds the scripts, with their comments removed.

A PC runs a script only when the list's signature is good and the script matches the list, so a change made here by anyone else is refused. This folder is written by a publish command. Please don't edit it by hand.
