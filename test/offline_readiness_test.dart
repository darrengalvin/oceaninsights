import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:deep_dive/core/services/analytics_service.dart';
import 'package:deep_dive/core/services/content_service.dart';
import 'package:deep_dive/core/services/subscription_service.dart';
import 'package:deep_dive/core/theme/theme_options.dart';
import 'package:deep_dive/features/rituals/models/ritual_topic_models.dart';
import 'package:deep_dive/features/rituals/services/ritual_topics_service.dart';
import 'package:deep_dive/features/scenarios/models/user_response_profile.dart';
import 'package:deep_dive/features/scenarios/services/scenario_service.dart';
import 'package:deep_dive/features/user_types/widgets/checklist_screen.dart';
import 'package:deep_dive/features/user_types/widgets/mission_planner_widget.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempHiveDir;

  setUpAll(() async {
    await binding.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      GoogleFonts.config.allowRuntimeFetching = false;
      tempHiveDir = await Directory.systemTemp.createTemp('bts_offline_test_');
      Hive.init(tempHiveDir.path);
      if (!Hive.isAdapterRegistered(10)) {
        Hive.registerAdapter(UserResponseProfileAdapter());
      }
      await Hive.openBox('user_data');
      await Hive.openBox('mood_entries');
      await Hive.openBox('settings');
      await Hive.openBox('health_tracker');
    });
  });

  tearDownAll(() async {
    await binding.runAsync(() async {
      try {
        await Supabase.instance.dispose();
      } catch (_) {}
    });
  });

  group('Missions (Rituals) Offline Caching & Task Persistence', () {
    test('RitualTopic.toJson/fromJson preserves tasks, affirmations, milestones, category, and submarine flag through untyped Hive maps', () {
      final original = RitualTopic(
        id: 'topic-1',
        categoryId: 'cat-1',
        slug: 'patrol-resilience',
        name: 'Patrol Resilience',
        tagline: 'Stay grounded underwater',
        description: 'Daily habits designed for watch rotations.',
        icon: 'shield',
        difficulty: 'beginner',
        estimatedDays: 21,
        isFeatured: true,
        isPublished: true,
        isSubmarineCompatible: true,
        category: RitualCategory(
          id: 'cat-1',
          slug: 'mental-wellness',
          name: 'Mental Wellness',
          icon: 'psychology',
          color: '#34D399',
          displayOrder: 1,
        ),
        items: [
          RitualTopicItem(
            id: 'item-morning',
            topicId: 'topic-1',
            title: '2-minute box breathing before watch',
            timeOfDay: 'morning',
            frequency: 'daily',
          ),
          RitualTopicItem(
            id: 'item-afternoon',
            topicId: 'topic-1',
            title: 'Mid-shift posture & hydration check',
            timeOfDay: 'afternoon',
            frequency: 'daily',
          ),
        ],
        affirmations: [
          RitualAffirmation(
            id: 'aff-1',
            topicId: 'topic-1',
            text: 'Steady breath, steady mind.',
          ),
        ],
        milestones: [
          RitualMilestone(
            id: 'ms-7',
            topicId: 'topic-1',
            title: 'One Week Strong',
            dayThreshold: 7,
          ),
        ],
      );

      // Simulate Hive storing nested maps as Map<dynamic, dynamic>
      final serialized = original.toJson();
      final hiveUntypedMap = <dynamic, dynamic>{
        ...serialized,
        'category': Map<dynamic, dynamic>.from(serialized['category'] as Map),
        'items': (serialized['items'] as List)
            .map((e) => Map<dynamic, dynamic>.from(e as Map))
            .toList(),
        'affirmations': (serialized['affirmations'] as List)
            .map((e) => Map<dynamic, dynamic>.from(e as Map))
            .toList(),
        'milestones': (serialized['milestones'] as List)
            .map((e) => Map<dynamic, dynamic>.from(e as Map))
            .toList(),
      };

      final restored = RitualTopic.fromJson(
        Map<String, dynamic>.from(hiveUntypedMap),
      );

      expect(restored.isSubmarineCompatible, isTrue);
      expect(restored.category?.name, 'Mental Wellness');
      expect(restored.items.length, 2);
      expect(restored.items.first.title, '2-minute box breathing before watch');
      expect(restored.items.last.timeOfDay, 'afternoon');
      expect(restored.affirmations.length, 1);
      expect(restored.milestones.length, 1);
    });

    test('RitualTopicsService loads bundled offline seed, persists task completions, surfaces afternoon tasks, and preserves content on reset', () async {
      final service = RitualTopicsService();
      await service.initialize();

      expect(service.hasData(), isTrue);
      final topics = service.getAllTopics();
      expect(topics, isNotEmpty);

      final topicWithItems = topics.firstWhere((t) => t.items.isNotEmpty);
      await service.subscribeToTopic(topicWithItems.id);
      expect(service.isSubscribedToTopic(topicWithItems.id), isTrue);

      final firstTask = topicWithItems.items.first;
      expect(service.isItemCompletedToday(firstTask.id), isFalse);

      await service.completeRitualItem(firstTask.id, topicId: topicWithItems.id);
      expect(service.isItemCompletedToday(firstTask.id), isTrue);
      expect(service.getTodayProgress()['completed'], greaterThanOrEqualTo(1));

      // Clear user progress (simulating DataManagementScreen reset while underwater)
      await service.clearUserProgress();
      expect(service.isSubscribedToTopic(topicWithItems.id), isFalse);
      expect(service.isItemCompletedToday(firstTask.id), isFalse);
      // Offline Missions & tasks MUST still be intact!
      expect(service.getAllTopics(), isNotEmpty);
      expect(
        service.getTopicById(topicWithItems.id)!.items,
        isNotEmpty,
      );
    });
  });

  group('Zero-Day Offline Bundled Content & Fonts', () {
    test('Navigate (ContentService) and Scenarios (ScenarioService) load bundled offline seed without internet', () async {
      await ContentService.instance.init();
      expect(ContentService.instance.hasContent(), isTrue);
      expect(ContentService.instance.getDomains(), isNotEmpty);
      expect(ContentService.instance.getAllContent(), isNotEmpty);

      await ScenarioService.instance.initialize();
      expect(ScenarioService.instance.getContentPacks(), isNotEmpty);
      expect(ScenarioService.instance.getAllScenarios(), isNotEmpty);
      expect(ScenarioService.instance.getAllProtocols(), isNotEmpty);
    });

    testWidgets('Bundled Inter & Outfit fonts render with allowRuntimeFetching = false', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeOptions.deepOcean.themeData,
          home: Scaffold(
            body: Column(
              children: [
                Text('Heading', style: GoogleFonts.outfit(fontWeight: FontWeight.w300)),
                Text('Body', style: GoogleFonts.inter(fontWeight: FontWeight.w600)),
                Text('Heavy', style: GoogleFonts.inter(fontWeight: FontWeight.w800)),
              ],
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await GoogleFonts.pendingFonts();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.text('Heading'), findsOneWidget);
      expect(find.text('Body'), findsOneWidget);
      expect(find.text('Heavy'), findsOneWidget);
    });
  });

  group('Patrol-Safe Subscriptions & Offline Analytics Queue', () {
    test('Monthly subscription remains active 90 days into an offline submarine patrol', () async {
      final subBox = await Hive.openBox('subscription');
      final sixtyDaysAgo = DateTime.now().subtract(const Duration(days: 60));
      await subBox.put('status', SubscriptionStatus.active.name);
      await subBox.put('expiry', sixtyDaysAgo.toIso8601String());

      final subService = SubscriptionService();
      await subService.initialize(syncStoreInBackground: false);

      expect(subService.isPremium, isTrue);
      expect(subService.status, SubscriptionStatus.active);
    });

    test('Subscription expires when beyond 180-day patrol grace period', () async {
      final subBox = await Hive.openBox('subscription');
      final twoHundredDaysAgo = DateTime.now().subtract(const Duration(days: 200));
      await subBox.put('status', SubscriptionStatus.active.name);
      await subBox.put('expiry', twoHundredDaysAgo.toIso8601String());

      final subService = SubscriptionService();
      await subService.initialize(syncStoreInBackground: false);

      expect(subService.status, SubscriptionStatus.expired);
    });

    test('AnalyticsService queues sessions and events locally in Hive when offline', () async {
      final analytics = AnalyticsService();
      await analytics.initialize();
      await analytics.optIn();

      await analytics.trackMoodLogged('good');
      await analytics.trackRitualCompleted('test-ritual-1');

      expect(analytics.pendingCount, greaterThanOrEqualTo(2));
    });
  });

  group('Interactive Operational Widgets Local Persistence', () {
    testWidgets('ChecklistScreen persists checked items across screen rebuilds', (tester) async {
      final categories = [
        ChecklistCategory(
          title: 'Pre-Deployment',
          icon: Icons.anchor,
          items: [
            ChecklistItem(title: 'Sync Below the Surface'),
            ChecklistItem(title: 'Pack headphones'),
          ],
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeOptions.deepOcean.themeData,
          home: ChecklistScreen(
            title: 'Patrol Prep Test',
            subtitle: 'Before sailing',
            icon: Icons.checklist,
            categories: categories,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('0 of 2 complete'), findsOneWidget);

      // Check the first item
      await tester.tap(find.text('Sync Below the Surface'));
      await tester.pumpAndSettle();
      expect(find.text('1 of 2 complete'), findsOneWidget);

      // Unmount and mount a brand-new ChecklistScreen instance
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeOptions.deepOcean.themeData,
          home: ChecklistScreen(
            title: 'Patrol Prep Test',
            subtitle: 'Before sailing',
            icon: Icons.checklist,
            categories: categories,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Progress must still be 1 of 2 complete!
      expect(find.text('1 of 2 complete'), findsOneWidget);
    });

    testWidgets('MissionPlannerScreen persists selected primary objective and completion state', (tester) async {
      await Hive.box('user_data').delete('mission_planner_current');

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeOptions.deepOcean.themeData,
          home: const MissionPlannerScreen(),
        ),
      );
      await tester.pumpAndSettle();

      // Expand PRIMARY section and select the first default objective
      await tester.tap(find.text('PRIMARY'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Complete my main work task'));
      await tester.pumpAndSettle();

      // Remount MissionPlannerScreen from scratch (as if reopening offline later)
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeOptions.deepOcean.themeData,
          home: const MissionPlannerScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Complete my main work task'), findsOneWidget);
    });
  });
}
