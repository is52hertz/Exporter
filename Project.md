# Project.md — Exporter 交接文档

> 给下一个 AI / 开发者的完整交接。本文件记录架构、已实现功能、关键决策与约束、约定与坑。
> 持久化的编码规则见 `AGENTS.md`；本文件可包含进度与路线图。

---

## 1. 项目目标

`Exporter` 是一个 Apple 原生 App（Swift + SwiftUI），读取用户授权的 **HealthKit** 健康/健身数据，归一化为统一 schema 的 **JSON**，并能：
- 在本机**预览**、通过 `ShareLink` **分享/复制**；
- **POST** 到用户配置的远程 API。

候选（未做）：快捷指令（App Intents）让用户自动保存/转发。

**分发**：自用/个人，不上架。**bundle id**：`cn.Teethe.HealthExporter`。

## 2. 需求确认（与用户逐项敲定的决策）

- **平台**：只为 iPhone (iOS 26) 设计和测试。app target 已收窄为 iOS-only（macOS 无 HealthKit），但 `TARGETED_DEVICE_FAMILY = "1,2,7"` 仍包含 iPad（及以 iPad 兼容方式运行的 Apple Vision），未适配也未测试；是否收窄设备另定。Watch / 快捷指令留后续。
- **发送触发**：手动发送（预览里点「发送到 API」）；另有可选的后台增量推送（默认关闭，见 §6「后台增量推送」）。
- **数据点（全量）**：覆盖 iOS 26.5 SDK 全部可读类型 —— 120 quantity + 69 category + 8 特殊类型（体能训练 / 心境 / 心电图 / 听力图 / GAD-7 / PHQ-9 / 视力处方 / 用药记录）+ 6 项个人特征（profile）。目录数据驱动（`HealthMetric.registered`，由 SDK 头文件机械生成，官方中文名），新增指标只需在注册表加一行。
- **时间范围**：两种模式——**增量**（`HKAnchoredObjectQuery` anchor 持久化）与**指定时间段**（首页名称）。
- **JSON schema**：自设计（见 §4）。
- **API 认证**：尚未定 → 发送层做成可插拔协议，现支持「填 endpoint + 可选 Authorization 头 POST」或「本机预览/分享」，认证方式定了再补具体实现。
- **UI**：必须符合 HIG，采用 iOS 26 **Liquid Glass**。

## 3. 架构与文件结构

工程在 `Exporter/`（含 `Exporter.xcodeproj`）。**Xcode 同步文件夹**（PBXFileSystemSynchronizedRootGroup，objectVersion 77）——`Exporter/Exporter/` 下新增的 `.swift` 自动加入 target，无需手改 pbxproj。

