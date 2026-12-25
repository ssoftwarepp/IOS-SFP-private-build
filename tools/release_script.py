#!/usr/bin/env python3
"""IOS-SFP 脚本发布工具：生成密钥、打包加密、验证、发布到 servers_v2。

    python tools/release_script.py keygen  --out keys
    python tools/release_script.py pack    MyScript.bdl --script-id my_script --version 1.2.3 --build 123 --keys keys --out dist
    python tools/release_script.py verify  dist --keys keys
    python tools/release_script.py publish dist --server https://host --user admin --cafile ca.pem
    python tools/release_script.py platform --server https://host --user admin --scheme rootless --version 1.0.3 ...

密码从环境变量 SFP_PASSWORD 读取，未设置时交互输入；不接受命令行明文密码。
签名私钥 keys/sfb_signing_key.pem 与离线种子 keys/sfb_offline_seed.hex 必须妥善保管，
不要提交到 Git（keys/ 已在 .gitignore 中）。
"""
import argparse
import base64
import getpass
import hashlib
import json
import os
import plistlib
import re
import ssl
import sys
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sfb_crypto as sfb  # noqa: E402
from cryptography.hazmat.primitives import hashes, serialization  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import ec  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
SCRIPT_ID_RE = re.compile(r'[A-Za-z0-9_.-]{1,64}')
UI_EXTENSIONS = ('.html', '.js', '.css')
SKIP_ROOT_FILES = {
    'info.plist', 'settings.json', 'readme.md', 'agents.md', 'license', '.gitignore', '.ds_store',
    'start_rpa_studio.bat', 'rpa_project.json',
}
SKIP_DIRS = {
    '.git', '.vscode', '.idea', '.pytest_cache', '__pycache__',
    'tests', 'docs', 'milestones', 'snapshots', 'dist', 'build',
    'keys', 'certs', 'node_modules', '.venv', 'venv', 'var',
    'rpa_studio',
}
RESERVED_ASSET_NAMES = {'settings.json', 'info.plist', 'payload.sfb', 'manifest.json', 'manifest.sig'}
KEY_FILE = 'sfb_signing_key.pem'
SEED_FILE = 'sfb_offline_seed.hex'


def die(message):
    sys.exit('错误：' + message)


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


# ---- 密钥 -----------------------------------------------------------------
def load_signing_key(keys_dir):
    path = Path(keys_dir) / KEY_FILE
    if not path.is_file():
        die('找不到签名私钥 %s，请先运行 keygen' % path)
    return serialization.load_pem_private_key(path.read_bytes(), password=None)


def load_seed(keys_dir):
    path = Path(keys_dir) / SEED_FILE
    if not path.is_file():
        die('找不到离线种子 %s，请先运行 keygen' % path)
    seed = bytes.fromhex(path.read_text().strip())
    if len(seed) != 32:
        die('离线种子必须是 32 字节')
    return seed


def cmd_keygen(args):
    out = Path(args.out)
    key_path = out / KEY_FILE
    if key_path.exists() and not args.force:
        die('%s 已存在。覆盖会让所有已发布的包失效，确认请加 --force' % out)
    out.mkdir(parents=True, exist_ok=True)
    key = ec.generate_private_key(ec.SECP256R1())
    key_path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                           serialization.NoEncryption()))
    try:
        os.chmod(str(key_path), 0o600)
    except OSError:
        pass
    pub = sfb.public_bytes(key)
    pub_pem_path = out / 'sfb_public_key.pem'
    pub_b64_path = out / 'sfb_public_key.b64'
    pub_pem_path.write_bytes(key.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo))
    pub_b64_path.write_text(base64.b64encode(pub).decode('ascii') + '\n', encoding='utf-8')
    fp = sha256_hex(pub)
    print('已生成：\n  私钥     %s（离线保管，严禁提交 Git）\n  公钥 PEM  %s（放到 servers_v2 的 SFP2_RELEASE_PUBKEY）\n  公钥 B64  %s\n  指纹     %s' % (
        key_path, pub_pem_path, pub_b64_path, fp))
    print('\n开放平台模式：无需重编 IOS-SFP .deb；手机端首次配置服务器会自动拉取并锁定公钥（TOFU）。')


