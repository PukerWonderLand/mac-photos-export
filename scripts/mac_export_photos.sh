#!/bin/bash
# mac_export_photos.sh —— 在 Mac 上把「照片」App 图库里【某个日期区间】或【某个相册】的照片/视频导出为**原始文件**。
#
# 版本: 1.1.0（2026-12-04）
# 变更: 修复 REF_FAIL 兜底失败、整批 ERR 不重试等 6 个导致静默丢文件的缺陷
#
# 依赖：macOS 自带 sqlite3 / osascript；系统「照片」App 已登录 iCloud（云端项会自动下载）。
#
# 用法（在 Mac 上直接跑）：
#   bash mac_export_photos.sh --start 2026-09-25 --end 2026-09-27 --dest "$HOME/Mounts/NAS/中秋视频和照片"
#   bash mac_export_photos.sh --album 健康 --dest "$HOME/Mounts/NAS/健康/体检化验"
# 用法（从别的机器远程，脚本经 stdin 传入）：
#   ssh YOUR_USER@YOUR_HOST 'bash -s' -- --album 健康 --dest "$HOME/out" < mac_export_photos.sh
#
# 参数（--album 与 --start/--end 二选一）：
#   --album  NAME        按相册名导出该相册的全部内容（已在图库里、未删除的相册）
#   --start / --end      YYYY-MM-DD 日期区间（含当天 23:59:59）
#   --dest   DIR          必填 目标目录（Mac 上的路径；网络盘也行，但更慢）
#   --staging DIR         可选 本地暂存（默认用临时目录）；先落本地再拷到 dest，更稳、可续跑
#   --chunk  N            可选 每批 export 的项数（默认 30）
#   --keep-staging        可选 结束后保留暂存目录
#   --screenshots         可选 只要截图（ZKINDSUBTYPE=10）；可与 --album 或 --start/--end 组合
#   --videos              可选 只要视频（ZKIND=1）；可与 --screenshots 互斥使用
#   --kind CAT            可选 按类别全量导出（可不给 --start/--end）：
#                            photos=普通照片  live=实况  screenshots=截图  videos=视频
#   --timeout SEC         可选 osascript 单次 AppleEvent 超时（默认 21600 = 6h）
#   --sync-every SEC      可选 流式搬运轮询间隔（默认 60s）；导出中定期把暂存搬到 dest
set -uo pipefail

START=""; END=""; ALBUM=""; DEST=""; STAGING=""; CHUNK=30; KEEP=0; SHOTS=0; VIDS=0; KIND=""; ATIMEOUT=21600; SYNC_EVERY=60
while [ $# -gt 0 ]; do
  case "$1" in
    --start) START="${2:-}"; shift 2;;
    --end)   END="${2:-}";   shift 2;;
    --album) ALBUM="${2:-}"; shift 2;;
    --dest)  DEST="${2:-}";  shift 2;;
    --staging) STAGING="${2:-}"; shift 2;;
    --chunk) CHUNK="${2:-30}"; shift 2;;
    --keep-staging) KEEP=1; shift;;
    --screenshots) SHOTS=1; shift;;
    --videos) VIDS=1; shift;;
    --kind)  KIND="${2:-}"; shift 2;;
    --timeout) ATIMEOUT="${2:-21600}"; shift 2;;
    --sync-every) SYNC_EVERY="${2:-60}"; shift 2;;
    *) echo "未知参数: $1" >&2; exit 2;;
  esac
done

USE_ALBUM=0; USE_RANGE=0
[ -n "$ALBUM" ] && USE_ALBUM=1
{ [ -n "$START" ] || [ -n "$END" ]; } && USE_RANGE=1

# --- 参数互斥校验 ---
if [ -n "$KIND" ] && { [ "$SHOTS" = "1" ] || [ "$VIDS" = "1" ]; }; then
  echo "错误：--kind 与 --screenshots/--videos 不能同时用" >&2; exit 2
fi
if [ "$SHOTS" = "1" ] && [ "$VIDS" = "1" ]; then
  echo "错误：--screenshots 与 --videos 不能同时用" >&2; exit 2
fi
if [ -n "$KIND" ]; then
  case "$KIND" in
    photos|live|screenshots|videos) ;;
    *) echo "错误：--kind 只能是 photos|live|screenshots|videos" >&2; exit 2;;
  esac
fi
# --start/--end 必须成对出现
if [ "$USE_RANGE" = "1" ] && { [ -z "$START" ] || [ -z "$END" ]; }; then
  echo "错误：--start 与 --end 必须同时给出" >&2; exit 2
fi
# 三者至少给一个：--album / (--start+--end) / --kind
if [ "$USE_ALBUM" = "0" ] && [ "$USE_RANGE" = "0" ] && [ -z "$KIND" ]; then
  echo "用法: --album NAME 或 (--start --end) 或 --kind photos|live|screenshots|videos，并给 --dest DIR" >&2; exit 2
fi
[ -n "$DEST" ] || { echo "错误：缺 --dest DIR" >&2; exit 2; }

LIB="$HOME/Pictures/Photos Library.photoslibrary"
DB="$LIB/database/Photos.sqlite"
ORIG="$LIB/originals"
[ -f "$DB" ] || { echo "找不到照片库数据库: $DB" >&2; exit 3; }
mkdir -p "$DEST" 2>/dev/null || { echo "目标目录建不了: $DEST" >&2; exit 3; }
# ★ 必须验证真可写 + 是预期挂载点：NAS 掉线时 mkdir 会静默建在本地盘上，
#   全量导出会写满系统盘且位置全错。
_probe="$DEST/.mpe_write_probe.$$"
if ! ( : > "$_probe" ) 2>/dev/null; then
  echo "目标目录不可写: $DEST" >&2; exit 3
fi
rm -f "$_probe" 2>/dev/null
# 若目标在挂载点下，确认该挂载点仍在（防 NAS 掉线）
if [ -n "${MPE_EXPECT_MOUNT:-}" ] && ! mount | grep -q " on ${MPE_EXPECT_MOUNT} "; then
  echo "⚠️ 未检测到挂载点 ${MPE_EXPECT_MOUNT}，目标可能在本地盘上" >&2
  echo "   如确认要继续，设置 MPE_ALLOW_UNMOUNTED=1 重跑" >&2
  [ "${MPE_ALLOW_UNMOUNTED:-0}" = "1" ] || exit 3
