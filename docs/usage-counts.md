---
title: GraphCode Usage Counts
description: The six fields GraphCode reports once a day, what it never sends, and how to turn it off.
---

# Usage counts

GraphCode for macOS can send one small anonymous report a day, so that we know how many installs
are in use and which agents they run. It is system metadata only, never your content.

**Not switched on yet.** No released version sends anything. When one does, it shows you a notice
first, and nothing is counted or sent before you have answered it.

## Everything that is sent

| Field | What it is | Example |
|---|---|---|
| `v` | GraphCode's version | `0.1.93` |
| `os` | macOS and its major version | `macos-26` |
| `channel` | `stable` or `beta` | `stable` |
| `firstThisWeek` | Whether this is the install's first report this week | `true` |
| `firstThisMonth` | Whether this is the install's first report this month | `false` |
| `created` | How many loops were created with each agent since the last report | `{"claudeCode": 3}` |

There is no other field. The server refuses a report that has one. Settings shows you the next
report exactly as it would be sent.

## What is never sent, and never read for this

Prompts, transcripts, agent output, code, loop titles, goals, file or project paths, repository
or branch names, usernames, emails, computer names, IP addresses, or any ID for you, your Mac or
your install.

The two "first this week" and "first this month" answers are worked out on your Mac. That is how
we count weekly and monthly installs without an ID.

Every web request reaches a server from an IP address. Cloudflare, which runs the server, handles
that address to carry the request. Our code does not look at it, store it or log it.

## Turning it off

- In the notice, choose **Turn Off**.
- Later, use **Settings › General › Usage counts**.
- Or set the environment variable `GRAPHCODE_USAGE_COUNTS=0`. `DO_NOT_TRACK=1` works too. An app
  opened from the Dock does not see your shell's variables, so set it with
  `launchctl setenv GRAPHCODE_USAGE_COUNTS 0` and open GraphCode again.

Off means off in every workspace. It stops the reports and deletes what was counted but not sent.

## What is kept

A report is added to that day's totals and is not kept itself. The totals are kept without an end
date. They cannot be traced back to an install, so one install's share cannot be looked up or
deleted later.

## What the numbers can and cannot say

- They are installs, not people. One person with two Macs is two installs. Two accounts on one
  Mac are two installs. Several workspaces in one account are one.
- They can be faked. Reports carry no ID and no sign-in, so anyone can send made-up ones.
- They can be too low. When a connection breaks before the server's answer arrives, GraphCode
  does not send that report again, because it might be counted twice.
- Loops that were imported or moved are not counted, and neither are Quick Chats. Nor are the
  workers a composite gets anew when the template it follows has changed. Loops of a project that
  runs on its own Linux host are not counted, and GraphCode for Windows sends nothing.

The code is public:
[the app](https://github.com/scgopi/GraphCode/tree/main/graphcode/Sources/Features/Usage) and
[the server](https://github.com/scgopi/GraphCode/tree/main/Tools/usage-worker).
