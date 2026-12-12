"""
Lightweight HTTP API and static WebUI server for CodeZukan.jl (Monaco Editor + live suggestions).
"""

using HTTP
using JSON3
import REPL

const WEB_DIR = abspath(joinpath(@__DIR__, "..", "web"))

function _json_response(data; status::Int = 200)
    return HTTP.Response(
        status,
        [
            "Content-Type" => "application/json; charset=utf-8",
            "Access-Control-Allow-Origin" => "*",
            "Access-Control-Allow-Methods" => "GET, POST, OPTIONS",
            "Access-Control-Allow-Headers" => "Content-Type",
        ],
        JSON3.write(data),
    )
end

function _result_to_dict(r::SearchResult, engine::CodeSearchEngine)
    it = r.item
    return Dict{String, Any}(
        "id" => it.id,
        "kind" => String(it.kind),
        "name" => it.name,
        "package" => it.package,
        "module_path" => it.module_path,
        "filepath" => it.filepath,
        "line_start" => it.line_start,
        "line_end" => it.line_end,
        "loc" => it.loc,
        "signature" => it.signature,
        "docstring" => it.docstring,
        "source" => it.source,
        "is_exported" => it.is_exported,
        "score" => round(r.score; digits = 4),
        "token_score" => round(r.token_score; digits = 4),
        "ast_score" => round(r.ast_score; digits = 4),
        "doc_score" => round(r.doc_score; digits = 4),
        "sample_bonus" => round(r.sample_bonus; digits = 4),
        "reference_count" => engine.references[_short_name(it.name)],
    )
end

function _make_router(engine::CodeSearchEngine)
    index_html_path = joinpath(WEB_DIR, "index.html")
    symbols = merge(REPL.REPLCompletions.latex_symbols, REPL.REPLCompletions.emoji_symbols)

    return function (req::HTTP.Request)
        if req.method == "OPTIONS"
            return HTTP.Response(
                204,
                [
                    "Access-Control-Allow-Origin" => "*",
                    "Access-Control-Allow-Methods" => "GET, POST, OPTIONS",
                    "Access-Control-Allow-Headers" => "Content-Type",
                ],
                "",
            )
        end

        uri = HTTP.URI(req.target)
        path = uri.path

        if req.method == "GET" && (path == "/" || path == "/index.html")
            if !isfile(index_html_path)
                return HTTP.Response(404, ["Content-Type" => "text/plain"], "web/index.html not found")
            end
            return HTTP.Response(
                200,
                ["Content-Type" => "text/html; charset=utf-8"],
                read(index_html_path, String),
            )
        end

        if req.method == "GET" && path == "/api/unicode"
            return _json_response(symbols)
        end

        if req.method == "GET" && path == "/api/stats"
            pkgs = [Dict("name" => p.first, "count" => p.second) for p in engine.stats["by_package"]]
            payload = Dict{String, Any}(
                "total" => engine.stats["total"],
                "by_kind" => engine.stats["by_kind"],
                "packages" => pkgs,
                "metadata" => engine.stats["metadata"],
                "vocab" => Dict(
                    "token" => length(engine.index.token_view.vocab),
                    "ast" => length(engine.index.ast_view.vocab),
                    "doc" => length(engine.index.doc_view.vocab),
                ),
            )
            return _json_response(payload)
        end

        if req.method == "POST" && path == "/api/search"
            body_str = String(req.body)
            payload = try
                JSON3.read(body_str)
            catch err
                return _json_response(Dict("error" => "Invalid JSON: $(err)"); status = 400)
            end

            payload isa JSON3.Object || return _json_response(Dict("error" => "Expected a JSON object"); status = 400)
            for key in (:query, :mode, :kind, :package)
                value = get(payload, key, "")
                isnothing(value) && key in (:kind, :package, :mode) && continue
                value isa AbstractString || return _json_response(Dict("error" => "$key must be a string"); status = 400)
            end
            query = get(payload, :query, "")
            topk = get(payload, :topk, 12)
            if !(topk isa Integer) || topk isa Bool
                return _json_response(Dict("error" => "topk must be an integer"); status = 400)
            end
            topk = Int(clamp(topk, 1, 50))
            page = get(payload, :page, 1)
            if !(page isa Integer) || page isa Bool || !(1 <= page <= typemax(Int))
                return _json_response(Dict("error" => "page must be a positive integer"); status = 400)
            end
            kind = get(payload, :kind, nothing)
            pkg = get(payload, :package, nothing)
            exported_only = get(payload, :exported_only, false)
            exported_only isa Bool || return _json_response(Dict("error" => "exported_only must be boolean"); status = 400)

            mode_raw = haskey(payload, :mode) && !isnothing(payload[:mode]) ? lowercase(String(payload[:mode])) : "auto"
            force_mode = if mode_raw == "code"
                :code
            elseif mode_raw == "text"
                :text
            else
                nothing
            end

            t0 = time_ns()
            results, pq, total, current_page = _search_page(
                engine,
                query,
                Int(page);
                topk = topk,
                kind = kind,
                package = pkg,
                mode = force_mode,
                exported_only = exported_only,
            )
            elapsed_ms = (time_ns() - t0) / 1e6

            return _json_response(
                Dict{String, Any}(
                    "elapsed_ms" => round(elapsed_ms; digits = 2),
                    "total" => total,
                    "page" => current_page,
                    "page_size" => topk,
                    "pages" => cld(total, topk),
                    "parsed_query" => Dict{String, Any}(
                        "mode" => String(pq.mode),
                        "kinds" => [String(k) for k in pq.kinds],
                        "packages" => pq.packages,
                        "expanded_terms" => pq.expanded_terms,
                        "sample_intent" => pq.sample_intent,
                    ),
                    "results" => [_result_to_dict(r, engine) for r in results],
                )
            )
        end

        if req.method == "GET" && startswith(path, "/api/item/")
            id_str = replace(path, "/api/item/" => "")
            id = tryparse(Int, id_str)
            if isnothing(id) || id < 1 || id > length(engine.items)
                return _json_response(Dict("error" => "Item not found"); status = 404)
            end
            it = engine.items[id]
            return _json_response(
                Dict{String, Any}(
                    "id" => it.id,
                    "kind" => String(it.kind),
                    "name" => it.name,
                    "package" => it.package,
                    "module_path" => it.module_path,
                    "filepath" => it.filepath,
                    "line_start" => it.line_start,
                    "line_end" => it.line_end,
                    "loc" => it.loc,
                    "signature" => it.signature,
                    "docstring" => it.docstring,
                    "source" => it.source,
                    "is_exported" => it.is_exported,
                )
            )
        end

        return _json_response(Dict("error" => "Not found"); status = 404)
    end
