// Runs connect_native_http's platform client against ../test_server on a device or simulator. Start it through
// ../run_integration_tests.sh, which starts the server, trusts its CA on the device and passes these defines.
import 'dart:async';
import 'dart:io' as io;

import 'package:connect_native_http/connect_native_http.dart';
import 'package:connect_native_http_example/gen/connectrpc/eliza/v1/eliza.connect.client.dart';
import 'package:connect_native_http_example/gen/connectrpc/eliza/v1/eliza.pb.dart';
import 'package:connectrpc/connect.dart';
import 'package:connectrpc/protobuf.dart';
import 'package:connectrpc/protocol/connect.dart' as connect_protocol;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// The test server, as the device reaches it.
const serverUrl = String.fromEnvironment('SERVER_URL');

/// `X-Proto` the server must report once the client has had a chance to switch protocols, such as `HTTP/3.0`.
/// Empty skips the check.
const expectedProtocol = String.fromEnvironment('EXPECT_PROTOCOL');

/// A port nothing listens on, so the connection is refused.
const unreachableUrl = String.fromEnvironment('UNREACHABLE_URL');

/// The test server under a name its certificate does not cover.
const untrustedUrl = String.fromEnvironment('UNTRUSTED_URL');

/// The test server's plain-HTTP admin endpoint, which can freeze its HTTP/3 path (test_server/freeze.go).
const adminUrl = String.fromEnvironment('ADMIN_URL');

/// The QUIC idle timeout the test server advertises (its -max-idle).
const serverMaxIdle = Duration(seconds: int.fromEnvironment('SERVER_MAX_IDLE_SECONDS'));

/// The gap the server leaves between Introduce sentences (introduceInterval in test_server/eliza.go).
const introduceInterval = Duration(milliseconds: 100);

final class Harness {
  Harness._(this.native, this.eliza);

  static Future<Harness> create(
    String baseUrl, {
    Set<Uri> http3Origins = const {},
    Duration? readIdleTimeout,
    Duration? deadlineStep,
    bool evictOnDeadline = false,
    bool useHttpGet = false,
  }) async {
    late final Harness harness;
    final native = await NativeHttpClient.create(
      NativeHttpConfig(
        http3Origins: http3Origins,
        readIdleTimeout: readIdleTimeout,
        deadlineStep: deadlineStep,
        evictOnDeadline: evictOnDeadline,
        onResponse: (info) => harness.platformProtocols.add(info.protocol),
      ),
    );
    if (native == null) {
      throw StateError('no native client on this platform');
    }
    final transport = connect_protocol.Transport(
      baseUrl: baseUrl,
      codec: const ProtoCodec(),
      httpClient: native.httpClient,
      useHttpGet: useHttpGet,
    );
    return harness = Harness._(native, ElizaServiceClient(transport));
  }

  final NativeHttpClient native;
  final ElizaServiceClient eliza;

  /// What the platform reported for each response, where it reports anything.
  final platformProtocols = <String?>[];

  /// `X-Proto` of each response: the protocol the server saw.
  final serverProtocols = <String>[];

  /// `X-Remote-Addr` of each response: the client's address as the server saw it, which differs between connections.
  final remoteAddrs = <String>[];

  /// `X-TLS-Resumed` of each response: whether its connection resumed an earlier TLS session.
  final resumed = <String>[];

  /// `X-0RTT-Accepted` of each response: whether its HTTP/3 connection accepted early data from the client.
  final zeroRtt = <String>[];

  void recordHeaders(Headers headers) {
    serverProtocols.add(headers.get('x-proto')?.join(',') ?? '');
    remoteAddrs.add(headers.get('x-remote-addr')?.join(',') ?? '');
    resumed.add(headers.get('x-tls-resumed')?.join(',') ?? '');
    zeroRtt.add(headers.get('x-0rtt-accepted')?.join(',') ?? '');
  }
}

/// Every case finishes in a few seconds against a local server (most well under one); a hang should fail fast.
void testCase(String description, WidgetTesterCallback body, {Duration timeout = const Duration(seconds: 10)}) =>
    testWidgets(description, body, timeout: Timeout(timeout));

