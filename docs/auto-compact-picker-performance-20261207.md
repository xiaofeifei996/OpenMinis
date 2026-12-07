# 自动条目预算压缩与模型列表性能修复

日期：2026-12-07。基线：`d87760fd7f745a4b1211547850045b29d2ea0b39`。工作分支：`fix/auto-compact-picker-performance-20261207`。

> `7becd74` 已推送。首轮 CI `47761412617` 的模型搜索 helper 出现 Swift 类型推断超时，picker baseline 与完整 App 均编译失败，没有 IPA；后续补修的最终结果以对应新提交的严格 CI 和交付记录为准。本地静态检查不代表编译成功。

## 用户反馈

1. 自动压缩偶发显示 `Automatic compaction could not reduce model history below 95 entries...`，用户希望自动恢复，不依赖手动 `/compact`。
2. 聊天过程中打开模型选择弹层，滑动列表存在卡顿。用户截图包含分组、多服务商、余额、测速徽章以及单服务商 160 个模型。

## 已定位问题与安全约束

### 自动压缩

既有实现按实际 Provider 转换与清洗后的模型条目数触发 95 条保护，并在摘要后验证新 marker、条目减少及条目数低于 95。默认保留近 3 轮真实用户请求及其助手/工具记录；`trimWarmUpToFit` 只按 Token 预算裁剪。工具密集场景下，Token 下降不等于条目数下降。统一失败文案也未区分摘要失败、无进展与条目仍多。

修复方向：在 Token 预算之外加入真实出站条目预算。仅在已有有效摘要覆盖的范围里自动调整保留历史，完整保留未摘要的尾部与待处理请求；工具调用与结果不能被任意拆开。单轮工具密集场景也要覆盖。不得仅按 UI 气泡数/助手消息数计数，不改 cache key，不删除原始消息、不改账号，不自动重放已经收到上游错误的业务请求。自动恢复必须有界，网络摘要失败仍不能保证无条件继续。

### 模型选择列表

静态源码核对发现：搜索投影在多个 computed getter 中重复执行；候选构建重复读取会排序的全表 getter；header 重建服务商顺序字典；分组可用性计算位于渲染路径，可经凭据缓存冷读触发同步 Keychain。现有 entry index、稳定 row id、独立延迟状态对象以及原生余额 watcher 已存在，不应为修复重复实现或删除。

修复方向：针对输入版本缓存投影与候选快照，body 只读结果；去重并异步计算可能阻塞的分组凭据状态；隔离聊天 sheet 非相关刷新，同时确保 session/config/auth 变化穿透。保留实时余额、测速、搜索、折叠、实时选中、服务商编辑与能力标签。不能把“打开时完全冻结”或“删除余额/测速”当性能优化。

## 本地落地范围

- 条目预算目标为 80，触发与发送前 fail-closed 保护仍为 95；计数走真实 Responses 转换/清洗入口，并先应用请求图片预算。
- 只裁剪摘要已覆盖的 warm-up。当前真实用户原文单独保留，系统提醒与内部回调不关闭该保护；调用/结果 ID 按同一 canonical key 校验。Token 裁剪也核对未摘要尾部配对，不以删掉工具结果来绕限。
- warm-up 决策按会话、entry、model、凭据 epoch、实际窗口和配置校准隔离；重放不得把相对删除数套用到另一条消息投影。摘要生成及 marker 写入前后检查完整前缀快照，变化时拒收并撤销新 marker。
- 列表使用有界候选缓存和搜索投影缓存，渲染只读已发布值。组成员凭据探测按 provider 去重，移至后台且绕过共享 Bool 缓存；前台以 15 秒 TTL 重新核对，取消及身份变化使晚到结果失效。此 TTL 不是服务器 token 有效性验证。
- `ProviderConfigStore.configEpoch` 由真实 `config.didSet` 同步推进，覆盖不调用 `save()` 的云同步替换；sections/group/search 与 availability 最终发布检查使用同一 epoch。原 `configRevision`、保存和 OAuth/余额围栏的语义不变。
- session 内容仅在相同非空 session ID 时允许 equatable 复用，内部继续观察 store 的实时选择及配置；nil session 创建闭包不假定等价。

