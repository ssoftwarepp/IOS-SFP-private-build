# IOS-SFP

IOS-SFP 是独立维护的 ZXTouch iOS rootless/roothide 中文分支：在触摸控制与脚本执行基础上增加设备端 AX 查询、图色工具和中文远程控制台。安装、兼容系统、Python API 和历史真机记录见 [README_old.md](README_old.md)。以下区分“源码已有功能”“安装包已验证部分”和“尚未完成的真机 OCR 验收”。

## 项目已实现的功能

- **触摸和自动化**：Socket 6000 与 Python `zxtouch` 客户端提供点击/滑动、多点触控、切换应用、输入文字、弹框、取色/找色、运行和停止脚本、录制与回放；音量键面板、脚本浏览、录制编辑器和按键模式触发配置沿用现有 ZXTouch 分支。详见 [功能与 Python API](README_old.md)。
- **屏幕和图像**：任务 30 支持全屏/区域裁剪的 PNG 与 JPEG 截图（控制台提供 `GET /api/screenshot` 与 `POST /api/image/crop`）；原有 `image_match` 使用设备端 Accelerate；任务 33 原生多图默认通过常驻 `arm64` 进程 `zxtouch-ocr-worker` + `mmap` 共享内存零拷贝走 OpenCV 引擎（保留 `legacy_ssd` 回退），支持多模板、批查 `items`、ROI、多尺度、掩模、灰度、`frameId` 双槽复用、物理 IOSurface 直读旋转、延迟 ROI 转换及帧间差分。Python `zxtouch.automation` 的多图匹配另在调用方环境使用 `opencv-python`/`numpy`；此处与 iOS OCR worker 所用的 OpenCV 静态库是两套不同依赖。
- **无障碍元素**：任务 32 从前台应用或 SpringBoard 取得 AX 应用、窗口和候选元素树，返回标签、标识符、frame 等信息，并标记候选上限；任务 34 按屏幕逻辑坐标命中 AX 元素。任务 31 的扁平元素查询则需要手机上另行运行 ios-mcp 服务，不属于任务 32 的依赖。iOS 15.8.8 上已有任务 32 的桌面与设置页真机记录，见 [实测说明](README_old.md)。
- **中文远程控制台**：提供脚本编辑、截图、图色、元素树、AX 框叠加与点击、定位代码/标注图导出。`POST /api/ocr` 可显式选择 `engine: "vision"`（原任务 27）或 `engine: "paddleocr"`（PNG 截图通过独立 worker 运行 ONNX Runtime/OpenCV CPU 推理）；请求使用配对令牌。相关源码见 [控制台路由](zxtouch/zxtouch/DashboardTools.inc)和 [图像/OCR 路由](zxtouch/zxtouch/AdvancedTools.inc)。
- **PaddleOCR worker 代码与资源**：仓库含独立 `ocrworker` 的检测/识别推理源码、ONNX Runtime 1.20.1 与 OpenCV 4.10.0 的 iOS arm64 安装树、头文件、静态库、两份 PP-OCRv5 ONNX 模型、字典和配置文件；目录和校验信息见下文。顶层 [Makefile](Makefile) 检测到 ONNX Runtime 头文件后会加入 `ocrworker` 子项目。
- **脚本加密（`.sfb`）、离线运行与 24 小时常驻云更新**：开放式架构（GitHub 公开编译、零内置密钥），通过首次绑定自动锁定服务端发布公钥（TOFU），`zxtouch-runner` 原生实现 `AES-256-CBC + HMAC-SHA256` + `ECDSA P-256` 内存管道执行（明文 `.py` 不落盘）、本机 Keychain 绑定离线密钥缓存（支持断网/重启离线跑、拷给其他手机解不开）、30 分钟后台静默预下载 + `.update_ready`/`exit(75)` 优雅热更新、按脚本开关的 24h 常驻守护与闪退回滚续跑、可选 Respring 自动恢复，以及 20 MiB/48h 日志轮转清理。详见 [CLOUD_UPDATE.md](CLOUD_UPDATE.md)。

