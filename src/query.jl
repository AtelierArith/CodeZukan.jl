"""
Query classification (code vs. natural language) and Japanese/English intent parsing.
No LLM required: uses lexical/syntactic signals and curated Julia domain dictionaries.
"""

const KIND_PATTERNS = Pair{Regex, Vector{Symbol}}[
    r"(可変構造体|ミュータブル構造体|mutable\s+struct)"i => [:mutable_struct],
    r"(構造体|ストラクト|\bstructs?\b)"i => [:struct, :mutable_struct],
    r"(抽象型|アブストラクト型|abstract\s+type)"i => [:abstract_type],
    r"(プリミティブ型|primitive\s+type)"i => [:primitive_type],
    r"(マクロ|\bmacros?\b)"i => [:macro],
    r"(定数|\bconstants?\b|\bconst\b)"i => [:const],
    r"(関数|メソッド|ファンクション|\bfunctions?\b|\bmethods?\b)"i => [:function],
]

const SAMPLE_INTENT_PATTERN = r"(サンプル|例|見本|書き方|テンプレート|教えて|出して|見せて|\bsamples?\b|\bexamples?\b|\btemplate\b|\bshow\s+me\b)"i

# Japanese / domain term -> (expanded English search terms, optional package hints)
const DOMAIN_DICTIONARY = Pair{Regex, Tuple{Vector{String}, Vector{String}}}[
    r"(固有値|固有ベクトル)" => (["eigen", "eigvals", "eigvecs", "eigenvalue"], ["LinearAlgebra"]),
    r"(特異値)" => (["svd", "svdvals"], ["LinearAlgebra"]),
    r"(逆行列|擬似逆行列)" => (["inv", "pinv"], ["LinearAlgebra"]),
    r"(対角行列|対角)" => (["diag", "diagonal", "tridiagonal"], ["LinearAlgebra"]),
    r"(転置|随伴)" => (["transpose", "adjoint"], ["LinearAlgebra"]),
    r"(内積|ドット積)" => (["dot"], ["LinearAlgebra"]),
    r"(外積|クロス積)" => (["cross"], ["LinearAlgebra"]),
    r"(線形代数|行列)" => (["matrix", "linear", "algebra", "mul"], ["LinearAlgebra"]),
    r"(疎行列|スパース)" => (["sparse", "csc", "nzval", "rowval", "colptr", "spzeros"], ["SparseArrays"]),
    r"(平均)" => (["mean"], ["Statistics"]),
    r"(分散|標準偏差)" => (["var", "std", "variance"], ["Statistics"]),
    r"(中央値|分位)" => (["median", "quantile"], ["Statistics"]),
    r"(相関係数|共分散)" => (["cor", "cov"], ["Statistics"]),
    r"(統計)" => (["mean", "var", "std", "median", "statistics"], ["Statistics"]),
    r"(日付|時刻|日時|カレンダー|タイムスタンプ|年月)" => (["date", "datetime", "time", "period", "format", "year", "month", "day"], ["Dates"]),
    r"(シャッフル)" => (["shuffle", "randperm"], ["Random"]),
    r"(乱数|ランダム|サンプリング|シード|確率)" => (["rand", "randn", "rng", "seed", "random", "mersenne"], ["Random"]),
    r"(正規表現)" => (["regex", "match", "eachmatch", "replace"], ["Base"]),
    r"(文字列|テキスト|パース|フォーマット|分割|結合)" => (["string", "substring", "parse", "split", "join", "replace", "print"], ["Base", "Printf", "Unicode"]),
    r"(配列|ベクタ|ベクトル|リスト|スライス|インデクス|添字)" => (["array", "vector", "abstractarray", "getindex", "setindex", "push", "pop", "axes", "broadcast"], ["Base"]),
    r"(辞書|ハッシュ|マップ|連想配列)" => (["dict", "hash", "keys", "values", "get", "merge", "delete"], ["Base"]),
    r"(集合|セット)" => (["set", "union", "intersect", "setdiff"], ["Base"]),
    r"(二分探索)" => (["searchsorted", "searchsortedfirst", "searchsortedlast"], ["Base"]),
    r"(ソート|並び替え|整列)" => (["sort", "sortperm", "issorted", "quicksort", "mergesort"], ["Base"]),
    r"(ファイル|パス|ディレクトリ|入出力|読み書き|ストリーム)" => (["file", "path", "dir", "open", "read", "write", "io", "stream", "buffer"], ["Base"]),
    r"(並列|スレッド|マルチスレッド|タスク|非同期|チャネル|ロック)" => (["thread", "threads", "spawn", "task", "async", "channel", "lock", "atomic"], ["Base"]),
    r"(テスト|ユニットテスト|アサート|検証)" => (["test", "testset", "throws", "broken"], ["Test"]),
    r"(ログ|ロギング|警告)" => (["log", "logger", "warn", "info"], ["Logging", "Base"]),
    r"(エラー|例外)" => (["error", "exception", "throw", "try"], ["Base"]),
    r"(暗号|SHA|チェックサム)" => (["sha", "sha256", "digest"], ["SHA"]),
    r"(複素数|有理数|多倍長|浮動小数|整数|数学|三角関数|指数|対数)" => (["complex", "rational", "bigint", "float", "int", "math", "sin", "cos", "exp", "log"], ["Base"]),
    r"(イテレータ|反復|ジェネレータ|列挙|ループ)" => (["iterate", "iterator", "enumerate", "zip", "filter", "map", "fold", "reduce"], ["Base"]),
    r"(型|型パラメータ|マルチプルディスパッチ|ディスパッチ|変換|昇格)" => (["type", "promote", "convert", "eltype", "typeof", "supertype", "subtypes"], ["Base"]),
    r"(シリアライズ|直列化|TOML|UUID|Base64|CSV|区切り文字)" => (["serialize", "deserialize", "toml", "uuid", "base64", "readdlm", "writedlm"], ["Serialization", "TOML", "UUIDs", "Base64", "DelimitedFiles"]),
    r"(プロファイル|ベンチマーク|計測|時間)" => (["profile", "time", "elapsed", "allocated", "bytes"], ["Profile", "Base"]),
    r"(メモリ|ポインタ|C連携|FFI|バイト)" => (["ptr", "pointer", "ccall", "unsafe", "memory", "bytes", "reinterpret"], ["Base"]),
]

