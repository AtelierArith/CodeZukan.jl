"""
Core data structures and abstract interfaces for CodeZukan.jl.
"""

"""
    CodeItem

Represents a single extracted Julia definition (function, struct, macro, etc.)
from Julia Base or standard libraries.
"""
struct CodeItem
    id::Int
    kind::Symbol
    name::String
    package::String
    module_path::String
    filepath::String
    line_start::Int
    line_end::Int
    loc::Int
    signature::String
    docstring::String
    source::String
    is_exported::Bool
end

"""
    SearchResult

A single search match with overall and per-view similarity scores.
"""
struct SearchResult
    item::CodeItem
    score::Float64
    token_score::Float64
    ast_score::Float64
    doc_score::Float64
    sample_bonus::Float64
end

"""
    ParsedQuery

Structured representation of a user's query (code snippet or natural language).
"""
struct ParsedQuery
    raw::String
    mode::Symbol               # :code, :text, or :hybrid
    kinds::Vector{Symbol}      # e.g. [:function], [:struct, :mutable_struct], [:macro]
    packages::Vector{String}   # e.g. ["LinearAlgebra", "Dates"]
    expanded_terms::Vector{String}
    sample_intent::Bool
end

"""
    AbstractVectorizer

Interface for vectorizing `CodeItem` objects and query strings into sparse or dense representations.
Allows swapping TF-IDF / BM25 with LSA/SVD or neural embeddings in the future.
"""
abstract type AbstractVectorizer end

"""
    AbstractCodeStore

Interface for persisting and querying `CodeItem` metadata and source code.
"""
abstract type AbstractCodeStore end

"""
    AbstractSearchEngine

Interface for code search engines built on top of `AbstractCodeStore` and `AbstractVectorizer`.
"""
abstract type AbstractSearchEngine end

function Base.show(io::IO, item::CodeItem)
    exp_tag = item.is_exported ? " [exported]" : ""
    print(
        io,
        "CodeItem(#", item.id, " ", item.kind, " ", item.name,
        " | ", item.package, " (", item.filepath, ":", item.line_start, "-", item.line_end, ")",
        exp_tag, ")"
    )
end

function Base.show(io::IO, ::MIME"text/plain", r::SearchResult)
    it = r.item
    println(
        io,
        "[", round(r.score; digits=3), "] ",
        it.kind, " ", it.name,
        "  (", it.package, " · ", it.filepath, ":", it.line_start, "-", it.line_end,
        it.is_exported ? " · exported" : "", ")"
    )
    println(
        io,
        "  scores: tok=", round(r.token_score; digits=3),
        " ast=", round(r.ast_score; digits=3),
        " doc=", round(r.doc_score; digits=3),
        " sample=", round(r.sample_bonus; digits=3)
    )
    if !isempty(it.docstring)
        first_doc = first(split(strip(it.docstring), '\n'))
        println(io, "  doc: ", first(first_doc, min(lastindex(first_doc), 100)))
    end
    lines = split(it.source, '\n')
    preview_n = min(length(lines), 8)
    for i in 1:preview_n
        println(io, "  | ", lines[i])
    end
    if length(lines) > preview_n
        println(io, "  | ... (+", length(lines) - preview_n, " lines)")
    end
end
