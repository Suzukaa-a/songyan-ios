import KeyboardCore
import XCTest

final class KeyCapAccessibilityTests: XCTestCase {
    func testAccessibilityPropertiesDefaultToNil() {
        let cap = KeyCap(id: "globe", title: "🌐", action: .switchKeyboard)
        XCTAssertNil(cap.accessibilityLabel)
        XCTAssertNil(cap.accessibilityActionName)
    }

    func testAccessibilityPropertiesArePreservedAndParticipateInEquality() {
        let base = KeyCap(
            id: "shift", title: "⇧", subtitle: nil, action: .cycleLayout,
            accessibilityLabel: "上档键", accessibilityActionName: "上档键")
        XCTAssertEqual(base.accessibilityLabel, "上档键")
        XCTAssertEqual(base.accessibilityActionName, "上档键")

        let differentLabel = KeyCap(
            id: "shift", title: "⇧", subtitle: nil, action: .cycleLayout,
            accessibilityLabel: "自定义", accessibilityActionName: "上档键")
        let differentActionName = KeyCap(
            id: "shift", title: "⇧", subtitle: nil, action: .cycleLayout,
            accessibilityLabel: "上档键", accessibilityActionName: "输入 ⇧")
        XCTAssertNotEqual(base, differentLabel)
        XCTAssertNotEqual(base, differentActionName)
    }
}
