import XCTest
import SwiftUI
import UIKit
@testable import HeyConversation

final class MixedContentPerformanceTests: XCTestCase {
    @MainActor func testMountedMixedReplyStreamingLayoutPerformance() throws {
        continueAfterFailure = false
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mixed-streaming-performance", withExtension: "md"))
        let source = try String(contentsOf: url, encoding: .utf8)
        var tableLines = [Range<String.Index>]()
        source.enumerateSubstrings(in: source.startIndex..<source.endIndex, options: .byLines) { line, range, _, _ in
            if line?.hasPrefix("|") == true { tableLines.append(range) }
        }
        guard tableLines.count >= 3 else { return XCTFail("The performance fixture needs a header, delimiter, and data rows.") }
        let initial = String(source[..<tableLines[0].lowerBound])
        let header = String(source[tableLines[0]])
        let trailing = source[try XCTUnwrap(tableLines.last).upperBound...]
        let finalHeading = try XCTUnwrap(trailing.split(separator: "\n").first)
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        let snapshots = [tableLines[0].upperBound, tableLines[2].upperBound, try XCTUnwrap(tableLines.last).upperBound]
            .map { String(source[..<$0]) } + [source]
        let labels = ["literal header", "table recognition", "remaining rows", "final paragraph"]

        func content(_ text: String) -> some View {
            ScrollView { ConversationMessage(text: text).frame(maxWidth: .infinity, alignment: .leading) }
                .environment(\.dynamicTypeSize, .large)
        }
        let host = UIHostingController(rootView: content(initial))
        host.traitOverrides.preferredContentSizeCategory = .large
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 335, height: 667))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func layout() {
            host.view.setNeedsLayout()
            _ = host.sizeThatFits(in: CGSize(width: 335, height: 667))
            host.view.layoutIfNeeded()
        }
        func textViews(_ view: UIView) -> [UITextView] {
            (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        layout()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout()
        let precedingText = try XCTUnwrap(textViews(host.view).first?.text)
        var elapsed = [Double]()
        var stages = [[Double]]()
        let options = XCTMeasureOptions()
        options.iterationCount = 10
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()], options: options) {
            host.rootView = content(initial)
            layout()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            layout()
            var completed = [Bool]()
            var times = [Double]()
            self.startMeasuring()
            let start = ProcessInfo.processInfo.systemUptime
            for (index, snapshot) in snapshots.enumerated() {
                let update = ProcessInfo.processInfo.systemUptime
                host.rootView = content(snapshot)
                layout()
                let views = textViews(host.view)
                let prefixComplete = index == 0 ? views.first?.text.contains(header) == true : views.first?.text == precedingText
                let tailComplete = index != snapshots.count - 1 || views.contains { $0.text.contains(finalHeading) }
                completed.append(prefixComplete && tailComplete)
                times.append((ProcessInfo.processInfo.systemUptime - update) * 1000)
            }
            elapsed.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            self.stopMeasuring()
            stages.append(times)
            for (index, complete) in completed.enumerated() {
                XCTAssertTrue(complete, "Reject deferred rendering measurement at \(labels[index]); the native text was not updated synchronously.")
            }
        }
        // XCTest discards its first invocation as warmup; report the same samples.
        let samples = Array(elapsed.dropFirst())
        XCTAssertEqual(samples.count, 10)
        func report(_ name: String, _ values: [Double]) {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return }
            let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
            let p95 = sorted[max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1)]
            print(String(format: "MIXED_IOS %@ bytes=%d samples=%d median=%.3fms p95=%.3fms max=%.3fms", name, source.utf8.count, sorted.count, median, p95, sorted.last!))
        }
        report("four streaming updates", samples)
        for index in snapshots.indices { report(labels[index], stages.dropFirst().map { $0[index] }) }
    }
}
