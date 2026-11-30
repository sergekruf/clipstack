#!/bin/bash
# Замер захвата на живой системе (разделы 3 и 14, этап 2): копирование → звук, → видно в открытой панели,
# 200 копий подряд. Писатель — отдельный процесс; приложение — отдельный экземпляр с отдельной папкой данных.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${OUT:-build/bench-capture}"
APP="${APP:-/Applications/ClipStack.app}"
PACE="${PACE:-130}"
rm -rf "$OUT"; mkdir -p "$OUT/data"
echo '{"soundVolume":0.01,"onboardingDone":true}' > "$OUT/data/settings.json"
swiftc -O scripts/bench-writer.swift -o build/bench-writer 2>/dev/null
RUN="b$(date +%s)"
open -n --env CLIPSTACK_BENCH=listen --env CLIPSTACK_BENCH_PANEL="${PANEL:-1}" --env CLIPSTACK_SELFTEST=1 --env CLIPSTACK_DATA_DIR="$PWD/$OUT/data" \
  --env CLIPSTACK_BENCH_SECONDS=55 --env CLIPSTACK_BENCH_TOKEN="$RUN-burst" \
  --env CLIPSTACK_BENCH_EVENTS="$PWD/$OUT/events.txt" --env CLIPSTACK_BENCH_OUT="$PWD/$OUT/summary.json" "$APP"
sleep 4
build/bench-writer 5 900 image "$RUN-img" "$OUT/w-img.txt"
build/bench-writer 20 300 text "$RUN-text" "$OUT/w-text.txt"
build/bench-writer 200 "$PACE" text "$RUN-burst" "$OUT/w-burst.txt"
while [ ! -f "$OUT/summary.json" ]; do sleep 1; done
python3 - "$OUT" <<'PY'
import sys, statistics as st, json
out = sys.argv[1]
def lines(n):
    try: return [l.split(" ", 3) for l in open(f"{out}/{n}").read().splitlines() if l]
    except FileNotFoundError: return []
ev = lines("events.txt")
accept = {}
for e in ev:
    if e[0] == "accept": accept.setdefault(int(e[2]), int(e[1]))
visible = [(int(e[1]), e[2] if len(e) > 2 else "") for e in ev if e[0] == "visible"]
def stats(xs):
    xs = sorted(xs)
    if not xs: return "нет данных"
    p95 = xs[min(len(xs)-1, int((len(xs)-1)*0.95))]
    return f"n={len(xs)} медиана {st.median(xs):.1f} мс, p95 {p95:.1f} мс, макс {xs[-1]:.1f} мс"
res = {}
for name in ["img", "text", "burst"]:
    w = lines(f"w-{name}.txt")
    snd = [(accept[int(x[2])] - int(x[1]))/1e6 for x in w if int(x[2]) in accept]
    print(f"{name}: записано {len(w)}, принято {len(snd)}; запись → звук: {stats(snd)}")
    if name == "text":
        vis = []
        for x in w:
            t, tok = int(x[1]), x[3]
            v = next((vt for vt, p in visible if p == tok and vt >= t), None)
            if v: vis.append((v - t)/1e6)
        print(f"  текст: запись → видно в панели: {stats(vis)}")
    if name == "img":
        vis = []
        for x in w:
            t = int(x[1])
            v = next((vt for vt, p in visible if p.startswith("Картинка") and vt >= t), None)
            if v: vis.append((v - t)/1e6)
        print(f"  картинка 4K: запись → видно в панели: {stats(vis)}")
s = json.load(open(f"{out}/summary.json"))
print("переоткрытий панели:", sum(1 for e in ev if e[0] == "reshow"))
print("в базе из 200:", s.get("dbMatches"), "| память, МБ:", round(s.get("memoryMB", 0), 1), "| пропуски:", s.get("skipped"))
PY
