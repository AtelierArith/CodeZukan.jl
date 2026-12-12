# CodeZukan.jl

Julia の `Base` および標準ライブラリ（`Sys.STDLIB`）のソースコードを構文木（`JuliaSyntax.jl`）で収集・データベース化し、**LLM を使わずに**高速なベクトル検索とサンプルコード提案を行うツールです。

## 主な特徴

- **Base + Stdlib 収集**: 実行中の Julia 本体の `share/julia/base` と `Sys.STDLIB` から `function`, `struct`, `mutable struct`, `macro`, `abstract type`, `primitive type`, `const` と docstring・`export` 情報を自動抽出
- **SQLite + 疎行列ハイブリッド DB**: メタデータ・ソースを `SQLite` に保存し、3 ビューの TF-IDF 疎行列転置インデックス（Code Token / AST 構造 / Docstring・テキスト）をバイナリ保存
- **LLM 不使用のハイブリッド検索**:
  - **Code-to-Code 類似検索**: 変数名を変えたコードや入力途中のコードでも、トークン + AST 構造類似度で類似コードを数ミリ秒で検索
  - **日本語・英語の意図検索**: 「関数のサンプルコードを出して」「構造体のサンプルコードを出して」「マクロのサンプルコードを出して」「行列の固有値を求める関数」などを自動解析し、docstring 付き・公開 API・適度な長さのコードを優先提示
- **Monaco Editor WebUI**: 左側の Monaco Editor（Julia シンタックス対応）でコードを書くと、右側にリアルタイムで類似コードをサジェスト

## クイックスタート

### 1. データベースとインデックスの構築

```bash
julia --project=. scripts/build_db.jl
```

`data/codezukan.sqlite` と `data/codezukan_index.jls` が生成されます。

### 2. WebUI の起動（Monaco Editor + 右側サジェスト）

```bash
julia --project=. scripts/serve.jl 8080
```

ブラウザで `http://127.0.0.1:8080` を開きます。

### 3. Julia REPL から使う

```julia
using CodeZukan

engine = load_engine()

# 自然言語クエリ
for r in suggest(engine, "構造体のサンプルコードを出して"; topk = 5)
    display(r)
end

# コード類似検索
code = """
struct Point2D{T<:Real}
    x::T
    y::T
end
"""
for r in suggest(engine, code; topk = 5)
    display(r)
end

# REPL から非同期で WebUI 起動
server = serve(engine; port = 8080, async = true)
# close(server)
```

## テスト

```bash
julia --project=. -e 'using Pkg; Pkg.test()'
```
