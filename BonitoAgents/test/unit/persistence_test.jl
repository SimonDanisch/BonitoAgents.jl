@testitem "unit:persistence" tags = [:unit] begin

# The chat history in the server's database: transcripts round-trip, tool bodies
# and frames are kept, a chat is deleted whole, and the per-chat files from
# before the database are imported once.
#
# Regression target from the file format before: `load_history` reconstructed
# message bodies from a CommonMark AST, which silently dropped block structure
# (paragraph breaks, headings and tables collapsed into one run-on line). Text
# must round-trip byte for byte.

using Test
using Dates
using BonitoAgents
const BA = BonitoAgents

function roundtrip(msgs::Vector)
    mktempdir() do dir
        db = BA.ServerDB(joinpath(dir, "bonitoagents.sqlite"))
        session = BA.load_session(BA.ChatHistory(db, "chat"), dir)
        foreach(m -> BA.append_block(session, m), msgs)
        loaded = BA.load_history(BA.load_session(BA.ChatHistory(db, "chat"), dir))
        close(db)
        return loaded
    end
end

@testset "transcript round-trip" begin
    @testset "agent message keeps block structure" begin
        # Heading, two paragraphs, a table, inline code, a fenced code block —
        # exactly the shapes the old AST reconstruction destroyed.
        text = """
        ## Docs build verified

        The full pipeline (`SetupBuildDirectory` → `ExpandTemplates`) completed
        without errors.

        Generated images:

        | File | Size | Example |
        |------|------|---------|
        | a.png | 2.5 MB | Alps |
        | b.png | 1.9 MB | PlotConfig |

        Reproduce with:

        ```julia
        using Documenter
        makedocs()
        ```

        End-to-end works."""
        loaded = roundtrip([BA.AgentMsg("a1", text)])
        @test length(loaded) == 1
        @test loaded[1] isa BA.AgentMsg
        @test loaded[1].text == text
    end

    @testset "blank lines and edge whitespace survive" begin
        text = "  First line.\n\nSecond.\n\n\nThird after a double gap.\n"
        @test only(roundtrip([BA.AgentMsg("a1", text)])).text == text
    end

    @testset "user message round-trips" begin
        loaded = roundtrip([BA.UserMsg("run the docs build\nplease")])
        @test only(loaded) isa BA.UserMsg
        @test only(loaded).text == "run the docs build\nplease"
    end

    @testset "what is not history is not stored" begin
        loaded = roundtrip([
            BA.AgentMsg("a1", ""),
            BA.ThoughtMsg("t1", "  \n "),
            # Only a finished compaction is part of the conversation.
            BA.SummaryMsg("s1", "", "", "in_progress", nothing),
            BA.SummaryMsg("s2", "the summary did not fit", "", "failed", nothing),
            # A tool that has not finished gets its row when it does.
            BA.GenericToolMsg(BA.Message("t1", "execute", "", "ls", "in_progress", "", 0.0, 0.0, nothing)),
            BA.ThoughtMsg("t2", "considering"),
        ])
        @test only(loaded) isa BA.ThoughtMsg
        @test only(loaded).id == "t2"
    end

    @testset "tool message round-trips (kind/status/id/title/summary)" begin
        loaded = roundtrip([BA.GenericToolMsg(
            BA.Message("t1", "execute", "", "ls -la", "completed", "12 files", 0.0, 0.0, nothing))])
        t = only(loaded)
        @test t isa BA.ToolMsg
        @test BA.tool_id(t) == "t1"
        @test BA.tool_kind(t) == "execute"
        @test BA.tool_title(t) == "ls -la"
        @test BA.tool_status(t) == "completed"
        @test BA.tool_summary(t) == "12 files"
    end

    @testset "a reloaded tool keeps the type that renders it" begin
        # Reload used to rebuild EVERY tool as the generic variant. That is fine
        # for a Bash pill (its body is its text) and wrong for an edit: the body
        # of an edit is its DIFF, rebuilt from the call's own rawInput by the
        # EditToolMsg renderer.
        loaded = roundtrip([
            BA.GenericToolMsg(BA.Message("e1", "edit", "Edit", "Edit src/a.jl",
                                         "completed", "a.jl · +1 line", 0.0, 0.0, nothing)),
            BA.GenericToolMsg(BA.Message("r1", "read", "Read", "Read src/a.jl",
                                         "completed", "19 lines", 0.0, 0.0, nothing)),
            # MCP tools stay generic ON PURPOSE: a restored `bt_julia_eval`
            # would try to mount a live result embed against a RemoteRef that
            # died with its worker.
            BA.GenericToolMsg(BA.Message("m1", "other", "bt_julia_eval", "bt_julia_eval",
                                         "completed", "env /p", 0.0, 0.0, nothing)),
        ])
        @test loaded[1] isa BA.EditToolMsg
        @test loaded[2] isa BA.ReadToolMsg
        @test loaded[3] isa BA.GenericToolMsg
        @test BA.tool_id(loaded[1]) == "e1"
        @test BA.tool_status(loaded[1]) == "completed"
        @test BA.tool_summary(loaded[1]) == "a.jl · +1 line"
    end

    @testset "plan message round-trips" begin
        loaded = roundtrip([BA.TodoListMsg([
            BA.PlanEntry("step one", "", "completed"),
            BA.PlanEntry("step two", "", "pending"),
        ])])
        p = only(loaded)
        @test p isa BA.TodoListMsg
        @test [(e.content, e.status) for e in p.entries] ==
              [("step one", "completed"), ("step two", "pending")]
    end

    @testset "mixed conversation preserves order" begin
        loaded = roundtrip([
            BA.UserMsg("hi"),
            BA.GenericToolMsg(BA.Message("t1", "execute", "", "ls", "completed", "ok", 0.0, 0.0, nothing)),
            BA.AgentMsg("a1", "## Result\n\nAll done."),
            BA.SummaryMsg("compacted"),
            BA.NoteMsg("History reloaded from the live session"),
        ])
        @test map(typeof, loaded) == [BA.UserMsg, BA.GenericToolMsg, BA.AgentMsg, BA.SummaryMsg, BA.NoteMsg]
        @test loaded[3].text == "## Result\n\nAll done."
        @test loaded[4].text == "compacted"
        @test loaded[5].text == "History reloaded from the live session"
    end

    @testset "a compaction without summary text keeps its place" begin
        # The replay carries every compaction; the stored one is what it
        # matches against, so it stays even when no summary arrived.
        s = only(roundtrip([BA.SummaryMsg("")]))
        @test s isa BA.SummaryMsg
        @test s.text == ""
        @test s.status == "completed"
    end
