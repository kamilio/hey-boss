import XCTest
@testable import HeyTalk

final class StreamingWAVTests: XCTestCase {
    private final class Task: URLSessionDataTask, @unchecked Sendable {
        override var response: URLResponse? {
            HTTPURLResponse(url: URL(string: "http://127.0.0.1/tts")!, statusCode: 200, httpVersion: nil, headerFields: nil)
        }
    }

    private func decode(_ pcm: [Int16], fragments: [Int]) throws -> [Float] {
        let rate = 24_000
        var wav = Data("RIFF".utf8)
        func u32(_ value: Int) { var n = UInt32(value).littleEndian; withUnsafeBytes(of: &n) { wav.append(contentsOf: $0) } }
        func u16(_ value: Int) { var n = UInt16(value).littleEndian; withUnsafeBytes(of: &n) { wav.append(contentsOf: $0) } }
        u32(36 + pcm.count * 2); wav.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(Data("data".utf8)); u32(pcm.count * 2)
        for sample in pcm { u16(Int(UInt16(bitPattern: sample))) }
        var chunks = [SpeechAudio]()
        let decoder = StreamingWAV { chunks.append($0) }, task = Task()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var offset = 0, part = 0
        while offset < wav.count {
            let end = min(wav.count, offset + fragments[part % fragments.count])
            decoder.urlSession(session, dataTask: task, didReceive: wav.subdata(in: offset..<end))
            offset = end; part += 1
        }
        if pcm.contains(where: { $0 != 0 }) { XCTAssertFalse(chunks.isEmpty, "Speech must stream before EOF") }
        XCTAssertFalse(chunks.contains(where: \.final))
        decoder.urlSession(session, task: task, didCompleteWithError: nil)
        if let error = decoder.error { throw error }
        XCTAssertEqual(chunks.filter(\.final).count, 1)
        XCTAssertEqual(chunks.last?.final, true)
        XCTAssertTrue(chunks.allSatisfy { $0.sampleRate == Double(rate) && !$0.samples.isEmpty })
        XCTAssertEqual(chunks.flatMap(\.samples), decoder.samples, "Alignment must receive exactly the streamed waveform")
        return decoder.samples
    }

    func testTrimsPaddingAcrossBlocksWithoutChangingInteriorPauses() throws {
        let voice = (0..<7_200).map { Int16($0 % 2 == 0 ? 4096 : -4096) }
        let pause = [Int16](repeating: 0, count: 18_000)
        let pcm = [Int16](repeating: 0, count: 12_000) + voice + pause + voice + [Int16](repeating: 0, count: 24_000)
        let expected = ([Int16](repeating: 0, count: 600) + voice + pause + voice + [Int16](repeating: 0, count: 1_200)).map { Float($0) / 32768 }
        for fragments in [[pcm.count * 2 + 44], [1, 43, 6001, 4095, 17]] {
            XCTAssertEqual(try decode(pcm, fragments: fragments), expected)
        }
    }

    func testUnpaddedSpeechKeepsFirstAndLastSamples() throws {
        let pcm: [Int16] = [Int16.min] + Array(repeating: 512, count: 12_000) + [Int16.max]
        XCTAssertEqual(try decode(pcm, fragments: [31, 6003]), pcm.map { Float($0) / 32768 })
    }

    func testSilenceOnlyTerminatesWithBoundedPadding() throws {
        let samples = try decode(Array(repeating: 0, count: 48_000), fragments: [17, 6001])
        XCTAssertEqual(samples.count, 600)
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
    }
}
