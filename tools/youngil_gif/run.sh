#!/bin/zsh
# Side-by-side GIF of Youngil's 2D motion: an earlier revision (left) and the working tree (right),
# plus a sheet of the move library. Usage: tools/youngil_gif/run.sh <out folder> [base revision] [fps]
set -e
out=${1:?out folder}; out=${out:a}; fps=${3:-10}
cd "${0:A:h}/../.."
# By default, the revision just before the move library arrived (HEAD while it is uncommitted).
base=$2
if [[ -z $base ]]; then
  base=$(git log -1 --format=%H --diff-filter=A -- app/macos/YoungilBehavior.swift 2>/dev/null)
  base=${base:+$base^}; base=${base:-HEAD}
fi
work=$(mktemp -d /tmp/youngil-gif.XXXXXX)
[[ -n $YOUNGIL_GIF_KEEP ]] || trap 'rm -rf "$work"' EXIT
mkdir -p "$out" "$work/old/src" "$work/old/frames" "$work/new/frames" "$work/moves"
PYTHONDONTWRITEBYTECODE=1 python3 -I -c "
import json, sys; sys.path.insert(0, 'core'); from aiface import moods
open('$work/moods.json', 'w').write(json.dumps(moods.emotions()))"
rig=(Face YoungilArt YoungilRender YoungilActions YoungilMotion YoungilBehavior YoungilLife)
for f in $rig; do git show "${base}:app/macos/$f.swift" > "$work/old/src/$f.swift" 2>/dev/null || rm -f "$work/old/src/$f.swift"; done
xcrun swiftc -swift-version 5 -O -o "$work/old/run" "$work"/old/src/*.swift tools/youngil_gif/compare/main.swift
xcrun swiftc -swift-version 5 -O -o "$work/new/run" app/macos/${^rig}.swift tools/youngil_gif/compare/main.swift
xcrun swiftc -swift-version 5 -O -o "$work/moves/run" app/macos/${^rig}.swift tools/youngil_gif/moves/main.swift
art=app/macos/Resources/Youngil
"$work/old/run" "$work/moods.json" $art "$work/old/frames" "Before ($(git rev-parse --short $base))" $fps
"$work/new/run" "$work/moods.json" $art "$work/new/frames" "After" $fps
"$work/moves/run" "$work/moods.json" $art "$work/moves"
gif() {  # inputs... output
  ffmpeg -loglevel error -y "${@:1:$#-1}" -filter_complex "$FILTER,split[a][b];[a]palettegen=max_colors=96:stats_mode=diff[p];[b][p]paletteuse=dither=none:diff_mode=rectangle" "${@:$#}"
}
FILTER="[0][1]hstack,scale=480:-2:flags=area" gif -framerate $fps -i "$work/old/frames/%05d.png" -framerate $fps -i "$work/new/frames/%05d.png" "$work/youngil-compare.gif"
FILTER="[0]scale=800:-2:flags=area" gif -framerate 15 -i "$work/moves/%05d.png" "$work/youngil-moves.gif"
# Frames come out at the screen's backing scale, hence the scale back to LCD pixels above.
# Painted sprites move by subpixels every frame, so the GIFs stay large; trim them when we can.
for g in youngil-compare.gif youngil-moves.gif; do
  if command -v gifsicle >/dev/null; then gifsicle -O3 --lossy=80 "$work/$g" -o "$out/$g"; else cp "$work/$g" "$out/$g"; fi
done
ls -l "$out"/youngil-*.gif
