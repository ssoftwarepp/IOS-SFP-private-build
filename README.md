# IOS-SFP

IOS-SFP 是面向 iOS 15–18 越狱环境（Rootless / Roothide）的原生自动化运行平台：提供系统级触控与免注入硬件 HID 文本/按键、SpringBoard 设备控制中枢（24h 息屏挂机、无密码锁屏直解、屏幕/亮度/音量、网络与系统 VPN、系统弹窗按需清理、电池防鼓包与温控保护、设备健康遥测与安全自愈重启）、设备端 AX 元素树与坐标命中、OpenCV 共享内存零拷贝多图匹配、PaddleOCR 离线识别、声明式 XUI 表单与运行时交互弹窗、中文远程控制台，以及**开放式脚本加密（`.sfb`）、离线运行与 24 小时常驻云更新体系**。

- 协议与完整 Python SDK / HTTP 接口参考：[API_REFERENCE.md](API_REFERENCE.md)
- 手机端脚本设置页、声明式 XUI（`ui.json`）与运行时弹窗（`show_ui`）：[SCRIPT_SETTINGS.md](SCRIPT_SETTINGS.md)
- 云更新与脚本加密（`.sfb` / 双 TOFU / 24h 守护）技术文档：[CLOUD_UPDATE.md](CLOUD_UPDATE.md)
- AX 参数化与稳定性 / `visible2095` 诊断文档：[AX_PARAMS_AND_STABILITY_20261202.md](AX_PARAMS_AND_STABILITY_20261202.md)、[AX_VISIBLE2095_DIAGNOSTICS.md](AX_VISIBLE2095_DIAGNOSTICS.md)

当前底座标识与版本：包名 `com.iossfp.platform`，App Bundle ID `com.iossfp.app`（`iossfp.app`），数据目录 `/var/mobile/Library/IOS-SFP/`，Python SDK `import iossfp`，构建版本 `1.0.2-sfp40-v32-20261230`（Rootless & Roothide 双包公开编译，零内置密钥）。

---

## 一、系统架构与组件分工

```text
PC 发版端（本地，私钥永不上传服务器）
  ├─ start_release_ui.bat / tools/release_ui.py  -> 本地网页发版台（http://127.0.0.1:18765/）
  └─ tools/release_script.py + tools/sfb_crypto.py -> 命令行密钥生成、加密打包、验签、增量发布
        │ HTTPS（仅上传密文 .sfb、ui.zip、增量资源、ECDSA 签名清单）
        ▼
Ubuntu / 本机服务端（servers_v2）
  ├─ /                    -> 设备监控、账本、任务与账号管理（管理员左侧可直达「云版本管理」）
  ├─ /releases            -> 云版本查看、按脚本筛选、停用/恢复版本（停用即熔断）
  └─ /api/updates/*       -> 公钥分发（TOFU）、目录、签名清单、增量 Blob、在线解锁与底座检查
        │ HTTPS（系统信任或双 TOFU 自动锁定自签 CA + 发布公钥）
        ▼
iPhone 越狱设备（IOS-SFP .deb / com.iossfp.platform）
  ├─ iossfp.app           -> 设置页云更新配置、云脚本导入、按脚本开启 [24h] 守护、电池防鼓包开关与设备健康状态、脚本设置（index.html / ui.json）、日志查看
  ├─ pccontrol.dylib      -> SpringBoard 侧 Socket 6000 服务、8080 控制台、DeviceControl 设备控制（含无密码直解与 Home 回退）、XUI 设置页/运行时弹窗、AX 与守护恢复
  ├─ iossfp-runner        -> LaunchDaemon（com.iossfp.runner）：SFBCrypto 验签/解密、内存管道执行、离线密钥缓存、后台预下载热重载、电池防鼓包（SMC CHTE）/温控/健康遥测与安全自愈重启
  └─ iossfp-ocr-worker    -> arm64 独立推理进程（OpenCV 模板匹配 + PaddleOCR ncnn CPU FP16）
```

---

## 二、快速上手（从编译到真机运行）

### 1. 获取安装包（公开编译，零内置密钥）
- 仓库已接入 GitHub Actions（[.github/workflows/build.yml](.github/workflows/build.yml)），推送 `main` 或 tag 后自动执行：
  1. Python 240+ 项单测（`unittest discover -s tests`）
  2. macOS 原生 `clang` 跨平台加解密与 ECDSA P-256 验签向量测试（`tests/native/sfb_crypto_test.m`）及 Task 34 原生回归（`tests/native/task34_*.mm`）
  3. Xcode 16.4 / iOS 18.5 SDK 编译 `iossfp.app`（`arm64 + arm64e`）与 `ldid` 签名
  4. Theos 构建 **Rootless（Dopamine）** 与 **Roothide** 两份 `.deb`（`com.iossfp.platform_*`），并由 `ocrworker/verify_package.py` 校验包结构
- 平台 `.deb` **不内置任何发布公钥或解密密钥**，一套公开编译包可适配任意自建 `servers_v2` 服务器。

### 2. PC 端生成签名密钥并一键加密发版
1. 双击根目录 [start_release_ui.bat](start_release_ui.bat)（或运行 `python tools/release_ui.py`），自动打开 `http://127.0.0.1:18765/`（若端口被 Windows Hyper-V 占用会自动在 `18765–18785` 顺延避让）。
2. 在「密钥」页生成一次 ECDSA P-256 密钥对：
   - `keys/sfb_signing_key.pem`：**仅留 PC 本地离线保管，严禁提交 Git 或传到服务器**；
   - `keys/sfb_public_key.pem`：放到服务端环境变量 `SFP2_RELEASE_PUBKEY`。
3. 在「发版」页直接选择 VS Code 脚本项目文件夹（如 `hy_batch_v5`，无需手动打 `.bdl`），填写版本号、构建号与可选 `migrate_settings_from`，点击一键加密打包并增量发布（未改动图片自动秒传去重）。

### 3. 手机端零文件传输配对（双 TOFU）与运行
1. 安装对应越狱方案的 `.deb` 并 Respring。
2. 打开 `IOS-SFP` → **设置 → 云更新配置**：
   - 填写服务端 `https://<你的IP或域名>`、账号、密码、通道（默认 `stable`），**CA 证书路径留空** → 点击 **保存**。
   - **纯 IP 自签证书场景**：App 自动探测服务器证书链并校验 IP SAN 与有效期，弹出链尾 CA 的 SHA-256 指纹，点击 **「信任并锁定」** 即可自动保存至 `/var/mobile/Library/IOS-SFP/config/tweak/server_ca.pem`（`0600`），并紧接着拉取锁定 `/api/updates/pubkey` ECDSA 发布公钥，**全程无需往手机手动传证书文件**（也保留手填 `ca_cert_path` 通道）。
   - **公网域名 + Let's Encrypt 场景**：iOS 原生信任直接通过，自动锁定发布公钥。
