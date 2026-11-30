# ── claude-agent-acp: thinking progress, until upstream ships it ────────────
# Recent models stream no thinking text, so during a long think the adapter sends
# nothing for minutes and a chat cannot tell a model that is thinking from a
# stalled one. Claude Code still emits an estimate of the tokens thought so far
# (its `thinking_tokens` messages, about every second); the adapter drops them,
# with a "Todo". This makes it forward the estimate as a `usage_update` carrying
# `_meta["_claude/thinkingTokens"]`: the same change as the pull request on
# claude-agent-acp (branch feat/thinking-token-usage). Remove this patch once a
# release has it.
#
# It patches whatever version is installed, on every sync, at one exact spot. A
# version where that spot is gone (upstream rewrote it, or shipped the feature)
# is left as it is, and its chats show no estimate. The inserted code uses the
# names of recent versions only where they exist, and a failure in it is logged
# by the adapter instead of ending the agent's message loop.

const CLAUDE_ACP = "@agentclientprotocol/claude-agent-acp"
const CODEX_ACP = "@agentclientprotocol/codex-acp"

# The module serving ACP v1, the protocol our client speaks: claude-agent-acp
# moved it into `dist/v1/` in 0.113 (next to a v2 agent).
const CLAUDE_AGENT_FILES = (joinpath("dist", "v1", "acp-agent.js"), joinpath("dist", "acp-agent.js"))

"""
    claude_agent_file(root = harness_root()) -> Union{String,Nothing}

The installed claude-agent-acp's ACP v1 agent module, the file its patches change;
`nothing` when there is none at a known place.
"""
function claude_agent_file(root::AbstractString = harness_root())
    dir = package_dir(root, CLAUDE_ACP)
    i = findfirst(f -> isfile(joinpath(dir, f)), CLAUDE_AGENT_FILES)
    return i === nothing ? nothing : joinpath(dir, CLAUDE_AGENT_FILES[i])
end

"""
    patch_installed!(patch, root, pkg, files, marks) -> Symbol

Apply `patch` (source → patched source, or `nothing` where it does not fit) to the
first of `files` (relative to the package) that the installed `pkg` has, in place
and keeping the file's mode. `:patched` (now, or already: a source with one of
`marks`), `:unchanged` (no such file, or the patch does not fit this version), or
`:absent` (the package is not installed). A file moved by a new release is
`:unchanged`, which the caller warns about, never `:absent`.
"""
function patch_installed!(patch, root::AbstractString, pkg::AbstractString, files, marks)
    installed_version(root, pkg) === nothing && return :absent
    dir = package_dir(root, pkg)
    i = findfirst(f -> isfile(joinpath(dir, f)), files)
    i === nothing && return :unchanged
    file = joinpath(dir, files[i])
    src = read(file, String)
    any(mark -> occursin(mark, src), marks) && return :patched
    patched = patch(src)
    patched === nothing && return :unchanged
    tmp = file * ".partial"
    write(tmp, patched)
    # codex-acp's index.js is also npm's executable entry point: keep +x.
    chmod(tmp, filemode(file) & 0o777)
    mv(tmp, file; force = true)
    return :patched
end

const THINKING_PATCH_MARK = "/* bonitoworker: thinking_tokens */"

"""
    patch_thinking_tokens(src) -> Union{String,Nothing}

`src`, claude-agent-acp's agent module (`claude_agent_file`), with `thinking_tokens` forwarded
as a `usage_update`, or `nothing` when this version has not exactly the spot the
patch replaces, or not the names it needs.
"""
function patch_thinking_tokens(src::AbstractString)
    # The adapter's case for the messages it drops: `thinking_tokens` falls
    # through with `plugin_install` and `notification` to the "Todo" and its `break`.
    todo = r"\n([ \t]*)case \"thinking_tokens\":\n([ \t]*)(// Todo: process via status api:[^\n]*)\n[ \t]*break;"
    length(collect(eachmatch(todo, src))) == 1 || return nothing
    (occursin("const sendUpdate = ", src) && occursin("let lastAssistantTotalUsage", src)) ||
        return nothing
    m = match(todo, src)
    case, body = m.captures[1], m.captures[2]
    ind(n) = body * " "^(4n)
    lines = [
        "\n$(body)$(m.captures[3])",             # the other cases keep their Todo
        "$(body)break;",
        "$(case)case \"thinking_tokens\": { $(THINKING_PATCH_MARK)",
        "$(body)try {",
        "$(ind(1))if (session.cancelled && (typeof this.workEndReported !== \"function\" ||",
        "$(ind(1))    this.workEndReported(params.sessionId, session)))",
        "$(ind(2))break;",
        "$(ind(1))const estimated = message.estimated_tokens;",
        "$(ind(1))const before = lastAssistantTotalUsage ?? session.contextUsedTokens;",
        "$(ind(1))if (!Number.isFinite(estimated) || estimated <= 0 || before == null)",
        "$(ind(2))break;",
        "$(ind(1))const update = {",
        "$(ind(2))sessionUpdate: \"usage_update\",",
        "$(ind(2))used: before + estimated,",
        "$(ind(2))size: session.contextWindowSize,",
        "$(ind(2))_meta: { \"_claude/thinkingTokens\": estimated },",
        "$(ind(1))};",
        "$(ind(1))await sendUpdate({",
        "$(ind(2))sessionId: params.sessionId,",
        "$(ind(2))update: typeof attachUsageModel === \"function\" ? attachUsageModel(update) : update,",
        "$(ind(1))});",
        "$(body)} catch (e) {",
        "$(ind(1))this.logger?.error?.(`thinking_tokens: \${e}`);",
        "$(body)}",
        "$(body)break;",
        "$(case)}",
    ]
    return string(src[1:prevind(src, m.offset)], join(lines, "\n"),
                  src[nextind(src, m.offset + ncodeunits(m.match) - 1):end])
