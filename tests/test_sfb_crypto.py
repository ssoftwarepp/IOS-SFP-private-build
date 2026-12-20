import base64
import hashlib
import http.server
import io
import json
import os
import plistlib
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'tools'))

import release_script as cli  # noqa: E402
import sfb_crypto as sfb  # noqa: E402
from cryptography.hazmat.primitives import hashes  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import ec  # noqa: E402

VECTOR_PATH = ROOT / 'tests' / 'sfb_v1_vector.json'


def build_reference_vector():
    priv = ec.derive_private_key(
        0x11223344556677889900AABBCCDDEEFF11223344556677889900AABBCCDDEEFF,
        ec.SECP256R1(),
    )
    pub = sfb.public_bytes(priv)
    seed = bytes(range(0x20, 0x40))
    mask = sfb.seed_mask(pub)
    seed_obf = bytes(a ^ b for a, b in zip(seed, mask))

    files = {
        'main.py': b'import pkg.helper\nprint(pkg.helper.greet())\n',
        'pkg/__init__.py': b'',
        'pkg/helper.py': b'def greet():\n    return "hello-sfb-v1"\n',
    }
    zip_bytes = sfb.build_zip(files)
    iv = bytes(range(0x10, 0x20))
    online_master = bytes(range(0x00, 0x20))
    online_header = {
        'script_id': 'demo_script',
        'version': '1.2.3',
        'build_code': 123,
        'entry': 'main.py',
        'min_platform': '1.0.2-sfp31',
    }
    online_blob = sfb.pack_sfb(zip_bytes, online_header, online_master, sfb.KEY_ONLINE, priv, iv=iv)

    off_master = sfb.offline_master(seed, 'demo_script')
    off_header = {
        'script_id': 'demo_script',
        'version': '1.2.3',
        'build_code': 124,
        'entry': 'main.py',
        'min_platform': '1.0.2-sfp31',
    }
    off_blob = sfb.pack_sfb(zip_bytes, off_header, off_master, sfb.KEY_OFFLINE, priv, iv=iv)

    tampered_sig = bytearray(online_blob)
    tampered_sig[12 + len(sfb.header_bytes(online_header)) + 16 + 4] ^= 0x01

    manifest_raw = json.dumps(
        {'schema': 1, 'script_id': 'demo_script', 'version': '1.2.3', 'build_code': 123},
        separators=(',', ':'),
    )
    manifest_sig = base64.b64encode(
        priv.sign(manifest_raw.encode('utf-8'), ec.ECDSA(hashes.SHA256()))
    ).decode('ascii')

    enc_key, mac_key = sfb.derive_keys(online_master)
    return {
        'public_key_hex': pub.hex(),
        'seed_hex': seed.hex(),
        'seed_obf_hex': seed_obf.hex(),
        'zip_sha256': hashlib.sha256(zip_bytes).hexdigest(),
        'zip_len': len(zip_bytes),
        'online': {
            'master_key_hex': online_master.hex(),
            'enc_key_hex': enc_key.hex(),
            'mac_key_hex': mac_key.hex(),
            'iv_hex': iv.hex(),
            'blob_hex': online_blob.hex(),
            'header': online_header,
        },
        'offline': {
            'derived_master_hex': off_master.hex(),
            'iv_hex': iv.hex(),
            'blob_hex': off_blob.hex(),
            'header': off_header,
        },
        'tampered_sig_hex': bytes(tampered_sig).hex(),
        'manifest_raw': manifest_raw,
        'manifest_sig_b64': manifest_sig,
    }


