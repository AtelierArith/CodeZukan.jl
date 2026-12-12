"""
LLM-free multi-view TF-IDF sparse vectorization (Code Tokens + AST Structure + Docstring/Text).
Uses inverted-index SparseMatrixCSC layout (n_docs x n_features) for sub-millisecond search.
"""

using JuliaSyntax
using SparseArrays
using LinearAlgebra

struct TfidfView
    vocab::Dict{String, Int}
    idf::Vector{Float32}
    matrix::SparseMatrixCSC{Float32, Int32} # size: (n_docs, n_features), row-L2-normalized
end

struct MultiViewIndex <: AbstractVectorizer
    token_view::TfidfView
    ast_view::TfidfView
    doc_view::TfidfView
    n_docs::Int
end

const TEXT_STOPWORDS = Set([
    "a", "an", "the", "of", "to", "in", "on", "for", "with", "by", "from", "as",
    "is", "are", "was", "were", "be", "been", "being", "that", "this", "these", "those",
    "it", "its", "or", "and", "not", "if", "then", "else", "when", "can", "will", "may",
    "also", "see", "note", "return", "returns", "example", "examples", "julia", "using",
])

"""
Splits snake_case and camelCase identifiers into lowercase sub-tokens.
"""
function _split_identifier(ident::AbstractString)::Vector{String}
    s = replace(ident, r"^@+" => "")
    # Insert boundary between camelCase transitions: fooBar -> foo_Bar, XMLParser -> XML_Parser
    s = replace(s, r"([a-z0-9])([A-Z])" => s"\1_\2")
    s = replace(s, r"([A-Z]+)([A-Z][a-z])" => s"\1_\2")
    parts = split(lowercase(s), r"[^a-z0-9]+"; keepempty = false)
    return [String(p) for p in parts if length(p) >= 2]
end

"""
Lightweight suffix normalizer (no external NLP dependency).
"""
function _simple_stem(w::String)::String
    n = length(w)
    if n > 5 && endswith(w, "ies")
        return w[1:end-3] * "y"
    elseif n > 5 && endswith(w, "ing")
        return w[1:end-3]
    elseif n > 4 && endswith(w, "ed")
        return w[1:end-2]
    elseif n > 4 && endswith(w, "es")
        return w[1:end-2]
    elseif n > 3 && endswith(w, "s") && !endswith(w, "ss")
        return w[1:end-1]
    end
    return w
end

"""
    extract_code_tokens(code::AbstractString) -> Vector{String}

Tokenizes Julia source code using JuliaSyntax and produces unigram + bigram features
(identifiers, split sub-identifiers, keywords, operators, and literal types).
"""
function extract_code_tokens(code::AbstractString)::Vector{String}
    feats = String[]
    seq = String[]

    tokens = try
        JuliaSyntax.tokenize(code)
    catch
        return feats
    end

    for tok in tokens
        k = JuliaSyntax.kind(tok)
        if k == JuliaSyntax.K"Whitespace" || k == JuliaSyntax.K"NewlineWs" ||
           k == JuliaSyntax.K"Comment" || k == JuliaSyntax.K"EndMarker"
            continue
        end

        txt = JuliaSyntax.untokenize(tok, code)

        if k == JuliaSyntax.K"Identifier" || k == JuliaSyntax.K"MacroName"
            low = lowercase(txt)
            push!(feats, "id:" * low)
            push!(seq, low)
            for sub in _split_identifier(txt)
                if sub != low
                    push!(feats, "sub:" * sub)
                end
            end
        elseif JuliaSyntax.is_keyword(k)
            low = lowercase(txt)
            t = "kw:" * low
            push!(feats, t)
            push!(seq, t)
        elseif JuliaSyntax.is_operator(k)
            t = "op:" * txt
            push!(feats, t)
            push!(seq, t)
        elseif k == JuliaSyntax.K"Integer" || k == JuliaSyntax.K"BinInt" ||
               k == JuliaSyntax.K"OctInt" || k == JuliaSyntax.K"HexInt"
            push!(feats, "lit:int")
            push!(seq, "lit:int")
        elseif k == JuliaSyntax.K"Float" || k == JuliaSyntax.K"Float32"
            push!(feats, "lit:float")
            push!(seq, "lit:float")
        elseif k == JuliaSyntax.K"String" || k == JuliaSyntax.K"Char"
            push!(feats, "lit:str")
            push!(seq, "lit:str")
        elseif txt in ("(", ")", "[", "]", "{", "}")
            push!(seq, txt)
        end
    end

    # Token bigrams capture idiomatic Julia patterns (e.g. `kw:for|id:in`, `op:::|id:abstractvector`)
    nseq = length(seq)
    for i in 1:(nseq - 1)
        push!(feats, "bg:" * seq[i] * "|" * seq[i + 1])
    end

    return feats