```
Exporter/Exporter/
  ExporterApp.swift            @main，WindowGroup → ContentView
  ContentView.swift            主界面（授权/模式/指标/导出/确认弹层）
  Exporter.entitlements        com.apple.developer.healthkit + healthkit.background-delivery
  InfoPlist.xcstrings          本地网络用途字符串（en / zh-Hans）
  Health/
    HealthMetric.swift         全量数据类型目录：197 项（120q+69c+8特殊）+ HealthCategory 14 分类（纯描述符，nonisolated）
    HealthKitManager.swift     授权（标准+逐对象）+ 查询（并发窗口 12）+ 按 kind 分派转换 + 全部值名称表 + profile 读取 + 后台分页读取
    HealthQueryEngine.swift    查询启动/停止（可注入假实现）+ QueryCompletionGate（取消、迟到回调只收尾一次）
    PerObjectAuthSequencer.swift  逐对象授权面板依次请求
    BackgroundDelivery.swift   后台推送入口：HKObserverQuery + 后台投递登记、唤醒排队、钥匙串恢复
  Model/
    HealthSample.swift         归一化中间模型（nonisolated Sendable，extra 携带特殊类型附加列）
    JSONValue.swift            附加列递归值类型（number/string/array/null）
    ExportProfile.swift        个人特征（出生日期/性别/血型/肤型/轮椅/活动模式）
    ExportDocument.swift       schema v3 顶层文档：分组 + columns/rows + extraColumns + profile + 来源索引表
    SyncMode.swift             导出模式枚举（增量 / 指定时间段）
  Export/
    JSONExporter.swift         自定义字符串序列化器（nonisolated，row 单行紧凑排版）
    Sender.swift               ExportSender / ExportFileSender 协议 + HTTPSender（主/备用、从文件上传）+ SenderError（nonisolated）
    BackgroundPush.swift       后台推送一轮：分页读取 → 编码 → 发送 → 确认后提交后台进度（整轮 25 秒期限）
    BackgroundSendNotifications.swift  后台推送的本机通知（默认关闭）
    NoticeLane.swift           同一通知 identifier 的撤回 / 添加按顺序在后台串行队列执行
  Store/
    AnchorStore.swift          增量 anchor 持久化（nonisolated struct，UserDefaults）
    AppSettings.swift          @MainActor @Observable 用户配置（地址 + Authorization 头存钥匙串，其余存 UserDefaults）
    ExportFileStore.swift      导出文件目录 Application Support/Exports（文件保护、不进备份、启动清理）
    EndpointRecordStore.swift  钥匙串封装：地址与鉴权作为一条绑定记录（AfterFirstUnlockThisDeviceOnly），每次保存写新候选项、读回核对后才切换 UserDefaults 里的生效 id；EndpointRecordVault 在后台串行队列读写
  UI/
    ExportModel.swift          @MainActor @Observable，UI 状态/流程单一来源（懒探测：加载中/已结束、回前台刷新）
    JSONPreviewView.swift      预览 sheet：摘要卡（含「未能读取」的指标）+ 截断片段 + 文件 ShareLink + 发送
    SettingsView.swift / SettingsEditor.swift  主/备用地址、Authorization 头、后台推送与通知、大导出阈值、UUID 开关（草稿，点「完成」才生效）
    RecoveryCopy.swift         保留文件再发 / 文件校验相关文案
Exporter/Config/Info.plist     本地网络用途与 NSAllowsLocalNetworking（与生成的 Info.plist 合并）
ExporterTests/                 单测（Swift Testing），查询走注入的假引擎，不读真实健康数据
```

**分层职责**：Health（读取）→ Model（归一化数据）→ Export（编码/发送）→ Store（持久化）→ UI（展示/协调）。

## 4. JSON Schema（v3）

`ExportDocument` 经 `JSONExporter`（自定义字符串序列化器，非 JSONEncoder）输出。设计目标：消除逐条对象的键名/uuid/双时间戳冗余，对 LLM 与人都好读 —— 顶层美化缩进、**每条样本 row 单行**：

```json
{
  "schemaVersion": 3,
  "exportedAt": "ISO8601",
  "device": { "model": "iPhone", "os": "iOS 26.5" },
  "range": { "mode": "incremental|range", "start": "ISO8601?", "end": "ISO8601?" },
  "profile": { "dateOfBirth": "1990-01-31", "biologicalSex": "male", "bloodType": "oPositive" },
  "sources": ["Apple Watch", "iPhone"],
  "metrics": {
    "heartRate": {
      "category": "heart",
      "unit": "count/min",
      "count": 9800,
      "columns": ["start", "durationSec", "value", "source"],
      "rows": [
        ["2026-06-09T08:00:00Z", 0, 72, 0],
        ["2026-06-09T08:00:05Z", 0, 73.5, 0]
      ]
    },
    "workout": {
      "category": "workout",
      "count": 12,
      "columns": ["start", "durationSec", "value", "source", "kcal", "distanceKm"],
      "rows": [
        ["2026-06-09T18:00:00Z", 1800, "running", 0, 320, 5.2]
      ]
    },
    "stateOfMind": {
      "category": "mindfulness",
      "count": 3,
      "columns": ["start", "durationSec", "value", "source", "kind", "classification", "labels", "associations"],
      "rows": [
        ["2026-06-09T21:00:00Z", 0, 0.5, 1, "momentaryEmotion", "pleasant", ["happy", "calm"], ["fitness"]]
      ]
    }
  }
}
```

