# TRAE 官方直接余额修复（2026-12-06）

## 问题与证据边界

基线 `0c6c803` 的“剩余积分”仅由各 pack 的 quota - usage 汇总；缺少用量时未知。它遗漏了同一权益响应里官方余额卡实际读取的 `balance_summary` 和 `total_balance`。status 的 `credits` 虽然在备份脚本中被标作积分，但未取得实际签到台项目源码，不能证明它是截图余额。因此本轮移除主卡片的“签到台积分”行，保留内部观察及原签到严格确认流程，不以该值作余额或奖励。

截图中的 1099.03、1800 和 100 不能建立等式，也不能证明双方同账户/同时刷新。本次修复的是已经可证的字段遗漏；没有真实响应和真机验证，不能保证该账户本轮直接余额字段存在或等于截图值。

## 官方字段链路（离线静态核对）

来源 `/var/minis/workspace/trae-official-research/`，UTF-8 0-based 字节偏移：

| 来源 | 证据 |
|---|---|
| `52598.d6f8d5eddb.js` :22102 | `GetUserCurrentEntitlementListV2` POST `/trae/api/v2/pay/user_current_entitlement_list` |
| `page.718f741b13.js` :212588 | 调用 `require_usage:true,full_data:true`，非零 code 拒绝 |
| 同文件 :327642、327857 | 响应 `balance_summary`、`total_balance` 原样传入余额组件 |
| 同文件 :320572 | `balance_summary.find(e => e.source === b.P5.Trae)?.total_balance` |
| `80702.a8e319359c.js` :5652 | `Trae=1`、`Doubao=2`；P5 导出对应枚举 |
| `page…js` :265096 | `ns` 只接受有限 JSON number、非负或 -1；TRAE direct 优先，缺失回退 pack 总余额；总余额独立 |

SHA256：
- page：`54ea09f4b8587ad1e02bd7c56b86b3171cd2be8f8c0ed8375499447cb100cd83`
- 80702：`04b715c1fb4454025d04f431c876355652379db1c27b6000e1a6b50689c704fd`
- 52598：`ab7aefe6151f4945c4bb770bdda30c23c0fb9a273eb71547a469a78fd3cbd6fa`

完整研究归档 `shared/openminis-trae-balance-investigation-20261206/RESEARCH.md`。

## 模型与显示合同

- `reportedTraeBalance`：首条 source=1 的 `total_balance`；与官方 find 一致，不相加，也不跳过首条非法值去挑第二条。
- `reportedCombinedBalance`：顶层 `total_balance`，可能包含其他来源，不能称为纯 TRAE，不分配到 General/Work。
- `traeRemainingBalance`：优先 reportedTraeBalance，否则严格聚合所有 endpoint 的 pack remaining。任何未知项/溢出/空集合保持未知，不丢弃坏项以少算。
- 直接余额只接受非 Bool、有限、非负 JSON 数字或 -1。0 是真实零，-1 显示无限；字符串/null/其他负值不采纳。source 也不从字符串/Bool 强转。
- 明细包列表缺失/null 且有合法直接余额时允许明细未知、保留余额。无可用直接余额且缺列表仍失败；显式错误类型列表仍拒绝。HTTP/业务 code/1 MiB 上限与 envelope 歧义检查保留。
- 直接余额独立于 pack 的用量和分类完整性；未知分类不抹掉合法独立余额。套餐/额外仍为已用 / 总量，原未知行为不变。
- 主卡片“剩余积分”展示纯 TRAE 值；General/Work 多 endpoint 或 Work-only 时附各自明细，不把 direct 伪拆到 endpoint。
- 顶层总余额存在时额外显示“总余额（含其他来源）”，不回填纯 TRAE 行；移除旧“签到台积分”行。未新增 endpoint、轮询、Timer 或持久化余额。

## 安全与保守差异

复用既有权益请求、OAuth 身份快照、可见性/取消/配置与凭据代际/flight UUID 围栏。失败清空旧快照；不改签到 status→claim→confirm，不把 credits 或 9095 当成功。

官方前端会把缺失 usage 归零参与计算，但本轮不采用此宽松默认，也不改原时间过滤/类别规则，不复刻 Doubao 订阅可用余额或其换算/过期判断。只有服务器直接给出的总余额才展示为各来源总额，不另行猜测 Doubao fallback。这不是对官方所有聚合和舍入细节的完整复刻。

## 验证方法与交付边界

`python3 scripts/test_trae_credits.py`、`python3 scripts/test_trae_checkin.py` 及 WB 三套回归；具备 Swift 的 CI 须加 `--require-swift`，再进行完整 Xcode iOS 构建。本机无 swiftc，静态 PASS 不等于编译、Swift 运行、真实接口或真机通过。

本轮先本地实现/审查/归档，不推送、不触发 CI；后续若用户授权编译，应在此新分支核对实际提交、真实测试日志和 IPA 的 BuildCommit。旧 0c6c803 IPA 不包含此修复。
