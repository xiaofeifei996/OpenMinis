# TRAE 当前权益积分（2026-12-05）

> 本文实现部分记录旧版 pack 明细方案。2026-12-06 后续已补官方直接余额优先路径，见 `trae-direct-balance-20261206.md`；`balance_summary` 与 `total_balance` 作为独立余额保留，而不是加入套餐/额外明细或伪拆到 endpoint。下文旧实现说明与验证状态需按该后续文档理解。

## 来源与核验方式

本次仅检查已下载的官方 JS 局部片段；未读取凭据、未执行 sign.py、未发送权益/签到/厂商请求。原研究笔记在 `shared/openminis-trae-checkin-ui-20261205/credit-evidence.md`；以下数字枚举和公式已重新对照原文件，不依赖实现注释。研究目录不随 Git 提交；本表与摘要可用于复核。偏移为 UTF-8 **0-based 字节区间，右端不含**。

本地来源 `/var/minis/workspace/trae-official-research/`：

| 文件 | 字节数 | SHA256 |
|---|---:|---|
| `80702.a8e319359c.js` | 346116 | `04b715c1fb4454025d04f431c876355652379db1c27b6000e1a6b50689c704fd` |
| `page.718f741b13.js` | 771475 | `54ea09f4b8587ad1e02bd7c56b86b3171cd2be8f8c0ed8375499447cb100cd83` |
| `52598.d6f8d5eddb.js` | 43827 | `ab7aefe6151f4945c4bb770bdda30c23c0fb9a273eb71547a469a78fd3cbd6fa` |

## 已核验映射

| 事实 | 原文件局部依据 |
|---|---|
| `GetUserCurrentEntitlementListV2`: POST `/trae/api/v2/pay/user_current_entitlement_list` | `52598…js` `[22102,22580)` 请求包装；参数有 `require_usage`、`full_data` |
| 页面实际调用 `require_usage:true, full_data:true`，非零 code 抛错 | `page…js` `[213000,213500)` |
| 产品：Free=0, Pro=1, Package=2, PromoCode=3, ProPlus=4, ProPlusPack=5, Ultra=6, PayGo=7, Lite=8, SoloInvite=9, CNExpress=100 | `80702…js` `[8000,8410)`；`page…js` `[709730,710110)` 可交叉核对 |
| 旧产品分类：plan 为 CNExpress/Ultra/ProPlus/Pro/Lite/Free；extra 为 Package/ProPlusPack/PayGo/PromoCode/SoloInvite | `80702…js` `[113054,114886)`；页面 `[212050,212560)` |
| 组：SubscriptionCredits=0, SignInCredits=1, InviteRewardCredits=2, MonthlyLoginCredits=3, OfficialBenefitCredits=4, UserBenefitCredits=5 | `80702…js` `[5300,5620)`；`page…js` `[708025,708365)` |
| 新积分页 `rm(e)` 判断 `group_type===SubscriptionCredits`；member 使用该组，其余进入 reward 并按 endpoint/group 分组 | `page…js` `[217580,217700)`、`[324100,325350)` |
| Endpoint General=0, Work=1；页面仅 Work 映射 work，其余默认 general | `80702…js` `[3840,3925)`；`page…js` `[707720,707795)`、`[216371,217270)` |
| Package 取 `product_extra.package_extra.quota`，不回退 base quota；其他取 subscription quota，空缺回退 base quota | `80702…js` `[344592,345270)`；页面 `tK` `[212488,212588)` 传入 Package 判断 |
| quota `credits_limit` 为总量；`usage.credits_amount` 为已用；剩余 `max(limit-used,0)`；limit=-1 为无限 | `page…js` `[216371,217270)`；不是签到响应字段 |
| 单位直接使用 credit 数值，scale=1，无百分之一换算；最多两位小数仅为显示 | `page…js` `[215240,215550)` 数值/四舍五入，`[247300,247620)` `ih()` 直接 NumberFormat；余额公式亦无换算 |
| `is_cn_credits_converted` 是标志，不触发二次乘除；不把 Doubao 原始单位加入 pack 总额 | `page…js` `[216371,217270)`，标志仅随模型传入 |
| 可见性 helper 首先排除 is_hide；调用 tJ/e7 未传 isActiveStatus，不可混用 Active=0/Active=1 枚举 | `80702…js` `[344592,345005)`、`[113507,114450)`；页面 `[212430,212590)`、`[323920,324120)` |
| 时间 rr：正数 <1e11 按秒转毫秒，>=1e14 按微秒向下取整转毫秒，其余为毫秒；end_time 首个可用，之后 expire_time | `page…js` `[215563,215691)`、`[216371,216870)` |

