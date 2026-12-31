# `bt_show` answers with a reference: the chat renders what it points at. A file
# names its type and size, a folder how much is in it.

using Test, BonitoMCP

@testset "bt_show" begin
    show(path) = BonitoMCP.julia_show_handler(Dict("path" => path))
    text(reply) = only(reply["content"])["text"]
    dir = mktempdir()
    file = joinpath(dir, "plot.png")
    write(file, zeros(UInt8, 2048))
    @test text(show(file)) == "shown: $file (image/png, 2.0KB)"
    @test text(show(dir)) == "shown: $dir (inode/directory, 1 item)"
    touch(joinpath(dir, "notes.md"))
    @test text(show(dir)) == "shown: $dir (inode/directory, 2 items)"
    gone = show(joinpath(dir, "nothing.png"))
    @test gone["isError"] && occursin("no such file or folder", text(gone))
end
