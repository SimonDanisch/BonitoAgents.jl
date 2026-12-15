@testitem "unit:show_tool" tags = [:unit] begin

# Tests for the `bt_show` file-preview path, end to end:
#
#   bt_show (BonitoMCP)  → emits `shown: <path> (<mime>, <size>)`
#   parse_show_path       → pulls the path back out of that reference
#   ShowTool / fetch_show_file → resolves the worker path to a server file
#   render_show_file      → picks <img> / <video> / Monaco / caption by ext
#   Bonito Range support  → 206 + Content-Range so <video> actually plays
#
# All headless — no Electron, no live worker (the fetch is exercised via the
# "already on the server" short-circuit; the worker WS itself is covered by the
# transfer tests).

using Test
using Dates
using BonitoAgents
using BonitoMCP
using Bonito
const BT = BonitoAgents

# Classify what `render_show_file` produced without needing a live session, by
# the class of its root: printed without a session, a viewer's style sheet
# (`FileViewStyles`) comes out as text naming every viewer's classes.
root_class(node) = node isa Bonito.Hyperscript.Node ? get(Bonito.Hyperscript.attrs(node), "class", "") : ""

function show_kind(node)
    node isa BT.CodeView && return :text
    node isa BT.MeshViewer && return :mesh
    cls = root_class(node)
    for (c, kind) in ("bt-fv-notebook" => :notebook, "bt-fv-table-wrap" => :table,
                      "bt-fv-markdown" => :markdown, "bt-fv-hex-wrap" => :binary,
                      "bt-fv-frame-wrap" => :frame, "bt-fv-audio-wrap" => :audio,
                      "bt-tool-empty" => :caption, "bt-tool-error" => :error)
        occursin(c, cls) && return kind
    end
    s = sprint(show, node)
    occursin("<img", s)   && return :image
    occursin("<video", s) && return :video
    return :unknown
end

newstate() = BT.ServerState(; state_dir = mktempdir(),
                              working_dir = mktempdir())

