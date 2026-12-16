import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:hive_flutter/hive_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/services/analytics_service.dart';
import '../models/ritual_topic_models.dart';

/// Service to manage ritual topics ("Missions") with full offline persistence,
/// bundled seed fallback, daily task completion history, and background Supabase sync.
class RitualTopicsService extends ChangeNotifier {
  static final RitualTopicsService _instance = RitualTopicsService._internal();
  factory RitualTopicsService() => _instance;
  RitualTopicsService._internal();

  static const String _boxName = 'ritual_topics_data';
  static const String _categoriesKey = 'categories';
  static const String _topicsKey = 'topics';
  static const String _subscriptionsKey = 'subscriptions';
  static const String _completionsKey = 'completions';
  static const String _completionHistoryKey = 'completion_history';
  static const String _lastSyncKey = 'last_sync';

  static const Duration _networkTimeout = Duration(seconds: 8);

  Box? _box;
  bool _isInitialized = false;

  List<RitualCategory> _categories = [];
  List<RitualTopic> _topics = [];
  List<UserTopicSubscription> _subscriptions = [];
  Map<String, DateTime> _completions = {}; // itemId -> lastCompletedDate
  Map<String, List<String>> _completionHistory = {}; // YYYY-MM-DD -> [itemIds]

  SupabaseClient get _supabase => Supabase.instance.client;

  /// Initialize the service (offline-instant; never awaits network).
  Future<void> initialize({bool triggerBackgroundSync = false}) async {
    if (_isInitialized && _box != null && _box!.isOpen) return;

    _box = await Hive.openBox(_boxName);
    _loadFromCache();

    // Hydrate from bundled offline seed if never synced OR if legacy cache lost topic items
    if (_categories.isEmpty ||
        _topics.isEmpty ||
        _topics.every((t) => t.items.isEmpty)) {
      await _loadBundledSeed();
    }

    _recalculateSubscriptionDays();
    _isInitialized = true;

    if (triggerBackgroundSync) {
      unawaited(syncFromSupabase());
    }
  }

  /// Load cached data from Hive
  void _loadFromCache() {
    if (_box == null) return;

    // Load categories
    final cachedCategories = _box!.get(_categoriesKey) as List?;
    if (cachedCategories != null) {
      _categories = cachedCategories
          .map((c) => RitualCategory.fromJson(Map<String, dynamic>.from(c as Map)))
          .toList();
    }

    // Load topics (including nested items, affirmations, milestones, category)
    final cachedTopics = _box!.get(_topicsKey) as List?;
    if (cachedTopics != null) {
      _topics = cachedTopics
          .map((t) => RitualTopic.fromJson(Map<String, dynamic>.from(t as Map)))
          .toList();
    }

    // Load subscriptions
    final cachedSubs = _box!.get(_subscriptionsKey) as List?;
    if (cachedSubs != null) {
      _subscriptions = cachedSubs
          .map((s) => UserTopicSubscription.fromJson(Map<String, dynamic>.from(s as Map)))
          .toList();
    }

    // Load completions
    final cachedCompletions = _box!.get(_completionsKey) as Map?;
    if (cachedCompletions != null) {
      _completions = {};
      cachedCompletions.forEach((k, v) {
        final parsed = DateTime.tryParse(v.toString());
        if (parsed != null) {
          _completions[k.toString()] = parsed;
        }
      });
    }

    // Load daily completion history
    final cachedHistory = _box!.get(_completionHistoryKey) as Map?;
    if (cachedHistory != null) {
      _completionHistory = {};
      cachedHistory.forEach((k, v) {
        if (v is List) {
          _completionHistory[k.toString()] = v.map((e) => e.toString()).toList();
        }
      });
    } else if (_completions.isNotEmpty) {
      // Backfill history from existing _completions map
      _completions.forEach((itemId, dt) {
        final dayKey = _dateKey(dt);
        final list = _completionHistory.putIfAbsent(dayKey, () => []);
        if (!list.contains(itemId)) list.add(itemId);
      });
    }
  }

