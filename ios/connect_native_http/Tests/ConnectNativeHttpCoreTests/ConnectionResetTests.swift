import Foundation
import XCTest

// Measures the ways a URLSession client can move its new calls off a connection: a fresh URLSession (what
// URLSessionBridge.evictConnection does), URLSession.reset, and URLSession.flush. Apple documents reset as ensuring
// "future requests occur on a new socket" and flush as "on a new TCP connection", but not what either does to calls in
// flight, to HTTP/3, or to TLS session resumption. These tests find out against test_server/, which reports each
// call's client address (X-Remote-Addr: the connection) and whether its TLS handshake resumed (X-TLS-Resumed).
//
// For each strategy, configuration and protocol, busy and idle:
//   1. A unary call A opens a connection.
//   2. Busy only: a bidi stream B opens on it and stays open, as calls stuck on a dead connection would.
//   3. The strategy runs.
//   4. A unary call C, then D, go out.
//   5. Busy only: B sends "bye" and must still get its answer.
// An eviction needs C on a new connection while the old one is busy, and B unharmed; it would ideally resume TLS on C.
// D shows whether the session settles on C's connection afterwards. The results are printed as a table. Only the
// control (nothing done) and the bridge's current strategy, a fresh session, are asserted; reset and flush are
// reported.
//
// HTTP/3 goes to SERVER_URL with assumesHTTP3Capable. HTTP/2 goes to SERVER_H2_URL, a server without HTTP/3, so no
// Alt-Svc moves the session to QUIC partway through; those cases are skipped without it.
final class ConnectionResetTests: XCTestCase {
  enum Strategy: String, CaseIterable {
    case control, newSession, reset, flush
  }

  enum Configuration: String, CaseIterable {
    case ephemeral, `default`

    func make() -> URLSessionConfiguration {
      switch self {
      case .ephemeral: return .ephemeral
      case .default: return .default
      }
    }
  }

  struct Response {
    let addr: String
    let resumed: String
    let proto: String

    var summary: String { "\(proto) \(addr) resumed=\(resumed)" }
  }

  struct Result {
    let strategy: Strategy
    let configuration: Configuration
    let protocolName: String
    let a: Response
    let c: Response
    let d: Response
    let busy: Bool
    let strategyMs: Double
    let streamOutcome: String

    var newConnection: Bool { c.addr != a.addr }
    var row: String {
      [
        protocolName, configuration.rawValue, busy ? "busy" : "idle", strategy.rawValue, String(format: "%.1f", strategyMs),
        "A: \(a.summary)", "C: \(c.summary)", "D: \(d.summary)",
        "C new conn: \(newConnection)", "D reuses C: \(d.addr == c.addr)", "B: \(streamOutcome)",
      ].joined(separator: " | ")
    }
  }

  private var ca: SecCertificate!
  private static var results: [String] = []

  override func setUpWithError() throws {
    let env = ProcessInfo.processInfo.environment
    guard let caPath = env["SERVER_CA"], env["SERVER_URL"] != nil else {
      throw XCTSkip("SERVER_URL and SERVER_CA are not set; run these through run_integration_tests.sh")
    }
    ca = try XCTUnwrap(
      SecCertificateCreateWithData(nil, try Data(contentsOf: URL(fileURLWithPath: caPath)) as CFData))
  }

  override class func tearDown() {
    print("ConnectionResetTests results (protocol | configuration | busy/idle | strategy | strategy ms | A | C | D | ...):")
    for row in results.sorted() {
      print("  \(row)")
    }
    super.tearDown()
  }

  func testHTTP3() async throws {
    try await runAll(protocolName: "h3", url: ProcessInfo.processInfo.environment["SERVER_URL"]!, http3: true)
  }

  func testHTTP2() async throws {
    guard let url = ProcessInfo.processInfo.environment["SERVER_H2_URL"] else {
      throw XCTSkip("SERVER_H2_URL is not set")
    }
    try await runAll(protocolName: "h2", url: url, http3: false)
  }

  private func runAll(protocolName: String, url: String, http3: Bool) async throws {
    for configuration in Configuration.allCases {
      for busy in [true, false] {
        for strategy in Strategy.allCases {
          let result = try await measure(
            strategy, configuration, busy: busy, protocolName: protocolName,
            url: try XCTUnwrap(URL(string: url)), http3: http3)
          Self.results.append(result.row)
          let label = "\(protocolName) \(configuration) \(busy ? "busy" : "idle") \(strategy)"
          if busy {
            XCTAssertEqual(result.streamOutcome, "done", "\(label): the stream in flight")
          }
          switch strategy {
          case .control:
            XCTAssertFalse(result.newConnection, "\(label): the control should reuse its connection")
          case .newSession:
            XCTAssertTrue(result.newConnection, "\(label): C should be on a new connection")
          case .reset, .flush:
            break
          }
        }
      }
    }
  }

