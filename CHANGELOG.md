# Changelog

格式基于 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]


## [1.3.0] - 2026-12-04

完成 2025–2026 两年全量导出（24 个月 / 30,980 个资产）。

### Added
- `verify_all_months.py`：一次性批量校验多个年份的所有月份。
  目录只扫描一遍，按月份分组比对，比逐月调用 `verify_month.py` 快 20 倍以上。

### Verified
2025-01 ~ 2026-12 共 24 个月，**30,980/30,980 全部 100% 落位**：

| 年份 | 资产数 | 落位 |
|---|---:|---|
| 2025 | 13,827 | ✅ 100% |
| 2026 | 17,153 | ✅ 100% |

### Fixed（过程中发现）
- **`cal` 命令提取月末日期失败**：macOS 的 `cal` 最后一行是空行，
  `cal 6 2025 | tail -1 | awk '{print $NF}'` 取不到日期，导致 `--end` 为空、
  查询返回 0 条。改用固定月末天数表（含闰年判断）。
- **`ZCLOUDLOCALSTATE` 字段不可信**：记录「本地有」61,226 个，
  实际 originals 只有 9,574 个文件。判断文件是否在本地要用
  「数据库映射 + 文件是否存在」。
- **仅云端的资产导出时会失败**：AppleScript 引用返回 OK 但导出为空。
  需要对单个 UUID 重新触发，触发后 Photos 会自动从云端下载。

## [1.2.0] - 2026-12-04

按月批量导出 2026 年全年数据（17,140 个资产）时的实战修复。

### Fixed
- **脚本内部核对误报缺失**：加字节数兜底索引。重名文件（`FullSizeRender.heic`
  全库数十个版本）被 Photos 改名为 `(N)` 或冲突别名后，文件名规范化仍可能对不上，
  此时只要目标目录存在同字节数文件即算到位。
- **`osascript` 退出码 127 误判失败**：文件已全部存在、无新增项时 osascript
  启动会返回 127（command not found），但 `refs` 校验仍通过。改为 127 只告警。

### Added
- `verify_month.py --dump-missing`：输出缺失清单（TSV: uuid/目录/文件名/字节数），
  供精确补导使用
- `verify_month.py` 增加字节数兜底匹配，与导出脚本口径一致

### Verified
2026 年 12 个月全量导出，NAS 落位率均为 100%：

| 月份 | 资产数 | 落位 |
|---|---:|---|
| 2026-01 | 2,573 | ✅ 100% |
| 2026-02 | 1,645 | ✅ 100% |
| 2026-03 | 924 | ✅ 100% |
| 2026-04 | 804 | ✅ 100% |
| 2026-05 | 1,562 | ✅ 100% |
| 2026-06 | 1,783 | ✅ 100% |
| 2026-07 | 1,484 | ✅ 100% |
| 2026-08 | 1,686 | ✅ 100% |
| 2026-09 | 1,298 | ✅ 100% |
| 2026-10 | 1,913 | ✅ 100% |
| 2026-11 | 1,351 | ✅ 100% |
| 2026-12 | 117 | ✅ 100% |
| **合计** | **17,140** | **100%** |


### Immich 后台队列调优（实战经验）

导出后 Immich 需要生成缩略图才能显示，默认配置下极慢（实测 7 个/分钟）。
原因不是 CPU 不够，而是**多个队列并发抢占**：

```
thumbnailGeneration: active=3   ← 只有 3 个 worker
metadataExtraction:  active=5   ← 抢 5 个
faceDetection:       active=2   ← 抢 2 个
facialRecognition:   active=1
smartSearch:         active=2
ocr:                 active=1
────────────────────────────────
9 个 active，thumbnail 只占 1/3
```

**调优步骤**：

```python
import requests
B="http://127.0.0.1:2283"
T=requests.post(B+"/api/auth/login", json={...}).json()["accessToken"]
H={"Authorization":"Bearer "+T}

# 1. 暂停非必要队列
for q in ["faceDetection","facialRecognition","ocr","smartSearch",
          "duplicateDetection","videoConversion"]:
    requests.put(B+f"/api/jobs/{q}", json={"command":"pause"}, headers=H)

# 2. 提高 thumbnail 并发（6 核机器设 6）
c = requests.get(B+"/api/system-config", headers=H).json()
c["job"]["thumbnailGeneration"]["concurrency"] = 6
requests.put(B+"/api/system-config", json=c, headers=H)
```

**提速效果**：7 个/分钟 → **570 个/分钟**（80 倍）

**⚠️ 重要陷阱**：不要暂停 `metadataExtraction`！
缩略图生成依赖元数据，暂停后会出现 `not found in database or missing metadata`，
任务全部失败但队列显示完成。正确顺序是：

```
① 先让 metadataExtraction 跑完
② 再让 thumbnailGeneration 跑
③ 最后恢复其他队列（人脸、OCR、智能搜索）
```

