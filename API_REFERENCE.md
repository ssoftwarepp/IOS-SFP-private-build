# IOS-SFP 接口参考

适用源码：本仓库当前 HTTP、Socket、Python 实现（对应 `1.0.2-sfp40-v32-20261230`）。本文按实际代码说明参数、返回值、异常与注意事项，不把浏览器调试页面当作脚本运行的前置条件。

- **覆盖范围**：项目公开的 **25 个**控制台 HTTP 路由、TCP 6000 全部核心任务（含 Task 30–36、42–54）、`iossfp.client.IOSSFP`（别名 `iossfp`）的 **98 个**公开方法（含 `disconnect`/`reconnect`/`crop_image`，不含 `__init__` 与私有方法），以及 `iossfp.automation` / `iossfp.batch_scan` 进程内辅助函数。
- **相关专题文档**：脚本设置页与声明式 XUI（`ui.json` / `show_ui` / `window.iosSfpBridge`）见 [SCRIPT_SETTINGS.md](SCRIPT_SETTINGS.md)；加密脚本与云更新见 [CLOUD_UPDATE.md](CLOUD_UPDATE.md)。
- **源码对照**：HTTP 路由源自 [`RemoteDashboardServer.m`](app/iossfp/RemoteDashboardServer.m)、[`DashboardTools.inc`](app/iossfp/DashboardTools.inc) 和 [`AdvancedTools.inc`](app/iossfp/AdvancedTools.inc)；设备控制、健康守护与 XUI 源自 [`DeviceControl.mm`](pccontrol/DeviceControl.mm)、[`DeviceHealth.m`](iossfp-runner/DeviceHealth.m)、[`ScriptSettings.xm`](pccontrol/ScriptSettings.xm) 和 [`xui_renderer.html`](layout/usr/share/iossfp/ui/xui_renderer.html)；Python SDK 源自 [`client.py`](layout/usr/share/iossfp/python/iossfp/client.py)、[`automation.py`](layout/usr/share/iossfp/python/iossfp/automation.py) 和 [`batch_scan.py`](layout/usr/share/iossfp/python/iossfp/batch_scan.py)。

## 1. 入口、认证与坐标

- HTTP 控制台：`http://<设备IP>:8080/`。所有 **25 条**路由（包括 `/`）都要求 URL 查询参数 `token=<配对令牌>`；令牌不匹配返回 HTTP 403、`{"ok":false,"error":"配对令牌无效。"}`。令牌放在 URL 查询串，**不是** JSON body 或 `Authorization` header。服务需在配置中启用且有令牌；见源码 `RemoteDashboardServer.m:83-97,452-503`。
- HTTP JSON POST：`Content-Type: application/json`；两个文件上传路由使用 `multipart/form-data`。普通成功响应为 HTTP 200；错误 JSON 均包含布尔字段 `ok:false` 和字符串字段 `error`，特殊状态码逐路由列出。截图、下载、首页成功时返回原始文件/HTML，而非 JSON。
- Socket：TCP `<设备IP>:6000`，Python `iossfp(ip)` 可在手机脚本中使用 `127.0.0.1`；Socket 请求不使用 HTTP token。浏览器只是调试客户端，脚本在手机端独立连接 TCP 6000。
- **截图物理像素**：截图宽高、颜色点/搜索、模板匹配及其 ROI、Vision/PaddleOCR ROI 与结果框、`touch()` 均按截图左上角原点的像素。`region` 顺序统一为 `[x, y, width, height]`，前两项是左上角，不是右下角。`/api/status` 的 `screen.width/height` 是数值字符串。
- **AX 逻辑点**：AX `frame`、`get_element_at_point(x,y)`、`/api/ax/point` 和 `/api/ax/tap` 的输入为 iOS 逻辑点。转换到截图/触摸像素：`pixelX=pointX*screenScale`、`pixelY=pointY*screenScale`。`/api/ax/tap` 内部完成该转换；`automation.tap_element()` 同样完成转换。返回的 `screenScale` 是 number，不要再缩放找图结果。
- 命中与未命中不同：原生模板匹配成功但找不到目标时返回空 `matches` 和 `count:0`；找色可返回 `found:false`；OCR 成功但无文字返回空 `texts`。旧 `/api/image/match` 则把匹配失败视为 502。

以下示例中 `DEVICE_IP` 和 `PAIR_TOKEN` 是调用方持有的实际设备 IP、配对令牌；请求示例为结构示范，不含现成密钥。

## 2. HTTP：脚本、状态及日志

除特别注明外，下列所有 HTTP 路由均附加 `?token=<配对令牌>`，无额外公共 body 字段。

### `GET /`

无其他参数。返回控制台 HTML（`text/html`）。页面入口是 `/var/jb/Applications/iossfp.app/index.html`；文件不可读时返回简短的 HTML 文本。源：`RemoteDashboardServer.m:332-348`。

### `GET /api/scripts`

无其他参数。返回 `{"ok":true,"scripts":[...]}`；每个 `scripts[]` 对象：`path` 为相对于 `/var/mobile/Library/IOS-SFP/scripts/` 的 `.bdl` 目录路径，`name` 为不带 `.bdl` 的名称，`entry` 为 `info.plist` 中的入口文件名（缺失时 `""`），`type` 为入口文件扩展名（缺失时 `""`）。按 `name` 排序。源：`RemoteDashboardServer.m:116-142,350-354`。

### `GET /api/status`

无其他参数。返回 `{"ok":true,"status":{...}}`，`status` 各字段如下：

| 字段 | 类型 | 含义 |
| --- | --- | --- |
| `running` | boolean | HTTP 服务是否运行。 |
| `serviceOnline` | boolean | TCP 6000 屏幕尺寸查询是否成功。 |
| `port` | number | HTTP 端口，默认 8080。 |
| `screen.width`, `screen.height` | string | 屏幕像素宽、高；查询失败时可能为空串。 |
| `screenScale` | number | iOS 逻辑点到截图物理像素的倍率。 |
| `orientation` | string | 设备返回的屏幕方向值，失败时为空串。 |
| `battery` | string | 设备返回的电量字段，失败时为空串。 |
| `foregroundApp` | string | 当前前台应用的 bundle ID，失败时为空串。 |
| `scriptPlaying`, `recording` | boolean | 是否正在执行脚本、录制。 |
| `lastAction`, `lastError` | string | 最近一次控制台动作、错误描述。 |
| `scriptCount` | number | 扫描出的 `.bdl` 脚本包数量。 |

源：`RemoteDashboardServer.m:282-314,356-360`。

### `GET /api/logs`、`POST /api/logs/clear`

均无其他参数、无请求 body。`GET` 返回 `{"ok":true,"logs":"..."}`，`logs` 为脚本运行输出；文件缺失返回空串，过长仅保留末尾 262144 个 UTF-16 字符并添加截断提示。`POST` 清空日志，成功 `{"ok":true}`，文件写入失败 HTTP 500 错误 JSON。日志路径 `/var/mobile/Library/IOS-SFP/coreutils/ScriptRuntime/output`。源：`Config.h:14`、`RemoteDashboardServer.m:316-320,362-376`。

### `POST /api/run`、`POST /api/stop`

- `/api/run` body：`path`，必填 string，为 `/api/scripts` 中的相对 `.bdl` 路径，例如 `demo.bdl`；目录必须位于脚本根目录下并实际存在。不存在返回 HTTP 404。成功或底层启动失败均为 HTTP 200 `{"ok":boolean,"result":string}`：`ok` 判断 TCP 原始响应是否以 `0` 开始，`result` 保留原始响应。
- `/api/stop` 无 body；HTTP 200 `{"ok":boolean,"result":string}`，`ok` 为底层响应以 `0` 开始。源：`RemoteDashboardServer.m:100-114,378-395`。

### `POST /api/record/start`、`POST /api/record/stop`

无 body。两者都返回 HTTP 200 `{"ok":boolean,"result":string}`；`result` 是底层响应文本。开始录制的 `ok` 判定为响应不以 `-1` 开始；停止录制判定为响应以 `0` 开始。源：`RemoteDashboardServer.m:397-411`。

### `GET /api/script`、`POST /api/script`、`POST /api/script/new`