## 尚未实现或验证的部分

- **IOS-SFP 的设备端 OCR 验收尚未完成**：私有仓库 [Actions 构建 45062307131](https://github.com/ssoftwarepp/IOS-SFP-private-build/actions/runs/45062307131) 已通过 App 构建、Rootless/Roothide `.deb` 打包、worker 和模型的实际包内容校验；尚无设备安装和 OCR 真机调用记录。
- **模型部署已通过安装包校验**：顶层 Makefile 的 `after-stage` 将 `det.onnx`、`rec.onnx`、`dictionary.json` 与 `sha256.json` 复制到 `/usr/share/zxtouch/paddleocr/`，worker 由子项目安装到 `/usr/libexec/zxtouch/`。GitHub Actions 两种方案的产物均通过 `ocrworker/verify_package.py`。
- **新改版的完整设备验收尚未完成**：iOS 15.8.8 上的 AX 查询与桌面触摸有历史实测；改版控制台的图色/元素工具、任务 33/34 和新 OCR worker 仍需用包含当前改动的 IOS-SFP 安装包验证。任务 32 是 AX 候选集合构成的树，不是完整递归 `AXChildren`/XPath 快照。

## 目前进度

### v27 开放式脚本加密（`.sfb`）+ 离线缓存 + 24h 常驻云更新 + 安全封口（2026-12-20）

- **开放编译零内置密钥**：移除编译期公钥/种子依赖，GitHub 公开 Actions 直接产出正式 Rootless/Roothide `.deb`；设备端首次配置服务器经 `GET /api/updates/pubkey` 自动锁定发布公钥（TOFU），`key_mode=1` 联网取 Key 后用本机 Keychain/设备根密钥密封缓存 `.key.enc`，兼顾离线冷启动与防跨机转发。
- **24 小时常驻与无感热更新**：支持按脚本开关 **24h 常驻守护**（`daemon_mode`）、每 30 分钟后台预下载至 `.staging/` 并写 `.update_ready`、脚本在安全点 `exit(75)` 触发原子切换与静默重启（不弹设置页/结束弹窗、不覆盖 `settings.json`）、2 次 10 秒闪退自动回滚并续跑、可选 **Respring 后自动恢复常驻脚本**，以及单日 20 MiB 截断 + 48 小时日志清理。
- **工具链与验证**：`tools/sfb_crypto.py`、`tools/release_script.py`、跨端向量 `tests/sfb_v1_vector.json` 与原生 ObjC 测试 `tests/native/sfb_crypto_test.m` 已接入 CI；安全封口（移除 `get-task-allow`、禁止查看/下载/覆盖受保护包、默认收紧 6000 端口）完成。详见 [CLOUD_UPDATE.md](CLOUD_UPDATE.md)。

### v26 透明模板 OpenCV 掩模匹配修复 + 控制台布局优化（2026-12-15，版本 `1.0.2-sfp31-masklayout20261215`）

- **透明模板掩模匹配修复（`ocrworker/TemplateMatchCV.mm`）**：带 alpha/外置 mask 模板跳过无掩模 1/2 灰度粗搜金字塔，避免透明像素解码为黑色导致粗搜失效；精搜对有纹理掩模改用 OpenCV 4.10.0 原生带掩模 `TM_CCOEFF_NORMED`（纯单色低方差抠图回退 `TM_CCORR_NORMED` + 彩色/灰度均值守卫 `|Δ|<=35`），消除白底误报；多尺度透明模板引入 `resizeWithAlphaMask` 归一化缩放防止黑边渗色。补充 `tests/test_opencv_template_match.py` 行为回归。
- **远程控制台布局重构（`zxtouch/zxtouch/http/index.html`）**：图色/元素/脚本编辑视图按需扩展至 `1620px` 宽屏；元素工具拆分为双行配置栏与桌面三栏工作台（截图 / 元素树 / 详情与测点诊断）；图色工具重组为文字识别、交互模式与选区裁剪、拾色与找色、模板找图四张卡片并补充当前模式高亮；统一暗色表单与复选框排版、设备 3×2 状态格与脚本编辑器面板。
- **本地验证**：`source/tests` 全量单测 217 项通过（含 Node.js 控制台脚本校验、全中文标签检查与 OpenCV 掩模行为测试），待远程 CI 产出 Rootless/Roothide 双 `.deb` 后真机实测。

### v25 Batch A（AX 树优化）+ Batch B（截屏与 CV 优化）（2026-12-11，版本 `1.0.2-sfp30-batchab20261211`）

- **Batch A（AX 树抓取优化）**：Task 32 新增第 5 段可选 Base64 JSON 扩展参数，支持 `compactAttrs`（跳过 `windowContextId`/`displayId` 降低单节点 IPC）、`maxAttempts`（`1..4` 限制重试次数）与 `filter`（`{label?,identifier?,elementType?,role?,contains?,index?}` 原生流式过滤，命中即提前结束遍历）；新增前台关联 PID 原子缓存与失活清理，并在响应中返回 `elapsedMs`、`mainQueueWaitMs`、`filterMatched` 诊断字段。Python SDK `get_element_tree` / `find_tree_elements` 同步透传。
- **Batch B（截屏与 CV 模板匹配优化）**：`Screen.xm` 复用持久 IOSurface 并支持 `capturePhysicalBGRAInto:` 物理 BGRA 直读；`TemplateMatchCV.mm` 新增 worker 端按需 `cv::rotate` 旋转（`orientationMode`: `auto`/`portrait_fast`/`raw`）、延迟按需 ROI 颜色转换（`lazyConvert`）及与上一帧的平均灰度差分（`includeFrameDiff` / `diffRegion` -> `frameDiff`），响应新增 `orientation`、`captureMs`、`workerMs` 耗时拆分。Python SDK `match_templates` 同步支持上述参数并将默认 `timeout` 对齐为 25 秒。
- **构建与验证**：私有仓库 CI 构建已通过（Rootless 与 Roothide 双 `.deb` 产物已上传），本地合约与协议单测 216 项全过（含 `tests/test_batch_ab_v25.py`）。详细参数见 [接口参考](API_REFERENCE.md)。

### v18–v24 稳定性、零拷贝与控制台修复演进（2026-12-03 至 2026-12-07）

- **v24（`1.0.2-sfp29-dashboard20261207`）**：修复网页控制台横屏截图缩小与切屏后残留旧取点标记/元素树的问题；工具栏固定 340px、画面占剩余宽度，`screenPoint` 直接按 `img` 实际矩形与 `naturalWidth/naturalHeight` 换算。详见 [控制台横屏修复说明](DASHBOARD_LANDSCAPE_V24_20261207.md)。
- **v23（`1.0.2-sfp28-shm20261207`）**：修复 v22 直读 IOSurface 路径中 `IOSurfaceLock` 锁序与 GPU 瓦片缓存一致性缺陷导致的 `engine="opencv"` 随机漏检问题。详见 [IOSurface 锁序修复说明](IOSURFACE_LOCK_FIX_V23_20261207.md)。
- **v22**：Task 33 引入 `mmap` 共享内存零拷贝帧传输（`"ZXTS"`）、直读 IOSurface BGRA 截屏、worker 预热与客户端超时对齐（见 `tests/test_shm_zero_copy_v22.py`）。
- **v21**：将 `Screen.xm`（屏幕方向原子缓存）与 `PointCapture.inc` 中的主队列同步跳转改为有界异步 + 信号量限时，防止主线程阻塞引发级联卡死（见 `tests/test_bounded_main_hops_v21.py`）。
- **v20**：将全链路 `_AXAddAssociatedPid` 收口到主线程 `zxAssociatePIDOnMain` 串行执行，补充 SpringBoard 桌面 `hitTest` 兜底，并在控制台找图面板增加灰度选项（见 `tests/test_ax_associate_main_v20.py`）。
- **v19**：为 AX 树帧坐标增加 `isfinite` 清洗与 JSON 序列化异常兜底，完善 Task 34 局部叶节点超时与点选联动元素树（见 `tests/test_crash_guard_v19.py`）。
- **v18**：修复 SpringBoard 日志解析高 CPU 占用问题，并补充 JPEG 截图及 `POST /api/image/crop` 裁剪接口。

### v17 手机端原生 OpenCV 模板匹配引擎（复用 `zxtouch-ocr-worker` + 模板缓存 + `frameId` 双槽位 + 批查 `items`，2026-12-03，版本 `1.0.2-sfp22-opencvmatch20261203`）

- 架构隔离：规避 `libopencv_*.a` 无 `arm64e` 切片的问题，在现有 `arm64` 常驻进程 `zxtouch-ocr-worker` 中新增 `TemplateMatchCV.mm` 与 `"ZXTM"` 二进制帧协议（零新增静态库、懒加载不触碰 ONNX、`pccontrol` 保持 `arm64 arm64e` 全机型兼容）。
- 匹配加速：128 项 LRU 模板缓存（`stat` 校验 `mtime`+`size` 自动热更、预反预乘 BGR + 灰度 + 1/2 缩放图）、`cur`/`prev` 双槽位底图复用（`frameId` / `captureSlot`）、大 ROI 两级金字塔（1/2 灰度粗搜 Top-8 + 1x 精搜）、无透明走 `TM_CCOEFF_NORMED` + 彩色均值守卫（`<=35`）、含透明/外部 `mask` 走 `TM_CCORR_NORMED`。
- 协议与 SDK：Task 33 默认 `engine="opencv"`（保留 `engine="legacy_ssd"` 回退），新增 `frameId`、`captureSlot`、`items`（1..32 项独立区域/阈值/灰度批查）；`zxtouch.client.match_templates` 透传上述参数并在 `touch`/`switch_to_app`/`kill_process` 自动清空 `_last_frame_id`。

### v16 修复 Task34 后台线程调用 `AXFrontBoardFocusedAppPID` 触发 SpringBoard Safe Mode（2026-12-03，版本 `1.0.2-sfp21-task34mainpid20261203`）

- 根因（iPhone OS 15.8.8 `SpringBoard-2026-12-03-133419.ips`）：`AXFrontBoardFocusedAppPID` 内部调用 `-[FBSDisplayLayoutPublisher currentLayout]`，带 `dispatch_assert_queue(main_queue)` 强断言；v15 在 `com.zxtouch.task34.worker` 后台队列直接调用 `r->focused()` 触发 `EXC_BREAKPOINT (SIGTRAP)` 进入 Safe Mode。
- 修复：将 `PointCapture.inc` 中全部 3 处 `r->focused()`（`zxPointResolveForegroundPID` 以及直连/重试后的诊断采样）全部收口到主线程 `dispatch_sync(dispatch_get_main_queue(), ...)` 执行，同时保持跨进程 `AXUIElement` 命中与属性读取继续在 `com.zxtouch.task34.worker` 后台队列执行。

### v15 Task34 指定位置取元素稳定性修复 + 控制台测点测试面板（2026-12-03，版本 `1.0.2-sfp20-task34point20261203`）

- **Task34 原生负值报错修复（`-25202`/`-25204`/`-25215`/`3411`/`3412`）**：
  - 将 `PointCapture.inc` 的跨进程 AX IPC 移出 SpringBoard 主线程，改由独立串行队列 `com.zxtouch.task34.worker` 执行（仅在缺少 focused PID 时短切主线程查一次前台进程），消除主线程拥堵导致的 `3411` 排队超时；
  - 重试时重新查询前台 PID 并重新关联（治切页/切进程 `-25215`），对 `-25204` 增加 `100ms` 后台退避，并支持可配 `budgetMs`（`500..15000` ms，单次消息超时上限放宽至 `2.0s`）；
  - 应用直连重试仍失败时支持可选的无参数 `AXUIElementCreateSystemWide()` 直连兜底（不启用 `WithParams`），并用 `AXUIElementGetPid` 返回真实归属 `hitPid`；
  - 命中后默认 `attrScope="numeric"` 精简属性 IPC，支持 `coordUnit="logical"|"physical"` 坐标换算及 `outOfLogicalBounds` 越界诊断；Python SDK `get_element_at_point` 同步支持 `fallback_tree=True` 元素树几何兜底。
- **IOS-SFP 控制台「指定位置取元素测试」面板**：
  - 在「元素工具」页新增「仅刷截图」、点击行为切换（点击截图直接测点 / 优先选树框）、逻辑/物理坐标输入与缩放提示、预算/属性来源/系统兜底开关、画布十字准星与命中高亮框、完整诊断 JSON 与一键复制 `get_element_at_point(...)` 代码。

### v14 手机端原生灰度找图 + 手机层区域截图裁剪（2026-12-02，版本 `1.0.2-sfp19-graycrop20261202`）

- **手机端原生灰度找图（任务 33 + `device.match_templates(..., gray=True)`）**：
  - `MaskedTemplateMatch.mm` 新增可选 `gray` 布尔参数（默认 `false`），启用后按 BT.601 亮度（`0.299R + 0.587G + 0.114B`）做单通道灰度滑窗匹配，继续保留透明 PNG 与 `masks` 的 Alpha=255 掩模、区域 `region` 与多倍率语义；
  - Python SDK `device.match_templates(..., gray=False)` 与 HTTP `POST /api/image/matches` 同步透传 `gray`，返回结果附带 `"gray"` 字段。
- **手机层截图区域裁剪（任务 30 + `device.screenshot(region=...)`）**：
  - `Task.xm` 的 `TASK_SCREENSHOT = 30` 新增可选参数 `30<x>;;<y>;;<width>;;<height>\r\n`（物理像素，保留无参 `30\r\n` 全屏兼容），在手机原生层完成方向校正后直接用 `CGImageCreateWithImageInRect` 裁剪，仅对局部小图做 PNG 编码并回传；
  - Python SDK 新增 `device.screenshot(timeout=15, *, region=None)`，HTTP `GET /api/screenshot` 同步支持可选 `x` / `y` / `width` / `height` 查询参数。

### v13 AX 属性范围与额外探测参数化 + 控制台/日志页稳定性修复（2026-12-02，版本 `1.0.2-sfp18-axparams20261202`）

- **AX 节点属性来源可配置（`attrScope`）**：支持 `numeric`（默认，仅读 iOS 数字属性 `2001/2003/2006/5003/5019/2021/2123` 或 `2003/2007/2004/2001/2006/2002`，单节点 IPC 显著降低）、`string`（仅读 `AX*` 字符串属性）与 `both`（数字 + 字符串全量读取），对单个节点的长文本增加 4096 字符截断保护。
- **额外 `3015`/`2095` 统计探测可配置（`probeCounts`）**：默认关闭（`0` / `False`）。`legacy` 不再开局预查并丢弃 `3015`/`2095`（在真正拉取 `3015` 候选时复用计数），`visible2095` 跳过额外 `3015` 计数查询（避免白耗 ~0.9s）；设为 `1` / `True` 时保留原双源计数对比。
- **全链路透传**：TCP 任务 `32` 扩展为 `32<budgetMs>;;<mode>[;;<attrScope>[;;<probeCounts>]]`（向后兼容 1–2 段老格式），HTTP `GET /api/ax/tree` 新增 `attrScope` / `probeCounts` 查询参数，Python `get_element_tree` / `find_tree_elements` / `tap_element` 新增 `attr_scope` / `probe_counts` 参数，控制台「元素工具」新增下拉框、复选框与定位代码生成同步。
- **控制台与日志页卡死/超时修复**：
  - `RemoteDashboardServer.m` 为 `GCDWebServer` 显式配置 `DISPATCH_QUEUE_PRIORITY_HIGH`，缓解 8080 端口被 SpringBoard 默认队列阻塞导致的多秒抖动。
  - `index.html` 的 `refreshAX()` 不再被前置 `await loadStatus()` 的 4 秒 `AbortController` 阻断，并把截图拉取与 `/api/ax/tree` 解耦（树接口报错时画面仍正常刷新），`AbortController` 超时附带明确中文原因。
  - `LogViewController.m` 将日志读取与 48 小时过滤迁入后台串行队列（带目录文件签名缓存，未变化不重读）、界面展示收紧至尾部 64 KB，并对日志 `UITextView` 设置 `isAccessibilityElement = NO` / `accessibilityElementsHidden = YES`，修复在 IOS-SFP 日志页抓元素导致 App 主线程卡死的问题。
- **手机端 PaddleOCR 原生接口（TCP 6000 任务 49 + Python SDK）**：
  - `pccontrol` 在 6000 端口新增 `TASK_PADDLE_OCR = 49`（Base64 JSON 请求：`region`、`minConfidence`、可选 `screenshot` 绝对路径），直接调用 SpringBoard 内的 `ZXPaddleOCRBridge` 单例（与控制台 `/api/ocr` 共享同一 worker 进程，零双份模型内存占用），返回定长 JSON `{texts, engine, provider, worker_pid}`；
  - Python SDK 新增 `device.paddle_ocr(region=(0,0,0,0), *, min_confidence=0.3, screenshot=None, timeout=35)`，同时 `device.ocr(..., engine="paddleocr")` 也可直接切换引擎，不再局限于 8080 控制台调用。
- 详细参数契约、实机根因与验证边界见 [AX 参数化与稳定性说明](AX_PARAMS_AND_STABILITY_20261202.md)、[接口参考](API_REFERENCE.md) 与 [visible2095 C 入口与诊断文档](AX_VISIBLE2095_DIAGNOSTICS.md)。

### visible2095 C AX 诊断（2026-11-27）

- `visible2095` 正从运行时 Objective-C 类方法切换为动态解析的 AX C 接口；`legacy` 采集入口保留。每次检查使用有界错误码和阶段名，节点属性读错可定位到 AX 属性 ID 与数组索引；成功快照带符号、阶段、2095/3015 原始计数和属性统计。
- 桌面 AX 工具显示并支持复制/导出分阶段 diagnostics；服务端错误头放大到 64 KiB，保留详细诊断文本。阶段码及参数合同见 [visible2095 C 入口与诊断文档](AX_VISIBLE2095_DIAGNOSTICS.md)，HTTP/TCP/Python 参数见 [接口参考](API_REFERENCE.md)。
- 本轮完整 Python 回归：`python -m unittest discover -s tests -v`，113 项通过。此验证覆盖协议和诊断合同，不包括 Apple SDK Objective-C++ 编译或原生 AX stub 故障注入。
- **未完成**：当前改动尚无旧账号 macOS Actions 的编译及双包证据；尚无真实设备 2095/遮挡节点对照采集。完成 Actions 和安装包校验后更新此节。

1. 已从 ios-mcp 云端运行下载并核验完整 ONNX Runtime/OpenCV 构建归档；把同次运行的完整 iOS runtime 安装树（205 个文件）同步至本仓库，三个 `.a` 与头文件成套匹配。
2. 已直接下载 `det.onnx` 与 `rec.onnx`；模型、配置和字典五个资源均通过 `sha256.json` 校验。
3. [ios-mcp 构建运行](https://github.com/ssoftwarepp/ios-mcp/actions/runs/45048102079) 的依赖编译与上传成功，但该项目后续 Rootless `.deb` 步骤失败；该运行没有完整 ios-mcp DEB。
4. 已将当前源码构建快照推至私有仓库 `ssoftwarepp/IOS-SFP-private-build`，提交 `3e97ae9a0171a596153e5290bb2c97fa5a41fc12`。[Actions 运行 45062307131](https://github.com/ssoftwarepp/IOS-SFP-private-build/actions/runs/45062307131) 成功：App、Rootless/Roothide `.deb` 构建及两次实际包内容校验通过，产物 `IOS-SFP-rootless-deb` 和 `IOS-SFP-roothide-deb` 已上传。验收核对了 worker 的 arm64 Mach-O 可执行头、iOS 平台标记、执行位与四份模型资源摘要。原 `origin` 和当前本地分支的提交历史未改；真机 OCR 尚待执行。
5. 根据 `D:\codex_data\ajjl\hy\脚本.txt` 最终覆盖的 `FLOW`，实际入口只有 `click_zgd → scan_more`。新增 [横向批量扫描 helper](layout/usr/share/zxtouch/python/zxtouch/batch_scan.py)，组合已有模板匹配、AX 容器定位、分段横扫、按模板索引与容器相对 X 去重、回切、横向查找领取入口和关闭后消失验证。`app_timeout=8` 限制应用回切调用，`scan_timeout=45` 单独限制每批任务扫描和领取入口横扫；调用时使用实际存在的设备端 PNG 路径；MQ 的 `Attachment:` URI 与深层 XPath 不直接兼容，仓库与给定脚本目录均未找到原脚本引用的 `ys_g.png`。

## 构建后检查

在 macOS/Theos 环境执行 `make package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1`，再运行 `python3 ocrworker/verify_package.py packages/实际生成的文件.deb` 检查 worker 的 arm64 Mach-O 可执行头、iOS 平台标记与执行位、四份运行资源及包内 SHA256。源码单测可运行 `python3 -m unittest discover -s tests -q`；此命令不替代真实安装包和设备 OCR 验证。

## 已取得的完整编译产物

来源：[ios-mcp Actions run 45048102079](https://github.com/ssoftwarepp/ios-mcp/actions/runs/45048102079)，提交 `7f3611da20edacbbe7c71bcac7f692a5ba6a0ed7`，macOS 15 / Xcode 16.4，iOS arm64。ONNX Runtime 1.20.1、OpenCV 4.10.0 编译成功，编译目录和安装树上传成功。整场运行随后在 Rootless `.deb` 打包步骤失败；**这不影响已上传的编译产物，但该运行没有完整 DEB**。

完整 Artifact ID `14764354086`，原始 ZIP：`D:\github_project\ios-mcp\artifacts\ios-mcp-paddleocr-complete-build-7f3611da20edacbbe7c71bcac7f692a5ba6a0ed7.zip`；171,829,574 字节，SHA256 `26dce86117ec0c0fac2177ece71192aaf563e2f2ffabef0076a98d61a5bff159`（与 GitHub Artifact digest 一致）。解包目录：`D:\github_project\ios-mcp\artifacts\complete-build-7f3611d`。三份内层 tar 和 `SHA256SUMS` 均保留并已逐项核对：

| 归档 | SHA256 | 内容 |
| --- | --- | --- |
| `onnxruntime-ios-build.tar.gz` | `7a2cfcd9957d894a8f0569e5680837cf00e3a77bb4d77fb0dbc7c0d68bfbc47d` | 完整 `ort-ios/` 构建树 |
| `opencv-ios-build.tar.gz` | `8b12d3ee8adbcb4ea545470efb914e96a5659f64dc5ef893ac96f16755d60bf3` | 完整 `cv-ios/` 构建树 |
| `runtime-ios.tar.gz` | `32f63d2e2845885f99c2de57699cd32bd3f17d0d6397371eb3774af7f8251fb2` | 安装树 `runtime/ios/`：静态库、ONNX Runtime 头文件、完整 OpenCV 安装头文件和其他安装产物 |

原始 tar 完整保留，含 macOS runner 的构建路径和符号链接。Windows 解包目录将指向文件的链接实体化，7 个指向目录的链接记录在 `directory-symlinks.json`；原始 tar 是精确保存的编译输出。CMake/Xcode 构建树中的路径仍是 runner 路径，不等同于在本机直接可重新编译的工程。

## IOS-SFP 中的运行时文件

已将**同一次运行**的 `runtime/ios/` 安装树逐文件复制到 `third_party/paddleocr/runtime/ios/`，覆盖先前运行生成的三个 `.a`，使头文件和库版本匹配；205 个文件在复制后与提取的安装树逐一核对。构建链接由 [ocrworker/Makefile](ocrworker/Makefile) 指向这里。

| 文件（相对仓库根目录） | 字节 | SHA256 |
| --- | ---: | --- |
| [`third_party/paddleocr/runtime/ios/lib/libonnxruntime.a`](third_party/paddleocr/runtime/ios/lib/libonnxruntime.a) | 24,350,216 | `6d208c91a87c32d88f00b3b0b24598e3e3593f21b5ef6764f1550ef3f310b5bb` |
| [`third_party/paddleocr/runtime/ios/opencv/lib/libopencv_core.a`](third_party/paddleocr/runtime/ios/opencv/lib/libopencv_core.a) | 3,728,136 | `23cf0b4fa662f341f9300df1d88c9da2dc20f786d442fa5607ed071dde4ae095` |
| [`third_party/paddleocr/runtime/ios/opencv/lib/libopencv_imgproc.a`](third_party/paddleocr/runtime/ios/opencv/lib/libopencv_imgproc.a) | 4,165,624 | `c79b666f813ad3fee10ebcae98b7016079098814645304881c450fb942bebf54` |

ONNX Runtime 头文件位于 `third_party/paddleocr/runtime/ios/include/`（含 `onnxruntime_cxx_api.h`）；OpenCV 的完整安装头文件树位于 `third_party/paddleocr/runtime/ios/opencv/include/opencv4/opencv2/`（含 `core.hpp` 和 `imgproc.hpp`）。顶层 [Makefile](Makefile) 以 `onnxruntime_cxx_api.h` 是否存在决定是否将 `ocrworker` 纳入构建；现在这个条件已满足。

## 模型资源与验证状态

`third_party/paddleocr/models/det.onnx`（4,826,518 字节，SHA256 `a431985659dc921974177a95adcfbb90fd9e51989a5e04d70d0b75f597b6e61d`）和 `rec.onnx`（16,534,782 字节，SHA256 `da72dc72ca4dc220df0dfde68c1dedc31c58d3e76a25871122e5056227d50092`）已按 [ios-mcp 依赖锁](https://github.com/ssoftwarepp/ios-mcp/blob/7f3611da20edacbbe7c71bcac7f692a5ba6a0ed7/third_party/paddleocr/dependencies.lock.json) 直接下载并核对。`det.yml`、`rec.yml`、`dictionary.json` 已有，恢复为源文件 LF 换行后，模型目录的五个资源全部匹配 `sha256.json`；`ocrworker/models/` 中对应三个配置文件也已恢复 LF。原始静态库 ZIP 仍保留在 ios-mcp 的 `artifacts/` 目录，本仓库使用的是最新运行的整套 runtime，不再使用旧 ZIP 中的三份 `.a`。

**尚未验证 IOS-SFP 本仓库 worker 的实际编译、安装及真机 OCR**；参考项目的 worker 编译与单测通过并不等于 IOS-SFP 构建通过。没有为 IOS-SFP 提交或推送上述资源。
