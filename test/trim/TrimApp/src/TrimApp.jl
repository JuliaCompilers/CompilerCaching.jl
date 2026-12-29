# an application that uses a compiler, built into a trimmed executable
module TrimApp

using TinyCompiler

triple(x) = 3x
negate(x) = -x

@noinline first_use() = TinyCompiler.run(triple, 1)
@noinline second_use() = TinyCompiler.run(triple, 2)

# only known to be used once JuliaC replaces `invokelatest`
@noinline hidden_use() = TinyCompiler.run(negate, 1.0)

# (`compiled` is the number of programs, as scripts that call this function can use others too)
function (@main)(args::Vector{String}; compiled::Int=2)
    Base.libllvm_path() === nothing || return 1

    # uses of the same request share an artifact
    program = first_use()
    contains(program.code, "mul_int") || return 2
    second_use() === program && program.runs == 2 || return 3

    other = Base.invokelatest(hidden_use)::TinyCompiler.Program
    contains(other.code, "neg_float") || return 4

    # both were compiled by the same process, and nothing was compiled by this one
    program.number in 1:compiled && other.number in 1:compiled || return 5
    program.number != other.number || return 5
    TinyCompiler.compiled[] == 0 || return 6

    println(Core.stdout, "Hello from a trimmed executable!")
    return 0
end

end
