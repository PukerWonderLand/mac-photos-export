# 002 · 实况照片的存储、配对与显示机制

> 症状：实况照片只有 HEIC 没有 MOV；或 MOV 有了但时间对不上；或 Immich 里数出来的数量比照片多
> 严重度：🟡 中（不影响导出，影响理解与核对）
> 状态：✅ 机制说明（时间戳配对曾有一处 bug，已修复）

---

## 一、症状

几种常见的「看起来像 bug」的现象：

```bash
# ① 目标目录里文件数是照片数的两倍
ls /path/to/photos_live/*.HEIC | wc -l   # 35
ls /path/to/photos_live/*.mov  | wc -l   # 35

# ② Immich 时间线上只看到 35 张，数据库里却检出 70 条左右
# ③ 抽查 MOV，发现它的时间与旁边同名的 HEIC 不一致
```

对应结论（先说答案）：

| 现象 | 是不是 bug |
|---|---|
| 实况存成 HEIC + MOV 两个文件 | ❌ 不是，这是 Photos 的存储方式 |
| 70 个文件 = 35 张实况 | ❌ 不是，1 张实况 = 2 个文件 |
| Immich 时间线只显示 1 个格子 | ❌ 不是，MOV 被标记为 hidden |
| Immich 记录数 = 可见 + hidden | ❌ 不是，hidden 的 MOV 也是独立记录 |
| **MOV 的时间与同名 HEIC 不一致** | ✅ **是**，见第五节踩坑记录 |

---

## 二、根因（存储 / 配对 / 显示三层）

### 2.1 存储层：一张实况 = 两个独立文件

Photos 把实况照片拆成两个**独立文件**落在磁盘上：

```
IMG_1053.HEIC   ← 静态图
IMG_1053.mov    ← 约 2 秒的动态部分
```

它们**不是**一个文件里的两路数据，导出后在 NAS 上就是两个普通文件。

### 2.2 配对层：MOV 在 `ZASSET` 里没有独立记录

这是理解整个机制的关键：

| 事实 | 含义 |
|---|---|
| `ZASSET` 里只有实况的**图片**那一行（`ZKINDSUBTYPE=2`） | 库里「1 条资产」 |
| MOV **没有**独立的 `ZASSET` 记录 | 库里查不到它 |
| 导出时由 Photos 按「**HEIC 基名 + `.mov`**」**自动生成** | 导出文件比库内记录多一倍 |

因此：

- **项目数（items）= 库里的资产数 = HEIC 数**，不含 MOV
- **导出文件数 ≈ HEIC 数 × 2**
- 时间戳回写时，MOV 在映射表里找不到自己 → **必须取同名 HEIC 的时间**

`--kind live` 用的 SQL 条件就是图片那一行的标记：

```sql
-- --kind live
... AND a.ZKINDSUBTYPE=2
```

### 2.3 显示层：Immich 用 `livePhotoVideoId` 把两张「粘」成一张

Immich 把 HEIC 与 MOV 各作为一条**独立记录**入库，再用 `livePhotoVideoId` 关联：

| 记录 | type | visibility | livePhotoVideoId |
|---|---|---|---|
| `IMG_1098.HEIC` | `IMAGE` | **`timeline`** | → 指向 MOV 记录的 ID |
| `IMG_1098.mov` | `VIDEO` | **`hidden`** | `None` |

于是：

- 时间线上**只显示 1 个格子**（HEIC）
- 点开后长按，Immich 按 `livePhotoVideoId` 去调 MOV 播放约 2 秒动态
- MOV 那条记录因为 `visibility=hidden`，不单独出现在时间线上

### 2.4 数量账怎么算

Immich 数据库里数出来的记录数，和「你肉眼看到的照片数」差一倍，是正常的：

```
146 个数据库记录 = 111 可见 + 35 hidden（实况 MOV）
```

12 月实测一致：

