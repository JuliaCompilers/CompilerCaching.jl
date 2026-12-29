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
    script = joinpath(mktempdir(), "script.jl")
    write(script, """
        import TrimApp
        (@main)(args::Vector{String}) = TrimApp.main(args)
        """)
    ok, output = build(script, "--project", APP)
    @test !ok
    @test contains(output, "not for a script")
    @test contains(output, r"at .*TrimApp\.jl:\d+") # where the artifact is used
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
