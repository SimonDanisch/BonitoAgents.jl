# What an agent is told about working in BonitoAgents: a short core that every
# session starts with, and the manual behind `bt_help(topic)`.
#
# The core rides in every session's context and is kept to what an agent needs
# on every turn. Everything that is only needed now and then is a topic, read on
# demand. In December 2026 sessions started at 29–54k tokens, and our own text
# (this guide, sent twice, and 48k characters of tool descriptions) was most of it.

"The instructions every agent starts with, ahead of the server's and the user's rules."
const AGENT_CORE = """
# Working in BonitoAgents
You work in a BonitoAgents chat. The chat is attached to a project folder on a
worker machine, where files, shells and Julia run; the user reads the chat in a
browser, often on another machine. Only your text replies reach the user:
answer in text, never only in thinking, and end a turn with the answer.

## Julia
Run Julia only with `bt_julia_eval`, with `env_path` set to the project folder.
Its session keeps packages, variables and compiled code between calls, and
Revise picks up source edits. Never run Julia from the shell.

## Long work and waiting
Every long job goes through a tool that shows it in the chat's task bar and
tells you when it ends: `bt_julia_eval(background=true)` for Julia,
`bt_process` for any other command, a background subagent for a whole
sub-task. Never background with `&`, `nohup`, `setsid` or `screen`, and never
poll with sleep loops. To wait, call `bt_julia_wait` (runs), `bt_process` with
action "wait" (jobs) or `bt_wait` (anything else). Each blocks this turn up to
its bound, and a new message from the user ends it early.

## Results and files
Link files on the worker with Markdown links, relative to the project folder or
absolute; link only files that exist. `bt_show(path; title)` previews a file in
the chat. A Bonito app or plot returned from `bt_julia_eval` shows live.

## Earlier work and rules
When the user refers to work you cannot see here ("we did", "last time"), or a
compaction summary leaves out what you need, search with `bt_history` before
searching files. When the user states a rule that should hold from now on,
propose it with `bt_rules(action="propose")`.

## Manual
`bt_help(topic)` explains each tool by its name, and the topics "workflow"
(files, sharing, other workers, progress, passwords, other chats),
"background", "julia" and "chat" (this chat's full instructions, for after a
compaction).
"""

const TOPIC_WORKFLOW = """
# Working in BonitoAgents: the details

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

## Other workers, passwords and other chats
`bt_julia_eval`, `bt_process`, `bt_sudo` and `bt_ssh` take `worker="<name>"` to
run on another worker of the fleet; that needs this chat's Remote julia switch.
Later calls on that job need only its id.
When sudo needs a password, use `bt_sudo(id=..., argv=[...])`, and on a server
`bt_sudo(..., ssh=<bt_ssh id>)`; for an ssh login that asks for a password, a key
passphrase or a host key confirmation, use `bt_ssh(id=..., destination=...)`.
The chat asks the user every time and hands the answer to sudo or ssh, never to
you: don't open a password dialog, and don't ask for a password in a message.
Cross-chat messages are delivered according to their requested queue mode;
sending one is not evidence that the other agent has read it or finished work.
Only contact another chat when the user authorized coordination. Use `bt_chat`
to list available peers and send messages. Chat messaging is OFF by default;
the user must enable it in BOTH chats' ⋯ menus. Dev mode does not grant it.
If it is off, ask the user; never bypass the switch. A queued response is not
delivery confirmation. Remote Julia and development controls are granted per
chat, never assumed.
"""

