#!/usr/bin/env python3
"""IOS-SFP 本地 PC 网页发版台（仅监听 127.0.0.1，零外部 Web 框架依赖）。

功能：
1. 一键加密并增量发布（直接选 VS Code 脚本目录，无需手动打 .bdl）。
2. 在线版本列表查询、一键停用 / 恢复。
3. 一键生成 ECDSA P-256 发布密钥对、一键生成自建 Root CA + IP SAN HTTPS 证书。
4. 登记新版底座 .deb 提醒。

运行：双击根目录 start_release_ui.bat，或执行 python tools/release_ui.py
"""
import argparse
import base64
import datetime
import hashlib
import http.server
import io
import ipaddress
import json
import os
import sys
import tempfile
import threading
import webbrowser
from contextlib import redirect_stdout
from pathlib import Path
from urllib.parse import parse_qs, urlparse

TOOLS_DIR = Path(__file__).resolve().parent
ROOT = TOOLS_DIR.parent
STATE_PATH = TOOLS_DIR / '.release_ui_state.json'

sys.path.insert(0, str(TOOLS_DIR))
import release_script as cli  # noqa: E402
import sfb_crypto as sfb  # noqa: E402

from cryptography import x509  # noqa: E402
from cryptography.hazmat.primitives import hashes, serialization  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import ec  # noqa: E402
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID  # noqa: E402

DEFAULT_STATE = {
    'source_dir': r'D:\codex_data\IOS-SFP\hy_batch_v5',
    'script_id': 'hy_batch_v5',
    'name': '主业务脚本v5',
    'version': '5.0.1',
    'build_code': 1,
    'channel': 'stable',
    'min_platform': '1.0.2-sfp31',
    'front_app': 'com.yy.kiwi',
    'migrate_from': 'hy_batch_v4.bdl, hy_batch.bdl',
    'keys_dir': str(ROOT / 'keys'),
    'certs_dir': str(ROOT / 'certs'),
    'server_url': 'https://192.168.1.90:19065',
    'admin_user': 'admin',
    'cafile': '',
    'force': False,
}


def load_state():
    data = dict(DEFAULT_STATE)
    if STATE_PATH.is_file():
        try:
            saved = json.loads(STATE_PATH.read_text(encoding='utf-8'))
            if isinstance(saved, dict):
                saved.pop('password', None)
                data.update(saved)
        except Exception:
            pass
    return data


def save_state(patch):
    state = load_state()
    for k, v in (patch or {}).items():
        if k in DEFAULT_STATE:
            state[k] = v
    STATE_PATH.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding='utf-8')
    return state