- `GET /api/script?token=...&path=demo.bdl`：`path` 必填 string，相对 `.bdl` 路径。仅能读取 `info.plist` 的 `Entry` 指向的包内直接子文件 `.py`，要求 UTF-8 可读。成功 `{"ok":true,"path":"demo.bdl","content":"<Python源码>"}`；路径/类型错误 HTTP 400，入口读取失败 404。
- `POST /api/script` JSON：`path` 必填 string，同上；`content` 必填 string，新 Python 源码，UTF-8 编码长度最多 1048576 字节（空串允许）。成功 `{"ok":true}`；输入 HTTP 400，保存失败 500。
- `POST /api/script/new` JSON：`name` 必填 string，1..80 字符，不能是 `.`、`..`，不能含 `/`、`\`、`:`、回车或换行；`content` 必填 string，UTF-8 最多 1048576 字节。生成 `<name>.bdl/info.plist`（`Entry=main.py`、`FrontApp=""`、`Orientation="1"`）和 `main.py`。成功 `{"ok":true,"path":"<name>.bdl"}`；输入 HTTP 400，名称已存在 409，文件操作失败 500。源：`DashboardTools.inc:146-212`。

### `POST /api/assets`、`GET /api/download`

- `/api/assets` 为 multipart：`script` 必填 string，目标相对 `.bdl` 路径；`asset` 必填 file，上传的原始文件。文件名取上传名的最后一段，不能为空、`.`、`..`、`info.plist`，也不能含路径分隔符；**不限制扩展名**，最多 25 MiB。保存到脚本包根目录，同名文件先删除再复制。成功 `{"ok":true,"file":"文件名"}`；输入 HTTP 400，过大 413，复制失败 500。
- `/api/download?token=...&path=demo.bdl`：`path` 必填 string，目标相对 `.bdl` 路径；返回 `info.plist` 的 `Entry` 指向的文件，原始字节、附件下载响应；入口不存在返回 HTTP 404 JSON。此路由不进行 `.py` 编辑器的入口类型检查。源：`RemoteDashboardServer.m:323-330,413-447`。

## 3. HTTP：视觉与 AX

### `GET /api/screenshot`

默认无其他参数返回整屏 PNG；支持可选裁剪查询参数 `x`、`y`、`width`、`height`（四个整数必须同时提供，`x,y>=0`、`width,height>0`、范围 `0..10000`，单位截图物理像素），在手机端方向校正后裁剪再编码；另支持可选 `format`（`png` 默认，或 `jpeg`/`jpg`）和 `quality`（JPEG 压缩质量，整数 `1..100`，默认 `80`）。成功 HTTP 200，`Content-Type: image/png` 或 `image/jpeg`，body 为图片二进制；参数非法 HTTP 400、底层或越界失败 HTTP 502 错误 JSON。整屏截图尺寸就是后续图色 ROI 的物理像素边界。源：`DashboardTools.inc:1-53`。

### `GET /api/ax/tree`、`POST /api/ax/point`、`POST /api/ax/tap`

- `/api/ax/tree` 参数：`mode` 可选 `legacy` / `visible2095`，默认 `legacy`；`budgetMs` 可选整数 100..30000，默认 3000；`attrScope` 可选 `numeric`（默认，仅读数字属性）/ `string`（仅读字符串属性）/ `both`（数字与字符串都读）；`probeCounts` 可选 `0` / `1`（或 `false` / `true`，默认 `0`），控制是否执行额外的 `3015`/`2095` 统计探测。成功 `{"ok":true,"tree":{...}}`；`tree` 有 `pid`（number，前台进程 ID）、`mode`、`attrScope`、`probeCounts`、`backend`、`count`（number，节点数）、`candidateCount`（number，实际返回的候选/2095 节点数）、`sourceCounts`（2095 与 3015 原始数组长度；未探测或无法读取时为 null）、`limitReached`（boolean，采集触及预算或 2000 候选上限）、`diagnostics`（阶段、符号、属性统计、问题样本）、`root`（AX 节点）。底层失败/缺失 root 为 HTTP 502；非法参数为 HTTP 400；错误文本包含 `IOSSFPAX` 错误码、`stage`、PID、属性 ID、节点索引和 JSON diagnostics。
- AX 节点常见字段：`role`（角色字符串）、`children`（子节点数组）、`frame`（`{x,y,width,height}`，逻辑点）、`identifier`、`label`、`value`、`elementType`、`windowContextId`、`source`、`snapshotPath`；除节点结构外具体属性由可用性决定，并非每个节点都有。树结合真实子节点和窗口/数字候选集合，`role:"AXCandidateGroup"` 的分组并不表示纯粹的递归 `AXChildren` 关系。源：`AccessibilityTree.xm:76-168,274-337,481-484`。
- `/api/ax/point` JSON：`x`,`y` 均必填有限 number，范围 0..10000（含边界）；可选 `coordUnit`（`"logical"` 默认或 `"physical"`，物理像素由服务端按 `screenScale` 换算为逻辑点）、`budgetMs`（整数 `500..15000`，默认 `3000`）、`attrScope`（`"numeric"` 默认 / `"string"` / `"both"`）、`allowSystemWide`（布尔，默认 `true`，仅在应用直连重试仍失败时尝试无参数 `AXUIElementCreateSystemWide` 直连兜底）。成功 `{"ok":true,"result":{"pid":number,"hitPid":number,"x":number,"y":number,"element":AX节点,"diagnostics":{...}}}`；无命中或底层失败 HTTP 502（含完整 `diagnostics` JSON，超界带 `outOfLogicalBounds`），格式错误 400。源：`AdvancedTools.inc:1-38`。
- `/api/ax/tap` JSON：`x`,`y` 必填有限 number、范围 `[0,10000)`，单位逻辑点；`jitter` 可选 number/boolean，默认 false；`minDelayMs` 可选 number，默认 0；`maxDelayMs` 可选 number，默认 `minDelayMs`。两项延时均须有限且满足 `0<=minDelayMs<=maxDelayMs<=2000`（毫秒）。`jitter=false` 时仍校验延时，但实际传入 0。命中点先乘 `screenScale` 再发触摸。成功 `{"ok":true,"x":原输入,"y":原输入}`；输入 HTTP 400，触摸失败 502。源：`DashboardTools.inc:23-52`。

### `POST /api/color/pick`、`POST /api/color/search`

- `/api/color/pick` JSON：`x`,`y` 必填 number、范围 `[0,10000)`，坐标会取整数，单位截图物理像素。成功 `{"ok":true,"rgb":["R","G","B"]}`，RGB **三个元素是字符串**，各值 `0..255`；输入或超界 HTTP 400，底层失败 502。源：`DashboardTools.inc:54-74`。
- `/api/color/search` JSON：`region` 必填 `[x,y,width,height]` 四个有限 number，取整后 `x,y>=0`、`width,height>0`、`x+width,y+height<=10000`；`rgb` 必填 `[R,G,B]` 三个有限 number，取整后每通道 0..255；`tolerance` 可选 number，默认 0，取整后 0..255。颜色比较每通道在 `[rgb-tolerance,rgb+tolerance]`（截断至 0..255）。未找到成功响应 `{"ok":true,"found":false}`；找到为 `{"ok":true,"found":true,"x":"像素坐标","y":"像素坐标","rgb":["R","G","B"]}`，坐标与通道均为字符串。输入 HTTP 400，底层错误 502。源：`DashboardTools.inc:76-115`。

### `POST /api/image/match`（旧单图接口）

JSON：`path` 必填 string，相对 `.bdl` 包；`template` 必填 string，该包内单个 `.png`/`.jpg`/`.jpeg` 文件名；`threshold` 可选 number，`(0,1]`，缺失或不在范围时重置为 `0.8`。底层固定最多尝试 2 次、缩放因子 `0.8`，不支持 ROI、掩模、多个命中或独立模板库。成功 `{"ok":true,"frame":{"x":"...","y":"...","width":"...","height":"..."}}`；四个 frame 值是数字字符串、单位物理像素。输入 HTTP 400，文件缺失 404，底层匹配失败 502。源：`DashboardTools.inc:117-144`。

### `POST /api/image/templates`（上传独立模板）

multipart 的 `asset` 必填 file：PNG 文件，文件名需满足上文素材安全名称规则并以 `.png` 结尾；文件大小 **1..25 MiB**。保存到设备 `/var/mobile/Library/IOS-SFP/templates/`，同名文件原子覆盖。成功 `{"ok":true,"name":"模板.png"}`；文件名 HTTP 400，空文件/超限 413，写入失败 500。此接口不需要 `script`。源：`AdvancedTools.inc:19-40`。

### `POST /api/image/matches`（原生多模板）

JSON 请求的每个参数如下：

| 参数 | 类型 / 默认 | 作用 |
| --- | --- | --- |
| `templates` | 必填 array，1..12 项 | 每项 `{ "name":"图片.png", "script":"可选脚本包.bdl" }`。`name` 必填安全 PNG 文件名；`script` 省略时从独立模板目录读取，填写时从对应脚本包读取。数组索引就是结果 `index`，从 0 开始。 |
| `masks` | 可选 array，默认无掩模 | 与 `templates` 等长；每项为 `null`（该模板不过滤像素）或同上 `{name,script?}` PNG。掩模 alpha=255 的像素参与计算，其余跳过。 |
| `snapshot` | 可选 string，默认实时截图 | 独立模板目录中已有的 PNG 文件名。填入时以该图代替实时截屏，用来测试“同一帧裁剪后找图”；不接受路径。 |
| `region` | 可选四数字数组，默认全图 | `[x,y,width,height]`，物理像素；负起点截到 0，右/下边界截到截图尺寸，截取后区域必须非空。 |
| `threshold` | 可选 number，默认 0.85 | 分数阈值，`0<threshold<=1`。 |
| `maxResults` | 可选整数，默认 30 | 返回的非重叠命中上限，`1..100`；优先保留分数高的命中。 |
| `minScale` | 可选 number，默认 1 | 起始模板倍率，范围 `0.25..3`，不大于 `maxScale`。 |
| `maxScale` | 可选 number，默认 1 | 结束模板倍率，范围 `0.25..3`，不小于 `minScale`。 |
| `steps` | 可选整数，默认 1 | 从最小到最大倍率采样的尺度数，`1..9`；为 1 时仅使用 `minScale`。 |
| `gray` | 可选 boolean，默认 `false` | 设为 `true` 时按 BT.601 亮度（`0.299R + 0.587G + 0.114B`）执行单通道灰度匹配，仍保留透明 PNG / `masks` 的 Alpha=255 掩模语义。 |
| `engine` | 可选 string，默认 `opencv` | 匹配引擎：`opencv`（`iossfp-ocr-worker` 原生 OpenCV）或 `legacy_ssd`（旧滑窗回退）。 |
| `frameId` | 可选正整数 | 复用 worker 内存中已缓存底图槽位的帧 ID（0 截屏 0 传图；失效时返回 `FRAME_EXPIRED`）。 |
| `captureSlot` | 可选 string | 底图槽位控制：`cur`（抓取新帧并轮转旧帧到 `prev`）或 `prev`（复用上一帧）。 |

成功 `{"ok":true,"result":{"matches":[{"index":0,"x":120,"y":240,"width":48,"height":48,"scale":1.0,"score":0.97}],"count":1,"width":750,"height":1334,"gray":false,"frameId":1,"engine":"opencv","orientation":1,"captureMs":4.2,"workerMs":6.1}}`：`x/y/width/height` 和顶层 `width/height` 都是截图物理像素的 **number**；`score` 为 0..1，`scale` 是模板倍率，`count` 等于 `matches` 数量，`gray` 指示本次是否使用灰度匹配。HTTP 层检查类型和文件，数值范围由设备端校验；输入 HTTP 400、文件缺失 404、底层匹配失败 502。源：`AdvancedTools.inc:77-166`、`MaskedTemplateMatch.mm`。

### `POST /api/image/crop`

`multipart/form-data` 表单：必填文件字段 `image` 与四个整数表单字段 `x`、`y`、`width`、`height`（`x,y>=0`、`width,height>0`、范围 `0..10000` 且不得超出源图宽高）；可选 `format`（默认 `jpeg`，可选 `jpg`/`png`）与 `quality`（整数 `1..100`，默认 `80`）。成功 HTTP 200 返回裁剪后的 `image/jpeg` 或 `image/png` 二进制；输入非法/越界 HTTP 400，裁剪或编码失败 HTTP 500。源：`AdvancedTools.inc:218-263`。

### `POST /api/ocr`

JSON：`region` 可选四数字数组 `[x,y,width,height]`，默认 `[0,0,0,0]`；每项有限 number、范围 0..10000（含），单位截图物理像素；宽高为零时按引擎的全屏语义处理。`engine` 可选 string，取 `vision`（默认，iOS Vision）或 `paddleocr`（本机 worker）。

- Vision 成功：`{"ok":true,"texts":[{"text":"字","x":"100","y":"200","width":"30","height":"18"}]}`。框四项是 **string**，像素坐标；无文本是 `texts:[]`。Vision 此 HTTP 路由使用默认的准确模式、无自定义词、无纠错。
- PaddleOCR 成功：`{"ok":true,"texts":[{"text":"字","x":100,"y":200,"width":30,"height":18,"confidence":0.94}],"engine":"paddleocr","provider":"...","worker_pid":123}`。`x/y/width/height` 和 `confidence` 是 number；`provider` 为引擎提供者字符串，`worker_pid` 为 worker 进程 ID。可选参数 `minConfidence`（默认 `0.3`，范围 `0..1`）控制最低置信度过滤。
- 输入 HTTP 400、截图/识别失败 502；非 SpringBoard 服务的编译分支请求 PaddleOCR 返回 503。PaddleOCR ROI 必须落在实际截图内。源：`AdvancedTools.inc:106-146`、`PaddleOCRBridge.m:166-182,228-239`。

HTTP 示例（配对令牌以命令行环境变量提供）：

```bash
curl --get --data-urlencode "token=$PAIR_TOKEN" "http://$DEVICE_IP:8080/api/status"
curl --get --data-urlencode "token=$PAIR_TOKEN" "http://$DEVICE_IP:8080/api/screenshot" --output screen.png
curl --get --data-urlencode "token=$PAIR_TOKEN" "http://$DEVICE_IP:8080/api/ax/tree?mode=legacy&budgetMs=3000&attrScope=numeric&probeCounts=0"
curl -X POST "http://$DEVICE_IP:8080/api/image/matches?token=$PAIR_TOKEN" -H 'Content-Type: application/json' -d '{"templates":[{"name":"button.png"}],"region":[0,0,750,1334],"threshold":0.9,"maxResults":5}'
curl -X POST "http://$DEVICE_IP:8080/api/ocr?token=$PAIR_TOKEN" -H 'Content-Type: application/json' -d '{"engine":"paddleocr","region":[0,0,0,0],"minConfidence":0.3}'
```

## 4. Socket 6000 协议

请求以 UTF-8 文本发送，末尾 `\r\n`；构造方式为 `str(task) + ';;'.join(str(arg) for arg in args) + '\r\n'`。**任务号与第一个参数紧挨着，不额外加 `;;`**。例如 `271;;0,,0,,0,,0;;;;0;;0;;;;0;;\r\n` 是任务 **27** 的 OCR 子任务 **1**，不是任务 271。普通成功响应以 `0` 开头、字段用 `;;` 隔开并以 CRLF 结束；错误为 `-1;;原因\r\n`。Python 普通响应解码为 `(True,list[str])` 或 `(False,str)`。源码：`datahandler.py:1-26`、`SocketServer.xm:123-155`、`Task.xm:30-47`。

| 任务 | 请求参数 | 成功响应 |
| --- | --- | --- |
| 30 截图 | 无（全屏 PNG：`30\r\n`）；全屏 JPEG：`30jpeg;;<quality>`（`1..100`）；区域裁剪：`<x>;;<y>;;<width>;;<height>[;;jpeg;;<quality>]`（物理像素非负整数，`width>0, height>0`，在手机端方向校正后用 `CGImageCreateWithImageInRect` 裁剪再编码） | `0;;image/png;;N\r\n` 或 `0;;image/jpeg;;N\r\n` + 精确 `N` 字节图片数据；越界或非法坐标返回 `-1;;原因\r\n`。 |
| 31 平面元素 | 无；手机端 ios-mcp 服务需响应 | `0;;application/json;;N\r\n` + `N` 字节 JSON-RPC 结果；客户端解出 `elements` 平面数组。 |
| 32 AX 树 | `<budgetMs>;;<mode>[;;<attrScope>[;;<probeCounts>[;;<extraBase64JSON>]]]`；`budgetMs` 100..30000（默认 3000），`mode` 为 `legacy`/`visible2095`（默认 `legacy`），`attrScope` 为 `numeric`/`string`/`both`（默认 `numeric`），`probeCounts` 为 `0`/`1`（默认 `0`）；第 5 段可选 Base64 JSON 支持 `compactAttrs`（boolean，跳过 `windowContextId`/`displayId`）、`buildGeometryTree`（boolean，默认 `false`，按控件 `frame` 几何包含关系重建虚拟父子层级而不增加额外 AX IPC）、`maxAttempts`（`1..4` 整数）、`filter`（JSON 对象 `{label?,identifier?,elementType?,role?,contains?,index?}`，命中即提前结束遍历）；兼容 1–4 段老请求 | `0;;application/json;;N\r\n` + `N` 字节 `{pid,mode,orientation,geometryTree?,attrScope,probeCounts,count,candidateCount,sourceCounts,budgetMs,elapsedMs,mainQueueWaitMs,filterMatched?,limitReached,root}`。 |
| 33 原生多图 | 一个参数：UTF-8 JSON 的 Base64 文本，支持 `templates`（1..12 个设备端 PNG 绝对路径）或 `items`（1..32 项独立区域/阈值批查）；其余键 `masks`、`screenshot`、`region`、`threshold`、`maxResults`、`minScale`、`maxScale`、`steps`、`gray`（可选 boolean，默认 `false`）、`engine`（`opencv`/`legacy_ssd`）、`frameId`、`captureSlot`（`cur`/`prev`）、`orientationMode`（`auto`/`portrait_fast`/`raw`）、`lazyConvert`（boolean）、`includeFrameDiff`（boolean）、`diffRegion`（4 项整数数组） | `0;;application/json;;N\r\n` + `N` 字节 JSON `{matches,count,width,height,gray,frameId?,engine?,orientation?,frameDiff?,captureMs?,workerMs?,results?}`。 |
| 34 AX 坐标命中 | 一个参数：Base64(UTF-8 JSON `{"x":逻辑点,"y":逻辑点}`) | `0;;application/json;;N\r\n` + `N` 字节 JSON `{pid,x,y,element}`。 |
| 35 结束进程 | 一个参数：应用 Bundle ID（不得含 `;;` 和控制字符）；例如 `35com.apple.Preferences\r\n` | `0;;N\r\n`，`N=1` 为确认退出，或运行态不可读但终止请求已发出；`N=0` 为已安装且确认未运行；失败 `-1;;原因\r\n`。 |
| 36 脚本设置页 | 一个参数：`.bdl` 脚本包绝对路径（要求包内含 `index.html` 或 `ui.json`） | `0\r\n`（仅表示设置页已请求弹出，随后异步保存 `settings.json`）；失败 `-1;;原因\r\n`。 |
| 42 已安装应用 | 无 | `0;;application/json;;N\r\n` + JSON `{apps:[{bundleId,name,type}]}`，包含系统与用户安装应用。 |
| 43 读取剪切板 | 无 | 定长 JSON `{text:字符串}`，支持空文本和换行。 |
| 44 清除应用数据 | Bundle ID | 定长 JSON `{bundleId,removedEntries}`；失败 `-1;;原因\r\n`。 |
| 45 前台进程名 | 无 | 定长 JSON `{name:可执行文件名}`；SpringBoard 返回 `SpringBoard`。 |
| 46 设置剪切板 | Base64 编码的 UTF-8 文本 | `0\r\n`；失败 `-1;;原因\r\n`。 |
| 47 免注入文本输入 | `TASK_INPUT_TEXT`：Base64 编码的 UTF-8 文本（支持中英文/Emoji/符号/换行）；优先走 `IOHIDEventCreateUnicodeEvent`（UTF-16LE）直达前台，不可用时回退 `appdelegate` 分布式通知 | `0\r\n`；非法 Base64 返回 `-1;;Invalid input text\r\n`。 |
| 48 硬件按键 | `TASK_PRESS_KEY`：`<key>[;;<durationMs>]`；支持键盘键 `enter/return/tab/delete/del/backspace/space/up/down/left/right`（HID Page `0x07`）与物理键 `home/power/volume_up/volume_down/mute`（Consumer Page `0x0C`）；`durationMs` 1..5000（默认 50/100） | `0\r\n`；非法键名或分发失败 `-1;;原因\r\n`。 |
| 49 PaddleOCR | 可选 Base64(UTF-8 JSON `{"region":[x,y,w,h],"minConfidence":0.3,"screenshot":"/abs/path.png","frameId"?:int,"captureSlot"?:"cur"|"prev","orientationMode"?:"auto"|"portrait_fast"|"raw","maxLineWidth"?:2048,"skipOversizedLines"?:false}`)；省略 `screenshot` 时走 `iossfp-ocr-worker` 共享 mmap 零拷贝通道并支持 `frameId` 跨找图/颜色分析复用；超宽文本行自动等比缩放到 `maxLineWidth`（默认 2048，不再报错中止） | `0;;application/json;;N\r\n` + JSON `{ok?,texts:[{text,x,y,width,height,confidence,clamped?}],frameId?,orientation?,elapsedMs?,clamped?,engine:"paddleocr",provider:"ncnn-cpu-fp16",worker_pid}`；失败 `-1;;原因\r\n`。 |
| 50 云同步指令 | `TASK_CLOUD_SYNC`（仅限本机 loopback `127.0.0.1`）：Base64(UTF-8 JSON `{action,...}`)；供 `iossfp.app` 与 `iossfp-runner` 间执行 `probe_cert` / `trust_cert` / `sync_catalog` / `install` 等云更新操作 | `0;;application/json;;N\r\n` + JSON 结果；非本机来源或非法请求返回 `-1;;原因\r\n`。 |
| 51 设备控制中枢 | `TASK_DEVICE_CONTROL`：Base64(UTF-8 JSON `{"action":"<名称>", ...}`)；支持 27 个 action：原 21 项（`open_url`、`get_screen_state`、`set_blackout`、`unlock_screen`、`wake_screen`、`get_brightness`、`set_brightness`、`get_volume`、`set_volume`、`set_mute`、`get_network_state`、`set_network`、`get_vpn_state`、`set_vpn`、`get_system_alert`、`dismiss_system_alert`、`get_device_health`、`configure_device_health`、`get_process_memory`、`get_system_metrics`、`safe_reboot`）+ v31 新增 6 项（`trim_worker_memory`、`get_worker_stats`、`get_process_state`、`list_running_apps`、`clear_background_apps`、`run_shell_capture`） | `0;;application/json;;N\r\n` + 定长 JSON（含 `ok:true/false` 及各 action 字段，详见第 5.6 节）。 |
| 52 运行时交互 UI | `TASK_SHOW_UI`：Base64(UTF-8 JSON `{"schema"?:{...},"values"?:{...},"html"?:str,"title"?:str,"timeout"?:300}`)；在 SpringBoard 顶层弹出表单并阻塞等待用户提交、取消或超时（5..1800 秒） | `0;;application/json;;N\r\n` + 定长 JSON `{ok,submitted,cancelled,timeout?,data,error?}`（详见第 5.7 节）。 |
| 53 颜色/区域分析 | `TASK_COLOR_ANALYZE`：Base64(UTF-8 JSON `{"mode":"points"|"multi_color"|"blobs"|"v_edges"|"ring"|"grid_stats"|"region_diff","items"?:[...],"frameId"?:int,"captureSlot"?:"cur"|"prev","orientationMode"?:"auto"|"portrait_fast"|"raw","includeFrameDiff"?:bool,...}`)；在 `iossfp-ocr-worker` 内通过 OpenCV + mmap 共享帧零拷贝执行，单次支持最多 16 项同帧批查 | `0;;application/json;;N\r\n` + 定长 JSON `{ok,frameId,orientation,width,height,mode?,points?|matches?|stats?|results?,frameDiff?,captureMs?,workerMs?}`；失败 `-1;;原因\r\n`。 |
| 54 原子手势派发 | `TASK_PERFORM_GESTURE`：Base64(UTF-8 JSON `{"action":"tap"|"long_press"|"drag"|"swipe","orientation"?:"auto"|"raw"|1..4,"fingerIndex"?:1,"jitterPx"?:0,"curve"?:"linear"|"ease_out",...}`)；在 SpringBoard 专用高优先级串行 HID 队列内原子执行，支持自动横屏逆旋转、15s 总时长上限、0 μA 息屏自动唤醒及 `@finally` 必发 `TOUCH_UP` | `0;;application/json;;N\r\n` + 定长 JSON `{ok,action,orientation,elapsedMs,start:[px,py],end:[px,py]}`；失败 `-1;;原因\r\n`。 |
| 27/1 Vision OCR | 第一个参数 `1`，然后 `region`、`custom_words`、`minimum_height`、`recognition_level`、`languages`、`auto_correct`、`debug_image_path` | 普通文本响应 `0;;text,,x,,y,,width,,height;;...\r\n`。 |
| 27/2 OCR 语言 | 第一个参数 `2`，然后 `recognition_level` | 普通文本响应，可用语言字符串列表。 |

长度帧必须先读取完整 CRLF 头，再读取 **恰好 N 字节**；后续二进制负载不能按换行切割。任务 31 依赖设备本机 ios-mcp `8090/mcp`；任务 32/34 不依赖该外部服务。详细协议源：`Task.xm:315-490`、`client.py:17-84,484-555`。

## 5. 手机端 Python `iossfp` 客户端（`IOSSFP` / `iossfp`）

导入及连接：

```python
from iossfp.client import iossfp
from iossfp.automation import find_img_all, locate_elements, tap_element

