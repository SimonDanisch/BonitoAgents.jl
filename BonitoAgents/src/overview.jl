# ── Recent-chats overview ────────────────────────────────────────────────
# The dashboard header's overview section: the last `OVERVIEW_LIMIT` chats as
# cards, each showing the chat's persistent title, its message count + last
# activity, the last few user prompts (system tags stripped), and a stable
# image chosen from the chat (user attachment or bt_show result).
#
# Titles and messages come from chat history; the image is a persistent
# snapshot shared with the sidebar (chat_icons.jl).

const OVERVIEW_LIMIT = 6
const OVERVIEW_SNIPPETS = 3

struct ChatCardData
    pid         :: String
    title       :: String
    msg_count   :: Int
    snippets    :: Vector{String}   # last user prompts, oldest first
    image       :: Any              # nothing | Bonito.Asset (persistent snapshot)
    last_active :: Float64          # unix time of the newest message
    status      :: Symbol           # chat_status: :offline | :online | :active
end

# One user prompt → card snippet: drop the attachment suffix and interruption
# markers, then reuse `meaningful_title` (peels `<system-reminder>`-style tag
# blocks, collapses whitespace, truncates). `nothing` for system-only text.
function overview_user_snippet(provider::AgentProvider, text::AbstractString)
    base, _ = split_attachment_suffix(text)
    base = replace(base, r"\[Request interrupted[^\]]*\]" => " ")
    return meaningful_title(provider, base)
end

# These messages come from the history, so the wrapper rules that have to be
# peeled off them are the ones of the agent that WROTE them — Claude injects
# `<system-reminder>` and friends, the others don't. Callers that have the
# project pass `project_provider(p)`; the default stands for a caller that
# doesn't, and matches what every project did before the provider was recorded.
function overview_snippets(msgs::Vector{ChatMsg};
                           limit::Int = OVERVIEW_SNIPPETS,
                           provider::AgentProvider = find_provider("ClaudeCode"))
    out = String[]
    for m in Iterators.reverse(msgs)
        m isa UserMsg || continue
        m.auto && continue                       # Yolo auto-continue nudges aren't prompts
        s = overview_user_snippet(provider, m.text)
        s === nothing && continue
        pushfirst!(out, s)
        length(out) >= limit && break
    end
    return out
end

# A closed chat's, asked of the history without loading the transcript.
overview_snippets(history::ChatHistory; limit::Int = OVERVIEW_SNIPPETS,
                  provider::AgentProvider = find_provider("ClaudeCode")) =
    recent_prompts(text -> overview_user_snippet(provider, text), history, limit)

# What a chat's card says of its messages, `(count, snippets)`: from the live
# model when the chat is open, else from the history.
function overview_content(state::ServerState, p::ProjectInfo)
    provider = project_provider(p)
    model = @lock state.lock get(state.chat_models, p.id, nothing)
    if model === nothing
        history = ChatHistory(state.db, p.id)
        return first(message_version(history)), overview_snippets(history; provider)
    end
    s = shared(model)
    msgs = @lock s.lock copy(s.msgs_store)
    return length(msgs), overview_snippets(msgs; provider)
end

# Messages + history of a chat: the live model's store when the chat is open
# (fresh, nothing to read), else its transcript from the history.
function overview_msgs(state::ServerState, p::ProjectInfo)
    model = @lock state.lock begin
        get(state.chat_models, p.id, nothing)
    end
    if model !== nothing
        s = shared(model)
        msgs = lock(() -> copy(s.msgs_store), s.lock)
        return msgs, model.history
    end
    history = ChatHistory(state.db, p.id)
    return load_history(history), history
end

"""
    recent_chat_cards(state; limit = OVERVIEW_LIMIT) -> Vector{ChatCardData}

The last `limit` chats by activity (when their newest message was stored, live
or not), dismissed chats included: the overview is for finding
past work, and opening a dismissed chat un-dismisses it.
"""
function recent_chat_cards(state::ServerState; limit::Int = OVERVIEW_LIMIT)
    candidates = Tuple{Float64,ProjectInfo}[]
    for (_, p) in state.projects[]
        visible(state, p) || continue
        t = last_active(state, p)
        t == 0 || push!(candidates, (t, p))
    end
    sort!(candidates; by = first, rev = true)
    cards = ChatCardData[]
    for (mt, p) in candidates[1:min(limit, length(candidates))]
        msg_count, snippets = overview_content(state, p)
        push!(cards, ChatCardData(
            p.id,
            p.title[],
            msg_count,
            snippets,
            chat_icon_image(state, p),
            mt,
            chat_status(state, p)))
    end
    return cards
