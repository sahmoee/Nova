#!/usr/bin/env python3
"""Run native checks on the exact Swift policy used by the iPad screen."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'Nova/Views/Catalog/ContentDetailView.swift').read_text(encoding="utf-8")
declaration = 'struct NovaPadTitleLayout {'
if declaration not in source:
    raise SystemExit("FAIL: production iPad layout policy is missing")
policy = declaration + source.split(declaration, 1)[1].split("\n}\n", 1)[0] + "\n}\n"
checks = r'''
func expect(_ condition: Bool, _ message: String) { precondition(condition, message) }
let ipadPortrait = NovaPadTitleLayout(isPad: true, width: 760, accessibilityText: false)
let ipadLandscape = NovaPadTitleLayout(isPad: true, width: 1000, accessibilityText: false)
let splitWindow = NovaPadTitleLayout(isPad: true, width: 440, accessibilityText: false)
let enlarged = NovaPadTitleLayout(isPad: true, width: 1200, accessibilityText: true)
let phone = NovaPadTitleLayout(isPad: false, width: 400, accessibilityText: false)
expect(!ipadPortrait.movesActionsBelowArtwork && !ipadPortrait.usesTwoPanels, "Keep portrait overlay but stack panels")
expect(!ipadLandscape.movesActionsBelowArtwork && ipadLandscape.usesTwoPanels, "Fill landscape with a two-panel detail")
expect(splitWindow.usesNarrowArtwork && splitWindow.movesActionsBelowArtwork && !splitWindow.usesTwoPanels, "Compact iPad moves actions outside hero")
expect(enlarged.movesActionsBelowArtwork && !enlarged.usesTwoPanels, "Accessibility text keeps a readable single column")
expect(!phone.movesActionsBelowArtwork && !phone.usesTwoPanels, "Do not change the existing phone layout")
expect(NovaPadTitleLayout(isPad: true, width: 899, accessibilityText: false).usesTwoPanels == false, "At 899 stay single")
expect(NovaPadTitleLayout(isPad: true, width: 900, accessibilityText: false).usesTwoPanels == true, "At 900 use both panels")
print("7 Nova iPad width-policy checks passed")
'''
with tempfile.TemporaryDirectory(prefix="ipad-policy-") as directory:
    script = Path(directory) / "checks.swift"
    script.write_text("import Foundation\n" + policy + checks, encoding="utf-8")
    subprocess.run(["swift", "-module-cache-path", str(Path(directory) / "cache"), str(script)], check=True)