3. 点击 **设置 → 云端脚本导入**，选择目标脚本安装：
   - 首次安装自动下载 `payload.sfb`、`ui.zip`、增量资源并密封缓存本机离线密钥（`.key.enc`）；
   - 若清单声明了 `migrate_settings_from`，自动从旧版 `.bdl` 复制 `settings.json`，无需重填配置。
4. **离线运行与 24h 常驻守护**：
   - 已运行或安装过的受保护脚本断网/重启手机后可直接使用本机绑定 `.key.enc` 离线启动（复制到其他手机无法解密）；
   - 在脚本列表点击目标脚本可按脚本开关 **「24h 常驻守护」**（列表显示 `[24h]` 标识），开启后后台每 30 分钟静默预下载新版至 `.staging/` 并写 `.update_ready`，脚本在安全检查点以 `exit(75)` 退出即完成原子无感热更新；2 次 10 秒内闪退自动回滚 `.prev/` 并续跑；
   - 如需 Respring 后自动拉回上次运行的守护脚本，在 **设置** 中打开 **「Respring 后自动恢复常驻脚本」**（默认关闭）。

---

## 三、核心能力总览

- **触摸、原子手势、免注入输入与硬件物理键（Task 10 / 47 / 48 / 54）**：
  - Socket 6000 与 Python `iossfp` SDK（`from iossfp.client import IOSSFP`，共 **98 个公开方法**）支持单/多指触控、C 端原子点击/长按/平滑拖拽/缓动滑动（**Task 54 `perform_tap` / `perform_long_press` / `perform_drag` / `perform_swipe`**，支持 2..8 拐点折线 `waypoints` 避障拖拽，统一收敛至高优先级串行 HID 队列，内置横屏 `ori=3/4` 自动坐标逆映射、`15s` 总时长上限、0 μA 息屏自动唤醒及 `@finally` 必发 `TOUCH_UP`）、切前台（Task 11 透出真实启动错误码）、结束进程、进程态查询与白名单清后台、清数据、剪贴板读写与粘贴、带回显超时 Shell、弹框、取色/找色、运行/停止脚本（支持 `skip_settings=True` 免弹窗直启与 `SIGTERM → 500ms → SIGKILL` 优雅停止）、录制回放及横竖屏自适应音量键浮窗控制面板。
  - **免注入原生 HID Unicode 输入（Task 47 `input_text`）**：优先走 `IOHIDEventCreateUnicodeEvent`（UTF-16LE）直达前台进程，支持中文/英文/Emoji/符号/换行，**无需向目标 App 注入 Dylib**（Choicy 屏蔽 App、WebView、游戏及系统弹窗均可输入），运行时不可用时自动回退 `appdelegate` 通知。
  - **硬件级 HID 按键（Task 48 `press_key` / `press_*`）**：支持 `enter/return/tab/delete/backspace/space/up/down/left/right` 以及 Consumer 物理键 `home`（HID 失败自动回退 `UIApplication _simulateHomeButtonPressWithCompletion:`）、`power`、`volume_up`、`volume_down`、`mute`（可配按住时长 `1..5000ms`）。
- **SpringBoard 设备控制中枢（Task 51 `DeviceControl.mm` + `iossfp-runner/DeviceHealth.m`）**：
  - **24h 硬件级 0 μA 息屏挂机（`set_blackout`）**：通过 `DisplayBrightnessAuto=0` + `DisplayBrightnessFactor=0` + `IOMobileFramebufferRequestPowerChange(fb, 0)` 直接断电熄灭面板背光（`backlight_microamps = 0`）并阻止休眠锁屏，挂机期间截图/OpenCV/OCR/AX 全速纯黑照跑，触控/输入前自动短暂唤醒面板并在 0.45s 后回黑；手机端随时可通过物理紧急组合 **`音量+ → 音量- → 音量+`** 或 **连按 3 次 `Home`** 立即亮屏恢复。
  - **无密码锁屏直解、屏幕、亮度与音量控制**：`get_screen_state`（含 `passcode_locked` 密码锁检测）、`unlock_screen()`（无密码锁屏直接调用 `SBLockScreenManager` + `SBCoverSheetPresentationManager` 稳定解锁，有密码时立即报错不盲试）、`wake_screen(go_home=..., unlock=...)`、`get/set_brightness`、`get/set_volume`、`set_mute`、`open_url`。
  - **电池防鼓包保护（SMC `CHTE`）+ 温控守护**：默认关闭，可在 App「设置 → 电池防鼓包保护（50%–80%）」一键开启，或通过 `set_charge_limit(True, low=50, high=80)` / `configure_device_health(...)` 精细配置；支持滞回限充与 `40°C` 停充 / `43°C` 轻度限频 / `45°C` 自动息屏 / `37°C` 恢复；在守护停止、用户空间重启及包卸载（`prerm`）时均自动释放 `CHTE=0` / `CHIE=0`，绝不锁死充电。
  - **设备健康遥测与性能采样**：`get_device_health(action="status|history|alerts")` 采集电池温度/健康度/循环/功率、内核内存压力与可用水位、`/private/var` 剩余空间、`JetsamEvent`/`panic` 崩溃及异常重启历史；`get_process_memory()` 统计进程物理内存占用排行；`get_system_metrics()` 采样多周期 CPU/GPU/网络/能耗与单进程指标。
  - **安全自愈重启（禁止硬重启）**：`safe_reboot(mode="sbreload"|"userspace")` 仅支持 `sbreload` 软重载与 `launchctl reboot userspace` 用户空间重启（后者自动先释放 SMC 限充），前后端硬性拦截 `full`/`hardware` 硬件重启，避免 Dopamine 掉越狱。
  - **网络与系统 VPN 控制**：`get_network_state` / `set_network` / `set_airplane_mode` / `set_wifi` / `set_cellular` / `cycle_airplane_mode`（蜂窝流量一键开关飞行模式换 IP）；`get_vpn_state` / `list_vpns` / `set_vpn(enabled, name=None)` 直接读写系统「设置 → VPN」（`VPNPreferences.bundle` `VPNConnectionStore`，支持原生 IPSec/IKEv2 及小火箭/WireGuard 等 Personal VPN 切换）。
  - **系统弹窗按需检测与清理**：`get_system_alert` / `dismiss_system_alert(button=None)` 仅在脚本主动调用时查询并关闭 SpringBoard 系统级弹窗（低电量、更新提示、iTunes 异常、系统权限等），**零全局 Hook**，绝不误杀业务流程里的「打开/允许」。
- **声明式 XUI 表单、原生 Bridge 与运行时交互弹窗（Task 36 / 52 + `ui.json`）**：
  - `.bdl` 脚本包支持零前端代码放置 `ui.json`（自动由内置 iOS 风格渲染器 `/usr/share/iossfp/ui/xui_renderer.html` 渲染，保留 `index.html` + `settings.js` 100% 兼容）：内置 16 类控件、`showWhen` 条件显隐、`app_picker` / `vpn_picker`、穿透隐藏截取真实底层屏幕的 `rect_picker` 拖框与 `poscolor_picker` 取点取色，以及快捷动作按钮。
  - 所有设置页（含自定义 `index.html`）自动注入 `window.iosSfpBridge.call(method, params)`（`list_apps`、`list_vpns`、`screenshot`、`get/set_clipboard`、`get_device_info`、`reset_settings`、`cancel`）。
  - **运行时阻塞交互弹窗（Task 52 `device.show_ui`）**：脚本运行中途可随时弹出表单/截图验证码页并阻塞等待用户提交或取消，直接返回结果字典且不污染包内 `settings.json`。详见 [SCRIPT_SETTINGS.md](SCRIPT_SETTINGS.md)。