end

@testset "session, backup, tool bodies, frames, deleting" begin
    mktempdir() do dir
        db = BA.ServerDB(joinpath(dir, "bonitoagents.sqlite"))
        h = BA.ChatHistory(db, "c1")
        s = BA.load_session(h, "/proj")
        @test s.session_id == ""
        BA.update_session_id!(s, "sess-2")
        again = BA.load_session(h, "/proj")
        @test again.session_id == "sess-2"
        @test again.created == s.created

        # Another chat's rows never show up in this one.
        other = BA.load_session(BA.ChatHistory(db, "c2"), "/other")
        BA.append_block(other, BA.UserMsg("other chat"))

        BA.append_block(s, BA.UserMsg("first"))
        BA.append_block(s, BA.AgentMsg("a", "answer"))
        @test BA.first_user_text(h) == "first"
        @test BA.message_version(h)[1] == 2
        @test BA.last_activity(h) isa Float64

        @test map(m -> m.text, BA.load_history(h)) == ["first", "answer"]
        @test only(BA.load_history(BA.ChatHistory(db, "c2"))).text == "other chat"

        # Tool bodies: the call's part and an eval run's part, replaced in place.
        BA.store_tool!(h, "tool1", Dict("content" => Any[], "rawInput" => Dict("file_path" => "/a.jl")))
        BA.store_tool!(h, "tool1", Dict("content" => Any[], "rawInput" => Dict("file_path" => "/b.jl")))
        BA.store_tool!(h, "tool1", Dict("content" => Any[Dict("type" => "content",
            "content" => Dict("type" => "text", "text" => "RUN"))]); part = "run")
        @test BA.stored_raw_input(h, "tool1")["file_path"] == "/b.jl"
        @test BA.tool_body(h, "tool1"; part = "run")["content"][1]["content"]["text"] == "RUN"
        @test BA.tool_body(h, "missing") === nothing

        # Frames wait for their batch; a read writes them first.
        logger = BA.acp_frame_logger(h)
        logger(:out, Dict("method" => "session/prompt", "id" => 1))
        logger(:in, Dict("id" => 1, "result" => Dict("stopReason" => "end_turn")))
        @test BA.chats_with_frames(db) == ["c1"]
        io = IOBuffer()
        @test BA.write_frames(io, h) == 2
        lines = split(strip(String(take!(io))), '\n')
        first_frame = BA.JSON.parse(lines[1])
        @test first_frame["dir"] == "out"
        @test first_frame["msg"]["method"] == "session/prompt"
        @test BA.parse_history_time(first_frame["ts"]) isa DateTime

        # Deleting a chat takes everything of it and nothing of the other.
        BA.forget_chat!(h)
        @test BA.chat_row(h) === nothing
        @test isempty(BA.load_history(h))
        @test BA.tool_body(h, "tool1") === nothing
        @test isempty(BA.chats_with_frames(db))
        @test only(BA.load_history(BA.ChatHistory(db, "c2"))).text == "other chat"
        close(db)
    end