  /// Hydrate categories & topics from bundled offline seed JSON asset so the app
  /// works 100% offline even on a fresh install or after upgrading from legacy cache.
  Future<void> _loadBundledSeed() async {
    try {
      final raw = await rootBundle.loadString('assets/data/offline_seed.json');
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final rituals = decoded['rituals'] as Map<String, dynamic>?;
      if (rituals == null) return;

      final seedCategories = (rituals['categories'] as List? ?? [])
          .map((c) => RitualCategory.fromJson(Map<String, dynamic>.from(c as Map)))
          .toList();
      final seedTopics = (rituals['topics'] as List? ?? [])
          .map((t) => RitualTopic.fromJson(Map<String, dynamic>.from(t as Map)))
          .toList();

      if (seedCategories.isNotEmpty && _categories.isEmpty) {
        _categories = seedCategories;
      }

      if (seedTopics.isNotEmpty) {
        if (_topics.isEmpty) {
          _topics = seedTopics;
        } else {
          // Repair legacy cached topics that were missing items/affirmations/milestones
          final seedById = {for (final t in seedTopics) t.id: t};
          final seedBySlug = {for (final t in seedTopics) t.slug: t};
          for (int i = 0; i < _topics.length; i++) {
            final existing = _topics[i];
            if (existing.items.isEmpty) {
              final match = seedById[existing.id] ?? seedBySlug[existing.slug];
              if (match != null) {
                _topics[i] = RitualTopic(
                  id: existing.id,
                  categoryId: existing.categoryId,
                  slug: existing.slug,
                  name: existing.name,
                  tagline: existing.tagline ?? match.tagline,
                  description: existing.description ?? match.description,
                  icon: existing.icon,
                  coverImageUrl: existing.coverImageUrl ?? match.coverImageUrl,
                  difficulty: existing.difficulty,
                  estimatedDays: existing.estimatedDays,
                  isFeatured: existing.isFeatured,
                  isPublished: existing.isPublished,
                  isSubmarineCompatible:
                      existing.isSubmarineCompatible || match.isSubmarineCompatible,
                  subscriberCount: existing.subscriberCount,
                  category: existing.category ?? match.category,
                  items: match.items,
                  affirmations: match.affirmations,
                  milestones: match.milestones,
                );
              }
            }
          }
        }
      }

      await _saveContentToCache(updateSyncTimestamp: false);
      debugPrint('📦 Loaded bundled offline Missions seed (${_topics.length} topics)');
    } catch (e) {
      debugPrint('ℹ️ Bundled Missions seed not loaded: $e');
    }
  }

  /// Save content + user progress to Hive cache
  Future<void> _saveToCache({bool updateSyncTimestamp = false}) async {
    await _saveContentToCache(updateSyncTimestamp: updateSyncTimestamp);
    await _saveUserStateToCache();
  }

  Future<void> _saveContentToCache({bool updateSyncTimestamp = false}) async {
    if (_box == null || !_box!.isOpen) return;
    await _box!.put(_categoriesKey, _categories.map((c) => c.toJson()).toList());
    await _box!.put(_topicsKey, _topics.map((t) => t.toJson()).toList());
    if (updateSyncTimestamp) {
      await _box!.put(_lastSyncKey, DateTime.now().toIso8601String());
    }
  }

  Future<void> _saveUserStateToCache() async {
    if (_box == null || !_box!.isOpen) return;
    await _box!.put(_subscriptionsKey, _subscriptions.map((s) => s.toJson()).toList());
    await _box!.put(
      _completionsKey,
      _completions.map((k, v) => MapEntry(k, v.toIso8601String())),
    );
    await _box!.put(_completionHistoryKey, _completionHistory);
  }

