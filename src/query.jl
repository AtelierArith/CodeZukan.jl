"""
Query classification (code vs. natural language) and Japanese/English intent parsing.
No LLM required: uses lexical/syntactic signals and curated Julia domain dictionaries.
"""

const KIND_PATTERNS = Pair{Regex, Vector{Symbol}}[
    r"(可変構造体|ミュータブル構造体|mutable\s+struct)"i => [:mutable_struct],
    r"(抽象型|アブストラクト型|abstract\s+type)"i => [:abstract_type],
    r"(構造体|ストラクト|\bstructs?\b)"i => [:struct, :mutable_struct],
    r"(プリミティブ型|primitive\s+type)"i => [:primitive_type],
    r"(マクロ|\bmacros?\b)"i => [:macro],
    r"(定数|\bconstants?\b|\bconst\b)"i => [:const],
    r"(関数|メソッド|ファンクション|\bfunctions?\b|\bmethods?\b)"i => [:function],
]

const SAMPLE_INTENT_PATTERN = r"(サンプル|例(?!外)|見本|書き方|テンプレート|教えて|出して|見せて|\bsamples?\b|\bexamples?\b|\btemplate\b|\bshow\s+me\b)"i

# Prefer specific operations over broad topics such as 配列. First match wins,
# so compound requests (e.g. 最大値の位置) precede their shorter forms.
const JAPANESE_OPERATIONS = [
    r"(?:変数|式|値).*(?:表示|出力).*マクロ|デバッグ表示" => ["@show"],
    r"経過時間|実行時間だけ" => ["@elapsed", "@time"],
    r"(?:実行|処理|計算)時間|時間を(?:測|計測)" => ["@time", "@elapsed"],
    r"(?:メモリ|メモリー).*(?:割り当て|確保量|割当量)" => ["@allocated"],
    r"例外.*(?:テスト|検証)|テスト.*例外" => ["@test_throws"],
    r"テストセット|テスト.*グループ" => ["@testset"],
    r"単体テスト|ユニットテスト|テスト.*マクロ" => ["@test"],
    r"アサート|表明.*マクロ" => ["@assert"],
    r"警告.*(?:出|表示)" => ["@warn"],
    r"並列.*(?:ループ|繰り返し)|ループ.*並列" => ["@threads"],
    r"非同期.*(?:実行|タスク)" => ["@async", "@spawn"],
    r"二分探索|二分検索|バイナリサーチ" => ["searchsorted", "searchsortedfirst", "searchsortedlast"],
    r"(?:並[べび]替え|ソート).*(?:添字|インデックス|インデクス)" => ["sortperm"],
    r"シャッフル|ランダムに並" => ["shuffle", "shuffle!"],
    r"並[べび]替|並[べび]かえ|ソート|整列|昇順|降順|小さい順|大きい順" => ["sort", "sort!"],
    r"重複(?:した要素|する要素|要素)?[をの]?(?:取り?除|なく|除|削|排|消|省)|一意な要素|ユニークな要素" => ["unique", "unique!"],
    r"重複.*(?:確認|判定|あるか)" => ["allunique"],
    r"逆順|逆さま|配列.*反転|逆に並べ" => ["reverse", "reverse!"],
    r"最大値.*(?:位置|添字|インデ[ッ]?クス)|最大の要素の位置" => ["argmax", "findmax"],
    r"最小値.*(?:位置|添字|インデ[ッ]?クス)|最小の要素の位置" => ["argmin", "findmin"],
    r"最小値.*最大値|最大値.*最小値" => ["extrema"],
    r"最大値|一番大き|最大の要素" => ["maximum", "max"],
    r"最小値|一番小さ|最小の要素" => ["minimum", "min"],
    r"累積和|累計|累積合計" => ["cumsum"],
    r"合計|総和|要素の和|足し合わ|足しあわ|全部足す" => ["sum"],
    r"総積|要素の積|掛け合わ" => ["prod"],
    r"平均" => ["mean"],
    r"中央値|メディアン" => ["median"],
    r"標準偏差" => ["std"],
    r"共分散" => ["cov"],
    r"分散(?!処理|計算|環境|並列)" => ["var"],
    r"相関係数" => ["cor"],
    r"最初の一致|最初に.*(?:一致|満た|合う)|条件.*最初" => ["findfirst"],
    r"最後の一致|最後に.*(?:一致|満た|合う)|条件.*最後" => ["findlast"],
    r"(?:条件|一致).*(?:添字|インデッ?クス|位置).*?(?:すべて|全部|一覧)|条件.*すべての位置" => ["findall"],
    r"空かどうか|空か確認|空であるか|空の判定" => ["isempty"],
    r"要素数|要素の数|文字数|長さ" => ["length"],
    r"個数を数|数える|カウント" => ["count"],
    r"絞り込|絞る|フィルタ|条件.*(?:抽出|取り出|残す)" => ["filter", "filter!"],
    r"各要素.*(?:適用|変換)|要素ごとに.*適用" => ["map", "broadcast"],
    r"末尾に追加|末尾に挿入" => ["push!", "append!"],
    r"先頭に追加|先頭に挿入" => ["pushfirst!"],
    r"末尾.*(?:取り出|削除)" => ["pop!"],
    r"先頭.*(?:取り出|削除)" => ["popfirst!"],
    r"形状を変|次元を変|リシェイプ" => ["reshape"],
    r"縦に(?:結合|連結)|垂直連結" => ["vcat"],
    r"横に(?:結合|連結)|水平連結" => ["hcat"],
    r"深いコピー|ディープコピー" => ["deepcopy"],
    r"文字列.*(?:連結|結合|つな|繋)|区切り.*(?:連結|結合)" => ["join"],
    r"文字列.*(?:分割|区切|分け)|区切り文字で|スプリット" => ["split"],
    r"置換|置き換|置きかえ" => ["replace"],
    r"前後の空白|空白.*(?:削除|除去)|トリム" => ["strip"],
    r"大文字に|大文字化" => ["uppercase"],
    r"小文字に|小文字化" => ["lowercase"],
    r"文字列.*(?:数値|整数|浮動小数).*変換|パース" => ["parse", "tryparse"],
    r"正規表現.*(?:一致|マッチ|検索)" => ["match", "eachmatch"],
    r"部分文字列.*含|文字列.*含まれ" => ["occursin", "contains"],
    r"一行ずつ|1行ずつ|行ごとに読" => ["eachline", "readlines"],
    r"ファイル.*(?:読[みむ込]|よみこ)" => ["read", "readlines"],
    r"ファイル.*(?:書[きく]|保存|出力)" => ["write", "open"],
    r"ファイル.*開" => ["open"],
    r"ファイル.*存在" => ["isfile"],
    r"(?:ディレクトリ|フォルダ).*存在" => ["isdir"],
    r"(?:ディレクトリ|フォルダ).*作成" => ["mkpath"],
    r"ファイル.*一覧|ディレクトリの中身" => ["readdir"],
    r"パス.*(?:結合|連結|つな)" => ["joinpath"],
    r"キー.*(?:存在|含まれ|あるか)" => ["haskey"],
    r"辞書.*(?:結合|統合|マージ)" => ["merge", "merge!"],
    r"辞書.*キー.*(?:一覧|取得|列挙)" => ["keys"],
    r"辞書.*値.*(?:一覧|列挙)" => ["values"],
    r"固有ベクトル" => ["eigvecs", "eigen"],
    r"固有値" => ["eigvals", "eigen"],
    r"特異値" => ["svd", "svdvals"],
    r"行列式" => ["det"],
    r"擬似逆行列|疑似逆行列" => ["pinv"],
    r"逆行列" => ["inv"],
    r"転置" => ["transpose"],
    r"内積|ドット積" => ["dot"],
    r"外積|クロス積" => ["cross"],
    r"和集合" => ["union"],
    r"積集合|共通部分|共通の要素" => ["intersect"],
    r"差集合" => ["setdiff"],
    r"四捨五入|丸める" => ["round"],
    r"切り?捨て" => ["floor"],
    r"切り?上げ" => ["ceil"],
    r"平方根|ルートを求" => ["sqrt"],
    r"正規分布|ガウス乱数" => ["randn"],
    r"乱数.*(?:シード|種)|シード.*固定" => ["seed!"],
    r"乱数.*(?:生成|作|発生)|ランダムに選" => ["rand"],
    r"今日の日付|本日の日付" => ["today"],
    r"現在時刻|現在の日時|今の時刻" => ["now"],
]