- **屏幕、图像、颜色分析与离线 OCR（Task 30 / 33 / 49 / 53）**：全屏与区域裁剪 PNG/JPEG 截图（横屏采用 Accelerate `vImageRotate90_ARGB8888` 零插值 90° 转置，无发虚）；`iossfp-ocr-worker` 内置延迟按需局部 ROI 旋转的共享双槽 mmap 帧缓存 `ZXSharedFrameStore`（2 核/2GB 机型默认 `num_threads=1`、`nice=10 / QOS_CLASS_UTILITY` 防抢占游戏性能核），使 **Task 33 模板匹配（支持 `binary_bright` 二值化抗动态背景）**、**Task 49 PaddleOCR（PP-OCRv5 Mobile ncnn CPU FP16，支持 DBNet 32 步长等比 letterbox 防盲放大、空白短路、可选单行直识 `recOnly`、可选 `binaryCacheGroup` 自学习二值文字指纹 LRU 缓存与空闲 3 秒 Pool 延迟释放）** 与 **Task 53 `analyze_color_regions` / `wait_region_change`（OpenCV 颜色分析：`points`/`multi_color`/`blobs` 含 `adaptiveContrast` 与 `excludeRects`/`v_edges` 含 `maxSat`/`ring`/`grid_stats`/`region_diff` 含 `binaryThresh` 及全模式跨 0° 环形 `hsvRanges`，以及端侧零 Python 唤醒的 `wait_region_change`）** 100% 共享 `frameId` 零拷贝复用；支持 `trim_worker_memory` / `set_worker_config` / `get_worker_stats` 主动治理 2GB 机型内存与 CPU 调度。
- **无障碍元素（Task 32 / 34）**：前台应用/SpringBoard AX 候选元素树抓取（支持 `compactAttrs`、`filter` 流式过滤、`attrScope`、`visible2095`、响应固定附带当前 `orientation`，以及可选 `build_geometry_tree=True` 按 `frame` 几何包含关系零额外 IPC 重建虚拟层级）及指定逻辑/物理坐标命中元素。
- **中文远程控制台（8080）**：提供脚本编辑、截图、图色、元素树、AX 框叠加点击、定位代码/标注图导出，以及 `POST /api/ocr`（`vision` / `paddleocr`）。源码见 [DashboardTools.inc](app/iossfp/DashboardTools.inc)、[AdvancedTools.inc](app/iossfp/AdvancedTools.inc)。
- **加密脚本（`.sfb`）、离线缓存与 24h 云更新（Task 50）**：`AES-256-CBC + HMAC-SHA256`（Encrypt-then-MAC）+ `ECDSA P-256` 签名校验、内存管道 `fd=3` 加载 Python（明文 `.py` 不落盘）、Keychain/本机根密钥密封离线缓存、两阶段暂存热更新（全面支持 `ui.json` 打包与 `.prev/` 回滚）、单日 20 MiB 截断 + 48 小时日志自动清理。详见 [CLOUD_UPDATE.md](CLOUD_UPDATE.md)。
- **安全封口**：
  - 移除 `app-entitlements.plist`、`shortcutext-entitlements.plist`、`DEBIAN/postinst`、`DEBIAN/postinst-roothide` 中的 `get-task-allow`；
  - 受保护 `.bdl` 在 App 中禁止浏览目录与打开代码编辑器；8080 控制台 `/api/download`、`/api/assets` 对受保护包返回 `403`；
  - 6000 端口默认仅放行 `127.0.0.1`（局域网联调可在 App 设置临时开启 `allow_remote_socket`）。

---

## 四、目录结构

```text
IOS-SFP/
  app/                      # iOS 客户端 App（app/iossfp.xcodeproj、app/iossfp/、shortcutext）
  pccontrol/                # SpringBoard Tweak（SocketServer / Task / DeviceControl / ScriptSettings / Play / Runner / AX / Screen）
  iossfp-runner/            # LaunchDaemon（com.iossfp.runner：SFBCrypto / SFBExecutor / CloudUpdater / DeviceHealth）
  iossfp-binary/            # 命令行与提权辅助工具（iossfpb：含 --smc-charge / --sbreload / --userspace-reboot）
  ocrworker/                # arm64 独立视觉进程（iossfp-ocr-worker：ZXSharedFrameStore + PaddleOCR ncnn FP16 + OpenCV 模板匹配 + ColorAnalyzeCV + verify_package.py）
  appdelegate/              # 应用侧键盘回退辅助 Tweak
  layout/                   # .deb 打包布局（DEBIAN/postinst*、Python iossfp SDK、内置 xui_renderer.html、Settings Form 示例）
  Example-Scripts/          # 开发参考示例（含 XUI Schema Form.bdl 声明式 ui.json 完整样例）
  docs/archive/             # 归档的历史专项修复与研究文档
  tools/
    sfb_crypto.py           # SFB v1 跨平台加密/签名/解包核心库
    release_script.py       # 命令行发版工具（keygen / pack / verify / publish / platform；支持 ui.json）
    release_ui.py           # PC 本地网页发版工作台（默认 127.0.0.1:18765，自动端口避让）
  start_release_ui.bat      # Windows 双击启动 PC 发版台
  tests/                    # 265 项 Python 单测 + tests/native/ 跨端原生测试
  third_party/paddleocr/    # ncnn 20261020 (CPU FP16 + SimpleOMP) + OpenCV 4.10.0 iOS 静态库与 PP-OCRv5 FP16 模型
  .github/workflows/build.yml # macOS 自动化测试、App 构建与 Rootless/Roothide 双 .deb 打包
```

---

## 五、本地测试与构建检查

```powershell
# 1. 全量 Python 单测（Windows / macOS / Linux，240+ 项）
python -m unittest discover -s tests -q

# 2. macOS 原生 SFBCrypto 跨端向量验证
clang -fobjc-arc -Wall -Werror -Iiossfp-runner tests/native/sfb_crypto_test.m iossfp-runner/SFBCrypto.m -framework Foundation -framework Security -o /tmp/sfb_crypto_test
/tmp/sfb_crypto_test tests/sfb_v1_vector.json

# 3. macOS/Theos 打包后结构与摘要校验
make package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
python3 ocrworker/verify_package.py packages/*.deb
```

---

## 六、目前验证边界

