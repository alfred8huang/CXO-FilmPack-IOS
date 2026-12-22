import SwiftUI
import UIKit

/// Interactive local split-comparison sheet for PurePhoto-SPAN / Real-ESRGAN super-resolution.
/// Samples a 384px patch around any tapped point on the photo and compares bicubic baseline vs AI SR.
struct SRCompareView: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var sampleCenter = CGPoint(x: 0.5, y: 0.5)
    @State private var previewScale: SuperResScale = .x2
    @State private var split: CGFloat = 0.5
    @State private var baseImage: UIImage?
    @State private var srImage: UIImage?
    @State private var regionFrac: CGSize?
    @State private var sampledModelName: String?
    @State private var isLoading = false
    @State private var loadProgress: Double = 0
    @State private var errorMessage: String?
    @State private var requestNonce = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                headerControls
                comparisonStage
                overviewStrip
                footerControls
            }
            .padding(14)
            .navigationTitle("AI 超分局部对比")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .glassSheetBackground()
        .onAppear {
            previewScale = model.look.superRes.scale == .off ? .x2 : model.look.superRes.scale
            runSample()
        }
        .onChange(of: previewScale) { _, newScale in
            if model.look.superRes.scale != .off {
                model.look.superRes.scale = newScale
            }
            runSample()
        }
    }

    private var headerControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
                Text(sampledModelName ?? model.activeSuperResModelName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08), in: Capsule())

            Spacer(minLength: 0)

            Picker("倍率", selection: $previewScale) {
                Text("2×").tag(SuperResScale.x2)
                Text("4×").tag(SuperResScale.x4)
            }
            .pickerStyle(.segmented)
            .frame(width: 116)
        }
    }

    private var comparisonStage: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                Color.black.opacity(0.35)

                if let baseImage, let srImage {
                    Image(uiImage: baseImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)

                    Image(uiImage: srImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: max(0, size.width * split))
                        }

                    // Split divider + circular handle
                    let dividerX = size.width * split
                    Rectangle()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 1.5, height: size.height)
                        .position(x: dividerX, y: size.height / 2)
                        .shadow(color: .black.opacity(0.5), radius: 2)

                    Circle()
                        .fill(Color.white)
                        .frame(width: 30, height: 30)
                        .overlay {
                            Image(systemName: "arrow.left.and.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Color.black)
                        }
                        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                        .position(x: dividerX, y: size.height / 2)

                    // Corner badges
                    VStack {
                        HStack {
                            Text("超分 \(previewScale.title)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.55), in: Capsule())
                            Spacer()
                            Text("原图")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.55), in: Capsule())
                        }
                        .padding(10)
                        Spacer()
                    }
                } else if let errorMessage {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                } else {
                    ProgressView()
                }

                if isLoading {
                    VStack(spacing: 8) {
                        ProgressView(value: loadProgress > 0 ? loadProgress : nil, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(Color.accentColor)
                            .frame(width: 160)
                        Text("正在计算局部超分…")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard size.width > 1 else { return }
                        split = min(0.98, max(0.02, value.location.x / size.width))
                    }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var overviewStrip: some View {
        if let thumb = model.result ?? model.original {
            let aspect = thumb.size.width / max(1, thumb.size.height)
            HStack(spacing: 12) {
                GeometryReader { geo in
                    let w = geo.size.width
                    let h = geo.size.height
                    ZStack {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: w, height: h)
                            .clipped()

                        if let frac = regionFrac {
                            let boxW = max(12, w * frac.width)
                            let boxH = max(12, h * frac.height)
                            let cx = min(w - boxW / 2, max(boxW / 2, w * sampleCenter.x))
                            let cy = min(h - boxH / 2, max(boxH / 2, h * sampleCenter.y))
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .stroke(Color.accentColor, lineWidth: 1.5)
                                .frame(width: boxW, height: boxH)
                                .position(x: cx, y: cy)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                let nx = min(1, max(0, value.location.x / max(1, w)))
                                let ny = min(1, max(0, value.location.y / max(1, h)))
                                sampleCenter = CGPoint(x: nx, y: ny)
                                runSample()
                            }
                    )
                }
                .frame(width: min(120, max(68, 68 * aspect)), height: 68)

                VStack(alignment: .leading, spacing: 4) {
                    Text("轻点缩略图切换采样区域")
                        .font(.caption.weight(.medium))
                    Text("左右拖动上方分割线对比细节还原；完整超分将在导出时以 16-bit Display P3 管线执行。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var footerControls: some View {
        VStack(spacing: 6) {
            ParamSlider(
                title: "AI 细节融合",
                value: Binding(
                    get: { Double(model.look.superRes.detail) },
                    set: { model.look.superRes.detail = Float($0) }
                ),
                range: 0...1,
                step: 0.01,
                defaultValue: 0.75,
                format: { "\(Int(($0 * 100).rounded()))%" }
            )
            .onChange(of: model.look.superRes.detail) { _, _ in
                // Keep detail slider interactive; re-sample on explicit refresh button or release.
            }

            HStack {
                if model.look.superRes.scale != previewScale {
                    Button {
                        model.look.superRes.scale = previewScale
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Label("应用 \(previewScale.title) 到当前照片", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                Spacer()
                Button {
                    runSample()
                } label: {
                    Label("重新采样", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading)
            }
        }
    }

    private func runSample() {
        requestNonce += 1
        let myNonce = requestNonce
        isLoading = true
        loadProgress = 0
        errorMessage = nil
        let targetScale = previewScale
        model.srSample(
            center: sampleCenter,
            scale: targetScale,
            progress: { p in
                guard requestNonce == myNonce else { return }
                loadProgress = p
            },
            completion: { base, sr, frac, modelName, error in
                guard requestNonce == myNonce else { return }
                isLoading = false
                if let error {
                    errorMessage = error
                } else {
                    baseImage = base
                    srImage = sr
                    regionFrac = frac
                    sampledModelName = modelName
                }
            }
        )
    }
}