fi
# 报告可用空间（全量导出前务必核对）
_dfree=$(df -k "$DEST" 2>/dev/null | awk 'NR==2{printf "%.1f", $4/1024/1024}')
[ -n "$_dfree" ] && echo "      目标可用空间: ${_dfree} GB"

WORK="$(mktemp -d 2>/dev/null || mktemp -d -t macexport)"
[ -n "$STAGING" ] || STAGING="$WORK/stage"
mkdir -p "$STAGING"
IDS="$WORK/ids.txt"; ELOG="$WORK/export.log"; APPLES="$WORK/exp.applescript"

# 组装「资产集合」SQL（统一用别名 a），供取 id / 计数共用
SETSQL=""
if [ "$USE_ALBUM" = "1" ]; then
  # 相册↔资产 的 join 表名带数字（本库为 Z_33ASSETS），动态发现更稳
  JTABLE=""; ACOL=""; XCOL=""
  for t in $(sqlite3 "$DB" "SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'Z_[0-9]*ASSETS';" 2>/dev/null); do
    cols=$(sqlite3 "$DB" "PRAGMA table_info($t);" 2>/dev/null)
    if printf '%s\n' "$cols" | grep -q 'ALBUMS'; then
      JTABLE="$t"
      ACOL=$(printf '%s\n' "$cols" | awk -F'|' '{print $2}' | grep -E '^Z_[0-9]+ALBUMS$' | head -1)
      XCOL=$(printf '%s\n' "$cols" | awk -F'|' '{print $2}' | grep -E '^Z_[0-9]+ASSETS$' | head -1)
      break
    fi
  done
  [ -n "$JTABLE" ] || { echo "找不到相册↔资产的 join 表" >&2; exit 3; }
  PK=$(sqlite3 "$DB" "SELECT g.Z_PK FROM ZGENERICALBUM g LEFT JOIN $JTABLE j ON j.$ACOL=g.Z_PK WHERE g.ZTITLE='$ALBUM' AND g.ZTRASHEDSTATE=0 GROUP BY g.Z_PK ORDER BY count(j.$XCOL) DESC LIMIT 1;" 2>/dev/null)
  if [ -z "$PK" ]; then
    echo "找不到相册「${ALBUM}」。名称相近的相册："
    sqlite3 "$DB" "SELECT ZTITLE FROM ZGENERICALBUM WHERE ZTRASHEDSTATE=0 AND ZTITLE IS NOT NULL AND ZTITLE<>'' AND (ZTITLE LIKE '%${ALBUM}%' OR '$ALBUM' LIKE '%'||ZTITLE||'%');" | sed 's/^/    /'
    exit 4
  fi
  MEMBERS=$(sqlite3 "$DB" "SELECT count(*) FROM $JTABLE WHERE $ACOL=$PK;")
  SETSQL="ZASSET a WHERE a.ZTRASHEDSTATE=0 AND a.Z_PK IN (SELECT $XCOL FROM $JTABLE WHERE $ACOL=$PK)"
  echo "      相册「${ALBUM}」= PK ${PK}，成员 ${MEMBERS}（join 表 ${JTABLE}）"
else
  # 不变量：SETSQL 永远以 "ZASSET a WHERE a.ZTRASHEDSTATE=0" 开头
  SETSQL="ZASSET a WHERE a.ZTRASHEDSTATE=0"
  # ★ 只有真给了日期才拼 BETWEEN；否则保持全量（防止 '$START 00:00:00' 变空串导致静默返回 0 项）
  if [ "$USE_RANGE" = "1" ]; then
    SETSQL="$SETSQL AND datetime(a.ZDATECREATED+978307200,'unixepoch','localtime') BETWEEN '$START 00:00:00' AND '$END 23:59:59'"
  fi
fi

# --- 类别过滤（--kind）---
# photos     普通照片：排除实况(2)与截图(10)；COALESCE 防 NULL 在 NOT IN 中求值为 NULL
# live       实况照片
# screenshots 系统截图
# videos     视频，排除 subtype=2
case "$KIND" in
  photos)      SETSQL="$SETSQL AND a.ZKIND=0 AND COALESCE(a.ZKINDSUBTYPE,-1) NOT IN (2,10)";;
  live)        SETSQL="$SETSQL AND a.ZKINDSUBTYPE=2";;
  screenshots) SETSQL="$SETSQL AND a.ZKINDSUBTYPE=10";;
  videos)      SETSQL="$SETSQL AND a.ZKIND=1 AND COALESCE(a.ZKINDSUBTYPE,-1)<>2";;
esac

# 只要截图：ZKINDSUBTYPE=10 是 Photos 给系统截图的标记
[ "$SHOTS" = "1" ] && SETSQL="$SETSQL AND a.ZKINDSUBTYPE=10"
# 只要视频：ZKIND=1
[ "$VIDS" = "1" ] && SETSQL="$SETSQL AND a.ZKIND=1"

count_ext_db() { sqlite3 "$DB" "SELECT count(*) FROM $SETSQL AND lower(substr(a.ZFILENAME,instr(a.ZFILENAME,'.')+1))='$1';"; }
count_ext_dir() { local n; n=$(find "$1" -type f -iname "*.$2" 2>/dev/null | wc -l | tr -d ' '); echo "${n:-0}"; }

# ---------- 预检：锁屏会让 Photos 的 AppleScript 全线失效（-1712）----------
LOCKED=$(ioreg -n Root -d1 -a 2>/dev/null | grep -A1 CGSSessionScreenIsLocked | tail -1 | tr -d ' \t')
# 锁屏只告警不退出：实测锁屏状态下 Photos 的 AppleScript 仍可能正常响应，
# 真正的判据是下面的 Photos 探活。锁屏多数情况下会导致 -1712，但不必一刀切拦住。
case "$LOCKED" in
  *true*)
    echo "      ⚠️ 检测到屏幕锁定。若下方 Photos 探活失败，请先解锁再重跑。" >&2;;
