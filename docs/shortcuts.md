---
title: GraphCode Keyboard Shortcuts
description: Every keyboard shortcut and mouse trick in GraphCode — the graph, the terminals, and the tips that depend on which agent is running.
---

# Keyboard shortcuts

Everything here is also in the menu bar — **Loop** and **Terminal** are the two menus
that appear once a loop is open, and macOS draws each key beside its item. This
page is the same information in one place.

Two things in GraphCode are called a workspace, and this page keeps them apart. A
**workspace** is a separate set of projects and loops in a window of its own. A loop's
**terminal workspace** is the tabs and splits inside one loop.

## The graph

| Shortcut | Does |
|---|---|
| ⌘K | Search loops, chats and mail across every open project. ↑/↓ to choose, ⏎ to open |
| ⌘⇧R | Review what needs you — works the attention queue oldest-first, from anywhere |
| ⌥⌘← / ⌥⌘→ | Back / forward through the loops you have opened, in the order you opened them |
| ⌘⇧] / ⌘⇧[ | Next / previous loop, in sidebar order across projects |
| ⌥G | Show or hide the sidebar of a loop: what it does, the loops around it, and the project's mail |
| ⌥⌘F | Search the project's loops and mail in the sidebar |
| ⌘= / ⌘− | Zoom the canvas in / out |
| ⌘0 | Canvas to actual size |
| ⌘9 | Fit the whole graph |
| ⌘O | Open a project folder (from the Welcome window) |
| ⌘, | Settings |

The two pairs answer different questions. ⌘⇧] / ⌘⇧[ walk the sidebar — what sits
*beside* the loop you are on. ⌥⌘← / ⌥⌘→ walk your own trail: open A, then P in another
project, then Q, and Back retraces Q → P → A regardless of where those loops live.
Opening a loop after going back discards the forward trail, the way a browser does.
Quick Chats count as places you have been. The trail survives quitting the app.

## Workspaces

A workspace is a separate set of projects and loops, in a window of its own — for keeping
unrelated lines of work apart. Nothing is shared between them, and each gets its own Dock
tile, so one can sit on a second screen. **File ▸ Workspace** lists them. (For the tabs
and splits *inside* a loop, see [Terminals](#terminals).)

The list is in the order the workspaces were created — Default first, then each one
behind it — and both the numbers and ⌘` walk it. Creating a workspace only ever adds to
the end, so ⌥⌘3 stays the workspace it was yesterday; renaming one leaves it where it
is too.

| Shortcut | Does |
|---|---|
| ⌥⌘1 … ⌥⌘9 | Switch to that workspace. Raises its window, or opens it if it isn't running |
| ⌘` | Next workspace, wrapping round at the end |
| ⌘⇧` | Previous workspace |
| ⌥⌘N | New workspace — name it and it opens straight away |

**Rename Workspace** and **Delete Workspace** are in the same menu. A rename moves the
workspace's folder and everything in it; a delete ends that workspace's terminal sessions,
stops its daemon, and moves its folder to the Trash. Neither is offered for the default
workspace or for the one you are in, and a workspace open in another window has to be
closed first.

## Terminals

A loop's **terminal workspace** is the pane area you get when you open it — real
terminals, in tabs and splits. These act on them:

| Shortcut | Does |
|---|---|
| ⌘T | New tab |
| ⌘W | Close the focused pane; closes its tab if it is the last pane |
| ⌘1 … ⌘9 | Select that tab |
| ⌘→ / ⌘← | Next / previous tab |
| ⌘D | Split the pane right |
| ⌘⇧D | Split the pane down |
| ⌘] / ⌘[ | Focus the next / previous pane of a split |
| ⌘= / ⌘− | Bigger / smaller terminal font (⌘+ works too) |
| ⌘0 | Reset the terminal font size |

In a **Nod** loop these act on chats while you are in one. The Terminal menu names what
each will do, and in a shell they work as above:

| Shortcut | Does |
|---|---|
| ⌘T | New chat in a tab of its own. It starts empty, in the same folder |
| ⌘D | Open the side chat beside the main chat |
| ⌘⇧D | New side chat |
| ⌘W | Close the chat. It is kept, and one at work finishes its answer |

The **+** button of a Nod loop offers both, a new chat and a new terminal.

**Terminal ▸ Close Tab** closes every pane of the tab at once. It has no shortcut: ⌘W
already closes a tab that isn't split.

Canvas zoom and terminal font share keys on purpose: ⌘= acts on whatever is in front
of you — the graph when the canvas has focus, the type when a terminal does.

## Mouse tricks in a session

| Gesture | Does |
|---|---|
| ⌘-click a URL | Opens it in your browser |
| ⌘⇧-click a URL | Same, for sessions whose agent captures the mouse — see below |
| ⇧-drag | Select text when the agent captures the mouse |

Some agents' interfaces take over the mouse for their own use — GitHub Copilot CLI
does; Claude Code doesn't. When one does, an unmodified click belongs to the agent,
and ⇧ is the terminal-standard way to say "this click is for me": **⌘⇧-click** opens a
link, **⇧-drag** selects text. In a Claude Code session, plain ⌘-click and plain drag
already work. This is stock [Ghostty](https://ghostty.org) behavior — GraphCode's
terminals are Ghostty surfaces, so anything that holds there holds here.

---

[← Graph Engineering, simplified](./) · [All releases](https://github.com/scgopi/GraphCode/releases)
