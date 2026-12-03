# 003 · REF_FAIL 导致个别文件没导出来

> 症状：导出「成功」但少了几个文件；日志里出现 `REF_FAIL` / `media item id` 引用失败
> 严重度：🟡 中（只影响个别文件，但可能静默漏）
> 状态：⚠️ 已兜底（兜底 `cp` 失败仍不计数、不改退出码，审计已提出）

---

## 一、症状

导出结束后，日志 `[2/5]` 段出现类似行：

```
2026-12-03 21:14:07  REF_FAIL 1B2E4C6A-...-8F0D1A2B3C4D/L0/001
2026-12-03 21:14:09  OK 41-80 refs=39
```

关键点：

- `REF_FAIL` 行后面跟的是 **media item id**（`<UUID>/L0/001`）
- 该 item **不会进入 `theItems`**，因此**本次导出不含这个文件**
- 随后的 `OK ... refs=N` 里，`N` **小于**该批应有的条数

肉眼表现：结果统计看着不少，但对着源库逐项核对会少几个（例如一串连续的 `IMG_5719.JPG` ~ `IMG_5729.JPG`）。

---

## 二、根因

### 2.1 引用失败发生在「取对象」阶段，不在「导出」阶段

脚本的 AppleScript 是「先逐个取引用，再整批 export」：

```applescript
repeat with i in chunkIds
  try
    set end of theItems to (media item id (i as string))
  on error
    my writeLog(logPath, "REF_FAIL " & (i as string))
  end try
end repeat
try
  export theItems to POSIX file stagingPath using originals true
  my writeLog(logPath, "OK " & startIdx & "-" & endIdx & " refs=" & (count of theItems))
on error e number nn
  my writeLog(logPath, "ERR " & startIdx & "-" & endIdx & " " & nn & ": " & e)
end try
```

对个别 UUID，`media item id "<UUID>/L0/001"` 会抛错 → 被 `try` 吞掉、记一行 `REF_FAIL` → 该 item 从此消失。

**它既不会被导出，也不会让本批 `export` 失败**——这正是它容易「静默漏」的原因。

### 2.2 为什么会引用不到（推测）

从外部无法直接观测 Photos 内部索引。目前合理推测是：

> **个别资产在 Photos 内部的引用不稳定**——`ZASSET` 里有行，但 AppleScript 按 id 取对象时可能失败。

以下原因**未明确**（需要 Apple 文档或进一步实验才能定论）：

- 是否与 iCloud 优化库的占位/未下载状态有关
- 是否与 Photos 正在重算索引（库维护、导入中）有关
- 是否与 id 的 `L0/001` 层级路径在某些资源版本下不同有关

**不要**基于推测去改库或重建 Photos 库。

### 2.3 历史实测

| 场景 | 总项数 | REF_FAIL | 失败的项 |
|---|---:|---:|---|
| 某次导出 | 472 | 9 | `IMG_5719.JPG` ~ `IMG_5729.JPG`（连续一串） |

值得注意：**失败的是连续一串**，说明失败不是随机分散在整批，而是集中在一段 id / 一段资产区间上。具体成因**未明确**。

---

## 三、解决方案：`originals/` 兜底复制

### 3.1 兜底怎么工作

REF_FAIL 的 item 无法通过 Photos API 导出，但它的**原始文件在本机 `originals/` 目录里**（只要已下载到本地）。所以脚本在 `[3/5]` 段补一遍：

```bash
echo "[3/5] REF_FAIL 兜底（直接复制 originals/…）"
grep 'REF_FAIL' "$ELOG" | awk '{print $NF}' | while read -r u; do
  row=$(sqlite3 -separator '|' "$DB" "SELECT a.ZDIRECTORY, a.ZFILENAME, aa.ZORIGINALFILENAME
        FROM ZASSET a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET=a.Z_PK
        WHERE a.ZUUID='$u';")
  d="${row%%|*}"; rest="${row#*|}"; f="${rest%%|*}"; on="${rest#*|}"
  [ -n "$on" ] && [ "$on" != "$f" ] || on="$f"
  if [ -n "$f" ] && [ -f "$ORIG/$d/$f" ]; then
    cp "$ORIG/$d/$f" "$STAGING/$on" && echo "      补: $on"
  else
    echo "      ⚠️ 仅云端、需先下载: $u -> $on"
  fi
done
```

