import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:hive/hive.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/scenario.dart';
import '../models/protocol.dart';
import '../models/user_response_profile.dart';

/// Service for managing scenarios, protocols, and user progress
/// Syncs from Supabase when online, works offline from Hive
class ScenarioService extends ChangeNotifier {
  static final ScenarioService instance = ScenarioService._internal();
  ScenarioService._internal();
  
  factory ScenarioService() => instance;
  static const String _scenariosBox = 'scenarios';
  static const String _protocolsBox = 'protocols';
  static const String _contentPacksBox = 'content_packs';
  static const String _userProfileBox = 'user_response_profile';
  static const String _syncMetaKey = 'scenario_sync_version';
  static const Duration _networkTimeout = Duration(seconds: 8);

  SupabaseClient get _supabase => Supabase.instance.client;

  /// Initialize scenario service and open Hive boxes (instant offline; never blocks startup)
  Future<void> initialize() async {
    await Hive.openBox(_scenariosBox);
    await Hive.openBox(_protocolsBox);
    await Hive.openBox(_contentPacksBox);
    await Hive.openBox(_userProfileBox);

    if (getAllScenarios().isEmpty || getAllProtocols().isEmpty) {
      await _loadBundledSeed();
    }

    debugPrint('✅ Scenario service initialized (${getAllScenarios().length} scenarios, ${getAllProtocols().length} protocols)');
  }

  Future<void> _loadBundledSeed() async {
    try {
      final raw = await rootBundle.loadString('assets/data/offline_seed.json');
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final seed = decoded['scenarios'] as Map<String, dynamic>?;
      if (seed == null) return;

      final packs = (seed['packs'] as List? ?? [])
          .map((p) => ContentPack.fromJson(Map<String, dynamic>.from(p as Map)))
          .toList();
      final scenarios = (seed['scenarios'] as List? ?? []).map((s) {
        final json = Map<String, dynamic>.from(s as Map);
        final optionsData = json['options'] as List<dynamic>?;
        final options = optionsData?.map((opt) {
              final optMap = Map<String, dynamic>.from(opt as Map);
              optMap['perspective_shifts'] = optMap['perspective_shifts'] ?? [];
              return ScenarioOption.fromJson(optMap);
            }).toList() ??
            [];
        json['options'] = options.map((o) => o.toJson()).toList();
        return Scenario.fromJson(json);
      }).toList();
      final protocols = (seed['protocols'] as List? ?? [])
          .map((p) => Protocol.fromJson(Map<String, dynamic>.from(p as Map)))
          .toList();

      if (packs.isNotEmpty && getContentPacks().isEmpty) {
        await _saveContentPacksLocally(packs);
      }
      if (scenarios.isNotEmpty && getAllScenarios().isEmpty) {
        await _saveScenariosLocally(scenarios);
      }
      if (protocols.isNotEmpty && getAllProtocols().isEmpty) {
        await _saveProtocolsLocally(protocols);
      }
      debugPrint('📦 Loaded bundled offline Scenarios seed (${scenarios.length} scenarios, ${protocols.length} protocols)');
    } catch (e) {
      debugPrint('ℹ️ Bundled Scenarios seed not loaded: $e');
    }
  }

  /// Reset user's scenario response profile while preserving offline scenario/protocol caches
  Future<void> clearUserProfile() async {
    if (!Hive.isBoxOpen(_userProfileBox)) {
      await Hive.openBox(_userProfileBox);
    }
    final profile = getUserProfile();
    profile.reset();
    notifyListeners();
  }

  /// Get user's response profile (create if doesn't exist)
  UserResponseProfile getUserProfile() {
    final box = Hive.box(_userProfileBox);
    UserResponseProfile? profile = box.get('profile');
    
    if (profile == null) {
      profile = UserResponseProfile();
      box.put('profile', profile);
      debugPrint('✅ Created new user response profile');
    }
    
    return profile;
  }

  /// Record a scenario choice
  void recordChoice({
    required String scenarioId,
    required String optionId,
    required String context,
    required List<String> tags,
    required String riskLevel,
  }) {
    final profile = getUserProfile();
    profile.recordChoice(
      scenarioId: scenarioId,
      context: context,
      tags: tags,
      riskLevel: riskLevel,
    );
    debugPrint('✅ Recorded choice: $optionId for scenario $scenarioId');
  }