- **已完成自动化与本机合约验证**：248 项 Python 单元/集成测试（含 `tests/test_device_control.py`、`tests/test_device_health.py`、`tests/test_xui_runtime.py`、`xui_renderer.html` Node.js 语法检查与全新品牌/标识清零校验）、macOS 原生 `SFBCrypto` 与 Task 34 向量测试、GitHub Actions Xcode `arm64/arm64e` App 编译与 Rootless/Roothide 双 `.deb` 打包。
- **待真机实测确认项**：`com.iossfp.platform`（`1.0.2-sfp35-ncnnmem20261226`）已在 iPhone 7（iOS 15.8.8 / A10 / 2 GB RAM）完成 ncnn PP-OCRv5 FP16 50 轮压测（全屏 39 行 `p50=1.79s`、ROI 10 行 `p50=0.77s`、OpenCV 找图共存 `43.7ms`）及设备健康/内存/指标实测；A12+ 机型 `AppleSMC` `CHTE` 限充与 `safe_reboot` 待在对应硬件上复测确认。

---

## 七、版本演进记录

### v31.0 零拷贝共享视觉帧 + 颜色区域分析 + C 端原子手势 + 2GB 稳定性与进程控制（2026-12-30，版本 `1.0.2-sfp40-v31-20261230`）

- **统一共享 mmap 帧缓存 `ZXSharedFrameStore` 与 Task 49 零拷贝 OCR（`ocrworker/ZXSharedFrameStore.{h,mm}`、`PaddleOCR.mm`、`Task.xm`）**：
  - 将 `cur/prev` 双槽 mmap 帧缓存与方向旋转从 `TemplateMatchCV` 抽离为公共 `ZXSharedFrameStore`，使 **Task 33 找图**、**Task 49 PaddleOCR** 与 **Task 53 颜色分析** 可按 `frameId` 100% 同帧零拷贝串联复用；
  - `TASK_PADDLE_OCR (49)` 实时路径彻底跳过 `zxCaptureScreenPNGData()` 全屏 PNG 编解码与 Base64 传输；新增 `frame_id`、`capture_slot`、`orientation_mode`、`max_line_width`、`skip_oversized_lines`；超宽文本行自动等比缩放到 `maxLineWidth`（默认 2048，标记 `clamped: true`）不再抛 `text line too wide`；
  - `PaddleOCR::checkResources` 改为启动全量 SHA-256 + 热请求 `stat(mtime/size)` 守卫（文件变更或缺失立即重算校验），消除每次 OCR 重读 30MB 模型带来的 2GB 机型页面缓存压力。
- **新增 Task 53 `TASK_COLOR_ANALYZE` 原生 OpenCV 颜色与几何分析（`ocrworker/ColorAnalyzeCV.{h,mm}`）**：
  - 一次 Socket 往返支持单查或 1..16 项同帧 `items` 批查，内置 7 种模式：`points`（`pick_colors_batch` 批量 1..256 点取色/比色）、`multi_color`（`find_multi_color` 多点偏移找色）、`blobs`（颜色连通域）、`v_edges`（亮边框竖线聚类配对）、`ring`（发光外环检测）、`grid_stats`（固定卡槽/网格统计）、`region_diff`（局部区域像素变化/静止检测）。
- **新增 Task 54 `TASK_PERFORM_GESTURE` C 端原子手势 + 统一 HID 串行队列（`pccontrol/Touch.xm`）**：
  - `perform_tap` / `perform_long_press` / `perform_drag` / `perform_swipe` 下沉至 SpringBoard `QOS_CLASS_USER_INTERACTIVE` 专用串行 HID 派发队列，同时将旧 Task 10 `performTouchFromRawData` 纳入同一串行队列消除 `eventsToAppend`/`ioSystemClient` 并发竞争；
  - 内置横屏 `ori=3/4/2` 自动逆旋转到竖屏物理坐标、`curve="linear"|"ease_out"`、`15s` 总时长上限、0 μA 息屏自动唤醒及 `@finally` 必补 `TOUCH_UP`。
- **2GB 机型内存治理、进程状态、白名单清后台、带回显 Shell 与 AX 增强**：
  - `iossfp-ocr-worker` 在 ≤2.5GB 机型自动采用 `320 MiB` 默认上限（大内存机型 `512 MiB`，支持 `IOSSFP_WORKER_MAX_MB` 及运行时 `trim_worker_memory` 动态调参），新增 `trim_worker_memory` / `get_worker_stats` 主动释放帧、模板与 ncnn 内存池；
  - Task 51 新增 `get_process_state`、`list_running_apps`、`clear_background_apps(whitelist=...)`、`run_shell_capture(command, timeout_ms, max_output_bytes)`；Task 11 `switch_to_app` 透出真实启动非零错误码；
  - Task 32（`legacy` / `visible2095`）响应固定附带当前 `orientation`，并支持可选 `build_geometry_tree=True` 在零额外 AX IPC 开销下按 `frame` 几何包含重建虚拟层级；Python SDK 公开方法扩充至 **96 个**，单测扩充至 **260 项**。

### v30.3 真机实测修复：24h 硬件级 0 μA 纯黑面板断电 + 触控瞬时唤醒窗 + Socket 背压修复（2026-12-26，版本 `1.0.2-sfp39-blackout20261226`）

- **真 0 μA 硬件面板断电（`IOMobileFramebufferRequestPowerChange`）**：iOS 15.8.8（iPhone 7）实测发现单独设置 `DisplayBrightnessFactor=0` 仍保持 `~99 μA` 微亮，且开启自动亮度（`DisplayBrightnessAuto=1`）会在 2 秒内将 `BKSDisplayBrightnessSet(0)` 自动拉回。新版在进入 `set_blackout(True)` 时先保存并关闭 `DisplayBrightnessAuto=0`、将 `DisplayBrightnessFactor=0` 且亮度置 `0.0`，再通过 `iossfp-runner`（`set_panel_power` 独立串口队列，优先直调并回退免密 `sudo -n iossfpb --panel-power 0|1|cycle`）调用 `IOMobileFramebufferRequestPowerChange(fb, 0)` 直接将物理背光归零至 `0 μA`，并在 3 秒守护定时器中持续监测 `AppleARMBacklight.BrightnessMicroAmps` 防回弹。
- **黑屏触控防丢点窗口（`zxBlackoutBeginInput` / `zxBlackoutEndInput`）**：真机实测确认纯 `0 μA` 断电时单次点击会被 `backboardd` 丢弃；在 `Touch.xm`（首次触下唤醒、多帧滑动零开销、全指抬起 0.45s 后重新断电并立即核验归零）与 HID 文字输入外包裹瞬时面板唤醒窗（+250ms 唤醒数字化仪，期间保持 `~51 μA` 最低背光不刺眼），同时支持 `set_blackout(True, wake_on_touch=False)` 按需控制；`iossfp-runner` 退出（`SIGTERM`/`SIGINT`）与用户态重启前均自动恢复面板供电。
- **修复 `SocketServer.xm` 高并发背压解除卡死**：原 `zxMaxQueuedCommands=8` 触发 `state.paused=YES` 后，恢复 `kCFStreamEventHasBytesAvailable` 未主动排空内核缓冲区已到达字节（`CFReadStreamHasBytesAvailable`），导致黑屏快速多帧滑动（>8 帧）偶发挂起；现将队列上限提升至 `32`（恢复阈值 `16`）并在解除暂停时立即排空可读字节，彻底消除高并发帧卡死。
- **编译期内置 `iossfp-runner/entitlements.plist`**：为 `iossfp-runner/Makefile` 新增 `iossfp-runner_CODESIGN_FLAGS = -Sentitlements.plist`（含 `com.apple.private.iomfb.set-block` 与 `IOMobileFramebufferUserClient`），彻底解决手机端未安装 `ldid` 时守护进程缺失 IOKit/IOMFB 权限的问题。

