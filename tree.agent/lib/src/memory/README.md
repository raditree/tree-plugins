# 分级记忆库（memory/，AGENT-MEM M1~M8）

> 方案：桌面仓 `docs/pluginization/agent-memory-upgrade-plan.md`（M6 见 §11.2，M7 见 §11.3，M8 见 §11.4）。
> 已落地：M1 存储骨架 / M2 REST + 配置 / M3 异步管道 / M4 `memory` 工具 + 快照段注入 /
> M5 agent 配置页 / M6 衰减口径、embedding 分槽与层级恢复修复 /
> M7 `update`·`merge`·`merge_show`、直写式 `in` 与记忆时间展示 /
> M8 水位落盘 + L2 增量提取、去重判据加固、矛盾双表述与 `origins`。

## 职责

- 把跨会话长期记忆从 `.self/memory.md`（一个 markdown）升级为数据根下的**结构化分级库**：
  `<dataRoot>/memory/<agent_id>/records.semdb`（+ `config.json` / `pipeline.log` / `migrated.json`）。
- 托管 L0~L4 五层条目的 schema、静态分 × 全局衰减（D12）、version 自增 / 归档、以及旧文件一次性迁移。
- M4 起同时负责**两件事的接缝**：把 L0/L1/L2 拼成系统提示词的「记忆」段（只在快照重建时生效），
  以及为模型提供 `memory` 工具；REST / 管道分别是 M2 / M3。
- **不负责**：UI 的记忆管理页与快照查看器（M5，归 UI 插件 `tree.ui.default`）。

## 入口

| 文件 | 用途 |
| --- | --- |
| `memory_config.dart` | `MemoryConfig`（D7~D11 全部阈值）+ `ScoreWeights` / `ReuseConfig` / `ClusterConfig`；`fromJson` 读容忍、`validate` 写严格 |
| `memory_record.dart` | `MemoryRecord` / `MemorySource` schema + 静态分 × 全局衰减（D12）+ `embeddings{model_id: vector}` / `original_level`（D13/D15）+ `origins`（D20 父级 id）+ `reusableUnder()`（D10） |
| `memory_db.dart` | `MemoryDb`（CRUD / version 自增 / 归档保留原层级 / config）+ `MemoryDbRegistry`（每 agent 一库的句柄缓存） |
| `memory_migrator.dart` | `MemoryMigrator`：旧 `.self/memory.md` 按 `##` 章节导入 + 幂等标记 + legacy 系统提示词备份 |
| `memory_delegate.dart` | 9 条 REST 委派 handler（M2）：列表 / 增删改 / 混合检索（M6）/ 配置 / 管道状态 / **快照查看器（M4，只读）** |
| `memory_tool.dart` | `memory` 模型工具（M4/M6/M7）：`in`（直写 + 回附相似条目）/ `update`（按 id 修正，可改层级）/ `merge`（合并为新 id，**须给合并后 content**，源条目归档）/ `merge_show`（全量相似扫描，只读）/ `recall`（level、tags、归档、混合检索；**行首带 `id:` 与记录时间**）/ `forget`（带 reason）/ `archive` / `restore` / `overview`；写入时生成当前模型向量 |
| `memory_section.dart` | 系统提示词「记忆」段（M4，D1/D9）：L0 预算裁剪 + L1/L2 TOP N；**每条行首带记忆 id**（模型据此 `forget`/`archive`/`restore`）；`splitPromptSections` / `memorySectionOfPrompt` 供快照查看器 |
| `memory_vectors.dart` | 相似度与排序工具（M3/M6/M8）：余弦 / Jaccard / 2-gram Dice / tag 重叠（D8/D20 判据单一真源）+ 混合检索排序 |
| `memory_pipeline_types.dart` | 管道注入契约（M3）：`MemoryLlm` / `MemoryEmbedder` / `PipelineMessage` / `PipelineTickResult` |
| `l3_summarizer.dart` | L3 滚动摘要（M3，新 `llm.call` 纯文本路径，D5） |
| `l2_extractor.dart` | L2 一点一条提取（M8 起只吃本轮新消息 + 带已有标题/tag 词表；JSON + 容错解析） |
| `memory_pipeline.dart` | 异步管道编排（M3/M6/M8）：水位落盘（D19）→L3→增量 L2→先回填再去重/矛盾合并（D20）→L1 提升（D10）→衰减归档；单飞 + 降级 |
| `memory_pipeline_wiring.dart` | 接线层（M3/M6）：从 runtime 的 llmCaller / DomainSettings / ConversationDb 构造管道；配置与 embedding 模型按调用时机解析 |

