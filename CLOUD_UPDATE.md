# IOS-SFP 脚本加密（`.sfb`）、离线运行与 24 小时常驻云更新指南

本方案面向 **“GitHub 公开编译开放平台 + 脚本加密防小白 + 支持离线运行 + 24 小时常驻挂机”** 设计，配套服务端为 `servers_v2`（Ubuntu 20.04 LTS）。

---

## 一、核心设计特性

1. **零内置密钥（100% 公开 GitHub 编译）**
   - 公开编译出的 Rootless / Roothide `.deb` 中**不包含任何私钥、对称密钥或内置种子**，任何人都可直接用公开 Actions 产物运行加密脚本。
   - **公钥采用 TOFU（首次绑定并锁定）**：手机在 App 设置页保存服务器地址时，自动调用 `GET /api/updates/pubkey` 拉取发布者的 ECDSA P-256 公钥并写入 `cloud_update.plist` 锁定；后续更新不再自动覆盖（换密钥时可在设置页主动点“重置并重新绑定公钥”）。
2. **明文 `.py` 不落盘**
   - 源码加密打包进 `payload.sfb`（`AES-256-CBC + HMAC-SHA256` Encrypt-then-MAC + `ECDSA P-256` 签名），全部使用 iOS 公开系统库（`CommonCrypto` + `Security.framework`）。
   - `zxtouch-runner` 原生验签解密后通过匿名管道 `fd=3` 将内存 ZIP 喂给 `python3 -I -B -u`，写完立刻 `memset_s` 清零内存，磁盘不产生 `.py` 和 `__pycache__`。
3. **支持离线运行，且拷到别的手机解不开**
   - `key_mode=1`（默认）：手机首次安装或联网更新时，自动向 `servers_v2` 的 `/unlock` 拿 32 字节内容密钥，用**本机 Keychain（`AfterFirstUnlockThisDeviceOnly`）与 `device_id` 派生的设备根密钥**加密密封存入 `<bundle>/.key.enc`（权限 `0600`）。
   - 之后即使**断网、服务端维护或手机重启后无网冷启动**，也能用本机密封缓存直接解密运行；如果别人把 `.bdl` 文件夹拷给另一台手机，因没有原机设备根密钥且无账号权限，无法解开。
   - 一旦恢复联网发现账号被停用（`401`）或该版本被停用（`410`），立刻擦除 `.key.enc` 并停止运行。
4. **24 小时常驻守护 + 无感热更新 + 防砖自动回滚**
   - **按脚本开启 24h 常驻**：在 App 脚本列表点击受保护脚本 → 开启 **“24h 常驻守护”**（记录在 `script_play_settings.plist`，云更新不覆盖）。
   - **后台静默预下载 + 优雅热重启**：24h 运行期间每 30 分钟（`poll_interval_sec`，默认 1800 秒，断网静默跳过）检查一次清单；有新版时下载到 `.staging/` 验签、预取离线密钥，并写入 `<bundle>/.update_ready` 标记，**不粗暴打断正在执行中的任务**。
   - 业务脚本在安全检查点检测到 `.update_ready` 后主动 `sys.exit(75)`，`zxtouch-runner` 立刻原子切换新版并**静默重启**（不弹设置页、不弹结束弹窗，保留 `settings.json`）；若发版标记了 `--force` 且脚本 10 分钟未主动退出，到期后强制切换重启。
   - **崩溃退避与回滚续跑**：常驻脚本非用户手动停止异常退出时，按 `5s → 15s → 30s` 退避自动重拉；若刚更新的新版连续 2 次在 10 秒内快速闪退，自动还原 `.prev/`（含旧版 `.key.enc`）并自动拉起健康旧版继续 24h 运行。
   - **Respring 自动恢复（可选）**：设置页支持开关 **“Respring 后自动恢复常驻脚本”**（默认关闭），开启后 SpringBoard 重启 10 秒自动静默拉回中断前的常驻脚本。
   - **24h 日志保护**：复用当天日志句柄、跨零点自动切新文件、单日上限 20 MiB 自动截断、每小时自动清理 48 小时前的旧日志。

---

## 二、本地网页发版台（推荐，无需命令行、无需手动打 `.bdl`）

双击仓库根目录的 [start_release_ui.bat](start_release_ui.bat)（或运行 `python tools/release_ui.py`），浏览器自动打开 `http://127.0.0.1:8765`：
1. **密钥与 IP 证书页**：一键生成 ECDSA P-256 发布密钥（将 `sfb_public_key.pem` 上传到 Ubuntu `/opt/sfp-v2/release_pub.pem`），以及纯 IP 服务器专用的 **自建 Root CA + 395 天 IP SAN HTTPS 证书**（`root-ca.pem` 发给手机填入 `ca_cert_path`）。
2. **一键加密发版页**：直接选择 VS Code 脚本项目目录（如 `D:\codex_data\IOS-SFP\hy_batch_v5`）→ 点“预览打包清单”确认自动排除 `tests/docs/README.md` → 点 **“一键加密并发布”**，自动完成加密、验签、增量上传与 `build_code + 1`；支持填写 `migrate_settings_from` 让新脚本自动继承 v4 的 `settings.json`。
3. **线上版本管理页**：查看已发布版本，一键停用/恢复。

### 命令行发版方式（等价于发版台）

