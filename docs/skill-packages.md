# 本机技能包

宿主可以导入用户选择的 `SKILL.md`，也可以安装包含多项技能的版本化 JSON 包。安装初始为停用。启用后，官方 DSH 技能目录和 `skill` 工具会按会话所在项目及前置元数据决定可见范围。`/技能名` 由官方 DSH 识别并在当前轮注入用户允许调用的技能。 [固定版本的 DSH 技能合同](https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/docs/subsystems/skills.md)

```swift
let document = DSHSkillDocument(markdown: selectedMarkdown, resources: selectedTextReferences)
try await client.installSkill(document, placement: .project("notes"))
try await client.changeSkillPackage("document-review", placement: .project("notes"), action: .enable)
```

- `name` 和 `description` 为必填。支持 `whenToUse`、`metadata`、`disable-model-invocation` 和 `user-invocable`。名称使用小写 kebab-case。宿主可以检查列表里的两类调用权限和引用路径。原始 `SKILL.md` 随快照保存并可导出。
- 用户技能在当前宿主账号的所有会话可见。项目技能仅在安装时的工作区和选定的目录或其子目录可用。同名项目技能优先，离当前目录最近的项目优先。同一层的同名技能包会在安装或升级时被拒绝。每次导入由宿主发起，工作区内新增的 Markdown 不会改变已安装快照。
- 引用使用包内相对路径和 UTF-8 文本。模型通过 `skill_resource` 按需申请读取。批准绑定当次启用，停用后重新启用、换版本或同名项目切换会使旧的待审批引用失效。历史中已加载的指令仍是会话记录。
- 支持 Markdown、TXT、JSON、YAML、CSV 和 XML 引用。包格式承载说明文档和引用。它与随 App 打包的可执行插件使用独立安装流程。宿主按交付形态核对 Apple 审核条款。 [软件要求与插件](https://developer.apple.com/app-store/review/guidelines/#software-requirements) · [Mini Apps 和插件](https://developer.apple.com/app-store/review/guidelines/#third-party-software)

## 编写与迁移

`scaffoldSkillPackage(name:description:)` 返回可编辑的 JSON 包。宿主可通过 `write(to:in:)` 把它写到经授权的工作区，供用户编辑。术语 `formatVersion` 表示包结构，`version` 表示包修订号。提高 `version` 后调用 `upgradeSkillPackage`，继续沿用原启停状态。`exportSkillPackage` 可导出完整快照，接收宿主选择自己的放置范围及启用时机。

单份 `SKILL.md` 和每个引用限 64 KiB。每份技能限 32 个引用，每包限 16 份技能和 512 KiB，当前运行时的私有安装区限 128 个包和 8 MiB。项目目录须位于当前工作区并已存在。

使用 `node --test --test-name-pattern 'scoped SKILL' engine/test/runtime.test.mjs` 验证导入、项目优先级、模型及用户调用差异、审批引用、待审批撤销、升级、重开及账号持久化隔离。YAML 解析使用锁定的 `yaml` 2.9.1，ISC 许可证。 [依赖锁](../engine/package-lock.json)