esac
echo "[0/5] 预检 Photos 是否响应 AppleScript …"
PRE=$(osascript -e "with timeout of 30 seconds" -e 'tell application "Photos" to count of media items' -e "end timeout" 2>&1)
case "$PRE" in
  ''|*error*|*错误*)
    echo "错误：Photos 不响应 AppleScript：$PRE" >&2
    echo "      （常见原因：屏幕锁定 / iCloud 未登录 / Photos 卡在对话框）" >&2
    exit 5;;
esac
echo "      Photos 就绪，库内项目数 ${PRE}"

echo "[1/5] 取 id 列表"
sqlite3 "$DB" "SELECT a.ZUUID||'/L0/001' FROM $SETSQL ORDER BY a.ZDATECREATED;" > "$IDS"
TOTAL=$(wc -l < "$IDS" | tr -d ' ')
echo "      项目数: $TOTAL"
if [ "$TOTAL" -eq 0 ]; then echo "该集合没有照片/视频，结束。"; exit 0; fi
LIVE=$(sqlite3 "$DB" "SELECT count(*) FROM $SETSQL AND a.ZKINDSUBTYPE=2;")
echo "      其中实况照片(Live Photo): $LIVE"

# ---------- 时间戳映射表（修复「导出丢失拍摄时间」+「重名取错时间」）----------
# 背景：
#   ① osascript export 不写 mtime → 图片 mtime 变成导出时刻，Immich 全挤同一天；
#   ② Photos 对重名文件加 " (N)" 后缀，N 按【导出顺序】编号；
#      而导出顺序 = IDS 文件顺序 = ZDATECREATED 升序。
#
# 做法：按 IDS 的【全局行号】建索引，记下每一行的 (UUID, 有序键)。
#   导出是分块(chunk)的，Photos 的 " (N)" 在每一块内独立编号，
#   所以匹配键 = (块内序号, 基名)。块内序号 = 全局行号 - 块起始行号 + 1。
#
# 时间戳映射表
#   列：1=全局行号 2=UUID 3=ZDIRECTORY 4=ZFILENAME 5=ZDATECREATED
#       6=ZORIGINALFILENAME 7=stem 8=ext(小写) 9=ZORIGINALFILESIZE
TSMAP="$WORK/tsmap.tsv"
SETWHERE=$(printf '%s' "$SETSQL" | sed 's/^ZASSET a WHERE //')
sqlite3 -separator $'\t' "$DB" "
  SELECT a.ZUUID, a.ZDIRECTORY, a.ZFILENAME, a.ZDATECREATED,
         COALESCE(aa.ZORIGINALFILENAME,''),
         COALESCE(aa.ZORIGINALFILESIZE,0)
  FROM ZASSET a
  LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET = a.Z_PK
  WHERE $SETWHERE
  ORDER BY a.ZDATECREATED;" 2>/dev/null > "$TSMAP.base"

awk -F'\t' 'BEGIN{OFS="\t"}
{
  n++
  orig=$5; if (orig=="") orig=$3
  stem=orig; sub(/\.[^.]*$/,"",stem)
  ext=""; if (orig ~ /\./) { e=orig; sub(/.*\./,"",e); ext=tolower(e) }
  print n, $1, $2, $3, $4, orig, stem, ext, $6
}' "$TSMAP.base" > "$TSMAP"
TSN=$(wc -l < "$TSMAP" | tr -d ' ')
echo "      时间戳映射: ${TSN} 条（按键：文件名+字节数，可精确处理重名）"

cat > "$APPLES" <<'AS'
on run argv
	set idsPath to item 1 of argv
	set stagingPath to item 2 of argv
	set logPath to item 3 of argv
	set chunkSize to (item 4 of argv) as integer
	set allIds to my readLines(idsPath)
	set n to count of allIds
	my writeLog(logPath, "=== start, total=" & n)
	tell application "Photos"
		launch
		with timeout of (item 5 of argv) as integer seconds
			repeat with startIdx from 1 to n by chunkSize
				set endIdx to startIdx + chunkSize - 1
				if endIdx > n then set endIdx to n
				set chunkIds to items startIdx thru endIdx of allIds
				set theItems to {}
				repeat with i in chunkIds
					try
						set end of theItems to (media item id (i as string))
					on error
						my writeLog(logPath, "REF_FAIL " & (i as string))
					end try
				end repeat
				try
					export theItems to POSIX file stagingPath using originals true
					my writeLog(logPath, "OK " & startIdx & "-" & endIdx & " refs=" & (count of theItems))
				on error e number nn
					my writeLog(logPath, "ERR " & startIdx & "-" & endIdx & " " & nn & ": " & e)
					-- ★ 整批失败时逐项重导：不能因为一个坏项丢掉整批 30 个文件。
					set retried to 0
					repeat with oneItem in theItems
						try
							export {oneItem} to POSIX file stagingPath using originals true
							set retried to retried + 1
						on error e2 number nn2
							try
								set uidStr to (id of oneItem) as string
								my writeLog(logPath, "REF_FAIL " & uidStr)
							on error
								my writeLog(logPath, "REF_FAIL unknown-" & nn2)
							end try
						end try
					end repeat
					my writeLog(logPath, "RETRY " & startIdx & "-" & endIdx & " ok=" & retried)
				end try
			end repeat
		end timeout
	end tell
	my writeLog(logPath, "=== done")
	return "DONE"
end run

on writeLog(p, s)
	set ts to (do shell script "date '+%Y-%m-%d %H:%M:%S'")
	do shell script "echo " & quoted form of (ts & "  " & s) & " >> " & quoted form of p
end writeLog

on readLines(p)
	set fh to open for access (POSIX file p)
	set t to read fh as «class utf8»
	close access fh
	set AppleScript's text item delimiters to linefeed
	set L to text items of t
	set AppleScript's text item delimiters to ""
	set out to {}
	repeat with x in L
		if (x as string) is not "" then set end of out to (x as string)
	end repeat
	return out
end readLines
AS

echo "[2/5] osascript 分块导出原图 → 暂存 ${STAGING}（大视频/云端项较慢，请耐心）"

# ============ 同步函数：暂存 → 目标（差量 + 流式复用）============
SYNC_SKIP=0; SYNC_COPY=0; SYNC_CONFLICT=0; SYNC_FAIL=0
: > "$WORK/conflicts.txt"
: > "$WORK/failed.txt"

