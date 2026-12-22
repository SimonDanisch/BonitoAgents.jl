@testitem "unit:history_import" tags = [:unit] begin

# Importing a chat brings back everything it ever showed. The version before the
# database replaced a chat's transcript with the agent's (often much shorter)
# record whenever the two did not line up, and kept only the transcript from
# before the last replacement in `chat.md.bak`: on the Mini 7,423 of the user's
# prompts were left only in the raw agent log. The import takes the turns of
# `chat.md.bak`, `chat.md` and the raw log, each once, in order. And the history
# stays small: old frames go, old tool bodies lose their images and long texts.

using Test
using Dates
using BonitoAgents
const BA = BonitoAgents

# A raw log line exactly as the old writer printed it (a `Dict` with these three
# keys comes out `{"dir":…,"msg":…,"ts":…}`).
logline(dir, ts, msg) = BA.JSON.json(Dict{String,Any}("ts" => ts, "dir" => dir, "msg" => msg))
prompt(id, text) = Dict{String,Any}("jsonrpc" => "2.0", "id" => id, "method" => "session/prompt",
    "params" => Dict{String,Any}("sessionId" => "s", "prompt" => Any[Dict("type" => "text", "text" => text)]))
update(u) = Dict{String,Any}("jsonrpc" => "2.0", "method" => "session/update",
    "params" => Dict{String,Any}("sessionId" => "s", "update" => u))
chunk(kind, text) = update(Dict{String,Any}("sessionUpdate" => kind,
    "content" => Dict("type" => "text", "text" => text)))
done(id) = Dict{String,Any}("jsonrpc" => "2.0", "id" => id, "result" => Dict("stopReason" => "end_turn"))

function chat_md(blocks...)
    io = IOBuffer()
    println(io, "+++\nsession_id = \"s\"\ncwd = \"/proj\"\ncreated = \"2026-11-01T09:00:00\"\n+++\n")
    for (category, title, body) in blocks
        println(io, "!!! $category", isempty(title) ? "" : " \"$title\"")
        foreach(l -> println(io, "    ", l), split(body, '\n'))
        println(io)
    end
    return String(take!(io))
end

# A tool row by its id, the rest by their text.
texts(h) = [(r.kind, r.kind == "tool" ? r.ref : r.text) for r in BA.message_rows(h)]

