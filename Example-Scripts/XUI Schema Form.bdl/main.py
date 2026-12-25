import json
from pathlib import Path

bundle = Path(__file__).resolve().parent
settings_file = bundle / "settings.json"
settings = json.loads(settings_file.read_text(encoding="utf-8")) if settings_file.is_file() else {}
print("XUI settings loaded:", settings)