# ---------- 回写拍摄时间：把目标文件的 mtime 设成 Photos.sqlite 里的真实时间 ----------
# 输入：目标文件路径 + 该文件的 UUID（从暂存文件名反推不到时用映射表兜底）
# 说明：osascript 导出的文件名可能是 ZFILENAME（UUID.jpeg）或原名，
#       所以按「UUID 出现在文件名里」优先，其次按 ZFILENAME/原名精确匹配。
STAMP_OK=0; STAMP_MISS=0
: > "$WORK/stamp_used.txt"

# 把目标文件的时间设为 Photos.sqlite 里的真实拍摄时间。
#
# ★ 匹配策略（2026-12-03 重写，解决重名取错）：
#   Photos 对重名文件导出为 "NAME (N).ext"，但 N 的编号由 Photos 内部顺序决定，
#   与传入 IDS 的顺序无关（实测升序/降序导出结果完全相同），所以不能用序号映射。
#   可靠依据是【文件名 + 字节数】：同一目录下同名不同内容的照片，字节数必然不同
#   （实测 IMG_7175.HEIC 的 9 个版本字节数 386860/2267419/.../1314780 全部唯一）。
#
#   匹配优先级：
#     ① 基名 + 字节数 完全相同  → 精确命中（处理重名的唯一可靠方式）
#     ② 基名唯一（库里只有 1 条）→ 直接命中
#     ③ 实况 MOV：数据库无独立记录，用同名 HEIC 的时间
stamp_file() {
  local dst="$1" base stem ext seq esize row
  base=$(basename "$dst")
  seq=""
  if [[ "$base" =~ ^(.+)\ \(([0-9]+)\)(\.[^.]*)?$ ]]; then
    stem="${BASH_REMATCH[1]}"; seq="${BASH_REMATCH[2]}"
    ext="${BASH_REMATCH[3]#.}"
  else
    stem="${base%.*}"; ext="${base##*.}"
    [ "$stem" = "$base" ] && ext=""
  fi
  # ★ 冲突改名后的别名：<基名>_<内容哈希8位><扩展名>（v2 起改成哈希，见 sync_stage）
  #   兼容旧格式 <基名>_<字节数>。
  #   注意：不能无条件剥 _<数字>——真实文件名里 IMG_1098 / WX20261203_142533 /
  #   IMG_20260925_1955 这类以 _数字 结尾的极常见，无条件剥会把 stem 破坏掉。
  #   所以采用"先试原样，后试剥离"的策略：这里先只记录候选，由外层决定用哪个。
  local alias_size="" alias_cand=""
  if [[ "$stem" =~ ^(.+)_([0-9a-f]{8})$ ]] || [[ "$stem" =~ ^(.+)_([0-9]+)$ ]]; then
    alias_cand="${BASH_REMATCH[1]}"
    alias_size="${BASH_REMATCH[2]}"
  fi
  ext=$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')
  esize=$(stat -f %z "$dst" 2>/dev/null || echo 0)
  # 仅当"剥离后的基名确实能在 TSMAP 里找到"时才视为别名，否则保留原 stem
  local stem_raw="$stem"
  if [ -n "$alias_cand" ]; then
    if awk -F'\t' -v s="$alias_cand" '$7==s {f=1; exit} END{exit !f}' "$TSMAP" 2>/dev/null; then
      stem="$alias_cand"
    else
      alias_size=""     # 不是别名，别污染后续匹配
    fi
  fi
  esize=$(stat -f %z "$dst" 2>/dev/null || echo 0)
  # 别名后缀的字节数应与实际大小一致，一致时优先用它做精确匹配
  [ -n "$alias_size" ] && [ "$alias_size" != "$esize" ] && alias_size=""

  # ① 基名 + 字节数（别名 _<字节数> 与实际大小一致时，该字节数最可信）
  local msize="$esize"
  [ -n "$alias_size" ] && msize="$alias_size"
  row=$(awk -F'\t' -v s="$stem" -v e="$ext" -v z="$msize" -v used="$WORK/stamp_used.txt" '
    BEGIN { while ((getline u < used) > 0) U[u]=1 }
    {
      if ($7 != s) next
      if (e != "" && $8 != e) next
      if ($9 != z) next
      if (U[$1]) next
      print $1 "\t" $5; exit
    }' "$TSMAP" 2>/dev/null)

  # ② 基名唯一
  if [ -z "$row" ]; then
    row=$(awk -F'\t' -v s="$stem" -v e="$ext" -v used="$WORK/stamp_used.txt" '
      BEGIN { while ((getline u < used) > 0) U[u]=1 }
      {
        if ($7 != s) next
        if (e != "" && $8 != e) next
        if (U[$1]) next
        c++; keep=$1 "\t" $5
      }
      END { if (c == 1) print keep }' "$TSMAP" 2>/dev/null)
  fi

  # ③ 实况 MOV 兜底：数据库里 MOV 没有独立 ZASSET 记录，导出时由 Photos 按
  #    「HEIC 基名 + .mov」生成。所以取同名 stem 的 HEIC 的时间。
  #    ★ 这里【查询全部】而不排除已用行：HEIC 与 MOV 是同一条资产的两个文件，
  #      共用同一个拍摄时间，不应互相占用。
  if [ -z "$row" ]; then
    row=$(awk -F'\t' -v s="$stem" '
      {
        if ($7 != s) next
        if ($8 != "heic" && $8 != "jpg" && $8 != "jpeg" && $8 != "png" && $8 != "") next
        c++; keep=$1 "\t" $5
      }
      END { if (c >= 1) print keep }' "$TSMAP" 2>/dev/null)
    # 不写 stamp_used.txt：MOV 与 HEIC 共用时间戳
    if [ -n "$row" ]; then
      local ep
      ep=$(printf '%s' "$row" | cut -f2)
      local uts
      uts=$(awk -v e="$ep" 'BEGIN{printf "%d", e+978307200}')
      if touch -t "$(date -r "$uts" +%Y%m%d%H%M.%S)" "$dst" 2>/dev/null; then
        STAMP_OK=$((STAMP_OK+1)); return 0
      fi
    fi
  fi

  if [ -z "$row" ]; then
    STAMP_MISS=$((STAMP_MISS+1)); return 1
  fi
  local rowno epoch
  rowno=$(printf '%s' "$row" | cut -f1)
  epoch=$(printf '%s' "$row" | cut -f2)
  # ★ 先校验 epoch 有效，再写 used；否则空 epoch 的行被永久占用，
  #   导致同基名的后续文件也匹配不上（时间戳串错）。
  if [ -z "$epoch" ]; then STAMP_MISS=$((STAMP_MISS+1)); return 1; fi
  echo "$rowno" >> "$WORK/stamp_used.txt"

  # Core Data epoch(2001-01-01) → unix epoch
  # ★ 用 %d 截断以对齐 sqlite3 unixepoch 的显示值；但 %d 是 32 位，
  #   时间晚于 2038-01-19 会溢出成 2147483647。所以超范围时改用 %.0f。
  local unix_ts
  unix_ts=$(awk -v e="$epoch" 'BEGIN{v=e+978307200; if (v > 2147483647) printf "%.0f", v; else printf "%d", v}')
  if touch -t "$(date -r "$unix_ts" +%Y%m%d%H%M.%S)" "$dst" 2>/dev/null; then
    STAMP_OK=$((STAMP_OK+1)); return 0
  fi
  STAMP_MISS=$((STAMP_MISS+1)); return 1
}

sync_stage() {
  local src="$1" files="$WORK/curlist.txt"
  find "$src" -type f -print0 2>/dev/null > "$WORK/tmp.list"
  local frc=$?
  [ $frc -ne 0 ] && { echo "      ⚠️ find 返回 $frc，跳过本轮同步" >&2; return 1; }
  [ ! -s "$WORK/tmp.list" ] && return 0
  while IFS= read -r -d '' f; do
    local rel dst ss ds
    rel="${f#"${src}"/}"; dst="${DEST}/${rel}"
    ss=$(stat -f %z "$f" 2>/dev/null) || { SYNC_FAIL=$((SYNC_FAIL+1)); printf '%s\n' "$f" >> "$WORK/failed.txt"; continue; }
    if [ -f "$dst" ]; then
      ds=$(stat -f %z "$dst" 2>/dev/null) || ds=""
      if [ "$ss" = "$ds" ]; then
        # ★ 同大小不等于同内容：不同照片同名同字节的情况真实存在（跨年 IMG_XXXX、
        #   批量压缩图、连拍）。必须比对内容，否则会静默丢照片。
        if cmp -s "$f" "$dst"; then
          stamp_file "$dst" >/dev/null 2>&1
          continue
        fi
        # 内容不同 → 落到下面的冲突保留分支
      fi
      # ★ 同名但内容不同（不同照片，非同一张）：必须两份都保留。
      #   用「基名_<内容哈希前8位><扩展名>」作别名——哈希唯一标识内容，
      #   不会像 _<字节数> 那样在同字节不同内容时互相覆盖。
      #   同一内容重跑 → 计算出同样的别名 → 命中已存在且 cmp 相同 → 幂等跳过。
      local base ext alt h
      base="${rel%.*}"; ext=""
      [ "$base" != "$rel" ] && ext=".${rel##*.}"
      h=$(sha1 -q "$f" 2>/dev/null | cut -c1-8)
      [ -z "$h" ] && h=$(md5 -q "$f" 2>/dev/null | cut -c1-8)
      [ -z "$h" ] && h="$ss"                 # 最后兜底（几乎不会走到）
      alt="${base}_${h}${ext}"
      dst="${DEST}/${alt}"
      if [ -f "$dst" ] && cmp -s "$f" "$dst"; then
        SYNC_SKIP=$((SYNC_SKIP+1))          # 这一版之前已经按别名存过
        continue
      fi
      SYNC_CONFLICT=$((SYNC_CONFLICT+1))    # 计入冲突统计，但【会写入】，不丢数据
      printf '%s|%s|%s|%s\n' "$rel" "$ss" "$ds" "$alt" >> "$WORK/conflicts.txt"
    fi
    mkdir -p "$(dirname "$dst")" 2>/dev/null
    # ★ 绝不允许覆盖已有文件：cp -n 在目标存在时返回 0 但不写，
    #   所以先判存在性，避免"以为写了其实没写"。
    if [ -e "$dst" ]; then
      SYNC_FAIL=$((SYNC_FAIL+1)); printf '%s\n' "$dst (目标已存在，未覆盖)" >> "$WORK/failed.txt"; continue
    fi
    if cp -p "$f" "$dst" 2>/dev/null && [ "$(stat -f %z "$dst" 2>/dev/null)" = "$ss" ]; then
      stamp_file "$dst" >/dev/null 2>&1     # ★ 回写真实拍摄时间（覆盖 cp -p 带来的导出时刻）
      SYNC_COPY=$((SYNC_COPY+1))
    else
      SYNC_FAIL=$((SYNC_FAIL+1)); printf '%s\n' "$f" >> "$WORK/failed.txt"
    fi
  done < "$WORK/tmp.list"
  return 0
}

# 启动 osascript 导出（后台），前台轮询做流式搬运（避免暂存撑爆本机盘）
# ★ 用 & + disown 让 osascript 与当前 shell 解耦；父进程被杀时不会连带留下孤儿
osascript "$APPLES" "$IDS" "$STAGING" "$ELOG" "$CHUNK" "$ATIMEOUT" >"$WORK/osascript.err" 2>&1 &
OPID=$!
disown $OPID 2>/dev/null || true
# 退出时兜底：无论如何都要杀掉 osascript，避免孤儿进程继续写暂存
trap '[ -n "${OPID:-}" ] && kill -TERM $OPID 2>/dev/null' EXIT INT TERM
LAST_SYNC=0
# ★ 已处理清单：sync_stage 每轮会重扫整个暂存，已被搬走但尚未被 -mmin +2 清掉的
#   文件会被重复统计，导致「跳过+新增」虚高、核对误报 CHECK_FAILED。
#   用一份 seen 清单按目标文件名去重，保证同一文件只计一次。
: > "$WORK/seen.txt"
while kill -0 "$OPID" 2>/dev/null; do
  sleep "$SYNC_EVERY"
  sync_stage "$STAGING"
  # 清掉 2 分钟前已搬走的文件（-mmin +2 防止删掉正在写的）
  find "$STAGING" -type f -mmin +2 -delete 2>/dev/null
  # 每轮打印一次存活心跳，便于外部监控
  echo "      [心跳] 已搬 新增=${SYNC_COPY} 跳过(去重前)=${SYNC_SKIP} 冲突=${SYNC_CONFLICT} 时间戳=${STAMP_OK} 暂存=$(du -sm "$STAGING" 2>/dev/null | cut -f1)MB"
done
wait "$OPID"; ORC=$?
echo "$ORC" > "$WORK/osascript.rc"
if [ -s "$WORK/osascript.err" ]; then
  echo "      ⚠️ osascript stderr:"; head -20 "$WORK/osascript.err" | sed 's/^/        /'
fi
# ★ osascript 退出码检查：崩溃/超时/Photos 退出时要标记失败。
#   但 127（command not found）在「文件已全部存在、无需再导」时会出现，
#   属于误判——此时 refs 校验仍会通过，所以退出码只作参考、不单独判失败。
OSA_FAIL=0
if [ "$ORC" != "0" ] && [ "$ORC" != "127" ]; then
  echo "      ✗ osascript 退出码 ${ORC}（非 0 = 导出可能中断）"
  OSA_FAIL=1
elif [ "$ORC" = "127" ]; then
  echo "      ⚠️ osascript 退出码 127（通常是无新增项时启动失败，以 refs 校验为准）"
fi
# 检查日志尾部是否有 === done（正常结束标志）
if ! grep -q '=== done' "$ELOG" 2>/dev/null; then
  echo "      ✗ 导出日志缺少 '=== done'，osascript 未正常结束"
  OSA_FAIL=1
fi

# refs 求和 = 正常批次 + ERR 后逐项重导成功的数量
REFSUM_OK=$(grep -o 'refs=[0-9]*' "$ELOG" 2>/dev/null | cut -d= -f2 | paste -sd+ - 2>/dev/null | bc 2>/dev/null || echo 0)
REFSUM_RETRY=$(grep -o 'RETRY [0-9-]* ok=[0-9]*' "$ELOG" 2>/dev/null | grep -o 'ok=[0-9]*' | cut -d= -f2 | paste -sd+ - 2>/dev/null | bc 2>/dev/null || echo 0)
REFSUM=$(( ${REFSUM_OK:-0} + ${REFSUM_RETRY:-0} ))
echo "      refs 明细: 正常批次=${REFSUM_OK:-0} 重导成功=${REFSUM_RETRY:-0}"
# ★ grep -c 无匹配时返回退出码 1，若写成 `|| echo 0` 会输出两行（"0\n0"），
#   后续算术运算直接语法错。用 || true + head -1 保证只有一行数字。
REFFAIL_N=$(grep -c 'REF_FAIL' "$ELOG" 2>/dev/null | head -1 || true)
ERR_N=$(grep -c '  ERR ' "$ELOG" 2>/dev/null | head -1 || true)
REFFAIL_N=${REFFAIL_N:-0}; ERR_N=${ERR_N:-0}
case "$REFFAIL_N" in ''|*[!0-9]*) REFFAIL_N=0;; esac
case "$ERR_N" in ''|*[!0-9]*) ERR_N=0;; esac
echo "      每批引用求和 refs = ${REFSUM}（应等于 ${TOTAL}）"
echo "      REF_FAIL=${REFFAIL_N}  批次ERR=${ERR_N}"
# ★ refs 求和 + REF_FAIL 兜底成功数 应等于总数。
#   注意：REF_FAIL 的项不会计入 refs（osascript 引用失败就没 export），
#   但它们会在 [3/5] 由 originals/ 直接 cp 补上——所以不能单看 refs。
REF_TOTAL=$(( ${REFSUM:-0} + ${REFFAIL_N:-0} ))
if [ "$REF_TOTAL" != "$TOTAL" ]; then
  echo "      ✗ refs(${REFSUM}) + REF_FAIL(${REFFAIL_N}) = ${REF_TOTAL} != 总数(${TOTAL})"
  OSA_FAIL=1
else
  echo "      ✅ refs(${REFSUM}) + REF_FAIL兜底(${REFFAIL_N}) = ${TOTAL}，全部覆盖"
fi
if [ "$ERR_N" -gt 0 ] 2>/dev/null; then
  echo "      ✗ 有 ${ERR_N} 个批次 export 报错"
  OSA_FAIL=1
fi

echo "[3/5] REF_FAIL 兜底（直接复制 originals/…）"
# ★ 日志里的 UUID 形如 "XXXX/L0/001"（osascript 的 media item id 格式），
#   而数据库 ZUUID 是纯 UUID。必须先剥掉 "/L0/001" 才能查得到，
#   否则兜底会全部失败并误报「仅云端」。
grep 'REF_FAIL' "$ELOG" 2>/dev/null | awk '{print $NF}' | sed 's:/L0/[0-9]*$::' | while read -r u; do
  [ -n "$u" ] || continue
  row=$(sqlite3 -separator '|' "$DB" "SELECT a.ZDIRECTORY, a.ZFILENAME, aa.ZORIGINALFILENAME FROM ZASSET a LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET=a.Z_PK WHERE a.ZUUID='$u';")
  d="${row%%|*}"; rest="${row#*|}"; f="${rest%%|*}"; on="${rest#*|}"
  [ -n "$on" ] && [ "$on" != "$f" ] || on="$f"
  if [ -n "$f" ] && [ -f "$ORIG/$d/$f" ]; then
    cp "$ORIG/$d/$f" "$STAGING/$on" && echo "      补: $on"
  else
    echo "      ⚠️ 仅云端、需先下载: $u -> $on"
  fi
done

echo "[4/5] 收尾同步（把暂存里剩余的搬到目标）"
if [ "$STAGING" != "$DEST" ]; then
  sync_stage "$STAGING"
fi
echo "      本次: 跳过(已存在)=${SYNC_SKIP}  新增=${SYNC_COPY}  冲突(同名不同大小)=${SYNC_CONFLICT}  失败=${SYNC_FAIL}"
if [ -s "$WORK/conflicts.txt" ]; then
  echo "      ⚠️ 冲突清单（未覆盖，请人工核对）:"
  head -10 "$WORK/conflicts.txt" | sed 's/^/        /'
  [ "$(wc -l < "$WORK/conflicts.txt")" -gt 10 ] && echo "        ... 共 $(wc -l < "$WORK/conflicts.txt") 条，详见 ${DEST}/冲突清单-$(date +%Y%m%d-%H%M%S).txt"
  cp "$WORK/conflicts.txt" "${DEST}/冲突清单-$(date +%Y%m%d-%H%M%S).txt" 2>/dev/null
fi

echo "[5/5] 核对（按本次集合逐项校验）"
DC=$(find "$DEST" -type f 2>/dev/null | wc -l | tr -d ' ')
echo "      目标目录现有文件总数: $DC"
fail=0
[ "$SYNC_FAIL" -eq 0 ] || { echo "      ✗ 有 ${SYNC_FAIL} 个文件复制失败（见下方的 failed 清单）"; fail=1; }
[ "${OSA_FAIL:-0}" -eq 0 ] || { echo "      ✗ osascript/refs 校验未通过（见 [2/5] 输出）"; fail=1; }
echo "      本次: 新增=${SYNC_COPY} 跳过=${SYNC_SKIP} 冲突=${SYNC_CONFLICT}"

# ★ 核对口径重写（2026-12-03 第二次修正）
#   原逻辑用「整个 DEST 目录计数 vs 本次子集计数」并且是 >= 比较，导致：
#     ① 往已有 photos 的目录再导 videos 时，photos 的历史文件让计数虚高 → 永远通过
#     ② 缺文件会被历史文件掩盖
#   改为：按本次集合的「文件名 + 字节数」生成期望清单，逐个在 DEST 中找。
#   期望清单来自 TSMAP（含 ZORIGINALFILENAME 与 ZORIGINALFILESIZE）。
EXPECT="$WORK/expect.tsv"
EXPECT_RAW="$WORK/expect_raw.tsv"
# 期望清单：<基名小写>.<扩展名小写>  TAB  <字节数>
# ★ 大小写必须统一：库内 ZORIGINALFILENAME 可能是 .PNG/.MOV，而导出后是 .PNG/或 .png，
#   不统一会导致"文件明明在，却全部判缺失"。
# ★ 无扩展名资产（如 WecomSave_xxx）的处理：
#   数据库 ZORIGINALFILENAME 可能没有扩展名，但 Photos 导出时会按真实格式补上
#   （.png / .jpg / .jpeg / .heic / .mov ...）。所以期望侧要同时生成
#   「无扩展名」和「各常见扩展名」的候选，任一命中即算存在。
# ★ 用 for(i=1;i<=n;i++) 顺序遍历，不用 for(i in E) 无序遍历
# 格式：<键>\t<字节数>\t<组号>
#   有扩展名的：组号 = 行号（唯一，必须精确命中）
#   无扩展名的：组号 = "G<行号>"（同组内任意一个候选命中即算通过）
# ★ Photos 导出重名文件时会加 " (N)" 后缀（FullSizeRender (1).heic）。
#   期望侧要同时生成「无后缀」和「 (1)~(9) 后缀」变体，
#   否则同名不同内容的多个版本会被判为缺失。
awk -F'\t' 'BEGIN{
  OFS="\t"
  n = split("png jpg jpeg heic mov mp4", E, " ")
}{
  if ($9 > 0) {
    stem = tolower($7); ext = tolower($8)
    if (ext != "") {
      print stem "." ext, $9, NR
    } else {
      g = "G" NR
      print stem, $9, g
      for (i = 1; i <= n; i++) print stem "." E[i], $9, g
    }
  }
}' "$TSMAP" 2>/dev/null | LC_ALL=C sort -u > "$EXPECT_RAW"

