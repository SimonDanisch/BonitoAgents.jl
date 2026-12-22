module AgentProviders

# The SINGLE source of truth for "what is agent provider X" — how to spawn it
# (bin/args/env) and how to show it (label/icon) — shared by BOTH the server
# (BonitoAgents) and the worker (BonitoWorker), so a provider is defined in
# exactly one place and the two sides can't drift.
#
# A provider is an immutable value DESCRIPTOR (plain struct + multiple dispatch,
# NOT a class with methods-as-fields). It carries no live session state: every
# chat runs behind a `WorkerAgent` (defined in BonitoAgents) that the worker
# spawns from a descriptor's `bin`/`args`/`env`. `current_providers()` is the one
# menu list (the mock is included only when its env var is set), read once and
# memoised. `find_provider(name)` maps the wire name back to its singleton.

export AgentProvider, BinAgent
export ClaudeCodeAgent, MiMoAgent, OpenCodeAgent, KimiAgent, CodexAgent, MockAgent, MockAgent2
export provider_name, label, icon
export npm_package, npm_bin, bin_override, managed_packages
export current_providers, find_provider, refresh_providers!
export strip_injected_context, meaningful_prompt, reports_autonomous_origin, mode_waits_for_next_turn

# `WorkerAgent` (BonitoAgents) also subtypes `AgentProvider`; the worker-spawned
# binary providers are `BinAgent`s.
abstract type AgentProvider end
abstract type BinAgent <: AgentProvider end

# ── bin resolvers (env override → PATH → well-known path → bare name) ─────────
# Plain functions, run wherever the descriptor is constructed — so `Sys.which`
# resolves on the host that owns the binary (the worker, when the worker builds
# the descriptor).
function claude_bin()
    e = get(ENV, "CLAUDE_AGENT_ACP", ""); isempty(e) || return e
    b = Sys.which("claude-agent-acp"); b === nothing ? "claude-agent-acp" : b
end
function mimo_bin()
    e = get(ENV, "MIMO_AGENT_ACP", ""); isempty(e) || return e
    b = Sys.which("mimo"); b !== nothing && return b
    p = joinpath(homedir(), ".mimocode", "bin", "mimo"); isfile(p) ? p : "mimo"
end
function opencode_bin()
    e = get(ENV, "OPENCODE_AGENT_ACP", ""); isempty(e) || return e
    b = Sys.which("opencode"); b !== nothing && return b
    p = joinpath(homedir(), ".opencode", "bin", "opencode"); isfile(p) ? p : "opencode"
end
function kimi_bin()
    e = get(ENV, "KIMI_AGENT_ACP", ""); isempty(e) || return e
    b = Sys.which("kimi"); b !== nothing && return b
    p = joinpath(homedir(), ".kimi-code", "bin", "kimi"); isfile(p) ? p : "kimi"
end
# The `codex` CLI speaks its own app-server protocol, NOT ACP (no `acp`
# subcommand, and no ACP method names anywhere in the binary — checked against
# codex-cli 0.154.0). ACP comes from a separate adapter,
# `@agentclientprotocol/codex-acp`, which spawns Codex itself and translates —
# the same shape as claude-agent-acp, so the resolver is the same two steps
# (npm puts it on PATH; no well-known install dir to fall back to).
function codex_bin()
    e = get(ENV, "CODEX_AGENT_ACP", ""); isempty(e) || return e
    b = Sys.which("codex-acp"); b === nothing ? "codex-acp" : b
end
# The mock runs as a Julia application: `julia --project=<env> -m MockACP`. The
# test harness sets `BT_MOCK_PROJECT` to the env where MockACP is resolvable (the
# BonitoAgents test env). `MOCK_AGENT_ACP` can override the whole bin for ad-hoc
# use. Launched via the descriptor's bin+args like any other provider — no wrapper.
_julia_exe() = joinpath(Sys.BINDIR, Base.julia_exename())

function mock_bin_args()
    override = get(ENV, "MOCK_AGENT_ACP", "")
    isempty(override) || return (override, String[])
    proj = get(ENV, "BT_MOCK_PROJECT", Base.active_project())
    return (_julia_exe(),
            ["--startup-file=no", "--color=no", "--history-file=no",
             "--project=$(proj)", "-m", "MockACP"])
end

# ── Descriptors ──────────────────────────────────────────────────────────────
# Fields: spawn data only. `env` holds the PROVIDER-SPECIFIC extras (e.g.
# `CLAUDE_*`), NOT a snapshot of the whole process ENV — the worker merges live
# ENV on top at spawn time. Immutable: these are singletons (see
# `current_providers`), one per provider for the whole process.

