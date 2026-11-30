import XCTest
@testable import ARTracker

final class MaskingRulesTests: XCTestCase {
    func testMaskTextReplacesCharactersWithStars() {
        let text = "Password123"
        let masked = MaskingRules.maskText(text)
        XCTAssertEqual(masked, "***********")
        XCTAssertEqual(masked.count, text.count)
    }

    func testMaskEmptyOrNilText() {
        XCTAssertEqual(MaskingRules.maskText(nil), "")
        XCTAssertEqual(MaskingRules.maskText(""), "")
    }

    func testMaskTextCapLength() {
        let longText = String(repeating: "A", count: 100)
        let masked = MaskingRules.maskText(longText)
        XCTAssertEqual(masked.count, 20) // capped at 20 stars
    }

    #if canImport(UIKit)
    @MainActor
    func testSensitiveFirstResponderDetectsMaskedAncestor() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        container.artrackerMasked = true

        let textField = UITextField(frame: CGRect(x: 10, y: 10, width: 200, height: 40))
        container.addSubview(textField)
        window.addSubview(container)
        window.isHidden = false

        // Not first responder yet
        XCTAssertFalse(MaskingRules.isSensitiveFirstResponderActive(in: window, maskAllText: false))

        // When textField becomes first responder, it inherits parent's mask
        _ = textField.becomeFirstResponder()
        XCTAssertTrue(MaskingRules.isSensitiveFirstResponderActive(in: window, maskAllText: false))
    }
    #endif
}

