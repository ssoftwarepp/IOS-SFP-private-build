#!/usr/bin/env python3
"""SFB v1 容器：脚本包的加密、签名与解析（发布端参考实现）。

设备端实现在 zxtouch-runner/SFBCrypto.m，二者必须逐字节一致，
tests/sfb_v1_vector.json 是双方共用的测试向量。

只使用 iOS 公开的系统算法：AES-256-CBC + HMAC-SHA256（Encrypt-then-MAC）与 ECDSA P-256。

布局（大端序）
    magic            4   "ZXS1"
    format_ver       1   0x01
    key_mode         1   0x01 在线取 Key / 0x02 内置种子派生
    flags            2   保留，必须为 0
    header_json_len  4   <= 16384
    header_json      N   UTF-8 JSON
    iv               16
    ciphertext_len   4   <= 32 MiB
    ciphertext       M   AES-256-CBC(PKCS#7) 加密的 ZIP
    hmac_sha256      32  HMAC(mac_key, 偏移 0 到 ciphertext 末尾的全部字节)
    sig_len          2
    signature        S   ECDSA-P256/SHA-256(DER)，签名内容是偏移 0 到 hmac 末尾的全部字节

与最初设计稿的差异：设计稿只对 magic||hmac 签名，这里改为对整个文件签名。
这样先验签就已经认证了头部、IV、密文，攻击者无法在签名有效的前提下替换其中任何字节，
而且设备端仍然可以在向服务器要 Key 之前先验签。
"""
import hashlib
import hmac
import io
import json
import os
import struct
import zipfile

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, padding, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

MAGIC = b'ZXS1'
FORMAT_VER = 1
KEY_ONLINE = 1
KEY_OFFLINE = 2
MAX_HEADER = 16384
MAX_CIPHERTEXT = 32 * 1024 * 1024
MAX_ZIP_UNPACKED = 64 * 1024 * 1024
MAX_ZIP_MEMBERS = 2000
PBKDF2_ROUNDS = 10000


class SFBError(Exception):
    """code: format | signature | hmac | decrypt"""

    def __init__(self, code, message=''):
        super().__init__('%s: %s' % (code, message) if message else code)
        self.code = code


# ---- 密钥 -----------------------------------------------------------------
def derive_keys(master):
    if len(master) != 32:
        raise ValueError('master key 必须是 32 字节')
    return (hmac.new(master, b'zxs1-enc', hashlib.sha256).digest(),
            hmac.new(master, b'zxs1-mac', hashlib.sha256).digest())


def offline_master(secret, script_id):
    """由离线口令或 32 字节种子派生主密钥（与设备端 SFBDeriveOfflineMasterKey 一致）。"""
    if isinstance(secret, str):
        secret = secret.encode('utf-8')
    if not secret:
        raise ValueError('离线口令/种子不能为空')
    return hashlib.pbkdf2_hmac('sha256', secret, b'zxs1:' + script_id.encode('utf-8'), PBKDF2_ROUNDS, 32)


def seed_mask(public_key):
    """设备端头文件里种子是与该掩码异或后存放的，仅用于防止被 strings 直接扫出来。"""
    return hashlib.sha256(b'zxs1-seed-mask' + public_key).digest()


def public_bytes(private_key):
    return private_key.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)


def load_public(raw):
    if len(raw) != 65 or raw[0] != 4:
        raise ValueError('公钥必须是 65 字节未压缩 X9.63 点')
    return ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), raw)


# ---- ZIP ------------------------------------------------------------------
def build_zip(files):
    """确定性 ZIP：按名称排序、固定时间戳，相同输入得到相同字节。"""
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as zf:
        for name in sorted(files):
            info = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            zf.writestr(info, files[name])
    return out.getvalue()


