"""
SQLite-backed storage for extracted Julia CodeItems and database metadata.
"""

using SQLite
const DBInterface = SQLite.DBInterface

struct SQLiteStore <: AbstractCodeStore
    path::String
    db::SQLite.DB
end

function SQLiteStore(path::AbstractString)
    mkpath(dirname(abspath(path)))
    db = SQLite.DB(path)
    store = SQLiteStore(abspath(path), db)
    init_schema!(store)
    return store
end

function init_schema!(store::SQLiteStore)
    DBInterface.execute(store.db, """
        CREATE TABLE IF NOT EXISTS metadata (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
    """)
    DBInterface.execute(store.db, """
        CREATE TABLE IF NOT EXISTS items (
            id INTEGER PRIMARY KEY,
            kind TEXT NOT NULL,
            name TEXT NOT NULL,
            package TEXT NOT NULL,
            module_path TEXT NOT NULL,
            filepath TEXT NOT NULL,
            line_start INTEGER NOT NULL,
            line_end INTEGER NOT NULL,
            loc INTEGER NOT NULL,
            signature TEXT NOT NULL,
            docstring TEXT NOT NULL,
            source TEXT NOT NULL,
            is_exported INTEGER NOT NULL
        );
    """)
    DBInterface.execute(store.db, "CREATE INDEX IF NOT EXISTS idx_items_kind ON items(kind);")
    DBInterface.execute(store.db, "CREATE INDEX IF NOT EXISTS idx_items_package ON items(package);")
    DBInterface.execute(store.db, "CREATE INDEX IF NOT EXISTS idx_items_name ON items(name);")
    DBInterface.execute(store.db, "CREATE INDEX IF NOT EXISTS idx_items_exported ON items(is_exported);")
    return store
end

function save_items!(
    store::SQLiteStore,
    items::Vector{CodeItem};
    metadata::Dict{String, String} = Dict{String, String}()
)
    SQLite.transaction(store.db) do
        DBInterface.execute(store.db, "DELETE FROM items;")
        DBInterface.execute(store.db, "DELETE FROM metadata;")

        stmt = DBInterface.prepare(
            store.db,
            """
            INSERT INTO items (
                id, kind, name, package, module_path, filepath,
                line_start, line_end, loc, signature, docstring, source, is_exported
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        )
        for item in items
            DBInterface.execute(
                stmt,
                (
                    item.id,
                    String(item.kind),
                    item.name,
                    item.package,
                    item.module_path,
                    item.filepath,
                    item.line_start,
                    item.line_end,
                    item.loc,
                    item.signature,
                    item.docstring,
                    item.source,
                    item.is_exported ? 1 : 0,
                )
            )
        end

        meta_stmt = DBInterface.prepare(
            store.db,
            "INSERT OR REPLACE INTO metadata (key, value) VALUES (?, ?)"
        )
        for (k, v) in metadata
            DBInterface.execute(meta_stmt, (k, v))
        end
    end
    return length(items)
end

function _row_to_item(row)::CodeItem
    return CodeItem(
        Int(row.id),
        Symbol(row.kind),
        String(row.name),
        String(row.package),
        String(row.module_path),
        String(row.filepath),
        Int(row.line_start),
        Int(row.line_end),
        Int(row.loc),
        String(row.signature),
        String(row.docstring),
        String(row.source),
        Int(row.is_exported) != 0,
    )
end

function load_all_items(store::SQLiteStore)::Vector{CodeItem}
    items = CodeItem[]
    cursor = DBInterface.execute(
        store.db,
        """
        SELECT id, kind, name, package, module_path, filepath,
               line_start, line_end, loc, signature, docstring, source, is_exported
        FROM items
        ORDER BY id ASC
        """
    )
    for row in cursor
        push!(items, _row_to_item(row))
    end
    return items
end

function get_item(store::SQLiteStore, id::Int)::Union{CodeItem, Nothing}
    cursor = DBInterface.execute(
        store.db,
        """
        SELECT id, kind, name, package, module_path, filepath,
               line_start, line_end, loc, signature, docstring, source, is_exported
        FROM items
        WHERE id = ?
        LIMIT 1
        """,
        (id,)
    )
    for row in cursor
        return _row_to_item(row)
    end
    return nothing
end

function load_metadata(store::SQLiteStore)::Dict{String, String}
    meta = Dict{String, String}()
    cursor = DBInterface.execute(store.db, "SELECT key, value FROM metadata")
    for row in cursor
        meta[String(row.key)] = String(row.value)
    end
    return meta
end

function db_stats(store::SQLiteStore)::Dict{String, Any}
    total = 0
    for row in DBInterface.execute(store.db, "SELECT COUNT(*) AS cnt FROM items")
        total = Int(row.cnt)
    end

    by_kind = Dict{String, Int}()
    for row in DBInterface.execute(
        store.db,
        "SELECT kind, COUNT(*) AS cnt FROM items GROUP BY kind ORDER BY cnt DESC"
    )
        by_kind[String(row.kind)] = Int(row.cnt)
    end

    by_package = Vector{Pair{String, Int}}()
    for row in DBInterface.execute(
        store.db,
        "SELECT package, COUNT(*) AS cnt FROM items GROUP BY package ORDER BY cnt DESC"
    )
        push!(by_package, String(row.package) => Int(row.cnt))
    end

    return Dict{String, Any}(
        "total" => total,
        "by_kind" => by_kind,
        "by_package" => by_package,
        "metadata" => load_metadata(store),
    )
end

Base.close(store::SQLiteStore) = SQLite.close(store.db)