end

"""
    last_active(state, p) -> Float64

When chat `p` was last active, as unix time: when its newest message was
stored, live or not. 0 for a chat with no messages yet.
"""
last_active(state::ServerState, p::ProjectInfo) =
    something(last_activity(ChatHistory(state.db, p.id)), 0.0)

"""
    relative_time_label(t) -> String

How long ago unix time `t` was, for a label: "just now", "5m ago", "3h ago",
"2d ago".
"""
function relative_time_label(t::Float64)
    d = max(0.0, time() - t)
    d < 90      && return "just now"
    d < 3600    && return "$(round(Int, d / 60))m ago"
    d < 86400   && return "$(round(Int, d / 3600))h ago"
    return "$(round(Int, d / 86400))d ago"
end

const OverviewStyles = Bonito.Styles(
    # Full-width line inside the wrapping `.bt-header` flex row.
    CSS(".bt-overview",
        "flex-basis" => "100%", "min-width" => "0",
        "width" => "100%"),
    CSS(".bt-ov-grid",
        "display" => "grid",
        "grid-template-columns" => "repeat(auto-fill, minmax(min(100%, 270px), 1fr))",
        "gap" => "8px"),
    CSS(".bt-ov-card",
        "background" => "var(--bw-bg-panel)",
        "border" => "1px solid var(--bw-border)",
        "border-radius" => "var(--bw-radius)",
        "overflow" => "hidden",
        "cursor" => "pointer",
        "position" => "relative",
        "display" => "flex",
        "transition" => "border-color 120ms ease, box-shadow 120ms ease"),
    CSS(".bt-ov-card:hover",
        "border-color" => "var(--bw-border-strong)",
        "box-shadow" => "var(--bw-shadow-sm)"),
    # The picture at the left, as high as the card and covering it. Without one,
    # the project icon on a soft surface.
    CSS(".bt-ov-thumb",
        "width" => "76px", "min-height" => "76px", "flex-shrink" => "0", "position" => "relative",
        "background" => "var(--bw-bg-subtle)",
        "display" => "flex", "align-items" => "center", "justify-content" => "center",
        "overflow" => "hidden"),
    CSS(".bt-ov-thumb img.bt-ov-img",
        "position" => "absolute", "inset" => "0", "width" => "100%", "height" => "100%",
        "object-fit" => "cover", "display" => "block"),
    CSS(".bt-ov-thumb img.bt-ov-logo",
        "width" => "44px", "height" => "44px", "border-radius" => "10px", "display" => "block"),
    CSS(".bt-ov-body",
        "padding" => "8px 11px",
        "display" => "flex", "flex-direction" => "column", "gap" => "2px",
        "flex" => "1 1 0", "min-width" => "0"),
    CSS(".bt-ov-title-row",
        "display" => "flex", "align-items" => "center", "gap" => "6px",
        "min-width" => "0"),
    CSS(".bt-ov-led",
        "width" => "8px", "height" => "8px", "border-radius" => "50%",
        "flex-shrink" => "0",
        "background" => "var(--bw-text-faint)"),
    CSS(".bt-ov-led[data-status=\"online\"]", "background" => "var(--bt-status-online)"),
    CSS(".bt-ov-led[data-status=\"active\"]", "background" => "var(--bt-status-active)"),
    CSS(".bt-ov-led[data-status=\"offline\"]", "background" => "var(--bt-status-offline)"),
    CSS(".bt-ov-title",
        "font-size" => "var(--bw-font-size-ui)", "font-weight" => "600",
        "color" => "var(--bw-text)",
        "white-space" => "nowrap", "overflow" => "hidden",
        "text-overflow" => "ellipsis", "min-width" => "0"),
    CSS(".bt-ov-meta",
        "font-size" => "var(--bw-font-size-xs)", "color" => "var(--bw-text-muted)"),
    CSS(".bt-ov-snippets",
        "display" => "flex", "flex-direction" => "column", "gap" => "2px",
        "min-width" => "0"),
    CSS(".bt-ov-snippet",
        "font-size" => "var(--bw-font-size-sm)", "line-height" => "1.35",
        "color" => "var(--bw-text-muted)",
        "white-space" => "nowrap", "overflow" => "hidden",
        "text-overflow" => "ellipsis"),
    # Shows on hover, and always where there's no hover to reveal it.
    CSS(".bt-ov-delete",
        "position" => "absolute", "top" => "6px", "right" => "6px",
        "padding" => "2px 7px",
        "font-size" => "var(--bw-font-size-xs)",
        "color" => "var(--bw-text-muted)",
        "background" => "var(--bw-bg-panel)",
        "border" => "1px solid var(--bw-border)",
        "border-radius" => "var(--bw-radius)",
        "cursor" => "pointer",
        "opacity" => "0"),
    CSS(".bt-ov-card:hover .bt-ov-delete, .bt-ov-delete:focus-visible", "opacity" => "1"),
    CSS("@media (hover: none)", CSS(".bt-ov-delete", "opacity" => "1")),
    CSS(".bt-ov-empty",
        "font-size" => "var(--bw-font-size-ui)", "color" => "var(--bw-text-muted)"),
)

