import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

/// Anonymous analytics service for tracking app usage with full offline queuing.
/// Privacy-compliant: no personal data, anonymous device ID only.
/// Queues sessions and events locally in Hive while offline and flushes them
/// in foreign-key order when internet connectivity returns.
class AnalyticsService {
  static final AnalyticsService _instance = AnalyticsService._internal();
  factory AnalyticsService() => _instance;
  AnalyticsService._internal();

  static const String _boxName = 'analytics';
  static const String _deviceIdKey = 'device_id';
  static const String _deviceRegisteredKey = 'device_registered';
  static const String _sessionIdKey = 'session_id';
  static const String _optOutKey = 'analytics_opt_out';
  static const String _sessionStartKey = 'session_start';
  static const String _pendingSessionsKey = 'pending_sessions';
  static const String _pendingEventsKey = 'pending_events';
  static const String _pendingDeleteDeviceKey = 'pending_delete_device_id';
  static const String _cachedUserTypeKey = 'cached_user_type';
  static const String _cachedAgeBracketKey = 'cached_age_bracket';

  static const int _maxQueuedSessions = 100;
  static const int _maxQueuedEvents = 500;
  static const Duration _networkTimeout = Duration(seconds: 8);

  Box? _box;
  String? _deviceId;
  String? _currentSessionId;
  DateTime? _sessionStart;
  String _appVersion = '1.2.1';
  bool _isInitialized = false;
  bool _isFlushing = false;
  bool _optedOut = false;
  int _screenViewCount = 0;
  int _eventCount = 0;

  SupabaseClient get _supabase => Supabase.instance.client;

