# OSM data model + OPL parser.
#
# We ingest OSM via osmium's OPL format (one object per line, space-separated columns, each
# column prefixed by a designator letter). OPL is line-oriented text — trivial and fast to
# parse — which is why we route through it instead of decoding PBF protobuf in Julia.
#
# OPL escaping (verified against real osmium output, not memory): "structural" characters
# (space, comma, '=', '%', control chars) inside tag keys/values are escaped as `%<hex>%` —
# percent, the Unicode code point in hex, percent. NON-structural UTF-8 (e.g. Polish `Ł`) is
# left literal. Example: `Ulica%20%Józefa%20%Łukaszewicza` → "Ulica Józefa Łukaszewicza".
# Because the separators themselves are escaped inside values, splitting tags on literal ','
# and the first literal '=' is safe.

"A routing-relevant OSM node: id + WGS84 coordinate. Tags on nodes are ignored here (POIs
belong to the scenic layer, a later phase)."
struct OSMNode
    id::Int64
    lon::Float64
    lat::Float64
end

"An OSM way: id, ordered node references (the polyline), and its tag dictionary."
struct OSMWay
    id::Int64
    refs::Vector{Int64}
    tags::Dict{String,String}
end

"Drop the 1-char designator prefix from an OPL column (`SubString`, non-allocating)."
@inline rest(col::AbstractString) = SubString(col, nextind(col, firstindex(col)))

"""
    opl_decode(s) -> String

Decode OPL `%<hex>%` escapes to their Unicode characters. Fast-paths strings with no `%`.
"""
function opl_decode(s::AbstractString)
    occursin('%', s) || return String(s)
    return replace(s, r"%([0-9A-Fa-f]+)%" => m -> string(Char(parse(UInt32, m[2:prevind(m, lastindex(m))]; base = 16))))
end

"""
    parse_tags(t) -> Dict{String,String}

Parse the body of a `T` column (everything after the leading `T`) into a tag dict. Splits on
literal commas (tag separators) and the first literal '=' per pair; both keys and values are
`opl_decode`d. Empty input → empty dict.
"""
function parse_tags(t::AbstractString)
    tags = Dict{String,String}()
    isempty(t) && return tags
    for pair in split(t, ',')
        isempty(pair) && continue
        eq = findfirst('=', pair)
        eq === nothing && continue                 # malformed pair without '=' → skip
        tags[opl_decode(pair[1:prevind(pair, eq)])] = opl_decode(pair[nextind(pair, eq):end])
    end
    return tags
end

"""
    parse_noderefs(s) -> Vector{Int64}

Parse the body of an `N` column (`n<id>,n<id>,…`) into node ids, dropping the per-ref `n`.
"""
function parse_noderefs(s::AbstractString)
    refs = Int64[]
    isempty(s) && return refs
    for r in split(s, ',')
        isempty(r) && continue
        push!(refs, parse(Int64, rest(r)))          # drop leading 'n'
    end
    return refs
end

"""
    parse_opl(io) -> (nodes, ways)

Parse an OPL stream into node and way vectors. Relations (`r`) are ignored for now (no turn
restrictions yet). Columns are split on spaces — safe because OPL escapes any literal spaces
inside values as `%20%`.
"""
function parse_opl(io::IO)
    nodes = OSMNode[]
    ways = OSMWay[]
    for line in eachline(io)
        isempty(line) && continue
        kind = line[1]
        cols = split(line, ' ')
        if kind == 'n'
            id = parse(Int64, rest(cols[1]))
            lon = lat = 0.0
            for j in 2:length(cols)
                col = cols[j]
                isempty(col) && continue
                d = col[1]
                d == 'x' ? (lon = parse(Float64, rest(col))) :
                d == 'y' && (lat = parse(Float64, rest(col)))
            end
            push!(nodes, OSMNode(id, lon, lat))
        elseif kind == 'w'
            id = parse(Int64, rest(cols[1]))
            refs = Int64[]
            tags = Dict{String,String}()
            for j in 2:length(cols)
                col = cols[j]
                isempty(col) && continue
                d = col[1]
                if d == 'T'
                    tags = parse_tags(rest(col))
                elseif d == 'N'
                    refs = parse_noderefs(rest(col))
                end
            end
            push!(ways, OSMWay(id, refs, tags))
        end
        # relations ('r') intentionally skipped for v1
    end
    return (nodes = nodes, ways = ways)
end
