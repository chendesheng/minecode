import Foundation
import Darwin

/// A private directory protects the socket. Reload Window reconnects to the
/// same listener, while nested shells never receive the launch argument.
final class WindowChannel {
    struct Update: Decodable {
        var family: String?
        var size: Double?
        var background: UInt32?
        var cancelled: Bool?
        var sidebarVisible: Bool?
        var sidebarRight: Bool?
        var panelVisible: Bool?
    }

    let directory: URL
    let endpoint: String
    private var listener: DispatchSourceRead?
    private var client: DispatchSourceRead?
    private var input = Data()
    private var pendingQuit = false
    private var titlebar: (rows: UInt8, inset: UInt8)?
    var receive: ((Update) -> Void)?
    var disconnected: (() -> Void)?
    var connected: Bool { client != nil }

    init() throws {
        var path = Array("/tmp/minecode.XXXXXXXX".utf8CString)
        guard mkdtemp(&path) != nil else { throw POSIXError(.EIO) }
        directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        endpoint = directory.appendingPathComponent("window.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: endpoint.utf8) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard fd >= 0, status == 0, listen(fd, 1) == 0 else {
            if fd >= 0 { close(fd) }
            try? FileManager.default.removeItem(at: directory)
            throw POSIXError(.EIO)
        }
        listener = monitor(fd) { [weak self] in self?.acceptClient(fd) }
    }

    private func monitor(_ fd: Int32, handler: @escaping () -> Void) -> DispatchSourceRead {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func acceptClient(_ fd: Int32) {
        let peer = accept(fd, nil, nil)
        guard peer >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        client?.cancel()
        input.removeAll()
        client = monitor(peer) { [weak self] in self?.readUpdates(peer) }
        if let titlebar { send(titlebar.inset); send(titlebar.rows) }
        if pendingQuit { send(Character("Q").asciiValue!) }
    }

    private func readUpdates(_ fd: Int32) {
        guard UInt(fd) == client?.handle else { return }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = read(fd, &bytes, bytes.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else {
            client?.cancel()
            client = nil
            disconnected?()
            return
        }
        input.append(contentsOf: bytes.prefix(count))
        while let newline = input.firstIndex(of: 10) {
            let line = input[..<newline]
            input.removeSubrange(...newline)
            if let update = try? JSONDecoder().decode(Update.self, from: line) {
                if update.cancelled == true { pendingQuit = false }
                receive?(update)
            }
        }
    }

    private func send(_ byte: UInt8) {
        guard let fd = client?.handle else { return }
        var value = byte
        if write(Int32(fd), &value, 1) != 1 { pendingQuit = false }
    }

    // AppChannel uses one byte per event. The high two bits identify the
    // metric and the other six carry a cell count, even across stream reads.
    func setTitlebar(rows: Int, inset: Int) {
        let next = (rows: 0x80 | UInt8(min(rows, 63)), inset: 0xc0 | UInt8(min(inset, 63)))
        if titlebar?.inset != next.inset { send(next.inset) }
        if titlebar?.rows != next.rows { send(next.rows) }
        titlebar = next
    }

    @objc func toggleSidebar() { send(Character("B").asciiValue!) }
    @objc func togglePanel() { send(Character("P").asciiValue!) }
    @objc func openSettings() { send(Character("S").asciiValue!) }
    func quit() {
        guard !pendingQuit else { return }
        pendingQuit = true
        send(Character("Q").asciiValue!)
    }

    func stop() {
        client?.cancel()
        listener?.cancel()
        client = nil
        listener = nil
        try? FileManager.default.removeItem(at: directory)
    }
}
