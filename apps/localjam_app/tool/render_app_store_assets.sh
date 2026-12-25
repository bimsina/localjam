#!/usr/bin/env bash
# Renders the App Store screenshots from the raw iOS Simulator captures.
#
#   apps/localjam_app/tool/render_app_store_assets.sh
#
# Input:  docs/screenshots/ios/iphone/*.png  1320x2868 (iPhone 18 Pro Max)
#         docs/screenshots/ios/ipad/*.png    2752x2064 (iPad Pro 13-inch)
# Output: docs/release/app-store-assets/iphone/         1320x2868, no alpha
#         docs/release/app-store-assets/iphone-medium/  1206x2622, no alpha
#         docs/release/app-store-assets/ipad/           2752x2064, no alpha
#
# The sizes are App Store Connect's: 1206x2622 is "iPhone with Dynamic Island
# (medium display)", the iPhone size it requires; 1320x2868 is the optional
# "(large display)"; 2752x2064 is "iPad 13-inch display". Images with an
# alpha channel are refused.
#
# The look is render_store_assets.sh's (the Google Play set): the capture in
# a rounded card on the app icon's gradient, a short caption in Manrope above.
# Keep the captions free of other platforms' names (App Review 2.3.10).
#
# Needs Google Chrome (headless) and ImageMagick.
set -euo pipefail

APP="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$APP/../.." && pwd)"
RAW="$ROOT/docs/screenshots/ios"
OUT="$ROOT/docs/release/app-store-assets"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT/iphone" "$OUT/ipad"
cp "$APP/assets/fonts/Manrope.ttf" "$WORK/Manrope.ttf"

GRAD_TOP="#FF5A7A"
GRAD_BOTTOM="#B4205A"

# shot <iphone|ipad> <nn-name> <raw capture> <caption line 1> [line 2]
shot() {
  local device="$1" name="$2" raw="$3" l1="$4" l2="${5:-}"
  local w h top size line card_w card_h card_top radius ring
  if [ "$device" = iphone ]; then
    w=1320 h=2868 top=150 size=112 line=132
    card_w=1040 card_h=2260 card_top=500 radius=120 ring=14
  else
    w=2752 h=2064 top=118 size=116 line=136
    card_w=2200 card_h=1650 card_top=338 radius=56 ring=14
  fi
  local id="$device-$name"
  cp "$RAW/$device/$raw" "$WORK/$id-raw.png"
  cat >"$WORK/$id.html" <<HTML
<!doctype html><html><head><meta charset="utf-8"><style>
@font-face { font-family: Manrope; src: url("Manrope.ttf"); font-weight: 200 800; }
* { margin: 0; padding: 0; box-sizing: border-box; }
html, body { width: ${w}px; height: ${h}px; overflow: hidden; }
body { background: linear-gradient(170deg, $GRAD_TOP 0%, $GRAD_BOTTOM 100%);
  font-family: Manrope, sans-serif; font-feature-settings: "calt" 0;
  color: #fff; -webkit-font-smoothing: antialiased; }
.glow { position: absolute; width: ${w}px; height: ${w}px; left: 0; top: $((h / 3))px;
  border-radius: 50%; background: radial-gradient(closest-side, rgba(255,255,255,.16), rgba(255,255,255,0)); }
h1 { position: absolute; left: 60px; right: 60px; top: ${top}px; text-align: center;
  font-size: ${size}px; line-height: ${line}px; font-weight: 800; letter-spacing: -.02em; }
.card { position: absolute; left: $(((w - card_w) / 2))px; top: ${card_top}px;
  width: ${card_w}px; height: ${card_h}px; border-radius: ${radius}px; overflow: hidden;
  box-shadow: 0 50px 120px rgba(70, 0, 30, .38), 0 0 0 ${ring}px rgba(255,255,255,.18); }
.card img { width: 100%; height: 100%; display: block; }
</style></head><body>
<div class="glow"></div>
<h1>$l1${l2:+<br>$l2}</h1>
<div class="card"><img src="$id-raw.png"></div>
</body></html>
HTML
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars \
    --allow-file-access-from-files --force-device-scale-factor=1 \
    --window-size="$w,$h" --screenshot="$WORK/$id-shot.png" \
    "file://$WORK/$id.html" >/dev/null 2>&1
  magick "$WORK/$id-shot.png" -crop "${w}x${h}+0+0" +repage \
    -background white -alpha remove -alpha off "$OUT/$device/$name.png"
}

shot iphone 01-in-sync      room.png      "Everyone hears" "the same beat"
shot iphone 02-shared-queue queue.png     "Everyone adds" "to the queue"
shot iphone 03-no-internet  home.png      "No internet." "No accounts."
shot iphone 04-invite       invite-qr.png "Scan the code" "and you’re in"
shot iphone 05-chat         chat.png      "Chat with" "the whole room"
shot iphone 06-people       people.png    "You choose who" "runs the music"

shot ipad 01-in-sync     room.png      "Everyone hears the same beat"
shot ipad 02-chat        chat.png      "Chat with the whole room"
shot ipad 03-no-internet home.png      "No internet. No accounts."
shot ipad 04-invite      invite-qr.png "Scan the code and you’re in"
shot ipad 05-people      people.png    "You choose who runs the music"

# The medium size has the large one's proportions to within a tenth of a
# percent, so it is the same picture scaled down.
mkdir -p "$OUT/iphone-medium"
for f in "$OUT"/iphone/*.png; do
  magick "$f" -filter Lanczos -resize '1206x2622!' -alpha off \
    "$OUT/iphone-medium/$(basename "$f")"
done

for f in "$OUT"/iphone/*.png "$OUT"/iphone-medium/*.png "$OUT"/ipad/*.png; do
  printf '%-28s %s\n' "${f#"$OUT"/}" "$(magick identify -format '%wx%h %[channels]' "$f")"
done