end

const SKIP_AST_KINDS = Set([
    JuliaSyntax.K"toplevel",
    JuliaSyntax.K"error",
    JuliaSyntax.K"Identifier",
])

function _collect_ast_feats!(feats::Vector{String}, node::JuliaSyntax.SyntaxNode, parent_k::String)
    k = JuliaSyntax.kind(node)
    kstr = string(k)

    if !(k in SKIP_AST_KINDS)
        push!(feats, "ast:" * kstr)
        if !isempty(parent_k)
            push!(feats, "ast2:" * parent_k * ">" * kstr)
        end
    end

    # Preserve macro names (e.g. @inbounds, @simd, @views, @inline) as structural signals
    if k == JuliaSyntax.K"MacroName"
        mname = lowercase(strip(String(JuliaSyntax.sourcetext(node))))
        push!(feats, "astmac:@" * replace(mname, r"^@+" => ""))
    end

    cs = JuliaSyntax.children(node)
    isnothing(cs) && return
    next_parent = (k == JuliaSyntax.K"toplevel") ? "" : kstr
    for c in cs
        _collect_ast_feats!(feats, c, next_parent)
    end
end

"""
    extract_ast_features(code::AbstractString) -> Vector{String}

Extracts identifier-agnostic syntactic structure features (AST node kinds and
parent->child structural pairs) using JuliaSyntax. Works even on partial/incomplete code.
"""
function extract_ast_features(code::AbstractString)::Vector{String}
    feats = String[]
    tree = try
        JuliaSyntax.parseall(JuliaSyntax.SyntaxNode, code; ignore_errors = true)
    catch
        return feats
    end
    _collect_ast_feats!(feats, tree, "")
    return feats
end

"""
    extract_text_features(text::AbstractString) -> Vector{String}

Extracts normalized natural-language / identifier text features for docstring & keyword search.
"""
function extract_text_features(text::AbstractString)::Vector{String}
    feats = String[]
    for m in eachmatch(r"@[A-Za-z_][A-Za-z0-9_!]*|[A-Za-z_][A-Za-z0-9_!]*", text)
        raw = m.match
        low = lowercase(raw)
        if length(low) < 2 || low in TEXT_STOPWORDS
            continue
        end
        push!(feats, low)
        stemmed = _simple_stem(low)
        if stemmed != low && length(stemmed) >= 2
            push!(feats, stemmed)
        end
        for sub in _split_identifier(raw)
            if sub != low && !(sub in TEXT_STOPWORDS)
                push!(feats, sub)
                st = _simple_stem(sub)
                st != sub && push!(feats, st)
            end
        end
    end
    return feats
end

function _append_trigrams!(features, word)
    for i in eachindex(word)
        j = nextind(word, i, 2)
        j > lastindex(word) && break
        push!(features, "ng3:" * SubString(word, i, j))
    end
end

"""
Extracts enriched text features for a `CodeItem` (boosting name, package, and kind).
"""
function extract_item_text_features(item::CodeItem)::Vector{String}
    feats = String[]

    # Boost item name (3x) and add character 3-grams for partial name matching
    name_feats = extract_text_features(item.name)
    for _ in 1:3
        append!(feats, name_feats)
    end
    low_name = lowercase(replace(item.name, r"^@+" => ""))
    _append_trigrams!(feats, low_name)

    # Boost package name (2x) and module path
    pkg_feats = extract_text_features(item.package)
    for _ in 1:2
        append!(feats, pkg_feats)
    end
    append!(feats, extract_text_features(item.module_path))

    # Add kind tokens
    push!(feats, String(item.kind))
    if item.kind === :mutable_struct
        push!(feats, "mutable")
        push!(feats, "struct")
    elseif item.kind === :abstract_type
        push!(feats, "abstract")
        push!(feats, "type")
    end

    # Signature & docstring
    append!(feats, extract_text_features(item.signature))
    if !isempty(item.docstring)
        append!(feats, extract_text_features(item.docstring))
    end

    return feats
end

