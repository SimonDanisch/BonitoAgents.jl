# ACP bring-up payload helpers shared by every agent start!.
#
# The line-level transport itself now lives in AgentClientProtocol
# (`WorkerTransport`, the worker dial-back WS — the one concrete transport). What
# stays here is the small payload glue a `WorkerAgent.start!` builds: the
# mcpServers list and the session `_meta` (system prompt and session options).

const ACP = AgentClientProtocol

# Standard MCP-list serialisation, shared by every agent bring-up.
mcp_list_payload(mcp_servers) =
    [Dict{String,Any}("name"    => s.name,
          "command" => s.command,
          "args"    => s.args,
          "env"     => [Dict{String,Any}("name" => k, "value" => v) for (k,v) in s.env])
     for s in mcp_servers]

# The settings a Claude session gets in place of the machine's `~/.claude`, which
# `settingSources = []` keeps from loading.
#   * No auto memory: the chat's history (bt_history) is the memory.
#   * Transcripts are kept: resuming a chat reads its transcript, and Claude Code
#     deletes those older than `cleanupPeriodDays`, 30 days by default.
#   * No claude.ai connectors: the account's MCP servers are not this chat's tools.
#   * Compaction near 600k tokens of context (it runs 33k before), where Claude
#     Code's own default is 400k on a model with a 1M window. A smaller window
#     caps it. `/autocompact` in a chat has no effect: it writes to the
#     settings file these sessions do not load.
const CLAUDE_SESSION_SETTINGS = Dict{String,Any}(
    "autoCompactWindow" => 600_000,
    "autoMemoryEnabled" => false,
    "cleanupPeriodDays" => 36500,
    "disableClaudeAiConnectors" => true)

# Claude Code's built-in tools that only work through skills, which a session
# has none of (`skills = []`): Workflow needs the workflow-authoring skill,
# ScheduleWakeup is /loop's and ReportFindings /code-review's, and Skill has
# nothing to load. Sent in full on every request, they were 32k of the 54k
# characters of built-in tools (Workflow alone 23k, 2026-12-14).
const CLAUDE_SKILL_TOOLS = ["Skill", "Workflow", "ScheduleWakeup", "ReportFindings"]

"""
    session_meta(provider, instructions) -> Dict

What a session starts with besides its prompt, as `session/new` and
`session/load` `_meta`. Claude: the chat's instructions (`agents_prompt_appendix`)
REPLACE Claude Code's own system prompt, and nothing loads from the machine's
`~/.claude` or the project's `.claude`: no settings, CLAUDE.md files, skills,
auto memory or MCP servers of its own; the rules carry the CLAUDE.md files
(rules.jl). Claude Code's built-in tools stay as shipped, but for the ones that
need skills (`CLAUDE_SKILL_TOOLS`). In December 2026 a chat started at 29-54k
tokens before the user typed, most of it from those files, those tools and our
instructions sent twice.

`perTaskStopAffordance` says this client stops background tasks one by one (each
has its own stop in the task bar). That makes Claude Code's interrupt, the
chat's Stop, end the turn and spare the background subagents; without it a Stop
took every running subagent down with the turn, and nothing told the agent
(2026-10-20).

Other agents get no native metadata; the MCP handshake carries their
instructions (`instructions_as_system_prompt`).
"""
function session_meta(::ClaudeCodeAgent, instructions::AbstractString)
    options = Dict{String,Any}(
        "perTaskStopAffordance" => true,
        "settingSources" => String[],
        "skills" => String[],
        "strictMcpConfig" => true,
        "disallowedTools" => copy(CLAUDE_SKILL_TOOLS),
        "settings" => copy(CLAUDE_SESSION_SETTINGS))
    meta = Dict{String,Any}("claudeCode" => Dict{String,Any}("options" => options))
    isempty(instructions) || (meta["systemPrompt"] = String(instructions))
    return Dict{String,Any}("_meta" => meta)
end
session_meta(::Any, ::AbstractString) = Dict{String,Any}()

"""
    instructions_as_system_prompt(provider) -> Bool

Whether `provider` gets the chat's instructions as its system prompt
(`session_meta`). Its MCP handshake then leaves them out, which would put them in
its context a second time (`BonitoMCP.mcp_instructions`).
"""
instructions_as_system_prompt(::ClaudeCodeAgent) = true
instructions_as_system_prompt(::Any) = false

"""
    reads_project_rule_file(provider) -> Bool

Whether `provider` reads the project folder's own rule file itself (Codex its
`AGENTS.md`). Claude Code would read its `CLAUDE.md`, but a BonitoAgents Claude
session loads nothing from the project (`session_meta`), so its rules carry that
file instead (`rules_sections`).
"""
reads_project_rule_file(::ClaudeCodeAgent) = false
reads_project_rule_file(::Any) = true