function overview_card_dom(state::ServerState, c::ChatCardData; deletable::Bool = false)
    p = get(state.projects[], c.pid, nothing)
    app = p === nothing ? nothing : app_of(state, p)
    thumb = if app !== nothing
        # An app's chat shows the app's logo whole, not cropped to the strip.
        DOM.img(; src = app_icon_src(app), alt = "", class = "bt-ov-logo")
    elseif c.image !== nothing
        DOM.img(; src = c.image, alt = "", class = "bt-ov-img", loading = "lazy")
    elseif p !== nothing
        project_icon(state, p)                # identicon placeholder
    else
        DOM.div()
    end
    snippets = [DOM.div(s; class = "bt-ov-snippet", title = s) for s in c.snippets]
    delete = (deletable && p !== nothing && app === nothing) ?
        DOM.button("Delete"; class = "bt-ov-delete", type = "button",
                   title = "Delete this chat for good") :
        DOM.span()
    DOM.div(
        delete,
        DOM.div(thumb; class = "bt-ov-thumb"),
        DOM.div(
            DOM.div(
                DOM.span(""; class = "bt-ov-led", dataStatus = string(c.status)),
                DOM.span(c.title; class = "bt-ov-title", title = c.title);
                class = "bt-ov-title-row"),
            DOM.div("$(c.msg_count) message$(c.msg_count == 1 ? "" : "s") · $(relative_time_label(c.last_active))";
                    class = "bt-ov-meta"),
            DOM.div(snippets; class = "bt-ov-snippets");
            class = "bt-ov-body");
        class = "bt-ov-card",
        dataProjectId = c.pid)
end

# The header section. Re-renders the card grid on `turn_signal` (a chat's
# content changed — every turn boundary), `chat_signal` (chat open/close) and
# `projects` (title edit / rename / new project). One delegated click handler on
# the LONG-LIVED wrapper routes card clicks to `current_view` — per-card
# handlers would re-register on every refresh.
#
# Cost note for anyone adding a signal here: a rebuild runs `recent_chat_cards`,
# which asks the history for every project's newest message and, for the
# `OVERVIEW_LIMIT` chats it shows, copies each OPEN chat's `msgs_store` under its
# lock (`overview_content`). It runs once per open page. That is fine at turn
# granularity (twice a turn, six chats), but it is not free per frame: don't
# wire this to a signal that fires per streamed chunk.
function recent_chats_dom(session::Bonito.Session, state::ServerState,
                          current_view::Union{Observable{String},Nothing}; progress = nothing)
    grid = map(state.chat_signal, state.turn_signal, state.projects) do _, _turn, _projects
        cards = page_phase(() -> recent_chat_cards(state), :overview_cards)
        isempty(cards) && return DOM.div("No chats yet. Start one with New project.";
                                          class = "bt-ov-empty")
        DOM.div((overview_card_dom(state, c; deletable = current_view !== nothing) for c in cards);
                class = "bt-ov-grid")
    end
    current_view === nothing &&
        return DOM.div(OverviewStyles, grid; class = "bt-overview")
    delete_prompt = delete_chat_prompt(session, state; progress)
    return DOM.div(OverviewStyles, grid, delete_prompt.modal;
        class = "bt-overview",
        onclick = js"""event => {
            const card = event.target.closest('.bt-ov-card');
            if (!card || !card.dataset.projectId) return;
            if (event.target.closest('.bt-ov-delete')) {
                $(delete_prompt.ask).notify(card.dataset.projectId);
                return;
            }
            $(current_view).notify(card.dataset.projectId);
        }""")
end
