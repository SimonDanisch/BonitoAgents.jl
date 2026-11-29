# Reviewing a BRANCH that is already committed and pushed, not only the
# uncommitted changes.
#
# The tab could only show the working tree against HEAD, so a finished branch
# had nothing to review. Its base field diffed the working tree against a ref's
# TIP, which for a base that moved on shows every newer commit of the base as
# the branch reverting it. Now the header picks what is reviewed, and a branch
# is diffed from where it split off its base, like a pull request. What this
# pins that `unit:git_diff_branch` cannot:
#
#   * the picker is filled from the worker's branch list, checked-out first;
#   * picking a branch that is not checked out shows its commits and nothing of
#     the base's newer ones, against origin's default branch by default;
#   * a comment on it tells the agent which branch, and that its line numbers
#     are not the files on disk;
#   * the pick survives a page reload;
#   * the checked-out branch includes the uncommitted work on top.
#
# Its own dev_server and ONE chat, like `review_folder.jl`: two review panels
# in a window cannot be told apart by `querySelector`.
using Test
isdefined(@__MODULE__, :TestKit) || include(joinpath(@__DIR__, "..", "testkit", "TestKit.jl"))
using .TestKit
const TK = TestKit

const RB_DIR      = mktempdir()
const RB_UPSTREAM = joinpath(RB_DIR, "upstream")
const RB_REPO     = joinpath(RB_DIR, "clone")
const RB_REVIEW   = ".bw-ws-panel[data-panel-id^=\"review:\"] .bt-review"

rb_git(dir, args...) = run(pipeline(`git -C $dir $args`; stdout = devnull, stderr = devnull))

function rb_commit!(dir, files, message)
    for (name, text) in files
        write(joinpath(dir, name), text)
    end
    rb_git(dir, "add", "-A")
    rb_git(dir, "commit", "-qm", message)
end

# An upstream, a clone with `feature` committed and pushed, and then local main
# moving on with an unrelated commit. Checked out: main, nothing uncommitted.
function init_branch_repo!()
    mkpath(RB_UPSTREAM)
    rb_git(RB_UPSTREAM, "init", "-q", "-b", "main")
    rb_git(RB_UPSTREAM, "config", "user.email", "t@example.com")
    rb_git(RB_UPSTREAM, "config", "user.name", "TestUser")
    rb_commit!(RB_UPSTREAM, ["calc.jl" => "function add(a, b)\n    return a + b\nend\n"], "initial")
    run(pipeline(`git clone -q $RB_UPSTREAM $RB_REPO`; stdout = devnull, stderr = devnull))
    rb_git(RB_REPO, "config", "user.email", "t@example.com")
    rb_git(RB_REPO, "config", "user.name", "TestUser")
    rb_git(RB_REPO, "checkout", "-q", "-b", "feature")
    rb_commit!(RB_REPO, ["calc.jl" => "function add(a, b)\n    return a * b\nend\n",
                         "helper.jl" => "helper() = nothing\n"], "feature")
    rb_git(RB_REPO, "push", "-q", "-u", "origin", "feature")
    rb_git(RB_REPO, "checkout", "-q", "main")
    rb_commit!(RB_REPO, ["unrelated.jl" => "unrelated() = 1\n"], "main moves on")
    return nothing
end

branch_agent(prompt) = [TK.text("RECEIVED<<" * prompt * ">>"), TK.end_turn()]

const RB_AGENT_TEXT = "[...document.querySelectorAll('.bt-agent-msg')].map(e => e.textContent).join('\\n')"
const RB_FILES_JS = "[...document.querySelectorAll('$(RB_REVIEW) .bt-rv-file-path')].map(e => e.textContent)"
const RB_OPTIONS_JS = "[...document.querySelectorAll('$(RB_REVIEW) .bt-rv-target option')].map(o => o.textContent)"
const RB_STAT_JS = "(document.querySelector('$(RB_REVIEW) .bt-rv-stat')?.textContent || '')"
const RB_BASE_JS = "document.querySelector('$(RB_REVIEW) .bt-rv-base')"