- 按指标分组：`type`/`category`/`unit` 提升到组级；`unit` 仅 quantity 组有。
- 时间 = `start`（ISO8601）+ `durationSec`（整数秒）；瞬时样本（如心率）时长为 0。
- `source` 列是顶层 `sources` 数组的下标（来源名去重）。
- quantity 的 `value` 是数字（整数值不带 `.0`），category 的是字符串（值名称表见 `HealthKitManager.categoryValueName`：睡眠阶段、症状 severity、经期枚举等；事件型 `notApplicable` → `"occurred"`）。
- **特殊类型附加列**（`HealthMetric.extraColumns`，主值 = value 列）：
  - `workout`：value=运动类型（英文驼峰，`workoutActivityName` 全表），+`kcal`/`distanceKm`
  - `stateOfMind`：value=愉悦度 (-1…1)，+`kind`/`classification`/`labels`/`associations`（嵌套字符串数组）
  - `electrocardiogram`：value=分类结果，+`avgBPM`/`samplingHz`/`voltagePoints`（仅摘要，不含逐点波形）
  - `audiogram`：value=测试点数，+`points` = `[[频率Hz, 左耳dBHL?, 右耳dBHL?], …]`
  - `GAD7`/`PHQ9`：value=得分，+`risk`
  - `visionPrescription`：value=glasses/contacts，+`issued`/`expires`
  - `medicationDoseEvent`：value=记录状态（taken/skipped/…），+`concept`/`dose`/`doseUnit`
- 省略约定：对象可选键缺省不写；row 单元格仅在附加列缺测时为 `null`（定宽行）。
- `profile`：个人特征（characteristics），无任何已授权项时整体省略。
- 设置「样本包含 UUID」开启时，`columns` 末尾追加 `"uuid"`（接收端精确去重用；**默认开**：没有存储值时为开，旧版本存下的关在升级后一次性改为开，之后存的开或关原样保留，见 §6）。
- metrics 按 `HealthMetric.registered` 顺序、组内按 start 升序；开始时间相同的样本先按目录顺序、再按样本 UUID 排（关闭 UUID 输出也在内部这样排），同一批输入或同一页内行序和来源下标稳定，不承诺后台跨页全局有序。单测锁定。
- 历史：v1（逐条对象数组）→ v2（分组紧凑行，commit `3db83a4`）→ v3（全量目录 + profile + extraColumns）。无线上接收端兼容包袱。

## 5. 已实现功能

### MVP（commit `84af50d`）
- HealthKit 只读授权（`requestAuthorization(toShare:[], read:)`）。
- 增量（anchored）与日期段（sample query）读取，归一化为 `[HealthSample]`。
- JSON 编码、预览 sheet、`ShareLink` 分享、`HTTPSender` 占位发送。
- 标准系统大标题 UI + 工具栏设置；指标多选、模式分段、日期选择。

