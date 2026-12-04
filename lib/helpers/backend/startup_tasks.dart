import 'dart:async';
import 'dart:convert';
import 'package:universal_io/io.dart';

import 'package:bitsdojo_window/bitsdojo_window.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/helpers/backend/settings_helpers.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:on_exit/init.dart';
import 'package:app_install_date/app_install_date.dart';
import 'package:path/path.dart';
import 'package:tuple/tuple.dart';
import 'package:window_manager/window_manager.dart';

class StartupTasks {
  static const Map<String, String> _defineEnv = <String, String>{
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_HOST':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_HOST'),
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_URL':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_URL'),
    'BLUEBUBBLES_PRIVATE_API_HOST':
        const String.fromEnvironment('BLUEBUBBLES_PRIVATE_API_HOST'),
    'BLUEBUBBLES_PRIVATE_API_URL':
        const String.fromEnvironment('BLUEBUBBLES_PRIVATE_API_URL'),
    'NEXT_PUBLIC_BLUEBUBBLES_HOST':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_HOST'),
    'NEXT_PUBLIC_BLUEBUBBLES_URL':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_URL'),
    'BLUEBUBBLES_HOST': const String.fromEnvironment('BLUEBUBBLES_HOST'),
    'BLUEBUBBLES_URL': const String.fromEnvironment('BLUEBUBBLES_URL'),
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_PASSWORD':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_PASSWORD'),
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_AUTH_KEY':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_AUTH_KEY'),
    'BLUEBUBBLES_PRIVATE_API_PASSWORD':
        const String.fromEnvironment('BLUEBUBBLES_PRIVATE_API_PASSWORD'),
    'BLUEBUBBLES_PRIVATE_API_AUTH_KEY':
        const String.fromEnvironment('BLUEBUBBLES_PRIVATE_API_AUTH_KEY'),
    'NEXT_PUBLIC_BLUEBUBBLES_PASSWORD':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_PASSWORD'),
    'NEXT_PUBLIC_BLUEBUBBLES_AUTH_KEY':
        const String.fromEnvironment('NEXT_PUBLIC_BLUEBUBBLES_AUTH_KEY'),
    'BLUEBUBBLES_PASSWORD':
        const String.fromEnvironment('BLUEBUBBLES_PASSWORD'),
    'BLUEBUBBLES_AUTH_KEY':
        const String.fromEnvironment('BLUEBUBBLES_AUTH_KEY'),
  };

  static const List<String> _hostEnvKeys = <String>[
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_HOST',
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_URL',
    'BLUEBUBBLES_PRIVATE_API_HOST',
    'BLUEBUBBLES_PRIVATE_API_URL',
    'NEXT_PUBLIC_BLUEBUBBLES_HOST',
    'NEXT_PUBLIC_BLUEBUBBLES_URL',
    'BLUEBUBBLES_HOST',
    'BLUEBUBBLES_URL',
  ];

  static const List<String> _passwordEnvKeys = <String>[
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_PASSWORD',
    'NEXT_PUBLIC_BLUEBUBBLES_PRIVATE_API_AUTH_KEY',
    'BLUEBUBBLES_PRIVATE_API_PASSWORD',
    'BLUEBUBBLES_PRIVATE_API_AUTH_KEY',
    'NEXT_PUBLIC_BLUEBUBBLES_PASSWORD',
    'NEXT_PUBLIC_BLUEBUBBLES_AUTH_KEY',
    'BLUEBUBBLES_PASSWORD',
    'BLUEBUBBLES_AUTH_KEY',
  ];

  static String _resolveEnvValue(List<String> keys) {
    for (final String key in keys) {
      final String value = (_defineEnv[key] ?? '').trim();
      if (value.isNotEmpty) {
        return value;
      }
    }

    for (final String key in keys) {
      final String? value = dotenv.maybeGet(key)?.trim();
      if (value != null && value.isNotEmpty) {
        return value;
      }
    }

    return '';
  }

  static final Completer<void> uiReady = Completer<void>();

  // On web, the BlueBubbles messaging stack (chats, socket, server details,
  // FCM registration) is booted lazily out of [onStartup] the first time the
  // user opens the Conversations section or a dashboard message widget (see
  // [ensureWebMessagingStarted]). This flag keeps that deferred boot
  // idempotent so repeated section/widget mounts don't re-trigger it.
  static bool _webMessagingStarted = false;

  static Future<void> waitForUI() async {
    await uiReady.future;
  }

  /// Web-only lazy boot of the BlueBubbles messaging stack.
  ///
  /// On web this is called the first time the messaging UI is opened (the
  /// Conversations section or a dashboard message widget) so login doesn't
  /// block on a slow/unreachable BlueBubbles server. On native platforms this
  /// work still happens eagerly in [onStartup], so this is a no-op there and
  /// native behavior is unchanged.
  static Future<void> ensureWebMessagingStarted() async {
    if (!kIsWeb) return;
    if (_webMessagingStarted) return;
    if (!ss.settings.finishedSetup.value) return;
    _webMessagingStarted = true;

    chats.init();
    socket;

    // Fetch server details for the rest of the app.
    // We only need to fetch it once since the metadata shouldn't change.
    await ss.getServerDetails(refresh: true);

    // Register the FCM device.
    await fcm.registerDevice();
  }

  static Future<void> initStartupServices({bool isBubble = false}) async {
    debugPrint("Initializing startup services...");
    
    // First, initialize the filesystem service as it's used by other necessary services
    await fs.init();

    // Initialize the logger so we can start logging things immediately
    await Logger.init();
    Logger.debug("Initializing startup services...");

    // Check if another instance is running (Linux Only).
    // Automatically handled on Windows (I think)
    await StartupTasks.checkInstanceLock();

    // Setup the settings service
    await ss.init();

    await _applyMYDAutoConfiguration();

    final String envHost = _resolveEnvValue(_hostEnvKeys);
    final String envPassword = _resolveEnvValue(_passwordEnvKeys);

    if (envHost.isNotEmpty) {
      final additional = <String>[];
      if (envPassword.isNotEmpty) {
        ss.settings.guidAuthKey.value = envPassword.trim();
        additional.add('guidAuthKey');
      }
      await saveNewServerUrl(
        envHost,
        restartSocket: false,
        tryRestartForegroundService: false,
        force: true,
        saveAdditionalSettings: additional,
      );

      try {
        socket.restartSocket();
      } catch (e) {
        Logger.error('Failed to restart socket after applying environment server URL', error: e);
      }
    }

    // The next thing we need to do is initialize the database.
    // If the database is not initialized, we cannot do anything.
    await Database.init();

    // Load FCM data into settings from the database
    // We only need to do this for the main startup
    ss.getFcmData();
    
    // We then have to initialize all the services that the app will use.
    // Order matters here as some services may rely on others. For instance,
    // The MethodChannel service needs the database to be initialized to handle events.
    // The Lifecycle service needs the MethodChannel service to be initialized to send events.
    await mcs.init();
    await ls.init(isBubble: isBubble);
    await ts.init();
    
    if (!kIsWeb) {
      await cs.init();
      GlobalChatService;
    }

    await notif.init();
    await intents.init();
  }

  static Future<void> _applyMYDAutoConfiguration() async {
    bool updated = false;

    if (!ss.settings.enablePrivateAPI.value) {
      ss.settings.enablePrivateAPI.value = true;
      updated = true;
    }

    if (!ss.settings.privateAPISend.value) {
      ss.settings.privateAPISend.value = true;
      updated = true;
    }

    if (!ss.settings.privateAPIAttachmentSend.value) {
      ss.settings.privateAPIAttachmentSend.value = true;
      updated = true;
    }

    if (!ss.settings.privateSendTypingIndicators.value) {
      ss.settings.privateSendTypingIndicators.value = true;
      updated = true;
    }

    if (!ss.settings.privateMarkChatAsRead.value) {
      ss.settings.privateMarkChatAsRead.value = true;
      updated = true;
    }

    if (!ss.settings.privateManualMarkAsRead.value) {
      ss.settings.privateManualMarkAsRead.value = true;
      updated = true;
    }

    if (!ss.settings.finishedSetup.value) {
      ss.settings.finishedSetup.value = true;
      updated = true;
    }

    if (!ss.settings.reachedConversationList.value) {
      ss.settings.reachedConversationList.value = true;
      updated = true;
    }

    if (updated) {
      await ss.saveSettings();
      await ss.prefs.setBool('private-api-enable-tip', true);
    }
  }

  static Future<void> initIsolateServices() async {
    debugPrint("Initializing isolate services...");
    await fs.init(headless: true);
    await Logger.init();
    Logger.debug("Initializing isolate services...");
    await ss.init(headless: true);
    await Database.init();
    await mcs.init(headless: true);
    await ls.init(headless: true);
  }

  static Future<void> initIncrementalSyncServices() async {
    debugPrint("Initializing incremental sync services...");
    await fs.init();
    await Logger.init();
    Logger.debug("Initializing incremental sync services...");
    await ss.init();
    await Database.init();
  }

  static Future<void> onStartup() async {
    if (!ss.settings.finishedSetup.value) return;

    // On web, defer the messaging stack (chats, socket, server details, FCM)
    // until the user first opens the Conversations section or a dashboard
    // message widget (see [ensureWebMessagingStarted]) so login isn't blocked
    // on the BlueBubbles server. Native platforms keep booting it eagerly.
    if (!kIsWeb) {
      if (!kIsDesktop) {
        chats.init();
        socket;
      }

      // Fetch server details for the rest of the app.
      // We only need to fetch it on startup since the metadata shouldn't change.
      await ss.getServerDetails(refresh: true);

      // Only register FCM device on startup
      await fcm.registerDevice();
    }

    // We don't need to check for updates immediately, so delay it so other
    // code has a chance to run and we don't block the UI thread.
    // Both checks are awaited so these try blocks actually catch their async
    // failures. Unawaited, an unreachable BlueBubbles server or a 500 from its
    // update endpoint escaped as an unhandled exception and was reported to
    // Sentry as an error (FLUTTER-15, FLUTTER-1B, FLUTTER-1C).
    Future.delayed(const Duration(seconds: 30), () async {
      try {
        await ss.checkServerUpdate();
      } catch (ex, stack) {
        Logger.warn("Failed to check for server update!", error: ex, trace: stack);
      }

      try {
        await ss.checkClientUpdate();
      } catch (ex, stack) {
        Logger.warn("Failed to check for client update!", error: ex, trace: stack);
      }
    });

    // Check if we need to request a review
    if (Platform.isAndroid) {
      Future.delayed(const Duration(minutes: 1), () async {
        await reviewFlow();
      });
    }
  }

  static Future<void> checkInstanceLock() async {
    if (!kIsDesktop || !Platform.isLinux) return;
    Logger.debug("Starting process with PID $pid");

    final lockFile = File(join(fs.appDocDir.path, 'bluebubbles.lck'));
    final instanceFile = File(join(fs.appDocDir.path, '.instance'));
    onExit(() {
      if (lockFile.existsSync()) lockFile.deleteSync();
    });

    if (!lockFile.existsSync()) {
      lockFile.createSync();
    }
    if (!instanceFile.existsSync()) {
      instanceFile.createSync();
    }

    Logger.debug("Lockfile at ${lockFile.path}");
    String _pid = lockFile.readAsStringSync();
    String ps = Process.runSync('ps', ['-p', _pid]).stdout;
    if (kReleaseMode && "$pid" != _pid && ps.endsWith('bluebubbles\n')) {
      Logger.debug("Another instance is running. Sending foreground signal");
      instanceFile.openSync(mode: FileMode.write).closeSync();
      exit(0);
    }

    lockFile.writeAsStringSync("$pid");
    instanceFile.watch(events: FileSystemEvent.modify).listen((event) async {
      Logger.debug("Got Signal to go to foreground");
      doWhenWindowReady(() async {
        await windowManager.show();
        List<Tuple2<String, String>?> widAndNames = await (await Process.start('wmctrl', ['-pl']))
            .stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .map((line) => line.replaceAll(RegExp(r"\s+"), " ").split(" "))
            .map((split) => split[2] == "$pid" ? Tuple2(split.first, split.last) : null)
            .where((tuple) => tuple != null)
            .toList();

        for (Tuple2<String, String>? window in widAndNames) {
          if (window?.item2 == "BlueBubbles") {
            Process.runSync('wmctrl', ['-iR', window!.item1]);
            break;
          }
        }
      });
    });
  }
}