### v30.2 真机实测修复：24h 息屏纯黑背光归零（CoreBrightness `DisplayBrightnessFactor=0`，2026-12-26，版本 `1.0.2-sfp37-blackout20261226`）

- 修复 iOS 15 机型 `SBBacklightController._brightnessSystemClient` 为空导致回退亮度条归零（微亮 `86 μA` 且 2 秒后被自动亮度重新拉亮）的问题：[DeviceControl.mm](pccontrol/DeviceControl.mm) 直接加载 `CoreBrightness.framework` 实例化 `BrightnessSystemClient`，以纯 `NSNumber` 设置 `DisplayBrightnessFactor = @0`（避开 `DisplayBrightnessFactorWithFade` 传字典导致 iOS 15 `backboardd` `CBColorModuleiOS` 崩溃的坑），同时挂起 2 秒轻量防回弹守护并在 `get_screen_state` 透出实时 `backlight_microamps`。

### v30.1 真机实测修复：ncnn 显式内存池自动回收 + `sudoers.d/zz-iossfp`（2026-12-26，版本 `1.0.2-sfp35-ncnnmem20261226`）

- **`iossfp-ocr-worker` 驻留内存直降（`ocrworker/PaddleOCR.mm`）**：关闭 `use_local_pool_allocator`，改为显式持有 `ncnn::PoolAllocator blob_pool / workspace_pool`（按声明顺序保证 `det/rec` 先于分配器析构），在每次 Det 完成及 `recognize:` 返回（含异常 RAII 守卫）时调用 `clearPools()`，立即释放 ~250–300 MB 瞬态特征图 slab，避免多 ROI 混用时在 2 GB 老机上叠加驻留触发 Jetsam。
- **修复 Dopamine `sudo -n iossfpb` 被 `procursus` 覆盖（`layout/DEBIAN/postinst*`）**：将 sudoers drop-in 文件由 `iossfp` 更名为 `zz-iossfp`（确保排在 `procursus` 之后触发 last-match-wins），并同时写入 `/var/jb/usr/bin/iossfpb` 与 `readlink -f` 解析后的真实路径，彻底恢复免密执行 `--smc-charge` / `--sbreload` / `--userspace-reboot`。

### v30 离线 OCR 引擎升级：ONNX Runtime (FP32) → Tencent/ncnn 20261020 (CPU FP16)（2026-12-26，版本 `1.0.2-sfp34-ncnn20261226`）

- **PP-OCRv5 Mobile 模型无损迁移至 ncnn FP16**：
  - 使用 PNNX 20261020 将原有 PP-OCRv5 Mobile（18,385 字字典）`det.onnx` + `rec.onnx`（共 21.36 MB）转换为动态宽高 FP16 模型 `det.ncnn.{param,bin}`（2.38 MB）+ `rec.ncnn.{param,bin}`（8.26 MB），总模型体积缩减至 **10.64 MB**，保留动态 Det/Rec 分辨率及内置末尾 `Softmax`。
  - 实测 6 张真实 iPhone 截图（211 行中英数字文本）对照原 ORT FP32 黄金基线：核心中文/数字/任务项识别保持高度一致，零 NaN/Inf、零乱码、零坐标错位；同步验证 `128×128` 至 `1024×512`（Det）及 `48×320` 至 `48×2048`（Rec）动态维度全部通过。
- **纯 CPU thin `arm64` `libncnn.a`（零 Metal/CoreML/Vision/libomp）**：
  - 基于 Tencent/ncnn `20261020` 源码在 macOS iOS SDK 编译纯 CPU 静态库（`NCNN_VULKAN=OFF`、`NCNN_OPENMP=ON`、`NCNN_SIMPLEOMP=ON`、`DEPLOYMENT_TARGET=13.0`、`ARCHS=arm64`），删除旧 24.35 MB `libonnxruntime.a` 及 ORT 头文件，保留 `libopencv_core.a` / `libopencv_imgproc.a` 零改动。
- **`ocrworker/PaddleOCR.mm` 零契约破坏替换**：
  - 配置 `num_threads=2`、`use_vulkan_compute=false`、`use_fp16_packed/storage/arithmetic=true`、`lightmode=true`（充分利用 Apple A 系列 ARMv8.2+ FP16 NEON 并及时释放中间 blob 降低 Jetsam 风险）。
  - 保留原有 BGR 归一化均值/方差、Rec 归一化后右侧 `0.0f` 精确填充、`ClipperOffset(1.5)` 与退化框保护、每请求 5 资源 SHA-256 校验；`provider` 升级为 `"ncnn-cpu-fp16"`、`runtime` 为 `"ncnn-20261020"`。
  - 上层 `pccontrol/PaddleOCRBridge.m`、`ocrworker/main.mm`、`ocrworker/TemplateMatchCV.mm`、TCP 6000 协议与 Python SDK 均保持零改动。
- **构建与 CI 审计强化**：
  - 同步更新顶层 `Makefile`、`ocrworker/Makefile`、`ocrworker/verify_package.py`（6 资源校验）、`ocrworker/check_paddle_binaries.py`（纳入 CI Rootless & Roothide 双包自动化 Mach-O/符号审计）、`dependencies.lock.json` 与 `tests/test_paddle_package_layout.py`。

### v29 电池防鼓包保护（SMC `CHTE`）+ 温控/健康遥测 + 无密码锁屏直解 + 安全自愈重启（2026-12-25，版本 `1.0.2-sfp33-health20261225`）

- **电池防鼓包保护（SMC `CHTE`）与温控守护（`iossfp-runner/DeviceHealth.{h,m}`、`iossfp-binary/main.mm`、`layout/DEBIAN/*`）**：
  - 动态桥接 `IOKit`（`AppleSmartBattery` / `AppleSMC`），支持通过 `CHTE` 控制滞回充电区间（默认关闭，开启后 `50%–80%`）与温控阶梯（`40°C` 暂停充电 / `43°C` 轻度限频 / `45°C` 请求 SpringBoard 息屏 / `37°C` 自动恢复）。
  - 为 `iossfp-runner` 与 `iossfpb` 补齐 `com.apple.private.applesmc.user-access` / `AppleSMCClient` 等权限签名，普通 `mobile` 进程无法直接写 SMC 时自动回退免密 `sudo -n iossfpb --smc-charge <0|1>`。
  - **三道安全释放保险**：`iossfp-runner` 收到 `SIGTERM`/`SIGINT`、`safe_reboot("userspace")` 执行前、以及 `.deb` 卸载（`prerm` `remove|purge`）时均强制写 `CHTE=0` / `CHIE=0` 恢复正常充电。
  - iOS App「设置 → 脚本」新增 **「电池防鼓包保护（50%–80%）」** 开关与 **「设备健康状态」** 实时查看入口。