@testset "lost turns come back from chat.md.bak and the raw log, each once, in order" begin
    mktempdir() do state_dir
        dir = joinpath(state_dir, "chats", "lost")
        mkpath(dir)
        # Before the last rebuild.
        write(joinpath(dir, "chat.md.bak"), chat_md(
            ("user", "2026-11-01T10:00:00", "q1"), ("assistant", "2026-11-01T10:00:01", "a1"),
            ("user", "2026-11-01T10:01:00", "q2"), ("assistant", "2026-11-01T10:01:01", "a2")))
        # Rebuilt from the agent's record, which had only q2 on, then live again.
        # The agent's record joins an interrupted prompt to the next one.
        write(joinpath(dir, "chat.md"), chat_md(
            ("summary", "2026-11-01T10:05:00", "History reloaded from the live session (previous transcript kept at chat.md.bak)."),
            ("user", "2026-11-01T10:05:00", "q2"), ("assistant", "2026-11-01T10:05:00", "a2"),
            ("user", "2026-11-01T10:06:00", "q4"), ("assistant", "2026-11-01T10:06:01", "a4"),
            ("user", "2026-11-01T10:07:00", "q6[Request interrupted by user]q7"),
            ("assistant", "2026-11-01T10:07:30", "a7")))
        lines = [
            logline("out", "2026-11-01T10:00:00.000Z", prompt(1, "q1")),
            logline("in", "2026-11-01T10:00:01.000Z", chunk("agent_message_chunk", "a1")),
            logline("in", "2026-11-01T10:00:01.500Z", done(1)),
            logline("out", "2026-11-01T10:01:00.000Z", prompt(2, "q2")),
            logline("in", "2026-11-01T10:01:01.000Z", chunk("agent_message_chunk", "a2")),
            logline("in", "2026-11-01T10:01:01.500Z", done(2)),
            # Lost in the rebuild: only here. Sent with the transcript a chat put
            # in front when its session had lost the conversation.
            logline("out", "2026-11-01T10:02:00.000Z", prompt(3,
                "Below is a transcript of our previous conversation on this project. …\n\n" *
                "USER: q1\n\nMy new message:\n\nq3")),
            logline("in", "2026-11-01T10:02:01.000Z", chunk("agent_thought_chunk", "thinking")),
            logline("in", "2026-11-01T10:02:02.000Z", chunk("agent_message_chunk", "a3 part 1, ")),
            logline("in", "2026-11-01T10:02:02.100Z", chunk("agent_message_chunk", "part 2")),
            logline("in", "2026-11-01T10:02:03.000Z", update(Dict{String,Any}("sessionUpdate" => "tool_call",
                "toolCallId" => "t3", "title" => "Read a.jl", "kind" => "read", "status" => "pending",
                "rawInput" => Dict("file_path" => "/proj/a.jl")))),
            logline("in", "2026-11-01T10:02:04.000Z", update(Dict{String,Any}("sessionUpdate" => "tool_call_update",
                "toolCallId" => "t3", "status" => "completed",
                "content" => Any[Dict("type" => "content", "content" => Dict("type" => "text", "text" => "file text"))]))),
            logline("in", "2026-11-01T10:02:05.000Z", update(Dict{String,Any}("sessionUpdate" => "plan",
                "entries" => Any[Dict("content" => "look", "status" => "in_progress", "priority" => "medium")]))),
            logline("in", "2026-11-01T10:02:06.000Z", update(Dict{String,Any}("sessionUpdate" => "plan",
                "entries" => Any[Dict("content" => "look", "status" => "completed", "priority" => "medium")]))),
            logline("in", "2026-11-01T10:02:07.000Z", chunk("agent_message_chunk", "a3 done")),
            logline("in", "2026-11-01T10:02:08.000Z", done(3)),
            # A restart: the agent replays its record, which is not the chat's.
            logline("out", "2026-11-01T10:04:00.000Z", Dict{String,Any}("jsonrpc" => "2.0", "id" => 9,
                "method" => "session/load", "params" => Dict("sessionId" => "s"))),
            logline("in", "2026-11-01T10:04:00.100Z", chunk("user_message_chunk", "only in the agent's record")),
            logline("in", "2026-11-01T10:04:00.200Z", chunk("agent_message_chunk", "replayed answer")),
            logline("in", "2026-11-01T10:04:00.300Z", Dict{String,Any}("jsonrpc" => "2.0", "id" => 9, "result" => Dict())),
            logline("out", "2026-11-01T10:06:00.000Z", prompt(4, "q4")),
            logline("in", "2026-11-01T10:06:01.000Z", chunk("agent_message_chunk", "a4")),
            logline("in", "2026-11-01T10:06:01.500Z", done(4)),
            logline("out", "2026-11-01T10:06:30.000Z", prompt(6, "q6")),
            logline("out", "2026-11-01T10:07:00.000Z", prompt(7, "q7")),
            logline("in", "2026-11-01T10:07:30.000Z", chunk("agent_message_chunk", "a7")),
            logline("in", "2026-11-01T10:07:31.000Z", done(7)),
            # The newest turn is in neither transcript.
            logline("out", "2026-11-01T10:09:00.000Z", prompt(8, "q8")),
            logline("in", "2026-11-01T10:09:01.000Z", chunk("agent_message_chunk", "a8")),
            logline("in", "2026-11-01T10:09:02.000Z", done(8))]
        write(joinpath(dir, "acp.jsonl"), join(lines, '\n') * '\n')

        db = BA.ServerDB(joinpath(state_dir, "bonitoagents.sqlite"))
        counts = BA.import_chat_dirs!(db, joinpath(state_dir, "chats"); now = DateTime(2026, 11, 2))
        h = BA.ChatHistory(db, "lost")
        @test texts(h) == [
            ("user", "q1"), ("agent", "a1"), ("user", "q2"), ("agent", "a2"),
            ("user", "q3"), ("thought", "thinking"), ("agent", "a3 part 1, part 2"),
            ("tool", "t3"), ("plan", "[x] look"), ("agent", "a3 done"),
            ("user", "q4"), ("agent", "a4"),
            ("user", "q6[Request interrupted by user]q7"), ("agent", "a7"),
            ("user", "q8"), ("agent", "a8")]
        @test counts.from_backup == 1          # q1
        @test counts.from_log == 2             # q3, q8
        @test counts.frames == length(lines)
        # The read's body came from the raw log, as the live chat keeps it.
        tool = only(filter(r -> r.kind == "tool", BA.message_rows(h)))
        @test tool.ref == "t3"
        @test tool.title == "Read a.jl"
        @test tool.tool_status == "completed"
        @test BA.stored_raw_input(h, "t3")["file_path"] == "/proj/a.jl"
        @test BA.tool_body(h, "t3")["content"][1]["content"]["text"] == "file text"
        # The rows taken from the log have the log's times.
        stamps = BA.query(r -> String(r.ts), db.db, "SELECT ts FROM messages WHERE chat = 'lost' ORDER BY id")
        @test stamps[5] == "2026-11-01T10:02:00.000Z"
        close(db)
    end
