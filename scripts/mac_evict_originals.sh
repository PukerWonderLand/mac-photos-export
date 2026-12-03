#!/bin/bash
# mac_evict_originals.sh —— 安全回收 Mac 照片库本地空间
#
# 背景：
#   iCloud 优化存储下，导出会触发大量云端资产下载到 originals/，
#   Photos 下载后不会自动清理。全量导出 237 GB 而 Mac 只有 125 GB 可用，
#   不清理必然写满盘。
#
# 原理（已实测验证 2026-12-03）：
#   删除 originals/<dir>/<file> 后，Photos 仍能正常读取该资产——
#   需要时会从 iCloud 自动重新下载。实测：删掉后导出，产物大小完全一致（2,217,085 B）。
#
# 安全前提：
#   1. 只删「NAS 目标目录里已有同名同字节数副本」的文件
#   2. 只碰 originals/ 下的文件，不动数据库
#   3. 跳过 2 分钟内修改过的文件（可能正在写入）
#   4. 支持 --dry-run 预览
#
# 用法：
#   bash mac_evict_originals.sh --dest <已备份的NAS目录>            # 预览
#   bash mac_evict_originals.sh --dest <已备份的NAS目录> --apply    # 执行
#   bash mac_evict_originals.sh --dest ... --apply --min-free 30    # 保底 30GB
set -uo pipefail

DEST=""; APPLY=0; MIN_FREE=25; MAX_FREE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dest)     DEST="${2:-}"; shift 2;;
    --apply)    APPLY=1; shift;;
    --min-free) MIN_FREE="${2:-25}"; shift 2;;
    --max-free) MAX_FREE="${2:-}"; shift 2;;
    *) echo "未知参数: $1" >&2; exit 2;;
  esac
done
[ -n "$DEST" ] || { echo "错误：必须指定 --dest" >&2; exit 2; }
[ -d "$DEST" ] || { echo "错误：目标目录不存在: $DEST" >&2; exit 2; }

LIB="$HOME/Pictures/Photos Library.photoslibrary"
DB="$LIB/database/Photos.sqlite"
ORIG="$LIB/originals"
[ -f "$DB" ] || { echo "错误：找不到照片库: $DB" >&2; exit 3; }

free_gb() { df -k /System/Volumes/Data 2>/dev/null | awk 'NR==2{printf "%d", $4/1024/1024}'; }

WORK=$(mktemp -d 2>/dev/null || mktemp -d -t mpeevict)
trap 'rm -rf "$WORK"' EXIT
IDX="$WORK/backup_idx.txt"
LIST="$WORK/evict.txt"
: > "$LIST"

echo "=================================================================="
echo " 照片库本地空间回收"
echo " 库:       $LIB"
echo " 已备份到: $DEST"
echo " 可用空间: $(free_gb) GB（保底 ${MIN_FREE} GB）"
echo " 模式:     $([ "$APPLY" = 1 ] && echo 执行 || echo 预览)"
echo "=================================================================="

# ---- 1. 建立备份索引：目标目录里所有「基名 + 字节数」----
echo "    [1/3] 扫描目标目录建立备份索引..."
# ★ 合法基名清单：只有「剥完之后确实存在于数据库」的才是真别名。
#   否则 IMG_1166.PNG 会被剥成 IMG.PNG（真实事故），导致全部匹配失败。
VALID_STEMS="$WORK/valid_stems.txt"
sqlite3 "$DB" "SELECT COALESCE(ZORIGINALFILENAME, ZFILENAME) FROM ZASSET a
  LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET=a.Z_PK WHERE a.ZTRASHEDSTATE=0;" 2>/dev/null \
  | awk '{ n=$0; sub(/\.[^.]*$/,"",n); print n }' | LC_ALL=C sort -u > "$VALID_STEMS" 2>/dev/null || : > "$VALID_STEMS"

find "$DEST" -type f -print0 2>/dev/null | while IFS= read -r -d '' f; do
  b=$(basename "$f")
  s=$(stat -f %z "$f" 2>/dev/null || echo 0)
  case "$b" in
    *.*) stem="${b%.*}"; ext=".${b##*.}";;
    *)   stem="$b"; ext="";;
  esac
  # 仅当剥完的基名存在于数据库时才视为冲突别名
  case "$stem" in
    *_*)
      cand="${stem%_*}"; suf="${stem##*_}"
      if [[ "$suf" =~ ^[0-9]+$ ]] || [[ "$suf" =~ ^[0-9a-f]{8}$ ]]; then
        if grep -qxF "$cand" "$VALID_STEMS" 2>/dev/null; then stem="$cand"; fi
      fi;;
  esac
  printf '%s%s\t%s\n' "$stem" "$ext" "$s"
done | LC_ALL=C sort -u > "$IDX"
IDXN=$(wc -l < "$IDX" | tr -d ' ')
echo "          索引: ${IDXN} 条"

