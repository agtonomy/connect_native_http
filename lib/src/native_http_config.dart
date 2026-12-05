/// What a [NativeHttpClient] learned about one response.
final class NativeHttpResponseInfo {
  const NativeHttpResponseInfo({required this.url, required this.protocol});

  final Uri url;

  /// The protocol the platform negotiated, as the platform names it: Cronet reports `h2` or `quic/1+spdy/3` (HTTP/3).
  /// `null` when the platform does not expose it, as with URLSession.
  final String? protocol;
}

/// Configuration shared by both platform clients. Server certificates are checked against the platform's trust
/// store.
final class NativeHttpConfig {
  const NativeHttpConfig({
    this.http3Origins = const {},
    this.quicIdleTimeout,
    this.readIdleTimeout,
    this.deadlineStep,
    this.evictOnDeadline = false,
    this.earlyData = true,
    this.onResponse,
  });

  /// `https://host:port` origins to try HTTP/3 with from the first request, before an `Alt-Svc` response header has
  /// advertised it. Both platforms fall back to HTTP/2 over TCP on their own when QUIC fails.
  ///
  /// Set this for origins that serve HTTP/3. Without it, URLSession learns HTTP/3 from `Alt-Svc` but uses it only for
  /// a new connection, and a busy session keeps reusing its first HTTP/2 connection indefinitely.
  final Set<Uri> http3Origins;

  /// The QUIC idle timeout this client advertises, in whole seconds: how long an HTTP/3 connection may go without
  /// receiving a packet before it is closed and its calls fail. QUIC uses the smaller of the two endpoints' values,
  /// so this bounds how long a dead network path goes unnoticed, as long as the server pings more often than this.
  /// `null` keeps the platform default.
  ///
  /// Android only. URLSession exposes no QUIC settings, so on iOS only the server's advertised idle timeout applies.
  final Duration? quicIdleTimeout;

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
  /// - **iOS:** `URLRequest.timeoutInterval`. URLSession fails the task with `NSURLErrorTimedOut` (-1001).
  /// - **Android:** a timer in the bridge, which fails the call with `net::ERR_TIMED_OUT` (-7).
  /// - **The failure:** a `ConnectException` with code `unavailable`, whose cause is a [NativeHttpException] with
  ///   that `platformCode`.
  /// - **The connection:** over HTTP/2, if nothing has arrived from the call's origin, on any call, since the call last
  ///   received anything, the connection is taken to be dead. The client moves new calls to a fresh `URLSession` or
  ///   Cronet engine, so they dial a new connection, and lets the calls already on the old one finish there. Over
  ///   HTTP/3 nothing moves: QUIC's idle timeout closes a dead connection, and the next call dials a new one that
  ///   resumes the TLS session with 0-RTT (see [earlyData]). Until then new calls can still go out on the dead
  ///   connection, so the server's QUIC idle timeout should be short, with pings (README: "Dead connections").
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
  /// does: over HTTP/2, if nothing has arrived from the call's origin, on any call, since the call last received
  /// anything, new calls go to a fresh `URLSession` or Cronet engine. Calls already on the old connection are not
  /// canceled. Over HTTP/3 QUIC's idle timeout handles a dead connection instead.
  ///
  /// Use it with [deadlineStep]. Without one, the server enforces the same deadline as the client, but its clock
  /// starts later, so on a healthy connection the client's deadline usually fires before the server's
  /// `deadline_exceeded` arrives, and the connection is evicted for nothing.
  final bool evictOnDeadline;

  /// Whether a new HTTP/3 connection to a server this client has reached before may resume the earlier TLS session
  /// and carry its first requests in 0-RTT (TLS early data), saving the round trip of the handshake. This matters most
  /// when a connection dies, for example on a QUIC idle timeout, and the next call has to dial again.
  ///
  /// Only `GET` and `HEAD` requests go in early data, on both platforms: Connect unary calls with `useHttpGet` (for
  /// methods marked `NO_SIDE_EFFECTS`). Early data can be replayed, so the platforms don't send other methods in it,
  /// and a `POST`, which every stream is, waits for the handshake. The server must accept 0-RTT (in quic-go,
  /// `quic.Config.Allow0RTT`).
  ///
  /// - **iOS:** iOS 26 and later. Sets `URLSessionConfiguration.enablesEarlyData`, and `usesClassicLoadingMode` to
  ///   false, since only URLSession's newer loader sends early data. Earlier versions send none.
  /// - **Android:** Cronet's `QuicOptions.enableTlsZeroRtt`, which Cronet otherwise has on by default too.
  /// - **After a call runs out of time** on a read-idle timeout or a deadline, an HTTP/3 connection is not evicted, so
  ///   the client keeps its TLS sessions: once QUIC's idle timeout has closed a dead connection, the next call
  ///   resumes with 0-RTT. A fresh `URLSession` or Cronet engine would have none to resume.
  final bool earlyData;

  /// Called with each response's headers, before its body is read. An exception it throws goes to
  /// `FlutterError.onError`, and the call goes on.
  final void Function(NativeHttpResponseInfo info)? onResponse;
}
