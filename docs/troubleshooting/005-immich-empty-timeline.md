# 005 · Immich 时间线空白（非本工具问题）

> 症状：照片已导入 Immich、搜索能查到，但时间线页面看不到
> 严重度：🔴 严重
> 状态：**非本工具** —— 问题在 Immich 侧，这里给出修复脚本

---

## 一、症状

- 打开 `http://<immich>/photos`，时间线停在某个日期之前，更近的照片**完全不显示**
- 但：
  - 搜索能搜到这些照片
  - `直接访问 /api/assets/{id}` 返回 200
  - 数据库里记录存在

---

## 二、先说结论

**根因：Immich 的 `thumbhash` 字段为空 → 前端渲染不出缩略图 → 页面空白。**

不是导出丢失、不是缓存、不是数据库损坏。

---

## 三、如何确认（5 分钟）

### 步骤 1：查 thumbhash 缺失情况

```bash
docker exec immich_postgres psql -U immich -d immich -c "
SELECT to_char(\"localDateTime\",'YYYY-MM') AS 月份,
       count(*) AS 总数,
       count(*) FILTER (WHERE \"thumbhash\" IS NULL) AS 无缩略图
FROM asset
WHERE \"localDateTime\" >= '2026-09-01'
GROUP BY 1 ORDER BY 1 DESC;"
```

如果看到某个月「无缩略图 = 总数」，就是这个问题。

实测样例：
```
  月份   | 总数 | 无缩略图
---------+------+----------
 2026-12 |  146 |      146   ← 全缺
 2026-11 |  369 |      203   ← 一半缺
 2026-09 |   70 |        0   ← 正常
```

### 步骤 2：对比桶计数与实际渲染

```python
import requests
B = "http://127.0.0.1:2283"
T = requests.post(f"{B}/api/auth/login",
      json={"email":"...","password":"..."}).json()["accessToken"]
H = {"Authorization": f"Bearer {T}"}

buckets = requests.get(f"{B}/api/timeline/buckets",
          params={"size":"MONTH"}, headers=H).json()
for x in buckets[:4]:
    tb = x["timeBucket"]
    r = requests.get(f"{B}/api/timeline/bucket",
        params={"timeBucket": tb, "size":"MONTH"}, headers=H).json()
    print(f"{tb}  桶计={x['count']:4}  实际={len(r.get('id',[])):4}")
```

**桶计 > 0 但实际 = 0 或远小于** → 确认是 thumbhash 问题。

---

## 四、修复：逐个投递缩略图任务

### 完整脚本

```python
#!/usr/bin/env python3
"""修复 Immich 时间线空白：重新生成缺失的缩略图"""
import requests, time, sys

BASE = "http://127.0.0.1:2283"
EMAIL = "admin@local"
PASSWORD = "immich2026"      # 改成你的
SINCE = "2026-12-01T00:00:00.000Z"   # 只管这个时间之后的

T = requests.post(f"{BASE}/api/auth/login",
      json={"email": EMAIL, "password": PASSWORD}).json()["accessToken"]
H = {"Authorization": f"Bearer {T}"}

# 1. 收集缺 thumbhash 的资产
ids, page = [], 1
while True:
    r = requests.post(f"{BASE}/api/search/metadata",
          json={"size": 1000, "page": page, "takenAfter": SINCE},
          headers=H).json()
    items = r["assets"]["items"]
    ids += [a["id"] for a in items if not a.get("thumbhash")]
    if len(items) < 1000:
        break
    page += 1

print(f"缺缩略图: {len(ids)} 个")
if not ids:
    sys.exit(0)

# 2. 分批投递（每批 30，太快会被限流）
BATCH = 30
for i in range(0, len(ids), BATCH):
    batch = ids[i:i+BATCH]
    r = requests.post(f"{BASE}/api/assets/jobs",
          json={"assetIds": batch, "name": "regenerate-thumbnail"},
          headers=H)
    if r.status_code not in (200, 204):
        print(f"  批次 {i} 失败: {r.status_code} {r.text[:100]}")
    time.sleep(1)

print(f"已投递 {len(ids)} 个，等待处理...")

# 3. 轮询进度
for _ in range(30):
    time.sleep(10)
    done = 0
    for aid in ids:
        d = requests.get(f"{BASE}/api/assets/{aid}", headers=H).json()
        if d.get("thumbhash"):
            done += 1
    print(f"  已生成 {done}/{len(ids)}")
    if done >= len(ids):
        break
```

### 关键点

**必须单个/小批投递，不能用批量任务。**

实测：
```
PUT /api/jobs/thumbnailGeneration {"command":"start"}
→ 队列跑完但 completed=0（全失败）

POST /api/assets/jobs {"assetIds":[<one>], "name":"regenerate-thumbnail"}
→ 5 秒后成功
```

原因：Immich 的 BullMQ 队列配置 `attempts: 1`（不重试），批量投递时集中的失败会被直接丢弃。

---

## 五、我走过的 5 条弯路（省你半天）

排查这个问题时，我先后错误判断了 5 次：

### ❌ 弯路 1：以为是浏览器缓存

**做的**：`Ctrl+Shift+R`、无痕模式
**结果**：无痕也看不到 → **不是缓存**

### ❌ 弯路 2：以为是数据缺失

**做的**：
```sql
SELECT count(*) FROM asset WHERE "localDateTime" >= '2026-12-01';
-- 结果：146
```
**结果**：数据完整

### ❌ 弯路 3：以为是异常日期

搜到官方 issue [#18871](https://github.com/immich-app/immich/issues/18871) 提到 1601 年异常日期会导致时间线空白。

**做的**：
```sql
SELECT count(*) FROM asset WHERE "fileCreatedAt" < '1990-01-01';
-- 结果：0
```
**结果**：没有异常日期

### ⚠️ 弯路 4：以为是队列锁死

**日志发现**：
```
Error: could not renew lock for job 829
```

**做的**：`redis-cli FLUSHALL` + 全量重启
**结果**：问题依旧

### ⚠️ 弯路 5：以为是 CPU 超载

**发现**：`load average: 22.94`（6 核机器）
**判断**：ffprobe 因 CPU 争夺超时
**做的**：等负载降到 0.05
**结果**：12 月**依然 146/146 缺缩略图**

### ✅ 正确方向

**第一步就该查**：
```sql
SELECT count(*) FILTER (WHERE "thumbhash" IS NULL) FROM asset;
```

---

## 六、核心教训

### 1. 诊断顺序

```
1. thumbhash 是否为空？           ← 最先查
2. timeline/bucket 实际返回几条？
3. 桶计数 vs 实际渲染差多少？
4. 差的部分 visibility 是什么？
```

### 2. Immich 的"部分可用"状态最迷惑

thumbhash 为空时：
- ✅ 搜索能查到
- ✅ `/api/assets/{id}` 返回 200
- ✅ `timeline/buckets` 计数正常
- ❌ **只有渲染是空的**

**这种状态会让你以为是缓存或权限问题。**

### 3. `hidden` 是正常的

实况照片的 MOV 被设为 `hidden`，**不参与时间线渲染**，这是设计。

判断标准：
```
桶计数 - 实际渲染 = hidden 数量  →  正常
桶计数 - 实际渲染 > hidden 数量  →  有问题
```

实测：146 = 111 可见 + 35 hidden ✅

---

## 七、相关 Issue

- [timeline in web is empty #18871](https://github.com/immich-app/immich/issues/18871)
- [API-Call "/timeline/bucket" with empty result #22672](https://github.com/immich-app/immich/issues/22672)
- [New photos won't show on timeline #27787](https://github.com/immich-app/immich/issues/27787)
