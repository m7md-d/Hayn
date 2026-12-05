import XCTest

final class AlbumCropTests: XCTestCase {
  func testImportedVideo() throws {
    continueAfterFailure = false
    let filename = try XCTUnwrap(ProcessInfo.processInfo.environment["HAYN_ALBUM_FILENAME"])
    let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
    photos.activate()
    XCTAssertTrue(photos.wait(for: .runningForeground, timeout: 10))
    let cancelEdit = photos.buttons["edit.cancelButton"].firstMatch
    if cancelEdit.exists { cancelEdit.tap() }
    let back = photos.buttons["BackButton"].firstMatch
    if back.exists { back.tap() }

    let introductoryButton = photos.buttons.matching(NSPredicate(
      format: "label IN %@", ["Continue", "متابعة", "Don’t Allow", "Don't Allow", "عدم السماح"]
    )).firstMatch
    for _ in 0..<2 {
      if !introductoryButton.waitForExistence(timeout: 2) { break }
      introductoryButton.tap()
    }

    let grid = photos.images.matching(identifier: "PXGGridLayout-Info")
    XCTAssertTrue(grid.firstMatch.waitForExistence(timeout: 15), photos.debugDescription)
    let candidates = grid.allElementsBoundByIndex.indices.reversed()
    let info = photos.buttons["PUOneUpBarButtonItemIdentifierToggleDetails"].firstMatch
    let file = photos.staticTexts["com.apple.photos.infoPanel.filename"].firstMatch
    var thumbnail: XCUIScreenshot?
    for index in candidates {
      let item = grid.element(boundBy: index)
      guard item.isHittable, item.label.contains("Video") || item.label.contains("فيديو") else { continue }
      let candidate = item.screenshot()
      item.tap()
      XCTAssertTrue(info.waitForExistence(timeout: 5), photos.debugDescription)
      info.tap()
      XCTAssertTrue(file.waitForExistence(timeout: 5), photos.debugDescription)
      let actual = file.value as? String
      print("Album filename: \(actual ?? "?")")
      info.tap()
      if actual == filename || actual == "\(filename).mp4" {
        thumbnail = candidate
        break
      }
      photos.buttons["BackButton"].firstMatch.tap()
      XCTAssertTrue(grid.firstMatch.waitForExistence(timeout: 5))
    }
    attach("thumbnail", try XCTUnwrap(thumbnail, "Could not locate \(filename) in the visible grid"))

    let pause = photos.buttons.matching(NSPredicate(
      format: "label CONTAINS[c] 'Pause' OR label CONTAINS 'إيقاف مؤقت'"
    )).firstMatch
    if !pause.waitForExistence(timeout: 2) {
      let play = photos.buttons.matching(NSPredicate(
        format: "label ==[c] 'Play' OR label == 'تشغيل'"
      )).firstMatch
      if play.exists && play.isHittable { play.tap() }
    }
    XCTAssertTrue(pause.waitForExistence(timeout: 5), photos.debugDescription)
    attach("playback", photos.screenshot())

    if ProcessInfo.processInfo.environment["HAYN_ALBUM_REVERT"] == "1" {
      let edit = photos.buttons.matching(NSPredicate(
        format: "label ==[c] 'Edit' OR identifier CONTAINS[c] 'BarButtonItemIdentifierEdit'"
      )).firstMatch
      XCTAssertTrue(edit.waitForExistence(timeout: 5), photos.debugDescription)
      edit.tap()
      let revert = photos.buttons.matching(NSPredicate(
        format: "identifier == 'edit.doneButton' AND label IN %@", ["Revert", "إرجاع"]
      )).firstMatch
      XCTAssertTrue(revert.waitForExistence(timeout: 10), photos.debugDescription)
      attach("editorVideo", photos.screenshot())
      let crop = photos.buttons["edit.tool.crop"].firstMatch
      XCTAssertTrue(crop.waitForExistence(timeout: 5), photos.debugDescription)
      crop.tap()
      attach("editorCrop", photos.screenshot())
      revert.tap()
      let confirm = photos.buttons.matching(NSPredicate(
        format: "label ==[c] 'Revert to Original' OR label CONTAINS 'الأصل'"
      )).firstMatch
      XCTAssertTrue(confirm.waitForExistence(timeout: 5), photos.debugDescription)
      confirm.tap()
      if !pause.waitForExistence(timeout: 2) {
        let play = photos.buttons.matching(NSPredicate(
          format: "label ==[c] 'Play' OR label == 'تشغيل'"
        )).firstMatch
        if play.exists && play.isHittable { play.tap() }
      }
      XCTAssertTrue(pause.waitForExistence(timeout: 10), photos.debugDescription)
      attach("reverted", photos.screenshot())
    }

    photos.buttons["BackButton"].firstMatch.tap()
    XCTAssertTrue(grid.firstMatch.waitForExistence(timeout: 8), photos.debugDescription)
  }

  private func attach(_ name: String, _ screenshot: XCUIScreenshot) {
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
