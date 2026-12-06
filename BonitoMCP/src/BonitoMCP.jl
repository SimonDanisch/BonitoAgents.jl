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
struct Tool
    name::String
    description::String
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
end

const TOOLS = Tool[]

function register!(name::AbstractString, description::AbstractString,
                   input_schema::AbstractDict, handler;
                   available::Function = () -> true)
    push!(TOOLS, Tool(String(name), String(description),
                      Dict{String,Any}(input_schema), handler, available))
    return nothing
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
