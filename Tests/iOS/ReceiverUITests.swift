import XCTest

final class ReceiverUITests: XCTestCase {
  func testUSBReceiverCanReadSystemLibrary() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--usb-full"]
    app.launch()
    let predicate = NSPredicate(
      format: "label IN %@",
      ["允许完全访问", "Allow Full Access", "Allow Access to All Photos", "允许访问所有照片"])
    let spring = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons.matching(
      predicate
    ).firstMatch
    if spring.waitForExistence(timeout: 3) { spring.tap() }
    let owned = app.buttons.matching(predicate).firstMatch
    if owned.exists { owned.tap() }
    XCTAssertTrue(app.buttons["暂停导入"].waitForExistence(timeout: 12), app.debugDescription)
    XCTAssertTrue(
      app.staticTexts["等待 Mac 发送下一批"].waitForExistence(timeout: 10), app.debugDescription)
  }
}
