# v23 修复说明：直读 IOSurface 截屏锁序与缓存一致性缺陷（sfp28）

- **版本**：`1.0.2-sfp28-shm20261207`
- **日期**：2026-12-07
- **基准提交**：`14226c0a23fcf69915db1b5544301cd41c34f88c`（v22b）
- **影响范围**：`POST /api/image/matches`（以及底层 Task 33 `engine="opencv"` 实时截屏找图链路）

---

## 1. 现象与实机复现数据

在真机 `192.168.1.119:8080` 静止画面上，对同一模板 `hy_batch.bdl/x.png`、同一 ROI `[344, 219, 55, 1030]`、同一阈值 `0.92` 执行连续查找，发现 `engine="opencv"` 存在约 50% 概率的随机漏检，而同屏 `engine="legacy_ssd"` 100% 稳定命中。

### 1.1 同屏交替 A/B 对比（10 组连续请求，`gray=False`）

| 序号 | `engine="opencv"`（走 `capturePortraitBGRAInto:`） | `engine="legacy_ssd"`（走 `createScreenShotCGImageRef`） |
|---|---|---|
| #01 | `fid=271` **MISS** | `0.9279@363,984` |
| #02 | `fid=272` **MISS** | `0.9279@363,984` |
| #03 | `fid=273` **MISS** | `0.9279@363,984` |
| #04 | `fid=274` **MISS** | `0.9279@363,984` |
| #05 | `fid=275` `0.9783@363,984` | `0.9279@363,984` |
| #06 | `fid=276` `0.9783@363,984` | `0.9279@363,984` |
| #07 | `fid=277` **MISS** | `0.9279@363,984` |
| #08 | `fid=278` `0.9783@363,984` | `0.9279@363,984` |
| #09 | `fid=279` **`0.9665@363,984`**（分数残缺） | `0.9279@363,984` |
| #10 | `fid=280` `0.9783@363,984` | `0.9279@363,984` |

### 1.2 辅助排除证据

1. **排除色差守卫**：开启 `gray=True` 仍出现 6/10 漏检。
2. **排除金字塔与 ROI 边界**：改为全屏 `region=[0, 0, 750, 1334]`、`threshold=0.90`、`gray=True` 连续 6 次，仍有 3/6 漏检。
3. **确认帧内容未刷全**：将阈值降至 `0.01`（`gray=True`）连续 10 次，仍有 7/10 返回空匹配；对漏检帧（如 `fid=263`）立即用同一 `frameId` 反查全屏，全屏最高分仅 `0.5444@101,903`，说明该帧被写入共享内存时目标区域的 GPU 瓦片尚未同步到 CPU 可见内存。

---

## 2. 根因分析

根因位于 `pccontrol/Screen.xm` 的 `+capturePortraitBGRAInto:capacity:width:height:`（v22 新增的直读 IOSurface 路径）：

```objc
// v22 缺陷代码
if (IOSurfaceLock(screenSurface, 0, NULL) != KERN_SUCCESS) {
    CFRelease(screenSurface);
    return NO;
}
CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);

const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(screenSurface);
// 直接 memcpy(dest, base, needed)
IOSurfaceUnlock(screenSurface, 0, NULL);
```

1. **锁时机错误**：在 `CARenderServerRenderDisplay` 触发 WindowServer/GPU 渲染**之前**就调用了 `IOSurfaceLock(screenSurface, 0, NULL)`，渲染完成后**没有**重新以只读方式加锁同步，直接 `memcpy` 裸读虚拟地址。
2. **ARM64 缓存与写围栏不同步**：按照 IOSurface 内存模型，GPU/外部服务写入期间 surface 不应处于 CPU 锁定态；写入结束后必须调用 `IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL)`，内核才会等待 GPU 写围栏（fence）完成并使 CPU 缓存行失效。否则 `memcpy` 会读到半刷新或未刷新的旧零页，表现为随机漏检或分数残缺（如 `0.9783` 掉到 `0.9665`）。
3. **`legacy_ssd` 为何不受影响**：`createScreenShotCGImageRef` 返回由 IOSurface 包装的 `CGImageRef` 并先解锁，随后 `zxRGBA` 调用 `CGContextDrawImage` 时由 CoreGraphics 在渲染完成后执行正确读锁同步，因此 10/10 稳定命中。

---

## 3. 修复改动

### 3.1 核心代码修复（`pccontrol/Screen.xm`）

将 `IOSurfaceLock` 移至 `CARenderServerRenderDisplay` 之后，并对 `IOSurfaceLock` 与 `IOSurfaceUnlock` 对称传入 `kIOSurfaceLockReadOnly`（`uint32_t` 值 `1`）：

```objc
    CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);

    // Lock read-only after GPU/WindowServer rendering completes so the kernel
    // waits for the IOSurface write fence and invalidates CPU cache lines.
    const uint32_t readOnly = 1; // kIOSurfaceLockReadOnly
    if (IOSurfaceLock(screenSurface, readOnly, NULL) != KERN_SUCCESS) {
        CFRelease(screenSurface);
        return NO;
    }

    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(screenSurface);
    ...
    IOSurfaceUnlock(screenSurface, readOnly, NULL);
```

### 3.2 变更文件清单

| 文件 | 变更内容 |
|---|---|
| `pccontrol/Screen.xm` | 修正 `capturePortraitBGRAInto:` 锁序为“先渲染、后只读加锁、拷贝、对称只读解锁” |
| `control` | 版本号升级为 `1.0.2-sfp28-shm20261207` |
| `pccontrol/control` | 版本号升级为 `1.0.2-sfp28-shm20261207` |
| `tests/test_ios_sfp_branding.py` | 同步版本号断言至 `1.0.2-sfp28-shm20261207` |
| `tests/test_shm_zero_copy_v22.py` | 新增锁序契约断言：验证 `CARenderServerRenderDisplay` 早于 `IOSurfaceLock(..., readOnly, NULL)` 及 `IOSurfaceUnlock(..., readOnly, NULL)` |
| `IOSURFACE_LOCK_FIX_V23_20261207.md` | 本次问题复现、根因、修复与验收说明文档 |

---

## 4. 验证与验收标准

1. **本地契约单测**：
   - `python -m unittest tests/test_shm_zero_copy_v22.py tests/test_ios_sfp_branding.py` 全部通过。
2. **CI 构建**：
   - 提交至分支 `codex/visible2095-c-ax-diagnostics` 并触发 GitHub Actions 构建，产出 `com.iossfp.platform_1.0.2-sfp28-shm20261207_rootless.deb`。
3. **真机回归验收**（安装新 deb 并重启 SpringBoard 后）：
   - 对同一静止画面连续执行 20 次 `POST /api/image/matches`（`engine="opencv"`, `templates=[{"script":"hy_batch.bdl","name":"x.png"}]`, `region=[344,219,55,1030]`, `threshold=0.92`, `gray=False`）。
   - **通过标准**：20/20 命中，坐标与分数稳定一致（预期 `0.9783@363,984`），0 次漏检、0 次分数残缺。
