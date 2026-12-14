# Omega LocSim in Icon Composer

Open [OmegaLocSimPeel.icon](../../StikDebug/OmegaLocSimPeel.icon) in Apple Icon Composer. It contains **41 separate vector layers** across four editable groups. The [complete map](CompleteMap.icon) contains the same 17 navigation and street elements before the peel is applied.

- **Curled edge** adds a lip, rounded underside, highlight and reflection. The group casts the fold shadow.
- **Navigation lens** builds the raised blue dial and arrow at (307, 316) on a 1024-point canvas. Independent reflections sit over the roads.
- **Map sheet** supplies the streets, junction, parks, colored districts, and blue route. The same curved clip path applies to both map and lens.
- **Omega engineering drawing** uses a symmetric Ω centered at (512, 512) with bounds x=156…868 and y=190…834, a translucent fill, construction circles, diagonals and individual grid lines.

The blue drawing surface stays blue in Default and Dark. Dark changes the streets to graphite. The system renders the clear and tinted variants. The document has no flattened images or baked outer border. The PNGs in the app asset catalog are exported fallbacks and in-app artwork.

## Rebuild

The generator uses Node without third-party packages. Run these commands from this directory on a Mac with Xcode installed.

```sh
output="$(mktemp -d)"
node compose.mjs "$output"
open -a "Icon Composer" "$output/OmegaLocSimPeel.icon"
```

After making changes, inspect Default, Dark, Clear Light, Clear Dark and Tinted Dark at 60 and 1024 pixels. Keep the production document name and asset-catalog build setting in sync. The app target uses `OmegaLocSimPeel` for both Debug and Release.
