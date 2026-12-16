import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../config/supabase_config.dart';
import 'analytics_service.dart';
import 'content_service.dart';
import 'content_sync_service.dart';
import 'subscription_service.dart';
import '../../features/rituals/services/ritual_topics_service.dart';
import '../../features/scenarios/services/scenario_service.dart';

/// Coordinates offline/online reachability detection and synchronises all
/// app services when a deployed user returns to internet connectivity.
///
/// Designed specifically for submarine/maritime environments:
/// - Uses a lightweight 3-second HTTPS probe to verify *actual* internet access
///   (so shipboard intranets without external internet fail in 1 probe rather
///   than triggering 70+ hung Supabase queries).
/// - Automatically detects offline -> online transitions while foregrounded or
///   on app resume, flushing queued anonymous analytics and refreshing Missions,
///   Navigate, Scenarios, CMS tables, and subscription/sponsor entitlements.
class OfflineSyncService extends ChangeNotifier {
  static final OfflineSyncService _instance = OfflineSyncService._internal();
  factory OfflineSyncService() => _instance;
  OfflineSyncService._internal();

  static const Duration _probeTimeout = Duration(seconds: 3);
  static const Duration _foregroundMonitorInterval = Duration(seconds: 45);
  static const Duration _minAutoSyncInterval = Duration(minutes: 2);

  bool _initialized = false;
  bool _isOnline = false;
  bool _isSyncing = false;
  bool _isForeground = true;
  DateTime? _lastSyncedAt;
  DateTime? _lastProbeAt;
  Timer? _monitorTimer;

  bool get isOnline => _isOnline;
  bool get isSyncing => _isSyncing;
  DateTime? get lastSyncedAt => _lastSyncedAt;

  /// Start non-blocking background sync + foreground reconnection monitor.
  void initialize() {
    if (_initialized) return;
    _initialized = true;
    _startMonitor();
    unawaited(syncIfOnline(reason: 'startup'));
  }

  void _startMonitor() {
    _monitorTimer?.cancel();
    _monitorTimer = Timer.periodic(_foregroundMonitorInterval, (_) {
      if (!_isForeground || _isSyncing) return;
      unawaited(_checkReconnection());
    });
  }

  Future<void> _checkReconnection() async {
    final wasOnline = _isOnline;
    final nowOnline = await checkOnline();

    if (!wasOnline && nowOnline) {
      debugPrint('🌊 Connectivity restored! Synchronising Below the Surface...');
      await syncAll(reason: 'reconnected');
    } else if (nowOnline && AnalyticsService().pendingCount > 0) {
      unawaited(AnalyticsService().flushPendingQueue());
    }
  }

  /// Verify real internet reachability against Supabase REST root with a 3s timeout.
  Future<bool> checkOnline({bool force = false}) async {
    if (!force &&
        _lastProbeAt != null &&
        DateTime.now().difference(_lastProbeAt!) < const Duration(seconds: 5)) {
      return _isOnline;
    }

    _lastProbeAt = DateTime.now();
    try {
      final uri = Uri.parse('${SupabaseConfig.url}/rest/v1/');
      final response = await http.head(
        uri,
        headers: {'apikey': SupabaseConfig.anonKey},
      ).timeout(_probeTimeout);

      final reachable = response.statusCode >= 200 && response.statusCode < 500;
      if (_isOnline != reachable) {
        _isOnline = reachable;
        notifyListeners();
      }
      return reachable;
    } catch (_) {
      if (_isOnline) {
        _isOnline = false;
        notifyListeners();
      }
      return false;
    }
  }

  /// App entered background / closed
  void onAppPaused() {
    _isForeground = false;
    unawaited(AnalyticsService().endSession());
  }

  /// App resumed to foreground
  void onAppResumed() {
    _isForeground = true;
    unawaited(AnalyticsService().startNewSession());
    unawaited(
      syncIfOnline(
        reason: 'resumed',
        minInterval: _minAutoSyncInterval,
      ),
    );
  }

  /// Sync all services if online (respecting optional [minInterval] debounce).
  Future<bool> syncIfOnline({
    String reason = 'auto',
    Duration? minInterval,
  }) async {
    if (_isSyncing) return false;

    final wasOnline = _isOnline;
    final online = await checkOnline(force: true);
    if (!online) {
      debugPrint('⚓ Offline ($reason) — running from local device storage');
      return false;
    }

    // Always sync immediately on offline -> online transition; otherwise debounce
    if (wasOnline &&
        minInterval != null &&
        _lastSyncedAt != null &&
        DateTime.now().difference(_lastSyncedAt!) < minInterval) {
      unawaited(AnalyticsService().flushPendingQueue());
      return true;
    }

    return syncAll(reason: reason);
  }

  /// Perform a full coordinated sync across outbound queue, entitlements, and CMS content.
  Future<bool> syncAll({String reason = 'manual'}) async {
    if (_isSyncing) return false;

    final online = await checkOnline(force: true);
    if (!online) return false;

    _isSyncing = true;
    notifyListeners();

    try {
      debugPrint('🔄 Starting full sync ($reason)...');

      // 1. Outbound: flush queued anonymous sessions & events
      await AnalyticsService().flushPendingQueue();

      // 2. Entitlements: validate sponsor code & store receipts
      unawaited(SubscriptionService().syncEntitlements());

      // 3. Inbound content across all feature modules
      await Future.wait([
        RitualTopicsService().syncFromSupabase(),
        ContentService.instance.syncContent(),
        ScenarioService.instance.syncScenarios(),
        ContentSyncService().syncAll(),
      ]);

      _lastSyncedAt = DateTime.now();
      debugPrint('✅ Full sync completed ($reason) at $_lastSyncedAt');
      return true;
    } catch (e) {
      debugPrint('⚠️ Partial sync error ($reason): $e');
      return false;
    } finally {
      _isSyncing = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _monitorTimer?.cancel();
    super.dispose();
  }
}
