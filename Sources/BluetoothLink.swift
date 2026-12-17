import AppKit
import CoreBluetooth
import Foundation
import IOBluetooth
import OSLog
import Security

final class BluetoothLink: NSObject {
    let host: Bool
    let windows: Bool
    private let windowsInvitation: WindowsInvitation?
    private var transportName: String { windows ? "RFCOMM" : "L2CAP" }
    let invitation: Invitation
    var onStatus: ((String) -> Void)?
    var onReady: ((Bool) -> Void)?
    var onPacket: ((Packet) -> Void)?
    var onWindowsPort: ((UInt8?) -> Void)?
    var onCaptionsReady: ((Bool) -> Void)?
    private(set) var supportsScreenUpdates = false

    private struct Streams {
        let channel: CBL2CAPChannel
        let input: InputStream
        let output: OutputStream
    }

    private let logger = Logger(subsystem: "local.macbridge.app", category: "Bluetooth")

    private enum GuestStep {
        case idle, scanning, connecting, services, characteristics, readingPSM, openingStream, transferring, cancelling
    }

    private enum HostStep {
        case idle, publishing, adding, advertising, available
    }

    private let serviceID: CBUUID
    private let psmID = CBUUID(string: "4C2DAD25-42DB-4766-AF30-253A865FBB32")

    private var central: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var peer: CBPeripheral?
    private var guestStep = GuestStep.idle
    private var hostStep = HostStep.idle
    private var psm: CBL2CAPPSM?
    private var streams: Streams?
    private var classicChannel: IOBluetoothRFCOMMChannel?
    private var openingClassicChannel: IOBluetoothRFCOMMChannel?
    private var classicOpenDeadline: TimeInterval?
    private var classicService: IOBluetoothSDPServiceRecord?
    private var classicNotification: IOBluetoothUserNotification?
    private var classicWrite: NSData?
    private var transportOpen: Bool { streams != nil || classicChannel != nil }

    private var timer: Timer?
    private var powerObservers: [NSObjectProtocol] = []
    private var running = false
    private var sleeping = false
    private var recovery = BluetoothRecovery()
    private var heartbeat: BluetoothHeartbeat?
    private var radioDeadline: TimeInterval?
    private var attemptDeadline: TimeInterval?
    private var retryAt: TimeInterval = 0

    private var authenticated = false
    private var nonce = Data()
    private var remoteNonce: Data?
    private var decoder = PacketDecoder()
    private var controlQueue: [Packet] = []
    private var mediaQueue: [Packet] = []
    private var pendingCaption: Packet?
    private var captionsReady = false
    private var classicWasOff = false
    private var sendCipher: PacketCipher?
    private var receiveCipher: PacketCipher?
    private var writing: Data?
    private var writeOffset = 0

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(host: Bool, invitation: Invitation, windows: Bool = false, windowsInvitation: WindowsInvitation? = nil) {
        self.windows = windows || windowsInvitation != nil
        self.windowsInvitation = windowsInvitation
        self.host = host
        self.invitation = invitation
        serviceID = CBUUID(string: invitation.serviceID)
    }

