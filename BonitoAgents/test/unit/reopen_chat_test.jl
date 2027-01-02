# Whatever a chat shows while it runs has to be there when the chat is opened again.
# Live, a message reaches the page as an event; an opened chat builds its rows from
# the store instead (`row_dict`), and one row that throws takes the whole chat with
# it: a folder shown with `bt_show` did (no `media_size` for it).
#
# Every message type, and everything `bt_show` shows, is opened twice: in the running
# server, and after a restart, which restores some of them as another type. The types
# are read from the code, so a new one without a case here fails.
@testitem "unit:reopen_chat" tags = [:unit] begin
    using BonitoAgents
    using Bonito
    import AgentClientProtocol
    import BonitoMCP
    const BT = BonitoAgents
    const ACP = AgentClientProtocol

    concrete_types(T) = [t for t in (getfield(BT, n) for n in names(BT; all = true) if isdefined(BT, n))
                         if t isa DataType && t <: T && !isabstracttype(t)]

    content(text) = ACP.ToolContent[ACP.TextContent(text)]
    stream() = ACP.MessageStream{ACP.ToolCall}()
    input(; kw...) = Dict{String,Any}(string(k) => v for (k, v) in kw)
    builtin(kind, name, raw) = ACP.GenericTool("t1", kind, name, "completed", content("a.jl:1: x = 1"), stream(), name, raw)
    mcp(name, raw, text) = ACP.MCPCall("t1", "other", name, "completed", content(text), stream(), "btworker", name, raw)

    # ── one case for each: its name => the message as it reaches the chat ──
    cases = Pair{String,Any}[
        "user message"    => BT.UserMsg("hello"),
        "agent message"   => BT.AgentMsg("a1", "# Done\n\nIt *works*."),
        "thought"         => BT.ThoughtMsg("th1", "considering"),
        "summary"         => BT.SummaryMsg("what was said before"),
        "note"            => BT.NoteMsg("Added 3 messages"),
        "to-do list"      => BT.TodoListMsg("p1", [BT.PlanEntry("step one", "", "completed")], 1.0, 2.0, nothing),
        "Bash"            => ACP.BashCall("t1", "execute", "ls", "completed", content("a.jl"), stream(), "ls", false, "List files"),
        "Task"            => ACP.TaskCall("t1", "think", "Look around", "completed", content("found it"), stream(),
                                          "Look around", "look", false, nothing, "", "agent1"),
        "Edit"            => builtin("edit", "Edit", input(file_path = "/w/a.jl", old_string = "x = 1", new_string = "x = 2")),
        "Read"            => builtin("read", "Read", input(file_path = "/w/a.jl")),
        "Grep"            => builtin("search", "Grep", input(pattern = "x", path = "/w")),
        "move"            => builtin("move", "", input()),
        "WebFetch"        => builtin("fetch", "WebFetch", input(url = "https://example.com")),
        "compaction"      => builtin("other", ACP.CONTEXT_COMPACTION_TOOL, input()),
        "unknown tool"    => builtin("other", "Mystery", input(path = "/w/a.jl")),
        "third-party MCP" => mcp("lookup", input(query = "x"), "a result"),
    ]
    # Every tool of ours with a card of its own; `bt_show` is below.
    raw = Dict("bt_julia_eval" => input(code = "1 + 1", env_path = "/w"),
               "bt_process" => input(action = "status", id = "build-1"))
    for name in sort!(collect(keys(BT.MCP_MSG_TYPES)))
        name == "bt_show" || push!(cases, name => mcp(name, get(raw, name, input()), "{\"ok\": true}"))
    end

    root = mktempdir()
    png = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
                0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00]
    files = ["a.png" => png, "a.mp4" => UInt8[0, 0, 0, 0x18], "a.mp3" => UInt8[0xff, 0xfb], "a.md" => "# Title\n",
             "a.csv" => "x,y\n1,2\n", "a.ipynb" => """{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}""",
             "a.stl" => "solid a\nendsolid a\n", "a.pdf" => "%PDF-1.4\n", "a.html" => "<p>hi</p>",
             "a.jl" => "x = 1\n", "a.zip" => UInt8[0x50, 0x4b, 0x03, 0x04]]
    # As the tool answers, so the reference in it is the real one.
    shown(path) = mcp("bt_show", input(path = path),
                      only(BonitoMCP.julia_show_handler(Dict("path" => path))["content"])["text"])
    for (name, bytes) in files
        write(joinpath(root, name), bytes)
        push!(cases, "bt_show $name" => shown(joinpath(root, name)))
    end
    push!(cases, "bt_show folder" => shown(mkpath(joinpath(root, "frames"))))
    # Text, which the server reads: a picture that is gone is the browser's to report.
    write(joinpath(root, "gone.jl"), "x = 1\n")
    push!(cases, "bt_show of a file that is gone" => shown(joinpath(root, "gone.jl")))
    rm(joinpath(root, "gone.jl"))

    # What says so in its card: no worker is connected, and a model is looked up there.
    unavailable = ("bt_show of a file that is gone", "bt_show a.stl")

    # ── the chats ──
    sdir = mktempdir()
    function server()
        state = BT.ServerState(; state_dir = sdir, working_dir = mktempdir())
        state.workers[]["w1"] = BT.WorkerInfo("w1", "Desk", nothing, "h", "/home/u", "julia", String[], root, :offline, BT.now(BT.UTC))
        return state
    end
    function chat!(state, id)
        state.projects[][id] = BT.ProjectInfo(id, "Chat", "w1", root, root, BT.now(BT.UTC))
        return state.chat_models[id] = BT.ChatModel(state, root; project_id = id, agent = BT.WorkerAgent(state, "w1", root))
    end
    add!(model, m::ACP.ToolCall) = add!(model, BT.replayed_to_msg(model, m))
    function add!(model, m::BT.ChatMsg)
        push!(model.msgs_store, m)
        BT.append_block(model.chat_session, m)
        return m
    end
    function html(x)
        s = Bonito.Session(Bonito.NoConnection(); asset_server = Bonito.NoServer())
        return sprint(io -> show(io, MIME"text/html"(), Bonito.session_dom(s, Bonito.App(() -> DOM.div(x)))))
    end
    has_class(html, class) = occursin(Regex("class=\"([^\"]* )?$class[ \"]"), html)
    # The first line of the error a render ended in, `nothing` if it went through: a
    # failed test says that, and not the whole page.
    function render_error(html)
        m = match(r"<pre[^>]*class=\"backtrace\"[^>]*>\s*<h3[^>]*>([^\n<]*)", html)
        return m === nothing ? nothing : String(m[1])
    end

    # Opens the chat as a window does; then the body of its one row, as scrolling to it does.
    function check_opens(state, id, name)
        pane = html(BT.ChatPaneRef(state, id, nothing, nothing))
        @test render_error(pane) === nothing
        transcript = has_class(pane, "bt-messages")
        @test transcript
        model = state.chat_models[id]
        m = only(model.msgs_store)
        row = only(BT.transcript_tail(model)["msgs"])
        @test !isempty(row["type"])
        m isa BT.ToolMsg || return
        @test row["id"] == "t1" && row["status"] == "completed"
        m.message.chat = BT.shared(model)
        body = html(m)
        @test render_error(body) === nothing
        says_error = has_class(body, "bt-tool-error")
        @test says_error == (name in unavailable)
    end

    state = server()
    live = BT.ChatMsg[]
    @testset "opened again: $name" for (i, (name, message)) in enumerate(cases)
        push!(live, add!(chat!(state, "c$i"), message))
        check_opens(state, "c$i", name)
    end

    restarted = server()
    @testset "after a restart: $name" for (i, (name, _)) in enumerate(cases)
        chat!(restarted, "c$i")
        check_opens(restarted, "c$i", name)
    end

    @testset "nothing is left out" begin
        # A `SupervisedTask` is only ever in the taskbar.
        messages = filter(t -> !(t <: BT.SupervisedTask), concrete_types(BT.ChatMsg))
        @test isempty(setdiff(messages, typeof.(live)))
        @test isempty(setdiff(concrete_types(BT.FileKind), (typeof(BT.file_kind(name)) for (name, _) in files)))
    end
end
