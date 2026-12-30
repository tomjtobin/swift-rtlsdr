import CIOKitUSB
import Foundation

/// Abstract USB transport layer so RTL2832U / R82xx protocol logic can be
/// unit-tested without physical hardware and swapped between IOKit / IOUSBHost.
/// A device owns its transport exclusively. Streaming invokes callbacks on
/// the reader thread and must tolerate concurrent cancellation and controls.
/// Implement the ready overload when setup resets a cancellation flag.
public protocol USBTransport: AnyObject {
    func controlOut(wValue: UInt16, wIndex: UInt16, data: [UInt8], timeoutMs: UInt32) throws
    func controlIn(wValue: UInt16, wIndex: UInt16, length: UInt16, timeoutMs: UInt32) throws -> [UInt8]
    func clearBulkIn() throws
    func readBulkSync(into buffer: UnsafeMutablePointer<UInt8>, length: Int, timeoutMs: UInt32) throws -> Int
    func readBulkAsync(
        numBuffers: UInt32,
        bufferLength: UInt32,
        callback: @escaping (_ bytes: UnsafePointer<UInt8>, _ length: Int) -> Void
    ) throws
    func stream(_ numBuffers: UInt32, _ bufferLength: UInt32, ready: () -> Void,
                callback: @escaping (UnsafePointer<UInt8>, Int) -> Void) throws
    func cancelAsync()
    func close()
}

public extension USBTransport {
    func stream(_ numBuffers: UInt32, _ bufferLength: UInt32, ready: () -> Void,
                callback: @escaping (UnsafePointer<UInt8>, Int) -> Void) throws {
        ready()
        try readBulkAsync(numBuffers: numBuffers, bufferLength: bufferLength, callback: callback)
    }
}

/// Native macOS IOKit (`IOUSBLib`) USB transport (zero `libusb` dependency).
public final class IOKitUSBTransport: USBTransport {
    private let lock = NSLock()
    private var streaming = false
    private var closing = false
    private var handle: OpaquePointer?

    public static func enumerateDevices() -> [RTLSDRDeviceInfo] {
        var raw = Array(repeating: ciokit_usb_info_t(), count: 64)
        let count = Int(ciokit_usb_list_rtlsdr(&raw, 64))
        guard count > 0 else { return [] }
        return (0..<min(count, 64)).map { i in
            let item = raw[i]
            var info = RTLSDRDeviceInfo(
                index: i,
                locationID: item.location_id,
                vendorID: item.vendor_id,
                productID: item.product_id,
                manufacturer: Self.string(from: item.manufacturer),
                product: Self.string(from: item.product),
                serial: Self.string(from: item.serial)
            )
            info.registryEntryID = item.entry_id
            return info
        }
    }

    public convenience init(locationID: UInt32) throws {
        guard let info = Self.enumerateDevices().first(where: { $0.locationID == locationID }) else {
            throw RTLSDRError.deviceNotFound
        }
        try self.init(info: info)
    }

    init(info: RTLSDRDeviceInfo) throws {
        var dev: OpaquePointer?
        let rc = ciokit_usb_open(info.locationID, info.vendorID, info.productID,
                                 info.serial, info.registryEntryID, &dev)
        try Self.check(rc)
        guard let dev else { throw RTLSDRError.deviceNotFound }
        self.handle = dev
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closing = true
        if streaming, let h = handle {
            _ = ciokit_usb_cancel_async(h)
            return // Reader owns final release after all completions.
        }
        if let h = handle {
            ciokit_usb_close(h)
            handle = nil
        }
    }

