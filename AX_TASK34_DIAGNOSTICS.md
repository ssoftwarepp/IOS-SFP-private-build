# Task34 AX 坐标取点：构建与真机验证说明

当前构建标记：`AXPOINT-20261128-03/task34/v4`；提交：`7c0cdbe3c016a4baf4452cf4aaf6657d9d8aef69`；父提交：`5712cdbe447c91b1edcf340aee4054e396111882`；Rootless/Roothide 包版本：`1.0.2-sfp13-axpoint20261128`。CI 运行 `46113067677` 已成功，两个 DEB 构建、校验并上传。随后直接通过设备只读取点接口完成真机验证：**屏幕范围内的逻辑坐标可命中；原 `(522,567)` 超出该设备逻辑屏宽，仍返回 `-25202`**。这不等于原脚本已修复，也不代表桌面 SpringBoard 已验证。

## Foreground PID repair (2026-11-28)

Task34 now follows the existing tree PID fallback: focused PID, foreground application PID, foreground `processState` PID, then SpringBoard self PID only when the foreground object is absent or identifies `com.apple.springboard`. Every selected PID passes the existing live-process check. This repairs the missing processState branch that could report 3405 while tree capture succeeded. Desktop fallback, direct native hit testing, deadlines and ownership are preserved. The current device check confirms foreground-app direct hit with PID 58034; SpringBoard desktop capture remains unverified.

## Invalid application-root hit recovery (v3)

Device v2 evidence: PID 42117, application root creation nonnull, direct hit status -25202 after 124ms. PID repair is effective; direct hit remains failed. v3 preserves the same direct function and float ABI. Only when application direct hit returns -25202, and AXUIElementCreateSystemWide is exported by the selected runtime, v3 creates a system-wide root and performs one direct native hit with the same point. No WithParams cast, traversal, frame containment or fabricated element is used. Both attempts share the original deadline. Failed nonnull outputs, application root and system root are released. Diagnostics contain applicationHitStatus, systemHitStatus, systemRootSymbol, systemRootAvailable, systemRootTried and hitRoot. Missing optional symbol or null system root leaves the original error intact. System-wide hits can identify overlays from other processes; the top-level pid continues to identify the selected foreground process, not a verified hit-owner PID. Root fallback is an implementation candidate, not a claimed target-device repair.

## WithParams native hit investigation (v4)

Device v3 evidence: pid 43868, app direct -25202 and system-wide direct -25202, selected AXRuntime; both roots existed and completed in 64ms. v4 preserves the app direct path. On app direct -25202 it resolves the optional AXRuntime `AXUIElementCopyElementAtPositionWithParams` symbol from the same image. It calls system-wide WithParams(root, out, 1, x, y) when its root exists, then application WithParams(root, out, 1, x, y) if the preceding attempt failed or returned no element. Failed nonnull outputs are released before another call. Each call checks the same deadline and sets messaging timeout based on remaining budget. Diagnostics report per-root WithParams status, availability, tried flags and hit mode. Real-device observation confirms the application direct call can return a genuine foreground-app AX node for in-range logical coordinates. At out-of-range logical `(522,567)`, both WithParams attempts return `-25202`; no real-device WithParams success has been observed. Native fixtures cover synthetic success and failure branches, not a real-device fallback success.

## Exact native operation

Task34 alone resolves `AXUIElementCreateApplication`, falling back to `_AXUIElementCreateAppElementWithPid` when absent, and calls exact `AXUIElementCopyElementAtPosition(application, &element, (float)x, (float)y)`. AXRuntime and the two known Accessibility image paths are the only AX candidates. FrontBoard image is a separate PID helper. The optional WithParams entry has a separate typed function pointer and flags=1; no traversal or frame-containment substitute is used. The target device resolves the AXRuntime direct/WithParams exports. Application-direct returned status 0 and real element attributes during the device checks below; successful WithParams fallback and other iOS versions remain unverified.

`PointCapture.inc` has a private runtime table, one process-lifetime pin per successfully opened image (maximum four), and no request-path `dlclose`. `RTLD_DEFAULT` is not used. No Task34 write to the legacy `zx*` function table. The actual selected create/image and raw signed hit AX status are included in bounded diagnostics. Main-queue capture owns the application, returned hit element, and each CopyAttributeValue output in separate `@finally`/per-attribute release; a nonzero hit status with a nonnull element still releases the element. No AXChildren enumeration is involved.

## Deadline and ownership

The point request uses continuous `mach_continuous_time` converted to monotonic nanoseconds: `Dq=T0+750ms`, work cutoff `Dw=T0+2750ms`, response decision `D=T0+3000ms`. Created/setup/Queued never reaching Running before Dq report 3411, even if D timer is scheduled first. Once Running, expiry reports 3412. Each remote AX request gets `min(500ms, remaining-to-Dw - 20ms)` after confirming remaining exceeds 25ms; completion cannot claim success after D. The fixed budget includes first loader initialization and main-queue delay. Synchronous main-thread callers get 3415 rather than a main-thread wait. One nonblocking permit permits at most one live/waiting/late Task34 operation; other requests get 3414. Timers and blocks hold or briefly strongify the heap context, never caller stack or socket. The caller is the only wire owner; on timeout a native call already in progress is not canceled. The last setup/main/completion block to exit releases the permit, never the timer/caller.

