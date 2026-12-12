#!/usr/bin/env julia
using CodeZukan

data_dir = length(ARGS) >= 1 ? ARGS[1] : default_data_dir()
engine = build_database(data_dir)

println("\n=== CodeZukan Database Summary ===")
println("Total definitions : ", engine.stats["total"])
println("By kind           :")
for (k, v) in sort(collect(engine.stats["by_kind"]); by = x -> -x.second)
    println("  ", rpad(k, 16), ": ", v)
end
println("Top 15 packages   :")
for (pkg, cnt) in first(engine.stats["by_package"], min(15, length(engine.stats["by_package"])))
    println("  ", rpad(pkg, 20), ": ", cnt)
end
close(engine)
