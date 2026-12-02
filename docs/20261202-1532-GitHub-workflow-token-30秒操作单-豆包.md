# GitHub workflow scope 30 秒操作单（v0.9.233）

> 背景：本机 PAT 只有 `repo` scope，推 `.github/workflows/ci.yml` 被拒，`usability-bench` job
> 目前只在 GitCode。下面 4 步由你操作，我不碰你的 token。

## 30 秒步骤

1. 打开 https://github.com/settings/personal-access-tokens/new （Fine-grained token）：
   - Repository access：Only select repositories → `pixian5/pinyin-ime`
   - Permissions → Repository permissions → **Workflows: Read and write**
   - Contents：Read and write（已有可跳过）
   - 生成并复制 token（只显示一次）。
2. 在仓库根目录执行（把 `<TOKEN>` 换成刚复制的）：
   ```bash
   git remote set-url origin https://pixian5:<TOKEN>@github.com/pixian5/pinyin-ime.git
   ```
3. 把 GitCode 的完整 main 推上去（`a28cf04` 已含 `cc1bd1d` 的 workflow）：
   ```bash
   git fetch origin
   git push --force-with-lease origin main
   ```
4. 打开 https://github.com/pixian5/pinyin-ime/actions 确认新 run 里出现 `usability-bench`，
   跑完是 success（只告警、不阻断）。

## 说明

- 不是严格 fast-forward：GitHub 现有 `a6281e2` 是同一份文档的不同哈希（当时为绕开 workflow
  限制单独提交的），内容已被 `a28cf04` 覆盖，所以用 `--force-with-lease`；只覆盖我自己的提交。
- 验证 scope：`curl -sI -H "Authorization: Bearer <TOKEN>" https://api.github.com/user | grep -i x-oauth-scopes`，
  必须看到 `workflow`。
- 安全：token 不要写进仓库、文档、commit message；推送完可把 remote 改回无 token 的 URL，
  或交给 credential helper。