phone = iossfp("127.0.0.1")
png = phone.screenshot()
tree = phone.get_element_tree()
hits = phone.match_templates(["/var/mobile/Library/IOS-SFP/templates/button.png"],
                             region=[0, 0, 750, 1334], threshold=0.9)
phone.disconnect()
```

`iossfp(ip)`：`ip` 必填，可转为字符串的设备地址；连接 TCP 6000。连接错误是 Python `OSError`。实例方法中通常的 `tuple` 返回形态为 `(success:bool, payload:list[str]|dict|str)`：普通 Socket 调用失败时返回 `(False,错误字符串)`；下列 PNG/JSON 长度帧方法则直接返回对象或抛 `RuntimeError`、`ConnectionError`、JSON 解码异常。普通 Socket 方法没有统一超时参数；AX 节点查询方法有独立的 `timeout`（秒）参数，默认 10 秒。

### 5.1 触摸、应用与脚本

| 方法签名 | 用途及每个参数与返回值 |
| --- | --- |
| `touch(type,finger_index,x,y)` | **发送一次触点动作**，按下、移动或抬起；它不是一次完整的点击。`type` 必填触摸事件类型：`1` 按下、`2` 移动、`0` 抬起；`finger_index` 必填触点序号，常用 `1`；`x,y` 必填截图物理像素坐标，发送时乘 10 编码。发送后立即返回 `None`，不读响应。 |
| `touch_with_list(touch_list)` | **一次发送多个触点动作**，可组合点击或轨迹。`touch_list` 必填列表，每项包含 `type`、`finger_index`、`x`、`y`，意义同 `touch`；同一次指令发送多事件并返回 `None`，不读响应。原实现用整数格式化每项的 `x*10,y*10`，传入整数像素最直接。 |
| `perform_gesture(action,*,orientation="auto",finger_index=1,jitter_px=0,timeout=20,**params)` | **C 端原子手势派发（Task 54）**：在 SpringBoard 专用高优先级串行 HID 队列内原子完成 `action="tap"\|"long_press"\|"drag"\|"swipe"`，彻底消除高负载下 Python 多次 Socket 往返导致的拖拽断触；`orientation="auto"` 自动按当前屏幕方向将界面坐标（如横屏 `1334×750`）逆映射为竖屏物理触摸坐标（传 `"raw"` 或 `1..4` 可显式指定）；单次总时长硬上限 `15000ms`，异常路径在 `@finally` 必补 `TOUCH_UP`。返回 `{ok,action,orientation,elapsedMs,start:[px,py],end:[px,py]}`。 |
| `perform_tap(x,y,*,hold_ms=50,orientation="auto",finger_index=1,jitter_px=0,timeout=10)` | **原子点击（Task 54 便捷封装）**：支持按住时长 `hold_ms`（`0..15000`）、自动横屏坐标旋转与随机抖动 `jitter_px`（`0..20`）。 |
| `perform_long_press(x,y,*,duration_ms=600,orientation="auto",finger_index=1,jitter_px=0,timeout=20)` | **原子长按（Task 54 便捷封装）**：按住 `duration_ms`（`0..15000`）后自动抬起。 |
| `perform_drag(x1=None,y1=None,x2=None,y2=None,*,waypoints=None,hold_before_ms=120,duration_ms=420,hold_after_ms=100,steps=12,curve="linear",orientation="auto",finger_index=1,jitter_px=0,timeout=20)` | **原子平滑拖拽（Task 54 便捷封装）**：支持传统两点 `(x1,y1)->(x2,y2)` 或 v32 新增的 **`waypoints`（2..8 个拐点 `[[x,y],...]`，按折线总长匀速插值，适合 L 形提牌避障与曲线拖拽）**；按「按下停留 `hold_before_ms` → `steps`（`2..60`）步插值移动 `duration_ms` → 终点停顿 `hold_after_ms` → 抬起」单次 TCP 往返完成，`curve` 支持 `"linear"` / `"ease_out"`。响应含 `waypointCount`。 |
| `perform_swipe(x1=None,y1=None,x2=None,y2=None,*,waypoints=None,duration_ms=250,steps=12,curve="ease_out",hold_before_ms=0,hold_after_ms=0,orientation="auto",finger_index=1,jitter_px=0,timeout=20)` | **原子滑动（Task 54 便捷封装）**：支持两点或 2..8 个 `waypoints`，默认 `curve="ease_out"` 缓动减速，防页面惯性过冲。 |
| `switch_to_app(bundle_identifier)` | **请求启动指定 App 并切换到前台**；已运行时切到前台。`bundle_identifier` 必填应用 bundle ID 字符串（如 `com.apple.Preferences`）。v31 起任务 11 会校验 `SBSLaunchApplicationWithIdentifier` 返回码：返回 `0` 时回复 `(True,[])`，非 `0` 时返回 `(False,"Launch application failed (status=...)")`；建议仍按需配合 `get_foreground_app()` 确认前台切入完成。 |
| `kill_process(bundle_id)` | **按安装应用的 Bundle ID 结束进程**。例如 `com.apple.Preferences`；通过 FrontBoard 按 Bundle ID 请求退出，并核对 SpringBoard 的运行状态；确认退出或运行态不可读但终止请求已发出返回 `(True,1)`，确认未运行返回 `(True,0)`；失败 `(False,错误字符串)`，非法标识抛 `ValueError`。 |
| `get_installed_apps()` | **列出系统与用户安装应用**；返回 `{apps:[{bundleId,name,type}]}`，通过 `bundleId` 操作应用。失败抛 `RuntimeError`。 |
| `clear_app_data(bundle_id)` | **结束应用并清除其数据容器内容**（保留容器登记元数据），返回 `{bundleId,removedEntries}`；失败抛 `RuntimeError`，非法标识抛 `ValueError`。不清除 App Group 数据。 |
| `get_foreground_process_name()` | **读取前台应用的可执行文件名**；返回字符串；SpringBoard 前台返回 `SpringBoard`，失败抛 `RuntimeError`。应用操作仍使用 Bundle ID。 |
| `show_alert_box(title,content,duration)` | **在手机界面弹出系统提示框**。`title` 标题、`content` 文案（均字符串）、`duration` 显示时长（秒）；返回普通 tuple。 |
| `run_shell_command(command)` | **在手机端调用 `/bin/sh -c` 执行命令**。`command` 必填 Shell 命令字符串。返回普通 tuple；任务 13 目前始终回 `0`，不透出命令 stdout、stderr 或退出码，所以 `(True,[])` 不等于 Shell 命令成功。源：`Task.xm:110-115`。 |
| `prompt_input(title="IOS-SFP",message="",placeholder="",default_value="")` | **弹出带文本框的系统对话框并读取用户输入**。`title` 输入框标题；`message` 提示文本；`placeholder` 占位文本；`default_value` 初始文本。成功 `(True,输入文字)`，失败 `(False,错误字符串)`。 |
| `start_touch_recording()` / `stop_touch_recording()` | **开始记录设备触摸动作 / 结束录制**；均无参数；返回普通 tuple。 |
| `accurate_usleep(microseconds)` | **让设备端任务按微秒计时暂停后再回复**。`microseconds` 必填等待时长，单位微秒；返回普通 tuple。 |
| `play_script(script_absolute_path,*,skip_settings=False)` | **让设备的脚本运行器执行脚本包**，不是启动 App。`script_absolute_path` 必填手机端 `.bdl` 脚本包绝对路径；v32 起支持 `skip_settings=True` 跳过启动前 `ui.json`/`index.html` 设置页直接运行（仍完全受控制面板 Stop 与音量键管控）；返回普通 tuple。 |
| `force_stop_script_play()` | **停止当前由 IOS-SFP 运行的脚本**，不会结束该脚本操控的 App；v32 起对受管 Python 进程组先发 `SIGTERM` 预留最多 `500ms` 供脚本执行 `finally` 清理（退出息屏黑幕、刷盘日志），超时再补 `SIGKILL`；无参数；返回普通 tuple。 |
| `reconnect()` | **重建 TCP 6000 连接并清空残余缓冲与 `_last_frame_id`**；适用于长耗时任务超时后复位连接，无需新建实例；失败抛 `OSError`。 |
| `disconnect()` | **断开本 Python 客户端与手机 TCP 6000 的连接**，不停止设备服务或脚本；无参数；返回 `None`。 |

### 5.2 运行 App、结束 App、网络请求

这三项需要区分 **IOS-SFP 自带方法**、**Python 标准库** 与 **HTTP 控制台**：`switch_to_app()` 是项目自带的启动/切前台入口；源码已有按 Bundle ID 结束进程的 `kill_process(bundle_id)`，以及 `get_installed_apps()`、`clear_app_data(bundle_id)`，也没有 `http_get()` / `http_post()` 之类专用网络方法，也没有通用的设备端网络请求 Socket 任务。`POST /api/run` 运行的是 `.bdl` 脚本，不是 App；`POST /api/stop` 停止的是脚本，不是 App；控制台提供的 HTTP 路由是接收请求的服务端接口，不是供脚本向任意网址发请求的客户端接口。

**读取前台 App**：`get_foreground_app()` 不接收参数；返回 `(True,bundle_id)` 或 `(False,错误字符串)`。设备端查询前台应用并提取 bundle ID；查询不到应用 ID 时回退到 `com.apple.springboard`。不依赖 HTTP 控制台或配对令牌，直接通过 TCP 6000 运行状态子任务读取。源码：`client.py:394-403`、`DeviceInfo.xm:63-72`。

**启动或切换 App**：`switch_to_app(bundle_identifier)` 将应用包标识传给 SpringBoardServices `SBSLaunchApplicationWithIdentifier`。已有进程会被调到前台；未运行时由系统尝试启动。设备任务当前忽略系统函数的返回码，统一写入 `0` 回包，因此 Python 的 `(True,[])` 仅表示任务已被处理，不能作为应用实际在前台的证明；随后调用 `get_foreground_app()` 对比 bundle ID。源码：`client.py:115-126`、`Process.xm:7-21`、`Task.xm:56-61`。

**按 Bundle ID 管理应用**：已安装列表、终止、剪切板线程行为与 `ios-mcp` 对照；`ios-mcp` 只提供数据容器路径查询，没有清数据接口，本项目清数据前必须确认退出。`get_installed_apps()` 枚举系统和用户安装应用，返回应用的 `bundleId`、`name`、`type`。`kill_process(bundle_id)` 通过任务 35 向 `FBSSystemService` 发出 Bundle ID 终止请求，优先通过 `SBApplicationController.runningApplications` 核对运行状态，回退 `allApplications` 与 `isRunning`；确认退出返回 `(True,1)`，状态不可读时仍发送请求并返回 `(True,1)`（仅表示请求已发出）。确认未运行返回 `(True,0)`，已知仍运行至超时、标识不存在或终止请求失败返回 `(False,错误字符串)`。`clear_app_data(bundle_id)` 通过任务 44 定位应用数据容器，先终止并等待进程退出，再删除容器内应用文件，保留容器目录和登记元数据；不清理 App Group 容器。`get_foreground_process_name()` 取前台应用可执行文件名；实际指定应用操作仍使用 Bundle ID。`run_shell_command()` 仍不提供 Shell 命令退出码。

```python
from iossfp.client import iossfp