# ---- 打包 -----------------------------------------------------------------
def read_bundle(src):
    """读取明文 .bdl 或普通 VS Code 脚本目录（自动排除 tests/docs/milestones 等开发目录）。

    分类规则：
    - *.py -> 加密打包进 payload.sfb（内存加载）
    - 根目录 *.html / *.js / *.css -> ui.zip（设置页）
    - 其余安全相对路径文件（如 assets/*.png、config.json、server-cert.pem）-> assets 增量同步
    """
    src = Path(src)
    if not src.is_dir():
        die('%s 不是目录' % src)
    info_path = src / 'info.plist'
    info = plistlib.loads(info_path.read_bytes()) if info_path.is_file() else {}
    code, ui, assets, skipped = {}, {}, {}, []
    for path in sorted(src.rglob('*')):
        rel = path.relative_to(src)
        parts = rel.parts
        if path.is_dir():
            continue
        if any(p.startswith('.') or p in SKIP_DIRS for p in parts[:-1]) or parts[-1].startswith('.'):
            skipped.append(rel.as_posix())
            continue
        if path.suffix.lower() in ('.pyc', '.pyo', '.log', '.sqlite3', '.db', '.bak', '.tmp'):
            skipped.append(rel.as_posix())
            continue
        if len(parts) == 1 and parts[0].lower() in SKIP_ROOT_FILES:
            skipped.append(rel.as_posix())
            continue
        data = path.read_bytes()
        name = rel.as_posix()
        if path.suffix == '.py':
            code[name] = data
        elif len(parts) == 1 and (path.suffix.lower() in UI_EXTENSIONS or name.lower() == 'ui.json'):
            ui[name] = data
        else:
            if name.lower() in RESERVED_ASSET_NAMES or len(parts) > 5:
                skipped.append(name)
                continue
            assets[name] = data
    return info, code, ui, assets


def inspect_bundle(src):
    """供本地发版 UI 预览目录分类统计。"""
    info, code, ui, assets = read_bundle(src)
    return {
        'info': {k: str(v) for k, v in info.items()},
        'code_files': sorted(code.keys()),
        'ui_files': sorted(ui.keys()),
        'asset_files': sorted(assets.keys()),
        'code_count': len(code),
        'ui_count': len(ui),
        'asset_count': len(assets),
        'total_asset_bytes': sum(len(v) for v in assets.values()),
    }


def cmd_pack(args):
    if not SCRIPT_ID_RE.fullmatch(args.script_id):
        die('script-id 只能含字母数字 _ . -，长度 1-64')
    info, code, ui, assets = read_bundle(args.source)
    entry = args.entry or info.get('Entry') or 'main.py'
    if entry not in code:
        die('入口文件 %s 不在脚本包的 .py 文件中（可用 --entry 指定）' % entry)
    if not code:
        die('脚本包里没有 .py 文件')
    key = load_signing_key(args.keys)
    if args.key_mode == 1:
        master = os.urandom(32)
    else:
        secret = args.passphrase or os.environ.get('SFP_OFFLINE_PASSPHRASE')
        if not secret:
            die('key-mode=2 需提供 --passphrase 或环境变量 SFP_OFFLINE_PASSPHRASE')
        master = sfb.offline_master(secret, args.script_id)

    header = dict(script_id=args.script_id, version=args.version, build_code=args.build, entry=entry,
                  min_platform=args.min_platform)
    payload = sfb.pack_sfb(sfb.build_zip(code), header, master, args.key_mode, key)
    ui_zip = sfb.build_zip(ui) if ui else None

    out = Path(args.out)
    (out / 'assets').mkdir(parents=True, exist_ok=True)
    (out / 'payload.sfb').write_bytes(payload)
    if ui_zip:
        (out / 'ui.zip').write_bytes(ui_zip)
    blobs = [dict(kind='sfb', sha256=sha256_hex(payload), path='payload.sfb')]
    manifest = dict(schema=1, script_id=args.script_id, name=args.name or Path(args.source).stem,
                    front_app=args.front_app or str(info.get('FrontApp') or ''), channel=args.channel,
                    version=args.version, build_code=args.build, min_platform=args.min_platform, force=args.force,
                    changelog=args.changelog, payload=dict(sha256=blobs[0]['sha256'], size=len(payload)))
    if ui_zip:
        blobs.append(dict(kind='ui', sha256=sha256_hex(ui_zip), path='ui.zip'))
        manifest['ui'] = dict(sha256=blobs[-1]['sha256'], size=len(ui_zip))
    manifest['assets'] = []
    for name, data in sorted(assets.items()):
        dest = out / 'assets' / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        blobs.append(dict(kind='asset', sha256=sha256_hex(data), path='assets/' + name))
        manifest['assets'].append(dict(name=name, sha256=blobs[-1]['sha256'], size=len(data)))
    if getattr(args, 'migrate_from', None):
        manifest['migrate_settings_from'] = [s.strip() for s in args.migrate_from if s and s.strip()]

    raw = json.dumps(manifest, ensure_ascii=False, separators=(',', ':'))
    sig = key.sign(raw.encode('utf-8'), ec.ECDSA(hashes.SHA256()))
    release = dict(manifest_raw=raw, manifest_sig=base64.b64encode(sig).decode(), key_mode=args.key_mode,
                   key_b64=base64.b64encode(master).decode() if args.key_mode == 1 else '', blobs=blobs)
    rel_path = out / 'release.json'
    rel_path.write_text(json.dumps(release, ensure_ascii=False, indent=1), encoding='utf-8')
    try:
        os.chmod(str(rel_path), 0o600)  # 含解密密钥
    except OSError:
        pass
    print('已打包 %s v%s (build %d)：代码 %d 个文件，界面 %d 个，资源 %d 个，payload %d 字节' % (
        args.script_id, args.version, args.build, len(code), len(ui), len(assets), len(payload)))
    print('输出目录 %s；release.json 含解密密钥，请勿外传。' % out)