  /// Sync data from Supabase (safe offline: short timeout, never wipes cached tasks on error)
  Future<bool> syncFromSupabase() async {
    await initialize();
    try {
      debugPrint('Syncing ritual topics from Supabase...');

      final categoriesResponse = await _supabase
          .from('ritual_categories')
          .select()
          .eq('is_active', true)
          .order('display_order')
          .timeout(_networkTimeout);

      final fetchedCategories = (categoriesResponse as List)
          .map((c) => RitualCategory.fromJson(Map<String, dynamic>.from(c as Map)))
          .toList();

      final topicsResponse = await _supabase
          .from('ritual_topics')
          .select('''
            *,
            category:ritual_categories(id, slug, name, icon, color)
          ''')
          .eq('is_published', true)
          .order('display_order')
          .timeout(_networkTimeout);

      final fetchedTopics = (topicsResponse as List)
          .map((t) => RitualTopic.fromJson(Map<String, dynamic>.from(t as Map)))
          .toList();

      final itemsResponse = await _supabase
          .from('ritual_items')
          .select()
          .eq('is_active', true)
          .order('display_order')
          .timeout(_networkTimeout);

      final allItems = (itemsResponse as List)
          .map((i) => RitualTopicItem.fromJson(Map<String, dynamic>.from(i as Map)))
          .toList();

      final affirmationsResponse = await _supabase
          .from('ritual_affirmations')
          .select()
          .eq('is_active', true)
          .order('display_order')
          .timeout(_networkTimeout);

      final allAffirmations = (affirmationsResponse as List)
          .map((a) => RitualAffirmation.fromJson(Map<String, dynamic>.from(a as Map)))
          .toList();

      final milestonesResponse = await _supabase
          .from('ritual_milestones')
          .select()
          .order('day_threshold')
          .timeout(_networkTimeout);

      final allMilestones = (milestonesResponse as List)
          .map((m) => RitualMilestone.fromJson(Map<String, dynamic>.from(m as Map)))
          .toList();

      // Guard against empty accidental wipe if server returns 0 topics
      if (fetchedTopics.isEmpty && _topics.isNotEmpty) {
        return false;
      }

      // Associate items, affirmations, milestones with topics (preserving all fields!)
      for (int i = 0; i < fetchedTopics.length; i++) {
        final topic = fetchedTopics[i];
        fetchedTopics[i] = RitualTopic(
          id: topic.id,
          categoryId: topic.categoryId,
          slug: topic.slug,
          name: topic.name,
          tagline: topic.tagline,
          description: topic.description,
          icon: topic.icon,
          coverImageUrl: topic.coverImageUrl,
          difficulty: topic.difficulty,
          estimatedDays: topic.estimatedDays,
          isFeatured: topic.isFeatured,
          isPublished: topic.isPublished,
          isSubmarineCompatible: topic.isSubmarineCompatible,
          subscriberCount: topic.subscriberCount,
          category: topic.category,
          items: allItems.where((item) => item.topicId == topic.id).toList(),
          affirmations: allAffirmations.where((a) => a.topicId == topic.id).toList(),
          milestones: allMilestones.where((m) => m.topicId == topic.id).toList(),
        );
      }

      _categories = fetchedCategories;
      _topics = fetchedTopics;
      _recalculateSubscriptionDays();

      await _saveToCache(updateSyncTimestamp: true);
      notifyListeners();

      debugPrint(
        'Synced ${_categories.length} categories, ${_topics.length} topics, ${allItems.length} tasks',
      );
      return true;
    } catch (e) {
      debugPrint('Failed to sync ritual topics (offline - using cached data): $e');
      return false;
    }
  }

  /// Get all categories
  List<RitualCategory> getCategories() {
    return List.from(_categories)
      ..sort((a, b) => a.displayOrder.compareTo(b.displayOrder));
  }

  /// Get all topics (with live completion status hydrated on each item)
  List<RitualTopic> getAllTopics() {
    for (final topic in _topics) {
      _hydrateTopicCompletions(topic);
    }
    return List.from(_topics);
  }

  void _hydrateTopicCompletions(RitualTopic topic) {
    for (final item in topic.items) {
      item.lastCompletedDate = _completions[item.id];
      item.isCompleted = item.isCompletedToday;
    }
  }

  /// Get topics for a category
  List<RitualTopic> getTopicsForCategory(String categoryId) {
    final list = _topics.where((t) => t.categoryId == categoryId).toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    for (final t in list) {
      _hydrateTopicCompletions(t);
    }
    return list;
  }