外接口统一从 `package:tree_agent_loop/tree_agent_loop.dart` export。

## M4 注入与触发口径（D1）

- **注入**：`workspace_prompt.memorySectionProvider(agent, sessionId)` 只读
  `AgentRuntime` 内的缓存；缓存由 `ConversationService.promptStatePrewarm` 在**钉住前**
  调用 `AgentRuntime.refreshMemorySection` 计算（token 口径 = 该 agent 模型的 `tokenScale`）。
  会话生成与压缩估算共用 `systemPromptWithWorkspace`，因此两处逐字一致。
- **钉住**：快照重建后记忆段随字节一起钉住；管道后续更新**不**改当前会话（D1），
  开新会话或压缩一次才生效。
- **触发**：入站消息落库、`deliver`、每轮收尾各触发一次 `MemoryPipeline.tick`
  （fire-and-forget；单飞 + 水位去重；失败只写日志，不阻断回答）。

## M6 口径修正（D12~D15）

- **衰减是全局乘数**：`score = 归一静态分 × 2^(-age/halfLife)`；`weights` 只剩
  importance/confidence/relevance 三项相对权重，按和归一；`weights.time` 已移除
  （旧 config.json 里的该键读时忽略）。
- **embedding 按模型分槽**：条目存 `embeddings{model_id: vector}`。切换模型不删旧槽；
  当前模型缺失的向量由 tick 分批回填（每 tick ≤64 条、每批 16 条）。
  检索时先用当前模型向量算 cosine，缺向量回退 Jaccard / lexical。
- **混合检索**：`memory recall` 与 `POST /memory/search` 的 rank =
  `0.55*cosine + 0.25*lexical + 0.20*score`；无查询向量时用
  `0.60*lexical + 0.40*score`，响应 `mode` 为 `hybrid` / `lexical`。
- **活跃即续命**：同内容合并、L1 提升、正文修正都会把 `lastDecayAt` 刷成当前时间。
- **归档保留原层级**：归档时写 `original_level`，`restore` 缺省恢复到它（旧数据回退 L2）。
- **已知剩余项**：见桌面仓 `docs/known-issues.md` #55。

## M7 工具面治理（D16~D18，2026-12-01）

- **时间口径（D16）**：`memoryTimeLabel` 统一输出 `2026-11-28`；更新日与创建日不同时
  `2026-11-28 记录，2026-11-30 更新`。注入段、`recall`、`merge_show` 三处共用；UI 按同格式渲染。
- **不再阻塞式查重（D17）**：`in` 直接落库，写完对既有 active 条目做一次相似扫描，
  Top 3 连同 `id` 回给模型；REST `POST /memory` 回包同样带 `similar`。
- **`merge`**：≥2 条合并为**新 id**；**必须同时给出合并后的 `content`**（统一表述，禁止拼接源条目原文，
  否则每合一次长一截）；`title` 缺省沿用 importance 最高的来源标题。来源取并集（同会话最高分）、
  importance/confidence/relevance 取最大、createdAt 取最早、level 取最高（可显式指定）、type 取众数、
  tag/keywords 取并集；源条目全部归档（`reason=merged:<newId>`，可 `restore` 回溯）；缺 `content` 整批拒绝。
