using Test

include(joinpath(@__DIR__, "..", "src", "ttfx.jl"))

const M = (key = "load", name = "load (cold)", threshold = 0.10, suite = 0.02, floor = 0.10)

function with_env(f, pairs...)
    old = Dict(k => get(ENV, k, nothing) for (k, _) in pairs)
    try
        for (k, v) in pairs
            ENV[k] = v
        end
        f()
    finally
        for (k, v) in old
            v === nothing ? delete!(ENV, k) : (ENV[k] = v)
        end
    end
end

# A package whose `__init__` sleeps for `delay` seconds, so its load time is known.
function fixture(dir, delay)
    mkpath(joinpath(dir, "src"))
    write(joinpath(dir, "Project.toml"), """
        name = "TTFXFixture"
        uuid = "3c2a7c6e-5a51-4f43-9a8b-2a0c3d1c5e01"
        version = "0.1.0"
        """)
    write(joinpath(dir, "src", "TTFXFixture.jl"), """
        module TTFXFixture
        f(x) = x + 1
        $(delay > 0 ? "__init__() = sleep($delay)" : "")
        end
        """)
    return dir
end

@testset "judge" begin
    # every block beyond the threshold, no overlap, medians apart by more than the floor
    @test judge([1.0, 1.0], [1.5, 1.6], M) == "regression"
    @test judge([1.5, 1.6], [1.0, 1.0], M) == "improvement"
    # one block within the threshold
    @test judge([1.0, 1.0], [1.5, 1.05], M) == "same"
    # beyond the threshold in every block, but the samples overlap
    @test judge([1.0, 1.5], [1.45, 1.7], M) == "same"
    # beyond the threshold and apart, but under the floor
    @test judge([0.10, 0.11], [0.15, 0.16], M) == "same"
    @test judge([0.10, 0.11], [0.25, 0.26], M) == "regression"
end

@testset "config" begin
    dir = fixture(mktempdir(), 0)
    write(joinpath(dir, "workload.jl"), "TTFXFixture.f(1)")
    work = mktempdir()
    with_env("TTFX_HEAD_DIR" => dir, "TTFX_WORK" => work, "TTFX_WORKLOAD" => "workload.jl",
             "TTFX_DEPENDENTS" => "A, B C\nD: D.run(x::Int = 1)\nE: workload.jl\nTTFXFixture\nA",
             "TTFX_THRESHOLD_LOAD" => "25", "TTFX_FLOOR_RUN" => "0.5", "TTFX_BLOCKS" => "6") do
        cfg, head_dir = config()
        @test head_dir == dir
        @test cfg.pkg == "TTFXFixture"
        @test cfg.blocks == 6
        # the package itself first; duplicates and the package itself dropped from dependents
        @test [t.pkg for t in cfg.tasks] == ["TTFXFixture", "A", "B", "C", "D", "E"]
        @test [t.dependent for t in cfg.tasks] == [false, true, true, true, true, true]
        # a path in the repository is used as it is, code goes to a file
        @test cfg.tasks[1].workload == joinpath(dir, "workload.jl")
        @test cfg.tasks[6].workload == joinpath(dir, "workload.jl")
        @test read(cfg.tasks[5].workload, String) == "D.run(x::Int = 1)"
        @test cfg.tasks[2].workload == ""
        m = Dict(m.key => m for m in cfg.metrics)
        @test m["load"].threshold == 0.25
        @test m["run"].floor == 0.5
        @test m["precompile"].threshold == 0.08
        # run is only measured with a workload
        @test [x.key for x in metrics_of(cfg, cfg.tasks[2])] == ["precompile", "load", "warm"]
        @test length(metrics_of(cfg, cfg.tasks[1])) == 4
    end
    with_env("TTFX_HEAD_DIR" => dir, "TTFX_WORK" => work, "TTFX_NAME" => "a b") do
        @test_throws ErrorException config()
    end
    with_env("TTFX_HEAD_DIR" => dir, "TTFX_WORK" => work, "TTFX_DEPENDENTS" => "Not-A-Name") do
        @test_throws ErrorException config()
    end
    with_env("TTFX_HEAD_DIR" => dir, "TTFX_WORK" => work, "TTFX_BLOCKS" => "1") do
        @test_throws ErrorException config()
    end
    # workloads are relative to the repository root, which can differ from the package's directory
    repo = mktempdir()
    mkdir(joinpath(repo, "ttfx"))
    write(joinpath(repo, "ttfx", "w.jl"), "1")
    with_env("TTFX_HEAD_DIR" => dir, "TTFX_REPO_DIR" => repo, "TTFX_WORK" => work, "TTFX_WORKLOAD" => "ttfx/w.jl") do
        @test config()[1].tasks[1].workload == joinpath(repo, "ttfx", "w.jl")
    end
    # a missing workload file is an error, not code
    with_env("TTFX_HEAD_DIR" => dir, "TTFX_WORK" => work, "TTFX_WORKLOAD" => "test/missing.jl") do
        @test_throws ErrorException config()
    end
