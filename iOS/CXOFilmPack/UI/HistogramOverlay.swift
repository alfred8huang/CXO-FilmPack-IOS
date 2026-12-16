import SwiftUI
import UIKit

struct RGBHistogramData: Equatable, Sendable {
    static let bins = 64
    let r: [Float]
    let g: [Float]
    let b: [Float]

    static func compute(from image: UIImage) -> RGBHistogramData? {
        guard let cg = image.cgImage,
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let side = 96
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: side * bytesPerRow)
        let ok = pixels.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard ok else { return nil }

        var rBins = [Int](repeating: 0, count: bins)
        var gBins = [Int](repeating: 0, count: bins)
        var bBins = [Int](repeating: 0, count: bins)

        let count = side * side
        for i in 0..<count {
            let base = i * 4
            rBins[Int(pixels[base] >> 2)] += 1
            gBins[Int(pixels[base + 1] >> 2)] += 1
            bBins[Int(pixels[base + 2] >> 2)] += 1
        }

        // Normalize against interior bins (1...62) so pure black/white borders do not crush midtones.
        var peak = 0
        for i in 1..<(bins - 1) {
            peak = max(peak, rBins[i], gBins[i], bBins[i])
        }
        if peak == 0 {
            for i in 0..<bins {
                peak = max(peak, rBins[i], gBins[i], bBins[i])
            }
        }
        guard peak > 0 else { return nil }
        let invPeak = 1.0 / Float(peak)

        return RGBHistogramData(
            r: rBins.map { min(1.0, Float($0) * invPeak) },
            g: gBins.map { min(1.0, Float($0) * invPeak) },
            b: bBins.map { min(1.0, Float($0) * invPeak) }
        )
    }
}

/// Lightweight translucent 64-bin RGB histogram overlay for the canvas top-left.
struct HistogramOverlay: View {
    let image: UIImage?
    let sampleKey: String
    @State private var data: RGBHistogramData?

    var body: some View {
        ZStack {
            if let data {
                Canvas { context, size in
                    let w = size.width
                    let h = size.height

                    // Quarter gridlines
                    var grid = Path()
                    for frac in [0.25, 0.5, 0.75] {
                        let x = w * frac
                        grid.move(to: CGPoint(x: x, y: 2))
                        grid.addLine(to: CGPoint(x: x, y: h - 2))
                    }
                    context.stroke(grid, with: .color(.white.opacity(0.12)), lineWidth: 0.5)

                    context.blendMode = .plusLighter
                    drawChannel(data.r, color: Color(red: 1.0, green: 0.28, blue: 0.28), in: &context, size: size)
                    drawChannel(data.g, color: Color(red: 0.25, green: 0.92, blue: 0.42), in: &context, size: size)
                    drawChannel(data.b, color: Color(red: 0.30, green: 0.58, blue: 1.0), in: &context, size: size)
                }
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(width: 120, height: 50)
        .glass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
        .allowsHitTesting(false)
        .task(id: sampleKey) {
            guard let img = image else { data = nil; return }
            let computed = await Task.detached(priority: .utility) {
                RGBHistogramData.compute(from: img)
            }.value
            if !Task.isCancelled {
                data = computed
            }
        }
    }

    private func drawChannel(_ values: [Float], color: Color, in context: inout GraphicsContext, size: CGSize) {
        guard values.count > 1 else { return }
        let w = size.width
        let h = size.height
        let stepX = w / CGFloat(values.count - 1)

        var fillPath = Path()
        var strokePath = Path()
        fillPath.move(to: CGPoint(x: 0, y: h))

        for i in values.indices {
            let x = CGFloat(i) * stepX
            let y = h - CGFloat(values[i]) * (h - 2)
            let pt = CGPoint(x: x, y: y)
            fillPath.addLine(to: pt)
            if i == 0 { strokePath.move(to: pt) } else { strokePath.addLine(to: pt) }
        }
        fillPath.addLine(to: CGPoint(x: w, y: h))
        fillPath.closeSubpath()

        context.fill(fillPath, with: .color(color.opacity(0.48)))
        context.stroke(strokePath, with: .color(color.opacity(0.85)), lineWidth: 0.9)
    }
}
