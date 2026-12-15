// Apple platforms only, as URLSessionBridge is.
#if canImport(Security)

import Foundation
import XCTest

@testable import ConnectNativeHttpCore

// Bridge behavior the Dart integration tests can't reach, against test_server/. run_integration_tests.sh starts the
// server and passes its URL as SERVER_URL and its CA certificate (DER) as SERVER_CA.
final class URLSessionBridgeTests: XCTestCase {
  private static let converse = "/connectrpc.eliza.v1.ElizaService/Converse"
  private static let say = "/connectrpc.eliza.v1.ElizaService/Say"

  private var serverURL = ""
  private var bridge: URLSessionBridge!
  private let lock = NSLock()
  private var events: [[String: Any]] = []
  private var writeReturned = false

  override func setUpWithError() throws {
    let env = ProcessInfo.processInfo.environment
    guard let url = env["SERVER_URL"], let caPath = env["SERVER_CA"] else {
      throw XCTSkip("SERVER_URL and SERVER_CA are not set; run these through run_integration_tests.sh")
    }
    serverURL = url
    let ca = try XCTUnwrap(SecCertificateCreateWithData(nil, try Data(contentsOf: URL(fileURLWithPath: caPath)) as CFData))
    bridge = URLSessionBridge(trustedRoots: [ca]) { [weak self] event in
      guard let self else { return }
      lock.withLock { self.events.append(event) }
    }
  }

  func testWriteWaitingOnAFullBufferReturnsOnceTheCallIsCanceled() async throws {
    let engine = try await createEngine()
    try await open(engine, callId: 1, path: Self.converse, contentType: "application/connect+proto")
    try await write(1, envelope(sentence("stall")))
    try await waitUntil("the server stopped reading") { self.received(1).contains("echo: stall") }

    Task {
      try await self.write(1, Data(count: 32 << 20))
      self.lock.withLock { self.writeReturned = true }
    }
    try await Task.sleep(nanoseconds: 1_000_000_000)
    XCTAssertFalse(lock.withLock { writeReturned }, "32 MiB fit in the buffers before a server that stopped reading")

    try await invoke("cancel", ["callId": 1])
    try await waitUntil("the call was canceled") { self.event(1, "canceled") != nil }
    try await waitUntil("the write returned", timeout: 2) { self.lock.withLock { self.writeReturned } }
  }

  func testWriteWaitingOnAFullBufferReturnsWhenTheConnectionFails() async throws {
    let engine = try await createEngine()
    // Nothing listens on the discard port, so URLSession fails the task without ever opening the body stream.
    let unreachable = try XCTUnwrap(URLComponents(string: serverURL)).with(port: 9)
    try await invoke("open", [
      "engineId": engine, "callId": 1, "url": unreachable + Self.say, "method": "POST",
      "headers": [["content-type", "application/proto"]], "hasBody": true,
    ])
    Task {
      try await self.write(1, Data(count: 1 << 20))
      self.lock.withLock { self.writeReturned = true }
    }
    try await waitUntil("the call failed") { self.outcome(1) != nil }
    XCTAssertEqual(outcome(1)?["type"] as? String, "failed")
    try await waitUntil("the write returned", timeout: 2) { self.lock.withLock { self.writeReturned } }
  }

  func testRedirectOfARequestWithABodyIsReturnedInsteadOfFollowed() async throws {
    let engine = try await createEngine()
    try await open(engine, callId: 1, path: "/redirect" + Self.say, contentType: "application/proto")
    try await write(1, sentence("hi"))
    try await invoke("end", ["callId": 1])
    try await waitUntil("the call ended") { self.outcome(1) != nil }
    XCTAssertEqual(outcome(1)?["type"] as? String, "done", "\(String(describing: outcome(1)))")
    XCTAssertEqual(event(1, "headers")?["status"] as? Int, 307)
  }

