# ── The file explorer ────────────────────────────────────────────────────────
# The server shows a folder of this machine with BonitoFiles, in a Julia process
# of its own (an eval host's session). That process runs in an environment of its
# own, so what the explorer needs never holds back an update of the worker, and
# a worker that cannot install it works as before.
#
# A worker prepares it after it connected to the server (`prepare_files_env!`).
# The server asks for it (`files_env`) when a folder is to be shown.

"The BonitoFiles that goes with this worker build (BonitoAgents/test/Project.toml has the same)."
const FILES_PACKAGE = (url = "https://github.com/SimonDanisch/BonitoFiles.jl",
                       rev = "bf4e34c0a9f2d2ad977838a87d580aba86e9c705")

"The explorer's packages could not be installed; the message says why."
struct FilesEnvError <: Exception
    message::String
end
Base.showerror(io::IO, e::FilesEnvError) = print(io, e.message)

"""
    files_env!(w) -> String

The environment the explorer runs in, installed first if it is not there or not
the one for this build. One install at a time: who asks meanwhile waits for it.
"""
function files_env!(w::Worker; dir::AbstractString = joinpath(config_dir(), "files-env"),
                    install = install_files_env!, project = Pkg.project())
    Sys.iswindows() && throw(FilesEnvError("The file explorer does not run on Windows yet."))
    # A worker of a checkout (the dev server) has it among its own packages.
    haskey(project.dependencies, "BonitoFiles") && return dirname(project.path)
    wanted = files_spec(w.config.update_config)
    @lock w.files_lock begin
        stamp = joinpath(dir, "installed.json")
        if !isfile(stamp) || JSON.parse(read(stamp, String)) != wanted
            rm(stamp; force = true)
            install(dir, wanted)
            write(stamp, JSON.json(wanted))
        end
    end
    return String(dir)
end

# Bonito as the server has it, whose page the explorer is part of. A worker the
# server never told a build has the registry's.
function files_spec(config::Union{AbstractDict,Nothing})
    server = config === nothing ? nothing : configured_update_spec(config)
    return Dict{String,Any}("url" => FILES_PACKAGE.url, "rev" => FILES_PACKAGE.rev, "julia" => string(VERSION),
        "bonito_url" => server === nothing ? "" : server["bonito_url"],
        "bonito_rev" => server === nothing ? "" : server["bonito_rev"])
end

# In a subprocess, as `develop_checkout!`: Pkg here would change this process's
# active environment. What it says is the error when it fails.
function install_files_env!(dir::AbstractString, spec::AbstractDict)
    mkpath(dir)
    code = """
        import Pkg
        url, rev, bonito_url, bonito_rev = ARGS
        bonito = isempty(bonito_url) ? Pkg.PackageSpec(name = "Bonito") :
                                       Pkg.PackageSpec(name = "Bonito", url = bonito_url, rev = bonito_rev)
        Pkg.add([Pkg.PackageSpec(name = "BonitoFiles", url = url, rev = rev), bonito])
        Pkg.update()
        Pkg.precompile()
        """
    args = String[spec["url"], spec["rev"], spec["bonito_url"], spec["bonito_rev"]]
    logfile = joinpath(config_dir(), "files-env.log")
    @info "BonitoWorker: installing the file explorer" dir
    ok = open(logfile, "w") do io
        success(pipeline(`$(julia_bin()) --project=$dir --startup-file=no -e $code $args`; stdout = io, stderr = io))
    end
    ok || throw(FilesEnvError("Installing the file explorer failed; the whole log is $logfile:\n" *
                              join(last(readlines(logfile), 15), '\n')))
    @info "BonitoWorker: the file explorer is installed"
    return nothing
end

# After connecting: a worker that updates itself from its server installs the
# explorer, so the first folder somebody opens does not wait for it.
function prepare_files_env!(w::Worker)
    (w.config.update_config === nothing || Sys.iswindows()) && return nothing
    Base.errormonitor(@async try
        files_env!(w)
    catch e
        e isa FilesEnvError || rethrow()
        # Tried again when the server asks for it.
        @warn "BonitoWorker: no file explorer yet" reason = e.message
    end)
    return nothing
end

function handle_files_env(w::Worker, ws, cmd::AbstractDict)
    reply = Dict{String,Any}("type" => "files_env_response", "request_id" => String(get(cmd, "request_id", "")))
    try
        reply["env_path"] = files_env!(w)
    catch e
        e isa FilesEnvError || rethrow()
        reply["error"] = e.message
    end
    send_control(ws, reply)
    return nothing
end