end

# On the Mini a background task's notice was lost: chat.md had it joined to the
# prompt it interrupted, the backup had only that prompt, and the two counted as
# the same turn, so the backup's version was kept.
@testset "a turn that lines up only in part is kept whole" begin
    turn(keys...; ts = "") = BA.ImportTurn(collect(String, keys), ts, Tuple{String,BA.MessageRow}[], 1:0)
    keys_of(turns) = [t.keys for t in turns]
    # The other side's turn is all inside it: it takes that turn's place.
    @test keys_of(BA.merge_turns([turn("a"), turn("b")], [turn("a", "notice"), turn("b")])) ==
          [["a", "notice"], ["b"]]
    # Not all inside it: it comes right after, so nothing is lost twice over.
    merged = BA.merge_turns([turn("a", "c"), turn("d")], [turn("a", "notice"), turn("c"), turn("d")])
    @test keys_of(merged) == [["a", "c"], ["a", "notice"], ["d"]]
    # Turns that line up completely are unchanged: x's version stays.
    x = [turn("q6", "q7"; ts = "x")]
    @test only(BA.merge_turns(x, [turn("q6"), turn("q7")])).ts == "x"

    # The same through chat.md and its backup.
    mktempdir() do state_dir
        dir = joinpath(state_dir, "chats", "notice")
        mkpath(dir)
        write(joinpath(dir, "chat.md.bak"), chat_md(
            ("user", "2026-11-01T10:00:00", "q1"), ("assistant", "2026-11-01T10:00:01", "a1")))
        write(joinpath(dir, "chat.md"), chat_md(
            ("user", "2026-11-01T10:00:00", "q1[Request interrupted by user]<task-notification>done</task-notification>"),
            ("assistant", "2026-11-01T10:00:02", "a2")))
        db = BA.ServerDB(joinpath(state_dir, "bonitoagents.sqlite"))
        BA.import_chat_dirs!(db, joinpath(state_dir, "chats"); now = DateTime(2026, 11, 2))
        h = BA.ChatHistory(db, "notice")
        @test [k for r in BA.message_rows(h) if r.kind == "user" for k in BA.turn_keys(r.text)] ==
              ["q1", "<task-notification>done</task-notification>"]
        close(db)
    end
end