- **设备健康遥测、进程内存排行与多周期性能采样**：
  - Task 51 新增 `get_device_health`（`status`/`history`/`alerts`，保留 24 小时分钟级曲线与 200 条告警，自动检测内存压力、低存储、高温、`JetsamEvent`/`panic` 与异常重启）、`configure_device_health`、`get_process_memory`（`proc_pid_rusage` 物理内存排行）与 `get_system_metrics`（CPU/GPU/内存/网卡吞吐/功耗/单进程指标）。
- **无密码锁屏直解与 Home 键回退（`pccontrol/DeviceControl.mm`、`Task.xm`）**：
  - `get_screen_state` 新增 `passcode_locked`（`SBLockStateAggregator.lockState & 2`）；新增 `unlock_screen` Action 与 Python 方法，对无密码锁屏直接调用 `SBLockScreenManager unlockUIFromSource:0 withOptions:` + `SBCoverSheetPresentationManager setCoverSheetPresented:NO`，检测到密码锁时立即报错拒绝盲试。
  - `wake_screen(go_home=..., unlock=True)` 同步升级为优先无密码直解；`press_home` 与 `wake_screen(go_home=True)` 在 HID Home 键分发失败或未切回桌面时自动回退 `UIApplication _simulateHomeButtonPressWithCompletion:`。
- **安全自愈重启（禁止硬重启保护越狱）**：
  - 新增 `safe_reboot(mode="sbreload"|"userspace")`：仅允许 `sbreload` 软重载或 `launchctl reboot userspace` 用户空间重启（后者经 `iossfpb --userspace-reboot` 先释放 SMC 限充），Python SDK 与原生端双重硬性拦截 `full`/`hardware` 硬件重启，防止 Dopamine 掉越狱。
- **Python SDK 与文档同步**：`IOSSFP` 新增 7 个方法（总计 **81 个公开方法**），新增 `tests/test_device_health.py` 单测套件并更新 [API_REFERENCE.md](API_REFERENCE.md)。

### v28 全面品牌独立化（`com.iossfp.*`）+ 免注入 HID 输入 + 设备控制中枢（Blackout/网络/VPN/弹窗）+ 声明式 XUI 与运行时 `show_ui`（2026-12-25，版本 `1.0.2-sfp32-iossfp20261225`）

- **全栈标识切换至 `IOS-SFP` / `com.iossfp.*`**：
  - 主包 `com.iossfp.platform`、App `iossfp.app`（`com.iossfp.app`）、守护进程 `iossfp-runner`（`com.iossfp.runner`）、视觉进程 `iossfp-ocr-worker`（`com.iossfp.ocr-worker`）、CLI `iossfpb`、数据目录 `/var/mobile/Library/IOS-SFP/`、系统共享目录 `/usr/share/iossfp/`、Python SDK 模块 `iossfp`（`from iossfp.client import IOSSFP` / `iossfp`）；仅在 App「设置 → 关于」弹窗中保留原开源项目致谢。
- **免注入 HID Unicode 输入与物理键扩展（`pccontrol/DeviceControl.{h,mm}`、`Task.xm`、`kbdtasktypes.py`）**：
  - `TASK_INPUT_TEXT (47)` 升级为优先发送 `IOHIDEventCreateUnicodeEvent`（UTF-16LE，`kZXUnicodeEncodingUTF16LE = 1`），零目标 App 注入即可在 Choicy 屏蔽 App / WebView / 游戏 / 系统弹窗中输入中英文与符号；不可用时自动回退 `appdelegate` 分布式通知。
  - `TASK_PRESS_KEY (48)` 新增 Consumer Page (`0x0C`) 物理键 `volume_up` (233)、`volume_down` (234)、`mute` (226)；Python SDK 新增 `press_volume_up` / `press_volume_down` / `press_mute` 并补全缺失的 `KEYBOARD_PASTE_FROM_CLIPBOARD = 5` 修复 `paste_from_clipboard()`。
- **SpringBoard 统一设备控制中枢（`TASK_DEVICE_CONTROL = 51`）**：
  - 15 个原生 action：`open_url`、`get_screen_state`、`set_blackout`（背光归零 + 阻止休眠，`Tweak.xm` 物理按键回调挂载 `音量+ - +` / `Home × 3` 紧急亮屏）、`wake_screen`、`get/set_brightness`、`get/set_volume`、`set_mute`、`get/set_network`（飞行模式 / Wi-Fi / 蜂窝数据）、`get_vpn_state` / `set_vpn`（`VPNPreferences.bundle` `VPNConnectionStore`）、`get_system_alert` / `dismiss_system_alert`（按需查询关闭 `SBAlertItemsController` / 顶层 `UIAlertController`，零全局 Hook）。
  - Python SDK 新增 20 个对应方法（含便捷封装 `set_airplane_mode` / `set_wifi` / `set_cellular` / `cycle_airplane_mode` / `list_vpns`）。
- **声明式 XUI（`ui.json`）+ JS Bridge + 运行时交互弹窗（`TASK_SHOW_UI = 52`）**：
  - 新增内置 iOS 风格渲染器 `layout/usr/share/iossfp/ui/xui_renderer.html`（16 类控件、`showWhen`、`app_picker`、`vpn_picker`、穿透截屏 `rect_picker` / `poscolor_picker`、快捷动作按钮）与完整开发示例 `Example-Scripts/XUI Schema Form.bdl/`。
  - `pccontrol/ScriptSettings.xm` 支持 `index.html` 与 `ui.json` 双形态，预注入 `window.iosSfpBridge.call(...)` 原生异步桥接，并新增 `zxPresentRuntimeUI` 实现 `device.show_ui(...)` 阻塞等待用户交互返回；同步打通 iOS App 脚本列表/更多菜单、`iossfp-runner/CloudUpdater.m` 热更新与回滚、`tools/release_script.py` 打包。
- **仓库整理与完整文档**：归档历史专项文档至 `docs/archive/`，移除陈旧示例与废弃脚本，重写 [README.md](README.md) 与 [API_REFERENCE.md](API_REFERENCE.md)（完整覆盖 25 个 HTTP 路由、TCP 6000 全任务与 74 个 Python SDK 方法）。

### v27 开放式脚本加密（`.sfb`）+ 双 TOFU（TLS CA + 公钥）+ 离线缓存 + 24h 常驻云更新 + PC 发版台（2026-12-20）

