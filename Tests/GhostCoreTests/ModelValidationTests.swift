import XCTest
@testable import GhostCore

final class ModelValidationTests: XCTestCase {
    private func mutatedModel(_ edit: (inout [String: Any], inout Data) -> Void) throws -> URL {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tiny", withExtension: "gtw", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: fixture)
        let length = data.subdata(in: 4..<8).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        var header = try XCTUnwrap(JSONSerialization.jsonObject(with: data.subdata(in: 8..<(8 + length))) as? [String: Any])
        var payload = data.subdata(in: (8 + length)..<data.count)
        edit(&header, &payload)
        let json = try JSONSerialization.data(withJSONObject: header)
        var output = Data("GTW1".utf8)
        withUnsafeBytes(of: UInt32(json.count).littleEndian) { output.append(contentsOf: $0) }
        output.append(json)
        output.append(payload)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gtw")
        try output.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRejectsNegativeAndOverflowingTensorRanges() throws {
        for (field, value) in [("offset", -1), ("count", -1), ("offset", Int.max), ("count", Int.max)] {
            let url = try mutatedModel { header, _ in
                var tensors = header["tensors"] as! [String: [String: Any]]
                tensors["E"]![field] = value
                header["tensors"] = tensors
            }
            XCTAssertThrowsError(try TinyGRU(contentsOf: url), field)
        }
    }

    func testRejectsEveryMismatchedTensorShape() throws {
        for name in ["E", "Wh", "Wx", "bx", "bhn", "P", "bo", "a_in", "a_out", "T_in", "T_out", "s_in", "s_out"] {
            let url = try mutatedModel { header, _ in
                var tensors = header["tensors"] as! [String: [String: Any]]
                tensors[name]!["shape"] = [Int.max, Int.max]
                header["tensors"] = tensors
            }
            XCTAssertThrowsError(try TinyGRU(contentsOf: url), name)
        }
    }

    func testRejectsTruncatedPayloadAndNonfiniteWeights() throws {
        let truncated = try mutatedModel { _, payload in payload.removeLast() }
        XCTAssertThrowsError(try TinyGRU(contentsOf: truncated))
        let nonfinite = try mutatedModel { _, payload in
            withUnsafeBytes(of: Float.nan) { payload.replaceSubrange(0..<4, with: $0) }
        }
        XCTAssertThrowsError(try TinyGRU(contentsOf: nonfinite))
    }

    func testRejectsNonpositiveTemperature() throws {
        for temperature in [0.0, -1.0] {
            let url = try mutatedModel { header, _ in header["meta"] = ["temperature": temperature] }
            XCTAssertThrowsError(try TinyGRU(contentsOf: url))
        }
    }
}
