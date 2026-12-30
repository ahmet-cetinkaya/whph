import 'package:flutter/material.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:whph/core/application/features/sync/services/background_sync_service.dart';
import 'package:whph/core/domain/shared/constants/app_info.dart';
import 'package:whph/presentation/ui/app/services/app_initialization_service.dart';
import 'package:whph/presentation/ui/app/services/app_lifecycle_service.dart';
import 'package:whph/presentation/ui/shared/constants/app_routes.dart';
import 'package:acore/acore.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/shared/services/abstraction/i_setup_service.dart';
import 'package:whph/presentation/ui/features/about/services/abstraction/i_support_dialog_service.dart';
import 'package:whph/presentation/ui/features/about/services/abstraction/i_changelog_dialog_service.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_system_tray_service.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_theme_service.dart';
import 'package:whph/presentation/ui/shared/services/background_translation_service.dart';
import 'package:whph/presentation/ui/shared/state/app_startup_error_state.dart';
import 'package:whph/presentation/ui/shared/widgets/startup_error_screen.dart';
import 'package:whph/presentation/ui/shared/services/startup_error_reporter_service.dart';
import 'package:whph/presentation/ui/shared/utils/context_manager.dart';
import 'package:whph/presentation/ui/shared/services/mcp_runtime_service.dart';

class App extends StatefulWidget {
  const App({
    super.key,
    required this.navigatorKey,
    required this.container,
    this.startupErrorState,
    this.initialRoute,
  });

  static final GlobalKey repaintBoundaryKey = GlobalKey();

  final GlobalKey<NavigatorState> navigatorKey;
  final IContainer container;
  final AppStartupErrorState? startupErrorState;
  final String? initialRoute;

  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> {
  late final AppInitializationService _initializationService;
  late final AppLifecycleService _lifecycleService;
  late final IThemeService _themeService;

  @override
  void initState() {
    super.initState();

    _initializationService = AppInitializationService(
      widget.container.resolve<Mediator>(),
      widget.container.resolve<ISupportDialogService>(),
      widget.container.resolve<IChangelogDialogService>(),
      widget.container.resolve<ISetupService>(),
    );

    _lifecycleService = AppLifecycleService(
      widget.container.resolve<ISystemTrayService>(),
      widget.container.resolve<McpRuntimeService>(),
      onResumed: () => widget.container.resolve<BackgroundSyncService>().onAppVisible(),
    );

    _themeService = widget.container.resolve<IThemeService>();

    _lifecycleService.initialize();
    _initializeApp();
  }

  @override
  void dispose() {
    _lifecycleService.dispose();
    ContextManager.clearContext();
    super.dispose();
  }

  /// Initialize app-level services and dialogs
  void _initializeApp() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _waitForNavigatorContext();
    });
  }

  /// Wait for navigator context to be available before initializing
  void _waitForNavigatorContext() {
    if (widget.navigatorKey.currentContext != null) {
      _runInitialization();
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.navigatorKey.currentContext != null) {
        _runInitialization();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.navigatorKey.currentContext != null) {
            _runInitialization();
          }
        });
      }
    });
  }

  /// Run initialization once context is available
  Future<void> _runInitialization() async {
    final navContext = widget.navigatorKey.currentContext;
    if (navContext != null) {
      ContextManager.setContext(navContext);
    }
    await _initializationService.initializeApp(widget.navigatorKey);
    await _saveCurrentLocaleForNotifications();
  }

  /// Save the current locale to ensure notifications work in background
  Future<void> _saveCurrentLocaleForNotifications() async {
    try {
      final currentLocale = context.locale.languageCode;
      await BackgroundTranslationService().saveCurrentLocale(currentLocale);
    } catch (e) {
      // Error handled silently to not block app initialization
    }
  }

  @override
  Widget build(BuildContext context) {
    final startupErrorState = widget.startupErrorState ?? AppStartupErrorState();
    if (startupErrorState.hasStartupError) {
      final backgroundTranslationService = BackgroundTranslationService();
      final errorReporter = StartupErrorReporterService(startupErrorState, backgroundTranslationService);

      return StartupErrorScreen(
        errorState: startupErrorState,
        translationService: backgroundTranslationService,
        onReportError: errorReporter.reportError,
      );
    }

    return StreamBuilder<void>(
      stream: _themeService.themeChanges,
      builder: (context, snapshot) {
        return RepaintBoundary(
          key: App.repaintBoundaryKey,
          child: MaterialApp(
            navigatorKey: widget.navigatorKey,
            localizationsDelegates: context.localizationDelegates,
            supportedLocales: context.supportedLocales,
            locale: context.locale,
            title: AppInfo.name,
            theme: _themeService.themeData,
            debugShowCheckedModeBanner: false,
            onGenerateRoute: AppRoutes.onGenerateRoute,
            initialRoute: widget.initialRoute ?? AppRoutes.defaultRouteName,
            onGenerateInitialRoutes: AppRoutes.buildInitialRoutes,
          ),
        );
      },
    );
  }
}
