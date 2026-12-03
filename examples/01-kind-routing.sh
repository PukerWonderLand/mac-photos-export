#!/bin/bash
# 按类别分别导出到四个目录（推荐用法）
# 四类分开的好处：可独立验收、失败可隔离、不用一次跑几小时
set -euo pipefail

BASE="/Volumes/NAS/icloud"     # ← 改成你的目标根目录
START="${1:-2026-12-01}"
END="${2:-2026-12-31}"
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/mac_export_photos.sh"

for kind in screenshots photos live videos; do
  case "$kind" in
    screenshots) dir="screenshot"  ;;
    photos)      dir="photos"      ;;
    live)        dir="photos_live" ;;
    videos)      dir="films"       ;;
  esac
  echo "========== $kind -> $BASE/$dir =========="
  bash "$SCRIPT" --kind "$kind" --start "$START" --end "$END" --dest "$BASE/$dir"
done
