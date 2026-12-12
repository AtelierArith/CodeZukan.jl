using Test
using CodeZukan
using HTTP
using JSON3

@testset "CodeZukan.jl" begin
    @testset "Collector & JuliaSyntax parsing" begin
        mktempdir() do dir
            sample_file = joinpath(dir, "sample.jl")
            write(sample_file, """
            module DemoPkg
            export compute_sum, Point, @timed_block

            \"\"\"
            Compute the sum of elements in a vector.
            \"\"\"
            @inline function compute_sum(xs::AbstractVector{T}) where {T<:Number}
                s = zero(T)
                for x in xs
                    s += x
                end
                return s
            end

            double(x) = 2x

            \"\"\"A 2D immutable point.\"\"\"
            struct Point{T<:Real}
                x::T
                y::T
            end

            mutable struct Counter
                n::Int
            end

            abstract type AbstractShape end

            \"\"\"Measure elapsed time of an expression.\"\"\"
            macro timed_block(ex)
                quote
                    t0 = time()
                    val = \$(esc(ex))
                    (val, time() - t0)
                end
            end

            const DEFAULT_TOL = 1e-8
            end
            """)

            items, exports = parse_file_items(sample_file, "DemoPkg", "demo/sample.jl")
            @test "compute_sum" in exports
            @test "Point" in exports
            @test "@timed_block" in exports

            kinds_by_name = Dict(it.name => it.kind for it in items)
            @test kinds_by_name["compute_sum"] === :function
            @test kinds_by_name["double"] === :function
            @test kinds_by_name["Point"] === :struct
            @test kinds_by_name["Counter"] === :mutable_struct
            @test kinds_by_name["AbstractShape"] === :abstract_type
            @test kinds_by_name["@timed_block"] === :macro
            @test kinds_by_name["DEFAULT_TOL"] === :const

            fn_item = first(filter(it -> it.name == "compute_sum", items))
            @test occursin("Compute the sum", fn_item.docstring)
            @test occursin("@inline function compute_sum", fn_item.source)
        end
    end

    @testset "Query mode detection & Japanese intent parsing" begin
        @test detect_query_mode("関数のサンプルコードを出して") === :text
        @test detect_query_mode("構造体のサンプルコードを出して") === :text
        @test detect_query_mode("マクロのサンプルコードを出して") === :text
        @test detect_query_mode("binary search") === :text
        @test detect_query_mode("function foo(x::Vector{Int})\n    return sum(x)\nend") === :code
        @test detect_query_mode("# 合計を計算する\nfunction f(xs)\n    s = 0\n    for x in xs\n        s += x\n    end\nend") === :code
        @test detect_query_mode("struct MyType{T<:Real}\n    x::T\n") === :code

        pq_fn = parse_query("関数のサンプルコードを出して")
        @test pq_fn.mode === :text
        @test :function in pq_fn.kinds
        @test pq_fn.sample_intent

        pq_st = parse_query("構造体のサンプルコードを出して")
        @test pq_st.mode === :text
        @test :struct in pq_st.kinds && :mutable_struct in pq_st.kinds
        @test pq_st.sample_intent

        pq_mac = parse_query("マクロのサンプルコードを出して")
        @test pq_mac.mode === :text
        @test :macro in pq_mac.kinds
        @test pq_mac.sample_intent

        pq_mat = parse_query("行列の計算をする関数")
        @test :function in pq_mat.kinds
        @test "LinearAlgebra" in pq_mat.packages
        @test "matrix" in pq_mat.expanded_terms
        @test !parse_query("例外を処理する").sample_intent
        @test parse_query("可変構造体のサンプル").kinds == [:mutable_struct]
        @test parse_query("アブストラクト型のサンプル").kinds == [:abstract_type]
        @test isempty(parse_query("抽象型のサンプル").expanded_terms)
        @test isempty(parse_query("show me examples").expanded_terms)
        @test parse_query("struct examples").mode == :text
        @test first(parse_query("配列をランダムに並べ替える").expanded_terms) == "shuffle"
        @test first(parse_query("配列の最大値の位置").expanded_terms) == "argmax"
        @test first(parse_query("重複した要素を削除").expanded_terms) == "unique"
        @test first(parse_query("文字列をカンマ区切りで結合").expanded_terms) == "join"
    end

    @testset "Identifier and filter-only lookups" begin
        names = ["show", "get", "αβγδ"]
        engine = build_engine([
            CodeItem(i, :function, name, "Base", "Base", "demo.jl", i, i, 1,
                     "$name(x)", "", "$name(x) = x", i != 3) for (i, name) in enumerate(names)
        ])
        for name in names
            @test only(suggest(engine, name; topk = 1)).item.name == name
        end
        @test length(suggest(engine, ""; mode = :code, kind = :function)) == 3
        @test length(suggest(engine, ""; exported_only = true)) == 2
    end

    @testset "Sample ranking by distinct referencing definitions" begin
        definitions = [
            (:macro, "@rare", "macro rare(x); x; end"),
            (:macro, "@common", "macro common(x); x; end"),
            (:function, "rare", "rare(x) = x"),
            (:function, "f", "f(x) = (@common x, @common x, rare(x)) # @rare"),
            (:function, "g", "g(x) = (Demo.@common x, \"@rare\")"),
        ]
        engine = build_engine([
            CodeItem(i, kind, name, "Base", "Base", "demo.jl", i, i, 1, src, "", src, true)
            for (i, (kind, name, src)) in enumerate(definitions)
        ])
        @test engine.references["@common"] == 2
        @test engine.references["@rare"] == 0
        @test engine.references["rare"] == 1
        @test first(suggest(engine, "マクロのサンプル")).item.name == "@common"
        @test first(suggest(engine, "@rare")).item.name == "@rare"
    end

    @testset "Japanese operations outrank generic array matches" begin
        names = ["getindex", "sort", "sort!", "sum", "mean"]
        engine = build_engine([
            CodeItem(i, :function, name, name == "mean" ? "Statistics" : "Base",
                     "Demo", "demo.jl", i, i, 1, "$name(xs)", "Array operations",
                     "$name(xs) = xs", true) for (i, name) in enumerate(names)
        ])
        for (query, expected) in [
            "配列を昇順に並べ替えたい" => "sort",
            "配列を破壊的にソート" => "sort!",
            "配列をその場で並べ替える" => "sort!",
            "配列を非破壊的にソート" => "sort",
            "配列の合計を求める関数" => "sum",
            "配列の平均を教えて" => "mean",
        ]
            @test only(suggest(engine, query; topk = 1)).item.name == expected
        end
        @test all(r -> r.item.package == "Base", suggest(engine, "配列の平均"; package = "Base"))
    end

    @testset "SQLiteStore, MultiViewIndex, Search & HTTP API" begin
        items = [
            CodeItem(1, :function, "my_sum", "Base", "Base", "base/reduce.jl", 1, 7, 7,
                     "function my_sum(xs::AbstractVector{T}) where T",
                     "Return the sum of all elements in a vector.",
                     "function my_sum(xs::AbstractVector{T}) where T\n    acc = zero(T)\n    for x in xs\n        acc += x\n    end\n    return acc\nend",
                     true),
            CodeItem(2, :struct, "Date", "Dates", "Dates", "stdlib/Dates/src/types.jl", 10, 14, 5,
                     "struct Date <: TimeType",
                     "Represents a calendar date with year, month, and day.",
                     "struct Date <: TimeType\n    instant::UTInstant{Day}\nend",
                     true),
            CodeItem(3, :macro, "@elapsed", "Base", "Base", "base/timing.jl", 20, 27, 8,
                     "macro elapsed(ex)",
                     "Evaluate an expression and return the elapsed time in seconds.",
                     "macro elapsed(ex)\n    quote\n        t0 = time_ns()\n        \$(esc(ex))\n        (time_ns() - t0) / 1e9\n    end\nend",
                     true),
            CodeItem(4, :function, "eigvals", "LinearAlgebra", "LinearAlgebra", "stdlib/LinearAlgebra/src/eigen.jl", 50, 56, 7,
                     "function eigvals(A::AbstractMatrix)",
                     "Compute the eigenvalues of matrix A.",
                     "function eigvals(A::AbstractMatrix)\n    F = eigen(A)\n    return F.values\nend",
                     true),
        ]

        @testset "Macro name lookup" begin
            macros = [
                CodeItem(1, :macro, "@other", "Base", "Base", "base/other.jl", 1, 1, 1,
                         "macro other()", "", "macro other(); end", true),
                CodeItem(2, :macro, "@show", "Base", "Base", "base/show.jl", 1, 3, 3,
                         "macro show(exs...)", "", "macro show(exs...)\n    Expr(:block, exs...)\nend", true),
            ]
            lookup = build_engine(macros)
            for query in ("macro show", "@show", "macro @show", "変数の値を表示するマクロ")
                @test only(suggest(lookup, query; topk = 1)).item.name == "@show"
            end
            @test isempty(suggest(lookup, "macro show"; package = "Dates"))
        end

        mktempdir() do dir
            db_path = joinpath(dir, "codezukan.sqlite")
            store = SQLiteStore(db_path)
            save_items!(store, items; metadata = Dict("julia_version" => string(VERSION)))
            loaded = load_all_items(store)
            @test length(loaded) == length(items)
            @test get_item(store, 2).name == "Date"

            engine = build_engine(loaded; store = store, db_path = db_path)

            # 1. Code-to-code similarity (renamed variables!)
            code_q = """
            function total_vec(arr::AbstractVector{S}) where S
                s = zero(S)
                for v in arr
                    s += v
                end
                return s
            end
            """
            res_code, pq_code = search(engine, code_q; topk = 3)
            @test pq_code.mode === :code
            @test !isempty(res_code)
            @test res_code[1].item.name == "my_sum"

            # 2. Category sample queries in Japanese
            res_struct, _ = search(engine, "構造体のサンプルコードを出して"; topk = 3)
            @test length(res_struct) == 1
            @test res_struct[1].item.kind === :struct
            @test res_struct[1].item.name == "Date"

            res_macro, _ = search(engine, "マクロのサンプルコードを出して"; topk = 3)
            @test length(res_macro) == 1
            @test res_macro[1].item.kind === :macro
            @test res_macro[1].item.name == "@elapsed"

            res_mat, _ = search(engine, "行列の固有値を求める関数"; topk = 3)
            @test !isempty(res_mat)
            @test res_mat[1].item.name == "eigvals"

            # 3. HTTP WebUI & API endpoints
            server = serve(engine; port = 0, async = true)
            port = HTTP.port(server)
            try
                @test port > 0
                @test_throws HTTP.AddressInUseError serve(; data_dir = dir, port, async = true, open_browser = false)
                background = serve(; data_dir = dir, port = 0, async = true, open_browser = false)
                try
                    @test HTTP.port(background) != port
                    @test HTTP.get("http://127.0.0.1:$(HTTP.port(background))/").status == 200
                finally
                    close(background)
                end
                r_html = HTTP.get("http://127.0.0.1:$(port)/")
                @test r_html.status == 200
                @test occursin("monaco-editor", String(r_html.body))

                r_stats = HTTP.get("http://127.0.0.1:$(port)/api/stats")
                @test r_stats.status == 200
                stats_json = JSON3.read(String(r_stats.body))
                @test stats_json[:total] == 4

                symbols = JSON3.read(String(HTTP.get("http://127.0.0.1:$(port)/api/unicode").body), Dict{String,String})
                @test symbols[raw"\sqrt"] == "√"
                @test symbols[raw"\alpha"] == "α"
                @test symbols[raw"\:smile:"] == "😄"

                r_search = HTTP.post(
                    "http://127.0.0.1:$(port)/api/search",
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict("query" => "マクロのサンプルコードを出して", "topk" => 5)),
                )
                @test r_search.status == 200
                sjson = JSON3.read(String(r_search.body))
                @test length(sjson[:results]) == 1
                @test sjson[:results][1][:name] == "@elapsed"
                @test sjson[:total] == 1
                @test sjson[:page] == sjson[:pages] == 1

                function sample_page(page)
                    response = HTTP.post(
                        "http://127.0.0.1:$(port)/api/search",
                        ["Content-Type" => "application/json"],
                        JSON3.write((query = "サンプル", topk = 3, page = page)),
                    )
                    return JSON3.read(String(response.body))
                end
                first_page, last_page = sample_page(1), sample_page(2)
                @test first_page.total == 4
                @test first_page.pages == last_page.page == 2
                @test length(first_page.results) == 3
                @test length(last_page.results) == 1
                @test sort([r.id for p in (first_page, last_page) for r in p.results]) == 1:4
                for body in ([], (query = nothing,), (topk = "12",), (exported_only = 2,), (page = 0,))
                    invalid = HTTP.post(
                        "http://127.0.0.1:$(port)/api/search",
                        ["Content-Type" => "application/json"],
                        JSON3.write(body); status_exception = false,
                    )
                    @test invalid.status == 400
                end
            finally
                close(server)
                close(engine)
            end
        end
    end
end