end

@testset "compare and report" begin
    dir = fixture(mktempdir(), 0)
    cfg = with_env(() -> config()[1], "TTFX_HEAD_DIR" => dir, "TTFX_WORK" => mktempdir(), "TTFX_BLOCKS" => "2",
                   "TTFX_DEPENDENTS" => "Dep", "TTFX_WORKLOAD" => "1 + 1")
    sample(precompile, load, run; gcoff = 1.0) = Dict{String,Any}("status" => "ok", "precompile" => precompile,
        "load" => load, "run" => run, "warm" => load + run, "load_gcoff" => load * gcoff, "run_gcoff" => run)
    # load regresses only with the GC off: the verdict still counts
    samples = [Dict("base" => sample(2.0, 0.30, 0.20), "head" => sample(2.0, 0.31, 0.20; gcoff = 2.0)) for _ in 1:2]
    main_task, dep = cfg.tasks
    results = compare_task(cfg, main_task, samples)
    load = only(filter(r -> r["metric"].key == "load", results))
    @test load["verdict_plain"] == "same"
    @test load["verdict_gcoff"] == "regression"
    @test load["verdict"] == "regression"
    @test all(r -> r["verdict"] == "same", filter(r -> r["metric"].key != "load", results))

    # the GC-off runs failed in one sample: judged with the GC on only
    lost = deepcopy(samples)
    for k in ("load_gcoff", "run_gcoff")
        delete!(lost[2]["head"], k)
    end
    results = compare_task(cfg, main_task, lost)
    load = only(filter(r -> r["metric"].key == "load", results))
    @test !haskey(load, "ratios_gcoff")
    @test load["verdict"] == "same"
    text, _, _, _ = report(cfg, [(main_task, results)], [], [], String[]; gcoff_errors = Dict("TTFXFixture" => "out of memory"))
    @test occursin("with the GC off failed", text) && occursin("out of memory", text)

    # a dependent with a small shared regression: no single package clears its threshold,
    # the geometric mean over both clears the suite threshold
    small = [Dict("base" => sample(10.0, 1.0, 0.0), "head" => sample(10.5, 1.0, 0.0)) for _ in 1:2]
    measured = [(main_task, compare_task(cfg, main_task, small)), (dep, compare_task(cfg, dep, small))]
    suite = compare_suite(cfg, measured)
    pre = only(filter(s -> s["metric"].key == "precompile", suite))
    @test pre["verdict"] == "regression"
    @test all(r -> r["verdict"] == "same", measured[1][2])
    # run is only in the package's own results, so it has no geometric mean
    @test !any(s -> s["metric"].key == "run", suite)
    # values below the floor stay out of the geometric mean: a 4% shift of a 10 ms run in
    # both of two packages is no robust regression
    tiny = [Dict("base" => sample(10.0, 1.0, 0.01), "head" => sample(10.0, 1.0, 0.0104)) for _ in 1:2]
    both = PkgTask("Dep", main_task.workload, true)
    measured_tiny = [(main_task, compare_task(cfg, main_task, tiny)), (both, compare_task(cfg, both, tiny))]
    @test !any(s -> s["metric"].key == "run", compare_suite(cfg, measured_tiny))

    text, verdict, nreg, nimp = report(cfg, measured, suite, [], String[])
    @test startswith(text, "<!-- julia-ttfx-check:default -->\n")
    @test verdict == "regression" && nreg == 1 && nimp == 0
    @test occursin("**Dependents**", text)
    @test occursin("geometric mean", text)

    # visible: a line for the geometric mean that changed, the tables only in the details
    visible(text) = text[1:first(findfirst("<details><summary>Details", text))]
    @test occursin("- All packages (geometric mean): precompile +5.0%", visible(text))
    @test !occursin("| metric |", visible(text))
    @test occursin("| metric |", text) && occursin("<sub>", text)
    # a package line names only its flagged metrics, with the measurement that flagged them
    gc = [Dict("base" => sample(2.0, 0.30, 0.20), "head" => sample(2.0, 0.31, 0.20; gcoff = 2.0)) for _ in 1:2]
    text, _, _, _ = report(cfg, [(main_task, compare_task(cfg, main_task, gc))], [], [], String[])
    @test occursin("- `TTFXFixture`: load (cold) +106.7% (GC off)\n", visible(text))
    # a neutral report: just the heading and the details
    same = [Dict("base" => sample(10.0, 1.0, 0.0), "head" => sample(10.0, 1.0, 0.0)) for _ in 1:2]
    text, verdict, _, _ = report(cfg, [(main_task, compare_task(cfg, main_task, same))], [], [], String[])
    @test verdict == "same"
    @test occursin("No robust change.", text)
    @test !occursin("\n- ", visible(text))
    @test occursin("<details><summary>Details</summary>", text)

    # a dependent that cannot be installed with the head commit is noted, not counted; the
    # details say there is a note
    f = failure(dep, nothing, "unsatisfiable requirements"; setup = true)
    text, verdict, nreg, _ = report(cfg, measured[1:1], [], [f], String[])
    @test verdict == "same" && nreg == 0
    @test occursin("<summary>Details (1 note)</summary>", text)
    @test occursin("cannot be installed", text)
    # a dependent that installs but then fails with the head commit is a regression
    f = failure(dep, nothing, "ERROR: boom")
    _, verdict, nreg, _ = report(cfg, measured[1:1], [], [f], String[])
    @test verdict == "regression" && nreg == 1
    # the package itself failing on head is a regression, on a visible line
    f = failure(main_task, nothing, "ERROR: boom")
    text, verdict, nreg, _ = report(cfg, [], [], [f], String[])
    @test verdict == "regression" && nreg == 1
    @test occursin("- `TTFXFixture`: fails with the head commit.", visible(text))
    # nothing measured at all
    _, verdict, _, _ = report(cfg, [], [], [failure(main_task, "x", "y")], String[])
    @test verdict == "error"
