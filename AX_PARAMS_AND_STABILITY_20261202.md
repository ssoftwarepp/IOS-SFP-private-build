# AX 属性范围参数化与控制台/日志页稳定性修复（v13）

- 版本：`1.0.2-sfp18-axparams20261202`
- 基线版本：`1.0.2-sfp17-axgov20261202`（v12 提交 `ae3325592a194dcf7a180a614491a20e10d377b5`）
- 日期：`2026-12-02`

## 1. 真机复现与根因证据（`192.168.1.119`）

在 v12 实机联调中，确认并定位了四条具体瓶颈/卡死链路：

1. **在 IOS-SFP 日志页抓元素导致 App 卡死**：
   - `LogViewController.m` 原先每 1 秒在主线程调用 `ZXReadRuntimeLogs(262144)`，每次扫描最高 1 MiB 日志并全量赋值 `_textView.text` 与 `scrollRangeToVisible:`；当 SpringBoard 通过 AX IPC 请求该 `UITextView` 时，`UIAccessibility` 与每秒主线程重排相互阻塞，导致 `com.zjx.zxtouch` 主线程失去响应（AX 持续返回 `-25215` / `-25204`）。
2. **控制台改 15000ms 报 `signal is aborted without reason`**：
   - `index.html` 的 `refreshAX()` 在请求 `/api/ax/tree` 之前强制 `await loadStatus()`，而 `requestPoll()` 绑定了 4000ms 无理由 `controller.abort()`；实测 8080 端口（`GCDWebServer` 运行在 SpringBoard 默认并发队列 `DISPATCH_QUEUE_PRIORITY_DEFAULT`）在同机 6000 端口仅 78–156ms 的情况下出现 1.8s–6s+ 抖动，触发 4 秒中断，导致 `/api/ax/tree` 根本未发出。
3. **抓树失败连带画面无法刷新**：
   - `refreshAX()` 原先串行先等 `/api/ax/tree` 成功再调用 `captureInto(elements.axImage)`，树接口 502 时截图直接跳过。
4. **3000ms 预算内高负载 App（如 `com.yy.kiwi`）节点抓取被重复 `3015` 探测与无效字符串 IPC 吃满**：
   - `visible2095` 获取 722 个 `2095` 节点仅需 ~132ms，但随后的 `count-type-3015` 诊断计数白耗 ~893–976ms；
   - `legacy` 开局先预查并丢弃 `3015`/`2095`，随后在候选阶段再次查询 `3015`，且每个节点固定发出 18–22 次串行 IPC（含 7 个以上在 iOS 15 常返 `-25212` 的 `AX*` 字符串属性）。

## 2. 本次实现的参数与改动

### 2.1 AX 属性来源与额外统计探测参数化

| 参数 | 取值 | 默认值 | 含义 |
| --- | --- | --- | --- |
| `attrScope` / `attr_scope` | `numeric` / `string` / `both` | `numeric` | `numeric` 仅读数字属性（最快）；`string` 仅读 `AX*` 字符串属性；`both` 数字与字符串全读。 |
| `probeCounts` / `probe_counts` | `0`/`1`（Python 为 `False`/`True`） | `0` / `False` | `0` 跳过冗余 `3015`/`2095` 诊断统计查询（`legacy` 在真实拉取 `3015` 时免费记数，`visible2095` 记 `count-skip-3015`）；`1` 启用完整双源计数探测。 |

全链路映射：

- **Native 头文件与实现**：
  - `pccontrol/AccessibilityTree.h`：新增 `ZXAXAttributeScope` 位掩码与 `zxCopyAccessibilityTreeWithOptions` / `zxCopyAccessibilityVisible2095WithOptions`（保留原有 `WithBudget` 包装函数）。
  - `pccontrol/AccessibilityTree.xm`：按 `attrScope` 精确读取数字/字符串/组合属性；新增 4096 字符节点文本截断 `zxTruncateAXText`；仅在 `probeCounts=YES` 时执行开局 `3015`/`2095` 预探测，否则在 `zxAppendCandidates` 真正读取根 `3015` 时顺带回填 `sourceCounts[@"3015"]`；返回 JSON 增加 `attrScope` 与 `probeCounts`。
  - `pccontrol/Visible2095Capture.inc`：支持 `numeric` / `string` / `both` 节点属性读取与 `attributeStats` 统计；`probeCounts=NO` 时跳过 `3015` 查询并写 `count-skip-3015` 检查点；返回 JSON 及 `diagnostics` 增加 `attrScope` 与 `probeCounts`。