phone = iossfp("127.0.0.1")
try:
    launch_reply = phone.switch_to_app("com.apple.Preferences")
    print("launch command reply:", launch_reply)
    print("foreground app:", phone.get_foreground_app())
    success, exited = phone.kill_process("com.apple.Preferences")
    print("app exited:", success, exited)
finally:
    phone.disconnect()
```

这里启动和结束应用都使用 `"com.apple.Preferences"` 这一 **Bundle ID**；前台进程名 `Preferences` 只用于展示。手机本地和远程 Python 客户端均通过 TCP 任务操作手机进程。

**网络请求**：手机端 Python 脚本可直接使用 Python 标准库 `urllib.request`。`url` 是目标 HTTP(S) 地址；`data` 是请求体原始 bytes，缺省为 GET，设置后下例显式用 POST；`Content-Type` 指明 JSON；`timeout` 是网络超时秒数；响应的 `status` 是 HTTP 状态码、`read()` 返回原始响应 bytes。该 API 与 IOS-SFP TCP 6000 无关：

```python
import json
from urllib.request import Request, urlopen

request = Request(
    "https://example.com/api/events",
    data=json.dumps({"event": "task_complete", "count": 1}).encode("utf-8"),
    headers={"Content-Type": "application/json"},
    method="POST",
)
with urlopen(request, timeout=10) as response:
    print(response.status, response.read().decode("utf-8"))
```

若从电脑通过控制台读取设备状态，请求的是已有的 `GET /api/status?token=...`；这与脚本向外部服务发送网络请求是两个方向。

### 5.3 截图、图色与原生找图

- `screenshot(timeout=15,*,region=None)`：**截取当前设备屏幕或指定矩形区域**，返回原始 **PNG bytes**。v32 起横屏（`ori=2/3/4`）改用 Accelerate `vImageRotate90_ARGB8888` 零插值 90° 像素转置，彻底消除旧版 CoreGraphics 重绘发虚，与零拷贝 `match_templates` 像素 100% 锐度对齐。`region` 可选 `(x,y,width,height)` 物理像素（非负整数、`width>0, height>0`），省略时发 `30\r\n` 返回整屏；传入时发 `30<x>;;<y>;;<width>;;<height>\r\n` 在手机原生层方向校正后直接裁剪并仅编码该区域 PNG。区域非法抛 `ValueError`（不发包），头格式/类型/长度或设备越界报错抛 `RuntimeError`，连接提前关闭抛 `ConnectionError`，超时关闭连接并抛 `TimeoutError`。源：`client.py:122-170`、`Task.xm:TASK_SCREENSHOT`、`Screen.xm`。
- `crop_image(image, region, *, format="jpeg", quality=80)`（静态方法）：**在 Python 进程内对已有 PNG/JPEG 字节或图片文件按 `(x,y,width,height)` 裁剪并重编码**（`format`: `"jpeg"`/`"jpg"`/`"png"`，`quality`: `1..100`），返回编码后的 `bytes`；不发起 Socket 请求。源：`client.py:210-252`。
- `pick_color(x,y)`：**读取截图指定像素的 RGB 颜色**。`x,y` 必填截图物理像素坐标；返回 `(True,{"red":str,"green":str,"blue":str})` 或 `(False,错误字符串)`。
- `search_color(region,red_min,red_max,green_min,green_max,blue_min,blue_max,pixel_to_skip=0)`：**在指定矩形中寻找首个符合 RGB 三通道范围的像素**。`region` 必填 `(x,y,width,height)` 物理像素；`red_min/red_max`、`green_min/green_max`、`blue_min/blue_max` 分别为 R/G/B 的最小和最大通道值（0..255）；`pixel_to_skip` 为每次取样跳过的像素数，默认 0（逐像素）。找到时 `(True,{"x":str,"y":str,"red":str,"green":str,"blue":str})`；设备错误 `(False,str)`。`region` 不是四项时报 `RuntimeError`。源：`client.py:233-276`。
- `image_match(template_path,acceptable_value=0.8,max_try_times=2,scaleRation=0.8)`：**在当前屏幕中定位一张模板并返回它的矩形**；旧任务 21。`template_path` 必填设备上单张模板路径；`acceptable_value` 通过阈值；`max_try_times` 最大尺度尝试次数；`scaleRation` 每轮模板缩放倍率（拼写是源码原名）。成功 `(True,{x:str,y:str,width:str,height:str})`；失败 `(False,str)`。与任务 33 的分数、ROI、掩模能力不同。源：`client.py:202-218`。
- `analyze_color_regions(*,mode=None,region=None,items=None,frame_id=None,capture_slot=None,orientation_mode="auto",include_frame_diff=None,screenshot=None,timeout=15,**params)`：**原生 OpenCV 颜色区域 / 边框 / 圆环 / 多点 / 局部变化分析（Task 53）**，与 `match_templates` 及 `paddle_ocr` 共享 `ZXSharedFrameStore` mmap 双槽帧缓存（v32 升级为延迟按需局部 ROI 旋转 + O(1) 零旋转点查，省去全屏 4MB 旋转与多余拷贝）。支持单次 `items` 1..16 项批查，并在 `blobs`/`v_edges`/`ring`/`grid_stats`/`points` 全面支持通用 **`hsvRanges`**（1..4 段并集，自动支持 `hMin > hMax` 跨 0° 红色/粉色区间，`S/V` 范围 `0..1`）：
  - `mode="points"`：批量读取/比对 1..256 个坐标点的 RGB/HSV（`points=[{"x", "y", "rgb"?:[r,g,b], "tol"?:int, "hsvRanges"?:[...]}]`, `hsvRanges`）；
  - `mode="multi_color"`：多点相对偏移找色（`firstRgb=[r,g,b]`, `offsets=[{"dx","dy","rgb","tol"?}]`, `region`, `tol`, `step`, `maxResults`）；
  - `mode="blobs"`：颜色掩码连通域查找（支持 `rgbMin`/`rgbMax`/`maxSat`/`maxBlueExcess`/`hsvRanges`，v32 新增暗角局部自适应对比度 **`adaptiveContrast`** `{enabled, radiusPx=88, minVal=115, maxSat=18, maxBlueExcess=14, minLocalJump=26.0}` 与排除矩形 **`excludeRects`** `[[x,y,w,h],...]`，以及 `minWidth`/`maxWidth`/`minHeight`/`maxHeight`/`minFillRatio`/`minHaloJump`/`maxOuterRatio`/`maxResults`）；
  - `mode="v_edges"`：亮边框竖线聚类与配对（支持 `rgbMin`/`rgbMax`、v32 补齐 `maxSat`/`maxBlueExcess`/`hsvRanges`、`minColRatio`/`pairMinWidth`/`pairMaxWidth`/`allowSingleEdgeOffset`/`maxResults`，返回 `matches` 与原始 `edges`）；
  - `mode="ring"`：圆形发光外环 + 深色内圈检测（支持 `hsvRanges` 及 `radiusMin`/`radiusMax`/`rgbMin`/`maxSat`/`minAngles`/`bezelRadius`/`maxBezelMean`/`minInnerSat`/`maxResults`）；
  - `mode="grid_stats"`：固定卡槽/网格批量均值、饱和度与边框占比统计（支持 `hsvRanges` 及 `boxes`/`borderOnly`/`borderThickness`/`rgbMin`/`rgbMax`/`maxSat`）；
  - `mode="region_diff"`：对比当前帧与上一帧或指定 `compareFrameId` 在 `region` 内的灰度变化占比（`pixelThreshold=12`, `stableThreshold=0.01`，v32 新增可选 `binaryThresh` `0..255` 先二值化再比差以免疫半透明动态背景，返回 `{hasComparison, comparedFrameId, meanAbsDiff, changedRatio, changedPixels, totalPixels, stable}`）。
- `pick_colors_batch(points,*,tol=None,frame_id=None,capture_slot=None,orientation_mode="auto",timeout=10)`：`analyze_color_regions(mode="points", ...)` 便捷封装，一次往返批量取色或比色。
- `find_multi_color(first_rgb,offsets=None,*,region=None,tol=15,step=1,max_results=5,frame_id=None,capture_slot=None,orientation_mode="auto",timeout=15)`：`analyze_color_regions(mode="multi_color", ...)` 便捷封装。
- `region_diff(region=None,*,compare_frame_id=None,pixel_threshold=12,stable_threshold=0.01,binary_thresh=None,frame_id=None,capture_slot=None,orientation_mode="auto",timeout=10)`：`analyze_color_regions(mode="region_diff", ...)` 便捷封装，3ms 内检测进度条变化或页面是否停稳。
- `wait_region_change(region=None,*,interval_ms=300,timeout_ms=12000,pixel_threshold=24,changed_ratio_threshold=0.03,binary_thresh=None,orientation_mode="auto",timeout=None)`：**v32 新增端侧轻量静默等待（Task 53）**。在手机端按 `interval_ms`（`50..5000`）节拍检测 `region` 变化（睡眠期间不持有 worker 锁，客户端断连立即中止，支持 `binary_thresh` 抗半透明动态背景），变化达到 `changed_ratio_threshold` 或达到 `timeout_ms`（`100..60000`）即返回 `{ok, mode, changed, elapsedMs, checks, changedRatio, meanAbsDiff?, frameId, orientation, width, height}`，等待期间 Python 进程 0% 轮询开销且返回的 `frameId` 可直接零拷贝复用。
- `match_templates(templates=None,*,masks=None,region=None,threshold=0.85,max_results=30,min_scale=1,max_scale=1,steps=1,gray=False,preprocess=None,binary_thresh=None,frame_id=None,capture_slot=None,engine=None,items=None,orientation_mode=None,lazy_convert=None,include_frame_diff=None,diff_region=None,timeout=25)`：**在手机端做多模板、多倍率、可掩模找图**（默认通过常驻 `arm64` 进程 `iossfp-ocr-worker` + `mmap` 共享内存零拷贝 `"ZXTS"` 走 OpenCV 引擎，保留 `engine="legacy_ssd"` 回退）。v32 新增顶层与单 item 级 **`preprocess="binary_bright"` + `binary_thresh`（默认 `155`，`0` 为 Otsu）**，对模板与搜索 ROI 同步亮度二值化后再匹配（抗半透明动态背景上的亮字按钮/数字，缓存 key 自动隔离）。支持两种查询形态：1）传统 `templates`（1..12 项设备端 PNG 绝对路径）+ 可选等长 `masks` + 共享 `region/threshold/gray`；2）批查 `items`（1..32 项字典 `{template,mask?,region?,threshold?,max_results?,min_scale?,max_scale?,steps?,gray?,preprocess?,binary_thresh?}`，一次 Socket 往返按各自区域与阈值独立匹配并在响应里额外返回 `results:[{index,matches,count},...]`）。`frame_id` 可复用 worker 内存中已缓存的底图（`cur`/`prev` 双槽位，0 截屏 0 传图；失效返回 `FRAME_EXPIRED`）；`capture_slot` 可传 `"cur"`（抓新帧并轮转旧帧到 `prev`）或 `"prev"`（复用上一帧）；`touch()`/`touch_with_list()`/`switch_to_app()`/`kill_process()` 会自动清空客户端记录的 `self._last_frame_id`。Batch B（v25/sfp30）及 v32 延迟旋转优化：`orientation_mode`（`"auto"`/`"portrait_fast"`/`"raw"`）、`lazy_convert`、`include_frame_diff`、`diff_region`。OpenCV 引擎内置 128 项 LRU 模板缓存（`stat` 校验 `mtime`/`size` 自动热更）、大 ROI（>260×260 且模板 ≥24×24）1/2 灰度金字塔粗搜 + 1x 精搜、彩色模式均值色差守卫（`max(|ΔB|,|ΔG|,|ΔR|) <= 35` 防灰/彩按钮误判），无透明像素走 `TM_CCOEFF_NORMED`，含透明像素或外部 `mask` 走 `TM_CCORR_NORMED` 掩模匹配。`gray=True` 按 BT.601（`0.299R + 0.587G + 0.114B`）单通道灰度匹配。返回 `{matches,count,width,height,gray,frameId,engine,orientation?,frameDiff?,captureMs?,workerMs?,results?}`。源：`client.py`、`MaskedTemplateMatch.mm`、`ocrworker/TemplateMatchCV.mm`、`ocrworker/ZXSharedFrameStore.mm`。

### 5.4 AX 与 OCR

- `get_ui_elements(timeout=10)`：**从设备本机 ios-mcp 取得平面无障碍元素快照**；`timeout` 为整次请求的最大等待秒数，必须是大于零的有限数字，默认 10。请求任务 31，返回 ios-mcp 平面响应字典（包含 `elements` 数组）；任务失败或服务不存在时抛 `RuntimeError`。`find_elements(*,text=None,type=None,clickable=None,snapshot=None,timeout=10)` **从任务 31 的平面快照中筛选元素**；`text` 是精确匹配文字、`type` 是精确匹配元素类型、`clickable` 是精确匹配布尔状态，省略 (`None`) 表示不筛；`snapshot` 可传已取得的平面字典或数组，默认重新抓取并使用 `timeout`。若传入 `snapshot`，该参数不参与已有数据的本地筛选。任务 31 与任务 32 是两种不同来源。源：`client.py:494-511,576-581`、`ax.py:43-51`。
- `get_element_tree(timeout=None,budget_ms=3000,mode="legacy",attr_scope="numeric",probe_counts=False,compact_attrs=False,max_attempts=None,filter=None,build_geometry_tree=False)`：**读取当前前台 App 的 AX 树和候选元素集合**；`timeout` 为整次请求最大等待秒数，缺省为 `max(10, budget_ms/1000 + 5)`；`budget_ms` 为 100..30000 整数；`mode` 为 `"legacy"` 或 `"visible2095"`；`attr_scope` 为 `"numeric"`（仅数字属性，默认）、`"string"`（仅字符串属性）或 `"both"`（两者都读）；`probe_counts` 为布尔值，默认 `False`（跳过额外 `3015`/`2095` 统计查询）。v25/v31 扩展参数：`compact_attrs`（布尔值，默认 `False`，跳过 `windowContextId`/`displayId`）、`max_attempts`（`1..4` 整数）、`filter`（流式匹配过滤字典）、`build_geometry_tree`（布尔值，默认 `False`，为 `True` 时在设备端按控件 `frame` 几何包含关系重建虚拟嵌套层级并在响应中标记 `geometryTree: true`，不增加额外 AX IPC）。响应现固定附带 `orientation`（当前屏幕方向 `1..4`），横屏下无需二次查询。请求任务 32，返回 `{pid,mode,orientation,geometryTree?,attrScope,probeCounts,count,candidateCount,sourceCounts,budgetMs,elapsedMs,mainQueueWaitMs,filterMatched?,limitReached,root}` 字典；缺少 `root`、头错误或底层失败抛 `RuntimeError`。`find_tree_elements(*,identifier=None,label=None,value=None,role=None,tree=None,timeout=None,budget_ms=3000,mode="legacy",attr_scope="numeric",probe_counts=False,compact_attrs=False,max_attempts=None,filter=None)` **按 AX 属性遍历并筛选树节点**；四个筛选项分别对 AX 节点同名字段精确相等（`label` 支持 `re:` 正则前缀），`None` 不筛，`tree` 默认新抓树并透传采集参数；传入已有 `tree` 则直接筛选且不发请求。源：`client.py:1395-1520`。
- `get_element_at_point(x,y,timeout=None,*,coord_unit="logical",budget_ms=3000,attr_scope="numeric",allow_system_wide=True,fallback_tree=False)`：**命中给定屏幕位置下的 AX 元素**，只查询、不点击。`x,y` 默认 AX **逻辑点**（传 `coord_unit="physical"` 时由设备端按 `screenScale` 折算）；`budget_ms` 控制原生总预算（`500..15000` ms，默认 `3000`）；`attr_scope` 控制命中后属性来源（`"numeric"` 默认 / `"string"` / `"both"`）；`allow_system_wide` 控制应用直连重试失败后是否允许 `SystemWide` 无参数直连兜底；`fallback_tree=True` 时原生报错再回退到元素树几何命中。返回 `{pid,hitPid,x,y,element,diagnostics}` 字典，底层失败抛 `RuntimeError`。源：`client.py:764-834`。

三种 AX 设备查询共用超时语义：`timeout` 必须为有限正数（单位秒），无效值抛 `ValueError` 且不发送请求；在发送/读取响应头和完整 JSON 数据的整次过程中共用同一截止时间。超时抛 `TimeoutError` 并关闭当前 TCP 连接；下一次查询需新建 `iossfp("127.0.0.1")` 实例，避免旧设备响应被误认为下一次查询结果。服务端 AX 树内部另有 3 秒单次遍历预算、最多 4 次采集尝试及单条 AX 消息 0.5 秒超时；客户端 `timeout` 限制的是等待设备完整响应的总时长。
- `paddle_ocr(region=(0,0,0,0),*,min_confidence=0.3,screenshot=None,frame_id=None,capture_slot=None,orientation_mode=None,max_line_width=None,skip_oversized_lines=False,rec_only=False,rec_trim_mode=None,rec_bright_thresh=None,rec_trim_pad=None,rec_min_fg_ratio=None,rec_fallback_to_det=False,rec_fallback_confidence=None,min_rec_width=None,max_det_side=None,max_det_upscale=None,skip_if_blank=False,blank_std_thresh=None,binary_cache_group=None,binary_cache_thresh=None,binary_cache_max_hamming_ratio=None,binary_cache_min_confidence=None,binary_cache_capacity=None,binary_cache_ttl_ms=None,timeout=35)`：**通过 TCP 6000 任务 49 直接调用手机端 PaddleOCR worker 识别文字及坐标**。省略 `screenshot` 时默认走 `ZXSharedFrameStore` mmap 零拷贝通道并直接返回 `frameId` 与 `orientation`，可与 `match_templates`、`analyze_color_regions` 100% 共享同帧；传入 `frame_id` 或 `capture_slot="cur"|"prev"` 可零截屏复用已有帧（过期报 `FRAME_EXPIRED`）；`max_line_width`（`320..4096`，默认 `2048`）控制识别行归一化最大宽度，超宽行自动等比缩放继续识别（并标记 `clamped: true`），`skip_oversized_lines=True` 时对超过 2 倍上限的退化超宽框直接跳过。**v32 极速推理升级**：
  - **DBNet 防盲放大 + 32 步长等比 letterbox 补边**：`max_det_side`（`128..960`，默认 `960`）+ `max_det_upscale`（默认 `2.0`，设 `0` 恢复无上限），避免 `155×50` 等小 ROI 被盲放大 50 倍或纵横比拉伸；
  - **空白短路（opt-in）**：`skip_if_blank=True` + `blank_std_thresh=8.0` 在进 DBNet 前按灰度标准差短路返回 `skippedBlank: true`；
  - **单行直识（opt-in，默认关闭）**：`rec_only=True` 跳过 DBNet，先用二值掩码（`rec_trim_mode="bright_binary"|"adaptive_binary"|"none"`, `rec_bright_thresh=140`, `rec_trim_pad=4`, `rec_min_fg_ratio=0.008`）按行高比例留白定位紧致框并**切取原图 BGR 像素**直喂 `rec`（严禁把二值像素直接喂入神经网络）；支持 `rec_fallback_to_det=True` + `rec_fallback_confidence=0.75` 低置信自动回退 `det+rec`；`min_rec_width`（`96..320`，向上对齐 `32` 的倍数，默认 `320` 保障 1~2 字短词精度，固定 4+ 字栏位可显式降到 `160` 提速）；
  - **二值化文字指纹自学习 LRU 缓存（opt-in）**：指定 `binary_cache_group`（如 `"lingbao_text"`）后，对前景文字紧致掩码提取 `64×16` 1024-bit 指纹并按汉明距离（`binary_cache_max_hamming_ratio=0.025`）+ 宽高比/前景占比粗筛匹配，命中时 `< 1ms` 零神经网络直出并返回 `cacheHit: true`、`cacheHammingRatio`；未命中识别高置信（`>= binary_cache_min_confidence=0.85`）自动写入 LRU（`binary_cache_capacity=96`，支持 `binary_cache_ttl_ms`）；
  - **双核防抢占与 Pool 延迟释放**：2 核/≤2.6GB 机型默认 `num_threads=1`、`nice=10 / QOS_CLASS_UTILITY`（4+ 核默认 `2` 线程），`rec` 内存池仅在空闲 3 秒、`trim_worker_memory` 或高内存水位（>75%）时释放。
  成功返回 `{"ok":True,"frameId":int,"orientation":int,"elapsedMs":float,"texts":[{"text":str,"x":int,"y":int,"width":int,"height":int,"confidence":float,"clamped"?:True},...],"skippedBlank"?:True,"cacheHit"?:True,"cacheHammingRatio"?:float,"engine":"paddleocr","provider":"ncnn-cpu-fp16","worker_pid":int}`。
- `ocr(region,custom_words=[],minimum_height="",recognition_level=0,languages=[],auto_correct=0,debug_image_path="",engine="vision",min_confidence=0.3,screenshot=None,frame_id=None,capture_slot=None,orientation_mode=None,max_line_width=None,timeout=35)`：**从当前屏幕区域识别文字及位置**。`engine="paddleocr"` 时完整透传 `frame_id`/`capture_slot`/`orientation_mode`/`max_line_width` 给 `paddle_ocr()`；`engine="vision"` 保持原任务 27 协议不变。
- `get_supported_ocr_languages(recognition_level)`：**查询 iOS Vision 当前识别模式支持的语言列表**。`recognition_level` 必填 0 准确/1 快速，用于查询该模式的可用语言；返回普通 `(bool,list[str]|str)`。源：`client.py:464-482`。

手机端 PaddleOCR 与 AX 参数化调用示例：

```python
from iossfp.client import iossfp
from iossfp.automation import tap_element

