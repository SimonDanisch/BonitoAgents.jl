module BonitoMCP

# Standalone Julia stdio MCP server for Claude Code and other MCP clients.
#
# Protocol: Model Context Protocol 2025-06-18 over stdio with JSON-RPC 2.0.
# Spec mirror: docs/external/mcp-spec-*.md
#
# Run (this is exactly how the BonitoAgents worker launches it — a plain
# `julia` process with an argv array, no shell wrapper, cross-platform):
#   julia --project=@bonito-agents -e 'using BonitoMCP; BonitoMCP.run_stdio()'

using JSON
# Encoding eval results that are images (eval_image.jl).
import PNGFiles
using ColorTypes: RGBA, color
using FixedPointNumbers: N0f8

const PROTOCOL_VERSION = "2025-06-18"
const SERVER_NAME = "BonitoMCP"
const SERVER_VERSION = "0.1.0"

# Tool registry: every tool registers itself at module-init time via register!
#
# A tool's description rides in every session's context: Codex loads every tool's
# up front, Claude the ones marked `always_load`. So the list carries a short
# `summary`, and the full manual (`details`) waits behind `bt_help(topic = name)`.
# The 25 manuals were 48k characters in every Codex session (2026-12-14).
struct Tool
    name::String
    summary::String
    details::String
    input_schema::Dict{String,Any}
    handler::Function          # (args::Dict)::Dict (CallToolResult shape)
    # Runtime visibility gate, consulted on every `tools/list` / `tools/call`.
    #
    # It has to be a runtime check rather than "just don't call register!": this
    # array is built at LOAD time and PRECOMPILED into the pkgimage, so a
    # registration guarded by an `ENV` test would bake whatever the environment
    # looked like on the machine that precompiled the package — not the one this
    # process was spawned with. The dev tools (tools/dev.jl) use this to appear
    # only in a debug chat.
    available::Function        # () -> Bool
    # Claude Code defers an MCP tool to a name in its tool search unless the tool
    # says `_meta["anthropic/alwaysLoad"]`. The everyday tools say so, so the
    # agent has them without a search first.
    always_load::Bool
end

const TOOLS = Tool[]

# What the tool list says about each tool, and whether Claude loads it up front.
# One table, because this text is in every session's context: the whole budget
# is visible here, and a tool without a summary fails to register.
const TOOL_SUMMARIES = Dict{String,@NamedTuple{summary::String, always_load::Bool}}(
    "bt_help" => (summary = "The BonitoAgents manual: each tool's full documentation by its name, and the topics workflow, background, julia and chat (this chat's full instructions, for after a compaction).", always_load = true),
    "bt_julia_eval" => (summary = "Run Julia code in a persistent session per `env_path` (pass the project folder): packages, variables and compiled code stay loaded, and Revise picks up source edits. Returns the output and the last value; an app or plot returned shows live in the chat. `background=true` returns a run id at once (collect it with bt_julia_wait); `worker` runs the code on another machine.", always_load = true),
    "bt_julia_wait" => (summary = "Block until Julia runs finish (`runs`, or every open run of this chat), for at most `seconds` (up to 3600). Returns each finished run's result.", always_load = true),
    "bt_julia_continue" => (summary = "Wait for one more checkpoint of a running eval (`run`, e.g. \"r4\") and return its new output, or its result once it finished.", always_load = false),
    "bt_julia_interrupt" => (summary = "Interrupt a running eval (`run`); the session and its state survive.", always_load = false),
    "bt_julia_restart" => (summary = "Restart the Julia session of `env_path`, dropping all its state.", always_load = false),
    "bt_julia_list_sessions" => (summary = "List this chat's Julia sessions and runs, and the other workers it can run Julia on.", always_load = false),
    "bt_sync_folder" => (summary = "Copy a folder, or selected paths in it, between this worker and another worker (`direction` push or pull).", always_load = false),
    "bt_show" => (summary = "Preview a file from the worker in the chat: images, video, audio, rendered Markdown, tables, notebooks, 3D models, PDF, HTML or code. Pass `path`, and a `title` saying what it shows.", always_load = true),
    "bt_share" => (summary = "Share a file on this worker as a link anyone can open: a Markdown page, a live Julia app, or a viewer for any other file.", always_load = false),
    "bt_process" => (summary = "Run a long or background command (`argv`, no shell syntax) as a job the worker owns, shown in the chat's task bar. Actions: start, status, output, wait (blocks up to `seconds`), interrupt, terminate, kill, list. Use it instead of `&` or `nohup`.", always_load = true),
    "bt_wait" => (summary = "Block this turn for up to `seconds` (at most 3600), or until the shell condition `until` holds. The way to wait; a new message from the user ends it early.", always_load = true),
    "bt_progress" => (summary = "Report a job's measured progress (completed/total) in the chat and the sidebar: start, update, finish, fail or cancel.", always_load = false),
    "bt_sudo" => (summary = "Run a command as root with sudo; the chat asks the user for the password, which you never see.", always_load = false),
    "bt_ssh" => (summary = "Open an ssh connection that needs a password, a key passphrase or a host key confirmation; the chat asks the user.", always_load = false),
    "bt_chat" => (summary = "List and message this user's other chats, when Chat messaging is on in both chats.", always_load = false),
    "bt_history" => (summary = "Search and read chat histories: this chat's, including what came before a compaction, and the user's other chats when allowed. Actions: search, read, chats, query (SQL).", always_load = false),
    "bt_rules" => (summary = "List the rules this chat follows, or propose a rule the user stated (action propose).", always_load = false),
    "bt_load_app" => (summary = "Load a BonitoAgents app package into the running server, once the user approves.", always_load = false),
    "bt_dev_inspect" => (summary = "Dev mode: the live server's state (overview, workers, projects, chats, evals, settings, tabs).", always_load = false),
    "bt_dev_logs" => (summary = "Dev mode: logs of the server, the login or any worker (the in-memory ring or the log files), with filters.", always_load = false),
    "bt_dev_memory" => (summary = "Dev mode: the server's memory and per-registry counters, optionally around a full GC.", always_load = false),
    "bt_dev_control" => (summary = "Dev mode: drive the server as a user would (open, restart or close a chat, send a message, rescan a worker). Real effects.", always_load = false),
    "bt_dev_timings" => (summary = "Dev mode: how long the server's work took (pages, chat commands, worker requests, fan-outs, scans).", always_load = false),
    "bt_dev_console" => (summary = "Dev mode: a browser tab's JavaScript console.", always_load = false),
)

