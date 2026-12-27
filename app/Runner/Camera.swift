import AVFoundation
import CoreImage
import ImageIO
import UIKit

/// The phone's back camera for the agent: one picture at a time, with this app in front for a moment. iOS stops the camera
/// behind other apps. The pictures go to the model, and are not saved.
@MainActor final class Camera {
    static let shared = Camera()

    private let feed = Feed()
    private weak var window: UIWindow?
    /// Shows its picture over the chat, so the owner sees what it looks at. See card.
    func attach(to w: UIWindow) { window = w }

    /// One sharp picture of what the camera sees, upright. Then the camera is off and the app from before in front again.
    func photo() async throws -> Data {
        let began = Date()
        let before = Hand.selfInFront ? nil : try await Agent.phone { Hand.bundle(try Hand.read().pid) }, away = !Hand.selfInFront
        if away { try await Agent.phone { try Hand.open(Hand.me) } }
        let result: Result<Data, Error>
        do { result = .success(try await take()) } catch { result = .failure(error) }
        let taken = Date()
        if away { try await Agent.phone { if let before, before != Hand.home { try Hand.open(before) } else { Hand.goHome() } } }
        let jpeg = try result.get()
        Agent.record("camera: a picture of \(jpeg.count / 1024) KB after \(Int(taken.timeIntervalSince(began) * 1000)) ms, back after \(Int(-began.timeIntervalSinceNow * 1000)) ms")
        return jpeg
    }

    /// A small view of the camera over the chat, in the shape of the picture.
    private func card(in window: UIWindow) -> UIView {
        let height = (window.bounds.height * 0.5).rounded(), size = CGSize(width: (height * 9 / 16).rounded(), height: height)
        let card = UIView(frame: CGRect(x: window.bounds.midX - size.width / 2, y: window.bounds.midY - size.height / 2, width: size.width, height: size.height))
        card.backgroundColor = .black
        card.layer.cornerRadius = 32; card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.isAccessibilityElement = true; card.accessibilityLabel = "Camera"
        let layer = AVCaptureVideoPreviewLayer(session: feed.session)
        layer.frame = card.bounds; layer.videoGravity = .resizeAspectFill
        card.layer.addSublayer(layer)
        // An edge in the colors of the disk while it listens.
        let edge = CAGradientLayer(), line = CAShapeLayer()
        edge.frame = card.bounds
        edge.colors = (0..<9).map { UIColor(Hue.at(Hue.disk, Double($0) / 8, warm: 1)).cgColor }
        edge.startPoint = CGPoint(x: Hue.from.x, y: Hue.from.y); edge.endPoint = CGPoint(x: Hue.to.x, y: Hue.to.y)
        line.path = UIBezierPath(roundedRect: card.bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: 30.5).cgPath
        line.fillColor = nil; line.strokeColor = UIColor.black.cgColor; line.lineWidth = 3
        edge.mask = line
        card.layer.addSublayer(edge)
        card.alpha = 0; card.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        return card
    }

    private func take() async throws -> Data {
        guard let window else { throw PhoneError.failed("there is no camera in this app") }
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw PhoneError.failed("the owner hasn't allowed the camera for Airswipe, in the Settings app") }
        guard await feed.prepare() else { throw PhoneError.failed("there is no camera") }
        let card = self.card(in: window)
        window.addSubview(card)
        UIView.animate(withDuration: 0.18, delay: 0, options: .curveEaseOut) { card.alpha = 1; card.transform = .identity }
        defer {
            // Off right away, but nobody has to wait for it.
            UIView.animate(withDuration: 0.15) { card.alpha = 0 } completion: { _ in card.removeFromSuperview() }
            Task { await feed.turn(on: false); feed.forget(); Agent.record("camera: off") }
        }
        await feed.turn(on: true)
        // The first pictures are dark and blurred.
        let ready = Date(), device = Feed.device
        while feed.frames(since: ready) < 12 || -ready.timeIntervalSinceNow < 1.5 && device.map({ $0.isAdjustingFocus || $0.isAdjustingExposure }) ?? false {
            guard -ready.timeIntervalSinceNow < 4 else { throw PhoneError.failed("the camera gave no picture") }
            try await Task.sleep(for: .milliseconds(30))
        }
        guard let jpeg = feed.jpeg() else { throw PhoneError.failed("the camera gave no picture") }
        return jpeg
    }

    private final class Feed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        static let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "camera"), frames = DispatchQueue(label: "camera.frames"), lock = NSLock()
        private var newest: CVPixelBuffer?, times: [Date] = []

        /// Sets it up once, without turning it on.
        func prepare() async -> Bool {
            await withCheckedContinuation { c in
                queue.async { [self] in
                    guard session.inputs.isEmpty else { return c.resume(returning: true) }
                    let output = AVCaptureVideoDataOutput()
                    guard let d = Self.device, let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input), session.canAddOutput(output) else { return c.resume(returning: false) }
                    session.beginConfiguration()
                    // Voice has its own.
                    session.automaticallyConfiguresApplicationAudioSession = false
                    session.addInput(input)
                    output.alwaysDiscardsLateVideoFrames = true
                    output.setSampleBufferDelegate(self, queue: frames)
                    session.addOutput(output)
                    if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
                    session.commitConfiguration()
                    c.resume(returning: true)
                }
            }
        }

        /// Both take a moment, so not on the main thread.
        func turn(on: Bool) async {
            await withCheckedContinuation { c in
                queue.async { [self] in
                    on ? session.startRunning() : session.stopRunning()
                    c.resume()
                }
            }
        }

        func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) {
            guard let p = CMSampleBufferGetImageBuffer(b) else { return }
            lock.lock(); newest = p; times = times.suffix(40) + [Date()]; lock.unlock()
        }

        func frames(since d: Date) -> Int { lock.lock(); defer { lock.unlock() }; return times.filter { $0 > d }.count }
        func forget() { lock.lock(); newest = nil; times = []; lock.unlock() }

        /// The newest picture, upright, at most 1280 pixels long.
        func jpeg() -> Data? {
            lock.lock(); let p = newest; lock.unlock()
            guard let p else { return nil }
            let i = CIImage(cvPixelBuffer: p).oriented(.right), k = min(1, 1280 / max(i.extent.width, i.extent.height))
            return CIContext().jpegRepresentation(of: i.transformed(by: CGAffineTransform(scaleX: k, y: k)), colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                  options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
        }
    }
}