- **TCP 6000 任务 32（`pccontrol/Task.xm`）**：
  - 格式扩展为 `32<budgetMs>;;<mode>[;;<attrScope>[;;<probeCounts>]]\r\n`，1–2 段老调用方默认按 `numeric` + `probeCounts=0` 处理，完全向后兼容。
- **HTTP 接口（`zxtouch/zxtouch/DashboardTools.inc`）**：
  - `GET /api/ax/tree?mode=legacy&budgetMs=3000&attrScope=numeric&probeCounts=0&token=...`
  - 非法 `attrScope` 或 `probeCounts` 返回 HTTP 400。
- **Python SDK（`client.py` / `automation.py`）**：
  - `get_element_tree(..., attr_scope="numeric", probe_counts=False)`
  - `find_tree_elements(..., attr_scope="numeric", probe_counts=False)`
  - `tap_element(..., attr_scope="numeric", probe_counts=False)`
  - 默认值调用仍发送兼容 2 段报文 `32<budgetMs>;;<mode>\r\n`；指定非默认值时发送 4 段报文 `32<budgetMs>;;<mode>;;<attr_scope>;;<0|1>\r\n`；`[hy_flow] find_node` 日志同步输出 `attrScope=` 与 `probeCounts=`。
- **控制台界面（`zxtouch/zxtouch/http/index.html`）**：
  - 元素工具顶栏新增「属性来源」下拉框（`axAttrScope`）与「附带3015探测」复选框（`axProbeCounts`）；
  - 复制/导出的 Python 定位代码自动带出 `attr_scope` 与 `probe_counts`。

### 2.2 控制台与日志页稳定性修复

- **`RemoteDashboardServer.m`**：`GCDWebServer` 启动选项增加 `GCDWebServerOption_DispatchQueuePriority: @(DISPATCH_QUEUE_PRIORITY_HIGH)`，降低 8080 端口被 SpringBoard 默认并发队列阻塞的概率。
- **`index.html`**：
  - `requestPoll()` 超时中止携带明确中文错误 `new Error('状态轮询超时（4 秒）')`；
  - `refreshAX()` 将 `loadStatus()` 改为非阻断异步刷新，并与 `/api/screenshot` 解耦，抓树失败不再阻断截图显示。
- **`LogViewController.m`**：
  - 日志读取与过滤迁入独立串行后台队列 `com.zjx.zxtouch.log-view-reader`；
  - 读取前计算日志目录文件大小与修改时间签名，无变化跳过读盘与重排；
  - 界面展示上限收紧至 65536 字符（64 KB）；
  - `_textView.isAccessibilityElement = NO` 与 `_textView.accessibilityElementsHidden = YES`，防止 AX 抓取把大文本框拖入 App 主线程卡死。

### 2.3 手机端暴露 PaddleOCR 接口（TCP 6000 任务 49 + Python SDK）

- **`pccontrol/PaddleOCRBridge.h` / `pccontrol/PaddleOCRBridge.m`**：保留原 `recognizePNG:region:error:` 签名不变，新增 `recognizePNG:region:minConfidence:error:` 支持自定义置信度阈值（`0.0..1.0`，默认 `0.3`）。
- **`pccontrol/Task.h` / `pccontrol/Task.xm`**：新增 `TASK_PADDLE_OCR = 49`，接收 Base64 JSON `{region?, minConfidence?, screenshot?}`；未传 `screenshot` 时通过内存辅助 `zxCaptureScreenPNGData` 直接截图，复用 `[ZXPaddleOCRBridge sharedBridge]` 单例与控制台共享同一个 `zxtouch-ocr-worker` 进程，返回定长 JSON `{texts, engine, provider, worker_pid}`。
- **`zxtouch/zxtouch/AdvancedTools.inc`**：`POST /api/ocr`（`engine="paddleocr"`）同步支持可选 `minConfidence` 参数。
- **`layout/usr/share/zxtouch/python/zxtouch/tasktypes.py` / `client.py`**：
  - 新增 `TASK_PADDLE_OCR = 49`；
  - 新增 `device.paddle_ocr(region=(0, 0, 0, 0), *, min_confidence=0.3, screenshot=None, timeout=35)`；
  - 现有 `device.ocr(...)` 新增 `engine="vision"|"paddleocr"` 参数，手机端脚本无需通过 8080 控制台即可直接调用 PaddleOCR。

## 3. 验证边界

- 源码单测覆盖上述协议、参数校验、原生源码契约、前端控件与 Python 客户端行为。
- 源码单测通过不替代 macOS Theos/Xcode 双包编译与真机安装实测；真机装包后再对 `com.yy.kiwi`（虎牙）与 IOS-SFP Log 页面执行对照验证。