@testset "bt_show / ShowTool" begin

    @testset "parse_show_path" begin
        @test BT.parse_show_path("shown: /a/b/v.mp4 (video/mp4, 2.5MB)") == "/a/b/v.mp4"
        @test BT.parse_show_path("shown: .bonitoAgents/show/x.png")        == ".bonitoAgents/show/x.png"
        @test BT.parse_show_path("shown: /tmp/f.txt")                    == "/tmp/f.txt"
        @test BT.parse_show_path("shown: /a.png (image/png, 1KB)\nmore") == "/a.png"
        @test BT.parse_show_path("not a show reference")                 === nothing
        @test BT.parse_show_path("")                                     === nothing
    end

    @testset "a shown file's card: the agent's title, the file's name and path" begin
        @test BT.parse_show_size("shown: /p/loss.png (image/png, 48.2KB)") == "48.2KB"
        @test BT.parse_show_size("shown: /p/a b.png (image/png, 1.2 MB)\nmore") == "1.2 MB"
        @test BT.parse_show_size("shown: /p/plain") === nothing

        # The tool takes a title and says so; the reference stays the same.
        schema = only(t for t in BonitoMCP.TOOLS if t.name == "bt_show").input_schema
        @test haskey(schema["properties"], "title") && schema["required"] == ["path"]
        mktempdir() do dir
            f = joinpath(dir, "loss.png"); write(f, rand(UInt8, 10))
            res = BonitoMCP.julia_show_handler(Dict("path" => f, "title" => "Loss after 200 epochs"))
            @test res["isError"] == false && BT.parse_show_path(res["content"][1]["text"]) == f
        end

        ACP = BonitoAgents.AgentClientProtocol
        card(id, raw) = (m = BT.build_mcp_msg(BT.ShowToolMsg,
                             BT.Message(id, "other", "mcp__btworker__bt_show", "", "completed", "", 0.0, 0.0, nothing),
                             "btworker", "bt_show"); BT.apply_input!(m, raw); m)
        ref = ACP.ToolContent[ACP.TextContent("shown: /p/out/loss.png (image/png, 48.2KB)")]
        snap = (; content = ref)

        captioned = card("cap", Dict("path" => "/p/out/loss.png", "title" => "  Loss after\n200 `epochs`  "))
        @test captioned.caption == "Loss after 200 epochs"      # one line, no backticks: the history keeps it
        @test BT.snap_title(captioned, "mcp__btworker__bt_show") == "Loss after 200 epochs"
        @test BT.snap_summary(captioned, snap) == "loss.png · 48.2KB"

        plain = card("plain", Dict("path" => "/p/out/loss.png"))
        @test BT.snap_title(plain, "mcp__btworker__bt_show") == "loss.png"
        @test BT.snap_summary(plain, snap) == "48.2KB"
        # Before its arguments arrive the card is the tool.
        @test BT.snap_title(card("early", Dict{String,Any}()), "") == "bt_show"

        # The header: the title, and the path its tooltip and link carry.
        history = BT.ChatHistory(BT.ServerDB(joinpath(mktempdir(), "bonitoagents.sqlite")), "show")
        BT.persist_tool_content!(history, ACP.MCPCall("cap", "other", "mcp__btworker__bt_show", "completed",
            ref, ACP.MessageStream{ACP.ToolCall}(), "btworker", "bt_show",
            Dict{String,Any}("path" => "/p/out/loss.png", "title" => "Loss after 200 epochs")))
        d = BT.tool_header_dict(captioned, history)
        @test d["title"] == "Loss after 200 epochs"
        @test d["edit_path"] == "/p/out/loss.png"
        @test d["tool"] == "bt_show"                             # the filter still knows it
    end

    @testset "bt_show tool handler (BonitoMCP)" begin
        @test BonitoMCP.show_mime_from_path("/x/a.mp4")  == "video/mp4"
        @test BonitoMCP.show_mime_from_path("/x/a.PNG")  == "image/png"   # case-insensitive
        @test BonitoMCP.show_mime_from_path("/x/a.weird") == "application/octet-stream"

        mktempdir() do dir
            f = joinpath(dir, "clip.mp4"); write(f, rand(UInt8, 100))
            res = BonitoMCP.julia_show_handler(Dict("path" => f))
            @test res["isError"] == false
            txt = res["content"][1]["text"]
            @test startswith(txt, "shown: $f (video/mp4, ")
            # the chat side must be able to recover the path from that text
            @test BT.parse_show_path(txt) == f

            cd(dir) do
                relative = BonitoMCP.julia_show_handler(Dict("path" => "clip.mp4"))
                @test BT.parse_show_path(relative["content"][1]["text"]) == f
            end

            @test BonitoMCP.julia_show_handler(Dict("path" => ""))["isError"] == true
            @test BonitoMCP.julia_show_handler(Dict("path" => joinpath(dir, "nope")))["isError"] == true
        end
    end

    @testset "fetch_show_file path resolution" begin
        state = newstate()
        cwd = mktempdir()

        # Relative path already mirrored on the server → returned as-is, no fetch.
        mkpath(joinpath(cwd, "sub"))
        write(joinpath(cwd, "sub", "a.png"), UInt8[0x89,0x50,0x4e,0x47])
        st_rel = BT.ShowTool(state, "", cwd, "sub/a.png")
        @test BT.fetch_show_file(st_rel) == joinpath(cwd, "sub", "a.png")

        # Absolute path outside any project → server-side cache location.
        cache = joinpath(cwd, ".bt-show-cache", "out.png")
        mkpath(dirname(cache)); write(cache, UInt8[1,2,3])
        st_abs = BT.ShowTool(state, "", cwd, "/somewhere/else/out.png")
        @test BT.fetch_show_file(st_abs) == cache

        # Not present and no worker to fetch from → throws (no silent empty).
        st_missing = BT.ShowTool(state, "", cwd, "sub/missing.png")
        @test_throws Exception BT.fetch_show_file(st_missing)
    end

    @testset "media is a link to the worker's file, never a copy" begin
        # A video whose worker does not answer: the card gets its link at once,
        # without asking the worker or copying anything. It used to stat first
        # and, when the worker was slow to answer, copy the whole file to the
        # server; the video sat blank until that was done.
        state = newstate()
        cwd = mktempdir()
        state.projects[]["p1"] = BT.ProjectInfo("p1", "media", "w-gone", cwd, "/home/w/proj", BT.now(BT.UTC))
        st = BT.ShowTool(state, "p1", cwd, "renders/clip.mp4")
        t0 = time()
        src = BT.show_media_src(st)
        @test time() - t0 < 1.0
        @test src == BT.worker_file_url(state, "w-gone", "/home/w/proj/renders/clip.mp4")
        @test !ispath(BT.show_server_path(st))            # nothing on the server
    end

    # `file_kind` is the single decision point every renderer dispatches on —
    # pure, so it's worth pinning exactly. The interesting cases are the ones
    # that used to be lumped together as "not text": .ogg is AUDIO (not a video
    # container), .ico and .svg are images, .pdf beats the binary-extension list,
    # and anything unrecognised (including extensionless) stays TEXT rather than
    # being refused.
    @testset "file_kind dispatch" begin
        k(p) = nameof(typeof(BT.file_kind(p)))
        @test k("a.png") == :ImageFile
        @test k("a.SVG") == :ImageFile        # case-insensitive
        @test k("a.ico") == :ImageFile
        @test k("a.mp4") == :VideoFile
        @test k("a.ogv") == :VideoFile
        @test k("a.ogg") == :AudioFile
        @test k("a.flac") == :AudioFile
        @test k("README.md") == :MarkdownFile
        @test k("data.csv") == :TableFile
        @test k("data.tsv") == :TableFile
        @test k("nb.ipynb") == :NotebookFile
        @test k("m.obj") == :MeshFile
        @test k("m.glb") == :MeshFile && k("m.gltf") == :MeshFile
        @test k("doc.pdf") == :PDFFile
        @test k("page.html") == :HTMLFile
        @test k("a.jl") == :TextFile
        @test k("Makefile") == :TextFile      # extensionless still opens
        @test k("weird.qqq") == :TextFile     # unknown extension still opens
        @test k("bundle.zip") == :BinaryFile

        # `editor_openable` is exactly "the Monaco editor can hold this".
        @test BT.editor_openable("a.jl")
        @test BT.editor_openable("Makefile")
        @test !BT.editor_openable("a.png")
        @test !BT.editor_openable("bundle.zip")

        # Only kinds with a rendered view AND a text you'd want to fix offer the
        # Preview/Source toggle.
        @test BT.has_source_view(BT.MarkdownFile(), "a.md")
        @test BT.has_source_view(BT.ImageFile(), "a.svg")
        @test !BT.has_source_view(BT.ImageFile(), "a.png")
        @test !BT.has_source_view(BT.VideoFile(), "a.mp4")
    end

    @testset "render_show_file element selection" begin
        state = newstate()
        cwd = mktempdir()
        write(joinpath(cwd, "a.png"), UInt8[0x89,0x50,0x4e,0x47])
        write(joinpath(cwd, "v.mp4"), rand(UInt8, 32))
        write(joinpath(cwd, "a.mp3"), rand(UInt8, 32))
        write(joinpath(cwd, "n.txt"), "hello")
        write(joinpath(cwd, "x.bin"), UInt8[0,1,2,3,4,5,6,7])
        write(joinpath(cwd, "r.md"),  "# Title\n\nbody text\n")
        write(joinpath(cwd, "t.csv"), "name,value\nfoo,1\nbar,2.5\n")
        write(joinpath(cwd, "m.obj"), "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
        write(joinpath(cwd, "p.html"), "<h1>hi</h1>")
        write(joinpath(cwd, "nb.ipynb"),
              """{"cells":[{"cell_type":"markdown","source":["# NB\\n"]},""" *
              """{"cell_type":"code","source":["1+1\\n"],"outputs":[]}],""" *
              """"metadata":{"kernelspec":{"language":"julia"}}}""")
        # A `.txt` that is actually binary: the extension says text, the NUL
        # sniff overrules it and we hex-dump instead of showing garbage as code.
        write(joinpath(cwd, "lying.txt"), UInt8[0x41, 0x00, 0x42, 0x43])

        kind(p) = show_kind(BT.render_show_file(BT.ShowTool(state, "", cwd, p)))
        @test kind("a.png")     == :image
        @test kind("v.mp4")     == :video
        @test kind("a.mp3")     == :audio
        @test kind("n.txt")     == :text
        @test kind("x.bin")     == :binary
        @test kind("r.md")      == :markdown
        @test kind("t.csv")     == :table
        @test kind("m.obj")     == :mesh
        @test kind("p.html")    == :frame
        @test kind("nb.ipynb")  == :notebook
        @test kind("lying.txt") == :binary
    end

    @testset "hex dump" begin
        txt = BT.hexdump_text(Vector{UInt8}(codeunits("Hi!\x00\x01")))
        @test occursin("00000000", txt)
        @test occursin("48 69 21 00 01", txt)
        @test occursin("|Hi!..|", txt)         # non-printables collapse to '.'
        # Only the head is dumped, and the caller is told so (hexdump_node).
        long = BT.hexdump_text(zeros(UInt8, 10_000); limit = 32)
        @test count(==('\n'), long) == 2       # 32 bytes = 2 lines of 16
    end

    @testset "delimited parsing (csv / tsv)" begin
        pd = BT.parse_delimited
        @test pd("a,b\n1,2", ',') == [["a","b"], ["1","2"]]
        @test pd("a,b\n1,2\n", ',') == [["a","b"], ["1","2"]]     # trailing newline
        @test pd("a\tb\n1\t2", '\t') == [["a","b"], ["1","2"]]
        # Quoted fields: the delimiter inside quotes is DATA, and "" is a quote.
        @test pd("a,b\n\"x,y\",2", ',') == [["a","b"], ["x,y","2"]]
        @test pd("a\n\"he said \"\"hi\"\"\"", ',') == [["a"], ["he said \"hi\""]]
        # CRLF is stripped, not turned into a stray field.
        @test pd("a,b\r\n1,2\r\n", ',') == [["a","b"], ["1","2"]]
    end

    @testset "Bonito HTTP Range support" begin
        pr = Bonito.parse_byte_range
        @test pr("bytes=0-3", 10)   == (0, 3)
        @test pr("bytes=5-", 10)    == (5, 9)
        @test pr("bytes=-3", 10)    == (7, 9)
        @test pr("", 10)            === nothing
        @test pr("bytes=20-30", 10) === nothing
        @test pr("bytes=0-3", 0)    === nothing

        mktempdir() do dir
            f = joinpath(dir, "blob"); write(f, UInt8.(1:10))
            H = Bonito.HTTP
            r200 = Bonito.serve_asset(H.Request("GET", "/f"), nothing, f, "video/mp4", "no-cache")
            @test r200.status == 200
            @test H.header(r200, "Accept-Ranges") == "bytes"
            @test length(r200.body) == 10

            r206 = Bonito.serve_asset(H.Request("GET", "/f", ["Range" => "bytes=2-5"]),
                                      nothing, f, "video/mp4", "no-cache")
            @test r206.status == 206
            @test H.header(r206, "Content-Range") == "bytes 2-5/10"
            @test r206.body == UInt8[3, 4, 5, 6]
        end
    end

    @testset "show_server_path + auto-expand flag" begin
        state = newstate()
        cwd = mktempdir()
        # relative → server mirror under cwd; absolute-outside → cache.
        @test BT.show_server_path(BT.ShowTool(state, "", cwd, "sub/x.png")) ==
              joinpath(cwd, "sub", "x.png")
        @test BT.show_server_path(BT.ShowTool(state, "", cwd, "/elsewhere/y.png")) ==
              joinpath(cwd, ".bt-show-cache", "y.png")

        # tool_header_dict flags a bt_show tool for auto-expand (its persisted
        # content carries a `shown:` ref); a normal tool gets no expand flag.
        ACP = BonitoAgents.AgentClientProtocol
        history = BT.ChatHistory(BT.ServerDB(joinpath(mktempdir(), "bonitoagents.sqlite")), "show")
        showtc = ACP.GenericTool("tid", "other", "bt_show", "completed",
                                  ACP.ToolContent[ACP.TextContent("shown: /x/v.mp4 (video/mp4, 1MB)")],
                                  ACP.MessageStream{ACP.ToolCall}())
        BT.persist_tool_content!(history, showtc)
        @test BT.tool_header_dict(BT.GenericToolMsg(BT.Message("tid","other","","bt_show","completed","",
                                                     0.0, 0.0, nothing)), history)["expand"] == true

        readtc = ACP.GenericTool("tid2", "read", "cat", "completed",
                                  ACP.ToolContent[ACP.TextContent("plain file contents")],
                                  ACP.MessageStream{ACP.ToolCall}())
        BT.persist_tool_content!(history, readtc)
        @test !haskey(BT.tool_header_dict(BT.GenericToolMsg(BT.Message("tid2","read","","cat","completed","",
                                                              0.0, 0.0, nothing)), history), "expand")
    end

    @testset "show_mime on the wire (native-image toggle)" begin
        # parse_show_mime: extracts the mime from the reference tail.
        @test BT.parse_show_mime("shown: /a/b.png (image/png, 34 KB)") == "image/png"
        @test BT.parse_show_mime("shown: /a/b c.png (image/png, 1.2 MB)") == "image/png"
        @test BT.parse_show_mime("shown: /x/v.mp4 (video/mp4, 1MB)") == "video/mp4"
        # Older refs without the parenthesized tail → no mime, no crash.
        @test BT.parse_show_mime("shown: /a/plain") === nothing
        @test BT.parse_show_mime("not a show ref") === nothing

        # tool_header_dict ships show_mime alongside expand for image shows.
        ACP = BonitoAgents.AgentClientProtocol
        history = BT.ChatHistory(BT.ServerDB(joinpath(mktempdir(), "bonitoagents.sqlite")), "show")
        imgtc = ACP.GenericTool("img1", "other", "bt_show", "completed",
                                 ACP.ToolContent[ACP.TextContent("shown: /p/plot.png (image/png, 34 KB)")],
                                 ACP.MessageStream{ACP.ToolCall}())
        BT.persist_tool_content!(history, imgtc)
        d = BT.tool_header_dict(BT.GenericToolMsg(BT.Message("img1","other","","bt_show","completed","",
                                                   0.0, 0.0, nothing)), history)
        @test d["expand"] == true
        @test d["show_mime"] == "image/png"

        # Non-show tools carry no show_mime.
        plaintc = ACP.GenericTool("p1", "read", "cat", "completed",
                                   ACP.ToolContent[ACP.TextContent("file contents")],
                                   ACP.MessageStream{ACP.ToolCall}())
        BT.persist_tool_content!(history, plaintc)
        @test !haskey(BT.tool_header_dict(BT.GenericToolMsg(BT.Message("p1","read","","cat","completed","",
                                                              0.0, 0.0, nothing)), history), "show_mime")

        # Inline image content (e.g. Read on a PNG) ships its mime too —
        # but does NOT auto-expand (that's bt_show's behavior only).
        imgread = ACP.GenericTool("r1", "read", "Read x.png", "completed",
                                   ACP.ToolContent[ACP.ImageContent("aGk=", "image/png")],
                                   ACP.MessageStream{ACP.ToolCall}())
        BT.persist_tool_content!(history, imgread)
        d2 = BT.tool_header_dict(BT.GenericToolMsg(BT.Message("r1","read","","Read x.png","completed","",
                                                    0.0, 0.0, nothing)), history)
        @test d2["show_mime"] == "image/png"
        @test !haskey(d2, "expand")

        # tool_media_mime: show ref wins over inline images; text-only → nothing.
        @test BT.tool_media_mime(Any[ACP.TextContent("shown: /a.png (image/png, 1 KB)"),
                                     ACP.ImageContent("aGk=", "image/jpeg")]) == "image/png"
        @test BT.tool_media_mime(Any[ACP.TextContent("hello")]) === nothing
    end
end

end
