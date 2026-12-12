"""
Hybrid multi-view vector search engine, database builder, and serialization persistence.
"""

using Serialization
using Dates

mutable struct CodeSearchEngine <: AbstractSearchEngine
    items::Vector{CodeItem}
    index::MultiViewIndex
    store::Union{SQLiteStore, Nothing}
    stats::Dict{String, Any}
    db_path::String
    index_path::String
end

default_data_dir() = abspath(joinpath(@__DIR__, "..", "data"))

const FEATURED_PACKAGES = Set([
    "Base", "LinearAlgebra", "Dates", "Statistics", "Random",
    "SparseArrays", "Printf", "Test", "TOML", "Logging", "UUIDs",
])

"""
    sample_quality_score(item::CodeItem) -> Float64

Heuristic readability/educational score in [0, 1] used to surface clear,
idiomatic Julia examples when the user asks for sample code.
"""
function sample_quality_score(item::CodeItem)::Float64
    score = 0.0

    # Prefer documented items
    doc_len = length(item.docstring)
    if doc_len > 0
        score += 0.34
        if 30 <= doc_len <= 1200
            score += 0.08
        end
    end

    # Prefer exported/public APIs
    if item.is_exported
        score += 0.27
    end

    # Prefer non-internal names (not starting with `_`)
    short_name = occursin('.', item.name) ? last(split(item.name, '.')) : item.name
    if !startswith(short_name, "_") && !startswith(short_name, "#")
        score += 0.09
    end

    # Prefer well-known core stdlibs as tie-breaker for educational samples
    if item.package in FEATURED_PACKAGES
        score += 0.02
    end

    # Prefer readable length depending on definition kind
    loc = item.loc
    if item.kind === :struct || item.kind === :mutable_struct
        if 3 <= loc <= 25
            score += 0.20
        elseif 2 <= loc <= 45
            score += 0.12
        end
    elseif item.kind === :macro
        if 3 <= loc <= 35
            score += 0.20
        elseif 2 <= loc <= 60
            score += 0.12
        end
    elseif item.kind === :abstract_type || item.kind === :primitive_type
        if 1 <= loc <= 4
            score += 0.20
        end
    elseif item.kind === :const
        if 1 <= loc <= 10
            score += 0.18
        end
    else # :function
        if 4 <= loc <= 30
            score += 0.20
        elseif 2 <= loc <= 55
            score += 0.12
        elseif loc == 1
            score += 0.04
        end
    end

    return clamp(score, 0.0, 1.0)
end

"""
Detects the primary definition kind written in a code snippet (e.g. `struct`, `macro`, `function`)
to gently favor structurally matching definition kinds in code-to-code search.
"""
function _infer_code_kind(code::AbstractString)::Union{Nothing, Vector{Symbol}}
    s = strip(code)
    if occursin(r"^\s*mutable\s+struct\b"m, s)
        return [:mutable_struct, :struct]
    elseif occursin(r"^\s*struct\b"m, s)
        return [:struct, :mutable_struct]
    elseif occursin(r"^\s*macro\b"m, s)
        return [:macro]
    elseif occursin(r"^\s*abstract\s+type\b"m, s)
        return [:abstract_type]
    elseif occursin(r"^\s*primitive\s+type\b"m, s)
        return [:primitive_type]
    elseif occursin(r"^\s*function\b"m, s)
        return [:function]
    end
    return nothing
end

"""
    build_engine(items::Vector{CodeItem}; store=nothing, db_path="", index_path="") -> CodeSearchEngine

Builds an in-memory `CodeSearchEngine` from a vector of `CodeItem`s.
"""
function build_engine(
    items::Vector{CodeItem};
    store::Union{SQLiteStore, Nothing} = nothing,
    db_path::AbstractString = "",
    index_path::AbstractString = "",
)::CodeSearchEngine
    index = fit_multiview_index(items)
    stats = if !isnothing(store)
        db_stats(store)
    else
        by_kind = Dict{String, Int}()
        by_pkg_dict = Dict{String, Int}()
        for it in items
            ks = String(it.kind)
            by_kind[ks] = get(by_kind, ks, 0) + 1
            by_pkg_dict[it.package] = get(by_pkg_dict, it.package, 0) + 1
        end
        by_pkg = sort(collect(by_pkg_dict); by = x -> -x.second)
        Dict{String, Any}(
            "total" => length(items),
            "by_kind" => by_kind,
            "by_package" => by_pkg,
            "metadata" => Dict{String, String}("julia_version" => string(VERSION)),
        )
    end
    return CodeSearchEngine(items, index, store, stats, String(db_path), String(index_path))