Future<void> reviewFlow() async {
  if (!ls.isAlive) return;
  Logger.info('Checking if we should request a review');

  try {
    DateTime sinceDate = await AppInstallDate().installDate;
    int lastReviewRequest = ss.settings.lastReviewRequestTimestamp.value;
    if (lastReviewRequest > 0) {
      sinceDate = DateTime.fromMillisecondsSinceEpoch(lastReviewRequest);
    }

    final DateTime now = DateTime.now();
    final int days = now.difference(sinceDate).inDays;

    // If the app has been installed for 7 days, request a review
    // And if the user has not been asked for a review ever.
    // If the user has already been asked, ask again after 30 days
    if ((lastReviewRequest == 0 && days >= 7) || (lastReviewRequest > 0 && days >= 30)) {
      ss.settings.lastReviewRequestTimestamp.value = now.millisecondsSinceEpoch;
      await ss.settings.saveOne("lastReviewRequestTimestamp");
      await requestReview();
    } else {
      Logger.info('Not requesting review, days since install/last request: $days');
    }
  } catch (e, st) {
      Logger.warn("Failed to request app review", error: e, trace: st);
  }
}

Future<void> requestReview() async {
  Logger.info('Requesting in app review!');
  final InAppReview inAppReview = InAppReview.instance;
  if (await inAppReview.isAvailable()) {
    await inAppReview.requestReview();
  }
}