#!/usr/bin/env python3
"""一次性校验 2025-2026 所有月份：目录只扫描一遍，按月份分组比对"""
import os, re, sqlite3
from collections import defaultdict

LIB = os.path.expanduser("~/Pictures/Photos Library.photoslibrary")
DB = os.path.join(LIB, "database/Photos.sqlite")
BASE = os.path.expanduser("~/Mounts/NAS_照片/icloud")
DIRS = ["screenshot", "photos", "photos_live", "films"]

def expected_dir(kind, sub):
    if sub == 10: return "screenshot"
    if sub == 2:  return "photos_live"
    if kind == 1: return "films"
    return "photos"

def norm(name):
    stem, ext = os.path.splitext(name)
    if "_" in stem:
        cand, suf = stem.rsplit("_", 1)
        if suf.isdigit() or (len(suf) == 8 and all(c in "0123456789abcdef" for c in suf.lower())):
            stem = cand
    stem = re.sub(r"\s\(\d+\)$", "", stem)
    return (stem.lower(), ext.lower().lstrip("."))

# ① 一次性建立所有目录索引
print("扫描 NAS 目录...")
idx = {}
for d in DIRS:
    by_name = defaultdict(set); by_size = defaultdict(list)
    p = os.path.join(BASE, d)
    if os.path.isdir(p):
        for f in os.listdir(p):
            fp = os.path.join(p, f)
            if not os.path.isfile(fp): continue
            if f.startswith(("缺失清单","冲突清单")): continue
            try: sz = os.path.getsize(fp)
            except OSError: continue
            by_name[norm(f)].add(sz)
            by_size[sz].append(f)
            st, ex = os.path.splitext(f)
            if ex: by_name[(st.lower(), "")].add(sz)
    idx[d] = (by_name, by_size)
    print(f"  {d}: {len(by_name)} 名 / {len(by_size)} 大小")

# ② 取数据库全部资产（2025-01 起）
conn = sqlite3.connect(DB); cur = conn.cursor()
cur.execute("""
  SELECT strftime('%Y-%m', datetime(a.ZDATECREATED+978307200,'unixepoch','localtime')) AS m,
         COALESCE(aa.ZORIGINALFILENAME, a.ZFILENAME),
         COALESCE(aa.ZORIGINALFILESIZE, 0),
         a.ZKIND, COALESCE(a.ZKINDSUBTYPE, -1)
  FROM ZASSET a
  LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET = a.Z_PK
  WHERE a.ZTRASHEDSTATE = 0
    AND date(datetime(a.ZDATECREATED+978307200,'unixepoch','localtime')) >= '2025-01-01'
""")
rows = cur.fetchall()
conn.close()

# ③ 按月份统计
stat = defaultdict(lambda: defaultdict(lambda: [0,0]))
missing = defaultdict(list)
for mo, name, size, kind, sub in rows:
    d = expected_dir(kind, sub)
    by_name, by_size = idx[d]
    k = norm(name)
    stat[mo][d][1] += 1
    if k in by_name or (size and size in by_size):
        stat[mo][d][0] += 1
    else:
        missing[mo].append((d, name, size))

print("\n" + "="*72)
print(" 2025-2026 全量校验结果")
print("="*72)
print(f"{'月份':10} {'应有':>6} {'到位':>6} {'缺失':>6}  {'状态'}")
print("-"*72)

T = N = 0
bad_months = []
for mo in sorted(stat.keys()):
    tot = sum(v[1] for v in stat[mo].values())
    ok  = sum(v[0] for v in stat[mo].values())
    T += tot; N += ok
    miss = len(missing.get(mo, []))
    flag = "✅" if miss == 0 else "⚠️"
    if miss: bad_months.append(mo)
    print(f"{mo:10} {tot:6} {ok:6} {miss:6}  {flag}")

print("-"*72)
print(f"{'合计':10} {T:6} {N:6} {T-N:6}")
print(f"\n落位率: {N}/{T} = {N*100//T if T else 0}%")

if bad_months:
    print(f"\n❌ 有缺失的月份: {', '.join(bad_months)}")
    for mo in bad_months[:2]:
        print(f"\n{mo} 缺失明细（前 10）:")
        for d,n,s in missing[mo][:10]:
            print(f"  [{d}] {n}  {s} B")
else:
    print("\n✅ 全部月份 100% 落位")