流程：

| 步骤 | 动作 |
|---|---|
| ① | 从 `$ELOG` 里 grep 出所有 `REF_FAIL` 的 id |
| ② | 用 `ZUUID` 反查 `ZDIRECTORY` / `ZFILENAME` / `ZORIGINALFILENAME` |
| ③ | 若 `originals/<dir>/<file>` 存在 → `cp` 到暂存，名为原名 |
| ④ | 若不存在（仅云端） → 打印 `⚠️ 仅云端、需先下载` |
| ⑤ | 收尾同步 `sync_stage` 把兜底文件搬到目标，并同样**回写时间戳** |

> 注意：兜底只按 `REF_FAIL` 的 id 逐个补。实况 MOV 在库里没有独立记录，因此**不会**产生独立的 REF_FAIL 行；实况的配对机制请参照 [002](002-live-photo-pairs.md)。

### 3.2 ⚠️ 审计发现：兜底 `cp` 失败只警告

审计指出了**原先**实现的一个漏洞：

```bash
# ❌ 原写法：cp 失败只 echo 警告
cp "$ORIG/$d/$f" "$STAGING/$on" && echo "      补: $on"
```

问题：

| 问题 | 后果 |
|---|---|
| `cp` 失败时没有 `else` 分支 | 无任何提示区分「成功补」与「失败」 |
| 失败**不计数** | `SYNC_FAIL` 不变，`[5/5]` 核对不会因它报错 |
| 失败**不改退出码** | 仍可能 `RESULT=OK`，用户以为全导完了 |
| `while ... done` 在管道子 shell 里 | 子 shell 内变量自增不会回传父进程 |

结果：**可能静默漏文件**。

### 3.3 现状与残留风险

当前脚本（`scripts/mac_export_photos.sh` `[3/5]` 段）的兜底按「源文件是否存在」二选一分支，并把缺失明确标记为「仅云端」：

```bash
if [ -n "$f" ] && [ -f "$ORIG/$d/$f" ]; then
  cp "$ORIG/$d/$f" "$STAGING/$on" && echo "      补: $on"
else
  echo "      ⚠️ 仅云端、需先下载: $u -> $on"
fi
```

并且漏掉的文件由 `[5/5]` 的逐项核对兜住，而不是靠兜底段自己计数：

```bash
# 期望清单（来自 TSMAP）里有、目标目录里没有的
LC_ALL=C comm -23 "$EXPECT" "$HAVE" > "$MISSING"
```

缺的项会写到目标目录的 `缺失清单-<时间戳>.txt`，并使脚本打印：

```
RESULT=CHECK_FAILED 暂存保留在 ${STAGING}，请人工核对（含 REF_FAIL/云端未下载项）
```

> 当前版本对 `cp` 本身失败（非「不存在」）仍只靠 `&&` 短路——无 `else`、不计数、不改退出码，**这正是审计要补的点**。
> 这类文件的去向**未明确**：可能因未落进暂存而在 `[5/5]` 逐项核对中表现为「缺失」而 `CHECK_FAILED`，也可能被其它路径掩盖。
>
> 所以**不能只看 `RESULT=`**：必须同时看 `补:` 行数、`仅云端` 行数、`refs` 求和三者是否自洽。若三者都自洽而文件确实少了，再查兜底段。
>
> 加固建议（审计意见）：兜底 `cp` 失败时累加失败计数、写 `failed.txt`，并置失败标志，使退出码为 `CHECK_FAILED`。是否已落地：**未明确**。

---

## 四、验证

### 4.1 三个数必须对齐

