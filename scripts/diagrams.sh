#!/usr/bin/env bash
# Render every doc figure: docs/img/*.d2 with d2 (elk layout unless the file says
# "# layout: <engine>"), then the hand-drawn ones (bit-fields, memory map, timing) from figs.py.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v d2 >/dev/null || { echo "d2 not found: https://d2lang.com/tour/install"; exit 1; }
for f in docs/img/*.d2; do
    case "$(basename "$f")" in _*) continue ;; esac     # shared includes, not diagrams
    layout=$(sed -n 's/^# layout: *//p' "$f" | head -1)
    # Small diagrams get tight elk spacing so they stay readable at page width. A file can
    # override with "# d2-flags: ..." (architecture.d2 sets it empty: it's a zoom-in poster).
    if grep -q '^# d2-flags:' "$f"; then
        read -r -a flags <<< "$(sed -n 's/^# d2-flags: *//p' "$f" | head -1)"
    else
        flags=(--elk-nodeNodeBetweenLayers=40 --elk-edgeNodeBetweenLayers=20
               "--elk-padding=[top=40,left=24,bottom=24,right=24]")
    fi
    d2 --layout="${layout:-elk}" --pad=20 "${flags[@]}" "$f" "${f%.d2}.svg" 2>&1 \
        | grep -Ev '^(success|info)' || true
    [ -s "${f%.d2}.svg" ] || { echo "failed: $f"; exit 1; }
done
python3 docs/img/figs.py
echo "diagrams: $(ls docs/img/*.svg | wc -l) svg files in docs/img"
