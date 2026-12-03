#!/bin/bash
# 按相册导出（相册名含空格/&/( 时要加引号）
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/mac_export_photos.sh"

bash "$SCRIPT" --album "旅行" --dest "/Volumes/NAS/老相册/旅行"
