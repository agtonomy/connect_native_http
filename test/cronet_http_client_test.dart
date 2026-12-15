import 'dart:async';

import 'package:connect_native_http/connect_native_http.dart';
import 'package:connect_native_http/src/cronet/cronet_http_client.dart';
import 'package:connectrpc/connect.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for ConnectNativeHttpPlugin.kt: records method calls and lets a test emit the plugin's events.
class FakePlugin {
  FakePlugin() {
    _messenger.setMockMethodCallHandler(cronetMethodChannel, (call) async {
      calls.add(call);
      await beforeReply?.call(call);
      if (refusing.contains(call.method)) {
        throw PlatformException(code: 'badArguments', message: '${call.method} refused');
      }
      return call.method == 'createEngine' ? 7 : null;
    });
    _messenger.setMockMethodCallHandler(MethodChannel(cronetEventChannel.name), (call) async => null);
  }

  final calls = <MethodCall>[];

  /// Runs before the plugin answers a method call, for events that overtake the reply.
  Future<void> Function(MethodCall call)? beforeReply;

  /// Methods the plugin answers with an error.
  final refusing = <String>{};

  TestDefaultBinaryMessenger get _messenger => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  List<MethodCall> callsTo(String method) => calls.where((c) => c.method == method).toList();

  int get lastCallId => callsTo('open').last.arguments['callId'] as int;

  Future<void> emit(Map<String, Object?> event) async {
    await _messenger.handlePlatformMessage(
      cronetEventChannel.name,
      const StandardMethodCodec().encodeSuccessEnvelope(event),
      (_) {},
    );
  }

  Future<void> headers(int callId, {String protocol = 'quic/1+spdy/3', Object? setupMs}) => emit({
    'callId': callId,
    'type': 'headers',
    'status': 200,
    'protocol': protocol,
    'setupMs': setupMs,
    'headers': [
      ['content-type', 'application/connect+proto'],
    ],
  });

  Future<void> data(int callId, List<int> bytes) =>
      emit({'callId': callId, 'type': 'data', 'data': Uint8List.fromList(bytes)});

  Future<void> failed(int callId, {required bool streamReady, int? internalErrorCode}) => emit({
    'callId': callId,
    'type': 'failed',
    'streamReady': streamReady,
    'message': 'net::ERR',
    'internalErrorCode': internalErrorCode,
  });
}

/// Lets queued microtasks and platform-channel replies run.
Future<void> settle() => Future<void>.delayed(Duration.zero);