struct ClaudeCodeAgent <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
ClaudeCodeAgent() = ClaudeCodeAgent(claude_bin(), String[],
    Dict("CLAUDE_PERMISSION_MODE" => "bypassPermissions", "CLAUDE_MAX_TURNS" => "100"),
    Dict{String,Any}("form" => Dict{String,Any}()))

struct MiMoAgent <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
# `mimo`/`opencode`/`kimi` are multi-command CLIs whose ACP server lives under the
# `acp` subcommand; the bare binary launches their TUI and never speaks ACP.
MiMoAgent() = MiMoAgent(mimo_bin(), ["acp"], Dict{String,String}(),
    Dict{String,Any}("form" => Dict{String,Any}()))

struct OpenCodeAgent <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
OpenCodeAgent() = OpenCodeAgent(opencode_bin(), ["acp"], Dict{String,String}(),
    Dict{String,Any}("form" => Dict{String,Any}()))

struct KimiAgent <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
KimiAgent() = KimiAgent(kimi_bin(), ["acp"], Dict{String,String}(),
    Dict{String,Any}("form" => Dict{String,Any}()))

struct CodexAgent <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
# `codex-acp` IS the ACP server — no subcommand, like claude-agent-acp.
#
# `CODEX_CONFIG` (a JSON object codex-acp merges into the Codex session config)
# is NOT optional tuning here. Codex classifies an MCP server that hasn't
# finished starting as "pending optional" and silently drops it from the tool
# catalogue for that step:
#
#     codex_mcp::connection_manager::tool_catalog:
#       mcp.runtime.resolve_for_step: omitting pending optional MCP server
#       server_name=btworker
#
# btworker is a Julia process (`using BonitoMCP` ≈ 2 s warm, far longer on a
# cold depot), so with the stock grace it loses that race often — and the
# failure is invisible from outside: `tools/list` succeeds, the server shows up
# under `/mcp`, and the model just answers "I can't access the requested
# btworker tool". The trace above is the only tell, and it stops appearing once
# the grace is set.
#
# This does NOT make every turn call the tool: the model still sometimes
# answers without using an available tool. That case looks different — a bare
# answer, no claim of unavailability, and no `omitting …` trace — so the two
# are distinguishable when this comes up again.
CodexAgent() = CodexAgent(codex_bin(), String[],
    Dict("CODEX_CONFIG" => "{\"mcp_optional_startup_grace_ms\":30000}"),
    Dict{String,Any}("form" => Dict{String,Any}()))

# NOTE — `elicitation["form"]` is an OBJECT for every provider above, never
# `true`, and that is not cosmetic. The ACP schema declares
# `zElicitationFormCapabilities = z.object({…})` and reads it through
# `defaultOnError(…, () => undefined)`, so a BOOLEAN does not error: it is
# silently replaced by `undefined` and the form capability is DROPPED —
# AskUserQuestion just stops working, with nothing in any log. (Verified against
# the installed schema, acp 0.62.0; the same held on 0.44.0.) Kimi validates
# strictly instead and rejects the boolean outright with `-32602 Invalid params`
# ("expected object, received boolean"), which is how the silent version was
# finally noticed. `unit:providers` pins the shape so it can't drift back.

struct MockAgent <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
function MockAgent()
    bin, args = mock_bin_args()
    # No baked scenario env: the scenario (and dispatcher coords) are RUNTIME
    # config the spawner provides via the inherited ENV. Baking it here would
    # override what the test harness set (the worker merges provider.env OVER the
    # inherited ENV). MockACP defaults to "normal" internally when unset.
    MockAgent(bin, args, Dict{String,String}(), Dict{String,Any}("form" => Dict{String,Any}()))
end

# A SECOND mock backend, identical to `MockAgent` but with its own provider
# identity ("MockCode2"). Exists ONLY so the test harness can offer two
# distinct, hermetic backends and exercise a REAL provider switch end-to-end
# (`MockCode` → `MockCode2`) — a switch between the SAME singleton is a no-op
# (`switch_provider!` early-returns on `new === current`), so a single mock can
# never test the switch path. Gated behind the same `BT_ENABLE_MOCK_AGENT` env
# var, so it is absent in production. Launches the same `MockACP` and dials the
# same dispatcher as `MockAgent`.
struct MockAgent2 <: BinAgent
    bin::String; args::Vector{String}; env::Dict{String,String}; elicitation::Dict{String,Any}
end
function MockAgent2()
    bin, args = mock_bin_args()
    MockAgent2(bin, args, Dict("BT_MOCK_ACP_VARIANT" => "second"), Dict{String,Any}("form" => Dict{String,Any}()))