## Wire format

Success: `0;;application/json;;<UTF-8 byte length>\r\n` followed by at most 65536 bytes of JSON containing `pid`, `x`, `y`, real `element`, marker and diagnostics. Failure: one `-1;;<bounded localizedDescription>\r\n` line; diagnostics JSON at most 32768 UTF-8 bytes, full error header at most 65536 bytes, fallback static code 3417 line on malformed framing or invalid bytes. Diagnostic strings are bounded and semicolons, CR/LF, U+2028/U+2029 are escaped; the Python point-specific reader measures the first CRLF line (not any following buffered packet), retains the next packet after a normal error, and closes the connection for oversize/malformed framing. Other tasks retain existing helper defaults.

## Codes

`3400` point validation; `3401` runtime load; `3402` create resolution; `3403` direct hit resolution; `3404` copy resolution; `3405` foreground PID; `3406` application creation; `3407` raw native hit status; `3408` hit returned null; `3409` leaf construction; `3410` JSON encoding; `3411` pre-Running queue deadline; `3412` Running deadline; `3413` AX messaging timeout setup; `3414` busy; `3415` main-thread caller; `3416` Objective-C exception; `3417` protocol/size; `0` success.

## 真机坐标单位与复测（2026-11-28）

- 设备 `/api/status` 返回物理屏幕 `750×1334`、`screenScale=2`，因此竖屏逻辑尺寸为 `375×667`。截图、图色、找图结果使用物理像素；任务 34 `get_element_at_point(x,y)`、HTTP `/api/ax/point` 和 AX frame 使用逻辑点。截图像素转取点坐标时，两轴分别除以倍率：`pointX=pixelX/screenScale`，`pointY=pixelY/screenScale`。已是逻辑点的数据不重复换算；旧触摸接口的单位另按各自接口处理。
- 脚本日志曾把 `(522,567)` 标成 `logical`，但其 `x=522` 超出当前设备逻辑宽度 `375`。该点在 v4 仍返回 HTTP 502、Task34 `3407/-25202`：`applicationHitStatus=-25202`、`systemWithParamsStatus=-25202`、`applicationWithParamsStatus=-25202`，两个 WithParams 调用都实际尝试；这不是 PID=0 或等待超时。
- 在当前前台应用 `com.yy.kiwi` 中，对物理像素 `(522,567)` 做一次除以 2 得到逻辑点 `(261,283.5)`：HTTP 200，`ok=true`，`applicationHitStatus=0`，`hitMode=application-direct`，PID `58034`。初次实测在当前画面命中 `recommend_page_collectionview`（frame 为 `{x:0,y:108,width:375,height:510}`）；再次实测当前画面在该坐标命中 `WebAccessibilityObjectWrapper`，`label="玩"`、frame `{x:254,y:274,width:12,height:17}`。返回节点随屏幕内容改变，不能把第一次的容器节点当成固定命中结果。
- 修复位置为**截图像素坐标流入 Task34 之前的脚本调用边界**，例如 `find_node_at_point -> get_element_at_point`；只对来源确认为截图像素的坐标转换一次。不应把所有参数在 native 层盲目除以 2，否则现有逻辑点调用会被错误缩小。原设备脚本未修改；浏览器只读取点复测不代表整条脚本流程已重新验收。
- 脱敏真机证据：`../device_check_20261128.json`（先前正反坐标对照）和 `../device_recheck_20261128T060228Z.json`（再次返回 `label="玩"`）；仅存请求坐标与响应，不含访问令牌。SpringBoard 桌面点抓取、WithParams 在有效坐标上的回退成功和脚本端坐标修复均尚未单独实测。

## 构建与验证边界

- 本地完整 Python 回归：127 项通过。私有 Actions 运行 `46113067677`，提交 `7c0cdbe3c016a4baf4452cf4aaf6657d9d8aef69`，Python、macOS 原生八场景夹具、iOS App、Rootless 和 Roothide 构建、校验及上传全部成功。Rootless Artifact `15251061050`、Roothide Artifact `15251105855` 的元数据均为非过期且非零大小；没有下载归档。
- 原生夹具证明合成的调用顺序、状态、时限与引用计数，不等于真机 WithParams 成功。上述 HTTP 取点成功证明当前设备、当前前台应用上的应用根 direct 路径可返回真实节点；尚不证明桌面 SpringBoard 路径。
- 根工作树已有与本任务无关的改动和 60 项暂存删除，受保护 `.git/index` SHA256 为 `55460cc590fd72199ed723ea0820cbabf9fffd167ee40d99d54c012172df2db0`。此说明更新仅在独立 `build/axpoint_20261128_params/source/` 快照中，不改变已推送的七文件提交、安装包或根工作树。更完整的构建记录见 `../validation.md`。