# Pick by value, firing the `change` the product listens for.
pick_target(value) = """(() => {
    const s = document.querySelector('$(RB_REVIEW) .bt-rv-target');
    if (![...s.options].some(o => o.value === $(TK.json(value)))) return 'no-option';
    s.value = $(TK.json(value));
    s.dispatchEvent(new Event('change', {bubbles: true}));
    return true; })()"""

files_are(names) = """(() => { const f = $(RB_FILES_JS);
    return f.length === $(length(names)) && $(TK.json(names)).every(n => f.includes(n)); })()"""

function run_suite(server)
    server.agent_fn[] = branch_agent
    init_branch_repo!()

    @testset "a committed and pushed branch can be reviewed" begin
        TK.new_chat(server; cwd = RB_REPO, title = "Branches")
        TK.send_message(server, "hello")
        @test TK.wait_for(server, "chat bound",
            "[...document.querySelectorAll('.bt-agent-msg')].filter(e=>e.offsetParent).length >= 1";
            timeout = 90) == true
        TK.eval_js(server, "document.querySelector('.bt-header-review').click(); true")
        @test TK.wait_for(server, "review tab mounted", "!!document.querySelector('$(RB_REVIEW)')";
            timeout = 40) == true

        @testset "the uncommitted changes are the default, and there are none" begin
            @test TK.wait_for(server, "empty state",
                """(document.querySelector('$(RB_REVIEW) .bt-rv-empty')?.textContent || '')
                    .includes('Nothing has changed since the last commit')"""; timeout = 60) == true
            # No base for the uncommitted changes: they are always against HEAD.
            @test TK.eval_js(server, "getComputedStyle($(RB_BASE_JS)).display === 'none'") === true
        end

        @testset "the picker lists the branches, checked-out first" begin
            @test TK.wait_for(server, "branches listed",
                """(() => { const o = $(RB_OPTIONS_JS);
                    return o[0] === 'Uncommitted changes' && o[1] === 'main (checked out)'
                        && o.includes('feature'); })()"""; timeout = 30) == true
            # origin/feature is the pushed copy of the local feature: listed once.
            @test TK.eval_js(server, "$(RB_OPTIONS_JS).includes('origin/feature')") === false
        end

        @testset "picking a branch shows what it changed since it split off" begin
            @test TK.eval_js(server, pick_target("feature")) === true
            # calc.jl and helper.jl, and NOT unrelated.jl, which main gained
            # after feature split off.
            @test TK.wait_for(server, "the branch's files", files_are(["calc.jl", "helper.jl"]);
                timeout = 60) == true
            @test TK.wait_for(server, "the stat names the commits and the base",
                "$(RB_STAT_JS).includes('1 commit since origin/main')"; timeout = 30) == true
            @test TK.eval_js(server, """(() => { const b = $(RB_BASE_JS);
                return getComputedStyle(b).display !== 'none' && b.placeholder === 'vs origin/main'; })()""") === true
            @test TK.eval_js(server, """[...document.querySelectorAll('$(RB_REVIEW) .bt-rv-line.bt-rv-add')]
                .some(r => r.dataset.file === 'calc.jl' && r.dataset.line === '2'
                           && r.querySelector('.bt-rv-code').textContent.includes('a * b'))""") === true
        end

        @testset "a comment tells the agent which branch" begin
            TK.eval_js(server, "document.querySelector('$(RB_REVIEW) [data-rv-mode=\"feedback\"]').click(); true")
            @test TK.eval_js(server, """(() => {
                const row = [...document.querySelectorAll('$(RB_REVIEW) .bt-rv-line')]
                    .find(r => r.dataset.file === 'helper.jl' && r.dataset.line === '1');
                if (!row) return 'no-row';
                row.querySelector('.bt-rv-plus').dispatchEvent(new MouseEvent('click', {bubbles: true}));
                const form = document.querySelector('$(RB_REVIEW) .bt-rv-form');
                form.querySelector('textarea').value = 'name it after what it helps with';
                form.querySelector('button.bw-btn').click();
                return true; })()""") === true
            @test TK.wait_for(server, "comment collected",
                "document.querySelectorAll('$(RB_REVIEW) .bt-rv-chip').length === 1"; timeout = 30) == true
            TK.eval_js(server, "document.querySelector('$(RB_REVIEW) .bt-rv-send').click(); true")
            # Rendered as markdown: the backticks around the names are gone.
            @test TK.wait_for(server, "the agent is told the branch and that it is not checked out",
                """(() => { const t = $(RB_AGENT_TEXT);
                    return t.includes('name it after what it helps with')
                        && t.includes('branch feature (against origin/main)')
                        && t.includes('not checked out here'); })()"""; timeout = 90) == true
        end

        @testset "a named base: still from where they split" begin
            TK.eval_js(server, """(() => { const b = $(RB_BASE_JS);
                b.value = 'main'; b.dispatchEvent(new Event('change', {bubbles: true})); return true; })()""")
            @test TK.wait_for(server, "against the local main",
                "$(RB_STAT_JS).includes('since main')"; timeout = 60) == true
            # main is ahead of where feature split off; its commit is not feature's.
            @test TK.eval_js(server, files_are(["calc.jl", "helper.jl"])) === true
        end

        @testset "the pick survives a page reload" begin
            TK.eval_js(server, "window.__reviewReloadPending = true; location.reload(); true")
            @test TK.wait_for(server, "page back",
                "window.__reviewReloadPending !== true && document.readyState === 'complete' && " *
                "!!document.querySelector('.bt-chatpane[data-bt-settled=\"1\"] .bt-header-review')";
                timeout = 60) == true
            TK.eval_js(server, "document.querySelector('.bt-header-review').click(); true")
            @test TK.wait_for(server, "the branch is still what is reviewed",
                """document.querySelector('$(RB_REVIEW) .bt-rv-target')?.value === 'feature'
                   && $(files_are(["calc.jl", "helper.jl"]))"""; timeout = 60) == true
            @test TK.eval_js(server, "$(RB_BASE_JS).value === 'main'") === true
        end

        @testset "the checked-out branch includes the uncommitted work" begin
            rb_git(RB_REPO, "checkout", "-q", "feature")
            write(joinpath(RB_REPO, "fresh.jl"), "fresh() = :new\n")
            TK.eval_js(server, "document.querySelector('$(RB_REVIEW) [data-rv-action=\"reload\"]').click(); true")
            @test TK.wait_for(server, "the new file joins the branch's",
                files_are(["calc.jl", "helper.jl", "fresh.jl"]); timeout = 60) == true
            @test TK.wait_for(server, "the stat says so",
                "$(RB_STAT_JS).includes('+ uncommitted changes')"; timeout = 30) == true
            @test TK.eval_js(server, "$(RB_OPTIONS_JS)[1] === 'feature (checked out)'") === true
        end

        @testset "back to the uncommitted changes" begin
            @test TK.eval_js(server, pick_target("")) === true
            @test TK.wait_for(server, "only the uncommitted file", files_are(["fresh.jl"]); timeout = 60) == true
            @test TK.eval_js(server, "getComputedStyle($(RB_BASE_JS)).display === 'none'") === true
        end

        @testset "no JS errors" begin
            @test isempty(TK.js_errors(server))
        end
    end
    return server
end

if abspath(PROGRAM_FILE) == @__FILE__
    server = TK.dev_server(agent = branch_agent)
    try
        TK.open_browser(server)
        run_suite(server)
    finally
        close(server)
    end
    TK.exit_success()
end