### 体验与性能改进（commit `4f2372f`）
1. **异步导出 / 不卡 UI**：根因是工程 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` 让所有代码默认在主线程。把数据/查询/编码标 `nonisolated` 移出主线程；编码走 `Task.detached(.userInitiated)`；UI 状态仍在主线程更新。
2. **性能**：各指标查询用 `withThrowingTaskGroup` 并行（原为串行 for）。
3. **授权按钮可再触发**：HealthKit 面板系统只弹一次。用 `getRequestStatusForAuthorization` 判断——未决弹面板；已决（`.unnecessary`）弹说明 alert + 「去设置」（`openSettingsURLString`）。按钮文案动态。
4. **轻量探测显示状态**：展开分类时跑 limit=1 查询（`probeLatest`，所有分类共用 12 项有界窗口），保守标注每个指标「最近 X」/「无数据或未授权」；查询未返回时显示「探测中…」，除明确授权错误外的查询错误标「未能读取」（15）。
5. **增量显示上次同步**：`AppSettings.lastSyncDate` 持久化，增量模式显示「上次导出：X」/「尚未导出过（将导出全部历史）」（原为「上次同步」，11 中改名；手动增量确认与跳过提示里的「上次同步 / 同步进度」也统一为「上次导出 / 导出进度」，后台推送的表述不变）。
6. **大导出确认弹层**：导出跨度 > 阈值（`largeExportThresholdDays`，默认 3 天，设置里可配）时，弹自定义弹层（非系统 alert，因 alert 文案弹出后不可更新）：先显示「估算中…」，有上限的计数查询返回后异步填入「约 N 条样本」（某项数到上限时显示「至少 N 条样本」，见 §6「估算有上限」）；按钮 **继续全部 / 仅最近 N 天 / 取消**。增量模式的跨度按**所选指标里最旧的进度时间**估算（`AnchorStore` 保存 anchor 时同时记下该指标的读取时间）。进度三态：没有可用 anchor（从未保存或解档失败，读取从头开始）/ 旧版无时间（anchor 仍有效、读取只取其后新增，按「无法确定上次同步时间，本次增量可能较多」提示）/ 带时间。所选指标都没有可用 anchor 按全部历史提示；部分指标没有可用 anchor 时，先对这些指标各做一次 limit 1、开始时间升序的探测（同样受 12 项窗口与取消约束），最早样本早于阈值或探测出错（除明确的授权未决 / 被拒外的任何查询错误，逐对象类型也一样，不沿用完整读取对逐对象类型的宽松跳过）就在完整读取前弹确认，空结果和明确未授权不提示；读后再检查一次作兜底（探测后补录的情况）。确认、「继续全部」与「仅最近」用同一批指标快照。读取 / 生成文件期间首页显示「取消」，取消后不写文件、不提交。本次所选指标全部被明确跳过（未授权）时，各模式都不生成文件、不报成功。

### 导出提速 + Schema v2（本轮）
1. **Schema v2 紧凑格式**（见 §4）：`ExportDocument` 按指标分组 + columns/rows 单行紧凑行 + 来源索引表 + start/durationSec 时间编码；UUID 改为设置开关（当时默认关，后改为默认开，见 §6）。高频数据下文件体积约缩至 v1 的 1/4。
2. **自定义序列化器**：`JSONExporter` 弃用 JSONEncoder（`.prettyPrinted` 会把 row 数组每元素炸成一行，Codable 路径也慢），改为直接字符串构建（共享 `ISO8601DateFormatter`、`reserveCapacity`、整数值不带 `.0`）。
3. **预览不再卡死**：根因是 `JSONPreviewView` 用单个 `Text` 渲染整个多 MB JSON 字符串，SwiftUI 超长 Text 布局在主线程。现改为：后台序列化 → 写导出文件（现为 `Application Support/Exports/HealthExport-<时间戳>.json`，见 §6「导出文件目录」；写成后删上一份，待恢复 / 上传中的除外）→ 截取前 64KB（按行边界）作预览片段；主线程只持有轻量摘要状态（文件 URL、字节数、各指标条数、数据范围），不再常驻 `samples`/`jsonString` 两份大数据。
4. **分享/发送走文件**：`ShareLink(item: fileURL)` 分享 `.json` 文件（替代大字符串分享）；发送 API 时用 `uploadTask(with:fromFile:)` 直接从文件上传（`ExportFileSender.send(fileAt:)`），不把整份文件读进内存；路由、回退与证据判定和内存数据相同（后台推送仍用每页有上限的内存数据）。
5. **预览 UI**：摘要卡（GroupBox：文件大小/数据范围/各指标条数）+ 截断片段 + 「预览已截断」提示。

### 全量健康&健身目录（本轮，schema v3）
1. **HealthMetric 重构**：枚举 → 数据驱动 struct 目录，197 项（120 quantity + 69 category + 8 特殊），由 SDK 头文件 `HKTypeIdentifiers.h` 机械生成（单位取头文件注释），官方中文名；`HealthCategory` 扩为健康 App 同款 14 分类。旧四指标 rawValue 不变，anchor/设置持久化兼容。
2. **HK 映射**：标识符 = `rawValue` 首字母大写 + 特例表（`VO2Max`/`UVExposure`/`AudioExposureEvent` 历史更名）；单位 = 显式 `HKUnit` 字典（25 种，不用 `HKUnit(from:)` 解析）。两者均有全量单测。
3. **转换按 kind 分派**：quantity/category 通用路径 + 7 种特殊样本类型专属转换（见 §4 附加列）；category 值名称表覆盖睡眠/症状/经期/事件等全部已知枚举。
4. **授权**：标准读集合 + characteristics 一并请求；**逐对象授权类型（视力处方/用药）绝不能进标准授权 API**（见 §13）。
5. **并发窗口**：fetch 同时最多 12 个 HK 查询（近 200 类型不再无界并发）。取消时不再补发查询，已启动的查询经 `HealthQueryEngine` 停止（`healthStore.stop`），每个查询的取消/结果/迟到回调只收尾一次（`QueryCompletionGate`）；估算、探测、读取都接在 `ExportModel` 的任务链上，新任务（即使自身已被取消）先等前一个收尾，取消后立即重开也不会两轮叠加。
6. **UI**：指标区改为 14 分类 `DisclosureGroup`（默认收起）+ 组全选 + 顶部全选/全不选 + 已选计数；探测改为懒加载（展开分类才查询该组，结果缓存，启动零查询）。
7. **Profile**：导出时后台读取个人特征，写入顶层 `profile`。

## 6. 关键技术决策与理由

- **并发隔离**：工程全局默认 MainActor。只把「纯数据 + 查询 + 编码 + 网络」标 `nonisolated`/`Sendable` 移出主线程；UI 状态类（`ExportModel`/`AppSettings`/`HealthKitManager` 的可观察状态）保持 `@MainActor`。`@MainActor` class 隐式 `Sendable`，可在任务组捕获 `self`。`HealthKitManager` 的 `healthStore`/`anchorStore` 用 `nonisolated let`（二者 Sendable/线程安全）以便后台查询方法访问。目标：编译零警告（Swift 5 模式下隔离冲突仅警告）。
- **anchor 延迟提交**（重要正确性）：读取（包括读后兜底弹确认时已读完的结果）不能立即落盘 anchor；若此时立即落盘 anchor，用户点「取消」后 anchor 已错误前移 → 下次增量漏数据。故 `fetchIncremental` **不落盘 anchor**，把新 anchor 归档为 `Data` 随 `FetchOutcome` 带回；只有用户确认「继续全部」/小跨度直接导出时才 `health.commit(outcome)` 落盘并更新 `lastSyncDate`。「仅最近 N 天」「取消」都不动 anchor/lastSyncDate。增量读取没有任何指标拿到 anchor（如全部未授权被跳过）时不生成文件、不报成功、不更新 lastSyncDate。anchor 以 `Data` 跨任务边界传递，保持 `Sendable` 零警告。
- **已导出 ≠ 已送达、发送失败可恢复**（11）：手动增量在文件写成时提交进度（离线导出约定不变），首页文案改为「上次导出」。手动发送真的发起过 POST 却没有成功（失败或结果未确认）时，预览提示文件已保留、可分享或改选「指定时间段」重新导出，**不自动重发**；这份文件记为待恢复（`AppSettings.recoverableExport`，只存文件名、摘要和原发送地址的主机名），保留 72 小时（`RecoverableExport.retention`，产品可另定），首页按结果显示「上次发送失败的文件」或「上次未确认送达的文件」（后者在重新打开的预览里注明「再发可能重复」，因为接收端可能已经收到），点按只重新打开预览，是否再发由用户点「发送到 API」决定；再发成功即清除标记。只保留最近一份，新导出不删它。
- **导出文件目录**（11）：`Application Support/Exports`（`ExportFileStore`），不进备份，目录和文件显式 `FileProtectionType.completeUntilFirstUserAuthentication`（锁屏后正在进行的上传仍需读文件，`complete` 会让它中断）。启动时 `cleanUpExportFiles()` 删除过期文件（含 `.partial` 和旧版本留在 tmp 的 `HealthExport-*.json`），跳过当前预览 / 分享的文件、正在上传的文件（`sendingFileURL`）、保留期内的待恢复文件，以及 60 秒内改过的文件（防止与刚开始的写入竞争）。
- **估算有上限**（08b，取代原「不双查」）：确认弹层的条数只用有上限的查询数出来（`HealthKitManager.estimate`：增量为从当前进度起的 anchored 查询、日期段为同谓词样本查询，每项 limit `estimateLimitPerMetric` = 2000，只计数不转换，受 12 项窗口与取消约束），决定前不再读取全部样本；数到上限的显示「至少 N 条」。「继续全部」才完整读取一次（可取消、接在任务链上）。读后兜底弹出的确认已有完整结果（`pendingOutcome`），「继续全部」直接复用、不重复查询。
- **「仅最近 N 天」语义**：走 `mode: .range`、`[now-N, now]` 局部读取，不推进 anchor、不更新 lastSyncDate，保持增量语义干净。
- **授权状态不可知**：HealthKit 不暴露读权限具体状态、对拒绝读取静默返回空且不报错 → 无法区分「未授权」与「确实无数据」。因此探测只能正向确认（读到=有数据/已授权），UI 一律保守措辞。
- **加载 ≠ 结束、查询出错不猜权限**（15）：每个分类的探测有「加载中 / 已结束」两态（`ExportModel.probeStates`），查询返回前不显示「无数据或未授权」；探测结果三态（`HealthKitManager.LatestProbe`：有日期 / 空或明确授权错误 / 其他错误 →「未能读取」）。每轮探测带代次标识，迟到的旧结果丢弃；所有待刷新的指标共用一个 12 项有界窗口，新一轮开始时旧一轮排队的不再派发、在途的经 `runOnce` 停止（停止不记成「未能读取」）。App 从后台回到前台（如去系统设置改了权限）时，在第一次挂起前一步完成：作废旧轮、清掉展开分类的旧日期并登记本轮加载中，其他已探测分类作废、再展开时重查；之后授权状态查询与探测互不等待，被更新一轮作废的旧轮既不能写回，也不会再开新一轮。读取时被跳过的指标（未授权，或逐对象类型的任何查询错误）在首页提示与预览摘要里都标「未能读取」，不说「未授权」。
- **备用地址回退规则**（05）：只有主地址在接受任何请求字节之前就不可达（`timedOut`、`cannotConnectToHost`、`cannotFindHost`、`dnsLookupFailed`、`notConnectedToInternet`，`HTTPSender.isConnectError`），且传输证据证明没有请求到达主地址（`provesNeverConnected`），并且没有任何事务上报已开始 TLS 握手（`Transaction.startedSecureConnection`，来自 `secureConnectionStartDate`；只用于路由，不参与送达分类）时，才改发备用地址。已知边界（Teethe 决定保留超时改发）：若主地址在 TLS 握手中途卡住且 `URLSession` 返回的事务计时全为空（`secureConnectionStartDate == nil`），App 看到的是普通超时，仍会改发备用地址（包括局域网明文 HTTP 备用）。主地址或改发后的 HTTPS 备用地址遇到明确的 TLS / 证书错误（`secureConnectionFailed`、`serverCertificate*`、`clientCertificate*`，`HTTPSender.isTLSError`）**不改发**，没有最终 HTTP 状态时抛 `SenderError.secureConnectionFailed(destination:deliveryUnconfirmed:backupConfigured:)`：有证据时为失败，没有证据时仍为结果未确认（保留重复风险提示），按出错的是主地址还是备用地址（以及主地址是否配置备用地址）给出对应文案，避免备用证书出错时误导去查主地址。`SendAttempt.reason = .secureConnection`（可选字段，兼容旧存档，未知值按无原因处理；只存类别，不存地址、系统错误文本或凭据）让手动弹窗和首页「上次发送」都能看出证书原因；通知策略不变。备用地址 http 仅限局域网 IP 与 `.local`、拒绝重定向、结果不确定不切换，手动与后台一致。
- **样本 UUID 默认开**（12）：`AppSettings.includeUUID` 在 `settings.includeUUID` 没有存储值时取 `AppSettings.includeUUIDDefault`（true），启动读取时不回写。一次性迁移 `AppSettings.migrateIncludeUUIDIfNeeded`（标记 `settings.includeUUIDMigration.v1`）在 `AppSettings.init` 最先执行（前台和后台启动都先构造设置，早于任何导出 / 后台推送读取）：没有标记时，存的是关就改为开，然后写标记（没有存储值或已是开时只写标记）；先写值后写标记，中途退出会重做，结果相同。真的从关改开时，同时清掉后台连续失败计数并丢弃通知展示版本（构造时重新生成），与平时改 UUID 一样作废旧配置的通知状态；之后的普通启动不再清。有标记后不再迁移，用户之后关掉会一直保持关，以后升级也不变。开关保留，可随时关闭。
- **钥匙串保存地址与鉴权**（02）：主/备用地址与 Authorization 头作为一条记录存钥匙串（见 §3 `EndpointRecordStore`），读不出时停止发送，不退回无鉴权或旧地址。
- **后台增量推送**（第一、二批）：默认关闭；设置页里打开开关后只有点「完成」才生效，点「取消」或下滑关闭不会开启，关闭立即生效。只推送所选的常规样本（逐对象授权类型除外）。`HKObserverQuery` + 后台投递唤醒后，每页最多 5000 条（`HealthKitManager.backgroundPageSize`），整轮从观察回调起 25 秒内收尾（`BackgroundPush.roundDeadline`）。后台进度与手动导出进度分开保存（`backgroundAnchor` 前缀），一页收到完整成功响应后才提交该页进度；读不出健康数据时进度保留、之后重试，首页单独显示后台读取状态。可选本机通知（默认关闭；连续两批未确认送达时提醒，可选成功也提醒），不显示具体地址；同一 identifier 的撤回 / 添加经 `NoticeLane` 按顺序执行。
- **首次增量 = 全部历史**：用户选择**不加硬上限**，靠确认弹层告知；`fetch(maxLookback:)` 留参数活口，本轮未接 UI。
- **ExportModel 不 import HealthKit**：通过 `HealthKitManager.isAuthorizationDetermined(for:) -> Bool` 等 Bool/中性返回值避免在 UI 层引入 HK 类型；`FetchOutcome` 是本模块内类型，ExportModel 仅持有/回传不触碰其内部 HK 成员。

## 7. 平台与工程配置

- **工具链**：Xcode 26.5 / iOS 26.5 SDK（云端构建用 Xcode 27.3）。`IPHONEOS_DEPLOYMENT_TARGET = 26.5`。
- **target**：`SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"`（app target，已从默认的含 macosx/xros 收窄；因 macOS 无 HealthKit）。`TARGETED_DEVICE_FAMILY = "1,2,7"`（iPhone / iPad / Apple Vision 以 iPad 方式运行），实际只为 iPhone 设计和测试。
- **Info / 权限**：`GENERATE_INFOPLIST_FILE = YES`，另有 `INFOPLIST_FILE = Config/Info.plist` 提供本地网络用途（`NSLocalNetworkUsageDescription`，本地化在 `InfoPlist.xcstrings`）和 `NSAllowsLocalNetworking`；`INFOPLIST_KEY_NSHealthShareUsageDescription` 注入健康数据用途；`CODE_SIGN_ENTITLEMENTS = Exporter/Exporter.entitlements`（`com.apple.developer.healthkit` + `healthkit.background-delivery`）。
- **签名**：`DEVELOPMENT_TEAM = LT98S43NKA`（付费团队，拥有专用 App ID `cn.Teethe.HealthExporter`，已开 HealthKit），automatic。模拟器构建无需 provisioning。
- **App 图标**：Icon Composer **`.icon`** 包（iOS 26 Liquid Glass，矢量层 + 渐变，非 PNG 切图），放在同步文件夹内 `Exporter/Exporter/AppIcon.icon`，随同步组自动入 target；`ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon` 直接指向它，构建时 actool 自动渲染各尺寸 PNG 回退。**默认空的 `AppIcon.appiconset` 已删除**（与 `AppIcon.icon` 同名会歧义；下一个 agent 别再去 `Assets.xcassets` 找图标集）。

