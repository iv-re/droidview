import CoreGraphics
import Foundation
import IOSurface
import GRPC
import NIOCore
import NIOHPACK
import NIOPosix
import SwiftProtobuf


/// One decoded frame of the emulator's main display.
struct Frame {
    /// BGRA pixels Core Animation can show directly (`CALayer.contents`).
    let surface: IOSurface
    /// How the device is turned; the emulator already rotated the pixels upright for us.
    let rotation: Android_Emulation_Control_Rotation.SkinRotation
}

/// Talks to the emulator's gRPC `EmulatorController` service: frames, input, buttons.
final class EmulatorClient {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    private let channel: GRPCChannel
    private let options: CallOptions
    private let service = "/android.emulation.control.EmulatorController/"

    // Calls and `stopped` are touched from the main thread, a background queue (close,
    // stream restarts) and NIO threads (stream ends), so `lock` guards them.
    private let lock = NSLock()
    private var frameCall: ServerStreamingCall<Android_Emulation_Control_ImageFormat, Android_Emulation_Control_Image>?
    private var inputCall: ClientStreamingCall<Android_Emulation_Control_InputEvent, Google_Protobuf_Empty>?
    private var clipCall: ServerStreamingCall<Google_Protobuf_Empty, Android_Emulation_Control_ClipData>?
    private var inputGeneration = 0
    private var stopped = false

    private var shm: SharedFrameBuffer?
    private let surfaces = FrameSurfaces()

    private var isStopped: Bool { lock.withLock { stopped } }

    init(port: Int, token: String?) throws {
        channel = try GRPCChannelPool.with(
            target: .host("localhost", port: port),
            transportSecurity: .plaintext,
            eventLoopGroup: group
        ) { cfg in
            cfg.maximumReceiveMessageLength = 128 << 20
            cfg.connectionBackoff = ConnectionBackoff(initialBackoff: 0.2, maximumBackoff: 1, multiplier: 1.5)
        }
        var headers = HPACKHeaders()
        if let token { headers.add(name: "authorization", value: "Bearer \(token)") }
        options = CallOptions(customMetadata: headers)
    }

    /// Never blocks: the last reference may go away on a NIO thread, where `wait()` traps.
    deinit {
        guard stopCalls() else { return }
        _ = channel.close()
        group.shutdownGracefully { _ in }
    }

    /// Ends every stream and shuts the connection down. Blocking, so not on a NIO thread;
    /// calling it again does nothing.
    func close() {
        guard stopCalls() else { return }
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
        shm = nil   // no frame callback can run any more: unmap and delete the file now
    }