- **`merge_show`**：全量两两扫描 active 条目，按相似簇输出（只读）。相似度同 D8：
  库内已有同模型向量走 cosine（`cluster.similarity`），缺向量回退 Jaccard
  （`cluster.lexicalJaccard`）；不额外调用 embedding。
- **`update`（D18）**：与 REST `PATCH` 同语义，可改 `level`（只开放 L0/L1/L2）；
  version 自增、旧版进 L4、`lastDecayAt` 刷新；归档条目必须先 `restore`；
  拒绝空 tag 与 title/content 同时为空。

## M8 止血 + 防回归（D19 / D20，2026-12-01）

- **水位落盘（D19）**：`tick` 先读 previous L3，水位取 `内存水位 ?? overview.json 的 msg_watermark ?? 0`。
  旧实现只用内存水位，进程一重启就归零 ⇒ 整段会话被重扫重抽。
- **L2 只吃增量（D19）**：提取输入是本轮新消息（不再整份 outline 重抽），提示词附
  「已有记忆标题 Top 80」与固定 tag 词表；`allowed type` 去掉 `summary`。
- **去重判据加固（D20）**：向量回填提前到提取/去重之前；tag 交集与同 type 由**硬门降为并列加权**
  （漂移不该阻止合并）；归一化（去空白 / 标点 / 大小写）后标题+正文完全相等 ⇒ 必合并；
  词法回退从单 Jaccard 扩成 `max(Jaccard, 2-gram Dice)`，阈值仍用 `cluster.lexicalJaccard`。
- **矛盾必须双表述（D20 用户底线）**：同题但内容不同 ⇒ **不覆盖**，写作
  `新表述 + 「此前表述（YYYY-MM-DD）」+ 旧表述`，旧 version 进 L4，`needsReview=true`。
- **`origins` 只存父级 id**：`MemoryRecord.origins: List<String>`，管道矛盾合并记 1 个父级 id、
  工具 `merge` 记各来源 id，**不递归**展开父级自己的 origins；`recall` 命中带 origins 的条目时
  追加 `  来源：id、id` 行（跳过自身 id）。
- **`merge` 增 `conflict`**：true 时把各来源原始表述按日期追加进 `content` 并置 `needsReview`；
  缺省 false 仍只写调用方给出的统一表述（D17）。
- **不在本轮**：存量重复清理、UI 展示 origins、向量回填限流改造。

## 不变量（assertions）

1. **tag / type / version 三者必备**：缺任一个的条目视为损坏，`MemoryRecord.tryFromJson` 返回 null，
   `readAll` 跳过并累积到 `lastCorrupt` 由调用方记日志——不静默补默认值（红线：不留静默失败）。
2. **version 只由存储层自增**：`MemoryDb.put(asCorrection: true)` 先原子把旧 version 落 archive，
   再写 version+1 的新条目；工具 / UI / 领域模型都不得手填 version。
3. **score 惰性、可注入时钟**：条目只存各维原始分量与 `last_decay_at`，衰减在 `score()` 读取时
   作为全局乘数计算，不写盘、不改字节——分数变化不得触发系统提示词快照重建（D1）。
4. **L0 frozen / 各层半衰期从配置读**：不再有第二个半衰期常量；默认 `0/180/30` 天（D7）。
5. **D10 可复用**：`MemoryRecord.reusableUnder()` 仅对 L1 + active 生效，
   需 `sourceCount ≥ minSources` 且 `scoreSum > minScoreSum`；同会话多来源取最高分、不重复累加。
6. **每个阈值都是配置字段**：`MemoryConfig` 覆盖方案 D7~D11 全部权重 / 阈值 / 预算 / TOP N，
   无硬编码常量；UI 记忆管理页（M5）直接编辑（D11）。
7. **迁移幂等 + 原文件保留**：`migrated.json` 存在即跳过；旧 `memory.md` / `system_prompt.md`
   不删除（system_prompt 与 yaml 不同则落 `legacy_system_prompt.md.bak`）。
