# bt_show — display a file from the worker's disk in the chat as a
# collapsible preview. Trivial wrapper: takes a path, returns a `shown:`
# text reference. The chat-side render_tool_body parses the reference,
# fetches the file via the worker control WS's fetch_blob command, and
# renders an inline preview based on the file's extension/MIME.
#
# bt_julia_eval already auto-saves rich values to <env>/.bonitoAgents/show/
# when their richest MIME is image/HTML/SVG, so the typical flow is:
#
#   1. agent calls bt_julia_eval(some_makie_figure) — gets `shown: …`
#      reference back alongside the text repr; bytes stay on disk
#   2. agent decides the user should see it; calls bt_show(path=…)
#      with the path from step 1, OR with any other file already on
#      the worker's disk (downloads, generated files, etc.)
#
# The bt_show response intentionally has no MIME chain or eval — those
# live in bt_julia_eval. Here we just emit a reference; the chat side
# infers MIME from the extension at render time.

const SHOW_KNOWN_MIMES = Dict{String,String}(
    ".png" => "image/png",   ".jpg" => "image/jpeg",  ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",   ".webp" => "image/webp", ".svg" => "image/svg+xml",
    ".bmp" => "image/bmp",   ".avif" => "image/avif", ".ico" => "image/x-icon",
    ".mp4" => "video/mp4",   ".webm" => "video/webm", ".mov" => "video/quicktime",
    ".ogv" => "video/ogg",   ".m4v" => "video/mp4",
    ".mp3" => "audio/mpeg",  ".wav" => "audio/wav",   ".ogg" => "audio/ogg",
    ".flac" => "audio/flac", ".m4a" => "audio/mp4",   ".opus" => "audio/opus",
    ".html" => "text/html",  ".htm" => "text/html",   ".pdf" => "application/pdf",
    ".json" => "application/json",
    ".md" => "text/markdown", ".txt" => "text/plain",  ".log" => "text/plain",
    ".jl" => "text/x-julia",  ".py" => "text/x-python", ".js" => "text/javascript",
    ".csv" => "text/csv",     ".tsv" => "text/tab-separated-values",
    ".ipynb" => "application/x-ipynb+json",
    # Geometry: no registered types for most of these, so `model/*` is the
    # closest honest answer. The chat picks its viewer from the EXTENSION
    # (`file_kind`), not from this — the mime only rides along in the reference
    # text for the reader's benefit.
    ".obj" => "model/obj",   ".stl" => "model/stl",   ".ply" => "model/ply",
    ".off" => "model/off",   ".glb" => "model/gltf-binary",
    ".gltf" => "model/gltf+json",
)

function show_mime_from_path(path::AbstractString)
    ext = lowercase(splitext(path)[2])
    return get(SHOW_KNOWN_MIMES, ext, "application/octet-stream")
end

function bt_show_format_bytes(n::Integer)
    n < 1024     && return "$(n)B"
    n < 1024^2   && return string(round(n / 1024;     digits = 1), "KB")
    n < 1024^3   && return string(round(n / 1024^2;   digits = 1), "MB")
                    return string(round(n / 1024^3;   digits = 2), "GB")
end

function julia_show_handler(args::AbstractDict)
    path = String(get(args, "path", ""))
    isempty(path) && return Dict{String,Any}(
        "content" => [Dict("type" => "text", "text" => "error: missing `path`")],
        "isError" => true,
    )
    isdir(path) && return show_folder(abspath(path))
    isfile(path) || return Dict{String,Any}(
        "content" => [Dict("type" => "text", "text" => "error: no such file or folder: $path")],
        "isError" => true,
    )
    # Persist the location as the tool sees it now. A later chat view may have
    # a different working directory and must not reinterpret a relative path.
    path = abspath(path)
    mime = show_mime_from_path(path)
    sz   = filesize(path)
    text = "shown: $path ($mime, $(bt_show_format_bytes(sz)))"
    return Dict{String,Any}(
        "content" => [Dict("type" => "text", "text" => text)],
        "isError" => false,
    )
end

# A folder: the chat shows it with the file explorer of its worker.
function show_folder(path::AbstractString)
    n = try
        length(readdir(path))
    catch e
        e isa Base.IOError || rethrow()
        return Dict{String,Any}("content" => [Dict("type" => "text", "text" => "error: " * sprint(showerror, e))],
                                "isError" => true)
    end
    text = "shown: $path (inode/directory, $n item$(n == 1 ? "" : "s"))"
    return Dict{String,Any}("content" => [Dict("type" => "text", "text" => text)], "isError" => false)
end

const SHOW_DESCRIPTION = """
Display a file or a folder from the worker's disk in the chat as a collapsible preview.

Trivial: just hand it a path, and a `title` saying what it shows ("Loss after
200 epochs", "Rendered frame 144"): the card wears it, with the file's name and
path beside it. Without one the card is named after the file. The chat-side
renderer fetches the file lazily and inlines the best view for it — the same
viewer the user gets when they open the file in a tab:

  • png · jpg · gif · webp · svg · bmp · avif · ico → inline `<img>` (click to enlarge)
  • mp4 · webm · mov · ogv                          → `<video controls>`, range-streamed
  • mp3 · wav · flac · ogg · m4a · opus             → `<audio controls>`
  • md                                              → RENDERED markdown
  • csv · tsv                                       → a sortable, filterable table
  • ipynb                                           → notebook cells with their outputs
  • obj · stl · ply · off · glb · gltf              → an interactive 3D view, with a glTF's or
                                                      OBJ's textures and materials
  • pdf · html                                      → the rendered document (sandboxed)
  • source / text / unknown / extensionless         → Monaco, syntax-highlighted
  • binary                                          → a hex + ASCII dump of the head
  • a folder                                        → a file explorer on it, with thumbnails of
                                                      pictures, videos, PDFs and 3D models

Many results at once (rendered frames, plots, exported meshes) belong in a folder
of their own: show that one folder instead of one file after the other.

The file's bytes never enter your conversation context. You only emit a
reference; the chat does the rest.

Showing the SAME path twice is fine and does the right thing: the chat re-fetches
whenever the worker's copy has changed, so re-rendering a plot to
`/tmp/plot.png` and showing it again displays the NEW picture, not the first one.
Reach for a fresh filename when you want both versions side by side, not to dodge
a stale preview.

Common flow:
  1. Run `bt_julia_eval` for any value with rich output (Makie / Plots
     figure, Colorant matrix, DataFrame with HTML show). The eval
     auto-writes the rendered output to <env>/.bonitoAgents/show/<id>.<ext>
     and returns the `shown: …` path alongside the text repr.
  2. Pass that path to `bt_show` (or any other path on the worker) when
     you want the user to see the file inline.

Use this for: showing a Makie figure you just rendered; surfacing a log or HTML
report you just generated; displaying any image / video / dataset / model on the
worker's disk. If in doubt, show it — every file type has a viewer, and a
preview the user can look at beats a paragraph describing one.
"""

register!(
    "bt_show", SHOW_DESCRIPTION,
    Dict{String,Any}(
        "type" => "object",
        "properties" => Dict{String,Any}(
            "path" => Dict("type"=>"string",
                            "description"=>"Path on the worker to a file or folder to display in the chat. Absolute or relative to the worker's cwd."),
            "title" => Dict("type"=>"string",
                            "description"=>"What the file shows, in a few words, e.g. \"Loss after 200 epochs\". The card's title; the file name when omitted."),
        ),
        "required" => ["path"],
    ),
    julia_show_handler,
)
