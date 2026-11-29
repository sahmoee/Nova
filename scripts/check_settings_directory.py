#!/usr/bin/env python3
"""Structural guard for Settings entry points; complements app builds."""
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
source = (root / "Nova/Views/Settings/SettingsView.swift").read_text()
tv = (root / "Nova/Views/Settings/TVSettingsPanels.swift").read_text()
assert "ViewThatFits(in: .horizontal)" in source and "isAccessibilitySize" in source
assert "NavigationStack(path: $path)" in source and ".tvRootMenu()" in source and ".focusSection()" in source
assert re.search(r'quickAction\("aisearch", "AI & Family".*?AnyView\(AISearchSettingsView\(\)\)', source, re.S)
assert re.search(r'quickAction\("backup", "[^"]+".*?AnyView\(BackupView\(\)\)', source, re.S)
assert "AISearchSettingsView()" not in tv, "The AI route should not be duplicated under Library"
assert all(f'id: "{route}"' in source for route in (
    "playback", "streaming", "appearance", "subtitles", "accessibility", "sources", "accounts",
    "addons", "playlink", "setup", "library", "downloads", "library-folders", "experience",
    "bookmarks", "up-next", "playback-speed", "sleep-timer", "calendar", "qa", "advanced", "privacy",
))
print("Settings directory: responsive variants, direct AI/backup, existing routes and TV focus/tab stack preserved.")
