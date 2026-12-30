"""Contract tests for v22: mmap shared-memory zero-copy frame transport, direct IOSurface BGRA capture, worker warm-up, and client timeout alignment."""
import inspect
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "iossfp" / "python"))

from iossfp.client import iossfp  # noqa: E402


class ShmZeroCopyMatchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.screen_h = (ROOT / "pccontrol" / "Screen.h").read_text(encoding="utf-8")
        cls.screen_xm = (ROOT / "pccontrol" / "Screen.xm").read_text(encoding="utf-8")
        cls.bridge_h = (ROOT / "pccontrol" / "PaddleOCRBridge.h").read_text(encoding="utf-8")
        cls.bridge_m = (ROOT / "pccontrol" / "PaddleOCRBridge.m").read_text(encoding="utf-8")
        cls.matcher_mm = (ROOT / "pccontrol" / "MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        cls.tweak_xm = (ROOT / "pccontrol" / "Tweak.xm").read_text(encoding="utf-8")
        cls.worker_main = (ROOT / "ocrworker" / "main.mm").read_text(encoding="utf-8")
        cls.cv_h = (ROOT / "ocrworker" / "TemplateMatchCV.h").read_text(encoding="utf-8")
        cls.cv_mm = (ROOT / "ocrworker" / "TemplateMatchCV.mm").read_text(encoding="utf-8")

    def test_screen_direct_iosurface_bgra_capture(self):
        self.assertIn("capturePortraitBGRAInto:(uint8_t *)dest", self.screen_h)
        self.assertIn("capturePortraitBGRAInto:(uint8_t *)dest", self.screen_xm)
        self.assertIn("IOSurfaceGetBaseAddress(screenSurface)", self.screen_xm)
        self.assertIn("IOSurfaceGetBytesPerRow(screenSurface)", self.screen_xm)
        self.assertIn("if ([self getScreenOrientation] != 1) return NO;", self.screen_xm)
        # Lock read-only AFTER CARenderServerRenderDisplay so GPU fence & CPU cache sync before memcpy.
        render_idx = self.screen_xm.index('CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);',
                                          self.screen_xm.index("capturePortraitBGRAInto:(uint8_t *)dest"))
        lock_idx = self.screen_xm.index("IOSurfaceLock(screenSurface, readOnly, NULL)", render_idx)
        unlock_idx = self.screen_xm.index("IOSurfaceUnlock(screenSurface, readOnly, NULL);", lock_idx)
        self.assertGreater(lock_idx, render_idx)
        self.assertGreater(unlock_idx, lock_idx)

    def test_bridge_mmap_shm_and_socket_buffers_and_warmup(self):
        self.assertIn("ZXMatchPixelFormatBGRA = 1", self.bridge_h)
        self.assertIn("- (void)warmWorkerAsync;", self.bridge_h)
        self.assertIn("fillFrameBuf:", self.bridge_h)
        self.assertIn("ZXShmInheritedFD = 3", self.bridge_m)
        self.assertIn("ensureSharedFrameBuffer", self.bridge_m)
        self.assertIn("mmap(NULL, ZXShmTotalBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)", self.bridge_m)
        self.assertIn("posix_spawn_file_actions_adddup2(&actions, _shmFd, ZXShmInheritedFD);", self.bridge_m)
        self.assertIn("SO_SNDBUF", self.bridge_m)
        self.assertIn("SO_RCVBUF", self.bridge_m)
        self.assertIn('memcpy(header, "ZXTS", 4);', self.bridge_m)
        self.assertIn('memcpy(header, "ZXTM", 4);', self.bridge_m)
        self.assertIn("IOS-SFP worker: started pid=%d shm=%d", self.bridge_m)
        self.assertIn("IOS-SFP match slow total=%.3fs", self.bridge_m)
        self.assertIn("[[ZXPaddleOCRBridge sharedBridge] warmWorkerAsync];", self.tweak_xm)

    def test_matcher_prefers_direct_bgra_into_shm_with_rgba_fallback(self):
        self.assertIn("zxCaptureScreenIntoBuffer", self.matcher_mm)
        self.assertIn("capturePortraitBGRAInto:dest capacity:capacity", self.matcher_mm)
        self.assertIn("ZXMatchPixelFormatBGRA", self.matcher_mm)
        self.assertIn("ZXMatchPixelFormatRGBA", self.matcher_mm)
        self.assertIn("fillFrameBuf:", self.matcher_mm)

    def test_worker_maps_inherited_shm_and_handles_zxts_and_bgra(self):
        self.assertIn("kShmInheritedFD = 3", self.worker_main)
        self.assertIn("mapInheritedShm", self.worker_main)
        self.assertIn('memcmp(bytes, "ZXTS", 4) == 0', self.worker_main)
        self.assertIn('memcmp(bytes, "ZXTM", 4) == 0', self.worker_main)
        frame_store_mm = (ROOT / "ocrworker" / "ZXSharedFrameStore.mm").read_text(encoding="utf-8")
        self.assertIn("(pixFmt == 1)", self.worker_main)
        self.assertIn("isBGRA:(BOOL)isBGRA;", self.cv_h)
        self.assertIn("frame.raw_is_bgra ? cv::COLOR_BGRA2BGR : cv::COLOR_RGBA2BGR", self.cv_mm + frame_store_mm)

    def test_client_match_templates_default_timeout_aligned(self):
        sig = inspect.signature(iossfp.match_templates)
        self.assertEqual(sig.parameters["timeout"].default, 25)


if __name__ == "__main__":
    unittest.main()