end

# Database pages SQLite looks at while `f()` runs, cached or not.
function pages_read(f, db::BA.ServerDB)
    C = BA.SQLite.C
    pages() = sum((C.SQLITE_DBSTATUS_CACHE_HIT, C.SQLITE_DBSTATUS_CACHE_MISS)) do op
        now, peak = Ref{Cint}(0), Ref{Cint}(0)
        @assert C.sqlite3_db_status(db.db.handle, op, now, peak, 0) == C.SQLITE_OK
        Int(now[])
    end
    before = pages()
    f()
    return pages() - before
end

# The overview asks these of every chat, on every page load and at both ends of
# every turn. They read whole chats once: 4 s per page load on a server with
# 128 chats whose database was not in memory.
@testset "a long chat's last activity and prompts don't read the whole chat" begin
    mktempdir() do dir
        path = joinpath(dir, "bonitoagents.sqlite")
        db = BA.ServerDB(path)
        h = BA.ChatHistory(db, "long")
        day(n) = BA.history_time(DateTime(2026, 1, 1) + Minute(n))
        for n in 1:3000
            kind = n % 100 == 0 ? "user" : "agent"
            BA.append_message!(h, BA.MessageRow(kind, "$kind $n " * "x"^1000); ts = day(n))
        end
        # As a database from before the index has it: opening it adds the index.
        BA.exec!(db.db, "DROP INDEX messages_chat_ts")
        BA.exec!(db.db, "PRAGMA user_version = 2")
        @test pages_read(() -> BA.last_activity(h), db) > 500
        close(db)
        db = BA.ServerDB(path)
        h = BA.ChatHistory(db, "long")

        @test BA.last_activity(h) == datetime2unix(BA.parse_history_time(day(3000)))
        @test pages_read(() -> BA.last_activity(h), db) < 20

        asked = String[]
        prompts = BA.recent_prompts(h, 3) do text
            push!(asked, first(split(text, " x")))
            text = last(asked)
            text == "user 2900" ? nothing : text      # one that doesn't count
        end
        @test prompts == ["user 2700", "user 2800", "user 3000"]
        @test asked == ["user 3000", "user 2900", "user 2800", "user 2700"]
        @test isempty(BA.recent_prompts(identity, BA.ChatHistory(db, "none"), 3))
        @test pages_read(() -> BA.recent_prompts(identity, h, 3), db) < 700
        close(db)
    end
end

