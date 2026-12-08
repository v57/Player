import Foundation
import XCTest

@testable import PlayerKit

/// Chapters start where the container says: Matroska keeps them in nanoseconds, which were read as microseconds, so
/// every chapter of an MKV landed 1000 times too late and Next Chapter jumped to the end.
final class ChapterTests: XCTestCase {
  func testMatroskaChapterStartsAreInSeconds() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Corpus/h264-chapters.mkv")
    guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("h264-chapters.mkv missing") }
    let demuxer = FFmpegDemuxer()
    try demuxer.open(url)
    XCTAssertEqual(demuxer.chapters.map(\.startTime), [0, 10, 20])
    XCTAssertEqual(demuxer.chapters.map(\.title), ["Chapter One", "Chapter Two", "Chapter Three"])
  }
}
