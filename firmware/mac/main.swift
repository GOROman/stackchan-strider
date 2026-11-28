import AppKit
import CoreBluetooth

private let serviceID = CBUUID(string: "48a23901-7920-49ee-889b-93d7dd615b02")
private let commandID = CBUUID(string: "48a23902-7920-49ee-889b-93d7dd615b02")
private let stateID = CBUUID(string: "48a23903-7920-49ee-889b-93d7dd615b02")
private let cyan = NSColor(srgbRed: 0.19, green: 0.89, blue: 0.95, alpha: 1)
private let yellow = NSColor(srgbRed: 1, green: 0.89, blue: 0.36, alpha: 1)

final class Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var onStatus: (String) -> Void = { _ in }
    var onReady: (Int, UInt8, Int, Bool) -> Void = { _, _, _, _ in }
    var onClosed: () -> Void = {}
    private lazy var manager = CBCentralManager(delegate: self, queue: .main)
    private var peripheral: CBPeripheral?
    private var writer: CBCharacteristic?
    private var verified = false
    private var waiting = false
    private var pending: Data?
    private var timeout: Timer?

    func start() {
        _ = manager
    }

    func toggle() {
        if manager.isScanning || peripheral != nil {
            close("切断しました")
        } else if manager.state == .poweredOn {
            onStatus("Strider を検索中…")
            manager.scanForPeripherals(withServices: [serviceID])
            timeout = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                self?.close("Strider が見つかりません")
            }
        } else {
            centralManagerDidUpdateState(manager)
        }
    }

    func send(direction: Int, speed: Int, pitch: Int, flags: UInt8) {
        guard verified else { return }
        pending = Data([UInt8(direction), UInt8(speed), UInt8(pitch), flags])
        flush()
    }

    private func flush() {
        guard let peripheral, let writer, let data = pending, !waiting else { return }
        pending = nil
        waiting = true
        peripheral.writeValue(data, for: writer, type: .withResponse)
    }

    private func close(_ status: String) {
        timeout?.invalidate()
        timeout = nil
        manager.stopScan()
        let previous = peripheral
        peripheral = nil
        writer = nil
        pending = nil
        verified = false
        waiting = false
        if let previous { manager.cancelPeripheralConnection(previous) }
        onClosed()
        onStatus(status)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: onStatus("未接続")
        case .unauthorized: close("macOS 設定で Bluetooth を許可してください")
        case .poweredOff: close("Bluetooth をオンにしてください")
        case .unsupported: close("この Mac は Bluetooth LE に対応していません")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard peripheral == nil else { return }
        peripheral = device
        central.stopScan()
        onStatus("\(device.name ?? "Strider") に接続中…")
        central.connect(device)
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        guard peripheral === device else { return }
        device.delegate = self
        device.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        if peripheral === device { close(error?.localizedDescription ?? "接続できませんでした") }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        if peripheral === device { close("Bluetooth 接続が切れました") }
    }

    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === device else { return }
        guard let service = device.services?.first, error == nil else {
            close("Strider のサービスを読み取れません")
            return
        }
        device.discoverCharacteristics([commandID, stateID], for: service)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === device else { return }
        guard let characteristics = service.characteristics,
              let command = characteristics.first(where: { $0.uuid == commandID }),
              let state = characteristics.first(where: { $0.uuid == stateID }), error == nil else {
            close("Strider の操作チャンネルを開けません")
            return
        }
        writer = command
        device.readValue(for: state)
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic.uuid == stateID, !verified else { return }
        guard let state = characteristic.value, state.count >= 6, error == nil else {
            close("Strider の状態を取得できません")
            return
        }
        timeout?.invalidate()
        timeout = nil
        verified = true
        onStatus("\(device.name ?? "Strider") に接続")
        let maxDrive = state.count >= 7 ? min(100, max(10, Int(state[6]))) : 60
        onReady(min(Int(state[2]), 60), state[3] & 3, maxDrive, state.count >= 8 && state[7] >= 4)
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic.uuid == commandID else { return }
        waiting = false
        if let error { close(error.localizedDescription) } else { flush() }
    }
}