"""
Builds a row-L2-normalized `TfidfView` from per-document feature vectors.
"""
function build_tfidf_view(
    docs_feats::Vector{Vector{String}};
    min_df::Int = 1,
    max_df_ratio::Float64 = 0.85,
)::TfidfView
    n_docs = length(docs_feats)
    n_docs == 0 && return TfidfView(Dict{String, Int}(), Float32[], spzeros(Float32, Int32, 0, 0))

    # Pass 1: document frequency
    df = Dict{String, Int}()
    seen = Set{String}()
    for feats in docs_feats
        empty!(seen)
        for f in feats
            if !(f in seen)
                push!(seen, f)
                df[f] = get(df, f, 0) + 1
            end
        end
    end

    max_df = max(min_df, floor(Int, max_df_ratio * n_docs))
    vocab = Dict{String, Int}()
    idf_vec = Float32[]
    for (term, count) in df
        if count >= min_df && count <= max_df
            idx = length(idf_vec) + 1
            vocab[term] = idx
            # Smooth IDF
            push!(idf_vec, Float32(log((n_docs + 1.0) / (count + 1.0)) + 1.0))
        end
    end

    n_feats = length(idf_vec)
    n_feats == 0 && return TfidfView(vocab, idf_vec, spzeros(Float32, Int32, n_docs, 0))

    # Pass 2: build triplet lists with sublinear TF and row L2-normalization
    I = Int32[]
    J = Int32[]
    V = Float32[]
    tf_counts = Dict{Int, Int}()

    for (doc_id, feats) in enumerate(docs_feats)
        empty!(tf_counts)
        for f in feats
            fid = get(vocab, f, 0)
            fid == 0 && continue
            tf_counts[fid] = get(tf_counts, fid, 0) + 1
        end
        isempty(tf_counts) && continue

        norm_sq = 0.0f0
        start_pos = length(V) + 1
        for (fid, cnt) in tf_counts
            w = (1.0f0 + Float32(log(cnt))) * idf_vec[fid]
            push!(I, Int32(doc_id))
            push!(J, Int32(fid))
            push!(V, w)
            norm_sq += w * w
        end

        inv_norm = norm_sq > 0.0f0 ? (1.0f0 / sqrt(norm_sq)) : 0.0f0
        for p in start_pos:length(V)
            V[p] *= inv_norm
        end
    end

    mat = sparse(I, J, V, n_docs, n_feats)
    return TfidfView(vocab, idf_vec, mat)
end

"""
    fit_multiview_index(items::Vector{CodeItem}) -> MultiViewIndex

Builds all three TF-IDF sparse inverted indices (Code Tokens, AST Structure, Text/Docstring).
"""
function fit_multiview_index(items::Vector{CodeItem})::MultiViewIndex
    n = length(items)
    tok_docs = Vector{Vector{String}}(undef, n)
    ast_docs = Vector{Vector{String}}(undef, n)
    doc_docs = Vector{Vector{String}}(undef, n)

    for (i, item) in enumerate(items)
        tok_docs[i] = extract_code_tokens(item.source)
        ast_docs[i] = extract_ast_features(item.source)
        doc_docs[i] = extract_item_text_features(item)
    end

    token_view = build_tfidf_view(tok_docs; min_df = 2, max_df_ratio = 0.80)
    ast_view = build_tfidf_view(ast_docs; min_df = 2, max_df_ratio = 0.90)
    doc_view = build_tfidf_view(doc_docs; min_df = 1, max_df_ratio = 0.85)

    return MultiViewIndex(token_view, ast_view, doc_view, n)
end

"""
Computes cosine similarity against every document in `view` using its CSC inverted index.
Returns a `Vector{Float32}` of length `n_docs`.
"""
function score_view(view::TfidfView, query_feats::Vector{String})::Vector{Float32}
    n_docs = size(view.matrix, 1)
    scores = zeros(Float32, n_docs)
    (n_docs == 0 || isempty(query_feats) || isempty(view.vocab)) && return scores

    tf_counts = Dict{Int, Int}()
    for f in query_feats
        fid = get(view.vocab, f, 0)
        fid == 0 && continue
        tf_counts[fid] = get(tf_counts, fid, 0) + 1
    end
    isempty(tf_counts) && return scores

    # Compute L2-normalized query vector weights
    q_weights = Vector{Pair{Int, Float32}}()
    norm_sq = 0.0f0
    for (fid, cnt) in tf_counts
        w = (1.0f0 + Float32(log(cnt))) * view.idf[fid]
        push!(q_weights, fid => w)
        norm_sq += w * w
    end
    inv_norm = norm_sq > 0.0f0 ? (1.0f0 / sqrt(norm_sq)) : 0.0f0

    colptr = view.matrix.colptr
    rowval = view.matrix.rowval
    nzval = view.matrix.nzval

    @inbounds for (fid, raw_w) in q_weights
        qw = raw_w * inv_norm
        for p in colptr[fid]:(colptr[fid + 1] - 1)
            scores[rowval[p]] += nzval[p] * qw
        end
    end

    return scores
end