"""
    register!(name, details, input_schema, handler; available)

Add a tool. Its list entry is its `TOOL_SUMMARIES` row; `details` is its manual,
which `bt_help(topic = name)` returns.
"""
function register!(name::AbstractString, details::AbstractString,
                   input_schema::AbstractDict, handler;
                   available::Function = () -> true)
    row = get(TOOL_SUMMARIES, name, nothing)
    row === nothing && error("tool $(name) has no entry in TOOL_SUMMARIES")
    push!(TOOLS, Tool(String(name), row.summary, String(details),
                      Dict{String,Any}(input_schema), handler, available, row.always_load))
    return nothing
end

# What the tool list says about `t`: its summary, and where its manual is.
tool_description(t::Tool) =
    isempty(t.details) ? t.summary : string(t.summary, " Manual: bt_help(topic=\"", t.name, "\").")

function tool_spec(t::Tool)
    spec = Dict{String,Any}("name" => t.name, "description" => tool_description(t),
                            "inputSchema" => t.input_schema)
    t.always_load && (spec["_meta"] = Dict{String,Any}("anthropic/alwaysLoad" => true))
    return spec
end

"The tools this process currently offers — the registry minus every gated-off one."
available_tools() = [t for t in TOOLS if t.available()]

include("workflow.jl")         # agent-independent briefing, MCP instructions + bt_help
include("server.jl")
include("BonitoProgress.jl")   # stdlib-only API, also bootstrapped into eval workers
include("session.jl")          # JuliaSession + SessionManager (subprocess-per-env)
include("eval_image.jl")       # colour-matrix results → PNG files (PNGFiles, in OUR env)
include("runs.jl")             # evals as runs (`r4`): background evals, bt_julia_wait
include("ctrl_ws.jl")          # control channel to BonitoAgents via the worker relay
include("processes.jl")        # what this process runs, reported for the server's record
include("context.jl")          # the one MCPServer value (SERVER) owning all process state
include("eval_host.jl")        # run_eval_host — serve another worker's chat through its relay
include("tools/eval.jl")
include("tools/show.jl")       # bt_show — rich MIME render, audience-tagged
include("tools/dev.jl")        # bt_dev_* — server introspection; only in a debug chat
include("tools/chat.jl")       # explicitly opted-in coordination, without dev tools
include("tools/history.jl")    # bt_history — search and read chats' histories, as the server permits
include("tools/rules.jl")      # bt_rules — the rules an agent follows; it proposes, the user decides
include("tools/progress.jl")   # job progress from any agent/language
include("tools/wait.jl")       # bt_wait  — the one way to actually pause a turn
include("tools/process.jl")    # worker-owned supervised background commands
include("tools/share.jl")      # bt_share — a link to a markdown page or an app, for anyone
include("tools/app_tools.jl")  # the tools the server's apps add, listed + forwarded over the control channel
include("apps.jl")             # Apps — the App/Context interface apps implement

# `RemoteProxy.jl` is NOT included here — it references `Bonito.*` types and
# BonitoMCP intentionally has no Bonito dep (cf. `eval_ws.jl`). The worker
# `include`s it from `session.jl`'s `ensure_eval_dialed!` after `using Bonito`.
# Runtime (pkgdir), not @__DIR__: @__DIR__ bakes the precompile-time path, gone
# in a relocated app bundle (built in a staging dir, run from elsewhere).
remote_proxy_path() = joinpath(pkgdir(@__MODULE__)::String, "src", "RemoteProxy.jl")

end # module BonitoMCP