```
refs 求和  =  项目数
REF_FAIL   =  兜底补成功(补: N) + 仅云端数
批次 ERR   =  0
```

脚本 [2/5] 段末尾会直接把前两个打出来：

```
      每批引用求和 refs = 472（应等于 472）
      REF_FAIL=9  批次ERR=0
```

`refs` 求和小于总数 → 有项目没被 export → `refs 求和(...) != 总数(...)，有项目未导出`，`OSA_FAIL=1`，最终 `CHECK_FAILED`。

### 4.2 手工核对命令

```bash
# ① 列出所有引用失败的 id
grep 'REF_FAIL' "$ELOG"

# ② refs 求和
grep -o 'refs=[0-9]*' "$ELOG" | cut -d= -f2 | paste -sd+ - | bc

# ③ 批次 export 报错
grep -c '  ERR ' "$ELOG"

# ④ 兜底是否把每一项都补上了（"补:" 与"仅云端"行数之和应等于 REF_FAIL 行数）
grep -c 'REF_FAIL' "$ELOG"
grep -c '      补: ' "$ELOG"

# ⑤ 仍未补上的（仅云端）
grep '仅云端' "$ELOG"

# ⑥ 看最终结论与是否留下缺失清单
grep 'RESULT=' "$ELOG"   # 或把 stdout 重定向到日志后看该文件
ls "$DEST"/缺失清单-*.txt 2>/dev/null
```

### 4.3 期望结果

| 判据 | 通过条件 |
|---|---|
| `refs=` 求和 | = `项目数` |
| `REF_FAIL` 数 | = `兜底补成功(补: N)` + `仅云端` 数 |
| `仅云端` | 0（否则需先下载） |
| `批次ERR` | 0 |
| 最终结果 | `RESULT=OK`，且无 `缺失清单-*.txt` |

---

## 五、⚠️ 踩过的坑

| 坑 | 表现 | 教训 |
|---|---|---|
| 兜底 `cp` 失败只 echo | 静默漏文件，统计不受影响 | 兜底路径必须参与计数与退出码（审计已提出，见 3.2） |
| 只信 `RESULT=OK` | 少了 9 个文件也没报 | `refs` 求和与逐项核对必须同时看 |
| 把 REF_FAIL 一律当成「云端未下载」 | 本地 `originals/` 里其实有文件，白等下载 | 兜底先查 `originals/` 是否存在，不存在才是云端 |
| 以为换个 `--kind` 就能绕开 | REF_FAIL 是按 item id 发生的，不随类别改变 | 换类别只改变集合，不解决个别项引用失败 |

---

## 六、❌ 试过但失败的方案

| 方案 | 结果 |
|---|---|
| 把 `media item id` 的 `try` 去掉，让整批失败暴露问题 | ❌ 一个坏项会连带整批 export 失败，损失更大 |
| 用其它 id 形式（仅 UUID，不带 `/L0/001`）去取对象 | ❌ **未明确**是否可行，未做系统性验证 |
| 假设 REF_FAIL 都是「只存在云端」 | ❌ 历史案例（`IMG_5719.JPG`~`IMG_5729.JPG`）是 id 引用失败，不能一概而论 |
| 重跑一次就认为已补齐 | ⚠️ 重跑时会重新取引用，可能成功也可能再次失败；**以 `refs` 求和与缺失清单为准** |

---

## 七、数据结构速查

| 项目 | 值 |
|---|---|
| media item id 形态 | `<UUID>/L0/001` |
| 日志标记 | `REF_FAIL <id>` / `OK <起>-<止> refs=<N>` / `ERR ...` |
| 兜底源路径 | `originals/<ZDIRECTORY>/<ZFILENAME>` |
| 兜底目标名 | `ZORIGINALFILENAME`（为空时用 `ZFILENAME`） |
| 仅云端提示 | `⚠️ 仅云端、需先下载: <id> -> <name>` |
| 缺失清单落盘 | `<DEST>/缺失清单-<时间戳>.txt` |