phone = iossfp("127.0.0.1")
try:
    # 1) 直接调用手机端 PaddleOCR（TCP 6000 任务 49，无需 8080 控制台）
    ocr_res = phone.paddle_ocr((0, 0, 0, 0), min_confidence=0.4)
    for item in ocr_res["texts"]:
        print(item["text"], item["x"], item["y"], item["width"], item["height"], item["confidence"])

    # 2) 对设备端已有 PNG 文件执行局部区域 PaddleOCR
    roi_res = phone.paddle_ocr((40, 200, 670, 300), min_confidence=0.5,
                               screenshot="/var/mobile/Library/IOS-SFP/templates/page.png")

    # 3) 兼容旧 ocr() 返回形态切换 PaddleOCR
    ok, texts = phone.ocr((0, 0, 0, 0), engine="paddleocr", min_confidence=0.4)

    # 4) AX 树参数化抓取（numeric 最快；需要字符串属性或双源计数时再切 both / probe_counts=True）
    tree = phone.get_element_tree(mode="legacy", budget_ms=3000, attr_scope="numeric", probe_counts=False)
    tap_element(phone, label="确认", mode="visible2095", budget_ms=5000, attr_scope="numeric", probe_counts=False)
finally:
    phone.disconnect()
```

任务 49（`TASK_PADDLE_OCR`）常见错误前缀：`OCR_BUSY`（worker 正在处理上一请求）、`OCR_WORKER_MISSING`（`iossfp-ocr-worker` 未安装或无执行权限）、`OCR_ROI_INVALID`（区域超出截图边界）、`OCR_CONFIDENCE_INVALID`（置信度不在 `0..1`）、`OCR_SEND_*` / `OCR_RECV_*` / `OCR_RESPONSE_INVALID`（worker IPC 超时或返回异常）。

### 5.5 文字输入、剪贴板、物理按键与设备信息

| 方法签名 | 用途、参数与返回值 |
| --- | --- |
| `input_text(text)` | **免注入整串输入 Unicode 文本（推荐，Task 47）**：`text` 必填 `str`（支持中文、英文、数字、Emoji、标点与换行）。底层优先使用 `IOHIDEventCreateUnicodeEvent`（UTF-16LE）向系统 HID 队列投递原生文本事件，**无需向目标 App 注入任何 Dylib**（Choicy 屏蔽 App、WebView、Unity/Cocos 游戏、系统密码/授权弹窗均可直接生效）；仅在 HID 符号不可用时自动回退 `appdelegate` 分布式通知。返回 `(True, [])` 或 `(False, error)`；非 `str` 抛 `TypeError`。 |
| `type_text(text, delay_ms=50)` | **逐字模拟输入并控制按键间隔**：`text` 必填 `str`，`delay_ms` 为非负有限毫秒数（默认 50）。遇到 `\n` / `\r\n` 时发送硬件回车 `TASK_PRESS_KEY("enter", 50)`，其余字符逐个发 `KEYBOARD_INSERT_TEXT`。任意字符失败立即返回 `(False, error)`，全部完成返回 `(True, "")`。 |
| `insert_text(text)` | **向当前聚焦输入框逐字发送 `appdelegate` 插入指令**；`\b` 表示退格删除。逐字符忽略单次失败回包并固定返回 `(True, "")`，建议新脚本改用 `input_text()`。 |
| `press_key(key)` | **发送硬件级 HID 键盘功能键（Task 48，固定按住 50ms）**：`key` 不区分大小写，支持 `"enter"`、`"return"`、`"tab"`、`"delete"`、`"del"`、`"backspace"`、`"space"`、`"up"`、`"down"`、`"left"`、`"right"`；不支持的键名抛 `ValueError`；返回普通 tuple。 |
| `press_home(duration=100)` / `press_power(duration=100)` / `press_volume_up(duration=100)` / `press_volume_down(duration=100)` / `press_mute(duration=100)` | **发送硬件级 Consumer Page (`0x0C`) 物理按键（Task 48）**：`duration` 为按住毫秒数，范围 `1..5000`（越界抛 `ValueError`）。底层对应 HID Usage：`home=64`、`power=48`、`volume_up=233`、`volume_down=234`、`mute=226`。返回 `(True, [])` 或 `(False, error)`。 |
| `get_text_from_clipboard()` | **读取系统剪贴板文本（Task 43）**：无参数；成功 `(True, str)`，失败 `(False, error)`。定长 JSON 回包完整保留空文本、多行换行及 `;;`。 |
| `set_clipboard_text(text)` | **写入系统剪贴板文本（Task 46）**：`text` 必须为 `str`（允许空串），UTF-8 Base64 发送；返回普通 tuple。 |
| `paste_from_clipboard()` | **将剪贴板内容粘贴至当前输入框**：无参数（发送 `KEYBOARD_PASTE_FROM_CLIPBOARD = 5`）；返回普通 tuple。注意：需目标输入框已聚焦。 |
| `show_keyboard()` / `hide_keyboard()` / `move_cursor(offset)` | **弹出/收起软键盘，或按相对字符位移 `offset`（负左正右）移动光标**；返回普通 tuple。 |
| `show_toast(toast_type,content,duration,position=0,fontSize=0)` | **显示短暂悬浮提示**：`toast_type`（`toasttypes.py`：0 隐藏、1 错误、2 警告、3 消息、4 成功）、`content` 文字、`duration` 秒数、`position`（0 顶/1 底/2 左/3 右）、`fontSize`（0 默认）。返回普通 tuple。 |
| `get_screen_size()` | **查询设备截图物理宽高**：无参数；成功 `(True, {"width": str, "height": str})`。 |
| `get_screen_orientation()` | **查询屏幕方向编号**：无参数；成功 `(True, str)`（1 竖屏、2 倒置、3 右横屏、4 左横屏）。 |
| `get_screen_scale()` | **读取逻辑点到物理像素倍率**：无参数；成功 `(True, str)`（如 `"3.0"`）。 |
| `get_foreground_app()` | **读取当前前台 App Bundle ID**：无参数；成功 `(True, "com.apple.Preferences")`，桌面或未知时返回 `"com.apple.springboard"`。 |
| `get_device_info()` | **读取设备基础信息**：无参数；成功 `(True, {"name", "system_name", "system_version", "model", "identifier_for_vendor"})`。 |
| `get_battery_info()` | **读取电池与充电状态**：无参数；成功 `(True, {"battery_state", "battery_level", "battery_state_string"})`（0 未知、1 未插电、2 充电、3 已满）。 |

---

### 5.6 设备控制中枢（Task 51：URL、息屏挂机、无密码解锁、亮度/音量、网络/VPN、系统弹窗、电池防鼓包与健康遥测、安全自愈重启）

所有设备控制方法均通过 TCP 6000 任务 **51（`TASK_DEVICE_CONTROL`）** 入口执行（屏幕/网络/VPN/弹窗在 SpringBoard 进程内执行，电池 SMC/健康/遥测/安全重启转发给 `iossfp-runner` 后台执行），采用统一返回约定：
- **成功**：返回 `(True, result_dict)`（极少数便捷方法如 `get_brightness()`、`list_vpns()` 会直接提取值返回 `(True, float)` / `(True, list)`，下表已逐项标明）；
- **底层失败或动作不支持**：返回 `(False, error_str)`；
- **调用方参数类型/范围非法**：直接抛 `ValueError` 或 `TypeError`（不发送网络包）。

#### 1) URL / URL Scheme 打开

| 方法签名 | 参数与返回值 | 说明与底层路径 |
| --- | --- | --- |
| `open_url(url)` | `url` 必填非空字符串。<br>成功：`(True, {"ok": True, "url": str, "method": "UIApplication" \| "LSApplicationWorkspace"})` | 优先通过 `UIApplication openURL:options:completionHandler:` 打开，失败自动回退 `LSApplicationWorkspace openSensitiveURL:withOptions:`。支持 `https://`、`App-Prefs:root=...` 及任意第三方 App URL Scheme（如 `weixin://`、`snssdk1128://`）。 |

