# a compiler that only produces the typed code of a function, as text
module TinyCompiler

using CompilerCaching: CompilerCaching, trimming, artifact

mutable struct Program
    const code::String
    const number::Int       # of the program within the process that compiled it
    runs::Int
end

const compiled = Ref(0)
function compile(F::Type, TT::Type)
    src, rettype = only(Base.code_typed_by_type(Tuple{F,TT.parameters...}))
    rettype === Union{} && error("$F always throws")
    return Program(sprint(show, src), compiled[] += 1, 0)
end

struct Request{F,TT} end
CompilerCaching.materialize(::Type{Request{F,TT}}) where {F,TT} = compile(F, TT)

function run(::F, args::Vararg{Any,N}) where {F,N}
    TT = typeof(args)
    program = trimming() ? artifact(Request{F,TT}, Program) : compile(F, TT)
    program.runs += 1
    return program
end

# what a compiler shouldn't do
struct WrongType end
CompilerCaching.materialize(::Type{WrongType}) = "not a program"
wrong_type() = artifact(WrongType, Program)
struct Exits end
CompilerCaching.materialize(::Type{Exits}) = exit()
exits() = artifact(Exits, Program)
struct NotImplemented end
not_implemented() = artifact(NotImplemented, Program)

end
