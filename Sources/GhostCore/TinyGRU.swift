import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

public enum ModelError: Error { case badFile(String) }

/// The hinted GRU, ~1M parameters, evaluated on the CPU one byte at a time.
/// Mirrors training/runtime.py `Model.step`. No ML framework needed at runtime.
public final class TinyGRU {
    public let d: Int
    public let hidden: Int
    public let temperature: Double

    private let E, Wx, Wh, bx, bhn, P, bo, aIn, aOut, TIn, TOut: [Float]
    private let sIn, sOut: Float

    /// Loads a GTW1 file: "GTW1", u32 header length, JSON header, little-endian float32 data.
    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        guard data.count > 8, data.prefix(4) == Data("GTW1".utf8) else { throw ModelError.badFile("not a GTW1 file") }
        let hl = data.subdata(in: 4..<8).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard data.count >= 8 + hl,
              let header = try JSONSerialization.jsonObject(with: data.subdata(in: 8..<(8 + hl))) as? [String: Any],
              let tensors = header["tensors"] as? [String: [String: Any]] else { throw ModelError.badFile("bad header") }
        let base = 8 + hl

        let floatCount = (data.count - base) / 4
        func tensor(_ name: String) throws -> ([Float], [Int]) {
            guard let t = tensors[name], let off = t["offset"] as? Int, let n = t["count"] as? Int,
                  let shape = t["shape"] as? [Int], off >= 0, n > 0,
                  off <= floatCount, n <= floatCount - off
            else { throw ModelError.badFile("invalid tensor \(name)") }
            var size = 1
            for dimension in shape {
                guard dimension > 0, dimension <= n / size else {
                    throw ModelError.badFile("invalid shape for \(name)")
                }
                size *= dimension
            }
            guard size == n else { throw ModelError.badFile("shape/count mismatch for \(name)") }
            var out = [Float](repeating: 0, count: n)
            let start = base + off * 4
            out.withUnsafeMutableBufferPointer { data.copyBytes(to: $0, from: start..<(start + n * 4)) }
            guard out.allSatisfy(\.isFinite) else { throw ModelError.badFile("nonfinite weights in \(name)") }
            return (out, shape)
        }

        let (e, eShape) = try tensor("E")
        let (wh, whShape) = try tensor("Wh")
        guard eShape.count == 2, eShape[0] == 256, whShape.count == 2 else { throw ModelError.badFile("unexpected shapes") }
        E = e; Wh = wh
        d = eShape[1]; hidden = whShape[1]
        // Bounds derived from the payload keep all dimension arithmetic safe.
        guard d <= floatCount / HintSpec.nFid, hidden <= floatCount / 3,
              whShape[0] == 3 * hidden else { throw ModelError.badFile("unexpected dimensions") }
        func weights(_ name: String, _ shape: [Int]) throws -> [Float] {
            let (values, actual) = try tensor(name)
            guard actual == shape else { throw ModelError.badFile("unexpected shape for \(name)") }
            return values
        }
        Wx = try weights("Wx", [3 * hidden, d])
        bx = try weights("bx", [3 * hidden]); bhn = try weights("bhn", [hidden])
        P = try weights("P", [d, hidden]); bo = try weights("bo", [256])
        aIn = try weights("a_in", [HintSpec.nFid]); aOut = try weights("a_out", [HintSpec.nFid])
        TIn = try weights("T_in", [HintSpec.nFid, d]); TOut = try weights("T_out", [HintSpec.nFid, d])
        // numpy's contiguous export represents MLX scalars as one-element arrays.
        func scalar(_ name: String) throws -> Float {
            let (values, _) = try tensor(name)
            guard values.count == 1 else { throw ModelError.badFile("invalid scalar \(name)") }
            return values[0]
        }
        sIn = try scalar("s_in"); sOut = try scalar("s_out")
        temperature = ((header["meta"] as? [String: Any])?["temperature"] as? Double) ?? 1.0
        guard temperature.isFinite, temperature > 0 else { throw ModelError.badFile("invalid temperature") }
    }

    public func zeroState() -> [Float] { [Float](repeating: 0, count: hidden) }

    private func matvec(_ m: [Float], _ rows: Int, _ cols: Int, _ x: [Float]) -> [Float] {
        var y = [Float](repeating: 0, count: rows)
        #if canImport(Accelerate)
        vDSP_mmul(m, 1, x, 1, &y, 1, vDSP_Length(rows), 1, vDSP_Length(cols))
        #else
        for r in 0..<rows {
            var s: Float = 0
            let o = r * cols
            for c in 0..<cols { s += m[o + c] * x[c] }
            y[r] = s
        }
        #endif
        return y
    }

    @inline(__always) private func sigmoid(_ x: Float) -> Float { 1 / (1 + exp(-x)) }

    /// Consume one byte (with the hints for what follows it); returns next-byte logits.
    public func step(h: inout [Float], byte: UInt8, hints: HintSlots?) -> [Float] {
        let H = hidden
        var x = Array(E[(Int(byte) * d)..<((Int(byte) + 1) * d)])
        var vout = [Float](repeating: 0, count: d)
        if let hints {
            var vin = [Float](repeating: 0, count: d)
            for k in 0..<HintSpec.nSlots {
                let f = Int(hints.fid[k])
                if f == 0 { continue }
                let e0 = Int(hints.hb[k]) * d, t0 = f * d
                let ai = aIn[f], ao = aOut[f]
                for j in 0..<d {
                    vin[j] += ai * E[e0 + j] + TIn[t0 + j]
                    vout[j] += ao * E[e0 + j] + TOut[t0 + j]
                }
            }
            for j in 0..<d { x[j] += sIn * vin[j] }
        }
        let gx = matvec(Wx, 3 * H, d, x)
        let gh = matvec(Wh, 3 * H, H, h)
        for i in 0..<H {
            let r = sigmoid(gx[i] + bx[i] + gh[i])
            let z = sigmoid(gx[H + i] + bx[H + i] + gh[H + i])
            let n = tanh(gx[2 * H + i] + bx[2 * H + i] + r * (gh[2 * H + i] + bhn[i]))
            h[i] = (1 - z) * n + z * h[i]
        }
        var o = matvec(P, d, H, h)
        for j in 0..<d { o[j] += sOut * vout[j] }
        var logits = matvec(E, 256, d, o)
        for v in 0..<256 { logits[v] += bo[v] }
        return logits
    }

    /// Temperature-scaled softmax; returns the most likely byte and its probability.
    public func top(_ logits: [Float]) -> (byte: UInt8, p: Double) {
        var best = 0
        for i in 1..<logits.count where logits[i] > logits[best] { best = i }
        let m = Double(logits[best])
        var sum = 0.0
        for v in logits { sum += Foundation.exp((Double(v) - m) / temperature) }
        return (UInt8(best), 1.0 / sum)
    }
}
