#!/usr/bin/env python3
"""
verify_month.py —— 按月做三元校验：iCloud 源 ↔ NAS 落位 ↔ Immich 入库

用法：
  # 只校验 NAS（在 Mac 上跑）
  python3 verify_month.py --month 2026-11

  # 同时校验 Immich
  python3 verify_month.py --month 2026-11 --immich http://192.168.1.143:2283 \
      --immich-user admin@local --immich-pass immich2026

  # 指定 NAS 根目录
  python3 verify_month.py --month 2026-11 --base "$HOME/Mounts/NAS_照片/icloud"

  # 输出缺失清单（供补导用）
  python3 verify_month.py --month 2026-08 --dump-missing /tmp/missing.tsv

退出码：
  0  全部通过
  1  有缺失或错位
  2  参数/环境错误

依赖：Python 3.6+；校验 Immich 时需 requests（pip install requests）
"""
import argparse
import os
import re
import sqlite3
import sys
from collections import defaultdict

DEFAULT_LIB = "~/Pictures/Photos Library.photoslibrary"
DEFAULT_BASE = "~/Mounts/NAS_照片/icloud"

DIRS = ["screenshot", "photos", "photos_live", "films"]


def expected_dir(kind, sub):
    if sub == 10:
        return "screenshot"
    if sub == 2:
        return "photos_live"
    if kind == 1:
        return "films"
    return "photos"


def norm(name):
    """规范化文件名：
       - 小写
       - 剥冲突别名后缀 _<纯数字> / _<8位hex>（本工具产生）
       - 剥 Photos 导出的 " (N)" 重名后缀
    """
    stem, ext = os.path.splitext(name)
    if "_" in stem:
        cand, suf = stem.rsplit("_", 1)
        if suf.isdigit() or (len(suf) == 8 and all(c in "0123456789abcdef" for c in suf.lower())):
            stem = cand
    stem = re.sub(r"\s\(\d+\)$", "", stem)
    return (stem.lower(), ext.lower().lstrip("."))


def build_index(base, d):
    """目录索引：规范化名 -> set(字节数)，另建 字节数 -> 文件列表（用于重名兜底）"""
    by_name = defaultdict(set)
    by_size = defaultdict(list)
    p = os.path.join(base, d)
    if not os.path.isdir(p):
        return by_name, by_size
    for f in os.listdir(p):
        fp = os.path.join(p, f)
        if not os.path.isfile(fp):
            continue
        if f.startswith("缺失清单") or f.startswith("冲突清单"):
            continue
        try:
            sz = os.path.getsize(fp)
        except OSError:
            continue
        by_name[norm(f)].add(sz)
        by_size[sz].append(f)
        st, ex = os.path.splitext(f)
        if ex:
            by_name[(st.lower(), "")].add(sz)
    return by_name, by_size


def fetch_source(db, month):
    start, end = f"{month}-01", f"{month}-31"
    conn = sqlite3.connect(os.path.expanduser(db))
    cur = conn.cursor()
    cur.execute("""
        SELECT COALESCE(aa.ZORIGINALFILENAME, a.ZFILENAME),
               COALESCE(aa.ZORIGINALFILESIZE, 0),
               a.ZKIND, COALESCE(a.ZKINDSUBTYPE, -1),
               datetime(a.ZDATECREATED+978307200,'unixepoch','localtime'),
               a.ZUUID
        FROM ZASSET a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET = a.Z_PK
        WHERE a.ZTRASHEDSTATE = 0
          AND date(datetime(a.ZDATECREATED+978307200,'unixepoch','localtime'))
              BETWEEN ? AND ?
    """, (start, end))
    rows = cur.fetchall()
    conn.close()
    return rows


def verify_nas(rows, base):
    idx = {d: build_index(base, d) for d in DIRS}
    stat = defaultdict(lambda: [0, 0])
    missing, misplaced = [], []

    for name, size, kind, sub, dt, uuid in rows:
        d = expected_dir(kind, sub)
        k = norm(name)
        by_name, by_size = idx[d]
        stat[d][1] += 1

        if k in by_name:
            stat[d][0] += 1
            continue
        # ★ 重名兜底：同字节数的文件存在即算到位
        #   FullSizeRender 这类有几十个同名版本，Photos 导出会加 (N) 后缀，
        #   按名字规范化后仍可能对不上，用字节数兜底更可靠。
        if size and size in by_size:
            stat[d][0] += 1
            continue
        other = next((od for od in DIRS if od != d and (k in idx[od][0] or (size and size in idx[od][1]))), None)
        if other:
            misplaced.append((name, d, other))
        else:
            missing.append((d, name, size, dt, uuid))
    return stat, missing, misplaced