    /// Cancels the streams; false if that already happened.
    private func stopCalls() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return false }
        stopped = true
        frameCall?.cancel(promise: nil)
        clipCall?.cancel(promise: nil)
        inputCall?.sendEnd(promise: nil)
        frameCall = nil; clipCall = nil; inputCall = nil
        return true
    }

    // MARK: - Unary helpers

    private func unary<Req: SwiftProtobuf.Message, Res: SwiftProtobuf.Message>(_ method: String, _ req: Req) -> EventLoopFuture<Res> {
        let call: UnaryCall<Req, Res> = channel.makeUnaryCall(path: service + method, request: req, callOptions: options)
        return call.response
    }

    /// Resolves once the emulator answers gRPC at all (it opens the port before Android boots).
    func waitUntilReachable(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && !isStopped {
            let f: EventLoopFuture<Android_Emulation_Control_EmulatorStatus> = unary("getStatus", Google_Protobuf_Empty())
            if (try? f.wait()) != nil { return true }
            usleep(300_000)
        }
        return false
    }

    // MARK: - Frames

    /// Streams the main display. Frames arrive on a NIO thread; `onFrame` must hop to main itself.
    /// Pixels come through a shared memory file when the emulator supports it (no 10 MB gRPC
    /// message per frame), otherwise inline in the message.
    func startFrames(width: Int, height: Int, onFrame: @escaping (Frame) -> Void, onEnd: @escaping (Error?) -> Void) {
        guard !isStopped else { return }
        let useShm = !SDK.sharedMemoryFramesBroken && ProcessInfo.processInfo.environment["DROIDVIEW_NO_SHM"] == nil
        if useShm, shm == nil { shm = try? SharedFrameBuffer(bytes: width * height * 4) }

        var fmt = Android_Emulation_Control_ImageFormat()
        fmt.format = .rgba8888
        if useShm, let shm {
            fmt.transport.channel = .mmap
            fmt.transport.handle = "file://" + shm.path
        }

        let call: ServerStreamingCall<Android_Emulation_Control_ImageFormat, Android_Emulation_Control_Image> =
            channel.makeServerStreamingCall(path: service + "streamScreenshot", request: fmt, callOptions: callOptionsNoTimeout) { [weak self] msg in
                guard let self else { return }
                let w = Int(msg.format.width), h = Int(msg.format.height)
                guard w > 0, h > 0 else { return }  // display off / not ready yet
                let bytes = w * h * 4
                let surface: IOSurface?
                if !msg.image.isEmpty {
                    guard msg.image.count >= bytes else { return }
                    surface = msg.image.withUnsafeBytes {
                        self.surfaces.write(rgba: $0.baseAddress!, width: w, height: h, rowBytes: w * 4)
                    }
                } else if let shm = self.shm, bytes <= shm.size {
                    surface = self.surfaces.write(rgba: shm.base, width: w, height: h, rowBytes: w * 4)
                } else {
                    return
                }
                guard let surface else { return }
                onFrame(Frame(surface: surface, rotation: msg.format.rotation.rotation))
            }
        lock.withLock { if stopped { call.cancel(promise: nil) } else { frameCall = call } }
        call.status.whenComplete { [weak self] result in
            guard let self, !self.isStopped else { return }
            switch result {
            case .success(let st) where st.isOk: onEnd(nil)
            case .success(let st): onEnd(st)
            case .failure(let e): onEnd(e)
            }
        }
    }

    private var callOptionsNoTimeout: CallOptions {
        var o = options
        o.timeLimit = .none
        return o
    }

    // MARK: - Input

    private func send(_ ev: Android_Emulation_Control_InputEvent) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        if inputCall == nil {
            let c: ClientStreamingCall<Android_Emulation_Control_InputEvent, Google_Protobuf_Empty> =
                channel.makeClientStreamingCall(path: service + "streamInputEvent", callOptions: callOptionsNoTimeout)
            inputGeneration += 1
            let gen = inputGeneration
            c.status.whenComplete { [weak self] _ in
                // Stream died (emulator restarted, idle timeout...): open a fresh one on the next event.
                guard let self else { return }
                self.lock.withLock { if self.inputGeneration == gen { self.inputCall = nil } }
            }
            inputCall = c
        }
        inputCall?.sendMessage(ev, promise: nil)
    }

    /// Single-finger touch through the mouse channel: `down=false` lifts the finger.
    /// Coordinates are in the panel's natural (portrait) pixel frame.
    func mouse(x: Int, y: Int, down: Bool) {
        var m = Android_Emulation_Control_MouseEvent()
        m.x = Int32(x); m.y = Int32(y); m.buttons = down ? 1 : 0
        var ev = Android_Emulation_Control_InputEvent()
        ev.mouseEvent = m
        send(ev)
    }

    /// Multi-touch, used for pinch. Each point is (id, x, y); pressure 0 lifts that finger.
    func touches(_ pts: [(id: Int, x: Int, y: Int, down: Bool)]) {
        var t = Android_Emulation_Control_TouchEvent()
        t.touches = pts.map { p in
            var o = Android_Emulation_Control_Touch()
            o.identifier = Int32(p.id); o.x = Int32(p.x); o.y = Int32(p.y)
            o.pressure = p.down ? 0x400 : 0
            o.touchMajor = p.down ? 0x80 : 0
            return o
        }
        var ev = Android_Emulation_Control_InputEvent()
        ev.touchEvent = t
        send(ev)
    }

    /// Android system keys by their DOM name: GoBack, GoHome, AppSwitch, Power,
    /// AudioVolumeUp, AudioVolumeDown.
    func key(named name: String) {
        var k = Android_Emulation_Control_KeyboardEvent()
        k.eventType = .keypress
        k.key = name
        var ev = Android_Emulation_Control_InputEvent()
        ev.keyEvent = k
        send(ev)
    }

    /// A physical key by its Linux evdev code.
    func key(evdev code: Int, down: Bool) {
        var k = Android_Emulation_Control_KeyboardEvent()
        k.codeType = .evdev
        k.eventType = down ? .keydown : .keyup
        k.keyCode = Int32(code)
        var ev = Android_Emulation_Control_InputEvent()
        ev.keyEvent = k
        send(ev)
    }

    // MARK: - Device controls

    /// Turns the virtual device around the screen normal; Android rotates its UI if auto-rotate is on.
    func setRotation(degrees: Double) {
        var v = Android_Emulation_Control_PhysicalModelValue()
        v.target = .rotation
        v.value.data = [0, 0, Float(degrees)]
        let _: EventLoopFuture<Google_Protobuf_Empty> = unary("setPhysicalModel", v)
    }

    // MARK: - Extended controls

    func battery() -> EventLoopFuture<Android_Emulation_Control_BatteryState> {
        unary("getBattery", Google_Protobuf_Empty())
    }

    func setBattery(_ b: Android_Emulation_Control_BatteryState) {
        let _: EventLoopFuture<Google_Protobuf_Empty> = unary("setBattery", b)
    }

    func phone(_ op: Android_Emulation_Control_PhoneCall.Operation, number: String)
        -> EventLoopFuture<Android_Emulation_Control_PhoneResponse.Response> {
        var c = Android_Emulation_Control_PhoneCall()
        c.operation = op
        c.number = number
        let f: EventLoopFuture<Android_Emulation_Control_PhoneResponse> = unary("sendPhone", c)
        return f.map(\.response)
    }

    func sms(from number: String, text: String) -> EventLoopFuture<Android_Emulation_Control_PhoneResponse.Response> {
        var m = Android_Emulation_Control_SmsMessage()
        m.srcAddress = number
        m.text = text
        let f: EventLoopFuture<Android_Emulation_Control_PhoneResponse> = unary("sendSms", m)
        return f.map(\.response)
    }

    /// Puts finger `id` (1…10, as enrolled in Android) on the sensor, or lifts it.
    func fingerprint(id: Int, touching: Bool) {
        var f = Android_Emulation_Control_Fingerprint()
        f.isTouching = touching
        f.touchID = Int32(id)
        let _: EventLoopFuture<Google_Protobuf_Empty> = unary("sendFingerprint", f)
    }

    /// Environment sensors (temperature, light…): one value, three for the magnetic field.
    func physical(_ type: Android_Emulation_Control_PhysicalModelValue.PhysicalType) -> EventLoopFuture<[Float]> {
        var v = Android_Emulation_Control_PhysicalModelValue()
        v.target = type
        let f: EventLoopFuture<Android_Emulation_Control_PhysicalModelValue> = unary("getPhysicalModel", v)
        return f.map(\.value.data)
    }

    func setPhysical(_ type: Android_Emulation_Control_PhysicalModelValue.PhysicalType, _ values: [Float]) {
        var v = Android_Emulation_Control_PhysicalModelValue()
        v.target = type
        v.value.data = values
        let _: EventLoopFuture<Google_Protobuf_Empty> = unary("setPhysicalModel", v)
    }

    func screenshotPNG() -> EventLoopFuture<Data> {
        var fmt = Android_Emulation_Control_ImageFormat()
        fmt.format = .png
        let f: EventLoopFuture<Android_Emulation_Control_Image> = unary("getScreenshot", fmt)
        return f.map { $0.image }
    }

    // MARK: - Clipboard

    func setClipboard(_ text: String) {
        var c = Android_Emulation_Control_ClipData()
        c.text = text
        let _: EventLoopFuture<Google_Protobuf_Empty> = unary("setClipboard", c)
    }

    func streamClipboard(_ onText: @escaping (String) -> Void) {
        guard !isStopped else { return }
        let call: ServerStreamingCall<Google_Protobuf_Empty, Android_Emulation_Control_ClipData> =
            channel.makeServerStreamingCall(path: service + "streamClipboard", request: Google_Protobuf_Empty(), callOptions: callOptionsNoTimeout) { c in
                onText(c.text)
            }
        lock.withLock { if stopped { call.cancel(promise: nil) } else { clipCall = call } }
    }
}