关键公式（为方便审阅简化变量名，非响应样本）：

```text
quota = Package ? package_extra.quota : (subscription_extra.quota ?? base.quota)
remaining = limit == -1 ? unlimited : max(limit - usage.credits_amount, 0)
```

**不能据此推导**签到响应的 `credits`/`extra_credits` 是套餐、额外、余额或今日奖励。`SignInCredits` 是权益 pack 的组类型，不是当日奖励值。签到接口包装在 `52598…js` `[32183,32774)`，本次未发现可证实此种余额别名的响应消费。

## 生产实现与保守差异

- `TraeCreditSummary` 解析原始或 data envelope 列表，严格检查 code/HTTP、1 MiB 上限、Bool 与数字边界。合法 credit 字符串按原值处理；非有限、负数（总量 -1 除外）、缺失保持未知。
- `group_type` 已知时优先按新页组分类；字段缺失才使用官方旧产品分类。未知组不回退成一个方便的产品分类。未知 endpoint 不沿用官方宽泛默认，而使相关总额未知；只有字段缺失采用 general。
- 空包/缺类别不伪造 0。部分 pack 缺字段时不静默少计；unknown scope/分类使汇总未知。只聚合当前可见且可确认单位的 entitlement；不混合旧请求次数、美元用量、balance_summary、total_balance、Doubao 原单位和签到值。
- 过期/未开始：借用已核验的时间单位转换，额外保守排除 `end <= now` 和 `start > now`，end 正数优先、无正数再 expire。**官方当前列表 helper 本身只过滤隐藏；时间排除是本实现防御策略，不声称官方 helper 已做同样过滤。** 无时间按 current-list 合同处理，损坏时间使数值未知；不推断 status 枚举。
- 无限额显示 ∞；已用仍须服务端报告。各 pack 单独钳位剩余后求和，避免超用抵消另一包可用量。General/Work 永不合成误导的单一余额。
- 固定卡片保留套餐、额外、剩余、签到、自动开关五行。套餐/额外显示**已用 / 总量**（这是该卡片约定；官方网页原视图为剩余 / 总量），剩余单列。两个 endpoint 时分别标注；未知为 —。无截图数字、无今日奖励推断。新增文本含 EN/zh-Hans/zh-Hant。

## Store 刷新、安全和调度

仍使用 `Task.detached` 读取已有 Keychain tuple；UI body、available/record/busy 只访问无凭据快照和 epoch。新请求只读权益列表，复用固定 CN eligibility、现有请求 header、ephemeral URLSession、禁止重定向及默认 TLS。

沿用已落盘的**串行策略**：一次 preparation 完成 status →（必要时 claim → confirmation）之后，校验 cancellation + visibility lease + preparation + 完整 Account，再查询一次权益。状态失败也可独立更新权益；claim 后查询天然在写入之后，避免并行初始权益旧结果覆盖 claim 后新值。不额外新增“先并行查一次、claim 后再查一次”的请求链，亦不扩大自动调度范围。多次手动刷新由 preparation / 两引擎 busy 拦截，积分引擎还有按完整 Account 的 singleflight。