end

"""
    build_database(data_dir=default_data_dir();
                   include_base=true, include_stdlib=true,
                   base_dir=default_base_dir(), stdlib_dir=default_stdlib_dir()) -> CodeSearchEngine

Collects definitions from Julia Base and stdlib, stores them into SQLite (`codezukan.sqlite`),
builds and saves the multi-view sparse TF-IDF index (`codezukan_index.jls`), and returns the engine.
"""
function build_database(
    data_dir::AbstractString = default_data_dir();
    include_base::Bool = true,
    include_stdlib::Bool = true,
    base_dir::AbstractString = default_base_dir(),
    stdlib_dir::AbstractString = default_stdlib_dir(),
)::CodeSearchEngine
    mkpath(data_dir)
    db_path = joinpath(data_dir, "codezukan.sqlite")
    index_path = joinpath(data_dir, "codezukan_index.jls")

    t0 = time()
    @info "Collecting Julia source definitions..." include_base include_stdlib base_dir stdlib_dir
    items = collect_code_items(; include_base, include_stdlib, base_dir, stdlib_dir)
    t1 = time()
    @info "Collected definitions" count = length(items) elapsed_sec = round(t1 - t0; digits = 2)

    store = SQLiteStore(db_path)
    meta = Dict{String, String}(
        "julia_version" => string(VERSION),
        "created_at" => string(Dates.now()),
        "item_count" => string(length(items)),
        "include_base" => string(include_base),
        "include_stdlib" => string(include_stdlib),
        "base_dir" => String(base_dir),
        "stdlib_dir" => String(stdlib_dir),
    )
    save_items!(store, items; metadata = meta)
    t2 = time()
    @info "Saved items to SQLite" db_path elapsed_sec = round(t2 - t1; digits = 2)

    engine = build_engine(items; store = store, db_path = db_path, index_path = index_path)
    t3 = time()
    @info "Built multi-view TF-IDF index" (
        token_vocab = length(engine.index.token_view.vocab),
        ast_vocab = length(engine.index.ast_view.vocab),
        doc_vocab = length(engine.index.doc_view.vocab),
        elapsed_sec = round(t3 - t2; digits = 2),
    )

    open(index_path, "w") do io
        Serialization.serialize(io, engine.index)
    end
    @info "Saved sparse index" index_path total_elapsed_sec = round(time() - t0; digits = 2)

    return engine
end

"""
    load_engine(data_dir=default_data_dir()) -> CodeSearchEngine

Loads a previously built SQLite database and serialized multi-view sparse index.
"""
function load_engine(data_dir::AbstractString = default_data_dir())::CodeSearchEngine
    db_path = joinpath(data_dir, "codezukan.sqlite")
    index_path = joinpath(data_dir, "codezukan_index.jls")
    isfile(db_path) || error("SQLite database not found at $db_path. Run `build_database()` first.")

    store = SQLiteStore(db_path)
    items = load_all_items(store)

    index = if isfile(index_path)
        idx = open(index_path, "r") do io
            Serialization.deserialize(io)
        end
        if idx isa MultiViewIndex && idx.n_docs == length(items)
            idx
        else
            @warn "Index size mismatch with SQLite DB; rebuilding sparse index..."
            rebuilt = fit_multiview_index(items)
            open(index_path, "w") do io
                Serialization.serialize(io, rebuilt)
            end
            rebuilt
        end
    else
        rebuilt = fit_multiview_index(items)
        open(index_path, "w") do io
            Serialization.serialize(io, rebuilt)
        end
        rebuilt
    end

    stats = db_stats(store)
    return CodeSearchEngine(items, index, store, stats, db_path, index_path)
