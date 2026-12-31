#!/bin/zsh
# Cuts the two wings out of the engraved artwork and builds the Dock icon.
# Reads assets/source/, writes Resources/. Working files stay in the temp folder.
set -euo pipefail

ROOT="${0:A:h:h}"
ART="$ROOT/assets/source/wings.png"
ICON="$ROOT/assets/source/icon.png"
OUT="$ROOT/Resources"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wingsuit-art.XXXXXX")"
trap '/bin/rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

W=$(magick identify -format "%w" "$ART")
H=$(magick identify -format "%h" "$ART")
HALF=$((W / 2))

# 1. Where the pale ink is: the artwork is pale lavender on blue, and only the pale has red in it.
magick "$ART" -channel R -separate +channel -threshold 40% "$WORK/pale.png"

# 2. A silhouette: the ink grown by a rim of blue, with every enclosed gap filled in.
magick "$WORK/pale.png" -morphology Dilate Disk:9 -type TrueColor \
  -bordercolor black -border 2 -fill red -draw "color 0,0 floodfill" -shave 2x2 \
  -fill white +opaque red -fill black -opaque red -colorspace Gray \
  -blur 0x1.2 -level 30%,70% "$WORK/sil.png"

# 3. The artwork with that silhouette as its transparency.
magick "$ART" "$WORK/sil.png" -alpha off -compose CopyOpacity -composite "$WORK/wings.png"

# 4. Each wing's bounding box, measured on its own half.
box() { magick "$WORK/sil.png" -crop "$1" +repage -threshold 50% -format "%@" info: }
parse() {  # "WxH+X+Y" -> four numbers
  [[ "$1" =~ '^([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)$' ]] || { echo "unexpected box: $1" >&2; exit 1; }
  echo "$match[1] $match[2] $match[3] $match[4]"
}
read lw lh lx ly <<< "$(parse "$(box "${HALF}x${H}+0+0")")"
read rw rh rx ry <<< "$(parse "$(box "${HALF}x${H}+${HALF}+0")")"
rx=$((rx + HALF))

magick "$WORK/wings.png" -crop "${lw}x${lh}+${lx}+${ly}" +repage "$OUT/wing-left.png"
magick "$WORK/wings.png" -crop "${rw}x${rh}+${rx}+${ry}" +repage "$OUT/wing-right.png"

# 5. Each wing's root: the middle of its innermost edge, where it would join a body.
read _ sh _ sy <<< "$(parse "$(box "8x${H}+$((lx + lw - 8))+0")")"
lrooty=$((sy + sh / 2 - ly))
read _ sh _ sy <<< "$(parse "$(box "8x${H}+${rx}+0")")"
rrooty=$((sy + sh / 2 - ry))
gap=$((rx - (lx + lw)))

cat > "$OUT/wings.json" <<EOF
{
  "left":  { "file": "wing-left.png",  "width": $lw, "height": $lh, "rootX": $((lw - 4)), "rootY": $lrooty },
  "right": { "file": "wing-right.png", "width": $rw, "height": $rh, "rootX": 4, "rootY": $rrooty },
  "naturalGap": $gap
}
EOF

# 6. The Dock icon.
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICON" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$ICON" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$OUT/AppIcon.icns"

# 7. The Dock icon while the wings are away: the same tile, empty, with a faint imprint where
#    they were. This is what makes the lift-off read as the wings leaving the icon.
TILE=$(magick "$ICON" -format "%[pixel:p{512,150}]" info:)
magick "$ICON" -alpha extract "$WORK/tile.png"
magick "$ICON" -alpha off -channel R -separate +channel -threshold 40% \
  -morphology Dilate Disk:5 -type TrueColor \
  -bordercolor black -border 2 -fill red -draw "color 0,0 floodfill" -shave 2x2 \
  -fill white +opaque red -fill black -opaque red -colorspace Gray \
  -blur 0x2 -evaluate multiply 0.26 "$WORK/imprint.png"
magick -size 1024x1024 "xc:$TILE" \
  \( -size 1024x1024 xc:black "$WORK/imprint.png" -alpha off -compose CopyOpacity -composite \) \
  -compose Over -composite \
  "$WORK/tile.png" -alpha off -compose CopyOpacity -composite "$OUT/AppIconEmpty.png"

# 8. Where the wings sit inside the icon, for the flight.
zsh "$ROOT/Scripts/icon-geometry.sh"

echo "left  ${lw}x${lh} at ${lx},${ly}  root y ${lrooty}"
echo "right ${rw}x${rh} at ${rx},${ry}  root y ${rrooty}"
echo "gap ${gap}"
ls -la "$OUT" | awk 'NR>1{print $5, $9}'
