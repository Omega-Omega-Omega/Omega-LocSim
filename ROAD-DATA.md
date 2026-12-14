# Road speeds and traffic lights

Omega first asks Apple MapKit for driving directions. As soon as the path is available, you can start playback. Speed limits and light locations load separately, including after you press **Go**.

- **On-device roads.** The app includes a December 13, 2026 Arizona snapshot from [Geofabrik](https://download.geofabrik.de/north-america/us/arizona.html). Matching it to an existing path needs no account or internet connection. Preparing a new MapKit route can still require the network.
- **Online lookup.** This is off by default. If enabled, Omega submits simplified coordinates for sections with less than 75% local road coverage to [Overpass](https://overpass-api.de/) or [Private.coffee](https://overpass.private.coffee/). These requests omit names, saved place titles, and stop durations. Coordinates can still identify a trip. Requests use an in-memory cache for up to one hour. Busy hosts are given a cooldown. Turning off online lookup rebuilds the plan with local data.
- **Speeds.** A numeric limit for your direction takes priority. When that is absent, the simulator estimates speed from the road class, then MapKit travel time. An unmatched stretch without either uses your chosen fallback. Constant speed overrides this profile. Arrive By may adjust simulated speed separately.
- **Lights.** The matcher checks signal nodes on the roads being traveled, filters by direction and groups nearby heads to estimate a single intersection. Each visit gets a stable probability draw. By default, 50% of visits are simulated as red, with 5–90 seconds added to the estimate per red. The colors are simulated. Green lights and lights skipped to meet an arrival target add no wait.

The road matcher covers the first 186 miles of a path. Online lookup checks the first 0.93 miles, then sections of about 3.73 miles. A section sent for lookup can include some covered points. The local Arizona data is a snapshot. Missing roads, incomplete tags, temporary restrictions, divided carriageways and differences between data providers can all affect results. Use this for simulation only.

## December 13 Mac measurements

The production route planner obtained four public sample paths from Apple MapKit. With online road lookup off, the optimized Swift engine matched each path to the packaged data five times. Timings are medians for road matching after the Apple path arrived. They exclude the directions request, drawing and device communication.

| Sample | Distance | Distance with numeric limits | Mapped light visits | Median matching time |
| --- | ---: | ---: | ---: | ---: |
| Camelback Road | 6.0 mi | 95% | 15 | 4.4 ms |
| US 60 including ramps | 11.8 mi | 92% | 3 | 4.2 ms |
| Phoenix to Tucson | 114.0 mi | 97% | 13 | 39.7 ms |
| Tucson | 5.2 mi | 91% | 14 | 3.4 ms |

All four runs at 0% yielded green lights only. At 100%, each visit added 5–90 seconds. At the fixed 50% test seed, the change in estimated travel time matched the summed simulated waits on every path. These samples measure how much data matched each route. They cannot establish real-world accuracy at every intersection.

## Database license

[© OpenStreetMap contributors](https://www.openstreetmap.org/copyright). The separate derived database in [ArizonaRoads.omega](StikDebug/Resources/ArizonaRoads.omega) is made available under the [Open Database License 1.0](https://opendatacommons.org/licenses/odbl/1-0/). The same file is freely accessible in the app bundle. You can extract it by unzipping the IPA and looking inside its Payload app directory. The [machine-readable notice](StikDebug/Resources/ArizonaRoads.json) records the source timestamp, source and output SHA-256 hashes, coverage counts and license. The application source retains its own licenses.

## Rebuild the tiles

Use Python 3.11 or later. The generator uses [pyosmium](https://osmcode.org/pyosmium/) only at build time. The app uses the system's Foundation decompressor. No third-party SDK or database service runs on the phone.

```sh
python3 -m venv /tmp/omega-roads
/tmp/omega-roads/bin/python -m pip install osmium==4.4.0
curl --fail --location https://download.geofabrik.de/north-america/us/arizona-latest.osm.pbf \
  --output /tmp/arizona.osm.pbf
/tmp/omega-roads/bin/python scripts/build-road-index.py /tmp/arizona.osm.pbf
bash scripts/test-engine.sh
```

Use the [dated source](https://download.geofabrik.de/north-america/us/arizona/arizona-261213.osm.pbf) if still available to reproduce this snapshot. Verify the source SHA-256 against the notice. The latest extract changes daily. Different zlib versions may produce different compressed bytes. When refreshing the file, distribute the new JSON notice alongside it and update the date above.

The generator keeps drivable ways, direction, road class, numeric limits, and signal nodes connected to those ways. It omits road names, buildings, private histories, POIs, and untagged parking aisles or driveways without signals. It rounds coordinates to 0.00001° and stores consecutive edges by 0.01° cell. Boundary edges are included in both cells.

### Format OMROAD01

The file is little-endian. The header contains the eight-byte ASCII magic and a 32-bit unsigned tile count. The sorted tile directory contains pairs of unsigned 32-bit key and absolute offset, plus a final entry with the maximum key and end-of-file offset. Each tile is compressed independently as raw DEFLATE (RFC 1951). The key is `(floor(latitude × 100) + 9000) × 36000 + floor(longitude × 100) + 18000`.

Every record starts with an unsigned 8-bit kind, 64-bit OSM identifier, and signed 8-bit direction (1 forward, –1 backward, 0 both). Each point is a pair of signed 16-bit offsets in longitude, latitude order from the cell's southwest corner, in hundred-thousandths of a degree.

- A zero kind denotes a signal and is followed by one point.
- A positive kind indexes the generator's HIGHWAYS list starting at one. It is followed by two signed 16-bit speeds (forward and backward, negative for mph, positive for km/h, zero for unknown), two unsigned 16-bit counts (points and signals), the points, then 64-bit signal identifiers.
