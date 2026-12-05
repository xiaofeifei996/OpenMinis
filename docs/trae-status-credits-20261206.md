# TRAE 签到接口 credits 历史改动（2026-12-06）

> 本文记录旧提交 0c6c803。“签到台积分”名称未与实际签到台源码建立证据链；后续直接余额修复已移除该主卡片行。status credits 不是余额。当前余额方案见 `trae-direct-balance-20261206.md`。下文实现及验证状态为当时记录，不代表后续构建状态。

## 需求与来源

用户对照签到台截图，要求参考其积分获取方式。本次只读参考 `shared/sign-backup/sign.py:137–174`，未执行脚本、读取账户配置或凭据，也未发送厂商请求。参考脚本先读取签到 status，必要时调用 claim，但 claim 后没有重新查询；第 170–171 行仍将初次 status 的 `credits` 显示为“积分”。该脚本是本地备份，不是实际签到台 UI 源码，也不是官方响应 schema。此前本文将它描述为 claim 后重新读取 status，是错误的；Minis 自己的二次确认流程与参考脚本须区分。

因此本次将 **status 的 credits** 单独显示为“签到台积分”。它不是权益接口的套餐总量、额外总量、剩余积分，也不代表今日奖励。截图 999.03 仅用于离线合成测试，不写入生产常量。

## 实现

- `TraeCheckInProtocol.status` 同时解析严格字面 Bool `checked_in` 与可选积分；`checkedIn` 包装保留既有调用兼容。
- credits 只接受非 Bool、有限、非负 JSON 数字；0 有效；缺失、null、字符串、负数、畸形均保持未知。没有为显示积分放宽 code/HTTP/checked_in 的合法性校验。
- `TraeCheckInEngine.Record.statusCredits` 与账户绑定；status-only/已签使用该次 status；claim 后必须二次 status 确认 true，再使用确认响应的 credits。
- 确认响应缺失 credits 时不回退到首次 status 或 claim 字段；刷新失败清除旧值。原身份、凭据代际、配置 UUID、飞行 UUID、可见性及取消围栏不变。
- 原卡片内增加固定“签到台积分”行，未知为 —，数值沿用既有最多两位小数格式化。EN/zh-Hans/zh-Hant 已补齐。
- 不改变套餐/额外/权益剩余的解析，也不推断 extra_credits 为今日奖励。不新增网络 endpoint、定时器或持久化积分。自动仍仅可见详情前台、默认关闭。

## 未采纳的超时任务改动

此前任务顺带修改权益解析，把缺失/null 用量及已知空分类默认成 0。本轮已备份后撤回其三个文件的未提交差异：`TraeCreditSummary.swift`、`scripts/trae-credit-tests/main.swift`、`scripts/test_trae_credits.py`。

独立只读核对：官方 `page.718f741b13.js` 的 t9 与 rd 确有缺失用量按 0 参与页面余额计算的证据，但这不等于服务端报告 used=0；空分类三项 Metrics 均零的当前实现未被同一路径直接证明，且遗留用量/null/无限额度 fixture 有三处冲突。因此不在本轮混入。这也意味着旧权益行仍可能显示 —，并非本次承诺已修复该口径。

## 验证与边界

- `python3 scripts/test_trae_checkin.py`：117 静态合约；67 组生产 Swift fixtures 的源码齐备（原 64 + 新增 3）。
- 新增/扩展覆盖扁平与 data credits、小数和零、非法积分保持未知、领取后二次取值、确认缺积分不复用、刷新失败清除旧积分、积分不能授权非法签到状态或非零业务 code。
- 原 55 组权益 fixtures 不变；WB 三套回归保持不变。
- 两项独立只读审查已完成：建议撤回权益默认零补丁；限定签到积分改动未发现确定 High/blocking 或明确新增编译错误。
- 本机没有 swiftc/Xcode；所有本地 Swift 运行均明确 SKIP，静态 PASS 不代表编译/运行/真机通过。新分支接入既有 `--require-swift` 和完整 Xcode IPA CI；实际推送及构建另行授权。
- 尚未推送、未触发本轮 CI、无本轮 IPA、无真机或真实接口验证。不得把上一版 68492c2 IPA 当成本次修复包。
