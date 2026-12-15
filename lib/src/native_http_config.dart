/// What a [NativeHttpClient] learned about one response.
final class NativeHttpResponseInfo {
  const NativeHttpResponseInfo({required this.url, required this.protocol, this.setup});

  /// Builds the info from a plugin's `headers` event.
  factory NativeHttpResponseInfo.fromEvent(Uri url, Map<String, Object?> event) => NativeHttpResponseInfo(
    url: url,
    protocol: event['protocol'] as String?,
    setup: _milliseconds(event['setupMs']),
  );

  final Uri url;

  /// The protocol the platform negotiated, as the platform names it: Cronet reports `h2` or `quic/1+spdy/3` (HTTP/3),
  /// and the iOS client with [NativeHttpConfig.enableDatagrams] always `h3`. `null` when the platform does not expose
  /// it, as with URLSession.
  final String? protocol;

  /// How long the call took to get a connection that carried its request, from when it started: near zero on a
  /// connection already open, and the DNS lookup and the TCP and TLS or QUIC handshakes on a new one. Cronet measures
  /// to when the stream is ready; URLSession to when the first request body bytes go out, so a call that sends nothing
  /// for a while after it starts reads as slow to set up. Either way, a call that got its response first is measured to
  /// the response. `null` when the platform did not say.
  final Duration? setup;
}

Duration? _milliseconds(Object? ms) => switch (ms) {
  final num ms when ms >= 0 => Duration(microseconds: (ms * 1000).round()),
  _ => null,
};

/// How one call's connection was set up, as the platform reported it once the call ended. See
/// [NativeHttpConfig.onMetrics].
final class NativeHttpCallMetrics {
  const NativeHttpCallMetrics({
    required this.url,
    this.protocol,
    this.reusedConnection,
    this.dns,
    this.connect,
    this.tls,
    this.connected,
    this.duration,
  });

  /// Builds metrics from a plugin's `metrics` event.
  factory NativeHttpCallMetrics.fromEvent(Uri url, Map<String, Object?> event) => NativeHttpCallMetrics(
    url: url,
    protocol: normalizeProtocol(event['protocol'] as String?),
    reusedConnection: event['reusedConnection'] as bool?,
    dns: _milliseconds(event['dnsMs']),
    connect: _milliseconds(event['connectMs']),
    tls: _milliseconds(event['tlsMs']),
    connected: event['connected'] as bool?,
    duration: _milliseconds(event['durationMs']),
  );

  final Uri url;

  /// The protocol the call went over: `h3`, `h2` or `http/1.1`, whatever the platform calls it (see
  /// [normalizeProtocol]). `null` when the platform did not say, as for a call that failed before it had a connection.
  final String? protocol;

  /// Whether the call went over a connection that was already open. `null` when the platform did not say.
  final bool? reusedConnection;

  /// The DNS lookup the call made. `null` when it made none, as on a reused connection, or the platform did not say.
  final Duration? dns;

  /// Setting up the call's connection: the TCP and TLS handshakes over HTTP/2, the QUIC handshake over HTTP/3. `null`
  /// when the call reused a connection, when the connect did not finish, or when the platform did not say.
  final Duration? connect;

  /// The TLS handshake, part of [connect]. `null` when there was none, as on a reused connection, or the platform
  /// did not say. Over HTTP/3 the platforms may report the QUIC handshake here, or nothing.
  final Duration? tls;

  /// Whether the call got a connection, new or reused. `false` for one that never did: its host refused or didn't
  /// answer, or the call failed or was canceled while connecting. Neither platform reports a connect that started and
  /// didn't finish, so [duration] is what tells a connect that hung from one refused at once. `null` when the
  /// platform did not say.
  final bool? connected;

  /// The whole call, from when it started to when it ended. `null` when the platform did not say.
  final Duration? duration;

  @override
  String toString() =>
      'NativeHttpCallMetrics($url, protocol: $protocol, reusedConnection: $reusedConnection, connected: $connected, '
      'duration: $duration, dns: $dns, connect: $connect, tls: $tls)';
}

