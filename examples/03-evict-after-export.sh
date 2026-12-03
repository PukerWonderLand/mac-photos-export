#!/bin/bash
# 导出后回收磁盘（全量导出必用）
# 场景：iCloud 全量 237 GB 而 Mac 只有 125 GB 可用，不清理必然写满
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/mac_evict_originals.sh"
BASE="/Volumes/NAS/icloud"

# 先预览会删什么
bash "$SCRIPT" --dest "$BASE"

# 确认无误后执行，保留 30GB 可用空间
# bash "$SCRIPT" --dest "$BASE" --apply --min-free 30
