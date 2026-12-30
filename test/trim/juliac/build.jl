# build trimmed programs that use artifacts. this requires Julia 1.14, and the environment in
# this directory.
using JuliaC, Test

const APP = joinpath(dirname(@__DIR__), "TrimApp")

# returns whether the build succeeded, and its output
function build(file, options...; dir=mktempdir(), trim_mode="safe")
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project())
           -e "using JuliaC; JuliaC.main(ARGS)" --
           --output-exe program --bundle $dir --trim=$trim_mode --experimental $options $file`
    output = IOBuffer()
    ok = success(pipeline(Cmd(cmd; dir=mktempdir()); stdout=output, stderr=output))
    return ok, String(take!(output))
end

@testset "trimmed executable: --trim=$trim_mode" for trim_mode in ("safe", "unsafe")
    dir = mktempdir()
    ok, output = build(APP; dir, trim_mode)
    ok || print(output)
    @test ok
    @test readchomp(`$(joinpath(dir, "bin", "program"))`) == "Hello from a trimmed executable!"
end

@testset "script" begin
    dir = mktempdir()
    script = joinpath(dir, "script.jl")
    write(script, """
        using TrimApp, TinyCompiler
        using CompilerCaching: CompilerCaching, artifact
        struct Answer end
        CompilerCaching.materialize(::Type{Answer}) = "computed by the script"
        twice(x) = 2x
        const nargs = length(ARGS)      # the command line of the build, here
        count_args(x) = nargs
        empty!(ARGS)
        module Submodule
            struct Wrapper x::Int end
            Base.:(-)(x::Wrapper) = Wrapper(x.x * 42)
        end
        function (@main)(args::Vector{String})
            contains(TinyCompiler.run(twice, 1).code, "mul_int") || return 7
            contains(TinyCompiler.run(-, Submodule.Wrapper(1)).code, "42") || return 8
            contains(TinyCompiler.run(count_args, 1).code, "return 0") || return 9
            artifact(Answer, String) == "computed by the script" || return 10
            return TrimApp.main(args; compiled=5)
        end
        """)
    ok, output = build(script, "--project", APP; dir)
    ok || print(output)
    @test ok
    @test readchomp(`$(joinpath(dir, "bin", "program"))`) == "Hello from a trimmed executable!"

    # the other process doesn't have definitions that are added during the build, which only
    # matters if the program needs that process
    write(script, """
        using TinyCompiler
        value(x) = 1
        atexit(() -> @eval value(x) = 2)
        function (@main)(args::Vector{String})
            println(Core.stdout, length(args) == 0 ? "done" : "")
            return 0
        end
        """)
    dir = mktempdir()
    ok, output = build(script, "--project", APP; dir)
    ok || print(output)
    @test ok
    @test readchomp(`$(joinpath(dir, "bin", "program"))`) == "done"
    write(script, replace(read(script, String),
                          "\"done\"" => "TinyCompiler.run(value, 1).code"))
    ok, output = build(script, "--project", APP)
    @test !ok
    @test contains(output, "the program changed after it was loaded")
    @test contains(output, r"at .*script\.jl:\d+")

    # anonymous functions may have another name in the process that compiles them
    write(script, """
        using TinyCompiler
        const f = x -> x + 1
        const g = x -> x + 2
        function (@main)(args::Vector{String})
            println(Core.stdout, TinyCompiler.run(g, 1).code)
            return 0
        end
        """)
    ok, output = build(script, "--project", APP)
    @test !ok
    @test contains(output, "can't request artifacts for closures, anonymous functions")
    @test contains(output, r"at .*script\.jl:\d+")
end

@testset "error" begin
    script = """
        module BrokenApp
        using TinyCompiler
        broken(x) = error("broken")
        function (@main)(args::Vector{String})
            println(Core.stdout, TinyCompiler.run(broken, 1).code)
            return 0
        end
        end
        """
    pkg = mktempdir()
    mkdir(joinpath(pkg, "src"))
    write(joinpath(pkg, "src", "BrokenApp.jl"), script)
    project = read(joinpath(APP, "Project.toml"), String)
    write(joinpath(pkg, "Project.toml"),
          replace(project, "TrimApp" => "BrokenApp", "\"../" => "\"" * dirname(APP) * "/",
                  "c9a1d1a4" => "c9a1d1a5"))
    ok, output = build(pkg; trim_mode="unsafe")
    @test !ok
    @test contains(output, r"typeof\(.*broken\) always throws")
    @test contains(output, r"at .*BrokenApp\.jl:\d+")
end
