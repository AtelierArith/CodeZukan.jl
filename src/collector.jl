"""
Collector and JuliaSyntax-based CST extractor for Julia Base and standard libraries.
"""

using JuliaSyntax

default_base_dir() = abspath(Sys.BINDIR, "..", "share", "julia", "base")
default_stdlib_dir() = Sys.STDLIB

const SKIP_DIRS = Set(["test", "tests", "docs", "doc", "bench", "benchmarks", "ext", ".git"])

"""
    collect_source_files(; include_base=true, include_stdlib=true,
                           base_dir=default_base_dir(), stdlib_dir=default_stdlib_dir())

Returns a vector of `(filepath, package_name, relpath)` tuples for all Julia source files
in Base and/or stdlib.
"""
function collect_source_files(;
    include_base::Bool = true,
    include_stdlib::Bool = true,
    base_dir::AbstractString = default_base_dir(),
    stdlib_dir::AbstractString = default_stdlib_dir(),
)
    files = Tuple{String, String, String}[]

    if include_base && isdir(base_dir)
        for (root, dirs, fnames) in walkdir(base_dir)
            filter!(d -> !(lowercase(d) in SKIP_DIRS), dirs)
            sort!(dirs)
            for fname in sort(fnames)
                endswith(fname, ".jl") || continue
                full = joinpath(root, fname)
                rel = "base/" * replace(relpath(full, base_dir), "\\" => "/")
                push!(files, (full, "Base", rel))
            end
        end
    end

    if include_stdlib && isdir(stdlib_dir)
        for entry in sort(readdir(stdlib_dir))
            pkg_root = joinpath(stdlib_dir, entry)
            isdir(pkg_root) || continue
            # Strip optional version suffix if any (e.g., "Pkg" or "Dates")
            pkg_name = entry
            src_root = isdir(joinpath(pkg_root, "src")) ? joinpath(pkg_root, "src") : pkg_root
            for (root, dirs, fnames) in walkdir(src_root)
                filter!(d -> !(lowercase(d) in SKIP_DIRS), dirs)
                sort!(dirs)
                for fname in sort(fnames)
                    endswith(fname, ".jl") || continue
                    full = joinpath(root, fname)
                    rel = "stdlib/" * pkg_name * "/" * replace(relpath(full, pkg_root), "\\" => "/")
                    push!(files, (full, pkg_name, rel))
                end
            end
        end
    end

    return files
end

function _node_children(node::JuliaSyntax.SyntaxNode)
    cs = JuliaSyntax.children(node)
    return isnothing(cs) ? JuliaSyntax.SyntaxNode[] : collect(cs)
end

function _clean_docstring(node::JuliaSyntax.SyntaxNode)::String
    raw = strip(String(JuliaSyntax.sourcetext(node)))
    if startswith(raw, "\"\"\"") && endswith(raw, "\"\"\"") && length(raw) >= 6
        raw = raw[4:prevind(raw, lastindex(raw), 3)]
    elseif startswith(raw, "\"") && endswith(raw, "\"") && length(raw) >= 2
        raw = raw[2:prevind(raw, lastindex(raw), 1)]
    end
    return strip(raw)
end

function _extract_identifier(node::JuliaSyntax.SyntaxNode)::String
    k = JuliaSyntax.kind(node)
    cs = _node_children(node)
    if k == JuliaSyntax.K"Identifier" || k == JuliaSyntax.K"MacroName" || (JuliaSyntax.is_operator(k) && isempty(cs))
        return strip(String(JuliaSyntax.sourcetext(node)))
    end
    isempty(cs) && return strip(String(JuliaSyntax.sourcetext(node)))

    if k == JuliaSyntax.K"where" || k == JuliaSyntax.K"<:" || k == JuliaSyntax.K"::" ||
       k == JuliaSyntax.K"curly" || k == JuliaSyntax.K"call" || k == JuliaSyntax.K"="
        return _extract_identifier(cs[1])
    elseif k == JuliaSyntax.K"."
        # Qualified name like Base.push! or LinearAlgebra.mul!
        parts = [_extract_identifier(c) for c in cs]
        return join(filter(!isempty, parts), ".")
    elseif k == JuliaSyntax.K"quote" || k == JuliaSyntax.K"inert"
        return _extract_identifier(cs[1])
    elseif k == JuliaSyntax.K"parens"
        return _extract_identifier(cs[1])
    end

    return strip(String(JuliaSyntax.sourcetext(node)))
end

