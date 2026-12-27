import SwiftTerm
import UIKit
import XCTest
@testable import KanbanCodeMobile

/// A tap at a fixed point of the terminal.
private final class Tap: UITapGestureRecognizer {
    var point = CGPoint.zero
    override var state: UIGestureRecognizer.State { get { .ended } set {} }
    override func location(in view: UIView?) -> CGPoint { point }
}

private final class SentBytes: NSObject, TerminalViewDelegate {
    var text = ""
    func send(source: TerminalView, data: ArraySlice<UInt8>) { text += String(decoding: data, as: UTF8.self) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// A tap is a left click for a program that takes the mouse, and raises the
/// keyboard for one that does not.
@MainActor
final class TerminalTapTests: XCTestCase {
    /// What rush asks for: any-motion tracking (1003) in SGR encoding (1006).
    private static let mouseOn = "\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003h\u{1b}[?1006h"

    private let sent = SentBytes()
    private var window: UIWindow!
    private var view: RemoteTerminalView!

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        view = RemoteTerminalView(frame: CGRect(x: 0, y: 100, width: 390, height: 400))
        view.terminalDelegate = sent
        window.rootViewController?.view.addSubview(view)
    }

    override func tearDown() async throws {
        _ = view.resignFirstResponder()
        window.isHidden = true
        window = nil
    }

    /// Taps the middle of a cell, counted from 1 as SGR reports are.
    private func tap(col: Int, row: Int) {
        let term = view.getTerminal()
        let size = view.getOptimalFrameSize().size
        let tap = Tap()
        view.addGestureRecognizer(tap)
        tap.point = CGPoint(x: (CGFloat(col) - 0.5) * size.width / CGFloat(term.cols),
                            y: (CGFloat(row) - 0.5) * size.height / CGFloat(term.rows) + view.contentOffset.y)
        view.perform(NSSelectorFromString("singleTap:"), with: tap)
        view.removeGestureRecognizer(tap)
    }

    func testTheFirstTapIsALeftClickAndLeavesTheKeyboardDown() {
        view.feed(text: Self.mouseOn + "\u{1b}[20;3H")
        sent.text = ""
        tap(col: 5, row: 2)
        XCTAssertEqual(sent.text, "\u{1b}[<0;5;2M\u{1b}[<0;5;2m")
        XCTAssertFalse(view.isFirstResponder)
    }

    /// rush hides the cursor and draws a reversed cell in the box in use.
    func testAClickOnATextBoxRaisesTheKeyboard() async throws {
        view.feed(text: Self.mouseOn + "\u{1b}[?25l")
        sent.text = ""
        tap(col: 8, row: 20)
        XCTAssertEqual(sent.text, "\u{1b}[<0;8;20M\u{1b}[<0;8;20m")
        XCTAssertFalse(view.isFirstResponder)
        view.feed(text: "\u{1b}[20;3Habc\u{1b}[7m \u{1b}[0m")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(view.isFirstResponder)
    }

    /// rush draws no caret in its empty "describe a task" box.
    func testAClickOnAnEmptyPromptBoxRaisesTheKeyboard() async throws {
        view.feed(text: Self.mouseOn + "\u{1b}[?25l\u{1b}[20;2H│\u{1b}[20;4H❯\u{1b}[20;6Hdescribe a task")
        tap(col: 8, row: 20)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(view.isFirstResponder)
    }

    func testAClickAwayFromTheTextBoxLeavesTheKeyboardDown() async throws {
        view.feed(text: Self.mouseOn + "\u{1b}[?25l\u{1b}[20;3Habc\u{1b}[7m \u{1b}[0m\u{1b}[3;1H\u{1b}[7mpicked\u{1b}[0m")
        tap(col: 5, row: 3)
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertFalse(view.isFirstResponder)
    }

    func testWithoutTheMouseATapRaisesTheKeyboard() {
        sent.text = ""
        tap(col: 5, row: 2)
        XCTAssertEqual(sent.text, "")
        XCTAssertTrue(view.isFirstResponder)
    }
}