end

@testset "resolved versions and cache clearing" begin
    p = mktempdir()
    write(joinpath(p, "Manifest.toml"), """
        julia_version = "1.10.0"
        manifest_format = "2.0"
        [[deps.A]]
        uuid = "00000000-0000-0000-0000-000000000001"
        version = "1.2.3"
        git-tree-sha1 = "abc"
        [[deps.B]]
        path = "/x"
        uuid = "00000000-0000-0000-0000-000000000002"
        """)
    v = resolved(p)
    @test v["A"] == "1.2.3 abc"
    @test v["B"] == " /x"
    @test isempty(resolved(mktempdir()))

    dir = fixture(mktempdir(), 0)
    for scope in ("package", "all")
        cfg = with_env(() -> config()[1], "TTFX_HEAD_DIR" => dir, "TTFX_WORK" => mktempdir(), "TTFX_PRECOMPILE_SCOPE" => scope)
        a = Arm("base", dir, mktempdir())
        compiled = joinpath(depot(a), "compiled", "v$(VERSION.major).$(VERSION.minor)")
        for d in (joinpath(compiled, "TTFXFixture"), joinpath(compiled, "Other"), joinpath(depot(a), "cache", "x"))
            mkpath(d)
        end
        clear!(cfg, a; compiled = false)
        @test !isdir(joinpath(depot(a), "cache")) && isdir(joinpath(compiled, "TTFXFixture"))
        # by default the precompile script deletes what it times; `all` deletes everything
        clear!(cfg, a; compiled = true)
        @test isdir(joinpath(compiled, "TTFXFixture")) == (scope == "package")
        @test isdir(joinpath(compiled, "Other")) == (scope == "package")
    end
end