  func testShutdownLetsACallInFlightFinishAndRefusesNewOnes() async throws {
    let engine = try await createEngine()
    try await open(engine, callId: 1, path: Self.converse, contentType: "application/connect+proto")
    try await invoke("shutdownEngine", ["engineId": engine])
    try await write(1, envelope(sentence("bye")))
    try await invoke("end", ["callId": 1])
    try await waitUntil("the call ended") { self.outcome(1) != nil }
    XCTAssertEqual(outcome(1)?["type"] as? String, "done", "\(String(describing: outcome(1)))")
    XCTAssertTrue(received(1).contains("echo: bye"))

    try await open(engine, callId: 2, path: Self.converse, contentType: "application/connect+proto")
    try await waitUntil("the second call ended") { self.outcome(2) != nil }
    XCTAssertEqual(outcome(2)?["type"] as? String, "failed")
    XCTAssertEqual(outcome(2)?["domain"] as? String, "ConnectNativeHttp")
  }

  func testReadIdleTimeoutFailsAQuietCallAndTheEngineCarriesOn() async throws {
    let engine = try await createEngine()
    // The timeout also covers setting up the connection, which can outlast it on a loaded simulator. A call first
    // leaves a connection for the timed one to reuse.
    try await open(engine, callId: 10, path: Self.say, contentType: "application/proto")
    try await write(10, sentence("warm up"))
    try await invoke("end", ["callId": 10])
    try await waitUntil("the warm-up call ended", timeout: 10) { self.outcome(10) != nil }
    try await open(
      engine, callId: 1, path: Self.converse, contentType: "application/connect+proto", readIdleTimeoutMs: 500)
    try await waitUntil("the greeting arrived") { self.received(1).contains("hello") }
    let start = Date()
    try await waitUntil("the call timed out") { self.outcome(1) != nil }
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertEqual(outcome(1)?["type"] as? String, "failed", "\(String(describing: outcome(1)))")
    XCTAssertEqual(outcome(1)?["code"] as? Int, NSURLErrorTimedOut)
    XCTAssertLessThan(elapsed, 2, "a 500 ms read-idle timeout took \(elapsed) s")

    // New calls go to a fresh URLSession.
    try await open(engine, callId: 2, path: Self.say, contentType: "application/proto")
    try await write(2, sentence("after"))
    try await invoke("end", ["callId": 2])
    try await waitUntil("the next call ended") { self.outcome(2) != nil }
    XCTAssertEqual(outcome(2)?["type"] as? String, "done", "\(String(describing: outcome(2)))")
    XCTAssertTrue(received(2).contains("say: after"))
  }

  // A call that hit its deadline is canceled at once, and moves the engine's new calls to a fresh URLSession.
  func testADeadlineCancelEndsTheCallAndTheEngineCarriesOn() async throws {
    let engine = try await createEngine()
    try await open(engine, callId: 1, path: Self.converse, contentType: "application/connect+proto")
    try await waitUntil("the greeting arrived", timeout: 10) { self.received(1).contains("hello") }
    try await invoke("cancel", ["callId": 1, "evictConnection": true])
    try await waitUntil("the call was canceled") { self.outcome(1) != nil }
    XCTAssertEqual(outcome(1)?["type"] as? String, "canceled", "\(String(describing: outcome(1)))")

    try await open(engine, callId: 2, path: Self.say, contentType: "application/proto")
    try await write(2, sentence("after"))
    try await invoke("end", ["callId": 2])
    try await waitUntil("the next call ended", timeout: 10) { self.outcome(2) != nil }
    XCTAssertEqual(outcome(2)?["type"] as? String, "done", "\(String(describing: outcome(2)))")
  }

