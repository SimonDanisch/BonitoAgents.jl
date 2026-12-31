# The environment the file explorer runs in (files_env.jl): installed once per
# build, however many ask for it at a time, and again after a failure.

using Test
using BonitoWorker
const BW = BonitoWorker

@testset "the file explorer's environment" begin
    if Sys.iswindows()
        @test_skip "the explorer does not run on Windows yet"
    else
        spec = Dict{String,Any}("repo" => "r", "rev" => "main", "source_id" => "abc",
                                "bonito_url" => "https://example.invalid/Bonito.jl", "bonito_rev" => "v1")
        config = Dict{String,Any}("update_spec" => spec)
        w = BW.Worker(BW.WorkerConfig(; server_url = "http://127.0.0.1:1", worker_id = "files-env", name = "n",
                                      mcp_command = "julia", mcp_arguments = String[],
                                      projects_root = mktempdir(), update_config = config))
        dir = joinpath(mktempdir(), "files-env")
        installs = Dict{String,Any}[]
        # An installed worker's own packages; a checkout's may have the explorer.
        project = (path = "/w/Project.toml", dependencies = Dict("BonitoWorker" => nothing))
        install(dir, spec) = (mkpath(dir); sleep(0.2); push!(installs, spec); nothing)

        # Three ask at the same time: one installs, all get it.
        found = fetch.([Threads.@spawn(BW.files_env!(w; dir, install, project)) for _ in 1:3])
        @test all(==(dir), found) && length(installs) == 1
        # Bonito is the server's, whose page the explorer is part of.
        @test (only(installs)["bonito_url"], only(installs)["bonito_rev"]) == (spec["bonito_url"], "v1")
        @test only(installs)["url"] == BW.FILES_PACKAGE.url
        BW.files_env!(w; dir, install, project)
        @test length(installs) == 1

        # The server got another Bonito: installed again.
        spec["bonito_rev"] = "v2"
        broken(dir, spec) = throw(BW.FilesEnvError("no network"))
        @test_throws BW.FilesEnvError BW.files_env!(w; dir, install = broken, project)
        BW.files_env!(w; dir, install, project)
        @test length(installs) == 2 && last(installs)["bonito_rev"] == "v2"

        # A checkout that has it: nothing to install.
        with_files = (path = "/w/Project.toml", dependencies = Dict("BonitoFiles" => nothing))
        @test BW.files_env!(w; dir, install = broken, project = with_files) == "/w"

        # A worker no server ever told a build: the registry's Bonito.
        @test BW.files_spec(nothing)["bonito_url"] == ""
    end
end
