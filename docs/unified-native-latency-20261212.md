# 统一模型测速为原生文字快速测试（2026-12-12）

## 产品口径

模型选择器的顶部仪表盘（全部账号）和账号标题旁仪表盘（指定账号），都经 `ChatOptimizer.measureLatency` 调用无发布副作用的 `TestSession.measureTextLatency`。原生 Quick Test 的文字项目也调用同一个入口。

显示的是**完成整个原生文字测试的耗时**，不是首 token / 首个 reasoning 片段的耗时：

- 起点在实际开始执行探针时；包括 provider 创建、凭据准备、完整回复以及原生回退。
- 不含批量调度队列的等待，也不含结果之后的缓存与 UI 发布。
- 普通请求沿用原生提示词、128 token 上限、temperature nil。WorkBuddy 原生流式分支消费至 EOF，其余沿用 `sendMessage`；后者底层可能流式，但需要完整返回。
- 回退沿用原生 agent 请求（`hi`、128 token、thinking off），同样等到 EOF；只有 reasoning 时沿用原生结果文案。
- 不新增批量专属的默认 12 秒截断。实际网络超时由各 provider / transport 决定，并非承诺无限等待或统一的 60/600 秒上限。显式 timeout 仅保留给需要它的调用方和离线回归。

同一逻辑不意味着两次网络测试会得到完全相同秒数。

## 发布与缓存边界

共享测量入口不写缓存、不增加 validation revision、不发通知。原生 UI、调试入口和批量层各自提交结果，防止批量测试改变自己的 revision 后丢弃自己。

新完整回复缓存键为 `chatOptimizer.latencyCache.completedResponse.v1`。不迁移旧 `chatOptimizer.latencyCache` 的首输出数字；升级后旧数字不会被当作完整回复耗时。未删除旧键或其他设置。

全局最多 6 个、同账号 1 个、逐条发布、指定账号范围、取消后的旧结果屏蔽保持独立调度职责。许可保留到真正的请求 task 结束，不因结果 race 或取消就假装网络 producer 已停止。

## 明确继承的原生行为

原生文字测试在普通请求失败后（包括 429 / URL timeout）仍可能尝试 agent 回退。外层账号冷却只处理最终暴露的限流错误；**不能声称继续保留旧独立探针“首个 429 就不再追加请求”的行为**。原生空回复回退抛错后可能再次进入 catch 回退；本轮未另造一套批量回退规则。

统一为原生逻辑会让部分模型的秒数变大、整批用时变长。取消检查补在普通/agent 工厂前后、流消费期间及完整回复边界，阻止已观察到取消的测试发起后续回退；不保证能中断忽略取消且尚未返回的底层 I/O。

## 验证要求

- Python 源码契约和本地化检查不是 Swift 运行证据。
- `test_speedtest_regression.py --require-swift` 必须真实编译运行提取的生产调度/race/cache 方法和原生文字方法；无编译器失败关闭。
- 原生时钟夹具使用有界假 provider/stream，验证首片段不能提前成功、完整 EOF、fallback、空回复、失败、取消、provider 创建和回退耗时。不是实际模型请求。
- 完整应用另须 Xcode build；设备 UI、真实服务商延迟和安装仍需真机验收。不得用上一版 IPA 代表本轮修改。