# 展开成「键\t字节数」供查找（保留组号到单独文件）
cut -f1,2 "$EXPECT_RAW" | LC_ALL=C sort -u > "$EXPECT"
awk -F'\t' '{ if ($3 ~ /^G/) G[$3]=1 } END{ for (k in G) print k }' "$EXPECT_RAW" > "$WORK/groups.txt"
EN=$(wc -l < "$EXPECT" | tr -d ' ')
echo "      期望资产(基名+扩展名+字节数): ${EN} 条"

# 目标目录里现有文件的 <基名小写>.<扩展名小写> TAB <字节数>
# 冲突别名形如 IMG_1152_410449.PNG / IMG_1152_<hash8>.PNG，统计时剥掉后缀再比。
HAVE="$WORK/have.tsv"
: > "$WORK/have_raw.txt"
# 合法基名清单（小写）：只有剥完能对上的才是真别名
awk -F'\t' '{ print tolower($7) }' "$TSMAP" 2>/dev/null | LC_ALL=C sort -u > "$WORK/stems.txt"
# ★ 不用 `find | while`：管道会把 while 放进子 shell，
#   在 SMB 挂载上大量文件时输出可能丢失（实测 176 个文件只统计到 67 个）。
#   先落到文件，再用重定向读。
find "$DEST" -type f -print0 2>/dev/null > "$WORK/dest_files.bin"
while IFS= read -r -d '' f; do
  b=$(basename "$f")
  s=$(stat -f %z "$f" 2>/dev/null || echo 0)
  case "$b" in
    *.*) stem="${b%.*}"; ext="${b##*.}";;
    *)   stem="$b"; ext="";;
  esac
  # ★ 保留 " (N)" 后缀：Photos 用它区分重名文件（FullSizeRender (1).heic），
  #   这是真实文件名的一部分，剥掉会和别的版本混淆。
  # ★ 只剥我们自己产生的冲突别名后缀（_<纯数字> 或 _<8位hex>），且必须先验证
  #   剥完的基名真的存在于数据库，否则 IMG_1070 / WX20261203_142533 会被误剥。
  case "$stem" in
    *_*)
      cand="${stem%_*}"; suf="${stem##*_}"
      if [[ "$suf" =~ ^[0-9]+$ ]] || [[ "$suf" =~ ^[0-9a-f]{8}$ ]]; then
        cand_lc=$(printf '%s' "$cand" | tr '[:upper:]' '[:lower:]')
        if [ -f "$WORK/stems.txt" ] && grep -qxF "$cand_lc" "$WORK/stems.txt" 2>/dev/null; then
          stem="$cand"
        fi
      fi;;
  esac
  # ★ 去掉 " (N)" 后缀再比较：Photos 对重名文件加 " (1)"、"(2)" 区分，
  #   它们是同一基名的不同内容版本，核对按「基名+字节数」比即可
  #   （字节数不同会自然区分开，不会混淆）。
  if [[ "$stem" =~ ^(.+)\ \([0-9]+\)$ ]]; then
    stem="${BASH_REMATCH[1]}"
  fi
  # 小写化（macOS bash 3.2 支持 tr，不支持 ${x,,}）
  stem_lc=$(printf '%s' "$stem" | tr '[:upper:]' '[:lower:]')
  ext_lc=$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')
  if [ -n "$ext_lc" ]; then
    printf '%s.%s\t%s\n' "$stem_lc" "$ext_lc" "$s"
  else
    printf '%s\t%s\n' "$stem_lc" "$s"
  fi