  /// Get featured topics
  List<RitualTopic> getFeaturedTopics() {
    final list = _topics.where((t) => t.isFeatured).toList();
    for (final t in list) {
      _hydrateTopicCompletions(t);
    }
    return list;
  }

  /// Get topic by ID
  RitualTopic? getTopicById(String id) {
    try {
      final topic = _topics.firstWhere((t) => t.id == id);
      _hydrateTopicCompletions(topic);
      return topic;
    } catch (e) {
      return null;
    }
  }

  /// Get topic by slug
  RitualTopic? getTopicBySlug(String slug) {
    try {
      final topic = _topics.firstWhere((t) => t.slug == slug);
      _hydrateTopicCompletions(topic);
      return topic;
    } catch (e) {
      return null;
    }
  }

  /// Subscribe to a topic
  Future<void> subscribeToTopic(String topicId) async {
    final existingIndex = _subscriptions.indexWhere((s) => s.topicId == topicId);
    if (existingIndex >= 0) {
      if (_subscriptions[existingIndex].isActive) return;
      _subscriptions[existingIndex].isActive = true;
      _subscriptions[existingIndex].lastActivityAt = DateTime.now();
    } else {
      _subscriptions.add(
        UserTopicSubscription(
          id: DateTime.now().millisecondsSinceEpoch.toString(),
          topicId: topicId,
          startedAt: DateTime.now(),
          currentDay: 1,
          isActive: true,
          lastActivityAt: DateTime.now(),
        ),
      );
    }

    _recalculateSubscriptionDays();
    await _saveUserStateToCache();
    notifyListeners();
  }

  /// Unsubscribe from a topic
  Future<void> unsubscribeFromTopic(String topicId) async {
    final index = _subscriptions.indexWhere((s) => s.topicId == topicId && s.isActive);
    if (index >= 0) {
      _subscriptions[index].isActive = false;
      await _saveUserStateToCache();
      notifyListeners();
    }
  }

  /// Check if subscribed to a topic
  bool isSubscribedToTopic(String topicId) {
    return _subscriptions.any((s) => s.topicId == topicId && s.isActive);
  }

  /// Get user's subscribed topics
  List<RitualTopic> getSubscribedTopics() {
    final subscribedIds = _subscriptions
        .where((s) => s.isActive)
        .map((s) => s.topicId)
        .toSet();

    final list = _topics.where((t) => subscribedIds.contains(t.id)).toList();
    for (final t in list) {
      _hydrateTopicCompletions(t);
    }
    return list;
  }

  /// Get subscription for a topic
  UserTopicSubscription? getSubscription(String topicId) {
    try {
      return _subscriptions.firstWhere((s) => s.topicId == topicId && s.isActive);
    } catch (e) {
      return null;
    }
  }

  /// Get all active subscriptions
  List<UserTopicSubscription> getAllSubscriptions() {
    return _subscriptions.where((s) => s.isActive).toList();
  }

  /// Check whether a specific ritual task was completed today
  bool isItemCompletedToday(String itemId) {
    final todayIds = _completionHistory[_dateKey(DateTime.now())];
    if (todayIds != null && todayIds.contains(itemId)) return true;

    final completedAt = _completions[itemId];
    if (completedAt == null) return false;
    final today = DateTime.now();
    return completedAt.year == today.year &&
        completedAt.month == today.month &&
        completedAt.day == today.day;
  }

  bool _isScheduledForToday(RitualTopicItem item) {
    final now = DateTime.now();
    switch (item.frequency) {
      case 'daily':
      case 'as_needed':
        return true;
      case 'weekdays':
        return now.weekday <= 5;
      case 'weekends':
        return now.weekday > 5;
      case 'weekly':
        if (isItemCompletedToday(item.id)) return true;
        final last = _completions[item.id];
        if (last == null) return true;
        return now.difference(last).inDays >= 7;
      default:
        return true;
    }
  }

