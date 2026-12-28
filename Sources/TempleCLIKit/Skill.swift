/// What `temple skill` prints: how an agent uses this command line, as an
/// agent skill file (its header first), so the output can be read as it is or
/// saved as `SKILL.md`. Kept here, with the command it describes, so that it
/// is always about the version that is installed. `TempleCLITests` parses
/// every `temple` line in it.
public enum Skill {
    public static let text = #"""
    ---
    name: temple
    description: Start, drive and read Claude Code, Codex and Antigravity sessions in Temple's tabs from the command line, on this Mac or a host. Use to hand work to another agent in a session a person can see and step into, run several agents in parallel, follow up with one, check what an open session is doing, or find a past session.
    ---

    # Temple

    Temple is a Mac app that runs coding agents in tabs. `temple` works with its open sessions, and finds past ones. It needs Temple on this Mac, and starts it when a command needs it running.

    ## Give work to an agent and get its answer

    ```bash
    h=$(temple sessions new ~/repo --cli codex --background --prompt "Fix the failing test" --json | jq -er .handle) || exit
    until r=$(temple sessions wait "$h" --timeout 1800 --json); [ $? -ne 3 ]; do :; done   # 3 = timed out
    case $(jq -r '.reason // "error"' <<<"$r") in
      stopped) jq -r '.messages[].text' <<<"$r" ;;    # its reply; follow up with send, then wait again
      blocked) temple sessions read "$h" --screen ;;  # it asks something: tell the person, leave the tab open
      *)       echo "$r" ;;                           # failed, exited, closed, or a refusal (.error.reason)
    esac
    temple sessions close "$h"                        # when done; refused while it works
    ```

    - `--cli` is `claude`, `codex` or `antigravity`. `--host NAME` starts it on another machine set up in Temple, in that machine's folder.
    - `--background` leaves the person where they are. `--name TEXT` names the session.
    - Long messages: `new --prompt-file PATH`, `send ID --file PATH`, or standard input for `send`.
    - The handle (`t-...`) names the tab while it is open. To come back later, keep the session's id (`get`), and use it with `--host` if it is on another machine.
    - Several agents: `wait H1 H2 H3` returns when the first one answers (`.session.handle` says which); then wait for the others.

    ## See what is there

    ```bash
    temple projects ls                       # projects with open tabs
    temple sessions ls --json                # open sessions, each with its activity: working, stopped, blocked or exited
    temple sessions read ID --limit 5        # its last messages; --screen adds what its terminal shows
    temple history search "rate limit"       # any session, also closed ones
    temple sessions open ID                  # brings its tab to the front, or resumes it
    ```

    ## Know before you use it

    - Wait for each answer before the next `send`: `wait` follows the last message only, and a person typing in the tab makes the last message theirs.
    - `send` is refused while the agent asks something. Only the person can answer that, including whether to trust a new folder.
    - An agent that is working can't be interrupted from here. `close --force` stops it: use it only when that is what the person wants.
    - On another machine, a question or an error is not reported: `wait` times out, and `read --screen` shows it.
    - Exit status: 0 answered, 1 refused or failed (`.error.reason` with `--json`), 2 wrong usage, 3 `wait` timed out.

    Every verb and flag: `temple sessions --help`, `temple projects --help`, `temple history --help`.
    """#
}