end

# ── Per-provider display + protocol identity (dispatch, NOT predicate chains) ─
# `provider_name` is the wire string the worker keys on AND the UI's stable
# identity. `label`/`icon` are the human-facing strings.
provider_name(::ClaudeCodeAgent) = "ClaudeCode"
provider_name(::MiMoAgent)       = "MiMoCode"
provider_name(::OpenCodeAgent)   = "OpenCode"
provider_name(::KimiAgent)       = "KimiCode"
provider_name(::CodexAgent)      = "Codex"
provider_name(::MockAgent)       = "MockCode"
provider_name(::MockAgent2)      = "MockCode2"

label(::ClaudeCodeAgent) = "Claude Code"
label(::MiMoAgent)       = "MiMo Code"
label(::OpenCodeAgent)   = "OpenCode"
label(::KimiAgent)       = "Kimi Code"
label(::CodexAgent)      = "Codex"
label(::MockAgent)       = "Mock Agent"
label(::MockAgent2)      = "Mock Agent 2"

icon(::ClaudeCodeAgent) = "bt-provider-claude"
icon(::MiMoAgent)       = "bt-provider-mimo"
icon(::OpenCodeAgent)   = "bt-provider-opencode"
icon(::KimiAgent)       = "bt-provider-kimi"
icon(::CodexAgent)      = "bt-provider-codex"
icon(::MockAgent)       = "bt-provider-mock"
icon(::MockAgent2)      = "bt-provider-mock"

# ── Managed adapters ─────────────────────────────────────────────────────────
# The ACP adapters that ship as npm packages. A worker installs and updates them
# itself, into its own prefix and at the versions the server declares (see
# BonitoWorker's harnesses.jl); every other agent stays whatever its owner
# installed on PATH.
npm_package(::AgentProvider)   = nothing
npm_package(::ClaudeCodeAgent) = "@agentclientprotocol/claude-agent-acp"
npm_package(::CodexAgent)      = "@agentclientprotocol/codex-acp"
# The executable a managed package puts in `node_modules/.bin`.
npm_bin(::ClaudeCodeAgent) = "claude-agent-acp"
npm_bin(::CodexAgent)      = "codex-acp"
# A binary pinned through the environment; it wins over a managed install.
bin_override(::AgentProvider)   = ""
bin_override(::ClaudeCodeAgent) = get(ENV, "CLAUDE_AGENT_ACP", "")
bin_override(::CodexAgent)      = get(ENV, "CODEX_AGENT_ACP", "")
bin_override(::MiMoAgent)       = get(ENV, "MIMO_AGENT_ACP", "")
bin_override(::OpenCodeAgent)   = get(ENV, "OPENCODE_AGENT_ACP", "")
bin_override(::KimiAgent)       = get(ENV, "KIMI_AGENT_ACP", "")

"The npm packages a worker manages: those of the providers that ship as one."
managed_packages() = String[pkg for pkg in npm_package.(current_providers()) if pkg !== nothing]

# ── Where a provider keeps its sessions on disk ──────────────────────────────
# "Continue this chat on another worker" carries the agent's OWN record of the
# conversation to the new machine, so it resumes with its memory intact instead
# of starting fresh. That record is provider-specific. Claude Code keeps one
# directory per working directory under `~/.claude/projects/`: the
# `<session id>.jsonl` transcript, a `<session id>/` folder of subagent
# transcripts, and the project's `memory/`. `session_state_format` maps a
# provider to the format describing that layout, or `nothing` for a provider
# whose record we don't know how to move (the chat then continues on the new
# worker with a fresh agent session; the server-side history stays visible).
#
# The mock agent keeps the same layout under `~/.mockacp/`, so the move is
# testable end to end without a real agent.
export session_state_format, JsonlTranscripts, transcript_dir, session_state_entries,
       owned_session_entries, claude_project_key

"""
    JsonlTranscripts(root)

Claude Code's session layout: `<home>/<root>/projects/<encoded cwd>/` holding
`<session id>.jsonl`, `<session id>/` (subagents) and `memory/`.
"""
struct JsonlTranscripts
    root::String
end

session_state_format(::AgentProvider) = nothing
session_state_format(::ClaudeCodeAgent) = JsonlTranscripts(".claude")
session_state_format(::MockAgent)  = JsonlTranscripts(".mockacp")
session_state_format(::MockAgent2) = JsonlTranscripts(".mockacp")

# Claude Code's encoding of a working directory into a folder name: every
# character outside `[A-Za-z0-9]` becomes `-`. NOT invertible (`.`, `_` and `/`
# all collide), which is why the worker's session scanner reads `cwd` out of the
# transcripts rather than decoding folder names.
claude_project_key(cwd::AbstractString) = replace(String(cwd), r"[^A-Za-z0-9]" => "-")

