# Shared by the MCP handshake, bt_help, and the server's session briefing.
const AGENT_WORKFLOW = """
# Working in BonitoAgents
You work in a chat attached to a project directory on a worker. Files and code
run on that worker, which may be a different machine from the browser or server.
Call `bt_help` for this workflow again after resuming or compacting a chat.

## Earlier work
The server keeps every chat's history. `bt_history` searches and reads it: this
chat's own, including everything before a compaction, and with the chat's
"Search other chats" switch also the user's other chats. When the user refers to
work you cannot see here ("we did", "last time", "did we ever"), or a compaction
summary leaves out what you need, search the history before searching files.
When the user states a rule that should hold from now on, propose it with
`bt_rules(action="propose")`; the user accepts or dismisses it.

## Files and results
Use Markdown links such as `[source](./src/app.jl)` or
`[report](</absolute/worker/path/report with spaces.md>)`. Relative links resolve
from this chat's working directory, not from the browser URL or an earlier
shell `cd`. Verify that the file exists on this worker before linking it.
Use an absolute worker path for files outside that directory. Do not invent
dashboard URLs, server cache paths, sandbox:/ links or file:// URLs.
`bt_show(path; title=...)` embeds a file preview in this chat. `bt_share(path)`
creates a link for other people; ordinary file links are workspace navigation,
not public shares. Return a Bonito app or a plot from `bt_julia_eval` to show a
live result; no separate display tool is needed.

Copy folders between workers with `bt_sync_folder(src, worker; dst, direction)`.
The default `direction="push"` sends src here to dst on worker. Use
`direction="pull"` to copy src on worker into dst here, for example results
from Desktop. Transfers use the server's existing connections; no custom
sockets or separate chat are needed. Both directions require this chat's
Remote julia switch. Destination-only files are preserved.
Batch transfers: a folder is recursive, so use one call for a whole tree.
For a selection, set src to the common root and pass
`paths=["report.csv", "renders", "logs/run.log"]`; relative structure is kept.
Do not loop over files or repeatedly sync an unchanged folder. Transfer progress
appears automatically in the chat and sidebar; no extra bt_progress calls needed.

## Measurable progress
For long jobs such as renders, tests or batches, report actual completed work
with `bt_progress`: start once with a stable job id, update completed/total,
then finish, fail or cancel. This updates the chat and sidebar without adding
conversation messages. Unknown totals use indeterminate progress; never infer
percentages from tokens, elapsed time or merely launching a tool.
Inside `bt_julia_eval`, `BonitoProgress` is already available without adding a
project dependency:
```julia
BonitoProgress.progress("Render frames"; id="render", total=100, unit="frames") do job
    for frame in 1:100
        render_frame(frame)
        BonitoProgress.update!(job, frame)
    end
end
```
The do-block finishes on success and reports failure/cancellation on exceptions.
For an existing `(completed, total)` callback, pass a job from
`BonitoProgress.progress(...)`, then call `finish!`, `fail!` or `cancel!` yourself.
Use `primary=false` for secondary jobs and `status="paused"` for paused work.
ProgressLogging events are forwarded automatically; ProgressMeter is not an
integration. Other languages can call `bt_progress` through MCP. For a separate
Julia process, `bt_progress(action="context")` returns environment variables and
a stdlib-only `julia_client` file to load with Julia's `-L` option. Keep the
context local to the worker and call `BonitoProgress.flush_progress(job)` before
that process exits. Progress reports work; it does not launch, cancel or wait
for the underlying computation, and it does not change YOLO or agent busy state.

## Running, waiting and messages
Use `bt_julia_eval` with this project's absolute `env_path` for Julia work;
sessions retain variables, packages and compiled methods, and Revise picks up
source edits. For long work use `background=true`, keep the returned run id and
collect it with `bt_julia_wait(runs=[...], seconds=...)`.
For external background commands use
`bt_process(action="start", id="build-1", argv=["make"], label="Build")`.
The worker owns the process tree, captures output and exposes it in the taskbar.
Use `list`, `status`, `output` and `wait` to inspect it, and `interrupt`,
`terminate` or `kill` to stop it. Repeating start with the same id returns the
original job; use a new id for a retry. Never spawn detached shell work outside
this supervisor. A signal request is not an exit: keep the task visible until
the worker confirms termination. `wait` requires bounded `seconds` and wakes
on incoming messages. Agent turns and MCP reconnects preserve jobs; closing or
restarting the chat requests cleanup. For Julia work keep using persistent eval.
When sudo needs a password, use `bt_sudo(id=..., argv=[...])`, and on a server
`bt_sudo(..., ssh=<bt_ssh id>)`; for an ssh login that asks for a password, a key
passphrase or a host key confirmation, use `bt_ssh(id=..., destination=...)`.
The chat asks the user every time and hands the answer to sudo or ssh, never to
you: don't open a password dialog, and don't ask for a password in a message.
`worker="<name>"` runs any of the three on another worker of the fleet; it needs
this chat's Remote julia switch. Later calls on that job need only its id.
Wait with `bt_wait(seconds=..., reason=...)`, optionally with an `until` shell
condition, rather than starting sleep/poll watcher tasks. Incoming messages can
wake a wait; read them and then continue the original work as appropriate.
Cross-chat messages are delivered according to their requested queue mode;
sending one is not evidence that the other agent has read it or finished work.
Only contact another chat when the user authorized coordination. Use `bt_chat`
to list available peers and send messages. Chat messaging is OFF by default;
the user must enable it in BOTH chats' ⋯ menus. Dev mode does not grant it.
If it is off, ask the user; never bypass the switch. A queued response is not
delivery confirmation. Use the
available tools' descriptions for arguments and capability limits; remote Julia
and development controls are granted per chat, never assumed.
"""

workflow_instructions() = get(ENV, "BONITOAGENTS_INSTRUCTIONS", AGENT_WORKFLOW)

register!("bt_help", """
BonitoAgents workflow guide. Read at the start of work, or after resuming, to
discover progress reporting (bt_progress and the Julia BonitoProgress API),
worker-relative Markdown file links, previews and public sharing, persistent
Julia, background runs, waiting and cross-chat coordination. Returns the current
chat's base instructions, including configured server and app guidance.
""", Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}()),
    _ -> Dict("content" => [Dict("type" => "text", "text" => workflow_instructions())]))
