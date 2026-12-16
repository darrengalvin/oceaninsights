import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:provider/provider.dart';

import 'core/providers/user_provider.dart';
import 'core/providers/mood_provider.dart';
import 'core/providers/theme_provider.dart';
import 'core/services/content_service.dart';
import 'core/services/content_sync_service.dart';
import 'core/services/ui_sound_service.dart';
import 'core/services/ui_preferences_service.dart';
import 'core/services/analytics_service.dart';
import 'core/services/notification_service.dart';
import 'core/services/subscription_service.dart';
import 'core/services/deep_link_service.dart';
import 'core/services/offline_sync_service.dart';
import 'features/splash/screens/splash_screen.dart';
import 'features/onboarding/screens/onboarding_screen.dart';
import 'features/home/screens/home_screen.dart';
import 'features/scenarios/services/scenario_service.dart';
import 'features/scenarios/models/user_response_profile.dart';
import 'features/rituals/services/ritual_service.dart';
import 'features/rituals/services/ritual_topics_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Disable runtime HTTP font fetching — Inter & Outfit are bundled in assets/fonts/
  GoogleFonts.config.allowRuntimeFetching = false;
  
  // Initialise Hive for local storage
  await Hive.initFlutter();
  
  // Register Hive adapters
  if (!Hive.isAdapterRegistered(10)) {
    Hive.registerAdapter(UserResponseProfileAdapter());
  }
  
  await Hive.openBox('user_data');
  await Hive.openBox('mood_entries');
  await Hive.openBox('settings');
  await Hive.openBox('health_tracker');
  
  // Initialise all local/offline caches (zero blocking network calls before runApp)
  await ContentService.instance.init();
  await ScenarioService.instance.initialize();
  await RitualService().initialize();
  await RitualTopicsService().initialize();
  await UIPreferencesService().initialize();
  await UISoundService().initialize();
  await AnalyticsService().initialize();
  await NotificationService().initialize();
  await SubscriptionService().initialize();
  await ContentSyncService().init();

  // Start background offline/online sync coordinator (non-blocking)
  OfflineSyncService().initialize();
  
  // Set preferred orientations
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  
  runApp(const BelowTheSurfaceApp());
}

class BelowTheSurfaceApp extends StatefulWidget {
  const BelowTheSurfaceApp({super.key});

  @override
  State<BelowTheSurfaceApp> createState() => _BelowTheSurfaceAppState();
}

class _BelowTheSurfaceAppState extends State<BelowTheSurfaceApp> with WidgetsBindingObserver {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    DeepLinkService().initialize(_navigatorKey);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      OfflineSyncService().onAppPaused();
    }
    if (state == AppLifecycleState.resumed) {
      OfflineSyncService().onAppResumed();
    }
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => UserProvider()),
        ChangeNotifierProvider(create: (_) => MoodProvider()),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider.value(value: ScenarioService.instance),
        ChangeNotifierProvider.value(value: UIPreferencesService()),
        ChangeNotifierProvider.value(value: RitualTopicsService()),
        ChangeNotifierProvider.value(value: OfflineSyncService()),
      ],
      child: Consumer2<UserProvider, ThemeProvider>(
        builder: (context, userProvider, themeProvider, _) {
          final isLightTheme = themeProvider.themeData.brightness == Brightness.light;
          
          SystemChrome.setSystemUIOverlayStyle(
            SystemUiOverlayStyle(
              statusBarColor: Colors.transparent,
              statusBarIconBrightness: isLightTheme ? Brightness.dark : Brightness.light,
              systemNavigationBarColor: themeProvider.themeData.scaffoldBackgroundColor,
              systemNavigationBarIconBrightness: isLightTheme ? Brightness.dark : Brightness.light,
            ),
          );
          
          return MaterialApp(
            title: 'Below the Surface',
            debugShowCheckedModeBanner: false,
            navigatorKey: _navigatorKey,
            theme: themeProvider.themeData,
            darkTheme: themeProvider.themeData,
            themeMode: isLightTheme ? ThemeMode.light : ThemeMode.dark,
            home: SplashScreen(
              nextScreen: userProvider.isOnboarded 
                  ? const HomeScreen() 
                  : const OnboardingScreen(),
            ),
          );
        },
      ),
    );
  }
}
