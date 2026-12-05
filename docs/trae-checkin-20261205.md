# TRAE 签到卡片与前台自动签到（2026-12-05）

## d3f740e 后续修订（当前实现，以本节为准）

- 仅在 `fix/trae-checkin-ui-20261205` 本地修改、提交；不 push、不运行 CI、不动 main。
- 卡片固定为「套餐积分 / 额外积分 / 剩余积分 / 每日签到 / 自动签到」，标题右侧
  保留固定刷新/进度位，复用 WB 的行高、字体、间距与 borderless 交互样式。
  技术协议说明移出主界面。未证明的三项积分均显示 `—`，不伪造已用/总额/今日奖励。
- 已阅读协作研究 `shared/openminis-trae-checkin-ui-20261205/credit-evidence.md`。
  官方权益余额来自另一条 `user_current_entitlement_list` 的 pack quota/usage。
  定点检查现有 `TraeAPI`、`Providers/Quota`：没有该响应或 credits 字段可复用；
  `QuotaAdapters` 对 TRAE 返回 unknown。本次不加额外请求：产品/状态/可见性/
  general-work 端点的安全汇总规则尚未完整证实，未知优于误加总。
- 自动开关默认关、按实例持久化布尔值，且可以随时关闭。只在**前台可见详情页**
  的新可见会话或用户主动开启时触发；没有加入 WB 的全应用前台调度，不声称
  “打开应用就签”或“每天首次”。每次先 status，true 不 claim；只有明确 false
  且已开启才单次 claim，并以二次 status true 确认。重复渲染/同会话入口不重复领取。
- 失败后内存中对相同账号/代际退避 15 分钟，仅阻止自动 claim；新可见会话仍可先
  查询 status，手动重试不受此限制。无计时重试/后台任务/本地日或重置时间推导。
- 关闭、离页、失活/后台、凭据/配置变化撤销准备与在途任务；保留原有 credential/
  configuration ABA 代际门。开关属于实例而非凭据，不存身份、状态或确认日期。
  对已经由服务器处理的 POST 无法承诺撤销服务端副作用。
- 证据明确的问题是旧引擎把所有非业务错误归类为 network，URLError.cancelled
  也可能显示“连接失败”。现改为固定无网络/超时/TLS/其他网络分类，取消静默。
  不反射 URL、NSError userInfo、token、body/message 原文，不改 endpoint/鉴权/
  TLS 策略。**未证明截图真机根因，不能声称真实连接问题已修复。**
- 离线入口有 108 项 TRAE 静态断言、64 组真实 Foundation Swift 夹具源码（原 48
  加 16，含 auto/退避/重复入口/关闭 ABA/切账号/生产配置 ABA/后台撤销/安全诊断，
  以及手动绕过退避、退避账号隔离、父任务取消）。
  本机没有 swiftc：真实编译运行明确 SKIP；需 Swift 主机执行
  `python3 scripts/test_trae_checkin.py --require-swift`，并做 Xcode/设备生命周期验收。
- 六个现有 TRAE 签到 Swift 文件均已在 Xcode 注册；本次不增加 Swift 文件，继续
  静态验证各文件唯一注册。新增文案有英文、简中、繁中，未全局重写本地化目录。
- 本轮收尾补强：开关切换旋转可见租约，撤销等待偏好恢复与排队启动的旧任务；
  恢复合并保留即时关闭及其他实例的开关，持久化等待恢复且有写入 revision 门。
  详情任务 key 改用当前实例 credential epoch（authRevision 仅驱动重绘），避免
  其他账号认证更新误取消本页。Store/SwiftUI 接线仅静态检查，尚未 Apple SDK 运行。
- 现有 CI 已有 TRAE `--require-swift` 与 Swift parse 步骤，本次仅加入当前 fix 分支
  触发匹配并断言接线；未 push、未 dispatch、未运行 CI。

---

## 初版手动接入历史（以下“仅手动/无开关/旧测试数”已被上述修订替代）


## 参考和证据边界

本次首先核对仓库 `feature/trae-checkin-20261205`，起点 `636eafe`，工作区干净。
仅以代码形式读取 `/var/minis/shared/sign-backup/sign.py:137-174`，未运行脚本、
未读取凭据、未请求真实接口。该现有项目代码及其注释不是已验证官方 schema。

现有源码支持如下身份映射：`TraeSignIn` 将交换返回的 access token 与登录使用的
`deviceID/site/gate` 一同返回；`TraeAccountManager.signIn` 将这些字段及 site 对应的
`apiOrigin` 存入现有 Keychain；`TraeAPI.accountHeaders` 对同类 access 使用
`Cloud-IDE-JWT`。这是源代码级兼容依据，不证明真实账号可领取或接口字段已稳定。

新增 transport 只接受国内 `.trae`、OAuth、已启用、无自定义地址、无手填令牌覆盖，
且保存的 `site == china`、设备标识非空、gate 为现有国内登录网关、apiOrigin 为现有
国内原生地址的账号。国际、未知地区/旧记录缺字段、缺设备、非 OAuth、自定义地址、
禁用以及手填覆盖令牌均不发签到请求。不推导设备，不为缺失地区回退国内。

## 实现范围