Future<void> admin(String path) async {
  final client = io.HttpClient();
  try {
    final response = await (await client.postUrl(Uri.parse('$adminUrl$path'))).close();
    expect(response.statusCode, 200, reason: 'POST $adminUrl$path');
    await response.drain<void>();
  } finally {
    client.close();
  }
}

/// Opens Converse and reads the server's greeting. Nothing flows afterwards until the caller sends.
Future<(StreamController<ConverseRequest>, StreamIterator<ConverseResponse>)> openQuietConverse(Harness harness) async {
  final requests = StreamController<ConverseRequest>();
  final responses = StreamIterator(harness.eliza.converse(requests.stream, onHeader: harness.recordHeaders));
  expect(await responses.moveNext(), isTrue);
  expect(responses.current.sentence, 'hello');
  return (requests, responses);
}

/// A client whose pooled connection to the server negotiated [protocol], such as `HTTP/3.0`.
///
/// URLSession races QUIC against TCP for each new connection and keeps whichever connects first, so on a loaded
/// device a connection sometimes lands on HTTP/2 even for an HTTP/3 origin. A client keeps reusing the connection it
/// has, so each attempt uses a fresh client, closing the ones that got another protocol. Each attempt is that
/// client's first call, before any Alt-Svc: reaching HTTP/3 shows the client tried QUIC because of http3Origins.
Future<Harness> harnessNegotiating(String protocol, {Duration? readIdleTimeout, bool useHttpGet = false}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  final protocols = <String>[];
  while (true) {
    final harness = await Harness.create(
      serverUrl,
      http3Origins: {Uri.parse(serverUrl)},
      readIdleTimeout: readIdleTimeout,
      useHttpGet: useHttpGet,
    );
    await harness.eliza.say(SayRequest(sentence: 'which protocol'), onHeader: harness.recordHeaders);
    final negotiated = harness.serverProtocols.last;
    if (negotiated == protocol) {
      if (protocols.isNotEmpty) {
        // Not a failure, but worth seeing in CI's log: how often a local HTTP/3 connection lost the race to TCP.
        debugPrint('negotiated $protocol after ${protocols.length} other connections: $protocols');
      }
      addTearDown(harness.native.close);
      return harness;
    }
    protocols.add(negotiated);
    await harness.native.close();
    if (DateTime.now().isAfter(deadline)) {
      fail('no connection negotiated $protocol in ${protocols.length} attempts: $protocols');
    }
  }
}

/// A client on HTTP/2, with the server's UDP frozen for the rest of the case so that QUIC can't connect: URLSession
/// then falls back to TCP, as on a network that blocks UDP. Android is on HTTP/2 with this server anyway.
Future<Harness> harnessOverHttp2({
  Duration? readIdleTimeout,
  Duration? deadlineStep,
  bool evictOnDeadline = false,
}) async {
  addTearDown(() => admin('/unfreeze'));
  await admin('/freeze?for=60s');
  final harness = await Harness.create(
    serverUrl,
    readIdleTimeout: readIdleTimeout,
    deadlineStep: deadlineStep,
    evictOnDeadline: evictOnDeadline,
  );
  addTearDown(harness.native.close);
  await harness.eliza.say(
    SayRequest(sentence: 'which protocol'),
    signal: TimeoutSignal(const Duration(seconds: 8)),
    onHeader: harness.recordHeaders,
  );
  expect(harness.serverProtocols.last, 'HTTP/2.0');
  return harness;
}

/// The platform code of a read-idle timeout: `NSURLErrorTimedOut` on iOS, `net::ERR_TIMED_OUT` from the Cronet bridge.
final readIdleTimeoutCode = io.Platform.isIOS ? -1001 : -7;