  /// Get daily rituals for subscribed topics (filtered by time of day)
  List<RitualTopicItem> getDailyRituals({String? timeOfDay}) {
    final subscribedTopics = getSubscribedTopics();
    final items = <RitualTopicItem>[];

    for (final topic in subscribedTopics) {
      for (final item in topic.items) {
        final completedToday = isItemCompletedToday(item.id);
        item.lastCompletedDate = _completions[item.id];
        item.isCompleted = completedToday;

        if (!_isScheduledForToday(item)) continue;

        if (timeOfDay != null && timeOfDay != 'all') {
          if (timeOfDay == 'anytime') {
            if (item.timeOfDay != 'anytime') continue;
          } else {
            if (item.timeOfDay != timeOfDay && item.timeOfDay != 'anytime') {
              continue;
            }
          }
        }

        items.add(item);
      }
    }

    // Sort: incomplete first, then by time of day priority
    items.sort((a, b) {
      if (a.isCompletedToday != b.isCompletedToday) {
        return a.isCompletedToday ? 1 : -1;
      }
      return _timeOfDayPriority(a.timeOfDay).compareTo(_timeOfDayPriority(b.timeOfDay));
    });

    return items;
  }

  int _timeOfDayPriority(String timeOfDay) {
    final hour = DateTime.now().hour;
    if (hour < 12) {
      switch (timeOfDay) {
        case 'morning':
          return 0;
        case 'anytime':
          return 1;
        case 'afternoon':
          return 2;
        case 'evening':
          return 3;
        default:
          return 4;
      }
    } else if (hour < 17) {
      switch (timeOfDay) {
        case 'afternoon':
          return 0;
        case 'anytime':
          return 1;
        case 'morning':
          return 2;
        case 'evening':
          return 3;
        default:
          return 4;
      }
    } else {
      switch (timeOfDay) {
        case 'evening':
          return 0;
        case 'anytime':
          return 1;
        case 'afternoon':
          return 2;
        case 'morning':
          return 3;
        default:
          return 4;
      }
    }
  }

  /// Mark a ritual item as completed locally (and queue anonymous telemetry)
  Future<void> completeRitualItem(String itemId, {String? topicId}) async {
    final now = DateTime.now();
    _completions[itemId] = now;

    final todayKey = _dateKey(now);
    final todayList = _completionHistory.putIfAbsent(todayKey, () => []);
    if (!todayList.contains(itemId)) {
      todayList.add(itemId);
    }

    // Auto-subscribe if user checks off a task directly on a Mission detail screen
    final ownerTopicId = topicId ?? _findTopicIdForItem(itemId);
    if (ownerTopicId != null && !isSubscribedToTopic(ownerTopicId)) {
      await subscribeToTopic(ownerTopicId);
    }

    _recalculateSubscriptionDays();
    await _saveUserStateToCache();
    notifyListeners();

    unawaited(AnalyticsService().trackRitualCompleted(itemId));
  }

  /// Mark a ritual item as incomplete for today
  Future<void> uncompleteRitualItem(String itemId) async {
    final todayKey = _dateKey(DateTime.now());
    _completionHistory[todayKey]?.remove(itemId);
    if (_completionHistory[todayKey]?.isEmpty ?? false) {
      _completionHistory.remove(todayKey);
    }

    // Restore most recent earlier completion date if any, otherwise remove
    DateTime? previousDate;
    for (final entry in _completionHistory.entries) {
      if (entry.value.contains(itemId)) {
        final dt = DateTime.tryParse(entry.key);
        if (dt != null && (previousDate == null || dt.isAfter(previousDate))) {
          previousDate = dt;
        }
      }
    }
    if (previousDate != null) {
      _completions[itemId] = previousDate;
    } else {
      _completions.remove(itemId);
    }

    _recalculateSubscriptionDays();
    await _saveUserStateToCache();
    notifyListeners();
  }

  /// Toggle ritual item completion
  Future<void> toggleRitualItem(String itemId, {String? topicId}) async {
    if (isItemCompletedToday(itemId)) {
      await uncompleteRitualItem(itemId);
    } else {
      await completeRitualItem(itemId, topicId: topicId);
    }
  }

  String? _findTopicIdForItem(String itemId) {
    for (final topic in _topics) {
      if (topic.items.any((i) => i.id == itemId)) {
        return topic.id;
      }
    }
    return null;
  }

