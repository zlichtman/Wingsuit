#!/bin/zsh
# Measures where the two wings sit inside the Dock icon, so the flight can leave from and land
# on exactly those spots. Adds an "icon" block to Resources/wings.json. make-art.sh runs this at
# its end; it can also be run alone, since it only reads the artwork.
#
# The icon shows the same engraving as the cut-out wings, scaled down, so the scale is the ratio
# of the two inks' heights, and each wing's root lands where the same scale puts it.
set -euo pipefail

ROOT="${0:A:h:h}"
ICON="$ROOT/assets/source/icon.png"
OUT="$ROOT/Resources"

ink() {  # the pale ink's bounding box inside part of an image, as "w h x y"
  local box
  box=$(magick "$1" -alpha off -channel R -separate +channel -threshold 40% -crop "$2" +repage -format "%@" info:)
  [[ "$box" =~ '^([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)$' ]] || { echo "unexpected box: $box" >&2; exit 1; }
  echo "$match[1] $match[2] $match[3] $match[4]"
}

SIZE=$(magick identify -format "%w" "$ICON")
HALF=$((SIZE / 2))
SQUIRCLE=$(magick "$ICON" -alpha extract -threshold 50% -format "%w %@" info:)

python3 -I - "$OUT/wings.json" "$SIZE" "$SQUIRCLE" \
  "$(ink "$OUT/wing-left.png" 4000x4000+0+0)" "$(ink "$OUT/wing-right.png" 4000x4000+0+0)" \
  "$(ink "$ICON" "${HALF}x${SIZE}+0+0")" "$(ink "$ICON" "${HALF}x${SIZE}+${HALF}+0")" <<'PY'
import json, re, sys
path, size = sys.argv[1], float(sys.argv[2])
squircle = float(re.match(r"\S+ (\d+)x", sys.argv[3]).group(1))
cut_l, cut_r, icon_l, icon_r = ([float(v) for v in a.split()] for a in sys.argv[4:8])
icon_r[2] += size / 2  # measured on the right half
spec = json.load(open(path))
L, R = spec["left"], spec["right"]

scale = icon_l[1] / cut_l[1]  # icon ink height over cut-out ink height
left_root = (icon_l[2] + (L["rootX"] - cut_l[2]) * scale, icon_l[3] + (L["rootY"] - cut_l[3]) * scale)
right_root = (icon_r[2] + (R["rootX"] - cut_r[2]) * scale, icon_r[3] + (R["rootY"] - cut_r[3]) * scale)
mid = ((left_root[0] + right_root[0]) / 2, (left_root[1] + right_root[1]) / 2)

spec["icon"] = {
    # All as fractions of the Dock tile's size. y is measured up from the tile's centre.
    "centerX": round((mid[0] - size / 2) / size, 5),
    "centerY": round((size / 2 - mid[1]) / size, 5),
    "wingHeight": round(L["height"] * scale / size, 5),
    "rootGap": round((right_root[0] - left_root[0]) / size, 5),
    # The opaque tile inside the icon's canvas, for finding the icon in a picture of the Dock.
    "squircle": round(squircle / size, 5),
}
text = json.dumps(spec, indent=2)
open(path, "w").write(text + "\n")
print("icon:", spec["icon"])
PY