const STOP_WORDS_EN = Set([
    "a", "an", "the", "of", "to", "in", "on", "for", "with", "by", "from", "as",
    "is", "are", "be", "that", "this", "it", "how", "do", "i", "me", "my",
    "show", "give", "find", "get", "code", "sample", "samples", "example", "examples",
    "julia", "stdlib", "base", "please", "want", "need", "write",
])

"""
    _strip_comments_and_strings(s::AbstractString) -> String

Removes `# ...` comments and quoted string contents for heuristic code vs. text detection.
"""
function _strip_comments_and_strings(s::AbstractString)
    # Remove triple-quoted strings, regular strings, and line comments
    cleaned = replace(s, r"\"\"\"[\s\S]*?\"\"\"" => " ")
    cleaned = replace(cleaned, r"\"([^\"\\]|\\.)*\"" => " ")
    cleaned = replace(cleaned, r"#[^\n]*" => " ")
    return cleaned
end

function _has_japanese(s::AbstractString)::Bool
    return occursin(r"[\p{Hiragana}\p{Katakana}\p{Han}]", s)
end

"""
    detect_query_mode(raw::AbstractString) -> Symbol

Returns `:code` if the input looks like Julia source code (even partial/incomplete),
otherwise `:text`.
"""
function detect_query_mode(raw::AbstractString)::Symbol
    s = strip(raw)
    isempty(s) && return :text

    cleaned = _strip_comments_and_strings(s)

    # Strong Julia syntax indicators
    code_score = 0
    occursin(r"\b(function|struct|mutable\s+struct|abstract\s+type|primitive\s+type|macro|module|begin|let|quote|try|catch|finally|for|while|elseif|else|end|return|where|using|import|export|const)\b", cleaned) && (code_score += 2)
    occursin(r"::|=>|->|\+=|-=|\*=|/=|<:|>:|\.\+|\.-|\.\*|\./", cleaned) && (code_score += 2)
    occursin(r"@[A-Za-z_][A-Za-z0-9_!]*", cleaned) && (code_score += 2)
    occursin(r"[A-Za-z_][A-Za-z0-9_!]*\s*\([^)]*\)", cleaned) && (code_score += 2)
    occursin(r"[A-Za-z_][A-Za-z0-9_!]*\s*=\s*[^=]", cleaned) && (code_score += 2)
    occursin(r"\[[^\]]+\]|\{[^}]+\}", cleaned) && (code_score += 1)
    count('\n', cleaned) >= 2 && (code_score += 1)

    # If there is Japanese prose outside comments/strings and code_score is weak, treat as :text
    if _has_japanese(cleaned)
        return code_score >= 4 ? :code : :text
    end

    return code_score >= 2 ? :code : :text
end

"""
    parse_query(raw::AbstractString; force_mode::Union{Nothing, Symbol}=nothing) -> ParsedQuery

Parses a raw user query into structured mode, kind filters, package hints,
expanded English terms, and sample intent.
"""
function parse_query(raw::AbstractString; force_mode::Union{Nothing, Symbol} = nothing)::ParsedQuery
    s = strip(raw)
    mode = isnothing(force_mode) ? detect_query_mode(s) : force_mode

    if mode === :code
        return ParsedQuery(s, :code, Symbol[], String[], String[], false)
    end

    kinds = Symbol[]
    for (pat, ks) in KIND_PATTERNS
        if occursin(pat, s)
            for k in ks
                k in kinds || push!(kinds, k)
            end
        end
    end

    sample_intent = occursin(SAMPLE_INTENT_PATTERN, s)

    expanded_terms = String[]
    packages = String[]
    for (pat, (terms, pkgs)) in DOMAIN_DICTIONARY
        if occursin(pat, s)
            for t in terms
                t in expanded_terms || push!(expanded_terms, t)
            end
            for p in pkgs
                p in packages || push!(packages, p)
            end
        end
    end

    # Extract ASCII / English words from the query itself
    for m in eachmatch(r"[A-Za-z_@][A-Za-z0-9_!]*", s)
        w = lowercase(m.match)
        if !(w in STOP_WORDS_EN) && length(w) >= 2
            w in expanded_terms || push!(expanded_terms, w)
        end
    end

    # Also check if user directly mentioned a known stdlib package name
    for m in eachmatch(r"[A-Z][A-Za-z0-9]+", s)
        pkg = m.match
        if pkg in (
            "Base", "LinearAlgebra", "SparseArrays", "Statistics", "Dates", "Random",
            "Printf", "Test", "TOML", "SHA", "UUIDs", "Base64", "DelimitedFiles",
            "Logging", "Serialization", "Unicode", "InteractiveUtils", "Pkg", "Profile",
            "Sockets", "Distributed", "SharedArrays", "Future", "REPL", "Markdown", "Downloads"
        )
            pkg in packages || push!(packages, pkg)
        end
    end

    return ParsedQuery(s, mode, kinds, packages, expanded_terms, sample_intent)
end