def cmd_verify(args):
    out = Path(args.dist)
    release = json.loads((out / 'release.json').read_text(encoding='utf-8'))
    key = load_signing_key(args.keys)
    pub = sfb.public_bytes(key)
    manifest = json.loads(release['manifest_raw'])
    sig = base64.b64decode(release['manifest_sig'])
    sfb.load_public(pub).verify(sig, release['manifest_raw'].encode('utf-8'), ec.ECDSA(hashes.SHA256()))
    for blob in release['blobs']:
        data = (out / blob['path']).read_bytes()
        if sha256_hex(data) != blob['sha256']:
            die('%s 的哈希与 release.json 不一致' % blob['path'])
    payload = (out / 'payload.sfb').read_bytes()
    if release['key_mode'] == 1:
        header, zip_bytes = sfb.unpack_sfb(payload, pub, master=base64.b64decode(release['key_b64']))
    else:
        secret = args.passphrase or os.environ.get('SFP_OFFLINE_PASSPHRASE')
        if not secret:
            die('校验 key-mode=2 包需提供 --passphrase 或环境变量 SFP_OFFLINE_PASSPHRASE')
        header, zip_bytes = sfb.unpack_sfb(payload, pub, seed=secret.encode('utf-8'))
    names = sfb.check_zip(zip_bytes)
    print('验证通过：%s v%s build %s；代码文件 %d 个：%s' % (
        header['script_id'], header['version'], header['build_code'], len(names), ', '.join(names[:8])))
    if manifest['payload']['sha256'] != sha256_hex(payload):
        die('清单中的 payload 哈希与文件不一致')


# ---- 发布 -----------------------------------------------------------------
class Client:
    def __init__(self, server, user, password, cafile=None, insecure=False):
        self.base = server.rstrip('/')
        token = base64.b64encode(('%s:%s' % (user, password)).encode('utf-8')).decode()
        self.auth = 'Basic ' + token
        if self.base.startswith('https://'):
            self.ctx = ssl.create_default_context(cafile=cafile)
            if insecure:
                self.ctx.check_hostname = False
                self.ctx.verify_mode = ssl.CERT_NONE
        else:
            self.ctx = None

    def call(self, method, path, body=None, headers=None, timeout=300):
        head = {'Authorization': self.auth}
        data = body
        if isinstance(body, (dict, list)):
            data = json.dumps(body).encode('utf-8')
            head['Content-Type'] = 'application/json'
        head.update(headers or {})
        request = urllib.request.Request(self.base + path, data=data, method=method, headers=head)
        try:
            with urllib.request.urlopen(request, timeout=timeout, context=self.ctx) as res:
                return res.status, json.loads(res.read().decode('utf-8') or '{}')
        except urllib.error.HTTPError as exc:
            try:
                detail = json.loads(exc.read().decode('utf-8'))
            except ValueError:
                detail = {}
            return exc.code, detail


def password():
    return os.environ.get('SFP_PASSWORD') or getpass.getpass('服务器密码：')


def make_client(args):
    if not args.server.startswith(('https://', 'http://127.0.0.1', 'http://localhost')):
        die('服务器必须使用 https（本机调试可用 http://127.0.0.1）')
    return Client(args.server, args.user, password(), args.cafile, args.insecure)


