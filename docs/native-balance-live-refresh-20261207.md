# WB / TRAE 独立只读余额刷新（2026-12-07）

## 问题与范围

基线 `fe35f4bb4065cacac150027c22448e0f943d223d` 已有原生余额的 QuotaStore 发布与输入框/模型列表观察链，但聊天结束没有触发权威余额查询，模型列表和通用前台调度又在 native adapter 的 `active: false` 处停止。进入编辑页会查询资源摘要/权益，因此表现为“编辑后余额才变化”。

本修复接通查询触发，不新建第二份余额，也不将每日奖励、状态积分或跨来源 combined balance 当作可用余额。适用于启用、使用原生 OAuth、没有自定义 endpoint 的 WorkBuddy 国内/国际和合格 TRAE 国内实例。TRAE 手动覆盖 token、国际或未知配置不走该通道；其它服务商原有额度路径不变。

## 触发与展示

- 实际聊天请求终止后（完整响应、失败、已发送后的取消），用该次请求构造时冻结的实例与同一次 token/stamp 记录消费。预发送取消或取凭据失败不会制造已发送消费。
- 流式响应由真正的网络行生产者在读取结束或抛错后通知，不以收到 headers、解析到 `[DONE]`、请求取消或当前选中的模型代替请求完成；401 的真实重试分别归属于各自的发送。TRAE marker 后停止内容归一化，但余额 finish 仍等待迭代终止；外层文本 parser 保持原有业务 terminal 的及时完成时机，不为了余额拖延普通 Chat/nil-native/Responses 请求的成功返回。业务结束或取消会传到实际 URLSession task；取消请求不等于余额 finish，`onTermination` 不发布余额完成。
- 打开模型列表的现有 quota watcher 可按需查询。回到前台后只选择正在观察/最近查看的实例；服务自行恢复已记录 dirty，不遍历全部账号主动请求。
- 结果仍进入现有 `QuotaStore`，由现有 revision 订阅更新已有输入框提示和列表余额。没有余额提示时不会凭空启动新的输入框轮播，也没有逐 token 的账单估算。
- 接受新余额读时隐藏旧金额，失败维持未知而不是继续展示上次成功值；刷新成功才重新显示。服务端记账可能有延迟，不能承诺每次响应后金额立即扣减。

## 只读业务端点

新增余额服务只允许 POST 到以下完整 URL：

- `https://www.codebuddy.cn/billing/meter/get-user-resource-summary`
- `https://www.workbuddy.ai/billing/meter/get-user-resource-summary`
- `https://api.trae.cn/trae/api/v2/pay/user_current_entitlement_list`

这些 POST 为语义只读。必要时沿用 OAuth 令牌正常续期，但不调用签到 Store 的 automatic/manual 入口，不发送签到 status/claim、daily-checkin 或 trial。已有用户主动/自动签到功能本身未删除，不应把本说明理解为全仓库不存在 claim。

使用独立 ephemeral URLSession，禁 URLCache、cookie 和 credential storage，拒绝所有 redirect，沿用默认 TLS 校验。没有原始 response、凭据日志或余额磁盘缓存。

## 调度与身份保护

- 单实例共享余额 flight、跨实例隔离，0.5 秒消费 debounce，成功 TTL 30 秒；TRAE 最早有效期可缩短 TTL。
- dirty 消费绕过成功 TTL；读中再次消费不会被旧 generation 清掉，成功后合并补读。
- 失败按 30/60/120/240/300 秒退避。forced 只绕过成功 TTL，不绕过 backoff 或 singleflight。没有失败自动无限重试；后续仍由已有观察/前台 tick 选择。
- 普通等待者的取消不拥有共享余额查询。后台、签到、凭据或配置变化撤销的是准确 flight/ticket；前后台 lease、construction context/config UUID、generic epoch、原生 gate、发送前后完整 tuple fingerprint 共同约束发布。
- 签到开始先撤旧只读余额查询；结束仅释放匹配 lease，旧响应或旧 cleanup 不能覆盖/删除更新的签到余额。
- WorkBuddy 聊天与余额读取必须复用 `WorkBuddyChinaOAuthManager.shared` 的续期 singleflight。正常轮转恢复以实际 gate 内 compare-and-persist 的无凭据 receipt 为证，不凭 generic +1 推测；同 account/native/config/foreground/check-in/exact-flight 边界有效时，dirty prepare 最多重建一次新 identity、新票据与新请求。旧响应不重贴当前身份。
- 手动换 token/UID、native/config ABA、额外 generic bump、无 receipt、账号字段改变均保守拒绝。receipt 不是 Keychain 多条目的 OS 事务或每个 SecItem 写入成功的证明；外部进程完整改动后恢复全部相同字节的不可观察 ABA 不作保证。

## 离线验证与交付边界

新测试 `scripts/test_native_balance_live_refresh.py` 用 byte-exact 生产声明提取与 source/hash/UTF-8 offset manifest 重建；Swift fixture 以显式内存 IO seams 运行真实 scheduler/parser，并另核共享 manager 的并发路径。静态接线、静态负控、运行时负控各自记录，编译失败不得算作运行时 mutant kill。

命令：

```sh
python3 scripts/test_native_balance_live_refresh.py --static-only --emit-dir build/native-balance-live-refresh-static
python3 scripts/test_native_balance_live_refresh.py --require-swift --emit-dir build/native-balance-live-refresh
python3 scripts/test_native_balance_transport_finish.py --static-only --emit-dir build/native-balance-transport-static
python3 scripts/test_native_balance_transport_finish.py --require-swift --emit-dir build/native-balance-transport-finish
```

传输结束套件逐字节提取完整生产 `responseLines`、文本流 parser closure 与 TRAE dialect，使用真实 Task/AsyncThrowingStream 和受控 AsyncBytes/session/sink。其 cancel/invalidate 只记录取消请求，必须另行确认迭代终止，故可区分业务 marker、请求取消与真正 EOF/错误。它不是 Darwin URLSession/socket 或完整 App 的端到端验收；新旧套件、Swift 编译及 semantic mutants 的实际计数以对应提交的 CI 产物为准。

本地 Minis/iSH 没有 `swiftc` 或 iOS SDK；static-only 不代表 Swift 类型检查、运行场景通过、完整 App 构建或真机验收。`--require-swift` 在本机必须明确因缺少编译器失败，不能把该预期失败当作发布通过。

本功能有独立分支及未来 CI 严格测试接线，实际提交、推送、CI、IPA 和测试计数以最终交接报告为准。未在本地调用真实账号、读取真实凭据或安装真机；上一轮 `OpenMinis-fe35f4b-native-checkin-balance-live.ipa` 不包含本修复。