8. **记忆脱离工作空间**：记忆存数据根（D2），不经过 `PrivateWorkspaceIO` 的 `.self/xxx` 翻译；
   SSH agent 的记忆也写本机——迁移时通过注入的 `MemoryFileReader` 读远端旧文件，读不到则跳过并记日志。
9. **失败可读**：旧文件读不到、条目写失败、config 损坏都走日志 / 回包，不阻塞启动（红线）。
10. **管道纯编排可测**：`memory_pipeline.dart` 只依赖注入的 `MemoryLlm` / `MemoryEmbedder` /
    时钟 / `readMessages`，不直接触网、不依赖真实时间（CONTRIBUTING §2）。
11. **单飞**：同一 `agentId|sessionId` 同时只跑一个 `tick`；并发调用直接跳过并回可读原因。
12. **去重/合并口径唯一**（D8 + D20）：同模型向量优先 cosine（阈值 `cluster.similarity`），
    缺向量回退 `max(Jaccard, 2-gram Dice)`（阈值 `cluster.lexicalJaccard`）；
    tag 交集与同 type **只作并列加权，不再是硬门**；归一化标题+正文完全相等必合并；
    内容相同 ⇒ 合并来源（同会话取最高分），内容不同 ⇒ **两种表述并存**（新的在前、旧的带日期在后，
    version+1，旧版进 L4，`needsReview` = true）。
13. **L2→L1 提升与 L1 复用分开判**（D10）：`promotableUnder`（L2 够格提升）与
    `reusableUnder`（已是可复用 L1）是两个语义，不能合并——早先合并导致 L2 永远提不上来。
14. **衰减不删、L0 不归档**：score < `archiveThreshold` ⇒ 进 L4（可 recall）；L0 frozen 永不归档。
15. **降级不静默**：无 embedding 模型 / embedding 失败 ⇒ 去重回退 Jaccard 并标 `degraded`；
    LLM 失败 ⇒ 结果里带可读 error，不吞。
16. **记忆段只在快照重建时注入**（D1）：provider 同步读缓存、不做 IO；预热由
    `promptStatePrewarm` 在钉住前完成。注入后字节钉住，来源变化不触发重建。
17. **两处拼装同字节**：会话生成与压缩估算都走 `systemPromptWithWorkspace`，
    记忆段是最后一节；回归钉子见 `test/memory_prompt_pin_test.dart`。
18. **工具不阻塞对话**：管道 `tick` 永远 fire-and-forget；单飞冲突与异常只记日志。
19. **向量分槽不覆盖**（D13）：`embeddings` 以模型 id 为 key；切换模型只补当前槽，旧槽保留；
    正文修正使旧向量失效时才整体清空并按当前模型重算。
20. **归档可回原层**（D15）：归档写 `original_level`，恢复默认按它回 L0/L1/L2；旧数据缺该字段回 L2。
21. **活跃即续命**（D14）：同内容合并、L1 提升、正文修正都刷新 `lastDecayAt`。

## 测试

```powershell
cd plugins/tree.agent
<dart> test test/memory_config_test.dart test/memory_record_test.dart test/memory_db_test.dart \
  test/memory_tool_test.dart test/memory_section_test.dart test/memory_prompt_pin_test.dart \
  test/memory_delegate_test.dart test/memory_pipeline_test.dart
```

覆盖：默认值与校验（D7~D11）/ 读容忍写严格 / 静态分 × 全局衰减（假时钟）/ 向量分槽与回填 /
schema 强制字段 / D10 来源累加 / version 自增与归档原始层级 / 损坏条目跳过 / 迁移幂等与 legacy 备份 /
工具参数与 id 防覆盖 / 混合检索 / 记忆段预算与 TOP N / 两处拼装同字节与快照前后钉住 /
快照查看器的 source 与 dirty。
全部用临时目录 + 假时钟 + 注入的 file reader，不依赖真实网络 / LLM / 睡眠。