class SFBCryptoTests(unittest.TestCase):
    def test_online_and_offline_roundtrip_and_tamper_detection(self):
        priv = ec.generate_private_key(ec.SECP256R1())
        pub = sfb.public_bytes(priv)
        seed = os.urandom(32)
        master = os.urandom(32)
        raw_zip = sfb.build_zip({'main.py': b'print("ok")\n', 'sub/__init__.py': b'', 'sub/m.py': b'X = 42\n'})
        hdr = {'script_id': 'alpha', 'version': '1.0.0', 'build_code': 1, 'entry': 'main.py', 'min_platform': '1.0.0'}

        blob = sfb.pack_sfb(raw_zip, hdr, master, sfb.KEY_ONLINE, priv)
        got_hdr, got_zip = sfb.unpack_sfb(blob, pub, master=master)
        self.assertEqual(got_hdr, hdr)
        self.assertEqual(got_zip, raw_zip)

        # Flip 1 byte in ciphertext -> signature fails before decryption
        bad = bytearray(blob)
        ct_offset = 12 + len(sfb.header_bytes(hdr)) + 16 + 4
        bad[ct_offset] ^= 0x80
        with self.assertRaises(sfb.SFBError) as ctx:
            sfb.unpack_sfb(bytes(bad), pub, master=master)
        self.assertEqual(ctx.exception.code, 'signature')

        # Wrong key on validly signed blob -> HMAC fails
        wrong_master = bytes(b ^ 0xFF for b in master)
        with self.assertRaises(sfb.SFBError) as ctx:
            sfb.unpack_sfb(blob, pub, master=wrong_master)
        self.assertEqual(ctx.exception.code, 'hmac')

        # Truncated blob -> format error
        with self.assertRaises(sfb.SFBError) as ctx:
            sfb.unpack_sfb(blob[:20], pub, master=master)
        self.assertEqual(ctx.exception.code, 'format')

        # Offline mode roundtrip via seed
        off_master = sfb.offline_master(seed, 'alpha')
        off_blob = sfb.pack_sfb(raw_zip, hdr, off_master, sfb.KEY_OFFLINE, priv)
        got_hdr2, got_zip2 = sfb.unpack_sfb(off_blob, pub, seed=seed)
        self.assertEqual(got_hdr2, hdr)
        self.assertEqual(got_zip2, raw_zip)

    def test_reference_vector_file_matches_and_unpacks(self):
        self.assertTrue(VECTOR_PATH.is_file(), 'tests/sfb_v1_vector.json must exist')
        vec = json.loads(VECTOR_PATH.read_text(encoding='utf-8'))
        pub = bytes.fromhex(vec['public_key_hex'])
        seed = bytes.fromhex(vec['seed_hex'])
        self.assertEqual(bytes(a ^ b for a, b in zip(seed, sfb.seed_mask(pub))).hex(), vec['seed_obf_hex'])

        hdr1, z1 = sfb.unpack_sfb(
            bytes.fromhex(vec['online']['blob_hex']),
            pub,
            master=bytes.fromhex(vec['online']['master_key_hex']),
        )
        self.assertEqual(hdr1, vec['online']['header'])
        self.assertEqual(hashlib.sha256(z1).hexdigest(), vec['zip_sha256'])
        self.assertEqual(len(z1), vec['zip_len'])

        hdr2, z2 = sfb.unpack_sfb(bytes.fromhex(vec['offline']['blob_hex']), pub, seed=seed)
        self.assertEqual(hdr2, vec['offline']['header'])
        self.assertEqual(z2, z1)

        with self.assertRaises(sfb.SFBError) as ctx:
            sfb.unpack_sfb(
                bytes.fromhex(vec['tampered_sig_hex']),
                pub,
                master=bytes.fromhex(vec['online']['master_key_hex']),
            )
        self.assertEqual(ctx.exception.code, 'signature')

        # Manifest ECDSA signature matches raw UTF-8 bytes
        sfb.load_public(pub).verify(
            base64.b64decode(vec['manifest_sig_b64']),
            vec['manifest_raw'].encode('utf-8'),
            ec.ECDSA(hashes.SHA256()),
        )

    def test_no_compile_time_keys_baked_into_runner(self):
        self.assertFalse((ROOT / 'zxtouch-runner' / 'SFBKeys.h').exists(),
                         'Open platform build must not bake SFBKeys.h into zxtouch-runner')
        crypto_m = (ROOT / 'zxtouch-runner' / 'SFBCrypto.m').read_text(encoding='utf-8')
        self.assertNotIn('SFBKeys.h', crypto_m)
        self.assertIn('SFBWrapSecret', crypto_m)
        self.assertIn('SFBUnwrapSecret', crypto_m)

    def test_cli_keygen_pack_verify_and_publish(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            keys_dir = tmp_path / 'keys'
            cli.main(['keygen', '--out', str(keys_dir)])
            self.assertTrue((keys_dir / 'sfb_public_key.pem').is_file())
            self.assertTrue((keys_dir / 'sfb_public_key.b64').is_file())
            pub_b64 = (keys_dir / 'sfb_public_key.b64').read_text(encoding='utf-8').strip()
            raw_pub = base64.b64decode(pub_b64)
            self.assertEqual((len(raw_pub), raw_pub[0]), (65, 4))

            bdl = tmp_path / 'Demo.bdl'
            (bdl / 'sub').mkdir(parents=True)
            (bdl / 'info.plist').write_bytes(plistlib.dumps({'Entry': 'main.py', 'FrontApp': 'com.test.app'}))
            (bdl / 'main.py').write_text('import sub.mod\nprint(sub.mod.VAL)\n', encoding='utf-8')
            (bdl / 'sub' / '__init__.py').write_text('', encoding='utf-8')
            (bdl / 'sub' / 'mod.py').write_text('VAL = 7\n', encoding='utf-8')
            (bdl / 'index.html').write_text('<html></html>', encoding='utf-8')
            (bdl / 'settings.js').write_text('window.iosSfpSettingsSubmit=()=>true;', encoding='utf-8')
            (bdl / 'settings.json').write_text('{"secret":"keep"}', encoding='utf-8')
            (bdl / 'btn.png').write_bytes(b'\x89PNG\r\n\x1a\nfake')

            dist = tmp_path / 'dist'
            cli.main([
                'pack', str(bdl),
                '--script-id', 'demo_cli',
                '--version', '1.0.1',
                '--build', '101',
                '--keys', str(keys_dir),
                '--out', str(dist),
                '--changelog', 'init',
            ])
            cli.main(['verify', str(dist), '--keys', str(keys_dir)])

            # Ensure settings.json and info.plist are NOT packed into payload or ui or assets
            rel = json.loads((dist / 'release.json').read_text(encoding='utf-8'))
            manifest = json.loads(rel['manifest_raw'])
            self.assertEqual([a['name'] for a in manifest['assets']], ['btn.png'])
            with zipfile.ZipFile(dist / 'ui.zip') as zf:
                self.assertEqual(sorted(zf.namelist()), ['index.html', 'settings.js'])

            # Mock server publish test (check -> incremental upload -> publish)
            stored_blobs = {}
            published = []

            class Handler(http.server.BaseHTTPRequestHandler):
                def log_message(self, fmt, *args):
                    pass

                def do_POST(self):
                    length = int(self.headers.get('Content-Length', '0'))
                    raw = self.rfile.read(length)
                    if self.path == '/api/admin/releases/blobs/check':
                        req = json.loads(raw.decode('utf-8'))
                        missing = [s for s in req['sha256_list'] if s not in stored_blobs]
                        self._send(200, {'ok': True, 'missing': missing})
                    elif self.path == '/api/admin/releases/blobs':
                        sha = self.headers['X-Blob-Sha256']
                        self.assertEqual(hashlib.sha256(raw).hexdigest(), sha)
                        stored_blobs[sha] = raw
                        self._send(201, {'ok': True, 'blob': {'sha256': sha}})
                    elif self.path == '/api/admin/releases':
                        req = json.loads(raw.decode('utf-8'))
                        published.append(req)
                        self._send(201, {'ok': True, 'release': {'id': 1, 'build_code': 101}})
                    else:
                        self._send(404, {'ok': False})

                def _send(self, code, obj):
                    body = json.dumps(obj).encode('utf-8')
                    self.send_response(code)
                    self.send_header('Content-Type', 'application/json')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                assertEqual = self.assertEqual

            httpd = socketserver.TCPServer(('127.0.0.1', 0), Handler)
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            old_pw = os.environ.get('SFP_PASSWORD')
            os.environ['SFP_PASSWORD'] = 'testpass'
            try:
                cli.main(['publish', str(dist), '--server', f'http://127.0.0.1:{port}', '--user', 'admin'])
            finally:
                httpd.shutdown()
                httpd.server_close()
                if old_pw is None:
                    os.environ.pop('SFP_PASSWORD', None)
                else:
                    os.environ['SFP_PASSWORD'] = old_pw

            self.assertEqual(len(stored_blobs), 3)  # payload.sfb + ui.zip + btn.png
            self.assertEqual(len(published), 1)
            self.assertEqual(published[0]['manifest_raw'], rel['manifest_raw'])


if __name__ == '__main__':
    if '--write-vector' in sys.argv:
        (ROOT / 'zxtouch-runner' / 'SFBKeys.h').write_bytes(
            sfb.keys_header(bytes(65), bytes(32), placeholder=True).encode('utf-8')
        )
        VECTOR_PATH.write_bytes((json.dumps(build_reference_vector(), indent=2) + '\n').encode('utf-8'))
        print('Wrote SFBKeys.h and', VECTOR_PATH)
    else:
        unittest.main()
