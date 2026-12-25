# 手机端脚本设置页与声明式 XUI（`ui.json` / `show_ui`）

每个 `.bdl` 脚本包支持两种设置页写法（按优先级二选一）：

1. **自定义 HTML**：放 `index.html` + `settings.js`（完全自由定制布局）。
2. **零前端代码声明式 `ui.json`（推荐）**：只需放一份 `ui.json`，底座自动用内置 iOS 原生风格渲染器 `/usr/share/iossfp/ui/xui_renderer.html` 渲染表单，并把结果写入 `settings.json`（完整例子见 `Example-Scripts/XUI Schema Form.bdl/`）。

存在 `index.html` 或 `ui.json` 时，手机端的脚本列表、悬浮面板、快捷指令或 TCP 任务 19 开始运行前会先显示该设置页；取消则不运行。没有设置页的包维持原来的直接运行方式。悬浮面板的脚本行有独立设置图标，App 脚本列表的更多菜单有“脚本设置”按钮；这两个入口仅保存设置，不启动脚本。

## 1. 声明式 `ui.json` 支持的组件

在 `groups[].items[]`（或顶层 `items[]`）中按 `type` 声明：
- 基础控件：`switch`、`text`、`password`、`number`、`textarea`、`select`、`radio`、`segment`、`multiselect`/`checkbox`、`ordered`（多选可拖拽/上下调顺序）、`list`（可增删列表）、`slider`、`stepper`、`date`/`time`/`datetime`、`static`/`titlevalue`、`image`
- 原生能力选择器（通过内置 JS Bridge 实时读取手机信息）：
  - `app_picker`：弹出可搜索的手机已安装应用列表，选中填入 Bundle ID（支持 `multiple: true`）
  - `vpn_picker`：读取系统「设置 → VPN」列表供选择
  - `rect_picker`：自动隐藏设置页 180ms 截取真实底层屏幕，手指在画布上拖框，直接回填物理像素 `[x1, y1, x2, y2]`
  - `poscolor_picker`：截取真实底层屏幕，点选获取物理坐标 `(x, y)` 与 `#RRGGBB` / RGB 颜色
- 快捷动作按钮：`button`（支持 `action`: `paste_clipboard` / `copy_settings` / `import_clipboard_json` / `reset_defaults` / `custom`）
- 动态显隐：任意分组或控件可配 `"showWhen": {"key": "某字段", "equals": true}`

## 2. 设置页内置原生桥接（`window.iosSfpBridge`）

所有设置页（包括自定义 `index.html`）加载前，底座都会自动注入 `window.iosSfpBridge.call(method, params)`（返回 Promise）：
- `list_apps`、`list_vpns`、`screenshot`、`get_clipboard`、`set_clipboard`、`get_device_info`、`reset_settings`、`cancel`

```javascript
const { apps } = await window.iosSfpBridge.call('list_apps');
const shot = await window.iosSfpBridge.call('screenshot'); // {width, height, scale, mime, data}
```

## 3. Python 运行时动态弹 UI 并阻塞等待返回（`device.show_ui` / 任务 52）

脚本运行中途可随时调 `device.show_ui(schema, values=None, timeout=300)` 弹出表单或验证码确认页，阻塞等到用户点击「确定」或「取消」后直接拿到填写好的字典（不会覆盖脚本包的 `settings.json`）：

```python
ok, res = device.show_ui(
    {
        "title": "人工核验",
        "items": [
            {"type": "image", "label": "当前截图", "base64": png_b64},
            {"type": "text", "key": "code", "label": "验证码", "required": True},
        ],
    },
    timeout=120,
)
if ok and res["submitted"]:
    print("用户输入：", res["data"]["code"])
```

---

## 4. 自定义 `index.html` + `settings.js` 约定（原有方式，100% 兼容）

推荐包结构（完整例子见 `layout/usr/share/iossfp/examples/Settings Form.bdl/`）：

```text
My Script.bdl/
  info.plist
  main.py
  index.html
  settings.js
  settings.json  # 第一次保存后自动生成
```

`index.html` 通过 `<script src="settings.js"></script>` 引入脚本。`settings.js` 必须定义 `window.iosSfpSettingsSubmit()`；用户点手机导航栏“保存”或“保存并运行”时该函数收集字段，将一个 JSON 对象发送给原生页面，并返回 `true`；字段校验失败返回 `false`，页面可自行提示。

```javascript
window.iosSfpSettingsSubmit = function () {
    window.webkit.messageHandlers.iosSfpSettings.postMessage({
        action: 'save',
        data: { account: document.getElementById('account').value }
    });
    return true;
};

window.addEventListener('ios-sfp-settings', function (event) {
    document.getElementById('account').value = event.detail.account || '';
});
```

原生端收到 `save` 后把 `data` 原子写入该包的 `settings.json`，然后关闭设置页；只有成功写入且本次为“保存并运行”，才启动入口脚本。页面加载后会收到 `ios-sfp-settings` 事件，其 `detail` 是上次保存的 JSON 对象（首次为空对象）。

Python 在设备本地读取同包 JSON：

```python
import json
from pathlib import Path

bundle = Path(__file__).resolve().parent
settings = json.loads((bundle / 'settings.json').read_text(encoding='utf-8'))
account = settings.get('account', '')
```

原生设置页在 SpringBoard 进程中承载，不依赖浏览器调试控制台。任务 19 对含设置页的脚本返回的是“设置页已请求显示”，而不是“用户已保存/脚本已完成”。任务 36 (`36<脚本包绝对路径>\r\n`) 只打开设置页，成功立即返回 `0\r\n`；实际填写与保存随后进行。