/// The platform's name for a protocol, as `h3`, `h2` or `http/1.1`. Cronet reports HTTP/3 as `h3` or, on Google's
/// older QUIC, `quic/1+spdy/3`; URLSession as `h3`. Other names come back as they are, and an empty or `unknown` name
/// as `null`.
String? normalizeProtocol(String? name) {
  if (name == null) {
    return null;
  }
  final lower = name.toLowerCase();
  if (lower.isEmpty || lower == 'unknown') {
    return null;
  }
  if (lower.startsWith('h3') || lower.contains('quic')) {
    return 'h3';
  }
  return lower;
}

/// Configuration shared by both platform clients. Server certificates are checked against the platform's trust
/// store.
final class NativeHttpConfig {
  const NativeHttpConfig({
    this.http3Origins = const {},
    this.quicIdleTimeout,
    this.connectTimeout,
    this.readIdleTimeout,
    this.deadlineStep,
    this.evictOnDeadline = false,
    this.enableDatagrams = false,
    this.onResponse,
    this.onMetrics,
  });

  /// `https://host:port` origins to try HTTP/3 with from the first request, before an `Alt-Svc` response header has
  /// advertised it. Both platforms fall back to HTTP/2 over TCP on their own when QUIC fails.
  ///
  /// Set this for origins that serve HTTP/3. Without it, URLSession learns HTTP/3 from `Alt-Svc` but uses it only for
  /// a new connection, and a busy session keeps reusing its first HTTP/2 connection indefinitely.
  ///
  /// With [enableDatagrams] on iOS, the list is unused: every call goes over HTTP/3, to any origin, with no fallback to
  /// TCP.
  final Set<Uri> http3Origins;

  /// The QUIC idle timeout this client advertises, in whole seconds: how long an HTTP/3 connection may go without
  /// receiving a packet before it is closed and its calls fail. QUIC uses the smaller of the two endpoints' values,
  /// so this bounds how long a dead network path goes unnoticed, as long as the server pings more often than this.
  /// `null` keeps the platform default.
  ///
  /// On Android, Cronet takes whole seconds. On iOS it applies only with [enableDatagrams], and then any positive
  /// duration works, rounded up to the millisecond. URLSession exposes no QUIC settings, so without it only the
  /// server's advertised idle timeout applies.
  final Duration? quicIdleTimeout;

  /// How long a new connection may take to resolve its host and finish the QUIC handshake before its calls fail as
  /// never sent. `null` means 10 seconds. QUIC ignores ICMP errors, so an unreachable server is only noticed this way.
  ///
  /// iOS with [enableDatagrams] only. URLSession and Cronet have no setting; bound calls with deadlines instead.
  final Duration? connectTimeout;

  /// Fails each of this client's calls once it has received nothing from the server for this long. `null` or
  /// [Duration.zero] means none. Each call has its own timer in the platform client, so it also works on the HTTP/2
  /// fallback, where nothing else notices a dead connection.
  ///
  /// It applies to every call, so leave it off on a client that carries streams which go quiet for long, or use a
  /// second client for them. For per-call bounds use deadlines (connect-dart's `TimeoutSignal` or `DeadlineSignal`),
  /// with [evictOnDeadline] to move new calls off a dead connection.
  ///
  /// - **What resets it:** anything the call receives. It runs from when the call starts, so it also bounds the wait
  ///   for the response headers, and a unary call the server holds longer than this fails. A server stream that may go
  ///   quiet needs a longer timeout, or periodic messages.
  /// - **iOS:** `URLRequest.timeoutInterval`, or with [enableDatagrams] a timer in the bridge. Either fails the call
  ///   with `NSURLErrorTimedOut` (-1001).
  /// - **Android:** a timer in the bridge, which fails the call with `net::ERR_TIMED_OUT` (-7).
  /// - **The failure:** a `ConnectException` with code `unavailable`, whose cause is a [NativeHttpException] with
  ///   that `platformCode`.
  /// - **The connection:** if nothing has arrived from the call's origin, on any call, since the call last received
  ///   anything, the connection is taken to be dead. The client moves new calls to a fresh `URLSession`, a new QUIC
  ///   connection (iOS with [enableDatagrams]) or a fresh Cronet engine, so they dial a new connection, and lets the
  ///   calls already on the old one finish there.
  final Duration? readIdleTimeout;