  /// Initialize the analytics service (100% local, zero blocking network calls).
  Future<void> initialize() async {
    try {
      if (_box == null || !_box!.isOpen) {
        _box = await Hive.openBox(_boxName);
      }
      _optedOut = _box!.get(_optOutKey, defaultValue: false) == true;

      unawaited(_loadAppVersion());

      if (_optedOut) {
        debugPrint('📊 Analytics: User opted out');
        _isInitialized = true;
        return;
      }

      // Get or create anonymous device ID locally
      _deviceId = _box!.get(_deviceIdKey) as String?;
      if (_deviceId == null) {
        _deviceId = const Uuid().v4();
        await _box!.put(_deviceIdKey, _deviceId);
        await _box!.put(_deviceRegisteredKey, false);
      }

      // Start a session if none is active
      if (_currentSessionId == null) {
        await startNewSession();
      }

      _isInitialized = true;
      debugPrint('📊 Analytics initialized locally: $_deviceId');
    } catch (e) {
      debugPrint('📊 Analytics init error: $e');
    }
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.isNotEmpty) {
        _appVersion = info.version;
      }
    } catch (_) {}
  }

  /// Check if user has opted out
  bool get isOptedOut => _optedOut;

  /// Number of queued offline items waiting to sync
  int get pendingCount {
    final box = _box;
    if (box == null || !box.isOpen) return 0;
    final sessions = (box.get(_pendingSessionsKey, defaultValue: const []) as List).length;
    final events = (box.get(_pendingEventsKey, defaultValue: const []) as List).length;
    return sessions + events;
  }

  /// Opt out of analytics (clears any unsent offline queue too)
  Future<void> optOut() async {
    _optedOut = true;
    if (_box != null && _box!.isOpen) {
      await _box!.put(_optOutKey, true);
      await _box!.delete(_pendingSessionsKey);
      await _box!.delete(_pendingEventsKey);
    }
    _currentSessionId = null;
    _sessionStart = null;
    debugPrint('📊 Analytics: Opted out');
  }

  /// Opt back in to analytics
  Future<void> optIn() async {
    _optedOut = false;
    if (_box == null || !_box!.isOpen) {
      _box = await Hive.openBox(_boxName);
    }
    await _box!.put(_optOutKey, false);
    if (_deviceId == null) {
      _deviceId = const Uuid().v4();
      await _box!.put(_deviceIdKey, _deviceId);
      await _box!.put(_deviceRegisteredKey, false);
    }
    await startNewSession();
    unawaited(flushPendingQueue());
    debugPrint('📊 Analytics: Opted in');
  }

  /// Start a new local session (called on cold launch and app resume)
  Future<void> startNewSession() async {
    if (_optedOut) return;
    if (_box == null || !_box!.isOpen) {
      _box = await Hive.openBox(_boxName);
    }
    _deviceId ??= _box!.get(_deviceIdKey) as String?;
    if (_deviceId == null) return;

    // Avoid starting duplicate session if one is already running
    if (_currentSessionId != null && _sessionStart != null) return;

    _currentSessionId = const Uuid().v4();
    _sessionStart = DateTime.now();
    _screenViewCount = 0;
    _eventCount = 0;

    await _box!.put(_sessionIdKey, _currentSessionId);
    await _box!.put(_sessionStartKey, _sessionStart!.toIso8601String());

    await _enqueueSession({
      'id': _currentSessionId,
      'device_id': _deviceId,
      'started_at': _sessionStart!.toIso8601String(),
      'screens_viewed': 0,
      'events_count': 0,
      'app_version': _appVersion,
    });
  }

  /// End the current session locally and update its queued record
  Future<void> endSession() async {
    if (_currentSessionId == null || _sessionStart == null || _optedOut) return;

    final endedAt = DateTime.now();
    final duration = endedAt.difference(_sessionStart!).inSeconds;
    final sessionId = _currentSessionId!;

    await _enqueueSession({
      'id': sessionId,
      'device_id': _deviceId,
      'started_at': _sessionStart!.toIso8601String(),
      'ended_at': endedAt.toIso8601String(),
      'duration_seconds': duration,
      'screens_viewed': _screenViewCount,
      'events_count': _eventCount,
      'app_version': _appVersion,
    });

    _currentSessionId = null;
    _sessionStart = null;
    if (_box != null && _box!.isOpen) {
      await _box!.delete(_sessionIdKey);
      await _box!.delete(_sessionStartKey);
    }

    unawaited(flushPendingQueue());
  }

  Future<void> _enqueueSession(Map<String, dynamic> session) async {
    final box = _box;
    if (box == null || !box.isOpen) return;

    final raw = box.get(_pendingSessionsKey, defaultValue: <dynamic>[]) as List;
    final sessions = raw
        .whereType<Map>()
        .map((s) => Map<String, dynamic>.from(s))
        .toList();

    final existingIdx = sessions.indexWhere((s) => s['id'] == session['id']);
    if (existingIdx >= 0) {
      sessions[existingIdx] = session;
    } else {
      sessions.add(session);
      if (sessions.length > _maxQueuedSessions) {
        sessions.removeRange(0, sessions.length - _maxQueuedSessions);
      }
    }

    await box.put(_pendingSessionsKey, sessions);
  }

  Future<void> _enqueueEvent(Map<String, dynamic> event) async {
    final box = _box;
    if (box == null || !box.isOpen) return;

    final raw = box.get(_pendingEventsKey, defaultValue: <dynamic>[]) as List;
    final events = raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();

    events.add(event);
    if (events.length > _maxQueuedEvents) {
      events.removeRange(0, events.length - _maxQueuedEvents);
    }

    await box.put(_pendingEventsKey, events);
  }

  /// Flush all queued offline deletions, device registration, sessions, and events
  /// when online. Safe to call repeatedly; serialized via [_isFlushing].
  Future<bool> flushPendingQueue() async {
    if (_isFlushing) return false;
    if (!_isInitialized) {
      await initialize();
    }
    final box = _box;
    if (box == null || !box.isOpen) return false;

    _isFlushing = true;
    try {
      // 1. Process any pending server-side deletion requested while offline
      final pendingDeleteId = box.get(_pendingDeleteDeviceKey) as String?;
      if (pendingDeleteId != null && pendingDeleteId.isNotEmpty) {
        await _supabase
            .from('analytics_events')
            .delete()
            .eq('device_id', pendingDeleteId)
            .timeout(_networkTimeout);
        await _supabase
            .from('analytics_sessions')
            .delete()
            .eq('device_id', pendingDeleteId)
            .timeout(_networkTimeout);
        await _supabase
            .from('analytics_devices')
            .delete()
            .eq('device_id', pendingDeleteId)
            .timeout(_networkTimeout);
        await box.delete(_pendingDeleteDeviceKey);
      }

      if (_optedOut || _deviceId == null) {
        return true;
      }

      // 2. Ensure device row exists in analytics_devices BEFORE sessions (FK constraint)
      final devicePayload = <String, dynamic>{
        'device_id': _deviceId,
        'platform': _platformName(),
        'os_version': _osName(),
        'app_version': _appVersion,
        'device_model': _getDeviceModel(),
        'last_seen_at': DateTime.now().toIso8601String(),
      };
      final userType = box.get(_cachedUserTypeKey) as String?;
      final ageBracket = box.get(_cachedAgeBracketKey) as String?;
      if (userType != null && userType.isNotEmpty) {
        devicePayload['user_type'] = userType;
      }
      if (ageBracket != null && ageBracket.isNotEmpty) {
        devicePayload['age_bracket'] = ageBracket;
      }

      await _supabase
          .from('analytics_devices')
          .upsert(devicePayload, onConflict: 'device_id')
          .timeout(_networkTimeout);
      await box.put(_deviceRegisteredKey, true);

      // 3. Flush queued sessions (keep active session in local list only if still open,
      //    so ended_at update can upsert it later)
      final rawSessions = box.get(_pendingSessionsKey, defaultValue: <dynamic>[]) as List;
      final queuedSessions = rawSessions
          .whereType<Map>()
          .map((s) => Map<String, dynamic>.from(s))
          .toList();

      if (queuedSessions.isNotEmpty) {
        await _supabase
            .from('analytics_sessions')
            .upsert(queuedSessions, onConflict: 'id')
            .timeout(_networkTimeout);

        // Keep only the currently open session so its final duration can be updated on endSession()
        final remainingSessions = queuedSessions
            .where((s) => s['id'] == _currentSessionId && s['ended_at'] == null)
            .toList();
        await box.put(_pendingSessionsKey, remainingSessions);
      }

      // 4. Flush queued events
      final rawEvents = box.get(_pendingEventsKey, defaultValue: <dynamic>[]) as List;
      final queuedEvents = rawEvents
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();

      if (queuedEvents.isNotEmpty) {
        await _supabase
            .from('analytics_events')
            .upsert(queuedEvents, onConflict: 'id')
            .timeout(_networkTimeout);
        await box.put(_pendingEventsKey, <dynamic>[]);
      }

      return true;
    } catch (e) {
      debugPrint('📊 Analytics offline/deferred (queued locally): $e');
      return false;
    } finally {
      _isFlushing = false;
    }
  }

  /// Track a screen view
  Future<void> trackScreenView(String screenName) async {
    if (_optedOut || _deviceId == null) return;
    _screenViewCount++;
    await _trackEvent('screen_view', 'navigation', screenName: screenName);
  }

  /// Track a feature usage
  Future<void> trackFeatureUsed(
    String featureName, {
    String? category,
    Map<String, dynamic>? data,
  }) async {
    if (_optedOut || _deviceId == null) return;
    await _trackEvent(
      'feature_used',
      category ?? featureName,
      eventData: {
        'feature': featureName,
        ...?data,
      },
    );
  }

  /// Track breathing exercise completed
  Future<void> trackBreathingCompleted(String exerciseType, int durationSeconds) async {
    await trackFeatureUsed('breathing', category: 'breathing', data: {
      'exercise_type': exerciseType,
      'duration_seconds': durationSeconds,
    });
  }

  /// Track mood logged
  Future<void> trackMoodLogged(String moodLevel) async {
    await trackFeatureUsed('mood_log', category: 'mood', data: {
      'mood_level': moodLevel,
    });
  }

  /// Track game played
  Future<void> trackGamePlayed(String gameName, int score, int durationSeconds) async {
    await trackFeatureUsed('game_played', category: 'games', data: {
      'game_name': gameName,
      'score': score,
      'duration_seconds': durationSeconds,
    });
  }

  /// Track ritual completed
  Future<void> trackRitualCompleted(String ritualId) async {
    await trackFeatureUsed('ritual_completed', category: 'rituals', data: {
      'ritual_id': ritualId,
    });
  }

  /// Track content viewed
  Future<void> trackContentViewed(String contentType, String contentId) async {
    await trackFeatureUsed('content_viewed', category: 'content', data: {
      'content_type': contentType,
      'content_id': contentId,
    });
  }

  /// Track goal created/completed
  Future<void> trackGoalAction(String action, String goalId) async {
    await trackFeatureUsed('goal_$action', category: 'goals', data: {
      'goal_id': goalId,
      'action': action,
    });
  }

  /// Track audio played
  Future<void> trackAudioPlayed(String audioType, String audioName) async {
    await trackFeatureUsed('audio_played', category: 'audio', data: {
      'audio_type': audioType,
      'audio_name': audioName,
    });
  }

  /// Track purchase
  Future<void> trackPurchase(String productId, double amount) async {
    await trackFeatureUsed('purchase', category: 'monetization', data: {
      'product_id': productId,
      'amount': amount,
    });
  }

  /// Internal method to queue events locally and flush opportunistically
  Future<void> _trackEvent(
    String eventName,
    String? category, {
    String? screenName,
    Map<String, dynamic>? eventData,
  }) async {
    if (_optedOut || _deviceId == null) return;
    if (_currentSessionId == null) {
      await startNewSession();
    }

    _eventCount++;

    await _enqueueEvent({
      'id': const Uuid().v4(),
      'device_id': _deviceId,
      'session_id': _currentSessionId,
      'event_name': eventName,
      'event_category': category,
      'screen_name': screenName,
      'event_data': eventData,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  /// Update user type (cached locally so offline onboarding syncs later)
  Future<void> updateUserType(String userType) async {
    if (_optedOut) return;
    await _box?.put(_cachedUserTypeKey, userType);
    unawaited(flushPendingQueue());
  }

  /// Update age bracket (cached locally so offline onboarding syncs later)
  Future<void> updateAgeBracket(String ageBracket) async {
    if (_optedOut) return;
    await _box?.put(_cachedAgeBracketKey, ageBracket);
    unawaited(flushPendingQueue());
  }

  String _platformName() {
    if (kIsWeb) return 'web';
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
        return 'ios';
      case TargetPlatform.android:
        return 'android';
      default:
        return defaultTargetPlatform.name;
    }
  }

  String _osName() {
    if (kIsWeb) return 'web';
    return defaultTargetPlatform.name;
  }

  String _getDeviceModel() {
    if (kIsWeb) return 'Web Browser';
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
        return 'iOS Device';
      case TargetPlatform.android:
        return 'Android Device';
      default:
        return 'Desktop Device';
    }
  }

  /// Clear all analytics data (instant offline; queues server deletion if offline)
  Future<void> clearAnalyticsData() async {
    if (_box == null || !_box!.isOpen) {
      _box = await Hive.openBox(_boxName);
    }

    final oldDeviceId = _deviceId;
    final wasOptedOut = _optedOut;

    await _box!.clear();
    if (wasOptedOut) {
      await _box!.put(_optOutKey, true);
    }

    _deviceId = null;
    _currentSessionId = null;
    _sessionStart = null;
    _screenViewCount = 0;
    _eventCount = 0;

    if (oldDeviceId != null) {
      try {
        await _supabase
            .from('analytics_events')
            .delete()
            .eq('device_id', oldDeviceId)
            .timeout(const Duration(seconds: 3));
        await _supabase
            .from('analytics_sessions')
            .delete()
            .eq('device_id', oldDeviceId)
            .timeout(const Duration(seconds: 3));
        await _supabase
            .from('analytics_devices')
            .delete()
            .eq('device_id', oldDeviceId)
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        // Offline — remember old device ID so flushPendingQueue deletes it when back online
        await _box!.put(_pendingDeleteDeviceKey, oldDeviceId);
        debugPrint('📊 Queued server analytics deletion for next connection: $e');
      }
    }

    debugPrint('📊 Analytics data cleared locally');
  }
}