| 口径 | 数量 |
|---|---:|
| 实况项目数（`ZKINDSUBTYPE=2`） | 35 |
| NAS 上导出文件 | 70（35 HEIC + 35 MOV） |
| Immich 记录 | 111 可见 + 35 hidden = 146 |

> 说明：146 这一组数字的统计范围（整库 / 本次导出集合）**未明确**，数字本身是实测值。

---

## 三、解决方案

### 3.1 导出：用 `--kind live`，不要用 `videos`

```bash
scripts/mac_export_photos.sh \
  --kind live \
  --start 2026-12-01 --end 2026-12-31 \
  --dest /Volumes/NAS/icloud/photos_live
```

### 3.2 时间戳回写：MOV 借同名 HEIC 的时间

`stamp_file()` 的三级匹配，第 ③ 级专门为实况 MOV 而设：

| # | 键 | 说明 |
|---|---|---|
| ① | 基名 + 字节数 | 精确命中，处理重名 |
| ② | 基名唯一 | 库里该基名只有 1 条 |
| ③ | **同名 HEIC/JPG/PNG 的时间** | 实况 MOV 专用：库里没有 MOV 记录 |

③ 的关键约束（见第四节）：**查询时不过滤已用记录，命中后也不写 `stamp_used`**。

```bash
# ③ 实况 MOV 兜底（脚本节选）
if [ -z "$row" ]; then
  row=$(awk -F'\t' -v s="$stem" '
    {
      if ($7 != s) next
      if ($8 != "heic" && $8 != "jpg" && $8 != "jpeg" && $8 != "png" && $8 != "") next
      c++; keep=$1 "\t" $5
    }
    END { if (c >= 1) print keep }' "$TSMAP")
  # ★ 不写 stamp_used.txt：MOV 与 HEIC 共用时间戳
fi
```

### 3.3 核对口径

| 要核对的量 | 期望 |
|---|---|
| `项目数` | = 库里实况资产数 = HEIC 文件数 |
| `导出文件` | ≈ `项目数 × 2` |
| HEIC | 目标数 = 数据库数 |
| MOV | 目标数 = 期望数（独立 MOV + LIVE 生成的 MOV） |
| 时间戳回写 | 未匹配 = 0；成功数因重复计数**可能大于**项目数（见第四节） |

---

## 四、验证（2026 年 12 月实测）

导出结果：

```
项目数: 35
导出文件: 70
heic: 数据库=35 目标=35 ✅
mov:  期望(独立+LIVE)=35 目标=35 ✅
时间戳回写: 成功=48 未匹配=0（去掉重复计数后是 35 对）
```

| 检查项 | 结果 |
|---|---|
| 项目数 | 35 |
| 文件总数 | 70 |
| HEIC：数据库 vs 目标 | 35 vs 35 ✅ |
| MOV：期望 vs 目标 | 35 vs 35 ✅ |
| 时间戳回写 | 成功 48，未匹配 0 |
| 修复后 HEIC 与 MOV 时间 | **完全一致** ✅ |

> ⚠️ `stamped=48` 大于项目数 35：因为流式同步每轮重扫暂存，同一文件可能被重复计一次。
> **这不是丢文件**——未匹配为 0、逐对时间一致才是判据。

「成功=48」与「35 对」的换算口径在脚本里是 `STAMP_OK` 累加，**未去重**；去重后的真实数量是 35 对，实测已确认。

---

## 五、⚠️ 踩过的坑：MOV 占用记录导致 HEIC 全部失配

### 现象

实况导出（24 张）后，时间戳回写统计：

```
时间戳回写: 成功=24 未匹配=24
```

即：**24 个 HEIC 成功但 24 个 MOV 全失败**（当次导出为 24 张实况 = 48 个文件）。

### 根因

初版在 ③ 实况 MOV 兜底分支里，命中 HEIC 的记录后**也写了 `stamp_used.txt`**：