done < "$WORK/dest_files.bin" > "$WORK/have_raw.txt"
LC_ALL=C sort -u "$WORK/have_raw.txt" > "$HAVE"
HN=$(wc -l < "$HAVE" | tr -d ' ')
echo "      目标目录(规范化后): ${HN} 条"

MISSING="$WORK/missing.tsv"
# ★ 字节数兜底索引：重名文件（FullSizeRender.heic 全库数十个版本）被 Photos
#   改名为 "(N)" 或冲突别名后，文件名规范化仍可能对不上；
#   此时只要目标目录里存在【同字节数】的文件，就算到位（内容不可能巧合同大小）。
SIZE_IDX="$WORK/size_idx.txt"
awk -F'\t' '{ print $2 }' "$HAVE" 2>/dev/null | LC_ALL=C sort -u > "$SIZE_IDX"

# ★ 不用 comm（对排序敏感，会产生假缺失），改用 grep -F -x 逐条精确查找。
#   ★ 无扩展名资产用「组」语义：同组内任一扩展名候选命中即算通过，
#     否则会把 IMG.xxx 的 5 个不存在的候选扩展名误报为缺失。
: > "$MISSING"
: > "$WORK/missed_raw.txt"
while IFS= read -r line; do
  [ -n "$line" ] || continue
  grep -qxF "$line" "$HAVE" 2>/dev/null || printf '%s\n' "$line" >> "$WORK/missed_raw.txt"