def check_zip(data):
    """打包与设备端共用的限制：成员数、解压总量、路径合法性。返回成员名列表。"""
    with zipfile.ZipFile(io.BytesIO(data)) as zf:
        infos = zf.infolist()
        if len(infos) > MAX_ZIP_MEMBERS or sum(i.file_size for i in infos) > MAX_ZIP_UNPACKED:
            raise ValueError('ZIP 成员过多或解压后超过 64 MiB')
        for info in infos:
            name = info.filename
            if (not name or name.startswith('/') or '\\' in name or '\x00' in name
                    or any(part in ('', '.', '..') for part in name.rstrip('/').split('/'))):
                raise ValueError('ZIP 成员路径不安全：' + repr(name))
        return [i.filename for i in infos if not i.is_dir()]


# ---- 打包 -----------------------------------------------------------------
def _cbc(enc_key, iv, plain):
    padder = padding.PKCS7(128).padder()
    padded = padder.update(plain) + padder.finalize()
    enc = Cipher(algorithms.AES(enc_key), modes.CBC(iv)).encryptor()
    return enc.update(padded) + enc.finalize()


def header_bytes(header):
    return json.dumps(header, separators=(',', ':'), sort_keys=True, ensure_ascii=False).encode('utf-8')


def seal(header, ciphertext, iv, mac_key, key_mode, signing_key):
    """把已加密的密文封成完整容器（测试向量构造异常样本时也用它）。"""
    head = header_bytes(header)
    body = (MAGIC + struct.pack('>BBHI', FORMAT_VER, key_mode, 0, len(head)) + head + iv +
            struct.pack('>I', len(ciphertext)) + ciphertext)
    body += hmac.new(mac_key, body, hashlib.sha256).digest()
    sig = signing_key.sign(body, ec.ECDSA(hashes.SHA256()))
    return body + struct.pack('>H', len(sig)) + sig


def pack_sfb(zip_bytes, header, master, key_mode, signing_key, iv=None):
    if key_mode not in (KEY_ONLINE, KEY_OFFLINE):
        raise ValueError('key_mode 必须是 1 或 2')
    check_zip(zip_bytes)
    iv = iv if iv is not None else os.urandom(16)
    if len(iv) != 16:
        raise ValueError('iv 必须是 16 字节')
    enc_key, mac_key = derive_keys(master)
    cipher = _cbc(enc_key, iv, zip_bytes)
    if len(cipher) > MAX_CIPHERTEXT or len(header_bytes(header)) > MAX_HEADER:
        raise ValueError('脚本包或头部超过大小上限')
    return seal(header, cipher, iv, mac_key, key_mode, signing_key)


# ---- 解析 -----------------------------------------------------------------
class Parsed:
    __slots__ = ('key_mode', 'header', 'iv', 'ciphertext', 'mac', 'signature', 'mac_end', 'signed_end')


def parse_sfb(blob):
    """只做结构与边界检查（对应设备端 format 错误），不碰任何密钥。"""
    try:
        if len(blob) < 4 + 1 + 1 + 2 + 4 or blob[:4] != MAGIC:
            raise SFBError('format', 'magic')
        ver, mode, flags, head_len = struct.unpack_from('>BBHI', blob, 4)
        if ver != FORMAT_VER or mode not in (KEY_ONLINE, KEY_OFFLINE) or flags != 0 or head_len > MAX_HEADER:
            raise SFBError('format', 'fixed fields')
        pos = 12
        head_raw = blob[pos:pos + head_len]
        pos += head_len
        iv = blob[pos:pos + 16]
        pos += 16
        if len(head_raw) != head_len or len(iv) != 16 or len(blob) < pos + 4:
            raise SFBError('format', 'truncated')
        (cipher_len,) = struct.unpack_from('>I', blob, pos)
        pos += 4
        if cipher_len == 0 or cipher_len > MAX_CIPHERTEXT or cipher_len % 16:
            raise SFBError('format', 'ciphertext length')
        cipher = blob[pos:pos + cipher_len]
        pos += cipher_len
        mac_end = pos
        mac = blob[pos:pos + 32]
        pos += 32
        if len(cipher) != cipher_len or len(mac) != 32 or len(blob) < pos + 2:
            raise SFBError('format', 'truncated')
        (sig_len,) = struct.unpack_from('>H', blob, pos)
        signed_end = pos
        pos += 2
        if not 8 <= sig_len <= 128 or len(blob) != pos + sig_len:
            raise SFBError('format', 'signature length')
        header = json.loads(head_raw.decode('utf-8'))
        if not isinstance(header, dict):
            raise SFBError('format', 'header is not an object')
    except (struct.error, ValueError) as exc:  # SFBError 不是 ValueError，会直接向上传播
        raise SFBError('format', str(exc))
    parsed = Parsed()
    parsed.key_mode, parsed.header, parsed.iv, parsed.ciphertext = mode, header, iv, cipher
    parsed.mac, parsed.signature, parsed.mac_end, parsed.signed_end = mac, blob[pos:], mac_end, signed_end
    return parsed


