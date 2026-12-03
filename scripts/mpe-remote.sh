#!/bin/bash
# mpe-remote —— 从 Linux/NAS 远程调用 macOS 上的照片导出（mac_export_photos.sh）
#
# 用法：
#   export MPE_HOST=mac.example.lan          # 必填：Mac 的地址
#   export MPE_USER=youruser                 # 默认：当前用户名
#   export MPE_PASS_FILE=~/.config/mpe/pass  # 推荐：密码从文件读（chmod 600）
#   #   或用 SSH 公钥认证（最佳），此时不需要 MPE_PASS_FILE
#   bash mpe-remote.sh --start 2026-12-01 --end 2026-12-31 --dest "/Users/you/Mounts/NAS/icloud/photos"
#
# 安全检查（开源版本）：
#   1. 不再硬编码任何主机/用户名/口令
#   2. 不再关闭 StrictHostKeyChecking（首次连接请手动确认指纹）
#   3. 密码只从文件或环境变量读，且不回显
set -euo pipefail

: "${MPE_HOST:?必须设置 MPE_HOST（目标 Mac 的地址）}"
MPE_USER="${MPE_USER:-$USER}"
MPE_PASS_FILE="${MPE_PASS_FILE:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/mac_export_photos.sh"

[ -f "$SCRIPT" ] || { echo "错误：找不到 ${SCRIPT}" >&2; exit 2; }

SSH_OPTS=(-o ConnectTimeout=10)
if [ -n "$MPE_PASS_FILE" ]; then
  [ -r "$MPE_PASS_FILE" ] || { echo "错误：无法读取密码文件 ${MPE_PASS_FILE}" >&2; exit 2; }
  perm=$(stat -c %a "$MPE_PASS_FILE" 2>/dev/null || stat -f %Lp "$MPE_PASS_FILE" 2>/dev/null || echo 644)
  [ "$perm" = "600" ] || echo "⚠️ 密码文件权限是 ${perm}，建议 chmod 600" >&2
  command -v sshpass >/dev/null || { echo "错误：需要 sshpass（或用 SSH 公钥认证并去掉 MPE_PASS_FILE）" >&2; exit 2; }
  sshpass -f "$MPE_PASS_FILE" ssh "${SSH_OPTS[@]}" "${MPE_USER}@${MPE_HOST}" 'bash -s' -- "$@" < "$SCRIPT"
else
  # 公钥认证（推荐）
  ssh "${SSH_OPTS[@]}" "${MPE_USER}@${MPE_HOST}" 'bash -s' -- "$@" < "$SCRIPT"
fi
