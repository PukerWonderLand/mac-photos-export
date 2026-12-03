# 使用手册

---

## 参数完整列表

### 集合选择（三选一）

| 参数 | 说明 |
|---|---|
| `--kind CAT` | 按类别：`photos` / `live` / `screenshots` / `videos` |
| `--start` + `--end` | 日期区间，`YYYY-MM-DD`，**必须成对** |
| `--album NAME` | 按相册名 |

`--kind` 可与 `--start/--end` 组合（按类别 + 日期收窄），但不能与 `--album` 组合。

### 类别定义

| kind | SQL 条件 | 内容 |
|---|---|---|
| `photos` | `ZKIND=0 AND COALESCE(ZKINDSUBTYPE,-1) NOT IN (2,10)` | 普通照片，排除实况和截图 |
| `live` | `ZKINDSUBTYPE=2` | 实况（导出成 HEIC+MOV 一对） |
| `screenshots` | `ZKINDSUBTYPE=10` | 系统截图 |
| `videos` | `ZKIND=1 AND COALESCE(ZKINDSUBTYPE,-1)<>2` | 视频，排除实况的 MOV |

### 路径与行为

| 参数 | 默认 | 说明 |
|---|---|---|
| `--dest DIR` | 必填 | 目标目录。**不能与 `--staging` 相同** |
| `--staging DIR` | 临时目录 | 本地暂存。先落本地再搬目标，更稳且可续跑 |
| `--chunk N` | 30 | 每批 export 的项数 |
| `--sync-every SEC` | 60 | 流式搬运间隔（秒） |
| `--timeout SEC` | 21600 | AppleEvent 超时（6 小时） |
| `--keep-staging` | 关 | 保留暂存目录 |

---

## 退出码

| 码 | 含义 |
|---:|---|
| 0 | 成功（`RESULT=OK`） |
| 2 | 参数错误 |
| 3 | 环境错误（找不到照片库 / 目标不可写） |
| 4 | 相册不存在 |
| 5 | Photos 不响应 AppleScript |
| 20 | 核对失败（`RESULT=CHECK_FAILED`） |

---

## 日志格式

```
[0/5] 预检 Photos 是否响应 AppleScript …
      Photos 就绪，库内项目数 59377
[1/5] 取 id 列表
      项目数: 42
      其中实况照片(Live Photo): 0
      时间戳映射: 42 条（按键：文件名+字节数，可精确处理重名）
[2/5] osascript 分块导出原图 → 暂存 …
      [心跳] 已搬 新增=42 跳过=0 冲突=0 时间戳=42 暂存=0MB
      每批引用求和 refs = 42（应等于 42）
      REF_FAIL=0  批次ERR=0
[3/5] REF_FAIL 兜底（直接复制 originals/…）
[4/5] 收尾同步（把暂存里剩余的搬到目标）
      本次: 跳过(已存在)=0  新增=42  冲突=0  失败=0
[5/5] 核对（按本次集合逐项校验）
      目标目录现有文件总数: 42
      期望资产(基名+扩展名+字节数): 42 条
      目标目录(规范化后): 42 条
      ✅ 本次集合全部落在目标目录（基名+扩展名+字节数 逐条匹配）
      时间戳回写: 成功=42 未匹配=0
RESULT=OK items=42 files=42 live=0 copied=42 conflicts=0 stamped=42
```

### 关键字段

| 字段 | 含义 | 正常值 |
|---|---|---|
| `refs` | 每批 export 的项数求和 | **必须等于项目数** |
| `REF_FAIL` | AppleScript 引用失败的项数 | 0（有兜底） |
| `stamped` | **成功回写拍摄时间的文件数** | **必须接近 files** |
| `conflicts` | 同名不同内容的冲突数 | 少量正常，会改名保留 |

---

## 幂等与续跑

### 幂等

同一命令重跑：
- 目标已有**同名同内容**（`cmp -s` 相同）→ 跳过，不重复写
- 目标已有**同名不同内容** → 改名保留两份（`基名_<哈希8位>.扩展名`）

### 续跑

中断后直接重跑同一命令即可。已导出的会跳过，缺的会补上。

### 中断风险

| 情况 | 后果 | 处理 |
|---|---|---|
| `kill -9` | 暂存残留 | 手动清 `/var/folders/*/*/T/tmp.*` |
| Ctrl+C | osascript 延迟退出 | 等当前批跑完 |
| NAS 断开 | 同步失败 | 重跑会补 |

---

## 时间戳回写

### 原理

导出后按 `Photos.sqlite` 的 `ZDATECREATED` 回写文件 mtime。

### 匹配优先级

| # | 键 | 说明 |
|---|---|---|
| ① | 基名 + 字节数 | 主力，能处理重名 |
| ② | 基名唯一 | 库里只有 1 条时直接命中 |
| ③ | 同名 HEIC | 实况 MOV 兜底 |

### 精度

精确到秒，与 `sqlite3 unixepoch` 显示值一致。

### 失败处理

`stamped` 远小于 `files` 时：
- 检查库里是否真有这些资产
- 检查基名是否被误剥（见 [001](troubleshooting/001-timestamps-lost.md) 第五节）

---

## 冲突处理

### 什么算冲突

同名（相对路径相同）+ **字节数不同**。

### 怎么处理

改名保留两份：`<基名>_<内容哈希前8位><扩展名>`

```
IMG_1152.PNG        ← 原有
IMG_1152_a1b2c3d4.PNG  ← 新导出（内容不同）
```

同时写入 `${DEST}/冲突清单-<时间>.txt`。

### 为什么用哈希

早期用 `_<字节数>` 作后缀，问题是：**同字节数不同内容的文件会互相覆盖**。

改用内容哈希（sha1 前 8 位）后唯一。

---

## 磁盘管理

### 检查空间

```bash
df -h /System/Volumes/Data
```

### 回收

```bash
./scripts/mac_evict_originals.sh --dest "/Volumes/NAS/icloud"
```

详见 [006](troubleshooting/006-disk-full.md)。

---

## 从 Linux 远程调用

```bash
export MPE_HOST=mac.example.lan
export MPE_USER=youruser
export MPE_PASS_FILE=~/.config/mpe/pass   # 或用 SSH 公钥
bash scripts/mpe-remote.sh --start 2026-12-01 --end 2026-12-31 --dest /path/out
```

**安全提示**：推荐用 SSH 公钥认证，不设 `MPE_PASS_FILE`。