## 8. UI / HIG 决策

- **Liquid Glass**：iOS 26 SDK 编译时标准组件自动获得玻璃外观。主操作按钮用 `.buttonStyle(.glassProminent)`，次级用 `.glass`。不滥用、不 glass 叠 glass、不手搓玻璃。
- **标题布局（一段插曲，结论持久）**：曾尝试自定义 header 把大标题与齿轮放同一行，用户指出 Apple 健康/音乐/App Store 的「大标题左 + 圆形账户/设置按钮右、同一行」本就是标准模式（见记忆 `hig-large-title-trailing-button`）。**最终采用标准系统大标题导航栏 + 工具栏齿轮**（系统统一边距，避免自定义 padding 偏多），并以此为提交基线。若日后要做 Apple-Health 式同行标题，应把标题区作为可滚动内容首行、不要 `.background(.bar)` 假工具栏、不要 `safeAreaInset` 钉死。
- **确认弹层**用自定义 overlay（卡片 + `.regularMaterial`）而非系统 `.alert`，以支持条数异步填入与 `.numericText()` 过渡（alert 弹出后文案不能更新）。无障碍（19）：弹层盖住整个导航栈；卡片放不下（最大辅助字号、横屏）时可滚动，辅助字号下卡片放宽；显示时底层对读屏隐藏、弹层为模态，读屏焦点落在标题；双指擦除（escape）和键盘取消键等同「取消」；估算条数从无到有时播报一次（观察挂在常驻视图上，弹层出现的第一帧就已有条数时也播报；排队播报，不打断标题的朗读）。