#### 2) 24h 息屏挂机（Blackout）、锁屏检测与无密码锁屏直解

| 方法签名 | 参数与返回值 | 说明与注意事项 |
| --- | --- | --- |
| `get_screen_state()` | 无参数。<br>成功：`(True, {"ok": True, "locked": bool, "passcode_locked": bool, "lock_screen_visible": bool, "screen_on": bool, "dimmed": bool, "brightness": float, "blackout": bool})` | 聚合查询 `SBLockScreenManager`、`SBLockStateAggregator`（`lockState & 2` 判定 `passcode_locked`）、`SBBacklightController`、`BKSDisplayBrightness` 与当前 Blackout 状态。 |
| `set_blackout(enabled, wake_on_touch=True)` | `enabled` 必填 `bool`；`wake_on_touch` 可选 `bool`（默认 `True`）。<br>成功：返回最新屏幕状态字典（同 `get_screen_state()`，含 `"blackout"`、`"backlight_microamps"`、`"panel_lit"`、`"blackout_method"`、`"wake_on_touch"`）。 | **24 小时硬件级 0 μA 省电防烧屏挂机模式**：`enabled=True` 时先保存当前亮度与 `DisplayBrightnessAuto` 状态，关闭自动亮度、将 `DisplayBrightnessFactor=0` 且背光置 `0.0`，并通过 `iossfp-runner` / `iossfpb` 调用 `IOMobileFramebufferRequestPowerChange(fb, 0)` 直接断电关闭面板背光（实测 `backlight_microamps = 0`）并调用 `preventIdleSleep` 阻止息屏锁屏；挂机期间截屏、OpenCV 找图、PaddleOCR、AX 树全速保持 `0 μA` 纯黑运行。`wake_on_touch=True` 时，注入触摸/文字前短暂唤醒面板 250ms（保持最低背光不刺眼）并在抬手 0.45s 后自动重新断电回 `0 μA`，确保触控 100% 命中。`enabled=False` 或守护进程退出/用户态重启均自动恢复面板供电、原自动亮度开关与亮度。<br>**物理紧急恢复**：手机端随时按 **`音量+ → 音量- → 音量+`**（1.5 秒内）或 **连按 3 次 `Home`** 即可硬件级强制退出 Blackout 并亮屏！ |
| `unlock_screen()` | 无参数。<br>成功：`(True, {"ok": True, "unlocked": True, "passcode_locked": False, "before_state": dict, "after_state": dict})`<br>密码锁设备：`(False, "Device is passcode locked; passwordless unlock cannot bypass passcode")` | **无密码锁屏直接解锁**：退出 Blackout 并亮屏，调用 `SBLockScreenManager unlockUIFromSource:0 withOptions:` + `SBCoverSheetPresentationManager setCoverSheetPresented:NO`（最多重试 3 次，第 2 次补发 Home 键）。检测到设置了锁屏密码时立即返回失败，不会盲试误触锁定。 |
| `wake_screen(go_home=False, unlock=True)` | `go_home` 可选 `bool`（默认 `False`）；`unlock` 可选 `bool`（默认 `True`）。<br>成功：`(True, {"ok": True, "unlocked": bool, "passcode_locked": bool, "before_state": dict, "after_state": dict})` | 唤醒背光（若处于 Blackout 则同步退出）。当 `unlock=True` 且无锁屏密码时自动执行无密码直解；当 `go_home=True` 且当前不在主屏时先发 HID Home 键，失败或仍未切回主屏时自动回退 `UIApplication _simulateHomeButtonPressWithCompletion:`。 |

#### 3) 屏幕亮度、媒体音量与静音控制

| 方法签名 | 参数与返回值 | 说明与约束 |
| --- | --- | --- |
| `get_brightness()` | 无参数。<br>成功：`(True, float)`（`0.0..1.0`） | 优先 `BackBoardServices` `BKSDisplayBrightnessGetCurrent()`，回退 `UIScreen.mainScreen.brightness`。 |
| `set_brightness(level)` | `level` 必填 `0.0..1.0` 有限数字。<br>成功：`(True, {"ok": True, "brightness": float})` | 若当前处于 Blackout 且 `level > 0`，会自动先退出 Blackout 再设置亮度。 |
| `get_volume()` | 无参数。<br>成功：`(True, {"ok": True, "volume": float, "muted": bool})` | 读取 `AVSystemController` `"Audio/Video"` 媒体音量与 `SBRingerControl isRingerMuted`。 |
| `set_volume(level)` | `level` 必填 `0.0..1.0` 有限数字。<br>成功：`(True, {"ok": True, "volume": float})` | 直接设置 `"Audio/Video"` 媒体音量（适合广告刷视频静音挂机）。 |
| `set_mute(muted=True)` | `muted` 可选 `bool`（默认 `True`）。<br>成功：`(True, {"ok": True, "muted": bool, "ringer_updated": bool, "volume": float})` | 切换 `SBRingerControl` 静音状态；当 `muted=True` 时同步将媒体音量归 `0.0`。 |

#### 4) 网络开关与一键飞行换 IP

| 方法签名 | 参数与返回值 | 说明与注意事项 |
| --- | --- | --- |
| `get_network_state()` | 无参数。<br>成功：`(True, {"ok": True, "airplane"?: bool, "wifi"?: bool, "cellular"?: bool})` | 分别查询 `SBAirplaneModeController` / `RadiosPreferences`、`SBWiFiManager` / `MobileWiFi`、`CoreTelephony` 蜂窝开关（个别私有框架在某 iOS 小版本缺失时省略对应键）。 |
| `set_network(*, airplane=None, wifi=None, cellular=None)` | 至少传一个 `bool` 关键字参数。<br>成功：`(True, {"ok": True, "applied": {"airplane"?: bool, ...}, "airplane"?: bool, "wifi"?: bool, "cellular"?: bool})` | 一次请求可同时调整飞行模式、Wi-Fi 与蜂窝数据开关；任意单项设置失败返回 `(False, error)`。 |
| `set_airplane_mode(enabled)` / `set_wifi(enabled)` / `set_cellular(enabled)` | `enabled` 必填 `bool`。返回同 `set_network(...)`。 | `set_network` 的单项便捷封装。 |
| `cycle_airplane_mode(wait_s=3.0)` | `wait_s` 可选 `0.0..60.0` 秒（默认 `3.0`）。返回关闭飞行模式时的 `set_network` 结果。 | 专为**蜂窝流量手机切换公网 IP** 打造：开启飞行模式 → 等待 `wait_s` 秒 → 关闭飞行模式。<br>**远程调试注意**：若脚本运行在 PC 上并通过 Wi-Fi 局域网连接手机，关闭 Wi-Fi 或开启飞行模式会断开当前 TCP 6000 连接；在手机本地（`127.0.0.1`）运行脚本则不受任何影响。 |

#### 5) 系统 VPN 开关与配置切换

| 方法签名 | 参数与返回值 | 说明与注意事项 |
| --- | --- | --- |
| `get_vpn_state()` | 无参数。<br>成功：`(True, {"ok": True, "connected": bool, "active_name": str, "active_service_id": str, "status_text": str, "vpns": [{"name": str, "service_id": str, "grade": int, "connected": bool, "status_text": str}, ...]})` | 加载 `/System/Library/PreferenceBundles/VPNPreferences.bundle` 通过 `VPNConnectionStore` 枚举手机「设置 → VPN」全部配置（覆盖系统原生 IPSec/IKEv2 及小火箭/Quantumult X/WireGuard 等 Personal VPN 扩展）。 |
| `list_vpns()` | 无参数。<br>成功：`(True, list[dict])`（即上述 `vpns` 数组）。 | 便于脚本直接枚举并匹配目标 VPN 名称或 `service_id`。 |
| `set_vpn(enabled, name=None)` | `enabled` 必填 `bool`；`name` 可选非空字符串（支持按显示名称或 `service_id` 精确匹配，名称支持大小写不敏感回退）。<br>成功：`(True, {"ok": True, "enabled": bool, "name": str, "service_id": str, "connected": bool, "status_text": str})` | 传 `name` 且 `enabled=True` 时先调用 `setActiveVPNID:withGrade:` 设为激活配置再执行 `connect`；不传 `name` 则操作当前激活 VPN。注意 `connect`/`disconnect` 为异步建链，调用后返回的 `connected` 可能是过渡态，建议间隔 1–2 秒轮询 `get_vpn_state()` 确认已连接。若设备挂着云控上报服务器，请确保在代理工具里给服务端 IP 配置直连规则。 |

#### 6) SpringBoard 系统级弹窗按需检测与清理

| 方法签名 | 参数与返回值 | 说明与设计边界 |
| --- | --- | --- |
| `get_system_alert()` | 无参数。<br>无弹窗：`(True, {"ok": True, "present": False, "title": "", "message": "", "buttons": []})`<br>有弹窗：`(True, {"ok": True, "present": True, "title": str, "message": str, "buttons": list[str], "item_class": str})` | 检查 SpringBoard 的 `SBAlertItemsController.visibleAlertItem` 及顶层 `UIAlertController`（覆盖低电量 20%/10%、iOS 更新提醒、无法连接 iTunes Store、信任电脑、定位/通知/跟踪等系统权限弹框）。**仅在主动调用时检查，不做全局自动 Hook**，绝不误杀业务流程中合法的「打开/允许」。 |
| `dismiss_system_alert(button=None)` | `button` 可选非空字符串（指定要点按的按钮文字，先精确匹配再忽略大小写匹配）。<br>无弹窗：`(True, {"ok": True, "dismissed": False, "reason": "no_active_alert"})`<br>已关闭：`(True, {"ok": True, "dismissed": True, "title": str, "button": str, "method": str})` | 传 `button` 时精确触发对应 `UIAlertAction`（若不存在对应按钮返回 `(False, "Alert button not found: ...")`）；省略 `button` 时按安全优先级自动选择：`UIAlertActionStyleCancel` → 安全消极文案（`取消/关闭/稍后/以后/好/确定/Cancel/Close/Later/Not Now/Dismiss/OK`）→ 单按钮唯一选项 → `deactivateForButton` / `deactivate` / `deactivateAlertItem:`。 |

#### 7) 电池防鼓包保护（SMC `CHTE`）、温控与设备健康/遥测

