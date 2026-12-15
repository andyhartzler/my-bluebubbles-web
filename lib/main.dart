import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui';

import 'package:bluebubbles/features/mail/_tmail/tmail_ui_user/main/localizations/app_localizations_delegate.dart';

import 'package:adaptive_theme/adaptive_theme.dart';
import 'package:bitsdojo_window/bitsdojo_window.dart';
import 'package:bluebubbles/app/components/custom/custom_error_box.dart';
import 'package:bluebubbles/helpers/backend/startup_tasks.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/network/http_overrides.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/utils/window_effects.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/search/global_crm_search_dialog.dart';
import 'package:bluebubbles/app/layouts/startup/failure_to_start.dart';
import 'package:bluebubbles/app/layouts/setup/setup_view.dart';
import 'package:bluebubbles/app/layouts/startup/splash_screen.dart';
import 'package:bluebubbles/app/layouts/startup/myd_loading_screen.dart';
import 'package:bluebubbles/app/layouts/startup/password_screen.dart';
import 'package:bluebubbles/app/wrappers/theme_switcher.dart';
import 'package:bluebubbles/app/wrappers/titlebar_wrapper.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/config/crm_config.dart';
import 'package:bluebubbles/services/crm/supabase_service.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:bluebubbles/screens/crm/bulk_email_screen.dart';
import 'package:bluebubbles/screens/crm/bulk_message_screen.dart';
import 'package:bluebubbles/screens/crm/meetings_screen.dart';
import 'package:bluebubbles/features/committees/theme/brand_colors.dart';
import 'package:bluebubbles/features/committees/widgets/cors_aware_avatar.dart';
import 'package:bluebubbles/screens/crm/members_list_screen.dart';
import 'package:bluebubbles/screens/crm/chapters/chapters_hub_screen.dart';
import 'package:bluebubbles/screens/crm/chapters/chapter_navigation.dart';
import 'package:bluebubbles/screens/crm/events_screen.dart';
import 'package:bluebubbles/screens/crm/donor_command_center.dart';
import 'package:bluebubbles/screens/crm/member_portal/member_portal_management_screen.dart';
import 'package:bluebubbles/screens/crm/subscribers_screen.dart';
import 'package:bluebubbles/screens/crm/wallet_notification_composer.dart';
import 'package:bluebubbles/features/committees/screens/committees_dashboard_screen_lazy.dart';
// dashboard_screen.dart is deliberately NOT imported here. It was a dead import
// (no symbol from it is referenced in this file) and it reached the whole
// committees and candidates tree, which is what defeated
// committees_dashboard_screen_lazy.dart. DashboardShellScreen now mounts it
// through dashboard_screen_lazy.dart instead.
import 'package:bluebubbles/screens/crm/personalized_home/personalized_home_screen.dart';
import 'package:bluebubbles/screens/crm/dashboard_shell/dashboard_shell_screen.dart';
import 'package:bluebubbles/features/campaigns/screens/mautic_embed_screen.dart';
import 'package:bluebubbles/features/forms/screens/forms_main_screen_lazy.dart';
import 'package:bluebubbles/features/slack/screens/slack_management_screen.dart';
import 'package:bluebubbles/features/forms/services/jobs_service.dart';
import 'package:bluebubbles/features/mail/screens/mail_screen_lazy.dart';
import 'package:bluebubbles/features/mail/services/mail_api_client.dart';
import 'package:bluebubbles/screens/crm/surveys_screen.dart';
import 'package:bluebubbles/screens/crm/candidates_page_lazy.dart';
import 'package:bluebubbles/screens/crm/finances_page_lazy.dart';
import 'package:bluebubbles/screens/crm/superadmin/activity_screen.dart';
import 'package:bluebubbles/screens/crm/member_detail_screen.dart';
import 'package:collection/collection.dart';
import 'package:easy_debounce/easy_debounce.dart';
import 'package:provider/provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' hide Priority;
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:get/get.dart';
import 'package:google_ml_kit/google_ml_kit.dart' hide Message;
import 'package:intl/date_symbol_data_local.dart';
import 'package:local_auth/local_auth.dart';
import 'package:local_notifier/local_notifier.dart';
import 'package:path/path.dart' show join;
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:secure_application/secure_application.dart';
import 'package:system_tray/system_tray.dart' as st;
// `timezone/data/latest.dart` is deliberately NOT imported here. Loading the
// IANA database is now lazy, via lib/helpers/tz_location.dart, so it no longer
// runs on the critical path to first paint.
import 'package:timezone/timezone.dart' as tz;
import 'package:bluebubbles/helpers/tz_location.dart';
import 'package:tray_manager/tray_manager.dart';
import 'dart:js' as js;
import 'package:universal_html/html.dart' as html;
import 'package:universal_io/io.dart';
import 'package:window_manager/window_manager.dart';

import 'package:bluebubbles/screens/crm/member_detail/email_history_provider.dart';
import 'package:bluebubbles/features/ai_assistant/providers/ai_assistant_provider.dart';
import 'package:bluebubbles/features/ai_assistant/screens/ai_assistant_screen.dart';
import 'package:bluebubbles/features/ai_assistant/screens/knowledge_admin_screen.dart';
import 'package:bluebubbles/providers/user_session_provider.dart';
// Lazy shim: CommitteeHubScreen reaches committee_member_workspace_screen and
// from there most of the committees tree, so importing it eagerly here defeated
// committees_dashboard_screen_lazy.dart.
import 'package:bluebubbles/features/committees/screens/committee_hub_screen_lazy.dart';
import 'package:windows_taskbar/windows_taskbar.dart';

bool isAuthing = false;
final systemTray = st.SystemTray();
final LocalNotifier localNotifier = LocalNotifier();

@pragma('vm:entry-point')
//ignore: prefer_void_to_null
Future<Null> main(List<String> arguments) async {
  await initApp(false, arguments);
}

@pragma('vm:entry-point')
// ignore: prefer_void_to_null
Future<Null> bubble() async {
  await initApp(true, []);
}

//ignore: prefer_void_to_null
Future<Null> initApp(bool bubble, List<String> arguments) async {
  runZonedGuarded<Future<void>>(
    () async {
      WidgetsFlutterBinding.ensureInitialized();

      // Sentry must be initialized inside this zone (no appRunner) so the
      // zone error handler below and captureException share the same Hub.
      await initSentry();

      // Configure for fullscreen PWA experience
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.edgeToEdge,
        overlays: [SystemUiOverlay.top],
      );

      SystemChrome.setSystemUIOverlayStyle(
        const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.light,
          systemNavigationBarColor: Color(0xFF0d0d1a),
          systemNavigationBarIconBrightness: Brightness.light,
          systemNavigationBarDividerColor: Colors.transparent,
        ),
      );

      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]);

      // On web this used to be `await dotenv.load(...)`, which issues an HTTP
      // GET for `assets/.env`. pubspec.yaml deliberately does not ship that
      // asset (see the comment there: bundling it would publish secrets), so
      // the request always 404s, throws, and is swallowed by isOptional, after
      // a full network round trip that first paint waits on.
      //
      // `loadFromString` is the synchronous equivalent: it sets dotenv's
      // initialized flag with an empty map and performs no I/O, which is the
      // exact state the 404 produced. It must run rather than being skipped,
      // because CRMConfig reads `dotenv.env[...]` directly and that getter
      // throws NotInitializedError when load has never been called.
      //
      // Values on web come from the compile-time --dart-define block in
      // StartupTasks._resolveEnvValue, not from this file.
      if (kIsWeb) {
        dotenv.loadFromString(envString: '', isOptional: true);
      } else {
        await dotenv.load(fileName: '.env', isOptional: true);
      }

      if (CRMConfig.crmEnabled) {
        try {
          await CRMSupabaseService().initialize();
          Logger.info('CRM system initialized');
        } catch (e, s) {
          Logger.warn('CRM system failed to initialize: $e', trace: s);
        }
      }

      await StartupTasks.initStartupServices(isBubble: bubble);

      /* ----- RANDOM STUFF INITIALIZATION ----- */
      HttpOverrides.global = BadCertOverride();
      dynamic exception;
      StackTrace? stacktrace;

      // This assignment replaces the handler SentryFlutter.init installed;
      // Logger.error forwards to Sentry, so coverage is preserved.
      FlutterError.onError = (details) {
        Logger.error(
          "Rendering Error: ${details.exceptionAsString()}",
          error: details.exception,
          trace: details.stack,
        );
      };

      try {
        // Once all the services are initialized, we need to perform some
        // startup tasks to ensure that the app has the information it needs.
        StartupTasks.onStartup()
            .then((_) {
              Logger.info("Startup tasks completed");
            })
            .catchError((e, s) {
              Logger.error(
                "Failed to complete startup tasks!",
                error: e,
                trace: s,
              );
            });

        /* ----- DATE FORMATTING INITIALIZATION ----- */
        // Locale-scoped: the no-arg form initializes date symbols for EVERY
        // locale in the bundle before first paint.
        await initializeDateFormatting('en_US');

        /* ----- MEDIAKIT INITIALIZATION ----- */
        // Desktop and mobile only. On web `MediaKit` resolves to the stub in
        // lib/database/html/media_kit.dart via the conditional export in
        // models.dart, so this call is already an empty method there; the guard
        // just says so. Do NOT remove the conditional export in models.dart:
        // that is the mechanism keeping media_kit out of the web bundle.
        if (!kIsWeb) MediaKit.ensureInitialized();

        /* ----- TIME ZONE INITIALIZATION ----- */
        // Deliberately NOT initialized here. The old comment claimed the
        // Meetings panels call tz.getLocation() during render; they do not
        // (meetings_screen.dart contains no tz reference at all), and first
        // paint is the auth gate, which reaches no tz consumer. Loading the
        // IANA blob is now lazy: every consumer goes through tzLocation() in
        // lib/helpers/tz_location.dart, which initializes on first lookup.

        /* ----- SPLASH SCREEN INITIALIZATION ----- */
        if (!ss.settings.finishedSetup.value && !kIsWeb && !kIsDesktop) {
          runApp(
            MaterialApp(
              home: SplashScreen(shouldNavigate: false),
              theme: ThemeData(
                colorScheme: ColorScheme.fromSwatch(
                  backgroundColor:
                      PlatformDispatcher.instance.platformBrightness ==
                          Brightness.dark
                      ? Colors.black
                      : Colors.white,
                ),
              ),
            ),
          );
        }

        /* ----- ANDROID SPECIFIC INITIALIZATION ----- */
        if (!kIsWeb && !kIsDesktop) {
          /* ----- LOCAL TIME ZONE DETECTION ----- */
          try {
            // tzLocation() initializes the IANA database on first use, which
            // is what the removed tz.initializeTimeZones() above used to do
            // for this call site.
            tz.setLocalLocation(
              tzLocation(await FlutterTimezone.getLocalTimezone()),
            );
          } catch (e) {
            debugPrint('main.initTimezone error: $e');
          }

          /* ----- MLKIT INITIALIZATION ----- */
          if (!await EntityExtractorModelManager().isModelDownloaded(
            EntityExtractorLanguage.english.name,
          )) {
            EntityExtractorModelManager().downloadModel(
              EntityExtractorLanguage.english.name,
              isWifiRequired: false,
            );
          }
        }

        /* ----- DESKTOP SPECIFIC INITIALIZATION ----- */
        if (kIsDesktop) {
          /* ----- WINDOW INITIALIZATION ----- */
          await windowManager.ensureInitialized();
          await windowManager.setPreventClose(ss.settings.closeToTray.value);
          await windowManager.setTitle('Missouri Young Democrats CRM');
          await Window.initialize();
          if (Platform.isWindows) {
            await Window.hideWindowControls();
          } else if (Platform.isLinux) {
            await windowManager.setTitleBarStyle(
              ss.settings.useCustomTitleBar.value
                  ? TitleBarStyle.hidden
                  : TitleBarStyle.normal,
            );
          }
          windowManager.addListener(DesktopWindowListener.instance);
          doWhenWindowReady(() async {
            await windowManager.setMinimumSize(const Size(300, 300));
            Display primary = await ScreenRetriever.instance
                .getPrimaryDisplay();

            Size size = await windowManager.getSize();
            double width = ss.prefs.getDouble("window-width") ?? size.width;
            double height = ss.prefs.getDouble("window-height") ?? size.height;

            width = width.clamp(300, max(300, primary.size.width));
            height = height.clamp(300, max(300, primary.size.height));
            await windowManager.setSize(Size(width, height));
            await ss.prefs.setDouble("window-width", width);
            await ss.prefs.setDouble("window-height", height);

            await windowManager.setAlignment(Alignment.center);
            Offset offset = await windowManager.getPosition();
            double? posX = ss.prefs.getDouble("window-x") ?? offset.dx;
            double? posY = ss.prefs.getDouble("window-y") ?? offset.dy;

            posX = posX.clamp(0, max(0, primary.size.width - width));
            posY = posY.clamp(0, max(0, primary.size.height - height));
            await windowManager.setPosition(Offset(posX, posY), animate: true);
            await ss.prefs.setDouble("window-x", posX);
            await ss.prefs.setDouble("window-y", posY);

            await windowManager.setTitle('Missouri Young Democrats CRM');
            if (arguments.firstOrNull != "minimized") {
              await windowManager.show();
            }
            if (!(ss.canAuthenticate && ss.settings.shouldSecure.value)) {
              chats.init();
              socket;
            }
          });
        }

        /* ----- EMOJI FONT INITIALIZATION ----- */
        fs.checkFont();
      } catch (e, s) {
        Logger.error("Failure during app initialization!", error: e, trace: s);
        exception = e;
        stacktrace = s;
      }

      if (exception == null) {
        /* ----- THEME INITIALIZATION ----- */
        ThemeData light = ThemeStruct.getLightTheme().data;
        ThemeData dark = ThemeStruct.getDarkTheme().data;

        final tuple = ts.getStructsFromData(light, dark);
        light = tuple.item1;
        dark = tuple.item2;

        runApp(Main(lightTheme: light, darkTheme: dark));
      } else {
        runApp(FailureToStart(e: exception, s: stacktrace));
        throw Exception("$exception $stacktrace");
      }
    },
    (dynamic error, StackTrace stackTrace) {
      // Logger.error forwards to Sentry.
      Logger.error("Unhandled Exception", trace: stackTrace, error: error);
    },
  );
}