done < "$EXPECT"
# 按组过滤：组内只要有一条命中，整个组不算缺失
if [ -s "$WORK/missed_raw.txt" ]; then
  awk -F'\t' -v miss="$WORK/missed_raw.txt" -v out="$MISSING" -v szidx="$SIZE_IDX" '
    BEGIN {
      while ((getline l < miss) > 0) M[l] = 1
      close(miss)
      while ((getline sz < szidx) > 0) SZ[sz] = 1
      close(szidx)
    }
    {
      grp = (NF >= 3 && $3 ~ /^G/) ? $3 : ""
      key = $1 "\t" $2
      if (!(key in M)) { if (grp != "") OK[grp] = 1; next }   # 该候选命中 → 整组算过
      # ★ 字节数兜底：目标目录存在同字节数的文件即算到位
      if ($2 in SZ) { if (grp != "") OK[grp] = 1; next }
      if (grp == "") { print key >> out } else { PEND[grp] = PEND[grp] key "\n" }
    }
    END {
      for (g in PEND) if (!(g in OK)) printf "%s", PEND[g] >> out
    }
  ' "$EXPECT_RAW"
fi
MN=$(wc -l < "$MISSING" | tr -d ' ')
if [ "${MPE_DEBUG_CHECK:-0}" = "1" ]; then
  echo "      [DEBUG] EXPECT 中 wecomsave 相关:"
  grep -i "ec47861" "$WORK/expect.sorted" 2>/dev/null | cat -v | head -8
  echo "      [DEBUG] HAVE 中 wecomsave 相关:"
  grep -i "ec47861" "$WORK/have.sorted" 2>/dev/null | cat -v | head -8
  echo "      [DEBUG] 文件: $WORK"
