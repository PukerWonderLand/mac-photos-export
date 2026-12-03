# 贡献指南

## 环境

- 开发/测试：macOS（需要 Photos.app 和 Photos.sqlite）
- CI：GitHub Actions 的 `macos-14` runner
- 无第三方运行时依赖（只用系统自带 `bash`/`sqlite3`/`osascript`/`awk`）

## 硬性要求

### 1. 兼容 macOS 自带 bash 3.2

macOS 的 `/bin/bash` 是 3.2，**禁用**：
- `declare -A`（关联数组）
- `mapfile` / `readarray`
- `${var,,}` / `${var^^}`（大小写转换，用 `tr`）
- `[[ -v var ]]`

### 2. 不能破坏对外契约

以下内容改动需要在 PR 里说明理由并更新测试：
- `RESULT=OK items=... files=... stamped=...` 格式
- 退出码表（0/2/3/4/5/20）

### 3. 改脚本必须配测试

改了 `scripts/*.sh` 的核心逻辑 → 在 `tests/` 加对应用例。

### 4. 绝不提交敏感信息

- 真实 IP / 主机名 / 口令
- 家庭路径
- 照片库数据

CI 有 secret scan，命中会 fail。

## 提交规范

```
fix(stamp): 别名误剥导致 IMG_1166 变 IMG
feat(args): 支持 --kind=live 写法
docs(001): 补充时区说明
```

## 版本流程

1. 更新 `CHANGELOG.md` 的 `[Unreleased]` → `[x.y.z]`
2. 提交
3. `git tag -a vx.y.z -m "vx.y.z: ..."`
4. `git push origin vx.y.z`
