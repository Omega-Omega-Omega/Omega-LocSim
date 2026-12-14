#!/usr/bin/env python3
"""Compile a local Geofabrik .osm.pbf to the offline road tiles used by Omega.

The output database, including its metadata, is available under the ODbL 1.0.
See ROAD-DATA.md for attribution, reproduction and binary format.
"""
import argparse
import collections
import hashlib
import json
from pathlib import Path
import re
import struct
import zlib

import osmium

# The index is also used by OfflineRoadIndex.swift. Bump the format for changes.
MAGIC = b"OMROAD01"
HIGHWAYS = (
    "motorway", "motorway_link", "trunk", "trunk_link", "primary", "primary_link",
    "secondary", "secondary_link", "tertiary", "tertiary_link", "residential",
    "unclassified", "service", "living_street",
)
CELL = 1_000  # hundredths of a degree in E5 coordinates


def tile(x, y):
    return (y + 9000) * 36000 + x + 18000


def speed(raw):
    """Negative values encode mph. Zero is unknown, positive values are km/h."""
    match = re.fullmatch(r"(\d+)\s*(mph|km/h|kph|kmh)?", (raw or "").strip().lower())
    if not match:
        return 0
    value = int(match[1])
    if match[2] == "mph":
        return -value if value <= 134 else 0
    return value if value <= 216 else 0


def line_tiles(points):
    """Group consecutive edges by cell, retaining both ends across a boundary."""
    open_lines = {}
    for a, b in zip(points, points[1:]):
        west, east = sorted((a[0] // CELL, b[0] // CELL))
        south, north = sorted((a[1] // CELL, b[1] // CELL))
        # Arizona edge lengths are short. Reject a corrupt or date-line crossing
        # input before allocating a huge grid or overflowing local Int16 offsets.
        if east - west > 30 or north - south > 30:
            raise ValueError(f"Unsupported long edge {a} to {b}")
        active = {}
        for x in range(west, east + 1):
            for y in range(south, north + 1):
                group = open_lines.pop((x, y), [a])
                group.append(b)
                active[x, y] = group
        yield from open_lines.items()
        open_lines = active
    yield from open_lines.items()


def scan(path):
    records = collections.defaultdict(bytearray)
    signals = {}
    counts = collections.Counter()
    source = (osmium.FileProcessor(path, osmium.osm.NODE | osmium.osm.WAY)
              .with_locations()
              .with_filter(osmium.filter.TagFilter(*[("highway", h) for h in HIGHWAYS + ("traffic_signals",)])))
    for feature in source:
        tags = feature.tags
        highway = tags["highway"]
        if feature.is_node():
            if highway != "traffic_signals":
                continue
            # Keep only lights subsequently associated with a drivable way.
            direction = {"forward": 1, "backward": -1}.get(tags.get("traffic_signals:direction"), 0)
            signals[feature.id] = (round(feature.lon * 1e5), round(feature.lat * 1e5), direction)
            continue

        if highway not in HIGHWAYS or tags.get("area") == "yes":
            continue
        nodes = list(feature.nodes)
        if len(nodes) < 2 or not all(n.location.valid() for n in nodes):
            continue
        attached = [n.ref for n in nodes if n.ref in signals]
        forward = speed(tags.get("maxspeed:forward", tags.get("maxspeed")))
        backward = speed(tags.get("maxspeed:backward", tags.get("maxspeed")))
        if (highway == "service" and not (attached or forward or backward)
                and tags.get("service") in ("parking_aisle", "driveway", "drive-through")):
            continue
        oneway = tags.get("oneway")
        if oneway is None and (highway == "motorway" or tags.get("junction") == "roundabout"):
            oneway = "yes"
        direction = 1 if oneway in {"1", "true", "yes"} else -1 if oneway == "-1" else 0
        code = HIGHWAYS.index(highway) + 1
        coords = [(round(n.lon * 1e5), round(n.lat * 1e5)) for n in nodes]
        counts["ways"] += 1
        if forward or backward:
            counts["waysWithLimits"] += 1
        for identifier in attached:
            signal = signals[identifier]
            if len(signal) == 4:
                continue
            x, y, orientation = signal
            records[tile(x // CELL, y // CELL)] += struct.pack(
                "<BQbhh", 0, identifier, orientation, x % CELL, y % CELL
            )
            signals[identifier] = (*signal, True)
            counts["signals"] += 1
        for (x, y), line in line_tiles(coords):
            row = records[tile(x, y)]
            row += struct.pack("<BQbhhHH", code, feature.id, direction, forward, backward, len(line), len(attached))
            for xx, yy in line:
                row += struct.pack("<hh", xx - x * CELL, yy - y * CELL)
            for identifier in attached:
                row += struct.pack("<Q", identifier)
    return records, counts, source.header.get("osmosis_replication_timestamp")


def emit(records):
    header = bytearray(MAGIC + struct.pack("<I", len(records)))
    start = len(header) + (len(records) + 1) * 8
    payload = bytearray()
    for key, content in sorted(records.items()):
        header += struct.pack("<II", key, start + len(payload))
        # Foundation's .zlib expects an RFC 1951 stream without a zlib header.
        payload += zlib.compress(content, level=9, wbits=-15)
    header += struct.pack("<II", 0xffffffff, start + len(payload))
    return header + payload


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path, help="Arizona .osm.pbf from Geofabrik")
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[1] / "StikDebug/Resources/ArizonaRoads.omega")
    args = parser.parse_args()
    records, counts, stamp = scan(args.source)
    if counts["waysWithLimits"] < 1000 or counts["signals"] < 1000 or not stamp:
        raise ValueError("Incomplete source data. Check the input .osm.pbf before replacing the existing tiles.")
    data = emit(records)
    with args.source.open("rb") as pbf:
        source_hash = hashlib.file_digest(pbf, "sha256").hexdigest()
    metadata = {
        "database": "Arizona speed limits and traffic lights",
        "format": MAGIC.decode("ascii"),
        "attribution": "© OpenStreetMap contributors",
        "copyright": "https://www.openstreetmap.org/copyright",
        "license": "ODbL-1.0",
        "licenseURL": "https://opendatacommons.org/licenses/odbl/1-0/",
        "source": "https://download.geofabrik.de/north-america/us/arizona.html",
        "sourceTimestamp": stamp,
        "sourceSHA256": source_hash,
        "tiles": len(records),
        **counts,
        "databaseSHA256": hashlib.sha256(data).hexdigest(),
        "generator": "scripts/build-road-index.py",
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(data)
    json_text = json.dumps(metadata, indent=2, ensure_ascii=False) + "\n"
    args.output.with_suffix(".json").write_text(json_text, encoding="utf-8")
    print(json_text)
    print(f"{args.output}: {len(data):,} bytes")


if __name__ == "__main__":
    main()