def verify_signature(blob, parsed, public_key):
    pub = public_key if hasattr(public_key, 'verify') else load_public(public_key)
    try:
        pub.verify(parsed.signature, blob[:parsed.signed_end], ec.ECDSA(hashes.SHA256()))
    except InvalidSignature:
        raise SFBError('signature')


def decrypt(blob, parsed, master):
    enc_key, mac_key = derive_keys(master)
    expected = hmac.new(mac_key, blob[:parsed.mac_end], hashlib.sha256).digest()
    if not hmac.compare_digest(expected, parsed.mac):
        raise SFBError('hmac')
    try:
        dec = Cipher(algorithms.AES(enc_key), modes.CBC(parsed.iv)).decryptor()
        padded = dec.update(parsed.ciphertext) + dec.finalize()
        unpad = padding.PKCS7(128).unpadder()
        return unpad.update(padded) + unpad.finalize()
    except ValueError:
        raise SFBError('decrypt')


def unpack_sfb(blob, public_key, master=None, seed=None):
    """验签 -> 取 Key -> 校验 HMAC -> 解密。返回 (header, zip_bytes)。

    master 与 seed 二选一：在线模式传服务端下发的 master，离线模式传内置种子。
    """
    parsed = parse_sfb(blob)
    verify_signature(blob, parsed, public_key)
    if master is None:
        if parsed.key_mode != KEY_OFFLINE or seed is None:
            raise SFBError('format', '缺少解密密钥')
        master = offline_master(seed, str(parsed.header.get('script_id', '')))
    zip_bytes = decrypt(blob, parsed, master)
    check_zip(zip_bytes)
    return parsed.header, zip_bytes


# ---- 设备端头文件 -----------------------------------------------------------
def keys_header(public_key, seed, placeholder=False):
    def block(raw):
        rows = [', '.join('0x%02x' % b for b in raw[i:i + 12]) for i in range(0, len(raw), 12)]
        return ',\n    '.join(rows)
    if placeholder:
        public_key, obf = bytes(65), bytes(32)
    else:
        mask = seed_mask(public_key)
        obf = bytes(a ^ b for a, b in zip(seed, mask))
    return ('// 由 tools/release_script.py keygen 生成。\n'
            '// 入库的是占位版本（全 0 公钥，设备端会拒绝一切 .sfb）；正式构建前用 keygen 覆盖。\n'
            '#ifndef SFB_KEYS_H\n#define SFB_KEYS_H\n\n'
            '#define SFB_KEYS_PLACEHOLDER %d\n\n'
            'static const unsigned char kSFBPublicKey[65] = {\n    %s\n};\n\n'
            '// 离线种子与 SHA256("zxs1-seed-mask" || 公钥) 异或后存放\n'
            'static const unsigned char kSFBSeedObf[32] = {\n    %s\n};\n\n#endif\n') % (
                1 if placeholder else 0, block(public_key), block(obf))