final class ControlPad: NSView {
    var onDrive: (NSPoint) -> Void = { _ in }
    var enabled = false { didSet { if !enabled { stop(animated: false) }; needsDisplay = true } }
    private var stick = NSPoint.zero
    private var returnTimer: Timer?
    private var driveTouch: NSTouch?
    private var mouseDrag = false
    private var origin = NSPoint.zero
    private var radius: CGFloat { max(1, min(bounds.width, bounds.height) / 2 - 30) }
    private var center: NSPoint { NSPoint(x: bounds.midX, y: bounds.midY) }
    private let knobRadius: CGFloat = 23
    private var travel: CGFloat { max(1, radius - knobRadius) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.indirect]
    }

    required init?(coder: NSCoder) { nil }

    func stop(animated: Bool = true) {
        driveTouch = nil
        mouseDrag = false
        neutral(animated: animated)
    }

    private func neutral(animated: Bool = true) {
        returnTimer?.invalidate()
        returnTimer = nil
        onDrive(.zero)
        if !animated || stick == .zero {
            stick = .zero
            needsDisplay = true
            return
        }
        let from = stick
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let remaining = max(0, 1 - (ProcessInfo.processInfo.systemUptime - started) / 0.32)
            let scale = CGFloat(remaining * remaining)
            self.stick = NSPoint(x: from.x * scale, y: from.y * scale)
            self.needsDisplay = true
            if remaining == 0 {
                timer.invalidate()
                self.returnTimer = nil
            }
        }
        returnTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let base = NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        NSColor(white: 0.12, alpha: 1).setFill()
        let rim = NSBezierPath(ovalIn: base)
        rim.fill()
        NSColor(white: 0.30, alpha: 1).setStroke()
        rim.lineWidth = 2
        rim.stroke()

        let axis = NSBezierPath()
        axis.move(to: NSPoint(x: center.x - travel, y: center.y))
        axis.line(to: NSPoint(x: center.x + travel, y: center.y))
        axis.move(to: NSPoint(x: center.x, y: center.y - travel))
        axis.line(to: NSPoint(x: center.x, y: center.y + travel))
        axis.stroke()

        let knob = NSRect(x: center.x + stick.x * travel - knobRadius,
                          y: center.y + stick.y * travel - knobRadius,
                          width: knobRadius * 2, height: knobRadius * 2)
        (enabled ? cyan : .darkGray).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }

    private func updateStick(x: CGFloat, y: CGFloat) {
        returnTimer?.invalidate()
        returnTimer = nil
        let scale = max(1, hypot(x, y))
        stick = NSPoint(x: x / scale, y: y / scale)
        onDrive(stick)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard enabled, driveTouch == nil, hypot(point.x - center.x, point.y - center.y) <= radius else { return }
        mouseDrag = true
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard mouseDrag else { return }
        let point = convert(event.locationInWindow, from: nil)
        updateStick(x: (point.x - center.x) / travel, y: (point.y - center.y) / travel)
    }

    override func mouseUp(with event: NSEvent) {
        if mouseDrag { mouseDrag = false; neutral() }
    }

    override func touchesBegan(with event: NSEvent) {
        guard enabled, !mouseDrag, window?.isKeyWindow == true else { return }
        guard driveTouch == nil, let touch = event.touches(matching: .began, in: self).first else { return }
        driveTouch = touch
        origin = touch.normalizedPosition
        updateStick(x: 0, y: 0)
    }

    override func touchesMoved(with event: NSEvent) {
        guard let driveTouch,
              let touch = event.touches(matching: .moved, in: self).first(where: {
                  driveTouch.identity.isEqual($0.identity)
              }) else { return }
        let point = touch.normalizedPosition
        let x = point.x - origin.x
        let y = point.y - origin.y
        let horizontal = max(0.10, (x >= 0 ? 1 - origin.x : origin.x) * 0.75)
        let vertical = max(0.10, (y >= 0 ? 1 - origin.y : origin.y) * 0.75)
        updateStick(x: x / horizontal, y: y / vertical)
    }

    override func touchesEnded(with event: NSEvent) {
        for touch in event.touches(matching: .ended, in: self) {
            if driveTouch?.identity.isEqual(touch.identity) == true { driveTouch = nil; neutral() }
        }
    }

    override func touchesCancelled(with event: NSEvent) { stop() }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let link = Link()
    private let pad = ControlPad(frame: .zero)
    private let status = NSTextField(labelWithString: "未接続")
    private let motion = NSTextField(labelWithString: "停止")
    private let pitchLabel = NSTextField(labelWithString: "顔の上下角度 30°")
    private let pitch = NSSlider(value: 30, minValue: 0, maxValue: 60, target: nil, action: nil)
    private let connect = NSButton(title: "Bluetooth で接続", target: nil, action: nil)
    private let center = NSButton(title: "センタリング", target: nil, action: nil)
    private let halt = NSButton(title: "停止", target: nil, action: nil)
    private let animate = NSButton(checkboxWithTitle: "歩行に連動して顔を動かす", target: nil, action: nil)
    private let invert = NSButton(checkboxWithTitle: "ヨーの回転方向を反転", target: nil, action: nil)
    private var window: NSWindow!
    private var heartbeat: Timer?
    private var direction = 0
    private var speed = 35
    private var maxDrive = 60
    private var supportsPhaseSteering = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 530),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Stackchan Strider"
        window.minSize = NSSize(width: 555, height: 420)
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self

        let title = NSTextField(labelWithString: "Stackchan Strider")
        title.font = .boldSystemFont(ofSize: 27)
        title.textColor = cyan
        status.textColor = cyan
        motion.font = .monospacedDigitSystemFont(ofSize: 24, weight: .bold)
        motion.textColor = yellow
        let help = NSTextField(wrappingLabelWithString: "丸いスティックをドラッグ。上で前進、下で後進。左右で位相旋回を試し、離すと停止します。")
        help.maximumNumberOfLines = 0
        help.textColor = cyan

        let controls = NSStackView(views: [title, status, connect, motion, pitchLabel, pitch, animate, invert, halt, center, help])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 9
        let layout = NSStackView(views: [controls, pad])
        layout.orientation = .horizontal
        layout.alignment = .centerY
        layout.spacing = 16
        layout.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 12)
        window.contentView = layout
        pad.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pad.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            pad.heightAnchor.constraint(equalTo: layout.heightAnchor, constant: -24),
            controls.widthAnchor.constraint(equalToConstant: 300),
            pitch.widthAnchor.constraint(equalToConstant: 240),
            help.widthAnchor.constraint(equalTo: controls.widthAnchor)
        ])

        connect.target = self
        connect.action = #selector(toggleLink)
        center.target = self
        center.action = #selector(centerPosition)
        halt.target = self
        halt.action = #selector(stop)
        pitch.target = self
        pitch.action = #selector(pitchChanged)
        pitch.isContinuous = true
        for button in [animate, invert] {
            button.target = self
            button.action = #selector(send)
        }
        pad.onDrive = { [weak self] in self?.drive($0) }
        link.onStatus = { [weak self] in self?.status.stringValue = $0 }
        link.onClosed = { [weak self] in self?.setConnected(false) }
        link.onReady = { [weak self] angle, flags, maxDrive, supportsPhaseSteering in
            guard let self else { return }
            self.maxDrive = maxDrive
            self.supportsPhaseSteering = supportsPhaseSteering
            self.speed = min(self.speed, maxDrive)
            self.animate.state = flags & 2 != 0 ? .on : .off
            self.invert.state = flags & 1 != 0 ? .on : .off
            self.setConnected(true)
            self.setPitch(angle)
        }
        setConnected(false)
        link.start()
        heartbeat = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            if let self, self.direction != 0 { self.send() }
        }
        RunLoop.main.add(heartbeat!, forMode: .common)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setConnected(_ value: Bool) {
        pad.enabled = value
        connect.title = value ? "切断" : "Bluetooth で接続"
        for control in [pitch, animate, invert, center, halt] { control.isEnabled = value }
    }

    private func drive(_ stick: NSPoint) {
        let walking = abs(stick.y) >= abs(stick.x)
        let value = walking ? stick.y : stick.x
        if abs(value) < 0.035 {
            direction = 0
            motion.stringValue = "停止"
        } else if !walking && !supportsPhaseSteering {
            direction = 0
            motion.stringValue = "本体の更新が必要"
        } else {
            let limit = walking ? maxDrive : min(maxDrive, 80)
            speed = 9 + max(1, Int((abs(value) * CGFloat(limit - 9)).rounded()))
            direction = walking ? (value > 0 ? 1 : 2) : (value > 0 ? 4 : 3)
            let label = walking ? (value > 0 ? "前進" : "後進") : (value > 0 ? "右旋回試行" : "左旋回試行")
            motion.stringValue = "\(label) \(speed)%"
        }
        send()
    }

    private func setPitch(_ value: Int) {
        pitch.integerValue = value
        pitchLabel.stringValue = "顔の上下角度 \(value)°"
        send()
    }

    @objc private func send() {
        let flags: UInt8 = (invert.state == .on ? 1 : 0) | (animate.state == .on ? 2 : 0)
        link.send(direction: direction, speed: speed, pitch: pitch.integerValue, flags: flags)
    }

    @objc private func toggleLink() { link.toggle() }
    @objc private func pitchChanged() { setPitch(pitch.integerValue) }
    @objc private func stop() { pad.stop() }
    @objc private func centerPosition() { pitch.integerValue = 30; stop(); setPitch(30) }

    func applicationDidResignActive(_ notification: Notification) { stop() }
    func windowDidResignKey(_ notification: Notification) { stop() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { stop() }
}

let application = NSApplication.shared
let delegate = App()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
