# My Daily Attention 项目约定

## macOS App 发版流程

从仓库根目录运行 [scripts/release](scripts/release)。构建环境和签名配置见 [README](README.md#构建)。手机端独立部署。

1. **确认范围。** 只要求打包时执行 `package`，只要求打标签时执行 `tag`。仓库公开，合入或推送到 GitHub、发布 Release 前须取得开发者对本次操作的明确授权。已获授权的步骤无需重复确认。
2. **准备版本。** 核对远端 `main`、已有标签和工作区状态。在 [Config/Version.xcconfig](Config/Version.xcconfig) 递增 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`，例如从 `0.1.0 (1)` 升至 `0.1.1 (2)`。保留 `KEY = VALUE` 格式，提交版本变更。不要手改生成的 Info.plist 或 Xcode 工程。
3. **可选试打包。** 在干净的 Apple Silicon Mac 工作区运行 `scripts/release package`。脚本运行 MDACore 测试和钥匙串检查，构建 arm64 Release，校验版本、架构和签名。检查本机 `Config/Local.xcconfig` 是否覆盖了预期签名和 Bundle ID。
4. **打本地标签。** 正式发版时，先将版本变更合入远端 `main`，在对应提交的干净工作区运行 `scripts/release tag`。这一步会重新测试和打包，把最终 ZIP 的 SHA-256 写入附注标签 `vX.Y.Z`。保留 `build/releases/vX.Y.Z/` 中的原包，直到发布并复验完成。
5. **公开发布。** 已有本地标签时直接核对原包和提交，不重复打标签。确认 GitHub CLI 已登录，标签指向的提交、HEAD 与远端 `main` 一致后，运行 `scripts/release publish`。脚本推送标签并创建带更新说明、ZIP 和校验文件的 [GitHub Release](https://github.com/tonyzdev/My-Daily-Attention/releases)。
6. **发布后复验。** 回读远端标签及 Release，确认版本正确、非草稿、非预发布，两个附件均已上传。从公开链接下载 ZIP 和校验文件，核对 SHA-256 与标签记录一致。解压后检查签名、版本和构建号。交付 Release 和下载链接，注明 macOS 27+、Apple Silicon 及未公证限制。

检查失败时停止发布。若标签已推送但上传中断，先检查远端标签、Release 草稿及已有附件。不要自动移动或删除标签、覆盖附件或用重新构建的 ZIP 替换原包。