完整 Account 含 identity、credential generation、configuration UUID；读取、发送、回复、发布均校验。transport 在发送前和响应后后台重读并比较凭据指纹，credential gate 注册可取消任务。clear/suspend/开关轮换同步 reset 积分；飞行 UUID 隔离同账户取消后重开；旧账户、ABA、离页、后台、关闭自动和父任务取消不能发布旧值。开关仍仅控制既有 detail-visible 自动签到，不增加 Timer/BGTask/全局自动请求。仅持久化 opt-in Bool，不持久化余额、凭据或本地签到日期。

## 离线测试与限制

```sh
python3 scripts/test_trae_credits.py
python3 scripts/test_trae_credits.py --require-swift
```

入口先检查源码契约、Xcode 注册、工作流引用存在、本地化和合成 fixture 形状。有 swiftc 才编译**生产** Protocol/CheckInEngine/CreditSummary/CreditRefreshEngine 和 `scripts/trae-credit-tests/main.swift`；不是 Python 复刻算法。55 组 Swift fixture（续作前已有 52 组，追加 3 组）覆盖正常两类、endpoint、组枚举、quota 优先级、单位、小数、零、缺失、隐藏、过期、未来、无限、unknown、错误、取消和账户/epoch 竞态，以及真实签到引擎 claim/确认后第二次权益刷新、同账户旧飞行和跨实例并行隔离。fixture 是明确合成数据，既不是截图也不是线上返回。

没有 swiftc 时明确 SKIP，`--require-swift` 必须非零失败；静态通过不等于 Swift 已编译或运行，更不代表完整 iOS 构建/设备 UI 已验证。工作流仅补接既有检查步骤，本次不触发 CI、不 push。完整测试结果、限制及本地提交信息归档在 shared 同目录的 `credits-implementation-report.md`。

### CI 47529261467 的 fixture 地区契约修复

原 HEAD `d13c7f6` 的积分 fixture 已编译，但执行时顶层抛出 `FixtureError.failed("unexpected result")`，触发 SIGTRAP。只读下载的 Swift job `145702567992` 完整日志确认了运行阶段失败；日志没有保留积分 PASS 行，**不能用 stdout 空缺推断具体 case**。

定点审查发现确定性矛盾：首组 `official structure fixture drives real plan extra and endpoint presentation` 的原第 105 行要求 `250 / 1,000`，却在第 104 行指定 `en_US_POSIX`。Apple ICU 的该地区 `decimalFormat` 是 `0.######`，没有千分位，1000 应显示为 `1000` 而非 `1,000`。这不是权益数据、积分单位或生产汇总错误。官方结构合成数据不变：General plan 250/1000、extra 40/300、remaining 1010；Work remaining 125。

地区定义证据：[Apple ICU en_US_POSIX.txt](https://github.com/apple-oss-distributions/ICU/blob/9e80977766f830c93e3cdae3d5628997e1a61b63/icu/icu4c/source/data/locales/en_US_POSIX.txt)，下载内容 SHA256 `9478ae36e037a8a035443cca42a825343ef177d6f8f8e60a33eb2d88dc6db7c6`。Alpine 的上游 ICU 74 在此存在地区数据差异，不能将其格式化结果充当 Apple Foundation 或 Swift 的运行证据。

修复仅把**要求美式分组的该组**地区改为 `en_US`，保留全部精确数值和字符串断言；另一组不测试千分位的 POSIX 小数测试保持不动。不修改生产解析/刷新/formatter，不修改合成 JSON，不改变 unknown、endpoint 隔离、自动撤销或请求资格。

每组执行前及失败时通过 `FileHandle.standardError.write` 直接写出 RUN/FAIL + case 名，断言附 `#fileID:#line`；PASS 与合成演示输出亦走 stderr，不依赖 `tee` 管道下的 stdout 缓冲。静态检查新增对应契约。诊断仍重新抛出原错误，未删除或吞掉断言。修复环境没有 swiftc，必须由后续具备 Apple Swift 的核查确认 55 组运行结果；此次不 push、不重跑 CI。
