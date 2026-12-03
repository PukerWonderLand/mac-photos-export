# Photos.sqlite 表结构速查

> 照片库路径：`~/Pictures/Photos Library.photoslibrary/database/Photos.sqlite`

---

## 核心表

### ZASSET（资产主表）

一个资产 = 一张照片 / 一个视频 / 一个实况的静态部分。

| 字段 | 说明 |
|---|---|
| `Z_PK` | 主键（整数） |
| `ZUUID` | UUID（osascript 用：`<UUID>/L0/001`） |
| `ZDIRECTORY` | 存储子目录（单字符，如 `A`、`7`） |
| `ZFILENAME` | 存储文件名（UUID 名，如 `A7DBA4D0-....png`） |
| **`ZDATECREATED`** | **真实拍摄时间（Core Data 浮点秒，2001-01-01 纪元）** |
| `ZADDEDDATE` | 加入库的时间 |
| **`ZKIND`** | **0=照片，1=视频** |
| **`ZKINDSUBTYPE`** | **2=实况，10=截图，103=视频实况** |
| `ZTRASHEDSTATE` | 0=未删除 |
| `ZHIDDEN` | 是否隐藏 |
| `ZCLOUDLOCALSTATE` | ⚠️ **不可信**，见下文 |

### ZADDITIONALASSETATTRIBUTES（附加属性）

| 字段 | 说明 |
|---|---|
| `ZASSET` | 外键 → ZASSET.Z_PK |
| **`ZORIGINALFILENAME`** | **原始文件名（如 `IMG_1051.PNG`）** |
| **`ZORIGINALFILESIZE`** | **原始文件字节数** |

### ZGENERICALBUM（相册）

| 字段 | 说明 |
|---|---|
| `Z_PK` | 主键 |
| `ZTITLE` | 相册名 |
| `ZTRASHEDSTATE` | 0=未删除 |

相册成员关系在**动态命名的 join 表**里（本库是 `Z_33ASSETS`），列名不定。发现方法：

```sql
SELECT name FROM sqlite_master
WHERE type='table' AND name GLOB 'Z_[0-9]*ASSETS';
```

然后：

```sql
PRAGMA table_info(<表名>);
-- 找形如 Z_33ALBUMS（相册列）和 Z_3ASSETS（资产列）的两列
```

---

## 时间转换

**Core Data 纪元是 2001-01-01**，转 Unix 要加 `978307200`。

```sql
-- SQL 里直接用
datetime(ZDATECREATED + 978307200, 'unixepoch', 'localtime')
```

```bash
# shell 里
unix_ts=$(awk -v e="$epoch" 'BEGIN{printf "%d", e+978307200}')
```

⚠️ **用 `%d` 截断，不要 `%.0f` 四舍五入** —— 后者会比 `sqlite3` 显示值多 1 秒。

---

## 常用 SQL

### 按日期区间取资产

```sql
SELECT ZUUID || '/L0/001'
FROM ZASSET
WHERE ZTRASHEDSTATE = 0
  AND datetime(ZDATECREATED+978307200,'unixepoch','localtime')
      BETWEEN '2026-12-01 00:00:00' AND '2026-12-31 23:59:59'
ORDER BY ZDATECREATED;
```

### 按类别统计

```sql
SELECT
  sum(CASE WHEN ZKIND=0 AND COALESCE(ZKINDSUBTYPE,-1) NOT IN (2,10) THEN 1 ELSE 0 END) AS 普通照片,
  sum(CASE WHEN ZKINDSUBTYPE=2 THEN 1 ELSE 0 END)  AS 实况,
  sum(CASE WHEN ZKINDSUBTYPE=10 THEN 1 ELSE 0 END) AS 截图,
  sum(CASE WHEN ZKIND=1 AND COALESCE(ZKINDSUBTYPE,-1)<>2 THEN 1 ELSE 0 END) AS 视频
FROM ZASSET WHERE ZTRASHEDSTATE=0;
```

### 取时间戳映射（导出用）

```sql
SELECT a.ZUUID, a.ZDIRECTORY, a.ZFILENAME, a.ZDATECREATED,
       COALESCE(aa.ZORIGINALFILENAME,''),
       COALESCE(aa.ZORIGINALFILESIZE,0)
FROM ZASSET a
LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET = a.Z_PK
WHERE a.ZTRASHEDSTATE = 0
ORDER BY a.ZDATECREATED;
```

### 查重名文件

```sql
SELECT ZORIGINALFILENAME, count(*) AS cnt
FROM (
  SELECT aa.ZORIGINALFILENAME
  FROM ZASSET a
  LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET=a.Z_PK
  WHERE a.ZTRASHEDSTATE=0
)
GROUP BY ZORIGINALFILENAME HAVING cnt > 1
ORDER BY cnt DESC;
```

实测结果：
```
FullSizeRender.heic   55
IMG_7175.HEIC          9
IMG_2584.HEIC          9
```

### 查某个资产在不在本地

```bash
# 1. 取存储路径
sqlite3 "$DB" "SELECT ZDIRECTORY||'/'||ZFILENAME FROM ZASSET a
  LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET=a.Z_PK
  WHERE aa.ZORIGINALFILENAME='IMG_1166.PNG';"
# → A/A7DBA4D0-4E5A-40AA-91DC-57837EA4C5A9.png

# 2. 检查文件
ls -l "$LIB/originals/A/A7DBA4D0-4E5A-40AA-91DC-57837EA4C5A9.png"
```

---

## ⚠️ 坑：ZCLOUDLOCALSTATE 不可信

实测数据：

```
ZCLOUDLOCALSTATE = 0（仅云端）:     239 个
ZCLOUDLOCALSTATE = 1（声称本地有）: 61,226 个

但 originals/ 实际只有 9,574 个文件
```

**字段说 61,226 个本地有，实际磁盘上只有 9,574 个。**

**正确判断方法**：用「数据库映射 + 文件是否存在」

```bash
sqlite3 "$DB" "SELECT ZDIRECTORY, ZFILENAME FROM ZASSET WHERE ZTRASHEDSTATE=0;" \
| while IFS='|' read -r d f; do
    [ -f "$ORIG/$d/$f" ] && echo "本地" || echo "云端"
  done
```

实测：61,465 个资产中，**只有 790 个真在本地**（1.3%）。

---

## ⚠️ 坑：实况的 MOV 在 ZASSET 里没有独立记录

```
IMG_1053.HEIC  →  ZASSET 有记录（ZKINDSUBTYPE=2）
IMG_1053.mov   →  ZASSET 无记录
```

导出时 MOV 由 Photos 按「HEIC 基名 + .mov」**自动生成**。

**影响**：时间戳回写时，MOV 无法按自己的字节数匹配（数据库里查不到），必须用同名 HEIC 的时间。

---

## 字段速查表

| 需求 | 字段 |
|---|---|
| 占位符 | `kMDItemPixelWidth`（用 `mdls` 查） |
| 排废纸篓 | `ZTRASHEDSTATE=0` |
| 实况判定 | `ZKINDSUBTYPE=2` |
| 截图判定 | `ZKINDSUBTYPE=10` |
| 视频实况 | `ZKINDSUBTYPE=103`（容易被漏） |
| 原始名 | `ZADDITIONALASSETATTRIBUTES.ZORIGINALFILENAME` |
| 原始大小 | `ZADDITIONALASSETATTRIBUTES.ZORIGINALFILESIZE` |
