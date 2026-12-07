#!/usr/bin/env python3
"""Compile the actual Library sort functions against synthetic movie rows."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[1]
path = Path(sys.argv[1]) if len(sys.argv) > 1 else repo / "Nova/Views/Library/LibraryView.swift"
source = path.read_text()


def declaration(marker):
    # These declarations contain balanced closure/switch braces and no braces in
    # strings. Failing to locate one is a test failure, not a skipped check.
    start = source.index(marker)
    opening = source.index("{", start)
    depth = 1
    for i in range(opening + 1, len(source)):
        depth += (source[i] == "{") - (source[i] == "}")
        if depth == 0:
            return source[start:i + 1]
    raise ValueError(marker)


order_property = "private var usesCollectionOrder:"
policy = declaration(order_property) if order_property in source else ""
swift = r'''
import Foundation

struct MediaItem {
    struct Metadata { var year: Int? = nil }
    let title: String
    let addedDate: Date
    let genre: String
    var seriesTitle: String? = nil
    var lastPlayedDate: Date? = nil
    var metadata = Metadata()
    var contentKey: String { title }
    var tvLibraryDisplayID: String { title }
}

struct Harness {
    enum Mode { case collection(UUID), recentlyAdded }
    enum Sort: CaseIterable { case recentlyAdded, title, year, recentlyPlayed }
    enum Page { case library, smb }
    var filter: Mode
    var libraryPage: Page = .library
    var sortOrder: Sort = .recentlyAdded
    var selectedGenre: String? = nil
    var sourceRows: [MediaItem]
    func tvGenres(for item: MediaItem) -> [String] { [item.genre] }
    var displayedItems: [MediaItem] { sortItems(sourceRows) }
    var commonTitles: [String] { displayedItems.map(\.title) }
    var tvTitles: [String] { tvDisplayedItems.map(\.title) }
'''
swift += "\n".join([policy, declaration("private func sortItems("),
                   declaration("private var tvDisplayedItems:")])
swift += r'''
}
let rows = [
    MediaItem(title: "Zulu", addedDate: Date(timeIntervalSince1970: 1), genre: "Drama",
              lastPlayedDate: Date(timeIntervalSince1970: 1), metadata: .init(year: 1980)),
    MediaItem(title: "Middle", addedDate: Date(timeIntervalSince1970: 2), genre: "Comedy",
              lastPlayedDate: Date(timeIntervalSince1970: 2), metadata: .init(year: 2000)),
    MediaItem(title: "Alpha", addedDate: Date(timeIntervalSince1970: 3), genre: "Drama",
              lastPlayedDate: Date(timeIntervalSince1970: 3), metadata: .init(year: 2020))
]
var failures = 0
func check(_ actual: [String], _ expected: [String], _ message: String) {
    if actual != expected {
        failures += 1
        print("FAIL \(message): \(actual) != \(expected)")
    }
}
var harness = Harness(filter: .collection(UUID()), sourceRows: rows)
for order in Harness.Sort.allCases {
    harness.sortOrder = order
    harness.selectedGenre = nil
    check(harness.commonTitles, ["Zulu", "Middle", "Alpha"], "pinned common order: \(order)")
    check(harness.tvTitles, ["Zulu", "Middle", "Alpha"], "pinned tvOS order: \(order)")
    harness.selectedGenre = "drama"
    check(harness.tvTitles, ["Zulu", "Alpha"], "pinned tvOS genre subset: \(order)")
}
harness.filter = .recentlyAdded
harness.sortOrder = .recentlyAdded
harness.selectedGenre = nil
check(harness.commonTitles, ["Alpha", "Middle", "Zulu"], "ordinary Library newest first")
check(harness.tvTitles, ["Alpha", "Middle", "Zulu"], "ordinary tvOS newest first")
harness.selectedGenre = "Drama"
check(harness.tvTitles, ["Alpha", "Zulu"], "ordinary tvOS genre keeps global sort")
harness.libraryPage = .smb
harness.filter = .collection(UUID())
harness.selectedGenre = "Drama"
check(harness.commonTitles, ["Alpha", "Middle", "Zulu"], "SMB ignores stale collection order")
check(harness.tvTitles, ["Alpha", "Middle", "Zulu"], "SMB ignores stale collection and genre")
if failures != 0 { exit(1) }
print("17 pinned Library and SMB ordering checks passed")
'''

with tempfile.TemporaryDirectory(prefix="nova-collection-order-") as tmp:
    tmp = Path(tmp)
    sample = tmp / "main.swift"
    sample.write_text(swift)
    compiler = os.environ.get("SWIFTC", "/usr/bin/swiftc")
    binary = tmp / "fixture"
    subprocess.run([compiler, "-module-cache-path", str(tmp / "modules"), str(sample), "-o", str(binary)],
                   check=True, timeout=90)
    subprocess.run([str(binary)], check=True, timeout=15)

