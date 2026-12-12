#!/usr/bin/env julia
using CodeZukan

port = length(ARGS) >= 1 ? parse(Int, ARGS[1]) : 8080
host = length(ARGS) >= 2 ? ARGS[2] : "127.0.0.1"
data_dir = length(ARGS) >= 3 ? ARGS[3] : default_data_dir()

serve(; data_dir = data_dir, host = host, port = port, open_browser = false)