    func start() {
        guard !running else { return }
        running = true
        let notifications = NSWorkspace.shared.notificationCenter
        powerObservers = [
            notifications.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.sleep()
            },
            notifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.wake()
            }
        ]
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        startRadio()
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
        let notifications = NSWorkspace.shared.notificationCenter
        for observer in powerObservers { notifications.removeObserver(observer) }
        powerObservers.removeAll()
        releaseRadio()
    }

    func send(_ packet: Packet) {
        guard authenticated else { return }
        enqueue(packet)
    }

    func sendMedia(_ packet: Packet) {
        guard authenticated else { return }
        guard mediaQueue.count < ScreenTransfer.mediaWindow else {
            fail("очередь демонстрации заполнена")
            return
        }
        mediaQueue.append(packet)
        flush()
    }

    func discardQueuedMedia() {
        mediaQueue.removeAll()
    }

    func sendCaption(_ text: String) {
        guard authenticated, captionsReady else { return }
        pendingCaption = CaptionWire.encode(text)
        flush()
    }

    private func enqueue(_ packet: Packet) {
        guard controlQueue.count < 64 else {
            fail("очередь данных заполнена")
            return
        }
        controlQueue.append(packet)
        flush()
    }

    private func tick() {
        guard running, !sleeping else { return }
        if let radioDeadline, now >= radioDeadline {
            onStatus?("Повторный запуск Bluetooth…")
            startRadio()
            return
        }
        if windows {
            if IOBluetoothHostController.default()?.powerState != kBluetoothHCIPowerStateON {
                if !classicWasOff {
                    classicWasOff = true
                    releaseRadio()
                    onStatus?("Включите Bluetooth в настройках macOS")
                }
                return
            }
            if classicWasOff {
                classicWasOff = false
                retryAt = now
                recovery.connected()
            }
        }
        if transportOpen {
            drainInput()
            guard transportOpen else { return }
            switch heartbeat?.check(at: now, authenticated: authenticated) {
            case .reconnect:
                fail(windows ? "Windows не отвечает" : "второй Mac не отвечает")
            case .ping:
                enqueue(Packet(.ping))
            default:
                flush()
            }
        } else if windows {
            if let windowsInvitation {
                if let classicOpenDeadline, now >= classicOpenDeadline {
                    fail("Windows не ответила на подключение")
                } else if openingClassicChannel == nil, now >= retryAt {
                    connectClassic(windowsInvitation)
                }
            } else if classicService == nil, now >= retryAt {
                startClassic()
            }
        } else if host {
            tickHost()
        } else {
            tickGuest()
        }
    }

    private func sleep() {
        guard running, !sleeping else { return }
        sleeping = true
        releaseRadio()
        onStatus?("Mac засыпает · сеанс сохранён")
    }

    private func wake() {
        guard running else { return }
        sleeping = false
        onStatus?("Восстановление Bluetooth после сна…")
        startRadio()
    }

    private func startRadio() {
        releaseRadio()
        if windows {
            retryAt = 0
            tick()
            return
        }
        radioDeadline = now + 12
        if host {
            peripheralManager = CBPeripheralManager(delegate: self, queue: .main)
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    private func releaseRadio() {
        closeTransport()
        classicNotification?.unregister()
        classicNotification = nil
        _ = classicService?.remove()
        classicService = nil
        if windows { onWindowsPort?(nil) }
        central?.delegate = nil
        peer?.delegate = nil
        if let central, central.state == .poweredOn {
            central.stopScan()
            if let peer, peer.state == .connected || peer.state == .connecting {
                central.cancelPeripheralConnection(peer)
            }
        }
        central = nil
        resetGuest()

        peripheralManager?.delegate = nil
        if let manager = peripheralManager, manager.state == .poweredOn {
            manager.stopAdvertising()
            manager.removeAllServices()
            if let psm { manager.unpublishL2CAPChannel(psm) }
        }
        peripheralManager = nil
        resetHost()
        radioDeadline = nil
    }

    private func updateRadioStatus(_ state: CBManagerState) {
        radioDeadline = nil
        switch state {
        case .poweredOff: onStatus?("Включите Bluetooth в настройках macOS")
        case .unauthorized: onStatus?("Разрешите Power Bridge доступ к Bluetooth в настройках macOS")
        case .unsupported: onStatus?("Bluetooth LE недоступен на этом Mac")
        case .unknown, .resetting:
            radioDeadline = now + 12
            onStatus?("Ожидание Bluetooth…")
        case .poweredOn: break
        @unknown default: onStatus?("Ожидание Bluetooth…")
        }
    }

    private func attach(_ channel: CBL2CAPChannel) {
        guard running, !sleeping, streams == nil else {
            channel.inputStream?.close()
            channel.outputStream?.close()
            return
        }
        guard let input = channel.inputStream, let output = channel.outputStream else {
            channel.inputStream?.close()
            channel.outputStream?.close()
            fail("система не открыла потоки L2CAP")
            return
        }

        guard prepareHandshake() else {
            input.close()
            output.close()
            return
        }

        streams = Streams(channel: channel, input: input, output: output)
        if !host {
            attemptDeadline = nil
            guestStep = .transferring
        }
        for stream: Stream in [input, output] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .default)
            stream.open()
        }
        logger.notice("L2CAP streams attached (host: \(self.host, privacy: .public))")
        onStatus?("L2CAP · проверка кода подключения…")
        // The receiver waits for the host, so it cannot send before the listener opens its streams.
        if host { enqueue(Packet(.hello, nonce)) }
    }

    private func prepareHandshake() -> Bool {
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard result == errSecSuccess else {
            fail("не удалось создать ключ сеанса")
            return false
        }
        nonce = Data(bytes)
        heartbeat = BluetoothHeartbeat(now: now)
        return true
    }

    private func fail(_ reason: String) {
        guard running, !sleeping else { return }
        logger.error("\(self.transportName, privacy: .public) reconnect (host: \(self.host, privacy: .public)): \(reason, privacy: .public)")
        closeTransport()
        onStatus?(transportName + " · переподключение · " + reason)
        if windowsInvitation != nil {
            retryAt = now + recovery.nextDelay(limit: 3)
        } else if host {
            retryAt = now + 0.5
        } else {
            cancelGuest()
        }
    }

    private func errorCode(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "" }
        logger.error("Bluetooth error: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
        return " (код \(error.code))"
    }

    private func closeTransport() {
        if let streams {
            for stream: Stream in [streams.input, streams.output] {
                stream.delegate = nil
                stream.remove(from: .main, forMode: .default)
                stream.close()
            }
        }
        streams = nil
        if let openingClassicChannel {
            self.openingClassicChannel = nil
            _ = openingClassicChannel.setDelegate(nil)
            _ = openingClassicChannel.close()
        }
        classicOpenDeadline = nil
        if let classicChannel {
            self.classicChannel = nil
            _ = classicChannel.close()
            _ = classicChannel.setDelegate(nil)
        }
        classicWrite = nil
        supportsScreenUpdates = false
        heartbeat = nil
        decoder = PacketDecoder()
        remoteNonce = nil
        nonce.removeAll()
        sendCipher = nil
        receiveCipher = nil
        controlQueue.removeAll()
        mediaQueue.removeAll()
        pendingCaption = nil
        if captionsReady {
            captionsReady = false
            onCaptionsReady?(false)
        }
        writing = nil
        writeOffset = 0
        if authenticated {
            authenticated = false
            onReady?(false)
        }
    }

    private func flush() {
        while streams?.output.hasSpaceAvailable == true || (classicChannel != nil && classicWrite == nil) {
            if writing == nil {
                let packet: Packet?
                if !controlQueue.isEmpty { packet = controlQueue.removeFirst() }
                else if !mediaQueue.isEmpty { packet = mediaQueue.removeFirst() }
                else { packet = pendingCaption; pendingCaption = nil }
                guard let packet else { return }
                do {
                    if packet.kind == .hello || packet.kind == .proof {
                        writing = packet.encoded()
                    } else {
                        guard let encrypted = try sendCipher?.seal(packet) else { return }
                        writing = encrypted.encoded()
                    }
                } catch {
                    fail("ошибка шифрования")
                    return
                }
                writeOffset = 0
            }
            guard let bytes = writing else { return }
            if let classicChannel {
                writeClassic(bytes, to: classicChannel)
                return
            }
            guard let stream = streams?.output else { return }
            let count = bytes.withUnsafeBytes { buffer in
                stream.write(buffer.bindMemory(to: UInt8.self).baseAddress!.advanced(by: writeOffset),
                             maxLength: bytes.count - writeOffset)
            }
            if count < 0 {
                fail("ошибка записи" + errorCode(stream.streamError))
                return
            }
            if count == 0 { return }
            writeOffset += count
            if writeOffset == bytes.count { writing = nil }
        }
    }

    private func consume(_ bytes: Data) {
        do {
            let packets = try decoder.consume(bytes)
            for packet in packets where transportOpen { handle(packet) }
        } catch {
            fail("повреждённый пакет")
        }
    }

    private func handle(_ wirePacket: Packet) {
        if !authenticated {
            handleHandshake(wirePacket)
            return
        }
        let packet: Packet
        do {
            guard let opened = try receiveCipher?.open(wirePacket) else { return }
            packet = opened
        } catch {
            fail("повреждённый защищённый пакет")
            return
        }
        heartbeat?.received(at: now)
        switch packet.kind {
        case .ping:
            let reply = packet.payload == CaptionWire.probe ? CaptionWire.reply
                : (packet.payload == ScreenUpdate.capability ? packet.payload : Data())
            enqueue(Packet(.pong, reply))
        case .pong:
            if packet.payload == ScreenUpdate.capability { supportsScreenUpdates = true }
            if packet.payload == CaptionWire.reply, !captionsReady {
                captionsReady = true
                onCaptionsReady?(true)
            }
        case .hello, .proof, .sealed: fail("ошибка протокола")
        default: onPacket?(packet)
        }
    }

    private func handleHandshake(_ packet: Packet) {
        switch packet.kind {
        case .hello where packet.payload.count == 32 && remoteNonce == nil:
            remoteNonce = packet.payload
            heartbeat?.received(at: now)
            if !host { enqueue(Packet(.hello, nonce)) }
            let proof = invitation.proof(host: host, hostNonce: host ? nonce : packet.payload,
                                         guestNonce: host ? packet.payload : nonce)
            enqueue(Packet(.proof, proof))
        case .proof:
            guard let remoteNonce else { fail("ошибка подтверждения"); return }
            let hostNonce = host ? nonce : remoteNonce
            let guestNonce = host ? remoteNonce : nonce
            guard invitation.verifyProof(packet.payload, host: !host, hostNonce: hostNonce, guestNonce: guestNonce) else {
                fail("код подключения не совпал")
                return
            }
            sendCipher = PacketCipher(key: invitation.channelKey(host: host, hostNonce: hostNonce, guestNonce: guestNonce))
            receiveCipher = PacketCipher(key: invitation.channelKey(host: !host, hostNonce: hostNonce, guestNonce: guestNonce))
            authenticated = true
            recovery.connected()
            heartbeat = BluetoothHeartbeat(now: now)
            logger.notice("\(self.transportName, privacy: .public) invitation verified")
            onStatus?("Соединение по Bluetooth " + transportName)
            if windows {
                supportsScreenUpdates = true
            } else if host {
                enqueue(Packet(.ping, ScreenUpdate.capability))
            }
            guard authenticated else { return }
            onReady?(true)
            if authenticated { enqueue(Packet(.ping, CaptionWire.probe)) }
        default:
            fail("ошибка подтверждения")
        }
    }
}