## 9. 已知限制 / 平台约束

- 标准健康数据的授权面板系统只弹一次，App 内无法重新弹（只能引导去设置）；逐对象授权的用药记录和验光处方不受此限，可在「健康权限已设置」里选择「选择用药记录和验光处方」重新选择。
- 探测无法区分「未授权」与「无数据」（见 §6）。
- 模拟器 HealthKit 数据极少，且 `simctl` 无法模拟点按 → 确认弹层、真实读取、性能需**真机**验证。
- macOS 未支持（target 仅 iOS）；iPad / Apple Vision 虽在设备族里，但未适配、未测试。
- **ECG 仅导出摘要**（分类/平均心率/采样率/电压点数），不含逐点波形（每条 ~15000 点，体积失衡）。
- **用药**：仅导出剂量事件；`concept` 为标识符字符串（药物名需 `HKUserAnnotatedMedicationQuery`，留后续）；授权经由「按药物逐对象授权」面板。
- **授权是三段式**：健康数据（标准面板）→ 用药（逐对象）→ 验光处方（逐对象），三个系统面板依次弹出且无法合并；App 在发起前用 alert 预告流程。
- **不导出**：训练 GPS 路线（HKSeriesType）、活动圆环摘要（三环已含于 quantity）、临床记录（需特殊 entitlement + FHIR）。

