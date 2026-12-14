# Omega LocSim 3.5.0 (13)

**This unsigned public build supports pairing-file import.** The separately licensed on-device pairing creator remains in the personal build. Both use `com.omega.locsim`. Installing this release over the personal app replaces it. Sign the IPA before installing.

## What's new

- Pick a place or saved route from the map. Search accepts coordinates, and a map tap can supply a start, stop or pin.
- Plan in a single sheet. Swipe up to adjust departure time, speed and lights while ETA and Go remain visible.
- Follow the blue dot, see the current speed and its source, and skip an upcoming wait once stopped. Edit keeps your playback state. End lets you hold the position or restore the real location.
- Automatic speed and lights now use a bundled Arizona road index after MapKit returns the path. Late results can update a moving route. The ETA includes simulated red lights and scheduled visits.
- The new icon has 41 editable vector layers, including a raised navigation lens and a rolled map edge revealing a centered Ω.

## Coverage and testing

Arizona data comes from [OpenStreetMap contributors](https://www.openstreetmap.org/copyright) via Geofabrik, licensed under ODbL. Online lookup for missing sections is off by default. Outside coverage, speed estimates and fallback speeds remain available. Signals and limits may be missing. Red phases are simulated. See [road data](https://github.com/Omega-Omega-Omega/Omega-LocSim/blob/v3.5.0/ROAD-DATA.md).

The generic iOS Release build and 144 public engine checks passed on the Mac. The iOS 27 simulator exercised route planning, simulated location delivery, playback, editing, timing and restore. No physical-device validation for this version.

## Download

`omega-locsim-3.5.0-unsigned.ipa` · 34,148,138 bytes · arm64

SHA-256 `30aa3ec18a76773f5c577152e39711f64c55fd53fb44d8c6a3520674cee26ea0`