/// A file the emulator maps and writes raw RGBA frames into.
final class SharedFrameBuffer {
    let path: String
    let size: Int
    let base: UnsafeMutableRawPointer
    private let fd: Int32

    init(bytes: Int) throws {
        _ = Self.sweepStale
        // Rounded up so a rotated frame (same pixel count) or a slightly larger mode still fits.
        size = (bytes + 0xFFFF) & ~0xFFFF
        // One file per client: every device window has its own emulator writing into it.
        path = FileManager.default.temporaryDirectory.appendingPathComponent("droidview-\(getpid())-\(UUID().uuidString).rgba").path
        fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0, ftruncate(fd, off_t(size)) == 0,
              let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), p != MAP_FAILED else {
            throw POSIXError(.ENOMEM)
        }
        base = p
    }

    deinit {
        munmap(base, size)
        close(fd)
        unlink(path)
    }

    /// Deletes buffers left by DroidView processes that are gone (crash, kill, `exit`);
    /// each is as large as a frame. Runs once, before the first buffer is made.
    private static let sweepStale: Void = {
        let dir = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix("droidview-") && f.pathExtension == "rgba" {
            let pidText = f.deletingPathExtension().lastPathComponent.dropFirst("droidview-".count).prefix { $0.isNumber }
            guard let pid = Int32(pidText), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: f)
        }
    }()
}
