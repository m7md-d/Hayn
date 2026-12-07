import XCTest

final class PhotosAnimationTests: XCTestCase {
  func testCaptureRequiresOpenDedicatedAlbum() {
    let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
    let absentAlbum = "Hayn QA \(UUID())"
    XCTAssertThrowsError(try requireOpenTestAlbum(photos, absentAlbum)) { error in
      XCTAssertTrue(error is XCTSkip)
    }
  }

  func testSavedAnimationsAndStills() throws {
    let requested = try XCTUnwrap(ProcessInfo.processInfo.environment["HAYN_ALBUM_ITEMS"])
    let data = try XCTUnwrap(requested.data(using: .utf8))
    let items = try JSONDecoder().decode([Item].self, from: data)
    let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
    let title = ProcessInfo.processInfo.environment["HAYN_ALBUM_TITLE"] ?? ""
    if title.isEmpty {
      photos.activate()
      let welcome = photos.buttons.matching(NSPredicate(
        format: "label IN %@", ["Continue", "Don't Allow", "Don’t Allow", "متابعة", "عدم السماح"]
      )).firstMatch
      for _ in 0..<3 {
        if !welcome.waitForExistence(timeout: 2) { break }
        welcome.tap()
      }
    } else {
      try requireOpenTestAlbum(photos, title)
    }

    let grid = photos.images.matching(identifier: "PXGGridLayout-Info")
    XCTAssertTrue(grid.firstMatch.waitForExistence(timeout: 15), "Test album grid is unavailable")
    let info = photos.buttons["PUOneUpBarButtonItemIdentifierToggleDetails"].firstMatch
    let filename = photos.staticTexts["com.apple.photos.infoPanel.filename"].firstMatch
    var remaining = Dictionary(uniqueKeysWithValues: items.map { (stem($0.filename), $0) })
    let expected = Set(remaining.keys)
    var visited = Set<String>()

    for _ in 0..<4 {
      try requireOpenTestAlbum(photos, title)
      let cells = grid.allElementsBoundByIndex.filter(\.isHittable)
      for cell in cells.reversed() {
        try requireOpenTestAlbum(photos, title)
        cell.tap()
        guard info.waitForExistence(timeout: 5) else {
          XCTFail("Couldn't open an asset in the test album")
          return
        }
        info.tap()
        XCTAssertTrue(filename.waitForExistence(timeout: 4))
        let name = (filename.value as? String ?? filename.label)
        if !title.isEmpty && !expected.contains(stem(name)) {
          throw XCTSkip("Unexpected asset in the dedicated album")
        }
        info.tap()
        if let item = remaining.removeValue(forKey: stem(name)) {
          let animated = item.kind == "animation"
          for index in 0..<(animated ? 12 : 1) {
            let shot = XCTAttachment(screenshot: photos.screenshot())
            shot.name = "\(item.name)--\(index)"
            shot.lifetime = .keepAlways
            add(shot)
            if animated { Thread.sleep(forTimeInterval: 0.19) }
          }
          print("PHOTOS_QA \(item.name) \(name)")
        }
        visited.insert(name)
        photos.buttons["BackButton"].firstMatch.tap()
        if remaining.isEmpty { return }
      }
      try requireOpenTestAlbum(photos, title)
      photos.swipeDown()
    }
    XCTFail("Missing saved assets: \(remaining.keys.sorted()); opened: \(visited.sorted())")
  }

  private func requireOpenTestAlbum(_ photos: XCUIApplication, _ title: String) throws {
    guard !title.isEmpty else { return }
    guard photos.state == .runningForeground,
          photos.navigationBars[title].firstMatch.exists else {
      throw XCTSkip("Open the dedicated test album before capture: \(title)")
    }
  }

  private struct Item: Decodable {
    let name: String
    let filename: String
    let kind: String
  }

  private func stem(_ name: String) -> String {
    let ext = (name as NSString).pathExtension.lowercased()
    return ["gif", "webp", "avif", "png", "jpg", "jpeg"].contains(ext)
      ? (name as NSString).deletingPathExtension : name
  }
}