@testset "precompile targets" begin
    dir = fixture(mktempdir(), 0)
    cfg = with_env(() -> config()[1], "TTFX_HEAD_DIR" => dir, "TTFX_WORK" => mktempdir(), "TTFX_DEPENDENTS" => "Dep")
    u(i) = "00000000-0000-0000-0000-00000000000$i"
    p = mktempdir()
    write(joinpath(p, "Manifest.toml"), """
        manifest_format = "2.0"
        [[deps.TTFXFixture]]
        path = "/x"
        uuid = "$(u(1))"
        weakdeps = ["Trig", "Absent"]
        [deps.TTFXFixture.extensions]
        TrigExt = "Trig"
        AbsentExt = ["Trig", "Absent"]
        [[deps.Dep]]
        uuid = "$(u(2))"
        version = "1.0.0"
        weakdeps = ["Trig"]
        [deps.Dep.extensions]
        DepTrigExt = ["Trig"]
        [[deps.Trig]]
        uuid = "$(u(3))"
        version = "1.0.0"
        """)
    main_task, dep = cfg.tasks
    ext(parent, name) = (name, string(Base.uuid5(Base.UUID(u(parent)), name)))
    # the dependent, its extension, then the package's extension whose triggers are all there
    @test precompile_targets(cfg, p, dep) == [("Dep", u(2)), ext(2, "DepTrigExt"), ext(1, "TrigExt")]
    @test precompile_targets(cfg, p, main_task) == [("TTFXFixture", u(1)), ext(1, "TrigExt")]
    code = precompile_code(precompile_targets(cfg, p, main_task))
    @test occursin("Base.compilecache(id)", code) && occursin(u(1), code)
end

# A real extension: Statistics with SparseArrays installed. Only where Statistics has the
# extension (Julia 1.11 and later).
if VERSION >= v"1.11"
    @testset "precompile an extension" begin
        p = mktempdir()
        depot = mktempdir()
        env = ("JULIA_DEPOT_PATH" => depot * (Sys.iswindows() ? ";" : ":"), "JULIA_PKG_PRECOMPILE_AUTO" => "0")
        run(addenv(`$(Base.julia_cmd()) --startup-file=no --project=$p -e "using Pkg; Pkg.add([\"Statistics\", \"SparseArrays\"]); Pkg.precompile()"`, env...))
        dir = fixture(mktempdir(), 0)
        cfg = with_env(() -> config()[1], "TTFX_HEAD_DIR" => dir, "TTFX_WORK" => mktempdir(), "TTFX_DEPENDENTS" => "Statistics")
        targets = precompile_targets(cfg, p, PkgTask("Statistics", "", true))
        @test first.(targets) == ["Statistics", "SparseArraysExt"]
        f = joinpath(p, "precompile.jl")
        write(f, precompile_code(targets))
        out = read(addenv(`$(Base.julia_cmd()) --startup-file=no --project=$p $f`, env...), String)
        line = only(filter(startswith(MARKER), split(out, '\n')))
        total, parts... = split(line[length(MARKER)+1:end])
        @test parse(Float64, total) > 0
        @test startswith.(parts, ["Statistics=", "SparseArraysExt="]) == [true, true]
        # the extension really was compiled again, not found in a cache
        @test all(x -> parse(Float64, split(x, '=')[2]) > 0.05, parts)
    end
end

@testset "task script" begin
    t = PkgTask("Printf", "", false)
    for gc in ("on", "off")
        out = read(addenv(`$(Base.julia_cmd()) --startup-file=no -e $(task_script(t))`, "TTFX_GC" => gc), String)
        line = only(filter(startswith(MARKER), split(out, '\n')))
        load, run = parse.(Float64, split(line[length(MARKER)+1:end]))
        # loading a stdlib from the system image can take no measurable time
        @test load >= 0 && run >= 0
    end
end