- **开放编译零内置密钥 + 双 TOFU**：移除编译期公钥/种子依赖，GitHub Actions 直接产出正式 Rootless/Roothide `.deb`；设备端留空 CA 路径即可自动探测自签 IP 证书链、校验 IP SAN 与有效期并弹窗确认锁定至 `server_ca.pem`（`probe_cert` / `trust_cert`），同步通过 `GET /api/updates/pubkey` 自动锁定 ECDSA P-256 发布公钥。
- **离线运行 + 24h 常驻与无感热更新**：`key_mode=1` 联网取 Key 后用本机 Keychain/设备根密钥密封缓存 `.key.enc`（支持断网/重启离线跑）；支持按脚本开关 **24h 常驻守护**（`daemon_mode`）、每 30 分钟后台预下载至 `.staging/` 并写 `.update_ready`、脚本安全点 `exit(75)` 触发原子切版与静默重启、2 次 10 秒闪退自动回滚并续跑、可选 **Respring 后自动恢复常驻脚本**、安装期 `migrate_settings_from` 自动迁移旧版 `settings.json`，以及单日 20 MiB 截断 + 48 小时日志清理。
- **发版工具与安全封口**：新增 PC 本地网页发版台（`tools/release_ui.py` + `start_release_ui.bat`，支持直接选择 VS Code 项目目录、保留相对资源路径、Windows Hyper-V 端口自动避让）、CLI（`tools/release_script.py`）、跨端向量 `tests/sfb_v1_vector.json` 与 macOS 原生测试 `tests/native/sfb_crypto_test.m`；完成 `get-task-allow` 移除、受保护包禁看禁下、6000 端口默认仅本机。详见 [CLOUD_UPDATE.md](CLOUD_UPDATE.md)。

### v26 透明模板 OpenCV 掩模匹配修复 + 控制台布局优化（2026-12-15，版本 `1.0.2-sfp31-masklayout20261215`）

- **透明模板掩模匹配修复（`ocrworker/TemplateMatchCV.mm`）**：带 alpha/外置 mask 模板跳过无掩模 1/2 灰度粗搜金字塔，避免透明像素解码为黑色导致粗搜失效；精搜对有纹理掩模改用 OpenCV 4.10.0 原生带掩模 `TM_CCOEFF_NORMED`（纯单色低方差抠图回退 `TM_CCORR_NORMED` + 彩色/灰度均值守卫 `|Δ|<=35`），消除白底误报；多尺度透明模板引入 `resizeWithAlphaMask` 归一化缩放防止黑边渗色。补充 `tests/test_opencv_template_match.py` 行为回归。
- **远程控制台布局重构（`app/iossfp/http/index.html`）**：图色/元素/脚本编辑视图按需扩展至 `1620px` 宽屏；元素工具拆分为双行配置栏与桌面三栏工作台（截图 / 元素树 / 详情与测点诊断）；图色工具重组为文字识别、交互模式与选区裁剪、拾色与找色、模板找图四张卡片并补充当前模式高亮；统一暗色表单与复选框排版、设备 3×2 状态格与脚本编辑器面板。
- **本地验证**：`source/tests` 全量单测 217 项通过（含 Node.js 控制台脚本校验、全中文标签检查与 OpenCV 掩模行为测试），待远程 CI 产出 Rootless/Roothide 双 `.deb` 后真机实测。

### v25 Batch A（AX 树优化）+ Batch B（截屏与 CV 优化）（2026-12-11，版本 `1.0.2-sfp30-batchab20261211`）

- **Batch A（AX 树抓取优化）**：Task 32 新增第 5 段可选 Base64 JSON 扩展参数，支持 `compactAttrs`（跳过 `windowContextId`/`displayId` 降低单节点 IPC）、`maxAttempts`（`1..4` 限制重试次数）与 `filter`（`{label?,identifier?,elementType?,role?,contains?,index?}` 原生流式过滤，命中即提前结束遍历）；新增前台关联 PID 原子缓存与失活清理，并在响应中返回 `elapsedMs`、`mainQueueWaitMs`、`filterMatched` 诊断字段。Python SDK `get_element_tree` / `find_tree_elements` 同步透传。
- **Batch B（截屏与 CV 模板匹配优化）**：`Screen.xm` 复用持久 IOSurface 并支持 `capturePhysicalBGRAInto:` 物理 BGRA 直读；`TemplateMatchCV.mm` 新增 worker 端按需 `cv::rotate` 旋转（`orientationMode`: `auto`/`portrait_fast`/`raw`）、延迟按需 ROI 颜色转换（`lazyConvert`）及与上一帧的平均灰度差分（`includeFrameDiff` / `diffRegion` -> `frameDiff`），响应新增 `orientation`、`captureMs`、`workerMs` 耗时拆分。Python SDK `match_templates` 同步支持上述参数并将默认 `timeout` 对齐为 25 秒。
- **构建与验证**：私有仓库 CI 构建已通过（Rootless 与 Roothide 双 `.deb` 产物已上传），本地合约与协议单测 216 项全过（含 `tests/test_batch_ab_v25.py`）。详细参数见 [接口参考](API_REFERENCE.md)。

### v18–v24 稳定性、零拷贝与控制台修复演进（2026-12-03 至 2026-12-07）

- **v24（`1.0.2-sfp29-dashboard20261207`）**：修复网页控制台横屏截图缩小与切屏后残留旧取点标记/元素树的问题；工具栏固定 340px、画面占剩余宽度，`screenPoint` 直接按 `img` 实际矩形与 `naturalWidth/naturalHeight` 换算。详见 [控制台横屏修复说明](docs/archive/DASHBOARD_LANDSCAPE_V24_20261207.md)。
- **v23（`1.0.2-sfp28-shm20261207`）**：修复 v22 直读 IOSurface 路径中 `IOSurfaceLock` 锁序与 GPU 瓦片缓存一致性缺陷导致的 `engine="opencv"` 随机漏检问题。详见 [IOSurface 锁序修复说明](docs/archive/IOSURFACE_LOCK_FIX_V23_20261207.md)。
- **v22**：Task 33 引入 `mmap` 共享内存零拷贝帧传输（`"ZXTS"`）、直读 IOSurface BGRA 截屏、worker 预热与客户端超时对齐（见 `tests/test_shm_zero_copy_v22.py`）。
- **v21**：将 `Screen.xm`（屏幕方向原子缓存）与 `PointCapture.inc` 中的主队列同步跳转改为有界异步 + 信号量限时，防止主线程阻塞引发级联卡死（见 `tests/test_bounded_main_hops_v21.py`）。
- **v20**：将全链路 `_AXAddAssociatedPid` 收口到主线程 `zxAssociatePIDOnMain` 串行执行，补充 SpringBoard 桌面 `hitTest` 兜底，并在控制台找图面板增加灰度选项（见 `tests/test_ax_associate_main_v20.py`）。
- **v19**：为 AX 树帧坐标增加 `isfinite` 清洗与 JSON 序列化异常兜底，完善 Task 34 局部叶节点超时与点选联动元素树（见 `tests/test_crash_guard_v19.py`）。
- **v18**：修复 SpringBoard 日志解析高 CPU 占用问题，并补充 JPEG 截图及 `POST /api/image/crop` 裁剪接口。