"""
    transcript_dir(format::JsonlTranscripts, home, cwd) -> String

The directory holding the sessions run in `cwd` by the user whose home is `home`.
"""
transcript_dir(f::JsonlTranscripts, home::AbstractString, cwd::AbstractString) =
    joinpath(home, f.root, "projects", claude_project_key(cwd))

"""
    session_state_entries(format::JsonlTranscripts, session_id) -> Vector

The entries of `transcript_dir` that make up one session, as `(name, required)`.
The transcript itself is required (no transcript, nothing to carry); subagent
transcripts and the project memory are carried when present.
"""
session_state_entries(::JsonlTranscripts, session_id::AbstractString) = [
    (name = String(session_id) * ".jsonl", required = true),
    (name = String(session_id),            required = false),
    (name = "memory",                      required = false),
]

"""
    owned_session_entries(format::JsonlTranscripts, session_id) -> Vector{String}

The entries of `transcript_dir` that belong to this session alone, which is what
deleting it removes. The project memory is left out: every session in the folder
shares it.
"""
owned_session_entries(::JsonlTranscripts, session_id::AbstractString) =
    [String(session_id) * ".jsonl", String(session_id)]

# The directory under a worker's projects root where session state is staged
# while it travels (source: packed for the pull; target: landed by the push,
# then installed). Shared so the server composes the path the worker checks.
const TRANSFER_DIRNAME = ".bonitoagents-transfer"

# ── The one provider list ────────────────────────────────────────────────────
# Memoised singletons; the ENV is read exactly once, on first call. The mock is
# offered only when `BT_ENABLE_MOCK_AGENT` is set — absent in production, set by
# the test harness. The dropdown iterates this; the worker resolves through it.
const _PROVIDERS = Ref{Vector{AgentProvider}}()
# Guards the lazy build. WITHOUT it the memo was task-unsafe: the build is
# reached from at least two independent tasks — the chat-bind path
# (`default_provider` → `find_provider`) and the provider-dropdown render
# (`current_providers` in the chat header) — and the FIRST call also triggers
# first-time compilation of every descriptor constructor. With no lock, two
# tasks could enter the build concurrently and deadlock against each other on
# Julia's codegen lock while first-compiling the same methods, stranding the
# chat-bind for >90 s. Because the memo only writes `_PROVIDERS[]` AFTER a full
# build, a stalled first build is never cached, so EVERY later bind on that
# worker re-enters the build and re-hangs. The lock makes exactly one task build
# (and compile) the list; everyone else waits, then hits the cache.
const _PROVIDERS_LOCK = ReentrantLock()

# Build (NOT memoised) the provider list from the CURRENT process ENV. The mock
# is offered only when `BT_ENABLE_MOCK_AGENT` is set — so the result depends on
# ENV at the moment of the call, which is exactly why the memo below must not be
# populated before the spawner has finished configuring that ENV.
_build_providers() = (ps = AgentProvider[ClaudeCodeAgent(), MiMoAgent(), OpenCodeAgent(),
                                          KimiAgent(), CodexAgent()];
                      haskey(ENV, "BT_ENABLE_MOCK_AGENT") && append!(ps, (MockAgent(), MockAgent2())); ps)

function current_providers()
    isassigned(_PROVIDERS) && return _PROVIDERS[]
    lock(_PROVIDERS_LOCK) do
        isassigned(_PROVIDERS) && return _PROVIDERS[]   # double-checked
        _PROVIDERS[] = _build_providers()
    end
    return _PROVIDERS[]
end

"""
    refresh_providers!() -> Vector{AgentProvider}

Force-rebuild the memoised provider list from the CURRENT ENV and return it.
`dev_server` calls this once, right after it finishes writing the agent ENV, for
two reasons: (1) it WARMS the list — building + first-compiling every
descriptor constructor on the uncontended startup path, so the first chat bind
never triggers that build concurrently with the provider-dropdown render (which
under load stalled the bind >90 s and, never being cached, wedged every later
bind on the worker); and (2) it OVERRIDES any list memoised earlier — e.g. before
`BT_ENABLE_MOCK_AGENT` was set — which would otherwise hide the mock provider.
"""
function refresh_providers!()
    lock(_PROVIDERS_LOCK) do
        _PROVIDERS[] = _build_providers()
    end
    return _PROVIDERS[]
end