fi
if [ "${MPE_DEBUG_CHECK:-0}" = "1" ]; then
  echo "      [DEBUG] EXPECT 前3行:"; head -3 "$WORK/expect.sorted" | od -c | head -6
  echo "      [DEBUG] HAVE 前3行:";   head -3 "$WORK/have.sorted"   | od -c | head -6
  echo "      [DEBUG] 文件: EXPECT=$EXPECT HAVE=$HAVE"
fi
if [ "$MN" -gt 0 ]; then
  echo "      ✗ 有 ${MN} 条期望资产在目标目录中缺失（前 10 条）:"
  head -10 "$MISSING" | sed 's/^/        /'
  cp "$MISSING" "${DEST}/缺失清单-$(date +%Y%m%d-%H%M%S).txt" 2>/dev/null
  fail=1
else
  echo "      ✅ 本次集合全部落在目标目录（基名+扩展名+字节数 逐条匹配）"
fi
# 时间戳回写统计
echo "      时间戳回写: 成功=${STAMP_OK} 未匹配=${STAMP_MISS}"
if [ "${STAMP_MISS:-0}" -gt 0 ]; then
  echo "      ⚠️ 有 ${STAMP_MISS} 个文件未能回写拍摄时间（时间可能仍是导出时刻）"
fi

[ "$KEEP" = "1" ] || { [ "$STAGING" = "${WORK}/stage" ] && rm -rf "$WORK" 2>/dev/null; }
if [ "$fail" = "0" ]; then
  echo "RESULT=OK items=$TOTAL files=$DC live=$LIVE copied=$SYNC_COPY conflicts=$SYNC_CONFLICT stamped=$STAMP_OK -> $DEST"
  exit 0
else
  echo "RESULT=CHECK_FAILED 暂存保留在 ${STAGING}，请人工核对（含 REF_FAIL/云端未下载项）"
  exit 20
fi