  /// Sync scenarios from Supabase (when online)
  Future<bool> syncScenarios() async {
    try {
      debugPrint('🔄 Syncing scenarios from Supabase...');

      // Check when we last synced
      final lastSyncTime = _getLastSyncTime();
      final now = DateTime.now();
      final timeSinceSync = now.difference(lastSyncTime);

      // Get remote scenario count to detect changes (-1 if offline)
      final remoteCount = await _getRemoteScenarioCount();
      if (remoteCount < 0) {
        return false;
      }
      final localCount = getAllScenarios().length;

      debugPrint('📊 Scenarios: local=$localCount, remote=$remoteCount, last sync=${timeSinceSync.inMinutes}m ago');

      // Sync if:
      // 1. More content on server
      // 2. First time (no local content)
      // 3. Been more than 6 hours since last sync
      if (remoteCount > localCount || localCount == 0 || timeSinceSync.inHours >= 6) {
        debugPrint('🔄 Syncing: ${remoteCount - localCount} new items or scheduled refresh');
      } else {
        debugPrint('✅ Content up to date ($localCount scenarios)');
        return true;
      }

      // Fetch content packs
      final packsResponse = await _supabase
          .from('content_packs')
          .select()
          .eq('published', true)
          .order('sort_order')
          .timeout(_networkTimeout);

      final packs = (packsResponse as List)
          .map((json) => ContentPack.fromJson(json))
          .toList();

      // Fetch scenarios with options and perspective shifts
      final scenariosResponse = await _supabase
          .from('scenarios')
          .select('''
            *,
            options:scenario_options(
              *,
              perspective_shifts(*)
            )
          ''')
          .eq('published', true)
          .timeout(_networkTimeout);

      final scenarios = (scenariosResponse as List).map((json) {
        // Flatten the options structure
        final optionsData = json['options'] as List<dynamic>?;
        final options = optionsData?.map((optionJson) {
          final shiftsData = optionJson['perspective_shifts'] as List<dynamic>?;
          optionJson['perspective_shifts'] = shiftsData ?? [];
          return ScenarioOption.fromJson(optionJson);
        }).toList() ?? [];

        json['options'] = options.map((o) => o.toJson()).toList();
        return Scenario.fromJson(json);
      }).toList();

      // Fetch protocols
      final protocolsResponse = await _supabase
          .from('protocols')
          .select()
          .eq('published', true)
          .timeout(_networkTimeout);

      final protocols = (protocolsResponse as List)
          .map((json) => Protocol.fromJson(json))
          .toList();

      // Save to local storage
      await _saveContentPacksLocally(packs);
      await _saveScenariosLocally(scenarios);
      await _saveProtocolsLocally(protocols);

      // Update last sync time
      _setLastSyncTime(DateTime.now());

      debugPrint('✅ Synced ${scenarios.length} scenarios, ${protocols.length} protocols');
      notifyListeners(); // Notify UI to refresh
      return true;
    } catch (e) {
      debugPrint('❌ Error syncing scenarios: $e');
      return false;
    }
  }

  /// Get all content packs (from local storage)
  List<ContentPack> getContentPacks() {
    final box = Hive.box(_contentPacksBox);
    return box.values
        .where((data) => data is String || data is Map) // Skip non-data entries
        .map((data) {
          try {
            // Handle both old format (Map) and new format (JSON string)
            final json = data is String
                ? jsonDecode(data) as Map<String, dynamic>
                : data as Map<String, dynamic>;
            return ContentPack.fromJson(json);
          } catch (e) {
            debugPrint('Error parsing content pack: $e');
            return null;
          }
        })
        .where((pack) => pack != null)
        .cast<ContentPack>()
        .toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
  }

  /// Get scenarios by content pack
  List<Scenario> getScenariosByPack(String packId) {
    final box = Hive.box(_scenariosBox);
    return box.values
        .where((data) => data is String || data is Map) // Skip non-data entries like sync metadata
        .map((data) {
          try {
            final json = data is String
                ? jsonDecode(data) as Map<String, dynamic>
                : data as Map<String, dynamic>;
            return Scenario.fromJson(json);
          } catch (e) {
            debugPrint('Error parsing scenario in pack: $e');
            return null;
          }
        })
        .where((s) => s != null && s.contentPackId == packId)
        .cast<Scenario>()
        .toList()
      ..sort((a, b) => a.difficulty.compareTo(b.difficulty));
  }

  /// Get all scenarios
  List<Scenario> getAllScenarios() {
    final box = Hive.box(_scenariosBox);
    return box.values
        .where((data) => data is String || data is Map) // Skip non-data entries like sync version
        .map((data) {
          try {
            final json = data is String
                ? jsonDecode(data) as Map<String, dynamic>
                : data as Map<String, dynamic>;
            return Scenario.fromJson(json);
          } catch (e) {
            debugPrint('Error parsing scenario: $e');
            return null;
          }
        })
        .where((s) => s != null)
        .cast<Scenario>()
        .toList();
  }