上述为源码实现范围，不等于 Swift 编译、真实 Keychain/云同步交错或真机滚动已验证。独立审查及执行证据另见收尾归档。

## 验收

新增严格 Swift 回归入口（已接入工作流；首轮 picker 编译失败后需在新提交重新执行）：

```sh
python3 scripts/test_auto_compact_count_budget.py --require-swift --emit-dir build/auto-compact-count-budget
python3 scripts/test_model_picker_performance.py --require-swift --emit-dir build/model-picker-performance
```

- 源码提取必须逐字对应生产 helper/切片；模拟网络、假 Keychain 和操作计数不等于真实系统行为。
- 静态模式明确 `--static-only`；缺少 Swift 编译器时严格模式必须失败，不能记作 runtime 通过。
- 条目预算覆盖摘要覆盖边界、工具配对、单轮密集链、取消、无进展、模型切换与恢复有界性。
- 列表覆盖相同输入不重复投影、查询/config 变化刷新、过期异步结果不回填、身份稳定及原有功能接线；不使用某台设备上的绝对毫秒数作伪性能承诺。
- 旧百轮防护、余额刷新、签到隔离、输入框余额、simple completion 与测速静态回归不能弱化；完整 iOS 编译及实际 Swift runtime 需后续精确提交 CI。

## 首轮编译失败的窄补修

`7becd74` 的 `ModelPickerSearch.project` 将泛型 `enumerated().compactMap`、可选带标签 tuple、三元比较、`sorted` 与 key-path `map` 链在同一表达式中；Xcode 及逐字提取的 Swift baseline 均实际报告类型检查超时。

补修只将其拆成显式类型的 `(offset: Int, entry: Entry, score: Int)` 数组、逐项评分追加、原地排序与独立映射。正分筛选、降序分数、同分按原 release-ranked offset、provider-label 全命中分支、全局显示上限及完整总数不变；没有禁用搜索、抬高编译器阈值、弱化严格测试或移除余额/测速功能。压缩生产代码不在本次窄补修范围。

## 打开模型列表时挂起流式 UI（`[T-picker-open-suspend]`）

上一轮的 picker 侧优化只缩小了 picker 自身的重算范围，但“任务运行时打开模型列表仍然卡顿”的主因在**下层**：`.sheet` 呈现不会卸载下面的聊天页，`AIChatViewModel` 仍被观察，于是每个流式 chunk 照样在 picker 滑动的同一批帧上重算聊天 body（markdown 解析 + 布局）。

处理方式复用已有的唯一闸门，不新造状态：

- `AIChatView` 在 `showModelPicker` 上接 `.onChange`，调用 `vm.setStreamingUIUpdatesSuspended(shown, caller: "modelPickerSheet", file: #fileID)`——与滚动拖拽挂起/恢复完全同一条路径。
- 恢复走 `setStreamingUIUpdatesSuspended(false)` 的既有收尾：`flushDeferredStreamingTextUpdateIfNeeded()` 先落地被推迟的正文，`clearStreamingUIUpdatesSuspended()` 清标志并触发 Coordinator 的 resume hook 重建被推迟的快照，再 `objectWillChange.send()` 让工具状态视图重取，因此挂起窗口内不会丢内容，只是错开到关闭 sheet 后一次性到位。
- `onDisappear` 补一个防御性配对：带着 picker 离开页面（返回/切 tab）时把闸门关掉，避免把仍被缓存、仍在流式的 VM 永久卡在挂起态；这与既有 `loadSession` 的挂起泄漏清理同类，但更早一次性闭合。

行为边界：挂起只影响流式正文/快照的 UI 落地，不取消请求、不改 SSE 解析、不缓冲丢弃工具事件；网络与持久化路径未变。断言覆盖 sheet 块内的接线、恢复必须走 chokepoint（flush + clear + republish，防止被改成裸置 `false` 丢内容）以及离开页面的配对清理。

## 边界

本机无 Swift/Xcode 时仅提供静态及提取证据。未取得用户设备 Instruments/滚动帧时间数据，也未调用真实服务商或签到接口。基线 d87760f 的既有成功 CI/安装包不代表此修复已编译通过。
