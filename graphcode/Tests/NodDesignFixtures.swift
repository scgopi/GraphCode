import Foundation

@testable import graphcode

/// The design's own sample answers, so a rendered picture can be held against its image.
enum NodDesignFixtures {
  private static let longCell = (1...8)
    .map { "Sentence number \($0) says one more thing about the reading column." }
    .joined(separator: " ")

  static let everything = """
    # Chat pane audit
    I compared the pane with your brief. **Reading comes first**, so the answer gets the widest column and \
    *everything else steps back*. The old ~~680 px column~~ is gone. The colours still live in \
    `NodStyle.swift`, and the [protocol notes](PROTOCOL.md) did not change.

    ## Tools I really have
    `bash`, `view`, `edit`, `grep`, `web_fetch` and `graphcode_mailroom`.

    | Capability | Result | Evidence |
    |---|---|---|
    | Read Markdown docs | Works | Read both requested files in this turn |
    | List sibling loops | Works | `graphcode_siblings` returned names and states |
    | Run shell command | Works | Ran exactly `git status --short` once |
    | Open a web page | Not tried | No `web_fetch` request used |

    ```swift
    struct NodGreeting: View {
        var body: some View {
            Text("Hello from Nod")
        }
    }
    ```

    1. **Safe commands run on their own.** Auto asks only when a step is risky.
    2. **A side panel sits beside the chat.**
       - Browser, terminal, diff and side chat
       - Open it with `Option-Command-B`

    ### Fixed and still open
    - [x] Draw tables as tables
    - [x] Keep the line breaks in code
    - [ ] Open a second chat with `Command-D`

    > Unknown event types decode as `unknown` and are skipped by readers, so adding an event never breaks an older app.

    ---

    ## What ships inside the app
    | File | Size (MB) | Where it comes from |
    |---|---|---|
    | `graphcode-nod` | 64 | One compiled file. It needs no Node or Bun on the Mac, so nothing is installed \
    and nothing is looked up on the path. |
    | `claude` | 228 | The Claude Code that the Agent SDK bundles. It keeps the signature from Anthropic. |
    | `copilot-runtime` | 86 | The Copilot SDK runtime, with its native module. |
    | Total | 378 | |

    ### Events the chat listens to
    | Event | Fields | Values | Drawn as | Folds | Needs you |
    |---|---|---|---|---|---|
    | `toolCall` | `turn, callID, tool, title` | Any tool name | A step in the activity line | Yes, when the \
    turn ends | No |
    | `toolResult` | `callID, status, summary, output, durationMs` | running, ok, error | The result of that \
    step | Yes, unless it failed | No |
    | `permissionAsked` | `askID, kind, subject, reason` | shell, network, messageLoop, mcpTool | An approval \
    card | No | Yes |

    ```json
    {"v":1,"seq":1,"at":"2026-10-01T20:00:00Z","type":"sessionStarted","engine":"claude","model":"sonnet","conversationID":"8c1","resumed":false}
    {"v":1,"seq":2,"at":"2026-10-01T20:00:01Z","type":"turnStarted","turn":1,"origin":"user"}
    ```

    This is the only line that sets the width today:

    ```diff
    --- a/NodStyle.swift
    +++ b/NodStyle.swift
    @@ -27,3 +27,3 @@
     
    -  static let columnWidth: CGFloat = 680
    +  static let columnWidth: CGFloat = \(Int(NodTokens.Width.block))
       static let mono = Font.system(size: 11.5, design: .monospaced)
    ```
    """

  static let tables = """
    ### A normal table
    | File | Lines | State | Note |
    |---|---|---|---|
    | NodWorkCards.swift | 565 | Needs work | Tool calls, edits, plans and approvals all live here. Split it \
    before adding the new activity line. |
    | NodComposerView.swift | 529 | Fine | Already has the `@` and `/` menus. |
    | NodChatPaneView.swift | 475 | Needs work | The column width is set here. See [the reading column \
    rule](https://graphcode.app). |
    | NodGraphSlots.swift | 55 | Fine | |

    ### What a cell can hold
    | Content | Example | Rule |
    |---|---|---|
    | Code | `git status --short` | Never breaks inside a short command. |
    | Line break | Browser<br>Terminal | A break in the Markdown is kept. |
    | Bar | `a|b` | A bar in code stays in its cell. |
    | Nothing | | Left blank. |
    | Long cell | Wraps to four lines | \(longCell) |

    ### A long table
    | Event | Drawn in the chat as |
    |---|---|
    \((1...18).map { "| `event\($0)` | Row number \($0) |" }.joined(separator: "\n"))

    ### Tables that arrive damaged

    Browser | B
    Terminal | T
    Diff | D | Shift-Command-D

    | One | Two |
    |---|---|
    | a |
    | b | c | an extra cell |
    """

  static let arrivingTable = """
    ## Tools I really have
    `bash`, `view` and `edit`.

    | Capability | Result | Evidence |
    |---|---|---|
    | Read Markdown docs | Works | Read both requested files in this turn |
    | List sibling loops | Works | `graphcode_siblings` returned names and states |
    | Run shell command | Wor
    """

  static let arrivingCode = """
    It is **nearly done**, and here is the *view*:

    ```swift
    struct NodGreeting: View {
        var body: some View {
            Text("Hello fr
    """
}
