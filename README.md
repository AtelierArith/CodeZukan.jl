# CodeZukan.jl

CodeZukan.jl は、実行中の Julia に付属する Base と標準ライブラリの実装を検索するツールです。
書きかけのコード、識別子、日本語や英語のキーワードから、定義の場所、使用例、ソースコードを調べられます。
検索はローカルで行い、LLM は使いません。

## クイックスタート

リポジトリのルートで依存パッケージをインストールし、Julia REPL を起動します。

```bash
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=.
```

REPL で次の2行を実行します。

```julia
using CodeZukan
serve()
```

初回はデータベースと検索インデックスを自動で構築します。
サーバーの準備ができると、既定のブラウザでアプリが開きます。
自動で開かない場合は、REPL に表示された URL を開いてください。

## Web アプリの使い方

起動すると、左に空のエディタ、右に使い方のガイドが表示されます。
検索を始めると、右側が結果の一覧に切り替わります。
以下の画面は Julia 1.13.5 で撮影したものです。
件数や行番号は Julia のバージョンによって変わります。

![起動直後の画面。左に空の Julia エディタ、右に使い方のガイドがある](./assets/start.png)

### 1. マクロの使い方と実装を見比べる

左のエディタに `@show` と入力します。
**Live Suggest** がオンのときは、入力するたびに検索結果が更新されます。
先頭のカードで、名前の下にあるファイル名と行番号を確認してください。

![左に @show と入力すると、右の先頭に Base のマクロ定義と使用例が表示される](./assets/lookup-show.png)

この例では、説明文の **Examples** に `@show 1+2` の実行例があり、その下に `macro show(exs...)` で始まる実装があります。
説明文と実装はそれぞれスクロールできます。
長い実装は **Expand full code** で展開できます。

自分のコードと似た実装を探すには、左のエディタにコードを貼り付けます。
入力途中で結果を更新したくない場合は **Live Suggest** をオフにし、書き終えてから **エディタのコードで類似検索 →** を押します。

### 2. 関数名が分からないときは日本語で探す

配列から重複する ID を取り除く関数を探してみます。

1. 左のエディタを次のコードに置き換えます。
2. コメントのうち「配列の重複を取り除く」だけを選択します。
3. **Search Selection** を押します。

```julia
# 配列の重複を取り除く
ids = [3, 1, 3, 2, 1]
```

![コメントの日本語を選択して検索すると、右側に unique と unique! が並ぶ](./assets/search-unique.png)

元の配列を残す場合は `unique(ids)`、元の配列を直接変更する場合は `unique!(ids)` を使います。
実行結果は Julia REPL で確認できます。
Web アプリのエディタはコードの編集と検索に使います。

```julia
julia> ids = [3, 1, 3, 2, 1];

julia> unique(ids)
3-element Vector{Int64}:
 3
 1
 2
```

**Search Selection** では、識別子や日本語の言い回しも検索できます。

| 選択する文字列 | 探せる定義 |
| --- | --- |
| `show` | 関数 `show` |
| `@show` または `macro show` | マクロ `@show` |
| 配列を並べ替える | `sort` |
| 配列をその場で並べ替える | `sort!` |
| 最大値の位置 | `argmax` |
| 行列の固有値 | `eigvals`、`eigen` |

日本語検索では、[辞書](./src/query.jl)に登録した言い回しを Julia の識別子や英語の検索語に変換します。
複数の操作が含まれる場合は辞書で最初に一致した操作を優先するため、目的の関数が見つからないときは操作を一つずつ検索してください。

### 3. マクロを一覧から選んで読み込む

1. **Live Suggest** をオンにし、左のエディタを空にします。
2. 右上の **Kind** で `macro` を選びます。**Package** は `All`、**Exported only** はオフにしておきます。
3. 一覧を残したまま実装を読むために、**Live Suggest** をオフにします。
4. `@inbounds` のカードで **Replace Editor** を押します。左のエディタの全文がマクロの定義に置き換わります。

![右にマクロ一覧を残し、左のエディタに @inbounds の定義を読み込んだ状態](./assets/browse-macros.png)

一覧は1ページに最大12件です。
右下のページ番号や **前へ**、**次へ** で移動できます。
**Package** でパッケージを選ぶと、その中の定義に絞り込めます。
**Exported only** をオンにすると、エクスポートされた名前だけを表示します。

| カードの操作 | 動作 |
| --- | --- |
| **Copy** | 実装の全文をクリップボードにコピーする |
| **Insert → Editor** | カーソル位置に挿入する。選択範囲があればその部分を置き換える |
| **Replace Editor** | エディタの全文を置き換える |

使い方のガイドに戻るには、**Kind** と **Package** を `All` に戻し、**Exported only** をオフにします。
左のエディタを空にして **エディタのコードで類似検索 →** を押します。

### 4. Tab キーで記号を入力する

左のエディタで Julia REPL と同じ記号名を入力し、直後に **Tab** キーを押します。

| 入力 | 変換結果 |
| --- | --- |
| `\sqrt` | √ |
| `\alpha` | α |
| `x\^2` | x² |
| `x\_1` | x₁ |

## 起動オプション

`serve()` は既定でポート 8080 を使い、使用中の場合は空きポートを選びます。
`serve(port=9000)` のように指定した場合は、そのポートだけを使います。
ブラウザを開かずに起動するには `serve(open_browser=false)` を使います。

サーバーの起動後も REPL を使う場合は、非同期で起動します。

```julia
using CodeZukan
server = serve(async=true)

# 使い終わったら停止する
close(server)
```

## Julia から検索する

データベースを構築した後は、`load_engine()` で検索エンジンを読み込めます。
`suggest` は上位の検索結果を返し、各結果の `item.source` から実装の全文を取得できます。

```julia
using CodeZukan

engine = load_engine()
try
    for result in suggest(engine, "配列の重複を取り除く"; topk=3)
        item = result.item
        println(item.name, "  ", item.filepath, ":", item.line_start)
    end

    code = "struct Point2D{T<:Real}\n    x::T\n    y::T\nend"
    best = first(suggest(engine, code; topk=1))
    println(best.item.source)
finally
    close(engine)
end
```

## 検索の仕組み

JuliaSyntax.jl で Julia のソースを解析し、関数、構造体、マクロ、抽象型、プリミティブ型、定数の定義を収集します。
コードの類似検索では、トークン、構文木、説明文から作った3種類の TF-IDF ベクトルを比較します。

種類別の一覧では、収録コードでの使用頻度と、説明の有無や実装の長さから順位を決めます。
「754件の定義で使用」は、同じ名前がほかの754件の定義に登場したという意味です。
同じ定義内の繰り返しは1件とし、関数は呼び出しの形で数えます。
パッケージをまたいで同名のメソッドをまとめますが、`@show` と `show` は別々に数えます。

## スクリプトからの起動とテスト

データベースを作り直すには、リポジトリのルートで次のコマンドを実行します。

```bash
julia --project=. scripts/build_db.jl
```

ソースとメタデータは `data/codezukan.sqlite` に、検索インデックスは `data/codezukan_index.jls` に保存されます。
Julia のバージョンを切り替えた場合は、REPL から `serve(rebuild=true)` で再構築して起動することもできます。

スクリプトから起動する場合は、次のコマンドを実行し、ブラウザで `http://127.0.0.1:8080` を開きます。

```bash
julia --project=. scripts/serve.jl 8080
```

テストは次のコマンドで実行します。

```bash
julia --project=. -e 'using Pkg; Pkg.test()'
```