"""
    find_provider(name) -> BinAgent

The singleton descriptor whose `provider_name` equals `name`. Throws if no such
provider is currently offered (unknown name, or the mock when its env var is
unset) — the same list the dropdown is built from, so the two can't disagree.
"""
function find_provider(name::AbstractString)
    for p in current_providers()
        provider_name(p) == name && return p
    end
    error("unknown provider: $name")
end

# ── Injected context ─────────────────────────────────────────────────────────
# Agents wrap the user's prose in their own bookkeeping before it lands in the
# transcript. Claude Code injects `<system-reminder>`, `<ide_opened_file>`,
# `<ide_selection>`, `<command-name>`, `<local-command-*>` and a list that grows
# every release, so a session's first user record is often wholly wrapper and
# its literal text makes a useless preview or chat title.
#
# Enumerating tag names loses to the next release, so we peel ANY leading
# `<tag …>…</tag>` block (closer backref'd to the opener) plus `<tag …/>`
# self-closing forms, and treat a REMAINING bare opener as system commentary
# with no user prose behind it.
#
# Per-provider on purpose. Those tags are Claude's, and the peel is aggressive
# enough to eat a legitimate leading `<div>foo</div>` from someone asking about
# HTML — a provider that injects nothing must not pay that cost.

const CLAUDE_TAG_BLOCK  = r"\A\s*<\s*([A-Za-z][\w-]*)(?:\s+[^>]*)?\s*>.*?<\s*/\s*\1\s*>"is
const CLAUDE_TAG_SELF   = r"\A\s*<\s*[A-Za-z][\w-]*(?:\s+[^>]*)?\s*/\s*>"is
const CLAUDE_TAG_OPENER = r"\A\s*<\s*[A-Za-z][\w-]*(?:\s+[^>]*)?\s*>"is
const CLAUDE_CAVEAT = "Caveat: The messages below were generated by the user"

# The mocks stand in for claude-agent-acp in the test harness, so they wrap
# prompts the same way it does.
const ClaudeLike = Union{ClaudeCodeAgent, MockAgent, MockAgent2}

"""
    strip_injected_context(provider, raw) -> String

`raw` with `provider`'s injected wrapper blocks peeled off the front. The
fallback assumes a provider injects nothing and only trims whitespace.
"""
strip_injected_context(::AgentProvider, raw::AbstractString) = String(strip(raw))

"""
    reports_autonomous_origin(p::AgentProvider) -> Bool

Whether this provider runs cycles of its own and tags each one's result
(`_meta["_claude/origin"]`), which ends such a turn (`Connection(...; agent_turns)`).
"""
reports_autonomous_origin(::AgentProvider) = false
reports_autonomous_origin(::ClaudeLike) = true

"""
    mode_waits_for_next_turn(p::AgentProvider) -> Bool

Whether a permission mode picked while a turn runs only applies from the
agent's next turn. Codex fixes a turn's approval policy and sandbox when the
turn starts, so a turn started in "Auto review" keeps its guardian reviews
after a switch to "Full access". The mocks' session settings copy Codex's.
"""
mode_waits_for_next_turn(::AgentProvider) = false
mode_waits_for_next_turn(::CodexAgent) = true
mode_waits_for_next_turn(::Union{MockAgent,MockAgent2}) = get(ENV, "BT_MOCK_ACP_SESSION_CONFIG", "") == "1"

function strip_injected_context(::ClaudeLike, raw::AbstractString)
    s = String(raw)
    # Peel paired blocks and self-closing tags from the front, either shape per
    # iteration, so intermixed wrappers
    # (`<command-args/><system-reminder>x</system-reminder>real`) collapse in one pass.
    while true
        m = match(CLAUDE_TAG_BLOCK, s)
        m === nothing && (m = match(CLAUDE_TAG_SELF, s))
        m === nothing && break
        s = s[nextind(s, lastindex(m.match)):end]
    end
    return String(strip(s))
end

"""
    meaningful_prompt(provider, raw) -> Union{String,Nothing}

The user's real prose in `raw`, or `nothing` when the message is wholly
`provider` bookkeeping — so a scan for "the first real prompt" keeps looking.
"""
function meaningful_prompt(p::AgentProvider, raw::AbstractString)
    s = strip_injected_context(p, raw)
    return isempty(s) ? nothing : s
end

function meaningful_prompt(p::ClaudeLike, raw::AbstractString)
    s = strip_injected_context(p, raw)
    isempty(s) && return nothing
    # A bare opener still up front is system commentary with no closer
    # (`<ide_opened_file>The user opened …`), not user prose.
    occursin(CLAUDE_TAG_OPENER, s) && return nothing
    startswith(s, CLAUDE_CAVEAT) && return nothing
    return s
end

end # module