```bash
# ❌ 错误写法
echo "$rowno" >> "$WORK/stamp_used.txt"   # MOV 把 HEIC 的记录「占」走了
```

`stamp_used` 的本意是「一条库记录只能被一个文件领走」，防止重名照片串时间。
但实况的 HEIC 与 MOV 是**同一条资产的两个文件**，共用同一个拍摄时间，不应互相占用。

后果：

1. MOV 先命中同名 HEIC 的库记录，并把该行号写进 `stamp_used`；
2. 随后同名 HEIC 走 ①/② 时，该行已被 `U[$1]` 过滤 → 匹配失败；
3. 统计上表现为「24 个成功、24 个失败」。

一句话：`stamp_used` 只该约束「不同的库记录」，而不是「同一条记录的两个文件」。

### 修复

```bash
# ✅ 正确写法：③ 分支查询不过滤已用行，命中后也不写 stamp_used
# ★ 这里【查询全部】而不排除已用行：HEIC 与 MOV 是同一条资产的两个文件，
#   共用同一个拍摄时间，不应互相占用。
```

`stamp_used` 只对 ①（基名+字节数）和 ②（基名唯一）这两条**图片级**匹配生效。

### 修复后

HEIC 与 MOV 的时间**完全一致**。

---

## 六、❌ 试过但失败的方案

| 方案 | 结果 |
|---|---|
| 期望 MOV 在 `ZASSET` 里有独立记录，直接查时间 | ❌ 查不到，MOV 没有独立记录 |
| 用 `--kind videos` 导实况 | ❌ `videos` 条件是 `ZKIND=1 AND ZKINDSUBTYPE<>2`，**会排除实况的 MOV** |
| MOV 按字节数/文件名匹配 | ❌ 库里没有 MOV 行，无从匹配 |
| MOV 匹配也写 `stamp_used` | ❌ 见第五节，24 HEIC 成功但 24 MOV 全失败 |
| 以 Immich 记录数判断是否重复导出 | ❌ 记录数天然是照片数的两倍左右（含 hidden MOV） |

---

## 七、遇到「实况导出不完整」时的排查顺序

按成本从低到高：

1. **云端项未下载（iCloud 优化库）**
   MOV 或 HEIC 仍在云端，本机只有占位 → 视同缺失。先把该时间段/相册整体下载到本地再导出。

2. **REF_FAIL（个别项 AppleScript 引用失败）**
   `media item id` 对个别项抛错，该 item 被跳过。脚本有兜底（直接复制 `originals/`），详见 [003](003-ref-fail.md)。

3. **用错 `--kind`**
   用 `--kind videos` 会排除实况的 MOV；实况请用 `--kind live`。

对应的快速检查：

```bash
# 日志里是否有 REF_FAIL / 批次 ERR
grep -E 'REF_FAIL|  ERR ' "$ELOG"

# refs 求和是否等于项目数
grep -o 'refs=[0-9]*' "$ELOG" | cut -d= -f2 | paste -sd+ - | bc

# 成对文件数不是 2 的基名（应无输出）
ls "$DEST" 2>/dev/null | sed 's/\.[^.]*$//' | sort | uniq -c | awk '$1!=2'
```

---

## 八、数据结构速查

| 项目 | 值 |
|---|---|
| 实况在 `ZASSET` 的标记 | `ZKINDSUBTYPE=2` |
| 实况 MOV 是否有 `ZASSET` 记录 | **无** |
| MOV 文件名规则 | HEIC 基名 + `.mov` |
| Immich：HEIC | `type=IMAGE`，`visibility=timeline`，`livePhotoVideoId` → MOV |
| Immich：MOV | `type=VIDEO`，`visibility=hidden`，`livePhotoVideoId=None` |
| 时间戳来源（MOV） | 取同名 HEIC 的 `ZDATECREATED`（Core Data 纪元 2001-01-01） |