function _extract_function_name(fn_node::JuliaSyntax.SyntaxNode)::String
    cs = _node_children(fn_node)
    isempty(cs) && return ""
    sig = cs[1]
    sk = JuliaSyntax.kind(sig)
    # Anonymous function `function (x) ... end` has K"tuple" as signature
    if sk == JuliaSyntax.K"tuple" || sk == JuliaSyntax.K"block"
        return ""
    end
    name = _extract_identifier(sig)
    # Handle callable struct definitions like `(f::MyType)(x) = ...`
    if occursin("::", name) || occursin('(', name) || length(name) > 80
        m = match(r"[A-Za-z_!][A-Za-z0-9_!.!]*", name)
        return isnothing(m) ? "" : m.match
    end
    return name
end

function _extract_type_name(type_node::JuliaSyntax.SyntaxNode)::String
    cs = _node_children(type_node)
    isempty(cs) && return ""
    return _extract_identifier(cs[1])
end

function _extract_macro_name(macro_node::JuliaSyntax.SyntaxNode)::String
    cs = _node_children(macro_node)
    isempty(cs) && return ""
    raw = _extract_identifier(cs[1])
    isempty(raw) && return ""
    return startswith(raw, "@") ? raw : "@" * raw
end

function _extract_const_name(const_node::JuliaSyntax.SyntaxNode)::String
    cs = _node_children(const_node)
    isempty(cs) && return ""
    return _extract_identifier(cs[1])
end

function _extract_signature(source::AbstractString)::String
    first_line = strip(first(split(source, '\n')))
    if length(first_line) > 160
        return first(first_line, 157) * "..."
    end
    return String(first_line)
end

const DEFINITION_KINDS = Set([
    JuliaSyntax.K"function",
    JuliaSyntax.K"struct",
    JuliaSyntax.K"abstract",
    JuliaSyntax.K"primitive",
    JuliaSyntax.K"macro",
    JuliaSyntax.K"const",
])

function _push_definition!(
    out::Vector{CodeItem},
    def_node::JuliaSyntax.SyntaxNode,
    source_node::JuliaSyntax.SyntaxNode,
    package_name::String,
    module_path::String,
    relpath_str::String,
    docstring::String,
)
    dk = JuliaSyntax.kind(def_node)
    kind_sym = :unknown
    name = ""

    if dk == JuliaSyntax.K"function"
        name = _extract_function_name(def_node)
        kind_sym = :function
    elseif dk == JuliaSyntax.K"struct"
        name = _extract_type_name(def_node)
        is_mut = JuliaSyntax.has_flags(def_node, JuliaSyntax.MUTABLE_FLAG)
        kind_sym = is_mut ? :mutable_struct : :struct
    elseif dk == JuliaSyntax.K"abstract"
        name = _extract_type_name(def_node)
        kind_sym = :abstract_type
    elseif dk == JuliaSyntax.K"primitive"
        name = _extract_type_name(def_node)
        kind_sym = :primitive_type
    elseif dk == JuliaSyntax.K"macro"
        name = _extract_macro_name(def_node)
        kind_sym = :macro
    elseif dk == JuliaSyntax.K"const"
        name = _extract_const_name(def_node)
        kind_sym = :const
    else
        return
    end

    name = strip(name)
    isempty(name) && return
    # Skip malformed/noise names
    length(name) > 100 && return
    occursin('\n', name) && return

    src_text = String(JuliaSyntax.sourcetext(source_node))
    isempty(strip(src_text)) && return

    start_line, _ = JuliaSyntax.source_location(source_node)
    end_line, _ = JuliaSyntax.source_location(source_node.source, JuliaSyntax.last_byte(source_node))
    loc = max(1, end_line - start_line + 1)
    sig = _extract_signature(src_text)

    push!(
        out,
        CodeItem(
            0, # assigned globally later
            kind_sym,
            name,
            package_name,
            module_path,
            relpath_str,
            start_line,
            end_line,
            loc,
            sig,
            docstring,
            src_text,
            false, # resolved after collecting package exports
        )
    )
end