end

function _normalize_kind_filter(kind)::Vector{Symbol}
    isnothing(kind) && return Symbol[]
    if kind isa Symbol
        kind === :all && return Symbol[]
        kind === :struct && return [:struct, :mutable_struct]
        return [kind]
    elseif kind isa AbstractString
        s = strip(lowercase(kind))
        (isempty(s) || s == "all") && return Symbol[]
        sym = Symbol(s)
        sym === :struct && return [:struct, :mutable_struct]
        return [sym]
    elseif kind isa AbstractVector
        out = Symbol[]
        for k in kind
            append!(out, _normalize_kind_filter(k))
        end
        return unique(out)
    end
    return Symbol[]
end

"""
    search(engine::CodeSearchEngine, query::AbstractString;
           topk=10, kind=nothing, package=nothing, mode=nothing,
           exported_only=false, diversify=true) -> (Vector{SearchResult}, ParsedQuery)

Searches the database using code-to-code multi-view vector similarity or
natural-language intent + docstring/token TF-IDF search.
"""
function search(
    engine::CodeSearchEngine,
    query::AbstractString;
    topk::Int = 10,
    kind = nothing,
    package::Union{Nothing, AbstractString} = nothing,
    mode::Union{Nothing, Symbol} = nothing,
    exported_only::Bool = false,
    diversify::Bool = true,
)::Tuple{Vector{SearchResult}, ParsedQuery}
    pq = parse_query(query; force_mode = mode)
    n = length(engine.items)
    (n == 0 || topk <= 0) && return (SearchResult[], pq)

    explicit_kinds = _normalize_kind_filter(kind)
    active_kinds = !isempty(explicit_kinds) ? explicit_kinds : pq.kinds
    has_kind_filter = !isempty(active_kinds)

    pkg_filter = isnothing(package) || isempty(strip(package)) || lowercase(strip(package)) == "all" ?
                 nothing : strip(package)

    tok_scores = zeros(Float32, n)
    ast_scores = zeros(Float32, n)
    doc_scores = zeros(Float32, n)

    if pq.mode === :code && !isempty(pq.raw)
        tok_feats = extract_code_tokens(pq.raw)
        ast_feats = extract_ast_features(pq.raw)
        doc_feats = extract_text_features(pq.raw)

        tok_scores = score_view(engine.index.token_view, tok_feats)
        ast_scores = score_view(engine.index.ast_view, ast_feats)
        doc_scores = score_view(engine.index.doc_view, doc_feats)
    elseif !isempty(pq.expanded_terms)
        # Build text + token features from expanded terms
        text_feats = String[]
        tok_feats = String[]
        for term in pq.expanded_terms
            append!(text_feats, extract_text_features(term))
            low = lowercase(replace(term, r"^@+" => ""))
            push!(tok_feats, "id:" * lowercase(term))
            push!(tok_feats, "sub:" * low)
            if length(low) >= 3
                for i in 1:(length(low) - 2)
                    push!(text_feats, "ng3:" * SubString(low, i, i + 2))
                end
            end
        end
        doc_scores = score_view(engine.index.doc_view, text_feats)
        tok_scores = score_view(engine.index.token_view, tok_feats)
    end

    code_inferred_kinds = pq.mode === :code ? _infer_code_kind(pq.raw) : nothing
    pure_sample_browse = (pq.mode === :text) && isempty(pq.expanded_terms) && (pq.sample_intent || has_kind_filter || !isnothing(pkg_filter))
    raw_low = lowercase(strip(pq.raw))
    expanded_set = Set(lowercase.(pq.expanded_terms))
    inferred_pkg_set = Set(pq.packages)

    # Pre-score candidate items
    candidates = Vector{Tuple{Float64, Int, Float64, Float64, Float64, Float64}}()
    sizehint!(candidates, min(n, 2000))

    @inbounds for i in 1:n
        item = engine.items[i]

        if exported_only && !item.is_exported
            continue
        end
        if has_kind_filter && !(item.kind in active_kinds)
            continue
        end
        if !isnothing(pkg_filter) && item.package != pkg_filter
            continue
        end

        ts = Float64(tok_scores[i])
        as = Float64(ast_scores[i])
        ds = Float64(doc_scores[i])
        sb = sample_quality_score(item)

        total = 0.0
        if pq.mode === :code
            base_sim = 0.55 * ts + 0.30 * as + 0.15 * ds
            base_sim <= 0.005 && continue
            total = base_sim
            if !isnothing(code_inferred_kinds) && (item.kind in code_inferred_kinds)
                total += 0.08
            end
            # Mild readability tie-breaker
            total += 0.04 * sb
        elseif pure_sample_browse
            # Category sample query (e.g. "構造体のサンプルコードを出して")
            total = sb
            if !isempty(inferred_pkg_set) && (item.package in inferred_pkg_set)
                total += 0.20
            end
        else
            # Topic / keyword search
            base_sim = 0.70 * ds + 0.30 * ts
            if base_sim <= 0.005 && !(item.package in inferred_pkg_set)
                continue
            end
            total = base_sim
            if !isempty(inferred_pkg_set) && (item.package in inferred_pkg_set)
                total += 0.15
            end
            # Exact identifier match bonus
            item_name_low = lowercase(item.name)
            short_low = occursin('.', item_name_low) ? last(split(item_name_low, '.')) : item_name_low
            if item_name_low == raw_low || short_low == raw_low || short_low in expanded_set
                total += 0.25
            end
            total += (pq.sample_intent ? 0.22 : 0.08) * sb
        end

        push!(candidates, (total, i, ts, as, ds, sb))
    end

    isempty(candidates) && return (SearchResult[], pq)

    # Sort descending by total score (with deterministic tie-break by id)
    sort!(candidates; by = x -> (-x[1], x[2]))

    # Assemble topk results with optional diversity (avoid flooding Top-K with 10 overloads of one function)
    results = SearchResult[]
    sizehint!(results, topk)
    seen_name_pkg = Dict{Tuple{String, String}, Int}()
    seen_pkg_counts = Dict{String, Int}()

    max_per_name = (pq.mode === :code) ? 2 : 1
    # In pure sample browse (no specific package filter), spread examples across packages/stdlibs
    spread_packages = pure_sample_browse && isnothing(pkg_filter) && isempty(inferred_pkg_set) && diversify
    max_per_pkg = spread_packages ? max(2, cld(topk, 4)) : topk

    overflow = SearchResult[]

    for (total, idx, ts, as, ds, sb) in candidates
        length(results) >= topk && break
        item = engine.items[idx]
        short_name = occursin('.', item.name) ? last(split(item.name, '.')) : item.name
        key = (item.package, short_name)

        name_cnt = get(seen_name_pkg, key, 0)
        pkg_cnt = get(seen_pkg_counts, item.package, 0)

        res = SearchResult(item, total, ts, as, ds, sb)
        if diversify && (name_cnt >= max_per_name || pkg_cnt >= max_per_pkg)
            length(overflow) < topk && push!(overflow, res)
            continue
        end

        seen_name_pkg[key] = name_cnt + 1
        seen_pkg_counts[item.package] = pkg_cnt + 1
        push!(results, res)
    end

    # Fill remaining slots from overflow if diversity filtered too aggressively
    if length(results) < topk && !isempty(overflow)
        for res in overflow
            length(results) >= topk && break
            push!(results, res)
        end
    end

    return (results, pq)
end

"""
    suggest(engine::CodeSearchEngine, query::AbstractString; kwargs...) -> Vector{SearchResult}

Convenience wrapper returning just the ranked `Vector{SearchResult}`.
"""
function suggest(engine::CodeSearchEngine, query::AbstractString; kwargs...)::Vector{SearchResult}
    results, _ = search(engine, query; kwargs...)
    return results
end

function Base.close(engine::CodeSearchEngine)
    !isnothing(engine.store) && close(engine.store)
end
