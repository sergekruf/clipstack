#!/bin/bash
# Скриншоты для README на придуманных данных (Sources/ClipStackApp/Demo.swift).
# Отдельный экземпляр приложения с отдельной папкой данных; реальная история не используется.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${APP:-/Applications/ClipStack.app}"
WORK="${WORK:-build/demo}"
OUT="${OUT:-docs/screenshots}"
rm -rf "$WORK"; mkdir -p "$WORK/data" "$OUT"
echo '{"onboardingDone":true,"captureSoundEnabled":false}' > "$WORK/data/settings.json"
open -n --env CLIPSTACK_BENCH=demo --env CLIPSTACK_DATA_DIR="$PWD/$WORK/data" --env CLIPSTACK_DEMO_DIR="$PWD/$WORK" --env CLIPSTACK_DEMO_ASPECT="${ASPECT:-}" \
  --env CLIPSTACK_BENCH_OUT="$PWD/$WORK/summary.json" "$APP"
names=(_ panel search)
for step in 1 2; do
  f="$WORK/step-$step.json"
  for _ in $(seq 200); do [ -f "$f" ] && break; sleep 0.1; done
  [ -f "$f" ] || { echo "нет шага $step"; break; }
  sleep 0.3
  rect=$(python3 -c "import json;d=json.load(open('$f'));print(','.join(map(str,d['rect'])) if 'rect' in d else '')")
  win=$(python3 -c "import json;d=json.load(open('$f'));print(d.get('window',''))")
  if [ -n "$rect" ]; then screencapture -x -R"$rect" "$OUT/${names[$step]}.png"; else screencapture -x -o -l"$win" "$OUT/${names[$step]}.png"; fi
  touch "$WORK/step-$step.done"
done
for _ in $(seq 100); do [ -f "$WORK/summary.json" ] && break; sleep 0.2; done
ls -la "$OUT"
