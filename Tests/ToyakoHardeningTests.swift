import XCTest
@testable import Toyako

final class ToyakoHardeningTests: XCTestCase {
    func testLRCMetadataIsExcludedAndOffsetIsApplied() {
        let content = """
        [ar:Example Artist]
        [ti:Example Track]
        [offset:1500]
        [00:01.00]First line
        [00:02.25]Second line
        """

        let lyrics = LRCParser.parse(content: content)

        XCTAssertEqual(lyrics.count, 2)
        XCTAssertEqual(lyrics.map(\.text), ["First line", "Second line"])
        XCTAssertEqual(lyrics[0].time, 2.5, accuracy: 0.001)
        XCTAssertEqual(lyrics[1].time, 3.75, accuracy: 0.001)
    }

    func testPlainTextFallbackDoesNotExposeLRCMetadata() {
        let content = """
        [ar:Example Artist]
        [ti:Example Track]
        First lyric
        Second lyric
        """

        let lyrics = LRCParser.parse(content: content)

        XCTAssertEqual(lyrics.map(\.text), ["First lyric", "Second lyric"])
        XCTAssertEqual(lyrics.map(\.time), [0, 4])
    }

    func testLRCRejectsInvalidSecondValues() {
        let lyrics = LRCParser.parse(content: "[00:99.00]Not a valid timestamp")

        XCTAssertTrue(lyrics.isEmpty)
    }

    func testAlbumGroupIdentityDoesNotCollideOnUnderscores() {
        let first = AlbumGroup(name: "A_B", artist: "C", artworkURL: nil, tracks: [])
        let second = AlbumGroup(name: "A", artist: "B_C", artworkURL: nil, tracks: [])

        XCTAssertNotEqual(first.id, second.id)
    }

    func testRemovingTheCurrentQueueItemPointsToTheNextItem() {
        let nextIndex = PlaybackQueueIndexing.nextIndexAfterRemoving(
            currentIndex: 1,
            removedOffsets: IndexSet(integer: 1),
            remainingCount: 2
        )

        XCTAssertEqual(nextIndex, 1)
    }

    func testRemovingItemsBeforeTheCurrentQueueItemKeepsItsRelativePosition() {
        let nextIndex = PlaybackQueueIndexing.nextIndexAfterRemoving(
            currentIndex: 2,
            removedOffsets: IndexSet([0]),
            remainingCount: 2
        )

        XCTAssertEqual(nextIndex, 1)
    }

    func testSmartSearchKeepsExactMatchesAheadOfTypoMatches() {
        let exact = LocalTrack(
            url: URL(fileURLWithPath: "/Toyako/Beatles.mp3"),
            title: "Beatles",
            artist: "The Beatles"
        )
        let fuzzy = LocalTrack(
            url: URL(fileURLWithPath: "/Toyako/Beetles.mp3"),
            title: "Beetles",
            artist: "The Beetles"
        )

        let results = SmartLibrarySearch.rank([fuzzy, exact], query: "Beatles")

        XCTAssertEqual(results.first?.id, exact.id)
        XCTAssertTrue(results.contains(where: { $0.id == fuzzy.id }))
    }

    func testTTMLParserProducesTimedLines() {
        let content = """
        <tt xmlns="http://www.w3.org/ns/ttml">
          <body>
            <div>
              <p begin="1s" end="3s">
                <span begin="1s" end="2s">Hello</span>
              </p>
            </div>
          </body>
        </tt>
        """

        let lyrics = TTMLParser.parse(content: content)

        XCTAssertEqual(lyrics.count, 1)
        XCTAssertEqual(lyrics[0].time, 1.0, accuracy: 0.001)
    }
}