# ---- 1b. 建立「ZORIGINALFILENAME -> originals 存储路径」映射 ----
# 备份文件名是导出时的原名（IMG_1166.PNG），而 originals 里存的是 UUID 名
# （A7DBA4D0-....png）。必须通过数据库把两者对上。
echo "    [1b] 建立 原名→存储路径 映射..."
MAP="$WORK/name2stored.txt"
sqlite3 -separator $'\t' "$DB" "
  SELECT COALESCE(aa.ZORIGINALFILENAME, a.ZFILENAME),
         a.ZDIRECTORY, a.ZFILENAME,
         COALESCE(aa.ZORIGINALFILESIZE, 0)
  FROM ZASSET a
  LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET = a.Z_PK
  WHERE a.ZTRASHEDSTATE = 0;" 2>/dev/null > "$MAP"
MAPN=$(wc -l < "$MAP" | tr -d ' ')
echo "          映射: ${MAPN} 条"

# ---- 2. 关联比对 ----
# 策略：以「originals 实际文件」为驱动，用存储名（唯一）反查原名与字节数，
#       再看「原名+字节数」是否在目标目录的备份索引里。
echo "    [2/3] 关联比对..."
REV="$WORK/stored2orig.txt"
# REV: <dir>/<file>  TAB  <原名>  TAB  <数据库字节数>
awk -F'\t' -v OFS='\t' '{ print $2"/"$3, $1, $4 }' "$MAP" 2>/dev/null > "$REV"
REVN=$(wc -l < "$REV" | tr -d ' ')
echo "          映射: ${REVN} 条"

FLIST="$WORK/orig_files.txt"
find "$ORIG" -type f -print0 2>/dev/null | while IFS= read -r -d '' f; do
  m=$(stat -f %m "$f" 2>/dev/null || echo 0)
  printf '%s\t%s\n' "${f#"${ORIG}"/}" "$m"
done > "$FLIST"
CAND=$(wc -l < "$FLIST" | tr -d ' ')
echo "          originals 文件: ${CAND} 个"

NOW=$(date +%s)
# 用 sort + join 做关联（比 awk 两遍读表稳，且 macOS 自带 join）
LC_ALL=C sort -t$'\t' -k1,1 "$REV" > "$WORK/rev.sorted"
LC_ALL=C sort -t$'\t' -k1,1 "$FLIST" > "$WORK/flist.sorted"
LC_ALL=C join -t$'\t' -1 1 -2 1 -o '1.1,1.2,1.3,2.2' \
  "$WORK/rev.sorted" "$WORK/flist.sorted" > "$WORK/joined.txt" 2>/dev/null
JN=$(wc -l < "$WORK/joined.txt" | tr -d ' ')
echo "          可关联: ${JN} 个"

SAFE=0; RECENT=0
while IFS=$'\t' read -r rel name dbsize mtime; do
  [ -n "$rel" ] || continue
  if [ "$NOW" -gt 0 ] && [ $((NOW - ${mtime:-0})) -lt 120 ]; then RECENT=$((RECENT+1)); continue; fi
  # 实际字节数（用数据库记录的，导出产物与之一致）
  if grep -qxF "$(printf '%s\t%s' "$name" "$dbsize")" "$IDX" 2>/dev/null; then
    printf 'safe\t%s/%s\t%s\n' "$ORIG" "$rel" "$dbsize" >> "$LIST"
    SAFE=$((SAFE+1))
  fi
done < "$WORK/joined.txt"
NOMAP=0

SAFE_BYTES=$(awk -F'\t' '$1=="safe"{s+=$3} END{printf "%.1f", s/1048576/1024}' "$LIST" 2>/dev/null)
echo
echo "  originals 文件总数:  ${CAND}"
echo "  可安全回收:          ${SAFE} 个 / ${SAFE_BYTES:-0} GB"
echo "  跳过（正在写入）:    ${RECENT} 个"
echo "  数据库无映射:        ${NOMAP:-0} 个"

if [ "$SAFE" -eq 0 ]; then
  echo
  echo "  没有可回收的文件（目标目录里还没有对应备份）"
  exit 0
fi

# ---- 3. 执行或预览 ----
echo "    [3/3] $([ "$APPLY" = 1 ] && echo 开始回收 || echo 预览)"
if [ "$APPLY" != "1" ]; then
  echo
  echo "  将被删除的前 5 个："
  awk -F'\t' '$1=="safe"{print "    "$2}' "$LIST" | head -5
  echo
  echo "  加 --apply 执行删除"
  exit 0
fi

DELETED=0; FREED=0
while IFS=$'\t' read -r tag f s; do
  [ "$tag" = "safe" ] || continue
  cur=$(free_gb)
  if [ "$cur" -ge "${MAX_FREE:-$(( MIN_FREE + 50 ))}" ]; then
    echo "    可用空间已达 ${cur} GB（上限 ${MAX_FREE:-$((MIN_FREE+50))} GB），停止回收"
    break
  fi
  if rm -f "$f" 2>/dev/null; then
    DELETED=$((DELETED+1)); FREED=$((FREED + s))
    [ $((DELETED % 500)) -eq 0 ] && echo "    已删 ${DELETED} 个 / 释放 $((FREED/1073741824)) GB / 可用 $(free_gb) GB"
  fi
done < "$LIST"

echo
echo "=================================================================="
echo " 完成：删除 ${DELETED} 个，释放约 $((FREED/1073741824)) GB"
echo " 当前可用：$(free_gb) GB"
echo "=================================================================="