@testset "old frames stay out, old tool bodies come in trimmed" begin
    mktempdir() do state_dir
        dir = joinpath(state_dir, "chats", "old")
        mkpath(joinpath(dir, "tools"))
        t0 = now(UTC)
        at = t0 + Day(40)          # the import runs 40 days after the files were written
        write(joinpath(dir, "chat.md"), chat_md(("user", string(t0), "q1")))
        write(joinpath(dir, "acp.jsonl"), join([
            logline("out", BA.history_time(t0), prompt(1, "q1")),
            logline("in", BA.history_time(at - Day(1)), done(1))], '\n') * '\n')
        write(joinpath(dir, "tools", "t.json"), BA.JSON.json(Dict("content" => Any[Dict("type" => "content",
            "content" => Dict("type" => "image", "data" => "QUJD", "mimeType" => "image/png"))])))
        db = BA.ServerDB(joinpath(state_dir, "bonitoagents.sqlite"))
        counts = BA.import_chat_dirs!(db, joinpath(state_dir, "chats"); now = at)
        @test counts.frames == 1
        h = BA.ChatHistory(db, "old")
        @test BA.tool_body(h, "t")["content"][1]["content"] ==
              Dict("type" => "text", "text" => "(image removed to save space)")
        # Trimmed at the import: the daily trim leaves it alone.
        @test BA.trim_history!(db; now = at) == (frames = 0, tools = 0)
        close(db)
    end
end

@testset "trim_history! deletes old frames and trims old tool bodies once" begin
    mktempdir() do dir
        db = BA.ServerDB(joinpath(dir, "bonitoagents.sqlite"))
        h = BA.ChatHistory(db, "c")
        long = "x"^20_000 * "é"
        BA.store_tool!(h, "t", Dict("content" => Any[
            Dict("type" => "content", "content" => Dict("type" => "image", "data" => "QUJD", "mimeType" => "image/png")),
            Dict("type" => "content", "content" => Dict("type" => "text", "text" => long))],
            "rawInput" => Dict("command" => "short")))
        BA.store_tool!(h, "t", Dict("content" => Any[]); part = "run")
        BA.log_frame!(h, :in, Dict("method" => "session/update"))
        BA.flush_frames!(db)
        BA.append_block(BA.load_session(h, "/p"), BA.UserMsg("kept"))
        # Nothing is old yet.
        @test BA.trim_history!(db) == (frames = 0, tools = 0)
        later = now(UTC) + Day(31)
        @test BA.trim_history!(db; now = later) == (frames = 1, tools = 2)
        body = BA.tool_body(h, "t")
        @test body["content"][1]["content"] == Dict("type" => "text", "text" => "(image removed to save space)")
        cut = body["content"][2]["content"]["text"]
        @test startswith(cut, "x"^16_384) && endswith(cut, "(cut to save space)")
        @test ncodeunits(cut) < 16_500
        @test body["rawInput"]["command"] == "short"
        @test BA.write_frames(IOBuffer(), h) == 0
        @test only(BA.load_history(h)).text == "kept"
        # Trimmed once: a body is not walked again.
        @test BA.trim_history!(db; now = later + Day(1)) == (frames = 0, tools = 0)
        # A body stored again is new again.
        BA.store_tool!(h, "t", Dict("content" => Any[]))
        @test BA.trim_history!(db) == (frames = 0, tools = 0)
        @test BA.trim_history!(db; now = later) == (frames = 0, tools = 1)
        close(db)
    end
    # A text cut in the middle of a character keeps whole characters.
    @test BA.trimmed_value("aé" * "b"^10, 2) == "a\n… (cut to save space)"
end

@testset "a database from before the tool times gets them" begin
    mktempdir() do dir
        path = joinpath(dir, "bonitoagents.sqlite")
        raw = BA.SQLite.DB(path)
        BA.create_schema_v1!(raw)
        BA.exec!(raw, "INSERT INTO tools (chat, id, part, body) VALUES ('c', 't', 'call', '{}')")
        BA.DBInterface.close!(raw)
        db = BA.ServerDB(path)
        @test only(BA.query(r -> Int(r.user_version), db.db, "PRAGMA user_version")) == 2
        ts = only(BA.query(r -> String(r.ts), db.db, "SELECT ts FROM tools"))
        @test now(UTC) - BA.parse_history_time(ts) < Minute(1)
        @test BA.trim_history!(db) == (frames = 0, tools = 0)
        close(db)
    end
end

end
