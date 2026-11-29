# Headless: reviewing a BRANCH, committed and pushed, rather than the
# uncommitted changes. Drives the worker-side responder directly.
#
# A branch is reviewed like a pull request: from where it split off its base.
# Diffing the base's tip instead (what the review tab's base field used to do)
# shows every commit the base gained since as the branch undoing it.
@testitem "unit:git_diff_branch" tags = [:unit] begin
    using Test
    using BonitoWorker
    const BW = BonitoWorker

    git(dir, args...) = run(pipeline(`git -C $dir $args`; stdout = devnull, stderr = devnull))
    function commit!(dir, files, message)
        for (name, text) in files
            write(joinpath(dir, name), text)
        end
        git(dir, "add", "-A")
        git(dir, "commit", "-qm", message)
    end
    changed(res) = Set(m.captures[1] for m in eachmatch(r"diff --git a/(\S+)", res["patch"]))

    mktempdir() do dir
        # An upstream with a branch nobody checked out here, and a clone of it.
        upstream = joinpath(dir, "upstream")
        mkpath(upstream)
        git(upstream, "init", "-q", "-b", "main")
        git(upstream, "config", "user.email", "t@example.com")
        git(upstream, "config", "user.name", "TestUser")
        commit!(upstream, ["calc.jl" => "add(a, b) = a + b\n"], "initial")
        git(upstream, "checkout", "-q", "-b", "colleague")
        commit!(upstream, ["colleague.jl" => "theirs() = 1\n"], "colleague")
        git(upstream, "checkout", "-q", "main")
        repo = joinpath(dir, "clone")
        run(pipeline(`git clone -q $upstream $repo`; stdout = devnull, stderr = devnull))
        git(repo, "config", "user.email", "t@example.com")
        git(repo, "config", "user.name", "TestUser")

        # `feature` edits calc.jl and adds helper.jl; afterwards local main gains
        # an unrelated commit, which a branch review must not show.
        git(repo, "checkout", "-q", "-b", "feature")
        commit!(repo, ["calc.jl" => "add(a, b) = a * b\n", "helper.jl" => "helper() = 1\n"], "feature")
        git(repo, "checkout", "-q", "main")
        commit!(repo, ["unrelated.jl" => "unrelated() = 1\n"], "main moves on")

        @testset "a branch that is not checked out" begin
            res = BW.git_diff_response("rid", repo, "", "feature")
            @test !haskey(res, "error")
            # The remote's default branch, not the local main, is the default base.
            @test res["default_base"] == "origin/main"
            @test res["base"] == "origin/main"
            @test changed(res) == Set(["calc.jl", "helper.jl"])
            @test res["worktree"] === false
            @test res["commits"] == 1
            @test !isempty(res["merge_base"])
            # The branch list: local ones (most recent first), and the remote
            # ones without a local branch of the name. `origin/HEAD` is a pointer.
            @test Set(res["branches"]) == Set(["main", "feature"])
            @test res["remote_branches"] == ["origin/colleague"]
            @test res["branch"] == "main"
        end

        @testset "against a base that moved on: from the merge base" begin
            res = BW.git_diff_response("rid", repo, "main", "feature")
            @test res["base"] == "main"
            @test changed(res) == Set(["calc.jl", "helper.jl"])      # no unrelated.jl
            # Without a target the base keeps its old meaning (the working tree
            # against that ref, what an older server asks for), which shows main's
            # newer commit as reverted. Exactly what a branch review must avoid.
            @test "unrelated.jl" in changed(BW.git_diff_response("rid", repo, "feature", ""))
        end

        @testset "a remote branch" begin
            res = BW.git_diff_response("rid", repo, "", "origin/colleague")
            @test changed(res) == Set(["colleague.jl"])
            @test res["worktree"] === false
        end

        @testset "the checked-out branch includes the uncommitted work" begin
            git(repo, "checkout", "-q", "feature")
            res = BW.git_diff_response("rid", repo, "", "feature")
            @test changed(res) == Set(["calc.jl", "helper.jl"])
            @test res["worktree"] === true
            @test res["dirty"] === false
            write(joinpath(repo, "fresh.jl"), "fresh() = 1\n")              # untracked
            write(joinpath(repo, "helper.jl"), "helper() = 2\n")            # edited
            res = BW.git_diff_response("rid", repo, "", "feature")
            @test changed(res) == Set(["calc.jl", "helper.jl", "fresh.jl"])
            @test res["dirty"] === true
            @test occursin("helper() = 2", res["patch"])
            # The uncommitted changes alone are still just those.
            @test changed(BW.git_diff_response("rid", repo, "", "")) == Set(["helper.jl", "fresh.jl"])
            # A branch that is not checked out has no files on disk to add.
            @test "fresh.jl" ∉ changed(BW.git_diff_response("rid", repo, "", "main"))
        end

        @testset "a detached HEAD is the checked-out entry" begin
            git(repo, "stash", "-q", "-u")
            git(repo, "checkout", "-q", "--detach", "feature")
            res = BW.git_diff_response("rid", repo, "", "HEAD")
            @test res["branch"] == "HEAD"
            @test res["worktree"] === true
            @test changed(res) == Set(["calc.jl", "helper.jl"])
            git(repo, "checkout", "-q", "feature")
        end

        @testset "bad refs say so" begin
            @test occursin("not a branch or commit", BW.git_diff_response("rid", repo, "", "no-such-branch")["error"])
            @test occursin("not a branch or commit", BW.git_diff_response("rid", repo, "no-such-base", "feature")["error"])
            # Never handed to git as an option.
            @test occursin("not a branch or commit", BW.git_diff_response("rid", repo, "--output=x", "feature")["error"])
        end

        @testset "no default base" begin
            lone = joinpath(dir, "lone")
            mkpath(lone)
            git(lone, "init", "-q", "-b", "trunk")
            git(lone, "config", "user.email", "t@example.com")
            git(lone, "config", "user.name", "TestUser")
            commit!(lone, ["a.jl" => "a() = 1\n"], "initial")
            @test occursin("name a base branch", BW.git_diff_response("rid", lone, "", "trunk")["error"])
            # Named, it works.
            res = BW.git_diff_response("rid", lone, "trunk", "trunk")
            @test !haskey(res, "error")
            @test res["default_base"] == ""
        end
    end
end