end

"""
    patch_thinking_tokens!(root = harness_root()) -> Symbol

Patch the installed claude-agent-acp under `root` (see `patch_thinking_tokens`):
`:patched` (now, or already), `:unchanged` (this version has no spot for it), or
`:absent` (not installed).
"""
patch_thinking_tokens!(root::AbstractString = harness_root()) =
    patch_installed!(patch_thinking_tokens, root, CLAUDE_ACP, CLAUDE_AGENT_FILES, (THINKING_PATCH_MARK,))

# Steering into a running turn must never start an untracked turn when it races
# the turn's end: the client hears no end of that one on ACP v1. Both adapters
# can hand the message back instead (`_meta.steering.idleBehavior =
# "promptRequired"`, then the client sends an ordinary prompt), but advertise
# only `steering: { supported: true }`. Advertise what the source honours.
const PROMPT_REQUIRED_MARK = "/* bonitoworker: promptRequired steering */"

function advertise_prompt_required(src::AbstractString)
    steering = r"steering:\s*\{\s*supported:\s*true\s*,?\s*\}"
    occursin("params._meta?.steering?.idleBehavior === \"promptRequired\"", src) &&
        length(collect(eachmatch(steering, src))) == 1 || return nothing
    return replace(src, steering =>
        "steering: { supported: true, idleBehavior: \"promptRequired\" $PROMPT_REQUIRED_MARK }"; count = 1)
end

# codex-acp's steering fallback starts a new turn without reporting its end on
# ACP v1. Releases that honour `promptRequired` (2.12) only need that advertised;
# older ones get an optional active-only guard at their existing fallback. The
# original prompt still owns turn completion either way.
const ACTIVE_STEERING_PATCH_MARK = "/* bonitoworker: active-only steering */"

function patch_active_steering(src::AbstractString)
    advertised = advertise_prompt_required(src)
    advertised === nothing || return advertised
    capability = r"steering:\s*\{\s*supported:\s*true\s*\}"
    parser = r"(?s)(parseSessionSteerParams\(params\)\s*\{.*?return\s*\{\s*sessionId,\s*prompt)(\s*\};\s*\})"
    fallback = "return await this.startNewTurnFromSteering(params);"
    all(pattern -> length(collect(eachmatch(pattern, src))) == 1, (capability, parser)) || return nothing
    count(fallback, src) == 1 || return nothing
    parsed = match(parser, src)
    patched = replace(src, parsed.match => parsed.captures[1] *
        ", activeOnly: params.activeOnly === true" * parsed.captures[2]; count = 1)
    patched = replace(patched, capability => "steering: { supported: true, activeOnly: true }"; count = 1)
    return replace(patched, fallback =>
        "$ACTIVE_STEERING_PATCH_MARK\n    if (params.activeOnly === true) return { outcome: \"notInjected\" };\n    $fallback";
        count = 1)
end

patch_active_steering!(root::AbstractString = harness_root()) =
    patch_installed!(patch_active_steering, root, CODEX_ACP, (joinpath("dist", "index.js"),),
                     (ACTIVE_STEERING_PATCH_MARK, PROMPT_REQUIRED_MARK))

# ACP v1's prompt response arrives at completion, while writing a queued prompt
# says nothing about whether Claude consumed it. Reuse the adapter's existing
# insertion event; all queue persistence and cancellation decisions stay in the
# shared client. Remove this shim when the adapter ships prompt receipts.
const PROMPT_RECEIPT_PATCH_MARK = "/* bonitoworker: prompt receipts */"

function patch_prompt_receipts(src::AbstractString)
    capability = r"(agentCapabilities:\s*\{\s*_meta:\s*\{)"
    callback = r"inserted\(\)\s*\{\s*\}"
    all(p -> length(collect(eachmatch(p, src))) == 1, (capability, callback)) || return nothing
    patched = replace(src, capability => SubstitutionString("\\1 promptReceipts: true,"); count=1)
    patched = replace(patched, callback => "inserted: () => { $PROMPT_RECEIPT_PATCH_MARK\n" *
        "const id = params._meta?.bonitoPromptId;\n" *
        "if (typeof id === \"string\") this.client.extNotification(\"_bonito/prompt_received\", " *
        "{ sessionId: params.sessionId, messageId: id }).catch(error => " *
        "this.logger.error(\"Prompt receipt failed:\", error));\n}"; count=1)
    # Real mid-turn steering rather than a low-priority ordinary prompt, where
    # this version has the host-owned idle fallback.
    return something(advertise_prompt_required(patched), patched)
end

patch_prompt_receipts!(root::AbstractString = harness_root()) =
    patch_installed!(patch_prompt_receipts, root, CLAUDE_ACP, CLAUDE_AGENT_FILES, (PROMPT_RECEIPT_PATCH_MARK,))