extension BluetoothLink: StreamDelegate {
    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        guard let streams, stream === streams.input || stream === streams.output else { return }
        if eventCode.contains(.errorOccurred) || eventCode.contains(.endEncountered) {
            fail("канал закрыт" + errorCode(stream.streamError))
            return
        }
        if eventCode.contains(.openCompleted) || eventCode.contains(.hasSpaceAvailable) { flush() }
        if eventCode.contains(.hasBytesAvailable) { drainInput() }
    }

    private func drainInput() {
        guard let streams, streams.input.hasBytesAvailable else { return }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        for _ in 0..<16 {
            guard self.streams?.channel === streams.channel, streams.input.hasBytesAvailable else { return }
            let count = streams.input.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                fail("ошибка чтения" + errorCode(streams.input.streamError))
                return
            }
            if count == 0 { return }
            consume(Data(buffer.prefix(count)))
        }
        DispatchQueue.main.async { [weak self] in self?.drainInput() }
    }
}

extension BluetoothLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    private func tickGuest() {
        guard let central, central.state == .poweredOn else { return }
        if let attemptDeadline, now >= attemptDeadline {
            switch guestStep {
            case .readingPSM:
                fail("нет ответа при чтении порта L2CAP")
            case .openingStream:
                fail("истекло время открытия L2CAP")
            case .cancelling:
                startRadio()
                return
            case .scanning:
                central.stopScan()
                resetGuest()
            default:
                fail("не получен ответ при подключении")
            }
        }
        guard guestStep == .idle, now >= retryAt else { return }
        guestStep = .scanning
        attemptDeadline = now + 15
        central.scanForPeripherals(withServices: [serviceID])
        onStatus?("Поиск второго Mac…")
    }

    private func resetGuest() {
        peer?.delegate = nil
        peer = nil
        guestStep = .idle
        attemptDeadline = nil
    }

    private func retryGuest() {
        resetGuest()
        retryAt = now + recovery.nextDelay()
    }

    private func cancelGuest() {
        guard guestStep != .cancelling else { return }
        central?.stopScan()
        guard let peer, peer.state != .disconnected, let central, central.state == .poweredOn else {
            retryGuest()
            return
        }
        guestStep = .cancelling
        attemptDeadline = now + 3
        peer.delegate = nil
        if peer.state != .disconnecting { central.cancelPeripheralConnection(peer) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard self.central === central else { return }
        updateRadioStatus(central.state)
        if central.state == .poweredOn {
            retryAt = 0
            tickGuest()
        } else {
            closeTransport()
            resetGuest()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.central === central, guestStep == .scanning,
              advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false else { return }
        central.stopScan()
        peer = peripheral
        guestStep = .connecting
        attemptDeadline = now + 7
        peripheral.delegate = self
        central.connect(peripheral)
        onStatus?("Подключение к найденному Mac…")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.central === central, peer === peripheral, guestStep == .connecting else { return }
        guestStep = .services
        attemptDeadline = now + 5
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        handleGuestDisconnect(central, peer: peripheral, reason: "не удалось подключиться к Mac")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        handleGuestDisconnect(central, peer: peripheral, reason: "связь прервалась")
    }

    private func handleGuestDisconnect(_ central: CBCentralManager, peer peripheral: CBPeripheral, reason: String) {
        guard self.central === central, peer === peripheral else { return }
        if guestStep == .cancelling {
            retryGuest()
        } else {
            fail(reason)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peer === peripheral, guestStep == .services else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            fail("служба сеанса недоступна")
            return
        }
        guestStep = .characteristics
        attemptDeadline = now + 5
        peripheral.discoverCharacteristics([psmID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peer === peripheral, guestStep == .characteristics, service.uuid == serviceID else { return }
        guard error == nil, let port = service.characteristics?.first(where: { $0.uuid == psmID }) else {
            fail("не найден порт L2CAP" + errorCode(error))
            return
        }
        guestStep = .readingPSM
        attemptDeadline = now + 4
        peripheral.readValue(for: port)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peer === peripheral, characteristic.uuid == psmID, guestStep == .readingPSM else { return }
        guard error == nil, let value = characteristic.value, value.count == 2 else {
            fail("не удалось прочитать порт L2CAP" + errorCode(error))
            return
        }
        let psm = UInt16(value[value.startIndex]) << 8 | UInt16(value[value.startIndex + 1])
        guard psm != 0 else { fail("порт L2CAP ещё недоступен"); return }
        guestStep = .openingStream
        attemptDeadline = now + 8
        onStatus?("Открытие L2CAP…")
        peripheral.openL2CAPChannel(psm)
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard peer === peripheral, guestStep == .openingStream, error == nil, let channel else {
            channel?.inputStream?.close()
            channel?.outputStream?.close()
            if peer === peripheral, guestStep == .openingStream {
                fail("macOS не открыла L2CAP" + errorCode(error))
            }
            return
        }
        attach(channel)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peer === peripheral, invalidatedServices.contains(where: { $0.uuid == serviceID }) else { return }
        fail("второй Mac обновил Bluetooth-службу")
    }
}

extension BluetoothLink: CBPeripheralManagerDelegate {
    private func tickHost() {
        guard let manager = peripheralManager, manager.state == .poweredOn else { return }
        if let attemptDeadline, now >= attemptDeadline {
            onStatus?("Повторный запуск обнаружения Bluetooth…")
            startRadio()
        } else if now >= retryAt {
            if hostStep == .idle {
                publishChannel(manager)
            } else if hostStep == .available, !manager.isAdvertising {
                advertise(manager)
            }
        }
    }

    private func resetHost() {
        hostStep = .idle
        psm = nil
        attemptDeadline = nil
    }

    private func publishChannel(_ manager: CBPeripheralManager) {
        hostStep = .publishing
        attemptDeadline = now + 6
        // Authenticate the invitation and encrypt all application data after L2CAP opens.
        manager.publishL2CAPChannel(withEncryption: false)
    }

    private func advertise(_ manager: CBPeripheralManager) {
        hostStep = .advertising
        attemptDeadline = now + 6
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceID]])
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheralManager === peripheral else { return }
        updateRadioStatus(peripheral.state)
        if peripheral.state == .poweredOn {
            retryAt = 0
            onStatus?("Запуск Bluetooth…")
            tickHost()
        } else {
            closeTransport()
            resetHost()
        }
    }

    func peripheralManager(_ manager: CBPeripheralManager, didPublishL2CAPChannel port: CBL2CAPPSM, error: Error?) {
        guard peripheralManager === manager, hostStep == .publishing, manager.state == .poweredOn else { return }
        guard error == nil, port != 0 else {
            onStatus?("macOS не опубликовала L2CAP" + errorCode(error))
            return
        }
        psm = port
        logger.notice("L2CAP listening on PSM \(port, privacy: .public)")
        let value = Data([UInt8(port >> 8), UInt8(port & 255)])
        let characteristic = CBMutableCharacteristic(type: psmID, properties: .read, value: value, permissions: .readable)
        let service = CBMutableService(type: serviceID, primary: true)
        service.characteristics = [characteristic]
        hostStep = .adding
        attemptDeadline = now + 6
        manager.add(service)
    }

    func peripheralManager(_ manager: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheralManager === manager, hostStep == .adding, service.uuid == serviceID else { return }
        guard error == nil else {
            onStatus?("Повтор запуска · служба Bluetooth недоступна")
            return
        }
        advertise(manager)
    }

    func peripheralManagerDidStartAdvertising(_ manager: CBPeripheralManager, error: Error?) {
        guard peripheralManager === manager, hostStep == .advertising else { return }
        if error == nil || manager.isAdvertising {
            hostStep = .available
            attemptDeadline = nil
            if streams == nil { onStatus?("Ожидание второго Mac…") }
        } else {
            hostStep = .available
            attemptDeadline = nil
            retryAt = now + recovery.nextDelay()
            if streams == nil { onStatus?("Повтор запуска · обнаружение недоступно") }
        }
    }

    func peripheralManager(_ manager: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard peripheralManager === manager, manager.state == .poweredOn, error == nil, let channel, channel.psm == psm else {
            channel?.inputStream?.close()
            channel?.outputStream?.close()
            if peripheralManager === manager, let error { _ = errorCode(error) }
            return
        }
        if streams?.channel.peer.identifier == channel.peer.identifier { closeTransport() }
        attach(channel)
    }
}