HttpRequest request(Stream<Uint8List>? body, {AbortSignal? signal}) => HttpRequest(
  'https://example.test/svc/Method',
  'POST',
  Headers()..add('content-type', 'application/proto'),
  body,
  signal,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakePlugin plugin;
  late CronetHttpClient client;
  final responses = <NativeHttpResponseInfo>[];

  setUp(() async {
    plugin = FakePlugin();
    responses.clear();
    client = await CronetHttpClient.create(
      NativeHttpConfig(http3Origins: {Uri.parse('https://example.test:443')}, onResponse: responses.add),
    );
  });

  test('creates the engine with a QUIC hint per HTTP/3 origin and the default idle timeout', () {
    final args = plugin.callsTo('createEngine').single.arguments as Map;
    expect(args['quicHints'], [
      ['example.test', 443],
    ]);
    expect(args['quicIdleTimeoutSeconds'], isNull);
  });

  test('passes the QUIC idle timeout in whole seconds', () async {
    await CronetHttpClient.create(const NativeHttpConfig(quicIdleTimeout: Duration(seconds: 4)));
    expect(plugin.callsTo('createEngine').last.arguments['quicIdleTimeoutSeconds'], 4);
  });

  test('rejects an idle timeout Cronet cannot express', () async {
    await expectLater(
      CronetHttpClient.create(const NativeHttpConfig(quicIdleTimeout: Duration(milliseconds: 500))),
      throwsArgumentError,
    );
  });

  test('opens the stream, then sends each body chunk and the end, in order', () async {
    final response = client.httpClient(
      request(
        Stream.fromIterable([
          Uint8List.fromList([1]),
          Uint8List.fromList([2]),
        ]),
      ),
    );
    await settle();
    await settle();
    final id = plugin.lastCallId;
    final open = plugin.callsTo('open').single.arguments as Map;
    expect(open['engineId'], 7);
    expect(open['url'], 'https://example.test/svc/Method');
    expect(open['headers'], [
      ['content-type', 'application/proto'],
    ]);
    expect(plugin.calls.map((c) => c.method).skip(1), ['open', 'write', 'write', 'end']);
    expect(plugin.callsTo('write').map((c) => (c.arguments as Map)['data']), [
      [1],
      [2],
    ]);
    await plugin.headers(id);
    await response;
  });

  test('response headers and body arrive while the request body is still open', () async {
    final requestBody = StreamController<Uint8List>();
    final responseFuture = client.httpClient(request(requestBody.stream));
    await settle();
    final id = plugin.lastCallId;

    await plugin.headers(id);
    final response = await responseFuture;
    expect(response.status, 200);
    expect(response.header.get('content-type'), ['application/connect+proto']);

    final received = <List<int>>[];
    response.body.listen(received.add);
    await plugin.data(id, [9, 9]);
    await settle();
    expect(received, [
      [9, 9],
    ]);
    expect(plugin.callsTo('end'), isEmpty, reason: 'the request side is still open');

    requestBody.add(Uint8List.fromList([5]));
    await requestBody.close();
    await settle();
    await settle();
    expect(plugin.callsTo('write').single.arguments['data'], [5]);
    expect(plugin.callsTo('end'), hasLength(1));
  });

  test('reports the negotiated protocol for each response', () async {
    final responseFuture = client.httpClient(request(null));
    await settle();
    await plugin.headers(plugin.lastCallId, protocol: 'h2');
    await responseFuture;
    expect(responses.single.protocol, 'h2');
    expect(responses.single.url, Uri.parse('https://example.test/svc/Method'));
    expect(responses.single.setup, isNull);
  });

  test('reports how long each call took to get its connection, with its response', () async {
    final responseFuture = client.httpClient(request(null));
    await settle();
    await plugin.headers(plugin.lastCallId, setupMs: 182.25);
    await responseFuture;
    expect(responses.single.setup, const Duration(microseconds: 182250));
  });

  test('trailers are filled in before the body completes', () async {
    final responseFuture = client.httpClient(request(null));
    await settle();
    final id = plugin.lastCallId;
    await plugin.headers(id);
    final response = await responseFuture;
    final done = response.body.toList();
    await plugin.emit({
      'callId': id,
      'type': 'trailers',
      'headers': [
        ['grpc-status', '0'],
      ],
    });
    await plugin.emit({'callId': id, 'type': 'done'});
    await done;
    expect(response.trailer.get('grpc-status'), ['0']);
  });

  Future<NativeHttpException> failureCause(Future<HttpResponse> response) async {
    try {
      await response;
    } on ConnectException catch (e) {
      expect(e.code, Code.unavailable);
      return e.cause! as NativeHttpException;
    }
    fail('expected the call to fail');
  }

  test('a failure before the stream was ready is notSent', () async {
    final response = client.httpClient(request(null));
    await settle();
    await plugin.failed(plugin.lastCallId, streamReady: false, internalErrorCode: -102);
    final cause = await failureCause(response);
    expect(cause.failure, NativeHttpFailure.notSent);
    expect(cause.requestNeverSent, isTrue);
    expect(cause.platformCode, -102);
  });

  test('a failure that overtakes the open reply fails the call, and is not reported as unhandled', () async {
    plugin.beforeReply = (call) async {
      if (call.method == 'open') {
        await plugin.failed((call.arguments as Map)['callId'] as int, streamReady: false, internalErrorCode: -102);
        await settle();
      }
    };
    final cause = await failureCause(client.httpClient(request(null)));
    expect(cause.failure, NativeHttpFailure.notSent);
  });

  test('a certificate error is untrusted', () async {
    final response = client.httpClient(request(null));
    await settle();
    await plugin.failed(plugin.lastCallId, streamReady: false, internalErrorCode: -202);
    expect((await failureCause(response)).failure, NativeHttpFailure.untrusted);
  });

  test('a failure after the stream was ready may have reached the server', () async {
    final response = client.httpClient(request(null));
    await settle();
    await plugin.failed(plugin.lastCallId, streamReady: true, internalErrorCode: -101);
    final cause = await failureCause(response);
    expect(cause.failure, NativeHttpFailure.other);
    expect(cause.requestNeverSent, isFalse);
  });

  test('a failure after the headers errors the response body', () async {
    final responseFuture = client.httpClient(request(null));
    await settle();
    final id = plugin.lastCallId;
    await plugin.headers(id);
    final response = await responseFuture;
    final body = response.body.toList();
    await plugin.failed(id, streamReady: true, internalErrorCode: -101);
    await expectLater(body, throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.unavailable)));
  });

  test("the signal cancels the native stream and the call fails with the signal's error", () async {
    final signal = CancelableSignal();
    final response = client.httpClient(request(StreamController<Uint8List>().stream, signal: signal));
    await settle();
    final id = plugin.lastCallId;
    signal.cancel('stop');
    await settle();
    expect(plugin.callsTo('cancel').single.arguments['callId'], id);
    await plugin.emit({'callId': id, 'type': 'canceled'});
    await expectLater(response, throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.canceled)));
  });

  group('deadlines', () {
    Future<Map<Object?, Object?>> cancelAfterDeadline(NativeHttpClient client) async {
      final signal = TimeoutSignal(const Duration(milliseconds: 10));
      final response = client.httpClient(request(StreamController<Uint8List>().stream, signal: signal));
      await settle();
      final id = plugin.lastCallId;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final cancel = plugin.callsTo('cancel').single.arguments as Map;
      expect(cancel['callId'], id);
      await plugin.emit({'callId': id, 'type': 'canceled'});
      await expectLater(
        response,
        throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.deadlineExceeded)),
      );
      return cancel;
    }

    Future<String?> sentTimeout(NativeHttpClient client, String timeout) async {
      final headers = Headers()
        ..add('content-type', 'application/proto')
        ..add('connect-timeout-ms', timeout);
      final req = HttpRequest('https://example.test/svc/Method', 'POST', headers, null, null);
      unawaited(client.httpClient(req).then((_) {}, onError: (_) {}));
      await settle();
      final pairs = (plugin.callsTo('open').last.arguments as Map)['headers'] as List;
      return pairs.cast<List<Object?>>().firstWhere((pair) => pair[0] == 'connect-timeout-ms')[1] as String?;
    }

    test('by default a deadline cancels the stream and leaves its connection alone', () async {
      expect((await cancelAfterDeadline(client)).containsKey('evictConnection'), isFalse);
    });

    test("with evictOnDeadline, a deadline asks the plugin to leave the call's connection", () async {
      final evicting = await CronetHttpClient.create(const NativeHttpConfig(evictOnDeadline: true));
      expect((await cancelAfterDeadline(evicting))['evictConnection'], isTrue);
    });

    test('a call still receiving within the server\'s head start does not evict', () async {
      final both = await CronetHttpClient.create(
        const NativeHttpConfig(deadlineStep: Duration(seconds: 1), evictOnDeadline: true),
      );
      Future<Map<Object?, Object?>> cancelArgs({required bool receiveLate}) async {
        plugin.calls.clear();
        // 400 ms: the server gets 200 ms, half, so its head start is 200 ms.
        final headers = Headers()
          ..add('content-type', 'application/proto')
          ..add('connect-timeout-ms', '400');
        final req = HttpRequest(
          'https://example.test/svc/Method',
          'POST',
          headers,
          StreamController<Uint8List>().stream,
          TimeoutSignal(const Duration(milliseconds: 400)),
        );
        final response = both.httpClient(req);
        await settle();
        final id = plugin.lastCallId;
        if (receiveLate) {
          await Future<void>.delayed(const Duration(milliseconds: 330));
          await plugin.headers(id);
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final cancel = plugin.callsTo('cancel').single.arguments as Map;
        await plugin.emit({'callId': id, 'type': 'canceled'});
        await response.then((r) => r.body.drain<void>()).catchError((_) {});
        return cancel;
      }

      expect((await cancelArgs(receiveLate: false))['evictConnection'], isTrue);
      expect((await cancelArgs(receiveLate: true)).containsKey('evictConnection'), isFalse);
    });

    test('a signal that is not a deadline leaves the connection alone', () async {
      final evicting = await CronetHttpClient.create(const NativeHttpConfig(evictOnDeadline: true));
      final signal = CancelableSignal();
      unawaited(evicting.httpClient(request(null, signal: signal)).then((_) {}, onError: (_) {}));
      await settle();
      signal.cancel('stop');
      await settle();
      expect((plugin.callsTo('cancel').single.arguments as Map).containsKey('evictConnection'), isFalse);
    });

    test('by default the server gets the deadline as it is', () async {
      expect(await sentTimeout(client, '5000'), '5000');
    });

    test("with deadlineStep, the server's deadline is a step shorter than the client's", () async {
      final stepping = await CronetHttpClient.create(const NativeHttpConfig(deadlineStep: Duration(seconds: 1)));
      expect(await sentTimeout(stepping, '5000'), '4000');
      // Under two steps, half: the server never gets zero.
      expect(await sentTimeout(stepping, '1500'), '750');
      expect(await sentTimeout(stepping, '1'), '1');
      expect(await sentTimeout(stepping, 'soon'), 'soon');
    });

    test('a negative step is refused', () async {
      await expectLater(
        CronetHttpClient.create(const NativeHttpConfig(deadlineStep: Duration(seconds: -1))),
        throwsArgumentError,
      );
    });
  });

  test('cancelling the response body cancels the native stream', () async {
    final responseFuture = client.httpClient(request(null));
    await settle();
    final id = plugin.lastCallId;
    await plugin.headers(id);
    final response = await responseFuture;
    final subscription = response.body.listen((_) {});
    await subscription.cancel();
    await settle();
    expect(plugin.callsTo('cancel').single.arguments['callId'], id);
  });

  test('stops sending the request body once the server has finished the call', () async {
    final requestBody = StreamController<Uint8List>();
    final responseFuture = client.httpClient(request(requestBody.stream));
    await settle();
    final id = plugin.lastCallId;
    await plugin.headers(id);
    (await responseFuture).body.listen((_) {});
    await plugin.emit({'callId': id, 'type': 'done'});
    requestBody.add(Uint8List.fromList([1]));
    await requestBody.close();
    await settle();
    await settle();
    expect(plugin.callsTo('write'), isEmpty);
    expect(plugin.callsTo('end'), isEmpty);
  });

  test('the response ends when the server finishes, while the request side is still open', () async {
    final requestBody = StreamController<Uint8List>();
    final responseFuture = client.httpClient(request(requestBody.stream));
    await settle();
    final id = plugin.lastCallId;
    await plugin.headers(id);
    final body = (await responseFuture).body.toList();
    await plugin.data(id, [1]);
    await plugin.emit({'callId': id, 'type': 'responseComplete'});
    expect(await body.timeout(const Duration(seconds: 1)), [
      [1],
    ]);

    // The plugin ended the request side itself, so later request messages go nowhere.
    requestBody.add(Uint8List.fromList([2]));
    await requestBody.close();
    await settle();
    await settle();
    expect(plugin.callsTo('write'), isEmpty);
    expect(plugin.callsTo('end'), isEmpty);
    expect(plugin.callsTo('cancel'), isEmpty);

    // Cronet's own success arrives once both sides are closed, and changes nothing.
    await plugin.emit({'callId': id, 'type': 'done'});
  });

  group('read-idle timeout', () {
    Future<Map<Object?, Object?>> openArgs(NativeHttpClient client) async {
      unawaited(client.httpClient(request(null)).then((_) {}, onError: (_) {}));
      await settle();
      return plugin.callsTo('open').last.arguments as Map;
    }

    test('is off unless configured', () async {
      expect((await openArgs(client))['readIdleTimeoutMs'], isNull);
    });

    test('applies to every call of a client configured with it', () async {
      final configured = await CronetHttpClient.create(const NativeHttpConfig(readIdleTimeout: Duration(seconds: 3)));
      expect((await openArgs(configured))['readIdleTimeoutMs'], 3000);
      expect((await openArgs(configured))['readIdleTimeoutMs'], 3000);
    });

    test('zero is none', () async {
      final configured = await CronetHttpClient.create(const NativeHttpConfig(readIdleTimeout: Duration.zero));
      expect((await openArgs(configured))['readIdleTimeoutMs'], isNull);
    });

    test('rounds up to whole milliseconds', () async {
      final configured = await CronetHttpClient.create(
        const NativeHttpConfig(readIdleTimeout: Duration(microseconds: 1)),
      );
      expect((await openArgs(configured))['readIdleTimeoutMs'], 1);
    });

    test('a negative timeout is refused', () async {
      await expectLater(
        CronetHttpClient.create(const NativeHttpConfig(readIdleTimeout: Duration(seconds: -1))),
        throwsArgumentError,
      );
    });

    test('a timeout fails the call as unavailable, with the platform code', () async {
      final response = client.httpClient(request(null));
      await settle();
      await plugin.failed(plugin.lastCallId, streamReady: true, internalErrorCode: -7);
      final cause = await failureCause(response);
      expect(cause.platformCode, -7);
      expect(cause.failure, NativeHttpFailure.other);
    });
  });

  group('metrics', () {
    final reported = <NativeHttpCallMetrics>[];
    late CronetHttpClient measured;

    setUp(() async {
      reported.clear();
      measured = await CronetHttpClient.create(NativeHttpConfig(onMetrics: reported.add));
    });

    Map<String, Object?> metricsEvent(int callId) => {
      'callId': callId,
      'type': 'metrics',
      'protocol': 'quic/1+spdy/3',
      'reusedConnection': false,
      'connected': true,
      'durationMs': 240.5,
      'dnsMs': 12.5,
      'connectMs': 180,
      'tlsMs': null,
    };

    test('the engine reports them only when onMetrics is set', () {
      final engines = plugin.callsTo('createEngine');
      expect(engines.first.arguments['reportMetrics'], isFalse);
      expect(engines.last.arguments['reportMetrics'], isTrue);
    });

    test("a call's metrics reach onMetrics after its outcome", () async {
      final response = measured.httpClient(request(null));
      await settle();
      final id = plugin.lastCallId;
      await plugin.headers(id);
      await response;
      await plugin.emit({'callId': id, 'type': 'done'});
      await plugin.emit(metricsEvent(id));

      final metrics = reported.single;
      expect(metrics.url, Uri.parse('https://example.test/svc/Method'));
      expect(metrics.protocol, 'h3');
      expect(metrics.reusedConnection, isFalse);
      expect(metrics.dns, const Duration(microseconds: 12500));
      expect(metrics.connect, const Duration(milliseconds: 180));
      expect(metrics.tls, isNull);
      expect(metrics.connected, isTrue);
      expect(metrics.duration, const Duration(microseconds: 240500));
    });

    test("a call's metrics reach onMetrics before its outcome, and the call carries on", () async {
      final response = measured.httpClient(request(null));
      await settle();
      final id = plugin.lastCallId;
      await plugin.emit(metricsEvent(id));
      await plugin.headers(id);
      expect((await response).status, 200);
      expect(reported, hasLength(1));
    });

    test('a failed call still gets its metrics', () async {
      final response = measured.httpClient(request(null));
      await settle();
      final id = plugin.lastCallId;
      await plugin.failed(id, streamReady: false);
      await expectLater(response, throwsA(isA<ConnectException>()));
      await plugin.emit({
        'callId': id,
        'type': 'metrics',
        'protocol': null,
        'reusedConnection': false,
        'connected': false,
        'durationMs': 5000,
      });
      expect(reported.single.protocol, isNull);
      expect(reported.single.connect, isNull);
      expect(reported.single.connected, isFalse);
      expect(reported.single.duration, const Duration(seconds: 5));
    });

    test('a second report for the same call, or one for an unknown call, is ignored', () async {
      final response = measured.httpClient(request(null));
      await settle();
      final id = plugin.lastCallId;
      await plugin.emit(metricsEvent(id));
      await plugin.emit(metricsEvent(id));
      await plugin.emit(metricsEvent(id + 1000));
      expect(reported, hasLength(1));
      await plugin.headers(id);
      await response;
    });

    test('a client without onMetrics ignores the events', () async {
      final response = client.httpClient(request(null));
      await settle();
      await plugin.emit(metricsEvent(plugin.lastCallId));
      await plugin.headers(plugin.lastCallId);
      await response;
      expect(reported, isEmpty);
    });
  });

  test('normalizeProtocol', () {
    expect(normalizeProtocol('h3'), 'h3');
    expect(normalizeProtocol('h3-29'), 'h3');
    expect(normalizeProtocol('quic/1+spdy/3'), 'h3');
    expect(normalizeProtocol('h2'), 'h2');
    expect(normalizeProtocol('HTTP/1.1'), 'http/1.1');
    expect(normalizeProtocol('unknown'), isNull);
    expect(normalizeProtocol(''), isNull);
    expect(normalizeProtocol(null), isNull);
  });

  test('close shuts the engine down', () async {
    await client.close();
    expect(plugin.callsTo('shutdownEngine').single.arguments['engineId'], 7);
  });

  group('errors end the call they concern, and nothing else', () {
    final reported = <FlutterErrorDetails>[];
    late FlutterExceptionHandler? previousOnError;

    setUp(() {
      reported.clear();
      previousOnError = FlutterError.onError;
      FlutterError.onError = reported.add;
    });

    tearDown(() => FlutterError.onError = previousOnError);

    Future<void> expectSayWorks() async {
      final response = client.httpClient(request(null));
      await settle();
      await plugin.headers(plugin.lastCallId);
      expect((await response).status, 200);
    }

    test('an onResponse callback that throws is reported, and the call goes on', () async {
      final throwing = await CronetHttpClient.create(NativeHttpConfig(onResponse: (_) => throw StateError('oops')));
      final responseFuture = throwing.httpClient(request(null));
      await settle();
      await plugin.headers(plugin.lastCallId);
      final response = await responseFuture.timeout(const Duration(seconds: 1));
      expect(response.status, 200);
      expect(reported.single.exception, isA<StateError>());
    });

    test('an onMetrics callback that throws is reported, and other calls carry on', () async {
      final throwing = await CronetHttpClient.create(NativeHttpConfig(onMetrics: (_) => throw StateError('oops')));
      final response = throwing.httpClient(request(null));
      await settle();
      final id = plugin.lastCallId;
      await plugin.headers(id);
      await response;
      await plugin.emit({'callId': id, 'type': 'metrics'});
      expect(reported.single.exception, isA<StateError>());
      await expectSayWorks();
    });

    test('a malformed metrics event is reported, and the call carries on', () async {
      final measured = await CronetHttpClient.create(NativeHttpConfig(onMetrics: (_) {}));
      final response = measured.httpClient(request(null));
      await settle();
      final id = plugin.lastCallId;
      await plugin.emit({'callId': id, 'type': 'metrics', 'reusedConnection': 'yes'});
      expect(reported, hasLength(1));
      await plugin.headers(id);
      expect((await response).status, 200);
    });

    test('a plugin that refuses to open the call fails it as never sent', () async {
      plugin.refusing.add('open');
      final cause = await failureCause(client.httpClient(request(Stream.value(Uint8List.fromList([1])))));
      expect(cause.failure, NativeHttpFailure.notSent);
      expect(cause.message, contains('open refused'));
      await settle();
      expect(plugin.callsTo('write'), isEmpty);
      plugin.refusing.clear();
      await expectSayWorks();
    });

    test('a plugin that refuses a chunk cancels the call', () async {
      plugin.refusing.add('write');
      final response = client.httpClient(request(Stream.value(Uint8List.fromList([1]))));
      await settle();
      await settle();
      final id = plugin.lastCallId;
      expect(plugin.callsTo('cancel').single.arguments['callId'], id);
      await plugin.emit({'callId': id, 'type': 'canceled'});
      await expectLater(response, throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.internal)));
    });

    test('a cancel the plugin refuses still ends the call', () async {
      plugin.refusing.add('cancel');
      final signal = CancelableSignal();
      final response = client.httpClient(request(StreamController<Uint8List>().stream, signal: signal));
      await settle();
      signal.cancel('stop');
      await expectLater(
        response.timeout(const Duration(seconds: 1)),
        throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.canceled)),
      );
      expect(reported.single.exception, isA<PlatformException>());
    });

    test('a malformed event fails its own call, and other calls carry on', () async {
      final other = client.httpClient(request(null));
      await settle();
      final otherId = plugin.lastCallId;

      final broken = client.httpClient(request(null));
      await settle();
      final brokenId = plugin.lastCallId;
      await plugin.emit({'callId': brokenId, 'type': 'headers', 'status': 'two hundred', 'headers': <Object>[]});
      await expectLater(broken, throwsA(isA<ConnectException>().having((e) => e.code, 'code', Code.internal)));
      await settle();
      expect(plugin.callsTo('cancel').single.arguments['callId'], brokenId);
      expect(reported, hasLength(1));

      await plugin.headers(otherId);
      expect((await other).status, 200);
    });

    test('an event that names no call is reported and ignored', () async {
      await plugin.emit({'type': 'data'});
      expect(reported, hasLength(1));
      await expectSayWorks();
    });
  });
}