## 10. 路线图（候选，未做）

Watch + iPad 适配（或收窄设备族）、App Intents / 快捷指令、真实 API 认证（如 OAuth）、扩展全量健康指标、把 `maxLookback` 接入 UI。

## 11. 命令

```bash
# 构建（模拟器）
xcodebuild -scheme Exporter -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
# 单测
xcodebuild test -scheme Exporter -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:ExporterTests
# 安装运行 + 截图
xcrun simctl boot "iPhone 17 Pro"; \
xcrun simctl install booted <Exporter.app 路径>; \
xcrun simctl launch booted cn.Teethe.HealthExporter; \
xcrun simctl io booted screenshot /tmp/shot.png
```

## 12. 提交历史

- `84af50d` — Exporter MVP：HealthKit → JSON 导出（第一版 UI）。
- `4f2372f` — 体验与性能改进：异步导出、并行查询、授权/状态可见性、大导出确认、anchor 延迟提交。
- `3db83a4` — schema v2 紧凑格式 + 文件落盘预览：导出提速、预览不再卡死（feat/json-export-v2 分支）。
- `db05de4` — 全量健康&健身数据目录（197 项）+ schema v3：数据驱动目录、特殊类型、逐对象授权修复、分类折叠 UI（feat/full-health-catalog 分支）。