| 方法签名 | 参数与返回值 | 说明与约束 |
| --- | --- | --- |
| `get_device_health(action="status", *, limit=None, since_ms=None, clear=False)` | `action` 为 `"status"` / `"history"` / `"alerts"`；`limit` `1..1440`；`since_ms` 毫秒时间戳；`clear=True` 可在拉取 `alerts` 后清空列表。<br>`status` 返回：`{"ok": True, "battery": {"available", "percent", "healthPercent", "cycleCount", "temperatureC", "voltageMv", "amperageMa", "powerW", "isCharging", "externalConnected", "chargeInhibited", "adapter": {...}}, "policy": {"chargeMode", "chargeControl", "chargeInhibitReason", "limitHolding", "thermalPaused", "throttling", "dimmed"}, "thermal": {"state", "simulationMode"}, "memory": {"totalMB", "freeMB", "activeMB", "inactiveMB", "wiredMB", "compressedMB", "pressure", "availableLevel"}, "storage": {"freeMB", "totalMB"}, "boot_time": int, "uptime_seconds": int, "config": dict, "alerts": list}`。<br>`history` 返回：`{"ok": True, "samples": [...], "interval_seconds": 60}`（最多保留 1440 条即 24h）。<br>`alerts` 返回：`{"ok": True, "alerts": [{"time", "kind", "severity", "message", "details"?}, ...]}`。 | `iossfp-runner` 后台每 30 秒评估电池与温控策略、每 60 秒采样健康曲线，自动监测并记录内存压力（`memory_pressure`/`low_memory`）、低磁盘（`low_storage`）、高温（`temperature`/`thermal*`）、`CrashReporter` 下新出现的 `JetsamEvent`/`panic` 及异常重启（`reboot`）。配置持久化于 `/var/mobile/Library/IOS-SFP/config/tweak/device_health.json`。 |
| `configure_device_health(*, charge_limit=None, charge_mode=None, thermal=None, alerts=None)` | 至少传一个字段：<br>• `charge_limit`: `{"enabled": bool, "low": 5..99, "high": 6..100}`（要求 `low < high`，默认关闭、`50..80`）<br>• `charge_mode`: `"auto"` / `"inhibit"` / `"allow"`<br>• `thermal`: `{"enabled": bool, "pauseChargingC": 40, "throttleC": 43, "dimC": 45, "resumeC": 37}`<br>• `alerts`: `{"freeStorageMB": 2048, "availableMemoryPercent": 8, "temperatureC": 42}`<br>成功：返回更新并立即执行一次策略评估后的 `status` 字典。 | **24h 插电挂机防鼓包核心**：通过 `AppleSMC` `CHTE` 键实现硬件级停充（`mobile` 权限不足时自动回退免密 `sudo -n iossfpb --smc-charge <0\|1>`）。<br>**三道安全释放保障**：守护退出（`SIGTERM`/`SIGINT`）、执行 `safe_reboot("userspace")` 前、以及卸载 `.deb`（`prerm`）时都会自动写回 `CHTE=0` / `CHIE=0`，绝不会让手机停充锁死。 |
| `set_charge_limit(enabled, low=50, high=80)` | `enabled` 必填 `bool`；`5 <= low < high <= 100`。<br>返回同 `configure_device_health(...)`。 | 一键开关电池防鼓包限充的快捷封装；也可在手机端 App「设置 → 电池防鼓包保护（50%–80%）」直接切换。 |
| `get_process_memory(process=None, limit=15)` | `process` 可选子串过滤（忽略大小写）；`limit` `1..100`（默认 `15`）。<br>成功：`(True, {"ok": True, "matched": int, "processes": [{"pid", "name", "footprint_mb", "peak_footprint_mb", "resident_mb"}, ...]})` | 基于 `proc_pid_rusage(RUSAGE_INFO_V4)` 按当前物理内存占用 `footprint_mb` 降序返回 Top 进程，便于排查目标 App / `SpringBoard` / `iossfp-ocr-worker` 内存泄漏。 |
| `get_system_metrics(duration_ms=2000, interval_ms=1000, process=None)` | `interval_ms` `250..5000`；`duration_ms` `interval_ms..30000`；`process` 可选进程名子串或正整数 PID。<br>成功：`(True, {"ok": True, "interval_ms": int, "duration_ms": int, "summary": {"samples", "cpu_average_percent", "cpu_peak_percent", "gpu_peak_percent"}, "samples": [{"offset_ms", "cpu", "memory", "gpu", "network", "energy", "process"?}, ...]})` | 阻塞采样指定时长（客户端自动临时延长 Socket 超时至 `duration_ms/1000 + 15s`），返回多核 CPU、IOGPU 利用率、内存、各网卡实时收发速率、电池功耗及指定进程的 CPU/内存/磁盘 IO 速率。 |

#### 8) 安全自愈重启（禁止硬重启保护越狱）

| 方法签名 | 参数与返回值 | 说明与保护机制 |
| --- | --- | --- |
| `safe_reboot(mode="sbreload")` | `mode` 仅接受 `"sbreload"`（别名 `"respring"`）或 `"userspace"`（别名 `"userspace_reboot"`）。<br>成功：`(True, {"ok": True, "mode": "sbreload" \| "userspace", "scheduled": True})` | 约 350ms 后异步触发软重启，确保当前 TCP 响应先返回客户端：<br>• `"sbreload"`：安全重载 SpringBoard（适合 UI/AX 卡死恢复）；<br>• `"userspace"`：先自动释放 SMC `CHTE=0`/`CHIE=0`，再执行 `launchctl reboot userspace`（深度清理内存与系统守护，**不断越狱**）。<br>**防掉越狱硬锁**：传入 `"full"` / `"hardware"` / `"full_reboot"` / `"hardware_reboot"` 时，Python SDK 直接抛 `ValueError`，原生 `DeviceHealth.m` 亦硬性拒绝。 |

#### Task 51 设备控制完整 Python 示例

```python
import time
from iossfp.client import IOSSFP

phone = IOSSFP("127.0.0.1")
try:
    # 1) 无密码锁屏直解并亮屏
    ok, screen = phone.get_screen_state()
    if ok and screen["locked"] and not screen["passcode_locked"]:
        phone.unlock_screen()

    # 2) 开启 24h 挂机电池防鼓包（50%–80%）+ 温控保护
    phone.configure_device_health(
        charge_limit={"enabled": True, "low": 50, "high": 80},
        thermal={"enabled": True, "pauseChargingC": 40, "throttleC": 43, "dimC": 45, "resumeC": 37},
    )
    ok, health = phone.get_device_health("status")
    if ok:
        print("电量/温度:", health["battery"]["percent"], health["battery"]["temperatureC"])

    # 3) 免注入输入中文并回车（对 Choicy 屏蔽 App / WebView 同样有效）
    phone.input_text("自动化测试_中文123")
    phone.press_key("enter")

    # 4) 24h 挂机初始化：静音 + 清理可能挡路的系统弹窗 + 息屏省电
    phone.set_mute(True)
    ok, alert = phone.get_system_alert()
    if ok and alert["present"]:
        print("发现系统弹窗:", alert["title"], alert["buttons"])
        phone.dismiss_system_alert()  # 或传 button="关闭" / button="允许"
    phone.set_blackout(True)          # 手机端按 音量+ - + 或连按 3 次 Home 可随时紧急亮屏

    # 5) 监控高内存进程（异常时可调用 phone.safe_reboot("sbreload") 或 "userspace" 自愈）
    ok, top = phone.get_process_memory(limit=5)
    if ok:
        print("Top 内存进程:", top["processes"])

    # 6) 系统 VPN 查询与开关
    ok, vpns = phone.list_vpns()
    if ok and vpns:
        target = vpns[0]["name"]
        phone.set_vpn(True, name=target)
        time.sleep(2.0)
        print("VPN 状态:", phone.get_vpn_state())
finally:
    phone.set_blackout(False)
    phone.disconnect()
```

#### 8) v31 / v32 新增：视觉 Worker 内存与调度治理、进程状态、白名单清后台与带回显 Shell（Task 51 扩展）

| 方法签名 | 参数与返回值 | 说明 |
| --- | --- | --- |
| `trim_worker_memory(*,clear_current_frame=False,clear_templates=True,release_ocr=False,clear_ocr_cache=True,max_memory_mb=None)` | `max_memory_mb`: 可选 `128..1024` 整数；`clear_ocr_cache`: 是否同步清空二值指纹 OCR 缓存（默认 `True`）。<br>返回 `(True, {"ok": True, "worker_pid": int, "evictedTemplates": int, "footprintMb": float, "maxMemoryMb": int, "ocrCacheEntries": int, "frames": dict})` | 主动释放 `iossfp-ocr-worker` 内 `_prevFrame`（及可选当前帧）、LRU 模板缓存、OCR 指纹缓存与 ncnn 内存池（`release_ocr=True` 可释放整个 OCR 会话），并可动态调整内存看门狗上限（2GB 机型启动默认 320 MiB，大内存机型默认 512 MiB）。 |
| `set_worker_config(*,ocr_threads=None,nice=None,max_memory_mb=None)` | 至少指定一项：`ocr_threads` (`1..4`)、`nice` (`0..19`)、`max_memory_mb` (`128..1024`)。<br>返回 `(True, {"ok": True, "worker_pid": int, "ocrThreads": int, "nice": int, "maxMemoryMb": int})` | **v32 新增**：运行时调整 `iossfp-ocr-worker` 的 ncnn 推理线程数、进程 `nice` 优先级与内存上限（启动默认：双核/2GB 机型 `ocrThreads=1`、`nice=10 / QOS_CLASS_UTILITY`；4+ 核默认 `2` 线程）。 |
| `get_worker_stats()` | 无参数。<br>返回 `(True, {"ok": True, "worker_pid": int, "footprintMb": float, "maxMemoryMb": int, "ocrLoaded": bool, "ocrThreads": int, "nice": int, "ocrCacheEntries": int, "ocrCacheHits": int, "frames": dict})` | 实时查询视觉 worker 进程 PID、驻留内存、上限、线程数、优先级、OCR 缓存条目/命中计数与缓存帧状态。 |
| `get_process_state(bundle_id)` | `bundle_id` 必填非空字符串。<br>返回 `(True, {"ok": True, "bundleId": str, "running": bool, "pid": int, "foreground": bool, "executable": str})` | 轻量查询指定 App 的运行态、PID、前后台状态与可执行文件名（容器切换/杀进程核验极快）。 |
| `list_running_apps()` | 无参数。<br>返回 `(True, {"ok": True, "apps": [{"bundleId", "pid", "foreground"}], "count": int})` | 枚举当前 SpringBoard 运行中的应用列表。 |
| `clear_background_apps(whitelist=None)` | `whitelist`: 可选保留 Bundle ID 列表（始终自动保留 SpringBoard 与 `com.iossfp.app`）。<br>返回 `(True, {"ok": True, "killed": [...], "skipped": [...], "failed": [...], "count": int})` | 一键清理不在白名单中的所有运行中应用，用于多号切换与广告跳出清场。 |
| `run_shell_capture(command,*,timeout_ms=10000,max_output_bytes=16384)` | `timeout_ms`: `100..30000`；`max_output_bytes`: `256..65536`。<br>返回 `(True, {"ok": bool, "exitCode": int, "timedOut": bool, "stdout": str, "truncated": bool, "elapsedMs": float})` | 带超时强杀与截断 stdout/stderr 回显的 Shell 执行，兼容 Rootless / Roothide 及 `iossfp-runner` 回退路径。 |

---

### 5.7 声明式 XUI 与运行时交互弹窗（Task 52：`show_ui` + `ui.json` + `window.iosSfpBridge`）

IOS-SFP 提供两套互补的手机端交互 UI 能力（完整组件属性与示例另见 [SCRIPT_SETTINGS.md](SCRIPT_SETTINGS.md) 与 `Example-Scripts/XUI Schema Form.bdl/`）：

1. **启动前/脚本设置页（`ui.json` 或 `index.html`）**：放在 `.bdl` 根目录，点击运行前或「脚本设置」打开，提交后原子写入同目录 `settings.json`。
2. **脚本运行中途动态弹窗（`device.show_ui(...)`，Task 52）**：脚本在任意时刻按需弹出表单/验证码/多选框，阻塞等待用户点「确定」或「取消」后直接拿到字典，**不覆写 `settings.json`**。

#### 1) `device.show_ui(...)` 接口定义

```python
ok, res = device.show_ui(
    schema=None,   # dict：声明式 XUI Schema（与 html 至少二选一）
    *,
    values=None,   # dict：可选初始预填值（覆盖控件 default）
    html=None,     # str：可选自定义完整 HTML 字符串（传入时忽略 schema，需定义 window.iosSfpSettingsSubmit）
    title=None,    # str：导航栏标题（缺省取 schema["title"] 或 "脚本交互"）
    timeout=300,   # float：等待超时秒数，范围 5..1800（默认 300）
)
```

- **成功返回**（无论点确定还是取消，只要交互正常结束均为 `ok=True`）：
  ```json
  {
    "ok": true,
    "submitted": true,
    "cancelled": false,
    "data": { "code": "8392", "apps": ["com.tencent.xin"] }
  }
  ```
  用户点左上角取消时：`submitted=False, cancelled=True, data={}`。
- **失败返回** `(False, error_str)`：
  - 超时：`"UI timed out"`（自动关闭浮窗）；
  - 并发冲突：`"Another settings or UI window is already open"`（同一时刻 SpringBoard 只允许展示一个设置/交互窗口）；
  - 客户端参数错误（`schema` 与 `html` 均未传、`timeout` 超出 `5..1800` 等）抛 `ValueError` / `TypeError`。

#### 2) 声明式 `ui.json` / `schema` 结构与 16 类组件

顶层字段：`title`（标题）、`submitText`（运行时弹窗右上角按钮文字，默认 `"确定"`）、`groups`（分组数组，每组含 `title`、`footer?`、`showWhen?`、`items`）或顶层直接放 `items`。任意分组或控件支持 `"showWhen": {"key": "某字段", "equals": 值}`（也支持 `"notEquals"` / `"in"` / `"truthy"`）实现条件显隐。

