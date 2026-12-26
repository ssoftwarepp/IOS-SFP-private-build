from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent


class IOSSFPBrandingTests(unittest.TestCase):
    def test_ios_app_and_package_names(self):
        app = (ROOT / 'app/iossfp/Info.plist').read_text(encoding='utf-8')
        self.assertIn('<key>CFBundleDisplayName</key>\n\t<string>IOS-SFP</string>', app)
        self.assertIn('<string>IOS-SFP</string>', app)
        for metadata in ('control', 'pccontrol/control'):
            content = (ROOT / metadata).read_text(encoding='utf-8')
            self.assertIn('Name: IOS-SFP', content)
            self.assertIn('Version: 1.0.2-sfp37-blackout20261226', content)
        html = (ROOT / 'app/iossfp/http/index.html').read_text(encoding='utf-8')
        self.assertIn('class="brand-title">IOS-SFP</h1>', html)

    def test_localized_trigger_mapping_and_numeric_editor(self):
        settings = (ROOT / 'app/iossfp/Settings/SettingsPageViewController.m').read_text(encoding='utf-8')
        self.assertIn('isEqualToString:@"音量加键"]) return ZX_TRIGGER_VOLUME_UP;', settings)
        self.assertIn('isEqualToString:@"主屏幕键"]) return ZX_TRIGGER_HOME;', settings)
        for name in ('Volume Up', 'Volume Down', 'Home Button', 'Script Finished Popup',
                     'Settings', 'Script Registry', 'Example Scripts'):
            self.assertNotIn('title:@"' + name + '"', settings)
        editor = (ROOT / 'app/iossfp/RecordingEditorViewController.m').read_text(encoding='utf-8')
        self.assertIn('[label containsString:@"坐标"]', editor)
        self.assertIn('[label containsString:@"秒"]', editor)
        self.assertIn('alertControllerWithTitle:@"录制编辑器"', editor)
    def test_chinese_add_menu_preserves_import_actions(self):
        import xml.etree.ElementTree as ET
        path = ROOT / 'app/iossfp/ScriptManagement/zh-Hans.lproj/AdderPopOverViewController.xib'
        root = ET.parse(path).getroot()
        buttons = {button.find('state').get('title'): button for button in root.iter('button')}
        for title, selector in (('新建文件夹', 'createFolderButtonClick:'),
                                ('新建脚本', 'createScriptButtonClick:'),
                                ('导入图片', 'importImageButtonClick:'),
                                ('导入文件', 'importFileButtonClick:')):
            self.assertIn(title, buttons)
            self.assertEqual(buttons[title].find('connections/action').get('selector'), selector)

    def test_legacy_identifiers_removed_except_about_dialog(self):
        import re
        pat = re.compile(r'zxtouch|com\.zjx|Jason|Epic0001|SimulateTouch|softwarpp', re.I)
        about_rel = 'app/iossfp/Settings/SettingsPageViewController.m'
        about_text = (ROOT / about_rel).read_text(encoding='utf-8')
        self.assertIn('致谢：底层原型源自开源项目 ZXTouch（Jason Z）及 iOS 15–18 无根移植（Epic0001）', about_text)

        key_files = [
            'control', 'pccontrol/control', 'appdelegate/control', 'iossfp-binary/control',
            'Makefile', 'pccontrol/Makefile', 'iossfp-runner/Makefile', 'ocrworker/Makefile',
            'layout/DEBIAN/postinst', 'layout/DEBIAN/postinst-roothide', 'layout/DEBIAN/prerm',
            'app/iossfp.xcodeproj/project.pbxproj', 'app/iossfp/Info.plist',
            'app/app-entitlements.plist', 'app/shortcutext-entitlements.plist',
            'app/iossfp/RemoteDashboardServer.m', 'app/iossfp/http/index.html',
            'pccontrol/Config.h', 'pccontrol/Task.xm', 'pccontrol/DeviceControl.mm',
            'pccontrol/ScriptSettings.xm', 'pccontrol/Popup.xm', 'pccontrol/Tweak.xm',
            'iossfp-runner/CloudUpdater.m', 'iossfp-runner/SFBExecutor.m',
            'iossfp-runner/DeviceHealth.h', 'iossfp-runner/DeviceHealth.m',
            'iossfp-binary/entitlements.plist', 'iossfp-binary/main.mm',
            'app/iossfp/CloudUpdateHelper.h',
            'layout/usr/share/iossfp/python/iossfp/client.py',
            'README.md', 'API_REFERENCE.md', 'SCRIPT_SETTINGS.md', 'CLOUD_UPDATE.md',
        ]
        for rel in key_files:
            content = (ROOT / rel).read_text(encoding='utf-8')
            self.assertIsNone(pat.search(content), f'Unexpected legacy identifier in {rel}')


if __name__ == '__main__':
    unittest.main()