### 实战经验
- **磁盘必须边导边回收**：iCloud 下载到 `originals/` 后不自动清理，
  半年数据就吃掉 65 GB。用 `mac_evict_originals.sh` 每批后回收
  （实测一次回收 4,183 个文件释放 15 GB）。
- **重名文件是最大的坑**：`FullSizeRender.heic`、`IMG_7175.HEIC` 这类
  全库数十个同名版本，Photos 导出时用 `(N)` 区分，序号与传入顺序无关，
  必须用「文件名 + 字节数」双判据。

## [1.1.0] - 2026-12-04

实战导出 2026 年 11 月全部数据（1,351 个资产）时暴露并修复的 6 个致命 bug。
这些缺陷会导致**文件静默丢失但脚本报 `RESULT=OK`**，属于最危险的一类。

### Fixed
- **`REF_FAIL` 兜底全部失败**：日志里的 UUID 形如 `XXXX/L0/001`（osascript 的 media item id
  格式），而数据库 `ZUUID` 是纯 UUID。未剥离 `/L0/001` 导致 SQL 查不到、兜底永远走「仅云端」
  分支。实测影响 4 个文件。
- **整批 export 失败后整批丢弃**：AppleScript 的 `on error` 只写日志不重试，一个坏项导致该批
  30 个文件全部丢失。改为**逐项重导**，成功的计入 `RETRY ... ok=N`。
- **`grep -c` 输出两行导致算术语法错误**：无匹配时 `grep -c` 返回退出码 1，`|| echo 0` 会
  额外输出一行，`$(( ))` 直接报 `syntax error`。改为 `| head -1 || true` + 数字校验。
- **`find | while` 管道丢失输出**：在 SMB 挂载上大量文件时，管道中的 `while` 输出不完整
  （实测 176 个文件只统计到 67 个）。改为先落文件再重定向读。
- **无扩展名资产永远判缺失**：`WecomSave_xxx` 这类无后缀文件名，期望侧拼出 `名.` 带尾点，
  与实际 `名.png` 对不上。改为生成常见扩展名候选。
- **`comm` 排序敏感产生假缺失**：两侧内容完全相同却报 100+ 条缺失。改用 `grep -F -x` 逐条查找。
- 同大小不同内容被误判为重复（改用 `cmp -s` 比对内容）
- 冲突别名改名为 `_<内容哈希>` 而非 `_<字节数>`，避免同字节不同内容互相覆盖
- 别名剥离前先验证基名存在，避免 `IMG_1166.PNG` 被误剥成 `IMG.PNG`
- `stamp_used` 记录写在空值检查之前导致时间戳错配
- 2038 年后时间戳溢出（`%d` 转 `%.0f`）

### Added
- `RETRY` 日志行：记录整批失败后逐项重导的成功数
- `refs` 求和现在等于「正常批次 + 重导成功」

### Verified
- 2026 年 11 月全量导出：截图 296、照片 151、实况 827、视频 77 = **1,351 个资产**
- NAS 落位：1,351/1,351（**100%**，零错位、零缺失）
- 时间戳：全部回写并与数据库逐条比对，**精确到秒**
- Immich：时间线 1,599 个全部有缩略图，100% 可显示

## [1.0.0] - 2026-12-03

首个公开版本。功能等价于内部使用的 `mac_export_photos.sh`。

### Added
- 按类别导出：`--kind photos|live|screenshots|videos`
- 按日期区间导出：`--start` / `--end`
- 按相册导出：`--album`
- **拍摄时间回写**：从 `Photos.sqlite` 取真实时间，用 `touch` 写回文件 mtime
- 重名文件处理：按「基名 + 字节数」精确匹配，9 个同名版本全部命中
- 冲突保留：同名不同内容改名 `<基名>_<哈希8位>.扩展名`，两份都留
- 流式搬运：导出中定期把暂存搬到目标，防本机盘撑爆
- **磁盘回收脚本** `mac_evict_originals.sh`：删本地原图释放空间（Photos 会按需重下载）
- 远程调用脚本 `mpe-remote.sh`

### Fixed
- `osascript export` 不写 mtime 导致照片全挤在同一天
- 同大小不同内容被误判为重复而丢文件（改用 `cmp -s`）
- osascript 退出码不检查导致「漏导也报 OK」
- 核对逻辑用整个目录比子集导致永远通过（改为逐项校验）
- 别名误剥把 `IMG_1166.PNG` 剥成 `IMG.PNG`
- `stamp_used` 在空值检查前写入导致时间戳错配
- 2038 年后时间戳溢出

### Known Issues
- `REF_FAIL` 兜底失败时只打印警告，不改变退出码（见 [003](docs/troubleshooting/003-ref-fail.md)）
- `--kind live` 未包含 `ZKINDSUBTYPE=103`（视频实况）