  private func measure(
    _ strategy: Strategy, _ configuration: Configuration, busy: Bool, protocolName: String, url: URL, http3: Bool
  ) async throws -> Result {
    let probe = Probe(ca: ca)
    let config = configuration.make()
    config.timeoutIntervalForRequest = 10
    var session = URLSession(configuration: config, delegate: probe, delegateQueue: nil)
    let original = session
    defer {
      original.invalidateAndCancel()
      session.invalidateAndCancel()
    }

    let a = try await say(session, url, http3: http3, "a")
    var stream: Int?
    if busy {
      let id = probe.openStream(session, url.appendingPathComponent(Self.converse), http3: http3)
      try await waitUntil("B's greeting") { probe.received(id).contains("hello") }
      stream = id
    }

    let start = DispatchTime.now().uptimeNanoseconds
    switch strategy {
    case .control:
      break
    case .newSession:
      session = URLSession(configuration: config, delegate: probe, delegateQueue: nil)
      original.finishTasksAndInvalidate()
    case .reset:
      await session.reset()
    case .flush:
      await session.flush()
    }
    let strategyMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6

    let c = try await say(session, url, http3: http3, "c")
    let d = try await say(session, url, http3: http3, "d")

    var outcome = "-"
    if let stream {
      probe.write(stream, envelope(sentence("bye")))
      probe.close(stream)
      try await waitUntil("B ended", timeout: 5) { probe.outcome(stream) != nil }
      outcome = probe.outcome(stream) ?? "none"
      if outcome == "done" && !probe.received(stream).contains("echo: bye") {
        outcome = "done without the answer"
      }
    }
    return Result(
      strategy: strategy, configuration: configuration, protocolName: protocolName, a: a, c: c, d: d, busy: busy,
      strategyMs: strategyMs, streamOutcome: outcome)
  }

  private static let say = "connectrpc.eliza.v1.ElizaService/Say"
  private static let converse = "connectrpc.eliza.v1.ElizaService/Converse"

  private func say(_ session: URLSession, _ base: URL, http3: Bool, _ text: String) async throws -> Response {
    var request = URLRequest(url: base.appendingPathComponent(Self.say))
    request.httpMethod = "POST"
    request.setValue("application/proto", forHTTPHeaderField: "content-type")
    request.assumesHTTP3Capable = http3
    request.httpBody = sentence(text)
    let (_, response) = try await session.data(for: request)
    let http = try XCTUnwrap(response as? HTTPURLResponse)
    XCTAssertEqual(http.statusCode, 200)
    return Response(
      addr: http.value(forHTTPHeaderField: "X-Remote-Addr") ?? "?",
      resumed: http.value(forHTTPHeaderField: "X-TLS-Resumed") ?? "?",
      proto: http.value(forHTTPHeaderField: "X-Proto") ?? "?")
  }

  private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline {
        XCTFail("timed out after \(timeout) s waiting for \(what)")
        throw CancellationError()
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }
}

// Trusts the test server's CA, and carries one streamed call at a time per task.
private final class Probe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let ca: SecCertificate
  private let lock = NSLock()
  private var inputs: [Int: InputStream] = [:]
  private var outputs: [Int: OutputStream] = [:]
  private var bodies: [Int: Data] = [:]
  private var outcomes: [Int: String] = [:]
  private var nextId = 0
  private var ids: [ObjectIdentifier: Int] = [:]

  init(ca: SecCertificate) {
    self.ca = ca
  }

  func openStream(_ session: URLSession, _ url: URL, http3: Bool) -> Int {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/connect+proto", forHTTPHeaderField: "content-type")
    request.setValue("1", forHTTPHeaderField: "connect-protocol-version")
    request.assumesHTTP3Capable = http3
    var input: InputStream?
    var output: OutputStream?
    Stream.getBoundStreams(withBufferSize: 64 * 1024, inputStream: &input, outputStream: &output)
    output!.open()
    let task = session.uploadTask(withStreamedRequest: request)
    let id: Int = lock.withLock {
      nextId += 1
      inputs[nextId] = input
      outputs[nextId] = output
      ids[ObjectIdentifier(task)] = nextId
      return nextId
    }
    task.resume()
    return id
  }

  func write(_ id: Int, _ data: Data) {
    guard let output = lock.withLock({ outputs[id] }) else { return }
    data.withUnsafeBytes { raw in
      _ = output.write(raw.bindMemory(to: UInt8.self).baseAddress!, maxLength: data.count)
    }
  }

  func close(_ id: Int) {
    lock.withLock { outputs[id] }?.close()
  }

  func received(_ id: Int) -> String {
    String(decoding: lock.withLock { bodies[id] ?? Data() }, as: UTF8.self)
  }

  func outcome(_ id: Int) -> String? {
    lock.withLock { outcomes[id] }
  }

  private func id(_ task: URLSessionTask) -> Int? {
    lock.withLock { ids[ObjectIdentifier(task)] }
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust
    else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    SecTrustSetAnchorCertificates(trust, [ca] as CFArray)
    SecTrustSetAnchorCertificatesOnly(trust, true)
    if SecTrustEvaluateWithError(trust, nil) {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
  ) {
    guard let id = id(task) else {
      completionHandler(nil)
      return
    }
    completionHandler(lock.withLock { inputs.removeValue(forKey: id) })
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let id = id(dataTask) else { return }
    lock.withLock { bodies[id, default: Data()].append(data) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let id = id(task) else { return }
    lock.withLock { outcomes[id] = error.map { "failed: \($0.localizedDescription)" } ?? "done" }
  }
}

/// A `SayRequest` or `ConverseRequest`: field 1, the sentence.
private func sentence(_ text: String) -> Data {
  let utf8 = Data(text.utf8)
  precondition(utf8.count < 128)
  return Data([0x0A, UInt8(utf8.count)]) + utf8
}

/// A Connect streaming message: flags, big-endian length, payload.
private func envelope(_ payload: Data) -> Data {
  let n = UInt32(payload.count)
  return Data([0, UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]) + payload
}
