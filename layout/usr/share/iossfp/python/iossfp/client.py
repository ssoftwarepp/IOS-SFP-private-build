import logging
import os
import time
import socket
import math
from contextlib import contextmanager
from iossfp import tasktypes
from iossfp import datahandler
from iossfp import kbdtasktypes
from iossfp import deviceinfotasktypes
from iossfp import colorsearchtasktypes

_HY_FLOW_SLOW_MS = 500.0


def _should_log_hy_flow(elapsed_ms, has_error=False):
    if has_error or elapsed_ms >= _HY_FLOW_SLOW_MS:
        return True
    trace = os.environ.get("IOSSFP_TRACE_FLOW", "").strip().lower()
    if trace in ("1", "true", "yes", "on"):
        return True
    return logging.getLogger("iossfp").getEffectiveLevel() <= logging.DEBUG


class IOSSFP:
    @staticmethod
    def _enable_tcp_nodelay(sock):
        if hasattr(sock, "setsockopt"):
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass

    def __init__(self, ip):
        self._ip = str(ip)
        self.s = socket.socket()
        self._recv_buffer = bytearray()
        self._last_frame_id = None
        self._enable_tcp_nodelay(self.s)
        self.s.connect((self._ip, 6000))
        time.sleep(0.1)

    def reconnect(self):
        """Replace the connection without retaining bytes from the previous stream."""
        self.s.close()
        self._recv_buffer.clear()
        self._last_frame_id = None
        connection = socket.socket()
        try:
            self._enable_tcp_nodelay(connection)
            connection.connect((self._ip, 6000))
        except OSError:
            connection.close()
            raise
        self.s = connection

    def _retry_ax_query(self, timeout, query):
        try:
            with self._ax_deadline(timeout):
                return query()
        except TimeoutError:
            if not hasattr(self, "_ip") or self.s.fileno() != -1:
                raise
            self.reconnect()
            with self._ax_deadline(timeout):
                return query()

    @contextmanager
    def _ax_deadline(self, timeout, operation="AX query"):
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or timeout <= 0:
            raise ValueError("AX timeout must be a finite number of seconds greater than zero")
        previous = self.s.gettimeout()
        self._ax_deadline_at = time.monotonic() + timeout
        timed_out = False
        try:
            self._ax_remaining()
            yield
            self._ax_remaining()
        except (socket.timeout, TimeoutError):
            timed_out = True
            self.s.close()
            self._recv_buffer.clear()
            raise TimeoutError("IOS-SFP {} exceeded {} seconds; reconnect the client".format(operation, timeout)) from None
        finally:
            del self._ax_deadline_at
            if not timed_out and getattr(self.s, "fileno", lambda: 0)() != -1:
                self.s.settimeout(previous)

    def _ax_remaining(self):
        deadline = getattr(self, "_ax_deadline_at", None)
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("AX query deadline exceeded")
            self.s.settimeout(remaining)

    def _recv_line(self, max_bytes=None):
        """Receive one CRLF line, leaving the next packet in the buffer."""
        delimiter = b"\r\n"
        while True:
            delimiter_index = self._recv_buffer.find(delimiter)
            if delimiter_index >= 0:
                line_end = delimiter_index + len(delimiter)
                if max_bytes is not None and line_end > max_bytes:
                    self._recv_buffer.clear()
                    self.s.close()
                    raise RuntimeError("IOS-SFP point response header exceeds 65536 bytes; reconnect the client")
                line = bytes(self._recv_buffer[:line_end])
                del self._recv_buffer[:line_end]
                return line
            if max_bytes is not None and len(self._recv_buffer) > max_bytes:
                self._recv_buffer.clear()
                self.s.close()
                raise RuntimeError("IOS-SFP point response header exceeds 65536 bytes; reconnect the client")
            self._ax_remaining()
            chunk = self.s.recv(4096)
            if not chunk:
                raise ConnectionError("IOS-SFP connection closed before a complete response header was received")
            self._recv_buffer.extend(chunk)
            if max_bytes is None and len(self._recv_buffer) > 1024 * 1024:
                raise RuntimeError("IOS-SFP response header exceeds 1 MiB")

    def _recv_exact(self, size):
        """Receive exactly size bytes, preserving any following response bytes."""
        if size < 0:
            raise ValueError("size must not be negative")

        while len(self._recv_buffer) < size:
            remaining = size - len(self._recv_buffer)
            self._ax_remaining()
            chunk = self.s.recv(remaining)
            if not chunk:
                raise ConnectionError(
                    "IOS-SFP connection closed after {}/{} screenshot bytes".format(
                        len(self._recv_buffer), size
                    )
                )
            self._recv_buffer.extend(chunk)

        data = bytes(self._recv_buffer[:size])
        del self._recv_buffer[:size]
        return data

    def _recv_response(self):
        return datahandler.decode_socket_data(self._recv_line())

    def screenshot(self, timeout=15, *, region=None, format="png", quality=80) -> bytes:
        """Capture PNG/JPEG bytes within one total deadline; optionally crop on-device to (x, y, width, height) physical pixels."""
        region_args = None
        if region is not None:
            if not isinstance(region, (list, tuple)) or len(region) != 4:
                raise ValueError("screenshot region must be a 4-item sequence (x, y, width, height)")
            coords = []
            for coord in region:
                if isinstance(coord, bool) or not isinstance(coord, (int, float)) or not math.isfinite(coord):
                    raise ValueError("screenshot region coordinates must be finite numbers")
                coords.append(int(coord))
            x, y, width, height = coords
            if x < 0 or y < 0 or width <= 0 or height <= 0 or x > 10000 or y > 10000 or width > 10000 or height > 10000:
                raise ValueError("screenshot region coordinates out of range")
            region_args = (x, y, width, height)
        if not isinstance(format, str):
            raise ValueError("screenshot format must be 'png' or 'jpeg'")
        fmt = format.strip().lower()
        if fmt == "jpg":
            fmt = "jpeg"
        if fmt not in ("png", "jpeg"):
            raise ValueError("screenshot format must be 'png' or 'jpeg'")
        if isinstance(quality, bool) or not isinstance(quality, int) or quality < 1 or quality > 100:
            raise ValueError("screenshot quality must be an integer in 1..100")
        with self._ax_deadline(timeout, operation="screenshot"):
            return self._screenshot(region=region_args, format=fmt, quality=quality)

    def _screenshot(self, region=None, format="png", quality=80):
        expected_mime = "image/jpeg" if format == "jpeg" else "image/png"
        if region is None and format == "png":
            self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT))
        elif region is None:
            self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT, format, quality))
        elif format == "png":
            self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT, *region))
        else:
            self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT, *region, format, quality))

        header = self._recv_line()[:-2]
        fields = header.split(b";;")
        if not fields or fields[0] != b"0":
            error_message = "Unknown screenshot error"
            if len(fields) >= 2 and fields[1]:
                error_message = fields[1].decode("utf-8", errors="replace")
            raise RuntimeError("IOS-SFP screenshot failed: {}".format(error_message))

        if len(fields) != 3:
            raise RuntimeError("Malformed IOS-SFP screenshot response header")

        try:
            content_type = fields[1].decode("ascii")
            content_length = int(fields[2].decode("ascii"))
        except (UnicodeDecodeError, ValueError) as error:
            raise RuntimeError("Malformed IOS-SFP screenshot response header") from error

        if content_type != expected_mime:
            raise RuntimeError("Unexpected IOS-SFP screenshot content type: {}".format(content_type))
        if content_length <= 0:
            raise RuntimeError("Invalid IOS-SFP screenshot content length: {}".format(content_length))

        return self._recv_exact(content_length)

    @staticmethod
    def crop_image(image, region, *, format="jpeg", quality=80) -> bytes:
        """Crop an existing PNG/JPEG image (bytes, bytearray, or file path) to (x, y, width, height) and re-encode."""
        import io
        if not isinstance(region, (list, tuple)) or len(region) != 4:
            raise ValueError("crop_image region must be a 4-item sequence (x, y, width, height)")
        coords = []
        for coord in region:
            if isinstance(coord, bool) or not isinstance(coord, (int, float)) or not math.isfinite(coord):
                raise ValueError("crop_image region coordinates must be finite numbers")
            coords.append(int(coord))
        x, y, width, height = coords
        if x < 0 or y < 0 or width <= 0 or height <= 0:
            raise ValueError("crop_image region coordinates out of range")
        if not isinstance(format, str):
            raise ValueError("crop_image format must be 'png' or 'jpeg'")
        fmt = format.strip().lower()
        if fmt == "jpg":
            fmt = "jpeg"
        if fmt not in ("png", "jpeg"):
            raise ValueError("crop_image format must be 'png' or 'jpeg'")
        if isinstance(quality, bool) or not isinstance(quality, int) or quality < 1 or quality > 100:
            raise ValueError("crop_image quality must be an integer in 1..100")

        if isinstance(image, (bytes, bytearray, memoryview)):
            raw_bytes = bytes(image)
        elif isinstance(image, (str, os.PathLike)):
            with open(image, "rb") as fh:
                raw_bytes = fh.read()
        else:
            raise TypeError("crop_image expects bytes or a file path")

        try:
            from PIL import Image
        except ImportError as exc:
            raise RuntimeError(
                "crop_image requires Pillow (PIL); use screenshot(region=..., format=...) for zero-dependency on-device cropping"
            ) from exc

        with Image.open(io.BytesIO(raw_bytes)) as img:
            img_w, img_h = img.size
            if x >= img_w or y >= img_h or x + width > img_w or y + height > img_h:
                raise ValueError(
                    "crop_image region ({}, {}, {}, {}) exceeds image bounds ({}x{})".format(
                        x, y, width, height, img_w, img_h
                    )
                )
            cropped = img.crop((x, y, x + width, y + height))
            buf = io.BytesIO()
            if fmt == "jpeg":
                if cropped.mode not in ("RGB", "L"):
                    cropped = cropped.convert("RGB")
                cropped.save(buf, format="JPEG", quality=quality, optimize=True)
            else:
                cropped.save(buf, format="PNG")
            return buf.getvalue()

    def touch(self, type, finger_index, x, y):
        """Perform a touch event

        :param type: touch type
        :param finger_index: which finger you want to perform touch
        :param x: x coordinate
        :param y: y coordinate
        :return: None
        """
        self._last_frame_id = None
        if int(type) > 19:
            print("Touch index should not be greater than 19.")
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PERFORM_TOUCH,
                                                   '1{}{:02d}{:05d}{:05d}'.format(type, finger_index, int(x * 10),
                                                                                  int(y * 10))))

    def touch_with_list(self, touch_list: list):
        """Perform touch events with a list of events
        touch list should be a list of dictionary that you want to perform touch with following format

        :param touch_list: [{"type": ?, "finger_index": ?, "x": ?, "y": ?}]
        :return: None
        """
        self._last_frame_id = None
        event_data = ''
        for touch_event in touch_list:
            event_data += '{}{:02d}{:05d}{:05d}'.format(touch_event['type'], touch_event['finger_index'],
                                                        touch_event['x'] * 10,
                                                        touch_event['y'] * 10)
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PERFORM_TOUCH, str(len(touch_list)) + event_data))

    def switch_to_app(self, bundle_identifier):
        """Bring an application to foreground

        :param bundle_identifier: the bundle identifier of the application
        :return: Result tuple

        The format of the result tuple:
        result_tuple[0]: True if no error happens when executing the command on your device. False otherwise
        result_tuple[1]: error info if result_tuple[0] == False. Otherwise ""
        """
        self._last_frame_id = None
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PROCESS_BRING_FOREGROUND, bundle_identifier))
        return self._recv_response()

    @staticmethod
    def _require_bundle_id(bundle_id):
        if not isinstance(bundle_id, str) or not bundle_id or ";;" in bundle_id or any(ord(ch) < 32 or ord(ch) == 127 for ch in bundle_id):
            raise ValueError("bundle_id must be a nonempty Bundle ID without control characters")
        return bundle_id

    def kill_process(self, bundle_id):
        """Terminate a Bundle ID; 1 means exited or request accepted if state is unavailable, 0 means idle."""
        self._last_frame_id = None
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_KILL_PROCESS, self._require_bundle_id(bundle_id)))
        success, result = self._recv_response()
        if not success:
            return False, result
        return True, int(result[0])

    def get_installed_apps(self):
        """Return {'apps': [{'bundleId': ..., 'name': ..., 'type': ...}]} from the device."""
        return self._json_request(tasktypes.TASK_LIST_INSTALLED_APPS)

    def clear_app_data(self, bundle_id):
        """Terminate an installed app, verify its exit, then clear its data container."""
        return self._json_request(tasktypes.TASK_CLEAR_APP_DATA, self._require_bundle_id(bundle_id))

    def get_foreground_process_name(self):
        """Return the foreground application's executable name."""
        return self._json_request(tasktypes.TASK_GET_FOREGROUND_PROCESS_NAME)["name"]

    def show_alert_box(self, title, content, duration):
        """Show alert box on device

        Args:
            title: title of the alert box
            content: content of the alert box
            duration: the time the alert box shows before disappear

        Returns:
            Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_SHOW_ALERT_BOX, title, content, duration))
        return self._recv_response()

    def run_shell_command(self, command):
        """Run shell command on device as root

        :param command: command to run
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_RUN_SHELL, command))
        return self._recv_response()

    def prompt_input(self, title="IOS-SFP", message="", placeholder="", default_value=""):
        """Ask the user for text using a native alert.

        Returns:
            Result tuple: (success?, entered_text/error_message)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PROMPT_INPUT, title, message, placeholder, default_value))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0] if len(result[1]) else ""

    def start_touch_recording(self):
        """Start recording touch events

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TOUCH_RECORDING_START))
        return self._recv_response()

    def stop_touch_recording(self):
        """Stop recording touch events

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TOUCH_RECORDING_STOP))
        return self._recv_response()

    def accurate_usleep(self, microseconds):
        """Don't know why, but python on ios will not sleep accurately sometimes. So you can use this to sleep

        :param microseconds: microseconds to sleep
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_USLEEP, microseconds))
        return self._recv_response()

    def play_script(self, script_absolute_path, *, skip_settings=False):
        """Play a script (set skip_settings=True to bypass pre-run ui.json/index.html settings UI).

        :param script_absolute_path: the absolute path of the script
        :param skip_settings: skip pre-run settings sheet when True
        :return: Result tuple: (success?, error_message/return value)
        """
        if not isinstance(skip_settings, bool):
            raise ValueError("skip_settings must be a bool")
        arg = script_absolute_path
        if skip_settings:
            arg = "{};;skipSettings=1".format(script_absolute_path)
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PLAY_SCRIPT, arg))
        return self._recv_response()

    def force_stop_script_play(self):
        """Force stopping playing current script"""
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_PLAY_SCRIPT_FORCE_STOP))
        return self._recv_response()

    def image_match(self, template_path, acceptable_value=0.8, max_try_times=2, scaleRation=0.8):
        """Get the coordinate of a image

        :param template_path: template path on your ios device
        :param acceptable_value: for a successful match, the acceptable value
        :param max_try_times: how many times you want to try with different size of the template
        :param scaleRation: for each time you try, what the template size should be

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TEMPLATE_MATCH, template_path, max_try_times,
                                                   acceptable_value, scaleRation))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, {"x": result[1][0], "y": result[1][1], "width": result[1][2], "height": result[1][3]}

    def show_toast(self, toast_type, content, duration, position=0, fontSize=0):
        """Show toast on ios device

        :param type: type of the toast.
        :param content: content of the toast
        :param duration: duration of the toast
        :param position: position of the toast. 0 for top, 1 for bottom
        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_SHOW_TOAST, toast_type, content, duration, position,
                                                   fontSize))
        return self._recv_response()

    def pick_color(self, x, y):
        """Get the rgb value from the screen. The format returned is (red, green, blue)

        :param x: x coordinate of the point on the screen
        :param y: y coordinate of the point on the screen
        :return: Result tuple: (success?, error_message/dictionary that stores the result)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_COLOR_PICKER, x, y))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, {"red": result[1][0], "green": result[1][1], "blue": result[1][2]}

    def search_color(self, region, red_min, red_max, green_min, green_max, blue_min, blue_max, pixel_to_skip = 0):
        """Search color from a region

        Args:
            region: a tuple containing start_x, start_y, width, height of the region to search. Format: (x, y, width, height)
            red_min: min value of the red color of the point to search.
            red_max: max value of the red color of the point to search.
            green_min: min value of the green color of the point to search.
            green_max: max value of the green color of the point to search.
            blue_min: min value of the blue color of the point to search.
            blue_max: max value of the blue color of the point to search.
            pixel_to_skip: how many pixel to skip when searching.
                            For example, if the value is 1, and the start point is (0,0). Then it will only search for (0, 0), (0, 2), (0, 4) .... (2, 0), (2, 2)
                            For example, if the value is 2, and the start point is (0,0). Then it will only search for (0, 0), (0, 3), (0, 5) .... (3, 0), (3, 2)

        Returns:
            Result tuple: (success?, error_message/return value)

            if the operation successes, the return value will be an array of texts in the region.
        """
        if len(region) != 4:
            raise RuntimeError("The format of the region should be (x, y, width, height)")
            return

        self.s.send(datahandler.format_socket_data(tasktypes.TASK_COLOR_SEARCHER, colorsearchtasktypes.SEARCH_RGB_SINGLE_POINT, region[0], region[1], region[2], region[3], red_min, red_max, green_min, green_max, blue_min, blue_max, pixel_to_skip))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, {"x": result[1][0], "y": result[1][1], "red": result[1][2], "green": result[1][3], "blue": result[1][4]}



    def show_keyboard(self):
        """Show the keyboard

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_VIRTUAL_KEYBOARD, 2))
        return self._recv_response()

    def hide_keyboard(self):
        """hide the keyboard

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_VIRTUAL_KEYBOARD, 1))
        return self._recv_response()

    def paste_from_clipboard(self):
        """paste text from clip board

        :return: Result tuple: (success?, error_message/return value)
        """
        self.s.sendall(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_PASTE_FROM_CLIPBOARD))
        return self._recv_response()

    def get_text_from_clipboard(self):
        """Return (True, text) or (False, error), preserving newlines and separators."""
        try:
            return True, self._json_request(tasktypes.TASK_GET_CLIPBOARD_TEXT)["text"]
        except RuntimeError as error:
            return False, str(error)

    def set_clipboard_text(self, text):
        """Set a Unicode string on the device clipboard; return (success, result)."""
        import base64
        if not isinstance(text, str):
            raise TypeError("text must be str")
        payload = base64.b64encode(text.encode("utf-8")).decode("ascii")
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_SET_CLIPBOARD_TEXT, payload))
        return self._recv_response()

    def input_text(self, text):
        """Insert Unicode text into the focused field in one request."""
        import base64
        if not isinstance(text, str):
            raise TypeError("text must be str")
        payload = base64.b64encode(text.encode("utf-8")).decode("ascii")
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_INPUT_TEXT, payload))
        return self._recv_response()

    def type_text(self, text, delay_ms=50):
        """Send text one character at a time, with a delay in milliseconds."""
        if not isinstance(text, str):
            raise TypeError("text must be str")
        if isinstance(delay_ms, bool) or not isinstance(delay_ms, (int, float)) or not math.isfinite(delay_ms) or delay_ms < 0:
            raise ValueError("delay_ms must be a nonnegative finite number")
        for char in text.replace("\r\n", "\n"):
            if char == "\n" or char == "\r":
                self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_PRESS_KEY, "enter", 50))
            else:
                self.s.sendall(datahandler.format_socket_data(
                    tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_INSERT_TEXT, char))
            result = self._recv_response()
            if not result[0]:
                return result
            if delay_ms:
                time.sleep(delay_ms / 1000)
        return True, ""

    def press_key(self, key):
        """Press enter, tab, delete, backspace, space or an arrow key."""
        if not isinstance(key, str) or key.lower() not in (
            "enter", "return", "tab", "delete", "del", "backspace", "space",
            "up", "down", "left", "right"):
            raise ValueError("unsupported key")
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_PRESS_KEY, key.lower(), 50))
        return self._recv_response()

    def press_home(self, duration=100):
        """Press and release the Home button (duration in milliseconds)."""
        return self._press_button("home", duration)

    def press_power(self, duration=100):
        """Press and release the Power button (duration in milliseconds)."""
        return self._press_button("power", duration)

    def press_volume_up(self, duration=100):
        """Press and release the Volume Up button (duration in milliseconds)."""
        return self._press_button("volume_up", duration)

    def press_volume_down(self, duration=100):
        """Press and release the Volume Down button (duration in milliseconds)."""
        return self._press_button("volume_down", duration)

    def press_mute(self, duration=100):
        """Press and release the Mute consumer key (duration in milliseconds)."""
        return self._press_button("mute", duration)

    def _press_button(self, button, duration):
        if isinstance(duration, bool) or not isinstance(duration, (int, float)) or not math.isfinite(duration) or duration < 1 or duration > 5000:
            raise ValueError("duration must be between 1 and 5000 milliseconds")
        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_PRESS_KEY, button, int(duration)))
        return self._recv_response()

    def _device_control(self, action, **params):
        payload = {"action": action}
        payload.update(params)
        try:
            result = self._json_query(tasktypes.TASK_DEVICE_CONTROL, payload)
        except RuntimeError as error:
            return False, str(error)
        if not isinstance(result, dict):
            return False, "invalid device control response"
        if not result.get("ok"):
            return False, str(result.get("error") or "device control failed")
        return True, result

    def open_url(self, url):
        """Open a URL or URL scheme via SpringBoard UIApplication / LSApplicationWorkspace."""
        if not isinstance(url, str) or not url.strip():
            raise ValueError("url must be a non-empty string")
        return self._device_control("open_url", url=url.strip())

    def get_screen_state(self):
        """Query lock/screen/dim/brightness/blackout status from SpringBoard."""
        return self._device_control("get_screen_state")

    def set_blackout(self, enabled, wake_on_touch=True):
        """Enable or disable display blackout mode (0uA hardware panel off without locking, scripts keep running)."""
        if not isinstance(enabled, bool):
            raise TypeError("enabled must be bool")
        if not isinstance(wake_on_touch, bool):
            raise TypeError("wake_on_touch must be bool")
        params = {"enabled": enabled}
        if not wake_on_touch:
            params["wake_on_touch"] = False
        return self._device_control("set_blackout", **params)

    def unlock_screen(self):
        """Directly unlock a passwordless lock screen (rejects passcode-locked devices)."""
        return self._device_control("unlock_screen")

    def wake_screen(self, go_home=False, unlock=True):
        """Wake display (and exit blackout). When unlock=True, unlock passwordless lock screen; when go_home=True, also navigate to Home."""
        if not isinstance(go_home, bool):
            raise TypeError("go_home must be bool")
        if not isinstance(unlock, bool):
            raise TypeError("unlock must be bool")
        params = {"go_home": go_home}
        if not unlock:
            params["unlock"] = False
        return self._device_control("wake_screen", **params)

    def get_brightness(self):
        """Return (True, brightness_float_0_to_1) or (False, error)."""
        ok, res = self._device_control("get_brightness")
        if not ok:
            return False, res
        return True, float(res["brightness"])

    def set_brightness(self, level):
        """Set display brightness level in [0.0, 1.0]."""
        if isinstance(level, bool) or not isinstance(level, (int, float)) or not math.isfinite(level) or level < 0.0 or level > 1.0:
            raise ValueError("level must be a finite number between 0.0 and 1.0")
        return self._device_control("set_brightness", level=float(level))

    def get_volume(self):
        """Return (True, {'ok': True, 'volume': float, 'muted': bool}) or (False, error)."""
        return self._device_control("get_volume")

    def set_volume(self, level):
        """Set media Audio/Video volume level in [0.0, 1.0]."""
        if isinstance(level, bool) or not isinstance(level, (int, float)) or not math.isfinite(level) or level < 0.0 or level > 1.0:
            raise ValueError("level must be a finite number between 0.0 and 1.0")
        return self._device_control("set_volume", level=float(level))

    def set_mute(self, muted=True):
        """Mute or unmute ringer and media volume (level=0 when muting)."""
        if not isinstance(muted, bool):
            raise TypeError("muted must be bool")
        return self._device_control("set_mute", muted=muted)

    def get_network_state(self):
        """Query current airplane, wifi, and cellular enablement flags."""
        return self._device_control("get_network_state")

    def set_network(self, *, airplane=None, wifi=None, cellular=None):
        """Toggle airplane mode, Wi-Fi, and/or cellular data. Pass booleans for fields to change."""
        params = {}
        for name, value in (("airplane", airplane), ("wifi", wifi), ("cellular", cellular)):
            if value is not None:
                if not isinstance(value, bool):
                    raise TypeError("{} must be bool".format(name))
                params[name] = value
        if not params:
            raise ValueError("at least one of airplane, wifi, or cellular must be specified")
        return self._device_control("set_network", **params)

    def set_airplane_mode(self, enabled):
        """Enable or disable Airplane Mode."""
        return self.set_network(airplane=enabled)

    def set_wifi(self, enabled):
        """Enable or disable Wi-Fi."""
        return self.set_network(wifi=enabled)

    def set_cellular(self, enabled):
        """Enable or disable Cellular Data."""
        return self.set_network(cellular=enabled)

    def cycle_airplane_mode(self, wait_s=3.0):
        """Toggle Airplane Mode ON, wait wait_s seconds, then turn OFF (for cellular IP rotation)."""
        if isinstance(wait_s, bool) or not isinstance(wait_s, (int, float)) or not math.isfinite(wait_s) or wait_s < 0.0 or wait_s > 60.0:
            raise ValueError("wait_s must be between 0 and 60 seconds")
        ok, res = self.set_airplane_mode(True)
        if not ok:
            return False, res
        if wait_s > 0:
            time.sleep(wait_s)
        return self.set_airplane_mode(False)

    def get_vpn_state(self):
        """Query system VPN connection state and list all configured VPN profiles."""
        return self._device_control("get_vpn_state")

    def list_vpns(self):
        """Return (True, list_of_vpn_dicts) or (False, error)."""
        ok, res = self.get_vpn_state()
        if not ok:
            return False, res
        return True, list(res.get("vpns") or [])

    def set_vpn(self, enabled, name=None):
        """Connect or disconnect the active system VPN, or switch to a named VPN profile."""
        if not isinstance(enabled, bool):
            raise TypeError("enabled must be bool")
        params = {"enabled": enabled}
        if name is not None:
            if not isinstance(name, str) or not name.strip():
                raise ValueError("name must be a non-empty string when provided")
            params["name"] = name.strip()
        return self._device_control("set_vpn", **params)

    def get_system_alert(self):
        """Inspect any active SpringBoard system alert (low battery, update, iTunes, permissions)."""
        return self._device_control("get_system_alert")

    def dismiss_system_alert(self, button=None):
        """Dismiss the active SpringBoard system alert (optionally clicking a specific button title)."""
        params = {}
        if button is not None:
            if not isinstance(button, str) or not button.strip():
                raise ValueError("button must be a non-empty string when provided")
            params["button"] = button.strip()
        return self._device_control("dismiss_system_alert", **params)

    def get_device_health(self, action="status", *, limit=None, since_ms=None, clear=False):
        """Query battery/SMC charge limit, thermal, memory, storage, history, or alerts.

        action: 'status' | 'history' | 'alerts'
        """
        if not isinstance(action, str) or action.strip().lower() not in ("status", "history", "alerts"):
            raise ValueError("action must be 'status', 'history', or 'alerts'")
        if not isinstance(clear, bool):
            raise TypeError("clear must be bool")
        params = {"subaction": action.strip().lower()}
        if limit is not None:
            if isinstance(limit, bool) or not isinstance(limit, int) or limit < 1 or limit > 1440:
                raise ValueError("limit must be an integer between 1 and 1440")
            params["limit"] = limit
        if since_ms is not None:
            if isinstance(since_ms, bool) or not isinstance(since_ms, (int, float)) or not math.isfinite(since_ms) or since_ms < 0:
                raise ValueError("since_ms must be a non-negative finite number")
            params["since_ms"] = since_ms
        if clear:
            params["clear"] = True
        return self._device_control("get_device_health", **params)

    def configure_device_health(self, *, charge_limit=None, charge_mode=None, thermal=None, alerts=None):
        """Update persistent battery charge-limit (SMC CHTE), thermal guard, and alert thresholds."""
        params = {}
        if charge_limit is not None:
            if not isinstance(charge_limit, dict):
                raise TypeError("charge_limit must be dict")
            cl = dict(charge_limit)
            if "enabled" in cl and not isinstance(cl["enabled"], bool):
                raise TypeError("charge_limit['enabled'] must be bool")
            low = cl.get("low")
            high = cl.get("high")
            for k, v in (("low", low), ("high", high)):
                if v is not None:
                    if isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v):
                        raise ValueError("charge_limit['{}'] must be a finite number".format(k))
            if low is not None and (low < 5 or low >= 100):
                raise ValueError("charge_limit['low'] must be between 5 and 99")
            if high is not None and (high <= 5 or high > 100):
                raise ValueError("charge_limit['high'] must be between 6 and 100")
            if low is not None and high is not None and low >= high:
                raise ValueError("charge_limit requires 5 <= low < high <= 100")
            params["chargeLimit"] = cl
        if charge_mode is not None:
            if not isinstance(charge_mode, str) or charge_mode.strip().lower() not in ("auto", "inhibit", "allow"):
                raise ValueError("charge_mode must be 'auto', 'inhibit', or 'allow'")
            params["chargeMode"] = charge_mode.strip().lower()
        if thermal is not None:
            if not isinstance(thermal, dict):
                raise TypeError("thermal must be dict")
            th = dict(thermal)
            if "enabled" in th and not isinstance(th["enabled"], bool):
                raise TypeError("thermal['enabled'] must be bool")
            params["thermal"] = th
        if alerts is not None:
            if not isinstance(alerts, dict):
                raise TypeError("alerts must be dict")
            params["alerts"] = dict(alerts)
        if not params:
            raise ValueError("at least one of charge_limit, charge_mode, thermal, or alerts must be specified")
        return self._device_control("configure_device_health", **params)

    def set_charge_limit(self, enabled, low=50, high=80):
        """Enable or disable SMC battery swell-prevention charge limit (default 50%-80%)."""
        if not isinstance(enabled, bool):
            raise TypeError("enabled must be bool")
        if (isinstance(low, bool) or isinstance(high, bool)
                or not isinstance(low, (int, float)) or not isinstance(high, (int, float))
                or not math.isfinite(low) or not math.isfinite(high)
                or low < 5 or high > 100 or low >= high):
            raise ValueError("charge limit requires 5 <= low < high <= 100")
        return self.configure_device_health(charge_limit={"enabled": enabled, "low": low, "high": high})

    def get_process_memory(self, process=None, limit=15):
        """Return top processes sorted by physical memory footprint (proc_pid_rusage)."""
        params = {}
        if process is not None:
            if not isinstance(process, str) or not process.strip():
                raise ValueError("process must be a non-empty string when provided")
            params["process"] = process.strip()
        if isinstance(limit, bool) or not isinstance(limit, int) or limit < 1 or limit > 100:
            raise ValueError("limit must be an integer between 1 and 100")
        params["limit"] = limit
        return self._device_control("get_process_memory", **params)

    def get_system_metrics(self, duration_ms=2000, interval_ms=1000, process=None):
        """Sample multi-interval CPU, GPU, memory, network, energy, and optional per-process metrics."""
        if (isinstance(interval_ms, bool) or not isinstance(interval_ms, (int, float))
                or not math.isfinite(interval_ms) or interval_ms < 250 or interval_ms > 5000):
            raise ValueError("interval_ms must be between 250 and 5000")
        if (isinstance(duration_ms, bool) or not isinstance(duration_ms, (int, float))
                or not math.isfinite(duration_ms) or duration_ms < interval_ms or duration_ms > 30000):
            raise ValueError("duration_ms must be between interval_ms and 30000")
        params = {"duration_ms": int(duration_ms), "interval_ms": int(interval_ms)}
        if process is not None:
            if isinstance(process, bool):
                raise ValueError("process must be a non-empty string or positive integer PID")
            if isinstance(process, int):
                if process <= 0:
                    raise ValueError("process PID must be positive")
                params["process"] = process
            elif isinstance(process, str) and process.strip():
                params["process"] = process.strip()
            else:
                raise ValueError("process must be a non-empty string or positive integer PID")

        prev_timeout = self.s.gettimeout() if hasattr(self.s, "gettimeout") else None
        try:
            if hasattr(self.s, "settimeout"):
                self.s.settimeout(float(duration_ms) / 1000.0 + 15.0)
            return self._device_control("get_system_metrics", **params)
        finally:
            if hasattr(self.s, "settimeout"):
                try:
                    self.s.settimeout(prev_timeout)
                except OSError:
                    pass

    def safe_reboot(self, mode="sbreload"):
        """Safely reload SpringBoard ('sbreload') or restart userspace ('userspace'). Hardware reboot is blocked."""
        if not isinstance(mode, str) or not mode.strip():
            raise ValueError("mode must be 'sbreload' or 'userspace'")
        norm = mode.strip().lower()
        if norm == "respring":
            norm = "sbreload"
        elif norm == "userspace_reboot":
            norm = "userspace"
        if norm in ("full", "hardware", "full_reboot", "hardware_reboot"):
            raise ValueError("hardware reboot is blocked to preserve jailbreak; use 'sbreload' or 'userspace'")
        if norm not in ("sbreload", "userspace"):
            raise ValueError("mode must be 'sbreload' or 'userspace'")
        return self._device_control("safe_reboot", mode=norm)

    def trim_worker_memory(self, *, clear_current_frame=False, clear_templates=True,
                           release_ocr=False, clear_ocr_cache=True, max_memory_mb=None):
        """Release cached frames/templates/OCR cache/ncnn pools inside iossfp-ocr-worker and optionally tune its memory cap."""
        if (not isinstance(clear_current_frame, bool) or not isinstance(clear_templates, bool)
                or not isinstance(release_ocr, bool) or not isinstance(clear_ocr_cache, bool)):
            raise ValueError("trim_worker_memory flags must be bool")
        params = {
            "clearCurrentFrame": clear_current_frame,
            "clearTemplates": clear_templates,
            "releaseOcr": release_ocr,
            "clearOcrCache": clear_ocr_cache,
        }
        if max_memory_mb is not None:
            if isinstance(max_memory_mb, bool) or not isinstance(max_memory_mb, int) or not 128 <= max_memory_mb <= 1024:
                raise ValueError("max_memory_mb must be an integer in 128..1024")
            params["maxMemoryMb"] = max_memory_mb
        return self._device_control("trim_worker_memory", **params)

    def set_worker_config(self, *, ocr_threads=None, nice=None, max_memory_mb=None):
        """Tune iossfp-ocr-worker runtime scheduling (ocrThreads 1..4, nice 0..19, maxMemoryMb 128..1024)."""
        params = {}
        if ocr_threads is not None:
            if isinstance(ocr_threads, bool) or not isinstance(ocr_threads, int) or not 1 <= ocr_threads <= 4:
                raise ValueError("ocr_threads must be an integer in 1..4")
            params["ocrThreads"] = ocr_threads
        if nice is not None:
            if isinstance(nice, bool) or not isinstance(nice, int) or not 0 <= nice <= 19:
                raise ValueError("nice must be an integer in 0..19")
            params["nice"] = nice
        if max_memory_mb is not None:
            if isinstance(max_memory_mb, bool) or not isinstance(max_memory_mb, int) or not 128 <= max_memory_mb <= 1024:
                raise ValueError("max_memory_mb must be an integer in 128..1024")
            params["maxMemoryMb"] = max_memory_mb
        if not params:
            raise ValueError("specify at least one of ocr_threads, nice, or max_memory_mb")
        return self._device_control("set_worker_config", **params)

    def get_worker_stats(self):
        """Return live pid, memory footprint, cap, and cached frame IDs of iossfp-ocr-worker."""
        return self._device_control("get_worker_stats")

    def get_process_state(self, bundle_id):
        """Query whether a bundle ID is running, its PID, foreground status, and executable name."""
        if not isinstance(bundle_id, str) or not bundle_id.strip():
            raise ValueError("bundle_id must be a non-empty string")
        return self._device_control("get_process_state", bundleId=bundle_id.strip())

    def list_running_apps(self):
        """Return currently running SpringBoard applications with bundleId, pid, and foreground flag."""
        return self._device_control("list_running_apps")

    def clear_background_apps(self, whitelist=None):
        """Terminate running apps except SpringBoard, IOS-SFP, and entries in whitelist."""
        params = {}
        if whitelist is not None:
            if not isinstance(whitelist, (list, tuple, set)):
                raise ValueError("whitelist must be a sequence of bundle IDs")
            cleaned = []
            for item in whitelist:
                if not isinstance(item, str) or not item.strip():
                    raise ValueError("whitelist entries must be non-empty strings")
                cleaned.append(item.strip())
            params["whitelist"] = cleaned
        return self._device_control("clear_background_apps", **params)

    def run_shell_capture(self, command, *, timeout_ms=10000, max_output_bytes=16384):
        """Execute a shell command with timeout and return (True, {'ok', 'exitCode', 'timedOut', 'stdout', 'truncated', 'elapsedMs'})."""
        if not isinstance(command, str) or not command.strip() or len(command) > 8192:
            raise ValueError("command must be a non-empty string up to 8192 chars")
        if isinstance(timeout_ms, bool) or not isinstance(timeout_ms, (int, float)) or not 100 <= timeout_ms <= 30000:
            raise ValueError("timeout_ms must be between 100 and 30000")
        if isinstance(max_output_bytes, bool) or not isinstance(max_output_bytes, int) or not 256 <= max_output_bytes <= 65536:
            raise ValueError("max_output_bytes must be an integer between 256 and 65536")
        prev_timeout = self.s.gettimeout() if hasattr(self.s, "gettimeout") else None
        try:
            if hasattr(self.s, "settimeout"):
                self.s.settimeout(float(timeout_ms) / 1000.0 + 10.0)
            return self._device_control(
                "run_shell_capture",
                command=command,
                timeoutMs=int(timeout_ms),
                maxOutputBytes=int(max_output_bytes),
            )
        finally:
            if hasattr(self.s, "settimeout"):
                try:
                    self.s.settimeout(prev_timeout)
                except OSError:
                    pass

    def show_ui(self, schema=None, *, values=None, html=None, title=None, timeout=300):
        """Present a runtime declarative UI schema (or custom HTML) and block until submitted/cancelled.

        Returns (True, {'ok': True, 'submitted': bool, 'cancelled': bool, 'data': dict}) or (False, error).
        """
        if schema is None and (not isinstance(html, str) or not html.strip()):
            raise ValueError("show_ui requires schema dict or non-empty html string")
        if schema is not None and not isinstance(schema, dict):
            raise TypeError("schema must be dict")
        if values is not None and not isinstance(values, dict):
            raise TypeError("values must be dict")
        if html is not None and not isinstance(html, str):
            raise TypeError("html must be str")
        if title is not None and not isinstance(title, str):
            raise TypeError("title must be str")
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or timeout < 5 or timeout > 1800:
            raise ValueError("timeout must be between 5 and 1800 seconds")

        payload = {"timeout": float(timeout)}
        if schema is not None:
            payload["schema"] = schema
        if values is not None:
            payload["values"] = values
        if html is not None:
            payload["html"] = html
        if title is not None:
            payload["title"] = title

        prev_timeout = self.s.gettimeout() if hasattr(self.s, "gettimeout") else None
        try:
            if hasattr(self.s, "settimeout"):
                self.s.settimeout(float(timeout) + 10.0)
            result = self._json_query(tasktypes.TASK_SHOW_UI, payload)
        except RuntimeError as error:
            return False, str(error)
        finally:
            if hasattr(self.s, "settimeout"):
                try:
                    self.s.settimeout(prev_timeout)
                except OSError:
                    pass
        if not isinstance(result, dict):
            return False, "invalid show_ui response"
        if not result.get("ok"):
            return False, str(result.get("error") or "show_ui failed")
        return True, result

    def insert_text(self, text):
        """Insert text into the text field

        :param text: text to insert
        :return:
        """
        for i, ch in enumerate(text):
            if ch == "\b":
                self.s.send(
                    datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_DELETE_CHARACTERS,
                                                   1))
                self._recv_response()
            else:
                self.s.send(
                    datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_INSERT_TEXT, ch))
                self._recv_response()
        return True, ""


    def move_cursor(self, offset):
        """Move the cursor on the text field

        :param offset: the related position you want to move. To move left, offset should be negative. For moving right, it should be positive.
        :return:
        """
        self.s.send(
            datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, kbdtasktypes.KEYBOARD_MOVE_CURSOR, offset))
        return self._recv_response()

    def get_screen_size(self):
        """Get screen size in pixels

        :return: Result tuple: (success?, error_message/dictionary that stores the result)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_SCREEN_SIZE))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, {"width": result[1][0], "height": result[1][1]}

    def get_screen_orientation(self):
        """Get orientation of the screen

        :return: Result tuple: (success?, error_message/screen orientation(str, can be convert to int))
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_SCREEN_ORIENTATION))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0]

    def get_screen_scale(self):
        """Get screen scale

        :return: Result tuple: (success?, error_message/screen scale(str, can be convert to int))
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_SCREEN_SCALE))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, result[1][0]

    def get_foreground_app(self):
        """Return the current foreground application's bundle identifier."""
        self.s.sendall(datahandler.format_socket_data(
            tasktypes.TASK_GET_DEVICE_INFO,
            deviceinfotasktypes.DEVICE_INFO_TASK_GET_RUNTIME_STATUS))
        success, result = self._recv_response()
        if not success:
            return False, result
        return True, result[0]

    def get_device_info(self):
        """Get information of the device

        :return: Result tuple: (success?, error_message/dictionary that stores device information)
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_DEVICE_INFO))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        return True, {"name": result[1][0], "system_name": result[1][1], "system_version": result[1][2],
                      "model": result[1][3], "identifier_for_vendor": result[1][4]}

    def get_battery_info(self):
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_GET_DEVICE_INFO,
                                                   deviceinfotasktypes.DEVICE_INFO_TASK_GET_BATTERY_INFO))
        result = self._recv_response()
        if not result[0]:
            return False, result[1]
        battery_state_return = int(result[1][0])
        battery_state_list = ["Unknown", "Unplugged", "Charging", "Full"]

        return True, {"battery_state": result[1][0], "battery_level": str(int(float(result[1][1]))),
                      "battery_state_string": battery_state_list[battery_state_return]}  # state: 0 unknown, 1 unplegged, 2 charging, 3 full

    def paddle_ocr(self, region=(0, 0, 0, 0), *, min_confidence=0.3, screenshot=None,
                   frame_id=None, capture_slot=None, orientation_mode=None,
                   max_line_width=None, skip_oversized_lines=False,
                   rec_only=False, rec_trim_mode=None, rec_bright_thresh=None,
                   rec_trim_pad=None, rec_min_fg_ratio=None,
                   rec_fallback_to_det=False, rec_fallback_confidence=None,
                   min_rec_width=None, max_det_side=None, max_det_upscale=None,
                   skip_if_blank=False, blank_std_thresh=None,
                   binary_cache_group=None, binary_cache_thresh=None,
                   binary_cache_max_hamming_ratio=None, binary_cache_min_confidence=None,
                   binary_cache_capacity=None, binary_cache_ttl_ms=None,
                   timeout=35):
        """Run on-device PaddleOCR over TCP 6000 (task 49) and return full result dict."""
        if not isinstance(region, (list, tuple)) or len(region) != 4:
            raise ValueError("PaddleOCR region must be a 4-item sequence (x, y, width, height)")
        region_values = []
        for coord in region:
            if isinstance(coord, bool) or not isinstance(coord, (int, float)) or not math.isfinite(coord) or coord < 0 or coord > 10000:
                raise ValueError("PaddleOCR region coordinates must be finite numbers in 0..10000")
            region_values.append(coord)
        if isinstance(min_confidence, bool) or not isinstance(min_confidence, (int, float)) or not math.isfinite(min_confidence) or not 0.0 <= min_confidence <= 1.0:
            raise ValueError("PaddleOCR min_confidence must be a finite number in 0..1")
        payload = {"region": region_values, "minConfidence": float(min_confidence)}
        if screenshot is not None:
            if not isinstance(screenshot, str) or not screenshot.startswith("/"):
                raise ValueError("PaddleOCR screenshot must be an absolute device file path")
            payload["screenshot"] = screenshot
        if frame_id is not None:
            if isinstance(frame_id, bool) or not isinstance(frame_id, int) or frame_id <= 0:
                raise ValueError("PaddleOCR frame_id must be a positive integer")
            payload["frameId"] = frame_id
        if capture_slot is not None:
            if capture_slot not in ("cur", "prev"):
                raise ValueError("PaddleOCR capture_slot must be 'cur' or 'prev'")
            payload["captureSlot"] = capture_slot
        if orientation_mode is not None:
            if orientation_mode not in ("auto", "portrait_fast", "raw"):
                raise ValueError("PaddleOCR orientation_mode must be 'auto', 'portrait_fast', or 'raw'")
            payload["orientationMode"] = orientation_mode
        if max_line_width is not None:
            if isinstance(max_line_width, bool) or not isinstance(max_line_width, int) or not 320 <= max_line_width <= 4096:
                raise ValueError("PaddleOCR max_line_width must be an integer in 320..4096")
            payload["maxLineWidth"] = max_line_width
        if skip_oversized_lines:
            if not isinstance(skip_oversized_lines, bool):
                raise ValueError("PaddleOCR skip_oversized_lines must be a bool")
            payload["skipOversizedLines"] = True
        if rec_only:
            if not isinstance(rec_only, bool):
                raise ValueError("PaddleOCR rec_only must be a bool")
            payload["recOnly"] = True
        if rec_trim_mode is not None:
            if rec_trim_mode not in ("bright_binary", "adaptive_binary", "none"):
                raise ValueError("PaddleOCR rec_trim_mode must be 'bright_binary', 'adaptive_binary', or 'none'")
            payload["recTrimMode"] = rec_trim_mode
        if rec_bright_thresh is not None:
            if isinstance(rec_bright_thresh, bool) or not isinstance(rec_bright_thresh, int) or not 0 <= rec_bright_thresh <= 255:
                raise ValueError("PaddleOCR rec_bright_thresh must be an integer in 0..255")
            payload["recBrightThresh"] = rec_bright_thresh
        if rec_trim_pad is not None:
            if isinstance(rec_trim_pad, bool) or not isinstance(rec_trim_pad, int) or not 0 <= rec_trim_pad <= 32:
                raise ValueError("PaddleOCR rec_trim_pad must be an integer in 0..32")
            payload["recTrimPad"] = rec_trim_pad
        if rec_min_fg_ratio is not None:
            if isinstance(rec_min_fg_ratio, bool) or not isinstance(rec_min_fg_ratio, (int, float)) or not 0.0 <= rec_min_fg_ratio <= 1.0:
                raise ValueError("PaddleOCR rec_min_fg_ratio must be in 0..1")
            payload["recMinFgRatio"] = float(rec_min_fg_ratio)
        if rec_fallback_to_det:
            if not isinstance(rec_fallback_to_det, bool):
                raise ValueError("PaddleOCR rec_fallback_to_det must be a bool")
            payload["recFallbackToDet"] = True
        if rec_fallback_confidence is not None:
            if isinstance(rec_fallback_confidence, bool) or not isinstance(rec_fallback_confidence, (int, float)) or not 0.0 <= rec_fallback_confidence <= 1.0:
                raise ValueError("PaddleOCR rec_fallback_confidence must be in 0..1")
            payload["recFallbackConfidence"] = float(rec_fallback_confidence)
        if min_rec_width is not None:
            if isinstance(min_rec_width, bool) or not isinstance(min_rec_width, int) or not 96 <= min_rec_width <= 320:
                raise ValueError("PaddleOCR min_rec_width must be an integer in 96..320")
            payload["minRecWidth"] = min_rec_width
        if max_det_side is not None:
            if isinstance(max_det_side, bool) or not isinstance(max_det_side, int) or not 128 <= max_det_side <= 960:
                raise ValueError("PaddleOCR max_det_side must be an integer in 128..960")
            payload["maxDetSide"] = max_det_side
        if max_det_upscale is not None:
            if isinstance(max_det_upscale, bool) or not isinstance(max_det_upscale, (int, float)) or not math.isfinite(max_det_upscale) or max_det_upscale < 0:
                raise ValueError("PaddleOCR max_det_upscale must be a non-negative finite number")
            payload["maxDetUpscale"] = float(max_det_upscale)
        if skip_if_blank:
            if not isinstance(skip_if_blank, bool):
                raise ValueError("PaddleOCR skip_if_blank must be a bool")
            payload["skipIfBlank"] = True
        if blank_std_thresh is not None:
            if isinstance(blank_std_thresh, bool) or not isinstance(blank_std_thresh, (int, float)) or not math.isfinite(blank_std_thresh) or blank_std_thresh < 0:
                raise ValueError("PaddleOCR blank_std_thresh must be a non-negative finite number")
            payload["blankStdThresh"] = float(blank_std_thresh)
        if binary_cache_group is not None:
            if not isinstance(binary_cache_group, str) or not binary_cache_group.strip():
                raise ValueError("PaddleOCR binary_cache_group must be a non-empty string")
            payload["binaryCacheGroup"] = binary_cache_group.strip()
        if binary_cache_thresh is not None:
            if isinstance(binary_cache_thresh, bool) or not isinstance(binary_cache_thresh, int) or not 0 <= binary_cache_thresh <= 255:
                raise ValueError("PaddleOCR binary_cache_thresh must be an integer in 0..255")
            payload["binaryCacheThresh"] = binary_cache_thresh
        if binary_cache_max_hamming_ratio is not None:
            if isinstance(binary_cache_max_hamming_ratio, bool) or not isinstance(binary_cache_max_hamming_ratio, (int, float)) or not 0.0 <= binary_cache_max_hamming_ratio <= 0.15:
                raise ValueError("PaddleOCR binary_cache_max_hamming_ratio must be in 0..0.15")
            payload["binaryCacheMaxHammingRatio"] = float(binary_cache_max_hamming_ratio)
        if binary_cache_min_confidence is not None:
            if isinstance(binary_cache_min_confidence, bool) or not isinstance(binary_cache_min_confidence, (int, float)) or not 0.0 <= binary_cache_min_confidence <= 1.0:
                raise ValueError("PaddleOCR binary_cache_min_confidence must be in 0..1")
            payload["binaryCacheMinConfidence"] = float(binary_cache_min_confidence)
        if binary_cache_capacity is not None:
            if isinstance(binary_cache_capacity, bool) or not isinstance(binary_cache_capacity, int) or not 8 <= binary_cache_capacity <= 256:
                raise ValueError("PaddleOCR binary_cache_capacity must be an integer in 8..256")
            payload["binaryCacheCapacity"] = binary_cache_capacity
        if binary_cache_ttl_ms is not None:
            if isinstance(binary_cache_ttl_ms, bool) or not isinstance(binary_cache_ttl_ms, int) or binary_cache_ttl_ms < 0:
                raise ValueError("PaddleOCR binary_cache_ttl_ms must be a non-negative integer")
            payload["binaryCacheTtlMs"] = binary_cache_ttl_ms
        started = time.perf_counter()
        try:
            with self._ax_deadline(timeout, operation="paddle ocr"):
                result = self._json_query(tasktypes.TASK_PADDLE_OCR, payload)
        except Exception as error:
            print("[hy_flow] paddle_ocr elapsedMs={:.1f} texts=None error={}".format(
                (time.perf_counter() - started) * 1000, type(error).__name__), flush=True)
            raise
        if not isinstance(result, dict) or not isinstance(result.get("texts"), list):
            raise RuntimeError("PaddleOCR response is missing texts")
        print("[hy_flow] paddle_ocr elapsedMs={:.1f} texts={} workerPid={}".format(
            (time.perf_counter() - started) * 1000, len(result["texts"]), result.get("worker_pid")), flush=True)
        return result

    def analyze_color_regions(self, *, mode=None, region=None, items=None,
                              frame_id=None, capture_slot=None,
                              orientation_mode="auto", include_frame_diff=None,
                              screenshot=None, timeout=15, **params):
        """Run native OpenCV color/edge/ring/points/region_diff analysis over TCP 6000 (task 53)."""
        valid_modes = ("points", "multi_color", "blobs", "v_edges", "ring", "grid_stats", "region_diff")
        if items is not None:
            if not isinstance(items, (list, tuple)) or not 1 <= len(items) <= 16:
                raise ValueError("items must be a sequence of 1..16 query dicts")
            for entry in items:
                if not isinstance(entry, dict) or entry.get("mode") not in valid_modes:
                    raise ValueError("each items entry must be a dict with valid mode")
        else:
            if mode not in valid_modes:
                raise ValueError("mode must be one of {}".format(", ".join(valid_modes)))
        if orientation_mode not in ("auto", "portrait_fast", "raw"):
            raise ValueError("orientation_mode must be 'auto', 'portrait_fast', or 'raw'")
        if frame_id is not None and (isinstance(frame_id, bool) or not isinstance(frame_id, int) or frame_id <= 0):
            raise ValueError("frame_id must be a positive integer")
        if capture_slot is not None and capture_slot not in ("cur", "prev"):
            raise ValueError("capture_slot must be 'cur' or 'prev'")
        if screenshot is not None and (not isinstance(screenshot, str) or not screenshot.startswith("/")):
            raise ValueError("screenshot must be an absolute device file path")
        payload = {"orientationMode": orientation_mode}
        if items is not None:
            payload["items"] = list(items)
        else:
            payload["mode"] = mode
            if region is not None:
                if not isinstance(region, (list, tuple)) or len(region) != 4:
                    raise ValueError("region must be a 4-item sequence (x, y, width, height)")
                payload["region"] = list(region)
            payload.update(params)
        if frame_id is not None:
            payload["frameId"] = frame_id
        if capture_slot is not None:
            payload["captureSlot"] = capture_slot
        if include_frame_diff is not None:
            payload["includeFrameDiff"] = bool(include_frame_diff)
        if screenshot is not None:
            payload["screenshot"] = screenshot
        with self._ax_deadline(timeout, operation="color analyze"):
            result = self._json_query(tasktypes.TASK_COLOR_ANALYZE, payload)
        if not isinstance(result, dict):
            raise RuntimeError("Color analyze returned invalid response")
        return result

    def pick_colors_batch(self, points, *, tol=None, frame_id=None, capture_slot=None,
                          orientation_mode="auto", timeout=10):
        """Batch-read or compare RGB values for 1..256 points on a shared mmap frame (task 53)."""
        if not isinstance(points, (list, tuple)) or not 1 <= len(points) <= 256:
            raise ValueError("points must be a sequence of 1..256 point dicts")
        extra = {"points": list(points)}
        if tol is not None:
            extra["tol"] = int(tol)
        return self.analyze_color_regions(
            mode="points",
            frame_id=frame_id,
            capture_slot=capture_slot,
            orientation_mode=orientation_mode,
            timeout=timeout,
            **extra,
        )

    def find_multi_color(self, first_rgb, offsets=None, *, region=None, tol=15, step=1,
                         max_results=5, frame_id=None, capture_slot=None,
                         orientation_mode="auto", timeout=15):
        """Find pixels matching first_rgb plus optional relative (dx, dy, rgb, tol) offsets (task 53)."""
        if not isinstance(first_rgb, (list, tuple)) or len(first_rgb) != 3:
            raise ValueError("first_rgb must be [r, g, b]")
        return self.analyze_color_regions(
            mode="multi_color",
            region=region,
            frame_id=frame_id,
            capture_slot=capture_slot,
            orientation_mode=orientation_mode,
            timeout=timeout,
            firstRgb=list(first_rgb),
            offsets=list(offsets) if offsets is not None else [],
            tol=int(tol),
            step=int(step),
            maxResults=int(max_results),
        )

    def region_diff(self, region=None, *, compare_frame_id=None, pixel_threshold=12,
                    stable_threshold=0.01, binary_thresh=None, frame_id=None, capture_slot=None,
                    orientation_mode="auto", timeout=10):
        """Compare pixel change ratio in region against previous frame or compare_frame_id (task 53)."""
        extra = {
            "pixelThreshold": int(pixel_threshold),
            "stableThreshold": float(stable_threshold),
        }
        if binary_thresh is not None:
            if isinstance(binary_thresh, bool) or not isinstance(binary_thresh, int) or not 0 <= binary_thresh <= 255:
                raise ValueError("binary_thresh must be an integer in 0..255")
            extra["binaryThresh"] = binary_thresh
        if compare_frame_id is not None:
            if isinstance(compare_frame_id, bool) or not isinstance(compare_frame_id, int) or compare_frame_id <= 0:
                raise ValueError("compare_frame_id must be a positive integer")
            extra["compareFrameId"] = compare_frame_id
        return self.analyze_color_regions(
            mode="region_diff",
            region=region,
            frame_id=frame_id,
            capture_slot=capture_slot,
            orientation_mode=orientation_mode,
            timeout=timeout,
            **extra,
        )

    def wait_region_change(self, region=None, *, interval_ms=300, timeout_ms=12000,
                           pixel_threshold=24, changed_ratio_threshold=0.03,
                           binary_thresh=None, orientation_mode="auto", timeout=None):
        """Block on-device until region changes beyond threshold or timeout_ms expires (zero Python polling)."""
        if isinstance(interval_ms, bool) or not isinstance(interval_ms, (int, float)) or not 50 <= interval_ms <= 5000:
            raise ValueError("interval_ms must be in 50..5000")
        if isinstance(timeout_ms, bool) or not isinstance(timeout_ms, (int, float)) or not 100 <= timeout_ms <= 60000:
            raise ValueError("timeout_ms must be in 100..60000")
        if isinstance(pixel_threshold, bool) or not isinstance(pixel_threshold, int) or not 1 <= pixel_threshold <= 255:
            raise ValueError("pixel_threshold must be an integer in 1..255")
        if isinstance(changed_ratio_threshold, bool) or not isinstance(changed_ratio_threshold, (int, float)) or not 0.0 <= changed_ratio_threshold <= 1.0:
            raise ValueError("changed_ratio_threshold must be in 0..1")
        if orientation_mode not in ("auto", "portrait_fast", "raw"):
            raise ValueError("orientation_mode must be 'auto', 'portrait_fast', or 'raw'")
        payload = {
            "mode": "wait_region_change",
            "intervalMs": float(interval_ms),
            "timeoutMs": float(timeout_ms),
            "pixelThreshold": int(pixel_threshold),
            "changedRatioThreshold": float(changed_ratio_threshold),
            "orientationMode": orientation_mode,
        }
        if region is not None:
            if not isinstance(region, (list, tuple)) or len(region) != 4:
                raise ValueError("region must be a 4-item sequence (x, y, width, height)")
            payload["region"] = list(region)
        if binary_thresh is not None:
            if isinstance(binary_thresh, bool) or not isinstance(binary_thresh, int) or not 0 <= binary_thresh <= 255:
                raise ValueError("binary_thresh must be an integer in 0..255")
            payload["binaryThresh"] = binary_thresh
        deadline = float(timeout) if timeout is not None else (float(timeout_ms) / 1000.0 + 10.0)
        with self._ax_deadline(deadline, operation="wait region change"):
            result = self._json_query(tasktypes.TASK_COLOR_ANALYZE, payload)
        if not isinstance(result, dict):
            raise RuntimeError("wait_region_change returned invalid response")
        return result

    def perform_gesture(self, action, *, orientation="auto", finger_index=1, jitter_px=0, timeout=20, **params):
        """Dispatch an atomic C-side HID gesture (tap, long_press, drag, swipe) via task 54."""
        if action not in ("tap", "long_press", "drag", "swipe"):
            raise ValueError("action must be tap, long_press, drag, or swipe")
        if isinstance(finger_index, bool) or not isinstance(finger_index, int) or not 1 <= finger_index <= 19:
            raise ValueError("finger_index must be an integer in 1..19")
        if isinstance(jitter_px, bool) or not isinstance(jitter_px, int) or not 0 <= jitter_px <= 20:
            raise ValueError("jitter_px must be an integer in 0..20")
        if isinstance(orientation, bool):
            raise ValueError("orientation must be 'auto', 'raw', or 1..4")
        if isinstance(orientation, int):
            if not 1 <= orientation <= 4:
                raise ValueError("orientation must be 'auto', 'raw', or 1..4")
        elif orientation not in ("auto", "raw"):
            raise ValueError("orientation must be 'auto', 'raw', or 1..4")
        payload = {
            "action": action,
            "orientation": orientation,
            "fingerIndex": finger_index,
            "jitterPx": jitter_px,
        }
        payload.update(params)
        with self._ax_deadline(timeout, operation="perform gesture"):
            result = self._json_query(tasktypes.TASK_PERFORM_GESTURE, payload)
        if not isinstance(result, dict):
            raise RuntimeError("perform_gesture returned invalid response")
        return result

    def perform_tap(self, x, y, *, hold_ms=50, orientation="auto", finger_index=1, jitter_px=0, timeout=10):
        """Atomic C-side tap with automatic landscape-to-portrait coordinate mapping (task 54)."""
        for name, val in (("x", x), ("y", y), ("hold_ms", hold_ms)):
            if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
                raise ValueError("{} must be a finite number".format(name))
        if not 0 <= hold_ms <= 15000:
            raise ValueError("hold_ms must be in 0..15000")
        return self.perform_gesture(
            "tap",
            x=x, y=y, holdMs=hold_ms,
            orientation=orientation, finger_index=finger_index, jitter_px=jitter_px, timeout=timeout,
        )

    def perform_long_press(self, x, y, *, duration_ms=600, orientation="auto", finger_index=1, jitter_px=0, timeout=20):
        """Atomic C-side long press with automatic orientation mapping (task 54)."""
        for name, val in (("x", x), ("y", y), ("duration_ms", duration_ms)):
            if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
                raise ValueError("{} must be a finite number".format(name))
        if not 0 <= duration_ms <= 15000:
            raise ValueError("duration_ms must be in 0..15000")
        return self.perform_gesture(
            "long_press",
            x=x, y=y, durationMs=duration_ms,
            orientation=orientation, finger_index=finger_index, jitter_px=jitter_px, timeout=timeout,
        )

    @staticmethod
    def _validate_waypoints(waypoints):
        if not isinstance(waypoints, (list, tuple)) or not 2 <= len(waypoints) <= 8:
            raise ValueError("waypoints must be a sequence of 2..8 [x, y] points")
        out = []
        for pt in waypoints:
            if not isinstance(pt, (list, tuple)) or len(pt) != 2:
                raise ValueError("each waypoint must be a 2-item [x, y] pair")
            px, py = pt
            if (isinstance(px, bool) or isinstance(py, bool)
                    or not isinstance(px, (int, float)) or not isinstance(py, (int, float))
                    or not math.isfinite(px) or not math.isfinite(py)):
                raise ValueError("waypoint coordinates must be finite numbers")
            out.append([px, py])
        return out

    def perform_drag(self, x1=None, y1=None, x2=None, y2=None, *, waypoints=None,
                     hold_before_ms=120, duration_ms=420, hold_after_ms=100,
                     steps=12, curve="linear", orientation="auto", finger_index=1, jitter_px=0, timeout=20):
        """Atomic C-side drag (2-point or 2..8 multi-segment waypoints) with automatic orientation mapping (task 54)."""
        for name, val in (("hold_before_ms", hold_before_ms), ("duration_ms", duration_ms), ("hold_after_ms", hold_after_ms)):
            if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
                raise ValueError("{} must be a finite number".format(name))
        if isinstance(steps, bool) or not isinstance(steps, int) or not 2 <= steps <= 60:
            raise ValueError("steps must be an integer in 2..60")
        if curve not in ("linear", "ease_out"):
            raise ValueError("curve must be 'linear' or 'ease_out'")
        if hold_before_ms < 0 or duration_ms < 1 or hold_after_ms < 0 or (hold_before_ms + duration_ms + hold_after_ms) > 15000:
            raise ValueError("total drag duration must be <= 15000 ms")
        extra = {}
        if waypoints is not None:
            extra["waypoints"] = self._validate_waypoints(waypoints)
        else:
            for name, val in (("x1", x1), ("y1", y1), ("x2", x2), ("y2", y2)):
                if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
                    raise ValueError("{} must be a finite number".format(name))
            extra.update({"x1": x1, "y1": y1, "x2": x2, "y2": y2})
        return self.perform_gesture(
            "drag",
            holdBeforeMs=hold_before_ms, durationMs=duration_ms, holdAfterMs=hold_after_ms,
            steps=steps, curve=curve, orientation=orientation, finger_index=finger_index, jitter_px=jitter_px, timeout=timeout,
            **extra,
        )

    def perform_swipe(self, x1=None, y1=None, x2=None, y2=None, *, waypoints=None,
                      duration_ms=250, steps=12, curve="ease_out",
                      hold_before_ms=0, hold_after_ms=0, orientation="auto", finger_index=1, jitter_px=0, timeout=20):
        """Atomic C-side swipe gesture (2-point or 2..8 waypoints) with optional ease_out curve (task 54)."""
        for name, val in (("hold_before_ms", hold_before_ms), ("duration_ms", duration_ms), ("hold_after_ms", hold_after_ms)):
            if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
                raise ValueError("{} must be a finite number".format(name))
        if isinstance(steps, bool) or not isinstance(steps, int) or not 2 <= steps <= 60:
            raise ValueError("steps must be an integer in 2..60")
        if curve not in ("linear", "ease_out"):
            raise ValueError("curve must be 'linear' or 'ease_out'")
        if hold_before_ms < 0 or duration_ms < 1 or hold_after_ms < 0 or (hold_before_ms + duration_ms + hold_after_ms) > 15000:
            raise ValueError("total swipe duration must be <= 15000 ms")
        extra = {}
        if waypoints is not None:
            extra["waypoints"] = self._validate_waypoints(waypoints)
        else:
            for name, val in (("x1", x1), ("y1", y1), ("x2", x2), ("y2", y2)):
                if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
                    raise ValueError("{} must be a finite number".format(name))
            extra.update({"x1": x1, "y1": y1, "x2": x2, "y2": y2})
        return self.perform_gesture(
            "swipe",
            holdBeforeMs=hold_before_ms, durationMs=duration_ms, holdAfterMs=hold_after_ms,
            steps=steps, curve=curve, orientation=orientation, finger_index=finger_index, jitter_px=jitter_px, timeout=timeout,
            **extra,
        )

    def ocr(self, region, custom_words=[], minimum_height="", recognition_level=0, languages=[], auto_correct=0, debug_image_path="",
            engine="vision", min_confidence=0.3, screenshot=None, frame_id=None, capture_slot=None,
            orientation_mode=None, max_line_width=None, timeout=35):
        """Get text from a region

        Args:
            region: a tuple containing start_x, start_y, width, height of the region to ocr. Format: (x, y, width, height)
            custom_words: an array of strings to supplement the recognized languages at the word recognition stage.
            minimum_height: the minimum height of the text expected to be recognized, relative to the image height. The default value is 1/32
            recognition_level: a value that determines whether the request prioritizes accuracy or speed in text recognition. 0 means accurate. 1 means faster.
            languages: an array of languages to detect, in priority order.  Default: english. Use get_supported_ocr_languages() to get the language list.
            auto_correct: whether ocr engine applies language correction during the recognition process. 0 means no, 1 means yes
            debug_image_path: debug image path. If you DONT want the ocr engine to output the debug image, leave it blank
            engine: "vision" (default, iOS Vision task 27) or "paddleocr" (on-device PaddleOCR worker task 49)
            min_confidence: minimum confidence threshold in 0..1 when engine="paddleocr"
            screenshot: optional absolute device PNG path when engine="paddleocr"
            timeout: maximum seconds to wait when engine="paddleocr"

        Returns:
            Result tuple: (success?, error_message/return value)

            if the operation successes, the return value will be an array of texts in the region.
        """
        if engine not in ("vision", "paddleocr"):
            raise ValueError("OCR engine must be 'vision' or 'paddleocr'")
        if len(region) != 4:
            raise RuntimeError("The format of the region should be (x, y, width, height)")
            return
        if engine == "paddleocr":
            try:
                result = self.paddle_ocr(
                    region,
                    min_confidence=min_confidence,
                    screenshot=screenshot,
                    frame_id=frame_id,
                    capture_slot=capture_slot,
                    orientation_mode=orientation_mode,
                    max_line_width=max_line_width,
                    timeout=timeout,
                )
            except RuntimeError as error:
                return False, str(error)
            return True, result["texts"]

        rect_data = ",,".join(map(str, region))
        custom_words_data = ",,".join(map(str, custom_words))
        languages_data = ",,".join(map(str, languages))

        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TEXT_RECOGNIZER,
                                                   1, rect_data, custom_words_data, minimum_height, recognition_level,
                                                   languages_data, auto_correct, debug_image_path))

        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        string_info_list = []
        raw_info_list = result[1]
        for raw_info in raw_info_list:
            if not raw_info:
                continue
            single_string_info = raw_info.split(",,")
            temp_dict = {"text": single_string_info[0], "x": single_string_info[1], "y": single_string_info[2],
                         "width": single_string_info[3], "height": single_string_info[4]}
            string_info_list.append(temp_dict)

        return True, string_info_list

    def get_supported_ocr_languages(self, recognition_level):
        """Get languages that can be recognized by ocr

        Args:
            recognition_level: a value that determines whether the request prioritizes accuracy or speed in text recognition. 0 means accurate. 1 means faster.

        Returns:
            Result tuple: (success?, error_message/return value)

            if the operation successes, the return value will be an array of available languages .
        """
        self.s.send(datahandler.format_socket_data(tasktypes.TASK_TEXT_RECOGNIZER,
                                                   2, recognition_level))

        result = self._recv_response()
        if not result[0]:
            return False, result[1]

        return True, result[1]

    def get_ui_elements(self, timeout=10):
        """Return the ios-mcp AX snapshot within timeout seconds."""
        with self._ax_deadline(timeout):
            return self._get_ui_elements()

    def _get_ui_elements(self):
        """Read the native AX snapshot from the on-device ios-mcp service."""
        from iossfp.ax import decode_mcp_elements

        self.s.sendall(datahandler.format_socket_data(tasktypes.TASK_ACCESSIBILITY_TREE))
        fields = self._recv_line()[:-2].split(b";;")
        if not fields or fields[0] != b"0":
            detail = fields[1].decode("utf-8", errors="replace") if len(fields) > 1 else "unknown error"
            raise RuntimeError("IOS-SFP AX query failed: {}".format(detail))
        if len(fields) != 3 or fields[1] != b"application/json":
            raise RuntimeError("Malformed IOS-SFP AX response header")
        try:
            length = int(fields[2])
        except ValueError as error:
            raise RuntimeError("Malformed IOS-SFP AX response length") from error
        if length <= 0:
            raise RuntimeError("Invalid IOS-SFP AX response length")
        return decode_mcp_elements(self._recv_exact(length))

    def _json_request(self, task, value=None):
        """Read a length-framed JSON response to a raw task request."""
        import json
        if value is None:
            self.s.sendall(datahandler.format_socket_data(task))
        else:
            self.s.sendall(datahandler.format_socket_data(task, value))
        fields = self._recv_line()[:-2].split(b";;")
        if not fields or fields[0] != b"0":
            raise RuntimeError(fields[1].decode("utf-8", errors="replace") if len(fields) > 1 else "device request failed")
        if len(fields) != 3 or fields[1] != b"application/json":
            raise RuntimeError("Malformed JSON response header")
        try:
            length = int(fields[2])
        except ValueError as error:
            raise RuntimeError("Malformed JSON response length") from error
        if length <= 0 or length > 16 * 1024 * 1024:
            raise RuntimeError("Invalid JSON response length")
        return json.loads(self._recv_exact(length))

    def _json_query(self, task, payload, header_limit=None, response_limit=16 * 1024 * 1024):
        """Send a base64 JSON request and read one length-framed JSON response."""
        import base64
        import json
        body = base64.b64encode(json.dumps(payload, ensure_ascii=False).encode("utf-8")).decode("ascii")
        self.s.sendall(datahandler.format_socket_data(task, body))
        fields = self._recv_line(header_limit)[:-2].split(b";;")
        if not fields or fields[0] != b"0":
            raise RuntimeError(fields[1].decode("utf-8", errors="replace") if len(fields) > 1 else "device query failed")
        if len(fields) != 3 or fields[1] != b"application/json":
            if header_limit is not None:
                self._recv_buffer.clear()
                self.s.close()
            raise RuntimeError("Malformed JSON response header")
        try:
            length = int(fields[2])
        except ValueError as error:
            if header_limit is not None:
                self._recv_buffer.clear()
                self.s.close()
            raise RuntimeError("Malformed JSON response length") from error
        if length <= 0 or length > response_limit:
            if header_limit is not None:
                self._recv_buffer.clear()
                self.s.close()
            raise RuntimeError("Invalid JSON response length")
        return json.loads(self._recv_exact(length))

    def get_element_at_point(self, x, y, timeout=None, *, coord_unit="logical",
                             budget_ms=3000, attr_scope="numeric",
                             allow_system_wide=True, fallback_tree=False):
        """Hit-test a screen point within timeout seconds (default logical points)."""
        if coord_unit not in ("logical", "physical"):
            raise ValueError("coord_unit must be 'logical' or 'physical'")
        if isinstance(budget_ms, bool) or not isinstance(budget_ms, int) or not 500 <= budget_ms <= 15000:
            raise ValueError("budget_ms must be an integer from 500 to 15000")
        if attr_scope not in ("numeric", "string", "both"):
            raise ValueError("attr_scope must be numeric, string, or both")
        if not isinstance(allow_system_wide, bool):
            raise ValueError("allow_system_wide must be a bool")
        if not isinstance(fallback_tree, bool):
            raise ValueError("fallback_tree must be a bool")
        if timeout is None:
            timeout = max(10, budget_ms / 1000.0 + 5)
        payload = {"x": x, "y": y}
        if coord_unit != "logical":
            payload["coordUnit"] = coord_unit
        if budget_ms != 3000:
            payload["budgetMs"] = budget_ms
        if attr_scope != "numeric":
            payload["attrScope"] = attr_scope
        if not allow_system_wide:
            payload["allowSystemWide"] = False
        try:
            return self._retry_ax_query(timeout, lambda: self._json_query(
                tasktypes.TASK_ACCESSIBILITY_AT_POINT, payload,
                header_limit=65536, response_limit=65536))
        except RuntimeError as native_error:
            if not fallback_tree:
                raise
            return self._fallback_element_at_point_from_tree(
                x, y, coord_unit=coord_unit, budget_ms=budget_ms,
                attr_scope=attr_scope, native_error=native_error)

    def _fallback_element_at_point_from_tree(self, x, y, *, coord_unit, budget_ms,
                                             attr_scope, native_error):
        """Fallback to AX tree geometry when native Task34 hit-test fails."""
        lx, ly = float(x), float(y)
        if coord_unit == "physical":
            ok, scale_val = self.get_screen_scale()
            scale = float(scale_val) if ok else 1.0
            if scale > 0:
                lx /= scale
                ly /= scale
        tree = None
        for mode in ("visible2095", "legacy"):
            try:
                tree = self.get_element_tree(budget_ms=budget_ms, mode=mode, attr_scope=attr_scope)
                if tree and isinstance(tree.get("root"), dict):
                    break
            except Exception:
                continue
        if not tree or not isinstance(tree.get("root"), dict):
            raise native_error
        best = None
        best_area = None
        stack = [tree["root"]]
        while stack:
            node = stack.pop()
            if not isinstance(node, dict):
                continue
            frame = node.get("frame")
            if isinstance(frame, dict):
                fx = float(frame.get("x", 0))
                fy = float(frame.get("y", 0))
                fw = float(frame.get("width", 0))
                fh = float(frame.get("height", 0))
                if fw > 0 and fh > 0 and fx <= lx < fx + fw and fy <= ly < fy + fh:
                    area = fw * fh
                    if best is None or area < best_area:
                        best = node
                        best_area = area
            children = node.get("children")
            if isinstance(children, list):
                stack.extend(children)
        if best is None:
            raise native_error
        leaf = {k: v for k, v in best.items() if k != "children"}
        leaf["children"] = []
        return {
            "pid": tree.get("pid"),
            "x": lx,
            "y": ly,
            "element": leaf,
            "diagnostics": {
                "hitMode": "tree-geometry-fallback",
                "hitRoot": "tree",
                "nativeError": str(native_error),
            },
        }

    def match_templates(self, templates=None, *, masks=None, region=None, threshold=0.85,
                        max_results=30, min_scale=1, max_scale=1, steps=1, gray=False,
                        preprocess=None, binary_thresh=None,
                        frame_id=None, capture_slot=None, engine=None, items=None,
                        orientation_mode=None, lazy_convert=None, include_frame_diff=None,
                        diff_region=None, timeout=25):
        """Match images on-device; mask PNG alpha 255 participates and 0 is skipped."""
        if not isinstance(gray, bool):
            raise ValueError("gray must be a boolean")
        if preprocess is not None and preprocess not in ("none", "binary_bright"):
            raise ValueError("preprocess must be 'none' or 'binary_bright'")
        if binary_thresh is not None and (isinstance(binary_thresh, bool) or not isinstance(binary_thresh, int) or not 0 <= binary_thresh <= 255):
            raise ValueError("binary_thresh must be an integer in 0..255")
        if frame_id is not None and (isinstance(frame_id, bool) or not isinstance(frame_id, int) or frame_id <= 0):
            raise ValueError("frame_id must be a positive integer")
        if capture_slot is not None and capture_slot not in ("cur", "prev"):
            raise ValueError("capture_slot must be 'cur' or 'prev'")
        if engine is not None and engine not in ("opencv", "legacy_ssd"):
            raise ValueError("engine must be 'opencv' or 'legacy_ssd'")
        if orientation_mode is not None and orientation_mode not in ("auto", "portrait_fast", "raw"):
            raise ValueError("orientation_mode must be 'auto', 'portrait_fast', or 'raw'")
        if lazy_convert is not None and not isinstance(lazy_convert, bool):
            raise ValueError("lazy_convert must be a boolean")
        if include_frame_diff is not None and not isinstance(include_frame_diff, bool):
            raise ValueError("include_frame_diff must be a boolean")
        if diff_region is not None:
            if not isinstance(diff_region, (list, tuple)) or len(diff_region) != 4:
                raise ValueError("diff_region must be a 4-item [x, y, width, height] sequence")
        if items is not None:
            if not isinstance(items, (list, tuple)) or not 1 <= len(items) <= 32:
                raise ValueError("items must contain 1..32 entries")
            normalized_items = []
            for entry in items:
                if not isinstance(entry, dict) or not entry.get("template"):
                    raise ValueError("each item must be a dict with 'template'")
                item_obj = {"template": str(entry["template"])}
                if entry.get("mask") is not None:
                    item_obj["mask"] = str(entry["mask"])
                if entry.get("region") is not None:
                    item_obj["region"] = list(entry["region"])
                for py_key, wire_key in (
                    ("threshold", "threshold"),
                    ("max_results", "maxResults"),
                    ("maxResults", "maxResults"),
                    ("min_scale", "minScale"),
                    ("minScale", "minScale"),
                    ("max_scale", "maxScale"),
                    ("maxScale", "maxScale"),
                    ("steps", "steps"),
                    ("preprocess", "preprocess"),
                    ("binary_thresh", "binaryThresh"),
                    ("binaryThresh", "binaryThresh"),
                ):
                    if py_key in entry and entry[py_key] is not None:
                        item_obj[wire_key] = entry[py_key]
                if "gray" in entry and entry["gray"] is not None:
                    if not isinstance(entry["gray"], bool):
                        raise ValueError("item gray must be a boolean")
                    item_obj["gray"] = entry["gray"]
                normalized_items.append(item_obj)
            payload = {"items": normalized_items, "threshold": threshold,
                       "maxResults": max_results, "minScale": min_scale,
                       "maxScale": max_scale, "steps": steps}
            count_for_log = len(normalized_items)
        else:
            if templates is None:
                raise ValueError("templates or items must be provided")
            payload = {"templates": [str(path) for path in templates], "threshold": threshold,
                       "maxResults": max_results, "minScale": min_scale,
                       "maxScale": max_scale, "steps": steps}
            if masks is not None:
                payload["masks"] = [str(path) if path is not None else None for path in masks]
            count_for_log = len(templates)
        if region is not None:
            payload["region"] = list(region)
        if gray:
            payload["gray"] = True
        if preprocess is not None:
            payload["preprocess"] = preprocess
        if binary_thresh is not None:
            payload["binaryThresh"] = binary_thresh
        if frame_id is not None:
            payload["frameId"] = frame_id
        if capture_slot is not None:
            payload["captureSlot"] = capture_slot
        if engine is not None:
            payload["engine"] = engine
        if orientation_mode is not None:
            payload["orientationMode"] = orientation_mode
        if lazy_convert is not None:
            payload["lazyConvert"] = lazy_convert
        if include_frame_diff is not None:
            payload["includeFrameDiff"] = include_frame_diff
        if diff_region is not None:
            payload["diffRegion"] = list(diff_region)
        started = time.perf_counter()
        try:
            with self._ax_deadline(timeout, operation="template match"):
                result = self._json_query(tasktypes.TASK_MASKED_TEMPLATE_MATCH, payload)
        except Exception as error:
            print("[hy_flow] find_image elapsedMs={:.1f} templates={} gray={} error={}".format(
                (time.perf_counter() - started) * 1000, count_for_log, int(gray), type(error).__name__), flush=True)
            raise
        if isinstance(result, dict) and isinstance(result.get("frameId"), int):
            self._last_frame_id = result["frameId"]
        elapsed_ms = (time.perf_counter() - started) * 1000
        if _should_log_hy_flow(elapsed_ms):
            print("[hy_flow] find_image elapsedMs={:.1f} templates={} matches={} gray={} frameId={}".format(
                elapsed_ms, count_for_log,
                len(result.get("matches") or []), int(gray), result.get("frameId")), flush=True)
        return result

    def get_element_tree(self, timeout=None, budget_ms=3000, mode="legacy",
                         attr_scope="numeric", probe_counts=False,
                         compact_attrs=False, max_attempts=None, filter=None,
                         build_geometry_tree=False):
        """Return the frontmost application's AX hierarchy within timeout seconds."""
        if isinstance(budget_ms, bool) or not isinstance(budget_ms, int) or not 100 <= budget_ms <= 30000:
            raise ValueError("AX budget_ms must be an integer from 100 to 30000")
        if mode not in ("legacy", "visible2095"):
            raise ValueError("AX mode must be legacy or visible2095")
        if attr_scope not in ("numeric", "string", "both"):
            raise ValueError("AX attr_scope must be numeric, string, or both")
        if not isinstance(probe_counts, bool):
            raise ValueError("AX probe_counts must be a bool")
        if not isinstance(compact_attrs, bool):
            raise ValueError("AX compact_attrs must be a bool")
        if not isinstance(build_geometry_tree, bool):
            raise ValueError("AX build_geometry_tree must be a bool")
        if max_attempts is not None and (isinstance(max_attempts, bool) or not isinstance(max_attempts, int) or not 1 <= max_attempts <= 4):
            raise ValueError("AX max_attempts must be an integer from 1 to 4")
        if filter is not None and not isinstance(filter, dict):
            raise ValueError("AX filter must be a dict")
        if timeout is None:
            timeout = max(10, budget_ms / 1000.0 + 5)
        started = time.perf_counter()
        try:
            tree = self._retry_ax_query(
                timeout, lambda: self._get_element_tree(
                    budget_ms, mode, attr_scope, probe_counts,
                    compact_attrs=compact_attrs, max_attempts=max_attempts,
                    ax_filter=filter, build_geometry_tree=build_geometry_tree))
        except Exception as error:
            print("[hy_flow] find_node elapsedMs={:.1f} mode={} attrScope={} probeCounts={} count=None candidateCount=None limitReached=None budgetMs=None requestedBudgetMs={} error={}".format(
                (time.perf_counter() - started) * 1000, mode, attr_scope, int(probe_counts), budget_ms, type(error).__name__), flush=True)
            raise
        elapsed_ms = (time.perf_counter() - started) * 1000
        ax_error = tree.get("axError")
        if ax_error:
            print("[hy_flow] find_node elapsedMs={:.1f} mode={} attrScope={} probeCounts={} count={} candidateCount={} limitReached={} budgetMs={} requestedBudgetMs={} axError={}".format(
                elapsed_ms, mode, attr_scope, int(probe_counts), tree.get("count"),
                tree.get("candidateCount"), tree.get("limitReached"), tree.get("budgetMs"), budget_ms, ax_error), flush=True)
        elif _should_log_hy_flow(elapsed_ms, has_error=bool(tree.get("limitReached"))):
            print("[hy_flow] find_node elapsedMs={:.1f} mode={} attrScope={} probeCounts={} count={} candidateCount={} limitReached={} budgetMs={} requestedBudgetMs={}".format(
                elapsed_ms, mode, attr_scope, int(probe_counts), tree.get("count"),
                tree.get("candidateCount"), tree.get("limitReached"), tree.get("budgetMs"), budget_ms), flush=True)
        return tree

    def _get_element_tree(self, budget_ms, mode, attr_scope="numeric", probe_counts=False,
                          compact_attrs=False, max_attempts=None, ax_filter=None,
                          build_geometry_tree=False):
        import base64
        import json

        extra = {}
        if compact_attrs:
            extra["compactAttrs"] = True
        if build_geometry_tree:
            extra["buildGeometryTree"] = True
        if max_attempts is not None:
            extra["maxAttempts"] = max_attempts
        if ax_filter is not None:
            extra["filter"] = ax_filter
        if extra:
            extra_b64 = base64.b64encode(json.dumps(extra, ensure_ascii=False).encode("utf-8")).decode("ascii")
            packet = datahandler.format_socket_data(tasktypes.TASK_ACCESSIBILITY_HIERARCHY,
                                                    budget_ms, mode, attr_scope,
                                                    1 if probe_counts else 0, extra_b64)
        elif attr_scope == "numeric" and not probe_counts:
            packet = datahandler.format_socket_data(tasktypes.TASK_ACCESSIBILITY_HIERARCHY,
                                                    budget_ms, mode)
        else:
            packet = datahandler.format_socket_data(tasktypes.TASK_ACCESSIBILITY_HIERARCHY,
                                                    budget_ms, mode, attr_scope, 1 if probe_counts else 0)
        self.s.sendall(packet)
        fields = self._recv_line()[:-2].split(b";;")
        if not fields or fields[0] != b"0":
            detail = fields[1].decode("utf-8", errors="replace") if len(fields) > 1 else "unknown error"
            if mode == "legacy" and detail.startswith("IOSSFPAX: 3: AX application pid=") and " returned no child elements" in detail:
                return {"count": 0, "axError": detail, "root": {"role": "AXApplication", "children": []}}
            raise RuntimeError("IOS-SFP AX hierarchy failed: {}".format(detail))
        if len(fields) != 3 or fields[1] != b"application/json":
            raise RuntimeError("Malformed IOS-SFP AX hierarchy response header")
        try:
            length = int(fields[2])
        except ValueError as error:
            raise RuntimeError("Malformed IOS-SFP AX hierarchy response length") from error
        if length <= 0:
            raise RuntimeError("Invalid IOS-SFP AX hierarchy response length")
        tree = json.loads(self._recv_exact(length))
        if not isinstance(tree, dict) or not isinstance(tree.get("root"), dict):
            raise RuntimeError("AX hierarchy response is missing root")
        return tree

    def find_tree_elements(self, *, identifier=None, label=None, value=None,
                           role=None, tree=None, timeout=None, budget_ms=3000, mode="legacy",
                           attr_scope="numeric", probe_counts=False,
                           compact_attrs=False, max_attempts=None, filter=None):
        """Find nodes recursively by their native AX attributes."""
        from iossfp.ax import find_tree_elements
        if tree is None:
            extra_kwargs = {}
            if compact_attrs:
                extra_kwargs["compact_attrs"] = True
            if max_attempts is not None:
                extra_kwargs["max_attempts"] = max_attempts
            if filter is not None:
                extra_kwargs["filter"] = filter
            if attr_scope == "numeric" and not probe_counts and not extra_kwargs:
                tree = self.get_element_tree(timeout=timeout, budget_ms=budget_ms, mode=mode)
            else:
                tree = self.get_element_tree(timeout=timeout, budget_ms=budget_ms, mode=mode,
                                             attr_scope=attr_scope, probe_counts=probe_counts,
                                             **extra_kwargs)
        return find_tree_elements(tree, identifier=identifier, label=label,
                                  value=value, role=role)

    def find_elements(self, *, text=None, type=None, clickable=None, snapshot=None, timeout=10):
        """Find native AX nodes with all supplied attributes matched exactly."""
        from iossfp.ax import find_elements
        if snapshot is None:
            snapshot = self.get_ui_elements(timeout=timeout)
        return find_elements(snapshot, text=text, type=type, clickable=clickable)

    def disconnect(self):
        self.s.close()


iossfp = IOSSFP