# The whole driver on a package whose head commit sleeps in `__init__`, against itself and
# against a base that does not.
@testset "end to end" begin
    root = mktempdir()
    base = fixture(joinpath(root, "base"), 0)
    head = fixture(joinpath(root, "head"), 0.4)
    for d in (base, head)
        write(joinpath(d, "workload.jl"), "TTFXFixture.f(1)")
    end
    function check(base_dir, head_dir)
        work = mktempdir()
        out = joinpath(work, "report")
        outputs = joinpath(work, "outputs")
        with_env("TTFX_BASE_DIR" => base_dir, "TTFX_HEAD_DIR" => head_dir, "TTFX_WORK" => work, "TTFX_OUT" => out,
                 "TTFX_BLOCKS" => "4", "TTFX_WORKLOAD" => "workload.jl", "TTFX_NAME" => "e2e",
                 "GITHUB_OUTPUT" => outputs, "GITHUB_STEP_SUMMARY" => joinpath(work, "summary.md")) do
            redirect_stdout(devnull) do
                main()
            end
        end
        o = Dict(split(l, '='; limit = 2) for l in eachline(outputs))
        return o, read(joinpath(out, "report.md"), String), read(joinpath(work, "summary.md"), String)
    end
    o, text, summary = check(base, head)
    @test o["verdict"] == "regression"
    @test parse(Int, o["regressions"]) >= 2  # load and warm
    @test occursin("**load (cold)** (regression)", text)
    @test startswith(text, "<!-- julia-ttfx-check:e2e -->")
    @test summary == text

    o, text, _ = check(head, base)
    @test o["verdict"] == "improvement"

    o, text, _ = check(head, head)
    @test o["verdict"] == "same"
    @test occursin("No robust change.", text)
end

if VERSION >= v"1.11"
    @testset "project [sources]" begin
        # A package depending on an unregistered subpackage via relative `[sources]`,
        # plus a URL source entry that must be forwarded verbatim.
        root = mktempdir()
        function make_pkg_with_source(dir, delay)
            sub = joinpath(dir, "lib", "UnregDep")
            mkpath(joinpath(sub, "src"))
            write(joinpath(sub, "Project.toml"), """
                name = "UnregDep"
                uuid = "a1b2c3d4-1111-4222-8333-444455556666"
                version = "0.1.0"
                """)
            write(joinpath(sub, "src", "UnregDep.jl"), """
                module UnregDep
                g(x) = x + 1
                $(delay > 0 ? "__init__() = sleep($delay)" : "")
                end
                """)
            mkpath(joinpath(dir, "src"))
            write(joinpath(dir, "Project.toml"), """
                name = "TTFXSourcesFixture"
                uuid = "b2c3d4e5-1111-4222-8333-444455556666"
                version = "0.1.0"

                [deps]
                UnregDep = "a1b2c3d4-1111-4222-8333-444455556666"

                [extras]
                UnusedGit = "c3d4e5f6-1111-4222-8333-444455556666"

                [sources]
                UnregDep = {path = "lib/UnregDep"}
                UnusedGit = {url = "https://example.invalid/UnusedGit.jl", rev = "main", subdir = "lib/Unused"}
                """)
            write(joinpath(dir, "src", "TTFXSourcesFixture.jl"), """
                module TTFXSourcesFixture
                using UnregDep
                f(x) = UnregDep.g(x)
                end
                """)
            return dir
        end

        pkg_dir = make_pkg_with_source(joinpath(root, "pkg"), 0)
        p = mktempdir()
        forward_sources!(p, pkg_dir)
        forwarded = TOML.parsefile(joinpath(p, "Project.toml"))
        @test forwarded["extras"]["UnregDep"] == "a1b2c3d4-1111-4222-8333-444455556666"
        @test forwarded["sources"]["UnregDep"]["path"] == normpath(joinpath(pkg_dir, "lib", "UnregDep"))
        @test forwarded["sources"]["UnusedGit"] == Dict("url" => "https://example.invalid/UnusedGit.jl", "rev" => "main", "subdir" => "lib/Unused")

        # Full setup! + precompile resolves UnregDep from [sources] without installing UnusedGit.
        work = mktempdir()
        cfg = with_env(() -> config()[1], "TTFX_HEAD_DIR" => pkg_dir, "TTFX_WORK" => work)
        arm = Arm("head", pkg_dir, joinpath(work, "head"))
        setup!(cfg, arm, cfg.tasks[1])
        deps = manifest_deps(project(arm, cfg.tasks[1]))
        @test haskey(deps, "UnregDep") && !haskey(deps, "UnusedGit")
        @test isfile(script(arm, cfg.tasks[1]))
        @test isfile(precompile_script(arm, cfg.tasks[1]))
    end
end