@testset "per-chat files from before the database are imported once" begin
    mktempdir() do state_dir
        chat_dir = joinpath(state_dir, "chats", "old1")
        mkpath(joinpath(chat_dir, "tools"))
        # Exactly what the old writers produced: `+++` front matter, then one
        # admonition per message with the body indented by four spaces.
        write(joinpath(chat_dir, "chat.md"), """
            +++
            session_id = "sid-old"
            cwd = "/proj"
            created = "2026-11-01T10:00:00.5"
            +++

            !!! user "2026-11-01T10:00:01.123"
                find the jail work

            !!! thought "th-1"
                thinking about it

            !!! tool "execute · completed · tool-1 · Bash"
                `ls -la`

                12 files

            !!! tool "read · completed · tool-2"
                `Read a.jl`

            !!! assistant "2026-11-01T10:00:05"
                ## Found

                It is on Bosgame.

            !!! plan
                [x] look
                [ ] merge

            !!! summary "2026-11-01T10:01:00"
                compacted

            !!! summary "2026-11-01T10:02:00"
                History reloaded from the live session, the stored transcript did not match.

            """)
        write(joinpath(chat_dir, "tools", "tool-1.json"),
              """{"content":[{"type":"content","content":{"type":"text","text":"a\\nb"}}],"rawInput":{"command":"ls -la"}}""")
        write(joinpath(chat_dir, "tools", "tool-1.run.json"), """{"content":[]}""")
        # The last line was cut off by a server that was killed mid-write.
        write(joinpath(chat_dir, "acp.jsonl"),
              """{"ts":"2026-11-01T10:00:01.000Z","dir":"out","msg":{"method":"session/prompt",""" *
              """"id":1,"params":{"prompt":[{"type":"text","text":"find the jail work"}]}}}\n""" *
              """{"ts":"2026-11-01T10:00:02.000Z","dir":"in","msg":{"method":"session/upd""")
        # A folder without a transcript is not a chat to import.
        mkpath(joinpath(state_dir, "chats", "empty"))

        db = BA.ServerDB(joinpath(state_dir, "bonitoagents.sqlite"))
        counts = @test_logs (:warn, r"cut off") match_mode = :any BA.import_chat_dirs!(db,
            joinpath(state_dir, "chats"); now = DateTime(2026, 11, 2))
        # The prompt in the raw log is chat.md's first message: nothing to add.
        @test counts == (chats = 1, messages = 7, tools = 2, frames = 1, from_backup = 0, from_log = 0)

        h = BA.ChatHistory(db, "old1")
        s = BA.load_session(h, "/proj")
        @test s.session_id == "sid-old"
        @test s.created == DateTime(2026, 11, 1, 10, 0, 0, 500)
        msgs = BA.load_history(s)
        # The note that a resume rebuilt the history is left out: the import
        # puts back what the rebuild lost (`unit:history_import`).
        @test map(typeof, msgs) == [BA.UserMsg, BA.ThoughtMsg, BA.GenericToolMsg, BA.ReadToolMsg,
                                    BA.AgentMsg, BA.TodoListMsg, BA.SummaryMsg]
        @test msgs[1].text == "find the jail work"
        @test msgs[2].id == "th-1"
        @test BA.tool_title(msgs[3]) == "ls -la"
        @test BA.tool_summary(msgs[3]) == "12 files"
        @test BA.tool_key(msgs[3]) == "Bash"
        @test BA.tool_id(msgs[4]) == "tool-2"            # the three-part title from before the key
        @test msgs[5].text == "## Found\n\nIt is on Bosgame."
        @test [(e.content, e.status) for e in msgs[6].entries] == [("look", "completed"), ("merge", "pending")]
        @test msgs[7].text == "compacted"
        @test BA.stored_raw_input(h, "tool-1")["command"] == "ls -la"
        @test BA.tool_body(h, "tool-1"; part = "run")["content"] == Any[]
        # Blocks keep their own times; the ones without one take the time before.
        stamps = BA.query(r -> String(r.ts), db.db, "SELECT ts FROM messages WHERE chat = 'old1' ORDER BY id")
        @test stamps[1] == "2026-11-01T10:00:01.123Z"
        @test stamps[2] == stamps[1]
        @test stamps[5] == "2026-11-01T10:00:05.000Z"
        @test BA.write_frames(IOBuffer(), h) == 1
        # Imported once: a second start finds the row and leaves the chat alone,
        # and the files stay for the version before.
        BA.append_block(s, BA.UserMsg("new message"))
        @test BA.import_chat_dirs!(db, joinpath(state_dir, "chats")).chats == 0
        @test length(BA.load_history(h)) == 8
        @test isfile(joinpath(chat_dir, "chat.md"))
        close(db)

        # A server started on the state dir has the history.
        state = BA.ServerState(; state_dir, working_dir = mktempdir())
        @test BA.first_user_text(BA.ChatHistory(state.db, "old1")) == "find the jail work"
        close(state.db)
    end
end

end
