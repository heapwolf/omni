#if os(macOS)
import XCTest
import AppKit
@testable import OmniUI

// Text typed in a sheet must survive the view behind it rendering again.

@MainActor private enum Probe {
    static var last: String?
    static var set: ((String) -> Void)?
}

@MainActor private struct SheetBody: View {
    @State var text = ""
    var body: some View {
        Probe.last = text
        Probe.set = { text = $0 }
        return Text("text=\(text)")
    }
}

@MainActor private struct Presenter: View {
    @State var tick = 0
    @State var shown = false
    var body: some View {
        Text("tick=\(tick)")
            .sheet(isPresented: $shown) { SheetBody() }
    }
}

final class SheetStateTests: XCTestCase {
    func testASheetKeepsItsStateWhenItsPresenterRenders() {
        MainActor.assumeIsolated {
            let screen = Presenter()
            let node = Node(screen)
            Engine.render(node)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView?.addSubview(node.native!)
            screen.shown = true
            XCTAssertEqual(Probe.last, "", "sheet never rendered")
            Probe.set?("12 Ade")
            XCTAssertEqual(Probe.last, "12 Ade")
            screen.tick += 1
            XCTAssertEqual(Probe.last, "12 Ade", "presenter render reset the sheet's state")
        }
    }
}
#endif