function _walk_syntax!(
    out::Vector{CodeItem},
    exports::Set{String},
    node::JuliaSyntax.SyntaxNode,
    package_name::String,
    module_path::String,
    relpath_str::String;
    pending_doc::String = "",
)
    k = JuliaSyntax.kind(node)
    cs = _node_children(node)

    if k == JuliaSyntax.K"export" || k == JuliaSyntax.K"public"
        for c in cs
            ck = JuliaSyntax.kind(c)
            if ck == JuliaSyntax.K"MacroName"
                sym = strip(String(JuliaSyntax.sourcetext(c)))
                push!(exports, startswith(sym, "@") ? sym : "@" * sym)
            else
                sym = _extract_identifier(c)
                !isempty(sym) && push!(exports, sym)
            end
        end
        return
    end

    if k == JuliaSyntax.K"doc" && length(cs) >= 2
        doc_str = _clean_docstring(cs[1])
        _walk_syntax!(out, exports, cs[2], package_name, module_path, relpath_str; pending_doc = doc_str)
        return
    end

    if k == JuliaSyntax.K"module" || k == JuliaSyntax.K"baremodule"
        submod = length(cs) >= 1 ? _extract_identifier(cs[1]) : ""
        next_mod = isempty(submod) ? module_path :
                   (submod == package_name ? package_name : module_path * "." * submod)
        for c in cs[2:end]
            _walk_syntax!(out, exports, c, package_name, next_mod, relpath_str)
        end
        return
    end

    if k in DEFINITION_KINDS
        _push_definition!(out, node, node, package_name, module_path, relpath_str, pending_doc)
        return
    end

    # Handle decorated definitions such as `@inline function f(x) ... end` or `@propagate_inbounds ...`
    if k == JuliaSyntax.K"macrocall" && length(cs) >= 2
        last_c = cs[end]
        if JuliaSyntax.kind(last_c) in DEFINITION_KINDS
            _push_definition!(out, last_c, node, package_name, module_path, relpath_str, pending_doc)
            return
        elseif JuliaSyntax.kind(last_c) == JuliaSyntax.K"macrocall"
            # Nested decorators like `@inline @propagate_inbounds function ...`
            inner = last_c
            while JuliaSyntax.kind(inner) == JuliaSyntax.K"macrocall"
                ics = _node_children(inner)
                isempty(ics) && break
                inner = ics[end]
            end
            if JuliaSyntax.kind(inner) in DEFINITION_KINDS
                _push_definition!(out, inner, node, package_name, module_path, relpath_str, pending_doc)
                return
            end
        end
    end

    # Descend into container blocks only (avoid pulling local closures out of function bodies)
    if k == JuliaSyntax.K"toplevel" || k == JuliaSyntax.K"block" ||
       k == JuliaSyntax.K"if" || k == JuliaSyntax.K"elseif" || k == JuliaSyntax.K"else" ||
       k == JuliaSyntax.K"let"
        for c in cs
            _walk_syntax!(out, exports, c, package_name, module_path, relpath_str)
        end
    end
end

"""
    parse_file_items(filepath, package_name, relpath_str) -> (Vector{CodeItem}, Set{String})

Parses a single `.jl` file and returns extracted definitions and exported symbol names.
"""
function parse_file_items(
    filepath::AbstractString,
    package_name::AbstractString,
    relpath_str::AbstractString,
)
    items = CodeItem[]
    exports = Set{String}()
    text = try
        read(filepath, String)
    catch
        return items, exports
    end

    tree = try
        JuliaSyntax.parseall(JuliaSyntax.SyntaxNode, text; ignore_errors = true)
    catch
        return items, exports
    end

    _walk_syntax!(items, exports, tree, String(package_name), String(package_name), String(relpath_str))
    return items, exports
end

"""
    collect_code_items(; include_base=true, include_stdlib=true,
                         base_dir=default_base_dir(), stdlib_dir=default_stdlib_dir()) -> Vector{CodeItem}

Collects and parses all definitions across Julia Base and standard libraries,
resolving package-level `export`/`public` visibility and assigning sequential IDs.
"""
function collect_code_items(;
    include_base::Bool = true,
    include_stdlib::Bool = true,
    base_dir::AbstractString = default_base_dir(),
    stdlib_dir::AbstractString = default_stdlib_dir(),
)::Vector{CodeItem}
    files = collect_source_files(; include_base, include_stdlib, base_dir, stdlib_dir)
    raw_items = CodeItem[]
    exports_by_pkg = Dict{String, Set{String}}()

    for (fullpath, pkg, rel) in files
        file_items, file_exports = parse_file_items(fullpath, pkg, rel)
        append!(raw_items, file_items)
        pkg_set = get!(exports_by_pkg, pkg) do
            Set{String}()
        end
        union!(pkg_set, file_exports)
    end

    final_items = Vector{CodeItem}(undef, length(raw_items))
    for (idx, it) in enumerate(raw_items)
        pkg_exports = get(exports_by_pkg, it.package, Set{String}())
        # Check exact name or unqualified tail (e.g., Base.push! -> push!)
        short_name = occursin('.', it.name) ? last(split(it.name, '.')) : it.name
        exported = (it.name in pkg_exports) || (short_name in pkg_exports)
        final_items[idx] = CodeItem(
            idx,
            it.kind,
            it.name,
            it.package,
            it.module_path,
            it.filepath,
            it.line_start,
            it.line_end,
            it.loc,
            it.signature,
            it.docstring,
            it.source,
            exported,
        )
    end

    return final_items
end
