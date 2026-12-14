# Omega LocSim 3.5.0 · controls

## Find a place

- **Search Omega** accepts addresses, place names and coordinate pairs. Select a completion or use Search to get full results. Clear keeps search open. Cancel returns to the map.
- Tap the map to drop a pin. In the route editor or while saving a place, **Choose on Map** lets the next tap pick the location. **My Location** uses the current simulation if available or asks for a one-time location fix.
- **Map style** switches between Explore, Driving and Satellite. **Recenter** follows your position. Pan to stop following, or use **Show entire route** to see the path above the card.
- **Build Route** starts a draft. **Set Location** holds the chosen point. **Restore Real Location** stops simulation. The bookmark and more menu offer saving, pinning, and location actions.
- Swipe the sheet between its compact, middle and full positions. Select the gear beside search for Settings.

## Keep and reuse places

- **Places** holds Home, Work, School and custom pins. Select Set Up or Add, then search or tap the map. Long-press a saved pin to change its location, rename or remove it. The distance under a pin is measured from the simulated location when one is active.
- Open **Places** for all pins, bookmarks and coordinate import. The importer reads GPX, KML/XML, GeoJSON, JSON, CSV and plain-text coordinates. One point opens a place. Multiple points make a route preview.
- **Recents** holds up to 50 recent single locations and routes. A selection opens the place or draft for review. The menu can save or remove it. Entries stay on the device.
- **Saved Routes** keeps named snapshots of stops and stays. Cards show the order and outline of the stops. Opening a saved route asks for fresh driving directions. Use the bookmark beside Go to name a new route.

## Build a trip

1. Choose the start and destination. Use **Add Stop** for intermediate visits. Select a stop to replace it. Its menu lets you move it or set a stay of up to 24 hours. The minus button removes it immediately and offers **Undo**.
2. Tap **Leave Now** for timing or **Auto Speed** for pace. Swipe up for all Route Options. The departure action, Save, time and distance stay at the bottom as you scroll.
3. **Go** starts as soon as the path is ready. If road details are pending, the current route receives them as they arrive. **Leave Later** changes Go to **Schedule** and holds the starting location until departure. **Leave Now** skips that wait.
4. **Arrive By** sets an arrival target. Omega first makes enough simulated red lights green, then adjusts the simulated pace if needed. It preserves planned visits and user pauses. The preview warns when a target is infeasible. Speed is capped at 250 mph for deadline adjustments. Delays, a pause or a lost device connection can still make a trip late.

## Road options

- **Automatic** uses numeric mapped limits, then road-class estimates, MapKit estimates, and finally the fallback speed. **Constant** sets one pace. Both account for stop durations and lights. A deadline may raise the simulated speed.
- **Traffic Lights** uses mapped signals. Each visit has a stable random draw. Set **Chance of red** from 0–100% in 1% steps. The default is 50%. Each simulated red adds 5–90 seconds to the ETA. The preview shows up to 32 red markers. The count includes the full plan.
- **Online Road Details** is optional and off by default. Arizona limits and signals are included locally. Enabling online lookup shares coordinates for poorly covered sections with either of two Overpass providers. Tap the status beneath the stops to check coverage, see attribution, or retry a failed lookup. See [Road data and limitations](ROAD-DATA.md).

## While driving

The blue dot and fan show position and heading. The banner shows the next stop or wait and actual simulated speed. Tap the speed to change it. The lower card shows ETA, minutes, distance and whether the pace comes from a mapped limit, estimate, fallback or constant speed.

- **Pause** freezes movement and countdowns. **Resume** continues them. **Skip Light** or **Leave Now** skips a wait.
- **Edit** keeps the current playback state while you make changes. **Apply** uses the latest accepted position. Closing leaves the original route running or paused as before.
- **Options** or the displayed arrival target opens trip settings. Change the target with **Apply Arrival Time**, or cancel the pending change. **Check ETA** indicates a timing warning.
- **End** offers **Restore Real Location** or **End & Hold Location**. On arrival, restore or keep the final location. If sending a point fails, progress pauses at the last accepted position. Reconnect before resuming.

