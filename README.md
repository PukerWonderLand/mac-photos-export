# mac-photos-export

把 Mac「照片」App 里的 iCloud 原图导出到 NAS —— **拍摄时间、实况配对照样、分类正确**。

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS-lightgrey.svg)]()

---

## 为什么需要它

用 Finder 拖拽或直接 `cp` 导出 iCloud 照片，会遇到三个真实问题：

| 问题 | 后果 |
|---|---|
| **拍摄时间丢失** | `osascript export` 不写 mtime，PNG 截图/微信图片本身无 EXIF → 导入 Immich 后全挤在同一天 |
| **重名文件撞车** | 同名不同日期的照片（如 9 个 `IMG_7175.HEIC`）无法区分 |
| **本地盘写满** | iCloud 优化存储下，导出会触发大量云端下载，Photos 下载后不清`

本工具解决这三个问题。

---

## 快速开始

### 1. 前置条件

- macOS（已在 27.0 实测）
- 「照片」App 已登录 iCloud
- 终端需要有**完全磁盘访问**权限（系统设置 → 隐私与安全性 → 完全磁盘访问）

### 2. 拿到脚本

```bash
git clone https://github.com/<you>/mac-photos-export.git
cd mac-photos-export
```

或直接下载单文件：
```bash
curl -LO https://github.com/<you>/mac-photos-export/releases/latest/download/mac_export_photos.sh
chmod +x mac_export_photos.sh
```

### 3. 导出

```bash
# 按类型 + 日期区间导出
./scripts/mac_export_photos.sh \
  --kind photos \
  --start 2026-12-01 \
  --end 2026-12-31 \
  --dest "/Volumes/NAS/icloud/photos"
```

看到 `RESULT=OK` 即成功。

---

## 三种用法

### 按类别全量导出（推荐）

```bash
# 普通照片
--kind photos       --dest .../icloud/photos

# 实况照片（导出成 HEIC + MOV 一对）
--kind live         --dest .../icloud/photos_live

# 系统截图
--kind screenshots  --dest .../icloud/screenshot

# 视频（不含实况的 MOV）
--kind videos       --dest .../icloud/films
```

### 按日期区间

```bash
--start 2026-12-01 --end 2026-12-31 --dest /path/to/out
```

### 按相册

```bash
--album "旅行" --dest /path/to/out
```

---

## 参数速查

| 参数 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `--dest DIR` | ✅ | — | 目标目录，**不能与 `--staging` 相同** |
| `--kind CAT` | — | — | `photos` / `live` / `screenshots` / `videos` |
| `--start` / `--end` | — | — | `YYYY-MM-DD`，**必须成对** |
| `--album NAME` | — | — | 相册名（与 `--start/--end` 二选一） |
| `--staging DIR` | — | 临时目录 | 本地暂存，先落本地再搬目标更稳 |
| `--chunk N` | — | 30 | 每批 export 项数 |
| `--sync-every SEC` | — | 60 | 流式搬运间隔 |
| `--timeout SEC` | — | 21600 | AppleEvent 超时 |
| `--keep-staging` | — | — | 保留暂存目录 |

---

## 空间回收（全量导出必读）

iCloud 优化存储下，导出会触发云端下载到 `originals/`，Photos **下载后不清理**。

**全量导出 237 GB 而 Mac 可能只有 125 GB 可用 → 必然写满盘。**

用配套脚本安全回收：

```bash
# 预览会删哪些
./scripts/mac_evict_originals.sh --dest "/Volumes/NAS/icloud"

# 执行（只删「NAS 已有同名同字节数副本」的本地原图）
./scripts/mac_evict_originals.sh --dest "/Volumes/NAS/icloud" --apply --min-free 30
```

**原理**（已实测）：删除 `originals/` 里的文件后，Photos 需要时会从 iCloud 自动重新下载，大小完全一致。

**安全保证**：
- 只删目标目录已有同名同字节数副本的文件
- 不碰数据库和其他目录
- 跳过 2 分钟内修改过的文件（可能正在写入）

---

## 如何验证导出正确

```bash
# 1. 扩展名逐类对齐（与数据库比对）
sqlite3 ~/Pictures/Photos\ Library.photoslibrary/database/Photos.sqlite \
  "SELECT count(*) FROM ZASSET WHERE ZKINDSUBTYPE=10 AND ZTRASHEDSTATE=0;"
find /path/to/out -iname "*.png" | wc -l

# 2. 抽查 3 个文件的时间戳
mdls -name kMDItemContentCreationDate /path/to/out/IMG_1051.PNG

# 3. 实况配对检查（HEIC 与 MOV 数量应相等）
ls /path/to/photos_live/*.HEIC | wc -l
ls /path/to/photos_live/*.mov  | wc -l
```

---

## 脚本输出的 RESULT 行

```
RESULT=OK items=23 files=23 live=0 copied=23 conflicts=0 stamped=23
```

| 字段 | 含义 |
|---|---|
| `items` | 本次选中的资产数 |
| `files` | 目标目录文件总数 |
| `live` | 其中实况照片数 |
| `copied` | 本次新增文件数 |
| `conflicts` | 同名不同内容的冲突数（都已保留，改了名） |
| `stamped` | **成功回写拍摄时间的文件数** ← 关键指标 |

**`RESULT=CHECK_FAILED` 时不要忽略** —— 说明有资产没落到目标目录。

---

## 常见问题

| 症状 | 原因 | 处理 |
|---|---|---|
| 所有照片一个日期 | 时间戳未回写 | 检查 `stamped=` 是否为 0；见 [troubleshooting/001](docs/troubleshooting/001-timestamps-lost.md) |
| 实况只有 HEIC 没 MOV | 用了 `--kind videos` | 改用 `--kind live` |
| 少几个文件 | `REF_FAIL`（云端未下载） | 看日志 `[3/5]` 段；重跑会自动重试 |
| `RESULT=CHECK_FAILED` | 有资产未落盘 | 看「缺失清单」文件，逐条排查 |
| 磁盘满 | 云端下载堆积 | 用 `mac_evict_originals.sh` 回收 |

更多见 [docs/troubleshooting/](docs/troubleshooting/)。

---

## 文档

- [docs/usage.md](docs/usage.md) — 完整参数、退出码、日志格式
- [docs/photos-db-schema.md](docs/photos-db-schema.md) — Photos.sqlite 表结构
- [docs/troubleshooting/](docs/troubleshooting/) — 问题详解（含走过的弯路）
- [docs/architecture.md](docs/architecture.md) — 内部实现

---

## 已知限制

- 只在 macOS 上运行（依赖 `osascript` 和 Photos.app）
- 不写入 EXIF，只回写文件 mtime
- 实况的 MOV 在 Photos 数据库里没有独立记录，时间取自配对的 HEIC

---

## License

[MIT](LICENSE)

本项目与 Apple 无关联，仅使用 Photos.app 公开的 AppleScript 接口和 SQLite 数据库文件。
