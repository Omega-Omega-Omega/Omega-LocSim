#!/bin/bash
# Builds the real map and playback views with a preview-only transport.
# No signing account, device bridge, physical device or user history required.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d /private/tmp/omega-review.XXXXXXXX)"
app="$scratch/OmegaLocSimPreview.app"
mkdir -p "$app"
cp scripts/simulator/Info.plist "$app/"
for resource in StikDebug/Resources/ArizonaRoads.*; do
  if [[ -f "$resource" ]]; then cp "$resource" "$app/"; fi
done
python3 - "$scratch" <<'PY'
from pathlib import Path
import sys
target=Path(sys.argv[1])
view=Path('StikDebug/Views/MapsSimulationView.swift').read_text()
fixture=Path('scripts/simulator/MapScenarios.swift').read_text()
anchor='    private enum LibrarySection:'
assert anchor in view
view=view.replace(anchor,fixture+'\n'+anchor,1)
anchor='            .onAppear {\n                if FileManager.default.fileExists'
assert anchor in view
view=view.replace(anchor,'''            .onAppear {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--motion-autotest") { Task { await runMotionReview() } }
            if args.contains("--arizona") { Task { await runRoadReview() } }
            if args.contains("--active"), let fixture = preview {
                Task { applyPreview(fixture) }
            } else if let preview { fitRouteAboveCard(preview) }
            if args.contains("--timing") { openTiming(forActiveRoute: false) }
            if args.contains("--roads") { requestSheetScroll(.roads) }
                if FileManager.default.fileExists''',1)
def stage(name, text):
    text=text.replace(r'@Environment(\.accessibilityReduceMotion) private var reduceMotion',
        'private var reduceMotion: Bool { ProcessInfo.processInfo.arguments.contains("--reduce-motion") || UIAccessibility.isReduceMotionEnabled }')
    (target/name).write_text(text)
stage('MapsSimulationView.swift',view)
for name in ['OmegaMotion.swift','OmegaMapElements.swift']:
    stage(name,(Path('StikDebug/Views')/name).read_text())
PY
xcrun --sdk iphonesimulator swiftc -target "$(uname -m)-apple-ios17.4-simulator" \
 -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -swift-version 5 \
 StikDebug/Services/{RoutePlanner,LocationSimulationSession,SimulationTiming,OmegaUnits,OmegaPlaceLibrary,LocationBookmark,OmegaPlaceSearch,TrafficLightPlanner,OfflineRoadIndex}.swift \
 StikDebug/Views/MapSelectionView.swift scripts/simulator/PreviewApp.swift "$scratch"/*.swift \
 -o "$app/OmegaLocSimPreview"
codesign --force --sign - "$app"
echo "$app"