  func testAnEngineThatReportsMetricsSendsThemForEachCall() async throws {
    let engine = try await createEngine(reportMetrics: true)
    for callId in [1, 2] {
      try await open(engine, callId: callId, path: Self.say, contentType: "application/proto")
      try await write(callId, sentence("hi"))
      try await invoke("end", ["callId": callId])
      try await waitUntil("call \(callId) reported its metrics") {
        self.outcome(callId) != nil && self.event(callId, "metrics") != nil
      }
    }

    let first = try XCTUnwrap(event(1, "metrics"))
    XCTAssertTrue(["h3", "h2"].contains(first["protocol"] as? String ?? ""), "\(first)")
    XCTAssertEqual(first["reusedConnection"] as? Bool, false, "\(first)")
    XCTAssertGreaterThan(first["connectMs"] as? Double ?? -1, 0, "\(first)")
    XCTAssertEqual(first["connected"] as? Bool, true, "\(first)")
    XCTAssertGreaterThan(first["durationMs"] as? Double ?? -1, 0, "\(first)")
    // The response headers carry the time to a connection, which for a new one covers its connect.
    let firstSetup = try XCTUnwrap(event(1, "headers")?["setupMs"] as? Double)
    XCTAssertGreaterThanOrEqual(firstSetup, first["connectMs"] as! Double)

    // The second call goes over the first one's connection, so it has no connect of its own.
    let second = try XCTUnwrap(event(2, "metrics"))
    XCTAssertEqual(second["reusedConnection"] as? Bool, true, "\(second)")
    XCTAssertTrue(second["connectMs"] is NSNull, "\(second)")
    XCTAssertEqual(second["connected"] as? Bool, true, "\(second)")
    XCTAssertGreaterThanOrEqual(event(2, "headers")?["setupMs"] as? Double ?? -1, 0)
  }

  func testAFailedCallStillReportsItsMetrics() async throws {
    let engine = try await createEngine(reportMetrics: true)
    // Nothing listens on the discard port, so the connect fails.
    let unreachable = try XCTUnwrap(URLComponents(string: serverURL)).with(port: 9)
    try await invoke("open", [
      "engineId": engine, "callId": 1, "url": unreachable + Self.say, "method": "POST",
      "headers": [["content-type", "application/proto"]], "hasBody": false,
    ])
    try await waitUntil("the call failed and reported its metrics") {
      self.outcome(1) != nil && self.event(1, "metrics") != nil
    }
    XCTAssertEqual(outcome(1)?["type"] as? String, "failed")
    let metrics = try XCTUnwrap(event(1, "metrics"))
    XCTAssertTrue(metrics["connectMs"] is NSNull, "\(metrics)")
    XCTAssertEqual(metrics["connected"] as? Bool, false, "\(metrics)")
    XCTAssertGreaterThan(metrics["durationMs"] as? Double ?? -1, 0, "\(metrics)")
  }

  func testAnEngineThatDoesNotReportMetricsSendsNone() async throws {
    let engine = try await createEngine()
    try await open(engine, callId: 1, path: Self.say, contentType: "application/proto")
    try await write(1, sentence("hi"))
    try await invoke("end", ["callId": 1])
    try await waitUntil("the call ended") { self.outcome(1) != nil }
    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertNil(event(1, "metrics"))
  }

  func testRequestTimeoutIntervalAvoidsTheValueURLSessionIgnores() {
    XCTAssertNil(URLSessionBridge.requestTimeoutInterval(readIdleTimeoutMs: nil))
    XCTAssertEqual(URLSessionBridge.requestTimeoutInterval(readIdleTimeoutMs: 1500), 1.5)
    XCTAssertEqual(URLSessionBridge.requestTimeoutInterval(readIdleTimeoutMs: 60_000), 60.001)
  }