  /// Update each active subscription's currentDay based on distinct days with
  /// completed tasks in that mission (minimum 1).
  void _recalculateSubscriptionDays() {
    for (final sub in _subscriptions) {
      if (!sub.isActive) continue;
      final topic = getTopicById(sub.topicId);
      if (topic == null || topic.items.isEmpty) continue;

      final topicItemIds = topic.items.map((i) => i.id).toSet();
      int activeDays = 0;
      _completionHistory.forEach((_, completedIds) {
        if (completedIds.any(topicItemIds.contains)) {
          activeDays++;
        }
      });

      final calendarDays = DateTime.now().difference(sub.startedAt).inDays + 1;
      sub.currentDay = activeDays > 0
          ? activeDays.clamp(1, topic.estimatedDays)
          : calendarDays.clamp(1, topic.estimatedDays);
    }
  }

  /// Get number of completed active days for a specific topic
  int getCompletedDaysForTopic(String topicId) {
    final topic = getTopicById(topicId);
    if (topic == null || topic.items.isEmpty) return 0;
    final topicItemIds = topic.items.map((i) => i.id).toSet();
    int count = 0;
    _completionHistory.forEach((_, completedIds) {
      if (completedIds.any(topicItemIds.contains)) count++;
    });
    return count;
  }

  /// Get completion progress for today across all subscribed missions
  Map<String, int> getTodayProgress() {
    final dailyRituals = getDailyRituals();
    final completed = dailyRituals.where((r) => isItemCompletedToday(r.id)).length;
    return {
      'completed': completed,
      'total': dailyRituals.length,
    };
  }

  /// Get completion progress for a single mission today
  Map<String, int> getTopicTodayProgress(String topicId) {
    final topic = getTopicById(topicId);
    if (topic == null) return {'completed': 0, 'total': 0};
    final completed = topic.items.where((i) => isItemCompletedToday(i.id)).length;
    return {
      'completed': completed,
      'total': topic.items.length,
    };
  }

  /// Clear only user-specific mission subscriptions & completion history,
  /// preserving offline cached categories and topics for submarine use.
  Future<void> clearUserProgress() async {
    _subscriptions = [];
    _completions = {};
    _completionHistory = {};
    for (final topic in _topics) {
      for (final item in topic.items) {
        item.isCompleted = false;
        item.lastCompletedDate = null;
      }
    }
    await _saveUserStateToCache();
    notifyListeners();
  }

  /// Get a random affirmation from subscribed topics
  String? getRandomAffirmation() {
    final subscribedTopics = getSubscribedTopics();
    if (subscribedTopics.isEmpty) return null;

    final allAffirmations = <RitualAffirmation>[];
    for (final topic in subscribedTopics) {
      allAffirmations.addAll(topic.affirmations);
    }

    if (allAffirmations.isEmpty) return null;

    final random = DateTime.now().millisecondsSinceEpoch % allAffirmations.length;
    return allAffirmations[random].text;
  }

  /// Get current time of day
  String getCurrentTimeOfDay() {
    final hour = DateTime.now().hour;
    if (hour >= 5 && hour < 12) return 'morning';
    if (hour >= 12 && hour < 17) return 'afternoon';
    return 'evening';
  }

  /// Search topics
  List<RitualTopic> searchTopics(String query) {
    final lowerQuery = query.toLowerCase();
    return _topics.where((t) {
      return t.name.toLowerCase().contains(lowerQuery) ||
          (t.tagline?.toLowerCase().contains(lowerQuery) ?? false) ||
          (t.description?.toLowerCase().contains(lowerQuery) ?? false);
    }).toList();
  }

  /// Check if we have any data
  bool hasData() {
    return _categories.isNotEmpty && _topics.isNotEmpty;
  }

  /// Get last sync time
  DateTime? getLastSyncTime() {
    final stored = _box?.get(_lastSyncKey) as String?;
    if (stored == null) return null;
    return DateTime.tryParse(stored);
  }

  String _dateKey(DateTime dt) =>
      '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
}