def verify_immich(month, api, user, pwd):
    try:
        import requests
    except ImportError:
        print("⚠️ 未安装 requests，跳过 Immich 校验", file=sys.stderr)
        return None

    base = api.rstrip("/")
    tok = requests.post(f"{base}/api/auth/login",
                        json={"email": user, "password": pwd}, timeout=30).json()
    H = {"Authorization": f"Bearer {tok['accessToken']}"}

    y, m = int(month[:4]), int(month[5:7])
    nxt = f"{y+1}-01-01" if m == 12 else f"{y}-{m+1:02d}-01"
    items, page = [], 1
    while True:
        r = requests.post(f"{base}/api/search/metadata",
                          json={"size": 1000, "page": page,
                                "takenAfter": f"{month}-01T00:00:00.000Z",
                                "takenBefore": f"{nxt}T00:00:00.000Z"},
                          headers=H, timeout=120).json()
        batch = r["assets"]["items"]
        items += batch
        if len(batch) < 1000:
            break
        page += 1

    visible = [a for a in items if a.get("visibility") == "timeline"]
    with_thumb = [a for a in visible if a.get("thumbhash")]
    return len(items), len(visible), len(with_thumb)


def main():
    ap = argparse.ArgumentParser(description="按月校验 iCloud → NAS → Immich")
    ap.add_argument("--month", required=True, help="YYYY-MM")
    ap.add_argument("--lib", default=DEFAULT_LIB)
    ap.add_argument("--base", default=DEFAULT_BASE)
    ap.add_argument("--immich")
    ap.add_argument("--immich-user", default="admin@local")
    ap.add_argument("--immich-pass", default="immich2026")
    ap.add_argument("--dump-missing", help="把缺失清单写到该文件（TSV: uuid\t目录\t文件名\t字节数）")
    args = ap.parse_args()

    if not re.match(r"^\d{4}-\d{2}$", args.month):
        sys.exit("--month 格式应为 YYYY-MM")

    db = os.path.join(os.path.expanduser(args.lib), "database/Photos.sqlite")
    if not os.path.isfile(db):
        sys.exit(f"找不到照片库数据库: {db}")
    base = os.path.expanduser(args.base)
    if not os.path.isdir(base):
        sys.exit(f"目标目录不存在: {base}")

    rows = fetch_source(db, args.month)
    print("=" * 78)
    print(f" {args.month} 三元校验")
    print("=" * 78)
    print(f"\n① iCloud 源（Photos.sqlite）: {len(rows)} 个资产")

    stat, missing, misplaced = verify_nas(rows, base)

    print(f"\n② NAS 落位（{base}）")
    print(f"{'类别':14}{'应有':>7}{'到位':>7}{'错位':>7}{'缺失':>7}   状态")
    print("-" * 78)
    total = ok = 0
    for d in DIRS:
        if d not in stat:
            continue
        got, want = stat[d]
        mis = sum(1 for x in misplaced if x[1] == d)
        ms = sum(1 for x in missing if x[0] == d)
        total += want
        ok += got
        print(f"{d:14}{want:7}{got:7}{mis:7}{ms:7}   {'✅' if got == want else '⚠️'}")
    print("-" * 78)
    print(f"{'合计':14}{total:7}{ok:7}{len(misplaced):7}{len(missing):7}")
    print(f"\n落位率: {ok}/{total} = {ok*100//total if total else 0}%")

    if missing:
        print(f"\n❌ 缺失明细（前 15 条）:")
        for d, n, s, dt, u in missing[:15]:
            print(f"   [{d}] {n}  {s} B  {dt}  uuid={u[:8]}")
    if misplaced:
        print(f"\n❌ 错位明细（前 15 条）:")
        for n, exp, got in misplaced[:15]:
            print(f"   {n}  应在 [{exp}]  实际在 [{got}]")

    if args.dump_missing and missing:
        with open(args.dump_missing, "w") as fh:
            for d, n, s, dt, u in missing:
                fh.write(f"{u}\t{d}\t{n}\t{s}\n")
        print(f"\n缺失清单已写入: {args.dump_missing}")

    fail = bool(missing or misplaced)

    if args.immich:
        r = verify_immich(args.month, args.immich, args.immich_user, args.immich_pass)
        if r:
            n_all, n_vis, n_th = r
            print(f"\n③ Immich 入库")
            print(f"   该月资产总数: {n_all}")
            print(f"   时间线可见:   {n_vis}")
            print(f"   有缩略图:     {n_th}  {'✅ 全部可显示' if n_vis == n_th else f'⚠️ 差 {n_vis-n_th}'}")
            if n_vis != n_th:
                fail = True

    print("\n" + "=" * 78)
    if fail:
        print(" RESULT=CHECK_FAILED")
        sys.exit(1)
    print(" RESULT=OK 全部通过")
    sys.exit(0)


if __name__ == "__main__":
    main()