def generate_ip_certs(ips, out_dir, dns_names=None, days=395, force_ca=False):
    if not ips and not dns_names:
        raise ValueError('请至少填写一个服务器 IP')
    if not 1 <= int(days) <= 397:
        raise ValueError('Apple iOS 要求叶证书有效期 <= 397 天（建议 395 天）')
    parsed_ips = [ipaddress.ip_address(s.strip()) for s in ips if s.strip()]
    parsed_dns = [s.strip() for s in (dns_names or []) if s.strip()]
    san = [x509.IPAddress(ip) for ip in parsed_ips] + [x509.DNSName(d) for d in parsed_dns]
    if not san:
        raise ValueError('未解析到有效 IP 或域名')

    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    ca_cert_path, ca_key_path = out / 'root-ca.pem', out / 'root-ca-key.pem'
    now = datetime.datetime.now(datetime.timezone.utc)

    if not force_ca and ca_cert_path.is_file() and ca_key_path.is_file():
        ca_cert = x509.load_pem_x509_certificate(ca_cert_path.read_bytes())
        ca_key = serialization.load_pem_private_key(ca_key_path.read_bytes(), password=None)
        ca_created = False
    else:
        ca_key = ec.generate_private_key(ec.SECP256R1())
        subj = x509.Name([
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, 'IOS-SFP'),
            x509.NameAttribute(NameOID.COMMON_NAME, 'IOS-SFP Private Root CA'),
        ])
        ca_cert = (
            x509.CertificateBuilder()
            .subject_name(subj).issuer_name(subj).public_key(ca_key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(minutes=5))
            .not_valid_after(now + datetime.timedelta(days=3650))
            .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
            .add_extension(x509.KeyUsage(True, False, False, False, False, True, True, False, False), critical=True)
            .add_extension(x509.SubjectKeyIdentifier.from_public_key(ca_key.public_key()), critical=False)
            .sign(ca_key, hashes.SHA256())
        )
        ca_cert_path.write_bytes(ca_cert.public_bytes(serialization.Encoding.PEM))
        ca_key_path.write_bytes(ca_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        ca_created = True

    srv_key = ec.generate_private_key(ec.SECP256R1())
    cn = str(parsed_ips[0]) if parsed_ips else parsed_dns[0]
    srv_cert = (
        x509.CertificateBuilder()
        .subject_name(x509.Name([
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, 'IOS-SFP'),
            x509.NameAttribute(NameOID.COMMON_NAME, cn),
        ]))
        .issuer_name(ca_cert.subject).public_key(srv_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=int(days)))
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(x509.KeyUsage(True, False, True, False, False, False, False, False, False), critical=True)
        .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
        .add_extension(x509.SubjectAlternativeName(san), critical=False)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(srv_key.public_key()), critical=False)
        .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), critical=False)
        .sign(ca_key, hashes.SHA256())
    )
    srv_pem = srv_cert.public_bytes(serialization.Encoding.PEM)
    ca_pem = ca_cert.public_bytes(serialization.Encoding.PEM)
    (out / 'server-cert.pem').write_bytes(srv_pem)
    (out / 'server-fullchain.pem').write_bytes(srv_pem + ca_pem)
    (out / 'server-key.pem').write_bytes(srv_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    return {
        'ca_created': ca_created,
        'root_ca': str(ca_cert_path),
        'server_fullchain': str(out / 'server-fullchain.pem'),
        'server_key': str(out / 'server-key.pem'),
        'ca_fingerprint': hashlib.sha256(ca_cert.public_bytes(serialization.Encoding.DER)).hexdigest(),
        'ips': [str(ip) for ip in parsed_ips],
    }


def run_cli_capture(argv, password=None):
    buf = io.StringIO()
    old_pw = os.environ.get('SFP_PASSWORD')
    if password is not None:
        os.environ['SFP_PASSWORD'] = password
    try:
        with redirect_stdout(buf):
            cli.main(argv)
        return True, buf.getvalue()
    except SystemExit as exc:
        msg = str(exc) if exc.code not in (0, None) else ''
        return (exc.code in (0, None)), (buf.getvalue() + ('\n' + msg if msg else '')).strip()
    except Exception as exc:
        return False, (buf.getvalue() + '\n错误：' + str(exc)).strip()
    finally:
        if password is not None:
            if old_pw is None:
                os.environ.pop('SFP_PASSWORD', None)
            else:
                os.environ['SFP_PASSWORD'] = old_pw


def pick_folder_dialog(initial=''):
    try:
        import tkinter as tk
        from tkinter import filedialog
        root = tk.Tk()
        root.withdraw()
        root.attributes('-topmost', True)
        chosen = filedialog.askdirectory(initialdir=initial or str(ROOT), title='选择 VS Code 脚本项目目录')
        root.destroy()
        return chosen or ''
    except Exception:
        return ''


HTML_PAGE = r'''<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>IOS-SFP 本地发版工作台</title>
<style>
  :root{--bg:#f4f6f9;--card:#fff;--ink:#1c2128;--muted:#57606a;--pri:#2563eb;--ok:#15803d;--warn:#c2410c;--bd:#d8dee4}
  *{box-sizing:border-box} body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.55 system-ui,-apple-system,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
  header{background:#0f172a;color:#fff;padding:14px 24px;display:flex;justify-content:space-between;align-items:center}
  header h1{margin:0;font-size:17px} header small{color:#94a3b8;font-size:12px}
  main{max-width:1040px;margin:20px auto;padding:0 16px 40px}
  .tabs{display:flex;gap:8px;margin-bottom:14px;flex-wrap:wrap}
  .tab{padding:8px 16px;border-radius:8px;border:1px solid var(--bd);background:#fff;cursor:pointer;font-weight:600;color:var(--muted)}
  .tab.active{background:var(--pri);color:#fff;border-color:var(--pri)}
  .card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:18px;margin-bottom:14px}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:12px}
  .row{display:flex;gap:8px;align-items:center}
  label{display:flex;flex-direction:column;gap:4px;font-size:12px;color:var(--muted);font-weight:600}
  input,textarea,select{padding:8px 10px;border:1px solid var(--bd);border-radius:6px;font:inherit;color:var(--ink);width:100%}
  textarea{min-height:66px;resize:vertical}
  button{padding:8px 16px;border:0;border-radius:7px;background:var(--pri);color:#fff;font:inherit;font-weight:600;cursor:pointer;white-space:nowrap}
  button.sec{background:#475569} button.ok{background:var(--ok)} button.warn{background:var(--warn)}
  button:disabled{opacity:.55;cursor:not-allowed}
  pre{background:#0f172a;color:#e2e8f0;padding:12px 14px;border-radius:8px;overflow:auto;max-height:300px;font-size:12px;white-space:pre-wrap;margin:10px 0 0}
  table{width:100%;border-collapse:collapse;font-size:13px} th,td{padding:8px;border-bottom:1px solid #eceef1;text-align:left}
  th{color:var(--muted);background:#fafbfc} tr.revoked td{color:#9ca3af;text-decoration:line-through}
  .pill{display:inline-block;padding:2px 8px;border-radius:99px;font-size:11px;background:#e0e7ff;color:#1e40af;margin-right:6px}
  .hide{display:none} .check{flex-direction:row;align-items:center;gap:6px;margin-top:18px;font-size:13px;color:var(--ink)} .check input{width:auto}
</style>
</head>
<body>
<header>
  <div><h1>IOS-SFP 本地发版工作台</h1><small>私钥仅保留在本机 · 支持直接选择 VS Code 脚本目录 · 增量加密上传至 servers_v2</small></div>
  <small>127.0.0.1 本地模式</small>
</header>
<main>
  <div class="tabs">
    <button class="tab active" data-tab="pub">1. 一键加密发版</button>
    <button class="tab" data-tab="list">2. 线上版本管理</button>
    <button class="tab" data-tab="keys">3. 密钥与 IP 证书</button>
    <button class="tab" data-tab="plat">4. 底座 .deb 登记</button>
  </div>

  <!-- 公共服务器连接栏 -->
  <section class="card">
    <div class="grid">
      <label>servers_v2 地址（支持 https://公网IP）<input id="server_url" placeholder="https://1.2.3.4"></label>
      <label>管理员账号<input id="admin_user" placeholder="admin"></label>
      <label>管理员密码（仅本次内存使用，不保存）<input id="admin_password" type="password" placeholder="输入管理员密码"></label>
      <label>自签 CA 证书路径（root-ca.pem，正规域名留空）<input id="cafile" placeholder="D:\...\certs\root-ca.pem"></label>
    </div>
  </section>

  <!-- Tab 1: 发布 -->
  <section id="tab-pub" class="card">
    <div class="grid">
      <label style="grid-column:1/-1">VS Code 脚本项目目录（无需手动打 .bdl）
        <div class="row">
          <input id="source_dir" placeholder="D:\codex_data\IOS-SFP\hy_batch_v5">
          <button type="button" class="sec" id="btnPick">选择文件夹…</button>
          <button type="button" class="sec" id="btnInspect">预览打包清单</button>
        </div>
      </label>
      <label>脚本 ID（唯一标识）<input id="script_id" placeholder="hy_batch_v5"></label>
      <label>显示名称（手机上 .bdl 名称）<input id="name" placeholder="主业务脚本v5"></label>
      <label>版本号<input id="version" placeholder="5.0.1"></label>
      <label>构建号 build_code（自动递增）<input id="build_code" type="number" min="1"></label>
      <label>通道<select id="channel"><option value="stable">stable</option><option value="beta">beta</option></select></label>
      <label>最低底座版本<input id="min_platform" placeholder="1.0.2-sfp31"></label>
      <label>前台目标 App Bundle ID<input id="front_app" placeholder="com.yy.kiwi"></label>
      <label>发布密钥目录（含 sfb_signing_key.pem）<input id="keys_dir"></label>
      <label style="grid-column:1/-1">首次安装自动继承旧包 settings.json（逗号分隔，自动兼容 v4）
        <input id="migrate_from" placeholder="hy_batch_v4.bdl, hy_batch.bdl">
      </label>
      <label style="grid-column:1/-1">更新日志<textarea id="changelog" placeholder="写明本次修复或新增内容"></textarea></label>
    </div>
    <div class="row" style="margin-top:12px;justify-content:space-between;flex-wrap:wrap">
      <label class="check"><input id="force" type="checkbox"> 强制更新（24h 常驻 10 分钟后强切，断网阻断旧版）</label>
      <div class="row">
        <button type="button" class="sec" id="btnPackOnly">仅本地打包验证</button>
        <button type="button" class="ok" id="btnPublish">一键加密并发布</button>
      </div>
    </div>
    <div id="inspectSummary" style="margin-top:10px"></div>
    <pre id="pubLog">就绪。点击“预览打包清单”可先确认哪些文件会加密打包、哪些开发目录会自动排除。</pre>
  </section>

  <!-- Tab 2: 线上版本 -->
  <section id="tab-list" class="card hide">
    <div class="row" style="margin-bottom:10px">
      <input id="filterScript" placeholder="按 script_id 筛选（留空查全部）" style="max-width:260px">
      <button type="button" id="btnReload">拉取线上版本</button>
    </div>
    <table>
      <thead><tr><th>脚本</th><th>版本</th><th>构建号</th><th>通道</th><th>状态</th><th>发布时间</th><th>操作</th></tr></thead>
      <tbody id="relRows"><tr><td colspan="7" style="color:#666">点击“拉取线上版本”加载数据</td></tr></tbody>
    </table>
    <pre id="listLog" class="hide"></pre>
  </section>

  <!-- Tab 3: 密钥与证书 -->
  <section id="tab-keys" class="card hide">
    <h3 style="margin-top:0">A. 生成脚本发布密钥对（ECDSA P-256，首次执行一次）</h3>
    <div class="row" style="margin-bottom:12px">
      <input id="keygenDir" placeholder="keys 输出目录">
      <button type="button" id="btnKeygen">生成发布密钥</button>
    </div>
    <hr style="border:0;border-top:1px solid #e5e7eb;margin:16px 0">
    <h3>B. 一键生成自建 Root CA + IP SAN HTTPS 证书（纯 IP 服务器专用）</h3>
    <div class="grid">
      <label>Ubuntu 公网 IP（多个用逗号分隔）<input id="certIps" placeholder="例如：1.2.3.4, 192.168.1.90"></label>
      <label>叶证书有效期天数（Apple 要求 ≤397）<input id="certDays" type="number" value="395" min="1" max="397"></label>
      <label>证书输出目录<input id="certs_dir"></label>
    </div>
    <div class="row" style="margin-top:12px">
      <button type="button" class="ok" id="btnGenCert">一键生成 IP 证书（自动复用已有 Root CA）</button>
    </div>
    <pre id="keysLog">生成的 sfb_public_key.pem 上传至 Ubuntu /opt/sfp-v2/release_pub.pem；root-ca.pem 下发到手机与本工具。</pre>
  </section>

  <!-- Tab 4: 底座登记 -->
  <section id="tab-plat" class="card hide">
    <div class="grid">
      <label>越狱方案<select id="pScheme"><option value="rootless">rootless (Dopamine)</option><option value="roothide">roothide</option></select></label>
      <label>底座版本号<input id="pVersion" placeholder="1.0.3-sfp32"></label>
      <label>构建号<input id="pBuild" type="number" min="1" value="32"></label>
      <label>HTTPS 下载链接<input id="pUrl" placeholder="https://1.2.3.4/downloads/ios-sfp.deb"></label>
      <label style="grid-column:1/-1">更新说明<textarea id="pLog" placeholder="新版底座说明"></textarea></label>
    </div>
    <div class="row" style="margin-top:12px"><button type="button" id="btnPlat">登记新版底座提醒</button></div>
    <pre id="platOut">手机端在“设置 → 检查底座更新”即可看到此处登记的新版提醒。</pre>
  </section>
</main>
<script>
const $ = (id) => document.getElementById(id);
const FIELDS = ['source_dir','script_id','name','version','build_code','channel','min_platform','front_app','migrate_from','keys_dir','certs_dir','server_url','admin_user','cafile','force'];

document.querySelectorAll('.tab').forEach(btn => btn.onclick = () => {
  document.querySelectorAll('.tab').forEach(b => b.classList.remove('active'));
  btn.classList.add('active');
  ['pub','list','keys','plat'].forEach(t => $('tab-'+t).classList.toggle('hide', t !== btn.dataset.tab));
});

async function api(path, body) {
  const res = await fetch(path, body ? {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)} : {});
  return res.json();
}

function collect() {
  return {
    source_dir: $('source_dir').value.trim(),
    script_id: $('script_id').value.trim(),
    name: $('name').value.trim(),
    version: $('version').value.trim(),
    build_code: Number($('build_code').value || 1),
    channel: $('channel').value,
    min_platform: $('min_platform').value.trim(),
    front_app: $('front_app').value.trim(),
    migrate_from: $('migrate_from').value.trim(),
    changelog: $('changelog').value,
    keys_dir: $('keys_dir').value.trim(),
    certs_dir: $('certs_dir').value.trim(),
    server_url: $('server_url').value.trim(),
    admin_user: $('admin_user').value.trim(),
    admin_password: $('admin_password').value,
    cafile: $('cafile').value.trim(),
    force: $('force').checked,
  };
}

async function init() {
  const s = await api('/api/state');
  for (const k of FIELDS) {
    const el = $(k);
    if (!el) continue;
    if (el.type === 'checkbox') el.checked = !!s[k];
    else el.value = s[k] ?? '';
  }
  $('keygenDir').value = s.keys_dir || '';
}

$('btnPick').onclick = async () => {
  const r = await api('/api/pick_folder', {initial: $('source_dir').value});
  if (r.path) $('source_dir').value = r.path;
};

$('btnInspect').onclick = async () => {
  $('pubLog').textContent = '正在扫描目录…';
  const r = await api('/api/inspect', {source_dir: $('source_dir').value.trim()});
  if (!r.ok) { $('pubLog').textContent = '扫描失败：' + r.error; return; }
  $('inspectSummary').innerHTML =
    `<span class="pill">加密代码 ${r.code_count} 个</span>` +
    `<span class="pill">设置页 UI ${r.ui_count} 个</span>` +
    `<span class="pill">增量资源 ${r.asset_count} 个 (${(r.total_asset_bytes/1024).toFixed(1)} KB)</span>`;
  $('pubLog').textContent =
    '=== 进加密包 payload.sfb (.py) ===\n' + r.code_files.join('\n') +
    '\n\n=== 设置页 ui.zip ===\n' + (r.ui_files.join('\n') || '(无)') +
    '\n\n=== 增量同步资源 (assets) ===\n' + (r.asset_files.join('\n') || '(无)');
};

async function doRelease(publish) {
  const btn = publish ? $('btnPublish') : $('btnPackOnly');
  btn.disabled = true;
  $('pubLog').textContent = publish ? '正在加密打包、校验并增量上传…' : '正在本地打包并校验…';
  try {
    const r = await api(publish ? '/api/publish' : '/api/pack_only', collect());
    $('pubLog').textContent = (r.ok ? '✅ 成功\n\n' : '❌ 失败\n\n') + (r.log || r.error || '');
    if (r.ok && r.next_build_code) $('build_code').value = r.next_build_code;
  } finally { btn.disabled = false; }
}
$('btnPackOnly').onclick = () => doRelease(false);
$('btnPublish').onclick = () => doRelease(true);

async function loadReleases() {
  const body = $('relRows');
  body.innerHTML = '<tr><td colspan="7">加载中…</td></tr>';
  const c = collect();
  const r = await api('/api/server/releases', {
    server_url: c.server_url, admin_user: c.admin_user, admin_password: c.admin_password, cafile: c.cafile,
    script_id: $('filterScript').value.trim(),
  });
  if (!r.ok) { body.innerHTML = `<tr><td colspan="7" style="color:#b91c1c">${r.error}</td></tr>`; return; }
  body.innerHTML = '';
  for (const it of (r.items || [])) {
    const tr = document.createElement('tr');
    if (it.status === 'revoked') tr.className = 'revoked';
    const next = it.status === 'active' ? 'revoked' : 'active';
    tr.innerHTML = `<td>${it.script_id}</td><td>${it.version}</td><td>${it.build_code}</td><td>${it.channel}</td><td>${it.status==='active'?'生效':'已停用'}</td><td>${it.created_at}</td><td></td>`;
    const btn = document.createElement('button');
    btn.textContent = it.status === 'active' ? '停用' : '恢复';
    btn.className = it.status === 'active' ? 'warn' : 'ok';
    btn.onclick = async () => {
      await api('/api/server/status', {server_url:c.server_url, admin_user:c.admin_user, admin_password:c.admin_password, cafile:c.cafile, id:it.id, status:next});
      loadReleases();
    };
    tr.lastChild.appendChild(btn);
    body.appendChild(tr);
  }
  if (!(r.items || []).length) body.innerHTML = '<tr><td colspan="7">暂无版本记录</td></tr>';
}
$('btnReload').onclick = loadReleases;

$('btnKeygen').onclick = async () => {
  const r = await api('/api/keygen', {keys_dir: $('keygenDir').value.trim()});
  $('keysLog').textContent = (r.ok ? '✅ ' : '❌ ') + (r.log || r.error || '');
  if (r.ok) $('keys_dir').value = $('keygenDir').value.trim();
};

$('btnGenCert').onclick = async () => {
  const r = await api('/api/gen_cert', {
    ips: $('certIps').value, days: Number($('certDays').value || 395), certs_dir: $('certs_dir').value.trim(),
  });
  if (!r.ok) { $('keysLog').textContent = '❌ ' + r.error; return; }
  $('cafile').value = r.root_ca;
  $('keysLog').textContent =
    `✅ 证书生成完成（Root CA ${r.ca_created ? '新建' : '复用已有'}）\n` +
    `手机与本工具信任证书: ${r.root_ca}\n` +
    `Nginx 证书链       : ${r.server_fullchain}\n` +
    `Nginx 私钥         : ${r.server_key}\n` +
    `Root CA 指纹       : ${r.ca_fingerprint}\n\n` +
    `已自动把 root-ca.pem 填回上方“自签 CA 证书路径”。`;
};

$('btnPlat').onclick = async () => {
  const c = collect();
  const r = await api('/api/platform', {
    server_url: c.server_url, admin_user: c.admin_user, admin_password: c.admin_password, cafile: c.cafile,
    scheme: $('pScheme').value, version: $('pVersion').value.trim(), build: Number($('pBuild').value || 1),
    url: $('pUrl').value.trim(), changelog: $('pLog').value,
  });
  $('platOut').textContent = (r.ok ? '✅ ' : '❌ ') + (r.log || r.error || '');
};

init();
</script>
</body>
</html>
'''


class ReleaseUIHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _json(self, code, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self):
        n = int(self.headers.get('Content-Length', '0'))
        return json.loads(self.rfile.read(n).decode('utf-8') or '{}')

    def do_GET(self):
        path = urlparse(self.path).path
        if path == '/':
            raw = HTML_PAGE.encode('utf-8')
            self.send_response(200)
            self.send_header('Content-Type', 'text/html; charset=utf-8')
            self.send_header('Content-Length', str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        elif path == '/api/state':
            self._json(200, load_state())
        else:
            self._json(404, {'ok': False, 'error': 'not found'})

    def do_POST(self):
        path = urlparse(self.path).path
        try:
            body = self._read_json()
        except Exception:
            return self._json(400, {'ok': False, 'error': '请求 JSON 无效'})

        if path == '/api/pick_folder':
            return self._json(200, {'ok': True, 'path': pick_folder_dialog(body.get('initial', ''))})

        if path == '/api/inspect':
            try:
                info = cli.inspect_bundle(body.get('source_dir', ''))
                return self._json(200, dict(ok=True, **info))
            except BaseException as exc:
                return self._json(200, {'ok': False, 'error': str(exc)})

        if path in ('/api/pack_only', '/api/publish'):
            save_state(body)
            src = body.get('source_dir', '')
            keys_dir = body.get('keys_dir', str(ROOT / 'keys'))
            build_code = int(body.get('build_code') or 1)
            mig = [s.strip() for s in str(body.get('migrate_from', '')).split(',') if s.strip()]
            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / 'dist'
                pack_args = [
                    'pack', src,
                    '--script-id', body.get('script_id', ''),
                    '--version', body.get('version', ''),
                    '--build', str(build_code),
                    '--channel', body.get('channel', 'stable'),
                    '--min-platform', body.get('min_platform', '1.0.0'),
                    '--name', body.get('name', ''),
                    '--front-app', body.get('front_app', ''),
                    '--changelog', body.get('changelog', ''),
                    '--keys', keys_dir,
                    '--out', str(dist),
                ]
                if body.get('force'):
                    pack_args.append('--force')
                for m in mig:
                    pack_args.extend(['--migrate-from', m])

                ok1, log1 = run_cli_capture(pack_args)
                if not ok1:
                    return self._json(200, {'ok': False, 'log': log1})
                ok2, log2 = run_cli_capture(['verify', str(dist), '--keys', keys_dir])
                if not ok2:
                    return self._json(200, {'ok': False, 'log': log1 + '\n' + log2})
                if path == '/api/pack_only':
                    return self._json(200, {'ok': True, 'log': log1 + '\n' + log2})

                pw = body.get('admin_password') or ''
                if not pw:
                    return self._json(200, {'ok': False, 'log': '请填写管理员密码后再发布'})
                pub_args = ['publish', str(dist), '--server', body.get('server_url', ''), '--user', body.get('admin_user', 'admin')]
                if body.get('cafile'):
                    pub_args.extend(['--cafile', body['cafile']])
                ok3, log3 = run_cli_capture(pub_args, password=pw)
                if ok3:
                    save_state({'build_code': build_code + 1})
                return self._json(200, {
                    'ok': ok3,
                    'log': '\n'.join([log1, log2, log3]),
                    'next_build_code': build_code + 1 if ok3 else build_code,
                })

        if path == '/api/keygen':
            keys_dir = body.get('keys_dir') or str(ROOT / 'keys')
            ok, log = run_cli_capture(['keygen', '--out', keys_dir])
            if ok:
                save_state({'keys_dir': keys_dir})
            return self._json(200, {'ok': ok, 'log': log})

        if path == '/api/gen_cert':
            try:
                ips = [s.strip() for s in str(body.get('ips', '')).split(',') if s.strip()]
                out = body.get('certs_dir') or str(ROOT / 'certs')
                res = generate_ip_certs(ips, out, days=int(body.get('days') or 395))
                save_state({'certs_dir': out, 'cafile': res['root_ca']})
                return self._json(200, dict(ok=True, **res))
            except Exception as exc:
                return self._json(200, {'ok': False, 'error': str(exc)})

        if path in ('/api/server/releases', '/api/server/status'):
            pw = body.get('admin_password') or ''
            if not pw:
                return self._json(200, {'ok': False, 'error': '请先在顶部输入管理员密码'})
            try:
                client = cli.Client(body.get('server_url', ''), body.get('admin_user', 'admin'), pw,
                                    cafile=body.get('cafile') or None)
                if path == '/api/server/releases':
                    sid = body.get('script_id', '')
                    q = '/api/admin/releases' + ('?script_id=' + sid if sid else '')
                    st, res = client.call('GET', q)
                    return self._json(200, res if st == 200 else {'ok': False, 'error': res.get('error') or f'HTTP {st}'})
                else:
                    st, res = client.call('POST', f"/api/admin/releases/{int(body['id'])}/status", {'status': body.get('status')})
                    return self._json(200, res if st == 200 else {'ok': False, 'error': res.get('error') or f'HTTP {st}'})
            except Exception as exc:
                return self._json(200, {'ok': False, 'error': str(exc)})

        if path == '/api/platform':
            pw = body.get('admin_password') or ''
            if not pw:
                return self._json(200, {'ok': False, 'error': '请先在顶部输入管理员密码'})
            args = [
                'platform', '--server', body.get('server_url', ''), '--user', body.get('admin_user', 'admin'),
                '--scheme', body.get('scheme', 'rootless'), '--version', body.get('version', ''),
                '--build', str(int(body.get('build') or 1)), '--url', body.get('url', ''),
                '--changelog', body.get('changelog', ''),
            ]
            if body.get('cafile'):
                args.extend(['--cafile', body['cafile']])
            ok, log = run_cli_capture(args, password=pw)
            return self._json(200, {'ok': ok, 'log': log})

        return self._json(404, {'ok': False, 'error': 'unknown endpoint'})


def main(argv=None):
    p = argparse.ArgumentParser(description='启动 IOS-SFP 本地 PC 网页发版台')
    p.add_argument('--port', type=int, default=18765)
    p.add_argument('--no-browser', action='store_true')
    args = p.parse_args(argv)
    server = None
    bound_port = args.port
    candidates = [args.port] + [pt for pt in range(18765, 18786) if pt != args.port]
    last_err = None
    for pt in candidates:
        try:
            server = http.server.ThreadingHTTPServer(('127.0.0.1', pt), ReleaseUIHandler)
            bound_port = pt
            break
        except OSError as exc:
            last_err = exc
    if server is None:
        raise last_err
    url = f'http://127.0.0.1:{bound_port}/'
    print(f'IOS-SFP 本地发版工作台已启动：{url}（按 Ctrl+C 停止）', flush=True)
    if not args.no_browser:
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('\n已停止。')
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
