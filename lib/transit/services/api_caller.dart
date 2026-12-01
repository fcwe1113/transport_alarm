import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:transport_alarm/transit/cancellation.dart';
import 'package:transport_alarm/settings/advanced_settings.dart';

/// One request in [ApiCaller.callBatch], identified by [key] in the result.
class BatchCallItem<K, T> {
  final K key;
  final String endpointName;
  final String url;
  final T Function(String rawJson) parseRaw;
  final bool forceRefresh;

  const BatchCallItem({
    required this.key,
    required this.endpointName,
    required this.url,
    required this.parseRaw,
    this.forceRefresh = false,
  });
}

/// What [ApiCaller.callBatch] fetched, and the keys that still failed after
/// every attempt. Items skipped as fresh are in neither.
class BatchCallResult<K, T> {
  final Map<K, T> results;
  final List<K> failedKeys;

  const BatchCallResult({required this.results, required this.failedKeys});
}

/// HTTP calls for provider data, with a per-endpoint fetch time kept in
/// preferences, so endpoints fetched recently are skipped on refresh.
class ApiCaller {
  static const requestTimeout = Duration(seconds: 20);
  /// For timetable archives, which servers can take a minute or more to
  /// start sending: BODS builds each region's file when it's asked for.
  static const archiveTimeout = Duration(minutes: 5);

  static String _fetchedKey(String providerCode, String endpointName) =>
      "${providerCode}_${endpointName}_last_fetched";

  /// Forgets when each of [providerCode]'s endpoints was fetched, so they're
  /// all fetched again next time, as when its region's data is deleted.
  static Future<void> forgetProvider(String providerCode) async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where(
      (key) => key.startsWith('${providerCode}_') && key.endsWith('_last_fetched'),
    );
    for (final key in keys.toList()) {
      await prefs.remove(key);
    }
  }

  /// A one-off GET, timing out after [requestTimeout].
  static Future<http.Response> get(Uri uri) =>
      _request((client) => client.get(uri));

  static Future<http.Response> head(Uri uri) =>
      _request((client) => client.head(uri));

  static Future<http.Response> _request(
    Future<http.Response> Function(http.Client client) send,
  ) async {
    final client = http.Client();
    try {
      return await send(client).timeout(requestTimeout);
    } finally {
      client.close();
    }
  }

  Future<bool> _isStale(
    String providerCode,
    String endpointName,
    Duration maxAge,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final lastMillis = prefs.getInt(_fetchedKey(providerCode, endpointName));
    if (lastMillis == null) return true;
    final last = DateTime.fromMillisecondsSinceEpoch(lastMillis);
    final age = DateTime.now().difference(last);
    return age.isNegative || age > maxAge;
  }

  Future<void> _markFetched(String providerCode, String endpointName) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      _fetchedKey(providerCode, endpointName),
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Fetches [url] and parses it, unless the endpoint was fetched within
  /// [maxAge] and [forceRefresh] is off; then it returns null, and the caller
  /// keeps the data it already has. Throws on a non-200 response.
  Future<T?> call<T>({
    required String providerCode,
    required String endpointName,
    required String url,
    required T Function(String rawJson) parseRaw,
    bool forceRefresh = false,
    Duration? maxAge,
  }) async {
    // An endpoint is fetched again once it's older than the refresh interval.
    final stale = forceRefresh ||
        await _isStale(providerCode, endpointName, maxAge ?? AdvancedSettings.refreshInterval);
    if (!stale) return null;

    final response = await get(Uri.parse(url));
    if (response.statusCode != 200) {
      throw Exception("$endpointName fetch failed: ${response.statusCode}");
    }

    final data = parseRaw(response.body);
    await _markFetched(providerCode, endpointName);
    return data;
  }

  /// Runs [items] through [call], [batchSize] at a time, retrying failures
  /// up to [maxAttempts] times after [retryDelay]. Throws
  /// [OperationCancelledException] before the next group of requests once
  /// [cancelToken] is cancelled, discarding what was fetched; endpoints
  /// already fetched count as fresh, so callers force those whose data is
  /// missing (as the providers do by checking the database).
  // todo possible bug here in api reattempt code (from ios test run)
  Future<BatchCallResult<K, T>> callBatch<K, T>({
    required String providerCode,
    required List<BatchCallItem<K, T>> items,
    int? batchSize,
    int maxAttempts = 3,
    Duration retryDelay = const Duration(seconds: 5),
    bool forceRefresh = false,
    Duration? maxAge,
    void Function(int done, int total)? onProgress,
    CancellationToken? cancelToken,
  }) async {
    final groupSize = batchSize ?? AdvancedSettings.value(AdvancedSettings.parallelRequests);
    final results = <K, T>{};
    var pending = List<BatchCallItem<K, T>>.from(items);
    var doneCount = 0;

    for (
      var attempt = 1;
      attempt <= maxAttempts && pending.isNotEmpty;
      attempt++
    ) {
      if (attempt > 1) {
        onProgress?.call(doneCount, items.length);
        await Future.delayed(retryDelay);
      }

      final failed = <BatchCallItem<K, T>>[];

      for (var i = 0; i < pending.length; i += groupSize) {
        cancelToken?.throwIfCancelled();
        final batch = pending.skip(i).take(groupSize).toList();

        final batchResults = await Future.wait(
          batch.map((item) async {
            try {
              final value = await call<T>(
                providerCode: providerCode,
                endpointName: item.endpointName,
                url: item.url,
                parseRaw: item.parseRaw,
                forceRefresh: forceRefresh || item.forceRefresh,
                maxAge: maxAge,
              );
              return (item: item, value: value, failed: false);
            } catch (e) {
              return (item: item, value: null, failed: true);
            }
          }),
        );

        for (final r in batchResults) {
          if (r.failed) {
            failed.add(r.item);
          } else if (r.value == null) {
            // call() returns null when this endpoint is still fresh. It was
            // skipped successfully, so don't cast null to T or retry it.
            doneCount++;
          } else {
            results[r.item.key] = r.value as T;
            doneCount++;
          }
        }
        onProgress?.call(doneCount, items.length);
      }
      pending = failed;
    }
    return BatchCallResult(
      results: results,
      failedKeys: pending.map((i) => i.key).toList(),
    );
  }
}
