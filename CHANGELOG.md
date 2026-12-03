# Changelog

格式基于 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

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