### v17 手机端原生 OpenCV 模板匹配引擎（复用 `iossfp-ocr-worker` + 模板缓存 + `frameId` 双槽位 + 批查 `items`，2026-12-03，版本 `1.0.2-sfp22-opencvmatch20261203`）

- 架构隔离：规避 `libopencv_*.a` 无 `arm64e` 切片的问题，在现有 `arm64` 常驻进程 `iossfp-ocr-worker` 中新增 `TemplateMatchCV.mm` 与 `"ZXTM"` 二进制帧协议（零新增静态库、懒加载不触碰 ONNX、`pccontrol` 保持 `arm64 arm64e` 全机型兼容）。
- 匹配加速：128 项 LRU 模板缓存（`stat` 校验 `mtime`+`size` 自动热更、预反预乘 BGR + 灰度 + 1/2 缩放图）、`cur`/`prev` 双槽位底图复用（`frameId` / `captureSlot`）、大 ROI 两级金字塔（1/2 灰度粗搜 Top-8 + 1x 精搜）、无透明走 `TM_CCOEFF_NORMED` + 彩色均值守卫（`<=35`）、含透明/外部 `mask` 走 `TM_CCORR_NORMED`。
- 协议与 SDK：Task 33 默认 `engine="opencv"`（保留 `engine="legacy_ssd"` 回退），新增 `frameId`、`captureSlot`、`items`（1..32 项独立区域/阈值/灰度批查）；`iossfp.client.match_templates` 透传上述参数并在 `touch`/`switch_to_app`/`kill_process` 自动清空 `_last_frame_id`。

### v16 修复 Task34 后台线程调用 `AXFrontBoardFocusedAppPID` 触发 SpringBoard Safe Mode（2026-12-03，版本 `1.0.2-sfp21-task34mainpid20261203`）

- 根因（iPhone OS 15.8.8 `SpringBoard-2026-12-03-133419.ips`）：`AXFrontBoardFocusedAppPID` 内部调用 `-[FBSDisplayLayoutPublisher currentLayout]`，带 `dispatch_assert_queue(main_queue)` 强断言；v15 在 `com.iossfp.task34.worker` 后台队列直接调用 `r->focused()` 触发 `EXC_BREAKPOINT (SIGTRAP)` 进入 Safe Mode。
- 修复：将 `PointCapture.inc` 中全部 3 处 `r->focused()`（`zxPointResolveForegroundPID` 以及直连/重试后的诊断采样）全部收口到主线程 `dispatch_sync(dispatch_get_main_queue(), ...)` 执行，同时保持跨进程 `AXUIElement` 命中与属性读取继续在 `com.iossfp.task34.worker` 后台队列执行。

### v15 Task34 指定位置取元素稳定性修复 + 控制台测点测试面板（2026-12-03，版本 `1.0.2-sfp20-task34point20261203`）

- **Task34 原生负值报错修复（`-25202`/`-25204`/`-25215`/`3411`/`3412`）**：
  - 将 `PointCapture.inc` 的跨进程 AX IPC 移出 SpringBoard 主线程，改由独立串行队列 `com.iossfp.task34.worker` 执行（仅在缺少 focused PID 时短切主线程查一次前台进程），消除主线程拥堵导致的 `3411` 排队超时；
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
5. 根据 `D:\codex_data\ajjl\hy\脚本.txt` 最终覆盖的 `FLOW`，实际入口只有 `click_zgd → scan_more`。新增 [横向批量扫描 helper](layout/usr/share/iossfp/python/iossfp/batch_scan.py)，组合已有模板匹配、AX 容器定位、分段横扫、按模板索引与容器相对 X 去重、回切、横向查找领取入口和关闭后消失验证。`app_timeout=8` 限制应用回切调用，`scan_timeout=45` 单独限制每批任务扫描和领取入口横扫；调用时使用实际存在的设备端 PNG 路径；MQ 的 `Attachment:` URI 与深层 XPath 不直接兼容，仓库与给定脚本目录均未找到原脚本引用的 `ys_g.png`。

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

`third_party/paddleocr/runtime/ios/` 存放纯 CPU thin `arm64` 的 `libncnn.a`（`Tencent/ncnn 20261020`，`NCNN_VULKAN=OFF`、`NCNN_OPENMP=ON`、`NCNN_SIMPLEOMP=ON`、`minos=13.0`、零外部 `libomp`/Metal/CoreML）与 OpenCV 4.10.0（`core` / `imgproc`）静态库，构建链接由 [ocrworker/Makefile](ocrworker/Makefile) 指向这里。

| 文件（相对仓库根目录） | 字节 | SHA256 |
| --- | ---: | --- |
| [`third_party/paddleocr/runtime/ios/lib/libncnn.a`](third_party/paddleocr/runtime/ios/lib/libncnn.a) | 6,564,272 | `db12a0854193a685590bbd56ea578053ecd0158d4cea9cb755c03d6c475770f2` |
| [`third_party/paddleocr/runtime/ios/opencv/lib/libopencv_core.a`](third_party/paddleocr/runtime/ios/opencv/lib/libopencv_core.a) | 3,728,136 | `23cf0b4fa662f341f9300df1d88c9da2dc20f786d442fa5607ed071dde4ae095` |
| [`third_party/paddleocr/runtime/ios/opencv/lib/libopencv_imgproc.a`](third_party/paddleocr/runtime/ios/opencv/lib/libopencv_imgproc.a) | 4,165,624 | `c79b666f813ad3fee10ebcae98b7016079098814645304881c450fb942bebf54` |

ncnn 头文件位于 `third_party/paddleocr/runtime/ios/include/ncnn/`（含 `net.h`）；OpenCV 的完整安装头文件树位于 `third_party/paddleocr/runtime/ios/opencv/include/opencv4/opencv2/`（含 `core.hpp` 和 `imgproc.hpp`）。顶层 [Makefile](Makefile) 以 `include/ncnn/net.h` 是否存在决定是否将 `ocrworker` 纳入构建；现在这个条件已满足。

## 模型资源与验证状态

`third_party/paddleocr/models/` 存放由 PNNX 20261020 转换的 PP-OCRv5 Mobile FP16 动态模型（保留 18,385 字 `dictionary.json`，总模型体积 **10.64 MB**，全部通过 `sha256.json` 校验）：
- `det.ncnn.param`（23,386 B，`cc0cd8ca6fe80e008f73e7657052584db25c193cd78c031ccca041a42f70db71`）与 `det.ncnn.bin`（2,357,216 B，`6ac1844ccec3a93922bf7aa5126e940cfa9ea11e53e38b2ad169166e3ebf50bc`）
- `rec.ncnn.param`（19,336 B，`b9b7fad88fc6aaa381beeb121e1afdb9646ca25b8abfb873f07a0e38c3cf3e54`）与 `rec.ncnn.bin`（8,242,276 B，`00f47fd50354e882005a56e8ae5307fbcde76ccd2fcfc3bd45eba53cfd40bce4`）
- `dictionary.json`（129,173 B，`43308a883b3ec2c074b97515e392ad1c4c18b227abfffbd0030fc163dcdd4477`）