Future<NativeHttpException> nativeCause(Future<Object?> call) async {
  try {
    await call;
  } on ConnectException catch (e) {
    expect(e.code, Code.unavailable, reason: '$e');
    final cause = e.cause;
    if (cause is NativeHttpException) {
      return cause;
    }
    fail('cause is ${cause.runtimeType}, not NativeHttpException: $e');
  }
  fail('the call succeeded');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Harness harness;

  // One call on a throwaway client before any case. Right after the app launches, the simulator and the test server
  // on the same CI runner are both slow (a QUIC connection took 66 ms to set up, and the server answered its first
  // packet 130 ms after it was sent), so the first call's QUIC attempt loses URLSession's race to TCP. The cases then
  // start on a warm app and server. The protocol it got is logged, not checked.
  //
  // A few attempts, each on a fresh client whose call a deadline cancels: on a freshly booted simulator, trustd can
  // stall every certificate check for a while (once while it updated its pinning database from a trust data update).
  // Three 8 s attempts stay inside the test framework's 30 s default timeout.
  setUpAll(() async {
    if (serverUrl.isEmpty) {
      return; // setUp reports it.
    }
    const attempts = 3;
    final errors = <Object>[];
    for (var attempt = 1; attempt <= attempts; attempt++) {
      final warmup = await Harness.create(serverUrl, http3Origins: {Uri.parse(serverUrl)});
      try {
        await warmup.eliza.say(
          SayRequest(sentence: 'warm up'),
          signal: TimeoutSignal(const Duration(seconds: 8)),
          onHeader: warmup.recordHeaders,
        );
        debugPrint('warm-up call $attempt went over ${warmup.serverProtocols.single}');
        return;
      } on ConnectException catch (e) {
        debugPrint('warm-up call $attempt failed: $e');
        errors.add(e);
      } finally {
        await warmup.native.close();
      }
    }
    fail('no warm-up call succeeded in $attempts attempts: $errors');
  });

  setUp(() async {
    expect(serverUrl, isNotEmpty, reason: 'run with --dart-define=SERVER_URL=...');
    final origin = Uri.parse(serverUrl);
    harness = await Harness.create(serverUrl, http3Origins: {origin});
  });

  tearDown(() => harness.native.close());

  testCase('unary call', (_) async {
    final res = await harness.eliza.say(SayRequest(sentence: 'hi'), onHeader: harness.recordHeaders);
    expect(res.sentence, 'say: hi');
    expect(harness.serverProtocols.single, startsWith('HTTP/'));
  });

  testCase('unary call over GET', (_) async {
    // A request without a body. On Android, Cronet ends a GET's request side itself, and a write to it would abort
    // the process.
    final get = await Harness.create(serverUrl, http3Origins: {Uri.parse(serverUrl)}, useHttpGet: true);
    addTearDown(get.native.close);
    String? method;
    final res = await get.eliza.say(
      SayRequest(sentence: 'hi'),
      onHeader: (headers) => method = headers.get('x-method')?.firstOrNull,
    );
    expect(res.sentence, 'say: hi');
    expect(method, 'GET');
    // The client carries on.
    expect((await get.eliza.say(SayRequest(sentence: 'again'))).sentence, 'say: again');
  });

  testCase('unary error code comes through', (_) async {
    await expectLater(
      harness.eliza.say(SayRequest(sentence: 'error:failed_precondition')),
      throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.failedPrecondition)),
    );
  });

  testCase('a deadline ends a call the server holds', (_) async {
    final stopwatch = Stopwatch()..start();
    await expectLater(
      harness.eliza.say(SayRequest(sentence: 'sleep:5000'), signal: TimeoutSignal(const Duration(milliseconds: 300))),
      throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.deadlineExceeded)),
    );
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  testCase('server stream delivers each message as it is sent', (_) async {
    final arrivals = <DateTime>[];
    final sentences = <String>[];
    await for (final res in harness.eliza.introduce(IntroduceRequest(name: 'ann'))) {
      arrivals.add(DateTime.now());
      sentences.add(res.sentence);
    }
    expect(sentences, ['ann 0', 'ann 1', 'ann 2', 'ann 3', 'ann 4']);
    // A client that buffered the response would deliver all five within a few milliseconds.
    expect(arrivals.last.difference(arrivals.first), greaterThanOrEqualTo(introduceInterval * 3));
  });

  testCase('server stream error after messages', (_) async {
    final sentences = <String>[];
    await expectLater(
      harness.eliza.introduce(IntroduceRequest(name: 'error')).forEach((res) => sentences.add(res.sentence)),
      throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.failedPrecondition)),
    );
    expect(sentences, ['error 0', 'error 1']);
  });

  testCase('bidi stream is full duplex, and the server can finish first', (_) async {
    final requests = StreamController<ConverseRequest>();
    final responses = StreamIterator(harness.eliza.converse(requests.stream, onHeader: harness.recordHeaders));

    // The server speaks before the client sends anything.
    expect(await responses.moveNext(), isTrue);
    expect(responses.current.sentence, 'hello');

    // Each reply arrives while the request side is still open.
    for (final sentence in ['one', 'two']) {
      requests.add(ConverseRequest(sentence: sentence));
      expect(await responses.moveNext(), isTrue);
      expect(responses.current.sentence, 'echo: $sentence');
    }

    // The server ends the call after "bye" while the request side is still open.
    requests.add(ConverseRequest(sentence: 'bye'));
    expect(await responses.moveNext(), isTrue);
    expect(responses.current.sentence, 'echo: bye');
    expect(await responses.moveNext(), isFalse);
    await requests.close();
  });

  testCase('a refused connection is reported as never sent', (_) async {
    expect(unreachableUrl, isNotEmpty, reason: 'run with --dart-define=UNREACHABLE_URL=...');
    final unreachable = await Harness.create(unreachableUrl);
    addTearDown(unreachable.native.close);
    final cause = await nativeCause(unreachable.eliza.say(SayRequest(sentence: 'hi')));
    expect(cause.failure, NativeHttpFailure.notSent, reason: '$cause');
    expect(cause.requestNeverSent, isTrue);
  });

  testCase('a certificate for another name is rejected as untrusted', (_) async {
    expect(untrustedUrl, isNotEmpty, reason: 'run with --dart-define=UNTRUSTED_URL=...');
    final untrusted = await Harness.create(untrustedUrl);
    addTearDown(untrusted.native.close);
    final cause = await nativeCause(untrusted.eliza.say(SayRequest(sentence: 'hi')));
    expect(cause.failure, NativeHttpFailure.untrusted, reason: '$cause');
  });

  testCase('negotiates the expected protocol', (_) async {
    if (expectedProtocol.isEmpty) {
      markTestSkipped('EXPECT_PROTOCOL not set');
      return;
    }
    // Fresh clients, since one that connected over HTTP/2 keeps that connection. A loaded simulator sometimes lets
    // TCP win the race even on this local path (a QUIC handshake held 150 ms in certificate verification while TCP
    // started 100 ms in and finished first), so one fallback isn't a failure; never reaching HTTP/3 is.
    await harnessNegotiating(expectedProtocol);
  });

  // The idle-timeout cases freeze the server's UDP path, so they only apply where calls go over HTTP/3.
  bool skipUnlessHttp3() {
    if (expectedProtocol != 'HTTP/3.0' || adminUrl.isEmpty || serverMaxIdle == Duration.zero) {
      markTestSkipped('needs EXPECT_PROTOCOL=HTTP/3.0, ADMIN_URL and SERVER_MAX_IDLE_SECONDS');
      return true;
    }
    return false;
  }

  // Up to 5 s of harnessNegotiating on top of the case itself, which waits up to 7 s for the idle timeout.
  const http3CaseTimeout = Duration(seconds: 20);

  testCase('a quiet HTTP/3 stream outlives the idle timeout while the server pings', (_) async {
    if (skipUnlessHttp3()) {
      return;
    }
    final h3 = await harnessNegotiating('HTTP/3.0');
    final (requests, responses) = await openQuietConverse(h3);
    expect(h3.serverProtocols.last, 'HTTP/3.0');
    await Future<void>.delayed(serverMaxIdle * 2);
    requests.add(ConverseRequest(sentence: 'still there'));
    expect(await responses.moveNext(), isTrue);
    expect(responses.current.sentence, 'echo: still there');
    await requests.close();
  }, timeout: http3CaseTimeout);

  testCase('a unary call the server holds longer than the idle timeout completes', (_) async {
    // A long-running unary call: nothing flows until the reply, so only the server's pings keep the connection from
    // going idle.
    if (skipUnlessHttp3()) {
      return;
    }
    final h3 = await harnessNegotiating('HTTP/3.0');
    final hold = serverMaxIdle * 2 + const Duration(seconds: 1);
    final res = await h3.eliza.say(
      SayRequest(sentence: 'sleep:${hold.inMilliseconds}'),
      signal: TimeoutSignal(const Duration(seconds: 10)),
      onHeader: h3.recordHeaders,
    );
    expect(res.sentence, 'say: sleep:${hold.inMilliseconds}');
    expect(h3.serverProtocols.last, 'HTTP/3.0');
  }, timeout: http3CaseTimeout);

  // Over HTTP/2 neither platform notices a dead connection (no pings), so a read-idle timeout is what does.
  bool skipUnlessAdmin() {
    if (adminUrl.isEmpty) {
      markTestSkipped('needs ADMIN_URL');
      return true;
    }
    return false;
  }

  // Up to 8 s for the first call over HTTP/2 on top of the case itself.
  const http2CaseTimeout = Duration(seconds: 25);

  testCase('a read-idle timeout ends a quiet HTTP/2 stream', (_) async {
    if (skipUnlessAdmin()) {
      return;
    }
    const timeout = Duration(seconds: 1);
    final h2 = await harnessOverHttp2(readIdleTimeout: timeout);
    final (requests, responses) = await openQuietConverse(h2);
    expect(h2.serverProtocols.last, 'HTTP/2.0');

    // Timed from the greeting, the last thing the stream received.
    final stopwatch = Stopwatch()..start();
    final cause = await nativeCause(responses.moveNext());
    expect(cause.platformCode, readIdleTimeoutCode, reason: '$cause');
    expect(cause.failure, NativeHttpFailure.other, reason: '$cause');
    expect(stopwatch.elapsed, greaterThan(timeout * 0.5));
    expect(stopwatch.elapsed, lessThan(timeout + const Duration(seconds: 2)));
    await requests.close();
  }, timeout: http2CaseTimeout);

  testCase('an HTTP/2 stream that keeps receiving outlives its read-idle timeout', (_) async {
    if (skipUnlessAdmin()) {
      return;
    }
    const timeout = Duration(seconds: 1);
    final h2 = await harnessOverHttp2(readIdleTimeout: timeout);
    final (requests, responses) = await openQuietConverse(h2);
    // Three times the timeout in all, but never more than 0.6 of it between replies.
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(timeout * 0.6);
      requests.add(ConverseRequest(sentence: 'ping $i'));
      expect(await responses.moveNext(), isTrue);
      expect(responses.current.sentence, 'echo: ping $i');
    }
    requests.add(ConverseRequest(sentence: 'bye'));
    expect(await responses.moveNext(), isTrue);
    expect(await responses.moveNext(), isFalse);
    await requests.close();
  }, timeout: http2CaseTimeout);

  testCase('a dead HTTP/2 connection is reused until a call runs out of time on it', (_) async {
    // Nothing notices the dead connection by itself; with evictOnDeadline, the first call to run out of time, here on
    // its deadline, moves the client off it.
    if (skipUnlessAdmin()) {
      return;
    }
    final h2 = await harnessOverHttp2(deadlineStep: const Duration(seconds: 1), evictOnDeadline: true);
    final (requests, responses) = await openQuietConverse(h2);
    final deadAddr = h2.remoteAddrs.last;
    await admin('/freeze?for=60s&path=tcp');

    requests.add(ConverseRequest(sentence: 'anyone?'));
    final reply = responses.moveNext();
    await expectLater(reply.timeout(const Duration(seconds: 3)), throwsA(isA<TimeoutException>()));
    // A new call goes to the same pooled connection, and waits until its deadline.
    await expectLater(
      h2.eliza.say(SayRequest(sentence: 'hi'), signal: TimeoutSignal(const Duration(seconds: 2))),
      throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.deadlineExceeded)),
    );
    // The server's deadline_exceeded never came, so the next call dials a new connection.
    final res = await h2.eliza.say(
      SayRequest(sentence: 'after'),
      signal: TimeoutSignal(const Duration(seconds: 8)),
      onHeader: h2.recordHeaders,
    );
    expect(res.sentence, 'say: after');
    expect(h2.remoteAddrs.last, isNot(deadAddr));
    unawaited(reply.then((_) {}, onError: (_) {}));
    await requests.close();
  }, timeout: http2CaseTimeout);

  testCase('the server answers a deadline a step early, and the connection is kept', (_) async {
    // With deadlineStep, the server gets a deadline a second shorter than the client's, so its deadline_exceeded ends
    // the call before the client's own deadline fires, and shows the connection is alive.
    if (skipUnlessAdmin()) {
      return;
    }
    final h2 = await harnessOverHttp2(deadlineStep: const Duration(seconds: 1), evictOnDeadline: true);
    final liveAddr = h2.remoteAddrs.last;
    final stopwatch = Stopwatch()..start();
    await expectLater(
      h2.eliza.say(SayRequest(sentence: 'sleep:5000'), signal: TimeoutSignal(const Duration(seconds: 3))),
      throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.deadlineExceeded)),
    );
    // The server's 2 s, not the client's 3 s.
    expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 2800)));
    await h2.eliza.say(SayRequest(sentence: 'after'), onHeader: h2.recordHeaders);
    expect(h2.remoteAddrs.last, liveAddr);
  }, timeout: http2CaseTimeout);

  testCase('a read-idle timeout keeps a connection another call is still receiving on', (_) async {
    // The quiet stream's timeout says nothing about the connection while the busy one keeps hearing from the server.
    if (skipUnlessAdmin()) {
      return;
    }
    const timeout = Duration(seconds: 1);
    final h2 = await harnessOverHttp2(readIdleTimeout: timeout);
    final (quietRequests, quiet) = await openQuietConverse(h2);
    final liveAddr = h2.remoteAddrs.last;
    final (busyRequests, busy) = await openQuietConverse(h2);
    expect(h2.remoteAddrs.last, liveAddr);

    final quietFailure = nativeCause(quiet.moveNext());
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(timeout * 0.3);
      busyRequests.add(ConverseRequest(sentence: 'ping $i'));
      expect(await busy.moveNext(), isTrue);
    }
    expect((await quietFailure).platformCode, readIdleTimeoutCode);

    await h2.eliza.say(SayRequest(sentence: 'after'), onHeader: h2.recordHeaders);
    expect(h2.remoteAddrs.last, liveAddr);
    busyRequests.add(ConverseRequest(sentence: 'bye'));
    expect(await busy.moveNext(), isTrue);
    await busyRequests.close();
    await quietRequests.close();
  }, timeout: http2CaseTimeout);

  testCase('a read-idle timeout notices a dead HTTP/2 connection, and the next call dials a new one', (_) async {
    if (skipUnlessAdmin()) {
      return;
    }
    const timeout = Duration(seconds: 2);
    final h2 = await harnessOverHttp2(readIdleTimeout: timeout);
    final (requests, responses) = await openQuietConverse(h2);
    await admin('/freeze?for=60s&path=tcp');

    final deadAddr = h2.remoteAddrs.last;
    requests.add(ConverseRequest(sentence: 'anyone?'));
    final stopwatch = Stopwatch()..start();
    final cause = await nativeCause(responses.moveNext());
    expect(cause.platformCode, readIdleTimeoutCode, reason: '$cause');
    expect(stopwatch.elapsed, lessThan(timeout + const Duration(seconds: 2)));
    await requests.close();

    // The frozen connection is still open, so this only works on a new one.
    final res = await h2.eliza.say(
      SayRequest(sentence: 'after'),
      signal: TimeoutSignal(const Duration(seconds: 8)),
      onHeader: h2.recordHeaders,
    );
    expect(res.sentence, 'say: after');
    expect(h2.serverProtocols.last, 'HTTP/2.0');
    expect(h2.remoteAddrs.last, isNot(deadAddr));
  }, timeout: http2CaseTimeout);

  testCase('a dead HTTP/3 path fails an open stream', (_) async {
    if (skipUnlessHttp3()) {
      return;
    }
    final h3 = await harnessNegotiating('HTTP/3.0');
    final (requests, responses) = await openQuietConverse(h3);
    expect(h3.serverProtocols.last, 'HTTP/3.0');
    addTearDown(() => admin('/unfreeze'));
    await admin('/freeze?for=60s');

    final stopwatch = Stopwatch()..start();
    await expectLater(
      responses.moveNext(),
      throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.unavailable)),
    );
    // QUIC uses the smaller of the two endpoints' idle timeouts, so the server's bounds the client's. On the iOS 18.4
    // simulator a 3 s server value was detected in 2.98 s.
    expect(stopwatch.elapsed, lessThan(serverMaxIdle + const Duration(seconds: 2)));
    await requests.close();
  }, timeout: http3CaseTimeout);
  // 0-RTT: a client that reached the server before resumes the TLS session on its next connection, and sends GET
  // requests in its first packet. What matters is a reconnect after a stream died with its path.
  // With [expectZeroRtt] false it only logs whether the new connection resumed and accepted 0-RTT.
  Future<void> expectReconnect(Harness h3, String deadAddr, {required bool expectZeroRtt}) async {
    // A GET (Say has no side effects), so the platform may send it in early data.
    final res = await h3.eliza.say(
      SayRequest(sentence: 'after'),
      signal: TimeoutSignal(const Duration(seconds: 8)),
      onHeader: h3.recordHeaders,
    );
    expect(res.sentence, 'say: after');
    debugPrint(
      'reconnect: ${h3.serverProtocols.last} from ${h3.remoteAddrs.last}, '
      'resumed ${h3.resumed.last}, 0-RTT ${h3.zeroRtt.last}',
    );
    expect(h3.serverProtocols.last, 'HTTP/3.0');
    expect(h3.remoteAddrs.last, isNot(deadAddr), reason: 'the reconnect is a new connection');
    if (expectZeroRtt) {
      expect(h3.resumed.last, 'true', reason: 'the new connection resumed the TLS session');
      expect(h3.zeroRtt.last, 'true', reason: 'the new connection accepted 0-RTT');
    }
  }

  testCase('after a dead HTTP/3 path fails a stream, the next GET reconnects with 0-RTT', (_) async {
    if (skipUnlessHttp3()) {
      return;
    }
    final h3 = await harnessNegotiating('HTTP/3.0', useHttpGet: true);
    final (requests, responses) = await openQuietConverse(h3);
    final deadAddr = h3.remoteAddrs.last;
    addTearDown(() => admin('/unfreeze'));
    await admin('/freeze?for=60s');
    // The QUIC idle timeout ends the stream. A timeout code (-1001 on iOS) would also evict the connection, which
    // moves the client to a fresh URLSession, so the code is logged.
    final cause = await nativeCause(responses.moveNext());
    debugPrint('dead HTTP/3 path ended the stream with ${cause.platformCode}: $cause');
    await requests.close();
    await admin('/unfreeze');
    await expectReconnect(h3, deadAddr, expectZeroRtt: true);
  }, timeout: http3CaseTimeout);

  testCase('after a read-idle timeout on a dead HTTP/3 path, the next GET reconnects', (_) async {
    // A read-idle timeout shorter than the QUIC idle timeout ends the stream first, and evicts the connection: the
    // client moves to a fresh URLSession or Cronet engine. Whether that one still resumes with 0-RTT is logged, not
    // checked: a Cronet engine keeps its TLS sessions to itself.
    if (skipUnlessHttp3()) {
      return;
    }
    final h3 = await harnessNegotiating(
      'HTTP/3.0',
      readIdleTimeout: serverMaxIdle - const Duration(seconds: 1),
      useHttpGet: true,
    );
    final (requests, responses) = await openQuietConverse(h3);
    final deadAddr = h3.remoteAddrs.last;
    addTearDown(() => admin('/unfreeze'));
    await admin('/freeze?for=60s');
    final cause = await nativeCause(responses.moveNext());
    expect(cause.platformCode, readIdleTimeoutCode, reason: '$cause');
    await requests.close();
    await admin('/unfreeze');
    await expectReconnect(h3, deadAddr, expectZeroRtt: false);
  }, timeout: http3CaseTimeout);
}