const TOPIC_BACKGROUND = """
# Long-running work: use the tool, never shell backgrounding
Every kind of long work has a tool that this app TRACKS: it shows in the task
bar while it runs, and you are notified automatically when it finishes.

  * An external command: `bt_process(action="start", id="build-1",
    argv=["make"], label="Build")`. The worker owns it and its taskbar
    controls; this works across providers. Use `bt_process` wait/status/output
    and interrupt/terminate/kill for that job, never raw PID guessing.
  * A whole sub-task: the agent's native delegation tool when available and
    authorized; with Claude, `Task`/`Agent` with `run_in_background: true`.
  * Julia: `bt_julia_eval` with `background: true`. It returns a run id (`r4`)
    at once; the run shows in the task bar, and you are told when it finishes.
    Start one per worker/env to run several at once (e.g. a test suite on each
    machine). Never background Julia through Bash.

Backgrounding by shell syntax instead (`&`, `nohup`, `disown`, `setsid`,
`screen -dm`, `tmux new -d`) produces an ORPHAN: no completion signal, nothing
in the task bar, and no notification. You are then left polling for it.

Never start a long command detached and then poll for it from a second watcher
task (`until ! kill -0 <pid>; do sleep ...; done`, tail loops, and the like):
such monitors routinely never terminate (PID reuse keeps `kill -0` succeeding)
and pile up as zombie background tasks. Run the long command itself as ONE
managed job (`bt_process`) with any post-processing (grep/summary) appended
after it in the same command.

# Waiting for it: use a bounded wait, never a sleeper
Use `bt_process(action="wait", id="build-1", seconds=600)` for a managed
command, or `bt_julia_wait` for Julia runs. A launch STARTS work; it does not
wait for completion. A background launch returns immediately, so if you have
nothing else to do the turn simply ends and you are called again seconds later.
Turns fire far faster than wall-clock, so "start a `sleep` and check next turn"
spawns one orphaned sleeper per cycle (observed live: 130 of them, each firing
its own notification on expiry).

When you need to be idle until something finishes, call `bt_wait`. It BLOCKS
this turn (a tool call is the only thing that can), leaves no background task
and fires no notification:

  * `bt_wait(seconds: 300, reason: "blender render")`: just wait.
  * `bt_wait(seconds: 600, until: "test -f out/done.flag")`: wait, but return
    the moment the condition holds.

`seconds` is required and capped at an hour; hitting the bound is a normal
result, so for longer work just call it again. Waiting in ONE long call is
cheaper than many short turns, so do not shrink it to poll faster. An incoming
message delivered to the active turn ends `bt_wait` early. Read that message
before continuing; the work you were waiting for keeps running.

For Julia runs, `bt_julia_wait(runs: ["r4", "r5"], seconds: 600)` is the wait:
one call for several runs (on any worker), returning each finished run's result.
"""

const TOPIC_JULIA = """
# Julia
Always use the `bt_julia_eval` tool and never `julia -e ...` or scripts via
Bash: it keeps a persistent session (loaded packages, variables and compiled
methods carry over; Revise picks up source edits), while every Bash `julia` call
spawns a fresh process and pays full startup and compile cost. Use `env_path` =
the current project directory. If you need a fresh process, restart the session
with `bt_julia_restart`.

* There is precompilation and runtime compilation (JIT). Precompilation only
  compiles the functions a package's precompile workload calls; anything else
  is compiled again after every restart.
* `Pkg.precompile()` compiles every package in the environment. `using SomePkg`
  precompiles and loads just that package, which is almost always what you want.
* Revise picks up edits to source files in the environment: edit a file, then
  call the function again, without restarting Julia. Since Revise 3.17 struct
  changes are supported too. When a change does not show, the file did not
  parse, an error happened, or it was not saved; `Revise.revise()` surfaces the
  error. Julia's file-based cache invalidation does not miss file changes.
* Never use `try ... catch; end` to silence errors, not even with `@debug`,
  which does not print by default.
"""

"""
    workflow_instructions() -> String

This chat's instructions as the server composed them at session start (rules
included), asked from the server (`chat_session`); the core alone outside
BonitoAgents.
"""
workflow_instructions() = workflow_instructions(relay_grant())
workflow_instructions(::Nothing) = AGENT_CORE

"""
    mcp_instructions() -> String

What the MCP handshake says: the chat's instructions, unless the agent got them
as its system prompt already (Claude), which would put them in its context
twice.

When the server cannot be asked, the handshake still succeeds, with the core
and the reason: failing it would cost the agent every tool of this server.
"""
mcp_instructions() = mcp_instructions(relay_grant())
mcp_instructions(::Nothing) = AGENT_CORE

const HELP_TOPICS = Dict{String,Function}(
    "chat"       => workflow_instructions,
    "workflow"   => () -> TOPIC_WORKFLOW,
    "background" => () -> TOPIC_BACKGROUND,
    "julia"      => () -> TOPIC_JULIA,
)

"""
    help_text(topic) -> String

`bt_help`'s answer: a topic of the manual, a tool's manual by the tool's name,
or for an empty topic the index of both.
"""
function help_text(topic::AbstractString)
    haskey(HELP_TOPICS, topic) && return HELP_TOPICS[topic]()
    i = findfirst(t -> t.name == topic, available_tools())
    i === nothing || return string("# ", topic, "\n", available_tools()[i].details)
    known = isempty(topic) ? "" : "There is no topic \"$(topic)\".\n\n"
    return string(known, AGENT_CORE, "\n## Topics\n",
                  join(sort!(collect(keys(HELP_TOPICS))), ", "), "\n\n## Tools\n",
                  join(sort!([t.name for t in available_tools() if !isempty(t.details)]), ", "))
end

register!("bt_help", "",
    Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}(
        "topic" => Dict{String,Any}("type" => "string",
            "description" => "A tool's name, or workflow, background, julia or chat. Omit for the index."))),
    args -> Dict("content" => [Dict("type" => "text", "text" => help_text(String(get(args, "topic", ""))))]))