## Settings

The public build supports importing a pairing file. On-device pairing creation remains exclusive to the personal build. **Import Pairing File** validates a selected file before replacing an existing record. Connect after your local VPN is active.

**Units** defaults to US Imperial. Switching to Metric converts distances and speeds. **Silent Audio** and **Background Location** support continued simulation outside the app. At least one stays enabled. Permissions and iOS scheduling affect actual behavior. **Advanced** contains device address and port controls. **Help & About** contains guides, credits and version information.

## Accessibility

Reduce Motion substitutes fades and skips camera animation. Reduce Transparency gives the sheet an opaque background. Larger text reflows the stops and controls. The map, speed, and summary controls use limited scaling to preserve interaction space. VoiceOver exposes stop actions, light waits and speed units.


## Historical validation

The records below describe the named earlier builds only. They do not confirm the new 3.3.0 controls or final installation.

### Recorded 3.2.0 build 2 validation — October 23, 2026

The 3.2.0 build passed **76 isolated checks** (71 XCTest and 5 Swift Testing), including 17 road metadata checks. A development build passed nine foreground device checks and a 605-second background run on iPhone 15 Pro Max, iOS 27.0, followed by successful restoration. Foreground light/speed metadata checks used controlled fixture data. Simulator interaction covered autocomplete, Home pin creation/rename/removal, three stops, a one-minute visit, Leave Later, 0/100% probability, Start during metadata loading, Leave Now, speed-mode selection, and Apply & Resume with a retained visit.

Physical manual checks confirmed Metric 48 km/h and 1.3 km converting to Imperial 30 mph and 0.8 mi; Go while road metadata was loading with fallback speed; progress from 0.8 to 0.5 mi; Pause and Resume returning to Simulating; Road Limits selection; and 1/85 mph slider endpoints changing ETA. Omega reached **Arrived, 0 min, 0 ft** and Restore cleared simulation.

Apple Maps independently confirmed stationary spoofing, successive movement along one short public test route while Omega was backgrounded, and return to the real region after Restore. A continuous GPS recording was not collected. The 3.2.0 live Overpass probes did not establish data availability. New mirror availability, locked-screen/interruption/disconnection endurance, the second physical phone, and iOS 27.0.1 still need separate verification.

The final **3.2.0 build 2 signed Release** was built, packaged, installed, and launched. Inventory verified **Omega LocSim, `com.omega.locsim`, 3.2.0 (2)**. The freshly installed app resolved Apple Park autocomplete; Set Location showed the simulated marker/Holding location; Restore removed them without error. Existing pairing remained usable after the update, and simulation was cleared after the smoke check.

### Recorded 3.2.1 build 3 verification — October 23, 2026

**83 isolated checks passed** (78 XCTest plus 5 Swift Testing), including **24 road metadata tests**. The signed Release build succeeded. Physical installation and launch succeeded; inventory verified **Omega LocSim, `com.omega.locsim`, 3.2.1 (3)**. The signed/unsigned IPA packages were verified.

The installed app's autocomplete found Apple Infinite Loop Campus and Apple Park Visitor Center and prepared a **3.4 mi driving route**. Go was immediately available at **fallback 30 mph** while metadata loaded. Route Timing visibly named both providers, with Mapped Road Details and Traffic Lights enabled and probability at 50%. Go started simulation with a marker and remaining distance falling to **3.3 mi**; Pause displayed Paused.

After the bounded loading attempt, the app displayed **“Road details unavailable. Using fallback speed; traffic lights are not included.”** and Retry. Restore returned to idle Search Omega/Home/School/Work/Library, removing the route, simulated marker, and active banner without error. Simulation was left cleared.

Live road data was **not** successfully received. The approved Mac mirror probe also timed out after 28.0016 seconds with zero bytes (HTTP 000). Fixture transport checks remain separate from a live provider response. The earlier external GPS and ten-minute background observations belong to the 3.2.0 baseline; they were not repeated for 3.2.1.
