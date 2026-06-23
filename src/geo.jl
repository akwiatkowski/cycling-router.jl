# Geographic primitives — WGS84 (EPSG:4326), latitude/longitude in degrees.
#
# Deliberately tiny: just enough to describe *where* a region is. Mirrors the extractor's
# `Coord(lat, lon)` convention (geographic order, not GeoJSON's [lon, lat]). All validation
# lives in the inner constructors, so an existing value is always in-range by construction.

import Unicode

"""
    Coord(lat, lon)

A WGS84 geographic coordinate in degrees. `lat ∈ [-90, 90]`, `lon ∈ [-180, 180]`.
Stored lat/lon first to match the extractor and human "lat, lon" intuition.
"""
struct Coord
    lat::Float64
    lon::Float64
    function Coord(lat::Real, lon::Real)
        -90 <= lat <= 90 || throw(ArgumentError("latitude $lat out of range [-90, 90]"))
        -180 <= lon <= 180 || throw(ArgumentError("longitude $lon out of range [-180, 180]"))
        return new(Float64(lat), Float64(lon))
    end
end

"""
    BBox(min_lat, min_lon, max_lat, max_lon)

Axis-aligned bounding box in WGS84 degrees. Requires `min < max` on both axes and that all
four corners are valid coordinates (the `Coord` calls below enforce the range check).
"""
struct BBox
    min_lat::Float64
    min_lon::Float64
    max_lat::Float64
    max_lon::Float64
    function BBox(min_lat::Real, min_lon::Real, max_lat::Real, max_lon::Real)
        # Corner construction range-checks lat/lon; reuse it rather than repeat the bounds.
        Coord(min_lat, min_lon)
        Coord(max_lat, max_lon)
        min_lat < max_lat || throw(ArgumentError("min_lat ($min_lat) must be < max_lat ($max_lat)"))
        min_lon < max_lon || throw(ArgumentError("min_lon ($min_lon) must be < max_lon ($max_lon)"))
        return new(Float64(min_lat), Float64(min_lon), Float64(max_lat), Float64(max_lon))
    end
end

"True if coordinate `c` lies within bounding box `b` (inclusive on all edges)."
contains(b::BBox, c::Coord) =
    (b.min_lat <= c.lat <= b.max_lat) && (b.min_lon <= c.lon <= b.max_lon)

"""
    Region(name, bbox)

A named extraction region: a human handle plus the bounding box that defines its extent.
The region is the unit of work for the build tool — one task builds one region's artifacts.
"""
struct Region
    name::String
    bbox::BBox
end

"""
    slug(r::Region) -> String

Filesystem-safe identifier derived from the region name. Steps: lowercase → transliterate
accented Latin letters to ASCII → collapse runs of non-alphanumeric characters to a single
`-` → trim. So `"Łódź region" → "lodz-region"`, `"Małopolska" → "malopolska"`. Used as a
directory name in the artifact store. Throws if the name has no usable content.

Transliteration uses Unicode NFD normalization with `stripmark=true`, which removes combining
diacritics (ó→o, ą→a, ż→z, …). The Polish `ł`/`Ł` is a *precomposed* letter with no canonical
decomposition, so `stripmark` leaves it untouched — it's mapped to `l` explicitly.
"""
function slug(r::Region)
    s = lowercase(strip(r.name))
    s = Unicode.normalize(s; stripmark = true)   # drop combining diacritics → ASCII base letters
    s = replace(s, 'ł' => 'l')                   # ł has no decomposition; handle it by hand
    s = replace(s, r"[^a-z0-9]+" => "-")         # everything else → separator
    s = strip(s, '-')
    isempty(s) && throw(ArgumentError("region name $(repr(r.name)) produces an empty slug"))
    return s
end