  /// Get scenario by ID
  Scenario? getScenario(String id) {
    final box = Hive.box(_scenariosBox);
    final data = box.get(id);
    if (data == null) return null;
    
    try {
      final json = data is String
          ? jsonDecode(data) as Map<String, dynamic>
          : data as Map<String, dynamic>;
      return Scenario.fromJson(json);
    } catch (e) {
      debugPrint('Error parsing scenario $id: $e');
      return null;
    }
  }

  /// Get random scenario (for daily drill)
  Scenario? getRandomScenario({String? context, int? difficulty}) {
    final scenarios = getAllScenarios();
    if (scenarios.isEmpty) return null;

    var filtered = scenarios;
    if (context != null) {
      filtered = filtered.where((s) => s.context.name == context).toList();
    }
    if (difficulty != null) {
      filtered = filtered.where((s) => s.difficulty == difficulty).toList();
    }

    if (filtered.isEmpty) return null;
    filtered.shuffle();
    return filtered.first;
  }

  /// Get all protocols
  List<Protocol> getAllProtocols() {
    final box = Hive.box(_protocolsBox);
    return box.values
        .where((data) => data is String || data is Map) // Skip non-data entries
        .map((data) {
          try {
            final json = data is String
                ? jsonDecode(data) as Map<String, dynamic>
                : data as Map<String, dynamic>;
            return Protocol.fromJson(json);
          } catch (e) {
            debugPrint('Error parsing protocol: $e');
            return null;
          }
        })
        .where((p) => p != null)
        .cast<Protocol>()
        .toList();
  }

  /// Get protocols by category
  List<Protocol> getProtocolsByCategory(ProtocolCategory category) {
    final box = Hive.box(_protocolsBox);
    return box.values
        .where((data) => data is String || data is Map) // Skip non-data entries
        .map((data) {
          try {
            final json = data is String
                ? jsonDecode(data) as Map<String, dynamic>
                : data as Map<String, dynamic>;
            return Protocol.fromJson(json);
          } catch (e) {
            debugPrint('Error parsing protocol by category: $e');
            return null;
          }
        })
        .where((p) => p != null && p.category == category)
        .cast<Protocol>()
        .toList();
  }

  /// Get protocol by ID
  Protocol? getProtocol(String id) {
    final box = Hive.box(_protocolsBox);
    final data = box.get(id);
    if (data == null) return null;
    
    try {
      final json = data is String
          ? jsonDecode(data) as Map<String, dynamic>
          : data as Map<String, dynamic>;
      return Protocol.fromJson(json);
    } catch (e) {
      debugPrint('Error parsing protocol $id: $e');
      return null;
    }
  }

  /// Get random protocol (for daily drill)
  Protocol? getRandomProtocol({ProtocolCategory? category}) {
    final protocols = getAllProtocols();
    if (protocols.isEmpty) return null;

    var filtered = protocols;
    if (category != null) {
      filtered = filtered.where((p) => p.category == category).toList();
    }

    if (filtered.isEmpty) return null;
    filtered.shuffle();
    return filtered.first;
  }

  /// Check if content needs syncing
  bool needsSync() {
    try {
      final box = Hive.box(_scenariosBox);
      return box.isEmpty;
    } catch (e) {
      return true;
    }
  }

  // Private helper methods

  Future<void> _saveContentPacksLocally(List<ContentPack> packs) async {
    final box = Hive.box(_contentPacksBox);
    await box.clear();
    for (final pack in packs) {
      await box.put(pack.id, jsonEncode(pack.toJson()));
    }
  }

  Future<void> _saveScenariosLocally(List<Scenario> scenarios) async {
    final box = Hive.box(_scenariosBox);
    await box.clear();
    for (final scenario in scenarios) {
      await box.put(scenario.id, jsonEncode(scenario.toJson()));
    }
  }

  Future<void> _saveProtocolsLocally(List<Protocol> protocols) async {
    final box = Hive.box(_protocolsBox);
    await box.clear();
    for (final protocol in protocols) {
      await box.put(protocol.id, jsonEncode(protocol.toJson()));
    }
  }

  DateTime _getLastSyncTime() {
    final box = Hive.box(_scenariosBox);
    final timestamp = box.get(_syncMetaKey) as String?;
    if (timestamp == null) {
      return DateTime(2000); // Very old date = needs sync
    }
    return DateTime.parse(timestamp);
  }

  void _setLastSyncTime(DateTime time) {
    final box = Hive.box(_scenariosBox);
    box.put(_syncMetaKey, time.toIso8601String());
  }

  Future<int> _getRemoteScenarioCount() async {
    try {
      final response = await _supabase
          .from('scenarios')
          .select('id')
          .eq('published', true)
          .timeout(_networkTimeout);
      return (response as List).length;
    } catch (e) {
      debugPrint('⚠️ Error getting remote count: $e');
      return -1;
    }
  }
}