### 1. 开发者电脑生成发布密钥对

```bash
python tools/release_script.py keygen --out keys
```

会生成：
- `keys/sfb_signing_key.pem`：ECDSA P-256 签名私钥（**离线妥善保管，严禁提交 Git**）
- `keys/sfb_public_key.pem`：发布公钥 PEM → **上传到 Ubuntu 服务器的 `/opt/sfp-v2/release_pub.pem` 并配置 `SFP2_RELEASE_PUBKEY`**
- `keys/sfb_public_key.b64`：65 字节未压缩 X9.63 公钥 Base64（备用）

### 2. 打包、校验并增量发布第一个脚本

```bash
python tools/release_script.py pack ./MyScript.bdl \
  --script-id hy_batch \
  --version 1.0.0 \
  --build 1 \
  --channel stable \
  --min-platform 1.0.2-sfp31 \
  --name "主业务脚本" \
  --changelog "首个加密云更新版本" \
  --keys keys \
  --out dist/hy_batch_1

python tools/release_script.py verify dist/hy_batch_1 --keys keys

# Windows PowerShell 设置密码环境变量后增量上传并发布
$env:SFP_PASSWORD = "管理员密码"
python tools/release_script.py publish dist/hy_batch_1 \
  --server https://your-domain.example \
  --user admin
```

> 若局域网使用自签证书测试（如 `https://192.168.1.90:19065`），追加 `--cafile path/to/server-cert.pem`。

---

## 三、业务脚本适配（仅需 5 行代码）

1. **读取用户设置**（原有写法无需改动）：
   ```python
   import json
   from pathlib import Path

   BUNDLE = Path(__file__).resolve().parent
   settings = json.loads((BUNDLE / "settings.json").read_text(encoding="utf-8"))
   ```
2. **读取模板图片**（同时兼容明文调试与加密云包）：
   ```python
   import os
   from pathlib import Path

   ASSETS = Path(os.environ.get("ZX_ASSETS_DIR") or Path(__file__).resolve().parent)
   tpl = ASSETS / "tslj.png"
   ```
3. **24h 常驻协作式热更新检查点**（推荐在每轮大循环/账号切换空隙调用）：
   ```python
   import os, sys

   UPDATE_READY = os.environ.get("ZX_UPDATE_READY_PATH")
   RELOAD_CODE = int(os.environ.get("ZX_RELOAD_EXIT_CODE", "75"))

   def check_hot_reload():
       if UPDATE_READY and os.path.exists(UPDATE_READY):
           # 在此处保存进度/收尾后退出，zxtouch-runner 会立刻切新版并无缝拉起
           sys.exit(RELOAD_CODE)
   ```

---

## 四、手机端冷启动与使用步骤

1. **安装公开编译的 `.deb`**（Rootless 或 Roothide）并 Respring。
2. **配置云更新并自动锁定证书与公钥（双 TOFU）**：
   - 打开 `IOS-SFP` → **设置** → **云更新配置**，填好 `https://你的IP或域名`、设备账号密码、通道 `stable`，**CA 路径留空** → 点 **保存**。
   - 若服务器使用自签 IP 证书，App 会自动探测服务器证书链并弹出链尾 CA 的 SHA-256 指纹，点 **「信任并锁定」** 后自动保存至 `/var/mobile/Library/ZXTouch/config/tweak/server_ca.pem`（权限 `0600`）并自动锁定 `/api/updates/pubkey` 发布公钥，全程无需手动往手机传证书文件；若希望手工指定 CA，也可在 CA 路径栏填入手机上的 `.pem`/`.crt` 绝对路径。
3. **导入云脚本**：
   - 点 **设置** → **云端脚本导入** → 选目标脚本（首次自动拉齐 `payload.sfb`、`ui.zip`、`.assets/` 并预取密封本机离线密钥 `.key.enc`）。
4. **开启 24h 常驻守护（按脚本）**：
   - 在脚本列表点击该受保护脚本 → 点 **“24h 常驻守护：已关闭（点击开启）”**，标题出现 `[24h]` 标识。
   - 如需 Respring 后也自动拉回，在 **设置** 中打开 **“Respring 后自动恢复常驻脚本”**。
5. **批量冷启动多台手机**：
   - SSH 下发预填好的 `/var/mobile/Library/ZXTouch/config/tweak/cloud_update.plist`（权限 `0600`），再在手机本机执行一次 `TASK_CLOUD_SYNC (50)` 安装命令：
     ```bash
     B64=$(printf '{"action":"install","script_id":"hy_batch","name":"主业务脚本","channel":"stable"}' | base64 | tr -d '\n')
     printf '50%s\r\n' "$B64" | nc 127.0.0.1 6000
     ```

---

## 五、安全封口清单

- 移除 `zxtouch/app-entitlements.plist`、`layout/DEBIAN/postinst`、`layout/DEBIAN/postinst-roothide` 中的 `get-task-allow`。
- 受保护 `.bdl` 在 App 脚本列表禁止打开目录浏览和源码编辑器；远程控制台（8080）`/api/download` 和 `/api/assets` 对受保护包返回 `403`。
- 端口 6000 默认仅允许 `127.0.0.1` 访问；局域网联调时在 App **设置** 打开 **“允许远程 6000 端口”**（`allow_remote_socket`）。