def cmd_publish(args):
    out = Path(args.dist)
    release = json.loads((out / 'release.json').read_text(encoding='utf-8'))
    client = make_client(args)
    shas = [b['sha256'] for b in release['blobs']]
    status, res = client.call('POST', '/api/admin/releases/blobs/check', dict(sha256_list=shas))
    if status != 200:
        die('检查已有文件失败 (%d)：%s' % (status, res.get('error', '')))
    missing = set(res['missing'])
    print('共 %d 个文件，服务器缺少 %d 个' % (len(shas), len(missing)))
    for blob in release['blobs']:
        if blob['sha256'] not in missing:
            continue
        data = (out / blob['path']).read_bytes()
        status, res = client.call('POST', '/api/admin/releases/blobs', data, {
            'Content-Type': 'application/octet-stream', 'X-Blob-Kind': blob['kind'], 'X-Blob-Sha256': blob['sha256']})
        if status != 201:
            die('上传 %s 失败 (%d)：%s' % (blob['path'], status, res.get('error', '')))
        print('  上传 %-8s %s (%d 字节)' % (blob['kind'], blob['path'], len(data)))
    body = {k: release[k] for k in ('manifest_raw', 'manifest_sig', 'key_mode', 'key_b64')}
    status, res = client.call('POST', '/api/admin/releases', body)
    if status != 201:
        die('发布失败 (%d)：%s' % (status, res.get('error', '')))
    print('已发布：', json.dumps(res['release'], ensure_ascii=False))


def cmd_platform(args):
    client = make_client(args)
    body = dict(scheme=args.scheme, version=args.version, build_code=args.build, download_url=args.url,
                sha256=args.sha256, size=args.size, min_ios=args.min_ios, changelog=args.changelog)
    status, res = client.call('POST', '/api/admin/platform', body)
    if status != 201:
        die('发布底座信息失败 (%d)：%s' % (status, res.get('error', '')))
    print('已发布：', json.dumps(res['release'], ensure_ascii=False))


def parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='cmd', required=True)

    k = sub.add_parser('keygen', help='生成 ECDSA P-256 发布私钥与公钥（零编译期内置密钥）')
    k.add_argument('--out', default='keys')
    k.add_argument('--force', action='store_true')
    k.set_defaults(run=cmd_keygen)

    pk = sub.add_parser('pack', help='把 .bdl 源码目录打成加密包和清单')
    pk.add_argument('source')
    pk.add_argument('--script-id', required=True)
    pk.add_argument('--version', required=True)
    pk.add_argument('--build', required=True, type=int, help='正整数，必须随每次发布递增')
    pk.add_argument('--channel', default='stable')
    pk.add_argument('--min-platform', default='1.0.0')
    pk.add_argument('--name')
    pk.add_argument('--front-app')
    pk.add_argument('--entry')
    pk.add_argument('--changelog', default='')
    pk.add_argument('--force', action='store_true', help='强制更新：24h 常驻超时强切，且断网拒绝运行')
    pk.add_argument('--key-mode', type=int, choices=(1, 2), default=1, help='1 在线授权+本机离线缓存（推荐）；2 口令纯离线模式')
    pk.add_argument('--passphrase', help='仅 key-mode=2 使用（也可用环境变量 SFP_OFFLINE_PASSPHRASE）')
    pk.add_argument('--migrate-from', action='append', default=[], help='首次安装时自动继承旧包 settings.json 的候选目录名（可多次指定，如 hy_batch_v4.bdl）')
    pk.add_argument('--keys', default='keys')
    pk.add_argument('--out', default='dist')
    pk.set_defaults(run=cmd_pack)

    v = sub.add_parser('verify', help='本地校验打包结果（验签、哈希、解密）')
    v.add_argument('dist')
    v.add_argument('--keys', default='keys')
    v.add_argument('--passphrase', help='仅校验 key-mode=2 包时使用')
    v.set_defaults(run=cmd_verify)

    def net(sp):
        sp.add_argument('--server', required=True)
        sp.add_argument('--user', required=True)
        sp.add_argument('--cafile', help='自签/私有 CA 的 PEM 文件')
        sp.add_argument('--insecure', action='store_true', help='不校验服务器证书（仅限测试）')

    pub = sub.add_parser('publish', help='上传缺失文件并发布清单')
    pub.add_argument('dist')
    net(pub)
    pub.set_defaults(run=cmd_publish)

    pf = sub.add_parser('platform', help='登记 .deb 底座版本信息（客户端只提醒，不会自动安装）')
    pf.add_argument('--scheme', required=True, choices=('rootless', 'roothide'))
    pf.add_argument('--version', required=True)
    pf.add_argument('--build', required=True, type=int)
    pf.add_argument('--url', required=True)
    pf.add_argument('--sha256', default='')
    pf.add_argument('--size', type=int, default=0)
    pf.add_argument('--min-ios', default='15.0')
    pf.add_argument('--changelog', default='')
    net(pf)
    pf.set_defaults(run=cmd_platform)
    return p


def main(argv=None):
    args = parser().parse_args(argv)
    args.run(args)


if __name__ == '__main__':
    main()
