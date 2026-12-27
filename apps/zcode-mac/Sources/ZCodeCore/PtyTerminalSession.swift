import Darwin
import Foundation

/// Native Darwin `forkpty` interactive shell session — zero `node-pty` or native Node addon dependency.
public final class PtyTerminalSession: @unchecked Sendable {
  private var masterFD: Int32 = -1
  private var childPID: pid_t = -1
  private var readSource: DispatchSourceRead?
  private let queue = DispatchQueue(label: "com.dparksports.zcode.mac.pty", qos: .userInitiated)

  public var isRunning: Bool { masterFD >= 0 && childPID > 0 }

  public init() {}

  deinit {
    stop()
  }

  public func start(
    workingDirectory: String,
    shell: String = "/bin/zsh",
    onOutput: @escaping @Sendable (String) -> Void,
    onExit: @escaping @Sendable (Int32) -> Void
  ) throws {
    stop()

    var ws = winsize(ws_row: 28, ws_col: 110, ws_xpixel: 0, ws_ypixel: 0)
    var fd: Int32 = -1
    let pid = forkpty(&fd, nil, nil, &ws)

    if pid < 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    if pid == 0 {
      // Child process
      chdir(workingDirectory)
      setenv("TERM", "xterm-256color", 1)
      setenv("LANG", "en_US.UTF-8", 1)
      let args: [UnsafeMutablePointer<CChar>?] = [
        strdup(shell),
        strdup("-i"),
        nil,
      ]
      execv(shell, args)
      _exit(127)
    }

    self.masterFD = fd
    self.childPID = pid

    // Non-blocking reads on GCD source
    let flags = fcntl(fd, F_GETFL)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in
      guard let self, self.masterFD >= 0 else { return }
      var buffer = [UInt8](repeating: 0, count: 4096)
      let count = read(self.masterFD, &buffer, buffer.count)
      if count > 0 {
        let chunk = String(decoding: buffer.prefix(count), as: UTF8.self)
        onOutput(chunk)
      } else if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
        var status: Int32 = 0
        if self.childPID > 0 {
          waitpid(self.childPID, &status, WNOHANG)
        }
        self.stop()
        onExit(status)
      }
    }
    source.resume()
    self.readSource = source
  }

  public func send(_ text: String) {
    queue.async { [weak self] in
      guard let self, self.masterFD >= 0 else { return }
      let bytes = Array(text.utf8)
      bytes.withUnsafeBufferPointer { ptr in
        guard let base = ptr.baseAddress else { return }
        _ = write(self.masterFD, base, ptr.count)
      }
    }
  }

  public func stop() {
    readSource?.cancel()
    readSource = nil
    if masterFD >= 0 {
      close(masterFD)
      masterFD = -1
    }
    if childPID > 0 {
      kill(childPID, SIGHUP)
      childPID = -1
    }
  }
}
