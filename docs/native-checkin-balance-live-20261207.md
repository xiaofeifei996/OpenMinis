# WorkBuddy / TRAE 签到后剩余积分刷新修复

## 目标与边界

修正签到后仍沿用上一份剩余积分的刷新时序。只使用服务商原有余额接口的真实返回值：WorkBuddy 为资源摘要 `TotalCredits`，TRAE 为权益响应中纯 TRAE 的 `traeRemainingBalance`。不把签到奖励加到账面余额，不用 status 的积分替代余额，不猜零或合计。

## 修复的源级问题

### WorkBuddy

- 旧自动入口在 `checkedToday` 时直接返回：今日已签到并不代表剩余余额未变化。现在已开启的国内账号在前台事件仍读取 status 与资源摘要；若启动时已经确认今日签到，本次自动流程只读，即使随后 status 返回未签到也不额外发 claim。
- 旧有效刷新只清 error、未清 `Record.balance/credits`：请求失败或取消后详情仍可能呈现上次额度。现在由新接纳的引擎 flight 统一撤销旧输入框观察和旧详情余额；合并等待者、晚恢复等待者不再重复清除其他请求的新结果。
- Billing URLSession 显式关闭本地 URLCache，请求忽略本地缓存。此项为防旧响应加固，不是已通过实际 HTTP 抓包证明本次问题由缓存命中引起。
- 配置代际进入引擎 Account 与 flight 相等性检查，防止配置 A→B→A 或账号替换后，旧等待者/旧请求继续以新身份发布或补发动作。

### TRAE

- 旧流程等整个 status/claim/确认链结束才撤销旧 QuotaStore 余额，早先权益记录在该期间也仍可见。现在在身份、配置、前台租约全部验证且正式接纳本次动作之后，先清 pending、撤销输入框旧余额并重置旧权益显示，再开始签到。
- 已有的 status → 必要 claim → 二次 status → 独立权益刷新顺序不变，签到错误后的独立权益刷新也保留。新权益仅在引擎 post-await/post-parse 验证通过后桥接到 QuotaStore。

## 界面同步保持的契约

已有 `QuotaStore.revision` → 主队列重读 → `contextUsageHint` 内容更新 → UIKit/语音显示链路继续复用。此次不是补一个之前不存在的订阅，不通过强制递增 generation、重建整个输入框或定时轮询掩盖旧数据。

同代更新只替换可显示内容，保持 5 秒翻页、三轮预算、语音窗口与“已输入/再次聚焦即消费”的规则。当前绑定模型/实例与凭据隔离不变；未知或失败不显示旧额度。没有上下文提示时仍不凭余额凭空创建公告。

## 测试与交付限制

新 `test_native_checkin_balance_live.py` 提取真实生产引擎、余额模型和 QuotaStore 方法；配合既有通用余额、Coordinator、语音、WB/TRAE 回归覆盖更新、失败、重试、并发与晚回。Store 生命周期、Combine 调度和实际 UIKit/SwiftUI 渲染应明确区分为结构检查与隔离夹具，不等于端到端真机验证。

本机没有 swiftc/Xcode。`--require-swift` 在缺编译器时必须失败，不能把 skip 算作通过。CI 已准备严格执行与证据上传，但本轮仅本地实现；未获新的推送构建授权前不触发 CI。未读取实际凭据、未进行真实签到、未生成新版 IPA。