  func testMalformedArgumentsAreRefusedInsteadOfCrashing() async throws {
    let malformed: [(String, [String: Any])] = [
      ("open", [:]),
      ("open", ["engineId": "1", "callId": 1, "url": serverURL, "method": "POST", "headers": [[String]](), "hasBody": true]),
      ("open", ["engineId": 1, "callId": 1, "url": serverURL, "method": "POST", "headers": [["one"]], "hasBody": true]),
      ("open", [
        "engineId": 1, "callId": 1, "url": serverURL, "method": "POST", "headers": [[String]](), "hasBody": true,
        "readIdleTimeoutMs": "soon",
      ]),
      ("open", [
        "engineId": 1, "callId": 1, "url": serverURL, "method": "POST", "headers": [[String]](), "hasBody": true,
        "readIdleTimeoutMs": 0,
      ]),
      ("write", ["callId": 1, "data": "not bytes"]),
      ("end", ["callId": "1"]),
      ("cancel", [:]),
      ("cancel", ["callId": 1, "evictConnection": "yes"]),
      ("shutdownEngine", ["engineId": NSNull()]),
      ("createEngine", ["http3Origins": [["localhost"]]]),
    ]
    for (method, arguments) in malformed {
      let result = await reply(method, arguments)
      guard case .error(let code, _) = result else {
        XCTFail("\(method) \(arguments): \(result)")
        continue
      }
      XCTAssertEqual(code, "badArguments")
    }
    // The bridge still works afterwards.
    let engine = try await createEngine()
    try await open(engine, callId: 1, path: Self.say, contentType: "application/proto")
    try await write(1, sentence("hi"))
    try await invoke("end", ["callId": 1])
    try await waitUntil("the call ended") { self.outcome(1) != nil }
    XCTAssertEqual(outcome(1)?["type"] as? String, "done", "\(String(describing: outcome(1)))")
  }

  // MARK: Bridge calls

  private func reply(_ method: String, _ arguments: [String: Any]) async -> URLSessionBridge.Reply {
    await withCheckedContinuation { (done: CheckedContinuation<URLSessionBridge.Reply, Never>) in
      bridge.handle(method, arguments) { done.resume(returning: $0) }
    }
  }

  @discardableResult
  private func invoke(_ method: String, _ arguments: [String: Any]) async throws -> Any? {
    switch await reply(method, arguments) {
    case .success(let value):
      return value
    case .error(let code, let message):
      XCTFail("\(method): \(code): \(message)")
      throw CancellationError()
    case .notImplemented:
      throw XCTSkip("\(method) is not implemented")
    }
  }

  private func createEngine(reportMetrics: Bool = false) async throws -> Int {
    let url = try XCTUnwrap(URL(string: serverURL))
    let origin: [Any] = [url.host!, url.port ?? 443]
    return try await invoke("createEngine", ["http3Origins": [origin], "reportMetrics": reportMetrics]) as! Int
  }

  private func open(
    _ engine: Int, callId: Int, path: String, contentType: String, readIdleTimeoutMs: Int? = nil
  ) async throws {
    var arguments: [String: Any] = [
      "engineId": engine, "callId": callId, "url": serverURL + path, "method": "POST",
      "headers": [["content-type", contentType], ["connect-protocol-version", "1"]], "hasBody": true,
    ]
    arguments["readIdleTimeoutMs"] = readIdleTimeoutMs
    try await invoke("open", arguments)
  }

  private func write(_ callId: Int, _ data: Data) async throws {
    try await invoke("write", ["callId": callId, "data": data])
  }

  // MARK: Events

  private func snapshot() -> [[String: Any]] {
    lock.withLock { events }
  }

  private func event(_ callId: Int, _ type: String) -> [String: Any]? {
    snapshot().first { $0["callId"] as? Int == callId && $0["type"] as? String == type }
  }

  private func outcome(_ callId: Int) -> [String: Any]? {
    snapshot().first {
      $0["callId"] as? Int == callId && ["done", "failed", "canceled"].contains($0["type"] as? String ?? "")
    }
  }

  /// The response body so far, as text; Connect framing and protobuf leave the sentences readable.
  private func received(_ callId: Int) -> String {
    var body = Data()
    for e in snapshot() where e["callId"] as? Int == callId && e["type"] as? String == "data" {
      body.append(e["data"] as! Data)
    }
    return String(decoding: body, as: UTF8.self)
  }

  private func waitUntil(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline {
        XCTFail("timed out after \(timeout) s waiting until \(what); events: \(snapshot())")
        throw CancellationError()
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }
}

extension URLComponents {
  fileprivate func with(port: Int) -> String {
    var copy = self
    copy.port = port
    return copy.string!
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

#endif