end

function _open_browser(url)
    cmd = if Sys.isapple()
        `open $url`
    elseif Sys.iswindows()
        `rundll32.exe url.dll,FileProtocolHandler $url`
    else
        `xdg-open $url`
    end
    try
        run(cmd)
    catch err
        err isa InterruptException && rethrow()
        @warn "Could not launch the browser. Open the URL manually." url exception = err
    end
end

"""
    serve(engine::CodeSearchEngine; host="127.0.0.1", port=8080, async=false, open_browser=false)

Starts the CodeZukan WebUI server (Monaco Editor + live suggestion panel).
When `async=true`, returns the `HTTP.Server` handle so it can be closed with `close(server)`.
"""
function serve(
    engine::CodeSearchEngine;
    host::AbstractString = "127.0.0.1",
    port::Union{Int, Nothing} = 8080,
    async::Bool = false,
    open_browser::Bool = false,
)
    handler = _make_router(engine)
    server = try
        HTTP.serve!(handler, host, something(port, 8080); verbose = false)
    catch err
        isnothing(port) && err isa HTTP.AddressInUseError || rethrow()
        HTTP.serve!(handler, host, 0; verbose = false)
    end
    try
        address = host == "0.0.0.0" ? "127.0.0.1" : host == "::" ? "::1" : host
        authority = occursin(':', address) && !startswith(address, "[") ? "[$address]" : address
        url = "http://$authority:$(HTTP.port(server))"
        @info "CodeZukan WebUI ready" url items = length(engine.items)
        open_browser && _open_browser(url)
        async && return server
        wait(server)
    catch
        close(server)
        rethrow()
    end
    close(server)
    return server
end

"""
    serve(; data_dir=default_data_dir(), host="127.0.0.1", port=nothing,
          async=false, rebuild=false, open_browser=true)

Loads (or builds if absent) the database in `data_dir` and launches the WebUI server.
Opens the default browser unless `open_browser=false`. With no port specified,
tries 8080 first and uses a free port if it is busy.
"""
function serve(;
    data_dir::AbstractString = default_data_dir(),
    host::AbstractString = "127.0.0.1",
    port::Union{Int, Nothing} = nothing,
    async::Bool = false,
    rebuild::Bool = false,
    open_browser::Bool = true,
)
    db_path = joinpath(data_dir, "codezukan.sqlite")
    engine = (rebuild || !isfile(db_path)) ? build_database(data_dir) : load_engine(data_dir)
    server = nothing
    try
        server = serve(engine; host, port, async, open_browser)
    finally
        if !async || isnothing(server)
            close(engine)
        end
    end
    if async
        errormonitor(@async try
            wait(server)
        finally
            close(engine)
        end)
    end
    return server
end