/// Public ingest key for missouri-young-democrats/flutter. Overridable at
/// build time via --dart-define=SENTRY_DSN=...
const String _sentryDsn = String.fromEnvironment(
  'SENTRY_DSN',
  defaultValue:
      'https://6ef788bee25787742e7344935cbd4143@o4511748765253632.ingest.us.sentry.io/4511748770168832',
);

Future<void> initSentry() async {
  // Release builds only — local `flutter run` sessions stay out of Sentry.
  if (!kReleaseMode || _sentryDsn.isEmpty) return;
  try {
    await SentryFlutter.init((options) {
      options.dsn = _sentryDsn;
      options.environment = 'production';
      const release = String.fromEnvironment('SENTRY_RELEASE');
      if (release.isNotEmpty) options.release = release;
      options.tracesSampleRate = 0.2;
      // Only attach distributed-tracing headers (sentry-trace, baggage) to our
      // own Supabase origin so third-party URLs can never be broken by CORS
      // preflight rejections.
      const supabaseUrlDefine = String.fromEnvironment('SUPABASE_URL');
      const supabaseUrlNextDefine =
          String.fromEnvironment('NEXT_PUBLIC_SUPABASE_URL');
      final supabaseOrigin = supabaseUrlDefine.isNotEmpty
          ? supabaseUrlDefine
          : (supabaseUrlNextDefine.isNotEmpty
                ? supabaseUrlNextDefine
                : 'https://faajpcarasilbfndzkmd.supabase.co');
      final supabaseHost = Uri.tryParse(supabaseOrigin)?.host ?? '';
      options.tracePropagationTargets
        ..clear()
        ..add(
          supabaseHost.isNotEmpty
              ? '^https://${RegExp.escape(supabaseHost)}/'
              : r'^https://faajpcarasilbfndzkmd\.supabase\.co/',
        );
      options.sendDefaultPii = false;
      // Failed HTTP requests (Supabase, BlueBubbles, edge fns) become events.
      options.captureFailedRequests = true;
      options.beforeSend = (event, hint) {
        final url = event.request?.url ?? '';
        final status = event.contexts.response?.statusCode;

        // A browser fetch that never produced a response at all is a transport
        // abort, not a server fault: WebKit rejects with 'Load failed' and
        // Chromium/Firefox with 'Failed to fetch' when the tab is backgrounded,
        // the page navigates away, or the connection drops mid-request. No
        // server can emit those strings, and the event carries no status code
        // and no stack trace, so there is nothing in it to action.
        //
        // This was previously scoped to the mail-list edge fn only, which was
        // the wrong axis: FLUTTER-1 and FLUTTER-5 together carried 134 events
        // in 30d spread across 20+ distinct URLs (mautic-auth, verify-phone,
        // mail-identities-get, form_submissions, subscribers, candidates,
        // members, ...), which is what a backgrounded tab looks like and not
        // what a broken endpoint looks like. Keying on the exception shape
        // covers all of them and drops the URL special case.
        //
        // The trade, stated rather than hidden: a CORS/deploy break also
        // surfaces as 'Failed to fetch'. That case is systemic — every call to
        // the endpoint fails, for every user, continuously — where an abort is
        // sporadic and spread across endpoints. SentryHttpClient still records
        // every request as a breadcrumb, so the request is not lost; it stops
        // being an error-level event of its own.
        if (status == null) {
          final message = [
            event.throwable?.toString() ?? '',
            ...?event.exceptions?.map((e) => '${e.type} ${e.value}'),
          ].join(' ');
          if (message.contains('Load failed') ||
              message.contains('Failed to fetch')) {
            return null;
          }
        }

        // gotrue clears the local session and fires signedOut BEFORE it calls
        // /auth/v1/logout, then swallows 401/403/404 from that call on
        // purpose: an expired or already revoked JWT still means the user is
        // signed out (gotrue 2.20.0, GoTrueClient.signOut). SentryHttpClient
        // wraps the transport underneath that catch, so captureFailedRequests
        // files the swallowed response as an error anyway. Our own session
        // expiry path calls signOut() precisely when the token is stale, so
        // this fires on normal sign-out. Drop only the codes gotrue ignores;
        // a 500 from logout is still a real fault and still reports.
        if (url.contains('/auth/v1/logout')) {
          if (status == 401 || status == 403 || status == 404) {
            return null;
          }
        }

        // The same class on the two other gotrue endpoints the login screen
        // drives, both of which are the user being told something rather than
        // anything being broken, and both of which password_screen.dart already
        // catches as AuthException and renders in the form:
        //   /auth/v1/verify 403 — the emailed code was mistyped or has expired
        //   /auth/v1/otp    429 — Supabase's own OTP rate limiter, doing its job
        // Every other status on both still reports: a 500 on verify is a real
        // fault, and a 400 on otp means we sent a malformed request.
        if (url.contains('/auth/v1/verify') && status == 403) {
          return null;
        }
        if (url.contains('/auth/v1/otp') && status == 429) {
          return null;
        }

        // FLUTTER-6 and FLUTTER-Y: one framework defect under two groups, split
        // only by whether the microtask or the frame-callback path reached it.
        // Flutter's MultiSelectableSelectionContainerDelegate._flushAdditions
        // sorts newly registered selectables with compareOrder, and the
        // comparator reads Selectable.boundingBoxes -> RenderBox.size on a
        // selectable that was attached but never laid out, which throws
        // StateError('RenderBox was not laid out: ...') out of box.dart. Every
        // frame in both stacks is selectable_region.dart on 3.41.8; none is
        // ours. It is flutter/flutter#151536, open and P2, and the PR that
        // would fix it (#184900) is unmerged and contested by the framework
        // reviewer as reactive. The selectables come from route content that an
        // opaque route above it has pushed offstage: _RenderTheatre skips
        // layout for obscured overlay entries, so a rebuild underneath a pushed
        // route registers a selectable that has no size when the flush runs.
        // We cannot avoid it without either dropping SelectionArea, which costs
        // text selection across the CRM, or swapping it in and out of the tree,
        // which rebuilds every screen's subtree and loses its state on every
        // dialog. So this is a REPORTING change, not a fix: the defect still
        // happens, it is non-fatal (the frame's selection update is skipped and
        // the app keeps running), and it is not actionable here.
        //
        // The discriminator is the Array.sort frame, not the message. Sorting
        // is the only way our own code could reach this exception without a
        // frame of ours on the stack, and nothing we sort reads a RenderBox:
        // the dashboard comparators sort DashboardWidgetConfig by gridY/gridX,
        // and our four RenderBox.size readers (ballot_row,
        // submission_review_body, section_nav_bar, committee_canvas_tab) are
        // scroll-position and capture helpers with no comparator anywhere near
        // them. Message alone would have been too wide: dashboard_screen.dart
        // records a history of real 'RenderBox was not laid out' faults of our
        // own, and those must keep reporting.
        //
        // beforeSend runs before upload, so the frames here are the raw dart2js
        // stack: filenames are main.dart.js and the selectable_region.dart
        // names only appear after Sentry applies the source maps. The JS
        // 'at Array.sort (<anonymous>)' frame survives as an unparsed frame
        // whose `function` carries that text, which is why the match is on
        // function and not on fileName.
        for (final ex in event.exceptions ?? const []) {
          if (!(ex.value ?? '').contains('RenderBox was not laid out')) {
            continue;
          }
          final frames = ex.stackTrace?.frames;
          if (frames == null) continue;
          if (frames.any((f) => (f.function ?? '').contains('Array.sort'))) {
            return null;
          }
        }

        return event;
      };
    });
  } catch (e, s) {
    // Sentry being unreachable must never block app boot.
    Logger.warn('Sentry failed to initialize: $e', trace: s);
  }
}

class DesktopWindowListener extends WindowListener {
  DesktopWindowListener._();

