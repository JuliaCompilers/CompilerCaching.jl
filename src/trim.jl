# artifacts in programs built by `juliac --trim`
#
# such a program has no compiler, so its artifacts are computed while building it. code that
# needs one refers to a placeholder: a mutable constant that identifies the artifact. once the
# code of the program is final, we know which placeholders it uses, and fill them.
#
# artifacts are computed by another process, as packages aren't fully initialized during the
# build. it gets the program's methods by loading it too.

using Serialization: serialize, deserialize

@public trimming, artifact, materialize

# JuliaC redefines this function (on Julia 1.14+), and calls `__juliac_finalize__`
__juliac_trim__() = false

"""
    trimming()::Bool

Whether the calling code is compiled for a program built by `juliac --trim`, which has to use
[`artifact`](@ref) instead of compiling code. This is a constant for the compiler, so code that
checks it doesn't pay for the branch that isn't used.

!!! warning

    This interface is experimental, and may change in a minor release. It requires Julia 1.14+:
    with older versions, this function also returns `false` in trimmed programs.
"""
trimming() = __juliac_trim__()

"""
    artifact(R::Type, I::Type)::I

The artifact that [`materialize(R)`](@ref materialize) computed when this program was built.
Only use this function when [`trimming()`](@ref trimming) is true; it throws in other sessions.

The request `R` is a type, typically a parametric struct without fields, that encodes
everything `materialize` needs to know. The concrete type `I` of the artifact is determined by
the request, but has to be passed by the caller. Both have to be known by inference: use type
parameters to pass them through functions.

The build computes an artifact for every request that remains in the program's code, once per
request. All uses share that object, including any mutable state in it.

!!! warning

    This interface is experimental, and may change in a minor release.
"""
@inline function artifact(::Type{R}, ::Type{I}) where {R,I}
    value = placeholder(R, I).artifact
    value === nothing && throw_missing_artifact()
    return something(value)
end

@noinline throw_missing_artifact() =
    error("artifacts are only available in programs built by `juliac --trim`")

"""
    materialize(R::Type)

Compute the artifact for the request `R`. Compilers implement this method for their own request
types. It is called while building a program that uses [`artifact(R, I)`](@ref artifact), and
has to return an `I`. If it throws, the build fails with that error.

This runs in another process, which has loaded the program and its dependencies. The request
has to mean the same there as in the program, so its result can't depend on changes that code
makes to methods or global variables at run time, including from `__init__`, or on top-level
code that isn't reproducible.

If the program is a script, the other process includes it again, with other values of `ARGS` and
`PROGRAM_FILE` (which don't belong to the program during the build either). Requests of a script
can't contain closures or anonymous functions that it defines, as the two processes may number
those differently. That also rejects broadcasts of an anonymous function. This restriction is
provisional.

The artifact is transferred to the program using the Serialization standard library, so it
can't contain pointers, handles or other references to the session.

!!! warning

    This interface is experimental, and may change in a minor release.
"""
function materialize end

mutable struct Placeholder{R,I}
    artifact::Union{Nothing,Some{I}}
    Placeholder{R,I}() where {R,I} = new{R,I}(nothing)
end

# this can create several placeholders for the same request, as generators may run repeatedly.
# (the type of the artifact is an argument because they can't call methods of other packages)
@generated placeholder(::Type{R}, ::Type{I}) where {R,I} = Placeholder{R,I}()

request(::Placeholder{R}) where {R} = R
artifact_type(::Placeholder{R,I}) where {R,I} = I

# called with the `(CodeInstance, CodeInfo)` pairs that make up the program. this can't define
# methods or load packages.
function __juliac_finalize__(code, ctx)
    uses = find_placeholders(code)
    isempty(uses) && return

    requests = Dict{Any,Vector{Placeholder}}()
    for placeholder in keys(uses)
        push!(get!(Vector{Placeholder}, requests, request(placeholder)), placeholder)
    end
    describe(R) = "`$R`, used from $(uses[first(requests[R])])"

    ctx.modified &&
        error("the program changed after it was loaded: a definition or an entry point was ",
              "added, e.g., by an `atexit` hook or a finalizer. The process that computes ",
              "artifacts wouldn't see it. This program needs:\n\n",
              join(map(describe, collect(keys(requests))), "\n\n"))

    for (R, placeholders) in requests
        T = find_numbered_type(R)
        T === nothing ||
            error("a script can't request artifacts for closures, anonymous functions and other ",
                  "types with generated names, like `$T`. Use a named function, or turn the ",
                  "script into a package: ", describe(R))
        I = artifact_type(first(placeholders))
        isconcretetype(I) ||
            error("the type of an artifact should be concrete, not `$I`: ", describe(R))
        allequal(artifact_type, placeholders) ||
            error("request `$R` is used with different types of artifacts:\n\n",
                  join(("`$(artifact_type(p))`, used from $(uses[p])" for p in placeholders), "\n\n"))
    end

    problems = String[]
    for (R, result) in materialize_all(collect(keys(requests)), ctx)
        I = artifact_type(first(requests[R]))
        if result isa Some && something(result) isa I
            foreach(placeholder -> placeholder.artifact = Some{I}(something(result)), requests[R])
        else
            problem = result isa Some ?
                "`materialize` returned a `$(typeof(something(result)))`, not a `$I`" : result
            push!(problems, "$(describe(R)):\n$problem")
        end
    end
    isempty(problems) ||
        error("could not compute the artifacts of this program:\n\n", join(problems, "\n\n"))
    @assert all(placeholder -> placeholder.artifact !== nothing, keys(uses))
    return