function _operation_names(s)
    if _has_japanese(s)
        for (pattern, names) in JAPANESE_OPERATIONS
            occursin(pattern, s) || continue
            if occursin(r"(?<!非)破壊的|上書き|インプレース|その場で", s)
                mutating = first(names) * "!"
                mutating in names && return [mutating]
            end
            return names
        end
    end
    return String[]
end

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
    r"(複素数|有理数|多倍長|浮動小数|整数|数学|三角|指数|対数)" => (["complex", "rational", "bigint", "float", "int", "math", "sin", "cos", "exp", "log"], ["Base"]),
    r"(イテレータ|反復|ジェネレータ|列挙|ループ)" => (["iterate", "iterator", "enumerate", "zip", "filter", "map", "fold", "reduce"], ["Base"]),
    r"(型|ディスパッチ|変換|昇格)" => (["type", "promote", "convert", "eltype", "typeof", "supertype", "subtypes"], ["Base"]),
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
    occursin(r"^(?:mutable\s+struct|abstract\s+type|primitive\s+type|function|struct|macro)s?\s+(?:examples?|samples?)$"i, s) && return :text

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
    return first(_parse_query(raw, force_mode))
end

function _parse_query(raw, force_mode)
    s = strip(raw)
    mode = isempty(s) ? :text : isnothing(force_mode) ? detect_query_mode(s) : force_mode

    if mode === :code
        return ParsedQuery(s, :code, Symbol[], String[], String[], false), String[]
    end

    kinds = Symbol[]
    # Consume specific kind labels before matching shorter labels or topics.
    kind_text = s
    for (pat, ks) in KIND_PATTERNS
        if occursin(pat, kind_text)
            kind_text = replace(kind_text, pat => " ")
            for k in ks
                k in kinds || push!(kinds, k)
            end
        end
    end

    sample_intent = occursin(SAMPLE_INTENT_PATTERN, s)

    operations = _operation_names(s)
    expanded_terms = copy(operations)
    packages = String[]
    for (pat, (terms, pkgs)) in DOMAIN_DICTIONARY
        if occursin(pat, kind_text)
            for t in terms
                t in expanded_terms || push!(expanded_terms, t)
            end
            for p in pkgs
                p in packages || push!(packages, p)
            end
        end
    end

    # Extract ASCII / English words from the query itself
    for m in eachmatch(r"[A-Za-z_@][A-Za-z0-9_!]*", kind_text)
        w = lowercase(m.match)
        if (m.match == s && !sample_intent && isempty(kinds)) || (!(w in STOP_WORDS_EN) && length(w) >= 2)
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

    return ParsedQuery(s, mode, kinds, packages, expanded_terms, sample_intent), operations
end