    public func controlOut(wValue: UInt16, wIndex: UInt16, data: [UInt8], timeoutMs: UInt32 = 500) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closing, let h = handle else { throw RTLSDRError.closed }
        guard data.count <= Int(UInt16.max) else { throw RTLSDRError.invalidConfiguration("control length") }
        let rc: Int32 = data.withUnsafeBufferPointer { ptr in
            ciokit_usb_control_out(h, wValue, wIndex, ptr.baseAddress, UInt16(data.count), timeoutMs)
        }
        try Self.check(rc)
    }

    public func controlIn(wValue: UInt16, wIndex: UInt16, length: UInt16, timeoutMs: UInt32 = 500) throws -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        guard !closing, let h = handle else { throw RTLSDRError.closed }
        var buf = [UInt8](repeating: 0, count: Int(length))
        var transferred: UInt32 = 0
        let rc: Int32 = buf.withUnsafeMutableBufferPointer { ptr in
            ciokit_usb_control_in(h, wValue, wIndex, ptr.baseAddress, length, timeoutMs, &transferred)
        }
        try Self.check(rc)
        if Int(transferred) < buf.count {
            buf.removeSubrange(Int(transferred)..<buf.count)
        }
        return buf
    }

    public func clearBulkIn() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closing, let h = handle else { throw RTLSDRError.closed }
        try Self.check(ciokit_usb_clear_bulk_in(h))
    }

    public func readBulkSync(into buffer: UnsafeMutablePointer<UInt8>, length: Int, timeoutMs: UInt32 = 1000) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !closing, let h = handle else { throw RTLSDRError.closed }
        guard !streaming else { throw RTLSDRError.accessDenied }
        guard length > 0, UInt32(exactly: length) != nil else { throw RTLSDRError.invalidConfiguration("read length") }
        var read: UInt32 = 0
        let rc = ciokit_usb_read_bulk_sync(h, buffer, UInt32(length), timeoutMs, &read)
        try Self.check(rc)
        return Int(read)
    }

    private final class CallbackBox {
        let fn: (UnsafePointer<UInt8>, Int) -> Void
        init(_ fn: @escaping (UnsafePointer<UInt8>, Int) -> Void) { self.fn = fn }
    }

    public func readBulkAsync(
        numBuffers: UInt32,
        bufferLength: UInt32,
        callback: @escaping (_ bytes: UnsafePointer<UInt8>, _ length: Int) -> Void
    ) throws {
        try stream(numBuffers, bufferLength, ready: {}, callback: callback)
    }

    public func stream(_ numBuffers: UInt32, _ bufferLength: UInt32, ready: () -> Void,
                       callback: @escaping (UnsafePointer<UInt8>, Int) -> Void) throws {
        let h: OpaquePointer = try lock.withLock {
            guard !closing, let handle else { throw RTLSDRError.closed }
            guard !streaming else { throw RTLSDRError.accessDenied }
            ciokit_usb_prepare_async(handle)
            streaming = true
            return handle
        }
        defer {
            lock.withLock {
                streaming = false
                if closing {
                    ciokit_usb_close(h)
                    handle = nil
                }
            }
        }
        ready()
        let box = CallbackBox(callback)
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }

        let cCallback: ciokit_usb_async_cb_t = { bytes, len, ctx in
            guard let bytes, let ctx else { return }
            let holder = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
            holder.fn(bytes, Int(len))
        }

        let rc = ciokit_usb_read_bulk_async(h, numBuffers, bufferLength, cCallback, unmanaged.toOpaque())
        try Self.check(rc)
    }

    public func cancelAsync() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            _ = ciokit_usb_cancel_async(h)
        }
    }

    private static func check(_ rc: Int32) throws {
        switch Int(rc) {
        case Int(CIOKIT_USB_OK): return
        case Int(CIOKIT_USB_ERR_NOTFOUND): throw RTLSDRError.deviceNotFound
        case Int(CIOKIT_USB_ERR_STALL): throw RTLSDRError.pipeStalled
        case Int(CIOKIT_USB_ERR_TIMEOUT): throw RTLSDRError.timeout
        case Int(CIOKIT_USB_ERR_ACCESS): throw RTLSDRError.accessDenied
        case Int(CIOKIT_USB_ERR_DISCONN): throw RTLSDRError.disconnected
        default: throw RTLSDRError.usbIO(code: rc)
        }
    }

    private static func string<T>(from tuple: T) -> String {
        withUnsafePointer(to: tuple) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { cstr in
                String(cString: cstr)
            }
        }
    }
}