end

# The placeholders that code refers to, and where it does so first. It's sufficient to look at
# the operands of statements, and not inside of constants: placeholders can only be used through
# `artifact`, which is inlined and always reads them directly.
#
# This runs before code generation, so it also finds requests in code that LLVM would remove.
function find_placeholders(code)
    uses = IdDict{Placeholder,String}()
    for (ci, src) in code, (pc, stmt) in enumerate(src.code)
        foreach_operand(stmt) do @nospecialize(x)
            if x isa Placeholder && !haskey(uses, x)
                uses[x] = source_location(ci_mi(ci), src, pc)
            end
        end
    end
    return uses
end

# call `f` on every value that a statement refers to
function foreach_operand(f, @nospecialize(x))
    if x isa QuoteNode
        f(x.value)
    elseif x isa Expr
        foreach(arg -> foreach_operand(f, arg), x.args)
    elseif x isa Union{Core.PhiNode,Core.PhiCNode}
        foreach(i -> isassigned(x.values, i) && foreach_operand(f, x.values[i]),
                eachindex(x.values))
    elseif x isa Core.GotoIfNot
        foreach_operand(f, x.cond)
    elseif x isa Union{Core.ReturnNode,Core.PiNode,Core.UpsilonNode}
        isdefined(x, :val) && foreach_operand(f, x.val)
    else
        f(x)
    end
    return
end

function source_location(mi::Core.MethodInstance, src::Core.CodeInfo, pc::Int)
    frames = reverse(Base.IRShow.buildLineInfoNode(src.debuginfo, mi, pc))
    # leave out the code of `artifact`
    internal = findlast(frame -> frame.file === Symbol(@__FILE__), frames)
    internal === nothing || deleteat!(frames, 1:internal)
    return "`$mi`" * join("\n  at $(frame.file):$(frame.line)" for frame in frames)
end

# Whether a type is defined by a script, and it or a module it's in has a generated name
function has_numbered_name(tn::Core.TypeName)
    Base.moduleroot(tn.module) === Main || return false
    # (the type of a regular function `f` is called `#f`)
    is_numbered(name) = contains(chopprefix(string(name), "#"), '#')
    is_numbered(tn.name) && return true
    m = tn.module
    while m !== Main
        is_numbered(nameof(m)) && return true
        m = parentmodule(m)
    end
    return false
end

# Find a type that was defined by a script and has a generated name, e.g., of an anonymous
# function. These names contain a counter, which definitions that only one process evaluates also
# increase, so in the other process they can refer to another type. Types of packages are fine
# when both processes load the same package image, which we assume that they do.
function find_numbered_type(@nospecialize(x))
    if x isa DataType
        has_numbered_name(x.name) && return x
        return find_numbered_type(x.parameters)
    elseif x isa Union{Core.SimpleVector,Tuple}
        for y in x
            T = find_numbered_type(y)
            T === nothing || return T
        end
        return nothing
    elseif x isa Union
        return find_numbered_type((x.a, x.b))
    elseif x isa UnionAll
        return find_numbered_type((x.var, x.body))
    elseif x isa TypeVar
        return find_numbered_type((x.lb, x.ub))
    elseif x isa Core.TypeofVararg
        return isdefined(x, :T) ? find_numbered_type(x.T) : nothing
    elseif x isa Type && x !== Union{} # `Type{T}`, which isn't a `DataType` since Julia 1.14
        return find_numbered_type(x.T)
    else # a value
        return find_numbered_type(typeof(x))
    end
end

# Compute artifacts in another process. Returns pairs of a request and its result, which is
# `Some(artifact)` or an error message.
function materialize_all(requests::Vector, ctx)
    # (`atexit` hooks, like the one that would clean this up, have already run)
    dir = abspath(mktempdir(; cleanup=false))
    input, output, log = joinpath(dir, "input"), joinpath(dir, "output"), joinpath(dir, "log")
    load = ctx.mod === Main ? "Base.include(Main, $(repr(ctx.source)))" :
                              "Base.require($(repr(Base.PkgId(ctx.mod))))"
    # (don't define anything in `Main`, where it can conflict with the program, and exit before
    # Julia runs the `@main` function of a script)
    package = repr(Base.PkgId(@__MODULE__))
    program = """
        $load
        Base.require($package).materialize_worker($(repr(input)), $(repr(output)))
        Base.exit()
        """
    try
        open(io -> serialize(io, requests), input, "w")
        # (use a file, as our own `stderr` can't be passed to a process at this point)
        ok = open(log, "w") do io
            success(pipeline(`$(ctx.julia) -e $program`; stdin=devnull, stdout=io, stderr=io))
        end
        filesize(log) == 0 || print(stderr, read(log, String))
        ok || error("the process that computes artifacts failed; see its output above")
        results = try
            open(deserialize, output)::Vector
        catch err
            error("could not read the results of the process that computes artifacts: ",
                  sprint(showerror, err))
        end
        length(results) == length(requests) ||
            error("the process that computes artifacts returned $(length(results)) results ",
                  "for $(length(requests)) requests")
        return map(Pair, requests, results)
    finally
        rm(dir; recursive=true)
    end
end

function materialize_worker(input, output)
    results = map(open(deserialize, input)) do R
        try
            Some(materialize(R))
        catch err
            sprint(showerror, err)
        end
    end
    open(io -> serialize(io, results), output, "w")
    return
end