- 新增 `TraeCheckInProtocol.swift`：固定国内 status/claim POST、`req_source:2`、
  `Cloud-IDE-JWT`、`x-app-type: trae`、保存的设备 ID、`x-user-region: CN`、
  trae.cn Origin/Referer。无任意 host/path 注入入口。
- 新增 `TraeCheckInEngine.swift`：生产可注入离线状态机，单实例单飞，身份/配置/请求
  版本校验，取消传递，旧请求不能覆盖新实例/新凭据状态。
- 新增 `TraeCheckInCredentialGate.swift`：共享 Keychain 写入/删除同步推进撤销代际，
  取消在途请求；UI 只读短锁内存戳，不等待 Keychain I/O 锁。
- 新增 `TraeCheckInStore.swift`：账号快照在 detached 任务读取；发送前及响应后重读
  快照；设备/令牌/地区替换立即使旧结果无效；准备阶段、应用失活/后台、离开详情、
  配置版本变化均可撤销；发送子任务开始时再次确认前台与活跃身份。
- 新增 `TraeCheckInSection.swift`：渠道详情固定状态行、手动按钮、刷新位及说明；
  加载/错误预留布局空间。不在 body 读 Keychain。进入可见前台/账号配置变化仅查询
  status，不自动 claim；离开即撤销，不把旧观察当成本地某天的已签到结果。
- 原生详情分支接入，5 个新 Swift 文件注册 Xcode，新增 17 条英/简/繁文案。
- WB 业务文件未改；共享写删入口保留原 WB 撤销/刷新逻辑。WB 静态卡片排他性断言
  仅扩展为允许相邻 TRAE 分支，不放宽为两张配额卡并存。

## 安全状态处理

1. status 必须 HTTP 200，存在的 envelope code 必须为整数 0；checked_in 必须为
   JSON 字面 Bool。扁平与 data 字典均解析，冲突/错误类型/缺字段/未知结构均失败。
2. 只有一次成功 status 明确 false，手动动作才可发送一次 claim。status 超时、
   HTTP/业务失败、auth 失败或未知响应一律不能授权领取。
3. claim 仅 HTTP 200 + 顶层整数 code 0 接受；9095 无成功特判。
4. claim 接受后再次查询 status；只有明确 true 才显示服务器已确认签到。
   二次 false、失败或未知均不标成功，下一次由用户刷新/手动重试。
5. HTTP 401/403、code 1001、参考中的 authenticate 提示映射固定安全登录错误，
   不反射原始 message/body/token，也不删除现有凭据。
6. 默认 TLS 校验、拒绝所有 redirect、ephemeral session，无 cookie/credential/cache
   存储；新增模块不持久化秘密、身份散列、状态或自动开关。
7. 无领取重试循环、计划任务、CI、push、后台领取或签到发起的 token renewal。

## 明确保留的缺口

- 自动签到未实现，不显示可开启的自动开关，不伪造可用功能。服务器日期/重置规则、
  领取资格、重复进入前台时的安全自动频次和去重依据尚未证实。未来即使加入，也必须
  默认关闭、仅前台、先成功 status 明确 false、每次授权最多一次 claim，并设置退避；
  不能依赖上海零点或本地日期推导已签。
- 国际版没有接入任何签到 endpoint；卡片明确未验证，绝不触发国内签到请求。
- `credits`/`extra_credits` 未解释或展示成余额/今日到账；`did_checked_in` 不代替
  checked_in。真实字段含义、时区、reset、eligibility、business code 集合待证。
- 未真实登录、读取账户凭据、执行 status/claim 或验证官方 schema。
- 当前环境无 swiftc/xcodebuild，不能声称 Swift 已编译、Xcode 构建成功或设备 UI 已验。
  原生 Store/SwiftUI 的 Apple SDK 构建及真实账号验证仍为人工授权后的验收步骤。
- 已在服务器处理中的 POST 无法在客户端撤销服务端副作用；客户端取消/代际门保证
  不再授权后续步骤、尽力取消发送，并丢弃旧响应，不能承诺撤销已发生的服务端领取。

## 离线验证

- `python3 scripts/test_trae_checkin.py`：75 项源码/安全接线/Xcode 注册/本地化静态检查。
- 提供 40 组真实 production Swift protocol/engine/gate fixtures（非 Python 重写），
  涵盖严格 Bool、envelope、错误状态、9095、请求映射、身份拒绝、两阶段确认、单飞、
  账号/配置变更、取消及旧 flight 清理。当前 swiftc 缺失：明确 SKIP，未编译执行。
- `--require-swift` 在无编译器时明确非零退出，不将缺失执行环境包装为通过。
- 现有 WB 回归：57 项签到、22 项 OAuth、47 项缓存/UI 静态检查通过；Swift runtime
  同样因无 swiftc 明确 SKIP。
- 现有 TRAE：remote route 静态检查通过；12 项 stream 隐私、27 项 Store 静态检查
  通过，Store Swift runtime SKIP；13 项实际 SQLite 离线测试通过（不执行 Swift）。
- `git diff --check` 通过。所有检查离线，不读真实凭据、不请求真实服务。

使用 `python3 scripts/test_trae_checkin.py --require-swift` 可在有 Swift 的环境运行
生产核心 fixtures；完整应用仍须 Apple SDK 构建。此次仅本地提交并生成源码归档，
不 push、不触发 CI、不创建计划任务。
