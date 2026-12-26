# Remote daemons, phase 3: features keep working on a host's project

Read `remote-daemons.md` and `remote-daemons-phase2.md` first. Once a host owns a project,
everything a person can do with that project today must still work from the Mac, or be
refused with a clear reason while the host is away. Nothing may fail silently.

## Areas

1. Settings the daemon reads: how a host gets them, and which are the host's own.
2. Followed templates.
3. Summary boards.
4. Import and export of a project or a loop.
5. Attachments and prompt images.
6. More than one workspace on the Mac.
7. "Delete Loops" on a host's project, refused today.
8. App panes: connecting to a host's session must not replace the host's own CLI.

## Rules

- With the flag off and nothing handed over, behaviour and v1 reply bytes stay the same.
- New commands go only to a host that listed the capability for them; an older host is
  refused in words, never sent something it cannot read.
- What a host sends is untrusted: validate sizes, names and paths. Files that travel are
  size limited, checked by hash, and never leave the project's own folder on arrival.
- Secrets in settings never travel. List every setting and say for each: sent, host's own,
  or not relevant.
- The IPC folder is compiled without `Remote` on Windows; wire types there need only
  Foundation. Build the contracts package before opening a pull request.

## Order

First a survey, with file and line, of what each area does today for a host's project and
what breaks, plus the smallest design for each. It is added below and reviewed before any
code. Then one small pull request per area.