  /// How much shorter a deadline the server gets than the call's own. connect-dart sends a call's deadline in
  /// `connect-timeout-ms`; with this set, the client sends that much less, or half the deadline when that is less, so
  /// the server never gets zero. `null` or [Duration.zero] sends the deadline as it is.
  ///
  /// A reachable server then times the call out first, and its `deadline_exceeded` arrives before the client's own
  /// deadline fires. So a deadline that does fire on the client means the server's answer never came, which is what
  /// makes [evictOnDeadline] reliable. Servers that call further services should take their own step off the deadline
  /// they pass on.
  final Duration? deadlineStep;

  /// Whether a call that hits its deadline on the client moves new calls off its connection, as a [readIdleTimeout]
  /// does: if nothing has arrived from the call's origin, on any call, since the call last received anything, new
  /// calls go to a fresh `URLSession`, a new QUIC connection (iOS with [enableDatagrams]) or a fresh Cronet engine.
  /// Calls already on the old connection are not canceled.
  ///
  /// Use it with [deadlineStep]. Without one, the server enforces the same deadline as the client, but its clock
  /// starts later, so on a healthy connection the client's deadline usually fires before the server's
  /// `deadline_exceeded` arrives, and the connection is evicted for nothing.
  final bool evictOnDeadline;

  /// Whether the client advertises HTTP datagram support to servers, so it can open datagram sessions
  /// ([NativeHttpClient.openDatagramSession]). Each connection then sends QUIC's `max_datagram_frame_size` transport
  /// parameter (RFC 9221) and HTTP/3's `SETTINGS_H3_DATAGRAM` (RFC 9297). Off by default.
  ///
  /// iOS 27 and later only. URLSession has no datagram API, so on iOS this swaps it for swift-nio-http3, with these
  /// differences:
  ///
  /// - Every call goes over HTTP/3. There is no HTTP/2 fallback, so a network that blocks UDP fails every call.
  /// - A rejected server certificate fails as `notSent` (`NSURLErrorSecureConnectionFailed`, -1200), not
  ///   `untrusted`: the QUIC stack doesn't say why a TLS handshake failed.
  /// - [quicIdleTimeout] and [connectTimeout] apply.
  /// - No connection metrics: [onMetrics] is never called, and [NativeHttpResponseInfo.setup] is `null`.
  ///
  /// On older iOS, [NativeHttpClient.create] throws a `PlatformException` with code `unsupported`. Cronet has no
  /// datagram API either, so Android ignores this, and [NativeHttpClient.openDatagramSession] throws
  /// [UnsupportedError] there.
  final bool enableDatagrams;

  /// Called with each response's headers, before its body is read. An exception it throws goes to
  /// `FlutterError.onError`, and the call goes on.
  final void Function(NativeHttpResponseInfo info)? onResponse;

  /// Called once for each call after it ends, successful or not, with how its connection was set up: the protocol, a
  /// reused connection or a new one, and the time a new one took. An exception it throws goes to
  /// `FlutterError.onError`.
  ///
  /// The platforms collect these only when this is set. They report them when the call ends: URLSession just before its
  /// outcome, Cronet just after. A report can go missing, such as for a call still running when its engine shuts down,
  /// so don't count calls with it.
  ///
  /// Not called on iOS with [enableDatagrams]: the swift-nio-http3 client collects no metrics. Nor for datagram
  /// sessions.
  final void Function(NativeHttpCallMetrics metrics)? onMetrics;
}
