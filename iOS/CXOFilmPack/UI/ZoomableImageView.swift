import SwiftUI
import UIKit

/// Pinch / pan / double-tap zoom. Press and hold anywhere reports `onHold(true)` until release (compare with original).
/// When unzoomed (`zoomScale <= 1.01`), a horizontal swipe calls `onSwipe(+1)` (next) or `onSwipe(-1)` (previous),
/// mutually exclusive with zoom-pan and long-press compare.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage?
    let token: Int
    let onHold: (Bool) -> Void
    var onSwipe: ((Int) -> Bool)? = nil
    var onSingleTapNormalized: ((CGPoint) -> Void)? = nil

    func makeUIView(context: Context) -> ZoomScrollView {
        let view = ZoomScrollView()
        view.onHold = onHold
        view.onSwipe = onSwipe
        view.onSingleTapNormalized = onSingleTapNormalized
        return view
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        view.onHold = onHold
        view.onSwipe = onSwipe
        view.onSingleTapNormalized = onSingleTapNormalized
        if view.token != token {
            view.token = token
            view.zoomScale = 1
            view.imageView.transform = .identity
        }
        if view.imageView.image !== image { view.imageView.image = image }
    }
}

final class ZoomScrollView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let imageView = UIImageView()
    var token = -1
    var onHold: ((Bool) -> Void)?
    var onSwipe: ((Int) -> Bool)?
    var onSingleTapNormalized: ((CGPoint) -> Void)?
    private var lastBounds = CGSize.zero
    private var holdGesture: UILongPressGestureRecognizer!
    private var swipePan: UIPanGestureRecognizer!
    private var singleTapGesture: UITapGestureRecognizer!

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 8
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        bouncesZoom = true
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.layer.minificationFilter = .trilinear
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        singleTap.delegate = self
        addGestureRecognizer(singleTap)
        singleTapGesture = singleTap

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
        hold.minimumPressDuration = 0.25
        hold.allowableMovement = 18
        hold.cancelsTouchesInView = false
        hold.delegate = self
        addGestureRecognizer(hold)
        holdGesture = hold

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = self
        addGestureRecognizer(pan)
        swipePan = pan
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBounds {
            lastBounds = bounds.size
            zoomScale = 1
            imageView.transform = .identity
            imageView.frame = bounds
            contentSize = bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === singleTapGesture {
            return onSingleTapNormalized != nil
        }
        if g === swipePan {
            guard onSwipe != nil, zoomScale <= 1.01 else { return false }
            if holdGesture.state == .began || holdGesture.state == .changed { return false }
            if let pinch = pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed { return false }
            let v = swipePan.velocity(in: self)
            return abs(v.x) > abs(v.y) * 1.2
        }
        if g === holdGesture {
            if swipePan.state == .began || swipePan.state == .changed { return false }
            return true
        }
        return super.gestureRecognizerShouldBegin(g)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if g === swipePan || other === swipePan { return false }
        return true
    }

    @objc private func handleSingleTap(_ g: UITapGestureRecognizer) {
        guard let handler = onSingleTapNormalized,
              let imgSize = imageView.image?.size,
              imgSize.width > 0, imgSize.height > 0,
              imageView.bounds.width > 0, imageView.bounds.height > 0 else { return }
        let pt = g.location(in: imageView)
        let fitted = Self.aspectFitRect(imageSize: imgSize, in: imageView.bounds)
        guard fitted.width > 0, fitted.height > 0, fitted.contains(pt) else { return }
        let nx = (pt.x - fitted.minX) / fitted.width
        let ny = (pt.y - fitted.minY) / fitted.height
        handler(CGPoint(x: min(1, max(0, nx)), y: min(1, max(0, ny))))
    }

    static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: bounds.midX - w * 0.5, y: bounds.midY - h * 0.5, width: w, height: h)
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        if zoomScale > 1.01 {
            setZoomScale(1, animated: true)
        } else {
            let point = g.location(in: imageView)
            let size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }

    @objc private func handleHold(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began: onHold?(true)
        case .ended, .cancelled, .failed: onHold?(false)
        default: break
        }
    }

    @objc private func handleSwipePan(_ g: UIPanGestureRecognizer) {
        guard zoomScale <= 1.01 else {
            imageView.transform = .identity
            return
        }
        let dx = g.translation(in: self).x
        switch g.state {
        case .changed:
            imageView.transform = CGAffineTransform(translationX: dx * 0.22, y: 0)
        case .ended:
            let vx = g.velocity(in: self).x
            if dx < -54 || vx < -380 {
                _ = onSwipe?(1)
            } else if dx > 54 || vx > 380 {
                _ = onSwipe?(-1)
            }
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
                self.imageView.transform = .identity
            }
        case .cancelled, .failed:
            UIView.animate(withDuration: 0.2) {
                self.imageView.transform = .identity
            }
        default:
            break
        }
    }
}