  static final DesktopWindowListener instance = DesktopWindowListener._();

  @override
  void onWindowFocus() {
    ls.open();
  }

  @override
  void onWindowBlur() {
    ls.close();
  }

  @override
  void onWindowResized() async {
    Size size = await windowManager.getSize();
    await ss.prefs.setDouble("window-width", size.width);
    await ss.prefs.setDouble("window-height", size.height);
  }

  @override
  void onWindowMoved() async {
    Offset offset = await windowManager.getPosition();
    await ss.prefs.setDouble("window-x", offset.dx);
    await ss.prefs.setDouble("window-y", offset.dy);
  }

  @override
  void onWindowEvent(String eventName) async {
    switch (eventName) {
      case "hide":
        await setSystemTrayContextMenu(windowHidden: true);
        break;
      case "show":
        await setSystemTrayContextMenu(windowHidden: false);
        break;
    }
  }

  @override
  void onWindowClose() async {
    if (await windowManager.isPreventClose()) {
      await windowManager.hide();
    }
  }
}

class Main extends StatelessWidget {
  final ThemeData darkTheme;
  final ThemeData lightTheme;

  const Main({super.key, required this.lightTheme, required this.darkTheme});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<EmailHistoryProvider>(
          create: (_) => EmailHistoryProvider(),
        ),
        ChangeNotifierProvider<AIAssistantProvider>(
          create: (_) => AIAssistantProvider(),
        ),
        ChangeNotifierProvider<UserSessionProvider>(
          create: (_) => UserSessionProvider(),
        ),
      ],
      child: AdaptiveTheme(
        light: lightTheme.copyWith(
          textSelectionTheme: TextSelectionThemeData(
            selectionColor: lightTheme.colorScheme.primary,
          ),
        ),
        dark: darkTheme.copyWith(
          textSelectionTheme: TextSelectionThemeData(
            selectionColor: darkTheme.colorScheme.primary,
          ),
        ),
        initial: AdaptiveThemeMode.system,
        builder: (theme, darkTheme) => GetMaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'Missouri Young Democrats CRM',
          theme: theme.copyWith(
            appBarTheme: theme.appBarTheme.copyWith(elevation: 0.0),
          ),
          darkTheme: darkTheme.copyWith(
            appBarTheme: darkTheme.appBarTheme.copyWith(elevation: 0.0),
          ),
          navigatorKey: ns.key,
          navigatorObservers: [SentryNavigatorObserver()],
          scrollBehavior: const MaterialScrollBehavior().copyWith(
            // Specifically for GNU/Linux & Android-x86 family, where touch isn't interpreted as a drag device by Flutter apparently.
            dragDevices: Platform.isLinux || Platform.isAndroid
                ? PointerDeviceKind.values.toSet()
                : null,
            // Prevent scrolling with multiple fingers accelerating the scrolling
            multitouchDragStrategy: MultitouchDragStrategy.latestPointer,
          ),
          getPages: [
            GetPage(
              name: '/crm/donors',
              page: () => const _AuthenticatedRouteGuard(
                requireExecutive: true,
                child: DonorCommandCenter(),
              ),
            ),
            GetPage(
              name: '/ai-assistant',
              page: () => const _AuthenticatedRouteGuard(
                child: AIAssistantScreen(),
              ),
            ),
            GetPage(
              name: '/ai-assistant/admin',
              page: () => const _AuthenticatedRouteGuard(
                requireExecutive: true,
                child: KnowledgeAdminScreen(),
              ),
            ),
          ],
          // A URL that matches nothing above must never be fatal. Without this
          // GetX's generator returns null, Flutter's NavigatorState._routeNamed
          // null-checks it, and the app dies with "Null check operator used on
          // a null value" before anything renders. That is what happened to an
          // exec on 2026-07-28 at 23:53 who opened the sign-in link from their
          // email on a phone: white screen, no error, no way forward.
          // Falling back to the auth gate means an unexpected link drops you at
          // sign-in instead of a crash.
          unknownRoute: GetPage(
            name: '/notfound',
            page: () => SupabaseAuthGate(child: const AuthenticatedApp()),
          ),
          home: SupabaseAuthGate(child: const AuthenticatedApp()),
          // Register tmail's AppLocalizationsDelegate alongside the
          // Flutter defaults. The mail screen does
          // `AppLocalizations.of(context).<key>` from inside many of
          // its widgets (e.g. EmailViewBackButton, ToolbarWidgetState);
          // without the delegate, that returns null and rendering throws.
          // shouldReload returns false, so the delegate just adds the
          // string lookup without affecting the rest of the app.
          localizationsDelegates: const [
            AppLocalizationsDelegate(),
          ],
          // English only. The built-in Material and Cupertino delegates ship
          // English alone, and date formatting is initialized for en_US only.
          // Advertising tmail's other locales here let a browser set to German
          // or Russian resolve to that locale, which loaded no
          // MaterialLocalizations at all, so every decorated TextField threw
          // "Null check operator used on a null value" in
          // MaterialLocalizations.of (Sentry FLUTTER-18, and FLUTTER-19 and
          // FLUTTER-1A as the gesture fallout of the same broken field).
          supportedLocales: const [Locale('en', 'US')],
          shortcuts: {
            LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.comma):
                const OpenSettingsIntent(),
            LogicalKeySet(LogicalKeyboardKey.alt, LogicalKeyboardKey.keyN):
                const OpenNewChatCreatorIntent(),
            if (kIsDesktop)
              LogicalKeySet(
                LogicalKeyboardKey.control,
                LogicalKeyboardKey.keyN,
              ): const OpenNewChatCreatorIntent(),
            LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyF):
                const OpenSearchIntent(),
            LogicalKeySet(LogicalKeyboardKey.alt, LogicalKeyboardKey.keyR):
                const ReplyRecentIntent(),
            if (kIsDesktop)
              LogicalKeySet(
                LogicalKeyboardKey.control,
                LogicalKeyboardKey.keyR,
              ): const ReplyRecentIntent(),
            LogicalKeySet(LogicalKeyboardKey.alt, LogicalKeyboardKey.keyG):
                const StartIncrementalSyncIntent(),
            if (kIsDesktop)
              LogicalKeySet(
                LogicalKeyboardKey.control,
                LogicalKeyboardKey.shift,
                LogicalKeyboardKey.keyR,
              ): const StartIncrementalSyncIntent(),
            if (kIsDesktop)
              LogicalKeySet(
                LogicalKeyboardKey.control,
                LogicalKeyboardKey.keyG,
              ): const StartIncrementalSyncIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.shift,
              LogicalKeyboardKey.exclamation,
            ): const HeartRecentIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.shift,
              LogicalKeyboardKey.at,
            ): const LikeRecentIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.shift,
              LogicalKeyboardKey.numberSign,
            ): const DislikeRecentIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.shift,
              LogicalKeyboardKey.dollar,
            ): const LaughRecentIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.shift,
              LogicalKeyboardKey.percent,
            ): const EmphasizeRecentIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.shift,
              LogicalKeyboardKey.caret,
            ): const QuestionRecentIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.arrowDown,
            ): const OpenNextChatIntent(),
            if (kIsDesktop)
              LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.tab):
                  const OpenNextChatIntent(),
            LogicalKeySet(
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.arrowUp,
            ): const OpenPreviousChatIntent(),
            if (kIsDesktop)
              LogicalKeySet(
                LogicalKeyboardKey.control,
                LogicalKeyboardKey.shift,
                LogicalKeyboardKey.tab,
              ): const OpenPreviousChatIntent(),
            LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyI):
                const OpenChatDetailsIntent(),
            LogicalKeySet(LogicalKeyboardKey.escape): const GoBackIntent(),
          },
          builder: (context, child) => SafeArea(
            top: false,
            bottom: false,
            left: false,
            right: false,
            child: SecureApplication(
              child: Builder(
                builder: (context) {
                  if (ss.canAuthenticate &&
                      (!ls.isAlive || !StartupTasks.uiReady.isCompleted)) {
                    if (ss.settings.shouldSecure.value) {
                      SecureApplicationProvider.of(
                        context,
                        listen: false,
                      )!.lock();
                      if (ss.settings.securityLevel.value ==
                          SecurityLevel.locked_and_secured) {
                        SecureApplicationProvider.of(
                          context,
                          listen: false,
                        )!.secure();
                      }
                    }
                  }
                  Widget gateChild = SecureGate(
                        blurr: 5,
                        opacity: 0,
                        lockedBuilder: (context, controller) {
                          final localAuth = LocalAuthentication();
                          if (!isAuthing) {
                            isAuthing = true;
                            localAuth
                                .authenticate(
                                  localizedReason:
                                      'Please authenticate to unlock the Missouri Young Democrats hub',
                                  options: const AuthenticationOptions(
                                    stickyAuth: true,
                                  ),
                                )
                                .then((result) {
                                  isAuthing = false;
                                  if (result) {
                                    SecureApplicationProvider.of(
                                      context,
                                      listen: false,
                                    )!.authSuccess(unlock: true);
                                    if (kIsDesktop) {
                                      Future.delayed(Duration.zero, () {
                                        chats.init();
                                        socket;
                                      });
                                    }
                                  }
                                });
                          }
                          return Container(
                            color: context.theme.colorScheme.background,
                            child: Center(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: <Widget>[
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 20.0,
                                    ),
                                    child: Text(
                                      "The Missouri Young Democrats hub is currently locked. Please unlock to access your messages.",
                                      style: context.theme.textTheme.titleLarge,
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                  Container(height: 20.0),
                                  ClipOval(
                                    child: Material(
                                      color: context
                                          .theme
                                          .colorScheme
                                          .primary, // button color
                                      child: InkWell(
                                        child: SizedBox(
                                          width: 60,
                                          height: 60,
                                          child: Icon(
                                            Icons.lock_open,
                                            color: context
                                                .theme
                                                .colorScheme
                                                .onPrimary,
                                          ),
                                        ),
                                        onTap: () async {
                                          final localAuth =
                                              LocalAuthentication();
                                          bool didAuthenticate = await localAuth
                                              .authenticate(
                                                localizedReason:
                                                    'Please authenticate to unlock the Missouri Young Democrats hub',
                                                options:
                                                    const AuthenticationOptions(
                                                      stickyAuth: true,
                                                    ),
                                              );
                                          if (didAuthenticate) {
                                            controller!.authSuccess(
                                              unlock: true,
                                            );
                                            if (kIsDesktop) {
                                              Future.delayed(Duration.zero, () {
                                                chats.init();
                                                socket;
                                              });
                                            }
                                          }
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                        child: child ?? Container(),
                  );

                  // Previously wrapped gateChild in SelectionArea here, but
                  // that sits ABOVE the Navigator/Overlay tree so its internal
                  // SelectableRegion can't find an Overlay ancestor — the app
                  // crashes at first render with "No Overlay widget found."
                  // Screens that genuinely need text selection should wrap
                  // themselves in SelectionArea (e.g. candidate detail cards).
                  return TitleBarWrapper(child: gateChild);
                },
              ),
            ),
          ),
          defaultTransition: Transition.cupertino,
        ),
      ),
    );
  }
}

class Home extends StatefulWidget {
  Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

enum _HomeSection {
  home, // NEW: Personalized landing screen (default for execs)
  dashboard,
  members,
  donors,
  subscribers,
  chapters,
  committees,
  meetings,
  events,
  memberPortal,
  walletNotifications,
  slackManagement,
  mail, // per-exec Gmail mail client (gated by mail_aliases row)
  campaigns,
  forms,
  conversations,
  surveys,
  candidates,
  finances,
  activity, // superadmin-only: Activity dashboard
}

class _HomeState extends OptimizedState<Home>
    with WidgetsBindingObserver, TrayListener {
  bool serverCompatible = true;
  bool fullyLoaded = false;
  bool _mailEnabled = false; // gated by a provisioned mail_aliases row
  _HomeSection _currentSection = _HomeSection.home;
  // Sections the user has opened this session. Every non-home IndexedStack
  // child stays a SizedBox.shrink() until first visited (so login doesn't
  // boot every section's queries/pollers at once), then stays mounted so
  // PageStorage/keep-alive state survives section switches.
  final Set<_HomeSection> _visitedSections = {_HomeSection.home};
  final PageStorageBucket _bucket = PageStorageBucket();

  // The web keydown and visibility listeners below attach to html.document, not
  // to this widget, and dispose() does not cancel them. They are registered
  // inside the postFrameCallback in initState, which runs once per _HomeState
  // mount, so without this flag a second mount of Home would add a second copy
  // of each to the document and leak it for the life of the page. Static so the
  // count that reaches the document stays at one per program run.
  static bool _webDocumentListenersBound = false;

  Future<void> _checkMailAlias() async {
    try {
      final has = await MailApiClient().hasActiveAlias();
      if (!mounted) return;
      if (has != _mailEnabled) setState(() => _mailEnabled = has);
    } catch (_) {
      // Silent — non-execs/unauthenticated users get no Mail nav, which
      // is the correct fallback.
    }
  }

  @override
  void initState() {
    super.initState();

    // Bind the lifecycle events
    WidgetsBinding.instance.addObserver(this);

    _checkMailAlias();
    ChapterNavigation.showChaptersSection = _showChaptersSection;

    /* ----- APP REFRESH LISTENER INITIALIZATION ----- */
    eventDispatcher.stream.listen((event) {
      if (event.item1 == 'refresh-all') {
        setState(() {});
      }
    });

    SchedulerBinding.instance.addPostFrameCallback((_) async {
      // StartupTasks.uiReady is a static final Completer, so it lives for the
      // whole program run while this callback is registered once per _HomeState
      // mount. A second mount of Home calls complete() on the already-completed
      // Completer, which throws StateError out of the frame callback and so
      // abandons everything below it in this closure: the web relayout nudges,
      // the ErrorWidget.builder install, the server-version check and the
      // document listeners. Guarding the completion lets that work run again on
      // a remount. The two html.document listeners are the deliberate exception
      // and stay at one registration per program run, because nothing cancels
      // them; see _webDocumentListenersBound.
      if (!StartupTasks.uiReady.isCompleted) {
        StartupTasks.uiReady.complete();
      }

      if (kIsWeb) {
        // Belt-and-suspenders for the iOS standalone cold-launch stale-inset
        // bug (see didChangeMetrics): if the engine never delivers a
        // metricschanged after the viewport settles, force a few relayouts
        // over the first ~750ms so the top bar re-reads MediaQuery against
        // settled insets and the hamburger's hit rect aligns with its paint
        // WITHOUT the user needing to tap a card first. No-op cost elsewhere.
        for (final ms in const [0, 250, 750]) {
          Future.delayed(Duration(milliseconds: ms), () {
            if (mounted) setState(() {});
          });
        }
      }

      if (!ls.isBubble && !kIsWeb && !kIsDesktop) {
        ls.createFakePort();
      }

      ErrorWidget.builder = (FlutterErrorDetails error) {
        Logger.error(
          "An unexpected error occurred when rendering.",
          error: error.exception,
          trace: error.stack,
        );
        // Surface exception + library + context + first 12 stack frames
        // inline. `library` and `context` are what tell us which widget
        // chain threw — without them the minified js stack is useless on
        // the deployed build.
        final exception = error.exception.toString();
        final library = error.library ?? '(no library)';
        final ctx = error.context?.toDescription() ?? '(no context)';
        final stack = error.stack
            ?.toString()
            .split('\n')
            .take(12)
            .join('\n') ??
            '(no stack)';
        return Material(
          color: const Color(0xFFFFF5F5),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Render error',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF991B1B),
                  ),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  exception,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF7F1D1D),
                    fontFamily: 'monospace',
                  ),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  'library: $library\ncontext: $ctx',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF991B1B),
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  stack,
                  style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF7F1D1D),
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
        );
      };
      /* ----- SERVER VERSION CHECK ----- */
      if (kIsWeb && ss.settings.finishedSetup.value) {
        // StartupTasks.onStartup() already calls getServerDetails(refresh:
        // true); read the cached value synchronously so a slow BlueBubbles
        // server can't block the listener setup below.
        int version = ss.serverDetailsSync().item4;
        // A version of 0 means "not fetched yet", NOT "ancient server".
        // serverDetailsSync reads prefs and defaults to 0, so on a browser
        // that has never talked to the BlueBubbles server (a brand new
        // browser, a private tab, or a fresh tab opened from an email link)
        // this read returns 0, 0 is less than 42, and the whole app was
        // replaced with "Server version too low, please upgrade!". Execs
        // clicking their sign-in link from Gmail on a phone hit this on
        // 2026-07-28 and could not vote at all. Only block on a version we
        // actually know, and never gate sign-in on the legacy iMessage
        // server being reachable.
        if (version > 0 && version < 42) {
          setState(() {
            serverCompatible = false;
          });
        }

        if (!_webDocumentListenersBound) {
          _webDocumentListenersBound = true;

          /* ----- CTRL-F OVERRIDE ----- */
          // Read keyCode and ctrlKey off the raw JS event rather than through
          // the dart:html getters. Both are declared non-nullable (`int get
          // keyCode`, `bool get ctrlKey`), so dart2js compiles each read as an
          // implicit null check; a keydown event that reaches document without
          // those properties makes the read itself throw NoSuchMethodError
          // before preventDefault can run, and it throws out of this listener
          // uncaught. An event with no keyCode is by definition not a find
          // shortcut, so a missing property just leaves the predicate false.
          html.document.onKeyDown.listen((e) {
            final raw = js.JsObject.fromBrowserObject(e);
            final keyCode = raw['keyCode'];
            final ctrlKey = raw['ctrlKey'];
            if (keyCode == 114 || (ctrlKey == true && keyCode == 70)) {
              e.preventDefault();
            }
          });

          /* ----- PWA LIFECYCLE: MINIMAL RESUME HANDLER ----- */
          // The REAL fix for iOS Safari PWA touch unresponsiveness was removing
          // the SelectionArea wrapper on mobile web (see Main.build).
          // SelectionArea's gesture detector competed with tap events, causing
          // the first touch to be swallowed by the text-selection gesture arena.
          //
          // We keep ONLY a lightweight visibility-change listener to handle
          // legitimate background to foreground transitions. The previous
          // approach of firing 15+ setState() calls, unfocus() calls, and resize
          // events in the first 2.5 seconds was itself CAUSING the
          // unresponsiveness by continuously resetting gesture recognizers and
          // stealing focus.
          html.document.onVisibilityChange.listen((event) {
            if (html.document.visibilityState == 'visible' && mounted) {
              // Single rebuild is sufficient to refresh stale UI after resume
              setState(() {});
            }
          });
        }
      }

      if (kIsDesktop) {
        if (Platform.isWindows) {
          /* ----- CONTACT IMAGE CACHE DELETION ----- */
          Directory temp = Directory(join(fs.appDocDir.path, "temp"));
          if (await temp.exists()) await temp.delete(recursive: true);

          /* ----- BADGE ICON LISTENER ----- */
          GlobalChatService.unreadCount.listen((count) async {
            if (count == 0) {
              await WindowsTaskbar.resetOverlayIcon();
            } else if (count <= 9) {
              await WindowsTaskbar.setOverlayIcon(
                ThumbnailToolbarAssetIcon('assets/badges/badge-$count.ico'),
              );
            } else {
              await WindowsTaskbar.setOverlayIcon(
                ThumbnailToolbarAssetIcon('assets/badges/badge-10.ico'),
              );
            }
          });

          /* ----- WINDOW EFFECT INITIALIZATION ----- */
          eventDispatcher.stream.listen((event) async {
            if (event.item1 == 'theme-update') {
              EasyDebounce.debounce(
                'window-effect',
                const Duration(milliseconds: 500),
                () async {
                  if (mounted) {
                    await WindowEffects.setEffect(
                      color: context.theme.colorScheme.background,
                    );
                  }
                },
              );
            }
          });

          Future(() => eventDispatcher.emit("theme-update", null));
        }

        /* ----- SYSTEM TRAY INITIALIZATION ----- */
        await initSystemTray();
        if (Platform.isWindows) {
          systemTray.registerSystemTrayEventHandler((eventName) {
            if (eventName == st.kSystemTrayEventClick) {
              onTrayIconMouseDown();
            } else if (eventName == st.kSystemTrayEventRightClick) {
              onTrayIconRightMouseDown();
            }
          });
        } else {
          trayManager.addListener(this);
        }

        /* ----- NOTIFICATIONS INITIALIZATION ----- */
        await localNotifier.setup(appName: "Missouri Young Democrats CRM");
      }

      if (!ss.settings.finishedSetup.value) {
        setState(() {
          fullyLoaded = true;
        });
      } else if ((fs.androidInfo?.version.sdkInt ?? 0) >= 33) {
        Permission.notification.request();
      }
    });
  }

  @override
  void onTrayIconMouseDown() async {
    await windowManager.show();
  }

  @override
  void onTrayIconRightMouseDown() async {
    if (Platform.isWindows) {
      await systemTray.popUpContextMenu();
    } else {
      await trayManager.popUpContextMenu();
    }
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    switch (menuItem.key) {
      case 'show_app':
        await windowManager.show();
        break;
      case 'hide_app':
        await windowManager.hide();
        break;
      case 'close_app':
        if (await windowManager.isPreventClose()) {
          await windowManager.setPreventClose(false);
        }
        await windowManager.close();
        break;
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // iOS standalone PWA cold launch: WebKit finalizes the viewport /
    // safe-area insets a frame or two AFTER first paint and does not
    // reliably trigger a relayout of the app chrome. The mobile top bar
    // wraps its own SafeArea (see _buildMobileTopBar), so if it is first
    // laid out against stale (zero) insets its hit rectangle ends up
    // offset from where the hamburger paints — the tap lands on empty
    // space until some unrelated setState (the user's first card tap)
    // rebuilds the shell. Rebuilding here, the moment the engine reports
    // settled metrics, realigns the hamburger's hit rect with its paint
    // before the user touches anything. Root cause of the long-standing
    // "hamburger dead on first open, works after navigating" bug.
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (identical(ChapterNavigation.showChaptersSection, _showChaptersSection)) {
      ChapterNavigation.showChaptersSection = null;
    }
    // Clean up observer when app is fully closed
    WidgetsBinding.instance.removeObserver(this);
    windowManager.removeListener(DesktopWindowListener.instance);
    if (Platform.isLinux) {
      trayManager.removeListener(this);
    }
    super.dispose();
  }

  /// Just in case the theme doesn't change automatically
  /// Workaround for adaptive_theme issue #32
  @override
  void didChangePlatformBrightness() {
    super.didChangePlatformBrightness();
    if (AdaptiveTheme.maybeOf(context)?.mode == AdaptiveThemeMode.system) {
      if (AdaptiveTheme.maybeOf(context)?.brightness == Brightness.light) {
        AdaptiveTheme.maybeOf(context)?.setLight();
      } else {
        AdaptiveTheme.maybeOf(context)?.setDark();
      }
      AdaptiveTheme.maybeOf(context)?.setSystem();
    }
  }

  /// Handle app lifecycle changes - rebuild when resuming from background
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed && mounted) {
      setState(() {});
    }
  }

  /// Render
  @override
  Widget build(BuildContext context) {
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        systemNavigationBarColor: ss.settings.immersiveMode.value
            ? Colors.transparent
            : context.theme.colorScheme.background, // navigation bar color
        systemNavigationBarIconBrightness:
            context.theme.colorScheme.brightness.opposite,
        statusBarColor: Colors.transparent, // status bar color
        statusBarIconBrightness: context.theme.colorScheme.brightness.opposite,
      ),
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        systemNavigationBarColor: ss.settings.immersiveMode.value
            ? Colors.transparent
            : context.theme.colorScheme.background, // navigation bar color
        systemNavigationBarIconBrightness:
            context.theme.colorScheme.brightness.opposite,
        statusBarColor: Colors.transparent, // status bar color
        statusBarIconBrightness: context.theme.colorScheme.brightness.opposite,
      ),
      child: Actions(
        actions: {
          OpenSettingsIntent: OpenSettingsAction(context),
          OpenNewChatCreatorIntent: OpenNewChatCreatorAction(context),
          OpenSearchIntent: OpenSearchAction(context),
          OpenNextChatIntent: OpenNextChatAction(context),
          OpenPreviousChatIntent: OpenPreviousChatAction(context),
          StartIncrementalSyncIntent: StartIncrementalSyncAction(),
          GoBackIntent: GoBackAction(context),
        },
        child: Obx(() {
          if (!ss.settings.finishedSetup.value) {
            return const MYDLoadingScreen();
          }

          final bool isMobileWidth = MediaQuery.of(context).size.width < 600;
          final bool useGradientBackground = ts.isGradientBg(context);

          return Scaffold(
            extendBodyBehindAppBar: isMobileWidth,
            backgroundColor: useGradientBackground
                ? Colors.transparent
                : context.theme.colorScheme.background.themeOpacity(context),
            body: Builder(
              builder: (BuildContext context) {
                if (!serverCompatible && kIsWeb) {
                  return const FailureToStart(
                    otherTitle: "Server version too low, please upgrade!",
                    e: "Required Server Version: v0.2.0",
                  );
                }

                return _buildShell(context);
              },
            ),
          );
        }),
      ),
    );
  }

  Widget _buildShell(BuildContext context) {
    final theme = Theme.of(context);
    final bool crmReady =
        CRMConfig.crmEnabled && CRMSupabaseService().isInitialized;
    final bool useGradientBackground = ts.isGradientBg(context);

    final decoration = BoxDecoration(
      color: useGradientBackground ? null : theme.colorScheme.background,
      gradient: useGradientBackground
          ? LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                theme.colorScheme.surface.withOpacity(0.92),
                theme.colorScheme.background,
              ],
            )
          : null,
    );

    return DecoratedBox(
      decoration: decoration,
      child: SafeArea(
        top: false,
        bottom: false,
        left: false,
        right: false,
        child: SizedBox.expand(
          child: Column(
            children: [
              _buildTopBar(context, crmReady),
              Expanded(
                child: PageStorage(
                  bucket: _bucket,
                  child: IndexedStack(
                    index: _currentSection.index,
                    children: [
                      const PersonalizedHomeScreen(
                        key: PageStorageKey('home-view'),
                      ),
                      _lazySection(
                        _HomeSection.dashboard,
                        () => const DashboardShellScreen(
                          key: PageStorageKey('dashboard-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.members,
                        () => const MembersListScreen(
                          key: PageStorageKey('members-view'),
                          embed: true,
                        ),
                      ),
                      _lazySection(
                        _HomeSection.donors,
                        () => const DonorCommandCenter(
                          key: PageStorageKey('donors-view'),
                          embed: true,
                        ),
                      ),
                      _lazySection(
                        _HomeSection.subscribers,
                        () => const SubscribersScreen(
                          key: PageStorageKey('subscribers-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.chapters,
                        () => const ChaptersHubScreen(
                          key: PageStorageKey('chapters-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.committees,
                        () => const CommitteesDashboardScreenLazy(
                          key: PageStorageKey('committees-view'),
                          embed: true,
                        ),
                      ),
                      _lazySection(
                        _HomeSection.meetings,
                        () => const MeetingsScreen(
                          key: PageStorageKey('meetings-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.events,
                        () => const EventsScreen(
                          key: PageStorageKey('events-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.memberPortal,
                        () => const MemberPortalManagementScreen(
                          key: PageStorageKey('member-portal-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.walletNotifications,
                        () => const WalletNotificationComposer(
                          key: PageStorageKey('wallet-notification-view'),
                          embedded: true,
                        ),
                      ),
                      _lazySection(
                        _HomeSection.slackManagement,
                        () => const SlackManagementScreen(
                          key: PageStorageKey('slack-management-view'),
                          embed: true,
                        ),
                      ),
                      // Mail uses deferred-loading: the tmail-flutter fork
                      // (~2,500 .dart files) ships as a separate JS chunk
                      // that only downloads when this widget mounts. We
                      // gate the mount on the section being visited AND
                      // `_mailEnabled`, so non-execs (no provisioned alias)
                      // never trigger the download and execs don't pay the
                      // tmail boot + mail-labels-get/mail-list calls at login.
                      _lazySection(
                        _HomeSection.mail,
                        () => _mailEnabled
                            ? const MailScreenLazy(
                                key: PageStorageKey('mail-view'),
                              )
                            : const SizedBox.shrink(
                                key: PageStorageKey('mail-view-placeholder'),
                              ),
                      ),
                      _lazySection(
                        _HomeSection.campaigns,
                        () => const MauticEmbedScreen(
                          key: PageStorageKey('campaigns-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.forms,
                        () => const FormsMainScreenLazy(
                          key: PageStorageKey('forms-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.conversations,
                        () => ConversationList(
                          key: const PageStorageKey('conversations-view'),
                          showArchivedChats: false,
                          showUnknownSenders: false,
                        ),
                      ),
                      _lazySection(
                        _HomeSection.surveys,
                        () => const SurveysScreen(
                          key: PageStorageKey('surveys-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.candidates,
                        () => const CandidatesPageLazy(
                          key: PageStorageKey('candidates-view'),
                        ),
                      ),
                      _lazySection(
                        _HomeSection.finances,
                        () => const FinancesPageLazy(
                          key: PageStorageKey('finances-view'),
                        ),
                      ),
                      // Superadmin Activity dashboard — realtime subscriptions
                      // only start once the section is first visited.
                      _lazySection(
                        _HomeSection.activity,
                        () => const ActivityScreen(
                          key: PageStorageKey('activity-view'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context, bool crmReady) {
    final theme = Theme.of(context);
    final bool isMobileWidth = MediaQuery.of(context).size.width < 600;
    final session = context.watch<UserSessionProvider>();

    if (isMobileWidth) {
      return _buildMobileTopBar(context, theme, crmReady);
    }

    // Outreach dropdown button - positioned after Dashboard
    Widget buildOutreachButton({bool hideIcon = false}) {
      final buttonStyle = ButtonStyle(
        backgroundColor: MaterialStateProperty.all(
          theme.colorScheme.surfaceVariant.withOpacity(0.7),
        ),
        foregroundColor: MaterialStateProperty.all(theme.colorScheme.onSurface),
        padding: MaterialStateProperty.all(
          const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        ),
        shape: MaterialStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
        ),
      );

      return PopupMenuButton<VoidCallback>(
        onSelected: (callback) => callback(),
        offset: const Offset(0, 48),
        itemBuilder: (context) => [
          PopupMenuItem<VoidCallback>(
            value: () => _openNewMessage(context),
            child: const ListTile(
              leading: Icon(Icons.add_comment),
              title: Text('New Message'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
          PopupMenuItem<VoidCallback>(
            value: () => _openNewEmail(context),
            child: const ListTile(
              leading: Icon(Icons.email_outlined),
              title: Text('New Email'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
          PopupMenuItem<VoidCallback>(
            value: crmReady
                ? () => _setSection(_HomeSection.walletNotifications)
                : null,
            enabled: crmReady,
            child: ListTile(
              leading: const Icon(Icons.notifications_active_outlined),
              title: const Text('Wallet Notifications'),
              subtitle: crmReady
                  ? null
                  : const Text(
                      'Available when CRM is connected',
                      style: TextStyle(fontSize: 11),
                    ),
              contentPadding: EdgeInsets.zero,
            ),
          ),
          PopupMenuItem<VoidCallback>(
            value: crmReady
                ? () => _setSection(_HomeSection.slackManagement)
                : null,
            enabled: crmReady,
            child: ListTile(
              leading: SvgPicture.asset(
                'assets/icon/slack-icon.svg',
                width: 24,
                height: 24,
                colorFilter: ColorFilter.mode(
                  crmReady
                      ? theme.iconTheme.color ?? Colors.white
                      : theme.disabledColor,
                  BlendMode.srcIn,
                ),
              ),
              title: const Text('Slack'),
              subtitle: crmReady
                  ? null
                  : const Text(
                      'Available when CRM is connected',
                      style: TextStyle(fontSize: 11),
                    ),
              contentPadding: EdgeInsets.zero,
            ),
          ),
          PopupMenuItem<VoidCallback>(
            value: crmReady
                ? () => _setSection(_HomeSection.surveys)
                : null,
            enabled: crmReady,
            child: ListTile(
              leading: const Icon(Icons.poll_outlined),
              title: const Text('Surveys'),
              subtitle: crmReady
                  ? null
                  : const Text(
                      'Available when CRM is connected',
                      style: TextStyle(fontSize: 11),
                    ),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        ],
        child: hideIcon
            ? TextButton(
                onPressed: null,
                style: buttonStyle,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: const [
                    Text('Outreach'),
                    SizedBox(width: 4),
                    Icon(Icons.arrow_drop_down, size: 18),
                  ],
                ),
              )
            : TextButton.icon(
                onPressed: null,
                icon: const Icon(Icons.arrow_drop_down, size: 17),
                label: const Text('Outreach'),
                style: buttonStyle,
              ),
      );
    }

    final searchButton = Tooltip(
      message: crmReady
          ? 'Search CRM'
          : 'Search available when CRM is connected',
      child: IconButton(
        onPressed: crmReady ? () => _openGlobalSearch(context) : null,
        icon: const Icon(Icons.search),
      ),
    );

    final settingsButton = Tooltip(
      message: 'Settings',
      child: IconButton(
        onPressed: () => Actions.invoke(context, const OpenSettingsIntent()),
        icon: const Icon(Icons.settings_outlined),
      ),
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: theme.colorScheme.shadow.withOpacity(0.08),
            blurRadius: 22,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final bool mobile = constraints.maxWidth < 600;
          // Hide icons when space is constrained
          final bool hideIcons = constraints.maxWidth < 1400;

          // Navigation buttons that scroll
          final navChildren = [
            _buildNavButton(
              context,
              _HomeSection.home,
              'Home',
              Icons.home_outlined,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.dashboard,
              'Dashboard',
              Icons.dashboard_outlined,
              hideIcon: hideIcons,
            ),
            buildOutreachButton(hideIcon: hideIcons),
            _buildNavButton(
              context,
              _HomeSection.candidates,
              'Candidates',
              Icons.how_to_vote,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.finances,
              'Finances',
              Icons.account_balance,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.members,
              'Members',
              Icons.groups_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.donors,
              'Donors',
              Icons.volunteer_activism_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.subscribers,
              'Subscribers',
              Icons.mark_email_unread_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.chapters,
              'Chapters',
              Icons.account_tree_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.committees,
              'Committees',
              Icons.groups_3_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.meetings,
              'Meetings',
              Icons.video_camera_front_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.events,
              'Events',
              Icons.event_available_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.memberPortal,
              'Member Portal',
              Icons.admin_panel_settings_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.campaigns,
              'Campaigns',
              Icons.campaign_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            _buildNavButton(
              context,
              _HomeSection.forms,
              'Forms',
              Icons.dynamic_form_outlined,
              enabled: crmReady,
              hideIcon: hideIcons,
            ),
            if (_mailEnabled)
              _buildNavButton(
                context,
                _HomeSection.mail,
                'Email',
                Icons.mail_outline,
                hideIcon: hideIcons,
              ),
            _buildNavButton(
              context,
              _HomeSection.conversations,
              'Conversations',
              Icons.chat_bubble_outline,
              hideIcon: hideIcons,
            ),
            if (session.isSuperadmin)
              _buildNavButton(
                context,
                _HomeSection.activity,
                'Activity',
                Icons.history,
                enabled: crmReady,
                hideIcon: hideIcons,
              ),
          ];

          // Always use Row layout - logo left (fixed), nav middle (scrollable), search/settings right (fixed)
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Logo - always visible on left
              Flexible(flex: 0, child: _buildBranding(theme, mobile: mobile)),
              const SizedBox(width: 24),
              // Scrollable navigation buttons
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      for (int i = 0; i < navChildren.length; i++) ...[
                        if (i > 0) SizedBox(width: mobile ? 6 : 8),
                        navChildren[i],
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // Current-user badge (desktop)
              _CurrentUserBadge(
                session: session,
                onOpenProfile: () => _openSelfProfile(context, session),
                onSignOut: () => _handleSignOut(context, session),
              ),
              const SizedBox(width: 4),
              // Search and Settings - always visible on right
              searchButton,
              settingsButton,
            ],
          );
        },
      ),
    );
  }

  // DIAGNOSTIC INSTRUMENTATION (temporary) — DIAG-PWA-TOPBAR.
  // ROOT CAUSE the prior agent missed: writing rows to localStorage and
  // console.debug never reaches Supabase. The JS-side flush only POSTs
  // entries pushed onto its `pending` array via record()/recordFromFlutter().
  // That's why pwa_debug_log shows 900+ js rows and 0 flutter rows across
  // every session. Fix: actually call window.__pwaTapDiag.recordFromFlutter
  // via dart:js so the row enters the same pending/flush pipeline.
  void _pwaDiagPush(String type, {double? x, double? y, String? extra}) {
    if (!kIsWeb) return;
    try {
      final diag = js.context['__pwaTapDiag'];
      if (diag == null) return;
      final extraJson = jsonEncode({
        'from': 'flutter_listener',
        'topbar': 'mobile',
        if (extra != null) 'extra': extra,
      });
      diag.callMethod('recordFromFlutter', [type, x ?? 0, y ?? 0, extraJson]);
    } catch (_) {}
  }

  Widget _buildMobileTopBar(
    BuildContext context,
    ThemeData theme,
    bool crmReady,
  ) {
    final session = context.watch<UserSessionProvider>();
    // TEMP probe (one verification round): record the top safe-area inset this
    // build sees. Confirms the stale-inset fix — a first build at ~0 followed
    // by settled builds at ~47-59 is the signature we're correcting.
    _pwaDiagPush(
      'topbar_build_inset',
      extra: MediaQuery.of(context).viewPadding.top.toStringAsFixed(1),
    );
    return Material(
      elevation: 4,
      color: theme.colorScheme.surface,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
            height: kToolbarHeight,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              // DIAGNOSTIC INSTRUMENTATION (temporary) — DIAG-PWA-TOPBAR.
              // Wraps the top-bar row in a Listener so we can see whether
              // pointer events even reach Flutter's pointer router during
              // the broken iOS-PWA-after-force-close-relaunch session.
              // Compare with the document-level capture in web/index.html.
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (e) => _pwaDiagPush(
                  'flutter_pointerdown',
                  x: e.position.dx,
                  y: e.position.dy,
                ),
                onPointerUp: (e) => _pwaDiagPush(
                  'flutter_pointerup',
                  x: e.position.dx,
                  y: e.position.dy,
                ),
                onPointerCancel: (e) => _pwaDiagPush(
                  'flutter_pointercancel',
                  x: e.position.dx,
                  y: e.position.dy,
                ),
                child: Row(
                children: [
                  // iOS PWA hamburger fix v6 (2026-04-28).
                  //
                  // Symptom recap: hamburger fires on first cold launch, but
                  // after the user force-closes the home-screen PWA and
                  // relaunches, the tap registers nothing. The profile-circle
                  // (`_CurrentUserBadge`) on the same top-bar continues to
                  // work in the same broken session — same surface, same
                  // context, opposite result.
                  //
                  // Diff between the two: the profile-circle uses
                  // PopupMenuButton's `child:` slot (renders an InkWell
                  // directly), while every prior hamburger attempt routed
                  // through IconButton — either standalone or via
                  // PopupMenuButton's `icon:` slot which internally creates
                  // an IconButton. IconButton's M3 implementation wraps an
                  // _IconButton state that includes its own
                  // FocusableActionDetector. Earlier rounds removed
                  // FocusableActionDetector that we put AROUND the
                  // hamburger, but never the one INSIDE IconButton — that
                  // was always there.
                  //
                  // Fix: replicate the profile-circle's exact gesture path
                  // — Material → InkWell → Padding → Icon. No IconButton,
                  // no Tooltip-wrapped Material descendant, no internal
                  // FocusableActionDetector. The hamburger's tap handling
                  // now exactly mirrors the surface that already works on
                  // iOS PWA after force-close-relaunch for this user.
                  // iOS PWA hamburger fix v8 (2026-04-28).
                  //
                  // v7's Semantics(button:true,container:true) hypothesis
                  // failed in user testing — same exact dead-tap behavior
                  // after PWA force-close-relaunch. Time to literally copy
                  // the WORKING profile-circle's gesture tree, byte for
                  // byte. Profile circle is `PopupMenuButton(child: ...)`
                  // which expands to `Tooltip → InkWell → child` (see
                  // material/popup_menu.dart `_PopupMenuButtonState.build`).
                  // That path works on iOS PWA across force-close-relaunch
                  // for this user. Every other gesture wrapping we've tried
                  // doesn't.
                  //
                  // So: hamburger now uses `Tooltip → InkWell → Padding →
                  // Icon`, identical to PopupMenuButton(child:)'s internals.
                  // No Material wrapper (relies on ambient Material from
                  // _buildMobileTopBar), no Semantics override, no
                  // FocusableActionDetector. onTap drives the existing
                  // _showMobileMenu (showDialog fullscreen), preserving the
                  // visual you want.
                  Tooltip(
                    message: 'Open navigation menu',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(24),
                      onTap: () {
                        _pwaDiagPush('flutter_inkwell_ontap', extra: 'hamburger');
                        _showMobileMenu(context, crmReady);
                      },
                      child: const Padding(
                        padding: EdgeInsets.all(12),
                        child: Icon(Icons.menu),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _buildBranding(theme, mobile: true),
                    ),
                  ),
                  const SizedBox(width: 4),
                  // Search icon — same Tooltip+InkWell mirror as the
                  // hamburger above. Matches profile-circle's gesture path
                  // exactly.
                  Tooltip(
                    message: crmReady
                        ? 'Search CRM'
                        : 'Search available when CRM is connected',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(24),
                      onTap: crmReady
                          ? () {
                              _pwaDiagPush('flutter_inkwell_ontap', extra: 'search');
                              _openGlobalSearch(context);
                            }
                          : null,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Icon(
                          Icons.search,
                          color: crmReady
                              ? null
                              : Theme.of(context).disabledColor,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  _CurrentUserBadge(
                    session: session,
                    compact: true,
                    onOpenProfile: () => _openSelfProfile(context, session),
                    onSignOut: () => _handleSignOut(context, session),
                  ),
                ],
              ),
              ), // Listener (DIAG-PWA-TOPBAR)
            ),
        ),
      ),
    );
  }



  Future<void> _showMobileMenu(BuildContext context, bool crmReady) async {
    final BuildContext parentContext = context;
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      useSafeArea: true,
      builder: (dialogContext) {
        Widget buildItem({
          required double order,
          IconData? icon,
          Widget? iconWidget,
          required String label,
          String? subtitle,
          bool enabled = true,
          VoidCallback? onActivate,
        }) {
          void handleActivate() {
            Navigator.of(dialogContext).pop();
            if (onActivate != null) {
              Future.microtask(onActivate);
            }
          }

          return FocusTraversalOrder(
            order: NumericFocusOrder(order),
            child: FocusableActionDetector(
              enabled: enabled,
              shortcuts: <ShortcutActivator, Intent>{
                LogicalKeySet(LogicalKeyboardKey.enter): const ActivateIntent(),
                LogicalKeySet(LogicalKeyboardKey.space): const ActivateIntent(),
              },
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (intent) {
                    if (enabled) {
                      handleActivate();
                    }
                    return null;
                  },
                ),
              },
              child: Semantics(
                button: true,
                enabled: enabled,
                label: label,
                child: ListTile(
                  leading: iconWidget ?? (icon != null ? Icon(icon) : null),
                  title: Text(label),
                  subtitle: subtitle != null ? Text(subtitle) : null,
                  enabled: enabled,
                  onTap: enabled && onActivate != null ? handleActivate : null,
                ),
              ),
            ),
          );
        }

        final disabledMessage = crmReady
            ? null
            : 'Available when CRM is connected';
        final theme = Theme.of(parentContext);

        return Scaffold(
          backgroundColor: theme.colorScheme.surface,
          appBar: AppBar(
            title: const Text('Menu'),
            leading: IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.of(dialogContext).pop(),
              tooltip: 'Close menu',
            ),
            elevation: 0,
          ),
          body: SafeArea(
            child: FocusTraversalGroup(
              policy: OrderedTraversalPolicy(),
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                children: [
                  buildItem(
                    order: 0,
                    icon: Icons.home_outlined,
                    label: 'Home',
                    onActivate: () => _setSection(_HomeSection.home),
                  ),
                  buildItem(
                    order: 0.5,
                    icon: Icons.dashboard_outlined,
                    label: 'Dashboard',
                    onActivate: () => _setSection(_HomeSection.dashboard),
                  ),
                  buildItem(
                    order: 1,
                    icon: Icons.groups_outlined,
                    label: 'Members',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.members)
                        : null,
                  ),
                  buildItem(
                    order: 2,
                    icon: Icons.volunteer_activism_outlined,
                    label: 'Donors',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.donors)
                        : null,
                  ),
                  buildItem(
                    order: 3,
                    icon: Icons.mark_email_unread_outlined,
                    label: 'Subscribers',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.subscribers)
                        : null,
                  ),
                  buildItem(
                    order: 4,
                    icon: Icons.account_tree_outlined,
                    label: 'Chapters',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.chapters)
                        : null,
                  ),
                  buildItem(
                    order: 5,
                    icon: Icons.groups_3_outlined,
                    label: 'Committees',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.committees)
                        : null,
                  ),
                  buildItem(
                    order: 6,
                    icon: Icons.video_camera_front_outlined,
                    label: 'Meetings',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.meetings)
                        : null,
                  ),
                  buildItem(
                    order: 7,
                    icon: Icons.event_available_outlined,
                    label: 'Events',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.events)
                        : null,
                  ),
                  buildItem(
                    order: 8,
                    icon: Icons.admin_panel_settings_outlined,
                    label: 'Member Portal',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.memberPortal)
                        : null,
                  ),
                  buildItem(
                    order: 9,
                    icon: Icons.notifications_active_outlined,
                    label: 'Wallet Notifications',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.walletNotifications)
                        : null,
                  ),
                  buildItem(
                    order: 10,
                    iconWidget: SvgPicture.asset(
                      'assets/icon/slack-icon.svg',
                      width: 24,
                      height: 24,
                      colorFilter: ColorFilter.mode(
                        crmReady
                            ? theme.iconTheme.color ?? Colors.white
                            : theme.disabledColor,
                        BlendMode.srcIn,
                      ),
                    ),
                    label: 'Slack',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.slackManagement)
                        : null,
                  ),
                  buildItem(
                    order: 11,
                    icon: Icons.campaign_outlined,
                    label: 'Campaigns',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.campaigns)
                        : null,
                  ),
                  buildItem(
                    order: 12,
                    icon: Icons.dynamic_form_outlined,
                    label: 'Forms',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.forms)
                        : null,
                  ),
                  buildItem(
                    order: 13,
                    icon: Icons.poll_outlined,
                    label: 'Surveys',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.surveys)
                        : null,
                  ),
                  buildItem(
                    order: 14,
                    icon: Icons.account_balance,
                    label: 'Finances',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.finances)
                        : null,
                  ),
                  buildItem(
                    order: 15,
                    icon: Icons.how_to_vote,
                    label: 'Candidates',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _setSection(_HomeSection.candidates)
                        : null,
                  ),
                  if (_mailEnabled)
                    buildItem(
                      order: 12,
                      icon: Icons.mail_outline,
                      label: 'Email',
                      onActivate: () => _setSection(_HomeSection.mail),
                    ),
                  buildItem(
                    order: 16,
                    icon: Icons.chat_bubble_outline,
                    label: 'Conversations',
                    onActivate: () => _setSection(_HomeSection.conversations),
                  ),
                  if (parentContext
                      .read<UserSessionProvider>()
                      .isSuperadmin)
                    buildItem(
                      order: 16.5,
                      icon: Icons.history,
                      label: 'Activity',
                      enabled: crmReady,
                      subtitle: disabledMessage,
                      onActivate: crmReady
                          ? () => _setSection(_HomeSection.activity)
                          : null,
                    ),
                  const Divider(),
                  buildItem(
                    order: 17,
                    icon: Icons.search,
                    label: 'Search CRM',
                    enabled: crmReady,
                    subtitle: disabledMessage,
                    onActivate: crmReady
                        ? () => _openGlobalSearch(parentContext)
                        : null,
                  ),
                  buildItem(
                    order: 18,
                    icon: Icons.add_comment,
                    label: 'New Message',
                    onActivate: () => _openNewMessage(parentContext),
                  ),
                  buildItem(
                    order: 19,
                    icon: Icons.email_outlined,
                    label: 'New Email',
                    onActivate: () => _openNewEmail(parentContext),
                  ),
                  buildItem(
                    order: 20,
                    icon: Icons.settings_outlined,
                    label: 'Settings',
                    onActivate: () => Actions.invoke(
                      parentContext,
                      const OpenSettingsIntent(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildBranding(ThemeData theme, {bool mobile = false}) {
    // Responsive logo sizing based on screen width
    final double logoWidth = mobile ? 140 : 180;
    final double logoHeight = mobile ? 35 : 45;

    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: () => _setSection(_HomeSection.home),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: logoHeight,
            width: logoWidth,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: mobile ? 0 : 4),
              child: Image.asset(
                'assets/images/text-logo-1320x440.png',
                fit: BoxFit.contain,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNavButton(
    BuildContext context,
    _HomeSection section,
    String label,
    IconData icon, {
    bool enabled = true,
    bool hideIcon = false,
  }) {
    final theme = Theme.of(context);
    final bool isSelected = _currentSection == section;
    final screenWidth = MediaQuery.of(context).size.width;
    final bool mobile = screenWidth < 600;

    final buttonStyle = ButtonStyle(
      backgroundColor: MaterialStateProperty.resolveWith((states) {
        if (states.contains(MaterialState.disabled)) {
          return theme.colorScheme.surfaceVariant.withOpacity(0.3);
        }
        return isSelected
            ? theme.colorScheme.primary
            : theme.colorScheme.surfaceVariant.withOpacity(0.7);
      }),
      foregroundColor: MaterialStateProperty.resolveWith((states) {
        if (states.contains(MaterialState.disabled)) {
          return theme.disabledColor;
        }
        return isSelected
            ? theme.colorScheme.onPrimary
            : theme.colorScheme.onSurface;
      }),
      padding: MaterialStateProperty.all(
        EdgeInsets.symmetric(
          horizontal: mobile ? 8 : 10,
          vertical: mobile ? 6 : 10,
        ),
      ),
      shape: MaterialStateProperty.all(
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      ),
    );

    if (hideIcon) {
      // Text-only button when space is constrained
      return TextButton(
        onPressed: enabled ? () => _setSection(section) : null,
        style: buttonStyle,
        child: Text(
          label,
          style: mobile
              ? theme.textTheme.bodySmall
              : theme.textTheme.bodyMedium,
        ),
      );
    }

    // Button with icon when space is available
    return TextButton.icon(
      onPressed: enabled ? () => _setSection(section) : null,
      icon: Icon(icon, size: mobile ? 16 : 17),
      label: Text(
        label,
        style: mobile ? theme.textTheme.bodySmall : theme.textTheme.bodyMedium,
      ),
      style: buttonStyle,
    );
  }

  /// Lazy-mount gate for IndexedStack sections: builds a placeholder until
  /// the section is first visited, then keeps the real widget mounted so
  /// PageStorage/keep-alive behavior is preserved. (Same Builder pattern
  /// previously used for ActivityScreen, extended to every section.)
  /// Once mounted, TickerMode disables the section's tickers while it isn't
  /// the active section (IndexedStack alone keeps hidden children animating —
  /// e.g. the Finances pulse was an invisible 60fps rebuild).
  Widget _lazySection(_HomeSection section, Widget Function() builder) {
    return Builder(
      builder: (context) => _visitedSections.contains(section)
          ? TickerMode(
              enabled: _currentSection == section,
              child: builder(),
            )
          : const SizedBox.shrink(),
    );
  }

  /// Lets chapter links anywhere in the app land on the Chapters section
  /// instead of stacking a second copy of it.
  bool _showChaptersSection() {
    if (!mounted) return false;
    final crmReady = CRMConfig.crmEnabled && CRMSupabaseService().isInitialized;
    if (!crmReady) return false;
    _setSection(_HomeSection.chapters);
    return true;
  }

  void _setSection(_HomeSection section) {
    if (_currentSection == section) return;
    if (Sentry.isEnabled) {
      // IndexedStack switches aren't Navigator routes, so breadcrumb them
      // here — this is the "what screen were they on" signal for every event.
      Sentry.addBreadcrumb(Breadcrumb(
        category: 'navigation',
        message: 'CRM section: ${section.name}',
        level: SentryLevel.info,
      ));
      Sentry.configureScope((scope) => scope.setTag('crm.section', section.name));
    }
    // Pause the jobs pollers whenever Forms isn't the active section (they
    // resume + refetch on re-entry).
    JobsService.setFormsSectionActive(section == _HomeSection.forms);
    // On web the messaging stack (chats/socket/server-details/FCM) is booted
    // lazily the first time Conversations is opened rather than at login.
    // Idempotent + web-gated, so native and repeat visits are unaffected.
    if (section == _HomeSection.conversations) {
      StartupTasks.ensureWebMessagingStarted();
    }
    setState(() {
      _visitedSections.add(section);
      _currentSection = section;
    });
  }

  void _openNewMessage(BuildContext context) {
    if (!CRMConfig.crmEnabled || !CRMSupabaseService().isInitialized) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('CRM Supabase is not configured.')),
      );
      return;
    }

    Navigator.of(context).push(
      ThemeSwitcher.buildPageRoute(
        builder: (context) => TitleBarWrapper(child: const BulkMessageScreen()),
      ),
    );
  }

  void _openNewEmail(BuildContext context) {
    if (!CRMConfig.crmEnabled || !CRMSupabaseService().isInitialized) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('CRM Supabase is not configured.')),
      );
      return;
    }

    Navigator.of(context).push(
      ThemeSwitcher.buildPageRoute(
        builder: (context) => TitleBarWrapper(child: const BulkEmailScreen()),
      ),
    );
  }

  Future<void> _openGlobalSearch(BuildContext context) async {
    await Navigator.of(context).push(
      ThemeSwitcher.buildPageRoute(
        fullscreenDialog: true,
        builder: (_) => const GlobalCrmSearchDialog(),
      ),
    );
  }

  void _openSelfProfile(BuildContext context, UserSessionProvider session) {
    final member = session.currentMember;
    if (member == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No profile loaded for this session.')),
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MemberDetailScreen(member: member),
      ),
    );
  }

  Future<void> _handleSignOut(
    BuildContext context,
    UserSessionProvider session,
  ) async {
    try {
      await Supabase.instance.client.auth.signOut();
    } catch (_) {
      // Even if network sign-out fails, clear the local session so the UI
      // drops back to the auth gate.
    }
    session.clearSession();
  }
}

/// Wrapper widget that handles routing based on user role after authentication
///
/// This widget is shown after successful Supabase authentication.
/// It loads the user session to determine if they're an executive or committee member,
/// then routes them to the appropriate screen.
class AuthenticatedApp extends StatefulWidget {
  const AuthenticatedApp({super.key});

  @override
  State<AuthenticatedApp> createState() => _AuthenticatedAppState();
}

class _AuthenticatedAppState extends State<AuthenticatedApp> {
  bool _hasLoadedSession = false;

  @override
  void initState() {
    super.initState();
    _loadUserSession();
  }

  Future<void> _loadUserSession() async {
    final provider = context.read<UserSessionProvider>();
    await provider.loadUserSession();
    if (mounted) {
      setState(() {
        _hasLoadedSession = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<UserSessionProvider>(
      builder: (context, session, _) {
        // Show loading while session is being loaded
        if (!_hasLoadedSession || session.isLoading) {
          return const _SessionLoadingScreen();
        }

        // Handle errors
        if (session.error != null && !session.hasValidAccess) {
          return _SessionErrorScreen(
            error: session.error!,
            onRetry: () async {
              setState(() => _hasLoadedSession = false);
              await _loadUserSession();
            },
          );
        }

        // Route based on user role
        if (session.isExecutive) {
          // Executive users get the full CRM dashboard
          return Home();
        }

        if (session.isCommitteeMember) {
          // Committee members get the Committee Hub
          return const CommitteeHubScreenLazy();
        }

        // Fallback: no valid access (shouldn't happen if auth gate worked correctly)
        return _NoAccessScreen(
          onLogout: () async {
            await Supabase.instance.client.auth.signOut();
            session.clearSession();
          },
        );
      },
    );
  }
}

/// Loading screen shown while user session is being loaded
class _SessionLoadingScreen extends StatelessWidget {
  const _SessionLoadingScreen();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const momentumBlue = Color(0xFF32A6DE);
    const unityBlue = Color(0xFF273351);

    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [unityBlue, momentumBlue],
          ),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 60,
                width: 200,
                child: Image.asset(
                  'assets/images/text-logo-1320x440.png',
                  fit: BoxFit.contain,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
              const SizedBox(height: 32),
              const SizedBox(
                width: 40,
                height: 40,
                child: CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                  strokeWidth: 3,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Loading your workspace...',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: Colors.white.withOpacity(0.9),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Error screen shown when session loading fails
class _SessionErrorScreen extends StatelessWidget {
  final String error;
  final VoidCallback onRetry;

  const _SessionErrorScreen({required this.error, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const unityBlue = Color(0xFF273351);

    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 64, color: unityBlue),
              const SizedBox(height: 24),
              Text(
                'Unable to load your session',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: unityBlue,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                error,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: unityBlue.withOpacity(0.7),
                ),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: const Text('Try Again'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: unityBlue,
                  foregroundColor: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Screen shown when user has no valid access
class _NoAccessScreen extends StatelessWidget {
  final VoidCallback onLogout;

  const _NoAccessScreen({required this.onLogout});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const unityBlue = Color(0xFF273351);
    const momentumBlue = Color(0xFF32A6DE);

    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: unityBlue.withOpacity(0.1),
                ),
                padding: const EdgeInsets.all(24),
                child: const Icon(
                  Icons.lock_outline,
                  size: 64,
                  color: unityBlue,
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'Access Restricted',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: unityBlue,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Your account does not have access to this application. Please contact an administrator if you believe this is an error.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: unityBlue.withOpacity(0.7),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'info@moyoungdemocrats.org',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: momentumBlue,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 24),
              OutlinedButton.icon(
                onPressed: onLogout,
                icon: const Icon(Icons.logout),
                label: const Text('Sign Out'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: unityBlue,
                  side: const BorderSide(color: unityBlue),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Guard widget for route-level GetPage entries that bypass the main
/// `AuthenticatedApp` widget tree.
///
/// Wraps the target page in:
///   1. `SupabaseAuthGate` — redirects unauthenticated users to the magic-link
///      login, and re-renders this guard (i.e. the originally-requested route)
///      on successful auth, so deep links survive the login round-trip.
///   2. A role check driven by `UserSessionProvider` — ensures the session is
///      loaded and the user has the required role before showing the child.
///
/// If `requireExecutive` is true, only executive-committee members may view
/// the route. Otherwise, any user with valid access (executive or committee
/// member) may view it.
class _AuthenticatedRouteGuard extends StatelessWidget {
  final Widget child;
  final bool requireExecutive;

  const _AuthenticatedRouteGuard({
    required this.child,
    this.requireExecutive = false,
  });

  @override
  Widget build(BuildContext context) {
    return SupabaseAuthGate(
      child: _RoleGuardedContent(
        requireExecutive: requireExecutive,
        child: child,
      ),
    );
  }
}

/// Inner role-check wrapper for `_AuthenticatedRouteGuard`. Loads the
/// `UserSessionProvider` (if not already loaded) and gates rendering on the
/// user's role. This mirrors the logic in `AuthenticatedApp` so sibling
/// `GetPage` routes cannot bypass it via direct URL entry.
class _RoleGuardedContent extends StatefulWidget {
  final Widget child;
  final bool requireExecutive;

  const _RoleGuardedContent({
    required this.child,
    required this.requireExecutive,
  });

  @override
  State<_RoleGuardedContent> createState() => _RoleGuardedContentState();
}

class _RoleGuardedContentState extends State<_RoleGuardedContent> {
  bool _hasLoadedSession = false;

  @override
  void initState() {
    super.initState();
    _loadUserSession();
  }

  Future<void> _loadUserSession() async {
    final provider = context.read<UserSessionProvider>();
    await provider.loadUserSession();
    if (mounted) {
      setState(() {
        _hasLoadedSession = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<UserSessionProvider>(
      builder: (context, session, _) {
        if (!_hasLoadedSession || session.isLoading) {
          return const _SessionLoadingScreen();
        }

        if (session.error != null && !session.hasValidAccess) {
          return _SessionErrorScreen(
            error: session.error!,
            onRetry: () async {
              setState(() => _hasLoadedSession = false);
              await _loadUserSession();
            },
          );
        }

        final authorized = widget.requireExecutive
            ? session.isExecutive
            : session.hasValidAccess;

        if (!authorized) {
          return _NoAccessScreen(
            onLogout: () async {
              await Supabase.instance.client.auth.signOut();
              session.clearSession();
            },
          );
        }

        return widget.child;
      },
    );
  }
}

Future<void> initSystemTray() async {
  if (Platform.isWindows) {
    await systemTray.initSystemTray(
      iconPath: 'assets/icon/icon.ico',
      toolTip: "Missouri Young Democrats CRM",
    );
  } else {
    String path;
    if (isFlatpak) {
      path = 'app.bluebubbles.BlueBubbles';
    } else if (isSnap) {
      path = p.joinAll([
        p.dirname(Platform.resolvedExecutable),
        'data/flutter_assets/assets/icon',
        'icon.png',
      ]);
    } else {
      path = 'assets/icon/icon.png';
    }

    await trayManager.setIcon(path);
  }

  await setSystemTrayContextMenu(windowHidden: !appWindow.isVisible);
}

Future<void> setSystemTrayContextMenu({bool windowHidden = false}) async {
  if (Platform.isWindows) {
    st.Menu menu = st.Menu();
    menu.buildFrom([
      st.MenuItemLabel(
        label: windowHidden ? 'Show App' : 'Hide App',
        onClicked: (st.MenuItemBase menuItem) async {
          if (windowHidden) {
            await windowManager.show();
          } else {
            await windowManager.hide();
          }
        },
      ),
      st.MenuSeparator(),
      st.MenuItemLabel(
        label: 'Close App',
        onClicked: (_) async {
          if (await windowManager.isPreventClose()) {
            await windowManager.setPreventClose(false);
          }
          await windowManager.close();
        },
      ),
    ]);

    await systemTray.setContextMenu(menu);
  } else {
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(
            label: windowHidden ? 'Show App' : 'Hide App',
            key: windowHidden ? 'show_app' : 'hide_app',
          ),
          MenuItem.separator(),
          MenuItem(label: 'Close App', key: 'close_app'),
        ],
      ),
    );
  }
}

/// Top-bar badge showing who's currently signed in.
///
/// Desktop: pill with the member's photo + display name (and a shield icon
/// when the session is superadmin), opens a popup menu on click.
/// Mobile (compact): just the photo circle, popup on tap.
///
/// Popup offers "My Profile" (opens the member-detail screen for the current
/// session's member) and "Sign Out".
class _CurrentUserBadge extends StatelessWidget {
  const _CurrentUserBadge({
    required this.session,
    required this.onOpenProfile,
    required this.onSignOut,
    this.compact = false,
  });

  final UserSessionProvider session;
  final VoidCallback onOpenProfile;
  final VoidCallback onSignOut;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = session.displayName;
    final isSuper = session.isSuperadmin;

    // The photo comes from the Member resolver, never from avatar_url alone:
    // no exec has avatar_url set, every exec has profile_pictures, so a raw
    // read drew initials for all fifteen. The initials fallback is white on
    // an opaque unityBlue disc, 12.51:1 in either app theme.
    final avatar = CorsAwareAvatar(
      imageUrl: session.currentMember?.effectiveAvatarUrl,
      radius: compact ? 14 : 13,
      backgroundColor: BrandColors.unityBlue,
      fallbackText: name,
    );

    return PopupMenuButton<String>(
      tooltip: 'Signed in as $name',
      offset: const Offset(0, 44),
      onSelected: (value) {
        switch (value) {
          case 'profile':
            onOpenProfile();
            break;
          case 'signout':
            onSignOut();
            break;
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem<String>(
          value: 'profile',
          child: ListTile(
            leading: const Icon(Icons.person_outline),
            title: const Text('My Profile'),
            subtitle: Text(name),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem<String>(
          value: 'signout',
          child: ListTile(
            leading: Icon(Icons.logout),
            title: Text('Sign Out'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
      child: compact
          ? Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  avatar,
                  if (isSuper)
                    Positioned(
                      right: -2,
                      bottom: -2,
                      child: Icon(
                        Icons.shield,
                        size: 12,
                        color: theme.colorScheme.tertiary,
                      ),
                    ),
                ],
              ),
            )
          : Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceVariant.withOpacity(0.7),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  avatar,
                  const SizedBox(width: 8),
                  Text(
                    name,
                    style: theme.textTheme.bodyMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (isSuper) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: 'Superadmin',
                      child: Icon(
                        Icons.shield,
                        size: 14,
                        color: theme.colorScheme.tertiary,
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  const Icon(Icons.arrow_drop_down, size: 18),
                ],
              ),
            ),
    );
  }
}
