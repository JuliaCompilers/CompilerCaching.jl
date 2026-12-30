# artifacts of programs built by `juliac --trim`

# locations in optimized code require Julia 1.12
@static if VERSION >= v"1.12"

using CompilerCaching: trimming, artifact

# (a directory of packages, for the process that computes artifacts to load them from too)
push!(LOAD_PATH, joinpath(@__DIR__, "trim"))
using TinyCompiler
using TinyCompiler: Program, Request

# call the hook like JuliaC does, for a program that consists of these functions
const trim_julia = let separator = Sys.iswindows() ? ';' : ':'
    addenv(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project())`,
           "JULIA_LOAD_PATH" => join(LOAD_PATH, separator),
           "JULIA_DEPOT_PATH" => join(DEPOT_PATH, separator))
end
function finalize_program(fs...; mod=TinyCompiler, modified=false)
    code = map(fs) do f
        precompile(f, ()) || error("could not compile $f")
        (method_instance(f, ()).cache, only(code_typed(f, (); debuginfo=:source)).first)
    end
    ctx = (; mod, source=pkgdir(TinyCompiler), julia=trim_julia, modified)
    CompilerCaching.__juliac_finalize__(collect(code), ctx)
end

@testset "artifacts of trimmed programs" begin
    # regular sessions compile code, and don't refer to artifacts
    @test !trimming()
    launch() = TinyCompiler.run(abs, 1)
    @test launch() !== launch()
    finalize_program(launch; modified=true)

    # (the process that computes artifacts knows the types of Base, but not those of this test)
    use_abs() = artifact(Request{typeof(abs),Tuple{Int}}, Program)
    use_neg() = artifact(Request{typeof(-),Tuple{Int}}, Program)
    @noinline use_abs_again() = (use_neg(); use_abs().code)
    @test_throws "only available in programs built by `juliac --trim`" use_abs()

    # code in different package images can have different placeholders for the same request
    placeholder = CompilerCaching.Placeholder{Request{typeof(abs),Tuple{Int}},Program}()
    other_placeholder = @eval () -> $(QuoteNode(placeholder))

    finalize_program(use_abs, use_abs_again, other_placeholder)
    @test use_abs() === use_abs() === something(placeholder.artifact)
    @test use_abs().code == use_abs_again() == TinyCompiler.compile(typeof(abs), Tuple{Int}).code
    # they were compiled once, by another process
    @test minmax(use_abs().number, use_neg().number) == (1, 2)

    # the process that computes artifacts has to know the same methods
    @test_throws "the program changed after it was loaded" finalize_program(use_abs; modified=true)
    @test_throws r"at .*trim\.jl:\d+" finalize_program(use_abs; modified=true)

    @test_throws "could not read the results of the process" finalize_program(TinyCompiler.exits)

    # problems are reported with the location that uses the artifact
    use_broken() = artifact(Request{typeof(error),Tuple{String}}, Program)
    use_other_type() = artifact(Request{typeof(abs),Tuple{Int}}, String)
    use_any() = artifact(Request{typeof(abs),Tuple{Int8}}, Any)
    for (message, fs...) in (("always throws", use_broken),
                             ("returned a `String`, not a `$Program`", TinyCompiler.wrong_type),
                             ("no method matching materialize", TinyCompiler.not_implemented),
                             ("different types of artifacts", use_abs, use_other_type),
                             ("should be concrete, not `Any`", use_any))
        @test_throws message finalize_program(fs...)
        @test_throws r"at .*(trim|TinyCompiler)\.jl:\d+" finalize_program(fs...)
        @test_throws string(nameof(last(fs))) finalize_program(fs...)
    end

    # types with generated names, wherever they are
    f = x -> x
    sandbox = Core.eval(Main, Expr(:module, true, gensym(:Sandbox), quote struct Named end end))
    for T in (Base.invokelatest(getglobal, sandbox, :Named),
              typeof(f), Vector{typeof(f)}, Val{f}, Val{(1, f)}, Union{Int,typeof(f)},
              Type{typeof(f)}, Type{Vector{typeof(f)}},
              Tuple{Vararg{typeof(f)}}, Vector{<:Ref{typeof(f)}}, Vector{<:typeof(f)})
        use_numbered() = artifact(Request{T,Tuple{}}, Program)
        @test_throws "can't request artifacts for closures" finalize_program(use_numbered)
    end
end

pop!(LOAD_PATH)

# building an executable requires JuliaC, whose environment has to be instantiated first
@static if VERSION >= v"1.14-"
    @testset "trimmed executable" begin
        project = joinpath(@__DIR__, "trim", "juliac")
        if any(startswith("Manifest"), readdir(project))
            cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project
                   $(joinpath(project, "build.jl"))`
            @test success(pipeline(addenv(cmd, "JULIA_LOAD_PATH" => nothing); stdout, stderr))
        else
            @info "Not building a trimmed executable, as $project hasn't been instantiated"
        end
    end
end

end
