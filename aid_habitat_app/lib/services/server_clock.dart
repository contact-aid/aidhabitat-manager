/// Device clock corrected by the offset measured against the API server.
///
/// Sync decisions compare the real edit time of a value across devices
/// (iPad, web). A device clock that is a few minutes off would otherwise
/// decide which edit wins. Each API response that carries `serverTime`
/// refreshes the offset; the round trip with the smallest latency is the
/// most trustworthy sample, so a slow response never replaces a better one
/// unless the previous sample is old.
class ServerClock {
  ServerClock._();

  static final ServerClock instance = ServerClock._();

  /// Responses slower than this are not precise enough to measure an offset.
  static const Duration maxUsableRoundTrip = Duration(seconds: 10);

  /// A sample older than this is replaced even by a less precise one, so a
  /// clock change on the device (sleep, manual change) is picked up.
  static const Duration sampleLifetime = Duration(minutes: 10);

  Duration _offset = Duration.zero;
  Duration? _bestRoundTrip;
  DateTime? _sampledAt;

  Duration get offset => _offset;

  /// Records one measurement. [requestStartedAt] and [responseReceivedAt]
  /// are device times around the request; [serverTimeIso] is the time the
  /// server wrote in its response.
  void recordSample({
    required String? serverTimeIso,
    required DateTime requestStartedAt,
    required DateTime responseReceivedAt,
  }) {
    final serverTime = DateTime.tryParse(serverTimeIso ?? '');
    if (serverTime == null) return;
    final roundTrip = responseReceivedAt.difference(requestStartedAt);
    if (roundTrip.isNegative || roundTrip > maxUsableRoundTrip) return;
    final sampledAt = responseReceivedAt;
    final stale =
        _sampledAt == null ||
        sampledAt.difference(_sampledAt!).abs() > sampleLifetime;
    if (!stale && _bestRoundTrip != null && roundTrip > _bestRoundTrip!) {
      return;
    }
    final midpoint = requestStartedAt.add(roundTrip ~/ 2);
    _offset = serverTime.toUtc().difference(midpoint.toUtc());
    _bestRoundTrip = roundTrip;
    _sampledAt = sampledAt;
  }

  /// Current time on the server's clock, in UTC.
  DateTime now() => DateTime.now().toUtc().add(_offset);

  String nowIso() => now().toIso8601String();

  /// Test hook.
  void reset() {
    _offset = Duration.zero;
    _bestRoundTrip = null;
    _sampledAt = null;
  }
}