## 13. 坑 / 注意

- **SourceKit 跨文件索引滞后**：在 Xcode 之外用工具新增/改文件后，编辑器常报「Cannot find type X in scope」误报，但 `xcodebuild` 干净通过。处理：`⌘B` 重新编译 / `⇧⌘K` 清理 / 重开工程。**以 `xcodebuild` 结果为准，别被实时报错带偏。**
- **逐对象授权类型会炸标准授权 API**：把 `visionPrescriptionType` / `medicationDoseEventType` 放进 `requestAuthorization` 或 `getRequestStatusForAuthorization` 的读集合 → HealthKit 抛 `NSInvalidArgumentException`（启动即崩，曾踩）。必须走 `requestPerObjectReadAuthorization`（用药目标是 `userAnnotatedMedicationType`），并对这两类的查询失败做容错。`requiresPerObjectAuthorization()` 对 dose event 类型返回 false，不能只靠它过滤 —— 需按 kind 显式排除。
- **历史更名标识符**：`environmentalAudioExposureEvent` 的原始字符串仍是 `HKCategoryTypeIdentifierAudioExposureEvent`；机械拼接标识符时需特例表（另有 `VO2Max`/`UVExposure` 大小写）。单测 `everyMetricResolvesToSampleType` 全量守护。
- **部分类型授权面板不展示（真机踩坑）**：地区/设备功能限制下个别类型（如问卷评估、房颤负荷等）不会出现在授权面板，用户无法授予 → 该类型永远 `notDetermined`：① `getRequestStatusForAuthorization` 对全集永远返回 `shouldRequest`（授权按钮状态需用 `settings.hasRequestedAuthorization` 持久化兜底）；② 查询抛 `errorAuthorizationNotDetermined`（fetch 必须按指标跳过并上报 `skippedMetrics`，不能让单指标炸掉整体导出）。真机现象：授予全部权限后导出仍弹 "Authorization not determined"、按钮不变「管理」。
- 同步文件夹下别手动往 pbxproj 加源文件引用（会重复）。
- `AGENTS.md`（及其符号链接 `CLAUDE.md`）曾是从别的仓库复制来的，已重写为本项目约定。
- 提交前确认 `xcuserdata/` 未被纳入（已 gitignore）。
