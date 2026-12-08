"""Run the current removeCompleted implementation on a fake offline queue."""
from pathlib import Path
import os
import subprocess as sp
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "Nova/Services/DownloadManager.swift").read_text()
start = source.index("    func removeCompleted(confirmedIDs:")
end = source.index("\n    func cleanupCompleted", start)
view = (root / "Nova/Views/Settings/OfflineDownloadsView.swift").read_text()
assert "presenting: pendingCompletedRemoval" in view
assert "manager.removeCompleted(confirmedIDs: ids)" in view
assert "Text(\"Remove \\(count)" in view and "let count = ids.count" in view

fixture = """import Foundation
struct OfflineDownload {
    enum State { case complete, downloading, failed }
    var id: UUID
    var state: State
}
final class Fixture {
    var downloads: [OfflineDownload] = []
    var removed: Set<UUID> = []
    var writes = 0
    func removeFiles(_ value: OfflineDownload) { removed.insert(value.id) }
    func persistNow() { writes += 1 }
    func refreshAvailableStorage() {}
""" + source[start:end] + """
}
let original=UUID(), changed=UUID(), finishedLate=UUID(), missing=UUID()
let manager=Fixture()
manager.downloads=[.init(id: original,state: .complete),.init(id: changed,state: .complete),
                   .init(id: finishedLate,state: .downloading),.init(id: missing,state: .complete)]
let approved=Set(manager.downloads.filter { $0.state == .complete }.map { $0.id })
manager.downloads[1].state = .failed
manager.downloads[2].state = .complete
manager.downloads.removeLast()
manager.removeCompleted(confirmedIDs: approved)
precondition(manager.removed == [original])
precondition(Set(manager.downloads.map { $0.id }) == [changed,finishedLate])
precondition(manager.writes == 1)
manager.removeCompleted(confirmedIDs: approved)
precondition(manager.removed == [original] && manager.writes == 1)
print("Confirmed only; skipped failed, no longer present, and late completions. Replay was a no-op.")
"""
with tempfile.TemporaryDirectory() as scratch:
    path=Path(scratch)/"Fixture.swift"
    path.write_text(fixture)
    sdk=sp.check_output(["xcrun","--sdk","macosx","--show-sdk-path"],text=True).strip()
    sp.run(["xcrun","swiftc","-sdk",sdk,str(path),"-o",str(Path(scratch)/"fixture")],check=True)
    sp.run([str(Path(scratch)/"fixture")],check=True)