extension BluetoothLink: IOBluetoothRFCOMMChannelDelegate {
    private func connectClassic(_ target: WindowsInvitation) {
        guard let device = IOBluetoothDevice(addressString: target.address), device.isPaired() else {
            onStatus?("Выполните сопряжение с Windows в настройках Bluetooth")
            retryAt = now + recovery.nextDelay()
            return
        }
        var channel: IOBluetoothRFCOMMChannel?
        let result = device.openRFCOMMChannelAsync(&channel, withChannelID: target.port, delegate: self)
        guard result == kIOReturnSuccess, let channel else {
            fail("не удалось открыть канал Windows (код \(result))")
            return
        }
        openingClassicChannel = channel
        classicOpenDeadline = now + 10
        onStatus?("Подключение к Windows по Bluetooth RFCOMM…")
    }

    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let channel, self.openingClassicChannel === channel else { return }
            self.openingClassicChannel = nil
            self.classicOpenDeadline = nil
            guard status == kIOReturnSuccess else {
                _ = channel.setDelegate(nil)
                _ = channel.close()
                self.fail("Windows отклонила подключение (код \(status))")
                return
            }
            self.attachClassic(channel)
        }
    }

    private func startClassic() {
        guard let serviceUUID = UUID(uuidString: invitation.serviceID) else { return }
        var uuidBytes = serviceUUID.uuid
        let uuid = withUnsafeBytes(of: &uuidBytes) { Data($0) }
        let channelNumber: [String: Any] = ["DataElementType": 1, "DataElementSize": 1, "DataElementValue": Data([20])]
        let attributes: [String: Any] = [
            "0001 - ServiceClassIDList": [uuid],
            "0004 - ProtocolDescriptorList": [[Data([0x01, 0x00])], [Data([0x00, 0x03]), channelNumber]],
            "0100 - ServiceName": "Power Bridge"
        ]
        guard let service = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: attributes) else {
            retryAt = now + 3
            onStatus?("Не удалось опубликовать службу Windows · повтор…")
            return
        }
        var port: BluetoothRFCOMMChannelID = 0
        guard service.getRFCOMMChannelID(&port) == kIOReturnSuccess, port != 0,
              let notification = IOBluetoothRFCOMMChannel.register(
                forChannelOpenNotifications: self, selector: #selector(classicOpened(_:channel:)),
                withChannelID: port, direction: kIOBluetoothUserNotificationChannelDirectionIncoming
              ) else {
            _ = service.remove()
            retryAt = now + 3
            onStatus?("Не удалось открыть Bluetooth RFCOMM · повтор…")
            return
        }
        classicService = service
        classicNotification = notification
        onWindowsPort?(port)
        onStatus?("Ожидание Windows · Bluetooth RFCOMM")
    }

    @objc private func classicOpened(_ notification: IOBluetoothUserNotification, channel: IOBluetoothRFCOMMChannel) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.classicOpened(notification, channel: channel) }
            return
        }
        guard notification === classicNotification else {
            _ = channel.close()
            return
        }
        attachClassic(channel)
    }

    private func attachClassic(_ channel: IOBluetoothRFCOMMChannel) {
        guard running, !sleeping, classicChannel == nil, prepareHandshake() else {
            _ = channel.setDelegate(nil)
            _ = channel.close()
            return
        }
        classicChannel = channel
        guard channel.setDelegate(self) == kIOReturnSuccess else {
            fail("невозможно получать данные RFCOMM")
            return
        }
        onStatus?("RFCOMM · проверка кода подключения…")
        enqueue(Packet(.hello, nonce))
    }

    private func writeClassic(_ bytes: Data, to channel: IOBluetoothRFCOMMChannel) {
        let length = min(Int(channel.getMTU()), bytes.count - writeOffset)
        guard length > 0 else { fail("неизвестный размер Bluetooth-пакета"); return }
        let chunk = bytes.subdata(in: writeOffset..<(writeOffset + length)) as NSData
        classicWrite = chunk
        writeOffset += length
        if writeOffset == bytes.count { writing = nil }
        let result = channel.writeAsync(UnsafeMutableRawPointer(mutating: chunk.bytes), length: UInt16(length), refcon: nil)
        if result != kIOReturnSuccess { fail("ошибка записи RFCOMM (код \(result))") }
    }

    func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel!, data pointer: UnsafeMutableRawPointer!, length: Int) {
        guard let channel, let pointer, length > 0 else { return }
        let bytes = Data(bytes: pointer, count: length)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.classicChannel === channel else { return }
            self.consume(bytes)
        }
    }

    func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.classicChannel === channel else { return }
            self.classicWrite = nil
            if status == kIOReturnSuccess {
                self.flush()
            } else {
                self.fail("запись RFCOMM прервана (код \(status))")
            }
        }
    }

    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel!) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.classicChannel === channel else { return }
            self.fail("Windows отключилась")
        }
    }
}