| 组件 `type` | 保存值类型 | 常用扩展字段 |
| --- | --- | --- |
| `switch` | `bool` | `default` |
| `text` / `password` / `textarea` | `str` | `placeholder`、`default`、`required`、`rows` |
| `number` | `number` | `min`、`max`、`step`、`default` |
| `select` / `radio` / `segment` | `str` | `options`（字符串数组或 `{label, value}` 数组）、`default` |
| `multiselect` / `checkbox` | `list[str]` | `options`、`default` |
| `ordered` | `list[str]` | 多选且支持拖拽/上下调序，`options`、`default` |
| `list` | `list[str]` | 动态增删字符串条目，`placeholder`、`default` |
| `slider` / `stepper` | `number` | `min`、`max`、`step`、`unit`、`default` |
| `date` / `time` / `datetime` | `str` | ISO 日期/时间字符串 |
| `static` / `titlevalue` | 无（展示） | `text` / `value` |
| `image` | 无（展示） | `src` 或 `base64`（可直接展示脚本刚截下的验证码图片） |
| `app_picker` | `str` 或 `list[str]` | 调用原生 `list_apps` 弹出可搜索已安装 App 列表；设 `multiple: true` 支持多选 |
| `vpn_picker` | `str` | 调用原生 `list_vpns` 选择「设置 → VPN」配置名 |
| `rect_picker` | `[x1, y1, x2, y2]` | 隐藏设置页 180ms 截取底层真实画面，手指拖框直接回填物理像素矩形 |
| `poscolor_picker` | `{"x": int, "y": int, "hex": "#RRGGBB", "rgb": [r,g,b]}` | 截取底层真实画面，点选回填物理像素坐标与颜色 |
| `button` | 无（动作） | `action`: `paste_clipboard`（配合 `targetKey`）/ `copy_settings` / `import_clipboard_json` / `reset_defaults` / `custom` |

#### 3) `window.iosSfpBridge.call(method, params)` 原生桥接方法表

无论使用 `ui.json` 还是自定义 `index.html`，页面加载前底座都会注入 `window.iosSfpBridge.call(method, params)`（返回 `Promise`）：

| `method` | `params` | Promise 成功返回对象 |
| --- | --- | --- |
| `list_apps` | `{}` | `{ apps: [{ bundleId, name, type }, ...] }` |
| `list_vpns` | `{}` | `{ ok: true, connected, active_name, vpns: [...] }` |
| `screenshot` | `{}` | `{ ok: true, width, height, scale, mime: "image/jpeg", data: "<base64>" }`（自动隐藏浮窗 180ms 截取真实底层屏幕） |
| `get_clipboard` | `{}` | `{ text: "..." }` |
| `set_clipboard` | `{ text: "..." }` | `{ ok: true }` |
| `get_device_info` | `{}` | `{ width, height, scale, screen: {...}, network: {...} }` |
| `reset_settings` | `{}` | `{ ok: true }`（删除当前脚本包的 `settings.json`） |
| `cancel` | `{}` | `{ ok: true }` 并立即关闭窗口 |

#### 运行时 `show_ui` 示例（动态截屏验证码人工确认）

```python
import base64
from iossfp.client import IOSSFP

phone = IOSSFP("127.0.0.1")
try:
    captcha_png = phone.screenshot(region=(120, 400, 500, 220))
    ok, res = phone.show_ui(
        {
            "title": "请协助核验",
            "submitText": "继续执行",
            "groups": [
                {
                    "title": "当前页面截图",
                    "items": [
                        {"type": "image", "label": "验证码区域", "base64": base64.b64encode(captcha_png).decode()},
                        {"type": "text", "key": "code", "label": "验证码", "placeholder": "输入图中字符", "required": True},
                        {"type": "switch", "key": "enable_blackout", "label": "后续开启息屏挂机", "default": True},
                    ],
                }
            ],
        },
        timeout=120,
    )
    if ok and res["submitted"]:
        code = res["data"]["code"]
        phone.input_text(code)
        if res["data"].get("enable_blackout"):
            phone.set_blackout(True)
    elif ok and res["cancelled"]:
        print("用户主动取消了交互弹窗")
finally:
    phone.disconnect()
```

---

## 6. Python 自动化辅助（进程内执行）

这些函数直接在调用方 Python 进程运行，不是 HTTP 路由；`automation.find_img_all` 需要该 Python 环境安装 `opencv-python` 和 `numpy`，与设备端原生任务 33 无关。

### AX、颜色

- `locate_elements(tree,*,identifier=None,label=None,value=None,role=None,element_type=None,window_context_id=None)`：**按属性从 AX 树中找出所有符合条件的节点**。`tree` 为任务 32 的整树或 AX 根节点；其余六项分别精确筛选节点的 `identifier`、`label`、`value`、`role`、`elementType`、`windowContextId`；默认 `None` 表示不筛。按前序返回节点列表，保留重名结果。源：`automation.py:20-33`。
- `tap_element(device,*,index=0,tree=None,identifier=None,label=None,value=None,role=None,element_type=None,window_context_id=None,delay=0.05,inset_pixels=2,mode="legacy",budget_ms=3000,attr_scope="numeric",probe_counts=False)`：**定位 AX 节点，在其内部选点并发送按下/抬起动作**。`device` 为 `IOSSFP` 实例；`index` 是匹配节点的 **0 起始**序号；`tree` 缺省时重新抓 AX 树并透传 `mode`/`budget_ms`/`attr_scope`/`probe_counts`；六个筛选同 `locate_elements`；`inset_pixels` 默认 2，源码实际在转换屏幕倍率之前应用，是 **AX 逻辑点内缩量**，每轴最多对应宽/高的三分之一；`delay` 默认 0.05，但当前实现没有使用。函数在内缩矩形随机选一个点，不固定点按中心；乘 `get_screen_scale()` 得到物理坐标再触摸，返回 `{x:物理像素浮点数,y:物理像素浮点数,node:原节点}`。节点未命中抛 `LookupError`，无有效 frame 抛 `ValueError`。源：`automation.py:38-73`。
- `find_color(device,rgb,region,tolerance=0)`：**按给定 RGB 和每通道容差扫描设备屏幕区域**。`device` 为 `IOSSFP`；`rgb` 是三个 0..255 整数 `[R,G,B]`；`region` 是物理像素 `(x,y,width,height)`；`tolerance` 是每通道允许误差 0..255，默认 0。返回颜色命中的 `{x,y,red,green,blue}`（值为设备返回字符串），无命中/设备失败时返回 `None`；颜色/容差格式错误抛 `ValueError`。源：`automation.py:68-79`。

### OpenCV 灰度/彩色多图

`find_img_all(screen_bytes,templates,*,region=None,similarity=0.8,min_scale=0.5,max_scale=1.5,steps=5,gray=True,max_results=100)`：**在调用方 Python 进程中用 OpenCV 对已取得的图像做多模板、多倍率匹配并返回所有保留的命中**，不触发新的设备截屏。

| 参数 | 说明 |
| --- | --- |
| `screen_bytes` | 必填可解码截图二进制，例如 `device.screenshot()` 的 PNG bytes。 |
| `templates` | 必填调用方文件系统中的图片路径序列；与原生 `match_templates` 的“设备端绝对路径”相区别。 |
| `region` | 可选 `(x,y,width,height)` 物理像素，默认全截图；越界/非正尺寸抛 `ValueError`。 |
| `similarity` | 匹配分数阈值 `(0,1]`，默认 0.8。 |
| `min_scale`, `max_scale` | 模板最小/最大倍率，均须正且最小不大于最大，默认 0.5/1.5。 |
| `steps` | 倍率采样数 1..50，默认 5。 |
| `gray` | 是否将模板和截图转换为灰度，默认 `True`；设 `False` 保持彩色 OpenCV 比较。仅此 Python OpenCV 函数支持此开关。 |
| `max_results` | 最多返回结果 1..1000，默认 100。 |

结果按 `score` 降序，列表项 `{index:从0起模板序号,score:五位小数,x:像素,y:像素,w:像素,h:像素}`；重叠程度达到较小框面积 50% 时去重，未命中返回 `[]`。参数/图片无效 `ValueError`，缺依赖 `ImportError`，读取模板失败 `OSError`。`find_img_best(screen_bytes,templates,**options)` **只取上述匹配结果中分数最高的一项**，复用上述所有同名可选参数，但强制 `max_results=1`，返回首项或 `None`；不要在 `options` 再传 `max_results`。`find_screen_images(device,templates,**options)` **从设备截图后在调用方进行 OpenCV 找图**；先调用 `device.screenshot()` 一次，再把同名选项传给 `find_img_all`，返回同样的列表。源：`automation.py:82-160`。

```python
from iossfp.client import iossfp
from iossfp.automation import find_img_all

phone = iossfp("127.0.0.1")
try:
    matches = find_img_all(phone.screenshot(),
                           ["/var/mobile/Library/IOS-SFP/templates/button.png"],
                           region=(0, 0, 750, 1334), similarity=0.9,
                           min_scale=1, max_scale=1, steps=1, gray=True)
    print(matches)
finally:
    phone.disconnect()
```

### 批量横向扫描 `scan_batch`

`scan_batch(device,*,short_templates,container,region,claim_template,close_template,target_app,entry_template=None,entry_region=None,entry_verify_template=None,entry_verify_region=None,long_templates=(),edge_x=None,edge_tolerance=20,threshold=0.92,step=180,swipe_y=None,swipe_duration=0.28,pause=0.45,max_segments=60,scan_timeout=45,max_hits=5,dedupe_pixels=12,short_dwell=17,long_dwell=62,app_timeout=8,verify_timeout=6,verify_interval=0.2,claim_region=None,close_region=None,clock=time.monotonic,sleep=time.sleep)`。

**用途**：按短任务、长任务优先顺序横向遍历任务容器；找到任务后点击、等待、回切目标 App、横向寻找领取按钮、点击关闭并验证图像消失。函数内部使用任务 33 找图、任务 32 AX 树和触摸指令，不需要浏览器。返回状态码用于区分完整遍历、超时及各个验证步骤失败。

| 参数 | 说明 |
| --- | --- |
| `device` | 必填，已连接的 `IOSSFP` 实例。 |
| `short_templates`、`long_templates` | 前者必填，后者默认空 tuple；设备端短/长任务 PNG 绝对路径列表，至少一组非空，每组最多 12 张；先扫短任务。 |
| `container` | 必填 callable，接收 `device.get_element_tree()` 的整棵树，返回含 AX 逻辑点 `frame` 的横向容器节点。 |
| `region` | 必填 `(x,y,width,height)` 扫描及滑动范围，物理像素，宽高正数。 |
| `claim_template`、`close_template` | 必填设备端 PNG 路径，分别为领取按钮、关闭按钮模板。 |
| `target_app` | 必填要回切到的应用 bundle ID。 |
| `entry_template` | 可选入口按钮 PNG 路径，默认 `None` 跳过入口步骤。 |
| `entry_region` | 可选入口按钮查找 ROI；默认 `None` 全屏。 |
| `entry_verify_template` | 可选入口点击后验证出现的 PNG；默认 `None` 不验证。 |
| `entry_verify_region` | 可选入口验证 ROI；默认全屏。 |
| `edge_x` | 可选 `(左边界,右边界)`，容器 `frame.x` 转换后的物理像素边缘阈值；默认 `None` 依靠容器 X 停滞判断。 |
| `edge_tolerance` | 默认 20，传递给内部扫描边界逻辑；领取回扫分支当前接收该值但不使用。 |
| `threshold` | 默认 0.92，设备原生任务 33 的找图阈值。 |
| `step` | 默认 180，横向每次滑动的物理像素距离。 |
| `swipe_y` | 可选滑动 Y 物理像素；默认容器 AX frame 垂直中点乘屏幕倍率。 |
| `swipe_duration`、`pause` | 默认 0.28 秒、0.45 秒；每次滑动耗时、滑后等待。 |
| `max_segments` | 默认 60，每轮最多扫描的滑动段数；领取回扫最多迭代 `max_segments+1` 次。 |
| `scan_timeout` | 默认 45 秒；每批扫描、领取按钮回扫分别使用的超时。 |
| `max_hits` | 默认 5；最多处理的任务命中次数。 |
| `dedupe_pixels` | 默认 12 物理像素；按模板 `index` 和容器相对 X 距离去重。 |
| `short_dwell`、`long_dwell` | 默认 17、62 秒；点击短/长任务后等待时长。 |
| `app_timeout` | 默认 8 秒；回切 `target_app` 调用的耗时上限。 |
| `verify_timeout`、`verify_interval` | 默认 6、0.2 秒；等待入口/关闭图出现或消失的超时、轮询间隔。 |
| `claim_region`、`close_region` | 领取/关闭按钮找图 ROI；默认 `None` 全屏。 |
| `clock`、`sleep` | 默认 `time.monotonic`、`time.sleep`；分别提供秒单位单调时钟与秒单位睡眠函数。 |

返回字典至少含 `status`（状态字符串）、`count`（已点击任务个数）；`status` 可为 `entry_not_found`、`entry_verify_failed`、`scan_timeout`、`app_switch_failed`（另含 `detail`：回切失败的原始详情）、`claim_not_found`、`close_not_found`、`close_verify_failed`、`complete`、`hit_limit`。空模板/每组超过 12 张/非法区域抛 `ValueError`；容器缺失抛 `LookupError`；屏幕倍率查询失败抛 `RuntimeError`；底层 socket、模板查询及回调函数的其他异常直接传播。源：`batch_scan.py:11-214`。

## 7. 调用与值类型速查

| 场景 | 输入坐标 | 返回坐标 | 是否灰度 | 资源位置 |
| --- | --- | --- | --- | --- |
| HTTP `/api/ax/point` / `/api/ax/tap` | 逻辑点 | AX frame 逻辑点 | 不适用 | 手机 AX。 |
| HTTP `/api/color/*`、`/api/image/matches`、`/api/ocr` | 截图物理像素 | 截图物理像素；旧文本接口坐标为 string | 原生多图默认彩色，支持 `gray:true` | 手机独立模板目录或 `.bdl` 包。 |
| Python `match_templates()` | 截图物理像素 | 截图物理像素 number | 默认彩色，支持 `gray=True` | 手机 PNG 绝对路径。 |
| Python `find_img_all(gray=True)` | 截图物理像素 | 截图物理像素 int | 默认灰度，可选彩色 | Python 运行进程可读取的图片路径。 |
| Python `tap_element()` | AX frame 逻辑点 | 返回触摸物理像素 | 不适用 | 手机 AX。 |

旧 README 中对任务 30 的 JPEG 表述和对 AX 树“完全递归 AXChildren”的表述与现行代码不一致；以本文所列的 PNG 响应及混合候选树结构为准。接口与示例按照源码核对；设备端效果取决于已安装的构建版本。
