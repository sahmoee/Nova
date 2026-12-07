import XCTest
@testable import Nova

@MainActor
final class UIPresentationPolicyTests: XCTestCase {
    func testHomeHeroUsesPlatformMinimumsAndScalesWithAvailableHeight() {
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 350, platform: .iPhone, collapsed: false), 420)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 350, platform: .iPad, collapsed: false), 460)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 350, platform: .mac, collapsed: false), 285)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 1_000, platform: .iPhone, collapsed: false), 600, accuracy: 0.001)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 1_000, platform: .iPad, collapsed: false), 620, accuracy: 0.001)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 1_000, platform: .mac, collapsed: false), 680, accuracy: 0.001)
    }

    func testHomeHeroCollapsesOnlyOnAppleTV() {
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 1_000, platform: .appleTV, collapsed: false), 820, accuracy: 0.001)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 1_000, platform: .appleTV, collapsed: true), 420, accuracy: 0.001)
        XCTAssertEqual(OmniStyle.homeHeroHeight(in: 1_000, platform: .iPhone, collapsed: true), 600, accuracy: 0.001)
    }

    func testPrimaryNavigationMatchesEachShell() {
        XCTAssertEqual(AppTab.primaryTabs, [.home, .discover, .movies, .series, .library, .settings])
        XCTAssertEqual(AppTab.phoneTabs, [.home, .discover, .library, .settings])
    }

    func testHeroOffersOnePrimaryAndAtMostOneSecondaryAction() {
        XCTAssertEqual(HeroActionPolicy.actions(hasMoreInfo: true), [.play, .moreInfo])
        XCTAssertEqual(HeroActionPolicy.actions(hasMoreInfo: false), [.play])
    }

    func testHeroMotionHonorsBothMotionPreferences() {
        XCTAssertTrue(HeroMotionPolicy.allowsMotion(reduceArtworkMotion: false,
                                                    accessibilityReduceMotion: false))
        XCTAssertFalse(HeroMotionPolicy.allowsMotion(reduceArtworkMotion: true,
                                                     accessibilityReduceMotion: false))
        XCTAssertFalse(HeroMotionPolicy.allowsMotion(reduceArtworkMotion: false,
                                                     accessibilityReduceMotion: true))
    }

    func testSearchTrimsOnlyOuterWhitespace() {
        XCTAssertEqual(NovaPresentationPolicy.searchQuery("  English UK\n"), "English UK")
        XCTAssertEqual(NovaPresentationPolicy.searchQuery(" \n\t "), "")
        XCTAssertEqual(NovaPresentationPolicy.searchQuery("Sous-titré 日本語"), "Sous-titré 日本語")
    }

    func testProgressIsAlwaysFiniteAndBounded() {
        XCTAssertEqual(NovaPresentationPolicy.progress(.nan), 0)
        XCTAssertEqual(NovaPresentationPolicy.progress(.infinity), 0)
        XCTAssertEqual(NovaPresentationPolicy.progress(-0.4), 0)
        XCTAssertEqual(NovaPresentationPolicy.progress(1.4), 1)
        XCTAssertEqual(NovaPresentationPolicy.progress(0.45), 0.45)
    }

    func testDownloadRateCannotTrapIntegerConversion() {
        XCTAssertNil(NovaPresentationPolicy.rateBytes(nil))
        XCTAssertNil(NovaPresentationPolicy.rateBytes(.nan))
        XCTAssertNil(NovaPresentationPolicy.rateBytes(.infinity))
        XCTAssertNil(NovaPresentationPolicy.rateBytes(-1))
        XCTAssertNil(NovaPresentationPolicy.rateBytes(Double(Int64.max)))
        XCTAssertEqual(NovaPresentationPolicy.rateBytes(1024.5), 1024)
    }

    func testIdentityDeduplicationPreservesFirstProviderResult() {
        struct Track: Equatable { let id: String; let language: String }
        let english = Track(id: "en", language: "English")
        let french = Track(id: "fr", language: "French")
        let duplicate = Track(id: "en", language: "Duplicate English")
        XCTAssertEqual(NovaPresentationPolicy.unique([english, french, duplicate], by: \.id), [english, french])
        XCTAssertEqual(NovaPresentationPolicy.unique([Track](), by: \.id), [])
    }
}
